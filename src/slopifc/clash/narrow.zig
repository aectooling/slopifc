const std = @import("std");
const t = @import("types.zig");
const bvh = @import("bvh.zig");
const Tree = bvh.Tree;
const V = t.V;
const Tri = t.Tri;
const Box = t.Box;
const dot = t.dot;
const cross = t.cross;
const scale = t.scale;
const eps = 1e-9;

fn unit(v: V) V {
    const l = @sqrt(dot(v, v));
    return if (l == 0) @splat(0) else scale(v, 1 / l);
}
fn normal(tr: Tri) V {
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
inline fn cutDists(tr: Tri, dists: [3]f64, dir: V) ?struct { p0: V, p1: V, u0: f64, u1: f64 } {
    var lo = t.inf;
    var hi = -t.inf;
    var p0: V = undefined;
    var p1: V = undefined;
    inline for (0..3) |i| {
        const j = (i + 1) % 3;
        const da = dists[i];
        const db = dists[j];
        const on_plane = @abs(da) <= eps;
        if (on_plane or (da < 0) != (db < 0)) {
            const q = if (on_plane) tr[i] else tr[i] + scale(tr[j] - tr[i], da / (da - db));
            const u = dot(q, dir);
            if (u < lo) {
                lo = u;
                p0 = q;
            }
            if (u > hi) {
                hi = u;
                p1 = q;
            }
        }
    }
    return if (lo <= hi) .{ .p0 = p0, .p1 = p1, .u0 = lo, .u1 = hi } else null;
}
/// Fast-path `chord(..., true)` using precomputed unit normals and world AABBs.
/// Rejects coplanar zero-area edge touches and strictly one-sided planes in O(1)
/// before computing line cuts or polygon clipping, and reuses the plane distances.
inline fn chordFast(a: Tri, na: V, a_box: Box, b: Tri, nb: V, b_box: Box) ?[2]V {
    const axis = cross(na, nb);
    if (dot(axis, axis) <= @as(f64, 1e-24)) {
        if (dot(na, nb) <= 0 or @abs(dot(b[0] - a[0], na)) > eps) return null;
        const oe = @max(@min(a_box.hi, b_box.hi) - @max(a_box.lo, b_box.lo), @as(V, @splat(0)));
        if (oe[0] * oe[1] + oe[1] * oe[2] + oe[2] * oe[0] <= 0) return null;
        return coplanar(a, b, na);
    }
    const da = [3]f64{ dot(a[0] - b[0], nb), dot(a[1] - b[0], nb), dot(a[2] - b[0], nb) };
    if ((da[0] > eps and da[1] > eps and da[2] > eps) or (da[0] < -eps and da[1] < -eps and da[2] < -eps)) return null;
    const db = [3]f64{ dot(b[0] - a[0], na), dot(b[1] - a[0], na), dot(b[2] - a[0], na) };
    if ((db[0] > eps and db[1] > eps and db[2] > eps) or (db[0] < -eps and db[1] < -eps and db[2] < -eps)) return null;
    const d = unit(axis);
    const ac = cutDists(a, da, d) orelse return null;
    const bc = cutDists(b, db, d) orelse return null;
    const lo_u = @max(ac.u0, bc.u0);
    const hi_u = @min(ac.u1, bc.u1);
    if (hi_u < lo_u) return null;
    const lo = if (ac.u0 > bc.u0) ac.p0 else bc.p0;
    const hi = if (ac.u1 < bc.u1) ac.p1 else bc.p1;
    return .{ lo, hi };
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
    /// Local orthonormal basis chosen from per-component face-normal and
    /// median-trimmed centroid PCA when it tightens closed-component OBBs
    /// (aligning one axis with oblique plate/rod stacks and two axes inside
    /// the plate plane so 3-axis lockstep rays exit in O(log N)).
    ray_basis: [3]V = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    /// Optional triangle BVH built in `ray_basis` coordinates when `ray_basis`
    /// materially shrinks closed-component bounding boxes over local (X,Y,Z).
    ray_tree: ?Tree = null,
    all_closed: bool,
    any_closed: bool,
    closed_local_bounds: Box = .{},
    /// Non-empty only when the mesh mixes closed and open components or drops
    /// cancelled opposite-winding duplicate faces. Bit `ti` is 1 iff triangle
    /// `ti` belongs to a surviving closed component.
    tri_closed_bits: []const u8 = &.{},
    /// Non-empty only when exact opposite-winding duplicate triangles were
    /// cancelled. Bit `ti` is 1 iff triangle `ti` was dropped by cancellation.
    tri_cancelled_bits: []const u8 = &.{},
    /// Populated only when `closed_count == 1` and that shell is a consistently
    /// outward-oriented manifold (`signed_vol6 > 0`, every edge shared by 2
    /// triangles with opposite half-edge directions). Entry `[ti][e]` stores
    /// the neighbor triangle across local edge `e` iff the dihedral angle is
    /// strictly convex, else `std.math.maxInt(u32)`.
    tri_convex_nbr: []const [3]u32 = &.{},
    /// For the same single outward-oriented closed manifold, maps local triangle
    /// corner `[ti][c]` to a compact convex-vertex index in `0..vert_tri_off.len-1`
    /// iff every edge incident to that vertex is convex or coplanar (zero reflex
    /// edges) and degree <= 16; else `std.math.maxInt(u32)`.
    tri_convex_vert: []const [3]u32 = &.{},
    vert_tri_off: []const u32 = &.{},
    vert_tris: []const u32 = &.{},

    pub inline fn triClosed(self: Components, ti: u32) bool {
        if (self.tri_closed_bits.len != 0)
            return (self.tri_closed_bits[ti >> 3] & (@as(u8, 1) << @intCast(ti & 7))) != 0;
        return self.all_closed;
    }

    pub inline fn triCancelled(self: Components, ti: u32) bool {
        if (self.tri_cancelled_bits.len == 0) return false;
        return (self.tri_cancelled_bits[ti >> 3] & (@as(u8, 1) << @intCast(ti & 7))) != 0;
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
fn rotPoint(basis: [3]V, v: V) V {
    return .{ dot(basis[0], v), dot(basis[1], v), dot(basis[2], v) };
}
fn jacobiBasis(cov_in: [3][3]f64) [3]V {
    var cov = cov_in;
    var eig = [3][3]f64{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    var sweep: usize = 0;
    while (sweep < 12) : (sweep += 1) {
        inline for ([3][2]usize{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 } }) |pair| {
            const p = pair[0];
            const q = pair[1];
            const apq = cov[p][q];
            if (@abs(apq) > 1e-18 * (@abs(cov[p][p]) + @abs(cov[q][q]) + 1.0)) {
                const tau = (cov[q][q] - cov[p][p]) / (2.0 * apq);
                const tan_t = if (tau >= 0) 1.0 / (tau + @sqrt(1.0 + tau * tau)) else -1.0 / (-tau + @sqrt(1.0 + tau * tau));
                const cos_t = 1.0 / @sqrt(1.0 + tan_t * tan_t);
                const sin_t = tan_t * cos_t;
                const app = cov[p][p];
                const aqq = cov[q][q];
                cov[p][p] = app - tan_t * apq;
                cov[q][q] = aqq + tan_t * apq;
                cov[p][q] = 0;
                cov[q][p] = 0;
                inline for (0..3) |r| {
                    if (r != p and r != q) {
                        const arp = cov[r][p];
                        const arq = cov[r][q];
                        cov[r][p] = cos_t * arp - sin_t * arq;
                        cov[p][r] = cov[r][p];
                        cov[r][q] = sin_t * arp + cos_t * arq;
                        cov[q][r] = cov[r][q];
                    }
                    const erp = eig[r][p];
                    const erq = eig[r][q];
                    eig[r][p] = cos_t * erp - sin_t * erq;
                    eig[r][q] = sin_t * erp + cos_t * erq;
                }
            }
        }
    }
    var out = [3]V{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    inline for (0..3) |col| {
        const v = unit(.{ eig[0][col], eig[1][col], eig[2][col] });
        if (dot(v, v) > 0) out[col] = v;
    }
    return out;
}
pub noinline fn buildComponents(cache_alloc: std.mem.Allocator, scratch: std.mem.Allocator, mesh: t.Mesh, c: *t.Control) !Components {
    return buildComponentsOpts(cache_alloc, scratch, mesh, c, true);
}
noinline fn buildComponentsOpts(cache_alloc: std.mem.Allocator, scratch: std.mem.Allocator, mesh: t.Mesh, c: *t.Control, build_ray_tree: bool) !Components {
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
    const tri_cancelled = try scratch.alloc(bool, tri_count);
    defer scratch.free(tri_cancelled);
    @memset(tri_cancelled, false);
    const cancelled_fwd = try scratch.alloc(bool, tri_count);
    defer scratch.free(cancelled_fwd);
    @memset(cancelled_fwd, false);
    const tri_parent = try scratch.alloc(u32, tri_count);
    defer scratch.free(tri_parent);

    // Pass 1: deduplicate vertex positions by PosKey and mark non-degenerate triangles.
    // On indexed meshes, cache vertex-index -> PosKey-vid mapping so each shared
    // vertex is hashed at most once instead of once per incident triangle corner.
    const none_tri = std.math.maxInt(u32);
    const raw_vert_count = if (mesh.stride > 0) mesh.vertices.len / mesh.stride else 0;
    const use_remap = raw_vert_count > 0 and raw_vert_count <= tri_count * 2 + 64;
    const vert_remap: []u32 = if (use_remap) blk: {
        const rm = try scratch.alloc(u32, raw_vert_count);
        @memset(rm, none_tri);
        break :blk rm;
    } else &.{};
    defer if (vert_remap.len != 0) scratch.free(vert_remap);
    const est_verts: u32 = @intCast(@min(if (use_remap) raw_vert_count else tri_count, std.math.maxInt(u32)));
    try by_pos.ensureTotalCapacity(scratch, est_verts);
    try verts.ensureTotalCapacity(scratch, est_verts);

    var non_degen_total: usize = 0;
    for (0..tri_count) |ti| {
        if (ti % 64 == 0) try c.tick();
        var ids: [3]u32 = undefined;
        inline for (0..3) |k| {
            const idx = mesh.indices[ti * 3 + k];
            if (use_remap and idx < vert_remap.len) {
                var vid = vert_remap[idx];
                if (vid == none_tri) {
                    const xyz = mesh.vertices[@as(usize, idx) * mesh.stride ..][0..3].*;
                    const gop = try by_pos.getOrPut(scratch, posKey(xyz));
                    if (!gop.found_existing) {
                        vid = @intCast(verts.items.len);
                        gop.value_ptr.* = vid;
                        try verts.append(scratch, .{ xyz[0], xyz[1], xyz[2] });
                    } else {
                        vid = gop.value_ptr.*;
                    }
                    vert_remap[idx] = vid;
                }
                ids[k] = vid;
            } else {
                const xyz = mesh.vertices[@as(usize, idx) * mesh.stride ..][0..3].*;
                const gop = try by_pos.getOrPut(scratch, posKey(xyz));
                if (!gop.found_existing) {
                    const vid: u32 = @intCast(verts.items.len);
                    gop.value_ptr.* = vid;
                    try verts.append(scratch, .{ xyz[0], xyz[1], xyz[2] });
                }
                ids[k] = gop.value_ptr.*;
            }
        }
        tri_vids[ti] = ids;
        const valid = ids[0] != ids[1] and ids[1] != ids[2] and ids[2] != ids[0];
        tri_valid[ti] = valid;
        if (valid) non_degen_total += 1;
    }
    if (non_degen_total == 0) return .{ .items = &.{}, .unique_verts = &.{}, .all_closed = false, .any_closed = false };

    // Pass 2: cancel exact opposite-winding duplicate triangle pairs on the
    // same 3 PosKey vertices (zero-volume 2-chain cancellation: T + (-T) = 0).
    // Same-winding duplicate triangles never cancel.
    const FacePairStack = struct { fwd_head: u32 = none_tri, rev_head: u32 = none_tri };
    var face_stacks: std.AutoHashMapUnmanaged([3]u32, FacePairStack) = .{};
    defer face_stacks.deinit(scratch);
    try face_stacks.ensureTotalCapacity(scratch, @intCast(@min(non_degen_total, std.math.maxInt(u32))));
    const next_same = try scratch.alloc(u32, tri_count);
    defer scratch.free(next_same);
    @memset(next_same, none_tri);
    var cancelled_pairs: usize = 0;
    var any_same_winding_dup = false;
    for (0..tri_count) |ti| {
        if (ti % 64 == 0) try c.tick();
        if (!tri_valid[ti]) continue;
        var fkey = tri_vids[ti];
        var odd = false;
        if (fkey[0] > fkey[1]) {
            std.mem.swap(u32, &fkey[0], &fkey[1]);
            odd = !odd;
        }
        if (fkey[1] > fkey[2]) {
            std.mem.swap(u32, &fkey[1], &fkey[2]);
            odd = !odd;
        }
        if (fkey[0] > fkey[1]) {
            std.mem.swap(u32, &fkey[0], &fkey[1]);
            odd = !odd;
        }
        const fgop = try face_stacks.getOrPut(scratch, fkey);
        if (!fgop.found_existing) fgop.value_ptr.* = .{};
        const ti_u32: u32 = @intCast(ti);
        if (!odd) {
            if (fgop.value_ptr.rev_head != none_tri) {
                const partner = fgop.value_ptr.rev_head;
                fgop.value_ptr.rev_head = next_same[partner];
                tri_cancelled[ti] = true;
                tri_cancelled[partner] = true;
                cancelled_fwd[ti] = true;
                cancelled_pairs += 1;
            } else {
                if (fgop.value_ptr.fwd_head != none_tri) any_same_winding_dup = true;
                next_same[ti] = fgop.value_ptr.fwd_head;
                fgop.value_ptr.fwd_head = ti_u32;
            }
        } else {
            if (fgop.value_ptr.fwd_head != none_tri) {
                const partner = fgop.value_ptr.fwd_head;
                fgop.value_ptr.fwd_head = next_same[partner];
                tri_cancelled[ti] = true;
                tri_cancelled[partner] = true;
                cancelled_fwd[partner] = true;
                cancelled_pairs += 1;
            } else {
                if (fgop.value_ptr.rev_head != none_tri) any_same_winding_dup = true;
                next_same[ti] = fgop.value_ptr.rev_head;
                fgop.value_ptr.rev_head = ti_u32;
            }
        }
    }

    // Group active triangles into shells by shared undirected EDGES (not vertices),
    // so an open triangle touching a closed shell at a single corner vertex
    // cannot merge with or invalidate the closed shell.
    const EdgeInfo = struct {
        first_tri: u32,
        first_edge: u8,
        first_fwd: bool,
        second_tri: u32 = none_tri,
        second_edge: u8 = 0,
        second_fwd: bool = false,
        count: u32,
    };
    var edge_map: std.AutoHashMapUnmanaged(u64, EdgeInfo) = .{};
    defer edge_map.deinit(scratch);
    try edge_map.ensureTotalCapacity(scratch, @intCast(@min(non_degen_total * 3 / 2 + 8, std.math.maxInt(u32))));
    const root_to_comp = try scratch.alloc(u32, tri_count);
    defer scratch.free(root_to_comp);
    const tri_comp_scratch = try scratch.alloc(u32, tri_count);
    defer scratch.free(tri_comp_scratch);
    const tri_restored_open = try scratch.alloc(bool, tri_count);
    defer scratch.free(tri_restored_open);
    @memset(tri_restored_open, false);
    var seen_faces: std.AutoHashMapUnmanaged([3]u32, void) = .{};
    defer seen_faces.deinit(scratch);

    var comp_count: u32 = 0;
    var tri_counts: []u32 = &.{};
    defer if (tri_counts.len != 0) scratch.free(tri_counts);
    var comp_bounds: []Box = &.{};
    defer if (comp_bounds.len != 0) scratch.free(comp_bounds);
    var comp_closed: []bool = &.{};
    defer if (comp_closed.len != 0) scratch.free(comp_closed);
    var comp_oriented_manifold: []bool = &.{};
    defer if (comp_oriented_manifold.len != 0) scratch.free(comp_oriented_manifold);
    var all_closed = false;
    var any_closed = false;
    var closed_count: u32 = 0;
    var restored_pass = false;

    while (true) {
        for (0..tri_count) |ti| tri_parent[ti] = @intCast(ti);
        edge_map.clearRetainingCapacity();
        for (0..tri_count) |ti| {
            if (ti % 64 == 0) try c.tick();
            if (!tri_valid[ti] or tri_cancelled[ti]) continue;
            const ids = tri_vids[ti];
            inline for (0..3) |e| {
                const u = ids[e];
                const v = ids[(e + 1) % 3];
                const fwd = u < v;
                const lo = if (fwd) u else v;
                const hi = if (fwd) v else u;
                const key = (@as(u64, lo) << 32) | hi;
                const egop = try edge_map.getOrPut(scratch, key);
                if (!egop.found_existing) {
                    egop.value_ptr.* = .{ .first_tri = @intCast(ti), .first_edge = @intCast(e), .first_fwd = fwd, .count = 1 };
                } else {
                    egop.value_ptr.count += 1;
                    if (egop.value_ptr.count == 2) {
                        egop.value_ptr.second_tri = @intCast(ti);
                        egop.value_ptr.second_edge = @intCast(e);
                        egop.value_ptr.second_fwd = fwd;
                    }
                    const r0 = findRoot(tri_parent, egop.value_ptr.first_tri);
                    const r1 = findRoot(tri_parent, @intCast(ti));
                    if (r0 != r1) tri_parent[r1] = r0;
                }
            }
        }

        @memset(root_to_comp, std.math.maxInt(u32));
        @memset(tri_comp_scratch, std.math.maxInt(u32));
        comp_count = 0;
        for (0..tri_count) |ti| {
            if (!tri_valid[ti] or tri_cancelled[ti]) continue;
            const root = findRoot(tri_parent, @intCast(ti));
            if (root_to_comp[root] == std.math.maxInt(u32)) {
                root_to_comp[root] = comp_count;
                comp_count += 1;
            }
            tri_comp_scratch[ti] = root_to_comp[root];
        }

        if (tri_counts.len != 0) {
            scratch.free(tri_counts);
            tri_counts = &.{};
        }
        tri_counts = try scratch.alloc(u32, comp_count);
        @memset(tri_counts, 0);
        if (comp_bounds.len != 0) {
            scratch.free(comp_bounds);
            comp_bounds = &.{};
        }
        comp_bounds = try scratch.alloc(Box, comp_count);
        @memset(comp_bounds, Box{});
        const comp_has_restored = try scratch.alloc(bool, comp_count);
        defer scratch.free(comp_has_restored);
        @memset(comp_has_restored, false);
        for (0..tri_count) |ti| {
            if (!tri_valid[ti] or tri_cancelled[ti]) continue;
            const cid = tri_comp_scratch[ti];
            tri_counts[cid] += 1;
            if (tri_restored_open[ti]) comp_has_restored[cid] = true;
            for (tri_vids[ti]) |vid| {
                comp_bounds[cid] = comp_bounds[cid].join(Box.point(verts.items[vid]));
            }
        }

        // Classify each edge-connected shell's volumetric closure: requires >= 4
        // non-degenerate faces, even undirected edge incidence, no remaining
        // duplicate geometric triangles, and nonzero signed volume.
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
        const check_dup_faces = cancelled_pairs > 0 or any_same_winding_dup;
        if (check_dup_faces) seen_faces.clearRetainingCapacity();
        for (0..tri_count) |ti| {
            if (ti % 64 == 0) try c.tick();
            if (!tri_valid[ti] or tri_cancelled[ti]) continue;
            const ids = tri_vids[ti];
            const cid = tri_comp_scratch[ti];
            if (check_dup_faces) {
                var fkey = ids;
                if (fkey[0] > fkey[1]) std.mem.swap(u32, &fkey[0], &fkey[1]);
                if (fkey[1] > fkey[2]) std.mem.swap(u32, &fkey[1], &fkey[2]);
                if (fkey[0] > fkey[1]) std.mem.swap(u32, &fkey[0], &fkey[1]);
                const fgop = try seen_faces.getOrPut(scratch, fkey);
                if (fgop.found_existing) has_dup_face[cid] = true;
            }
            const origin = comp_bounds[cid].lo;
            const p0 = verts.items[ids[0]] - origin;
            const p1 = verts.items[ids[1]] - origin;
            const p2 = verts.items[ids[2]] - origin;
            signed_vol6[cid] += dot(p0, cross(p1, p2));
        }

        if (comp_closed.len != 0) {
            scratch.free(comp_closed);
            comp_closed = &.{};
        }
        comp_closed = try scratch.alloc(bool, comp_count);
        if (comp_oriented_manifold.len != 0) {
            scratch.free(comp_oriented_manifold);
            comp_oriented_manifold = &.{};
        }
        comp_oriented_manifold = try scratch.alloc(bool, comp_count);
        all_closed = comp_count > 0;
        any_closed = false;
        closed_count = 0;
        for (0..comp_count) |cid| {
            const size = comp_bounds[cid].hi - comp_bounds[cid].lo;
            const scale_len = @max(size[0], @max(size[1], size[2]));
            const vol_eps = @max(1e-18, 1e-12 * scale_len * scale_len * scale_len);
            const closed = !comp_has_restored[cid] and tri_counts[cid] >= 4 and !comp_has_odd[cid] and !has_dup_face[cid] and @abs(signed_vol6[cid]) > vol_eps;
            comp_closed[cid] = closed;
            comp_oriented_manifold[cid] = closed and signed_vol6[cid] > vol_eps;
            if (closed) {
                any_closed = true;
                closed_count += 1;
            } else {
                all_closed = false;
            }
        }
        var em_orient_it = edge_map.valueIterator();
        while (em_orient_it.next()) |info| {
            if (info.count != 2 or info.first_fwd == info.second_fwd) {
                comp_oriented_manifold[tri_comp_scratch[info.first_tri]] = false;
            }
        }

        // Component-local restoration: keep cancelled opposite-winding pairs
        // dropped only when they touch a surviving closed shell (e.g. CSG double
        // slivers or internal shared faces between closed solids). Restore one
        // open representative per unique face for disconnected double-sided
        // sheets and pure/mixed open surfaces so legitimate sheets never vanish.
        if (!restored_pass and cancelled_pairs > 0) {
            const closed_vert = try scratch.alloc(bool, verts.items.len);
            defer scratch.free(closed_vert);
            @memset(closed_vert, false);
            if (any_closed) {
                for (0..tri_count) |ti| {
                    if (!tri_valid[ti] or tri_cancelled[ti]) continue;
                    if (comp_closed[tri_comp_scratch[ti]]) {
                        for (tri_vids[ti]) |vid| closed_vert[vid] = true;
                    }
                }
            }
            var restored_any = false;
            for (0..tri_count) |ti| {
                if (ti % 64 == 0) try c.tick();
                if (!cancelled_fwd[ti] or !tri_cancelled[ti]) continue;
                const ids = tri_vids[ti];
                if (closed_vert[ids[0]] or closed_vert[ids[1]] or closed_vert[ids[2]]) continue;
                var fkey = ids;
                if (fkey[0] > fkey[1]) std.mem.swap(u32, &fkey[0], &fkey[1]);
                if (fkey[1] > fkey[2]) std.mem.swap(u32, &fkey[1], &fkey[2]);
                if (fkey[0] > fkey[1]) std.mem.swap(u32, &fkey[0], &fkey[1]);
                const fgop = try seen_faces.getOrPut(scratch, fkey);
                if (fgop.found_existing) continue;
                tri_cancelled[ti] = false;
                tri_restored_open[ti] = true;
                restored_any = true;
            }
            if (restored_any) {
                restored_pass = true;
                continue;
            }
        }
        break;
    }

    var any_dropped_cancelled = false;
    for (0..tri_count) |ti| {
        if (tri_cancelled[ti]) {
            tri_valid[ti] = false;
            any_dropped_cancelled = true;
        }
    }

    // Deduplicate vertices per shell component (a vertex pinched between two
    // edge-disjoint shells appears once in each shell's unique_verts slice).
    const vert_counts = try scratch.alloc(u32, comp_count);
    defer scratch.free(vert_counts);
    @memset(vert_counts, 0);
    var seen_cv: std.AutoHashMapUnmanaged(u64, void) = .{};
    defer seen_cv.deinit(scratch);
    var single_vert_used: []bool = &.{};
    defer if (single_vert_used.len != 0) scratch.free(single_vert_used);
    var total_cv: usize = 0;
    if (comp_count == 1) {
        single_vert_used = try scratch.alloc(bool, verts.items.len);
        @memset(single_vert_used, false);
        for (0..tri_count) |ti| {
            if (!tri_valid[ti]) continue;
            inline for (tri_vids[ti]) |vid| {
                if (!single_vert_used[vid]) {
                    single_vert_used[vid] = true;
                    total_cv += 1;
                }
            }
        }
        vert_counts[0] = @intCast(total_cv);
    } else {
        for (0..tri_count) |ti| {
            if (!tri_valid[ti]) continue;
            const cid = tri_comp_scratch[ti];
            for (tri_vids[ti]) |vid| {
                const key = (@as(u64, cid) << 32) | vid;
                const gop = try seen_cv.getOrPut(scratch, key);
                if (!gop.found_existing) {
                    vert_counts[cid] += 1;
                    total_cv += 1;
                }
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
    var open_tri_total: u32 = 0;
    var closed_local_bounds = Box{};
    for (0..comp_count) |cid| {
        const closed = comp_closed[cid];
        const first_tri = if (closed) 0 else open_tri_total;
        if (closed) {
            closed_local_bounds = closed_local_bounds.join(comp_bounds[cid]);
        } else {
            open_tri_total += tri_counts[cid];
        }
        items[cid] = .{ .bounds = comp_bounds[cid], .sample = @splat(0), .first_vert = offset, .vert_count = vert_counts[cid], .first_tri = first_tri, .tri_count = tri_counts[cid], .closed = closed };
        cursors[cid] = offset;
        offset += vert_counts[cid];
    }
    if (comp_count == 1) {
        var pos: u32 = 0;
        for (verts.items, 0..) |v, vid| {
            if (single_vert_used[vid]) {
                unique_verts[pos] = v;
                pos += 1;
            }
        }
    } else {
        var cv_it = seen_cv.keyIterator();
        while (cv_it.next()) |key_ptr| {
            const cid: u32 = @intCast(key_ptr.* >> 32);
            const vid: u32 = @truncate(key_ptr.*);
            const v = verts.items[vid];
            const pos = cursors[cid];
            unique_verts[pos] = v;
            cursors[cid] = pos + 1;
        }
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
    if (any_closed and (!all_closed or any_dropped_cancelled)) {
        tri_closed_bits = try cache_alloc.alloc(u8, (tri_count + 7) / 8);
        @memset(tri_closed_bits, 0);
        for (0..tri_count) |ti| {
            if (!tri_valid[ti]) continue;
            if (items[tri_comp_scratch[ti]].closed) {
                tri_closed_bits[ti >> 3] |= @as(u8, 1) << @intCast(ti & 7);
            }
        }
    }
    var tri_cancelled_bits: []u8 = &.{};
    errdefer if (tri_cancelled_bits.len != 0) cache_alloc.free(tri_cancelled_bits);
    if (any_dropped_cancelled) {
        tri_cancelled_bits = try cache_alloc.alloc(u8, (tri_count + 7) / 8);
        @memset(tri_cancelled_bits, 0);
        for (0..tri_count) |ti| {
            if (tri_cancelled[ti]) {
                tri_cancelled_bits[ti >> 3] |= @as(u8, 1) << @intCast(ti & 7);
            }
        }
    }
    var tri_convex_nbr: [][3]u32 = &.{};
    errdefer if (tri_convex_nbr.len != 0) cache_alloc.free(tri_convex_nbr);
    var tri_convex_vert: [][3]u32 = &.{};
    errdefer if (tri_convex_vert.len != 0) cache_alloc.free(tri_convex_vert);
    var vert_tri_off: []u32 = &.{};
    errdefer if (vert_tri_off.len != 0) cache_alloc.free(vert_tri_off);
    var vert_tris: []u32 = &.{};
    errdefer if (vert_tris.len != 0) cache_alloc.free(vert_tris);
    if (closed_count == 1) {
        var single_cid: ?u32 = null;
        for (0..comp_count) |cid| {
            if (comp_closed[cid] and comp_oriented_manifold[cid]) {
                single_cid = @intCast(cid);
                break;
            }
        }
        if (single_cid) |cid| {
            tri_convex_nbr = try cache_alloc.alloc([3]u32, tri_count);
            @memset(tri_convex_nbr, .{ none_tri, none_tri, none_tri });
            const vert_is_convex = try scratch.alloc(bool, verts.items.len);
            defer scratch.free(vert_is_convex);
            @memset(vert_is_convex, true);
            const vert_tri_deg = try scratch.alloc(u32, verts.items.len);
            defer scratch.free(vert_tri_deg);
            @memset(vert_tri_deg, 0);

            var em_it = edge_map.iterator();
            while (em_it.next()) |entry| {
                const key = entry.key_ptr.*;
                const u: u32 = @intCast(key >> 32);
                const v: u32 = @truncate(key);
                const info = entry.value_ptr.*;
                if (info.count != 2 or info.first_fwd == info.second_fwd) {
                    vert_is_convex[u] = false;
                    vert_is_convex[v] = false;
                    continue;
                }
                const t0 = info.first_tri;
                const t1 = info.second_tri;
                if (tri_comp_scratch[t0] != cid or tri_comp_scratch[t1] != cid) {
                    vert_is_convex[u] = false;
                    vert_is_convex[v] = false;
                    continue;
                }
                const ids0 = tri_vids[t0];
                const ids1 = tri_vids[t1];
                const tr0 = Tri{ verts.items[ids0[0]], verts.items[ids0[1]], verts.items[ids0[2]] };
                const tr1 = Tri{ verts.items[ids1[0]], verts.items[ids1[1]], verts.items[ids1[2]] };
                const cr0 = cross(tr0[1] - tr0[0], tr0[2] - tr0[0]);
                const l0_sq = dot(cr0, cr0);
                const cr1 = cross(tr1[1] - tr1[0], tr1[2] - tr1[0]);
                const l1_sq = dot(cr1, cr1);
                if (l0_sq <= 0 or l1_sq <= 0) {
                    vert_is_convex[u] = false;
                    vert_is_convex[v] = false;
                    continue;
                }
                const opp1 = tr1[(info.second_edge + 2) % 3];
                const d0 = dot(opp1 - tr0[0], cr0);
                const opp0 = tr0[(info.first_edge + 2) % 3];
                const d1 = dot(opp0 - tr1[0], cr1);
                const reflex = (d0 > 0 and d0 * d0 > (eps * eps) * l0_sq) or
                    (d1 > 0 and d1 * d1 > (eps * eps) * l1_sq);
                if (reflex) {
                    vert_is_convex[u] = false;
                    vert_is_convex[v] = false;
                } else if ((d0 < 0 and d0 * d0 > (eps * eps) * l0_sq) and
                    (d1 < 0 and d1 * d1 > (eps * eps) * l1_sq))
                {
                    tri_convex_nbr[t0][info.first_edge] = t1;
                    tri_convex_nbr[t1][info.second_edge] = t0;
                }
            }

            // Count incident triangles per vertex in `cid` and build compact
            // star CSR for strictly non-reflex vertices (degree 3..16).
            for (0..tri_count) |ti| {
                if (!tri_valid[ti] or tri_comp_scratch[ti] != cid) continue;
                inline for (tri_vids[ti]) |vid| vert_tri_deg[vid] += 1;
            }
            const vid_to_cv = try scratch.alloc(u32, verts.items.len);
            defer scratch.free(vid_to_cv);
            @memset(vid_to_cv, none_tri);
            var n_cv: u32 = 0;
            var total_star: usize = 0;
            for (0..verts.items.len) |vid| {
                const deg = vert_tri_deg[vid];
                if (vert_is_convex[vid] and deg >= 3 and deg <= 16) {
                    vid_to_cv[vid] = n_cv;
                    n_cv += 1;
                    total_star += deg;
                }
            }
            if (n_cv > 0) {
                tri_convex_vert = try cache_alloc.alloc([3]u32, tri_count);
                @memset(tri_convex_vert, .{ none_tri, none_tri, none_tri });
                vert_tri_off = try cache_alloc.alloc(u32, n_cv + 1);
                vert_tris = try cache_alloc.alloc(u32, total_star);
                var off_cur: u32 = 0;
                for (0..verts.items.len) |vid| {
                    const cv = vid_to_cv[vid];
                    if (cv != none_tri) {
                        vert_tri_off[cv] = off_cur;
                        off_cur += vert_tri_deg[vid];
                    }
                }
                vert_tri_off[n_cv] = off_cur;
                const cv_cur = try scratch.alloc(u32, n_cv);
                defer scratch.free(cv_cur);
                @memcpy(cv_cur, vert_tri_off[0..n_cv]);
                for (0..tri_count) |ti| {
                    if (!tri_valid[ti] or tri_comp_scratch[ti] != cid) continue;
                    const ids = tri_vids[ti];
                    inline for (0..3) |ci| {
                        const cv = vid_to_cv[ids[ci]];
                        if (cv != none_tri) {
                            tri_convex_vert[ti][ci] = cv;
                            vert_tris[cv_cur[cv]] = @intCast(ti);
                            cv_cur[cv] += 1;
                        }
                    }
                }
                // Verify each admitted convex vertex's incident triangles form a
                // single edge-connected 2-manifold fan around `vid`. Pinched
                // non-manifold vertices (multiple disconnected fans sharing one
                // vertex) must never be admitted into `tri_convex_vert`.
                for (0..verts.items.len) |vid_us| {
                    const cv = vid_to_cv[vid_us];
                    if (cv == none_tri) continue;
                    const vid: u32 = @intCast(vid_us);
                    const star = vert_tris[vert_tri_off[cv]..vert_tri_off[cv + 1]];
                    const start_ti = star[0];
                    var cur = start_ti;
                    var visited: usize = 0;
                    while (visited < star.len) {
                        visited += 1;
                        const ids = tri_vids[cur];
                        const next_v = if (ids[0] == vid) ids[1] else if (ids[1] == vid) ids[2] else ids[0];
                        const lo = @min(vid, next_v);
                        const hi = @max(vid, next_v);
                        const info = edge_map.get((@as(u64, lo) << 32) | hi) orelse break;
                        cur = if (info.first_tri == cur) info.second_tri else info.first_tri;
                        if (cur == start_ti) break;
                    }
                    if (visited != star.len or cur != start_ti) {
                        for (star) |sti| {
                            const ids = tri_vids[sti];
                            inline for (0..3) |ci| {
                                if (ids[ci] == vid) tri_convex_vert[sti][ci] = none_tri;
                            }
                        }
                    }
                }
            }
        }
    }
    // Evaluate per-component normalized face-normal PCA and median-trimmed
    // centroid PCA; when a rotated orthonormal basis materially shrinks closed
    // component OBBs (e.g. oblique parallel plate stacks with normal (1,1,1)),
    // build a tight PCA-frame `ray_tree` so 3-axis lockstep rays exit in O(log N).
    var ray_basis = [3]V{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    var ray_tree: ?Tree = null;
    if (build_ray_tree and any_closed and tri_count >= 16) {
        var std_vol: f64 = 0;
        var std_area: f64 = 0;
        for (items) |item| {
            if (!item.closed) continue;
            const ext = item.bounds.hi - item.bounds.lo;
            std_vol += @max(0.0, ext[0]) * @max(0.0, ext[1]) * @max(0.0, ext[2]);
            std_area += item.bounds.area();
        }
        var cands: [2][3]V = undefined;
        var n_cands: usize = 0;

        // Candidate 1: per-component area-normalized face-normal covariance.
        {
            var ncov = [3][3]f64{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
            var has_n = false;
            if (closed_count == 1) {
                for (0..tri_count) |ti| {
                    if (!tri_valid[ti]) continue;
                    const cid = tri_comp_scratch[ti];
                    if (!items[cid].closed) continue;
                    const ids = tri_vids[ti];
                    const p0 = verts.items[ids[0]];
                    const cr = cross(verts.items[ids[1]] - p0, verts.items[ids[2]] - p0);
                    const l2 = dot(cr, cr);
                    if (l2 <= 0) continue;
                    const inv_l = 1.0 / @sqrt(l2);
                    const ca: [3]f64 = cr;
                    // cr_r * cr_col / |cr| == |cr| * u_r * u_col
                    inline for (0..3) |r| {
                        inline for (0..3) |col| ncov[r][col] += ca[r] * ca[col] * inv_l;
                    }
                    has_n = true;
                }
            } else {
                const comp_area = try scratch.alloc(f64, comp_count);
                defer scratch.free(comp_area);
                @memset(comp_area, 0);
                for (0..tri_count) |ti| {
                    if (!tri_valid[ti]) continue;
                    const cid = tri_comp_scratch[ti];
                    if (!items[cid].closed) continue;
                    const ids = tri_vids[ti];
                    const p0 = verts.items[ids[0]];
                    const cr = cross(verts.items[ids[1]] - p0, verts.items[ids[2]] - p0);
                    comp_area[cid] += @sqrt(dot(cr, cr));
                }
                for (0..tri_count) |ti| {
                    if (!tri_valid[ti]) continue;
                    const cid = tri_comp_scratch[ti];
                    if (!items[cid].closed or comp_area[cid] <= 0) continue;
                    const ids = tri_vids[ti];
                    const p0 = verts.items[ids[0]];
                    const cr = cross(verts.items[ids[1]] - p0, verts.items[ids[2]] - p0);
                    const l2 = dot(cr, cr);
                    if (l2 <= 0) continue;
                    const inv_scale = 1.0 / (@sqrt(l2) * comp_area[cid]);
                    const ca: [3]f64 = cr;
                    inline for (0..3) |r| {
                        inline for (0..3) |col| ncov[r][col] += ca[r] * ca[col] * inv_scale;
                    }
                    has_n = true;
                }
            }
            const trace = ncov[0][0] + ncov[1][1] + ncov[2][2];
            const off_diag = @abs(ncov[0][1]) + @abs(ncov[0][2]) + @abs(ncov[1][2]);
            if (has_n and off_diag > 1e-6 * trace) {
                cands[n_cands] = jacobiBasis(ncov);
                n_cands += 1;
            }
        }

        // Candidate 2: median-trimmed closed-component centroid covariance.
        if (closed_count >= 4) {
            const centers = try scratch.alloc([3]f64, closed_count);
            defer scratch.free(centers);
            var ci: usize = 0;
            for (items) |item| {
                if (item.closed) {
                    centers[ci] = item.bounds.center();
                    ci += 1;
                }
            }
            const vals = try scratch.alloc(f64, closed_count);
            defer scratch.free(vals);
            var med = [3]f64{ 0, 0, 0 };
            for (0..3) |ax| {
                for (0..closed_count) |k| vals[k] = centers[k][ax];
                std.sort.pdq(f64, vals, {}, std.sort.asc(f64));
                med[ax] = vals[closed_count / 2];
            }
            for (0..closed_count) |k| {
                const dx = centers[k][0] - med[0];
                const dy = centers[k][1] - med[1];
                const dz = centers[k][2] - med[2];
                vals[k] = dx * dx + dy * dy + dz * dz;
            }
            std.sort.pdq(f64, vals, {}, std.sort.asc(f64));
            const med_d2 = vals[closed_count / 2];
            const cutoff = if (med_d2 > 0) med_d2 * 16.0 else t.inf;
            var mean = [3]f64{ 0, 0, 0 };
            var kept: f64 = 0;
            for (centers) |pt| {
                const dx = pt[0] - med[0];
                const dy = pt[1] - med[1];
                const dz = pt[2] - med[2];
                if (dx * dx + dy * dy + dz * dz <= cutoff) {
                    mean[0] += pt[0];
                    mean[1] += pt[1];
                    mean[2] += pt[2];
                    kept += 1;
                }
            }
            if (kept >= 3) {
                mean[0] /= kept;
                mean[1] /= kept;
                mean[2] /= kept;
                var cov = [3][3]f64{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
                for (centers) |pt| {
                    const dx = pt[0] - med[0];
                    const dy = pt[1] - med[1];
                    const dz = pt[2] - med[2];
                    if (dx * dx + dy * dy + dz * dz <= cutoff) {
                        const q = [3]f64{ pt[0] - mean[0], pt[1] - mean[1], pt[2] - mean[2] };
                        inline for (0..3) |r| {
                            inline for (0..3) |col| cov[r][col] += q[r] * q[col];
                        }
                    }
                }
                cands[n_cands] = jacobiBasis(cov);
                n_cands += 1;
            }
        }

        if (n_cands > 0 and (std_vol > 0 or std_area > 0)) {
            const comp_boxes = try scratch.alloc(Box, comp_count);
            defer scratch.free(comp_boxes);
            var best_ratio: f64 = 1.0;
            var use_ray_tree = false;
            for (cands[0..n_cands]) |cand| {
                // Skip bases already aligned with local (X,Y,Z).
                var max_diag: f64 = 0;
                inline for (0..3) |r| {
                    var best_c: f64 = 0;
                    inline for (0..3) |col| best_c = @max(best_c, @abs(@as([3]f64, cand[col])[r]));
                    max_diag += best_c;
                }
                if (max_diag > 2.999) continue;
                @memset(comp_boxes, Box{});
                for (0..tri_count) |ti| {
                    if (!tri_valid[ti]) continue;
                    const cid = tri_comp_scratch[ti];
                    if (!items[cid].closed) continue;
                    const tri = mesh.triangle(@intCast(ti));
                    inline for (0..3) |k| comp_boxes[cid] = comp_boxes[cid].join(Box.point(rotPoint(cand, tri[k])));
                }
                var cand_vol: f64 = 0;
                var cand_area: f64 = 0;
                for (items, comp_boxes) |item, cb| {
                    if (!item.closed) continue;
                    const ext = cb.hi - cb.lo;
                    cand_vol += @max(0.0, ext[0]) * @max(0.0, ext[1]) * @max(0.0, ext[2]);
                    cand_area += cb.area();
                }
                const vol_ok = std_vol > 0 and cand_vol < std_vol * 0.5;
                const area_ok = std_area > 0 and cand_area < std_area * 0.8;
                if (vol_ok or area_ok) {
                    const ratio = if (std_vol > 0) cand_vol / std_vol else cand_area / std_area;
                    if (!use_ray_tree or ratio < best_ratio) {
                        best_ratio = ratio;
                        ray_basis = cand;
                        use_ray_tree = true;
                    }
                }
            }
            if (use_ray_tree) {
                var bvh_arena = std.heap.ArenaAllocator.init(scratch);
                defer bvh_arena.deinit();
                const rot_boxes = try bvh_arena.allocator().alloc(Box, tri_count);
                for (0..tri_count) |ti| {
                    try c.tick();
                    const tri = mesh.triangle(@intCast(ti));
                    rot_boxes[ti] = Box.triangle(.{
                        rotPoint(ray_basis, tri[0]),
                        rotPoint(ray_basis, tri[1]),
                        rotPoint(ray_basis, tri[2]),
                    });
                }
                const raw = try Tree.build(bvh_arena.allocator(), rot_boxes, c);
                const rt_nodes = try cache_alloc.dupe(bvh.Node, raw.nodes);
                errdefer cache_alloc.free(rt_nodes);
                const rt_ids = try cache_alloc.dupe(u32, raw.ids);
                ray_tree = .{ .nodes = rt_nodes, .ids = rt_ids };
            }
        }
    }
    return .{
        .items = items,
        .unique_verts = unique_verts,
        .open_tris = open_tris,
        .tri_comp = tri_comp_out,
        .closed_count = closed_count,
        .ray_basis = ray_basis,
        .ray_tree = ray_tree,
        .all_closed = all_closed,
        .any_closed = any_closed,
        .closed_local_bounds = closed_local_bounds,
        .tri_closed_bits = tri_closed_bits,
        .tri_cancelled_bits = tri_cancelled_bits,
        .tri_convex_nbr = tri_convex_nbr,
        .tri_convex_vert = tri_convex_vert,
        .vert_tri_off = vert_tri_off,
        .vert_tris = vert_tris,
    };
}
fn shapeRayDirs(m: t.Transform, basis: [3]V) [3]V {
    const applyLin = struct {
        fn run(tr: t.Transform, v: V) V {
            const a: [3]f64 = v;
            return scale(tr.cols[0], a[0]) + scale(tr.cols[1], a[1]) + scale(tr.cols[2], a[2]);
        }
    }.run;
    var e0 = unit(applyLin(m, basis[0]));
    if (dot(e0, e0) == 0) e0 = .{ 1, 0, 0 };
    var e1 = unit(applyLin(m, basis[1]) - scale(e0, dot(applyLin(m, basis[1]), e0)));
    if (dot(e1, e1) == 0) {
        const ref: V = if (@abs(e0[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        e1 = unit(cross(e0, ref));
    }
    const e2 = unit(cross(e0, e1));
    return .{
        unit(e0 + scale(e1, 1.3719e-7) + scale(e2, 2.7183e-7)),
        unit(scale(e0, -1.3719e-7) + e1 + scale(e2, 2.7183e-7)),
        unit(scale(e0, -2.7183e-7) + scale(e1, -1.3719e-7) + e2),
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
    /// Three mutually orthogonal, rotation- and outlier-invariant ray directions
    /// derived from `m` and `comps.ray_basis`. Interleaved lockstep BVH traversal
    /// finishes in O(min_axis cost), guaranteeing O(log N) exits across oblique
    /// plate stacks, rotated chains, and meshes with distant outliers.
    ray_dirs: [3]V = .{
        .{ 1, 1.3719e-5, 2.7183e-5 },
        .{ -1.3719e-5, 1, 2.7183e-5 },
        .{ -2.7183e-5, -1.3719e-5, 1 },
    },
    ray_dirs_ready: bool = false,
    /// Cached inverse of `treeTransform()` so ray-BVH and distance-BVH culling
    /// test tight local/PCA node AABBs without world-space rotation bloat.
    inv_m: ?t.Transform = null,
    /// Transform mapping `tree` node coordinates to world space. When `comps.ray_tree`
    /// replaces `tree`, equals `m * R` (with orthonormal PCA columns `R = comps.ray_basis`).
    tree_m: ?t.Transform = null,
    /// Optional single-component filter used by hollow-duct through-obstruction
    /// probes so rays only intersect triangles belonging to the crossed shell.
    only_comp: ?u32 = null,
    only_comp_box: ?Box = null,
    /// Optional per-component stamp filter used when containment is disabled:
    /// rays always run unmasked across all closed shells for exact odd-even
    /// parity, and an interior point qualifies iff an allowed shell had odd
    /// ray parity or owns the closest boundary face.
    allowed_stamps: ?[]const u32 = null,
    allowed_stamp: u32 = 0,
    inline fn treeTransform(s: Shape) t.Transform {
        return s.tree_m orelse s.m;
    }
    fn bindRayTree(s: *Shape) void {
        const cp = s.comps orelse return;
        const rt = cp.ray_tree orelse return;
        if (s.tree_m != null) return;
        const applyLin = struct {
            fn run(tr: t.Transform, v: V) V {
                const a: [3]f64 = v;
                return scale(tr.cols[0], a[0]) + scale(tr.cols[1], a[1]) + scale(tr.cols[2], a[2]);
            }
        }.run;
        const tm = t.Transform{
            .cols = .{
                applyLin(s.m, cp.ray_basis[0]),
                applyLin(s.m, cp.ray_basis[1]),
                applyLin(s.m, cp.ray_basis[2]),
            },
            .offset = s.m.offset,
        };
        s.tree = rt;
        s.tree_m = tm;
        s.inv_m = tm.relative(.{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) });
    }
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
    inline fn triCancelled(s: Shape, ti: u32) bool {
        const cp = s.comps orelse return false;
        return cp.triCancelled(ti);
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
        return s.treeTransform().bounds(s.local(i));
    }
    fn local(s: Shape, i: u32) Box {
        return if (s.tree) |tr| tr.nodes[i].box() else s.mesh.bounds;
    }
    fn count(s: Shape, i: u32) u32 {
        return if (s.tree) |tr| tr.nodes[i].count else @intCast(s.mesh.indices.len / 3);
    }
    fn prim(s: Shape, i: u32, k: usize) u32 {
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
/// Exact, zero-allocation per-ray triangle deduplicator for spatial-split BVHs
/// (`Tree.has_dups == true`, guaranteed `tri_count <= 8192`).
const RayHitSet = struct {
    ids: [64]u32,
    len: usize,
    use_bits: bool,
    bits: [128]u64,
    inline fn insert(self: *RayHitSet, ti: u32) bool {
        if (!self.use_bits) {
            for (self.ids[0..self.len]) |prev| {
                if (prev == ti) return false;
            }
            if (self.len < self.ids.len) {
                self.ids[self.len] = ti;
                self.len += 1;
                return true;
            }
            @memset(&self.bits, 0);
            for (self.ids[0..self.len]) |prev| {
                if (prev < 8192) self.bits[prev >> 6] |= (@as(u64, 1) << @intCast(prev & 63));
            }
            self.use_bits = true;
        }
        std.debug.assert(ti < 8192);
        const mask = @as(u64, 1) << @intCast(ti & 63);
        const slot = &self.bits[ti >> 6];
        if ((slot.* & mask) != 0) return false;
        slot.* |= mask;
        return true;
    }
};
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
fn minSingularScaleSq(m: t.Transform, inv_m: t.Transform) f64 {
    const g00 = dot(m.cols[0], m.cols[0]);
    const g11 = dot(m.cols[1], m.cols[1]);
    const g22 = dot(m.cols[2], m.cols[2]);
    const g01 = @abs(dot(m.cols[0], m.cols[1]));
    const g02 = @abs(dot(m.cols[0], m.cols[2]));
    const g12 = @abs(dot(m.cols[1], m.cols[2]));
    // Gershgorin lower bound on lambda_min(M^T M) = sigma_min(M)^2: exact on
    // diagonal/orthogonal/uniform transforms and guaranteed <= sigma_min^2.
    const gersh = @min(g00 - g01 - g02, @min(g11 - g01 - g12, g22 - g02 - g12));
    const frob_sq = dot(inv_m.cols[0], inv_m.cols[0]) + dot(inv_m.cols[1], inv_m.cols[1]) + dot(inv_m.cols[2], inv_m.cols[2]);
    const frob_lb = if (frob_sq > 0) 1.0 / frob_sq else 0.0;
    const raw = @max(0.0, @max(gersh, frob_lb));
    // Conservative downward safety factor so f64 rounding never overestimates sigma_min^2.
    return raw * (1.0 - 1e-12);
}
inline fn invApplyStable(tm: t.Transform, im: t.Transform, p: V) V {
    const dp: [3]f64 = p - tm.offset;
    return scale(im.cols[0], dp[0]) + scale(im.cols[1], dp[1]) + scale(im.cols[2], dp[2]);
}
inline fn invLocalPointBox(tm: t.Transform, im: t.Transform, p: V) Box {
    const q = invApplyStable(tm, im, p);
    const mag = @max(@reduce(.Max, @abs(p)), @reduce(.Max, @abs(tm.offset)));
    const qmag = @reduce(.Max, @abs(q));
    const pad = @max(1e-12, 1e-11 * @max(mag, qmag));
    return .{ .lo = q - @as(V, @splat(pad)), .hi = q + @as(V, @splat(pad)) };
}
noinline fn raySingle(s_in: Shape, p: V, d_in: V, c: *t.Control) !RayParity {
    var s = s_in;
    if (s.tree_m == null and s.comps != null and s.comps.?.ray_tree != null) s.bindRayTree();
    const root_b = s.bounds(0);
    if (root_b.distance(Box.point(p)) > eps * eps) {
        return .{ .inside = false, .exit = t.inf, .grazed = false, .allowed_odd = false };
    }
    if (s.only_comp_box) |ocb| if (ocb.distance(Box.point(p)) > eps * eps) {
        return .{ .inside = false, .exit = t.inf, .grazed = false, .allowed_odd = false };
    };
    const p_loc: ?V = if (s.inv_m) |im| invApplyStable(s.treeTransform(), im, p) else null;
    if (s.inv_m) |im| {
        const pt_loc = invLocalPointBox(s.treeTransform(), im, p);
        const lss = minSingularScaleSq(s.treeTransform(), im);
        if (s.local(0).distance(pt_loc) * lss > eps * eps) {
            return .{ .inside = false, .exit = t.inf, .grazed = false, .allowed_odd = false };
        }
    }
    var d = d_in;
    var d_loc: V = if (s.inv_m) |im| blk: {
        const wd: [3]f64 = d;
        break :blk scale(im.cols[0], wd[0]) + scale(im.cols[1], wd[1]) + scale(im.cols[2], wd[2]);
    } else @splat(0);
    if (p_loc) |pl| {
        if (dot(pl - s.local(0).center(), d_loc) < 0) {
            d = -d;
            d_loc = -d_loc;
        }
    } else if (dot(p - root_b.center(), d) < 0) {
        d = -d;
    }
    const nodeRayDist = struct {
        inline fn run(sh: Shape, idx: u32, wp: V, wd: V, lp: ?V, ld: V) ?f64 {
            return if (lp) |ql| rayBoxDist(ql, ld, sh.local(idx)) else rayBoxDist(wp, wd, sh.bounds(idx));
        }
    }.run;
    if (nodeRayDist(s, 0, p, d, p_loc, d_loc) == null) {
        return .{ .inside = false, .exit = t.inf, .grazed = false, .allowed_odd = false };
    }
    var count: u32 = 0;
    var near = t.inf;
    var odd_ids: [32]u32 = undefined;
    var odd_par: [32]u8 = undefined;
    var odd_len: usize = 0;
    var odd_overflow = false;
    const stamps = s.allowed_stamps;
    const has_dups = if (s.tree) |tr| tr.has_dups else false;
    var hit_set: RayHitSet = undefined;
    hit_set.len = 0;
    hit_set.use_bits = false;
    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const i = stack[sp];
        try c.tick();
        if (s.only_comp_box) |ocb| if (s.bounds(i).distance(ocb) > eps * eps) continue;
        const n = s.count(i);
        if (n == 0) {
            const tr = s.tree orelse continue;
            const first = tr.nodes[i].first;
            const d0 = nodeRayDist(s, first, p, d, p_loc, d_loc);
            const d1 = nodeRayDist(s, first + 1, p, d, p_loc, d_loc);
            if (d0 != null and d1 != null) {
                if (d0.? <= d1.?) {
                    stack[sp] = first + 1;
                    stack[sp + 1] = first;
                } else {
                    stack[sp] = first;
                    stack[sp + 1] = first + 1;
                }
                sp += 2;
            } else if (d0 != null) {
                stack[sp] = first;
                sp += 1;
            } else if (d1 != null) {
                stack[sp] = first + 1;
                sp += 1;
            }
            continue;
        }
        for (0..n) |k| {
            try c.tick();
            const ti = s.prim(i, k);
            if (!s.triClosed(ti)) continue;
            if (s.only_comp) |oc| if (s.comps) |cp| if (cp.componentOf(ti) != oc) continue;
            switch (rayHit(p, d, s.tri(ti))) {
                .hit => |h| {
                    if (has_dups and !hit_set.insert(ti)) continue;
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
                .grazed => return .{ .inside = false, .exit = 0, .grazed = true, .allowed_odd = false },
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
    return .{ .inside = count % 2 == 1, .exit = near, .grazed = false, .allowed_odd = allowed_odd };
}
/// Rotation- and outlier-invariant ray parity: on small meshes uses `s.ray_dirs[0]`
/// directly; on large BVHs interleaves all 3 mutually orthogonal directions in
/// lockstep (1 node pop per axis) and returns as soon as the first non-grazed
/// direction finishes, capping total work at 3 × min_axis(cost).
noinline fn ray(s_in: Shape, p: V, c: *t.Control) !RayParity {
    var s = s_in;
    if (s.tree_m == null and s.comps != null and s.comps.?.ray_tree != null) s.bindRayTree();
    const base_dirs = if (s.ray_dirs_ready) s.ray_dirs else if (s.comps) |cp| shapeRayDirs(s.m, cp.ray_basis) else s.ray_dirs;
    const tr = s.tree orelse return raySingle(s, p, base_dirs[0], c);
    if (tr.nodes.len <= 16) return raySingle(s, p, base_dirs[0], c);

    const root_b = s.bounds(0);
    if (root_b.distance(Box.point(p)) > eps * eps) {
        return .{ .inside = false, .exit = t.inf, .grazed = false, .allowed_odd = false };
    }
    if (s.only_comp_box) |ocb| if (ocb.distance(Box.point(p)) > eps * eps) {
        return .{ .inside = false, .exit = t.inf, .grazed = false, .allowed_odd = false };
    };
    const p_loc: ?V = if (s.inv_m) |im| invApplyStable(s.treeTransform(), im, p) else null;
    if (s.inv_m) |im| {
        const pt_loc = invLocalPointBox(s.treeTransform(), im, p);
        const lss = minSingularScaleSq(s.treeTransform(), im);
        if (s.local(0).distance(pt_loc) * lss > eps * eps) {
            return .{ .inside = false, .exit = t.inf, .grazed = false, .allowed_odd = false };
        }
    }
    var dirs = base_dirs;
    var d_locs: [3]V = undefined;
    if (s.inv_m) |im| {
        const loc_center = s.local(0).center();
        const rel_loc = p_loc.? - loc_center;
        inline for (0..3) |ax| {
            const wd: [3]f64 = dirs[ax];
            var dl = scale(im.cols[0], wd[0]) + scale(im.cols[1], wd[1]) + scale(im.cols[2], wd[2]);
            if (dot(rel_loc, dl) < 0) {
                dirs[ax] = -dirs[ax];
                dl = -dl;
            }
            d_locs[ax] = dl;
        }
    } else {
        const rel_w = p - root_b.center();
        inline for (0..3) |ax| {
            if (dot(rel_w, dirs[ax]) < 0) dirs[ax] = -dirs[ax];
        }
    }

    const nodeRayDist = struct {
        inline fn run(sh: Shape, idx: u32, wp: V, wd: V, lp: ?V, ld: V) ?f64 {
            return if (lp) |ql| rayBoxDist(ql, ld, sh.local(idx)) else rayBoxDist(wp, wd, sh.bounds(idx));
        }
    }.run;

    const has_dups = tr.has_dups;
    const State = struct {
        stack: [65]u32,
        sp: usize,
        count: u32,
        near: f64,
        grazed: bool,
        done: bool,
        odd_ids: [32]u32,
        odd_par: [32]u8,
        odd_len: usize,
        odd_overflow: bool,
        hit_set: RayHitSet,
    };
    var st: [3]State = undefined;
    inline for (0..3) |ax| {
        if (nodeRayDist(s, 0, p, dirs[ax], p_loc, d_locs[ax]) != null) {
            st[ax].stack[0] = 0;
            st[ax].sp = 1;
            st[ax].count = 0;
            st[ax].near = t.inf;
            st[ax].grazed = false;
            st[ax].done = false;
            st[ax].odd_len = 0;
            st[ax].odd_overflow = false;
            st[ax].hit_set.len = 0;
            st[ax].hit_set.use_bits = false;
        } else {
            return .{ .inside = false, .exit = t.inf, .grazed = false, .allowed_odd = false };
        }
    }
    const stamps = s.allowed_stamps;

    while (true) {
        var any_active = false;
        inline for (0..3) |ax| {
            if (!st[ax].done) {
                any_active = true;
                const d = dirs[ax];
                st[ax].sp -= 1;
                const i = st[ax].stack[st[ax].sp];
                try c.tick();
                const in_comp = if (s.only_comp_box) |ocb| s.bounds(i).distance(ocb) <= eps * eps else true;
                if (in_comp) {
                    const n = s.count(i);
                    if (n == 0) {
                        const first = tr.nodes[i].first;
                        const d0 = nodeRayDist(s, first, p, d, p_loc, d_locs[ax]);
                        const d1 = nodeRayDist(s, first + 1, p, d, p_loc, d_locs[ax]);
                        if (d0 != null and d1 != null) {
                            if (d0.? <= d1.?) {
                                st[ax].stack[st[ax].sp] = first + 1;
                                st[ax].stack[st[ax].sp + 1] = first;
                            } else {
                                st[ax].stack[st[ax].sp] = first;
                                st[ax].stack[st[ax].sp + 1] = first + 1;
                            }
                            st[ax].sp += 2;
                        } else if (d0 != null) {
                            st[ax].stack[st[ax].sp] = first;
                            st[ax].sp += 1;
                        } else if (d1 != null) {
                            st[ax].stack[st[ax].sp] = first + 1;
                            st[ax].sp += 1;
                        }
                    } else {
                        for (0..n) |k| {
                            try c.tick();
                            const ti = s.prim(i, k);
                            if (!s.triClosed(ti)) continue;
                            if (s.only_comp) |oc| if (s.comps) |cp| if (cp.componentOf(ti) != oc) continue;
                            switch (rayHit(p, d, s.tri(ti))) {
                                .hit => |h| {
                                    if (has_dups and !st[ax].hit_set.insert(ti)) continue;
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
                                .grazed => {
                                    st[ax].grazed = true;
                                    st[ax].done = true;
                                    break;
                                },
                                .miss => {},
                            }
                        }
                    }
                }
                if (!st[ax].done and st[ax].sp == 0) {
                    st[ax].done = true;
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
        if (!any_active) break;
    }
    return .{ .inside = st[0].count % 2 == 1, .exit = st[0].near, .grazed = true, .allowed_odd = false };
}
const CrossPair = struct { a: u32, b: u32 };
const CrossCluster = struct {
    sum: V = @splat(0),
    weight: f64 = 0,
    inline fn mean(self: CrossCluster) V {
        return scale(self.sum, 1.0 / self.weight);
    }
};
const CrossWitness = struct {
    const max_clusters: usize = 12;
    /// Length-weighted sum of confirmed crossing chord midpoints, bounding box,
    /// and up to 12 spatially separated crossing clusters for this specific
    /// `(a_comp, b_comp)` pair (100% rotation-invariant and captures multi-waist
    /// crossings independently instead of collapsing them into one aggregate box).
    sum: V = @splat(0),
    weight: f64 = 0,
    box: Box = .{},
    clusters: [max_clusters]CrossCluster = @splat(.{}),
    n_clusters: u8 = 0,
    min_pair_sq: f64 = -1,
    min_pair_i: u8 = 0,
    min_pair_j: u8 = 0,

    fn updateMinPair(self: *CrossWitness) void {
        const n: usize = self.n_clusters;
        var best_sq = t.inf;
        var bi: u8 = 0;
        var bj: u8 = 1;
        for (0..n) |i| {
            const ci = self.clusters[i].mean();
            for (i + 1..n) |j| {
                const diff = ci - self.clusters[j].mean();
                const sq = dot(diff, diff);
                if (sq < best_sq) {
                    best_sq = sq;
                    bi = @intCast(i);
                    bj = @intCast(j);
                }
            }
        }
        self.min_pair_sq = best_sq;
        self.min_pair_i = bi;
        self.min_pair_j = bj;
    }

    fn add(self: *CrossWitness, seg: [2]V) void {
        const m = scale(seg[0] + seg[1], 0.5);
        const d = seg[1] - seg[0];
        const w = @max(@sqrt(dot(d, d)), eps);
        self.sum += scale(m, w);
        self.weight += w;
        self.box = self.box.join(Box.point(seg[0])).join(Box.point(seg[1]));

        const n: usize = self.n_clusters;
        const merge_eps_sq = (eps * 16) * (eps * 16);
        var near_i: usize = 0;
        var near_sq = t.inf;
        for (0..n) |i| {
            const diff = m - self.clusters[i].mean();
            const sq = dot(diff, diff);
            if (sq < near_sq) {
                near_sq = sq;
                near_i = i;
            }
        }
        if (n < max_clusters) {
            if (n > 0 and near_sq <= merge_eps_sq) {
                self.clusters[near_i].sum += scale(m, w);
                self.clusters[near_i].weight += w;
            } else {
                self.clusters[n] = .{ .sum = scale(m, w), .weight = w };
                self.n_clusters += 1;
                if (self.n_clusters == max_clusters) self.updateMinPair();
            }
            return;
        }
        if (self.min_pair_sq < 0) self.updateMinPair();
        if (near_sq <= self.min_pair_sq) {
            self.clusters[near_i].sum += scale(m, w);
            self.clusters[near_i].weight += w;
            if (near_i == self.min_pair_i or near_i == self.min_pair_j) self.updateMinPair();
        } else {
            const i: usize = self.min_pair_i;
            const j: usize = self.min_pair_j;
            self.clusters[i].sum += self.clusters[j].sum;
            self.clusters[i].weight += self.clusters[j].weight;
            self.clusters[j] = .{ .sum = scale(m, w), .weight = w };
            self.updateMinPair();
        }
    }
    fn mean(self: CrossWitness) ?V {
        return if (self.weight > 0) scale(self.sum, 1.0 / self.weight) else null;
    }
};
/// Record every closed shell of `s` (other than `skip_cid`) that strictly
/// contains the crossing midpoint `p` (odd ray parity) into `cross_pairs`.
/// Uses the same 3-axis orthogonal lockstep traversal on large BVHs so distant
/// outlier shells or arbitrary rotations never degrade scaling.
noinline fn recordContainingShells(
    alloc: std.mem.Allocator,
    s_in: Shape,
    p: V,
    skip_cid: u32,
    other_cid: u32,
    swap_pair: bool,
    cross_pairs: *std.AutoHashMapUnmanaged(CrossPair, CrossWitness),
    c: *t.Control,
) !void {
    var s = s_in;
    if (s.tree_m == null and s.comps != null and s.comps.?.ray_tree != null) s.bindRayTree();
    const cp = s.comps orelse return;
    const has_dups = if (s.tree) |tr| tr.has_dups else false;
    const State = struct {
        stack: [65]u32,
        sp: usize,
        done: bool,
        ids: [32]u32,
        par: [32]u8,
        len: usize,
        extra: std.AutoHashMapUnmanaged(u32, u8),
        hit_set: RayHitSet,
    };
    const dirs = if (s.ray_dirs_ready) s.ray_dirs else shapeRayDirs(s.m, cp.ray_basis);
    const multi = if (s.tree) |tr| tr.nodes.len > 64 else false;
    const n_axes: usize = if (multi) 3 else 1;
    var st: [3]State = undefined;
    for (0..n_axes) |ax| {
        st[ax].stack[0] = 0;
        st[ax].sp = 1;
        st[ax].done = false;
        st[ax].len = 0;
        st[ax].extra = .{};
        st[ax].hit_set.len = 0;
        st[ax].hit_set.use_bits = false;
    }
    defer for (0..n_axes) |ax| st[ax].extra.deinit(alloc);
    const p_loc: ?V = if (s.inv_m) |im| invApplyStable(s.treeTransform(), im, p) else null;
    var d_locs: [3]V = undefined;
    if (s.inv_m) |im| {
        for (0..n_axes) |ax| {
            const wd: [3]f64 = dirs[ax];
            d_locs[ax] = scale(im.cols[0], wd[0]) + scale(im.cols[1], wd[1]) + scale(im.cols[2], wd[2]);
        }
    }

    var win_ax: usize = 0;
    outer: while (true) {
        var any_active = false;
        for (0..n_axes) |ax| {
            if (st[ax].done) continue;
            any_active = true;
            const d = dirs[ax];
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
                                if (has_dups and !st[ax].hit_set.insert(ti)) continue;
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
            const gop = try cross_pairs.getOrPut(alloc, key);
            if (!gop.found_existing) gop.value_ptr.* = .{};
        }
    }
    var it = st[win_ax].extra.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == 1) {
            const key: CrossPair = if (swap_pair) .{ .a = e.key_ptr.*, .b = other_cid } else .{ .a = other_cid, .b = e.key_ptr.* };
            const gop = try cross_pairs.getOrPut(alloc, key);
            if (!gop.found_existing) gop.value_ptr.* = .{};
        }
    }
}
/// Nearest positive ray hit with nearer-child-first BVH traversal and distance pruning.
noinline fn rayExit(s: Shape, p: V, d: V, c: *t.Control) !struct { exit: f64, grazed: bool } {
    const Node = struct { id: u32, dist: f64 };
    var near = t.inf;
    var grazed = false;
    const p_loc: ?V = if (s.inv_m) |im| invApplyStable(s.treeTransform(), im, p) else null;
    const d_loc: V = if (s.inv_m) |im| blk: {
        const wd: [3]f64 = d;
        break :blk scale(im.cols[0], wd[0]) + scale(im.cols[1], wd[1]) + scale(im.cols[2], wd[2]);
    } else @splat(0);
    const nodeRayDist = struct {
        inline fn run(sh: Shape, idx: u32, wp: V, wd: V, lp: ?V, ld: V) ?f64 {
            return if (lp) |ql| rayBoxDist(ql, ld, sh.local(idx)) else rayBoxDist(wp, wd, sh.bounds(idx));
        }
    }.run;
    const root_d = nodeRayDist(s, 0, p, d, p_loc, d_loc) orelse return .{ .exit = t.inf, .grazed = false };
    var stack: [65]Node = undefined;
    stack[0] = .{ .id = 0, .dist = root_d };
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const entry = stack[sp];
        if (entry.dist >= near) continue;
        try c.tick();
        const i = entry.id;
        if (s.only_comp_box) |ocb| if (s.bounds(i).distance(ocb) > eps * eps) continue;
        const n = s.count(i);
        if (n == 0) {
            const tr = s.tree orelse continue;
            const first = tr.nodes[i].first;
            const d0 = nodeRayDist(s, first, p, d, p_loc, d_loc);
            const d1 = nodeRayDist(s, first + 1, p, d, p_loc, d_loc);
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
            if (s.only_comp) |oc| if (s.comps) |cp| if (cp.componentOf(ti) != oc) continue;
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
    const pt_loc: ?Box = if (s.inv_m) |im| invLocalPointBox(s.treeTransform(), im, p) else null;
    const loc_scale_sq: f64 = if (s.inv_m) |im| minSingularScaleSq(s.treeTransform(), im) else 0.0;
    const nodeDist = struct {
        inline fn run(sh: Shape, idx: u32, wpt: Box, lpt: ?Box, lss: f64) f64 {
            var d = sh.bounds(idx).distance(wpt);
            if (lpt) |lp| d = @max(d, sh.local(idx).distance(lp) * lss);
            return d;
        }
    }.run;
    var best = t.inf;
    var best_face: ?Tri = null;
    var best_ti: u32 = 0;
    var stack: [65]Node = undefined;
    stack[0] = .{ .id = 0, .dist = nodeDist(s, 0, pt, pt_loc, loc_scale_sq) };
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const entry = stack[sp];
        if (entry.dist >= best) continue;
        try c.tick();
        const i = entry.id;
        if (s.only_comp_box) |ocb| if (s.bounds(i).distance(ocb) > eps * eps) continue;
        const n = s.count(i);
        if (n == 0) {
            const tr = s.tree orelse continue;
            const first = tr.nodes[i].first;
            const d0 = nodeDist(s, first, pt, pt_loc, loc_scale_sq);
            const d1 = nodeDist(s, first + 1, pt, pt_loc, loc_scale_sq);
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
        const ord = std.math.order(x.lb, y.lb);
        if (ord != .eq) return ord;
        const ord_a = std.math.order(x.a, y.a);
        if (ord_a != .eq) return ord_a;
        return std.math.order(x.b, y.b);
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
/// Upper bound on intermediate coordinate magnitude when transforming `local`
/// through `m`, used to bound cancellation error in slab-depth projections.
inline fn transformWorldMag(m: t.Transform, local: Box) f64 {
    const p = @max(@abs(local.lo), @abs(local.hi));
    var mag = @abs(m.offset);
    inline for (0..3) |i| mag += scale(@abs(m.cols[i]), @as([3]f64, p)[i]);
    return @max(@reduce(.Max, mag), 1.0);
}
/// Sound upper bound on `sup_{p in comp ∩ other} dist(p, boundary(other))`
/// from the 1D slab projections of `comp_in_frame` and `other_in_frame` along
/// `frame_m`'s three slab normals, padded by the per-frame floating-point
/// cancellation margin (accounting for local/world magnitudes and shear).
/// Uses `min(c.hi - o.lo, o.hi - c.lo, 0.5*(o.hi - o.lo))` per axis so touching
/// pairs cap tightly at their micro-overlap while zero-thickness sheets and
/// deeply contained components preserve their full interior depth.
noinline fn openBoxDepthBoundInFrame(comp_in_frame: Box, other_in_frame: Box, frame_m: t.Transform, world_mag: f64) f64 {
    const volume = @abs(frame_m.determinant());
    if (volume <= 1e-12) return t.inf;
    const cols = frame_m.cols;
    const c0 = @sqrt(dot(cols[0], cols[0]));
    const c1 = @sqrt(dot(cols[1], cols[1]));
    const c2 = @sqrt(dot(cols[2], cols[2]));
    const det_cond = @max(1.0, (c0 * c1 * c2) / volume);
    if (!std.math.isFinite(det_cond)) return t.inf;
    const c_lo: [3]f64 = comp_in_frame.lo;
    const c_hi: [3]f64 = comp_in_frame.hi;
    const o_lo: [3]f64 = other_in_frame.lo;
    const o_hi: [3]f64 = other_in_frame.hi;
    var upper = t.inf;
    inline for (0..3) |i| {
        const local_bound = @min(c_hi[i] - o_lo[i], @min(o_hi[i] - c_lo[i], 0.5 * (o_hi[i] - o_lo[i])));
        const n = cross(cols[(i + 1) % 3], cols[(i + 2) % 3]);
        const n_len = @sqrt(dot(n, n));
        if (n_len > 0) {
            const scale_i = volume / n_len;
            const loc_mag = @max(@max(@abs(c_lo[i]), @abs(c_hi[i])), @max(@abs(o_lo[i]), @abs(o_hi[i])));
            const axis_err = 64.0 * std.math.floatEps(f64) * det_cond * @max(world_mag, loc_mag * scale_i);
            if (!std.math.isFinite(axis_err)) return t.inf;
            upper = @min(upper, local_bound * scale_i + axis_err);
        }
    }
    return upper;
}
/// Tightest sound upper bound on `sup_{p in comp ∩ other} dist(p, boundary(other))`
/// across world axes, `other`'s local axes, `comp`'s local axes, and (when a
/// rotated PCA `ray_tree` is active on `other`) `other`'s PCA frame. Each frame
/// includes its conservative f64 cancellation margin before taking the minimum.
noinline fn openBoxDepthBound(
    comp_local: Box,
    s_m: t.Transform,
    comp_world: Box,
    other_local: Box,
    other: Shape,
    other_world: Box,
    s_from_other: ?t.Transform,
    other_from_s: ?t.Transform,
) f64 {
    const world_mag = @max(transformWorldMag(s_m, comp_local), transformWorldMag(other.m, other_local));
    const world_err = 64.0 * std.math.floatEps(f64) * world_mag;
    const c_lo: [3]f64 = comp_world.lo;
    const c_hi: [3]f64 = comp_world.hi;
    const o_lo: [3]f64 = other_world.lo;
    const o_hi: [3]f64 = other_world.hi;
    var upper = t.inf;
    inline for (0..3) |i| {
        upper = @min(upper, @min(c_hi[i] - o_lo[i], @min(o_hi[i] - c_lo[i], 0.5 * (o_hi[i] - o_lo[i]))) + world_err);
    }
    if (other_from_s) |m| {
        upper = @min(upper, openBoxDepthBoundInFrame(m.bounds(comp_local), other_local, other.m, world_mag));
    }
    if (s_from_other) |m| {
        upper = @min(upper, openBoxDepthBoundInFrame(comp_local, m.bounds(other_local), s_m, world_mag));
    }
    if (other.tree_m) |tm| {
        if (tm.relative(s_m)) |rel| {
            const tm_mag = @max(world_mag, transformWorldMag(tm, other.local(0)));
            upper = @min(upper, openBoxDepthBoundInFrame(rel.bounds(comp_local), other.local(0), tm, tm_mag));
        }
    }
    return upper;
}
/// Zero-allocation O(log N) check for whether triangle `ti` has an exact
/// opposite-winding duplicate on the same 3 `PosKey` vertices in `s.mesh`,
/// using `s`'s already-built local-space triangle BVH when present.
noinline fn hasOppositeTwin(s: Shape, ti: u32, c: *t.Control) !bool {
    const base = @as(usize, ti) * 3;
    const k0 = meshPosKey(s.mesh, s.mesh.indices[base + 0]);
    const k1 = meshPosKey(s.mesh, s.mesh.indices[base + 1]);
    const k2 = meshPosKey(s.mesh, s.mesh.indices[base + 2]);
    if (std.meta.eql(k0, k1) or std.meta.eql(k1, k2) or std.meta.eql(k2, k0)) return false;
    const isOpp = struct {
        inline fn check(m: t.Mesh, tj: u32, a0: PosKey, a1: PosKey, a2: PosKey) bool {
            const b = @as(usize, tj) * 3;
            const j0 = meshPosKey(m, m.indices[b + 0]);
            const j1 = meshPosKey(m, m.indices[b + 1]);
            const j2 = meshPosKey(m, m.indices[b + 2]);
            return (std.meta.eql(j0, a0) and std.meta.eql(j1, a2) and std.meta.eql(j2, a1)) or
                (std.meta.eql(j0, a2) and std.meta.eql(j1, a1) and std.meta.eql(j2, a0)) or
                (std.meta.eql(j0, a1) and std.meta.eql(j1, a0) and std.meta.eql(j2, a2));
        }
    }.check;
    if (s.tree) |tr| {
        const tri_loc = s.mesh.triangle(ti);
        // Any exact opposite twin shares the exact same 3 f32 vertices, so in a
        // spatial-split BVH (`has_dups`), at least one clipped fragment of the
        // twin must contain `tri_loc[0]`. Single-point containment prunes cleanly
        // in O(log N) even for spanning triangles.
        const query_box = if (tr.has_dups) Box.point(tri_loc[0]) else Box.triangle(tri_loc);
        var stack: [65]u32 = undefined;
        stack[0] = 0;
        var sp: usize = 1;
        while (sp > 0) {
            sp -= 1;
            const id = stack[sp];
            try c.tick();
            const node = tr.nodes[id];
            if (!node.box().contains(query_box)) continue;
            if (node.count == 0) {
                stack[sp] = node.first;
                stack[sp + 1] = node.first + 1;
                sp += 2;
                continue;
            }
            for (tr.ids[node.first..][0..node.count]) |tj| {
                if (tj == ti) continue;
                try c.tick();
                if (isOpp(s.mesh, tj, k0, k1, k2)) return true;
            }
        }
        return false;
    }
    const n = s.mesh.indices.len / 3;
    for (0..n) |tj_usize| {
        const tj: u32 = @intCast(tj_usize);
        if (tj == ti) continue;
        try c.tick();
        if (isOpp(s.mesh, tj, k0, k1, k2)) return true;
    }
    return false;
}
/// Interior witness probe for an uncrossed open component whose depth search
/// was pruned by `hard_tolerance_m`, preserving whole-mesh containment metadata
/// independently of tolerance. Tries fast finite witnesses first, then falls
/// back to an exact zero-tolerance branch-and-bound search that exits on the
/// first strictly interior witness found.
noinline fn openComponentHasInteriorPoint(
    alloc: std.mem.Allocator,
    s: Shape,
    s_comps: Components,
    comp: Component,
    comp_cid: u32,
    other: Shape,
    ob_cap: Box,
    open_cap: f64,
    c: *t.Control,
) !bool {
    const sv = s.m.apply(comp.sample);
    if (ob_cap.contains(Box.point(sv))) {
        const pr = try ray(other, sv, c);
        if (pr.inside and !pr.grazed and (try surfaceDistance(other, sv, c)) > eps) return true;
    }
    for (s_comps.unique_verts[comp.first_vert..][0..comp.vert_count]) |lv| {
        try c.tick();
        const w = s.m.apply(lv);
        if (!ob_cap.contains(Box.point(w))) continue;
        const pr = try ray(other, w, c);
        if (pr.inside and !pr.grazed and (try surfaceDistance(other, w, c)) > eps) return true;
    }
    const ob_center = ob_cap.center();
    for (s_comps.open_tris[comp.first_tri..][0..comp.tri_count]) |ti| {
        try c.tick();
        const tr = s.tri(ti);
        for ([2]V{ scale(tr[0] + tr[1] + tr[2], 1.0 / 3.0), closestPoint(ob_center, tr) }) |w| {
            if (!ob_cap.contains(Box.point(w))) continue;
            const pr = try ray(other, w, c);
            if (pr.inside and !pr.grazed and (try surfaceDistance(other, w, c)) > eps) return true;
        }
    }
    var dummy_box = Box{};
    const d = try maxOpenComponentDepth(alloc, s, s_comps, comp, comp_cid, other, ob_cap, open_cap, &dummy_box, c, 0.0, true);
    return d > eps;
}
pub noinline fn inspect(alloc: std.mem.Allocator, a_in: Shape, b_in: Shape, c: *t.Control) !Hit {
    if (a_in.mesh.indices.len < 3 or b_in.mesh.indices.len < 3) return .{};
    var a = a_in;
    var b = b_in;
    const identity_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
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
        a.bindRayTree();
        b.bindRayTree();
        a.ray_dirs = shapeRayDirs(a.m, a_comps.ray_basis);
        b.ray_dirs = shapeRayDirs(b.m, b_comps.ray_basis);
        a.ray_dirs_ready = true;
        b.ray_dirs_ready = true;
        if (a_comps.any_closed or b_comps.any_closed) {
            if (!a_comps.all_closed or !b_comps.all_closed) {
                var max_open: f64 = 0;
                if (a_comps.any_closed) {
                    const acb = a.m.bounds(a_comps.closed_local_bounds);
                    const bnd = openBoxDepthBound(b.mesh.bounds, b.m, bb, a_comps.closed_local_bounds, a, acb, b_from_a, a_from_b);
                    if (bnd > eps) max_open = @max(max_open, bnd);
                }
                if (b_comps.any_closed) {
                    const bcb = b.m.bounds(b_comps.closed_local_bounds);
                    const bnd = openBoxDepthBound(a.mesh.bounds, a.m, ab, b_comps.closed_local_bounds, b, bcb, a_from_b, b_from_a);
                    if (bnd > eps) max_open = @max(max_open, bnd);
                }
                extent = @max(closed_extent, max_open);
            }
            hard = extent > eps and extent >= c.req.hard_tolerance_m;
        }
    } else {
        // Separated clearance-only pairs skip topology/ray-tree construction;
        // reuse already-cached components if a previous touching pair built them.
        if (a.comps_slot) |slot| if (slot.*) |existing| {
            a_comps = existing;
            a.comps = existing;
        };
        if (b.comps_slot) |slot| if (slot.*) |existing| {
            b_comps = existing;
            b.comps = existing;
        };
    }
    if (!hard and hit.closest.sq == 0) return hit;
    const solid_extent = if (a_comps.all_closed and b_comps.all_closed) closed_extent else extent;
    var a_crossed_stack: [64]bool = undefined;
    var b_crossed_stack: [64]bool = undefined;
    @memset(&a_crossed_stack, false);
    @memset(&b_crossed_stack, false);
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
    var cross_pairs: std.AutoHashMapUnmanaged(CrossPair, CrossWitness) = .{};
    defer cross_pairs.deinit(alloc);
    const bvh_a_from_b = a.treeTransform().relative(b.treeTransform());
    const bvh_b_from_a = b.treeTransform().relative(a.treeTransform());
    const isIdentityLinear = struct {
        inline fn run(m: t.Transform) bool {
            const c0: [3]f64 = m.cols[0];
            const c1: [3]f64 = m.cols[1];
            const c2: [3]f64 = m.cols[2];
            return c0[0] == 1 and c0[1] == 0 and c0[2] == 0 and
                c1[0] == 0 and c1[1] == 1 and c1[2] == 0 and
                c2[0] == 0 and c2[1] == 0 and c2[2] == 1;
        }
    }.run;
    const a_pure_trans = isIdentityLinear(a.treeTransform());
    const b_pure_trans = isIdentityLinear(b.treeTransform());
    const a_mesh_pure = isIdentityLinear(a.m) and !a.flipped;
    const b_mesh_pure = isIdentityLinear(b.m) and !b.flipped;
    const a_tree_off = a.treeTransform().offset;
    const b_tree_off = b.treeTransform().offset;
    const a_m_off = a.m.offset;
    const b_m_off = b.m.offset;
    const fastNodeBox = struct {
        inline fn run(sh: Shape, idx: u32, pure: bool, off: V) Box {
            if (pure) {
                const l = sh.local(idx);
                return .{ .lo = l.lo + off, .hi = l.hi + off };
            }
            return sh.bounds(idx);
        }
    }.run;
    const fastTri = struct {
        inline fn run(sh: Shape, ti: u32, pure: bool, off: V) Tri {
            if (pure) {
                const base = @as(usize, ti) * 3;
                const v0 = sh.mesh.indices[base + 0];
                const v1 = sh.mesh.indices[base + 1];
                const v2 = sh.mesh.indices[base + 2];
                const p0 = sh.mesh.vertices[@as(usize, v0) * sh.mesh.stride ..][0..3];
                const p1 = sh.mesh.vertices[@as(usize, v1) * sh.mesh.stride ..][0..3];
                const p2 = sh.mesh.vertices[@as(usize, v2) * sh.mesh.stride ..][0..3];
                return .{
                    @as(V, .{ p0[0], p0[1], p0[2] }) + off,
                    @as(V, .{ p1[0], p1[1], p1[2] }) + off,
                    @as(V, .{ p2[0], p2[1], p2[2] }) + off,
                };
            }
            return sh.tri(ti);
        }
    }.run;
    const both_pure_trans = a_pure_trans and b_pure_trans;
    const rel_pure_trans = if (bvh_a_from_b) |m| isIdentityLinear(m) else false;
    const rel_off: V = if (bvh_a_from_b) |m| m.offset else @splat(0);
    const init_closest_sq = hit.closest.sq;
    const both_oriented_single = a_comps.tri_convex_nbr.len != 0 and b_comps.tri_convex_nbr.len != 0;
    const localConvexEdgeReject = struct {
        inline fn separatesOther(face: Tri, other_tri: Tri, other_norm: V, p_pt: V) bool {
            const cr = cross(face[1] - face[0], face[2] - face[0]);
            const l_sq = dot(cr, cr);
            if (l_sq <= 0) return false;
            const inv_l = 1.0 / @sqrt(l_sq);
            const n_f = scale(cr, inv_l);
            // `p_pt` must lie outside or grazing `face` (never strictly inside `A`).
            if (dot(p_pt - face[0], n_f) < -eps * 0.25) return false;
            // `other_tri` must lie in the closed exterior (+n_f) half-space of `face`,
            // and if coplanar with `face`, must face the opposite way (external contact).
            const d0 = dot(other_tri[0] - face[0], n_f);
            const d1 = dot(other_tri[1] - face[0], n_f);
            const d2 = dot(other_tri[2] - face[0], n_f);
            if (d0 < -eps or d1 < -eps or d2 < -eps) return false;
            const dmax = @max(d0, @max(d1, d2));
            return dmax > eps or dot(other_norm, n_f) < -0.5;
        }
        inline fn run(s: Shape, comps: Components, ti: u32, tr: Tri, other_tri: Tri, other_norm: V, m_pt: V, p_pt: V, pure: bool, off: V) bool {
            const margin_sq = (eps * 64) * (eps * 64);
            // 1. If `m_pt` is at a strictly non-reflex (locally convex) vertex of `tr`,
            //    check whether any face in that vertex's 1-ring star separates `other_tri`
            //    onto the exterior half-space while keeping `p_pt` outside/grazing `s`.
            if (comps.tri_convex_vert.len != 0) {
                const cvs = comps.tri_convex_vert[ti];
                inline for (0..3) |ci| {
                    const local_c: usize = if (s.flipped and ci != 0) (3 - ci) else ci;
                    const cv = cvs[local_c];
                    if (cv != std.math.maxInt(u32)) {
                        const dv = m_pt - tr[ci];
                        if (dot(dv, dv) <= margin_sq) {
                            const off0 = comps.vert_tri_off[cv];
                            const off1 = comps.vert_tri_off[cv + 1];
                            for (comps.vert_tris[off0..off1]) |inc_ti| {
                                if (inc_ti == ti) continue;
                                const inc_tr = fastTri(s, inc_ti, pure, off);
                                if (separatesOther(inc_tr, other_tri, other_norm, p_pt)) return true;
                            }
                        }
                    }
                }
            }
            // 2. If `m_pt` lies strictly inside a convex edge of `tr`, check whether
            //    the adjacent convex face separates `other_tri` onto its exterior half-space
            //    while keeping `p_pt` outside/grazing `s`.
            const nbrs = comps.tri_convex_nbr[ti];
            inline for (0..3) |e| {
                const local_e = if (s.flipped) (2 - e) else e;
                const nbr = nbrs[local_e];
                if (nbr != std.math.maxInt(u32)) {
                    const va = tr[e];
                    const vb = tr[(e + 1) % 3];
                    const edge_v = vb - va;
                    const len2 = dot(edge_v, edge_v);
                    if (len2 > (eps * 128) * (eps * 128)) {
                        const t_proj = dot(m_pt - va, edge_v) / len2;
                        if (t_proj > 0 and t_proj < 1.0 and
                            t_proj * t_proj * len2 > margin_sq and
                            (1.0 - t_proj) * (1.0 - t_proj) * len2 > margin_sq)
                        {
                            const q = va + scale(edge_v, t_proj);
                            const diff = m_pt - q;
                            if (dot(diff, diff) <= (eps * 4) * (eps * 4)) {
                                const adj_tri = fastTri(s, nbr, pure, off);
                                if (separatesOther(adj_tri, other_tri, other_norm, p_pt)) return true;
                            }
                        }
                    }
                }
            }
            return false;
        }
    }.run;
    const any_tree_splits = (a.tree != null and a.tree.?.has_dups) or (b.tree != null and b.tree.?.has_dups);
    var seen_chords: std.AutoHashMapUnmanaged(u64, void) = .{};
    defer seen_chords.deinit(alloc);
    var heap = std.PriorityQueue(Entry, void, Entry.order).initContext({});
    defer heap.deinit(alloc);
    var dfs_extra: std.ArrayList([2]u32) = .empty;
    defer dfs_extra.deinit(alloc);
    while (true) {
        var best_pa: ?u32 = null;
        var best_pb: ?u32 = null;
        const hard_only = hit.closest.sq == 0;
        var dfs_buf: [256][2]u32 = undefined;
        var dfs_sp: usize = 0;
        dfs_extra.clearRetainingCapacity();
        if (hard_only) {
            if (ab.distance(bb) == 0) {
                dfs_buf[0] = .{ 0, 0 };
                dfs_sp = 1;
            }
        } else {
            try heap.push(alloc, .{ .a = 0, .b = 0, .lb = ab.distance(bb) });
        }
        while (true) {
            const e: Entry = if (hard_only) blk: {
                if (dfs_extra.items.len > 0) {
                    const pair = dfs_extra.pop().?;
                    break :blk .{ .a = pair[0], .b = pair[1], .lb = 0 };
                }
                if (dfs_sp == 0) break;
                dfs_sp -= 1;
                break :blk .{ .a = dfs_buf[dfs_sp][0], .b = dfs_buf[dfs_sp][1], .lb = 0 };
            } else (heap.pop() orelse break);
            try c.tick();
            if (e.lb > 0 and e.lb >= hit.closest.sq) break;
            const an = a.count(e.a);
            const bn = b.count(e.b);
            if (an == 0 or bn == 0) {
                const a_box = fastNodeBox(a, e.a, a_pure_trans, a_tree_off);
                const b_box = fastNodeBox(b, e.b, b_pure_trans, b_tree_off);
                const a_ext = @max(a_box.hi - a_box.lo, @as(V, @splat(0)));
                const b_ext = @max(b_box.hi - b_box.lo, @as(V, @splat(0)));
                const a_area = a_ext[0] * a_ext[1] + a_ext[1] * a_ext[2] + a_ext[2] * a_ext[0];
                const b_area = b_ext[0] * b_ext[1] + b_ext[1] * b_ext[2] + b_ext[2] * b_ext[0];
                const splitA = bn != 0 or (an == 0 and a_area >= b_area);
                const first = if (splitA) a.tree.?.nodes[e.a].first else b.tree.?.nodes[e.b].first;
                const fixed_local = if (hard_only and !both_pure_trans) (if (splitA) b.local(e.b) else a.local(e.a)) else Box{};
                for (0..2) |k| {
                    const child = first + @as(u32, @intCast(k));
                    const ai = if (splitA) child else e.a;
                    const bi = if (splitA) e.b else child;
                    const ca_box = if (splitA) fastNodeBox(a, child, a_pure_trans, a_tree_off) else a_box;
                    const cb_box = if (splitA) b_box else fastNodeBox(b, child, b_pure_trans, b_tree_off);
                    if (hard_only) {
                        if (!(@reduce(.And, ca_box.lo <= cb_box.hi) and @reduce(.And, cb_box.lo <= ca_box.hi))) continue;
                        if (!both_pure_trans) {
                            const al = if (splitA) a.local(child) else fixed_local;
                            const bl = if (splitA) fixed_local else b.local(child);
                            if (rel_pure_trans) {
                                const bl_in_a = Box{ .lo = bl.lo + rel_off, .hi = bl.hi + rel_off };
                                if (al.distance(bl_in_a) > eps * eps) continue;
                            } else {
                                if (bvh_a_from_b) |m| if (al.distance(m.bounds(bl)) > eps * eps) continue;
                                if (bvh_b_from_a) |m| if (bl.distance(m.bounds(al)) > eps * eps) continue;
                            }
                        }
                        if (dfs_sp < dfs_buf.len) {
                            dfs_buf[dfs_sp] = .{ ai, bi };
                            dfs_sp += 1;
                        } else {
                            try dfs_extra.append(alloc, .{ ai, bi });
                        }
                    } else {
                        const lb = ca_box.distance(cb_box);
                        if (lb == 0 or lb < hit.closest.sq) {
                            try heap.push(alloc, .{ .a = ai, .b = bi, .lb = lb });
                        }
                    }
                }
                continue;
            }
            var b_idx_buf: [8]u32 = undefined;
            var b_tri_buf: [8]Tri = undefined;
            var b_box_buf: [8]Box = undefined;
            var b_norm_buf: [8]V = undefined;
            var b_norm_ready: [8]bool = @splat(false);
            var b_valid_buf: [8]bool = undefined;
            const use_b_cache = an > 1 and bn <= b_tri_buf.len;
            if (use_b_cache) {
                for (0..bn) |bi| {
                    const pb_idx = b.prim(e.b, bi);
                    b_idx_buf[bi] = pb_idx;
                    if (b.triCancelled(pb_idx)) {
                        b_valid_buf[bi] = false;
                    } else {
                        b_valid_buf[bi] = true;
                        const tb = fastTri(b, pb_idx, b_mesh_pure, b_m_off);
                        b_tri_buf[bi] = tb;
                        b_box_buf[bi] = .{ .lo = @min(tb[0], tb[1], tb[2]), .hi = @max(tb[0], tb[1], tb[2]) };
                    }
                }
            }
            for (0..an) |ai| {
                const pa_idx = a.prim(e.a, ai);
                if (a.triCancelled(pa_idx)) continue;
                const ta = fastTri(a, pa_idx, a_mesh_pure, a_m_off);
                const ta_box = Box{ .lo = @min(ta[0], ta[1], ta[2]), .hi = @max(ta[0], ta[1], ta[2]) };
                const ta_closed = a.triClosed(pa_idx);
                var ta_norm: V = undefined;
                var ta_norm_ready = false;
                for (0..bn) |bi| {
                    try c.tick();
                    const pb_idx = if (use_b_cache) b_idx_buf[bi] else b.prim(e.b, bi);
                    if (use_b_cache) {
                        if (!b_valid_buf[bi]) continue;
                    } else if (b.triCancelled(pb_idx)) continue;
                    const tb = if (use_b_cache) b_tri_buf[bi] else fastTri(b, pb_idx, b_mesh_pure, b_m_off);
                    const tb_box = if (use_b_cache) b_box_buf[bi] else Box{ .lo = @min(tb[0], tb[1], tb[2]), .hi = @max(tb[0], tb[1], tb[2]) };
                    if (hard_only) {
                        if (!(@reduce(.And, ta_box.lo <= tb_box.hi) and @reduce(.And, tb_box.lo <= ta_box.hi))) continue;
                        if (!hard) continue;
                    } else {
                        const lb = ta_box.distance(tb_box);
                        if (lb > 0 and lb >= hit.closest.sq) continue;
                        if (c.req.flags & 2 != 0 and hit.closest.sq > 0) {
                            const prev_sq = hit.closest.sq;
                            distance(ta, tb, &hit.closest);
                            if (hit.closest.sq < prev_sq) {
                                best_pa = pa_idx;
                                best_pb = pb_idx;
                            }
                        }
                        if (!hard or lb > 0) continue;
                    }
                    const tb_closed = b.triClosed(pb_idx);
                    if (!ta_closed and !tb_closed) continue;
                    if (!ta_norm_ready) {
                        ta_norm = normal(ta);
                        ta_norm_ready = true;
                    }
                    const tb_norm = if (use_b_cache) blk: {
                        if (!b_norm_ready[bi]) {
                            b_norm_buf[bi] = normal(tb);
                            b_norm_ready[bi] = true;
                        }
                        break :blk b_norm_buf[bi];
                    } else normal(tb);
                    const seg = chordFast(ta, ta_norm, ta_box, tb, tb_norm, tb_box) orelse continue;
                    const ca_comp = a_comps.componentOf(pa_idx);
                    const cb_comp = b_comps.componentOf(pb_idx);
                    const m = t.scale(seg[0] + seg[1], 0.5);
                    if (ta_closed and tb_closed) {
                        const d = unit(-ta_norm - tb_norm);
                        if (dot(d, d) == 0) continue;
                        // Confirm a point strictly inside both solids (never grazed)
                        // before measuring the inward chord.
                        const p = m + scale(d, eps * 8);
                        if (both_oriented_single) {
                            if (localConvexEdgeReject(a, a_comps, pa_idx, ta, tb, tb_norm, m, p, a_mesh_pure, a_m_off)) continue;
                            if (localConvexEdgeReject(b, b_comps, pb_idx, tb, ta, ta_norm, m, p, b_mesh_pure, b_m_off)) continue;
                        }
                        if (any_tree_splits) {
                            const pair_key = (@as(u64, pa_idx) << 32) | pb_idx;
                            const sgop = try seen_chords.getOrPut(alloc, pair_key);
                            if (sgop.found_existing) continue;
                        }
                        // If both solids are outward-oriented single manifolds and one
                        // triangle lies strictly on the exterior (+normal) half-space of
                        // the other, confirm `p` is actually inside both solids before
                        // flagging `a_crossed`/`b_crossed` (prevents reflex-corner flush
                        // touches from triggering full-mesh vertex scans while never
                        // suppressing interior tangencies or genuine overlap witnesses).
                        const exterior_touch = if (both_oriented_single) blk: {
                            const a0 = dot(ta[0] - tb[0], tb_norm);
                            const a1 = dot(ta[1] - tb[0], tb_norm);
                            const a2 = dot(ta[2] - tb[0], tb_norm);
                            if (@min(a0, @min(a1, a2)) >= -eps and @max(a0, @max(a1, a2)) > eps) break :blk true;
                            const b0 = dot(tb[0] - ta[0], ta_norm);
                            const b1 = dot(tb[1] - ta[0], ta_norm);
                            const b2 = dot(tb[2] - ta[0], ta_norm);
                            break :blk @min(b0, @min(b1, b2)) >= -eps and @max(b0, @max(b1, b2)) > eps;
                        } else false;
                        if (!exterior_touch) {
                            a_crossed[ca_comp] = true;
                            b_crossed[cb_comp] = true;
                            const cp_gop = try cross_pairs.getOrPut(alloc, .{ .a = ca_comp, .b = cb_comp });
                            if (!cp_gop.found_existing) cp_gop.value_ptr.* = .{};
                            if (c.req.flags & 32 == 0) {
                                if (b_comps.closed_count > 1) {
                                    try recordContainingShells(alloc, b, m, cb_comp, ca_comp, false, &cross_pairs, c);
                                }
                                if (a_comps.closed_count > 1) {
                                    try recordContainingShells(alloc, a, m, ca_comp, cb_comp, true, &cross_pairs, c);
                                }
                            }
                        }
                        const pa = try ray(a, p, c);
                        if (!pa.inside or pa.grazed) continue;
                        const pb = try ray(b, p, c);
                        if (!pb.inside or pb.grazed) continue;
                        if (exterior_touch) {
                            a_crossed[ca_comp] = true;
                            b_crossed[cb_comp] = true;
                            const cp_gop = try cross_pairs.getOrPut(alloc, .{ .a = ca_comp, .b = cb_comp });
                            if (!cp_gop.found_existing) cp_gop.value_ptr.* = .{};
                        }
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
                            if (cross_pairs.getPtr(.{ .a = ca_comp, .b = cb_comp })) |w| w.add(seg);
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
                            if (cross_pairs.getPtr(.{ .a = ca_comp, .b = cb_comp })) |w| w.add(seg);
                        }
                    } else if (ta_closed != tb_closed) {
                        if (any_tree_splits) {
                            const pair_key = (@as(u64, pa_idx) << 32) | pb_idx;
                            const sgop = try seen_chords.getOrPut(alloc, pair_key);
                            if (sgop.found_existing) continue;
                        }
                        a_crossed[ca_comp] = true;
                        b_crossed[cb_comp] = true;
                        const cp_gop = try cross_pairs.getOrPut(alloc, .{ .a = ca_comp, .b = cb_comp });
                        if (!cp_gop.found_existing) cp_gop.value_ptr.* = .{};
                        if (c.req.flags & 32 == 0) {
                            if (tb_closed and b_comps.closed_count > 1) {
                                try recordContainingShells(alloc, b, m, cb_comp, ca_comp, false, &cross_pairs, c);
                            }
                            if (ta_closed and a_comps.closed_count > 1) {
                                try recordContainingShells(alloc, a, m, ca_comp, cb_comp, true, &cross_pairs, c);
                            }
                        }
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
        // For separated clearance-only pairs with cold component caches, lazily
        // check whether the winning triangle has an opposite-winding twin; only
        // resolve components (without PCA ray_tree) and retry if it was cancelled.
        if (may_hard or best_pa == null or best_pb == null) break;
        var retry = false;
        if (a.comps == null and try hasOppositeTwin(a, best_pa.?, c)) {
            a_comps = try buildComponentsOpts(local_comps_arena.allocator(), alloc, a.mesh, c, false);
            a.comps = a_comps;
            if (a.triCancelled(best_pa.?)) retry = true;
        }
        if (b.comps == null and try hasOppositeTwin(b, best_pb.?, c)) {
            b_comps = try buildComponentsOpts(local_comps_arena.allocator(), alloc, b.mesh, c, false);
            b.comps = b_comps;
            if (b.triCancelled(best_pb.?)) retry = true;
        }
        if (!retry) break;
        hit.closest = .{ .sq = init_closest_sq };
        heap.deinit(alloc);
        heap = std.PriorityQueue(Entry, void, Entry.order).initContext({});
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
                const ob_cap = other.m.bounds(other_local);
                if (ob_cap.distance(cb) > 0) continue;

                if (!comp.closed) {
                    // Open components have no volumetric thickness of their own.
                    // Bound interior surface distance tightly across world and
                    // local slab axes before entering exact branch-and-bound.
                    const open_cap = openBoxDepthBound(comp.bounds, s.m, cb, other_local, other, ob_cap, s_from_other, other_from_s);
                    if (open_cap <= eps) continue;
                    var max_depth: f64 = 0;
                    if (c.req.hard_tolerance_m <= 0 or open_cap >= c.req.hard_tolerance_m) {
                        max_depth = try maxOpenComponentDepth(alloc, s, s_comps, comp, @intCast(cid), other, ob_cap, open_cap, &hit.box, c, c.req.hard_tolerance_m, false);
                    }
                    if (max_depth > eps) {
                        if (!comp_crossed) inside_uncrossed_comps += 1;
                        hit.depth = @max(hit.depth, max_depth);
                    } else if (c.req.hard_tolerance_m > 0 and check_containment and !comp_crossed and !any_crossed_comp and s_comps.items.len > 1 and ob_all.contains(cb)) {
                        // Even when hard_tolerance_m pruned either the whole component
                        // or every constituent triangle inside maxOpenComponentDepth,
                        // preserve whole-mesh containment metadata.
                        if (try openComponentHasInteriorPoint(alloc, s, s_comps, comp, @intCast(cid), other, ob_cap, open_cap, c)) {
                            inside_uncrossed_comps += 1;
                        }
                    }
                    continue;
                }

                if (comp_crossed) {
                    const comp_overlap = Box{ .lo = @max(cb.lo, ob_cap.lo), .hi = @min(cb.hi, ob_cap.hi) };
                    const cap_depth = @min(
                        @reduce(.Min, comp_overlap.hi - comp_overlap.lo),
                        boxOverlapDepth(comp.bounds, s.m, other_local, s_from_other),
                        boxOverlapDepth(other_local, other.m, comp.bounds, other_from_s),
                        other_min_dim,
                    );
                    if (s.tree != null and s_comps.items.len == 1 and comp.vert_count >= 128 and comp_overlap.area() < cb.area() * 0.5) {
                        // On single-component large meshes (e.g. terrain/grids), a vertex
                        // inside `ob` must belong to a triangle whose BVH leaf overlaps `ob`.
                        // Stream overlapping leaves directly with PosKey deduplication; multi-
                        // component meshes iterate each component's own `unique_verts` in O(N).
                        var seen_pos: std.AutoHashMapUnmanaged(PosKey, void) = .{};
                        defer seen_pos.deinit(alloc);
                        var todo: [65]u32 = undefined;
                        todo[0] = 0;
                        var sp: usize = 1;
                        while (sp > 0) {
                            sp -= 1;
                            const id = todo[sp];
                            try c.tick();
                            if (s.bounds(id).distance(ob) > eps * eps) continue;
                            const n = s.count(id);
                            if (n == 0) {
                                const first = s.tree.?.nodes[id].first;
                                todo[sp] = first;
                                todo[sp + 1] = first + 1;
                                sp += 2;
                                continue;
                            }
                            for (0..n) |k| {
                                try c.tick();
                                const ti = s.prim(id, k);
                                if (s.triCancelled(ti) or !s.triClosed(ti)) continue;
                                if (s_comps.componentOf(ti) != cid) continue;
                                const base = @as(usize, ti) * 3;
                                const v0 = s.mesh.indices[base + 0];
                                const v1 = s.mesh.indices[base + 1];
                                const v2 = s.mesh.indices[base + 2];
                                if (v0 == v1 or v1 == v2 or v2 == v0) continue;
                                const p0 = s.mesh.vertices[@as(usize, v0) * s.mesh.stride ..][0..3].*;
                                const p1 = s.mesh.vertices[@as(usize, v1) * s.mesh.stride ..][0..3].*;
                                const p2 = s.mesh.vertices[@as(usize, v2) * s.mesh.stride ..][0..3].*;
                                const k0 = posKey(p0);
                                const k1 = posKey(p1);
                                const k2 = posKey(p2);
                                if (std.meta.eql(k0, k1) or std.meta.eql(k1, k2) or std.meta.eql(k2, k0)) continue;
                                for ([3][3]f32{ p0, p1, p2 }, [3]PosKey{ k0, k1, k2 }) |xyz, pk| {
                                    const w = s.m.apply(.{ xyz[0], xyz[1], xyz[2] });
                                    if (!ob.contains(Box.point(w))) continue;
                                    const gop = try seen_pos.getOrPut(alloc, pk);
                                    if (gop.found_existing) continue;
                                    try c.tick();
                                    const pr = try ray(other, w, c);
                                    if (!pr.inside or pr.grazed) continue;
                                    const sd = try surfaceDistanceWithFace(other, w, c);
                                    if (!other.pointAllowed(pr.allowed_odd, sd.tri_idx)) continue;
                                    if (sd.dist <= eps) continue;
                                    hit.depth = @max(hit.depth, @min(sd.dist, cap_depth));
                                    hit.box = hit.box.join(Box.point(w));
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
                            const sd = try surfaceDistanceWithFace(other, w, c);
                            if (!other.pointAllowed(pr.allowed_odd, sd.tri_idx)) continue;
                            if (sd.dist <= eps) continue;
                            hit.depth = @max(hit.depth, @min(sd.dist, cap_depth));
                            hit.box = hit.box.join(Box.point(w));
                        }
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
            const s_world_box = s.m.bounds(s.mesh.bounds);
            if (!any_crossed_comp and check_containment and inside_uncrossed_comps == s_comps.items.len and ob_all.contains(s_world_box) and hit.depth > eps) {
                hit.contained = true;
                hit.box = s_world_box;
                return hit;
            }
        }
        if (cross_pairs.count() > 0 and hit.depth > eps) {
            try measureThroughObstruction(alloc, a, a_comps, b, b_comps, &cross_pairs, a_from_b, b_from_a, &hit, c);
        }
    }
    return hit;
}

const SliceEdgeKey = [2]PosKey;
const SliceSeg2 = struct {
    a: [2]f64,
    b: [2]f64,
    key_a: SliceEdgeKey,
    key_b: SliceEdgeKey,
};

const Loop2D = struct {
    start: usize,
    len: usize,
    abs_area: f64,
};

fn slicePoint2D(p: V, origin: V, u: V, v: V) [2]f64 {
    const q = p - origin;
    return .{ dot(q, u), dot(q, v) };
}

/// Slice ONLY component `cid`'s closed triangles by plane `(plane_origin, sweep)`
/// using symbolic perturbation (`s <= 0` vs `s > 0`) so vertices lying directly
/// on the plane still produce exact degree-2 closed topological loops.
noinline fn sliceComponent2D(
    alloc: std.mem.Allocator,
    shell: Shape,
    shell_comps: Components,
    cid: u32,
    comp_world_box: Box,
    plane_origin: V,
    sweep: V,
    u: V,
    v: V,
    segs: *std.ArrayList(SliceSeg2),
    c: *t.Control,
) !void {
    const coord_mag = @max(@reduce(.Max, @abs(plane_origin)), 1.0);
    const box_pad = @max(eps, 64.0 * std.math.floatEps(f64) * coord_mag);
    const tri_count = shell.mesh.indices.len / 3;

    const visitTri = struct {
        fn run(
            a: std.mem.Allocator,
            sh: Shape,
            cp: Components,
            comp_id: u32,
            ti: u32,
            p_orig: V,
            sw: V,
            ux: V,
            vx: V,
            out: *std.ArrayList(SliceSeg2),
        ) !void {
            if (!sh.triClosed(ti) or cp.componentOf(ti) != comp_id) return;
            const base = @as(usize, ti) * 3;
            const vi = [3]u32{ sh.mesh.indices[base + 0], sh.mesh.indices[base + 1], sh.mesh.indices[base + 2] };
            if (vi[0] == vi[1] or vi[1] == vi[2] or vi[2] == vi[0]) return;
            const ks = [3]PosKey{
                meshPosKey(sh.mesh, vi[0]),
                meshPosKey(sh.mesh, vi[1]),
                meshPosKey(sh.mesh, vi[2]),
            };
            if (std.meta.eql(ks[0], ks[1]) or std.meta.eql(ks[1], ks[2]) or std.meta.eql(ks[2], ks[0])) return;
            const raw = sh.mesh.triangle(ti);
            const rel = [3]V{ sh.m.apply(raw[0]) - p_orig, sh.m.apply(raw[1]) - p_orig, sh.m.apply(raw[2]) - p_orig };
            const sd = [3]f64{
                dot(rel[0], sw),
                dot(rel[1], sw),
                dot(rel[2], sw),
            };
            const pos = [3]bool{ sd[0] > 0, sd[1] > 0, sd[2] > 0 };
            if (pos[0] == pos[1] and pos[1] == pos[2]) return;

            var hit_pts: [2][2]f64 = undefined;
            var hit_keys: [2]SliceEdgeKey = undefined;
            var nh: usize = 0;
            const edge_pairs = [3][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } };
            inline for (edge_pairs) |ep| {
                const ia = ep[0];
                const ib = ep[1];
                if (pos[ia] != pos[ib]) {
                    // Canonical endpoint order: `lo` has `sd <= 0`, `hi` has `sd > 0`,
                    // so adjacent triangles sharing this 3D edge compute identical points.
                    const lo = if (!pos[ia]) ia else ib;
                    const hi = if (!pos[ia]) ib else ia;
                    const denom = sd[hi] - sd[lo];
                    const frac = if (denom > 0) clamp((-sd[lo]) / denom) else 0.0;
                    const q_rel = rel[lo] + scale(rel[hi] - rel[lo], frac);
                    hit_pts[nh] = .{ dot(q_rel, ux), dot(q_rel, vx) };
                    hit_keys[nh] = if (posKeyLess(ks[lo], ks[hi])) .{ ks[lo], ks[hi] } else .{ ks[hi], ks[lo] };
                    nh += 1;
                }
            }
            if (nh == 2) {
                try out.append(a, .{
                    .a = hit_pts[0],
                    .b = hit_pts[1],
                    .key_a = hit_keys[0],
                    .key_b = hit_keys[1],
                });
            }
        }
    }.run;

    const nodeHitsPlane = struct {
        inline fn run(b: Box, p_orig: V, sw: V, pad: f64) bool {
            const sa: [3]f64 = sw;
            const po: [3]f64 = p_orig;
            const blo: [3]f64 = b.lo;
            const bhi: [3]f64 = b.hi;
            var lo: f64 = 0;
            var hi: f64 = 0;
            inline for (0..3) |k| {
                const a0 = sa[k] * (blo[k] - po[k]);
                const a1 = sa[k] * (bhi[k] - po[k]);
                lo += @min(a0, a1);
                hi += @max(a0, a1);
            }
            return lo <= pad and hi >= -pad;
        }
    }.run;

    if (shell.tree) |tr| {
        const has_splits = tr.has_dups;
        var seen_tris: std.AutoHashMapUnmanaged(u32, void) = .{};
        defer seen_tris.deinit(alloc);
        var todo: [65]u32 = undefined;
        todo[0] = 0;
        var sp: usize = 1;
        while (sp > 0) {
            sp -= 1;
            const id = todo[sp];
            try c.tick();
            const nb = shell.bounds(id);
            if (nb.distance(comp_world_box) > box_pad * box_pad) continue;
            if (!nodeHitsPlane(nb, plane_origin, sweep, box_pad)) continue;
            const n = shell.count(id);
            if (n == 0) {
                const first = tr.nodes[id].first;
                todo[sp] = first;
                todo[sp + 1] = first + 1;
                sp += 2;
                continue;
            }
            for (0..n) |k| {
                try c.tick();
                const ti = shell.prim(id, k);
                if (has_splits) {
                    const tgop = try seen_tris.getOrPut(alloc, ti);
                    if (tgop.found_existing) continue;
                }
                try visitTri(alloc, shell, shell_comps, cid, ti, plane_origin, sweep, u, v, segs);
            }
        }
    } else {
        for (0..tri_count) |ti| {
            try c.tick();
            try visitTri(alloc, shell, shell_comps, cid, @intCast(ti), plane_origin, sweep, u, v, segs);
        }
    }
}

/// Chain 2D slice segments into strictly closed manifold polygon loops via exact
/// 3D `SliceEdgeKey` matching. Returns `false` if any slice vertex is open or
/// non-manifold (degree != 2), preventing open or broken sections from passing.
noinline fn chainSliceLoops(
    alloc: std.mem.Allocator,
    segs: []const SliceSeg2,
    loop_pts: *std.ArrayList([2]f64),
    loops: *std.ArrayList(Loop2D),
    c: *t.Control,
) !bool {
    return chainSliceLoopsMin(alloc, segs, loop_pts, loops, 2, c);
}

noinline fn chainSliceLoopsMin(
    alloc: std.mem.Allocator,
    segs: []const SliceSeg2,
    loop_pts: *std.ArrayList([2]f64),
    loops: *std.ArrayList(Loop2D),
    min_loops: usize,
    c: *t.Control,
) !bool {
    const m = segs.len;
    if (m < 3) return false;
    const nil = std.math.maxInt(u32);

    var head: std.AutoHashMapUnmanaged(SliceEdgeKey, u32) = .{};
    defer head.deinit(alloc);
    var deg: std.AutoHashMapUnmanaged(SliceEdgeKey, u32) = .{};
    defer deg.deinit(alloc);
    const next_he = try alloc.alloc(u32, m * 2);
    defer alloc.free(next_he);
    @memset(next_he, nil);

    for (segs, 0..) |seg, i| {
        if (i & 15 == 0) try c.tick();
        const keys = [2]SliceEdgeKey{ seg.key_a, seg.key_b };
        for (keys, 0..) |key, end_i| {
            const he: u32 = @intCast(i * 2 + end_i);
            const gop = try head.getOrPut(alloc, key);
            if (gop.found_existing) {
                next_he[he] = gop.value_ptr.*;
            }
            gop.value_ptr.* = he;
            const dg = try deg.getOrPut(alloc, key);
            dg.value_ptr.* = if (dg.found_existing) dg.value_ptr.* + 1 else 1;
        }
    }
    var dit = deg.valueIterator();
    var deg_i: usize = 0;
    while (dit.next()) |d_ptr| {
        if (deg_i & 15 == 0) try c.tick();
        deg_i += 1;
        if (d_ptr.* != 2) return false;
    }

    const used = try alloc.alloc(bool, m);
    defer alloc.free(used);
    @memset(used, false);

    for (0..m) |start_i| {
        if (start_i & 15 == 0) try c.tick();
        if (used[start_i]) continue;
        const loop_start = loop_pts.items.len;
        var cur_seg: usize = start_i;
        var enter_end: usize = 0; // enter segment at key_a, exit at key_b
        const start_key = segs[start_i].key_a;
        var steps: usize = 0;
        while (steps <= m) : (steps += 1) {
            if (steps & 15 == 0) try c.tick();
            if (used[cur_seg]) return false;
            used[cur_seg] = true;
            const p_in = if (enter_end == 0) segs[cur_seg].a else segs[cur_seg].b;
            const out_key = if (enter_end == 0) segs[cur_seg].key_b else segs[cur_seg].key_a;
            if (loop_pts.items.len == loop_start) {
                try loop_pts.append(alloc, p_in);
            } else {
                const prev = loop_pts.items[loop_pts.items.len - 1];
                const dx = p_in[0] - prev[0];
                const dy = p_in[1] - prev[1];
                if (dx * dx + dy * dy > 1e-24) try loop_pts.append(alloc, p_in);
            }
            if (std.meta.eql(out_key, start_key)) break;
            var he = head.get(out_key) orelse return false;
            var next_seg: ?usize = null;
            var next_enter: usize = 0;
            while (he != nil) : (he = next_he[he]) {
                const si: usize = he >> 1;
                if (si != cur_seg and !used[si]) {
                    next_seg = si;
                    next_enter = he & 1;
                    break;
                }
            }
            cur_seg = next_seg orelse return false;
            enter_end = next_enter;
        } else return false;

        // Collapse closing duplicate against first vertex.
        while (loop_pts.items.len > loop_start + 1) {
            const first = loop_pts.items[loop_start];
            const last = loop_pts.items[loop_pts.items.len - 1];
            const dx = last[0] - first[0];
            const dy = last[1] - first[1];
            if (dx * dx + dy * dy <= 1e-24) {
                loop_pts.items.len -= 1;
            } else break;
        }
        // Merge consecutive collinear flat-wall segments so subdividing one wall
        // into many segments collapses cleanly back to a single polygon edge.
        var pass: usize = 0;
        while (pass < 2) : (pass += 1) {
            const cur_len = loop_pts.items.len - loop_start;
            if (cur_len < 3) break;
            var write: usize = loop_start;
            var removed = false;
            for (0..cur_len) |k| {
                if (k & 15 == 0) try c.tick();
                const prev = if (write > loop_start) loop_pts.items[write - 1] else loop_pts.items[loop_start + cur_len - 1];
                const cur = loop_pts.items[loop_start + k];
                const next = loop_pts.items[loop_start + ((k + 1) % cur_len)];
                const e1x = cur[0] - prev[0];
                const e1y = cur[1] - prev[1];
                const e2x = next[0] - cur[0];
                const e2y = next[1] - cur[1];
                const l1 = @sqrt(e1x * e1x + e1y * e1y);
                const l2 = @sqrt(e2x * e2x + e2y * e2y);
                const cr = @abs(e1x * e2y - e1y * e2x);
                const dt = e1x * e2x + e1y * e2y;
                if (l1 > 1e-12 and l2 > 1e-12 and dt > 0 and cr <= 1e-6 * l1 * l2) {
                    removed = true;
                    continue;
                }
                loop_pts.items[write] = cur;
                write += 1;
            }
            loop_pts.items.len = write;
            if (!removed) break;
        }
        const len = loop_pts.items.len - loop_start;
        if (len >= 3) {
            const pts = loop_pts.items[loop_start..][0..len];
            var area2: f64 = 0;
            for (0..len) |k| {
                if (k & 31 == 0) try c.tick();
                const a = pts[k];
                const b = pts[(k + 1) % len];
                area2 += a[0] * b[1] - b[0] * a[1];
            }
            const abs_area = 0.5 * @abs(area2);
            if (abs_area > 1e-12) {
                try loops.append(alloc, .{ .start = loop_start, .len = len, .abs_area = abs_area });
            }
        }
    }
    return loops.items.len >= min_loops;
}

const PointInLoop = enum { outside, inside, on_edge };

fn pointInLoop2D(p: [2]f64, pts: []const [2]f64) PointInLoop {
    var inside = false;
    const n = pts.len;
    const edge_tol_sq = (eps * 16) * (eps * 16);
    for (0..n) |i| {
        const a = pts[i];
        const b = pts[(i + 1) % n];
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        if (len2 > 0) {
            const t_cl = clamp(((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / len2);
            const qx = a[0] + dx * t_cl - p[0];
            const qy = a[1] + dy * t_cl - p[1];
            if (qx * qx + qy * qy <= edge_tol_sq) return .on_edge;
        }
        if ((a[1] > p[1]) != (b[1] > p[1])) {
            const x_cross = a[0] + (p[1] - a[1]) * dx / dy;
            if (p[0] < x_cross) inside = !inside;
        }
    }
    return if (inside) .inside else .outside;
}

fn rayLoop2D(origin: [2]f64, dir: [2]f64, pts: []const [2]f64, min_t: f64) f64 {
    var best = t.inf;
    const n = pts.len;
    for (0..n) |i| {
        const a = pts[i];
        const b = pts[(i + 1) % n];
        const ex = b[0] - a[0];
        const ey = b[1] - a[1];
        const det = dir[0] * ey - dir[1] * ex;
        if (@abs(det) <= 1e-18) continue;
        const wx = a[0] - origin[0];
        const wy = a[1] - origin[1];
        const dist = (wx * ey - wy * ex) / det;
        const s = (wx * dir[1] - wy * dir[0]) / det;
        if (dist > min_t and s >= -1e-9 and s <= 1.0 + 1e-9) {
            best = @min(best, dist);
        }
    }
    return best;
}

const ComponentFrame = struct {
    basis: [3]V,
    order: [3]usize,
    base: V,
    valid: bool,
};

/// Compute area-weighted face-normal PCA basis and min/max bounding center
/// ONCE per closed component `cid` (100% invariant to retriangulation).
noinline fn computeComponentFrame(
    alloc: std.mem.Allocator,
    shell: Shape,
    shell_comps: Components,
    cid: u32,
    comp: Component,
    c: *t.Control,
) !ComponentFrame {
    const invalid = ComponentFrame{
        .basis = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
        .order = .{ 0, 1, 2 },
        .base = @splat(0),
        .valid = false,
    };
    if (comp.vert_count < 4) return invalid;
    const comp_world_box = shell.m.bounds(comp.bounds);

    var ncov = [3][3]f64{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
    var total_area2: f64 = 0;
    const accumTri = struct {
        fn run(sh: Shape, cp: Components, comp_id: u32, ti: u32, mat: *[3][3]f64, area_acc: *f64) void {
            if (!sh.triClosed(ti) or cp.componentOf(ti) != comp_id) return;
            const tr = sh.tri(ti);
            const cr = cross(tr[1] - tr[0], tr[2] - tr[0]);
            const area2 = @sqrt(dot(cr, cr));
            if (area2 <= 1e-18 or !std.math.isFinite(area2)) return;
            const n: [3]f64 = scale(cr, 1.0 / area2);
            inline for (0..3) |r| {
                inline for (0..3) |col| mat[r][col] += area2 * n[r] * n[col];
            }
            area_acc.* += area2;
        }
    }.run;

    if (shell.tree) |tr| {
        const has_splits = tr.has_dups;
        var seen_tris: std.AutoHashMapUnmanaged(u32, void) = .{};
        defer seen_tris.deinit(alloc);
        var todo: [65]u32 = undefined;
        todo[0] = 0;
        var sp: usize = 1;
        while (sp > 0) {
            sp -= 1;
            const id = todo[sp];
            try c.tick();
            if (shell.bounds(id).distance(comp_world_box) > eps * eps) continue;
            const n = shell.count(id);
            if (n == 0) {
                const first = tr.nodes[id].first;
                todo[sp] = first;
                todo[sp + 1] = first + 1;
                sp += 2;
                continue;
            }
            for (0..n) |k| {
                try c.tick();
                const ti = shell.prim(id, k);
                if (has_splits) {
                    const tgop = try seen_tris.getOrPut(alloc, ti);
                    if (tgop.found_existing) continue;
                }
                accumTri(shell, shell_comps, cid, ti, &ncov, &total_area2);
            }
        }
    } else {
        for (0..shell.mesh.indices.len / 3) |ti| {
            try c.tick();
            accumTri(shell, shell_comps, cid, @intCast(ti), &ncov, &total_area2);
        }
    }
    if (total_area2 <= 1e-18) return invalid;

    const raw_basis = jacobiBasis(ncov);
    var eig_vals: [3]f64 = undefined;
    inline for (0..3) |k| {
        const b: [3]f64 = raw_basis[k];
        var sum: f64 = 0;
        inline for (0..3) |r| {
            inline for (0..3) |col| sum += b[r] * ncov[r][col] * b[col];
        }
        eig_vals[k] = sum;
    }
    var order = [3]usize{ 0, 1, 2 };
    if (eig_vals[order[0]] > eig_vals[order[1]]) std.mem.swap(usize, &order[0], &order[1]);
    if (eig_vals[order[1]] > eig_vals[order[2]]) std.mem.swap(usize, &order[1], &order[2]);
    if (eig_vals[order[0]] > eig_vals[order[1]]) std.mem.swap(usize, &order[0], &order[1]);

    const anchor = comp_world_box.center();
    var lo = [3]f64{ t.inf, t.inf, t.inf };
    var hi = [3]f64{ -t.inf, -t.inf, -t.inf };
    for (shell_comps.unique_verts[comp.first_vert..][0..comp.vert_count], 0..) |lv, vi| {
        if (vi % 64 == 0) try c.tick();
        const w = shell.m.apply(lv) - anchor;
        inline for (0..3) |k| {
            const p = dot(w, raw_basis[k]);
            lo[k] = @min(lo[k], p);
            hi[k] = @max(hi[k], p);
        }
    }
    const base = anchor + scale(raw_basis[0], 0.5 * (lo[0] + hi[0])) +
        scale(raw_basis[1], 0.5 * (lo[1] + hi[1])) +
        scale(raw_basis[2], 0.5 * (lo[2] + hi[2]));
    return .{ .basis = raw_basis, .order = order, .base = base, .valid = true };
}

/// Evaluate a candidate cavity point `center` (already confirmed outside
/// `shell_comp` and inside `host`) on the sliced plane `(plane_origin, sweep)`
/// against `shell_comp`'s exact closed 2D cross-section loops. Tests both
/// `inner_loop` edge normals (all edges visited, collinear walls merged, angle-
/// bucketed without skipping any wall) and `host`'s principal axes projected into
/// the slice plane, requiring an opposing-wall through crossing (`+d` and `-d`).
noinline fn probeSliceCavity(
    shell_comp: Shape,
    host: Shape,
    host_frame: ComponentFrame,
    center: V,
    plane_origin: V,
    sweep: V,
    u: V,
    v: V,
    loop_pts: []const [2]f64,
    loops: []const Loop2D,
    c: *t.Control,
) !f64 {
    const c2 = slicePoint2D(center, plane_origin, u, v);
    var enc_count: usize = 0;
    var inner_idx: ?usize = null;
    var outer_idx: ?usize = null;
    for (loops, 0..) |lp, li| {
        const pts = loop_pts[lp.start..][0..lp.len];
        switch (pointInLoop2D(c2, pts)) {
            .on_edge => return 0,
            .outside => {},
            .inside => {
                enc_count += 1;
                if (inner_idx == null or lp.abs_area < loops[inner_idx.?].abs_area) {
                    outer_idx = inner_idx;
                    inner_idx = li;
                } else if (outer_idx == null or lp.abs_area < loops[outer_idx.?].abs_area) {
                    outer_idx = li;
                }
            },
        }
    }
    // Must lie strictly inside an enclosed void: even non-zero loop nesting (>= 2).
    if (enc_count < 2 or enc_count % 2 != 0) return 0;
    const inner_lp = loops[inner_idx.?];
    const outer_lp = loops[outer_idx.?];
    if (inner_lp.abs_area <= 0.25 * outer_lp.abs_area) return 0;

    const inner_pts = loop_pts[inner_lp.start..][0..inner_lp.len];
    const outer_pts = loop_pts[outer_lp.start..][0..outer_lp.len];

    // Visit EVERY edge of `inner_pts` (zero stride skipping) and bin distinct edge
    // normals into 32 angular buckets across [0, pi) so flat walls can never be
    // crowded out by finely tessellated curves or subdivided adjacent sides.
    const num_bins: usize = 32;
    var bin_valid: [num_bins]bool = @splat(false);
    var bin_norm: [num_bins][2]f64 = undefined;
    var bin_len: [num_bins]f64 = @splat(0);
    const n_edges = inner_pts.len;
    for (0..n_edges) |ei| {
        try c.tick();
        const p0 = inner_pts[ei];
        const p1 = inner_pts[(ei + 1) % n_edges];
        const dx = p1[0] - p0[0];
        const dy = p1[1] - p0[1];
        const l = @sqrt(dx * dx + dy * dy);
        if (l <= 1e-12) continue;
        var nx = -dy / l;
        var ny = dx / l;
        if (ny < 0 or (ny == 0 and nx < 0)) {
            nx = -nx;
            ny = -ny;
        }
        const ang = std.math.atan2(ny, nx);
        const bi = @min(num_bins - 1, @as(usize, @intFromFloat(@max(0.0, ang / std.math.pi * @as(f64, @floatFromInt(num_bins))))));
        if (!bin_valid[bi] or l > bin_len[bi]) {
            bin_valid[bi] = true;
            bin_norm[bi] = .{ nx, ny };
            bin_len[bi] = l;
        }
    }

    var all_normals: [num_bins][2]f64 = undefined;
    var all_widths: [num_bins]f64 = undefined;
    var n_all: usize = 0;
    for (0..num_bins) |bi| {
        if (!bin_valid[bi]) continue;
        const n2 = bin_norm[bi];
        var dup = false;
        for (all_normals[0..n_all]) |prev| {
            if (@abs(prev[0] * n2[0] + prev[1] * n2[1]) > 1.0 - 1e-6) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        var p_lo = t.inf;
        var p_hi = -t.inf;
        for (inner_pts) |pt| {
            const proj = pt[0] * n2[0] + pt[1] * n2[1];
            p_lo = @min(p_lo, proj);
            p_hi = @max(p_hi, proj);
        }
        all_normals[n_all] = n2;
        all_widths[n_all] = p_hi - p_lo;
        n_all += 1;
    }
    if (n_all == 0) return 0;

    // Pick up to 8 loop normals (always including the narrowest caliper width) plus
    // up to 3 host principal axes projected onto plane P (handles diagonal beams).
    var sel_normals: [11][2]f64 = undefined;
    var n_sel: usize = 0;
    if (n_all <= 8) {
        for (0..n_all) |k| sel_normals[k] = all_normals[k];
        n_sel = n_all;
    } else {
        var min_k: usize = 0;
        for (1..n_all) |k| if (all_widths[k] < all_widths[min_k]) {
            min_k = k;
        };
        sel_normals[0] = all_normals[min_k];
        n_sel = 1;
        for (1..8) |s_idx| {
            const idx = (min_k + (s_idx * n_all) / 8) % n_all;
            sel_normals[n_sel] = all_normals[idx];
            n_sel += 1;
        }
    }
    if (host_frame.valid) {
        for (host_frame.basis) |hb| {
            const hx = dot(hb, u);
            const hy = dot(hb, v);
            const hl = @sqrt(hx * hx + hy * hy);
            if (hl <= 1e-6) continue;
            const n2 = [2]f64{ hx / hl, hy / hl };
            var dup = false;
            for (sel_normals[0..n_sel]) |prev| {
                if (@abs(prev[0] * n2[0] + prev[1] * n2[1]) > 1.0 - 1e-6) {
                    dup = true;
                    break;
                }
            }
            if (!dup and n_sel < sel_normals.len) {
                sel_normals[n_sel] = n2;
                n_sel += 1;
            }
        }
    }

    const step = eps * 32;
    var span = t.inf;
    var min_chord = t.inf;
    var has_opposing_pair = false;

    for (sel_normals[0..n_sel]) |n2| {
        const ax3 = scale(u, n2[0]) + scale(v, n2[1]);
        const dirs2 = [2][2]f64{ n2, .{ -n2[0], -n2[1] } };
        const dirs3 = [2]V{ ax3, -ax3 };
        var inner_d: [2]f64 = undefined;
        var outer_d: [2]f64 = undefined;
        var thickness: [2]f64 = undefined;
        var across_d: [2]f64 = undefined;

        for (0..2) |si| {
            const id = rayLoop2D(c2, dirs2[si], inner_pts, step);
            if (!std.math.isFinite(id) or id <= step) return 0;
            const od = rayLoop2D(c2, dirs2[si], outer_pts, id + step);
            if (!std.math.isFinite(od) or od <= id + step) return 0;
            const thick = od - id;
            const probe_wall = center + scale(dirs3[si], id + 0.5 * thick);
            const in_wall = try ray(shell_comp, probe_wall, c);
            if (!in_wall.inside or in_wall.grazed) return 0;
            const probe_out = center + scale(dirs3[si], od + step);
            const out_shell = try ray(shell_comp, probe_out, c);
            if (out_shell.inside or out_shell.grazed) return 0;
            const across = try rayExit(host, center, dirs3[si], c);
            if (across.grazed or !std.math.isFinite(across.exit) or across.exit <= step) return 0;
            inner_d[si] = id;
            outer_d[si] = od;
            thickness[si] = thick;
            across_d[si] = across.exit;
        }
        const cavity_w = inner_d[0] + inner_d[1];
        if (thickness[0] >= cavity_w * 0.25 or thickness[1] >= cavity_w * 0.25) return 0;

        var blocked_w: f64 = 0;
        var side_pierced = [2]bool{ false, false };
        var side_chord = [2]f64{ t.inf, t.inf };
        for (0..2) |si| {
            blocked_w += @min(inner_d[si], across_d[si]);
            if (across_d[si] > outer_d[si] + step) {
                const witness = center + scale(dirs3[si], inner_d[si] + 0.5 * thickness[si]);
                const hw = try ray(host, witness, c);
                if (!hw.inside or hw.grazed) continue;
                var chord_length: f64 = 0;
                var axial_ok = true;
                for ([_]V{ sweep, -sweep }) |along| {
                    const beam = try rayExit(host, witness, along, c);
                    const duct = try rayExit(shell_comp, witness, along, c);
                    if (beam.grazed or duct.grazed or
                        !std.math.isFinite(beam.exit) or !std.math.isFinite(duct.exit))
                    {
                        axial_ok = false;
                        break;
                    }
                    // If the shell terminates inside the host along the sweep axis,
                    // this is a stubbing end-cap clash rather than a through-duct.
                    if (duct.exit <= beam.exit + step) return 0;
                    chord_length += beam.exit;
                }
                if (axial_ok) {
                    side_pierced[si] = true;
                    side_chord[si] = chord_length;
                }
            }
        }
        // A true through-obstruction must pierce opposing walls (+d and -d) across
        // the cavity continuously so single-wall penetrations can never spoof it.
        if (side_pierced[0] and side_pierced[1]) {
            has_opposing_pair = true;
            min_chord = @min(min_chord, @min(side_chord[0], side_chord[1]));
        }
        span = @min(span, blocked_w);
    }
    if (!has_opposing_pair) return 0;
    span = @min(span, min_chord);
    return if (std.math.isFinite(span) and span > eps) span else 0;
}

/// Measure through-obstruction span for one closed shell component (`cid`)
/// against a crossed closed `host`. Reuses cached area-weighted normal-PCA
/// frames and fast-rejects solid candidates before slicing `shell` so large
/// multi-duct × subdivided-beam scenes stay linear in work.
noinline fn componentObstruction(
    alloc: std.mem.Allocator,
    shell: Shape,
    shell_comps: Components,
    cid: u32,
    comp: Component,
    shell_frame: ComponentFrame,
    host: Shape,
    host_frame: ComponentFrame,
    comp_ov: Box,
    hit_box: Box,
    pair_witness: CrossWitness,
    c: *t.Control,
) !f64 {
    if (!shell_frame.valid or comp.vert_count < 6) return 0;
    const comp_world_box = shell.m.bounds(comp.bounds);
    const ov_center = comp_ov.center();
    const local_hit = Box{ .lo = @max(hit_box.lo, comp_ov.lo), .hi = @min(hit_box.hi, comp_ov.hi) };
    const has_local_hit = local_hit.lo[0] <= local_hit.hi[0] and local_hit.lo[1] <= local_hit.hi[1] and local_hit.lo[2] <= local_hit.hi[2];
    const ref = pair_witness.mean() orelse (if (has_local_hit) local_hit.center() else ov_center);

    var shell_comp = shell;
    shell_comp.only_comp = cid;
    shell_comp.only_comp_box = comp_world_box;

    var segs: std.ArrayList(SliceSeg2) = .empty;
    defer segs.deinit(alloc);
    var loop_pts: std.ArrayList([2]f64) = .empty;
    defer loop_pts.deinit(alloc);
    var loops: std.ArrayList(Loop2D) = .empty;
    defer loops.deinit(alloc);

    // Cache candidate-point 3D parity across all 3 candidate sweep axes so
    // duplicate points (e.g. `c_axis == c_host == ref == ov_plane`) are ray-tested once.
    var tested_pts: [12]V = undefined;
    var tested_ok: [12]bool = undefined;
    var n_tested: usize = 0;

    var best: f64 = 0;
    for (0..3) |zi| {
        const k_sw = shell_frame.order[zi];
        const sweep = shell_frame.basis[k_sw];
        const u = shell_frame.basis[(k_sw + 1) % 3];
        const v = shell_frame.basis[(k_sw + 2) % 3];
        const c_axis = shell_frame.base + scale(sweep, dot(ref - shell_frame.base, sweep));
        const host_sw = host_frame.basis[host_frame.order[0]];
        const host_axis_pt = if (host_frame.valid)
            host_frame.base + scale(host_sw, dot(ref - host_frame.base, host_sw))
        else
            ref;
        const c_host = host_axis_pt + scale(sweep, dot(ref - host_axis_pt, sweep));
        const ov_plane = ov_center + scale(sweep, dot(ref - ov_center, sweep));

        const cands: [4]V = .{ c_axis, c_host, ref, ov_plane };
        var valid_cands: [4]V = undefined;
        var n_valid: usize = 0;
        for (cands) |cand| {
            var dup_valid = false;
            for (valid_cands[0..n_valid]) |prev| {
                const diff = cand - prev;
                if (dot(diff, diff) <= (eps * 16) * (eps * 16)) {
                    dup_valid = true;
                    break;
                }
            }
            if (dup_valid) continue;
            var cached_ok: ?bool = null;
            for (0..n_tested) |ti| {
                const diff = cand - tested_pts[ti];
                if (dot(diff, diff) <= (eps * 16) * (eps * 16)) {
                    cached_ok = tested_ok[ti];
                    break;
                }
            }
            const ok = if (cached_ok) |prev_ok| prev_ok else blk: {
                // Fast 3D parity pre-check before slicing: skip slicing completely
                // when `shell_comp` is solid (or `host` does not fill the cavity).
                const cav = try ray(shell_comp, cand, c);
                const res_ok = if (cav.inside or cav.grazed) false else blk2: {
                    const sol = try ray(host, cand, c);
                    break :blk2 sol.inside and !sol.grazed;
                };
                if (n_tested < tested_pts.len) {
                    tested_pts[n_tested] = cand;
                    tested_ok[n_tested] = res_ok;
                    n_tested += 1;
                }
                break :blk res_ok;
            };
            if (ok) {
                valid_cands[n_valid] = cand;
                n_valid += 1;
            }
        }
        if (n_valid == 0) continue;

        segs.clearRetainingCapacity();
        loop_pts.clearRetainingCapacity();
        loops.clearRetainingCapacity();
        try sliceComponent2D(alloc, shell, shell_comps, cid, comp_world_box, c_axis, sweep, u, v, &segs, c);
        if (!(try chainSliceLoops(alloc, segs.items, &loop_pts, &loops, c))) continue;

        for (valid_cands[0..n_valid]) |center| {
            const span = try probeSliceCavity(shell_comp, host, host_frame, center, c_axis, sweep, u, v, loop_pts.items, loops.items, c);
            if (span > best) best = span;
            if (best > eps) break;
        }
        if (best > eps) break;
    }
    return best;
}

/// Only runs after a confirmed material crossing with positive depth (`hit.depth > eps`).
/// For each crossed closed-component pair whose overlap cap exceeds `hit.depth`, checks
/// whether a thin-walled hollow closed shell passes through a solid host so standard
/// tolerances (e.g. 1–5 mm) do not hide a through-duct behind its sheet thickness.
noinline fn measureThroughObstruction(
    alloc: std.mem.Allocator,
    a: Shape,
    a_comps: Components,
    b: Shape,
    b_comps: Components,
    cross_pairs: *const std.AutoHashMapUnmanaged(CrossPair, CrossWitness),
    a_from_b: ?t.Transform,
    b_from_a: ?t.Transform,
    hit: *Hit,
    c: *t.Control,
) !void {
    if (!a_comps.any_closed or !b_comps.any_closed) return;
    // Cache normal-PCA frames per component for this pair inspection so shared
    // multi-crossing hosts (e.g. 512 ducts crossing one subdivided beam) are
    // analyzed once instead of once per crossing pair.
    const a_frames = try alloc.alloc(?ComponentFrame, a_comps.items.len);
    defer alloc.free(a_frames);
    @memset(a_frames, null);
    const b_frames = try alloc.alloc(?ComponentFrame, b_comps.items.len);
    defer alloc.free(b_frames);
    @memset(b_frames, null);

    var it = cross_pairs.iterator();
    while (it.next()) |entry| {
        try c.tick();
        const pair = entry.key_ptr.*;
        const witness = entry.value_ptr.*;
        const ca = a_comps.items[pair.a];
        const cb = b_comps.items[pair.b];
        if (!ca.closed or !cb.closed) continue;
        const ab_comp = a.m.bounds(ca.bounds);
        const bb_comp = b.m.bounds(cb.bounds);
        const comp_ov = Box{ .lo = @max(ab_comp.lo, bb_comp.lo), .hi = @min(ab_comp.hi, bb_comp.hi) };
        const ov_min = @reduce(.Min, comp_ov.hi - comp_ov.lo);
        if (ov_min <= hit.depth + eps) continue;
        const comp_cap = @min(
            ov_min,
            boxOverlapDepth(ca.bounds, a.m, cb.bounds, a_from_b),
            boxOverlapDepth(cb.bounds, b.m, ca.bounds, b_from_a),
        );
        if (comp_cap <= hit.depth + eps) continue;
        if (a_frames[pair.a] == null) a_frames[pair.a] = try computeComponentFrame(alloc, a, a_comps, pair.a, ca, c);
        if (b_frames[pair.b] == null) b_frames[pair.b] = try computeComponentFrame(alloc, b, b_comps, pair.b, cb, c);
        const fa = a_frames[pair.a].?;
        const fb = b_frames[pair.b].?;
        const span_ab = try componentObstruction(alloc, a, a_comps, pair.a, ca, fa, b, fb, comp_ov, hit.box, witness, c);
        const span_ba = try componentObstruction(alloc, b, b_comps, pair.b, cb, fb, a, fa, comp_ov, hit.box, witness, c);
        var span = @min(@max(span_ab, span_ba), comp_cap);
        if (span < comp_cap - eps) {
            const hollow_span = try measureHollowVsHollow(alloc, a, a_comps, pair.a, ca, fa, b, b_comps, pair.b, cb, fb, comp_ov, hit.box, witness, comp_cap, @max(hit.depth, span), c);
            if (hollow_span > span) span = @min(hollow_span, comp_cap);
        }
        if (span > hit.depth) hit.depth = span;
    }
}

fn pointInLoop2DBudget(p: [2]f64, pts: []const [2]f64, c: *t.Control) !PointInLoop {
    var inside = false;
    const n = pts.len;
    const edge_tol_sq = (eps * 16) * (eps * 16);
    for (0..n) |i| {
        if (i & 31 == 0) try c.tick();
        const a = pts[i];
        const b = pts[(i + 1) % n];
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        if (len2 > 0) {
            const t_cl = clamp(((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / len2);
            const qx = a[0] + dx * t_cl - p[0];
            const qy = a[1] + dy * t_cl - p[1];
            if (qx * qx + qy * qy <= edge_tol_sq) return .on_edge;
        }
        if ((a[1] > p[1]) != (b[1] > p[1])) {
            const x_cross = a[0] + (p[1] - a[1]) * dx / dy;
            if (p[0] < x_cross) inside = !inside;
        }
    }
    return if (inside) .inside else .outside;
}

fn loopSignedArea2Budget(pts: []const [2]f64, c: *t.Control) !f64 {
    var area2: f64 = 0;
    const n = pts.len;
    for (0..n) |i| {
        if (i & 31 == 0) try c.tick();
        const a = pts[i];
        const b = pts[(i + 1) % n];
        area2 += a[0] * b[1] - b[0] * a[1];
    }
    return area2;
}

fn coordStep(p: V) f64 {
    const mag = @max(@reduce(.Max, @abs(p)), 1.0);
    return @max(eps * 32, 64.0 * std.math.floatEps(f64) * mag);
}

fn loopSignedArea2(pts: []const [2]f64) f64 {
    var area2: f64 = 0;
    const n = pts.len;
    for (0..n) |i| {
        const a = pts[i];
        const b = pts[(i + 1) % n];
        area2 += a[0] * b[1] - b[0] * a[1];
    }
    return area2;
}

/// Budgeted exact 2D signed distance (positive inside, negative outside) and
/// unit inward gradient from `p` to a simple closed polygon `pts`.
fn signedDistAndGradLoop2D(p: [2]f64, pts: []const [2]f64, ccw: bool, c: *t.Control) !struct { sd: f64, grad: [2]f64, on_edge: bool } {
    const n = pts.len;
    var inside = false;
    var best_d2 = t.inf;
    var best_q = pts[0];
    var best_edge: usize = 0;
    for (0..n) |i| {
        if (i & 15 == 0) try c.tick();
        const a = pts[i];
        const b = pts[(i + 1) % n];
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        const tc = if (len2 > 0) clamp(((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / len2) else 0.0;
        const qx = a[0] + dx * tc;
        const qy = a[1] + dy * tc;
        const rx = p[0] - qx;
        const ry = p[1] - qy;
        const d2 = rx * rx + ry * ry;
        if (d2 < best_d2) {
            best_d2 = d2;
            best_q = .{ qx, qy };
            best_edge = i;
        }
        if ((a[1] > p[1]) != (b[1] > p[1])) {
            const x_cross = a[0] + (p[1] - a[1]) * dx / dy;
            if (p[0] < x_cross) inside = !inside;
        }
    }
    const edge_tol_sq = (eps * 16) * (eps * 16);
    const on_edge = best_d2 <= edge_tol_sq;
    if (best_d2 <= 1e-24) {
        const a = pts[best_edge];
        const b = pts[(best_edge + 1) % n];
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const l = @sqrt(dx * dx + dy * dy);
        const grad: [2]f64 = if (l > 1e-18)
            (if (ccw) .{ -dy / l, dx / l } else .{ dy / l, -dx / l })
        else
            .{ 0, 0 };
        return .{ .sd = 0, .grad = grad, .on_edge = true };
    }
    const dist = @sqrt(best_d2);
    const sign: f64 = if (inside) 1.0 else -1.0;
    return .{
        .sd = sign * dist,
        .grad = .{ sign * (p[0] - best_q[0]) / dist, sign * (p[1] - best_q[1]) / dist },
        .on_edge = on_edge,
    };
}

fn rayLoop2DBudget(origin: [2]f64, dir: [2]f64, pts: []const [2]f64, min_t: f64, c: *t.Control) !f64 {
    var best = t.inf;
    const n = pts.len;
    for (0..n) |i| {
        if (i & 15 == 0) try c.tick();
        const a = pts[i];
        const b = pts[(i + 1) % n];
        const ex = b[0] - a[0];
        const ey = b[1] - a[1];
        const det = dir[0] * ey - dir[1] * ex;
        if (@abs(det) <= 1e-18) continue;
        const wx = a[0] - origin[0];
        const wy = a[1] - origin[1];
        const dist = (wx * ey - wy * ex) / det;
        const s = (wx * dir[1] - wy * dir[0]) / det;
        if (dist > min_t and s >= -1e-9 and s <= 1.0 + 1e-9) {
            best = @min(best, dist);
        }
    }
    return best;
}

/// Find up to 4 strictly interior 2D candidate points for any simple polygon
/// (convex, concave, or multi-lobe/dumbbell).
fn loopInteriorPoints2D(pts: []const [2]f64, out: *[4][2]f64, c: *t.Control) !usize {
    if (pts.len < 3) return 0;
    var count: usize = 0;
    var sum_x: f64 = 0;
    var sum_y: f64 = 0;
    var y_lo = t.inf;
    var y_hi = -t.inf;
    for (pts, 0..) |pt, i| {
        if (i & 31 == 0) try c.tick();
        sum_x += pt[0];
        sum_y += pt[1];
        y_lo = @min(y_lo, pt[1]);
        y_hi = @max(y_hi, pt[1]);
    }
    const inv_n = 1.0 / @as(f64, @floatFromInt(pts.len));
    const mean = [2]f64{ sum_x * inv_n, sum_y * inv_n };
    if ((try pointInLoop2DBudget(mean, pts, c)) == .inside) {
        out[count] = mean;
        count += 1;
    }
    if (y_hi <= y_lo + eps) return count;
    for ([3]f64{ 0.5, 0.37, 0.63 }) |frac| {
        if (count >= out.len) break;
        const y_scan = y_lo + frac * (y_hi - y_lo);
        var xs: [64]f64 = undefined;
        var nx: usize = 0;
        for (0..pts.len) |i| {
            if (i & 31 == 0) try c.tick();
            const a = pts[i];
            const b = pts[(i + 1) % pts.len];
            if ((a[1] > y_scan) != (b[1] > y_scan)) {
                if (nx < xs.len) {
                    xs[nx] = a[0] + (y_scan - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
                    nx += 1;
                }
            }
        }
        if (nx < 2) continue;
        std.sort.insertion(f64, xs[0..nx], {}, std.sort.asc(f64));
        var best_w: f64 = 0;
        var best_p: ?[2]f64 = null;
        var k: usize = 0;
        while (k + 1 < nx) : (k += 2) {
            const w = xs[k + 1] - xs[k];
            if (w > best_w) {
                const cand = [2]f64{ 0.5 * (xs[k] + xs[k + 1]), y_scan };
                if ((try pointInLoop2DBudget(cand, pts, c)) == .inside) {
                    best_w = w;
                    best_p = cand;
                }
            }
        }
        if (best_p) |p| {
            var dup = false;
            for (out[0..count]) |prev| {
                const dx = p[0] - prev[0];
                const dy = p[1] - prev[1];
                if (dx * dx + dy * dy <= 1e-12) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                out[count] = p;
                count += 1;
            }
        }
    }
    return count;
}

const HollowSection = struct {
    orig: V,
    u: V,
    v: V,
    sweep: V,
    outer: [][2]f64,
    inner: [][2]f64,
    outer_ccw: bool,
    outer_area: f64,
    center2: [2]f64,
    r_in_max: f64,
    r_out_max: f64,
    t_lo: f64,
    t_hi: f64,

    fn deinit(self: HollowSection, a: std.mem.Allocator) void {
        a.free(self.outer);
        a.free(self.inner);
    }

    fn lift(self: HollowSection, p2: [2]f64) V {
        return self.orig + scale(self.u, p2[0]) + scale(self.v, p2[1]);
    }

    fn eval(self: HollowSection, p: V, c: *t.Control) !struct { sd: f64, grad: V } {
        const q = p - self.orig;
        const p2 = [2]f64{ dot(q, self.u), dot(q, self.v) };
        const tz = dot(q, self.sweep);
        const r2 = try signedDistAndGradLoop2D(p2, self.outer, self.outer_ccw, c);
        const g2 = scale(self.u, r2.grad[0]) + scale(self.v, r2.grad[1]);
        const d_lo = tz - self.t_lo;
        const d_hi = self.t_hi - tz;
        if (r2.sd <= d_lo and r2.sd <= d_hi) {
            return .{ .sd = r2.sd, .grad = g2 };
        } else if (d_lo <= d_hi) {
            return .{ .sd = d_lo, .grad = self.sweep };
        } else {
            return .{ .sd = d_hi, .grad = -self.sweep };
        }
    }
};

/// Extract a verified closed hollow transverse cross-section (outer loop enclosing
/// a thin-walled inner cavity loop, plus component axial span) for closed component
/// `cid` near the confirmed crossing witness `ref`. Returns `null` for solid
/// shapes and open U/C-channels (fast-rejecting solid shapes before slicing).
noinline fn extractHollowSection(
    alloc: std.mem.Allocator,
    shell: Shape,
    shell_comps: Components,
    cid: u32,
    comp: Component,
    frame: ComponentFrame,
    ref: V,
    c: *t.Control,
) !?HollowSection {
    if (!frame.valid or comp.vert_count < 6) return null;
    const comp_world_box = shell.m.bounds(comp.bounds);
    var shell_comp = shell;
    shell_comp.only_comp = cid;
    shell_comp.only_comp_box = comp_world_box;

    var segs: std.ArrayList(SliceSeg2) = .empty;
    defer segs.deinit(alloc);
    var loop_pts: std.ArrayList([2]f64) = .empty;
    defer loop_pts.deinit(alloc);
    var loops: std.ArrayList(Loop2D) = .empty;
    defer loops.deinit(alloc);

    for (0..3) |zi| {
        const k_sw = frame.order[zi];
        const sweep = frame.basis[k_sw];
        const u = frame.basis[(k_sw + 1) % 3];
        const v = frame.basis[(k_sw + 2) % 3];
        const orig = frame.base + scale(sweep, dot(ref - frame.base, sweep));
        const step = coordStep(orig);

        // Fast O(log N) pre-check: skip slicing solid prisms whose centerline lies inside the solid.
        const cav0 = try ray(shell_comp, orig, c);
        if (cav0.inside and !cav0.grazed) continue;

        segs.clearRetainingCapacity();
        loop_pts.clearRetainingCapacity();
        loops.clearRetainingCapacity();
        try sliceComponent2D(alloc, shell, shell_comps, cid, comp_world_box, orig, sweep, u, v, &segs, c);
        if (!(try chainSliceLoops(alloc, segs.items, &loop_pts, &loops, c))) continue;

        const ref2 = slicePoint2D(ref, orig, u, v);
        var v_lo = t.inf;
        var v_hi = -t.inf;
        for (shell_comps.unique_verts[comp.first_vert..][0..comp.vert_count], 0..) |lv, vi| {
            if (vi % 64 == 0) try c.tick();
            const tz = dot(shell.m.apply(lv) - orig, sweep);
            v_lo = @min(v_lo, tz);
            v_hi = @max(v_hi, tz);
        }
        if (v_hi <= v_lo + step) continue;

        const Best = struct { outer_i: usize, inner_i: usize, outer_ccw: bool, center2: [2]f64, score: f64 };
        var best: ?Best = null;

        for (loops.items, 0..) |inner_lp, inner_i| {
            try c.tick();
            const inner_pts = loop_pts.items[inner_lp.start..][0..inner_lp.len];
            var c_cands: [4][2]f64 = undefined;
            const n_cands = try loopInteriorPoints2D(inner_pts, &c_cands, c);
            if (n_cands == 0) continue;

            // Pick a rotation-invariant pair of orthogonal transverse axes aligned
            // with the longest edge of `inner_pts` (flat wall for rectangular ducts).
            var n0 = [2]f64{ 1, 0 };
            var best_elen2: f64 = 0;
            for (0..inner_pts.len) |ei| {
                if (ei & 31 == 0) try c.tick();
                const p0 = inner_pts[ei];
                const p1 = inner_pts[(ei + 1) % inner_pts.len];
                const dx = p1[0] - p0[0];
                const dy = p1[1] - p0[1];
                const l2 = dx * dx + dy * dy;
                if (l2 > best_elen2) {
                    best_elen2 = l2;
                    const l = @sqrt(l2);
                    n0 = .{ -dy / l, dx / l };
                }
            }
            const n1 = [2]f64{ -n0[1], n0[0] };

            var chosen_outer: ?usize = null;
            var chosen_center: [2]f64 = undefined;
            for (c_cands[0..n_cands]) |c_in| {
                var enc_count: usize = 0;
                var outer_i_opt: ?usize = null;
                for (loops.items, 0..) |lp, li| {
                    const pts = loop_pts.items[lp.start..][0..lp.len];
                    switch (try pointInLoop2DBudget(c_in, pts, c)) {
                        .on_edge => {
                            enc_count = 0;
                            break;
                        },
                        .outside => {},
                        .inside => {
                            enc_count += 1;
                            if (li != inner_i and lp.abs_area > inner_lp.abs_area) {
                                if (outer_i_opt == null or lp.abs_area < loops.items[outer_i_opt.?].abs_area) {
                                    outer_i_opt = li;
                                }
                            }
                        },
                    }
                }
                if (enc_count < 2 or enc_count % 2 != 0) continue;
                const outer_i = outer_i_opt orelse continue;
                const outer_lp = loops.items[outer_i];
                if (inner_lp.abs_area <= 0.25 * outer_lp.abs_area) continue;
                const outer_pts = loop_pts.items[outer_lp.start..][0..outer_lp.len];

                const c3 = orig + scale(u, c_in[0]) + scale(v, c_in[1]);
                const cav_r = try ray(shell_comp, c3, c);
                if (cav_r.inside or cav_r.grazed) continue;

                var valid_ring = true;
                for ([2][2]f64{ n0, n1 }) |ax2| {
                    const ax3 = scale(u, ax2[0]) + scale(v, ax2[1]);
                    const dirs2 = [2][2]f64{ ax2, .{ -ax2[0], -ax2[1] } };
                    const dirs3 = [2]V{ ax3, -ax3 };
                    var inner_d: [2]f64 = undefined;
                    var thick: [2]f64 = undefined;
                    for (0..2) |si| {
                        const id = try rayLoop2DBudget(c_in, dirs2[si], inner_pts, step, c);
                        if (!std.math.isFinite(id) or id <= step) {
                            valid_ring = false;
                            break;
                        }
                        const od = try rayLoop2DBudget(c_in, dirs2[si], outer_pts, id + step, c);
                        if (!std.math.isFinite(od) or od <= id + step) {
                            valid_ring = false;
                            break;
                        }
                        const tw = od - id;
                        const wall_pt = c3 + scale(dirs3[si], id + 0.5 * tw);
                        const in_wall = try ray(shell_comp, wall_pt, c);
                        if (!in_wall.inside or in_wall.grazed) {
                            valid_ring = false;
                            break;
                        }
                        const ext_pt = c3 + scale(dirs3[si], od + step);
                        const out_r = try ray(shell_comp, ext_pt, c);
                        if (out_r.inside or out_r.grazed) {
                            valid_ring = false;
                            break;
                        }
                        inner_d[si] = id;
                        thick[si] = tw;
                    }
                    if (!valid_ring) break;
                    const cav_w = inner_d[0] + inner_d[1];
                    if (thick[0] >= cav_w * 0.25 or thick[1] >= cav_w * 0.25) {
                        valid_ring = false;
                        break;
                    }
                }
                if (valid_ring) {
                    chosen_outer = outer_i;
                    chosen_center = c_in;
                    break;
                }
            }
            const outer_i = chosen_outer orelse continue;
            const outer_lp = loops.items[outer_i];
            const outer_pts = loop_pts.items[outer_lp.start..][0..outer_lp.len];
            const outer_ccw = (try loopSignedArea2Budget(outer_pts, c)) > 0;
            const score = (try signedDistAndGradLoop2D(ref2, outer_pts, outer_ccw, c)).sd;
            if (best == null or score > best.?.score) {
                best = .{
                    .outer_i = outer_i,
                    .inner_i = inner_i,
                    .outer_ccw = outer_ccw,
                    .center2 = chosen_center,
                    .score = score,
                };
            }
        }
        if (best) |b| {
            const outer_lp = loops.items[b.outer_i];
            const inner_lp = loops.items[b.inner_i];
            if (b.score < -0.1 * @sqrt(outer_lp.abs_area)) continue;
            const outer_src = loop_pts.items[outer_lp.start..][0..outer_lp.len];
            const r_in_max = @max(0.0, (try signedDistAndGradLoop2D(b.center2, outer_src, b.outer_ccw, c)).sd);
            var r_out_max: f64 = 0;
            for (outer_src, 0..) |pt, pi| {
                if (pi & 31 == 0) try c.tick();
                const dx = pt[0] - b.center2[0];
                const dy = pt[1] - b.center2[1];
                r_out_max = @max(r_out_max, @sqrt(dx * dx + dy * dy));
            }
            const outer_copy = try alloc.dupe([2]f64, outer_src);
            errdefer alloc.free(outer_copy);
            const inner_copy = try alloc.dupe([2]f64, loop_pts.items[inner_lp.start..][0..inner_lp.len]);
            return .{
                .orig = orig,
                .u = u,
                .v = v,
                .sweep = sweep,
                .outer = outer_copy,
                .inner = inner_copy,
                .outer_ccw = b.outer_ccw,
                .outer_area = outer_lp.abs_area,
                .center2 = b.center2,
                .r_in_max = r_in_max,
                .r_out_max = r_out_max,
                .t_lo = v_lo,
                .t_hi = v_hi,
            };
        }
    }
    return null;
}

const CachedSlice = struct {
    valid: bool = false,
    tz: f64 = 0,
    has_loops: bool = false,
    loop_pts: std.ArrayList([2]f64) = .empty,
    loops: std.ArrayList(Loop2D) = .empty,
};

const SliceCache = struct {
    slots: [12]CachedSlice = @splat(.{}),
    used: usize = 0,
    next_evict: usize = 0,
    segs: std.ArrayList(SliceSeg2) = .empty,

    fn deinit(self: *SliceCache, alloc: std.mem.Allocator) void {
        for (&self.slots) |*s| {
            s.loop_pts.deinit(alloc);
            s.loops.deinit(alloc);
        }
        self.segs.deinit(alloc);
    }

    fn find(self: *const SliceCache, tz: f64, tol: f64) ?*const CachedSlice {
        for (self.slots[0..self.used]) |*s| {
            if (s.valid and @abs(s.tz - tz) <= tol) return s;
        }
        return null;
    }

    fn getOrBuild(
        self: *SliceCache,
        alloc: std.mem.Allocator,
        shell: Shape,
        shell_comps: Components,
        cid: u32,
        comp_world_box: Box,
        sec: HollowSection,
        tz: f64,
        tol: f64,
        c: *t.Control,
    ) !*const CachedSlice {
        if (self.find(tz, tol)) |hit| return hit;
        const idx: usize = if (self.used < self.slots.len) blk: {
            const i = self.used;
            self.used += 1;
            break :blk i;
        } else blk: {
            const i = self.next_evict;
            self.next_evict = (self.next_evict + 1) % self.slots.len;
            break :blk i;
        };
        var slot = &self.slots[idx];
        slot.valid = false;
        slot.has_loops = false;
        slot.loop_pts.clearRetainingCapacity();
        slot.loops.clearRetainingCapacity();
        self.segs.clearRetainingCapacity();
        const plane_orig = sec.orig + scale(sec.sweep, tz);
        try sliceComponent2D(alloc, shell, shell_comps, cid, comp_world_box, plane_orig, sec.sweep, sec.u, sec.v, &self.segs, c);
        slot.has_loops = try chainSliceLoopsMin(alloc, self.segs.items, &slot.loop_pts, &slot.loops, 1, c);
        slot.tz = tz;
        slot.valid = true;
        return slot;
    }
};

/// Evaluate `shell` component `cid` at cached transverse slice `tz_slice` and
/// return the verified signed 2D distance from `pt` to the enclosing outer loop
/// (> 0 strictly inside `cid`'s filled outer volume, 0 on boundary, < 0 outside).
noinline fn evalSliceFillAtPoint(
    alloc: std.mem.Allocator,
    shell: Shape,
    shell_comps: Components,
    cid: u32,
    comp_world_box: Box,
    sec: HollowSection,
    pt: V,
    tz_slice: f64,
    cache: *SliceCache,
    c: *t.Control,
) !f64 {
    const step = coordStep(sec.orig);
    const slot = try cache.getOrBuild(alloc, shell, shell_comps, cid, comp_world_box, sec, tz_slice, step * 8.0, c);
    if (!slot.has_loops) return -t.inf;

    var shell_comp = shell;
    shell_comp.only_comp = cid;
    shell_comp.only_comp_box = comp_world_box;

    const q = pt - sec.orig;
    const p2 = [2]f64{ dot(q, sec.u), dot(q, sec.v) };
    const pt_on_slice = sec.orig + scale(sec.sweep, slot.tz) + scale(sec.u, p2[0]) + scale(sec.v, p2[1]);

    var enc_count: usize = 0;
    var smallest_enc: ?usize = null;
    var outer_enc: ?usize = null;
    for (slot.loops.items, 0..) |lp, li| {
        const pts = slot.loop_pts.items[lp.start..][0..lp.len];
        switch (try pointInLoop2DBudget(p2, pts, c)) {
            .outside => {},
            .on_edge, .inside => {
                enc_count += 1;
                if (smallest_enc == null or lp.abs_area < slot.loops.items[smallest_enc.?].abs_area) {
                    outer_enc = smallest_enc;
                    smallest_enc = li;
                } else if (outer_enc == null or lp.abs_area < slot.loops.items[outer_enc.?].abs_area) {
                    outer_enc = li;
                }
            },
        }
    }
    if (enc_count == 0) {
        var max_sd: f64 = -t.inf;
        for (slot.loops.items) |lp| {
            const pts = slot.loop_pts.items[lp.start..][0..lp.len];
            const ccw = (try loopSignedArea2Budget(pts, c)) > 0;
            const r = try signedDistAndGradLoop2D(p2, pts, ccw, c);
            max_sd = @max(max_sd, r.sd);
        }
        return @min(max_sd, 0.0);
    }
    if (enc_count % 2 == 1) {
        // Inside solid wall, rib, or solid end-cap: confirm 3D solid parity.
        const outer_lp = slot.loops.items[smallest_enc.?];
        const outer_pts = slot.loop_pts.items[outer_lp.start..][0..outer_lp.len];
        const outer_ccw = (try loopSignedArea2Budget(outer_pts, c)) > 0;
        const ro = try signedDistAndGradLoop2D(p2, outer_pts, outer_ccw, c);
        if (ro.sd <= eps) return @min(ro.sd, 0.0);
        const pr = try ray(shell_comp, pt_on_slice, c);
        if (!pr.inside and !pr.grazed) return 0;
        return ro.sd;
    }
    // Even non-zero nesting: inside hollow cavity enclosed by `outer_enc`.
    const outer_idx = outer_enc orelse return 0;
    const outer_lp = slot.loops.items[outer_idx];
    const outer_pts = slot.loop_pts.items[outer_lp.start..][0..outer_lp.len];
    const outer_ccw = (try loopSignedArea2Budget(outer_pts, c)) > 0;
    const ro = try signedDistAndGradLoop2D(p2, outer_pts, outer_ccw, c);
    if (ro.sd <= eps) return @min(ro.sd, 0.0);
    const inner_lp = slot.loops.items[smallest_enc.?];
    const inner_pts = slot.loop_pts.items[inner_lp.start..][0..inner_lp.len];
    const in_inner = try pointInLoop2DBudget(p2, inner_pts, c);
    if (in_inner != .on_edge) {
        const pr = try ray(shell_comp, pt_on_slice, c);
        if (in_inner == .inside) {
            if (pr.inside or pr.grazed) return 0;
        } else {
            if (!pr.inside and !pr.grazed) return 0;
        }
    }
    return ro.sd;
}

/// Returns true iff `other`'s ACTUAL 3D mesh (vertices + edges clipped to `host`'s
/// axial slab `[host_sec.t_lo, host_sec.t_hi]` AND intersected with the confirmed
/// crossing planes) protrudes strictly outside `host`'s actual 3D outer surface,
/// or coincides with `host`'s outer surface everywhere.
/// Strictly O(N log N) via pure O(1) sector×band bucketing, cached slices, and
/// O(log N) BVH ray pre-filtering — handles unsubdivided pipes in narrowed sleeves,
/// tapered 1,024-sided cones, and finite short ducts.
noinline fn extendsOutsideActual3D(
    alloc: std.mem.Allocator,
    host_shell: Shape,
    host_comps: Components,
    host_cid: u32,
    host_comp: Component,
    host_sec: HollowSection,
    other_shell: Shape,
    other_comps: Components,
    other_cid: u32,
    other_comp: Component,
    pair_witness: CrossWitness,
    c: *t.Control,
) !bool {
    const host_box = host_shell.m.bounds(host_comp.bounds);
    const other_box = other_shell.m.bounds(other_comp.bounds);
    const step = coordStep(host_sec.orig);
    const outer_tol = @max(eps * 4, 64.0 * std.math.floatEps(f64) * @max(@reduce(.Max, @abs(host_sec.orig)), 1.0));
    const n_sec: usize = 32;
    const max_cp: usize = 12;
    const n_bands: usize = 3 + max_cp; // 0..2 = low/mid/high slab, 3..14 = distinct crossing planes

    var cross_planes: [max_cp]f64 = @splat(0.0);
    var n_cp: usize = 1;
    if (pair_witness.weight > 0) {
        const tz_dedup = @max(step * 8.0, 0.004 * (host_sec.t_hi - host_sec.t_lo));
        const addPlane = struct {
            fn run(cand_in: f64, t_lo: f64, t_hi: f64, dedup: f64, planes: *[max_cp]f64, count: *usize) void {
                const cand = @min(t_hi, @max(t_lo, cand_in));
                for (planes[0..count.*]) |prev| {
                    if (@abs(cand - prev) <= dedup) return;
                }
                if (count.* < max_cp) {
                    planes[count.*] = cand;
                    count.* += 1;
                }
            }
        }.run;

        // First add each spatially distinct crossing cluster (handles multi-waist sleeves
        // whose waists sit at separated axial positions, e.g. z = ±0.57 m).
        for (pair_witness.clusters[0..pair_witness.n_clusters]) |cl| {
            if (cl.weight <= 0) continue;
            const tz_c = dot(cl.mean() - host_sec.orig, host_sec.sweep);
            addPlane(tz_c, host_sec.t_lo, host_sec.t_hi, tz_dedup, &cross_planes, &n_cp);
        }

        // Also include the aggregate witness box midpoint and ends as fallback planes.
        const sa: [3]f64 = host_sec.sweep;
        const po: [3]f64 = host_sec.orig;
        const blo: [3]f64 = pair_witness.box.lo;
        const bhi: [3]f64 = pair_witness.box.hi;
        var w_lo: f64 = 0;
        var w_hi: f64 = 0;
        inline for (0..3) |k| {
            const a0 = sa[k] * (blo[k] - po[k]);
            const a1 = sa[k] * (bhi[k] - po[k]);
            w_lo += @min(a0, a1);
            w_hi += @max(a0, a1);
        }
        w_lo = @min(host_sec.t_hi, @max(host_sec.t_lo, w_lo));
        w_hi = @min(host_sec.t_hi, @max(host_sec.t_lo, w_hi));
        const w_mid = 0.5 * (w_lo + w_hi);
        for ([3]f64{ w_mid, w_lo, w_hi }) |cand| {
            addPlane(cand, host_sec.t_lo, host_sec.t_hi, tz_dedup, &cross_planes, &n_cp);
        }
    }

    const Bucket = struct {
        valid: bool = false,
        d: f64 = -1,
        pt: V = @splat(0),
        p2: [2]f64 = .{ 0, 0 },
        tz: f64 = 0,
    };
    var buckets: [n_bands][n_sec]Bucket = undefined;
    for (&buckets) |*row| {
        for (row) |*bk| bk.* = .{};
    }
    var any_point = false;
    var min_r: f64 = t.inf;

    const considerPoint = struct {
        inline fn run(
            h_sec: HollowSection,
            w: V,
            tz: f64,
            band_override: ?usize,
            bks: *[n_bands][n_sec]Bucket,
            any_p: *bool,
            min_rad: *f64,
        ) void {
            any_p.* = true;
            const q = w - h_sec.orig;
            const p2 = [2]f64{ dot(q, h_sec.u), dot(q, h_sec.v) };
            const dx = p2[0] - h_sec.center2[0];
            const dy = p2[1] - h_sec.center2[1];
            const d = @sqrt(dx * dx + dy * dy);
            if (d < min_rad.*) min_rad.* = d;
            const band: usize = band_override orelse blk: {
                const span = h_sec.t_hi - h_sec.t_lo;
                const frac = if (span > eps) (tz - h_sec.t_lo) / span else 0.5;
                break :blk if (frac <= 0.25) 0 else if (frac >= 0.75) 2 else 1;
            };
            const ang = std.math.atan2(dy, dx);
            const si = @min(n_sec - 1, @as(usize, @intFromFloat(@max(0.0, (ang + std.math.pi) / (2.0 * std.math.pi) * @as(f64, @floatFromInt(n_sec))))));
            if (!bks[band][si].valid or d > bks[band][si].d) {
                bks[band][si] = .{ .valid = true, .d = d, .pt = w, .p2 = p2, .tz = tz };
            }
        }
    }.run;

    // 1. Scan actual 3D vertices of `other_comp` inside `host`'s axial slab (O(N), zero slices).
    for (other_comps.unique_verts[other_comp.first_vert..][0..other_comp.vert_count], 0..) |lv, vi| {
        if (vi & 15 == 0) try c.tick();
        const w = other_shell.m.apply(lv);
        const tz = dot(w - host_sec.orig, host_sec.sweep);
        if (tz < host_sec.t_lo - step or tz > host_sec.t_hi + step) continue;
        considerPoint(host_sec, w, tz, null, &buckets, &any_point, &min_r);
    }

    // 2. Clip actual 3D triangle edges of `other_comp` that straddle `t_lo`, `t_hi`,
    //    or any confirmed crossing plane `cross_planes[0..n_cp]` (catches unsubdivided
    //    long pipes protruding through a locally narrowed sleeve waist!).
    const host_nonconvex = host_sec.r_in_max < 0.45 * host_sec.r_out_max;
    const visitTri = struct {
        fn run(
            h_sec: HollowSection,
            o_sh: Shape,
            o_cp: Components,
            o_cid: u32,
            ti: u32,
            st: f64,
            check_mid: bool,
            cps: []const f64,
            bks: *[n_bands][n_sec]Bucket,
            any_p: *bool,
            min_rad: *f64,
        ) void {
            if (!o_sh.triClosed(ti) or o_cp.componentOf(ti) != o_cid) return;
            const tr = o_sh.tri(ti);
            const tzs = [3]f64{
                dot(tr[0] - h_sec.orig, h_sec.sweep),
                dot(tr[1] - h_sec.orig, h_sec.sweep),
                dot(tr[2] - h_sec.orig, h_sec.sweep),
            };
            const lo_t = @min(tzs[0], @min(tzs[1], tzs[2]));
            const hi_t = @max(tzs[0], @max(tzs[1], tzs[2]));
            if (hi_t < h_sec.t_lo - st or lo_t > h_sec.t_hi + st) return;
            const straddles_end = lo_t < h_sec.t_lo - st or hi_t > h_sec.t_hi + st;
            var straddles_cp = false;
            for (cps) |cp| {
                if (lo_t <= cp + st and hi_t >= cp - st) {
                    straddles_cp = true;
                    break;
                }
            }
            if (!straddles_end and !straddles_cp and !check_mid) return;

            const edge_pairs = [3][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } };
            inline for (edge_pairs) |ep| {
                const ia = ep[0];
                const ib = ep[1];
                const za = tzs[ia];
                const zb = tzs[ib];
                const dz = zb - za;
                if (straddles_end or check_mid) {
                    var s0: f64 = 0;
                    var s1: f64 = 1;
                    var valid_seg = true;
                    if (@abs(dz) <= 1e-15) {
                        if (za < h_sec.t_lo - st or za > h_sec.t_hi + st) valid_seg = false;
                    } else if (dz > 0) {
                        s0 = @max(s0, (h_sec.t_lo - za) / dz);
                        s1 = @min(s1, (h_sec.t_hi - za) / dz);
                    } else {
                        s0 = @max(s0, (h_sec.t_hi - za) / dz);
                        s1 = @min(s1, (h_sec.t_lo - za) / dz);
                    }
                    if (valid_seg and s0 <= s1 + 1e-12) {
                        const cs0 = clamp(s0);
                        const cs1 = clamp(s1);
                        if (cs0 > 1e-9) {
                            const q = tr[ia] + scale(tr[ib] - tr[ia], cs0);
                            considerPoint(h_sec, q, za + dz * cs0, null, bks, any_p, min_rad);
                        }
                        if (cs1 < 1.0 - 1e-9) {
                            const q = tr[ia] + scale(tr[ib] - tr[ia], cs1);
                            considerPoint(h_sec, q, za + dz * cs1, null, bks, any_p, min_rad);
                        }
                        if (check_mid) {
                            const cm = 0.5 * (cs0 + cs1);
                            const q = tr[ia] + scale(tr[ib] - tr[ia], cm);
                            considerPoint(h_sec, q, za + dz * cm, null, bks, any_p, min_rad);
                        }
                    }
                }
                if (straddles_cp and @abs(dz) > 1e-15) {
                    for (cps, 0..) |cp, ci| {
                        if ((za - cp) * (zb - cp) <= 0) {
                            const s_cp = clamp((cp - za) / dz);
                            const q = tr[ia] + scale(tr[ib] - tr[ia], s_cp);
                            considerPoint(h_sec, q, cp, 3 + ci, bks, any_p, min_rad);
                        }
                    }
                }
            }
        }
    }.run;

    const nodeInSlab = struct {
        inline fn run(b: Box, orig: V, sw: V, t_lo: f64, t_hi: f64, pad: f64, check_mid: bool, cps: []const f64) bool {
            const sa: [3]f64 = sw;
            const po: [3]f64 = orig;
            const blo: [3]f64 = b.lo;
            const bhi: [3]f64 = b.hi;
            var lo: f64 = 0;
            var hi: f64 = 0;
            inline for (0..3) |k| {
                const a0 = sa[k] * (blo[k] - po[k]);
                const a1 = sa[k] * (bhi[k] - po[k]);
                lo += @min(a0, a1);
                hi += @max(a0, a1);
            }
            if (hi < t_lo - pad or lo > t_hi + pad) return false;
            if (check_mid or lo < t_lo - pad or hi > t_hi + pad) return true;
            for (cps) |cp| {
                if (lo <= cp + pad and hi >= cp - pad) return true;
            }
            return false;
        }
    }.run;

    const cps = cross_planes[0..n_cp];
    if (other_shell.tree) |tr| {
        var todo: [65]u32 = undefined;
        todo[0] = 0;
        var sp: usize = 1;
        while (sp > 0) {
            sp -= 1;
            const id = todo[sp];
            try c.tick();
            const nb = other_shell.bounds(id);
            if (nb.distance(other_box) > step * step) continue;
            if (!nodeInSlab(nb, host_sec.orig, host_sec.sweep, host_sec.t_lo, host_sec.t_hi, step, host_nonconvex, cps)) continue;
            const n = other_shell.count(id);
            if (n == 0) {
                const first = tr.nodes[id].first;
                todo[sp] = first;
                todo[sp + 1] = first + 1;
                sp += 2;
                continue;
            }
            for (0..n) |k| {
                try c.tick();
                visitTri(host_sec, other_shell, other_comps, other_cid, other_shell.prim(id, k), step, host_nonconvex, cps, &buckets, &any_point, &min_r);
            }
        }
    } else {
        for (0..other_shell.mesh.indices.len / 3) |ti| {
            try c.tick();
            visitTri(host_sec, other_shell, other_comps, other_cid, @intCast(ti), step, host_nonconvex, cps, &buckets, &any_point, &min_r);
        }
    }

    if (!any_point) return false;

    var host_comp_shape = host_shell;
    host_comp_shape.only_comp = host_cid;
    host_comp_shape.only_comp_box = host_box;

    var cache: SliceCache = .{};
    defer cache.deinit(alloc);
    const cap_inset = @min(step * 4.0, 0.01 * (host_sec.t_hi - host_sec.t_lo));

    const isOutsideHostActual = struct {
        fn run(
            al: std.mem.Allocator,
            h_sh: Shape,
            h_comp_sh: Shape,
            h_cp: Components,
            h_cid: u32,
            h_box: Box,
            h_sec: HollowSection,
            pt: V,
            tz: f64,
            c_inset: f64,
            st: f64,
            o_tol: f64,
            sl_cache: *SliceCache,
            ctrl: *t.Control,
        ) !bool {
            const tz_in = @min(h_sec.t_hi - c_inset, @max(h_sec.t_lo + c_inset, tz));
            const pt_slice = pt + scale(h_sec.sweep, tz_in - tz);
            // If all 6 slice slots are occupied and this `tz_in` misses the cache,
            // run an O(log N) 3D BVH parity + transverse-ray check so tilted
            // 1,024-sided sleeves never thrash the slice cache.
            if (sl_cache.used >= sl_cache.slots.len and sl_cache.find(tz_in, st * 8.0) == null) {
                const pr = try ray(h_comp_sh, pt_slice, ctrl);
                if (pr.inside and !pr.grazed) return false;
                if (!pr.inside and !pr.grazed) {
                    var any_escaped = false;
                    for ([4]V{ h_sec.u, -h_sec.u, h_sec.v, -h_sec.v }) |dir| {
                        const ex = try rayExit(h_comp_sh, pt_slice, dir, ctrl);
                        if (ex.grazed or !std.math.isFinite(ex.exit)) {
                            any_escaped = true;
                            break;
                        }
                    }
                    if (!any_escaped) return false;
                }
            }
            const inside_d = try evalSliceFillAtPoint(al, h_sh, h_cp, h_cid, h_box, h_sec, pt_slice, tz_in, sl_cache, ctrl);
            return inside_d < -o_tol;
        }
    }.run;

    // 3. Evaluate the <= 192 sector-extremal points against `host`'s outer boundary.
    var any_non_coincident = false;
    var band_top_d: [n_bands]f64 = @splat(-1);
    var band_top_pt: [n_bands]V = undefined;
    var band_top_tz: [n_bands]f64 = @splat(0);
    var band_min_sd: [n_bands]f64 = @splat(t.inf);
    var band_min_pt: [n_bands]V = undefined;
    var band_min_tz: [n_bands]f64 = @splat(0);
    for (0..n_bands) |band| {
        for (buckets[band]) |bk| {
            if (!bk.valid) continue;
            if (bk.d > band_top_d[band]) {
                band_top_d[band] = bk.d;
                band_top_pt[band] = bk.pt;
                band_top_tz[band] = bk.tz;
            }
            // Fast O(1) strictly-inside check against inscribed circle around `center2`.
            if (bk.d < host_sec.r_in_max - outer_tol) {
                any_non_coincident = true;
                continue;
            }
            const r = try signedDistAndGradLoop2D(bk.p2, host_sec.outer, host_sec.outer_ccw, c);
            if (r.sd < band_min_sd[band]) {
                band_min_sd[band] = r.sd;
                band_min_pt[band] = bk.pt;
                band_min_tz[band] = bk.tz;
            }
            if (r.sd < -outer_tol) {
                if (try isOutsideHostActual(alloc, host_shell, host_comp_shape, host_comps, host_cid, host_box, host_sec, bk.pt, bk.tz, cap_inset, step, outer_tol, &cache, c)) {
                    return true;
                }
            }
            if (@abs(r.sd) > outer_tol) any_non_coincident = true;
        }
    }

    // 4. For tapered/narrowed hosts where the outer wall contracts away from `tz = 0`:
    //    - Verify the extremal points in bands 0 and 2 directly against `host`'s cached slice.
    //    - For every distinct off-center crossing plane (`cps[1..n_cp]`), all <= 32 buckets
    //      in band `3 + ci` share the exact same `tz = cps[ci]`, so one cached slice checks
    //      every angular sector (catching protrusions even when narrower than `host_sec` at `tz = 0`).
    for ([2]usize{ 0, 2 }) |band| {
        if (band_top_d[band] >= 0 and @abs(band_top_tz[band]) > step) {
            if (try isOutsideHostActual(alloc, host_shell, host_comp_shape, host_comps, host_cid, host_box, host_sec, band_top_pt[band], band_top_tz[band], cap_inset, step, outer_tol, &cache, c)) {
                return true;
            }
        }
        if (std.math.isFinite(band_min_sd[band]) and @abs(band_min_tz[band]) > step) {
            const diff = band_min_pt[band] - band_top_pt[band];
            if (dot(diff, diff) > step * step) {
                if (try isOutsideHostActual(alloc, host_shell, host_comp_shape, host_comps, host_cid, host_box, host_sec, band_min_pt[band], band_min_tz[band], cap_inset, step, outer_tol, &cache, c)) {
                    return true;
                }
            }
        }
    }
    for (1..n_cp) |ci| {
        if (@abs(cps[ci]) <= step * 8.0) continue;
        const band = 3 + ci;
        for (buckets[band]) |bk| {
            if (!bk.valid) continue;
            if (try isOutsideHostActual(alloc, host_shell, host_comp_shape, host_comps, host_cid, host_box, host_sec, bk.pt, bk.tz, cap_inset, step, outer_tol, &cache, c)) {
                return true;
            }
        }
    }

    // Allow exact superimposed identical outer pipes (every point lies on `host.outer`
    // and encloses `host.center2`), while excluding pipes strictly inside a sleeve.
    return !any_non_coincident and min_r >= host_sec.r_in_max - outer_tol;
}

/// Returns true iff `m` (already confirmed in air along `n_out`) is completely
/// enclosed 360 degrees by `sh_comp` inside the local plane `span(n_out, e)`.
fn enclosedInLocalPlane(sh_comp: Shape, m: V, n_out: V, e: V, ctrl: *t.Control) !bool {
    const inv_s2: f64 = 0.7071067811865475;
    const dirs = [6]V{
        e,
        -e,
        scale(n_out + e, inv_s2),
        scale(n_out - e, inv_s2),
        scale(-n_out + e, inv_s2),
        scale(-n_out - e, inv_s2),
    };
    for (dirs) |dir| {
        const ex = try rayExit(sh_comp, m, dir, ctrl);
        if (ex.grazed or !std.math.isFinite(ex.exit)) return false;
    }
    return true;
}

/// Classify whether closed-shell triangle `tr` of component `cid` lies on `cid`'s
/// **outer** boundary (adjacent to exterior air) rather than an inner hollow-cavity
/// wall. Uses local-frame 360-degree enclosure around the triangle's outward normal
/// so straight pipes, tapered reducers, stepped external ribs/troughs, end-caps,
/// AND curved 90/180-degree elbows classify accurately under any rigid rotation.
noinline fn isOuterTriangle(
    alloc: std.mem.Allocator,
    shell: Shape,
    shell_comp: Shape,
    shell_comps: Components,
    cid: u32,
    comp_world_box: Box,
    sec: HollowSection,
    tr: Tri,
    cache: *SliceCache,
    c: *t.Control,
) !bool {
    const n = normal(tr);
    if (dot(n, n) <= 1e-18) return false;
    const cent = scale(tr[0] + tr[1] + tr[2], 1.0 / 3.0);
    const pstep = coordStep(cent);

    const classifyAirPoint = struct {
        fn run(
            al: std.mem.Allocator,
            sh: Shape,
            sh_comp: Shape,
            sh_cp: Components,
            comp_id: u32,
            c_box: Box,
            h_sec: HollowSection,
            face: Tri,
            q_air: V,
            n_out: V,
            st: f64,
            sl_cache: *SliceCache,
            ctrl: *t.Control,
        ) !bool {
            // 1. Cast ray along outward face normal `+n_out`.
            const ex_fwd = try rayExit(sh_comp, q_air, n_out, ctrl);
            if (!ex_fwd.grazed and !std.math.isFinite(ex_fwd.exit)) {
                // Escaped to infinity along `+n_out`. Usually exterior; guard only
                // sloped tapered inner walls (e.g. short reducers where `+n_out`
                // tilts axially and exits an open mouth) using the purely transverse
                // projection confirmed by the cached 2D slice at `tz_q`.
                const sw_dot = dot(n_out, h_sec.sweep);
                if (@abs(sw_dot) > 0.02 and @abs(sw_dot) < 0.99) {
                    const qq = q_air - h_sec.orig;
                    const tz_q = dot(qq, h_sec.sweep);
                    if (tz_q >= h_sec.t_lo - st and tz_q <= h_sec.t_hi + st) {
                        const n_perp = n_out - scale(h_sec.sweep, sw_dot);
                        const np_len2 = dot(n_perp, n_perp);
                        if (np_len2 > 1e-12) {
                            const d_t = scale(n_perp, 1.0 / @sqrt(np_len2));
                            const ex_t = try rayExit(sh_comp, q_air, d_t, ctrl);
                            if (!ex_t.grazed and std.math.isFinite(ex_t.exit) and ex_t.exit > st) {
                                const m_t = q_air + scale(d_t, 0.5 * ex_t.exit);
                                const pm = try ray(sh_comp, m_t, ctrl);
                                if (!pm.inside and !pm.grazed) {
                                    const e_t = unit(cross(h_sec.sweep, d_t));
                                    if (dot(e_t, e_t) > 0.5 and try enclosedInLocalPlane(sh_comp, m_t, d_t, e_t, ctrl)) {
                                        const cap_inset = @min(st * 4.0, 0.01 * (h_sec.t_hi - h_sec.t_lo));
                                        const tz_in = @min(h_sec.t_hi - cap_inset, @max(h_sec.t_lo + cap_inset, tz_q));
                                        const q_sl = q_air + scale(h_sec.sweep, tz_in - tz_q);
                                        const fill_d = try evalSliceFillAtPoint(al, sh, sh_cp, comp_id, c_box, h_sec, q_sl, tz_in, sl_cache, ctrl);
                                        if (fill_d > eps) return false;
                                    }
                                }
                            }
                        }
                    }
                }
                return true;
            }

            // 2. `+n_out` hit component `cid` at finite distance `d_hit`: test whether
            //    the midpoint `m` is enclosed 360 degrees in ANY local cross-section
            //    plane `span(n_out, e)` perpendicular to the local pipe/elbow tangent.
            if (!ex_fwd.grazed and std.math.isFinite(ex_fwd.exit) and ex_fwd.exit > st) {
                const m = q_air + scale(n_out, 0.5 * ex_fwd.exit);
                const pm = try ray(sh_comp, m, ctrl);
                if (!pm.inside and !pm.grazed) {
                    var cands: [15]V = undefined;
                    var n_cands: usize = 0;
                    const pushDir = struct {
                        fn run(raw: V, normal_v: V, out: *[15]V, count: *usize) void {
                            if (count.* >= out.len) return;
                            const proj = raw - scale(normal_v, dot(raw, normal_v));
                            const len2 = dot(proj, proj);
                            if (len2 <= 1e-12) return;
                            const u = scale(proj, 1.0 / @sqrt(len2));
                            for (out[0..count.*]) |prev| {
                                if (@abs(dot(u, prev)) > 1.0 - 1e-4) return;
                            }
                            out[count.*] = u;
                            count.* += 1;
                        }
                    }.run;

                    // Priority 1: component cross-section direction (exact for straight/tapered/non-convex ducts).
                    pushDir(cross(n_out, h_sec.sweep), n_out, &cands, &n_cands);
                    // Priority 2: triangle edge directions & their tangent perpendiculars (exact
                    // 0-degree local cross-section plane on curved 90/180-deg elbows, even at open mouths!).
                    inline for (0..3) |ei| {
                        const ed = face[(ei + 1) % 3] - face[ei];
                        pushDir(ed, n_out, &cands, &n_cands);
                        pushDir(cross(n_out, ed), n_out, &cands, &n_cands);
                    }
                    // Priority 3: 8 evenly spaced local tangent directions (11.25-deg max error,
                    // handles arbitrarily retriangulated curved elbows under any rigid rotation).
                    const b1 = if (n_cands > 0) cands[0] else blk: {
                        const na: [3]f64 = n_out;
                        const ref_ax: V = if (@abs(na[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
                        break :blk unit(cross(n_out, ref_ax));
                    };
                    const b2 = unit(cross(n_out, b1));
                    for (0..8) |k| {
                        const ang = std.math.pi * @as(f64, @floatFromInt(k)) / 8.0;
                        pushDir(scale(b1, @cos(ang)) + scale(b2, @sin(ang)), n_out, &cands, &n_cands);
                    }

                    for (cands[0..n_cands]) |e| {
                        try ctrl.tick();
                        if (try enclosedInLocalPlane(sh_comp, m, n_out, e, ctrl)) return false;
                    }
                    return true;
                }
            }

            // 3. Rare grazing fallback: fall back to cached 2D slice classification.
            const qq = q_air - h_sec.orig;
            const tz_q = dot(qq, h_sec.sweep);
            if (tz_q < h_sec.t_lo - st or tz_q > h_sec.t_hi + st) return true;
            const cap_inset = @min(st * 4.0, 0.01 * (h_sec.t_hi - h_sec.t_lo));
            const tz_in = @min(h_sec.t_hi - cap_inset, @max(h_sec.t_lo + cap_inset, tz_q));
            const q_sl = q_air + scale(h_sec.sweep, tz_in - tz_q);
            const fill_d = try evalSliceFillAtPoint(al, sh, sh_cp, comp_id, c_box, h_sec, q_sl, tz_in, sl_cache, ctrl);
            return fill_d <= eps;
        }
    }.run;

    const sample_pts = [2]V{
        cent,
        scale(tr[0], 0.5) + scale(tr[1], 0.25) + scale(tr[2], 0.25),
    };
    const mults = [2]f64{ 1.0, 4.0 };
    for (sample_pts) |sp_pt| {
        for (mults) |mult| {
            const c_pos = sp_pt + scale(n, pstep * mult);
            const c_neg = sp_pt - scale(n, pstep * mult);
            const r_pos = try ray(shell_comp, c_pos, c);
            const r_neg = try ray(shell_comp, c_neg, c);
            if (r_pos.grazed or r_neg.grazed) continue;
            if (!r_pos.inside and r_neg.inside) {
                return classifyAirPoint(alloc, shell, shell_comp, shell_comps, cid, comp_world_box, sec, tr, c_pos, n, pstep, cache, c);
            }
            if (!r_neg.inside and r_pos.inside) {
                return classifyAirPoint(alloc, shell, shell_comp, shell_comps, cid, comp_world_box, sec, tr, c_neg, -n, pstep, cache, c);
            }
            if (r_pos.inside and r_neg.inside) return false;
            // Both sides air (e.g. wall thinner than pstep): outer if either side is exterior.
            if (try classifyAirPoint(alloc, shell, shell_comp, shell_comps, cid, comp_world_box, sec, tr, c_pos, n, pstep, cache, c)) return true;
            return classifyAirPoint(alloc, shell, shell_comp, shell_comps, cid, comp_world_box, sec, tr, c_neg, -n, pstep, cache, c);
        }
    }
    // Grazing fallback: check both sides directly.
    if (try classifyAirPoint(alloc, shell, shell_comp, shell_comps, cid, comp_world_box, sec, tr, cent + scale(n, pstep * 2.0), n, pstep, cache, c)) return true;
    return classifyAirPoint(alloc, shell, shell_comp, shell_comps, cid, comp_world_box, sec, tr, cent - scale(n, pstep * 2.0), -n, pstep, cache, c);
}

/// Exact, 100% rotation-invariant 3D BVH sphere query computing
/// `min(r_upper, min_{T in dH_outer} dist(p, T))` for closed hollow component `cid`.
/// Nearer-child-first traversal prunes all subtrees beyond the current best radius.
noinline fn outerSurfaceDistance3D(
    alloc: std.mem.Allocator,
    shell: Shape,
    shell_comp: Shape,
    shell_comps: Components,
    cid: u32,
    comp_world_box: Box,
    sec: HollowSection,
    p: V,
    r_upper: f64,
    cache: *SliceCache,
    c: *t.Control,
) !f64 {
    if (r_upper <= eps) return 0;
    const Node = struct { id: u32, dist: f64 };
    const pt = Box.point(p);
    const pt_loc: ?Box = if (shell_comp.inv_m) |im| invLocalPointBox(shell_comp.treeTransform(), im, p) else null;
    const loc_scale_sq: f64 = if (shell_comp.inv_m) |im| minSingularScaleSq(shell_comp.treeTransform(), im) else 0.0;
    const nodeDist = struct {
        inline fn run(sh: Shape, idx: u32, wpt: Box, lpt: ?Box, lss: f64) f64 {
            var d = sh.bounds(idx).distance(wpt);
            if (lpt) |lp| d = @max(d, sh.local(idx).distance(lp) * lss);
            return d;
        }
    }.run;

    var best_sq = r_upper * r_upper;
    var stack: [65]Node = undefined;
    const root_d = nodeDist(shell_comp, 0, pt, pt_loc, loc_scale_sq);
    if (root_d >= best_sq) return r_upper;
    stack[0] = .{ .id = 0, .dist = root_d };
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const entry = stack[sp];
        if (entry.dist >= best_sq) continue;
        try c.tick();
        const i = entry.id;
        if (shell_comp.bounds(i).distance(comp_world_box) > eps * eps) continue;
        const n = shell_comp.count(i);
        if (n == 0) {
            const tr = shell_comp.tree orelse continue;
            const first = tr.nodes[i].first;
            const d0 = nodeDist(shell_comp, first, pt, pt_loc, loc_scale_sq);
            const d1 = nodeDist(shell_comp, first + 1, pt, pt_loc, loc_scale_sq);
            if (d0 <= d1) {
                if (d1 < best_sq) {
                    stack[sp] = .{ .id = first + 1, .dist = d1 };
                    sp += 1;
                }
                if (d0 < best_sq) {
                    stack[sp] = .{ .id = first, .dist = d0 };
                    sp += 1;
                }
            } else {
                if (d0 < best_sq) {
                    stack[sp] = .{ .id = first, .dist = d0 };
                    sp += 1;
                }
                if (d1 < best_sq) {
                    stack[sp] = .{ .id = first + 1, .dist = d1 };
                    sp += 1;
                }
            }
            continue;
        }
        for (0..n) |k| {
            try c.tick();
            const ti = shell_comp.prim(i, k);
            if (!shell_comp.triClosed(ti) or shell_comps.componentOf(ti) != cid) continue;
            const face = shell_comp.tri(ti);
            const v = closestPoint(p, face) - p;
            const sq = dot(v, v);
            if (sq < best_sq) {
                if (try isOuterTriangle(alloc, shell, shell_comp, shell_comps, cid, comp_world_box, sec, face, cache, c)) {
                    best_sq = sq;
                    if (best_sq <= eps * eps) return 0;
                }
            }
        }
    }
    return @sqrt(best_sq);
}

/// Verify candidate inscribed ball `B(p, r_cand)` against `shell`'s actual 3D
/// closed hollow component `cid` using exact 3D BVH outer-surface distance plus
/// axial end-mouth verification (100% rotation-invariant, handles stepped ribs,
/// flanges, tapers, bends, and open-ended short ducts).
noinline fn verifyHollowWitness(
    alloc: std.mem.Allocator,
    shell: Shape,
    shell_comps: Components,
    cid: u32,
    comp: Component,
    sec: HollowSection,
    p: V,
    r_cand: f64,
    c: *t.Control,
) !f64 {
    const q = p - sec.orig;
    const tz = dot(q, sec.sweep);
    const step = coordStep(p);
    const d_ax_box = @min(tz - sec.t_lo, sec.t_hi - tz);
    if (d_ax_box <= eps) return 0;

    const comp_world_box = shell.m.bounds(comp.bounds);
    var shell_comp = shell;
    shell_comp.only_comp = cid;
    shell_comp.only_comp_box = comp_world_box;

    var cache: SliceCache = .{};
    defer cache.deinit(alloc);

    var d0: f64 = 0;
    if (@abs(tz) <= step) {
        const p2 = [2]f64{ dot(q, sec.u), dot(q, sec.v) };
        const ro = try signedDistAndGradLoop2D(p2, sec.outer, sec.outer_ccw, c);
        if (ro.sd <= eps) return 0;
        const in_inner = try pointInLoop2DBudget(p2, sec.inner, c);
        if (in_inner != .on_edge) {
            const pr = try ray(shell_comp, p, c);
            if (in_inner == .inside) {
                if (pr.inside or pr.grazed) return 0;
            } else {
                if (!pr.inside and !pr.grazed) return 0;
            }
        }
        d0 = ro.sd;
    } else {
        d0 = try evalSliceFillAtPoint(alloc, shell, shell_comps, cid, comp_world_box, sec, p, tz, &cache, c);
        if (d0 <= eps) return 0;
    }

    var r_max = @min(r_cand, @min(d0, d_ax_box));
    if (r_max <= eps) return 0;

    // Exact 3D distance to every outer-surface triangle of `cid` via BVH sphere query:
    // clamps stepped external ribs, shoulders, flanges, and tapered walls exactly in 3D.
    r_max = try outerSurfaceDistance3D(alloc, shell, shell_comp, shell_comps, cid, comp_world_box, sec, p, r_max, &cache, c);
    if (r_max <= eps) return 0;

    // Also verify axial poles `p ± r_max * sweep` lie inside `cid`'s filled volume
    // (guards open hollow pipe mouths where no cap triangles span the interior hole).
    for ([2]V{ sec.sweep, -sec.sweep }) |dir| {
        const sign_d: f64 = if (dot(dir, sec.sweep) > 0) 1.0 else -1.0;
        const r_pole = @max(0.0, r_max - step * 4.0);
        const d_pole = if (r_pole > step)
            try evalSliceFillAtPoint(alloc, shell, shell_comps, cid, comp_world_box, sec, p + scale(dir, r_pole), tz + sign_d * r_pole, &cache, c)
        else
            d0;
        if (d_pole <= eps) {
            var lo: f64 = 0;
            var hi: f64 = r_max;
            for (0..8) |_| {
                try c.tick();
                const mid = 0.5 * (lo + hi);
                const dm = try evalSliceFillAtPoint(alloc, shell, shell_comps, cid, comp_world_box, sec, p + scale(dir, mid), tz + sign_d * mid, &cache, c);
                if (dm > eps) lo = mid else hi = mid;
            }
            r_max = @min(r_max, hi);
        }
        if (r_max <= eps) return 0;
    }
    return r_max;
}

/// Collect rotation-invariant candidate seeds from one hollow section (centerline
/// sweep across `comp_ov` plus medial-axis lobe midpoints) to prevent non-convex
/// multi-lobe profiles from getting trapped in narrow connecting throats.
fn collectSectionSeeds(
    sec: HollowSection,
    other: HollowSection,
    comp_ov: Box,
    out: *[20]V,
    c: *t.Control,
) !usize {
    var n: usize = 0;
    const c_self = sec.lift(sec.center2);
    const c_oth = other.lift(other.center2);
    const d_s = sec.sweep;
    const d_o = other.sweep;
    const b_dot = dot(d_s, d_o);
    const denom = 1.0 - b_dot * b_dot;

    // 1. Centerline sweep of `sec` clipped to `comp_ov` (7 evenly spaced points).
    var s_lo = sec.t_lo;
    var s_hi = sec.t_hi;
    var ok = true;
    const cs: [3]f64 = c_self;
    const ds: [3]f64 = d_s;
    const blo: [3]f64 = comp_ov.lo;
    const bhi: [3]f64 = comp_ov.hi;
    inline for (0..3) |k| {
        if (@abs(ds[k]) <= 1e-12) {
            if (cs[k] < blo[k] - eps or cs[k] > bhi[k] + eps) ok = false;
        } else {
            const t0 = (blo[k] - cs[k]) / ds[k];
            const t1 = (bhi[k] - cs[k]) / ds[k];
            s_lo = @max(s_lo, @min(t0, t1));
            s_hi = @min(s_hi, @max(t0, t1));
        }
    }
    if (ok and s_hi >= s_lo) {
        const span = s_hi - s_lo;
        for (0..7) |k| {
            if (n >= out.len) break;
            const frac = (@as(f64, @floatFromInt(k)) + 0.5) / 7.0;
            out[n] = c_self + scale(d_s, s_lo + span * frac);
            n += 1;
        }
    }

    // 2. Medial-axis chord midpoints from up to 12 edges of `sec.outer` (hits every lobe).
    const m = sec.outer.len;
    const step_e = @max(@as(usize, 1), (m + 11) / 12);
    const rstep = coordStep(sec.orig);
    var ei: usize = 0;
    while (ei < m and n < out.len) : (ei += step_e) {
        try c.tick();
        const p0 = sec.outer[ei];
        const p1 = sec.outer[(ei + 1) % m];
        const dx = p1[0] - p0[0];
        const dy = p1[1] - p0[1];
        const l = @sqrt(dx * dx + dy * dy);
        if (l <= 1e-12) continue;
        const n_in: [2]f64 = if (sec.outer_ccw) .{ -dy / l, dx / l } else .{ dy / l, -dx / l };
        const mid2 = [2]f64{ 0.5 * (p0[0] + p1[0]), 0.5 * (p0[1] + p1[1]) };
        const hit_d = try rayLoop2DBudget(mid2, n_in, sec.outer, rstep, c);
        if (!std.math.isFinite(hit_d) or hit_d <= rstep) continue;
        const lobe2 = [2]f64{ mid2[0] + 0.5 * hit_d * n_in[0], mid2[1] + 0.5 * hit_d * n_in[1] };
        if ((try pointInLoop2DBudget(lobe2, sec.outer, c)) != .inside) continue;
        const lobe3 = sec.lift(lobe2);
        var s_proj: f64 = 0;
        if (denom > 1e-12) {
            const w0 = lobe3 - c_oth;
            s_proj = (b_dot * dot(d_o, w0) - dot(d_s, w0)) / denom;
        } else {
            s_proj = dot(c_oth - lobe3, d_s);
        }
        s_proj = @min(sec.t_hi, @max(sec.t_lo, s_proj));
        out[n] = lobe3 + scale(d_s, s_proj);
        n += 1;
    }
    return n;
}

/// Measure outer-envelope penetration depth for two actively wall-crossing closed
/// hollow components (e.g. two crossing or side-by-side overlapping pipes/ducts).
/// Rotation-invariant, order-symmetric `(A, B) == (B, A)`, and excludes pipes
/// sitting inside a sleeve without breaking through the sleeve's outer wall.
noinline fn measureHollowVsHollow(
    alloc: std.mem.Allocator,
    a: Shape,
    a_comps: Components,
    cid_a: u32,
    ca: Component,
    fa: ComponentFrame,
    b: Shape,
    b_comps: Components,
    cid_b: u32,
    cb: Component,
    fb: ComponentFrame,
    comp_ov: Box,
    hit_box: Box,
    pair_witness: CrossWitness,
    comp_cap: f64,
    current_best: f64,
    c: *t.Control,
) !f64 {
    const ov_center = comp_ov.center();
    const local_hit = Box{ .lo = @max(hit_box.lo, comp_ov.lo), .hi = @min(hit_box.hi, comp_ov.hi) };
    const has_local_hit = local_hit.lo[0] <= local_hit.hi[0] and local_hit.lo[1] <= local_hit.hi[1] and local_hit.lo[2] <= local_hit.hi[2];
    const ref = pair_witness.mean() orelse (if (has_local_hit) local_hit.center() else ov_center);

    const sec_a = (try extractHollowSection(alloc, a, a_comps, cid_a, ca, fa, ref, c)) orelse return 0;
    defer sec_a.deinit(alloc);
    const sec_b = (try extractHollowSection(alloc, b, b_comps, cid_b, cb, fb, ref, c)) orelse return 0;
    defer sec_b.deinit(alloc);

    // Exclude pipe-in-sleeve containment (including tapered/inclined inner pipes
    // staying inside the sleeve's actual 3D outer surface).
    if (!(try extendsOutsideActual3D(alloc, a, a_comps, cid_a, ca, sec_a, b, b_comps, cid_b, cb, pair_witness, c))) return 0;
    if (!(try extendsOutsideActual3D(alloc, b, b_comps, cid_b, cb, sec_b, a, a_comps, cid_a, ca, pair_witness, c))) return 0;

    // Build rotation-invariant, (A, B)-symmetric seed points from both axes and lobes.
    const c_a = sec_a.lift(sec_a.center2);
    const c_b = sec_b.lift(sec_b.center2);
    const d_a = sec_a.sweep;
    const d_b = sec_b.sweep;
    const b_dot = dot(d_a, d_b);
    const denom = 1.0 - b_dot * b_dot;
    var q_a: V = undefined;
    var q_b: V = undefined;
    if (denom > 1e-12) {
        const w0 = c_a - c_b;
        const d_val = dot(d_a, w0);
        const e_val = dot(d_b, w0);
        const s_cl = @min(sec_a.t_hi, @max(sec_a.t_lo, (b_dot * e_val - d_val) / denom));
        const t_cl = @min(sec_b.t_hi, @max(sec_b.t_lo, (e_val - b_dot * d_val) / denom));
        q_a = c_a + scale(d_a, s_cl);
        q_b = c_b + scale(d_b, t_cl);
    } else {
        const s_cl = @min(sec_a.t_hi, @max(sec_a.t_lo, dot(ref - c_a, d_a)));
        const t_cl = @min(sec_b.t_hi, @max(sec_b.t_lo, dot(ref - c_b, d_b)));
        q_a = c_a + scale(d_a, s_cl);
        q_b = c_b + scale(d_b, t_cl);
    }

    const evalPair = struct {
        fn run(p: V, sa: HollowSection, sb: HollowSection, ctrl: *t.Control) !struct { val: f64, grad: V } {
            const ea = try sa.eval(p, ctrl);
            const eb = try sb.eval(p, ctrl);
            if (ea.sd < eb.sd - 1e-12) return .{ .val = ea.sd, .grad = ea.grad };
            if (eb.sd < ea.sd - 1e-12) return .{ .val = eb.sd, .grad = eb.grad };
            return .{ .val = @min(ea.sd, eb.sd), .grad = unit(ea.grad + eb.grad) };
        }
    }.run;

    var seeds_a: [20]V = undefined;
    const na = try collectSectionSeeds(sec_a, sec_b, comp_ov, &seeds_a, c);
    var seeds_b: [20]V = undefined;
    const nb = try collectSectionSeeds(sec_b, sec_a, comp_ov, &seeds_b, c);

    // Pick top 3 distinct seeds from A's set and top 3 from B's set (exact (A, B) symmetry).
    const pickTop = struct {
        fn run(cands: []const V, sa: HollowSection, sb: HollowSection, dest: *[3]V, ctrl: *t.Control) !usize {
            var vals: [3]f64 = .{ -t.inf, -t.inf, -t.inf };
            var n_out: usize = 0;
            for (cands) |pt| {
                const ev = try evalPair(pt, sa, sb, ctrl);
                var dup_i: ?usize = null;
                for (0..n_out) |k| {
                    const diff = pt - dest[k];
                    if (dot(diff, diff) <= 1e-8) {
                        dup_i = k;
                        break;
                    }
                }
                if (dup_i) |k| {
                    if (ev.val > vals[k]) {
                        vals[k] = ev.val;
                        dest[k] = pt;
                    }
                    continue;
                }
                if (n_out < 3) {
                    dest[n_out] = pt;
                    vals[n_out] = ev.val;
                    n_out += 1;
                } else {
                    var min_k: usize = 0;
                    if (vals[1] < vals[min_k]) min_k = 1;
                    if (vals[2] < vals[min_k]) min_k = 2;
                    if (ev.val > vals[min_k]) {
                        vals[min_k] = ev.val;
                        dest[min_k] = pt;
                    }
                }
            }
            return n_out;
        }
    }.run;

    var run_seeds: [10]V = undefined;
    run_seeds[0] = ref;
    run_seeds[1] = scale(q_a + q_b, 0.5);
    run_seeds[2] = q_a;
    run_seeds[3] = q_b;
    var n_run: usize = 4;
    var top_a: [3]V = undefined;
    const n_ta = try pickTop(seeds_a[0..na], sec_a, sec_b, &top_a, c);
    for (top_a[0..n_ta]) |pt| {
        run_seeds[n_run] = pt;
        n_run += 1;
    }
    var top_b: [3]V = undefined;
    const n_tb = try pickTop(seeds_b[0..nb], sec_a, sec_b, &top_b, c);
    for (top_b[0..n_tb]) |pt| {
        run_seeds[n_run] = pt;
        n_run += 1;
    }

    const axis_gap = @sqrt(dot(q_b - q_a, q_b - q_a));
    const char_len = @max(axis_gap, @min(comp_cap, @max(@sqrt(sec_a.outer_area), @sqrt(sec_b.outer_area))));
    const init_step = @min(comp_cap, @max(1e-4, 0.25 * char_len));

    const Cand = struct { val: f64, p: V };
    var cands: [10]Cand = undefined;
    var n_cands: usize = 0;

    for (run_seeds[0..n_run]) |seed| {
        var cur_p = seed;
        var cur = try evalPair(cur_p, sec_a, sec_b, c);
        var loc_best_val = cur.val;
        var loc_best_p = cur_p;
        var step = init_step;
        var prev_g: V = @splat(0);

        // Phase 1: adaptive ridge-following subgradient ascent.
        for (0..64) |_| {
            try c.tick();
            if (dot(cur.grad, cur.grad) <= 1e-18) break;
            const cand1 = cur_p + scale(cur.grad, step);
            const ev1 = try evalPair(cand1, sec_a, sec_b, c);
            if (ev1.val > cur.val + 1e-13) {
                prev_g = cur.grad;
                cur_p = cand1;
                cur = ev1;
                if (cur.val > loc_best_val) {
                    loc_best_val = cur.val;
                    loc_best_p = cur_p;
                }
                step = @min(step * 1.2, comp_cap);
                continue;
            }
            if (dot(prev_g, prev_g) > 0.5) {
                const avg = unit(cur.grad + prev_g);
                if (dot(avg, avg) > 0.5) {
                    const cand2 = cur_p + scale(avg, step);
                    const ev2 = try evalPair(cand2, sec_a, sec_b, c);
                    if (ev2.val > cur.val + 1e-13) {
                        prev_g = avg;
                        cur_p = cand2;
                        cur = ev2;
                        if (cur.val > loc_best_val) {
                            loc_best_val = cur.val;
                            loc_best_p = cur_p;
                        }
                        continue;
                    }
                }
            }
            prev_g = cur.grad;
            step *= 0.5;
            if (step < 1e-11) break;
        }

        // Phase 2: geometric-step subgradient refinement (climbs 3+ face ridges).
        var p_sub = loc_best_p;
        var gstep = @min(comp_cap, @max(1e-4, 0.2 * init_step));
        for (0..64) |_| {
            try c.tick();
            const ev = try evalPair(p_sub, sec_a, sec_b, c);
            if (ev.val > loc_best_val) {
                loc_best_val = ev.val;
                loc_best_p = p_sub;
            }
            if (dot(ev.grad, ev.grad) <= 1e-18) break;
            p_sub += scale(ev.grad, gstep);
            gstep *= 0.88;
        }

        if (2.0 * loc_best_val > current_best + eps) {
            var dup = false;
            for (cands[0..n_cands]) |*prev| {
                const diff = loc_best_p - prev.p;
                if (dot(diff, diff) <= 1e-10) {
                    if (loc_best_val > prev.val) {
                        prev.val = loc_best_val;
                        prev.p = loc_best_p;
                    }
                    dup = true;
                    break;
                }
            }
            if (!dup and n_cands < cands.len) {
                cands[n_cands] = .{ .val = loc_best_val, .p = loc_best_p };
                n_cands += 1;
            }
        }
    }

    if (n_cands == 0) return 0;

    // Sort competing 2D candidates by descending provisional depth so a distant
    // tie-broken ridge point that fails 3D verification never discards a valid local witness.
    for (1..n_cands) |i| {
        const key = cands[i];
        var j = i;
        while (j > 0 and cands[j - 1].val < key.val) : (j -= 1) {
            cands[j] = cands[j - 1];
        }
        cands[j] = key;
    }

    var verified_best = current_best;
    for (cands[0..n_cands]) |cand| {
        if (2.0 * cand.val <= verified_best + eps) break;
        const r_cand = @min(cand.val, 0.5 * comp_cap);
        const r_a = try verifyHollowWitness(alloc, a, a_comps, cid_a, ca, sec_a, cand.p, r_cand, c);
        if (2.0 * r_a <= verified_best + eps) continue;
        const r_b = try verifyHollowWitness(alloc, b, b_comps, cid_b, cb, sec_b, cand.p, @min(r_cand, r_a), c);
        const d = @min(2.0 * @min(r_a, r_b), comp_cap);
        if (d > verified_best + eps) verified_best = d;
    }
    return if (verified_best > current_best + eps) verified_best else 0;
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

    const has_splits = s.tree != null and s.tree.?.has_dups;
    var seen_tris: std.AutoHashMapUnmanaged(u32, void) = .{};
    defer seen_tris.deinit(alloc);
    const query_loc: ?Box = if (s.inv_m) |im| im.bounds(query) else null;
    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const i = stack[sp];
        try c.tick();
        if (s.bounds(i).distance(query) > 0) continue;
        if (query_loc) |ql| if (s.local(i).distance(ql) > 0) continue;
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
            if (has_splits) {
                const tgop = try seen_tris.getOrPut(alloc, ti);
                if (tgop.found_existing) continue;
            }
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
    const query_loc: ?Box = if (s.inv_m) |im| im.bounds(query) else null;
    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const i = stack[sp];
        try c.tick();
        if (s.bounds(i).distance(query) > 0) continue;
        if (query_loc) |ql| if (s.local(i).distance(ql) > 0) continue;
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

    const has_splits = s.tree != null and s.tree.?.has_dups;
    var seen_tris: std.AutoHashMapUnmanaged(u32, void) = .{};
    defer seen_tris.deinit(alloc);
    const query_loc: ?Box = if (s.inv_m) |im| im.bounds(query) else null;
    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0) {
        sp -= 1;
        const i = stack[sp];
        try c.tick();
        if (s.bounds(i).distance(query) > 0) continue;
        if (query_loc) |ql| if (s.local(i).distance(ql) > 0) continue;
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
            if (has_splits) {
                const tgop = try seen_tris.getOrPut(alloc, ti);
                if (tgop.found_existing) continue;
            }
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

fn closestPointOnTri128(p128: [3]f128, face: Tri) [3]f128 {
    const p64: V = .{ @floatCast(p128[0]), @floatCast(p128[1]), @floatCast(p128[2]) };
    const fp = facePlane128(face, p64);
    if (fp.ok) {
        const sd = p128[0] * fp.n[0] + p128[1] * fp.n[1] + p128[2] * fp.n[2] - fp.d;
        const q = [3]f128{ p128[0] - fp.n[0] * sd, p128[1] - fp.n[1] * sd, p128[2] - fp.n[2] * sd };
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
        if (inside) return q;
    }
    var best_sq: f128 = 1e300;
    var best_q = [3]f128{ @as(f128, face[0][0]), @as(f128, face[0][1]), @as(f128, face[0][2]) };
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
        const q = [3]f128{ a[0] + ab[0] * frac, a[1] + ab[1] * frac, a[2] + ab[2] * frac };
        const dx = p128[0] - q[0];
        const dy = p128[1] - q[1];
        const dz = p128[2] - q[2];
        const sq = dx * dx + dy * dy + dz * dz;
        if (sq < best_sq) {
            best_sq = sq;
            best_q = q;
        }
    }
    return best_q;
}

fn exactPointTriDist128(p128: [3]f128, face: Tri) f128 {
    const q = closestPointOnTri128(p128, face);
    const dx = p128[0] - q[0];
    const dy = p128[1] - q[1];
    const dz = p128[2] - q[2];
    return sqrt128(dx * dx + dy * dy + dz * dz);
}

/// Exact f128 surface distance from a high-precision witness `p128` to all
/// closed boundary faces of `s`, preventing both false negatives and false
/// positives when `p128` sits near an exact tolerance threshold at large
/// coordinates. Uses conservative padded bounds and falls back to an unpruned
/// pass if pruning eliminates all candidates.
noinline fn surfaceDistanceExact128(s: Shape, p128: [3]f128, approx_dist: f64, c: *t.Control) !f64 {
    const Node = struct { id: u32, dist: f64 };
    const p64: V = .{ @floatCast(p128[0]), @floatCast(p128[1]), @floatCast(p128[2]) };
    const coord_pad = @max(1e-9, 1e-11 * @reduce(.Max, @abs(p64)));
    const pt = Box{ .lo = p64 - @as(V, @splat(coord_pad)), .hi = p64 + @as(V, @splat(coord_pad)) };
    const pt_loc: ?Box = if (s.inv_m) |im| invLocalPointBox(s.treeTransform(), im, p64) else null;
    const loc_scale_sq: f64 = if (s.inv_m) |im| minSingularScaleSq(s.treeTransform(), im) else 0.0;
    const nodeDist = struct {
        inline fn run(sh: Shape, idx: u32, wpt: Box, lpt: ?Box, lss: f64) f64 {
            var d = sh.bounds(idx).distance(wpt);
            if (lpt) |lp| d = @max(d, sh.local(idx).distance(lp) * lss);
            return d;
        }
    }.run;
    const pad = @max(coord_pad, @max(1e-7, approx_dist * 1e-6));
    var best128: f128 = 1e300;
    var found = false;
    var pass: usize = 0;
    while (pass < 2 and !found) : (pass += 1) {
        const use_pruning = pass == 0;
        var bound: f64 = if (use_pruning) approx_dist + pad else t.inf;
        var bound_sq: f64 = if (use_pruning) bound * bound else t.inf;
        var stack: [65]Node = undefined;
        stack[0] = .{ .id = 0, .dist = if (use_pruning) nodeDist(s, 0, pt, pt_loc, loc_scale_sq) else 0 };
        var sp: usize = 1;
        while (sp > 0) {
            sp -= 1;
            const entry = stack[sp];
            if (entry.dist > bound_sq) continue;
            try c.tick();
            const i = entry.id;
            const n = s.count(i);
            if (n == 0) {
                const tr = s.tree orelse continue;
                const first = tr.nodes[i].first;
                const d0 = if (use_pruning) nodeDist(s, first, pt, pt_loc, loc_scale_sq) else 0;
                const d1 = if (use_pruning) nodeDist(s, first + 1, pt, pt_loc, loc_scale_sq) else 0;
                if (d0 <= d1) {
                    if (d1 <= bound_sq) {
                        stack[sp] = .{ .id = first + 1, .dist = d1 };
                        sp += 1;
                    }
                    if (d0 <= bound_sq) {
                        stack[sp] = .{ .id = first, .dist = d0 };
                        sp += 1;
                    }
                } else {
                    if (d0 <= bound_sq) {
                        stack[sp] = .{ .id = first, .dist = d0 };
                        sp += 1;
                    }
                    if (d1 <= bound_sq) {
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
                if (use_pruning and Box.triangle(face).distance(pt) > bound_sq) continue;
                const d128 = exactPointTriDist128(p128, face);
                if (d128 < best128) {
                    best128 = d128;
                    found = true;
                    if (use_pruning) {
                        const b64: f64 = @floatCast(best128);
                        bound = b64 + @max(coord_pad, @max(1e-7, b64 * 1e-6));
                        bound_sq = bound * bound;
                    }
                }
            }
        }
    }
    return if (found) @floatCast(best128) else approx_dist;
}

/// Exact convex level-set feasibility certificate in f128:
/// Clips `tr` against all valid linear plane half-spaces `(p · n_i - d_i >= r)`
/// to obtain the exact convex polygon P(r), then checks whether EVERY finite
/// boundary constraint `con.face` achieves distance `>= r` at some vertex of P(r).
/// By convexity of `p -> dist(p, con.face)`, returning `false` mathematically
/// certifies `max_{p in tr} depth(p) < r` — immediately pruning curved ridges
/// (e.g. plane-vs-edge intersections) even 1e-13 below a threshold with 0 pops.
noinline fn canReachDepth(tr: Tri, cons: []const BoundConstraint, target_r: f64) bool {
    const r128: f128 = @as(f128, target_r);
    const slack: f128 = @as(f128, 1e-15) * @max(@as(f128, 1e-12), r128);
    const thresh = r128 - slack;
    if (thresh <= 0) return true;
    var poly_a: [16][3]f128 = undefined;
    var poly_b: [16][3]f128 = undefined;
    var len: usize = 3;
    inline for (0..3) |k| {
        const tk: [3]f64 = tr[k];
        poly_a[k] = .{ @as(f128, tk[0]), @as(f128, tk[1]), @as(f128, tk[2]) };
    }
    for (cons) |con| {
        if (!con.plane_valid) continue;
        // Exact soundness guard: since sd(p) is linear on `tr`, `|sd(p)| >= thresh`
        // is equivalent to `sd(p) >= thresh` on `tr` iff every vertex has `sd > -thresh`.
        var all_pos = true;
        inline for (0..3) |k| {
            const tk: [3]f64 = tr[k];
            const sd = @as(f128, tk[0]) * con.plane_n128[0] + @as(f128, tk[1]) * con.plane_n128[1] + @as(f128, tk[2]) * con.plane_n128[2] - con.plane_d128;
            if (sd <= -thresh) all_pos = false;
        }
        if (!all_pos) continue;

        var out_len: usize = 0;
        var prev = poly_a[len - 1];
        var dp = prev[0] * con.plane_n128[0] + prev[1] * con.plane_n128[1] + prev[2] * con.plane_n128[2] - con.plane_d128 - thresh;
        for (poly_a[0..len]) |cur| {
            const dc = cur[0] * con.plane_n128[0] + cur[1] * con.plane_n128[1] + cur[2] * con.plane_n128[2] - con.plane_d128 - thresh;
            const prev_in = dp >= 0;
            const cur_in = dc >= 0;
            if (prev_in != cur_in) {
                const denom = dp - dc;
                const frac: f128 = if (denom != 0) @min(@as(f128, 1), @max(@as(f128, 0), dp / denom)) else 0.5;
                if (out_len >= poly_b.len) return true;
                poly_b[out_len] = .{
                    prev[0] + (cur[0] - prev[0]) * frac,
                    prev[1] + (cur[1] - prev[1]) * frac,
                    prev[2] + (cur[2] - prev[2]) * frac,
                };
                out_len += 1;
            }
            if (cur_in) {
                if (out_len >= poly_b.len) return true;
                poly_b[out_len] = cur;
                out_len += 1;
            }
            prev = cur;
            dp = dc;
        }
        if (out_len == 0) return false;
        @memcpy(poly_a[0..out_len], poly_b[0..out_len]);
        len = out_len;
    }
    for (cons) |con| {
        var max_d: f128 = 0;
        for (poly_a[0..len]) |v| {
            const d128 = exactPointTriDist128(v, con.face);
            if (d128 > max_d) max_d = d128;
        }
        if (max_d < r128 - slack) return false;
    }
    return true;
}

const SupportPlane128 = struct { n: [3]f128, d: f128 };

/// Exact 3-variable f128 LP over `tr` maximizing min_i (p · n_i - d_i) for
/// tangent support planes (used by SLP to converge quadratically on curved
/// edge/vertex ridges like plane-vs-edge intersections).
noinline fn solveSupportLP128(tr: Tri, planes: []const SupportPlane128) struct { point: V, point128: [3]f128 } {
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
    const p128 = [3]f128{ tie_p_sum[0] * inv, tie_p_sum[1] * inv, tie_p_sum[2] * inv };
    return .{ .point = .{ @floatCast(p128[0]), @floatCast(p128[1]), @floatCast(p128[2]) }, .point128 = p128 };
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
noinline fn solveJensenLP(tr: Tri, cons: []const BoundConstraint) struct { upper: f64, point: V, point128: [3]f128, lam: [3]f64 } {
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
    const p128 = [3]f128{ tie_p_sum[0] * inv, tie_p_sum[1] * inv, tie_p_sum[2] * inv };
    const p: V = .{ @floatCast(p128[0]), @floatCast(p128[1]), @floatCast(p128[2]) };
    const bv64: f64 = @floatCast(best_val);
    return .{ .upper = bv64 + 1e-15 * @max(1.0, bv64), .point = p, .point128 = p128, .lam = lam };
}

fn projectTriToPlane(tr: Tri, plane_pt: V, plane_n: V) Tri {
    return .{
        tr[0] - scale(plane_n, dot(tr[0] - plane_pt, plane_n)),
        tr[1] - scale(plane_n, dot(tr[1] - plane_pt, plane_n)),
        tr[2] - scale(plane_n, dot(tr[2] - plane_pt, plane_n)),
    };
}

/// Guaranteed conservative upper bound on `dist(p, tr)` independent of
/// triangle aspect ratio or normal cancellation. Reconstructs every candidate
/// point directly as a convex combination `u*A + v*B + w*C` (`u,v,w >= 0`,
/// `u + v + w = 1`) of the face vertices so `q` always lies on `tr` up to
/// a few ULPs, then adds a conservative IEEE-754 rounding margin.
noinline fn upperBoundDistToFace(p: V, tr: Tri) f64 {
    const a = tr[0];
    const b = tr[1];
    const c = tr[2];
    const face_mag = @max(@max(@reduce(.Max, @abs(a)), @reduce(.Max, @abs(b))), @reduce(.Max, @abs(c)));
    const p_mag = @reduce(.Max, @abs(p));
    const pad = 64.0 * std.math.floatEps(f64) * @max(@max(face_mag, p_mag), 1.0);

    var best_sq = t.inf;
    // 1. Edges and vertices via direct convex combinations `(1 - t)*v0 + t*v1`.
    inline for (0..3) |i| {
        const v0 = tr[i];
        const v1 = tr[(i + 1) % 3];
        const d = v1 - v0;
        const dd = dot(d, d);
        var frac: f64 = 0.0;
        if (dd > 0 and std.math.isFinite(dd)) {
            const raw = dot(p - v0, d) / dd;
            if (std.math.isFinite(raw)) frac = clamp(raw);
        }
        const q = scale(v0, 1.0 - frac) + scale(v1, frac);
        const diff = q - p;
        const sq = dot(diff, diff);
        if (sq < best_sq) best_sq = sq;
    }
    // 2. Interior projection via 2x2 Gram solve, accepted only inside the simplex
    //    and reconstructed directly as `u*A + v*B + w*C` with `u, v, w >= 0`.
    const e0 = b - a;
    const e1 = c - a;
    const d00 = dot(e0, e0);
    const d01 = dot(e0, e1);
    const d11 = dot(e1, e1);
    const det = d00 * d11 - d01 * d01;
    if (det > 0 and std.math.isFinite(det)) {
        const r = p - a;
        const r0 = dot(r, e0);
        const r1 = dot(r, e1);
        const v = (d11 * r0 - d01 * r1) / det;
        const w = (d00 * r1 - d01 * r0) / det;
        if (std.math.isFinite(v) and std.math.isFinite(w) and v >= 0.0 and w >= 0.0 and v + w <= 1.0) {
            const u = @max(0.0, 1.0 - v - w);
            const q = scale(a, u) + scale(b, v) + scale(c, w);
            const diff = q - p;
            const sq = dot(diff, diff);
            if (sq < best_sq) best_sq = sq;
        }
    }
    return @sqrt(best_sq) + pad;
}

const OpenFaceCache = struct {
    const cap_faces = 8;
    faces: [cap_faces]Tri = undefined,
    tis: [cap_faces]u32 = undefined,
    len: usize = 0,

    fn add(self: *OpenFaceCache, face: Tri, ti: u32) void {
        for (0..self.len) |i| {
            if (self.tis[i] == ti) {
                if (i != 0) {
                    const f = self.faces[i];
                    var k = i;
                    while (k > 0) : (k -= 1) {
                        self.faces[k] = self.faces[k - 1];
                        self.tis[k] = self.tis[k - 1];
                    }
                    self.faces[0] = f;
                    self.tis[0] = ti;
                }
                return;
            }
        }
        const n = @min(self.len, cap_faces - 1);
        var k = n;
        while (k > 0) : (k -= 1) {
            self.faces[k] = self.faces[k - 1];
            self.tis[k] = self.tis[k - 1];
        }
        self.faces[0] = face;
        self.tis[0] = ti;
        if (self.len < cap_faces) self.len += 1;
    }

    inline fn promote(self: *OpenFaceCache, idx: usize) void {
        if (idx == 0) return;
        const f = self.faces[idx];
        const ti = self.tis[idx];
        var k = idx;
        while (k > 0) : (k -= 1) {
            self.faces[k] = self.faces[k - 1];
            self.tis[k] = self.tis[k - 1];
        }
        self.faces[0] = f;
        self.tis[0] = ti;
    }

    fn prunesTri(self: *OpenFaceCache, tr: Tri, limit: f64) bool {
        if (limit <= 0) return false;
        outer: for (0..self.len) |i| {
            const f = self.faces[i];
            inline for (0..3) |k| {
                if (upperBoundDistToFace(tr[k], f) > limit) continue :outer;
            }
            self.promote(i);
            return true;
        }
        return false;
    }

    fn prunesBox(self: *OpenFaceCache, b: Box, limit: f64) bool {
        if (limit <= 0 or self.len == 0) return false;
        const c = b.center();
        const lo: [3]f64 = b.lo;
        const hi: [3]f64 = b.hi;
        // Check MRU face first, then up to 2 more cached faces if center is close.
        const check_n = @min(self.len, 3);
        outer: for (0..check_n) |i| {
            const f = self.faces[i];
            if (upperBoundDistToFace(c, f) > limit) continue;
            inline for (0..8) |ci| {
                const corner: V = .{
                    if ((ci & 1) != 0) hi[0] else lo[0],
                    if ((ci & 2) != 0) hi[1] else lo[1],
                    if ((ci & 4) != 0) hi[2] else lo[2],
                };
                if (upperBoundDistToFace(corner, f) > limit) continue :outer;
            }
            self.promote(i);
            return true;
        }
        return false;
    }

    fn nearestToPoint(self: *const OpenFaceCache, p: V) struct { found: bool, dist: f64, face: Tri, ti: u32 } {
        var best_d = t.inf;
        var best_idx: usize = 0;
        var found = false;
        for (0..self.len) |i| {
            const d = upperBoundDistToFace(p, self.faces[i]);
            if (d < best_d) {
                best_d = d;
                best_idx = i;
                found = true;
            }
        }
        return if (found)
            .{ .found = true, .dist = best_d, .face = self.faces[best_idx], .ti = self.tis[best_idx] }
        else
            .{ .found = false, .dist = t.inf, .face = undefined, .ti = 0 };
    }
};

const CoverPoly = struct {
    verts: [12]V,
    len: u8,
    face: Tri,
    tri_idx: u32,
};

const CoverResult = enum {
    pruned,
    exterior_vertex,
    early_hit,
    unresolved,
};

fn computeSepPlane(f1: Tri, f2: Tri, v_good: V, v_worst: V) ?struct { pt: V, n: V } {
    // 1. Exact shared-edge dihedral bisector plane when f1 and f2 share an edge.
    var shared: [2]V = undefined;
    var shared_cnt: usize = 0;
    var opp1_idx: usize = 0;
    var matched1 = [3]bool{ false, false, false };
    var matched2 = [3]bool{ false, false, false };
    for (0..3) |i| {
        for (0..3) |j| {
            if (matched2[j]) continue;
            const dv = f1[i] - f2[j];
            if (dot(dv, dv) <= 1e-24) {
                if (shared_cnt < 2) shared[shared_cnt] = f1[i];
                shared_cnt += 1;
                matched1[i] = true;
                matched2[j] = true;
                break;
            }
        }
    }
    if (shared_cnt == 2) {
        const edge = shared[1] - shared[0];
        if (dot(edge, edge) > 1e-24) {
            for (0..3) |i| if (!matched1[i]) {
                opp1_idx = i;
                break;
            };
            var opp2_idx: usize = 0;
            for (0..3) |j| if (!matched2[j]) {
                opp2_idx = j;
                break;
            };
            const n1 = normal(f1);
            const n2 = normal(f2);
            if (dot(n1, n1) > 0 and dot(n2, n2) > 0) {
                const candidates = [2]V{ unit(n1 + n2), unit(n1 - n2) };
                for (candidates) |n_avg| {
                    if (dot(n_avg, n_avg) <= 1e-12) continue;
                    var sep_n = unit(cross(edge, n_avg));
                    if (dot(sep_n, sep_n) <= 1e-12) continue;
                    const s1 = dot(f1[opp1_idx] - shared[0], sep_n);
                    const s2 = dot(f2[opp2_idx] - shared[0], sep_n);
                    if (s1 * s2 < 0) {
                        if (dot(v_worst - shared[0], sep_n) < 0) sep_n = -sep_n;
                        if (dot(v_good - shared[0], sep_n) < dot(v_worst - shared[0], sep_n)) {
                            return .{ .pt = shared[0], .n = sep_n };
                        }
                    }
                }
            }
        }
    }
    // 2. General Voronoi bisector: find equal-distance point on [v_good, v_worst]
    //    and orient the plane using the exact distance-squared gradient (q2 - q1).
    const seg = v_worst - v_good;
    const seg_len_sq = dot(seg, seg);
    if (seg_len_sq <= 1e-24) return null;
    var lo: f64 = 0.0;
    var hi: f64 = 1.0;
    inline for (0..4) |_| {
        const mid = 0.5 * (lo + hi);
        const pm = v_good + scale(seg, mid);
        const d1 = closestPoint(pm, f1) - pm;
        const d2 = closestPoint(pm, f2) - pm;
        if (dot(d1, d1) <= dot(d2, d2)) lo = mid else hi = mid;
    }
    const p_sep = v_good + scale(seg, 0.5 * (lo + hi));
    const q1 = closestPoint(p_sep, f1);
    const q2 = closestPoint(p_sep, f2);
    const dq = q2 - q1;
    const dq_sq = dot(dq, dq);
    const seg_dir = scale(seg, 1.0 / @sqrt(seg_len_sq));
    var sep_n = seg_dir;
    if (dq_sq > 1e-24) {
        const vn = scale(dq, 1.0 / @sqrt(dq_sq));
        if (dot(vn, seg_dir) > 0.25) sep_n = vn;
    }
    return .{ .pt = p_sep, .n = sep_n };
}

fn clipCoverPoly(
    poly: CoverPoly,
    sep_pt: V,
    sep_n: V,
    f2: Tri,
    ti2: u32,
    out_neg: *CoverPoly,
    out_pos: *CoverPoly,
    cuts: *[2]V,
    n_cuts: *usize,
) bool {
    const n: usize = poly.len;
    var sd: [12]f64 = undefined;
    var min_sd = t.inf;
    var max_sd = -t.inf;
    for (0..n) |i| {
        sd[i] = dot(poly.verts[i] - sep_pt, sep_n);
        min_sd = @min(min_sd, sd[i]);
        max_sd = @max(max_sd, sd[i]);
    }
    if (!(min_sd < -1e-12 and max_sd > 1e-12)) return false;

    out_neg.len = 0;
    out_neg.face = poly.face;
    out_neg.tri_idx = poly.tri_idx;
    out_pos.len = 0;
    out_pos.face = f2;
    out_pos.tri_idx = ti2;
    n_cuts.* = 0;

    for (0..n) |i| {
        const j = (i + 1) % n;
        const a = poly.verts[i];
        const b = poly.verts[j];
        const da = sd[i];
        const db = sd[j];
        if (da <= 0) {
            if (out_neg.len >= out_neg.verts.len) return false;
            out_neg.verts[out_neg.len] = a;
            out_neg.len += 1;
        }
        if (da >= 0) {
            if (out_pos.len >= out_pos.verts.len) return false;
            out_pos.verts[out_pos.len] = a;
            out_pos.len += 1;
        }
        if ((da < 0 and db > 0) or (da > 0 and db < 0)) {
            // Canonical endpoint ordering so both halves receive the exact same cut point.
            const cut_pt = if (da < 0)
                a + scale(b - a, clamp(da / (da - db)))
            else
                b + scale(a - b, clamp(db / (db - da)));
            if (out_neg.len >= out_neg.verts.len or out_pos.len >= out_pos.verts.len) return false;
            out_neg.verts[out_neg.len] = cut_pt;
            out_neg.len += 1;
            out_pos.verts[out_pos.len] = cut_pt;
            out_pos.len += 1;
            if (n_cuts.* < 2) {
                cuts[n_cuts.*] = cut_pt;
                n_cuts.* += 1;
            }
        }
    }
    return out_neg.len >= 3 and out_pos.len >= 3;
}

/// Exact Kelley cutting-plane + 1-Lipschitz longest-edge branch-and-bound
/// maximization of interior surface distance over an open component's triangles
/// inside `other`'s closed shells. Uses exact multi-face convex polygon cover
/// certificates (`dist(., F)` convexity on convex partitions) and open-sheet
/// BVH + face-cache pruning so curved sheets on curved bodies finish in O(N).
noinline fn maxOpenComponentDepth(
    alloc: std.mem.Allocator,
    s: Shape,
    s_comps: Components,
    comp: Component,
    comp_cid: u32,
    other: Shape,
    ob: Box,
    cap: f64,
    hit_box: *Box,
    c: *t.Control,
    hard_tol: f64,
    stop_on_any_hit: bool,
) !f64 {
    const SubTri = struct {
        tri: Tri,
        root: Tri,
        upper: f64,
        radius: f64,
        fn order(_: void, x: @This(), y: @This()) std.math.Order {
            const ord = std.math.order(y.upper, x.upper);
            if (ord != .eq) return ord;
            return std.math.order(x.radius, y.radius);
        }
    };
    const ob_center = ob.center();
    var best: f64 = 0;
    var face_cache = OpenFaceCache{};

    const exactBand = struct {
        inline fn fromMag(mag: f64, ht: f64) f64 {
            return @max(1e-10, @max(ht * 1e-9, @max(mag, 1.0) * 1e-12));
        }
        inline fn run(w: V, ht: f64) f64 {
            return fromMag(@reduce(.Max, @abs(w)), ht);
        }
        inline fn fromTri(tr: Tri, ht: f64) f64 {
            const m0 = @reduce(.Max, @abs(tr[0]));
            const m1 = @reduce(.Max, @abs(tr[1]));
            const m2 = @reduce(.Max, @abs(tr[2]));
            return fromMag(@max(@max(m0, m1), m2), ht);
        }
        inline fn fromBox(b: Box, ht: f64) f64 {
            return fromMag(@max(@reduce(.Max, @abs(b.lo)), @reduce(.Max, @abs(b.hi))), ht);
        }
    };

    const pruneLimit = struct {
        /// Sound upper limit: any region with `upper + round_pad <= limit`
        /// cannot improve `best` or cross `h_tol`.
        inline fn fromBand(cur_best: f64, h_tol: f64, any_hit: bool, band: f64) f64 {
            if (any_hit) return eps;
            if (h_tol > 0 and cur_best < h_tol) return h_tol - band;
            const mg = if (cur_best > 0) @max(1e-6, cur_best * 1e-5) else eps;
            return cur_best + mg;
        }
        inline fn run(cur_best: f64, h_tol: f64, any_hit: bool, ref_pt: V) f64 {
            return fromBand(cur_best, h_tol, any_hit, exactBand.run(ref_pt, h_tol));
        }
    };

    const coordPad = struct {
        inline fn fromTri(tr: Tri) f64 {
            const m0 = @reduce(.Max, @abs(tr[0]));
            const m1 = @reduce(.Max, @abs(tr[1]));
            const m2 = @reduce(.Max, @abs(tr[2]));
            return 64.0 * std.math.floatEps(f64) * @max(@max(m0, m1), @max(m2, 1.0));
        }
        inline fn fromBox(b: Box) f64 {
            const m = @max(@reduce(.Max, @abs(b.lo)), @reduce(.Max, @abs(b.hi)));
            return 64.0 * std.math.floatEps(f64) * @max(m, 1.0);
        }
    };

    const samplePoint = struct {
        fn run(w: V, w128_opt: ?[3]f128, root_tr: ?Tri, oth: Shape, box_ob: Box, h_tol: f64, best_ptr: *f64, hbox: *Box, cache: *OpenFaceCache, ctrl: *t.Control) !void {
            try ctrl.tick();
            if (!box_ob.contains(Box.point(w))) return;
            const pr = try ray(oth, w, ctrl);
            if (!pr.inside or pr.grazed) return;
            const sd = try surfaceDistanceWithFace(oth, w, ctrl);
            if (sd.face) |f| cache.add(f, sd.tri_idx);
            if (!oth.pointAllowed(pr.allowed_odd, sd.tri_idx)) return;
            var dist = sd.dist;
            if (h_tol > 0 and @abs(dist - h_tol) <= exactBand.run(w, h_tol)) {
                const wa: [3]f64 = w;
                const p0 = w128_opt orelse [3]f128{ @as(f128, wa[0]), @as(f128, wa[1]), @as(f128, wa[2]) };
                const p_exact = if (root_tr) |rt| closestPointOnTri128(p0, rt) else p0;
                dist = try surfaceDistanceExact128(oth, p_exact, dist, ctrl);
            }
            if (dist > eps) {
                best_ptr.* = @max(best_ptr.*, dist);
                hbox.* = hbox.join(Box.point(w));
            }
        }
    }.run;

    // Whole-mesh BVH traversal is only used when this component dominates the
    // mesh (single-component open mesh or >= half of all triangles), avoiding
    // quadratic O(K * N) rescans on multi-component open meshes.
    const use_bvh = s.tree != null and comp.tri_count >= 32 and
        (s_comps.items.len == 1 or @as(usize, comp.tri_count) * 2 >= s.mesh.indices.len / 3);

    // Sample all unique vertices up front (with full per-vertex tick accounting
    // and zero cache-skipping so vertex order never shifts witnesses or depth)
    // whenever not using the large-component BVH path.
    if (!use_bvh or comp.vert_count <= 64) {
        for (s_comps.unique_verts[comp.first_vert..][0..comp.vert_count]) |lv| {
            try samplePoint(s.m.apply(lv), null, null, other, ob, hard_tol, &best, hit_box, &face_cache, c);
            if (stop_on_any_hit and best > eps) return best;
        }
    }

    var pq = std.PriorityQueue(SubTri, void, SubTri.order).initContext({});
    defer pq.deinit(alloc);
    var seed_tris: std.ArrayList(Tri) = .empty;
    defer seed_tris.deinit(alloc);

    const tryConvexMultiFaceBound = struct {
        fn run(
            tr: Tri,
            root_tr: Tri,
            init_face: Tri,
            init_ti: u32,
            oth: Shape,
            box_ob: Box,
            h_tol: f64,
            any_hit: bool,
            best_ptr: *f64,
            hbox: *Box,
            cache: *OpenFaceCache,
            ctrl: *t.Control,
        ) !CoverResult {
            // 4x `coordPad.fromTri` covers up to `max_splits = 16` sequential
            // `clipCoverPoly` edge clips at large world coordinates (e.g. 1e5 m).
            const rpad = 4.0 * coordPad.fromTri(tr);
            const tri_band = exactBand.fromTri(tr, h_tol);
            var polys: [24]CoverPoly = undefined;
            polys[0] = .{
                .verts = undefined,
                .len = 3,
                .face = init_face,
                .tri_idx = init_ti,
            };
            polys[0].verts[0] = tr[0];
            polys[0].verts[1] = tr[1];
            polys[0].verts[2] = tr[2];
            var sp: usize = 1;

            var local_faces: [16]Tri = undefined;
            var local_tis: [16]u32 = undefined;
            local_faces[0] = init_face;
            local_tis[0] = init_ti;
            var n_local: usize = 1;

            var splits_used: usize = 0;
            const max_splits: usize = 16;

            while (sp > 0) {
                sp -= 1;
                const poly = polys[sp];
                try ctrl.tick();
                var safe_lim = pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band) - rpad;
                if (safe_lim <= 0) return .unresolved;

                // Check poly against its assigned face using the aspect-ratio-independent
                // convex-combination upper bound `upperBoundDistToFace`.
                var max_d: f64 = -1;
                var min_d: f64 = t.inf;
                var worst_idx: usize = 0;
                var best_idx: usize = 0;
                for (0..poly.len) |vi| {
                    const d = upperBoundDistToFace(poly.verts[vi], poly.face);
                    if (d > max_d) {
                        max_d = d;
                        worst_idx = vi;
                    }
                    if (d < min_d) {
                        min_d = d;
                        best_idx = vi;
                    }
                }
                if (max_d <= safe_lim) continue;

                // Check if any already-known local face covers the entire polygon.
                var covered_by_known = false;
                for (0..n_local) |fi| {
                    if (local_tis[fi] == poly.tri_idx) continue;
                    var ok = true;
                    for (0..poly.len) |vi| {
                        if (upperBoundDistToFace(poly.verts[vi], local_faces[fi]) > safe_lim) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok) {
                        covered_by_known = true;
                        break;
                    }
                }
                if (covered_by_known) continue;

                if (splits_used >= max_splits or sp + 2 > polys.len) return .unresolved;

                const v_worst = poly.verts[worst_idx];
                var f2: Tri = undefined;
                var ti2: u32 = 0;
                var found_f2 = false;

                // Try local faces and global face cache for `v_worst` before a BVH query.
                var best_f2_d = safe_lim;
                for (0..n_local) |fi| {
                    if (local_tis[fi] == poly.tri_idx) continue;
                    const d = upperBoundDistToFace(v_worst, local_faces[fi]);
                    if (d <= best_f2_d) {
                        best_f2_d = d;
                        f2 = local_faces[fi];
                        ti2 = local_tis[fi];
                        found_f2 = true;
                    }
                }
                if (!found_f2) {
                    for (0..cache.len) |ci| {
                        if (cache.tis[ci] == poly.tri_idx) continue;
                        const d = upperBoundDistToFace(v_worst, cache.faces[ci]);
                        if (d <= best_f2_d) {
                            best_f2_d = d;
                            f2 = cache.faces[ci];
                            ti2 = cache.tis[ci];
                            found_f2 = true;
                        }
                    }
                }
                if (!found_f2) {
                    const sd_w = try surfaceDistanceWithFace(oth, v_worst, ctrl);
                    const fw = sd_w.face orelse return .unresolved;
                    cache.add(fw, sd_w.tri_idx);
                    if (n_local < local_faces.len) {
                        var dup = false;
                        for (0..n_local) |fi| if (local_tis[fi] == sd_w.tri_idx) {
                            dup = true;
                            break;
                        };
                        if (!dup) {
                            local_faces[n_local] = fw;
                            local_tis[n_local] = sd_w.tri_idx;
                            n_local += 1;
                        }
                    }
                    const ub_w = upperBoundDistToFace(v_worst, fw);
                    if (sd_w.dist > safe_lim or ub_w > safe_lim) {
                        // Either v_worst is OUTSIDE other (tr crosses boundary!), OR v_worst is
                        // a genuinely deeper interior witness that raises `best`.
                        if (!box_ob.contains(Box.point(v_worst))) return .exterior_vertex;
                        const pr_w = try ray(oth, v_worst, ctrl);
                        if (!pr_w.inside and !pr_w.grazed) return .exterior_vertex;
                        if (pr_w.grazed or !oth.pointAllowed(pr_w.allowed_odd, sd_w.tri_idx)) return .unresolved;
                        var wdist = sd_w.dist;
                        if (h_tol > 0 and @abs(wdist - h_tol) <= exactBand.run(v_worst, h_tol)) {
                            const wa: [3]f64 = v_worst;
                            const p_exact = closestPointOnTri128(.{ wa[0], wa[1], wa[2] }, root_tr);
                            wdist = try surfaceDistanceExact128(oth, p_exact, wdist, ctrl);
                        }
                        if (wdist > eps) {
                            best_ptr.* = @max(best_ptr.*, wdist);
                            hbox.* = hbox.join(Box.point(v_worst));
                            if (any_hit) return .early_hit;
                        }
                        safe_lim = pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band) - rpad;
                        if (safe_lim <= 0) return .unresolved;
                        if (max_d <= safe_lim) continue;
                        if (ub_w > safe_lim) return .unresolved;
                    }
                    f2 = fw;
                    ti2 = sd_w.tri_idx;
                } else if (n_local < local_faces.len) {
                    var dup = false;
                    for (0..n_local) |fi| if (local_tis[fi] == ti2) {
                        dup = true;
                        break;
                    };
                    if (!dup) {
                        local_faces[n_local] = f2;
                        local_tis[n_local] = ti2;
                        n_local += 1;
                    }
                }

                if (ti2 == poly.tri_idx) return .unresolved;

                // Pick a good vertex on the poly.face side distinct from worst_idx.
                var good_idx = best_idx;
                if (good_idx == worst_idx) {
                    var far_sq: f64 = -1;
                    for (0..poly.len) |vi| {
                        if (vi == worst_idx) continue;
                        const dv = poly.verts[vi] - v_worst;
                        const sq = dot(dv, dv);
                        if (sq > far_sq) {
                            far_sq = sq;
                            good_idx = vi;
                        }
                    }
                }
                const sep = computeSepPlane(poly.face, f2, poly.verts[good_idx], v_worst) orelse return .unresolved;
                var p_neg: CoverPoly = undefined;
                var p_pos: CoverPoly = undefined;
                var cuts: [2]V = undefined;
                var n_cuts: usize = 0;
                if (!clipCoverPoly(poly, sep.pt, sep.n, f2, ti2, &p_neg, &p_pos, &cuts, &n_cuts)) {
                    // Fallback: bisect along segment [v_good, v_worst] if dihedral plane didn't cut poly.
                    const seg_v = v_worst - poly.verts[good_idx];
                    const sl2 = dot(seg_v, seg_v);
                    if (sl2 <= 1e-24) return .unresolved;
                    const mid_pt = scale(poly.verts[good_idx] + v_worst, 0.5);
                    if (!clipCoverPoly(poly, mid_pt, scale(seg_v, 1.0 / @sqrt(sl2)), f2, ti2, &p_neg, &p_pos, &cuts, &n_cuts)) {
                        return .unresolved;
                    }
                }

                // Sample cut vertices ONLY when they could raise `best` past `h_tol`/`best`,
                // immediately hitting crease-ridge maxima on the very first clip.
                for (cuts[0..n_cuts]) |cp| {
                    const d1 = closestPoint(cp, poly.face) - cp;
                    const d2 = closestPoint(cp, f2) - cp;
                    const d_est = @sqrt(@min(dot(d1, d1), dot(d2, d2)));
                    const need_sample = if (any_hit)
                        d_est > eps
                    else if (h_tol > 0 and best_ptr.* < h_tol)
                        d_est >= h_tol - exactBand.run(cp, h_tol)
                    else
                        d_est > best_ptr.* + eps;
                    if (need_sample) {
                        try samplePoint(cp, null, root_tr, oth, box_ob, h_tol, best_ptr, hbox, cache, ctrl);
                        if (any_hit and best_ptr.* > eps) return .early_hit;
                    }
                }

                polys[sp] = p_pos;
                polys[sp + 1] = p_neg;
                sp += 2;
                splits_used += 1;
            }
            return .pruned;
        }
    }.run;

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
        fn run(
            a: std.mem.Allocator,
            q: *std.PriorityQueue(SubTri, void, SubTri.order),
            tr: Tri,
            root_tr: Tri,
            oth: Shape,
            box_ob: Box,
            cap_val: f64,
            h_tol: f64,
            any_hit: bool,
            best_ptr: *f64,
            hbox: *Box,
            cache: *OpenFaceCache,
            seed_buf: *std.ArrayList(Tri),
            ctrl: *t.Control,
            split_budget: u8,
            allow_coplanar_strip: bool,
        ) !void {
            if (any_hit and best_ptr.* > eps) return;
            try ctrl.tick();
            const tb = Box.triangle(tr);
            var tri_cap = cap_val;
            inline for (0..3) |ax| {
                const ax_bound = @min(tb.hi[ax] - box_ob.lo[ax], box_ob.hi[ax] - tb.lo[ax]);
                if (ax_bound <= eps) return;
                tri_cap = @min(tri_cap, ax_bound);
            }
            // 4x `coordPad.fromTri` covers up to `max_splits = 16` sequential
            // `clipCoverPoly` edge clips at large world coordinates (e.g. 1e5 m).
            const rpad = 4.0 * coordPad.fromTri(tr);
            const tri_band = exactBand.fromTri(tr, h_tol);
            const init_lim = pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band);
            if (h_tol > 0 and best_ptr.* < h_tol and tri_cap + tri_band < h_tol) return;
            if (best_ptr.* > 0 and !(h_tol > 0 and best_ptr.* < h_tol and tri_cap >= h_tol)) {
                const tri_mg = @max(1e-6, best_ptr.* * 1e-5);
                if (tri_cap <= best_ptr.* + tri_mg) return;
            }
            // Zero-BVH fast reject against cached closed faces.
            if (init_lim > rpad and cache.prunesTri(tr, init_lim - rpad)) return;

            const t0: [3]f64 = tr[0];
            const t1: [3]f64 = tr[1];
            const t2: [3]f64 = tr[2];
            const center128 = [3]f128{
                (@as(f128, t0[0]) + @as(f128, t1[0]) + @as(f128, t2[0])) / @as(f128, 3.0),
                (@as(f128, t0[1]) + @as(f128, t1[1]) + @as(f128, t2[1])) / @as(f128, 3.0),
                (@as(f128, t0[2]) + @as(f128, t1[2]) + @as(f128, t2[2])) / @as(f128, 3.0),
            };
            const center: V = .{ @floatCast(center128[0]), @floatCast(center128[1]), @floatCast(center128[2]) };
            var radius_sq: f64 = 0;
            inline for (0..3) |k| {
                const dv = tr[k] - center;
                radius_sq = @max(radius_sq, dot(dv, dv));
            }
            const radius = @sqrt(radius_sq);
            const min_radius = if (h_tol > 0 and best_ptr.* < h_tol) @max(1e-15, h_tol * 1e-13) else eps;
            if (radius <= min_radius) return;

            var upper: f64 = @min(radius, tri_cap);
            if (box_ob.contains(Box.point(center))) {
                const pr = try ray(oth, center, ctrl);
                if (pr.grazed) {
                    if (allow_coplanar_strip) {
                        const base_len = seed_buf.items.len;
                        defer seed_buf.shrinkRetainingCapacity(base_len);
                        try pruneOrSplitCoplanar(a, oth, tr, seed_buf, ctrl, 0);
                        for (seed_buf.items[base_len..]) |sub| {
                            try run(a, q, sub, root_tr, oth, box_ob, tri_cap, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget, false);
                            if (any_hit and best_ptr.* > eps) return;
                        }
                        return;
                    }
                } else if (pr.inside) {
                    const sd = try surfaceDistanceWithFace(oth, center, ctrl);
                    if (sd.face) |f| cache.add(f, sd.tri_idx);
                    if (allow_coplanar_strip and sd.dist <= eps * 16) {
                        const base_len = seed_buf.items.len;
                        defer seed_buf.shrinkRetainingCapacity(base_len);
                        try pruneOrSplitCoplanar(a, oth, tr, seed_buf, ctrl, 0);
                        for (seed_buf.items[base_len..]) |sub| {
                            try run(a, q, sub, root_tr, oth, box_ob, tri_cap, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget, false);
                            if (any_hit and best_ptr.* > eps) return;
                        }
                        return;
                    }
                    const allowed = oth.pointAllowed(pr.allowed_odd, sd.tri_idx);
                    if (!allowed) {
                        const hit_face = (try findInteriorBoundaryHit(oth, tr, ctrl)) orelse return;
                        if (split_budget > 0) {
                            const n_f = normal(hit_face);
                            if (dot(n_f, n_f) > 0) {
                                var kids: [3]Tri = undefined;
                                var cuts: [2]V = undefined;
                                const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                                if (n_kids > 0) {
                                    for (cuts) |cp| {
                                        try samplePoint(cp, null, root_tr, oth, box_ob, h_tol, best_ptr, hbox, cache, ctrl);
                                        if (any_hit and best_ptr.* > eps) return;
                                    }
                                    for (kids[0..n_kids]) |kid| {
                                        try run(a, q, kid, root_tr, oth, box_ob, cap_val, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget - 1, allow_coplanar_strip);
                                        if (any_hit and best_ptr.* > eps) return;
                                    }
                                    return;
                                }
                            }
                        }
                        upper = @min(radius, sd.dist + radius);
                    } else {
                        var cdist = sd.dist;
                        if (h_tol > 0 and @abs(cdist - h_tol) <= exactBand.run(center, h_tol)) {
                            const c_exact = closestPointOnTri128(center128, root_tr);
                            cdist = try surfaceDistanceExact128(oth, c_exact, cdist, ctrl);
                        }
                        if (cdist > eps) {
                            best_ptr.* = @max(best_ptr.*, cdist);
                            hbox.* = hbox.join(Box.point(center));
                            if (any_hit) return;
                        }
                        const sd_ub = if (sd.face) |f| upperBoundDistToFace(center, f) else sd.dist;
                        upper = @min(sd_ub + radius, tri_cap);
                        if (sd.face) |face| {
                            // 1. Fast 0-BVH single-face convex upper bound first (aspect-ratio-independent).
                            var single_max: f64 = 0;
                            inline for (0..3) |k| {
                                single_max = @max(single_max, upperBoundDistToFace(tr[k], face));
                            }
                            upper = @min(upper, single_max);
                            const cur_lim = pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band);
                            if (upper <= cur_lim) return;

                            // 2. Exact multi-face convex polygon cover certificate:
                            //    partitions `tr` across curved facet seams in O(facets)
                            //    instead of bisecting seams down to tolerance scale.
                            switch (try tryConvexMultiFaceBound(tr, root_tr, face, sd.tri_idx, oth, box_ob, h_tol, any_hit, best_ptr, hbox, cache, ctrl)) {
                                .pruned, .early_hit => return,
                                .exterior_vertex => {
                                    // `tr` strictly crosses `other`'s boundary while `center` is inside:
                                    // clip along the crossing boundary plane BEFORE Kelley LP / coplanar checks!
                                    if (split_budget > 0) {
                                        if (try findInteriorBoundaryHit(oth, tr, ctrl)) |hit_face| {
                                            const n_f = normal(hit_face);
                                            if (dot(n_f, n_f) > 0) {
                                                var kids: [3]Tri = undefined;
                                                var cuts: [2]V = undefined;
                                                const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                                                if (n_kids > 0) {
                                                    for (cuts) |cp| {
                                                        try samplePoint(cp, null, root_tr, oth, box_ob, h_tol, best_ptr, hbox, cache, ctrl);
                                                        if (any_hit and best_ptr.* > eps) return;
                                                    }
                                                    for (kids[0..n_kids]) |kid| {
                                                        try run(a, q, kid, root_tr, oth, box_ob, tri_cap, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget - 1, allow_coplanar_strip);
                                                        if (any_hit and best_ptr.* > eps) return;
                                                    }
                                                    return;
                                                }
                                            }
                                        }
                                    }
                                },
                                .unresolved => {},
                            }

                            const post_cover_lim = pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band);
                            if (upper + rpad <= post_cover_lim) return;
                            const tol_pre = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                            const mg_pre = if (any_hit) eps else if (tol_pre) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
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
                                            cache.add(fk, sdk.tri_idx);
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
                                    if (upper + rpad <= pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band)) return;
                                    const tol_u = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                                    const mg = if (any_hit) eps else if (tol_u) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
                                    if (!tol_u and upper <= best_ptr.* + mg) break;
                                    if (!box_ob.contains(Box.point(lp.point))) break;
                                    const lpr = try ray(oth, lp.point, ctrl);
                                    if (!lpr.inside or lpr.grazed) break;
                                    const lsd = try surfaceDistanceWithFace(oth, lp.point, ctrl);
                                    if (lsd.face) |lfk| cache.add(lfk, lsd.tri_idx);
                                    if (oth.pointAllowed(lpr.allowed_odd, lsd.tri_idx)) {
                                        var ldist = lsd.dist;
                                        if (h_tol > 0 and @abs(ldist - h_tol) <= exactBand.run(lp.point, h_tol)) {
                                            const lp_exact = closestPointOnTri128(lp.point128, root_tr);
                                            ldist = try surfaceDistanceExact128(oth, lp_exact, ldist, ctrl);
                                        }
                                        if (ldist > eps) {
                                            best_ptr.* = @max(best_ptr.*, ldist);
                                            hbox.* = hbox.join(Box.point(lp.point));
                                            if (any_hit) return;
                                        }
                                    }
                                    if (upper + rpad <= pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band)) return;
                                    const tol_after = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                                    const mg_after = if (any_hit) eps else if (tol_after) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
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
                                const mg_post = if (any_hit) eps else if (tol_post) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
                                if (upper > best_ptr.* + mg_post and split_budget > 0) {
                                    if (try findInteriorBoundaryHit(oth, tr, ctrl)) |hit_face| {
                                        const n_f = normal(hit_face);
                                        if (dot(n_f, n_f) > 0) {
                                            var kids: [3]Tri = undefined;
                                            var cuts: [2]V = undefined;
                                            const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                                            if (n_kids > 0) {
                                                for (cuts) |cp| {
                                                    try samplePoint(cp, null, root_tr, oth, box_ob, h_tol, best_ptr, hbox, cache, ctrl);
                                                    if (any_hit and best_ptr.* > eps) return;
                                                }
                                                for (kids[0..n_kids]) |kid| {
                                                    try run(a, q, kid, root_tr, oth, box_ob, cap_val, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget - 1, allow_coplanar_strip);
                                                    if (any_hit and best_ptr.* > eps) return;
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
                                const mg_slp = if (any_hit) eps else if (tol_slp) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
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
                                            const slp_res = solveSupportLP128(tr, sup[0..ns]);
                                            const p_next = slp_res.point;
                                            const step = p_next - p_cur;
                                            if (box_ob.contains(Box.point(p_next))) {
                                                const spr = try ray(oth, p_next, ctrl);
                                                if (spr.inside and !spr.grazed) {
                                                    const ssd = try surfaceDistanceWithFace(oth, p_next, ctrl);
                                                    if (ssd.face) |sfk| cache.add(sfk, ssd.tri_idx);
                                                    if (oth.pointAllowed(spr.allowed_odd, ssd.tri_idx)) {
                                                        var sdist = ssd.dist;
                                                        if (h_tol > 0 and @abs(sdist - h_tol) <= exactBand.run(p_next, h_tol)) {
                                                            const sp_exact = closestPointOnTri128(slp_res.point128, root_tr);
                                                            sdist = try surfaceDistanceExact128(oth, sp_exact, sdist, ctrl);
                                                        }
                                                        if (sdist > eps) {
                                                            best_ptr.* = @max(best_ptr.*, sdist);
                                                            hbox.* = hbox.join(Box.point(p_next));
                                                            if (any_hit) return;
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
                                // Exact convex level-set feasibility certificate: prune curved
                                // ridges immediately when no vertex of P(target) satisfies all faces.
                                if (nf >= 2) {
                                    const tol_cert = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                                    if (tol_cert) {
                                        if (!canReachDepth(tr, cons[0..nf], h_tol)) return;
                                    } else {
                                        const mg_cert = if (any_hit) eps else @max(1e-6, best_ptr.* * 1e-5);
                                        if (upper > best_ptr.* + mg_cert and !canReachDepth(tr, cons[0..nf], best_ptr.* + mg_cert)) return;
                                    }
                                }
                            }
                        }
                    }
                } else {
                    const hit_face = (try findInteriorBoundaryHit(oth, tr, ctrl)) orelse return;
                    if (split_budget > 0) {
                        const n_f = normal(hit_face);
                        if (dot(n_f, n_f) > 0) {
                            var kids: [3]Tri = undefined;
                            var cuts: [2]V = undefined;
                            const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                            if (n_kids > 0) {
                                for (cuts) |cp| {
                                    try samplePoint(cp, null, root_tr, oth, box_ob, h_tol, best_ptr, hbox, cache, ctrl);
                                    if (any_hit and best_ptr.* > eps) return;
                                }
                                for (kids[0..n_kids]) |kid| {
                                    try run(a, q, kid, root_tr, oth, box_ob, tri_cap, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget - 1, allow_coplanar_strip);
                                    if (any_hit and best_ptr.* > eps) return;
                                }
                                return;
                            } else if (allow_coplanar_strip) {
                                const base_len = seed_buf.items.len;
                                defer seed_buf.shrinkRetainingCapacity(base_len);
                                try pruneOrSplitCoplanar(a, oth, tr, seed_buf, ctrl, 0);
                                for (seed_buf.items[base_len..]) |sub| {
                                    try run(a, q, sub, root_tr, oth, box_ob, tri_cap, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget, false);
                                    if (any_hit and best_ptr.* > eps) return;
                                }
                                return;
                            }
                        }
                    }
                    const sd = try surfaceDistanceWithFace(oth, center, ctrl);
                    if (sd.face) |f| cache.add(f, sd.tri_idx);
                    upper = @min(radius - sd.dist, tri_cap);
                    if (sd.face) |face| {
                        var face_max: f64 = 0;
                        inline for (0..3) |k| {
                            face_max = @max(face_max, upperBoundDistToFace(tr[k], face));
                        }
                        upper = @min(upper, face_max);
                    }
                }
            } else {
                const d_box = @sqrt(box_ob.distance(Box.point(center)));
                upper = @min(radius - d_box, tri_cap);
                if (upper + rpad <= pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band)) return;
                const tol_out = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
                const mg_out = if (any_hit) eps else if (tol_out) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
                if (upper > best_ptr.* + (if (best_ptr.* > 0) mg_out else 0.0)) {
                    const hit_face = (try findInteriorBoundaryHit(oth, tr, ctrl)) orelse return;
                    if (split_budget > 0) {
                        const n_f = normal(hit_face);
                        if (dot(n_f, n_f) > 0) {
                            var kids: [3]Tri = undefined;
                            var cuts: [2]V = undefined;
                            const n_kids = splitTriByPlane(tr, hit_face[0], n_f, &kids, &cuts);
                            if (n_kids > 0) {
                                for (cuts) |cp| {
                                    try samplePoint(cp, null, root_tr, oth, box_ob, h_tol, best_ptr, hbox, cache, ctrl);
                                    if (any_hit and best_ptr.* > eps) return;
                                }
                                for (kids[0..n_kids]) |kid| {
                                    try run(a, q, kid, root_tr, oth, box_ob, tri_cap, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget - 1, allow_coplanar_strip);
                                    if (any_hit and best_ptr.* > eps) return;
                                }
                                return;
                            } else if (allow_coplanar_strip) {
                                const base_len = seed_buf.items.len;
                                defer seed_buf.shrinkRetainingCapacity(base_len);
                                try pruneOrSplitCoplanar(a, oth, tr, seed_buf, ctrl, 0);
                                for (seed_buf.items[base_len..]) |sub| {
                                    try run(a, q, sub, root_tr, oth, box_ob, tri_cap, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, split_budget, false);
                                    if (any_hit and best_ptr.* > eps) return;
                                }
                                return;
                            }
                        }
                    }
                }
            }
            upper = @min(upper, tri_cap);
            if (upper + rpad <= pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band)) return;
            const tol_unresolved = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
            const min_gain = if (any_hit) eps else if (tol_unresolved) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
            if (upper > best_ptr.* + min_gain) {
                try q.push(a, .{ .tri = tr, .root = root_tr, .upper = upper, .radius = radius });
            }
        }
    };

    const processTri = struct {
        fn run(
            a: std.mem.Allocator,
            q: *std.PriorityQueue(SubTri, void, SubTri.order),
            tr: Tri,
            oth: Shape,
            box_ob: Box,
            box_ob_center: V,
            cap_val: f64,
            h_tol: f64,
            any_hit: bool,
            small_comp: bool,
            best_ptr: *f64,
            hbox: *Box,
            cache: *OpenFaceCache,
            seed_buf: *std.ArrayList(Tri),
            ctrl: *t.Control,
        ) !void {
            if (any_hit and best_ptr.* > eps) return;
            const tb = Box.triangle(tr);
            var tri_cap = cap_val;
            inline for (0..3) |ax| {
                const ax_bound = @min(tb.hi[ax] - box_ob.lo[ax], box_ob.hi[ax] - tb.lo[ax]);
                if (ax_bound <= eps) return;
                tri_cap = @min(tri_cap, ax_bound);
            }
            const tri_band = exactBand.fromTri(tr, h_tol);
            if (h_tol > 0 and best_ptr.* < h_tol and tri_cap + tri_band < h_tol) return;
            const rpad = coordPad.fromTri(tr);
            const cur_lim = pruneLimit.fromBand(best_ptr.*, h_tol, any_hit, tri_band);
            if (tri_cap + rpad <= cur_lim) return;
            if (cur_lim > rpad and cache.prunesTri(tr, cur_lim - rpad)) return;

            if (small_comp) {
                try samplePoint(closestPoint(box_ob_center, tr), null, tr, oth, box_ob, h_tol, best_ptr, hbox, cache, ctrl);
                if (any_hit and best_ptr.* > eps) return;
            }
            try EvalPush.run(a, q, tr, tr, oth, box_ob, tri_cap, h_tol, any_hit, best_ptr, hbox, cache, seed_buf, ctrl, 6, true);
        }
    }.run;

    const small_comp = comp.tri_count <= 32;
    if (use_bvh) {
        const tree = s.tree.?;
        const has_dups = tree.has_dups;
        var seen_open: std.AutoHashMapUnmanaged(u32, void) = .{};
        defer seen_open.deinit(alloc);
        var todo: [65]u32 = undefined;
        todo[0] = 0;
        var sp: usize = 1;
        while (sp > 0) {
            if (stop_on_any_hit and best > eps) return best;
            sp -= 1;
            const id = todo[sp];
            try c.tick();
            // Pad transformed BVH node bounds conservatively for worst-case f64
            // cancellation in `treeTransform().bounds(local)` so large-offset
            // shearing/cancelling placements never clip a surviving vertex.
            const nb_loc = s.local(id);
            const nb_raw = s.treeTransform().bounds(nb_loc);
            const nb_mag = transformWorldMag(s.treeTransform(), nb_loc);
            const nb_err = 64.0 * std.math.floatEps(f64) * nb_mag;
            const nb = Box{
                .lo = nb_raw.lo - @as(V, @splat(nb_err)),
                .hi = nb_raw.hi + @as(V, @splat(nb_err)),
            };
            if (nb.distance(ob) > 0) continue;
            var node_cap = cap;
            inline for (0..3) |ax| {
                const ax_bound = @min(nb.hi[ax] - ob.lo[ax], ob.hi[ax] - nb.lo[ax]);
                if (ax_bound <= eps) {
                    node_cap = 0;
                    break;
                }
                node_cap = @min(node_cap, ax_bound);
            }
            if (node_cap <= eps) continue;
            const nb_center = nb.center();
            const npad = @max(nb_err, coordPad.fromBox(nb));
            const nband = exactBand.fromMag(@max(nb_mag, @max(@reduce(.Max, @abs(nb.lo)), @reduce(.Max, @abs(nb.hi)))), hard_tol);
            const nlim = pruneLimit.fromBand(best, hard_tol, stop_on_any_hit, nband);
            if (hard_tol > 0 and best < hard_tol and node_cap + nband < hard_tol) continue;
            if (node_cap + npad <= nlim) continue;

            const n = s.count(id);
            if (n == 0) {
                const safe_nlim = nlim - npad;
                if (safe_nlim > 0 and face_cache.prunesBox(nb, safe_nlim)) continue;
                // Node-level exterior ball & face-cache seeding check on large trees.
                const half_diag = nb.hi - nb_center;
                const nR = @sqrt(dot(half_diag, half_diag));
                const near_c = face_cache.nearestToPoint(nb_center);
                const cache_far = !near_c.found or near_c.dist > nR + @max(safe_nlim, 0.0);
                if (cache_far) {
                    const sd_n = try surfaceDistanceWithFace(other, nb_center, c);
                    if (sd_n.face) |fn_face| face_cache.add(fn_face, sd_n.tri_idx);
                    if (sd_n.dist > nR + eps + npad) {
                        if (!ob.contains(Box.point(nb_center))) continue;
                        const pr_n = try ray(other, nb_center, c);
                        if (!pr_n.inside and !pr_n.grazed) continue;
                    } else if (safe_nlim > 0) {
                        if (sd_n.face) |fn_face| {
                            if (upperBoundDistToFace(nb_center, fn_face) + nR <= safe_nlim) continue;
                        }
                        if (face_cache.prunesBox(nb, safe_nlim)) continue;
                    }
                }
                const first = tree.nodes[id].first;
                todo[sp] = first;
                todo[sp + 1] = first + 1;
                sp += 2;
                continue;
            }
            for (0..n) |k| {
                if (stop_on_any_hit and best > eps) return best;
                try c.tick();
                const ti = s.prim(id, k);
                if (s.triCancelled(ti) or s.triClosed(ti)) continue;
                if (s_comps.componentOf(ti) != comp_cid) continue;
                if (has_dups) {
                    const gop = try seen_open.getOrPut(alloc, ti);
                    if (gop.found_existing) continue;
                }
                try processTri(alloc, &pq, s.tri(ti), other, ob, ob_center, cap, hard_tol, stop_on_any_hit, false, &best, hit_box, &face_cache, &seed_tris, c);
            }
        }
    } else {
        for (s_comps.open_tris[comp.first_tri..][0..comp.tri_count]) |ti| {
            if (stop_on_any_hit and best > eps) return best;
            try c.tick();
            try processTri(alloc, &pq, s.tri(ti), other, ob, ob_center, cap, hard_tol, stop_on_any_hit, small_comp, &best, hit_box, &face_cache, &seed_tris, c);
        }
    }

    while (pq.pop()) |item| {
        if (stop_on_any_hit and best > eps) break;
        if (hard_tol > 0 and best < hard_tol and item.upper + exactBand.fromTri(item.tri, hard_tol) < hard_tol) break;
        const tol_unresolved = hard_tol > 0 and best < hard_tol and item.upper >= hard_tol;
        const conv_tol = if (stop_on_any_hit) eps else if (tol_unresolved) @max(1e-14, hard_tol * 1e-12) else @max(1e-6, best * 1e-5);
        if (item.upper <= best + conv_tol or (!tol_unresolved and best >= cap - conv_tol)) break;
        const v0 = item.tri[0];
        const v1 = item.tri[1];
        const v2 = item.tri[2];
        const e01 = dot(v1 - v0, v1 - v0);
        const e12 = dot(v2 - v1, v2 - v1);
        const e20 = dot(v0 - v2, v0 - v2);
        var mid: V = undefined;
        var mid128: [3]f128 = undefined;
        var c0: Tri = undefined;
        var c1: Tri = undefined;
        if (e01 >= e12 and e01 >= e20) {
            const a0: [3]f64 = v0;
            const a1: [3]f64 = v1;
            mid128 = .{ (@as(f128, a0[0]) + @as(f128, a1[0])) * 0.5, (@as(f128, a0[1]) + @as(f128, a1[1])) * 0.5, (@as(f128, a0[2]) + @as(f128, a1[2])) * 0.5 };
            mid = .{ @floatCast(mid128[0]), @floatCast(mid128[1]), @floatCast(mid128[2]) };
            c0 = .{ v0, mid, v2 };
            c1 = .{ mid, v1, v2 };
        } else if (e12 >= e20) {
            const a1: [3]f64 = v1;
            const a2: [3]f64 = v2;
            mid128 = .{ (@as(f128, a1[0]) + @as(f128, a2[0])) * 0.5, (@as(f128, a1[1]) + @as(f128, a2[1])) * 0.5, (@as(f128, a1[2]) + @as(f128, a2[2])) * 0.5 };
            mid = .{ @floatCast(mid128[0]), @floatCast(mid128[1]), @floatCast(mid128[2]) };
            c0 = .{ v0, v1, mid };
            c1 = .{ v0, mid, v2 };
        } else {
            const a2: [3]f64 = v2;
            const a0: [3]f64 = v0;
            mid128 = .{ (@as(f128, a2[0]) + @as(f128, a0[0])) * 0.5, (@as(f128, a2[1]) + @as(f128, a0[1])) * 0.5, (@as(f128, a2[2]) + @as(f128, a0[2])) * 0.5 };
            mid = .{ @floatCast(mid128[0]), @floatCast(mid128[1]), @floatCast(mid128[2]) };
            c0 = .{ v0, v1, mid };
            c1 = .{ mid, v1, v2 };
        }
        try samplePoint(mid, mid128, item.root, other, ob, hard_tol, &best, hit_box, &face_cache, c);
        if (stop_on_any_hit and best > eps) break;
        try EvalPush.run(alloc, &pq, c0, item.root, other, ob, cap, hard_tol, stop_on_any_hit, &best, hit_box, &face_cache, &seed_tris, c, 2, false);
        if (stop_on_any_hit and best > eps) break;
        try EvalPush.run(alloc, &pq, c1, item.root, other, ob, cap, hard_tol, stop_on_any_hit, &best, hit_box, &face_cache, &seed_tris, c, 2, false);
    }
    return best;
}

test "canReachDepth does not clip straddling triangle at large plane offset" {
    const x: f64 = 10_000_000;
    const ulp: f64 = 0x1p-29;
    const tr = Tri{ .{ x - 4 * ulp, 1, 1 }, .{ x + 3 * ulp, 2, 1 }, .{ x + 3 * ulp, 1, 2 } };
    const face = Tri{ .{ x, 0, 0 }, .{ x, 4, 0 }, .{ x, 0, 4 } };
    const f2 = Tri{ .{ x - 4, 0, 0 }, .{ x + 4, 0, 0 }, .{ x, 0, 8 } };
    const cons = [_]BoundConstraint{
        .{ .face = face, .tri_idx = 0, .plane_valid = true, .plane_n = .{ 1, 0, 0 }, .plane_d = x, .plane_n128 = .{ 1, 0, 0 }, .plane_d128 = x },
        .{ .face = f2, .tri_idx = 1, .plane_valid = true, .plane_n = .{ 0, 1, 0 }, .plane_d = 0, .plane_n128 = .{ 0, 1, 0 }, .plane_d128 = 0 },
    };
    const r = 6.5e-9;
    const pt = [3]f128{ tr[0][0], tr[0][1], tr[0][2] };
    const d: f64 = @floatCast(@min(exactPointTriDist128(pt, face), exactPointTriDist128(pt, f2)));
    try std.testing.expect(d >= r);
    try std.testing.expect(canReachDepth(tr, &cons, r));
}

test "90-degree hollow elbow outer classification ignores all cavity triangles and preserves exact outer distance (#300)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const rot = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = @splat(0) };

    const sides: u32 = 32;
    const steps: u32 = 16;
    const base: u32 = sides * (steps + 1);
    const theta = std.math.pi / 4.0;
    var verts: std.ArrayList(f32) = .empty;
    var idxs: std.ArrayList(u32) = .empty;
    var bnd = Box{};
    for ([_]f64{ 0.1, 0.095 }) |r| {
        for (0..steps + 1) |k| {
            const ang = theta * (@as(f64, @floatFromInt(k)) / 8.0 - 1.0);
            for (0..sides) |i| {
                const phi = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(sides));
                const rad = 0.5 - r * @cos(phi);
                const pt: [3]f32 = .{
                    @floatCast(0.5 - rad * @cos(ang)),
                    @floatCast(r * @sin(phi)),
                    @floatCast(rad * @sin(ang)),
                };
                try verts.appendSlice(a, &pt);
                bnd = bnd.join(Box.point(.{ pt[0], pt[1], pt[2] }));
            }
        }
    }
    const pushQuad = struct {
        fn run(al: std.mem.Allocator, list: *std.ArrayList(u32), v0: u32, v1: u32, v2: u32, v3: u32) !void {
            try list.appendSlice(al, &.{ v0, v1, v2, v0, v2, v3 });
        }
    }.run;
    for (0..steps) |k| {
        for (0..sides) |i| {
            const u: u32 = @intCast(k * sides + i);
            const v: u32 = @intCast(k * sides + (i + 1) % sides);
            try pushQuad(a, &idxs, u, v, v + sides, u + sides);
            try pushQuad(a, &idxs, u + base, u + base + sides, v + base + sides, v + base);
        }
    }
    for (0..sides) |i| {
        const u: u32 = @intCast(i);
        const v: u32 = @intCast((i + 1) % sides);
        const e = sides * steps;
        try pushQuad(a, &idxs, u, u + base, v + base, v);
        try pushQuad(a, &idxs, u + e, v + e, v + base + e, u + base + e);
    }
    const m = t.Mesh{ .vertices = verts.items, .indices = idxs.items, .stride = 3, .bounds = bnd };
    const tri_count = m.indices.len / 3;
    const boxes = try a.alloc(Box, tri_count);
    for (boxes, 0..) |*b, i| b.* = Box.triangle(m.triangle(@intCast(i)));

    var ctrl = t.Control{ .req = .{} };
    const cp = try buildComponents(a, a, m, &ctrl);
    const tree = try Tree.build(a, boxes, &ctrl);

    for ([2]t.Transform{ ident, rot }) |xf| {
        var sh = Shape{ .mesh = m, .m = xf, .tree = tree, .comps = cp, .ray_dirs = shapeRayDirs(xf, cp.ray_basis), .ray_dirs_ready = true };
        sh.bindRayTree();
        const comp = cp.items[0];
        const wb = xf.bounds(comp.bounds);
        const fr = try computeComponentFrame(a, sh, cp, 0, comp, &ctrl);
        const sec = (try extractHollowSection(a, sh, cp, 0, comp, fr, xf.apply(.{ 0, 0, 0.00123 }), &ctrl)).?;
        defer sec.deinit(a);
        var cache = SliceCache{};
        defer cache.deinit(a);
        var sc = sh;
        sc.only_comp = 0;
        sc.only_comp_box = wb;

        // Every one of the 2,176 triangles (1,024 outer, 1,024 inner, 128 end-cap) must classify cleanly.
        for (0..tri_count) |ti| {
            const cls: usize = if (ti >= tri_count - 4 * sides) 2 else (ti % 4) / 2;
            const outer = try isOuterTriangle(a, sh, sc, cp, 0, wb, sec, sh.tri(@intCast(ti)), &cache, &ctrl);
            try std.testing.expectEqual(cls != 1, outer);
        }

        // Verify exact 3D outer-surface distance (~5.972 mm, NOT 1.000 mm) and 4 mm witness ball
        // at a point 1 mm inside an inner-wall triangle near the angled mid-bend.
        const sample_inner_ti: u32 = 8 * sides * 4 + 2; // middle ring, inner-wall triangle
        const f = sh.tri(sample_inner_ti);
        const pc = scale(f[0] + f[1] + f[2], 1.0 / 3.0) + scale(normal(f), 0.001);
        var expected_outer = t.inf;
        for (0..tri_count) |oi| {
            if (oi < tri_count - 4 * sides and oi % 4 >= 2) continue;
            const vec = closestPoint(pc, sh.tri(@intCast(oi))) - pc;
            expected_outer = @min(expected_outer, @sqrt(dot(vec, vec)));
        }
        const got_outer = try outerSurfaceDistance3D(a, sh, sc, cp, 0, wb, sec, pc, 0.01, &cache, &ctrl);
        try std.testing.expect(expected_outer > 0.0055);
        try std.testing.expectApproxEqAbs(expected_outer, got_outer, 1e-7);
        const verified_r = try verifyHollowWitness(a, sh, cp, 0, comp, sec, pc, 0.004, &ctrl);
        try std.testing.expectApproxEqAbs(@as(f64, 0.004), verified_r, 1e-7);
    }

    // Also verify a steep 45-degree hollow reducer (r = 0.10 -> 0.15 m, len = 0.05 m, wall = 0.6 mm)
    // classifies all 64 inner-wall triangles as interior and all 64 outer-wall + 128 annular end-cap
    // triangles as exterior under both ident and rot.
    {
        const r_sides: u32 = 32;
        var rv: std.ArrayList(f32) = .empty;
        var ri: std.ArrayList(u32) = .empty;
        var rb = Box{};
        for ([_]struct { r0: f64, r1: f64 }{
            .{ .r0 = 0.10, .r1 = 0.15 },
            .{ .r0 = 0.10 - 0.0006, .r1 = 0.15 - 0.0006 },
        }) |pair_r| {
            for ([_]struct { z: f64, r: f64 }{ .{ .z = 0.0, .r = pair_r.r0 }, .{ .z = 0.05, .r = pair_r.r1 } }) |ring| {
                for (0..r_sides) |k| {
                    const ang = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(r_sides));
                    const pt: [3]f32 = .{ @floatCast(ring.r * @cos(ang)), @floatCast(ring.r * @sin(ang)), @floatCast(ring.z) };
                    try rv.appendSlice(a, &pt);
                    rb = rb.join(Box.point(.{ pt[0], pt[1], pt[2] }));
                }
            }
        }
        for (0..r_sides) |k| {
            const i: u32 = @intCast(k);
            const j = (i + 1) % r_sides;
            try pushQuad(a, &ri, i, j, j + r_sides, i + r_sides); // outer wall (cls 0)
            try pushQuad(a, &ri, 2 * r_sides + i, 3 * r_sides + i, 3 * r_sides + j, 2 * r_sides + j); // inner wall (cls 1)
            try pushQuad(a, &ri, i, 2 * r_sides + i, 2 * r_sides + j, j); // bottom cap (cls 2)
            try pushQuad(a, &ri, r_sides + i, r_sides + j, 3 * r_sides + j, 3 * r_sides + i); // top cap (cls 2)
        }
        const rm = t.Mesh{ .vertices = rv.items, .indices = ri.items, .stride = 3, .bounds = rb };
        const r_tcount = rm.indices.len / 3;
        const r_boxes = try a.alloc(Box, r_tcount);
        for (r_boxes, 0..) |*b, idx| b.* = Box.triangle(rm.triangle(@intCast(idx)));
        const r_cp = try buildComponents(a, a, rm, &ctrl);
        const r_tree = try Tree.build(a, r_boxes, &ctrl);
        for ([2]t.Transform{ ident, rot }) |xf| {
            var sh = Shape{ .mesh = rm, .m = xf, .tree = r_tree, .comps = r_cp, .ray_dirs = shapeRayDirs(xf, r_cp.ray_basis), .ray_dirs_ready = true };
            sh.bindRayTree();
            const comp = r_cp.items[0];
            const wb = xf.bounds(comp.bounds);
            const fr = try computeComponentFrame(a, sh, r_cp, 0, comp, &ctrl);
            const sec = (try extractHollowSection(a, sh, r_cp, 0, comp, fr, xf.apply(.{ 0, 0.144, 0.025 }), &ctrl)).?;
            defer sec.deinit(a);
            var cache = SliceCache{};
            defer cache.deinit(a);
            var sc = sh;
            sc.only_comp = 0;
            sc.only_comp_box = wb;
            for (0..r_tcount) |ti| {
                const cls = @min(@as(usize, 2), (ti % 8) / 2);
                const outer = try isOuterTriangle(a, sh, sc, r_cp, 0, wb, sec, sh.tri(@intCast(ti)), &cache, &ctrl);
                try std.testing.expectEqual(cls != 1, outer);
            }
        }
    }
}

test "upperBoundDistToFace is conservative on 100 km skinny faces and no-tree vertex scan charges linear work (PR #344 Findings 2 & 5)" {
    // Finding 2: 100 km skinny faces where `closestPoint` underestimates due to
    // normal cancellation must NEVER underestimate in `upperBoundDistToFace` or
    // allow `OpenFaceCache.prunesTri` to unsoundly prune a deeper triangle.
    const p: V = .{ 0, 0, 0 };
    const a_vec: V = .{ 100_000, 80_000, 70_000 };
    for ([_]f64{ 0.01, 0.02, 0.03, 0.04, 0.05, 0.1, 0.11, 0.12, 0.13, 0.14, 0.15, 0.16, 0.17, 0.18, 0.19, 0.2, 1, 10, 100 }) |d| {
        const off: V = .{ -0.001, -0.002, -0.005 };
        const m = t.Transform{
            .cols = .{ scale(a_vec, -2), scale(a_vec, -0.9) + @as(V, .{ d, -d, d }), .{ 0, 0, 1 } },
            .offset = a_vec + off,
        };
        const tr: Tri = .{ m.apply(.{ 0, 0, 0 }), m.apply(.{ 1, 0, 0 }), m.apply(.{ 0, 1, 0 }) };
        const q128 = closestPointOnTri128(.{ 0, 0, 0 }, tr);
        const exact: f64 = @floatCast(sqrt128(q128[0] * q128[0] + q128[1] * q128[1] + q128[2] * q128[2]));
        const ub = upperBoundDistToFace(p, tr);
        try std.testing.expect(ub >= exact);

        const q_approx = closestPoint(p, tr);
        const approx = @sqrt(dot(q_approx, q_approx));
        const h = (approx + exact) * 0.5;
        const lim = h - 1e-10 - 64.0 * std.math.floatEps(f64);
        var cache = OpenFaceCache{};
        cache.add(tr, 0);
        if (exact > h) {
            try std.testing.expect(!cache.prunesTri(.{ p, .{ 1e-6, 0, 0 }, .{ 0, 1e-6, 0 } }, lim));
        }
    }

    // Also verify `clipCoverPoly` inward edge rounding at 1e5 m is strictly
    // dominated by `4 * coordPad.fromTri`.
    var poly: CoverPoly = .{ .len = 3, .verts = undefined, .face = undefined, .tri_idx = 0 };
    poly.verts[0] = .{ 100_000, 100_000, 0 };
    poly.verts[1] = .{ 100_003, 100_001, 0 };
    poly.verts[2] = .{ 100_000, 100_002, 0 };
    var neg: CoverPoly = undefined;
    var pos: CoverPoly = undefined;
    var cuts: [2]V = undefined;
    var n_cuts: usize = 0;
    const pad_1e5 = 4.0 * 64.0 * std.math.floatEps(f64) * 100_003.0;
    for ([_]f64{ 1, 2 }) |dx| {
        try std.testing.expect(clipCoverPoly(poly, .{ 100_000 + dx, 0, 0 }, .{ 1, 0, 0 }, undefined, 1, &neg, &pos, &cuts, &n_cuts));
        const inward_err = @abs(cuts[0][1] - 100_000.0 - dx / 3.0);
        try std.testing.expect(inward_err * 16.0 < pad_1e5);
    }

    // Finding 5: `tree == null` unique-vertex loop must charge per-vertex work
    // (no cache-skip bypass) and honor `cancel_at_work`.
    const cube_verts = [_]f32{ 0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0, 1, 1, 0, 1, 1, 1, 1, 0, 1, 1 };
    const cube_idx = [_]u32{ 0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5, 2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7 };
    const cube = t.Mesh{ .vertices = &cube_verts, .indices = &cube_idx, .stride = 3, .bounds = .{ .lo = @splat(0), .hi = @splat(1) } };
    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const sh_cube = Shape{ .mesh = cube, .m = ident, .tree = null };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const count: usize = 32_768; // 65,536 vertices
    const verts = try al.alloc(f32, 6 * count);
    const ids = try al.alloc(u32, 6 * (count - 1));
    for (0..count) |i| {
        const x: f32 = 0.25 + 0.125 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
        @memcpy(verts[i * 6 ..][0..6], &[_]f32{ x, 0.625, 0.03125, x, 0.75, 0.03125 });
        const j: u32 = @intCast(i * 2);
        if (i > 0) @memcpy(ids[(i - 1) * 6 ..][0..6], &[_]u32{ j - 2, j, j + 1, j - 2, j + 1, j - 1 });
    }
    const sheet = t.Mesh{ .vertices = verts, .indices = ids, .stride = 3, .bounds = .{ .lo = .{ 0.25, 0.625, 0.03125 }, .hi = .{ 0.375, 0.75, 0.03125 } } };
    var cc = t.Control{ .req = .{} };
    const comps = try buildComponents(al, std.testing.allocator, sheet, &cc);
    var box = Box{};
    var c = t.Control{ .req = .{} };
    const depth = try maxOpenComponentDepth(al, .{ .mesh = sheet, .m = ident, .tree = null }, comps, comps.items[0], 0, sh_cube, cube.bounds, 0.03125, &box, &c, 0.001, false);
    try std.testing.expectApproxEqAbs(@as(f64, 0.03125), depth, 1e-9);
    try std.testing.expect(c.work >= comps.items[0].vert_count);

    var box_cancel = Box{};
    var c_cancel = t.Control{ .req = .{ .cancel_at_work = 1000 } };
    try std.testing.expectError(error.Cancelled, maxOpenComponentDepth(al, .{ .mesh = sheet, .m = ident, .tree = null }, comps, comps.items[0], 0, sh_cube, cube.bounds, 0.03125, &box_cancel, &c_cancel, 0.001, false));
}
