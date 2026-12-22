//! Single-producer, pull-based geometry batches. The iterator borrows the file;
//! completed batches own their data and may outlive both iterator and file.
const std = @import("std");
const native = @import("native_geometry.zig");
const prepared = @import("geom/prepared_geometry.zig");
const geom = @import("geom/geom.zig");
const color = @import("materials/color.zig");
const IfcFile = @import("parser/ifc_file.zig").IfcFile;
const Schema = @import("schema/metadata.zig").Schema;
const LimitedAllocator = @import("limited_allocator.zig").LimitedAllocator;
const LockedAllocator = @import("locked_allocator.zig").LockedAllocator;
const Scratch = @import("reusable_scratch_allocator.zig").ReusableScratchAllocator;
const impl = native.implementation;
const threaded = !@import("builtin").single_threaded;

pub const Options = struct {
    target_bytes: usize = 8 * 1024 * 1024,
    output_limit_bytes: usize = 64 * 1024 * 1024,
    scratch_limit_bytes: usize = 96 * 1024 * 1024,
    context_limit_bytes: usize = 160 * 1024 * 1024,
    cache_limit_bytes: usize = 64 * 1024 * 1024,
    mode: geom.diagnostics.Mode = .best_effort,
    /// As `prepared.Execution.workers`. Threads walk ahead of the batch being
    /// filled and share the limits above, which stay the iterator's bounds.
    workers: u32 = 1,
};

/// Validate before allocating an iterator or constructing a caller-owned file projection.
pub fn validate(flags: u32, options: Options) error{InvalidOptions}!void {
    if (flags & ~native.allowed_flags != 0 or flags & (prepared.prepare_flag_scope_building | prepared.prepare_flag_scope_analytical | prepared.prepare_flag_scope_void) == 0 or
        options.target_bytes == 0 or options.target_bytes > options.output_limit_bytes or
        options.scratch_limit_bytes == 0 or options.context_limit_bytes == 0 or
        options.cache_limit_bytes > options.context_limit_bytes)
        return error.InvalidOptions;
}

/// Capacities requested from the backing allocator, including temporary growth
/// and packing overlap. Allocator bookkeeping, thread stacks and borrowed file
/// storage are outside these limits. Cache payload is a subset of context_bytes.
pub const Memory = struct {
    output_peak_bytes: usize,
    scratch_bytes: usize,
    scratch_peak_bytes: usize,
    context_bytes: usize,
    context_peak_bytes: usize,
    cache_bytes: usize,
    consumer_pinned_bytes: usize,
    consumer_pinned_peak_bytes: usize,
    control_bytes: usize,
};

const Ledger = struct {
    allocator: std.mem.Allocator,
    references: usize = 1,
    bytes: usize = 0,
    peak: usize = 0,

    fn release(self: *Ledger) void {
        self.references -= 1;
        if (self.references == 0) self.allocator.destroy(self);
    }
};

pub const Batch = struct {
    backing: std.mem.Allocator,
    output: LimitedAllocator,
    result: native.Result = .{},
    ledger: *Ledger,

    pub fn retainedBytes(self: *const Batch) usize {
        return self.output.active_bytes + @sizeOf(Batch);
    }

    pub fn destroy(self: *Batch) void {
        self.ledger.bytes -= self.retainedBytes();
        self.result.render_storage.deinit(self.output.allocator());
        std.debug.assert(self.output.active_bytes == 0);
        self.ledger.release();
        self.backing.destroy(self);
    }
};

/// One owned batch outside an iterator: a whole live preparation (M4-B). Its
/// output allocator also backs that preparation's transient work, so its
/// high water is the operation's requested peak and `limit_bytes` its cap.
/// Fill `result`, then `sealStandalone`; on failure `discardStandalone`.
pub fn createStandalone(backing: std.mem.Allocator, limit_bytes: usize) !*Batch {
    const ledger = try backing.create(Ledger);
    errdefer backing.destroy(ledger);
    ledger.* = .{ .allocator = backing };
    const batch = try backing.create(Batch);
    batch.* = .{ .backing = backing, .output = LimitedAllocator.init(backing, limit_bytes), .ledger = ledger };
    return batch;
}

pub fn sealStandalone(batch: *Batch) void {
    batch.ledger.bytes = batch.retainedBytes();
    batch.ledger.peak = batch.ledger.bytes;
}

/// Release a standalone batch that was never sealed.
pub fn discardStandalone(batch: *Batch) void {
    batch.result.render_storage.deinit(batch.output.allocator());
    std.debug.assert(batch.output.active_bytes == 0);
    batch.backing.destroy(batch.ledger);
    batch.backing.destroy(batch);
}

/// Allocation checks make cancellation observable inside allocation-heavy
/// tessellation, in addition to the builder's checks between products.
const CancellableAllocator = struct {
    child: std.mem.Allocator,
    token: ?*const std.atomic.Value(u32),

    fn cancelled(self: *const CancellableAllocator) bool {
        return if (self.token) |t| t.load(.acquire) != 0 else false;
    }
    fn allocator(self: *CancellableAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *CancellableAllocator = @ptrCast(@alignCast(ctx));
        if (self.cancelled()) return null;
        return self.child.rawAlloc(len, alignment, ret);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *CancellableAllocator = @ptrCast(@alignCast(ctx));
        if (len > memory.len and self.cancelled()) return false;
        return self.child.rawResize(memory, alignment, len, ret);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *CancellableAllocator = @ptrCast(@alignCast(ctx));
        if (len > memory.len and self.cancelled()) return null;
        return self.child.rawRemap(memory, alignment, len, ret);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *CancellableAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
    }
};

pub const Iterator = struct {
    backing: std.mem.Allocator,
    file: *IfcFile,
    schema: Schema,
    flags: u32,
    options: Options,
    checked: CancellableAllocator,
    context_limit: LimitedAllocator,
    /// Threads: only counts, as each walk has the limit to itself.
    scratch_limit: LimitedAllocator,
    context_lock: LockedAllocator,
    scratch_lock: LockedAllocator,
    stream: impl.Stream,
    scratch: Scratch,
    preparation: geom.PreparationContext,
    colors: color.ColorIndex,
    selected: std.AutoHashMapUnmanaged(u64, void) = .empty,
    has_selection: bool,
    next_row: usize = 0,
    failed: bool = false,
    output_peak: usize = 0,
    /// Products of every batch so far, those without geometry included.
    products: geom.diagnostics.Coverage = .{},
    ledger: *Ledger,
    /// Aggregate report for work attempted so far. Detail storage is optional,
    /// supplied by the caller and must remain alive until iterator destruction.
    report: geom.diagnostics.Report,

    const Lookup = struct {
        file: *IfcFile,
        schema: Schema,
        pub fn indexOfExpressId(self: Lookup, id: u64) u32 {
            return self.file.rowById(id) orelse std.math.maxInt(u32);
        }
        pub fn expressIdAt(self: Lookup, row: u32) u64 {
            return self.file.instanceAt(row).id;
        }
        pub fn typeIdAt(self: Lookup, row: u32) u16 {
            return self.schema.entityIndex(self.file.instanceAt(row).type_name) orelse std.math.maxInt(u16);
        }
    };

    pub fn create(backing: std.mem.Allocator, file: *IfcFile, flags: u32, ids: ?[]const u64, options: Options, cancellation: ?*const std.atomic.Value(u32), details: []geom.diagnostics.Record) !*Iterator {
        return createWithQuality(backing, file, flags, ids, options, cancellation, details, null);
    }

    pub fn createWithQuality(backing: std.mem.Allocator, file: *IfcFile, flags: u32, ids: ?[]const u64, options: Options, cancellation: ?*const std.atomic.Value(u32), details: []geom.diagnostics.Record, quality: ?geom.curve_quality.Options) !*Iterator {
        if (quality) |requested| try requested.validate();
        try validate(flags, options);
        if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
        const schema = Schema.forName(file.header.schemaName() orelse "") orelse return error.UnsupportedSchema;
        const self = try backing.create(Iterator);
        errdefer backing.destroy(self);
        const ledger = try backing.create(Ledger);
        errdefer backing.destroy(ledger);
        ledger.* = .{ .allocator = backing };
        self.* = .{
            .backing = backing,
            .file = file,
            .schema = schema,
            .flags = flags,
            .options = options,
            .checked = .{ .child = backing, .token = cancellation },
            .context_limit = undefined,
            .scratch_limit = undefined,
            .context_lock = undefined,
            .scratch_lock = undefined,
            .stream = undefined,
            .scratch = undefined,
            .preparation = undefined,
            .colors = undefined,
            .has_selection = ids != null,
            .ledger = ledger,
            .report = .{ .mode = options.mode, .records = details },
        };
        self.context_limit = LimitedAllocator.init(self.checked.allocator(), options.context_limit_bytes);
        self.scratch_limit = LimitedAllocator.init(self.checked.allocator(), if (threaded) std.math.maxInt(usize) else options.scratch_limit_bytes);
        self.context_lock = .{ .child = self.context_limit.allocator() };
        self.scratch_lock = .{ .child = self.scratch_limit.allocator() };
        self.stream = .{ .shared = self.scratch_lock.allocator() };
        self.scratch = if (threaded)
            .initInTwo(self.scratch_lock.allocator(), options.scratch_limit_bytes, @min(4 * 1024 * 1024, options.scratch_limit_bytes / 16))
        else
            .init(self.scratch_lock.allocator(), options.scratch_limit_bytes, @min(1024 * 1024, options.scratch_limit_bytes));
        errdefer self.scratch.deinit();
        const context_alloc = self.context_lock.allocator();
        errdefer self.selected.deinit(context_alloc);
        if (ids) |values| for (values) |id| {
            self.selected.put(context_alloc, id, {}) catch |err| return self.classify(err, false);
        };
        self.preparation = geom.PreparationContext.initWithQuality(context_alloc, file, options.cache_limit_bytes, quality) catch |err| return self.classify(err, false);
        // A cache that threads fill must not leave less of the context limit to
        // a product.
        if (threaded) self.preparation.map_meshes.alloc = self.scratch_lock.allocator();
        errdefer self.preparation.deinit();
        self.colors = color.ColorIndex.build(file, context_alloc) catch |err| return self.classify(err, false);
        return self;
    }

    fn classify(self: *Iterator, err: anyerror, output_limited: bool) anyerror {
        if (self.checked.cancelled()) {
            self.report.fatal(.cancelled);
            return error.Cancelled;
        }
        // A diagnostic payload may fail in the context allocator after a
        // product hit its scratch cap. Its explicit OOM must not inherit that
        // stale product flag; actual output/context caps remain resource limits.
        const scratch_limited = self.report.failure != .out_of_memory and
            (!threaded and self.scratch_limit.last_failure_was_limit or self.scratch.last_failure_was_limit);
        if (err == error.GeometryTooLarge or err == error.OutOfMemory and (output_limited or self.context_limit.limit_refused or scratch_limited)) {
            self.report.fatal(.resource_limit);
            return error.GeometryTooLarge;
        }
        if (err == error.OutOfMemory) self.report.fatal(.out_of_memory);
        return err;
    }

    /// Threads keep walking between calls, up to a bounded distance ahead; they
    /// only read the file. Each call returns at most one owned batch; a batch
    /// left empty by best-effort exclusion is skipped, not returned. Failure is
    /// terminal; previously returned batches stay valid. Null means exhausted,
    /// even when selected products have no renderable geometry.
    pub fn next(self: *Iterator) !?*Batch {
        if (self.failed) return error.IteratorFailed;
        if (self.checked.cancelled()) {
            self.failed = true;
            self.report.fatal(.cancelled);
            return error.Cancelled;
        }
        errdefer {
            self.failed = true;
            if (threaded) self.stream.close();
        }
        // Best effort can exclude every product of a batch; that batch is not
        // the end of the stream, so keep building until rows are exhausted.
        while (self.next_row != self.file.instanceCount()) {
            if (self.checked.cancelled()) {
                self.report.fatal(.cancelled);
                return error.Cancelled;
            }
            // Classify only this batch's failures; earlier limits were consumed.
            {
                if (threaded) self.context_lock.lock();
                defer if (threaded) self.context_lock.unlock();
                self.context_limit.limit_refused = false;
            }
            if (!threaded) self.scratch_limit.last_failure_was_limit = false;
            self.scratch.last_failure_was_limit = false;
            const batch = self.backing.create(Batch) catch |err| return self.classify(err, false);
            errdefer self.backing.destroy(batch);
            // This allocator must not borrow the iterator: batches outlive it.
            batch.* = .{ .backing = self.backing, .output = LimitedAllocator.init(self.backing, self.options.output_limit_bytes), .ledger = self.ledger };
            var control: impl.BatchControl = .{
                .next_row = self.next_row,
                .output = &batch.output,
                .target_bytes = self.options.target_bytes,
                .chunk_bytes = @max(4, @min(256 * 1024, self.options.target_bytes / 4)),
            };
            {
                // Retained buffers must not borrow this temporary wrapper.
                var checked_output = CancellableAllocator{ .child = self.backing, .token = self.checked.token };
                batch.output.child = checked_output.allocator();
                defer batch.output.child = self.backing;
                batch.result = impl.buildWithContext(batch.output.allocator(), self.file, Lookup{ .file = self.file, .schema = self.schema }, self.flags, self.checked.token, &self.report, .{
                    .preparation = &self.preparation,
                    .product_scratch = &self.scratch,
                    .scratch_backing_limit = if (threaded) null else &self.scratch_limit.last_failure_was_limit,
                    .colors = &self.colors,
                    .selection = if (self.has_selection) &self.selected else null,
                    .execution = .{ .workers = self.options.workers },
                    .stream = if (threaded) &self.stream else null,
                }, &control) catch |err| {
                    // The flags read below must not change any more.
                    if (threaded) self.stream.close();
                    self.output_peak = @max(self.output_peak, batch.output.high_water_bytes);
                    std.debug.assert(batch.output.active_bytes == 0);
                    return self.classify(err, batch.output.last_failure_was_limit);
                };
            }
            self.next_row = control.next_row;
            self.products.add(batch.result.products);
            self.output_peak = @max(self.output_peak, batch.output.high_water_bytes);
            if (batch.result.render.instance_count == 0) {
                batch.result.render_storage.deinit(batch.output.allocator());
                self.backing.destroy(batch);
                continue;
            }
            self.ledger.references += 1;
            self.ledger.bytes += batch.retainedBytes();
            self.ledger.peak = @max(self.ledger.peak, self.ledger.bytes);
            return batch;
        }
        return null;
    }

    pub fn memory(self: *Iterator) Memory {
        const cache = &self.preparation.map_meshes;
        cache.lock();
        const cache_bytes = cache.retained_bytes;
        cache.unlock();
        if (threaded) {
            self.context_lock.lock();
            self.scratch_lock.lock();
        }
        defer if (threaded) {
            self.scratch_lock.unlock();
            self.context_lock.unlock();
        };
        return .{
            .output_peak_bytes = self.output_peak,
            .scratch_bytes = self.scratch_limit.active_bytes,
            .scratch_peak_bytes = self.scratch_limit.high_water_bytes,
            .context_bytes = self.context_limit.active_bytes,
            .context_peak_bytes = self.context_limit.high_water_bytes,
            .cache_bytes = cache_bytes,
            .consumer_pinned_bytes = self.ledger.bytes,
            .consumer_pinned_peak_bytes = self.ledger.peak,
            .control_bytes = @sizeOf(Iterator) + @sizeOf(Ledger),
        };
    }

    pub fn destroy(self: *Iterator) void {
        if (threaded) self.stream.close();
        self.colors.deinit(self.context_lock.allocator());
        self.selected.deinit(self.context_lock.allocator());
        self.preparation.deinit();
        self.scratch.deinit();
        std.debug.assert(self.context_limit.active_bytes == 0 and self.scratch_limit.active_bytes == 0);
        self.ledger.release();
        self.backing.destroy(self);
    }
};

const test_flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_coordinate_to_origin |
    prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;

test "owned batches preserve geometry and outlive iterator and file" {
    const a = std.testing.allocator;
    var file = IfcFile.init(a, "");
    try file.loadFromBytes(@embedFile("testing/geometry.ifc.txt"));
    var reference = try native.build(a, &file, test_flags);
    defer reference.render_storage.deinit(a);
    const iter = try Iterator.create(a, &file, test_flags, null, .{ .target_bytes = 1 }, null, &.{});
    var batches: std.ArrayList(*Batch) = .empty;
    defer batches.deinit(a);
    defer for (batches.items) |b| b.destroy();
    while (try iter.next()) |batch| try batches.append(a, batch);
    try std.testing.expectEqual(@as(usize, 2), batches.items.len);
    try std.testing.expectEqual(@as(u64, 2), iter.report.counts.attempted_products);
    const memory = iter.memory();
    try std.testing.expect(memory.output_peak_bytes <= iter.options.output_limit_bytes);
    try std.testing.expect(memory.context_peak_bytes <= iter.options.context_limit_bytes);
    try std.testing.expect(memory.scratch_peak_bytes <= iter.options.scratch_limit_bytes);
    try std.testing.expectEqual(batches.items[0].retainedBytes() + batches.items[1].retainedBytes(), memory.consumer_pinned_bytes);
    try std.testing.expect((try iter.next()) == null);
    iter.destroy();
    file.deinit();
    var count: usize = 0;
    for (batches.items) |batch| {
        const storage = batch.result.render_storage;
        try std.testing.expectEqual(@as(u32, 1), batch.result.render.instance_count);
        try std.testing.expectEqual(reference.render_storage.geometry_vertex_counts[0], storage.geometry_vertex_counts[0]);
        const id = storage.entity_express_ids[0];
        try std.testing.expect(id == 100 or id == 4294967396);
        // Compare world-space vertices, topology and materials. Batch-local
        // indices and rebased origins intentionally need not match the snapshot.
        const ref_entity = std.mem.indexOfScalar(u64, reference.render_storage.entity_express_ids, id).?;
        const ref_instance = std.mem.indexOfScalar(u32, reference.render_storage.instance_entity_indices, @intCast(ref_entity)).?;
        const ref_geom = reference.render_storage.instance_geometry_indices[ref_instance];
        for (0..storage.geometry_vertex_counts[0]) |v| {
            const expected = worldVertex(reference, ref_instance, v);
            const actual = worldVertex(batch.result, 0, v);
            for (expected, actual) |want, got| try std.testing.expectApproxEqAbs(want, got, 0.00001);
        }
        const r = reference.render_storage;
        const ref_triangles = r.index_chunks.chunks[r.geometry_index_chunk_indices[ref_geom]][r.geometry_index_offsets[ref_geom]..][0..r.geometry_index_counts[ref_geom]];
        const triangles = storage.index_chunks.chunks[storage.geometry_index_chunk_indices[0]][storage.geometry_index_offsets[0]..][0..storage.geometry_index_counts[0]];
        try std.testing.expectEqual(ref_triangles.len, triangles.len);
        for (ref_triangles, triangles) |want, got| try std.testing.expectEqual(want - r.geometry_vertex_offsets[ref_geom], got - storage.geometry_vertex_offsets[0]);
        const ref_material = r.instance_material_indices[ref_instance];
        const material = storage.instance_material_indices[0];
        try std.testing.expectEqualSlices(f32, r.material_rgba[ref_material * 4 ..][0..4], storage.material_rgba[material * 4 ..][0..4]);
        count += storage.entity_express_ids.len;
    }
    try std.testing.expectEqual(reference.render.entity_count, count);
}

fn worldVertex(result: native.Result, instance: usize, vertex: usize) [3]f64 {
    const s = result.render_storage;
    const geometry = s.instance_geometry_indices[instance];
    const start = (s.geometry_vertex_offsets[geometry] + vertex) * result.render.vertex_stride;
    const xyz = s.vertex_chunks.chunks[s.geometry_vertex_chunk_indices[geometry]][start..][0..3];
    const matrix = s.instance_matrices[instance * 16 ..][0..16];
    var out: [3]f64 = undefined;
    for (0..3) |axis| out[axis] = s.model_origin[axis] + @as(f64, matrix[12 + axis]) +
        @as(f64, matrix[axis]) * xyz[0] + @as(f64, matrix[4 + axis]) * xyz[1] + @as(f64, matrix[8 + axis]) * xyz[2];
    return out;
}
