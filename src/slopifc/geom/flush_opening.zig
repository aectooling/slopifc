//! Bounded recovery for a single flush prism when clipping the side faces of
//! an extrusion fails. All allocations here use the caller's scratch arena.
const std = @import("std");
const taxonomy = @import("taxonomy.zig");
const vec = @import("vec.zig");
const pure = @import("pure_mesh.zig");
const poly = @import("poly_csg.zig");
const V = taxonomy.Point3;
const Tri = [3]u32;
const invalid = error.InvalidPolygon;

// A cut through two opposing side quads (e.g. a counter with an upstand)
// can defeat clipping when both cutter ends are flush. Preserve every
// other triangle and triangulate the two faces with the opening as a hole.
pub noinline fn cut(a: std.mem.Allocator, mesh: pure.Mesh, ex: taxonomy.Extrude) !poly.PolySolid {
    const n = ex.base_loop.len;
    if (n < 3 or n > 128 or mesh.nt > 32 or mesh.nv > 96) return invalid;
    const sweep = vec.scale(ex.dir, ex.depth);
    var axis: usize = 0;
    for (1..3) |i| {
        if (@abs(sweep[i]) > @abs(sweep[axis])) axis = i;
    }
    for (0..3) |i| {
        if (i != axis and @abs(sweep[i]) > 1e-10) return invalid;
    }
    const rings = try a.alloc(V, n * 2);
    for (ex.base_loop, 0..) |p, i| {
        if (@abs(p[axis] - ex.base_loop[0][axis]) > 1e-10) return invalid;
        for (0..3) |k| {
            rings[i][k] = @as(f32, @floatCast(p[k]));
            rings[i + n][k] = @as(f32, @floatCast(p[k] + sweep[k]));
            if (!std.math.isFinite(rings[i][k]) or !std.math.isFinite(rings[n + i][k])) return invalid;
            if (k != axis and rings[i][k] != rings[i + n][k]) return invalid;
        }
        if (rings[i][axis] != rings[0][axis] or rings[i + n][axis] != rings[n][axis]) return invalid;
    }
    const bounds = poly.Box.of(rings);
    if (bounds.lo[axis] == bounds.hi[axis]) return invalid;
    if (vec.dot(vec.newellNormal(rings[0..n]), sweep) < 0) {
        std.mem.reverse(V, rings[0..n]);
        std.mem.reverse(V, rings[n..]);
    }
    var budget: poly.Budget = .{};
    const verts = try a.alloc(V, mesh.nv + n * 2);
    for (verts[0..mesh.nv], 0..) |*p, i| p.* = .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
    const host = try poly.admit(a, &budget, .{ .verts = verts[0..mesh.nv], .tris = std.mem.bytesAsSlice(Tri, std.mem.sliceAsBytes(mesh.tris)) });
    const full = poly.Box.of(host.verts);
    for (0..3) |k| {
        if (k != axis and (bounds.lo[k] < full.lo[k] or bounds.hi[k] > full.hi[k]))
            return steppedNotch(a, &budget, host, rings[0..n], bounds, axis, k);
    }
    const offset = host.verts.len;
    @memcpy(verts[0..offset], host.verts);
    @memcpy(verts[offset..][0..rings.len], rings);
    var caps: [2][2]Tri = undefined;
    var counts = [_]usize{ 0, 0 };
    var tris: std.ArrayList(Tri) = .empty;
    outer: for (host.tris) |t| {
        const box = poly.Box.of(&.{ verts[t[0]], verts[t[1]], verts[t[2]] });
        for (0..2) |side| {
            const plane = rings[n * side][axis];
            if (box.lo[axis] != plane or box.hi[axis] != plane) continue;
            if (counts[side] >= 2) return invalid;
            caps[side][counts[side]] = t;
            counts[side] += 1;
            continue :outer;
        }
        for (0..3) |k| {
            if (box.lo[k] > bounds.hi[k] or box.hi[k] < bounds.lo[k]) break;
        } else return invalid;
        try tris.append(a, t);
    }
    if (counts[0] != 2 or counts[1] != 2) return invalid;
    for (caps, 0..) |pair, side| {
        const ids = joinFace: for (pair[0], 0..) |x, i| {
            const y = pair[0][(i + 1) % 3];
            for (pair[1], 0..) |z, j| {
                if (z == y and pair[1][(j + 1) % 3] == x) break :joinFace [4]u32{ x, pair[1][(j + 2) % 3], y, pair[0][(i + 2) % 3] };
            }
        } else return invalid;
        const face = [_]V{ verts[ids[0]], verts[ids[1]], verts[ids[2]], verts[ids[3]] };
        const normal = vec.newellUnitNormal(&face) orelse return invalid;
        if ((vec.dot(normal, sweep) > 0) != (side == 1)) return invalid;
        const cap = try pure.triangulateWithHoles(a, &face, &.{rings[n * side ..][0..n]}, normal, null);
        const start = tris.items.len;
        for (cap) |t| {
            var tri: Tri = undefined;
            for (t, 0..) |id, i| tri[i] = if (id < 4) ids[id] else @intCast(offset + n * side + id - 4);
            try tris.append(a, tri);
        }
        improveFlushCap(tris.items[start..], verts, normal);
    }
    for (0..n) |i| {
        const x: u32 = @intCast(offset + i);
        const y: u32 = @intCast(offset + (i + 1) % n);
        const step: u32 = @intCast(n);
        try tris.appendSlice(a, &.{ .{ x, x + step, y + step }, .{ x, y + step, y } });
    }
    const solid = poly.PolySolid{ .verts = verts[0 .. offset + rings.len], .tris = tris.items };
    try poly.validate(a, &budget, solid);
    return solid;
}

// An ear against a long diagonal can have very little altitude. Flip
// adjacent cap triangles only when both stay oriented and the smaller
// area increases. The original boundary and the bore remain unchanged.
fn improveFlushCap(tris: [][3]u32, v: []const V, normal: V) void {
    for (0..4) |_| {
        var changed = false;
        for (tris, 0..) |*t, i| {
            for (tris[i + 1 ..]) |*q| {
                shared: for (t.*, 0..) |x, j| {
                    const y = t.*[(j + 1) % 3];
                    for (q.*, 0..) |k, l| {
                        if (k != y or q.*[(l + 1) % 3] != x) continue;
                        const z = t.*[(j + 2) % 3];
                        const w = q.*[(l + 2) % 3];
                        const ab = vec.sub(v[y], v[x]);
                        const cd = vec.sub(v[w], v[z]);
                        const prev = @min(vec.dot(vec.cross(ab, vec.sub(v[z], v[x])), normal), vec.dot(vec.cross(ab, vec.sub(v[x], v[w])), normal));
                        const next = @min(vec.dot(vec.cross(cd, vec.sub(v[y], v[z])), normal), vec.dot(vec.cross(cd, vec.sub(v[z], v[x])), normal));
                        if (next > prev * 1.0001) {
                            t.* = .{ z, w, y };
                            q.* = .{ w, z, x };
                            changed = true;
                        }
                        break :shared;
                    }
                }
            }
        }
        if (!changed) break;
    }
}

// A convex opening crossing one edge of an L-section can run underneath
// the raised strip. Work in coordinates across the step, along it and up.
// Reuse the original end faces and require the full six-edge section.
noinline fn steppedNotch(a: std.mem.Allocator, budget: *poly.Budget, host: poly.PolySolid, ring: []const V, bounds: poly.Box, axis: usize, across: usize) !poly.PolySolid {
    if (host.verts.len != 12 or host.tris.len != 20) return invalid;
    const along = 3 - axis - across;
    const direction: f64 = if ((axis + 1) % 3 == across) 1 else -1;
    var verts: [12]V = undefined;
    for (&verts, host.verts) |*v, p| v.* = .{ p[across], direction * p[along], p[axis] };
    const region = poly.Box.of(&verts);
    const lo = region.lo;
    const hi = region.hi;
    const z = bounds.lo[axis];
    const top = bounds.hi[axis];
    if (z != lo[2] or top >= hi[2]) return invalid;
    var lip = lo[0];
    for (verts) |p| if (p[0] < hi[0]) {
        lip = @max(lip, p[0]);
    };
    if (lip == lo[0]) return invalid;
    // With twelve welded points, these six pairs account for every corner.
    for (verts) |p| {
        if (p[1] != lo[1] and p[1] != hi[1]) return invalid;
        if (p[2] == z) {
            if (p[0] != lo[0] and p[0] != hi[0]) return invalid;
        } else if (p[2] == top) {
            if (p[0] != lo[0] and p[0] != lip) return invalid;
        } else if (p[2] != hi[2] or (p[0] != lip and p[0] != hi[0])) return invalid;
    }

    const b = try a.alloc(V, ring.len);
    const flat = try a.alloc([2]f64, ring.len);
    for (b, flat, ring) |*dst, *xy, p| {
        dst.* = .{ p[across], direction * p[along], z };
        xy.* = .{ dst[0], dst[1] };
    }
    if (!try pure.requireSimpleLoop(flat)) return invalid;
    const hole = poly.Box.of(b);
    if (hole.lo[1] <= lo[1] or hole.hi[1] >= hi[1]) return invalid;
    const left = hole.lo[0] < lo[0];
    if (left) {
        if (hole.hi[0] <= lo[0] or hole.hi[0] >= lip) return invalid;
    } else if (hole.hi[0] <= hi[0] or hole.lo[0] >= lip or hole.lo[0] <= lo[0]) return invalid;
    const border = if (left) lo[0] else hi[0];
    const back = if (left) hi[0] else lo[0];
    // Convexity gives a single chain inside the footprint. Leave ambiguous
    // tangencies and corners on the boundary to the ordinary fallback.
    for (b) |p| if (p[0] == border) return invalid;
    var path: std.ArrayList(V) = .empty;
    for (b, 0..) |p, i| {
        if ((p[0] < border) != left or (b[(i + 1) % b.len][0] < border) == left) continue;
        for (0..b.len) |j| {
            const s = b[(i + j) % b.len];
            const t = b[(i + j + 1) % b.len];
            if ((s[0] < border) != (t[0] < border)) {
                const py = s[1] + (border - s[0]) / (t[0] - s[0]) * (t[1] - s[1]);
                try path.append(a, .{ border, @as(f32, @floatCast(py)), z });
                if (j > 0) break;
            }
            try path.append(a, t);
        }
        break;
    }
    if (path.items.len < 3) return invalid;
    if (path.items[0][1] > path.items[path.items.len - 1][1]) std.mem.reverse(V, path.items);

    var shape = Patch{ .a = a };
    // Each end must cover the L with four consistently oriented triangles,
    // and each of its six edges must sweep out exactly one quad.
    var faces: [8]usize = @splat(0);
    for (host.tris) |t| {
        const v = [_]V{ verts[t[0]], verts[t[1]], verts[t[2]] };
        const box = poly.Box.of(&v);
        const normal = vec.newellUnitNormal(&v) orelse return invalid;
        if (box.lo[1] == box.hi[1]) {
            const end = box.lo[1] == hi[1];
            if ((normal[1] > 0) != end) return invalid;
            faces[@intFromBool(end)] += 1;
        } else if (box.lo[0] == box.hi[0]) {
            const x = box.lo[0];
            if ((normal[0] > 0) != (x == hi[0])) return invalid;
            faces[if (x == lo[0]) @as(usize, 2) else if (x == lip) @as(usize, 3) else 4] += 1;
            if (x == border or (!left and x == lip)) continue;
        } else if (box.lo[2] == box.hi[2]) {
            const height = box.lo[2];
            if ((normal[2] < 0) != (height == z)) return invalid;
            faces[if (height == z) @as(usize, 5) else if (height == top) @as(usize, 6) else 7] += 1;
            if (height != hi[2]) continue;
        } else return invalid;
        try shape.face(&v, normal);
    }
    for (faces, 0..) |count, i| if (count != if (i < 2) @as(usize, 4) else 2) return invalid;
    const ymin = lo[1];
    const ymax = hi[1];
    const first = path.items[0][1];
    const last = path.items[path.items.len - 1][1];
    const sign: f64 = if (left) -1 else 1;
    const out = V{ sign, 0, 0 };
    if (left) {
        try shape.face(&.{ .{ border, ymin, z }, .{ border, first, z }, .{ border, first, top }, .{ border, ymin, top } }, out);
        try shape.face(&.{ .{ border, last, z }, .{ border, ymax, z }, .{ border, ymax, top }, .{ border, last, top } }, out);
    } else {
        // The opening crosses the outside face and passes under the
        // raised strip. Only straight, perpendicular crossings can use
        // these two split points and the rectangular underside.
        const high = hi[2];
        try shape.face(&.{ .{ border, ymin, z }, .{ border, first, z }, .{ border, first, top }, .{ border, last, top }, .{ border, last, z }, .{ border, ymax, z }, .{ border, ymax, high }, .{ border, ymin, high } }, out);
        try shape.face(&.{ .{ lip, ymin, top }, .{ lip, first, top }, .{ lip, last, top }, .{ lip, ymax, top }, .{ lip, ymax, high }, .{ lip, ymin, high } }, .{ -1, 0, 0 });
        try shape.face(&.{ .{ lip, first, top }, .{ border, first, top }, .{ border, last, top }, .{ lip, last, top } }, .{ 0, 0, -1 });
        if (path.items[1][1] != first or path.items[path.items.len - 2][1] != last or path.items[1][0] >= lip or path.items[path.items.len - 2][0] >= lip) return invalid;
        try path.insert(a, 1, .{ lip, first, z });
        try path.insert(a, path.items.len - 1, .{ lip, last, z });
    }
    // Join the clipped contour to the boundary, keeping a common edge
    // for every pair of adjacent faces, including the lip's underside.
    const size = path.items.len;
    for (path.items[1..], 0..) |p, i| {
        const q = path.items[i];
        try shape.face(&.{ q, p, .{ p[0], p[1], top }, .{ q[0], q[1], top } }, vec.scale(vec.cross(vec.sub(p, q), .{ 0, 0, 1 }), sign));
    }
    try path.appendSlice(a, &.{ .{ border, ymax, z }, .{ back, ymax, z }, .{ back, ymin, z }, .{ border, ymin, z } });
    try shape.face(path.items, .{ 0, 0, -1 });
    path.items.len = if (left) size else size - 1;
    const edge = if (left) border else lip;
    const opposite = if (left) lip else back;
    try path.appendSlice(a, &.{ .{ edge, ymax, top }, .{ opposite, ymax, top }, .{ opposite, ymin, top }, .{ edge, ymin, top } });
    for (path.items) |*p| p[2] = top;
    try shape.face(path.items[if (left) @as(usize, 0) else 1..], .{ 0, 0, 1 });
    for (shape.verts.items) |*p| {
        const local = p.*;
        p[across] = local[0];
        p[along] = direction * local[1];
        p[axis] = local[2];
    }
    return poly.admit(a, budget, .{ .verts = shape.verts.items, .tris = shape.tris.items });
}

const Patch = struct {
    a: std.mem.Allocator,
    verts: std.ArrayList(V) = .empty,
    tris: std.ArrayList([3]u32) = .empty,
    fn face(self: *Patch, vs: []const V, n: V) !void {
        const off = self.verts.items.len;
        const normal = vec.normalize(n) orelse return invalid;
        const ts = try pure.triangulateLoop(self.a, vs, normal);
        if (ts.len != vs.len - 2) return invalid;
        for (ts) |t| {
            const cross = vec.cross(vec.sub(vs[t[1]], vs[t[0]]), vec.sub(vs[t[2]], vs[t[0]]));
            if (!(vec.dot(cross, normal) > 0)) return invalid;
        }
        improveFlushCap(ts, vs, normal);
        try self.verts.appendSlice(self.a, vs);
        for (ts) |t| try self.tris.append(self.a, .{ @intCast(off + t[0]), @intCast(off + t[1]), @intCast(off + t[2]) });
    }
};

fn expectVolume(solid: poly.PolySolid, expected: f64) !void {
    var total: f64 = 0;
    for (solid.tris) |t| total += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]]));
    try std.testing.expectApproxEqAbs(expected, total / 6, 1e-6);
}

test "flush opening cuts opposite side faces of a stepped extrusion" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const profile = [_]V{ .{ 0, 0, 0 }, .{ 0, 4, 0 }, .{ 0, 4, 2 }, .{ 0, 3, 2 }, .{ 0, 3, 1 }, .{ 0, 0, 1 } };
    var host = try pure.tessellateExtrude(a, scratch, &profile, .{ 1, 0, 0 }, 6);
    defer host.deinit();
    var loop = [_]V{ .{ 2, 1, 1 }, .{ 4, 1, 1 }, .{ 4, 2, 1 }, .{ 2, 2, 1 } };
    var ex = taxonomy.Extrude{ .base_loop = &loop, .dir = .{ 0, 0, -1 }, .depth = 1 };
    try expectVolume(try cut(scratch, host, ex), 28);
    ex.depth = 0.75;
    try std.testing.expectError(error.InvalidPolygon, cut(scratch, host, ex));
    ex.depth = 1;
    for (&loop) |*p| p[1] += 1.5;
    try std.testing.expectError(error.InvalidPolygon, cut(scratch, host, ex));
}

test "flush opening across either edge leaves the raised strip intact" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var profile = [_]V{ .{ 0, 0, 0 }, .{ 0, 4, 0 }, .{ 0, 4, 2 }, .{ 0, 3, 2 }, .{ 0, 3, 1 }, .{ 0, 0, 1 } };
    var host = try pure.tessellateExtrude(a, scratch, &profile, .{ 1, 0, 0 }, 6);
    defer host.deinit();
    var loop = [_]V{ .{ 2, -1, 0 }, .{ 4, -1, 0 }, .{ 4, 2, 0 }, .{ 2, 2, 0 } };
    const ex = taxonomy.Extrude{ .base_loop = &loop, .dir = .{ 0, 0, 1 }, .depth = 1 };
    try expectVolume(try cut(scratch, host, ex), 26);
    for (&loop) |*p| p[1] += 3;
    try expectVolume(try cut(scratch, host, ex), 26);
    profile[3][1] = 2.75;
    var sloped = try pure.tessellateExtrude(a, scratch, &profile, .{ 1, 0, 0 }, 6);
    defer sloped.deinit();
    try std.testing.expectError(error.InvalidPolygon, cut(scratch, sloped, ex));
    for (&loop) |*p| p[0] += 2;
    try std.testing.expectError(error.InvalidPolygon, cut(scratch, host, ex));
}
