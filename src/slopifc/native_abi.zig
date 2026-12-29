//! Public language-neutral native ABI v2. Python keeps its existing exports.
const std = @import("std");
const c = @import("c_abi.zig");
const parser = @import("parser/parser.zig");
const record_store = @import("parser/record_store.zig");
const native_file = @import("native_file.zig");
const reports = @import("native_reports.zig");
const File = native_file.NativeFile;
const geometry = @import("native_geometry.zig");
const file_error = @import("file_error.zig");
comptime {
    _ = @import("native_clash.zig");
}
const a = std.heap.c_allocator;
const Cancellation = std.atomic.Value(u32);
pub const Validation = struct { json: [:0]u8 };
pub const Georeferencing = struct { json: [:0]u8 };
pub const Text = c.Text;
pub const Value = c.Value;
pub const Entity = extern struct { abi_version: u32 = 1, descriptor_size: u32 = @sizeOf(Entity), reserved: u64 = 0, id: u64 = 0, type_id: u32 = std.math.maxInt(u32), attribute_count: u32 = 0, type_name_ptr: ?[*]const u8 = null, type_name_len: u64 = 0, guid_ptr: ?[*]const u8 = null, guid_len: u64 = 0 };
pub const TypeCount = extern struct { abi_version: u32 = 1, descriptor_size: u32 = @sizeOf(TypeCount), reserved: u64 = 0, count: u64 = 0, type_id: u32 = std.math.maxInt(u32), reserved_type: u32 = 0, name_ptr: ?[*]const u8 = null, name_len: u64 = 0 };
fn fail(status: u32, message: []const u8) u32 {
    c.setLastError("{s}", .{message});
    return status;
}
/// A value that cannot be read, since open does not look at values.
fn valueFailure(id: u64, err: native_file.Error) u32 {
    c.setLastError("#{d}: {s}", .{ id, parser.Error_.describe(err) });
    return if (err == error.OutOfMemory) 5 else 3;
}
fn success() u32 {
    c.setLastError("", .{});
    return 0;
}
fn text(s: []const u8) Text {
    return .{ .ptr = if (s.len == 0) null else s.ptr, .len = s.len };
}
fn slice(ptr: ?[*]const u8, len: u64) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0 .. std.math.cast(usize, len) orelse return null];
}
pub export fn slopifc_native_abi_version() u32 {
    return 2;
}
pub export fn slopifc_native_version() [*:0]const u8 {
    return "0.4.0";
}
pub export fn slopifc_native_last_error() [*:0]const u8 {
    return c.slopifc_last_error();
}

pub export fn slopifc_native_faceted_rings_survive(positions: ?[*]const [3]f64, point_count: u64, ring_lengths: ?[*]const u32, ring_count: u64, out: ?*u32) u32 {
    return slopifc_native_check_faceted_rings(positions, point_count, ring_lengths, ring_count, 0, out);
}

pub export fn slopifc_native_check_faceted_rings(positions: ?[*]const [3]f64, point_count: u64, ring_lengths: ?[*]const u32, ring_count: u64, check_display: u32, out: ?*u32) u32 {
    const result = out orelse return fail(1, "null output");
    result.* = 0;
    const points = positions orelse return fail(1, "null facet positions");
    const lengths = ring_lengths orelse return fail(1, "null facet ring lengths");
    const n = std.math.cast(usize, point_count) orelse return fail(1, "invalid facet point count");
    const rings = std.math.cast(usize, ring_count) orelse return fail(1, "invalid facet ring count");
    if (n > std.math.maxInt(u32) or rings > n / 3) return fail(1, "invalid facet counts");
    if (check_display > 1) return fail(1, "invalid facet display-check flag");
    const checked = @import("geom/mapping.zig").checkFacetedFace(a, points[0..n], lengths[0..rings], check_display != 0) catch |err| switch (err) {
        error.InvalidArgument => return fail(1, "non-finite facet position"),
        error.OutOfMemory => return fail(5, "faceted ring preflight allocation failed"),
    };
    result.* = @as(u32, @intFromBool(checked.rings_survive)) | (@as(u32, @intFromBool(checked.rounded_collapse)) << 1);
    return success();
}

test "native faceted collapse check is exact at binary64 and binary32 extremes" {
    const nonzero = 0x1p-560;
    const near_line = [_][3]f64{
        .{ 0, 0, 0 },
        .{ nonzero, nonzero, 0 },
        .{ 2 * nonzero, std.math.nextAfter(f64, 2 * nonzero, std.math.inf(f64)), 0 },
    };
    const mixed = 0x1p-650;
    const line = [_][3]f64{ .{ 0, 0, 0 }, .{ mixed, 5 * mixed, 0 }, .{ 5, 25, 0 } };
    const f32_subnormal = 0x1p-149;
    const survives = [_][3]f64{ .{ 0, 0, 0 }, .{ f32_subnormal, 0, 0 }, .{ 0, f32_subnormal, 0 } };
    for ([_]struct { triangle: [3][3]f64, collapse: u32 }{
        .{ .triangle = near_line, .collapse = 2 },
        .{ .triangle = line, .collapse = 0 },
        .{ .triangle = survives, .collapse = 0 },
    }) |case| {
        const points = case.triangle ++ case.triangle;
        for (0..3) |start| {
            var flags: u32 = 0;
            try std.testing.expectEqual(@as(u32, 0), slopifc_native_check_faceted_rings(points[start..][0..3].ptr, 3, &.{3}, 1, 1, &flags));
            try std.testing.expectEqual(case.collapse, flags & 2);
        }
    }
}

pub export fn slopifc_native_close(file: ?*File) void {
    c.slopifc_close(file);
}
pub export fn slopifc_native_open_bytes(data: ?[*]const u8, len: u64, out: ?*?*File) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    const bytes = slice(data, len) orelse return fail(1, "null bytes");
    var detail: record_store.OpenErrorDetail = .{};
    o.* = File.openBytesWithDetail(a, bytes, &detail) catch |err|
        return fail(if (err == error.OutOfMemory) 5 else 3, detail.slice() orelse @errorName(err));
    return success();
}
pub export fn slopifc_native_open_path(path: ?[*]const u8, len: u64, out: ?*?*File) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    const name = slice(path, len) orelse return fail(1, "null path");
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null or !std.unicode.utf8ValidateSlice(name)) return fail(1, "invalid UTF-8 path");
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    var detail: record_store.OpenErrorDetail = .{};
    o.* = openPath(threaded.io(), name, &detail) catch |err| {
        var message: [file_error.max_bytes]u8 = undefined;
        return fail(switch (err) {
            error.OutOfMemory => 5,
            error.FileNotFound, error.AccessDenied, error.IsDir, error.BadPathName, error.IoError, error.FileTooBig => 4,
            else => 3,
        }, file_error.describe(&message, err, .open, name) orelse detail.slice() orelse @errorName(err));
    };
    return success();
}
fn openPath(io: std.Io, path: []const u8, detail: ?*record_store.OpenErrorDetail) native_file.Error!*File {
    return File.openOwnedWithDetail(a, try parser.readSource(io, a, path), detail);
}

pub export fn slopifc_native_schema(file: ?*File, out: ?*Text) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const f = file orelse return fail(1, "null file");
    o.* = text(f.store.schema());
    return success();
}
pub export fn slopifc_native_count(file: ?*File, out: ?*u64) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = 0;
    const f = file orelse return fail(1, "null file");
    o.* = f.store.count();
    return success();
}
/// A GlobalId that cannot be read is null, so the entity still has its ID and
/// type. A record whose attributes cannot be told apart fails.
fn describe(f: *File, row: u32) native_file.Error!Entity {
    const name = f.typeName(row);
    const guid = f.guidText(row) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else null;
    return .{
        .id = f.store.express_ids.at(row),
        .type_id = f.schemaType(row) orelse std.math.maxInt(u32),
        .attribute_count = try f.attributeCount(row),
        .type_name_ptr = name.ptr,
        .type_name_len = name.len,
        .guid_ptr = if (guid) |s| s.ptr else null,
        .guid_len = if (guid) |s| s.len else 0,
    };
}

/// Exact type counts from the index, in order of first use in the file.
/// Count probes/short buffers never write output. Names borrow the open file.
pub export fn slopifc_native_type_counts(file: ?*File, out: ?[*]TypeCount, capacity: u64, required: ?*u64) u32 {
    const count_out = required orelse return fail(1, "null count output");
    count_out.* = 0;
    const f = file orelse return fail(1, "null file");
    if (out == null and capacity != 0) return fail(1, "null type count output");
    count_out.* = f.store.present_types.len;
    const output = out orelse return success();
    if (capacity < count_out.*) return fail(6, "type count buffer too small");
    for (f.store.present_types, 0..) |type_id, index| {
        const name = f.type_names[type_id];
        output[index] = .{
            .count = f.store.type_counts[type_id],
            .type_id = if (type_id < f.store.schemaTypeCapacity()) type_id else std.math.maxInt(u32),
            .name_ptr = name.ptr,
            .name_len = name.len,
        };
    }
    return success();
}
pub export fn slopifc_native_entity(file: ?*File, id: u64, out: ?*Entity) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const f = file orelse return fail(1, "null file");
    const row = f.rowById(id) orelse return fail(2, "entity not found");
    o.* = describe(f, row) catch |err| return valueFailure(id, err);
    return success();
}
pub export fn slopifc_native_entity_at(file: ?*File, index: u64, out: ?*Entity) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const f = file orelse return fail(1, "null file");
    if (index >= f.store.count()) return fail(2, "entity index out of range");
    o.* = describe(f, @intCast(index)) catch |err| return valueFailure(f.store.express_ids.at(@intCast(index)), err);
    return success();
}
pub export fn slopifc_native_by_guid(file: ?*File, guid: ?[*]const u8, len: u64, out: ?*u64) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = 0;
    const f = file orelse return fail(1, "null file");
    const g = slice(guid, len) orelse return fail(1, "null GUID");
    const row = f.rowByGuid(g) catch |err| return fail(5, @errorName(err));
    o.* = f.store.express_ids.at(row orelse return fail(2, "GUID not found"));
    return success();
}
pub export fn slopifc_native_is_a(file: ?*File, id: u64, name: ?[*]const u8, len: u64, out: ?*u32) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = 0;
    const f = file orelse return fail(1, "null file");
    const row = f.rowById(id) orelse return fail(2, "entity not found");
    const n = slice(name, len) orelse return fail(1, "null name");
    o.* = @intFromBool(c.isA(f, row, n));
    return success();
}
pub export fn slopifc_native_attribute_name(file: ?*File, id: u64, index: u64, out: ?*Text) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const f = file orelse return fail(1, "null file");
    const row = f.rowById(id) orelse return fail(2, "entity not found");
    const count = f.attributeCount(row) catch |err| return valueFailure(id, err);
    if (index >= count) return fail(2, "attribute out of range");
    const n = c.attributeName(f, row, std.math.cast(u16, index) orelse return fail(2, "attribute out of range")) orelse return fail(2, "attribute name unavailable for extension type");
    o.* = text(n);
    return success();
}
pub export fn slopifc_native_value(file: ?*File, id: u64, path: ?[*]const u64, len: u64, out: ?*Value) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    if (file == null or path == null or len == 0) return fail(1, "invalid value query");
    return switch (c.slopifc_entity_query_value(file, id, path, @intCast(len), &o.value)) {
        0 => success(),
        // The query set the message of these two.
        9 => 3,
        10 => 5,
        else => fail(2, "entity or value path not found"),
    };
}
pub export fn slopifc_native_query_type(file: ?*File, name: ?[*]const u8, len: u64, subtypes: u32, out: ?[*]u64, capacity: u64, required: ?*u64) u32 {
    const r = required orelse return fail(1, "null count output");
    r.* = 0;
    const f = file orelse return fail(1, "null file");
    const n = slice(name, len) orelse return fail(1, "null type name");
    if (std.mem.indexOfScalar(u8, n, 0) != null) return fail(1, "type name contains NUL");
    if (subtypes > 1 or (out == null and capacity != 0)) return fail(1, "invalid query arguments");
    r.* = c.queryTypeIds(f, n, subtypes != 0, out, @intCast(capacity)) catch |err| switch (err) {
        error.UnsupportedSchema => return 3, // The query set the message.
    };
    if (out != null and capacity < r.*) return fail(6, "query buffer too small");
    return success();
}
pub export fn slopifc_native_metadata(file: ?*File, ids: ?[*]const u64, count: u64, out: ?[*]Entity, capacity: u64) u32 {
    const f = file orelse return fail(1, "null file");
    if (count == 0) return success();
    const input = ids orelse return fail(1, "null IDs");
    const output = out orelse return fail(1, "null output");
    if (capacity < count) return fail(6, "metadata buffer too small");
    for (input[0..@intCast(count)]) |id| if (f.rowById(id) == null) return fail(2, "entity not found");
    for (input[0..@intCast(count)], output) |id, *entity| {
        entity.* = describe(f, f.rowById(id).?) catch |err| return valueFailure(id, err);
    }
    return success();
}
pub export fn slopifc_native_cancellation_create(out: ?*?*Cancellation) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    const token = a.create(Cancellation) catch return fail(5, "allocation failed");
    token.* = Cancellation.init(0);
    o.* = token;
    return success();
}
pub export fn slopifc_native_cancellation_request(token: ?*Cancellation) void {
    if (token) |t| t.store(1, .release);
}
pub export fn slopifc_native_cancellation_close(token: ?*Cancellation) void {
    if (token) |t| a.destroy(t);
}
fn validationCancelled(context: *const anyopaque) bool {
    const token: *const Cancellation = @ptrCast(@alignCast(context));
    return token.load(.acquire) != 0;
}

/// OK means a report was produced; inspect phase/verdict for its outcome.
pub export fn slopifc_native_validate(file: ?*File, max_diagnostics: u32, work_budget: u64, has_work_budget: u32, token: ?*Cancellation, out: ?*?*Validation) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    const f = file orelse return fail(1, "null file");
    if (has_work_budget > 1) return fail(1, "invalid work budget flag");
    const result = a.create(Validation) catch return fail(5, "allocation failed");
    result.json = reports.validationJson(a, f, .{
        .max_diagnostics = max_diagnostics,
        .work_budget = if (has_work_budget == 1) work_budget else null,
        .cancellation = if (token) |t| .{ .context = t, .is_cancelled = validationCancelled } else null,
    }) catch |err| {
        a.destroy(result);
        return fail(5, @errorName(err));
    };
    o.* = result;
    return success();
}

pub export fn slopifc_native_georeferencing(file: ?*File, out: ?*?*Georeferencing) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    const f = file orelse return fail(1, "null file");
    const result = a.create(Georeferencing) catch return fail(5, "allocation failed");
    result.json = reports.georeferencingJson(a, f) catch |err| {
        a.destroy(result);
        return fail(if (err == error.OutOfMemory) 5 else 3, @errorName(err));
    };
    o.* = result;
    return success();
}

pub export fn slopifc_native_georeferencing_json(result: ?*const Georeferencing, out: ?*Text) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const report = result orelse return fail(1, "null report");
    o.* = text(report.json);
    return success();
}

pub export fn slopifc_native_georeferencing_close(result: ?*Georeferencing) void {
    if (result) |report| {
        a.free(report.json);
        a.destroy(report);
    }
}

pub export fn slopifc_native_validation_json(result: ?*const Validation, out: ?*Text) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const report = result orelse return fail(1, "null report");
    o.* = text(report.json);
    return success();
}

pub export fn slopifc_native_validation_close(result: ?*Validation) void {
    if (result) |report| {
        a.free(report.json);
        a.destroy(report);
    }
}
comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(Text) == 32);
        std.debug.assert(@sizeOf(Value) == 96);
        std.debug.assert(@sizeOf(Entity) == 64);
        std.debug.assert(@sizeOf(TypeCount) == 48);
        std.debug.assert(@offsetOf(Value, "value") == 16);
        std.debug.assert(@offsetOf(Entity, "type_name_ptr") == 32);
    }
}

test "native ABI statuses, borrowed descriptors, bulk metadata and owned bytes" {
    const src = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#42=IFCWALL('wall-guid',$,'Wall',$,$,$,$,$,$);#2=IFCCARTESIANPOINT((1.,2.,3.));ENDSEC;END-ISO-10303-21;";
    var file: ?*File = null;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_open_bytes(src.ptr, src.len, &file));
    defer slopifc_native_close(file);
    var count: u64 = 0;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_count(file, &count));
    try std.testing.expectEqual(@as(u64, 2), count);
    var t: Text = undefined;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_schema(file, &t));
    try std.testing.expectEqualStrings("IFC4", t.ptr.?[0..t.len]);
    var entity: Entity = undefined;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_entity_at(file, 0, &entity));
    try std.testing.expectEqual(@as(u64, 42), entity.id);
    try std.testing.expectEqualStrings("wall-guid", entity.guid_ptr.?[0..entity.guid_len]);
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_attribute_name(file, 42, 2, &t));
    try std.testing.expectEqualStrings("Name", t.ptr.?[0..t.len]);
    var value: Value = undefined;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_value(file, 2, &.{ 0, 1 }, 2, &value));
    try std.testing.expectEqual(@as(f64, 2), value.value.real);
    var required: u64 = 0;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_query_type(file, "IFCPRODUCT", 10, 1, null, 0, &required));
    try std.testing.expectEqual(@as(u64, 1), required);
    var ids = [_]u64{999};
    try std.testing.expectEqual(@as(u32, 6), slopifc_native_query_type(file, "IFCPRODUCT", 10, 1, &ids, 0, &required));
    try std.testing.expectEqual(@as(u64, 999), ids[0]);
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_query_type(file, "IFCPRODUCT", 10, 1, &ids, 1, &required));
    var rows: [1]Entity = undefined;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_metadata(file, &ids, 1, &rows, 1));
    try std.testing.expectEqual(@as(u64, 42), rows[0].id);
    try std.testing.expectEqual(@as(u32, 2), slopifc_native_entity(file, 999, &entity));
    try std.testing.expect(std.mem.span(slopifc_native_last_error()).len > 0);
    slopifc_native_close(null);
}

test "an entity with an unreadable GlobalId keeps its ID and type, and a failure writes nothing" {
    const src = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCWALL(.X,$,'n');#2=IFCSLAB('g',(1,2);#3=IFCDOOR('d',$);ENDSEC;END-ISO-10303-21;";
    var file: ?*File = null;
    try std.testing.expectEqual(0, slopifc_native_open_bytes(src.ptr, src.len, &file));
    defer slopifc_native_close(file);
    var entity: Entity = undefined;
    for ([_]u32{ slopifc_native_entity(file, 1, &entity), slopifc_native_entity_at(file, 0, &entity), slopifc_native_metadata(file, &.{1}, 1, @ptrCast(&entity), 1) }) |status| {
        try std.testing.expectEqual(0, status);
        try std.testing.expectEqual(1, entity.id);
        try std.testing.expectEqualStrings("IFCWALL", entity.type_name_ptr.?[0..@intCast(entity.type_name_len)]);
        try std.testing.expectEqual(3, entity.attribute_count);
        try std.testing.expectEqual(null, entity.guid_ptr);
    }
    for ([_]u32{ slopifc_native_entity(file, 2, &entity), slopifc_native_entity_at(file, 1, &entity) }) |status| {
        try std.testing.expectEqual(3, status);
        try std.testing.expectEqual(Entity{}, entity);
        try std.testing.expectEqualStrings("#2: malformed STEP token", std.mem.span(slopifc_native_last_error()));
    }
}

test "native ABI rejects subtype queries on a schema without tables" {
    const src = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4X3_RC2'));ENDSEC;DATA;#5=IFCWALL('w',$,$,$,$,$,$,$,$);ENDSEC;END-ISO-10303-21;";
    var file: ?*File = null;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_open_bytes(src.ptr, src.len, &file));
    defer slopifc_native_close(file);
    var required: u64 = 7;
    var ids = [_]u64{999};
    try std.testing.expectEqual(@as(u32, 3), slopifc_native_query_type(file, "IFCWALL", 7, 1, null, 0, &required));
    try std.testing.expectEqual(@as(u64, 0), required);
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(slopifc_native_last_error()), "unsupported IFC schema \"IFC4X3_RC2\""));
    try std.testing.expectEqual(@as(u32, 3), slopifc_native_query_type(file, "IFCWALL", 7, 1, &ids, 1, &required));
    try std.testing.expectEqual(@as(u64, 999), ids[0]);
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_query_type(file, "IFCWALL", 7, 0, &ids, 1, &required));
    try std.testing.expectEqual(@as(u64, 5), ids[0]);
    var is_a: u32 = 7;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_is_a(file, 5, "IFCWALL", 7, &is_a));
    try std.testing.expectEqual(@as(u32, 1), is_a);
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_is_a(file, 5, "IFCPRODUCT", 10, &is_a));
    try std.testing.expectEqual(@as(u32, 0), is_a);
}

/// Logical output payload and requested allocation sizes still owned by result.
/// Allocator headers, arena fragmentation and process residency are excluded.
pub export fn slopifc_native_geometry_memory(result: ?*const geometry.Result, data_bytes: ?*u64, allocated_bytes: ?*u64) u32 {
    if (data_bytes) |out| out.* = 0;
    if (allocated_bytes) |out| out.* = 0;
    const data = data_bytes orelse return fail(1, "null data byte output");
    const allocated = allocated_bytes orelse return fail(1, "null allocated byte output");
    const r = result orelse return fail(1, "null geometry");
    data.* = r.render_data_bytes;
    var total: usize = @sizeOf(geometry.Result);
    const storage = &r.render_storage;
    inline for (@typeInfo(@TypeOf(storage.*)).@"struct".field_names) |field_name| {
        const value = @field(storage, field_name);
        if (comptime std.mem.eql(u8, field_name, "vertex_chunks") or std.mem.eql(u8, field_name, "index_chunks")) {
            total += value.chunks.len * @sizeOf(std.meta.Child(@TypeOf(value.chunks)));
            total += value.spans.len * @sizeOf(geometry.Span);
            for (value.chunks) |chunk| total += chunk.len * @sizeOf(std.meta.Child(@TypeOf(chunk)));
        } else {
            total += value.len * @sizeOf(std.meta.Child(@TypeOf(value)));
        }
    }
    allocated.* = total;
    return success();
}

test "Windows edit open_path fits a 1 MiB caller stack" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const w = std.os.windows;
    const edit = @import("native_edit_abi.zig");
    const Caller = struct {
        path: []const u8,
        status: edit.Status = .invalid_state,

        extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (*@This()) callconv(.winapi) u32, *@This(), u32, ?*u32) callconv(.winapi) ?w.HANDLE;

        fn run(self: *@This()) callconv(.winapi) u32 {
            var model: ?*@import("native_edit_session.zig").Owner = null;
            self.status = edit.slopifc_native_edit_open_path(self.path.ptr, self.path.len, null, &model, null);
            edit.slopifc_native_edit_close(model);
            edit.slopifc_native_edit_release(model);
            return 0;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = "模型.ifc";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = name,
        .data = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCCARTESIANPOINT((1.,2.));ENDSEC;END-ISO-10303-21;",
    });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, name, std.testing.allocator);
    defer std.testing.allocator.free(path);
    var caller: Caller = .{ .path = path };
    // std.Thread.spawn sets the initial commit on Windows, leaving the reserve at the executable default.
    const stack_size_param_is_a_reservation = 0x10000;
    const thread = Caller.CreateThread(null, 1 << 20, Caller.run, &caller, stack_size_param_is_a_reservation, null) orelse return error.ThreadCreationFailed;
    defer w.CloseHandle(thread);
    try std.testing.expectEqual(w.NTSTATUS.WAIT_0, w.ntdll.NtWaitForSingleObject(thread, .FALSE, null));
    try std.testing.expectEqual(edit.Status.ok, caller.status);
}

test {
    _ = @import("native_concurrency_test.zig");
}
