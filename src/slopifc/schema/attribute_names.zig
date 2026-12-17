//! Positional attribute names for common IFC entity types.
//!
//! A pragmatic compatibility table for the C ABI. The browser WASM ABI uses
//! the complete generated metadata in `schema/metadata.zig`.

const std = @import("std");

pub const AttrNames = struct {
    type_name: []const u8,
    names: []const []const u8,
};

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
        "GlobalId",        "OwnerHistory",            "Name",           "Description",
        "ObjectType",      "ObjectPlacement",         "Representation", "LongName",
        "CompositionType", "InteriorOrExteriorSpace", "Elevation",
    } },
    .{ .type_name = "IFCPROJECT", .names = &.{
        "GlobalId", "OwnerHistory", "Name",                   "Description",
        "LongName", "Phase",        "RepresentationContexts", "UnitsInContext",
    } },
    .{ .type_name = "IFCSITE", .names = &.{
        "GlobalId",        "OwnerHistory",    "Name",           "Description",
        "ObjectType",      "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "RefLatitude",     "RefLongitude",   "RefElevation",
        "LandTitleNumber", "SiteAddress",
    } },
    .{ .type_name = "IFCBUILDING", .names = &.{
        "GlobalId",        "OwnerHistory",    "Name",            "Description",
        "ObjectType",      "ObjectPlacement", "Representation",  "LongName",
        "CompositionType", "Elevation",       "BuildingAddress",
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

/// Borrowed name, or positional `_N` written into `scratch` (24 bytes).
pub fn attrName(type_name: []const u8, idx: usize, scratch: []u8) []const u8 {
    for (attr_table) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.type_name, type_name)) {
            if (idx < entry.names.len) return entry.names[idx];
            break;
        }
    }
    const written = std.fmt.bufPrint(scratch, "_{d}", .{idx}) catch return "_?";
    return written;
}

comptime {
    const max_digits = std.math.log10_int(@as(usize, 1) << (@typeInfo(usize).int.bits - 1)) + 1;
    const max_positional_len = 1 + max_digits;
    if (max_positional_len > 24) {
        @compileError("attrName scratch buffer too small for usize max; bump it");
    }
}

/// Positional index of `name` in `type_name`'s attribute list, if known.
pub fn attributeIndex(type_name: []const u8, name: []const u8) ?u32 {
    for (attr_table) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.type_name, type_name)) continue;
        for (entry.names, 0..) |candidate, i| {
            if (std.ascii.eqlIgnoreCase(candidate, name)) return @intCast(i);
        }
        return null;
    }
    return null;
}
