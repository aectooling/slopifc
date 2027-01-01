//! Owner-local native edit state. Core pointers only escape behind this owner's lock.
const std = @import("std");
const builtin = @import("builtin");
const records = @import("parser/record_store.zig");
const edit = @import("edit/overlay.zig");
const writer = @import("edit/writer.zig");
const read = @import("edit/reader.zig");
const semantic = @import("semantic/queries.zig");
const property_table = @import("semantic/property_table.zig");
const table_values = @import("semantic/table_values.zig");
const Schema = @import("schema/metadata.zig").Schema;
pub const pins = @import("edit/pin.zig");
const compare = @import("native_edit_compare.zig");
pub const point_table = @import("edit/points.zig");

pub const a = if (builtin.is_test) test_heap.allocator() else std.heap.c_allocator;
/// Lets a test fail the nth allocation from here on.
pub var test_heap: std.testing.FailingAllocator = .init(std.heap.c_allocator, .{});
pub const io = std.Io.Threaded.global_single_threaded.io();

/// OS entropy for native owners. Use this, not `io.randomSecure`.
///
/// When the libc has no `getrandom` (glibc < 2.25, as in the Linux .NET and
/// manylinux_2_17 builds), Zig 0.17.1's `Threaded.randomSecure` reads
/// /dev/urandom and then returns `error.EntropyUnavailable` anyway: the branch
/// has no `return` after its read loop. Those builds use the kernel directly.
pub fn randomSecure(buffer: []u8) std.Io.RandomSecureError!void {
    if (comptime @import("builtin").os.tag == .linux and @TypeOf(std.posix.system.getrandom) == void)
        return linuxRandom(buffer);
    return io.randomSecure(buffer);
}

/// The getrandom syscall, or /dev/urandom on kernels older than 3.17.
pub fn linuxRandom(buffer: []u8) error{EntropyUnavailable}!void {
    const linux = std.os.linux;
    var i: usize = 0;
    while (i < buffer.len) {
        const rc = linux.getrandom(buffer[i..].ptr, buffer.len - i, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => i += rc,
            .INTR => {},
            .NOSYS => return linuxUrandom(buffer[i..]),
            else => return error.EntropyUnavailable,
        }
    }
}

pub fn linuxUrandom(buffer: []u8) error{EntropyUnavailable}!void {
    const linux = std.os.linux;
    const opened = while (true) {
        const rc = linux.openat(linux.AT.FDCWD, "/dev/urandom", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => break rc,
            .INTR => {},
            else => return error.EntropyUnavailable,
        }
    };
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    var i: usize = 0;
    while (i < buffer.len) {
        const rc = linux.read(fd, buffer[i..].ptr, buffer.len - i);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return error.EntropyUnavailable else {
                i += rc;
            },
            .INTR => {},
            else => return error.EntropyUnavailable,
        }
    }
}
pub const default_chunk = 64 * 1024;
pub const max_chunk = 1024 * 1024;

const RefCount = struct {
    count: std.atomic.Value(usize) = .init(1),

    pub fn retain(self: *RefCount) void {
        _ = self.count.fetchAdd(1, .monotonic);
    }
    pub fn drop(self: *RefCount) bool {
        return self.count.fetchSub(1, .acq_rel) == 1;
    }
};

pub const Cancellation = struct {
    refs: RefCount = .{},
    requested: std.atomic.Value(u32) = .init(0),
    pub fn retain(self: ?*Cancellation) void {
        if (self) |token| token.refs.retain();
    }
    pub fn release(self: ?*Cancellation) void {
        if (self) |token| if (token.refs.drop()) a.destroy(token);
    }
    pub fn check(self: ?*const Cancellation) error{Cancelled}!void {
        if (self) |token| {
            if (token.requested.load(.acquire) != 0) return error.Cancelled;
        }
    }
    pub fn asPoller(self: *const Cancellation) records.RecordStore.Cancellation {
        return .{ .context = self, .requested = poll };
    }
    fn poll(context: *const anyopaque) bool {
        const token: *const Cancellation = @ptrCast(@alignCast(context));
        return token.requested.load(.acquire) != 0;
    }
};

/// All owner-allocator calls run under its mutex (or before publishing the owner).
pub const Budget = struct {
    cap: u64,
    live: usize = 0,
    peak: usize = 0,
    fail_after: ?usize = null,
    refused_capacity: bool = false,

    pub fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn allowed(self: *Budget, growth: usize) bool {
        if (self.fail_after) |n| {
            if (n == 0) return false;
            self.fail_after = n - 1;
        }
        if (growth <= self.headroom()) return true;
        self.refused_capacity = true;
        return false;
    }
    /// Count bytes allocated elsewhere, such as result arrays the caller
    /// owns, against the cap while a call runs. Pair with `discharge`.
    pub fn charge(self: *Budget, bytes: u64) error{OutOfMemory}!void {
        if (bytes > self.headroom() or bytes > std.math.maxInt(usize) - self.live) return error.OutOfMemory;
        self.update(0, @intCast(bytes));
    }
    pub fn discharge(self: *Budget, bytes: u64) void {
        self.update(@intCast(bytes), 0);
    }
    pub fn headroom(self: Budget) u64 {
        return if (self.cap == 0) std.math.maxInt(u64) else self.cap - self.live;
    }
    fn update(self: *Budget, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.live, self.peak);
    }
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (!self.allowed(n)) return null;
        const ptr = a.rawAlloc(n, alignment, ra) orelse return null;
        self.update(0, n);
        return ptr;
    }
    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        // Growth uses a new request, the same peak modeled by native clear.
        if (n > bytes.len) return false;
        if (!a.rawResize(bytes, alignment, n, ra)) return false;
        self.update(bytes.len, n);
        return true;
    }
    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (n > bytes.len) return null;
        const ptr = a.rawRemap(bytes, alignment, n, ra) orelse return null;
        self.update(bytes.len, n);
        return ptr;
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        a.rawFree(bytes, alignment, ra);
        self.update(bytes.len, 0);
    }
};

pub const State = extern struct {
    lifecycle: u32 = 1, // editing
    dirty: u32 = 0,
    revision: u64 = 0,
    saved_revision: u64 = 0,
    storage_generation: u64 = 0,
    entity_count: u64 = 0,
    slot_high_water: u64 = 0,
    undo_count: u64 = 0,
    redo_count: u64 = 0,
    requested_bytes: u64 = 0,
    peak_requested_bytes: u64 = 0,
    owner_generation: u64 = 0,
};

pub const Change = extern struct {
    revision: u64 = 0,
    semantics_changed: u32 = 0,
    geometry_changed: u32 = 0,
    touched_ids: ?[*]const u64 = null,
    touched_count: u64 = 0,
    entity_count: u64 = 0,
    slot_high_water: u64 = 0,
};

pub const Bytes = extern struct {
    ptr: ?[*]const u8 = null,
    len: u64 = 0,

    pub fn from(data: []const u8) Bytes {
        return .{ .ptr = if (data.len == 0) null else data.ptr, .len = data.len };
    }
    pub fn slice(self: Bytes) error{InvalidArgument}![]const u8 {
        if (self.len == 0) return "";
        return (self.ptr orelse return error.InvalidArgument)[0 .. std.math.cast(usize, self.len) orelse return error.InvalidArgument];
    }
};

pub const ResultView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(ResultView),
    reserved: u64 = 0,
    kind: u32,
    final: u32 = 0,
    ordinal: u64 = 0,
    state: State = .{},
    change: Change = .{},
    preflight: edit.EditOverlay.ClearPreflight = .{},
    bytes: Bytes = .{},
    /// get_state only: the count walks every transaction and live row, too
    /// slow to repeat for each edit of a long session.
    history_bytes: u64 = 0,
};

pub const Cursor = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Cursor),
    reserved: u64 = 0,
    owner_generation: u64 = 0,
    revision: u64 = 0,
    storage_generation: u64 = 0,
    next_slot: u64 = 0,

    pub fn check(self: Cursor, owner: *const Owner) !u32 {
        if (self.abi_version != 1 or self.descriptor_size != @sizeOf(Cursor) or self.reserved != 0) return error.InvalidArgument;
        if (self.owner_generation != owner.generation) return error.WrongOwner;
        if (self.revision != owner.overlay.revision or self.storage_generation != owner.overlay.storage_generation) return error.RevisionChanged;
        if (self.next_slot > owner.overlay.slotHighWater()) return error.InvalidArgument;
        return @intCast(self.next_slot);
    }
};

pub const ReadRow = extern struct {
    id: u64,
    slot: u64,
    type_id: u32,
    attribute_count: u32 = std.math.maxInt(u32),
    type_name: Bytes = .{},
    guid: Bytes = .{},
};

pub const ReadView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(ReadView),
    reserved: u64 = 0,
    cursor: Cursor,
    count: u64 = 0,
    rows: ?[*]const ReadRow = null,
    integers: ?[*]const u64 = null,
    bytes: Bytes = .{},
};

pub const ReadResult = struct {
    arena: std.heap.ArenaAllocator,
    view: ReadView,

    pub fn setBytes(self: *ReadResult, bytes: []const u8) void {
        self.view.bytes = Bytes.from(bytes);
    }
};

/// IDs from one create, bootstrap or columnar builder call. `first_id` and
/// `record_count` describe the contiguous batch written by a bootstrap or
/// builder call (zero otherwise). `row_ids` holds one ID per input row, in
/// input order.
pub const CreatedView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(CreatedView),
    reserved: u64 = 0,
    first_id: u64 = 0,
    record_count: u64 = 0,
    map_id: u64 = 0,
    row_ids: ?[*]const u64 = null,
    row_count: u64 = 0,
    /// Bootstrap only: project, units, contexts, spatial structure and owner history.
    bootstrap: @import("edit/authoring.zig").Result = std.mem.zeroes(@import("edit/authoring.zig").Result),
    upper_bound: u64 = 0,
    body_bytes: u64 = 0,
};

pub const Result = struct {
    refs: RefCount = .{},
    view: ResultView,
    ids: []u64 = &.{},
    bytes: []u8 = &.{},
    read: ?ReadResult = null,
    /// Builder and bootstrap outputs, with `created_ids` owning the row IDs.
    created: ?CreatedView = null,
    created_ids: []u64 = &.{},
    placement_ids: []u64 = &.{},
    helper: ?*@import("native_edit_helpers.zig").Extra = null,
    edit_list: ?*@import("native_edit_list.zig").Report = null,
    comparison: ?*compare.Job = null,
    compare_view: ?compare.ResultView = null,
    compare_content: []u8 = &.{},
    chunk_allocation: ?[]align(@alignOf(ResultView)) u8 = null,

    pub fn create(kind: u32, count: usize) !*Result {
        const self = try a.create(Result);
        errdefer a.destroy(self);
        self.* = .{ .view = .{ .kind = kind }, .ids = try a.alloc(u64, count) };
        return self;
    }
    pub fn release(self: *Result) void {
        if (!self.refs.drop()) return;
        if (self.chunk_allocation) |block| {
            a.free(block);
            return;
        }
        a.free(self.ids);
        a.free(self.bytes);
        a.free(self.compare_content);
        a.free(self.created_ids);
        a.free(self.placement_ids);
        if (self.read) |*owned| owned.arena.deinit();
        if (self.helper) |extra| extra.destroy();
        if (self.edit_list) |report| report.destroy();
        if (self.comparison) |job| job.destroy();
        a.destroy(self);
    }
    fn createChunk(length: usize) !*Result {
        const block = try a.alignedAlloc(u8, .of(Result), @sizeOf(Result) + length);
        const self: *Result = @ptrCast(block.ptr);
        self.* = .{ .view = .{ .kind = 5 }, .bytes = block[@sizeOf(Result)..], .chunk_allocation = block };
        return self;
    }
    fn setChange(self: *Result, summary: edit.Summary, state: State) void {
        @memcpy(self.ids[0..summary.touched_ids.len], summary.touched_ids);
        self.view.change = .{
            .revision = summary.revision,
            .semantics_changed = @intFromBool(summary.relationship_records_changed),
            .geometry_changed = @intFromBool(summary.geometry_affecting_changed),
            .touched_ids = if (summary.touched_ids.len != 0) self.ids.ptr else null,
            .touched_count = summary.touched_ids.len,
            .entity_count = state.entity_count,
            .slot_high_water = state.slot_high_water,
        };
    }
};

pub const Owner = struct {
    refs: RefCount = .{},
    mutex: std.Io.Mutex = .init,
    budget: Budget,
    generation: u64,
    schema: Schema = undefined,
    store: records.RecordStore = undefined,
    order: []u32 = &.{},
    overlay: edit.EditOverlay = undefined,
    last_change: ?*Result = null,
    /// The row `dirty` last found changed; only a place to look first.
    changed_row: ?u32 = null,
    /// Cached result of `dirty()` for the current revision and save baseline.
    dirty_cache: ?DirtyCache = null,
    reader: read.Reader = undefined,
    overlay_source: @import("semantic/reader.zig").OverlaySource = undefined,
    prepared_semantics: ?semantic.Context = null,
    property_index: ?property_table.Index = null,
    source_digest: ?[32]u8 = null,
    digest_mutex: std.Io.Mutex = .init,
    /// The opened store's immutable table, shared by its revision views and
    /// any overlays of the frozen base. Builds use their own lock.
    compare_census: ?compare.Census = null,
    compare_census_mutex: std.Io.Mutex = .init,
    /// Internal M4-A revision pins: limits, counters and the head snapshot.
    /// Its revocation flag is also the owner's closed flag, so the ABI, every
    /// owner operation and pin admission share one revocation point.
    pins: pins.Registry = .{},
    points: point_table.Table = .{},
    /// Compare job links, protected by the compare lifetime mutex.
    comparisons: ?*compare.Link = null,
    /// Admitted runs and detached jobs still holding snapshot references.
    comparisons_pending: usize = 0,
    comparison_close_waiters: std.atomic.Value(u32) = .init(0),
    /// Active explicit transaction token, or zero. Tokens increase per owner.
    transaction: u64 = 0,
    transaction_counter: u64 = 0,
    /// Only optional reads consult this. Typed creates always check uniqueness.
    guid_read_refusal: ?struct { revision: u64, headroom: u64 } = null,
    /// Helper caches, owner-budgeted: immutable base property names, the
    /// visibility cohorts (synchronized by the overlay) and inspection templates.
    property_names: ?@import("edit/properties.zig").PropertyNames = null,
    visibility: ?@import("edit/properties.zig").VisibilityCache = null,
    templates: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    /// M5 PR 5 element-data resolver state: cached element JSON, the
    /// context resolver's units flag and the edit-context cache.
    element_data: @import("native_edit_element_data.zig").State = .{},
    /// Set under the lock while apply_commands stages its ordered command
    /// list in one overlay transaction. Helpers then stage into that
    /// transaction instead of beginning and publishing their own.
    staging: bool = false,
    /// While staging: the relationships consecutive property commands share.
    memberships: ?*@import("edit/properties.zig").Memberships = null,
    /// E2 lifecycle (`SLOPIFC_EDIT_LIFECYCLE_FROZEN`): set once under the
    /// lock by freeze_base or apply_edit_list. Every mutator then refuses.
    frozen: bool = false,
    /// An overlay borrows the frozen base's record store and ID order and
    /// holds a strong reference to it. Null for an owner that loaded its own.
    store_owner: ?*Owner = null,
    /// E8: the frozen base's immutable reference-index segment, built once on
    /// first use and borrowed by every overlay's index (and this owner's own
    /// once frozen). Unbudgeted; it lives until this owner's final release.
    reference_shared: edit.reference.Shared = .init(a),
    /// Attach (M5 PR 5): called once after the store stops borrowing the
    /// eager reader's source, at final release.
    attach_release: ?*const fn (?*anyopaque) callconv(.c) void = null,
    attach_context: ?*anyopaque = null,

    pub fn create(cap: u64) !*Owner {
        var entropy: [8]u8 = undefined;
        try randomSecure(&entropy);
        const self = try a.create(Owner);
        self.* = .{ .budget = .{ .cap = cap }, .generation = std.mem.readInt(u64, &entropy, .little) };
        return self;
    }
    pub fn load(self: *Owner, source: []u8, token: ?*Cancellation) !void {
        return self.loadSourceWithDetail(source, false, token, null);
    }
    pub fn loadWithDetail(self: *Owner, source: []u8, token: ?*Cancellation, detail: ?*records.OpenErrorDetail) !void {
        return self.loadSourceWithDetail(source, false, token, detail);
    }
    /// A borrowed source (attach) is never freed by this owner; `release`
    /// reports its end through `attach_release` instead.
    pub fn loadSource(self: *Owner, source: []u8, borrowed: bool, token: ?*Cancellation) !void {
        return self.loadSourceWithDetail(source, borrowed, token, null);
    }
    pub fn loadSourceWithDetail(self: *Owner, source: []u8, borrowed: bool, token: ?*Cancellation, detail: ?*records.OpenErrorDetail) !void {
        const allocator = self.budget.allocator();
        // Ownership passes to the store as soon as its initializer is called.
        const name = records.schemaNameFromSourceWithDetail(source, detail) catch |err| {
            if (!borrowed) allocator.free(source);
            return err;
        };
        self.schema = Schema.forName(name) orelse {
            records.formatUnsupportedSchemaDetail(detail, name);
            if (!borrowed) allocator.free(source);
            return error.UnknownSchema;
        };
        const lookup: records.TypeLookup = .{
            .context = &self.schema,
            .entityIndex = typeIndex,
            .entityName = typeName,
            .entityCount = self.schema.entityCount(),
        };
        const poller = if (token) |t| t.asPoller() else null;
        self.store = try records.RecordStore.initEditIndex(allocator, source, lookup, !borrowed, true, poller, detail);
        errdefer self.store.deinit();
        const count = std.math.cast(u32, self.store.count()) orelse return error.ResourceLimit;
        for (1..@max(1, count)) |row| {
            if (row & 4095 == 0) try Cancellation.check(token);
            if (self.store.express_ids.at(row - 1) < self.store.express_ids.at(row)) continue;
            self.order = try allocator.alloc(u32, count);
            errdefer allocator.free(self.order);
            for (self.order, 0..) |*entry, i| entry.* = @intCast(i);
            std.sort.pdq(u32, self.order, &self.store, less);
            for (self.order[1..], self.order[0 .. count - 1]) |next, prev| {
                if (self.store.express_ids.at(prev) == self.store.express_ids.at(next)) return self.store.duplicate(detail, @max(prev, next));
            }
            break;
        }
        errdefer allocator.free(self.order);
        try Cancellation.check(token);
        self.overlay = edit.EditOverlay.init(allocator, count);
        self.overlay.keep_guid_index = self.budget.cap == 0;
        self.reader = read.Reader.init(self.base(), if (self.order.len == 0) null else self.order);
    }
    /// A new overlay over `frozen_base`'s source and record columns, with
    /// its own overlay arena, allocator and indices, at revision zero. The
    /// caller holds a strong reference to `frozen_base`; this takes another.
    pub fn loadOverlay(self: *Owner, frozen_base: *Owner) !void {
        std.debug.assert(frozen_base.frozen and frozen_base.store_owner == null);
        self.schema = frozen_base.schema;
        // The frozen store and its type resolver are immutable. The strong
        // owner reference also keeps the resolver's schema context alive.
        self.store = frozen_base.store;
        self.order = frozen_base.order;
        const count: u32 = @intCast(self.store.count());
        self.overlay = edit.EditOverlay.init(self.budget.allocator(), count);
        self.overlay.keep_guid_index = self.budget.cap == 0;
        self.overlay.shared_reference = &frozen_base.reference_shared;
        self.overlay.shared_reference_headroom = .{ .ctx = &self.budget, .get = budgetHeadroom };
        self.reader = read.Reader.init(self.base(), if (self.order.len == 0) null else self.order);
        frozen_base.retain();
        self.store_owner = frozen_base;
    }
    fn budgetHeadroom(ctx: *const anyopaque) u64 {
        const b: *const Budget = @ptrCast(@alignCast(ctx));
        return b.headroom();
    }
    fn typeIndex(ctx: *const anyopaque, name: []const u8) ?u16 {
        const schema: *const Schema = @ptrCast(@alignCast(ctx));
        return schema.entityIndex(name);
    }
    fn typeName(ctx: *const anyopaque, id: u16) []const u8 {
        const schema: *const Schema = @ptrCast(@alignCast(ctx));
        return schema.entityName(id);
    }
    fn less(store: *const records.RecordStore, left: u32, right: u32) bool {
        return store.express_ids.at(left) < store.express_ids.at(right);
    }
    fn find(ctx: *const anyopaque, id: u64) ?u32 {
        const self: *const Owner = @ptrCast(@alignCast(ctx));
        const row = self.reader.baseIndexOfExpressId(id);
        return if (row == read.unresolved_entity_index) null else row;
    }
    pub fn base(self: *const Owner) edit.Base {
        return .{ .store = &self.store, .schema = self.schema, .lookup = .{ .context = self, .rowForId = find } };
    }
    pub fn retain(self: *Owner) void {
        self.refs.retain();
    }
    pub fn release(self: *Owner) void {
        if (!self.refs.drop()) return;
        if (self.last_change) |result| result.release();
        self.invalidateReads();
        self.releaseHelpers();
        // Every outstanding pin holds a strong reference; only the cache remains.
        self.pins.invalidate();
        self.points.deinit(self.budget.allocator());
        std.debug.assert(self.pins.stats.live_snapshots == 0);
        self.overlay.deinit();
        if (self.store_owner) |frozen_base| {
            std.debug.assert(self.budget.live == 0);
            a.destroy(self);
            frozen_base.release();
            return;
        }
        if (self.compare_census) |*census| {
            self.budget.discharge(census.bytes());
            census.deinit(a);
        }
        self.reference_shared.deinit();
        self.budget.allocator().free(self.order);
        self.store.deinit();
        std.debug.assert(self.budget.live == 0);
        if (self.attach_release) |callback| callback(self.attach_context);
        a.destroy(self);
    }
    fn releaseHelpers(self: *Owner) void {
        const allocator = self.budget.allocator();
        if (self.property_names) |*names| names.deinit();
        if (self.visibility) |*cache| cache.deinit();
        var templates = self.templates.valueIterator();
        while (templates.next()) |bytes| allocator.free(bytes.*);
        self.templates.deinit(allocator);
        self.element_data.deinit(allocator);
    }
    pub fn lock(self: *Owner) void {
        self.mutex.lockUncancelable(io);
    }
    pub fn unlock(self: *Owner) void {
        self.mutex.unlock(io);
    }
    pub fn isClosed(self: *const Owner) bool {
        return self.pins.closed();
    }
    pub fn checkOpen(self: *const Owner) error{ClosedModel}!void {
        if (self.isClosed()) return error.ClosedModel;
    }
    /// Close. The revocation store comes first and takes no lock: from then
    /// on `isClosed` reports true and new operations, borrows, retains and
    /// acquisitions refuse, even while close waits for the owner lock. Close
    /// then drops the head snapshot, revokes comparisons and drains other borrows
    /// on both endpoints. Call without the lock and outside any borrow.
    pub fn close(self: *Owner) void {
        self.pins.revokeAdmission();
        self.points.registry.revokeAdmission();
        self.lock();
        self.pins.invalidate();
        self.points.deinit(self.budget.allocator());
        self.unlock();
        compare.revoke(self);
        self.pins.drain();
        self.points.registry.drain();
    }
    /// Every mutator: open, and not frozen.
    pub fn checkMutable(self: *const Owner) error{ ClosedModel, Frozen }!void {
        try self.checkOpen();
        if (self.frozen) return error.Frozen;
    }
    pub fn checkRevision(self: *const Owner, expected: ?u64) error{RevisionChanged}!void {
        if (expected) |revision| if (revision != self.overlay.revision) return error.RevisionChanged;
    }
    pub fn checkSaveRevision(self: *const Owner, revision: u64, storage: u64) error{RevisionChanged}!void {
        try self.checkRevision(revision);
        if (storage != self.overlay.storage_generation) return error.RevisionChanged;
    }
    pub fn savePoint(self: *Owner) !void {
        self.commitSavePoint(try self.prepareSavePoint());
    }
    pub const SavePoint = struct { generation: u64, states: edit.EditOverlay.SavedStates };
    /// Everything about a save point that can fail. The caller keeps the lock
    /// until it commits or drops the result.
    pub fn prepareSavePoint(self: *Owner) !SavePoint {
        // A frozen model's saved revision never moves.
        if (self.frozen) return error.Frozen;
        const generation = try self.points.nextSaveGeneration();
        return .{ .generation = generation, .states = try self.overlay.prepareSavePoint() };
    }
    pub fn dropSavePoint(self: *Owner, point: *SavePoint) void {
        point.states.deinit(self.budget.allocator());
    }
    pub fn commitSavePoint(self: *Owner, point: SavePoint) void {
        self.dirty_cache = null;
        self.overlay.commitSavePoint(point.states);
        if (self.points.startAcknowledgement(self.stampLocked(), point.generation)) self.points.captureSaved(self.pinHost());
    }

    pub fn cursor(self: *const Owner) Cursor {
        return .{
            .owner_generation = self.generation,
            .revision = self.overlay.revision,
            .storage_generation = self.overlay.storage_generation,
        };
    }

    /// Borrowed under the owner lock. Base-equivalent content uses compact
    /// base loops, while cursors always use the full committed slot stamp.
    pub fn committedReader(self: *Owner) *const read.Reader {
        self.reader.overlay = if (self.overlay.live_changes == 0) null else &self.overlay;
        return &self.reader;
    }

    /// Hold the owner lock. Do not consume a capped transaction's remaining
    /// write budget to accelerate a read. A failed optional build is a scan.
    pub fn findRootGuid(self: *Owner, guid: []const u8) ?u32 {
        if (guid.len != 22) return null;
        const o = &self.overlay;
        if (o.guid_index.revision == o.revision) return o.guid_index.findIndexed(o, guid[0..22].*);
        if (self.budget.cap != 0) {
            if (o.pending != null) return self.committedReader().findRootGuid(guid);
            if (self.guid_read_refusal) |prior| {
                if (prior.revision == o.revision and self.budget.headroom() <= prior.headroom)
                    return self.committedReader().findRootGuid(guid);
            }
        }
        // Isolate this build's refusal from any earlier budget failure.
        const refused = self.budget.refused_capacity;
        self.budget.refused_capacity = false;
        defer self.budget.refused_capacity = refused;
        self.guid_read_refusal = null;
        o.guid_index.ensure(o, self.base()) catch {
            // ensure has already freed the partial map. A heap failure alone
            // says nothing about whether a retry can fit under this cap.
            if (self.budget.refused_capacity)
                self.guid_read_refusal = .{ .revision = o.revision, .headroom = self.budget.headroom() };
            return self.committedReader().findRootGuid(guid);
        };
        return o.guid_index.findIndexed(o, guid[0..22].*);
    }

    // Hold the owner lock through query and extraction. Mutation can free the
    // cached index and the context borrows this owner's mutable reader.
    pub fn semanticContext(self: *Owner) *semantic.Context {
        if (self.prepared_semantics == null) {
            const reader = self.committedReader();
            const source = if (reader.overlay != null) source: {
                self.overlay_source = reader.overlaySource();
                break :source @as(@import("semantic/reader.zig").Source, .{ .overlay = &self.overlay_source });
            } else reader.recordSource();
            self.prepared_semantics = .{ .allocator = self.budget.allocator(), .source = source, .schema = self.schema };
        }
        return &self.prepared_semantics.?;
    }

    /// Reusable product -> property-set assignment index for the committed
    /// revision, charged to the owner's memory budget and invalidated on any
    /// revision or storage change. Returns null while an explicit/staged
    /// transaction is open under a memory cap or on budget OOM so callers fall
    /// back to an uncached query without starving staged writes or breaching
    /// the cap. Hold lock.
    pub fn propertyIndex(self: *Owner, source: @import("semantic/reader.zig").Source, poll: table_values.Poll) property_table.Error!?*const property_table.Index {
        if (self.budget.cap != 0 and self.overlay.pending != null) return null;
        if (self.property_index == null) {
            const prev_refused = self.budget.refused_capacity;
            self.property_index = property_table.Index.build(self.budget.allocator(), self.schema, source, .{}, poll) catch |err| switch (err) {
                error.OutOfMemory => {
                    self.budget.refused_capacity = prev_refused;
                    return null;
                },
                else => return err,
            };
        }
        return &self.property_index.?;
    }

    /// Drop the cached property-table index, returning its bytes to the budget.
    pub fn invalidatePropertyIndex(self: *Owner) void {
        if (self.property_index) |*idx| idx.deinit();
        self.property_index = null;
    }

    /// True if any optional, rebuildable owner-budgeted cache currently holds
    /// memory that can be evicted so an OutOfMemory mutation can retry.
    pub fn hasReclaimableCaches(self: *const Owner) bool {
        return self.property_index != null or
            (self.overlay.guid_index.revision != null and self.overlay.pending == null) or
            self.prepared_semantics != null or
            self.overlay.reference_index != null or
            self.overlay.arena.hasFreeIndexRuns();
    }

    /// Evict all optional, rebuildable owner-budgeted caches before retrying
    /// an OutOfMemory mutation on the unindexed scan path.
    pub fn reclaimCachesForRetry(self: *Owner) bool {
        if (!self.hasReclaimableCaches()) return false;
        self.invalidatePropertyIndex();
        if (self.overlay.pending == null) self.overlay.guid_index.clear(self.overlay.allocator);
        if (self.prepared_semantics) |*prepared| prepared.deinit();
        self.prepared_semantics = null;
        if (self.overlay.reference_index != null) {
            self.overlay.reclaimReferenceIndexForRetry();
        } else {
            self.overlay.arena.reclaimFreeIndexRuns();
        }
        return true;
    }

    pub const RetryMark = struct {
        ids: edit.EditOverlay.IdCursor,
        refused_capacity: bool,
    };

    pub fn retryMark(self: *const Owner) RetryMark {
        return .{
            .ids = self.overlay.idCursor(),
            .refused_capacity = self.budget.refused_capacity,
        };
    }

    /// After a speculative mutation rolled back on OutOfMemory, evict all
    /// optional caches and restore the ID cursor and refusal flag so a single
    /// fallback retry succeeds without burning Express IDs.
    pub fn recoverFromOom(self: *Owner, mark: RetryMark) bool {
        if (self.staging or self.overlay.pending != null) return false;
        if (!self.reclaimCachesForRetry()) return false;
        self.overlay.restoreIdCursor(mark.ids);
        self.budget.refused_capacity = mark.refused_capacity;
        return true;
    }

    fn invalidateReads(self: *Owner) void {
        self.dirty_cache = null;
        if (self.prepared_semantics) |*prepared| prepared.deinit();
        self.prepared_semantics = null;
        self.invalidatePropertyIndex();
    }

    /// The current stamp, read under the owner lock so it never pairs a
    /// revision and storage generation from different publications. It can
    /// be stale by the time the caller uses it; `acquirePin` then reports
    /// EndpointExpired.
    pub fn stamp(self: *Owner) pins.Stamp {
        self.lock();
        defer self.unlock();
        return self.stampLocked();
    }
    /// Caller holds the owner lock.
    pub fn stampLocked(self: *const Owner) pins.Stamp {
        return .{ .owner = self.generation, .revision = self.overlay.revision, .storage = self.overlay.storage_generation };
    }
    /// Caller holds the owner lock. Drop a stale head first (`pins.dropStale`)
    /// so `headroom` counts its metadata as free.
    pub fn pinHost(self: *Owner) pins.Host {
        var pin_base = self.base();
        // Sibling overlays have distinct owner stores with the same columns.
        // Pins use the frozen base's canonical store identity for Compare.
        if (self.store_owner) |base_owner| pin_base.store = &base_owner.store;
        return .{
            .registry = &self.pins,
            .overlay = &self.overlay,
            .base = pin_base,
            .id_order = if (self.order.len == 0) null else self.order,
            .allocator = self.budget.allocator(),
            .headroom = self.budget.headroom(),
            .identity = self.generation,
        };
    }
    /// Caller holds the owner lock. Pin the committed state; a non-null
    /// `expected` must equal the current stamp (otherwise EndpointExpired).
    pub fn acquirePinLocked(self: *Owner, expected: ?pins.Stamp) !Pin {
        try self.checkOpen();
        self.pins.dropStale(self.stampLocked());
        const snapshot = try pins.acquire(self.pinHost(), expected);
        self.retain();
        return .{ .owner = self, .snapshot = snapshot };
    }
    pub fn acquirePin(self: *Owner, expected: ?pins.Stamp) !Pin {
        self.lock();
        defer self.unlock();
        return self.acquirePinLocked(expected);
    }
    /// Caller holds the owner lock. Pin the opened revision, the base as
    /// opened before any commit (M6 A1b validation baselines).
    pub fn acquireOpenedPinLocked(self: *Owner) !Pin {
        try self.checkOpen();
        self.pins.dropStale(self.stampLocked());
        const snapshot = try pins.acquireOpened(self.pinHost());
        self.retain();
        return .{ .owner = self, .snapshot = snapshot };
    }
    pub fn acquireOpenedPin(self: *Owner) !Pin {
        self.lock();
        defer self.unlock();
        return self.acquireOpenedPinLocked();
    }
    fn acquirePointLocked(self: *Owner, selector: point_table.Selector) !Pin {
        try self.checkOpen();
        self.pins.dropStale(self.stampLocked());
        const snapshot = try self.points.acquire(self.pinHost(), selector);
        self.retain();
        return .{ .owner = self, .snapshot = snapshot };
    }
    /// Stamp check and installation as one step under the owner lock. `apply`
    /// runs only for a current input and must not allocate from the owner.
    /// It runs with the owner lock held, so it must not take that lock
    /// again: no `stamp`, `acquirePin`, `Pin.release` or locking ABI call,
    /// which would deadlock. Use `stampLocked` for the current stamp.
    pub fn installIfCurrent(self: *Owner, input: pins.Stamp, context: anytype, comptime apply: fn (@TypeOf(context)) void) !void {
        self.lock();
        defer self.unlock();
        try self.checkOpen();
        try pins.checkCurrent(self.stampLocked(), input);
        apply(context);
    }

    pub fn sourceDigest(self: *Owner) []const u8 {
        const base_owner = self.store_owner orelse self;
        base_owner.digest_mutex.lockUncancelable(io);
        defer base_owner.digest_mutex.unlock(io);
        if (base_owner.source_digest == null) {
            var digest: [32]u8 = undefined;
            read.openingDigest(base_owner.store.owned, &digest);
            base_owner.source_digest = digest;
        }
        return &base_owner.source_digest.?;
    }

    pub fn compareSourceDigest(self: *Owner, control: @import("edit/compare/control.zig").Control) ![32]u8 {
        const base_owner = self.store_owner orelse self;
        try control.check(.digest, 0);
        // Another caller can hold this mutex across a full source hash.
        // Yield between attempts so this Compare still observes owner close.
        while (!base_owner.digest_mutex.tryLock()) {
            try control.check(.digest, 0);
            std.Thread.yield() catch {};
        }
        defer base_owner.digest_mutex.unlock(io);
        if (base_owner.source_digest == null)
            base_owner.source_digest = try control.digest(.digest, base_owner.store.owned);
        return base_owner.source_digest.?;
    }
    pub fn state(self: *Owner) State {
        const overlay = &self.overlay;
        return .{
            .lifecycle = if (self.isClosed()) 2 else if (self.frozen) 3 else 1,
            .dirty = @intFromBool(self.dirty()),
            .revision = overlay.revision,
            .saved_revision = overlay.saved_revision,
            .storage_generation = overlay.storage_generation,
            .entity_count = overlay.live_count,
            .slot_high_water = overlay.slotHighWater(),
            .undo_count = overlay.cursor,
            .redo_count = overlay.timeline.items.len - overlay.cursor,
            .requested_bytes = self.budget.live,
            .peak_requested_bytes = self.budget.peak,
            .owner_generation = self.generation,
        };
    }
    const DirtyCache = struct {
        revision: u64,
        storage_generation: u64,
        saved_revision: u64,
        head: ?usize,
        save_head: ?usize,
        unsaved_baseline: bool,
        value: bool,
    };

    /// Content dirtiness against the acknowledged baseline: the header,
    /// touched base rows, ordinary appends (whose slots follow any bulk
    /// batches), constructed batches whose liveness differs from the saved
    /// baseline, and edits of constructed rows on either side.
    pub fn dirty(self: *Owner) bool {
        const o = &self.overlay;
        if (!o.dirty()) return false;
        const head = o.head();
        if (self.dirty_cache) |cached| {
            if (cached.revision == o.revision and cached.storage_generation == o.storage_generation and
                cached.saved_revision == o.saved_revision and cached.head == head and
                cached.save_head == o.save_head and cached.unsaved_baseline == o.unsaved_baseline)
            {
                return cached.value;
            }
        }
        const value = self.computeDirty();
        self.dirty_cache = .{
            .revision = o.revision,
            .storage_generation = o.storage_generation,
            .saved_revision = o.saved_revision,
            .head = head,
            .save_head = o.save_head,
            .unsaved_baseline = o.unsaved_baseline,
            .value = value,
        };
        return value;
    }
    fn computeDirty(self: *Owner) bool {
        const o = &self.overlay;
        const base_model = self.base();
        if (o.headerChanged(base_model, o.saved_header)) return true;
        // After a save most touched rows match it, so try the row that last
        // differed first. The hint is always re-checked, never trusted.
        if (self.changed_row) |row| if (self.rowChanged(row)) return true;
        var changed = o.touched_map.keyIterator();
        while (changed.next()) |row| if (self.rowChanged(row.*)) {
            return self.differsAt(row.*);
        };
        // Newest first: the oldest rows are the ones a save already covers.
        var i = o.appended.items.len;
        while (i != 0) {
            i -= 1;
            const row = o.ordinaryRow(@intCast(i));
            if (self.rowChanged(row)) return self.differsAt(row);
        }
        i = o.bulk_batches.items.len;
        while (i != 0) {
            i -= 1;
            const batch = o.bulk_batches.items[i];
            if (batch.live == batch.saved) continue;
            // One side is inactive. Almost always the first row differs.
            for (0..batch.ids.count) |offset| {
                const row = batch.first_row + @as(u32, @intCast(offset));
                if (self.rowChanged(row)) return self.differsAt(row);
            }
        }
        var overrides = o.bulk_overrides.keyIterator();
        while (overrides.next()) |row| if (self.rowChanged(row.*)) return self.differsAt(row.*);
        var saved = o.saved_states.keyIterator();
        while (saved.next()) |row| if (row.* >= o.base_rows and o.bulkAt(row.*) != null and self.rowChanged(row.*)) return self.differsAt(row.*);
        return false;
    }
    fn differsAt(self: *Owner, row: u32) bool {
        self.changed_row = row;
        return true;
    }
    fn rowChanged(self: *Owner, row: u32) bool {
        const o = &self.overlay;
        const base_model = self.base();
        return !sameBody(o, base_model, o.savedState(base_model, row), o.state(base_model, row));
    }
    fn sameBody(o: *const edit.EditOverlay, base_model: edit.Base, left: edit.State, right: edit.State) bool {
        if (left != .record or right != .record) return left != .record and right != .record;
        if (std.meta.eql(left.record.handle, right.record.handle)) return true;
        const statement = @import("edit/diff.zig").statement;
        const lhs = statement(o.bytes(base_model, left.record)) catch return false;
        const rhs = statement(o.bytes(base_model, right.record)) catch return false;
        return std.mem.eql(u8, lhs, rhs);
    }
    pub fn mutation(self: *Owner, result: *Result, summary: edit.Summary, old: Cursor) void {
        if (self.overlay.storage_generation != old.storage_generation)
            self.points.clearHistory(self.budget.allocator());
        // Clear also reclaims storage without incrementing the content revision.
        if (self.overlay.revision != old.revision or self.overlay.storage_generation != old.storage_generation) {
            self.invalidateReads();
            self.pins.invalidate();
        }
        const current = self.state();
        result.view.state = current;
        result.setChange(summary, current);
        if (summary.revision != old.revision) {
            if (self.last_change) |previous| previous.release();
            result.refs.retain();
            self.last_change = result;
        }
    }
    pub fn changeSummary(self: *Owner) !*Result {
        const current = self.state();
        // Before the first change, report the opened model's record counts (as TS does).
        const old = if (self.last_change) |last| last.view.change else Change{ .revision = current.revision, .entity_count = current.entity_count, .slot_high_water = current.slot_high_water };
        const result = try Result.create(3, @intCast(old.touched_count));
        result.view.state = current;
        result.view.change = old;
        if (old.touched_ids) |ptr| {
            @memcpy(result.ids, ptr[0..result.ids.len]);
            result.view.change.touched_ids = result.ids.ptr;
        }
        return result;
    }
};

/// A retained internal revision pin. Each handle holds one snapshot reference
/// and one strong owner reference, so reclamation waits for the last one.
pub const Pin = struct {
    owner: *Owner,
    snapshot: *pins.Snapshot,

    pub fn stamp(self: Pin) pins.Stamp {
        return self.snapshot.stamp;
    }
    /// Reacquire the exact pinned revision from this handle.
    pub fn retain(self: Pin) error{ClosedModel}!Pin {
        if (self.owner.pins.closed()) return error.ClosedModel;
        self.snapshot.retain();
        self.owner.retain();
        return self;
    }
    pub fn release(self: Pin) void {
        self.releaseSnapshot();
        self.owner.release();
    }
    /// The caller keeps the strong owner reference until its cleanup is done.
    pub fn releaseSnapshot(self: Pin) void {
        if (self.snapshot.unref()) {
            self.owner.lock();
            self.snapshot.destroyLocked();
            self.owner.unlock();
        }
    }
    /// Begin a lock-free read of the pinned revision. Keep this handle alive
    /// (unreleased) until `Borrow.end`. Slices, rows, values and iterators
    /// derived from the borrow share its lifetime. The borrow count only
    /// lets close wait for in-flight reads; this handle holds the snapshot
    /// and owner references that keep the read memory alive.
    pub fn borrow(self: Pin) error{ClosedModel}!pins.Borrow {
        return pins.Borrow.begin(self.snapshot);
    }
};

pub const PinRequest = union(enum) {
    current: struct { owner: *Owner, expected: ?pins.Stamp = null },
    retained: Pin,
    /// The opened revision (M6 A1b).
    opened: *Owner,
    saved: struct { owner: *Owner, expected: ?pins.Stamp },
    revision: struct { owner: *Owner, stamp: pins.Stamp },
    named: struct { owner: *Owner, name: []const u8, expected: ?pins.Stamp },

    pub fn acquire(self: PinRequest) !Pin {
        const model = self.owner();
        model.lock();
        defer model.unlock();
        return self.resolveLocked();
    }

    pub fn owner(self: PinRequest) *Owner {
        return switch (self) {
            .current => |request| request.owner,
            .retained => |handle| handle.owner,
            .opened => |request| request,
            .saved => |request| request.owner,
            .revision => |request| request.owner,
            .named => |request| request.owner,
        };
    }
    /// Caller holds the request owner's lock.
    fn resolveLocked(self: PinRequest) !Pin {
        return switch (self) {
            .current => |request| request.owner.acquirePinLocked(request.expected),
            .retained => |handle| handle.retain(),
            .opened => |request| request.acquireOpenedPinLocked(),
            .saved => |request| request.owner.acquirePointLocked(.{ .saved = request.expected }),
            .revision => |request| request.owner.acquirePointLocked(.{ .revision = request.stamp }),
            .named => |request| request.owner.acquirePointLocked(.{ .named = .{ .name = request.name, .expected = request.expected } }),
        };
    }
};

/// One resolved pair request, and whether resolving it built the head.
const Resolved = struct {
    pin: Pin,
    built: bool,

    /// Caller holds the request owner's lock.
    fn resolve(request: PinRequest) !Resolved {
        const registry = &request.owner().pins;
        const built = registry.stats.built;
        const pin = try request.resolveLocked();
        return .{ .pin = pin, .built = registry.stats.built != built };
    }

    /// Owner lock held. Undo this resolution after the other request was
    /// refused. A head snapshot this resolution built is dropped as well
    /// when nothing else holds it, so a refused pair leaves no cached
    /// snapshot or charge behind. The caller's request keeps the owner alive
    /// past the dropped owner reference.
    fn unwindLocked(self: Resolved) void {
        const owner = self.pin.owner;
        const cached = self.built and owner.pins.head == self.pin.snapshot;
        if (self.pin.snapshot.unref()) self.pin.snapshot.destroyLocked();
        if (cached) owner.pins.invalidateUnshared();
        const last = owner.refs.drop();
        std.debug.assert(!last);
    }
};

/// Same-owner pairs resolve under one lock, so no publication can fall
/// between them. Cross-owner pairs never hold both locks. When the second
/// request is refused, the first is unwound before the error returns.
pub fn acquirePair(first: PinRequest, second: PinRequest) ![2]Pin {
    const owner = first.owner();
    if (owner == second.owner()) {
        owner.lock();
        defer owner.unlock();
        const resolved = try Resolved.resolve(first);
        const second_pin = second.resolveLocked() catch |err| {
            resolved.unwindLocked();
            return err;
        };
        return .{ resolved.pin, second_pin };
    }
    const resolved = resolved: {
        owner.lock();
        defer owner.unlock();
        break :resolved try Resolved.resolve(first);
    };
    const second_pin = second_pin: {
        const other = second.owner();
        other.lock();
        defer other.unlock();
        break :second_pin second.resolveLocked();
    } catch |err| {
        owner.lock();
        defer owner.unlock();
        resolved.unwindLocked();
        return err;
    };
    return .{ resolved.pin, second_pin };
}

pub const Save = struct {
    refs: RefCount = .{},
    revoked: std.atomic.Value(bool) = .init(false),
    owner: *Owner,
    token: ?*Cancellation,
    revision: u64,
    storage: u64,
    length: u64,
    chunk_size: usize,
    pull: ?writer.Pull,
    status: enum { ready, pending, delivered, acknowledged, failed } = .ready,
    ordinal: u64 = 0,
    final: bool = false,

    /// Caller holds the owner lock.
    pub fn begin(owner: *Owner, expected: ?u64, token: ?*Cancellation, chunk_size: usize) !*Save {
        try owner.checkOpen();
        try owner.checkRevision(expected);
        try Cancellation.check(token);
        if (chunk_size == 0 or chunk_size > max_chunk) return error.InvalidChunkSize;
        const self = try a.create(Save);
        errdefer a.destroy(self);
        const pull = try writer.Pull.initDelivery(owner.budget.allocator(), owner.base(), &owner.overlay);
        owner.retain();
        Cancellation.retain(token);
        self.* = .{
            .owner = owner,
            .token = token,
            .revision = owner.overlay.revision,
            .storage = owner.overlay.storage_generation,
            .length = pull.layout.length,
            .chunk_size = chunk_size,
            .pull = pull,
        };
        return self;
    }
    pub fn retain(self: *Save) void {
        self.refs.retain();
    }
    pub fn release(self: *Save) void {
        if (!self.refs.drop()) return;
        const owner = self.owner;
        owner.lock();
        self.dropPull();
        owner.unlock();
        Cancellation.release(self.token);
        owner.release();
        a.destroy(self);
    }
    fn dropPull(self: *Save) void {
        if (self.pull) |*pull| pull.deinit();
        self.pull = null;
    }
    pub fn checkRevocation(self: *const Save) !void {
        try self.owner.checkOpen();
        if (self.revoked.load(.acquire)) return error.SaveReleased;
        try Cancellation.check(self.token);
    }
    fn checkCurrent(self: *const Save) !void {
        try self.owner.checkSaveRevision(self.revision, self.storage);
    }
    pub fn check(self: *const Save) !void {
        try self.checkRevocation();
        try self.checkCurrent();
    }
    pub fn next(self: *Save) !?*Result {
        self.owner.lock();
        defer self.owner.unlock();
        if (self.status == .acknowledged) {
            try self.owner.checkOpen();
            if (self.revoked.load(.acquire)) return error.SaveReleased;
            return null;
        }
        try self.check();
        switch (self.status) {
            .pending => return error.ChunkPending,
            .delivered => return null,
            .failed => return error.SaveFailed,
            else => {},
        }
        errdefer {
            self.status = .failed;
            self.dropPull();
        }
        const pull = &self.pull.?;
        const result = try Result.createChunk(@intCast(@min(self.chunk_size, self.length - pull.delivered)));
        errdefer result.release();
        const bytes = (try pull.nextDelivery(result.bytes)) orelse return error.SaveFailed;
        if (bytes.len != result.bytes.len) return error.SaveFailed;
        self.ordinal += 1;
        self.final = pull.delivered == self.length;
        self.status = .pending;
        result.view.bytes = Bytes.from(result.bytes);
        result.view.ordinal = self.ordinal;
        result.view.final = @intFromBool(self.final);
        return result;
    }
    pub fn accept(self: *Save, ordinal: u64) !void {
        self.owner.lock();
        defer self.owner.unlock();
        try self.check();
        if (self.status == .failed) return error.SaveFailed;
        if (self.status != .pending or ordinal != self.ordinal) return error.ChunkMismatch;
        self.pull.?.acceptDelivery() catch |err| {
            self.status = .failed;
            self.dropPull();
            return err;
        };
        self.status = if (self.final) .delivered else .ready;
        if (self.final) self.dropPull();
    }
    /// Caller holds the owner lock. A retryable failure leaves delivery intact.
    pub fn mark(self: *Save, expected: ?u64) !void {
        try self.owner.checkOpen();
        if (self.revoked.load(.acquire)) return error.SaveReleased;
        try self.checkCurrent();
        try self.owner.checkRevision(expected);
        if (self.status == .acknowledged) return;
        try Cancellation.check(self.token);
        if (self.status == .failed) return error.SaveFailed;
        if (self.status != .delivered) return error.DeliveryIncomplete;
        try self.owner.savePoint();
        self.status = .acknowledged;
        self.dropPull();
    }
};

pub fn copySource(owner: *Owner, source: []const u8, token: ?*Cancellation) ![]u8 {
    if (source.len > std.math.maxInt(u32)) return error.ResourceLimit;
    const allocator = owner.budget.allocator();
    const bytes = try allocator.alloc(u8, source.len);
    errdefer allocator.free(bytes);
    var offset: usize = 0;
    while (offset < bytes.len) {
        try Cancellation.check(token);
        const end = offset + @min(max_chunk, bytes.len - offset);
        @memcpy(bytes[offset..end], source[offset..end]);
        offset = end;
    }
    return bytes;
}

// Zig 0.17.1's Threaded.wToPrefixedFileW alone needs over 1 MiB of
// stack in Debug. Do the cwd conversion in heap storage, then use the
// same NT open as Dir.openFile for sharing, symlinks and error mapping.
fn openWindowsSource(path: []const u8) !std.Io.File {
    const w = std.os.windows;
    const open = std.Io.Threaded.dirOpenFileWtf16;
    const wide_len = std.unicode.calcUtf16LeLen(path) catch return error.BadPathName;
    if (wide_len > w.PATH_MAX_WIDE) return error.NameTooLong;
    const wide = try a.allocSentinel(u16, wide_len, 0);
    defer a.free(wide);
    _ = std.unicode.utf8ToUtf16Le(wide, path) catch return error.BadPathName;
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("\\??\\");
    if (w.hasCommonNtPrefix(u16, wide) or std.mem.startsWith(u8, path, "\\\\?\\")) {
        @memcpy(wide[0..prefix.len], prefix);
        return open(null, wide, .{});
    }

    const kind = std.Io.Dir.path.getWin32PathType(u16, wide);
    if (kind == .root_local_device) return open(null, prefix, .{});
    const buffer = try a.alloc(u16, w.PATH_MAX_WIDE + 1);
    defer a.free(buffer);
    if (kind == .relative) {
        // Leading parents that escape the relative path need the full cwd.
        @memcpy(buffer[0..wide.len], wide);
        if (w.normalizePath(u16, buffer[0..wide.len])) |len| {
            return open(std.Io.Dir.cwd().handle, buffer[0..len], .{});
        } else |err| switch (err) {
            error.TooManyParentDirs => {},
        }
    }
    // Replace a device prefix in place, or leave room to turn \\server
    // into \??\UNC\server and ordinary drive paths into \??\C:\...
    const nt: []const u16 = if (kind == .unc_absolute) std.unicode.utf8ToUtf16LeStringLiteral("\\??\\UNC\\") else prefix;
    const offset: usize = switch (kind) {
        .local_device => 0,
        .unc_absolute => nt.len - 2,
        else => prefix.len,
    };
    const capacity: u32 = @intCast((buffer.len - offset) * 2);
    const bytes = w.ntdll.RtlGetFullPathName_U(wide.ptr, capacity, buffer[offset..].ptr, null);
    if (bytes == 0) return error.BadPathName;
    if (bytes >= capacity) return error.NameTooLong;
    const len = offset + bytes / 2;
    if (len < nt.len) return error.BadPathName;
    @memcpy(buffer[0..nt.len], nt);
    return open(null, buffer[0..len], .{});
}

pub fn readSource(owner: *Owner, path: []const u8, token: ?*Cancellation) ![]u8 {
    // calcUtf16LeLen assumes multibyte sequences are complete.
    if (!std.unicode.utf8ValidateSlice(path)) return error.BadPathName;
    const file = if (builtin.os.tag == .windows)
        try openWindowsSource(path)
    else
        try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind == .directory) return error.IsDir;
    if (stat.kind != .file) return error.InvalidArgument;
    if (stat.size > std.math.maxInt(u32)) return error.ResourceLimit;
    const allocator = owner.budget.allocator();
    const bytes = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(bytes);
    var offset: usize = 0;
    while (offset < bytes.len) {
        try Cancellation.check(token);
        const end = offset + @min(max_chunk, bytes.len - offset);
        offset += file.readStreaming(io, &.{bytes[offset..end]}) catch |err| {
            if (err == error.EndOfStream) return error.SourceChanged;
            return err;
        };
    }
    const after = try file.stat(io);
    if (after.size != stat.size or after.ctime.nanoseconds != stat.ctime.nanoseconds or
        after.mtime.nanoseconds != stat.mtime.nanoseconds) return error.SourceChanged;
    return bytes;
}
