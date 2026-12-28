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
    representation: @import("geom/representation.zig").Selector = .{},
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
    try options.representation.validate();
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
        if (options.representation.identifier) |name| {
            self.options.representation.identifier = context_alloc.dupe(u8, name) catch |err| return self.classify(err, false);
        }
        errdefer if (self.options.representation.identifier) |name| context_alloc.free(name);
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
        const products_before = self.products;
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
                    .selector = self.options.representation,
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
            // Report everything since the previous returned batch, including
            // skipped empty batches. Only the iterator sees trailing exclusions.
            batch.result.setProducts(self.products.since(products_before));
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
        if (self.options.representation.identifier) |name| self.context_lock.allocator().free(name);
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

const PipeLine = struct {
    alternating: bool = false,
    solid_offset: bool = false,

    fn kilometre(self: PipeLine, row: usize) usize {
        if (!self.alternating) return row;
        return if (row % 2 == 0) row / 2 else 40 - row / 2;
    }

    fn load(self: PipeLine) !IfcFile {
        const a = std.testing.allocator;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll(
            \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
            \\#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);#3=IFCDIRECTION((0.,0.,1.));
            \\#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
            \\#6=IFCUNITASSIGNMENT((#5));#7=IFCPROJECT('p',$,$,$,$,$,$,(#4),#6);
            \\#8=IFCDIRECTION((0.919909908,0.388931671,0.049979169));#9=IFCDIRECTION((0.389418342,-0.921060994,0.));
            \\#10=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,0.1875,0.0375);#11=IFCLOCALPLACEMENT($,#2);
            \\
        );
        for (0..41) |row| {
            const n = 100 + row * 10;
            try w.print("#{d}=IFCCARTESIANPOINT(({d}.,0.,0.));#{d}=IFCAXIS2PLACEMENT3D(#{d},#8,#9);#{d}=IFCLOCALPLACEMENT($,#{d});\n", .{ n, self.kilometre(row) * 1000, n + 1, n, n + 2, n + 1 });
            try w.print("#{d}=IFCEXTRUDEDAREASOLID(#10,#{d},#3,20.);#{d}=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#{d}));#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));\n", .{ n + 3, if (self.solid_offset) n + 1 else 2, n + 4, n + 3, n + 5, n + 4 });
            try w.print("#{d}=IFCPIPESEGMENT('{d}',$,$,$,$,#{d},#{d},$,$);\n", .{ n + 6, row, if (self.solid_offset) 11 else n + 2, n + 5 });
        }
        try w.writeAll("ENDSEC;END-ISO-10303-21;");
        var file = IfcFile.init(a, "pipes.ifc");
        errdefer file.deinit();
        try file.loadFromBytes(out.written());
        return file;
    }
};

test "spatial batches restore a 40 km pipe line once in file order across worker runs" {
    if (!threaded) return error.SkipZigTest;
    const a = std.testing.allocator;
    for ([_]PipeLine{ .{}, .{ .alternating = true }, .{ .solid_offset = true } }) |line| {
        var file = try line.load();
        defer file.deinit();
        // All pipes are translations of this one, prepared in isolation.
        var first = try native.prepare(a, &file, test_flags, .{ .express_ids = &.{106} });
        defer first.render_storage.deinit(a);
        try std.testing.expectEqual(1, first.render.instance_count);
        for ([_]u32{ 1, 4 }) |workers| {
            var records: [41]geom.diagnostics.Record = undefined;
            const it = try Iterator.create(a, &file, test_flags, null, .{ .workers = workers }, null, &records);
            defer it.destroy();
            var row: usize = 0;
            var batches: usize = 0;
            while (try it.next()) |batch| {
                defer batch.destroy();
                const r = batch.result;
                const s = r.render_storage;
                try std.testing.expectEqualSlices(f64, s.model_origin, s.world_from_model[12..15]);
                try std.testing.expectEqual(r.render.instance_count, r.products.with_body);
                try std.testing.expectEqual(0, r.products.left_out);
                for (s.instance_entity_indices, s.instance_geometry_indices, 0..) |entity, g, i| {
                    try std.testing.expectEqual(106 + 10 * row, s.entity_express_ids[entity]);
                    try std.testing.expectEqual(first.render_storage.geometry_vertex_counts[0], s.geometry_vertex_counts[g]);
                    for (0..s.geometry_vertex_counts[g]) |v| {
                        var want = worldVertex(first, 0, v);
                        want[0] += @floatFromInt(line.kilometre(row) * 1000);
                        const got = worldVertex(r, i, v);
                        try std.testing.expect(@import("geom/vec.zig").distance(want, got) <= 0.001);
                    }
                    row += 1;
                }
                // The next product may already have been walked.
                try std.testing.expectEqual(row, it.report.counts.attempted_products);
                try std.testing.expectEqual(row, it.products.emitted);
                batches += 1;
            }
            try std.testing.expectEqual(41, row);
            try std.testing.expectEqual(@as(usize, if (line.alternating) 34 else 6), batches);
            try std.testing.expect((try it.next()) == null);
        }
    }
}

test "spatial batches hold mapped meshes through final checks and respect strict and world modes" {
    if (!threaded) return error.SkipZigTest;
    const a = std.testing.allocator;
    const source = try std.mem.replaceOwned(u8, a, @embedFile("testing/geometry.ifc.txt"), "1002000.", "41002000.");
    defer a.free(source);
    var file = IfcFile.init(a, "");
    defer file.deinit();
    try file.loadFromBytes(source);
    const ids = [_]u64{ 4294967396, 100, 100 };
    for ([_]usize{ 0, 1024 * 1024 }) |cache| {
        const options = Options{ .cache_limit_bytes = cache, .target_bytes = 64 * 1024, .output_limit_bytes = 256 * 1024 };
        const it = try Iterator.create(a, &file, test_flags, &ids, options, null, &.{});
        defer it.destroy();
        for ([_]u64{ 100, 4294967396 }, 0..) |id, i| {
            const b = (try it.next()).?;
            defer b.destroy();
            try std.testing.expectEqualSlices(u64, &.{id}, b.result.render_storage.entity_express_ids);
            try std.testing.expectApproxEqAbs(@as(f64, if (i == 0) 1000 else 41002), b.result.render_storage.model_origin[0], 1e-6);
            try std.testing.expectEqual(i + 1, it.report.counts.attempted_products);
        }
        try std.testing.expect((try it.next()) == null);
        try std.testing.expect(it.memory().output_peak_bytes <= options.output_limit_bytes);
        try std.testing.expect(it.memory().context_peak_bytes <= options.context_limit_bytes);
        try std.testing.expectEqual(0, it.memory().consumer_pinned_bytes);
    }

    // Strict and explicit world retain their byte-only boundaries.
    for ([_]bool{ false, true }) |strict| {
        const flags = if (strict) test_flags else test_flags & ~prepared.prepare_flag_coordinate_to_origin;
        const it = try Iterator.create(a, &file, flags, null, .{ .mode = if (strict) .strict else .best_effort }, null, &.{});
        defer it.destroy();
        if (strict) {
            try std.testing.expectError(error.IncompleteGeometry, it.next());
        } else {
            const b = (try it.next()).?;
            defer b.destroy();
            try std.testing.expectEqual(0, b.result.render_storage.model_origin[0]);
            try std.testing.expect((try it.next()) == null);
        }
        try std.testing.expectEqual(2, it.report.counts.attempted_products);
    }
}

test "spatial batches release pending products on early close or cancellation" {
    if (!threaded) return error.SkipZigTest;
    const a = std.testing.allocator;
    var file = try (PipeLine{ .alternating = true }).load();
    defer file.deinit();
    for ([_]u32{ 1, 4 }) |workers| for ([_]bool{ false, true }) |cancel| {
        var token = std.atomic.Value(u32).init(0);
        const it = try Iterator.create(a, &file, test_flags, null, .{ .workers = workers }, &token, &.{});
        const first = (try it.next()).?;
        defer first.destroy();
        {
            defer it.destroy();
            try std.testing.expectEqual(1, it.products.emitted);
            if (cancel) {
                token.store(1, .release);
                try std.testing.expectError(error.Cancelled, it.next());
                try std.testing.expectError(error.IteratorFailed, it.next());
                try std.testing.expectEqual(1, it.report.counts.attempted_products);
            }
        }
        try std.testing.expectEqualSlices(u64, &.{106}, first.result.render_storage.entity_express_ids);
    };
}

test "spatial batches keep oversized products whole and subtract openings on the pending host" {
    if (!threaded) return error.SkipZigTest;
    const a = std.testing.allocator;
    var file = IfcFile.init(a, "");
    defer file.deinit();
    try file.loadFromBytes(
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCDIRECTION((0.,0.,1.));#2=IFCCARTESIANPOINT((0.,0.,0.));#3=IFCAXIS2PLACEMENT3D(#2,$,$);
        \\#4=IFCCARTESIANPOINT((10000.,0.,0.));#5=IFCAXIS2PLACEMENT3D(#4,$,$);#6=IFCLOCALPLACEMENT($,#5);
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,0.25);#11=IFCEXTRUDEDAREASOLID(#10,#3,#1,3.);#12=IFCEXTRUDEDAREASOLID(#10,#5,#1,3.);
        \\#13=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#11,#12));#14=IFCPRODUCTDEFINITIONSHAPE($,$,(#13));
        \\#15=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#11));#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
        \\#20=IFCWALL('wide',$,$,$,$,$,#14,$,$);#21=IFCWALL('host',$,$,$,$,#6,#16,$,$);
        \\#30=IFCCARTESIANPOINT((0.,0.,0.5));#31=IFCAXIS2PLACEMENT3D(#30,$,$);#32=IFCLOCALPLACEMENT(#6,#31);
        \\#40=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.5);#41=IFCEXTRUDEDAREASOLID(#40,$,#1,2.);
        \\#42=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#41));#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));
        \\#50=IFCOPENINGELEMENT('opening',$,$,$,$,#32,#43,$,$);#60=IFCRELVOIDSELEMENT('cut',$,$,$,#21,#50);
        \\ENDSEC;END-ISO-10303-21;
    );
    const flags = test_flags | prepared.prepare_flag_subtract_openings;
    const it = try Iterator.create(a, &file, flags, &.{ 21, 20 }, .{}, null, &.{});
    defer it.destroy();
    const wide = (try it.next()).?;
    defer wide.destroy();
    try std.testing.expectEqual(2, wide.result.render.instance_count);
    try std.testing.expectEqualSlices(u64, &.{20}, wide.result.render_storage.entity_express_ids);
    const host = (try it.next()).?;
    defer host.destroy();
    try std.testing.expectEqualSlices(u64, &.{21}, host.result.render_storage.entity_express_ids);
    try std.testing.expectEqual(0, it.products.opening_fallbacks);
    try std.testing.expect(host.result.render_storage.geometry_index_counts[0] > wide.result.render_storage.geometry_index_counts[0]);
    try std.testing.expect((try it.next()) == null);
}
