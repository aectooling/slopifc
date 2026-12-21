const std = @import("std");
const native = @import("../native_geometry.zig");
const parser = @import("../parser/parser.zig");
const step = @import("../testing/step_fixture.zig");
const diag = @import("diagnostics.zig");
const a = std.testing.allocator;
const flags = @import("prepared_geometry.zig").prepare_flag_scope_building;

fn fixture(comptime extra: []const u8, comptime items: []const u8, comptime placement: []const u8) []const u8 {
    return step.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,2.);",
        "#4=IFCCARTESIANPOINT((0.,0.,0.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#10000=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#10001=IFCUNITASSIGNMENT((#10000));",
        "#10002=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);",
        "#10003=IFCPROJECT('project',$,$,$,$,$,$,(#10002),#10001);",
        extra,
        "#100=IFCSHAPEREPRESENTATION(#10002,'Body','Mixed',(" ++ items ++ "));",
        "#101=IFCPRODUCTDEFINITIONSHAPE($,$,(#100));",
        "#102=IFCWALL('wall',$,$,$,$," ++ placement ++ ",#101,$,.STANDARD.);",
    });
}

test "I-section at maximum fillet radius shares tangent points without dropping the beam" {
    const mapping = @import("mapping.zig");
    const source = fixture(
        "#6=IFCISHAPEPROFILEDEF(.AREA.,$,$,40.,171.,6.,9.5,17.,$,$);\n" ++
            "#7=IFCEXTRUDEDAREASOLID(#6,$,#1,1000.);\n" ++
            "#8=IFCISHAPEPROFILEDEF(.AREA.,$,$,40.,39.,6.,9.5,10.,$,$);\n" ++
            "#9=IFCEXTRUDEDAREASOLID(#8,$,#1,100.);\n" ++
            "#10=IFCISHAPEPROFILEDEF(.AREA.,$,$,40.,39.,6.,9.5,10.,7.,$);\n" ++
            "#11=IFCEXTRUDEDAREASOLID(#10,$,#1,100.);",
        "#7",
        "$",
    );
    var file = try parser.parseBytes(a, source, "max-radius.ifc");
    defer file.deinit();
    for ([_]u64{ 7, 9, 11 }, [_]usize{ 56, 58, 102 }) |id, expected| {
        var issues: diag.Issues = .{};
        const node = (try mapping.mapExtrudedAreaSolidWithQuality(&file, a, file.byId(id).?, &issues, null)).?;
        const loop = node.extrude.base_loop;
        defer a.free(loop);
        try std.testing.expect(!issues.incomplete());
        try std.testing.expectEqual(expected, loop.len);
        for (loop, 0..) |p, i| try std.testing.expect(!std.meta.eql(p, loop[(i + 1) % loop.len]));
    }
    var report = diag.Report{ .mode = .strict };
    var result = try native.buildReported(a, &file, flags, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), result.render.instance_count);
}

test "sloped or oversized I-section keeps a reported approximation only in best effort" {
    try expectApproximateISection("0.1,$,0.05");
    try expectApproximateISection("2.1,$,$");
}

fn expectApproximateISection(comptime radii_and_slope: []const u8) !void {
    const source = fixture(
        "#6=IFCISHAPEPROFILEDEF(.AREA.,$,$,5.,6.,1.,1.," ++ radii_and_slope ++ ");\n#7=IFCEXTRUDEDAREASOLID(#6,$,#1,3.);",
        "#7",
        "$",
    );
    var file = try parser.parseBytes(a, source, "sloped.ifc");
    defer file.deinit();
    var records: [2]diag.Record = undefined;
    var report = diag.Report{ .records = &records };
    var result = try native.buildReported(a, &file, flags, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), result.render.instance_count);
    try std.testing.expectEqual(@as(u64, 1), report.counts.partial_items);
    try std.testing.expectEqual(@as(usize, 1), report.details().len);
    try std.testing.expectEqual(diag.Detail.unsupported_profile, records[0].detail);
    try std.testing.expectEqual(@as(u64, 6), records[0].sub_id);
    var strict = diag.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, native.buildReported(a, &file, flags, null, &strict));
}

test "reported geometry keeps successful siblings with exact bounded reasons and strict rejects" {
    const source = fixture("#50=IFCBOOLEANRESULT(.UNION.,#3,#51);\n#51=IFCADVANCEDBREPWITHVOIDS(#999,(#998));", "#3,#50,#51,#999", "$");
    var file = try parser.parseBytes(a, source, "diagnostics.ifc");
    defer file.deinit();
    var records: [2]diag.Record = undefined;
    var report = diag.Report{ .records = &records };
    var result = try native.buildReported(a, &file, flags, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), result.render.instance_count);
    try std.testing.expectEqual(@as(u64, 4), report.counts.attempted_items);
    try std.testing.expectEqual(@as(u64, 1), report.counts.emitted_items);
    try std.testing.expectEqual(@as(u64, 2), report.counts.unsupported_items);
    try std.testing.expectEqual(@as(u64, 1), report.counts.failed_items);
    try std.testing.expectEqual(@as(u64, 1), report.counts.products[@backingInt(diag.Outcome.partial)]);
    try std.testing.expectEqual(@as(u64, 3), report.observed_count);
    try std.testing.expect(report.truncated());
    for (report.details()) |record| try std.testing.expectEqual(@as(u64, 102), record.product_id);
    var strict = diag.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, native.buildReported(a, &file, flags, null, &strict));
    try std.testing.expectEqual(@as(u64, 4), strict.counts.attempted_items);
    // Diagnostics off is never stricter than best effort: it keeps the sibling.
    var unreported = try native.build(a, &file, flags);
    defer unreported.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), unreported.render.instance_count);
}

test "polyhedral boolean preserves placed host openings in baked and unbaked modes, cuts unions and refuses non-planar" {
    const geom_mod = @import("geom.zig");
    const prep = @import("prepared_geometry.zig");
    const void_flags = flags | prep.prepare_flag_subtract_openings;
    // Slab placed at x=10 (4x4x0.5 centered at local origin -> world x in [8, 12], vol = 8.0),
    // through-opening at local (0, 0, 0) (1x1x0.5 -> world x in [9.5, 10.5], vol = 0.5),
    // boolean DIFFERENCE with an IFCBLOCK at local (1.25, -0.5, -0.5) of size 0.5x1x2 (vol cut = 0.25).
    const diff_source = step.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,4.);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,0.5);",
        "#4=IFCCARTESIANPOINT((0.,0.,0.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#6=IFCCARTESIANPOINT((10.,0.,0.));",
        "#7=IFCAXIS2PLACEMENT3D(#6,$,$);",
        "#8=IFCLOCALPLACEMENT($,#7);",
        "#9=IFCCARTESIANPOINT((1.25,-0.5,-0.5));",
        "#10=IFCAXIS2PLACEMENT3D(#9,$,$);",
        "#11=IFCBLOCK(#10,0.5,1.,2.);",
        "#12=IFCBOOLEANRESULT(.DIFFERENCE.,#3,#11);",
        "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);",
        "#21=IFCEXTRUDEDAREASOLID(#20,$,#1,0.5);",
        "#22=IFCLOCALPLACEMENT(#8,#5);",
        "#23=IFCSHAPEREPRESENTATION(#10002,'Body','SweptSolid',(#21));",
        "#24=IFCPRODUCTDEFINITIONSHAPE($,$,(#23));",
        "#25=IFCOPENINGELEMENT('open',$,$,$,$,#22,#24,$,.OPENING.);",
        "#26=IFCRELVOIDSELEMENT('void',$,$,$,#102,#25);",
        "#10000=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#10001=IFCUNITASSIGNMENT((#10000));",
        "#10002=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);",
        "#10003=IFCPROJECT('project',$,$,$,$,$,$,(#10002),#10001);",
        "#100=IFCSHAPEREPRESENTATION(#10002,'Body','CSG',(#12));",
        "#101=IFCPRODUCTDEFINITIONSHAPE($,$,(#100));",
        "#102=IFCSLAB('slab',$,$,$,$,#8,#101,$,.FLOOR.);",
    });
    var file = try parser.parseBytes(a, diff_source, "placed_host_csg.ifc");
    defer file.deinit();

    // Unbaked path (placement != I, accum == I)
    var unbaked = try native.build(a, &file, void_flags);
    defer unbaked.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), unbaked.render.instance_count);

    // Baked path (accum == placement != I, placement == I): must cut opening in the exact same world position!
    var context = try geom_mod.PreparationContext.init(a, &file);
    defer context.deinit();
    const slab = file.byId(102).?;
    const groups = (try geom_mod.walkElementGrouped(&context, &file, a, slab, .{}, false)) orelse return error.TestUnexpectedResult;
    defer {
        for (groups) |*g| g.mesh.deinit();
        a.free(groups);
    }
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    const mesh = groups[0].mesh;
    // Expected volume: slab (4*4*0.5 = 8) - opening (1*1*0.5 = 0.5) - block notch (0.5*1*0.5 = 0.25) = 7.25
    var vol: f64 = 0;
    var min_x: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    for (0..mesh.nt) |ti| {
        const v0 = mesh.tris[3 * ti];
        const v1 = mesh.tris[3 * ti + 1];
        const v2 = mesh.tris[3 * ti + 2];
        const p0 = [3]f64{ mesh.verts[3 * v0], mesh.verts[3 * v0 + 1], mesh.verts[3 * v0 + 2] };
        const p1 = [3]f64{ mesh.verts[3 * v1], mesh.verts[3 * v1 + 1], mesh.verts[3 * v1 + 2] };
        const p2 = [3]f64{ mesh.verts[3 * v2], mesh.verts[3 * v2 + 1], mesh.verts[3 * v2 + 2] };
        for ([_][3]f64{ p0, p1, p2 }) |p| {
            min_x = @min(min_x, p[0]);
            max_x = @max(max_x, p[0]);
        }
        const vec = @import("vec.zig");
        vol += vec.dot(p0, vec.cross(p1, p2)) / 6.0;
    }
    try std.testing.expectApproxEqAbs(8.0, min_x, 1e-3);
    try std.testing.expectApproxEqAbs(12.0, max_x, 1e-3);
    // If opening was mis-shifted to x=20 (outside [8,12]), volume would be 7.75 instead of 7.25!
    try std.testing.expectApproxEqAbs(7.25, vol, 1e-3);

    // The opening cuts both operands of a union.
    const union_source = step.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,0.5);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,3.);",
        "#4=IFCCARTESIANPOINT((0.,0.,0.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#8=IFCLOCALPLACEMENT($,#5);",
        "#11=IFCBLOCK(#5,0.5,1.,1.);",
        "#12=IFCBOOLEANRESULT(.UNION.,#3,#11);",
        "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);",
        "#21=IFCEXTRUDEDAREASOLID(#20,$,#1,2.);",
        "#22=IFCLOCALPLACEMENT(#8,#5);",
        "#23=IFCSHAPEREPRESENTATION(#10002,'Body','SweptSolid',(#21));",
        "#24=IFCPRODUCTDEFINITIONSHAPE($,$,(#23));",
        "#25=IFCOPENINGELEMENT('open',$,$,$,$,#22,#24,$,.OPENING.);",
        "#26=IFCRELVOIDSELEMENT('void',$,$,$,#102,#25);",
        "#10000=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#10001=IFCUNITASSIGNMENT((#10000));",
        "#10002=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);",
        "#10003=IFCPROJECT('project',$,$,$,$,$,$,(#10002),#10001);",
        "#100=IFCSHAPEREPRESENTATION(#10002,'Body','CSG',(#12));",
        "#101=IFCPRODUCTDEFINITIONSHAPE($,$,(#100));",
        "#102=IFCWALL('wall',$,$,$,$,#8,#101,$,.STANDARD.);",
    });
    var ufile = try parser.parseBytes(a, union_source, "union_host.ifc");
    defer ufile.deinit();
    var union_context = try geom_mod.PreparationContext.init(a, &ufile);
    defer union_context.deinit();
    var urep = diag.Report{ .mode = .strict };
    const joined = (try geom_mod.walkElementGrouped(&union_context, &ufile, a, ufile.byId(102).?, .{ .diagnostics = &urep }, false)) orelse return error.TestUnexpectedResult;
    defer {
        for (joined) |*g| g.mesh.deinit();
        a.free(joined);
    }
    try std.testing.expectEqual(1, joined.len);
    // Wall 6, plus 0.375 of the block outside it, minus 1 and 0.125 of each.
    try std.testing.expectApproxEqAbs(@as(f64, 5.25), geom_mod.meshSignedVolume6(joined[0].mesh) / 6, 1e-5);

    // Non-planar half-space BaseSurface in polyhedral boolean tree must report unsupported_operand, not invalid_attribute.
    const nonplanar_source = fixture(
        "#49=IFCBLOCK(#5,1.,1.,1.);\n#50=IFCBSPLINESURFACEWITHKNOTS(1,1,((#4,#4),(#4,#4)),.UNSPECIFIED.,.F.,.F.,.F.,(2,2),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.);\n#51=IFCHALFSPACESOLID(#50,.F.);\n#52=IFCBOOLEANRESULT(.INTERSECTION.,#49,#51);",
        "#52",
        "$",
    );
    var npfile = try parser.parseBytes(a, nonplanar_source, "nonplanar.ifc");
    defer npfile.deinit();
    var nprec: [4]diag.Record = undefined;
    var nprep = diag.Report{ .mode = .strict, .records = &nprec };
    try std.testing.expectError(error.IncompleteGeometry, native.buildReported(a, &npfile, flags, null, &nprep));
    try std.testing.expectEqual(diag.Detail.unsupported_operand, nprep.details()[0].detail);
}
