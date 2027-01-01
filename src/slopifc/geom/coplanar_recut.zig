//! Strictly coplanar diagonal recutting for triangulated planar faces and large
//! extrusion caps.
//!
//! Preserves every vertex, every directed boundary edge, every hole, and every
//! face-material assignment (`tri_faces`). Only manifold interior diagonals
//! between strictly coplanar triangles are flipped, never increasing the count
//! of degenerate (zero-area) binary32 triangles and monotonically improving
//! minimum triangle altitude.

const std = @import("std");
const vec = @import("vec.zig");
const work_mod = @import("work.zig");

const Point3 = vec.Vec3;
const Vec3 = vec.Vec3;

const none = std.math.maxInt(u32);
/// Hard triangle cap so optional recutting keeps memory strictly bounded.
pub const max_mesh_tris: usize = 65536;
/// Maximum altitude in SI metres for a triangle to seed coplanar recutting.
const seed_altitude_metres: f64 = 2.5e-6;
/// Maximum altitude / longest-edge ratio for a triangle to seed recutting
/// (aspect >= 50:1 avoids touching genuinely tiny well-shaped micro-triangles).
const seed_max_aspect: f64 = 0.02;
/// Only flip quads whose minimum altitude is below this SI threshold.
const active_altitude_metres: f64 = 1.0e-5;
/// Strict out-of-plane tolerance in SI metres (and relative to edge length).
const coplanar_tolerance_metres: f64 = 1.0e-9;
const coplanar_tolerance_rel: f64 = 1.0e-9;
/// Minimum cosine between non-degenerate triangle normals in one coplanar patch
/// (~0.0025 degrees). Prevents leaking onto curved surfaces or shallow bevels.
const coplanar_min_cos: f64 = 1.0 - 1.0e-9;
const max_probe_tris: usize = 4096;
const max_patch_tris: usize = 16384;
const max_candidate_planes: usize = 16;

fn mix64(x: u64) u64 {
    var z = x +% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

const DirEdge = struct {
    u: u32,
    v: u32,
    edge: u32,

    fn less(_: void, a: DirEdge, b: DirEdge) bool {
        if (a.u != b.u) return a.u < b.u;
        if (a.v != b.v) return a.v < b.v;
        return a.edge < b.edge;
    }
};

const PosKeyContext = struct {
    pub fn hash(_: @This(), key: [3]u32) u64 {
        const hi = mix64((@as(u64, key[0]) << 32) | key[1]);
        return mix64(hi ^ key[2]);
    }
    pub fn eql(_: @This(), a: [3]u32, b: [3]u32) bool {
        return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
    }
};

const UndirKeyContext = struct {
    pub fn hash(_: @This(), key: u64) u64 {
        return mix64(key);
    }
    pub fn eql(_: @This(), a: u64, b: u64) bool {
        return a == b;
    }
};

fn undirKey(a: u32, b: u32) u64 {
    return (@as(u64, @min(a, b)) << 32) | @max(a, b);
}

fn finitePoint(p: Point3) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]) and std.math.isFinite(p[2]);
}

fn f32Point(p: Point3) Point3 {
    return .{
        @as(f32, @floatCast(p[0])),
        @as(f32, @floatCast(p[1])),
        @as(f32, @floatCast(p[2])),
    };
}

/// Returns true when the triangle's binary32-stored corners have an identically
/// zero cross product (including f32-welded duplicate corners and exact f32
/// collinear triples).
fn f32Cross(a: Point3, b: Point3, c: Point3) Vec3 {
    const qa = f32Point(a);
    const qb = f32Point(b);
    const qc = f32Point(c);
    return vec.cross(vec.sub(qb, qa), vec.sub(qc, qa));
}

fn isZeroVec(v: Vec3) bool {
    return v[0] == 0 and v[1] == 0 and v[2] == 0;
}

/// Guard against ever turning non-degenerate binary32 triangles into flat or
/// inverted ones: never increase the count of zero-area binary32 triangles,
/// and if both input triangles are strictly positive in binary32, require both
/// replacements to remain strictly positive in binary32 as well.
fn preservesF32NonDegeneracy(
    pa: Point3,
    pb: Point3,
    pc: Point3,
    pd: Point3,
    nu: Vec3,
) bool {
    const old_l = f32Cross(pa, pb, pc);
    const old_r = f32Cross(pb, pa, pd);
    const new_l = f32Cross(pa, pd, pc);
    const new_r = f32Cross(pd, pb, pc);

    const flat_before: u8 = @as(u8, @intFromBool(isZeroVec(old_l))) + @intFromBool(isZeroVec(old_r));
    const flat_after: u8 = @as(u8, @intFromBool(isZeroVec(new_l))) + @intFromBool(isZeroVec(new_r));
    if (flat_after > flat_before) return false;

    const dot_old_l = vec.dot(old_l, nu);
    const dot_old_r = vec.dot(old_r, nu);
    if (dot_old_l > 0 and dot_old_r > 0) {
        if (!(vec.dot(new_l, nu) > 0 and vec.dot(new_r, nu) > 0)) return false;
    }
    return true;
}

const TriMetrics = struct {
    normal: Vec3,
    area2: f64,
    longest2: f64,
    alt2: f64,
    valid: bool,
};

fn measureTri(a: Point3, b: Point3, c: Point3) TriMetrics {
    const ab = vec.sub(b, a);
    const ac = vec.sub(c, a);
    const bc = vec.sub(c, b);
    const l2 = @max(vec.dot(ab, ab), @max(vec.dot(ac, ac), vec.dot(bc, bc)));
    if (!std.math.isFinite(l2) or l2 <= 0) {
        return .{ .normal = .{ 0, 0, 0 }, .area2 = 0, .longest2 = 0, .alt2 = 0, .valid = false };
    }
    const n = vec.cross(ab, ac);
    const area2 = vec.dot(n, n);
    if (!std.math.isFinite(area2)) {
        return .{ .normal = .{ 0, 0, 0 }, .area2 = 0, .longest2 = l2, .alt2 = 0, .valid = false };
    }
    return .{
        .normal = n,
        .area2 = area2,
        .longest2 = l2,
        .alt2 = area2 / l2,
        .valid = true,
    };
}

fn measureAt(verts: []const Point3, t: [3]u32) TriMetrics {
    if (t[0] >= verts.len or t[1] >= verts.len or t[2] >= verts.len) {
        return .{ .normal = .{ 0, 0, 0 }, .area2 = 0, .longest2 = 0, .alt2 = 0, .valid = false };
    }
    const a = verts[t[0]];
    const b = verts[t[1]];
    const c = verts[t[2]];
    if (!finitePoint(a) or !finitePoint(b) or !finitePoint(c)) {
        return .{ .normal = .{ 0, 0, 0 }, .area2 = 0, .longest2 = 0, .alt2 = 0, .valid = false };
    }
    return measureTri(a, b, c);
}

/// Signed squared altitude of (a, b, c) projected onto plane normal `nu`.
/// Positive when oriented with `nu`, negative when inverted, zero when flat.
fn signedAlt2Plane(a: Point3, b: Point3, c: Point3, nu: Vec3) struct { alt2: f64, orient: f64 } {
    const ab = vec.sub(b, a);
    const ac = vec.sub(c, a);
    const bc = vec.sub(c, b);
    const l2 = @max(vec.dot(ab, ab), @max(vec.dot(ac, ac), vec.dot(bc, bc)));
    if (!std.math.isFinite(l2) or l2 <= 0) return .{ .alt2 = 0, .orient = 0 };
    const orient = vec.dot(vec.cross(ab, ac), nu);
    if (!std.math.isFinite(orient) or orient == 0) return .{ .alt2 = 0, .orient = 0 };
    const alt2 = (orient * orient) / l2;
    return .{ .alt2 = if (orient > 0) alt2 else -alt2, .orient = orient };
}

fn isCancelled(cancellation: ?*const work_mod.Cancellation) bool {
    return if (cancellation) |token| token.load(.acquire) != 0 else false;
}

/// Fast scale-free screen: returns true only if the mesh is within the triangle
/// cap and at least one triangle has aspect ratio >= 50:1 (`alt <= 0.02 * longest`).
/// Zero allocations.
pub fn hasCandidateFaceted(verts: []const Point3, tris: []const [3]u32) bool {
    if (tris.len < 2 or tris.len > max_mesh_tris or verts.len < 4) return false;
    const aspect2 = seed_max_aspect * seed_max_aspect;
    for (tris) |t| {
        const m = measureAt(verts, t);
        if (m.valid and m.alt2 <= aspect2 * m.longest2) return true;
    }
    return false;
}

const PlaneCandidate = struct {
    ref_ti: u32,
    area2: f64,
    nu: Vec3,
    p_ref: Point3,

    fn greater(_: void, a: PlaneCandidate, b: PlaneCandidate) bool {
        if (a.area2 != b.area2) return a.area2 > b.area2;
        return a.ref_ti < b.ref_ti;
    }
};

/// Recut strictly coplanar interior diagonals in `source_tris` to eliminate
/// sub-micrometre slivers created during polygon triangulation.
/// Returns a newly allocated replacement triangle slice when any diagonal was
/// flipped, or `null` when unchanged (or when skipped due to size/cancellation).
/// `unit_scale` converts `verts` coordinates to SI metres.
pub fn recutFaceted(
    alloc: std.mem.Allocator,
    verts: []const Point3,
    source_tris: []const [3]u32,
    tri_faces: []const u32,
    unit_scale: f64,
    cancellation: ?*const work_mod.Cancellation,
) error{OutOfMemory}!?[][3]u32 {
    if (source_tris.len < 2 or source_tris.len > max_mesh_tris or verts.len < 4) return null;
    if (!std.math.isFinite(unit_scale) or unit_scale <= 0) return null;
    if (isCancelled(cancellation)) return null;
    const nt = source_tris.len;
    const edge_count = std.math.mul(usize, 3, nt) catch return null;
    if (edge_count >= none) return null;

    const inv_scale = 1.0 / unit_scale;
    const seed_alt = seed_altitude_metres * inv_scale;
    const seed_alt2 = seed_alt * seed_alt;
    const active_alt = active_altitude_metres * inv_scale;
    const active_alt2 = active_alt * active_alt;
    const plane_tol = coplanar_tolerance_metres * inv_scale;
    const ref_min_alt = 1.0e-11 * inv_scale;
    const ref_min_alt2 = ref_min_alt * ref_min_alt;
    const normal_check_alt = 1.0e-8 * inv_scale;
    const normal_check_alt2 = normal_check_alt * normal_check_alt;
    const aspect2 = seed_max_aspect * seed_max_aspect;

    // Fast SI-aware pass: confirm at least one real sliver before allocating.
    var has_seed = false;
    for (source_tris) |t| {
        const m = measureAt(verts, t);
        if (m.valid and m.alt2 <= seed_alt2 and m.alt2 <= aspect2 * m.longest2) {
            has_seed = true;
            break;
        }
    }
    if (!has_seed) return null;

    const tris = try alloc.dupe([3]u32, source_tris);
    errdefer alloc.free(tris);
    var total_flips: usize = 0;

    const has_face_ids = tri_faces.len == nt;

    // Map each referenced vertex to its exact binary32 position ID so we never
    // introduce a diagonal that becomes duplicate or zero-length after welding.
    const pos_ids = try alloc.alloc(u32, verts.len);
    defer alloc.free(pos_ids);
    @memset(pos_ids, none);

    var pos_map: std.HashMapUnmanaged([3]u32, u32, PosKeyContext, std.hash_map.default_max_load_percentage) = .empty;
    defer pos_map.deinit(alloc);

    var undir_edges: std.HashMapUnmanaged(u64, u32, UndirKeyContext, std.hash_map.default_max_load_percentage) = .empty;
    defer undir_edges.deinit(alloc);

    const dir_edges = try alloc.alloc(DirEdge, edge_count);
    defer alloc.free(dir_edges);
    var dir_len: usize = 0;

    var seeds: std.ArrayListUnmanaged(u32) = .empty;
    defer seeds.deinit(alloc);

    for (tris, 0..) |t, ti| {
        const m = measureAt(verts, t);
        if (!m.valid) continue;
        if (m.alt2 <= seed_alt2 and m.alt2 <= aspect2 * m.longest2) {
            try seeds.append(alloc, @intCast(ti));
        }

        var pids: [3]u32 = undefined;
        inline for (0..3) |k| {
            const vi = t[k];
            if (pos_ids[vi] == none) {
                const p = verts[vi];
                const q: [3]f32 = .{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) };
                const key: [3]u32 = .{ @bitCast(q[0]), @bitCast(q[1]), @bitCast(q[2]) };
                const entry = try pos_map.getOrPut(alloc, key);
                if (!entry.found_existing) entry.value_ptr.* = pos_map.count() - 1;
                pos_ids[vi] = entry.value_ptr.*;
            }
            pids[k] = pos_ids[vi];
        }
        inline for (0..3) |k| {
            const u = t[k];
            const v = t[(k + 1) % 3];
            if (u != v) {
                dir_edges[dir_len] = .{ .u = u, .v = v, .edge = @intCast(3 * ti + k) };
                dir_len += 1;
            }
            const pu = pids[k];
            const pv = pids[(k + 1) % 3];
            if (pu != pv) {
                const uk = undirKey(pu, pv);
                const e = try undir_edges.getOrPut(alloc, uk);
                e.value_ptr.* = if (e.found_existing) e.value_ptr.* + 1 else 1;
            }
        }
    }
    if (seeds.items.len == 0) {
        alloc.free(tris);
        return null;
    }

    // Build manifold twin half-edges deterministically on exact vertex indices.
    const twins = try alloc.alloc(u32, edge_count);
    defer alloc.free(twins);
    @memset(twins, none);

    const active_edges = dir_edges[0..dir_len];
    std.mem.sortUnstable(DirEdge, active_edges, {}, DirEdge.less);

    var idx: usize = 0;
    while (idx < active_edges.len) {
        const u = active_edges[idx].u;
        const v = active_edges[idx].v;
        var end = idx + 1;
        while (end < active_edges.len and active_edges[end].u == u and active_edges[end].v == v) : (end += 1) {}
        defer idx = end;
        if (end - idx != 1 or u >= v) continue;
        const opp = findUniqueEdge(active_edges, v, u) orelse continue;
        const e = active_edges[idx].edge;
        const ti = e / 3;
        const tj = opp / 3;
        if (ti == tj) continue;
        if (has_face_ids and tri_faces[ti] != tri_faces[tj]) continue;
        twins[e] = opp;
        twins[opp] = e;
    }

    const visited = try alloc.alloc(bool, nt);
    defer alloc.free(visited);
    @memset(visited, false);

    const patch_mark = try alloc.alloc(u32, nt);
    defer alloc.free(patch_mark);
    @memset(patch_mark, 0);
    var stamp: u32 = 0;

    const probe_mark = try alloc.alloc(u32, nt);
    defer alloc.free(probe_mark);
    @memset(probe_mark, 0);
    var probe_stamp: u32 = 0;

    const in_queue = try alloc.alloc(u32, edge_count);
    defer alloc.free(in_queue);
    @memset(in_queue, 0);

    var bfs: std.ArrayListUnmanaged(u32) = .empty;
    defer bfs.deinit(alloc);
    var patch: std.ArrayListUnmanaged(u32) = .empty;
    defer patch.deinit(alloc);
    var ring_buf: std.ArrayListUnmanaged(u32) = .empty;
    defer ring_buf.deinit(alloc);
    var candidates: std.ArrayListUnmanaged(PlaneCandidate) = .empty;
    defer candidates.deinit(alloc);

    var queue_steps: usize = 0;

    for (seeds.items) |st| {
        if (visited[st]) continue;
        if (isCancelled(cancellation)) {
            alloc.free(tris);
            return null;
        }

        const st_t = tris[st];
        const st_m = measureAt(verts, st_t);
        if (!st_m.valid) {
            visited[st] = true;
            continue;
        }
        const st_tol = @max(plane_tol, coplanar_tolerance_rel * @sqrt(st_m.longest2));

        // Probe the manifold neighborhood (expanding through near-flat slivers)
        // and collect every candidate plane that actually contains the seed
        // triangle. Trying distinct planes largest-first prevents a large
        // perpendicular face across a fold from hijacking or marking `visited`
        // on the wrong patch.
        probe_stamp += 1;
        bfs.clearRetainingCapacity();
        candidates.clearRetainingCapacity();
        try bfs.append(alloc, st);
        probe_mark[st] = probe_stamp;
        var head: usize = 0;
        while (head < bfs.items.len and bfs.items.len < max_probe_tris) : (head += 1) {
            const cur = bfs.items[head];
            const cm = measureAt(verts, tris[cur]);
            if (cm.valid and cm.area2 > 0 and cm.alt2 > ref_min_alt2) {
                const len = @sqrt(cm.area2);
                if (std.math.isFinite(len) and len > 0) {
                    const nu = vec.scale(cm.normal, 1.0 / len);
                    const p_ref = verts[tris[cur][0]];
                    const d0 = @abs(vec.dot(vec.sub(verts[st_t[0]], p_ref), nu));
                    const d1 = @abs(vec.dot(vec.sub(verts[st_t[1]], p_ref), nu));
                    const d2 = @abs(vec.dot(vec.sub(verts[st_t[2]], p_ref), nu));
                    const orient_ok = if (st_m.alt2 > normal_check_alt2)
                        vec.dot(st_m.normal, nu) >= coplanar_min_cos * @sqrt(st_m.area2)
                    else
                        true;
                    if (d0 <= st_tol and d1 <= st_tol and d2 <= st_tol and orient_ok) {
                        try candidates.append(alloc, .{
                            .ref_ti = cur,
                            .area2 = cm.area2,
                            .nu = nu,
                            .p_ref = p_ref,
                        });
                    }
                }
            }
            if (cur == st or !cm.valid or cm.alt2 <= seed_alt2) {
                for (0..3) |k| {
                    const tw = twins[3 * cur + k];
                    if (tw == none) continue;
                    const nb = tw / 3;
                    if (visited[nb] or probe_mark[nb] == probe_stamp) continue;
                    probe_mark[nb] = probe_stamp;
                    try bfs.append(alloc, nb);
                }
            }
        }
        if (candidates.items.len == 0) {
            visited[st] = true;
            continue;
        }
        std.mem.sortUnstable(PlaneCandidate, candidates.items, {}, PlaneCandidate.greater);

        // Deduplicate distinct plane normals (keeping largest-area representative)
        // and try each until a coplanar patch contains `st` and improves it.
        var tried_normals: [max_candidate_planes]Vec3 = undefined;
        var tried_count: usize = 0;
        var resolved_seed = false;

        for (candidates.items) |cand| {
            var dup_plane = false;
            for (tried_normals[0..tried_count]) |prev_nu| {
                if (vec.dot(prev_nu, cand.nu) >= 1.0 - 1.0e-6) {
                    dup_plane = true;
                    break;
                }
            }
            if (dup_plane) continue;
            if (tried_count >= max_candidate_planes) break;
            tried_normals[tried_count] = cand.nu;
            tried_count += 1;

            const nu = cand.nu;
            const p_ref = cand.p_ref;

            // Flood-fill strictly coplanar triangles from cand.ref_ti.
            stamp += 1;
            patch.clearRetainingCapacity();
            try patch.append(alloc, cand.ref_ti);
            patch_mark[cand.ref_ti] = stamp;
            head = 0;
            while (head < patch.items.len and patch.items.len < max_patch_tris) : (head += 1) {
                const cur = patch.items[head];
                for (0..3) |k| {
                    const tw = twins[3 * cur + k];
                    if (tw == none) continue;
                    const nb = tw / 3;
                    if (visited[nb] or patch_mark[nb] == stamp) continue;
                    const nb_t = tris[nb];
                    const nb_m = measureAt(verts, nb_t);
                    if (!nb_m.valid) continue;
                    const tol = @max(plane_tol, coplanar_tolerance_rel * @sqrt(nb_m.longest2));
                    const d0 = @abs(vec.dot(vec.sub(verts[nb_t[0]], p_ref), nu));
                    const d1 = @abs(vec.dot(vec.sub(verts[nb_t[1]], p_ref), nu));
                    const d2 = @abs(vec.dot(vec.sub(verts[nb_t[2]], p_ref), nu));
                    if (d0 > tol or d1 > tol or d2 > tol) continue;
                    if (nb_m.alt2 > normal_check_alt2) {
                        const nl = @sqrt(nb_m.area2);
                        if (!(vec.dot(nb_m.normal, nu) >= coplanar_min_cos * nl)) continue;
                    }
                    patch_mark[nb] = stamp;
                    try patch.append(alloc, nb);
                }
            }

            // Never mark triangles visited if this patch does not contain the seed.
            if (patch_mark[st] != stamp or patch.items.len < 2) continue;

            // Flip interior diagonals in `patch` to monotonically maximize min altitude.
            const cap = 3 * patch.items.len + 1;
            try ring_buf.resize(alloc, cap);
            const ring = ring_buf.items;
            var qhead: usize = 0;
            var qtail: usize = 0;
            for (patch.items) |ti| {
                for (0..3) |k| {
                    const e: u32 = @intCast(3 * ti + k);
                    const tw = twins[e];
                    if (tw != none and patch_mark[tw / 3] == stamp and e < tw) {
                        ring[qtail] = e;
                        qtail += 1;
                        in_queue[e] = stamp;
                    }
                }
            }

            const max_flips = 128 * patch.items.len + 64;
            var flips: usize = 0;
            while (qhead != qtail and flips < max_flips) {
                queue_steps += 1;
                if ((queue_steps & 1023) == 0 and isCancelled(cancellation)) {
                    alloc.free(tris);
                    return null;
                }
                const e = ring[qhead];
                qhead += 1;
                if (qhead == cap) qhead = 0;
                in_queue[e] = 0;
                const f = twins[e];
                if (f == none) continue;
                const i = e / 3;
                const j = f / 3;
                if (patch_mark[i] != stamp or patch_mark[j] != stamp) continue;
                const ei = e % 3;
                const ej = f % 3;
                const a = tris[i][ei];
                const b = tris[i][(ei + 1) % 3];
                const c = tris[i][(ei + 2) % 3];
                const d = tris[j][(ej + 2) % 3];
                if (c == d) continue;
                const pc_id = pos_ids[c];
                const pd_id = pos_ids[d];
                if (pc_id == pd_id) continue;

                const old_i = signedAlt2Plane(verts[a], verts[b], verts[c], nu);
                const old_j = signedAlt2Plane(verts[b], verts[a], verts[d], nu);
                const before_min = @min(old_i.alt2, old_j.alt2);
                if (before_min >= active_alt2) continue;

                const cd_key = undirKey(pc_id, pd_id);
                if (undir_edges.get(cd_key)) |cnt| if (cnt != 0) continue;

                const new_l = signedAlt2Plane(verts[a], verts[d], verts[c], nu);
                const new_r = signedAlt2Plane(verts[d], verts[b], verts[c], nu);
                if (new_l.orient <= 0 or new_r.orient <= 0) continue;

                const after_min = @min(new_l.alt2, new_r.alt2);
                if (before_min <= 0) {
                    if (after_min <= 0) continue;
                } else {
                    if (!(after_min > before_min * 1.001)) continue;
                }

                // Strict guard: never increase binary32 zero-area triangles or
                // flip positive binary32 triangles to zero/reversed.
                if (!preservesF32NonDegeneracy(verts[a], verts[b], verts[c], verts[d], nu)) continue;

                flips += 1;
                total_flips += 1;
                const ab_key = undirKey(pos_ids[a], pos_ids[b]);
                if (undir_edges.getPtr(ab_key)) |cnt| {
                    if (cnt.* >= 2) cnt.* -= 2 else cnt.* = 0;
                }
                const cd_entry = try undir_edges.getOrPut(alloc, cd_key);
                cd_entry.value_ptr.* = if (cd_entry.found_existing) cd_entry.value_ptr.* + 2 else 2;

                const bc = twins[3 * i + (ei + 1) % 3];
                const ca = twins[3 * i + (ei + 2) % 3];
                const ad = twins[3 * j + (ej + 1) % 3];
                const db = twins[3 * j + (ej + 2) % 3];

                tris[i] = .{ a, d, c };
                tris[j] = .{ d, b, c };

                twins[3 * i + 0] = ad;
                twins[3 * i + 1] = 3 * j + 2;
                twins[3 * i + 2] = ca;
                twins[3 * j + 0] = db;
                twins[3 * j + 1] = bc;
                twins[3 * j + 2] = 3 * i + 1;

                const updated = [4]struct { edge: u32, twin: u32 }{
                    .{ .edge = 3 * i + 0, .twin = ad },
                    .{ .edge = 3 * i + 2, .twin = ca },
                    .{ .edge = 3 * j + 0, .twin = db },
                    .{ .edge = 3 * j + 1, .twin = bc },
                };
                for (updated) |u| {
                    if (u.twin == none) continue;
                    twins[u.twin] = u.edge;
                    if (patch_mark[u.twin / 3] == stamp and in_queue[u.edge] != stamp) {
                        ring[qtail] = u.edge;
                        qtail += 1;
                        if (qtail == cap) qtail = 0;
                        in_queue[u.edge] = stamp;
                    }
                }
            }

            if (flips > 0) {
                for (patch.items) |ti| visited[ti] = true;
                resolved_seed = true;
                break;
            }
        }
        if (!resolved_seed) visited[st] = true;
    }

    if (total_flips == 0) {
        alloc.free(tris);
        return null;
    }
    return tris;
}

fn findUniqueEdge(edges: []const DirEdge, u: u32, v: u32) ?u32 {
    var lo: usize = 0;
    var hi: usize = edges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = edges[mid];
        if (e.u < u or (e.u == u and e.v < v)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if (lo >= edges.len or edges[lo].u != u or edges[lo].v != v) return null;
    if (lo + 1 < edges.len and edges[lo + 1].u == u and edges[lo + 1].v == v) return null;
    return edges[lo].edge;
}

/// Recut cap diagonals of a large simple extrusion (`loop.len > 128`, beyond
/// `pure_mesh.widenCaps`) BEFORE MeshBuilder, normals, and `requireSolid` run.
/// Every flip must be strictly admitted by the original f64 outline AND both
/// binary32-stored caps (`loop` and `loop + sweep`) without creating flat f32
/// triangles.
pub fn recutLargeCap(
    alloc: std.mem.Allocator,
    loop: []const Point3,
    normal: Vec3,
    sweep: Vec3,
    cap_tris: [][3]u32,
) error{OutOfMemory}!void {
    const n = loop.len;
    if (n <= 128 or n > max_patch_tris or cap_tris.len != n - 2) return;
    const cap_count = cap_tris.len;
    const edge_count = 3 * cap_count;

    // Determine loop extent and orient normal to match cap_tris winding.
    var extent2: f64 = 0;
    for (loop) |p| {
        if (!finitePoint(p)) return;
        const d = vec.sub(p, loop[0]);
        extent2 = @max(extent2, vec.dot(d, d));
    }
    if (!std.math.isFinite(extent2) or extent2 <= 0) return;

    var orient_sum: f64 = 0;
    for (cap_tris) |t| {
        if (t[0] >= n or t[1] >= n or t[2] >= n) return;
        orient_sum += vec.dot(vec.cross(vec.sub(loop[t[1]], loop[t[0]]), vec.sub(loop[t[2]], loop[t[0]])), normal);
    }
    if (!std.math.isFinite(orient_sum) or orient_sum == 0) return;
    const nu = if (orient_sum > 0) normal else vec.scale(normal, -1.0);

    // Scale-invariant trigger matching thin cap needles on >128-vertex profiles.
    const seed_alt2 = (5.0e-5 * 5.0e-5) * extent2;
    const active_alt2 = (2.0e-4 * 2.0e-4) * extent2;
    const aspect2 = seed_max_aspect * seed_max_aspect;

    var has_seed = false;
    for (cap_tris) |t| {
        const m = measureTri(loop[t[0]], loop[t[1]], loop[t[2]]);
        if (m.valid and m.alt2 <= seed_alt2 and m.alt2 <= aspect2 * m.longest2) {
            has_seed = true;
            break;
        }
    }
    if (!has_seed) return;

    const stored = try alloc.alloc(Point3, 2 * n);
    defer alloc.free(stored);
    for (loop, stored[0..n], stored[n..]) |p, *b, *t| {
        const top = vec.add(p, sweep);
        b.* = f32Point(p);
        t.* = f32Point(top);
        if (!finitePoint(b.*) or !finitePoint(t.*)) return;
    }
    const base_f32 = stored[0..n];
    const top_f32 = stored[n..];

    const dir_edges = try alloc.alloc(DirEdge, edge_count);
    defer alloc.free(dir_edges);
    var undir_edges: std.HashMapUnmanaged(u64, u32, UndirKeyContext, std.hash_map.default_max_load_percentage) = .empty;
    defer undir_edges.deinit(alloc);

    for (cap_tris, 0..) |t, k| {
        inline for (0..3) |s| {
            const u = t[s];
            const v = t[(s + 1) % 3];
            dir_edges[3 * k + s] = .{ .u = u, .v = v, .edge = @intCast(3 * k + s) };
            const uk = undirKey(u, v);
            const e = try undir_edges.getOrPut(alloc, uk);
            e.value_ptr.* = if (e.found_existing) e.value_ptr.* + 1 else 1;
        }
    }

    const twins = try alloc.alloc(u32, edge_count);
    defer alloc.free(twins);
    @memset(twins, none);

    std.mem.sortUnstable(DirEdge, dir_edges, {}, DirEdge.less);
    var idx: usize = 0;
    while (idx < dir_edges.len) {
        const u = dir_edges[idx].u;
        const v = dir_edges[idx].v;
        var end = idx + 1;
        while (end < dir_edges.len and dir_edges[end].u == u and dir_edges[end].v == v) : (end += 1) {}
        defer idx = end;
        if (end - idx != 1 or u >= v) continue;
        const opp = findUniqueEdge(dir_edges, v, u) orelse continue;
        const e = dir_edges[idx].edge;
        if (e / 3 == opp / 3) continue;
        twins[e] = opp;
        twins[opp] = e;
    }

    const in_queue = try alloc.alloc(bool, edge_count);
    defer alloc.free(in_queue);
    @memset(in_queue, false);
    const cap = edge_count + 1;
    const ring = try alloc.alloc(u32, cap);
    defer alloc.free(ring);
    var qhead: usize = 0;
    var qtail: usize = 0;

    for (0..edge_count) |e| {
        const tw = twins[e];
        if (tw != none and e < tw) {
            ring[qtail] = @intCast(e);
            qtail += 1;
            in_queue[e] = true;
        }
    }

    const max_flips = 128 * cap_count + 64;
    var flips: usize = 0;
    while (qhead != qtail and flips < max_flips) {
        const e = ring[qhead];
        qhead += 1;
        if (qhead == cap) qhead = 0;
        in_queue[e] = false;
        const f = twins[e];
        if (f == none) continue;
        const i = e / 3;
        const j = f / 3;
        const ei = e % 3;
        const ej = f % 3;
        const a = cap_tris[i][ei];
        const b = cap_tris[i][(ei + 1) % 3];
        const c = cap_tris[i][(ei + 2) % 3];
        const d = cap_tris[j][(ej + 2) % 3];
        if (c == d) continue;

        const old_bi = signedAlt2Plane(base_f32[a], base_f32[b], base_f32[c], nu);
        const old_bj = signedAlt2Plane(base_f32[b], base_f32[a], base_f32[d], nu);
        const old_ti = signedAlt2Plane(top_f32[a], top_f32[b], top_f32[c], nu);
        const old_tj = signedAlt2Plane(top_f32[b], top_f32[a], top_f32[d], nu);
        const before_min = @min(@min(old_bi.alt2, old_bj.alt2), @min(old_ti.alt2, old_tj.alt2));
        if (before_min >= active_alt2) continue;

        const cd_key = undirKey(c, d);
        if (undir_edges.get(cd_key)) |cnt| if (cnt != 0) continue;

        // Require strict positive orientation on both stored f32 caps and f64 loop.
        const new_bl = signedAlt2Plane(base_f32[a], base_f32[d], base_f32[c], nu);
        const new_br = signedAlt2Plane(base_f32[d], base_f32[b], base_f32[c], nu);
        if (new_bl.orient <= 0 or new_br.orient <= 0) continue;
        const new_tl = signedAlt2Plane(top_f32[a], top_f32[d], top_f32[c], nu);
        const new_tr = signedAlt2Plane(top_f32[d], top_f32[b], top_f32[c], nu);
        if (new_tl.orient <= 0 or new_tr.orient <= 0) continue;
        const fl = signedAlt2Plane(loop[a], loop[d], loop[c], nu);
        const fr = signedAlt2Plane(loop[d], loop[b], loop[c], nu);
        if (fl.orient <= 0 or fr.orient <= 0) continue;

        const after_min = @min(@min(new_bl.alt2, new_br.alt2), @min(new_tl.alt2, new_tr.alt2));
        if (before_min <= 0) {
            if (after_min <= 0) continue;
        } else {
            if (!(after_min > before_min * 1.001)) continue;
        }

        flips += 1;
        const ab_key = undirKey(a, b);
        if (undir_edges.getPtr(ab_key)) |cnt| {
            if (cnt.* >= 2) cnt.* -= 2 else cnt.* = 0;
        }
        const cd_entry = try undir_edges.getOrPut(alloc, cd_key);
        cd_entry.value_ptr.* = if (cd_entry.found_existing) cd_entry.value_ptr.* + 2 else 2;

        const bc = twins[3 * i + (ei + 1) % 3];
        const ca = twins[3 * i + (ei + 2) % 3];
        const ad = twins[3 * j + (ej + 1) % 3];
        const db = twins[3 * j + (ej + 2) % 3];

        cap_tris[i] = .{ a, d, c };
        cap_tris[j] = .{ d, b, c };

        twins[3 * i + 0] = ad;
        twins[3 * i + 1] = 3 * j + 2;
        twins[3 * i + 2] = ca;
        twins[3 * j + 0] = db;
        twins[3 * j + 1] = bc;
        twins[3 * j + 2] = 3 * i + 1;

        const updated = [4]struct { edge: u32, twin: u32 }{
            .{ .edge = 3 * i + 0, .twin = ad },
            .{ .edge = 3 * i + 2, .twin = ca },
            .{ .edge = 3 * j + 0, .twin = db },
            .{ .edge = 3 * j + 1, .twin = bc },
        };
        for (updated) |u| {
            if (u.twin == none) continue;
            twins[u.twin] = u.edge;
            if (!in_queue[u.edge]) {
                ring[qtail] = u.edge;
                qtail += 1;
                if (qtail == cap) qtail = 0;
                in_queue[u.edge] = true;
            }
        }
    }
}

test "recutFaceted eliminates fan slivers on a subdivided narrow planar strip" {
    const a = std.testing.allocator;
    const half_n = 40;
    const total = 2 * half_n;
    var verts: [total]Point3 = undefined;
    for (0..half_n) |i| {
        const x = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(half_n - 1));
        verts[i] = .{ x, 0.0, 0.0 };
        verts[total - 1 - i] = .{ x, 0.01, 0.0 };
    }
    var tris: [total - 2][3]u32 = undefined;
    for (0..total - 2) |i| {
        tris[i] = .{ 0, @intCast(i + 1), @intCast(i + 2) };
    }
    const recut = (try recutFaceted(a, &verts, &tris, &.{}, 0.001, null)).?;
    defer a.free(recut);
    const nu = Vec3{ 0, 0, 1 };
    var min_alt_m: f64 = std.math.inf(f64);
    for (recut) |t| {
        const s = signedAlt2Plane(verts[t[0]], verts[t[1]], verts[t[2]], nu);
        try std.testing.expect(s.orient > 0);
        min_alt_m = @min(min_alt_m, @sqrt(s.alt2) * 0.001);
    }
    try std.testing.expect(min_alt_m > 5e-6);
}

test "recutFaceted unzips a collinear fan along a subdivided straight edge" {
    const a = std.testing.allocator;
    const verts = [_]Point3{
        .{ 0.0, 0.0, 0.0 },
        .{ 0.01, 0.0, 0.0 },
        .{ 0.02, 0.0, 0.0 },
        .{ 0.03, 0.0, 0.0 },
        .{ 0.04, 0.0, 0.0 },
        .{ 0.02, 0.1, 0.0 },
    };
    const tris = [_][3]u32{
        .{ 0, 1, 2 },
        .{ 0, 2, 3 },
        .{ 0, 3, 4 },
        .{ 0, 4, 5 },
    };
    const recut = (try recutFaceted(a, &verts, &tris, &.{}, 1.0, null)).?;
    defer a.free(recut);
    const nu = Vec3{ 0, 0, 1 };
    for (recut) |t| {
        const s = signedAlt2Plane(verts[t[0]], verts[t[1]], verts[t[2]], nu);
        try std.testing.expect(s.orient > 0);
        try std.testing.expect(@sqrt(s.alt2) > 5e-3);
    }
}

test "recutFaceted fixes a subdivided-edge sliver bordered by deep perpendicular folds" {
    const a = std.testing.allocator;
    // Sliver (0,1,2) plus its coplanar neighbor (2,0,3) on z=0, bordered by
    // 5 m perpendicular wall triangles on its two short edges (0,1) and (1,2).
    for ([_]f64{ 0.0, 1e-7 }) |sliver_alt| {
        const verts = [_]Point3{
            .{ 0.0, 0.0, 0.0 },
            .{ 0.5, -sliver_alt, 0.0 },
            .{ 1.0, 0.0, 0.0 },
            .{ 0.5, 0.5, 0.0 },
            .{ 0.25, -sliver_alt, -5.0 },
            .{ 0.75, -sliver_alt, -5.0 },
        };
        const tris = [_][3]u32{
            .{ 0, 1, 2 },
            .{ 0, 2, 3 },
            .{ 1, 0, 4 },
            .{ 2, 1, 5 },
        };
        const recut = (try recutFaceted(a, &verts, &tris, &.{}, 1.0, null)).?;
        defer a.free(recut);
        // The two perpendicular wall triangles must remain untouched, while
        // the z=0 pair flips diagonal (0,2) -> (1,3).
        try std.testing.expectEqual(tris[2], recut[2]);
        try std.testing.expectEqual(tris[3], recut[3]);
        const nu = Vec3{ 0, 0, 1 };
        for (recut[0..2]) |t| {
            const s = signedAlt2Plane(verts[t[0]], verts[t[1]], verts[t[2]], nu);
            try std.testing.expect(s.orient > 0);
            try std.testing.expect(@sqrt(s.alt2) > 0.2);
        }
    }
}

test "recutFaceted never increases binary32 zero-area triangles" {
    const a = std.testing.allocator;
    // Four vertices in a plane where a, b, d quantize onto the same binary32
    // line y=1.0 while c sits in an adjacent binary32 bin. Flipping (a,b) to
    // (c,d) would turn a non-flat f32 triangle into a flat one if unguarded.
    const verts = [_]Point3{
        .{ 0.0, 1.0, 0.0 },
        .{ 0.002, 1.0 + 2e-8, 0.0 },
        .{ 0.001, 1.0 + 2e-7, 0.0 },
        .{ 0.001, 1.0 - 2e-8, 0.0 },
    };
    const tris = [_][3]u32{ .{ 0, 1, 2 }, .{ 1, 0, 3 } };
    var flat_before: usize = 0;
    for (tris) |t| if (isZeroVec(f32Cross(verts[t[0]], verts[t[1]], verts[t[2]]))) {
        flat_before += 1;
    };
    if (try recutFaceted(a, &verts, &tris, &.{}, 1.0, null)) |recut| {
        defer a.free(recut);
        var flat_after: usize = 0;
        for (recut) |t| if (isZeroVec(f32Cross(verts[t[0]], verts[t[1]], verts[t[2]]))) {
            flat_after += 1;
        };
        try std.testing.expect(flat_after <= flat_before);
    }
}

test "recutFaceted never crosses creases, face-color boundaries, or non-manifold edges" {
    const a = std.testing.allocator;
    const verts_crease = [_]Point3{
        .{ 0.0, 0.0, 0.0 },
        .{ 1.0, 0.0, 0.0 },
        .{ 0.5, 1e-7, 0.0 },
        .{ 0.5, -1.0, 2e-3 },
    };
    const orig = [_][3]u32{ .{ 0, 1, 2 }, .{ 1, 0, 3 } };
    try std.testing.expectEqual(@as(?[][3]u32, null), try recutFaceted(a, &verts_crease, &orig, &.{}, 1.0, null));

    const verts_flat = [_]Point3{
        .{ 0.0, 0.0, 0.0 },
        .{ 1.0, 0.0, 0.0 },
        .{ 0.5, 1e-7, 0.0 },
        .{ 0.5, -1.0, 0.0 },
    };
    const face_ids = [_]u32{ 0, 1 };
    try std.testing.expectEqual(@as(?[][3]u32, null), try recutFaceted(a, &verts_flat, &orig, &face_ids, 1.0, null));

    const verts_nm = [_]Point3{
        .{ 0.0, 0.0, 0.0 },
        .{ 1.0, 0.0, 0.0 },
        .{ 0.5, 1e-7, 0.0 },
        .{ 0.5, -1.0, 0.0 },
        .{ 0.5, -2.0, 0.0 },
    };
    const orig_nm = [_][3]u32{ .{ 0, 1, 2 }, .{ 1, 0, 3 }, .{ 1, 0, 4 } };
    try std.testing.expectEqual(@as(?[][3]u32, null), try recutFaceted(a, &verts_nm, &orig_nm, &.{}, 1.0, null));

    // Respects cancellation immediately.
    var cancelled = work_mod.Cancellation.init(1);
    try std.testing.expectEqual(@as(?[][3]u32, null), try recutFaceted(a, &verts_flat, &orig, &.{}, 1.0, &cancelled));
}

test "recutLargeCap improves thin cap triangles on loops exceeding 128 vertices" {
    const a = std.testing.allocator;
    const n: usize = 160;
    const cap_count = n - 2;
    var loop: [n]Point3 = undefined;
    const half = n / 2;
    for (0..half) |i| {
        const x = 0.01 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(half - 1));
        loop[i] = .{ x, 0.0, 0.0 };
        loop[n - 1 - i] = .{ x, 0.001, 0.0 };
    }
    var cap_tris: [cap_count][3]u32 = undefined;
    for (0..cap_count) |k| {
        cap_tris[k] = .{ 0, @intCast(k + 1), @intCast(k + 2) };
    }
    const normal = Vec3{ 0, 0, 1 };
    const sweep = Vec3{ 0, 0, 1.0 };
    try recutLargeCap(a, &loop, normal, sweep, &cap_tris);

    for (cap_tris) |t| {
        const sb = signedAlt2Plane(f32Point(loop[t[0]]), f32Point(loop[t[1]]), f32Point(loop[t[2]]), normal);
        const st = signedAlt2Plane(f32Point(vec.add(loop[t[0]], sweep)), f32Point(vec.add(loop[t[1]], sweep)), f32Point(vec.add(loop[t[2]], sweep)), normal);
        try std.testing.expect(sb.orient > 0 and st.orient > 0);
        // Active threshold is 2e-4 * extent (~2e-6 m for 0.01 m rectangle).
        try std.testing.expect(@sqrt(sb.alt2) >= 2.0e-6);
        try std.testing.expect(@sqrt(st.alt2) >= 2.0e-6);
    }
}

test "recutFaceted preserves directed boundary edges, total area, and skips clean meshes" {
    const a = std.testing.allocator;
    const sq_v = [_]Point3{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } };
    const sq_t = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
    try std.testing.expect(!hasCandidateFaceted(&sq_v, &sq_t));
    try std.testing.expectEqual(@as(?[][3]u32, null), try recutFaceted(a, &sq_v, &sq_t, &.{}, 1.0, null));

    const half_n = 20;
    const total = 2 * half_n;
    var verts: [total]Point3 = undefined;
    for (0..half_n) |i| {
        const x = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(half_n - 1));
        verts[i] = .{ x, 0.0, 0.0 };
        verts[total - 1 - i] = .{ x, 0.01, 0.0 };
    }
    var tris: [total - 2][3]u32 = undefined;
    for (0..total - 2) |i| tris[i] = .{ 0, @intCast(i + 1), @intCast(i + 2) };

    const recut = (try recutFaceted(a, &verts, &tris, &.{}, 0.001, null)).?;
    defer a.free(recut);
    try std.testing.expectEqual(tris.len, recut.len);

    var balance = std.AutoHashMap(u64, i32).init(a);
    defer balance.deinit();
    var area2_before: f64 = 0;
    var area2_after: f64 = 0;
    for (tris) |t| area2_before += vec.cross(vec.sub(verts[t[1]], verts[t[0]]), vec.sub(verts[t[2]], verts[t[0]]))[2];
    for (recut) |t| {
        area2_after += vec.cross(vec.sub(verts[t[1]], verts[t[0]]), vec.sub(verts[t[2]], verts[t[0]]))[2];
        for (0..3) |k| {
            const u = t[k];
            const v = t[(k + 1) % 3];
            const key = undirKey(u, v);
            const gop = try balance.getOrPut(key);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += if (u < v) @as(i32, 1) else @as(i32, -1);
        }
    }
    try std.testing.expectApproxEqRel(area2_before, area2_after, 1e-12);
    var boundary_edges: usize = 0;
    var it = balance.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != 0) {
            try std.testing.expect(@abs(entry.value_ptr.*) == 1);
            boundary_edges += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, total), boundary_edges);
}
