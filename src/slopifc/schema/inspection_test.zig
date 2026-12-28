const std = @import("std");
const Schema = @import("metadata.zig").Schema;
const inspection = @import("inspection.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const string = std.testing.expectEqualStrings;
const releases = [_]Schema{ .ifc2x3, .ifc4, .ifc4x3_add2 };

fn checkNames(entity: inspection.Entity, names: []const []const u8) !void {
    try equal(names.len, entity.attributes.len);
    for (entity.attributes, names) |attribute, name| try string(name, attribute.name);
}

test "schema inspection: migration examples, inheritance order and schema-specific declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (releases) |schema| {
        const old = schema == .ifc2x3;
        const latest = schema == .ifc4x3_add2;
        const material = (try inspection.inspect(&arena, schema, "ifcMaTeRial")).?;
        try string("IFCMATERIAL", material.name);
        try expect(!material.abstract);
        try checkNames(material, if (old) &.{"Name"} else &.{ "Name", "Description", "Category" });
        try expect(!material.attributes[0].optional);
        if (old) {
            try expect(material.supertype == null);
        } else {
            try string("IFCMATERIALDEFINITION", material.supertype.?);
            try expect(material.attributes[2].optional);
            try string("IfcLabel", material.attributes[2].typeName);
        }

        const stairs = (try inspection.inspect(&arena, schema, "IfcStairFlight")).?;
        try string(if (latest) "IFCBUILTELEMENT" else "IFCBUILDINGELEMENT", stairs.supertype.?);
        const slots = [_][]const u8{
            "GlobalId", "OwnerHistory",                                 "Name",           "Description", "ObjectType",  "ObjectPlacement", "Representation",
            "Tag",      if (old) "NumberOfRiser" else "NumberOfRisers", "NumberOfTreads", "RiserHeight", "TreadLength", "PredefinedType",
        };
        try checkNames(stairs, slots[0..if (old) 12 else 13]);
        try equal(!old, stairs.attributes[1].optional);
        try equal(.entity, stairs.attributes[1].kind);
        try string("IfcOwnerHistory", stairs.attributes[1].typeName);
        try equal(.number, stairs.attributes[10].kind);
        try string("IfcPositiveLengthMeasure", stairs.attributes[10].typeName);
        if (!old) {
            try equal(.enumeration, stairs.attributes[12].kind);
            try string("IfcStairFlightTypeEnum", stairs.attributes[12].typeName);
        }
        const road = try inspection.inspect(&arena, schema, "IfcRoad");
        try equal(latest, road != null);
        if (road) |entity| try string("Name", entity.attributes[2].name);
        const style = try inspection.inspect(&arena, schema, "IfcWindowStyle");
        try equal(!latest, style != null);
        if (style) |entity| try string("Sizeable", entity.attributes[11].name);
        try equal(old, (try inspection.inspect(&arena, schema, "IfcCalendarDate")) != null);
        try equal(!old, (try inspection.inspect(&arena, schema, "IfcDoorType")) != null);
    }
}

test "schema inspection: roots, empty entities, absent entities and DERIVE redeclarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (releases) |schema| {
        const root = (try inspection.inspect(&arena, schema, "IfcRoot")).?;
        try expect(root.abstract and root.supertype == null);
        const empty = (try inspection.inspect(&arena, schema, "IfcRepresentationItem")).?;
        try equal(0, empty.attributes.len);
        try expect((try inspection.inspect(&arena, schema, "IfcLabel")) == null);
        const edge = (try inspection.inspect(&arena, schema, "IfcOrientedEdge")).?;
        try checkNames(edge, &.{ "EdgeStart", "EdgeEnd", "EdgeElement", "Orientation" });
        for (edge.attributes, 0..) |attribute, index| {
            try equal(index < 2, attribute.derived);
            try expect(!attribute.optional);
        }
        const parent = (try inspection.inspect(&arena, schema, "IfcEdge")).?;
        try expect(!parent.attributes[0].derived);
    }
}

test "schema inspection: aggregate layers, declared aliases, references and SELECT" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (releases) |schema| {
        const grid = (try inspection.inspect(&arena, schema, "IfcGrid")).?.attributes[7];
        try string("IfcGridAxis", grid.typeName);
        try equal(.entity, grid.kind);
        try equal(1, grid.aggregates.len);
        try equal(.list, grid.aggregates[0].kind);
        try expect(grid.aggregates[0].unique);
        try equal(null, grid.aggregates[0].upper);
        const related = (try inspection.inspect(&arena, schema, "IfcRelAggregates")).?.attributes[5];
        try equal(.set, related.aggregates[0].kind);
        try equal(.entity, related.kind);
        const latitude = (try inspection.inspect(&arena, schema, "IfcSite")).?.attributes[9];
        try string("IfcCompoundPlaneAngleMeasure", latitude.typeName);
        try equal(.integer, latitude.kind);
        try equal(3, latitude.aggregates[0].lower.?);
        try equal(4, latitude.aggregates[0].upper.?);
        const value = (try inspection.inspect(&arena, schema, "IfcPropertySingleValue")).?.attributes[2];
        try equal(.select, value.kind);
        try string("IfcValue", value.typeName);
        try equal(0, value.aggregates.len);
        if (schema == .ifc2x3) continue;
        const coords = (try inspection.inspect(&arena, schema, "IfcCartesianPointList3D")).?.attributes[0];
        try string("IfcLengthMeasure", coords.typeName);
        try equal(.number, coords.kind);
        try equal(2, coords.aggregates.len);
        try equal(1, coords.aggregates[0].lower.?);
        try equal(null, coords.aggregates[0].upper);
        try equal(3, coords.aggregates[1].lower.?);
        try equal(3, coords.aggregates[1].upper.?);
    }
}

test "schema inspection: JSON distinguishes an absent entity from an empty one" {
    const allocator = std.testing.allocator;
    const missing = try inspection.entityJson(allocator, .ifc4, "IfcRoad");
    defer allocator.free(missing);
    try string("null", missing);
    const empty = try inspection.entityJson(allocator, .ifc4, "IfcRepresentationItem");
    defer allocator.free(empty);
    try string(
        \\{"name":"IFCREPRESENTATIONITEM","abstract":true,"supertype":null,"attributes":[]}
    , empty);
}
