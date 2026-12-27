//! Native enumeration registry (M5 PR 2c): TS `ifcEnumerationValues` from
//! packages/wasm/src/core/edit-validation.ts. The literals come from the
//! generated declaration-order enumeration members (codegen/validation.py),
//! which the native domain checks also scan, so both use one table.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const helpers = @import("native_edit_helpers.zig");
const Schema = @import("schema/metadata.zig").Schema;
const vt = @import("schema/validation_types.zig");
const Status = abi.Status;
const Error = abi.Error;
const Result = session.Result;

/// `enumeration_values`. Bits 25-26 are M6 A1b and M7 C1a.
pub const feature_bit: u64 = 1 << 27;

/// The WASM and `slopifc_native_edit_create` numbering.
pub fn schemaOf(schema_id: u32) !Schema {
    return switch (schema_id) {
        0 => .ifc4,
        1 => .ifc2x3,
        2 => .ifc4x3_add2,
        else => error.UnsupportedSchema,
    };
}

/// JSON: the literals in EXPRESS declaration order, or `null` (TS
/// `undefined`) when the schema declares no enumeration of that name.
pub fn valuesJson(allocator: std.mem.Allocator, schema: Schema, type_name: []const u8) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    if (schema.enumerationNode(type_name)) |node| {
        const table = schema.validationTable();
        try json.beginArray();
        for (0..vt.Table.enumCount(node)) |index| try json.write(table.enumLiteral(node, index));
        try json.endArray();
    } else try json.write(null);
    return output.toOwnedSlice();
}

pub const type_attributes_bit: u64 = 1 << 36;
pub const schema_inspection_bit: u64 = 1 << 45;

/// STEP slots include inherited attributes and redeclarations as derived.
fn typeAttributesJson(allocator: std.mem.Allocator, schema: Schema, type_name: []const u8) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    if (schema.entityIndex(type_name)) |id| {
        const mask = schema.derivedSlotMask(id);
        try json.beginArray();
        for (0..schema.totalAttributeCount(id)) |slot| {
            const name = schema.attributeNameAt(id, @intCast(slot)) orelse return error.UnsupportedSchema;
            try json.write(.{ .name = name, .derived = slot < 64 and mask & (@as(u64, 1) << @intCast(slot)) != 0 });
        }
        try json.endArray();
    } else try json.write(null);
    return output.toOwnedSlice();
}

fn schemaResult(comptime encode: anytype, schema_id: u32, type_name: []const u8) !*Result {
    const schema = try schemaOf(schema_id);
    const result = try Result.create(7, 0);
    errdefer result.release();
    // No model: the read cursor stays zero.
    result.read = .{ .arena = .init(session.a), .view = .{ .cursor = std.mem.zeroes(session.Cursor) } };
    const owned = &result.read.?;
    owned.setBytes(try encode(owned.arena.allocator(), schema, type_name));
    result.view.bytes = owned.view.bytes;
    return result;
}

/// TS `ifcEnumerationValues(typeName, schema)` as a JSON read result (kind 7).
/// `schema` is 0 IFC4, 1 IFC2X3 or 2 IFC4X3_ADD2; callers map TS aliases
/// (IFC2X3TC1, IFC4ADD2, IFC4ADD2TC1) first. The type name is matched ASCII
/// case-insensitively.
pub export fn slopifc_native_edit_enumeration_values(schema_id: u32, type_name: ?[*]const u8, len: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    return schemaQuery(valuesJson, schema_id, type_name, len, out, err_out);
}

pub export fn slopifc_native_edit_type_attributes(schema_id: u32, type_name: ?[*]const u8, len: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    return schemaQuery(typeAttributesJson, schema_id, type_name, len, out, err_out);
}

pub export fn slopifc_native_edit_entity_info(schema_id: u32, type_name: ?[*]const u8, len: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    return schemaQuery(@import("schema/inspection.zig").entityJson, schema_id, type_name, len, out, err_out);
}

fn schemaQuery(comptime encode: anytype, schema_id: u32, type_name: ?[*]const u8, len: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    helpers.clearOut(out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const name = abi.readSlice(u8, type_name, len) catch |err| return abi.fail(err_out, err, .{});
    target.* = schemaResult(encode, schema_id, name) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}
