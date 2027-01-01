//! Every profile type through the mapper and through each solid that sweeps it.
const std = @import("std");
const geom = @import("geom.zig");
const mapping = @import("mapping.zig");
const diag = @import("diagnostics.zig");
const parser = @import("../parser/parser.zig");
const step = @import("../testing/step_fixture.zig");
const vec = @import("vec.zig");
const native = @import("../native_geometry.zig");
const scope = @import("prepared_geometry.zig").prepare_flag_scope_building;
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
        "#20=IFCUSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.2,$,$,40.);",
        "#20=IFCZSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,1.,0.2,$,$);",
        "#20=IFCCSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.1,1.,$);",
        "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,1.,$,$,$);",
        "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,-0.1,$,$);",
        "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,'wide',0.2,$,$,$);",
        "#20=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,$,$,60.);",
        "#20=IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,3.,0.3,$,$,$,$,$);",
        "#20=IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,0.2,2.,$,$,$,$,$);",
        "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,0.6);",
        "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,-0.1);",
        "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,0.);",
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

/// One product holding `item`.
fn product(comptime schema: []const u8, comptime lines: []const u8, comptime item: []const u8) []const u8 {
    return step.document(schema, &.{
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
}

/// Its meshes, prepared without a report: an incomplete part would be an error.
const Groups = struct {
    items: []geom.ItemMesh,

    fn init(comptime schema: []const u8, comptime lines: []const u8, comptime item: []const u8) !Groups {
        var file = try parser.parseBytes(a, product(schema, lines, item), "product.ifc");
        defer file.deinit();
        var context = try geom.PreparationContext.init(a, &file);
        defer context.deinit();
        context.curve_quality = .{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };
        return .{ .items = (try geom.walkElementGrouped(&context, &file, a, file.byId(102).?, .{}, false)) orelse return error.TestUnexpectedResult };
    }

    fn deinit(self: *Groups) void {
        for (self.items) |*g| g.mesh.deinit();
        a.free(self.items);
    }

    fn volume(self: Groups) f64 {
        var sum: f64 = 0;
        for (self.items) |g| for (0..g.mesh.nt) |i| {
            var p: [3][3]f64 = undefined;
            for (&p, g.mesh.tris[3 * i ..][0..3]) |*q, v| for (q, g.mesh.verts[3 * v ..][0..3]) |*x, stored| {
                x.* = stored;
            };
            sum += vec.dot(p[0], vec.cross(p[1], p[2])) / 6;
        };
        return sum;
    }
};

fn productVolume(comptime schema: []const u8, comptime lines: []const u8, comptime item: []const u8) !f64 {
    errdefer std.debug.print("item: {s} {s}\n", .{ lines, item });
    var groups = try Groups.init(schema, lines, item);
    defer groups.deinit();
    return groups.volume();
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

test "conics must lie in the profile plane on a valid placement" {
    const origin = "#22=IFCDIRECTION((0.,0.,1.));\n#23=IFCDIRECTION((1.,0.,0.));\n";
    const circle = "#21=IFCCIRCLE(#24,2.);\n#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);";
    // A 3D placement in the plane, up to export noise.
    inline for (.{ "0.", "1.E-9" }) |z| try expectProfile("IFC4", origin ++ "#25=IFCCARTESIANPOINT((0.3,0.7," ++ z ++ "));\n#24=IFCAXIS2PLACEMENT3D(#25,#22,#23);\n" ++ circle, .{ .area = 4 * pi, .min = .{ -1.7, -1.3 }, .max = .{ 2.3, 2.7 } });
    // Parallel to the plane but above it, and tilted out of it.
    try expectRejected(origin ++ "#25=IFCCARTESIANPOINT((0.3,0.7,0.5));\n#24=IFCAXIS2PLACEMENT3D(#25,#22,#23);\n" ++ circle, .unsupported_curve);
    try expectRejected("#22=IFCDIRECTION((0.,0.1,1.));\n#23=IFCDIRECTION((1.,0.,0.));\n#25=IFCCARTESIANPOINT((0.3,0.7,0.));\n#24=IFCAXIS2PLACEMENT3D(#25,#22,#23);\n" ++ circle, .unsupported_curve);
    inline for (.{
        // Not a placement, or a missing one.
        "#24=IFCAXIS1PLACEMENT(#2,#3);\n",
        "#24=IFCCARTESIANPOINT((0.,0.));\n",
        "",
        // Unusable origin or directions.
        "#24=IFCAXIS2PLACEMENT2D(#3,$);\n",
        "#24=IFCAXIS2PLACEMENT2D(#99,$);\n",
        "#24=IFCAXIS2PLACEMENT2D(#2,#2);\n",
        "#24=IFCAXIS2PLACEMENT2D(#2,#99);\n",
        "#25=IFCDIRECTION((0.,0.));\n#24=IFCAXIS2PLACEMENT2D(#2,#25);\n",
        "#22=IFCDIRECTION((0.,0.,1.));\n#25=IFCCARTESIANPOINT((0.,0.,0.));\n#24=IFCAXIS2PLACEMENT3D(#25,#22,#22);\n",
    }) |placement| try expectRejected(placement ++ circle, .invalid_attribute);
}

const revolution_axis = "#40=IFCCARTESIANPOINT((-3.,0.,0.));\n#41=IFCDIRECTION((0.,1.,0.));\n#42=IFCAXIS1PLACEMENT(#40,#41);\n";
const hollow_circle = "#20=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,1.,0.25);\n";
const hollow_rectangle = "#20=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.1,0.25);\n";

test "revolutions keep their voids through full and partial turns" {
    const ring_area = pi * (1 - 0.75 * 0.75);
    const Case = struct { []const u8, f64 };
    inline for ([_]Case{
        .{ hollow_circle, ring_area },
        .{ "#19=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,1.,0.25);\n#20=IFCDERIVEDPROFILEDEF(.AREA.,$,#19,#13,$);\n", ring_area },
        .{ hollow_rectangle, 2 - 4 * l_corner * 0.0625 - (1.6 * 0.6 - 4 * l_corner * 0.01) },
        // Two voids of opposite winding, the same distance either side of the centre.
        .{ "#16=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(-1.,1.),(-0.5,0.2),(0.5,0.2),(0.5,0.6),(-0.5,0.6),(-0.5,-0.6),(-0.5,-0.2),(0.5,-0.2),(0.5,-0.6)),$);\n" ++
            "#17=IFCINDEXEDPOLYCURVE(#16,(IFCLINEINDEX((1,2,3,4,1))),$);\n#18=IFCINDEXEDPOLYCURVE(#16,(IFCLINEINDEX((5,6,7,8,5))),$);\n#19=IFCINDEXEDPOLYCURVE(#16,(IFCLINEINDEX((9,10,11,12,9))),$);\n" ++
            "#20=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#17,(#18,#19));\n", 4 - 0.8 },
    }) |case| inline for (.{ .{ "6.283185307179586", 2 * pi }, .{ "1.5707963267948966", pi / 2.0 } }) |turn| {
        const volume = try productVolume("IFC4X3_ADD2", case[0] ++ revolution_axis ++ "#50=IFCREVOLVEDAREASOLID(#20,$,#42," ++ turn[0] ++ ");", "#50");
        // Pappus: the centroid travels at radius 3.
        try std.testing.expectApproxEqRel(case[1] * 3 * turn[1], volume, 6e-3);
    };
}

test "a revolved void outside its outline is refused" {
    const profile = "#16=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(-1.,1.),(0.5,0.),(1.5,0.),(1.5,0.5),(0.5,0.5)),$);\n" ++
        "#17=IFCINDEXEDPOLYCURVE(#16,(IFCLINEINDEX((1,2,3,4,1))),$);\n#18=IFCINDEXEDPOLYCURVE(#16,(IFCLINEINDEX((5,6,7,8,5))),$);\n#20=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#17,(#18));\n";
    inline for (.{ "6.283185307179586", "1.5707963267948966" }) |turn| {
        var file = try parser.parseBytes(a, product("IFC4", profile ++ revolution_axis ++ "#50=IFCREVOLVEDAREASOLID(#20,$,#42," ++ turn ++ ");", "#50"), "outside.ifc");
        defer file.deinit();
        var report: diag.Report = .{};
        var result = try native.buildReported(a, &file, scope, null, &report);
        defer result.render_storage.deinit(a);
        try std.testing.expectEqual(0, result.render.instance_count);
        try std.testing.expectEqual(1, report.counts.failed_items);
    }
}

// A 0.1 x 1 rectangle whose lower edge is at y = -0.5, turned about a line along X.
fn halfDisc(comptime y: []const u8) []const u8 {
    return "#40=IFCCARTESIANPOINT((-0.05,0.));\n#41=IFCAXIS2PLACEMENT2D(#40,$);\n#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,#41,0.1,1.);\n" ++
        "#42=IFCCARTESIANPOINT((0.," ++ y ++ ",0.));\n#43=IFCDIRECTION((1.,0.,0.));\n#44=IFCAXIS1PLACEMENT(#42,#43);\n" ++
        "#45=IFCDIRECTION((0.,0.,1.));\n#46=IFCAXIS2PLACEMENT3D(#2,#43,#45);\n#50=IFCREVOLVEDAREASOLID(#20,#46,#44,3.141592653589793);\n";
}

test "an outline edge on the axis up to coordinate rounding makes the solid of exact contact" {
    var exact = try Groups.init("IFC2X3", halfDisc("-0.5"), "#50");
    defer exact.deinit();
    try std.testing.expectApproxEqRel(pi * 0.05, exact.volume(), 1e-2);
    // Archicad writes all of these for the same half disc. Some cross the
    // outline, others leave a bore of 1e-15.
    inline for (.{ "-0.499999999999988", "-0.499999999999994", "-0.499999999999996", "-0.499999999999997", "-0.499999999999999", "-0.500000000000001", "-0.500000000000012" }) |y| {
        errdefer std.debug.print("axis: {s}\n", .{y});
        var near = try Groups.init("IFC2X3", halfDisc(y), "#50");
        defer near.deinit();
        try std.testing.expectEqual(1, near.items.len);
        try std.testing.expectEqual(exact.items[0].mesh.nv, near.items[0].mesh.nv);
        try std.testing.expectEqualSlices(u32, exact.items[0].mesh.tris, near.items[0].mesh.tris);
        for (exact.items[0].mesh.verts, near.items[0].mesh.verts) |want, got| try std.testing.expectApproxEqAbs(want, got, 2 * std.math.floatEps(f32));
    }
}

test "an oblique outline edge meets the axis within coordinate rounding" {
    // The edge from (3,4) to (6,8) lies on the axis. Move the axis across it.
    inline for (.{ "3.00000000000001", "2.99999999999999" }) |x| {
        const volume = try productVolume("IFC4", "#40=IFCCARTESIANPOINTLIST2D(((3.,4.),(6.,8.),(2.,11.),(-1.,7.)),$);\n" ++
            "#41=IFCINDEXEDPOLYCURVE(#40,(IFCLINEINDEX((1,2,3,4,1))),$);\n#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#41);\n" ++
            "#42=IFCCARTESIANPOINT((" ++ x ++ ",4.,0.));\n#43=IFCDIRECTION((3.,4.,0.));\n#44=IFCAXIS1PLACEMENT(#42,#43);\n" ++
            "#50=IFCREVOLVEDAREASOLID(#20,$,#44,1.5707963267948966);\n", "#50");
        // Area 25, centroid at radius 2.5.
        try std.testing.expectApproxEqRel(25 * 2.5 * pi / 2.0, volume, 1e-2);
    }
}

test "real bores and crossings beyond coordinate rounding are not contact" {
    const Case = struct { []const u8, usize, u64 };
    var contact: usize = 0;
    // Rounded contact, two bores, then crossings.
    inline for ([_]Case{
        .{ "-0.499999999999988", 1, 0 }, .{ "-0.5000001", 1, 0 },   .{ "-0.500001", 1, 0 },
        .{ "-0.4999999999999", 0, 1 },   .{ "-0.499999999", 0, 1 }, .{ "-0.49", 0, 1 },
    }, 0..) |case, i| {
        errdefer std.debug.print("axis: {s}\n", .{case[0]});
        var file = try parser.parseBytes(a, product("IFC2X3", halfDisc(case[0]), "#50"), "contact.ifc");
        defer file.deinit();
        var report: diag.Report = .{};
        var result = try native.buildReported(a, &file, scope, null, &report);
        defer result.render_storage.deinit(a);
        try std.testing.expectEqual(case[1], result.render.instance_count);
        try std.testing.expectEqual(case[2], report.counts.failed_items);
        if (case[1] == 0) continue;
        const triangles = try preparedTriangles(result.render_storage, result.render.vertex_stride);
        defer a.free(triangles);
        if (i == 0) contact = triangles.len else try std.testing.expect(triangles.len > contact);
    }
}

test "tapers sample sloped sections whose corners turn by different angles" {
    const Case = struct { []const u8, []const u8, f64, f64 };
    const flat = 0.56 + l_corner * (0.25 * 0.25 - 2 * 0.1 * 0.1);
    inline for ([_]Case{
        .{ "IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.25,0.1,0.)", "IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.25,0.1,0.1)", flat, 0.76 },
        .{ "IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,0.2,0.3,0.1,0.1,0.05,0.,0.)", "IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,3.,0.2,0.3,0.1,0.1,0.05,0.05,0.1)", 1.2, 1.35 },
    }) |case| {
        const volume = try productVolume("IFC4", "#20=" ++ case[0] ++ ";\n#21=" ++ case[1] ++ ";\n#22=IFCEXTRUDEDAREASOLIDTAPERED(#20,$,#1,1.,#21);", "#22");
        const reversed = try productVolume("IFC4", "#20=" ++ case[0] ++ ";\n#21=" ++ case[1] ++ ";\n#22=IFCEXTRUDEDAREASOLIDTAPERED(#21,$,#1,1.,#20);", "#22");
        try std.testing.expect(volume > case[2] and volume < case[3]);
        try std.testing.expectApproxEqRel(volume, reversed, 1e-5);
    }
}

test "clipping treats an identity-derived section like its parent" {
    const profiles = "#20=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,1.,2.,0.2);\n#21=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#4,1.);\n#22=IFCDERIVEDPROFILEDEF(.AREA.,$,#20,#21,$);\n";
    const plane = "#30=IFCCARTESIANPOINT((0.,0.,5.));\n#31=IFCDIRECTION((0.1,0.5,0.8));\n#32=IFCDIRECTION((1.,0.,0.13));\n#33=IFCAXIS2PLACEMENT3D(#30,#31,#32);\n#34=IFCPLANE(#33);\n#35=IFCHALFSPACESOLID(#34,.F.);\n";
    var counts: [2][2]u32 = undefined;
    var volumes: [2]f64 = undefined;
    inline for (.{ "#20", "#22" }, 0..) |profile, i| {
        var groups = try Groups.init("IFC4", profiles ++ plane ++ "#40=IFCEXTRUDEDAREASOLID(" ++ profile ++ ",$,#1,10.);\n#41=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#40,#35);", "#41");
        defer groups.deinit();
        try std.testing.expectEqual(1, groups.items.len);
        counts[i] = .{ groups.items[0].mesh.nv, groups.items[0].mesh.nt };
        volumes[i] = groups.volume();
    }
    try std.testing.expectEqual(counts[0], counts[1]);
    try std.testing.expectEqual(volumes[0], volumes[1]);
    try std.testing.expectApproxEqRel(5 * (2 - 4 * l_corner * 0.04), volumes[0], 5e-3);
}

/// Every triangle in the serialized buffers, placed in model units.
fn preparedTriangles(storage: anytype, stride: usize) ![][3][3]f64 {
    var result: std.ArrayList([3][3]f64) = .empty;
    errdefer result.deinit(a);
    for (storage.instance_geometry_indices, 0..) |g, instance| {
        const m = storage.instance_matrices[16 * instance ..][0..16];
        const vertices = storage.vertex_chunks.spans[storage.geometry_vertex_chunk_indices[g]].ptr;
        const indices = storage.index_chunks.spans[storage.geometry_index_chunk_indices[g]].ptr;
        const values: [*]const f32 = @ptrCast(@alignCast(vertices));
        const triangles: [*]const u32 = @ptrCast(@alignCast(indices));
        var i = storage.geometry_index_offsets[g];
        const end = i + storage.geometry_index_counts[g];
        while (i < end) : (i += 3) {
            const t = try result.addOne(a);
            for (t, triangles[i..][0..3]) |*q, index| {
                const v = values[stride * index ..][0..3];
                for (q, 0..) |*x, row| x.* = @as(f64, m[row]) * v[0] + @as(f64, m[4 + row]) * v[1] + @as(f64, m[8 + row]) * v[2] + m[12 + row];
            }
        }
    }
    return result.toOwnedSlice(a);
}

fn trianglesVolume(triangles: []const [3][3]f64) f64 {
    var volume: f64 = 0;
    for (triangles) |t| volume += vec.dot(t[0], vec.cross(t[1], t[2])) / 6;
    return volume;
}

/// Prepare one product the way every binding does. The caller frees the triangles.
fn prepare(comptime text: []const u8, report: *diag.Report) ![][3][3]f64 {
    var file = try parser.parseBytes(a, text, "prepared.ifc");
    defer file.deinit();
    var result = try native.buildSelectedReportedQuality(a, &file, scope, null, null, report, .{ .chord_error_metres = 5e-4 });
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(1, result.render.instance_count);
    return preparedTriangles(result.render_storage, result.render.vertex_stride);
}

test "prepared geometry measures mapped voids that are conics or derived" {
    const curves = "#20=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(-1.,1.),(-1.,-1.)),$);\n#21=IFCCARTESIANPOINTLIST2D(((-0.5,0.2),(0.5,0.2),(0.5,0.6),(-0.5,0.6),(-0.5,0.2)),$);\n";
    const voided = "#25=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#23,(#24));\n";
    const authored = curves ++ "#23=IFCINDEXEDPOLYCURVE(#20,$,$);\n#24=IFCINDEXEDPOLYCURVE(#21,$,$);\n" ++ voided;
    const circles = "#20=IFCAXIS2PLACEMENT2D(#4,$);\n#23=IFCCIRCLE(#20,1.);\n#24=IFCCIRCLE(#20,0.5);\n" ++ voided;
    const mapped = "#28=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#27));\n#29=IFCREPRESENTATIONMAP(#3,#28);\n#30=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#2,1.,$);\n#31=IFCMAPPEDITEM(#29,#30);";
    const Case = struct { []const u8, f64, bool };
    inline for ([_]Case{
        // Authored points take the witnessed route; computed ones are measured.
        .{ authored ++ "#27=IFCEXTRUDEDAREASOLID(#25,$,#1,3.);\n", 3 * 3.6, true },
        .{ curves ++ "#23=IFCINDEXEDPOLYCURVE(#20,(IFCLINEINDEX((1,2,3,4,1))),$);\n#24=IFCINDEXEDPOLYCURVE(#21,(IFCLINEINDEX((1,2,3,4,1))),$);\n" ++ voided ++ "#27=IFCEXTRUDEDAREASOLID(#25,$,#1,3.);\n", 3 * 3.6, false },
        .{ authored ++ "#26=IFCDERIVEDPROFILEDEF(.AREA.,$,#25,#13,$);\n#27=IFCEXTRUDEDAREASOLID(#26,$,#1,3.);\n", 3 * 3.6, false },
        // The witness has no frame off the model axes.
        .{ authored ++ "#40=IFCDIRECTION((0.6,0.,0.8));\n#41=IFCDIRECTION((0.8,0.,-0.6));\n#42=IFCAXIS2PLACEMENT3D(#2,#40,#41);\n#27=IFCEXTRUDEDAREASOLID(#25,#42,#1,3.);\n", 3 * 3.6, false },
        .{ circles ++ "#27=IFCEXTRUDEDAREASOLID(#25,$,#1,3.);\n", 3 * 0.75 * pi, false },
        .{ circles ++ "#26=IFCDERIVEDPROFILEDEF(.AREA.,$,#25,#13,$);\n#27=IFCEXTRUDEDAREASOLID(#26,$,#1,3.);\n", 3 * 0.75 * pi, false },
        .{ hollow_circle ++ "#27=IFCEXTRUDEDAREASOLID(#20,$,#1,3.);\n", 3 * pi * 0.4375, false },
        .{ hollow_rectangle ++ "#27=IFCEXTRUDEDAREASOLID(#20,$,#1,3.);\n", 3 * (2 - 4 * l_corner * 0.0625 - 0.96 + 4 * l_corner * 0.01), false },
    }) |case| {
        errdefer std.debug.print("mapped: {s}\n", .{case[0]});
        var file = try parser.parseBytes(a, product("IFC4", case[0] ++ mapped, "#31"), "mapped.ifc");
        defer file.deinit();
        try std.testing.expectEqual(case[2], try geom.mappedVoidedSelection(a, &file, file.byId(102).?, file.byId(27).?, false) != null);
        inline for (.{ diag.Mode.best_effort, diag.Mode.strict }) |mode| {
            var report: diag.Report = .{ .mode = mode };
            const triangles = try prepare(product("IFC4", case[0] ++ mapped, "#31"), &report);
            defer a.free(triangles);
            try std.testing.expectEqual(1, report.counts.emitted_items);
            try std.testing.expectEqual(0, report.observed_count);
            try std.testing.expectApproxEqRel(case[1], trianglesVolume(triangles), 3e-3);
        }
    }
}

test "strict preparation rejects voided profiles that are not closed areas, mapped or not" {
    const outer = "#20=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(-1.,1.),(-1.,-1.)),$);\n#23=IFCINDEXEDPOLYCURVE(#20,$,$);\n";
    const open_outer = "#20=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(-1.,1.)),$);\n#23=IFCINDEXEDPOLYCURVE(#20,$,$);\n";
    const ring = "#21=IFCCARTESIANPOINTLIST2D(((-0.5,0.2),(0.5,0.2),(0.5,0.6),(-0.5,0.6),(-0.5,0.2)),$);\n#24=IFCINDEXEDPOLYCURVE(#21,$,$);\n";
    const three = "#21=IFCCARTESIANPOINTLIST2D(((-0.5,0.2),(0.5,0.2),(0.5,0.6)),$);\n#24=IFCINDEXEDPOLYCURVE(#21,$,$);\n";
    const four = "#21=IFCCARTESIANPOINTLIST2D(((-0.5,0.2),(0.5,0.2),(0.5,0.6),(-0.5,0.6)),$);\n#24=IFCINDEXEDPOLYCURVE(#21,$,$);\n";
    const polyline = "#31=IFCCARTESIANPOINT((-0.5,0.2));\n#32=IFCCARTESIANPOINT((0.5,0.2));\n#33=IFCCARTESIANPOINT((0.5,0.6));\n#24=IFCPOLYLINE((#31,#32,#33));\n";
    const area = "#25=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#23,(#24));\n";
    const curve = "#25=IFCARBITRARYPROFILEDEFWITHVOIDS(.CURVE.,$,#23,(#24));\n";
    const derived = "#26=IFCDERIVEDPROFILEDEF(.AREA.,$,#25,#13,$);\n#27=IFCEXTRUDEDAREASOLID(#26,$,#1,3.);\n";
    const solid = "#27=IFCEXTRUDEDAREASOLID(#25,$,#1,3.);\n";
    const map = "#28=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#27));\n#29=IFCREPRESENTATIONMAP(#3,#28);\n#30=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#2,1.,$);\n#36=IFCMAPPEDITEM(#29,#30);";
    // The curve in the middle of a chain, and boundaries inside composite curves.
    const chain = "#50=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#23,(#24));\n#25=IFCDERIVEDPROFILEDEF(.CURVE.,$,#50,#13,$);\n";
    const wrap = "#51=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#24);\n#52=IFCCOMPOSITECURVE((#51),.F.);\n#25=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#23,(#52));\n";
    const wrap_outer = "#51=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#23);\n#52=IFCCOMPOSITECURVE((#51),.F.);\n#25=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#52,(#24));\n";
    // Ends where it starts, but jumps from one segment to the next.
    const gap = "#21=IFCCARTESIANPOINTLIST2D(((-0.5,0.2),(0.5,0.2)),$);\n#24=IFCINDEXEDPOLYCURVE(#21,$,$);\n#53=IFCCARTESIANPOINTLIST2D(((0.5,0.6),(-0.5,0.6),(-0.5,0.2)),$);\n#54=IFCINDEXEDPOLYCURVE(#53,$,$);\n" ++
        "#51=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#24);\n#55=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#54);\n#52=IFCCOMPOSITECURVE((#51,#55),.F.);\n#25=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#23,(#52));\n";
    // Indexed segments that skip an edge, and the same ring without the gap.
    const corners = "#21=IFCCARTESIANPOINTLIST2D(((-0.5,0.2),(0.5,0.2),(0.5,0.6),(-0.5,0.6)),$);\n#24=IFCINDEXEDPOLYCURVE(#21,";
    const skipped = corners ++ "(IFCLINEINDEX((1,2)),IFCLINEINDEX((3,4,1))),$);\n";
    const skipped_arc = corners ++ "(IFCLINEINDEX((1,2)),IFCARCINDEX((3,4,1))),$);\n";
    const joined = corners ++ "(IFCLINEINDEX((1,2)),IFCLINEINDEX((2,3,4,1))),$);\n";
    const Case = struct { []const u8, ?diag.Detail };
    @setEvalBranchQuota(80000);
    inline for ([_]Case{
        .{ outer ++ ring ++ area, null },
        .{ outer ++ ring ++ curve, .invalid_attribute },
        .{ outer ++ three ++ area, .invalid_composite_closure },
        .{ outer ++ four ++ area, .invalid_composite_closure },
        .{ outer ++ polyline ++ area, .invalid_composite_closure },
        .{ open_outer ++ ring ++ area, .invalid_composite_closure },
        .{ outer ++ ring ++ chain, .invalid_attribute },
        .{ outer ++ ring ++ wrap, null },
        .{ outer ++ four ++ wrap, .invalid_composite_closure },
        .{ outer ++ ring ++ wrap_outer, null },
        .{ open_outer ++ ring ++ wrap_outer, .invalid_composite_closure },
        .{ outer ++ gap, .invalid_composite_closure },
        .{ outer ++ joined ++ area, null },
        .{ outer ++ joined ++ wrap, null },
        .{ outer ++ skipped ++ area, .invalid_index },
        .{ outer ++ skipped ++ wrap, .invalid_index },
        .{ outer ++ skipped_arc ++ area, .invalid_index },
        .{ outer ++ skipped_arc ++ wrap, .invalid_index },
    }) |case| inline for (.{ solid, derived }) |sweep| inline for (.{ "#27", "#36" }) |item| {
        errdefer std.debug.print("{s} of {s}{s}\n", .{ item, case[0], sweep });
        const text = comptime product("IFC4", case[0] ++ sweep ++ map, item);
        var records: [8]diag.Record = undefined;
        var report: diag.Report = .{ .mode = .strict, .records = &records };
        if (case[1]) |detail| {
            try std.testing.expectError(error.IncompleteGeometry, prepare(text, &report));
            try std.testing.expect(for (report.records[0..report.stored_count]) |record| {
                if (record.reason == .invalid_geometry and record.detail == detail) break true;
            } else false);
        } else {
            const triangles = try prepare(text, &report);
            defer a.free(triangles);
            try std.testing.expectEqual(1, report.counts.emitted_items);
            try std.testing.expectEqual(0, report.observed_count);
            try std.testing.expectApproxEqRel(3 * 3.6, trianglesVolume(triangles), 1e-6);
        }
    };
}

test "sectioned solids pair voids by position and reject paths that meet" {
    const path = "#20=IFCCARTESIANPOINT((0.,4.,0.));\n#21=IFCPOLYLINE((#2,#20));\n#22=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#21);\n#23=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(4.),$,$,$,#21);\n" ++
        "#24=IFCAXIS2PLACEMENTLINEAR(#22,$,$);\n#25=IFCAXIS2PLACEMENTLINEAR(#23,$,$);\n" ++
        "#26=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(-1.,1.)),$);\n#27=IFCINDEXEDPOLYCURVE(#26,(IFCLINEINDEX((1,2,3,4,1))),$);\n";
    const left = "#30=IFCCARTESIANPOINT((-0.5,0.));\n#31=IFCAXIS2PLACEMENT2D(#30,$);\n#32=IFCCIRCLE(#31,0.3);\n";
    const right = "#33=IFCCARTESIANPOINT((0.5,0.));\n#34=IFCAXIS2PLACEMENT2D(#33,$);\n#35=IFCCIRCLE(#34,0.2);\n";
    // The other section's holes are rewritten, so nothing but position links them.
    const again = "#40=IFCCARTESIANPOINT((-0.5,0.));\n#41=IFCAXIS2PLACEMENT2D(#40,$);\n#42=IFCCIRCLE(#41,0.3);\n#43=IFCCARTESIANPOINT((0.5,0.));\n#44=IFCAXIS2PLACEMENT2D(#43,$);\n#45=IFCCIRCLE(#44,0.2);\n";
    const first = "#50=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#27,(#32,#35));\n";
    const solid = "#52=IFCSECTIONEDSOLIDHORIZONTAL(#21,(#50,#51),(#24,#25));";
    inline for (.{ "(#42,#45)", "(#45,#42)" }) |voids| {
        const text = comptime product("IFC4X3_ADD2", path ++ left ++ right ++ again ++ first ++ "#51=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#27," ++ voids ++ ");\n" ++ solid, "#52");
        var report: diag.Report = .{ .mode = .strict };
        const triangles = try prepare(text, &report);
        defer a.free(triangles);
        try std.testing.expectEqual(1, report.counts.emitted_items);
        try std.testing.expectEqual(0, report.observed_count);
        try std.testing.expectApproxEqRel(4 * (4 - pi * 0.13), trianglesVolume(triangles), 1e-3);
        var low: [3]f64 = @splat(std.math.inf(f64));
        var high: [3]f64 = @splat(-std.math.inf(f64));
        for (triangles) |t| {
            for (t) |v| for (v, &low, &high) |x, *l, *h| {
                l.* = @min(l.*, x);
                h.* = @max(h.*, x);
            };
            // The sides of a hole never leave its own radius.
            if (t[0][1] == t[1][1] and t[1][1] == t[2][1]) continue;
            if (@abs(t[0][0]) > 0.9 or @abs(t[0][2]) > 0.9) continue;
            const x = @as(f64, if (t[0][0] < 0) -0.5 else 0.5);
            const radius = std.math.hypot(t[0][0] - x, t[0][2]);
            for (t) |v| try std.testing.expectApproxEqAbs(radius, std.math.hypot(v[0] - x, v[2]), 1e-6);
        }
        try std.testing.expectEqual([3]f64{ -1, 0, -1 }, low);
        try std.testing.expectEqual([3]f64{ 1, 4, 1 }, high);
    }

    // Refused although both sections are sound.
    const square = "IFCINDEXEDPOLYCURVE(#28,(IFCLINEINDEX((";
    const bent = "#28=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(0.5,1.),(0.5,-0.5),(-0.5,-0.5),(-0.5,1.),(-1.,1.),(-0.8,0.),(-0.7,0.),(-0.7,0.1),(-0.8,0.1),(0.7,0.),(0.8,0.),(0.8,0.1),(0.7,0.1)),$);\n" ++
        "#29=" ++ square ++ "1,2,3,4,5,6,7,8,1))),$);\n#36=" ++ square ++ "9,10,11,12,9))),$);\n#37=" ++ square ++ "13,14,15,16,13))),$);\n" ++
        "#50=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#29,(#36));\n#51=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#29,(#37));\n";
    inline for (.{
        // A quarter turn: either hole could continue as either.
        left ++ right ++ "#40=IFCCARTESIANPOINT((0.,-0.5));\n#41=IFCAXIS2PLACEMENT2D(#40,$);\n#42=IFCCIRCLE(#41,0.2);\n#43=IFCCARTESIANPOINT((0.,0.5));\n#44=IFCAXIS2PLACEMENT2D(#43,$);\n#45=IFCCIRCLE(#44,0.2);\n" ++
            first ++ "#51=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#27,(#42,#45));\n",
        // A little less than that: one best pairing, but the holes meet halfway.
        "#30=IFCCARTESIANPOINT((-0.25,0.));\n#31=IFCAXIS2PLACEMENT2D(#30,$);\n#32=IFCCIRCLE(#31,0.2);\n#33=IFCCARTESIANPOINT((0.25,0.));\n#34=IFCAXIS2PLACEMENT2D(#33,$);\n#35=IFCCIRCLE(#34,0.2);\n" ++
            "#40=IFCCARTESIANPOINT((-0.05,-0.245));\n#41=IFCAXIS2PLACEMENT2D(#40,$);\n#42=IFCCIRCLE(#41,0.2);\n#43=IFCCARTESIANPOINT((0.05,0.245));\n#44=IFCAXIS2PLACEMENT2D(#43,$);\n#45=IFCCIRCLE(#44,0.2);\n" ++
            first ++ "#51=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#27,(#42,#45));\n",
        // One leg of a U to the other: outside the outline on the way.
        bent,
    }) |profiles| {
        errdefer std.debug.print("{s}\n", .{profiles});
        const text = comptime product("IFC4X3_ADD2", path ++ profiles ++ solid, "#52");
        var report: diag.Report = .{ .mode = .strict };
        try std.testing.expectError(error.IncompleteGeometry, prepare(text, &report));
        try std.testing.expectEqual(1, report.counts.unsupported_items);
    }
}

test "lofts reject sides that meet, whether reversed or only as flat triangles" {
    const path = "#20=IFCCARTESIANPOINT((0.,4.,0.));\n#21=IFCPOLYLINE((#2,#20));\n#22=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#21);\n#23=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(4.),$,$,$,#21);\n" ++
        "#24=IFCAXIS2PLACEMENTLINEAR(#22,$,$);\n#25=IFCAXIS2PLACEMENTLINEAR(#23,$,$);\n";
    const rings = "(IFCLINEINDEX((1,2,3,4,1))),$);\n";
    const holes = "(IFCLINEINDEX((5,6,7,8,5))),$);\n";
    const outline = "((-1.,0.),(1.,0.),(1.,1.),(-1.,1.),";
    const raised = "((-1.,0.),(1.,0.003),(1.,1.),(-1.,1.),";
    // The outline's lowest edge turns; the void above it keeps its distance.
    const sections = struct {
        fn of(comptime low: []const u8, comptime high: []const u8) []const u8 {
            return "#30=IFCCARTESIANPOINTLIST2D(" ++ outline ++ "(-0.6," ++ low ++ "),(-0.5," ++ low ++ "),(-0.5,0.5),(-0.6,0.5)),$);\n#31=IFCCARTESIANPOINTLIST2D(" ++ raised ++ "(-0.6," ++ high ++ "),(-0.5," ++ high ++ "),(-0.5,0.5),(-0.6,0.5)),$);\n" ++
                "#32=IFCINDEXEDPOLYCURVE(#30," ++ rings ++ "#33=IFCINDEXEDPOLYCURVE(#30," ++ holes ++ "#34=IFCINDEXEDPOLYCURVE(#31," ++ rings ++ "#35=IFCINDEXEDPOLYCURVE(#31," ++ holes ++
                "#36=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#32,(#33));\n#37=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#34,(#35));\n#40=IFCSECTIONEDSOLIDHORIZONTAL(#21,(#36,#37),(#24,#25));";
        }
    };
    const reversed = "#37=IFCDIRECTION((-1.,0.));\n#38=IFCDIRECTION((0.,-1.));\n#39=IFCCARTESIANTRANSFORMATIONOPERATOR2D(#37,#38,#4,1.);\n#41=IFCDERIVEDPROFILEDEF(.AREA.,$,#36,#39,$);\n#40=IFCEXTRUDEDAREASOLIDTAPERED(#36,$,#1,3.,#41);";
    // The same in a taper: an end turned by twenty degrees, and a small void
    // beside the middle of a long one.
    const turned = struct {
        fn of(comptime near: []const u8, comptime far: []const u8, comptime sine: []const u8, comptime negative: []const u8) []const u8 {
            return "#30=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(-1.,1.),(-0.4,-0.5),(0.,-0.5),(0.,0.6),(-0.4,0.6),(" ++ near ++ ",0.),(" ++ far ++ ",0.),(" ++ far ++ ",0.1),(" ++ near ++ ",0.1)),$);\n" ++
                "#32=IFCINDEXEDPOLYCURVE(#30," ++ rings ++ "#33=IFCINDEXEDPOLYCURVE(#30," ++ holes ++ "#34=IFCINDEXEDPOLYCURVE(#30,(IFCLINEINDEX((9,10,11,12,9))),$);\n" ++
                "#36=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#32,(#33,#34));\n#37=IFCDIRECTION((0.9396926207859084," ++ sine ++ "));\n#38=IFCDIRECTION((" ++ negative ++ ",0.9396926207859084));\n" ++
                "#39=IFCCARTESIANTRANSFORMATIONOPERATOR2D(#37,#38,#4,1.);\n#41=IFCDERIVEDPROFILEDEF(.AREA.,$,#36,#39,$);\n#40=IFCEXTRUDEDAREASOLIDTAPERED(#36,$,#1,3.,#41);";
        }
    };
    inline for (.{
        .{ path ++ comptime sections.of("0.0001", "0.00085"), true },
        .{ path ++ comptime sections.of("0.001", "0.00175"), false },
        .{ comptime turned.of("0.02", "0.1", "0.3420201433256687", "-0.3420201433256687"), true },
        // Turned the other way, the long wall bows away from the small void.
        .{ comptime turned.of("0.02", "0.1", "-0.3420201433256687", "0.3420201433256687"), false },
        // A half turn: every side passes through the middle.
        .{ "#36=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);\n" ++ reversed, true },
        .{ "#36=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,2.,2.,0.25,$,$);\n" ++ reversed, true },
        .{ comptime turned.of("0.3", "0.4", "0.3420201433256687", "-0.3420201433256687"), false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const text = comptime product("IFC4X3_ADD2", case[0], "#40");
        var report: diag.Report = .{ .mode = .strict };
        if (case[1]) {
            try std.testing.expectError(error.IncompleteGeometry, prepare(text, &report));
            try std.testing.expectEqual(1, report.counts.unsupported_items + report.counts.failed_items);
        } else {
            const triangles = try prepare(text, &report);
            defer a.free(triangles);
            try std.testing.expectEqual(1, report.counts.emitted_items);
            try std.testing.expectEqual(0, report.observed_count);
        }
    }
}

test "an unsupported composite segment cannot turn into a straight edge" {
    try expectRejected(
        \\#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);
        \\#21=IFCCOMPOSITECURVE((#22,#23),.F.);
        \\#22=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#24);
        \\#23=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#25);
        \\#24=IFCOFFSETCURVE2D(#25,0.1,.F.);
        \\#25=IFCPOLYLINE((#28,#29,#30,#26));
        \\#26=IFCCARTESIANPOINT((0.3,-0.1));
        \\#28=IFCCARTESIANPOINT((-0.3,-0.1));
        \\#29=IFCCARTESIANPOINT((-0.3,-0.2));
        \\#30=IFCCARTESIANPOINT((0.3,-0.2));
        \\
    , .unsupported_curve);
}

test "composite joins merge repeated vertices and respect declared precision" {
    inline for (.{ .{ "3.000001", 4 }, .{ "3.001", 5 } }) |case| {
        const profile = "#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);\n" ++
            "#21=IFCCOMPOSITECURVE((#22,#23),.F.);\n" ++
            "#22=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#24);\n" ++
            "#23=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#25);\n" ++
            "#24=IFCPOLYLINE((#26,#26,#27,#28));\n#25=IFCPOLYLINE((#29,#30,#26));\n" ++
            "#26=IFCCARTESIANPOINT((0.,0.));\n#27=IFCCARTESIANPOINT((3.,0.));\n" ++
            "#28=IFCCARTESIANPOINT((" ++ case[0] ++ ",3.));\n#29=IFCCARTESIANPOINT((3.,3.));\n" ++
            "#30=IFCCARTESIANPOINT((0.,3.));\n#31=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#32,$);\n" ++
            "#32=IFCAXIS2PLACEMENT3D(#33,$,$);\n#33=IFCCARTESIANPOINT((0.,0.,0.));";
        var file = try parser.parseBytes(a, document("IFC4", profile), "join.ifc");
        defer file.deinit();
        const loop = (try mapping.mapExtrudedAreaSolidWithQuality(&file, a, file.byId(100).?, null, fine)).?.extrude.base_loop;
        defer a.free(loop);
        try std.testing.expectEqual(case[1], loop.len);
    }
}

test "indexed arcs retain exact authored endpoints in project coordinates" {
    const profile =
        \\#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);
        \\#21=IFCINDEXEDPOLYCURVE(#22,(IFCLINEINDEX((1,2,3)),IFCARCINDEX((3,4,5)),IFCLINEINDEX((5,6,1))),$);
        \\#22=IFCCARTESIANPOINTLIST2D(((13436.424,84743.374),(13586.424,84743.374),(13586.424,84843.374),(13571.779339,84878.729339),(13536.424,84893.374),(13436.424,84893.374)));
        \\
    ;
    var file = try parser.parseBytes(a, document("IFC4", profile), "arc.ifc");
    defer file.deinit();
    const loop = (try mapping.mapExtrudedAreaSolidWithQuality(&file, a, file.byId(100).?, null, null)).?.extrude.base_loop;
    defer a.free(loop);
    try std.testing.expectEqual(@as([3]f64, .{ 13586.424, 84843.374, 0 }), loop[2]);
    try std.testing.expectEqual(@as([3]f64, .{ 13536.424, 84893.374, 0 }), loop[loop.len - 2]);
    for (loop[1..], loop[0 .. loop.len - 1]) |p, q| try std.testing.expect(vec.distance(p, q) > 0.1);
}

test "channel sections use nominal flange widths, including the web" {
    const Case = struct { []const u8, f64 };
    inline for ([_]Case{
        .{ "IFCUSHAPEPROFILEDEF(.AREA.,$,$,0.12,0.055,0.005,0.005,$,$,$)", 0.0011 },
        .{ "IFCZSHAPEPROFILEDEF(.AREA.,$,$,0.12,0.055,0.005,0.005,$,$)", 0.0011 },
        .{ "IFCCSHAPEPROFILEDEF(.AREA.,$,$,0.12,0.055,0.005,0.02,$)", 0.00125 },
    }) |case| {
        const volume = try productVolume("IFC4X3_ADD2", "#20=" ++ case[0] ++ ";\n#21=IFCEXTRUDEDAREASOLID(#20,$,#1,1.);", "#21");
        try std.testing.expectApproxEqRel(case[1], volume, 1e-5);
    }
    try expectProfile("IFC2X3", "#20=IFCUSHAPEPROFILEDEF(.AREA.,$,#4,2.,1.,0.2,0.2,0.15,0.05,$,0.4);", .{ .area = 0.72 + 2 * l_corner * (0.15 * 0.15 - 0.05 * 0.05), .min = .{ -0.7, 0.2 }, .max = .{ 1.3, 1.2 } });
    try expectProfile("IFC4", "#20=IFCZSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,0.2,$,$);", .{ .area = 0.72, .min = .{ -0.9, -1 }, .max = .{ 0.9, 1 } });
    try expectProfile("IFC4", "#20=IFCCSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.1,0.4,0.1);", .{ .area = 0.44 - 4 * l_corner * (0.2 * 0.2 - 0.1 * 0.1), .min = .{ -0.5, -1 }, .max = .{ 0.5, 1 } });
}

test "mirrored profile reflects the positioned parent and preserves its void" {
    try expectProfile("IFC4", "#21=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,#4,2.,1.,0.1,$,$);\n#20=IFCMIRROREDPROFILEDEF(.AREA.,$,#21,*,$);", .{ .area = 0.56, .min = .{ -0.8, -0.3 }, .max = .{ 0.2, 1.7 }, .holes = 1 });
}

test "unsupported profiles do not imply an invalid placement, solid type or precision loss" {
    const profiles =
        \\#20=IFCCARTESIANPOINT((1.,0.));
        \\#21=IFCPOLYLINE((#4,#20));
        \\#22=IFCARBITRARYOPENPROFILEDEF(.AREA.,$,#21);
        \\#23=IFCOPENCROSSPROFILEDEF(.AREA.,$,.T.,(1.),(0.),$,$);
        \\#24=IFCCARTESIANPOINT((1.,0.,0.));
        \\#25=IFCPOLYLINE((#2,#24));
        \\#26=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#25);
        \\#27=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1.),$,$,$,#25);
        \\#28=IFCAXIS2PLACEMENTLINEAR(#26,$,$);
        \\#29=IFCAXIS2PLACEMENTLINEAR(#27,$,$);
    ;
    inline for (.{
        "#30=IFCEXTRUDEDAREASOLID(#22,$,#1,1.);",
        "#30=IFCEXTRUDEDAREASOLIDTAPERED(#23,$,#1,1.,#23);",
        "#30=IFCSECTIONEDSOLIDHORIZONTAL(#25,(#23,#23),(#28,#29));",
    }) |solid| {
        var file = try parser.parseBytes(a, product("IFC4X3_ADD2", profiles ++ "\n" ++ solid, "#30"), "unsupported.ifc");
        defer file.deinit();
        var records: [4]diag.Record = undefined;
        var report = diag.Report{ .records = &records };
        var result = try native.buildReported(a, &file, scope, null, &report);
        defer result.render_storage.deinit(a);
        try std.testing.expectEqual(0, result.render.instance_count);
        try std.testing.expectEqual(1, report.details().len);
        try std.testing.expectEqual(diag.Detail.unsupported_profile, records[0].detail);
    }
}

test "large arcs retain their fine samples at storage precision (#82)" {
    inline for (.{
        .{ "#20=IFCCARTESIANPOINTLIST2D(((0.,0.),(400.,0.),(282.842712474619,282.842712474619),(0.,400.)));\n#21=IFCINDEXEDPOLYCURVE(#20,(IFCLINEINDEX((1,2)),IFCARCINDEX((2,3,4)),IFCLINEINDEX((4,1))),$);\n#22=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);", 0.25 },
        .{ "#22=IFCCIRCLEPROFILEDEF(.AREA.,$,$,400.);", 1.0 },
    }) |case| {
        var file = try parser.parseBytes(a, product("IFC4", case[0] ++ "\n#23=IFCEXTRUDEDAREASOLID(#22,$,#1,0.2);", "#23"), "arc.ifc");
        defer file.deinit();
        for ([_]f64{ 0.0005, 0.0001 }) |chord| {
            var report: diag.Report = .{ .mode = .strict };
            var result = try native.buildSelectedReportedQuality(a, &file, scope, null, null, &report, .{ .chord_error_metres = chord, .max_segments = 8192 });
            defer result.render_storage.deinit(a);
            try std.testing.expectEqual(1, result.render.instance_count);
            const triangles = try preparedTriangles(result.render_storage, result.render.vertex_stride);
            defer a.free(triangles);
            try std.testing.expectApproxEqRel(case[1] * pi * 400 * 400 * 0.2, trianglesVolume(triangles), 2 * chord / 400);
        }
    }
}

test "trapezium, tapered flanges and crane rails preserve cross-sectional area" {
    inline for (.{
        .{ "IFC4X3_ADD2", "IFCTRAPEZIUMPROFILEDEF(.AREA.,$,$,0.6,0.3,0.4,0.15)", 0.18 },
        .{ "IFC2X3", "IFCASYMMETRICISHAPEPROFILEDEF(.AREA.,$,$,0.5,0.6,0.05,0.06,$,0.3,0.05,$,0.03)", 0.0695 },
        .{ "IFC4X3_ADD2", "IFCASYMMETRICISHAPEPROFILEDEF(.AREA.,$,$,0.5,0.6,0.05,0.06,$,0.3,0.05,$,$,$,$,$)", 0.0695 },
        .{ "IFC4X3_ADD2", "IFCISHAPEPROFILEDEF(.AREA.,$,$,0.4,0.6,0.05,0.06,$,$,0.14)", 0.072 - 0.00875 * @tan(@as(f64, 0.14)) },
        .{ "IFC2X3", "IFCCRANERAILASHAPEPROFILEDEF(.AREA.,$,$,0.25,0.2,$,0.12,0.07,0.05,0.05,0.08,0.03,0.08,0.05,$)", 0.02345 },
        .{ "IFC2X3", "IFCCRANERAILFSHAPEPROFILEDEF(.AREA.,$,$,0.2,0.12,$,0.07,0.05,0.05,0.03,0.05,$)", 0.017 },
    }) |case| {
        const volume = try productVolume(case[0], "#20=" ++ case[1] ++ ";\n#21=IFCEXTRUDEDAREASOLID(#20,$,#1,1.);", "#21");
        try std.testing.expectApproxEqRel(@as(f64, case[2]), volume, 1e-5);
    }
}

test "circular centre lines and crane rail head radii preserve section area (#72)" {
    const path =
        \\#20=IFCAXIS2PLACEMENT2D(#4,$);
        \\#21=IFCCIRCLE(#20,0.5);
        \\#22=IFCCENTERLINEPROFILEDEF(.AREA.,$,#23,0.05);
        \\#24=IFCEXTRUDEDAREASOLID(#22,#3,#1,1.);
        \\#23=IFCTRIMMEDCURVE(#21,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(
    ;
    inline for (.{ .{ "1.0471975512", pi / 3.0 }, .{ "3.1415926536", pi } }) |case| {
        const volume = try productVolume("IFC2X3", path ++ case[0] ++ ")),.T.,.PARAMETER.);", "#24");
        try std.testing.expectApproxEqRel(@as(f64, case[1] * 0.5 * 0.05), volume, 2e-3);
    }
    inline for (.{
        .{ "IFCCRANERAILASHAPEPROFILEDEF(.AREA.,$,$,0.4,0.8,", ",0.36,0.19,0.16,0.2,0.44,0.06,0.11,0.08,$)" },
        .{ "IFCCRANERAILFSHAPEPROFILEDEF(.AREA.,$,$,0.4,0.6,", ",0.22,0.2,0.44,0.08,0.1,$)" },
    }) |rail| {
        const end = rail[1] ++ ";\n#21=IFCEXTRUDEDAREASOLID(#20,#3,#1,1.);";
        const sharp = try productVolume("IFC2X3", "#20=" ++ rail[0] ++ "$" ++ end, "#21");
        const rounded = try productVolume("IFC2X3", "#20=" ++ rail[0] ++ "0.04" ++ end, "#21");
        // The fixture's 0.5 mm chord tolerance samples each quarter with
        // five triangles. Subtract their area from the two corner squares.
        const removed = 2 * 0.04 * 0.04 * (1 - 2.5 * @sin(pi / 10.0));
        try std.testing.expectApproxEqAbs(@as(f64, removed), sharp - rounded, 1e-7);
    }
}

test "swept sections preserve spine, revolution and directrix volumes (#73)" {
    const shapes =
        \\#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.4,0.6);
        \\#21=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.3);
        \\#22=IFCCARTESIANPOINT((0.,0.,1.));
        \\#23=IFCPOLYLINE((#2,#22));
        \\#24=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#23);
        \\#25=IFCCOMPOSITECURVE((#24),.F.);
        \\#26=IFCAXIS2PLACEMENT3D(#22,$,$);
        \\#27=IFCCARTESIANPOINT((-0.5,0.,0.));
        \\#28=IFCDIRECTION((0.,1.,0.));
        \\#29=IFCAXIS1PLACEMENT(#27,#28);
        \\#30=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.4);
        \\#31=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.2);
        \\#32=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.1,0.2);
        \\#33=IFCCIRCLE(#3,0.5);
        \\#34=IFCTRIMMEDCURVE(#33,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(1.5707963267948966)),.T.,.PARAMETER.);
        \\#35=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#34);
        \\#36=IFCCOMPOSITECURVE((#35),.F.);
        \\#37=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#36);
        \\#38=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.785398163),$,$,$,#36);
        \\#39=IFCAXIS2PLACEMENTLINEAR(#37,$,$);
        \\#40=IFCAXIS2PLACEMENTLINEAR(#38,$,$);
        \\#41=IFCCARTESIANPOINT((1.,0.,0.));
        \\#42=IFCPOLYLINE((#2,#41));
        \\#43=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#42);
        \\#44=IFCCOMPOSITECURVE((#43),.F.);
        \\#45=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#44);
        \\#46=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1.),$,$,$,#44);
        \\#47=IFCAXIS2PLACEMENTLINEAR(#45,$,$);
        \\#48=IFCAXIS2PLACEMENTLINEAR(#46,$,$);
        \\
    ;
    inline for (.{
        .{ "#50=IFCSECTIONEDSOLIDHORIZONTAL(#44,(#32,#32),(#47,#48));", 0.02 },
        .{ "#50=IFCSECTIONEDSPINE(#25,(#20,#20),(#3,#26));", 0.24 },
        .{ "#50=IFCREVOLVEDAREASOLIDTAPERED(#30,$,#29,1.5707963267948966,#30);", 0.02 * pi },
        .{ "#50=IFCSECTIONEDSPINE(#25,(#20,#21),(#3,#26));", 0.14 },
        .{ "#50=IFCREVOLVEDAREASOLIDTAPERED(#30,$,#29,1.5707963267948966,#31);", 0.015 * pi },
        .{ "#50=IFCDIRECTRIXDERIVEDREFERENCESWEPTAREASOLID(#32,$,#34,$,$,#1);", 0.005 * pi },
        .{ "#50=IFCSECTIONEDSOLIDHORIZONTAL(#36,(#32,#32),(#39,#40));", 0.005 * pi },
    }) |case| {
        errdefer std.debug.print("sweep: {s}\n", .{case[0]});
        var report = diag.Report{ .mode = .strict };
        const triangles = try prepare(product("IFC4X3_ADD2", shapes ++ case[0], "#50"), &report);
        defer a.free(triangles);
        try std.testing.expectApproxEqRel(case[1], trianglesVolume(triangles), 3e-3);
    }
}

test "mitred centre lines and composite extrusions retain their areas" {
    const strip =
        \\#20=IFCCARTESIANPOINT((0.3,0.));
        \\#21=IFCCARTESIANPOINT((0.3,0.4));
        \\#22=IFCPOLYLINE((#4,#20,#21));
        \\#23=IFCCENTERLINEPROFILEDEF(.AREA.,$,#22,0.05);
        \\#24=IFCEXTRUDEDAREASOLID(#23,$,#1,1.);
    ;
    try std.testing.expectApproxEqRel(@as(f64, 0.035), try productVolume("IFC4", strip, "#24"), 1e-5);
    inline for (.{ "(0.,0.25)", "(0.5,0.)" }) |position| {
        const rows = "#20=IFCCARTESIANPOINT(" ++ position ++ ");\n" ++
            \\#21=IFCAXIS2PLACEMENT2D(#20,$);
            \\#22=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.1,0.4);
            \\#23=IFCRECTANGLEPROFILEDEF(.AREA.,$,#21,0.4,0.1);
            \\#24=IFCCOMPOSITEPROFILEDEF(.AREA.,$,(#22,#23),$);
            \\#25=IFCEXTRUDEDAREASOLID(#24,$,#1,1.);
        ;
        try std.testing.expectApproxEqRel(@as(f64, 0.08), try productVolume("IFC4", rows, "#25"), 1e-5);
    }
}

test "thin circular hollow duct retains valid rings at coarse curve quality (#117)" {
    const duct =
        \\#20=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,0.2,0.002);
        \\#21=IFCEXTRUDEDAREASOLID(#20,$,#1,2.);
    ;
    var file = try parser.parseBytes(a, product("IFC4", duct, "#21"), "duct.ifc");
    defer file.deinit();
    for ([_]f64{ 0.0002, 0.001, 0.005 }) |chord| {
        var report: diag.Report = .{ .mode = .strict };
        var result = try native.buildSelectedReportedQuality(a, &file, scope, null, null, &report, .{ .chord_error_metres = chord, .max_angle_radians = 0.8, .max_segments = 4096 });
        defer result.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), result.render.instance_count);
    }
}

test "curtain wave outline with two almost-flat corners prepares cleanly while 3-decimal self-crossing is rejected (#323)" {
    const wave =
        \\#20=IFCCARTESIANPOINT((0.05521843,-0.02861594));
        \\#21=IFCCARTESIANPOINT((0.24473626,-0.01872597));
        \\#22=IFCCARTESIANPOINT((0.43288963,0.03138089));
        \\#23=IFCCARTESIANPOINT((0.45251863,0.01810403));
        \\#24=IFCCARTESIANPOINT((0.45947561,-0.00026982));
        \\#25=IFCCARTESIANPOINT((0.46646374,-0.01872597));
        \\#26=IFCCARTESIANPOINT((0.90704703,-0.03620755));
        \\#27=IFCCARTESIANPOINT((1.10227839,0.03523884));
        \\#28=IFCCARTESIANPOINT((1.1428824,-0.03620755));
        \\#29=IFCCARTESIANPOINT((1.22657702,-0.03241055));
        \\#30=IFCCARTESIANPOINT((1.37288331,0.02034225));
        \\#31=IFCCARTESIANPOINT((1.37984283,-0.00024404));
        \\#32=IFCCARTESIANPOINT((1.38682842,-0.02090735));
        \\#33=IFCCARTESIANPOINT((1.39389416,-0.03620755));
        \\#34=IFCCARTESIANPOINT((1.36723526,0.03620755));
        \\#35=IFCCARTESIANPOINT((1.1010471,0.03620755));
        \\#36=IFCCARTESIANPOINT((0.43170645,0.03241055));
        \\#37=IFCPOLYLINE((#20,#21,#22,#23,#24,#25,#26,#27,#28,#29,#30,#31,#32,#33,#34,#35,#36,#20));
        \\#38=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#37);
        \\#39=IFCEXTRUDEDAREASOLID(#38,$,#1,2.8);
    ;
    {
        var report: diag.Report = .{ .mode = .strict };
        const triangles = try prepare(product("IFC4", wave, "#39"), &report);
        defer a.free(triangles);
        try std.testing.expectEqual(@as(usize, 1), report.counts.emitted_items);
        try std.testing.expectEqual(@as(usize, 0), report.observed_count);
        try std.testing.expectApproxEqAbs(@as(f64, 0.14645858603831613), trianglesVolume(triangles), 1e-6);
    }
    const crossed =
        \\#20=IFCCARTESIANPOINT((0.055,-0.029));
        \\#21=IFCCARTESIANPOINT((0.245,-0.019));
        \\#22=IFCCARTESIANPOINT((0.433,0.031));
        \\#23=IFCCARTESIANPOINT((0.453,0.018));
        \\#24=IFCCARTESIANPOINT((0.459,0.));
        \\#25=IFCCARTESIANPOINT((0.466,-0.019));
        \\#26=IFCCARTESIANPOINT((0.907,-0.036));
        \\#27=IFCCARTESIANPOINT((1.102,0.035));
        \\#28=IFCCARTESIANPOINT((1.143,-0.036));
        \\#29=IFCCARTESIANPOINT((1.227,-0.032));
        \\#30=IFCCARTESIANPOINT((1.373,0.02));
        \\#31=IFCCARTESIANPOINT((1.38,0.));
        \\#32=IFCCARTESIANPOINT((1.387,-0.021));
        \\#33=IFCCARTESIANPOINT((1.394,-0.036));
        \\#34=IFCCARTESIANPOINT((1.367,0.036));
        \\#35=IFCCARTESIANPOINT((1.101,0.036));
        \\#36=IFCCARTESIANPOINT((0.432,0.032));
        \\#37=IFCPOLYLINE((#20,#21,#22,#23,#24,#25,#26,#27,#28,#29,#30,#31,#32,#33,#34,#35,#36,#20));
        \\#38=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#37);
        \\#39=IFCEXTRUDEDAREASOLID(#38,$,#1,2.8);
    ;
    {
        var records: [8]diag.Record = undefined;
        var report: diag.Report = .{ .mode = .strict, .records = &records };
        try std.testing.expectError(error.IncompleteGeometry, prepare(product("IFC4", crossed, "#39"), &report));
        try std.testing.expect(for (report.records[0..report.stored_count]) |record| {
            if (record.reason == .invalid_geometry and record.detail == .self_intersecting_loop) break true;
        } else false);
    }
}
