//! Valid sources that were once refused as `invalid_geometry`, and the details
//! reported for sources that still are. Shapes and coordinates are reduced from
//! the models in issues #27 and #29.
const std = @import("std");
const native = @import("../native_geometry.zig");
const conversion = @import("../conversion.zig");
const parser = @import("../parser/parser.zig");
const step = @import("../testing/step_fixture.zig");
const slab = @import("slab_source.zig");
const pure_mesh = @import("pure_mesh.zig");
const diag = @import("diagnostics.zig");
const a = std.testing.allocator;
const flags = @import("prepared_geometry.zig").prepare_flag_scope_building;

const millimetres = "#10=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n#11=IFCUNITASSIGNMENT((#10));\n#12=IFCPROJECT('p',$,$,$,$,$,$,(#3),#11);";
const metres = "#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n#11=IFCUNITASSIGNMENT((#10));\n#12=IFCPROJECT('p',$,$,$,$,$,$,(#3),#11);";
/// A conversion that names itself has no scale.
const unusable = "#10=IFCCONVERSIONBASEDUNIT($,.LENGTHUNIT.,'loop',#13);\n#13=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(1.),#10);\n#11=IFCUNITASSIGNMENT((#10));\n#12=IFCPROJECT('p',$,$,$,$,$,$,(#3),#11);";
const mapped =
    \\#80=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#40));
    \\#81=IFCREPRESENTATIONMAP(#2,#80);
    \\#82=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,$,$);
    \\#83=IFCMAPPEDITEM(#81,#82);
;

/// One proxy #92 whose Body holds `item`. #2 is the identity frame, #4 is +Z.
fn model(comptime units: []const u8, comptime precision: []const u8, comptime axis: []const u8, comptime item: []const u8, comptime body: []const u8) []const u8 {
    return step.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3," ++ precision ++ ",#2,$);",
        "#4=IFCDIRECTION((0.,0.,1.));",
        "#5=IFCDIRECTION((" ++ axis ++ "));",
        "#6=IFCAXIS2PLACEMENT3D(#1,#4,#5);",
        "#7=IFCLOCALPLACEMENT($,#6);",
        units,
        body,
        "#90=IFCSHAPEREPRESENTATION(#3,'Body','Mixed',(" ++ item ++ "));",
        "#91=IFCPRODUCTDEFINITIONSHAPE($,$,(#90));",
        "#92=IFCBUILDINGELEMENTPROXY('proxy',$,'case',$,$,#7,#91,$,$);",
    });
}

fn objVolume(text: []const u8) !f64 {
    var points: std.ArrayListUnmanaged([3]f64) = .empty;
    defer points.deinit(a);
    var volume: f64 = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = words.next() orelse continue;
        if (std.mem.eql(u8, kind, "v")) {
            var p: [3]f64 = undefined;
            for (&p) |*value| value.* = try std.fmt.parseFloat(f64, words.next().?);
            try points.append(a, p);
        } else if (std.mem.eql(u8, kind, "f")) {
            var t: [3][3]f64 = undefined;
            for (&t) |*corner| {
                var parts = std.mem.splitScalar(u8, words.next().?, '/');
                corner.* = points.items[try std.fmt.parseInt(usize, parts.next().?, 10) - 1];
                // Large coordinates would hide small volumes in cancellation.
                for (corner, points.items[0]) |*value, origin| value.* -= origin;
            }
            volume += (t[0][0] * (t[1][1] * t[2][2] - t[1][2] * t[2][1]) +
                t[0][1] * (t[1][2] * t[2][0] - t[1][0] * t[2][2]) +
                t[0][2] * (t[1][0] * t[2][1] - t[1][1] * t[2][0])) / 6;
        }
    }
    return volume;
}

/// Render preparation, OBJ and STEP must all accept the product in both modes
/// without a record, and the exported solid must have the authored volume in model units.
fn expectAccepted(source: []const u8, volume: f64, tolerance: f64) !void {
    for ([_]diag.Mode{ .best_effort, .strict }) |mode| {
        var file = try parser.parseBytes(a, source, "accepted.ifc");
        defer file.deinit();
        var report = diag.Report{ .mode = mode };
        var result = try native.buildReported(a, &file, flags, null, &report);
        defer result.render_storage.deinit(a);
        try std.testing.expectEqual(@as(u32, 1), result.render.instance_count);
        try std.testing.expectEqual(@as(u64, 0), report.observed_count);
        for ([_]conversion.Format{ .obj, .step }) |format| {
            var output: std.Io.Writer.Allocating = .init(a);
            defer output.deinit();
            var sidecar: std.Io.Writer.Allocating = .init(a);
            defer sidecar.deinit();
            var exported = diag.Report{ .mode = mode };
            const written = try conversion.write(&file, format, .{ .main = &output.writer, .sidecar = &sidecar.writer, .sidecar_name = "case.mtl" }, .{ .diagnostics = &exported });
            try std.testing.expectEqual(@as(usize, 1), written.stats.?.exported);
            try std.testing.expectEqual(@as(u64, 0), exported.observed_count);
            if (format == .obj) try std.testing.expectApproxEqRel(volume, try objVolume(output.written()), tolerance);
        }
    }
}

const Expected = struct { reason: diag.Reason = .invalid_geometry, detail: diag.Detail, sub_id: u64 };

/// Best effort leaves the product out with exactly this cause, and strict fails.
fn expectRejected(source: []const u8, expected: Expected) !void {
    var file = try parser.parseBytes(a, source, "rejected.ifc");
    defer file.deinit();
    var records: [8]diag.Record = undefined;
    var report = diag.Report{ .records = &records };
    var result = try native.buildReported(a, &file, flags, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 0), result.render.instance_count);
    try expectCause(&report, expected);
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var text = diag.Report{ .records = &records };
    try std.testing.expectError(error.NoGeometryToExport, conversion.write(&file, .step, .{ .main = &output.writer }, .{ .diagnostics = &text }));
    try expectCause(&text, expected);
    var strict = diag.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, native.buildReported(a, &file, flags, null, &strict));
}

fn expectCause(report: *const diag.Report, expected: Expected) !void {
    for (report.details()) |record| {
        try std.testing.expect(record.detail != .unspecified);
        if (record.reason != expected.reason) continue;
        try std.testing.expectEqual(expected.detail, record.detail);
        try std.testing.expectEqual(expected.sub_id, record.sub_id);
        try std.testing.expectEqual(@as(u64, 92), record.product_id);
        return;
    }
    return error.TestExpectedEqual;
}

test "mapped extrusion of a hollow circle keeps the ordinary route (#27)" {
    try expectAccepted(comptime model(millimetres, "0.01", "1.,0.,0.", "#83",
        \\#20=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,228.6,12.7);
        \\#40=IFCEXTRUDEDAREASOLID(#20,#2,#4,12192.);
    ++ "\n" ++ mapped), 0.216222e9, 0.02);
}

test "mapped extrusion of a curved profile with a void is not reduced or refused (#29)" {
    try expectAccepted(comptime model(millimetres, "0.01", "1.,0.,0.", "#83",
        \\#13=IFCCARTESIANPOINT((0.,0.));
        \\#14=IFCAXIS2PLACEMENT2D(#13,$);
        \\#15=IFCCIRCLE(#14,9800.);
        \\#16=IFCTRIMMEDCURVE(#15,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(3.141592653589793)),.T.,.PARAMETER.);
        \\#17=IFCTRIMMEDCURVE(#15,(IFCPARAMETERVALUE(3.141592653589793)),(IFCPARAMETERVALUE(6.283185307179586)),.T.,.PARAMETER.);
        \\#18=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#16);
        \\#19=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#17);
        \\#21=IFCCOMPOSITECURVE((#18,#19),.F.);
        \\#50=IFCCARTESIANPOINTLIST2D(((-4000.,-4000.),(4000.,-4000.),(4000.,4000.),(-4000.,4000.),(-4000.,-4000.)));
        \\#22=IFCINDEXEDPOLYCURVE(#50,$,$);
        \\#20=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(#22));
        \\#40=IFCEXTRUDEDAREASOLID(#20,#2,#4,20000.);
    ++ "\n" ++ mapped), 4754.37e9, 0.02);
}

test "mapped straight voided profile still binds its authored points" {
    try expectAccepted(comptime model(millimetres, "0.01", "1.,0.,0.", "#83",
        \\#21=IFCCARTESIANPOINTLIST2D(((0.,0.),(300.,0.),(300.,200.),(0.,200.),(0.,0.)));
        \\#22=IFCINDEXEDPOLYCURVE(#21,$,$);
        \\#23=IFCCARTESIANPOINTLIST2D(((50.,50.),(150.,50.),(150.,150.),(50.,150.),(50.,50.)));
        \\#24=IFCINDEXEDPOLYCURVE(#23,$,$);
        \\#20=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#22,(#24));
        \\#40=IFCEXTRUDEDAREASOLID(#20,#2,#4,100.);
    ++ "\n" ++ mapped), 0.005e9, 1e-5);
}

test "thin pipe along a slightly tilted axis is measured (#29)" {
    try expectAccepted(comptime model(millimetres, "0.01", "1.,0.,0.", "#40",
        \\#20=IFCCIRCLEPROFILEDEF(.AREA.,$,$,9.525);
        \\#30=IFCCARTESIANPOINT((12465.4,32220.3,2399.75));
        \\#31=IFCDIRECTION((0.,0.99995,-0.01));
        \\#32=IFCDIRECTION((1.,0.,0.));
        \\#33=IFCAXIS2PLACEMENT3D(#30,#31,#32);
        \\#40=IFCEXTRUDEDAREASOLID(#20,#33,#4,7094.6);
    ), 0.00202212e9, 0.02);
}

test "slab extruded away from its profile normal is measured (#29)" {
    try expectAccepted(comptime model(metres, "1.E-5", "1.,0.,0.", "#40",
        \\#50=IFCCARTESIANPOINTLIST2D(((0.0198120139,-1.9313145355),(1.7906042978,-0.7104678008),(0.1985711833,1.6126470173),(-0.0198120139,1.9313145355),(0.0069165435,-0.6742384212),(0.0198120139,-1.9313145355)));
        \\#21=IFCINDEXEDPOLYCURVE(#50,$,$);
        \\#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);
        \\#30=IFCCARTESIANPOINT((1.7237507435,1.8573302800,0.7295));
        \\#31=IFCDIRECTION((0.4228546363,0.2522237338,0.8703890766));
        \\#32=IFCDIRECTION((0.9061975262,-0.1176939598,-0.4061455100));
        \\#33=IFCAXIS2PLACEMENT3D(#30,#31,#32);
        \\#34=IFCDIRECTION((0.4061455100,0.2783319602,-0.8703890766));
        \\#40=IFCEXTRUDEDAREASOLID(#20,#33,#34,0.2);
    ), 0.599549, 1e-4);
}

test "vertical extrusion whose frame carries direction noise is measured (#29)" {
    try expectAccepted(comptime model(metres, "1.E-5", "1.,0.,0.", "#40",
        \\#50=IFCCARTESIANPOINTLIST2D(((-1.15012398,-0.2),(-1.14987602,-0.2),(0.64987602,-0.2),(0.65012398,-0.19975203),(1.04987602,0.2),(0.65012398,0.2),(-1.15012398,0.2),(-1.15012398,-0.2)));
        \\#21=IFCINDEXEDPOLYCURVE(#50,$,$);
        \\#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);
        \\#30=IFCCARTESIANPOINT((7.508,-1.0001,5.6));
        \\#31=IFCDIRECTION((3.17E-8,0.,1.));
        \\#32=IFCDIRECTION((0.,1.,0.));
        \\#33=IFCAXIS2PLACEMENT3D(#30,#31,#32);
        \\#34=IFCDIRECTION((0.,3.17E-8,1.));
        \\#40=IFCEXTRUDEDAREASOLID(#20,#33,#34,0.45);
    ), 0.36, 1e-4);
}

test "voided lettering far from the origin is recentred before storage (#29)" {
    try expectAccepted(comptime model(millimetres, "0.01", "0.999285616624981,-0.0377922797199605,0.", "#40",
        \\#50=IFCCARTESIANPOINTLIST2D(((-202.202214,-164.675096),(-75.752821,-164.675096),(-45.815083,-163.180878),(-19.527507,-158.698222),(22.267924,-141.151825),(67.478712,-86.623516),(87.415859,12.069628),(56.44284,128.362533),(8.734572,170.307386),(-45.505566,183.798046),(-81.558928,185.057459),(-202.202214,185.057459),(-202.717289,20.),(-202.202214,-164.675096)));
        \\#21=IFCINDEXEDPOLYCURVE(#50,$,$);
        \\#64=IFCCARTESIANPOINTLIST2D(((-158.489844,-120.958527),(-158.489844,141.34089),(-82.327383,141.34089),(-45.48422,139.590519),(4.369319,119.738757),(43.699289,12.752699),(22.769555,-77.871664),(-24.864002,-114.640117),(-81.132009,-120.958527),(-158.489844,-120.958527)));
        \\#22=IFCINDEXEDPOLYCURVE(#64,$,$);
        \\#20=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(#22));
        \\#30=IFCCARTESIANPOINT((201339.602711,246326.228895,3688.124884));
        \\#31=IFCDIRECTION((0.,1.,0.));
        \\#32=IFCDIRECTION((-1.,0.,0.));
        \\#33=IFCAXIS2PLACEMENT3D(#30,#31,#32);
        \\#40=IFCEXTRUDEDAREASOLID(#20,#33,#4,150.);
    ), 0.0065739e9, 1e-3);
}

test "solid lettering far from the origin with a slanted sweep is recentred (#29)" {
    try expectAccepted(comptime model(millimetres, "0.01", "1.,0.,0.", "#40",
        \\#50=IFCCARTESIANPOINTLIST2D(((-202.202214,-164.675096),(-75.752821,-164.675096),(-45.815083,-163.180878),(-19.527507,-158.698222),(22.267924,-141.151825),(67.478712,-86.623516),(87.415859,12.069628),(56.44284,128.362533),(8.734572,170.307386),(-45.505566,183.798046),(-81.558928,185.057459),(-202.202214,185.057459),(-202.717289,20.),(-202.202214,-164.675096)));
        \\#21=IFCINDEXEDPOLYCURVE(#50,$,$);
        \\#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);
        \\#30=IFCCARTESIANPOINT((201339.602711,246326.228895,3688.124884));
        \\#31=IFCDIRECTION((0.1,1.,0.));
        \\#32=IFCDIRECTION((-1.,0.1,0.));
        \\#33=IFCAXIS2PLACEMENT3D(#30,#31,#32);
        \\#40=IFCEXTRUDEDAREASOLID(#20,#33,#4,150.);
    ), 0.01351315e9, 1e-3);
}

/// The cube of the BRP003 rule: a ring face on x = -1 and a face filling it.
fn ringCube(comptime units: []const u8, comptime outer: []const u8, comptime inner: []const u8, comptime filled: bool) []const u8 {
    return model(units, "1.E-5", "1.,0.,0.", "#40",
        \\#20=IFCCARTESIANPOINT((-1.,-1.,-1.));
        \\#21=IFCCARTESIANPOINT((-1.,-1.,1.));
        \\#22=IFCCARTESIANPOINT((-1.,1.,1.));
        \\#23=IFCCARTESIANPOINT((-1.,1.,-1.));
        \\#24=IFCCARTESIANPOINT((1.,-1.,-1.));
        \\#25=IFCCARTESIANPOINT((1.,-1.,1.));
        \\#26=IFCCARTESIANPOINT((1.,1.,1.));
        \\#27=IFCCARTESIANPOINT((1.,1.,-1.));
        \\#30=IFCPOLYLOOP((#23,#22,#26,#27));
        \\#31=IFCPOLYLOOP((#27,#26,#25,#24));
        \\#32=IFCPOLYLOOP((#24,#25,#21,#20));
        \\#33=IFCPOLYLOOP((#23,#27,#24,#20));
        \\#34=IFCPOLYLOOP((#26,#22,#21,#25));
        \\#35=IFCPOLYLOOP((#28,#21,#22,#23));
        \\#36=IFCPOLYLOOP((#29,#37,#38,#39));
        \\#37=IFCCARTESIANPOINT((-1.,-0.5,0.5));
        \\#38=IFCCARTESIANPOINT((-1.,0.5,0.5));
        \\#39=IFCCARTESIANPOINT((-1.,0.5,-0.5));
        \\#50=IFCFACEOUTERBOUND(#30,.T.);
        \\#51=IFCFACEOUTERBOUND(#31,.T.);
        \\#52=IFCFACEOUTERBOUND(#32,.T.);
        \\#53=IFCFACEOUTERBOUND(#33,.T.);
        \\#54=IFCFACEOUTERBOUND(#34,.T.);
        \\#55=IFCFACEOUTERBOUND(#35,.T.);
        \\#56=IFCFACEBOUND(#36,.F.);
        \\#57=IFCFACEOUTERBOUND(#36,.T.);
        \\#60=IFCFACE((#50));
        \\#61=IFCFACE((#51));
        \\#62=IFCFACE((#52));
        \\#63=IFCFACE((#53));
        \\#64=IFCFACE((#54));
        \\#65=IFCFACE((#55,#56));
        \\#66=IFCFACE((#57));
        \\#40=IFCFACETEDBREP(#70);
    ++ "\n#28=IFCCARTESIANPOINT((" ++ outer ++ ",-1.,-1.));\n#29=IFCCARTESIANPOINT((" ++ inner ++ ",-0.5,-0.5));\n" ++
        "#70=IFCCLOSEDSHELL((#60,#61,#62,#63,#64,#65" ++ (if (filled) ",#66" else "") ++ "));");
}

test "faceted cube without a length unit is read in metres (#29, BRP003)" {
    try expectAccepted(comptime ringCube("", "-1.", "-1.", true), 8, 1e-6);
    try expectAccepted(comptime ringCube(metres, "-1.", "-1.", true), 8, 1e-6);
    // One corner lies one precision off the plane of its face.
    try expectAccepted(comptime ringCube("", "-1.00001", "-1.", true), 8, 1e-4);
}

test "BRP003 bounds two millimetres out of plane behave alike with and without a unit" {
    // The engine draws such a ring instead of validating it. The absent unit
    // must not decide the outcome or its records.
    inline for (.{ .{ "-1.002", "-1." }, .{ "-1.", "-1.002" } }) |bounds| {
        inline for (.{ "", metres }) |units| {
            var file = try parser.parseBytes(a, comptime ringCube(units, bounds[0], bounds[1], false), "non-planar.ifc");
            defer file.deinit();
            var report = diag.Report{};
            var result = try native.buildReported(a, &file, flags, null, &report);
            defer result.render_storage.deinit(a);
            try std.testing.expectEqual(@as(u32, 1), result.render.instance_count);
            try std.testing.expectEqual(@as(u64, 0), report.observed_count);
        }
    }
}

test "BRP003 closed shell of one distant face remains a precision loss" {
    inline for (.{ "", metres }) |units| try expectRejected(comptime model(units, "1.E-5", "1.,0.,0.", "#40",
        \\#20=IFCCARTESIANPOINT((1000000005507.279296875,103911.76416015625,970.7666015625));
        \\#21=IFCCARTESIANPOINT((1000000006798.9052734375,102384.849609375,986.2806396484375));
        \\#22=IFCCARTESIANPOINT((1000000008258.1005859375,103613.076416015625,384.4427490234375));
        \\#23=IFCCARTESIANPOINT((1000000006966.47509765625,105139.9912109375,368.9285583496094));
        \\#24=IFCPOLYLOOP((#20,#21,#22,#23));
        \\#25=IFCFACEOUTERBOUND(#24,.T.);
        \\#26=IFCFACE((#25));
        \\#27=IFCCLOSEDSHELL((#26));
        \\#40=IFCFACETEDBREP(#27);
    ), .{ .detail = .precision_loss, .sub_id = 40 });
}

test "an unusable length unit is a model attribute, not a precision loss" {
    var file = try parser.parseBytes(a, comptime ringCube(unusable, "-1.", "-1.", true), "cyclic-unit.ifc");
    defer file.deinit();
    var records: [4]diag.Record = undefined;
    var report = diag.Report{ .records = &records };
    var result = try native.buildReported(a, &file, flags, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 0), result.render.instance_count);
    try std.testing.expectEqual(@as(usize, 1), report.details().len);
    try std.testing.expectEqual(diag.Reason.invalid_geometry, report.details()[0].reason);
    try std.testing.expectEqual(diag.Detail.invalid_attribute, report.details()[0].detail);
}

test "a crossing or touching profile names the authored curve" {
    inline for (.{
        "(0.,0.),(200.,200.),(200.,0.),(0.,200.),(0.,0.)",
        "(0.,0.),(200.,0.),(100.,100.),(200.,200.),(0.,200.),(100.,100.),(0.,0.)",
        // Not representable in f32, so the coordinate screen refuses it first.
        "(0.1,0.1),(200.1,200.3),(200.3,0.1),(0.1,200.1),(0.1,0.1)",
    }) |points| try expectRejected(comptime model(millimetres, "0.01", "1.,0.,0.", "#40", "#21=IFCCARTESIANPOINTLIST2D((" ++ points ++ "));\n" ++
        \\#22=IFCINDEXEDPOLYCURVE(#21,$,$);
        \\#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#22);
        \\#40=IFCEXTRUDEDAREASOLID(#20,#2,#4,100.);
    ), .{ .detail = .self_intersecting_loop, .sub_id = 22 });
}

test "a rejected item keeps the cause recorded for its part" {
    var file = try parser.parseBytes(a, comptime model(millimetres, "0.01", "1.,0.,0.", "#40",
        \\#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);
        \\#40=IFCEXTRUDEDAREASOLID(#20,#2,#4,2.);
        \\#41=IFCCARTESIANPOINTLIST2D(((0.,0.),(1.,1.),(1.,0.),(0.,1.),(0.,0.)));
        \\#42=IFCINDEXEDPOLYCURVE(#41,$,$);
        \\#43=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#42);
        \\#45=IFCEXTRUDEDAREASOLID(#43,#2,#4,2.);
        \\#44=IFCBOOLEANRESULT(.DIFFERENCE.,#40,#45);
    ), "causes.ifc");
    defer file.deinit();
    const mapping = @import("mapping.zig");
    var issues: diag.Issues = .{};
    issues.addDetail(.dropped_topology, .triangulation_failed, 77);
    try mapping.noteRejectedItem(&file, a, file.byId(40).?, .precision_loss, &issues, null);
    try std.testing.expect(issues.retains(.invalid_geometry, .triangulation_failed));
    try std.testing.expectEqual(@as(u64, 77), issues.subId(.invalid_geometry, .triangulation_failed));
    // A sound source keeps the meaning of the stage that refused it.
    issues = .{};
    try mapping.noteRejectedItem(&file, a, file.byId(40).?, .precision_loss, &issues, null);
    try std.testing.expectEqual(@as(u64, 40), issues.subId(.invalid_geometry, .precision_loss));
    // A Boolean names the crossing profile of its cutter.
    issues = .{};
    try mapping.noteRejectedItem(&file, a, file.byId(44).?, .precision_loss, &issues, null);
    try std.testing.expectEqual(@as(u64, 42), issues.subId(.invalid_geometry, .self_intersecting_loop));
}

test "invalid geometry never defaults to an unspecified detail" {
    var issues: diag.Issues = .{};
    issues.add(.invalid_geometry);
    try std.testing.expect(issues.retains(.invalid_geometry, .source_walk));
    // Every ring classification has a catalogued pair of its own.
    for ([_]diag.Detail{ .too_few_points, .degenerate_ring, .duplicate_points, .non_planar_loop, .self_intersecting_loop, .hole_outside_boundary, .overlapping_holes }) |detail| {
        issues = .{};
        issues.addDetail(.invalid_geometry, detail, 1);
        try std.testing.expect(issues.retains(.invalid_geometry, detail));
    }
    var records: [1]diag.Record = undefined;
    var report = diag.Report{ .records = &records };
    var product = diag.Product{ .report = &report, .id = 5 };
    product.begin(6);
    product.abort(.invalid_geometry);
    _ = product.finishExcluded();
    try std.testing.expectEqual(diag.Detail.source_walk, report.details()[0].detail);
}

const exact = @import("source_frame.zig").exact;

/// Prove a prism after moving its stored vertices by `offsets`.
fn proveSweep(points: []const [3]f64, sweep: [3]f64, offsets: []const struct { usize, [3]f64 }) !bool {
    var mesh = try pure_mesh.tessellateExtrude(a, a, points, sweep, @sqrt(sweep[0] * sweep[0] + sweep[1] * sweep[1] + sweep[2] * sweep[2]));
    defer mesh.deinit();
    var source: [16][3]f64 = undefined;
    var stored: [16][3]f64 = undefined;
    var boxes: [16][3]@import("render_rounding.zig").Interval = undefined;
    var possible: [16][3]@import("render_rounding.zig").Interval = undefined;
    const count = 2 * points.len;
    for (0..count) |i| for (0..3) |k| {
        source[i][k] = points[i / 2][k] + if (i % 2 == 1) sweep[k] else 0;
        stored[i][k] = source[i][k];
    };
    for (offsets) |offset| for (0..3) |k| {
        stored[offset[0]][k] += offset[1][k];
    };
    for (0..count) |i| for (0..3) |k| {
        boxes[i][k] = exact(source[i][k]);
        possible[i][k] = exact(stored[i][k]);
    };
    const domain: slab.Sweep = .{ .n = points.len, .ring_lens = &.{points.len}, .source = source[0..count], .boxes = boxes[0..count], .source_error = .{ 0, 0, 0 }, .sweep = sweep, .axis = 2 };
    return slab.verifySweepProductDomain(a, &domain, mesh.tris, 0, possible[0..count]);
}

test "sweep domain accepts slanted prisms and still refuses damaged ones" {
    const slot = [_][3]f64{ .{ 0, 0, 0 }, .{ 10, 0, 0 }, .{ 10, 10, 0 }, .{ 5.01, 10, 0 }, .{ 5.01, 1, 0 }, .{ 5, 1, 0 }, .{ 5, 10, 0 }, .{ 0, 10, 0 } };
    const straight = [3]f64{ 0, 0, 4 };
    const slanted = [3]f64{ 1, 2, 4 };
    for ([_][3]f64{ straight, slanted }) |sweep| {
        try std.testing.expect(try proveSweep(&slot, sweep, &.{}));
        // Independent rounding far below the slot width is harmless.
        try std.testing.expect(try proveSweep(&slot, sweep, &.{.{ 7, .{ 1e-6, -1e-6, 1e-6 } }}));
        // Caps stay simple, but the slot is narrower than the sides may move.
        try std.testing.expect(!try proveSweep(&slot, sweep, &.{.{ 7, .{ 0.004, 0, 0 } }}));
        // One cap folds over itself.
        try std.testing.expect(!try proveSweep(&slot, sweep, &.{.{ 7, .{ -0.02, 0, 0 } }}));
        // A top vertex collapses onto its base.
        try std.testing.expect(!try proveSweep(&slot, sweep, &.{.{ 1, .{ -sweep[0], -sweep[1], -sweep[2] } }}));
    }
}
