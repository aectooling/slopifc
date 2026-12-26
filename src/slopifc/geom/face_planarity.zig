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

const Plane = struct {
    anchor: V,
    normal: V,
    noise: f64,

    fn init(a: V, b: V, c: V) ?Plane {
        const u = vec.sub(b, a);
        const v = vec.sub(c, a);
        const cross = vec.cross(u, v);
        const area = vec.length(cross);
        const size = @max(magnitude(a), magnitude(b), magnitude(c), magnitude(u), magnitude(v));
        const extent = @max(vec.dot(u, u), vec.dot(v, v));
        if (!std.math.isFinite(area) or area <= eps * extent) return null;
        return .{ .anchor = a, .normal = vec.scale(cross, 1 / area), .noise = eps * size * @max(1, extent / area) };
    }

    fn distance(self: Plane, p: V) f64 {
        const d = @abs(vec.dot(vec.sub(p, self.anchor), self.normal));
        return if (std.math.isFinite(d) and d > @max(self.noise, eps * magnitude(p))) d else 0;
    }
};

/// The largest lift of one corner off the triangle of the other three. Sort
/// the four points so reversing the ring cannot change rounding at a threshold.
pub fn quad(points: *const [4]V) f64 {
    // Common axis-aligned walls and slabs need no plane construction.
    for (0..3) |k| if (points[0][k] == points[1][k] and points[0][k] == points[2][k] and points[0][k] == points[3][k]) return 0;
    var p = points.*;
    for (1..4) |i| {
        var j = i;
        while (j > 0 and before(p[j], p[j - 1])) : (j -= 1) std.mem.swap(V, &p[j], &p[j - 1]);
    }
    var max: f64 = 0;
    for (0..4) |i| {
        const plane = Plane.init(p[(i + 1) % 4], p[(i + 2) % 4], p[(i + 3) % 4]) orelse continue;
        max = @max(max, plane.distance(p[i]));
    }
    return max;
}

/// Choose three well-separated outer corners in linear time. The holes must
/// lie on the same plane, even if each hole is itself perfectly flat.
pub fn deviation(outer: []const V, holes: []const []const V) f64 {
    if (outer.len < 3 or (outer.len == 3 and holes.len == 0)) return 0;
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
    const plane = Plane.init(a, b, c) orelse return 0;
    var max: f64 = 0;
    for (outer) |p| max = @max(max, plane.distance(p));
    for (holes) |hole| for (hole) |p| {
        max = @max(max, plane.distance(p));
    };
    return max;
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
    return before(if (before(p[0], p[2])) p[0] else p[2], if (before(p[1], p[3])) p[1] else p[3]);
}

test "translated quad chooses the shorter diagonal just outside the tie tolerance (#278)" {
    // At this offset the squared-length allowance is about 4.52e-12.
    // The first diagonal includes the least corner, but is slightly longer.
    for ([_]f64{ 1e-12, 2e-12 }, [_]bool{ true, false }) |shift, tie| {
        const points = [4]V{
            .{ 100, 200, 300.01 },             .{ 101.5, 200, 300 },
            .{ 101.5 + shift, 201.5, 300.01 }, .{ 100, 201.5, 300 },
        };
        try std.testing.expect(quad(&points) > 0);
        for (0..4) |start| for ([_]usize{ 1, 3 }) |step| {
            var ring: [4]V = undefined;
            for (&ring, 0..) |*p, i| p.* = points[(start + i * step) % 4];
            try std.testing.expectEqual(tie == (start % 2 == 0), prefer02(&ring));
        };
    }
}
