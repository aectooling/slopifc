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
    /// AABB-overlap parity groups across closed components (populated only when >1 closed shell).
    /// Closed shells whose AABBs overlap share a group so odd-even parity is always exact.
    parity_group_of: []const u32 = &.{},
    parity_group_offsets: []const u32 = &.{},
    parity_group_members: []const u32 = &.{},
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
    // Group closed shells whose AABBs overlap via a 3D SAH BVH over closed
    // component bounds (O(M log M) in any 1D, 2D, or 3D layout) so nested
    // cavities and overlapping sibling shells share odd-even parity.
    var parity_group_of: []u32 = &.{};
    errdefer if (parity_group_of.len != 0) cache_alloc.free(parity_group_of);
    var parity_group_offsets: []u32 = &.{};
    errdefer if (parity_group_offsets.len != 0) cache_alloc.free(parity_group_offsets);
    var parity_group_members: []u32 = &.{};
    errdefer if (parity_group_members.len != 0) cache_alloc.free(parity_group_members);
    if (closed_count > 1) {
        const closed_ids = try scratch.alloc(u32, closed_count);
        defer scratch.free(closed_ids);
        const closed_boxes = try scratch.alloc(Box, closed_count);
        defer scratch.free(closed_boxes);
        var ci: usize = 0;
        for (items, 0..) |item, cid| {
            if (item.closed) {
                closed_ids[ci] = @intCast(cid);
                closed_boxes[ci] = item.bounds;
                ci += 1;
            }
        }
        var pg_arena = std.heap.ArenaAllocator.init(scratch);
        defer pg_arena.deinit();
        const pg_tree = try Tree.build(pg_arena.allocator(), closed_boxes, c);
        const pg_parent = try scratch.alloc(u32, comp_count);
        defer scratch.free(pg_parent);
        for (0..comp_count) |k| pg_parent[k] = @intCast(k);
        var qstack: [65]u32 = undefined;
        for (closed_ids, 0..) |cid_a, idx_a| {
            const ba = closed_boxes[idx_a];
            qstack[0] = 0;
            var sp: usize = 1;
            while (sp > 0) {
                sp -= 1;
                const node = pg_tree.nodes[qstack[sp]];
                try c.tick();
                if (node.box().distance(ba) > 0) continue;
                if (node.count == 0) {
                    qstack[sp] = node.first;
                    qstack[sp + 1] = node.first + 1;
                    sp += 2;
                    continue;
                }
                for (pg_tree.ids[node.first..][0..node.count]) |idx_b| {
                    if (idx_b <= idx_a) continue;
                    try c.tick();
                    if (ba.distance(closed_boxes[idx_b]) == 0) {
                        const ra = findRoot(pg_parent, cid_a);
                        const rb = findRoot(pg_parent, closed_ids[idx_b]);
                        if (ra != rb) pg_parent[rb] = ra;
                    }
                }
            }
        }
        parity_group_of = try cache_alloc.alloc(u32, comp_count);
        @memset(parity_group_of, std.math.maxInt(u32));
        const root_to_pg = try scratch.alloc(u32, comp_count);
        defer scratch.free(root_to_pg);
        @memset(root_to_pg, std.math.maxInt(u32));
        var pg_count: u32 = 0;
        for (closed_ids) |cid| {
            const r = findRoot(pg_parent, cid);
            if (root_to_pg[r] == std.math.maxInt(u32)) {
                root_to_pg[r] = pg_count;
                pg_count += 1;
            }
            parity_group_of[cid] = root_to_pg[r];
        }
        parity_group_offsets = try cache_alloc.alloc(u32, pg_count + 1);
        @memset(parity_group_offsets, 0);
        for (closed_ids) |cid| parity_group_offsets[parity_group_of[cid] + 1] += 1;
        for (0..pg_count) |g| parity_group_offsets[g + 1] += parity_group_offsets[g];
        parity_group_members = try cache_alloc.alloc(u32, closed_count);
        const pg_cur = try scratch.dupe(u32, parity_group_offsets[0..pg_count]);
        defer scratch.free(pg_cur);
        for (closed_ids) |cid| {
            const g = parity_group_of[cid];
            parity_group_members[pg_cur[g]] = cid;
            pg_cur[g] += 1;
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
        .parity_group_of = parity_group_of,
        .parity_group_offsets = parity_group_offsets,
        .parity_group_members = parity_group_members,
        .all_closed = all_closed,
        .any_closed = any_closed,
        .closed_local_bounds = closed_local_bounds,
        .tri_closed_bits = tri_closed_bits,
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
    /// Optional per-component stamp filter; when non-null, only closed
    /// components whose stamp equals `active_stamp` participate in queries.
    active_stamps: ?[]const u32 = null,
    active_stamp: u32 = 0,
    pub noinline fn tri(s: Shape, i: u32) Tri {
        var a = s.mesh.triangle(i);
        for (&a) |*p| p.* = s.m.apply(p.*);
        if (s.flipped) std.mem.swap(V, &a[1], &a[2]);
        return a;
    }
    inline fn triClosed(s: Shape, ti: u32) bool {
        const cp = s.comps orelse return true;
        if (!cp.triClosed(ti)) return false;
        if (s.active_stamps) |stamps| return stamps[cp.componentOf(ti)] == s.active_stamp;
        return true;
    }
    fn resolveComponents(s: Shape, fallback_alloc: std.mem.Allocator, scratch: std.mem.Allocator, c: *t.Control) !Components {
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
noinline fn ray(s: Shape, p: V, d: V, c: *t.Control) !struct { inside: bool, exit: f64, grazed: bool } {
    var count: u32 = 0;
    var near = t.inf;
    var grazed = false;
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
                },
                .grazed => grazed = true,
                .miss => {},
            }
        }
    }
    return .{ .inside = count % 2 == 1, .exit = near, .grazed = grazed };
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
noinline fn surfaceDistanceWithFace(s: Shape, p: V, c: *t.Control) !struct { dist: f64, face: ?Tri } {
    const Node = struct { id: u32, dist: f64 };
    const pt = Box.point(p);
    var best = t.inf;
    var best_face: ?Tri = null;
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
            }
        }
    }
    return .{ .dist = @sqrt(best), .face = best_face };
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
    const CrossPair = struct { a: u32, b: u32 };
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
                if (ta_closed and tb_closed) {
                    const d = unit(-normal(ta) - normal(tb));
                    if (dot(d, d) == 0) continue;
                    // Confirm a point strictly inside both solids (never grazed)
                    // before measuring the inward chord.
                    const p = m + scale(d, eps * 8);
                    const pa = try ray(a, p, tilt, c);
                    if (!pa.inside or pa.grazed) continue;
                    const pb = try ray(b, p, tilt, c);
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
                    const ca = try ray(a, center, tilt, c);
                    if (!ca.inside or ca.grazed) continue;
                    const cb = try ray(b, center, tilt, c);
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
                    const pq = try ray(closed_s, q, tilt, c);
                    if (!pq.inside or pq.grazed) continue;
                    const solid_exit = try rayExit(closed_s, q, dir_in, c);
                    const step_len = @min(tri_exit, solid_exit.exit);
                    if (!std.math.isFinite(step_len) or step_len <= eps) continue;
                    const center = q + scale(dir_in, step_len * 0.5);
                    const cc = try ray(closed_s, center, tilt, c);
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
                const comp_crossed = s_crossed[cid];
                if (comp_crossed) any_crossed_comp = true;
                if (!comp_crossed and !check_containment) continue;
                try c.tick();
                var other = other_base;
                var ob = ob_all;
                var other_local = other_local_closed;
                var other_min_dim = other_min_dim_all;
                // When containment is disabled, activate ONLY closed shells of
                // `other` that crossed `comp` plus their precomputed AABB-overlap
                // parity group (O(1) stamp advance, no per-component memset or scan).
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
                        if (other_comps.parity_group_of.len != 0) {
                            const g = other_comps.parity_group_of[o_id];
                            const gs = other_comps.parity_group_offsets[g];
                            const ge = other_comps.parity_group_offsets[g + 1];
                            for (other_comps.parity_group_members[gs..ge]) |member| {
                                try c.tick();
                                if (stamps[member] != current_stamp) {
                                    stamps[member] = current_stamp;
                                    active_local_bounds = active_local_bounds.join(other_comps.items[member].bounds);
                                }
                            }
                        } else {
                            stamps[o_id] = current_stamp;
                            active_local_bounds = active_local_bounds.join(other_comps.items[o_id].bounds);
                        }
                    }
                    if (!any_active) continue;
                    other.active_stamps = stamps;
                    other.active_stamp = current_stamp;
                    other_local = active_local_bounds;
                    ob = other.m.bounds(active_local_bounds);
                    other_min_dim = @reduce(.Min, ob.hi - ob.lo);
                }

                const cb = s.m.bounds(comp.bounds);
                if (ob.distance(cb) > 0) continue;

                if (!comp.closed) {
                    // Open components have no volumetric thickness of their own.
                    // Maximize interior surface distance via 1-Lipschitz longest-edge
                    // branch-and-bound over the component's triangles so depth is
                    // tessellation-independent and unaffected by touching vertices.
                    const max_depth = try maxOpenComponentDepth(alloc, s, s_comps, comp, other, ob, 0.5 * other_min_dim, &hit.box, c);
                    if (max_depth > eps) {
                        if (!comp_crossed) inside_uncrossed_comps += 1;
                        hit.depth = @max(hit.depth, @min(max_depth, 0.5 * other_min_dim));
                    }
                    continue;
                }

                if (comp_crossed) {
                    const comp_overlap = Box{ .lo = @max(cb.lo, ob.lo), .hi = @min(cb.hi, ob.hi) };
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
                        const pr = try ray(other, w, tilt, c);
                        if (!pr.inside or pr.grazed) continue;
                        const d = try surfaceDistance(other, w, c);
                        if (d <= eps) continue;
                        hit.depth = @max(hit.depth, @min(d, cap_depth));
                        hit.box = hit.box.join(Box.point(w));
                    }
                    continue;
                }

                // Uncrossed closed component: test containment inside `other`'s closed shells.
                const v = s.m.apply(comp.sample);
                var depth: f64 = 0;
                if (ob.contains(Box.point(v))) {
                    const probe = try ray(other, v, tilt, c);
                    if (probe.inside and !probe.grazed) {
                        depth = try surfaceDistance(other, v, c);
                    }
                    if (depth <= eps and (probe.inside or probe.grazed)) {
                        depth = 0;
                        for (s_comps.unique_verts[comp.first_vert..][0..comp.vert_count]) |lv| {
                            try c.tick();
                            const w = s.m.apply(lv);
                            if (!ob.contains(Box.point(w))) continue;
                            const pr = try ray(other, w, tilt, c);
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
                        const pr = try ray(other, w, tilt, c);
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
                    const pr = try ray(other, w, tilt, c);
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

const Poly2 = struct {
    pts: [16][2]f64 = undefined,
    len: u8 = 0,

    fn area2(self: Poly2) f64 {
        if (self.len < 3) return 0;
        var sum: f64 = 0;
        const p0 = self.pts[0];
        var i: usize = 1;
        while (i + 1 < self.len) : (i += 1) {
            const a = self.pts[i];
            const b = self.pts[i + 1];
            sum += (a[0] - p0[0]) * (b[1] - p0[1]) - (a[1] - p0[1]) * (b[0] - p0[0]);
        }
        return 0.5 * sum;
    }

    fn clipHalfPlane(self: Poly2, origin: [2]f64, normal2: [2]f64, offset: f64, keep_ge: bool) ?Poly2 {
        var out: Poly2 = .{};
        if (self.len < 3) return out;
        var prev = self.pts[self.len - 1];
        var dp = (prev[0] - origin[0]) * normal2[0] + (prev[1] - origin[1]) * normal2[1] - offset;
        var prev_in = if (keep_ge) dp >= 0 else dp <= 0;
        for (self.pts[0..self.len]) |cur| {
            const dc = (cur[0] - origin[0]) * normal2[0] + (cur[1] - origin[1]) * normal2[1] - offset;
            const cur_in = if (keep_ge) dc >= 0 else dc <= 0;
            if (prev_in != cur_in) {
                const denom = dp - dc;
                const frac = if (denom != 0) clamp(dp / denom) else 0.5;
                if (out.len >= out.pts.len) return null;
                out.pts[out.len] = .{
                    prev[0] + (cur[0] - prev[0]) * frac,
                    prev[1] + (cur[1] - prev[1]) * frac,
                };
                out.len += 1;
            }
            if (cur_in) {
                if (out.len >= out.pts.len) return null;
                out.pts[out.len] = cur;
                out.len += 1;
            }
            prev = cur;
            dp = dc;
            prev_in = cur_in;
        }
        return out;
    }
};

/// Subtract all coplanar closed boundary faces of `s` from `tr` in 2D and
/// append the triangulated uncovered remainder to `out`.
/// - A flush triangle (even spanning a triangulation diagonal) yields 0 triangles.
/// - A half-flush / half-outside triangle yields only the outside portion.
/// - A triangle coplanar with a concave step face and extending into the solid
///   interior preserves the exact interior portion with zero false pruning.
noinline fn uncoveredByCoplanarBoundary(alloc: std.mem.Allocator, s: Shape, tr: Tri, out: *std.ArrayList(Tri), c: *t.Control) !void {
    const n_tr = normal(tr);
    if (dot(n_tr, n_tr) == 0) return;
    const tb_box = Box.triangle(tr);
    const pad = eps * 16;
    const query = Box{ .lo = tb_box.lo - @as(V, @splat(pad)), .hi = tb_box.hi + @as(V, @splat(pad)) };
    const orig = tr[0];
    const u_axis = unit(tr[1] - orig);
    const v_axis = cross(n_tr, u_axis);
    var init_poly: Poly2 = .{ .len = 3 };
    inline for (0..3) |k| {
        const d = tr[k] - orig;
        init_poly.pts[k] = .{ dot(d, u_axis), dot(d, v_axis) };
    }
    if (init_poly.area2() < 0) std.mem.swap([2]f64, &init_poly.pts[1], &init_poly.pts[2]);

    var uncovered: std.ArrayList(Poly2) = .empty;
    defer uncovered.deinit(alloc);
    var next: std.ArrayList(Poly2) = .empty;
    defer next.deinit(alloc);
    try uncovered.append(alloc, init_poly);
    var modified = false;

    var stack: [65]u32 = undefined;
    stack[0] = 0;
    var sp: usize = 1;
    while (sp > 0 and uncovered.items.len > 0) {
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
            // O(1) fast path when a single boundary face covers the whole triangle.
            if (!modified) {
                var all_on = true;
                inline for (0..3) |v_idx| {
                    const df = closestPoint(tr[v_idx], face) - tr[v_idx];
                    if (dot(df, df) > pad * pad) {
                        all_on = false;
                        break;
                    }
                }
                if (all_on) return;
            }
            var f2: [3][2]f64 = undefined;
            inline for (0..3) |fv| {
                const df = face[fv] - orig;
                f2[fv] = .{ dot(df, u_axis), dot(df, v_axis) };
            }
            const f_area2 = (f2[1][0] - f2[0][0]) * (f2[2][1] - f2[0][1]) - (f2[1][1] - f2[0][1]) * (f2[2][0] - f2[0][0]);
            if (@abs(f_area2) <= pad * pad) continue;
            if (f_area2 < 0) std.mem.swap([2]f64, &f2[1], &f2[2]);
            const f_lo_x = @min(f2[0][0], @min(f2[1][0], f2[2][0])) - pad;
            const f_hi_x = @max(f2[0][0], @max(f2[1][0], f2[2][0])) + pad;
            const f_lo_y = @min(f2[0][1], @min(f2[1][1], f2[2][1])) - pad;
            const f_hi_y = @max(f2[0][1], @max(f2[1][1], f2[2][1])) + pad;

            next.clearRetainingCapacity();
            var bailed = false;
            for (uncovered.items) |poly| {
                try c.tick();
                var p_lo_x = poly.pts[0][0];
                var p_hi_x = p_lo_x;
                var p_lo_y = poly.pts[0][1];
                var p_hi_y = p_lo_y;
                for (poly.pts[1..poly.len]) |pt| {
                    p_lo_x = @min(p_lo_x, pt[0]);
                    p_hi_x = @max(p_hi_x, pt[0]);
                    p_lo_y = @min(p_lo_y, pt[1]);
                    p_hi_y = @max(p_hi_y, pt[1]);
                }
                if (p_hi_x < f_lo_x or p_lo_x > f_hi_x or p_hi_y < f_lo_y or p_lo_y > f_hi_y) {
                    try next.append(alloc, poly);
                    continue;
                }
                var rem = poly;
                var clipped_any = false;
                for (0..3) |ei| {
                    const a2 = f2[ei];
                    const b2 = f2[(ei + 1) % 3];
                    const ex = b2[0] - a2[0];
                    const ey = b2[1] - a2[1];
                    const el = @sqrt(ex * ex + ey * ey);
                    if (el == 0) continue;
                    const in_n = [2]f64{ -ey / el, ex / el };
                    const out_p = rem.clipHalfPlane(a2, in_n, -pad, false) orelse {
                        bailed = true;
                        break;
                    };
                    if (out_p.len >= 3 and out_p.area2() > pad * pad) {
                        if (next.items.len >= 64) {
                            bailed = true;
                            break;
                        }
                        try next.append(alloc, out_p);
                    }
                    rem = rem.clipHalfPlane(a2, in_n, -pad, true) orelse {
                        bailed = true;
                        break;
                    };
                    if (rem.len < 3) break;
                    clipped_any = true;
                }
                if (bailed) break;
                if (clipped_any and rem.len >= 3 and rem.area2() > pad * pad) modified = true;
            }
            if (bailed) {
                try out.append(alloc, tr);
                return;
            }
            std.mem.swap(std.ArrayList(Poly2), &uncovered, &next);
            if (uncovered.items.len == 0) return;
        }
    }

    if (!modified) {
        try out.append(alloc, tr);
        return;
    }
    for (uncovered.items) |poly| {
        if (poly.len < 3) continue;
        const p0 = orig + scale(u_axis, poly.pts[0][0]) + scale(v_axis, poly.pts[0][1]);
        var pi: usize = 1;
        while (pi + 1 < poly.len) : (pi += 1) {
            const p1 = orig + scale(u_axis, poly.pts[pi][0]) + scale(v_axis, poly.pts[pi][1]);
            const p2 = orig + scale(u_axis, poly.pts[pi + 1][0]) + scale(v_axis, poly.pts[pi + 1][1]);
            try out.append(alloc, .{ p0, p1, p2 });
        }
    }
}

/// Exact topological exterior-pruning predicate: returns true iff some closed
/// boundary face of `s` intersects the open interior of `tr`. When `center(tr)`
/// is strictly outside `s` and this returns false, convexity of `tr` guarantees
/// `tr` contains zero strictly interior points of `s`.
noinline fn hasInteriorBoundaryHit(s: Shape, tr: Tri, c: *t.Control) !bool {
    const n_tr = normal(tr);
    if (dot(n_tr, n_tr) == 0) return false;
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
                    if (coplanar(tr, face, n_tr) != null or coplanar(tr, .{ face[0], face[2], face[1] }, n_tr) != null) return true;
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
            if (!on_single_edge) return true;
        }
    }
    return false;
}

/// 1-Lipschitz longest-edge branch-and-bound maximization of interior surface
/// distance over an open component's triangles inside `other`'s closed shells.
/// Longest-edge bisection eliminates high aspect ratios in O(log(aspect)) steps,
/// and exact upper bounds guarantee tessellation-independent convergence across
/// arbitrary tolerance thresholds.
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
            const pr = try ray(oth, w, tilt, ctrl);
            if (!pr.inside or pr.grazed) return;
            const d = try surfaceDistance(oth, w, ctrl);
            if (d > eps) {
                best_ptr.* = @max(best_ptr.*, d);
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

    const evalPush = struct {
        fn run(a: std.mem.Allocator, q: *std.PriorityQueue(SubTri, void, SubTri.order), tr: Tri, oth: Shape, box_ob: Box, cap_val: f64, h_tol: f64, best_ptr: *f64, hbox: *Box, ctrl: *t.Control) !void {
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
            if (radius <= eps) return;
            var upper: f64 = radius;
            if (box_ob.contains(Box.point(center))) {
                const pr = try ray(oth, center, tilt, ctrl);
                if (pr.inside and !pr.grazed) {
                    const sd = try surfaceDistanceWithFace(oth, center, ctrl);
                    const d = sd.dist;
                    if (d > eps) {
                        best_ptr.* = @max(best_ptr.*, d);
                        hbox.* = hbox.join(Box.point(center));
                    }
                    upper = d + radius;
                    // Since distance to any convex triangle `face` is convex in R^3,
                    // max_{p in tr} dist(p, face) == max_{k=0..2} dist(tr[k], face)
                    // is a sound, exact upper bound that immediately prunes sheets
                    // parallel to a boundary face with zero subdivisions.
                    if (sd.face) |face| {
                        var face_max_sq: f64 = 0;
                        inline for (0..3) |k| {
                            const df = closestPoint(tr[k], face) - tr[k];
                            face_max_sq = @max(face_max_sq, dot(df, df));
                        }
                        upper = @min(upper, @sqrt(face_max_sq));
                    }
                } else if (!pr.grazed) {
                    if (!(try hasInteriorBoundaryHit(oth, tr, ctrl))) return;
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
                if (upper > best_ptr.* and !(try hasInteriorBoundaryHit(oth, tr, ctrl))) return;
            }
            upper = @min(upper, cap_val);
            const tol_unresolved = h_tol > 0 and best_ptr.* < h_tol and upper >= h_tol;
            const min_gain = if (tol_unresolved) @max(1e-14, h_tol * 1e-12) else @max(1e-6, best_ptr.* * 1e-5);
            if (upper > best_ptr.* + min_gain) {
                try q.push(a, .{ .tri = tr, .upper = upper, .radius = radius });
            }
        }
    }.run;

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
        // Strip coplanar closed boundary faces first so flush sheets (even across
        // triangulation diagonals) vanish at depth 0 while interior portions stay intact.
        seed_tris.clearRetainingCapacity();
        try uncoveredByCoplanarBoundary(alloc, other, tr, &seed_tris, c);
        for (seed_tris.items) |sub| {
            // Seed with closest point to enclosing solid center so stretched blocks
            // (e.g. 100x1x1) hit the exact interior ridge at iteration zero.
            try samplePoint(closestPoint(ob_center, sub), other, ob, &best, hit_box, c);
            try evalPush(alloc, &pq, sub, other, ob, cap, hard_tol, &best, hit_box, c);
        }
    }

    while (pq.pop()) |item| {
        const tol_unresolved = hard_tol > 0 and best < hard_tol and item.upper >= hard_tol;
        const conv_tol = if (tol_unresolved) @max(1e-14, hard_tol * 1e-12) else @max(1e-6, best * 1e-5);
        if (item.upper <= best + conv_tol or (!tol_unresolved and best >= cap - conv_tol)) break;
        // Longest-edge bisection halves the longest dimension every step,
        // eliminating extreme triangle aspect ratios in O(log(aspect)) pops.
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
        try evalPush(alloc, &pq, c0, other, ob, cap, hard_tol, &best, hit_box, c);
        try evalPush(alloc, &pq, c1, other, ob, cap, hard_tol, &best, hit_box, c);
    }
    return best;
}
