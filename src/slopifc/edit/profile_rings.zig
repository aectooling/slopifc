//! Topology checks for polyline profiles: one outer ring and zero or more
//! voids, all in the profile's local XY plane. Every check runs before a
//! builder stages anything, so a refusal leaves the model unchanged.
const std = @import("std");
const wasm_sort = @import("../wasm_sort.zig");
const hole_separation_limits = @import("../geom/hole_separation_limits.zig");

pub const Point = [2]f64;

/// Rings, their edges and their neighbours must stay at least this far
/// apart: 1 mm, converted to project length units, or 1e-4 times the largest
/// absolute outer-ring coordinate, whichever is larger. The absolute floor is
/// 100 times the bootstrap context precision (1e-5 m), so IfcOpenShell does
/// not fuse distinct rings. The relative term covers the reader's hole
/// separation check, which allows 1024 binary32 rounding steps (about 6.1e-5
/// times the coordinate magnitude) in the profile's own frame. Placements far
/// from the origin add rounding the builder cannot see.
pub const min_separation_metres: f64 = 0.001;
pub const min_separation_ratio: f64 = 1e-4;
/// The reader's hole-aware extrusion refuses more points than this.
pub const max_points: usize = 100_000;
/// Bound on candidate edge pairs examined per profile. Profiles beyond it
/// return `ProfileTooComplex` rather than spending quadratic time. A sweep
/// along the profile's longer extent still pairs long parallel edges, so a
/// valid comb or louvre with a few thousand long teeth along that extent
/// refuses.
pub const max_comparisons: usize = 4_000_000;
/// Points of a profile with voids. The reader checks hole separation with a
/// sweep along a world axis chosen after placement, with a tolerance that
/// grows with the distance from the world origin, and refuses a profile once
/// it has compared `hole_separation_limits.max_comparisons` edge pairs. Which
/// pairs it compares depends on the placement, so only a profile whose every
/// edge pair fits under that bound prepares for any placement: n(n - 1) / 2
/// pairs for n points. The same bound limits the containment passes below to
/// O(n^2) point and box tests.
pub const max_voided_points: usize = voidedPoints(hole_separation_limits.max_comparisons);

fn voidedPoints(comptime pairs: usize) usize {
    const n: usize = (1 + @as(usize, std.math.sqrt(1 + 8 * pairs))) / 2;
    std.debug.assert(n * (n - 1) / 2 <= pairs and (n + 1) * n / 2 > pairs);
    return n;
}

comptime {
    std.debug.assert(max_voided_points == 1414);
    std.debug.assert(max_voided_points * max_voided_points <= max_comparisons);
}

/// Largest absolute ring coordinate: the binary32 range, beyond which the
/// reader cannot render a profile. Within it every difference, product and
/// sum of up to `max_points` products in the predicates below stays finite.
pub const max_coordinate: f64 = std.math.floatMax(f32);

/// A ring without its optional closing point. A trailing point exactly equal
/// to the first closes the ring explicitly and is ignored.
pub fn open(points: []const Point) []const Point {
    if (points.len > 1 and eql(points[0], points[points.len - 1])) return points[0 .. points.len - 1];
    return points;
}

fn eql(a: Point, b: Point) bool {
    return a[0] == b[0] and a[1] == b[1];
}

/// Twice the signed area, accumulated relative to the first point.
pub fn signedArea2(ring: []const Point) f64 {
    const o = ring[0];
    var sum: f64 = 0;
    for (ring, 0..) |p, i| {
        const q = ring[(i + 1) % ring.len];
        sum += (p[0] - o[0]) * (q[1] - o[1]) - (q[0] - o[0]) * (p[1] - o[1]);
    }
    return sum;
}

/// The separation floor for a profile, in project length units.
pub fn separation(outer: []const Point, metres_per_unit: f64) f64 {
    var magnitude: f64 = 0;
    for (outer) |p| magnitude = @max(magnitude, @abs(p[0]), @abs(p[1]));
    return @max(min_separation_metres / metres_per_unit, min_separation_ratio * magnitude);
}

pub const Error = error{
    OutOfMemory,
    NonFiniteReal,
    ProfileTooComplex,
    ProfileCoordinateOutOfRange,
    DegenerateProfileRing,
    SelfIntersectingProfileRing,
    ProfileVoidIntersectsOuter,
    ProfileVoidOutsideOuter,
    ProfileVoidsIntersect,
};

const Edge = struct { ring: u32, index: u32, low: f64, high: f64 };

/// Validate an outer ring followed by its voids. Rings are open (see `open`).
pub fn validate(a: std.mem.Allocator, rings: []const []const Point, metres_per_unit: f64) Error!void {
    var failed: ?u32 = null;
    return validateRing(a, rings, metres_per_unit, &failed);
}

/// `validate`, also naming the refused ring (0 is the outline) in `failed`.
/// A refusal between two rings names the later one. Profile-wide refusals
/// (`ProfileTooComplex`, `OutOfMemory`) leave it null.
pub fn validateRing(a: std.mem.Allocator, rings: []const []const Point, metres_per_unit: f64, failed: *?u32) Error!void {
    std.debug.assert(rings.len != 0);
    failed.* = null;
    var total: usize = 0;
    for (rings, 0..) |ring, r| {
        for (ring) |p| {
            if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return refuse(failed, r, error.NonFiniteReal);
            if (@abs(p[0]) > max_coordinate or @abs(p[1]) > max_coordinate) return refuse(failed, r, error.ProfileCoordinateOutOfRange);
        }
        total += ring.len;
    }
    if (total > max_points or (rings.len > 1 and total > max_voided_points)) return error.ProfileTooComplex;
    const floor = separation(rings[0], metres_per_unit);

    var low: Point = @splat(std.math.inf(f64));
    var high: Point = @splat(-std.math.inf(f64));
    for (rings, 0..) |ring, r| {
        if (ring.len < 3) return refuse(failed, r, error.DegenerateProfileRing);
        for (ring, 0..) |p, i| {
            // Repeated and nearly repeated consecutive points.
            if (!(distance(p, ring[(i + 1) % ring.len]) >= floor)) return refuse(failed, r, error.DegenerateProfileRing);
            for (0..2) |axis| {
                low[axis] = @min(low[axis], p[axis]);
                high[axis] = @max(high[axis], p[axis]);
            }
        }
    }

    // Sweep the edges along the profile's longer extent and compare each
    // edge with the edges whose intervals come within the floor.
    const axis: usize = if (high[1] - low[1] > high[0] - low[0]) 1 else 0;
    const edges = try a.alloc(Edge, total);
    defer a.free(edges);
    var offset: usize = 0;
    for (rings, 0..) |ring, r| for (ring, 0..) |p, i| {
        const q = ring[(i + 1) % ring.len];
        edges[offset] = .{ .ring = @intCast(r), .index = @intCast(i), .low = @min(p[axis], q[axis]), .high = @max(p[axis], q[axis]) };
        offset += 1;
    };
    wasm_sort.sortUnstable(Edge, edges, {}, struct {
        fn less(_: void, x: Edge, y: Edge) bool {
            return x.low < y.low;
        }
    }.less);
    var comparisons: usize = 0;
    for (edges, 0..) |e, i| {
        for (edges[i + 1 ..]) |f| {
            if (f.low - e.high > floor) break;
            comparisons += 1;
            if (comparisons > max_comparisons) return error.ProfileTooComplex;
            const ring_e = rings[e.ring];
            const ring_f = rings[f.ring];
            if (e.ring == f.ring) {
                const n = ring_e.len;
                // Adjacent edges share a vertex; the area and length rules
                // above bound their folds.
                if ((e.index + 1) % n == f.index or (f.index + 1) % n == e.index) continue;
            }
            const d = segmentDistance(
                ring_e[e.index],
                ring_e[(e.index + 1) % ring_e.len],
                ring_f[f.index],
                ring_f[(f.index + 1) % ring_f.len],
            );
            if (!(d > floor)) {
                const later = @max(e.ring, f.ring);
                if (e.ring == f.ring) return refuse(failed, later, error.SelfIntersectingProfileRing);
                if (e.ring == 0 or f.ring == 0) return refuse(failed, later, error.ProfileVoidIntersectsOuter);
                return refuse(failed, later, error.ProfileVoidsIntersect);
            }
        }
    }

    // Zero or near-zero area: thinner than the floor on average. Rings that
    // reach here are simple, so this covers slivers whose edges are all
    // adjacent, such as collinear or thin triangles.
    for (rings, 0..) |ring, r| {
        var perimeter: f64 = 0;
        for (ring, 0..) |p, i| perimeter += distance(p, ring[(i + 1) % ring.len]);
        const area2 = signedArea2(ring);
        // Unreachable within `max_coordinate`; an infinite area would pass.
        if (!std.math.isFinite(area2) or !std.math.isFinite(perimeter)) return refuse(failed, r, error.ProfileCoordinateOutOfRange);
        if (!(@abs(area2) > floor * perimeter)) return refuse(failed, r, error.DegenerateProfileRing);
    }

    // Rings no longer touch, so one vertex decides containment.
    const voids = rings[1..];
    const Box = struct { low: Point, high: Point };
    const boxes = try a.alloc(Box, voids.len);
    defer a.free(boxes);
    for (voids, boxes, 1..) |ring, *box, r| {
        if (!inside(rings[0], ring[0])) return refuse(failed, r, error.ProfileVoidOutsideOuter);
        box.* = .{ .low = @splat(std.math.inf(f64)), .high = @splat(-std.math.inf(f64)) };
        for (ring) |p| for (0..2) |k| {
            box.low[k] = @min(box.low[k], p[k]);
            box.high[k] = @max(box.high[k], p[k]);
        };
    }
    for (voids, boxes, 0..) |ring, box, i| for (voids, boxes, 0..) |other, other_box, j| {
        if (i == j) continue;
        if (box.low[0] < other_box.low[0] or box.low[1] < other_box.low[1] or
            box.high[0] > other_box.high[0] or box.high[1] > other_box.high[1]) continue;
        if (inside(other, ring[0])) return refuse(failed, @max(i, j) + 1, error.ProfileVoidsIntersect);
    };
}

fn refuse(failed: *?u32, ring: usize, err: Error) Error {
    failed.* = @intCast(ring);
    return err;
}

/// Even-odd point containment. The caller ensures the point is not on the
/// ring.
pub fn inside(ring: []const Point, p: Point) bool {
    var result = false;
    for (ring, 0..) |a, i| {
        const b = ring[(i + 1) % ring.len];
        if ((a[1] > p[1]) != (b[1] > p[1])) {
            const x = a[0] + (p[1] - a[1]) / (b[1] - a[1]) * (b[0] - a[0]);
            if (p[0] < x) result = !result;
        }
    }
    return result;
}

fn distance(a: Point, b: Point) f64 {
    return std.math.hypot(b[0] - a[0], b[1] - a[1]);
}

fn orient(a: Point, b: Point, c: Point) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

pub fn pointSegment(p: Point, a: Point, b: Point) f64 {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const length2 = dx * dx + dy * dy;
    const s = if (length2 == 0) 0 else std.math.clamp(((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / length2, 0, 1);
    return distance(p, .{ a[0] + s * dx, a[1] + s * dy });
}

/// Distance between closed segments: zero when they cross.
pub fn segmentDistance(a: Point, b: Point, c: Point, d: Point) f64 {
    const d1 = orient(a, b, c);
    const d2 = orient(a, b, d);
    const d3 = orient(c, d, a);
    const d4 = orient(c, d, b);
    if (((d1 > 0 and d2 < 0) or (d1 < 0 and d2 > 0)) and ((d3 > 0 and d4 < 0) or (d3 < 0 and d4 > 0))) return 0;
    return @min(@min(pointSegment(c, a, b), pointSegment(d, a, b)), @min(pointSegment(a, c, d), pointSegment(b, c, d)));
}

/// A signed distance and a bound on its rounding error.
pub const Offset = struct { value: f64, uncertainty: f64 };

/// Signed distance of `point` across the line through `origin` with unit
/// `normal`. Subtracting a distant origin rounds at the origin's magnitude,
/// and the reader rounds the stored direction again when it normalises it,
/// turning the line about its origin. The uncertainty allows 16 machine
/// epsilons of the distance between the point and the origin, well above
/// the few roundings each step makes.
pub fn lineOffset(point: Point, origin: Point, normal: Point) Offset {
    const dx = point[0] - origin[0];
    const dy = point[1] - origin[1];
    return .{
        .value = normal[0] * dx + normal[1] * dy,
        .uncertainty = 16 * std.math.floatEps(f64) * (@abs(dx) + @abs(dy)),
    };
}

/// Signed-distance range of the outer ring across a line in the profile
/// plane, with a bound on its rounding error. Voids lie inside the outer
/// ring and cannot extend it. Vertices are measured from the first vertex,
/// and the line's offset there is added once, so a distant origin cannot
/// round the vertices together.
pub const Span = struct { low: f64, high: f64, uncertainty: f64 };

pub fn span(outer: []const Point, origin: Point, normal: Point) Span {
    const reference = outer[0];
    var low: f64 = std.math.inf(f64);
    var high: f64 = -std.math.inf(f64);
    var reach: f64 = 0;
    for (outer) |p| {
        const relative = lineOffset(p, reference, normal);
        low = @min(low, relative.value);
        high = @max(high, relative.value);
        reach = @max(reach, relative.uncertainty);
    }
    const offset = lineOffset(reference, origin, normal);
    const result: Span = .{ .low = offset.value + low, .high = offset.value + high, .uncertainty = 0 };
    // The final additions round once more at the result's magnitude.
    return .{ .low = result.low, .high = result.high, .uncertainty = offset.uncertainty + reach +
        std.math.floatEps(f64) * @max(@abs(result.low), @abs(result.high)) };
}

const t = std.testing;

fn expectRefusal(expected: Error, rings: []const []const Point) !void {
    try t.expectError(expected, validate(t.allocator, rings, 1));
}

test "ring validation refuses degenerate, self-touching and misplaced rings" {
    const square: []const Point = &.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 0, 4 } };
    try validate(t.allocator, &.{square}, 1);
    try validate(t.allocator, &.{ square, &.{ .{ 1, 1 }, .{ 1, 3 }, .{ 3, 3 }, .{ 3, 1 } } }, 1);
    try validate(t.allocator, &.{ square, &.{ .{ 1, 1 }, .{ 3, 1 }, .{ 3, 3 }, .{ 1, 3 } } }, 1);

    try expectRefusal(error.DegenerateProfileRing, &.{&.{ .{ 0, 0 }, .{ 1, 0 } }});
    try expectRefusal(error.DegenerateProfileRing, &.{&.{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 0 }, .{ 0, 1 } }});
    try expectRefusal(error.DegenerateProfileRing, &.{&.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 } }});
    // A longer collinear ring folds back over itself.
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 } }});
    try expectRefusal(error.DegenerateProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ 2, 0.0001 } }});
    try expectRefusal(error.DegenerateProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 0, 4 }, .{ 0, 0.0005 } }});
    try expectRefusal(error.NonFiniteReal, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ std.math.nan(f64), 4 } }});

    // Bow-tie, a figure eight that touches itself at one vertex, and a spike.
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 4 }, .{ 4, 0 }, .{ 0, 4 } }});
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 2, 2 }, .{ 4, 0 }, .{ 4, 4 }, .{ 2, 2 }, .{ 0, 4 } }});
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 2 }, .{ 6, 2 }, .{ 4, 2 }, .{ 4, 4 }, .{ 0, 4 } }});
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 2, 0.0005 }, .{ 0, 4 } }});

    try expectRefusal(error.ProfileVoidIntersectsOuter, &.{ square, &.{ .{ 3, 1 }, .{ 5, 1 }, .{ 5, 3 }, .{ 3, 3 } } });
    try expectRefusal(error.ProfileVoidIntersectsOuter, &.{ square, &.{ .{ 1, 1 }, .{ 4, 2 }, .{ 1, 3 } } });
    try expectRefusal(error.ProfileVoidIntersectsOuter, &.{ square, &.{ .{ 1, 1 }, .{ 3.9995, 2 }, .{ 1, 3 } } });
    try expectRefusal(error.ProfileVoidOutsideOuter, &.{ square, &.{ .{ 5, 1 }, .{ 6, 1 }, .{ 6, 2 } } });
    try expectRefusal(error.ProfileVoidOutsideOuter, &.{ square, &.{ .{ -1, -1 }, .{ 5, -1 }, .{ 5, 5 }, .{ -1, 5 } } });

    const left: []const Point = &.{ .{ 0.5, 0.5 }, .{ 2, 0.5 }, .{ 2, 3.5 }, .{ 0.5, 3.5 } };
    try validate(t.allocator, &.{ square, left, &.{ .{ 2.5, 0.5 }, .{ 3.5, 0.5 }, .{ 3.5, 3.5 }, .{ 2.5, 3.5 } } }, 1);
    try expectRefusal(error.ProfileVoidsIntersect, &.{ square, left, &.{ .{ 2, 1 }, .{ 3.5, 1 }, .{ 3.5, 3 }, .{ 2, 3 } } });
    try expectRefusal(error.ProfileVoidsIntersect, &.{ square, left, &.{ .{ 1.5, 1 }, .{ 3.5, 1 }, .{ 3.5, 3 }, .{ 1.5, 3 } } });
    try expectRefusal(error.ProfileVoidsIntersect, &.{ square, left, &.{ .{ 2, 0.5 }, .{ 3.5, 0.5 }, .{ 3.5, 3 } } });
    try expectRefusal(error.ProfileVoidsIntersect, &.{ square, left, &.{ .{ 1, 1 }, .{ 1.5, 1 }, .{ 1.5, 3 }, .{ 1, 3 } } });
}
