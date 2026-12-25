//! Positional attribute names for common IFC entity types.
//!
//! A pragmatic compatibility table for the C ABI. The browser WASM ABI uses
//! the complete generated metadata in `schema/metadata.zig`.

const std = @import("std");

pub const AttrNames = struct {
    type_name: []const u8,
    names: []const []const u8,
};

pub const SchemaFamily = enum {
    ifc2x,
    ifc4,
    unknown,
};

pub fn schemaFamily(schema_name: []const u8) SchemaFamily {
    if (std.ascii.startsWithIgnoreCase(schema_name, "IFC2X")) return .ifc2x;
    if (std.ascii.startsWithIgnoreCase(schema_name, "IFC4")) return .ifc4;
    return .unknown;
}

/// IFC4 / IFC4X3 attribute names for common entity types.
pub const attr_table = [_]AttrNames{
    .{ .type_name = "IFCWALL", .names = &.{
        "GlobalId",       "OwnerHistory",    "Name",           "Description",
        "ObjectType",     "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    } },
    .{ .type_name = "IFCWALLSTANDARDCASE", .names = &.{
        "GlobalId",       "OwnerHistory",    "Name",           "Description",
        "ObjectType",     "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    } },
    .{ .type_name = "IFCCURTAINWALL", .names = &.{
        "GlobalId",       "OwnerHistory",    "Name",           "Description",
        "ObjectType",     "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    } },
    .{ .type_name = "IFCSLAB", .names = &.{
        "GlobalId",       "OwnerHistory",    "Name",           "Description",
        "ObjectType",     "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    } },
    .{ .type_name = "IFCDOOR", .names = &.{
        "GlobalId",                 "OwnerHistory",    "Name",           "Description",
        "ObjectType",               "ObjectPlacement", "Representation", "Tag",
        "OverallHeight",            "OverallWidth",    "PredefinedType", "OperationType",
        "UserDefinedOperationType",
    } },
    .{ .type_name = "IFCWINDOW", .names = &.{
        "GlobalId",                    "OwnerHistory",    "Name",           "Description",
        "ObjectType",                  "ObjectPlacement", "Representation", "Tag",
        "OverallHeight",               "OverallWidth",    "PredefinedType", "PartitioningType",
        "UserDefinedPartitioningType",
    } },
    .{ .type_name = "IFCSPACE", .names = &.{
        "GlobalId",        "OwnerHistory",    "Name",                  "Description",
        "ObjectType",      "ObjectPlacement", "Representation",        "LongName",
        "CompositionType", "PredefinedType",  "ElevationWithFlooring",
    } },
    .{ .type_name = "IFCPROJECT", .names = &.{
        "GlobalId",               "OwnerHistory", "Name",  "Description",
        "ObjectType",             "LongName",     "Phase", "RepresentationContexts",
        "UnitsInContext",
    } },
    .{ .type_name = "IFCSITE", .names = &.{
        "GlobalId",        "OwnerHistory",    "Name",           "Description",
        "ObjectType",      "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "RefLatitude",     "RefLongitude",   "RefElevation",
        "LandTitleNumber", "SiteAddress",
    } },
    .{ .type_name = "IFCBUILDING", .names = &.{
        "GlobalId",        "OwnerHistory",         "Name",               "Description",
        "ObjectType",      "ObjectPlacement",      "Representation",     "LongName",
        "CompositionType", "ElevationOfRefHeight", "ElevationOfTerrain", "BuildingAddress",
    } },
    .{ .type_name = "IFCBUILDINGSTOREY", .names = &.{
        "GlobalId",        "OwnerHistory",    "Name",           "Description",
        "ObjectType",      "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "Elevation",
    } },
    .{ .type_name = "IFCRELCONTAINEDINSPATIALSTRUCTURE", .names = &.{
        "GlobalId",        "OwnerHistory",      "Name", "Description",
        "RelatedElements", "RelatingStructure",
    } },
    .{ .type_name = "IFCRELAGGREGATES", .names = &.{
        "GlobalId",       "OwnerHistory",   "Name", "Description",
        "RelatingObject", "RelatedObjects",
    } },
};

/// IFC2X2 / IFC2X3 attribute names for the same 13 common entity types.
pub const ifc2x_attr_table = [_]AttrNames{
    .{ .type_name = "IFCWALL", .names = &.{
        "GlobalId",   "OwnerHistory",    "Name",           "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
    } },
    .{ .type_name = "IFCWALLSTANDARDCASE", .names = &.{
        "GlobalId",   "OwnerHistory",    "Name",           "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
    } },
    .{ .type_name = "IFCCURTAINWALL", .names = &.{
        "GlobalId",   "OwnerHistory",    "Name",           "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
    } },
    .{ .type_name = "IFCSLAB", .names = &.{
        "GlobalId",       "OwnerHistory",    "Name",           "Description",
        "ObjectType",     "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    } },
    .{ .type_name = "IFCDOOR", .names = &.{
        "GlobalId",      "OwnerHistory",    "Name",           "Description",
        "ObjectType",    "ObjectPlacement", "Representation", "Tag",
        "OverallHeight", "OverallWidth",
    } },
    .{ .type_name = "IFCWINDOW", .names = &.{
        "GlobalId",      "OwnerHistory",    "Name",           "Description",
        "ObjectType",    "ObjectPlacement", "Representation", "Tag",
        "OverallHeight", "OverallWidth",
    } },
    .{ .type_name = "IFCSPACE", .names = &.{
        "GlobalId",        "OwnerHistory",            "Name",                  "Description",
        "ObjectType",      "ObjectPlacement",         "Representation",        "LongName",
        "CompositionType", "InteriorOrExteriorSpace", "ElevationWithFlooring",
    } },
    .{ .type_name = "IFCPROJECT", .names = &.{
        "GlobalId",               "OwnerHistory", "Name",  "Description",
        "ObjectType",             "LongName",     "Phase", "RepresentationContexts",
        "UnitsInContext",
    } },
    .{ .type_name = "IFCSITE", .names = &.{
        "GlobalId",        "OwnerHistory",    "Name",           "Description",
        "ObjectType",      "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "RefLatitude",     "RefLongitude",   "RefElevation",
        "LandTitleNumber", "SiteAddress",
    } },
    .{ .type_name = "IFCBUILDING", .names = &.{
        "GlobalId",        "OwnerHistory",         "Name",               "Description",
        "ObjectType",      "ObjectPlacement",      "Representation",     "LongName",
        "CompositionType", "ElevationOfRefHeight", "ElevationOfTerrain", "BuildingAddress",
    } },
    .{ .type_name = "IFCBUILDINGSTOREY", .names = &.{
        "GlobalId",        "OwnerHistory",    "Name",           "Description",
        "ObjectType",      "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "Elevation",
    } },
    .{ .type_name = "IFCRELCONTAINEDINSPATIALSTRUCTURE", .names = &.{
        "GlobalId",        "OwnerHistory",      "Name", "Description",
        "RelatedElements", "RelatingStructure",
    } },
    .{ .type_name = "IFCRELAGGREGATES", .names = &.{
        "GlobalId",       "OwnerHistory",   "Name", "Description",
        "RelatingObject", "RelatedObjects",
    } },
};

fn tableLookup(table: []const AttrNames, type_name: []const u8, idx: usize) ?[]const u8 {
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.type_name, type_name)) {
            return if (idx < entry.names.len) entry.names[idx] else null;
        }
    }
    return null;
}

fn tableIndex(table: []const AttrNames, type_name: []const u8, name: []const u8) ?u32 {
    for (table) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.type_name, type_name)) continue;
        for (entry.names, 0..) |candidate, i| {
            if (std.ascii.eqlIgnoreCase(candidate, name)) return @intCast(i);
        }
        return null;
    }
    return null;
}

/// Borrowed name for a schema release family, or null when the slot is unknown
/// or ambiguous across IFC2X and IFC4.
pub fn attributeNameForSchema(schema_name: []const u8, type_name: []const u8, idx: usize) ?[]const u8 {
    return switch (schemaFamily(schema_name)) {
        .ifc2x => tableLookup(&ifc2x_attr_table, type_name, idx),
        .ifc4 => tableLookup(&attr_table, type_name, idx),
        .unknown => {
            const name_2x = tableLookup(&ifc2x_attr_table, type_name, idx) orelse return null;
            const name_4 = tableLookup(&attr_table, type_name, idx) orelse return null;
            return if (std.mem.eql(u8, name_2x, name_4)) name_4 else null;
        },
    };
}

/// Borrowed name for `schema_name`, or positional `_N` written into `scratch` (24 bytes).
pub fn attrNameForSchema(schema_name: []const u8, type_name: []const u8, idx: usize, scratch: []u8) []const u8 {
    if (attributeNameForSchema(schema_name, type_name, idx)) |name| return name;
    const written = std.fmt.bufPrint(scratch, "_{d}", .{idx}) catch return "_?";
    return written;
}

/// Borrowed IFC4 name, or positional `_N` written into `scratch` (24 bytes).
pub fn attrName(type_name: []const u8, idx: usize, scratch: []u8) []const u8 {
    return attrNameForSchema("IFC4", type_name, idx, scratch);
}

comptime {
    const max_digits = std.math.log10_int(@as(usize, 1) << (@typeInfo(usize).int.bits - 1)) + 1;
    const max_positional_len = 1 + max_digits;
    if (max_positional_len > 24) {
        @compileError("attrName scratch buffer too small for usize max; bump it");
    }
}

/// Positional index of `name` in `type_name`'s attribute list for `schema_name`, if known.
pub fn attributeIndexForSchema(schema_name: []const u8, type_name: []const u8, name: []const u8) ?u32 {
    return switch (schemaFamily(schema_name)) {
        .ifc2x => tableIndex(&ifc2x_attr_table, type_name, name),
        .ifc4 => tableIndex(&attr_table, type_name, name),
        .unknown => {
            const idx_2x = tableIndex(&ifc2x_attr_table, type_name, name) orelse return null;
            const idx_4 = tableIndex(&attr_table, type_name, name) orelse return null;
            return if (idx_2x == idx_4) idx_4 else null;
        },
    };
}

/// Positional index of `name` in `type_name`'s IFC4 attribute list, if known.
pub fn attributeIndex(type_name: []const u8, name: []const u8) ?u32 {
    return attributeIndexForSchema("IFC4", type_name, name);
}

test "attribute_names: fallback tables match generated IFC2X3, IFC4, and IFC4X3_ADD2 schemas" {
    const Schema = @import("metadata.zig").Schema;
    try std.testing.expectEqual(attr_table.len, ifc2x_attr_table.len);

    // Every IFC2X fallback row matches generated IFC2X3 schema exactly.
    for (ifc2x_attr_table) |entry| {
        const entity_type = Schema.ifc2x3.entityIndex(entry.type_name) orelse return error.MissingFallbackType;
        for (entry.names, 0..) |expected, idx| {
            const actual = Schema.ifc2x3.attributeNameAt(entity_type, @intCast(idx)) orelse return error.MissingAttribute;
            try std.testing.expectEqualStrings(actual, expected);
            var scratch: [24]u8 = undefined;
            try std.testing.expectEqualStrings(expected, attrNameForSchema("IFC2X2", entry.type_name, idx, &scratch));
            try std.testing.expectEqualStrings(expected, attrNameForSchema("IFC2X2_FINAL", entry.type_name, idx, &scratch));
            try std.testing.expectEqual(@as(?u32, @intCast(idx)), attributeIndexForSchema("IFC2X2", entry.type_name, expected));
        }
        try std.testing.expect(Schema.ifc2x3.attributeNameAt(entity_type, @intCast(entry.names.len)) == null);
        var scratch: [24]u8 = undefined;
        const expected_surplus = try std.fmt.bufPrint(&scratch, "_{d}", .{entry.names.len});
        var out_scratch: [24]u8 = undefined;
        try std.testing.expectEqualStrings(expected_surplus, attrNameForSchema("IFC2X2", entry.type_name, entry.names.len, &out_scratch));
    }

    // Every IFC4 fallback row matches both generated IFC4 and IFC4X3_ADD2 schemas exactly.
    for ([_]Schema{ .ifc4, .ifc4x3_add2 }) |schema| {
        for (attr_table) |entry| {
            const entity_type = schema.entityIndex(entry.type_name) orelse return error.MissingFallbackType;
            for (entry.names, 0..) |expected, idx| {
                const actual = schema.attributeNameAt(entity_type, @intCast(idx)) orelse return error.MissingAttribute;
                try std.testing.expectEqualStrings(actual, expected);
                var scratch: [24]u8 = undefined;
                try std.testing.expectEqualStrings(expected, attrName(entry.type_name, idx, &scratch));
                try std.testing.expectEqualStrings(expected, attrNameForSchema("IFC4X3", entry.type_name, idx, &scratch));
                try std.testing.expectEqual(@as(?u32, @intCast(idx)), attributeIndex(entry.type_name, expected));
            }
            try std.testing.expect(schema.attributeNameAt(entity_type, @intCast(entry.names.len)) == null);
            var scratch: [24]u8 = undefined;
            const expected_surplus = try std.fmt.bufPrint(&scratch, "_{d}", .{entry.names.len});
            var out_scratch: [24]u8 = undefined;
            try std.testing.expectEqualStrings(expected_surplus, attrName(entry.type_name, entry.names.len, &out_scratch));
        }
    }

    // Unknown/custom schemas only expose slots that agree across IFC2X and IFC4.
    var scratch: [24]u8 = undefined;
    try std.testing.expectEqualStrings("LongName", attrNameForSchema("CUSTOM_SCHEMA", "IFCPROJECT", 5, &scratch));
    try std.testing.expectEqualStrings("BuildingAddress", attrNameForSchema("CUSTOM_SCHEMA", "IFCBUILDING", 11, &scratch));
    try std.testing.expectEqualStrings("ElevationWithFlooring", attrNameForSchema("CUSTOM_SCHEMA", "IFCSPACE", 10, &scratch));
    try std.testing.expectEqualStrings("_9", attrNameForSchema("CUSTOM_SCHEMA", "IFCSPACE", 9, &scratch));
    try std.testing.expectEqualStrings("_8", attrNameForSchema("CUSTOM_SCHEMA", "IFCWALL", 8, &scratch));
    try std.testing.expectEqualStrings("_10", attrNameForSchema("CUSTOM_SCHEMA", "IFCDOOR", 10, &scratch));
    try std.testing.expect(attributeIndexForSchema("CUSTOM_SCHEMA", "IFCSPACE", "InteriorOrExteriorSpace") == null);
    try std.testing.expect(attributeIndexForSchema("CUSTOM_SCHEMA", "IFCSPACE", "PredefinedType") == null);
    try std.testing.expectEqual(@as(?u32, 10), attributeIndexForSchema("CUSTOM_SCHEMA", "IFCSPACE", "ElevationWithFlooring"));
}
