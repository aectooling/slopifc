//! Additive native batch API, also exported by the Python library.
const std = @import("std");
const c = @import("c_abi.zig");
const batches = @import("geometry_batches.zig");
const geometry = @import("native_geometry.zig");
const reports = @import("geometry_report.zig");
const quality_abi = @import("curve_quality_abi.zig");
const File = @import("parser/ifc_file.zig").IfcFile;
const allocator = std.heap.c_allocator;

pub const Options = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Options),
    mode: u32 = 1,
    reserved: u32 = 0,
    target_bytes: u64 = 8 * 1024 * 1024,
    output_limit_bytes: u64 = 64 * 1024 * 1024,
    scratch_limit_bytes: u64 = 96 * 1024 * 1024,
    context_limit_bytes: u64 = 160 * 1024 * 1024,
    cache_limit_bytes: u64 = 64 * 1024 * 1024,
    diagnostic_capacity: u64 = 0,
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
pub const Handle = struct {
    iterator: *batches.Iterator,
    details: []reports.diagnostics.Record,
    cancellation: std.atomic.Value(u32) = .init(0),
};

fn fail(err: anyerror) u32 {
    c.setLastError("{s}", .{@errorName(err)});
    return switch (err) {
        error.InvalidOptions => 1,
        error.UnsupportedSchema, error.Parse => 3,
        error.OutOfMemory => 5,
        error.Cancelled => 7,
        error.IncompleteGeometry => 9,
        else => 8,
    };
}
fn success() u32 {
    c.setLastError("", .{});
    return 0;
}

pub export fn slopifc_native_geometry_iterator_create(file: ?*File, flags: u32, selected: u32, ids: ?[*]const u64, count: u64, options: ?*const Options, out: ?*?*Handle) u32 {
    return slopifc_native_geometry_iterator_create_quality(file, flags, selected, ids, count, options, null, out);
}

pub export fn slopifc_native_geometry_iterator_create_quality(file: ?*File, flags: u32, selected: u32, ids: ?[*]const u64, count: u64, options: ?*const Options, quality: ?*align(1) const quality_abi.Options, out: ?*?*Handle) u32 {
    const output = out orelse return fail(error.InvalidOptions);
    output.* = null;
    const source = file orelse return fail(error.InvalidOptions);
    const opts = if (options) |p| p.* else Options{};
    if (opts.abi_version != 1 or opts.descriptor_size != @sizeOf(Options) or opts.reserved != 0 or
        (opts.mode != 1 and opts.mode != 2) or selected > 1 or (selected == 0 and count != 0) or
        count > std.math.maxInt(usize) / @sizeOf(u64) or (count != 0 and ids == null) or
        opts.diagnostic_capacity > std.math.maxInt(usize) / @sizeOf(reports.diagnostics.Record)) return fail(error.InvalidOptions);
    const requested = quality_abi.decode(quality) catch |err| return fail(err);
    const handle = allocator.create(Handle) catch |err| return fail(err);
    const details = allocator.alloc(reports.diagnostics.Record, @intCast(opts.diagnostic_capacity)) catch |err| {
        allocator.destroy(handle);
        return fail(err);
    };
    handle.* = .{ .iterator = undefined, .details = details };
    handle.iterator = batches.Iterator.createWithQuality(allocator, source, flags, if (selected == 0) null else if (count == 0) &.{} else ids.?[0..@intCast(count)], .{
        .target_bytes = @intCast(opts.target_bytes),
        .output_limit_bytes = @intCast(opts.output_limit_bytes),
        .scratch_limit_bytes = @intCast(opts.scratch_limit_bytes),
        .context_limit_bytes = @intCast(opts.context_limit_bytes),
        .cache_limit_bytes = @intCast(opts.cache_limit_bytes),
        .mode = if (opts.mode == 1) .best_effort else .strict,
    }, &handle.cancellation, details, requested) catch |err| {
        allocator.free(details);
        allocator.destroy(handle);
        return fail(err);
    };
    output.* = handle;
    return success();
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
    std.debug.assert(@sizeOf(usize) == 8);
    std.debug.assert(@sizeOf(Options) == 64);
    std.debug.assert(@sizeOf(Memory) == 80);
}

test "batch ABI owns results and report snapshots independently of its borrowed file" {
    const source = @embedFile("testing/geometry.ifc.txt");
    const file = c.slopifc_open_bytes(source.ptr, source.len).?;
    var stream: ?*Handle = null;
    const options = Options{ .target_bytes = 1 };
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_create(file, 8 | 64 | 128 | 256, 0, null, 0, &options, &stream));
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
    try std.testing.expectEqual(@as(u32, 1), slopifc_native_geometry_iterator_create(null, 8, 0, null, 0, null, &stream));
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
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_create_quality(file, 8, 0, null, 0, null, &quality, &stream));
    quality.max_segments = 3;
    var batch: ?*batches.Batch = null;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_next(stream, &batch));
    try std.testing.expectEqual(@as(u32, 1), batch.?.result.render.instance_count);
    slopifc_native_geometry_batch_close(batch);
    slopifc_native_geometry_iterator_close(stream);
    // Best effort excludes the capped product and reports the limit.
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_create_quality(file, 8, 0, null, 0, null, &quality, &stream));
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_next(stream, &batch));
    try std.testing.expect(batch == null);
    try std.testing.expect(stream.?.iterator.report.failure == null);
    try std.testing.expectEqual(@as(u64, 1), stream.?.iterator.report.counts.reasons[@backingInt(reports.diagnostics.Reason.resource_limit)]);
    slopifc_native_geometry_iterator_close(stream);
    // Strict rejects it terminally.
    const strict: Options = .{ .mode = 2 };
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_iterator_create_quality(file, 8, 0, null, 0, &strict, &quality, &stream));
    defer slopifc_native_geometry_iterator_close(stream);
    try std.testing.expectEqual(@as(u32, 8), slopifc_native_geometry_iterator_next(stream, &batch));
    try std.testing.expect(batch == null);
    try std.testing.expectEqual(reports.diagnostics.Reason.resource_limit, stream.?.iterator.report.failure.?);
    try std.testing.expectEqual(@as(u32, 8), slopifc_native_geometry_iterator_next(stream, &batch));
}
