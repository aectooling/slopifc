//! Regularized booleans of closed polyhedra as one planar arrangement.
//!
//! All operands enter together, so a wall with fifty openings is a single
//! evaluation instead of fifty cuts of an ever more fragmented mesh:
//!
//!   1. Weld every vertex and give coplanar triangles one shared plane. Only
//!      the outline of each solid's faces in a plane survives.
//!   2. Intersect the faces of crossing planes, then split all segments where
//!      they cross or pass a vertex, until nothing changes. Faces that meet
//!      now share their edges exactly.
//!   3. The segments divide each plane into regions. Winding numbers in front
//!      of and behind a region say whether it bounds the result.
//!   4. Join the regions that do into whole faces and triangulate those.
//!
//! Coordinates count as equal within the precision the model declares, so what
//! it tells apart stays apart, wherever it is. The f32 mesh a result is stored in
//! may be coarser than that. `storable` tells whether the result survives there.
//! All scratch belongs to the caller's arena.
const std = @import("std");
const geom = @import("geom.zig").PolyContext;
const vec = geom.vec;
const triangulate = @import("face_triangulation.zig").triangulate;
const V = vec.Vec3;
const P = [2]f64;
const A = std.mem.Allocator;
const Tri = [3]u32;
const Solid = geom.taxonomy.Faceted;
const none = std.math.maxInt(u32);

pub const Op = enum {
    join,
    intersect,
    subtract,

    fn keeps(op: Op, left: bool, right: bool) bool {
        return switch (op) {
            .join => left or right,
            .intersect => left and right,
            .subtract => left and !right,
        };
    }
};
/// `GeometryTooLarge` means that the work limit was reached.
pub const Error = error{ OutOfMemory, GeometryTooLarge, BooleanOperationFailed };

/// Ends evaluations on this thread once it is not zero, as if memory ran out:
/// no fallback mistakes that for geometry that cannot be evaluated.
pub threadlocal var cancellation: ?*const std.atomic.Value(u32) = null;

const Purpose = enum {
    /// Always build the result.
    result,
    /// Build it only if the right side changes the left.
    cut,
    /// Check a boundary, which may not enclose anything twice.
    check,
    /// Check one that is a single piece whose faces join edge to edge, unless
    /// it never meets itself.
    contact,

    fn checks(purpose: Purpose) bool {
        return purpose == .check or purpose == .contact;
    }
};

/// What the faces of a boundary say about it.
pub const Faces = enum {
    /// Each has material right behind it.
    exact,
    /// As exact, but a single, consistently paired host shell can contain
    /// a back-to-back fold. Never apply this to an opening or CSG operand.
    folded_host,
    /// None of them lie on each other either, as evaluation leaves them.
    apart,
    /// They come from outlines. A cap may cover a part of its plane and take it
    /// back, and a line that is walked both ways leaves two walls and nothing
    /// between them.
    outlined,
};

/// Shared by every evaluation of one item, so a hostile model stays bounded.
pub const Budget = struct {
    /// Backs the memory of an evaluation, which is released when it ends.
    scratch: A,
    work: usize = max_work,
    /// Additional work that multi-cut subtractions may claim per extra cut
    /// beyond the first (bounded so hostile models still hit resource_limit).
    cut_scale_remaining: usize = 0,
    /// The finest distance the coordinates of the operands tell apart, or zero.
    precision: f64 = 0,
    /// Whether some faces came so close that storing them as f32 could join
    /// them or make them change places.
    narrow: bool = false,
    /// Arranged `left \cap right` divergence-theorem metrics from the latest `.cut`
    /// subtraction so `classifyRemoval` can distinguish sub-tolerance coplanar
    /// re-cut jitter from genuine cuts and complete removals.
    last_cut_removed_vol3: f64 = 0,
    last_cut_removed_area: f64 = 0,
    last_cut_tolerance: f64 = 0,

    pub const max_work = 400_000_000;
    pub const per_cut_work = 10_000_000;

    /// Grants bounded extra work for multi-cut subtractions (`extra_cuts` =
    /// number of cuts beyond the first) from `cut_scale_remaining`.
    pub fn scaleForCuts(self: *Budget, extra_cuts: usize) void {
        if (extra_cuts == 0 or self.cut_scale_remaining == 0) return;
        const want = std.math.mul(usize, extra_cuts, per_cut_work) catch self.cut_scale_remaining;
        const grant = @min(want, self.cut_scale_remaining);
        self.cut_scale_remaining -= grant;
        self.work +|= grant;
    }

    pub fn charge(self: *Budget, count: usize) Error!void {
        if (count > self.work) {
            self.work = 0;
            return error.GeometryTooLarge;
        }
        const before = self.work;
        self.work -= count;
        if ((before ^ self.work) >> 14 != 0) if (cancellation) |token| if (token.load(.monotonic) != 0) return error.OutOfMemory;
    }

    /// The work of comparing all of one set with all of another.
    pub fn chargePairs(self: *Budget, count: usize, others: usize) Error!void {
        return self.charge(std.math.mul(usize, count, others) catch std.math.maxInt(usize));
    }
};

/// Comparisons of finite numbers. The builtins also order NaN, which takes a
/// function call on some targets.
inline fn greater(a: f64, b: f64) f64 {
    return if (a > b) a else b;
}

inline fn lesser(a: f64, b: f64) f64 {
    return if (a < b) a else b;
}

/// The largest coordinate of a point.
fn magnitude(p: V) f64 {
    return greater(greater(@abs(p[0]), @abs(p[1])), @abs(p[2]));
}

/// How far apart points still count as equal.
pub const Tolerance = struct {
    everywhere: f64,
    /// The rounding of f64, by the size of the coordinates.
    share: f64 = 1e-14,

    /// Nothing but rounding.
    const finest: Tolerance = .init(0, 0);

    /// Some models declare centimetres, so the size of the model limits what
    /// they declare.
    pub fn init(precision: f64, extent: f64) Tolerance {
        return .{ .everywhere = greater(lesser(precision, extent * 6e-7), 1e-12) };
    }

    /// Rounding grows with the coordinates, but only where they are.
    fn at(t: Tolerance, p: V) f64 {
        return greater(t.everywhere, magnitude(p) * t.share);
    }

    /// Whether `p` lies on the plane.
    fn on(t: Tolerance, p: V, plane: *const Plane) bool {
        return @abs(plane.distance(p)) <= t.at(p);
    }

    /// How far along the way from one point to another `p` lies, and how many
    /// tolerances beside it.
    fn project(t: Tolerance, p: V, from: V, to: V) [2]f64 {
        const d = vec.sub(to, from);
        const o = vec.sub(p, from);
        const x = vec.dot(o, d) / vec.dot(d, d);
        return .{ x, vec.length(vec.sub(o, vec.scale(d, x))) / greater(t.at(from), t.at(to)) };
    }

    /// Whether `p` lies between two points, no more than this share of a
    /// tolerance beside the line through them.
    fn between(t: Tolerance, p: V, from: V, to: V, share: f64) bool {
        const x, const off = t.project(p, from, to);
        return x > 0 and x < 1 and off <= share;
    }

    /// The box with everything that may coincide with its contents, and more by
    /// a share of the coordinates.
    fn grow(t: Tolerance, box: Box, share: f64) Box {
        const slack = 2 * greater(t.at(box.lo), t.at(box.hi));
        var grown = box;
        for (&grown.lo, &grown.hi) |*lo, *hi| {
            lo.* -= slack + @abs(lo.*) * share;
            hi.* += slack + @abs(hi.*) * share;
        }
        return grown;
    }
};

pub const Box = struct {
    lo: V = @splat(std.math.inf(f64)),
    hi: V = @splat(-std.math.inf(f64)),

    pub fn of(points: []const V) Box {
        var b: Box = .{};
        for (points) |p| b.add(p);
        return b;
    }

    pub fn add(b: *Box, p: V) void {
        for (0..3) |i| {
            b.lo[i] = lesser(b.lo[i], p[i]);
            b.hi[i] = greater(b.hi[i], p[i]);
        }
    }

    pub fn merge(b: *Box, c: Box) void {
        for (0..3) |i| {
            b.lo[i] = lesser(b.lo[i], c.lo[i]);
            b.hi[i] = greater(b.hi[i], c.hi[i]);
        }
    }

    /// Whether there is more than a gap of this width between the boxes.
    pub fn apart(b: Box, c: Box, gap: f64) bool {
        for (0..3) |i| if (greater(b.lo[i], c.lo[i]) - lesser(b.hi[i], c.hi[i]) > gap) return true;
        return false;
    }

    /// Whether the boxes share any volume.
    pub fn overlaps(b: Box, c: Box) bool {
        for (0..3) |i| if (lesser(b.hi[i], c.hi[i]) <= greater(b.lo[i], c.lo[i])) return false;
        return true;
    }
};

/// Pairs of cutters in one arrangement whose boxes may overlap. A thousand
/// windows never meet, but the cutters of a long chain can all cross each other
/// outside the solid they cut, which would take quadratic work.
const meetings = 2000;

/// The union of `left`, combined with the union of `right`. Every operand is a
/// closed, outward oriented boundary. The result is built anew even where
/// nothing is cut, belongs to `a`, and has no triangles when nothing remains.
pub fn evaluate(a: A, budget: *Budget, left: []const Solid, right: []const Solid, op: Op) Error!Solid {
    var result = (try combine(a, budget, left, right, op, .result)).?;
    for ([_][]const Solid{ left, right }) |side| for (side) |s| {
        for (&result.noise, s.noise) |*x, y| x.* = greater(x.*, y);
    };
    return result;
}

/// The solid without the union of `cutters`, or null when that changes nothing.
/// It keeps its own noise, so that no cutter blurs what the next one meets.
pub fn subtract(a: A, budget: *Budget, solid: Solid, cutters: []const Solid) Error!?Solid {
    var result = try combine(a, budget, &.{solid}, cutters, .subtract, .cut) orelse return null;
    result.noise = solid.noise;
    return result;
}

fn triMinAltitude(p0: V, p1: V, p2: V) f64 {
    const e01 = vec.sub(p1, p0);
    const e02 = vec.sub(p2, p0);
    const e12 = vec.sub(p2, p1);
    const area2 = vec.length(vec.cross(e01, e02));
    const max_edge = greater(vec.length(e01), greater(vec.length(e02), vec.length(e12)));
    return if (max_edge > 0) area2 / max_edge else 0;
}

/// Clips a closed, outward-oriented polyhedron directly against the plane
/// `{ p : dot(p - origin, normal) <= 0 }`, keeping the material behind `normal`
/// and capping the planar cross-section with outward normal `normal`.
/// Returns `error.BooleanOperationFailed` when the cut requires the general
/// planar arrangement (f32-rounded operands, sub-tolerance grazing edges, or
/// non-manifold cap boundaries).
pub fn clipHalfSpace(a: A, budget: *Budget, solid: Solid, origin: V, normal: V) Error!Solid {
    if (solid.tris.len == 0) return .{ .verts = &.{}, .tris = &.{}, .noise = solid.noise };
    if (solid.rounded != null) return error.BooleanOperationFailed;
    for (origin) |x| if (!std.math.isFinite(x)) return error.BooleanOperationFailed;
    for (normal) |x| if (!std.math.isFinite(x)) return error.BooleanOperationFailed;
    const unit_normal = vec.normalize(normal) orelse return error.BooleanOperationFailed;

    const tolerance = toleranceOf(budget, &.{&.{solid}});
    var scratch_arena = std.heap.ArenaAllocator.init(budget.scratch);
    defer scratch_arena.deinit();
    const tmp = scratch_arena.allocator();

    try budget.charge(solid.verts.len + solid.tris.len);

    // Canonicalize exact duplicate vertices so opposite edges meet on one index.
    const canon: ?[]u32 = if (solid.verts_are_welded) null else blk: {
        var ids: std.AutoHashMapUnmanaged([3]u64, u32) = .empty;
        try ids.ensureTotalCapacity(tmp, @intCast(solid.verts.len));
        const map = try tmp.alloc(u32, solid.verts.len);
        for (solid.verts, map, 0..) |p, *id, i| {
            id.* = (try ids.getOrPutValue(tmp, @bitCast(V{ p[0] + 0.0, p[1] + 0.0, p[2] + 0.0 }), @intCast(i))).value_ptr.*;
        }
        break :blk map;
    };

    const dist = try tmp.alloc(f64, solid.verts.len);
    const side = try tmp.alloc(i8, solid.verts.len);
    var has_kept = false;
    var has_clipped = false;
    for (solid.verts, dist, side, 0..) |p, *d, *s, i| {
        if (canon) |c| if (c[i] != i) {
            d.* = dist[c[i]];
            s.* = side[c[i]];
            continue;
        };
        const height = vec.dot(vec.sub(p, origin), unit_normal);
        const tol = tolerance.at(p);
        d.* = height;
        if (height < -tol) {
            s.* = -1;
            has_kept = true;
        } else if (height > tol) {
            s.* = 1;
            has_clipped = true;
        } else {
            s.* = 0;
        }
    }
    if (!has_clipped) return solid;
    if (!has_kept) return .{ .verts = &.{}, .tris = &.{}, .noise = solid.noise };

    const vert_map = try tmp.alloc(u32, solid.verts.len);
    @memset(vert_map, none);
    // Keep large growing buffers on `budget.scratch` so resizing releases old
    // backing arrays against the 64 MiB item memory limit (e.g. 54 m spheres).
    const scratch = budget.scratch;
    var out_verts: std.ArrayList(V) = .empty;
    defer out_verts.deinit(scratch);
    var is_cut_vert: std.ArrayList(bool) = .empty;
    defer is_cut_vert.deinit(scratch);
    var vert_side: std.ArrayList(i8) = .empty;
    defer vert_side.deinit(scratch);
    var edge_cut: std.AutoHashMapUnmanaged([2]u32, u32) = .empty;
    defer edge_cut.deinit(scratch);
    var kept_tris: std.ArrayList(Tri) = .empty;
    defer kept_tris.deinit(scratch);
    var cap_edges: std.ArrayList(Edge) = .empty;
    defer cap_edges.deinit(scratch);

    const Helper = struct {
        scratch: A,
        src_verts: []const V,
        dist: []const f64,
        side: []const i8,
        vert_map: []u32,
        out_verts: *std.ArrayList(V),
        is_cut_vert: *std.ArrayList(bool),
        vert_side: *std.ArrayList(i8),
        edge_cut: *std.AutoHashMapUnmanaged([2]u32, u32),

        fn getVert(self: *@This(), idx: u32) Error!u32 {
            const slot = &self.vert_map[idx];
            if (slot.* != none) return slot.*;
            const out_id: u32 = @intCast(self.out_verts.items.len);
            try self.out_verts.append(self.scratch, self.src_verts[idx]);
            try self.is_cut_vert.append(self.scratch, false);
            try self.vert_side.append(self.scratch, self.side[idx]);
            slot.* = out_id;
            return out_id;
        }

        fn getCut(self: *@This(), u: u32, w: u32) Error!u32 {
            const lo = @min(u, w);
            const hi = @max(u, w);
            const entry = try self.edge_cut.getOrPut(self.scratch, .{ lo, hi });
            if (entry.found_existing) return entry.value_ptr.*;
            const d_lo = self.dist[lo];
            const d_hi = self.dist[hi];
            const t = d_lo / (d_lo - d_hi);
            const p_lo = self.src_verts[lo];
            const p_hi = self.src_verts[hi];
            const q = vec.add(p_lo, vec.scale(vec.sub(p_hi, p_lo), t));
            const out_id: u32 = @intCast(self.out_verts.items.len);
            try self.out_verts.append(self.scratch, q);
            try self.is_cut_vert.append(self.scratch, true);
            try self.vert_side.append(self.scratch, 0);
            entry.value_ptr.* = out_id;
            return out_id;
        }
    };

    var helper: Helper = .{
        .scratch = scratch,
        .src_verts = solid.verts,
        .dist = dist,
        .side = side,
        .vert_map = vert_map,
        .out_verts = &out_verts,
        .is_cut_vert = &is_cut_vert,
        .vert_side = &vert_side,
        .edge_cut = &edge_cut,
    };

    for (solid.tris) |raw| {
        const c = if (canon) |map| Tri{ map[raw[0]], map[raw[1]], map[raw[2]] } else raw;
        if (c[0] == c[1] or c[1] == c[2] or c[2] == c[0]) continue;
        const s = [3]i8{ side[c[0]], side[c[1]], side[c[2]] };
        const neg: u8 = @as(u8, @intFromBool(s[0] < 0)) + @intFromBool(s[1] < 0) + @intFromBool(s[2] < 0);
        const pos: u8 = @as(u8, @intFromBool(s[0] > 0)) + @intFromBool(s[1] > 0) + @intFromBool(s[2] > 0);
        if (neg == 0) continue;
        if (pos == 0) {
            const v0 = try helper.getVert(c[0]);
            const v1 = try helper.getVert(c[1]);
            const v2 = try helper.getVert(c[2]);
            try kept_tris.append(scratch, .{ v0, v1, v2 });
            const vs = [3]u32{ v0, v1, v2 };
            for (0..3) |k| {
                const next_k = (k + 1) % 3;
                if (s[k] == 0 and s[next_k] == 0) {
                    try cap_edges.append(scratch, .{ .face = 0, .from = vs[next_k], .to = vs[k] });
                }
            }
            continue;
        }
        // Straddling triangle: rotate cyclically to preserve orientation.
        const rot: usize = if (neg == 1 and pos == 2)
            (if (s[0] < 0) 0 else if (s[1] < 0) 1 else 2)
        else if (neg == 2 and pos == 1)
            (if (s[2] > 0) 0 else if (s[0] > 0) 1 else 2)
        else
            (if (s[0] < 0) 0 else if (s[1] < 0) 1 else 2);
        const rc = [3]u32{ c[rot], c[(rot + 1) % 3], c[(rot + 2) % 3] };
        const rs = [3]i8{ s[rot], s[(rot + 1) % 3], s[(rot + 2) % 3] };

        if (neg == 1 and pos == 2) {
            // rs = {-1, +1, +1}
            const va = try helper.getVert(rc[0]);
            const mab = try helper.getCut(rc[0], rc[1]);
            const mac = try helper.getCut(rc[0], rc[2]);
            try kept_tris.append(scratch, .{ va, mab, mac });
            try cap_edges.append(scratch, .{ .face = 0, .from = mac, .to = mab });
        } else if (neg == 2 and pos == 1) {
            // rs = {-1, -1, +1}
            const va = try helper.getVert(rc[0]);
            const vb = try helper.getVert(rc[1]);
            const mac = try helper.getCut(rc[0], rc[2]);
            const mbc = try helper.getCut(rc[1], rc[2]);
            const pa = out_verts.items[va];
            const pb = out_verts.items[vb];
            const pmac = out_verts.items[mac];
            const pmbc = out_verts.items[mbc];
            const alt1 = lesser(triMinAltitude(pa, pb, pmbc), triMinAltitude(pa, pmbc, pmac));
            const alt2 = lesser(triMinAltitude(pa, pb, pmac), triMinAltitude(pb, pmbc, pmac));
            if (alt1 >= alt2) {
                try kept_tris.append(scratch, .{ va, vb, mbc });
                try kept_tris.append(scratch, .{ va, mbc, mac });
            } else {
                try kept_tris.append(scratch, .{ va, vb, mac });
                try kept_tris.append(scratch, .{ vb, mbc, mac });
            }
            try cap_edges.append(scratch, .{ .face = 0, .from = mac, .to = mbc });
        } else if (rs[1] == 0) {
            // rs = {-1, 0, +1}
            const va = try helper.getVert(rc[0]);
            const vb = try helper.getVert(rc[1]);
            const mac = try helper.getCut(rc[0], rc[2]);
            try kept_tris.append(scratch, .{ va, vb, mac });
            try cap_edges.append(scratch, .{ .face = 0, .from = mac, .to = vb });
        } else {
            // rs = {-1, +1, 0}
            const va = try helper.getVert(rc[0]);
            const mab = try helper.getCut(rc[0], rc[1]);
            const vc = try helper.getVert(rc[2]);
            try kept_tris.append(scratch, .{ va, mab, vc });
            try cap_edges.append(scratch, .{ .face = 0, .from = vc, .to = mab });
        }
    }

    // Cancel opposite cap edges so only true boundary segments remain.
    var cap_count: usize = 0;
    if (cap_edges.items.len > 0) {
        try budget.chargePairs(cap_edges.items.len, 1 + @as(usize, std.math.log2_int(usize, cap_edges.items.len)));
        std.mem.sortUnstable(Edge, cap_edges.items, {}, Edge.undirected);
        var i: usize = 0;
        while (i < cap_edges.items.len) {
            const lo = @min(cap_edges.items[i].from, cap_edges.items[i].to);
            const hi = @max(cap_edges.items[i].from, cap_edges.items[i].to);
            var balance: i32 = 0;
            while (i < cap_edges.items.len and @min(cap_edges.items[i].from, cap_edges.items[i].to) == lo and @max(cap_edges.items[i].from, cap_edges.items[i].to) == hi) : (i += 1) {
                balance += if (cap_edges.items[i].from == lo) 1 else -1;
            }
            if (balance == 0) continue;
            if (balance != 1 and balance != -1) return error.BooleanOperationFailed;
            cap_edges.items[cap_count] = .{ .face = 0, .from = if (balance > 0) lo else hi, .to = if (balance > 0) hi else lo };
            cap_count += 1;
        }
        cap_edges.items.len = cap_count;
    }

    // Collapse newly created cut vertices that sit strictly on a straight
    // coplanar edge (e.g. a diagonal splitting a flat quad face).
    if (cap_count >= 3) {
        const nv = out_verts.items.len;
        const in_deg = try tmp.alloc(u32, nv);
        const out_deg = try tmp.alloc(u32, nv);
        const in_edge = try tmp.alloc(u32, nv);
        const out_edge = try tmp.alloc(u32, nv);
        @memset(in_deg, 0);
        @memset(out_deg, 0);
        @memset(in_edge, none);
        @memset(out_edge, none);
        for (cap_edges.items, 0..) |e, ei| {
            out_deg[e.from] += 1;
            in_deg[e.to] += 1;
            out_edge[e.from] = @intCast(ei);
            in_edge[e.to] = @intCast(ei);
        }
        for (in_deg, out_deg) |id, od| if (id != od) return error.BooleanOperationFailed;

        var candidates: std.ArrayList(u32) = .empty;
        const eligible = try tmp.alloc(bool, nv);
        @memset(eligible, false);
        for (0..nv) |vi| {
            if (!is_cut_vert.items[vi] or in_deg[vi] != 1 or out_deg[vi] != 1) continue;
            const prev_v = cap_edges.items[in_edge[vi]].from;
            const next_v = cap_edges.items[out_edge[vi]].to;
            if (prev_v == next_v or prev_v == vi or next_v == vi) continue;
            if (tolerance.between(out_verts.items[vi], out_verts.items[prev_v], out_verts.items[next_v], 0.5)) {
                eligible[vi] = true;
                try candidates.append(tmp, @intCast(vi));
            }
        }

        if (candidates.items.len > 0) {
            const tri_lists = try tmp.alloc(std.ArrayList(u32), nv);
            @memset(tri_lists, .empty);
            for (kept_tris.items, 0..) |t, ti| {
                for (t) |vi| if (eligible[vi]) {
                    try tri_lists[vi].append(tmp, @intCast(ti));
                };
            }
            var any_dead = false;
            for (candidates.items) |m| {
                if (in_deg[m] != 1 or out_deg[m] != 1) continue;
                const ei_in = in_edge[m];
                const ei_out = out_edge[m];
                if (ei_in == none or ei_out == none) continue;
                const p_prev = cap_edges.items[ei_in].from;
                const p_next = cap_edges.items[ei_out].to;
                if (p_prev == p_next or p_prev == m or p_next == m) continue;
                if (!tolerance.between(out_verts.items[m], out_verts.items[p_prev], out_verts.items[p_next], 0.5)) continue;

                // Gather live incident triangles on the kept side.
                var live: [8]u32 = undefined;
                var live_count: usize = 0;
                var too_many = false;
                for (tri_lists[m].items) |ti| {
                    const t = kept_tris.items[ti];
                    if (t[0] == none) continue;
                    if (t[0] != m and t[1] != m and t[2] != m) continue;
                    if (live_count == live.len) {
                        too_many = true;
                        break;
                    }
                    live[live_count] = ti;
                    live_count += 1;
                }
                if (too_many or live_count < 2) continue;

                // Verify all incident kept triangles are coplanar with the same normal.
                const t0 = kept_tris.items[live[0]];
                const a0 = out_verts.items[t0[0]];
                const n0 = vec.normalize(vec.cross(vec.sub(out_verts.items[t0[1]], a0), vec.sub(out_verts.items[t0[2]], a0))) orelse continue;
                var coplanar = true;
                for (live[0..live_count]) |ti| {
                    const t = kept_tris.items[ti];
                    const p0 = out_verts.items[t[0]];
                    const p1 = out_verts.items[t[1]];
                    const p2 = out_verts.items[t[2]];
                    const n = vec.cross(vec.sub(p1, p0), vec.sub(p2, p0));
                    const len = vec.length(n);
                    if (!(len > 0) or vec.dot(n, n0) <= (1.0 - 1e-10) * len) {
                        coplanar = false;
                        break;
                    }
                    for ([3]V{ p0, p1, p2 }) |pt| {
                        if (@abs(vec.dot(vec.sub(pt, a0), n0)) > tolerance.at(pt)) {
                            coplanar = false;
                            break;
                        }
                    }
                    if (!coplanar) break;
                }
                if (!coplanar) continue;

                const chosen: ?u32 = for ([2]u32{ p_prev, p_next }) |dst| {
                    const dst_p = out_verts.items[dst];
                    if (@abs(vec.dot(vec.sub(dst_p, a0), n0)) > tolerance.at(dst_p)) continue;
                    var deleted: usize = 0;
                    var ok = true;
                    for (live[0..live_count]) |ti| {
                        const t = kept_tris.items[ti];
                        if (t[0] == dst or t[1] == dst or t[2] == dst) {
                            deleted += 1;
                            continue;
                        }
                        const nt = Tri{
                            if (t[0] == m) dst else t[0],
                            if (t[1] == m) dst else t[1],
                            if (t[2] == m) dst else t[2],
                        };
                        const q0 = out_verts.items[nt[0]];
                        const q1 = out_verts.items[nt[1]];
                        const q2 = out_verts.items[nt[2]];
                        const nn = vec.cross(vec.sub(q1, q0), vec.sub(q2, q0));
                        if (!(vec.dot(nn, n0) > 0)) {
                            ok = false;
                            break;
                        }
                        // Do not turn a stored-valid triangle into a degenerate or flipped one.
                        const op0 = out_verts.items[t[0]];
                        const op1 = out_verts.items[t[1]];
                        const op2 = out_verts.items[t[2]];
                        const os0 = V{ @as(f32, @floatCast(op0[0])), @as(f32, @floatCast(op0[1])), @as(f32, @floatCast(op0[2])) };
                        const os1 = V{ @as(f32, @floatCast(op1[0])), @as(f32, @floatCast(op1[1])), @as(f32, @floatCast(op1[2])) };
                        const os2 = V{ @as(f32, @floatCast(op2[0])), @as(f32, @floatCast(op2[1])), @as(f32, @floatCast(op2[2])) };
                        const old_n32 = vec.cross(vec.sub(os1, os0), vec.sub(os2, os0));
                        if (vec.dot(old_n32, n0) > 0) {
                            const ns0 = V{ @as(f32, @floatCast(q0[0])), @as(f32, @floatCast(q0[1])), @as(f32, @floatCast(q0[2])) };
                            const ns1 = V{ @as(f32, @floatCast(q1[0])), @as(f32, @floatCast(q1[1])), @as(f32, @floatCast(q1[2])) };
                            const ns2 = V{ @as(f32, @floatCast(q2[0])), @as(f32, @floatCast(q2[1])), @as(f32, @floatCast(q2[2])) };
                            const new_n32 = vec.cross(vec.sub(ns1, ns0), vec.sub(ns2, ns0));
                            if (!(vec.dot(new_n32, n0) > 0)) {
                                ok = false;
                                break;
                            }
                        }
                    }
                    if (ok and deleted > 0) break dst;
                } else null;

                if (chosen) |dst| {
                    for (live[0..live_count]) |ti| {
                        const t = &kept_tris.items[ti];
                        if (t[0] == dst or t[1] == dst or t[2] == dst) {
                            t.* = .{ none, none, none };
                            any_dead = true;
                        } else {
                            for (t) |*v_idx| if (v_idx.* == m) {
                                v_idx.* = dst;
                            };
                            if (eligible[dst]) try tri_lists[dst].append(tmp, ti);
                        }
                    }
                    cap_edges.items[ei_in] = .{ .face = 0, .from = none, .to = none };
                    cap_edges.items[ei_out].from = p_prev;
                    if (out_deg[p_prev] == 1) out_edge[p_prev] = ei_out;
                    in_deg[m] = 0;
                    out_deg[m] = 0;
                }
            }
            if (any_dead) {
                var kept_n: usize = 0;
                for (kept_tris.items) |t| if (t[0] != none) {
                    kept_tris.items[kept_n] = t;
                    kept_n += 1;
                };
                kept_tris.items.len = kept_n;
            }
        }

        // Compact live cap edges.
        var live_cap: usize = 0;
        for (cap_edges.items) |e| if (e.from != none) {
            cap_edges.items[live_cap] = e;
            live_cap += 1;
        };
        cap_edges.items.len = live_cap;
        cap_count = live_cap;
    }

    // Triangulate the planar cap cross-section (supports arbitrary non-convex
    // polygons, holes, and multiple disconnected components).
    var cap_box: Box = .{};
    if (cap_count > 0) {
        if (cap_count < 3) return error.BooleanOperationFailed;
        const cap_remap = try tmp.alloc(u32, out_verts.items.len);
        @memset(cap_remap, none);
        var cap_orig: std.ArrayList(u32) = .empty;
        var cap_exact: std.ArrayList(V) = .empty;
        var cap_stored: std.ArrayList(V) = .empty;
        const local_edges = try tmp.alloc(Edge, cap_count);
        for (cap_edges.items, local_edges) |e, *le| {
            if (e.from == e.to) return error.BooleanOperationFailed;
            const p_from = out_verts.items[e.from];
            const p_to = out_verts.items[e.to];
            if (vec.distance(p_from, p_to) <= greater(tolerance.at(p_from), tolerance.at(p_to))) return error.BooleanOperationFailed;
            var ends: [2]u32 = .{ e.from, e.to };
            for (&ends) |*end| {
                const slot = &cap_remap[end.*];
                if (slot.* == none) {
                    slot.* = @intCast(cap_orig.items.len);
                    try cap_orig.append(tmp, end.*);
                    const p = out_verts.items[end.*];
                    cap_box.add(p);
                    try cap_exact.append(tmp, p);
                    try cap_stored.append(tmp, .{ @as(f32, @floatCast(p[0])), @as(f32, @floatCast(p[1])), @as(f32, @floatCast(p[2])) });
                }
                end.* = slot.*;
            }
            le.* = .{ .face = 0, .from = ends[0], .to = ends[1] };
        }
        std.mem.sortUnstable(Edge, local_edges, {}, Edge.undirected);
        const cut_plane: Plane = .{ .normal = unit_normal, .origin = origin, .box = cap_box };
        const k = cut_plane.axis();
        const u: usize = (k + 1) % 3;
        const w: usize = (k + 2) % 3;
        const axes: [2]usize = if (unit_normal[k] > 0) .{ u, w } else .{ w, u };
        var cap_arena = std.heap.ArenaAllocator.init(budget.scratch);
        defer cap_arena.deinit();
        const cap_tris = triangulate(cap_arena.allocator(), budget, cap_stored.items, axes, local_edges) catch |err| exact: {
            if (err != error.BooleanOperationFailed) return err;
            break :exact try triangulate(cap_arena.allocator(), budget, cap_exact.items, axes, local_edges);
        };
        try kept_tris.ensureUnusedCapacity(scratch, cap_tris.len);
        for (cap_tris) |ct| {
            const g = Tri{ cap_orig.items[ct[0]], cap_orig.items[ct[1]], cap_orig.items[ct[2]] };
            const p0 = out_verts.items[g[0]];
            const p1 = out_verts.items[g[1]];
            const p2 = out_verts.items[g[2]];
            if (!(vec.dot(vec.cross(vec.sub(p1, p0), vec.sub(p2, p0)), unit_normal) > 0)) return error.BooleanOperationFailed;
            kept_tris.appendAssumeCapacity(g);
        }
    }

    if (kept_tris.items.len == 0) return .{ .verts = &.{}, .tris = &.{}, .noise = solid.noise };

    // If any clipped or cap triangle degenerates or flips under f32 storage
    // (for example, grazing an existing vertex on a flat face), defer to the
    // full planar arrangement so the whole face is re-triangulated cleanly in
    // f32 (or genuine precision loss is reported identically).
    for (kept_tris.items) |t| {
        const p0 = out_verts.items[t[0]];
        const p1 = out_verts.items[t[1]];
        const p2 = out_verts.items[t[2]];
        const s0 = V{ @as(f32, @floatCast(p0[0])), @as(f32, @floatCast(p0[1])), @as(f32, @floatCast(p0[2])) };
        const s1 = V{ @as(f32, @floatCast(p1[0])), @as(f32, @floatCast(p1[1])), @as(f32, @floatCast(p1[2])) };
        const s2 = V{ @as(f32, @floatCast(p2[0])), @as(f32, @floatCast(p2[1])), @as(f32, @floatCast(p2[2])) };
        const n64 = vec.cross(vec.sub(p1, p0), vec.sub(p2, p0));
        const n32 = vec.cross(vec.sub(s1, s0), vec.sub(s2, s0));
        if (magnitude(n32) == 0 or vec.dot(n64, n32) <= 0) return error.BooleanOperationFailed;
    }

    // Check if any strictly-kept vertex near the cut face blurs onto it in f32
    // (mirroring Arrangement.share's bounded Plane.blurs check).
    if (cap_count > 0 and !budget.narrow) {
        const cut_plane: Plane = .{ .normal = unit_normal, .origin = origin, .box = cap_box };
        const near = tolerance.grow(cap_box, 0x1p-23);
        for (out_verts.items, vert_side.items) |p, vs| {
            if (vs >= 0) continue;
            if (p[0] < near.lo[0] or p[0] > near.hi[0] or p[1] < near.lo[1] or p[1] > near.hi[1] or p[2] < near.lo[2] or p[2] > near.hi[2]) continue;
            if (cut_plane.blurs(p)) {
                budget.narrow = true;
                break;
            }
        }
    }

    // Compact output vertices into caller's arena.
    const compact = try tmp.alloc(u32, out_verts.items.len);
    @memset(compact, none);
    var used_verts: usize = 0;
    for (kept_tris.items) |t| for (t) |vi| if (compact[vi] == none) {
        compact[vi] = @intCast(used_verts);
        used_verts += 1;
    };
    const final_verts = try a.alloc(V, used_verts);
    const final_tris = try a.alloc(Tri, kept_tris.items.len);
    for (out_verts.items, compact) |p, idx| if (idx != none) {
        final_verts[idx] = p;
    };
    for (kept_tris.items, final_tris) |t, *ft| {
        ft.* = .{ compact[t[0]], compact[t[1]], compact[t[2]] };
    }
    const result: Solid = .{ .verts = final_verts, .tris = final_tris, .verts_are_welded = true, .noise = solid.noise };
    if (!(volume6(result) > 0)) return error.BooleanOperationFailed;
    return result;
}

/// Operands have already passed close(). Eight corners alone do not
/// establish a box: every triangle must lie on a bounding plane too.
fn exactBox(s: Solid) ?Box {
    if (s.rounded != null or s.verts.len != 8 or s.tris.len != 12) return null;
    const b = Box.of(s.verts);
    var seen: u8 = 0;
    for (s.verts) |p| {
        var corner: u3 = 0;
        for (0..3) |axis| {
            if (p[axis] == b.hi[axis]) {
                corner |= @as(u3, 1) << @intCast(axis);
            } else if (p[axis] != b.lo[axis]) return null;
        }
        seen |= @as(u8, 1) << corner;
    }
    if (seen != 0xff) return null;
    for (s.tris) |tri| {
        const p = s.verts[tri[0]];
        for (0..3) |axis| {
            if (p[axis] == s.verts[tri[1]][axis] and p[axis] == s.verts[tri[2]][axis]) break;
        } else return null;
    }
    return b;
}

/// A strip must survive both the model tolerance and storage rounding.
fn separated(lo: f64, hi: f64, slack: f64) bool {
    const first: f32 = @floatCast(lo);
    const last: f32 = @floatCast(hi);
    // Mirror Plane.blurs for parallel coordinate planes. Leave narrow cases
    // to the arrangement, which sets Budget.narrow and triggers storable().
    const blur = (@abs(lo) + @abs(hi)) * 0x1p-24;
    return hi - lo > greater(slack, blur) and std.math.isFinite(first) and std.math.isFinite(last) and first < last;
}

/// Indices of the lower left corners of the first and last holes in a
/// horizontal strip. All strips share straight left and right margins.
const HoleRow = struct {
    first: u32,
    last: u32,

    fn before(axes: [2]usize, b: Box, c: Box) bool {
        const x, const y = axes;
        return if (b.lo[y] == c.lo[y]) b.lo[x] < c.lo[x] else b.lo[y] < c.lo[y];
    }

    fn collect(a: A, budget: *Budget, holes: []Box, axes: [2]usize, slack: f64) Error!?[]const HoleRow {
        const x, const y = axes;
        try budget.chargePairs(holes.len, 1 + @as(usize, std.math.log2_int(usize, holes.len)));
        std.mem.sort(Box, holes, axes, before);
        var rows: std.ArrayList(HoleRow) = .empty;
        var i: usize = 0;
        while (i < holes.len) {
            const first = i;
            if (holes[i].lo[x] != holes[0].lo[x]) return null;
            if (i != 0 and !separated(holes[i - 1].hi[y], holes[i].lo[y], slack)) return null;
            i += 1;
            while (i < holes.len and holes[i].lo[y] == holes[first].lo[y]) : (i += 1) {
                if (holes[i].hi[y] != holes[first].hi[y] or !separated(holes[i - 1].hi[x], holes[i].lo[x], slack)) return null;
            }
            if (rows.items.len > 0 and holes[i - 1].hi[x] != holes[rows.items[0].last / 4 - 1].hi[x]) return null;
            try rows.append(a, .{ .first = @intCast(4 * (first + 1)), .last = @intCast(4 * i) });
        }
        return rows.items;
    }

    /// Split the bands between rows along a diagonal. Fan each horizontal
    /// chain to the far corner of the other row, preserving every boundary
    /// edge. The two vertical margins are fans from the host corners.
    fn fill(a: A, budget: *Budget, rows: []const HoleRow, count: usize) Error![]const Tri {
        try budget.chargePairs(count, 12);
        var tris: std.ArrayList(Tri) = try .initCapacity(a, 6 * count + 2);
        tris.appendAssumeCapacity(.{ 0, 1, rows[0].last + 1 });
        for (rows, 0..) |row, i| {
            const below = if (i == 0) 0 else rows[i - 1].first + 3;
            const above = if (i + 1 == rows.len) 2 else rows[i + 1].last + 1;
            var k = row.first;
            while (k <= row.last) : (k += 4) {
                tris.appendAssumeCapacity(.{ below, k + 1, k });
                tris.appendAssumeCapacity(.{ k + 3, k + 2, above });
                if (k == row.last) break;
                // Continue both chains and fill the gap to the next hole.
                tris.appendAssumeCapacity(.{ below, k + 4, k + 1 });
                tris.appendAssumeCapacity(.{ k + 2, k + 7, above });
                tris.appendAssumeCapacity(.{ k + 1, k + 4, k + 7 });
                tris.appendAssumeCapacity(.{ k + 1, k + 7, k + 2 });
            }
            tris.appendAssumeCapacity(.{ 0, row.first, row.first + 3 });
            tris.appendAssumeCapacity(.{ 1, row.last + 2, row.last + 1 });
            if (i != 0) {
                tris.appendAssumeCapacity(.{ 0, below, row.first });
                tris.appendAssumeCapacity(.{ 1, row.last + 1, rows[i - 1].last + 2 });
            }
        }
        const last = rows[rows.len - 1];
        tris.appendAssumeCapacity(.{ last.first + 3, 2, 3 });
        tris.appendAssumeCapacity(.{ 0, last.first + 3, 3 });
        tris.appendAssumeCapacity(.{ 1, 2, last.last + 2 });
        return tris.items;
    }
};

/// Sum of projected widths divided by their span estimates the number of
/// active intervals. Choose the sparser sweep even for a single row or column.
fn sweepAxes(boxes: []const Box, x: usize, y: usize) [2]usize {
    var extent: Box = .{};
    var widths: V = @splat(0);
    for (boxes) |box| {
        extent.merge(box);
        widths = vec.add(widths, vec.sub(box.hi, box.lo));
    }
    const span = vec.sub(extent.hi, extent.lo);
    return if (widths[x] * span[y] <= widths[y] * span[x]) .{ x, y } else .{ y, x };
}

test "the sparse axis follows a transposed row of long slots" {
    const boxes = [_]Box{
        .{ .lo = .{ 0, 0, 0 }, .hi = .{ 100, 1, 2 } },
        .{ .lo = .{ 0, 2, 0 }, .hi = .{ 100, 3, 2 } },
    };
    try std.testing.expectEqual([2]usize{ 1, 0 }, sweepAxes(&boxes, 0, 1));
    try std.testing.expectEqual([2]usize{ 1, 0 }, sweepAxes(&boxes, 1, 0));
}

/// Separated rectangular through cuts share a single planar arrangement on
/// the two opposite faces. Build it once, then connect corresponding edges.
/// A recess, touching holes, or an edge that can collapse at storage precision
/// goes through the general solver with all its snapping and repair rules.
fn perforatedBox(a: A, budget: *Budget, solid: Solid, cutters: []const Solid) Error!?Solid {
    const host = exactBox(solid) orelse return null;
    const first = exactBox(cutters[0]) orelse return null;
    const axis = for (0..3) |k| {
        if (first.lo[k] <= host.lo[k] and first.hi[k] >= host.hi[k]) break k;
    } else return null;
    const x = (axis + 1) % 3;
    const y = (axis + 2) % 3;
    const tolerance = toleranceOf(budget, &.{&.{solid}});
    var noise = magnitude(solid.noise);
    for (cutters) |cutter| noise = greater(noise, magnitude(cutter.noise));
    const slack = 4 * greater(noise, greater(tolerance.at(host.lo), tolerance.at(host.hi)));
    if (!separated(host.lo[axis], host.hi[axis], slack)) return null;
    var arena = std.heap.ArenaAllocator.init(budget.scratch);
    defer arena.deinit();
    const tmp = arena.allocator();
    const boxes = try tmp.alloc(Box, cutters.len + 1);
    boxes[0] = host;
    var slots: u32 = 0;
    for (cutters, boxes[1..]) |s, *b| {
        try budget.charge(20);
        b.* = exactBox(s) orelse return null;
        if (b.lo[axis] > host.lo[axis] or b.hi[axis] < host.hi[axis]) return null;
        // A slot can open onto one side of the host. Clamp that end
        // exactly to the outline. Corners and cuts across multiple sides
        // need the general arrangement.
        var sides: u32 = 0;
        for ([_]usize{ x, y }) |k| {
            if (b.lo[k] <= host.lo[k]) {
                b.lo[k] = host.lo[k];
                sides += 1;
            } else if (!separated(host.lo[k], b.lo[k], slack)) return null;
            if (b.hi[k] >= host.hi[k]) {
                b.hi[k] = host.hi[k];
                sides += 1;
            } else if (!separated(b.hi[k], host.hi[k], slack)) return null;
            if (!separated(b.lo[k], b.hi[k], slack)) return null;
        }
        if (sides > 1) return null;
        slots += sides;
    }
    const rows = if (slots == 0) try HoleRow.collect(tmp, budget, boxes[1..], .{ x, y }, slack) else null;
    if (rows == null) {
        const along, const across = sweepAxes(boxes[1..], x, y);
        std.mem.sort(Box, boxes[1..], along, struct {
            fn before(k: usize, b: Box, c: Box) bool {
                return b.lo[k] < c.lo[k];
            }
        }.before);
        for (boxes[1..], 1..) |b, i| {
            for (boxes[i + 1 ..]) |other| {
                try budget.charge(1);
                if (separated(b.hi[along], other.lo[along], slack)) break;
                if (!separated(b.hi[across], other.lo[across], slack) and !separated(other.hi[across], b.lo[across], slack)) return null;
            }
        }
    }
    const n: u32 = @intCast(4 * boxes.len);
    const points = try tmp.alloc(V, n);
    const stored = try tmp.alloc(V, n);
    const edges = try tmp.alloc(Edge, n);
    // Each slot removes one hole edge, replacing it with one extra
    // host edge. Walk the gaps in the direction of each host side.
    const Gap = struct {
        side: u32,
        position: f64,
        start: u32,
        end: u32,
        fn before(_: void, l: @This(), r: @This()) bool {
            return if (l.side == r.side) l.position < r.position else l.side < r.side;
        }
    };
    var gaps: std.ArrayList(Gap) = try .initCapacity(tmp, slots);
    var written: usize = 0;
    for (boxes, 0..) |b, i| {
        const offset: u32 = @intCast(i * 4);
        for (0..4) |j| {
            const k = offset + @as(u32, @intCast(j));
            const next = offset + (k + 1) % 4;
            var p = host.lo;
            p[x] = if (j == 1 or j == 2) b.hi[x] else b.lo[x];
            p[y] = if (j >= 2) b.hi[y] else b.lo[y];
            points[k] = p;
            for (&stored[k], p) |*value, coordinate| value.* = @as(f32, @floatCast(coordinate));
            if (i == 0) continue;
            const on_side = switch (j) {
                0 => b.lo[y] == host.lo[y],
                1 => b.hi[x] == host.hi[x],
                2 => b.hi[y] == host.hi[y],
                else => b.lo[x] == host.lo[x],
            };
            if (on_side) {
                const coordinate = p[if (j % 2 == 0) x else y];
                gaps.appendAssumeCapacity(.{ .side = @intCast(j), .position = if (j < 2) coordinate else -coordinate, .start = k, .end = next });
            } else {
                edges[written] = .{ .face = 0, .from = next, .to = k };
                written += 1;
            }
        }
    }
    std.mem.sort(Gap, gaps.items, {}, Gap.before);
    var cursor: usize = 0;
    for (0..4) |j| {
        var start: u32 = @intCast(j);
        while (cursor < gaps.items.len and gaps.items[cursor].side == j) : (cursor += 1) {
            const gap = gaps.items[cursor];
            edges[written] = .{ .face = 0, .from = start, .to = gap.start };
            written += 1;
            start = gap.end;
        }
        edges[written] = .{ .face = 0, .from = start, .to = @intCast((j + 1) % 4) };
        written += 1;
    }
    std.debug.assert(written == n);
    const cap = if (rows) |r| try HoleRow.fill(tmp, budget, r, cutters.len) else blk: {
        std.mem.sort(Edge, edges, {}, Edge.undirected);
        break :blk triangulate(tmp, budget, stored, .{ x, y }, edges) catch |err| return if (err == error.BooleanOperationFailed) null else err;
    };
    if (cap.len != 6 * cutters.len + 2 - 2 * slots) return null;
    for (cap) |tri| for ([_][]const V{ points, stored }) |positions| {
        const p = positions[tri[0]];
        const normal = vec.cross(vec.sub(positions[tri[1]], p), vec.sub(positions[tri[2]], p));
        if (!(normal[axis] > 0)) return null;
    };
    const verts = try a.alloc(V, 2 * n);
    @memcpy(verts[0..n], points);
    @memcpy(verts[n..], points);
    for (verts[n..]) |*p| p[axis] = host.hi[axis];
    const tris = try a.alloc(Tri, 2 * (cap.len + n));
    for (cap, 0..) |t, i| {
        tris[2 * i] = .{ t[2], t[1], t[0] };
        tris[2 * i + 1] = .{ t[0] + n, t[1] + n, t[2] + n };
    }
    for (edges, cap.len..) |e, i| {
        tris[2 * i] = .{ e.from, e.to, e.to + n };
        tris[2 * i + 1] = .{ e.from, e.to + n, e.from + n };
    }
    return .{ .verts = verts, .tris = tris, .noise = solid.noise };
}

fn combine(a: A, budget: *Budget, first: []const Solid, second: []const Solid, op: Op, purpose: Purpose) Error!?Solid {
    if (op == .subtract and first.len == 1 and second.len > 1) {
        if (try perforatedBox(a, budget, first[0], second)) |result| return result;
    }
    if (op == .subtract and second.len > 1) {
        return combineSubtractBatched(a, budget, first, second, purpose);
    }
    const left, const right = try focus(a, budget, first, second);
    // The result reaches no further than the left side, except in a union.
    const tolerance = toleranceOf(budget, &.{ left, if (op == .join) right else &.{} });
    // A cutter that only touches the left side cannot remove volume.
    var cutters: std.ArrayList(Solid) = .empty;
    try budget.chargePairs(left.len, right.len);
    for (right) |s| for (left) |body| if (op == .join or meet(tolerance, .of(body.verts), .of(s.verts))) {
        try cutters.append(a, s);
        break;
    };
    if (cutters.items.len == 0) {
        if (op == .intersect) return .{ .verts = &.{}, .tris = &.{} };
        if (purpose == .cut) return null;
    }
    var others = cutters.items;
    var rest: ?Solid = null;
    while (true) {
        const count = if (op == .subtract) try together(a, budget, others) else others.len;
        const body = if (rest) |*solid| solid[0..1] else left;
        const nearby = if (op == .subtract and body.len == 1) cutNearby(a, budget, tolerance, body[0], others[0..count], purpose, false) else error.BooleanOperationFailed;
        const result = nearby catch |err| if (err == error.BooleanOperationFailed) try settle(a, budget, tolerance, body, others[0..count], op, purpose, .outlined) else return err;
        if (result) |solid| rest = solid;
        others = others[count..];
        if (others.len == 0) return rest;
    }
}

/// Evaluates a multi-cutter subtraction in bounded batches, running `focus()`
/// per batch and recycling intermediate host buffers in ping-pong arenas so
/// many curved/complex cuts stay within the per-item memory and work budgets.
fn combineSubtractBatched(a: A, budget: *Budget, first: []const Solid, second: []const Solid, purpose: Purpose) Error!?Solid {
    var work_arena = std.heap.ArenaAllocator.init(budget.scratch);
    defer work_arena.deinit();
    const tmp = work_arena.allocator();

    const tolerance = toleranceOf(budget, &.{first});
    const left_boxes = try tmp.alloc(Box, first.len);
    for (first, left_boxes) |body, *box| box.* = .of(body.verts);

    var cutters: std.ArrayList(Solid) = .empty;
    try budget.chargePairs(first.len, second.len);
    for (second) |s| {
        const sb: Box = .of(s.verts);
        const pad: f64 = if (s.rounded != null) try maxDrift(budget, s) else 0;
        for (first, left_boxes) |body, lb| {
            const total_pad = pad + if (body.rounded != null) try maxDrift(budget, body) else 0;
            const expanded: Box = if (total_pad > 0) .{
                .lo = .{ sb.lo[0] - total_pad, sb.lo[1] - total_pad, sb.lo[2] - total_pad },
                .hi = .{ sb.hi[0] + total_pad, sb.hi[1] + total_pad, sb.hi[2] + total_pad },
            } else sb;
            if (meet(tolerance, lb, expanded)) {
                try cutters.append(tmp, s);
                break;
            }
        }
    }
    if (cutters.items.len == 0) {
        if (purpose == .cut) return null;
        return try settle(a, budget, tolerance, first, &.{}, .subtract, purpose, .outlined);
    }
    if (cutters.items.len > 1) budget.scaleForCuts(cutters.items.len - 1);

    var step_arenas = [2]std.heap.ArenaAllocator{
        .init(budget.scratch),
        .init(budget.scratch),
    };
    defer step_arenas[0].deinit();
    defer step_arenas[1].deinit();
    var batch_arena = std.heap.ArenaAllocator.init(budget.scratch);
    defer batch_arena.deinit();

    var active: usize = 0;
    var others = cutters.items;
    var rest: ?Solid = null;
    while (true) {
        _ = batch_arena.reset(.retain_capacity);
        const ba = batch_arena.allocator();
        const count = try together(ba, budget, others);
        const raw_body = if (rest) |*solid| solid[0..1] else first;

        const next_idx = 1 - active;
        _ = step_arenas[next_idx].reset(.free_all);
        const is_last = count == others.len;
        const dst = if (is_last) a else step_arenas[next_idx].allocator();

        const use_nearby = raw_body.len == 1 and raw_body[0].tris.len >= Far.least;
        var focused_left: []const Solid = raw_body;
        var focused_right: []const Solid = others[0..count];
        var did_focus = false;
        if (!use_nearby or raw_body[0].rounded != null) {
            focused_left, focused_right = try focus(ba, budget, raw_body, others[0..count]);
            did_focus = true;
        }

        const nearby = if (use_nearby)
            cutNearby(dst, budget, tolerance, focused_left[0], focused_right, purpose, !did_focus)
        else
            error.BooleanOperationFailed;
        const result = nearby catch |err| if (err == error.BooleanOperationFailed) blk: {
            if (!did_focus) {
                focused_left, focused_right = try focus(ba, budget, raw_body, others[0..count]);
            }
            break :blk try settle(dst, budget, tolerance, focused_left, focused_right, .subtract, purpose, .outlined);
        } else return err;

        others = others[count..];
        if (is_last) {
            if (result) |solid| return solid;
            if (rest) |solid| {
                return .{
                    .verts = try a.dupe(V, solid.verts),
                    .tris = try a.dupe(Tri, solid.tris),
                    .verts_are_welded = solid.verts_are_welded,
                    .rounded = solid.rounded,
                    .noise = solid.noise,
                };
            }
            return null;
        }
        if (result) |solid| {
            _ = step_arenas[active].reset(.free_all);
            active = next_idx;
            rest = solid;
            if (solid.tris.len == 0) {
                return .{ .verts = &.{}, .tris = &.{}, .verts_are_welded = true };
            }
        }
    }
}

/// Numbers from `lo` to `hi`. These two belong to it if it is `closed`.
const Interval = struct {
    lo: f64 = 0,
    hi: f64 = 0,
    closed: bool = true,

    /// All that rounds to this finite number of f32, up to half way to those next to
    /// it. What is just half way goes to the even one.
    fn around(x: f32) Interval {
        return .{ .lo = halfWay(x, -1), .hi = halfWay(x, 1), .closed = @as(u32, @bitCast(x)) & 1 == 0 };
    }

    fn halfWay(x: f32, side: f32) f64 {
        const next: f64 = std.math.nextAfter(f32, x, side * std.math.inf(f32));
        // Beyond the largest one, infinity stands for the next power of two.
        return 0.5 * (x + if (std.math.isInf(next)) std.math.copysign(@as(f64, 0x1p128), next) else next);
    }

    /// Whether they share a number. Ends that differ by no more than `noise` are
    /// taken for the same.
    fn meets(m: Interval, n: Interval, noise: f64) bool {
        if (m.lo + noise < n.hi and n.lo + noise < m.hi) return true;
        return m.closed and n.closed and m.lo <= n.hi + noise and n.lo <= m.hi + noise;
    }
};

/// Where a corner may have been before it was rounded to f32.
const Drift = struct {
    axes: [3]V,
    stored: [3]f64,
    cell: [3]Interval,

    fn init(frame: Solid.Frame, p: V) Drift {
        var drift: Drift = .{ .axes = frame.axes, .stored = undefined, .cell = undefined };
        for (&drift.stored, &drift.cell, coordinates(frame, p)) |*stored, *cell, x| {
            const nearest: f32 = @floatCast(x);
            stored.* = nearest;
            cell.* = .around(nearest);
        }
        return drift;
    }

    /// How far on it may have been from a point, in the direction of a normal.
    fn along(d: Drift, normal: V, from: [3]f64) Interval {
        var sum: Interval = .{};
        for (d.axes, d.cell, from) |axis, cell, x| {
            const slope = vec.dot(axis, normal);
            // An axis that placing has turned may lean by the rounding of f64.
            if (@abs(slope) < 0x1p-40) continue;
            const ends = [2]f64{ slope * (cell.lo - x), slope * (cell.hi - x) };
            sum.lo += lesser(ends[0], ends[1]);
            sum.hi += greater(ends[0], ends[1]);
            sum.closed = sum.closed and cell.closed;
        }
        return sum;
    }

    /// No less than the way to where it was, with some room for f64.
    fn length(d: Drift) f64 {
        var sum: f64 = 0;
        for (d.axes, d.stored, d.cell) |axis, x, cell| sum += vec.length(axis) * greater(x - cell.lo, cell.hi - x);
        return 0x1.01p0 * sum;
    }
};

/// The numbers of a point that are rounded in this frame.
fn coordinates(frame: Solid.Frame, p: V) [3]f64 {
    const f = frame.axes;
    const from = vec.sub(p, frame.origin);
    const size = vec.dot(f[0], vec.cross(f[1], f[2]));
    var result: [3]f64 = undefined;
    for (&result, 0..) |*x, i| x.* = vec.dot(from, vec.cross(f[(i + 1) % 3], f[(i + 2) % 3])) / size;
    return result;
}

/// Where a face of another solid passes a corner so closely that this very corner
/// may have been on it before rounding to f32, it was meant to lie there. Corners
/// that are exact stay.
fn focus(a: A, budget: *Budget, left: []const Solid, right: []const Solid) Error![2][]const Solid {
    const all = try std.mem.concat(a, Solid, &.{ left, right });
    var any_rounded = false;
    for (all) |s| if (s.rounded != null) {
        any_rounded = true;
        break;
    };
    if (!any_rounded) return .{ all[0..left.len], all[left.len..] };

    var scratch_arena = std.heap.ArenaAllocator.init(budget.scratch);
    defer scratch_arena.deinit();
    const tmp = scratch_arena.allocator();

    // The furthest that any corner of a solid may have moved.
    const furthest = try tmp.alloc(f64, all.len);
    @memset(furthest, 0);
    const boxes = try tmp.alloc(Box, all.len);
    for (all, boxes) |s, *box| box.* = .of(s.verts);

    var per_solid = std.heap.ArenaAllocator.init(budget.scratch);
    defer per_solid.deinit();

    for (all, 0..) |*s, i| if (s.rounded) |frame| {
        _ = per_solid.reset(.retain_capacity);
        const stmp = per_solid.allocator();
        const drifts = try stmp.alloc(Drift, s.verts.len);
        for (s.verts, drifts) |p, *drift| {
            drift.* = .init(frame, p);
            furthest[i] = greater(furthest[i], drift.length());
        }
        const box = boxes[i];
        var any_overlap = false;
        for (all, 0..) |other, j| {
            if (i == j or (other.rounded != null and j > i)) continue;
            if (!box.apart(boxes[j], furthest[i] + furthest[j])) {
                any_overlap = true;
                break;
            }
        }
        if (!any_overlap) continue;

        const verts = try stmp.dupe(V, s.verts);
        // Orthogonal directions in which a corner has been moved to a face, and
        // must not move again.
        const fixed = try stmp.alloc([3]V, verts.len);
        @memset(fixed, @splat(@splat(0)));
        const vtree: ?VertexTree = if (s.verts.len > 64) try .init(stmp, budget, s.verts) else null;
        var moved = false;

        const Snapper = struct {
            verts: []V,
            orig: []const V,
            drifts: []const Drift,
            fixed: [][3]V,
            frame: Solid.Frame,
            other_rounded: ?Solid.Frame,
            corner0: V,
            normal: V,
            reach: f64,
            noise: f64,
            moved: *bool,

            inline fn visit(ctx: @This(), id: usize) void {
                const from = ctx.orig[id];
                const height = vec.dot(vec.sub(from, ctx.corner0), ctx.normal);
                if (@abs(height) > ctx.reach) return;
                const foot = vec.sub(from, vec.scale(ctx.normal, height));
                const theirs: ?Drift = if (ctx.other_rounded) |f| .init(f, foot) else null;
                const face: Interval = if (theirs) |d| d.along(ctx.normal, d.stored) else .{};
                if (!ctx.drifts[id].along(ctx.normal, coordinates(ctx.frame, foot)).meets(face, ctx.noise)) return;
                var free = ctx.normal;
                const directions = &ctx.fixed[id];
                for (directions) |d| free = vec.sub(free, vec.scale(d, vec.dot(ctx.normal, d)));
                const slope = vec.length(free);
                // It is on a face that is hardly turned against this one.
                if (slope < 1e-3) return;
                const p = &ctx.verts[id];
                const to = vec.sub(p.*, vec.scale(free, vec.dot(vec.sub(p.*, ctx.corner0), ctx.normal) / (slope * slope)));
                if (vec.distance(to, from) > ctx.drifts[id].length() + if (theirs) |d| d.length() else 0) return;
                p.* = to;
                ctx.moved.* = true;
                for (directions) |*d| if (magnitude(d.*) == 0) {
                    d.* = vec.scale(free, 1 / slope);
                    break;
                };
            }
        };

        for (all, 0..) |other, j| {
            // Of two that are rounded, the second one moves.
            if (i == j or (other.rounded != null and j > i)) continue;
            const reach = furthest[i] + furthest[j];
            if (box.apart(boxes[j], reach)) continue;
            try budget.charge(other.tris.len);
            for (other.tris) |t| {
                const corners = [3]V{ other.verts[t[0]], other.verts[t[1]], other.verts[t[2]] };
                if (box.apart(.of(&corners), reach)) continue;
                const normal = vec.normalize(vec.cross(vec.sub(corners[1], corners[0]), vec.sub(corners[2], corners[0]))) orelse continue;
                var noise: f64 = 0;
                for (normal, s.noise, other.noise) |slope, ours, theirs| noise += @abs(slope) * (ours + theirs);
                const snapper: Snapper = .{
                    .verts = verts,
                    .orig = s.verts,
                    .drifts = drifts,
                    .fixed = fixed,
                    .frame = frame,
                    .other_rounded = other.rounded,
                    .corner0 = corners[0],
                    .normal = normal,
                    .reach = reach,
                    .noise = noise,
                    .moved = &moved,
                };
                if (vtree) |*vt| {
                    try vt.visitPlaneSlab(budget, corners[0], normal, reach, snapper);
                } else {
                    try budget.charge(verts.len);
                    for (0..verts.len) |id| snapper.visit(id);
                }
            }
        }
        if (moved) s.verts = try a.dupe(V, verts);
    };
    return .{ all[0..left.len], all[left.len..] };
}

/// Faces that graze each other can defeat one tolerance and not another. The
/// next one is finer, so it keeps all that the first would.
fn settle(a: A, budget: *Budget, first: Tolerance, left: []const Solid, right: []const Solid, op: Op, purpose: Purpose, faces: Faces) Error!?Solid {
    var tolerance = first;
    for (0..6) |_| {
        return arrange(a, budget, tolerance, left, right, op, purpose, faces, null) catch |err| {
            if (err != error.BooleanOperationFailed) return err;
            tolerance.everywhere /= 2;
            continue;
        };
    }
    return error.BooleanOperationFailed;
}

/// Whether two solids can share more than a film within the tolerance.
fn meet(tolerance: Tolerance, b: Box, c: Box) bool {
    for (0..3) |i| {
        if (!(lesser(b.hi[i], c.hi[i]) - greater(b.lo[i], c.lo[i]) > tolerance.everywhere)) return false;
    }
    return true;
}

fn toleranceOf(budget: *const Budget, sides: []const []const Solid) Tolerance {
    var extent: f64 = 0;
    for (sides) |side| for (side) |s| for (s.verts) |p| {
        extent = greater(extent, magnitude(p));
    };
    return .init(budget.precision, extent);
}

/// Maximum combined triangles of complex (non-box) cutters in one arrangement
/// batch before splitting into sequential localized cuts.
const max_batch_tris = 8_000;

/// How many cutters, from the first, fit in one arrangement.
fn together(a: A, budget: *Budget, cutters: []const Solid) Error!usize {
    const boxes = try a.alloc(Box, cutters.len);
    var met: usize = 0;
    var batch_tris: usize = 0;
    var all_boxes = true;
    for (cutters, boxes, 0..) |s, *box, i| {
        if (s.verts.len != 8 or s.tris.len != 12) all_boxes = false;
        if (i > 0 and !all_boxes and batch_tris + s.tris.len > max_batch_tris) return i;
        box.* = .of(s.verts);
        try budget.charge(i);
        for (boxes[0..i]) |other| met += @intFromBool(box.overlaps(other));
        if (met > meetings) return i;
        batch_tris += s.tris.len;
    }
    return cutters.len;
}

fn arrange(a: A, budget: *Budget, tolerance: Tolerance, left: []const Solid, right: []const Solid, op: Op, purpose: Purpose, faces: Faces, far: ?*Far) Error!?Solid {
    // When subtracting one closed solid from one closed solid, same-side plane
    // pairs cannot cross unless welding introduces a self-contact. Try skipping
    // same-side traces first and fall back to full tracing on any failure.
    const try_skip = op == .subtract and left.len == 1 and right.len == 1 and !purpose.checks();
    for ([_]bool{ true, false }) |fast| {
        if (fast and !try_skip) continue;
        var arena: std.heap.ArenaAllocator = .init(budget.scratch);
        defer arena.deinit();
        var state: Arrangement = .{
            .a = arena.allocator(),
            .passing = .init(budget.scratch),
            .budget = budget,
            .tolerance = tolerance,
            .op = op,
            .purpose = purpose,
            .boundary = faces,
            .far = far,
            .skip_same_side = fast,
        };
        defer state.passing.deinit();
        // Keep the large, growing arrays outside the arena so replacement
        // buffers release their predecessors against the same byte limit.
        defer state.uses.deinit(budget.scratch);
        defer state.spare.deinit(budget.scratch);
        defer state.planes.deinit(budget.scratch);
        defer state.regions.deinit(budget.scratch);
        const maybe = state.run(left, right) catch |err| {
            if (fast and err == error.BooleanOperationFailed) {
                if (far) |f| {
                    f.frontier = .empty;
                    f.edges = 0;
                    for (f.near) |corner| f.points[corner] = none;
                }
                continue;
            }
            return err;
        };
        const solid = maybe orelse return null;
        return .{ .verts = try a.dupe(V, solid.verts), .tris = try a.dupe(Tri, solid.tris), .verts_are_welded = far != null };
    }
    return error.BooleanOperationFailed;
}

/// Triangle-level BVH for a large cutter solid, used by `Reach` to reject host
/// faces that lie inside the cutter's coarse AABB yet strictly outside the
/// cutter's surface (e.g. above the flared skirt of an adjacent vault opening).
const CutterTree = struct {
    const leaf_size = 16;
    const Node = struct {
        grown: Box,
        first: u32,
        count: u32,
        right: u32,
    };

    order: []u32,
    tri_boxes: []Box,
    nodes: []Node,
    solid: Solid,

    fn init(a: A, budget: *Budget, tolerance: Tolerance, solid: Solid) Error!CutterTree {
        const n = solid.tris.len;
        const order = try a.alloc(u32, n);
        const tri_boxes = try a.alloc(Box, n);
        for (solid.tris, order, tri_boxes, 0..) |t, *id, *b, i| {
            id.* = @intCast(i);
            b.* = tolerance.grow(.of(&.{ solid.verts[t[0]], solid.verts[t[1]], solid.verts[t[2]] }), 0x1p-21);
        }
        var nodes: std.ArrayList(Node) = .empty;
        if (n > 0) {
            const depth: usize = 1 + std.math.log2_int(usize, n);
            try budget.chargePairs(n, depth);
            try nodes.ensureTotalCapacity(a, 2 * (n / leaf_size + 1));
            _ = try build(a, tri_boxes, order, 0, &nodes);
        }
        return .{ .order = order, .tri_boxes = tri_boxes, .nodes = nodes.items, .solid = solid };
    }

    fn build(a: A, tri_boxes: []const Box, slice: []u32, base: u32, nodes: *std.ArrayList(Node)) Error!u32 {
        var box: Box = .{};
        for (slice) |id| box.merge(tri_boxes[id]);
        const idx: u32 = @intCast(nodes.items.len);
        try nodes.append(a, .{ .grown = box, .first = base, .count = @intCast(slice.len), .right = none });
        if (slice.len <= leaf_size) return idx;
        const size = vec.sub(box.hi, box.lo);
        const axis: usize = if (size[0] >= size[1] and size[0] >= size[2]) 0 else if (size[1] >= size[2]) 1 else 2;
        const Along = struct {
            boxes: []const Box,
            axis: usize,
            fn before(ctx: @This(), x: u32, y: u32) bool {
                const xv = ctx.boxes[x].lo[ctx.axis] + ctx.boxes[x].hi[ctx.axis];
                const yv = ctx.boxes[y].lo[ctx.axis] + ctx.boxes[y].hi[ctx.axis];
                return if (xv != yv) xv < yv else x < y;
            }
        };
        std.mem.sortUnstable(u32, slice, Along{ .boxes = tri_boxes, .axis = axis }, Along.before);
        const half = slice.len / 2;
        _ = try build(a, tri_boxes, slice[0..half], base, nodes);
        const right = try build(a, tri_boxes, slice[half..], base + @as(u32, @intCast(half)), nodes);
        nodes.items[idx].count = 0;
        nodes.items[idx].right = right;
        return idx;
    }

    fn touchesBox(self: *const CutterTree, budget: *Budget, box: Box) Error!bool {
        if (self.nodes.len == 0) return false;
        var stack: [64]u32 = undefined;
        var top: usize = 1;
        stack[0] = 0;
        while (top > 0) {
            top -= 1;
            const idx = stack[top];
            const node = self.nodes[idx];
            try budget.charge(1);
            if (node.grown.apart(box, 0)) continue;
            if (node.count > 0) {
                for (self.order[node.first .. node.first + node.count]) |tid| {
                    if (!self.tri_boxes[tid].apart(box, 0)) return true;
                }
            } else {
                stack[top] = node.right;
                stack[top + 1] = idx + 1;
                top += 2;
            }
        }
        return false;
    }

    /// Returns true only when `p` is provably strictly outside `self.solid`
    /// via a +Z parity ray that clears every triangle edge/plane safely.
    /// Any grazing, vertical-wall shadow, or inside hit conservatively returns false.
    fn strictlyOutside(self: *const CutterTree, budget: *Budget, tolerance: Tolerance, p: V) Error!bool {
        if (self.nodes.len == 0) return true;
        const edge_slack = 4.0 * tolerance.at(p) + 0x1p-21 * magnitude(p);
        var stack: [64]u32 = undefined;
        var top: usize = 1;
        stack[0] = 0;
        var inside = false;
        while (top > 0) {
            top -= 1;
            const idx = stack[top];
            const node = self.nodes[idx];
            try budget.charge(1);
            if (p[0] < node.grown.lo[0] or p[0] > node.grown.hi[0] or
                p[1] < node.grown.lo[1] or p[1] > node.grown.hi[1] or
                node.grown.hi[2] < p[2]) continue;
            if (node.count > 0) {
                for (self.order[node.first .. node.first + node.count]) |tid| {
                    const tb = self.tri_boxes[tid];
                    if (p[0] < tb.lo[0] or p[0] > tb.hi[0] or p[1] < tb.lo[1] or p[1] > tb.hi[1] or tb.hi[2] < p[2]) continue;
                    const t = self.solid.tris[tid];
                    const pa = self.solid.verts[t[0]];
                    const pb = self.solid.verts[t[1]];
                    const pc = self.solid.verts[t[2]];
                    const n = vec.cross(vec.sub(pb, pa), vec.sub(pc, pa));
                    const nlen = vec.length(n);
                    if (!(nlen > 0) or @abs(n[2]) <= 1e-10 * nlen) return false;
                    const z = pa[2] + (n[0] * (pa[0] - p[0]) + n[1] * (pa[1] - p[1])) / n[2];
                    if (z < p[2] - edge_slack) continue;
                    // Reject rays passing within edge_slack of any projected edge.
                    for ([_][2]V{ .{ pa, pb }, .{ pb, pc }, .{ pc, pa } }) |edge| {
                        const dx = edge[1][0] - edge[0][0];
                        const dy = edge[1][1] - edge[0][1];
                        const len2 = dx * dx + dy * dy;
                        if (!(len2 > 0)) return false;
                        const cross2 = (p[0] - edge[0][0]) * dy - (p[1] - edge[0][1]) * dx;
                        if (cross2 * cross2 <= edge_slack * edge_slack * len2) {
                            const proj = (p[0] - edge[0][0]) * dx + (p[1] - edge[0][1]) * dy;
                            const pad_len = edge_slack * @sqrt(len2);
                            if (proj >= -pad_len and proj <= len2 + pad_len) return false;
                        }
                    }
                    var crossed = false;
                    for ([_][2]V{ .{ pa, pb }, .{ pb, pc }, .{ pc, pa } }) |edge| {
                        const lo, const hi = if (edge[0][1] < edge[1][1]) edge else .{ edge[1], edge[0] };
                        if ((lo[1] > p[1]) == (hi[1] > p[1])) continue;
                        if ((lo[1] - p[1]) * (hi[0] - lo[0]) < (lo[0] - p[0]) * (hi[1] - lo[1])) crossed = !crossed;
                    }
                    if (!crossed) continue;
                    if (z <= p[2] + edge_slack) return false;
                    inside = !inside;
                }
            } else {
                stack[top] = node.right;
                stack[top + 1] = idx + 1;
                top += 2;
            }
        }
        return !inside;
    }
};

/// The boxes of cutters, to look up which of them come close.
const Reach = struct {
    const Entry = struct {
        box: Box,
        index: u32,
    };

    a: A,
    tolerance: Tolerance,
    cutters: []const Solid,
    axis: usize = 0,
    /// By their low side along the axis.
    entries: []Entry,
    /// How far any box up to this one goes along the axis.
    furthest: []f64,
    /// Lazily built triangle BVHs for large cutters (> 64 triangles).
    trees: []?CutterTree,

    fn init(a: A, budget: *Budget, tolerance: Tolerance, cutters: []const Solid) Error!Reach {
        const entries = try a.alloc(Entry, cutters.len);
        const furthest = try a.alloc(f64, cutters.len);
        const trees = try a.alloc(?CutterTree, cutters.len);
        @memset(trees, null);
        var all: Box = .{};
        for (cutters, entries, 0..) |s, *entry, i| {
            entry.* = .{
                .box = tolerance.grow(.of(s.verts), 0x1p-21),
                .index = @intCast(i),
            };
            all.merge(entry.box);
        }
        var axis: usize = 0;
        for (1..3) |i| if (all.hi[i] - all.lo[i] > all.hi[axis] - all.lo[axis]) {
            axis = i;
        };
        try budget.chargePairs(cutters.len, 1 + std.math.log2_int(usize, cutters.len));
        std.mem.sort(Entry, entries, axis, struct {
            fn before(ax: usize, x: Entry, y: Entry) bool {
                return x.box.lo[ax] < y.box.lo[ax];
            }
        }.before);
        var max_hi = -std.math.inf(f64);
        for (entries, furthest) |entry, *f| {
            max_hi = greater(max_hi, entry.box.hi[axis]);
            f.* = max_hi;
        }
        return .{
            .a = a,
            .tolerance = tolerance,
            .cutters = cutters,
            .axis = axis,
            .entries = entries,
            .furthest = furthest,
            .trees = trees,
        };
    }

    fn touches(self: *Reach, budget: *Budget, box: Box, centroid: V) Error!bool {
        var lo: usize = 0;
        var hi = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.entries[mid].box.lo[self.axis] <= box.hi[self.axis]) lo = mid + 1 else hi = mid;
        }
        const last = lo;
        while (lo > 0 and self.furthest[lo - 1] >= box.lo[self.axis]) {
            lo -= 1;
            const entry = self.entries[lo];
            if (entry.box.apart(box, 0)) continue;
            const cutter = self.cutters[entry.index];
            if (cutter.tris.len <= 64) {
                try budget.charge(last - lo);
                return true;
            }
            if (self.trees[entry.index] == null) {
                self.trees[entry.index] = try .init(self.a, budget, self.tolerance, cutter);
            }
            const tree = &self.trees[entry.index].?;
            if (try tree.touchesBox(budget, box)) {
                try budget.charge(last - lo);
                return true;
            }
            if (!try tree.strictlyOutside(budget, self.tolerance, centroid)) {
                try budget.charge(last - lo);
                return true;
            }
        }
        try budget.charge(last - lo);
        return false;
    }
};

/// The faces of a solid that no cutter comes close to. They stay as they are and
/// only take part in winding numbers. The others join them along the frontier,
/// whose edges and points must stay in place.
const Far = struct {
    solid: Solid,
    faces: []const u32,
    /// Batches of those with the boxes around them.
    parts: []const Part,
    /// The corners that also belong to a face nearby, by their place there.
    near: []const u32,
    /// For each corner of the solid its point in the arrangement, or `none`.
    points: []u32,
    /// How often the far faces run from the lower to the higher end of an edge
    /// that they share with others.
    frontier: std.AutoHashMapUnmanaged([2]u32, i32) = .empty,
    /// Those of them that must meet a face nearby.
    edges: usize = 0,

    /// Below this, the whole solid takes no longer.
    const least = 1024;

    fn turnsOf(self: *const Far, lo: u32, hi: u32) i32 {
        return self.frontier.get(.{ lo, hi }) orelse 0;
    }

    /// `ids` are the points of the corners nearby.
    fn join(self: *Far, a: A, ids: []const u32, pts: []const V) Error!void {
        for (self.near, ids) |corner, id| self.points[corner] = id;
        for (self.faces) |face| {
            const t = self.solid.tris[face];
            for (t) |corner| {
                const id = self.points[corner];
                if (id == none) continue;
                const orig = self.solid.verts[corner];
                const welded = pts[id];
                if (welded[0] != orig[0] or welded[1] != orig[1] or welded[2] != orig[2]) return error.BooleanOperationFailed;
            }
            for (0..3) |k| {
                const from = self.points[t[k]];
                const to = self.points[t[(k + 1) % 3]];
                if (from == none or to == none or from == to) continue;
                const entry = try self.frontier.getOrPutValue(a, .{ @min(from, to), @max(from, to) }, 0);
                entry.value_ptr.* += if (from < to) 1 else -1;
            }
        }
        var kept: usize = 0;
        var it = self.frontier.valueIterator();
        while (it.next()) |n| kept += @intFromBool(n.* != 0);
        self.edges = kept;
    }
};

/// Spatial BVH over vertices to check whether any untouched far face comes
/// within f32 rounding of a non-coplanar vertex (`Plane.blurs`).
const VertexTree = struct {
    const leaf_size = 16;
    const Node = struct {
        box: Box,
        first: u32,
        count: u32,
        right: u32,
    };

    order: []u32,
    nodes: []Node,
    verts: []const V,

    fn init(a: A, budget: *Budget, verts: []const V) Error!VertexTree {
        const order = try a.alloc(u32, verts.len);
        for (order, 0..) |*id, i| id.* = @intCast(i);
        var nodes: std.ArrayList(Node) = .empty;
        if (verts.len > 0) {
            const depth: usize = 1 + std.math.log2_int(usize, verts.len);
            try budget.chargePairs(verts.len, depth);
            try nodes.ensureTotalCapacity(a, 2 * (verts.len / leaf_size + 1));
            _ = try build(a, verts, order, 0, &nodes);
        }
        return .{ .order = order, .nodes = nodes.items, .verts = verts };
    }

    fn build(a: A, verts: []const V, slice: []u32, base: u32, nodes: *std.ArrayList(Node)) Error!u32 {
        var box: Box = .{};
        for (slice) |id| box.add(verts[id]);
        const idx: u32 = @intCast(nodes.items.len);
        try nodes.append(a, .{ .box = box, .first = base, .count = @intCast(slice.len), .right = none });
        if (slice.len <= leaf_size) return idx;
        const size = vec.sub(box.hi, box.lo);
        const axis: usize = if (size[0] >= size[1] and size[0] >= size[2]) 0 else if (size[1] >= size[2]) 1 else 2;
        const Along = struct {
            verts: []const V,
            axis: usize,
            fn before(ctx: @This(), x: u32, y: u32) bool {
                const xv = ctx.verts[x][ctx.axis];
                const yv = ctx.verts[y][ctx.axis];
                return if (xv != yv) xv < yv else x < y;
            }
        };
        std.mem.sortUnstable(u32, slice, Along{ .verts = verts, .axis = axis }, Along.before);
        const half = slice.len / 2;
        _ = try build(a, verts, slice[0..half], base, nodes);
        const right = try build(a, verts, slice[half..], base + @as(u32, @intCast(half)), nodes);
        nodes.items[idx].count = 0;
        nodes.items[idx].right = right;
        return idx;
    }

    fn blursAny(self: *const VertexTree, budget: *Budget, tolerance: Tolerance, plane: *const Plane, near: Box) Error!bool {
        if (self.nodes.len == 0) return false;
        var stack: [64]u32 = undefined;
        var top: usize = 1;
        stack[0] = 0;
        while (top > 0) {
            top -= 1;
            const idx = stack[top];
            const node = self.nodes[idx];
            try budget.charge(1);
            if (node.box.apart(near, 0)) continue;
            if (node.count > 0) {
                try budget.charge(node.count);
                for (self.order[node.first .. node.first + node.count]) |id| {
                    const p = self.verts[id];
                    if (p[0] < near.lo[0] or p[0] > near.hi[0] or p[1] < near.lo[1] or p[1] > near.hi[1] or p[2] < near.lo[2] or p[2] > near.hi[2]) continue;
                    if (!tolerance.on(p, plane) and plane.blurs(p)) return true;
                }
            } else {
                stack[top] = node.right;
                stack[top + 1] = idx + 1;
                top += 2;
            }
        }
        return false;
    }

    /// Visits every vertex whose signed distance to the plane `(origin, normal)`
    /// could lie within `reach`, pruning subtrees whose AABB misses the slab.
    fn visitPlaneSlab(self: *const VertexTree, budget: *Budget, origin: V, normal: V, reach: f64, visitor: anytype) Error!void {
        if (self.nodes.len == 0) return;
        const origin_mag = magnitude(origin);
        var stack: [64]u32 = undefined;
        var top: usize = 1;
        stack[0] = 0;
        while (top > 0) {
            top -= 1;
            const idx = stack[top];
            const node = self.nodes[idx];
            try budget.charge(1);
            var min_h: f64 = 0;
            var max_h: f64 = 0;
            var box_mag = origin_mag;
            inline for (0..3) |k| {
                const nk = normal[k];
                const lo_d = node.box.lo[k] - origin[k];
                const hi_d = node.box.hi[k] - origin[k];
                min_h += if (nk >= 0) nk * lo_d else nk * hi_d;
                max_h += if (nk >= 0) nk * hi_d else nk * lo_d;
                box_mag = greater(box_mag, greater(@abs(node.box.lo[k]), @abs(node.box.hi[k])));
            }
            const slab = reach + 0x1p-46 * box_mag;
            if (min_h > slab or max_h < -slab) continue;
            if (node.count > 0) {
                try budget.charge(node.count);
                for (self.order[node.first .. node.first + node.count]) |id| {
                    visitor.visit(id);
                }
            } else {
                stack[top] = node.right;
                stack[top + 1] = idx + 1;
                top += 2;
            }
        }
    }
};

/// Checks whether any untouched far face blurs a non-coplanar vertex under f32
/// storage, matching the `Plane.blurs` check that full evaluation runs in `share()`.
fn farBlurs(budget: *Budget, tolerance: Tolerance, solid: Solid, faces: []const u32) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(budget.scratch);
    defer arena.deinit();
    var tree: ?VertexTree = null;
    for (faces) |face| {
        const t = solid.tris[face];
        const p0 = solid.verts[t[0]];
        const p1 = solid.verts[t[1]];
        const p2 = solid.verts[t[2]];
        const n64 = vec.cross(vec.sub(p1, p0), vec.sub(p2, p0));
        const len = vec.length(n64);
        if (!(len > 0)) continue;
        const box: Box = .of(&.{ p0, p1, p2 });
        const near = tolerance.grow(box, 0x1p-23);
        const plane: Plane = .{ .normal = vec.scale(n64, 1 / len), .origin = p0, .box = box };
        var max_blur: f64 = 0;
        for (plane.normal, box.lo, box.hi, near.lo, near.hi) |n, lo, hi, nlo, nhi| {
            max_blur += @abs(n) * (greater(@abs(nlo), @abs(nhi)) + greater(@abs(lo), @abs(hi)));
        }
        if (max_blur * 0x1p-24 <= tolerance.everywhere) continue;
        if (tree == null) tree = try .init(arena.allocator(), budget, solid.verts);
        if (try tree.?.blursAny(budget, tolerance, &plane, near)) return true;
    }
    return false;
}

/// Subtracts the cutters from what is close to them and leaves the rest of a
/// large solid alone. Fails where that saves little, and where the two parts do
/// not join edge to edge. The whole solid has to be evaluated then.
fn cutNearby(a: A, budget: *Budget, tolerance: Tolerance, solid: Solid, cutters: []const Solid, purpose: Purpose, focus_cutters: bool) Error!?Solid {
    if (solid.tris.len < Far.least or cutters.len == 0) return error.BooleanOperationFailed;
    var arena: std.heap.ArenaAllocator = .init(budget.scratch);
    defer arena.deinit();
    const tmp = arena.allocator();
    var reach: Reach = try .init(tmp, budget, tolerance, cutters);
    try budget.charge(solid.tris.len);
    var near: std.ArrayList(Tri) = .empty;
    const far = try tmp.alloc(u32, solid.tris.len);
    var count: usize = 0;
    var parts: std.ArrayList(Part) = .empty;
    var part: Part = .{ .side = 0, .first = 0, .last = 0, .box = .{} };
    for (solid.tris, 0..) |t, i| {
        const p0 = solid.verts[t[0]];
        const p1 = solid.verts[t[1]];
        const p2 = solid.verts[t[2]];
        const box: Box = .of(&.{ p0, p1, p2 });
        const centroid = vec.scale(vec.add(vec.add(p0, p1), p2), 1.0 / 3.0);
        if (try reach.touches(budget, box, centroid)) {
            try near.append(tmp, t);
            if (2 * near.items.len > solid.tris.len) return error.BooleanOperationFailed;
            continue;
        }
        // Any untouched face that collapses or flips when narrowed to f32 must
        // go through full evaluation so storage precision checks stay exact.
        const s0 = V{ @as(f32, @floatCast(p0[0])), @as(f32, @floatCast(p0[1])), @as(f32, @floatCast(p0[2])) };
        const s1 = V{ @as(f32, @floatCast(p1[0])), @as(f32, @floatCast(p1[1])), @as(f32, @floatCast(p1[2])) };
        const s2 = V{ @as(f32, @floatCast(p2[0])), @as(f32, @floatCast(p2[1])), @as(f32, @floatCast(p2[2])) };
        const n64 = vec.cross(vec.sub(p1, p0), vec.sub(p2, p0));
        const n32 = vec.cross(vec.sub(s1, s0), vec.sub(s2, s0));
        if (magnitude(n32) == 0 or vec.dot(n64, n32) <= 0) return error.BooleanOperationFailed;
        far[count] = @intCast(i);
        count += 1;
        part.box.merge(box);
        part.last = count;
        if (count - part.first == 64) {
            try parts.append(tmp, part);
            part = .{ .side = 0, .first = count, .last = count, .box = .{} };
        }
    }
    if (part.first != part.last) try parts.append(tmp, part);
    // The corners nearby, in the order of the solid.
    const points = try tmp.alloc(u32, solid.verts.len);
    @memset(points, none);
    for (near.items) |t| for (t) |corner| {
        points[corner] = 0;
    };
    var corners: std.ArrayList(u32) = .empty;
    var verts: std.ArrayList(V) = .empty;
    var near_pos: std.AutoHashMapUnmanaged([3]u64, void) = .empty;
    for (points, solid.verts, 0..) |*place, p, i| if (place.* != none) {
        place.* = @intCast(corners.items.len);
        try corners.append(tmp, @intCast(i));
        try verts.append(tmp, p);
        try near_pos.put(tmp, @bitCast(V{ p[0] + 0.0, p[1] + 0.0, p[2] + 0.0 }), {});
    };
    // Distinct source indices with identical coordinates on the frontier would
    // hide shared edges between `near` and `far`; fall back to full evaluation.
    if (near_pos.count() > 0) {
        try budget.charge(solid.verts.len);
        for (points, solid.verts) |place, p| if (place == none) {
            if (near_pos.contains(@bitCast(V{ p[0] + 0.0, p[1] + 0.0, p[2] + 0.0 }))) return error.BooleanOperationFailed;
        };
    }
    for (near.items) |*t| for (t) |*corner| {
        corner.* = points[corner.*];
    };
    var rest: Far = .{ .solid = solid, .faces = far[0..count], .parts = parts.items, .near = corners.items, .points = points };
    const near_solid: Solid = .{ .verts = verts.items, .tris = near.items, .noise = solid.noise };
    const active_cutters: []const Solid = if (focus_cutters) (try focus(tmp, budget, &.{near_solid}, cutters))[1] else cutters;
    const result = (try arrange(a, budget, tolerance, &.{near_solid}, active_cutters, .subtract, purpose, .outlined, &rest)) orelse return null;
    if (!budget.narrow and try farBlurs(budget, tolerance, solid, far[0..count])) budget.narrow = true;
    return result;
}

/// Accepts a boundary that encloses volume once, or an error when it has gaps,
/// crosses itself, is inside out or has a part without any thickness. Faces may
/// touch along parts of their edges.
pub fn close(a: A, budget: *Budget, solid: Solid, faces: Faces) Error!Solid {
    for (solid.verts) |p| for (p) |x| if (!std.math.isFinite(x)) return error.BooleanOperationFailed;
    const tolerance = toleranceOf(budget, &.{&.{solid}});
    const joined = try inspect(budget, tolerance, solid);
    if (joined and try convex(budget, tolerance, solid)) return solid;
    // Outlined inputs (e.g. concave lofted extrusions or face-void fallbacks)
    // may carry overlapping reversed coplanar triangles that `.contact` does
    // not inspect; always reconstruct them via `.check`.
    const purpose: Purpose = if (joined and faces != .outlined) .contact else .check;
    const boundary: Faces = if (faces == .folded_host) .exact else faces;
    const exact = settle(a, budget, tolerance, &.{solid}, &.{}, .join, purpose, boundary);
    const closed = (exact catch |err| blk: {
        // Only a single closed, connected host shell qualifies. In
        // particular, don't erase a free sheet or join separate components.
        if (err != error.BooleanOperationFailed or faces != .folded_host) return err;
        if (!joined and !try inspectEdges(budget, tolerance, solid, true)) return err;
        const rebuilt = try settle(a, budget, tolerance, &.{solid}, &.{}, .join, .check, .outlined) orelse return err;
        // Opposite coplanar layers have zero signed volume. Require the
        // winding-checked reconstruction to preserve the original volume.
        const before = volume6(solid);
        const after = volume6(rebuilt);
        if (!std.math.isFinite(before) or !(@abs(after - before) <= before * 1e-10)) return err;
        break :blk rebuilt;
    }) orelse return solid;
    return if (closed.tris.len > 0) closed else error.BooleanOperationFailed;
}

/// Whether an evaluated solid is still one when its corners are stored as f32.
/// Neither the material between two of its faces nor the space between them may
/// lose all its thickness, nor a triangle its area.
pub fn storable(a: A, budget: *Budget, solid: Solid) Error!bool {
    if (solid.tris.len == 0) return true;
    for (solid.verts) |p| {
        for (p) |x| if (!std.math.isFinite(@as(f32, @floatCast(x)))) return false;
    }
    for (solid.tris) |t| {
        const p0 = solid.verts[t[0]];
        const p1 = solid.verts[t[1]];
        const p2 = solid.verts[t[2]];
        const s0 = V{ @as(f32, @floatCast(p0[0])), @as(f32, @floatCast(p0[1])), @as(f32, @floatCast(p0[2])) };
        const s1 = V{ @as(f32, @floatCast(p1[0])), @as(f32, @floatCast(p1[1])), @as(f32, @floatCast(p1[2])) };
        const s2 = V{ @as(f32, @floatCast(p2[0])), @as(f32, @floatCast(p2[1])), @as(f32, @floatCast(p2[2])) };
        const n = vec.cross(vec.sub(s1, s0), vec.sub(s2, s0));
        if (!std.math.isFinite(n[0]) or !std.math.isFinite(n[1]) or !std.math.isFinite(n[2]) or magnitude(n) == 0) return false;
    }
    if (!budget.narrow) return true;
    const stored = try narrowed(a, solid);
    const checked = check: {
        const joined = inspect(budget, .finest, stored) catch |err| break :check err;
        _ = arrange(a, budget, .finest, &.{stored}, &.{}, .join, if (joined) .contact else .check, .apart, null) catch |err| break :check err;
    };
    checked catch |err| return if (err == error.BooleanOperationFailed) false else err;
    return true;
}

/// The solid without what the declared precision cannot tell apart, if f32 can
/// store that. An operand that nothing cuts never went through an arrangement,
/// so an outline whose points lie on a line but for their rounding still has
/// triangles along it that lose their area. Anything the model does tell apart
/// stays, so a part that only f32 loses leaves nothing to return here.
pub fn settled(a: A, budget: *Budget, solid: Solid) Error!?Solid {
    const tolerance = toleranceOf(budget, &.{&.{solid}});
    const rest = (arrange(a, budget, tolerance, &.{solid}, &.{}, .join, .result, .outlined, null) catch |err| return if (err == error.BooleanOperationFailed) null else err) orelse return null;
    if (rest.tris.len == 0 or !try storable(a, budget, rest)) return null;
    return rest;
}

/// Volume of a 1-ULP f32 boundary shell around `solid`, scaled by 6.
fn f32FilmVolume6(solid: Solid) f64 {
    var film6: f64 = 0;
    for (solid.tris) |t| {
        const p0 = solid.verts[t[0]];
        const p1 = solid.verts[t[1]];
        const p2 = solid.verts[t[2]];
        const area2 = vec.length(vec.cross(vec.sub(p1, p0), vec.sub(p2, p0)));
        const max_coord = greater(magnitude(p0), greater(magnitude(p1), magnitude(p2)));
        const ulp = greater(max_coord * std.math.floatEps(f32), std.math.floatTrueMin(f32));
        film6 += 3.0 * area2 * ulp;
    }
    return film6;
}

/// What a solid encloses once its corners are stored as f32. Only faces that then
/// lie on each other or change places are lost, and those that come as close to
/// that as it takes to get a solid which can be stored. Without one it fails.
pub fn collapsed(a: A, budget: *Budget, solid: Solid) Error!Solid {
    const stored = try narrowed(a, solid);
    budget.narrow = true;
    const orig_vol6 = volume6(solid);
    const film6 = f32FilmVolume6(solid);
    // A macroscopic solid far thicker than f32 quantization across its surface
    // must never silently collapse to empty; treat that as arrangement failure
    // so callers can try coarser tolerances or fall back to the uncut host.
    const must_remain_nonempty = orig_vol6 > 8.0 * film6;
    var tolerance: Tolerance = .finest;
    for ([_]f64{ tolerance.share, 0x1p-24, 0x1p-23, 0x1p-22, 0x1p-21, 0x1p-20, 0x1p-19 }) |share| {
        tolerance.share = share;
        const rest = (arrange(a, budget, tolerance, &.{stored}, &.{}, .join, .result, .outlined, null) catch |err| if (err == error.BooleanOperationFailed) continue else return err).?;
        if (must_remain_nonempty and rest.tris.len == 0) continue;
        if (try storable(a, budget, rest)) return rest;
    }
    return error.BooleanOperationFailed;
}

fn narrowed(a: A, solid: Solid) Error!Solid {
    const verts = try a.alloc(V, solid.verts.len);
    for (solid.verts, verts) |p, *q| for (p, q) |x, *y| {
        y.* = @as(f32, @floatCast(x));
    };
    return .{ .verts = verts, .tris = solid.tris };
}

/// Maximum distance any corner of a rounded solid can move during `focus()`.
fn maxDrift(budget: *Budget, solid: Solid) Error!f64 {
    const frame = solid.rounded orelse return 0;
    try budget.charge(solid.verts.len);
    var furthest: f64 = 0;
    for (solid.verts) |p| furthest = greater(furthest, Drift.init(frame, p).length());
    return furthest;
}

pub const Removal = enum { none, film, cut };

/// Whether the cutter removes nothing, only a sub-tolerance film (e.g. re-cutting
/// an already-cut hole whose walls jitter within model precision), or genuine solid
/// volume. One that cannot be cut is classified as `.cut`.
pub fn classifyRemoval(a: A, budget: *Budget, solid: Solid, cutter: Solid) Error!Removal {
    const box: Box = .of(solid.verts);
    const other: Box = .of(cutter.verts);
    if (!box.overlaps(other)) return .none;
    // The middle of what the boxes share is mostly well inside both.
    var middle: V = undefined;
    for (&middle, 0..) |*x, i| x.* = (greater(box.lo[i], other.lo[i]) + lesser(box.hi[i], other.hi[i])) / 2;
    const depth = 4 * toleranceOf(budget, &.{&.{solid}}).at(middle);
    // Require strict clearance past any coordinate movement `focus()` could
    // apply to f32-rounded operands before declaring a definite intersection.
    const clearance = depth + try maxDrift(budget, solid) + try maxDrift(budget, cutter);
    if (contains(cutter, middle, clearance) and contains(solid, middle, clearance)) return .cut;
    // A thin or bent solid is elsewhere. Look right behind its faces.
    try budget.charge(solid.tris.len);
    var tries: usize = 32;
    for (solid.tris) |t| {
        const corners = [3]V{ solid.verts[t[0]], solid.verts[t[1]], solid.verts[t[2]] };
        if (other.apart(.of(&corners), 0)) continue;
        const normal = vec.normalize(vec.cross(vec.sub(corners[1], corners[0]), vec.sub(corners[2], corners[0]))) orelse continue;
        const p = vec.sub(middleWithin(corners, other) orelse continue, vec.scale(normal, depth + clearance));
        try budget.charge(cutter.tris.len);
        if (contains(cutter, p, clearance)) {
            try budget.charge(solid.tris.len);
            if (contains(solid, p, clearance)) return .cut;
        }
        tries -= 1;
        if (tries == 0) break;
    }
    budget.last_cut_removed_vol3 = 0;
    budget.last_cut_removed_area = 0;
    budget.last_cut_tolerance = 0;
    const rest = subtract(a, budget, solid, &.{cutter}) catch |err| return if (err == error.BooleanOperationFailed) .cut else err;
    const cut_solid = rest orelse return .none;
    // Complete removal is never a sub-tolerance film.
    if (cut_solid.tris.len == 0) return .cut;
    const orig_vol = volume6(solid) / 6.0;
    const kept_vol = volume6(cut_solid) / 6.0;
    if (!(orig_vol > 0) or !(kept_vol > 0)) return .cut;
    var host_area: f64 = 0;
    for (solid.tris) |t| {
        const p0 = solid.verts[t[0]];
        const p1 = solid.verts[t[1]];
        const p2 = solid.verts[t[2]];
        host_area += 0.5 * vec.length(vec.cross(vec.sub(p1, p0), vec.sub(p2, p0)));
    }
    if (!(host_area > 0)) return .cut;
    const box_min_span = lesser(box.hi[0] - box.lo[0], lesser(box.hi[1] - box.lo[1], box.hi[2] - box.lo[2]));
    // Use min of AABB span and rotation-invariant mean thickness (2V/A) so thin
    // plates stay protected even when rotated off-axis.
    const host_thickness = lesser(box_min_span, 2.0 * orig_vol / host_area);
    const removed_vol = greater(budget.last_cut_removed_vol3 / 3.0, 0);
    const removed_area = budget.last_cut_removed_area;
    const film_limit = lesser(2.0 * budget.last_cut_tolerance, 0.01 * host_thickness);
    if (removed_area > 0 and removed_vol < 1e-3 * orig_vol and 2.0 * removed_vol <= film_limit * removed_area) {
        return .film;
    }
    return .cut;
}

/// Whether the cutter takes more than a film from the solid. Their boxes may
/// overlap without that. One that cannot be cut may do so.
pub fn removes(a: A, budget: *Budget, solid: Solid, cutter: Solid) Error!bool {
    return (try classifyRemoval(a, budget, solid, cutter)) != .none;
}

/// The middle of the corners of what a box leaves of a triangle.
fn middleWithin(corners: [3]V, box: Box) ?V {
    // Each of the six cuts adds one corner at most.
    var rings: [2][9]V = undefined;
    rings[0][0..3].* = corners;
    var count: usize = 3;
    for (0..6) |i| {
        const axis = i / 2;
        const sign: f64 = if (i % 2 == 0) 1 else -1;
        const limit = if (i % 2 == 0) box.hi[axis] else -box.lo[axis];
        const from = rings[i % 2][0..count];
        const to = &rings[1 - i % 2];
        count = 0;
        for (from, 0..) |p, k| {
            const q = from[(k + 1) % from.len];
            const x = limit - sign * p[axis];
            const y = limit - sign * q[axis];
            if (x >= 0) {
                to[count] = p;
                count += 1;
            }
            if ((x >= 0) != (y >= 0)) {
                to[count] = vec.add(p, vec.scale(vec.sub(q, p), x / (x - y)));
                count += 1;
            }
        }
        if (count < 3) return null;
    }
    var sum: V = @splat(0);
    for (rings[0][0..count]) |p| sum = vec.add(sum, p);
    return vec.scale(sum, 1 / @as(f64, @floatFromInt(count)));
}

/// Whether the solid is one piece whose faces join edge to edge, two at each.
/// One without volume inside is an error.
fn inspect(budget: *Budget, tolerance: Tolerance, solid: Solid) Error!bool {
    return inspectEdges(budget, tolerance, solid, false);
}

fn inspectEdges(budget: *Budget, tolerance: Tolerance, solid: Solid, comptime folded: bool) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(budget.scratch);
    defer arena.deinit();
    const a = arena.allocator();
    try budget.charge(8 * solid.tris.len);
    var volume: f64 = 0;
    // The two faces of a sheet each move by half its thickness.
    var film: f64 = 0;
    for (solid.tris) |t| {
        const p = solid.verts[t[0]];
        const n = vec.scale(vec.cross(vec.sub(solid.verts[t[1]], p), vec.sub(solid.verts[t[2]], p)), 0.5);
        volume += vec.dot(vec.sub(p, solid.verts[0]), n) / 3;
        film += tolerance.at(p) * vec.length(n) / 2;
    }
    if (!(volume > film)) return error.BooleanOperationFailed;
    var ids: std.AutoHashMapUnmanaged([3]u64, u32) = .empty;
    const same = try a.alloc(u32, solid.verts.len);
    for (solid.verts, same, 0..) |p, *id, i| {
        id.* = (try ids.getOrPutValue(a, @bitCast(V{ p[0] + 0.0, p[1] + 0.0, p[2] + 0.0 }), @intCast(i))).value_ptr.*;
    }
    const edges = try a.alloc(Edge, 3 * solid.tris.len);
    const root = try a.alloc(u32, solid.tris.len);
    for (solid.tris, root, 0..) |t, *r, i| {
        r.* = @intCast(i);
        for (0..3) |k| edges[3 * i + k] = .{ .face = @intCast(i), .from = same[t[k]], .to = same[t[(k + 1) % 3]] };
    }
    std.mem.sortUnstable(Edge, edges, {}, Edge.undirected);
    var i: usize = 0;
    while (i < edges.len) : (i += 2) {
        const x = edges[i];
        if (folded and i + 3 < edges.len and !Edge.undirected({}, x, edges[i + 3])) {
            // A triangulation diagonal can coincide with the boundary of a
            // folded-back face. Allow two pairs only, with opposite uses.
            if (x.from == x.to or (i + 4 < edges.len and !Edge.undirected({}, x, edges[i + 4]))) return false;
            var forward: usize = 1;
            for (edges[i + 1 ..][0..3]) |other| {
                forward += @intFromBool(other.from == x.from);
                root[find(root, x.face)] = find(root, other.face);
            }
            if (forward != 2) return false;
            i += 2;
            continue;
        }
        if (i + 1 == edges.len or x.from == x.to or x.from != edges[i + 1].to or x.to != edges[i + 1].from) return false;
        if (i + 2 < edges.len and !Edge.undirected({}, x, edges[i + 2])) return false;
        root[find(root, x.face)] = find(root, edges[i + 1].face);
    }
    for (0..root.len) |face| if (find(root, @intCast(face)) != find(root, 0)) return false;
    return true;
}

fn find(root: []u32, id: u32) u32 {
    var r = id;
    while (root[r] != r) {
        root[r] = root[root[r]];
        r = root[r];
    }
    return r;
}

/// Six times the signed volume, which is negative when faces turn inward.
pub fn volume6(s: Solid) f64 {
    var volume: f64 = 0;
    for (s.tris) |t| volume += vec.dot(vec.sub(s.verts[t[0]], s.verts[0]), vec.cross(vec.sub(s.verts[t[1]], s.verts[t[0]]), vec.sub(s.verts[t[2]], s.verts[t[0]])));
    return volume;
}

/// Whether a point is inside the solid and nowhere near its faces. All faces at
/// an edge decide alike on which side the ray passes.
fn contains(solid: Solid, p: V, depth: f64) bool {
    var inside = false;
    for (solid.tris) |t| {
        const a = vec.sub(solid.verts[t[0]], p);
        const b = vec.sub(solid.verts[t[1]], p);
        const c = vec.sub(solid.verts[t[2]], p);
        const n = vec.cross(vec.sub(b, a), vec.sub(c, a));
        if (@abs(vec.dot(a, n)) <= depth * vec.length(n)) {
            const box: Box = .of(&.{ a, b, c });
            for (box.lo, box.hi) |lo, hi| {
                if (lo > depth or hi < -depth) break;
            } else return false;
        }
        var crossed = false;
        for ([_][2]V{ .{ a, b }, .{ b, c }, .{ c, a } }) |edge| {
            const lo, const hi = if (edge[0][1] < edge[1][1]) edge else .{ edge[1], edge[0] };
            if ((lo[1] > 0) == (hi[1] > 0)) continue;
            if (lo[1] * (hi[0] - lo[0]) < lo[0] * (hi[1] - lo[1])) crossed = !crossed;
        }
        if (!crossed) continue;
        if (n[2] != 0 and vec.dot(a, n) / n[2] > 0) inside = !inside;
    }
    return inside;
}

/// Whether all vertices lie behind all faces. A few vertices mostly tell that
/// they do not, while a flat face with many holes has all of them behind it.
fn convex(budget: *Budget, tolerance: Tolerance, solid: Solid) Error!bool {
    const few = solid.verts.len / 16 + 1;
    for ([_]usize{ few, 1 }, 0..) |step, pass| {
        if (pass == 0 and step == 1) continue;
        for (solid.tris) |t| {
            try budget.charge(solid.verts.len / step);
            const p = solid.verts[t[0]];
            const n = vec.normalize(vec.cross(vec.sub(solid.verts[t[1]], p), vec.sub(solid.verts[t[2]], p))) orelse continue;
            var i: usize = 0;
            while (i < solid.verts.len) : (i += step) {
                const q = solid.verts[i];
                const height = vec.dot(vec.sub(q, p), n);
                if (height > tolerance.at(q)) return false;
            }
        }
    }
    return true;
}

const Plane = struct {
    normal: V,
    origin: V,
    box: Box = .{},
    /// Range of `uses` while those are sorted by plane.
    first: u32 = 0,
    last: u32 = 0,

    fn distance(p: *const Plane, q: V) f64 {
        return vec.dot(vec.sub(q, p.origin), p.normal);
    }

    /// Conservative `[lo, hi]` signed-distance interval of `box` to `p`, plus
    /// a rounding margin covering `Plane.distance` evaluation at any point in `box`.
    fn boxDistanceRange(p: *const Plane, box: Box) struct { lo: f64, hi: f64, err: f64 } {
        var lo: f64 = 0;
        var hi: f64 = 0;
        var mag: f64 = 0;
        for (0..3) |k| {
            const n = p.normal[k];
            const o = p.origin[k];
            const a = (box.lo[k] - o) * n;
            const b = (box.hi[k] - o) * n;
            lo += if (n >= 0) a else b;
            hi += if (n >= 0) b else a;
            mag += @abs(n) * (greater(@abs(box.lo[k]), @abs(box.hi[k])) + @abs(o));
        }
        return .{ .lo = lo, .hi = hi, .err = mag * 0x1p-48 };
    }

    /// Whether `q` could land on the plane or behind it once it and the corners
    /// in the plane are stored as f32.
    fn blurs(p: *const Plane, q: V) bool {
        var blur: f64 = 0;
        for (p.normal, q, p.box.lo, p.box.hi) |n, x, lo, hi| blur += @abs(n) * (@abs(x) + greater(@abs(lo), @abs(hi)));
        return @abs(p.distance(q)) <= blur * 0x1p-24;
    }

    /// Counterclockwise around the normal, without dividing.
    fn project(p: *const Plane, q: V) P {
        const k = p.axis();
        const i = (k + 1) % 3;
        const j = (k + 2) % 3;
        return if (p.normal[k] > 0) .{ q[i], q[j] } else .{ q[j], q[i] };
    }

    fn axis(p: *const Plane) usize {
        var k: usize = 0;
        for (1..3) |i| if (@abs(p.normal[i]) > @abs(p.normal[k])) {
            k = i;
        };
        return k;
    }
};

/// Finds planes by normal and distance. In a net of triangles nearly each has a
/// plane of its own, and comparing all with all takes quadratic work.
const PlaneIndex = struct {
    /// The first link of each bucket. What shares one by chance is told apart by
    /// the planes themselves.
    buckets: []u32,
    /// For each plane its links, by level and then for both of its sides.
    links: std.ArrayList(u32) = .empty,
    center: V,
    /// No point is further from the center.
    reach: f64,
    /// Worst-case f64 cancellation in `Plane.distance(q)` against a distant plane origin.
    roundoff: f64,
    /// No point has a larger tolerance (including `f64` cancellation slack).
    slack: f64,

    /// Sizes of the cells for normals. A triangle asks the finest level where it
    /// meets two along each axis at most.
    const levels = [_]f64{ 0x1p-18, 0x1p-13, 0x1p-8 };
    const per_plane = 2 * levels.len;
    /// Up to this many, comparing with all is faster.
    const few = 32;

    fn init(a: A, tolerance: Tolerance, points: []const V, faces: usize) Error!PlaneIndex {
        const box: Box = .of(points);
        const center = vec.scale(vec.add(box.lo, box.hi), 0.5);
        const extent = greater(magnitude(box.lo), magnitude(box.hi));
        const roundoff = 0x1p-48 * extent;
        const buckets = try a.alloc(u32, std.math.ceilPowerOfTwo(usize, 2 * faces) catch return error.GeometryTooLarge);
        @memset(buckets, none);
        return .{
            .buckets = buckets,
            .center = center,
            .reach = vec.distance(center, box.hi),
            .roundoff = roundoff,
            .slack = greater(tolerance.at(box.lo), tolerance.at(box.hi)) + 2 * roundoff,
        };
    }

    fn deinit(self: *PlaneIndex, a: A) void {
        a.free(self.buckets);
        self.links.deinit(a);
    }

    /// The size of a cell in distance from the center.
    fn step(self: *const PlaneIndex, level: usize) f64 {
        return levels[level] * self.reach + 2 * self.slack;
    }

    fn bucket(self: *const PlaneIndex, level: usize, cell: [4]i32) *u32 {
        const key = [5]i32{ cell[0], cell[1], cell[2], cell[3], @intCast(level) };
        const hash: usize = @truncate(std.hash.Wyhash.hash(0, std.mem.asBytes(&key)));
        return &self.buckets[hash & (self.buckets.len - 1)];
    }

    fn cellOf(x: f64, size: f64) i32 {
        return @trunc(@floor(x / size));
    }

    /// Planes are added in order.
    fn add(self: *PlaneIndex, a: A, plane: *const Plane) Error!void {
        const height = vec.dot(vec.sub(plane.origin, self.center), plane.normal);
        for (levels, 0..) |size, level| for ([_]f64{ 1, -1 }) |sign| {
            var cell: [4]i32 = undefined;
            for (cell[0..3], plane.normal) |*c, x| c.* = cellOf(sign * x, size);
            cell[3] = cellOf(sign * height, self.step(level));
            const head = self.bucket(level, cell);
            try self.links.append(a, head.*);
            head.* = @intCast(self.links.items.len - 1);
        };
    }

    /// The first plane that all three corners lie on, or `none`. Null when a
    /// triangle is so narrow that its normal says too little.
    fn find(self: *const PlaneIndex, budget: *Budget, tolerance: Tolerance, planes: []const Plane, corners: [3]V, normal: V, area: f64) Error!?u32 {
        var side: f64 = 0;
        var slack: f64 = 0;
        for (0..3) |k| {
            side = greater(side, vec.distance(corners[k], corners[(k + 1) % 3]));
            slack = greater(slack, tolerance.at(corners[k]));
        }
        // Along a plane that holds all corners, heights above it differ by two
        // tolerances (plus any f64 cancellation against a remote plane origin)
        // at most. So over its smallest width, `area / side`, the triangle
        // cannot lean further than this. The rest is for rounding.
        const eff_slack = slack + self.roundoff;
        const lean = 2.5 * eff_slack * side / area;
        const level = for (levels, 0..) |size, i| {
            if (2 * lean <= size) break i;
        } else return null;
        const height = vec.dot(vec.sub(corners[0], self.center), normal);
        const drop = 1.01 * (eff_slack + self.roundoff) + lean * self.reach;
        var lo: [4]i32 = undefined;
        var hi: [4]i32 = undefined;
        for (0..3) |k| {
            lo[k] = cellOf(normal[k] - lean, levels[level]);
            hi[k] = cellOf(normal[k] + lean, levels[level]);
        }
        lo[3] = cellOf(height - drop, self.step(level));
        hi[3] = cellOf(height + drop, self.step(level));
        var best: u32 = none;
        var visited: usize = 1;
        var cell = lo;
        cells: while (true) {
            var link = self.bucket(level, cell).*;
            while (link != none) : (link = self.links.items[link]) {
                visited += 1;
                const id: u32 = @intCast(link / per_plane);
                if (id >= best) continue;
                for (corners) |p| {
                    if (!tolerance.on(p, &planes[id])) break;
                } else best = id;
            }
            for (&cell, lo, hi) |*c, first, last| {
                if (c.* < last) {
                    c.* += 1;
                    continue :cells;
                }
                c.* = first;
            }
            break;
        }
        try budget.charge(visited);
        return best;
    }
};

const Face = struct { ids: Tri, plane: u32 = none };
/// A contiguous batch of faces on the left (0) or right (1) side.
const Part = struct { side: u1, first: usize, last: usize, box: Box };
/// One segment as it lies in one plane. `turns` counts how often each side's
/// face outline runs from `lo` to `hi`.
const Use = struct {
    lo: u32,
    hi: u32,
    plane: u32,
    turns: [2]i32 = .{ 0, 0 },
    /// Regions left and right of `lo` to `hi`, then the change of the winding
    /// in front of the plane when crossing from right to left.
    regions: [2]u32 = .{ none, none },
    step: [2]i32 = .{ 0, 0 },
};
/// A point where another segment of the same plane crosses this one.
const Crossing = struct {
    lo: u32,
    hi: u32,
    id: u32,

    fn before(_: void, x: Crossing, y: Crossing) bool {
        if (x.lo != y.lo) return x.lo < y.lo;
        return if (x.hi != y.hi) x.hi < y.hi else x.id < y.id;
    }
};
const Region = struct {
    /// How often each side's outward faces cover this region.
    cover: [2]i32 = .{ 0, 0 },
    /// Winding of each side in front of the plane.
    front: [2]i32 = .{ 0, 0 },
    area: f64 = 0,
    known: bool = false,
    counted: bool = false,
    /// How it bounds the left side, the right side and the result: 1 as a face
    /// along the plane normal, -1 against it.
    bounds: [3]i32 = @splat(0),

    fn covered(r: Region) bool {
        return r.cover[0] != 0 or r.cover[1] != 0;
    }
};
pub const Edge = struct {
    face: u32,
    from: u32,
    to: u32,

    pub fn undirected(_: void, x: Edge, y: Edge) bool {
        const a = [2]u32{ @min(x.from, x.to), @max(x.from, x.to) };
        const b = [2]u32{ @min(y.from, y.to), @max(y.from, y.to) };
        return if (a[0] != b[0]) a[0] < b[0] else a[1] < b[1];
    }
    fn byFace(_: void, x: Edge, y: Edge) bool {
        if (x.face != y.face) return x.face < y.face;
        return undirected({}, x, y);
    }
};

fn orient(a: P, b: P, c: P) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

const Coordinate = struct {
    x: f64,
    id: u32,

    fn before(_: void, a: Coordinate, b: Coordinate) bool {
        return a.x < b.x;
    }

    fn lowerBound(list: []const Coordinate, x: f64) usize {
        var lo: usize = 0;
        var hi = list.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (list[mid].x < x) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

/// Spatial BVH over `Part` face batches so winding rays skip distant regions
/// in O(log P) instead of scanning every patch of a large mesh or `Far` shell.
const PartTree = struct {
    const leaf_size = 4;
    const Node = struct {
        box: Box,
        first: u32,
        count: u32,
        right: u32,
    };

    order: []u32 = &.{},
    nodes: []Node = &.{},

    fn init(a: A, budget: *Budget, parts: []const Part) Error!PartTree {
        if (parts.len == 0) return .{};
        const order = try a.alloc(u32, parts.len);
        for (order, 0..) |*id, i| id.* = @intCast(i);
        var nodes: std.ArrayList(Node) = .empty;
        const depth: usize = 1 + std.math.log2_int(usize, parts.len);
        try budget.chargePairs(parts.len, depth);
        try nodes.ensureTotalCapacity(a, 2 * (parts.len / leaf_size + 1));
        _ = try build(a, parts, order, 0, &nodes);
        return .{ .order = order, .nodes = nodes.items };
    }

    fn build(a: A, parts: []const Part, slice: []u32, base: u32, nodes: *std.ArrayList(Node)) Error!u32 {
        var box: Box = .{};
        for (slice) |id| box.merge(parts[id].box);
        const idx: u32 = @intCast(nodes.items.len);
        try nodes.append(a, .{ .box = box, .first = base, .count = @intCast(slice.len), .right = none });
        if (slice.len <= leaf_size) return idx;
        const size = vec.sub(box.hi, box.lo);
        const axis: usize = if (size[0] >= size[1] and size[0] >= size[2]) 0 else if (size[1] >= size[2]) 1 else 2;
        const Along = struct {
            parts: []const Part,
            axis: usize,
            fn before(ctx: @This(), x: u32, y: u32) bool {
                const xv = ctx.parts[x].box.lo[ctx.axis] + ctx.parts[x].box.hi[ctx.axis];
                const yv = ctx.parts[y].box.lo[ctx.axis] + ctx.parts[y].box.hi[ctx.axis];
                return if (xv != yv) xv < yv else x < y;
            }
        };
        std.mem.sortUnstable(u32, slice, Along{ .parts = parts, .axis = axis }, Along.before);
        const half = slice.len / 2;
        _ = try build(a, parts, slice[0..half], base, nodes);
        const right = try build(a, parts, slice[half..], base + @as(u32, @intCast(half)), nodes);
        nodes.items[idx].count = 0;
        nodes.items[idx].right = right;
        return idx;
    }
};

const Arrangement = struct {
    a: A,
    /// Memory for the work on one plane.
    passing: std.heap.ArenaAllocator,
    budget: *Budget,
    tolerance: Tolerance,
    op: Op,
    purpose: Purpose,
    boundary: Faces = .outlined,
    /// What is left out of the left side.
    far: ?*Far = null,
    /// When true, skip tracing plane pairs that both belong exclusively to the same side.
    skip_same_side: bool = false,
    /// Whether two faces meet other than along an edge of both.
    contact: bool = false,
    /// Whether the right side changes any face of the left.
    changed: bool = false,
    /// Divergence-theorem volume*3 and boundary area of `left \cap right` during subtraction.
    removed_vol3: f64 = 0,
    removed_area: f64 = 0,
    /// Size of the welding grid.
    cell: f64 = 0,
    points: std.ArrayList(V) = .empty,
    /// Welding grid: the first point of a cell, then links between its points.
    cells: std.AutoHashMapUnmanaged([3]i64, u32) = .empty,
    chain: std.ArrayList(u32) = .empty,
    parts: std.ArrayList(Part) = .empty,
    faces: std.ArrayList(Face) = .empty,
    planes: std.ArrayList(Plane) = .empty,
    uses: std.ArrayList(Use) = .empty,
    /// Memory for sorting those.
    spare: std.ArrayList(Use) = .empty,
    starts: std.ArrayList(u32) = .empty,
    regions: std.ArrayList(Region) = .empty,
    crossings: std.ArrayList(Crossing) = .empty,
    /// The points in order along each axis.
    sorted: [3][]Coordinate = @splat(&.{}),
    /// Lazily built spatial BVHs over `parts` and `far.parts` for ray probes.
    part_tree: ?PartTree = null,
    far_part_tree: ?PartTree = null,
    /// Cross-plane degree-2 manifold region adjacency for winding propagation.
    manifold_starts: []u32 = &.{},
    manifold_edges: []ManifoldEdge = &.{},

    const ManifoldEdge = struct {
        target: u32,
        same_side: bool,
    };

    /// Whether to count faces that lie on each other. The left side is alone
    /// then. The right one takes its faces against the normal of their plane.
    fn layers(self: *const Arrangement) bool {
        return self.boundary != .outlined;
    }

    /// Null when the only solid on the left can stay as it is.
    fn run(self: *Arrangement, left: []const Solid, right: []const Solid) Error!?Solid {
        var vertices: usize = 0;
        var triangles: usize = 0;
        for ([_][]const Solid{ left, right }) |side| for (side) |s| {
            vertices +|= s.verts.len;
            triangles = std.math.add(usize, triangles, s.tris.len) catch return error.GeometryTooLarge;
        };
        // Arena growth would retain every previous backing array.
        if (triangles > 1024) {
            // A closed triangle mesh usually has about half as many welded
            // vertices as faces. Triangle soups can supply six times that
            // many raw points. Let disconnected shells grow as necessary.
            const estimate = @min(vertices, triangles / 2 + 1024);
            const cells = std.math.cast(u32, estimate) orelse return error.GeometryTooLarge;
            try self.faces.ensureTotalCapacityPrecise(self.a, triangles);
            try self.points.ensureTotalCapacityPrecise(self.a, estimate);
            try self.chain.ensureTotalCapacityPrecise(self.a, estimate);
            try self.cells.ensureTotalCapacity(self.a, cells);
        }
        for ([_][]const Solid{ left, right }) |side| for (side) |s| for (s.verts) |p| {
            self.cell = greater(self.cell, 64 * self.tolerance.at(p));
        };
        for (left) |s| {
            const ids = try self.admit(s, 0);
            if (self.far) |far| try far.join(self.a, ids, self.points.items);
        }
        for (right) |s| _ = try self.admit(s, 1);
        try self.assignPlanes();
        try self.outline();
        try self.intersectPlanes();
        // One piece that never meets itself has one inside, and `inspect` found
        // it to be the right one.
        if (self.purpose == .contact and !self.contact) return null;
        try self.refine();
        if (!try self.closed()) return error.BooleanOperationFailed;
        try self.groupByPlane();
        for (self.planes.items, 0..) |plane, i| {
            if (plane.first != plane.last) try self.divide(@intCast(i));
        }
        try self.unite();
        try self.measureSteps();
        try self.groupByPlane();
        for (self.planes.items, 0..) |plane, i| {
            if (plane.first != plane.last) try self.classify(@intCast(i));
        }
        if (!try self.consistent()) return error.BooleanOperationFailed;
        if (self.purpose == .cut and !self.changed) return null;
        if (self.op == .subtract and self.purpose == .cut) {
            self.budget.last_cut_removed_vol3 = self.removed_vol3;
            self.budget.last_cut_removed_area = self.removed_area;
            self.budget.last_cut_tolerance = self.tolerance.everywhere;
        }
        // The final sort is complete. Reuse its budget for triangulation.
        self.spare.deinit(self.budget.scratch);
        self.spare = .empty;
        return try self.build();
    }

    /// The existing point within the tolerance, or a new one.
    fn weld(self: *Arrangement, p: V) Error!u32 {
        const slack = self.tolerance.at(p);
        var lo: [3]i64 = undefined;
        var hi: [3]i64 = undefined;
        var home: [3]i64 = undefined;
        for (0..3) |i| {
            if (!(@abs(p[i]) < 1e15 * self.cell)) return error.BooleanOperationFailed;
            lo[i] = @trunc(@floor((p[i] - slack) / self.cell));
            hi[i] = @trunc(@floor((p[i] + slack) / self.cell));
            home[i] = @trunc(@floor(p[i] / self.cell));
        }
        var nearest: u32 = none;
        var best = slack;
        var x = lo[0];
        while (x <= hi[0]) : (x += 1) {
            var y = lo[1];
            while (y <= hi[1]) : (y += 1) {
                var z = lo[2];
                while (z <= hi[2]) : (z += 1) {
                    var id = self.cells.get(.{ x, y, z }) orelse none;
                    while (id != none) : (id = self.chain.items[id]) {
                        try self.budget.charge(1);
                        const d = vec.distance(self.points.items[id], p);
                        if (d <= best) {
                            best = d;
                            nearest = id;
                        }
                    }
                }
            }
        }
        if (nearest != none) return nearest;
        const id: u32 = @intCast(self.points.items.len);
        const cell = try self.cells.getOrPutValue(self.a, home, none);
        try self.points.append(self.a, p);
        try self.chain.append(self.a, cell.value_ptr.*);
        cell.value_ptr.* = id;
        return id;
    }

    /// The points of its corners.
    fn admit(self: *Arrangement, solid: Solid, side: u1) Error![]const u32 {
        const ids = try self.a.alloc(u32, solid.verts.len);
        for (solid.verts, ids) |p, *id| id.* = try self.weld(p);
        var first = self.faces.items.len;
        var box: Box = .{};
        for (solid.tris) |t| {
            const f = Tri{ ids[t[0]], ids[t[1]], ids[t[2]] };
            // A triangle that welds to a line leaves no gap: its two
            // remaining edges run along each other in opposite directions.
            if (f[0] == f[1] or f[1] == f[2] or f[2] == f[0]) continue;
            for (f) |id| box.add(self.points.items[id]);
            try self.faces.append(self.a, .{ .ids = f });
            // A winding ray need only visit nearby patches of a large mesh.
            // Keep source order and the same per-triangle inclusion rules.
            if (self.faces.items.len - first == 64) {
                try self.parts.append(self.a, .{ .side = side, .first = first, .last = self.faces.items.len, .box = box });
                first = self.faces.items.len;
                box = .{};
            }
        }
        if (first != self.faces.items.len) try self.parts.append(self.a, .{ .side = side, .first = first, .last = self.faces.items.len, .box = box });
        return ids;
    }

    /// Largest triangles first, so slivers follow a well defined plane.
    fn assignPlanes(self: *Arrangement) Error!void {
        const Ranked = struct {
            flat: bool,
            indexed: bool,
            area: f64,
            face: u32,
            normal: V,
            fn larger(_: void, x: @This(), y: @This()) bool {
                if (x.flat != y.flat) return y.flat;
                return if (x.area != y.area) x.area > y.area else x.face < y.face;
            }
        };
        var ranked: std.ArrayList(Ranked) = .empty;
        defer ranked.deinit(self.budget.scratch);
        try ranked.ensureTotalCapacityPrecise(self.budget.scratch, self.faces.items.len);
        const pts = self.points.items;
        for (self.faces.items, 0..) |f, i| {
            const corners = [3]V{ pts[f.ids[0]], pts[f.ids[1]], pts[f.ids[2]] };
            const u = vec.sub(corners[1], corners[0]);
            const n = vec.cross(u, vec.sub(corners[2], corners[0]));
            var flat = false;
            for (0..3) |k| flat = flat or self.tolerance.between(corners[k], corners[(k + 1) % 3], corners[(k + 2) % 3], 1);
            // Faces that are only a line within the tolerance still hold their
            // neighbours together. They join a plane of those where possible.
            const geometric = vec.normalize(n);
            try ranked.append(self.budget.scratch, .{
                .flat = flat,
                .indexed = !flat and geometric != null,
                .area = vec.length(n),
                .face = @intCast(i),
                .normal = geometric orelse vec.normalize(vec.cross(u, .{ 1, 0, 0 })) orelse vec.normalize(vec.cross(u, .{ 0, 1, 0 })) orelse continue,
            });
        }
        std.mem.sort(Ranked, ranked.items, {}, Ranked.larger);
        var index: ?PlaneIndex = null;
        defer if (index) |*x| x.deinit(self.budget.scratch);
        for (ranked.items) |r| {
            const f = &self.faces.items[r.face];
            if (self.planes.items.len > PlaneIndex.few) {
                if (index == null) index = try .init(self.budget.scratch, self.tolerance, pts, self.faces.items.len);
                const x = &index.?;
                for (self.planes.items[x.links.items.len / PlaneIndex.per_plane ..]) |*plane| try x.add(self.budget.scratch, plane);
                if (r.indexed) if (try x.find(self.budget, self.tolerance, self.planes.items, .{ pts[f.ids[0]], pts[f.ids[1]], pts[f.ids[2]] }, r.normal, r.area)) |found| {
                    f.plane = found;
                    if (found == none) {
                        f.plane = @intCast(self.planes.items.len);
                        try self.planes.append(self.budget.scratch, .{ .normal = r.normal, .origin = pts[f.ids[0]] });
                    }
                    continue;
                };
            }
            try self.budget.charge(self.planes.items.len);
            for (self.planes.items, 0..) |*plane, i| {
                for (f.ids) |id| {
                    if (!self.tolerance.on(pts[id], plane)) break;
                } else {
                    f.plane = @intCast(i);
                    break;
                }
            } else {
                f.plane = @intCast(self.planes.items.len);
                try self.planes.append(self.budget.scratch, .{ .normal = r.normal, .origin = pts[f.ids[0]] });
            }
        }
    }

    /// Sorts by three numbers, the last one first. They are all small, so count
    /// instead of comparing.
    fn sortUses(self: *Arrangement, comptime keys: [3]enum { lo, hi, plane }) Error!void {
        const count = self.uses.items.len;
        try self.spare.ensureTotalCapacityPrecise(self.budget.scratch, count);
        self.spare.items.len = count;
        inline for (keys) |key| {
            const name = @tagName(key);
            const limit = if (key == .plane) self.planes.items.len else self.points.items.len;
            try self.starts.resize(self.a, limit + 1);
            const starts = self.starts.items;
            @memset(starts, 0);
            for (self.uses.items) |*use| starts[@field(use, name) + 1] += 1;
            for (starts[1..], starts[0..limit]) |*n, before| n.* += before;
            for (self.uses.items) |*use| {
                const at = &starts[@field(use, name)];
                self.spare.items[at.*] = use.*;
                at.* += 1;
            }
            std.mem.swap(std.ArrayList(Use), &self.uses, &self.spare);
        }
    }

    fn addUse(self: *Arrangement, from: u32, to: u32, plane: u32, turns: [2]i32) Error!void {
        if (from == to) return;
        try self.uses.append(self.budget.scratch, if (from < to)
            .{ .lo = from, .hi = to, .plane = plane, .turns = turns }
        else
            .{ .lo = to, .hi = from, .plane = plane, .turns = .{ -turns[0], -turns[1] } });
    }

    /// Edges between coplanar triangles of a solid cancel, diagonals included.
    fn outline(self: *Arrangement) Error!void {
        // Most of these cancel or join, so sort them before they take the space
        // of whole segments.
        const Side = struct {
            lo: u32,
            hi: u32,
            plane: u32,
            side: u16,
            turn: i16,
            fn before(_: void, x: @This(), y: @This()) bool {
                if (x.plane != y.plane) return x.plane < y.plane;
                return if (x.lo != y.lo) x.lo < y.lo else x.hi < y.hi;
            }
        };
        var sides: std.ArrayList(Side) = .empty;
        defer sides.deinit(self.budget.scratch);
        try sides.ensureTotalCapacityPrecise(self.budget.scratch, 3 * self.faces.items.len);
        const seen = try self.a.alloc([2]bool, self.planes.items.len);
        @memset(seen, .{ false, false });
        const pts = self.points.items;
        for (self.parts.items) |part| {
            for (self.faces.items[part.first..part.last]) |f| {
                if (f.plane == none) continue;
                var side = part.side;
                if (self.layers()) {
                    const n = vec.cross(vec.sub(pts[f.ids[1]], pts[f.ids[0]]), vec.sub(pts[f.ids[2]], pts[f.ids[0]]));
                    side = @intFromBool(vec.dot(n, self.planes.items[f.plane].normal) < 0);
                    seen[f.plane][side] = true;
                    if (seen[f.plane][1 - side]) self.contact = true;
                }
                for (0..3) |i| {
                    const from = f.ids[i];
                    const to = f.ids[(i + 1) % 3];
                    sides.appendAssumeCapacity(.{ .lo = @min(from, to), .hi = @max(from, to), .plane = f.plane, .side = side, .turn = if (from < to) 1 else -1 });
                }
            }
        }
        std.mem.sortUnstable(Side, sides.items, {}, Side.before);
        // Count what is left first, so that nothing has to grow.
        var kept: usize = 0;
        for ([_]bool{ false, true }) |keep| {
            if (keep) try self.uses.ensureTotalCapacityPrecise(self.budget.scratch, kept);
            var i: usize = 0;
            while (i < sides.items.len) {
                const first = sides.items[i];
                var turns: [2]i32 = .{ 0, 0 };
                while (i < sides.items.len and !Side.before({}, first, sides.items[i])) : (i += 1) turns[sides.items[i].side] += sides.items[i].turn;
                if (turns[0] == 0 and turns[1] == 0) continue;
                if (keep) self.uses.appendAssumeCapacity(.{ .lo = first.lo, .hi = first.hi, .plane = first.plane, .turns = turns }) else kept += 1;
            }
        }
        self.findRanges();
        self.measurePlanes();
    }

    /// Sort by plane, join duplicates and record each plane's range.
    fn groupByPlane(self: *Arrangement) Error!void {
        try self.sortUses(.{ .hi, .lo, .plane });
        self.mergeUses();
        self.findRanges();
    }

    fn findRanges(self: *Arrangement) void {
        for (self.planes.items) |*p| {
            p.first = 0;
            p.last = 0;
        }
        for (self.uses.items, 0..) |use, i| {
            const p = &self.planes.items[use.plane];
            if (p.last == 0) p.first = @intCast(i);
            p.last = @intCast(i + 1);
        }
    }

    /// The box around each plane's segments.
    fn measurePlanes(self: *Arrangement) void {
        for (self.planes.items) |*p| p.box = .{};
        for (self.uses.items) |use| {
            const p = &self.planes.items[use.plane];
            p.box.add(self.points.items[use.lo]);
            p.box.add(self.points.items[use.hi]);
        }
    }

    fn mergeUses(self: *Arrangement) void {
        var kept: usize = 0;
        for (self.uses.items) |use| {
            if (kept > 0) {
                const last = &self.uses.items[kept - 1];
                if (last.lo == use.lo and last.hi == use.hi and last.plane == use.plane) {
                    for (&last.turns, use.turns) |*sum, n| sum.* += n;
                    continue;
                }
            }
            self.uses.items[kept] = use;
            kept += 1;
        }
        self.uses.items.len = kept;
    }

    fn usesOf(self: *Arrangement, plane: u32) []Use {
        const p = self.planes.items[plane];
        return self.uses.items[p.first..p.last];
    }

    fn intersectPlanes(self: *Arrangement) Error!void {
        const planes = self.planes.items;
        const plane_sides: ?[]u2 = if (self.skip_same_side) blk: {
            const sides = try self.a.alloc(u2, planes.len);
            @memset(sides, 0);
            for (self.uses.items) |use| {
                sides[use.plane] |= @as(u2, @intFromBool(use.turns[0] != 0)) | (@as(u2, @intFromBool(use.turns[1] != 0)) << 1);
            }
            break :blk sides;
        } else null;
        var used: std.ArrayList(u32) = .empty;
        const boxes = try self.a.alloc(Box, planes.len);
        for (planes, boxes, 0..) |plane, *box, i| {
            // Faces that cancel out leave a plane without any segments.
            if (plane.first == plane.last) continue;
            box.* = self.tolerance.grow(plane.box, 0x1p-23);
            try used.append(self.a, @intCast(i));
        }
        const order = used.items;
        var extent: Box = .{};
        var widths: V = @splat(0);
        for (order) |i| {
            extent.merge(boxes[i]);
            widths = vec.add(widths, vec.sub(boxes[i].hi, boxes[i].lo));
        }
        const span = vec.sub(extent.hi, extent.lo);
        var axis: usize = 0;
        for (1..3) |k| {
            if (span[k] > 0 and (span[axis] <= 0 or widths[k] * span[axis] < widths[axis] * span[k])) axis = k;
        }
        const SortCtx = struct {
            all: []Box,
            axis: usize,
            fn before(ctx: @This(), x: u32, y: u32) bool {
                const xl = ctx.all[x].lo[ctx.axis];
                const yl = ctx.all[y].lo[ctx.axis];
                return if (xl != yl) xl < yl else x < y;
            }
        };
        std.mem.sort(u32, order, SortCtx{ .all = boxes, .axis = axis }, SortCtx.before);
        var tracer: Tracer = try .init(self);
        defer tracer.found.deinit(self.budget.scratch);
        tracer.record = self.purpose != .contact or self.contact;
        while (true) {
            for (order, 0..) |p, i| {
                for (order[i + 1 ..]) |q| {
                    try self.budget.charge(1);
                    if (boxes[q].lo[axis] > boxes[p].hi[axis]) break;
                    if (plane_sides) |sides| {
                        if ((sides[p] | sides[q]) != 3) continue;
                    }
                    if (boxes[p].overlaps(boxes[q])) try tracer.trace(@min(p, q), @max(p, q));
                    if (!tracer.record and self.contact) break;
                }
                if (!tracer.record and self.contact) break;
            }
            if (tracer.record) break;
            // `run` ends here then.
            if (!self.contact) return;
            tracer.record = true;
        }
        try self.uses.appendSlice(self.budget.scratch, tracer.found.items);
    }

    /// Split segments at crossings and at every point they pass within the
    /// tolerance. Moving a segment through such a point can cause another
    /// contact, so repeat until the arrangement is stable.
    fn refine(self: *Arrangement) Error!void {
        for (0..6) |_| {
            try self.share();
            try self.groupByPlane();
            const before = self.points.items.len;
            for (0..self.planes.items.len) |i| try self.cross(@intCast(i));
            if (!try self.split() and self.points.items.len == before) return;
        }
        return error.BooleanOperationFailed;
    }

    /// Give a segment to every plane that both its ends lie on. The planes
    /// around a segment then agree on where it is.
    fn share(self: *Arrangement) Error!void {
        try self.sortUses(.{ .plane, .hi, .lo });
        self.mergeUses();
        self.measurePlanes();
        try self.sortPoints();
        const pts = self.points.items;
        // The planes through each point, in order.
        var on: std.ArrayList([2]u32) = .empty;
        defer on.deinit(self.budget.scratch);
        for (self.planes.items, 0..) |*plane, i| {
            if (plane.first == plane.last) continue;
            const near = self.tolerance.grow(plane.box, 0x1p-23);
            const range = self.candidates(near);
            try self.budget.charge(range.len + 1);
            for (range) |c| {
                const p = pts[c.id];
                if (self.tolerance.on(p, plane)) {
                    try on.append(self.budget.scratch, .{ c.id, @intCast(i) });
                } else if (!self.budget.narrow and plane.blurs(p)) self.budget.narrow = true;
            }
        }
        const starts = try self.a.alloc(u32, pts.len + 1);
        @memset(starts, 0);
        for (on.items) |pair| starts[pair[0] + 1] += 1;
        for (starts[1..], starts[0..pts.len]) |*n, previous| n.* += previous;
        const planes = try self.a.alloc(u32, on.items.len);
        const filled = try self.a.dupe(u32, starts[0..pts.len]);
        for (on.items) |pair| {
            planes[filled[pair[0]]] = pair[1];
            filled[pair[0]] += 1;
        }
        const count = self.uses.items.len;
        var i: usize = 0;
        while (i < count) {
            const lo = self.uses.items[i].lo;
            const hi = self.uses.items[i].hi;
            var others = planes[starts[hi]..starts[hi + 1]];
            for (planes[starts[lo]..starts[lo + 1]]) |plane| {
                while (others.len > 0 and others[0] < plane) others = others[1..];
                if (others.len == 0) break;
                if (others[0] != plane) continue;
                while (i < count and self.uses.items[i].lo == lo and self.uses.items[i].hi == hi and self.uses.items[i].plane < plane) i += 1;
                if (i < count and self.uses.items[i].lo == lo and self.uses.items[i].hi == hi and self.uses.items[i].plane == plane) continue;
                try self.uses.append(self.budget.scratch, .{ .lo = lo, .hi = hi, .plane = plane });
            }
            while (i < count and self.uses.items[i].lo == lo and self.uses.items[i].hi == hi) i += 1;
        }
    }

    fn sortPoints(self: *Arrangement) Error!void {
        const pts = self.points.items;
        if (self.sorted[0].len == pts.len) return;
        for (&self.sorted, 0..) |*list, axis| {
            list.* = try self.a.alloc(Coordinate, pts.len);
            for (list.*, pts, 0..) |*c, p, i| c.* = .{ .x = p[axis], .id = @intCast(i) };
            std.mem.sortUnstable(Coordinate, list.*, {}, Coordinate.before);
        }
    }

    /// The points inside a box and others, from the axis with the fewest.
    fn candidates(self: *Arrangement, near: Box) []const Coordinate {
        var range: []const Coordinate = self.sorted[0];
        for (self.sorted, near.lo, near.hi) |list, lo, hi| {
            const first = Coordinate.lowerBound(list, lo);
            const last = Coordinate.lowerBound(list, hi);
            if (last - first < range.len) range = list[first..last];
        }
        return range;
    }

    fn cross(self: *Arrangement, index: u32) Error!void {
        const plane = &self.planes.items[index];
        const Segment = struct {
            lo: u32,
            hi: u32,
            a: P,
            b: P,
            fn left(s: @This()) f64 {
                return lesser(s.a[0], s.b[0]);
            }
            fn before(_: void, x: @This(), y: @This()) bool {
                return x.left() < y.left();
            }
        };
        const uses = self.usesOf(index);
        if (uses.len < 2) return;
        defer _ = self.passing.reset(.retain_capacity);
        const segments = try self.passing.allocator().alloc(Segment, uses.len);
        for (uses, segments) |use, *s| s.* = .{
            .lo = use.lo,
            .hi = use.hi,
            .a = plane.project(self.points.items[use.lo]),
            .b = plane.project(self.points.items[use.hi]),
        };
        std.mem.sort(Segment, segments, {}, Segment.before);
        for (segments, 0..) |s, i| {
            const right = greater(s.a[0], s.b[0]);
            const bottom = lesser(s.a[1], s.b[1]);
            const top = greater(s.a[1], s.b[1]);
            for (segments[i + 1 ..], 0..) |t, n| {
                if (t.left() >= right) {
                    try self.budget.charge(n + 1);
                    break;
                }
                if (greater(t.a[1], t.b[1]) <= bottom or lesser(t.a[1], t.b[1]) >= top) continue;
                if (s.lo == t.lo or s.lo == t.hi or s.hi == t.lo or s.hi == t.hi) continue;
                const c = orient(s.a, s.b, t.a);
                const d = orient(s.a, s.b, t.b);
                if ((c > 0) == (d > 0) or c == 0 or d == 0) continue;
                const e = orient(t.a, t.b, s.a);
                const f = orient(t.a, t.b, s.b);
                if ((e > 0) == (f > 0) or e == 0 or f == 0) continue;
                // Within the plane they meet, but one may pass above the other.
                const p = self.pointAt(s.lo, s.hi, e / (e - f));
                const q = self.pointAt(t.lo, t.hi, c / (c - d));
                const id = try self.weld(vec.scale(vec.add(p, q), 0.5));
                for ([_][2]u32{ .{ s.lo, s.hi }, .{ t.lo, t.hi } }) |ends| {
                    if (id != ends[0] and id != ends[1]) try self.crossings.append(self.a, .{ .lo = ends[0], .hi = ends[1], .id = id });
                }
            } else try self.budget.charge(segments.len - i);
        }
    }

    /// The point at a share of the way from one point to another.
    fn pointAt(self: *Arrangement, from: u32, to: u32, t: f64) V {
        const p = self.points.items[from];
        return vec.add(p, vec.scale(vec.sub(self.points.items[to], p), t));
    }

    fn split(self: *Arrangement) Error!bool {
        try self.sortPoints();
        std.mem.sortUnstable(Crossing, self.crossings.items, {}, Crossing.before);
        var crossings = self.crossings.items;
        defer self.crossings.clearRetainingCapacity();
        const pts = self.points.items;
        const Stop = struct {
            t: f64,
            id: u32,
            fn before(_: void, x: @This(), y: @This()) bool {
                return x.t < y.t;
            }
        };
        var stops: std.ArrayList(Stop) = .empty;
        try self.sortUses(.{ .plane, .hi, .lo });
        const count = self.uses.items.len;
        var changed = false;
        var i: usize = 0;
        while (i < count) {
            const first = self.uses.items[i];
            var end = i + 1;
            while (end < count and self.uses.items[end].lo == first.lo and self.uses.items[end].hi == first.hi) end += 1;
            defer i = end;
            const from = pts[first.lo];
            const to = pts[first.hi];
            const range = self.candidates(self.tolerance.grow(.of(&.{ from, to }), 0));
            try self.budget.charge(range.len + 1);
            stops.clearRetainingCapacity();
            for (range) |candidate| {
                const id = candidate.id;
                if (id == first.lo or id == first.hi) continue;
                if (self.tolerance.between(pts[id], from, to, 1)) try stops.append(self.a, .{ .t = self.tolerance.project(pts[id], from, to)[0], .id = id });
            }
            while (crossings.len > 0 and Crossing.before({}, crossings[0], .{ .lo = first.lo, .hi = first.hi, .id = 0 })) crossings = crossings[1..];
            while (crossings.len > 0 and crossings[0].lo == first.lo and crossings[0].hi == first.hi) : (crossings = crossings[1..]) {
                const id = crossings[0].id;
                for (stops.items) |stop| {
                    if (stop.id == id) break;
                } else if (self.tolerance.between(pts[id], from, to, std.math.inf(f64))) try stops.append(self.a, .{ .t = self.tolerance.project(pts[id], from, to)[0], .id = id });
            }
            if (stops.items.len == 0) continue;
            changed = true;
            std.mem.sort(Stop, stops.items, {}, Stop.before);
            for (i..end) |k| {
                const use = self.uses.items[k];
                var prev = use.lo;
                for (stops.items) |stop| {
                    try self.addUse(prev, stop.id, use.plane, use.turns);
                    prev = stop.id;
                }
                try self.addUse(prev, use.hi, use.plane, use.turns);
                // Neutralize the original. It is dropped below.
                self.uses.items[k].lo = none;
            }
        }
        if (changed) {
            var kept: usize = 0;
            for (self.uses.items) |use| {
                if (use.lo == none) continue;
                self.uses.items[kept] = use;
                kept += 1;
            }
            self.uses.items.len = kept;
        }
        return changed;
    }

    /// Whether the faces of either side leave no open edge.
    fn closed(self: *Arrangement) Error!bool {
        try self.sortUses(.{ .plane, .hi, .lo });
        const uses = self.uses.items;
        var sum: [2]i32 = .{ 0, 0 };
        var first: usize = 0;
        var joined: usize = 0;
        for (uses, 0..) |use, i| {
            for (&sum, use.turns) |*s, n| s.* += n;
            if (i + 1 < uses.len and uses[i + 1].lo == use.lo and uses[i + 1].hi == use.hi) continue;
            if (self.far) |far| {
                const turns = far.turnsOf(use.lo, use.hi);
                sum[0] += turns;
                joined += @intFromBool(turns != 0);
            }
            if (self.layers()) {
                // A face that turns around into its own plane is a sheet.
                if (sum[0] != 0 and uses[first].plane == use.plane) return false;
                sum = .{ sum[0] + sum[1], 0 };
            }
            if (sum[0] != 0 or sum[1] != 0) return false;
            first = i + 1;
        }
        return if (self.far) |far| joined == far.edges else true;
    }

    /// Trace the regions between a plane's segments and count how often the
    /// faces of either side cover each one.
    fn divide(self: *Arrangement, index: u32) Error!void {
        const a = self.passing.allocator();
        defer _ = self.passing.reset(.retain_capacity);
        const uses = self.usesOf(index);
        const plane = &self.planes.items[index];
        // Half edge 2i runs from lo to hi of segment i, 2i+1 runs back.
        const Half = struct {
            origin: u32,
            id: u32,
            d: P,
            fn before(_: void, x: @This(), y: @This()) bool {
                if (x.origin != y.origin) return x.origin < y.origin;
                if (x.half() != y.half()) return x.half() < y.half();
                const turn = x.d[0] * y.d[1] - x.d[1] * y.d[0];
                return if (turn != 0) turn > 0 else x.id < y.id;
            }
            /// Angles below zero, from zero to less than 180 degrees, and 180.
            fn half(x: @This()) u2 {
                if (x.d[1] != 0) return @intFromBool(x.d[1] > 0);
                return if (x.d[0] > 0) 1 else 2;
            }
        };
        const halves = try a.alloc(Half, uses.len * 2);
        for (uses, 0..) |use, i| {
            const p = plane.project(self.points.items[use.lo]);
            const q = plane.project(self.points.items[use.hi]);
            const d = P{ q[0] - p[0], q[1] - p[1] };
            halves[2 * i] = .{ .origin = use.lo, .id = @intCast(2 * i), .d = d };
            halves[2 * i + 1] = .{ .origin = use.hi, .id = @intCast(2 * i + 1), .d = .{ -d[0], -d[1] } };
        }
        std.mem.sort(Half, halves, {}, Half.before);
        try self.budget.chargePairs(halves.len, 8);
        // The next edge around a region is the first one clockwise from the
        // way back.
        const next = try a.alloc(u32, halves.len);
        const vertex = try a.alloc(u32, halves.len);
        var nodes: std.ArrayList(struct { point: P, last: u32 }) = .empty;
        var start: usize = 0;
        while (start < halves.len) {
            var end = start + 1;
            while (end < halves.len and halves[end].origin == halves[start].origin) end += 1;
            for (start..end) |i| {
                const previous = halves[if (i == start) end - 1 else i - 1];
                next[halves[i].id ^ 1] = previous.id;
                vertex[halves[i].id] = @intCast(nodes.items.len);
            }
            try nodes.append(a, .{ .point = plane.project(self.points.items[halves[start].origin]), .last = halves[end - 1].id });
            start = end;
        }
        // Connected components of the segments.
        const root = try a.alloc(u32, nodes.items.len);
        for (root, 0..) |*r, i| r.* = @intCast(i);
        for (0..uses.len) |i| root[find(root, vertex[2 * i])] = find(root, vertex[2 * i + 1]);

        const cycle = try a.alloc(u32, halves.len);
        @memset(cycle, none);
        var areas: std.ArrayList(f64) = .empty;
        for (0..halves.len) |first| {
            if (cycle[first] != none) continue;
            const id: u32 = @intCast(areas.items.len);
            const origin = nodes.items[vertex[first]].point;
            var area: f64 = 0;
            var h: u32 = @intCast(first);
            while (cycle[h] == none) : (h = next[h]) {
                cycle[h] = id;
                area += orient(origin, nodes.items[vertex[h]].point, nodes.items[vertex[h ^ 1]].point);
            }
            if (h != first) return error.BooleanOperationFailed;
            try areas.append(a, area);
        }
        // The cycle around a component passes its leftmost vertex on the
        // left. It belongs to the region that contains the component.
        const Outer = struct {
            node: u32,
            point: P,
            fn before(_: void, x: @This(), y: @This()) bool {
                return if (x.point[0] != y.point[0]) x.point[0] < y.point[0] else x.point[1] < y.point[1];
            }
        };
        const leftmost = try a.alloc(u32, nodes.items.len);
        @memset(leftmost, none);
        for (nodes.items, 0..) |node, i| {
            const best = &leftmost[find(root, @intCast(i))];
            if (best.* == none or Outer.before({}, .{ .node = 0, .point = node.point }, .{ .node = 0, .point = nodes.items[best.*].point })) best.* = @intCast(i);
        }
        var outers: std.ArrayList(Outer) = .empty;
        for (leftmost) |node| if (node != none) try outers.append(a, .{ .node = node, .point = nodes.items[node].point });
        std.mem.sort(Outer, outers.items, {}, Outer.before);

        const outside: u32 = @intCast(self.regions.items.len);
        try self.regions.append(self.budget.scratch, .{});
        const region = try a.alloc(u32, areas.items.len);
        @memset(region, none);
        const pending = none - 1;
        for (outers.items) |outer| region[cycle[nodes.items[outer.node].last]] = pending;
        for (region, areas.items) |*r, area| if (r.* != pending) {
            r.* = @intCast(self.regions.items.len);
            try self.regions.append(self.budget.scratch, .{ .area = area });
        };
        try self.budget.chargePairs(outers.items.len, uses.len);
        for (outers.items) |outer| {
            // The nearest segment to the left has this component on the left
            // of its downward direction.
            var hit: u32 = none;
            var nearest = [2]f64{ -std.math.inf(f64), 0 };
            const own = find(root, outer.node);
            for (0..uses.len) |i| {
                var down: u32 = @intCast(2 * i);
                if (nodes.items[vertex[down]].point[1] < nodes.items[vertex[down ^ 1]].point[1]) down ^= 1;
                const high = nodes.items[vertex[down]].point;
                const low = nodes.items[vertex[down ^ 1]].point;
                if (!(low[1] <= outer.point[1] and outer.point[1] < high[1])) continue;
                const slope = (high[0] - low[0]) / (high[1] - low[1]);
                const x = low[0] + (outer.point[1] - low[1]) * slope;
                if (x > outer.point[0] or x < nearest[0] or (x == nearest[0] and slope < nearest[1])) continue;
                if (find(root, vertex[down]) == own) continue;
                nearest = .{ x, slope };
                hit = down;
            }
            const around = &region[cycle[nodes.items[outer.node].last]];
            around.* = if (hit == none) outside else region[cycle[hit]];
            // A component further left was resolved before this one.
            if (around.* >= pending) return error.BooleanOperationFailed;
            self.regions.items[around.*].area += areas.items[cycle[nodes.items[outer.node].last]];
        }
        for (uses, 0..) |*use, i| use.regions = .{ region[cycle[2 * i]], region[cycle[2 * i + 1]] };

        // Nothing covers the outside. Crossing an outline adds or removes it.
        const regions = self.regions.items;
        regions[outside].known = true;
        var changed = true;
        while (changed) {
            changed = false;
            try self.budget.charge(uses.len);
            for (uses) |use| {
                const l = &regions[use.regions[0]];
                const r = &regions[use.regions[1]];
                if (l.known == r.known) continue;
                for (0..2) |s| {
                    if (r.known) l.cover[s] = r.cover[s] + use.turns[s] else r.cover[s] = l.cover[s] - use.turns[s];
                }
                l.known = true;
                r.known = true;
                changed = true;
            }
        }
        for (uses) |use| for (0..2) |s| {
            if (regions[use.regions[0]].cover[s] != regions[use.regions[1]].cover[s] + use.turns[s]) return error.BooleanOperationFailed;
        };
        for (regions[outside..]) |*r| r.known = !r.covered();
    }

    /// Next to the line where two planes meet at a small angle, a region of
    /// one can have the same outline as a region of the other. Their faces
    /// coincide, so neither is in front. Give both to one plane.
    fn unite(self: *Arrangement) Error!void {
        const Outline = struct { sum: u64 = 0, count: u32 = 0, left: bool = false };
        const regions = self.regions.items;
        const outlines = try self.a.alloc(Outline, regions.len);
        @memset(outlines, .{});
        for (self.uses.items) |use| {
            if (use.regions[0] == use.regions[1]) continue;
            for (use.regions, [_]bool{ true, false }) |id, left| {
                const o = &outlines[id];
                // All planes have their segments in the same order.
                if (o.count == 0) o.left = left;
                o.sum +%= std.hash.Wyhash.hash(0, std.mem.asBytes(&[2]u32{ use.lo, use.hi }));
                o.count += 1;
            }
        }
        var found: std.AutoHashMapUnmanaged([2]u64, u32) = .empty;
        for (regions, outlines, 0..) |*r, o, i| {
            if (!r.covered()) continue;
            const entry = try found.getOrPutValue(self.a, .{ o.sum, o.count }, @intCast(i));
            const first = entry.value_ptr.*;
            if (first == i) continue;
            const alike = o.left == outlines[first].left;
            // Seen from the other side, what is along a normal is against it.
            if (!alike and self.layers()) std.mem.swap(i32, &r.cover[0], &r.cover[1]);
            for (&regions[first].cover, r.cover) |*sum, n| sum.* += if (alike) n else -n;
            r.cover = .{ 0, 0 };
            regions[first].known = !regions[first].covered();
            r.known = true;
        }
    }

    /// Walking in front of a plane across a segment passes every face that
    /// leaves the segment on that side.
    fn measureSteps(self: *Arrangement) Error!void {
        try self.sortUses(.{ .plane, .hi, .lo });
        const uses = self.uses.items;
        const regions = self.regions.items;
        const RawLink = struct { a: u32, b: u32, same_side: bool };
        var links: std.ArrayList(RawLink) = .empty;
        defer links.deinit(self.budget.scratch);
        var start: usize = 0;
        while (start < uses.len) {
            var end = start + 1;
            while (end < uses.len and uses[end].lo == uses[start].lo and uses[end].hi == uses[start].hi) end += 1;
            try self.budget.chargePairs(end - start, end - start);
            const dir = vec.sub(self.points.items[uses[start].hi], self.points.items[uses[start].lo]);
            for (uses[start..end]) |*use| for (uses[start..end]) |other| {
                if (other.plane == use.plane) continue;
                const side = vec.dot(dir, vec.cross(self.planes.items[use.plane].normal, self.planes.items[other.plane].normal));
                const cover = regions[other.regions[if (side > 0) 0 else 1]].cover;
                for (&use.step, cover) |*sum, n| sum.* += if (side > 0) n else -n;
            };
            if (!self.layers() and end - start == 2) {
                const use0 = uses[start];
                const use1 = uses[start + 1];
                const on_frontier = if (self.far) |far| far.frontier.contains(.{ use0.lo, use0.hi }) else false;
                if (use0.plane != use1.plane and !on_frontier and use0.regions[0] != use0.regions[1] and use1.regions[0] != use1.regions[1]) {
                    const cov0_l = regions[use0.regions[0]].covered();
                    const cov0_r = regions[use0.regions[1]].covered();
                    const cov1_l = regions[use1.regions[0]].covered();
                    const cov1_r = regions[use1.regions[1]].covered();
                    if (cov0_l != cov0_r and cov1_l != cov1_r) {
                        const s0: u1 = if (cov0_l) 0 else 1;
                        const s1: u1 = if (cov1_l) 0 else 1;
                        const c0 = use0.regions[s0];
                        const c1 = use1.regions[s1];
                        if (c0 != c1) {
                            const same_side = s0 == s1;
                            const cv0 = regions[c0].cover;
                            const cv1 = regions[c1].cover;
                            const matches = if (same_side)
                                cv0[0] == -cv1[0] and cv0[1] == -cv1[1]
                            else
                                cv0[0] == cv1[0] and cv0[1] == cv1[1];
                            if (matches) {
                                try links.append(self.budget.scratch, .{ .a = c0, .b = c1, .same_side = same_side });
                            }
                        }
                    }
                }
            }
            start = end;
        }
        if (links.items.len > 0) {
            const nreg = regions.len;
            const starts = try self.a.alloc(u32, nreg + 1);
            @memset(starts, 0);
            for (links.items) |link| {
                starts[link.a + 1] += 1;
                starts[link.b + 1] += 1;
            }
            for (starts[1..], starts[0..nreg]) |*n, prev| n.* += prev;
            const edges = try self.a.alloc(ManifoldEdge, 2 * links.items.len);
            const filled = try self.a.dupe(u32, starts[0..nreg]);
            for (links.items) |link| {
                edges[filled[link.a]] = .{ .target = link.b, .same_side = link.same_side };
                filled[link.a] += 1;
                edges[filled[link.b]] = .{ .target = link.a, .same_side = link.same_side };
                filled[link.b] += 1;
            }
            self.manifold_starts = starts;
            self.manifold_edges = edges;
        }
    }

    /// Flood-fills exact front winding numbers across clean degree-2 manifold
    /// edges separating adjacent planes, avoiding redundant ray probes on smooth
    /// or faceted curved surfaces.
    fn propagateManifold(self: *Arrangement, seed: u32) Error!void {
        if (self.manifold_starts.len == 0) return;
        const regions = self.regions.items;
        var queue: std.ArrayList(u32) = .empty;
        defer queue.deinit(self.budget.scratch);
        try queue.append(self.budget.scratch, seed);
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const cur = queue.items[head];
            const cr = regions[cur];
            const edges = self.manifold_edges[self.manifold_starts[cur]..self.manifold_starts[cur + 1]];
            for (edges) |edge| {
                const nb = &regions[edge.target];
                if (nb.known) continue;
                nb.front = if (edge.same_side)
                    .{ cr.front[0] + cr.cover[0], cr.front[1] + cr.cover[1] }
                else
                    cr.front;
                nb.known = true;
                try queue.append(self.budget.scratch, edge.target);
            }
        }
    }

    /// Probe one region of each covered area, then step to its neighbours over
    /// the longest segments. The direction of one that is hardly longer than
    /// the tolerance says little about which faces are in front.
    fn classify(self: *Arrangement, index: u32) Error!void {
        const uses = self.usesOf(index);
        const regions = self.regions.items;
        var any_unknown = false;
        for (uses) |use| {
            if (!regions[use.regions[0]].known or !regions[use.regions[1]].known) {
                any_unknown = true;
                break;
            }
        }
        if (any_unknown) {
            const Border = struct {
                length: f64,
                use: u32,
                fn longer(_: void, x: @This(), y: @This()) bool {
                    return if (x.length != y.length) x.length > y.length else x.use < y.use;
                }
            };
            const a = self.passing.allocator();
            defer _ = self.passing.reset(.retain_capacity);
            var borders: std.ArrayList(Border) = .empty;
            for (uses, 0..) |use, i| {
                if (use.regions[0] == use.regions[1] or !regions[use.regions[0]].covered() or !regions[use.regions[1]].covered()) continue;
                // The steps around it do not count the faces left out.
                if (self.far) |far| if (far.frontier.contains(.{ use.lo, use.hi })) continue;
                try borders.append(a, .{ .length = vec.distance(self.points.items[use.lo], self.points.items[use.hi]), .use = @intCast(i) });
            }
            std.mem.sort(Border, borders.items, {}, Border.longer);
            while (true) {
                spread: while (true) {
                    try self.budget.charge(borders.items.len + 1);
                    for (borders.items) |border| {
                        const use = uses[border.use];
                        const l = &regions[use.regions[0]];
                        const r = &regions[use.regions[1]];
                        if (l.known == r.known) continue;
                        const dst_id = if (r.known) use.regions[0] else use.regions[1];
                        for (0..2) |s| {
                            if (r.known) l.front[s] = r.front[s] + use.step[s] else r.front[s] = l.front[s] - use.step[s];
                        }
                        l.known = true;
                        r.known = true;
                        try self.propagateManifold(dst_id);
                        continue :spread;
                    }
                    break;
                }
                var largest: u32 = none;
                for (uses) |use| for (use.regions) |id| {
                    if (!regions[id].known and (largest == none or regions[id].area > regions[largest].area)) largest = id;
                };
                if (largest == none) break;
                const probed = try self.probeSample(index, largest);
                regions[largest].front = probed.winding;
                regions[largest].known = true;
                if (probed.clearance > 1) try self.propagateManifold(largest);
            }
        }
        for (uses) |use| for (use.regions) |id| {
            const r = &regions[id];
            if (!r.covered() or r.counted) continue;
            r.counted = true;
            var winding = [2][2]i32{ r.front, .{ r.front[0] + r.cover[0], r.front[1] + r.cover[1] } };
            if (self.layers()) {
                if (self.boundary == .apart and r.cover[0] != 0 and r.cover[1] != 0) return error.BooleanOperationFailed;
                // Between two faces that lie on each other there is nothing. So
                // every face takes one layer of what is on its inner side.
                for (&winding) |*w| w.* = .{ w[0] + w[1], 0 };
                if (winding[0][0] != -r.cover[1] or winding[1][0] != r.cover[0]) return error.BooleanOperationFailed;
            }
            if (self.purpose.checks()) for (winding) |w| if (w[0] < 0 or w[0] > 1) return error.BooleanOperationFailed;
            const front = [2]bool{ winding[0][0] > 0, winding[0][1] > 0 };
            const back = [2]bool{ winding[1][0] > 0, winding[1][1] > 0 };
            for (&r.bounds, [_]bool{ front[0], front[1], self.op.keeps(front[0], front[1]) }, [_]bool{ back[0], back[1], self.op.keeps(back[0], back[1]) }) |*bound, before, behind| {
                bound.* = @as(i32, @intFromBool(behind)) - @intFromBool(before);
            }
            if (r.bounds[2] != r.bounds[0]) {
                self.changed = true;
                if (self.op == .subtract and self.points.items.len > 0) {
                    const plane = &self.planes.items[index];
                    const axis_n = @abs(plane.normal[plane.axis()]);
                    if (axis_n > 0) {
                        const area3d = 0.5 * @abs(r.area) / axis_n;
                        const h = vec.dot(vec.sub(plane.origin, self.points.items[0]), plane.normal);
                        self.removed_vol3 += @as(f64, @floatFromInt(r.bounds[0] - r.bounds[2])) * area3d * h;
                        self.removed_area += area3d;
                    }
                }
            }
        };
    }

    /// Winding numbers just in front of a point well inside the region.
    fn probeSample(self: *Arrangement, index: u32, region: u32) Error!Sample {
        // Another solid can touch the region at a point or along a line, where
        // its winding is ambiguous. Symmetric models do so half way.
        var best: Sample = .{ .clearance = -1 };
        for ([_]f64{ 0.5, 0.37, 0.71, 0.18, 0.86 }) |fraction| {
            const s = try self.sample(index, region, fraction);
            if (s.clearance > best.clearance) best = s;
            if (best.clearance > 1) break;
        }
        return best;
    }

    /// `clearance` is the distance to the closest face the ray passes, in
    /// tolerances.
    const Sample = struct { winding: [2]i32 = .{ 0, 0 }, clearance: f64 = std.math.inf(f64) };

    fn sample(self: *Arrangement, index: u32, region: u32, fraction: f64) Error!Sample {
        const plane = &self.planes.items[index];
        const pts = self.points.items;
        const a = self.passing.allocator();
        // Scan the region between the two vertices furthest apart in height.
        var levels: std.ArrayList(f64) = .empty;
        const uses = self.usesOf(index);
        for (uses) |use| {
            if ((use.regions[0] == region) == (use.regions[1] == region)) continue;
            try levels.append(a, plane.project(pts[use.lo])[1]);
            try levels.append(a, plane.project(pts[use.hi])[1]);
        }
        if (levels.items.len == 0) return error.BooleanOperationFailed;
        std.mem.sort(f64, levels.items, {}, std.sort.asc(f64));
        var y: f64 = levels.items[0];
        var gap: f64 = 0;
        for (levels.items[1..], levels.items[0 .. levels.items.len - 1]) |hi, lo| if (hi - lo > gap) {
            gap = hi - lo;
            y = lo + gap * fraction;
        };
        const Hit = struct {
            x: f64,
            on: V,
            fn before(_: void, left: @This(), right: @This()) bool {
                return left.x < right.x;
            }
        };
        var hits: std.ArrayList(Hit) = .empty;
        for (uses) |use| {
            if ((use.regions[0] == region) == (use.regions[1] == region)) continue;
            const p = plane.project(pts[use.lo]);
            const q = plane.project(pts[use.hi]);
            if ((p[1] > y) == (q[1] > y)) continue;
            const t = (y - p[1]) / (q[1] - p[1]);
            try hits.append(a, .{ .x = p[0] + (q[0] - p[0]) * t, .on = vec.add(pts[use.lo], vec.scale(vec.sub(pts[use.hi], pts[use.lo]), t)) });
        }
        if (hits.items.len < 2) return error.BooleanOperationFailed;
        std.mem.sort(Hit, hits.items, {}, Hit.before);
        var point = hits.items[0].on;
        var width: f64 = 0;
        var i: usize = 0;
        while (i + 1 < hits.items.len) : (i += 2) {
            const w = hits.items[i + 1].x - hits.items[i].x;
            if (w <= width) continue;
            width = w;
            point = vec.add(hits.items[i].on, vec.scale(vec.sub(hits.items[i + 1].on, hits.items[i].on), fraction));
        }
        // Cast along the coordinate axis closest to the normal. Both
        // triangles at an edge decide alike on which side the ray passes.
        const k = plane.axis();
        const forward = plane.normal[k] > 0;
        const ray: Ray = .{ .point = point, .axis = k, .forward = forward, .slack = self.tolerance.at(point) };
        var result: Sample = .{};
        if (self.parts.items.len <= 16) {
            try self.budget.charge(self.parts.items.len);
            for (self.parts.items) |part| {
                if (ray.misses(part.box)) continue;
                try self.budget.charge(part.last - part.first);
                for (self.faces.items[part.first..part.last]) |f| {
                    if (f.plane == index) continue;
                    ray.pass(.{ pts[f.ids[0]], pts[f.ids[1]], pts[f.ids[2]] }, part.side, &result);
                }
            }
        } else {
            if (self.part_tree == null) self.part_tree = try .init(self.a, self.budget, self.parts.items);
            const tree = &self.part_tree.?;
            var stack: [64]u32 = undefined;
            var top: usize = 1;
            stack[0] = 0;
            while (top > 0) {
                top -= 1;
                const node_idx = stack[top];
                const node = tree.nodes[node_idx];
                try self.budget.charge(1);
                if (ray.misses(node.box)) continue;
                if (node.count > 0) {
                    for (tree.order[node.first .. node.first + node.count]) |pid| {
                        const part = self.parts.items[pid];
                        if (ray.misses(part.box)) continue;
                        try self.budget.charge(part.last - part.first);
                        for (self.faces.items[part.first..part.last]) |f| {
                            if (f.plane == index) continue;
                            ray.pass(.{ pts[f.ids[0]], pts[f.ids[1]], pts[f.ids[2]] }, part.side, &result);
                        }
                    }
                } else {
                    stack[top] = node.right;
                    stack[top + 1] = node_idx + 1;
                    top += 2;
                }
            }
        }
        if (self.far) |far| {
            if (far.parts.len <= 16) {
                try self.budget.charge(far.parts.len);
                for (far.parts) |part| {
                    if (ray.misses(part.box)) continue;
                    try self.budget.charge(part.last - part.first);
                    for (far.faces[part.first..part.last]) |face| {
                        const t = far.solid.tris[face];
                        ray.pass(.{ far.solid.verts[t[0]], far.solid.verts[t[1]], far.solid.verts[t[2]] }, 0, &result);
                    }
                }
            } else {
                if (self.far_part_tree == null) self.far_part_tree = try .init(self.a, self.budget, far.parts);
                const tree = &self.far_part_tree.?;
                var stack: [64]u32 = undefined;
                var top: usize = 1;
                stack[0] = 0;
                while (top > 0) {
                    top -= 1;
                    const node_idx = stack[top];
                    const node = tree.nodes[node_idx];
                    try self.budget.charge(1);
                    if (ray.misses(node.box)) continue;
                    if (node.count > 0) {
                        for (tree.order[node.first .. node.first + node.count]) |pid| {
                            const part = far.parts[pid];
                            if (ray.misses(part.box)) continue;
                            try self.budget.charge(part.last - part.first);
                            for (far.faces[part.first..part.last]) |face| {
                                const t = far.solid.tris[face];
                                ray.pass(.{ far.solid.verts[t[0]], far.solid.verts[t[1]], far.solid.verts[t[2]] }, 0, &result);
                            }
                        }
                    } else {
                        stack[top] = node.right;
                        stack[top + 1] = node_idx + 1;
                        top += 2;
                    }
                }
            }
        }
        return result;
    }

    const Ray = struct {
        point: V,
        axis: usize,
        forward: bool,
        slack: f64,

        fn misses(ray: Ray, box: Box) bool {
            const k = ray.axis;
            for ([_]usize{ (k + 1) % 3, (k + 2) % 3 }) |i| if (ray.point[i] < box.lo[i] or ray.point[i] > box.hi[i]) return true;
            return if (ray.forward) box.hi[k] < ray.point[k] - ray.slack else box.lo[k] > ray.point[k] + ray.slack;
        }

        fn pass(ray: Ray, corners: [3]V, side: u1, result: *Sample) void {
            const point = ray.point;
            const k = ray.axis;
            const u = (k + 1) % 3;
            const w = (k + 2) % 3;
            var inside = false;
            for (0..3) |c| {
                const p = corners[c];
                const q = corners[(c + 1) % 3];
                if ((p[w] > point[w]) == (q[w] > point[w])) continue;
                const lo, const hi = if (p[w] < q[w]) .{ p, q } else .{ q, p };
                if ((point[u] - lo[u]) * (hi[w] - lo[w]) < (hi[u] - lo[u]) * (point[w] - lo[w])) inside = !inside;
            }
            if (!inside) return;
            const p = corners[0];
            const n = vec.cross(vec.sub(corners[1], p), vec.sub(corners[2], p));
            if (n[k] == 0) return;
            const height = vec.dot(vec.sub(p, point), n);
            result.clearance = @min(result.clearance, @abs(height) / (vec.length(n) * ray.slack));
            if ((height / n[k] > 0) != ray.forward) return;
            result.winding[side] += if ((n[k] > 0) == ray.forward) 1 else -1;
        }
    };

    /// Whether the faces of both sides and those of the result leave no open
    /// edge. A wrong winding tears at least one of them, but not always the
    /// result: that may lack the faces altogether.
    fn consistent(self: *Arrangement) Error!bool {
        try self.sortUses(.{ .plane, .hi, .lo });
        const uses = self.uses.items;
        var sum: [3]i32 = @splat(0);
        for (uses, 0..) |use, i| {
            for (&sum, self.regions.items[use.regions[0]].bounds, self.regions.items[use.regions[1]].bounds) |*x, l, r| x.* += l - r;
            if (i + 1 < uses.len and uses[i + 1].lo == use.lo and uses[i + 1].hi == use.hi) continue;
            if (self.far) |far| {
                const turns = far.turnsOf(use.lo, use.hi);
                sum[0] += turns;
                sum[2] += turns;
            }
            for (sum) |x| if (x != 0) return false;
        }
        return true;
    }

    fn build(self: *Arrangement) Error!Solid {
        const a = self.a;
        // Face 2i faces along the normal of plane i, 2i+1 against it.
        var edges: std.ArrayList(Edge) = .empty;
        for (self.uses.items) |use| {
            const l = self.regions.items[use.regions[0]].bounds[2];
            const r = self.regions.items[use.regions[1]].bounds[2];
            if (l == r) continue;
            const face = 2 * use.plane;
            if (l == 1) try edges.append(a, .{ .face = face, .from = use.lo, .to = use.hi });
            if (r == 1) try edges.append(a, .{ .face = face, .from = use.hi, .to = use.lo });
            if (l == -1) try edges.append(a, .{ .face = face + 1, .from = use.hi, .to = use.lo });
            if (r == -1) try edges.append(a, .{ .face = face + 1, .from = use.lo, .to = use.hi });
        }
        if (edges.items.len == 0 and self.far == null) return .{ .verts = &.{}, .tris = &.{} };
        try self.straighten(&edges);
        std.mem.sortUnstable(Edge, edges.items, {}, Edge.byFace);
        // Triangulate the positions the stored mesh will have. Where a narrow
        // face crosses itself in those, use the exact ones.
        const stored = try a.alloc(V, self.points.items.len);
        for (stored, self.points.items) |*q, p| for (q, p) |*x, y| {
            x.* = @as(f32, @floatCast(y));
        };
        var tris: std.ArrayList(Tri) = .empty;
        var start: usize = 0;
        while (start < edges.items.len) {
            defer _ = self.passing.reset(.retain_capacity);
            var end = start + 1;
            while (end < edges.items.len and edges.items[end].face == edges.items[start].face) end += 1;
            const face = edges.items[start].face;
            var plane = self.planes.items[face / 2];
            if (face % 2 == 1) plane.normal = vec.scale(plane.normal, -1);
            const k = plane.axis();
            const u: usize = (k + 1) % 3;
            const w: usize = (k + 2) % 3;
            const axes: [2]usize = if (plane.normal[k] > 0) .{ u, w } else .{ w, u };
            const boundary = edges.items[start..end];
            const found = triangulate(self.passing.allocator(), self.budget, stored, axes, boundary) catch |err| exact: {
                if (err != error.BooleanOperationFailed) return err;
                break :exact try triangulate(self.passing.allocator(), self.budget, self.points.items, axes, boundary);
            };
            try tris.appendSlice(a, found);
            start = end;
        }
        if (self.far) |far| {
            try tris.ensureTotalCapacityPrecise(a, tris.items.len + far.faces.len);
            for (far.faces) |face| {
                var t = far.solid.tris[face];
                for (&t) |*corner| {
                    const id = &far.points[corner.*];
                    if (id.* == none) {
                        id.* = @intCast(self.points.items.len);
                        try self.points.append(a, far.solid.verts[corner.*]);
                    }
                    corner.* = id.*;
                }
                if (t[0] != t[1] and t[1] != t[2] and t[2] != t[0]) tris.appendAssumeCapacity(t);
            }
        }
        // Keep only the points the result uses.
        const ids = try a.alloc(u32, self.points.items.len);
        @memset(ids, none);
        var verts: std.ArrayList(V) = .empty;
        for (tris.items) |*t| for (t) |*id| {
            if (ids[id.*] == none) {
                ids[id.*] = @intCast(verts.items.len);
                try verts.append(a, self.points.items[id.*]);
            }
            id.* = ids[id.*];
        };
        return .{ .verts = verts.items, .tris = tris.items, .verts_are_welded = true };
    }

    /// Drop points in the middle of a straight edge, on all faces at once.
    fn straighten(self: *Arrangement, edges: *std.ArrayList(Edge)) Error!void {
        const a = self.a;
        const pts = self.points.items;
        // The two neighbours of a point, or `none` when it has more.
        const near = try a.alloc([2]u32, pts.len);
        @memset(near, .{ none, none });
        const corner = try a.alloc(bool, pts.len);
        @memset(corner, false);
        if (self.far) |far| for (far.faces) |face| for (far.solid.tris[face]) |c| {
            if (far.points[c] != none) corner[far.points[c]] = true;
        };
        for (edges.items) |e| for ([_][2]u32{ .{ e.from, e.to }, .{ e.to, e.from } }) |pair| {
            const n = &near[pair[0]];
            if (n[0] == pair[1] or n[1] == pair[1]) continue;
            if (n[0] == none) n[0] = pair[1] else if (n[1] == none) n[1] = pair[1] else corner[pair[0]] = true;
        };
        for (near, corner, pts) |n, *c, p| {
            if (n[1] == none or !self.tolerance.between(p, pts[n[0]], pts[n[1]], 0.5)) c.* = true;
        }
        // Many slight bends in a row can add up to a curve. Along each run
        // keep a point where the straight edge would leave the others.
        var passed: std.ArrayList(u32) = .empty;
        const visited = try a.dupe(bool, corner);
        for (edges.items) |e| for ([_][2]u32{ .{ e.from, e.to }, .{ e.to, e.from } }) |pair| {
            if (!corner[pair[0]] or visited[pair[1]]) continue;
            passed.clearRetainingCapacity();
            var anchor = pair[0];
            var prev = pair[0];
            var at = pair[1];
            while (true) {
                try self.budget.charge(passed.items.len + 1);
                for (passed.items) |id| if (!self.tolerance.between(pts[id], pts[anchor], pts[at], 0.5)) {
                    corner[prev] = true;
                    anchor = prev;
                    passed.clearRetainingCapacity();
                    break;
                };
                if (visited[at]) break;
                visited[at] = true;
                try passed.append(a, at);
                const n = near[at];
                const following = if (n[0] == prev) n[1] else n[0];
                prev = at;
                at = following;
            }
        };
        var kept: usize = 0;
        for (edges.items) |e| {
            if (!corner[e.from]) continue;
            var prev = e.from;
            var at = e.to;
            while (!corner[at]) {
                const n = near[at];
                const following = if (n[0] == prev) n[1] else n[0];
                prev = at;
                at = following;
            }
            edges.items[kept] = .{ .face = e.face, .from = e.from, .to = at };
            kept += 1;
        }
        edges.items.len = kept;
    }
};

/// Where the faces of two planes both cover the line the planes share.
///
/// A point is above, below or on the other plane, and an edge crosses it at
/// one place, whichever of its faces asks. So the pieces found for the faces
/// around an edge or a vertex always join.
const Tracer = struct {
    arrangement: *Arrangement,
    record: bool = true,
    found: std.ArrayList(Use) = .empty,
    events: std.ArrayList(Event) = .empty,
    ends: [2]std.ArrayList(Span) = .{ .empty, .empty },
    /// The segments of all planes, those of a large one by place.
    order: []u32,
    /// For each large plane the first of its boxes, or `none`.
    starts: []u32,
    /// Around every `batch` segments of a large plane.
    boxes: []const Box,

    const batch = 16;
    /// Position along the line and height above the other plane, per end.
    const Span = struct { end: [2]P, turns: [2]i32 };
    /// A part of the line, with some room for the tolerance.
    const Window = struct { from: f64 = -std.math.inf(f64), to: f64 = std.math.inf(f64) };

    fn init(s: *Arrangement) Error!Tracer {
        const order = try s.a.alloc(u32, s.uses.items.len);
        for (order, 0..) |*id, i| id.* = @intCast(i);
        const starts = try s.a.alloc(u32, s.planes.items.len);
        var boxes: std.ArrayList(Box) = .empty;
        for (s.planes.items, starts) |plane, *start| {
            start.* = none;
            const own = order[plane.first..plane.last];
            if (own.len <= 4 * batch) continue;
            start.* = @intCast(boxes.items.len);
            const depth: usize = std.math.log2_int(usize, own.len);
            try s.budget.chargePairs(own.len, depth * depth);
            try gather(s, own, &boxes);
        }
        return .{ .arrangement = s, .order = order, .starts = starts, .boxes = boxes.items };
    }

    /// Halves the segments along the longer way until each batch has its place.
    fn gather(s: *Arrangement, own: []u32, boxes: *std.ArrayList(Box)) Error!void {
        var box: Box = .{};
        for (own) |i| for ([_]u32{ s.uses.items[i].lo, s.uses.items[i].hi }) |id| box.add(s.points.items[id]);
        if (own.len <= batch) return boxes.append(s.a, box);
        const size = vec.sub(box.hi, box.lo);
        const Along = struct {
            s: *Arrangement,
            axis: usize,
            fn middle(x: @This(), i: u32) f64 {
                const use = x.s.uses.items[i];
                return x.s.points.items[use.lo][x.axis] + x.s.points.items[use.hi][x.axis];
            }
            fn before(x: @This(), i: u32, j: u32) bool {
                const y = x.middle(i);
                const z = x.middle(j);
                return if (y != z) y < z else i < j;
            }
        };
        std.mem.sortUnstable(u32, own, Along{ .s = s, .axis = if (size[0] >= size[1] and size[0] >= size[2]) 0 else if (size[1] >= size[2]) 1 else 2 }, Along.before);
        const half = std.mem.alignForward(usize, own.len / 2, batch);
        try gather(s, own[0..half], boxes);
        try gather(s, own[half..], boxes);
    }

    /// Whether anything in the box can lie in this part of the line.
    fn within(box: Box, origin: V, dir: V, window: Window) bool {
        var lo: f64 = 0;
        var hi: f64 = 0;
        for (box.lo, box.hi, origin, dir) |first, last, o, d| {
            const x = (first - o) * d;
            const y = (last - o) * d;
            lo += lesser(x, y);
            hi += greater(x, y);
        }
        return lo <= window.to and hi >= window.from;
    }

    /// How far along the line the outline of a small plane reaches, or null if
    /// it does not cover any of it.
    fn windowOf(self: *Tracer, small: u32, other: *const Plane, origin: V, dir: V) Error!?Window {
        const s = self.arrangement;
        const uses = s.usesOf(small);
        try s.budget.charge(uses.len);
        var window: Window = .{ .from = std.math.inf(f64), .to = -std.math.inf(f64) };
        var slack: f64 = 0;
        for (uses) |use| {
            var heights: [2]f64 = undefined;
            var along: [2]f64 = undefined;
            for ([_]u32{ use.lo, use.hi }, &heights, &along) |id, *height, *t| {
                const x = s.points.items[id];
                height.* = other.distance(x);
                t.* = vec.dot(vec.sub(x, origin), dir);
                slack = greater(slack, s.tolerance.at(x));
                if (@abs(height.*) <= s.tolerance.at(x)) {
                    height.* = 0;
                    window.from = lesser(window.from, t.*);
                    window.to = greater(window.to, t.*);
                }
            }
            if (heights[0] * heights[1] >= 0) continue;
            const t = along[0] + (along[1] - along[0]) * (heights[0] / (heights[0] - heights[1]));
            window.from = lesser(window.from, t);
            window.to = greater(window.to, t);
        }
        if (!(window.from < window.to)) return null;
        return .{ .from = window.from - 16 * slack, .to = window.to + 16 * slack };
    }

    const Event = struct {
        t: f64,
        id: u32,
        at: V,
        fn before(_: void, x: Event, y: Event) bool {
            return x.t < y.t;
        }
    };

    fn trace(self: *Tracer, p: u32, q: u32) Error!void {
        const s = self.arrangement;
        const planes = s.planes.items;
        const line = vec.cross(planes[p].normal, planes[q].normal);
        const sine = vec.length(line);
        if (!(sine > 1e-12)) return;
        const dir = vec.scale(line, 1 / sine);
        self.events.clearRetainingCapacity();
        var reached = true;
        // Of a plane with many segments only those matter that lie beside the
        // part of the line that the other one covers.
        const sizes = [2]usize{ s.usesOf(p).len, s.usesOf(q).len };
        const large: ?usize = if (@max(sizes[0], sizes[1]) > 4 * batch) @intFromBool(sizes[1] > sizes[0]) else null;
        // Each box covers both endpoints of every use. An unfiltered side
        // strictly separated from the opposite plane cannot emit any events.
        // A filtered side can cover its entire window without an event.
        try s.budget.charge(2);
        var one_sided = true;
        for ([_][2]u32{ .{ p, q }, .{ q, p } }, 0..) |pair, side| {
            const box = planes[pair[0]].box;
            const range = planes[pair[1]].boxDistanceRange(box);
            if (side != large) {
                const tol = greater(s.tolerance.at(box.lo), s.tolerance.at(box.hi)) + range.err;
                if (range.lo > tol or range.hi < -tol) return;
            }
            const min_tol = s.tolerance.everywhere - range.err;
            if (range.lo < -min_tol and range.hi > min_tol) one_sided = false;
        }
        // Contact detection needs an interior crossing. When recording
        // intersections, touching outlines must still produce events.
        if (!self.record and one_sided) return;
        const window: Window = if (large) |l| try self.windowOf(if (l == 0) q else p, &planes[if (l == 0) p else q], planes[p].origin, dir) orelse return else .{};
        // Beyond the outline of either plane nothing covers the line.
        var from = -std.math.inf(f64);
        var to = std.math.inf(f64);
        for ([_][2]u32{ .{ p, q }, .{ q, p } }, &self.ends, 0..) |pair, *ends, side| {
            const other = &planes[pair[1]];
            const filtered = side == large;
            ends.clearRetainingCapacity();
            const before = self.events.items.len;
            const own = self.order[planes[pair[0]].first..planes[pair[0]].last];
            var i: usize = 0;
            while (i < own.len) : (i += batch) {
                try s.budget.charge(1);
                if (filtered and !within(self.boxes[self.starts[pair[0]] + i / batch], planes[p].origin, dir, window)) continue;
                const some = own[i..@min(own.len, i + batch)];
                try s.budget.charge(some.len);
                for (some) |place| {
                    const use = s.uses.items[place];
                    var end: [2]P = undefined;
                    const at = [2]V{ s.points.items[use.lo], s.points.items[use.hi] };
                    for (at, &end) |x, *e| {
                        const height = other.distance(x);
                        const apart = @abs(height) > s.tolerance.at(x);
                        e.* = .{ vec.dot(vec.sub(x, planes[p].origin), dir), if (apart) height else 0 };
                    }
                    try ends.append(s.a, .{ .end = end, .turns = use.turns });
                    for ([_]u32{ use.lo, use.hi }, at, end) |id, x, e| {
                        if (e[1] == 0) try self.events.append(s.a, .{ .t = e[0], .id = id, .at = x });
                    }
                    if (end[0][1] * end[1][1] >= 0) continue;
                    const part = end[0][1] / (end[0][1] - end[1][1]);
                    try self.events.append(s.a, .{
                        .t = end[0][0] + (end[1][0] - end[0][0]) * part,
                        .id = none,
                        .at = vec.add(at[0], vec.scale(vec.sub(at[1], at[0]), part)),
                    });
                }
            }
            // It may cover the whole window without an outline inside.
            if (filtered) continue;
            if (self.events.items.len - before < 2) reached = false;
            var first = std.math.inf(f64);
            var last = -std.math.inf(f64);
            for (self.events.items[before..]) |event| {
                first = lesser(first, event.t);
                last = greater(last, event.t);
            }
            from = greater(from, first);
            to = lesser(to, last);
        }
        if (!reached or from >= to or self.events.items.len == 0) return;
        std.mem.sort(Event, self.events.items, {}, Event.before);
        var last = self.events.items[0];
        for (self.events.items[1..]) |*event| {
            if (vec.distance(last.at, event.at) <= s.tolerance.at(event.at)) {
                if (last.id == none) last.id = event.id;
                continue;
            }
            defer last = event.*;
            const t = (last.t + event.t) * 0.5;
            if (t <= from or t >= to) continue;
            try s.budget.charge(self.ends[0].items.len + self.ends[1].items.len);
            const sides = [2]u2{ self.covered(0, t), self.covered(1, t) };
            if (sides[0] == 0 or sides[1] == 0) continue;
            // At an edge each plane has a face on one side only.
            if (sides[0] == 2 or sides[1] == 2) {
                s.contact = true;
                if (!self.record) return;
            }
            if (!self.record) continue;
            for ([_]*Event{ &last, event }) |e| if (e.id == none) {
                e.id = try s.weld(e.at);
            };
            if (last.id == event.id) continue;
            for ([_]u32{ p, q }) |plane| try self.found.append(s.budget.scratch, .{ .lo = @min(last.id, event.id), .hi = @max(last.id, event.id), .plane = plane });
        }
    }

    /// On how many sides, above and below, a face of either operand reaches
    /// this point of the line.
    fn covered(self: *Tracer, index: usize, t: f64) u2 {
        var above: [2]i32 = .{ 0, 0 };
        var below: [2]i32 = .{ 0, 0 };
        for (self.ends[index].items) |span| {
            const end = span.end;
            if ((end[0][0] > t) == (end[1][0] > t)) continue;
            const h = end[0][1] + (end[1][1] - end[0][1]) * (t - end[0][0]) / (end[1][0] - end[0][0]);
            if (h == 0) continue;
            for (if (h > 0) &above else &below, span.turns) |*sum, n| sum.* += if (end[1][0] > end[0][0]) n else -n;
        }
        return @as(u2, @intFromBool(above[0] != 0 or above[1] != 0)) + @intFromBool(below[0] != 0 or below[1] != 0);
    }
};

const testing = std.testing;

fn testBox(a: A, lo: V, hi: V) !Solid {
    const verts = try a.alloc(V, 8);
    for (verts, 0..) |*p, i| for (p, 0..) |*x, axis| {
        x.* = if (i >> @intCast(axis) & 1 == 0) lo[axis] else hi[axis];
    };
    return .{ .verts = verts, .tris = &.{
        .{ 0, 2, 1 }, .{ 1, 2, 3 }, .{ 4, 5, 6 }, .{ 5, 7, 6 },
        .{ 0, 1, 4 }, .{ 1, 5, 4 }, .{ 2, 6, 3 }, .{ 3, 6, 7 },
        .{ 0, 4, 2 }, .{ 2, 4, 6 }, .{ 1, 3, 5 }, .{ 3, 7, 5 },
    } };
}

fn testVolume(s: Solid) f64 {
    var sum: f64 = 0;
    for (s.tris) |t| sum += vec.dot(vec.sub(s.verts[t[0]], s.verts[0]), vec.cross(vec.sub(s.verts[t[1]], s.verts[0]), vec.sub(s.verts[t[2]], s.verts[0])));
    return sum / 6;
}

/// What the models of these tests declare.
const test_precision = 1e-6;

test "perforation defers gaps obscured by placement noise or storage rounding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const host = try testBox(a, .{ 0, 0, 0 }, .{ 10, 10, 1 });
    const left = try testBox(a, .{ 1, 1, -1 }, .{ 5, 9, 2 });
    var right = try testBox(a, .{ 5.001, 1, -1 }, .{ 9, 9, 2 });
    try testing.expect(try perforatedBox(a, &budget, host, &.{ left, right }) != null);
    right.noise = .{ 0.001, 0, 0 };
    try testing.expect(try perforatedBox(a, &budget, host, &.{ left, right }) == null);
    // Adjacent f32 values can still lie within the plane blur radius.
    try testing.expect(!separated(5, 5 + 0x1p-21, 0));
}

test "long rows of rectangular slots retain closure in either orientation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cutters = try a.alloc(Solid, 512);
    for (0..2) |axis| {
        var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
        var end: V = .{ 2, 2, 1 };
        end[axis] = 1025;
        const host = try testBox(a, .{ 0, 0, 0 }, end);
        for (cutters, 0..) |*cutter, i| {
            var lo: V = .{ -1, -1, -1 };
            var hi: V = .{ 1, 1, 2 };
            lo[axis] = @floatFromInt(i * 2 + 1);
            hi[axis] = lo[axis] + 1;
            cutter.* = try testBox(a, lo, hi);
        }
        const result = (try perforatedBox(a, &budget, host, cutters)) orelse return error.TestUnexpectedResult;
        try expectSolid(a, result, 1538, test_precision);
    }
}

/// Closed, without degenerate triangles, and of the given volume.
fn expectSolid(a: A, s: Solid, volume: f64, precision: f64) !void {
    var edges: std.AutoHashMapUnmanaged([2]u32, i32) = .empty;
    for (s.tris) |t| for (0..3) |i| {
        const from = t[i];
        const to = t[(i + 1) % 3];
        const entry = try edges.getOrPutValue(a, .{ @min(from, to), @max(from, to) }, 0);
        entry.value_ptr.* += if (from < to) 1 else -1;
    };
    var it = edges.valueIterator();
    while (it.next()) |n| try testing.expectEqual(0, n.*);
    for (s.tris) |t| try testing.expect(vec.length(vec.cross(vec.sub(s.verts[t[1]], s.verts[t[0]]), vec.sub(s.verts[t[2]], s.verts[t[0]]))) > 0);
    try testing.expectApproxEqAbs(volume, testVolume(s), precision);
}

test "boxes combine in every relative position" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, @splat(0), @splat(2));
    // Apart, touching, overlapping by half, flush on one side, equal and
    // enclosed, independently along each axis.
    const spans = [_][2]f64{ .{ 3, 4 }, .{ 2, 3 }, .{ 1, 3 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0.5, 1.5 }, .{ -1, 3 } };
    for (spans) |x| for (spans) |y| for (spans) |z| {
        const cutter = try testBox(a, .{ x[0], y[0], z[0] }, .{ x[1], y[1], z[1] });
        var common: f64 = 1;
        for ([_][2]f64{ x, y, z }) |s| common *= @max(0, @min(s[1], 2) - @max(s[0], 0));
        const size = (x[1] - x[0]) * (y[1] - y[0]) * (z[1] - z[0]);
        var budget: Budget = .{ .scratch = testing.allocator };
        try expectSolid(a, try evaluate(a, &budget, &.{host}, &.{cutter}, .subtract), 8 - common, 1e-9);
        try expectSolid(a, try evaluate(a, &budget, &.{host}, &.{cutter}, .intersect), common, 1e-9);
        try expectSolid(a, try evaluate(a, &budget, &.{host}, &.{cutter}, .join), 8 + size - common, 1e-9);
    };
}

test "many openings leave only the faces they need" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const count = 400;
    const wall = try testBox(a, .{ 0, 0, 0 }, .{ 2 * count, 0.3, 3 });
    var cutters: std.ArrayList(Solid) = .empty;
    for (0..count) |i| {
        const x: f64 = @floatFromInt(2 * i);
        // Depths alternate between flush with the wall and passing through it.
        const over: f64 = if (i % 2 == 0) 0 else 0.1;
        try cutters.append(a, try testBox(a, .{ x + 0.5, -over, 1 }, .{ x + 1.5, 0.3 + over, 2 }));
    }
    // Openings that do not meet share one arrangement. In groups, each would
    // work through the wall and all earlier openings again.
    var budget: Budget = .{ .scratch = testing.allocator, .work = 100_000_000 };
    const result = try evaluate(a, &budget, &.{wall}, cutters.items, .subtract);
    try expectSolid(a, result, 2 * count * 0.3 * 3 - count * 0.3, 1e-6);
    // Every hole adds eight reveal triangles and at most eight on each side.
    try testing.expect(result.tris.len <= 12 + count * 24);
}

test "an operand may touch itself but not overlap itself or turn inside out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const outside = try testBox(a, @splat(0), @splat(1));
    const inside = try testBox(a, .{ 0.5, 0.5, 0.5 }, @splat(1.5));
    const beside = try testBox(a, .{ 1, 1, 0 }, .{ 2, 2, 1 });
    const Case = struct { other: Solid, turn: bool, volume: ?f64 };
    for ([_]Case{
        .{ .other = beside, .turn = false, .volume = 2 },
        .{ .other = inside, .turn = false, .volume = null },
        .{ .other = beside, .turn = true, .volume = null },
        .{ .other = outside, .turn = true, .volume = null },
        // A cavity inside, which is as it should be.
        .{ .other = try testBox(a, @splat(0.25), @splat(0.75)), .turn = true, .volume = 0.875 },
    }) |case| {
        const verts = try std.mem.concat(a, V, &.{ outside.verts, case.other.verts });
        const tris = try std.mem.concat(a, Tri, &.{ outside.tris, case.other.tris });
        for (tris[12..]) |*t| {
            for (t) |*id| id.* += 8;
            if (case.turn) std.mem.swap(u32, &t[0], &t[1]);
        }
        var budget: Budget = .{ .scratch = testing.allocator };
        const solid = close(a, &budget, .{ .verts = verts, .tris = tris }, .exact);
        if (case.volume) |volume| try expectSolid(a, try solid, volume, 1e-9) else try testing.expectError(error.BooleanOperationFailed, solid);
        // One solid alone, from both sides.
        const turned_only: Solid = .{ .verts = case.other.verts, .tris = tris[12..] };
        for (tris[12..]) |*t| for (t) |*id| {
            id.* -= 8;
        };
        const single = close(a, &budget, turned_only, .exact);
        if (case.turn) try testing.expectError(error.BooleanOperationFailed, single) else _ = try single;
    }
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |bad| for (0..3) |axis| for ([_]usize{ 5, 8 }) |corner| {
        // No face uses the last one.
        const verts = try std.mem.concat(a, V, &.{ outside.verts, &.{@splat(0)} });
        verts[corner][axis] = bad;
        var budget: Budget = .{ .scratch = testing.allocator };
        for ([_]Faces{ .exact, .outlined }) |faces| try testing.expectError(error.BooleanOperationFailed, close(a, &budget, .{ .verts = verts, .tris = outside.tris }, faces));
    };
}

test "folded host admission cannot erase a disconnected two-sided sheet" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const block = try testBox(a, @splat(0), @splat(1));
    const sheet = [_]V{ .{ 2, 0, 0 }, .{ 2, 1, 0 }, .{ 2, 1, 1 } };
    const both = [_]Tri{ .{ 8, 9, 10 }, .{ 10, 9, 8 } };
    const host: Solid = .{
        .verts = try std.mem.concat(a, V, &.{ block.verts, &sheet }),
        .tris = try std.mem.concat(a, Tri, &.{ block.tris, &both }),
    };
    var budget: Budget = .{ .scratch = testing.allocator };
    try testing.expectError(error.BooleanOperationFailed, close(a, &budget, host, .folded_host));
}

test "faces closer than the tolerance merge and wider gaps survive" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, @splat(0), .{ 1000, 200, 3000 });
    for ([_]f64{ 0, 1e-12, 1e-7, 1e-4, 1e-3, 1.7e-3, 1.9e-3, 3e-3, 1e-2, 0.1 }) |gap| for ([_]f64{ -1, 1 }) |sign| {
        const cutter = try testBox(a, .{ 200, sign * gap, 500 }, .{ 700, 200 - sign * gap, 1500 });
        var budget: Budget = .{ .scratch = testing.allocator };
        const result = try evaluate(a, &budget, &.{host}, &.{cutter}, .subtract);
        const depth = 200 - 2 * @max(0, sign * gap);
        // Both wall faces may move by the tolerance.
        try expectSolid(a, result, 1000 * 200 * 3000 - 500 * depth * 1000, 2 * 1000 * 3000 * test_precision);
    };
}

test "distant material does not coarsen the tolerance" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A slot of a tenth of a millimetre at one end of a beam, and films that
    // thin beside a box a thousand kilometres away.
    for ([_]f64{ 10, 1e3, 1e6 }) |far| {
        const beam = try testBox(a, @splat(0), .{ far, 1, 1 });
        const slot = try testBox(a, .{ 0.5, -1, 0.5 }, .{ 0.5001, 2, 2 });
        var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
        const cut = try evaluate(a, &budget, &.{beam}, &.{slot}, .subtract);
        try testing.expectEqual(28, cut.tris.len);
        try expectSolid(a, cut, far - 0.5 * 0.0001, far * 1e-6);
        const film = try testBox(a, @splat(0), .{ 1, 1, 0.0001 });
        const away = try testBox(a, @splat(far), @splat(far + 1));
        const both = try evaluate(a, &budget, &.{film}, &.{away}, .join);
        try testing.expectEqual(24, both.tris.len);
        try expectSolid(a, both, 1.0001, 1e-6 + far * 1e-9);
    }
}

test "solids just outside each other's bounds stay separate at high aspect ratios" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const bar = try testBox(a, .{ -1e4, -1e-4, -1e-4 }, .{ 1e4, 1e-4, 1e-4 });
    // The gap is 15 micrometres.
    const z = 1.15e-4;
    const tetrahedron: Solid = .{
        .verts = &.{ .{ 0, 10, z }, .{ -750, -5, z }, .{ 750, -5, z }, .{ 500, 10, z + 1e-3 } },
        .tris = &.{ .{ 0, 2, 1 }, .{ 0, 1, 3 }, .{ 1, 2, 3 }, .{ 2, 0, 3 } },
    };
    try testing.expectEqual(16, (try evaluate(a, &budget, &.{bar}, &.{tetrahedron}, .join)).tris.len);
    try testing.expectEqual(12, (try evaluate(a, &budget, &.{bar}, &.{tetrahedron}, .subtract)).tris.len);
}

test "an interval holds exactly what f32 rounds to its number" {
    var random: std.Random.DefaultPrng = .init(1);
    // Zero, the subnormal ones and their end, powers of two and the largest.
    const special = [_]u32{ 0, 1, 2, 3, 0x7ffffe, 0x7fffff, 0x800000, 0x800001, 0x3f7fffff, 0x3f800000, 0x3f800001, 0x407fffff, 0x40800000, 0x40800001, 0x417fffff, 0x41800000, 0x7f7ffffe, 0x7f7fffff };
    for (0..1000) |i| for ([_]u32{ 0, 1 << 31 }) |sign| {
        const bits = if (i < special.len) special[i] else random.random().uintLessThan(u32, 0x7f800000);
        const x: f32 = @bitCast(bits | sign);
        const all: Interval = .around(x);
        try testing.expect(all.lo < x and x < all.hi);
        for ([_]f64{ all.lo, x, all.hi }) |p| for ([_]f64{ -std.math.inf(f64), p, std.math.inf(f64) }) |side| {
            const near = std.math.nextAfter(f64, p, side);
            const inside = @as(f32, @floatCast(near)) == x;
            try testing.expectEqual(inside, all.meets(.{ .lo = near, .hi = near }, 0));
            // The same along an axis, in either direction.
            const drift: Drift = .init(.{}, .{ 0, x, 0 });
            for ([_]f64{ -1, 1 }) |way| try testing.expectEqual(inside, drift.along(.{ 0, way, 0 }, .{ 0, near, 0 }).meets(.{}, 0));
        };
        // Of what is half way between two numbers, only one takes it.
        try testing.expect(all.meets(all, 0));
        if (bits < 0x7f7fffff) {
            const next: Interval = .around(@bitCast((bits + 1) | sign));
            try testing.expect(all.lo == next.hi or all.hi == next.lo);
            try testing.expect(!all.meets(next, 0) and !next.meets(all, 0));
        }
    };
}

test "a tie belongs to one number, to the last bit unless placing rounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bit = 0x1p-50;
    const Noise = enum { none, host, cutter, sideways, other };
    // Hosts that end half way above an even number, and half way above an odd.
    for ([_]f64{ 4, 4 - 0x1p-22 }, [_]f64{ 4 + 0x1p-22, 4 - 0x1p-23 }, [_]bool{ true, false }) |end, tie, even| {
        for ([_]f64{ -bit, 0, bit }) |off| for (std.enums.values(Noise)) |noise| for ([_]bool{ false, true }) |twice| {
            var host = try testBox(a, .{ -2, -2, 0 }, .{ 2, 2, tie + off });
            // One of its edges lies on the axis, where f32 leaves no other room.
            var cutter = try testBox(a, .{ 0, 0, -20 }, .{ 1, 1, end });
            cutter.rounded = .{};
            var other = try testBox(a, .{ -1.5, -1.5, -1 }, .{ -1, -1, 5 });
            switch (noise) {
                .none => {},
                .host => host.noise = .{ 0, 0, 4 * bit },
                .cutter => cutter.noise = .{ 0, 0, 4 * bit },
                .sideways => cutter.noise = .{ 1e-9, 1e-9, 0 },
                .other => other.noise = @splat(1e-9),
            }
            var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-9 };
            // Both at once, or one after the other.
            const cut = if (twice) (try subtract(a, &budget, (try subtract(a, &budget, host, &.{other})).?, &.{cutter})).? else try evaluate(a, &budget, &.{host}, &.{ cutter, other }, .subtract);
            const through = if (off == 0 or noise == .host or noise == .cutter) even else off < 0;
            try testing.expectEqual(@as(usize, if (through) 52 else 48), cut.tris.len);
            var kept: usize = 0;
            for (cut.verts) |p| kept += @intFromBool(p[2] == end);
            try testing.expectEqual(@as(usize, if (through) 0 else 4), kept);
        };
    }
}

test "a rounded corner moves only as far as rounding moved it there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Cutters that end a micrometre below the top of a cube, or at it but for
    // rounding. One starts far below, one lies across. f32 is coarser than a
    // micrometre at their far ends, but only along their length.
    const far = 20;
    const top = 3.3;
    const cube = try testBox(a, .{ -2, -2, 0 }, .{ 2, 2, top });
    for ([_]f64{ top - 1e-6, @as(f32, top) }, [_]bool{ true, false }) |end, roof| {
        for ([_][2]V{ .{ .{ -1, -1, -far }, .{ 1, 1, end } }, .{ .{ -far, -1, 1 }, .{ far, 1, end } } }, [_]f64{ 2 * 2 * top, 4 * 2 * (top - 1) }, [_]f64{ 4, 8 }) |corners, taken, area| for ([_]f64{ 0, 0.7 }) |angle| {
            var cutter = try testBox(a, corners[0], corners[1]);
            cutter = try turned(a, cutter, 2, angle, @splat(0));
            cutter.rounded = .{ .axes = .{ .{ @cos(angle), @sin(angle), 0 }, .{ -@sin(angle), @cos(angle), 0 }, .{ 0, 0, 1 } } };
            var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-9 };
            const cut = try evaluate(a, &budget, &.{try turned(a, cube, 2, angle, @splat(0))}, &.{cutter}, .subtract);
            const left = 16 * top - taken + if (roof) area * 1e-6 else 0;
            try expectSolid(a, cut, left, 1e-9);
        };
    }
}

test "a solid minus itself is empty" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try testBox(a, @splat(0), @splat(1));
    var budget: Budget = .{ .scratch = testing.allocator };
    try testing.expectEqual(0, (try evaluate(a, &budget, &.{box}, &.{box}, .subtract)).tris.len);
    try expectSolid(a, try evaluate(a, &budget, &.{box}, &.{box}, .join), 1, 1e-12);
}

fn turned(a: A, s: Solid, k: usize, angle: f64, shift: V) !Solid {
    const verts = try a.dupe(V, s.verts);
    for (verts) |*p| {
        const q = p.*;
        const i = (k + 1) % 3;
        const j = (k + 2) % 3;
        p[i] = q[i] * @cos(angle) - q[j] * @sin(angle);
        p[j] = q[i] * @sin(angle) + q[j] * @cos(angle);
        p.* = vec.add(p.*, shift);
    }
    return .{ .verts = verts, .tris = s.tris };
}

/// What the operations keep and remove must add up, whatever the overlap.
fn expectConsistent(a: A, host: Solid, others: []const Solid) !f64 {
    var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const tolerance = toleranceOf(&budget, &.{ &.{host}, others });
    const whole = testVolume(host);
    var precision: f64 = 0;
    for (0..1 + others.len) |i| {
        const s = if (i == 0) host else others[i - 1];
        for (s.tris) |t| precision += 2 * tolerance.everywhere * vec.length(vec.cross(vec.sub(s.verts[t[1]], s.verts[t[0]]), vec.sub(s.verts[t[2]], s.verts[t[0]])));
    }
    const common = testVolume(try evaluate(a, &budget, &.{host}, others, .intersect));
    const added = testVolume(try evaluate(a, &budget, others, &.{}, .join));
    try expectSolid(a, try evaluate(a, &budget, &.{host}, others, .subtract), whole - common, precision);
    try expectSolid(a, try evaluate(a, &budget, try std.mem.concat(a, Solid, &.{ &.{host}, others }), &.{}, .join), whole + added - common, precision);
    return common;
}

test "rotated operands stay closed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try testBox(a, @splat(-1), @splat(1));
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..200) |_| {
        // Two rotations about coordinate axes reach a general position.
        const once = try turned(a, box, 2, r.float(f64) * 6, @splat(0));
        const other = try turned(a, once, 0, r.float(f64) * 6, .{ r.float(f64) - 0.5, r.float(f64) - 0.5, r.float(f64) - 0.5 });
        const common = try expectConsistent(a, box, &.{other});
        try testing.expect(common > 0 and common < 8);
    }
}

test "an edge that starts next to a face and leaves it slowly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, .{ 0, 0, 0 }, .{ 2, 2, 4 });
    // Less than the tolerance away at one end, far beyond it at the other.
    for ([_]f64{ 1e-6, 1e-5, 3e-4, 2e-3, 0.02 }) |slope| for ([_]f64{ 0, 0.3, 0.6, 0.9, 1.2, 3 }) |gap| {
        for ([_]f64{ -1, 1 }) |sign| for (0..2) |axis| {
            const box = try testBox(a, .{ 0, 0, 0 }, .{ 1, 1, 2.5 });
            const cutter = try turned(a, box, axis, sign * slope, .{ 1.3, 2 + sign * gap * test_precision, 0.5 });
            _ = try expectConsistent(a, host, &.{cutter});
        };
    };
}

test "a solid that touches the middle of a face" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, .{ 0, 0, 0 }, .{ 2, 2, 2 });
    const box = try testBox(a, @splat(0), @splat(1));
    // With an edge, and then with a corner.
    const edge = try turned(a, box, 2, -0.7, .{ 2, 1, 0.5 });
    const corner = try turned(a, try turned(a, box, 2, -0.7, @splat(0)), 1, 0.7, .{ 2, 1, 1 });
    for ([_]Solid{ edge, corner }) |other| try testing.expectApproxEqAbs(0, try expectConsistent(a, host, &.{other}), 1e-9);
}

fn testPrism(a: A, sides: u32, size: V) !Solid {
    const verts = try a.alloc(V, 2 * sides);
    for (verts, 0..) |*p, i| {
        const angle = std.math.tau * @as(f64, @floatFromInt(i % sides)) / @as(f64, @floatFromInt(sides));
        p.* = .{ size[0] * @cos(angle), size[1] * @sin(angle), if (i < sides) 0 else size[2] };
    }
    var tris: std.ArrayList(Tri) = .empty;
    for (1..sides - 1) |i| {
        const k: u32 = @intCast(i);
        try tris.appendSlice(a, &.{ .{ 0, k + 1, k }, .{ sides, sides + k, sides + k + 1 } });
    }
    for (0..sides) |i| {
        const k: u32 = @intCast(i);
        const n = (k + 1) % sides;
        try tris.appendSlice(a, &.{ .{ k, n, n + sides }, .{ k, n + sides, k + sides } });
    }
    return .{ .verts = verts, .tris = tris.items };
}

test "winding rays skip disjoint patches of the same tessellation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = a };
    var state: Arrangement = .{ .a = a, .passing = .init(a), .budget = &budget, .tolerance = .finest, .cell = 1e-8, .op = .subtract, .purpose = .cut };
    const body = try testBox(a, @splat(0), @splat(1));
    const remote = try testBox(a, @splat(20), @splat(21));
    const verts = try std.mem.concat(a, V, &.{ body.verts, remote.verts });
    const tris = try a.alloc(Tri, body.tris.len + 256);
    @memcpy(tris[0..body.tris.len], body.tris);
    for (tris[body.tris.len..], 0..) |*t, i| {
        for (t, remote.tris[i % remote.tris.len]) |*id, j| id.* = j + @as(u32, @intCast(body.verts.len));
    }
    _ = try state.admit(.{ .verts = verts, .tris = tris }, 0);
    try state.assignPlanes();
    try state.outline();
    const bottom = state.faces.items[0].plane;
    try state.divide(bottom);
    budget.work = 100;
    try state.classify(bottom);
}

test "solids that graze each other keep their volume" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..450) |seed| {
        var random: std.Random.DefaultPrng = .init(seed);
        const r = random.random();
        defer _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var solids: [4]Solid = undefined;
        for (&solids) |*s| {
            const size = V{ 0.2 + r.float(f64), 0.2 + r.float(f64), 0.2 + 3 * r.float(f64) };
            s.* = if (r.boolean()) try testBox(a, @splat(0), size) else try testPrism(a, 3 + r.uintLessThan(u32, 30), size);
        }
        // A corner of each other solid lies a few tolerances from an edge of
        // the host, and their faces are parallel, nearly so, or at any angle.
        const host = solids[0].verts;
        const others = solids[1..][0 .. 1 + r.uintLessThan(usize, 3)];
        for (others) |*s| {
            const spread = [_]f64{ 0, 1e-5, 0.02, 6 };
            for (0..3) |k| s.* = try turned(a, s.*, k, (r.float(f64) - 0.5) * spread[r.uintLessThan(usize, 4)], @splat(0));
            const from = host[r.uintLessThan(usize, host.len)];
            const to = host[r.uintLessThan(usize, host.len)];
            var shift = vec.sub(vec.add(from, vec.scale(vec.sub(to, from), r.float(f64))), s.verts[r.uintLessThan(usize, s.verts.len)]);
            for (&shift) |*x| x.* += (r.float(f64) - 0.5) * 4 * test_precision;
            s.* = try turned(a, s.*, 0, 0, shift);
        }
        _ = try expectConsistent(a, solids[0], others);
        // What f32 makes of it is a solid that can be stored, or an error.
        var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-5, .narrow = true };
        const joined = try evaluate(a, &budget, solids[0..1], others, .join);
        const kept = collapsed(a, &budget, joined) catch |err| {
            try testing.expectEqual(error.BooleanOperationFailed, err);
            continue;
        };
        try testing.expect(try storable(a, &budget, kept));
    }
}

test "allocation failure and an exhausted budget are reported" {
    const Check = struct {
        fn run(gpa: A) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const host = try testBox(a, @splat(0), @splat(2));
            const cutter = try testBox(a, .{ 0.5, 0, 0.5 }, .{ 1.5, 2, 1.5 });
            var budget: Budget = .{ .scratch = gpa };
            try testing.expectEqual(32, (try evaluate(a, &budget, &.{host}, &.{cutter}, .subtract)).tris.len);
            // The same cutter rounded, and a box of which too little is left.
            var rounded = cutter;
            rounded.rounded = .{};
            const box = try testBox(a, @splat(1000), @splat(1002));
            const most = try testBox(a, @splat(999), .{ 1003, 1003, 1001.99998 });
            budget.precision = 1e-6;
            try testing.expect(try removes(a, &budget, box, most));
            const rest = try evaluate(a, &budget, &.{ host, box }, &.{ rounded, most }, .subtract);
            try testing.expect(!try storable(a, &budget, rest));
            try testing.expectEqual(32, (try collapsed(a, &budget, rest)).tris.len);
        }
    };
    try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(testing.allocator, Check.run, .{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, @splat(0), @splat(2));
    const cutter = try testBox(a, @splat(1), @splat(3));
    var budget: Budget = .{ .scratch = testing.allocator, .work = 100 };
    try testing.expectError(error.GeometryTooLarge, evaluate(a, &budget, &.{host}, &.{cutter}, .subtract));
}

test "steps around one edge cost every pair of its faces" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const count = 1000;
    for ([_]usize{ count * count, count * count - 1 }) |work| {
        var budget: Budget = .{ .scratch = a, .work = work };
        var state: Arrangement = .{ .a = a, .passing = .init(a), .budget = &budget, .tolerance = .init(0, 1), .op = .join, .purpose = .result };
        try state.points.appendSlice(a, &.{ @splat(0), .{ 0, 0, 1 } });
        // Every half plane covers the right side of the edge.
        try state.regions.appendSlice(a, &.{ .{}, .{ .cover = .{ 1, 0 } } });
        for (0..count) |i| {
            const angle = std.math.tau * @as(f64, @floatFromInt(i)) / count;
            try state.planes.append(a, .{ .normal = .{ -@sin(angle), @cos(angle), 0 }, .origin = @splat(0) });
            try state.uses.append(a, .{ .lo = 0, .hi = 1, .plane = @intCast(i), .regions = .{ 0, 1 } });
        }
        if (work < count * count) {
            try testing.expectError(error.GeometryTooLarge, state.measureSteps());
        } else {
            try state.measureSteps();
            try testing.expectEqual(0, budget.work);
        }
    }
}

test "cancelling ends an evaluation at the next check, like missing memory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plate = try testBox(a, .{ -20, -20, 0 }, .{ 20, 20, 1 });
    const post = try testPrism(a, 200, .{ 10, 10, 2 });
    var budget: Budget = .{ .scratch = testing.allocator };
    const allowed = budget.work;
    _ = try evaluate(a, &budget, &.{plate}, &.{post}, .subtract);
    try testing.expect(allowed - budget.work > 1 << 16);
    var token: std.atomic.Value(u32) = .init(1);
    cancellation = &token;
    defer cancellation = null;
    budget = .{ .scratch = testing.allocator };
    try testing.expectError(error.OutOfMemory, evaluate(a, &budget, &.{plate}, &.{post}, .subtract));
    try testing.expect(allowed - budget.work < 1 << 15);
}

/// A block whose top is a net of triangles over n x n cells of 1 m, nearly each
/// with a plane of its own.
fn testGround(a: A, n: usize) !Solid {
    const m = n + 1;
    const verts = try a.alloc(V, 2 * m * m);
    for (0..m) |i| for (0..m) |j| {
        const x: f64 = @floatFromInt(i);
        const y: f64 = @floatFromInt(j);
        verts[i * m + j] = .{ x, y, 0.2 * @sin(1.3 * x) * @cos(0.9 * y) };
        verts[m * m + i * m + j] = .{ x, y, -5 };
    };
    const low: u32 = @intCast(m * m);
    const w: u32 = @intCast(m);
    const last: u32 = @intCast(n);
    var tris: std.ArrayList(Tri) = .empty;
    for (0..n) |i| for (0..n) |j| {
        const p: u32 = @intCast(i * m + j);
        const r = p + w + 1;
        try tris.appendSlice(a, &.{ .{ p, p + w, r }, .{ p, r, p + 1 }, .{ r + low, p + w + low, p + low }, .{ p + 1 + low, r + low, p + low } });
    };
    for (0..last) |k| {
        const i: u32 = @intCast(k);
        for ([_][2]u32{ .{ i * w, (i + 1) * w }, .{ last * w + i, last * w + i + 1 }, .{ (i + 1) * w + last, i * w + last }, .{ i + 1, i } }) |e| {
            try tris.appendSlice(a, &.{ .{ e[0] + low, e[1] + low, e[1] }, .{ e[0] + low, e[1], e[0] } });
        }
    }
    return .{ .verts = verts, .tris = tris.items };
}

test "every triangle of a net finds the first plane that holds it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = try testGround(a, 20);
    var budget: Budget = .{ .scratch = a };
    for ([_]f64{ 1e-7, 1e-4, 1e-2 }) |precision| {
        var state: Arrangement = .{ .a = a, .passing = .init(a), .budget = &budget, .tolerance = .init(precision, 20), .op = .join, .purpose = .result };
        state.cell = 64 * precision;
        _ = try state.admit(net, 0);
        try state.assignPlanes();
        try testing.expect(state.planes.items.len > PlaneIndex.few);
        for (state.faces.items) |f| {
            const first = for (state.planes.items, 0..) |*plane, i| {
                for (f.ids) |id| {
                    if (!state.tolerance.on(state.points.items[id], plane)) break;
                } else break i;
            } else none;
            try testing.expectEqual(first, f.plane);
        }
    }
}

test "a cut takes work where it is and leaves the rest of a large solid" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = try testGround(a, 60);
    // Comparing its faces with all planes takes 80 million.
    var budget: Budget = .{ .scratch = testing.allocator, .work = 8_000_000, .precision = test_precision };
    const ground = try close(a, &budget, net, .exact);
    const cutters = [_]Solid{
        try testBox(a, .{ 20.3, 30.2, -2 }, .{ 23.6, 32.7, 1 }),
        // Flush with a side and the lines of the net.
        try testBox(a, .{ 0, 10, -5 }, .{ 2, 12, 1 }),
        // Wholly inside, which leaves a cavity.
        try testBox(a, .{ 40.5, 40.5, -3 }, .{ 41.5, 41.5, -2 }),
    };
    for (cutters) |cutter| try testing.expect(try removes(a, &budget, ground, cutter));
    const tolerance = toleranceOf(&budget, &.{&.{ground}});
    const rest = (try cutNearby(a, &budget, tolerance, ground, &cutters, .cut, false)).?;
    var plenty: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const whole = (try settle(a, &plenty, tolerance, &.{ground}, &cutters, .subtract, .cut, .outlined)).?;
    try expectSolid(a, rest, testVolume(whole), 1e-6);
    // One that only comes close changes nothing.
    try testing.expectEqual(null, try cutNearby(a, &budget, tolerance, ground, &.{try testBox(a, .{ 5, 5, 1 }, .{ 6, 6, 2 })}, .cut, false));
}

test "parts that do not join edge to edge are evaluated together" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = try testGround(a, 20);
    // A corner of its own for one face leaves a gap in the frontier.
    const verts = try std.mem.concat(a, V, &.{ net.verts, &.{net.verts[21 * 10 + 10]} });
    const tris = try a.dupe(Tri, net.tris);
    for (tris) |*t| if (t[0] == 21 * 10 + 10) {
        t[0] = @intCast(net.verts.len);
        break;
    };
    const cutter = try testBox(a, .{ 10.2, 10.2, -1 }, .{ 10.4, 10.4, 1 });
    var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const split: Solid = .{ .verts = verts, .tris = tris };
    const rest = (try subtract(a, &budget, split, &.{cutter})).?;
    const whole = (try settle(a, &budget, toleranceOf(&budget, &.{&.{net}}), &.{net}, &.{cutter}, .subtract, .cut, .outlined)).?;
    try expectSolid(a, rest, testVolume(whole), 1e-6);
}

test "a thin round plate tells by its faces which notches reach it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const corners = 256;
    const verts = try a.alloc(V, 4 * corners);
    for (0..corners) |i| {
        const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / corners;
        for ([_]f64{ 8, 7.996 }, 0..) |radius, ring| for ([_]f64{ 0, 0.3 }, 0..) |z, level| {
            verts[(2 * ring + level) * corners + i] = .{ radius * @cos(angle), radius * @sin(angle), z };
        };
    }
    var tris: std.ArrayList(Tri) = .empty;
    for (0..corners) |k| {
        const i: u32 = @intCast(k);
        const j = (i + 1) % corners;
        // Outside, top, inside and bottom, around the section.
        const around = [_]u32{ 0, corners, 3 * corners, 2 * corners };
        for (around, 0..) |from, side| {
            const to = around[(side + 1) % 4];
            try tris.appendSlice(a, &.{ .{ from + i, from + j, to + j }, .{ from + i, to + j, to + i } });
        }
    }
    var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const plate = try close(a, &budget, .{ .verts = verts, .tris = tris.items }, .exact);
    // Each full evaluation of the plate would take a million.
    budget.work = 4_000_000;
    for (0..64) |i| {
        const angle = 2 * std.math.pi * (@as(f64, @floatFromInt(i)) + 0.3) / 64;
        const notch = try testBox(a, .{ 7.9, -0.05, 0.2 }, .{ 8.1, 0.05, 0.4 });
        for (@constCast(notch.verts)) |*p| {
            const x, const y, const z = p.*;
            p.* = .{ x * @cos(angle) - y * @sin(angle), x * @sin(angle) + y * @cos(angle), z };
        }
        try testing.expect(try removes(a, &budget, plate, notch));
    }
}

test "review292 plane lookup" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = a };
    var state: Arrangement = .{ .a = a, .passing = .init(a), .budget = &budget, .tolerance = .init(1e-9, 40), .op = .join, .purpose = .result };
    state.cell = 64e-9;
    for (0..40) |i| {
        const x: f64 = @floatFromInt(i);
        _ = try state.admit(.{ .verts = &.{ .{ x, 0, 0 }, .{ x, 1, 0 }, .{ x, 0, 1 } }, .tris = &.{.{ 0, 1, 2 }} }, 0);
    }
    _ = try state.admit(.{ .verts = &.{ .{ 0, 0, 0 }, .{ 0, 5e-6, 0 }, .{ 0, 0, 5e-6 } }, .tris = &.{.{ 0, 1, 2 }} }, 0);
    try state.assignPlanes();
    const f = state.faces.items[40];
    for (f.ids) |id| try testing.expect(state.tolerance.on(state.points.items[id], &state.planes.items[0]));

    try testing.expectEqual(@as(u32, 0), f.plane);
}

fn reviewDegens(s: Solid) usize {
    var n: usize = 0;
    for (s.tris) |t| {
        if (magnitude(vec.cross(vec.sub(s.verts[t[1]], s.verts[t[0]]), vec.sub(s.verts[t[2]], s.verts[t[0]]))) == 0) n += 1;
    }
    return n;
}

test "review292 far precision" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = try testGround(a, 20);
    for (@constCast(net.verts)) |*p| {
        p[0] = 1e6 + if (p[0] == 1) @as(f64, 0.01) else p[0];
        if (p[2] != -5) p[2] = 0;
    }
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const host = try close(a, &budget, net, .exact);
    const pit = try testBox(a, .{ 1000010.25, 10.25, -2 }, .{ 1000010.75, 10.75, 1 });
    const rest = (try subtract(a, &budget, host, &.{pit})).?;
    const accepted = try storable(a, &budget, rest);
    const full = (try settle(a, &budget, toleranceOf(&budget, &.{&.{host}}), &.{host}, &.{pit}, .subtract, .cut, .outlined)).?;

    try testing.expectEqual(0, reviewDegens(try narrowed(a, full)));
    if (accepted) try testing.expectEqual(0, reviewDegens(try narrowed(a, rest)));
}

test "review292 seam anchoring" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var net = try testGround(a, 20);
    for (@constCast(net.verts)) |*p| {
        if (p[0] == 11) p[0] = 10.0000008;
        if (p[2] != -5) p[2] = 0;
    }
    const sc = 11 * 21 + 11;
    net.verts = try std.mem.concat(a, V, &.{ net.verts, &.{net.verts[sc]} });
    for (@constCast(net.tris)) |*t| if (t[0] == sc and t[1] == sc + 22) {
        t[0] = @intCast(net.verts.len - 1);
        break;
    };
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const host = try close(a, &budget, net, .exact);
    const pit = try testBox(a, .{ 9.5, 10.25, -2 }, .{ 10.5, 10.75, 1 });
    const rest = (try subtract(a, &budget, host, &.{pit})).?;

    const full = (try settle(a, &budget, toleranceOf(&budget, &.{&.{host}}), &.{host}, &.{pit}, .subtract, .cut, .outlined)).?;

    try testing.expectEqual(0, try reviewBadEdges(a, host));
    try testing.expectEqual(0, try reviewBadEdges(a, full));
    try testing.expectEqual(0, try reviewBadEdges(a, try narrowed(a, rest)));
}

test "review292 boxes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var boxes: [9]Solid = undefined;
    for (&boxes, 0..) |*s, i| {
        const x: f64 = @floatFromInt(2 * i);
        s.* = try testBox(a, @splat(x), @splat(x + 1));
    }
    var host = boxes[0];
    host.verts = try std.mem.concat(a, V, &.{ host.verts, &.{ .{ 0, 5e-6, 0 }, .{ 0, 0, 5e-6 } } });
    host.tris = try std.mem.concat(a, Tri, &.{ host.tris[1..4], host.tris[5..8], host.tris[9..], &.{ .{ 0, 8, 1 }, .{ 8, 2, 1 }, .{ 0, 1, 9 }, .{ 9, 1, 4 }, .{ 0, 9, 8 }, .{ 9, 4, 2 }, .{ 9, 2, 8 } } });
    boxes[0] = host;
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-9 };
    for (&boxes) |*b| b.* = try close(a, &budget, b.*, .exact);
    const result = try evaluate(a, &budget, &boxes, &.{}, .join);

    try expectSolid(a, result, 9, 1e-9);
}

fn reviewBadEdges(a: A, solid: Solid) !usize {
    var edges: std.AutoHashMapUnmanaged([2][3]u64, i32) = .empty;
    for (solid.tris) |t| for (0..3) |k| {
        var e: [2][3]u64 = .{ @bitCast(solid.verts[t[k]]), @bitCast(solid.verts[t[(k + 1) % 3]]) };
        const fwd = std.mem.order(u64, &e[0], &e[1]) == .lt;
        if (!fwd) std.mem.swap([3]u64, &e[0], &e[1]);
        const item = try edges.getOrPutValue(a, e, 0);
        item.value_ptr.* += if (fwd) 1 else -1;
    };
    var it = edges.valueIterator();
    var count: usize = 0;
    while (it.next()) |n| {
        if (n.* != 0) count += 1;
    }
    return count;
}

test "review292 remote plane" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = a };
    var state: Arrangement = .{ .a = a, .passing = .init(a), .budget = &budget, .tolerance = .init(1e-9, 1e9), .op = .join, .purpose = .result };
    state.cell = 64e-5;
    _ = try state.admit(.{ .verts = &.{ .{ 1e9, 1e9, 0 }, .{ 1e9, 1e9, 2 }, .{ 1e9 + 2, 1e9 + 2, 0 } }, .tris = &.{.{ 0, 1, 2 }} }, 0);
    for (1..40) |i| {
        const x: f64 = @floatFromInt(i);
        _ = try state.admit(.{ .verts = &.{ .{ x, 0, 0 }, .{ x, 1, 0 }, .{ x, 0, 1 } }, .tris = &.{.{ 0, 1, 2 }} }, 0);
    }
    _ = try state.admit(.{ .verts = &.{ .{ 0, 0, 0 }, .{ 0.01, 0.01000004, 0 }, .{ 0, 0, 0.01 } }, .tris = &.{.{ 0, 1, 2 }} }, 0);
    try state.assignPlanes();
    const f = state.faces.items[40];
    for (f.ids) |id| try testing.expect(state.tolerance.on(state.points.items[id], &state.planes.items[0]));

    try testing.expectEqual(@as(u32, 0), f.plane);
}

test "review292 rounded opening" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const host = try evaluate(a, &budget, &.{ try testBox(a, .{ 0, 0, 999 }, .{ 1, 1, 1000.00002 }), try testBox(a, .{ 2, 0, 999 }, .{ 3, 1, 1000.00002 }) }, &.{}, .join);
    var cutter = try testBox(a, .{ 0.25, 0.25, 1000 }, .{ 2.75, 0.75, 1001 });
    cutter.rounded = .{};
    const overlap = try removes(a, &budget, host, cutter);
    const rest = try subtract(a, &budget, host, &.{cutter});

    try testing.expectEqual(rest != null, overlap);
}

test "review292 cavities and overlap" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const net = try testGround(a, 20);
    const inner = try testBox(a, .{ 3, 3, -4 }, .{ 7, 7, -1 });
    const outer = try testBox(a, .{ 2, 2, -4.5 }, .{ 8, 8, -0.5 });
    const hollow = (try subtract(a, &budget, outer, &.{inner})).?;
    const cuts = [_]Solid{ hollow, try testBox(a, .{ 12, 12, -2 }, .{ 14, 14, 2 }), try testBox(a, .{ 13, 13, -2 }, .{ 15, 15, 2 }) };
    try testing.expect(try removes(a, &budget, net, hollow));
    const result = (try cutNearby(a, &budget, toleranceOf(&budget, &.{&.{net}}), net, &cuts, .cut, false)).?;
    const full = (try settle(a, &budget, toleranceOf(&budget, &.{&.{net}}), &.{net}, &cuts, .subtract, .cut, .outlined)).?;
    try expectSolid(a, result, testVolume(full), 1e-8);
    try testing.expect(!try removes(a, &budget, result, try testBox(a, .{ 2.1, 2.1, -3 }, .{ 2.9, 2.9, -2 })));
    try testing.expect(try removes(a, &budget, result, try testBox(a, .{ 4, 4, -3 }, .{ 6, 6, -2 })));
}

test "review292 far inversion" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = try testGround(a, 20);
    const v = @constCast(net.verts);
    for (v) |*p| {
        if (p[0] == 11 and p[1] <= 11) p[0] = 10.000008;
        if (p[2] != -5) p[2] = 0;
    }
    v[12 * 21 + 12] = .{ 11.499998, 12.5, 0 };
    v[12 * 21 + 13] = .{ 11.75, 13, 0 };
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-5 };
    const host = try close(a, &budget, net, .exact);
    const pit = try testBox(a, .{ 9.5, 10.25, -2 }, .{ 10.5, 10.75, 1 });
    const rest = (try subtract(a, &budget, host, &.{pit})).?;

    const full = (try settle(a, &budget, toleranceOf(&budget, &.{&.{host}}), &.{host}, &.{pit}, .subtract, .cut, .outlined)).?;
    var flipped: [4]usize = @splat(0);
    for ([_]Solid{ host, rest, try narrowed(a, rest), full }, &flipped) |s, *n| {
        for (s.tris) |t| {
            const p = s.verts[t[0]];
            const q = s.verts[t[1]];
            const r = s.verts[t[2]];
            if (p[2] == 0 and q[2] == 0 and r[2] == 0 and vec.cross(vec.sub(q, p), vec.sub(r, p))[2] <= 0) {
                n.* += 1;
            }
        }
    }

    try testing.expectEqual([4]usize{ 0, 0, 0, 0 }, flipped);
}

test "extra292 duplicated apex" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var net = try testGround(a, 20);
    for (@constCast(net.verts)) |*p| {
        if (p[0] == 11) p[0] = 10.0000008;
        if (p[2] != -5) p[2] = if (p[0] <= 5) 2 else 0;
    }
    const i = (10 * 20 + 10) * 4;
    const t = net.tris[i];
    const idx: u32 = @intCast(net.verts.len);
    net.verts = try std.mem.concat(a, V, &.{ net.verts, &.{ net.verts[t[0]], net.verts[t[1]], net.verts[t[2]], .{ 10.0000005, 10.4, 1 } } });
    net.tris = try std.mem.concat(a, Tri, &.{ net.tris[0..i], net.tris[i + 1 ..], &.{ .{ idx, idx + 1, idx + 3 }, .{ idx + 1, idx + 2, idx + 3 }, .{ idx + 2, idx, idx + 3 } } });
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const host = try close(a, &budget, net, .exact);
    const tip = try testBox(a, .{ 3.25, 10.2, 0.5 }, .{ 10.25, 10.8, 3 });
    try testing.expect(try removes(a, &budget, host, tip));
    var full_budget = budget;
    const rest = (try subtract(a, &budget, host, &.{tip})).?;
    const full = (try settle(a, &full_budget, toleranceOf(&full_budget, &.{&.{host}}), &.{host}, &.{tip}, .subtract, .cut, .outlined)).?;
    try testing.expectEqual(0, try reviewBadEdges(a, host));
    try testing.expectEqual(0, try reviewBadEdges(a, try narrowed(a, full)));
    try testing.expectEqual(0, try reviewBadEdges(a, try narrowed(a, rest)));
}

test "extra292 thin floor" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = try testGround(a, 20);
    for (@constCast(net.verts)) |*p| {
        p[2] = if (p[2] == -5) 1000000 else if (p[0] >= 3 and p[0] <= 5 and p[1] >= 3 and p[1] <= 5) 1000000.01 else 1000005;
    }
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const host = try close(a, &budget, net, .exact);
    const pit = try testBox(a, .{ 10.25, 10.25, 1000003 }, .{ 10.75, 10.75, 1000006 });
    var full_budget = budget;
    const rest = (try subtract(a, &budget, host, &.{pit})).?;
    const accepted = try storable(a, &budget, rest);
    const full = (try settle(a, &full_budget, toleranceOf(&full_budget, &.{&.{host}}), &.{host}, &.{pit}, .subtract, .cut, .outlined)).?;
    try testing.expectEqual(0, reviewDegens(try narrowed(a, rest)));
    try testing.expect(!try storable(a, &full_budget, full));
    try testing.expect(!accepted);
}

test "extra292 IFC apex" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var net = try testGround(a, 20);
    for (@constCast(net.verts)) |*p| {
        if (p[0] == 11) p[0] = 10.0000008;
        if (p[2] != -5) p[2] = if (p[0] <= 5) 2 else 0;
    }
    const i = (10 * 20 + 10) * 4;
    const t = net.tris[i];
    const idx: u32 = @intCast(net.verts.len);
    net.verts = try std.mem.concat(a, V, &.{ net.verts, &.{ net.verts[t[0]], net.verts[t[1]], net.verts[t[2]], .{ 10.0000005, 10.4, 1 } } });
    net.tris = try std.mem.concat(a, Tri, &.{ net.tris[0..i], net.tris[i + 1 ..], &.{ .{ idx, idx + 1, idx + 3 }, .{ idx + 1, idx + 2, idx + 3 }, .{ idx + 2, idx, idx + 3 } } });

    const Model = @import("boolean_model.zig").Model;
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-6);
    const points = m.next;
    try m.text.writer.print("#{d}=IFCCARTESIANPOINTLIST3D((", .{points});
    for (net.verts, 0..) |p, ii| {
        if (ii > 0) try m.text.writer.writeByte(',');
        try m.text.writer.print("({d:.9},{d:.9},{d:.9})", .{ p[0], p[1], p[2] });
    }
    try m.text.writer.writeAll("));\n");
    m.next += 1;
    const firstface = m.next;
    for (net.tris) |tri| _ = try m.add("IFCINDEXEDPOLYGONALFACE(({d},{d},{d}))", .{ tri[0] + 1, tri[1] + 1, tri[2] + 1 });
    const shape = m.next;
    try m.text.writer.print("#{d}=IFCPOLYGONALFACESET(#{d},.T.,(", .{ shape, points });
    for (net.tris, 0..) |_, ii| {
        if (ii > 0) try m.text.writer.writeByte(',');
        try m.text.writer.print("#{d}", .{firstface + ii});
    }
    try m.text.writer.writeAll("),$);\n");
    m.next += 1;
    const pit = try m.box(.{ 9.75, 10.2, 0.5 }, .{ 10.25, 10.8, 3 });
    const host = try m.wall(try m.boolean(.subtract, shape, pit), &.{});
    const r = try m.prepare(host, .strict);
    try testing.expectEqual(geom.diagnostic.Outcome.complete, r.outcome);
}

test "extra292 IFC floor loses thickness without flipped triangles" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = try testGround(a, 20);
    for (@constCast(net.verts)) |*p| {
        if (p[2] == -5) {
            p[2] = 999.999972;
            // Stagger the lower grid to keep the two faces' vertex pools separate.
            if (p[0] >= 1 and p[0] <= 8 and p[1] >= 1 and p[1] <= 8) p[0] += 0.25;
        } else p[2] = if (p[0] >= 3 and p[0] <= 5 and p[1] >= 3 and p[1] <= 5) 1000.000028 else 1000.125;
    }
    const Model = @import("boolean_model.zig").Model;
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(0.000032);
    const points = m.next;
    try m.text.writer.print("#{d}=IFCCARTESIANPOINTLIST3D((", .{points});
    for (net.verts, 0..) |p, ii| {
        if (ii > 0) try m.text.writer.writeByte(',');
        try m.text.writer.print("({d:.9},{d:.9},{d:.9})", .{ p[0], p[1], p[2] });
    }
    try m.text.writer.writeAll("));\n");
    m.next += 1;
    const shape = m.next;
    try m.text.writer.print("#{d}=IFCTRIANGULATEDFACESET(#{d},$,.T.,(", .{ shape, points });
    for (net.tris, 0..) |tri, ii| {
        if (ii > 0) try m.text.writer.writeByte(',');
        try m.text.writer.print("({d},{d},{d})", .{ tri[0] + 1, tri[1] + 1, tri[2] + 1 });
    }
    try m.text.writer.writeAll("),$);\n");
    m.next += 1;
    const pit = try m.box(.{ 10.25, 10.25, 1000.0625 }, .{ 10.75, 10.75, 1001 });
    const host = try m.wall(shape, &.{pit});
    try testing.expectError(error.IncompleteGeometry, m.prepare(host, .strict));
    try testing.expectEqual(geom.diagnostic.Detail.precision_loss, (try m.prepare(host, .best_effort)).detail.?);
}

test "probe292 flat leaves" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = try testGround(a, 31);
    for (@constCast(net.verts)) |*p| {
        const low = p[2] == -5;
        const thin = p[0] >= 8 and p[0] <= 11 and p[1] >= 8 and p[1] <= 11;
        for (p[0..2]) |*v| {
            if (v.* >= 8 and v.* <= 11) v.* = 8 + (v.* - 8) * 0.001;
        }
        p[2] = if (low) 1000000 else if (thin) 1000000.01 else 1000001;
    }
    // Keep the opposite corner outside the sloped transition plane.
    for ([_]usize{ 7, 11 }) |k| {
        const i = 4 * (31 * k + k);
        const t = @constCast(net.tris);
        const p = t[i][0];
        t[i] = .{ p, p + 32, p + 1 };
        t[i + 1] = .{ p + 1, p + 32, p + 33 };
    }
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const host = try close(a, &budget, net, .exact);
    const pit = try testBox(a, .{ 20.25, 20.25, 1000000.5 }, .{ 20.75, 20.75, 1000002 });
    var full_budget = budget;
    const rest = (try subtract(a, &budget, host, &.{pit})).?;
    const accepted = try storable(a, &budget, rest);
    const full = (try settle(a, &full_budget, toleranceOf(&full_budget, &.{&.{host}}), &.{host}, &.{pit}, .subtract, .cut, .outlined)).?;
    try testing.expectEqual(0, reviewDegens(try narrowed(a, rest)));
    try testing.expect(!try storable(a, &full_budget, full));
    try testing.expect(!accepted);
}

test "probe292 flat vertex row" {
    const solid: Solid = .{ .verts = &.{ .{ 0, 0, 1000000 }, .{ 1, 0, 1000000 }, .{ 0, 1, 1000000 }, .{ 0.1, 0.1, 1000000.01 } }, .tris = &.{.{ 0, 1, 2 }} };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const tolerance = toleranceOf(&budget, &.{&.{solid}});
    const box: Box = .of(solid.verts[0..3]);
    const plane: Plane = .{ .origin = solid.verts[0], .normal = .{ 0, 0, 1 }, .box = box };
    const tree = try VertexTree.init(arena.allocator(), &budget, solid.verts[3..]);
    try testing.expect(try tree.blursAny(&budget, tolerance, &plane, tolerance.grow(box, 0x1p-23)));
}

test "overlapping cutters preserve their intersection across plane screening" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const host = try testBox(a, .{ 0, 0, 0 }, .{ 10, 4, 3 });
    // Two overlapping cutters carving a T-shaped slot through the host.
    const c1 = try testBox(a, .{ 2, -1, 0.5 }, .{ 6, 5, 2.5 });
    const c2 = try testBox(a, .{ 4, -1, 1.0 }, .{ 8, 5, 2.0 });
    const combined = (try subtract(a, &budget, host, &.{ c1, c2 })).?;
    var seq_budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const step1 = (try subtract(a, &seq_budget, host, &.{c1})).?;
    const sequential = (try subtract(a, &seq_budget, step1, &.{c2})).?;
    try testing.expectApproxEqAbs(testVolume(sequential), testVolume(combined), 1e-6);
    // Expected volume: 10*4*3 - 4*4*2 - 2*4*1 = 120 - 32 - 8 = 80.
    try testing.expectApproxEqAbs(@as(f64, 80.0), testVolume(combined), 1e-6);
}

test "contact screening accepts a non-convex closed solid" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Non-convex L-shaped closed prism built by subtracting a corner box.
    var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const base = try testBox(a, .{ 0, 0, 0 }, .{ 4, 4, 2 });
    const notch = try testBox(a, .{ 2, 2, -1 }, .{ 5, 5, 3 });
    const l_shape = (try subtract(a, &budget, base, &.{notch})).?;
    const closed = try close(a, &budget, l_shape, .exact);
    try testing.expectApproxEqAbs(@as(f64, 24.0), testVolume(closed), 1e-6);
}
