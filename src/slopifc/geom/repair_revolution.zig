//! Equivalent bounded curves for circular profiles of revolved faces.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const IfcFile = parser.IfcFile;
const A = std.mem.Allocator;
const vec = @import("vec.zig");
const V = vec.Vec3;
const mapping = @import("mapping.zig");
const nurbs = @import("nurbs.zig");
const attributes = @import("repair_attributes.zig");
const real = attributes.real;

pub fn circleProfile(file: *const IfcFile, face: Entity) ?Entity {
    const surface = file.refAt(face, 1) orelse return null;
    if (!surface.isType("IFCSURFACEOFREVOLUTION")) return null;
    const profile = file.refAt(surface, 0) orelse return null;
    if (!profile.isType("IFCARBITRARYOPENPROFILEDEF")) return null;
    const trim = file.refAt(profile, 2) orelse return null;
    if (!trim.isType("IFCTRIMMEDCURVE")) return null;
    const basis = file.refAt(trim, 0) orelse return null;
    return if (basis.isType("IFCCIRCLE")) trim else null;
}

pub fn hasProfiles(file: *const IfcFile, faces: []const @import("../parser/entity_instance.zig").Argument) bool {
    for (faces) |ref| {
        const face = file.byId(ref.value.asRef() orelse continue) orelse continue;
        if (circleProfile(file, face) != null) return true;
    }
    return false;
}

/// Keep the arc bounded. Readers that recognize a revolved circle as a
/// periodic torus can otherwise reverse both halves of a trimmed bend.
/// A quadratic rational Bezier span has its middle control at the tangent
/// intersection and weight cos(half-angle). No polyline approximation.
pub fn arc(a: A, file: *const IfcFile, trim: Entity, last: *u64, metres: f64, spans_per_half: usize) !?[]const u8 {
    std.debug.assert(spans_per_half == 2 or spans_per_half == 4);
    const basis = file.refAt(trim, 0) orelse return null;
    const placement = file.refAt(basis, 0) orelse return null;
    if (!placement.isType("IFCAXIS2PLACEMENT3D")) return null;
    const frame = mapping.strictAxisPlacementTransform(file, placement.id) orelse return null;
    const centre = frame.transformPoint(@splat(0));
    const axis = frame.transformVec(.{ 0, 0, if (attributes.flag(trim, 3) orelse return null) 1 else -1 });
    const r = (basis.valueAt(1) orelse return null).asReal() orelse return null;
    if (!(r > 0 and std.math.isFinite(r))) return null;
    var ends: [2]V = undefined;
    var ids: [2]u64 = undefined;
    for (&ends, &ids, 1..) |*v, *id, index| {
        const list = trim.listAt(index) orelse return null;
        if (list.len != 1) return null;
        id.* = list[0].value.asRef() orelse return null;
        const pt = mapping.strictCurvePoint(file, list[0].value) catch return null;
        v.* = vec.sub(pt, centre);
        const tolerance = @min(1e-9 / metres, 1e-7 * r);
        if (!(@abs(vec.length(v.*) - r) <= tolerance and @abs(vec.dot(axis, v.*)) <= tolerance)) return null;
    }
    const x = vec.normalize(ends[0]) orelse return null;
    const y = vec.cross(axis, x);
    var sweep = std.math.atan2(vec.dot(ends[1], y), vec.dot(ends[1], x));
    if (sweep < 0) sweep += 2 * std.math.pi;
    if (!(sweep > 1e-9 and sweep < 2 * std.math.pi - 1e-9)) return null;
    const spans: usize = @intFromFloat(@max(1, @ceil(sweep / (std.math.pi / @as(f64, @floatFromInt(spans_per_half))) - 1e-9)));
    const half = sweep / @as(f64, @floatFromInt(2 * spans));
    const weight = @cos(half);
    const end = std.math.add(u64, last.*, 2 * spans - 1) catch return null;
    var buf = std.Io.Writer.Allocating.init(a);
    const w = &buf.writer;
    try w.print("#{d}=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d}", .{ trim.id, ids[0] });
    for (1..2 * spans) |j| try w.print(",#{d}", .{last.* + j});
    try w.print(",#{d}),.CIRCULAR_ARC.,.F.,.F.,(3", .{ids[1]});
    for (1..spans) |_| try w.writeAll(",2");
    try w.writeAll(",3),(0.");
    for (1..spans + 1) |j| {
        try w.writeByte(',');
        try real(w, 2 * half * @as(f64, @floatFromInt(j)));
    }
    try w.writeAll("),.UNSPECIFIED.,(1.");
    for (0..spans) |_| {
        try w.writeByte(',');
        try real(w, weight);
        try w.writeAll(",1.");
    }
    try w.writeAll("));");
    for (1..2 * spans) |j| {
        const t = half * @as(f64, @floatFromInt(j));
        const point = vec.add(centre, vec.scale(vec.add(vec.scale(x, @cos(t)), vec.scale(y, @sin(t))), if (j % 2 == 1) r / weight else r));
        for (point) |v| if (!std.math.isFinite(v)) return null;
        try writePoint(w, last.* + j, point);
    }
    last.* = end;
    return buf.written();
}

/// A transition from a circular section to a spline section. Restrict
/// extra knots to that single spline opposite the circular section.
pub fn seam(file: *const IfcFile, face: Entity) ?Entity {
    const bounds = face.listAt(0) orelse return null;
    if (bounds.len != 1) return null;
    const bound = mapping.faceBoundAt(file, bounds[0].value.asRef() orelse return null) orelse return null;
    const loop = file.byId(bound.loop_id) orelse return null;
    const edges = loop.listAt(0) orelse return null;
    if (edges.len != 4) return null;
    var spline: ?Entity = null;
    for (edges) |arg| {
        const oriented = file.byId(arg.value.asRef() orelse return null) orelse return null;
        const edge = file.refAt(oriented, 2) orelse return null;
        const curve = file.refAt(edge, 2) orelse return null;
        if (curve.isType("IFCBSPLINECURVEWITHKNOTS")) {
            if (spline != null) return null;
            spline = curve;
        } else {
            const basis = if (curve.isType("IFCTRIMMEDCURVE")) file.refAt(curve, 0) orelse return null else curve;
            if (!basis.isType("IFCCIRCLE")) return null;
        }
    }
    return spline;
}

/// Subdivide simple cubic spans at thirds so that a mesher sees interior
/// samples even where the two surfaces almost touch. Boehm knot insertion
/// preserves the full parametric curve, including its endpoints.
pub fn subdivide(a: A, file: *const IfcFile, entity: Entity, last: *u64) !?[]const u8 {
    const refs = entity.listAt(1) orelse return null;
    if (refs.len < 4 or refs.len > 64) return null;
    const curve = nurbs.Curve.read(file, a, entity) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (curve.basis.degree != 3) return null;
    const knots = curve.basis.knots;
    if (knots[0] != knots[3] or knots[refs.len] != knots[knots.len - 1]) return null;
    const count = refs.len + 2 * (refs.len - 3);
    const end = std.math.add(u64, last.*, count - 2) catch return null;
    const ctrl = try a.alloc(V, count);
    const t = try a.alloc(f64, count + 4);
    @memcpy(ctrl[0..refs.len], curve.cartesian.?);
    @memcpy(t[0..knots.len], knots);
    var n = refs.len;
    var k: usize = 3;
    for (knots[3..refs.len], knots[4 .. refs.len + 1]) |lo, hi| {
        for (1..3) |part| {
            const u = lo + (hi - lo) * @as(f64, @floatFromInt(part)) / 3.0;
            if (!(t[k] < u and u < t[k + 1])) return null;
            std.mem.copyBackwards(V, ctrl[k + 1 .. n + 1], ctrl[k..n]);
            var j = k;
            while (j > k - 3) : (j -= 1) {
                const alpha = (u - t[j]) / (t[j + 3] - t[j]);
                ctrl[j] = vec.add(vec.scale(ctrl[j - 1], 1 - alpha), vec.scale(ctrl[j], alpha));
            }
            std.mem.copyBackwards(f64, t[k + 2 .. n + 5], t[k + 1 .. n + 4]);
            t[k + 1] = u;
            k += 1;
            n += 1;
        }
        k += 1;
    }
    var buf = std.Io.Writer.Allocating.init(a);
    const w = &buf.writer;
    try w.print("#{d}=IFCBSPLINECURVEWITHKNOTS(3,(#{d}", .{ entity.id, refs[0].value.asRef() orelse return null });
    for (1..count - 1) |i| try w.print(",#{d}", .{last.* + i});
    try w.print(",#{d}),{s},{s},{s},(4", .{ refs[refs.len - 1].value.asRef() orelse return null, entity.enumAt(2) orelse return null, entity.enumAt(3) orelse return null, entity.enumAt(4) orelse return null });
    for (4..count) |_| try w.writeAll(",1");
    try w.writeAll(",4),(");
    for (t[3 .. count + 1], 0..) |v, i| {
        if (i != 0) try w.writeByte(',');
        try real(w, v);
    }
    try w.writeAll("),.UNSPECIFIED.);");
    for (ctrl[1 .. count - 1], 1..) |point, i| {
        for (point) |v| if (!std.math.isFinite(v)) return null;
        try writePoint(w, last.* + i, point);
    }
    last.* = end;
    return buf.written();
}

fn writePoint(w: *std.Io.Writer, id: u64, point: V) !void {
    try w.print("\n#{d}=IFCCARTESIANPOINT((", .{id});
    for (point, 0..) |v, k| {
        if (k != 0) try w.writeByte(',');
        try real(w, v);
    }
    try w.writeAll("));");
}

test "repair keeps the sense and radius of an open revolution profile" {
    const source = comptime @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((1.,2.,3.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCCIRCLE(#2,2.);",
        "#4=IFCCARTESIANPOINT((3.,2.,3.));",
        "#5=IFCCARTESIANPOINT((1.,4.,3.));",
        "#6=IFCTRIMMEDCURVE(#3,(#4),(#5),.F.,.CARTESIAN.);",
        "#7=IFCTRIMMEDCURVE(#3,(#4),(#5),.T.,.CARTESIAN.);",
        "#8=IFCTRIMMEDCURVE(#3,(#1),(#5),.T.,.CARTESIAN.);",
        "#9=IFCTRIMMEDCURVE(#3,(#4),(#4),.T.,.CARTESIAN.);",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(a, source, "profile.ifc");
    defer file.deinit();
    var last: u64 = 950;
    for ([_]u64{ 6, 7 }) |id| {
        const trim = file.byId(id).?;
        const text = (try arc(a, &file, trim, &last, 1, 4)).?;
        const line = try std.fmt.allocPrint(a, "#{d}=IFCTRIMMEDCURVE{s};", .{ id, file.sources.items[file.rowById(id).?] });
        const result = try std.mem.replaceOwned(u8, a, source, line, text);
        var after = try parser.parseBytes(a, result, "bounded.ifc");
        defer after.deinit();
        const curve = try nurbs.Curve.read(&after, a, after.byId(id).?);
        const end = curve.basis.domain()[1];
        try std.testing.expectApproxEqAbs(@as(f64, if (id == 6) 1.5 else 0.5) * std.math.pi, end, 1e-12);
        try std.testing.expect(vec.distance(curve.at(0).point, .{ 3, 2, 3 }) < 1e-12);
        try std.testing.expect(vec.distance(curve.at(end).point, .{ 1, 4, 3 }) < 1e-12);
        try std.testing.expect((curve.at(end / 2).point[1] < 2) == (id == 6));
        for (0..101) |i| {
            const point = curve.at(end * @as(f64, @floatFromInt(i)) / 100).point;
            try std.testing.expectApproxEqAbs(2.0, vec.distance(.{ 1, 2, 3 }, point), 1e-12);
        }
    }
    try std.testing.expectEqual(964, last);
    for ([_]u64{ 8, 9 }) |id| try std.testing.expect(try arc(a, &file, file.byId(id).?, &last, 1, 4) == null);
    try std.testing.expectEqual(964, last);
    last = std.math.maxInt(u64);
    try std.testing.expect(try arc(a, &file, file.byId(6).?, &last, 1, 4) == null);
}

test "repair inserts knots without moving an asymmetric nonuniform seam" {
    const line = "#9=IFCBSPLINECURVEWITHKNOTS(3,(#1,#2,#3,#4,#5,#6),.UNSPECIFIED.,.F.,.U.,(4,1,1,4),(-1.,-0.7,-0.2,0.),.UNSPECIFIED.);";
    const source = comptime @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((1.,2.,3.));",
        "#2=IFCCARTESIANPOINT((1.5,2.,3.1));",
        "#3=IFCCARTESIANPOINT((1.,2.1,4.));",
        "#4=IFCCARTESIANPOINT((0.5,2.1,4.));",
        "#5=IFCCARTESIANPOINT((0.5,2.,3.1));",
        "#6=IFCCARTESIANPOINT((0.5,2.,3.));",
        line,
        "#10=IFCBSPLINECURVEWITHKNOTS(3,(#1,#2,#3,#4,#5,#6),.UNSPECIFIED.,.F.,.U.,(4,2,4),(-1.,-0.5,0.),.UNSPECIFIED.);",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(a, source, "seam.ifc");
    defer file.deinit();
    var last: u64 = 10;
    try std.testing.expect(try subdivide(a, &file, file.byId(10).?, &last) == null);
    try std.testing.expectEqual(10, last);
    const text = (try subdivide(a, &file, file.byId(9).?, &last)).?;
    try std.testing.expectEqual(20, last);
    const result = try std.mem.replaceOwned(u8, a, source, line, text);
    var after = try parser.parseBytes(a, result, "subdivided.ifc");
    defer after.deinit();
    const before = try nurbs.Curve.read(&file, a, file.byId(9).?);
    const revised = try nurbs.Curve.read(&after, a, after.byId(9).?);
    try std.testing.expectEqual(12, revised.cartesian.?.len);
    for (0..1001) |i| {
        const t = @as(f64, @floatFromInt(i)) / 1000 - 1;
        try std.testing.expect(vec.distance(before.at(t).point, revised.at(t).point) < 1e-12);
    }
}

test "repair subdivides only the lone spline on a circular transition" {
    const source = comptime @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCBSPLINECURVEWITHKNOTS();",
        "#2=IFCBSPLINECURVEWITHKNOTS();",
        "#3=IFCCIRCLE();",
        "#4=IFCTRIMMEDCURVE(#3,$,$,.T.,.CARTESIAN.);",
        "#5=IFCEDGECURVE($,$,#1,.T.);",
        "#6=IFCEDGECURVE($,$,#2,.T.);",
        "#7=IFCEDGECURVE($,$,#3,.T.);",
        "#8=IFCEDGECURVE($,$,#4,.T.);",
        "#9=IFCORIENTEDEDGE(*,*,#5,.T.);",
        "#10=IFCORIENTEDEDGE(*,*,#6,.T.);",
        "#11=IFCORIENTEDEDGE(*,*,#7,.T.);",
        "#12=IFCORIENTEDEDGE(*,*,#8,.T.);",
        "#13=IFCEDGELOOP((#9,#11,#10,#12));",
        "#14=IFCFACEOUTERBOUND(#13,.T.);",
        "#15=IFCADVANCEDFACE((#14),$,.F.);",
        "#16=IFCEDGELOOP((#9,#11,#12,#11));",
        "#17=IFCFACEOUTERBOUND(#16,.T.);",
        "#18=IFCADVANCEDFACE((#17),$,.T.);",
    });
    var file = try parser.parseBytes(std.testing.allocator, source, "transition.ifc");
    defer file.deinit();
    try std.testing.expect(seam(&file, file.byId(15).?) == null);
    try std.testing.expectEqual(1, seam(&file, file.byId(18).?).?.id);
}
