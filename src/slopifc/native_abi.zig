//! Public language-neutral native ABI v1. Python keeps its existing exports.
const std = @import("std");
const c = @import("c_abi.zig");
const parser = @import("parser/parser.zig");
const File = parser.IfcFile;
const Schema = @import("schema/metadata.zig").Schema;
const geometry = @import("native_geometry.zig");
const file_error = @import("file_error.zig");
const validator = @import("validator.zig");
comptime {
    _ = @import("native_clash.zig");
}
const a = std.heap.c_allocator;
const Cancellation = std.atomic.Value(u32);
const Validation = struct { json: [:0]u8 };
const Georeferencing = struct { json: [:0]u8 };
pub const Text = extern struct { abi_version: u32 = 1, descriptor_size: u32 = @sizeOf(Text), reserved: u64 = 0, ptr: ?[*]const u8 = null, len: u64 = 0 };
pub const Value = extern struct { abi_version: u32 = 1, descriptor_size: u32 = @sizeOf(Value), reserved: u64 = 0, value: c.ValueDescriptor = std.mem.zeroes(c.ValueDescriptor) };
pub const Entity = extern struct { abi_version: u32 = 1, descriptor_size: u32 = @sizeOf(Entity), reserved: u64 = 0, id: u64 = 0, type_id: u32 = std.math.maxInt(u32), attribute_count: u32 = 0, type_name_ptr: ?[*]const u8 = null, type_name_len: u64 = 0, guid_ptr: ?[*]const u8 = null, guid_len: u64 = 0 };
pub const TypeCount = extern struct { abi_version: u32 = 1, descriptor_size: u32 = @sizeOf(TypeCount), reserved: u64 = 0, count: u64 = 0, type_id: u32 = std.math.maxInt(u32), reserved_type: u32 = 0, name_ptr: ?[*]const u8 = null, name_len: u64 = 0 };
fn fail(status: u32, message: []const u8) u32 {
    c.setLastError("{s}", .{message});
    return status;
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
    return 1;
}
pub export fn slopifc_native_version() [*:0]const u8 {
    return "0.2.3";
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
    const f = a.create(File) catch return fail(5, "allocation failed");
    f.* = File.init(a, "");
    f.loadFromBytes(bytes) catch |err| {
        f.deinit();
        a.destroy(f);
        return fail(if (err == error.OutOfMemory) 5 else 3, @errorName(err));
    };
    o.* = f;
    return success();
}
pub export fn slopifc_native_open_path(path: ?[*]const u8, len: u64, out: ?*?*File) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    const name = slice(path, len) orelse return fail(1, "null path");
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null or !std.unicode.utf8ValidateSlice(name)) return fail(1, "invalid UTF-8 path");
    const f = a.create(File) catch return fail(5, "allocation failed");
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    f.* = parser.parseFile(threaded.io(), a, name) catch |err| {
        a.destroy(f);
        var message: [file_error.max_bytes]u8 = undefined;
        return fail(switch (err) {
            error.OutOfMemory => 5,
            error.FileNotFound, error.AccessDenied, error.IsDir, error.IoError, error.FileTooBig => 4,
            else => 3,
        }, file_error.describe(&message, err, .open, name) orelse @errorName(err));
    };
    o.* = f;
    return success();
}

pub export fn slopifc_native_schema(file: ?*File, out: ?*Text) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const f = file orelse return fail(1, "null file");
    o.* = text(f.header.schemaName() orelse "");
    return success();
}
pub export fn slopifc_native_count(file: ?*File, out: ?*u64) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = 0;
    const f = file orelse return fail(1, "null file");
    o.* = f.instanceCount();
    return success();
}
fn describe(f: *File, id: u64, o: *Entity) bool {
    o.* = .{};
    const inst = f.byId(id) orelse return false;
    o.id = id;
    o.attribute_count = @intCast(if (inst.args.len == 0) (f.typedArgCount(id) orelse 0) else inst.args.len);
    o.type_name_ptr = inst.type_name.ptr;
    o.type_name_len = inst.type_name.len;
    if (Schema.forName(f.header.schemaName() orelse "")) |s| {
        if (s.entityIndex(inst.type_name)) |type_id| {
            o.type_id = type_id;
            if (inst.args.len > 0 and std.mem.eql(u8, s.attributeNameAt(type_id, 0) orelse "", "GlobalId")) {
                if (inst.args[0].value == .string) {
                    const guid = inst.args[0].value.string;
                    o.guid_ptr = guid.ptr;
                    o.guid_len = guid.len;
                }
            }
        }
    }
    return true;
}

/// Exact type counts from the existing index, without visiting entity rows.
/// Count probes/short buffers never write output. Names borrow the open file.
pub export fn slopifc_native_type_counts(file: ?*File, out: ?[*]TypeCount, capacity: u64, required: ?*u64) u32 {
    const count_out = required orelse return fail(1, "null count output");
    count_out.* = 0;
    const f = file orelse return fail(1, "null file");
    if (out == null and capacity != 0) return fail(1, "null type count output");
    count_out.* = f.by_type.count();
    const output = out orelse return success();
    if (capacity < count_out.*) return fail(6, "type count buffer too small");
    const schema = Schema.forName(f.header.schemaName() orelse "");
    var entries = f.by_type.iterator();
    var index: usize = 0;
    while (entries.next()) |entry| : (index += 1) {
        const name = f.types.name(entry.key_ptr.*);
        output[index] = .{
            .count = entry.value_ptr.items.len,
            .type_id = if (schema) |s| s.entityIndex(name) orelse std.math.maxInt(u32) else std.math.maxInt(u32),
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
    if (!describe(f, id, o)) return fail(2, "entity not found");
    return success();
}
pub export fn slopifc_native_entity_at(file: ?*File, index: u64, out: ?*Entity) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const f = file orelse return fail(1, "null file");
    if (index >= f.instanceCount()) return fail(2, "entity index out of range");
    return slopifc_native_entity(f, f.ids.items[@intCast(index)], o);
}
pub export fn slopifc_native_by_guid(file: ?*File, guid: ?[*]const u8, len: u64, out: ?*u64) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = 0;
    const f = file orelse return fail(1, "null file");
    const g = slice(guid, len) orelse return fail(1, "null GUID");
    const inst = f.byGuid(g) orelse return fail(2, "GUID not found");
    o.* = inst.id;
    return success();
}
pub export fn slopifc_native_is_a(file: ?*File, id: u64, name: ?[*]const u8, len: u64, out: ?*u32) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = 0;
    const f = file orelse return fail(1, "null file");
    const inst = f.byId(id) orelse return fail(2, "entity not found");
    const n = slice(name, len) orelse return fail(1, "null name");
    o.* = @intFromBool(c.typeMatches(Schema.forName(f.header.schemaName() orelse ""), inst.type_name, n, true));
    return success();
}
pub export fn slopifc_native_attribute_name(file: ?*File, id: u64, index: u64, out: ?*Text) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const f = file orelse return fail(1, "null file");
    const inst = f.byId(id) orelse return fail(2, "entity not found");
    if (index >= c.slopifc_entity_get_attr_count(f, id)) return fail(2, "attribute out of range");
    const n = c.generatedAttrName(f, inst.type_name, @intCast(index)) orelse return fail(2, "attribute name unavailable for extension type");
    o.* = text(n);
    return success();
}
pub export fn slopifc_native_value(file: ?*File, id: u64, path: ?[*]const u64, len: u64, out: ?*Value) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    if (file == null or path == null or len == 0) return fail(1, "invalid value query");
    const status = c.slopifc_entity_query_value(file, id, path, @intCast(len), &o.value);
    if (status != 0) return fail(2, "entity or value path not found");
    return success();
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
    for (input[0..@intCast(count)]) |id| if (f.byId(id) == null) return fail(2, "entity not found");
    for (input[0..@intCast(count)], 0..) |id, i| {
        _ = describe(f, id, &output[i]);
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
pub export fn slopifc_native_geometry_prepare(file: ?*File, flags: u32, token: ?*Cancellation, out: ?*?*geometry.Result) u32 {
    return prepareGeometry(file, flags, token, null, out);
}

/// Additive diagnostics API. Mode 0/1/2 = off/best effort/strict. Report ownership
/// transfers even on failure; status 9 means strict incomplete geometry.
pub export fn slopifc_native_geometry_prepare_reported(file: ?*File, flags: u32, mode: u32, capacity: u64, selected: u32, ids: ?[*]const u64, count: u64, token: ?*Cancellation, out: ?*?*geometry.Result, report_out: ?*?*c.geometry_report.Owned) u32 {
    return slopifc_native_geometry_prepare_quality(file, flags, mode, capacity, selected, ids, count, token, null, out, report_out);
}

pub export fn slopifc_native_geometry_prepare_quality(file: ?*File, flags: u32, mode: u32, capacity: u64, selected: u32, ids: ?[*]const u64, count: u64, token: ?*Cancellation, quality: ?*align(1) const c.curve_quality_abi.Options, out: ?*?*geometry.Result, report_out: ?*?*c.geometry_report.Owned) u32 {
    c.prepareGeometryQuality(file, flags, mode, capacity, selected, ids, count, token, quality, out, report_out) catch |err| {
        return fail(switch (err) {
            error.Cancelled => 7,
            error.OutOfMemory => 5,
            error.InvalidOptions => 1,
            error.UnsupportedSchema, error.Parse => 3,
            error.IncompleteGeometry => 9,
            else => 8,
        }, @errorName(err));
    };
    return success();
}

pub export fn slopifc_native_geometry_report_json(report: ?*c.geometry_report.Owned, out: ?*?[*]const u8, len: ?*u64) u32 {
    return switch (c.slopifc_geometry_report_json(report, out, len)) {
        3 => 5,
        else => |status| status,
    };
}
pub export fn slopifc_native_geometry_report_close(report: ?*c.geometry_report.Owned) void {
    c.slopifc_geometry_report_close(report);
}

/// Input IDs are borrowed only for this call. Zero IDs selects no products.
pub export fn slopifc_native_geometry_prepare_selected(file: ?*File, flags: u32, ids: ?[*]const u64, count: u64, token: ?*Cancellation, out: ?*?*geometry.Result) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    if (count > std.math.maxInt(usize) / @sizeOf(u64) or (count != 0 and ids == null))
        return fail(1, "invalid selected IDs");
    const selected: []const u64 = if (count == 0) &.{} else ids.?[0..@intCast(count)];
    return prepareGeometry(file, flags, token, selected, out);
}

fn prepareGeometry(file: ?*File, flags: u32, token: ?*Cancellation, selected: ?[]const u64, out: ?*?*geometry.Result) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    const f = file orelse return fail(1, "null file");
    const result = a.create(geometry.Result) catch return fail(5, "allocation failed");
    result.* = geometry.buildSelected(a, f, flags, token, selected) catch |err| {
        a.destroy(result);
        return fail(switch (err) {
            error.Cancelled => 7,
            error.OutOfMemory => 5,
            error.InvalidOptions => 1,
            error.UnsupportedSchema, error.Parse => 3,
            else => 8,
        }, @errorName(err));
    };
    o.* = result;
    return success();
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
    result.json = validator.fileJson(a, f, .{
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
    result.json = @import("georeferencing.zig").fileJson(a, f) catch |err| {
        a.destroy(result);
        return fail(5, @errorName(err));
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
    std.debug.assert(@sizeOf(Text) == 32);
    std.debug.assert(@sizeOf(Value) == 96);
    std.debug.assert(@sizeOf(Entity) == 64);
    std.debug.assert(@sizeOf(TypeCount) == 48);
    std.debug.assert(@offsetOf(Value, "value") == 16);
    std.debug.assert(@offsetOf(Entity, "type_name_ptr") == 32);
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
