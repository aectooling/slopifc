//! Every profile type through the mapper and through each solid that sweeps it.
const std = @import("std");
const geom = @import("geom.zig");
const mapping = @import("mapping.zig");
const diag = @import("diagnostics.zig");
const parser = @import("../parser/parser.zig");
const step = @import("../testing/step_fixture.zig");
const vec = @import("vec.zig");
const a = std.testing.allocator;
const pi = std.math.pi;
const fine = @import("curve_quality.zig").Resolved{ .chord_error = 1e-5, .max_angle = 0.1, .max_segments = 4096 };

const Point = [2]f64;
const Expected = struct { area: f64, min: Point, max: Point, holes: usize = 0 };

fn document(comptime schema: []const u8, comptime profile: []const u8) []const u8 {
    return step.document(schema, &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((0.3,0.7));",
        "#3=IFCDIRECTION((0.,1.));",
        // Quarter turn about a shifted origin: (x, y) -> (0.3 - y, 0.7 + x).
        "#4=IFCAXIS2PLACEMENT2D(#2,#3);",
        "#5=IFCDIRECTION((-1.,0.));",
        "#6=IFCCARTESIANPOINT((0.5,0.));",
        "#7=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#8=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
        "#9=IFCMEASUREWITHUNIT(IFCPLANEANGLEMEASURE(0.017453292519943295),#8);",
        "#10=IFCDIMENSIONALEXPONENTS(0,0,0,0,0,0,0);",
        "#11=IFCCONVERSIONBASEDUNIT(#10,.PLANEANGLEUNIT.,'DEGREE',#9);",
        "#12=IFCUNITASSIGNMENT((#7,#11));",
        "#13=IFCPROJECT('project',$,$,$,$,$,$,$,#12);",
        profile,
        "#100=IFCEXTRUDEDAREASOLID(#20,$,#1,1.);",
    });
}

fn signedArea(loop: []const [3]f64) f64 {
    return vec.newellNormal(loop)[2] / 2;
}

fn expectProfile(comptime schema: []const u8, comptime profile: []const u8, expected: Expected) !void {
    errdefer std.debug.print("profile: {s} {s}\n", .{ schema, profile });
    var file = try parser.parseBytes(a, document(schema, profile), "profile.ifc");
    defer file.deinit();
    const solid = file.byId(100).?;
    var issues: diag.Issues = .{};
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const voided = try mapping.mapExtrudedWithVoidsWithQuality(&file, arena, solid, &issues, fine);
    try std.testing.expectEqual(expected.holes != 0, voided != null);
    try std.testing.expectEqual(expected.holes != 0, geom.hasVoidedProfile(&file, solid));
    const outer = if (voided) |v| v.outer_loop else (try mapping.mapExtrudedAreaSolidWithQuality(&file, arena, solid, &issues, fine)).?.extrude.base_loop;
    try std.testing.expectEqual(0, issues.bits);
    var area = @abs(signedArea(outer));
    if (voided) |v| {
        try std.testing.expectEqual(expected.holes, v.inner_loops.len);
        for (v.inner_loops) |loop| area -= @abs(signedArea(loop));
    }
    try std.testing.expectApproxEqAbs(expected.area, area, 2e-4);
    var min: Point = @splat(std.math.inf(f64));
    var max: Point = @splat(-std.math.inf(f64));
    for (outer) |p| for (0..2) |k| {
        min[k] = @min(min[k], p[k]);
        max[k] = @max(max[k], p[k]);
    };
    for (0..2) |k| {
        try std.testing.expectApproxEqAbs(expected.min[k], min[k], 2e-3);
        try std.testing.expectApproxEqAbs(expected.max[k], max[k], 2e-3);
    }
}

const l_corner = 1.0 - pi / 4.0;

test "L, T, rounded rectangle and ellipse profiles are centred on their bounding box" {
    const l_area = 0.56 + l_corner * (0.25 * 0.25 - 2 * 0.1 * 0.1);
    const t_area = 1.24 + l_corner * (2 * 0.25 * 0.25 - 2 * 0.1 * 0.1 - 2 * 0.05 * 0.05);
    // Position is mandatory in IFC2X3, where trailing centres of gravity follow.
    try expectProfile("IFC2X3", "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,#4,2.,1.,0.2,0.25,0.1,$,0.3,0.6);", .{ .area = l_area, .min = .{ -0.7, 0.2 }, .max = .{ 1.3, 1.2 } });
    try expectProfile("IFC2X3", "#20=IFCTSHAPEPROFILEDEF(.AREA.,$,#4,2.,3.,0.2,0.3,0.25,0.1,0.05,$,$,0.4);", .{ .area = t_area, .min = .{ -0.7, -0.8 }, .max = .{ 1.3, 2.2 } });
    inline for (.{ "IFC4", "IFC4X3_ADD2" }) |schema| {
        try expectProfile(schema, "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.25,0.1,0.);", .{ .area = l_area, .min = .{ -0.5, -1 }, .max = .{ 0.5, 1 } });
        try expectProfile(schema, "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,$,0.2,$,$,$);", .{ .area = 0.76, .min = .{ -1, -1 }, .max = .{ 1, 1 } });
        try expectProfile(schema, "#20=IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,0.2,0.3,0.25,0.1,0.05,$,$);", .{ .area = t_area, .min = .{ -1.5, -1 }, .max = .{ 1.5, 1 } });
        try expectProfile(schema, "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,#4,2.,1.,0.25);", .{ .area = 2 - 4 * l_corner * 0.0625, .min = .{ -0.2, -0.3 }, .max = .{ 0.8, 1.7 } });
        try expectProfile(schema, "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,0.);", .{ .area = 2, .min = .{ -1, -0.5 }, .max = .{ 1, 0.5 } });
        try expectProfile(schema, "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,0.5);", .{ .area = 1 + pi / 4.0, .min = .{ -1, -0.5 }, .max = .{ 1, 0.5 } });
        try expectProfile(schema, "#20=IFCELLIPSEPROFILEDEF(.AREA.,$,#4,2.,1.);", .{ .area = 2 * pi, .min = .{ -0.7, -1.3 }, .max = .{ 1.3, 2.7 } });
        try expectProfile(schema, "#20=IFCELLIPSEPROFILEDEF(.AREA.,$,$,1.,2.);", .{ .area = 2 * pi, .min = .{ -1, -2 }, .max = .{ 1, 2 } });
    }
}

test "section slopes use the file's plane-angle unit" {
    const k: f64 = @tan(5.0 * pi / 180.0);
    const u = (0.2 + k * 1.8 - k * k * 1.0) / (1 - k * k);
    const v = (0.2 + k * 0.8 - k * k * 2.0) / (1 - k * k);
    // Fan from the outer corner to (1, 0), (1, .2), (u, v), (.2, 2), (0, 2).
    const area = (0.2 + (v - 0.2 * u) + (2 * u - 0.2 * v) + 0.4) / 2;
    try expectProfile("IFC4", "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,$,$,5.);", .{ .area = area, .min = .{ -0.5, -1 }, .max = .{ 0.5, 1 } });
}

test "whole circles and ellipses bound arbitrary profiles and their voids" {
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |schema| {
        try expectProfile(schema, "#21=IFCCIRCLE(#4,1.);\n#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);", .{ .area = pi, .min = .{ -0.7, -0.3 }, .max = .{ 1.3, 1.7 } });
        try expectProfile(schema, "#21=IFCELLIPSE(#4,2.,1.);\n#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);", .{ .area = 2 * pi, .min = .{ -0.7, -1.3 }, .max = .{ 1.3, 2.7 } });
        try expectProfile(schema, "#21=IFCELLIPSE(#4,2.,1.);\n#22=IFCELLIPSE(#4,1.,0.5);\n#20=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(#22));", .{ .area = 1.5 * pi, .min = .{ -0.7, -1.3 }, .max = .{ 1.3, 2.7 }, .holes = 1 });
        // 3D placement with its axis down: x along +y, y along +x.
        try expectProfile(schema, "#21=IFCCARTESIANPOINT((0.3,0.7,0.));\n#22=IFCDIRECTION((0.,0.,-1.));\n#23=IFCDIRECTION((0.,1.,0.));\n#24=IFCAXIS2PLACEMENT3D(#21,#22,#23);\n" ++
            "#25=IFCELLIPSE(#24,2.,1.);\n#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#25);", .{ .area = 2 * pi, .min = .{ -0.7, -1.3 }, .max = .{ 1.3, 2.7 } });
    }
}

const mirror = "#30=IFCCARTESIANTRANSFORMATIONOPERATOR2D(#5,#3,#6,1.);\n";
const stretch = "#31=IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM(#3,$,#6,2.,0.5);\n";

test "derived profiles transform outer and inner loops, mirrored and nested" {
    // x -> 0.5 - x
    try expectProfile("IFC4", mirror ++ "#21=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,$,$,$);\n#20=IFCDERIVEDPROFILEDEF(.AREA.,$,#21,#30,$);", .{ .area = 0.56, .min = .{ 0, -1 }, .max = .{ 1, 1 } });
    // (x, y) -> (0.5 - 0.5 y, 2 x)
    try expectProfile("IFC4", stretch ++ "#21=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,4.,2.,0.25,$,$);\n#20=IFCDERIVEDPROFILEDEF(.AREA.,$,#21,#31,$);", .{ .area = 8 - 3.5 * 1.5, .min = .{ 0, -4 }, .max = .{ 1, 4 }, .holes = 1 });
    // Outer operator applied last: (x, y) -> (0.5 - 0.5 y, 2 (0.5 - x))
    try expectProfile("IFC2X3", mirror ++ stretch ++ "#21=IFCELLIPSE(#4,2.,1.);\n#22=IFCELLIPSE(#4,1.,0.5);\n#23=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(#22));\n" ++
        "#24=IFCDERIVEDPROFILEDEF(.AREA.,$,#23,#30,$);\n#20=IFCDERIVEDPROFILEDEF(.AREA.,$,#24,#31,$);", .{ .area = 1.5 * pi, .min = .{ -0.85, -1.6 }, .max = .{ 1.15, 2.4 }, .holes = 1 });
}

test "a mirrored derived profile keeps the winding of its parent's loops" {
    var file = try parser.parseBytes(a, document("IFC4", mirror ++ "#21=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,1.,0.25);\n#20=IFCDERIVEDPROFILEDEF(.AREA.,$,#21,#30,$);"), "mirror.ifc");
    defer file.deinit();
    const mapped = (try mapping.mapExtrudedWithVoidsWithQuality(&file, a, file.byId(100).?, null, fine)).?;
    defer mapped.deinit(a);
    try std.testing.expect(signedArea(mapped.outer_loop) > 0);
    try std.testing.expect(signedArea(mapped.inner_loops[0]) > 0);
}

fn expectRejected(comptime profile: []const u8, detail: diag.Detail) !void {
    errdefer std.debug.print("profile: {s}\n", .{profile});
    var file = try parser.parseBytes(a, document("IFC4", profile), "invalid.ifc");
    defer file.deinit();
    var issues: diag.Issues = .{};
    const voided = try mapping.mapExtrudedWithVoidsWithQuality(&file, a, file.byId(100).?, &issues, null);
    try std.testing.expect(voided == null);
    const node = mapping.mapExtrudedAreaSolidWithQuality(&file, a, file.byId(100).?, &issues, null) catch |err| {
        try std.testing.expectEqual(error.MalformedGeometry, err);
        return std.testing.expectEqual(.invalid_attribute, detail);
    };
    try std.testing.expect(node == null);
    try std.testing.expectEqual(detail, issues.cause_details[0]);
}

test "invalid profile parameters are reported, never drawn" {
    inline for (.{
        "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,1.,$,$,$);",
        "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,-0.1,$,$);",
        "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,'wide',0.2,$,$,$);",
        "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,$,$,60.);",
        "#20=IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,3.,0.3,$,$,$,$,$);",
        "#20=IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,0.2,2.,$,$,$,$,$);",
        "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,0.6);",
        "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,-0.1);",
        "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,$);",
        "#20=IFCELLIPSEPROFILEDEF(.AREA.,$,$,2.,0.);",
    }) |profile| try expectRejected(profile, .invalid_dimension);
    // Cycles, missing references and unusable operators or conics.
    try expectRejected(mirror ++ "#20=IFCDERIVEDPROFILEDEF(.AREA.,$,#20,#30,$);", .depth_limit);
    try expectRejected(mirror ++ "#20=IFCDERIVEDPROFILEDEF(.AREA.,$,#99,#30,$);", .missing_reference);
    try expectRejected("#21=IFCELLIPSEPROFILEDEF(.AREA.,$,$,2.,1.);\n#20=IFCDERIVEDPROFILEDEF(.AREA.,$,#21,#4,$);", .invalid_attribute);
    try expectRejected("#21=IFCCIRCLE(#4,0.);\n#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);", .invalid_attribute);
    try expectRejected("#22=IFCCARTESIANPOINT((0.,0.,0.));\n#23=IFCDIRECTION((1.,0.,0.));\n#24=IFCDIRECTION((0.,1.,0.));\n#25=IFCAXIS2PLACEMENT3D(#22,#23,#24);\n" ++
        "#21=IFCCIRCLE(#25,1.);\n#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);", .unsupported_curve);
}

test "radii that do not fit keep a sharp section and say so" {
    var file = try parser.parseBytes(a, document("IFC4", "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.9,$,$);"), "radius.ifc");
    defer file.deinit();
    var issues: diag.Issues = .{};
    const node = (try mapping.mapExtrudedAreaSolidWithQuality(&file, a, file.byId(100).?, &issues, null)).?;
    defer a.free(node.extrude.base_loop);
    try std.testing.expectEqual(6, node.extrude.base_loop.len);
    try std.testing.expect(issues.has(.unsupported_item));
}

/// Volume of the one product, prepared without a report: an incomplete part
/// would be an error here.
fn productVolume(comptime schema: []const u8, comptime lines: []const u8, comptime item: []const u8) !f64 {
    errdefer std.debug.print("item: {s} {s}\n", .{ lines, item });
    const source = step.document(schema, &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((0.,0.,0.));",
        "#3=IFCAXIS2PLACEMENT3D(#2,$,$);",
        "#4=IFCCARTESIANPOINT((0.,0.));",
        "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#6=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
        "#7=IFCUNITASSIGNMENT((#5,#6));",
        "#8=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#3,$);",
        "#9=IFCPROJECT('project',$,$,$,$,$,$,(#8),#7);",
        "#10=IFCLOCALPLACEMENT($,#3);",
        "#11=IFCDIRECTION((-1.,0.));",
        "#12=IFCDIRECTION((0.,1.));",
        "#13=IFCCARTESIANTRANSFORMATIONOPERATOR2D(#11,#12,#4,1.);",
        "#14=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.25,0.1,$);",
        "#15=IFCDERIVEDPROFILEDEF(.AREA.,$,#14,#13,$);",
        lines,
        "#100=IFCSHAPEREPRESENTATION(#8,'Body','SolidModel',(" ++ item ++ "));",
        "#101=IFCPRODUCTDEFINITIONSHAPE($,$,(#100));",
        "#102=IFCBUILDINGELEMENTPROXY('product',$,$,$,$,#10,#101,$,$);",
    });
    var file = try parser.parseBytes(a, source, "product.ifc");
    defer file.deinit();
    var context = try geom.PreparationContext.init(a, &file);
    defer context.deinit();
    context.curve_quality = .{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };
    const groups = (try geom.walkElementGrouped(&context, &file, a, file.byId(102).?, .{}, false)) orelse return error.TestUnexpectedResult;
    defer {
        for (groups) |*g| g.mesh.deinit();
        a.free(groups);
    }
    var volume: f64 = 0;
    for (groups) |g| for (0..g.mesh.nt) |i| {
        var p: [3][3]f64 = undefined;
        for (&p, g.mesh.tris[3 * i ..][0..3]) |*q, v| for (q, g.mesh.verts[3 * v ..][0..3]) |*x, stored| {
            x.* = stored;
        };
        volume += vec.dot(p[0], vec.cross(p[1], p[2])) / 6;
    };
    return volume;
}

test "every solid that sweeps a profile takes the new ones" {
    const l_area = 0.56 + l_corner * (0.25 * 0.25 - 2 * 0.1 * 0.1);
    const host = "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,4.);\n#21=IFCEXTRUDEDAREASOLID(#20,$,#1,1.);\n";
    const Case = struct { []const u8, []const u8, f64 };
    inline for ([_]Case{
        // Concave, mirrored and convex Boolean cutters.
        .{ host ++ "#22=IFCEXTRUDEDAREASOLID(#14,$,#1,1.);\n#23=IFCBOOLEANRESULT(.DIFFERENCE.,#21,#22);", "#23", 16 - l_area },
        .{ host ++ "#22=IFCEXTRUDEDAREASOLID(#15,$,#1,1.);\n#23=IFCBOOLEANRESULT(.DIFFERENCE.,#21,#22);", "#23", 16 - l_area },
        .{ host ++ "#24=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,0.25);\n#22=IFCEXTRUDEDAREASOLID(#24,$,#1,1.);\n#23=IFCBOOLEANRESULT(.DIFFERENCE.,#21,#22);", "#23", 16 - 2 + l_corner * 0.25 },
        // First operand, cut at half its height.
        .{ "#22=IFCEXTRUDEDAREASOLID(#14,$,#1,2.);\n#23=IFCCARTESIANPOINT((0.,0.,1.));\n#24=IFCDIRECTION((0.6,0.,0.8));\n#25=IFCAXIS2PLACEMENT3D(#23,$,$);\n#26=IFCPLANE(#25);\n" ++
            "#27=IFCHALFSPACESOLID(#26,.F.);\n#28=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#22,#27);", "#28", l_area },
        // Quarter revolution about an axis two metres left: radius 2 to the centroid.
        .{ "#22=IFCELLIPSEPROFILEDEF(.AREA.,$,$,1.,0.5);\n#23=IFCCARTESIANPOINT((-2.,0.,0.));\n#24=IFCDIRECTION((0.,1.,0.));\n#25=IFCAXIS1PLACEMENT(#23,#24);\n#26=IFCREVOLVEDAREASOLID(#22,$,#25,1.5707963267948966);", "#26", 0.5 * pi * pi },
        // Tapers: to a derived profile and to a smaller section of the same kind.
        .{ "#22=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#4,0.5);\n#23=IFCDERIVEDPROFILEDEF(.AREA.,$,#15,#22,$);\n#24=IFCEXTRUDEDAREASOLIDTAPERED(#15,$,#1,3.,#23);", "#24", l_area * (1 + 0.5 + 0.25) },
        .{ "#22=IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,0.2,0.3,$,$,$,$,$);\n#23=IFCTSHAPEPROFILEDEF(.AREA.,$,$,1.,1.5,0.1,0.15,$,$,$,$,$);\n#24=IFCEXTRUDEDAREASOLIDTAPERED(#22,$,#1,3.,#23);", "#24", 1.24 * 1.75 },
        // Voids that are conics or derived, directly and through a map.
        .{ "#22=IFCAXIS2PLACEMENT2D(#4,$);\n#23=IFCCIRCLE(#22,1.);\n#24=IFCCIRCLE(#22,0.5);\n#25=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#23,(#24));\n#26=IFCDERIVEDPROFILEDEF(.AREA.,$,#25,#13,$);\n" ++
            "#27=IFCEXTRUDEDAREASOLID(#25,$,#1,1.);\n#28=IFCEXTRUDEDAREASOLID(#26,$,#1,1.);\n#29=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#27,#28));\n#30=IFCREPRESENTATIONMAP(#3,#29);\n" ++
            "#31=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#2,1.,$);\n#32=IFCMAPPEDITEM(#30,#31);", "#32", 1.5 * pi },
    }) |case| {
        const volume = try productVolume("IFC4X3_ADD2", case[0], case[1]);
        try std.testing.expectApproxEqRel(case[2], volume, 5e-3);
    }
}

test "a voided cutter derived from a hollow section leaves its core" {
    const volume = try productVolume("IFC4", "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,4.);\n#21=IFCEXTRUDEDAREASOLID(#20,$,#1,1.);\n" ++
        "#22=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,2.,1.,0.25,$,$);\n#23=IFCDERIVEDPROFILEDEF(.AREA.,$,#22,#13,$);\n" ++
        "#24=IFCEXTRUDEDAREASOLID(#23,$,#1,1.);\n#25=IFCBOOLEANRESULT(.DIFFERENCE.,#21,#24);", "#25");
    try std.testing.expectApproxEqAbs(16 - 2 + 0.75, volume, 1e-5);
}
