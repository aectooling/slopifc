//! Failure-only polygon diagnostics. No geometry decisions depend on this scan.
const std = @import("std");
const vec = @import("vec.zig");
const diagnostics = @import("diagnostics.zig");
const V3 = [3]f64;
const V2 = [2]f64;
pub const Tolerances = struct { low: f64 = 1e-5, high: f64 = 1e-5 };
pub const Result = struct { detail: diagnostics.Detail, ring: usize = 0 };
/// One budget for all rings, coplanarity, containment and ring-pair checks.
pub const Budget = struct {
    remaining: usize = 131072,
    fn take(self: *Budget, n: usize) bool {
        if (n > self.remaining) {
            self.remaining = 0;
            return false;
        }
        self.remaining -= n;
        return true;
    }
};
const Plane = struct { anchor: V3, normal: V3, u: V3, v: V3, numeric: f64 };
fn project(p: V3, plane: Plane) V2 {
    const delta = vec.sub(p, plane.anchor);
    return .{ vec.dot(delta, plane.u), vec.dot(delta, plane.v) };
}
fn orient(a: V2, b: V2, c: V2) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}
fn onSegment(a: V2, b: V2, p: V2) bool {
    return p[0] >= @min(a[0], b[0]) and p[0] <= @max(a[0], b[0]) and p[1] >= @min(a[1], b[1]) and p[1] <= @max(a[1], b[1]);
}
const Intersection = enum { none, contact, crossing };
fn crosses(a: V2, b: V2, c: V2, d: V2, tolerance: f64) Intersection {
    const ab_c = orient(a, b, c);
    const ab_d = orient(a, b, d);
    const cd_a = orient(c, d, a);
    const cd_b = orient(c, d, b);
    const ab_tol = tolerance * @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
    const cd_tol = tolerance * @sqrt((d[0] - c[0]) * (d[0] - c[0]) + (d[1] - c[1]) * (d[1] - c[1]));
    if (((ab_c > ab_tol and ab_d < -ab_tol) or (ab_c < -ab_tol and ab_d > ab_tol)) and
        ((cd_a > cd_tol and cd_b < -cd_tol) or (cd_a < -cd_tol and cd_b > cd_tol))) return .crossing;
    // Retain subprecision crossings and exact contacts as uncertainty, including
    // crossings whose vertices are all far from the other ring's boundary.
    if ((((ab_c > 0 and ab_d < 0) or (ab_c < 0 and ab_d > 0)) and
        ((cd_a > 0 and cd_b < 0) or (cd_a < 0 and cd_b > 0))) or
        (ab_c == 0 and onSegment(a, b, c)) or (ab_d == 0 and onSegment(a, b, d)) or
        (cd_a == 0 and onSegment(c, d, a)) or (cd_b == 0 and onSegment(c, d, b))) return .contact;
    return .none;
}
fn inspect(points: []const V3, tolerance: Tolerances, budget: *Budget, plane_out: ?*Plane) diagnostics.Detail {
    if (points.len < 3) return .too_few_points;
    if (points.len > 2048 or !budget.take(points.len * 3)) return .classification_limit;
    // Remove exact consecutive duplicates for adjacency, without modifying the mesh.
    var clean: [2048]V3 = undefined;
    var n: usize = 0;
    var duplicates = false;
    for (points) |p| {
        if (n != 0 and std.meta.eql(clean[n - 1], p)) {
            duplicates = true;
            continue;
        }
        clean[n] = p;
        n += 1;
    }
    if (n > 1 and std.meta.eql(clean[0], clean[n - 1])) n -= 1;
    if (n < 3) return .degenerate_ring;
    const ring = clean[0..n];
    var normal: V3 = .{ 0, 0, 0 };
    var strength: f64 = 0;
    var extent: f64 = 0;
    var magnitude: f64 = 1;
    for (ring, 0..) |p, i| {
        for (p) |coordinate| magnitude = @max(magnitude, @abs(coordinate));
        const delta = vec.sub(p, ring[0]);
        extent = @max(extent, vec.length(delta));
        const cross = vec.cross(delta, vec.sub(ring[(i + 1) % n], ring[0]));
        const s = vec.dot(cross, cross);
        if (s > strength) {
            normal = cross;
            strength = s;
        }
    }
    const unit = vec.areaUnitNormal(normal) orelse return .degenerate_ring;
    const numeric = 32 * std.math.floatEps(f64) * @max(magnitude, extent);
    var residual: f64 = 0;
    for (ring) |p| residual = @max(residual, @abs(vec.dot(vec.sub(p, ring[0]), unit)));
    if (residual > @max(numeric, tolerance.high)) return .non_planar_loop;
    // A projected crossing is evidence only after establishing coplanarity.
    if (residual > @max(numeric, tolerance.low)) return .precision_loss;
    const axis: V3 = if (@abs(unit[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const u = vec.normalize(vec.cross(axis, unit)).?;
    const plane: Plane = .{ .anchor = ring[0], .normal = unit, .u = u, .v = vec.cross(unit, u), .numeric = numeric };
    if (plane_out) |out| out.* = plane;
    for (0..n) |i| {
        const ni = (i + 1) % n;
        const a = project(ring[i], plane);
        const b = project(ring[ni], plane);
        for (i + 1..n) |j| {
            if (!budget.take(1)) return .classification_limit;
            const nj = (j + 1) % n;
            if (ni == j or nj == i) continue;
            if (crosses(a, b, project(ring[j], plane), project(ring[nj], plane), 0) != .none) return .self_intersecting_loop;
        }
    }
    return if (duplicates) .duplicate_points else .triangulation_failed;
}
pub fn loop(points: []const V3, tolerance: Tolerances, budget: *Budget) diagnostics.Detail {
    return inspect(points, tolerance, budget, null);
}
const Position = enum { inside, boundary, outside, limited };
fn position(point: V3, ring: []const V3, plane: Plane, tolerance: f64, budget: *Budget) Position {
    const p = project(point, plane);
    var inside = false;
    for (ring, 0..) |point_a, i| {
        if (!budget.take(1)) return .limited;
        const a = project(point_a, plane);
        const b = project(ring[(i + 1) % ring.len], plane);
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const length2 = dx * dx + dy * dy;
        const t = if (length2 == 0) 0 else std.math.clamp(((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / length2, 0, 1);
        const x = p[0] - a[0] - t * dx;
        const y = p[1] - a[1] - t * dy;
        if (x * x + y * y <= tolerance * tolerance) return .boundary;
        if ((a[1] > p[1]) != (b[1] > p[1]) and p[0] < (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0]) inside = !inside;
    }
    return if (inside) .inside else .outside;
}
fn intersect(a: []const V3, b: []const V3, plane: Plane, tolerance: f64, budget: *Budget) ?Intersection {
    var result: Intersection = .none;
    for (a, 0..) |pa, i| for (b, 0..) |pb, j| {
        if (!budget.take(1)) return null;
        switch (crosses(project(pa, plane), project(a[(i + 1) % a.len], plane), project(pb, plane), project(b[(j + 1) % b.len], plane), tolerance)) {
            .crossing => return .crossing,
            .contact => result = .contact,
            .none => {},
        }
    };
    return result;
}
fn holeOverlap(a: []const V3, b: []const V3, plane: Plane, tolerance: f64, budget: *Budget) diagnostics.Detail {
    const crossing = intersect(a, b, plane, tolerance, budget) orelse return .classification_limit;
    if (crossing == .crossing) return .overlapping_holes;
    var near_boundary = crossing == .contact;
    for ([_][]const V3{ a, b }, [_][]const V3{ b, a }) |ring, other| {
        // The first vertex alone can miss penetration after a shared vertex.
        for (ring) |p| switch (position(p, other, plane, tolerance, budget)) {
            .inside => return .overlapping_holes,
            .boundary => near_boundary = true,
            .limited => return .classification_limit,
            .outside => {},
        };
    }
    if (!near_boundary) return .triangulation_failed;
    // Coincident and nearly coincident rings can have no penetrating vertices,
    // yet share a substantial interior. Probe fan-triangle centroids, accepting a
    // witness only when it lies farther than precision inside BOTH rings.
    // A concave ring's centroid need not be inside, so verify every candidate.
    for ([_][]const V3{ a, b }, [_][]const V3{ b, a }) |ring, other| {
        const p = ring[0];
        for (1..ring.len - 1) |i| {
            if (!budget.take(1)) return .classification_limit;
            const q = ring[i];
            const r = ring[i + 1];
            const candidate = vec.add(p, vec.scale(vec.add(vec.sub(q, p), vec.sub(r, p)), 1.0 / 3.0));
            switch (position(candidate, ring, plane, tolerance, budget)) {
                .limited => return .classification_limit,
                .inside => {},
                else => continue,
            }
            switch (position(candidate, other, plane, tolerance, budget)) {
                .inside => return .overlapping_holes,
                .limited => return .classification_limit,
                else => {},
            }
        }
    }
    return .precision_loss;
}
pub fn configuration(outer: []const V3, holes: []const []const V3, tolerance: Tolerances, budget: *Budget) Result {
    var plane: Plane = undefined;
    var detail = inspect(outer, tolerance, budget, &plane);
    if (detail != .triangulation_failed) return .{ .detail = detail };
    if (holes.len > 256) return .{ .detail = .classification_limit };
    for (holes, 0..) |hole, h| {
        detail = inspect(hole, tolerance, budget, null);
        if (detail != .triangulation_failed) return .{ .detail = detail, .ring = h + 1 };
        if (!budget.take(hole.len)) return .{ .detail = .classification_limit, .ring = h + 1 };
        // Independently planar rings can still lie in different planes.
        var residual: f64 = 0;
        for (hole) |p| residual = @max(residual, @abs(vec.dot(vec.sub(p, plane.anchor), plane.normal)));
        if (residual > @max(plane.numeric, tolerance.high)) return .{ .detail = .non_planar_loop, .ring = h + 1 };
        if (residual > @max(plane.numeric, tolerance.low)) return .{ .detail = .precision_loss, .ring = h + 1 };
        var near_boundary = false;
        for (hole) |p| switch (position(p, outer, plane, @max(plane.numeric, tolerance.high), budget)) {
            .outside => return .{ .detail = .hole_outside_boundary, .ring = h + 1 },
            .boundary => near_boundary = true,
            .limited => return .{ .detail = .classification_limit, .ring = h + 1 },
            else => {},
        };
        const crossing = intersect(outer, hole, plane, @max(plane.numeric, tolerance.high), budget) orelse return .{ .detail = .classification_limit, .ring = h + 1 };
        if (crossing == .crossing) return .{ .detail = .hole_outside_boundary, .ring = h + 1 };
        if (near_boundary or crossing == .contact) return .{ .detail = .precision_loss, .ring = h + 1 };
        for (holes[0..h]) |previous| {
            detail = holeOverlap(previous, hole, plane, @max(plane.numeric, tolerance.high), budget);
            if (detail != .triangulation_failed) return .{ .detail = detail, .ring = h + 1 };
        }
    }
    return .{ .detail = .triangulation_failed };
}
