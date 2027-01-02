//! Visibility-checked bridges for a planar polygon and its holes.
//! Input points are concatenated outer ring then hole rings. Returned indices
//! form a weakly simple ring suitable for ear clipping.
const std = @import("std");
const convex_loop = @import("convex_loop.zig");

const Point = [2]f64;
const epsilon = 1e-10;
// Bound validation, the all-pairs search, and fallback visibility tests.
pub const max_work: usize = 10_000_000;
const Error = error{ OutOfMemory, InvalidPolygon, MeshTooLarge };

const Bounds = struct {
    min: Point = .{ std.math.inf(f64), std.math.inf(f64) },
    max: Point = .{ -std.math.inf(f64), -std.math.inf(f64) },
    fn add(self: *Bounds, p: Point) void {
        for (0..2) |axis| {
            self.min[axis] = @min(self.min[axis], p[axis]);
            self.max[axis] = @max(self.max[axis], p[axis]);
        }
    }
    fn disjoint(a: Bounds, b: Bounds, comptime tolerance: f64) bool {
        for (0..2) |axis| {
            if (a.max[axis] < b.min[axis] - tolerance or b.max[axis] < a.min[axis] - tolerance) return true;
        }
        return false;
    }
};
const Loop = struct {
    start: usize,
    len: usize,
    reverse: bool,
    bounds: Bounds,
    fn id(self: Loop, i: usize) u32 {
        return @intCast(self.start + if (self.reverse) self.len - 1 - i else i);
    }
    fn points(self: Loop, all: []const Point) []const Point {
        return all[self.start..][0..self.len];
    }
};

fn spend(left: *usize, amount: usize) Error!void {
    if (amount > left.*) return error.MeshTooLarge;
    left.* -= amount;
}
fn spendProduct(left: *usize, a: usize, b: usize) Error!void {
    try spend(left, std.math.mul(usize, a, b) catch return error.MeshTooLarge);
}
fn orient(a: Point, b: Point, c: Point) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}
fn distanceSquared(a: Point, b: Point) f64 {
    const x = a[0] - b[0];
    const y = a[1] - b[1];
    return x * x + y * y;
}
const render_rounding = @import("render_rounding.zig");
const minF64 = render_rounding.minF64;
const maxF64 = render_rounding.maxF64;
fn pointOnSegment(comptime tolerance: f64, p: Point, a: Point, b: Point) bool {
    if (@abs(orient(a, b, p)) > tolerance) return false;
    return p[0] >= minF64(a[0], b[0]) - tolerance and p[0] <= maxF64(a[0], b[0]) + tolerance and
        p[1] >= minF64(a[1], b[1]) - tolerance and p[1] <= maxF64(a[1], b[1]) + tolerance;
}
fn segmentsTouch(comptime tolerance: f64, a: Point, b: Point, c: Point, d: Point) bool {
    if (maxF64(a[0], b[0]) < minF64(c[0], d[0]) - tolerance or
        maxF64(c[0], d[0]) < minF64(a[0], b[0]) - tolerance or
        maxF64(a[1], b[1]) < minF64(c[1], d[1]) - tolerance or
        maxF64(c[1], d[1]) < minF64(a[1], b[1]) - tolerance) return false;
    if (pointOnSegment(tolerance, a, c, d) or pointOnSegment(tolerance, b, c, d) or
        pointOnSegment(tolerance, c, a, b) or pointOnSegment(tolerance, d, a, b)) return true;
    const ab_c = orient(a, b, c);
    const ab_d = orient(a, b, d);
    const cd_a = orient(c, d, a);
    const cd_b = orient(c, d, b);
    return ((ab_c > 0 and ab_d < 0) or (ab_c < 0 and ab_d > 0)) and
        ((cd_a > 0 and cd_b < 0) or (cd_a < 0 and cd_b > 0));
}

/// Matches the clipping-cap rule: permit only a non-collinear shared endpoint.
fn segmentsConflictAt(comptime tolerance: f64, points: []const Point, a: u32, b: u32, c: u32, d: u32) bool {
    if (!segmentsTouch(tolerance, points[a], points[b], points[c], points[d])) return false;
    if (a == c or a == d or b == c or b == d) {
        const other = if (c == a or c == b) d else c;
        return @abs(orient(points[a], points[b], points[other])) <= tolerance;
    }
    return true;
}
// The validated historical faceted producer may retain an attachment when a
// coordinate strictly separates the interiors at their one shared endpoint.
// Input points are finite from validatedLoops. No tolerance or orientation
// arithmetic is needed for this sufficient test; other contacts stay strict.
fn bridgeSegmentsConflict(comptime separated_endpoint: bool, comptime tolerance: f64, points: []const Point, a: u32, b: u32, c: u32, d: u32) bool {
    if (separated_endpoint and a != b and c != d) {
        const a_shared = a == c or a == d;
        const b_shared = b == c or b == d;
        if (a_shared != b_shared) {
            const shared = if (a_shared) a else b;
            const first = if (a_shared) b else a;
            const second = if (c == shared) d else c;
            for (0..2) |axis| {
                const middle = points[shared][axis];
                const x = points[first][axis];
                const y = points[second][axis];
                if ((x < middle and y > middle) or (y < middle and x > middle)) return false;
            }
        }
    }
    return segmentsConflictAt(tolerance, points, a, b, c, d);
}
fn inside(comptime tolerance: f64, p: Point, polygon: []const Point) bool {
    var result = false;
    for (polygon, 0..) |a, i| {
        const b = polygon[(i + 1) % polygon.len];
        if (pointOnSegment(tolerance, p, a, b)) return false;
        if ((a[1] > p[1]) != (b[1] > p[1])) {
            const x = (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0];
            if (p[0] < x) result = !result;
        }
    }
    return result;
}
fn area(points: []const Point) f64 {
    var sum: f64 = 0;
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        sum += p[0] * q[1] - q[0] * p[1];
    }
    return sum * 0.5;
}
pub fn validateSimple(comptime tolerance: f64, points: []const Point, convex: bool, work: *usize) Error!void {
    if (convex) return;
    try spendProduct(work, points.len, points.len);
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        const c = points[(i + 2) % points.len];
        if (distanceSquared(a, b) == 0 or
            (@abs(orient(a, b, c)) <= tolerance and
                (b[0] - a[0]) * (c[0] - b[0]) + (b[1] - a[1]) * (c[1] - b[1]) <= 0)) return error.InvalidPolygon;
        for (i + 1..points.len) |j| {
            if (j == i + 1 or (i == 0 and j == points.len - 1)) continue;
            if (segmentsTouch(tolerance, a, b, points[j], points[(j + 1) % points.len])) return error.InvalidPolygon;
        }
    }
}
fn validateDisjoint(comptime tolerance: f64, a: []const Point, b: []const Point, work: *usize) Error!void {
    try spendProduct(work, a.len, b.len);
    for (a, 0..) |p, ai| {
        for (b, 0..) |q, bi| {
            if (segmentsTouch(tolerance, p, a[(ai + 1) % a.len], q, b[(bi + 1) % b.len])) return error.InvalidPolygon;
        }
    }
}

// For a convex outer ring, every point within this circle around the vertex
// mean is strictly inside every edge half-plane. A conservative margin keeps
// this a sufficient test; inconclusive cases use the general boundary check.
fn innerCircle(comptime tolerance: f64, outer: []const Point, clockwise: bool) ?struct { center: Point, radius2: f64 } {
    var center: Point = .{ 0, 0 };
    for (outer) |p| {
        center[0] += p[0] / @as(f64, @floatFromInt(outer.len));
        center[1] += p[1] / @as(f64, @floatFromInt(outer.len));
    }
    var radius2 = std.math.inf(f64);
    for (outer, 0..) |a, i| {
        const b = outer[(i + 1) % outer.len];
        const length2 = distanceSquared(a, b);
        const cross = orient(a, b, center);
        if (!std.math.isFinite(length2) or length2 <= 0 or
            !std.math.isFinite(cross) or (if (clockwise) cross >= 0 else cross <= 0)) return null;
        const length = @sqrt(length2);
        // Stay farther from each supporting line than the segment predicate's
        // orientation and coordinate tolerances, with extra f64 margin.
        const d = @abs(cross) / length - tolerance / length - tolerance;
        if (!std.math.isFinite(d) or d <= 0) return null;
        radius2 = minF64(radius2, d * d);
    }
    radius2 *= 1 - 1e-12;
    return if (std.math.isFinite(radius2) and radius2 > 0) .{ .center = center, .radius2 = radius2 } else null;
}

fn validateDomain(comptime tolerance: f64, points: []const Point, loops: []const Loop, outer_convex: bool, work: *usize) Error!void {
    const outer = loops[0].points(points);
    const circle = if (outer_convex) innerCircle(tolerance, outer, loops[0].reverse) else null;
    for (loops[1..]) |hole| {
        const p = hole.points(points);
        var certified = circle != null;
        if (circle) |c| {
            for (p) |v| {
                if (!(distanceSquared(v, c.center) < c.radius2)) {
                    certified = false;
                    break;
                }
            }
        }
        if (!certified) {
            try spend(work, outer.len);
            if (!inside(tolerance, p[0], outer)) return error.InvalidPolygon;
            try validateDisjoint(tolerance, outer, p, work);
        }
    }
    for (loops[1..], 1..) |a, i| {
        for (loops[i + 1 ..]) |b| {
            // Even a disjoint bounding-box comparison consumes work.
            try spend(work, 1);
            if (a.bounds.disjoint(b.bounds, tolerance)) continue;
            const ap = a.points(points);
            const bp = b.points(points);
            try validateDisjoint(tolerance, ap, bp, work);
            try spend(work, std.math.add(usize, ap.len, bp.len) catch return error.MeshTooLarge);
            if (inside(tolerance, ap[0], bp) or inside(tolerance, bp[0], ap)) return error.InvalidPolygon;
        }
    }
}

// A stitched bridge endpoint appears twice in the ring. Its two occurrences
// represent different sectors, so choose the occurrence whose material wedge
// contains the candidate; otherwise later holes can tangle at that endpoint.
fn inCone(comptime tolerance: f64, points: []const Point, ring: []const u32, index: usize, b: u32) bool {
    const a = points[ring[index]];
    const previous = points[ring[(index + ring.len - 1) % ring.len]];
    const next = points[ring[(index + 1) % ring.len]];
    const target = points[b];
    if (orient(a, next, previous) >= -tolerance) {
        return orient(a, target, previous) > tolerance and orient(target, a, next) > tolerance;
    }
    return !(orient(a, target, next) >= -tolerance and orient(target, a, previous) >= -tolerance);
}
fn visible(comptime separated_endpoint: bool, comptime tolerance: f64, points: []const Point, loops: []const Loop, bridges: []const [2]u32, ring: []const u32, index: usize, b: u32, work: *usize) Error!bool {
    const a = ring[index];
    if (!inCone(tolerance, points, ring, index, b)) return false;
    const d = distanceSquared(points[a], points[b]);
    if (!std.math.isFinite(d) or d <= tolerance * tolerance) return false;
    for (loops) |loop| {
        try spend(work, loop.len);
        for (0..loop.len) |i| {
            const c: u32 = @intCast(loop.start + i);
            const next: u32 = @intCast(loop.start + (i + 1) % loop.len);
            if (bridgeSegmentsConflict(separated_endpoint, tolerance, points, a, b, c, next)) return false;
        }
    }
    try spend(work, bridges.len);
    for (bridges) |edge| if (bridgeSegmentsConflict(separated_endpoint, tolerance, points, a, b, edge[0], edge[1])) return false;
    const middle: Point = .{ (points[a][0] + points[b][0]) * 0.5, (points[a][1] + points[b][1]) * 0.5 };
    for (loops, 0..) |loop, i| {
        try spend(work, loop.len);
        const contained = inside(tolerance, middle, loop.points(points));
        if ((i == 0 and !contained) or (i != 0 and contained)) return false;
    }
    return true;
}
const Choice = struct { hole: usize, ring_vertex: usize, hole_vertex: usize, distance: f64 };
fn closer(distance: f64, best: f64, scale: f64) bool {
    // Preserve the first of nearly equal distances. Circular annuli must pick
    // the same bridge after rotations and translations of mapped instances.
    if (!std.math.isFinite(best)) return true;
    if (distance >= best) return false;
    // Distance rounding includes profile-coordinate error times the gap,
    // not only the squared gap. This matters for very thin annuli.
    const coordinate_error = scale * @sqrt(best) + scale * scale * std.math.floatEps(f64);
    const tie = 128 * std.math.floatEps(f64) * @max(best, coordinate_error);
    return best - distance > tie;
}

fn validatedLoops(
    comptime tolerance: f64,
    allocator: std.mem.Allocator,
    points: []const Point,
    outer_len: usize,
    hole_lens: []const usize,
    work: *usize,
) Error![]Loop {
    if (outer_len < 3 or hole_lens.len == 0) return error.InvalidPolygon;
    if (points.len > std.math.maxInt(u32)) return error.MeshTooLarge;
    // Charge the linear passes over all input vertices before validating or
    // allocating loop metadata, even when every ring is convex.
    try spend(work, points.len);
    const loop_count = std.math.add(usize, hole_lens.len, 1) catch return error.MeshTooLarge;
    const loops = try allocator.alloc(Loop, loop_count);
    errdefer allocator.free(loops);
    var offset: usize = 0;
    var outer_convex = false;
    for (loops, 0..) |*loop, i| {
        const len = if (i == 0) outer_len else hole_lens[i - 1];
        const end = std.math.add(usize, offset, len) catch return error.MeshTooLarge;
        if (len < 3 or end > points.len) return error.InvalidPolygon;
        const poly = points[offset..end];
        var bounds: Bounds = .{};
        for (poly) |p| {
            if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return error.InvalidPolygon;
            bounds.add(p);
        }
        const winding = area(poly);
        if (!std.math.isFinite(winding) or @abs(winding) <= tolerance) return error.InvalidPolygon;
        const convex_winding = convex_loop.weakConvexWinding(poly);
        var convex = convex_winding != null;
        if (convex and tolerance < epsilon) {
            const clockwise = convex_winding.?;
            const scale = @max(bounds.max[0] - bounds.min[0], bounds.max[1] - bounds.min[1]);
            for (poly, 0..) |a, j| {
                const b = poly[(j + 1) % poly.len];
                const c = poly[(j + 2) % poly.len];
                const turn = orient(a, b, c);
                if (turn != 0 and (turn < 0) != clockwise) {
                    convex = false;
                    break;
                }
                if (@abs(turn) > tolerance and @abs(turn) <= epsilon and
                    !(if (clockwise) reliablyPositive(tolerance, c, b, a, scale) else reliablyPositive(tolerance, a, b, c, scale)))
                {
                    convex = false;
                    break;
                }
            }
        }
        if (i == 0) outer_convex = convex;
        try validateSimple(tolerance, poly, convex, work);
        loop.* = .{ .start = offset, .len = len, .reverse = if (i == 0) winding < 0 else winding > 0, .bounds = bounds };
        offset = end;
    }
    if (offset != points.len) return error.InvalidPolygon;
    try validateDomain(tolerance, points, loops, outer_convex, work);
    return loops;
}

/// Validate the same complete domain without choosing bridges. Used to reject
/// boundaries that become invalid after quantization before retrying a cap.
pub fn validate(comptime tolerance: f64, allocator: std.mem.Allocator, points: []const Point, outer_len: usize, hole_lens: []const usize) Error!void {
    var work: usize = max_work;
    const loops = try validatedLoops(tolerance, allocator, points, outer_len, hole_lens, &work);
    allocator.free(loops);
}

/// An indexed outer ring can trace a hole and return to the exact same
/// vertex. Prove the two cycles enclose material between them and that no
/// other contact, crossing or overlapping edge is being accepted with it.
/// Both cycles start at their shared point.
pub fn validatePinch(a: std.mem.Allocator, points: []const Point, outer_len: usize, hole_lens: []const usize, pair: [2]u32) Error!f64 {
    if (points.len > 512) return error.MeshTooLarge;
    const i, const j = pair;
    const first = points[i..j];
    const second = try std.mem.concat(a, Point, &.{ points[j..outer_len], points[0..i] });
    if (first.len < 3 or second.len < 3) return error.InvalidPolygon;
    const one = area(first);
    const two = area(second);
    if (!(one * two < 0)) return error.InvalidPolygon;
    const outline, const inset = if (@abs(one) > @abs(two)) .{ first, second } else .{ second, first };
    var work: usize = max_work;
    const domain = try std.mem.concat(a, Point, &.{ outline, points[outer_len..] });
    try validate(0, a, domain, outline.len, hole_lens);
    try validateSimple(0, inset, false, &work);
    if (!inside(0, inset[1], outline)) return error.InvalidPolygon;
    for (outline, 0..) |p, u| {
        const v = (u + 1) % outline.len;
        for (inset, 0..) |q, x| {
            const y = (x + 1) % inset.len;
            if ((u == 0 or v == 0) and (x == 0 or y == 0)) {
                const left = outline[if (u == 0) v else u];
                const right = inset[if (x == 0) y else x];
                if (pointOnSegment(0, left, inset[0], right) or pointOnSegment(0, right, outline[0], left)) return error.InvalidPolygon;
            } else if (segmentsTouch(0, p, outline[v], q, inset[y])) return error.InvalidPolygon;
        }
    }
    var remaining = one + two;
    var start = outer_len;
    for (hole_lens) |len| {
        const hole = points[start..][0..len];
        try validateDisjoint(0, inset, hole, &work);
        if (inside(0, hole[0], inset)) return error.InvalidPolygon;
        remaining -= @abs(area(hole));
        start += len;
    }
    if (!(remaining > 0)) return error.InvalidPolygon;
    return remaining;
}

fn reliablyPositive(comptime tolerance: f64, a: Point, b: Point, c: Point, scale: f64) bool {
    const turn = orient(a, b, c);
    const delta = @abs(b[0] - a[0]) + @abs(b[1] - a[1]) + @abs(c[0] - a[0]) + @abs(c[1] - a[1]);
    // Bound uncertainty from both coordinate differences and products. An
    // ambiguous sliver must use the general path instead of certifying a strip.
    const margin = tolerance + 128 * std.math.floatEps(f64) * scale * delta;
    return std.math.isFinite(turn) and std.math.isFinite(margin) and turn > margin;
}

fn backwardIndex(start: usize, step: usize, count: usize) usize {
    const offset = step % count;
    return if (offset <= start) start - offset else count - (offset - start);
}

/// Triangulate two simple nested rings when a positive triangle strip can be
/// certified. Every triangle is checked: the
/// internal oriented edges cancel and the remaining boundary is exactly the
/// original outer ring and hole, so positive triangles cover the validated
/// material once. An incompatible pairing declines this optimization.
pub fn triangulatePaired(
    comptime tolerance: f64,
    allocator: std.mem.Allocator,
    points: []const Point,
    outer_len: usize,
    hole_lens: []const usize,
) Error!?[][3]u32 {
    if (hole_lens.len != 1) return null;
    var work: usize = max_work;
    const loops = try validatedLoops(tolerance, allocator, points, outer_len, hole_lens, &work);
    defer allocator.free(loops);
    const outer = loops[0];
    const hole = loops[1];
    const scale = @max(outer.bounds.max[0] - outer.bounds.min[0], outer.bounds.max[1] - outer.bounds.min[1]);
    if (!std.math.isFinite(scale)) return error.InvalidPolygon;
    try spend(&work, hole.len);
    const anchor = points[outer.id(0)];
    var nearest: usize = 0;
    var best = std.math.inf(f64);
    for (0..hole.len) |i| {
        const d = distanceSquared(anchor, points[hole.id(i)]);
        if (!std.math.isFinite(d)) return error.InvalidPolygon;
        if (closer(d, best, scale)) {
            nearest = i;
            best = d;
        }
    }
    const triangle_count = std.math.add(usize, outer.len, hole.len) catch return error.MeshTooLarge;
    const triangles = try allocator.alloc([3]u32, triangle_count);
    errdefer allocator.free(triangles);
    if (outer.len == hole.len) {
        try spendProduct(&work, outer.len, 2);
        var direct = true;
        for (0..outer.len) |i| {
            const o = outer.id(i);
            const onext = outer.id((i + 1) % outer.len);
            // `hole.id` is clockwise; reverse it to advance both strips CCW.
            const h = hole.id(backwardIndex(nearest, i, hole.len));
            const hnext = hole.id(backwardIndex(nearest, i + 1, hole.len));
            if (!reliablyPositive(tolerance, points[o], points[onext], points[hnext], scale) or
                !reliablyPositive(tolerance, points[o], points[hnext], points[h], scale))
            {
                direct = false;
                break;
            }
            triangles[2 * i] = .{ o, onext, hnext };
            triangles[2 * i + 1] = .{ o, hnext, h };
        }
        if (direct) return triangles;
    }

    // The two rings can be sampled at different rates. Advance whichever
    // positive triangle leaves the shorter diagonal; every oriented interior
    // edge still cancels and the remaining edges are exactly the two loops.
    // If this greedy frontier cannot certify a complete strip, decline it.
    try spendProduct(&work, triangle_count, 4);
    var oi: usize = 0;
    var hi: usize = 0;
    var ti: usize = 0;
    while (oi < outer.len or hi < hole.len) : (ti += 1) {
        const o = outer.id(oi % outer.len);
        const h = hole.id(backwardIndex(nearest, hi, hole.len));
        const onext = outer.id((oi + 1) % outer.len);
        const hnext = hole.id(backwardIndex(nearest, hi + 1, hole.len));
        const outer_ok = oi < outer.len and reliablyPositive(tolerance, points[o], points[onext], points[h], scale);
        const hole_ok = hi < hole.len and reliablyPositive(tolerance, points[o], points[hnext], points[h], scale);
        if (!outer_ok and !hole_ok) {
            allocator.free(triangles);
            return null;
        }
        const advance_outer = if (!hole_ok) true else if (!outer_ok) false else choose: {
            const outer_diagonal = distanceSquared(points[onext], points[h]);
            const hole_diagonal = distanceSquared(points[o], points[hnext]);
            if (!std.math.isFinite(outer_diagonal) or !std.math.isFinite(hole_diagonal)) return error.InvalidPolygon;
            break :choose !closer(hole_diagonal, outer_diagonal, scale);
        };
        if (advance_outer) {
            triangles[ti] = .{ o, onext, h };
            oi += 1;
        } else {
            triangles[ti] = .{ o, hnext, h };
            hi += 1;
        }
    }
    return triangles;
}

/// Returns a newly allocated bridge ring, or an explicit error for invalid or
/// ambiguous topology and excessive work. Original indices and equal-distance
/// iteration order are retained, including the extrusion's stable tie rule.
/// The caller supplies the same orientation tolerance used by its ear clipper.
pub fn build(comptime tolerance: f64, allocator: std.mem.Allocator, points: []const Point, outer_len: usize, hole_lens: []const usize) Error![]u32 {
    return buildPolicy(false, false, false, tolerance, allocator, points, outer_len, hole_lens, null);
}

/// Producer only: strict nearest-distance HEAD ring, with original iteration
/// order. Domain validation and work caps still apply, but conservative bridge
/// visibility is diagnostic here. The caller MUST prove the complete source,
/// output domain and shell before publishing triangles generated from this ring.
/// `diverged` records a bridge decision differing from build(), not acceptance.
pub fn buildUnvalidatedReference(comptime tolerance: f64, allocator: std.mem.Allocator, points: []const Point, outer_len: usize, hole_lens: []const usize, diverged: ?*bool) Error![]u32 {
    if (diverged) |out| out.* = false;
    return buildPolicy(true, false, false, tolerance, allocator, points, outer_len, hole_lens, diverged);
}

/// Mapping's historical bridge compares Euclidean distances. Rounded square
/// roots may tie when squared distances differ; preserve that scan tie policy.
/// Validate the domain and retain that historical bridge when visible. If it is
/// obstructed, use the same bounded visible-bridge search as the ordinary builder.
pub fn buildMapping(comptime tolerance: f64, allocator: std.mem.Allocator, points: []const Point, outer_len: usize, hole_lens: []const usize) Error![]u32 {
    return buildPolicy(true, true, true, tolerance, allocator, points, outer_len, hole_lens, null);
}

/// Whether the search must run out of work, whichever hole each step joins.
/// Exact for holes of one size, so a face with too many costs nothing here.
fn exceedsWork(outer_len: usize, hole_lens: []const usize) bool {
    const least = std.mem.min(usize, hole_lens);
    var ring = outer_len;
    var work: usize = 0;
    for (0..hole_lens.len) |joined| {
        work +|= ring *| (hole_lens.len - joined) *| least;
        ring +|= least + 2;
    }
    return work > max_work;
}

fn buildPolicy(comptime reference: bool, comptime reference_euclidean: bool, comptime require_reference_visibility: bool, comptime tolerance: f64, allocator: std.mem.Allocator, points: []const Point, outer_len: usize, hole_lens: []const usize, diverged: ?*bool) Error![]u32 {
    const cap = std.math.add(usize, points.len, std.math.mul(usize, hole_lens.len, 2) catch return error.MeshTooLarge) catch return error.MeshTooLarge;
    if (cap > std.math.maxInt(u32) or (hole_lens.len != 0 and exceedsWork(outer_len, hole_lens))) return error.MeshTooLarge;
    var work: usize = max_work;
    const loops = try validatedLoops(tolerance, allocator, points, outer_len, hole_lens, &work);
    defer allocator.free(loops);
    const scale = @max(loops[0].bounds.max[0] - loops[0].bounds.min[0], loops[0].bounds.max[1] - loops[0].bounds.min[1]);
    if (!std.math.isFinite(scale)) return error.InvalidPolygon;

    var ring: std.ArrayListUnmanaged(u32) = .empty;
    errdefer ring.deinit(allocator);
    try ring.ensureTotalCapacity(allocator, cap);
    for (0..outer_len) |i| ring.appendAssumeCapacity(loops[0].id(i));
    var pending: std.ArrayListUnmanaged(usize) = .empty;
    defer pending.deinit(allocator);
    for (1..loops.len) |i| try pending.append(allocator, i);
    var bridges: std.ArrayListUnmanaged([2]u32) = .empty;
    defer bridges.deinit(allocator);

    while (pending.items.len > 0) {
        var remaining: usize = 0;
        for (pending.items) |i| remaining = std.math.add(usize, remaining, loops[i].len) catch return error.MeshTooLarge;
        try spendProduct(&work, ring.items.len, remaining);
        var nearest: ?Choice = null;
        var stable: ?Choice = null;
        for (pending.items, 0..) |index, hi| {
            const hole = loops[index];
            for (ring.items, 0..) |a, ri| {
                for (0..hole.len) |hj| {
                    const b = hole.id(hj);
                    const d = distanceSquared(points[a], points[b]);
                    if (!std.math.isFinite(d)) return error.InvalidPolygon;
                    if (reference and diverged != null) {
                        // Same scan, no second ring or repeated nearest search.
                        if (stable == null or closer(d, stable.?.distance, scale)) stable = .{ .hole = hi, .ring_vertex = ri, .hole_vertex = hj, .distance = d };
                    }
                    const nearest_distance = if (reference and reference_euclidean) @sqrt(d) else d;
                    if (nearest == null or (if (reference) nearest_distance < nearest.?.distance else closer(d, nearest.?.distance, scale))) nearest = .{ .hole = hi, .ring_vertex = ri, .hole_vertex = hj, .distance = nearest_distance };
                }
            }
        }
        var choice = nearest orelse return error.InvalidPolygon;
        if (reference and diverged != null and (choice.hole != stable.?.hole or choice.ring_vertex != stable.?.ring_vertex or choice.hole_vertex != stable.?.hole_vertex)) diverged.?.* = true;
        // Mapping retains a visible reference bridge. An obstructed attachment
        // uses the ordinary search below; the unvalidated producer only records it.
        // Preserve visibility's shared work-budget charges even when the caller
        // does not request the diagnostic divergence flag.
        const is_visible = try visible(require_reference_visibility, tolerance, points, loops, bridges.items, ring.items, choice.ring_vertex, loops[pending.items[choice.hole]].id(choice.hole_vertex), &work);
        if (reference and diverged != null and !is_visible) diverged.?.* = true;
        if ((!reference or require_reference_visibility) and !is_visible) {
            try spendProduct(&work, ring.items.len, remaining);
            var best: ?Choice = null;
            for (pending.items, 0..) |index, hi| {
                const hole = loops[index];
                for (ring.items, 0..) |a, ri| {
                    for (0..hole.len) |hj| {
                        const b = hole.id(hj);
                        const d = distanceSquared(points[a], points[b]);
                        if (best != null and !closer(d, best.?.distance, scale)) continue;
                        if (try visible(false, tolerance, points, loops, bridges.items, ring.items, ri, b, &work)) best = .{ .hole = hi, .ring_vertex = ri, .hole_vertex = hj, .distance = d };
                    }
                }
            }
            choice = best orelse return error.InvalidPolygon;
        }
        const hole = loops[pending.items[choice.hole]];
        const ring_id = ring.items[choice.ring_vertex];
        const hole_id = hole.id(choice.hole_vertex);
        try bridges.append(allocator, .{ ring_id, hole_id });
        var spliced: std.ArrayListUnmanaged(u32) = .empty;
        errdefer spliced.deinit(allocator);
        try spliced.ensureTotalCapacity(allocator, cap);
        try spliced.appendSlice(allocator, ring.items[0 .. choice.ring_vertex + 1]);
        for (0..hole.len) |i| try spliced.append(allocator, hole.id((choice.hole_vertex + i) % hole.len));
        try spliced.appendSlice(allocator, &.{ hole_id, ring_id });
        try spliced.appendSlice(allocator, ring.items[choice.ring_vertex + 1 ..]);
        ring.deinit(allocator);
        ring = spliced;
        _ = pending.orderedRemove(choice.hole);
    }
    return ring.toOwnedSlice(allocator);
}

test "paired strip preserves material with either ring winding" {
    const a = std.testing.allocator;
    const outer = [_]Point{ .{ -5, -5 }, .{ 5, -5 }, .{ 5, 5 }, .{ -5, 5 } };
    const hole = [_]Point{ .{ -2, -2 }, .{ 2, -2 }, .{ 2, 2 }, .{ -2, 2 } };
    for (0..4) |outer_start| for (0..4) |hole_start| for ([_]bool{ false, true }) |outer_reverse| for ([_]bool{ false, true }) |hole_reverse| {
        var points: [8]Point = undefined;
        for (0..4) |i| {
            const oi = if (outer_reverse) (outer_start + 4 - i) % 4 else (outer_start + i) % 4;
            const hi = if (hole_reverse) (hole_start + 4 - i) % 4 else (hole_start + i) % 4;
            points[i] = outer[oi];
            points[4 + i] = hole[hi];
        }
        const tris = (try triangulatePaired(1e-18, a, &points, 4, &.{4})) orelse return error.TestUnexpectedResult;
        defer a.free(tris);
        try std.testing.expectEqual(@as(usize, 8), tris.len);
        var sum: f64 = 0;
        for (tris) |tri| {
            const turn = orient(points[tri[0]], points[tri[1]], points[tri[2]]);
            try std.testing.expect(turn > 0);
            sum += turn * 0.5;
        }
        try std.testing.expectApproxEqAbs(@as(f64, 84), sum, 1e-10);
    };
}
