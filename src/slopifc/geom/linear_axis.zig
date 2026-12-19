//! Station frames for IFC4x3 linear placements and sectioned solids.
//! All lengths are in model units. An alignment's station is measured in plan,
//! whereas an ordinary polyline uses distance along its 3D segments.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const curves = @import("../analytic/curves.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const Mat4 = mapping.Mat4;
const V2 = vec.Vec2;
const V3 = vec.Vec3;

// Bounds the work of a single station lookup even on pathological inputs.
const max_segments = 4096;

pub fn length(e: Entity, index: usize) ?f64 {
    const value = e.valueAt(index) orelse return null;
    if (value != .typed_wrapper) return null;
    const wrapper = value.typed_wrapper;
    if (!std.ascii.eqlIgnoreCase(wrapper.name, "IFCLENGTHMEASURE") or wrapper.inner.len != 1) return null;
    const x = wrapper.inner[0].value.asReal() orelse return null;
    return if (std.math.isFinite(x)) x else null;
}

fn offset(e: Entity, index: usize) ?f64 {
    if ((e.valueAt(index) orelse return null) == .omitted) return 0;
    return curves.number(e, index) catch null;
}

pub fn pointFrame(file: *const IfcFile, expr: Entity) ?Mat4 {
    if (!expr.isType("IFCPOINTBYDISTANCEEXPRESSION")) return null;
    const curve = file.refAt(expr, 4) orelse return null;
    var frame = curveFrame(file, curve, length(expr, 0) orelse return null) orelse return null;
    // The longitudinal offset is a translation in the evaluated tangent
    // frame, not another distance to follow around the bend.
    const p = frame.transformPoint(.{
        offset(expr, 3) orelse return null,
        offset(expr, 1) orelse return null,
        offset(expr, 2) orelse return null,
    });
    for (p, 0..) |x, i| {
        if (!std.math.isFinite(x)) return null;
        frame.m[4 * i + 3] = x;
    }
    return frame;
}

pub fn curveFrame(file: *const IfcFile, curve: Entity, station: f64) ?Mat4 {
    if (!std.math.isFinite(station) or station < 0) return null;
    if (curve.isType("IFCPOLYLINE")) return polyline(file, curve, station);
    const gradient = curve.isType("IFCGRADIENTCURVE");
    const base = if (gradient) file.refAt(curve, 2) orelse return null else curve;
    if (!base.isType("IFCCOMPOSITECURVE")) return null;
    const h = horizontal(file, base, station) orelse return null;
    const v = if (gradient) vertical(file, curve, station) orelse return null else Grade{};
    const x: V3 = .{ h.dir[0] * v.dir[0], h.dir[1] * v.dir[0], v.dir[1] };
    const y: V3 = .{ -h.dir[1], h.dir[0], 0 };
    const p: V3 = .{ h.xy[0], h.xy[1], v.height };
    for (p ++ x) |c| if (!std.math.isFinite(c)) return null;
    return Mat4.fromBasis(.{ .origin = p, .x = x, .y = y, .z = vec.cross(x, y) });
}

fn endSlack(station: f64) f64 {
    // Allow roundoff in the STEP decimal representation of the last station.
    return 1e-11 * @max(1, station);
}

fn polyline(file: *const IfcFile, line: Entity, station: f64) ?Mat4 {
    const refs = line.listAt(0) orelse return null;
    if (refs.len < 2 or refs.len > max_segments + 1) return null;
    var a = curves.point(file, refs[0].value.asRef() orelse return null) catch return null;
    var d = station;
    for (refs[1..]) |ref| {
        const b = curves.point(file, ref.value.asRef() orelse return null) catch return null;
        const delta = vec.sub(b, a);
        const span = vec.length(delta);
        if (!(span > 0) or !std.math.isFinite(span)) return null;
        // A two-point directrix defines a single line. Explicit cross-section
        // stations can extend along that line past its second control point.
        if (refs.len == 2 or d <= span + endSlack(station)) {
            const x = vec.normalize(delta) orelse return null;
            const y = vec.normalize(.{ -x[1], x[0], 0 }) orelse return null;
            const p = if (@abs(d - span) <= endSlack(station)) b else vec.add(a, vec.scale(x, d));
            for (p) |v| if (!std.math.isFinite(v)) return null;
            return Mat4.fromBasis(.{ .origin = p, .x = x, .y = y, .z = vec.cross(x, y) });
        }
        d -= span;
        a = b;
    }
    return null;
}

fn placement(file: *const IfcFile, segment: Entity) ?Mat4 {
    const axis = file.refAt(segment, 1) orelse return null;
    if (!axis.isType("IFCAXIS2PLACEMENT2D")) return null;
    return mapping.strictAxisPlacementTransform(file, axis.id);
}

// Validate the source geometry even though the segment's own placement
// overrides its parent curve's translation and initial direction.
fn parentCurve(file: *const IfcFile, segment: Entity) ?Entity {
    const parent = file.refAt(segment, 4) orelse return null;
    if (parent.isType("IFCLINE")) {
        const point = parent.refIdAt(0) orelse return null;
        _ = curves.point(file, point) catch return null;
        const vector = file.refAt(parent, 1) orelse return null;
        if (!vector.isType("IFCVECTOR") or (curves.number(vector, 1) catch return null) <= 0) return null;
        _ = curves.direction(file, file.refAt(vector, 0) orelse return null) catch return null;
    } else {
        if (!parent.isType("IFCCIRCLE") and !parent.isType("IFCCLOTHOID")) return null;
        if (parent.isType("IFCCLOTHOID") and (parent.valueAt(0) orelse return null) == .omitted) return parent;
        const axis = file.refAt(parent, 0) orelse return null;
        if (!axis.isType("IFCAXIS2PLACEMENT2D")) return null;
        _ = mapping.strictAxisPlacementTransform(file, axis.id) orelse return null;
    }
    return parent;
}

const Plan = struct { xy: V2, dir: V2 };

fn horizontal(file: *const IfcFile, base: Entity, station: f64) ?Plan {
    const refs = base.listAt(0) orelse return null;
    if (refs.len > max_segments) return null;
    var d = station;
    for (refs) |ref| {
        const s = file.byId(ref.value.asRef() orelse return null) orelse return null;
        if (!s.isType("IFCCURVESEGMENT")) return null;
        const span = length(s, 3) orelse return null;
        if (d > @abs(span) + endSlack(station)) {
            d -= @abs(span);
            continue;
        }
        const start = length(s, 2) orelse return null;
        const parent = parentCurve(file, s) orelse return null;
        const m = placement(file, s) orelse return null;
        const local = planSegment(parent, start, @min(d, @abs(span)), if (span < 0) -1 else 1) orelse return null;
        const p = m.transformPoint(.{ local.xy[0], local.xy[1], 0 });
        const t = m.transformVec(.{ local.dir[0], local.dir[1], 0 });
        return .{ .xy = .{ p[0], p[1] }, .dir = .{ t[0], t[1] } };
    }
    return null;
}

// Segment placement already specifies the position and heading at SegmentStart.
// Compute displacement and change of heading relative to that frame.
fn planSegment(parent: Entity, start: f64, d: f64, sense: f64) ?Plan {
    if (parent.isType("IFCLINE")) return .{ .xy = .{ d, 0 }, .dir = .{ 1, 0 } };
    if (parent.isType("IFCCIRCLE")) {
        const r = curves.number(parent, 1) catch return null;
        if (!(r > 0)) return null;
        const turn = sense * d / r;
        if (!std.math.isFinite(turn)) return null;
        const half_sine = @sin(turn * 0.5);
        const tangent: V2 = .{ @cos(turn), @sin(turn) };
        return .{ .xy = .{ sense * r * tangent[1], sense * r * (2 * half_sine * half_sine) }, .dir = tangent };
    }
    if (!parent.isType("IFCCLOTHOID")) return null;
    const a = curves.number(parent, 1) catch return null;
    if (a == 0) return null;
    // Eight-point Gauss-Legendre integration for short transition spirals.
    // Bound total turn using the maximum endpoint curvature.
    const bound = (d / @abs(a)) * (@max(@abs(start), @abs(start + sense * d)) / @abs(a));
    if (!(bound <= 1)) return null;
    const nodes = [_]f64{ 0.1834346424956498, 0.525532409916329, 0.7966664774136267, 0.9602898564975363 };
    const weights = [_]f64{ 0.362683783378362, 0.3137066458778873, 0.2223810344533745, 0.1012285362903763 };
    var xy: V2 = .{ 0, 0 };
    for (nodes, weights) |x, w| {
        const p = spiralTurn(0.5 * d * (1 - x), start, a, sense);
        const q = spiralTurn(0.5 * d * (1 + x), start, a, sense);
        xy[0] += w * (@cos(p) + @cos(q));
        xy[1] += w * (@sin(p) + @sin(q));
    }
    const turn = spiralTurn(d, start, a, sense);
    return .{ .xy = .{ 0.5 * d * xy[0], 0.5 * d * xy[1] }, .dir = .{ @cos(turn), @sin(turn) } };
}

// Curvature at signed arc length s is s / (A * abs(A)).
fn spiralTurn(u: f64, start: f64, a: f64, sense: f64) f64 {
    return (sense * u / a) * ((start + sense * 0.5 * u) / @abs(a));
}

const Grade = struct { height: f64 = 0, dir: V2 = .{ 1, 0 } };

fn vertical(file: *const IfcFile, curve: Entity, station: f64) ?Grade {
    const refs = curve.listAt(0) orelse return null;
    if (refs.len > max_segments) return null;
    // Vertical placements use absolute horizontal distance and elevation.
    // Select in station space, not by summing sloped segment lengths.
    var active: ?Entity = null;
    var frame: Mat4 = undefined;
    for (refs) |ref| {
        const s = file.byId(ref.value.asRef() orelse return null) orelse return null;
        if (!s.isType("IFCCURVESEGMENT")) return null;
        const m = placement(file, s) orelse return null;
        if (m.m[3] > station) break;
        if (active != null and m.m[3] < frame.m[3]) return null;
        active = s;
        frame = m;
    }
    const s = active orelse return null;
    _ = length(s, 2) orelse return null;
    const span = length(s, 3) orelse return null;
    const parent = parentCurve(file, s) orelse return null;
    const dx = station - frame.m[3];
    const c = frame.m[0];
    const t = frame.m[4];
    if (!(c > 0)) return null;
    if (parent.isType("IFCLINE")) {
        if (dx > @abs(span) * c + endSlack(station)) return null;
        return .{ .height = frame.m[7] + dx * t / c, .dir = .{ c, t } };
    }
    if (!parent.isType("IFCCIRCLE")) return null;
    const r = curves.number(parent, 1) catch return null;
    if (!(r > 0)) return null;
    const turn = span / r;
    if (!(@abs(turn) < std.math.pi)) return null;
    // For a monotone circular grade, sin(pitch) changes by dx / signed radius.
    // The half-angle chord slope avoids subtracting two nearly equal heights.
    if (c * @cos(turn) - t * @sin(turn) <= 0) return null;
    const half = @sin(turn * 0.5);
    const run = @abs(r * (c * @sin(turn) - t * (2 * half * half)));
    if (dx > run + endSlack(station)) return null;
    const sine = t + if (span < 0) -dx / r else dx / r;
    if (!(@abs(sine) < 1)) return null;
    const cosine = @sqrt(1 - sine * sine);
    return .{ .height = frame.m[7] + dx * (t + sine) / (c + cosine), .dir = .{ cosine, sine } };
}

const parser = @import("../parser/parser.zig");
const step_fixture = @import("../testing/step_fixture.zig");

fn expectVec(expected: V3, actual: V3) !void {
    for (expected, actual) |e, a| try std.testing.expectApproxEqAbs(e, a, 1e-10);
}

test "linear axis applies offsets in the tangent frame of a clockwise quarter circle" {
    const src = step_fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCCIRCLE(#2,10.);",
        "#4=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(-15.707963267948966),#3);",
        "#5=IFCCOMPOSITECURVE((#4),.F.);",
        "#6=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(15.707963267948966),2.,3.,4.,#5);",
        "#7=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(1.),$,$,$,#5);",
    });
    var file = try parser.parseBytes(std.testing.allocator, src, "arc.ifc");
    defer file.deinit();
    const frame = pointFrame(&file, file.byId(6).?).?;
    try expectVec(.{ 12, -14, 3 }, frame.transformPoint(.{ 0, 0, 0 }));
    try expectVec(.{ 0, -1, 0 }, frame.transformVec(.{ 1, 0, 0 }));
    try std.testing.expect(curveFrame(&file, file.byId(5).?, 16) == null);
    try std.testing.expect(pointFrame(&file, file.byId(7).?) == null);
}

test "linear axis combines a transition spiral with an arc grade at horizontal station" {
    const src = step_fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCCLOTHOID(#2,10.);",
        "#4=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#3);",
        "#5=IFCCOMPOSITECURVE((#4),.F.);",
        "#6=IFCCIRCLE(#2,10.);",
        "#7=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(8.),#6);",
        "#8=IFCGRADIENTCURVE((#7),.F.,#5,$);",
    });
    var file = try parser.parseBytes(std.testing.allocator, src, "gradient.ifc");
    defer file.deinit();
    const plan = curveFrame(&file, file.byId(5).?, 10).?;
    try expectVec(.{ 9.752876882003445, 1.6371404737570058, 0 }, plan.transformPoint(.{ 0, 0, 0 }));
    const frame = curveFrame(&file, file.byId(8).?, 6).?;
    const cos = @cos(0.18);
    const sin = @sin(0.18);
    try std.testing.expectApproxEqAbs(@as(f64, 2), frame.m[11], 1e-10);
    try expectVec(.{ 0.8 * cos, 0.8 * sin, 0.6 }, frame.transformVec(.{ 1, 0, 0 }));
    try expectVec(.{ -sin, cos, 0 }, frame.transformVec(.{ 0, 1, 0 }));
    try expectVec(.{ -0.6 * cos, -0.6 * sin, 0.8 }, frame.transformVec(.{ 0, 0, 1 }));
    try std.testing.expect(curveFrame(&file, file.byId(8).?, 8) == null);
}

test "linear axis uses 3D distance on a two-point directrix including an extended end section" {
    const src = step_fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((3.,0.,4.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCPOLYLINE((#1,#1));",
    });
    var file = try parser.parseBytes(std.testing.allocator, src, "directrix.ifc");
    defer file.deinit();
    const frame = curveFrame(&file, file.byId(3).?, 6).?;
    try expectVec(.{ 3.6, 0, 4.8 }, frame.transformPoint(.{ 0, 0, 0 }));
    try std.testing.expect(curveFrame(&file, file.byId(4).?, 0) == null);
}
