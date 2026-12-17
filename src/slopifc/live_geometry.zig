//! Owned geometry of pinned live revisions (M4-B worker transport).
//!
//! - `prepare`: one whole selected or full preparation, returned as one owned
//!   batch so hosts reuse the batch descriptor and chunk readers. The batch's
//!   output allocator also backs the transient projection and render, so its
//!   cap refuses the whole operation and its high water is the requested peak.
//! - `Batches`: batch iteration over one live projection. It retains its pin
//!   and borrow until destroyed; completed batches own their data. Every byte
//!   it requests is charged to one budget, and the projection to the context
//!   cap, as `prepare` charges everything to its cap.
//!
//! Both use the revision's whole-model mapped counts for cache admission, so
//! output equals a save/reopen of the pinned revision.
const std = @import("std");
const pin = @import("edit/pin.zig");
const roles = @import("edit/role_index.zig");
const scoped = @import("edit/scoped_geometry.zig");
const batches = @import("geometry_batches.zig");
const native = @import("native_geometry.zig");
const geom = @import("geom/geom.zig");
const MapMeshCache = @import("geom/mesh_cache.zig").MapMeshCache;
const LimitedAllocator = @import("limited_allocator.zig").LimitedAllocator;
const parser_file = @import("parser/ifc_file.zig");
const IfcFile = parser_file.IfcFile;
const RecordStore = @import("parser/record_store.zig").RecordStore;
const void_graph = @import("geom/void_graph.zig");
const color = @import("materials/color.zig");
const Scratch = @import("reusable_scratch_allocator.zig").ReusableScratchAllocator;
const stream = @import("edit/geometry_stream.zig");
const refresh = @import("edit/refresh.zig");
const impl = native.implementation;
const character_decoder = @import("parser/character_decoder.zig");
const Encoding = character_decoder.Encoding;

pub const Options = struct {
    flags: u32,
    scope: scoped.Scope,
    /// Required for `.selected`.
    index: ?roles.View = null,
    topology: scoped.TopologyMode = scoped.default_topology,
    quality: ?geom.curve_quality.Options = null,
    report: ?*geom.diagnostics.Report = null,
    cancellation: ?*const std.atomic.Value(u32) = null,
    /// Cap on every byte the operation requests, result included.
    limit_bytes: usize = std.math.maxInt(usize),
    /// M6 B1 product refresh: fixed or captured scene frame, and the cache
    /// state of the displayed scene (`scoped.Options`).
    frame: ?*scoped.RenderFrame = null,
    force_cache: bool = false,
};

/// Validate flags as the owned batch API does, before any allocation.
pub fn validateFlags(flags: u32) error{InvalidOptions}!void {
    try batches.validate(flags, .{});
}

/// Prepare one pinned revision as one owned batch. `stats` is written on
/// success and failure, `stats.peak_bytes` with the requested peak of the
/// operation, refused or not. A refusal leaves nothing allocated.
pub fn prepare(backing: std.mem.Allocator, borrow: *const pin.Borrow, options: Options, stats: *scoped.Stats) !*batches.Batch {
    try validateFlags(options.flags);
    const batch = try batches.createStandalone(backing, options.limit_bytes);
    errdefer batches.discardStandalone(batch);
    // Runs before the discard above, so a refusal reports its own peak.
    defer stats.peak_bytes = batch.output.high_water_bytes;
    const prepared = scoped.prepare(native.implementation, batch.output.allocator(), borrow, .{
        .flags = options.flags,
        .scope = options.scope,
        .index = options.index,
        .topology = options.topology,
        .quality = options.quality,
        .report = options.report,
        .cancellation = options.cancellation,
        .stats = stats,
        .frame = options.frame,
        .force_cache = options.force_cache,
    }) catch |err| {
        // The caller's cap, not the instance, refused the work.
        if (err == error.OutOfMemory and batch.output.last_failure_was_limit) return error.ResourceLimit;
        return err;
    };
    batch.result = prepared.result;
    batches.sealStandalone(batch);
    return batch;
}

/// Byte budget of one live iteration: every byte it requests (projection,
/// window, preparation context, scratch and output, unreleased batches
/// included). The role index and the per-pin role delta are owner state on
/// the owner's edit allocator, outside this budget (reported as index and
/// delta bytes). Batches outlive their iterator, so once the iterator
/// detaches the budget frees itself with the last byte it still accounts for.
const Budget = struct {
    child: std.mem.Allocator,
    limit: LimitedAllocator,
    /// Sticky until cleared: a request was refused by the cap.
    refused: bool = false,
    detached: bool = false,

    fn create(child: std.mem.Allocator, limit_bytes: usize) !*Budget {
        const self = try child.create(Budget);
        self.* = .{ .child = child, .limit = LimitedAllocator.init(child, limit_bytes) };
        return self;
    }

    fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// The iterator is gone: free the budget now or with its last batch.
    fn detach(self: *Budget) void {
        self.detached = true;
        if (self.limit.active_bytes == 0) self.child.destroy(self);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        const result = self.limit.allocator().rawAlloc(len, alignment, ret);
        if (result == null and self.limit.last_failure_was_limit) self.refused = true;
        return result;
    }
    // A refused in-place growth falls back to alloc, which records the cap.
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        return self.limit.allocator().rawResize(memory, alignment, len, ret);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        return self.limit.allocator().rawRemap(memory, alignment, len, ret);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        self.limit.allocator().rawFree(memory, alignment, ret);
        if (self.detached and self.limit.active_bytes == 0) self.child.destroy(self);
    }
};

/// Batch iteration over one live projection of a pinned revision.
///
/// Memory. Every request goes through one budget capped at `limit_bytes`.
/// The projection, its window and the selection are preparation context:
/// with the iterator's own context they stay within
/// `batch.context_limit_bytes`, and `memory()` reports them as context. A
/// refusal by either cap is `ResourceLimit` (or the iterator's
/// `GeometryTooLarge`), never an instance out-of-memory.
pub const Batches = struct {
    backing: std.mem.Allocator,
    budget: *Budget,
    /// Projection, window and selection: the live share of the context cap.
    projection_limit: LimitedAllocator,
    snapshot: *pin.Snapshot,
    borrow: pin.Borrow,
    projection: scoped.Projection,
    iterator: *batches.Iterator,
    selection: ?[]u64,
    stats: scoped.Stats = .{},

    pub const Create = struct {
        flags: u32,
        /// Null iterates every product; otherwise the selected roots only.
        ids: ?[]const u64,
        /// Base index of the owner; the delta is built (and freed) here.
        index: ?*const roles.Base = null,
        /// Charged allocator for the transient role delta.
        index_allocator: std.mem.Allocator,
        topology: scoped.TopologyMode = scoped.default_topology,
        batch: batches.Options = .{},
        quality: ?geom.curve_quality.Options = null,
        cancellation: ?*const std.atomic.Value(u32) = null,
        details: []geom.diagnostics.Record = &.{},
        /// Cap on every byte the iteration holds requested at once,
        /// unreleased batches included.
        limit_bytes: usize = std.math.maxInt(usize),
    };

    /// Takes its own reference on `snapshot` and a borrow for its lifetime.
    /// The caller holds the owner lock (the WASM worker thread). `stats` is
    /// written on success and failure, `peak_bytes` with the requested peak.
    pub fn create(backing: std.mem.Allocator, snapshot: *pin.Snapshot, options: Create, stats: *scoped.Stats) !*Batches {
        try batches.validate(options.flags, options.batch);
        const budget = try Budget.create(backing, options.limit_bytes);
        errdefer budget.detach();
        // Runs before the detach above, so a refusal reports its own peak.
        defer stats.peak_bytes = budget.limit.high_water_bytes;
        const self = try backing.create(Batches);
        errdefer backing.destroy(self);
        self.* = .{
            .backing = backing,
            .budget = budget,
            .projection_limit = LimitedAllocator.init(budget.allocator(), options.batch.context_limit_bytes),
            .snapshot = snapshot,
            .borrow = try pin.Borrow.begin(snapshot),
            .projection = undefined,
            .iterator = undefined,
            .selection = null,
        };
        errdefer self.borrow.end();
        snapshot.retain();
        errdefer snapshot.releaseLocked();
        return self.build(options, stats) catch |err| return self.classify(err);
    }

    fn build(self: *Batches, options: Create, stats: *scoped.Stats) !*Batches {
        const context = self.projection_limit.allocator();
        if (options.ids) |ids| self.selection = try context.dupe(u64, ids);
        errdefer if (self.selection) |ids| context.free(ids);
        var delta: roles.Delta = .{};
        defer delta.deinit(options.index_allocator);
        const scope: scoped.Scope = if (self.selection) |ids| .{ .selected = ids } else .full;
        if (self.selection != null) {
            const base = options.index orelse return error.InvalidOptions;
            delta = try roles.Delta.build(options.index_allocator, &self.borrow, base);
        }
        try self.projection.init(context, &self.borrow, .{
            .scope = scope,
            .index = if (options.index) |base| .{ .base = base, .delta = &delta, .borrow = &self.borrow } else null,
            .topology = options.topology,
            .cancellation = options.cancellation,
        }, stats);
        errdefer self.projection.deinit();
        self.projection.stats.projection_bytes = self.projection_limit.active_bytes;
        stats.projection_bytes = self.projection_limit.active_bytes;
        // The iterator's context gets what the projection left of the cap.
        var batch_options = options.batch;
        batch_options.context_limit_bytes -|= self.projection_limit.active_bytes;
        if (batch_options.context_limit_bytes == 0) return error.ResourceLimit;
        batch_options.cache_limit_bytes = @min(batch_options.cache_limit_bytes, batch_options.context_limit_bytes);
        const previous = self.projection.bind();
        defer self.projection.unbind(previous);
        self.iterator = try batches.Iterator.createWithQuality(self.budget.allocator(), &self.projection.file, options.flags, self.selection, batch_options, options.cancellation, options.details, options.quality);
        errdefer self.iterator.destroy();
        // Admission from the revision's whole-model counts, as save/reopen.
        const cache = &self.iterator.preparation.map_meshes;
        const cache_allocator = cache.alloc;
        cache.deinit();
        cache.* = MapMeshCache.initForCountsWithBudget(cache_allocator, self.projection.mappedItems(), self.projection.representationMaps(), batch_options.cache_limit_bytes);
        self.stats = self.projection.stats;
        self.stats.peak_bytes = self.budget.limit.high_water_bytes;
        stats.* = self.stats;
        return self;
    }

    /// A refusal by the iteration's own caps is a deterministic ResourceLimit.
    fn classify(self: *const Batches, err: anyerror) anyerror {
        if (err == error.OutOfMemory and (self.budget.refused or self.projection_limit.last_failure_was_limit)) return error.ResourceLimit;
        return err;
    }

    /// The next owned batch, or null when exhausted. Failure is terminal.
    pub fn next(self: *Batches) !?*batches.Batch {
        try self.borrow.check();
        self.budget.refused = false;
        defer self.stats.peak_bytes = self.budget.limit.high_water_bytes;
        const previous = self.projection.bind();
        defer self.projection.unbind(previous);
        const batch = self.iterator.next() catch |err| return self.classify(err);
        // Native hook-mode topology grows during render: a cap refusal there
        // is a ResourceLimit too.
        self.projection.finish() catch |err| {
            if (batch) |value| value.destroy();
            return self.classify(err);
        };
        self.stats = self.projection.stats;
        const cache = &self.iterator.preparation.map_meshes;
        self.stats.admission.enabled = !cache.disabled.load(.acquire) and !cache.bailed_out;
        self.stats.admission.bailed_out = cache.bailed_out;
        self.stats.admission.hits = cache.hits;
        self.stats.admission.misses = cache.misses;
        self.stats.admission.evictions = cache.evictions;
        return batch;
    }

    /// The iterator's counters with the projection charged as context.
    pub fn memory(self: *const Batches) batches.Memory {
        var result = self.iterator.memory();
        result.context_bytes += self.projection_limit.active_bytes;
        result.context_peak_bytes += self.projection_limit.high_water_bytes;
        return result;
    }

    /// Requested bytes held now and their peak, unreleased batches included.
    pub fn requested(self: *const Batches) struct { current: usize, peak: usize } {
        return .{ .current = self.budget.limit.active_bytes, .peak = self.budget.limit.high_water_bytes };
    }

    /// Caller holds the owner lock. Unreleased batches stay valid.
    pub fn destroy(self: *Batches) void {
        const backing = self.backing;
        self.iterator.destroy();
        self.projection.deinit();
        if (self.selection) |ids| self.projection_limit.allocator().free(ids);
        std.debug.assert(self.projection_limit.active_bytes == 0);
        self.borrow.end();
        self.snapshot.releaseLocked();
        self.budget.detach();
        backing.destroy(self);
    }
};

pub const StreamMode = stream.Mode;

/// `void_graph.buildOpeningsIndex` for a window file. A separate copy: a
/// second caller of the original outlines it from the immutable
/// preparation's context (fuel read guard), as `initForCountsWithBudget`
/// is a copy of the cache's file preflight. Keep the two in step; the test
/// "the window openings index equals the immutable one" compares them.
fn openingsIndex(file: *const IfcFile, alloc: std.mem.Allocator) !void_graph.OpeningsIndex {
    var idx: void_graph.OpeningsIndex = .empty;
    errdefer void_graph.deinitOpeningsIndex(&idx, alloc);
    var relationships = file.byType("IFCRELVOIDSELEMENT");
    while (relationships.next()) |inst| {
        const host_id = inst.refIdAt(4) orelse continue; // RelatingBuildingElement
        // Keep an unresolved dependency visible to the host's reported walk.
        const opening = file.refAt(inst, 5) orelse @import("parser/entity_instance.zig").EntityInstance{
            .id = inst.refIdAt(5) orelse 0,
            .type_name = "",
            .args = &.{},
            .source = "",
        };
        const entry = try idx.getOrPut(alloc, host_id);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(alloc, opening);
    }
    return idx;
}

/// Statistics of one geometry stream, written on success and failure.
pub const StreamStats = struct {
    mode: StreamMode = .base,
    topology: scoped.TopologyMode = scoped.default_topology,
    facts: stream.Facts = .{},
    /// Renderable product rows, the windows' roots.
    products: u64 = 0,
    windows: u64 = 0,
    batches: u64 = 0,
    /// Products with at least one instance in a returned batch.
    rendered_products: u64 = 0,
    /// Closure visits over all windows, and their inverse edges.
    closure_rows: u64 = 0,
    inverse_edges: u64 = 0,
    unresolved_references: u64 = 0,
    projected_rows: u64 = 0,
    /// Largest window: record bytes of its closure, root products, and the
    /// requested bytes of its projection, opening and colour indexes.
    max_window_closure_bytes: u64 = 0,
    max_window_products: u64 = 0,
    max_window_bytes: u64 = 0,
    /// The shared ID table and the full `Window` (window mode).
    table_bytes: u64 = 0,
    full_window_bytes: u64 = 0,
    /// The role delta of the revision, held inside the budget.
    delta_bytes: u64 = 0,
    /// Native hook: patched rows resolved, and the coverage tripwires.
    patched_rows: u64 = 0,
    out_of_profile: u64 = 0,
    first_out_of_profile: u64 = 0,
    undeclared_by_type: u64 = 0,
    /// The live copy of the repeated-product scan enabled the cache.
    pre_enabled: bool = false,
    /// Requested-byte high water of the whole stream, refused or not.
    peak_bytes: u64 = 0,
    admission: scoped.Admission = .{},
};

/// Edited full geometry as a sequence of product windows (M6; design in
/// docs/plans/ifc-write-edit-m6/geometry-stream.md).
///
/// Each window projects only the semantic rows its products' render closure
/// needs, in saved order, and is cut once the closure's records exceed
/// `window_bytes`; a product is never split. Held for the whole stream:
/// the pin and borrow, the role base and one delta, the shared ID table
/// lent to each window's `IfcFile`, the mapped-mesh cache, product scratch
/// and report, one render frame and one budget capped at `limit_bytes`.
/// Every batch uses the fixed frame (the first batch captures one when none
/// is given), whole-revision cache admission, a pre-enable run once over all
/// product rows, and one persistent cache in saved order, so each product's
/// output equals its slice of a whole preparation in that frame.
///
/// Memory. Every request goes through the budget: role delta, table, window
/// store, window projections, preparation context, scratch and unreleased
/// batches.
pub const Windows = struct {
    backing: std.mem.Allocator,
    budget: *Budget,
    context_limit: LimitedAllocator,
    scratch_limit: LimitedAllocator,
    scratch: Scratch,
    snapshot: *pin.Snapshot,
    borrow: pin.Borrow,
    base_index: *const roles.Base,
    delta: roles.Delta = .{},
    flags: u32,
    batch: batches.Options,
    window_bytes: usize,
    cancellation: ?*const std.atomic.Value(u32),
    quality: ?geom.curve_quality.Options,
    topology_mode: scoped.TopologyMode,
    mode: StreamMode = .base,
    /// Base and window modes: the full projection's ID table, held by a
    /// table-only file, and the store it addresses, encoding-classified once.
    table: IfcFile,
    full_window: ?scoped.Window = null,
    store: RecordStore = undefined,
    /// The source's encoding, classified once at begin; each window file
    /// classifies `sample()` instead of the whole source.
    encoding: Encoding = .ascii,
    encoding_sample: [3]u8 = .{ 0, 0, 0 },
    skip: []bool = &.{},
    leaves: roles.TopologyLeaves = .{ .skip = &.{} },
    topology: scoped.Topology = undefined,
    topology_ready: bool = false,
    closure: roles.Incremental = .{},
    globals: std.ArrayList(u32) = .empty,
    face_bounds: std.ArrayList(u32) = .empty,
    products: []u32 = &.{},
    cursor: usize = 0,
    preparation: geom.PreparationContext,
    report: geom.diagnostics.Report,
    frame: scoped.RenderFrame = .{},
    current: ?Current = null,
    observer: ?Observer = null,
    output_limited: bool = false,
    failed: bool = false,
    /// `next` has returned `done`: every batch reached the caller.
    drained: bool = false,
    stats: StreamStats = .{},

    const Current = struct {
        file: IfcFile,
        lent: bool = false,
        walk: ?scoped.Window = null,
        colors: ?color.ColorIndex = null,
        selection: std.AutoHashMapUnmanaged(u64, void) = .empty,
        next_row: usize = 0,
    };

    pub const Create = struct {
        flags: u32,
        /// Base role index of the owner. The stream builds and holds the
        /// revision's delta inside its budget.
        index: *const roles.Base,
        topology: scoped.TopologyMode = scoped.default_topology,
        /// Forces a mode (tests); null chooses as design 2.2 does.
        mode: ?StreamMode = null,
        batch: batches.Options = .{},
        /// Window cut: record bytes of a window's closure.
        window_bytes: usize = 2 * 1024 * 1024,
        /// Window mode only when the full `Window` holds at most this.
        full_window_limit_bytes: usize = 40 * 1024 * 1024,
        face_bound_allowance_bytes: usize = stream.default_face_bound_allowance,
        quality: ?geom.curve_quality.Options = null,
        cancellation: ?*const std.atomic.Value(u32) = null,
        details: []geom.diagnostics.Record = &.{},
        /// Called as each phase ends, for probes' timing; null in production.
        observer: ?Observer = null,
        /// A fixed frame (a displayed scene's); null captures one.
        frame: ?scoped.RenderFrame = null,
        /// Cap on every byte the stream holds requested at once,
        /// unreleased batches included.
        limit_bytes: usize = std.math.maxInt(usize),
    };

    /// Phases of a stream, reported as each ends.
    pub const Phase = enum { begin, closure, projection, indexes, render };
    pub const Observer = struct { context: *anyopaque, call: *const fn (*anyopaque, Phase) void };

    fn mark(self: *const Windows, phase: Phase) void {
        if (self.observer) |o| o.call(o.context, phase);
    }

    pub const Step = union(enum) {
        /// An owned batch; it outlives the stream.
        batch: *batches.Batch,
        /// A window ended without an instance.
        pending,
        done,
    };

    /// Takes its own reference on `snapshot` and a borrow for its lifetime.
    /// The caller holds the owner lock. `stats` is written on success and
    /// failure, `peak_bytes` with the requested peak.
    pub fn create(backing: std.mem.Allocator, snapshot: *pin.Snapshot, options: Create, stats: *StreamStats) !*Windows {
        try batches.validate(options.flags, options.batch);
        if (options.quality) |wanted| try wanted.validate();
        if (options.window_bytes == 0) return error.InvalidOptions;
        if (options.frame) |frame| if (!frame.fixed) return error.InvalidOptions;
        if (options.topology == .hook and (!parser_file.live_hook or (options.mode != null and options.mode != .base))) return error.InvalidOptions;
        stats.* = .{ .topology = options.topology };
        const budget = try Budget.create(backing, options.limit_bytes);
        const self = backing.create(Windows) catch |err| {
            budget.detach();
            return err;
        };
        const borrow = pin.Borrow.begin(snapshot) catch |err| {
            backing.destroy(self);
            budget.detach();
            return err;
        };
        self.* = .{
            .backing = backing,
            .budget = budget,
            .context_limit = LimitedAllocator.init(budget.allocator(), options.batch.context_limit_bytes),
            .scratch_limit = LimitedAllocator.init(budget.allocator(), options.batch.scratch_limit_bytes),
            .scratch = undefined,
            .snapshot = snapshot,
            .borrow = borrow,
            .base_index = options.index,
            .flags = options.flags,
            .batch = options.batch,
            .window_bytes = options.window_bytes,
            .cancellation = options.cancellation,
            .quality = options.quality,
            .topology_mode = options.topology,
            .table = undefined,
            .preparation = undefined,
            .report = .{ .mode = options.batch.mode, .records = options.details },
            .frame = options.frame orelse .{},
            .observer = options.observer,
            .stats = .{ .topology = options.topology },
        };
        snapshot.retain();
        const ctx = self.context_limit.allocator();
        self.scratch = Scratch.init(self.scratch_limit.allocator(), options.batch.scratch_limit_bytes, @min(1024 * 1024, options.batch.scratch_limit_bytes));
        self.table = IfcFile.init(ctx, "live-table.ifc");
        self.preparation = .{ .allocator = ctx, .openings = .empty, .map_meshes = MapMeshCache.init(ctx) };
        self.begin(options) catch |err| {
            const classified = self.classify(err);
            stats.* = self.stats;
            // Before the release, which may free the budget.
            stats.peak_bytes = budget.limit.high_water_bytes;
            self.release(false);
            return classified;
        };
        self.stats.peak_bytes = budget.limit.high_water_bytes;
        stats.* = self.stats;
        self.mark(.begin);
        return self;
    }

    fn context(self: *Windows) std.mem.Allocator {
        return self.context_limit.allocator();
    }

    fn view(self: *const Windows) roles.View {
        return .{ .base = self.base_index, .delta = &self.delta, .borrow = &self.borrow };
    }

    fn hook(self: *const Windows) bool {
        return parser_file.live_hook and self.topology_mode == .hook;
    }

    fn begin(self: *Windows, options: Create) !void {
        const a = self.context();
        const borrow = &self.borrow;
        const schema = borrow.schema();
        self.delta = try roles.Delta.build(a, borrow, self.base_index);
        self.stats.delta_bytes = self.delta.bytes();
        const types = stream.Types.of(schema);
        // Mode (design 2.2).
        var patched: usize = 0;
        if (self.topology_mode == .window) {
            const source_backed = try scoped.sourceBackedTable(a, borrow);
            defer a.free(source_backed);
            const rows = try scoped.patchedTopology(a, borrow, source_backed);
            patched = rows.len;
            a.free(rows);
        }
        self.mode = options.mode orelse if (self.topology_mode == .hook or patched == 0)
            .base
        else if (scoped.fullWindowBytes(borrow, patched) <= options.full_window_limit_bytes) .window else .walk;
        if (self.mode == .base and patched != 0) return error.InvalidOptions;
        self.stats.mode = self.mode;
        // Roots in saved order, and the global rows every window projects.
        {
            if (types.product == null) return error.UnsupportedSchema;
            var kinds = try refresh.Kinds.init(a, schema);
            defer kinds.deinit(a);
            var products: std.ArrayList(u32) = .empty;
            errdefer products.deinit(a);
            try stream.scanRows(a, borrow, &kinds, types, self.flags, &products, &self.face_bounds);
            self.products = try products.toOwnedSlice(a);
            // Walk mode expands faces: no face bound is a window root.
            if (self.mode == .walk) self.face_bounds.clearRetainingCapacity();
        }
        self.stats.products = self.products.len;
        try self.view().globalRows(&self.globals, a);
        self.closure = try roles.Incremental.init(a, borrow);
        // Walk mode loads no table: classify the base source here, as the
        // slot windows' store would.
        if (self.mode == .walk) self.setEncoding(character_decoder.classify(borrow.snapshot.reader.file.owned));
        if (self.mode != .walk) {
            try scoped.projectRowTable(a, &self.table, borrow, self.topology_mode, &self.full_window, self.hook());
            self.setEncoding(self.table.encoding);
            self.store = self.table.record_store.?.*;
            self.store.owned = self.sample();
            self.stats.table_bytes = self.table.record_rows.len * @sizeOf(u32) + self.table.record_rows_sparse.capacity() * (@sizeOf(u64) + @sizeOf(u32) + 1);
            if (self.full_window) |*w| self.stats.full_window_bytes = w.bytes();
            self.skip = try a.alloc(bool, schema.entityCount());
            self.leaves = .{ .skip = self.skip, .rows = self.table.record_rows, .types = self.store.type_ids };
            stream.leafTypes(self.skip, types, true);
            self.stats.facts = try stream.checkFacts(a, self.view(), &self.leaves, types, &self.closure, options.face_bound_allowance_bytes, &self.face_bounds);
            if (!self.stats.facts.faces_are_leaves) stream.leafTypes(self.skip, types, false);
        }
        if (self.hook()) {
            self.topology.init(a, borrow);
            self.topology_ready = true;
        }
        // Whole-revision admission, then the pre-enable copy over every
        // product row (design 2.3).
        self.stats.admission = scoped.admissionOf(borrow);
        const cache_limit = @min(self.batch.cache_limit_bytes, self.batch.context_limit_bytes);
        self.preparation.map_meshes.deinit();
        self.preparation.map_meshes = MapMeshCache.initForCountsWithBudget(a, @intCast(self.stats.admission.mapped_items), @intCast(self.stats.admission.representation_maps), cache_limit);
        self.stats.pre_enabled = try stream.enableCacheForRepeatedProducts(&self.preparation.map_meshes, borrow, self.products, self.cancellation);
        self.updateAdmission();
    }

    fn setEncoding(self: *Windows, encoding: Encoding) void {
        self.encoding = encoding;
        self.encoding_sample = switch (encoding) {
            .utf8 => .{ 0xEF, 0xBB, 0xBF },
            .iso_8859_1 => .{ 0x80, 0, 0 },
            .ascii => .{ 0, 0, 0 },
        };
    }

    fn sample(self: *Windows) []u8 {
        return switch (self.encoding) {
            .utf8 => self.encoding_sample[0..3],
            .iso_8859_1 => self.encoding_sample[0..1],
            .ascii => self.encoding_sample[0..0],
        };
    }

    fn updateAdmission(self: *Windows) void {
        const cache = &self.preparation.map_meshes;
        self.stats.admission.enabled = !cache.disabled.load(.acquire) and !cache.bailed_out;
        self.stats.admission.bailed_out = cache.bailed_out;
        self.stats.admission.hits = cache.hits;
        self.stats.admission.misses = cache.misses;
        self.stats.admission.evictions = cache.evictions;
    }

    fn cancelled(self: *const Windows) bool {
        return if (self.cancellation) |token| token.load(.acquire) != 0 else false;
    }

    /// A refusal by the stream's own caps is a deterministic ResourceLimit.
    fn classify(self: *Windows, err: anyerror) anyerror {
        if (err == error.Cancelled or self.cancelled()) {
            self.report.fatal(.cancelled);
            return error.Cancelled;
        }
        if (err == error.OutOfMemory) {
            if (self.budget.refused or self.output_limited or self.context_limit.last_failure_was_limit or
                self.scratch_limit.last_failure_was_limit or self.scratch.last_failure_was_limit)
            {
                self.report.fatal(.resource_limit);
                return error.ResourceLimit;
            }
            self.report.fatal(.out_of_memory);
        }
        return err;
    }

    /// The next owned batch, `pending` when a window ended without one, or
    /// `done`. Failure is terminal; returned batches stay valid.
    pub fn next(self: *Windows) !Step {
        if (self.failed) return error.IteratorFailed;
        errdefer self.failed = true;
        defer {
            self.stats.peak_bytes = self.budget.limit.high_water_bytes;
            self.stats.closure_rows = self.closure.visited_rows;
            self.stats.inverse_edges = self.closure.inverse_edges;
            self.stats.unresolved_references = self.closure.unresolved;
        }
        self.borrow.check() catch |err| return self.classify(err);
        if (self.cancelled()) return self.classify(error.Cancelled);
        self.budget.refused = false;
        self.output_limited = false;
        while (true) {
            if (self.current == null) {
                if (self.cursor == self.products.len) {
                    self.drained = true;
                    return .done;
                }
                self.openWindow() catch |err| return self.classify(err);
            }
            const batch = self.build() catch |err| return self.classify(err);
            if (batch) |value| return .{ .batch = value };
            if (self.current == null) return .pending;
        }
    }

    /// Whether the caller has pulled the stream to its end: every window is
    /// prepared and `next` has returned `done`, so every batch reached it.
    /// A full patch publishes only then (design 2.6).
    pub fn finished(self: *const Windows) bool {
        return !self.failed and self.drained;
    }

    fn bind(self: *Windows) ?parser_file.LiveBinding {
        if (comptime parser_file.live_hook) if (self.hook()) return parser_file.bindLive(&self.current.?.file, &self.topology.live);
        return null;
    }

    fn unbind(self: *Windows, previous: ?parser_file.LiveBinding) void {
        if (comptime parser_file.live_hook) if (self.hook()) parser_file.restoreLive(previous);
    }

    /// Extend the closure product by product in saved order until its
    /// records exceed `window_bytes`, then project it (design 2.1).
    fn openWindow(self: *Windows) !void {
        const a = self.context();
        const walk = self.mode == .walk;
        const options: roles.IncrementalOptions = .{ .roles = roles.renderMask(), .cancellation = self.cancellation, .expand_leaves = walk, .leaves = if (walk) null else &self.leaves };
        const before = self.context_limit.active_bytes;
        self.closure.clear();
        for (self.globals.items) |slot| try self.closure.add(a, slot);
        for (self.face_bounds.items) |slot| try self.closure.add(a, slot);
        try self.closure.drain(a, self.view(), options);
        const first = self.cursor;
        while (self.cursor < self.products.len) {
            try self.closure.add(a, self.products[self.cursor]);
            self.cursor += 1;
            try self.closure.drain(a, self.view(), options);
            if (self.closure.bytes > self.window_bytes) break;
        }
        self.mark(.closure);
        const slots = try scoped.closureSlots(a, &self.borrow, &self.closure.visited, walk);
        defer a.free(slots);
        self.current = .{ .file = IfcFile.init(a, "live-window.ifc") };
        errdefer self.closeWindow();
        const w = &self.current.?;
        if (walk) {
            const rows = try a.alloc(u32, slots.len);
            defer a.free(rows);
            w.walk = try scoped.slotWindow(a, &self.borrow, slots, rows);
            w.walk.?.store.owned = self.sample();
            try scoped.projectSlots(a, &w.file, &self.borrow, slots, null, rows, &w.walk.?.store);
        } else {
            try scoped.projectSlots(a, &w.file, &self.borrow, slots, if (self.hook()) &self.topology else null, null, &self.store);
            // Lend the shared table: cursor lookups answer as on the full
            // projection. Reclaimed before the file is freed.
            w.file.record_rows = self.table.record_rows;
            w.file.record_rows_sparse = self.table.record_rows_sparse;
            w.lent = true;
        }
        self.mark(.projection);
        {
            const previous = self.bind();
            defer self.unbind(previous);
            self.preparation.openings = try openingsIndex(&w.file, a);
            if (self.quality) |wanted| if (self.preparation.curve_quality == null) {
                self.preparation.curve_quality = try geom.curve_quality.Resolved.init(&w.file, wanted);
            };
            w.colors = try color.ColorIndex.build(&w.file, a);
        }
        // `put`, as the batch iterator and scoped builds fill theirs: no new
        // instantiation of the selection map reaches the read path.
        for (self.products[first..self.cursor]) |slot| try w.selection.put(a, self.borrow.snapshot.reader.idAt(slot), {});
        self.mark(.indexes);
        self.stats.windows += 1;
        self.stats.projected_rows += w.file.instanceCount();
        self.stats.max_window_closure_bytes = @max(self.stats.max_window_closure_bytes, self.closure.bytes);
        self.stats.max_window_products = @max(self.stats.max_window_products, self.cursor - first);
        self.stats.max_window_bytes = @max(self.stats.max_window_bytes, self.context_limit.active_bytes -| before);
    }

    fn closeWindow(self: *Windows) void {
        const a = self.context();
        if (self.current == null) return;
        const w = &self.current.?;
        void_graph.deinitOpeningsIndex(&self.preparation.openings, a);
        self.preparation.openings = .empty;
        if (w.colors) |*c| c.deinit(a);
        w.selection.deinit(a);
        if (w.lent) {
            w.file.record_rows = &.{};
            w.file.record_rows_sparse = .empty;
        }
        w.file.deinit();
        if (w.walk) |*window| window.deinit();
        if (self.topology_ready) self.topology.scoped = null;
        self.current = null;
    }

    /// One batch of the current window; null when the window ended without
    /// an instance (the window is then closed).
    fn build(self: *Windows) !?*batches.Batch {
        while (true) {
            const w = &self.current.?;
            self.context_limit.last_failure_was_limit = false;
            self.scratch_limit.last_failure_was_limit = false;
            self.scratch.last_failure_was_limit = false;
            const batch = try batches.createStandalone(self.budget.allocator(), self.batch.output_limit_bytes);
            var control: impl.BatchControl = .{
                .next_row = w.next_row,
                .output = &batch.output,
                .target_bytes = self.batch.target_bytes,
                .chunk_bytes = @max(4, @min(256 * 1024, self.batch.target_bytes / 4)),
            };
            {
                const previous = self.bind();
                defer self.unbind(previous);
                batch.result = impl.buildWithContext(batch.output.allocator(), &w.file, scoped.Lookup{ .borrow = &self.borrow }, self.flags, self.cancellation, &self.report, .{
                    .preparation = &self.preparation,
                    .product_scratch = &self.scratch,
                    .scratch_backing_limit = &self.scratch_limit.last_failure_was_limit,
                    .colors = &w.colors.?,
                    .selection = &w.selection,
                    .frame = &self.frame,
                }, &control) catch |err| {
                    self.output_limited = batch.output.last_failure_was_limit;
                    batches.discardStandalone(batch);
                    return err;
                };
            }
            self.mark(.render);
            self.finishHook() catch |err| {
                batches.discardStandalone(batch);
                return err;
            };
            w.next_row = control.next_row;
            // The first batch that uploads captures the frame; later ones fix it.
            if (!self.frame.fixed and self.frame.captured) self.frame.fixed = true;
            self.updateAdmission();
            const window_done = w.next_row >= w.file.instanceCount();
            if (batch.result.render.instance_count == 0) {
                batches.discardStandalone(batch);
                if (window_done) {
                    self.closeWindow();
                    return null;
                }
                continue;
            }
            self.stats.rendered_products += renderedProducts(&batch.result);
            batches.sealStandalone(batch);
            self.stats.batches += 1;
            if (window_done) self.closeWindow();
            return batch;
        }
    }

    /// Native hook accounting after a render; a coverage gap is an error.
    fn finishHook(self: *Windows) !void {
        if (!self.topology_ready) return;
        if (self.topology.allocation_failed) return error.OutOfMemory;
        self.stats.patched_rows = self.topology.patchedRows();
        self.stats.out_of_profile = self.topology.out_of_profile;
        self.stats.first_out_of_profile = self.topology.first_out_of_profile;
        self.stats.undeclared_by_type = self.topology.undeclared_by_type;
        if (self.topology.out_of_profile != 0 or self.topology.undeclared_by_type != 0) return error.CoverageIncomplete;
    }

    /// The renderer's entity table holds each product with a kept instance
    /// once, in first-instance order.
    fn renderedProducts(result: *const native.Result) u64 {
        return result.render_storage.entity_express_ids.len;
    }

    /// Resource-driven product exclusions so far: such a stream must not
    /// publish (design 2.7).
    pub fn resourceExclusions(self: *const Windows) u64 {
        return self.report.counts.reasons[@backingInt(geom.diagnostics.Reason.resource_limit)];
    }

    /// Requested bytes held now and their peak, unreleased batches included.
    pub fn requested(self: *const Windows) struct { current: usize, peak: usize } {
        return .{ .current = self.budget.limit.active_bytes, .peak = self.budget.limit.high_water_bytes };
    }

    /// Caller holds the owner lock. Unreleased batches stay valid.
    pub fn destroy(self: *Windows) void {
        self.release(true);
    }

    fn release(self: *Windows, check: bool) void {
        const a = self.context();
        self.closeWindow();
        self.preparation.map_meshes.deinit();
        void_graph.deinitOpeningsIndex(&self.preparation.openings, a);
        if (self.topology_ready) self.topology.deinit();
        a.free(self.products);
        a.free(self.skip);
        self.globals.deinit(a);
        self.face_bounds.deinit(a);
        self.closure.deinit(a);
        self.table.deinit();
        if (self.full_window) |*w| w.deinit();
        self.scratch.deinit();
        self.delta.deinit(a);
        if (check) std.debug.assert(self.context_limit.active_bytes == 0 and self.scratch_limit.active_bytes == 0);
        self.borrow.end();
        self.snapshot.releaseLocked();
        const backing = self.backing;
        self.budget.detach();
        backing.destroy(self);
    }
};

test "live batches and whole preparations equal save/reopen" {
    const t = std.testing;
    const a = t.allocator;
    const sg = @import("edit/scoped_geometry_test.zig");
    const document = @import("testing/step_fixture.zig").document;
    var owner = try sg.Owner.open(document("IFC4", &sg.base_rows));
    defer owner.deinit();
    try owner.model.overlay.begin();
    try owner.model.replace(72, "#72=IFCCARTESIANPOINT((700.,700.,0.));");
    try owner.model.replace(30, "#30=IFCCARTESIANPOINT((5000.,0.,0.));");
    _ = try owner.model.overlay.commit(owner.model.base());
    var revision = try sg.Revision.acquire(&owner);
    defer revision.release();
    const flags = sg.flags;
    for (sg.modes) |mode| {
        for ([_]?[]const u64{ null, &.{ 23, 93, 117 } }) |ids| {
            var expected = try revision.oracle.render(ids, null);
            defer expected.render_storage.deinit(a);
            var stats: scoped.Stats = .{};
            const whole = prepare(a, &revision.borrow, .{
                .flags = flags,
                .scope = if (ids) |selected| .{ .selected = selected } else .full,
                .index = revision.view(&owner),
                .topology = mode,
            }, &stats) catch |err| {
                if (err == error.AddressWindow) continue;
                return err;
            };
            defer whole.destroy();
            try sg.expectSameRender(&expected, &whole.result);
            try t.expect(whole.output.high_water_bytes >= whole.output.active_bytes);
            try t.expectEqual(mode, stats.topology);

            // Batches of one product each cover the same instances.
            var iter_stats: scoped.Stats = .{};
            const live = try Batches.create(a, revision.snapshot, .{
                .flags = flags,
                .ids = ids,
                .index = &owner.base,
                .index_allocator = a,
                .topology = mode,
                .batch = .{ .target_bytes = 1 },
            }, &iter_stats);
            defer live.destroy();
            var instances: u32 = 0;
            var produced: usize = 0;
            while (try live.next()) |batch| {
                defer batch.destroy();
                instances += batch.result.render.instance_count;
                produced += 1;
            }
            try t.expectEqual(expected.render.instance_count, instances);
            try t.expect(produced > 1);
            try t.expect(live.stats.admission.preflight_enabled == stats.admission.preflight_enabled);
        }
    }
    // A refusal under a tight cap leaves nothing allocated and reports the
    // refused operation's own peak.
    var stats: scoped.Stats = .{};
    try t.expectError(error.ResourceLimit, prepare(a, &revision.borrow, .{ .flags = flags, .scope = .full, .limit_bytes = 4096 }, &stats));
    try t.expect(stats.peak_bytes > 0 and stats.peak_bytes <= 4096);
}
