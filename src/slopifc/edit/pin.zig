//! Owner-scoped immutable revision pins for live reads (M4-A).
//!
//! A pin is acquired against an expected current stamp: owner identity,
//! content revision and storage generation. Acquisition copies the overlay's
//! mutable committed metadata into a frozen `EditOverlay` and retains every
//! arena chunk and mesh batch that copy references. Readers then traverse only
//! the frozen copy, the immutable base store and retained bodies, without the
//! owner lock, while commit, undo, redo and clear-history advance the owner.
//!
//! Locking contract. `acquire`, `Snapshot.releaseLocked`/`destroyLocked`,
//! `Registry.invalidate` and `Registry.revoke` run under the owner lock (the
//! native owner mutex, or the single WASM worker thread). `Snapshot.retain`,
//! `Borrow` and every read are lock-free. This module keeps no process-wide
//! state: limits, counters and the head cache live in each owner's `Registry`.
//!
//! Acquisition bound. Building a snapshot copies, in one pass each:
//! the arena chunk table (C), the touched-slot map (its capacity, T), the
//! appended state and ID arrays (A), ID ranges, bulk batch headers (B), bulk
//! overrides (O) and the per-type append lists (A), plus the touched-row bitset
//! (one bit per base row, allocated only after a base row was edited). Body
//! bytes, the base store and mesh batch payloads are shared, never copied.
//! Time and memory are O(C + T + A + B + O + base_rows / 64 words). Repeated
//! acquisitions at an unchanged stamp share the cached head snapshot in O(1).
const std = @import("std");
const builtin = @import("builtin");
const edit = @import("overlay.zig");
const storage = @import("arena.zig");
const read = @import("reader.zig");
const lazy = @import("../parser/lazy_value.zig");
const ref_scan = @import("ref_scan.zig");
const mapBytes = @import("map.zig").bytes;
const Schema = @import("../schema/metadata.zig").Schema;
const AttrIterator = @import("../parser/record_store.zig").AttrIterator;
const Tokenizer = @import("../parser/step_tokenizer.zig").LazyTokenizer;
const statementEnd = @import("writer.zig").statementEnd;
const EditOverlay = edit.EditOverlay;

/// Owner identity plus the two counters every publication advances.
pub const Stamp = struct {
    owner: u64,
    revision: u64,
    storage: u64,

    pub fn eql(self: Stamp, other: Stamp) bool {
        return self.owner == other.owner and self.revision == other.revision and self.storage == other.storage;
    }
};

/// A bare request for a revision other than the current one has no handle to
/// reacquire from, so it is expired rather than merely stale.
pub fn checkExpected(current: Stamp, expected: Stamp) error{ WrongOwner, EndpointExpired }!void {
    if (expected.owner != current.owner) return error.WrongOwner;
    if (expected.revision != current.revision or expected.storage != current.storage) return error.EndpointExpired;
}

/// Live-result installation: `input` is the stamp the result was computed
/// from. The caller holds the owner lock across this check and the store.
pub fn checkCurrent(current: Stamp, input: Stamp) error{ WrongOwner, RevisionChanged }!void {
    if (input.owner != current.owner) return error.WrongOwner;
    if (input.revision != current.revision or input.storage != current.storage) return error.RevisionChanged;
}

pub const Limits = struct {
    /// Distinct live snapshots per owner, including the cached head. Older
    /// pins count until released; an acquisition beyond this is refused.
    max_snapshots: u32 = 8,
};

pub const Stats = struct {
    live_snapshots: u32 = 0,
    /// Charged snapshot metadata, excluding shared bodies.
    metadata_bytes: u64 = 0,
    built: u64 = 0,
    shared: u64 = 0,
    refused_capacity: u64 = 0,
    refused_bytes: u64 = 0,
};

/// Per-owner pin state. Embed one in each owner (native owner or WASM model).
pub const Registry = struct {
    limits: Limits = .{},
    stats: Stats = .{},
    /// Snapshot at the most recent acquisition stamp. Holds one reference.
    head: ?*Snapshot = null,
    borrows: std.atomic.Value(u32) = .init(0),
    revoked: std.atomic.Value(bool) = .init(false),

    /// Drop the head cache so a publication or clear can reclaim its bodies.
    pub fn invalidate(self: *Registry) void {
        const head = self.head orelse return;
        self.head = null;
        head.releaseLocked();
    }

    /// Drop the head cache only when it holds the last reference. Dropping a
    /// head that other pins still hold reclaims nothing, and keeping it lets
    /// later acquisitions at the same stamp keep sharing one snapshot. Only a
    /// handle holder can add a reference lock-free, so a count of one read
    /// under the owner lock cannot grow concurrently. A concurrent release
    /// can only lower a larger count, which leaves the head merely cached.
    pub fn invalidateUnshared(self: *Registry) void {
        const head = self.head orelse return;
        if (head.refs.load(.acquire) == 1) self.invalidate();
    }

    /// Drop a head whose stamp is no longer current. Owners call this before
    /// computing `Host.headroom`, so the dropped metadata counts as headroom.
    pub fn dropStale(self: *Registry, now: Stamp) void {
        const head = self.head orelse return;
        if (!head.stamp.eql(now)) self.invalidate();
    }

    /// Lock-free first step of close. From this store on, `Borrow.begin`,
    /// `acquire` and handle retains refuse with ClosedModel. Native close
    /// stores it before it waits for the owner lock.
    pub fn revokeAdmission(self: *Registry) void {
        self.revoked.store(true, .seq_cst);
    }

    /// Close: every later borrow fails with ClosedModel. Owner lock held.
    pub fn revoke(self: *Registry) void {
        self.revokeAdmission();
        self.invalidate();
    }

    /// Wait for in-flight borrows after `revoke`. Call without the owner lock
    /// and outside any borrow. Long reads poll revocation and stop early.
    pub fn drain(self: *const Registry) void {
        if (builtin.single_threaded) {
            std.debug.assert(self.borrows.load(.seq_cst) == 0);
            return;
        }
        while (self.borrows.load(.seq_cst) != 0) std.Thread.yield() catch {};
    }

    pub fn closed(self: *const Registry) bool {
        return self.revoked.load(.seq_cst);
    }
};

/// What an owner lends for one acquisition. All pointers stay valid while
/// any snapshot it produced is alive (native pins also retain the owner).
pub const Host = struct {
    registry: *Registry,
    /// Null before an overlay exists (WASM before its first edit).
    overlay: ?*EditOverlay,
    base: edit.Base,
    id_order: ?[]const u32,
    /// Owner-charged allocator, called only under the owner lock.
    allocator: std.mem.Allocator,
    /// Remaining owner/host capacity for this acquisition. Compute it after
    /// `Registry.dropStale`, so a stale head's metadata counts as free.
    headroom: u64,
    identity: u64,
    /// Storage generation before WASM allocates an overlay.
    base_storage: u64 = 0,

    pub fn stamp(self: Host) Stamp {
        const o = self.overlay orelse return .{ .owner = self.identity, .revision = 0, .storage = self.base_storage };
        return .{ .owner = self.identity, .revision = o.revision, .storage = o.storage_generation };
    }
};

pub const Snapshot = struct {
    refs: std.atomic.Value(u32) = .init(1),
    stamp: Stamp,
    registry: *Registry,
    allocator: std.mem.Allocator,
    /// The live overlay whose chunk and batch pin counts this snapshot holds.
    owner_overlay: ?*EditOverlay,
    frozen: EditOverlay = undefined,
    reader: read.Reader,
    chunks: []u32 = &.{},
    batches: []u32 = &.{},
    bytes: u64,

    pub fn retain(self: *Snapshot) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// Lock-free reference drop. True when the caller must `destroyLocked`.
    pub fn unref(self: *Snapshot) bool {
        return self.refs.fetchSub(1, .acq_rel) == 1;
    }

    pub fn releaseLocked(self: *Snapshot) void {
        if (self.unref()) self.destroyLocked();
    }

    pub fn overlay(self: *const Snapshot) ?*const EditOverlay {
        return if (self.owner_overlay != null) &self.frozen else null;
    }

    /// Owner lock held. Unpins retained storage, then frees the copies.
    ///
    /// Release guarantee. When the last pin on a chunk drops here, the chunk
    /// becomes what the clear that freed it would have left without a pin.
    /// On WASM a large dedicated chunk returns its pages to the shared page
    /// pool now, as `recycleLargeChunks` does on clear. On native, as with
    /// every chunk a clear frees, the chunk stays pooled in the arena for
    /// later bodies and stays charged to the owner budget until the owner is
    /// reclaimed.
    pub fn destroyLocked(self: *Snapshot) void {
        const a = self.allocator;
        if (self.owner_overlay) |o| {
            for (self.chunks) |index| {
                const chunk = &o.arena.chunks.items[index];
                chunk.pins -= 1;
                if (chunk.pins == 0) o.arena.recycleLargeChunk(index);
            }
            for (self.batches) |index| {
                const batch = &o.bulk_batches.items[index];
                batch.pins -= 1;
                if (batch.pins == 0 and batch.release_deferred) {
                    batch.release(o.allocator);
                    batch.used_bytes = 0;
                    batch.release_deferred = false;
                }
            }
            freeFrozen(&self.frozen, a);
        }
        a.free(self.chunks);
        a.free(self.batches);
        const registry = self.registry;
        registry.stats.live_snapshots -= 1;
        registry.stats.metadata_bytes -= self.bytes;
        a.destroy(self);
    }
};

/// Acquire a snapshot of the committed state. Owner lock held. A null
/// `expected` pins whatever is current; a non-null one must match exactly.
pub fn acquire(host: Host, expected: ?Stamp) !*Snapshot {
    const registry = host.registry;
    if (registry.closed()) return error.ClosedModel;
    const now = host.stamp();
    if (expected) |stamp| try checkExpected(now, stamp);
    if (registry.head) |head| {
        if (head.stamp.eql(now)) {
            head.retain();
            registry.stats.shared += 1;
            return head;
        }
        // Owners normally drop a stale head before computing headroom.
        registry.invalidate();
    }
    if (registry.stats.live_snapshots >= registry.limits.max_snapshots) {
        registry.stats.refused_capacity += 1;
        return error.PinCapacity;
    }
    const snapshot = try build(host, now);
    snapshot.retain();
    registry.head = snapshot;
    return snapshot;
}

/// The stamp of the opened revision: the base as opened, before any commit.
/// Every commit, undo and redo advances the revision and every clear the
/// storage generation, so no later state shares it.
pub fn openedStamp(host: Host) Stamp {
    return .{ .owner = host.identity, .revision = 0, .storage = 0 };
}

/// Pin the opened revision (M6 A1b validation baselines). Owner lock held.
/// The snapshot reads only the immutable base store, so it copies no overlay
/// metadata and holds no chunk: its charge is the `Snapshot` itself. It
/// shares the head when the current state is still the opened one, and is
/// otherwise built uncached; it counts against `max_snapshots` like any pin.
pub fn acquireOpened(host: Host) !*Snapshot {
    const registry = host.registry;
    if (registry.closed()) return error.ClosedModel;
    const stamp = openedStamp(host);
    if (registry.head) |head| {
        if (head.stamp.eql(stamp)) {
            head.retain();
            registry.stats.shared += 1;
            return head;
        }
    }
    if (registry.stats.live_snapshots >= registry.limits.max_snapshots) {
        registry.stats.refused_capacity += 1;
        return error.PinCapacity;
    }
    var base_only = host;
    base_only.overlay = null;
    return build(base_only, stamp);
}

/// Exact upper bound of everything `build` allocates, so an over-cap
/// acquisition is refused before its first allocation.
pub fn estimateBytes(host: Host) u64 {
    var total: u64 = @sizeOf(Snapshot);
    const o = host.overlay orelse return total;
    const chunks = o.arena.chunks.items.len;
    total += chunks * @sizeOf(storage.Chunk);
    if (o.touched.bit_length != 0) total += (std.math.divCeil(usize, o.touched.bit_length, @bitSizeOf(usize)) catch unreachable) * @sizeOf(usize) + @sizeOf(usize);
    total += mapBytes(u32, edit.State, &o.touched_map);
    total += mapBytes(u32, edit.State, &o.bulk_overrides);
    total += o.appended.items.len * @sizeOf(edit.State);
    total += o.appended_ids.items.len * @sizeOf(u64);
    total += o.id_ranges.items.len * @sizeOf(@TypeOf(o.id_ranges.items[0]));
    total += o.bulk_batches.items.len * (@sizeOf(edit.bulk.Batch) + @sizeOf(u32));
    total += mapBytes(u16, std.ArrayList(u32), &o.per_type_appended);
    var lists = o.per_type_appended.valueIterator();
    while (lists.next()) |list| total += list.items.len * @sizeOf(u32);
    // The chunk list plus its transient marker bitset.
    total += chunks * @sizeOf(u32) + (chunks / 8 + 2 * @sizeOf(usize));
    return total;
}

fn build(host: Host, now: Stamp) !*Snapshot {
    const registry = host.registry;
    const bytes = estimateBytes(host);
    if (bytes > host.headroom) {
        registry.stats.refused_bytes += 1;
        return error.ResourceLimit;
    }
    const a = host.allocator;
    const self = try a.create(Snapshot);
    errdefer a.destroy(self);
    self.* = .{
        .stamp = now,
        .registry = registry,
        .allocator = a,
        .owner_overlay = null,
        .reader = read.Reader.init(.{ .store = host.base.store, .schema = host.base.schema }, host.id_order),
        .bytes = bytes,
    };
    if (host.overlay) |o| {
        self.frozen = try freeze(o, a);
        errdefer freeFrozen(&self.frozen, a);
        try retainStorage(self, o);
        self.owner_overlay = o;
        self.reader.overlay = if (self.frozen.live_changes == 0) null else &self.frozen;
    }
    registry.stats.live_snapshots += 1;
    registry.stats.metadata_bytes += bytes;
    registry.stats.built += 1;
    return self;
}

fn freeze(o: *const EditOverlay, a: std.mem.Allocator) !EditOverlay {
    var f: EditOverlay = .{
        .allocator = a,
        .arena = .{ .allocator = a, .chunk_bytes = o.arena.chunk_bytes },
        .base_rows = o.base_rows,
        .live_count = o.live_count,
        .live_changes = o.live_changes,
        .bulk_rows = o.bulk_rows,
        .first_new_id = o.first_new_id,
        .next_id = o.next_id,
        .ids_exhausted = o.ids_exhausted,
        .revision = o.revision,
        .storage_generation = o.storage_generation,
        .header = o.header,
        .reference_scan_mode = true,
    };
    errdefer freeFrozen(&f, a);
    f.arena.chunks = .fromOwnedSlice(try a.dupe(storage.Chunk, o.arena.chunks.items));
    if (o.touched.bit_length != 0) f.touched = try o.touched.clone(a);
    f.touched_map = try o.touched_map.clone(a);
    f.bulk_overrides = try o.bulk_overrides.clone(a);
    f.appended = .fromOwnedSlice(try a.dupe(edit.State, o.appended.items));
    f.appended_ids = .fromOwnedSlice(try a.dupe(u64, o.appended_ids.items));
    f.id_ranges = .fromOwnedSlice(try a.dupe(@TypeOf(o.id_ranges.items[0]), o.id_ranges.items));
    // Batch headers are copied with their live flags. Their row offsets,
    // chunk directory and type runs are immutable after commit and stay
    // shared; `retainStorage` defers their release while this pin lives.
    f.bulk_batches = .fromOwnedSlice(try a.dupe(edit.bulk.Batch, o.bulk_batches.items));
    try f.per_type_appended.ensureTotalCapacity(a, o.per_type_appended.count());
    var lists = o.per_type_appended.iterator();
    while (lists.next()) |item| {
        const rows: std.ArrayList(u32) = .fromOwnedSlice(try a.dupe(u32, item.value_ptr.items));
        f.per_type_appended.putAssumeCapacity(item.key_ptr.*, rows);
    }
    return f;
}

fn freeFrozen(f: *EditOverlay, a: std.mem.Allocator) void {
    // Chunk bytes and batch payloads belong to the owner, never the copy.
    f.arena.chunks.deinit(a);
    f.touched.deinit(a);
    f.touched_map.deinit(a);
    f.bulk_overrides.deinit(a);
    f.appended.deinit(a);
    f.appended_ids.deinit(a);
    f.id_ranges.deinit(a);
    f.bulk_batches.deinit(a);
    var lists = f.per_type_appended.valueIterator();
    while (lists.next()) |list| list.deinit(a);
    f.per_type_appended.deinit(a);
}

fn markEntry(used: *std.DynamicBitSetUnmanaged, state: edit.State) void {
    if (state != .record) return;
    switch (state.record.handle) {
        .arena => |handle| used.set(handle.chunk),
        .base => {},
    }
}

/// Pin only chunks the frozen copy can reach, so clear still reclaims
/// history-only chunks. Counts change after the last fallible step.
fn retainStorage(self: *Snapshot, o: *EditOverlay) !void {
    const a = self.allocator;
    const f = &self.frozen;
    var used = try std.DynamicBitSetUnmanaged.initEmpty(a, o.arena.chunks.items.len);
    defer used.deinit(a);
    var touched = f.touched_map.valueIterator();
    while (touched.next()) |state| markEntry(&used, state.*);
    var overrides = f.bulk_overrides.valueIterator();
    while (overrides.next()) |state| markEntry(&used, state.*);
    for (f.appended.items) |state| markEntry(&used, state);
    if (f.header) |patch| markEntry(&used, .{ .record = patch.body });
    var live_batches: usize = 0;
    for (f.bulk_batches.items) |batch| {
        if (!batch.live) continue;
        live_batches += 1;
        for (batch.chunks.items) |chunk| used.set(chunk.index);
    }
    const chunks = try a.alloc(u32, used.count());
    errdefer a.free(chunks);
    const batches = try a.alloc(u32, live_batches);
    var marked = used.iterator(.{});
    var next: usize = 0;
    while (marked.next()) |index| : (next += 1) chunks[next] = @intCast(index);
    next = 0;
    for (f.bulk_batches.items, 0..) |batch, index| {
        if (!batch.live) continue;
        batches[next] = @intCast(index);
        next += 1;
    }
    for (chunks) |index| o.arena.chunks.items[index].pins += 1;
    for (batches) |index| o.bulk_batches.items[index].pins += 1;
    self.chunks = chunks;
    self.batches = batches;
}

// ---------------------------------------------------------------------------
// Borrowed reads

pub const Row = struct {
    /// Owner slot in the pinned revision, not a projection-local index.
    slot: u32,
    id: u64,
    type_id: u16,
};

pub const Edge = struct { attribute: u32, member: u32, target: u64 };
pub const Holder = struct { row: Row, attribute: u32, member: u32 };

/// Scope an inverse lookup by holder type and attribute position.
pub const Role = struct {
    type_id: ?u16 = null,
    include_subtypes: bool = true,
    attribute: ?u32 = null,
};

pub const Encoding = struct { utf8_bom: bool };

/// Effective bytes before the DATA section. Concatenate the spans in order.
pub const Header = struct {
    spans: [3][]const u8,

    pub fn len(self: Header) usize {
        return self.spans[0].len + self.spans[1].len + self.spans[2].len;
    }
};

/// One in-flight read of a pinned snapshot. Close waits for every borrow.
///
/// Lifetime. A borrow does not keep its snapshot alive. The caller's handle
/// (a native `Pin`, or a retained `Snapshot` reference) must stay alive from
/// `begin` through `end`. Every slice, `Row`, `Header`, `lazy.Value` and
/// iterator derived from the borrow points into the snapshot or the bodies it
/// retains. They share the borrow's lifetime and must not be used after
/// `end`. The borrow count only lets close wait for in-flight reads; the
/// handle owns the strong references.
pub const Borrow = struct {
    snapshot: *const Snapshot,

    pub fn begin(snapshot: *const Snapshot) error{ClosedModel}!Borrow {
        const registry = snapshot.registry;
        _ = registry.borrows.fetchAdd(1, .seq_cst);
        if (registry.revoked.load(.seq_cst)) {
            _ = registry.borrows.fetchSub(1, .seq_cst);
            return error.ClosedModel;
        }
        return .{ .snapshot = snapshot };
    }
    pub fn end(self: *Borrow) void {
        _ = self.snapshot.registry.borrows.fetchSub(1, .seq_cst);
        self.* = undefined;
    }
    /// Polled by long iterations; close revokes in-flight reads.
    pub fn check(self: *const Borrow) error{ClosedModel}!void {
        if (self.snapshot.registry.revoked.load(.acquire)) return error.ClosedModel;
    }

    pub fn stamp(self: *const Borrow) Stamp {
        return self.snapshot.stamp;
    }
    /// The shared committed-read accessors (#381), bound to this revision.
    pub fn reader(self: *const Borrow) *const read.Reader {
        return &self.snapshot.reader;
    }
    fn base(self: *const Borrow) edit.Base {
        return self.snapshot.reader.editBase();
    }
    pub fn schema(self: *const Borrow) Schema {
        return self.snapshot.reader.schema;
    }
    pub fn schemaName(self: *const Borrow) []const u8 {
        return self.snapshot.reader.file.schema();
    }
    pub fn encoding(self: *const Borrow) Encoding {
        const store = self.snapshot.reader.file;
        return .{ .utf8_bom = store.owned.len != store.source.len };
    }
    /// The committed or authored header, with the original bytes around it.
    pub fn header(self: *const Borrow) !Header {
        return self.headerWithCheckpoint({});
    }
    /// Calls the checkpoint between header statements when finding the authored header.
    pub fn headerWithCheckpoint(self: *const Borrow, checkpoint: anytype) !Header {
        const store = self.snapshot.reader.file;
        const owned = store.owned;
        // Header patches are owned-relative; a stripped BOM precedes `source`.
        const limit = @intFromPtr(store.source.ptr) - @intFromPtr(owned.ptr) + try headerEndWithCheckpoint(store.source, checkpoint);
        const patch = if (self.snapshot.overlay()) |o| o.header else null;
        const current = patch orelse return .{ .spans = .{ owned[0..limit], "", "" } };
        const body = self.snapshot.frozen.bytes(self.base(), current.body);
        return .{ .spans = .{ owned[0..current.start], body, owned[current.end..limit] } };
    }
    pub fn count(self: *const Borrow) u32 {
        return self.snapshot.reader.count();
    }
    /// Slot bound (live and inactive slots). Distinct from the live count.
    pub fn slotBound(self: *const Borrow) u32 {
        return self.snapshot.reader.slotHighWater();
    }
    fn baseRows(self: *const Borrow) u32 {
        if (self.snapshot.overlay()) |o| return o.base_rows;
        return @intCast(self.snapshot.reader.file.count());
    }

    pub fn rowAt(self: *const Borrow, slot: u32) ?Row {
        if (slot >= self.slotBound()) return null;
        const r = &self.snapshot.reader;
        const type_id = r.liveType(slot) orelse return null;
        return .{ .slot = slot, .id = r.idAt(slot), .type_id = type_id };
    }
    /// Appends and base slots through the owner lookup; a tombstone ends it.
    pub fn byId(self: *const Borrow, id: u64) ?Row {
        const slot = self.snapshot.reader.find(id) orelse return null;
        return self.rowAt(slot);
    }

    fn entry(self: *const Borrow, slot: u32) ?edit.Entry {
        if (self.snapshot.reader.overlay) |o| {
            const state = o.state(self.base(), slot);
            return if (state == .record) state.record else null;
        }
        if (slot >= self.snapshot.reader.file.count()) return null;
        return EditOverlay.original(self.base(), slot).record;
    }

    /// Effective verbatim record span, including trailing trivia. A
    /// replacement's bytes, attributes and values come from the same entry.
    pub fn record(self: *const Borrow, row: Row) []const u8 {
        const current = self.entry(row.slot) orelse unreachable;
        return switch (current.handle) {
            .base => |offset| self.snapshot.reader.file.source[offset..][0..current.len],
            .arena => self.snapshot.frozen.bytes(self.base(), current),
        };
    }
    /// The statement through its terminating semicolon, without trivia.
    pub fn statement(self: *const Borrow, row: Row) ![]const u8 {
        const bytes = self.record(row);
        return bytes[0..try statementEnd(bytes)];
    }
    pub fn attributes(self: *const Borrow, row: Row) AttrIterator {
        return AttrIterator.init(self.record(row));
    }
    pub fn attribute(self: *const Borrow, row: Row, index: u32) ?[]const u8 {
        return EditOverlay.attr(self.record(row), index);
    }
    pub fn attributeCount(self: *const Borrow, row: Row) u32 {
        return EditOverlay.attrCount(self.record(row));
    }
    /// Streaming typed value at a zero-based path, as `Reader.valueAt`.
    pub fn value(self: *const Borrow, row: Row, path: []const u32) !lazy.Value {
        if (path.len == 0) return error.EmptyPath;
        const raw = self.attribute(row, path[0]) orelse return error.MissingAttribute;
        var current = lazy.scan(raw) orelse return error.MissingValue;
        for (path[1..]) |step| current = current.child(step) orelse return error.MissingChild;
        return current;
    }
    pub fn rootGuid(self: *const Borrow, row: Row) ?[]const u8 {
        const root = self.schema().entityIndex("IFCROOT") orelse return null;
        if (!self.schema().isA(row.type_id, root)) return null;
        const raw = self.attribute(row, 0) orelse return null;
        const scanned = lazy.scan(raw) orelse return null;
        return if (scanned.kind == .string) scanned.payload else null;
    }

    /// Saved DATA order: base slots with replacements in place, then
    /// additions in the writer's ID-range order. Tombstones and inactive
    /// reservations are skipped.
    pub fn rows(self: *const Borrow) Rows {
        return .{ .borrow = self, .base_rows = self.baseRows() };
    }
    pub fn rowsOfType(self: *const Borrow, type_id: u16, include_subtypes: bool) Rows {
        return .{ .borrow = self, .base_rows = self.baseRows(), .filter = .{ .type_id = type_id, .include_subtypes = include_subtypes } };
    }
    pub fn outgoing(self: *const Borrow, row: Row) Outgoing {
        return .{ .attributes = self.attributes(row) };
    }
    /// Exact scan for live holders of `target` in saved order, confirming
    /// role and liveness on each effective record. `max_rows` bounds the
    /// slots visited, whether or not they pass the role's type filter.
    ///
    /// Until the M4-B reference index lands this visits every slot and scans
    /// each candidate's bytes: O(slots + candidate record bytes) per target.
    pub fn incoming(self: *const Borrow, target: u64, role: Role, max_rows: ?u64) Incoming {
        var scan = self.rows();
        if (role.type_id) |type_id| scan.filter = .{ .type_id = type_id, .include_subtypes = role.include_subtypes };
        return .{ .rows = scan, .target = target, .role = role, .limit = max_rows };
    }
};

pub const Rows = struct {
    borrow: *const Borrow,
    base_rows: u32,
    filter: ?struct { type_id: u16, include_subtypes: bool } = null,
    slot: u32 = 0,
    range: usize = 0,
    offset: u64 = 0,
    /// Slots visited so far, including tombstones, inactive reservations and
    /// rows the type filter rejected.
    scanned: u64 = 0,

    pub fn next(self: *Rows) error{ClosedModel}!?Row {
        return self.nextWithin(null) catch |err| switch (err) {
            error.ScanBudget => unreachable,
            error.ClosedModel => error.ClosedModel,
        };
    }

    /// Like `next`, but returns `error.ScanBudget` once `scanned` reaches
    /// `limit` while slots remain. It consumes no slot when it does, so a
    /// later call with a larger limit resumes at the first unvisited slot.
    /// A finished scan returns null whatever the limit.
    pub fn nextWithin(self: *Rows, limit: ?u64) error{ ClosedModel, ScanBudget }!?Row {
        while (true) {
            const slot = self.peekSlot() orelse return null;
            if (limit) |bound| if (self.scanned >= bound) return error.ScanBudget;
            self.advance();
            self.scanned += 1;
            if (self.scanned & 4095 == 0) try self.borrow.check();
            const row = self.borrow.rowAt(slot) orelse continue;
            if (self.filter) |filter| {
                if (!self.borrow.snapshot.reader.matchesType(row.type_id, filter.type_id, filter.include_subtypes)) continue;
            }
            return row;
        }
    }

    fn peekSlot(self: *const Rows) ?u32 {
        if (self.slot < self.base_rows) return self.slot;
        const o = self.borrow.snapshot.overlay() orelse return null;
        if (self.range >= o.id_ranges.items.len) return null;
        return o.id_ranges.items[self.range].slot_base + @as(u32, @intCast(self.offset));
    }

    /// Step past the slot `peekSlot` returned.
    fn advance(self: *Rows) void {
        if (self.slot < self.base_rows) {
            self.slot += 1;
            return;
        }
        const range = self.borrow.snapshot.overlay().?.id_ranges.items[self.range];
        self.offset += 1;
        if (self.offset == range.last - range.first + 1) {
            self.range += 1;
            self.offset = 0;
        }
    }
};

/// Forward references of one effective record, in attribute and member order.
pub const Outgoing = struct {
    attributes: AttrIterator,
    scanner: ?ref_scan.Scanner = null,
    attribute: u32 = 0,
    member: u32 = 0,

    pub fn next(self: *Outgoing) ?Edge {
        while (true) {
            if (self.scanner) |*scanner| {
                if (scanner.next()) |target| {
                    self.member += 1;
                    return .{ .attribute = self.attribute - 1, .member = self.member - 1, .target = target };
                }
            }
            const raw = self.attributes.next() orelse return null;
            self.scanner = ref_scan.Scanner.initFragment(raw);
            self.attribute += 1;
            self.member = 0;
        }
    }
};

pub const Incoming = struct {
    rows: Rows,
    target: u64,
    role: Role,
    /// Total slots the scan may visit; null is unbounded.
    limit: ?u64,
    current: ?Row = null,
    edges: Outgoing = undefined,

    /// `error.ScanBudget` marks an incomplete result: slots remain past the
    /// limit. It is sticky and loses nothing. Every holder in the slots
    /// visited so far has been returned, and after `extend` the next call
    /// resumes at the first unvisited slot. Null means the scan is complete.
    pub fn next(self: *Incoming) error{ ClosedModel, ScanBudget }!?Holder {
        while (true) {
            if (self.current) |row| {
                while (self.edges.next()) |edge| {
                    if (edge.target != self.target) continue;
                    if (self.role.attribute) |wanted| if (edge.attribute != wanted) continue;
                    return .{ .row = row, .attribute = edge.attribute, .member = edge.member };
                }
                self.current = null;
            }
            const row = try self.rows.nextWithin(self.limit) orelse return null;
            self.current = row;
            self.edges = self.rows.borrow.outgoing(row);
        }
    }

    /// Widen a bounded scan after `ScanBudget`. `rows` must be at least 1:
    /// each visited slot costs one row, so a zero extension repeats `ScanBudget`.
    pub fn extend(self: *Incoming, rows: u64) void {
        std.debug.assert(rows >= 1);
        if (self.limit) |*bound| bound.* +|= rows;
    }

    /// Slots visited so far, for charging the caller's work budget.
    pub fn scanned(self: *const Incoming) u64 {
        return self.rows.scanned;
    }
};

/// Body storage kept out of reuse only by revision pins: chunks a clear or
/// abort released while a snapshot still reads them. It stays charged to the
/// owner, and new bodies take other chunks or fresh capacity. When the last
/// pin on a chunk drops, see `Snapshot.destroyLocked` for what it becomes.
pub fn retainedBodyBytes(o: *const EditOverlay) u64 {
    var total: u64 = 0;
    for (o.arena.chunks.items) |chunk| {
        if (chunk.free and chunk.pins != 0) total += chunk.bytes.len;
    }
    return total;
}

/// End of the HEADER section's ENDSEC statement in BOM-stripped source bytes.
pub fn headerEnd(owned: []const u8) !usize {
    return headerEndWithCheckpoint(owned, {});
}

fn headerEndWithCheckpoint(owned: []const u8, checkpoint: anytype) !usize {
    var offset: usize = 0;
    var in_header = false;
    while (offset < owned.len) {
        if (@TypeOf(checkpoint) != void) try checkpoint.check(offset);
        var tokens = Tokenizer.init(owned[offset..]);
        try tokens.skipTrivia();
        const first = try tokens.next();
        const end = offset + try statementEnd(owned[offset..]);
        if (first == .keyword) {
            if (std.ascii.eqlIgnoreCase(first.keyword, "HEADER")) in_header = true;
            if (in_header and std.ascii.eqlIgnoreCase(first.keyword, "ENDSEC")) return end;
        }
        offset = end;
    }
    return error.MissingHeader;
}

/// A stamped result slot. Install under the owner lock so the check and the
/// store form one step ordered with every commit, undo, redo and clear.
pub fn Installed(comptime T: type) type {
    return struct {
        const Self = @This();
        value: ?T = null,
        stamp: ?Stamp = null,

        /// Returns the replaced value. A stale input leaves the slot intact.
        pub fn install(self: *Self, current: Stamp, input: Stamp, item: T) error{ WrongOwner, RevisionChanged }!?T {
            try checkCurrent(current, input);
            const previous = self.value;
            self.value = item;
            self.stamp = input;
            return previous;
        }
        /// The installed value only while its input stamp is still current.
        pub fn fresh(self: *const Self, current: Stamp) ?T {
            const installed = self.stamp orelse return null;
            return if (installed.eql(current)) self.value else null;
        }
    };
}
