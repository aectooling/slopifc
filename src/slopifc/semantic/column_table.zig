//! Chosen attributes of many entities as columns, in one call.
const std = @import("std");
const reader = @import("reader.zig");
const table_values = @import("table_values.zig");
const Argument = @import("../parser/entity_instance.zig").Argument;
const Schema = @import("../schema/metadata.zig").Schema;
const Poll = table_values.Poll;

pub const Error = table_values.Error || error{ Cancelled, UnknownEntity, UnknownAttribute };

/// An attribute by name, or by position where `name` is empty. The name `type`
/// is the entity type, which no IFC attribute is called.
pub const Column = struct { name: []const u8 = "", index: u32 = 0 };

pub const Table = struct {
    /// The cells come first in `data.values`, column by column: entity `e` of
    /// column `c` is at `c * entity_count + e`. List items follow. A cell is
    /// `missing` when that entity's type has no such attribute.
    data: table_values.Data,
    entity_count: u32,
    column_count: u32,

    pub fn deinit(self: *Table) void {
        self.data.deinit();
        self.* = undefined;
    }
};

/// Fails for an ID the file lacks and for a name no type in the schema has.
pub fn build(allocator: std.mem.Allocator, schema: Schema, source: reader.Source, ids: []const u64, columns: []const Column, poll: Poll) Error!Table {
    if (poll) |token| try token.check();
    if (unknownName(schema, columns) != null) return error.UnknownAttribute;
    const cells = std.math.mul(usize, ids.len, columns.len) catch return error.ResourceLimit;
    // Checked before the slot table below, whose size also depends on it.
    _ = try table_values.index(cells);

    // Attribute positions by type, looked up when a type first occurs.
    const absent = std.math.maxInt(u32);
    const types = schema.entityCount();
    const known = try allocator.alloc(bool, types);
    defer allocator.free(known);
    @memset(known, false);
    const slots = try allocator.alloc(u32, std.math.mul(usize, types, columns.len) catch return error.ResourceLimit);
    defer allocator.free(slots);

    var writer: table_values.Writer = .init(allocator);
    defer writer.deinit();
    errdefer writer.data.deinit();
    _ = try writer.reserve(cells);
    var typed: std.heap.ArenaAllocator = .init(allocator);
    defer typed.deinit();
    for (ids, 0..) |id, entity| {
        if (entity & 1023 == 0) if (poll) |token| try token.check();
        const row = source.row(id) orelse return error.UnknownEntity;
        const type_id = source.typeId(schema, row);
        const by_type: ?[]const u32 = if (type_id != null and type_id.? < types) found: {
            const found = slots[type_id.? * columns.len ..][0..columns.len];
            if (!known[type_id.?]) {
                for (columns, found) |column, *slot| slot.* = if (column.name.len == 0)
                    (if (column.index < schema.totalAttributeCount(type_id.?)) column.index else absent)
                else if (schema.attrIndex(type_id.?, column.name)) |slot_index| slot_index else absent;
                known[type_id.?] = true;
            }
            break :found found;
        } else null;
        // The parsed file keeps points and faces packed, without arguments.
        _ = typed.reset(.retain_capacity);
        const unpacked: ?[]const Argument = if (source == .file) try source.file.materializeTypedArgsAt(typed.allocator(), row) else null;
        for (columns, 0..) |column, i| {
            const cell: u32 = @intCast(i * ids.len + entity);
            if (isType(column)) {
                const name = if (by_type != null) schema.entityName(type_id.?) else source.opaqueTypeName(row) orelse continue;
                try writer.set(cell, .{ .eager = .{ .string = name } });
                continue;
            }
            // Outside the schema only positions are known.
            const slot = if (by_type) |found| found[i] else if (column.name.len == 0) column.index else absent;
            const attribute = std.math.cast(u16, slot) orelse continue;
            if (unpacked) |arguments| {
                try writer.set(cell, if (attribute < arguments.len) .{ .eager = arguments[attribute].value } else null);
            } else {
                const value = source.attribute(row, attribute);
                if (value != null or by_type != null) try writer.set(cell, value);
            }
        }
    }
    return .{ .data = writer.finish(), .entity_count = @intCast(ids.len), .column_count = @intCast(columns.len) };
}

/// The first column name that no type in the schema has.
pub fn unknownName(schema: Schema, columns: []const Column) ?[]const u8 {
    for (columns) |column| {
        if (column.name.len == 0 or isType(column)) continue;
        for (0..schema.entityCount()) |type_id| {
            if (schema.attrIndex(@intCast(type_id), column.name) != null) break;
        } else return column.name;
    }
    return null;
}

fn isType(column: Column) bool {
    return std.ascii.eqlIgnoreCase(column.name, "type");
}
