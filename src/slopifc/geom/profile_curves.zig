//! Detect circular-arc runs in a closed profile loop for STEP cylindrical faces.
//! Re-fits circles from sampled arc points (see `mapping.zig` arc sampling).

const std = @import("std");
const taxonomy = @import("taxonomy.zig");
const vec = @import("vec.zig");

pub const Point3 = taxonomy.Point3;
pub const Vec3 = taxonomy.Vec3;

pub const Line = struct { a: Point3, b: Point3 };

/// Arc from `a` to `b` on the circle; increasing angle around `axis` (RH rule).
/// Full circle: `a` and `b` equal.
pub const Arc = struct {
    a: Point3,
    b: Point3,
    center: Point3,
    axis: Vec3,
    radius: f64,
};

pub const ProfileEdge = union(enum) {
    line: Line,
    arc: Arc,
};

const epsilon = 1e-10;
const fit_tolerance = 1e-4;
/// Minimum run length before a circle fit is trusted over coincidence.
const min_arc_points = 4;
/// Rejects polygon corners that are concyclic but not arc sampling.
const max_step_angle = 0.3;

/// Decompose a closed loop into ordered edges: a maximal run of
/// >= `min_arc_points` consecutive points that fit one circle (consistent
/// radius, coplanar, monotonically increasing sweep angle) becomes a single
/// `arc` edge; everything else becomes `line` edges between consecutive
/// points. Returns `null` for a degenerate loop (fewer than 3 points).
pub fn buildProfileEdges(allocator: std.mem.Allocator, loop: []const Point3) !?[]ProfileEdge {
    const n = loop.len;
    if (n < 3) return null;

    var edges: std.ArrayListUnmanaged(ProfileEdge) = .empty;
    errdefer edges.deinit(allocator);

    var i: usize = 0;
    var edges_consumed: usize = 0;
    while (edges_consumed < n) {
        if (fitArcRun(loop, i, n - edges_consumed)) |run| {
            const end_idx = (i + run.len - 1) % n;
            const b = if (run.closed) loop[i] else loop[end_idx];
            try edges.append(allocator, .{ .arc = .{
                .a = loop[i],
                .b = b,
                .center = run.center,
                .axis = run.axis,
                .radius = run.radius,
            } });
            if (run.closed) {
                edges_consumed = n;
                break;
            }
            edges_consumed += run.len - 1;
            i = end_idx;
        } else {
            const j = (i + 1) % n;
            try edges.append(allocator, .{ .line = .{ .a = loop[i], .b = loop[j] } });
            edges_consumed += 1;
            i = j;
        }
    }
    return try edges.toOwnedSlice(allocator);
}

const ArcRun = struct { len: usize, closed: bool, center: Point3, axis: Vec3, radius: f64 };

/// Try to fit a maximal circular-arc run starting at loop point `start`
/// (wrapping around `loop.len`), without traversing consumed edges. Returns
/// `null` when the run cannot reach `min_arc_points`.
fn fitArcRun(loop: []const Point3, start: usize, remaining_edges: usize) ?ArcRun {
    const n = loop.len;
    if (remaining_edges < min_arc_points - 1) return null;
    const p0 = loop[start];
    const p1 = loop[(start + 1) % n];
    const p2 = loop[(start + 2) % n];
    const fit = circumcenter3(p0, p1, p2) orelse return null;

    const ref_x = vec.normalize(vec.sub(p0, fit.center)) orelse return null;
    const ref_y = vec.cross(fit.axis, ref_x);

    // p0 at angle 0; validate seed steps with the same criteria as extensions.
    var total_angle: f64 = 0;
    total_angle = stepForward(total_angle, angleOf(p1, fit.center, ref_x, ref_y)) orelse return null;
    total_angle = stepForward(total_angle, angleOf(p2, fit.center, ref_x, ref_y)) orelse return null;

    var len: usize = 3;
    const max_points = @min(n, remaining_edges + 1);
    while (len < max_points) {
        const idx = (start + len) % n;
        const p = loop[idx];
        if (!onCircle(p, fit.center, fit.axis, fit.radius)) break;
        const raw = angleOf(p, fit.center, ref_x, ref_y);
        total_angle = stepForward(total_angle, raw) orelse break;
        len += 1;
    }

    // Full-loop fit: closed only if the closing step onto p0 is forward.
    var closed = false;
    if (remaining_edges == n and len == n and onCircle(p0, fit.center, fit.axis, fit.radius)) {
        const raw = angleOf(p0, fit.center, ref_x, ref_y);
        if (stepForward(total_angle, raw)) |_| closed = true;
    }

    if (len < min_arc_points) return null;
    return .{ .len = len, .closed = closed, .center = fit.center, .axis = fit.axis, .radius = fit.radius };
}

fn onCircle(p: Point3, center: Point3, axis: Vec3, radius: f64) bool {
    const v = vec.sub(p, center);
    if (@abs(vec.dot(v, axis)) > fit_tolerance) return false;
    return @abs(vec.distance(p, center) - radius) <= fit_tolerance;
}

fn angleOf(p: Point3, center: Point3, ref_x: Vec3, ref_y: Vec3) f64 {
    const v = vec.sub(p, center);
    return std.math.atan2(vec.dot(v, ref_y), vec.dot(v, ref_x));
}

/// Unwrap `raw` forward past `total`; reject backward or oversized steps.
fn stepForward(total: f64, raw: f64) ?f64 {
    var a = raw;
    while (a < total + fit_tolerance) a += std.math.tau;
    const step = a - total;
    if (step > max_step_angle) return null;
    return a;
}

/// Circumcenter of 3 (non-collinear) points, plus the plane's unit normal
/// and the circle's radius. Standard vector formula:
/// `center = p0 + (|b|^2 (a x b) x a + |a|^2 b x (a x b)) / (2 |a x b|^2)`
/// with `a = p1 - p0`, `b = p2 - p0`.
fn circumcenter3(p0: Point3, p1: Point3, p2: Point3) ?struct { center: Point3, axis: Vec3, radius: f64 } {
    const a = vec.sub(p1, p0);
    const b = vec.sub(p2, p0);
    const cross_ab = vec.cross(a, b);
    const cross_ab_sq = vec.dot(cross_ab, cross_ab);
    if (cross_ab_sq <= epsilon * epsilon) return null; // collinear (or coincident) points
    const denom = 2.0 * cross_ab_sq;
    const term1 = vec.scale(vec.cross(cross_ab, a), vec.dot(b, b));
    const term2 = vec.scale(vec.cross(b, cross_ab), vec.dot(a, a));
    const offset = vec.scale(vec.add(term1, term2), 1.0 / denom);
    const center = vec.add(p0, offset);
    const axis = vec.normalize(cross_ab) orelse return null;
    const radius = vec.distance(center, p0);
    if (!std.math.isFinite(radius) or radius <= epsilon) return null;
    return .{ .center = center, .axis = axis, .radius = radius };
}
