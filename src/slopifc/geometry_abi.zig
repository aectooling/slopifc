//! Whole-model geometry ABI, exported by both the .NET and the Python library.
const std = @import("std");
const c = @import("c_abi.zig");
const geometry = @import("native_geometry.zig");
const reports = @import("geometry_report.zig");
const quality_abi = @import("curve_quality_abi.zig");
const Selector = @import("geom/representation.zig").Selector;
const File = @import("native_file.zig").NativeFile;
const IfcFile = @import("parser/ifc_file.zig").IfcFile;
const record_store = @import("parser/record_store.zig");
const allocator = std.heap.c_allocator;
const Mode = reports.diagnostics.Mode;

/// More threads than this gain nothing and only cost memory.
const max_workers = 32;

/// What to prepare and how, for one snapshot or for a batch iterator.
pub const Options = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Options),
    flags: u32,
    /// Threads including the calling one; zero chooses from the machine and model.
    workers: u32 = 0,
    /// Share identical meshes between representation items. Snapshots only.
    instancing: u32 = 0,
    /// 0 off, 1 best effort, 2 strict.
    mode: u32 = 0,
    diagnostic_capacity: u64 = 0,
    /// Zero prepares every product, one exactly `express_ids`, even if empty.
    selected: u32 = 0,
    reserved: u32 = 0,
    express_ids: ?[*]const u64 = null,
    express_id_count: u64 = 0,
    curve_quality: ?*align(1) const quality_abi.Options = null,
};

/// The v1 prefix remains the parameter type of both prepare and iterator_create.
/// Only read beyond it after checking both the version and the complete size.
pub const OptionsV2 = extern struct {
    base: Options,
    selector_flags: u32,
    reserved: u32 = 0,
    identifier: ?[*]const u8 = null,
    identifier_len: u64 = 0,
    context_id: u64 = 0,
    target_scale: f64 = 0,

    fn selector(self: *const OptionsV2) error{InvalidOptions}!Selector {
        const bits = self.selector_flags;
        if (bits == 0 or bits > 7 or self.reserved != 0 or
            (bits & 1 != 0) != (self.identifier != null) or (bits & 1 != 0) != (self.identifier_len != 0) or
            self.identifier_len > std.math.maxInt(isize) or
            (bits & 2 != 0) != (self.context_id != 0) or (bits & 4 != 0) != (self.target_scale != 0))
            return error.InvalidOptions;
        const result: Selector = .{
            .identifier = if (self.identifier) |ptr| ptr[0..@intCast(self.identifier_len)] else null,
            .context_id = if (bits & 2 != 0) self.context_id else null,
            .target_scale = if (bits & 4 != 0) self.target_scale else null,
        };
        try result.validate();
        return result;
    }
};

pub const Decoded = struct {
    representation: Selector,
    flags: u32,
    express_ids: ?[]const u64,
    /// Null when diagnostics are off.
    mode: ?Mode,
    diagnostic_capacity: usize,
    quality: ?@import("geom/curve_quality.zig").Options,
    execution: @import("geom/prepared_geometry.zig").Execution,
};

pub fn decode(options: ?*const Options) error{InvalidOptions}!Decoded {
    const o = options orelse return error.InvalidOptions;
    const representation: Selector = switch (o.abi_version) {
        1 => if (o.descriptor_size == @sizeOf(Options)) .{} else return error.InvalidOptions,
        2 => if (o.descriptor_size == @sizeOf(OptionsV2))
            try @as(*const OptionsV2, @ptrCast(o)).selector()
        else
            return error.InvalidOptions,
        else => return error.InvalidOptions,
    };
    if (o.reserved != 0 or
        o.workers > max_workers or o.instancing > 1 or o.mode > 2 or o.selected > 1 or
        (o.selected == 0 and o.express_id_count != 0) or
        o.express_id_count > std.math.maxInt(usize) / @sizeOf(u64) or
        (o.express_id_count != 0 and o.express_ids == null) or
        o.diagnostic_capacity > std.math.maxInt(usize) / @sizeOf(reports.diagnostics.Record) or
        (o.mode == 0 and o.diagnostic_capacity != 0)) return error.InvalidOptions;
    return .{
        .representation = representation,
        .flags = o.flags,
        .express_ids = if (o.selected == 0) null else if (o.express_id_count == 0) &.{} else o.express_ids.?[0..@intCast(o.express_id_count)],
        .mode = switch (o.mode) {
            0 => null,
            1 => .best_effort,
            else => .strict,
        },
        .diagnostic_capacity = @intCast(o.diagnostic_capacity),
        .quality = try quality_abi.decode(o.curve_quality),
        .execution = .{ .workers = o.workers, .instancing = o.instancing != 0 },
    };
}

pub fn fail(err: anyerror) u32 {
    return failAt(err, null);
}

pub fn failBatch(err: anyerror, report: ?*const reports.diagnostics.Report) u32 {
    switch (err) {
        error.UnreadableRecord => {},
        error.GeometryTooLarge => {
            const detail = if (report) |r| limitDescription(r.failure_detail) else null;
            if (report != null and report.?.failure_product_id != 0) {
                if (detail) |desc|
                    c.setLastError("geometry preparation failed: GeometryTooLarge for product #{d} ({s}). Adjust batch limits (output_limit_bytes, scratch_limit_bytes, context_limit_bytes, cache_limit_bytes) or curve quality.", .{ report.?.failure_product_id, desc })
                else
                    c.setLastError("geometry preparation failed: GeometryTooLarge for product #{d}. Adjust batch limits (output_limit_bytes, scratch_limit_bytes, context_limit_bytes, cache_limit_bytes) or curve quality.", .{report.?.failure_product_id});
            } else {
                c.setLastError("geometry preparation failed: GeometryTooLarge. Adjust batch limits (output_limit_bytes, scratch_limit_bytes, context_limit_bytes, cache_limit_bytes) or curve quality.", .{});
            }
        },
        else => return failAt(err, report),
    }
    return statusFor(err);
}

fn limitDescription(detail: reports.diagnostics.Detail) ?[]const u8 {
    return switch (detail) {
        .product_scratch_limit => "exceeded 96 MiB per-product scratch limit",
        .product_mesh_limit => "exceeded 128 MiB per-product mesh limit",
        .sweep_intersection_limit => "exceeded swept-disk intersection-pair limit (about 2,828 segments)",
        else => null,
    };
}

fn statusFor(err: anyerror) u32 {
    return switch (err) {
        error.InvalidOptions => 1,
        error.UnsupportedSchema, error.Parse, error.UnreadableRecord => 3,
        error.OutOfMemory => 5,
        error.Cancelled => 7,
        error.IncompleteGeometry => 9,
        else => 8,
    };
}

fn failAt(err: anyerror, report: ?*const reports.diagnostics.Report) u32 {
    switch (err) {
        error.UnreadableRecord => {},
        error.GeometryTooLarge => if (report != null and report.?.failure_product_id != 0) {
            if (limitDescription(report.?.failure_detail)) |desc|
                c.setLastError("geometry preparation failed: GeometryTooLarge for product #{d} ({s}). Simplify the geometry or adjust curve quality.", .{ report.?.failure_product_id, desc })
            else
                c.setLastError("geometry preparation failed: GeometryTooLarge for product #{d}. Check per-product work and memory limits (96 MiB scratch, 128 MiB mesh) or curve quality.", .{report.?.failure_product_id});
        } else c.setLastError("geometry preparation failed: GeometryTooLarge. Check coordinate range, per-product limits and the 512 MiB render data limit. Adjust curve quality, select fewer products or use geometry batches.", .{}),
        else => c.setLastError("geometry preparation failed: {s}", .{@errorName(err)}),
    }
    return statusFor(err);
}
pub fn success() u32 {
    c.setLastError("", .{});
    return 0;
}

pub export fn slopifc_geometry_abi_version() u32 {
    return 2;
}

/// Outputs are cleared even for invalid input. A report that is not null
/// belongs to the caller on success and on failure.
pub fn failSchema(file: ?*const File) u32 {
    if (file) |f| {
        var buf: [260]u8 = undefined;
        const shown = record_store.sanitizeSchemaName(&buf, f.store.schema());
        c.setLastError("geometry preparation failed: UnsupportedSchema: unknown schema '{s}'; known: {s}", .{
            shown,
            record_store.known_schemas_list,
        });
    } else {
        c.setLastError("geometry preparation failed: UnsupportedSchema", .{});
    }
    return statusFor(error.UnsupportedSchema);
}

pub export fn slopifc_native_geometry_prepare(file: ?*File, options: ?*const Options, cancellation: ?*const std.atomic.Value(u32), out: ?*?*geometry.Result, report_out: ?*?*reports.Owned) u32 {
    if (out) |o| o.* = null;
    if (report_out) |o| o.* = null;
    const request = decode(options) catch |err| return fail(err);
    return prepareDecoded(file, request, cancellation, out, report_out);
}

pub fn prepareDecoded(file: ?*File, request: Decoded, cancellation: ?*const std.atomic.Value(u32), out: ?*?*geometry.Result, report_out: ?*?*reports.Owned) u32 {
    var unreported: reports.diagnostics.Report = .{ .capture_details = false };
    prepare(file, request, cancellation, out, report_out, &unreported) catch |err| {
        if (err == error.UnsupportedSchema) return failSchema(file);
        const owned = if (report_out) |ptr| ptr.* else null;
        return failAt(err, if (owned) |r| &r.report else &unreported);
    };
    return success();
}

fn prepare(file: ?*File, request: Decoded, cancellation: ?*const std.atomic.Value(u32), out: ?*?*geometry.Result, report_out: ?*?*reports.Owned, unreported: *reports.diagnostics.Report) !void {
    const output = out orelse return error.InvalidOptions;
    const source = file orelse return error.InvalidOptions;
    var report: ?*reports.diagnostics.Report = null;
    if (request.mode) |mode| {
        const report_output = report_out orelse return error.InvalidOptions;
        const owned = try reports.Owned.create(allocator, mode, request.diagnostic_capacity);
        report_output.* = owned;
        report = &owned.report;
    }
    const result = allocator.create(geometry.Result) catch |err| {
        if (report) |r| r.fatal(.out_of_memory);
        return err;
    };
    errdefer allocator.destroy(result);
    result.* = try geometry.prepare(allocator, try parsed(source, report), request.flags, .{
        .representation = request.representation,
        .express_ids = request.express_ids,
        .report = report orelse unreported,
        .quality = request.quality,
        .cancellation = cancellation,
        .execution = request.execution,
    });
    output.* = result;
}

/// The entities that geometry reads. Open did not look at values, so this is
/// where a malformed one stops a call that cannot report what it left out.
fn parsed(file: *File, report: ?*reports.diagnostics.Report) !*IfcFile {
    return c.geometryOf(file, report != null and report.?.mode == .best_effort) catch |err| {
        if (report) |r| r.fatal(if (err == error.OutOfMemory) .out_of_memory else .invalid_geometry);
        return err;
    };
}

pub export fn slopifc_geometry_opening_fallbacks(result: ?*const geometry.Result) u64 {
    return if (result) |r| r.products.opening_fallbacks else 0;
}

/// Borrowed until geometry_close, regardless of the source file's lifetime.
pub export fn slopifc_geometry_descriptor(result: ?*const geometry.Result) ?*const geometry.RenderDescriptor {
    return if (result) |r| &r.render else null;
}

pub export fn slopifc_native_geometry_bodies(descriptor: ?*const geometry.RenderDescriptor, count: u64, closed: ?[*]u8, area: ?[*]f64, volume: ?[*]f64) u32 {
    const d = descriptor orelse return fail(error.InvalidOptions);
    if (d.abi_version != 2 or d.descriptor_size != @sizeOf(geometry.RenderDescriptor) or count != d.instance_count)
        return fail(error.InvalidOptions);
    if (count != 0 and (closed == null or area == null or volume == null)) return fail(error.InvalidOptions);
    const n: usize = @intCast(count);
    geometry.bodies(
        allocator,
        d,
        if (n == 0) &.{} else closed.?[0..n],
        if (n == 0) &.{} else area.?[0..n],
        if (n == 0) &.{} else volume.?[0..n],
    ) catch |err| {
        c.setLastError("body measurement failed: {s}", .{@errorName(err)});
        return if (err == error.OutOfMemory) 5 else if (err == error.InvalidGeometry) 1 else 8;
    };
    return success();
}

test "body metrics borrow descriptor buffers and reject inconsistent spans" {
    try std.testing.expectEqual(0, slopifc_native_geometry_bodies(&.{}, 0, null, null, null));
    const source = @embedFile("testing/geometry.ifc.txt");
    const file = c.slopifc_open_bytes(source.ptr, source.len) orelse return error.OpenFailed;
    defer c.slopifc_close(file);
    var result: ?*geometry.Result = null;
    try std.testing.expectEqual(0, slopifc_native_geometry_prepare(file, &.{ .flags = 8 }, null, &result, null));
    defer slopifc_geometry_close(result);
    var d = slopifc_geometry_descriptor(result).?.*;
    var closed: [2]u8 = undefined;
    var area: [2]f64 = undefined;
    var volume: [2]f64 = undefined;
    try std.testing.expectEqual(1, slopifc_native_geometry_bodies(&d, 1, &closed, &area, &volume));
    try std.testing.expectEqual(1, slopifc_native_geometry_bodies(&d, 2, &closed, null, &volume));
    try std.testing.expectEqual(0, slopifc_native_geometry_bodies(&d, 2, &closed, &area, &volume));
    for (0..2) |row| {
        try std.testing.expectEqual(1, closed[row]);
        try std.testing.expectApproxEqAbs(6.48, area[row], 1e-6);
        try std.testing.expectApproxEqAbs(0.72, volume[row], 1e-6);
    }
    d.instance_matrices.len -= 1;
    try std.testing.expectEqual(1, slopifc_native_geometry_bodies(&d, 2, &closed, &area, &volume));
}

/// Null is a no-op; non-null handles must be released exactly once.
pub export fn slopifc_geometry_close(result: ?*geometry.Result) void {
    const r = result orelse return;
    r.render_storage.deinit(allocator);
    allocator.destroy(r);
}

/// Borrowed UTF-8 JSON until report_close. Does not clear last_error, which may
/// still describe the preparation that produced the report.
pub export fn slopifc_native_geometry_report_json(report: ?*reports.Owned, out: ?*?[*]const u8, len: ?*u64) u32 {
    if (out) |o| o.* = null;
    if (len) |n| n.* = 0;
    const r = report orelse return fail(error.InvalidOptions);
    const o = out orelse return fail(error.InvalidOptions);
    const n = len orelse return fail(error.InvalidOptions);
    const bytes = r.json() catch return fail(error.OutOfMemory);
    o.* = bytes.ptr;
    n.* = bytes.len;
    return 0;
}

pub export fn slopifc_native_geometry_report_close(report: ?*reports.Owned) void {
    if (report) |r| r.destroy();
}

// The published layouts are those of 64-bit targets. A 32-bit build is for WebAssembly.
comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(Options) == 64);
        std.debug.assert(@sizeOf(OptionsV2) == 104 and @offsetOf(OptionsV2, "identifier") == 72);
        std.debug.assert(@offsetOf(Options, "express_ids") == 40);
    }
}

test "errors clear both outputs and owned buffers survive file close" {
    var result: ?*geometry.Result = null;
    var report: ?*reports.Owned = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_native_geometry_prepare(null, &.{ .flags = 0x08 }, null, &result, null));
    try std.testing.expect(result == null);
    try std.testing.expect(slopifc_geometry_descriptor(null) == null);
    slopifc_geometry_close(null);
    const source = @embedFile("testing/geometry.ifc.txt");
    const file = c.slopifc_open_bytes(source.ptr, source.len) orelse return error.OpenFailed;
    errdefer c.slopifc_close(file);
    for ([_]Options{
        .{ .flags = 0x8000 },
        .{ .flags = 0x08, .abi_version = 2 },
        .{ .flags = 0x08, .descriptor_size = 56 },
        .{ .flags = 0x08, .reserved = 1 },
        .{ .flags = 0x08, .workers = max_workers + 1 },
        .{ .flags = 0x08, .instancing = 2 },
        .{ .flags = 0x08, .mode = 3 },
        .{ .flags = 0x08, .diagnostic_capacity = 1 },
        .{ .flags = 0x08, .express_id_count = 1 },
        .{ .flags = 0x08, .selected = 1, .express_id_count = 1 },
    }) |options| {
        try std.testing.expectEqual(@as(u32, 1), slopifc_native_geometry_prepare(file, &options, null, &result, &report));
        try std.testing.expect(result == null and report == null);
    }
    // A report was asked for without anywhere to put it.
    try std.testing.expectEqual(@as(u32, 1), slopifc_native_geometry_prepare(file, &.{ .flags = 0x08, .mode = 1 }, null, &result, null));

    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_prepare(file, &.{ .flags = 0x188 }, null, &result, null));
    defer slopifc_geometry_close(result);
    c.slopifc_close(file);
    const descriptor = slopifc_geometry_descriptor(result).?;
    try std.testing.expectEqual(@as(u32, 2), descriptor.abi_version);
    try std.testing.expectEqual(@as(u32, 512), descriptor.descriptor_size);
    try std.testing.expectEqual(@as(u32, 2), descriptor.instance_count);
    try std.testing.expectEqual(@as(u32, 1), descriptor.geometry_count);
    try std.testing.expectEqual(@as(u64, 2), descriptor.products_with_body);
    try std.testing.expectEqual(@as(u64, 2), descriptor.products_emitted);
    try std.testing.expectEqual(@as(u64, 0), descriptor.products_left_out);
    const ids: [*]const u64 = @ptrCast(@alignCast(descriptor.entity_express_ids.ptr.?));
    try std.testing.expectEqualSlices(u64, &.{ 100, 4294967396 }, ids[0..2]);
}

test "cancellation, selection and strict failure each keep their status" {
    const source = @embedFile("testing/curve-quality.ifc.txt");
    const file = c.slopifc_open_bytes(source.ptr, source.len) orelse return error.OpenFailed;
    defer c.slopifc_close(file);
    var result: ?*geometry.Result = null;
    var report: ?*reports.Owned = null;
    const cancelled: std.atomic.Value(u32) = .init(1);
    try std.testing.expectEqual(@as(u32, 7), slopifc_native_geometry_prepare(file, &.{ .flags = 8, .mode = 1 }, &cancelled, &result, &report));
    try std.testing.expect(result == null);
    try std.testing.expectEqual(reports.diagnostics.Reason.cancelled, report.?.report.failure.?);
    slopifc_native_geometry_report_close(report);

    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_prepare(file, &.{ .flags = 8, .selected = 1 }, null, &result, null));
    try std.testing.expectEqual(@as(u32, 0), slopifc_geometry_descriptor(result).?.entity_count);
    slopifc_geometry_close(result);

    const quality: quality_abi.Options = .{ .chord_error_metres = 0.01, .max_angle_radians = 0.5, .max_segments = 3 };
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_geometry_prepare(file, &.{ .flags = 8, .curve_quality = &quality }, null, &result, null));
    const left_out = slopifc_geometry_descriptor(result).?.*;
    slopifc_geometry_close(result);
    // Without a report the caller still learns that the product is missing.
    try std.testing.expectEqual(@as(u64, 1), left_out.products_with_body);
    try std.testing.expectEqual(@as(u64, 0), left_out.products_emitted);
    try std.testing.expectEqual(@as(u64, 1), left_out.products_left_out);
}

test "v2 rejects missing or contradictory selector fields before geometry (#267)" {
    const base: Options = .{ .abi_version = 2, .descriptor_size = @sizeOf(OptionsV2), .flags = 8 };
    for ([_]OptionsV2{
        .{ .base = base, .selector_flags = 0 },
        .{ .base = base, .selector_flags = 8 },
        .{ .base = base, .selector_flags = 1 },
        .{ .base = base, .selector_flags = 1, .identifier = "A\x00B", .identifier_len = 3 },
        .{ .base = base, .selector_flags = 1, .identifier = "Body", .identifier_len = 4, .context_id = 22 },
        .{ .base = base, .selector_flags = 2 },
        .{ .base = base, .selector_flags = 4 },
        .{ .base = base, .selector_flags = 4, .target_scale = std.math.nan(f64) },
        .{ .base = base, .selector_flags = 4, .target_scale = 1, .reserved = 1 },
    }) |bad| try std.testing.expectError(error.InvalidOptions, decode(&bad.base));
    const good: OptionsV2 = .{ .base = base, .selector_flags = 7, .identifier = "Body", .identifier_len = 4, .context_id = 21, .target_scale = 0.05 };
    const decoded = try decode(&good.base);
    try std.testing.expect(decoded.representation.eql(.{ .identifier = "body", .context_id = 21, .target_scale = 0.05 }));
}
