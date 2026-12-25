const std = @import("std");
const q = @import("queries.zig");
const parser = @import("../parser/parser.zig");
const test_a = std.testing.allocator;
pub const source = @embedFile("../testing/analytic.ifc.txt");
test "analytic inherited openings mark the uncut prism" {
    const rows = @import("../edit/scoped_geometry_fixture.zig").aggregate_rows;
    var file = try parser.parseBytes(test_a, @import("../testing/step_fixture.zig").document("IFC4", &rows), "aggregate.ifc");
    defer file.deinit();
    var context = try q.Context.initFile(test_a, &file);
    defer context.deinit();
    var batch = try context.query(test_a, &.{301}, .{});
    defer batch.deinit();
    const prism = batch.products[0].records[1];
    try std.testing.expectEqual(q.Kind.prism, prism.kind);
    try std.testing.expect(prism.uncut);
}

test "analytic all kinds, authored and derived candidates, units and lifetime" {
    var file = try parser.parseBytes(test_a, source, "analytic.ifc");
    var context = try q.Context.initFile(test_a, &file);
    var batch = try context.query(test_a, &.{ 102, 104, 105, 106, 107, 108, 109, 110, 103, 101, 4294967396, 18446744073709551615, 999, 1, 111, 112, 102 }, .{});
    defer batch.deinit();
    context.deinit();
    file.deinit();
    try std.testing.expectEqual(@as(usize, 16), batch.products.len);
    const beam = batch.products[0];
    try std.testing.expectEqual(q.Status.complete, beam.status);
    try std.testing.expectEqual(@as(usize, 3), beam.records.len);
    const authored = beam.records[1];
    const derived = beam.records[2];
    try std.testing.expectEqual(.authored, authored.source);
    try std.testing.expectEqual(.derived, derived.source);
    try std.testing.expectApproxEqAbs(@as(f64, 13), authored.curve.?.segments[0].points[0][0], 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 29), authored.curve.?.segments[0].points[1][0], 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 10.0 + 10.0 / @sqrt(2.0)), derived.curve.?.segments[0].b.?[0], 1e-10);
    const space = batch.products[1];
    try std.testing.expectEqual(q.Status.complete, space.status);
    try std.testing.expectEqual(@as(usize, 4), space.records.len);
    const prism = space.records[2];
    try std.testing.expectEqual(q.Kind.prism, prism.kind);
    try std.testing.expectApproxEqAbs(@as(f64, 15), prism.area.?, 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 45), prism.volume.?, 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 30), prism.base_elevation.?, 1e-10);
    try std.testing.expectEqual(@as(usize, 1), prism.outline.?.inner.len);
    try std.testing.expectEqualStrings("profile_midline", batch.products[2].records[1].reference.?);
    try std.testing.expectEqualStrings("profile_midline", batch.products[3].records[1].reference.?);
    try std.testing.expectEqualSlices(f64, &.{ -2, 0, 0 }, &batch.products[2].records[1].curve.?.segments[0].a.?);
    try std.testing.expectEqualSlices(f64, &.{ 2, 0, 0 }, &batch.products[2].records[1].curve.?.segments[0].b.?);
    try std.testing.expectEqualSlices(f64, &.{ 0.5, 1, 0 }, &batch.products[3].records[1].curve.?.segments[0].a.?);
    try std.testing.expectEqualSlices(f64, &.{ 4.5, 1, 0 }, &batch.products[3].records[1].curve.?.segments[0].b.?);
    try std.testing.expectEqual(@as(usize, 3), batch.products[4].records.len);
    const disk = batch.products[4].records[1].curve.?.segments[0].points;
    try std.testing.expectApproxEqAbs(@as(f64, 2), disk[0][0], 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 8), disk[1][0], 1e-10);
    const revolve = batch.products[5].records[1].curve.?.segments[0];
    try std.testing.expectApproxEqAbs(@as(f64, 3), revolve.radius.?, 1e-10);
    try std.testing.expectApproxEqAbs(std.math.pi / 2.0, revolve.sweep, 1e-10);
    try std.testing.expectEqual(q.Kind.box, batch.products[6].records[1].kind);
    try std.testing.expectEqual(@as(?f64, 11), batch.products[6].records[1].frame.?.origin[0]);
    try std.testing.expectEqual(@as(usize, 3), batch.products[7].records.len);
    try std.testing.expectEqualStrings("A", batch.products[7].records[1].tag.?);
    try std.testing.expectEqualSlices(f64, &.{ 10, 20, 30 }, &batch.products[7].records[1].curve.?.segments[0].points[0]);
    try std.testing.expectEqual(false, batch.products[7].records[2].same_sense.?);
    const arcs = batch.products[8].records;
    try std.testing.expectApproxEqAbs(std.math.pi / 2.0, arcs[1].curve.?.segments[0].sweep, 1e-10);
    try std.testing.expectApproxEqAbs(-3 * std.math.pi / 2.0, arcs[2].curve.?.segments[0].sweep, 1e-10);
    try std.testing.expectApproxEqAbs(std.math.pi, arcs[3].curve.?.segments[0].sweep, 1e-10);
    try std.testing.expect(batch.products[9].records[1].uncut);
    try std.testing.expectEqual(q.Status.missing, batch.products[12].status);
    try std.testing.expectEqual(q.Status.wrong_type, batch.products[13].status);
    try std.testing.expectEqual(q.Status.missing, batch.products[14].records[1].status);
    try std.testing.expectEqual(q.Status.malformed, batch.products[15].records[1].status);
    const json = try batch.json(test_a);
    defer test_a.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"18446744073709551615\"") != null);
}

test "analytic polyhedron, arbitrary centroid, mirrored sense, unsupported and cycles" {
    var file = try parser.parseBytes(test_a, source, "analytic.ifc");
    defer file.deinit();
    var context = try q.Context.initFile(test_a, &file);
    defer context.deinit();
    var batch = try context.query(test_a, &.{ 113, 114, 115, 116, 117, 118, 119 }, .{});
    defer batch.deinit();
    const poly = batch.products[0].records[1];
    try std.testing.expectEqualStrings("polyhedron", poly.reference.?);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 / 6.0), poly.volume.?, 1e-12);
    try std.testing.expectApproxEqAbs((3.0 + @sqrt(3.0)) / 2.0, poly.area.?, 1e-12);
    const centroid = batch.products[1].records[1];
    try std.testing.expectEqualStrings("area_centroid", centroid.reference.?);
    try std.testing.expectEqualSlices(f64, &.{ 2, 2, 0 }, &centroid.curve.?.segments[0].a.?);
    try std.testing.expect(centroid.uncut);
    const arc = batch.products[2].records[1].curve.?.segments[0];
    try std.testing.expectEqualSlices(f64, &.{ 0, 0, -1 }, &arc.normal.?);
    const end = @import("curves.zig").at(arc, true);
    try std.testing.expectApproxEqAbs(@as(f64, -2), end[1], 1e-12);
    try std.testing.expectEqual(q.Kind.outline, batch.products[3].records[1].kind);
    try std.testing.expectEqual(q.Status.unsupported, batch.products[4].records[1].status);
    try std.testing.expectEqual(q.Status.cycle, batch.products[5].records[0].status);
    try std.testing.expectEqual(q.Status.cycle, batch.products[6].records[1].status);
}

test "a file projected from the record index gives the records of a parsed one" {
    // Points, faces, loops and 3D point lists stay in the source of the projection.
    const shapes = "#900=IFCWALL('i',$,$,$,$,$,#901,$,$);#901=IFCPRODUCTDEFINITIONSHAPE($,$,(#902));" ++
        "#902=IFCSHAPEREPRESENTATION($,'Axis','Curve3D',(#903,#904,#906));" ++
        "#903=IFCINDEXEDPOLYCURVE(#905,$,.F.);#904=IFCINDEXEDPOLYCURVE(#905,(IFCLINEINDEX((1,2)),IFCARCINDEX((2,3,4))),.F.);" ++
        "#905=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(2.,1.,0.),(3.,0.,0.)));" ++
        "#906=IFCINDEXEDPOLYCURVE(#907,$,.F.);#907=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.)));";
    const end = comptime std.mem.lastIndexOf(u8, source, "ENDSEC;").?;
    const text = source[0..end] ++ shapes ++ source[end..];
    var parsed = try parser.parseBytes(test_a, text, "analytic.ifc");
    defer parsed.deinit();
    const native = try @import("../native_file.zig").NativeFile.openBytes(test_a, text);
    defer native.close();
    var ids: std.ArrayListUnmanaged(u64) = .empty;
    defer ids.deinit(test_a);
    for (0..native.store.count()) |row| try ids.append(test_a, native.store.express_ids.at(row));
    var json: [2][:0]u8 = undefined;
    for ([_]*const parser.IfcFile{ &parsed, try native.geometry() }, &json) |file, *out| {
        var context = try q.Context.initFile(test_a, file);
        defer context.deinit();
        var batch = try context.query(test_a, ids.items, .{});
        defer batch.deinit();
        out.* = try batch.json(test_a);
    }
    defer for (json) |out| test_a.free(out);
    try std.testing.expectEqualStrings(json[0], json[1]);
}

test "sets and curves that share their members stop at a work limit" {
    // Forty levels of two references to the level below: 2^32 paths within the
    // depth limit. The last product starts with a full allowance.
    var text: std.Io.Writer.Allocating = .init(test_a);
    defer text.deinit();
    try text.writer.writeAll("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;" ++
        "#1=IFCPROJECT('p',$,$,$,$,$,$,$,#2);#2=IFCUNITASSIGNMENT((#3));#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);" ++
        "#4=IFCCARTESIANPOINT((0.,0.));#5=IFCCARTESIANPOINT((1.,0.));");
    for ([_]u64{ 100, 200, 140 }, [_]u64{ 1011, 1012, 1013 }) |item, wall| try text.writer.print(
        "#{0d}=IFCWALL('w{0d}',$,$,$,$,$,#{0d}1,$,$);#{0d}1=IFCPRODUCTDEFINITIONSHAPE($,$,(#{0d}2));" ++
            "#{0d}2=IFCSHAPEREPRESENTATION($,'Axis','Curve2D',(#{1d}));",
        .{ wall, item },
    );
    for (100..140) |id| try text.writer.print("#{d}=IFCGEOMETRICCURVESET((#{d},#{d}));", .{ id, id + 1, id + 1 });
    for (200..240) |id| try text.writer.print(
        "#{0d}=IFCCOMPOSITECURVE((#{1d},#{1d}),.F.);#{1d}=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#{2d});",
        .{ id, id + 100, id + 1 },
    );
    try text.writer.writeAll("#140=IFCPOLYLINE((#4,#5));#240=IFCPOLYLINE((#4,#5));ENDSEC;END-ISO-10303-21;");
    var file = try parser.parseBytes(test_a, text.written(), "shared.ifc");
    defer file.deinit();
    var context = try q.Context.initFile(test_a, &file);
    defer context.deinit();
    var batch = try context.query(test_a, &.{ 1011, 1012, 1013 }, .{});
    defer batch.deinit();
    for (batch.products[0..2]) |product| {
        const records = product.records;
        try std.testing.expectEqual(q.Status.partial, product.status);
        try std.testing.expectEqual(q.Status.depth_limit, records[records.len - 1].status);
    }
    try std.testing.expectEqual(q.Status.complete, batch.products[2].status);
}

test "omitted structural activity preserves authored ObjectPlacement in analytic queries (#299)" {
    const text =
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,#2);
        \\#2=IFCUNITASSIGNMENT((#3));
        \\#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#4=IFCCARTESIANPOINT((10.,20.,30.));
        \\#5=IFCAXIS2PLACEMENT3D(#4,$,$);
        \\#6=IFCLOCALPLACEMENT($,#5);
        \\#7=IFCSTRUCTURALLOADSINGLEFORCE('F',0.,0.,-10.,$,$,$);
        \\#8=IFCSTRUCTURALPOINTACTION('0000000000000000000008',$,'Placed',$,$,#6,$,#7,.GLOBAL_COORDS.,.F.);
        \\#9=IFCSTRUCTURALPOINTACTION('0000000000000000000009',$,'Unplaced',$,$,$,$,#7,.GLOBAL_COORDS.,.F.);
        \\#10=IFCSTRUCTURALPOINTACTION('0000000000000000000010',$,'BadPlace',$,$,42,$,#7,.GLOBAL_COORDS.,.F.);
        \\ENDSEC;END-ISO-10303-21;
    ;
    var parsed = try parser.parseBytes(test_a, text, "structural-placement.ifc");
    defer parsed.deinit();
    const native = try @import("../native_file.zig").NativeFile.openBytes(test_a, text);
    defer native.close();

    const compact = try native.geometry();
    // All three activities have Representation = $ and stay omitted from decoded semantic rows.
    try std.testing.expectEqual(@as(?u32, null), compact.rowById(8));
    try std.testing.expectEqual(@as(?u32, null), compact.rowById(9));
    try std.testing.expectEqual(@as(?u32, null), compact.rowById(10));

    const query_ids = [_]u64{ 7, 8, 9, 10 };
    var json: [2][:0]u8 = undefined;
    for ([_]*const parser.IfcFile{ &parsed, compact }, &json) |file, *out| {
        var context = try q.Context.initFile(test_a, file);
        defer context.deinit();
        var batch = try context.query(test_a, &query_ids, .{});
        defer batch.deinit();
        try std.testing.expectEqual(q.Status.wrong_type, batch.products[0].status);
        try std.testing.expectEqual(q.Status.complete, batch.products[1].status);
        try std.testing.expectEqual(@as(usize, 1), batch.products[1].records.len);
        try std.testing.expectEqual(q.Kind.placement, batch.products[1].records[0].kind);
        try std.testing.expectEqualSlices(f64, &.{ 10, 20, 30 }, &batch.products[1].records[0].frame.?.origin);
        try std.testing.expectEqual(q.Status.complete, batch.products[2].status);
        try std.testing.expectEqual(@as(usize, 0), batch.products[2].records.len);
        try std.testing.expectEqual(q.Status.partial, batch.products[3].status);
        out.* = try batch.json(test_a);
    }
    defer for (json) |out| test_a.free(out);
    try std.testing.expectEqualStrings(json[0], json[1]);
}
