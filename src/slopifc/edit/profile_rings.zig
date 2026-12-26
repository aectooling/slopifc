//! Topology checks for polyline profiles: one outer ring and zero or more
//! voids, all in the profile's local XY plane. Every check runs before a
//! builder stages anything, so a refusal leaves the model unchanged.
const std = @import("std");
const wasm_sort = @import("../wasm_sort.zig");

pub const Point = [2]f64;

/// Rings, their edges and their neighbours must stay apart by `floor`:
/// 0.01 mm (1e-5 m, matching the bootstrap context precision), converted to
/// project length units, or 2e-5 times the outer ring's own bounding-box
/// extent, whichever is larger (bounded below by the reader's 1e-10 cleanLoop
/// epsilon and f64 coordinate rounding `16 * floatEps(f64) * magnitude`).
///
/// The 2e-5 extent ratio stays safely above the geometry reader's local f32
/// mesh resolution floor (`64 * sqrt(2) * floatEps(f32) ~= 1.08e-5`) while
/// remaining monotonic and translation-invariant across site-coordinate
/// offsets (e.g. 50 m, 150 m, 300 m, and UTM / 1e9 coordinates). Consecutive
/// vertices require distance `>= floor`; nonadjacent edges and inter-ring
/// pairs require distance strictly greater than `floor`.
pub const min_separation_metres: f64 = 1e-5;
pub const min_separation_ratio: f64 = 2e-5;
/// The reader's hole-aware extrusion refuses more points than this.
pub const max_points: usize = 100_000;
/// Bound on candidate edge-pair distance and containment evaluations per
/// profile (4,000,000). Profiles beyond it return `ProfileTooComplex` rather
/// than spending quadratic time.
pub const max_comparisons: usize = 4_000_000;
/// Bound on 1D sweep-interval overlap steps per profile (16,000,000). Profiles
/// with thousands of long parallel edges along the sweep axis (such as dense
/// stacked horizontal slots or louvres) return `ProfileTooComplex` before
/// scanning quadratic pairs.
pub const max_sweep_steps: usize = 4 * max_comparisons;
/// Points of a profile with voids (16,384). Edge separation, outer containment
/// and void-in-void checks all sweep-prune by bounding interval and remain
/// strictly work-bounded by `max_comparisons` and `max_sweep_steps`, matching
/// the geometry reader's spatial hole triangulator.
pub const max_voided_points: usize = 16_384;

comptime {
    std.debug.assert(max_voided_points <= max_points);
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
/// Computed monotonically from the outer ring's own bounding-box extent so
/// valid profiles placed at site coordinates are not rejected by world offsets.
pub fn separation(outer: []const Point, metres_per_unit: f64) f64 {
    if (outer.len == 0) return @max(min_separation_metres / metres_per_unit, 1e-10);
    var low: Point = @splat(std.math.inf(f64));
    var high: Point = @splat(-std.math.inf(f64));
    var magnitude: f64 = 0;
    for (outer) |p| {
        low[0] = @min(low[0], p[0]);
        low[1] = @min(low[1], p[1]);
        high[0] = @max(high[0], p[0]);
        high[1] = @max(high[1], p[1]);
        magnitude = @max(magnitude, @abs(p[0]), @abs(p[1]));
    }
    const extent = @max(high[0] - low[0], high[1] - low[1]);
    const coord_round = 16 * std.math.floatEps(f64) * magnitude;
    return @max(@max(min_separation_metres / metres_per_unit, min_separation_ratio * extent), @max(1e-10, coord_round));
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

pub const Complexity = struct {
    pub const Cause = enum { none, corner_limit, edge_comparisons, sweep_steps };

    cause: Cause = .none,
    corners: usize = 0,
    limit: usize = 0,
    has_voids: bool = false,

    pub fn format(self: Complexity, buf: []u8) ?[]const u8 {
        if (self.limit == 0) return null;
        return switch (self.cause) {
            .none => null,
            .corner_limit => if (self.has_voids)
                std.fmt.bufPrint(buf, "{d} corners, at most {d} in an outline with holes", .{ self.corners, self.limit }) catch null
            else
                std.fmt.bufPrint(buf, "{d} corners, at most {d} in an outline", .{ self.corners, self.limit }) catch null,
            .edge_comparisons => std.fmt.bufPrint(buf, "{d} corners, exceeded {d} edge comparisons", .{ self.corners, self.limit }) catch null,
            .sweep_steps => std.fmt.bufPrint(buf, "{d} corners, exceeded {d} sweep steps", .{ self.corners, self.limit }) catch null,
        };
    }
};

const Edge = struct { ring: u32, index: u32, low: f64, high: f64, other_low: f64, other_high: f64 };

/// Validate an outer ring followed by its voids. Rings are open (see `open`).
pub fn validate(a: std.mem.Allocator, rings: []const []const Point, metres_per_unit: f64) Error!void {
    var failed: ?u32 = null;
    return validateRing(a, rings, metres_per_unit, &failed);
}

/// Validate with an additional minimum separation floor in project length units
/// (e.g., room boundaries that require at least 1 mm separation across both
/// consecutive edges and nonadjacent edges).
pub fn validateWithMinSeparation(a: std.mem.Allocator, rings: []const []const Point, metres_per_unit: f64, min_floor: f64) Error!void {
    var failed: ?u32 = null;
    return validateRingWithFloor(a, rings, metres_per_unit, min_floor, &failed, null);
}

/// `validate`, also naming the refused ring (0 is the outline) in `failed`.
/// A refusal between two rings names the later one. Profile-wide refusals
/// (`ProfileTooComplex`, `OutOfMemory`) leave it null.
pub fn validateRing(a: std.mem.Allocator, rings: []const []const Point, metres_per_unit: f64, failed: *?u32) Error!void {
    return validateRingWithFloor(a, rings, metres_per_unit, 0, failed, null);
}

/// `validateRing`, also populating `complexity` when `ProfileTooComplex` is
/// returned so callers can report the actual corner count and exact limit.
pub fn validateRingDetail(a: std.mem.Allocator, rings: []const []const Point, metres_per_unit: f64, failed: *?u32, complexity: *Complexity) Error!void {
    complexity.* = .{};
    return validateRingWithFloor(a, rings, metres_per_unit, 0, failed, complexity);
}

fn failTooComplex(complexity: ?*Complexity, cause: Complexity.Cause, corners: usize, limit: usize, has_voids: bool) Error {
    if (complexity) |out| {
        out.* = .{
            .cause = cause,
            .corners = corners,
            .limit = limit,
            .has_voids = has_voids,
        };
    }
    return error.ProfileTooComplex;
}

fn validateRingWithFloor(a: std.mem.Allocator, rings: []const []const Point, metres_per_unit: f64, min_floor: f64, failed: *?u32, complexity: ?*Complexity) Error!void {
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
    if (rings.len > 1 and total > max_voided_points) return failTooComplex(complexity, .corner_limit, total, max_voided_points, true);
    if (total > max_points) return failTooComplex(complexity, .corner_limit, total, max_points, false);
    for (rings, 0..) |ring, r| {
        if (ring.len < 3) return refuse(failed, r, error.DegenerateProfileRing);
    }
    const floor = @max(separation(rings[0], metres_per_unit), min_floor);

    // Rebase all ring points around the outer ring's bounding-box origin so
    // every geometric predicate is translation-invariant and preserves full
    // f64 precision even when profiles are authored far from (0, 0).
    var origin: Point = @splat(std.math.inf(f64));
    for (rings[0]) |p| {
        origin[0] = @min(origin[0], p[0]);
        origin[1] = @min(origin[1], p[1]);
    }
    const local_points = try a.alloc(Point, total);
    defer a.free(local_points);
    const local_rings = try a.alloc([]const Point, rings.len);
    defer a.free(local_rings);
    {
        var cursor: usize = 0;
        for (rings, 0..) |ring, r| {
            const start = cursor;
            for (ring) |p| {
                local_points[cursor] = .{ p[0] - origin[0], p[1] - origin[1] };
                cursor += 1;
            }
            local_rings[r] = local_points[start..cursor];
        }
    }

    var low: Point = @splat(std.math.inf(f64));
    var high: Point = @splat(-std.math.inf(f64));
    for (local_rings, 0..) |ring, r| {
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
    // edge with the edges whose 2D expanded boxes overlap within the floor.
    const axis: usize = if (high[1] - low[1] > high[0] - low[0]) 1 else 0;
    const other_axis: usize = 1 - axis;
    const edges = try a.alloc(Edge, total);
    defer a.free(edges);
    var offset: usize = 0;
    for (local_rings, 0..) |ring, r| for (ring, 0..) |p, i| {
        const q = ring[(i + 1) % ring.len];
        edges[offset] = .{
            .ring = @intCast(r),
            .index = @intCast(i),
            .low = @min(p[axis], q[axis]),
            .high = @max(p[axis], q[axis]),
            .other_low = @min(p[other_axis], q[other_axis]),
            .other_high = @max(p[other_axis], q[other_axis]),
        };
        offset += 1;
    };
    wasm_sort.sortUnstable(Edge, edges, {}, struct {
        fn less(_: void, x: Edge, y: Edge) bool {
            return x.low < y.low;
        }
    }.less);
    var comparisons: usize = 0;
    var sweep_steps: usize = 0;
    for (edges, 0..) |e, i| {
        for (edges[i + 1 ..]) |f| {
            if (f.low - e.high > floor) break;
            sweep_steps += 1;
            if (sweep_steps > max_sweep_steps) return failTooComplex(complexity, .sweep_steps, total, max_sweep_steps, rings.len > 1);
            if (f.other_low - e.other_high > floor or e.other_low - f.other_high > floor) continue;
            comparisons += 1;
            if (comparisons > max_comparisons) return failTooComplex(complexity, .edge_comparisons, total, max_comparisons, rings.len > 1);
            const ring_e = local_rings[e.ring];
            const ring_f = local_rings[f.ring];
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
    for (local_rings, 0..) |ring, r| {
        var perimeter: f64 = 0;
        for (ring, 0..) |p, i| perimeter += distance(p, ring[(i + 1) % ring.len]);
        const area2 = signedArea2(ring);
        // Unreachable within `max_coordinate`; an infinite area would pass.
        if (!std.math.isFinite(area2) or !std.math.isFinite(perimeter)) return refuse(failed, r, error.ProfileCoordinateOutOfRange);
        if (!(@abs(area2) > floor * perimeter)) return refuse(failed, r, error.DegenerateProfileRing);
    }

    // Rings no longer touch, so one vertex decides containment.
    const voids = local_rings[1..];
    if (voids.len == 0) return;

    // 1) Sweep-pruned outer containment: sort void sample vertices by Y and
    // flip even-odd parity for every outer edge whose Y span straddles them.
    const order = try a.alloc(u32, voids.len);
    defer a.free(order);
    const parity = try a.alloc(bool, voids.len);
    defer a.free(parity);
    @memset(parity, false);
    for (order, 0..) |*idx, i| idx.* = @intCast(i);
    wasm_sort.sortUnstable(u32, order, voids, struct {
        fn less(ctx: []const []const Point, x: u32, y: u32) bool {
            return ctx[x][0][1] < ctx[y][0][1];
        }
    }.less);
    const outer = local_rings[0];
    for (outer, 0..) |pa, i| {
        const pb = outer[(i + 1) % outer.len];
        if (pa[1] == pb[1]) continue;
        const y_lo = @min(pa[1], pb[1]);
        const y_hi = @max(pa[1], pb[1]);
        var lo: usize = 0;
        var hi: usize = order.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (voids[order[mid]][0][1] < y_lo) lo = mid + 1 else hi = mid;
        }
        var pos = lo;
        while (pos < order.len) : (pos += 1) {
            const vi = order[pos];
            const p = voids[vi][0];
            if (p[1] >= y_hi) break;
            comparisons += 1;
            if (comparisons > max_comparisons) return failTooComplex(complexity, .edge_comparisons, total, max_comparisons, true);
            const x = pa[0] + (p[1] - pa[1]) / (pb[1] - pa[1]) * (pb[0] - pa[0]);
            if (p[0] < x) parity[vi] = !parity[vi];
        }
    }
    for (parity, 1..) |is_in, r| {
        if (!is_in) return refuse(failed, r, error.ProfileVoidOutsideOuter);
    }

    // 2) Sweep-pruned void-in-void containment along the longer extent.
    if (voids.len < 2) return;
    const Box = struct {
        low: Point,
        high: Point,
        inline fn contains(self: @This(), inner: @This()) bool {
            return inner.low[0] >= self.low[0] and inner.low[1] >= self.low[1] and
                inner.high[0] <= self.high[0] and inner.high[1] <= self.high[1];
        }
    };
    const boxes = try a.alloc(Box, voids.len);
    defer a.free(boxes);
    for (voids, boxes) |ring, *box| {
        box.* = .{ .low = @splat(std.math.inf(f64)), .high = @splat(-std.math.inf(f64)) };
        for (ring) |p| for (0..2) |k| {
            box.low[k] = @min(box.low[k], p[k]);
            box.high[k] = @max(box.high[k], p[k]);
        };
    }
    for (order, 0..) |*idx, i| idx.* = @intCast(i);
    const BoxSortCtx = struct { boxes: []const Box, axis: usize };
    wasm_sort.sortUnstable(u32, order, BoxSortCtx{ .boxes = boxes, .axis = axis }, struct {
        fn less(ctx: BoxSortCtx, x: u32, y: u32) bool {
            const bx = ctx.boxes[x];
            const by = ctx.boxes[y];
            if (bx.low[ctx.axis] != by.low[ctx.axis]) return bx.low[ctx.axis] < by.low[ctx.axis];
            return bx.high[ctx.axis] > by.high[ctx.axis];
        }
    }.less);
    for (order, 0..) |j, pos_j| {
        const other_box = boxes[j];
        for (order[pos_j + 1 ..]) |i| {
            const box = boxes[i];
            if (box.low[axis] > other_box.high[axis]) break;
            sweep_steps += 1;
            if (sweep_steps > max_sweep_steps) return failTooComplex(complexity, .sweep_steps, total, max_sweep_steps, true);
            if (other_box.contains(box)) {
                comparisons += voids[j].len;
                if (comparisons > max_comparisons) return failTooComplex(complexity, .edge_comparisons, total, max_comparisons, true);
                if (inside(voids[j], voids[i][0])) return refuse(failed, @max(i, j) + 1, error.ProfileVoidsIntersect);
            } else if (box.contains(other_box)) {
                comparisons += voids[i].len;
                if (comparisons > max_comparisons) return failTooComplex(complexity, .edge_comparisons, total, max_comparisons, true);
                if (inside(voids[i], voids[j][0])) return refuse(failed, @max(i, j) + 1, error.ProfileVoidsIntersect);
            }
        }
    }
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
    try expectRefusal(error.DegenerateProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ 2, 1e-7 } }});
    try expectRefusal(error.DegenerateProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 0, 4 }, .{ 0, 5e-7 } }});
    try expectRefusal(error.NonFiniteReal, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ std.math.nan(f64), 4 } }});

    // Bow-tie, a figure eight that touches itself at one vertex, and a spike.
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 4 }, .{ 4, 0 }, .{ 0, 4 } }});
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 2, 2 }, .{ 4, 0 }, .{ 4, 4 }, .{ 2, 2 }, .{ 0, 4 } }});
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 2 }, .{ 6, 2 }, .{ 4, 2 }, .{ 4, 4 }, .{ 0, 4 } }});
    try expectRefusal(error.SelfIntersectingProfileRing, &.{&.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 2, 5e-7 }, .{ 0, 4 } }});

    try expectRefusal(error.ProfileVoidIntersectsOuter, &.{ square, &.{ .{ 3, 1 }, .{ 5, 1 }, .{ 5, 3 }, .{ 3, 3 } } });
    try expectRefusal(error.ProfileVoidIntersectsOuter, &.{ square, &.{ .{ 1, 1 }, .{ 4, 2 }, .{ 1, 3 } } });
    try expectRefusal(error.ProfileVoidIntersectsOuter, &.{ square, &.{ .{ 1, 1 }, .{ 3.9999995, 2 }, .{ 1, 3 } } });
    try expectRefusal(error.ProfileVoidOutsideOuter, &.{ square, &.{ .{ 5, 1 }, .{ 6, 1 }, .{ 6, 2 } } });
    try expectRefusal(error.ProfileVoidOutsideOuter, &.{ square, &.{ .{ -1, -1 }, .{ 5, -1 }, .{ 5, 5 }, .{ -1, 5 } } });

    const left: []const Point = &.{ .{ 0.5, 0.5 }, .{ 2, 0.5 }, .{ 2, 3.5 }, .{ 0.5, 3.5 } };
    try validate(t.allocator, &.{ square, left, &.{ .{ 2.5, 0.5 }, .{ 3.5, 0.5 }, .{ 3.5, 3.5 }, .{ 2.5, 3.5 } } }, 1);
    try expectRefusal(error.ProfileVoidsIntersect, &.{ square, left, &.{ .{ 2, 1 }, .{ 3.5, 1 }, .{ 3.5, 3 }, .{ 2, 3 } } });
    try expectRefusal(error.ProfileVoidsIntersect, &.{ square, left, &.{ .{ 1.5, 1 }, .{ 3.5, 1 }, .{ 3.5, 3 }, .{ 1.5, 3 } } });
    try expectRefusal(error.ProfileVoidsIntersect, &.{ square, left, &.{ .{ 2, 0.5 }, .{ 3.5, 0.5 }, .{ 3.5, 3 } } });
    try expectRefusal(error.ProfileVoidsIntersect, &.{ square, left, &.{ .{ 1, 1 }, .{ 1.5, 1 }, .{ 1.5, 3 }, .{ 1, 3 } } });
}

test "ring validation accepts thin walls, far offsets, and short edges while rejecting zero or crossing geometry (#244)" {
    // 1. Thin-walled hollow tubes in both metre and millimetre units.
    const tube_cases = [_][2]f64{
        .{ 0.1, 0.0011 },
        .{ 0.1, 0.001 },
        .{ 0.1, 0.0006 },
        .{ 0.1, 0.0001 },
        .{ 0.02, 0.0005 },
        .{ 10.0, 0.001 },
    };
    for (tube_cases) |tc| {
        const size = tc[0];
        const wall = tc[1];
        for ([_]f64{ 1.0, 0.001 }) |metres_per_unit| {
            const k = 1.0 / metres_per_unit;
            const outer = [_]Point{ .{ 0, 0 }, .{ size * k, 0 }, .{ size * k, size * k }, .{ 0, size * k } };
            const inner = [_]Point{
                .{ wall * k, wall * k },
                .{ (size - wall) * k, wall * k },
                .{ (size - wall) * k, (size - wall) * k },
                .{ wall * k, (size - wall) * k },
            };
            try validate(t.allocator, &.{ &outer, &inner }, metres_per_unit);
        }
    }

    // 2. 1 x 1 m frames far from origin (50 m, 150 m, km-scale, and 1e9 coords).
    for ([_][2]f64{ .{ 50.0, 0.004 }, .{ 150.0, 0.005 }, .{ 500_000.0, 0.001 }, .{ 1_000_000_000.0, 0.001 } }) |fc| {
        const at = fc[0];
        const wall = fc[1];
        const outer = [_]Point{ .{ at, at }, .{ at + 1.0, at }, .{ at + 1.0, at + 1.0 }, .{ at, at + 1.0 } };
        const inner = [_]Point{
            .{ at + wall, at + wall },
            .{ at + 1.0 - wall, at + wall },
            .{ at + 1.0 - wall, at + 1.0 - wall },
            .{ at + wall, at + 1.0 - wall },
        };
        try validate(t.allocator, &.{ &outer, &inner }, 1.0);
    }

    // 3. 1 x 1 m square with short corner cut at 0 m, 50 m, and 150 m.
    for ([_][2]f64{ .{ 0.0, 0.0005 }, .{ 50.0, 0.003 }, .{ 150.0, 0.005 } }) |cc| {
        const at = cc[0];
        const cut = cc[1];
        const ring = [_]Point{
            .{ at, 0.0 },
            .{ at + 1.0, 0.0 },
            .{ at + 1.0, 1.0 },
            .{ at + cut, 1.0 },
            .{ at, 1.0 - cut },
        };
        try validate(t.allocator, &.{&ring}, 1.0);
    }

    // 4. 244 x 119 mm tile with 0.9 mm short side and 0.9 mm nick (mm units).
    const short_side_tile = [_]Point{ .{ 0.0, 0.0 }, .{ 244.0, 118.1 }, .{ 244.0, 119.0 }, .{ 0.0, 119.0 } };
    try validate(t.allocator, &.{&short_side_tile}, 0.001);
    const close_nick_tile = [_]Point{
        .{ 0.0, 0.0 },
        .{ 244.0, 0.0 },
        .{ 244.0, 119.0 },
        .{ 130.0, 119.0 },
        .{ 122.0, 0.9 },
        .{ 114.0, 119.0 },
        .{ 0.0, 119.0 },
    };
    try validate(t.allocator, &.{&close_nick_tile}, 0.001);

    // 5. Negative controls: touching/crossing void (wall == 0 or < 0), zero-length edge,
    // and truly self-intersecting nick must still be refused cleanly, including far from origin.
    const at = 150.0;
    const far_outer = [_]Point{ .{ at, at }, .{ at + 1.0, at }, .{ at + 1.0, at + 1.0 }, .{ at, at + 1.0 } };
    const touching_inner = [_]Point{ .{ at, at + 0.1 }, .{ at + 0.9, at + 0.1 }, .{ at + 0.9, at + 0.9 }, .{ at, at + 0.9 } };
    const crossing_inner = [_]Point{ .{ at - 0.01, at + 0.1 }, .{ at + 0.9, at + 0.1 }, .{ at + 0.9, at + 0.9 }, .{ at - 0.01, at + 0.9 } };
    try t.expectError(error.ProfileVoidIntersectsOuter, validate(t.allocator, &.{ &far_outer, &touching_inner }, 1.0));
    try t.expectError(error.ProfileVoidIntersectsOuter, validate(t.allocator, &.{ &far_outer, &crossing_inner }, 1.0));
    const zero_edge = [_]Point{ .{ at, 0.0 }, .{ at + 1.0, 0.0 }, .{ at + 1.0, 1.0 }, .{ at + 1.0, 1.0 }, .{ at, 1.0 } };
    try t.expectError(error.DegenerateProfileRing, validate(t.allocator, &.{&zero_edge}, 1.0));
    const touching_nick = [_]Point{
        .{ 0.0, 0.0 },
        .{ 244.0, 0.0 },
        .{ 244.0, 119.0 },
        .{ 130.0, 119.0 },
        .{ 122.0, 0.0 },
        .{ 114.0, 119.0 },
        .{ 0.0, 119.0 },
    };
    try t.expectError(error.SelfIntersectingProfileRing, validate(t.allocator, &.{&touching_nick}, 0.001));

    // 6. Ultra-thin unrenderable slivers (0.002 mm on 1 m in m/mm, 1 m @ 150 m,
    // and 100 m square) must be rejected cleanly at authoring time.
    for ([_]struct { size: f64, wall: f64, at: f64, mpu: f64 }{
        .{ .size = 1.0, .wall = 2e-6, .at = 0.0, .mpu = 1.0 },
        .{ .size = 1000.0, .wall = 0.002, .at = 0.0, .mpu = 0.001 },
        .{ .size = 1.0, .wall = 2e-6, .at = 150.0, .mpu = 1.0 },
        .{ .size = 100.0, .wall = 2e-6, .at = 0.0, .mpu = 1.0 },
        .{ .size = 100.0, .wall = 2e-6, .at = -50.0, .mpu = 1.0 },
    }) |uc| {
        const o_ring = [_]Point{ .{ uc.at, uc.at }, .{ uc.at + uc.size, uc.at }, .{ uc.at + uc.size, uc.at + uc.size }, .{ uc.at, uc.at + uc.size } };
        const i_ring = [_]Point{
            .{ uc.at + uc.wall, uc.at + uc.wall },
            .{ uc.at + uc.size - uc.wall, uc.at + uc.wall },
            .{ uc.at + uc.size - uc.wall, uc.at + uc.size - uc.wall },
            .{ uc.at + uc.wall, uc.at + uc.size - uc.wall },
        };
        try t.expectError(error.ProfileVoidIntersectsOuter, validate(t.allocator, &.{ &o_ring, &i_ring }, uc.mpu));
    }

    // Valid site-offset profiles (e.g. 5 mm at 300 m, 0.025 mm at 150.1 m in mm,
    // and far-offset 1e6 / 1e9 profiles) remain accepted without artificial distance cliffs.
    for ([_]struct { size: f64, wall: f64, at: f64, mpu: f64 }{
        .{ .size = 1000.0, .wall = 4.0, .at = 150_000.0, .mpu = 0.001 },
        .{ .size = 1000.0, .wall = 5.0, .at = 300_000.0, .mpu = 0.001 },
        .{ .size = 1000.0, .wall = 0.025, .at = 150_100.0, .mpu = 0.001 },
        .{ .size = 1.0, .wall = 0.001, .at = 1_000_000.0, .mpu = 1.0 },
        .{ .size = 1000.0, .wall = 1.0, .at = 1_000_000_000.0, .mpu = 0.001 },
    }) |ac| {
        const o_ring = [_]Point{ .{ ac.at, ac.at }, .{ ac.at + ac.size, ac.at }, .{ ac.at + ac.size, ac.at + ac.size }, .{ ac.at, ac.at + ac.size } };
        const i_ring = [_]Point{
            .{ ac.at + ac.wall, ac.at + ac.wall },
            .{ ac.at + ac.size - ac.wall, ac.at + ac.wall },
            .{ ac.at + ac.size - ac.wall, ac.at + ac.size - ac.wall },
            .{ ac.at + ac.wall, ac.at + ac.size - ac.wall },
        };
        try validate(t.allocator, &.{ &o_ring, &i_ring }, ac.mpu);
    }

    // 7. Custom min_floor rejects nonadjacent 0.5 mm room-boundary indentations.
    const room_indent = [_]Point{
        .{ 0.0, 0.0 },
        .{ 4000.0, 0.0 },
        .{ 4000.0, 3000.0 },
        .{ 2100.0, 3000.0 },
        .{ 2000.0, 0.5 },
        .{ 1900.0, 3000.0 },
        .{ 0.0, 3000.0 },
    };
    try t.expectError(error.SelfIntersectingProfileRing, validateWithMinSeparation(t.allocator, &.{&room_indent}, 0.001, 1.0));
}

test "ring validation accepts high hole counts up to max_voided_points and reports exact corner limits (#279)" {
    // 500 eight-sided holes (4,004 corners) in a perforated plate.
    const holes_ok: usize = 500;
    const width: f64 = @as(f64, @floatFromInt(holes_ok)) * 0.4 + 1.0;
    const outer = [_]Point{ .{ 0.0, 0.0 }, .{ width, 0.0 }, .{ width, 2.0 }, .{ 0.0, 2.0 } };
    var rings_ok = try t.allocator.alloc([]const Point, holes_ok + 1);
    defer t.allocator.free(rings_ok);
    const hole_pts = try t.allocator.alloc(Point, holes_ok * 8);
    defer t.allocator.free(hole_pts);
    rings_ok[0] = &outer;
    for (0..holes_ok) |k| {
        const cx = 0.5 + 0.4 * @as(f64, @floatFromInt(k));
        for (0..8) |i| {
            const angle = -std.math.pi / 4.0 * @as(f64, @floatFromInt(i));
            hole_pts[k * 8 + i] = .{ cx + 0.1 * @cos(angle), 1.0 + 0.1 * @sin(angle) };
        }
        rings_ok[k + 1] = hole_pts[k * 8 ..][0..8];
    }
    try validate(t.allocator, rings_ok, 1.0);

    // Exceeding max_voided_points (2,048 eight-sided holes = 16,388 corners) reports actual count and limit.
    const holes_over: usize = max_voided_points / 8;
    const over_pts = try t.allocator.alloc(Point, holes_over * 8);
    defer t.allocator.free(over_pts);
    const rings_over = try t.allocator.alloc([]const Point, holes_over + 1);
    defer t.allocator.free(rings_over);
    rings_over[0] = &outer;
    for (0..holes_over) |k| {
        const cx = 0.5 + 0.4 * @as(f64, @floatFromInt(k));
        for (0..8) |i| {
            const angle = -std.math.pi / 4.0 * @as(f64, @floatFromInt(i));
            over_pts[k * 8 + i] = .{ cx + 0.1 * @cos(angle), 1.0 + 0.1 * @sin(angle) };
        }
        rings_over[k + 1] = over_pts[k * 8 ..][0..8];
    }
    var failed: ?u32 = null;
    var complexity: Complexity = .{};
    try t.expectError(error.ProfileTooComplex, validateRingDetail(t.allocator, rings_over, 1.0, &failed, &complexity));
    try t.expectEqual(@as(?u32, null), failed);
    try t.expectEqual(Complexity.Cause.corner_limit, complexity.cause);
    try t.expectEqual(4 + holes_over * 8, complexity.corners);
    try t.expectEqual(max_voided_points, complexity.limit);
    try t.expect(complexity.has_voids);
    var msg_buf: [128]u8 = undefined;
    try t.expectEqualStrings("16388 corners, at most 16384 in an outline with holes", complexity.format(&msg_buf).?);

    // 2,000 stacked horizontal rectangular holes (8,004 corners) hits max_sweep_steps
    // (16,000,000) rather than max_comparisons, and reports sweep_steps accurately.
    {
        const stacked_holes: usize = 2000;
        const stacked_outer = [_]Point{ .{ 0.0, 0.0 }, .{ 100.0, 0.0 }, .{ 100.0, 50.0 }, .{ 0.0, 50.0 } };
        const stacked_pts = try t.allocator.alloc(Point, stacked_holes * 4);
        defer t.allocator.free(stacked_pts);
        const stacked_rings = try t.allocator.alloc([]const Point, stacked_holes + 1);
        defer t.allocator.free(stacked_rings);
        stacked_rings[0] = &stacked_outer;
        for (0..stacked_holes) |k| {
            const y0 = 0.02 + @as(f64, @floatFromInt(k)) * 0.024;
            const y1 = y0 + 0.01;
            stacked_pts[k * 4 + 0] = .{ 1.0, y0 };
            stacked_pts[k * 4 + 1] = .{ 99.0, y0 };
            stacked_pts[k * 4 + 2] = .{ 99.0, y1 };
            stacked_pts[k * 4 + 3] = .{ 1.0, y1 };
            stacked_rings[k + 1] = stacked_pts[k * 4 ..][0..4];
        }
        var stacked_failed: ?u32 = null;
        var stacked_cx: Complexity = .{};
        try t.expectError(error.ProfileTooComplex, validateRingDetail(t.allocator, stacked_rings, 1.0, &stacked_failed, &stacked_cx));
        try t.expectEqual(@as(?u32, null), stacked_failed);
        try t.expectEqual(Complexity.Cause.sweep_steps, stacked_cx.cause);
        try t.expectEqual(@as(usize, 8004), stacked_cx.corners);
        try t.expectEqual(max_sweep_steps, stacked_cx.limit);
        try t.expectEqualStrings("8004 corners, exceeded 16000000 sweep steps", stacked_cx.format(&msg_buf).?);
    }

    // Parallel diagonal stripes whose 2D bounding boxes all overlap hit max_comparisons
    // (4,000,000) before max_sweep_steps and report edge_comparisons accurately.
    {
        const stripes: usize = 1500;
        const diag_outer = [_]Point{ .{ 0.0, 0.0 }, .{ 100.0, 0.0 }, .{ 100.0, 100.0 }, .{ 0.0, 100.0 } };
        const diag_pts = try t.allocator.alloc(Point, stripes * 4);
        defer t.allocator.free(diag_pts);
        const diag_rings = try t.allocator.alloc([]const Point, stripes + 1);
        defer t.allocator.free(diag_rings);
        diag_rings[0] = &diag_outer;
        for (0..stripes) |k| {
            const off = @as(f64, @floatFromInt(k)) * 0.02;
            // Thin diagonal parallelogram spanning [1+off, 40+off] x [1+off, 40+off]
            // so every stripe's 2D edge AABBs overlap all ~3,000 other long edges.
            diag_pts[k * 4 + 0] = .{ 1.0 + off, 50.0 - off };
            diag_pts[k * 4 + 1] = .{ 41.0 + off, 90.0 - off };
            diag_pts[k * 4 + 2] = .{ 41.0 + off + 0.006, 90.0 - off - 0.006 };
            diag_pts[k * 4 + 3] = .{ 1.0 + off + 0.006, 50.0 - off - 0.006 };
            diag_rings[k + 1] = diag_pts[k * 4 ..][0..4];
        }
        var diag_failed: ?u32 = null;
        var diag_cx: Complexity = .{};
        try t.expectError(error.ProfileTooComplex, validateRingDetail(t.allocator, diag_rings, 1.0, &diag_failed, &diag_cx));
        try t.expectEqual(@as(?u32, null), diag_failed);
        try t.expectEqual(Complexity.Cause.edge_comparisons, diag_cx.cause);
        try t.expectEqual(@as(usize, 4 + stripes * 4), diag_cx.corners);
        try t.expectEqual(max_comparisons, diag_cx.limit);
        try t.expectEqualStrings("6004 corners, exceeded 4000000 edge comparisons", diag_cx.format(&msg_buf).?);
    }

    // Equal-interval-on-primary-axis nested voids must still be rejected by sweep-pruned containment.
    const big: []const Point = &.{ .{ 0, 0 }, .{ 10, 0 }, .{ 10, 4 }, .{ 0, 4 } };
    const outer_void: []const Point = &.{ .{ 2, 0.5 }, .{ 8, 0.5 }, .{ 8, 3.5 }, .{ 2, 3.5 } };
    const inner_void_same_x: []const Point = &.{ .{ 2.2, 1.0 }, .{ 7.8, 1.0 }, .{ 7.8, 3.0 }, .{ 2.2, 3.0 } };
    try expectRefusal(error.ProfileVoidsIntersect, &.{ big, inner_void_same_x, outer_void });
    try expectRefusal(error.ProfileVoidsIntersect, &.{ big, outer_void, inner_void_same_x });
}
