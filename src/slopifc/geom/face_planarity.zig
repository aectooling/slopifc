//! Planarity of the authored corners, before welding or binary32 storage.
//! All lengths here are in project units. No fitting iterations or all-pairs
//! searches: a constant number of passes over the corners of a face.
const std = @import("std");
const vec = @import("vec.zig");
const V = vec.Vec3;
const eps = 32 * std.math.floatEps(f64);

fn before(a: V, b: V) bool {
    for (a, b) |x, y| if (x != y) return x < y;
    return false;
}

fn magnitude(p: V) f64 {
    return @max(@abs(p[0]), @abs(p[1]), @abs(p[2]));
}

/// Keep both maxima through mesh caching. A less precise face can have
/// the largest measured lift while another proves the precision was exceeded.
pub const Deviation = struct {
    maximum: f64 = 0,
    lower_bound: f64 = 0,

    pub fn merge(self: *Deviation, other: Deviation) void {
        self.maximum = @max(self.maximum, other.maximum);
        self.lower_bound = @max(self.lower_bound, other.lower_bound);
    }
};

const Plane = struct {
    anchor: V,
    normal: V,
    noise: f64,
    roundoff: f64,
    area: f64,

    // Only coordinate errors along the normal affect the lift to first
    // order. A distant X origin alone must not relax a Z height check.
    fn projectedScale(n: V, p: V) f64 {
        return @abs(n[0] * p[0]) + @abs(n[1] * p[1]) + @abs(n[2] * p[2]);
    }

    fn init(a: V, b: V, c: V) ?Plane {
        const u = vec.sub(b, a);
        const v = vec.sub(c, a);
        const cross = vec.cross(u, v);
        const area = vec.length(cross);
        const size = @max(magnitude(a), magnitude(b), magnitude(c), magnitude(u), magnitude(v));
        const extent = @max(vec.dot(u, u), vec.dot(v, v));
        if (!std.math.isFinite(area) or area <= eps * extent) return null;
        const normal = vec.scale(cross, 1 / area);
        const condition = @max(1, extent / area);
        const projected = @max(projectedScale(normal, a), projectedScale(normal, b), projectedScale(normal, c));
        return .{
            .anchor = a,
            .normal = normal,
            .area = area,
            .noise = eps * size * condition,
            .roundoff = 4 * std.math.floatEps(f64) * projected * condition,
        };
    }

    fn measure(self: Plane, p: V, result: *Deviation) void {
        const d = @abs(vec.dot(vec.sub(p, self.anchor), self.normal));
        if (!std.math.isFinite(d) or d <= @max(self.noise, eps * magnitude(p))) return;
        const rounding = @max(self.roundoff, 4 * std.math.floatEps(f64) * projectedScale(self.normal, p));
        result.merge(.{ .maximum = d, .lower_bound = d - rounding });
    }
};

/// The largest lift of one corner off the triangle of the other three. Sort
/// the four points so reversing the ring cannot change rounding at a threshold.
pub fn quad(points: *const [4]V) Deviation {
    // Common axis-aligned walls and slabs need no plane construction.
    for (0..3) |k| if (points[0][k] == points[1][k] and points[0][k] == points[2][k] and points[0][k] == points[3][k]) return .{};
    var p = points.*;
    for (1..4) |i| {
        var j = i;
        while (j > 0 and before(p[j], p[j - 1])) : (j -= 1) std.mem.swap(V, &p[j], &p[j - 1]);
    }
    var result: Deviation = .{};
    var cap: Deviation = .{ .maximum = std.math.inf(f64), .lower_bound = std.math.inf(f64) };
    for (0..4) |i| {
        const plane = Plane.init(p[(i + 1) % 4], p[(i + 2) % 4], p[(i + 3) % 4]) orelse continue;
        var lift: Deviation = .{};
        plane.measure(p[i], &lift);
        if (lift.maximum == 0) continue;
        // A triple within precision of a line cannot establish a plane at
        // that precision. The plane through its longest edge and the fourth
        // corner contains the whole quad within the triple's shortest altitude.
        // This bounds the whole quad, including lifts of other corners.
        // Bound both the reported value (also for mixed solids) and the
        // proof. Rounding along this altitude differs from plane-normal noise.
        const a = plane.anchor;
        const b = p[(i + 2) % 4];
        const c = p[(i + 3) % 4];
        const edges = [_]V{ vec.sub(b, a), vec.sub(c, a), vec.sub(b, c) };
        var longest = edges[0];
        for (edges[1..]) |edge| {
            if (vec.dot(edge, edge) > vec.dot(longest, longest)) longest = edge;
        }
        const length = vec.length(longest);
        const altitude = plane.area / length;
        if (altitude < cap.maximum) {
            const n = vec.cross(plane.normal, vec.scale(longest, 1 / length));
            const scale = @max(Plane.projectedScale(n, a), Plane.projectedScale(n, b), Plane.projectedScale(n, c));
            cap.maximum = altitude;
            cap.lower_bound = @max(0, altitude - 4 * std.math.floatEps(f64) * scale);
        }
        result.merge(lift);
    }
    return .{
        .maximum = @min(result.maximum, cap.maximum),
        .lower_bound = @min(result.lower_bound, cap.lower_bound),
    };
}

/// Choose three well-separated outer corners in linear time. The holes must
/// lie on the same plane, even if each hole is itself perfectly flat.
pub fn deviation(outer: []const V, holes: []const []const V) Deviation {
    if (outer.len < 3 or (outer.len == 3 and holes.len == 0)) return .{};
    if (outer.len == 4 and holes.len == 0) return quad(outer[0..4]);
    var a = outer[0];
    for (outer[1..]) |p| if (before(p, a)) {
        a = p;
    };
    var b = a;
    var farthest: f64 = 0;
    for (outer) |p| {
        const v = vec.sub(p, a);
        const d = vec.dot(v, v);
        if (d > farthest or (d == farthest and before(p, b))) {
            b = p;
            farthest = d;
        }
    }
    var c = a;
    var largest: f64 = 0;
    for (outer) |p| {
        const v = vec.cross(vec.sub(b, a), vec.sub(p, a));
        const area = vec.dot(v, v);
        if (area > largest or (area == largest and before(p, c))) {
            c = p;
            largest = area;
        }
    }
    const plane = Plane.init(a, b, c) orelse return .{};
    var result: Deviation = .{};
    for (outer) |p| plane.measure(p, &result);
    for (holes) |hole| for (hole) |p| plane.measure(p, &result);
    return result;
}

/// In a numerical tie use the diagonal containing the lexicographically first
/// corner, independent of enumeration, winding and point IDs. A long translation
/// can round coordinates before we subtract them to get the diagonal.
pub fn prefer02(p: *const [4]V) bool {
    const a = vec.sub(p[0], p[2]);
    const b = vec.sub(p[1], p[3]);
    const x = vec.dot(a, a);
    const y = vec.dot(b, b);
    const length = @sqrt(@max(x, y));
    const scale = @max(length, magnitude(p[0]), magnitude(p[1]), magnitude(p[2]), magnitude(p[3]));
    if (@abs(x - y) > eps * scale * length) return x < y;
    // Compare all remaining corners with one minimum per axis. Pairwise
    // approximate equality isn't transitive and would depend on ring order.
    var candidates: [4]bool = @splat(true);
    for (0..3) |axis| {
        var minimum = std.math.inf(f64);
        var axis_scale = length;
        for (p, candidates) |point, keep| {
            if (keep) minimum = @min(minimum, point[axis]);
            axis_scale = @max(axis_scale, @abs(point[axis]));
        }
        for (p, &candidates) |point, *keep| {
            if (point[axis] - minimum > eps * axis_scale) keep.* = false;
        }
    }
    var first: ?usize = null;
    for (candidates, 0..) |keep, i| {
        if (keep and (first == null or before(p[i], p[first.?]))) first = i;
    }
    return first.? % 2 == 0;
}

test "translated quad chooses the shorter diagonal just outside the tie tolerance (#278)" {
    // At this offset the squared-length allowance is about 4.52e-12.
    // The first diagonal includes the least corner, but is slightly longer.
    for ([_]f64{ 1e-12, 2e-12 }, [_]bool{ true, false }) |shift, tie| {
        const points = [4]V{
            .{ 100, 200, 300.01 },             .{ 101.5, 200, 300 },
            .{ 101.5 + shift, 201.5, 300.01 }, .{ 100, 201.5, 300 },
        };
        try std.testing.expect(quad(&points).maximum > 0);
        for (0..4) |start| for ([_]usize{ 1, 3 }) |step| {
            var ring: [4]V = undefined;
            for (&ring, 0..) |*p, i| p.* = points[(start + i * step) % 4];
            try std.testing.expectEqual(tie == (start % 2 == 0), prefer02(&ring));
        };
    }
}

test "a nearly subdivided edge cannot prove a fold greater than its offset" {
    const p = [4]V{
        .{ 0, 0, 0 }, .{ 0.5, 0, 1e-9 }, .{ 1, 0, 0 }, .{ 0, 1, 0 },
    };
    for (0..4) |start| for ([_]usize{ 1, 3 }) |step| {
        var ring: [4]V = undefined;
        for (&ring, 0..) |*point, i| point.* = p[(start + step * i) % 4];
        const lift = quad(&ring);
        // The three near-collinear corners define a vertical plane.
        try std.testing.expect(lift.maximum >= 1e-9 and lift.maximum < 1e-8);
        try std.testing.expect(lift.lower_bound > 1e-10 and lift.lower_bound < 1e-8);
    };
}

test "a slanted quad still detects a resolved displacement on a narrow edge" {
    const ring = [4]V{
        .{ 0, 0, 0 }, .{ 0.5, -0.001, 0.5001 }, .{ 1, 0, 1 }, .{ 0, 1, 0 },
    };
    try std.testing.expect(quad(&ring).lower_bound > 1e-5);
}

test "a rounded altitude at precision cannot mask a resolved warp on another face" {
    const points = [4]V{
        .{ 0, 0, 100 }, .{ 0.5, 0, 100.00001 }, .{ 1, 0, 100 }, .{ 0, 1, 100 },
    };
    var result = quad(&points);
    try std.testing.expectApproxEqAbs(1e-5, result.maximum, 1e-13);
    try std.testing.expect(result.lower_bound <= 1e-5);
    result.merge(.{ .maximum = 0.002, .lower_bound = 0.00199 });
    try std.testing.expectEqual(@as(f64, 0.002), result.maximum);
}
