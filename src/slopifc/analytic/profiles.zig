//! Exact source profiles and Green-integral measurements; no sampled loops.
const std = @import("std");
const t = @import("types.zig");
const c = @import("curves.zig");
const vec = @import("../geom/vec.zig");
const E = @import("../parser/entity_instance.zig").EntityInstance;
pub const Profile = struct { outline: t.Outline, reference: t.V3, reference_kind: []const u8 };
pub fn polygon(a: std.mem.Allocator, points: []const t.V3) c.Error!t.Curve {
    if (points.len < 3) return error.Malformed;
    const out = try a.alloc(t.V3, points.len + 1);
    @memcpy(out[0..points.len], points);
    out[points.len] = points[0];
    const s = try a.alloc(t.Segment, 1);
    s[0] = .{ .type = .polyline, .points = out };
    return .{ .segments = s, .closed = true };
}
pub fn parameterized(e: E) bool {
    const names = .{ "IFCRECTANGLEPROFILEDEF", "IFCRECTANGLEHOLLOWPROFILEDEF", "IFCROUNDEDRECTANGLEPROFILEDEF", "IFCCIRCLEPROFILEDEF", "IFCCIRCLEHOLLOWPROFILEDEF", "IFCELLIPSEPROFILEDEF", "IFCISHAPEPROFILEDEF", "IFCASYMMETRICISHAPEPROFILEDEF", "IFCLSHAPEPROFILEDEF", "IFCTSHAPEPROFILEDEF", "IFCUSHAPEPROFILEDEF", "IFCZSHAPEPROFILEDEF", "IFCCSHAPEPROFILEDEF", "IFCTRAPEZIUMPROFILEDEF", "IFCCRANERAILASHAPEPROFILEDEF", "IFCCRANERAILFSHAPEPROFILEDEF" };
    inline for (names) |name| if (e.isType(name)) return true;
    return false;
}
pub fn origin(reader: *c.Reader, e: E) c.Error!t.V3 {
    if (!parameterized(e)) return error.Unsupported;
    return (try c.position(reader.file, e, 2)).transformPoint(.{ 0, 0, 0 });
}
pub fn axisReference(reader: *c.Reader, e: E) c.Error!t.V3 {
    if (parameterized(e)) return origin(reader, e);
    if (!e.isType("IFCCOMPOSITEPROFILEDEF")) return (try read(reader, e)).reference;
    var leaves: std.ArrayListUnmanaged(Profile) = .empty;
    var path: [32]u64 = undefined;
    try compositeLeaves(reader, e, &leaves, &path, 0);
    // A weighted sum is a union centroid only for regions with disjoint
    // interiors. Certify convex polygon separation or containment in a void.
    // Curved/concave or overlapping cases are explicitly unverified.
    for (leaves.items, 0..) |leaf, i| {
        try certifyRegion(leaf.outline);
        for (leaves.items[0..i]) |other| if (!try disjoint(leaf.outline, other.outline)) return error.Unsupported;
    }
    var area: f64 = 0;
    var moment: t.V3 = .{ 0, 0, 0 };
    for (leaves.items) |leaf| {
        const m = try measure(leaf.outline);
        area += m.area;
        moment = vec.add(moment, vec.scale(m.centroid, m.area));
    }
    if (area <= 0 or !std.math.isFinite(area)) return error.Malformed;
    return vec.scale(moment, 1 / area);
}
fn compositeLeaves(reader: *c.Reader, e: E, leaves: *std.ArrayListUnmanaged(Profile), path: *[32]u64, depth: usize) c.Error!void {
    if (depth == path.len) return error.DepthLimit;
    for (path[0..depth]) |id| if (id == e.id) return error.Cycle;
    path[depth] = e.id;
    if (e.isType("IFCCOMPOSITEPROFILEDEF")) {
        if (!std.ascii.eqlIgnoreCase(e.enumAt(0) orelse return error.Malformed, ".AREA.")) return error.Unsupported;
        const children = e.listAt(2) orelse return error.Malformed;
        if (children.len < 2 or children.len > 128) return error.Unsupported;
        for (children) |child| try compositeLeaves(reader, reader.file.byId(child.value.asRef() orelse return error.Malformed) orelse return error.Missing, leaves, path, depth + 1);
    } else {
        if (leaves.items.len == 128) return error.Unsupported;
        try leaves.append(reader.a, try read(reader, e));
    }
}
fn convexPoints(loop: t.Curve) c.Error![]const t.V3 {
    if (loop.segments.len != 1 or loop.segments[0].type != .polyline) return error.Unsupported;
    const pts = loop.segments[0].points;
    if (pts.len < 4 or pts.len > 129 or !std.mem.eql(f64, &pts[0], &pts[pts.len - 1])) return error.Unsupported;
    const polygon_points = pts[0 .. pts.len - 1];
    // Every edge must support the whole polygon on the same side. This
    // rejects concavity and crossed loops, without sampling or fitting.
    var sign: f64 = 0;
    for (polygon_points, 0..) |p, i| {
        if (p[2] != 0) return error.Unsupported;
        for (polygon_points[0..i]) |q| if (std.mem.eql(f64, &p, &q)) return error.Unsupported;
        const edge = vec.sub(polygon_points[(i + 1) % polygon_points.len], p);
        for (polygon_points) |q| {
            const side = vec.cross(edge, vec.sub(q, p))[2];
            if (!std.math.isFinite(side)) return error.Unsupported;
            if (side == 0) continue;
            if (sign == 0) sign = std.math.sign(side);
            if (side * sign < 0) return error.Unsupported;
        }
    }
    if (sign == 0) return error.Malformed;
    return polygon_points;
}
fn separated(a: []const t.V3, b: []const t.V3) bool {
    for ([_][]const t.V3{ a, b }) |polygon_points| for (polygon_points, 0..) |p, i| {
        const edge = vec.sub(polygon_points[(i + 1) % polygon_points.len], p);
        const axis: t.V3 = .{ -edge[1], edge[0], 0 };
        if (vec.dot(axis, axis) == 0) continue;
        var lo_a: f64 = std.math.inf(f64);
        var hi_a: f64 = -std.math.inf(f64);
        var lo_b = lo_a;
        var hi_b = hi_a;
        for (a) |q| {
            const d = vec.dot(vec.sub(q, p), axis);
            if (!std.math.isFinite(d)) return false;
            lo_a = @min(lo_a, d);
            hi_a = @max(hi_a, d);
        }
        for (b) |q| {
            const d = vec.dot(vec.sub(q, p), axis);
            if (!std.math.isFinite(d)) return false;
            lo_b = @min(lo_b, d);
            hi_b = @max(hi_b, d);
        }
        if (hi_a <= lo_b or hi_b <= lo_a) return true;
    };
    return false;
}
fn contained(inner: []const t.V3, outer: []const t.V3) bool {
    for (outer, 0..) |p, i| {
        const edge = vec.sub(outer[(i + 1) % outer.len], p);
        var sign: f64 = 0;
        for (outer) |q| {
            const side = vec.cross(edge, vec.sub(q, p))[2];
            if (!std.math.isFinite(side)) return false;
            if (side != 0) {
                sign = std.math.sign(side);
                break;
            }
        }
        for (inner) |q| {
            const side = vec.cross(edge, vec.sub(q, p))[2];
            if (!std.math.isFinite(side) or side * sign < 0) return false;
        }
    }
    return true;
}
fn certifyRegion(outline: t.Outline) c.Error!void {
    const outer = try convexPoints(outline.outer);
    if (outline.inner.len > 128) return error.Unsupported;
    for (outline.inner, 0..) |hole, i| {
        const points = try convexPoints(hole);
        if (!contained(points, outer)) return error.Unsupported;
        for (outline.inner[0..i]) |other| if (!separated(points, try convexPoints(other))) return error.Unsupported;
    }
}
fn disjoint(a: t.Outline, b: t.Outline) c.Error!bool {
    const pa = try convexPoints(a.outer);
    const pb = try convexPoints(b.outer);
    if (separated(pa, pb)) return true;
    for (a.inner) |hole| if (contained(pb, try convexPoints(hole))) return true;
    for (b.inner) |hole| if (contained(pa, try convexPoints(hole))) return true;
    return false;
}
pub fn read(reader: *c.Reader, e: E) c.Error!Profile {
    const a = reader.a;
    if (e.isType("IFCARBITRARYCLOSEDPROFILEDEF") or e.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) {
        const outer = try reader.read(try c.ref(reader.file, e, 2));
        if (!outer.closed) return error.Malformed;
        var inner: std.ArrayListUnmanaged(t.Curve) = .empty;
        if (e.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) {
            const refs = e.listAt(3) orelse return error.Malformed;
            for (refs) |r| {
                const curve = try reader.read(reader.file.byId(r.value.asRef() orelse return error.Malformed) orelse return error.Missing);
                if (!curve.closed) return error.Malformed;
                try inner.append(a, curve);
            }
        }
        const outline: t.Outline = .{ .outer = outer, .inner = inner.items };
        const m = try measure(outline);
        return .{ .outline = outline, .reference = m.centroid, .reference_kind = "area_centroid" };
    }
    if (!parameterized(e)) return error.Unsupported;
    const mat = try c.position(reader.file, e, 2);
    var outer: t.Curve = undefined;
    var inner: []t.Curve = &.{};
    if (e.isType("IFCRECTANGLEPROFILEDEF") or e.isType("IFCRECTANGLEHOLLOWPROFILEDEF")) {
        const x = try c.number(e, 3);
        const y = try c.number(e, 4);
        if (x <= 0 or y <= 0) return error.Malformed;
        outer = try rectangle(a, x, y);
        if (e.isType("IFCRECTANGLEHOLLOWPROFILEDEF")) {
            const wall = try c.number(e, 5);
            if (wall <= 0 or 2 * wall >= @min(x, y)) return error.Malformed;
            for (6..8) |i| if (e.valueAt(i)) |v| if (v != .omitted and (v.asReal() orelse return error.Malformed) != 0) return error.Unsupported;
            inner = try a.alloc(t.Curve, 1);
            inner[0] = try rectangle(a, x - 2 * wall, y - 2 * wall);
        }
    } else if (e.isType("IFCCIRCLEPROFILEDEF") or e.isType("IFCCIRCLEHOLLOWPROFILEDEF") or e.isType("IFCELLIPSEPROFILEDEF")) {
        const r = try c.number(e, 3);
        const ry = if (e.isType("IFCELLIPSEPROFILEDEF")) try c.number(e, 4) else r;
        if (r <= 0 or ry <= 0) return error.Malformed;
        outer = try ellipse(a, r, ry);
        if (e.isType("IFCCIRCLEHOLLOWPROFILEDEF")) {
            const wall = try c.number(e, 4);
            if (wall <= 0 or wall >= r) return error.Malformed;
            inner = try a.alloc(t.Curve, 1);
            inner[0] = try ellipse(a, r - wall, r - wall);
        }
    } else return error.Unsupported;
    outer = try c.transform(a, outer, mat);
    for (inner) |*loop| loop.* = try c.transform(a, loop.*, mat);
    return .{ .outline = .{ .outer = outer, .inner = inner }, .reference = mat.transformPoint(.{ 0, 0, 0 }), .reference_kind = "profile_origin" };
}
fn rectangle(a: std.mem.Allocator, x: f64, y: f64) c.Error!t.Curve {
    return polygon(a, &.{ .{ -x / 2, -y / 2, 0 }, .{ x / 2, -y / 2, 0 }, .{ x / 2, y / 2, 0 }, .{ -x / 2, y / 2, 0 } });
}
fn ellipse(a: std.mem.Allocator, x: f64, y: f64) c.Error!t.Curve {
    const s = try a.alloc(t.Segment, 1);
    s[0] = .{ .type = if (x == y) .circle else .ellipse, .centre = .{ 0, 0, 0 }, .normal = .{ 0, 0, 1 }, .x_axis = .{ 1, 0, 0 }, .radius = x, .radius_y = y, .sweep = std.math.tau };
    return .{ .segments = s, .closed = true };
}
pub fn transform(a: std.mem.Allocator, outline: t.Outline, mat: c.Mat) c.Error!t.Outline {
    const inner = try a.alloc(t.Curve, outline.inner.len);
    for (outline.inner, inner) |loop, *out| out.* = try c.transform(a, loop, mat);
    return .{ .outer = try c.transform(a, outline.outer, mat), .inner = inner };
}
pub const Measurement = struct { area: f64, centroid: t.V3 };
const Moment = struct {
    area: f64 = 0,
    x: f64 = 0,
    y: f64 = 0,
    fn chord(self: *Moment, p: t.V3, q: t.V3) void {
        const a = (p[0] * q[1] - q[0] * p[1]) / 2;
        self.area += a;
        self.x += a * (p[0] + q[0]) / 3;
        self.y += a * (p[1] + q[1]) / 3;
    }
};
fn loopMoment(loop: t.Curve) c.Error!Moment {
    if (!loop.closed or !c.closed(loop.segments)) return error.Malformed;
    const offset = c.at(loop.segments[0], false);
    const tolerance = c.closureTolerance(loop.segments);
    var m: Moment = .{};
    for (loop.segments) |s| {
        if (s.type == .polyline) {
            for (s.points[0 .. s.points.len - 1], s.points[1..]) |p, q| {
                if (@abs(p[2]) > tolerance or @abs(q[2]) > tolerance) return error.Unsupported;
                m.chord(vec.sub(p, offset), vec.sub(q, offset));
            }
        } else {
            const p = c.at(s, false);
            const q = c.at(s, true);
            if (@abs(p[2]) > tolerance or @abs(q[2]) > tolerance) return error.Unsupported;
            m.chord(vec.sub(p, offset), vec.sub(q, offset));
            if (s.type != .line) {
                if (@abs(@abs(s.normal.?[2]) - 1) > 1e-9) return error.Unsupported;
                const h = s.sweep / 2;
                const mid = s.start + h;
                // Elliptic segment = sector minus triangle. Its first moment
                // stays stable near zero sweep by cancelling the denominator.
                const delta = if (@abs(s.sweep) < 1e-3) s.sweep * s.sweep * s.sweep / 6 * (1 - s.sweep * s.sweep / 20) else s.sweep - @sin(s.sweep);
                const det = s.radius.? * (s.radius_y orelse s.radius.?) * s.normal.?[2];
                const area = det * delta / 2;
                const centre = vec.sub(s.centre.?, offset);
                const x = vec.scale(s.x_axis.?, s.radius.? * @cos(mid));
                const y = vec.scale(vec.cross(s.normal.?, s.x_axis.?), (s.radius_y orelse s.radius.?) * @sin(mid));
                const k = det * 2 * std.math.pow(f64, @sin(h), 3) / 3;
                m.area += area;
                m.x += area * centre[0] + k * (x[0] + y[0]);
                m.y += area * centre[1] + k * (x[1] + y[1]);
            }
        }
    }
    if (@abs(m.area) < 1e-14) return error.Malformed;
    m.x += offset[0] * m.area;
    m.y += offset[1] * m.area;
    return m;
}
pub fn measure(outline: t.Outline) c.Error!Measurement {
    const outer = try loopMoment(outline.outer);
    var area = @abs(outer.area);
    var x = outer.x * std.math.sign(outer.area);
    var y = outer.y * std.math.sign(outer.area);
    for (outline.inner) |loop| {
        const inner = try loopMoment(loop);
        area -= @abs(inner.area);
        x -= inner.x * std.math.sign(inner.area);
        y -= inner.y * std.math.sign(inner.area);
    }
    if (area <= 1e-14 or !std.math.isFinite(area)) return error.Malformed;
    return .{ .area = area, .centroid = .{ x / area, y / area, 0 } };
}
/// Wall plan midline joins midpoints of opposite short sides. Only an exact
/// four-corner parallelogram is accepted; a square has no preferred direction.
pub fn midline(outline: t.Outline) c.Error![2]t.V3 {
    if (outline.inner.len != 0 or outline.outer.segments.len != 1 or outline.outer.segments[0].type != .polyline) return error.Unsupported;
    const pts = outline.outer.segments[0].points;
    if (pts.len != 5) return error.Unsupported;
    const tolerance = c.closureTolerance(outline.outer.segments);
    if (vec.distance(pts[0], pts[4]) > tolerance) return error.Unsupported;
    if (vec.length(vec.sub(vec.sub(pts[2], pts[1]), vec.sub(pts[3], pts[0]))) > tolerance) return error.Unsupported;
    const u = vec.distance(pts[0], pts[1]);
    const v = vec.distance(pts[1], pts[2]);
    if (@abs(u - v) <= tolerance) return error.Ambiguous;
    if (u > v) return .{ vec.scale(vec.add(pts[0], pts[3]), 0.5), vec.scale(vec.add(pts[1], pts[2]), 0.5) };
    return .{ vec.scale(vec.add(pts[0], pts[1]), 0.5), vec.scale(vec.add(pts[2], pts[3]), 0.5) };
}
