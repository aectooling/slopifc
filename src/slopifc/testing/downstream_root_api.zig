const std = @import("std");
const slopifc = @import("slopifc");

fn expectOnlyDeclarations(comptime Namespace: type, comptime expected: []const []const u8) !void {
    const declarations = comptime std.meta.declarations(Namespace);
    try std.testing.expectEqual(expected.len, declarations.len);
    inline for (declarations) |declaration| {
        comptime var found = false;
        inline for (expected) |name| {
            if (comptime std.mem.eql(u8, declaration, name)) found = true;
        }
        try std.testing.expect(found);
    }
}

test "library root exposes the supported API" {
    _ = slopifc.analytic.Context.query;
    _ = slopifc.version;
    _ = slopifc.parser.parseBytes;
    _ = slopifc.schema.forName;
    _ = slopifc.semantic.SemanticRelationIndex;
    _ = slopifc.geom.walkElementGrouped;
    _ = slopifc.geom.walkElementGroupedForRender;
    _ = slopifc.geom.ItemMesh;
    _ = slopifc.geom.PreparationContext;
    _ = slopifc.geom.ConvertGeomOptions;
    _ = slopifc.geometry_batches.Iterator;
    _ = slopifc.serializers.obj.write;
    _ = slopifc.conversion.write;
    _ = slopifc.validator.validate;
    _ = slopifc.geometry_report.writeJson;
    _ = slopifc.georeferencing.read;

    try expectOnlyDeclarations(slopifc, &.{
        "analytic",
        "clash",
        "conversion",
        "geom",
        "geometry_report",
        "geometry_batches",
        "georeferencing",
        "parser",
        "schema",
        "semantic",
        "serializers",
        "validator",
        "version",
    });
    try expectOnlyDeclarations(slopifc.geom, &.{
        "AnalyticExtrude",
        "ConvertGeomOptions",
        "Error",
        "ItemMesh",
        "Mesh",
        "PreparationContext",
        "curve_quality",
        "diagnostics",
        "profile_curves",
        "scope",
        "targetAllocator",
        "tessellateBareExtrudedSolid",
        "tessellateBareExtrudedSolidWithQuality",
        "walkAnalytical",
        "walkElementGrouped",
        "walkElementGroupedForRender",
    });
}
