//! Failure-only polygon diagnostics. No geometry decisions depend on this scan.
const std = @import("std");
const vec = @import("vec.zig");
const diagnostics = @import("diagnostics.zig");
const convex_loop = @import("convex_loop.zig");
const spatial = @import("spatial_holes.zig");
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
    var projected: [2048]V2 = undefined;
    for (ring, 0..) |p, i| projected[i] = project(p, plane);
    // A simple convex ring cannot self-intersect; skip the O(n^2) segment check
    // so multi-hundred round-hole diagnostics stay within budget.
    const is_simple_convex = blk: {
        if (convex_loop.weakConvexWinding(projected[0..n]) == null) break :blk false;
        // Also ensure no duplicate non-adjacent vertices or collinear reversals.
        for (0..n) |i| {
            const a = projected[i];
            const b = projected[(i + 1) % n];
            const c = projected[(i + 2) % n];
            if (a[0] == b[0] and a[1] == b[1]) break :blk false;
            if (orient(a, b, c) == 0 and (b[0] - a[0]) * (c[0] - b[0]) + (b[1] - a[1]) * (c[1] - b[1]) <= 0) break :blk false;
        }
        break :blk true;
    };
    if (!is_simple_convex) {
        for (0..n) |i| {
            const ni = (i + 1) % n;
            const a = projected[i];
            const b = projected[ni];
            for (i + 1..n) |j| {
                if (!budget.take(1)) return .classification_limit;
                const nj = (j + 1) % n;
                if (ni == j or nj == i) continue;
                if (crosses(a, b, projected[j], projected[nj], 0) != .none) return .self_intersecting_loop;
            }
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
fn positionBvh(point: V3, ring: []const V3, plane: Plane, tolerance: f64, ring_bvh: *const spatial.Bvh2D, ring_bounds: spatial.Bounds, budget: *Budget) Position {
    const p = project(point, plane);
    const Ctx = struct {
        ring: []const V3,
        plane: Plane,
        p: V2,
        ray_box: spatial.Bounds,
        tol: f64,
        tol2: f64,
        budget: *Budget,
        inside: bool = false,
        on_boundary: bool = false,
        limited: bool = false,
    };
    const ray_box: spatial.Bounds = .{
        .lo = .{ p[0] - tolerance, p[1] - tolerance },
        .hi = .{ @max(p[0], ring_bounds.hi[0]) + tolerance, p[1] + tolerance },
    };
    var ctx: Ctx = .{
        .ring = ring,
        .plane = plane,
        .p = p,
        .ray_box = ray_box,
        .tol = tolerance,
        .tol2 = tolerance * tolerance,
        .budget = budget,
    };
    ring_bvh.queryBounds(ray_box, tolerance, &ctx, struct {
        fn visit(c: *Ctx, idx: u32) bool {
            const a = project(c.ring[idx], c.plane);
            const b = project(c.ring[(idx + 1) % c.ring.len], c.plane);
            var ebox: spatial.Bounds = .{};
            ebox.include(a);
            ebox.include(b);
            if (!ebox.overlaps(c.ray_box, c.tol)) return true;
            if (!c.budget.take(1)) {
                c.limited = true;
                return false;
            }
            const dx = b[0] - a[0];
            const dy = b[1] - a[1];
            const length2 = dx * dx + dy * dy;
            const t = if (length2 == 0) 0 else std.math.clamp(((c.p[0] - a[0]) * dx + (c.p[1] - a[1]) * dy) / length2, 0, 1);
            const x = c.p[0] - a[0] - t * dx;
            const y = c.p[1] - a[1] - t * dy;
            if (x * x + y * y <= c.tol2) {
                c.on_boundary = true;
                return false;
            }
            if ((a[1] > c.p[1]) != (b[1] > c.p[1]) and c.p[0] < (b[0] - a[0]) * (c.p[1] - a[1]) / (b[1] - a[1]) + a[0]) c.inside = !c.inside;
            return true;
        }
    }.visit);
    if (ctx.limited) return .limited;
    if (ctx.on_boundary) return .boundary;
    return if (ctx.inside) .inside else .outside;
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
fn boxStrictlyInsideConvexOuter(box: spatial.Bounds, outer2: []const V2, sign: f64, tol: f64) bool {
    for (outer2, 0..) |a, i| {
        const b = outer2[(i + 1) % outer2.len];
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        if (!std.math.isFinite(len2) or len2 <= 0) return false;
        const nx = -dy * sign;
        const ny = dx * sign;
        const worst: V2 = .{
            if (nx >= 0) box.lo[0] else box.hi[0],
            if (ny >= 0) box.lo[1] else box.hi[1],
        };
        const cross = orient(a, b, worst) * sign;
        const margin = tol * @sqrt(len2);
        if (!std.math.isFinite(cross) or cross <= margin) return false;
    }
    return true;
}
pub fn configuration(outer: []const V3, holes: []const []const V3, tolerance: Tolerances, budget: *Budget) Result {
    var plane: Plane = undefined;
    var detail = inspect(outer, tolerance, budget, &plane);
    if (detail != .triangulation_failed) return .{ .detail = detail };
    if (holes.len > 65536) return .{ .detail = .classification_limit };

    var outer_bounds: spatial.Bounds = .{};
    var outer_proj_stack: [32]V2 = undefined;
    const outer_convex_sign: ?f64 = blk: {
        if (outer.len <= outer_proj_stack.len) {
            for (outer, 0..) |p, i| {
                const q = project(p, plane);
                outer_proj_stack[i] = q;
                outer_bounds.include(q);
            }
            const clockwise = convex_loop.weakConvexWinding(outer_proj_stack[0..outer.len]) orelse break :blk null;
            break :blk if (clockwise) -1.0 else 1.0;
        }
        for (outer) |p| outer_bounds.include(project(p, plane));
        break :blk null;
    };

    const tol = @max(plane.numeric, tolerance.high);
    const alloc = @import("preparation_context.zig").targetAllocator();

    // Build an O(H log H) 2D AABB BVH over all holes so hole-vs-hole overlap
    // and nesting checks only inspect overlapping bounding boxes instead of
    // all O(H^2) pairs.
    var hole_bounds: []spatial.Bounds = &.{};
    var hole_bvh: spatial.Bvh2D = .{};
    defer if (hole_bounds.len != 0) alloc.free(hole_bounds);
    defer hole_bvh.deinit(alloc);

    if (holes.len > 1) {
        hole_bounds = alloc.alloc(spatial.Bounds, holes.len) catch return .{ .detail = .classification_limit };
        const items = alloc.alloc(spatial.Bvh2D.Item, holes.len) catch return .{ .detail = .classification_limit };
        defer alloc.free(items);
        for (holes, 0..) |hole, h| {
            var box: spatial.Bounds = .{};
            for (hole) |p| box.include(project(p, plane));
            hole_bounds[h] = box;
            items[h] = .{
                .bounds = box,
                .id = @intCast(h),
                .centroid = .{ (box.lo[0] + box.hi[0]) * 0.5, (box.lo[1] + box.hi[1]) * 0.5 },
            };
        }
        hole_bvh = spatial.Bvh2D.build(alloc, items) catch return .{ .detail = .classification_limit };
    }

    // Also index outer edges if outer is large so outer-vs-hole stays O(log V_outer).
    var outer_bvh: spatial.Bvh2D = .{};
    defer outer_bvh.deinit(alloc);
    if (outer.len > 32 and holes.len > 1) {
        const oitems = alloc.alloc(spatial.Bvh2D.Item, outer.len) catch return .{ .detail = .classification_limit };
        defer alloc.free(oitems);
        for (outer, 0..) |pa, i| {
            const a = project(pa, plane);
            const b = project(outer[(i + 1) % outer.len], plane);
            var eb: spatial.Bounds = .{};
            eb.include(a);
            eb.include(b);
            oitems[i] = .{ .bounds = eb, .id = @intCast(i), .centroid = .{ (a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5 } };
        }
        outer_bvh = spatial.Bvh2D.build(alloc, oitems) catch return .{ .detail = .classification_limit };
    }

    for (holes, 0..) |hole, h| {
        detail = inspect(hole, tolerance, budget, null);
        if (detail != .triangulation_failed) return .{ .detail = detail, .ring = h + 1 };
        if (!budget.take(hole.len)) return .{ .detail = .classification_limit, .ring = h + 1 };
        // Independently planar rings can still lie in different planes.
        var residual: f64 = 0;
        for (hole) |p| residual = @max(residual, @abs(vec.dot(vec.sub(p, plane.anchor), plane.normal)));
        if (residual > @max(plane.numeric, tolerance.high)) return .{ .detail = .non_planar_loop, .ring = h + 1 };
        if (residual > @max(plane.numeric, tolerance.low)) return .{ .detail = .precision_loss, .ring = h + 1 };

        // Fast AABB reject against outer boundary.
        const hbox = if (hole_bounds.len != 0) hole_bounds[h] else blk: {
            var box: spatial.Bounds = .{};
            for (hole) |p| box.include(project(p, plane));
            break :blk box;
        };
        if (hbox.lo[0] < outer_bounds.lo[0] - tol or hbox.hi[0] > outer_bounds.hi[0] + tol or
            hbox.lo[1] < outer_bounds.lo[1] - tol or hbox.hi[1] > outer_bounds.hi[1] + tol)
        {
            return .{ .detail = .hole_outside_boundary, .ring = h + 1 };
        }

        const certified_inside_convex = if (outer_convex_sign) |sign|
            boxStrictlyInsideConvexOuter(hbox, outer_proj_stack[0..outer.len], sign, tol)
        else
            false;
        if (certified_inside_convex) {
            if (!budget.take(outer.len)) return .{ .detail = .classification_limit, .ring = h + 1 };
        } else {
            var near_boundary = false;
            for (hole) |p| switch (if (outer_bvh.nodes.len != 0)
                positionBvh(p, outer, plane, tol, &outer_bvh, outer_bounds, budget)
            else
                position(p, outer, plane, tol, budget)) {
                .outside => return .{ .detail = .hole_outside_boundary, .ring = h + 1 },
                .boundary => near_boundary = true,
                .limited => return .{ .detail = .classification_limit, .ring = h + 1 },
                else => {},
            };
            const crossing = if (outer_bvh.nodes.len != 0)
                intersectBvh(outer, hole, plane, tol, &outer_bvh, budget) orelse return .{ .detail = .classification_limit, .ring = h + 1 }
            else
                intersect(outer, hole, plane, tol, budget) orelse return .{ .detail = .classification_limit, .ring = h + 1 };
            if (crossing == .crossing) return .{ .detail = .hole_outside_boundary, .ring = h + 1 };
            if (near_boundary or crossing == .contact) return .{ .detail = .precision_loss, .ring = h + 1 };
        }

        if (h > 0 and hole_bvh.nodes.len != 0) {
            if (!budget.take(1)) return .{ .detail = .classification_limit, .ring = h + 1 };
            const OverlapCtx = struct {
                holes: []const []const V3,
                hole_bounds: []const spatial.Bounds,
                hbox: spatial.Bounds,
                current: usize,
                plane: Plane,
                tol: f64,
                budget: *Budget,
                detail: diagnostics.Detail = .triangulation_failed,
            };
            var octx: OverlapCtx = .{
                .holes = holes,
                .hole_bounds = hole_bounds,
                .hbox = hbox,
                .current = h,
                .plane = plane,
                .tol = tol,
                .budget = budget,
            };
            hole_bvh.queryBounds(hbox, tol, &octx, struct {
                fn visit(c: *OverlapCtx, other_u32: u32) bool {
                    const other: usize = other_u32;
                    if (other >= c.current) return true;
                    // Reject non-overlapping sibling holes within the same BVH leaf
                    // before spending intersection budget in holeOverlap.
                    if (!c.hbox.overlaps(c.hole_bounds[other], c.tol)) return true;
                    const res = holeOverlap(c.holes[other], c.holes[c.current], c.plane, c.tol, c.budget);
                    if (res != .triangulation_failed) {
                        c.detail = res;
                        return false;
                    }
                    return true;
                }
            }.visit);
            if (octx.detail != .triangulation_failed) return .{ .detail = octx.detail, .ring = h + 1 };
        }
    }
    return .{ .detail = .triangulation_failed };
}

fn intersectBvh(outer: []const V3, hole: []const V3, plane: Plane, tolerance: f64, outer_bvh: *const spatial.Bvh2D, budget: *Budget) ?Intersection {
    const Ctx = struct {
        outer: []const V3,
        plane: Plane,
        tol: f64,
        budget: *Budget,
        qa: V2,
        qb: V2,
        qbox: spatial.Bounds,
        result: Intersection = .none,
        limited: bool = false,
    };
    var overall: Intersection = .none;
    for (hole, 0..) |pb, j| {
        const qa = project(pb, plane);
        const qb = project(hole[(j + 1) % hole.len], plane);
        var qbox: spatial.Bounds = .{};
        qbox.include(qa);
        qbox.include(qb);
        var ctx: Ctx = .{ .outer = outer, .plane = plane, .tol = tolerance, .budget = budget, .qa = qa, .qb = qb, .qbox = qbox };
        outer_bvh.queryBounds(qbox, tolerance, &ctx, struct {
            fn visit(c: *Ctx, idx: u32) bool {
                const a = project(c.outer[idx], c.plane);
                const b = project(c.outer[(idx + 1) % c.outer.len], c.plane);
                var ebox: spatial.Bounds = .{};
                ebox.include(a);
                ebox.include(b);
                if (!ebox.overlaps(c.qbox, c.tol)) return true;
                if (!c.budget.take(1)) {
                    c.limited = true;
                    return false;
                }
                switch (crosses(a, b, c.qa, c.qb, c.tol)) {
                    .crossing => {
                        c.result = .crossing;
                        return false;
                    },
                    .contact => c.result = .contact,
                    .none => {},
                }
                return true;
            }
        }.visit);
        if (ctx.limited) return null;
        if (ctx.result == .crossing) return .crossing;
        if (ctx.result == .contact) overall = .contact;
    }
    return overall;
}

test "issue #123: nested hole inside another hole is classified as overlapping_holes at 90, 200, and 500 holes" {
    const a = std.testing.allocator;
    const outer = [_]V3{ .{ -1, -1, 0 }, .{ 80, -1, 0 }, .{ 80, 80, 0 }, .{ -1, 80, 0 } };
    for ([_]usize{ 3, 60, 90, 200, 500 }) |count| {
        const rings = try a.alloc([4]V3, count + 1);
        defer a.free(rings);
        const holes = try a.alloc([]const V3, count + 1);
        defer a.free(holes);
        for (0..count) |i| {
            const x = 2.0 * @as(f64, @floatFromInt(i % 25)) + 0.5;
            const y = 2.0 * @as(f64, @floatFromInt(i / 25)) + 0.5;
            rings[i] = .{ .{ x, y, 0 }, .{ x + 1, y, 0 }, .{ x + 1, y + 1, 0 }, .{ x, y + 1, 0 } };
            holes[i] = &rings[i];
        }
        // Nested hole strictly inside hole #0 [0.5, 1.5] x [0.5, 1.5].
        rings[count] = .{ .{ 0.75, 0.75, 0 }, .{ 1.25, 0.75, 0 }, .{ 1.25, 1.25, 0 }, .{ 0.75, 1.25, 0 } };
        holes[count] = &rings[count];

        var budget: Budget = .{};
        const res = configuration(&outer, holes, .{}, &budget);
        try std.testing.expectEqual(diagnostics.Detail.overlapping_holes, res.detail);
        try std.testing.expectEqual(count + 1, res.ring);
        try std.testing.expectEqual(diagnostics.Origin.model, diagnostics.origin(.profile_void_fallback, res.detail));
    }
}

test "issue #123: nested 32-vertex round hole among 90 and 200 disjoint round holes classifies as overlapping_holes" {
    const a = std.testing.allocator;
    const outer = [_]V3{ .{ -2, -2, 0 }, .{ 60, -2, 0 }, .{ 60, 60, 0 }, .{ -2, 60, 0 } };
    for ([_]usize{ 90, 200 }) |count| {
        const rings = try a.alloc([32]V3, count + 1);
        defer a.free(rings);
        const holes = try a.alloc([]const V3, count + 1);
        defer a.free(holes);
        for (0..count) |i| {
            const cx = 2.0 * @as(f64, @floatFromInt(i % 25)) + 1.0;
            const cy = 2.0 * @as(f64, @floatFromInt(i / 25)) + 1.0;
            for (0..32) |k| {
                const theta = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / 32.0;
                rings[i][k] = .{ cx + 0.5 * @cos(theta), cy + 0.5 * @sin(theta), 0 };
            }
            holes[i] = &rings[i];
        }
        // Concentric r=0.25 circle inside hole #0 at (1, 1).
        for (0..32) |k| {
            const theta = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / 32.0;
            rings[count][k] = .{ 1.0 + 0.25 * @cos(theta), 1.0 + 0.25 * @sin(theta), 0 };
        }
        holes[count] = &rings[count];

        var budget: Budget = .{};
        const res = configuration(&outer, holes, .{}, &budget);
        try std.testing.expectEqual(diagnostics.Detail.overlapping_holes, res.detail);
        try std.testing.expectEqual(count + 1, res.ring);
        try std.testing.expectEqual(diagnostics.Origin.model, diagnostics.origin(.profile_void_fallback, res.detail));
    }
}
