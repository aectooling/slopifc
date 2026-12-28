//! IFC4.3 linear placements over the effective records of a single pin.
//! No projection, per-curve allocation or access to the mutable owner.
const std = @import("std");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const polyline = @import("../../geom/polyline_station.zig");
const placement = @import("placement.zig");
const Placements = placement.Placements;
const Frame = polyline.Frame;

fn checkRow(p: *Placements, row: pin.Row, arity: u32) !void {
    // Bound a single non-interruptible attribute scan, including trivia.
    if (p.borrow.record(row).len > @import("control.zig").bytes_per_check or
        p.borrow.attributeCount(row) != arity) return error.Unsupported;
}

fn resolve(p: *Placements, id: u64, name: []const u8, arity: u32) !pin.Row {
    try p.work.charge(1, p.borrow);
    const row = p.resolver.row(p.borrow, id) orelse return error.Unsupported;
    if (!std.mem.eql(u8, p.table.typeName(row.type_id), name)) return error.Unsupported;
    try checkRow(p, row, arity);
    return row;
}

fn attribute(p: *Placements, row: pin.Row, index: u32) !lazy.Value {
    return lazy.scan(p.borrow.attribute(row, index) orelse return error.Unsupported) orelse error.Unsupported;
}

fn reference(p: *Placements, row: pin.Row, index: u32) !u64 {
    const value = try attribute(p, row, index);
    if (value.kind != .ref) return error.Unsupported;
    return value.ref;
}

fn offset(p: *Placements, row: pin.Row, index: u32) !polyline.Coordinate {
    const value = try attribute(p, row, index);
    if (value.kind == .omitted) return .{};
    return polyline.Coordinate.fromStep(polyline.number(value) orelse return error.Unsupported, value.text);
}

fn coordinates(p: *Placements, id: u64, name: []const u8) !placement.Coordinates {
    const row = try resolve(p, id, name, 1);
    return placement.coordinateList(p.borrow.attribute(row, 0) orelse return error.Unsupported, row.slot) orelse error.Unsupported;
}

fn vertex(p: *Placements, id: u64) !polyline.Point {
    const row = try resolve(p, id, "IFCCARTESIANPOINT", 1);
    return polyline.Point.read(try attribute(p, row, 0)) orelse error.Unsupported;
}

fn stationFrame(p: *Placements, expr: pin.Row, large: *bool) !Frame {
    const distance = polyline.distanceMeasure(try attribute(p, expr, 0)) orelse return error.Unsupported;
    var lookup = polyline.Station.init(distance) orelse return error.Unsupported;
    const line = try resolve(p, try reference(p, expr, 4), "IFCPOLYLINE", 1);
    var refs = (try attribute(p, line, 0)).refs() catch return error.Unsupported;
    const first = (refs.next() catch return error.Unsupported) orelse return error.Unsupported;
    const start = try vertex(p, first);
    const rest = refs;
    var a = start;
    var count: usize = 0;
    // Even a bad reference or collapsed segment beyond the station prevents
    // certifying two placements as equal.
    while (refs.next() catch return error.Unsupported) |id| {
        if (count == polyline.max_segments) return error.Unsupported;
        count += 1;
        const b = try vertex(p, id);
        if (a.dimension != b.dimension) return error.Unsupported;
        lookup.advance(a, b, count == 1 and refs.elements.done) catch |err| switch (err) {
            error.Unsupported => return error.Unsupported,
            error.Refine => {
                refs = rest;
                a = start;
                count = 0;
                continue;
            },
        };
        a = b;
    }
    const f = lookup.frame orelse return error.Unsupported;
    // Offsets are in the station frame, before the optional axes.
    const offsets = polyline.Position{ try offset(p, expr, 3), try offset(p, expr, 1), try offset(p, expr, 2) };
    // A distant endpoint may only supply a direction. Bound the travel
    // and its starting point, then both operands of the offset translation.
    large.* = p.largeLength(distance.value);
    for (start.coords) |v| large.* = large.* or p.largeLength(v);
    for (f.origin) |v| large.* = large.* or p.largeLength(v.hi);
    for (offsets) |v| large.* = large.* or p.largeLength(v.hi);
    const origin = polyline.translate(f.origin, f.axes, offsets);
    for (origin) |v| if (!std.math.isFinite(@as(f64, @floatCast(v.hi)))) return error.Unsupported;
    return .{ .origin = origin, .axes = f.axes };
}

fn direction(p: *Placements, row: pin.Row, index: u32) !?placement.Coordinates {
    const value = try attribute(p, row, index);
    if (value.kind == .omitted) return null;
    if (value.kind != .ref) return error.Unsupported;
    const ratios = try coordinates(p, value.ref, "IFCDIRECTION");
    if (ratios.dimension != 3) return error.Unsupported;
    return ratios;
}

fn orientation(p: *Placements, row: pin.Row, linear: bool) !Frame {
    const axis = try direction(p, row, 1);
    const ref = try direction(p, row, 2);
    if (axis == null and ref == null) return .{};
    if (!linear and (axis == null or ref == null)) return error.Unsupported;
    return p.oriented(@splat(.{}), axis, ref) orelse error.Unsupported;
}

pub fn evaluate(p: *Placements, row: pin.Row, large: *bool) !Frame {
    try checkRow(p, row, 3);
    const position = try resolve(p, try reference(p, row, 1), "IFCAXIS2PLACEMENTLINEAR", 3);
    const expr = try resolve(p, try reference(p, position, 0), "IFCPOINTBYDISTANCEEXPRESSION", 5);
    const station = try stationFrame(p, expr, large);
    // An optional CartesianPosition is redundant when the station is
    // evaluable. Never use it to conceal an unsupported or broken curve.
    const cartesian = try attribute(p, row, 2);
    if (cartesian.kind != .omitted) {
        if (cartesian.kind != .ref) return error.Unsupported;
        const axis = try resolve(p, cartesian.ref, "IFCAXIS2PLACEMENT3D", 3);
        const point = try coordinates(p, try reference(p, axis, 0), "IFCCARTESIANPOINT");
        if (point.dimension != 3) return error.Unsupported;
        _ = try orientation(p, axis, false);
    }
    return placement.checkedCompose(station, try orientation(p, position, true)) orelse error.Unsupported;
}

test "linear placement on a pin agrees with the geometry reader (#158)" {
    const t = std.testing;
    const parser = @import("../../parser/parser.zig");
    const mapping = @import("../../geom/mapping.zig");
    const ev = @import("evidence.zig");
    const src = @import("../../testing/step_fixture.zig").document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((3.,0.,4.));",
        "#3=IFCCARTESIANPOINT((3.,10.,4.));",
        "#4=IFCPOLYLINE((#1,#2,#3));",
        "#5=IFCPOLYLINE((#1,#2));",
        "#6=IFCDIRECTION((0.,1.,0.));",
        "#7=IFCDIRECTION((0.,0.,1.));",
        "#8=IFCAXIS2PLACEMENT3D(#3,#7,#6);",
        "#9=IFCLOCALPLACEMENT($,#8);",
        // 3D length, offsets, relative axes and parent/child composition.
        "#10=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(4.),2.,3.,1.,#4);",
        "#11=IFCAXIS2PLACEMENTLINEAR(#10,#6,#7);",
        "#12=IFCLINEARPLACEMENT(#9,#11,$);",
        "#13=IFCLOCALPLACEMENT(#12,#8);",
        "#14=IFCLIGHTFIXTURE('0000000000000000000001',$,$,$,$,#13,$,$,$);",
        // Just beyond the bend within STEP slack, keep the incoming tangent.
        "#20=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.00000000001),1.,$,2.,#4);",
        "#21=IFCAXIS2PLACEMENTLINEAR(#20,$,$);",
        "#22=IFCLINEARPLACEMENT($,#21,$);",
        "#24=IFCLIGHTFIXTURE('0000000000000000000002',$,$,$,$,#22,$,$,$);",
        // Two points define an extendible line.
        "#30=IFCPOINTBYDISTANCEEXPRESSION(IFCNONNEGATIVELENGTHMEASURE(9.),$,$,$,#5);",
        "#31=IFCAXIS2PLACEMENTLINEAR(#30,$,#6);",
        "#32=IFCLINEARPLACEMENT($,#31,$);",
        "#34=IFCLIGHTFIXTURE('0000000000000000000003',$,$,$,$,#32,$,$,$);",
        // Last station at the end of the second segment, with a linear parent.
        "#40=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(15.0000000001),$,$,$,#4);",
        "#41=IFCAXIS2PLACEMENTLINEAR(#40,$,$);",
        "#42=IFCLINEARPLACEMENT(#22,#41,$);",
        "#44=IFCLIGHTFIXTURE('0000000000000000000004',$,$,$,$,#42,$,$,$);",
        // Rounding the station before adding the offset changes its northing.
        "#50=IFCCARTESIANPOINT((500000.,9000000.2));",
        "#51=IFCCARTESIANPOINT((500100.,9000000.2));",
        "#52=IFCPOLYLINE((#50,#51));",
        "#53=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),0.1,$,$,#52);",
        "#54=IFCAXIS2PLACEMENTLINEAR(#53,$,$);",
        "#55=IFCLINEARPLACEMENT($,#54,$);",
        "#56=IFCLIGHTFIXTURE('0000000000000000000005',$,$,$,$,#55,$,$,$);",
        // The two northings round to the same binary128 value.
        "#57=IFCCARTESIANPOINT((500001.,9000000.2000000000000000000000000001));",
        "#58=IFCPOLYLINE((#50,#57));",
    });
    var file = try parser.parseBytes(t.allocator, src, "linear.ifc");
    defer file.deinit();
    const survey = @import("../../geom/linear_axis.zig").pointFrame(&file, file.byId(53).?).?;
    try t.expectEqual(@as(f64, 9000000.3), survey.m[7]);
    const extended = @import("../../geom/linear_axis.zig").curveFrame(&file, file.byId(58).?, 100000).?;
    try t.expectEqual(@as(f64, 1e-28), extended.m[4]);
    const model = try @import("../pin_test.zig").Model.open(t.allocator, src, 1);
    defer model.deinit();
    const snapshot = try model.acquire();
    defer snapshot.releaseLocked();
    var borrow = try pin.Borrow.begin(snapshot);
    defer borrow.end();
    var table = try ev.TypeTable.init(t.allocator, borrow.schema());
    defer table.deinit(t.allocator);
    var work: ev.Work = .{};
    var placements: Placements = .{ .allocator = t.allocator, .borrow = &borrow, .table = &table, .work = &work, .length_scale = 1 };
    defer placements.deinit();
    for ([_]u64{ 14, 24, 34, 44, 56 }) |id| {
        var issues: @import("../../geom/diagnostics.zig").Issues = .{};
        const expected = mapping.productPlacementCached(&file, file.byId(id).?, &issues, null).?;
        try t.expect(!issues.incomplete());
        const actual = try placements.ofProduct(borrow.byId(id).?);
        try t.expectEqual(.ok, actual.status);
        const reported = actual.reported();
        if (id == 56) try t.expectEqual(survey.m[7], reported.origin[1]);
        for (0..3) |i| {
            try t.expectApproxEqAbs(expected.m[4 * i + 3], reported.origin[i], 1e-12);
            for (0..3) |j| try t.expectApproxEqAbs(expected.m[4 * i + j], reported.axes[j][i], 1e-12);
        }
    }
}
