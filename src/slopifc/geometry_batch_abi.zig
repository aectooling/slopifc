//! Additive native batch API, also exported by the Python library.
const std = @import("std");
const c = @import("c_abi.zig");
const batches = @import("geometry_batches.zig");
const geometry = @import("native_geometry.zig");
const reports = @import("geometry_report.zig");
const abi = @import("geometry_abi.zig");
const quality_abi = @import("curve_quality_abi.zig");
const fail = abi.fail;
const success = abi.success;
const File = @import("native_file.zig").NativeFile;
const allocator = std.heap.c_allocator;

pub const Limits = extern struct {
    abi_version: u32 = 2,
    descriptor_size: u32 = @sizeOf(Limits),
    target_bytes: u64 = 8 * 1024 * 1024,
    output_limit_bytes: u64 = 64 * 1024 * 1024,
    scratch_limit_bytes: u64 = 96 * 1024 * 1024,
    context_limit_bytes: u64 = 160 * 1024 * 1024,
    cache_limit_bytes: u64 = 64 * 1024 * 1024,
};
pub const Memory = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Memory),
    output_peak_bytes: u64 = 0,
    scratch_bytes: u64 = 0,
    scratch_peak_bytes: u64 = 0,
    context_bytes: u64 = 0,
    context_peak_bytes: u64 = 0,
    cache_bytes: u64 = 0,
    consumer_pinned_bytes: u64 = 0,
    consumer_pinned_peak_bytes: u64 = 0,
    control_bytes: u64 = 0,
};
/// Running totals over the products walked so far, including any left out after
/// the last batch, which no batch descriptor can carry.
pub const Products = extern struct {
    with_body: u64 = 0,
    emitted: u64 = 0,
    left_out: u64 = 0,
};
pub const Handle = struct {
    iterator: *batches.Iterator,
    details: []reports.diagnostics.Record,
    cancellation: std.atomic.Value(u32) = .init(0),
};

/// Diagnostics off means best effort: an iterator always keeps its counters.
/// Everything the options point at is copied.
pub export fn slopifc_native_geometry_iterator_create(file: ?*File, options: ?*const abi.Options, limits: ?*const Limits, out: ?*?*Handle) u32 {
    const output = out orelse return fail(error.InvalidOptions);
    output.* = null;
    output.* = create(file, options, limits) catch |err| {
        if (err == error.UnsupportedSchema) return abi.failSchema(file);
        return fail(err);
    };
    return success();
}

fn create(file: ?*File, options: ?*const abi.Options, limits: ?*const Limits) !*Handle {
    const source = file orelse return error.InvalidOptions;
    const request = try abi.decode(options);
    const bounds = if (limits) |p| p.* else Limits{};
    // Batches cannot share meshes: each must be complete on its own.
    if (bounds.abi_version != 2 or bounds.descriptor_size != @sizeOf(Limits) or request.execution.instancing) return error.InvalidOptions;
    const handle = try allocator.create(Handle);
    errdefer allocator.destroy(handle);
    const details = try allocator.alloc(reports.diagnostics.Record, request.diagnostic_capacity);
    errdefer allocator.free(details);
    handle.* = .{ .iterator = undefined, .details = details };
    handle.iterator = try batches.Iterator.createWithQuality(allocator, try c.geometryOf(source, request.mode != .strict), request.flags, request.express_ids, .{
        .representation = request.representation,
        .target_bytes = @intCast(bounds.target_bytes),
        .output_limit_bytes = @intCast(bounds.output_limit_bytes),
        .scratch_limit_bytes = @intCast(bounds.scratch_limit_bytes),
        .context_limit_bytes = @intCast(bounds.context_limit_bytes),
        .cache_limit_bytes = @intCast(bounds.cache_limit_bytes),
        .mode = request.mode orelse .best_effort,
        .workers = request.execution.workers,
    }, &handle.cancellation, details, request.quality);
    return handle;
}

pub export fn slopifc_native_geometry_iterator_next(handle: ?*Handle, out: ?*?*batches.Batch) u32 {
    const output = out orelse return fail(error.InvalidOptions);
    output.* = null;
    const self = handle orelse return fail(error.InvalidOptions);
    output.* = self.iterator.next() catch |err| return abi.failBatch(err, &self.iterator.report);
    return success();
}
pub export fn slopifc_native_geometry_iterator_cancel(handle: ?*Handle) void {
    if (handle) |self| self.cancellation.store(1, .release);
}
pub export fn slopifc_native_geometry_iterator_close(handle: ?*Handle) void {
    if (handle) |self| {
        self.iterator.destroy();
        allocator.free(self.details);
        allocator.destroy(self);
    }
}
pub export fn slopifc_native_geometry_iterator_memory(handle: ?*const Handle, out: ?*Memory) u32 {
    const output = out orelse return fail(error.InvalidOptions);
    output.* = .{};
    const self = handle orelse return fail(error.InvalidOptions);
    const memory = self.iterator.memory();
    inline for (@typeInfo(batches.Memory).@"struct".field_names) |field_name| @field(output, field_name) = @field(memory, field_name);
    output.control_bytes += @sizeOf(Handle) + self.details.len * @sizeOf(reports.diagnostics.Record);
    return success();
}
pub export fn slopifc_native_geometry_iterator_opening_fallbacks(handle: ?*const Handle) u64 {
    return if (handle) |self| self.iterator.products.opening_fallbacks else 0;
}
pub export fn slopifc_native_geometry_iterator_products(handle: ?*const Handle, out: ?*Products) u32 {
    const output = out orelse return fail(error.InvalidOptions);
    output.* = .{};
    const self = handle orelse return fail(error.InvalidOptions);
    const products = self.iterator.products;
    output.* = .{ .with_body = products.with_body, .emitted = products.emitted, .left_out = products.left_out };
    return success();
}
/// Owned immutable snapshot. Later pulls cannot invalidate its JSON or records.
pub export fn slopifc_native_geometry_iterator_report(handle: ?*const Handle, out: ?*?*reports.Owned) u32 {
    const output = out orelse return fail(error.InvalidOptions);
    output.* = null;
    const self = handle orelse return fail(error.InvalidOptions);
    const report = &self.iterator.report;
    const owned = reports.Owned.create(allocator, report.mode, report.stored_count) catch |err| return fail(err);
    const records = owned.report.records;
    @memcpy(records, report.details());
    owned.report = report.*;
    owned.report.records = records;
    output.* = owned;
    return success();
}
pub export fn slopifc_native_geometry_batch_opening_fallbacks(batch: ?*const batches.Batch) u64 {
    return if (batch) |self| self.result.products.opening_fallbacks else 0;
}
pub export fn slopifc_native_geometry_batch_descriptor(batch: ?*const batches.Batch) ?*const geometry.RenderDescriptor {
    return if (batch) |self| &self.result.render else null;
}
pub export fn slopifc_native_geometry_batch_close(batch: ?*batches.Batch) void {
    if (batch) |self| self.destroy();
}

comptime {
    std.debug.assert(@sizeOf(Limits) == 48);
    std.debug.assert(@sizeOf(Memory) == 80);
}

test "batch ABI owns results and report snapshots independently of its borrowed file" {
    const source = @embedFile("testing/geometry.ifc.txt");
    const file = c.slopifc_open_bytes(source.ptr, source.len).?;
    var stream: ?*Handle = null;
    const limits = Limits{ .target_bytes = 1 };
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_create(file, &.{ .flags = 8 | 64 | 128 | 256 }, &limits, &stream));
    var first: ?*batches.Batch = null;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_next(stream, &first));
    defer slopifc_native_geometry_batch_close(first);
    var report: ?*reports.Owned = null;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_report(stream, &report));
    defer report.?.destroy();
    try std.testing.expectEqual(@as(u64, 1), report.?.report.counts.attempted_products);
    var memory: Memory = .{};
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_memory(stream, &memory));
    try std.testing.expectEqual(first.?.retainedBytes(), memory.consumer_pinned_bytes);
    slopifc_native_geometry_iterator_cancel(stream);
    var next: ?*batches.Batch = first;
    try std.testing.expectEqual(@as(u32, 7), slopifc_native_geometry_iterator_next(stream, &next));
    try std.testing.expect(next == null);
    try std.testing.expectEqual(@as(u32, 8), slopifc_native_geometry_iterator_next(stream, &next));
    try std.testing.expect(report.?.report.failure == null);
    slopifc_native_geometry_iterator_close(stream);
    c.slopifc_close(file);
    try std.testing.expectEqual(@as(u32, 1), slopifc_native_geometry_batch_descriptor(first).?.entity_count);
    _ = try report.?.json();
    try std.testing.expectEqual(@as(u32, 1), slopifc_native_geometry_iterator_create(null, &.{ .flags = 8 }, null, &stream));
    try std.testing.expect(stream == null);
    slopifc_native_geometry_iterator_close(null);
    slopifc_native_geometry_batch_close(null);
}

test "batch curve quality is copied once and segment cap failure excludes or rejects" {
    const source = @embedFile("testing/curve-quality.ifc.txt");
    const file = c.slopifc_open_bytes(source.ptr, source.len).?;
    defer c.slopifc_close(file);
    var quality: quality_abi.Options = .{ .chord_error_metres = 0.01, .max_angle_radians = 0.5 };
    var stream: ?*Handle = null;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_create(file, &.{ .flags = 8, .curve_quality = &quality }, null, &stream));
    quality.max_segments = 3;
    var batch: ?*batches.Batch = null;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_next(stream, &batch));
    try std.testing.expectEqual(@as(u32, 1), batch.?.result.render.instance_count);
    slopifc_native_geometry_batch_close(batch);
    slopifc_native_geometry_iterator_close(stream);
    // Best effort excludes the capped product and reports the limit.
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_create(file, &.{ .flags = 8, .curve_quality = &quality }, null, &stream));
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_next(stream, &batch));
    try std.testing.expect(batch == null);
    try std.testing.expect(stream.?.iterator.report.failure == null);
    try std.testing.expectEqual(@as(u64, 1), stream.?.iterator.report.counts.reasons[@backingInt(reports.diagnostics.Reason.resource_limit)]);
    // No batch carries this product, so only the running totals can.
    var products: Products = .{};
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_products(stream, &products));
    try std.testing.expectEqual(Products{ .with_body = 1, .left_out = 1 }, products);
    slopifc_native_geometry_iterator_close(stream);
    // Strict rejects it terminally.
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_create(file, &.{ .flags = 8, .mode = 2, .curve_quality = &quality }, null, &stream));
    defer slopifc_native_geometry_iterator_close(stream);
    try std.testing.expectEqual(@as(u32, 8), slopifc_native_geometry_iterator_next(stream, &batch));
    try std.testing.expect(batch == null);
    try std.testing.expectEqual(reports.diagnostics.Reason.resource_limit, stream.?.iterator.report.failure.?);
    try std.testing.expectEqual(@as(u32, 8), slopifc_native_geometry_iterator_next(stream, &batch));
}

/// A wall at (5,6,7) whose body is a B-rep, a triangulated or a polygonal face
/// set, with `from` replaced by `to`.
fn writeDamaged(w: *std.Io.Writer, from: []const u8, to: []const u8) !void {
    const body = @embedFile("testing/unreadable-values.ifc.txt");
    const at = std.mem.indexOf(u8, body, from) orelse return error.NothingReplaced;
    try w.print("{s}{s}{s}", .{ body[0..at], to, body[at + from.len ..] });
}

const Prepared = struct {
    result: ?*geometry.Result = null,
    report: ?*reports.Owned = null,
    status: u32,

    fn of(file: *File, options: abi.Options) Prepared {
        var self: Prepared = .{ .status = undefined };
        self.status = abi.slopifc_native_geometry_prepare(file, &options, null, &self.result, &self.report);
        return self;
    }
    fn close(self: Prepared) void {
        abi.slopifc_geometry_close(self.result);
        abi.slopifc_native_geometry_report_close(self.report);
    }
};

/// Everything a caller reads of two results is the same, byte for byte.
fn expectSameResult(expected: *const geometry.Result, actual: *const geometry.Result) !void {
    inline for (@typeInfo(@TypeOf(expected.render_storage)).@"struct".field_names) |name| {
        const a = @field(expected.render_storage, name);
        const b = @field(actual.render_storage, name);
        if (@typeInfo(@TypeOf(a)) == .pointer) {
            errdefer std.debug.print("in {s}\n", .{name});
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
        }
    }
    for ([_]geometry.Span{ expected.render.vertex_chunks, expected.render.index_chunks }, [_]geometry.Span{ actual.render.vertex_chunks, actual.render.index_chunks }) |a, b| {
        try std.testing.expectEqual(a.len, b.len);
        if (a.len == 0) continue;
        const left: [*]const geometry.Span = @ptrCast(@alignCast(a.ptr.?));
        const right: [*]const geometry.Span = @ptrCast(@alignCast(b.ptr.?));
        for (left[0..@intCast(a.len)], right[0..@intCast(b.len)]) |x, y| {
            const words: [2][*]const u32 = .{ @ptrCast(@alignCast(x.ptr.?)), @ptrCast(@alignCast(y.ptr.?)) };
            try std.testing.expectEqualSlices(u32, words[0][0..@intCast(x.len)], words[1][0..@intCast(y.len)]);
        }
    }
}

test "only products that need an unreadable record are left out, and it is named" {
    const analytic = @import("analytic/native.zig");
    const clash = @import("native_clash.zig");
    const expectEqual = std.testing.expectEqual;
    const all = [_]u64{ 90, 91, 92, 93, 94, 95 };
    const whole = @embedFile("testing/unreadable-values.ifc.txt");
    const repaired = c.slopifc_open_bytes(whole, whole.len).?;
    defer c.slopifc_close(repaired);
    for ([_]struct { u64, []const u8, []const u8, []const u64 }{
        .{ 0, "", "", &.{} },
        .{ 1, "(5.,6.,7.)", "(5.,6.0.0,7.)", &.{ 90, 91, 92, 94, 95 } },
        .{ 1, "(5.,6.,7.)", "(5.,6.,99999999999999999999)", &.{ 90, 91, 92, 94, 95 } },
        .{ 1, "(5.,6.,7.))", "(5.,6.,7.)) 8", &.{ 90, 91, 92, 94, 95 } },
        .{ 20, "(30.,0.,0.)", "(nan,0.,0.)", &.{ 93, 94 } },
        .{ 2, "#2=IFCAXIS2PLACEMENT3D(#1,$,$)", "#2=IFCAXIS2PLACEMENT3D(#1,$,-1.#IND)", &.{ 90, 91, 92, 94, 95 } },
        .{ 102, "(2.,2.,0.)", "(2.,2.x,0.)", &.{90} },
        .{ 201, "#201=IFCPOLYLOOP((#104", "#201=IFCPOLYLOOP((#10x4", &.{90} },
        .{ 400, "#400=IFCFACE((#300", "#400=IFCFACE((#30 0", &.{90} },
        .{ 300, "#200,.T.", "#200,.T", &.{90} },
        .{ 61, "(1,4,3)", "(1,4 3)", &.{91} },
        .{ 60, ",(0.,2.,2.)", ",(0.,2.,2.2.)", &.{ 91, 92, 93, 94 } },
        .{ 71, "((5,6", "((5,6x", &.{ 92, 93, 94 } },
        .{ 90, "'wall'", "'wall' 'two'", &.{90} },
        .{ 32, "3.25", "3.3.3", &.{95} },
        // Its cut is unknown, so the wall is not shown whole. Any wall may be
        // meant when the reference to it is damaged.
        .{ 97, "'cuts'", "'cuts' 7", &.{95} },
        .{ 97, "$,#95,#96", "$,nan,#96", &all },
        .{ 97, "$,#95,#96", "$,#9x5,#96", &all },
        // A comment is no string, and what it names is not needed.
        .{ 20, "(30.,0.,0.));\n#21=IFCAXIS2PLACEMENT3D(#20", "(nan,0.,0.));\n#21=IFCAXIS2PLACEMENT3D(/* it's */#20", &.{ 93, 94 } },
        .{ 61, "(4,5,8)),$);\n#70=IFCINDEXEDPOLYGONALFACE((", "(4,5 8)),$);\n#70=IFCINDEXEDPOLYGONALFACE(/* #61 */(", &.{91} },
        .{ 5, ".LENGTHUNIT.,$", ".LENGTHUNIT.,$ 1", &all },
        .{ 4, "'POUND'", "'POUND' 1", &all },
        .{ 7, "'x',$", "'x',nan", &all },
        .{ 9, "1.E-05", "1.E-05.", &all },
        // No shape and no place needs these.
        .{ 13, "0.454", "0.4.54", &.{} },
        .{ 41, "0.25,0.5", "0.25,nan", &.{} },
        // The wall stays as with any opening that cannot be cut.
        .{ 35, "9.75", "9.7.5", &.{} },
    }) |case| {
        const record, const from, const to, const lost = case;
        errdefer std.debug.print("with {s}\n", .{to});
        var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer source.deinit();
        try writeDamaged(&source.writer, from, to);
        const file = c.slopifc_open_bytes(source.written().ptr, source.written().len) orelse return error.OpenFailed;
        defer c.slopifc_close(file);

        const uncut = record == 35;
        const flags: u32 = 0x1a8;
        var kept: std.ArrayList(u64) = .empty;
        defer kept.deinit(std.testing.allocator);
        for (all) |id| if (std.mem.indexOfScalar(u64, lost, id) == null) try kept.append(std.testing.allocator, id);
        const selection: abi.Options = .{ .flags = if (uncut) flags & ~@as(u32, 0x20) else flags, .workers = 1, .selected = 1, .express_ids = kept.items.ptr, .express_id_count = kept.items.len };
        const expected = Prepared.of(repaired, selection);
        defer expected.close();
        try expectEqual(0, expected.status);

        for ([_]u32{ 1, 8 }) |workers| {
            const best: abi.Options = .{ .flags = flags, .workers = workers, .mode = 1, .diagnostic_capacity = 32 };
            const actual = Prepared.of(file, best);
            defer actual.close();
            try expectEqual(0, actual.status);
            try expectSameResult(expected.result.?, actual.result.?);
            try expectEqual(@as(u64, lost.len), actual.result.?.render.products_left_out);
            try expectNamed(&actual.report.?.report, record, lost, uncut);

            // Diagnostics off is best effort here.
            for ([_]u32{ 0, 1 }) |mode| {
                var options = best;
                options.mode = mode;
                options.diagnostic_capacity = mode * 32;
                var handles: [2]?*Handle = @splat(null);
                defer for (handles) |handle| slopifc_native_geometry_iterator_close(handle);
                try expectEqual(0, slopifc_native_geometry_iterator_create(repaired, &selection, &.{ .target_bytes = 1 }, &handles[0]));
                try expectEqual(0, slopifc_native_geometry_iterator_create(file, &options, &.{ .target_bytes = 1 }, &handles[1]));
                while (true) {
                    var pair: [2]?*batches.Batch = @splat(null);
                    defer for (pair) |batch| slopifc_native_geometry_batch_close(batch);
                    for (handles, &pair) |handle, *batch| try expectEqual(0, slopifc_native_geometry_iterator_next(handle, batch));
                    try expectEqual(pair[0] == null, pair[1] == null);
                    try expectSameResult(&(pair[0] orelse break).result, &pair[1].?.result);
                }
                try expectEqual(@as(u64, lost.len), handles[1].?.iterator.products.left_out);
                if (mode == 1) try expectNamed(&handles[1].?.iterator.report, record, lost, uncut);
            }

            // What cannot say what it left out fails.
            var buffer: [16]u8 = undefined;
            const name = if (record == 0) "" else try std.fmt.bufPrint(&buffer, "#{d}: ", .{record});
            const status: u32 = if (record == 0) 0 else 3;
            for ([_]u32{ 0, 2 }) |mode| {
                const strict = Prepared.of(file, .{ .flags = flags, .workers = workers, .mode = mode });
                defer strict.close();
                try expectFailure(name, status, strict.status);
                if (strict.report) |r| try expectEqual(record != 0, r.report.failure != null);
            }
            var handle: ?*Handle = null;
            try expectFailure(name, status, slopifc_native_geometry_iterator_create(file, &.{ .flags = flags, .workers = workers, .mode = 2 }, null, &handle));
            slopifc_native_geometry_iterator_close(handle);
            var context: ?*analytic.Context = null;
            try expectFailure(name, status, analytic.slopifc_analytic_context_create(file, &context));
            analytic.slopifc_analytic_context_close(context);
            // Clash reads the names and relations of the products from the file.
            var clashes: ?*clash.Report = null;
            try expectFailure(name, status, clash.slopifc_native_clash_detect(file, expected.result, null, null, &clashes));
            clash.slopifc_native_clash_report_close(clashes);
        }
    }
}

test "parts are left out when an opening of a whole above them is unknown" {
    // #95 has an opening; #112 is a layer of its part #111, which has no shape.
    const parts =
        \\#97=IFCRELVOIDSELEMENT('0123456789012345678907',$,'cuts',$,#95,#96);
        \\#111=IFCBUILDINGELEMENTPART('0123456789012345678911',$,'group',$,$,#3,$,$,$);
        \\#112=IFCBUILDINGELEMENTPART('0123456789012345678912',$,'layer',$,$,#3,#30,$,$);
        \\#113=IFCRELAGGREGATES('0123456789012345678913',$,'layers',$,#111,(#112));
        \\#114=IFCRELAGGREGATES('0123456789012345678914',$,'groups',$,#95,(#111));
    ;
    var whole: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer whole.deinit();
    try writeDamaged(&whole.writer, "#97=IFCRELVOIDSELEMENT('0123456789012345678907',$,'cuts',$,#95,#96);", parts);
    const all = [_]u64{ 90, 91, 92, 93, 94, 95, 112 };
    for ([_]struct { u64, []const u8, []const u8, []const u64 }{
        .{ 0, "", "", &.{} },
        .{ 97, "'cuts'", "'cuts' 7", &.{ 95, 112 } },
        .{ 114, "'groups'", "'groups' 7", &.{112} },
        .{ 113, "'layers'", "'layers' 7", &.{112} },
        .{ 114, "(#111)", "(#111 7)", &all },
    }) |case| {
        const record, const from, const to, const lost = case;
        errdefer std.debug.print("with {s}\n", .{to});
        const at = std.mem.indexOf(u8, whole.written(), from).?;
        const bytes = try std.mem.concat(std.testing.allocator, u8, &.{ whole.written()[0..at], to, whole.written()[at + from.len ..] });
        defer std.testing.allocator.free(bytes);
        const file = c.slopifc_open_bytes(bytes.ptr, bytes.len) orelse return error.OpenFailed;
        defer c.slopifc_close(file);
        for ([_]u32{ 1, 8 }) |workers| {
            const actual = Prepared.of(file, .{ .flags = 0x1a8, .workers = workers, .mode = 1, .diagnostic_capacity = 32 });
            defer actual.close();
            try std.testing.expectEqual(0, actual.status);
            try std.testing.expectEqual(@as(u64, all.len), actual.result.?.render.products_with_body);
            try std.testing.expectEqual(@as(u64, lost.len), actual.result.?.render.products_left_out);
            try expectNamed(&actual.report.?.report, record, lost, false);
        }
    }
}

test "a product is not left out for what only another one reaches through it" {
    // The placement of #90 is the wall #91, whose owner history cannot be read.
    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    try writeDamaged(&source.writer, "#90=IFCWALL('0123456789012345678900',$,'wall',$,$,#3,", "#98=IFCOWNERHISTORY(nan);\n#90=IFCWALL('0123456789012345678900',$,'wall',$,$,#91,");
    const owner = std.mem.indexOf(u8, source.written(), "#91=IFCWALL('0123456789012345678901',$").?;
    const bytes = try std.mem.replaceOwned(u8, std.testing.allocator, source.written()[owner..], "678901',$", "678901',#98");
    defer std.testing.allocator.free(bytes);
    const text = try std.mem.concat(std.testing.allocator, u8, &.{ source.written()[0..owner], bytes });
    defer std.testing.allocator.free(text);
    const file = c.slopifc_open_bytes(text.ptr, text.len) orelse return error.OpenFailed;
    defer c.slopifc_close(file);
    for ([_]u32{ 1, 8 }) |workers| {
        const actual = Prepared.of(file, .{ .flags = 0x1a8, .workers = workers, .mode = 1, .diagnostic_capacity = 32 });
        defer actual.close();
        try std.testing.expectEqual(0, actual.status);
        try expectNamed(&actual.report.?.report, 98, &.{90}, false);
    }
}

fn expectFailure(prefix: []const u8, expected: u32, actual: u32) !void {
    try std.testing.expectEqual(expected, actual);
    if (!std.mem.startsWith(u8, std.mem.span(c.slopifc_last_error()), prefix)) return error.RecordNotNamed;
}

fn expectNamed(report: *const reports.diagnostics.Report, record: u64, lost: []const u64, uncut: bool) !void {
    try std.testing.expectEqual(null, report.failure);
    try std.testing.expectEqual(lost.len, report.counts.products[@backingInt(reports.diagnostics.Outcome.failed)]);
    var named: usize = 0;
    for (report.details()) |detail| {
        if (detail.detail != .invalid_attribute or detail.sub_id != record) continue;
        if (uncut) {
            try std.testing.expectEqual(95, detail.product_id);
            try std.testing.expectEqual(.opening_fallback, detail.reason);
        } else {
            try std.testing.expectEqual(lost[named], detail.product_id);
            try std.testing.expectEqual(.invalid_geometry, detail.reason);
        }
        named += 1;
    }
    try std.testing.expectEqual(if (uncut) 1 else lost.len, named);
}

test "batch creation copies the borrowed representation name (#267)" {
    const src = @embedFile("testing/clearance.ifc.txt");
    const file = c.slopifc_open_bytes(src.ptr, src.len).?;
    defer c.slopifc_close(file);
    var name = "Clearance".*;
    const options = abi.OptionsV2{
        .base = .{ .abi_version = 2, .descriptor_size = @sizeOf(abi.OptionsV2), .flags = 8 },
        .selector_flags = 1,
        .identifier = &name,
        .identifier_len = name.len,
    };
    var stream: ?*Handle = null;
    try std.testing.expectEqual(0, slopifc_native_geometry_iterator_create(file, &options.base, null, &stream));
    defer slopifc_native_geometry_iterator_close(stream);
    @memset(&name, 'x');
    var batch: ?*batches.Batch = null;
    try std.testing.expectEqual(0, slopifc_native_geometry_iterator_next(stream, &batch));
    defer slopifc_native_geometry_batch_close(batch);
    try std.testing.expectEqualSlices(u64, &.{18}, batch.?.result.render_storage.entity_express_ids);
    try std.testing.expectEqualSlices(u64, &.{15}, batch.?.result.render_storage.geometry_representation_item_ids);
}
