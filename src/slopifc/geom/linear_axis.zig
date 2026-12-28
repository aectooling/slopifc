//! Station frames for IFC4x3 linear placements and sectioned solids.
//! All lengths are in model units. An alignment's station is measured in plan,
//! whereas an ordinary polyline uses distance along its 3D segments.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const curves = @import("../analytic/curves.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const lazy = @import("../parser/lazy_value.zig");
const Mat4 = mapping.Mat4;
const V2 = vec.Vec2;
const V3 = vec.Vec3;

// Bounds the work of a single station lookup even on pathological inputs.
const polyline_station = @import("polyline_station.zig");
const directions = @import("placement_direction.zig");
const max_segments = polyline_station.max_segments;
const endSlack = polyline_station.endSlack;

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
    const station = length(expr, 0) orelse return null;
    // The longitudinal offset is a translation in the evaluated tangent
    // frame, not another distance to follow around the bend.
    const offsets: V3 = .{
        offset(expr, 3) orelse return null,
        offset(expr, 1) orelse return null,
        offset(expr, 2) orelse return null,
    };
    if (curve.isType("IFCPOLYLINE")) return polylineFrame(file, curve, expr, station, offsets);
    var frame = curveFrame(file, curve, station) orelse return null;
    const p = frame.transformPoint(offsets);
    for (p, 0..) |x, i| {
        if (!std.math.isFinite(x)) return null;
        frame.m[4 * i + 3] = x;
    }
    return frame;
}

pub fn curveFrame(file: *const IfcFile, curve: Entity, station: f64) ?Mat4 {
    if (!std.math.isFinite(station) or station < 0) return null;
    if (curve.isType("IFCPOLYLINE")) return polylineFrame(file, curve, null, station, @splat(0));
    const rolled = curve.isType("IFCSEGMENTEDREFERENCECURVE");
    const grade = if (rolled) file.refAt(curve, 2) orelse return null else curve;
    const gradient = grade.isType("IFCGRADIENTCURVE");
    if (rolled and !gradient) return null;
    const base = if (gradient) file.refAt(grade, 2) orelse return null else grade;
    if (!base.isType("IFCCOMPOSITECURVE")) return null;
    const h = horizontal(file, base, station) orelse return null;
    const v = if (gradient) vertical(file, grade, station) orelse return null else Grade{};
    const x: V3 = .{ h.dir[0] * v.dir[0], h.dir[1] * v.dir[0], v.dir[1] };
    const y: V3 = .{ -h.dir[1], h.dir[0], 0 };
    const p: V3 = .{ h.xy[0], h.xy[1], v.height };
    for (p ++ x) |c| if (!std.math.isFinite(c)) return null;
    const frame = Mat4.fromBasis(.{ .origin = p, .x = x, .y = y, .z = vec.cross(x, y) });
    return if (rolled) cantFrame(file, curve, station, frame) else frame;
}

fn sourceAttribute(file: *const IfcFile, entity: Entity, index: u16) ?lazy.Value {
    // A projection retains the whole record, an eager file the argument tuple.
    if (file.cursorById(entity.id)) |cursor| return cursor.attribute(index);
    return (lazy.scan(entity.source) orelse return null).child(index);
}

fn placementDirection(file: *const IfcFile, position: Entity, index: usize, dimension: usize) ?directions.Direction {
    const value = position.valueAt(index) orelse return null;
    if (value == .omitted) return if (dimension == 3 and index == 1)
        .{ .values = polyline_station.Frame.identity[2], .text = .{ "0", "0", "1" } }
    else
        .{ .values = polyline_station.Frame.identity[0], .text = .{ "1", "0", "0" } };
    const direction = file.byId(value.asRef() orelse return null) orelse return null;
    if (!direction.isType("IFCDIRECTION")) return null;
    if (sourceAttribute(file, direction, 0)) |list| return sourceDirection(list, dimension);
    // Programmatically constructed entities may have no STEP source.
    const v = mapping.strictPlacementDirection(file, position, index, dimension, .{ 0, 0, 0 }) orelse return null;
    return .{ .values = polyline_station.position(.{ v[0], v[1], v[2] }) };
}

pub fn sourceDirection(list: lazy.Value, dimension: usize) ?directions.Direction {
    const ratios = polyline_station.Point.read(list) orelse return null;
    if (ratios.dimension != dimension) return null;
    var values: polyline_station.Position = undefined;
    for (&values, ratios.coords, ratios.tokens) |*v, n, token| {
        if (!std.math.isFinite(@as(f64, @floatCast(n)))) return null;
        v.* = polyline_station.Coordinate.fromStep(n, token);
    }
    return .{ .values = values, .text = ratios.tokens };
}

pub fn localReference2D(file: *const IfcFile, position: Entity) ?V3 {
    const ref = placementDirection(file, position, 1, 2) orelse return null;
    return reference2D(ref);
}

pub fn reference2D(ref: directions.Direction) ?V3 {
    // Distinct subnormal ratios can round to the same f64 before normalization.
    const x = polyline_station.unit(ref.values) orelse return null;
    return .{ @floatCast(x[0].hi), @floatCast(x[1].hi), 0 };
}

pub fn placementOrientation(file: *const IfcFile, position: Entity) ?Mat4 {
    const axis = placementDirection(file, position, 1, 3) orelse return null;
    const ref = placementDirection(file, position, 2, 3) orelse return null;
    const omitted = (position.valueAt(2) orelse return null) == .omitted;
    return orientation(axis, ref, omitted);
}

pub fn orientation(axis: directions.Direction, ref: directions.Direction, omitted: bool) ?Mat4 {
    const frame: polyline_station.Frame = .{ .axes = directions.basis(axis, ref, omitted) orelse return null };
    const axes = frame.axes64();
    return Mat4.fromBasis(.{ .origin = .{ 0, 0, 0 }, .x = axes[0], .y = axes[1], .z = axes[2] });
}

fn polylinePoint(file: *const IfcFile, id: u64) ?polyline_station.Point {
    const point = file.byId(id) orelse return null;
    if (!point.isType("IFCCARTESIANPOINT")) return null;
    if (sourceAttribute(file, point, 0)) |value| {
        if (polyline_station.Point.read(value)) |p| return p;
    }
    // Retain the geometry reader's handling of points without a usable
    // source tuple, including its first-three rule for overlong lists.
    const v = curves.point(file, id) catch return null;
    return .{ .coords = .{ v[0], v[1], v[2] }, .dimension = 3 };
}

pub fn polylineDistance(file: *const IfcFile, expr: ?*const Entity, station: f64) polyline_station.Distance {
    // Even the last bit of the station can decide which tangent is used.
    // Revisit the same STEP decimals as comparison, retaining the numeric
    // arguments for direct curve queries and entities without source text.
    const fallback: polyline_station.Distance = .{ .value = station };
    const e = expr orelse return fallback;
    const measure = sourceAttribute(file, e.*, 0) orelse return fallback;
    return polyline_station.distanceMeasure(measure) orelse fallback;
}

pub fn polylineFrame(file: *const IfcFile, line: Entity, expr: ?Entity, station: f64, offsets: V3) ?Mat4 {
    const distance = polylineDistance(file, if (expr) |*e| e else null, station);
    var shift: polyline_station.Vector = .{ offsets[0], offsets[1], offsets[2] };
    if (expr) |e| {
        for (&shift, [_]u16{ 3, 1, 2 }) |*v, index| {
            if (v.* == 0) continue;
            if (sourceAttribute(file, e, index)) |value| v.* = polyline_station.number(value) orelse v.*;
        }
    }
    return (polylineFrameSpan(file, line, distance, shift) orelse return null).frame;
}

pub fn polylineFrameSpan(file: *const IfcFile, line: Entity, distance: polyline_station.Distance, shift: polyline_station.Vector) ?mapping.LinearFrameSpan {
    const refs = line.listAt(0) orelse return null;
    if (refs.len < 2 or refs.len > max_segments + 1) return null;
    const first = polylinePoint(file, refs[0].value.asRef() orelse return null) orelse return null;
    var a = first;
    var lookup = polyline_station.Station.init(distance) orelse return null;
    var remaining = refs[1..];
    while (remaining.len != 0) {
        const ref = remaining[0];
        remaining = remaining[1..];
        const b = polylinePoint(file, ref.value.asRef() orelse return null) orelse return null;
        lookup.advance(a, b, refs.len == 2) catch |err| switch (err) {
            error.Unsupported => return null,
            error.Refine => {
                remaining = refs[1..];
                a = first;
                continue;
            },
        };
        if (lookup.frame) |f| {
            const p = polyline_station.translate(f.origin, f.axes, polyline_station.position(shift));
            var origin: V3 = undefined;
            for (&origin, p) |*v, value| {
                v.* = @floatCast(value.hi);
                if (!std.math.isFinite(v.*)) return null;
            }
            const axes = f.axes64();
            // Use the very segment chosen by the snap rule. Recomputing
            // lengths from rounded survey coordinates can select its neighbour.
            const start = distance.value - lookup.remaining.hi;
            return .{
                .frame = Mat4.fromBasis(.{ .origin = origin, .x = axes[0], .y = axes[1], .z = axes[2] }),
                .seg_lo = @floatCast(start),
                .seg_hi = if (refs.len == 2) std.math.inf(f64) else @floatCast(start + lookup.segment_length),
                .linear_speed = 1,
            };
        }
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

const StationSegment = struct { segment: Entity, frame: Mat4, next_frame: ?Mat4 };

fn atStation(file: *const IfcFile, curve: Entity, station: f64, comptime dimension: usize) ?StationSegment {
    const refs = curve.listAt(0) orelse return null;
    if (refs.len > max_segments) return null;
    // Vertical placements use absolute horizontal distance and elevation.
    // Select in station space, not by summing sloped segment lengths.
    var active: ?Entity = null;
    var frame: Mat4 = undefined;
    var next_frame: ?Mat4 = null;
    for (refs) |ref| {
        const s = file.byId(ref.value.asRef() orelse return null) orelse return null;
        if (!s.isType("IFCCURVESEGMENT")) return null;
        const axis = file.refAt(s, 1) orelse return null;
        if (!axis.isType(if (dimension == 3) "IFCAXIS2PLACEMENT3D" else "IFCAXIS2PLACEMENT2D")) return null;
        const m = mapping.strictAxisPlacementTransform(file, axis.id) orelse return null;
        if (m.m[3] > station) {
            next_frame = m;
            break;
        }
        if (active != null and m.m[3] < frame.m[3]) return null;
        active = s;
        frame = m;
    }
    return .{ .segment = active orelse return null, .frame = frame, .next_frame = next_frame };
}

// Context precision (or 6-decimal STEP floor) for cant lift and station joins.
fn cantLiftTolerance(file: *const IfcFile, m: [16]f64, end: [16]f64, span: f64) f64 {
    return @max(2e-6, mapping.sourceTolerance(file, &.{ .{ m[3], m[7], 0 }, .{ end[3], end[7], 0 } }, span));
}

// Cant placements store station and mean rail lift. The up vector's
// lateral component is the signed rail height difference divided by gauge.
fn cantFrame(file: *const IfcFile, curve: Entity, station: f64, base: Mat4) ?Mat4 {
    const part = atStation(file, curve, station, 3) orelse return null;
    const m = part.frame.m;
    const parent = parentCurve(file, part.segment) orelse return null;
    const start = length(part.segment, 2) orelse return null;
    const span = length(part.segment, 3) orelse return null;
    if (parent.isType("IFCCLOTHOID")) {
        // For linear cant the signed clothoid constant A encodes the
        // change in mean lift L³/(A|A|). It cannot determine which rail
        // rises. Require the adjacent station frame to supply that datum.
        if (start != 0 or span <= 0) return null;
        // The following placement is an endpoint constraint only for a
        // continuous join. Do not bridge a declared jump in rail height.
        const transition = part.segment.enumAt(0) orelse return null;
        if (std.ascii.eqlIgnoreCase(transition, ".DISCONTINUOUS.")) return null;
        const position = file.refAt(parent, 0) orelse return null;
        const local = mapping.strictAxisPlacementTransform(file, position.id) orelse return null;
        if (!local.isIdentity()) return null;
        const end = (part.next_frame orelse return null).m;
        const lift_tol = cantLiftTolerance(file, m, end, span);
        const dir_tol = @min(1e-3, @max(5e-6, lift_tol / span));
        const run = end[3] - m[3];
        if (!(run > 0) or @abs(run - span) > @max(endSlack(end[3]), lift_tol)) return null;
        if (station > end[3] + endSlack(station)) return null;
        inline for (.{ m, end }) |f| {
            if (f[11] != 0 or @abs(f[2]) > dir_tol or f[10] <= 0 or f[0] <= 0) return null;
        }
        const a = curves.number(parent, 1) catch return null;
        if (a == 0) return null;
        const slope = (span / a) * (span / @abs(a));
        if (!std.math.isFinite(slope) or @abs((end[7] - m[7]) - slope * span) > lift_tol) return null;
        // Axis2Placement3D projects (1, slope, 0) onto the plane
        // perpendicular to (0, sin roll, cos roll), then normalizes it.
        if (@abs(m[4] - m[0] * slope * m[10] * m[10]) > dir_tol) return null;
        const t = std.math.clamp((station - m[3]) / run, 0, 1);
        const sine = m[6] + t * (end[6] - m[6]);
        if (!(@abs(sine) < 1)) return null;
        const cosine = @sqrt(1 - sine * sine);
        return Mat4.mul(base, Mat4.fromBasis(.{
            .origin = .{ 0, 0, m[7] + t * (end[7] - m[7]) },
            .x = .{ 1, 0, 0 },
            .y = .{ 0, cosine, -sine },
            .z = .{ 0, sine, cosine },
        }));
    }
    if (!parent.isType("IFCLINE")) return null;
    const transition = part.segment.enumAt(0) orelse return null;
    var continuous_span_ok = false;
    if (part.next_frame) |next| {
        const end = next.m;
        if (!std.ascii.eqlIgnoreCase(transition, ".DISCONTINUOUS.")) {
            const run = end[3] - m[3];
            const changing = @abs(end[6] - m[6]) > 1e-12 or @abs(end[7] - m[7]) > 1e-12;
            if (run > 0 and span > 0) {
                const lift_tol = cantLiftTolerance(file, m, end, run);
                const dir_tol = @min(1e-3, @max(5e-6, lift_tol / run));
                const chord_len = std.math.hypot(run, end[7] - m[7]);
                const span_tol = @max(endSlack(end[3]), lift_tol);
                if (@abs(span - run) <= span_tol or @abs(span - chord_len) <= span_tol) {
                    if (station > end[3] + endSlack(station)) return null;
                    continuous_span_ok = true;
                    if (changing) {
                        inline for (.{ m, end }) |f| {
                            if (f[11] != 0 or @abs(f[2]) > dir_tol or f[10] <= 0 or f[0] <= 0) return null;
                        }
                        const slope = (end[7] - m[7]) / run;
                        if (!std.math.isFinite(slope) or @abs(m[4] - m[0] * slope * m[10] * m[10]) > dir_tol) return null;
                        const t = std.math.clamp((station - m[3]) / run, 0, 1);
                        const sine = m[6] + t * (end[6] - m[6]);
                        if (!(@abs(sine) < 1)) return null;
                        const cosine = @sqrt(1 - sine * sine);
                        return Mat4.mul(base, Mat4.fromBasis(.{
                            .origin = .{ 0, 0, m[7] + t * (end[7] - m[7]) },
                            .x = .{ 1, 0, 0 },
                            .y = .{ 0, cosine, -sine },
                            .z = .{ 0, sine, cosine },
                        }));
                    }
                } else if (changing) return null;
            } else if (changing) return null;
        }
    }
    if (!continuous_span_ok and station - m[3] > @abs(span) + endSlack(station)) return null;
    if (@abs(m[0] - 1) > 1e-6 or m[11] != 0) return null;
    var rotation = part.frame;
    rotation.m[3] = 0;
    rotation.m[7] = 0;
    rotation.m[11] = m[7];
    return Mat4.mul(base, rotation);
}

// A road grade uses linear X and quadratic Y, with the segment frame
// specifying its initial tangent. SegmentLength is arc length, not run.
fn parabolicGrade(file: *const IfcFile, parent: Entity, frame: Mat4, start: f64, span: f64, station: f64) ?Grade {
    if (start != 0 or span < 0 or (parent.valueAt(3) orelse return null) != .omitted) return null;
    const axis = file.refAt(parent, 0) orelse return null;
    if (!axis.isType("IFCAXIS2PLACEMENT2D")) return null;
    // This evaluator handles only the canonical local polynomial. The
    // segment placement supplies its origin and forward tangent in station space.
    const parent_frame = mapping.strictAxisPlacementTransform(file, axis.id) orelse return null;
    if (!parent_frame.isIdentity() or !(frame.m[0] > 0)) return null;
    const x = parent.listAt(1) orelse return null;
    const y = parent.listAt(2) orelse return null;
    if (x.len != 2 or y.len != 3) return null;
    if ((x[0].value.asReal() orelse return null) != 0) return null;
    const y0 = y[0].value.asReal() orelse return null;
    if (!std.math.isFinite(y0)) return null;
    const scale = x[1].value.asReal() orelse return null;
    if (!(scale > 0)) return null;
    const slope = (y[1].value.asReal() orelse return null) / scale;
    const rate = 2 * (y[2].value.asReal() orelse return null) / (scale * scale);
    if (!std.math.isFinite(rate) or @abs(frame.m[4] - slope * frame.m[0]) > 1e-9) return null;
    const run = station - frame.m[3];
    const end = slope + rate * run;
    const norm = @sqrt(1 + end * end);
    const initial = @sqrt(1 + slope * slope);
    const distance = if (@abs(end - slope) < 1e-7)
        0.5 * run * (initial + norm)
    else
        (end * norm - slope * initial + std.math.asinh(end) - std.math.asinh(slope)) / (2 * rate);
    if (!std.math.isFinite(distance) or distance > span + endSlack(station)) return null;
    return .{ .height = frame.m[7] + run * (slope + end) * 0.5, .dir = .{ 1 / norm, end / norm } };
}

fn vertical(file: *const IfcFile, curve: Entity, station: f64) ?Grade {
    const part = atStation(file, curve, station, 2) orelse return null;
    const s = part.segment;
    const frame = part.frame;
    const start = length(s, 2) orelse return null;
    const span = length(s, 3) orelse return null;
    const source = file.refAt(s, 4) orelse return null;
    if (source.isType("IFCPOLYNOMIALCURVE")) return parabolicGrade(file, source, frame, start, span, station);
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

test "survey station and tangent use the source coordinates in eager and projected geometry" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((500000.,6000000.));",
        "#2=IFCCARTESIANPOINT((500000.,6000010.1));",
        "#3=IFCCARTESIANPOINT((500100.,6000010.1));",
        "#4=IFCPOLYLINE((#1,#2,#3));",
        "#5=IFCCARTESIANPOINT((500001.,6000000.1));",
        "#6=IFCPOLYLINE((#1,#5));",
        "#7=IFCCARTESIANPOINT((500010.,6000001.));",
        "#8=IFCPOLYLINE((#1,#7));",
    });
    var eager = try parser.parseBytes(a, src, "survey.ifc");
    defer eager.deinit();
    var store = try parser.RecordStore.initOwned(a, try a.dupe(u8, src));
    defer store.deinit();
    var projected = IfcFile.init(a, "projected.ifc");
    defer projected.deinit();
    try projected.loadFromRecordStore(&store);
    for ([_]*const IfcFile{ &eager, &projected }) |file| {
        const bend = curveFrame(file, file.byId(4).?, 10.1).?;
        try expectVec(.{ 499999, 6000010.1, 0 }, bend.transformPoint(.{ 0, 1, 0 }));
        const line = curveFrame(file, file.byId(6).?, 284832.65).?;
        const extended = curveFrame(file, file.byId(8).?, 284832.65).?;
        try expectVec(extended.transformPoint(.{ 0, 0, 0 }), line.transformPoint(.{ 0, 0, 0 }));
    }
}

test "parabolic grade requires a canonical parent and forward station tangent" {
    const src = step_fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCCARTESIANPOINT((10.,5.));",
        "#4=IFCAXIS2PLACEMENT2D(#3,$);",
        "#5=IFCDIRECTION((0.,1.));",
        "#6=IFCAXIS2PLACEMENT2D(#1,#5);",
        "#7=IFCDIRECTION((-1.,0.));",
        "#8=IFCAXIS2PLACEMENT2D(#3,#7);",
        "#9=IFCPOLYNOMIALCURVE(#2,(0.,1.),(0.,0.,0.25),$);",
        "#10=IFCPOLYNOMIALCURVE(#4,(0.,1.),(0.,0.,0.25),$);",
        "#11=IFCPOLYNOMIALCURVE(#6,(0.,1.),(0.,0.,0.25),$);",
        "#12=IFCPOLYNOMIALCURVE(#2,(1.,1.),(0.,0.,0.25),$);",
        "#13=IFCPOLYNOMIALCURVE(#2,(0.,1.),(1.,0.,0.25),$);",
    });
    var file = try parser.parseBytes(std.testing.allocator, src, "grade.ifc");
    defer file.deinit();
    const forward = mapping.strictAxisPlacementTransform(&file, 4).?;
    const reverse = mapping.strictAxisPlacementTransform(&file, 8).?;
    const grade = parabolicGrade(&file, file.byId(9).?, forward, 0, 5, 12).?;
    try std.testing.expectApproxEqAbs(@as(f64, 6), grade.height, 1e-12);
    try std.testing.expect(parabolicGrade(&file, file.byId(9).?, reverse, 0, 5, 12) == null);
    const shifted = parabolicGrade(&file, file.byId(13).?, forward, 0, 5, 12).?;
    try std.testing.expectApproxEqAbs(@as(f64, 6), shifted.height, 1e-12);
    for ([_]u64{ 10, 11, 12 }) |id|
        try std.testing.expect(parabolicGrade(&file, file.byId(id).?, forward, 0, 5, 12) == null);
}
