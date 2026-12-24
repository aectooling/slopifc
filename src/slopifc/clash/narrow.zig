const std = @import("std");
const t = @import("types.zig");
const Tree = @import("bvh.zig").Tree;
const V = t.V;
const Tri = t.Tri;
const Box = t.Box;
const dot = t.dot;
const cross = t.cross;
const scale = t.scale;
const eps = 1e-9;

noinline fn unit(v: V) V {
    const l = @sqrt(dot(v, v));
    return if (l == 0) @splat(0) else scale(v, 1 / l);
}
noinline fn normal(tr: Tri) V {
    return unit(cross(tr[1] - tr[0], tr[2] - tr[0]));
}
fn clamp(v: f64) f64 {
    return @min(1, @max(0, v));
}
noinline fn closestSegment(p: V, a: V, b: V) V {
    const d = b - a;
    const dd = dot(d, d);
    return if (dd == 0) a else a + scale(d, clamp(dot(p - a, d) / dd));
}
pub noinline fn closestPoint(p: V, tr: Tri) V {
    const n = normal(tr);
    const q = p - scale(n, dot(p - tr[0], n));
    var inside = dot(n, n) > 0;
    var best = t.inf;
    var near = tr[0];
    for (0..3) |i| {
        const a = tr[i];
        const b = tr[(i + 1) % 3];
        if (dot(cross(b - a, q - a), n) < 0) inside = false;
        const e = closestSegment(p, a, b);
        const d = dot(e - p, e - p);
        if (d < best) {
            best = d;
            near = e;
        }
    }
    return if (inside) q else near;
}
pub const Distance = struct {
    sq: f64 = t.inf,
    a: V = @splat(0),
    b: V = @splat(0),
    fn consider(d: *Distance, a: V, b: V) void {
        const sq = dot(a - b, a - b);
        if (sq < d.sq) d.* = .{ .sq = sq, .a = a, .b = b };
    }
};
// Plane cuts along the line of intersection. Endpoints on the plane count
// here; the solid interior probe distinguishes an edge touch from penetration.
noinline fn cut(tr: Tri, p: V, n: V, dir: V, tolerance: f64) ?[2]V {
    var lo = t.inf;
    var hi = -t.inf;
    var out: [2]V = undefined;
    for (0..3) |i| {
        const a = tr[i];
        const b = tr[(i + 1) % 3];
        const da = dot(a - p, n);
        const db = dot(b - p, n);
        const q = if (@abs(da) <= tolerance) a else if ((da < 0) != (db < 0)) a + scale(b - a, da / (da - db)) else continue;
        const u = dot(q, dir);
        if (u < lo) {
            lo = u;
            out[0] = q;
        }
        if (u > hi) {
            hi = u;
            out[1] = q;
        }
    }
    return if (lo <= hi) out else null;
}
// Clip the first triangle against the three inside half-planes of the
// second. Only a positive-area intersection of co-oriented faces is a
// candidate for interior probing. The centroid is strictly inside the patch.
noinline fn coplanar(a: Tri, b: Tri, n: V) ?[2]V {
    var vertices: [2][8]V = undefined;
    vertices[0][0..3].* = a;
    var count: usize = 3;
    for (0..3) |i| {
        const from = &vertices[i % 2];
        const to = &vertices[(i + 1) % 2];
        const inward = cross(n, b[(i + 1) % 3] - b[i]);
        var next: usize = 0;
        var prev = from[count - 1];
        var dp = dot(prev - b[i], inward);
        for (from[0..count]) |v| {
            const dv = dot(v - b[i], inward);
            if ((dp < 0 and dv > 0) or (dp > 0 and dv < 0)) {
                to[next] = prev + scale(v - prev, dp / (dp - dv));
                next += 1;
            }
            if (dv >= 0) {
                to[next] = v;
                next += 1;
            }
            prev = v;
            dp = dv;
        }
        if (next < 3) return null;
        count = next;
    }
    const patch = vertices[1][0..count];
    var area: f64 = 0;
    var sum: V = @splat(0);
    for (patch, 0..) |v, i| {
        area += dot(n, cross(v - patch[0], patch[(i + 1) % count] - patch[0]));
        sum += v;
    }
    if (area <= 0) return null;
    const center = scale(sum, 1 / @as(f64, @floatFromInt(count)));
    return .{ center, center };
}
pub noinline fn chord(a: Tri, b: Tri, surface: bool) ?[2]V {
    const na = normal(a);
    const nb = normal(b);
    const axis = cross(na, nb);
    if (dot(axis, axis) <= (if (surface) @as(f64, 1e-24) else 0)) {
        if (!surface or dot(na, nb) <= 0 or @abs(dot(b[0] - a[0], na)) > eps) return null;
        return coplanar(a, b, na);
    }
    const d = unit(axis);
    const tolerance: f64 = if (surface) eps else 0;
    const ac = cut(a, b[0], nb, d, tolerance) orelse return null;
    const bc = cut(b, a[0], na, d, tolerance) orelse return null;
    const lo = if (dot(ac[0] - bc[0], d) > 0) ac[0] else bc[0];
    const hi = if (dot(ac[1] - bc[1], d) < 0) ac[1] else bc[1];
    return if (dot(hi - lo, d) >= 0) .{ lo, hi } else null;
}
// A zero-area triangle can still be a segment piercing the interior of a
// face. Its endpoints and the three face edges alone do not witness that hit.
noinline fn segmentFace(segment: Tri, face: Tri, n: V) ?V {
    for (0..3) |i| {
        const a = segment[i];
        const b = segment[(i + 1) % 3];
        const da = dot(a - face[0], n);
        const db = dot(b - face[0], n);
        if ((da < 0) == (db < 0)) continue;
        const p = a + scale(b - a, da / (da - db));
        for (0..3) |j| {
            if (dot(cross(face[(j + 1) % 3] - face[j], p - face[j]), n) < 0) break;
        } else return p;
    }
    return null;
}
pub noinline fn distance(a: Tri, b: Tri, best: *Distance) void {
    if (chord(a, b, false)) |c| {
        best.consider(c[0], c[0]);
        return;
    }
    const na = normal(a);
    const nb = normal(b);
    const hit = if (dot(na, na) == 0) segmentFace(a, b, nb) else if (dot(nb, nb) == 0) segmentFace(b, a, na) else null;
    if (hit) |p| {
        best.consider(p, p);
        return;
    }
    for (a, b) |p, q| {
        best.consider(p, closestPoint(p, b));
        best.consider(closestPoint(q, a), q);
    }
    for (0..3) |i| {
        const u = a[(i + 1) % 3] - a[i];
        for (0..3) |j| {
            const v = b[(j + 1) % 3] - b[j];
            const w = b[j] - a[i];
            const n = cross(u, v);
            const det = dot(n, n);
            if (det == 0) continue;
            const s = dot(cross(w, v), n) / det;
            const h = dot(cross(w, u), n) / det;
            if (s > 0 and s < 1 and h > 0 and h < 1) best.consider(a[i] + scale(u, s), b[j] + scale(v, h));
        }
    }
}
pub const Component = struct {
    bounds: Box,
    sample: V,
    first_vert: u32,
    vert_count: u32,
    first_tri: u32,
    tri_count: u32,
    closed: bool,
};
pub const Components = struct {
    items: []const Component,
    unique_verts: []const V,
    /// Triangle indices grouped per component (only populated when needed by open components).
    open_tris: []const u32 = &.{},
    /// Per-triangle component index (only populated when `items.len > 1`).
    tri_comp: []const u32 = &.{},
    /// Number of closed shell components in this mesh.
    closed_count: u32 = 0,
    all_closed: bool,
    any_closed: bool,
    closed_local_bounds: Box = .{},
    /// Non-empty only when the mesh mixes closed and open components.
    /// Bit `ti` is 1 iff triangle `ti` belongs to a closed component.
    tri_closed_bits: []const u8 = &.{},

    pub inline fn triClosed(self: Components, ti: u32) bool {
        if (self.all_closed) return true;
        if (!self.any_closed) return false;
        return (self.tri_closed_bits[ti >> 3] & (@as(u8, 1) << @intCast(ti & 7))) != 0;
    }

    pub inline fn componentOf(self: Components, ti: u32) u32 {
        return if (self.tri_comp.len != 0) self.tri_comp[ti] else 0;
    }
};
const PosKey = [3]u32;
fn posKey(xyz: [3]f32) PosKey {
    return .{
        if (xyz[0] == 0) 0 else @bitCast(xyz[0]),
        if (xyz[1] == 0) 0 else @bitCast(xyz[1]),
        if (xyz[2] == 0) 0 else @bitCast(xyz[2]),
    };
}
fn findRoot(parent: []u32, start: u32) u32 {
    var r = start;
    while (parent[r] != r) r = parent[r];
    var x = start;
    while (parent[x] != r) {
        const next = parent[x];
        parent[x] = r;
        x = next;
    }
    return r;
}
pub noinline fn buildComponents(cache_alloc: std.mem.Allocator, scratch: std.mem.Allocator, mesh: t.Mesh, c: *t.Control) !Components {
    const tri_count = mesh.indices.len / 3;
    if (tri_count == 0) return .{ .items = &.{}, .unique_verts = &.{}, .all_closed = false, .any_closed = false };
    var by_pos: std.AutoHashMapUnmanaged(PosKey, u32) = .{};
    defer by_pos.deinit(scratch);
    var verts: std.ArrayList(V) = .empty;
    defer verts.deinit(scratch);
    const tri_vids = try scratch.alloc([3]u32, tri_count);
    defer scratch.free(tri_vids);
    const tri_valid = try scratch.alloc(bool, tri_count);
    defer scratch.free(tri_valid);
    const tri_parent = try scratch.alloc(u32, tri_count);
    defer scratch.free(tri_parent);
    for (0..tri_count) |ti| tri_parent[ti] = @intCast(ti);

    // Group triangles into shells by shared undirected EDGES (not vertices),
    // so an open triangle touching a closed shell at a single corner vertex
    // cannot merge with or invalidate the closed shell.
    const EdgeInfo = struct { first_tri: u32, count: u32 };
    var edge_map: std.AutoHashMapUnmanaged(u64, EdgeInfo) = .{};
    defer edge_map.deinit(scratch);

    var valid_total: usize = 0;
    for (0..tri_count) |ti| {
        if (ti % 64 == 0) try c.tick();
        var ids: [3]u32 = undefined;
        for (0..3) |k| {
            const idx = mesh.indices[ti * 3 + k];
            const xyz = mesh.vertices[@as(usize, idx) * mesh.stride ..][0..3].*;
            const gop = try by_pos.getOrPut(scratch, posKey(xyz));
            if (!gop.found_existing) {
                const vid: u32 = @intCast(verts.items.len);
                gop.value_ptr.* = vid;
                try verts.append(scratch, .{ xyz[0], xyz[1], xyz[2] });
            }
            ids[k] = gop.value_ptr.*;
        }
        tri_vids[ti] = ids;
        const valid = ids[0] != ids[1] and ids[1] != ids[2] and ids[2] != ids[0];
        tri_valid[ti] = valid;
        if (!valid) continue;
        valid_total += 1;
        inline for (0..3) |e| {
            const u = ids[e];
            const v = ids[(e + 1) % 3];
            const lo = if (u < v) u else v;
            const hi = if (u < v) v else u;
            const key = (@as(u64, lo) << 32) | hi;
            const egop = try edge_map.getOrPut(scratch, key);
            if (!egop.found_existing) {
                egop.value_ptr.* = .{ .first_tri = @intCast(ti), .count = 1 };
            } else {
                egop.value_ptr.count += 1;
                const r0 = findRoot(tri_parent, egop.value_ptr.first_tri);
                const r1 = findRoot(tri_parent, @intCast(ti));
                if (r0 != r1) tri_parent[r1] = r0;
            }
        }
    }
    if (valid_total == 0) return .{ .items = &.{}, .unique_verts = &.{}, .all_closed = false, .any_closed = false };

    const root_to_comp = try scratch.alloc(u32, tri_count);
    defer scratch.free(root_to_comp);
    @memset(root_to_comp, std.math.maxInt(u32));
    const tri_comp_scratch = try scratch.alloc(u32, tri_count);
    defer scratch.free(tri_comp_scratch);
    @memset(tri_comp_scratch, std.math.maxInt(u32));
    var comp_count: u32 = 0;
    for (0..tri_count) |ti| {
        if (!tri_valid[ti]) continue;
        const root = findRoot(tri_parent, @intCast(ti));
        if (root_to_comp[root] == std.math.maxInt(u32)) {
            root_to_comp[root] = comp_count;
            comp_count += 1;
        }
        tri_comp_scratch[ti] = root_to_comp[root];
    }

    // Deduplicate vertices per shell component (a vertex pinched between two
    // edge-disjoint shells appears once in each shell's unique_verts slice).
    const tri_counts = try scratch.alloc(u32, comp_count);
    defer scratch.free(tri_counts);
    @memset(tri_counts, 0);
    const vert_counts = try scratch.alloc(u32, comp_count);
    defer scratch.free(vert_counts);
    @memset(vert_counts, 0);
    var seen_cv: std.AutoHashMapUnmanaged(u64, void) = .{};
    defer seen_cv.deinit(scratch);
    var total_cv: usize = 0;
    for (0..tri_count) |ti| {
        if (!tri_valid[ti]) continue;
        const cid = tri_comp_scratch[ti];
        tri_counts[cid] += 1;
        for (tri_vids[ti]) |vid| {
            const key = (@as(u64, cid) << 32) | vid;
            const gop = try seen_cv.getOrPut(scratch, key);
            if (!gop.found_existing) {
                vert_counts[cid] += 1;
                total_cv += 1;
            }
        }
    }

    const items = try cache_alloc.alloc(Component, comp_count);
    errdefer cache_alloc.free(items);
    const unique_verts = try cache_alloc.alloc(V, total_cv);
    errdefer cache_alloc.free(unique_verts);
    const cursors = try scratch.alloc(u32, comp_count);
    defer scratch.free(cursors);
    var offset: u32 = 0;
    for (0..comp_count) |cid| {
        items[cid] = .{ .bounds = .{}, .sample = @splat(0), .first_vert = offset, .vert_count = vert_counts[cid], .first_tri = 0, .tri_count = tri_counts[cid], .closed = false };
        cursors[cid] = offset;
        offset += vert_counts[cid];
    }
    var cv_it = seen_cv.keyIterator();
    while (cv_it.next()) |key_ptr| {
        const cid: u32 = @intCast(key_ptr.* >> 32);
        const vid: u32 = @truncate(key_ptr.*);
        const v = verts.items[vid];
        const pos = cursors[cid];
        unique_verts[pos] = v;
        cursors[cid] = pos + 1;
        items[cid].bounds = items[cid].bounds.join(Box.point(v));
    }
    for (items) |*item| {
        const center = item.bounds.center();
        const slice = unique_verts[item.first_vert..][0..item.vert_count];
        var best = slice[0];
        var best_sq = dot(best - center, best - center);
        for (slice[1..]) |v| {
            const d = v - center;
            const sq = dot(d, d);
            if (sq < best_sq) {
                best_sq = sq;
                best = v;
            }
        }
        item.sample = best;
    }

    // Classify each edge-connected shell's volumetric closure: requires >= 4
    // non-degenerate faces, even undirected edge incidence, no duplicate
    // geometric triangles (rejecting double-sided sheets), and nonzero volume.
    const comp_has_odd = try scratch.alloc(bool, comp_count);
    defer scratch.free(comp_has_odd);
    @memset(comp_has_odd, false);
    var edge_it = edge_map.valueIterator();
    while (edge_it.next()) |info| {
        if (info.count % 2 != 0) comp_has_odd[tri_comp_scratch[info.first_tri]] = true;
    }
    const has_dup_face = try scratch.alloc(bool, comp_count);
    defer scratch.free(has_dup_face);
    @memset(has_dup_face, false);
    const signed_vol6 = try scratch.alloc(f64, comp_count);
    defer scratch.free(signed_vol6);
    @memset(signed_vol6, 0);
    var seen_faces: std.AutoHashMapUnmanaged([3]u32, void) = .{};
    defer seen_faces.deinit(scratch);
    for (0..tri_count) |ti| {
        if (ti % 64 == 0) try c.tick();
        if (!tri_valid[ti]) continue;
        const ids = tri_vids[ti];
        const cid = tri_comp_scratch[ti];
        var fkey = ids;
        if (fkey[0] > fkey[1]) std.mem.swap(u32, &fkey[0], &fkey[1]);
        if (fkey[1] > fkey[2]) std.mem.swap(u32, &fkey[1], &fkey[2]);
        if (fkey[0] > fkey[1]) std.mem.swap(u32, &fkey[0], &fkey[1]);
        const fgop = try seen_faces.getOrPut(scratch, fkey);
        if (fgop.found_existing) has_dup_face[cid] = true;
        const origin = items[cid].bounds.lo;
        const p0 = verts.items[ids[0]] - origin;
        const p1 = verts.items[ids[1]] - origin;
        const p2 = verts.items[ids[2]] - origin;
        signed_vol6[cid] += dot(p0, cross(p1, p2));
    }

    var all_closed = comp_count > 0;
    var any_closed = false;
    var closed_count: u32 = 0;
    var open_tri_total: u32 = 0;
    var closed_local_bounds = Box{};
    for (items, 0..) |*item, cid| {
        const size = item.bounds.hi - item.bounds.lo;
        const scale_len = @max(size[0], @max(size[1], size[2]));
        const vol_eps = @max(1e-18, 1e-12 * scale_len * scale_len * scale_len);
        const closed = tri_counts[cid] >= 4 and !comp_has_odd[cid] and !has_dup_face[cid] and @abs(signed_vol6[cid]) > vol_eps;
        item.closed = closed;
        if (closed) {
            any_closed = true;
            closed_count += 1;
            closed_local_bounds = closed_local_bounds.join(item.bounds);
        } else {
            all_closed = false;
            item.first_tri = open_tri_total;
            open_tri_total += tri_counts[cid];
        }
    }
    var open_tris: []u32 = &.{};
    errdefer if (open_tris.len != 0) cache_alloc.free(open_tris);
    if (open_tri_total > 0) {
        open_tris = try cache_alloc.alloc(u32, open_tri_total);
        for (items, 0..) |item, cid| cursors[cid] = item.first_tri;
        for (0..tri_count) |ti| {
            if (!tri_valid[ti]) continue;
            const cid = tri_comp_scratch[ti];
            if (!items[cid].closed) {
                open_tris[cursors[cid]] = @intCast(ti);
                cursors[cid] += 1;
            }
        }
    }
    var tri_comp_out: []u32 = &.{};
    errdefer if (tri_comp_out.len != 0) cache_alloc.free(tri_comp_out);
    if (comp_count > 1) {
        tri_comp_out = try cache_alloc.alloc(u32, tri_count);
        for (tri_comp_scratch, tri_comp_out) |src, *dst| dst.* = if (src == std.math.maxInt(u32)) 0 else src;
    }
    var tri_closed_bits: []u8 = &.{};
    errdefer if (tri_closed_bits.len != 0) cache_alloc.free(tri_closed_bits);
    if (any_closed and !all_closed) {
        tri_closed_bits = try cache_alloc.alloc(u8, (tri_count + 7) / 8);
        @memset(tri_closed_bits, 0);
        for (0..tri_count) |ti| {
            if (!tri_valid[ti]) continue;
            if (items[tri_comp_scratch[ti]].closed) {
                tri_closed_bits[ti >> 3] |= @as(u8, 1) << @intCast(ti & 7);
            }
        }
    }
    return .{
        .items = items,
        .unique_verts = unique_verts,
        .open_tris = open_tris,
        .tri_comp = tri_comp_out,
        .closed_count = closed_count,
        .all_closed = all_closed,
        .any_closed = any_closed,
        .closed_local_bounds = closed_local_bounds,
        .tri_closed_bits = tri_closed_bits,
    };
}
fn shapeRayDirs(m: t.Transform) [3]V {
    var e0 = unit(m.cols[0]);
    if (dot(e0, e0) == 0) e0 = .{ 1, 0, 0 };
    var e1 = unit(m.cols[1] - scale(e0, dot(m.cols[1], e0)));
    if (dot(e1, e1) == 0) {
        const ref: V = if (@abs(e0[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        e1 = unit(cross(e0, ref));
    }
    const e2 = unit(cross(e0, e1));
    return .{
        unit(e0 + scale(e1, 0.00013719) + scale(e2, 0.00027183)),
        unit(scale(e0, -0.00013719) + e1 + scale(e2, 0.00027183)),
        unit(scale(e0, -0.00027183) + scale(e1, -0.00013719) + e2),
    };
}
pub const Shape = struct {
    mesh: t.Mesh,
    m: t.Transform,
    tree: ?Tree,
    flipped: bool = false,
    comps_slot: ?*?Components = null,
    cache_alloc: ?std.mem.Allocator = null,
    comps: ?Components = null,
    /// Three mutually orthogonal, rotation-invariant ray directions derived from
    /// `m`'s orthonormal frame (independent of `mesh.bounds`). Interleaved
    /// lockstep BVH traversal finishes in O(min_axis cost), guaranteeing O(log N)
    /// exits for any 1D/2D shell layout regardless of rotation or distant outliers.
    ray_dirs: [3]V = .{
        .{ 1, 0.00013719, 0.00027183 },
        .{ -0.00013719, 1, 0.00027183 },
        .{ -0.00027183, -0.00013719, 1 },
    },
    /// Cached inverse of `m` so ray-BVH culling tests tight local node AABBs
    /// without world-space rotation bloat.
    inv_m: ?t.Transform = null,
    /// Optional per-component stamp filter used when containment is disabled:
    /// rays always run unmasked across all closed shells for exact odd-even
    /// parity, and an interior point qualifies iff an allowed shell had odd
    /// ray parity or owns the closest boundary face.
    allowed_stamps: ?[]const u32 = null,
    allowed_stamp: u32 = 0,
    pub noinline fn tri(s: Shape, i: u32) Tri {
        var a = s.mesh.triangle(i);
        for (&a) |*p| p.* = s.m.apply(p.*);
        if (s.flipped) std.mem.swap(V, &a[1], &a[2]);
        return a;
    }
    inline fn triClosed(s: Shape, ti: u32) bool {
        const cp = s.comps orelse return true;
        return cp.triClosed(ti);
    }
    inline fn pointAllowed(s: Shape, allowed_odd: bool, tri_idx: u32) bool {
        const stamps = s.allowed_stamps orelse return true;
        if (allowed_odd) return true;
        const cp = s.comps orelse return true;
        return stamps[cp.componentOf(tri_idx)] == s.allowed_stamp;
    }
    fn resolveComponents(s: Shape, fallback_alloc: std.mem.Allocator, scratch: std.mem.Allocator, c: *t.Control) !Components {
        if (s.comps) |existing| return existing;
        if (s.comps_slot) |slot| {
            if (slot.*) |existing| return existing;
            if (s.cache_alloc) |ca| {
                const built = try buildComponents(ca, scratch, s.mesh, c);
                slot.* = built;
                return built;
            }
        }
        return buildComponents(fallback_alloc, scratch, s.mesh, c);
    }
    noinline fn bounds(s: Shape, i: u32) Box {
        return s.m.bounds(s.local(i));
    }
    fn local(s: Shape, i: u32) Box {
        return if (s.tree) |tr| tr.nodes[i].box() else s.mesh.bounds;
    }
    fn count(s: Shape, i: u32) u32 {
        return if (s.tree) |tr| tr.nodes[i].count else @intCast(s.mesh.indices.len / 3);
    }
    noinline fn prim(s: Shape, i: u32, k: usize) u32 {
        return if (s.tree) |tr| tr.ids[tr.nodes[i].first + k] else @intCast(k);
    }
};
const RayHit = union(enum) { miss, grazed, hit: f64 };
noinline fn rayHit(p: V, d: V, tr: Tri) RayHit {
    // Shear into ray space and give each projected shared edge to exactly
    // one triangle, including when the hit is on a tessellation diagonal.
    const dir: [3]f64 = d;
    const z: usize = if (@abs(dir[0]) >= @abs(dir[1]) and @abs(dir[0]) >= @abs(dir[2])) 0 else if (@abs(dir[1]) >= @abs(dir[2])) 1 else 2;
    if (dir[z] == 0) return .miss;
    const x = (z + 1) % 3;
    const y = (z + 2) % 3;
    var u: [3]f64 = undefined;
    var v: [3]f64 = undefined;
    var height: [3]f64 = undefined;
    for (tr, 0..) |vertex, i| {
        const q: [3]f64 = vertex - p;
        height[i] = q[z] / dir[z];
        u[i] = q[x] - height[i] * dir[x];
        v[i] = q[y] - height[i] * dir[y];
    }
    var e: [3]f64 = undefined;
    var det: f64 = 0;
    for (0..3) |i| {
        const j = (i + 1) % 3;
        e[i] = u[i] * v[j] - u[j] * v[i];
        det += e[i];
    }
    if (det == 0) return .miss;
    for (e, 0..) |edge, i| {
        if (edge != 0) {
            if ((edge < 0) != (det < 0)) return .miss;
        } else {
            const j = (i + 1) % 3;
            const ascending = v[i] < v[j] or (v[i] == v[j] and u[i] > u[j]);
            if (ascending != (det > 0)) return .miss;
        }
    }
    const k = (e[0] * height[2] + e[1] * height[0] + e[2] * height[1]) / det;
    if (k > eps) return .{ .hit = k };
    return if (k >= -eps) .grazed else .miss;
}
fn rayBoxDist(p: V, d: V, b: Box) ?f64 {
    var lo: f64 = 0;
    var hi = t.inf;
    for (0..3) |i| {
        if (@as([3]f64, d)[i] == 0) {
            if (@as([3]f64, p)[i] < @as([3]f64, b.lo)[i] or @as([3]f64, p)[i] > @as([3]f64, b.hi)[i]) return null;
            continue;
        }
        const a = (@as([3]f64, b.lo)[i] - @as([3]f64, p)[i]) / @as([3]f64, d)[i];
        const z = (@as([3]f64, b.hi)[i] - @as([3]f64, p)[i]) / @as([3]f64, d)[i];
        lo = @max(lo, @min(a, z));
        hi = @min(hi, @max(a, z));
    }
    return if (hi >= lo) lo else null;
}
fn rayBox(p: V, d: V, b: Box) bool {
    return rayBoxDist(p, d, b) != null;
}
const RayParity = struct { inside: bool, exit: f64, grazed: bool, allowed_odd: bool };
noinline fn raySingle(s: Shape, p: V, d: V, c: *t.Control) !RayParity {
    var count: u32 = 0;
    var near = t.inf;
    var grazed = false;
    var odd_ids: [32]u32 = undefined;
    var odd_par: [32]u8 = undefined;
    var odd_len: usize = 0;
    var odd_overflow = false;
    const stamps = s.allowed_stamps;
    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const i = stack[sp];
        try c.tick();
        if (!rayBox(p, d, s.bounds(i))) continue;
        const n = s.count(i);
        if (n == 0) {
            const tr = s.tree orelse continue;
            const first = tr.nodes[i].first;
            stack[sp] = first;
            stack[sp + 1] = first + 1;
            sp += 2;
            continue;
        }
        for (0..n) |k| {
            try c.tick();
            const ti = s.prim(i, k);
            if (!s.triClosed(ti)) continue;
            switch (rayHit(p, d, s.tri(ti))) {
                .hit => |h| {
                    near = @min(near, h);
                    count += 1;
                    if (stamps) |st| {
                        const cid = if (s.comps) |cp| cp.componentOf(ti) else 0;
                        if (st[cid] == s.allowed_stamp) {
                            var found = false;
                            for (0..odd_len) |oi| {
                                if (odd_ids[oi] == cid) {
                                    odd_par[oi] ^= 1;
                                    found = true;
                                    break;
                                }
                            }
                            if (!found) {
                                if (odd_len < odd_ids.len) {
                                    odd_ids[odd_len] = cid;
                                    odd_par[odd_len] = 1;
                                    odd_len += 1;
                                } else {
                                    odd_overflow = true;
                                }
                            }
                        }
                    }
                },
                .grazed => grazed = true,
                .miss => {},
            }
        }
    }
    var allowed_odd = stamps == null or odd_overflow;
    if (!allowed_odd) {
        for (0..odd_len) |oi| {
            if (odd_par[oi] == 1) {
                allowed_odd = true;
                break;
            }
        }
    }
    return .{ .inside = count % 2 == 1, .exit = near, .grazed = grazed, .allowed_odd = allowed_odd };
}
/// Rotation- and outlier-invariant ray parity: on small meshes uses `s.ray_dirs[0]`
/// directly; on large BVHs interleaves all 3 mutually orthogonal directions in
/// lockstep (1 node pop per axis) and returns as soon as the first non-grazed
/// direction finishes, capping total work at 3 × min_axis(cost).
noinline fn ray(s: Shape, p: V, c: *t.Control) !RayParity {
    const tr = s.tree orelse return raySingle(s, p, s.ray_dirs[0], c);
    if (tr.nodes.len <= 64) return raySingle(s, p, s.ray_dirs[0], c);

    const State = struct {
        stack: [65]u32 = undefined,
        sp: usize = 1,
        count: u32 = 0,
        near: f64 = t.inf,
        grazed: bool = false,
        done: bool = false,
        odd_ids: [32]u32 = undefined,
        odd_par: [32]u8 = undefined,
        odd_len: usize = 0,
        odd_overflow: bool = false,
    };
    var st = [3]State{ .{}, .{}, .{} };
    inline for (0..3) |ax| st[ax].stack[0] = 0;
    const stamps = s.allowed_stamps;
    const p_loc: ?V = if (s.inv_m) |im| im.apply(p) else null;
    var d_locs: [3]V = undefined;
    if (s.inv_m) |im| {
        inline for (0..3) |ax| {
            const wd: [3]f64 = s.ray_dirs[ax];
            d_locs[ax] = scale(im.cols[0], wd[0]) + scale(im.cols[1], wd[1]) + scale(im.cols[2], wd[2]);
        }
    }

    while (true) {
        var any_active = false;
        inline for (0..3) |ax| {
            if (!st[ax].done) {
                any_active = true;
                const d = s.ray_dirs[ax];
                st[ax].sp -= 1;
                const i = st[ax].stack[st[ax].sp];
                try c.tick();
                const hit_node = if (p_loc) |pl| rayBox(pl, d_locs[ax], s.local(i)) else rayBox(p, d, s.bounds(i));
                if (hit_node) {
                    const n = s.count(i);
                    if (n == 0) {
                        const first = tr.nodes[i].first;
                        st[ax].stack[st[ax].sp] = first;
                        st[ax].stack[st[ax].sp + 1] = first + 1;
                        st[ax].sp += 2;
                    } else {
                        for (0..n) |k| {
                            try c.tick();
                            const ti = s.prim(i, k);
                            if (!s.triClosed(ti)) continue;
                            switch (rayHit(p, d, s.tri(ti))) {
                                .hit => |h| {
                                    st[ax].near = @min(st[ax].near, h);
                                    st[ax].count += 1;
                                    if (stamps) |stp| {
                                        const cid = if (s.comps) |cp| cp.componentOf(ti) else 0;
                                        if (stp[cid] == s.allowed_stamp) {
                                            var found = false;
                                            for (0..st[ax].odd_len) |oi| {
                                                if (st[ax].odd_ids[oi] == cid) {
                                                    st[ax].odd_par[oi] ^= 1;
                                                    found = true;
                                                    break;
                                                }
                                            }
                                            if (!found) {
                                                if (st[ax].odd_len < st[ax].odd_ids.len) {
                                                    st[ax].odd_ids[st[ax].odd_len] = cid;
                                                    st[ax].odd_par[st[ax].odd_len] = 1;
                                                    st[ax].odd_len += 1;
                                                } else {
                                                    st[ax].odd_overflow = true;
                                                }
                                            }
                                        }
                                    }
                                },
                                .grazed => st[ax].grazed = true,
                                .miss => {},
                            }
                        }
                    }
                }
                if (st[ax].sp == 0) {
                    st[ax].done = true;
                    if (!st[ax].grazed) {
                        var allowed_odd = stamps == null or st[ax].odd_overflow;
                        if (!allowed_odd) {
                            for (0..st[ax].odd_len) |oi| {
                                if (st[ax].odd_par[oi] == 1) {
                                    allowed_odd = true;
                                    break;
                                }
                            }
                        }
                        return .{ .inside = st[ax].count % 2 == 1, .exit = st[ax].near, .grazed = false, .allowed_odd = allowed_odd };
                    }
                }
            }
        }
        if (!any_active) break;
    }
    return .{ .inside = st[0].count % 2 == 1, .exit = st[0].near, .grazed = true, .allowed_odd = false };
}
const CrossPair = struct { a: u32, b: u32 };
/// Record every closed shell of `s` (other than `skip_cid`) that strictly
/// contains the crossing midpoint `p` (odd ray parity) into `cross_pairs`.
/// Uses the same 3-axis orthogonal lockstep traversal on large BVHs so distant
/// outlier shells or arbitrary rotations never degrade scaling.
noinline fn recordContainingShells(
    alloc: std.mem.Allocator,
    s: Shape,
    p: V,
    skip_cid: u32,
    other_cid: u32,
    swap_pair: bool,
    cross_pairs: *std.AutoHashMapUnmanaged(CrossPair, void),
    c: *t.Control,
) !void {
    const cp = s.comps orelse return;
    const State = struct {
        stack: [65]u32 = undefined,
        sp: usize = 1,
        done: bool = false,
        ids: [32]u32 = undefined,
        par: [32]u8 = undefined,
        len: usize = 0,
        extra: std.AutoHashMapUnmanaged(u32, u8) = .{},
    };
    const multi = if (s.tree) |tr| tr.nodes.len > 64 else false;
    const n_axes: usize = if (multi) 3 else 1;
    var st = [3]State{ .{}, .{}, .{} };
    defer for (0..n_axes) |ax| st[ax].extra.deinit(alloc);
    for (0..n_axes) |ax| st[ax].stack[0] = 0;
    const p_loc: ?V = if (s.inv_m) |im| im.apply(p) else null;
    var d_locs: [3]V = undefined;
    if (s.inv_m) |im| {
        for (0..n_axes) |ax| {
            const wd: [3]f64 = s.ray_dirs[ax];
            d_locs[ax] = scale(im.cols[0], wd[0]) + scale(im.cols[1], wd[1]) + scale(im.cols[2], wd[2]);
        }
    }

    var win_ax: usize = 0;
    outer: while (true) {
        var any_active = false;
        for (0..n_axes) |ax| {
            if (st[ax].done) continue;
            any_active = true;
            const d = s.ray_dirs[ax];
            st[ax].sp -= 1;
            const i = st[ax].stack[st[ax].sp];
            try c.tick();
            const hit_node = if (p_loc) |pl| rayBox(pl, d_locs[ax], s.local(i)) else rayBox(p, d, s.bounds(i));
            if (hit_node) {
                const n = s.count(i);
                if (n == 0) {
                    const tr = s.tree orelse continue;
                    const first = tr.nodes[i].first;
                    st[ax].stack[st[ax].sp] = first;
                    st[ax].stack[st[ax].sp + 1] = first + 1;
                    st[ax].sp += 2;
                } else {
                    for (0..n) |k| {
                        try c.tick();
                        const ti = s.prim(i, k);
                        if (!s.triClosed(ti)) continue;
                        const cid = cp.componentOf(ti);
                        if (cid == skip_cid) continue;
                        switch (rayHit(p, d, s.tri(ti))) {
                            .hit => {
                                var found = false;
                                for (0..st[ax].len) |oi| {
                                    if (st[ax].ids[oi] == cid) {
                                        st[ax].par[oi] ^= 1;
                                        found = true;
                                        break;
                                    }
                                }
                                if (!found) {
                                    if (st[ax].len < st[ax].ids.len) {
                                        st[ax].ids[st[ax].len] = cid;
                                        st[ax].par[st[ax].len] = 1;
                                        st[ax].len += 1;
                                    } else {
                                        const gop = try st[ax].extra.getOrPut(alloc, cid);
                                        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* ^ 1 else 1;
                                    }
                                }
                            },
                            .grazed, .miss => {},
                        }
                    }
                }
            }
            if (st[ax].sp == 0) {
                win_ax = ax;
                break :outer;
            }
        }
        if (!any_active) break;
    }
    for (0..st[win_ax].len) |oi| {
        if (st[win_ax].par[oi] == 1) {
            const key: CrossPair = if (swap_pair) .{ .a = st[win_ax].ids[oi], .b = other_cid } else .{ .a = other_cid, .b = st[win_ax].ids[oi] };
            try cross_pairs.put(alloc, key, {});
        }
    }
    var it = st[win_ax].extra.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == 1) {
            const key: CrossPair = if (swap_pair) .{ .a = e.key_ptr.*, .b = other_cid } else .{ .a = other_cid, .b = e.key_ptr.* };
            try cross_pairs.put(alloc, key, {});
        }
    }
}
/// Nearest positive ray hit with nearer-child-first BVH traversal and distance pruning.
noinline fn rayExit(s: Shape, p: V, d: V, c: *t.Control) !struct { exit: f64, grazed: bool } {
    const Node = struct { id: u32, dist: f64 };
    var near = t.inf;
    var grazed = false;
    const root_d = rayBoxDist(p, d, s.bounds(0)) orelse return .{ .exit = t.inf, .grazed = false };
    var stack: [65]Node = undefined;
    stack[0] = .{ .id = 0, .dist = root_d };
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const entry = stack[sp];
        if (entry.dist >= near) continue;
        try c.tick();
        const i = entry.id;
        const n = s.count(i);
        if (n == 0) {
            const tr = s.tree orelse continue;
            const first = tr.nodes[i].first;
            const d0 = rayBoxDist(p, d, s.bounds(first));
            const d1 = rayBoxDist(p, d, s.bounds(first + 1));
            if (d0 != null and d1 != null) {
                if (d0.? <= d1.?) {
                    if (d1.? < near) {
                        stack[sp] = .{ .id = first + 1, .dist = d1.? };
                        sp += 1;
                    }
                    if (d0.? < near) {
                        stack[sp] = .{ .id = first, .dist = d0.? };
                        sp += 1;
                    }
                } else {
                    if (d0.? < near) {
                        stack[sp] = .{ .id = first, .dist = d0.? };
                        sp += 1;
                    }
                    if (d1.? < near) {
                        stack[sp] = .{ .id = first + 1, .dist = d1.? };
                        sp += 1;
                    }
                }
            } else if (d0) |v0| {
                if (v0 < near) {
                    stack[sp] = .{ .id = first, .dist = v0 };
                    sp += 1;
                }
            } else if (d1) |v1| {
                if (v1 < near) {
                    stack[sp] = .{ .id = first + 1, .dist = v1 };
                    sp += 1;
                }
            }
            continue;
        }
        for (0..n) |k| {
            try c.tick();
            const ti = s.prim(i, k);
            if (!s.triClosed(ti)) continue;
            switch (rayHit(p, d, s.tri(ti))) {
                .hit => |h| near = @min(near, h),
                .grazed => grazed = true,
                .miss => {},
            }
        }
    }
    return .{ .exit = near, .grazed = grazed };
}
const tilt: V = .{ 1, 0.13719, 0.27183 };
noinline fn surfaceDistance(s: Shape, p: V, c: *t.Control) !f64 {
    return (try surfaceDistanceWithFace(s, p, c)).dist;
}
noinline fn surfaceDistanceWithFace(s: Shape, p: V, c: *t.Control) !struct { dist: f64, face: ?Tri, tri_idx: u32 } {
    const Node = struct { id: u32, dist: f64 };
    const pt = Box.point(p);
    var best = t.inf;
    var best_face: ?Tri = null;
    var best_ti: u32 = 0;
    var stack: [65]Node = undefined;
    stack[0] = .{ .id = 0, .dist = s.bounds(0).distance(pt) };
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const entry = stack[sp];
        if (entry.dist >= best) continue;
        try c.tick();
        const i = entry.id;
        const n = s.count(i);
        if (n == 0) {
            const tr = s.tree orelse continue;
            const first = tr.nodes[i].first;
            const d0 = s.bounds(first).distance(pt);
            const d1 = s.bounds(first + 1).distance(pt);
            // Push the farther child first so the nearer child tightens `best`
            // immediately and prunes distant subtrees on large wide meshes.
            if (d0 <= d1) {
                if (d1 < best) {
                    stack[sp] = .{ .id = first + 1, .dist = d1 };
                    sp += 1;
                }
                if (d0 < best) {
                    stack[sp] = .{ .id = first, .dist = d0 };
                    sp += 1;
                }
            } else {
                if (d0 < best) {
                    stack[sp] = .{ .id = first, .dist = d0 };
                    sp += 1;
                }
                if (d1 < best) {
                    stack[sp] = .{ .id = first + 1, .dist = d1 };
                    sp += 1;
                }
            }
            continue;
        }
        for (0..n) |k| {
            try c.tick();
            const ti = s.prim(i, k);
            if (!s.triClosed(ti)) continue;
            const face = s.tri(ti);
            const v = closestPoint(p, face) - p;
            const sq = dot(v, v);
            if (sq < best) {
                best = sq;
                best_face = face;
                best_ti = ti;
            }
        }
    }
    return .{ .dist = @sqrt(best), .face = best_face, .tri_idx = best_ti };
}
/// Distance along an in-plane unit ray `q + t * d` (`t > 0`) to exit `tr`.
/// Returns 0 if `q` lies outside `tr`.
noinline fn triRayExit(tr: Tri, q: V, d: V, n: V) f64 {
    var best = t.inf;
    for (0..3) |i| {
        const a = tr[i];
        const b = tr[(i + 1) % 3];
        const edge = b - a;
        const inward = cross(n, edge);
        const signed = dot(q - a, inward);
        if (signed < -eps) return 0;
        const rate = dot(d, inward);
        if (rate < -1e-12) {
            const dist = @max(0, signed) / (-rate);
            best = @min(best, dist);
        }
    }
    return if (std.math.isFinite(best)) best else 0;
}
pub const Hit = struct { depth: f64 = 0, contained: bool = false, box: Box = .{}, closest: Distance = .{} };
const Entry = struct {
    a: u32,
    b: u32,
    lb: f64,
    fn order(_: void, x: Entry, y: Entry) std.math.Order {
        return std.math.order(x.lb, y.lb);
    }
};
noinline fn boxOverlapDepth(local: Box, m_a: t.Transform, other_local: Box, relative: ?t.Transform) f64 {
    const m = relative orelse return t.inf;
    const remote = m.bounds(other_local);
    const widths: [3]f64 = @min(local.hi, remote.hi) - @max(local.lo, remote.lo);
    const cols = m_a.cols;
    const volume = @abs(m_a.determinant());
    var upper = t.inf;
    for (0..3) |i| {
        const n = cross(cols[(i + 1) % 3], cols[(i + 2) % 3]);
        upper = @min(upper, widths[i] * volume / @sqrt(dot(n, n)));
    }
    return upper;
}
noinline fn overlapDepth(a: Shape, b: Shape, relative: ?t.Transform) f64 {
    return boxOverlapDepth(a.mesh.bounds, a.m, b.mesh.bounds, relative);
}
pub noinline fn inspect(alloc: std.mem.Allocator, a_in: Shape, b_in: Shape, c: *t.Control) !Hit {
    if (a_in.mesh.indices.len < 3 or b_in.mesh.indices.len < 3) return .{};
    var a = a_in;
    var b = b_in;
    const identity_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    a.ray_dirs = shapeRayDirs(a.m);
    b.ray_dirs = shapeRayDirs(b.m);
    a.inv_m = a.m.relative(identity_m);
    b.inv_m = b.m.relative(identity_m);
    const ab = a.bounds(0);
    const bb = b.bounds(0);
    const overlap = Box{ .lo = @max(ab.lo, bb.lo), .hi = @min(ab.hi, bb.hi) };
    const a_from_b = a.m.relative(b.m);
    const b_from_a = b.m.relative(a.m);
    const closed_extent = @min(@reduce(.Min, overlap.hi - overlap.lo), overlapDepth(a, b, a_from_b), overlapDepth(b, a, b_from_a));
    const touches = @reduce(.Min, overlap.hi - overlap.lo) >= -eps;
    var hit = Hit{};
    hit.closest.sq = if (c.req.flags & 2 != 0) c.req.clearance_m * c.req.clearance_m else 0;
    const may_hard = touches;
    if (!may_hard and hit.closest.sq == 0) return hit;

    var local_comps_arena = std.heap.ArenaAllocator.init(alloc);
    defer local_comps_arena.deinit();
    var a_comps: Components = .{ .items = &.{}, .unique_verts = &.{}, .all_closed = false, .any_closed = false };
    var b_comps: Components = .{ .items = &.{}, .unique_verts = &.{}, .all_closed = false, .any_closed = false };
    var hard = false;
    var extent = closed_extent;
    if (may_hard) {
        a_comps = try a.resolveComponents(local_comps_arena.allocator(), alloc, c);
        b_comps = try b.resolveComponents(local_comps_arena.allocator(), alloc, c);
        a.comps = a_comps;
        b.comps = b_comps;
        if (a_comps.any_closed or b_comps.any_closed) {
            if (!a_comps.all_closed or !b_comps.all_closed) {
                var max_closed: f64 = 0;
                if (a_comps.any_closed) {
                    const acb = a.m.bounds(a_comps.closed_local_bounds);
                    max_closed = @max(max_closed, @reduce(.Min, acb.hi - acb.lo));
                }
                if (b_comps.any_closed) {
                    const bcb = b.m.bounds(b_comps.closed_local_bounds);
                    max_closed = @max(max_closed, @reduce(.Min, bcb.hi - bcb.lo));
                }
                extent = @max(closed_extent, max_closed);
            }
            hard = extent > eps and extent >= c.req.hard_tolerance_m;
        }
    }
    if (!hard and hit.closest.sq == 0) return hit;
    const solid_extent = if (a_comps.all_closed and b_comps.all_closed) closed_extent else extent;
    var a_crossed_stack: [64]bool = @splat(false);
    var b_crossed_stack: [64]bool = @splat(false);
    const a_crossed_heap: ?[]bool = if (hard and a_comps.items.len > a_crossed_stack.len) blk: {
        const s = try alloc.alloc(bool, a_comps.items.len);
        @memset(s, false);
        break :blk s;
    } else null;
    defer if (a_crossed_heap) |s| alloc.free(s);
    const b_crossed_heap: ?[]bool = if (hard and b_comps.items.len > b_crossed_stack.len) blk: {
        const s = try alloc.alloc(bool, b_comps.items.len);
        @memset(s, false);
        break :blk s;
    } else null;
    defer if (b_crossed_heap) |s| alloc.free(s);
    const a_crossed: []bool = if (hard) (a_crossed_heap orelse a_crossed_stack[0..a_comps.items.len]) else &.{};
    const b_crossed: []bool = if (hard) (b_crossed_heap orelse b_crossed_stack[0..b_comps.items.len]) else &.{};
    var cross_pairs: std.AutoHashMapUnmanaged(CrossPair, void) = .{};
    defer cross_pairs.deinit(alloc);
    var heap = std.PriorityQueue(Entry, void, Entry.order).initContext({});
    defer heap.deinit(alloc);
    try heap.push(alloc, .{ .a = 0, .b = 0, .lb = ab.distance(bb) });
    while (heap.pop()) |e| {
        try c.tick();
        if (e.lb > 0 and e.lb >= hit.closest.sq) break;
        const an = a.count(e.a);
        const bn = b.count(e.b);
        if (an == 0 or bn == 0) {
            const splitA = bn != 0 or (an == 0 and a.bounds(e.a).area() >= b.bounds(e.b).area());
            const first = if (splitA) a.tree.?.nodes[e.a].first else b.tree.?.nodes[e.b].first;
            for (0..2) |k| {
                const child = first + @as(u32, @intCast(k));
                const ai = if (splitA) child else e.a;
                const bi = if (splitA) e.b else child;
                const lb = a.bounds(ai).distance(b.bounds(bi));
                if (lb == 0 and hit.closest.sq == 0) {
                    const al = a.local(ai);
                    const bl = b.local(bi);
                    if (a_from_b) |m| if (al.distance(m.bounds(bl)) > eps * eps) continue;
                    if (b_from_a) |m| if (bl.distance(m.bounds(al)) > eps * eps) continue;
                }
                if (lb == 0 or lb < hit.closest.sq) try heap.push(alloc, .{ .a = ai, .b = bi, .lb = lb });
            }
            continue;
        }
        for (0..an) |ai| {
            const pa_idx = a.prim(e.a, ai);
            const ta = a.tri(pa_idx);
            const ta_closed = a.triClosed(pa_idx);
            for (0..bn) |bi| {
                try c.tick();
                const pb_idx = b.prim(e.b, bi);
                const tb = b.tri(pb_idx);
                const lb = Box.triangle(ta).distance(Box.triangle(tb));
                if (lb > 0 and lb >= hit.closest.sq) continue;
                if (c.req.flags & 2 != 0 and hit.closest.sq > 0) distance(ta, tb, &hit.closest);
                if (!hard or lb > 0) continue;
                const tb_closed = b.triClosed(pb_idx);
                if (!ta_closed and !tb_closed) continue;
                const seg = chord(ta, tb, true) orelse continue;
                const ca_comp = a_comps.componentOf(pa_idx);
                const cb_comp = b_comps.componentOf(pb_idx);
                a_crossed[ca_comp] = true;
                b_crossed[cb_comp] = true;
                try cross_pairs.put(alloc, .{ .a = ca_comp, .b = cb_comp }, {});
                const m = t.scale(seg[0] + seg[1], 0.5);
                if (c.req.flags & 32 == 0) {
                    if (tb_closed and b_comps.closed_count > 1) {
                        try recordContainingShells(alloc, b, m, cb_comp, ca_comp, false, &cross_pairs, c);
                    }
                    if (ta_closed and a_comps.closed_count > 1) {
                        try recordContainingShells(alloc, a, m, ca_comp, cb_comp, true, &cross_pairs, c);
                    }
                }
                if (ta_closed and tb_closed) {
                    const d = unit(-normal(ta) - normal(tb));
                    if (dot(d, d) == 0) continue;
                    // Confirm a point strictly inside both solids (never grazed)
                    // before measuring the inward chord.
                    const p = m + scale(d, eps * 8);
                    const pa = try ray(a, p, c);
                    if (!pa.inside or pa.grazed) continue;
                    const pb = try ray(b, p, c);
                    if (!pb.inside or pb.grazed) continue;
                    const ea = try rayExit(a, p, d, c);
                    if (!std.math.isFinite(ea.exit) or ea.grazed) continue;
                    const eb = try rayExit(b, p, d, c);
                    if (!std.math.isFinite(eb.exit) or eb.grazed) continue;
                    const exit = @min(ea.exit, eb.exit);
                    // A chord can run lengthwise down a very thin overlap, e.g.
                    // along the edge of a notch. Its length and the two boxes
                    // only bound the diameter of the ball at its midpoint.
                    // Both surfaces constrain the actual radius of that ball.
                    const length = exit + eps * 8;
                    const bound = @min(solid_extent, length);
                    if (bound <= eps) continue;
                    const center = m + scale(d, length * 0.5);
                    // Unsigned surfaceDistance is valid only when `center` is
                    // strictly inside both solids (not across a touching face or bend).
                    const ca = try ray(a, center, c);
                    if (!ca.inside or ca.grazed) continue;
                    const cb = try ray(b, center, c);
                    if (!cb.inside or cb.grazed) continue;
                    // Accumulate confirmed interior intersection segments
                    // independently of whether this segment raises `hit.depth`
                    // so `hit.box` and contact points do not depend on triangle order.
                    if (bound <= hit.depth) {
                        hit.box = hit.box.join(Box.point(seg[0])).join(Box.point(seg[1]));
                        continue;
                    }
                    const da = 2 * try surfaceDistance(a, center, c);
                    if (da <= eps) continue;
                    const db = 2 * try surfaceDistance(b, center, c);
                    if (db <= eps) continue;
                    const depth = @min(bound, da, db);
                    if (depth > eps) {
                        hit.depth = @max(hit.depth, depth);
                        hit.box = hit.box.join(Box.point(seg[0])).join(Box.point(seg[1]));
                    }
                } else if (ta_closed != tb_closed) {
                    // An open surface has no interior; test only whether the open
                    // triangle strictly pierces the interior of the closed solid.
                    const line = seg[1] - seg[0];
                    if (dot(line, line) <= 0) continue;
                    const open_tri = if (ta_closed) tb else ta;
                    const closed_tri = if (ta_closed) ta else tb;
                    const closed_s = if (ta_closed) a else b;
                    const n_open = normal(open_tri);
                    const n_closed = normal(closed_tri);
                    var dir_in = unit(cross(n_open, unit(line)));
                    if (dot(dir_in, -n_closed) < 0) dir_in = -dir_in;
                    if (dot(dir_in, -n_closed) <= 1e-6) continue;
                    const q = m + scale(dir_in, eps * 8);
                    const tri_exit = triRayExit(open_tri, q, dir_in, n_open);
                    if (tri_exit <= eps) continue;
                    const pq = try ray(closed_s, q, c);
                    if (!pq.inside or pq.grazed) continue;
                    const solid_exit = try rayExit(closed_s, q, dir_in, c);
                    const step_len = @min(tri_exit, solid_exit.exit);
                    if (!std.math.isFinite(step_len) or step_len <= eps) continue;
                    const center = q + scale(dir_in, step_len * 0.5);
                    const cc = try ray(closed_s, center, c);
                    if (!cc.inside or cc.grazed) continue;
                    const depth = @min(extent, try surfaceDistance(closed_s, center, c));
                    if (depth > eps) {
                        hit.depth = @max(hit.depth, depth);
                        hit.box = hit.box.join(Box.point(seg[0])).join(Box.point(seg[1]));
                    }
                }
            }
        }
    }
    if (hard) {
        const check_containment = c.req.flags & 32 != 0;
        var stamp_stack: [64]u32 = @splat(0);
        const max_other_comps = @max(a_comps.items.len, b_comps.items.len);
        const stamp_heap: ?[]u32 = if (!check_containment and max_other_comps > stamp_stack.len) blk: {
            const buf = try alloc.alloc(u32, max_other_comps);
            @memset(buf, 0);
            break :blk buf;
        } else null;
        defer if (stamp_heap) |buf| alloc.free(buf);
        var current_stamp: u32 = 0;

        // Build O(E) per-component adjacency CSR from `cross_pairs` when containment
        // is disabled so multi-component meshes never scan `cross_pairs` quadratically.
        const Adj = struct {
            offsets: []u32 = &.{},
            neighbors: []u32 = &.{},
            fn deinit(self: @This(), al: std.mem.Allocator) void {
                if (self.offsets.len != 0) al.free(self.offsets);
                if (self.neighbors.len != 0) al.free(self.neighbors);
            }
        };
        var a_adj: Adj = .{};
        defer a_adj.deinit(alloc);
        var b_adj: Adj = .{};
        defer b_adj.deinit(alloc);
        if (!check_containment and cross_pairs.count() > 0) {
            const e_count = cross_pairs.count();
            a_adj.offsets = try alloc.alloc(u32, a_comps.items.len + 1);
            @memset(a_adj.offsets, 0);
            b_adj.offsets = try alloc.alloc(u32, b_comps.items.len + 1);
            @memset(b_adj.offsets, 0);
            var it1 = cross_pairs.keyIterator();
            while (it1.next()) |pair| {
                try c.tick();
                a_adj.offsets[pair.a + 1] += 1;
                b_adj.offsets[pair.b + 1] += 1;
            }
            for (0..a_comps.items.len) |i| a_adj.offsets[i + 1] += a_adj.offsets[i];
            for (0..b_comps.items.len) |i| b_adj.offsets[i + 1] += b_adj.offsets[i];
            a_adj.neighbors = try alloc.alloc(u32, e_count);
            b_adj.neighbors = try alloc.alloc(u32, e_count);
            const a_cur = try alloc.dupe(u32, a_adj.offsets[0..a_comps.items.len]);
            defer alloc.free(a_cur);
            const b_cur = try alloc.dupe(u32, b_adj.offsets[0..b_comps.items.len]);
            defer alloc.free(b_cur);
            var it2 = cross_pairs.keyIterator();
            while (it2.next()) |pair| {
                try c.tick();
                a_adj.neighbors[a_cur[pair.a]] = pair.b;
                a_cur[pair.a] += 1;
                b_adj.neighbors[b_cur[pair.b]] = pair.a;
                b_cur[pair.b] += 1;
            }
        }

        for (
            [2]Shape{ a, b },
            [2]Components{ a_comps, b_comps },
            [2][]const bool{ a_crossed, b_crossed },
            [2]Adj{ a_adj, b_adj },
            [2]Shape{ b, a },
            [2]Components{ b_comps, a_comps },
            [2]?t.Transform{ a_from_b, b_from_a },
            [2]?t.Transform{ b_from_a, a_from_b },
        ) |s, s_comps, s_crossed, s_adj, other_base, other_comps, s_from_other, other_from_s| {
            if (!other_comps.any_closed or s_comps.items.len == 0) continue;
            const ob_all = other_base.m.bounds(other_comps.closed_local_bounds);
            const other_local_closed = other_comps.closed_local_bounds;
            const other_min_dim_all = @reduce(.Min, ob_all.hi - ob_all.lo);
            var inside_uncrossed_comps: usize = 0;
            var any_crossed_comp = false;
            for (s_comps.items, 0..) |comp, cid| {
                try c.tick();
                const comp_crossed = s_crossed[cid];
                if (comp_crossed) any_crossed_comp = true;
                if (!comp_crossed and !check_containment) continue;
                var other = other_base;
                const ob = ob_all;
                var other_local = other_local_closed;
                var other_min_dim = other_min_dim_all;
                // When containment is disabled, rays stay unmasked over ALL
                // closed shells (preserving exact odd-even parity for nested
                // cavities and overlapping siblings without quadratic parity
                // groups), while `allowed_stamps` restricts accepted witnesses
                // to directly crossed shells and their strict AABB enclosers.
                if (!check_containment) {
                    if (s_adj.offsets.len == 0) continue;
                    const start = s_adj.offsets[cid];
                    const end = s_adj.offsets[cid + 1];
                    const stamps = (stamp_heap orelse stamp_stack[0..other_comps.items.len])[0..other_comps.items.len];
                    current_stamp +%= 1;
                    if (current_stamp == 0) {
                        @memset(stamps, 0);
                        current_stamp = 1;
                    }
                    var any_active = false;
                    var active_local_bounds = Box{};
                    for (s_adj.neighbors[start..end]) |o_id| {
                        try c.tick();
                        if (!other_comps.items[o_id].closed or stamps[o_id] == current_stamp) continue;
                        any_active = true;
                        stamps[o_id] = current_stamp;
                        active_local_bounds = active_local_bounds.join(other_comps.items[o_id].bounds);
                    }
                    if (!any_active) continue;
                    other.allowed_stamps = stamps;
                    other.allowed_stamp = current_stamp;
                    other_local = active_local_bounds;
                    const active_ob = other.m.bounds(active_local_bounds);
                    other_min_dim = @reduce(.Min, active_ob.hi - active_ob.lo);
                }

                const cb = s.m.bounds(comp.bounds);
                if (ob.distance(cb) > 0) continue;

                if (!comp.closed) {
                    // Open components have no volumetric thickness of their own.
                    // Maximize interior surface distance via exact Jensen 2D LP
                    // cutting planes + longest-edge branch-and-bound so depth is
                    // tessellation-independent and exact on peaks and ridges.
                    const max_depth = try maxOpenComponentDepth(alloc, s, s_comps, comp, other, ob, 0.5 * other_min_dim, &hit.box, c);
                    if (max_depth > eps) {
                        if (!comp_crossed) inside_uncrossed_comps += 1;
                        hit.depth = @max(hit.depth, @min(max_depth, 0.5 * other_min_dim));
                    }
                    continue;
                }

                if (comp_crossed) {
                    const ob_cap = other.m.bounds(other_local);
                    const comp_overlap = Box{ .lo = @max(cb.lo, ob_cap.lo), .hi = @min(cb.hi, ob_cap.hi) };
                    const cap_depth = @min(
                        @reduce(.Min, comp_overlap.hi - comp_overlap.lo),
                        boxOverlapDepth(comp.bounds, s.m, other_local, s_from_other),
                        boxOverlapDepth(other_local, other.m, comp.bounds, other_from_s),
                        other_min_dim,
                    );
                    for (s_comps.unique_verts[comp.first_vert..][0..comp.vert_count]) |lv| {
                        try c.tick();
                        const w = s.m.apply(lv);
                        if (!ob.contains(Box.point(w))) continue;
                        const pr = try ray(other, w, c);
                        if (!pr.inside or pr.grazed) continue;
                        const sd = try surfaceDistanceWithFace(other, w, c);
                        if (!other.pointAllowed(pr.allowed_odd, sd.tri_idx)) continue;
                        if (sd.dist <= eps) continue;
                        hit.depth = @max(hit.depth, @min(sd.dist, cap_depth));
                        hit.box = hit.box.join(Box.point(w));
                    }
                    continue;
                }

                // Uncrossed closed component: test containment inside `other`'s closed shells.
                const v = s.m.apply(comp.sample);
                var depth: f64 = 0;
                if (ob.contains(Box.point(v))) {
                    const probe = try ray(other, v, c);
                    if (probe.inside and !probe.grazed) {
                        depth = try surfaceDistance(other, v, c);
                    }
                    if (depth <= eps and (probe.inside or probe.grazed)) {
                        depth = 0;
                        for (s_comps.unique_verts[comp.first_vert..][0..comp.vert_count]) |lv| {
                            try c.tick();
                            const w = s.m.apply(lv);
                            if (!ob.contains(Box.point(w))) continue;
                            const pr = try ray(other, w, c);
                            if (!pr.inside or pr.grazed) continue;
                            const d = try surfaceDistance(other, w, c);
                            if (d > eps) {
                                depth = d;
                                break;
                            }
                        }
                    }
                } else {
                    for (s_comps.unique_verts[comp.first_vert..][0..comp.vert_count]) |lv| {
                        try c.tick();
                        const w = s.m.apply(lv);
                        if (!ob.contains(Box.point(w))) continue;
                        const pr = try ray(other, w, c);
                        if (!pr.inside or pr.grazed) continue;
                        const d = try surfaceDistance(other, w, c);
                        if (d > eps) {
                            depth = d;
                            break;
                        }
                    }
                }
                if (depth <= eps) continue;
                inside_uncrossed_comps += 1;
                const comp_overlap = Box{ .lo = @max(cb.lo, ob.lo), .hi = @min(cb.hi, ob.hi) };
                const comp_extent = @min(
                    @reduce(.Min, comp_overlap.hi - comp_overlap.lo),
                    boxOverlapDepth(comp.bounds, s.m, other_local_closed, s_from_other),
                    boxOverlapDepth(other_local_closed, other.m, comp.bounds, other_from_s),
                    other_min_dim,
                );
                if (s_comps.items.len == 1 and ob.contains(cb)) {
                    hit.contained = true;
                    hit.depth = comp_extent;
                    hit.box = cb;
                    return hit;
                }
                if (ob.contains(cb)) {
                    hit.depth = @max(hit.depth, comp_extent);
                    hit.box = hit.box.join(cb);
                    continue;
                }
                var max_depth = depth;
                for (s_comps.unique_verts[comp.first_vert..][0..comp.vert_count]) |lv| {
                    try c.tick();
                    const w = s.m.apply(lv);
                    if (!ob.contains(Box.point(w))) continue;
                    const pr = try ray(other, w, c);
                    if (!pr.inside or pr.grazed) continue;
                    const d = try surfaceDistance(other, w, c);
                    if (d > eps) {
                        max_depth = @max(max_depth, d);
                        hit.box = hit.box.join(Box.point(w));
                    }
                }
                hit.depth = @max(hit.depth, @min(max_depth, comp_extent));
            }
            if (!any_crossed_comp and check_containment and inside_uncrossed_comps == s_comps.items.len and ob_all.contains(s.bounds(0)) and hit.depth > eps) {
                hit.contained = true;
                hit.box = s.bounds(0);
                return hit;
            }
        }
    }
    return hit;
}

/// Split triangle `tr` by a 3D plane `(plane_pt, plane_n)` into 1..3 child
/// triangles whenever `tr` strictly straddles the plane (`sd > eps` and `sd < -eps`).
/// Returns the number of child triangles written to `out` (0 if `tr` does not straddle).
fn splitTriByPlane(tr: Tri, plane_pt: V, plane_n: V, out: *[3]Tri, cut_pts: *[2]V) usize {
    var sd: [3]f64 = undefined;
    var pos: u8 = 0;
    var neg: u8 = 0;
    inline for (0..3) |k| {
        sd[k] = dot(tr[k] - plane_pt, plane_n);
        if (sd[k] > eps) pos += 1 else if (sd[k] < -eps) neg += 1;
    }
    if (pos == 0 or neg == 0) return 0;
    // Case 1: one vertex lies on the plane (`|sd| <= eps`), other two on opposite sides.
    inline for (0..3) |k| {
        if (@abs(sd[k]) <= eps) {
            const a = tr[(k + 1) % 3];
            const b = tr[(k + 2) % 3];
            const da = sd[(k + 1) % 3];
            const db = sd[(k + 2) % 3];
            const frac = clamp(da / (da - db));
            const m = a + scale(b - a, frac);
            out[0] = .{ tr[k], a, m };
            out[1] = .{ tr[k], m, b };
            cut_pts[0] = m;
            cut_pts[1] = m;
            return 2;
        }
    }
    // Case 2: one lone vertex on one side, two on the other side -> 1 + 2 = 3 triangles.
    var lone: usize = 0;
    if (pos == 1) {
        if (sd[1] > eps) lone = 1 else if (sd[2] > eps) lone = 2;
    } else {
        if (sd[1] < -eps) lone = 1 else if (sd[2] < -eps) lone = 2;
    }
    const k1 = (lone + 1) % 3;
    const k2 = (lone + 2) % 3;
    const f1 = clamp(sd[lone] / (sd[lone] - sd[k1]));
    const f2 = clamp(sd[lone] / (sd[lone] - sd[k2]));
    const p1 = tr[lone] + scale(tr[k1] - tr[lone], f1);
    const p2 = tr[lone] + scale(tr[k2] - tr[lone], f2);
    out[0] = .{ tr[lone], p1, p2 };
    out[1] = .{ p1, tr[k1], tr[k2] };
    out[2] = .{ p1, tr[k2], p2 };
    cut_pts[0] = p1;
    cut_pts[1] = p2;
    return 3;
}

fn posKeyLess(a: PosKey, b: PosKey) bool {
    if (a[0] != b[0]) return a[0] < b[0];
    if (a[1] != b[1]) return a[1] < b[1];
    return a[2] < b[2];
}

fn meshPosKey(mesh: t.Mesh, vert_idx: u32) PosKey {
    const base = @as(usize, vert_idx) * mesh.stride;
    return posKey(.{ mesh.vertices[base], mesh.vertices[base + 1], mesh.vertices[base + 2] });
}

/// Topological coplanar-union coverage & boundary-edge splitter.
/// Uses exact mesh-vertex directed edge cancellation (oriented CCW in `tr`'s
/// plane) so ANY subdivided coplanar flush face (even 64×64 rotated grids)
/// cancels all interior diagonals to 0 and prunes `tr` at depth 0 with zero
/// polygon fragmentation. When an unpaired coplanar boundary edge enters the
/// open interior of `tr` (half-flush/half-outside or concave step), splits `tr`
/// along that boundary edge line and recurses.
noinline fn pruneOrSplitCoplanar(alloc: std.mem.Allocator, s: Shape, tr: Tri, out: *std.ArrayList(Tri), c: *t.Control, depth: u8) !void {
    const n_tr = normal(tr);
    if (dot(n_tr, n_tr) == 0) return;
    const tb_box = Box.triangle(tr);
    const pad = eps * 16;
    const query = Box{ .lo = tb_box.lo - @as(V, @splat(pad)), .hi = tb_box.hi + @as(V, @splat(pad)) };
    const orig = tr[0];
    const u_axis = unit(tr[1] - orig);
    const v_axis = cross(n_tr, u_axis);
    const center = scale(tr[0] + tr[1] + tr[2], 1.0 / 3.0);

    var edge_in: [3]V = undefined;
    inline for (0..3) |k| {
        edge_in[k] = cross(n_tr, unit(tr[(k + 1) % 3] - tr[k]));
    }

    const EdgeKey = [2]PosKey;
    const EdgeVal = struct { count: i32, a: V, b: V };
    var edges: std.AutoHashMapUnmanaged(EdgeKey, EdgeVal) = .{};
    defer edges.deinit(alloc);
    var any_coplanar = false;
    var center_covered = false;

    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const i = stack[sp];
        try c.tick();
        if (s.bounds(i).distance(query) > 0) continue;
        const n = s.count(i);
        if (n == 0) {
            const tree = s.tree orelse continue;
            const first = tree.nodes[i].first;
            stack[sp] = first;
            stack[sp + 1] = first + 1;
            sp += 2;
            continue;
        }
        for (0..n) |k| {
            try c.tick();
            const ti = s.prim(i, k);
            if (!s.triClosed(ti)) continue;
            const face = s.tri(ti);
            if (Box.triangle(face).distance(query) > 0) continue;
            var face_coplanar = true;
            inline for (0..3) |fv| {
                if (@abs(dot(face[fv] - orig, n_tr)) > pad) {
                    face_coplanar = false;
                    break;
                }
            }
            if (!face_coplanar) continue;
            any_coplanar = true;
            // O(1) fast path: single face covers all three vertices of `tr`.
            var all_on = true;
            inline for (0..3) |v_idx| {
                const df = closestPoint(tr[v_idx], face) - tr[v_idx];
                if (dot(df, df) > pad * pad) {
                    all_on = false;
                    break;
                }
            }
            if (all_on) return;

            if (!center_covered) {
                const dc = closestPoint(center, face) - center;
                if (dot(dc, dc) <= pad * pad) center_covered = true;
            }

            // Read raw vertex keys matching `Shape.tri(ti)` order (respecting `s.flipped`).
            const base = @as(usize, ti) * 3;
            var fkeys = [3]PosKey{
                meshPosKey(s.mesh, s.mesh.indices[base + 0]),
                meshPosKey(s.mesh, s.mesh.indices[base + 1]),
                meshPosKey(s.mesh, s.mesh.indices[base + 2]),
            };
            var fpts = face;
            if (s.flipped) std.mem.swap(PosKey, &fkeys[1], &fkeys[2]);
            var f2: [3][2]f64 = undefined;
            inline for (0..3) |fv| {
                const df = fpts[fv] - orig;
                f2[fv] = .{ dot(df, u_axis), dot(df, v_axis) };
            }
            const f_area2 = (f2[1][0] - f2[0][0]) * (f2[2][1] - f2[0][1]) - (f2[1][1] - f2[0][1]) * (f2[2][0] - f2[0][0]);
            if (@abs(f_area2) <= pad * pad) continue;
            if (f_area2 < 0) {
                std.mem.swap(PosKey, &fkeys[1], &fkeys[2]);
                std.mem.swap(V, &fpts[1], &fpts[2]);
            }
            for (0..3) |ei| {
                const ka = fkeys[ei];
                const kb = fkeys[(ei + 1) % 3];
                if (std.meta.eql(ka, kb)) continue;
                const fwd = posKeyLess(ka, kb);
                const ekey: EdgeKey = if (fwd) .{ ka, kb } else .{ kb, ka };
                const delta: i32 = if (fwd) 1 else -1;
                const gop = try edges.getOrPut(alloc, ekey);
                if (gop.found_existing) {
                    gop.value_ptr.count += delta;
                } else {
                    gop.value_ptr.* = .{ .count = delta, .a = fpts[ei], .b = fpts[(ei + 1) % 3] };
                }
            }
        }
    }

    if (!any_coplanar) {
        try out.append(alloc, tr);
        return;
    }

    // Check whether any surviving unpaired boundary edge intersects the open interior of `tr`.
    var split_a: V = undefined;
    var split_b: V = undefined;
    var has_split = false;
    var it = edges.valueIterator();
    while (it.next()) |ev| {
        if (ev.count == 0) continue;
        // Clip segment [ev.a, ev.b] against the 3 inward half-planes of `tr` in `tr`'s plane.
        var t0: f64 = 0;
        var t1: f64 = 1;
        const dseg = ev.b - ev.a;
        var inside_seg = true;
        inline for (0..3) |ek| {
            const p_val = dot(ev.a - tr[ek], edge_in[ek]);
            const d_val = dot(dseg, edge_in[ek]);
            if (@abs(d_val) <= 1e-15) {
                if (p_val < -eps) {
                    inside_seg = false;
                    break;
                }
            } else if (d_val > 0) {
                t0 = @max(t0, (-eps - p_val) / d_val);
            } else {
                t1 = @min(t1, (-eps - p_val) / d_val);
            }
        }
        if (!inside_seg or t1 < t0) continue;
        const lo = ev.a + scale(dseg, t0);
        const hi = ev.a + scale(dseg, t1);
        var on_single_edge = false;
        inline for (0..3) |ek| {
            if (@abs(dot(lo - tr[ek], edge_in[ek])) <= pad and @abs(dot(hi - tr[ek], edge_in[ek])) <= pad) {
                on_single_edge = true;
                break;
            }
        }
        if (!on_single_edge) {
            split_a = ev.a;
            split_b = ev.b;
            has_split = true;
            break;
        }
    }

    if (!has_split) {
        // Connectedness theorem: no boundary edge of the coplanar union enters
        // int(tr). If `center` is covered, all of `tr` is covered -> prune!
        if (center_covered) return;
        try out.append(alloc, tr);
        return;
    }

    if (depth < 6) {
        const line_n = cross(n_tr, unit(split_b - split_a));
        if (dot(line_n, line_n) > 0) {
            var kids: [3]Tri = undefined;
            var cuts: [2]V = undefined;
            const n_kids = splitTriByPlane(tr, split_a, line_n, &kids, &cuts);
            if (n_kids > 0) {
                for (kids[0..n_kids]) |kid| {
                    try pruneOrSplitCoplanar(alloc, s, kid, out, c, depth + 1);
                }
                return;
            }
        }
    }
    try out.append(alloc, tr);
}

/// Exact topological exterior-pruning predicate: returns a closed boundary face
/// of `s` intersecting the open interior of `tr`, or `null` if none exists.
/// When `center(tr)` is strictly outside `s` and this returns `null`, convexity
/// of `tr` guarantees `tr` contains zero strictly interior points of `s`.
noinline fn findInteriorBoundaryHit(s: Shape, tr: Tri, c: *t.Control) !?Tri {
    const n_tr = normal(tr);
    if (dot(n_tr, n_tr) == 0) return null;
    var edge_in: [3]V = undefined;
    inline for (0..3) |k| {
        edge_in[k] = cross(n_tr, unit(tr[(k + 1) % 3] - tr[k]));
    }
    const tb_box = Box.triangle(tr);
    const pad = eps * 16;
    const query = Box{ .lo = tb_box.lo - @as(V, @splat(pad)), .hi = tb_box.hi + @as(V, @splat(pad)) };
    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const i = stack[sp];
        try c.tick();
        if (s.bounds(i).distance(query) > 0) continue;
        const n = s.count(i);
        if (n == 0) {
            const tree = s.tree orelse continue;
            const first = tree.nodes[i].first;
            stack[sp] = first;
            stack[sp + 1] = first + 1;
            sp += 2;
            continue;
        }
        for (0..n) |k| {
            try c.tick();
            const ti = s.prim(i, k);
            if (!s.triClosed(ti)) continue;
            const face = s.tri(ti);
            if (Box.triangle(face).distance(query) > 0) continue;
            const n_f = normal(face);
            const axis = cross(n_tr, n_f);
            if (dot(axis, axis) <= 1e-24) {
                if (@abs(dot(face[0] - tr[0], n_tr)) <= pad) {
                    if (coplanar(tr, face, n_tr) != null or coplanar(tr, .{ face[0], face[2], face[1] }, n_tr) != null) return face;
                }
                continue;
            }
            const d = unit(axis);
            const ac = cut(tr, face[0], n_f, d, eps) orelse continue;
            const bc = cut(face, tr[0], n_tr, d, eps) orelse continue;
            const lo = if (dot(ac[0] - bc[0], d) > 0) ac[0] else bc[0];
            const hi = if (dot(ac[1] - bc[1], d) < 0) ac[1] else bc[1];
            if (dot(hi - lo, d) < -eps) continue;
            var on_single_edge = false;
            inline for (0..3) |ek| {
                if (@abs(dot(lo - tr[ek], edge_in[ek])) <= eps and @abs(dot(hi - tr[ek], edge_in[ek])) <= eps) {
                    on_single_edge = true;
                    break;
                }
            }
            if (!on_single_edge) return face;
        }
    }
    return null;
}

/// Returns true iff the projected triangle `tr_proj` (either a 2D triangle or a
/// degenerate 1D segment / 0D point) lying in plane `(plane_pt, plane_n)` is
/// completely covered by coplanar closed boundary faces of `s`. Uses exact
/// mesh-vertex `posKey` directed-edge cancellation so arbitrarily subdivided
/// planar faces (e.g. 64×64 grids) prove exact linear plane bounds in O(cells).
noinline fn isCoplanarCovered(alloc: std.mem.Allocator, s: Shape, tr_proj: Tri, plane_pt: V, plane_n: V, c: *t.Control) !bool {
    const pad = eps * 16;
    const tb_box = Box.triangle(tr_proj);
    const query = Box{ .lo = tb_box.lo - @as(V, @splat(pad)), .hi = tb_box.hi + @as(V, @splat(pad)) };
    const n_p = normal(tr_proj);
    const is_2d = dot(n_p, n_p) > 0 and @abs(dot(n_p, plane_n)) > 1.0 - 1e-6;

    // For 1D/0D degenerate projections, find the extreme segment endpoints [seg_a, seg_b].
    var seg_a = tr_proj[0];
    var seg_b = tr_proj[0];
    var seg_len_sq: f64 = 0;
    if (!is_2d) {
        const pairs = [3][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } };
        for (pairs) |pr| {
            const d = tr_proj[pr[1]] - tr_proj[pr[0]];
            const sq = dot(d, d);
            if (sq > seg_len_sq) {
                seg_len_sq = sq;
                seg_a = tr_proj[pr[0]];
                seg_b = tr_proj[pr[1]];
            }
        }
    }
    const is_point = !is_2d and seg_len_sq <= pad * pad;
    const probe_pt = if (is_2d) scale(tr_proj[0] + tr_proj[1] + tr_proj[2], 1.0 / 3.0) else scale(seg_a + seg_b, 0.5);

    const n_use = if (is_2d) n_p else plane_n;
    const u_axis = if (is_2d) unit(tr_proj[1] - tr_proj[0]) else if (!is_point) unit(seg_b - seg_a) else blk: {
        const ref: V = if (@abs(n_use[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        break :blk unit(cross(n_use, ref));
    };
    const v_axis = cross(n_use, u_axis);
    var edge_in: [3]V = undefined;
    if (is_2d) {
        inline for (0..3) |k| {
            edge_in[k] = cross(n_p, unit(tr_proj[(k + 1) % 3] - tr_proj[k]));
        }
    }

    const EdgeKey = [2]PosKey;
    const EdgeVal = struct { count: i32, a: V, b: V };
    var edges: std.AutoHashMapUnmanaged(EdgeKey, EdgeVal) = .{};
    defer edges.deinit(alloc);
    var probe_covered = false;

    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const i = stack[sp];
        try c.tick();
        if (s.bounds(i).distance(query) > 0) continue;
        const n = s.count(i);
        if (n == 0) {
            const tree = s.tree orelse continue;
            const first = tree.nodes[i].first;
            stack[sp] = first;
            stack[sp + 1] = first + 1;
            sp += 2;
            continue;
        }
        for (0..n) |k| {
            try c.tick();
            const ti = s.prim(i, k);
            if (!s.triClosed(ti)) continue;
            const face = s.tri(ti);
            if (Box.triangle(face).distance(query) > 0) continue;
            var face_coplanar = true;
            inline for (0..3) |fv| {
                if (@abs(dot(face[fv] - plane_pt, plane_n)) > pad) {
                    face_coplanar = false;
                    break;
                }
            }
            if (!face_coplanar) continue;

            // O(1) fast path when a single coplanar face covers all vertices of `tr_proj`.
            var all_on = true;
            inline for (0..3) |v_idx| {
                const df = closestPoint(tr_proj[v_idx], face) - tr_proj[v_idx];
                if (dot(df, df) > pad * pad) {
                    all_on = false;
                    break;
                }
            }
            if (all_on) return true;
            if (is_point) continue;

            if (!probe_covered) {
                const dc = closestPoint(probe_pt, face) - probe_pt;
                if (dot(dc, dc) <= pad * pad) probe_covered = true;
            }

            const base = @as(usize, ti) * 3;
            var fkeys = [3]PosKey{
                meshPosKey(s.mesh, s.mesh.indices[base + 0]),
                meshPosKey(s.mesh, s.mesh.indices[base + 1]),
                meshPosKey(s.mesh, s.mesh.indices[base + 2]),
            };
            var fpts = face;
            if (s.flipped) std.mem.swap(PosKey, &fkeys[1], &fkeys[2]);
            var f2: [3][2]f64 = undefined;
            inline for (0..3) |fv| {
                const df = fpts[fv] - plane_pt;
                f2[fv] = .{ dot(df, u_axis), dot(df, v_axis) };
            }
            const f_area2 = (f2[1][0] - f2[0][0]) * (f2[2][1] - f2[0][1]) - (f2[1][1] - f2[0][1]) * (f2[2][0] - f2[0][0]);
            if (@abs(f_area2) <= pad * pad) continue;
            if (f_area2 < 0) {
                std.mem.swap(PosKey, &fkeys[1], &fkeys[2]);
                std.mem.swap(V, &fpts[1], &fpts[2]);
            }
            for (0..3) |ei| {
                const ka = fkeys[ei];
                const kb = fkeys[(ei + 1) % 3];
                if (std.meta.eql(ka, kb)) continue;
                const fwd = posKeyLess(ka, kb);
                const ekey: EdgeKey = if (fwd) .{ ka, kb } else .{ kb, ka };
                const delta: i32 = if (fwd) 1 else -1;
                const gop = try edges.getOrPut(alloc, ekey);
                if (gop.found_existing) {
                    gop.value_ptr.count += delta;
                } else {
                    gop.value_ptr.* = .{ .count = delta, .a = fpts[ei], .b = fpts[(ei + 1) % 3] };
                }
            }
        }
    }
    if (!probe_covered) return false;

    const seg_len = if (!is_2d and !is_point) @sqrt(seg_len_sq) else 0;
    var it = edges.valueIterator();
    while (it.next()) |ev| {
        if (ev.count == 0) continue;
        if (is_2d) {
            var t0: f64 = 0;
            var t1: f64 = 1;
            const dseg = ev.b - ev.a;
            var inside_seg = true;
            inline for (0..3) |ek| {
                const p_val = dot(ev.a - tr_proj[ek], edge_in[ek]);
                const d_val = dot(dseg, edge_in[ek]);
                if (@abs(d_val) <= 1e-15) {
                    if (p_val < -eps) {
                        inside_seg = false;
                        break;
                    }
                } else if (d_val > 0) {
                    t0 = @max(t0, (-eps - p_val) / d_val);
                } else {
                    t1 = @min(t1, (-eps - p_val) / d_val);
                }
            }
            if (!inside_seg or t1 < t0) continue;
            const lo = ev.a + scale(dseg, t0);
            const hi = ev.a + scale(dseg, t1);
            var on_single_edge = false;
            inline for (0..3) |ek| {
                if (@abs(dot(lo - tr_proj[ek], edge_in[ek])) <= pad and @abs(dot(hi - tr_proj[ek], edge_in[ek])) <= pad) {
                    on_single_edge = true;
                    break;
                }
            }
            if (!on_single_edge) return false;
        } else {
            // 1D open segment (seg_a, seg_b): reject if any surviving boundary edge
            // crosses or terminates strictly inside the open segment.
            const au = dot(ev.a - seg_a, u_axis);
            const av = dot(ev.a - seg_a, v_axis);
            const bu = dot(ev.b - seg_a, u_axis);
            const bv = dot(ev.b - seg_a, v_axis);
            if (@abs(av) <= pad and au > pad and au < seg_len - pad) return false;
            if (@abs(bv) <= pad and bu > pad and bu < seg_len - pad) return false;
            if ((av < -pad and bv > pad) or (av > pad and bv < -pad)) {
                const frac = av / (av - bv);
                const u_cross = au + (bu - au) * frac;
                if (u_cross > pad and u_cross < seg_len - pad) return false;
            }
        }
    }
    return true;
}

const BoundConstraint = struct {
    face: Tri,
    tri_idx: u32,
    plane_n: V,
    plane_d: f64,
    plane_n128: [3]f128,
    plane_d128: f128,
    plane_valid: bool,
};

fn sqrt128(x: f128) f128 {
    if (x <= 0) return 0;
    var r: f128 = @as(f128, @sqrt(@as(f64, @floatCast(x))));
    if (r == 0) return 0;
    r = 0.5 * (r + x / r);
    r = 0.5 * (r + x / r);
    return r;
}

fn facePlane128(face: Tri, ref_pt: V) struct { n: [3]f128, d: f128, ok: bool } {
    const f0: [3]f64 = face[0];
    const f1: [3]f64 = face[1];
    const f2: [3]f64 = face[2];
    const p0 = [3]f128{ @as(f128, f0[0]), @as(f128, f0[1]), @as(f128, f0[2]) };
    const e1 = [3]f128{ @as(f128, f1[0]) - p0[0], @as(f128, f1[1]) - p0[1], @as(f128, f1[2]) - p0[2] };
    const e2 = [3]f128{ @as(f128, f2[0]) - p0[0], @as(f128, f2[1]) - p0[1], @as(f128, f2[2]) - p0[2] };
    var n = [3]f128{
        e1[1] * e2[2] - e1[2] * e2[1],
        e1[2] * e2[0] - e1[0] * e2[2],
        e1[0] * e2[1] - e1[1] * e2[0],
    };
    const l2 = n[0] * n[0] + n[1] * n[1] + n[2] * n[2];
    if (l2 <= 0) return .{ .n = .{ 0, 0, 0 }, .d = 0, .ok = false };
    const inv = @as(f128, 1.0) / sqrt128(l2);
    n[0] *= inv;
    n[1] *= inv;
    n[2] *= inv;
    const rp: [3]f64 = ref_pt;
    const orient = (@as(f128, rp[0]) - p0[0]) * n[0] + (@as(f128, rp[1]) - p0[1]) * n[1] + (@as(f128, rp[2]) - p0[2]) * n[2];
    if (orient < 0) {
        n[0] = -n[0];
        n[1] = -n[1];
        n[2] = -n[2];
    }
    const d = p0[0] * n[0] + p0[1] * n[1] + p0[2] * n[2];
    return .{ .n = n, .d = d, .ok = true };
}

fn exactPointTriDist(p: V, face: Tri) f64 {
    const fp = facePlane128(face, p);
    const pp: [3]f64 = p;
    const p128 = [3]f128{ @as(f128, pp[0]), @as(f128, pp[1]), @as(f128, pp[2]) };
    if (fp.ok) {
        const sd = p128[0] * fp.n[0] + p128[1] * fp.n[1] + p128[2] * fp.n[2] - fp.d;
        const q = [3]f128{ p128[0] - fp.n[0] * sd, p128[1] - fp.n[1] * sd, p128[2] - fp.n[2] * sd };
        // Check if orthogonal projection `q` lies inside `face` using f128 edge signs.
        var fv: [3][3]f128 = undefined;
        inline for (0..3) |k| {
            const fk: [3]f64 = face[k];
            fv[k] = .{ @as(f128, fk[0]), @as(f128, fk[1]), @as(f128, fk[2]) };
        }
        const e1 = [3]f128{ fv[1][0] - fv[0][0], fv[1][1] - fv[0][1], fv[1][2] - fv[0][2] };
        const e2 = [3]f128{ fv[2][0] - fv[0][0], fv[2][1] - fv[0][1], fv[2][2] - fv[0][2] };
        const fn_raw = [3]f128{ e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0] };
        var inside = true;
        inline for (0..3) |k| {
            const a = fv[k];
            const b = fv[(k + 1) % 3];
            const ab = [3]f128{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
            const aq = [3]f128{ q[0] - a[0], q[1] - a[1], q[2] - a[2] };
            const cr = [3]f128{ ab[1] * aq[2] - ab[2] * aq[1], ab[2] * aq[0] - ab[0] * aq[2], ab[0] * aq[1] - ab[1] * aq[0] };
            if (cr[0] * fn_raw[0] + cr[1] * fn_raw[1] + cr[2] * fn_raw[2] < 0) inside = false;
        }
        if (inside) return @floatCast(@abs(sd));
    }
    // Closest point on boundary edges in f128.
    var best_sq: f128 = 1e300;
    inline for (0..3) |k| {
        const fa: [3]f64 = face[k];
        const fb: [3]f64 = face[(k + 1) % 3];
        const a = [3]f128{ @as(f128, fa[0]), @as(f128, fa[1]), @as(f128, fa[2]) };
        const b = [3]f128{ @as(f128, fb[0]), @as(f128, fb[1]), @as(f128, fb[2]) };
        const ab = [3]f128{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
        const dd = ab[0] * ab[0] + ab[1] * ab[1] + ab[2] * ab[2];
        var frac: f128 = 0;
        if (dd > 0) {
            frac = ((p128[0] - a[0]) * ab[0] + (p128[1] - a[1]) * ab[1] + (p128[2] - a[2]) * ab[2]) / dd;
            frac = @min(@as(f128, 1), @max(@as(f128, 0), frac));
        }
        const dx = p128[0] - (a[0] + ab[0] * frac);
        const dy = p128[1] - (a[1] + ab[1] * frac);
        const dz = p128[2] - (a[2] + ab[2] * frac);
        const sq = dx * dx + dy * dy + dz * dz;
        if (sq < best_sq) best_sq = sq;
    }
    return @floatCast(sqrt128(best_sq));
}

const SupportPlane128 = struct { n: [3]f128, d: f128 };

/// Exact 3-variable f128 LP over `tr` maximizing min_i (p · n_i - d_i) for
/// tangent support planes (used by SLP to converge quadratically on curved
/// edge/vertex ridges like plane-vs-edge intersections).
noinline fn solveSupportLP128(tr: Tri, planes: []const SupportPlane128) V {
    const m = planes.len;
    var tr128: [3][3]f128 = undefined;
    inline for (0..3) |k| {
        const tk: [3]f64 = tr[k];
        tr128[k] = .{ @as(f128, tk[0]), @as(f128, tk[1]), @as(f128, tk[2]) };
    }
    var d: [8][3]f128 = undefined;
    for (0..m) |i| {
        inline for (0..3) |k| {
            d[i][k] = tr128[k][0] * planes[i].n[0] + tr128[k][1] * planes[i].n[1] + tr128[k][2] * planes[i].n[2] - planes[i].d;
        }
    }
    const e1 = [3]f128{ tr128[1][0] - tr128[0][0], tr128[1][1] - tr128[0][1], tr128[1][2] - tr128[0][2] };
    const e2 = [3]f128{ tr128[2][0] - tr128[0][0], tr128[2][1] - tr128[0][1], tr128[2][2] - tr128[0][2] };
    const n_tr128 = [3]f128{
        e1[1] * e2[2] - e1[2] * e2[1],
        e1[2] * e2[0] - e1[0] * e2[2],
        e1[0] * e2[1] - e1[1] * e2[0],
    };
    const rhs_tr128 = n_tr128[0] * tr128[0][0] + n_tr128[1] * tr128[0][1] + n_tr128[2] * tr128[0][2];

    var best_val: f128 = -1e300;
    var tie_p_sum = [3]f128{ 0, 0, 0 };
    var tie_count: f128 = 0;

    const consider = struct {
        fn run(l0: f128, l1: f128, l2: f128, p_opt: ?[3]f128, t128: *const [3][3]f128, d_mat: *const [8][3]f128, nf: usize, bv: *f128, ps: *[3]f128, tc: *f128) void {
            var val: f128 = 1e300;
            for (0..nf) |i| {
                const v = l0 * d_mat[i][0] + l1 * d_mat[i][1] + l2 * d_mat[i][2];
                if (v < val) val = v;
            }
            const p = p_opt orelse [3]f128{
                l0 * t128[0][0] + l1 * t128[1][0] + l2 * t128[2][0],
                l0 * t128[0][1] + l1 * t128[1][1] + l2 * t128[2][1],
                l0 * t128[0][2] + l1 * t128[1][2] + l2 * t128[2][2],
            };
            const tie_eps: f128 = 1e-13 * @max(@as(f128, 1e-12), @abs(bv.*));
            if (val > bv.* + tie_eps) {
                bv.* = val;
                ps.* = p;
                tc.* = 1;
            } else if (val >= bv.* - tie_eps) {
                if (val > bv.*) bv.* = val;
                ps[0] += p[0];
                ps[1] += p[1];
                ps[2] += p[2];
                tc.* += 1;
            }
        }
    }.run;

    consider(1, 0, 0, null, &tr128, &d, m, &best_val, &tie_p_sum, &tie_count);
    consider(0, 1, 0, null, &tr128, &d, m, &best_val, &tie_p_sum, &tie_count);
    consider(0, 0, 1, null, &tr128, &d, m, &best_val, &tie_p_sum, &tie_count);

    const edge_pairs = [3][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } };
    for (edge_pairs) |ep| {
        const ea = ep[0];
        const eb = ep[1];
        for (0..m) |i| {
            for (i + 1..m) |j| {
                const denom = (d[i][eb] - d[i][ea]) - (d[j][eb] - d[j][ea]);
                if (@abs(denom) <= 1e-30) continue;
                const frac = (d[j][ea] - d[i][ea]) / denom;
                if (frac > 0 and frac < 1) {
                    var lam = [3]f128{ 0, 0, 0 };
                    lam[ea] = 1.0 - frac;
                    lam[eb] = frac;
                    consider(lam[0], lam[1], lam[2], null, &tr128, &d, m, &best_val, &tie_p_sum, &tie_count);
                }
            }
        }
    }

    for (0..m) |i| {
        for (i + 1..m) |j| {
            const a1 = (d[i][1] - d[i][0]) - (d[j][1] - d[j][0]);
            const b1 = (d[i][2] - d[i][0]) - (d[j][2] - d[j][0]);
            const c1 = d[j][0] - d[i][0];
            for (j + 1..m) |k| {
                const a2 = (d[i][1] - d[i][0]) - (d[k][1] - d[k][0]);
                const b2 = (d[i][2] - d[i][0]) - (d[k][2] - d[k][0]);
                const c2 = d[k][0] - d[i][0];
                const det = a1 * b2 - a2 * b1;
                if (@abs(det) <= 1e-30) continue;
                var l1 = (c1 * b2 - c2 * b1) / det;
                var l2 = (a1 * c2 - a2 * c1) / det;
                var l0 = 1.0 - l1 - l2;
                if (l0 >= -1e-12 and l1 >= -1e-12 and l2 >= -1e-12) {
                    l0 = @max(@as(f128, 0), l0);
                    l1 = @max(@as(f128, 0), l1);
                    l2 = @max(@as(f128, 0), l2);
                    const s = l0 + l1 + l2;
                    if (s > 0) {
                        const nl0 = l0 / s;
                        const nl1 = l1 / s;
                        const nl2 = l2 / s;
                        var p_direct: ?[3]f128 = null;
                        const row0 = [3]f128{ planes[i].n[0] - planes[j].n[0], planes[i].n[1] - planes[j].n[1], planes[i].n[2] - planes[j].n[2] };
                        const row1 = [3]f128{ planes[i].n[0] - planes[k].n[0], planes[i].n[1] - planes[k].n[1], planes[i].n[2] - planes[k].n[2] };
                        const rhs = [3]f128{ planes[i].d - planes[j].d, planes[i].d - planes[k].d, rhs_tr128 };
                        if (solve3x3f128(.{ row0, row1, n_tr128 }, rhs)) |p3| {
                            const bx = nl0 * tr128[0][0] + nl1 * tr128[1][0] + nl2 * tr128[2][0];
                            const by = nl0 * tr128[0][1] + nl1 * tr128[1][1] + nl2 * tr128[2][1];
                            const bz = nl0 * tr128[0][2] + nl1 * tr128[1][2] + nl2 * tr128[2][2];
                            const dx = p3[0] - bx;
                            const dy = p3[1] - by;
                            const dz = p3[2] - bz;
                            if (dx * dx + dy * dy + dz * dz <= 1e-18) p_direct = p3;
                        }
                        consider(nl0, nl1, nl2, p_direct, &tr128, &d, m, &best_val, &tie_p_sum, &tie_count);
                    }
                }
            }
        }
    }

    const inv = if (tie_count > 0) @as(f128, 1.0) / tie_count else @as(f128, 1.0);
    return .{ @floatCast(tie_p_sum[0] * inv), @floatCast(tie_p_sum[1] * inv), @floatCast(tie_p_sum[2] * inv) };
}

fn solve3x3f128(a_in: [3][3]f128, rhs_in: [3]f128) ?[3]f128 {
    var m: [3][4]f128 = undefined;
    inline for (0..3) |r| {
        inline for (0..3) |col| m[r][col] = a_in[r][col];
        m[r][3] = rhs_in[r];
    }
    inline for (0..3) |col| {
        var piv: usize = col;
        var max_v = @abs(m[col][col]);
        var r: usize = col + 1;
        while (r < 3) : (r += 1) {
            const v = @abs(m[r][col]);
            if (v > max_v) {
                max_v = v;
                piv = r;
            }
        }
        if (max_v <= 1e-30) return null;
        if (piv != col) std.mem.swap([4]f128, &m[col], &m[piv]);
        r = col + 1;
        while (r < 3) : (r += 1) {
            const f = m[r][col] / m[col][col];
            var c_idx: usize = col;
            while (c_idx < 4) : (c_idx += 1) m[r][c_idx] -= f * m[col][c_idx];
        }
    }
    var x: [3]f128 = undefined;
    var r_idx: usize = 3;
    while (r_idx > 0) {
        r_idx -= 1;
        var sum = m[r_idx][3];
        var c_idx: usize = r_idx + 1;
        while (c_idx < 3) : (c_idx += 1) sum -= m[r_idx][c_idx] * x[c_idx];
        x[r_idx] = sum / m[r_idx][r_idx];
    }
    return x;
}

/// Exact 3-variable LP solver in `f128` for Jensen's convex linear upper bound
/// over `tr`, combining exact coplanar-covered plane distances (immune to face
/// tessellation on 4×4..64×64 grids) with finite-triangle distances. Also solves
/// direct 3D 3-plane intersections in `f128` so exact threshold peaks hit 0-ULP
/// accuracy across arbitrary dyadic/scaled triangles.
noinline fn solveJensenLP(tr: Tri, cons: []const BoundConstraint) struct { upper: f64, point: V, lam: [3]f64 } {
    const m = cons.len;
    var d: [8][3]f128 = undefined;
    var tr128: [3][3]f128 = undefined;
    inline for (0..3) |k| {
        const tk: [3]f64 = tr[k];
        tr128[k] = .{ @as(f128, tk[0]), @as(f128, tk[1]), @as(f128, tk[2]) };
    }
    for (0..m) |i| {
        if (cons[i].plane_valid) {
            const pn = cons[i].plane_n128;
            const pd = cons[i].plane_d128;
            inline for (0..3) |k| {
                const sd = tr128[k][0] * pn[0] + tr128[k][1] * pn[1] + tr128[k][2] * pn[2] - pd;
                d[i][k] = @abs(sd);
            }
        } else {
            inline for (0..3) |k| {
                const dv = closestPoint(tr[k], cons[i].face) - tr[k];
                d[i][k] = @as(f128, @sqrt(dot(dv, dv)));
            }
        }
    }

    // Triangle plane in f128 for direct 3-plane 3D solves.
    const e1 = [3]f128{ tr128[1][0] - tr128[0][0], tr128[1][1] - tr128[0][1], tr128[1][2] - tr128[0][2] };
    const e2 = [3]f128{ tr128[2][0] - tr128[0][0], tr128[2][1] - tr128[0][1], tr128[2][2] - tr128[0][2] };
    const n_tr128 = [3]f128{
        e1[1] * e2[2] - e1[2] * e2[1],
        e1[2] * e2[0] - e1[0] * e2[2],
        e1[0] * e2[1] - e1[1] * e2[0],
    };
    const rhs_tr128 = n_tr128[0] * tr128[0][0] + n_tr128[1] * tr128[0][1] + n_tr128[2] * tr128[0][2];

    var best_val: f128 = -1.0;
    var tie_p_sum = [3]f128{ 0, 0, 0 };
    var tie_l_sum = [3]f128{ 0, 0, 0 };
    var tie_count: f128 = 0;

    const consider = struct {
        fn run(l0: f128, l1: f128, l2: f128, p_opt: ?[3]f128, t128: *const [3][3]f128, d_mat: *const [8][3]f128, nf: usize, bv: *f128, ps: *[3]f128, ls: *[3]f128, tc: *f128) void {
            var val: f128 = 1e300;
            for (0..nf) |i| {
                const v = l0 * d_mat[i][0] + l1 * d_mat[i][1] + l2 * d_mat[i][2];
                if (v < val) val = v;
            }
            const p = p_opt orelse [3]f128{
                l0 * t128[0][0] + l1 * t128[1][0] + l2 * t128[2][0],
                l0 * t128[0][1] + l1 * t128[1][1] + l2 * t128[2][1],
                l0 * t128[0][2] + l1 * t128[1][2] + l2 * t128[2][2],
            };
            const tie_eps: f128 = 1e-13 * @max(@as(f128, 1e-12), bv.*);
            if (val > bv.* + tie_eps) {
                bv.* = val;
                ps.* = p;
                ls.* = .{ l0, l1, l2 };
                tc.* = 1;
            } else if (val >= bv.* - tie_eps) {
                if (val > bv.*) bv.* = val;
                ps[0] += p[0];
                ps[1] += p[1];
                ps[2] += p[2];
                ls[0] += l0;
                ls[1] += l1;
                ls[2] += l2;
                tc.* += 1;
            }
        }
    }.run;

    // 1. Simplex vertices.
    consider(1, 0, 0, null, &tr128, &d, m, &best_val, &tie_p_sum, &tie_l_sum, &tie_count);
    consider(0, 1, 0, null, &tr128, &d, m, &best_val, &tie_p_sum, &tie_l_sum, &tie_count);
    consider(0, 0, 1, null, &tr128, &d, m, &best_val, &tie_p_sum, &tie_l_sum, &tie_count);

    // 2. Simplex edge intersections (2 constraints equal on edge (ea, eb)).
    const edge_pairs = [3][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } };
    for (edge_pairs) |ep| {
        const ea = ep[0];
        const eb = ep[1];
        for (0..m) |i| {
            for (i + 1..m) |j| {
                const denom = (d[i][eb] - d[i][ea]) - (d[j][eb] - d[j][ea]);
                if (@abs(denom) <= 1e-30) continue;
                const frac = (d[j][ea] - d[i][ea]) / denom;
                if (frac > 0 and frac < 1) {
                    var lam = [3]f128{ 0, 0, 0 };
                    lam[ea] = 1.0 - frac;
                    lam[eb] = frac;
                    consider(lam[0], lam[1], lam[2], null, &tr128, &d, m, &best_val, &tie_p_sum, &tie_l_sum, &tie_count);
                }
            }
        }
    }

    // 3. Interior 3-constraint intersections (L_i = L_j = L_k).
    for (0..m) |i| {
        for (i + 1..m) |j| {
            const a1 = (d[i][1] - d[i][0]) - (d[j][1] - d[j][0]);
            const b1 = (d[i][2] - d[i][0]) - (d[j][2] - d[j][0]);
            const c1 = d[j][0] - d[i][0];
            for (j + 1..m) |k| {
                const a2 = (d[i][1] - d[i][0]) - (d[k][1] - d[k][0]);
                const b2 = (d[i][2] - d[i][0]) - (d[k][2] - d[k][0]);
                const c2 = d[k][0] - d[i][0];
                const det = a1 * b2 - a2 * b1;
                if (@abs(det) <= 1e-30) continue;
                var l1 = (c1 * b2 - c2 * b1) / det;
                var l2 = (a1 * c2 - a2 * c1) / det;
                var l0 = 1.0 - l1 - l2;
                if (l0 >= -1e-12 and l1 >= -1e-12 and l2 >= -1e-12) {
                    l0 = @max(@as(f128, 0), l0);
                    l1 = @max(@as(f128, 0), l1);
                    l2 = @max(@as(f128, 0), l2);
                    const s = l0 + l1 + l2;
                    if (s > 0) {
                        const nl0 = l0 / s;
                        const nl1 = l1 / s;
                        const nl2 = l2 / s;
                        var p_direct: ?[3]f128 = null;
                        if (cons[i].plane_valid and cons[j].plane_valid and cons[k].plane_valid) {
                            const ni = cons[i].plane_n128;
                            const nj = cons[j].plane_n128;
                            const nk = cons[k].plane_n128;
                            const row0 = [3]f128{ ni[0] - nj[0], ni[1] - nj[1], ni[2] - nj[2] };
                            const row1 = [3]f128{ ni[0] - nk[0], ni[1] - nk[1], ni[2] - nk[2] };
                            const rhs = [3]f128{ cons[i].plane_d128 - cons[j].plane_d128, cons[i].plane_d128 - cons[k].plane_d128, rhs_tr128 };
                            if (solve3x3f128(.{ row0, row1, n_tr128 }, rhs)) |p3| {
                                const bx = nl0 * tr128[0][0] + nl1 * tr128[1][0] + nl2 * tr128[2][0];
                                const by = nl0 * tr128[0][1] + nl1 * tr128[1][1] + nl2 * tr128[2][1];
                                const bz = nl0 * tr128[0][2] + nl1 * tr128[1][2] + nl2 * tr128[2][2];
                                const dx = p3[0] - bx;
                                const dy = p3[1] - by;
                                const dz = p3[2] - bz;
                                if (dx * dx + dy * dy + dz * dz <= 1e-18) p_direct = p3;
                            }
                        }
                        consider(nl0, nl1, nl2, p_direct, &tr128, &d, m, &best_val, &tie_p_sum, &tie_l_sum, &tie_count);
                    }
                }
            }
        }
    }

    const inv = if (tie_count > 0) @as(f128, 1.0) / tie_count else @as(f128, 1.0);
    const lam = [3]f64{ @floatCast(tie_l_sum[0] * inv), @floatCast(tie_l_sum[1] * inv), @floatCast(tie_l_sum[2] * inv) };
    const p: V = .{ @floatCast(tie_p_sum[0] * inv), @floatCast(tie_p_sum[1] * inv), @floatCast(tie_p_sum[2] * inv) };
    const bv64: f64 = @floatCast(best_val);
    return .{ .upper = bv64 + 1e-15 * @max(1.0, bv64), .point = p, .lam = lam };
}

fn projectTriToPlane(tr: Tri, plane_pt: V, plane_n: V) Tri {
    return .{
        tr[0] - scale(plane_n, dot(tr[0] - plane_pt, plane_n)),
        tr[1] - scale(plane_n, dot(tr[1] - plane_pt, plane_n)),
        tr[2] - scale(plane_n, dot(tr[2] - plane_pt, plane_n)),
    };
}

/// Exact Kelley cutting-plane + 1-Lipschitz longest-edge branch-and-bound
/// maximization of interior surface distance over an open component's triangles
/// inside `other`'s closed shells.
noinline fn maxOpenComponentDepth(
    alloc: std.mem.Allocator,
    s: Shape,
    s_comps: Components,
    comp: Component,
    other: Shape,
    ob: Box,
    cap: f64,
    hit_box: *Box,
    c: *t.Control,
) !f64 {
    const SubTri = struct {
        tri: Tri,
        upper: f64,
        radius: f64,
        fn order(_: void, x: @This(), y: @This()) std.math.Order {
            const ord = std.math.order(y.upper, x.upper);
            if (ord != .eq) return ord;
            return std.math.order(x.radius, y.radius);
        }
    };
    const ob_center = ob.center();
    const hard_tol = c.req.hard_tolerance_m;
    var best: f64 = 0;

    const samplePoint = struct {
        fn run(w: V, oth: Shape, box_ob: Box, best_ptr: *f64, hbox: *Box, ctrl: *t.Control) !void {
            try ctrl.tick();
            if (!box_ob.contains(Box.point(w))) return;
            const pr = try ray(oth, w, ctrl);
            if (!pr.inside or pr.grazed) return;
            const sd = try surfaceDistanceWithFace(oth, w, ctrl);
            if (!oth.pointAllowed(pr.allowed_odd, sd.tri_idx)) return;
            var dist = sd.dist;
            const ht = ctrl.req.hard_tolerance_m;
            if (ht > 0 and dist < ht and dist >= ht - @max(1e-13, ht * 1e-11)) {
                if (sd.face) |face| dist = @max(dist, exactPointTriDist(w, face));
            }
            if (dist > eps) {
                best_ptr.* = @max(best_ptr.*, dist);
                hbox.* = hbox.join(Box.point(w));
            }
        }
    }.run;

    for (s_comps.unique_verts[comp.first_vert..][0..comp.vert_count]) |lv| {
        try samplePoint(s.m.apply(lv), other, ob, &best, hit_box, c);
    }

    var pq = std.PriorityQueue(SubTri, void, SubTri.order).initContext({});
    defer pq.deinit(alloc);
    var seed_tris: std.ArrayList(Tri) = .empty;
    defer seed_tris.deinit(alloc);

    const addConstraint = struct {
        fn run(a: std.mem.Allocator, cons: *[8]BoundConstraint, nf: *usize, face: Tri, tri_idx: u32, ref_pt: V, tr: Tri, oth: Shape, ctrl: *t.Control) !bool {
            if (nf.* >= cons.len) return false;
            var pn = normal(face);
            var pd: f64 = 0;
            var pn128 = [3]f128{ 0, 0, 0 };
            var pd128: f128 = 0;
            var plane_valid = false;
            if (dot(pn, pn) > 0) {
                if (dot(ref_pt - face[0], pn) < 0) pn = -pn;
                pd = dot(face[0], pn);
                // Deduplicate identical planes BEFORE running coplanar coverage.
                for (cons[0..nf.*]) |existing| {
                    if (existing.plane_valid and @abs(dot(existing.plane_n, pn)) > 1.0 - 1e-12 and @abs(dot(face[0], existing.plane_n) - existing.plane_d) <= eps * 16) {
                        return false;
                    }
                    if (!existing.plane_valid and existing.tri_idx == tri_idx) return false;
                }
                const proj = projectTriToPlane(tr, face[0], pn);
                plane_valid = try isCoplanarCovered(a, oth, proj, face[0], pn, ctrl);
                if (plane_valid) {
                    const fp = facePlane128(face, ref_pt);
                    if (fp.ok) {
                        pn128 = fp.n;
                        pd128 = fp.d;
                    } else {
                        plane_valid = false;
                    }
                }
            } else {
                for (cons[0..nf.*]) |existing| if (existing.tri_idx == tri_idx) return false;
            }
            cons[nf.*] = .{
                .face = face,
                .tri_idx = tri_idx,
                .plane_n = pn,
                .plane_d = pd,
                .plane_n128 = pn128,
                .plane_d128 = pd128,
                .plane_valid = plane_valid,
            };
            nf.* += 1;
            return true;
        }
    }.run;

    const EvalPush = struct {
        fn run(a: std.mem.Allocator, q: *std.PriorityQueue(SubTri, void, SubTri.order), tr: Tri, oth: Shape, box_ob: Box, cap_val: f64, h_tol: f64, best_ptr: *f64, hbox: *Box, ctrl: *t.Control, split_budget: u8) !void {
            try ctrl.tick();
            const tb = Box.triangle(tr);
            inline for (0..3) |ax| {
                if (tb.hi[ax] <= box_ob.lo[ax] + eps or tb.lo[ax] >= box_ob.hi[ax] - eps) return;
            }
            const center = scale(tr[0] + tr[1] + tr[2], 1.0 / 3.0);
            var radius_sq: f64 = 0;
            inline for (0..3) |k| {
                const dv = tr[k] - center;
                radius_sq = @max(radius_sq, dot(dv, dv));
            }
            const radius = @sqrt(radius_sq);
            const min_radius = if (h_tol > 0 and best_ptr.* < h_tol) @max(1e-15, h_tol * 1e-13) else eps;
            if (radius <= min_radius) return;

            var upper: f64 = radius;
            if (box_ob.contains(Box.point(center))) {
                const pr = try ray(oth, center, ctrl);
                if (pr.inside and !pr.grazed) {
                    const sd = try surfaceDistanceWithFace(oth, center, ctrl);
                    const allowed = oth.pointAllowed(pr.allowed_odd, sd.tri_idx);
                    if (!allowed) {
                        // Center is inside an uncrossed/disallowed shell: if no closed
                        // boundary face enters int(tr), the entire triangle sits in the
                        // disallowed region and cannot yield an accepted witness.
                        const hit_face = (try findInteriorBoundaryHit(oth, tr, ctrl)) orelse return;
                        if (split_budget > 0) {
                            const n_f = normal(hit_face);
                            if (dot(n_f, n_f) > 0) {
                                var kids: [3]Tri = undefined;
                                var cuts: [2]V = undefined;
                                const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                                if (n_kids > 0) {
                                    try samplePoint(cuts[0], oth, box_ob, best_ptr, hbox, ctrl);
                                    try samplePoint(cuts[1], oth, box_ob, best_ptr, hbox, ctrl);
                                    for (kids[0..n_kids]) |kid| {
                                        try run(a, q, kid, oth, box_ob, cap_val, h_tol, best_ptr, hbox, ctrl, split_budget - 1);
                                    }
                                    return;
                                }
                            }
                        }
                        upper = @min(radius, sd.dist + radius);
                    } else {
                        if (sd.dist > eps) {
                            best_ptr.* = @max(best_ptr.*, sd.dist);
                            hbox.* = hbox.join(Box.point(center));
                        }
                        upper = sd.dist + radius;
                        if (sd.face) |face| {
                            // Fast 0-BVH single-face convex upper bound first.
                            var single_max_sq: f64 = 0;
                            inline for (0..3) |k| {
                                const df = closestPoint(tr[k], face) - tr[k];
                                single_max_sq = @max(single_max_sq, dot(df, df));
                            }
                            upper = @min(upper, @sqrt(single_max_sq));
                            const tol_pre = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                            const mg_pre = if (tol_pre) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
                            if (upper > best_ptr.* + mg_pre) {
                                // Collect distinct boundary planes (upgrading coplanar-covered
                                // faces to exact planar bounds) and run Kelley cutting-plane LP.
                                var cons: [8]BoundConstraint = undefined;
                                var nf: usize = 0;
                                _ = try addConstraint(a, &cons, &nf, face, sd.tri_idx, center, tr, oth, ctrl);
                                if (split_budget > 0 or tol_pre) {
                                    inline for (0..3) |k| {
                                        const sdk = try surfaceDistanceWithFace(oth, tr[k], ctrl);
                                        if (sdk.face) |fk| {
                                            _ = try addConstraint(a, &cons, &nf, fk, sdk.tri_idx, center, tr, oth, ctrl);
                                        }
                                    }
                                }
                                var round: usize = 0;
                                var last_lp_pt = center;
                                const max_rounds: usize = if (split_budget > 0 or tol_pre) 6 else 1;
                                while (round < max_rounds and nf > 0) : (round += 1) {
                                    try ctrl.tick();
                                    const lp = solveJensenLP(tr, cons[0..nf]);
                                    last_lp_pt = lp.point;
                                    upper = @min(upper, lp.upper);
                                    const tol_u = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                                    const mg = if (tol_u) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
                                    if (!tol_u and upper <= best_ptr.* + mg) break;
                                    if (!box_ob.contains(Box.point(lp.point))) break;
                                    const lpr = try ray(oth, lp.point, ctrl);
                                    if (!lpr.inside or lpr.grazed) break;
                                    const lsd = try surfaceDistanceWithFace(oth, lp.point, ctrl);
                                    if (oth.pointAllowed(lpr.allowed_odd, lsd.tri_idx)) {
                                        var ldist = lsd.dist;
                                        if (h_tol > 0 and ldist < h_tol and ldist >= h_tol - @max(1e-13, h_tol * 1e-11)) {
                                            if (lsd.face) |lfk| ldist = @max(ldist, exactPointTriDist(lp.point, lfk));
                                        }
                                        if (ldist > eps) {
                                            best_ptr.* = @max(best_ptr.*, ldist);
                                            hbox.* = hbox.join(Box.point(lp.point));
                                        }
                                    }
                                    const tol_after = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                                    const mg_after = if (tol_after) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
                                    if (upper <= best_ptr.* + mg_after) break;
                                    if (lsd.face) |lfk| {
                                        if (try addConstraint(a, &cons, &nf, lfk, lsd.tri_idx, lp.point, tr, oth, ctrl)) {
                                            continue;
                                        }
                                    }
                                    break;
                                }
                                // If `tr` straddles a boundary face while `center` is inside,
                                // unsigned distances from exterior vertices inflate the Jensen
                                // bound; clip along the crossing face plane FIRST so interior
                                // subtriangles have exact zero-distance boundary vertices.
                                const tol_post = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                                const mg_post = if (tol_post) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
                                if (upper > best_ptr.* + mg_post and split_budget > 0) {
                                    if (try findInteriorBoundaryHit(oth, tr, ctrl)) |hit_face| {
                                        const n_f = normal(hit_face);
                                        if (dot(n_f, n_f) > 0) {
                                            var kids: [3]Tri = undefined;
                                            var cuts: [2]V = undefined;
                                            const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                                            if (n_kids > 0) {
                                                try samplePoint(cuts[0], oth, box_ob, best_ptr, hbox, ctrl);
                                                try samplePoint(cuts[1], oth, box_ob, best_ptr, hbox, ctrl);
                                                for (kids[0..n_kids]) |kid| {
                                                    try run(a, q, kid, oth, box_ob, cap_val, h_tol, best_ptr, hbox, ctrl, split_budget - 1);
                                                }
                                                return;
                                            }
                                        }
                                    }
                                }
                                // Sequential Linear Programming (SLP) over tangent support planes
                                // for curved edge/vertex constraints (e.g. plane-vs-edge ridges):
                                // converges quadratically to the exact ridge peak without lowering `upper`.
                                const tol_slp = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                                const mg_slp = if (tol_slp) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
                                if (upper > best_ptr.* + mg_slp and nf >= 2 and (split_budget > 0 or tol_slp)) {
                                    var has_curved = false;
                                    for (cons[0..nf]) |con| if (!con.plane_valid) {
                                        has_curved = true;
                                        break;
                                    };
                                    if (has_curved) {
                                        var p_cur = last_lp_pt;
                                        var slp_it: usize = 0;
                                        while (slp_it < 6) : (slp_it += 1) {
                                            try ctrl.tick();
                                            var sup: [8]SupportPlane128 = undefined;
                                            var ns: usize = 0;
                                            for (cons[0..nf]) |con| {
                                                if (con.plane_valid) {
                                                    sup[ns] = .{ .n = con.plane_n128, .d = con.plane_d128 };
                                                    ns += 1;
                                                } else {
                                                    const qp = closestPoint(p_cur, con.face);
                                                    const pc: [3]f64 = p_cur;
                                                    const qc: [3]f64 = qp;
                                                    const g = [3]f128{ @as(f128, pc[0]) - @as(f128, qc[0]), @as(f128, pc[1]) - @as(f128, qc[1]), @as(f128, pc[2]) - @as(f128, qc[2]) };
                                                    const gl2 = g[0] * g[0] + g[1] * g[1] + g[2] * g[2];
                                                    if (gl2 > 1e-30) {
                                                        const inv_g = @as(f128, 1.0) / sqrt128(gl2);
                                                        const gn = [3]f128{ g[0] * inv_g, g[1] * inv_g, g[2] * inv_g };
                                                        const gd = @as(f128, qc[0]) * gn[0] + @as(f128, qc[1]) * gn[1] + @as(f128, qc[2]) * gn[2];
                                                        sup[ns] = .{ .n = gn, .d = gd };
                                                        ns += 1;
                                                    }
                                                }
                                            }
                                            if (ns < 2) break;
                                            const p_next = solveSupportLP128(tr, sup[0..ns]);
                                            const step = p_next - p_cur;
                                            if (box_ob.contains(Box.point(p_next))) {
                                                const spr = try ray(oth, p_next, ctrl);
                                                if (spr.inside and !spr.grazed) {
                                                    const ssd = try surfaceDistanceWithFace(oth, p_next, ctrl);
                                                    if (oth.pointAllowed(spr.allowed_odd, ssd.tri_idx)) {
                                                        var sdist = ssd.dist;
                                                        if (h_tol > 0 and sdist < h_tol and sdist >= h_tol - @max(1e-13, h_tol * 1e-11)) {
                                                            if (ssd.face) |sfk| sdist = @max(sdist, exactPointTriDist(p_next, sfk));
                                                        }
                                                        if (sdist > eps) {
                                                            best_ptr.* = @max(best_ptr.*, sdist);
                                                            hbox.* = hbox.join(Box.point(p_next));
                                                        }
                                                    }
                                                    if (ssd.face) |sfk| {
                                                        _ = try addConstraint(a, &cons, &nf, sfk, ssd.tri_idx, p_next, tr, oth, ctrl);
                                                    }
                                                    p_cur = p_next;
                                                } else {
                                                    p_cur = scale(p_cur + p_next, 0.5);
                                                }
                                            } else {
                                                p_cur = scale(p_cur + p_next, 0.5);
                                            }
                                            if (h_tol > 0 and best_ptr.* >= h_tol) break;
                                            if (dot(step, step) <= 1e-30) break;
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else if (!pr.grazed) {
                    const hit_face = (try findInteriorBoundaryHit(oth, tr, ctrl)) orelse return;
                    if (split_budget > 0) {
                        const n_f = normal(hit_face);
                        if (dot(n_f, n_f) > 0) {
                            var kids: [3]Tri = undefined;
                            var cuts: [2]V = undefined;
                            const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                            if (n_kids > 0) {
                                try samplePoint(cuts[0], oth, box_ob, best_ptr, hbox, ctrl);
                                try samplePoint(cuts[1], oth, box_ob, best_ptr, hbox, ctrl);
                                for (kids[0..n_kids]) |kid| {
                                    try run(a, q, kid, oth, box_ob, cap_val, h_tol, best_ptr, hbox, ctrl, split_budget - 1);
                                }
                                return;
                            }
                        }
                    }
                    const sd = try surfaceDistanceWithFace(oth, center, ctrl);
                    upper = radius - sd.dist;
                    if (sd.face) |face| {
                        var face_max_sq: f64 = 0;
                        inline for (0..3) |k| {
                            const df = closestPoint(tr[k], face) - tr[k];
                            face_max_sq = @max(face_max_sq, dot(df, df));
                        }
                        upper = @min(upper, @sqrt(face_max_sq));
                    }
                }
            } else {
                const d_box = @sqrt(box_ob.distance(Box.point(center)));
                upper = radius - d_box;
                if (upper > best_ptr.*) {
                    const hit_face = (try findInteriorBoundaryHit(oth, tr, ctrl)) orelse return;
                    if (split_budget > 0) {
                        const n_f = normal(hit_face);
                        if (dot(n_f, n_f) > 0) {
                            var kids: [3]Tri = undefined;
                            var cuts: [2]V = undefined;
                            const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                            if (n_kids > 0) {
                                try samplePoint(cuts[0], oth, box_ob, best_ptr, hbox, ctrl);
                                try samplePoint(cuts[1], oth, box_ob, best_ptr, hbox, ctrl);
                                for (kids[0..n_kids]) |kid| {
                                    try run(a, q, kid, oth, box_ob, cap_val, h_tol, best_ptr, hbox, ctrl, split_budget - 1);
                                }
                                return;
                            }
                        }
                    }
                }
            }
            upper = @min(upper, cap_val);
            const tol_unresolved = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
            const min_gain = if (tol_unresolved) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
            if (upper > best_ptr.* + min_gain) {
                try q.push(a, .{ .tri = tr, .upper = upper, .radius = radius });
            }
        }
    };

    for (s_comps.open_tris[comp.first_tri..][0..comp.tri_count]) |ti| {
        try c.tick();
        const tr = s.tri(ti);
        const tb = Box.triangle(tr);
        var strict_overlap = true;
        inline for (0..3) |ax| {
            if (tb.hi[ax] <= ob.lo[ax] + eps or tb.lo[ax] >= ob.hi[ax] - eps) {
                strict_overlap = false;
                break;
            }
        }
        if (!strict_overlap) continue;
        // Strip coplanar closed boundary faces topologically so even finely
        // subdivided flush sheets vanish at depth 0 while interior portions stay intact.
        seed_tris.clearRetainingCapacity();
        try pruneOrSplitCoplanar(alloc, other, tr, &seed_tris, c, 0);
        for (seed_tris.items) |sub| {
            try samplePoint(closestPoint(ob_center, sub), other, ob, &best, hit_box, c);
            try EvalPush.run(alloc, &pq, sub, other, ob, cap, hard_tol, &best, hit_box, c, 6);
        }
    }

    while (pq.pop()) |item| {
        const tol_unresolved = hard_tol > 0 and best < hard_tol and item.upper >= hard_tol;
        const conv_tol = if (tol_unresolved) @max(1e-14, hard_tol * 1e-12) else @max(1e-6, best * 1e-5);
        if (item.upper <= best + conv_tol or (!tol_unresolved and best >= cap - conv_tol)) break;
        const v0 = item.tri[0];
        const v1 = item.tri[1];
        const v2 = item.tri[2];
        const e01 = dot(v1 - v0, v1 - v0);
        const e12 = dot(v2 - v1, v2 - v1);
        const e20 = dot(v0 - v2, v0 - v2);
        var mid: V = undefined;
        var c0: Tri = undefined;
        var c1: Tri = undefined;
        if (e01 >= e12 and e01 >= e20) {
            mid = scale(v0 + v1, 0.5);
            c0 = .{ v0, mid, v2 };
            c1 = .{ mid, v1, v2 };
        } else if (e12 >= e20) {
            mid = scale(v1 + v2, 0.5);
            c0 = .{ v0, v1, mid };
            c1 = .{ v0, mid, v2 };
        } else {
            mid = scale(v2 + v0, 0.5);
            c0 = .{ v0, v1, mid };
            c1 = .{ mid, v1, v2 };
        }
        try samplePoint(mid, other, ob, &best, hit_box, c);
        try EvalPush.run(alloc, &pq, c0, other, ob, cap, hard_tol, &best, hit_box, c, 2);
        try EvalPush.run(alloc, &pq, c1, other, ob, cap, hard_tol, &best, hit_box, c, 2);
    }
    return best;
}
