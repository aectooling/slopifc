//! O(H log H) / O(N log N) spatial-indexed multi-hole validation, bridging,
//! and ear-clipping triangulation.
//!
//! Replaces O(H^2) hole-in-hole validation, O(H^3) greedy all-pairs bridging,
//! and O(N^2) ear blocking with flat 2D AABB BVHs + doubly-linked O(1) hole
//! splicing + Eberly rightmost-first +X visibility bridging.

const std = @import("std");
const convex_loop = @import("convex_loop.zig");
const render_rounding = @import("render_rounding.zig");

const Point = [2]f64;
const minF64 = render_rounding.minF64;
const maxF64 = render_rounding.maxF64;
const none = std.math.maxInt(u32);

pub const Error = error{ OutOfMemory, InvalidPolygon, MeshTooLarge };

/// Generous work ceiling for O((N + H) log N) spatial bridging + ear clipping
/// so valid 2,000+ round-hole slabs succeed while pathological inputs remain
/// strictly bounded and responsive to cooperative cancellation.
const max_spatial_work: usize = 32_000_000;

const WorkBudget = struct {
    left: usize = max_spatial_work,
    since_cancel_check: usize = 0,

    inline fn spend(self: *WorkBudget, amount: usize) Error!void {
        if (amount > self.left) return error.MeshTooLarge;
        self.left -= amount;
        self.since_cancel_check += amount;
        if (self.since_cancel_check >= 4096) {
            self.since_cancel_check = 0;
            if (@import("planar_boolean.zig").cancellation) |token| {
                if (token.load(.monotonic) != 0) return error.OutOfMemory;
            }
        }
    }

    inline fn checkCancelled() Error!void {
        if (@import("planar_boolean.zig").cancellation) |token| {
            if (token.load(.monotonic) != 0) return error.OutOfMemory;
        }
    }
};

pub const DefectKind = enum {
    valid,
    degenerate_ring,
    self_intersecting_loop,
    hole_outside_boundary,
    overlapping_holes,
};

pub const DomainCheck = struct {
    kind: DefectKind,
    /// 0 for outer boundary, 1..H for hole index (1-based).
    ring: usize = 0,
};

pub const Bounds = struct {
    lo: Point = .{ std.math.inf(f64), std.math.inf(f64) },
    hi: Point = .{ -std.math.inf(f64), -std.math.inf(f64) },

    pub inline fn include(self: *Bounds, p: Point) void {
        self.lo[0] = minF64(self.lo[0], p[0]);
        self.lo[1] = minF64(self.lo[1], p[1]);
        self.hi[0] = maxF64(self.hi[0], p[0]);
        self.hi[1] = maxF64(self.hi[1], p[1]);
    }

    pub inline fn merge(self: *Bounds, other: Bounds) void {
        self.lo[0] = minF64(self.lo[0], other.lo[0]);
        self.lo[1] = minF64(self.lo[1], other.lo[1]);
        self.hi[0] = maxF64(self.hi[0], other.hi[0]);
        self.hi[1] = maxF64(self.hi[1], other.hi[1]);
    }

    pub inline fn overlaps(a: Bounds, b: Bounds, tol: f64) bool {
        return a.hi[0] >= b.lo[0] - tol and b.hi[0] >= a.lo[0] - tol and
            a.hi[1] >= b.lo[1] - tol and b.hi[1] >= a.lo[1] - tol;
    }

    pub inline fn containsPoint(self: Bounds, p: Point, tol: f64) bool {
        return p[0] >= self.lo[0] - tol and p[0] <= self.hi[0] + tol and
            p[1] >= self.lo[1] - tol and p[1] <= self.hi[1] + tol;
    }
};

/// Flat 2D AABB BVH with iterative traversal (bounded depth, no recursion overflow).
pub const Bvh2D = struct {
    const leaf_size: u32 = 4;
    const max_depth: u8 = 64;

    pub const Item = struct {
        bounds: Bounds,
        id: u32,
        centroid: Point,
    };

    pub const Node = struct {
        bounds: Bounds,
        /// If count == 0: left child index (right child is first + 1).
        /// If count > 0: start index into `ids`.
        first: u32,
        count: u32,
    };

    nodes: []Node = &.{},
    ids: []u32 = &.{},

    pub fn deinit(self: *Bvh2D, alloc: std.mem.Allocator) void {
        if (self.nodes.len != 0) alloc.free(self.nodes);
        if (self.ids.len != 0) alloc.free(self.ids);
        self.* = .{};
    }

    pub fn build(alloc: std.mem.Allocator, items: []Item) error{OutOfMemory}!Bvh2D {
        if (items.len == 0) return .{};
        const max_nodes = std.math.mul(usize, items.len, 2) catch return error.OutOfMemory;
        var nodes: std.ArrayListUnmanaged(Node) = try .initCapacity(alloc, max_nodes);
        errdefer nodes.deinit(alloc);

        const Range = struct { node_idx: u32, start: usize, end: usize, depth: u8 };
        var stack: [128]Range = undefined;
        var sp: usize = 0;

        nodes.appendAssumeCapacity(.{ .bounds = .{}, .first = 0, .count = 0 });
        stack[0] = .{ .node_idx = 0, .start = 0, .end = items.len, .depth = 0 };
        sp = 1;

        while (sp > 0) {
            sp -= 1;
            const job = stack[sp];
            const slice = items[job.start..job.end];
            var box: Bounds = .{};
            var cbox: Bounds = .{};
            for (slice) |it| {
                box.merge(it.bounds);
                cbox.include(it.centroid);
            }
            if (slice.len <= leaf_size or job.depth >= max_depth or sp + 2 > stack.len) {
                nodes.items[job.node_idx] = .{
                    .bounds = box,
                    .first = @intCast(job.start),
                    .count = @intCast(slice.len),
                };
                continue;
            }
            const dx = cbox.hi[0] - cbox.lo[0];
            const dy = cbox.hi[1] - cbox.lo[1];
            const axis: usize = if (dx >= dy) 0 else 1;
            const mid_val = (cbox.lo[axis] + cbox.hi[axis]) * 0.5;

            var i: usize = 0;
            var j: usize = slice.len;
            while (i < j) {
                if (slice[i].centroid[axis] < mid_val) {
                    i += 1;
                } else {
                    j -= 1;
                    std.mem.swap(Item, &slice[i], &slice[j]);
                }
            }
            if (i == 0 or i == slice.len) {
                // Degenerate centroid split: partition evenly.
                i = slice.len / 2;
            }

            const left_idx: u32 = @intCast(nodes.items.len);
            nodes.appendAssumeCapacity(.{ .bounds = .{}, .first = 0, .count = 0 });
            nodes.appendAssumeCapacity(.{ .bounds = .{}, .first = 0, .count = 0 });
            nodes.items[job.node_idx] = .{
                .bounds = box,
                .first = left_idx,
                .count = 0,
            };
            stack[sp] = .{ .node_idx = left_idx + 1, .start = job.start + i, .end = job.end, .depth = job.depth + 1 };
            sp += 1;
            stack[sp] = .{ .node_idx = left_idx, .start = job.start, .end = job.start + i, .depth = job.depth + 1 };
            sp += 1;
        }

        const ids = try alloc.alloc(u32, items.len);
        errdefer alloc.free(ids);
        for (items, ids) |it, *dst| dst.* = it.id;
        return .{
            .nodes = try nodes.toOwnedSlice(alloc),
            .ids = ids,
        };
    }

    pub fn queryBounds(
        self: *const Bvh2D,
        query: Bounds,
        tol: f64,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), u32) bool,
    ) void {
        if (self.nodes.len == 0) return;
        var stack: [128]u32 = undefined;
        var sp: usize = 1;
        stack[0] = 0;
        while (sp > 0) {
            sp -= 1;
            const node = self.nodes[stack[sp]];
            if (!node.bounds.overlaps(query, tol)) continue;
            if (node.count != 0) {
                for (self.ids[node.first..][0..node.count]) |id| {
                    if (!callback(ctx, id)) return;
                }
            } else {
                stack[sp] = node.first + 1;
                sp += 1;
                stack[sp] = node.first;
                sp += 1;
            }
        }
    }
};

inline fn orient(a: Point, b: Point, c: Point) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

inline fn distanceSquared(a: Point, b: Point) f64 {
    const x = a[0] - b[0];
    const y = a[1] - b[1];
    return x * x + y * y;
}

inline fn pointOnSegment(tol: f64, p: Point, a: Point, b: Point) bool {
    if (@abs(orient(a, b, p)) > tol) return false;
    return p[0] >= minF64(a[0], b[0]) - tol and p[0] <= maxF64(a[0], b[0]) + tol and
        p[1] >= minF64(a[1], b[1]) - tol and p[1] <= maxF64(a[1], b[1]) + tol;
}

fn segmentsTouch(tol: f64, a: Point, b: Point, c: Point, d: Point) bool {
    if (maxF64(a[0], b[0]) < minF64(c[0], d[0]) - tol or
        maxF64(c[0], d[0]) < minF64(a[0], b[0]) - tol or
        maxF64(a[1], b[1]) < minF64(c[1], d[1]) - tol or
        maxF64(c[1], d[1]) < minF64(a[1], b[1]) - tol) return false;
    if (pointOnSegment(tol, a, c, d) or pointOnSegment(tol, b, c, d) or
        pointOnSegment(tol, c, a, b) or pointOnSegment(tol, d, a, b)) return true;
    const ab_c = orient(a, b, c);
    const ab_d = orient(a, b, d);
    const cd_a = orient(c, d, a);
    const cd_b = orient(c, d, b);
    return ((ab_c > 0 and ab_d < 0) or (ab_c < 0 and ab_d > 0)) and
        ((cd_a > 0 and cd_b < 0) or (cd_a < 0 and cd_b > 0));
}

fn signedArea(points: []const Point) f64 {
    var sum: f64 = 0;
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        sum += p[0] * q[1] - q[0] * p[1];
    }
    return sum * 0.5;
}

fn pointInsideLoop(tol: f64, p: Point, poly: []const Point) bool {
    var inside = false;
    for (poly, 0..) |a, i| {
        const b = poly[(i + 1) % poly.len];
        if (pointOnSegment(tol, p, a, b)) return false;
        if ((a[1] > p[1]) != (b[1] > p[1])) {
            const x = (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0];
            if (p[0] < x) inside = !inside;
        }
    }
    return inside;
}

/// O(V log V) spatial simplicity check for a non-convex 2D ring.
pub fn isSimpleLoopSweep(alloc: std.mem.Allocator, tol: f64, poly: []const Point) error{OutOfMemory}!bool {
    if (poly.len < 3) return false;
    if (convex_loop.weakConvexWinding(poly) != null) return true;
    for (poly, 0..) |a, i| {
        const b = poly[(i + 1) % poly.len];
        const c = poly[(i + 2) % poly.len];
        if (distanceSquared(a, b) == 0 or
            (@abs(orient(a, b, c)) <= tol and
                (b[0] - a[0]) * (c[0] - b[0]) + (b[1] - a[1]) * (c[1] - b[1]) <= 0)) return false;
    }
    if (poly.len <= 32) {
        for (poly, 0..) |a, i| {
            const b = poly[(i + 1) % poly.len];
            for (i + 1..poly.len) |j| {
                if (j == i + 1 or (i == 0 and j == poly.len - 1)) continue;
                if (segmentsTouch(tol, a, b, poly[j], poly[(j + 1) % poly.len])) return false;
            }
        }
        return true;
    }
    // Index all edges in a 2D BVH so vertical/horizontal combs also stay O(V log V).
    const items = try alloc.alloc(Bvh2D.Item, poly.len);
    defer alloc.free(items);
    for (poly, 0..) |a, i| {
        const b = poly[(i + 1) % poly.len];
        var box: Bounds = .{};
        box.include(a);
        box.include(b);
        items[i] = .{
            .bounds = box,
            .id = @intCast(i),
            .centroid = .{ (a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5 },
        };
    }
    var bvh = try Bvh2D.build(alloc, items);
    defer bvh.deinit(alloc);

    const Ctx = struct {
        poly: []const Point,
        tol: f64,
        i: usize,
        ni: usize,
        a: Point,
        b: Point,
        hit: bool = false,
    };
    for (poly, 0..) |a, i| {
        const ni = (i + 1) % poly.len;
        const b = poly[ni];
        var qbox: Bounds = .{};
        qbox.include(a);
        qbox.include(b);
        var ctx: Ctx = .{ .poly = poly, .tol = tol, .i = i, .ni = ni, .a = a, .b = b };
        bvh.queryBounds(qbox, tol, &ctx, struct {
            fn visit(c: *Ctx, j_u32: u32) bool {
                const j: usize = j_u32;
                if (j <= c.i) return true;
                const nj = (j + 1) % c.poly.len;
                if (j == c.ni or nj == c.i) return true;
                if (segmentsTouch(c.tol, c.a, c.b, c.poly[j], c.poly[nj])) {
                    c.hit = true;
                    return false;
                }
                return true;
            }
        }.visit);
        if (ctx.hit) return false;
    }
    return true;
}

const LoopMeta = struct {
    start: usize,
    len: usize,
    reverse: bool,
    bounds: Bounds,
    /// Index within loop (in oriented CCW/CW traversal order) of rightmost vertex.
    rightmost_local: usize,
    rightmost_pt: Point,

    inline fn vid(self: LoopMeta, i: usize) u32 {
        return @intCast(self.start + if (self.reverse) self.len - 1 - i else i);
    }

    inline fn slice(self: LoopMeta, points: []const Point) []const Point {
        return points[self.start..][0..self.len];
    }
};

fn innerCircle(tol: f64, outer: []const Point, clockwise: bool) ?struct { center: Point, radius2: f64 } {
    var center: Point = .{ 0, 0 };
    const inv_len = 1.0 / @as(f64, @floatFromInt(outer.len));
    for (outer) |p| {
        center[0] += p[0] * inv_len;
        center[1] += p[1] * inv_len;
    }
    var radius2 = std.math.inf(f64);
    for (outer, 0..) |a, i| {
        const b = outer[(i + 1) % outer.len];
        const length2 = distanceSquared(a, b);
        const cross = orient(a, b, center);
        if (!std.math.isFinite(length2) or length2 <= 0 or
            !std.math.isFinite(cross) or (if (clockwise) cross >= 0 else cross <= 0)) return null;
        const length = @sqrt(length2);
        const d = @abs(cross) / length - tol / length - tol;
        if (!std.math.isFinite(d) or d <= 0) return null;
        radius2 = minF64(radius2, d * d);
    }
    radius2 *= 1.0 - 1e-12;
    return if (std.math.isFinite(radius2) and radius2 > 0) .{ .center = center, .radius2 = radius2 } else null;
}

inline fn smallPairCount(a_len: usize, b_len: usize, comptime limit: usize) bool {
    return (a_len *| b_len) <= limit;
}

/// Check if two loops share any intersecting/touching edges.
fn loopsEdgesTouch(alloc: std.mem.Allocator, tol: f64, a: []const Point, b: []const Point) error{OutOfMemory}!bool {
    if (smallPairCount(a.len, b.len, 1024)) {
        for (a, 0..) |p0, ai| {
            const p1 = a[(ai + 1) % a.len];
            for (b, 0..) |q0, bi| {
                if (segmentsTouch(tol, p0, p1, q0, b[(bi + 1) % b.len])) return true;
            }
        }
        return false;
    }
    // Larger rings: build BVH over shorter ring's edges, query longer ring.
    const small = if (a.len <= b.len) a else b;
    const large = if (a.len <= b.len) b else a;
    const items = try alloc.alloc(Bvh2D.Item, small.len);
    defer alloc.free(items);
    for (small, 0..) |p0, i| {
        const p1 = small[(i + 1) % small.len];
        var box: Bounds = .{};
        box.include(p0);
        box.include(p1);
        items[i] = .{ .bounds = box, .id = @intCast(i), .centroid = .{ (p0[0] + p1[0]) * 0.5, (p0[1] + p1[1]) * 0.5 } };
    }
    var bvh = try Bvh2D.build(alloc, items);
    defer bvh.deinit(alloc);

    const Ctx = struct { small: []const Point, tol: f64, q0: Point, q1: Point, hit: bool = false };
    for (large, 0..) |q0, i| {
        const q1 = large[(i + 1) % large.len];
        var qbox: Bounds = .{};
        qbox.include(q0);
        qbox.include(q1);
        var ctx: Ctx = .{ .small = small, .tol = tol, .q0 = q0, .q1 = q1 };
        bvh.queryBounds(qbox, tol, &ctx, struct {
            fn visit(c: *Ctx, idx: u32) bool {
                const p0 = c.small[idx];
                const p1 = c.small[(idx + 1) % c.small.len];
                if (segmentsTouch(c.tol, p0, p1, c.q0, c.q1)) {
                    c.hit = true;
                    return false;
                }
                return true;
            }
        }.visit);
        if (ctx.hit) return true;
    }
    return false;
}

/// O(H log H) spatial domain validation for outer + H holes.
/// Cleanly distinguishes invalid hole placement/nesting from engine limits.
pub fn validateDomainSpatial(
    alloc: std.mem.Allocator,
    tol: f64,
    points: []const Point,
    outer_len: usize,
    hole_lens: []const usize,
) error{OutOfMemory}!DomainCheck {
    const res = try buildAndValidateLoops(alloc, tol, points, outer_len, hole_lens);
    if (res.loops) |loops| alloc.free(loops);
    return res.check;
}

const ValidatedResult = struct {
    check: DomainCheck,
    loops: ?[]LoopMeta = null,
};

fn buildAndValidateLoops(
    alloc: std.mem.Allocator,
    tol: f64,
    points: []const Point,
    outer_len: usize,
    hole_lens: []const usize,
) error{OutOfMemory}!ValidatedResult {
    if (outer_len < 3 or hole_lens.len == 0) return .{ .check = .{ .kind = .degenerate_ring, .ring = 0 } };
    const loop_count = hole_lens.len + 1;
    const loops = try alloc.alloc(LoopMeta, loop_count);
    errdefer alloc.free(loops);

    var offset: usize = 0;
    var outer_convex = false;
    for (loops, 0..) |*loop, i| {
        const len = if (i == 0) outer_len else hole_lens[i - 1];
        if (len < 3 or offset + len > points.len) {
            alloc.free(loops);
            return .{ .check = .{ .kind = .degenerate_ring, .ring = i } };
        }
        const poly = points[offset..][0..len];
        var bounds: Bounds = .{};
        for (poly) |p| {
            if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) {
                alloc.free(loops);
                return .{ .check = .{ .kind = .degenerate_ring, .ring = i } };
            }
            bounds.include(p);
        }
        const winding = signedArea(poly);
        if (!std.math.isFinite(winding) or @abs(winding) <= tol) {
            alloc.free(loops);
            return .{ .check = .{ .kind = .degenerate_ring, .ring = i } };
        }
        const convex = convex_loop.weakConvexWinding(poly) != null;
        if (i == 0) outer_convex = convex;
        if (!convex and !try isSimpleLoopSweep(alloc, tol, poly)) {
            alloc.free(loops);
            return .{ .check = .{ .kind = .self_intersecting_loop, .ring = i } };
        }
        const reverse = if (i == 0) winding < 0 else winding > 0;
        var rm_local: usize = 0;
        var rm_pt = poly[if (reverse) len - 1 else 0];
        for (1..len) |k| {
            const p = poly[if (reverse) len - 1 - k else k];
            if (p[0] > rm_pt[0] or (p[0] == rm_pt[0] and p[1] > rm_pt[1])) {
                rm_pt = p;
                rm_local = k;
            }
        }
        loop.* = .{
            .start = offset,
            .len = len,
            .reverse = reverse,
            .bounds = bounds,
            .rightmost_local = rm_local,
            .rightmost_pt = rm_pt,
        };
        offset += len;
    }
    if (offset != points.len) {
        alloc.free(loops);
        return .{ .check = .{ .kind = .degenerate_ring, .ring = 0 } };
    }

    // 1. Validate every hole strictly inside outer boundary.
    const outer = loops[0];
    const outer_pts = outer.slice(points);
    const circle = if (outer_convex) innerCircle(tol, outer_pts, outer.reverse) else null;

    var outer_edge_bvh: Bvh2D = .{};
    defer outer_edge_bvh.deinit(alloc);
    var built_outer_bvh = false;

    for (loops[1..], 1..) |hole, h_ring| {
        // Fast AABB reject: hole outside outer's bounding box.
        if (hole.bounds.lo[0] < outer.bounds.lo[0] - tol or hole.bounds.hi[0] > outer.bounds.hi[0] + tol or
            hole.bounds.lo[1] < outer.bounds.lo[1] - tol or hole.bounds.hi[1] > outer.bounds.hi[1] + tol)
        {
            alloc.free(loops);
            return .{ .check = .{ .kind = .hole_outside_boundary, .ring = h_ring } };
        }
        const hp = hole.slice(points);
        var certified = false;
        if (circle) |c| {
            // If all 4 AABB corners are inside innerCircle, every point is inside.
            const corners = [4]Point{
                .{ hole.bounds.lo[0], hole.bounds.lo[1] },
                .{ hole.bounds.hi[0], hole.bounds.lo[1] },
                .{ hole.bounds.hi[0], hole.bounds.hi[1] },
                .{ hole.bounds.lo[0], hole.bounds.hi[1] },
            };
            certified = true;
            for (corners) |corner| {
                if (!(distanceSquared(corner, c.center) < c.radius2)) {
                    certified = false;
                    break;
                }
            }
            if (!certified) {
                certified = true;
                for (hp) |v| {
                    if (!(distanceSquared(v, c.center) < c.radius2)) {
                        certified = false;
                        break;
                    }
                }
            }
        }
        // For high-aspect convex outer rings (e.g. 400x5 slabs), check the
        // hole's AABB directly against each supporting half-plane of `outer`.
        if (!certified and outer_convex and outer_pts.len <= 32) {
            certified = boxStrictlyInsideConvexOuter(tol, hole.bounds, outer_pts, outer.reverse);
        }
        if (!certified) {
            if (outer_pts.len > 32 and !built_outer_bvh) {
                const eitems = try alloc.alloc(Bvh2D.Item, outer_pts.len);
                defer alloc.free(eitems);
                for (outer_pts, 0..) |a, ei| {
                    const b = outer_pts[(ei + 1) % outer_pts.len];
                    var eb: Bounds = .{};
                    eb.include(a);
                    eb.include(b);
                    eitems[ei] = .{ .bounds = eb, .id = @intCast(ei), .centroid = .{ (a[0] + b[0]) * 0.5, (a[1] + b[1]) * 0.5 } };
                }
                outer_edge_bvh = try Bvh2D.build(alloc, eitems);
                built_outer_bvh = true;
            }
            const is_in = if (built_outer_bvh)
                pointInsideOuterBvh(tol, hp[0], outer_pts, &outer_edge_bvh, outer.bounds)
            else
                pointInsideLoop(tol, hp[0], outer_pts);
            if (!is_in) {
                alloc.free(loops);
                return .{ .check = .{ .kind = .hole_outside_boundary, .ring = h_ring } };
            }
            const touches = if (built_outer_bvh)
                holeTouchesOuterBvh(tol, hp, outer_pts, &outer_edge_bvh)
            else
                try loopsEdgesTouch(alloc, tol, outer_pts, hp);
            if (touches) {
                alloc.free(loops);
                return .{ .check = .{ .kind = .hole_outside_boundary, .ring = h_ring } };
            }
        }
    }

    // 2. O(H log H) hole-vs-hole overlap & nesting check via 2D AABB BVH.
    if (hole_lens.len > 1) {
        const hole_items = try alloc.alloc(Bvh2D.Item, hole_lens.len);
        defer alloc.free(hole_items);
        for (loops[1..], 0..) |hole, hi| {
            hole_items[hi] = .{
                .bounds = hole.bounds,
                .id = @intCast(hi),
                .centroid = .{ (hole.bounds.lo[0] + hole.bounds.hi[0]) * 0.5, (hole.bounds.lo[1] + hole.bounds.hi[1]) * 0.5 },
            };
        }
        var hole_bvh = try Bvh2D.build(alloc, hole_items);
        defer hole_bvh.deinit(alloc);

        const PairCtx = struct {
            alloc: std.mem.Allocator,
            tol: f64,
            points: []const Point,
            loops: []const LoopMeta,
            current: usize,
            overlap_ring: usize = 0,
            oom: bool = false,
        };

        for (loops[1..], 0..) |hole, hi| {
            var pctx: PairCtx = .{
                .alloc = alloc,
                .tol = tol,
                .points = points,
                .loops = loops[1..],
                .current = hi,
            };
            hole_bvh.queryBounds(hole.bounds, tol, &pctx, struct {
                fn visit(c: *PairCtx, other_u32: u32) bool {
                    const oi: usize = other_u32;
                    if (oi <= c.current) return true;
                    if (!c.loops[c.current].bounds.overlaps(c.loops[oi].bounds, c.tol)) return true;
                    const a = c.loops[c.current].slice(c.points);
                    const b = c.loops[oi].slice(c.points);
                    const touch = loopsEdgesTouch(c.alloc, c.tol, a, b) catch {
                        c.oom = true;
                        return false;
                    };
                    if (touch or pointInsideLoop(c.tol, a[0], b) or pointInsideLoop(c.tol, b[0], a)) {
                        c.overlap_ring = oi + 1;
                        return false;
                    }
                    return true;
                }
            }.visit);
            if (pctx.oom) return error.OutOfMemory;
            if (pctx.overlap_ring != 0) {
                alloc.free(loops);
                return .{ .check = .{ .kind = .overlapping_holes, .ring = pctx.overlap_ring } };
            }
        }
    }

    return .{ .check = .{ .kind = .valid }, .loops = loops };
}

fn boxStrictlyInsideConvexOuter(tol: f64, box: Bounds, outer: []const Point, clockwise: bool) bool {
    const sign: f64 = if (clockwise) -1.0 else 1.0;
    for (outer, 0..) |a, i| {
        const b = outer[(i + 1) % outer.len];
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        if (!std.math.isFinite(len2) or len2 <= 0) return false;
        // Inward normal for oriented edge a->b is sign * (-dy, dx).
        const nx = -dy * sign;
        const ny = dx * sign;
        const worst: Point = .{
            if (nx >= 0) box.lo[0] else box.hi[0],
            if (ny >= 0) box.lo[1] else box.hi[1],
        };
        const cross = orient(a, b, worst) * sign;
        const margin = tol * (@sqrt(len2) + 1.0);
        if (!std.math.isFinite(cross) or cross <= margin) return false;
    }
    return true;
}

fn pointInsideOuterBvh(tol: f64, p: Point, outer: []const Point, bvh: *const Bvh2D, outer_bounds: Bounds) bool {
    const Ctx = struct { outer: []const Point, tol: f64, p: Point, inside: bool = false, on_edge: bool = false };
    var ctx: Ctx = .{ .outer = outer, .tol = tol, .p = p };
    const ray_box: Bounds = .{
        .lo = .{ p[0] - tol, p[1] - tol },
        .hi = .{ outer_bounds.hi[0] + tol, p[1] + tol },
    };
    bvh.queryBounds(ray_box, tol, &ctx, struct {
        fn visit(c: *Ctx, idx: u32) bool {
            const a = c.outer[idx];
            const b = c.outer[(idx + 1) % c.outer.len];
            if (pointOnSegment(c.tol, c.p, a, b)) {
                c.on_edge = true;
                return false;
            }
            if ((a[1] > c.p[1]) != (b[1] > c.p[1])) {
                const x = (b[0] - a[0]) * (c.p[1] - a[1]) / (b[1] - a[1]) + a[0];
                if (c.p[0] < x) c.inside = !c.inside;
            }
            return true;
        }
    }.visit);
    return !ctx.on_edge and ctx.inside;
}

fn holeTouchesOuterBvh(tol: f64, hole: []const Point, outer: []const Point, bvh: *const Bvh2D) bool {
    const Ctx = struct { outer: []const Point, tol: f64, q0: Point, q1: Point, hit: bool = false };
    for (hole, 0..) |q0, i| {
        const q1 = hole[(i + 1) % hole.len];
        var qbox: Bounds = .{};
        qbox.include(q0);
        qbox.include(q1);
        var ctx: Ctx = .{ .outer = outer, .tol = tol, .q0 = q0, .q1 = q1 };
        bvh.queryBounds(qbox, tol, &ctx, struct {
            fn visit(c: *Ctx, idx: u32) bool {
                const a = c.outer[idx];
                const b = c.outer[(idx + 1) % c.outer.len];
                if (segmentsTouch(c.tol, a, b, c.q0, c.q1)) {
                    c.hit = true;
                    return false;
                }
                return true;
            }
        }.visit);
        if (ctx.hit) return true;
    }
    return false;
}

/// Check if target `b` lies strictly inside the interior material wedge at ring node `node`.
inline fn inConeLinked(tol: f64, points: []const Point, vid: []const u32, prev: []const u32, next: []const u32, node: u32, target: Point) bool {
    const a = points[vid[node]];
    const p = points[vid[prev[node]]];
    const n = points[vid[next[node]]];
    // Ring is CCW (material on left of prev -> a -> next).
    if (orient(p, a, n) >= -tol) {
        // Convex or straight corner: target must be strictly left of both edges.
        return orient(a, target, p) > tol and orient(target, a, n) > tol;
    }
    // Reflex corner: target is inside wedge iff NOT inside the exterior wedge.
    return !(orient(a, target, n) >= -tol and orient(target, a, p) >= -tol);
}

inline fn pointInTriangleClosed(tol: f64, p: Point, a: Point, b: Point, c: Point) bool {
    // Handles either orientation of (a, b, c).
    const area2 = orient(a, b, c);
    if (area2 >= 0) {
        return orient(a, b, p) >= -tol and orient(b, c, p) >= -tol and orient(c, a, p) >= -tol;
    } else {
        return orient(a, b, p) <= tol and orient(b, c, p) <= tol and orient(c, a, p) <= tol;
    }
}

/// O((N + H) log N) spatial-indexed multi-hole bridging + ear-clipping triangulation.
/// Returns triangle triples indexing into `points` (outer concatenated with holes).
pub fn triangulateSpatial(
    comptime tol: f64,
    alloc: std.mem.Allocator,
    points: []const Point,
    outer_len: usize,
    hole_lens: []const usize,
) Error![][3]u32 {
    try WorkBudget.checkCancelled();
    var work: WorkBudget = .{};
    const total_points = points.len;
    const cap = std.math.add(usize, total_points, std.math.mul(usize, hole_lens.len, 2) catch return error.MeshTooLarge) catch return error.MeshTooLarge;
    if (cap > std.math.maxInt(u32)) return error.MeshTooLarge;

    const validated = try buildAndValidateLoops(alloc, tol, points, outer_len, hole_lens);
    if (validated.check.kind != .valid) return error.InvalidPolygon;
    const loops = validated.loops.?;
    defer alloc.free(loops);
    try WorkBudget.checkCancelled();

    // 1. Sort holes by decreasing rightmost X (Eberly's theorem).
    const hole_order = try alloc.alloc(u32, hole_lens.len);
    defer alloc.free(hole_order);
    for (hole_order, 0..) |*slot, i| slot.* = @intCast(i + 1);
    std.sort.pdq(u32, hole_order, loops, struct {
        fn less(ls: []const LoopMeta, a: u32, b: u32) bool {
            const pa = ls[a].rightmost_pt;
            const pb = ls[b].rightmost_pt;
            if (pa[0] != pb[0]) return pa[0] > pb[0];
            if (pa[1] != pb[1]) return pa[1] > pb[1];
            return a < b;
        }
    }.less);

    // 2. Doubly-linked ring storage (O(1) hole splice) + vertex->node list.
    const vid = try alloc.alloc(u32, cap);
    defer alloc.free(vid);
    const prev = try alloc.alloc(u32, cap);
    defer alloc.free(prev);
    const next = try alloc.alloc(u32, cap);
    defer alloc.free(next);
    const vert_head = try alloc.alloc(u32, total_points);
    defer alloc.free(vert_head);
    @memset(vert_head, none);
    const same_vid_next = try alloc.alloc(u32, cap);
    defer alloc.free(same_vid_next);
    @memset(same_vid_next, none);

    // Initialize ring with CCW outer loop.
    var node_count: u32 = @intCast(outer_len);
    for (0..outer_len) |i| {
        const v = loops[0].vid(i);
        vid[i] = v;
        prev[i] = @intCast(if (i == 0) outer_len - 1 else i - 1);
        next[i] = @intCast((i + 1) % outer_len);
        same_vid_next[i] = vert_head[v];
        vert_head[v] = @intCast(i);
    }

    // 3. Build static edge BVH over all outer + hole edges (with per-loop active flag).
    const StaticEdge = struct { a: u32, b: u32, loop: u32 };
    const static_edges = try alloc.alloc(StaticEdge, total_points);
    defer alloc.free(static_edges);
    const edge_items = try alloc.alloc(Bvh2D.Item, total_points);
    defer alloc.free(edge_items);
    {
        var ei: usize = 0;
        for (loops, 0..) |loop, li| {
            for (0..loop.len) |k| {
                const a = loop.vid(k);
                const b = loop.vid((k + 1) % loop.len);
                static_edges[ei] = .{ .a = a, .b = b, .loop = @intCast(li) };
                var box: Bounds = .{};
                box.include(points[a]);
                box.include(points[b]);
                edge_items[ei] = .{
                    .bounds = box,
                    .id = @intCast(ei),
                    .centroid = .{ (points[a][0] + points[b][0]) * 0.5, (points[a][1] + points[b][1]) * 0.5 },
                };
                ei += 1;
            }
        }
    }
    var edge_bvh = try Bvh2D.build(alloc, edge_items);
    defer edge_bvh.deinit(alloc);

    const loop_active = try alloc.alloc(bool, loops.len);
    defer alloc.free(loop_active);
    @memset(loop_active, false);
    loop_active[0] = true;

    // 4. Build static vertex BVH over all input vertices (for O(log N) reflex search inside (M, I, P)).
    const vert_items = try alloc.alloc(Bvh2D.Item, total_points);
    defer alloc.free(vert_items);
    for (points, 0..) |p, vi| {
        vert_items[vi] = .{
            .bounds = .{ .lo = p, .hi = p },
            .id = @intCast(vi),
            .centroid = p,
        };
    }
    var vert_bvh = try Bvh2D.build(alloc, vert_items);
    defer vert_bvh.deinit(alloc);

    // 5. Bentley-Saxe logarithmic BVH tiers for dynamic bridge segments.
    // Provides O(log^2 H) worst-case +X ray queries even when all holes lie
    // along a single horizontal row (where a 1D Y-bucket degrades to O(H^2)).
    const tail_size: usize = 16;
    const Bridge = struct { a: u32, b: u32, bounds: Bounds };
    var bridges: std.ArrayListUnmanaged(Bridge) = try .initCapacity(alloc, hole_lens.len);
    defer bridges.deinit(alloc);
    var tier_bvhs: [18]Bvh2D = @splat(.{});
    defer for (&tier_bvhs) |*tier| tier.deinit(alloc);
    var indexed_bridges: usize = 0;

    // 6. Bridge each hole from right to left in O(log^2 H + log N) per hole.
    for (hole_order) |loop_idx| {
        try work.spend(1);
        const hole = loops[loop_idx];
        const m_vid = hole.vid(hole.rightmost_local);
        const m = points[m_vid];

        // 6a. Cast +X horizontal ray from M to find closest hit on active boundary + bridges.
        const RayHit = struct {
            best_x: f64 = std.math.inf(f64),
            hit_p: u32 = none,
            other_p: u32 = none,
            vertex_hit: bool = false,

            fn testSegment(self: *@This(), pts: []const Point, a_id: u32, b_id: u32, origin: Point, eps: f64) void {
                const a = pts[a_id];
                const b = pts[b_id];
                const min_y = minF64(a[1], b[1]);
                const max_y = maxF64(a[1], b[1]);
                if (origin[1] < min_y - eps or origin[1] > max_y + eps) return;
                const max_x = maxF64(a[0], b[0]);
                if (max_x < origin[0] - eps) return;
                const min_x = minF64(a[0], b[0]);
                if (min_x > self.best_x + eps) return;

                if (@abs(a[1] - b[1]) <= eps) {
                    // Horizontal edge along the ray.
                    if (@abs(origin[1] - a[1]) > eps) return;
                    const near_id, const near_x = if (a[0] <= b[0]) .{ a_id, a[0] } else .{ b_id, b[0] };
                    const far_id = if (a[0] <= b[0]) b_id else a_id;
                    const hit_x = maxF64(near_x, origin[0]);
                    if (hit_x < self.best_x - eps or (@abs(hit_x - self.best_x) <= eps and !self.vertex_hit)) {
                        self.best_x = hit_x;
                        self.hit_p = if (near_x >= origin[0] - eps) near_id else far_id;
                        self.other_p = if (self.hit_p == a_id) b_id else a_id;
                        self.vertex_hit = true;
                    }
                    return;
                }

                // Check endpoint hits cleanly.
                if (@abs(origin[1] - a[1]) <= eps) {
                    if (a[0] >= origin[0] - eps and (a[0] < self.best_x - eps or (@abs(a[0] - self.best_x) <= eps and !self.vertex_hit))) {
                        self.best_x = a[0];
                        self.hit_p = a_id;
                        self.other_p = b_id;
                        self.vertex_hit = true;
                    }
                    return;
                }
                if (@abs(origin[1] - b[1]) <= eps) {
                    if (b[0] >= origin[0] - eps and (b[0] < self.best_x - eps or (@abs(b[0] - self.best_x) <= eps and !self.vertex_hit))) {
                        self.best_x = b[0];
                        self.hit_p = b_id;
                        self.other_p = a_id;
                        self.vertex_hit = true;
                    }
                    return;
                }

                // Strict interior crossing.
                if (origin[1] < min_y or origin[1] > max_y) return;
                const t = (origin[1] - a[1]) / (b[1] - a[1]);
                const x_hit = a[0] + t * (b[0] - a[0]);
                if (x_hit < origin[0] - eps) return;
                if (x_hit < self.best_x - eps) {
                    self.best_x = x_hit;
                    // Eberly's rule: pick endpoint with larger X.
                    if (a[0] >= b[0]) {
                        self.hit_p = a_id;
                        self.other_p = b_id;
                    } else {
                        self.hit_p = b_id;
                        self.other_p = a_id;
                    }
                    self.vertex_hit = false;
                }
            }
        };

        var ray: RayHit = .{};

        // Query static edge BVH along +X ray, tightening query max_x dynamically.
        if (edge_bvh.nodes.len != 0) {
            var stack: [128]u32 = undefined;
            var sp: usize = 1;
            stack[0] = 0;
            while (sp > 0) {
                try work.spend(1);
                sp -= 1;
                const node = edge_bvh.nodes[stack[sp]];
                if (m[1] < node.bounds.lo[1] - tol or m[1] > node.bounds.hi[1] + tol or
                    node.bounds.hi[0] < m[0] - tol or node.bounds.lo[0] > ray.best_x + tol) continue;
                if (node.count != 0) {
                    for (edge_bvh.ids[node.first..][0..node.count]) |eid| {
                        const se = static_edges[eid];
                        if (!loop_active[se.loop]) continue;
                        ray.testSegment(points, se.a, se.b, m, tol);
                    }
                } else {
                    // Visit left-most (closer X) child first to tighten ray.best_x faster.
                    const left = node.first;
                    const right = node.first + 1;
                    if (edge_bvh.nodes[left].bounds.lo[0] <= edge_bvh.nodes[right].bounds.lo[0]) {
                        stack[sp] = right;
                        sp += 1;
                        stack[sp] = left;
                        sp += 1;
                    } else {
                        stack[sp] = left;
                        sp += 1;
                        stack[sp] = right;
                        sp += 1;
                    }
                }
            }
        }

        // Query unindexed recent bridge tail (<= 15 segments) first to tighten best_x.
        for (bridges.items[indexed_bridges..]) |br| {
            try work.spend(1);
            if (m[1] < br.bounds.lo[1] - tol or m[1] > br.bounds.hi[1] + tol or
                br.bounds.hi[0] < m[0] - tol or br.bounds.lo[0] > ray.best_x + tol) continue;
            ray.testSegment(points, br.a, br.b, m, tol);
        }

        // Query each populated dynamic bridge BVH tier with dynamic best_x pruning.
        for (&tier_bvhs) |*tbvh| {
            if (tbvh.nodes.len == 0) continue;
            var stack: [128]u32 = undefined;
            var sp: usize = 1;
            stack[0] = 0;
            while (sp > 0) {
                try work.spend(1);
                sp -= 1;
                const node = tbvh.nodes[stack[sp]];
                if (m[1] < node.bounds.lo[1] - tol or m[1] > node.bounds.hi[1] + tol or
                    node.bounds.hi[0] < m[0] - tol or node.bounds.lo[0] > ray.best_x + tol) continue;
                if (node.count != 0) {
                    for (tbvh.ids[node.first..][0..node.count]) |bid| {
                        const br = bridges.items[bid];
                        ray.testSegment(points, br.a, br.b, m, tol);
                    }
                } else {
                    const left = node.first;
                    const right = node.first + 1;
                    if (tbvh.nodes[left].bounds.lo[0] <= tbvh.nodes[right].bounds.lo[0]) {
                        stack[sp] = right;
                        sp += 1;
                        stack[sp] = left;
                        sp += 1;
                    } else {
                        stack[sp] = left;
                        sp += 1;
                        stack[sp] = right;
                        sp += 1;
                    }
                }
            }
        }

        if (ray.hit_p == none or !std.math.isFinite(ray.best_x)) return error.InvalidPolygon;

        // 6b. Search active vertices inside triangle (M, I, P) via vertex BVH.
        const i_pt: Point = .{ ray.best_x, m[1] };
        const p_pt = points[ray.hit_p];
        var chosen_vid: u32 = ray.hit_p;

        if (!ray.vertex_hit or @abs(p_pt[1] - m[1]) > tol) {
            var tri_box: Bounds = .{};
            tri_box.include(m);
            tri_box.include(i_pt);
            tri_box.include(p_pt);

            const ReflexCtx = struct {
                points: []const Point,
                vid: []const u32,
                prev: []const u32,
                next: []const u32,
                vert_head: []const u32,
                same_vid_next: []const u32,
                m_vid: u32,
                hit_p: u32,
                m: Point,
                i_pt: Point,
                p_pt: Point,
                best_vid: u32 = none,
                best_dx: f64 = 0,
                best_abs_dy: f64 = std.math.inf(f64),
                best_dist2: f64 = std.math.inf(f64),
            };
            var rctx: ReflexCtx = .{
                .points = points,
                .vid = vid,
                .prev = prev,
                .next = next,
                .vert_head = vert_head,
                .same_vid_next = same_vid_next,
                .m_vid = m_vid,
                .hit_p = ray.hit_p,
                .m = m,
                .i_pt = i_pt,
                .p_pt = p_pt,
            };

            vert_bvh.queryBounds(tri_box, tol, &rctx, struct {
                fn visit(c: *ReflexCtx, v: u32) bool {
                    if (v == c.m_vid or v == c.hit_p) return true;
                    var node = c.vert_head[v];
                    if (node == none) return true; // Not in active ring yet.
                    const q = c.points[v];
                    if (!pointInTriangleClosed(tol, q, c.m, c.i_pt, c.p_pt)) return true;
                    // Check if vertex has an active ring occurrence whose material wedge sees M
                    // (or is reflex — any interior blocker vertex is reflex).
                    var eligible = false;
                    while (node != none) : (node = c.same_vid_next[node]) {
                        const a = c.points[c.vid[node]];
                        const pr = c.points[c.vid[c.prev[node]]];
                        const nx = c.points[c.vid[c.next[node]]];
                        if (orient(pr, a, nx) <= tol and inConeLinked(tol, c.points, c.vid, c.prev, c.next, node, c.m)) {
                            eligible = true;
                            break;
                        }
                    }
                    if (!eligible) return true;

                    const dx = maxF64(q[0] - c.m[0], 0);
                    const abs_dy = @abs(q[1] - c.m[1]);
                    const d2 = distanceSquared(c.m, q);
                    if (c.best_vid == none) {
                        c.best_vid = v;
                        c.best_dx = dx;
                        c.best_abs_dy = abs_dy;
                        c.best_dist2 = d2;
                    } else {
                        // Compare angle to +X ray: abs_dy / dx < best_abs_dy / best_dx
                        // <=> abs_dy * best_dx < best_abs_dy * dx
                        const lhs = abs_dy * c.best_dx;
                        const rhs = c.best_abs_dy * dx;
                        const angle_eps = 1e-12 * maxF64(lhs, rhs);
                        if (lhs + angle_eps < rhs or (@abs(lhs - rhs) <= angle_eps and d2 < c.best_dist2)) {
                            c.best_vid = v;
                            c.best_dx = dx;
                            c.best_abs_dy = abs_dy;
                            c.best_dist2 = d2;
                        }
                    }
                    return true;
                }
            }.visit);

            if (rctx.best_vid != none) chosen_vid = rctx.best_vid;
        }

        // 6c. Find the ring occurrence of `chosen_vid` whose material wedge contains M.
        var target_node: u32 = none;
        {
            var cur = vert_head[chosen_vid];
            while (cur != none) : (cur = same_vid_next[cur]) {
                if (inConeLinked(tol, points, vid, prev, next, cur, m)) {
                    target_node = cur;
                    break;
                }
            }
            // Fallback: if chosen_vid was hit_p and its cone rejected M due to a
            // grazing collinearity, try ray.other_p.
            if (target_node == none and chosen_vid == ray.hit_p and ray.other_p != none) {
                var alt = vert_head[ray.other_p];
                while (alt != none) : (alt = same_vid_next[alt]) {
                    if (inConeLinked(tol, points, vid, prev, next, alt, m)) {
                        chosen_vid = ray.other_p;
                        target_node = alt;
                        break;
                    }
                }
            }
            if (target_node == none) return error.InvalidPolygon;
        }

        // 6d. Splice the CW hole into the doubly-linked ring at `target_node` in O(1).
        // Before: ... -> target_node -> after_node -> ...
        // After:  ... -> target_node -> hole[0](m_vid) -> ... -> hole[k-1] -> m_dup(m_vid) -> target_dup(chosen_vid) -> after_node -> ...
        const after_node = next[target_node];
        const first_new = node_count;
        const hole_n: u32 = @intCast(hole.len);

        for (0..hole.len) |k| {
            const ni = first_new + @as(u32, @intCast(k));
            const hv = hole.vid((hole.rightmost_local + k) % hole.len);
            vid[ni] = hv;
            same_vid_next[ni] = vert_head[hv];
            vert_head[hv] = ni;
        }
        const m_dup = first_new + hole_n;
        const target_dup = m_dup + 1;
        vid[m_dup] = m_vid;
        same_vid_next[m_dup] = vert_head[m_vid];
        vert_head[m_vid] = m_dup;

        vid[target_dup] = chosen_vid;
        same_vid_next[target_dup] = vert_head[chosen_vid];
        vert_head[chosen_vid] = target_dup;

        // Wire doubly-linked chain.
        next[target_node] = first_new;
        prev[first_new] = target_node;
        for (0..hole.len) |k| {
            const ni = first_new + @as(u32, @intCast(k));
            const nxt = ni + 1;
            next[ni] = nxt;
            prev[nxt] = ni;
        }
        // m_dup -> target_dup -> after_node
        next[m_dup] = target_dup;
        prev[target_dup] = m_dup;
        next[target_dup] = after_node;
        prev[after_node] = target_dup;

        node_count += hole_n + 2;
        loop_active[loop_idx] = true;

        // Register bridge segment into Bentley-Saxe BVH tiers.
        var b_box: Bounds = .{};
        b_box.include(points[chosen_vid]);
        b_box.include(m);
        bridges.appendAssumeCapacity(.{ .a = chosen_vid, .b = m_vid, .bounds = b_box });
        if (bridges.items.len - indexed_bridges == tail_size) {
            const blocks = bridges.items.len / tail_size;
            const target_tier: usize = @min(@as(usize, @ctz(blocks)), tier_bvhs.len - 1);
            const merge_count: usize = if (target_tier < tier_bvhs.len - 1)
                tail_size << @intCast(target_tier)
            else
                bridges.items.len;
            const start_idx = bridges.items.len - merge_count;
            const bitems = try alloc.alloc(Bvh2D.Item, merge_count);
            defer alloc.free(bitems);
            for (bridges.items[start_idx..], 0..) |br, bi| {
                bitems[bi] = .{
                    .bounds = br.bounds,
                    .id = @intCast(start_idx + bi),
                    .centroid = .{ (br.bounds.lo[0] + br.bounds.hi[0]) * 0.5, (br.bounds.lo[1] + br.bounds.hi[1]) * 0.5 },
                };
            }
            const built_tier = try Bvh2D.build(alloc, bitems);
            for (0..target_tier + 1) |ti| tier_bvhs[ti].deinit(alloc);
            tier_bvhs[target_tier] = built_tier;
            indexed_bridges = bridges.items.len;
        }
    }

    // 7. O(N log N) Reflex-BVH Ear Clipping on the linked ring.
    return earClipLinked(tol, alloc, points, vid[0..node_count], prev[0..node_count], next[0..node_count], &work);
}

/// O(N log N) ear clipping using a static 2D BVH over initial reflex vertices.
/// Since ear clipping never turns a convex vertex into a reflex vertex, the
/// reflex set shrinks monotonically and requires zero BVH rebuilds.
fn earClipLinked(
    comptime tol: f64,
    alloc: std.mem.Allocator,
    points: []const Point,
    vid: []const u32,
    prev: []u32,
    next: []u32,
    work: *WorkBudget,
) Error![][3]u32 {
    const n = vid.len;
    if (n < 3) return error.InvalidPolygon;

    const convex = try alloc.alloc(bool, n);
    defer alloc.free(convex);
    const removed = try alloc.alloc(bool, n);
    defer alloc.free(removed);
    @memset(removed, false);

    var reflex_count: usize = 0;
    for (0..n) |i| {
        const is_conv = orient(points[vid[prev[i]]], points[vid[i]], points[vid[next[i]]]) > tol;
        convex[i] = is_conv;
        if (!is_conv) reflex_count += 1;
    }

    const reflex_items = try alloc.alloc(Bvh2D.Item, reflex_count);
    defer alloc.free(reflex_items);
    {
        var ri: usize = 0;
        for (0..n) |i| {
            if (!convex[i]) {
                const p = points[vid[i]];
                reflex_items[ri] = .{
                    .bounds = .{ .lo = p, .hi = p },
                    .id = @intCast(i),
                    .centroid = p,
                };
                ri += 1;
            }
        }
    }
    var reflex_bvh = try Bvh2D.build(alloc, reflex_items);
    defer reflex_bvh.deinit(alloc);

    const tris = try alloc.alloc([3]u32, n - 2);
    errdefer alloc.free(tris);
    var tri_count: usize = 0;

    var left: usize = n;
    var misses: usize = 0;
    var i: u32 = 0;

    const EarCtx = struct {
        points: []const Point,
        vid: []const u32,
        convex: []const bool,
        removed: []const bool,
        va: u32,
        vb: u32,
        vc: u32,
        a: Point,
        b: Point,
        c: Point,
        work: *WorkBudget,
        blocked: bool = false,
        err: ?Error = null,
    };

    while (left > 3) {
        try work.spend(1);
        if (misses >= left) return error.InvalidPolygon;
        const p = prev[i];
        const q = next[i];
        if (!convex[i]) {
            i = q;
            misses += 1;
            continue;
        }
        const va = vid[p];
        const vb = vid[i];
        const vc = vid[q];
        const a = points[va];
        const b = points[vb];
        const c = points[vc];

        // Check final 4-vertex split leaves a positive remaining triangle.
        if (left == 4) {
            const last = next[q];
            if (orient(a, c, points[vid[last]]) <= tol) {
                i = q;
                misses += 1;
                continue;
            }
        }

        var ear_box: Bounds = .{};
        ear_box.include(a);
        ear_box.include(b);
        ear_box.include(c);

        var ectx: EarCtx = .{
            .points = points,
            .vid = vid,
            .convex = convex,
            .removed = removed,
            .va = va,
            .vb = vb,
            .vc = vc,
            .a = a,
            .b = b,
            .c = c,
            .work = work,
        };

        reflex_bvh.queryBounds(ear_box, tol, &ectx, struct {
            fn visit(ctx: *EarCtx, node_idx: u32) bool {
                ctx.work.spend(1) catch |err| {
                    ctx.err = err;
                    return false;
                };
                if (ctx.removed[node_idx] or ctx.convex[node_idx]) return true;
                const v = ctx.vid[node_idx];
                if (v == ctx.va or v == ctx.vb or v == ctx.vc) return true;
                const w = ctx.points[v];
                // Duplicated bridge endpoints already share `vid` above; only
                // skip distinct vertices that coincide to linear tolerance `tol`
                // (squared tolerance `tol * tol`), never nearby distinct blockers.
                const eps2 = tol * tol;
                if (distanceSquared(w, ctx.a) <= eps2 or distanceSquared(w, ctx.b) <= eps2 or distanceSquared(w, ctx.c) <= eps2) return true;
                if (orient(ctx.a, ctx.b, w) >= -tol and orient(ctx.b, ctx.c, w) >= -tol and orient(ctx.c, ctx.a, w) >= -tol) {
                    ctx.blocked = true;
                    return false;
                }
                return true;
            }
        }.visit);
        if (ectx.err) |err| return err;

        if (ectx.blocked) {
            i = q;
            misses += 1;
            continue;
        }

        tris[tri_count] = .{ va, vb, vc };
        tri_count += 1;
        removed[i] = true;
        next[p] = q;
        prev[q] = p;
        left -= 1;
        misses = 0;

        convex[p] = orient(points[vid[prev[p]]], points[vid[p]], points[vid[next[p]]]) > tol;
        convex[q] = orient(points[vid[prev[q]]], points[vid[q]], points[vid[next[q]]]) > tol;

        // Skip one to avoid creating a needle fan around a single vertex.
        i = next[q];
    }

    const p = prev[i];
    const q = next[i];
    if (orient(points[vid[p]], points[vid[i]], points[vid[q]]) <= tol) return error.InvalidPolygon;
    tris[tri_count] = .{ vid[p], vid[i], vid[q] };
    return tris;
}

test "spatial holes: 500 and 2000 disjoint holes triangulate with exact area and zero negative triangles" {
    const a = std.testing.allocator;
    for ([_]struct { cols: usize, rows: usize }{
        .{ .cols = 25, .rows = 20 }, // 500 holes
        .{ .cols = 50, .rows = 40 }, // 2,000 holes (square aspect)
        .{ .cols = 400, .rows = 5 }, // 2,000 holes (long strip aspect)
    }) |grid| {
        const hole_count = grid.cols * grid.rows;
        const pitch: f64 = 2.0;
        const width: f64 = @as(f64, @floatFromInt(grid.cols)) * pitch + 4.0;
        const height: f64 = @as(f64, @floatFromInt(grid.rows)) * pitch + 4.0;

        var pts: std.ArrayListUnmanaged(Point) = .empty;
        defer pts.deinit(a);
        try pts.appendSlice(a, &.{ .{ 0, 0 }, .{ width, 0 }, .{ width, height }, .{ 0, height } });
        const hole_lens = try a.alloc(usize, hole_count);
        defer a.free(hole_lens);
        for (0..hole_count) |h| {
            const cx = 2.0 + (@as(f64, @floatFromInt(h % grid.cols)) + 0.5) * pitch;
            const cy = 2.0 + (@as(f64, @floatFromInt(h / grid.cols)) + 0.5) * pitch;
            try pts.appendSlice(a, &.{
                .{ cx - 0.3, cy - 0.3 },
                .{ cx + 0.3, cy - 0.3 },
                .{ cx + 0.3, cy + 0.3 },
                .{ cx - 0.3, cy + 0.3 },
            });
            hole_lens[h] = 4;
        }

        const tris = try triangulateSpatial(1e-10, a, pts.items, 4, hole_lens);
        defer a.free(tris);
        try std.testing.expectEqual(@as(usize, 4 + hole_count * 4 + 2 * hole_count - 2), tris.len);
        var total_area: f64 = 0;
        for (tris) |t| {
            const area2 = orient(pts.items[t[0]], pts.items[t[1]], pts.items[t[2]]);
            try std.testing.expect(area2 > 0);
            total_area += area2 * 0.5;
        }
        const expected_area = width * height - @as(f64, @floatFromInt(hole_count)) * 0.36;
        try std.testing.expectApproxEqAbs(expected_area, total_area, 1e-5);
    }
}

test "spatial holes: detects nested hole inside another hole among 500 holes" {
    const a = std.testing.allocator;
    const hole_count: usize = 500;
    const cols: usize = 25;
    const pitch: f64 = 2.0;
    const width: f64 = @as(f64, @floatFromInt(cols)) * pitch + 4.0;

    var pts: std.ArrayListUnmanaged(Point) = .empty;
    defer pts.deinit(a);
    try pts.appendSlice(a, &.{ .{ 0, 0 }, .{ width, 0 }, .{ width, width }, .{ 0, width } });
    var hole_lens: [hole_count]usize = undefined;
    for (0..hole_count) |h| {
        const cx = if (h + 1 == hole_count) 2.0 + 0.5 * pitch else 2.0 + (@as(f64, @floatFromInt(h % cols)) + 0.5) * pitch;
        const cy = if (h + 1 == hole_count) 2.0 + 0.5 * pitch else 2.0 + (@as(f64, @floatFromInt(h / cols)) + 0.5) * pitch;
        const r: f64 = if (h + 1 == hole_count) 0.1 else 0.4;
        try pts.appendSlice(a, &.{
            .{ cx - r, cy - r },
            .{ cx + r, cy - r },
            .{ cx + r, cy + r },
            .{ cx - r, cy + r },
        });
        hole_lens[h] = 4;
    }
    const check = try validateDomainSpatial(a, 1e-10, pts.items, 4, &hole_lens);
    try std.testing.expectEqual(DefectKind.overlapping_holes, check.kind);
    try std.testing.expectEqual(@as(usize, hole_count), check.ring);
    try std.testing.expectError(error.InvalidPolygon, triangulateSpatial(1e-10, a, pts.items, 4, &hole_lens));
}

test "spatial holes: 1x500 vertical column (adversarial 1D X-sweep) and concave L-outer" {
    const a = std.testing.allocator;
    // All 500 holes share the exact same X interval [1.5, 2.5].
    const hole_count: usize = 500;
    const height: f64 = @as(f64, @floatFromInt(hole_count)) * 2.0 + 4.0;
    // Concave L-shaped outer boundary enclosing the vertical column.
    const outer = [_]Point{
        .{ 0, 0 }, .{ 20, 0 }, .{ 20, 10 }, .{ 4, 10 }, .{ 4, height }, .{ 0, height },
    };
    var pts: std.ArrayListUnmanaged(Point) = .empty;
    defer pts.deinit(a);
    try pts.appendSlice(a, &outer);
    var hole_lens: [hole_count]usize = undefined;
    for (0..hole_count) |h| {
        const cy = 2.0 + @as(f64, @floatFromInt(h)) * 2.0;
        try pts.appendSlice(a, &.{
            .{ 1.5, cy - 0.3 }, .{ 2.5, cy - 0.3 }, .{ 2.5, cy + 0.3 }, .{ 1.5, cy + 0.3 },
        });
        hole_lens[h] = 4;
    }
    const tris = try triangulateSpatial(1e-10, a, pts.items, outer.len, &hole_lens);
    defer a.free(tris);
    try std.testing.expectEqual(@as(usize, outer.len + hole_count * 4 + 2 * hole_count - 2), tris.len);
    var total_area: f64 = 0;
    for (tris) |t| {
        const area2 = orient(pts.items[t[0]], pts.items[t[1]], pts.items[t[2]]);
        try std.testing.expect(area2 > 0);
        total_area += area2 * 0.5;
    }
    const outer_area = 20.0 * 10.0 + 4.0 * (height - 10.0);
    const expected_area = outer_area - @as(f64, @floatFromInt(hole_count)) * 0.6;
    try std.testing.expectApproxEqAbs(expected_area, total_area, 1e-6);
}

test "issue #123 & #90 end-to-end IFC: nested hole at 90/200 holes and valid 500/2000-hole slabs" {
    const a = std.testing.allocator;
    const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    const diagnostics = @import("diagnostics.zig");

    const flags = prepared.prepare_flag_scope_building |
        prepared.prepare_flag_coordinate_to_origin |
        prepared.prepare_flag_include_bounds |
        prepared.prepare_flag_include_normals;

    const header =
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#2=IFCUNITASSIGNMENT((#1));
        \\#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCDIRECTION((0.,0.,1.));
        \\#5=IFCDIRECTION((1.,0.,0.));
        \\#6=IFCAXIS2PLACEMENT3D(#3,#4,#5);
        \\#7=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#6,$);
        \\#8=IFCPROJECT('0000000000000000000001',$,'Test',$,$,$,$,(#7),#2);
        \\
    ;

    // 1. Issue #123: 90 and 200 disjoint square holes + 1 nested hole inside hole #0
    // MUST classify as (profile_void_fallback, overlapping_holes, model), never classification_limit.
    for ([_]usize{ 90, 200 }) |count| {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll(header);
        try w.writeAll("#20=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(40.,-1.),(40.,40.),(-1.,40.),(-1.,-1.)));\n");
        try w.writeAll("#21=IFCINDEXEDPOLYCURVE(#20,$,.F.);\n");
        const total = count + 1;
        for (0..total) |i| {
            const id = 100 + i * 2;
            const x = if (i == count) 0.75 else 2.0 * @as(f64, @floatFromInt(i % 16)) + 0.5;
            const y = if (i == count) 0.75 else 2.0 * @as(f64, @floatFromInt(i / 16)) + 0.5;
            const sz: f64 = if (i == count) 0.5 else 1.0;
            try w.print("#{d}=IFCCARTESIANPOINTLIST2D((({d:.3},{d:.3}),({d:.3},{d:.3}),({d:.3},{d:.3}),({d:.3},{d:.3}),({d:.3},{d:.3})));\n", .{
                id, x, y, x + sz, y, x + sz, y + sz, x, y + sz, x, y,
            });
            try w.print("#{d}=IFCINDEXEDPOLYCURVE(#{d},$,.F.);\n", .{ id + 1, id });
        }
        try w.writeAll("#30=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(");
        for (0..total) |i| {
            if (i != 0) try w.writeAll(",");
            try w.print("#{d}", .{100 + i * 2 + 1});
        }
        try w.writeAll("));\n#31=IFCEXTRUDEDAREASOLID(#30,#6,#4,0.1);\n");
        try w.writeAll("#32=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#31));\n");
        try w.writeAll("#33=IFCPRODUCTDEFINITIONSHAPE($,$,(#32));\n");
        try w.writeAll("#34=IFCLOCALPLACEMENT($,#6);\n");
        try w.writeAll("#35=IFCSLAB('slab-123',$,'Slab',$,$,#34,#33,$,$);\nENDSEC;END-ISO-10303-21;");

        var file = IfcFile.init(a, "issue123.ifc");
        defer file.deinit();
        try file.loadFromBytes(out.written());

        var records: [8]diagnostics.Record = undefined;
        var report: diagnostics.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        var res = try native.prepare(a, &file, flags, .{ .report = &report });
        defer res.render_storage.deinit(a);

        try std.testing.expectEqual(@as(u64, 1), res.products.emitted);
        try std.testing.expectEqual(@as(usize, 1), report.details().len);
        try std.testing.expectEqual(diagnostics.Reason.profile_void_fallback, report.details()[0].reason);
        try std.testing.expectEqual(diagnostics.Detail.overlapping_holes, report.details()[0].detail);
        try std.testing.expectEqual(diagnostics.Origin.model, diagnostics.origin(report.details()[0].reason, report.details()[0].detail));
    }

    // 2. Issue #90: 500 square holes and 2,000 square holes in 50x40 (square aspect)
    // BOTH succeed cleanly in strict mode without hitting hole separation limits.
    for ([_]struct { cols: usize, rows: usize }{
        .{ .cols = 25, .rows = 20 }, // 500 holes
        .{ .cols = 50, .rows = 40 }, // 2,000 holes (previously left out on 50x40)
    }) |grid| {
        const hole_count = grid.cols * grid.rows;
        const x_dim = @as(f64, @floatFromInt(grid.cols)) * 0.5;
        const y_dim = @as(f64, @floatFromInt(grid.rows)) * 0.5;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll(header);
        try w.print("#20=IFCCARTESIANPOINTLIST2D(((0.,0.),({d:.3},0.),({d:.3},{d:.3}),(0.,{d:.3}),(0.,0.)));\n", .{ x_dim, x_dim, y_dim, y_dim });
        try w.writeAll("#21=IFCINDEXEDPOLYCURVE(#20,$,.F.);\n");
        for (0..hole_count) |i| {
            const id = 100 + i * 2;
            const cx = @as(f64, @floatFromInt(i % grid.cols)) * 0.5 + 0.25;
            const cy = @as(f64, @floatFromInt(i / grid.cols)) * 0.5 + 0.25;
            const r: f64 = 0.125;
            try w.print("#{d}=IFCCARTESIANPOINTLIST2D((({d:.4},{d:.4}),({d:.4},{d:.4}),({d:.4},{d:.4}),({d:.4},{d:.4}),({d:.4},{d:.4})));\n", .{
                id, cx - r, cy - r, cx + r, cy - r, cx + r, cy + r, cx - r, cy + r, cx - r, cy - r,
            });
            try w.print("#{d}=IFCINDEXEDPOLYCURVE(#{d},$,.F.);\n", .{ id + 1, id });
        }
        try w.writeAll("#30=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(");
        for (0..hole_count) |i| {
            if (i != 0) try w.writeAll(",");
            try w.print("#{d}", .{100 + i * 2 + 1});
        }
        try w.writeAll("));\n#31=IFCEXTRUDEDAREASOLID(#30,#6,#4,0.25);\n");
        try w.writeAll("#32=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#31));\n");
        try w.writeAll("#33=IFCPRODUCTDEFINITIONSHAPE($,$,(#32));\n");
        try w.writeAll("#34=IFCLOCALPLACEMENT($,#6);\n");
        try w.writeAll("#35=IFCSLAB('slab-90',$,'Slab',$,$,#34,#33,$,$);\nENDSEC;END-ISO-10303-21;");

        var file = IfcFile.init(a, "issue90.ifc");
        defer file.deinit();
        try file.loadFromBytes(out.written());

        var report: diagnostics.Report = .{ .mode = .strict };
        var res = try native.prepare(a, &file, flags, .{ .report = &report });
        defer res.render_storage.deinit(a);

        try std.testing.expectEqual(@as(u64, 1), res.products.emitted);
        try std.testing.expectEqual(@as(u64, 0), res.products.left_out);
        try std.testing.expectEqual(@as(u32, 1), res.render.instance_count);
    }
}

test "spatial holes: allocation-failure safety for Bvh2D.build and validateDomainSpatial" {
    const a = std.testing.allocator;

    // 1. Bvh2D.build must not leak `ids` when `nodes.toOwnedSlice()` fails.
    const buildBvh = struct {
        fn run(alloc: std.mem.Allocator) error{OutOfMemory}!void {
            var items = [_]Bvh2D.Item{
                .{ .bounds = .{ .lo = .{ 0, 0 }, .hi = .{ 1, 1 } }, .id = 0, .centroid = .{ 0.5, 0.5 } },
                .{ .bounds = .{ .lo = .{ 2, 0 }, .hi = .{ 3, 1 } }, .id = 1, .centroid = .{ 2.5, 0.5 } },
                .{ .bounds = .{ .lo = .{ 4, 0 }, .hi = .{ 5, 1 } }, .id = 2, .centroid = .{ 4.5, 0.5 } },
                .{ .bounds = .{ .lo = .{ 6, 0 }, .hi = .{ 7, 1 } }, .id = 3, .centroid = .{ 6.5, 0.5 } },
            };
            var bvh = try Bvh2D.build(alloc, &items);
            bvh.deinit(alloc);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(a, buildBvh, .{});
    {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 2, .resize_fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, buildBvh(failing.allocator()));
    }

    // 2. validateDomainSpatial must not double-free `loops` on OOM inside loopsEdgesTouch.
    var pts: [4 + 33 * 2]Point = undefined;
    pts[0] = .{ -10, -10 };
    pts[1] = .{ 10, -10 };
    pts[2] = .{ 10, 10 };
    pts[3] = .{ -10, 10 };
    for (0..33) |k| {
        const t = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / 33.0;
        pts[4 + k] = .{ @cos(t), @sin(t) };
        pts[4 + 33 + k] = .{ 3.0 + @cos(t), @sin(t) };
    }
    const hole_lens = [_]usize{ 33, 33 };
    const runValidate = struct {
        fn run(alloc: std.mem.Allocator, p: []const Point, hl: []const usize) anyerror!void {
            const check = try validateDomainSpatial(alloc, 1e-10, p, 4, hl);
            try std.testing.expectEqual(DefectKind.valid, check.kind);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(a, runValidate, .{ &pts, &hole_lens });
    // Also exercise overlapping AABBs of two 33-vertex circles so loopsEdgesTouch BVH allocates.
    for (0..33) |k| {
        const t = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / 33.0;
        pts[4 + 33 + k] = .{ 1.5 + @cos(t), 1.5 + @sin(t) };
    }
    const runValidateOverlap = struct {
        fn run(alloc: std.mem.Allocator, p: []const Point, hl: []const usize) error{OutOfMemory}!void {
            _ = try validateDomainSpatial(alloc, 1e-10, p, 4, hl);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(a, runValidateOverlap, .{ &pts, &hole_lens });
    {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 5, .resize_fail_index = 0 });
        _ = runValidateOverlap(failing.allocator(), &pts, &hole_lens) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
    }
}

test "spatial holes: 16-hole grid with vertex 6e-6 from neighbour corner produces 98 valid triangles" {
    const a = std.testing.allocator;
    const pure_mesh = @import("pure_mesh.zig");
    const outer = [_][3]f64{
        .{ 0, 0, 0 },
        .{ 0, -40, 0 },
        .{ 40, -40, 0 },
        .{ 40, 0, 0 },
    };
    var hole_storage: [16][4][3]f64 = undefined;
    var holes: [16][][3]f64 = undefined;
    var idx: usize = 0;
    for (0..4) |j| {
        for (0..4) |i| {
            const x0 = @as(f64, @floatFromInt(i)) * 10.0 + 1.0;
            const y0 = @as(f64, @floatFromInt(j)) * 10.0 + 1.0;
            const x1 = x0 + 8.0;
            const y1 = y0 + 8.0;
            const ll_x = if (i == 1 and j == 1) 9.000006 else x0;
            const ll_y = if (i == 1 and j == 1) 9.000006 else y0;
            // Transform (x, y) -> (y, -x, 0) as in the regression reproducer.
            hole_storage[idx] = .{
                .{ ll_y, -ll_x, 0 },
                .{ y0, -x1, 0 },
                .{ y1, -x1, 0 },
                .{ y1, -x0, 0 },
            };
            holes[idx] = &hole_storage[idx];
            idx += 1;
        }
    }
    const tris = try pure_mesh.triangulateWithHoles(a, &outer, &holes, .{ 0, 0, 1 }, null);
    defer a.free(tris);
    try std.testing.expectEqual(@as(usize, 98), tris.len);
}

test "spatial holes: 500 aligned holes in a single horizontal row stay O(H log H) and respect cancellation" {
    const a = std.testing.allocator;
    const planar = @import("planar_boolean.zig");
    const hole_count: usize = 500;
    const width: f64 = @as(f64, @floatFromInt(hole_count)) * 2.0 + 4.0;
    var pts: std.ArrayListUnmanaged(Point) = .empty;
    defer pts.deinit(a);
    try pts.appendSlice(a, &.{ .{ 0, 0 }, .{ width, 0 }, .{ width, 4.0 }, .{ 0, 4.0 } });
    var hole_lens: [hole_count]usize = undefined;
    for (0..hole_count) |h| {
        const cx = 2.0 + (@as(f64, @floatFromInt(h)) + 0.5) * 2.0;
        const cy: f64 = 2.0;
        try pts.appendSlice(a, &.{
            .{ cx - 0.3, cy - 0.3 },
            .{ cx + 0.3, cy - 0.3 },
            .{ cx + 0.3, cy + 0.3 },
            .{ cx - 0.3, cy + 0.3 },
        });
        hole_lens[h] = 4;
    }
    const tris = try triangulateSpatial(1e-10, a, pts.items, 4, &hole_lens);
    defer a.free(tris);
    try std.testing.expectEqual(@as(usize, 4 + hole_count * 4 + 2 * hole_count - 2), tris.len);
    var total_area: f64 = 0;
    for (tris) |t| {
        const area2 = orient(pts.items[t[0]], pts.items[t[1]], pts.items[t[2]]);
        try std.testing.expect(area2 > 0);
        total_area += area2 * 0.5;
    }
    const expected_area = width * 4.0 - @as(f64, @floatFromInt(hole_count)) * 0.36;
    try std.testing.expectApproxEqAbs(expected_area, total_area, 1e-5);

    // Cooperative cancellation must terminate triangulateSpatial with OutOfMemory.
    var token: std.atomic.Value(u32) = .init(1);
    planar.cancellation = &token;
    defer planar.cancellation = null;
    try std.testing.expectError(error.OutOfMemory, triangulateSpatial(1e-10, a, pts.items, 4, &hole_lens));
}

test "spatial holes: smallPairCount threshold is overflow-safe on 32-bit usize" {
    try std.testing.expect(smallPairCount(32, 32, 1024));
    try std.testing.expect(!smallPairCount(33, 32, 1024));
    // 65536 * 65536 == 2^32 would wrap/trap on wasm32 without saturating mul.
    try std.testing.expect(!smallPairCount(65536, 65536, 1024));
    try std.testing.expect(!smallPairCount(65536, 65536, 256));
    try std.testing.expect(!smallPairCount(std.math.maxInt(u32), 2, 1024));
}
