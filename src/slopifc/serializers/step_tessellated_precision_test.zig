const std = @import("std");
const conversion = @import("../conversion.zig");
const parser = @import("../parser/parser.zig");
const fixture = @import("../testing/step_fixture.zig");
const presentation = @import("step_presentation.zig");

// Explicit precision and units keep serializer fixtures on the certified geometry path.
const test_context =
    "#900001=IFCCARTESIANPOINT((0.,0.,0.));\n" ++
    "#900002=IFCAXIS2PLACEMENT3D(#900001,$,$);\n" ++
    "#900003=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#900002,$);";
const test_metres =
    "#900004=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
    "#900005=IFCUNITASSIGNMENT((#900004));";

const feet =
    "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
    "#2=IFCMEASUREWITHUNIT(IFCRATIOMEASURE(0.3048),#1);\n" ++
    "#5=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);\n" ++
    "#3=IFCCONVERSIONBASEDUNIT(#5,.LENGTHUNIT.,'FOOT',#2);\n" ++
    "#4=IFCUNITASSIGNMENT((#3));";
const millimetres =
    "#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n" ++
    "#4=IFCUNITASSIGNMENT((#1));";

fn model(comptime unit_rows: []const u8, comptime second_x: []const u8) []const u8 {
    return fixture.document("IFC4", &.{
        test_context,
        unit_rows,
        "#10=IFCCARTESIANPOINTLIST3D(((1000000.0625,0.,0.),(" ++ second_x ++ ",0.,0.),(1000000.0625,1.,0.),(1000000.0625,0.,1.)));",
        "#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((1,3,2),(1,2,4),(1,4,3),(2,3,4)),$);",
        "#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(2.,0.,0.),(0.,2.,0.)));",
        "#21=IFCTRIANGULATEDFACESET(#20,$,.F.,((1,2,3)),$);",
        "#30=IFCSHAPEREPRESENTATION(#900003,'Body','Tessellation',(#11));",
        "#31=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));",
        "#32=IFCWALL('closed',$,$,$,$,$,#31,$,$);",
        "#40=IFCSHAPEREPRESENTATION(#900003,'Body','Tessellation',(#21));",
        "#41=IFCPRODUCTDEFINITIONSHAPE($,$,(#40));",
        "#42=IFCWALL('open',$,$,$,$,$,#41,$,$);",
    });
}

const Entity = parser.EntityInstance.EntityInstance;

fn readPoint(points: []const parser.Argument, index: usize) ![3]f64 {
    if (index >= points.len) return error.BadPointIndex;
    const values = points[index].value.asList() orelse return error.BadPoint;
    if (values.len != 3) return error.BadPoint;
    var point: [3]f64 = undefined;
    for (&point, 0..) |*component, i| component.* = values[i].value.asReal() orelse return error.BadPoint;
    return point;
}

fn triangleArea2(a: [3]f64, b: [3]f64, c: [3]f64) f64 {
    const ab = [3]f64{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
    const ac = [3]f64{ c[0] - a[0], c[1] - a[1], c[2] - a[2] };
    const normal = [3]f64{
        ab[1] * ac[2] - ab[2] * ac[1],
        ab[2] * ac[0] - ab[0] * ac[2],
        ab[0] * ac[1] - ab[1] * ac[0],
    };
    return @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
}

fn verifySurface(output: *parser.IfcFile, surface: Entity, scale: f64) !void {
    const point_list = output.byId(surface.refIdAt(1) orelse return error.BadSurface) orelse return error.BadSurface;
    const points = point_list.listAt(1) orelse return error.BadSurface;
    const triangles = surface.listAt(5) orelse return error.BadSurface;
    const is_closed = std.mem.indexOf(u8, surface.stringAt(0) orelse "", "closed") != null;
    try std.testing.expectEqual(@as(usize, if (is_closed) 4 else 1), triangles.len);

    if (is_closed) {
        try std.testing.expectEqual(@as(usize, 4), points.len);
        const first = try readPoint(points, 0);
        const second = try readPoint(points, 1);
        // Exact f64 round trips also test that the 0.3048 factor was not narrowed.
        try std.testing.expectEqual(@as(f64, 1000000.0625) * scale, first[0]);
        try std.testing.expectEqual(@as(f64, 1000000.125) * scale, second[0]);
        try std.testing.expect(second[0] > first[0]);
    }

    for (triangles, 0..) |triangle, i| {
        const indices = triangle.value.asList() orelse return error.BadSurface;
        if (indices.len != 3) return error.BadSurface;
        var vertex: [3][3]f64 = undefined;
        for (indices, 0..) |index, j| {
            const one_based = index.value.asReal() orelse return error.BadSurface;
            if (one_based < 1 or one_based > @as(f64, @floatFromInt(points.len))) return error.BadSurface;
            vertex[j] = try readPoint(points, @as(usize, @intFromFloat(one_based)) - 1);
        }
        const area2 = triangleArea2(vertex[0], vertex[1], vertex[2]);
        try std.testing.expect(area2 > 0);
        if (is_closed and i == 0) {
            try std.testing.expectApproxEqAbs(@as(f64, 0.0625) * scale * scale, area2, 1e-10);
        }
    }
}

test "STEP mixed fallback preserves f64-scaled coordinates and nonzero triangle area" {
    const a = std.testing.allocator;
    const cases = .{
        .{ model(feet, "1000000.125"), @as(f64, 0.3048), "$" },
        .{ model(millimetres, "1000000.125"), @as(f64, 1), ".MILLI." },
        .{ model(test_metres, "1000000.125"), @as(f64, 1), "$" },
    };
    inline for (cases) |case| {
        var file = try parser.parseBytes(a, case[0], "mixed-precision.ifc");
        defer file.deinit();
        // The same tetrahedron on its own is a valid B-Rep. Adding the open
        // product must switch the whole conversion without collapsing it.
        var closed_out: std.Io.Writer.Allocating = .init(a);
        defer closed_out.deinit();
        const closed_result = try conversion.write(&file, .step, .{ .main = &closed_out.writer }, .{ .express_ids = &.{32} });
        try std.testing.expectEqual(conversion.StepMode.faceted_brep, closed_result.step_mode);
        try presentation.validateReferences(a, closed_out.written());
        var closed_step = try parser.parseBytes(a, closed_out.written(), "closed.step");
        defer closed_step.deinit();
        var brep_points = closed_step.byType("CARTESIAN_POINT");
        var min_x: f64 = std.math.inf(f64);
        var max_x: f64 = -std.math.inf(f64);
        while (brep_points.next()) |point| {
            const components = point.listAt(1) orelse return error.BadPoint;
            const x = components[0].value.asReal() orelse return error.BadPoint;
            min_x = @min(min_x, x);
            max_x = @max(max_x, x);
        }
        try std.testing.expect(max_x > min_x);
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var diagnostics: @import("../geom/diagnostics.zig").Report = .{};
        const result = try conversion.write(&file, .step, .{ .main = &out.writer }, .{ .diagnostics = &diagnostics });
        try std.testing.expectEqual(conversion.StepMode.tessellated, result.step_mode);
        try std.testing.expectEqual(@as(usize, 2), result.stats.?.attempted);
        try std.testing.expectEqual(@as(usize, 2), result.stats.?.exported);
        try std.testing.expectEqual(@as(usize, 0), result.stats.?.skipped);
        try std.testing.expectEqual(@as(u64, 2), diagnostics.counts.attempted_products);
        try std.testing.expectEqual(@as(u64, 2), diagnostics.counts.exported_products);
        const unit_text = try a.print("SI_UNIT({s},.METRE.)", .{case[2]});
        defer a.free(unit_text);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), unit_text) != null);
        try presentation.validateReferences(a, out.written());
        var parsed = try parser.parseBytes(a, out.written(), "fallback.step");
        defer parsed.deinit();
        var surfaces = parsed.byType("TRIANGULATED_SURFACE_SET");
        var count: usize = 0;
        while (surfaces.next()) |surface| {
            try verifySurface(&parsed, surface, case[1]);
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), count);
    }
}
