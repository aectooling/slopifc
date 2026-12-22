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
    output.* = create(file, options, limits) catch |err| return fail(err);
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
    handle.iterator = try batches.Iterator.createWithQuality(allocator, try c.geometryOf(source), request.flags, request.express_ids, .{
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
    output.* = self.iterator.next() catch |err| return fail(err);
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

test "a value geometry cannot read fails every kind of call and is named" {
    const analytic = @import("analytic/native.zig");
    const clash = @import("native_clash.zig");
    const expectEqual = std.testing.expectEqual;
    for ([_][3][]const u8{
        .{ "", "", "" },
        .{ "#1: ", "(5.,6.,7.)", "(5.,6.0.0,7.)" },
        .{ "#102: ", "(2.,2.,0.)", "(2.,2.x,0.)" },
        .{ "#201: ", "#201=IFCPOLYLOOP((#104", "#201=IFCPOLYLOOP((#10x4" },
        .{ "#400: ", "#400=IFCFACE((#300", "#400=IFCFACE((#30 0" },
        .{ "#300: ", "#200,.T.", "#200,.T" },
        .{ "#61: ", "(1,4,3)", "(1,4 3)" },
        .{ "#60: ", ",(0.,2.,2.)", ",(0.,2.,2.2.)" },
        .{ "#71: ", "((5,6", "((5,6x" },
        .{ "#1: ", "(5.,6.,7.)", "(5.,6.,99999999999999999999)" },
        .{ "#1: ", "(5.,6.,7.))", "(5.,6.,7.)) 8" },
        .{ "#90: ", "'wall'", "'wall' 'two'" },
    }, 0..) |case, i| {
        var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer source.deinit();
        try writeDamaged(&source.writer, case[1], case[2]);
        const file = c.slopifc_open_bytes(source.written().ptr, source.written().len) orelse return error.OpenFailed;
        defer c.slopifc_close(file);
        const status: u32 = if (i == 0) 0 else 3;
        const Check = struct {
            fn named(prefix: []const u8, expected: u32, actual: u32) !void {
                try expectEqual(expected, actual);
                if (!std.mem.startsWith(u8, std.mem.span(c.slopifc_last_error()), prefix)) return error.RecordNotNamed;
            }
        };
        for ([_]u32{ 1, 8 }) |workers| for ([_]u32{ 0, 1 }) |mode| {
            const options: abi.Options = .{ .flags = 0x188, .workers = workers, .mode = mode, .diagnostic_capacity = mode * 8 };
            var result: ?*geometry.Result = null;
            var report: ?*reports.Owned = null;
            try Check.named(case[0], status, abi.slopifc_native_geometry_prepare(file, &options, null, &result, &report));
            defer abi.slopifc_geometry_close(result);
            defer abi.slopifc_native_geometry_report_close(report);
            try expectEqual(mode == 1, report != null);
            if (i == 0) {
                const view = abi.slopifc_geometry_descriptor(result).?;
                try expectEqual(@as(u64, 3), view.products_emitted);
                const counts: [*]const u32 = @ptrCast(@alignCast(view.geometry_index_counts.ptr.?));
                for (counts[0..@intCast(view.geometry_index_counts.len)]) |count| try expectEqual(36, count);
            } else if (report) |r| try expectEqual(reports.diagnostics.Reason.invalid_geometry, r.report.failure.?);
            var handle: ?*Handle = null;
            try Check.named(case[0], status, slopifc_native_geometry_iterator_create(file, &options, null, &handle));
            slopifc_native_geometry_iterator_close(handle);
        };
        var context: ?*analytic.Context = null;
        try Check.named(case[0], status, analytic.slopifc_analytic_context_create(file, &context));
        analytic.slopifc_analytic_context_close(context);

        // Clash reads the names and relations of the products from the file.
        const other = c.slopifc_open_bytes(@embedFile("testing/unreadable-values.ifc.txt"), @embedFile("testing/unreadable-values.ifc.txt").len).?;
        defer c.slopifc_close(other);
        var drawn: ?*geometry.Result = null;
        try expectEqual(0, abi.slopifc_native_geometry_prepare(other, &.{ .flags = 0x188 }, null, &drawn, null));
        defer abi.slopifc_geometry_close(drawn);
        var clashes: ?*clash.Report = null;
        try Check.named(case[0], status, clash.slopifc_native_clash_detect(file, drawn, null, null, &clashes));
        clash.slopifc_native_clash_report_close(clashes);
    }
}
