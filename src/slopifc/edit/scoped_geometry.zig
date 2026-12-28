//! Selected and full geometry preparation on a pinned live revision (M4-B).
//!
//! Edited revisions render through the existing immutable renderer without a
//! save/reopen. A compact `IfcFile` projection is fed from the pinned reader:
//!
//! - Full scope streams every live row in saved order. Unedited base topology
//!   keeps the dense base-row table that `loadFromRecordStore` builds.
//! - Selected scope projects only the semantic rows of the role-scoped
//!   closure (`role_index.closure`). The closure walks dense topology to reach
//!   semantic face bounds, so its visited set already names every topology
//!   row the render can read; no second ID index over the model exists.
//!
//! Source-backed rows that the base store cannot serve (replaced, appended or
//! bulk-constructed records) resolve in one of two ways (`TopologyMode`):
//!
//! - `hook` (native only). `Topology` resolves cursor misses through the
//!   owner lookup, bound to the projection with `IfcFile.bindLive`. It also
//!   counts semantic lookups and whole-type reads outside the scoped profile,
//!   and a non-zero count fails the preparation with `CoverageIncomplete`.
//! - `window` (the WASM worker; available natively when it fits). A
//!   per-preparation `Window` store addresses one span of memory that holds
//!   both the base source and the pinned bodies, with u32 offsets from the
//!   span's start. Every source-backed row the projection can reach gets a
//!   window row, so `IfcFile.cursorById` is unchanged: the unedited WASM read
//!   path keeps its instruction stream (fuel read guard). wasm32 linear memory
//!   always fits one span; a native span wider than 4 GiB refuses with
//!   `AddressWindow`.
//!
//! Projection rows, the mapped-mesh cache admission counts, the colour, void
//! and unit inputs and the frame therefore equal those of a save/reopen of the
//! same revision, which the tests check byte for byte.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const edit = cold_host.overlay;
const pin = cold_host.pin;
const roles = cold_host.role_index;
const deps = cold_host.render_dependencies;
const parser_file = cold_host.parser_ifc_file;
const IfcFile = parser_file.IfcFile;
const Damage = parser_file.Damage;
const EntityCursor = cold_host.parser_entity_cursor.EntityCursor;
const RecordStore = cold_host.parser_record_store.RecordStore;
const curve_quality = cold_host.geom_curve_quality;
const diagnostics = cold_host.geom_diagnostics;
const MapMeshCache = cold_host.geom_mesh_cache.MapMeshCache;
pub const RenderFrame = cold_host.geom_prepared_geometry.RenderFrame;

fn lock(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

pub const TopologyMode = enum(u8) { hook, window };
pub const default_topology: TopologyMode = if (parser_file.live_hook) .hook else .window;

/// Whether a whole-type read of a scoped projection is declared by the render
/// read profile: global families, holders of a consumed render inverse role
/// (closed for every visited key), and the mapped-cache counts that
/// preparation replaces with whole-revision counts.
pub fn declaredWholeType(schema: cold_host.schema_metadata.Schema, type_name: []const u8) bool {
    const t = schema.entityIndex(type_name) orelse return false;
    if (deps.isA(schema, t, &deps.global_families)) return true;
    for ([_][]const u8{ "IFCMAPPEDITEM", "IFCREPRESENTATIONMAP" }) |name| {
        if (schema.entityIndex(name)) |counted| if (counted == t) return true;
    }
    var bound: [deps.roles.len]deps.Bound = undefined;
    const n = deps.bind(schema, &bound);
    for (bound[0..n]) |entry| {
        const role = deps.roles[entry.role];
        if (role.direction != .inverse or role.consumption != .consumed or !role.profiles.render) continue;
        if (schema.isA(t, entry.family)) return true;
    }
    return false;
}

/// The records of a revision that cannot be read. Edits write only values that
/// can, so these are base records that no edit replaced or deleted.
pub fn damageOf(a: std.mem.Allocator, borrow: *const pin.Borrow) !?*Damage {
    var damage: ?*Damage = null;
    errdefer if (damage) |made| made.destroy();
    for (try parser_file.unreadableRecords(borrow.snapshot.reader.file)) |found| {
        const row = borrow.rowAt(found.row) orelse continue;
        parser_file.checkRecord(a, borrow.record(row)) catch |err| try Damage.note(&damage, a, borrow, recordOf, row.id, err);
    }
    return damage;
}

fn recordOf(context: *const anyopaque, id: u64) ?Damage.Record {
    const borrow: *const pin.Borrow = @ptrCast(@alignCast(context));
    const row = borrow.byId(id) orelse return null;
    return .{ .type_name = borrow.schema().entityName(row.type_id), .text = borrow.record(row) };
}

/// Native hook: resolves source-backed rows the projection cannot reach
/// through base rows, and observes out-of-profile reads.
pub const Topology = struct {
    borrow: *const pin.Borrow,
    store: *const RecordStore,
    arena: std.heap.ArenaAllocator,
    patched: roles.LiveMap(u64, *const RecordStore) = .empty,
    mutex: std.atomic.Mutex = .unlocked,
    /// Set for a scoped projection: semantic lookups outside it are counted.
    scoped: ?*const IfcFile = null,
    out_of_profile: u64 = 0,
    first_out_of_profile: u64 = 0,
    undeclared_by_type: u64 = 0,
    first_undeclared_by_type: [64]u8 = undefined,
    first_undeclared_len: u8 = 0,
    allocation_failed: bool = false,
    /// Set once a lookup sees the owner closed. Later lookups miss, so a
    /// running export ends early; its caller reports ClosedModel.
    closed: std.atomic.Value(bool) = .init(false),
    live: parser_file.LiveTopology = undefined,

    pub fn init(self: *Topology, backing: std.mem.Allocator, borrow: *const pin.Borrow) void {
        self.* = .{ .borrow = borrow, .store = borrow.snapshot.reader.file, .arena = .init(backing) };
        self.live = .{ .context = self, .cursor = cursor, .by_type = byType };
    }

    pub fn deinit(self: *Topology) void {
        self.patched.deinit(self.arena.child_allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn patchedRows(self: *const Topology) u32 {
        return self.patched.count();
    }

    pub fn firstUndeclared(self: *const Topology) []const u8 {
        return self.first_undeclared_by_type[0..self.first_undeclared_len];
    }

    pub fn unedited(borrow: *const pin.Borrow, slot: u32) bool {
        const o = borrow.snapshot.reader.overlay orelse return slot < borrow.snapshot.reader.file.count();
        return slot < o.base_rows and (o.touched.bit_length == 0 or !o.touched.isSet(slot));
    }

    fn byType(context: *anyopaque, type_name: []const u8) void {
        const self: *Topology = @ptrCast(@alignCast(context));
        if (self.scoped == null or declaredWholeType(self.borrow.schema(), type_name)) return;
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.undeclared_by_type == 0) {
            const n = @min(type_name.len, self.first_undeclared_by_type.len);
            @memcpy(self.first_undeclared_by_type[0..n], type_name[0..n]);
            self.first_undeclared_len = @intCast(n);
        }
        self.undeclared_by_type += 1;
    }

    fn cursor(context: *anyopaque, id: u64) ?EntityCursor {
        const self: *Topology = @ptrCast(@alignCast(context));
        self.borrow.check() catch {
            self.closed.store(true, .release);
            return null;
        };
        const row = self.borrow.byId(id) orelse return null;
        if (self.scoped) |file| {
            if (file.rowById(id) == null and !parser_file.isSourceBackedTopologyName(self.borrow.schema().entityName(row.type_id))) {
                lock(&self.mutex);
                defer self.mutex.unlock();
                if (self.out_of_profile == 0) self.first_out_of_profile = id;
                self.out_of_profile += 1;
            }
        }
        if (unedited(self.borrow, row.slot)) return EntityCursor.init(self.store, row.slot);
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.patched.get(id)) |store| return EntityCursor.init(store, 0);
        const store = self.patch(row) catch {
            self.allocation_failed = true;
            return null;
        };
        return EntityCursor.init(store, 0);
    }

    /// A one-record store over the pinned effective bytes; no body copy.
    fn patch(self: *Topology, row: pin.Row) !*const RecordStore {
        const a = self.arena.allocator();
        const bytes = self.borrow.record(row);
        const starts = try a.alloc(u32, 2);
        starts[0] = 0;
        starts[1] = @intCast(bytes.len);
        const ids = try a.alloc(u64, 1);
        ids[0] = row.id;
        const types = try a.alloc(u16, 1);
        types[0] = row.type_id;
        const store = try a.create(RecordStore);
        store.* = .{
            .allocator = a,
            .owns_source_allocation = false,
            .owned = @constCast(bytes),
            .source = @constCast(bytes),
            .record_starts = starts,
            .express_ids = .{ .u64 = ids },
            .type_ids = types,
            .type_counts = &.{},
            .present_types = &.{},
            .max_express_id = row.id,
            .type_name_fn = self.store.type_name_fn,
            .type_name_ctx = self.store.type_name_ctx,
        };
        try self.patched.put(self.arena.child_allocator, row.id, store);
        return store;
    }
};

/// A per-preparation record store whose offsets address one span of memory
/// holding the base source and every pinned body the projection reads.
///
/// `recordAt(i)` is `source[starts[i]..starts[i + 1]]`, so records must be
/// adjacent. Records are laid out in ascending address order and a gap row
/// covers the bytes between two non-adjacent records, so `starts` ascends
/// (the `RecordStore` invariant) and every gap has a positive length; no ID
/// maps to a gap. Overlapping records refuse with AddressWindow.
pub const Window = struct {
    allocator: std.mem.Allocator,
    store: RecordStore,
    starts: []u32 = &.{},
    /// Express IDs, u32 when every ID fits (as the base store packs them).
    ids: cold_host.parser_record_store.ExpressIdColumn = .{ .u32 = &.{} },
    types: []u16 = &.{},
    /// Rows including gap rows.
    rows: u32 = 0,
    gap_rows: u32 = 0,
    /// Rows whose bytes are replaced, appended or bulk bodies.
    patched: u32 = 0,
    /// Full mode: the window row of base slot 0. Base slot `s` is row
    /// `leading_row + s`; patched bodies below the base source come first.
    leading_row: u32 = 0,

    pub const Span = struct { address: usize, len: u32, id: u64, type_id: u16, key: u32 };

    /// Records in ascending address order: the unedited rows of ascending
    /// closure `slots` (keyed by index) merged with address-sorted `patched`
    /// spans, without a span per base row.
    pub const Spans = struct {
        base: *const RecordStore,
        borrow: *const pin.Borrow,
        slots: []const u32 = &.{},
        patched: []const Span,
        i: usize = 0,
        j: usize = 0,

        fn reset(self: *Spans) void {
            self.i = 0;
            self.j = 0;
        }

        fn next(self: *Spans) ?Span {
            while (self.i < self.slots.len and !Topology.unedited(self.borrow, self.slots[self.i])) self.i += 1;
            if (self.i < self.slots.len) {
                const span = baseSpan(self.base, self.slots[self.i], @intCast(self.i));
                if (self.j == self.patched.len or span.address <= self.patched[self.j].address) {
                    self.i += 1;
                    return span;
                }
            }
            if (self.j == self.patched.len) return null;
            self.j += 1;
            return self.patched[self.j - 1];
        }
    };

    /// One laid-out record: a span, or the identity-numbered leading block.
    const Item = union(enum) {
        span: Span,
        block,
    };

    /// `spans` with the leading block [base, leading end) inserted in
    /// address order. A span overlapping the block is AddressWindow.
    const Items = struct {
        spans: *Spans,
        block: ?struct { lo: usize, hi: usize },
        block_pending: bool,
        peeked: ?Span = null,

        fn reset(self: *Items) void {
            self.spans.reset();
            self.block_pending = self.block != null;
            self.peeked = null;
        }

        fn next(self: *Items) !?Item {
            const span = self.peeked orelse self.spans.next();
            self.peeked = null;
            if (self.block_pending) {
                const block = self.block.?;
                if (span == null or span.?.address >= block.hi) {
                    self.peeked = span;
                    self.block_pending = false;
                    return .block;
                }
                if (span.?.address + span.?.len > block.lo) return error.AddressWindow;
            }
            return if (span) |s| .{ .span = s } else null;
        }
    };

    pub fn deinit(self: *Window) void {
        self.allocator.free(self.starts);
        self.ids.deinit(self.allocator);
        self.allocator.free(self.types);
        self.* = undefined;
    }

    /// Bytes this window holds beyond the base store.
    pub fn bytes(self: *const Window) u64 {
        const id_bytes: usize = switch (self.ids) {
            .u32 => |ids| ids.len * @sizeOf(u32),
            .u64 => |ids| ids.len * @sizeOf(u64),
        };
        return self.starts.len * @sizeOf(u32) + id_bytes + self.types.len * @sizeOf(u16);
    }

    fn setId(column: *cold_host.parser_record_store.ExpressIdColumn, row: usize, id: u64) void {
        switch (column.*) {
            .u32 => |ids| ids[row] = @intCast(id),
            .u64 => |ids| ids[row] = id,
        }
    }

    fn baseSpan(base: *const RecordStore, slot: u32, key: u32) Span {
        const start = base.record_starts[slot];
        return .{
            .address = @intFromPtr(base.source.ptr) + start,
            .len = base.record_starts[slot + 1] - start,
            .id = base.express_ids.at(slot),
            .type_id = base.type_ids[slot],
            .key = key,
        };
    }

    fn patchedSpan(borrow: *const pin.Borrow, row: pin.Row, key: u32) Span {
        const record = borrow.record(row);
        return .{ .address = @intFromPtr(record.ptr), .len = @intCast(record.len), .id = row.id, .type_id = row.type_id, .key = key };
    }

    fn byAddress(_: void, left: Span, right: Span) bool {
        return left.address < right.address or (left.address == right.address and left.key < right.key);
    }

    /// Lay out `spans` in address order with, in full mode, the `leading`
    /// base rows as one identity-numbered block (slot `s` at row
    /// `leading_row + s`); `row_of[span.key]` receives each span's row. A
    /// span inside the block, or any two overlapping records, refuse with
    /// AddressWindow instead of breaking the ascending `starts`.
    pub fn layout(a: std.mem.Allocator, base: *const RecordStore, leading: u32, spans: *Spans, row_of: []u32, patched: u32) !Window {
        const base_ptr = @intFromPtr(base.source.ptr);
        const leading_end = base_ptr + base.record_starts[leading];
        var items: Items = .{ .spans = spans, .block = if (leading != 0) .{ .lo = base_ptr, .hi = leading_end } else null, .block_pending = false };
        // Measure: the address span, row and gap counts and ID width.
        var lo: usize = std.math.maxInt(usize);
        var hi: usize = 0;
        var gaps: u32 = 0;
        var count: u64 = 0;
        var wide = base.max_express_id > std.math.maxInt(u32);
        var end: ?usize = null;
        items.reset();
        while (try items.next()) |item| {
            const start, const stop = bounds(item, base_ptr, leading_end);
            if (end) |e| {
                if (start < e) return error.AddressWindow;
                if (start > e) gaps += 1;
            }
            lo = @min(lo, start);
            hi = @max(hi, stop);
            end = stop;
            switch (item) {
                .span => |span| {
                    count += 1;
                    wide = wide or span.id > std.math.maxInt(u32);
                },
                .block => count += leading,
            }
        }
        if (lo == std.math.maxInt(usize)) lo = base_ptr;
        hi = @max(hi, lo);
        if (hi - lo > std.math.maxInt(u32)) return error.AddressWindow;
        const rows = std.math.cast(u32, count + gaps) orelse return error.ResourceLimit;
        var self: Window = .{ .allocator = a, .store = undefined };
        errdefer self.deinit();
        self.starts = try a.alloc(u32, @as(usize, rows) + 1);
        self.ids = if (wide) .{ .u64 = try a.alloc(u64, rows) } else .{ .u32 = try a.alloc(u32, rows) };
        self.types = try a.alloc(u16, rows);
        // Write: a gap row precedes each record that does not start at the
        // previous end; base rows of the block shift by one delta.
        var row: u32 = 0;
        var previous_end: ?usize = null;
        items.reset();
        while (try items.next()) |item| {
            const start, const stop = bounds(item, base_ptr, leading_end);
            if (previous_end) |e| if (start != e) {
                self.starts[row] = @intCast(e - lo);
                setId(&self.ids, row, 0);
                self.types[row] = switch (item) {
                    .span => |span| span.type_id,
                    .block => base.type_ids[0],
                };
                row += 1;
            };
            switch (item) {
                .span => |span| {
                    self.starts[row] = @intCast(start - lo);
                    setId(&self.ids, row, span.id);
                    self.types[row] = span.type_id;
                    row_of[span.key] = row;
                    row += 1;
                },
                .block => {
                    const delta: u32 = @intCast(base_ptr - lo);
                    self.leading_row = row;
                    for (0..leading) |slot| {
                        self.starts[row] = base.record_starts[slot] + delta;
                        setId(&self.ids, row, base.express_ids.at(slot));
                        self.types[row] = base.type_ids[slot];
                        row += 1;
                    }
                },
            }
            previous_end = stop;
        }
        std.debug.assert(row == rows);
        self.starts[rows] = @intCast((previous_end orelse lo) - lo);
        self.rows = rows;
        self.gap_rows = gaps;
        self.patched = patched;
        const window: [*]u8 = @ptrFromInt(lo);
        self.store = .{
            .allocator = a,
            .owns_source_allocation = false,
            // Encoding classification reads the base allocation, as the
            // immutable projection does.
            .owned = base.owned,
            .source = window[0 .. hi - lo],
            .record_starts = self.starts,
            .express_ids = self.ids,
            .type_ids = self.types,
            .type_counts = &.{},
            .present_types = &.{},
            .max_express_id = base.max_express_id,
            .local_type_names = base.local_type_names,
            .type_name_fn = base.type_name_fn,
            .type_name_ctx = base.type_name_ctx,
        };
        return self;
    }

    fn bounds(item: Item, base_ptr: usize, leading_end: usize) struct { usize, usize } {
        return switch (item) {
            .span => |span| .{ span.address, span.address + span.len },
            .block => .{ base_ptr, leading_end },
        };
    }

    /// Whether `span` is base slot `slot`'s own record, as the identity
    /// block holds it (a touched row whose body is its original record).
    fn ownBaseRecord(base: *const RecordStore, slot: u32, row: pin.Row, span: Span) bool {
        if (slot >= base.count()) return false;
        const start = base.record_starts[slot];
        return span.address == @intFromPtr(base.source.ptr) + start and span.len == base.record_starts[slot + 1] - start and
            base.express_ids.at(slot) == row.id and base.type_ids[slot] == row.type_id;
    }
};

/// Per schema type: whether the projection reads it through cursors.
fn sourceBackedTypes(a: std.mem.Allocator, borrow: *const pin.Borrow) ![]bool {
    const schema = borrow.schema();
    const table = try a.alloc(bool, schema.entityCount());
    for (table, 0..) |*entry, t| entry.* = parser_file.isSourceBackedTopologyName(schema.entityName(@intCast(t)));
    return table;
}

fn isBacked(source_backed: []const bool, type_id: u16) bool {
    return type_id < source_backed.len and source_backed[type_id];
}

const FullRows = struct {
    borrow: *const pin.Borrow,
    source_backed: []const bool,
    rows: pin.Rows,
    /// Window mode: owner slot of a patched source-backed row to its window row.
    patched: ?*const roles.LiveMap(u32, u32) = null,
    /// Window mode: the window row of base slot 0 (`Window.leading_row`).
    leading_row: u32 = 0,
    /// Full geometry projections skip non-geometric types, matching `loadFromRecordStore`.
    skip_omitted: bool = false,

    pub fn next(self: *FullRows) !?parser_file.LiveRow {
        const store = self.borrow.snapshot.reader.file;
        const schema = self.borrow.schema();
        // Untouched base rows read straight from the base store (or its
        // identity-numbered block in the window).
        if (self.rows.slot < self.rows.base_rows and Topology.unedited(self.borrow, self.rows.slot)) {
            const slot = self.rows.slot;
            self.rows.slot += 1;
            self.rows.scanned += 1;
            if (self.rows.scanned & 65535 == 0) try self.borrow.check();
            const type_id = store.type_ids[slot];
            const backed = isBacked(self.source_backed, type_id);
            const skipped = backed or (self.skip_omitted and omitFromFull(schema, type_id, store.recordAt(slot).?));
            return .{
                .id = store.express_ids.at(slot),
                .type_id = type_id,
                .type_name = schema.entityName(type_id),
                .source_backed = skipped,
                .record = if (skipped) "" else store.recordAt(slot).?,
                .base_row = self.leading_row + slot,
            };
        }
        const row = try self.rows.next() orelse return null;
        var live = liveRow(self.borrow, self.source_backed, row);
        if (live.base_row) |base| live.base_row = self.leading_row + base;
        if (!live.source_backed and self.skip_omitted and omitFromFull(schema, row.type_id, live.record)) {
            live.source_backed = true;
            live.record = "";
        }
        if (live.source_backed and live.base_row == null) if (self.patched) |map| {
            live.base_row = map.get(row.slot);
        };
        return live;
    }
};

fn omitFromFull(schema: cold_host.schema_metadata.Schema, type_id: u16, record: []const u8) bool {
    return switch (parser_file.geometryRowKindById(schema, type_id)) {
        .omitted => true,
        .structural_activity => parser_file.hasOmittedRepresentation(record),
        .semantic, .source_backed => false,
    };
}

fn liveRow(borrow: *const pin.Borrow, source_backed: []const bool, row: pin.Row) parser_file.LiveRow {
    const backed = isBacked(source_backed, row.type_id);
    return .{
        .id = row.id,
        .type_id = row.type_id,
        .type_name = borrow.schema().entityName(row.type_id),
        .source_backed = backed,
        .record = if (backed) "" else borrow.record(row),
        .base_row = if (Topology.unedited(borrow, row.slot)) row.slot else null,
    };
}

const SlotRows = struct {
    borrow: *const pin.Borrow,
    source_backed: []const bool,
    slots: []const u32,
    /// Window mode: the window row of each slot (semantic and topology).
    window_rows: ?[]const u32 = null,
    next_index: usize = 0,

    pub fn next(self: *SlotRows) !?parser_file.LiveRow {
        while (self.next_index < self.slots.len) {
            const index = self.next_index;
            const slot = self.slots[index];
            self.next_index += 1;
            const row = self.borrow.rowAt(slot) orelse continue;
            var live = liveRow(self.borrow, self.source_backed, row);
            if (self.window_rows) |rows| live.base_row = rows[index];
            return live;
        }
        return null;
    }
};

/// Largest live ID: the base maximum or the last appended reservation.
fn maxLiveId(borrow: *const pin.Borrow) u64 {
    var max = borrow.snapshot.reader.file.maxExpressId();
    if (borrow.snapshot.overlay()) |o| for (o.id_ranges.items) |range| {
        max = @max(max, range.last);
    };
    return max;
}

/// Live semantic row count from exact per-type counts, so the projection
/// sizes its columns and argument slab once, as `loadFromRecordStore` does.
fn semanticCount(a: std.mem.Allocator, borrow: *const pin.Borrow) !usize {
    const schema = borrow.schema();
    const counts = try a.alloc(u64, borrow.snapshot.reader.type_instance_counts.len);
    defer a.free(counts);
    borrow.snapshot.reader.fillTypeCounts(counts);
    var total: usize = 0;
    for (counts, 0..) |n, t| {
        if (n == 0 or t >= schema.entityCount() or parser_file.geometryRowKindById(schema, @intCast(t)) != .semantic) continue;
        total += @intCast(n);
    }
    return total;
}

/// Live source-backed topology count for sizing sparse ID tables.
fn topologyCount(a: std.mem.Allocator, borrow: *const pin.Borrow) !usize {
    const schema = borrow.schema();
    const counts = try a.alloc(u64, borrow.snapshot.reader.type_instance_counts.len);
    defer a.free(counts);
    borrow.snapshot.reader.fillTypeCounts(counts);
    var total: usize = 0;
    for (counts, 0..) |n, t| {
        if (n == 0 or t >= schema.entityCount() or !parser_file.isSourceBackedTopologyName(schema.entityName(@intCast(t)))) continue;
        total += @intCast(n);
    }
    return total;
}

/// Patched (replaced, appended or bulk) live source-backed rows, in saved order.
pub fn patchedTopology(a: std.mem.Allocator, borrow: *const pin.Borrow, source_backed: []const bool) ![]pin.Row {
    return patchedSourceBacked(a, borrow, source_backed, false);
}

fn patchedSourceBacked(a: std.mem.Allocator, borrow: *const pin.Borrow, source_backed: []const bool, include_omitted: bool) ![]pin.Row {
    var out: std.ArrayList(pin.Row) = .empty;
    errdefer out.deinit(a);
    const o = borrow.snapshot.reader.overlay orelse return out.toOwnedSlice(a);
    const schema = borrow.schema();
    if (o.touched.bit_length != 0) {
        var touched = o.touched.iterator(.{});
        while (touched.next()) |raw| {
            const row = borrow.rowAt(@intCast(raw)) orelse continue;
            if (isBacked(source_backed, row.type_id) or (include_omitted and omitFromFull(schema, row.type_id, borrow.record(row)))) {
                try out.append(a, row);
            }
        }
    }
    var appended = borrow.rows();
    appended.slot = appended.base_rows;
    while (try appended.next()) |row| {
        if (isBacked(source_backed, row.type_id) or (include_omitted and omitFromFull(schema, row.type_id, borrow.record(row)))) {
            try out.append(a, row);
        }
    }
    return out.toOwnedSlice(a);
}

/// Project every live row in saved order. In window mode the window holds
/// every base row as one identity-numbered block plus the patched
/// source-backed and omitted rows; it is built only when a patched body lies
/// outside its own base record (otherwise the base store serves). A touched
/// row whose body is its own base record reads that record in the block.
pub fn projectFull(a: std.mem.Allocator, file: *IfcFile, borrow: *const pin.Borrow, mode: TopologyMode, window: *?Window) !void {
    var setup = try FullSetup.init(a, borrow, mode, window, true);
    defer setup.deinit(a);
    var rows = setup.rows(borrow);
    rows.skip_omitted = true;
    const semantic = try semanticCount(a, borrow);
    try file.loadFromLiveRows(setup.store, borrow.schemaName(), &rows, .{
        .max_id = maxLiveId(borrow),
        .rows = borrow.count(),
        .semantic_hint = semantic,
        .topology_hint = borrow.count() -| semantic,
        .dense_rows = true,
        .type_capacity = setup.table.len,
    });
}

/// The store and patched-row map of a full projection: the base store, or
/// in window mode (when a patched source-backed row exists outside its base
/// record) a `Window` holding every base row as one identity-numbered block
/// plus the patched bodies.
const FullSetup = struct {
    table: []bool,
    store: *const RecordStore,
    patched_map: roles.LiveMap(u32, u32) = .empty,
    leading_row: u32 = 0,
    mode: TopologyMode,

    fn init(a: std.mem.Allocator, borrow: *const pin.Borrow, mode: TopologyMode, window: *?Window, include_omitted: bool) !FullSetup {
        const table = try sourceBackedTypes(a, borrow);
        errdefer a.free(table);
        const base = borrow.snapshot.reader.file;
        var self: FullSetup = .{ .table = table, .store = base, .mode = mode };
        errdefer self.patched_map.deinit(a);
        if (mode == .window) {
            const patched = try patchedSourceBacked(a, borrow, table, include_omitted);
            defer a.free(patched);
            if (patched.len != 0) {
                var spans: std.ArrayList(Window.Span) = try .initCapacity(a, patched.len);
                defer spans.deinit(a);
                var own_rows = try std.DynamicBitSetUnmanaged.initEmpty(a, patched.len);
                defer own_rows.deinit(a);
                for (patched, 0..) |row, i| {
                    const span = Window.patchedSpan(borrow, row, @intCast(i));
                    if (Window.ownBaseRecord(base, row.slot, row, span)) own_rows.set(i) else spans.appendAssumeCapacity(span);
                }
                if (spans.items.len != 0) {
                    wasm_sort.sortUnstable(Window.Span, spans.items, {}, Window.byAddress);
                    const row_of = try a.alloc(u32, patched.len);
                    defer a.free(row_of);
                    var sorted: Window.Spans = .{ .base = base, .borrow = borrow, .patched = spans.items };
                    window.* = try Window.layout(a, base, @intCast(base.count()), &sorted, row_of, @intCast(spans.items.len));
                    self.leading_row = window.*.?.leading_row;
                    try self.patched_map.ensureTotalCapacity(a, @intCast(patched.len));
                    for (patched, row_of, 0..) |row, w, i| self.patched_map.putAssumeCapacity(row.slot, if (own_rows.isSet(i)) self.leading_row + row.slot else w);
                    self.store = &window.*.?.store;
                } else {
                    // Every patched row is its own base record (e.g. undo of delete):
                    // resolve directly in the base store without building a window copy.
                    try self.patched_map.ensureTotalCapacity(a, @intCast(patched.len));
                    for (patched) |row| self.patched_map.putAssumeCapacity(row.slot, row.slot);
                }
            }
        }
        return self;
    }

    fn deinit(self: *FullSetup, a: std.mem.Allocator) void {
        self.patched_map.deinit(a);
        a.free(self.table);
    }

    fn rows(self: *const FullSetup, borrow: *const pin.Borrow) FullRows {
        return .{ .borrow = borrow, .source_backed = self.table, .rows = borrow.rows(), .patched = if (self.mode == .window) &self.patched_map else null, .leading_row = self.leading_row };
    }
};

/// Full rows reduced to their ID-table entries: no semantic row is parsed.
/// With dense IDs a semantic row with a store row is recorded as the full
/// projection records it, unless `topology_only` (native hook: semantic
/// lookups then reach the hook, which counts those outside a window).
const TableRows = struct {
    full: FullRows,
    dense: bool,
    topology_only: bool,

    pub fn next(self: *TableRows) !?parser_file.LiveRow {
        while (try self.full.next()) |row| {
            if (row.source_backed) return row;
            if (!self.dense or self.topology_only or row.base_row == null) continue;
            var entry = row;
            entry.source_backed = true;
            entry.record = "";
            return entry;
        }
        return null;
    }
};

/// Geometry stream (M6): load `file` with only the ID-to-row table of a full
/// projection of the pinned revision, in one pass and without parsing a
/// semantic row. `cursorById` on a file lent this table (`record_rows` or
/// `record_rows_sparse`) answers exactly as on the full projection. In
/// window mode `window` receives the full `Window` when a patched
/// source-backed row exists; the table addresses `file.record_store`.
pub fn projectRowTable(a: std.mem.Allocator, file: *IfcFile, borrow: *const pin.Borrow, mode: TopologyMode, window: *?Window, topology_only: bool) !void {
    var setup = try FullSetup.init(a, borrow, mode, window, false);
    defer setup.deinit(a);
    const topology = try topologyCount(a, borrow);
    const max_id = maxLiveId(borrow);
    const count: usize = borrow.count();
    // The same density decision `loadFromLiveRows` takes for these bounds.
    const limit = std.math.mul(usize, count, 2) catch std.math.maxInt(usize);
    const dense = max_id < std.math.maxInt(usize) and @as(usize, @intCast(max_id)) <= limit;
    if (!dense) {
        var rows: TableRows = .{ .full = setup.rows(borrow), .dense = false, .topology_only = topology_only };
        return file.loadFromLiveRows(setup.store, borrow.schemaName(), &rows, .{ .max_id = max_id, .rows = count, .semantic_hint = 0, .topology_hint = topology, .dense_rows = true, .type_capacity = setup.table.len });
    }
    // Dense: the touched and appended rows through the projection loader,
    // then the unedited base rows straight from the store's columns (the
    // entries `FullRows` gives them), without a row view each.
    var changed: ChangedRows = .{ .borrow = borrow, .source_backed = setup.table, .patched = if (setup.mode == .window) &setup.patched_map else null };
    if (borrow.snapshot.reader.overlay) |o| if (o.touched.bit_length != 0) {
        changed.touched = o.touched.iterator(.{});
    };
    changed.appended = borrow.rows();
    changed.appended.slot = changed.appended.base_rows;
    try file.loadFromLiveRows(setup.store, borrow.schemaName(), &changed, .{ .max_id = max_id, .rows = count, .semantic_hint = 0, .topology_hint = topology, .dense_rows = true, .type_capacity = setup.table.len });
    std.debug.assert(file.record_rows.len == @as(usize, @intCast(max_id)) + 1);
    const store = borrow.snapshot.reader.file;
    const base_rows = changed.appended.base_rows;
    for (0..base_rows) |raw| {
        const slot: u32 = @intCast(raw);
        if (slot & 0xfffff == 0) try borrow.check();
        if (!Topology.unedited(borrow, slot)) continue;
        const type_id = store.type_ids[slot];
        if (type_id >= setup.table.len or (topology_only and !setup.table[type_id])) continue;
        file.record_rows[@intCast(store.express_ids.at(slot))] = setup.leading_row + slot;
    }
}

/// The touched and appended rows of a full projection, as `FullRows` gives
/// them, reduced to ID-table entries (`TableRows` with dense IDs).
const ChangedRows = struct {
    borrow: *const pin.Borrow,
    source_backed: []const bool,
    patched: ?*const roles.LiveMap(u32, u32),
    touched: ?std.DynamicBitSetUnmanaged.Iterator(.{}) = null,
    appended: pin.Rows = undefined,

    pub fn next(self: *ChangedRows) !?parser_file.LiveRow {
        while (true) {
            var row: pin.Row = undefined;
            if (self.touched) |*bits| {
                const raw = bits.next() orelse {
                    self.touched = null;
                    continue;
                };
                row = self.borrow.rowAt(@intCast(raw)) orelse continue;
            } else {
                row = try self.appended.next() orelse return null;
            }
            var live = liveRow(self.borrow, self.source_backed, row);
            if (live.source_backed and live.base_row == null) if (self.patched) |map| {
                live.base_row = map.get(row.slot);
            };
            // A semantic row here has no store row: nothing to record.
            if (!live.source_backed or live.base_row == null) continue;
            return live;
        }
    }
};

/// Bytes the full `Window` of a revision with `patched` source-backed rows
/// would hold (`Window.bytes`), without building it.
pub fn fullWindowBytes(borrow: *const pin.Borrow, patched: usize) u64 {
    const base = borrow.snapshot.reader.file;
    const rows: u64 = @as(u64, base.count()) + 2 * @as(u64, patched);
    const wide = base.max_express_id > std.math.maxInt(u32) or maxLiveId(borrow) > std.math.maxInt(u32);
    return (rows + 1) * @sizeOf(u32) + rows * (if (wide) @as(u64, @sizeOf(u64)) else @sizeOf(u32)) + rows * @sizeOf(u16);
}

/// Per schema type: whether the projection reads it through cursors.
pub fn sourceBackedTable(a: std.mem.Allocator, borrow: *const pin.Borrow) ![]bool {
    return sourceBackedTypes(a, borrow);
}

/// Closure slots in saved order: semantic rows only (hook mode), or every
/// visited row (window mode, which gives each one a window row).
pub fn closureSlots(a: std.mem.Allocator, borrow: *const pin.Borrow, visited: *const std.DynamicBitSetUnmanaged, include_topology: bool) ![]u32 {
    var slots: std.ArrayList(u32) = .empty;
    errdefer slots.deinit(a);
    const base_rows = borrow.rows().base_rows;
    var it = visited.iterator(.{});
    while (it.next()) |raw| {
        if (raw >= base_rows) break;
        const slot: u32 = @intCast(raw);
        const row = borrow.rowAt(slot) orelse continue;
        if (!include_topology and parser_file.isSourceBackedTopologyName(borrow.schema().entityName(row.type_id))) continue;
        try slots.append(a, slot);
    }
    if (borrow.snapshot.overlay() != null) {
        var appended = borrow.rows();
        appended.slot = base_rows;
        while (try appended.next()) |row| {
            if (!visited.isSet(row.slot)) continue;
            if (!include_topology and parser_file.isSourceBackedTopologyName(borrow.schema().entityName(row.type_id))) continue;
            try slots.append(a, row.slot);
        }
    }
    return slots.toOwnedSlice(a);
}

/// Window over the given closure slots: unedited base rows (ascending slots,
/// so ascending addresses) merged on the fly with the few patched bodies
/// (sorted by address). Only the patched spans are materialised.
pub fn slotWindow(a: std.mem.Allocator, borrow: *const pin.Borrow, slots: []const u32, row_of: []u32) !Window {
    const base = borrow.snapshot.reader.file;
    var patched: std.ArrayList(Window.Span) = .empty;
    defer patched.deinit(a);
    for (slots, 0..) |slot, i| {
        if (Topology.unedited(borrow, slot)) continue;
        const row = borrow.rowAt(slot) orelse continue;
        try patched.append(a, Window.patchedSpan(borrow, row, @intCast(i)));
    }
    wasm_sort.sortUnstable(Window.Span, patched.items, {}, Window.byAddress);
    var spans: Window.Spans = .{ .base = base, .borrow = borrow, .slots = slots, .patched = patched.items };
    return Window.layout(a, base, 0, &spans, row_of, @intCast(patched.items.len));
}

pub fn projectSlots(a: std.mem.Allocator, file: *IfcFile, borrow: *const pin.Borrow, slots: []const u32, topology: ?*Topology, window_rows: ?[]const u32, store: *const RecordStore) !void {
    const table = try sourceBackedTypes(a, borrow);
    defer a.free(table);
    var rows: SlotRows = .{ .borrow = borrow, .source_backed = table, .slots = slots, .window_rows = window_rows };
    // Window mode lists topology slots too; size the semantic columns for
    // the semantic rows only.
    var semantic: usize = slots.len;
    if (window_rows != null) {
        semantic = 0;
        for (slots) |slot| {
            const row = borrow.rowAt(slot) orelse continue;
            if (!isBacked(table, row.type_id)) semantic += 1;
        }
    }
    try file.loadFromLiveRows(store, borrow.schemaName(), &rows, .{
        .max_id = maxLiveId(borrow),
        .rows = slots.len,
        .semantic_hint = semantic,
        .topology_hint = if (window_rows != null) slots.len - semantic else 0,
        // Window rows are recorded in the ID tables (dense when the IDs are,
        // sparse otherwise); hook mode resolves every topology lookup lazily.
        .dense_rows = window_rows != null,
        .type_capacity = table.len,
    });
    if (topology) |t| t.scoped = file;
}

/// The prepared-geometry `model` interface over a pinned revision. Entity
/// indices are owner slots; render storage reports full Express IDs.
pub const Lookup = struct {
    borrow: *const pin.Borrow,

    pub fn indexOfExpressId(self: Lookup, id: u64) u32 {
        return (self.borrow.byId(id) orelse return std.math.maxInt(u32)).slot;
    }
    pub fn expressIdAt(self: Lookup, slot: u32) u64 {
        return self.borrow.snapshot.reader.idAt(slot);
    }
    pub fn typeIdAt(self: Lookup, slot: u32) u16 {
        return self.borrow.snapshot.reader.liveType(slot) orelse std.math.maxInt(u16);
    }
};

pub const Scope = union(enum) {
    /// Every product in scope, from a full live projection.
    full,
    /// The requested IDs only, from the role-scoped closure.
    selected: []const u64,
    /// The requested IDs from a full live projection (reference path).
    selected_full: []const u64,
};

pub const Options = struct {
    clash_translations: bool = false,
    flags: u32,
    scope: Scope,
    quality: ?curve_quality.Options = null,
    report: ?*diagnostics.Report = null,
    cancellation: ?*const std.atomic.Value(u32) = null,
    /// Required for `.selected`.
    index: ?roles.View = null,
    topology: TopologyMode = default_topology,
    /// Test-only negative control passed to the closure.
    omit_roles: roles.RoleMask = 0,
    /// Called between projection and render, for fault injection and phase timing.
    phase: ?struct { context: *anyopaque, call: *const fn (*anyopaque, Phase) anyerror!void } = null,
    /// Receives the statistics on success and on failure.
    stats: ?*Stats = null,
    /// M6 B1: the displayed scene's frame (fixed) or the frame to capture.
    frame: ?*RenderFrame = null,
    /// M6 B1: run the mapped-mesh cache enabled from the start, as the
    /// displayed full scene did, when the preflight alone would not.
    force_cache: bool = false,
};

pub const Phase = enum { closure, projection, render };

/// Normal preparation mode of the output. Only the legacy cached mode exists:
/// cached mapped normals depend on the mapped-mesh cache admission below.
pub const NormalMode = enum(u8) { legacy_cached = 1 };

/// Scene-compatibility record for the mapped-mesh cache. Two preparations of
/// the same products have bit-identical mapped normals only when their
/// `preflight_enabled` agree (and no eviction or bailout differs). A scene
/// patcher compares the record of its displayed scene with `admissionOf` for
/// the target revision and routes a change to a full refresh.
pub const Admission = struct {
    normal_mode: NormalMode = .legacy_cached,
    mapped_items: u64 = 0,
    representation_maps: u64 = 0,
    preflight_enabled: bool = false,
    /// Set after a preparation: the cache ran enabled to the end.
    enabled: bool = false,
    bailed_out: bool = false,
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,

    /// Whether a scene prepared under `self` can be patched with products
    /// prepared under `other` without a full refresh.
    pub fn compatible(self: Admission, other: Admission) bool {
        return self.normal_mode == other.normal_mode and self.preflight_enabled == other.preflight_enabled;
    }
};

/// The whole-revision cache preflight of a pinned revision, without preparing.
pub fn admissionOf(borrow: *const pin.Borrow) Admission {
    const reader = &borrow.snapshot.reader;
    const schema = borrow.schema();
    const mapped: u64 = if (schema.entityIndex("IFCMAPPEDITEM")) |t| reader.typeSelectionCount(t, false) else 0;
    const maps: u64 = if (schema.entityIndex("IFCREPRESENTATIONMAP")) |t| reader.typeSelectionCount(t, false) else 0;
    return .{ .mapped_items = mapped, .representation_maps = maps, .preflight_enabled = MapMeshCache.preflightAdmits(@intCast(mapped), @intCast(maps)) };
}

pub const Stats = struct {
    topology: TopologyMode = default_topology,
    closure_rows: u64 = 0,
    inverse_edges: u64 = 0,
    unresolved_references: u64 = 0,
    projected_rows: u64 = 0,
    patched_rows: u64 = 0,
    /// Window mode: rows and bytes of the per-preparation window store.
    window_rows: u64 = 0,
    window_gap_rows: u64 = 0,
    window_bytes: u64 = 0,
    /// Hook mode only: semantic rows the renderer looked up outside the
    /// scoped projection, and undeclared whole-type reads of it.
    out_of_profile: u64 = 0,
    first_out_of_profile: u64 = 0,
    undeclared_by_type: u64 = 0,
    /// Requested bytes of the live projection, window and selection
    /// (`live_geometry.Batches`).
    projection_bytes: u64 = 0,
    /// Requested-byte high water of the whole live operation, refused or
    /// not (`live_geometry`).
    peak_bytes: u64 = 0,
    admission: Admission = .{},
};

pub fn Prepared(comptime Impl: type) type {
    return struct { result: Impl.Result, stats: Stats };
}

/// The live projection of one pinned revision for one scope, with its
/// topology resolver. Address-stable once `init` returns (the hook and the
/// window point into it): initialise it in place.
pub const Projection = struct {
    allocator: std.mem.Allocator,
    borrow: *const pin.Borrow,
    mode: TopologyMode,
    file: IfcFile,
    topology: Topology,
    window: ?Window = null,
    slots: []u32 = &.{},
    window_rows: []u32 = &.{},
    stats: Stats,

    pub const PhaseHook = struct { context: *anyopaque, call: *const fn (*anyopaque, Phase) anyerror!void };

    pub const Init = struct {
        scope: Scope,
        index: ?roles.View = null,
        topology: TopologyMode = default_topology,
        cancellation: ?*const std.atomic.Value(u32) = null,
        omit_roles: roles.RoleMask = 0,
        /// Leave out products that need an unreadable record, instead of failing.
        best_effort: bool = true,
        phase: ?PhaseHook = null,
    };

    /// On failure nothing is held; `stats` reports what was measured.
    pub fn init(self: *Projection, allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Init, stats_out: *Stats) !void {
        const hook = options.topology == .hook;
        stats_out.* = .{ .topology = options.topology };
        if (hook and !parser_file.live_hook) return error.InvalidOptions;
        self.* = .{ .allocator = allocator, .borrow = borrow, .mode = options.topology, .file = IfcFile.init(allocator, "live-revision.ifc"), .topology = undefined, .stats = .{ .topology = options.topology } };
        self.topology.init(allocator, borrow);
        errdefer {
            stats_out.* = self.stats;
            self.deinit();
        }
        const stats = &self.stats;
        self.file.damage = try damageOf(allocator, borrow);
        try self.file.usable(options.best_effort);
        switch (options.scope) {
            .full, .selected_full => try projectFull(allocator, &self.file, borrow, options.topology, &self.window),
            .selected => |ids| {
                const view = options.index orelse return error.InvalidOptions;
                var visited = try roles.closure(allocator, view, ids, .{ .roles = roles.renderMask(), .cancellation = options.cancellation, .omit = options.omit_roles, .expand_leaves = !hook });
                defer visited.deinit(allocator);
                stats.closure_rows = visited.visited_rows;
                stats.inverse_edges = visited.inverse_edges;
                stats.unresolved_references = visited.unresolved;
                if (options.phase) |p| try p.call(p.context, .closure);
                self.slots = try closureSlots(allocator, borrow, &visited.visited, !hook);
                if (hook) {
                    try projectSlots(allocator, &self.file, borrow, self.slots, &self.topology, null, borrow.snapshot.reader.file);
                } else {
                    self.window_rows = try allocator.alloc(u32, self.slots.len);
                    self.window = try slotWindow(allocator, borrow, self.slots, self.window_rows);
                    try projectSlots(allocator, &self.file, borrow, self.slots, null, self.window_rows, &self.window.?.store);
                }
                // Neither is read once the projection is loaded: free them
                // before the render, which is where the peak falls.
                allocator.free(self.window_rows);
                self.window_rows = &.{};
                allocator.free(self.slots);
                self.slots = &.{};
            },
        }
        if (self.file.damage) |damage| try damage.settle(&self.file);
        if (self.window) |*w| {
            stats.window_rows = w.rows;
            stats.window_gap_rows = w.gap_rows;
            stats.window_bytes = w.bytes();
            stats.patched_rows = w.patched;
        }
        stats.projected_rows = self.file.instanceCount();
        stats.admission = admissionOf(borrow);
        if (options.phase) |p| try p.call(p.context, .projection);
        stats_out.* = self.stats;
    }

    pub fn deinit(self: *Projection) void {
        self.file.deinit();
        if (self.window) |*w| w.deinit();
        self.allocator.free(self.slots);
        self.allocator.free(self.window_rows);
        self.topology.deinit();
        self.* = undefined;
    }

    /// Bind the native hook for the duration of a render on this thread.
    /// Returns the binding to restore; WASM and window mode bind nothing.
    pub fn bind(self: *Projection) ?parser_file.LiveBinding {
        if (comptime parser_file.live_hook) if (self.mode == .hook) return parser_file.bindLive(&self.file, &self.topology.live);
        return null;
    }

    pub fn unbind(self: *Projection, previous: ?parser_file.LiveBinding) void {
        if (comptime parser_file.live_hook) if (self.mode == .hook) parser_file.restoreLive(previous);
    }

    /// Hook-mode accounting after a render; a coverage gap is an error.
    pub fn finish(self: *Projection) !void {
        if (self.topology.allocation_failed) return error.OutOfMemory;
        if (self.mode != .hook) return;
        self.stats.patched_rows = self.topology.patchedRows();
        self.stats.out_of_profile = self.topology.out_of_profile;
        self.stats.first_out_of_profile = self.topology.first_out_of_profile;
        self.stats.undeclared_by_type = self.topology.undeclared_by_type;
        if (self.topology.out_of_profile != 0 or self.topology.undeclared_by_type != 0) return error.CoverageIncomplete;
    }

    /// Whole-revision mapped counts for cache admission.
    pub fn mappedItems(self: *const Projection) usize {
        return @intCast(self.stats.admission.mapped_items);
    }
    pub fn representationMaps(self: *const Projection) usize {
        return @intCast(self.stats.admission.representation_maps);
    }
};

/// Prepare render data for a pinned revision with `Impl` (native or WASM
/// prepared-geometry implementation). `allocator` backs the result and the
/// transient projection; both are released or owned by the caller on success.
///
/// A coverage gap (hook mode: a semantic lookup or whole-type read outside
/// the scoped profile) fails with `CoverageIncomplete` and frees the result.
pub fn prepare(comptime Impl: type, allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Options) !Prepared(Impl) {
    var stats: Stats = .{ .topology = options.topology };
    defer if (options.stats) |out| {
        out.* = stats;
    };
    var projection: Projection = undefined;
    try projection.init(allocator, borrow, .{
        .scope = options.scope,
        .index = options.index,
        .topology = options.topology,
        .cancellation = options.cancellation,
        .omit_roles = options.omit_roles,
        .best_effort = if (options.report) |report| report.mode == .best_effort else true,
        .phase = if (options.phase) |p| .{ .context = p.context, .call = p.call } else null,
    }, &stats);
    defer projection.deinit();
    const selection: ?[]const u64 = switch (options.scope) {
        .full => null,
        .selected, .selected_full => |ids| ids,
    };
    const preflight = projection.stats.admission;
    var outcome: Impl.CacheOutcome = .{};
    const previous = projection.bind();
    const built = build(Impl, allocator, &projection.file, borrow, options, selection, .{ .mapped_items = projection.mappedItems(), .representation_maps = projection.representationMaps(), .force_cache = options.force_cache }, &outcome);
    projection.unbind(previous);
    projection.stats.admission = withOutcome(preflight, outcome);
    stats = projection.stats;
    var result = try built;
    errdefer result.render_storage.deinit(allocator);
    projection.finish() catch |err| {
        stats = projection.stats;
        return err;
    };
    stats = projection.stats;
    if (options.phase) |p| try p.call(p.context, .render);
    return .{ .result = result, .stats = stats };
}

fn withOutcome(preflight: Admission, outcome: anytype) Admission {
    var out = preflight;
    out.enabled = outcome.enabled;
    out.bailed_out = outcome.bailed_out;
    out.hits = outcome.hits;
    out.misses = outcome.misses;
    out.evictions = outcome.evictions;
    return out;
}

fn build(comptime Impl: type, allocator: std.mem.Allocator, file: *IfcFile, borrow: *const pin.Borrow, options: Options, selection: ?[]const u64, counts: Impl.MappedCounts, outcome: *Impl.CacheOutcome) !Impl.Result {
    return Impl.buildScoped(allocator, file, Lookup{ .borrow = borrow }, options.flags, options.cancellation, selection, options.report, options.quality, counts, outcome, options.frame, .{ .clash_translations = options.clash_translations }) catch |err| {
        if (options.report) |r| switch (err) {
            error.OutOfMemory => r.fatal(.out_of_memory),
            error.GeometryTooLarge => r.fatal(.resource_limit),
            error.Cancelled => r.fatal(.cancelled),
            else => {},
        };
        return err;
    };
}
