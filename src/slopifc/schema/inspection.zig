//! Model-independent entity declarations in STEP argument order.
const std = @import("std");
const Schema = @import("metadata.zig").Schema;
const vt = @import("validation_types.zig");

pub const Entity = struct {
    /// Entity identifiers follow the generated registry's uppercase spelling.
    name: []const u8,
    abstract: bool,
    supertype: ?[]const u8,
    attributes: []const Attribute,
};

pub const Attribute = struct {
    name: []const u8,
    optional: bool,
    /// An inherited slot redeclared in DERIVE still takes a STEP argument (*).
    derived: bool,
    /// EXPRESS identifier, retaining aliases such as IfcLengthMeasure.
    typeName: []const u8,
    /// Resolved element kind, including for a named aggregate.
    kind: vt.Kind,
    /// Outermost first. Empty for scalars, references, enumerations and SELECTs.
    aggregates: []const Aggregate,
};

pub const Aggregate = struct {
    kind: vt.Kind,
    lower: ?i32,
    upper: ?i32,
    unique: bool,
};

/// A null declaration means the schema has no such entity. A known entity
/// with no explicit slots has an empty attributes slice. Strings are borrowed
/// from the schema, and all returned slices live at least as long as arena.
pub fn inspect(arena: *std.heap.ArenaAllocator, schema: Schema, name: []const u8) !?Entity {
    const id = schema.entityIndex(name) orelse return null;
    const table = schema.validationTable();
    const derived = schema.derivedSlotMask(id);
    const allocator = arena.allocator();
    const attributes = try allocator.alloc(Attribute, schema.totalAttributeCount(id));
    for (attributes, 0..) |*attribute, index| {
        const slot: u16 = @intCast(index);
        // The generated base type strips just the outer LIST/SET: e.g.
        // "UNIQUE IfcGridAxis" or "LIST [3:3] OF IfcLengthMeasure".
        const base = schema.attributeTypeNameAt(id, slot) orelse return error.UnsupportedSchema;
        const type_name = if (std.mem.findScalarLast(u8, base, ' ')) |i| base[i + 1 ..] else base;
        var node = table.node(schema.validationTypeAt(id, slot));
        var aggregates: std.ArrayList(Aggregate) = .empty;
        while (switch (node.kind) {
            .list, .set, .array, .bag => true,
            else => false,
        }) {
            try aggregates.append(allocator, .{
                .kind = node.kind,
                .lower = if (node.lower == -1) null else node.lower,
                .upper = if (node.upper == -1) null else node.upper,
                .unique = node.flags & vt.unique != 0,
            });
            node = table.node(node.target);
        }
        attribute.* = .{
            .name = schema.attributeNameAt(id, slot) orelse return error.UnsupportedSchema,
            .optional = schema.attributeOptionalAt(id, slot),
            .derived = index < 64 and derived & (@as(u64, 1) << @intCast(index)) != 0,
            .typeName = type_name,
            .kind = node.kind,
            .aggregates = aggregates.items,
        };
    }
    return .{
        .name = schema.entityName(id),
        .abstract = schema.isAbstract(id),
        .supertype = if (schema.supertypeIndex(id)) |parent| schema.entityName(parent) else null,
        .attributes = attributes,
    };
}

/// Native schema-query payload. Does not change the existing edit layout ABI.
pub fn entityJson(allocator: std.mem.Allocator, schema: Schema, name: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return std.json.Stringify.valueAlloc(allocator, try inspect(&arena, schema, name), .{});
}

test {
    _ = @import("inspection_test.zig");
}
