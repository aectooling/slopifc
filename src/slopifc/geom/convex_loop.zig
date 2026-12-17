//! Linear-time validation for convex polygon rings with redundant edge samples.
const std = @import("std");

const Point2 = [2]f64;
const epsilon = 1e-10;

fn upperHalf(edge: Point2) bool {
    return edge[1] > 0 or (edge[1] == 0 and edge[0] >= 0);
}

/// Return winding (true = clockwise) for a simple weakly convex ring.
/// Collinear forward edges are allowed; repeated points and backtracking are
/// rejected. Consistent local turns are insufficient for simplicity (stars also
/// have them), so edge directions must make exactly one complete revolution.
pub fn weakConvexWinding(points: []const Point2) ?bool {
    if (points.len < 3) return null;
    var clockwise: ?bool = null;
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        const c = points[(i + 2) % points.len];
        const first: Point2 = .{ b[0] - a[0], b[1] - a[1] };
        const second: Point2 = .{ c[0] - b[0], c[1] - b[1] };
        if (!std.math.isFinite(first[0]) or !std.math.isFinite(first[1]) or
            !std.math.isFinite(second[0]) or !std.math.isFinite(second[1])) return null;
        if (first[0] == 0 and first[1] == 0) return null;
        const turn = first[0] * second[1] - first[1] * second[0];
        if (!std.math.isFinite(turn)) return null;
        if (@abs(turn) <= epsilon) {
            const forward = first[0] * second[0] + first[1] * second[1];
            if (!std.math.isFinite(forward) or forward <= 0) return null;
            continue;
        }
        const cw = turn < 0;
        if (clockwise) |previous| {
            if (previous != cw) return null;
        } else clockwise = cw;
    }
    const cw = clockwise orelse return null;
    var wraps: usize = 0;
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        const c = points[(i + 2) % points.len];
        const first: Point2 = .{ b[0] - a[0], b[1] - a[1] };
        const second: Point2 = .{ c[0] - b[0], c[1] - b[1] };
        if (upperHalf(first) != upperHalf(second) and upperHalf(second) != cw) {
            wraps += 1;
            if (wraps > 1) return null;
        }
    }
    return if (wraps == 1) cw else null;
}
