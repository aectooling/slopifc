//! Zig-internal STEP overlay. Mutations stage privately; commit cannot allocate
//! after publication begins. Logs retain both states, including original bodies.
const std = @import("std");
const wasm_sort = @import("../wasm_sort.zig");
const storage = @import("arena.zig");
const memory = @import("memory.zig");
pub const bulk = @import("bulk_records.zig");
const intern = @import("authoring_intern.zig");
pub const reference = @import("reference_index.zig");
pub const delete_index = @import("delete_index.zig");
const RecordStore = @import("../parser/record_store.zig").RecordStore;
const Schema = @import("../schema/metadata.zig").Schema;
const step_tokens = @import("../parser/step_tokenizer.zig");
const Tokenizer = step_tokens.LazyTokenizer;
const parameters = @import("../parser/entity_instance.zig");
const AttrIterator = @import("../parser/record_store.zig").AttrIterator;

pub const values = @import("value.zig");
const checks = @import("checks.zig");
pub const unknown_type = std.math.maxInt(u16);
pub const CheckMode = enum { ordinary, attributes, constructed_valid };
pub const CheckSpec = struct {
    mode: CheckMode,
    typed_create: bool = false,
    first_attribute_change: usize = 0,
};
pub const Base = struct {
    store: *const RecordStore,
    schema: Schema,
    /// Borrow the owner's existing ID resolver (e.g. WASM's sorted ID index).
    lookup: ?struct { context: *const anyopaque, rowForId: *const fn (*const anyopaque, u64) ?u32 } = null,
    pub fn schemaBound(self: Base) bool {
        return self.store.type_name_fn != null;
    }
    pub fn entityType(self: Base, name: []const u8) ?u16 {
        return if (self.schemaBound()) self.schema.entityIndex(name) else null;
    }
    pub fn baseRowForId(self: Base, id: u64) ?u32 {
        if (self.lookup) |resolver| return resolver.rowForId(resolver.context, id);
        // Reuse an already-ascending ID column without any setup. A bare
        // RecordStore may be unordered; on a binary-search miss fall back to
        // a linear scan instead of constructing a second whole-file index.
        var lo: usize = 0;
        var hi = self.store.count();
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const candidate = self.store.express_ids.at(mid);
            if (candidate == id) return @intCast(mid);
            if (candidate < id) lo = mid + 1 else hi = mid;
        }
        for (0..self.store.count()) |row| if (self.store.express_ids.at(row) == id) return @intCast(row);
        return null;
    }
};
pub const BodyHandle = union(enum) { base: u32, arena: storage.Handle };
pub const Entry = struct { type_id: u16, handle: BodyHandle, len: u32 };
pub const HeaderPatch = struct { start: usize, end: usize, body: Entry };
const HeaderChange = struct { previous: ?HeaderPatch, next: HeaderPatch };
pub const State = union(enum) {
    inactive,
    deleted,
    record: Entry,
    pub fn live(self: State) bool {
        return self == .record;
    }
};
pub const Operation = enum { create, replace, delete };
/// Host-facing context for a columnar builder refusal. Columns use the SDK's
/// camel-case names, such as `placements.axes`; entity is 0 when no ID applies.
/// `ring` indexes the swept-solid ring offsets column (the batch-wide ring
/// index, not the ring's position within its row).
pub const BuilderFailure = struct {
    pub const DetailKind = enum { none, value, message };

    row: ?u32 = null,
    column: []const u8 = "",
    entity: u64 = 0,
    entity_type: []const u8 = "",
    detail_buf: [256]u8 = undefined,
    detail_len: u16 = 0,
    detail_kind: DetailKind = .none,
    required_bytes: u64 = 0,
    ring: ?u32 = null,
    table_row: ?u32 = null,

    fn setDetail(self: BuilderFailure, text: []const u8, kind: DetailKind) BuilderFailure {
        var out = self;
        if (text.len == 0) {
            out.detail_len = 0;
            out.detail_kind = .none;
            return out;
        }
        if (text.len <= out.detail_buf.len) {
            @memcpy(out.detail_buf[0..text.len], text);
            out.detail_len = @intCast(text.len);
        } else {
            // Cut at a valid UTF-8 codepoint boundary and append "..." so long
            // identifiers or attribute lists are never silently clipped.
            var n: usize = out.detail_buf.len - 3;
            while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
            @memcpy(out.detail_buf[0..n], text[0..n]);
            @memcpy(out.detail_buf[n..][0..3], "...");
            out.detail_len = @intCast(n + 3);
        }
        out.detail_kind = kind;
        return out;
    }

    pub fn withDetail(self: BuilderFailure, text: []const u8) BuilderFailure {
        return self.setDetail(text, .value);
    }

    pub fn withMessage(self: BuilderFailure, text: []const u8) BuilderFailure {
        return self.setDetail(text, .message);
    }

    pub fn detailText(self: *const BuilderFailure) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};
pub const Change = struct { entity: u64, row: u32, previous: State, next: State, operation: Operation, revision: u64 = 0 };
pub const Summary = struct {
    revision: u64,
    touched_ids: []const u64,
    relationship_records_changed: bool,
    geometry_affecting_changed: bool,
    created_range: ?bulk.IdRange = null,
};
pub const InternDelta = struct {
    key: intern.Key,
    before: ?intern.Entry,
    after: ?intern.Entry,
};
pub const Transaction = struct {
    parent: ?usize,
    changes: std.ArrayList(Change),
    ids: std.ArrayList(u64),
    intern_deltas: []InternDelta = &.{},
    relationships: bool,
    geometry: bool,
    visibility: bool = false,
    header: ?HeaderChange = null,
    bulk_index: ?usize = null,
};
const Range = struct { first: u64, last: u64 };
const SlotRange = struct {
    first: u64,
    last: u64,
    slot_base: u32,
    fn extends(self: SlotRange, id: u64, row: u32) bool {
        return self.last != std.math.maxInt(u64) and id == self.last + 1 and
            @as(u64, self.slot_base) + (self.last - self.first) + 1 == row;
    }
};
const Created = struct {
    id: u64,
    row: u32,
    fn lessThan(_: void, a: Created, b: Created) bool {
        return a.id < b.id;
    }
};
const Pending = struct {
    mark: storage.Arena.Mark,
    reference_mark: u64,
    changes: std.ArrayList(Change) = .empty,
    ids: std.ArrayList(u64) = .empty,
    ranges: std.ArrayList(Range) = .empty,
    latest: @import("map.zig").Map(u32, usize) = .empty,
    created: std.ArrayList(Created) = .empty,
    created_by_id: @import("map.zig").Map(u64, u32) = .empty,
    created_in_id_order: bool = true,
    checked: @import("map.zig").Map(u32, CheckSpec) = .empty,
    attribute_changes: @import("map.zig").Map(u64, usize) = .empty,
    host_ids: @import("map.zig").Map(u64, void) = .empty,
    has_deletes: bool = false,
    header: ?HeaderPatch = null,
    bulk_batch: ?bulk.Batch = null,
    private_reservation: ?struct { next: u64, first: ?u64, exhausted: bool, arena: storage.Arena.PrivateMark } = null,
    compose_builders: bool = false,
    test_output_limit: if (@import("builtin").is_test) u32 else void = if (@import("builtin").is_test) std.math.maxInt(u32) else {},
    /// Longest escaped string token written by a bulk builder in this transaction.
    bulk_text_bytes: usize = 0,
    /// Interned primitives staged by composed builders in this transaction so
    /// subsequent builders in the same transaction reuse them cleanly.
    staged_interns: intern.Cache = .empty,
    /// Reverse index for `staged_interns` (row -> key) so replacing or deleting
    /// a staged interned row in the same transaction evicts it in O(1).
    staged_intern_rows: @import("map.zig").Map(u32, intern.Key) = .empty,
    /// Distinct committed intern rows modified or deleted in this transaction.
    shadowed_interns: usize = 0,

    fn deinitIndexes(self: *Pending, allocator: std.mem.Allocator) void {
        self.checked.deinit(allocator);
        self.attribute_changes.deinit(allocator);
        self.host_ids.deinit(allocator);
        self.ranges.deinit(allocator);
        self.latest.deinit(allocator);
        self.created.deinit(allocator);
        self.created_by_id.deinit(allocator);
        self.staged_interns.deinit(allocator);
        self.staged_intern_rows.deinit(allocator);
    }
};

pub const EditOverlay = struct {
    pub const BulkCancellation = RecordStore.Cancellation;
    allocator: std.mem.Allocator,
    arena: storage.Arena,
    base_rows: u32,
    live_count: u32,
    /// Touched base slots (including tombstones) plus live appended slots.
    /// Maintained by publication/undo/redo; never scan to permit base reads.
    live_changes: u32 = 0,
    touched: std.DynamicBitSetUnmanaged = .{},
    touched_map: @import("map.zig").Map(u32, State) = .empty,
    appended: std.ArrayList(State) = .empty,
    appended_ids: std.ArrayList(u64) = .empty,
    bulk_batches: std.ArrayList(bulk.Batch) = .empty,
    bulk_rows: u32 = 0,
    authoring_interns: intern.Cache = .empty,
    /// Reverse index for non-bulk interned rows (from composed transactions)
    /// so subsequent edits, deletes, or undo evict stale cache entries.
    authoring_intern_rows: @import("map.zig").Map(u32, intern.Key) = .empty,
    /// A hint only. BIM commands verify the live graph before sharing a style.
    body_styles: std.AutoHashMapUnmanaged([5]u64, u64) = .empty,
    bulk_overrides: @import("map.zig").Map(u32, State) = .empty,
    id_ranges: std.ArrayList(SlotRange) = .empty,
    per_type_appended: @import("map.zig").Map(u16, std.ArrayList(u32)) = .empty,
    type_memberships: @import("map.zig").Map(u64, void) = .empty,
    first_new_id: ?u64 = null,
    next_id: u64 = 0,
    ids_exhausted: bool = false,
    /// Scan the base at most once; stage each new body into the running maximum.
    highest_base_reference: ?u64 = null,
    highest_overlay_reference: u64 = 0,
    pending: ?Pending = null,
    history: std.ArrayList(Transaction) = .empty,
    timeline: std.ArrayList(usize) = .empty,
    cursor: usize = 0,
    revision: u64 = 0,
    /// Separate from content revisions: clear relocates borrowed body storage.
    storage_generation: u64 = 0,
    save_head: ?usize = null,
    /// The acknowledged download is independent of undo branches/history.
    saved_states: @import("map.zig").Map(u32, State) = .empty,
    header: ?HeaderPatch = null,
    saved_header: ?HeaderPatch = null,
    saved_revision: u64 = 0,
    /// Revision of the last naming/ownership change. Scalar values do not
    /// invalidate the native visibility cohorts derived from reference edges.
    visibility_revision: u64 = 0,
    /// Clearing an unsaved head must not turn the new empty history into a save.
    unsaved_baseline: bool = false,
    /// Retained after abort for precise host diagnostics; cleared by begin.
    last_write_failure: ?checks.Failure = null,
    /// Row, column and entity context of the last builder refusal; cleared by begin.
    last_builder_failure: ?BuilderFailure = null,
    /// Polled by the core builders between chunks of one batch. An adapter
    /// sets it for the duration of a builder call; `null` never cancels.
    bulk_cancellation: ?BulkCancellation = null,
    /// All affected mandatory inverses for a safe-delete RequiredInverse failure.
    last_required_inverses: []const checks.RequiredInverse = &.{},
    last_delete_refusal: ?*@import("delete_check.zig").Refusal = null,
    complete_delete_refusal: bool = false,
    reference_index: ?reference.Index = null,
    guid_index: @import("guid_index.zig").Index = .{},
    /// Keep the GlobalId map after edits, not only after appends. Only an
    /// owner without a memory cap may set this: under a cap the retained map
    /// takes headroom that pins and reads had after an edit dropped it.
    keep_guid_index: bool = false,
    /// Optional complete base index for delete checks, built on request or
    /// after repeated full scans.
    delete_cache: ?delete_index.Cache = null,
    delete_fallback_scans: u64 = 0,
    delete_scanned_bodies: u64 = 0,
    /// Rows to relink at the next sync: `reference_dirty` deduplicates,
    /// `reference_dirty_rows` lists them densely so sync is linear in them.
    reference_dirty: @import("map.zig").Map(u32, void) = .empty,
    reference_dirty_rows: std.ArrayList(u32) = .empty,
    /// Rows removed from `reference_dirty` since it was last cleared: its
    /// tombstones. Clearing once they reach an eighth of its capacity keeps
    /// the set's size bounded at amortized constant cost per row.
    reference_dirty_removed: usize = 0,
    /// A frozen base's immutable segment, borrowed instead of built (E8).
    shared_reference: ?*reference.Shared = null,
    /// Optional headroom query from the owning session budget so borrowing/building
    /// the shared base segment still respects `memory_cap_bytes` (M1 review fix).
    shared_reference_headroom: ?SharedHeadroom = null,
    /// Release opts out of lazy rebuilding until an explicit prepare.
    reference_scan_mode: bool = false,
    reference_retry_after_clear: bool = false,
    reference_build_fallbacks: u30 = 0,
    /// Cached dominant newline of the immutable base store: 0 = unknown, 1 = LF, 2 = CRLF.
    dominant_newline: u8 = 0,
    /// Small 4-way set-associative cache (16 sets x 4 ways) of comment-aware
    /// attribute spans for large committed 6-attribute relationship records
    /// (avoids O(N^2) scans and stride-32/64 thrashing in `properties.referenceOwners`).
    /// Keyed by `(revision, storage_generation, row)`.
    rel6_cache: [16][4]Rel6CacheEntry = @splat(@splat(.{})),
    rel6_cache_rr: [16]u8 = @splat(0),

    pub const Rel6CacheEntry = struct {
        revision: u64 = std.math.maxInt(u64),
        storage_generation: u64 = 0,
        row: u32 = std.math.maxInt(u32),
        valid: bool = false,
        exact_6: bool = false,
        spans: [6][2]u32 = undefined,
    };

    pub const SharedHeadroom = struct {
        ctx: *const anyopaque,
        get: *const fn (*const anyopaque) u64,
    };

    pub const IdCursor = struct {
        next: u64,
        first: ?u64,
        exhausted: bool,
    };
    /// Snapshot the Express ID allocator cursor so an internal OOM retry after
    /// cache eviction does not burn Express IDs from a rolled-back attempt.
    pub fn idCursor(self: *const EditOverlay) IdCursor {
        return .{ .next = self.next_id, .first = self.first_new_id, .exhausted = self.ids_exhausted };
    }
    pub fn restoreIdCursor(self: *EditOverlay, cursor: IdCursor) void {
        std.debug.assert(self.pending == null);
        self.next_id = cursor.next;
        self.first_new_id = cursor.first;
        self.ids_exhausted = cursor.exhausted;
    }

    /// A cache allocation failure must not prevent an otherwise affordable edit.
    /// Explicit release remains sticky; OOM deferral can be retried after clear.
    pub fn ensureReferenceIndexForHelper(self: *EditOverlay, base: Base) !void {
        return self.ensureReferenceIndexForHelperCancellable(base, null);
    }
    /// Native lazy preparation: the same fallback, polling the caller's token.
    /// Cancellation propagates and leaves no index or unpublished pages retained.
    pub fn ensureReferenceIndexForHelperCancellable(self: *EditOverlay, base: Base, cancellation: ?reference.Index.Cancellation) !void {
        if (self.reference_index != null or self.reference_scan_mode) return;
        self.prepareReferenceIndexImpl(base, std.math.maxInt(u64), cancellation) catch |err| {
            if (err != error.OutOfMemory) return err;
            self.reclaimReferenceIndexForRetry();
        };
    }
    /// Drop a reference index and free its index-pool pages so an edit that
    /// hit OutOfMemory under a tight budget can retry on the scan path.
    /// Preserves an explicit caller-selected scan mode across clearHistory().
    pub fn reclaimReferenceIndexForRetry(self: *EditOverlay) void {
        self.reclaimReferenceIndexImpl(true);
    }
    /// In-place variant for page-heap OOM reclamation: frees all index-pool
    /// pages without mutating `arena.chunks` length or backing allocation.
    pub fn reclaimReferenceIndexInPlace(self: *EditOverlay) void {
        self.reclaimReferenceIndexImpl(false);
    }
    fn reclaimReferenceIndexImpl(self: *EditOverlay, compact_chunks: bool) void {
        const explicit_scan_mode = self.reference_scan_mode and !self.reference_retry_after_clear;
        self.releaseReferenceIndexImpl(compact_chunks);
        if (!explicit_scan_mode) {
            self.reference_retry_after_clear = true;
            self.reference_build_fallbacks +|= 1;
        }
        memory.noteRequest(0);
    }
    pub fn referenceInfo(self: *const EditOverlay) reference.Info {
        const dirty_bytes = @import("map.zig").bytes(u32, void, &self.reference_dirty) + self.reference_dirty_rows.capacity * @sizeOf(u32);
        var info: reference.Info = if (self.reference_index) |*index| index.stats(dirty_bytes) else .{};
        info.fallback_scans += self.delete_fallback_scans;
        info.scanned_bodies += self.delete_scanned_bodies;
        info.flags = @as(u32, @intFromBool(self.reference_scan_mode)) |
            (@as(u32, @intFromBool(self.reference_retry_after_clear)) << 1) |
            (@as(u32, self.reference_build_fallbacks) << 2);
        return info;
    }

    pub fn prepareReferenceIndex(self: *EditOverlay, base: Base, cap: u64) !void {
        return self.prepareReferenceIndexImpl(base, cap, null);
    }
    /// Native explicit or lazy preparation; cancellation leaves no index.
    pub fn prepareReferenceIndexCancellable(self: *EditOverlay, base: Base, cap: u64, cancellation: reference.Index.Cancellation) !void {
        return self.prepareReferenceIndexImpl(base, cap, cancellation);
    }
    fn prepareReferenceIndexImpl(self: *EditOverlay, base: Base, cap: u64, cancellation: ?reference.Index.Cancellation) !void {
        if (self.reference_index != null) return;
        const borrow_guard = memory.borrowReferenceIndex();
        defer borrow_guard.release();
        // Reclaim any partial/unpublished index pages and dirty-set scratch on
        // any preparation failure (OutOfMemory, Cancelled, etc.).
        errdefer {
            self.reference_dirty.deinit(self.allocator);
            self.reference_dirty = .empty;
            self.reference_dirty_rows.deinit(self.allocator);
            self.reference_dirty_rows = .empty;
            self.reference_dirty_removed = 0;
            self.arena.reclaimFreeIndexRuns();
        }
        const effective_cap = if (self.shared_reference_headroom) |h| @min(cap, h.get(h.ctx)) else cap;
        var index = if (self.shared_reference) |shared|
            try reference.Index.borrow(self.allocator, &self.arena, try shared.segment(base, effective_cap, cancellation), effective_cap)
        else if (cancellation) |token|
            try reference.Index.buildCancellable(self.allocator, &self.arena, base, cap, token)
        else
            try reference.Index.build(self.allocator, &self.arena, base, cap);
        errdefer index.deinit(&self.arena);
        const pending_count = if (self.pending) |p| p.latest.count() else 0;
        try self.reserveReferenceDirty(self.touched_map.count() + self.appended.items.len + self.bulk_overrides.count() + pending_count);
        var touched_rows = self.touched_map.keyIterator();
        while (touched_rows.next()) |row| self.addReferenceDirty(row.*);
        for (0..self.appended.items.len) |i| self.addReferenceDirty(self.ordinaryRow(@intCast(i)));
        var overrides = self.bulk_overrides.keyIterator();
        while (overrides.next()) |row| self.addReferenceDirty(row.*);
        if (self.pending) |p| {
            var rows = p.latest.keyIterator();
            while (rows.next()) |row| self.addReferenceDirty(row.*);
        }
        self.highest_base_reference = index.highest;
        self.reference_index = index;
        self.reference_scan_mode = false;
        self.reference_retry_after_clear = false;
    }
    pub fn releaseReferenceIndex(self: *EditOverlay) void {
        self.releaseReferenceIndexImpl(true);
    }
    fn releaseReferenceIndexImpl(self: *EditOverlay, compact_chunks: bool) void {
        if (self.reference_index) |*index| index.deinit(&self.arena);
        self.reference_index = null;
        if (compact_chunks) self.arena.reclaimFreeIndexRuns() else self.arena.reclaimFreeIndexPagesOnly();
        self.reference_dirty.deinit(self.allocator);
        self.reference_dirty = .empty;
        self.reference_dirty_rows.deinit(self.allocator);
        self.reference_dirty_rows = .empty;
        self.reference_dirty_removed = 0;
        self.reference_scan_mode = true;
        self.reference_retry_after_clear = false;
    }
    fn markReferenceDirty(self: *EditOverlay, row: u32) void {
        if (self.reference_index == null) return;
        self.addReferenceDirty(row);
    }
    /// Callers reserve first (`reserveReferenceDirty*`).
    fn addReferenceDirty(self: *EditOverlay, row: u32) void {
        if (self.reference_dirty.fetchPutAssumeCapacity(row, {}) == null) self.reference_dirty_rows.appendAssumeCapacity(row);
    }
    /// Room for `total` distinct dirty rows in both the set and the list.
    fn reserveReferenceDirty(self: *EditOverlay, total: usize) !void {
        const borrow_guard = memory.borrowReferenceIndex();
        defer borrow_guard.release();
        try self.reference_dirty.ensureTotalCapacity(self.allocator, @intCast(total));
        try self.reference_dirty_rows.ensureTotalCapacity(self.allocator, total);
    }
    fn reserveUnusedReferenceDirty(self: *EditOverlay, additional: usize) !void {
        try self.reserveReferenceDirty(self.reference_dirty_rows.items.len + additional);
    }
    /// After sync relinked every listed row. Linear in the listed rows.
    pub fn clearReferenceDirty(self: *EditOverlay) void {
        const rows = self.reference_dirty_rows.items;
        self.reference_dirty_removed += rows.len;
        if (self.reference_dirty_removed * 8 >= self.reference_dirty.capacity()) {
            self.reference_dirty.clearRetainingCapacity();
            self.reference_dirty_removed = 0;
        } else for (rows) |row| {
            _ = self.reference_dirty.remove(row);
        }
        self.reference_dirty_rows.clearRetainingCapacity();
    }
    pub fn referenceHolders(self: *EditOverlay, base: Base, target: u64, a: std.mem.Allocator) ![]u64 {
        return self.referenceHoldersOfTypes(base, target, null, a);
    }
    pub fn referenceHoldersOfTypes(self: *EditOverlay, base: Base, target: u64, permitted: ?[]const bool, a: std.mem.Allocator) ![]u64 {
        if (self.reference_index) |*index| {
            const borrow_guard = memory.borrowReferenceIndex();
            defer borrow_guard.release();
            return index.holdersOfTypes(self, base, target, permitted, a);
        }
        return reference.exactHolders(self, base, target, permitted, a);
    }
    /// Whether this target's exact holder query avoids scanning the base.
    pub fn hasIndexedReferenceHolders(self: *const EditOverlay, base: Base, target: u64) bool {
        const index = if (self.reference_index) |*index| index else return false;
        return index.coversTarget(base, target);
    }

    pub fn init(allocator: std.mem.Allocator, base_rows: u32) EditOverlay {
        return .{ .allocator = allocator, .arena = .{ .allocator = allocator }, .base_rows = base_rows, .live_count = base_rows };
    }
    pub fn deinit(self: *EditOverlay) void {
        self.clearDeleteRefusal();
        self.allocator.free(self.last_required_inverses);
        self.abort();
        self.guid_index.clear(self.allocator);
        if (self.delete_cache) |*cache| cache.deinit();
        self.releaseReferenceIndex();
        for (self.history.items) |*transaction| {
            transaction.changes.deinit(self.allocator);
            transaction.ids.deinit(self.allocator);
            self.allocator.free(transaction.intern_deltas);
        }
        self.history.deinit(self.allocator);
        self.timeline.deinit(self.allocator);
        var lists = self.per_type_appended.valueIterator();
        while (lists.next()) |list| list.deinit(self.allocator);
        self.per_type_appended.deinit(self.allocator);
        self.type_memberships.deinit(self.allocator);
        self.appended.deinit(self.allocator);
        self.appended_ids.deinit(self.allocator);
        for (self.bulk_batches.items) |*batch| batch.release(self.allocator);
        self.bulk_batches.deinit(self.allocator);
        self.authoring_interns.deinit(self.allocator);
        self.authoring_intern_rows.deinit(self.allocator);
        self.body_styles.deinit(self.allocator);
        self.bulk_overrides.deinit(self.allocator);
        self.id_ranges.deinit(self.allocator);
        self.touched_map.deinit(self.allocator);
        self.saved_states.deinit(self.allocator);
        self.touched.deinit(self.allocator);
        self.arena.deinit();
    }
    pub fn slotHighWater(self: *const EditOverlay) u32 {
        return self.base_rows + self.bulk_rows + @as(u32, @intCast(self.appended.items.len));
    }
    fn bulkBefore(self: *const EditOverlay, row: u32) ?*const bulk.Batch {
        var lo: usize = 0;
        var hi = self.bulk_batches.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.bulk_batches.items[mid].first_row <= row) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else &self.bulk_batches.items[lo - 1];
    }
    pub fn bulkAt(self: *const EditOverlay, row: u32) ?*const bulk.Batch {
        const batch = self.bulkBefore(row) orelse return null;
        return if (row - batch.first_row < batch.ids.count) batch else null;
    }
    pub fn ordinaryRow(self: *const EditOverlay, index: u32) u32 {
        var lo: usize = 0;
        var hi = self.bulk_batches.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.bulk_batches.items[mid].ordinary_before <= index) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return self.base_rows + index;
        const batch = self.bulk_batches.items[lo - 1];
        return batch.first_row + batch.ids.count + (index - batch.ordinary_before);
    }
    fn constructedState(batch: bulk.Batch, row: u32) State {
        const record = batch.record(row - batch.first_row);
        return .{ .record = .{ .type_id = record.type_id, .handle = .{ .arena = record.handle }, .len = record.len } };
    }
    /// True for a bulk row whose state is its constructed record, live or not.
    pub fn isBulkConstructed(self: *const EditOverlay, row: u32, current: State) bool {
        const batch = self.bulkAt(row) orelse return false;
        return current == .record and std.meta.eql(current, constructedState(batch.*, row));
    }
    pub fn isBulkOriginal(self: *const EditOverlay, row: u32, current: State) bool {
        const batch = self.bulkAt(row) orelse return false;
        return batch.live and current == .record and std.meta.eql(current, constructedState(batch.*, row));
    }
    pub fn bulkOriginalType(self: *const EditOverlay, row: u32) u16 {
        const batch = self.bulkAt(row).?;
        return batch.record(row - batch.first_row).type_id;
    }
    pub fn savedState(self: *const EditOverlay, base: Base, row: u32) State {
        if (self.saved_states.get(row)) |saved| return saved;
        if (row < self.base_rows) return original(base, row);
        if (self.bulkAt(row)) |batch| if (batch.saved) return constructedState(batch.*, row);
        return .inactive;
    }
    pub fn baseReadable(self: *const EditOverlay) bool {
        return self.pending == null and self.live_changes == 0;
    }
    pub fn headerChanged(self: *const EditOverlay, base: Base, previous: ?HeaderPatch) bool {
        const patch = self.header orelse previous orelse return false;
        const original_header = base.store.owned[patch.start..patch.end];
        const before = if (previous) |saved| self.bytes(base, saved.body) else original_header;
        const after = if (self.header) |current| self.bytes(base, current.body) else original_header;
        return !std.mem.eql(u8, before, after);
    }
    pub fn original(base: Base, row: u32) State {
        return .{ .record = .{ .type_id = base.store.type_ids[row], .handle = .{ .base = base.store.recordStart(row) }, .len = base.store.recordLen(row) } };
    }
    pub fn state(self: *const EditOverlay, base: Base, row: u32) State {
        if (row >= self.base_rows) {
            const index = if (self.bulkBefore(row)) |batch| blk: {
                const offset = row - batch.first_row;
                if (offset < batch.ids.count) {
                    if (!batch.live) return .inactive;
                    return self.bulk_overrides.get(row) orelse constructedState(batch.*, row);
                }
                break :blk batch.ordinary_before + (offset - batch.ids.count);
            } else row - self.base_rows;
            return if (index < self.appended.items.len) self.appended.items[index] else .inactive;
        }
        if (self.touched.bit_length != 0 and self.touched.isSet(row)) return self.touched_map.get(row).?;
        return original(base, row);
    }
    pub fn stagedState(self: *const EditOverlay, base: Base, row: u32) State {
        if (self.pending) |pending| {
            if (pending.latest.get(row)) |index| return pending.changes.items[index].next;
        }
        return self.state(base, row);
    }
    pub fn bytes(self: *const EditOverlay, base: Base, entry: Entry) []const u8 {
        return switch (entry.handle) {
            .base => |offset| base.store.source[offset..][0..entry.len],
            .arena => |handle| self.arena.body(handle, entry.len),
        };
    }
    pub fn idAt(self: *const EditOverlay, base: Base, row: u32) u64 {
        if (row < self.base_rows) return base.store.express_ids.at(row);
        const index = if (self.bulkBefore(row)) |batch| blk: {
            const offset = row - batch.first_row;
            if (offset < batch.ids.count) return batch.ids.first + offset;
            break :blk batch.ordinary_before + (offset - batch.ids.count);
        } else row - self.base_rows;
        if (index < self.appended_ids.items.len) return self.appended_ids.items[index];
        return self.pending.?.changes.items[self.pending.?.latest.get(row).?].entity;
    }
    pub fn appendedRow(self: *const EditOverlay, id: u64) ?u32 {
        var lo: usize = 0;
        var hi = self.id_ranges.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const range = self.id_ranges.items[mid];
            if (id < range.first) {
                hi = mid;
            } else if (id > range.last) {
                lo = mid + 1;
            } else {
                const row = range.slot_base + @as(u32, @intCast(id - range.first));
                return if (self.appendedLive(row)) row else null;
            }
        }
        return null;
    }
    fn appendedLive(self: *const EditOverlay, row: u32) bool {
        const index = if (self.bulkBefore(row)) |batch| blk: {
            const offset = row - batch.first_row;
            if (offset < batch.ids.count) return batch.live and (self.bulk_overrides.get(row) orelse return true).live();
            break :blk batch.ordinary_before + (offset - batch.ids.count);
        } else row - self.base_rows;
        return self.appended.items[index].live();
    }
    pub fn begin(self: *EditOverlay) !void {
        if (self.pending != null) return error.TransactionActive;
        self.last_write_failure = null;
        self.last_builder_failure = null;
        self.allocator.free(self.last_required_inverses);
        self.last_required_inverses = &.{};
        self.clearDeleteRefusal();
        self.pending = .{ .mark = self.arena.mark(), .reference_mark = self.highest_overlay_reference };
    }
    fn clearDeleteRefusal(self: *EditOverlay) void {
        if (self.last_delete_refusal) |refusal| {
            refusal.names.deinit();
            self.allocator.destroy(refusal);
            self.last_delete_refusal = null;
        }
    }
    pub fn stageHeader(self: *EditOverlay, start: usize, end: usize, body: []const u8) !void {
        const pending = if (self.pending) |*pending| pending else return error.NoTransaction;
        if (pending.bulk_batch != null) return error.BulkTransaction;
        pending.header = .{ .start = start, .end = end, .body = .{
            .type_id = unknown_type,
            .handle = .{ .arena = try self.arena.append(body) },
            .len = @intCast(body.len),
        } };
    }
    pub fn abort(self: *EditOverlay) void {
        if (self.pending) |*pending| {
            if (self.guid_index.staged != 0) self.guid_index.clear(self.allocator);
            for (pending.changes.items) |change| self.markReferenceDirty(change.row);
            self.arena.rewind(pending.mark);
            if (pending.bulk_batch) |*batch| batch.release(self.allocator);
            self.highest_overlay_reference = pending.reference_mark;
            if (pending.private_reservation) |mark_| {
                self.next_id = mark_.next;
                self.first_new_id = mark_.first;
                self.ids_exhausted = mark_.exhausted;
                self.arena.releasePrivateWrites(mark_.arena);
            }
            pending.changes.deinit(self.allocator);
            pending.ids.deinit(self.allocator);
            pending.deinitIndexes(self.allocator);
            self.pending = null;
            if (memory.is_wasm) {
                _ = self.arena.reclaimFreeBodyPagesOnly();
                self.arena.compactEmptyLists();
                if (self.reference_index == null) _ = memory.reclaimUnusedPages();
            }
        }
    }
    /// Scan one already-indexed statement, never its trailing inter-record
    /// bytes. Structural scanning shares the opener's quote/comment rules and
    /// tolerates bytes the compact record parser deliberately leaves opaque.
    pub fn highestReference(text: []const u8) !u64 {
        // Reservation high-water includes the definition as well as references;
        // the reference index itself suppresses definitions via Scanner.init.
        var scan = @import("ref_scan.zig").Scanner.initFragment(text);
        var highest: u64 = 0;
        while (scan.next()) |id| highest = @max(highest, id);
        return highest;
    }
    /// The highest base reference without building the reference index.
    /// Definitions are covered by max_express_id. A cheap '#' pass bounds every
    /// reference; only a bound above max_express_id (a dangling or string-held
    /// run) needs the exact per-record scan.
    fn highestBaseReference(base: Base) u64 {
        const store = base.store;
        var highest: u64 = store.max_express_id;
        if (store.count() == 0) return highest;
        const records = store.source[store.record_starts[0]..store.record_starts[store.count()]];
        if (!@import("ref_scan.zig").hasReferenceAbove(records, highest)) return highest;
        for (0..store.count()) |row| {
            var scan = @import("ref_scan.zig").Scanner.init(base.store.recordAt(row).?);
            while (scan.next()) |id| highest = @max(highest, id);
        }
        return highest;
    }
    /// Preview the start of a reservation so a bulk builder can count its
    /// interned prefix before allocating the complete range.
    pub fn nextAvailableId(self: *EditOverlay, base: Base) !u64 {
        if (self.highest_base_reference == null) self.highest_base_reference = highestBaseReference(base);
        const highest = @max(base.store.max_express_id, self.highest_base_reference.?, self.highest_overlay_reference);
        const above = std.math.add(u64, highest, 1) catch return error.IdOverflow;
        if (self.ids_exhausted) return error.IdOverflow;
        return @max(self.next_id, above);
    }
    pub fn reserveIds(self: *EditOverlay, base: Base, count: u64) !u64 {
        if (self.pending == null) return error.NoTransaction;
        errdefer self.abort();
        if (self.pending.?.bulk_batch != null) return error.BulkTransaction;
        if (count == 0) return error.InvalidRange;
        const first = try self.nextAvailableId(base);
        const last = std.math.add(u64, first, count - 1) catch return error.IdOverflow;
        const ranges = &self.pending.?.ranges;
        if (ranges.items.len != 0 and ranges.items[ranges.items.len - 1].last != std.math.maxInt(u64) and
            ranges.items[ranges.items.len - 1].last + 1 == first)
        {
            ranges.items[ranges.items.len - 1].last = last;
        } else try ranges.append(self.allocator, .{ .first = first, .last = last });
        if (self.first_new_id == null) self.first_new_id = first;
        self.next_id = std.math.add(u64, last, 1) catch exhausted: {
            self.ids_exhausted = true;
            break :exhausted last;
        };
        return first;
    }
    const ParsedStatement = struct { id: u64, type_id: u16 };
    pub fn parseStatement(base: Base, text: []const u8) !ParsedStatement {
        var failure: checks.Failure = .{ .entity = 0, .reason = .invalid_statement };
        return parseStatementDetailed(base, text, &failure);
    }
    fn parseForWrite(self: *EditOverlay, base: Base, text: []const u8, expected_id: u64) !ParsedStatement {
        var failure: checks.Failure = .{ .entity = expected_id, .reason = .invalid_statement };
        return parseStatementDetailed(base, text, &failure) catch |err| {
            failure.cause = err;
            self.last_write_failure = failure;
            return err;
        };
    }
    fn parseStatementDetailed(base: Base, text: []const u8, failure: *checks.Failure) !ParsedStatement {
        // This is a cold write path. Match the real opener's lexical rules,
        // scalar ranges and parameter grammar before retaining any body bytes.
        var tokens = step_tokens.Tokenizer.initStrict(text);
        const id_token = try tokens.next();
        if (id_token != .ref_) return error.InvalidStatement;
        const id = step_tokens.parseU64Decimal(id_token.ref_) orelse return error.ValueOutOfRange;
        failure.entity = id;
        if (id == 0 or try tokens.next() != .equals) return error.InvalidStatement;
        const type_token = try tokens.next();
        if (type_token != .keyword) return error.InvalidStatement;
        if (step_tokens.isExchangeMarker(type_token.keyword)) return error.MalformedToken;
        const type_id = base.entityType(type_token.keyword) orelse blk: {
            if (base.schemaBound()) {
                failure.reason = .unknown_type;
                return error.UnknownType;
            }
            break :blk unknown_type;
        };
        if (try tokens.next() != .l_paren) return error.InvalidStatement;
        failure.attribute = 0;
        var token = try tokens.next();
        if (token != .r_paren) {
            while (true) {
                try parameters.validateParameter(&tokens, token, 0);
                switch (try tokens.next()) {
                    .comma => {
                        failure.attribute = std.math.add(u32, failure.attribute.?, 1) catch return error.ResourceLimit;
                        token = try tokens.next();
                    },
                    .r_paren => break,
                    else => return error.MalformedToken,
                }
            }
        }
        failure.attribute = null;
        if (try tokens.next() != .semicolon or try tokens.next() != .eof) return error.InvalidStatement;
        return .{ .id = id, .type_id = type_id };
    }
    fn stage(self: *EditOverlay, base: Base, row: u32, id: u64, next: State, operation: Operation) !void {
        if (self.pending.?.bulk_batch != null) return error.BulkTransaction;
        if (self.reference_index != null) {
            // I8: capacity covers the union of committed and pending rows.
            // Keep already-dirty aborted creations too, until the next sync.
            const required = self.touched_map.count() + self.appended.items.len + self.bulk_overrides.count() + self.pending.?.latest.count() + 1;
            self.reserveReferenceDirty(@max(required, self.reference_dirty_rows.items.len + 1)) catch |err| {
                if (err == error.OutOfMemory and memory.is_wasm and !memory.referenceIndexBorrowed()) {
                    self.reclaimReferenceIndexInPlace();
                    _ = memory.reclaimUnusedPages();
                } else return err;
            };
        }
        const previous = self.stagedState(base, row);
        const referenced = if (next == .record) try highestReference(self.bytes(base, next.record)) else 0;
        const latest = try self.pending.?.latest.getOrPut(self.allocator, row);
        const index = self.pending.?.changes.items.len;
        try self.pending.?.changes.append(self.allocator, .{ .entity = id, .row = row, .previous = previous, .next = next, .operation = operation });
        self.markReferenceDirty(row);
        if (!latest.found_existing) try self.pending.?.ids.append(self.allocator, id);
        latest.value_ptr.* = index;
        self.highest_overlay_reference = @max(self.highest_overlay_reference, referenced);
        if (operation != .create) {
            const pending = &self.pending.?;
            if (!latest.found_existing and self.committedInternKey(row) != null) {
                pending.shadowed_interns += 1;
            }
            if (pending.staged_intern_rows.fetchRemove(row)) |kv| {
                if (pending.staged_interns.get(kv.value)) |entry| {
                    if (entry.row == row) _ = pending.staged_interns.remove(kv.value);
                }
            }
        }
    }
    pub fn create(self: *EditOverlay, base: Base, text: []const u8) !u32 {
        if (self.pending == null) return error.NoTransaction;
        errdefer self.abort();
        const parsed = try self.parseForWrite(base, text, 0);
        const pending = &self.pending.?;
        var lo: usize = 0;
        var hi = pending.ranges.items.len;
        var reserved = false;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const range = pending.ranges.items[mid];
            if (parsed.id < range.first) hi = mid else if (parsed.id > range.last) lo = mid + 1 else {
                reserved = true;
                break;
            }
        }
        if (!reserved) return error.IdNotReserved;
        if (pending.created_by_id.contains(parsed.id)) return error.IdAlreadyUsed;
        const index = std.math.cast(u32, pending.created.items.len) orelse return error.SlotOverflow;
        const row = std.math.add(u32, self.slotHighWater(), index) catch return error.SlotOverflow;
        // u32 max is the public unresolved-row sentinel.
        if (row == std.math.maxInt(u32)) return error.SlotOverflow;
        const handle = try self.arena.append(text);
        try self.stage(base, row, parsed.id, .{ .record = .{ .type_id = parsed.type_id, .handle = .{ .arena = handle }, .len = @intCast(text.len) } }, .create);
        try pending.checked.put(self.allocator, row, .{ .mode = .ordinary });
        if (pending.created.items.len != 0 and pending.created.items[pending.created.items.len - 1].id > parsed.id) pending.created_in_id_order = false;
        try pending.created.append(self.allocator, .{ .id = parsed.id, .row = row });
        try pending.created_by_id.put(self.allocator, parsed.id, row);
        return row;
    }
    pub fn replace(self: *EditOverlay, base: Base, row: u32, text: []const u8) !void {
        return self.replaceInternal(base, row, text, null);
    }
    /// Typed set keeps its changed-column scope; raw replacement resets trust.
    pub fn replaceAttribute(self: *EditOverlay, base: Base, row: u32, text: []const u8, index: u32) !void {
        return self.replaceInternal(base, row, text, index);
    }
    fn replaceInternal(self: *EditOverlay, base: Base, row: u32, text: []const u8, index: ?u32) !void {
        if (self.pending == null) return error.NoTransaction;
        errdefer self.abort();
        if (!self.stagedState(base, row).live()) return error.InactiveEntity;
        try requireSimpleBase(base, row);
        const parsed = try self.parseForWrite(base, text, self.idAt(base, row));
        if (parsed.id != self.idAt(base, row)) return error.IdMismatch;
        const handle = try self.arena.append(text);
        try self.stage(base, row, parsed.id, .{ .record = .{ .type_id = parsed.type_id, .handle = .{ .arena = handle }, .len = @intCast(text.len) } }, .replace);
        const pending = &self.pending.?;
        if (index) |attribute| {
            var spec = pending.checked.get(row) orelse CheckSpec{ .mode = .attributes };
            if (spec.mode != .ordinary) {
                spec.mode = .attributes;
                try pending.checked.put(self.allocator, row, spec);
                try pending.attribute_changes.put(self.allocator, attributeKey(row, attribute), pending.changes.items.len - 1);
            }
        } else try pending.checked.put(self.allocator, row, .{ .mode = .ordinary });
    }
    pub fn attributeKey(row: u32, index: u32) u64 {
        return (@as(u64, row) << 32) | index;
    }
    pub fn delete(self: *EditOverlay, base: Base, row: u32) !void {
        if (self.pending == null) return error.NoTransaction;
        errdefer self.abort();
        if (!self.stagedState(base, row).live()) return error.InactiveEntity;
        try requireSimpleBase(base, row);
        try self.stage(base, row, self.idAt(base, row), .deleted, .delete);
        self.pending.?.has_deletes = true;
    }
    /// Schema-neutral opens retain complex entity instances verbatim. Their
    /// component syntax has no editable single type/attribute representation.
    pub fn requireSimpleBase(base: Base, row: u32) !void {
        if (row >= base.store.count()) return;
        try checks.requireEditableType(base, base.store.type_ids[row]);
        var tokens = Tokenizer.init(base.store.recordAt(row).?);
        _ = try tokens.next(); // #id
        _ = try tokens.next(); // =
        if (try tokens.next() == .l_paren) return error.ComplexEntityNotEditable;
    }
    fn classifySemantics(base: Base, state_: State, relationships: *bool) void {
        if (state_ != .record) return;
        if (!base.schemaBound() or state_.record.type_id == unknown_type) {
            relationships.* = true;
            return;
        }
        if (render_dependencies.typeFlags(base.schema, state_.record.type_id).relationship) relationships.* = true;
    }
    const render_dependencies = @import("render_dependencies.zig");

    fn attributesChanged(self: *const EditOverlay, base: Base, previous: Entry, next: Entry, names: []const []const u8) bool {
        for (names) |name| {
            const attribute = base.schema.attrIndex(previous.type_id, name) orelse return true;
            const old = attr(self.bytes(base, previous), attribute) orelse "$";
            const new = attr(self.bytes(base, next), attribute) orelse "$";
            if (!std.mem.eql(u8, old, new)) return true;
        }
        return false;
    }

    fn metadataOnly(self: *const EditOverlay, base: Base, previous: Entry, next: Entry) bool {
        const old = self.bytes(base, previous);
        const new = self.bytes(base, next);
        const count = @max(attrCount(old), attrCount(new));
        var changed = false;
        for (0..count) |index| {
            if (std.mem.eql(u8, attr(old, index) orelse "$", attr(new, index) orelse "$")) continue;
            changed = true;
            if (index >= base.schema.totalAttributeCount(previous.type_id)) return false;
            const name = base.schema.attributeNameAt(previous.type_id, @intCast(index)) orelse return false;
            // Projection's utf8 kind also includes enums (IfcSIUnit.Name).
            // Only EXPRESS text types get the descriptive-metadata exemption.
            const type_name = base.schema.attributeTypeNameAt(previous.type_id, @intCast(index)) orelse return false;
            var textual = false;
            for ([_][]const u8{ "IFCLABEL", "IFCTEXT", "IFCIDENTIFIER", "IFCGLOBALLYUNIQUEID" }) |text_type| {
                if (std.ascii.eqlIgnoreCase(type_name, text_type)) textual = true;
            }
            if (!textual) return false;
            var metadata = false;
            for (render_dependencies.metadata_attributes) |allowed| {
                if (std.mem.eql(u8, name, allowed)) metadata = true;
            }
            if (!metadata) return false;
        }
        return changed;
    }
    fn visibilityChanged(self: *const EditOverlay, base: Base, previous: State, next: State) bool {
        if (!base.schemaBound() or previous != .record or next != .record) return true;
        if (previous.record.type_id != next.record.type_id or next.record.type_id == unknown_type) return true;
        const kind = base.schema.entityName(next.record.type_id);
        const indices: []const usize = if (std.ascii.eqlIgnoreCase(kind, "IFCPROPERTYSINGLEVALUE")) &.{0} else if (std.ascii.eqlIgnoreCase(kind, "IFCPROPERTYSET")) &.{ 2, 4 } else if (std.ascii.eqlIgnoreCase(kind, "IFCRELDEFINESBYPROPERTIES") or std.ascii.eqlIgnoreCase(kind, "IFCRELDEFINESBYTYPE")) &.{ 4, 5 } else if (render_dependencies.typeFlags(base.schema, next.record.type_id).type_object) &.{5} else return false;
        const old = self.bytes(base, previous.record);
        const new = self.bytes(base, next.record);
        for (indices) |index| {
            const a = EditOverlay.attr(old, index);
            const b = EditOverlay.attr(new, index);
            if (a == null or b == null) {
                if (a != null or b != null) return true;
            } else if (!std.mem.eql(u8, a.?, b.?)) return true;
        }
        return false;
    }
    pub fn geometryChanged(self: *const EditOverlay, base: Base, previous: State, next: State) bool {
        // Schema-neutral/unknown rows cannot be classified safely.
        if (!base.schemaBound()) return true;
        var resource = false;
        var product = false;
        var context = false;
        for ([_]State{ previous, next }) |state_| {
            if (state_ != .record) continue;
            if (state_.record.type_id == unknown_type) return true;
            const flags = render_dependencies.typeFlags(base.schema, state_.record.type_id);
            resource = resource or flags.resource;
            product = product or flags.product;
            context = context or flags.context;
        }
        if (!resource and !product and !context) return false;
        if (previous != .record or next != .record or previous.record.type_id != next.record.type_id) return true;
        if (product) {
            if (self.attributesChanged(base, previous.record, next.record, &render_dependencies.product_attributes)) return true;
            const extra = render_dependencies.typeFlags(base.schema, previous.record.type_id).extra;
            for (render_dependencies.extra_product_attributes, 0..) |rule, i| {
                if (extra & (@as(u2, 1) << @intCast(i)) != 0 and
                    self.attributesChanged(base, previous.record, next.record, rule.attributes)) return true;
            }
            return false;
        }
        if (context) return self.attributesChanged(base, previous.record, next.record, &render_dependencies.context_attributes);
        if (self.metadataOnly(base, previous.record, next.record)) return false;
        return resource;
    }
    fn deferredChecks(self: *EditOverlay, base: Base, scanned: ?@import("delete_check.zig").HolderScan) !void {
        // Composed builders no longer have a single bulk_batch. Verify the
        // final staged graph, including typed edits, before publication.
        if (self.pending.?.compose_builders) {
            const limit = if (@import("builtin").is_test) self.pending.?.test_output_limit else std.math.maxInt(u32);
            try @import("writer.zig").checkComposedLength(base, self, limit);
        }
        @import("delete_check.zig").check(self, base, scanned) catch |err| {
            if (err != error.EntityReferenced) self.clearDeleteRefusal();
            return err;
        };
        try checks.deferred(self, base);
    }

    /// Run commit's deferred checks against the staged view. The caller still
    /// owns the transaction and must abort it before exposing a preview.
    pub fn checkStaged(self: *EditOverlay, base: Base) !void {
        try self.checkStagedWithHolderScan(base, null);
    }
    /// Internal helper path reusing a complete transaction-local holder scan.
    pub fn checkStagedWithHolderScan(self: *EditOverlay, base: Base, scanned: ?@import("delete_check.zig").HolderScan) !void {
        if (self.pending == null) return error.NoTransaction;
        try self.deferredChecks(base, scanned);
    }

    pub fn createTyped(self: *EditOverlay, base: Base, name: []const u8, attributes: []const values.Value) !u64 {
        return checks.create(.immediate, self, base, name, attributes);
    }
    pub fn createTypedAt(self: *EditOverlay, base: Base, id: u64, name: []const u8, attributes: []const values.Value) !u32 {
        return checks.createAt(.immediate, self, base, id, name, attributes);
    }
    pub fn setAttribute(self: *EditOverlay, base: Base, id: u64, index: u32, value: values.Value) !void {
        return checks.set(self, base, id, index, value);
    }
    /// Property helpers alone carry an explicit wrapper conversion opt-in.
    pub fn setPropertyValue(self: *EditOverlay, base: Base, id: u64, value: values.Value, value_type: ?[]const u8) !void {
        return checks.setWithValueType(self, base, id, 2, value, value_type);
    }
    /// Internal bulk hook: caller guarantees schema shape and internal references.
    /// Must follow construction, and ordinary typed writes restore normal checks.
    pub fn markConstructedValid(self: *EditOverlay, row: u32) !void {
        if (self.pending == null) return error.NoTransaction;
        errdefer self.abort();
        if (!self.pending.?.latest.contains(row)) return error.InactiveEntity;
        try self.pending.?.checked.put(self.allocator, row, .{ .mode = .constructed_valid, .first_attribute_change = self.pending.?.changes.items.len });
    }
    /// Deduplicate host IDs across all records/batches in this transaction.
    /// Existence is validated once per distinct ID against final staged state.
    pub fn validateHostIds(self: *EditOverlay, ids: []const u64) !void {
        if (self.pending == null) return error.NoTransaction;
        errdefer self.abort();
        if (self.pending.?.bulk_batch != null) return error.BulkTransaction;
        for (ids) |id| try self.pending.?.host_ids.put(self.allocator, id, {});
    }
    /// The caller holds the IDs privately until successful publication. An
    /// aborted batch can reuse the reservation without reviving exposed IDs.
    pub fn beginPrivateBulk(self: *EditOverlay, base: Base, count: u32) !*bulk.Batch {
        const pending = if (self.pending) |*p| p else return error.NoTransaction;
        // A composed batch can expose IDs to the transaction callback.
        // Keep them reserved even on abort, like other user-visible IDs.
        if (pending.compose_builders) return self.beginBulk(base, count);
        if (pending.ranges.items.len != 0) return error.BulkTransaction;
        pending.private_reservation = .{ .next = self.next_id, .first = self.first_new_id, .exhausted = self.ids_exhausted, .arena = self.arena.privateMark() };
        return self.beginBulk(base, count);
    }

    pub fn beginBulk(self: *EditOverlay, base: Base, count: u32) !*bulk.Batch {
        const pending = if (self.pending) |*p| p else return error.NoTransaction;
        if (pending.bulk_batch != null or pending.header != null or pending.host_ids.count() != 0 or
            (!pending.compose_builders and (pending.changes.items.len != 0 or pending.ranges.items.len != 0))) return error.BulkTransaction;
        const first_row = std.math.add(u32, self.slotHighWater(), @intCast(pending.created.items.len)) catch return error.SlotOverflow;
        _ = std.math.add(u32, first_row, count) catch return error.SlotOverflow;
        const first = try self.reserveIds(base, count);
        // Allocate before assigning: a `try` inside the initializer writes
        // through the result location, so a failure would leave a non-null
        // batch with undefined `ends` for abort to free.
        const ends = try bulk.Batch.offsetAllocator(self.allocator, count).alloc(u32, count);
        pending.bulk_batch = .{
            .ids = .{ .first = first, .count = count },
            .first_row = first_row,
            .ordinary_before = @intCast(self.appended.items.len),
            .composing = pending.compose_builders,
            .ends = ends,
        };
        return &pending.bulk_batch.?;
    }

    pub fn composeBuilders(self: *EditOverlay) void {
        self.pending.?.compose_builders = true;
    }

    /// Return the batch range while leaving the enclosing transaction open.
    pub fn finishStagedBuilder(self: *EditOverlay, base: Base) !bulk.IdRange {
        const pending = if (self.pending) |*p| p else return error.NoTransaction;
        if (!pending.compose_builders) return error.BulkTransaction;
        const range = (pending.bulk_batch orelse return error.NoTransaction).ids;
        try self.stageConstructedBatch(base);
        return range;
    }

    /// Make a small constructed batch visible to the next builder in the same
    /// transaction. Retain its arena bodies without a second copy.
    pub fn stageConstructedBatch(self: *EditOverlay, base: Base) !void {
        const pending = &self.pending.?;
        std.debug.assert(pending.compose_builders);
        var batch = pending.bulk_batch orelse return error.NoTransaction;
        pending.bulk_batch = null;
        defer batch.release(self.allocator);
        errdefer self.abort();
        try pending.created.ensureUnusedCapacity(self.allocator, batch.ids.count);
        try pending.created_by_id.ensureUnusedCapacity(self.allocator, batch.ids.count);
        if (batch.intern_keys.len != 0) {
            try pending.staged_interns.ensureUnusedCapacity(self.allocator, @intCast(batch.intern_keys.len));
            try pending.staged_intern_rows.ensureUnusedCapacity(self.allocator, @intCast(batch.intern_keys.len));
        }
        for (0..batch.ids.count) |index| {
            const offset: u32 = @intCast(index);
            const row = batch.first_row + offset;
            const id = batch.ids.first + offset;
            const entry = batch.record(offset);
            try self.stage(base, row, id, .{ .record = .{ .type_id = entry.type_id, .handle = .{ .arena = entry.handle }, .len = entry.len } }, .create);
            try self.markConstructedValid(row);
            pending.created.appendAssumeCapacity(.{ .id = id, .row = row });
            pending.created_by_id.putAssumeCapacity(id, row);
        }
        for (batch.intern_keys, 0..) |key, i| {
            if (self.lookupIntern(base, key) == null and
                self.effectiveInternCount() < intern.max_entries)
            {
                const row = batch.first_row + @as(u32, @intCast(i));
                pending.staged_interns.putAssumeCapacity(key, .{
                    .id = batch.ids.first + i,
                    .row = row,
                });
                pending.staged_intern_rows.putAssumeCapacity(row, key);
            }
        }
    }
    fn commitBulk(self: *EditOverlay) !Summary {
        const pending = &self.pending.?;
        const batch = pending.bulk_batch.?;
        batch.assertInternalReferences(&self.arena);
        const revision = std.math.add(u64, self.revision, 1) catch return error.RevisionOverflow;
        const batches_capacity = self.bulk_batches.capacity;
        const ranges_capacity = self.id_ranges.capacity;
        const history_capacity = self.history.capacity;
        const timeline_capacity = self.timeline.capacity;
        errdefer if (pending.private_reservation != null) {
            storage.restoreCapacity(bulk.Batch, self.allocator, &self.bulk_batches, batches_capacity);
            storage.restoreCapacity(SlotRange, self.allocator, &self.id_ranges, ranges_capacity);
            storage.restoreCapacity(Transaction, self.allocator, &self.history, history_capacity);
            storage.restoreCapacity(usize, self.allocator, &self.timeline, timeline_capacity);
        };
        try self.bulk_batches.ensureUnusedCapacity(self.allocator, 1);
        try self.id_ranges.ensureUnusedCapacity(self.allocator, 1);
        try self.history.ensureUnusedCapacity(self.allocator, 1);
        try self.timeline.ensureTotalCapacity(self.allocator, self.cursor + 1);
        if (batch.intern_keys.len != 0)
            try self.authoring_interns.ensureUnusedCapacity(self.allocator, @intCast(batch.intern_keys.len));

        const batch_index = self.bulk_batches.items.len;
        self.bulk_batches.appendAssumeCapacity(batch);
        self.id_ranges.appendAssumeCapacity(.{
            .first = batch.ids.first,
            .last = batch.ids.first + (batch.ids.count - 1),
            .slot_base = batch.first_row,
        });
        self.bulk_rows += batch.ids.count;
        self.setBulkLive(batch_index, true);
        // A later ordinary record may share the allocator, but never a bulk
        // body chunk. Clear can then reclaim an entire inactive batch.
        const last_chunk = batch.chunks.getLast().index;
        self.arena.chunks.items[last_chunk].dedicated = true;
        if (batch.used_bytes <= storage.page_bytes) self.arena.small_bulk = last_chunk;
        const index = self.history.items.len;
        self.history.appendAssumeCapacity(.{
            .parent = self.head(),
            .changes = .empty,
            .ids = .empty,
            .relationships = true,
            .geometry = true,
            .bulk_index = batch_index,
        });
        pending.deinitIndexes(self.allocator);
        self.pending = null;
        self.discardRedoInternMetadata();
        self.timeline.items.len = self.cursor;
        self.timeline.appendAssumeCapacity(index);
        self.cursor += 1;
        self.revision = revision;
        return self.summary(index);
    }
    fn discardRedoInternMetadata(self: *EditOverlay) void {
        for (self.timeline.items[self.cursor..]) |tx_index| {
            const tx = &self.history.items[tx_index];
            if (tx.intern_deltas.len != 0) {
                self.allocator.free(tx.intern_deltas);
                tx.intern_deltas = &.{};
            }
            if (tx.bulk_index) |batch_index| {
                const batch = &self.bulk_batches.items[batch_index];
                if (!batch.live and batch.intern_keys.len != 0) {
                    self.allocator.free(batch.intern_keys);
                    batch.intern_keys = &.{};
                }
            }
        }
    }
    fn setBulkLive(self: *EditOverlay, index: usize, live: bool) void {
        const batch = &self.bulk_batches.items[index];
        // An undone batch can be reactivated after the index was rebuilt.
        if (self.reference_index) |*ref_index| ref_index.discardBulk(index);
        batch.live = live;
        if (live) {
            for (batch.intern_keys, 0..) |key, i| {
                const row = batch.first_row + @as(u32, @intCast(i));
                if (!self.authoring_interns.contains(key) and
                    self.authoring_interns.count() < intern.max_entries and
                    !self.bulk_overrides.contains(row))
                {
                    self.authoring_interns.putAssumeCapacity(key, .{
                        .id = batch.ids.first + i,
                        .row = row,
                    });
                }
            }
            self.live_count += batch.ids.count;
            self.live_changes += batch.ids.count;
        } else {
            if (self.delete_cache) |*cache| cache.discardBulk(index);
            for (batch.intern_keys, 0..) |key, offset|
                self.evictIntern(key, batch.first_row + @as(u32, @intCast(offset)));
            if (self.authoring_interns.count() == 0) {
                self.authoring_interns.deinit(self.allocator);
                self.authoring_interns = .empty;
                self.authoring_intern_rows.deinit(self.allocator);
                self.authoring_intern_rows = .empty;
            } else if (batch.intern_keys.len != 0) self.authoring_interns.rehash(intern.KeyContext{});
            self.live_count -= batch.ids.count;
            self.live_changes -= batch.ids.count;
        }
    }
    fn evictIntern(self: *EditOverlay, key: intern.Key, row: u32) void {
        if (self.authoring_interns.get(key)) |entry| {
            if (entry.row == row) _ = self.authoring_interns.remove(key);
        }
    }
    fn committedInternKey(self: *const EditOverlay, row: u32) ?intern.Key {
        if (self.authoring_interns.count() == 0 or row < self.base_rows) return null;
        if (self.authoring_intern_rows.get(row)) |key| {
            if (self.authoring_interns.get(key)) |entry| {
                if (entry.row == row) return key;
            }
            return null;
        }
        if (self.bulkAt(row)) |b| {
            const offset = row - b.first_row;
            if (offset < b.intern_keys.len) {
                const key = b.intern_keys[offset];
                if (self.authoring_interns.get(key)) |entry| {
                    if (entry.row == row) return key;
                }
            }
        }
        return null;
    }
    /// Look up an interned primitive visible to builders in the current view.
    /// Staged interns take precedence; committed interns whose row has been
    /// replaced or deleted in the open transaction are skipped in O(1).
    pub fn lookupIntern(self: *const EditOverlay, base: Base, key: intern.Key) ?intern.Entry {
        const pending = if (self.pending) |*p| p else null;
        if (pending) |p| {
            if (p.staged_interns.get(key)) |entry| {
                if (self.stagedState(base, entry.row).live()) return entry;
            }
        }
        if (self.authoring_interns.get(key)) |entry| {
            if (pending) |p| {
                if (p.latest.contains(entry.row)) return null;
            }
            if (self.stagedState(base, entry.row).live()) return entry;
        }
        return null;
    }
    /// Count of active interned entries accounting for pending additions and
    /// committed entries shadowed by pending edits/deletes.
    pub fn effectiveInternCount(self: *const EditOverlay) usize {
        const base_count = self.authoring_interns.count();
        const pending = if (self.pending) |*p| p else return base_count;
        return base_count - pending.shadowed_interns + pending.staged_interns.count();
    }
    const InternDirection = enum { forward, backward };
    /// Collect all reversible intern-cache transitions for the pending commit:
    /// committed intern rows evicted by pending changes (optionally replaced by
    /// a newly staged entry for the same key) plus brand-new staged interns.
    fn buildInternDeltas(self: *const EditOverlay, pending: *const Pending) ![]InternDelta {
        if (pending.shadowed_interns == 0 and pending.staged_interns.count() == 0) return &.{};
        const max_deltas = pending.shadowed_interns + pending.staged_interns.count();
        var deltas = try self.allocator.alloc(InternDelta, max_deltas);
        errdefer self.allocator.free(deltas);
        var len: usize = 0;

        var evicted_count: usize = 0;
        if (pending.shadowed_interns != 0) {
            var rows = pending.latest.keyIterator();
            while (rows.next()) |row| {
                if (self.committedInternKey(row.*)) |key| {
                    const before = self.authoring_interns.get(key).?;
                    const after = pending.staged_interns.get(key);
                    deltas[len] = .{ .key = key, .before = before, .after = after };
                    len += 1;
                    evicted_count += 1;
                }
            }
        }
        std.debug.assert(evicted_count == pending.shadowed_interns);

        var projected_count = self.authoring_interns.count() - evicted_count;
        for (deltas[0..len]) |d| {
            if (d.after != null) projected_count += 1;
        }
        var staged = pending.staged_interns.iterator();
        while (staged.next()) |kv| {
            if (self.authoring_interns.contains(kv.key_ptr.*)) continue;
            if (projected_count >= intern.max_entries) break;
            deltas[len] = .{ .key = kv.key_ptr.*, .before = null, .after = kv.value_ptr.* };
            len += 1;
            projected_count += 1;
        }

        if (len == 0) {
            self.allocator.free(deltas);
            return &.{};
        }
        if (len < deltas.len) {
            if (self.allocator.resize(deltas, len)) {
                deltas = deltas[0..len];
            } else {
                const exact = try self.allocator.dupe(InternDelta, deltas[0..len]);
                self.allocator.free(deltas);
                deltas = exact;
            }
        }
        return deltas;
    }
    fn reserveInternDeltas(self: *EditOverlay, deltas: []const InternDelta, direction: InternDirection) !void {
        var added_interns: usize = 0;
        var added_rows: usize = 0;
        for (deltas) |d| {
            const target = if (direction == .forward) d.after else d.before;
            if (target) |entry| {
                added_interns += 1;
                if (self.bulkAt(entry.row) == null) added_rows += 1;
            }
        }
        if (added_interns != 0)
            try self.authoring_interns.ensureUnusedCapacity(self.allocator, @intCast(added_interns));
        if (added_rows != 0)
            try self.authoring_intern_rows.ensureUnusedCapacity(self.allocator, @intCast(added_rows));
    }
    fn applyInternDeltas(self: *EditOverlay, deltas: []const InternDelta, direction: InternDirection) void {
        if (deltas.len == 0) return;
        for (deltas) |d| {
            const old = if (direction == .forward) d.before else d.after;
            if (old) |entry| {
                self.evictIntern(d.key, entry.row);
                _ = self.authoring_intern_rows.remove(entry.row);
            }
        }
        for (deltas) |d| {
            const target = if (direction == .forward) d.after else d.before;
            if (target) |entry| {
                std.debug.assert(self.authoring_interns.count() < intern.max_entries or self.authoring_interns.contains(d.key));
                self.authoring_interns.putAssumeCapacity(d.key, entry);
                if (self.bulkAt(entry.row) == null) {
                    self.authoring_intern_rows.putAssumeCapacity(entry.row, d.key);
                }
            }
        }
        if (self.authoring_interns.count() == 0) {
            self.authoring_interns.deinit(self.allocator);
            self.authoring_interns = .empty;
            self.authoring_intern_rows.deinit(self.allocator);
            self.authoring_intern_rows = .empty;
        }
    }
    fn membership(row: u32, type_id: u16) u64 {
        return (@as(u64, row) << 16) | type_id;
    }
    pub fn commit(self: *EditOverlay, base: Base) !Summary {
        return self.commitWithHolderScan(base, null);
    }
    /// Internal helper path reusing a complete transaction-local holder scan.
    pub fn commitWithHolderScan(self: *EditOverlay, base: Base, scanned: ?@import("delete_check.zig").HolderScan) !Summary {
        if (self.pending == null) return error.NoTransaction;
        errdefer self.abort();
        if (self.pending.?.bulk_batch != null) return self.commitBulk();
        try self.deferredChecks(base, scanned);
        if (self.pending.?.header == null and try self.unchangedPending(base)) {
            self.abort(); // Release private reservations; their IDs stay burned.
            return .{ .revision = self.revision, .touched_ids = &.{}, .relationship_records_changed = false, .geometry_affecting_changed = false };
        }
        const revision = std.math.add(u64, self.revision, 1) catch return error.RevisionOverflow;
        const pending = &self.pending.?;
        const required_slots = self.appended.items.len + pending.created.items.len;
        var additions: @import("map.zig").Map(u64, void) = .empty;
        defer additions.deinit(self.allocator);
        const TypeAddition = struct { count: usize = 0, list: std.ArrayList(u32) = .empty };
        var per_type: @import("map.zig").Map(u16, TypeAddition) = .empty;
        defer {
            var lists = per_type.valueIterator();
            while (lists.next()) |item| item.list.deinit(self.allocator);
            per_type.deinit(self.allocator);
        }
        var relationships = false;
        var geometry = false;
        for (pending.changes.items) |change| {
            classifySemantics(base, change.previous, &relationships);
            classifySemantics(base, change.next, &relationships);
            // Membership changes can remove semantic subjects or targets even
            // when the deleted/created record is not itself a relationship.
            if (change.previous != .record or change.next != .record or change.previous.record.type_id != change.next.record.type_id) relationships = true;
            geometry = geometry or self.geometryChanged(base, change.previous, change.next);
            if (change.row < self.base_rows) {
                if (self.touched.bit_length == 0) self.touched = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.base_rows);
            } else if (self.bulkAt(change.row) == null) {
                if (change.next == .record) {
                    const type_id = change.next.record.type_id;
                    const key = membership(change.row, type_id);
                    if (!self.type_memberships.contains(key)) {
                        const added = try additions.getOrPut(self.allocator, key);
                        if (!added.found_existing) {
                            const count = try per_type.getOrPut(self.allocator, type_id);
                            if (!count.found_existing) count.value_ptr.* = .{};
                            count.value_ptr.count += 1;
                        }
                    }
                }
            }
        }
        // Preflight may grow capacities, but must not insert published keys or
        // placeholders: failure/abort leaves the exact previous live structures.
        var new_touched: u32 = 0;
        var bulk_changes: u32 = 0;
        var staged_rows = pending.latest.keyIterator();
        while (staged_rows.next()) |row| {
            if (row.* < self.base_rows and !self.touched_map.contains(row.*)) new_touched += 1;
            if (row.* >= self.base_rows and self.bulkAt(row.*) != null) bulk_changes += 1;
        }
        try self.touched_map.ensureUnusedCapacity(self.allocator, new_touched);
        try self.bulk_overrides.ensureUnusedCapacity(self.allocator, bulk_changes);
        try self.per_type_appended.ensureUnusedCapacity(self.allocator, per_type.count());
        var counts = per_type.iterator();
        while (counts.next()) |item| {
            if (self.per_type_appended.getPtr(item.key_ptr.*)) |list| {
                try list.ensureUnusedCapacity(self.allocator, item.value_ptr.count);
            } else try item.value_ptr.list.ensureUnusedCapacity(self.allocator, item.value_ptr.count);
        }
        try self.type_memberships.ensureUnusedCapacity(self.allocator, additions.count());
        try self.appended.ensureTotalCapacity(self.allocator, required_slots);
        try self.appended_ids.ensureTotalCapacity(self.allocator, required_slots);
        // New reservations are all above published IDs. Sort only when the
        // caller filled a reservation out of order; the usual create run is O(N).
        if (!pending.created_in_id_order) wasm_sort.sortUnstable(Created, pending.created.items, {}, Created.lessThan);
        var tail: ?SlotRange = if (self.id_ranges.items.len == 0) null else self.id_ranges.items[self.id_ranges.items.len - 1];
        var new_ranges: usize = 0;
        for (pending.created.items) |created| {
            if (tail != null and tail.?.extends(created.id, created.row)) {
                tail.?.last = created.id;
            } else {
                new_ranges += 1;
                tail = .{ .first = created.id, .last = created.id, .slot_base = created.row };
            }
        }
        const intern_deltas = try self.buildInternDeltas(pending);
        errdefer self.allocator.free(intern_deltas);
        try self.reserveInternDeltas(intern_deltas, .forward);
        try self.id_ranges.ensureUnusedCapacity(self.allocator, new_ranges);
        try self.history.ensureUnusedCapacity(self.allocator, 1);
        try self.timeline.ensureTotalCapacity(self.allocator, self.cursor + 1);
        const delta = self.prepareDeleteDelta(pending.changes.items, .forward);
        // No fallible operations below this line. Log branch storage is retained.
        self.publishDeleteDelta(delta, pending.changes.items, .forward);
        self.guid_index.publish(self, base, revision, pending.changes.items);
        counts = per_type.iterator();
        while (counts.next()) |item| {
            const result = self.per_type_appended.getOrPutAssumeCapacity(item.key_ptr.*);
            if (!result.found_existing) {
                result.value_ptr.* = item.value_ptr.list;
                item.value_ptr.list = .empty; // Ownership is now published.
            }
        }
        while (self.appended.items.len < required_slots) self.appended.appendAssumeCapacity(.inactive);
        self.appended_ids.items.len = required_slots;
        for (pending.created.items) |created| {
            self.appended_ids.items[created.row - self.base_rows - self.bulk_rows] = created.id;
            const ranges = self.id_ranges.items;
            if (ranges.len != 0 and ranges[ranges.len - 1].extends(created.id, created.row)) {
                ranges[ranges.len - 1].last = created.id;
            } else self.id_ranges.appendAssumeCapacity(.{ .first = created.id, .last = created.id, .slot_base = created.row });
        }
        for (pending.changes.items) |*change| {
            change.revision = revision;
            if (self.visibilityChanged(base, change.previous, change.next)) self.visibility_revision = revision;
            self.publish(change.row, change.next);
            if (change.row >= self.base_rows and change.next == .record and self.bulkAt(change.row) == null) {
                const type_id = change.next.record.type_id;
                const result = self.type_memberships.getOrPutAssumeCapacity(membership(change.row, type_id));
                if (!result.found_existing) self.per_type_appended.getPtr(type_id).?.appendAssumeCapacity(change.row);
            }
        }
        self.applyInternDeltas(intern_deltas, .forward);
        const index = self.history.items.len;
        const header_change: ?HeaderChange = if (pending.header) |next| .{ .previous = self.header, .next = next } else null;
        if (header_change) |change| self.header = change.next;
        self.history.appendAssumeCapacity(.{ .parent = self.head(), .changes = pending.changes, .ids = pending.ids, .intern_deltas = intern_deltas, .relationships = relationships, .geometry = geometry, .visibility = self.visibility_revision == revision, .header = header_change });
        pending.deinitIndexes(self.allocator);
        self.pending = null;
        self.discardRedoInternMetadata();
        self.timeline.items.len = self.cursor;
        self.timeline.appendAssumeCapacity(index);
        self.cursor += 1;
        self.revision = revision;
        return self.summary(index);
    }
    fn unchangedPending(self: *EditOverlay, base: Base) !bool {
        const statement = @import("diff.zig").statement;
        var latest = self.pending.?.latest.iterator();
        while (latest.next()) |item| {
            const before = self.state(base, item.key_ptr.*);
            const after = self.pending.?.changes.items[item.value_ptr.*].next;
            if (before != .record or after != .record) return false;
            const old = try statement(self.bytes(base, before.record));
            const current = try statement(self.bytes(base, after.record));
            if (!std.mem.eql(u8, old, current)) return false;
        }
        return true;
    }
    fn publish(self: *EditOverlay, row: u32, next: State) void {
        const was_live = if (row < self.base_rows) if (self.touched.bit_length != 0 and self.touched.isSet(row)) self.touched_map.get(row).?.live() else true else self.appendedLive(row);
        if (was_live and !next.live()) self.live_count -= 1;
        if (!was_live and next.live()) self.live_count += 1;
        if (row < self.base_rows) {
            const was_changed = self.touched.isSet(row);
            self.touched_map.getOrPutAssumeCapacity(row).value_ptr.* = next;
            const is_original = next == .record and next.record.handle == .base;
            if (!was_changed and !is_original) self.live_changes += 1;
            if (was_changed and is_original) self.live_changes -= 1;
            self.touched.setValue(row, !is_original);
        } else {
            if (!was_live and next.live()) self.live_changes += 1;
            if (was_live and !next.live()) self.live_changes -= 1;
            if (self.authoring_intern_rows.fetchRemove(row)) |kv| self.evictIntern(kv.value, row);
            const batch = self.bulkBefore(row);
            if (batch) |b| {
                const offset = row - b.first_row;
                if (offset < b.ids.count) {
                    if (offset < b.intern_keys.len) self.evictIntern(b.intern_keys[offset], row);
                    if (self.isBulkOriginal(row, next)) {
                        _ = self.bulk_overrides.remove(row);
                    } else self.bulk_overrides.putAssumeCapacity(row, next);
                    return;
                }
                self.appended.items[b.ordinary_before + (offset - b.ids.count)] = next;
            } else self.appended.items[row - self.base_rows] = next;
        }
    }
    fn summary(self: *const EditOverlay, index: usize) Summary {
        const transaction = self.history.items[index];
        return .{
            .revision = self.revision,
            .touched_ids = transaction.ids.items,
            .relationship_records_changed = transaction.relationships,
            .geometry_affecting_changed = transaction.geometry,
            .created_range = if (transaction.bulk_index) |i| self.bulk_batches.items[i].ids else null,
        };
    }
    /// Never fails: on allocation failure the optional index is dropped and
    /// delete checks use the other query paths.
    fn prepareDeleteDelta(self: *EditOverlay, changes: []const Change, direction: delete_index.Direction) delete_index.Delta.Update {
        const cache = if (self.delete_cache) |*cache| cache else return .{};
        if (cache.index == null) return .{};
        return cache.delta.prepare(cache.allocator, self, changes, direction) catch {
            cache.dropUnderPressure(self.delete_fallback_scans);
            return .{};
        };
    }
    /// Consumes `prepared`, which `prepareDeleteDelta` allocated from the
    /// cache allocator; publication frees it with the same allocator.
    fn publishDeleteDelta(self: *EditOverlay, prepared: delete_index.Delta.Update, changes: []const Change, direction: delete_index.Direction) void {
        var update = prepared;
        const cache = if (self.delete_cache) |*cache| cache else return std.debug.assert(update.rows.capacity == 0);
        if (cache.index == null) return std.debug.assert(update.rows.capacity == 0);
        update.publish(&cache.delta, cache.allocator, changes, direction);
    }
    pub fn undo(self: *EditOverlay) !Summary {
        if (self.pending != null) return error.TransactionActive;
        if (self.cursor == 0) return error.NoUndo;
        const revision = std.math.add(u64, self.revision, 1) catch return error.RevisionOverflow;
        const index = self.timeline.items[self.cursor - 1];
        const changes = self.history.items[index].changes.items;
        const intern_deltas = self.history.items[index].intern_deltas;
        // A staged reference query can clear the dirty set before an abort
        // adds unrelated rows. Reserve for history rows before publishing.
        if (self.reference_index != null) self.reserveUnusedReferenceDirty(changes.len) catch |err| {
            if (err == error.OutOfMemory and memory.is_wasm and !memory.referenceIndexBorrowed()) {
                self.reclaimReferenceIndexInPlace();
                _ = memory.reclaimUnusedPages();
            } else return err;
        };
        try self.reserveInternDeltas(intern_deltas, .backward);
        const delta = self.prepareDeleteDelta(changes, .backward);
        // Nothing below can fail, so bulk visibility changes only after the reservation.
        self.publishDeleteDelta(delta, changes, .backward);
        if (self.history.items[index].bulk_index) |batch| self.setBulkLive(batch, false);
        if (self.history.items[index].visibility) self.visibility_revision = revision;
        var i = changes.len;
        while (i != 0) {
            i -= 1;
            self.markReferenceDirty(changes[i].row);
            self.publish(changes[i].row, changes[i].previous);
        }
        self.applyInternDeltas(intern_deltas, .backward);
        if (self.history.items[index].header) |change| self.header = change.previous;
        self.cursor -= 1;
        self.revision = revision;
        return self.summary(index);
    }
    pub fn redo(self: *EditOverlay) !Summary {
        if (self.pending != null) return error.TransactionActive;
        if (self.cursor == self.timeline.items.len) return error.NoRedo;
        const revision = std.math.add(u64, self.revision, 1) catch return error.RevisionOverflow;
        const index = self.timeline.items[self.cursor];
        const changes = self.history.items[index].changes.items;
        const intern_deltas = self.history.items[index].intern_deltas;
        if (self.reference_index != null) self.reserveUnusedReferenceDirty(changes.len) catch |err| {
            if (err == error.OutOfMemory and memory.is_wasm and !memory.referenceIndexBorrowed()) {
                self.reclaimReferenceIndexInPlace();
                _ = memory.reclaimUnusedPages();
            } else return err;
        };
        if (self.history.items[index].bulk_index) |batch_index| {
            const batch = &self.bulk_batches.items[batch_index];
            if (batch.intern_keys.len != 0)
                try self.authoring_interns.ensureUnusedCapacity(self.allocator, @intCast(batch.intern_keys.len));
        }
        try self.reserveInternDeltas(intern_deltas, .forward);
        const delta = self.prepareDeleteDelta(changes, .forward);
        self.publishDeleteDelta(delta, changes, .forward);
        if (self.history.items[index].bulk_index) |batch| self.setBulkLive(batch, true);
        if (self.history.items[index].visibility) self.visibility_revision = revision;
        for (changes) |change| {
            self.markReferenceDirty(change.row);
            self.publish(change.row, change.next);
        }
        self.applyInternDeltas(intern_deltas, .forward);
        if (self.history.items[index].header) |change| self.header = change.next;
        self.cursor += 1;
        self.revision = revision;
        return self.summary(index);
    }
    pub fn head(self: *const EditOverlay) ?usize {
        return if (self.cursor == 0) null else self.timeline.items[self.cursor - 1];
    }
    pub fn savePoint(self: *EditOverlay) !void {
        self.commitSavePoint(try self.prepareSavePoint());
    }
    pub const SavedStates = @import("map.zig").Map(u32, State);
    /// The part of a save point that can fail. `commitSavePoint` takes the
    /// result, with no edit in between, or the caller frees it.
    pub fn prepareSavePoint(self: *const EditOverlay) !SavedStates {
        if (self.pending != null) return error.TransactionActive;
        var states: SavedStates = .empty;
        errdefer states.deinit(self.allocator);
        // Match the writer: only published bits identify changed base rows.
        // The bitset is lazily allocated, so even an in-range map key is not
        // necessarily a valid bit index (an untouched overlay has zero bits).
        var touched = self.touched.iterator(.{});
        while (touched.next()) |row| try states.put(self.allocator, @intCast(row), self.touched_map.get(@intCast(row)).?);
        for (self.appended.items, 0..) |item, i| if (item.live()) try states.put(self.allocator, self.ordinaryRow(@intCast(i)), item);
        var overrides = self.bulk_overrides.iterator();
        while (overrides.next()) |item| try states.put(self.allocator, item.key_ptr.*, item.value_ptr.*);
        return states;
    }
    pub fn commitSavePoint(self: *EditOverlay, states: SavedStates) void {
        self.saved_states.deinit(self.allocator);
        self.saved_states = states;
        self.saved_header = self.header;
        for (self.bulk_batches.items) |*batch| batch.saved = batch.live;
        self.saved_revision = self.revision;
        self.save_head = self.head();
        self.unsaved_baseline = false;
    }
    pub fn dirty(self: *const EditOverlay) bool {
        return self.unsaved_baseline or self.head() != self.save_head;
    }
    pub const ClearPreflight = extern struct {
        needed_bytes: u64 = 0,
        available_bytes: u64 = 0,
        live_bytes: u64 = 0,
        reclaimable_bytes: u64 = 0,
        fits: u32 = 1,
        reserved: u32 = 0,
    };
    const Relocation = struct { entry: *Entry, handle: storage.Handle };
    const NativeRelocation = struct { entry: *Entry, handle: storage.Handle, twin: ?*Entry };
    const StateMap = @import("map.zig").Map(u32, State);
    const LiveEntries = struct {
        owner: *EditOverlay,
        map: StateMap.Iterator,
        saved: StateMap.Iterator,
        overrides: StateMap.Iterator,
        appended: []State,
        index: usize = 0,
        // Header patches have no twin: each body is relocated on its own.
        header: ?*Entry = null,
        saved_header: ?*Entry = null,
        twin: ?*Entry = null,

        fn matching(candidate: ?*State, entry: Entry) ?*Entry {
            const item = candidate orelse return null;
            if (item.* != .record or item.record.handle != .arena or entry.handle != .arena) return null;
            if (item.record.len != entry.len) return null;
            const left = item.record.handle.arena;
            const right = entry.handle.arena;
            return if (std.meta.eql(left, right)) &item.record else null;
        }
        fn next(self: *LiveEntries, comptime native: bool) ?*Entry {
            self.twin = null;
            if (self.header) |entry| {
                self.header = null;
                return entry;
            }
            if (self.saved_header) |entry| {
                self.saved_header = null;
                return entry;
            }
            while (self.map.next()) |item| {
                if (item.value_ptr.* != .record or item.value_ptr.record.handle != .arena) continue;
                if (native) self.twin = matching(self.owner.saved_states.getPtr(item.key_ptr.*), item.value_ptr.record);
                return &item.value_ptr.record;
            }
            while (self.saved.next()) |item| {
                if (item.value_ptr.* != .record or item.value_ptr.record.handle != .arena) continue;
                // Skip a saved body only when the current entry yielded for
                // the same row (touched, bulk override or appended) shares
                // its handle and will carry it as a twin.
                if (native and matching(self.owner.currentEntryState(item.key_ptr.*), item.value_ptr.record) != null) continue;
                return &item.value_ptr.record;
            }
            while (self.overrides.next()) |item| {
                if (item.value_ptr.* != .record) continue;
                // savePoint copies overrides into saved_states under the same
                // row, so only an identical saved handle there is a twin.
                if (native) self.twin = matching(self.owner.saved_states.getPtr(item.key_ptr.*), item.value_ptr.record);
                return &item.value_ptr.record;
            }
            while (self.index < self.appended.len) {
                const item = &self.appended[self.index];
                self.index += 1;
                if (item.* != .record or item.record.handle != .arena) continue;
                if (native) {
                    const row = self.owner.ordinaryRow(@intCast(self.index - 1));
                    self.twin = matching(self.owner.saved_states.getPtr(row), item.record);
                }
                return &item.record;
            }
            return null;
        }
    };
    fn liveEntries(self: *EditOverlay) LiveEntries {
        return .{
            .owner = self,
            .map = self.touched_map.iterator(),
            .saved = self.saved_states.iterator(),
            .overrides = self.bulk_overrides.iterator(),
            .appended = self.appended.items,
            .header = if (self.header) |*patch| &patch.body else null,
            .saved_header = if (self.saved_header) |*patch| &patch.body else null,
        };
    }
    /// The current state LiveEntries yields for `row`, mirroring `state`:
    /// touched base rows, bulk overrides (a constructed bulk row lives in
    /// pinned batch storage, not an entry) and ordinary appended rows.
    fn currentEntryState(self: *EditOverlay, row: u32) ?*State {
        if (row < self.base_rows) return self.touched_map.getPtr(row);
        const index = if (self.bulkBefore(row)) |batch| blk: {
            const offset = row - batch.first_row;
            if (offset < batch.ids.count) return self.bulk_overrides.getPtr(row);
            break :blk batch.ordinary_before + (offset - batch.ids.count);
        } else row - self.base_rows;
        return if (index < self.appended.items.len) &self.appended.items[index] else null;
    }
    /// Used bytes of current body chunks that a revision pin reads, except
    /// chunks of live or saved bulk batches, which `pinnedBulkBytes` counts.
    fn pinnedBodyBytes(self: *const EditOverlay) u64 {
        var total: u64 = 0;
        chunks: for (self.arena.active.items) |index| {
            const chunk = self.arena.chunks.items[index];
            if (chunk.pins == 0) continue;
            for (self.bulk_batches.items) |batch| if (batch.live or batch.saved) {
                for (batch.chunks.items) |item| if (item.index == index) continue :chunks;
            };
            total += chunk.used;
        }
        return total;
    }
    fn pinnedBulkBytes(self: *const EditOverlay) u64 {
        var total: u64 = 0;
        for (self.bulk_batches.items) |batch| if (batch.live or batch.saved) {
            total += batch.used_bytes;
        };
        return total;
    }
    const ClearPlan = struct {
        result: ClearPreflight,
        count: usize,
        active_capacity: usize,
        chunk_capacity: usize,
    };
    const ClearBodyPlan = struct {
        count: usize = 0,
        groups: usize = 0,
        new_chunks: usize = 0,
        needed: u64 = 0,
        reused: u64 = 0,
        live_bytes: u64 = 0,
    };
    fn clearBodyPlan(self: *EditOverlay, pages: ?*memory.PagePlan, comptime native: bool) ClearBodyPlan {
        // Planning flags reserve only ALREADY free chunks. Old history bodies
        // must remain readable on every failure, including after a partial copy.
        defer for (self.arena.chunks.items) |*chunk| {
            chunk.planning = false;
        };
        var plan: ClearBodyPlan = .{};
        var vacant: usize = 0;
        for (self.arena.chunks.items) |chunk| {
            if (chunk.bytes.len == 0) vacant += 1;
        }
        var live = self.liveEntries();
        var capacity: usize = 0;
        var used: usize = 0;
        var dedicated = false;
        while (live.next(native)) |entry| {
            plan.count += 1;
            plan.live_bytes += entry.len;
            if (plan.groups != 0 and !dedicated and entry.len <= self.arena.chunk_bytes and capacity - used >= entry.len) {
                used += entry.len;
                continue;
            }
            plan.groups += 1;
            const required = std.mem.alignForward(usize, @max(@as(usize, entry.len), self.arena.chunk_bytes), storage.page_bytes);
            var best: ?usize = null;
            for (self.arena.chunks.items, 0..) |chunk, index| {
                if (chunk.reusable() and !chunk.index_pool and !chunk.planning and chunk.bytes.len >= required and (best == null or chunk.bytes.len < self.arena.chunks.items[best.?].bytes.len)) best = index;
            }
            capacity = required;
            plan.needed += required;
            if (best) |index| {
                self.arena.chunks.items[index].planning = true;
                capacity = self.arena.chunks.items[index].bytes.len;
                plan.reused += required;
            } else {
                if (vacant == 0) plan.new_chunks += 1 else vacant -= 1;
                if (pages) |budget| budget.take(required);
            }
            used = entry.len;
            dedicated = entry.len > self.arena.chunk_bytes;
        }
        return plan;
    }
    fn clearPlan(self: *EditOverlay, free_linear_bytes: u64, comptime native: bool) !ClearPlan {
        if (self.pending != null) return error.TransactionActive;
        const body = self.clearBodyPlan(null, native);
        const active_capacity = self.arena.active.items.len + body.groups;
        const chunk_capacity = self.arena.chunks.items.len + body.new_chunks;
        const Move = if (native) NativeRelocation else Relocation;
        const requests = [_]memory.Request{
            .{ .bytes = try std.math.mul(usize, body.count, @sizeOf(Move)), .alignment = .of(Move) },
            .{
                .bytes = if (active_capacity > self.arena.active.capacity) active_capacity * @sizeOf(u32) else 0,
                .alignment = .of(u32),
                .replaced_bytes = self.arena.active.capacity * @sizeOf(u32),
            },
            .{
                .bytes = if (chunk_capacity > self.arena.chunks.capacity) chunk_capacity * @sizeOf(storage.Chunk) else 0,
                .alignment = .of(storage.Chunk),
                .replaced_bytes = self.arena.chunks.capacity * @sizeOf(storage.Chunk),
            },
        };
        var linear = free_linear_bytes;
        // The native variant charges every metadata request in full against
        // host headroom; only the WASM allocator has a size-class/page model.
        var page_plan: ?memory.PagePlan = if (!native and memory.is_wasm) memory.PagePlan.init() else null;
        const metadata = if (native) native_cost: {
            var total: u64 = 0;
            for (requests) |request| total = try std.math.add(u64, total, request.bytes);
            break :native_cost memory.Cost{ .needed = total };
        } else if (page_plan) |*pages| planned: {
            // Metadata allocates before copying any bodies. Simulate its page
            // requests first, then visit the body runs in the same copy order.
            const cost = memory.costWithPages(&requests, pages);
            _ = self.clearBodyPlan(pages, native);
            if (pages.available_on_failure) |available| linear = @min(linear, available);
            break :planned cost;
        } else memory.cost(&requests);
        const needed = body.needed +| metadata.needed;
        const available = linear +| body.reused +| metadata.reused;
        return .{
            .count = body.count,
            .active_capacity = active_capacity,
            .chunk_capacity = chunk_capacity,
            .result = .{
                .needed_bytes = needed,
                .available_bytes = available,
                .live_bytes = body.live_bytes + self.pinnedBulkBytes(),
                // Clear frees every current body chunk, but one a revision pin
                // reads stays out of reuse, so its bytes are not reclaimable.
                .reclaimable_bytes = self.historyBytesImpl(native) -| self.pinnedBodyBytes(),
                .fits = @intFromBool(needed <= available),
            },
        };
    }
    /// Allocation-free query. Only reusable chunks and metadata size classes
    /// that this exact clear can consume count as committed-but-free memory.
    pub fn canClearHistory(self: *EditOverlay, free_linear_bytes: u64) !ClearPreflight {
        return (try self.clearPlan(free_linear_bytes, false)).result;
    }
    pub fn clearHistory(self: *EditOverlay, free_linear_bytes: u64) !Summary {
        return self.clearWithPlan(try self.clearPlan(free_linear_bytes, false), false);
    }
    pub fn nativeClearPreflight(self: *EditOverlay, headroom: u64) !ClearPreflight {
        return (try self.clearPlan(headroom, true)).result;
    }
    pub fn nativeClearHistory(self: *EditOverlay, headroom: u64) !Summary {
        return self.clearWithPlan(try self.clearPlan(headroom, true), true);
    }
    fn clearWithPlan(self: *EditOverlay, plan: ClearPlan, comptime native: bool) !Summary {
        if (plan.result.fits == 0) return error.ClearHistoryHeadroom;
        if (self.storage_generation == std.math.maxInt(u64)) return error.RevisionOverflow;
        const relocations = try self.allocator.alloc(if (native) NativeRelocation else Relocation, plan.count);
        defer self.allocator.free(relocations);
        try self.arena.active.ensureTotalCapacityPrecise(self.allocator, plan.active_capacity);
        try self.arena.chunks.ensureTotalCapacityPrecise(self.allocator, plan.chunk_capacity);
        const checkpoint = self.arena.mark();
        // Release no-live-body chunks first, into a quarantined free list.
        // Their undo/redo bytes cannot be overwritten until publication. A
        // failed partial copy simply restores their ownership flags.
        var current = self.liveEntries();
        while (current.next(native)) |entry| self.arena.chunks.items[entry.handle.arena.chunk].planning = true;
        for (self.bulk_batches.items) |batch| batch.pin(&self.arena);
        for (self.arena.active.items[0..checkpoint.count]) |chunk| {
            if (!self.arena.chunks.items[chunk].planning) {
                self.arena.chunks.items[chunk].free = true;
                self.arena.chunks.items[chunk].retiring = true;
            }
        }
        defer for (self.arena.chunks.items) |*chunk| {
            if (chunk.retiring) chunk.free = false;
            chunk.retiring = false;
            chunk.planning = false;
        };
        errdefer self.arena.rewind(checkpoint);
        var live = self.liveEntries();
        var index: usize = 0;
        while (live.next(native)) |entry| : (index += 1) {
            const body = self.arena.body(entry.handle.arena, entry.len);
            const handle = try self.arena.appendForClear(body, index != 0);
            relocations[index] = if (native)
                .{ .entry = entry, .handle = handle, .twin = live.twin }
            else
                .{ .entry = entry, .handle = handle };
        }
        // Everything fallible is complete. Publish the staged ownership and
        // handles together, then discard logs without rewriting their entries.
        for (relocations) |relocation| {
            relocation.entry.handle = .{ .arena = relocation.handle };
            if (native) if (relocation.twin) |twin| {
                twin.handle = relocation.entry.handle;
            };
        }
        for (self.arena.active.items[checkpoint.count..]) |chunk| self.arena.trimDedicated(chunk);
        for (self.arena.active.items[0..checkpoint.count]) |chunk| {
            self.arena.chunks.items[chunk].free = true;
            self.arena.chunks.items[chunk].retiring = false;
            self.arena.chunks.items[chunk].planning = false;
        }
        self.discardRedoInternMetadata();
        for (self.bulk_batches.items) |*batch| {
            if (!batch.live and batch.intern_keys.len != 0) {
                self.allocator.free(batch.intern_keys);
                batch.intern_keys = &.{};
            }
            if (batch.live or batch.saved) {
                batch.pin(&self.arena);
            } else if (batch.pins != 0) {
                // A revision pin still reads this batch. Its last release
                // drops the metadata; its chunks stay out of reuse until then.
                batch.release_deferred = true;
            } else {
                batch.release(self.allocator);
                batch.used_bytes = 0;
            }
        }
        var active_count: usize = 0;
        for (self.arena.active.items, 0..) |chunk, i| {
            const item = &self.arena.chunks.items[chunk];
            if (i < checkpoint.count and !item.planning) continue;
            item.free = false;
            self.arena.active.items[active_count] = chunk;
            active_count += 1;
        }
        self.arena.active.items.len = active_count;
        if (self.arena.small_bulk) |chunk| if (self.arena.chunks.items[chunk].free) {
            self.arena.small_bulk = null;
        };
        self.arena.recycleLargeChunks();
        const was_dirty = self.dirty();
        for (self.history.items) |*transaction| {
            transaction.changes.deinit(self.allocator);
            transaction.ids.deinit(self.allocator);
            self.allocator.free(transaction.intern_deltas);
        }
        self.history.deinit(self.allocator);
        self.history = .empty;
        self.timeline.deinit(self.allocator);
        self.timeline = .empty;
        self.cursor = 0;
        self.save_head = null;
        self.unsaved_baseline = was_dirty;
        self.storage_generation += 1;
        if (self.reference_retry_after_clear) {
            self.reference_scan_mode = false;
            self.reference_retry_after_clear = false;
        }
        return .{ .revision = self.revision, .touched_ids = &.{}, .relationship_records_changed = false, .geometry_affecting_changed = false };
    }
    /// Retained log allocations and superseded bodies, including discarded
    /// redo branches. Current live bodies are model storage, not history.
    pub fn historyBytes(self: *const EditOverlay) usize {
        return self.historyBytesImpl(false);
    }
    pub fn nativeHistoryBytes(self: *const EditOverlay) usize {
        return self.historyBytesImpl(true);
    }
    fn historyBytesImpl(self: *const EditOverlay, comptime native: bool) usize {
        var total = self.history.capacity * @sizeOf(Transaction) + self.timeline.capacity * @sizeOf(usize);
        for (self.history.items) |transaction| total += transaction.changes.capacity * @sizeOf(Change) + transaction.ids.capacity * @sizeOf(u64) + transaction.intern_deltas.len * @sizeOf(InternDelta);
        for (self.bulk_batches.items) |batch| {
            if (!batch.live) total += batch.intern_keys.len * @sizeOf(intern.Key);
        }
        // During a transaction exclude its uncommitted tail from history.
        if (self.pending) |pending| {
            for (self.arena.active.items[0..pending.mark.count], 0..) |index, position| total += if (position + 1 == pending.mark.count) pending.mark.used else self.arena.chunks.items[index].used;
        } else total += self.arena.usedBytes();
        // Live bodies are current model storage, not undo/redo history.
        var live_bytes: usize = 0;
        var live = @constCast(self).liveEntries();
        while (live.next(native)) |entry| live_bytes += entry.len;
        return total -| live_bytes -| @as(usize, @intCast(self.pinnedBulkBytes()));
    }
    pub fn attr(text: []const u8, index: usize) ?[]const u8 {
        var iterator = AttrIterator.init(text);
        var i: usize = 0;
        while (iterator.next()) |raw| : (i += 1) if (i == index) return std.mem.trim(u8, raw, " \t\r\n");
        return null;
    }
    pub fn attrCount(text: []const u8) u32 {
        var iterator = AttrIterator.init(text);
        var count: u32 = 0;
        while (iterator.next() != null) count += 1;
        return count;
    }
};
