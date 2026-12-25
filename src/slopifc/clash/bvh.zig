const std = @import("std");
const t = @import("types.zig");
const Box = t.Box;
pub const Node = extern struct {
    min: [3]f32,
    first: u32,
    max: [3]f32,
    count: u32,
    fn round(v: f64, lower: bool) f32 {
        const f: f32 = @floatCast(v);
        return if ((lower and f > v) or (!lower and f < v)) std.math.nextAfter(f32, f, if (lower) -std.math.inf(f32) else std.math.inf(f32)) else f;
    }
    fn init(b: Box, first: u32, count: u32) Node {
        var n = Node{ .min = undefined, .max = undefined, .first = first, .count = count };
        for (0..3) |i| {
            n.min[i] = round(@as([3]f64, b.lo)[i], true);
            n.max[i] = round(@as([3]f64, b.hi)[i], false);
        }
        return n;
    }
    pub fn box(n: Node) Box {
        return .{ .lo = .{ n.min[0], n.min[1], n.min[2] }, .hi = .{ n.max[0], n.max[1], n.max[2] } };
    }
};
comptime {
    std.debug.assert(@sizeOf(Node) == 32);
}
pub const Tree = struct {
    nodes: []Node,
    ids: []u32,
    has_dups: bool = false,
    cap: usize = 0,
    ids_cap: usize = 0,
    pub fn deinit(self: Tree, a: std.mem.Allocator) void {
        if (self.cap != 0) a.free(self.nodes.ptr[0..self.cap]) else if (self.nodes.len != 0) a.free(self.nodes);
        if (self.ids_cap != 0) a.free(self.ids.ptr[0..self.ids_cap]) else if (self.ids.len != 0) a.free(self.ids);
    }
    // Children are adjacent. `cap` tracks the exact allocated `nodes` capacity
    // so callers building in a general-purpose scratch allocator can free cleanly.
    pub fn build(a: std.mem.Allocator, boxes: []const Box, control: *t.Control) !Tree {
        if (boxes.len == 0) return .{ .nodes = &.{}, .ids = &.{}, .cap = 0 };
        const nodes = try a.alloc(Node, boxes.len * 2);
        errdefer a.free(nodes);
        const ids = try a.alloc(u32, boxes.len);
        errdefer a.free(ids);
        for (ids, 0..) |*id, i| id.* = @intCast(i);
        const Range = struct { node: u32, start: u32, end: u32, depth: u32 };
        var stack: [64]Range = undefined;
        stack[0] = .{ .node = 0, .start = 0, .end = @intCast(ids.len), .depth = 0 };
        var sp: usize = 1;
        var used: u32 = 1;
        while (sp > 0) {
            sp -= 1;
            const r = stack[sp];
            const part = ids[r.start..r.end];
            var bounds = Box{};
            var cent = Box{};
            for (part) |id| {
                try control.tick();
                bounds = bounds.join(boxes[id]);
                cent = cent.join(Box.point(boxes[id].center()));
            }
            nodes[r.node] = Node.init(bounds, r.start, @intCast(part.len));
            if (part.len <= 4) continue;
            var best = t.inf;
            var axis: usize = 0;
            var split: f64 = 0;
            if (r.depth < 32) {
                for (0..3) |k| {
                    const span = @as([3]f64, cent.hi)[k] - @as([3]f64, cent.lo)[k];
                    if (!(span > 0) or !std.math.isFinite(span)) continue;
                    var bins: [8]Box = undefined;
                    for (&bins) |*b| b.* = .{};
                    var counts: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
                    for (part) |id| {
                        const bin: usize = @intFromFloat(@min(7, (@as([3]f64, boxes[id].center())[k] - @as([3]f64, cent.lo)[k]) / span * 8));
                        bins[bin] = bins[bin].join(boxes[id]);
                        counts[bin] += 1;
                    }
                    var suffix: [8]Box = undefined;
                    suffix[7] = bins[7];
                    for (0..7) |j| {
                        const i = 6 - j;
                        suffix[i] = bins[i].join(suffix[i + 1]);
                    }
                    var left = Box{};
                    var nl: u32 = 0;
                    for (0..7) |i| {
                        left = left.join(bins[i]);
                        nl += counts[i];
                        if (nl == 0 or nl == part.len) continue;
                        const cost = left.area() * @as(f64, @floatFromInt(nl)) + suffix[i + 1].area() * @as(f64, @floatFromInt(part.len - nl));
                        if (cost < best) {
                            best = cost;
                            axis = k;
                            split = @as([3]f64, cent.lo)[k] + span * @as(f64, @floatFromInt(i + 1)) / 8;
                        }
                    }
                }
            }
            var mid: u32 = r.start;
            if (best < t.inf) for (r.start..r.end) |i| {
                if (@as([3]f64, boxes[ids[i]].center())[axis] < split) {
                    std.mem.swap(u32, &ids[mid], &ids[i]);
                    mid += 1;
                }
            };
            if (mid == r.start or mid == r.end) mid = r.start + (r.end - r.start) / 2;
            nodes[r.node].first = used;
            nodes[r.node].count = 0;
            stack[sp] = .{ .node = used, .start = r.start, .end = mid, .depth = r.depth + 1 };
            stack[sp + 1] = .{ .node = used + 1, .start = mid, .end = r.end, .depth = r.depth + 1 };
            used += 2;
            sp += 2;
        }
        return .{ .nodes = nodes[0..used], .ids = ids, .cap = nodes.len };
    }

    const inf32 = std.math.inf(f32);
    const FBox = struct {
        min: [3]f32 = .{ inf32, inf32, inf32 },
        max: [3]f32 = .{ -inf32, -inf32, -inf32 },
    };

    inline fn joinFBox(a: FBox, b: FBox) FBox {
        return .{
            .min = .{ @min(a.min[0], b.min[0]), @min(a.min[1], b.min[1]), @min(a.min[2], b.min[2]) },
            .max = .{ @max(a.max[0], b.max[0]), @max(a.max[1], b.max[1]), @max(a.max[2], b.max[2]) },
        };
    }

    inline fn fboxArea(a: FBox) f64 {
        const ex = @max(@as(f64, a.max[0]) - @as(f64, a.min[0]), 0.0);
        const ey = @max(@as(f64, a.max[1]) - @as(f64, a.min[1]), 0.0);
        const ez = @max(@as(f64, a.max[2]) - @as(f64, a.min[2]), 0.0);
        return ex * ey + ey * ez + ez * ex;
    }

    inline fn intersectFBox(a: FBox, b: FBox) FBox {
        return .{
            .min = .{ @max(a.min[0], b.min[0]), @max(a.min[1], b.min[1]), @max(a.min[2], b.min[2]) },
            .max = .{ @min(a.max[0], b.max[0]), @min(a.max[1], b.max[1]), @min(a.max[2], b.max[2]) },
        };
    }

    inline fn fboxNonEmpty(b: FBox) bool {
        return b.min[0] <= b.max[0] and b.min[1] <= b.max[1] and b.min[2] <= b.max[2];
    }

    inline fn boxToFBox(b: Box) FBox {
        if (!(@reduce(.And, b.lo <= b.hi))) return .{};
        return .{
            .min = .{
                Node.round(@as([3]f64, b.lo)[0], true),
                Node.round(@as([3]f64, b.lo)[1], true),
                Node.round(@as([3]f64, b.lo)[2], true),
            },
            .max = .{
                Node.round(@as([3]f64, b.hi)[0], false),
                Node.round(@as([3]f64, b.hi)[1], false),
                Node.round(@as([3]f64, b.hi)[2], false),
            },
        };
    }

    inline fn fastTriFBox(mesh: t.Mesh, i: u32) FBox {
        const base = @as(usize, i) * 3;
        const v0 = mesh.indices[base + 0];
        const v1 = mesh.indices[base + 1];
        const v2 = mesh.indices[base + 2];
        const p0 = mesh.vertices[@as(usize, v0) * mesh.stride ..][0..3];
        const p1 = mesh.vertices[@as(usize, v1) * mesh.stride ..][0..3];
        const p2 = mesh.vertices[@as(usize, v2) * mesh.stride ..][0..3];
        return .{
            .min = .{
                @min(p0[0], @min(p1[0], p2[0])),
                @min(p0[1], @min(p1[1], p2[1])),
                @min(p0[2], @min(p1[2], p2[2])),
            },
            .max = .{
                @max(p0[0], @max(p1[0], p2[0])),
                @max(p0[1], @max(p1[1], p2[1])),
                @max(p0[2], @max(p1[2], p2[2])),
            },
        };
    }

    inline fn fastTri(mesh: t.Mesh, i: u32) t.Tri {
        const base = @as(usize, i) * 3;
        const v0 = mesh.indices[base + 0];
        const v1 = mesh.indices[base + 1];
        const v2 = mesh.indices[base + 2];
        const p0 = mesh.vertices[@as(usize, v0) * mesh.stride ..][0..3];
        const p1 = mesh.vertices[@as(usize, v1) * mesh.stride ..][0..3];
        const p2 = mesh.vertices[@as(usize, v2) * mesh.stride ..][0..3];
        return .{
            .{ p0[0], p0[1], p0[2] },
            .{ p1[0], p1[1], p1[2] },
            .{ p2[0], p2[1], p2[2] },
        };
    }

    inline fn clipTriHalf(tri: t.Tri, axis: usize, plane: f64, keep_left: bool) Box {
        var lo: t.V = @splat(t.inf);
        var hi: t.V = @splat(-t.inf);
        inline for (0..3) |i| {
            const a = tri[i];
            const b = tri[(i + 1) % 3];
            const va = @as([3]f64, a)[axis];
            const vb = @as([3]f64, b)[axis];
            const a_in = if (keep_left) va <= plane else va >= plane;
            const b_in = if (keep_left) vb <= plane else vb >= plane;
            if (a_in) {
                lo = @min(lo, a);
                hi = @max(hi, a);
            }
            if (a_in != b_in) {
                const denom = vb - va;
                const frac = if (denom != 0) @min(1.0, @max(0.0, (plane - va) / denom)) else 0.5;
                var p = a + t.scale(b - a, frac);
                var pa: [3]f64 = p;
                pa[axis] = plane;
                p = pa;
                const mag = @max(@reduce(.Max, @abs(a)), @reduce(.Max, @abs(b)));
                const pad = 16.0 * std.math.floatEps(f64) * @max(mag, 1.0);
                lo = @min(lo, p - @as(t.V, @splat(pad)));
                hi = @max(hi, p + @as(t.V, @splat(pad)));
            }
        }
        return .{ .lo = lo, .hi = hi };
    }

    /// Spatial-split BVH (SBVH) builder for triangle meshes. Uses compact
    /// conservatively outward-rounded f32 boxes and only triggers spatial splits
    /// on nodes containing long/sliver triangles spanning >35% of the node's
    /// extent with significant child overlap, leaving `has_dups` false (zero
    /// extra memory/ticks) on uniform grids and cylinders.
    pub noinline fn buildTriangles(a: std.mem.Allocator, mesh: t.Mesh, control: *t.Control) !Tree {
        const tri_count = mesh.indices.len / 3;
        if (tri_count == 0) return .{ .nodes = &.{}, .ids = &.{} };
        const Ref = struct { box: FBox, id: u32 };

        var nodes: std.ArrayList(Node) = .empty;
        errdefer nodes.deinit(a);
        var ids: std.ArrayList(u32) = .empty;
        errdefer ids.deinit(a);
        var work: std.ArrayList(Ref) = .empty;
        defer work.deinit(a);
        var left_tmp: std.ArrayList(Ref) = .empty;
        defer left_tmp.deinit(a);
        var right_tmp: std.ArrayList(Ref) = .empty;
        defer right_tmp.deinit(a);

        try nodes.ensureTotalCapacity(a, tri_count * 2);
        try ids.ensureTotalCapacity(a, tri_count);
        try work.ensureTotalCapacity(a, tri_count);

        var root_bounds = FBox{};
        for (0..tri_count) |i| {
            try control.tick();
            const b = fastTriFBox(mesh, @intCast(i));
            root_bounds = joinFBox(root_bounds, b);
            work.appendAssumeCapacity(.{ .box = b, .id = @intCast(i) });
        }
        const root_area = fboxArea(root_bounds);
        var extra_budget: usize = if (tri_count <= 8192) @min(tri_count, 2048) else 0;
        var has_dups = false;

        try nodes.append(a, undefined);

        const Range = struct { node: u32, start: u32, end: u32, depth: u32 };
        var stack: [64]Range = undefined;
        stack[0] = .{ .node = 0, .start = 0, .end = @intCast(tri_count), .depth = 0 };
        var sp: usize = 1;

        while (sp > 0) {
            sp -= 1;
            const r = stack[sp];
            const part = work.items[r.start..r.end];
            var bounds = FBox{};
            var cent_lo: [3]f32 = .{ inf32, inf32, inf32 };
            var cent_hi: [3]f32 = .{ -inf32, -inf32, -inf32 };
            var max_ref_ext: [3]f32 = .{ 0, 0, 0 };
            for (part) |ref| {
                try control.tick();
                bounds = joinFBox(bounds, ref.box);
                inline for (0..3) |k| {
                    const c2 = ref.box.min[k] + ref.box.max[k];
                    cent_lo[k] = @min(cent_lo[k], c2);
                    cent_hi[k] = @max(cent_hi[k], c2);
                    max_ref_ext[k] = @max(max_ref_ext[k], ref.box.max[k] - ref.box.min[k]);
                }
            }
            if (part.len <= 4 or sp + 2 > stack.len) {
                const first_id: u32 = @intCast(ids.items.len);
                try ids.ensureUnusedCapacity(a, part.len);
                for (part) |ref| ids.appendAssumeCapacity(ref.id);
                nodes.items[r.node] = .{ .min = bounds.min, .first = first_id, .max = bounds.max, .count = @intCast(part.len) };
                work.shrinkRetainingCapacity(r.start);
                continue;
            }

            // 1. Evaluate 8-bin SAH object split across all 3 axes in a single pass.
            var best_obj = t.inf;
            var obj_axis: usize = 0;
            var obj_split2: f32 = 0; // split threshold on `min + max` (= 2 * center)
            var obj_left_box = FBox{};
            var obj_right_box = FBox{};
            if (r.depth < 32) {
                var active_axes: [3]bool = .{ false, false, false };
                var inv_spans: [3]f32 = .{ 0, 0, 0 };
                var spans: [3]f32 = .{ 0, 0, 0 };
                var any_axis = false;
                inline for (0..3) |k| {
                    const span = cent_hi[k] - cent_lo[k];
                    if (span > 0 and std.math.isFinite(span)) {
                        active_axes[k] = true;
                        spans[k] = span;
                        inv_spans[k] = 8.0 / span;
                        any_axis = true;
                    }
                }
                if (any_axis) {
                    var bins: [3][8]FBox = undefined;
                    var counts: [3][8]u32 = undefined;
                    inline for (0..3) |k| {
                        if (active_axes[k]) {
                            for (0..8) |b| {
                                bins[k][b] = .{};
                                counts[k][b] = 0;
                            }
                        }
                    }
                    for (part) |ref| {
                        inline for (0..3) |k| {
                            if (active_axes[k]) {
                                const c2 = ref.box.min[k] + ref.box.max[k];
                                const bin: usize = @intFromFloat(@min(7.0, @max(0.0, (c2 - cent_lo[k]) * inv_spans[k])));
                                bins[k][bin] = joinFBox(bins[k][bin], ref.box);
                                counts[k][bin] += 1;
                            }
                        }
                    }
                    inline for (0..3) |k| {
                        if (active_axes[k]) {
                            var suffix: [8]FBox = undefined;
                            suffix[7] = bins[k][7];
                            for (0..7) |j| {
                                const i = 6 - j;
                                suffix[i] = joinFBox(bins[k][i], suffix[i + 1]);
                            }
                            var left = FBox{};
                            var nl: u32 = 0;
                            for (0..7) |i| {
                                left = joinFBox(left, bins[k][i]);
                                nl += counts[k][i];
                                if (nl == 0 or nl == part.len) continue;
                                const cost = fboxArea(left) * @as(f64, @floatFromInt(nl)) + fboxArea(suffix[i + 1]) * @as(f64, @floatFromInt(part.len - nl));
                                if (cost < best_obj) {
                                    best_obj = cost;
                                    obj_axis = k;
                                    obj_split2 = cent_lo[k] + spans[k] * (@as(f32, @floatFromInt(i + 1)) * 0.125);
                                    obj_left_box = left;
                                    obj_right_box = suffix[i + 1];
                                }
                            }
                        }
                    }
                }
            }

            // 2. Evaluate fast 1-plane midpoint spatial split ONLY when the node
            //    contains long triangles (>35% of node span along an axis) AND
            //    object children overlap significantly.
            var best_sp = t.inf;
            var sp_axis: usize = 0;
            var sp_plane: f32 = 0;
            const node_ext = [3]f32{ bounds.max[0] - bounds.min[0], bounds.max[1] - bounds.min[1], bounds.max[2] - bounds.min[2] };
            const has_long_axis = (max_ref_ext[0] > node_ext[0] * 0.35) or (max_ref_ext[1] > node_ext[1] * 0.35) or (max_ref_ext[2] > node_ext[2] * 0.35);
            const ov_area = if (best_obj < t.inf) fboxArea(intersectFBox(obj_left_box, obj_right_box)) else 0;
            const node_area = fboxArea(bounds);
            const try_spatial = has_long_axis and r.depth < 14 and part.len >= 12 and extra_budget > 0 and
                ((best_obj < t.inf and ov_area > 0 and (ov_area > root_area * 1e-4 or ov_area > node_area * 0.12)) or
                    (best_obj == t.inf and node_area > 0));
            if (try_spatial) {
                const max_dups = @min(extra_budget, part.len / 3);
                for (0..3) |k| {
                    const lo_k: f64 = bounds.min[k];
                    const hi_k: f64 = bounds.max[k];
                    const span = hi_k - lo_k;
                    if (!(span > 1e-12) or !std.math.isFinite(span)) continue;
                    if (@as(f64, max_ref_ext[k]) <= span * 0.35) continue;
                    const p32: f32 = @floatCast(lo_k + span * 0.5);
                    const pl: f64 = p32;
                    if (!(pl > lo_k and pl < hi_k)) continue;
                    const pl_pad = 64.0 * std.math.floatEps(f64) * @max(@max(@abs(lo_k), @abs(hi_k)), 1.0);
                    const pl_lo: f32 = Node.round(pl - pl_pad, true);
                    const pl_hi: f32 = Node.round(pl + pl_pad, false);

                    // Fast pre-pass: reject axes where too many triangles straddle the plane
                    // (e.g. extrusion sidewalls along Z) before doing any triangle clipping.
                    var straddlers: usize = 0;
                    var nl_only: usize = 0;
                    var nr_only: usize = 0;
                    for (part) |ref| {
                        if (ref.box.max[k] < pl_lo) {
                            nl_only += 1;
                        } else if (ref.box.min[k] > pl_hi) {
                            nr_only += 1;
                        } else {
                            straddlers += 1;
                        }
                    }
                    if (straddlers == 0 or straddlers > max_dups or (nl_only == 0 and nr_only == 0)) continue;

                    var left = FBox{};
                    var right = FBox{};
                    var nl: u32 = 0;
                    var nr: u32 = 0;
                    var dups: u32 = 0;
                    for (part) |ref| {
                        if (ref.box.max[k] < pl_lo) {
                            left = joinFBox(left, ref.box);
                            nl += 1;
                        } else if (ref.box.min[k] > pl_hi) {
                            right = joinFBox(right, ref.box);
                            nr += 1;
                        } else {
                            const tri = fastTri(mesh, ref.id);
                            const lb = intersectFBox(boxToFBox(clipTriHalf(tri, k, pl, true)), ref.box);
                            const rb = intersectFBox(boxToFBox(clipTriHalf(tri, k, pl, false)), ref.box);
                            const l_ok = fboxNonEmpty(lb);
                            const r_ok = fboxNonEmpty(rb);
                            if (l_ok) {
                                left = joinFBox(left, lb);
                                nl += 1;
                            }
                            if (r_ok) {
                                right = joinFBox(right, rb);
                                nr += 1;
                            }
                            if (l_ok and r_ok) dups += 1;
                        }
                    }
                    if (nl == 0 or nr == 0 or dups > max_dups) continue;
                    if (nl >= part.len and nr >= part.len) continue;
                    const cost = fboxArea(left) * @as(f64, @floatFromInt(nl)) + fboxArea(right) * @as(f64, @floatFromInt(nr));
                    if (cost < best_sp) {
                        best_sp = cost;
                        sp_axis = k;
                        sp_plane = p32;
                    }
                }
            }

            var used_spatial = false;
            if (best_sp < best_obj * 0.96) {
                left_tmp.clearRetainingCapacity();
                right_tmp.clearRetainingCapacity();
                const pl: f64 = sp_plane;
                const lo_s: f64 = bounds.min[sp_axis];
                const hi_s: f64 = bounds.max[sp_axis];
                const pl_pad = 64.0 * std.math.floatEps(f64) * @max(@max(@abs(lo_s), @abs(hi_s)), 1.0);
                const pl_lo: f32 = Node.round(pl - pl_pad, true);
                const pl_hi: f32 = Node.round(pl + pl_pad, false);
                var dups_used: usize = 0;
                for (part) |ref| {
                    if (ref.box.max[sp_axis] < pl_lo) {
                        try left_tmp.append(a, ref);
                    } else if (ref.box.min[sp_axis] > pl_hi) {
                        try right_tmp.append(a, ref);
                    } else {
                        const tri = fastTri(mesh, ref.id);
                        const lb = intersectFBox(boxToFBox(clipTriHalf(tri, sp_axis, pl, true)), ref.box);
                        const rb = intersectFBox(boxToFBox(clipTriHalf(tri, sp_axis, pl, false)), ref.box);
                        const l_ok = fboxNonEmpty(lb);
                        const r_ok = fboxNonEmpty(rb);
                        if (l_ok) try left_tmp.append(a, .{ .box = lb, .id = ref.id });
                        if (r_ok) try right_tmp.append(a, .{ .box = rb, .id = ref.id });
                        if (l_ok and r_ok) dups_used += 1;
                    }
                }
                const progress = (left_tmp.items.len < part.len or right_tmp.items.len < part.len);
                if (left_tmp.items.len > 0 and right_tmp.items.len > 0 and
                    progress and dups_used <= extra_budget)
                {
                    extra_budget -= dups_used;
                    if (dups_used > 0) has_dups = true;
                    used_spatial = true;
                }
            }

            const first_child: u32 = @intCast(nodes.items.len);
            try nodes.append(a, undefined);
            try nodes.append(a, undefined);
            nodes.items[r.node] = .{ .min = bounds.min, .first = first_child, .max = bounds.max, .count = 0 };

            if (used_spatial) {
                work.shrinkRetainingCapacity(r.start);
                const right_start: u32 = @intCast(work.items.len);
                try work.appendSlice(a, right_tmp.items);
                const left_start: u32 = @intCast(work.items.len);
                try work.appendSlice(a, left_tmp.items);
                const left_end: u32 = @intCast(work.items.len);
                stack[sp] = .{ .node = first_child + 1, .start = right_start, .end = left_start, .depth = r.depth + 1 };
                stack[sp + 1] = .{ .node = first_child, .start = left_start, .end = left_end, .depth = r.depth + 1 };
                sp += 2;
            } else {
                // In-place partition directly inside `work[r.start..r.end]` with zero copies.
                var mid: u32 = r.start;
                if (best_obj < t.inf) {
                    for (r.start..r.end) |i| {
                        if (work.items[i].box.min[obj_axis] + work.items[i].box.max[obj_axis] < obj_split2) {
                            std.mem.swap(Ref, &work.items[mid], &work.items[i]);
                            mid += 1;
                        }
                    }
                }
                if (mid == r.start or mid == r.end) mid = r.start + (r.end - r.start) / 2;
                // Push lower range first so the upper range (tail of `work`) is popped first.
                stack[sp] = .{ .node = first_child, .start = r.start, .end = mid, .depth = r.depth + 1 };
                stack[sp + 1] = .{ .node = first_child + 1, .start = mid, .end = r.end, .depth = r.depth + 1 };
                sp += 2;
            }
        }

        return .{
            .nodes = nodes.items,
            .ids = ids.items,
            .has_dups = has_dups,
            .cap = nodes.capacity,
            .ids_cap = ids.capacity,
        };
    }
};
