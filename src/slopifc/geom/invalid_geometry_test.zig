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

test "rotated 12 mm hoop can use the final displacement proof without widening strict admission (#100)" {
    const prep = @import("prepared_geometry.zig");
    const source = step.document("IFC4", &.{
        metres,
        "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
        "#4=IFCDIRECTION((0.8660254037844387,0.49999999999999994,0.));",
        "#5=IFCCARTESIANPOINT((500.,0.,0.));#6=IFCAXIS2PLACEMENT3D(#5,#8,#4);#7=IFCLOCALPLACEMENT($,#6);",
        "#8=IFCDIRECTION((0.,0.,1.));",
        "#20=IFCCARTESIANPOINTLIST3D(((0.4,0.,0.),(0.,0.4,0.),(-0.4,0.,0.),(0.,-0.4,0.),(0.4,0.,0.)));",
        "#21=IFCINDEXEDPOLYCURVE(#20,(IFCARCINDEX((1,2,3)),IFCARCINDEX((3,4,5))),.F.);",
        "#40=IFCSWEPTDISKSOLID(#21,0.006,$,$,$);",
        mapped,
        "#90=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#83));",
        "#91=IFCPRODUCTDEFINITIONSHAPE($,$,(#90));",
        "#92=IFCBUILDINGELEMENTPROXY('proxy',$,'hoop',$,$,#7,#91,$,$);",
    });
    var file = try parser.parseBytes(a, source, "hoop.ifc");
    defer file.deinit();
    prep.test_render_evaluations = 0;
    var report = diag.Report{};
    var result = try native.buildReported(a, &file, flags, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(1, result.render.instance_count);
    try std.testing.expectEqual(0, report.observed_count);
    try std.testing.expectEqual(1, prep.test_render_evaluations);
    prep.test_render_evaluations = 0;
    var strict = diag.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, native.buildReported(a, &file, flags, null, &strict));
    try std.testing.expectEqual(0, prep.test_render_evaluations);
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
    return expectAcceptedIn(flags, source, volume, tolerance);
}

fn expectAcceptedIn(prepare: u32, source: []const u8, volume: f64, tolerance: f64) !void {
    for ([_]diag.Mode{ .best_effort, .strict }) |mode| {
        var file = try parser.parseBytes(a, source, "accepted.ifc");
        defer file.deinit();
        var report = diag.Report{ .mode = mode };
        var result = try native.buildReported(a, &file, prepare, null, &report);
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

/// Best effort leaves the product out for exactly this one cause, and strict fails.
fn expectRenderRejected(source: []const u8, expected: Expected) !void {
    var file = try parser.parseBytes(a, source, "rejected.ifc");
    defer file.deinit();
    var records: [8]diag.Record = undefined;
    var report = diag.Report{ .records = &records };
    var result = try native.buildReported(a, &file, flags, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 0), result.render.instance_count);
    try expectOnlyCause(&report, expected);
    var strict = diag.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, native.buildReported(a, &file, flags, null, &strict));
}

/// As above, and OBJ and STEP refuse the product for the same cause.
fn expectRejected(source: []const u8, expected: Expected) !void {
    try expectRenderRejected(source, expected);
    try expectTextRejected(source, expected);
}

fn expectTextRejected(source: []const u8, expected: Expected) !void {
    var file = try parser.parseBytes(a, source, "rejected.ifc");
    defer file.deinit();
    for ([_]diag.Mode{ .best_effort, .strict }) |mode| for ([_]conversion.Format{ .obj, .step }) |format| {
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var sidecar: std.Io.Writer.Allocating = .init(a);
        defer sidecar.deinit();
        var records: [8]diag.Record = undefined;
        var report = diag.Report{ .mode = mode, .records = &records };
        const written = conversion.write(&file, format, .{ .main = &output.writer, .sidecar = &sidecar.writer, .sidecar_name = "case.mtl" }, .{ .diagnostics = &report });
        if (mode == .strict) {
            try std.testing.expectError(error.IncompleteGeometry, written);
        } else if (format == .step) {
            try std.testing.expectError(error.NoGeometryToExport, written);
        } else {
            try std.testing.expectEqual(@as(usize, 0), (try written).stats.?.exported);
        }
        try expectOnlyCause(&report, expected);
    };
}

fn expectOnlyCause(report: *const diag.Report, expected: Expected) !void {
    try std.testing.expectEqual(@as(u64, 1), report.observed_count);
    try std.testing.expectEqual(@as(usize, 1), report.details().len);
    const record = report.details()[0];
    try std.testing.expectEqual(expected.reason, record.reason);
    try std.testing.expectEqual(expected.detail, record.detail);
    try std.testing.expectEqual(expected.sub_id, record.sub_id);
    try std.testing.expectEqual(@as(u64, 92), record.product_id);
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

const Voided = struct {
    outer: []const u8 = "(0.,0.),(300.,0.),(300.,200.),(0.,200.),(0.,0.)",
    hole: []const u8 = "(50.,50.),(150.,50.),(150.,150.),(50.,150.),(50.,50.)",
    curve: []const u8 = "#24=IFCINDEXEDPOLYCURVE(#23,$,$);",
    profile: []const u8 = "IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#22,(#24))",
    direction: []const u8 = "0.,0.,1.",
    depth: []const u8 = "100.",
    axis: []const u8 = "1.,0.,0.",
};

/// A mapped 300 x 200 x 100 mm slab with a square hole.
fn voidedSlab(comptime v: Voided) []const u8 {
    return model(millimetres, "0.01", v.axis, "#83", "#21=IFCCARTESIANPOINTLIST2D((" ++ v.outer ++ "));\n#22=IFCINDEXEDPOLYCURVE(#21,$,$);\n" ++
        "#23=IFCCARTESIANPOINTLIST2D((" ++ v.hole ++ "));\n" ++ v.curve ++ "\n#20=" ++ v.profile ++ ";\n#25=IFCDIRECTION((" ++ v.direction ++ "));\n" ++
        "#40=IFCEXTRUDEDAREASOLID(#20,#2,#25," ++ v.depth ++ ");\n" ++ mapped);
}

/// One closed polyline segment, which the source binding cannot read.
const composite =
    \\#26=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#27);
    \\#27=IFCINDEXEDPOLYCURVE(#23,$,$);
    \\#24=IFCCOMPOSITECURVE((#26),.F.);
;

test "mapped straight voided profile still binds its authored points" {
    try expectAccepted(comptime voidedSlab(.{}), 0.005e9, 1e-5);
}

test "valid mapped voided profiles outside the source binding are drawn" {
    try expectAccepted(comptime voidedSlab(.{ .curve = composite }), 0.005e9, 1e-5);
    try expectAccepted(comptime voidedSlab(.{ .axis = "0.8,0.6,0." }), 0.005e9, 1e-5);
    try expectAccepted(comptime voidedSlab(.{ .direction = "0.75,0.,1." }), 0.004e9, 1e-5);
    // More points than the binding holds.
    var ring: std.Io.Writer.Allocating = .init(a);
    defer ring.deinit();
    for (0..301) |i| {
        const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i % 300)) / 300;
        try ring.writer.print("{s}({d:.6},{d:.6})", .{ if (i == 0) "" else ",", 1000 * @cos(angle), 1000 * @sin(angle) });
    }
    const source = try std.mem.replaceOwned(u8, a, comptime voidedSlab(.{ .outer = "RING" }), "RING", ring.written());
    defer a.free(source);
    const area = 150.0 * 1e6 * @sin(2 * std.math.pi / 300.0);
    try expectAccepted(source, (area - 1e4) * 100, 1e-5);
}

test "malformed mapped voided profiles are refused whichever route could read them" {
    const open = "(50.,50.),(150.,50.),(150.,150.),(50.,150.)";
    // A boundary that does not return to its first point.
    try expectRenderRejected(comptime voidedSlab(.{ .hole = open }), .{ .detail = .invalid_composite_closure, .sub_id = 24 });
    try expectRenderRejected(comptime voidedSlab(.{ .hole = open, .curve = composite }), .{ .detail = .invalid_composite_closure, .sub_id = 24 });
    try expectRenderRejected(comptime voidedSlab(.{ .outer = "(0.,0.),(300.,0.),(300.,200.),(0.,200.)" }), .{ .detail = .invalid_composite_closure, .sub_id = 22 });
    // A solid needs an area profile.
    try expectRenderRejected(comptime voidedSlab(.{ .profile = "IFCARBITRARYPROFILEDEFWITHVOIDS(.CURVE.,$,#22,(#24))" }), .{ .detail = .invalid_attribute, .sub_id = 20 });
    try expectRenderRejected(comptime voidedSlab(.{ .profile = "IFCARBITRARYPROFILEDEFWITHVOIDS($,$,#22,(#24))" }), .{ .detail = .invalid_attribute, .sub_id = 20 });
    try expectRenderRejected(comptime voidedSlab(.{ .profile = "IFCCIRCLEHOLLOWPROFILEDEF(.CURVE.,$,$,100.,10.)" }), .{ .detail = .invalid_attribute, .sub_id = 20 });
    try expectRenderRejected(comptime voidedSlab(.{ .depth = "-100." }), .{ .detail = .invalid_dimension, .sub_id = 40 });
    try expectRenderRejected(comptime voidedSlab(.{ .hole = "(50.,50.,1.),(150.,50.),(150.,150.),(50.,150.),(50.,50.)" }), .{ .detail = .invalid_point, .sub_id = 24 });
}

/// The square hole of `voidedSlab` as a polyline, alone or in a composite.
fn polyline(comptime points: [4][]const u8, comptime in_composite: bool) []const u8 {
    const id = if (in_composite) "27" else "24";
    return "#60=" ++ points[0] ++ ";\n#61=" ++ points[1] ++ ";\n#62=" ++ points[2] ++ ";\n#63=" ++ points[3] ++ ";\n" ++
        "#" ++ id ++ "=IFCPOLYLINE((#60,#61,#62,#63,#60));" ++
        (if (in_composite) "\n#26=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#27);\n#24=IFCCOMPOSITECURVE((#26),.F.);" else "");
}

test "each point of a mapped void boundary is a two-dimensional point" {
    const flat = [4][]const u8{ "IFCCARTESIANPOINT((50.,50.))", "IFCCARTESIANPOINT((150.,50.))", "IFCCARTESIANPOINT((150.,150.))", "IFCCARTESIANPOINT((50.,150.))" };
    const lifted = [4][]const u8{ flat[0], flat[1], "IFCCARTESIANPOINT((150.,150.,8.))", flat[3] };
    const directions = [4][]const u8{ "IFCDIRECTION((50.,50.))", "IFCDIRECTION((150.,50.))", "IFCDIRECTION((150.,150.))", "IFCDIRECTION((50.,150.))" };
    inline for (.{ false, true }) |nested| {
        const id = if (nested) 27 else 24;
        try expectAccepted(comptime voidedSlab(.{ .curve = polyline(flat, nested) }), 0.005e9, 1e-5);
        try expectRenderRejected(comptime voidedSlab(.{ .curve = polyline(lifted, nested) }), .{ .detail = .invalid_point, .sub_id = id });
        try expectRenderRejected(comptime voidedSlab(.{ .curve = polyline(directions, nested) }), .{ .detail = .invalid_point, .sub_id = id });
    }
    // An indexed segment on a list of three-dimensional points.
    try expectRenderRejected(comptime voidedSlab(.{ .curve =
        \\#28=IFCCARTESIANPOINTLIST3D(((50.,50.,0.),(150.,50.,0.),(150.,150.,0.),(50.,150.,0.),(50.,50.,0.)));
        \\#27=IFCINDEXEDPOLYCURVE(#28,$,$);
        \\#26=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#27);
        \\#24=IFCCOMPOSITECURVE((#26),.F.);
    }), .{ .detail = .invalid_point, .sub_id = 27 });
}

/// Two half circles around (100, 100), centred by the placement `position`.
fn circular(comptime position: []const u8) []const u8 {
    return "#60=IFCCARTESIANPOINT((100.,100.));\n#61=IFCCARTESIANPOINT((100.,100.,8.));\n#62=" ++ position ++ ";\n" ++
        \\#63=IFCCIRCLE(#62,50.);
        \\#64=IFCTRIMMEDCURVE(#63,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(3.141592653589793)),.T.,.PARAMETER.);
        \\#65=IFCTRIMMEDCURVE(#63,(IFCPARAMETERVALUE(3.141592653589793)),(IFCPARAMETERVALUE(6.283185307179586)),.T.,.PARAMETER.);
        \\#66=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#64);
        \\#67=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#65);
        \\#24=IFCCOMPOSITECURVE((#66,#67),.F.);
    ;
}

test "an arc of a mapped void boundary lies in the profile plane" {
    try expectAccepted(comptime voidedSlab(.{ .curve = circular("IFCAXIS2PLACEMENT2D(#60,$)") }), 0.0052146e9, 1e-3);
    try expectRenderRejected(comptime voidedSlab(.{ .curve = circular("IFCAXIS2PLACEMENT2D(#61,$)") }), .{ .detail = .invalid_point, .sub_id = 64 });
    try expectRenderRejected(comptime voidedSlab(.{ .curve = circular("IFCAXIS2PLACEMENT3D(#61,$,$)") }), .{ .detail = .invalid_point, .sub_id = 64 });
}

test "a whole conic can bound a mapped void in the profile plane" {
    const centre = "#60=IFCCARTESIANPOINT((100.,100.));\n#61=IFCCARTESIANPOINT((100.,100.,8.));\n#24=IFCCIRCLE(#62,50.);\n#62=";
    try expectAccepted(comptime voidedSlab(.{ .curve = centre ++ "IFCAXIS2PLACEMENT2D(#60,$);" }), 0.0052146e9, 1e-3);
    try expectRenderRejected(comptime voidedSlab(.{ .curve = centre ++ "IFCAXIS2PLACEMENT2D(#61,$);" }), .{ .detail = .invalid_point, .sub_id = 24 });
    try expectRenderRejected(comptime voidedSlab(.{ .curve = centre ++ "IFCAXIS2PLACEMENT3D(#61,$,$);" }), .{ .detail = .invalid_point, .sub_id = 24 });
}

/// The profile of `voidedSlab`, declared as `kind` and scaled by two.
fn doubled(comptime kind: []const u8) []const u8 {
    return "IFCDERIVEDPROFILEDEF(.AREA.,$,#70,#71,$);\n#70=IFCARBITRARYPROFILEDEFWITHVOIDS(" ++ kind ++
        ",$,#22,(#24));\n#72=IFCCARTESIANPOINT((0.,0.));\n#71=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#72,2.)";
}

test "a mapped derived profile answers for the profile that it comes from" {
    const profile = comptime doubled(".AREA.");
    try expectAccepted(comptime voidedSlab(.{ .profile = profile }), 0.02e9, 1e-5);
    try expectRenderRejected(comptime voidedSlab(.{ .profile = doubled(".CURVE.") }), .{ .detail = .invalid_attribute, .sub_id = 70 });
    try expectRenderRejected(comptime voidedSlab(.{ .profile = profile, .depth = "-100." }), .{ .detail = .invalid_dimension, .sub_id = 40 });
    try expectRenderRejected(comptime voidedSlab(.{ .profile = profile, .hole = "(50.,50.),(150.,50.),(150.,150.),(50.,150.)" }), .{ .detail = .invalid_composite_closure, .sub_id = 24 });
    try expectRenderRejected(comptime voidedSlab(.{ .profile = profile, .hole = "(50.,50.,1.),(150.,50.),(150.,150.),(50.,150.),(50.,50.)" }), .{ .detail = .invalid_point, .sub_id = 24 });
    try expectRenderRejected(comptime voidedSlab(.{ .profile = profile, .curve = "#24=IFCINDEXEDPOLYCURVE(#23,(IFCLINEINDEX((1,2)),IFCLINEINDEX((3,4,1))),.F.);" }), .{ .detail = .invalid_index, .sub_id = 24 });
    // The gap of 0.00000009 mm doubles with the profile, past the precision.
    const near = comptime voidedSlab(.{ .profile = profile, .hole = "(50.,50.),(150.,50.),(150.,150.),(50.,150.),(50.00000009,50.)" });
    try expectAccepted(near, 0.02e9, 1e-5);
    const precise = try std.mem.replaceOwned(u8, a, near, "'Model',3,0.01,", "'Model',3,1.E-7,");
    defer a.free(precise);
    try expectRenderRejected(precise, .{ .detail = .invalid_composite_closure, .sub_id = 24 });
}

test "indexed segments of a mapped void boundary continue one another" {
    inline for (.{
        "IFCLINEINDEX((1,2,3)),IFCLINEINDEX((3,4,1))",
        "IFCLINEINDEX((1,2)),IFCLINEINDEX((2,3)),IFCLINEINDEX((3,4)),IFCLINEINDEX((4,5))",
    }) |segments| try expectAccepted(comptime voidedSlab(.{ .curve = "#24=IFCINDEXEDPOLYCURVE(#23,(" ++ segments ++ "),.F.);" }), 0.005e9, 1e-5);
    // The third point is the arc's middle, on the circle about (100, 100).
    const corner = "(50.,50.),(150.,50.),(170.71067811865476,100.),(150.,150.),(50.,150.)";
    try expectAccepted(comptime voidedSlab(.{ .hole = corner, .curve = "#24=IFCINDEXEDPOLYCURVE(#23,(IFCLINEINDEX((1,2)),IFCARCINDEX((2,3,4)),IFCLINEINDEX((4,5,1))),.F.);" }), 0.0048573e9, 1e-3);
    inline for (.{
        // The edge from point 2 to point 3 is missing.
        "IFCLINEINDEX((1,2)),IFCLINEINDEX((3,4,1))",
        // Equal coordinates do not join segments. Their indices do.
        "IFCLINEINDEX((1,2,3,4,5)),IFCLINEINDEX((1,2))",
        "IFCLINEINDEX((1,2)),IFCARCINDEX((3,4,1))",
        "IFCARCINDEX((1,2,3)),IFCLINEINDEX((4,1))",
        "IFCLINEINDEX((1,2,3,4)),IFCLINEINDEX((4)),IFCLINEINDEX((4,1))",
        "IFCARCINDEX((1,2,3,4)),IFCLINEINDEX((4,1))",
        "IFCARCINDEX((1,2)),IFCLINEINDEX((2,3,4,1))",
        // Only the two segment types of the schema say how to read indices.
        "IFCBOGUSINDEX((1,2,3,4,1))",
        "IFCLINEINDEX((1,2)),IFCBOGUSINDEX((2,3,4,1))",
        "(1,2,3,4,1)",
        "IFCLINEINDEX((1,2,3,4,1),(1,2))",
        "IFCLINEINDEX(1)",
    }) |segments| try expectRenderRejected(comptime voidedSlab(.{ .curve = "#24=IFCINDEXEDPOLYCURVE(#23,(" ++ segments ++ "),.F.);" }), .{ .detail = .invalid_index, .sub_id = 24 });
}

test "present indexed segments are a list" {
    // Only `$` means a polyline through every point.
    inline for (.{ "IFCLINEINDEX((1,2))", "*", "1", "()" }) |segments|
        try expectRenderRejected(comptime voidedSlab(.{ .curve = "#24=IFCINDEXEDPOLYCURVE(#23," ++ segments ++ ",$);" }), .{ .detail = .invalid_index, .sub_id = 24 });
}

test "merging indexed points does not hide an open boundary" {
    // The last point lies within 1e-10 of the one before it, and that one
    // within the declared 1e-12 of the first. The authored gap is 9e-11.
    const hole = "(2.,2.),(8.,2.),(8.,8.),(2.,8.),(2.,2.0000000000005),(2.,2.00000000009)";
    inline for (.{ "IFCLINEINDEX((1,2,3,4,5,6))", "IFCLINEINDEX((1,2,3,4,5)),IFCLINEINDEX((5,6))" }) |segments| {
        const indexed = "=IFCINDEXEDPOLYCURVE(#23,(" ++ segments ++ "),.F.);";
        inline for (.{ "#24" ++ indexed, "#27" ++ indexed ++ "\n#26=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.F.,#27);\n#24=IFCCOMPOSITECURVE((#26),.F.);" }) |curve| {
            const source = comptime voidedSlab(.{ .hole = hole, .curve = curve });
            const precise = try std.mem.replaceOwned(u8, a, source, "'Model',3,0.01,", "'Model',3,1.E-12,");
            defer a.free(precise);
            try expectRenderRejected(precise, .{ .detail = .invalid_composite_closure, .sub_id = 24 });
            try expectAccepted(source, (60000.0 - 36.0) * 100, 1e-5);
        }
    }
}

test "a mapped void boundary closes within the declared precision" {
    // The gap is 0.00000009 mm, which the ring reader treats as one point.
    const near = "(50.,50.),(150.,50.),(150.,150.),(50.,150.),(50.00000009,50.)";
    inline for (.{ "$", composite }) |curve| {
        const source = comptime voidedSlab(.{ .hole = near, .curve = if (curve.len == 1) "#24=IFCINDEXEDPOLYCURVE(#23,$,$);" else curve });
        try expectAccepted(source, 0.005e9, 1e-5);
        const precise = try std.mem.replaceOwned(u8, a, source, "'Model',3,0.01,", "'Model',3,1.E-9,");
        defer a.free(precise);
        try expectRenderRejected(precise, .{ .detail = .invalid_composite_closure, .sub_id = 24 });
    }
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

test "solid position stays in f64 even when a distant mesh would still close (#80)" {
    const common =
        \\#20=IFCCARTESIANPOINT((0.,0.));
        \\#21=IFCAXIS2PLACEMENT2D(#20,$);
        \\#22=IFCRECTANGLEPROFILEDEF(.AREA.,$,#21,0.8,0.8);
        \\#23=IFCRECTANGLEPROFILEDEF(.AREA.,$,#21,0.4,0.4);
        \\#30=IFCCARTESIANPOINT((412345.678,412345.678,0.));
        \\#31=IFCAXIS2PLACEMENT3D(#30,$,$);
        \\#32=IFCDIRECTION((0.6,0.,0.8));
        \\#33=IFCDIRECTION((0.,1.,0.));
        \\#34=IFCAXIS2PLACEMENT3D(#30,#32,#33);
        \\
    ;
    const origin = flags | @import("prepared_geometry.zig").prepare_flag_coordinate_to_origin;
    inline for (.{
        .{ "#40=IFCEXTRUDEDAREASOLID(#22,#31,#4,3.);", 1.92 },
        .{ "#40=IFCEXTRUDEDAREASOLID(#22,#34,#4,3.);", 1.92 },
        .{ "#40=IFCEXTRUDEDAREASOLIDTAPERED(#22,#31,#4,3.,#23);", 1.12 },
        .{ "#41=IFCBLOCK(#31,0.8,0.8,3.);\n#40=IFCCSGSOLID(#41);", 1.92 },
    }) |case| {
        try expectAcceptedIn(origin, comptime model(metres, "1.E-5", "1.,0.,0.", "#40", common ++ case[0]), case[1], 1e-5);
    }
}

test "distant solid frames preserve mapped placements and profile voids (#80)" {
    const profile =
        \\#30=IFCCARTESIANPOINT((412345.678,412345.678,0.));
        \\#31=IFCAXIS2PLACEMENT3D(#30,$,$);
        \\#32=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,2.,1.,0.1,$,$);
        \\#40=IFCEXTRUDEDAREASOLID(#32,#31,#4,3.);
        \\
    ;
    const origin = flags | @import("prepared_geometry.zig").prepare_flag_coordinate_to_origin;
    try expectAcceptedIn(origin, comptime model(metres, "1.E-5", "1.,0.,0.", "#40", profile), 1.68, 1e-5);
    try expectAcceptedIn(origin, comptime model(metres, "1.E-5", "1.,0.,0.", "#83", profile ++ mapped), 1.68, 1e-5);
    try expectAcceptedIn(origin, comptime model(metres, "1.E-5", "1.,0.,0.", "#83", profile ++
        \\#80=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#40));
        \\#81=IFCREPRESENTATIONMAP(#2,#80);
        \\#84=IFCDIRECTION((0.,1.,0.));
        \\#85=IFCDIRECTION((-1.,0.,0.));
        \\#82=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#84,#85,#1,2.,$);
        \\#83=IFCMAPPEDITEM(#81,#82);
    ), 13.44, 1e-5);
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

/// A thin tilted sheet swept almost within its own plane.
fn nearTangent(comptime precision: []const u8, comptime size: []const u8, comptime height: []const u8) []const u8 {
    return model(metres, precision, "1.,0.,0.", "#40", "#50=IFCCARTESIANPOINTLIST2D(((0.,0.),(" ++ size ++ ",0.),(" ++ size ++ "," ++ size ++ "),(0.," ++ size ++ "),(0.,0.)));\n" ++
        \\#21=IFCINDEXEDPOLYCURVE(#50,$,$);
        \\#20=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);
        \\#30=IFCCARTESIANPOINT((0.,0.,16384.));
        \\#31=IFCDIRECTION((-0.0011,0.,1.));
        \\#32=IFCDIRECTION((1.,0.,0.0011));
        \\#33=IFCAXIS2PLACEMENT3D(#30,#31,#32);
        \\#40=IFCEXTRUDEDAREASOLID(#20,#33,#34,0.35355341269);
    ++ "\n#34=IFCDIRECTION((0.25,0.25," ++ height ++ "));");
}

test "a near-tangent sweep is never exported inside out" {
    // Stored where it stands, the sheet's top falls below its base. The stored
    // solid is refused, and only the recentred one has the authored volume.
    inline for (.{ "0.01", "0.001", "1.E-5" }) |precision|
        // World f32 coordinates cannot hold this height, so render near the origin.
        try expectAcceptedIn(flags | @import("prepared_geometry.zig").prepare_flag_coordinate_to_origin, comptime nearTangent(precision, "1.", "0.000125"), 0.000125, 1e-3);
    // Recentring cannot help a sheet whose own extent rounds away its height,
    // even though the declared precision would allow the displacement.
    try expectRejected(comptime nearTangent("1.", "1000000.", "0.000001"), .{ .detail = .precision_loss, .sub_id = 40 });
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

/// A thin sheet with a square hole, tilted and swept almost within its plane.
fn tiltedSheet(comptime profile: []const u8, comptime item: []const u8) []const u8 {
    return model(metres, "0.01", "1.,0.,0.", item, "#20=" ++ profile ++ ";\n" ++
        \\#50=IFCCARTESIANPOINTLIST2D(((0.,0.),(11.,0.),(11.,11.),(0.,11.),(0.,0.)));
        \\#51=IFCCARTESIANPOINTLIST2D(((2.,2.),(8.,2.),(8.,8.),(2.,8.),(2.,2.)));
        \\#52=IFCCARTESIANPOINTLIST2D(((0.,0.),(5.,0.),(5.,5.),(0.,5.),(0.,0.)));
        \\#21=IFCINDEXEDPOLYCURVE(#50,$,$);
        \\#22=IFCINDEXEDPOLYCURVE(#51,$,$);
        \\#23=IFCINDEXEDPOLYCURVE(#52,$,$);
        \\#30=IFCCARTESIANPOINT((0.,0.,16384.));
        \\#31=IFCDIRECTION((-0.00109,0.,1.));
        \\#32=IFCDIRECTION((1.,0.,0.00109));
        \\#33=IFCAXIS2PLACEMENT3D(#30,#31,#32);
        \\#34=IFCDIRECTION((16.,0.,0.000138125));
        \\#40=IFCEXTRUDEDAREASOLID(#20,#33,#34,16.000009656);
    ++ "\n" ++ mapped);
}

fn expectRenderRefused(source: []const u8) !void {
    for ([_]diag.Mode{ .best_effort, .strict }) |mode| {
        var file = try parser.parseBytes(a, source, "refused.ifc");
        defer file.deinit();
        var report = diag.Report{ .mode = mode };
        if (native.buildReported(a, &file, flags, null, &report)) |built| {
            var result = built;
            defer result.render_storage.deinit(a);
            try std.testing.expectEqual(diag.Mode.best_effort, mode);
            try std.testing.expectEqual(@as(u32, 0), result.render.instance_count);
        } else |err| {
            try std.testing.expectEqual(error.IncompleteGeometry, err);
            try std.testing.expectEqual(diag.Mode.strict, mode);
        }
    }
}

test "a holed near-tangent sweep is never exported inside out" {
    inline for (.{ "#83", "#40" }) |item| {
        const origin = flags | @import("prepared_geometry.zig").prepare_flag_coordinate_to_origin;
        // Rendered 16 km from the origin, f32 positions cannot hold the height.
        try expectRenderRefused(comptime tiltedSheet("IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(#22))", item));
        try expectRenderRefused(comptime tiltedSheet("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#23)", item));
        try expectAcceptedIn(origin, comptime tiltedSheet("IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(#22))", item), 85 * 0.000138125, 1e-2);
        try expectAcceptedIn(origin, comptime tiltedSheet("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#23)", item), 25 * 0.000138125, 1e-2);
    }
}

test "faceted cube without a length unit is read in metres (#29, BRP003)" {
    try expectAccepted(comptime ringCube("", "-1.", "-1.", true), 8, 1e-6);
    try expectAccepted(comptime ringCube(metres, "-1.", "-1.", true), 8, 1e-6);
    // One corner lies one precision off the plane of its face.
    try expectAccepted(comptime ringCube("", "-1.00001", "-1.", true), 8, 1e-4);
}

test "BRP003 non-planar bounds have one outcome with and without a unit" {
    // Whether such a face is drawn or refused is not this test's concern.
    inline for (.{ .{ "-1.002", "-1." }, .{ "-1.", "-1.002" } }) |bounds| {
        var instances: [2]u32 = undefined;
        var records: [2][4]diag.Record = undefined;
        var reports: [2]diag.Report = undefined;
        inline for (.{ "", metres }, 0..) |units, i| {
            var file = try parser.parseBytes(a, comptime ringCube(units, bounds[0], bounds[1], false), "non-planar.ifc");
            defer file.deinit();
            reports[i] = .{ .records = &records[i] };
            var result = try native.buildReported(a, &file, flags, null, &reports[i]);
            defer result.render_storage.deinit(a);
            instances[i] = result.render.instance_count;
        }
        try std.testing.expectEqual(instances[0], instances[1]);
        try std.testing.expectEqual(reports[0].observed_count, reports[1].observed_count);
        for (reports[0].details(), reports[1].details()) |without, with| {
            try std.testing.expectEqual(without.reason, with.reason);
            try std.testing.expectEqual(without.detail, with.detail);
            try std.testing.expectEqual(without.sub_id, with.sub_id);
        }
    }
}

test "warped faces report each solid in render and text output, including a lifted hole (#278)" {
    const source = model(millimetres, "1.", "1.,0.,0.", "#40,#41",
        \\#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1000.,0.,0.),(1000.,1000.,0.),(0.,1000.,0.),(250.,250.,2.),(250.,750.,2.),(750.,750.,2.),(750.,250.,2.)));
        \\#21=IFCINDEXEDPOLYGONALFACEWITHVOIDS((1,2,3,4),((5,6,7,8)));
        \\#22=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1000.,0.,0.),(1500.,500.,8.),(1000.,1000.,0.),(0.,1000.,0.)));
        \\#23=IFCINDEXEDPOLYGONALFACE((1,2,3,4,5));
        \\#40=IFCPOLYGONALFACESET(#20,.F.,(#21),$);
        \\#41=IFCPOLYGONALFACESET(#22,.F.,(#23),$);
    );
    var file = try parser.parseBytes(a, source, "warped.ifc");
    defer file.deinit();
    for ([_]?conversion.Format{ null, .obj }) |format| {
        var records: [2]diag.Record = undefined;
        var report: diag.Report = .{ .records = &records };
        if (format) |fmt| {
            var output: std.Io.Writer.Allocating = .init(a);
            defer output.deinit();
            var sidecar: std.Io.Writer.Allocating = .init(a);
            defer sidecar.deinit();
            _ = try conversion.write(&file, fmt, .{ .main = &output.writer, .sidecar = &sidecar.writer, .sidecar_name = "case.mtl" }, .{ .diagnostics = &report });
            try std.testing.expectEqual(11, std.mem.count(u8, output.written(), "\nf "));
        } else {
            var result = try native.buildReported(a, &file, flags, null, &report);
            defer result.render_storage.deinit(a);
            try std.testing.expectEqual(2, result.render.instance_count);
        }
        try std.testing.expectEqual(2, report.details().len);
        try std.testing.expectEqual(1, report.counts.reasons[@backingInt(diag.Reason.invalid_geometry)]);
        for (report.details(), 0..) |record, i| {
            try std.testing.expectEqual(diag.Detail.non_planar_face, record.detail);
            try std.testing.expectEqual(40 + i, record.sub_id);
            try std.testing.expectEqual(record.item_id, record.sub_id);
            if (i == 0) try std.testing.expectApproxEqAbs(0.002, record.max_deviation_metres, 1e-12) else try std.testing.expect(record.max_deviation_metres > 0.001);
        }
    }
}

test "warped face measurement survives a mapped master but uses each product's own precision (#278)" {
    const source = model(metres, "0.01", "1.,0.,0.", "#83",
        \\#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(1.,1.,0.002),(0.,1.,0.)));
        \\#21=IFCINDEXEDPOLYGONALFACE((1,2,3,4));
        \\#40=IFCPOLYGONALFACESET(#20,.F.,(#21),$);
    ++ mapped ++
        \\#50=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.001,#2,$);
        \\#51=IFCSHAPEREPRESENTATION(#50,'Body','MappedRepresentation',(#83));
        \\#52=IFCPRODUCTDEFINITIONSHAPE($,$,(#51));
        \\#53=IFCPLATE('fine',$,$,$,$,#7,#52,$,$);
    );
    var file = try parser.parseBytes(a, source, "mapped.ifc");
    defer file.deinit();
    var records: [2]diag.Record = undefined;
    var report: diag.Report = .{ .records = &records };
    var result = try native.buildReported(a, &file, flags, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(2, result.render.instance_count);
    try std.testing.expectEqual(1, report.details().len);
    try std.testing.expectEqual(53, records[0].product_id);
    try std.testing.expectEqual(83, records[0].item_id);
    try std.testing.expectEqual(81, records[0].source_id);
    try std.testing.expectEqual(40, records[0].sub_id);
    try std.testing.expectApproxEqAbs(0.002, records[0].max_deviation_metres, 1e-12);
}

test "BRP003 closed shell of one distant face remains a precision loss" {
    inline for (.{ "", metres }) |units| {
        const source = comptime model(units, "1.E-5", "1.,0.,0.", "#40",
            \\#20=IFCCARTESIANPOINT((1000000005507.279296875,103911.76416015625,970.7666015625));
            \\#21=IFCCARTESIANPOINT((1000000006798.9052734375,102384.849609375,986.2806396484375));
            \\#22=IFCCARTESIANPOINT((1000000008258.1005859375,103613.076416015625,384.4427490234375));
            \\#23=IFCCARTESIANPOINT((1000000006966.47509765625,105139.9912109375,368.9285583496094));
            \\#24=IFCPOLYLOOP((#20,#21,#22,#23));
            \\#25=IFCFACEOUTERBOUND(#24,.T.);
            \\#26=IFCFACE((#25));
            \\#27=IFCCLOSEDSHELL((#26));
            \\#40=IFCFACETEDBREP(#27);
        );
        // The mesh is accurate about its own anchor. Only placing it in the
        // binary32 render frame, or writing it as text, loses it.
        try expectRenderRejected(source, .{ .detail = .render_precision, .sub_id = 40 });
        try expectTextRejected(source, .{ .detail = .precision_loss, .sub_id = 40 });
    }
}

test "an unusable length unit stops rendering but not text in model units" {
    try expectRenderRejected(comptime ringCube(unusable, "-1.", "-1.", true), .{ .detail = .invalid_attribute, .sub_id = 40 });
    // OBJ writes the authored numbers, whatever they measure.
    var texts: [2]std.Io.Writer.Allocating = .{ .init(a), .init(a) };
    defer for (&texts) |*text| text.deinit();
    inline for (.{ unusable, metres }, 0..) |units, i| {
        var file = try parser.parseBytes(a, comptime ringCube(units, "-1.", "-1.", true), "cube.ifc");
        defer file.deinit();
        var sidecar: std.Io.Writer.Allocating = .init(a);
        defer sidecar.deinit();
        var report = diag.Report{ .mode = .strict };
        _ = try conversion.write(&file, .obj, .{ .main = &texts[i].writer, .sidecar = &sidecar.writer, .sidecar_name = "case.mtl" }, .{ .diagnostics = &report });
        try std.testing.expectEqual(@as(u64, 0), report.observed_count);
    }
    var shapes: [2][]const u8 = undefined;
    for (&texts, &shapes) |*text, *shape| shape.* = text.written()[std.mem.indexOf(u8, text.written(), "usemtl").?..];
    try std.testing.expectEqualStrings(shapes[1], shapes[0]);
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
    // More causes than an item keeps. The lost one still names its stage.
    issues = .{};
    for ([_]diag.Detail{ .missing_reference, .invalid_point, .invalid_index, .invalid_attribute }, 1..) |detail, id| issues.addDetail(.dropped_profile, detail, id);
    issues.addDetail(.invalid_geometry, .precision_loss, 9);
    try std.testing.expect(!issues.retains(.invalid_geometry, .precision_loss));
    const Bits = @TypeOf(issues.detailsMask(.invalid_geometry));
    try std.testing.expectEqual(@as(Bits, 1) << @intCast(@backingInt(diag.Detail.source_walk)), issues.detailsMask(.invalid_geometry));
    issues.addDetail(.face_void_fallback, .unsupported_void, 9);
    try std.testing.expectEqual(@as(Bits, 1) << @intCast(@backingInt(diag.Detail.unspecified)), issues.detailsMask(.face_void_fallback));
    {
        var records: [8]diag.Record = undefined;
        var report = diag.Report{ .records = &records };
        var product = diag.Product{ .report = &report, .id = 5 };
        product.item(6, .failed, issues);
        _ = product.finishExcluded();
        var found = false;
        for (report.details()) |record| if (record.reason == .invalid_geometry) {
            try std.testing.expectEqual(diag.Detail.source_walk, record.detail);
            found = true;
        };
        try std.testing.expect(found);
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

/// Prove a prism whose stored vertices are rounded to `Stored`, then moved by `offsets`.
fn proveSweep(comptime Stored: type, points: []const [3]f64, sweep: [3]f64, offsets: []const struct { usize, [3]f64 }) !bool {
    // Only the triangles are used, so build them where any height survives.
    var near: [8][3]f64 = undefined;
    for (near[0..points.len], points) |*out, point| for (out, point, points[0]) |*value, coordinate, first| {
        value.* = coordinate - first;
    };
    var mesh = try pure_mesh.tessellateExtrude(a, a, near[0..points.len], sweep, @sqrt(sweep[0] * sweep[0] + sweep[1] * sweep[1] + sweep[2] * sweep[2]));
    defer mesh.deinit();
    var source: [16][3]f64 = undefined;
    var stored: [16][3]f64 = undefined;
    var boxes: [16][3]@import("render_rounding.zig").Interval = undefined;
    var possible: [16][3]@import("render_rounding.zig").Interval = undefined;
    const count = 2 * points.len;
    for (0..count) |i| for (0..3) |k| {
        source[i][k] = points[i / 2][k] + if (i % 2 == 1) sweep[k] else 0;
        stored[i][k] = @as(Stored, @floatCast(source[i][k]));
    };
    for (offsets) |offset| for (0..3) |k| {
        stored[offset[0]][k] += offset[1][k];
    };
    for (0..count) |i| for (0..3) |k| {
        boxes[i][k] = exact(source[i][k]);
        possible[i][k] = exact(stored[i][k]);
    };
    var axis: usize = 0;
    for (sweep, 0..) |value, k| if (@abs(value) > @abs(sweep[axis])) {
        axis = k;
    };
    const domain: slab.Sweep = .{ .n = points.len, .ring_lens = &.{points.len}, .source = source[0..count], .boxes = boxes[0..count], .source_error = .{ 0, 0, 0 }, .sweep = sweep, .axis = axis };
    return slab.verifySweepProductDomain(a, &domain, mesh.tris, 0, possible[0..count]);
}

test "sweep domain accepts slanted prisms and still refuses damaged ones" {
    const slot = [_][3]f64{ .{ 0, 0, 0 }, .{ 10, 0, 0 }, .{ 10, 10, 0 }, .{ 5.01, 10, 0 }, .{ 5.01, 1, 0 }, .{ 5, 1, 0 }, .{ 5, 10, 0 }, .{ 0, 10, 0 } };
    const straight = [3]f64{ 0, 0, 4 };
    const slanted = [3]f64{ 1, 2, 4 };
    for ([_][3]f64{ straight, slanted }) |sweep| {
        try std.testing.expect(try proveSweep(f64, &slot, sweep, &.{}));
        // Independent rounding far below the slot width is harmless.
        try std.testing.expect(try proveSweep(f64, &slot, sweep, &.{.{ 7, .{ 1e-6, -1e-6, 1e-6 } }}));
        // One slot corner leans outwards. Both slot sides still lie apart.
        try std.testing.expect(try proveSweep(f64, &slot, sweep, &.{.{ 7, .{ 0.004, 0, 0 } }}));
        // Leaning by more than the slot's width leaves the proof inconclusive.
        try std.testing.expect(!try proveSweep(f64, &slot, sweep, &.{.{ 7, .{ 0.02, 0, 0 } }}));
        // One cap folds over itself.
        try std.testing.expect(!try proveSweep(f64, &slot, sweep, &.{.{ 7, .{ -0.02, 0, 0 } }}));
        // A top vertex collapses onto its base.
        try std.testing.expect(!try proveSweep(f64, &slot, sweep, &.{.{ 1, .{ -sweep[0], -sweep[1], -sweep[2] } }}));
    }
}

test "sweep domain refuses a prism that rounding turned inside out" {
    const sheet = [_][3]f64{ .{ 0, 0, 16384 }, .{ 1, 0, 16384.0011 }, .{ 1, 1, 16384.0011 }, .{ 0, 1, 16384 } };
    // The source rises 0.000125 above its cap. Its f32 copy falls 0.000488 below.
    const sweep = [3]f64{ 0.25, 0.25, 0.0004 };
    try std.testing.expect(try proveSweep(f64, &sheet, sweep, &.{}));
    try std.testing.expect(!try proveSweep(f32, &sheet, sweep, &.{}));
    // Sound f32 storage of the same tilted sheet with a height that survives.
    try std.testing.expect(try proveSweep(f32, &sheet, .{ 0.25, 0.25, 0.25 }, &.{}));
    // Each cap is simple and faces its way, but no plane fits between them.
    const square = [_][3]f64{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } };
    const raised = [3]f64{ 0, 0, 0.0006 };
    const lowered = [3]f64{ 0, 0, -0.0006 };
    try std.testing.expect(!try proveSweep(f64, &square, .{ 0, 0, 0.001 }, &.{ .{ 0, raised }, .{ 4, raised }, .{ 3, lowered }, .{ 7, lowered } }));
}

test "a holed prism is proved across its rings" {
    const outer = [_][3]f64{ .{ 0, 0, 0 }, .{ 10, 0, 0 }, .{ 10, 10, 0 }, .{ 0, 10, 0 } };
    const left = [_][3]f64{ .{ 1, 1, 0 }, .{ 4.99, 1, 0 }, .{ 4.99, 9, 0 }, .{ 1, 9, 0 } };
    const right = [_][3]f64{ .{ 5.01, 1, 0 }, .{ 9.99, 1, 0 }, .{ 9.99, 9, 0 }, .{ 5.01, 9, 0 } };
    var mesh = try pure_mesh.tessellateExtrudeWithHoles(a, a, &outer, &.{ &left, &right }, .{ 1, 2, 4 }, 5);
    defer mesh.deinit();
    try std.testing.expect(try slab.boundsStoredPrism(a, mesh.verts, mesh.tris));
    // Base vertices of the two holes start at 8 and 16, two apart.
    const moves = [_]struct { vertex: usize, by: f32, sound: bool }{
        .{ .vertex = 11, .by = 0.003, .sound = true }, // within the web between the holes
        .{ .vertex = 11, .by = 0.05, .sound = false }, // through the web into the other hole
        .{ .vertex = 19, .by = 0.003, .sound = true }, // within the rim
        .{ .vertex = 19, .by = 0.05, .sound = false }, // out through the outer side
    };
    for (moves) |move| for (0..2) |whole| {
        // Move one top vertex, or its whole vertical edge.
        const kept = mesh.verts[3 * (move.vertex - 1) ..][0..6].*;
        defer mesh.verts[3 * (move.vertex - 1) ..][0..6].* = kept;
        mesh.verts[3 * move.vertex] += move.by;
        if (whole == 1) mesh.verts[3 * (move.vertex - 1)] += move.by;
        try std.testing.expectEqual(move.sound, try slab.boundsStoredPrism(a, mesh.verts, mesh.tris));
    };
    // The same solid with its faces turned inwards.
    var i: usize = 0;
    while (i < mesh.tris.len) : (i += 3) std.mem.swap(u32, &mesh.tris[i], &mesh.tris[i + 1]);
    try std.testing.expect(!try slab.boundsStoredPrism(a, mesh.verts, mesh.tris));
}

fn walkAndFree(allocator: std.mem.Allocator, file: *parser.IfcFile, analytic: bool) !void {
    const geom = @import("geom.zig");
    var context = try @import("preparation_context.zig").PreparationContext.init(allocator, file);
    defer context.deinit();
    const groups = (try geom.walkElementGrouped(&context, file, allocator, file.byId(92).?, .{}, analytic)) orelse return error.TestUnexpectedResult;
    defer {
        for (groups) |*group| {
            group.mesh.deinit();
            if (group.analytic_extrude) |extrude| allocator.free(extrude.edges);
        }
        allocator.free(groups);
    }
    try std.testing.expectEqual(1, groups.len);
    try std.testing.expect(groups[0].mesh.oblique);
}

test "proving an oblique sweep again leaks nothing when memory runs out" {
    inline for (.{ "IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(#22))", "IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21)" }) |profile| {
        var file = try parser.parseBytes(a, comptime model(metres, "0.01", "1.,0.,0.", "#40", "#20=" ++ profile ++ ";\n" ++
            \\#50=IFCCARTESIANPOINTLIST2D(((0.,0.),(4.,0.),(4.,4.),(0.,4.),(0.,0.)));
            \\#51=IFCCARTESIANPOINTLIST2D(((1.,1.),(3.,1.),(3.,3.),(1.,3.),(1.,1.)));
            \\#21=IFCINDEXEDPOLYCURVE(#50,$,$);
            \\#22=IFCINDEXEDPOLYCURVE(#51,$,$);
            \\#34=IFCDIRECTION((2.,0.,1.));
            \\#40=IFCEXTRUDEDAREASOLID(#20,#2,#34,2.2360679775);
        ), "oblique.ifc");
        defer file.deinit();
        for ([_]bool{ false, true }) |analytic|
            try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(a, walkAndFree, .{ &file, analytic });
    }
}

test "slanted near-collinear corner, >256-point wavy profile, and off-origin mapped bolts (#240, #205, #258)" {
    // #240: slanted extrusion with near-collinear corner is accepted without false bounds rejection.
    {
        const source = comptime model(metres, "1.E-5", "1.,0.,0.", "#40",
            \\#20=IFCCARTESIANPOINTLIST2D(((0.,0.),(1.,0.0000001),(2.,0.),(1.,2.),(0.,0.)));
            \\#21=IFCINDEXEDPOLYCURVE(#20,$,$);
            \\#22=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);
            \\#23=IFCDIRECTION((0.0335,0.,1.));
            \\#40=IFCEXTRUDEDAREASOLID(#22,#2,#23,1.);
        );
        var file = try parser.parseBytes(a, source, "slanted240.ifc");
        defer file.deinit();
        var report: diag.Report = .{ .mode = .strict };
        var res = try native.buildSelectedReportedQuality(a, &file, flags, null, null, &report, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
    }

    // #205: wavy polyline profile with >256 vertices (322 vertices) succeeds in strict mode.
    {
        var buf: std.Io.Writer.Allocating = .init(a);
        defer buf.deinit();
        try buf.writer.writeAll("ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
            "#1=IFCCARTESIANPOINT((0.,0.,0.));\n#2=IFCAXIS2PLACEMENT3D(#1,$,$);\n#3=IFCDIRECTION((0.,0.,1.));\n" ++
            "#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);\n#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
            "#6=IFCUNITASSIGNMENT((#5));\n#7=IFCPROJECT('P',$,$,$,$,$,$,(#4),#6);\n#8=IFCLOCALPLACEMENT($,#2);\n" ++
            "#20=IFCCARTESIANPOINTLIST2D((");
        const n_half: usize = 160;
        var first = true;
        for (0..n_half + 1) |i| {
            const x = 0.2 * @as(f64, @floatFromInt(i)) / 16.0;
            const y = 0.025 * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 16.0) + 0.01;
            if (!first) try buf.writer.writeByte(',');
            first = false;
            try buf.writer.print("({d:.8},{d:.8})", .{ x, y });
        }
        var j: usize = n_half + 1;
        while (j > 0) {
            j -= 1;
            const x = 0.2 * @as(f64, @floatFromInt(j)) / 16.0;
            const y = 0.025 * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(j)) / 16.0) - 0.01;
            try buf.writer.print(",({d:.8},{d:.8})", .{ x, y });
        }
        try buf.writer.writeAll(",(0.,0.01)));\n" ++
            "#21=IFCINDEXEDPOLYCURVE(#20,$,$);\n#22=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);\n" ++
            "#23=IFCEXTRUDEDAREASOLID(#22,#2,#3,3.);\n#24=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#23));\n" ++
            "#25=IFCPRODUCTDEFINITIONSHAPE($,$,(#24));\n#26=IFCWALL('W',$,$,$,$,#8,#25,$,$);\nENDSEC;\nEND-ISO-10303-21;\n");
        var file = try parser.parseBytes(a, buf.written(), "wavy205.ifc");
        defer file.deinit();
        var report: diag.Report = .{ .mode = .strict };
        var res = try native.buildSelectedReportedQuality(a, &file, flags, null, null, &report, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
    }

    // #258: mapped round bolts authored off map origin retain 1 shared master mesh.
    {
        const source =
            \\ISO-10303-21;
            \\HEADER;
            \\FILE_SCHEMA(('IFC4'));
            \\ENDSEC;
            \\DATA;
            \\#1=IFCCARTESIANPOINT((0.,0.,0.));
            \\#2=IFCAXIS2PLACEMENT3D(#1,$,$);
            \\#3=IFCDIRECTION((0.,0.,1.));
            \\#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
            \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
            \\#6=IFCUNITASSIGNMENT((#5));
            \\#7=IFCPROJECT('P',$,$,$,$,$,$,(#4),#6);
            \\#10=IFCCARTESIANPOINT((100.,0.,0.));
            \\#11=IFCAXIS2PLACEMENT3D(#10,$,$);
            \\#12=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.012);
            \\#13=IFCEXTRUDEDAREASOLID(#12,#11,#3,0.1);
            \\#14=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#13));
            \\#15=IFCREPRESENTATIONMAP(#2,#14);
            \\#16=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
            \\#17=IFCMAPPEDITEM(#15,#16);
            \\#18=IFCSHAPEREPRESENTATION(#4,'Body','MappedRepresentation',(#17));
            \\#19=IFCPRODUCTDEFINITIONSHAPE($,$,(#18));
            \\#20=IFCLOCALPLACEMENT($,#2);
            \\#21=IFCCARTESIANPOINT((0.,1.,0.));
            \\#22=IFCAXIS2PLACEMENT3D(#21,$,$);
            \\#23=IFCLOCALPLACEMENT($,#22);
            \\#30=IFCCOLUMN('C1',$,$,$,$,#20,#19,$,$);
            \\#31=IFCCOLUMN('C2',$,$,$,$,#23,#19,$,$);
            \\ENDSEC;
            \\END-ISO-10303-21;
        ;
        var file = try parser.parseBytes(a, source, "bolts258.ifc");
        defer file.deinit();
        var report: diag.Report = .{ .mode = .strict };
        var res = try native.buildSelectedReportedQuality(a, &file, flags, null, null, &report, .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.1, .max_segments = 4096 });
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 2), res.render.instance_count);
        try std.testing.expectEqual(@as(usize, 1), res.render.geometry_count);

        // Allocation failure injection across localized master retry must neither leak nor double-free.
        const Runner = struct {
            fn run(alloc: std.mem.Allocator, f: *parser.IfcFile) !void {
                var r: diag.Report = .{ .mode = .strict };
                var out = try native.buildSelectedReportedQuality(alloc, f, flags, null, null, &r, .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.1, .max_segments = 4096 });
                out.render_storage.deinit(alloc);
            }
        };
        try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(a, Runner.run, .{&file});
    }

    // #113: short-side tapered extrusion succeeds both with and without opening subtraction.
    {
        const prepared = @import("prepared_geometry.zig");
        const src = step.document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCDIRECTION((0.,0.,1.));",
            "#5=IFCCARTESIANPOINT((-5.,-5.));",
            "#6=IFCCARTESIANPOINT((5.,-5.));",
            "#7=IFCCARTESIANPOINT((5.,4.9999998));",
            "#8=IFCCARTESIANPOINT((4.9999998,5.));",
            "#9=IFCCARTESIANPOINT((-5.,5.));",
            "#10=IFCPOLYLINE((#5,#6,#7,#8,#9,#5));",
            "#11=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#10);",
            "#12=IFCCARTESIANPOINT((0.,0.));",
            "#13=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#12,0.75);",
            "#14=IFCDERIVEDPROFILEDEF(.AREA.,$,#11,#13,$);",
            "#15=IFCEXTRUDEDAREASOLIDTAPERED(#11,$,#4,3.,#14);",
            "#16=IFCSHAPEREPRESENTATION(#3,'Body','AdvancedSweptSolid',(#15));",
            "#17=IFCPRODUCTDEFINITIONSHAPE($,$,(#16));",
            "#18=IFCSLAB('short',$,$,$,$,$,#17,$,$);",
            "#19=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
            "#20=IFCUNITASSIGNMENT((#19));",
            "#21=IFCPROJECT('P',$,$,$,$,$,$,(#3),#20);",
        });
        var file = try parser.parseBytes(a, src, "short113.ifc");
        defer file.deinit();
        for ([_]u32{ flags, flags | prepared.prepare_flag_subtract_openings }) |prep_flags| {
            var report: diag.Report = .{ .mode = .strict };
            var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &report, null);
            defer res.render_storage.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
        }
    }

    // Disabling opening subtraction must leave projected-feature and local-sweep hosts uncut.
    {
        const prepared = @import("prepared_geometry.zig");
        const src = step.document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCDIRECTION((0.,0.,1.));",
            "#5=IFCLOCALPLACEMENT($,#2);",
            "#6=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);",
            "#7=IFCEXTRUDEDAREASOLID(#6,#2,#4,2.);",
            "#8=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#7));",
            "#9=IFCPRODUCTDEFINITIONSHAPE($,$,(#8));",
            "#10=IFCWALL('W',$,$,$,$,#5,#9,$,$);",
            "#11=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.5);",
            "#12=IFCEXTRUDEDAREASOLID(#11,#2,#4,2.);",
            "#13=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#12));",
            "#14=IFCPRODUCTDEFINITIONSHAPE($,$,(#13));",
            "#15=IFCPROJECTIONELEMENT('P',$,$,$,$,#5,#14,$,$);",
            "#16=IFCRELPROJECTSELEMENT('RP',$,$,$,#10,#15);",
            "#17=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);",
            "#18=IFCEXTRUDEDAREASOLID(#17,#2,#4,2.);",
            "#19=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#18));",
            "#20=IFCPRODUCTDEFINITIONSHAPE($,$,(#19));",
            "#21=IFCOPENINGELEMENT('O',$,$,$,$,#5,#20,$,$);",
            "#22=IFCRELVOIDSELEMENT('RV',$,$,$,#10,#21);",
            "#23=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
            "#24=IFCUNITASSIGNMENT((#23));",
            "#25=IFCPROJECT('PRJ',$,$,$,$,$,$,(#3),#24);",
        });
        var file = try parser.parseBytes(a, src, "no-cut.ifc");
        defer file.deinit();
        var uncut_report: diag.Report = .{ .mode = .strict };
        var uncut = try native.buildSelectedReportedQuality(a, &file, flags, null, null, &uncut_report, null);
        defer uncut.render_storage.deinit(a);
        var cut_report: diag.Report = .{ .mode = .strict };
        var cut = try native.buildSelectedReportedQuality(a, &file, flags | prepared.prepare_flag_subtract_openings, null, null, &cut_report, null);
        defer cut.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), uncut.render.instance_count);
        try std.testing.expectEqual(@as(usize, 1), cut.render.instance_count);
        // Uncut wall with projected feature has 12 triangles (box); opening cut adds hole faces.
        try std.testing.expect(cut.render_storage.geometry_index_counts[0] > uncut.render_storage.geometry_index_counts[0]);
    }
}

test "mapped voided slab draws for 0.0 and non-zero context origins (#272)" {
    const prepared = @import("prepared_geometry.zig");
    const prep_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;
    inline for (.{ "0.", "0.0", "0.000", "0.E0", "-0.3", "5." }) |height| {
        const src = comptime step.document("IFC4", &.{
            "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);",
            "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#5,$);",
            "#3=IFCUNITASSIGNMENT((#4));",
            "#4=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
            "#5=IFCAXIS2PLACEMENT3D(#6,$,$);",
            "#6=IFCCARTESIANPOINT((0.,0.," ++ height ++ "));",
            "#7=IFCAXIS2PLACEMENT3D(#8,$,$);",
            "#8=IFCCARTESIANPOINT((0.,0.,0.));",
            "#9=IFCLOCALPLACEMENT($,#7);",
            "#10=IFCDIRECTION((0.,0.,1.));",
            "#11=IFCCARTESIANPOINTLIST2D(((-7.0,-7.0),(7.0,-7.0),(7.0,7.0),(-7.0,7.0),(-7.0,-7.0)));",
            "#12=IFCINDEXEDPOLYCURVE(#11,$,.F.);",
            "#13=IFCCARTESIANPOINTLIST2D(((-4.0,-4.0),(4.0,-4.0),(4.0,4.0),(-4.0,4.0),(-4.0,-4.0)));",
            "#14=IFCINDEXEDPOLYCURVE(#13,$,.F.);",
            "#15=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#12,(#14));",
            "#16=IFCEXTRUDEDAREASOLID(#15,$,#10,0.12);",
            "#17=IFCSHAPEREPRESENTATION(#24,'Body','SweptSolid',(#16));",
            "#18=IFCREPRESENTATIONMAP(#7,#17);",
            "#19=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#8,$,$);",
            "#20=IFCMAPPEDITEM(#18,#19);",
            "#21=IFCSHAPEREPRESENTATION(#24,'Body','MappedRepresentation',(#20));",
            "#22=IFCPRODUCTDEFINITIONSHAPE($,$,(#21));",
            "#23=IFCSLAB('0000000000000000000002',$,'s',$,$,#9,#22,$,$);",
            "#24=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#2,$,.MODEL_VIEW.,$);",
        });
        var file = try parser.parseBytes(a, src, "origin272.ifc");
        defer file.deinit();
        inline for (.{ diag.Mode.best_effort, diag.Mode.strict }) |mode| {
            var report: diag.Report = .{ .mode = mode };
            var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &report, null);
            defer res.render_storage.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
            try std.testing.expectEqual(@as(usize, 0), report.observed_count);
        }
    }
}

test "IfcIndexedColourMap applies multi-colour palettes to polygonal quad and voided face sets (#273)" {
    const prepared = @import("prepared_geometry.zig");
    const prep_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;
    const src = comptime step.document("IFC4", &.{
        metres,
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
        "#4=IFCLOCALPLACEMENT($,#2);",
        "#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(1.,1.,0.),(0.,1.,0.),(0.,0.,1.),(1.,0.,1.),(1.,1.,1.),(0.,1.,1.)));",
        "#21=IFCINDEXEDPOLYGONALFACE((5,6,7,8));",
        "#22=IFCINDEXEDPOLYGONALFACE((1,4,3,2));",
        "#23=IFCINDEXEDPOLYGONALFACE((1,2,6,5));",
        "#24=IFCINDEXEDPOLYGONALFACE((2,3,7,6));",
        "#25=IFCINDEXEDPOLYGONALFACE((3,4,8,7));",
        "#26=IFCINDEXEDPOLYGONALFACE((4,1,5,8));",
        "#27=IFCPOLYGONALFACESET(#20,.T.,(#21,#22,#23,#24,#25,#26),$);",
        "#28=IFCCOLOURRGBLIST(((0.8,0.1,0.1),(0.1,0.1,0.8)));",
        "#29=IFCINDEXEDCOLOURMAP(#27,$,#28,(1,2,2,2,2,2));",
        "#30=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#27));",
        "#31=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));",
        "#32=IFCCOVERING('0000000000000000000003',$,'cube',$,$,#4,#31,$,$);",
    });
    var file = try parser.parseBytes(a, src, "colourmap273.ifc");
    defer file.deinit();
    var report: diag.Report = .{ .mode = .strict };
    var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &report, null);
    defer res.render_storage.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), report.observed_count);
    try std.testing.expectEqual(@as(usize, 2), res.render.instance_count);
    try std.testing.expectEqual(@as(usize, 2), res.render.material_count);
    var saw_red = false;
    var saw_blue = false;
    var total_tris: u32 = 0;
    for (0..res.render.instance_count) |i| {
        const g = res.render_storage.instance_geometry_indices[i];
        const m = res.render_storage.instance_material_indices[i];
        const tris = res.render_storage.geometry_index_counts[g] / 3;
        total_tris += tris;
        const r = res.render_storage.material_rgba[4 * m];
        const b = res.render_storage.material_rgba[4 * m + 2];
        if (@abs(r - 0.8) < 0.01 and @abs(b - 0.1) < 0.01) {
            saw_red = true;
            try std.testing.expectEqual(@as(u32, 2), tris);
        } else if (@abs(r - 0.1) < 0.01 and @abs(b - 0.8) < 0.01) {
            saw_blue = true;
            try std.testing.expectEqual(@as(u32, 10), tris);
        }
    }
    try std.testing.expect(saw_red and saw_blue);
    try std.testing.expectEqual(@as(u32, 12), total_tris);
}

test "half-star polygonal prisms with collinear corners report no render slivers (#274)" {
    const prepared = @import("prepared_geometry.zig");
    const prep_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;
    const outline = [_][2]f64{
        .{ 0.0, 0.0 },
        .{ 0.041311896, -0.03001485 },
        .{ 0.057091636, -0.078579896 },
        .{ 0.108155948, -0.078579896 },
        .{ 0.149467844, -0.108594746 },
        .{ 0.149467844, 0.048565046 },
        .{ 0.01577974, 0.048565046 },
    };
    for ([_]f64{ 1.0, 30.0, 300.0 }) |away| {
        var buf: std.Io.Writer.Allocating = .init(a);
        defer buf.deinit();
        const w = &buf.writer;
        try w.writeAll("ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n");
        try w.writeAll("#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);\n");
        try w.writeAll(metres ++ "\n#20=IFCCARTESIANPOINTLIST3D((");
        for ([_]f64{ 0.0, 0.02 }, 0..) |z, zi| for (outline, 0..) |p, pi| {
            if (zi != 0 or pi != 0) try w.writeByte(',');
            try w.print("({d:.9},{d:.9},{d:.2})", .{ p[0], p[1], z });
        };
        try w.writeAll("));\n");
        try w.writeAll("#21=IFCINDEXEDPOLYGONALFACE((7,6,5,4,3,2,1));\n");
        try w.writeAll("#22=IFCINDEXEDPOLYGONALFACE((8,9,10,11,12,13,14));\n");
        for (0..7) |k| {
            const nxt = (k + 1) % 7;
            try w.print("#{d}=IFCINDEXEDPOLYGONALFACE(({d},{d},{d},{d}));\n", .{ 23 + k, k + 1, nxt + 1, nxt + 8, k + 8 });
        }
        try w.writeAll("#30=IFCPOLYGONALFACESET(#20,.T.,(#21,#22,#23,#24,#25,#26,#27,#28,#29),$);\n");
        try w.writeAll("#31=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#30));\n");
        try w.writeAll("#32=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));\n");
        try w.writeAll("#33=IFCLOCALPLACEMENT($,#2);\n");
        try w.print("#34=IFCCARTESIANPOINT(({d:.1},0.,0.));#35=IFCAXIS2PLACEMENT3D(#34,$,$);#36=IFCLOCALPLACEMENT($,#35);\n", .{away});
        try w.writeAll("#37=IFCCOVERING('0000000000000000000010',$,'tile0',$,$,#33,#32,$,$);\n");
        try w.writeAll("#38=IFCCOVERING('0000000000000000000011',$,'tile1',$,$,#36,#32,$,$);\n");
        try w.writeAll("ENDSEC;END-ISO-10303-21;\n");
        var file = try parser.parseBytes(a, buf.written(), "star274.ifc");
        defer file.deinit();
        inline for (.{ diag.Mode.best_effort, diag.Mode.strict }) |mode| {
            var records: [10]diag.Record = undefined;
            var report: diag.Report = .{ .mode = mode, .capture_details = true, .records = &records };
            var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &report, null);
            defer res.render_storage.deinit(a);
            try std.testing.expectEqual(@as(usize, 0), report.observed_count);
            try std.testing.expectEqual(@as(usize, 2), res.render.instance_count);
            for (0..2) |idx| {
                const g = res.render_storage.instance_geometry_indices[idx];
                try std.testing.expectEqual(@as(u32, 24), res.render_storage.geometry_index_counts[g] / 3);
            }
        }
    }
}

test "scaled mapped cable builds cleanly under legacy sampling (#277)" {
    const prepared = @import("prepared_geometry.zig");
    const prep_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;
    const adaptive: ?@import("curve_quality.zig").Options = .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35, .max_segments = 4096 };
    inline for (.{ .{ "1.E-5", false }, .{ "1.E-3", true } }) |case| {
        const src = comptime step.document("IFC4X3_ADD2", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3," ++ case[0] ++ ",#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            // Cable coordinates and radius scaled up by 1000x, then mapped back by 0.001x.
            "#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(0.,0.,-530.865),(450.,0.,-532.114),(402000.,21060.,333.613),(1374400.,314060.,-37.9),(1374400.,314060.,1274.291)));",
            "#21=IFCINDEXEDPOLYCURVE(#20,$,.F.);",
            "#22=IFCSWEPTDISKSOLID(#21,6.,$,$,$);",
            "#23=IFCSHAPEREPRESENTATION(#3,'Body','AdvancedSweptSolid',(#22));",
            "#24=IFCREPRESENTATIONMAP(#2,#23);",
            "#25=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,0.001,$);",
            "#26=IFCMAPPEDITEM(#24,#25);",
            "#27=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#26));",
            "#28=IFCPRODUCTDEFINITIONSHAPE($,$,(#27));",
            "#29=IFCCABLESEGMENT('0000000000000000000020',$,'cable',$,$,#4,#28,$,$);",
        });
        var file = try parser.parseBytes(a, src, "scaled-cable277.ifc");
        defer file.deinit();
        for ([_]?@import("curve_quality.zig").Options{ null, adaptive }) |quality| {
            inline for (.{ diag.Mode.best_effort, diag.Mode.strict }) |mode| {
                if (mode == .strict and !case[1]) continue;
                var records: [8]diag.Record = undefined;
                var report: diag.Report = .{ .mode = mode, .capture_details = true, .records = &records };
                var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &report, quality);
                defer res.render_storage.deinit(a);
                try std.testing.expectEqual(@as(usize, 0), report.observed_count);
                try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
            }
        }
    }
}

test "IfcPolygonalFaceSet reuses scratch per face, fits tight scratch budget, and preserves voids and colour maps (#308)" {
    const mapping = @import("mapping.zig");
    const prepared = @import("prepared_geometry.zig");
    const prep_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;

    // 1) Large 100x100 grid (20,000 triangle faces, 10,201 shared points) inside a tight
    //    4 MiB scratch arena (old unindexed path duplicated 60,000 vertices + weld table).
    {
        const side: usize = 100;
        const n = side + 1;
        var buf: std.Io.Writer.Allocating = .init(a);
        defer buf.deinit();
        const w = &buf.writer;
        try w.writeAll("ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n");
        try w.writeAll("#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);\n");
        try w.writeAll(metres ++ "\n#20=IFCCARTESIANPOINTLIST3D((");
        for (0..n) |i| for (0..n) |j| {
            if (i != 0 or j != 0) try w.writeByte(',');
            const x = @as(f64, @floatFromInt(i)) / 10.0;
            const y = @as(f64, @floatFromInt(j)) / 10.0;
            try w.print("({d:.4},{d:.4},{d:.4})", .{ x, y, @sin(x) });
        };
        try w.writeAll("));\n");
        var next_id: usize = 30;
        const first_face = next_id;
        for (0..side) |i| for (0..side) |j| {
            const p0 = i * n + j + 1;
            const p1 = p0 + n;
            const p2 = p1 + 1;
            const p3 = p0 + 1;
            try w.print("#{d}=IFCINDEXEDPOLYGONALFACE(({d},{d},{d}));\n", .{ next_id, p0, p1, p2 });
            next_id += 1;
            try w.print("#{d}=IFCINDEXEDPOLYGONALFACE(({d},{d},{d}));\n", .{ next_id, p0, p2, p3 });
            next_id += 1;
        };
        const face_count = next_id - first_face;
        const pfs_id = next_id;
        try w.print("#{d}=IFCPOLYGONALFACESET(#20,.F.,(", .{pfs_id});
        for (0..face_count) |k| {
            if (k != 0) try w.writeByte(',');
            try w.print("#{d}", .{first_face + k});
        }
        try w.writeAll("),$);\nENDSEC;END-ISO-10303-21;\n");

        var file = try parser.parseBytes(a, buf.written(), "pfs308.ifc");
        defer file.deinit();

        // Measure peak scratch bytes used by collectFacetedWithReplay in an ArenaAllocator.
        const TrackingAllocator = struct {
            child: std.mem.Allocator,
            total_allocated: usize = 0,
            limit: usize,

            fn allocator(self: *@This()) std.mem.Allocator {
                return .{
                    .ptr = self,
                    .vtable = &.{
                        .alloc = allocFn,
                        .resize = resizeFn,
                        .remap = remapFn,
                        .free = freeFn,
                    },
                };
            }
            fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.total_allocated + len > self.limit) return null;
                const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
                self.total_allocated += len;
                return ptr;
            }
            fn resizeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (new_len > mem.len and self.total_allocated + (new_len - mem.len) > self.limit) return false;
                if (!self.child.rawResize(mem, alignment, new_len, ret_addr)) return false;
                if (new_len > mem.len) self.total_allocated += new_len - mem.len;
                return true;
            }
            fn remapFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (new_len > mem.len and self.total_allocated + (new_len - mem.len) > self.limit) return null;
                const ptr = self.child.rawRemap(mem, alignment, new_len, ret_addr) orelse return null;
                if (new_len > mem.len) self.total_allocated += new_len - mem.len;
                return ptr;
            }
            fn freeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.child.rawFree(mem, alignment, ret_addr);
            }
        };

        var tracker = TrackingAllocator{ .child = a, .limit = 3 * 1024 * 1024 };
        var arena = std.heap.ArenaAllocator.init(tracker.allocator());
        defer arena.deinit();
        const faceted = (try mapping.collectFacetedWithReplay(&file, arena.allocator(), file.byId(pfs_id).?, .identity(), null, false, null)).?;
        try std.testing.expectEqual(@as(usize, n * n), faceted.verts.len);
        try std.testing.expectEqual(@as(usize, 2 * side * side), faceted.tris.len);
        try std.testing.expect(!faceted.verts_are_welded);
        try std.testing.expect(tracker.total_allocated < 3 * 1024 * 1024);
    }

    // 2) Voided polygonal faces + IfcIndexedColourMap still track per-face colour and preserve holes.
    {
        const src = step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(4.,0.,0.),(4.,3.,0.),(0.,3.,0.),(1.,1.,0.),(3.,1.,0.),(3.,2.,0.),(1.,2.,0.),(5.,0.,0.),(7.,0.,0.),(7.,2.,0.),(5.,2.,0.)));",
            "#21=IFCINDEXEDPOLYGONALFACEWITHVOIDS((1,2,3,4),((5,6,7,8)));",
            "#22=IFCINDEXEDPOLYGONALFACE((9,10,11,12));",
            "#23=IFCPOLYGONALFACESET(#20,.F.,(#21,#22),$);",
            "#24=IFCCOLOURRGBLIST(((0.9,0.1,0.1),(0.1,0.9,0.1)));",
            "#25=IFCINDEXEDCOLOURMAP(#23,$,#24,(1,2));",
            "#26=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#23));",
            "#27=IFCPRODUCTDEFINITIONSHAPE($,$,(#26));",
            "#28=IFCCOVERING('0000000000000000000308',$,'voids-colour',$,$,#4,#27,$,$);",
        });
        var file = try parser.parseBytes(a, src, "pfs308-void-colour.ifc");
        defer file.deinit();
        var report: diag.Report = .{ .mode = .strict };
        var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &report, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), report.observed_count);
        try std.testing.expectEqual(@as(usize, 2), res.render.instance_count);
        try std.testing.expectEqual(@as(usize, 2), res.render.material_count);
        var red_tris: u32 = 0;
        var green_tris: u32 = 0;
        for (0..res.render.instance_count) |i| {
            const g = res.render_storage.instance_geometry_indices[i];
            const m = res.render_storage.instance_material_indices[i];
            const tris = res.render_storage.geometry_index_counts[g] / 3;
            if (res.render_storage.material_rgba[4 * m] > 0.5) red_tris = tris else green_tris = tris;
        }
        try std.testing.expectEqual(@as(u32, 8), red_tris);
        try std.testing.expectEqual(@as(u32, 2), green_tris);
    }

    // 3) Repeated voided polygonal faces reuse per-face scratch instead of retaining
    //    per-face projection/bridging allocations in the product scratch arena.
    {
        const count: usize = 400;
        var buf: std.Io.Writer.Allocating = .init(a);
        defer buf.deinit();
        const w = &buf.writer;
        try w.writeAll("ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n");
        try w.writeAll("#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);\n");
        try w.writeAll(metres ++ "\n#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(4.,0.,0.),(4.,3.,0.),(0.,3.,0.),(1.,1.,0.),(3.,1.,0.),(3.,2.,0.),(1.,2.,0.)));\n");
        for (0..count) |k| {
            try w.print("#{d}=IFCINDEXEDPOLYGONALFACEWITHVOIDS((1,2,3,4),((5,6,7,8)));\n", .{30 + k});
        }
        const pfs_id = 30 + count;
        try w.print("#{d}=IFCPOLYGONALFACESET(#20,.F.,(", .{pfs_id});
        for (0..count) |k| {
            if (k != 0) try w.writeByte(',');
            try w.print("#{d}", .{30 + k});
        }
        try w.writeAll("),$);\nENDSEC;END-ISO-10303-21;\n");

        var file = try parser.parseBytes(a, buf.written(), "pfs308-void-reuse.ifc");
        defer file.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const faceted = (try mapping.collectFacetedWithReplay(&file, arena.allocator(), file.byId(pfs_id).?, .identity(), null, false, null)).?;
        try std.testing.expectEqual(@as(usize, 8), faceted.verts.len);
        try std.testing.expectEqual(@as(usize, count * 8), faceted.tris.len);
        try std.testing.expect(!faceted.verts_are_welded);
        // 400 voided faces share 8 welded vertices and reuse a single per-face scratch arena:
        // total retained arena memory stays well under 512 KiB.
        try std.testing.expect(arena.queryCapacity() < 512 * 1024);
    }

    // 4) Large coordinates (X = 100000000..100000001) must preserve full f64 coordinates
    //    through triangulation so rebasing succeeds in strict mode (both uncoloured and coloured),
    //    and an unused point sharing an f32 key with a referenced point must never overwrite it.
    inline for (.{ false, true }) |coloured| {
        const src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            // Point 1 is unused and collides in f32 with point 2 & point 3 at 1e8.
            "#20=IFCCARTESIANPOINTLIST3D(((100000000.0,0.,0.),(100000000.0,0.,0.),(100000001.0,0.,0.),(100000001.0,1.,0.),(100000000.0,1.,0.)));",
            "#21=IFCINDEXEDPOLYGONALFACE((2,3,4,5));",
            "#22=IFCPOLYGONALFACESET(#20,.F.,(#21),$);",
            if (coloured) "#23=IFCCOLOURRGBLIST(((0.8,0.2,0.2)));\n#24=IFCINDEXEDCOLOURMAP(#22,$,#23,(1));" else "",
            "#25=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#22));",
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));",
            "#27=IFCCOVERING('0000000000000000003081',$,'far-square',$,$,#4,#26,$,$);",
        });
        var file = try parser.parseBytes(a, src, "pfs308-far.ifc");
        defer file.deinit();
        var report: diag.Report = .{ .mode = .strict };
        var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &report, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), report.observed_count);
        try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
        const g = res.render_storage.instance_geometry_indices[0];
        try std.testing.expectEqual(@as(u32, 2), res.render_storage.geometry_index_counts[g] / 3);
    }

    // 5) Unused outlier coordinate (9999, 8888, 7777) in IfcCartesianPointList3D must be
    //    compacted out so vertex count (3) and bounds (0,0,0)..(2,1,0) match with or without colours.
    inline for (.{ false, true }) |coloured| {
        const src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(2.,0.,0.),(0.,1.,0.),(9999.,8888.,7777.)));",
            "#21=IFCINDEXEDPOLYGONALFACE((1,2,3));",
            "#22=IFCPOLYGONALFACESET(#20,.F.,(#21),$);",
            if (coloured) "#23=IFCCOLOURRGBLIST(((0.2,0.7,0.3)));\n#24=IFCINDEXEDCOLOURMAP(#22,$,#23,(1));" else "",
            "#25=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#22));",
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));",
            "#27=IFCCOVERING('0000000000000000003082',$,'unused-pt',$,$,#4,#26,$,$);",
        });
        var file = try parser.parseBytes(a, src, "pfs308-unused.ifc");
        defer file.deinit();
        var report: diag.Report = .{ .mode = .strict };
        var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &report, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), report.observed_count);
        try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
        const g = res.render_storage.instance_geometry_indices[0];
        try std.testing.expectEqual(@as(u32, 3), res.render_storage.geometry_vertex_counts[g]);
        try std.testing.expectEqual(@as(u32, 1), res.render_storage.geometry_index_counts[g] / 3);
        const b = res.render_storage.geometry_bounds[g * 6 ..][0..6];
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), b[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), b[1], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), b[2], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), b[3], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), b[4], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), b[5], 1e-4);
    }
}

test "surface model honours caller CurveQuality, reports coarsening, rejects cyclic units and malformed members (#293)" {
    const prepared = @import("prepared_geometry.zig");
    const cq = @import("curve_quality.zig");
    const prep_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;

    // 1) 1 m radius circular IfcAdvancedFace in IfcShellBasedSurfaceModel scales segment
    //    count with caller CurveQuality (chord 0.05 vs 0.00001).
    {
        const src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((1.,0.,0.));",
            "#21=IFCVERTEXPOINT(#20);",
            "#22=IFCCIRCLE(#2,1.);",
            "#23=IFCEDGECURVE(#21,#21,#22,.T.);",
            "#24=IFCORIENTEDEDGE(*,*,#23,.T.);",
            "#25=IFCEDGELOOP((#24));",
            "#26=IFCFACEOUTERBOUND(#25,.T.);",
            "#27=IFCPLANE(#2);",
            "#28=IFCADVANCEDFACE((#26),#27,.T.);",
            "#29=IFCOPENSHELL((#28));",
            "#30=IFCSHELLBASEDSURFACEMODEL((#29));",
            "#31=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#30));",
            "#32=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));",
            "#33=IFCCOVERING('0000000000000000002931',$,'disc',$,$,#4,#32,$,$);",
        });
        var file = try parser.parseBytes(a, src, "disc293.ifc");
        defer file.deinit();
        var coarse_report: diag.Report = .{ .mode = .strict };
        var coarse = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &coarse_report, cq.Options{ .chord_error_metres = 0.05, .max_angle_radians = 0.35, .max_segments = 4096 });
        defer coarse.render_storage.deinit(a);
        var fine_report: diag.Report = .{ .mode = .strict };
        var fine_res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &fine_report, cq.Options{ .chord_error_metres = 0.00001, .max_angle_radians = 0.35, .max_segments = 4096 });
        defer fine_res.render_storage.deinit(a);
        const coarse_tris = coarse.render_storage.geometry_index_counts[coarse.render_storage.instance_geometry_indices[0]] / 3;
        const fine_tris = fine_res.render_storage.geometry_index_counts[fine_res.render_storage.instance_geometry_indices[0]] / 3;
        try std.testing.expect(coarse_tris < 30);
        try std.testing.expect(fine_tris > 500);
    }

    // 2) 2,000 m radius circular trim triggers display coarsening (>4096 segments -> 2222):
    //    best_effort records resource_limit and strict mode rejects it.
    {
        const src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((2000.,0.,0.));",
            "#21=IFCVERTEXPOINT(#20);",
            "#22=IFCCIRCLE(#2,2000.);",
            "#23=IFCEDGECURVE(#21,#21,#22,.T.);",
            "#24=IFCORIENTEDEDGE(*,*,#23,.T.);",
            "#25=IFCEDGELOOP((#24));",
            "#26=IFCFACEOUTERBOUND(#25,.T.);",
            "#27=IFCPLANE(#2);",
            "#28=IFCADVANCEDFACE((#26),#27,.T.);",
            "#29=IFCOPENSHELL((#28));",
            "#30=IFCSHELLBASEDSURFACEMODEL((#29));",
            "#31=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#30));",
            "#32=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));",
            "#33=IFCCOVERING('0000000000000000002932',$,'huge-disc',$,$,#4,#32,$,$);",
        });
        var file = try parser.parseBytes(a, src, "coarsen293.ifc");
        defer file.deinit();
        const q = cq.Options{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35, .max_segments = 4096 };
        var records: [8]diag.Record = undefined;
        var be_report: diag.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        var be = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &be_report, q);
        defer be.render_storage.deinit(a);
        try std.testing.expect(be_report.observed_count > 0);
        try std.testing.expectEqual(diag.Reason.resource_limit, records[0].reason);

        var strict_report: diag.Report = .{ .mode = .strict };
        try std.testing.expectError(
            error.IncompleteGeometry,
            native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &strict_report, q),
        );
    }

    // 3) Cyclic conversion-based unit on a shallow 10 mm-rise B-spline dome in both
    //    IfcShellBasedSurfaceModel and IfcFaceBasedSurfaceModel fails cleanly instead
    //    of silently flattening to 2 planar triangles.
    inline for (.{
        "#50=IFCOPENSHELL((#48));\n#51=IFCSHELLBASEDSURFACEMODEL((#50));",
        "#50=IFCCONNECTEDFACESET((#48));\n#51=IFCFACEBASEDSURFACEMODEL((#50));",
    }) |model_decl| {
        const src = comptime step.document("IFC4", &.{
            unusable,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((0.,0.,0.));#21=IFCCARTESIANPOINT((0.,5.,0.));#22=IFCCARTESIANPOINT((0.,10.,0.));",
            "#23=IFCCARTESIANPOINT((5.,0.,0.));#24=IFCCARTESIANPOINT((5.,5.,0.04));#25=IFCCARTESIANPOINT((5.,10.,0.));",
            "#26=IFCCARTESIANPOINT((10.,0.,0.));#27=IFCCARTESIANPOINT((10.,5.,0.));#28=IFCCARTESIANPOINT((10.,10.,0.));",
            "#30=IFCVERTEXPOINT(#20);#31=IFCVERTEXPOINT(#26);#32=IFCVERTEXPOINT(#28);#33=IFCVERTEXPOINT(#22);",
            "#34=IFCPOLYLINE((#20,#26));#35=IFCPOLYLINE((#26,#28));#36=IFCPOLYLINE((#28,#22));#37=IFCPOLYLINE((#22,#20));",
            "#38=IFCEDGECURVE(#30,#31,#34,.T.);#39=IFCEDGECURVE(#31,#32,#35,.T.);#40=IFCEDGECURVE(#32,#33,#36,.T.);#41=IFCEDGECURVE(#33,#30,#37,.T.);",
            "#42=IFCORIENTEDEDGE(*,*,#38,.T.);#43=IFCORIENTEDEDGE(*,*,#39,.T.);#44=IFCORIENTEDEDGE(*,*,#40,.T.);#45=IFCORIENTEDEDGE(*,*,#41,.T.);",
            "#46=IFCEDGELOOP((#42,#43,#44,#45));",
            "#47=IFCFACEOUTERBOUND(#46,.T.);",
            "#49=IFCBSPLINESURFACEWITHKNOTS(2,2,((#20,#21,#22),(#23,#24,#25),(#26,#27,#28)),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.);",
            "#48=IFCADVANCEDFACE((#47),#49,.T.);",
            model_decl,
            "#52=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#51));",
            "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));",
            "#54=IFCCOVERING('0000000000000000002933',$,'cyclic-dome',$,$,#4,#53,$,$);",
        });
        var file = try parser.parseBytes(a, src, "cyclic293.ifc");
        defer file.deinit();
        const q = cq.Options{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35, .max_segments = 4096 };
        var records: [8]diag.Record = undefined;
        var be_report: diag.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        var be = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &be_report, q);
        defer be.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), be.render.instance_count);
        try std.testing.expect(be_report.observed_count > 0);
        try std.testing.expectEqual(diag.Reason.invalid_geometry, records[0].reason);
    }

    // 4) All-advanced surface model with a valid face, a `$` face member, and a missing
    //    shell ref `#999999` must report dropped_topology and fail strict mode.
    {
        const src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((0.,0.,0.));#21=IFCCARTESIANPOINT((2.,0.,0.));#22=IFCCARTESIANPOINT((0.,2.,0.));",
            "#23=IFCVERTEXPOINT(#20);#24=IFCVERTEXPOINT(#21);#25=IFCVERTEXPOINT(#22);",
            "#26=IFCPOLYLINE((#20,#21));#27=IFCPOLYLINE((#21,#22));#28=IFCPOLYLINE((#22,#20));",
            "#29=IFCEDGECURVE(#23,#24,#26,.T.);#30=IFCEDGECURVE(#24,#25,#27,.T.);#31=IFCEDGECURVE(#25,#23,#28,.T.);",
            "#32=IFCORIENTEDEDGE(*,*,#29,.T.);#33=IFCORIENTEDEDGE(*,*,#30,.T.);#34=IFCORIENTEDEDGE(*,*,#31,.T.);",
            "#35=IFCEDGELOOP((#32,#33,#34));",
            "#36=IFCFACEOUTERBOUND(#35,.T.);",
            "#37=IFCPLANE(#2);",
            "#38=IFCADVANCEDFACE((#36),#37,.T.);",
            "#39=IFCOPENSHELL((#38,$));",
            "#40=IFCSHELLBASEDSURFACEMODEL((#39,#999999));",
            "#41=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#40));",
            "#42=IFCPRODUCTDEFINITIONSHAPE($,$,(#41));",
            "#43=IFCCOVERING('0000000000000000002934',$,'malformed-sbsm',$,$,#4,#42,$,$);",
        });
        var file = try parser.parseBytes(a, src, "malformed293.ifc");
        defer file.deinit();
        var records: [8]diag.Record = undefined;
        var be_report: diag.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        var be = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &be_report, null);
        defer be.render_storage.deinit(a);
        try std.testing.expect(be_report.observed_count > 0);
        try std.testing.expectEqual(diag.Reason.dropped_topology, records[0].reason);

        var strict_report: diag.Report = .{ .mode = .strict };
        try std.testing.expectError(
            error.IncompleteGeometry,
            native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &strict_report, null),
        );
    }

    // 5) Omitted (null) CurveQuality with valid metre units refines a shallow 10 mm-rise
    //    B-spline dome in both IfcShellBasedSurfaceModel and IfcFaceBasedSurfaceModel
    //    (never flattening to 2 triangles at Z=0), while cyclic units still fail cleanly.
    inline for (.{
        "#50=IFCOPENSHELL((#48));\n#51=IFCSHELLBASEDSURFACEMODEL((#50));",
        "#50=IFCCONNECTEDFACESET((#48));\n#51=IFCFACEBASEDSURFACEMODEL((#50));",
    }) |model_decl| {
        const valid_src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((0.,0.,0.));#21=IFCCARTESIANPOINT((0.,5.,0.));#22=IFCCARTESIANPOINT((0.,10.,0.));",
            "#23=IFCCARTESIANPOINT((5.,0.,0.));#24=IFCCARTESIANPOINT((5.,5.,0.04));#25=IFCCARTESIANPOINT((5.,10.,0.));",
            "#26=IFCCARTESIANPOINT((10.,0.,0.));#27=IFCCARTESIANPOINT((10.,5.,0.));#28=IFCCARTESIANPOINT((10.,10.,0.));",
            "#30=IFCVERTEXPOINT(#20);#31=IFCVERTEXPOINT(#26);#32=IFCVERTEXPOINT(#28);#33=IFCVERTEXPOINT(#22);",
            "#34=IFCPOLYLINE((#20,#26));#35=IFCPOLYLINE((#26,#28));#36=IFCPOLYLINE((#28,#22));#37=IFCPOLYLINE((#22,#20));",
            "#38=IFCEDGECURVE(#30,#31,#34,.T.);#39=IFCEDGECURVE(#31,#32,#35,.T.);#40=IFCEDGECURVE(#32,#33,#36,.T.);#41=IFCEDGECURVE(#33,#30,#37,.T.);",
            "#42=IFCORIENTEDEDGE(*,*,#38,.T.);#43=IFCORIENTEDEDGE(*,*,#39,.T.);#44=IFCORIENTEDEDGE(*,*,#40,.T.);#45=IFCORIENTEDEDGE(*,*,#41,.T.);",
            "#46=IFCEDGELOOP((#42,#43,#44,#45));",
            "#47=IFCFACEOUTERBOUND(#46,.T.);",
            "#49=IFCBSPLINESURFACEWITHKNOTS(2,2,((#20,#21,#22),(#23,#24,#25),(#26,#27,#28)),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.);",
            "#48=IFCADVANCEDFACE((#47),#49,.T.);",
            model_decl,
            "#52=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#51));",
            "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));",
            "#54=IFCCOVERING('0000000000000000002935',$,'shallow-dome',$,$,#4,#53,$,$);",
        });
        var file = try parser.parseBytes(a, valid_src, "shallow-null-q.ifc");
        defer file.deinit();
        var strict_report: diag.Report = .{ .mode = .strict };
        var res = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &strict_report, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), strict_report.observed_count);
        try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
        const g = res.render_storage.instance_geometry_indices[0];
        const tris = res.render_storage.geometry_index_counts[g] / 3;
        try std.testing.expect(tris >= 50);
        const b = res.render_storage.geometry_bounds[g * 6 ..][0..6];
        try std.testing.expectApproxEqAbs(@as(f32, 0.01), b[5], 0.002);

        const cyclic_src = comptime step.document("IFC4", &.{
            unusable,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((0.,0.,0.));#21=IFCCARTESIANPOINT((0.,5.,0.));#22=IFCCARTESIANPOINT((0.,10.,0.));",
            "#23=IFCCARTESIANPOINT((5.,0.,0.));#24=IFCCARTESIANPOINT((5.,5.,0.04));#25=IFCCARTESIANPOINT((5.,10.,0.));",
            "#26=IFCCARTESIANPOINT((10.,0.,0.));#27=IFCCARTESIANPOINT((10.,5.,0.));#28=IFCCARTESIANPOINT((10.,10.,0.));",
            "#30=IFCVERTEXPOINT(#20);#31=IFCVERTEXPOINT(#26);#32=IFCVERTEXPOINT(#28);#33=IFCVERTEXPOINT(#22);",
            "#34=IFCPOLYLINE((#20,#26));#35=IFCPOLYLINE((#26,#28));#36=IFCPOLYLINE((#28,#22));#37=IFCPOLYLINE((#22,#20));",
            "#38=IFCEDGECURVE(#30,#31,#34,.T.);#39=IFCEDGECURVE(#31,#32,#35,.T.);#40=IFCEDGECURVE(#32,#33,#36,.T.);#41=IFCEDGECURVE(#33,#30,#37,.T.);",
            "#42=IFCORIENTEDEDGE(*,*,#38,.T.);#43=IFCORIENTEDEDGE(*,*,#39,.T.);#44=IFCORIENTEDEDGE(*,*,#40,.T.);#45=IFCORIENTEDEDGE(*,*,#41,.T.);",
            "#46=IFCEDGELOOP((#42,#43,#44,#45));",
            "#47=IFCFACEOUTERBOUND(#46,.T.);",
            "#49=IFCBSPLINESURFACEWITHKNOTS(2,2,((#20,#21,#22),(#23,#24,#25),(#26,#27,#28)),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.);",
            "#48=IFCADVANCEDFACE((#47),#49,.T.);",
            model_decl,
            "#52=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#51));",
            "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));",
            "#54=IFCCOVERING('0000000000000000002936',$,'cyclic-null-q',$,$,#4,#53,$,$);",
        });
        var cfile = try parser.parseBytes(a, cyclic_src, "cyclic-null-q.ifc");
        defer cfile.deinit();
        var records: [8]diag.Record = undefined;
        var be_report: diag.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        var be = try native.buildSelectedReportedQuality(a, &cfile, prep_flags, null, null, &be_report, null);
        defer be.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), be.render.instance_count);
        try std.testing.expect(be_report.observed_count > 0);
    }

    // 6) Empty shell IFCOPENSHELL(()) alongside a valid advanced face reports
    //    dropped_topology and fails strict mode.
    {
        const src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((0.,0.,0.));#21=IFCCARTESIANPOINT((2.,0.,0.));#22=IFCCARTESIANPOINT((0.,2.,0.));",
            "#23=IFCVERTEXPOINT(#20);#24=IFCVERTEXPOINT(#21);#25=IFCVERTEXPOINT(#22);",
            "#26=IFCPOLYLINE((#20,#21));#27=IFCPOLYLINE((#21,#22));#28=IFCPOLYLINE((#22,#20));",
            "#29=IFCEDGECURVE(#23,#24,#26,.T.);#30=IFCEDGECURVE(#24,#25,#27,.T.);#31=IFCEDGECURVE(#25,#23,#28,.T.);",
            "#32=IFCORIENTEDEDGE(*,*,#29,.T.);#33=IFCORIENTEDEDGE(*,*,#30,.T.);#34=IFCORIENTEDEDGE(*,*,#31,.T.);",
            "#35=IFCEDGELOOP((#32,#33,#34));",
            "#36=IFCFACEOUTERBOUND(#35,.T.);",
            "#37=IFCPLANE(#2);",
            "#38=IFCADVANCEDFACE((#36),#37,.T.);",
            "#39=IFCOPENSHELL((#38));",
            "#40=IFCOPENSHELL(());",
            "#41=IFCSHELLBASEDSURFACEMODEL((#39,#40));",
            "#42=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#41));",
            "#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));",
            "#44=IFCCOVERING('0000000000000000002937',$,'empty-shell',$,$,#4,#43,$,$);",
        });
        var file = try parser.parseBytes(a, src, "empty-shell293.ifc");
        defer file.deinit();
        var records: [8]diag.Record = undefined;
        var be_report: diag.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        var be = try native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &be_report, null);
        defer be.render_storage.deinit(a);
        try std.testing.expect(be_report.observed_count > 0);
        try std.testing.expectEqual(diag.Reason.dropped_topology, records[0].reason);

        var strict_report: diag.Report = .{ .mode = .strict };
        try std.testing.expectError(
            error.IncompleteGeometry,
            native.buildSelectedReportedQuality(a, &file, prep_flags, null, null, &strict_report, null),
        );
    }

    // 7) Opening subtraction on a closed cylindrical IfcShellBasedSurfaceModel honors
    //    CurveQuality (chord 0.05 vs 0.00001) and does not silently cut display-coarsened geometry.
    {
        const cyl_opening_src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((0.,0.,4.));",
            "#21=IFCAXIS2PLACEMENT3D(#20,$,$);",
            "#22=IFCCARTESIANPOINT((1.,0.,0.));",
            "#23=IFCCARTESIANPOINT((1.,0.,4.));",
            "#24=IFCVERTEXPOINT(#22);",
            "#25=IFCVERTEXPOINT(#23);",
            "#26=IFCCIRCLE(#2,1.);",
            "#27=IFCCIRCLE(#21,1.);",
            "#28=IFCPOLYLINE((#22,#23));",
            "#29=IFCEDGECURVE(#24,#24,#26,.T.);",
            "#30=IFCEDGECURVE(#25,#25,#27,.T.);",
            "#31=IFCEDGECURVE(#24,#25,#28,.T.);",
            // Side wall (cylindrical)
            "#32=IFCORIENTEDEDGE(*,*,#29,.T.);#33=IFCORIENTEDEDGE(*,*,#31,.T.);#34=IFCORIENTEDEDGE(*,*,#30,.F.);#35=IFCORIENTEDEDGE(*,*,#31,.F.);",
            "#36=IFCEDGELOOP((#32,#33,#34,#35));",
            "#37=IFCFACEOUTERBOUND(#36,.T.);",
            "#38=IFCCYLINDRICALSURFACE(#2,1.);",
            "#39=IFCADVANCEDFACE((#37),#38,.T.);",
            // Bottom cap
            "#40=IFCORIENTEDEDGE(*,*,#29,.F.);",
            "#41=IFCEDGELOOP((#40));",
            "#42=IFCFACEOUTERBOUND(#41,.T.);",
            "#43=IFCPLANE(#2);",
            "#44=IFCADVANCEDFACE((#42),#43,.F.);",
            // Top cap
            "#45=IFCORIENTEDEDGE(*,*,#30,.T.);",
            "#46=IFCEDGELOOP((#45));",
            "#47=IFCFACEOUTERBOUND(#46,.T.);",
            "#48=IFCPLANE(#21);",
            "#49=IFCADVANCEDFACE((#47),#48,.T.);",
            "#50=IFCCLOSEDSHELL((#39,#44,#49));",
            "#51=IFCSHELLBASEDSURFACEMODEL((#50));",
            "#52=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#51));",
            "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));",
            "#54=IFCWALL('0000000000000000002938',$,'cyl-wall',$,$,#4,#53,$,$);",
            // Rectangular opening cutting through the cylinder at z in [1, 3]
            "#60=IFCCARTESIANPOINT((0.,0.,1.));",
            "#61=IFCAXIS2PLACEMENT3D(#60,$,$);",
            "#62=IFCDIRECTION((0.,0.,1.));",
            "#63=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,3.,0.5);",
            "#64=IFCEXTRUDEDAREASOLID(#63,#61,#62,2.);",
            "#65=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#64));",
            "#66=IFCPRODUCTDEFINITIONSHAPE($,$,(#65));",
            "#67=IFCOPENINGELEMENT('0000000000000000002939',$,'slot',$,$,#4,#66,$,$);",
            "#68=IFCRELVOIDSELEMENT('000000000000000000293A',$,$,$,#54,#67);",
        });
        var file = try parser.parseBytes(a, cyl_opening_src, "cyl-opening293.ifc");
        defer file.deinit();
        const void_flags = prep_flags | prepared.prepare_flag_subtract_openings;
        var coarse_report: diag.Report = .{ .mode = .strict };
        var coarse = try native.buildSelectedReportedQuality(a, &file, void_flags, null, null, &coarse_report, cq.Options{ .chord_error_metres = 0.05, .max_angle_radians = 0.35, .max_segments = 4096 });
        defer coarse.render_storage.deinit(a);
        var fine_report: diag.Report = .{ .mode = .strict };
        var fine_res = try native.buildSelectedReportedQuality(a, &file, void_flags, null, null, &fine_report, cq.Options{ .chord_error_metres = 0.00001, .max_angle_radians = 0.35, .max_segments = 4096 });
        defer fine_res.render_storage.deinit(a);
        const coarse_tris = coarse.render_storage.geometry_index_counts[coarse.render_storage.instance_geometry_indices[0]] / 3;
        const fine_tris = fine_res.render_storage.geometry_index_counts[fine_res.render_storage.instance_geometry_indices[0]] / 3;
        try std.testing.expect(coarse_tris < 120);
        try std.testing.expect(fine_tris > 1500);
    }

    // 8) Display-coarsened closed cylindrical surface model with opening must NOT silently
    //    cut coarsened geometry: best_effort reports resource_limit + opening_fallback, strict fails.
    {
        const huge_cyl_opening_src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((0.,0.,4.));",
            "#21=IFCAXIS2PLACEMENT3D(#20,$,$);",
            "#22=IFCCARTESIANPOINT((2000.,0.,0.));",
            "#23=IFCCARTESIANPOINT((2000.,0.,4.));",
            "#24=IFCVERTEXPOINT(#22);",
            "#25=IFCVERTEXPOINT(#23);",
            "#26=IFCCIRCLE(#2,2000.);",
            "#27=IFCCIRCLE(#21,2000.);",
            "#28=IFCPOLYLINE((#22,#23));",
            "#29=IFCEDGECURVE(#24,#24,#26,.T.);",
            "#30=IFCEDGECURVE(#25,#25,#27,.T.);",
            "#31=IFCEDGECURVE(#24,#25,#28,.T.);",
            "#32=IFCORIENTEDEDGE(*,*,#29,.T.);#33=IFCORIENTEDEDGE(*,*,#31,.T.);#34=IFCORIENTEDEDGE(*,*,#30,.F.);#35=IFCORIENTEDEDGE(*,*,#31,.F.);",
            "#36=IFCEDGELOOP((#32,#33,#34,#35));",
            "#37=IFCFACEOUTERBOUND(#36,.T.);",
            "#38=IFCCYLINDRICALSURFACE(#2,2000.);",
            "#39=IFCADVANCEDFACE((#37),#38,.T.);",
            "#40=IFCORIENTEDEDGE(*,*,#29,.F.);",
            "#41=IFCEDGELOOP((#40));",
            "#42=IFCFACEOUTERBOUND(#41,.T.);",
            "#43=IFCPLANE(#2);",
            "#44=IFCADVANCEDFACE((#42),#43,.F.);",
            "#45=IFCORIENTEDEDGE(*,*,#30,.T.);",
            "#46=IFCEDGELOOP((#45));",
            "#47=IFCFACEOUTERBOUND(#46,.T.);",
            "#48=IFCPLANE(#21);",
            "#49=IFCADVANCEDFACE((#47),#48,.T.);",
            "#50=IFCCLOSEDSHELL((#39,#44,#49));",
            "#51=IFCSHELLBASEDSURFACEMODEL((#50));",
            "#52=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#51));",
            "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));",
            "#54=IFCWALL('000000000000000000293B',$,'huge-cyl-wall',$,$,#4,#53,$,$);",
            "#60=IFCCARTESIANPOINT((0.,0.,1.));",
            "#61=IFCAXIS2PLACEMENT3D(#60,$,$);",
            "#62=IFCDIRECTION((0.,0.,1.));",
            "#63=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,5000.,10.);",
            "#64=IFCEXTRUDEDAREASOLID(#63,#61,#62,2.);",
            "#65=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#64));",
            "#66=IFCPRODUCTDEFINITIONSHAPE($,$,(#65));",
            "#67=IFCOPENINGELEMENT('000000000000000000293C',$,'slot',$,$,#4,#66,$,$);",
            "#68=IFCRELVOIDSELEMENT('000000000000000000293D',$,$,$,#54,#67);",
        });
        var file = try parser.parseBytes(a, huge_cyl_opening_src, "huge-cyl-opening293.ifc");
        defer file.deinit();
        const void_flags = prep_flags | prepared.prepare_flag_subtract_openings;
        const q = cq.Options{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35, .max_segments = 4096 };
        var records: [8]diag.Record = undefined;
        var be_report: diag.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        var be = try native.buildSelectedReportedQuality(a, &file, void_flags, null, null, &be_report, q);
        defer be.render_storage.deinit(a);
        var saw_limit = false;
        var saw_opening_fallback = false;
        for (records[0..be_report.stored_count]) |rec| {
            if (rec.reason == .resource_limit) saw_limit = true;
            if (rec.reason == .opening_fallback and rec.detail == .resource_limit) saw_opening_fallback = true;
        }
        try std.testing.expect(saw_limit and saw_opening_fallback);

        var strict_report: diag.Report = .{ .mode = .strict };
        try std.testing.expectError(
            error.IncompleteGeometry,
            native.buildSelectedReportedQuality(a, &file, void_flags, null, null, &strict_report, q),
        );
    }

    // 9) 100x mapped closed 10 mm-rise B-spline dome with off-centre rectangular opening
    //    under omitted (null) CurveQuality must retain ~10 mm peak height (never flatten
    //    to 0 mm during opening subtraction) for both IfcShellBasedSurfaceModel and
    //    IfcFaceBasedSurfaceModel.
    inline for (.{
        "#50=IFCCLOSEDSHELL((#48,#102,#105,#108,#111,#114));\n#51=IFCSHELLBASEDSURFACEMODEL((#50));",
        "#50=IFCCONNECTEDFACESET((#48,#102,#105,#108,#111,#114));\n#51=IFCFACEBASEDSURFACEMODEL((#50));",
    }) |model_decl| {
        const mapped_dome_cut_src = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));",
            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
            "#4=IFCLOCALPLACEMENT($,#2);",
            "#20=IFCCARTESIANPOINT((0.,0.,0.));#21=IFCCARTESIANPOINT((0.,0.05,0.));#22=IFCCARTESIANPOINT((0.,0.1,0.));",
            "#23=IFCCARTESIANPOINT((0.05,0.,0.));#24=IFCCARTESIANPOINT((0.05,0.05,0.0004));#25=IFCCARTESIANPOINT((0.05,0.1,0.));",
            "#26=IFCCARTESIANPOINT((0.1,0.,0.));#27=IFCCARTESIANPOINT((0.1,0.05,0.));#28=IFCCARTESIANPOINT((0.1,0.1,0.));",
            "#30=IFCVERTEXPOINT(#20);#31=IFCVERTEXPOINT(#26);#32=IFCVERTEXPOINT(#28);#33=IFCVERTEXPOINT(#22);",
            "#34=IFCPOLYLINE((#20,#26));#35=IFCPOLYLINE((#26,#28));#36=IFCPOLYLINE((#28,#22));#37=IFCPOLYLINE((#22,#20));",
            "#38=IFCEDGECURVE(#30,#31,#34,.T.);#39=IFCEDGECURVE(#31,#32,#35,.T.);#40=IFCEDGECURVE(#32,#33,#36,.T.);#41=IFCEDGECURVE(#33,#30,#37,.T.);",
            "#42=IFCORIENTEDEDGE(*,*,#38,.T.);#43=IFCORIENTEDEDGE(*,*,#39,.T.);#44=IFCORIENTEDEDGE(*,*,#40,.T.);#45=IFCORIENTEDEDGE(*,*,#41,.T.);",
            "#46=IFCEDGELOOP((#42,#43,#44,#45));",
            "#47=IFCFACEOUTERBOUND(#46,.T.);",
            "#49=IFCBSPLINESURFACEWITHKNOTS(2,2,((#20,#21,#22),(#23,#24,#25),(#26,#27,#28)),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.);",
            "#48=IFCADVANCEDFACE((#47),#49,.T.);",
            "#80=IFCCARTESIANPOINT((0.,0.,-0.01));",
            "#81=IFCCARTESIANPOINT((0.1,0.,-0.01));",
            "#82=IFCCARTESIANPOINT((0.1,0.1,-0.01));",
            "#83=IFCCARTESIANPOINT((0.,0.1,-0.01));",
            "#100=IFCPOLYLOOP((#80,#83,#82,#81));#101=IFCFACEOUTERBOUND(#100,.T.);#102=IFCFACE((#101));",
            "#103=IFCPOLYLOOP((#80,#81,#26,#20));#104=IFCFACEOUTERBOUND(#103,.T.);#105=IFCFACE((#104));",
            "#106=IFCPOLYLOOP((#81,#82,#28,#26));#107=IFCFACEOUTERBOUND(#106,.T.);#108=IFCFACE((#107));",
            "#109=IFCPOLYLOOP((#82,#83,#22,#28));#110=IFCFACEOUTERBOUND(#109,.T.);#111=IFCFACE((#110));",
            "#112=IFCPOLYLOOP((#83,#80,#20,#22));#113=IFCFACEOUTERBOUND(#112,.T.);#114=IFCFACE((#113));",
            "#60=IFCCARTESIANPOINT((2.,2.,-2.));",
            "#61=IFCAXIS2PLACEMENT3D(#60,$,$);",
            "#62=IFCDIRECTION((0.,0.,1.));",
            "#63=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);",
            "#64=IFCEXTRUDEDAREASOLID(#63,#61,#62,3.);",
            "#65=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#64));",
            "#66=IFCPRODUCTDEFINITIONSHAPE($,$,(#65));",
            "#67=IFCOPENINGELEMENT('000000000000000000293E',$,'slot',$,$,#4,#66,$,$);",
            "#68=IFCRELVOIDSELEMENT('000000000000000000293F',$,$,$,#54,#67);",
            model_decl,
            "#52=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#51));",
            "#70=IFCREPRESENTATIONMAP(#2,#52);",
            "#71=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,100.,$);",
            "#72=IFCMAPPEDITEM(#70,#71);",
            "#73=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#72));",
            "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#73));",
            "#54=IFCWALL('0000000000000000002940',$,'mapped-shallow-dome',$,$,#4,#53,$,$);",
        });
        var file = try parser.parseBytes(a, mapped_dome_cut_src, "mapped-dome-cut293.ifc");
        defer file.deinit();
        const void_flags = prep_flags | prepared.prepare_flag_subtract_openings;
        var cut_report: diag.Report = .{ .mode = .strict };
        var cut = try native.buildSelectedReportedQuality(a, &file, void_flags, null, null, &cut_report, null);
        defer cut.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), cut_report.observed_count);
        try std.testing.expectEqual(@as(usize, 1), cut.render.instance_count);
        const g = cut.render_storage.instance_geometry_indices[0];
        const cut_tris = cut.render_storage.geometry_index_counts[g] / 3;
        try std.testing.expect(cut_tris >= 80);
        const cut_bounds = cut.render_storage.geometry_bounds[g * 6 ..][0..6];
        // Box bottom is at Z=-1.0 m and dome crown rises +0.01 m above Z=0.0 m.
        try std.testing.expectApproxEqAbs(@as(f32, 1.01), cut_bounds[5] - cut_bounds[2], 0.002);

        // Compare against explicit 0.5 mm CurveQuality — peak rise must match.
        var explicit_report: diag.Report = .{ .mode = .strict };
        var explicit = try native.buildSelectedReportedQuality(a, &file, void_flags, null, null, &explicit_report, cq.Options{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35, .max_segments = 4096 });
        defer explicit.render_storage.deinit(a);
        const eg = explicit.render_storage.instance_geometry_indices[0];
        const exp_bounds = explicit.render_storage.geometry_bounds[eg * 6 ..][0..6];
        try std.testing.expectApproxEqAbs(exp_bounds[5] - exp_bounds[2], cut_bounds[5] - cut_bounds[2], 1e-4);
    }
}

test "large-coordinate faceted slab with pre-cut hole and 0.01 mm offset opening stays drawn (#235)" {
    const prepared = @import("prepared_geometry.zig");
    const unit_decl = "#900=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#901=IFCUNITASSIGNMENT((#900));#902=IFCPROJECT('P',$,$,$,$,$,$,$,#901);";
    // Slab #457 geometry from the #235 reproducer at distance = 5,000,000 m, plus 100,000 m and 0 m.
    for ([_]f64{ 0.0, 100_000.0, 5_000_000.0 }) |dist| {
        var buf: std.Io.Writer.Allocating = .init(a);
        defer buf.deinit();
        const w = &buf.writer;
        try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n");
        try w.writeAll(unit_decl ++ "\n");
        try w.writeAll("#1=IFCCARTESIANPOINT((0.,0.,0.));\n#2=IFCAXIS2PLACEMENT3D(#1,$,$);\n#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,$,#2,$);\n#4=IFCLOCALPLACEMENT($,#2);\n");
        const dy: f64 = 780.0;
        const slab_pts = [_][3]f64{
            .{ 0.0, 0.0, 0.0 },
            .{ 8.00001, 5.99999, 0.0 },
            .{ 3.20001, 12.4, 0.0 },
            .{ -4.79999, 6.40001, 0.0 },
            .{ -0.68878, 6.10651, 1e-5 },
            .{ -0.39092, 6.37348, 0.0 },
            .{ -0.55777, 6.55966, 0.0 },
            .{ -0.85564, 6.29268, -1e-5 },
            .{ 0.0, 0.0, 0.3 },
            .{ 8.00001, 5.99999, 0.3 },
            .{ 3.20001, 12.4, 0.3 },
            .{ -4.79999, 6.40001, 0.3 },
            .{ -0.68877, 6.10652, 0.29999 },
            .{ -0.39091, 6.37348, 0.30001 },
            .{ -0.55776, 6.55966, 0.3 },
            .{ -0.85564, 6.29267, 0.30001 },
        };
        const op_pts = [_][3]f64{
            .{ -0.68878, 6.10651, -0.1 },
            .{ -0.39091, 6.37348, -0.1 },
            .{ -0.55776, 6.55965, -0.1 },
            .{ -0.85563, 6.29268, -0.1 },
            .{ -0.68878, 6.10651, 0.4 },
            .{ -0.39091, 6.37348, 0.4 },
            .{ -0.55776, 6.55965, 0.4 },
            .{ -0.85563, 6.29268, 0.4 },
        };
        try w.writeAll("#10=IFCCARTESIANPOINTLIST3D((");
        for (slab_pts, 0..) |p, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("({d:.5},{d:.5},{d:.5})", .{ dist + p[0], dist + dy + p[1], p[2] });
        }
        try w.writeAll("));\n");
        try w.writeAll("#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((5,6,2),(5,2,1),(6,7,3),(6,3,2),(7,8,4),(7,4,3),(8,5,1),(8,1,4),(9,10,14),(9,14,13),(10,11,15),(10,15,14),(11,12,16),(11,16,15),(12,9,13),(12,13,16),(1,2,10),(1,10,9),(6,5,13),(6,13,14),(2,3,11),(2,11,10),(7,6,14),(7,14,15),(3,4,12),(3,12,11),(8,7,15),(8,15,16),(4,1,9),(4,9,12),(5,8,16),(5,16,13)),$);\n");
        try w.writeAll("#12=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#11));\n#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));\n");
        try w.writeAll("#14=IFCSLAB('000000000000000000235A',$,'slab',$,$,#4,#13,$,$);\n");
        try w.writeAll("#20=IFCCARTESIANPOINTLIST3D((");
        for (op_pts, 0..) |p, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("({d:.5},{d:.5},{d:.5})", .{ dist + p[0], dist + dy + p[1], p[2] });
        }
        try w.writeAll("));\n");
        try w.writeAll("#21=IFCTRIANGULATEDFACESET(#20,$,.T.,((4,3,2),(4,2,1),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$);\n");
        try w.writeAll("#22=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#21));\n#23=IFCPRODUCTDEFINITIONSHAPE($,$,(#22));\n");
        try w.writeAll("#24=IFCOPENINGELEMENT('000000000000000000235B',$,'op',$,$,#4,#23,$,.OPENING.);\n");
        try w.writeAll("#25=IFCRELVOIDSELEMENT('000000000000000000235C',$,$,$,#14,#24);\n");
        try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");

        // Verify both eager parseBytes and lazy loadFromBytes (used by Python/WASM/.NET).
        for ([_]bool{ false, true }) |lazy| {
            var file = if (lazy) blk: {
                var f = @import("../parser/ifc_file.zig").IfcFile.init(a, "slab235.ifc");
                errdefer f.deinit();
                try f.loadFromBytes(buf.written());
                break :blk f;
            } else try parser.parseBytes(a, buf.written(), "slab235.ifc");
            defer file.deinit();
            const void_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals | prepared.prepare_flag_subtract_openings;
            var records: [16]diag.Record = undefined;
            var report: diag.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
            var res = try native.buildSelectedReported(a, &file, void_flags, null, null, &report);
            defer res.render_storage.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
            for (records[0..report.stored_count]) |rec| {
                try std.testing.expect(rec.detail != .render_precision);
            }
        }
    }
}

test "unused distant point at index 1 in face sets does not break local slab (#235)" {
    const prepared = @import("prepared_geometry.zig");
    const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
    const unit_decl = "#900=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#901=IFCUNITASSIGNMENT((#900));#902=IFCPROJECT('P',$,$,$,$,$,$,$,#901);";
    const Kind = enum { tfs, tfs_pnindex, polygonal };
    for ([_]f64{ 500_000.0, 5_000_000.0 }) |distant| {
        for ([_]Kind{ .tfs, .tfs_pnindex, .polygonal }) |kind| {
            var buf: std.Io.Writer.Allocating = .init(a);
            defer buf.deinit();
            const w = &buf.writer;
            try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n");
            try w.writeAll(unit_decl ++ "\n");
            try w.writeAll("#1=IFCCARTESIANPOINT((0.,0.,0.));\n#2=IFCAXIS2PLACEMENT3D(#1,$,$);\n#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);\n#4=IFCLOCALPLACEMENT($,#2);\n");
            try w.print("#10=IFCCARTESIANPOINTLIST3D((({d:.1},{d:.1},0.),(0.,0.,0.),(4.,0.,0.),(4.,2.,0.),(0.,2.,0.),(0.,0.,0.3),(4.,0.,0.3),(4.,2.,0.3),(0.,2.,0.3)));\n", .{ distant, distant });
            switch (kind) {
                .tfs => try w.writeAll("#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((5,4,3),(5,3,2),(6,7,8),(6,8,9),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,5,9),(4,9,8),(5,2,6),(5,6,9)),$);\n"),
                .tfs_pnindex => try w.writeAll("#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((4,3,2),(4,2,1),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),(2,3,4,5,6,7,8,9));\n"),
                .polygonal => try w.writeAll(
                    "#31=IFCINDEXEDPOLYGONALFACE((5,4,3,2));\n#32=IFCINDEXEDPOLYGONALFACE((6,7,8,9));\n#33=IFCINDEXEDPOLYGONALFACE((2,3,7,6));\n#34=IFCINDEXEDPOLYGONALFACE((3,4,8,7));\n#35=IFCINDEXEDPOLYGONALFACE((4,5,9,8));\n#36=IFCINDEXEDPOLYGONALFACE((5,2,6,9));\n#11=IFCPOLYGONALFACESET(#10,.T.,(#31,#32,#33,#34,#35,#36),$);\n",
                ),
            }
            try w.writeAll("#12=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#11));\n#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));\n");
            try w.writeAll("#14=IFCSLAB('000000000000000000235D',$,'slab',$,$,#4,#13,$,$);\n");
            try w.writeAll("#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.2);\n#21=IFCCARTESIANPOINT((2.,1.,-0.1));\n#22=IFCAXIS2PLACEMENT3D(#21,$,$);\n#23=IFCDIRECTION((0.,0.,1.));\n#24=IFCEXTRUDEDAREASOLID(#20,#22,#23,0.5);\n");
            try w.writeAll("#25=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#24));\n#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));\n");
            try w.writeAll("#27=IFCOPENINGELEMENT('000000000000000000235E',$,'op',$,$,#4,#26,$,.OPENING.);\n");
            try w.writeAll("#28=IFCRELVOIDSELEMENT('000000000000000000235F',$,$,$,#14,#27);\n");
            try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");

            const void_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals | prepared.prepare_flag_subtract_openings;
            for ([_]u8{ 0, 1, 2 }) |loader| {
                var store: ?parser.RecordStore = null;
                defer if (store) |*s| s.deinit();
                var file = switch (loader) {
                    0 => try parser.parseBytes(a, buf.written(), "unused-pt.ifc"),
                    1 => blk: {
                        var f = IfcFile.init(a, "unused-pt-bytes.ifc");
                        errdefer f.deinit();
                        try f.loadFromBytes(buf.written());
                        break :blk f;
                    },
                    else => blk: {
                        store = try parser.RecordStore.initOwned(a, try a.dupe(u8, buf.written()));
                        var f = IfcFile.init(a, "unused-pt-store.ifc");
                        errdefer f.deinit();
                        try f.loadFromRecordStore(&store.?);
                        break :blk f;
                    },
                };
                defer file.deinit();
                var report: diag.Report = .{ .mode = .strict };
                var res = try native.buildSelectedReported(a, &file, void_flags, null, null, &report);
                defer res.render_storage.deinit(a);
                try std.testing.expectEqual(@as(usize, 0), report.observed_count);
                try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
            }
        }
    }
}

test "large-coordinate IfcFacetedBrep wall with opening renders across parseBytes, loadFromBytes, and loadFromRecordStore (#235)" {
    const prepared = @import("prepared_geometry.zig");
    const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
    const unit_decl = "#900=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#901=IFCUNITASSIGNMENT((#900));#902=IFCPROJECT('P',$,$,$,$,$,$,$,#901);";
    for ([_]f64{ 5_000_000.0, 100_000_000.0 }) |dist| {
        var buf: std.Io.Writer.Allocating = .init(a);
        defer buf.deinit();
        const w = &buf.writer;
        try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n");
        try w.writeAll(unit_decl ++ "\n");
        try w.writeAll("#1=IFCCARTESIANPOINT((0.,0.,0.));\n#2=IFCAXIS2PLACEMENT3D(#1,$,$);\n#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);\n#4=IFCLOCALPLACEMENT($,#2);\n");
        // 4 x 0.2 x 3 m IfcFacetedBrep wall at (dist, dist, 0)
        const wall_pts = [_][3]f64{
            .{ dist + 0.0, dist + 0.0, 0.0 },
            .{ dist + 4.0, dist + 0.0, 0.0 },
            .{ dist + 4.0, dist + 0.2, 0.0 },
            .{ dist + 0.0, dist + 0.2, 0.0 },
            .{ dist + 0.0, dist + 0.0, 3.0 },
            .{ dist + 4.0, dist + 0.0, 3.0 },
            .{ dist + 4.0, dist + 0.2, 3.0 },
            .{ dist + 0.0, dist + 0.2, 3.0 },
        };
        for (wall_pts, 0..) |p, i| {
            try w.print("#{d}=IFCCARTESIANPOINT(({d:.3},{d:.3},{d:.3}));\n", .{ 100 + i, p[0], p[1], p[2] });
        }
        const quads = [_][4]u32{
            .{ 103, 102, 101, 100 },
            .{ 104, 105, 106, 107 },
            .{ 100, 101, 105, 104 },
            .{ 101, 102, 106, 105 },
            .{ 102, 103, 107, 106 },
            .{ 103, 100, 104, 107 },
        };
        for (quads, 0..) |q, i| {
            try w.print("#{d}=IFCPOLYLOOP((#{d},#{d},#{d},#{d}));\n", .{ 110 + i, q[0], q[1], q[2], q[3] });
            try w.print("#{d}=IFCFACEOUTERBOUND(#{d},.T.);\n", .{ 120 + i, 110 + i });
            try w.print("#{d}=IFCFACE((#{d}));\n", .{ 130 + i, 120 + i });
        }
        try w.writeAll("#140=IFCCLOSEDSHELL((#130,#131,#132,#133,#134,#135));\n#141=IFCFACETEDBREP(#140);\n");
        try w.writeAll("#142=IFCSHAPEREPRESENTATION(#3,'Body','Brep',(#141));\n#143=IFCPRODUCTDEFINITIONSHAPE($,$,(#142));\n");
        try w.writeAll("#144=IFCWALL('000000000000000000235G',$,'brep-wall',$,$,#4,#143,$,$);\n");
        // Intersecting 1 x 0.4 x 1 m opening at (dist + 2.0, dist + 0.1, 1.0)
        try w.print("#200=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.4);\n#201=IFCCARTESIANPOINT(({d:.3},{d:.3},1.));\n#202=IFCAXIS2PLACEMENT3D(#201,$,$);\n#203=IFCDIRECTION((0.,0.,1.));\n#204=IFCEXTRUDEDAREASOLID(#200,#202,#203,1.);\n", .{ dist + 2.0, dist + 0.1 });
        try w.writeAll("#205=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#204));\n#206=IFCPRODUCTDEFINITIONSHAPE($,$,(#205));\n");
        try w.writeAll("#207=IFCOPENINGELEMENT('000000000000000000235H',$,'op',$,$,#4,#206,$,.OPENING.);\n");
        try w.writeAll("#208=IFCRELVOIDSELEMENT('000000000000000000235I',$,$,$,#144,#207);\n");
        try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");

        const void_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals | prepared.prepare_flag_subtract_openings;
        for ([_]u8{ 0, 1, 2 }) |loader| {
            var store: ?parser.RecordStore = null;
            defer if (store) |*s| s.deinit();
            var file = switch (loader) {
                0 => try parser.parseBytes(a, buf.written(), "brep-far.ifc"),
                1 => blk: {
                    var f = IfcFile.init(a, "brep-far-bytes.ifc");
                    errdefer f.deinit();
                    try f.loadFromBytes(buf.written());
                    break :blk f;
                },
                else => blk: {
                    store = try parser.RecordStore.initOwned(a, try a.dupe(u8, buf.written()));
                    var f = IfcFile.init(a, "brep-far-store.ifc");
                    errdefer f.deinit();
                    try f.loadFromRecordStore(&store.?);
                    break :blk f;
                },
            };
            defer file.deinit();
            var report: diag.Report = .{ .mode = .strict };
            var res = try native.buildSelectedReported(a, &file, void_flags, null, null, &report);
            defer res.render_storage.deinit(a);
            try std.testing.expectEqual(@as(usize, 0), report.observed_count);
            try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
        }
    }
}

test "large-coordinate IfcPolygonalFaceSet wall with opening renders across parseBytes, loadFromBytes, and loadFromRecordStore (#235)" {
    const prepared = @import("prepared_geometry.zig");
    const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
    const unit_decl = "#900=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#901=IFCUNITASSIGNMENT((#900));#902=IFCPROJECT('P',$,$,$,$,$,$,$,#901);";
    const dist: f64 = 5_000_000.0;
    for ([_]bool{ false, true }) |rotated_mapped| {
        var buf: std.Io.Writer.Allocating = .init(a);
        defer buf.deinit();
        const w = &buf.writer;
        try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n");
        try w.writeAll(unit_decl ++ "\n");
        try w.writeAll("#1=IFCCARTESIANPOINT((0.,0.,0.));\n#2=IFCAXIS2PLACEMENT3D(#1,$,$);\n#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);\n");
        if (rotated_mapped) {
            try w.writeAll("#5=IFCDIRECTION((0.,0.,1.));\n#6=IFCDIRECTION((0.6,0.8,0.));\n#7=IFCAXIS2PLACEMENT3D(#1,#5,#6);\n#4=IFCLOCALPLACEMENT($,#7);\n");
        } else {
            try w.writeAll("#4=IFCLOCALPLACEMENT($,#2);\n");
        }
        const scale: f64 = if (rotated_mapped) 0.5 else 1.0;
        try w.print("#10=IFCCARTESIANPOINTLIST3D((({d:.3},{d:.3},0.),({d:.3},{d:.3},0.),({d:.3},{d:.3},0.),({d:.3},{d:.3},0.),({d:.3},{d:.3},{d:.3}),({d:.3},{d:.3},{d:.3}),({d:.3},{d:.3},{d:.3}),({d:.3},{d:.3},{d:.3})));\n", .{
            (dist + 0.0) * scale, (dist + 0.0) * scale,
            (dist + 4.0) * scale, (dist + 0.0) * scale,
            (dist + 4.0) * scale, (dist + 0.2) * scale,
            (dist + 0.0) * scale, (dist + 0.2) * scale,
            (dist + 0.0) * scale, (dist + 0.0) * scale,
            3.0 * scale,          (dist + 4.0) * scale,
            (dist + 0.0) * scale, 3.0 * scale,
            (dist + 4.0) * scale, (dist + 0.2) * scale,
            3.0 * scale,          (dist + 0.0) * scale,
            (dist + 0.2) * scale, 3.0 * scale,
        });
        try w.writeAll(
            "#31=IFCINDEXEDPOLYGONALFACE((4,3,2,1));\n#32=IFCINDEXEDPOLYGONALFACE((5,6,7,8));\n" ++
                "#33=IFCINDEXEDPOLYGONALFACE((1,2,6,5));\n#34=IFCINDEXEDPOLYGONALFACE((2,3,7,6));\n" ++
                "#35=IFCINDEXEDPOLYGONALFACE((3,4,8,7));\n#36=IFCINDEXEDPOLYGONALFACE((4,1,5,8));\n" ++
                "#40=IFCPOLYGONALFACESET(#10,.T.,(#31,#32,#33,#34,#35,#36),$);\n",
        );
        if (rotated_mapped) {
            try w.writeAll("#41=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#40));\n#42=IFCREPRESENTATIONMAP(#2,#41);\n#43=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,2.,$);\n#44=IFCMAPPEDITEM(#42,#43);\n#45=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#44));\n#46=IFCPRODUCTDEFINITIONSHAPE($,$,(#45));\n");
        } else {
            try w.writeAll("#45=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#40));\n#46=IFCPRODUCTDEFINITIONSHAPE($,$,(#45));\n");
        }
        try w.writeAll("#50=IFCWALL('000000000000000000235J',$,'pfs-wall',$,$,#4,#46,$,$);\n");
        try w.print("#60=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.4);\n#61=IFCCARTESIANPOINT(({d:.3},{d:.3},1.));\n#62=IFCAXIS2PLACEMENT3D(#61,$,$);\n#63=IFCDIRECTION((0.,0.,1.));\n#64=IFCEXTRUDEDAREASOLID(#60,#62,#63,1.);\n", .{ dist + 2.0, dist + 0.1 });
        try w.writeAll("#65=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#64));\n#66=IFCPRODUCTDEFINITIONSHAPE($,$,(#65));\n");
        try w.writeAll("#67=IFCOPENINGELEMENT('000000000000000000235K',$,'op',$,$,#4,#66,$,.OPENING.);\n");
        try w.writeAll("#68=IFCRELVOIDSELEMENT('000000000000000000235L',$,$,$,#50,#67);\n");
        try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");

        const void_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals | prepared.prepare_flag_subtract_openings;
        for ([_]u8{ 0, 1, 2 }) |loader| {
            var store: ?parser.RecordStore = null;
            defer if (store) |*s| s.deinit();
            var file = switch (loader) {
                0 => try parser.parseBytes(a, buf.written(), "pfs-far.ifc"),
                1 => blk: {
                    var f = IfcFile.init(a, "pfs-far-bytes.ifc");
                    errdefer f.deinit();
                    try f.loadFromBytes(buf.written());
                    break :blk f;
                },
                else => blk: {
                    store = try parser.RecordStore.initOwned(a, try a.dupe(u8, buf.written()));
                    var f = IfcFile.init(a, "pfs-far-store.ifc");
                    errdefer f.deinit();
                    try f.loadFromRecordStore(&store.?);
                    break :blk f;
                },
            };
            defer file.deinit();
            var report: diag.Report = .{ .mode = .strict };
            var res = try native.buildSelectedReported(a, &file, void_flags, null, null, &report);
            defer res.render_storage.deinit(a);
            try std.testing.expectEqual(@as(usize, 0), report.observed_count);
            try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
        }
    }
}

test "slab #875 with real 2x2 mm through-opening cuts cleanly as second or sole cutter (#235)" {
    const prepared = @import("prepared_geometry.zig");
    const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
    const base_header =
        "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n#5=IFCUNITASSIGNMENT((#1));\n#6=IFCCARTESIANPOINT((0.,0.,0.));\n#7=IFCAXIS2PLACEMENT3D(#6,$,$);\n" ++
        "#8=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#7,$);\n#9=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#8,$,.MODEL_VIEW.,$);\n" ++
        "#11=IFCPROJECT('P',$,'P',$,$,$,$,(#8),#5);\n#23=IFCLOCALPLACEMENT($,#7);\n" ++
        "#871=IFCCARTESIANPOINTLIST3D(((5.E6,5001540.,0.),(5000008.00001,5001545.99999,0.),(5000003.20001,5001552.4,0.),(4999995.20001,5001546.40001,0.),(5000000.70636,5001542.45405,0.),(5000000.88088,5001542.81397,1.E-5),(5000000.65593,5001542.92304,1.E-5),(5000000.48139,5001542.56314,-1.E-5),(5.E6,5001540.,0.3),(5000008.00001,5001545.99999,0.3),(5000003.20001,5001552.4,0.3),(4999995.20001,5001546.40001,0.3),(5000000.70635,5001542.45405,0.30001),(5000000.88088,5001542.81398,0.30001),(5000000.65592,5001542.92304,0.30001),(5000000.48139,5001542.56313,0.3)));\n" ++
        "#872=IFCTRIANGULATEDFACESET(#871,$,.T.,((5,6,2),(5,2,1),(6,7,3),(6,3,2),(7,8,4),(7,4,3),(8,5,1),(8,1,4),(9,10,14),(9,14,13),(10,11,15),(10,15,14),(11,12,16),(11,16,15),(12,9,13),(12,13,16),(1,2,10),(1,10,9),(6,5,13),(6,13,14),(2,3,11),(2,11,10),(7,6,14),(7,14,15),(3,4,12),(3,12,11),(8,7,15),(8,15,16),(4,1,9),(4,9,12),(5,8,16),(5,16,13)),$);\n" ++
        "#873=IFCSHAPEREPRESENTATION(#9,'Body','Tessellation',(#872));\n#874=IFCPRODUCTDEFINITIONSHAPE($,$,(#873));\n#875=IFCSLAB('2fNtea2hWBweBZPSyFUNuX',$,$,$,$,#23,#874,$,$);\n";
    const first_op =
        "#876=IFCCARTESIANPOINTLIST3D(((5000000.70635,5001542.45405,-0.1),(5000000.88088,5001542.81397,-0.1),(5000000.65593,5001542.92305,-0.1),(5000000.4814,5001542.56313,-0.1),(5000000.70635,5001542.45405,0.4),(5000000.88088,5001542.81397,0.4),(5000000.65593,5001542.92305,0.4),(5000000.4814,5001542.56313,0.4)));\n" ++
        "#877=IFCTRIANGULATEDFACESET(#876,$,.T.,((4,3,2),(4,2,1),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$);\n" ++
        "#878=IFCSHAPEREPRESENTATION(#9,'Body','Tessellation',(#877));\n#879=IFCPRODUCTDEFINITIONSHAPE($,$,(#878));\n" ++
        "#880=IFCOPENINGELEMENT('0C2GqTcYt1QYNnDrLJnl4d',$,$,$,$,#23,#879,$,.OPENING.);\n#881=IFCRELVOIDSELEMENT('1NHjVGFm_BJC2dCI0DFd2B',$,$,$,#875,#880);\n";
    const second_op =
        "#3001=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.002,0.002);\n#3002=IFCCARTESIANPOINT((5000001.6,5001546.2,-0.1));\n#3003=IFCAXIS2PLACEMENT3D(#3002,$,$);\n" ++
        "#3004=IFCDIRECTION((0.,0.,1.));\n#3005=IFCEXTRUDEDAREASOLID(#3001,#3003,#3004,0.5);\n" ++
        "#3006=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#3005));\n#3007=IFCPRODUCTDEFINITIONSHAPE($,$,(#3006));\n" ++
        "#3008=IFCOPENINGELEMENT('000000000000000000235E',$,'op',$,$,#23,#3007,$,.OPENING.);\n#3009=IFCRELVOIDSELEMENT('000000000000000000235F',$,$,$,#875,#3008);\n";
    const footer = "ENDSEC;\nEND-ISO-10303-21;\n";

    const void_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals | prepared.prepare_flag_subtract_openings;
    for ([_]bool{ true, false }) |include_recut| {
        const src = if (include_recut) base_header ++ first_op ++ second_op ++ footer else base_header ++ second_op ++ footer;
        var store = try parser.RecordStore.initOwned(a, try a.dupe(u8, src));
        defer store.deinit();
        var file = IfcFile.init(a, "multi875.ifc");
        defer file.deinit();
        try file.loadFromRecordStore(&store);
        var report: diag.Report = .{ .mode = .strict };
        var res = try native.buildSelectedReported(a, &file, void_flags, null, null, &report);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), report.observed_count);
        try std.testing.expectEqual(@as(usize, 1), res.render.instance_count);
        const gi = res.render_storage.instance_geometry_indices[0];
        const tris = res.render_storage.geometry_index_counts[gi] / 3;
        // Must actually carve the 2x2 mm through-opening rather than discarding back to the 32-tri uncut slab.
        try std.testing.expect(tris >= 48);
    }
}

test "omitted IfcProject.UnitsInContext agrees across resolvers with unused or library units (#162)" {
    const prepared = @import("prepared_geometry.zig");
    const units_mm =
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n" ++
        "#2=IFCUNITASSIGNMENT((#1));\n";
    const slab_prefix = "#3=IFCPROJECT('0000000000000000000003',$,'House',$,$,$,$,(#4),";
    const slab_rest =
        ");\n" ++
        "#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);\n" ++
        "#5=IFCAXIS2PLACEMENT3D(#6,$,$);\n" ++
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n" ++
        "#7=IFCDIRECTION((0.,0.,1.));\n" ++
        "#8=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,6000.,4000.);\n" ++
        "#9=IFCEXTRUDEDAREASOLID(#8,#5,#7,200.);\n" ++
        "#10=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#9));\n" ++
        "#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));\n" ++
        "#12=IFCLOCALPLACEMENT($,#5);\n" ++
        "#13=IFCSLAB('0000000000000000000013',$,'Slab',$,$,#12,#11,$,$);\n";
    const library_m =
        "#21=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
        "#22=IFCUNITASSIGNMENT((#21));\n" ++
        "#23=IFCPROJECTLIBRARY('0000000000000000000023',$,'Library',$,$,$,$,$,#22);\n" ++
        "#24=IFCRELDECLARES('0000000000000000000024',$,$,$,#3,(#23));\n";
    const library_mm =
        "#21=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n" ++
        "#22=IFCUNITASSIGNMENT((#21));\n" ++
        "#23=IFCPROJECTLIBRARY('0000000000000000000023',$,'Library',$,$,$,$,$,#22);\n" ++
        "#24=IFCRELDECLARES('0000000000000000000024',$,$,$,#3,(#23));\n";

    const render_flags = flags | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;
    const cases = .{
        .{ units_mm ++ slab_prefix ++ "#2" ++ slab_rest, @as(f64, 6.0) },
        .{ units_mm ++ slab_prefix ++ "#2" ++ slab_rest ++ library_m, @as(f64, 6.0) },
        .{ library_m ++ units_mm ++ slab_prefix ++ "#2" ++ slab_rest, @as(f64, 6.0) },
        .{ units_mm ++ slab_prefix ++ "$" ++ slab_rest, @as(f64, 6000.0) },
        .{ slab_prefix ++ "$" ++ slab_rest, @as(f64, 6000.0) },
        .{ library_mm ++ slab_prefix ++ "$" ++ slab_rest, @as(f64, 6000.0) },
        .{ slab_prefix ++ "$" ++ slab_rest ++ library_mm, @as(f64, 6000.0) },
    };
    inline for (cases) |case| {
        const doc = step.document("IFC4", &.{case[0]});
        inline for (.{ diag.Mode.best_effort, diag.Mode.strict }) |mode| {
            var file = try parser.parseBytes(a, doc, "units162.ifc");
            defer file.deinit();
            var records: [8]diag.Record = undefined;
            var report: diag.Report = .{ .mode = mode, .capture_details = true, .records = &records };
            var res = try native.buildReported(a, &file, render_flags, null, &report);
            defer res.render_storage.deinit(a);
            try std.testing.expectEqual(@as(u32, 1), res.render.instance_count);
            try std.testing.expectEqual(@as(u64, 0), report.observed_count);
            try std.testing.expectEqual(@as(usize, 0), report.details().len);
            const width: f64 = @as(f64, res.render_storage.model_bounds[3]) - @as(f64, res.render_storage.model_bounds[0]);
            try std.testing.expectApproxEqRel(case[1], width, 1e-4);
        }
    }

    // Conflicting length units in the project assignment must still fail cleanly.
    const conflicting = step.document("IFC4", &.{
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n" ++
            "#21=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
            "#2=IFCUNITASSIGNMENT((#1,#21));\n" ++
            slab_prefix ++ "#2" ++ slab_rest,
    });
    var bad_file = try parser.parseBytes(a, conflicting, "conflict162.ifc");
    defer bad_file.deinit();
    var strict: diag.Report = .{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, native.buildReported(a, &bad_file, render_flags, null, &strict));
}
/// Three plates 156 m from the origin of their source: two share a map and the
/// last has a hole. A post nearer to it puts the
/// render origin where placement rounding adds to that of storage.
fn distantPlates(comptime precision: []const u8) []const u8 {
    return step.document("IFC4", &.{
        metres,
        "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3," ++ precision ++ ",#2,$);",
        "#4=IFCDIRECTION((0.,0.,1.));#5=IFCDIRECTION((0.835088045850147,-0.550116311045385,0.));",
        "#6=IFCCARTESIANPOINT((156.287618985928,12.2591534850505,13.4126084908072));",
        "#7=IFCLOCALPLACEMENT($,#2);#8=IFCAXIS2PLACEMENT3D(#6,#4,#5);",
        "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.04,0.44);",
        "#21=IFCEXTRUDEDAREASOLID(#20,#8,#4,1.17);#70=IFCCARTESIANPOINT((38.2,9.5,3.2));#71=IFCAXIS2PLACEMENT3D(#70,$,$);#22=IFCEXTRUDEDAREASOLID(#20,#71,#4,1.17);",
        "#23=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,0.04,0.44,0.01,$,$);#24=IFCEXTRUDEDAREASOLID(#23,#8,#4,1.17);",
        "#30=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#21));#31=IFCREPRESENTATIONMAP(#2,#30);",
        "#32=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,$,$);#33=IFCMAPPEDITEM(#31,#32);",
        "#40=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#33));",
        "#41=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#22));#42=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#24));",
        "#50=IFCPRODUCTDEFINITIONSHAPE($,$,(#40));#51=IFCPRODUCTDEFINITIONSHAPE($,$,(#40));",
        "#52=IFCPRODUCTDEFINITIONSHAPE($,$,(#41));#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));",
        "#60=IFCPLATE('a',$,$,$,$,#7,#50,$,$);#61=IFCPLATE('b',$,$,$,$,#7,#51,$,$);",
        "#62=IFCPLATE('c',$,$,$,$,#7,#52,$,$);#63=IFCPLATE('d',$,$,$,$,#7,#53,$,$);",
    });
}

test "strict keeps an extrusion's distance from its origin out of the declared precision" {
    const prep = @import("prepared_geometry.zig");
    const render_flags = prep.prepare_flag_scope_building | prep.prepare_flag_coordinate_to_origin | prep.prepare_flag_include_bounds;
    var file = try parser.parseBytes(a, distantPlates("1.E-5"), "distant-plates.ifc");
    defer file.deinit();
    for ([_]diag.Mode{ .strict, .best_effort }) |mode| {
        errdefer std.debug.print("{any}\n", .{mode});
        var report: diag.Report = .{ .mode = mode };
        var result = try native.buildReported(a, &file, render_flags, null, &report);
        defer result.render_storage.deinit(a);
        const s = result.render_storage;
        try std.testing.expectEqual(0, report.observed_count);
        try std.testing.expectEqual(4, s.instance_geometry_indices.len);
        var shared: [2]?u32 = @splat(null);
        for (s.instance_geometry_indices, s.instance_entity_indices, 0..) |g, entity, i| {
            const id = s.entity_express_ids[entity];
            if (id == 60 or id == 61) shared[@intCast(id - 60)] = g;
            if (id == 62) continue;
            const m = s.instance_matrices[16 * i ..][0..16];
            const vertices = s.vertex_chunks.chunks[s.geometry_vertex_chunk_indices[g]][3 * s.geometry_vertex_offsets[g] ..][0 .. 3 * s.geometry_vertex_counts[g]];
            var v: usize = 0;
            while (v < vertices.len) : (v += 3) {
                const p = vertices[v..][0..3];
                // Best effort keeps the frame of the source.
                try std.testing.expectEqual(mode == .best_effort, @abs(p[0]) > 2);
                // Evaluated in binary32, as a renderer does.
                var q: [3]f64 = undefined;
                for (0..3) |axis| {
                    const at: f32 = m[axis] * p[0] + m[4 + axis] * p[1] + m[8 + axis] * p[2] + m[12 + axis];
                    q[axis] = @as(f64, at) + s.model_origin[axis];
                }
                if (mode == .best_effort) continue;
                // Every vertex is an authored corner.
                const x = [3]f64{ q[0] - 156.287618985928, q[1] - 12.2591534850505, q[2] - 13.4126084908072 };
                const local = [3]f64{
                    0.835088045850147 * x[0] - 0.550116311045385 * x[1],
                    0.550116311045385 * x[0] + 0.835088045850147 * x[1],
                    x[2],
                };
                const wall: f64 = if (@abs(local[0]) < 0.015) 0.01 else 0;
                try std.testing.expect(wall == 0 or id == 63);
                const error_bound = [3]f64{ @abs(@abs(local[0]) - (0.02 - wall)), @abs(@abs(local[1]) - (0.22 - wall)), @min(@abs(local[2]), @abs(local[2] - 1.17)) };
                try std.testing.expect(@sqrt(error_bound[0] * error_bound[0] + error_bound[1] * error_bound[1] + error_bound[2] * error_bound[2]) < 1e-5);
            }
        }
        // Occurrences of one map still share one upload.
        try std.testing.expect(shared[0] != null and shared[0].? == shared[1].?);
    }
}

test "strict still refuses a declared precision that binary32 cannot store" {
    const prep = @import("prepared_geometry.zig");
    var file = try parser.parseBytes(a, distantPlates("1.E-9"), "distant-plates-fine.ifc");
    defer file.deinit();
    var report: diag.Report = .{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, native.buildReported(a, &file, prep.prepare_flag_scope_building | prep.prepare_flag_coordinate_to_origin, null, &report));
    try std.testing.expectEqual(diag.Reason.invalid_geometry, report.failure.?);
}

test "products of one map keep their own stored frame when their precisions differ" {
    const prep = @import("prepared_geometry.zig");
    // The product read first decides neither frame. Its precision is 1e-5 or 1e-2.
    inline for (.{ .{ "#3", "#9" }, .{ "#9", "#3" } }) |order| {
        const source = comptime step.document("IFC4", &.{
            metres,
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
            "#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);#9=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-2,#2,$);",
            "#4=IFCDIRECTION((0.,0.,1.));#5=IFCDIRECTION((0.835088045850147,-0.550116311045385,0.));",
            "#6=IFCCARTESIANPOINT((156.287618985928,12.2591534850505,13.4126084908072));",
            "#7=IFCLOCALPLACEMENT($,#2);#8=IFCAXIS2PLACEMENT3D(#6,#4,#5);",
            "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.04,0.44);#21=IFCEXTRUDEDAREASOLID(#20,#8,#4,1.17);",
            "#30=IFCSHAPEREPRESENTATION(#9,'Body','SweptSolid',(#21));#31=IFCREPRESENTATIONMAP(#2,#30);",
            "#32=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,$,$);#33=IFCMAPPEDITEM(#31,#32);",
            "#40=IFCSHAPEREPRESENTATION(" ++ order[0] ++ ",'Body','MappedRepresentation',(#33));",
            "#41=IFCSHAPEREPRESENTATION(" ++ order[1] ++ ",'Body','MappedRepresentation',(#33));",
            "#50=IFCPRODUCTDEFINITIONSHAPE($,$,(#40));#51=IFCPRODUCTDEFINITIONSHAPE($,$,(#41));",
            "#60=IFCPLATE('a',$,$,$,$,#7,#50,$,$);#61=IFCPLATE('b',$,$,$,$,#7,#51,$,$);",
        });
        var file = try parser.parseBytes(a, source, "two-precisions.ifc");
        defer file.deinit();
        var report: diag.Report = .{ .mode = .strict };
        var result = try native.buildReported(a, &file, prep.prepare_flag_scope_building | prep.prepare_flag_coordinate_to_origin | prep.prepare_flag_include_bounds, null, &report);
        defer result.render_storage.deinit(a);
        const s = result.render_storage;
        try std.testing.expectEqual(2, s.instance_geometry_indices.len);
        try std.testing.expect(s.instance_geometry_indices[0] != s.instance_geometry_indices[1]);
        // Both are placed where they were authored.
        for (s.instance_geometry_indices, 0..) |g, i| {
            const bounds = s.geometry_bounds[6 * g ..][0..6];
            const centre = [3]f64{ 156.287618985928, 12.2591534850505, 13.4126084908072 + 0.585 };
            for (centre, 0..) |x, axis| {
                const local = (@as(f64, bounds[axis]) + bounds[axis + 3]) / 2;
                try std.testing.expectApproxEqAbs(x, local + s.instance_matrices[16 * i + 12 + axis] + s.model_origin[axis], 2e-5);
            }
        }
    }
}
