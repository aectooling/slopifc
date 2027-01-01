//! Certify a triangulation before replacing a multiply bounded IFC face.
//! A repeated bridge point is the *same* source vertex. Every directed
//! boundary must survive once and each new edge must cancel exactly once.
const std = @import("std");
const vec = @import("vec.zig");
const mapping = @import("mapping.zig");
const planarity = @import("face_planarity.zig");
const V3 = [3]f64;
const Allocator = std.mem.Allocator;
const Pair = [2]u32;
const Tri = [3]u32;

pub const Cut = struct {
    refs: []const u64,
    triangles: []const Tri,
    internal: []const Pair,
    divisions: []const Division = &.{},
    seam: bool = false,
    canceled: []const Pair = &.{},
};

fn insert(edges: *std.AutoHashMapUnmanaged(Pair, void), a: Allocator, from: u32, to: u32) !bool {
    return !(try edges.getOrPut(a, .{ from, to })).found_existing;
}

pub fn split(file: *const @import("../parser/parser.zig").IfcFile, arena: Allocator, bounds: []const u64, precision: f64) !?Cut {
    if (bounds.len == 0 or bounds.len > 64) return null;
    var ids: [512]u64 = undefined;
    var xyz: [512]V3 = undefined;
    var rings: [64][]const V3 = undefined;
    var n: usize = 0;
    for (bounds, 0..) |id, i| {
        const entity = file.byId(id) orelse return null;
        if (!entity.isType("IFCFACEBOUND") and !entity.isType("IFCFACEOUTERBOUND")) return null;
        const bound = mapping.faceBoundAt(file, id) orelse return null;
        if (bounds.len > 1 and bound.outer != (i == 0)) return null;
        const orientation = if (file.faceOuterBoundAt(id)) |b| b.orientation else entity.enumAt(1) orelse return null;
        if (!std.ascii.eqlIgnoreCase(orientation, ".T.") and !std.ascii.eqlIgnoreCase(orientation, ".F.")) return null;
        const refs = file.polyLoopAt(bound.loop_id) orelse return null;
        if (refs.len < 3 or refs.len > ids.len - n) return null;
        rings[i] = xyz[n..][0..refs.len];
        for (0..refs.len) |j| {
            const ref = refs[if (bound.forward) j else refs.len - 1 - j];
            const point = file.cartesianPointAt(ref) orelse return null;
            if (point.n != 3) return null;
            for (point.c) |v| if (!std.math.isFinite(v)) return null;
            xyz[n] = point.c;
            ids[n] = ref;
            n += 1;
        }
    }
    const outer = rings[0];
    const holes = rings[1..bounds.len];
    const warped = planarity.deviation(outer, holes).lower_bound > precision * (1 + 1e-10);
    if (!warped and (holes.len == 0 or n > 64)) return null;
    const normal = vec.newellUnitNormal(outer) orelse return null;
    // Directed-edge cancellation alone also certifies a second filled
    // island. Explicit holes must subtract area in this projection.
    for (holes) |hole| if (!(vec.dot(normal, vec.newellUnitNormal(hole) orelse return null) < 0)) return null;
    var scratch = std.heap.ArenaAllocator.init(file.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (!warped) return contactCut(a, arena, ids[0..n], xyz[0..n], rings[0..bounds.len], normal, false);
    var vertices: std.ArrayList(V3) = .empty;
    var tris: std.ArrayList(Tri) = .empty;
    if (holes.len == 0) {
        const single = try mapping.splitWarpedRing(a, outer, precision) orelse return contactCut(a, arena, ids[0..n], xyz[0..n], rings[0..bounds.len], normal, true);
        try tris.appendSlice(a, single);
        try vertices.appendSlice(a, outer);
    } else {
        mapping.appendPolygonWithHoles(a, &vertices, &tris, outer, holes, null, null) catch |err| switch (err) {
            error.GeometryTooLarge => return null,
            else => return err,
        };
    }
    if (tris.items.len != n + 2 * holes.len - 2) return null;
    // Each vertex has a unique inverse in the source. Bounds above limit
    // the quadratic scan even for corrupt files.
    const index = try a.alloc(u32, vertices.items.len);
    for (vertices.items, index) |p, *out| {
        var hit: ?u32 = null;
        for (xyz[0..n], 0..) |q, j| {
            if (std.meta.eql(p, q)) {
                if (hit != null) return null;
                hit = @intCast(j);
            }
        }
        out.* = hit orelse return null;
    }
    var edges: std.AutoHashMapUnmanaged(Pair, void) = .empty;
    for (tris.items) |*t| {
        for (t) |*k| k.* = index[k.*];
        const ab = vec.sub(xyz[t[1]], xyz[t[0]]);
        const ac = vec.sub(xyz[t[2]], xyz[t[0]]);
        const area = vec.dot(normal, vec.cross(ab, ac));
        if (!std.math.isFinite(area) or area <= 1e-18) return null;
        for (t, 0..) |u, i| if (!try insert(&edges, a, u, t[(i + 1) % 3])) return null;
    }
    var offset: u32 = 0;
    for (rings[0..bounds.len]) |ring| {
        var prev: u32 = offset + @as(u32, @intCast(ring.len)) - 1;
        for (ring) |_| {
            if (!edges.remove(.{ prev, offset }) or edges.contains(.{ offset, prev })) return null;
            prev = offset;
            offset += 1;
        }
    }
    var internal: std.ArrayList(Pair) = .empty;
    var it = edges.keyIterator();
    while (it.next()) |pair| {
        if (!edges.contains(.{ pair[1], pair[0] })) return null;
        if (pair[0] < pair[1]) try internal.append(a, pair.*);
    }
    return .{ .refs = try arena.dupe(u64, ids[0..n]), .triangles = try arena.dupe(Tri, tris.items), .internal = try arena.dupe(Pair, internal.items) };
}

const planar = @import("planar_boolean.zig");
const Edge = planar.Edge;

pub const Division = struct {
    from: u64,
    to: u64,
    between: []const u64,
};

fn axisPair(normal: V3) [2]usize {
    var k: usize = 0;
    for (1..3) |i| if (@abs(normal[i]) > @abs(normal[k])) {
        k = i;
    };
    return if (normal[k] > 0) .{ (k + 1) % 3, (k + 2) % 3 } else .{ (k + 2) % 3, (k + 1) % 3 };
}

// Resolve exactly retraced seams and holes reaching the perimeter. Only
// existing vertices on the same 3D line can split an edge. A projection
// alone cannot establish contact between two rings at different heights.
fn contactCut(a: Allocator, arena: Allocator, ids: []const u64, xyz: []const V3, rings: []const []const V3, normal: V3, warped: bool) !?Cut {
    if (xyz.len > 64) return null;
    var canonical: [64]u32 = undefined;
    var changed = false;
    for (xyz, 0..) |p, i| {
        canonical[i] = @intCast(i);
        for (xyz[0..i], 0..) |q, j| if (std.meta.eql(p, q)) {
            canonical[i] = @intCast(j);
            changed = true;
            break;
        };
    }
    var edges: std.ArrayList(Edge) = .empty;
    var divisions: std.ArrayList(Division) = .empty;
    var offset: usize = 0;
    for (rings) |r| {
        var prev = canonical[offset + r.len - 1];
        for (r) |_| {
            const next = canonical[offset];
            offset += 1;
            if (prev == next) return null;
            var inside: [64]u32 = undefined;
            var distances: [64]f64 = undefined;
            var count: usize = 0;
            const d = vec.sub(xyz[next], xyz[prev]);
            const dd = vec.dot(d, d);
            const tol = 64 * std.math.floatEps(f64);
            for (xyz, 0..) |p, i| {
                if (i == prev or i == next or canonical[i] != i) continue;
                const v = vec.sub(p, xyz[prev]);
                const t = vec.dot(v, d) / dd;
                if (!(t > 0 and t < 1)) continue;
                const off = vec.sub(v, vec.scale(d, t));
                if (vec.dot(off, off) > tol * tol * dd) continue;
                var k = count;
                while (k > 0 and distances[k - 1] > t) : (k -= 1) {
                    distances[k] = distances[k - 1];
                    inside[k] = inside[k - 1];
                }
                distances[k] = t;
                inside[k] = @intCast(i);
                count += 1;
            }
            if (count != 0) {
                changed = true;
                const midpoints = try a.alloc(u64, count);
                try divisions.append(a, .{ .from = ids[prev], .to = ids[next], .between = midpoints });
                for (inside[0..count], midpoints) |k, *id| {
                    id.* = ids[k];
                    try edges.append(a, .{ .face = 0, .from = prev, .to = k });
                    prev = k;
                }
            }
            try edges.append(a, .{ .face = 0, .from = prev, .to = next });
            prev = next;
        }
    }
    if (!changed and (!warped or rings.len != 1)) return null;
    std.mem.sort(Edge, edges.items, {}, Edge.undirected);
    var boundary: std.AutoHashMapUnmanaged(Pair, void) = .empty;
    var canceled: std.ArrayList(Pair) = .empty;
    for (edges.items) |e| {
        if (boundary.remove(.{ e.to, e.from })) {
            try canceled.append(a, .{ e.from, e.to });
        } else if (!try insert(&boundary, a, e.from, e.to)) return null;
    }
    if (boundary.count() < 3) return null;
    const axes = axisPair(normal);
    const other = 3 - axes[0] - axes[1];
    var flat: [64]V3 = undefined;
    // A folded ring can cross itself in the dominant projection alone.
    // Accept another projection only with a simple outline and strictly
    // positive triangles bounded by the exact same directed edges.
    const shifts = [_][2]f64{ .{ 0, 0 }, .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
    attempts: for (shifts[0..if (!changed) @as(usize, 5) else 1]) |shift| {
        for (xyz, 0..) |p, j| {
            const q = vec.sub(p, xyz[0]);
            flat[j] = .{ q[axes[0]] + shift[0] * q[other], q[axes[1]] + shift[1] * q[other], 0 };
        }
        if (!simpleOutline(flat[0..xyz.len], boundary)) continue;
        var budget: planar.Budget = .{ .scratch = a };
        const tris = @import("face_triangulation.zig").triangulate(a, &budget, flat[0..xyz.len], .{ 0, 1 }, try a.dupe(Edge, edges.items)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (tris.len < 2 or tris.len < rings.len) continue;
        var target: f64 = 0;
        var start: usize = 0;
        for (rings, 0..) |ring, k| {
            var area: f64 = 0;
            const slice = flat[start..][0..ring.len];
            for (slice, 0..) |p, i| area += orient(slice[0], p, slice[(i + 1) % slice.len]);
            if (if (k == 0) area <= 0 else area >= 0) continue :attempts;
            target += area;
            start += ring.len;
        }
        var covered: f64 = 0;
        var mesh: std.AutoHashMapUnmanaged(Pair, void) = .empty;
        for (tris) |t| {
            const area = orient(flat[t[0]], flat[t[1]], flat[t[2]]);
            if (!std.math.isFinite(area) or area <= 1e-18) continue :attempts;
            covered += area;
            for (t, 0..) |u, i| if (!try insert(&mesh, a, u, t[(i + 1) % 3])) continue :attempts;
        }
        if (!std.math.isFinite(covered) or @abs(covered - target) > 1e-10 * covered) continue;
        var it = boundary.keyIterator();
        while (it.next()) |e| if (!mesh.remove(e.*) or mesh.contains(.{ e[1], e[0] })) continue :attempts;
        var internal: std.ArrayList(Pair) = .empty;
        var remaining = mesh.keyIterator();
        while (remaining.next()) |e| {
            if (!mesh.contains(.{ e[1], e[0] })) continue :attempts;
            if (e[0] < e[1]) try internal.append(a, e.*);
        }
        const nodes = try arena.dupe(Division, divisions.items);
        for (nodes) |*d| d.between = try arena.dupe(u64, d.between);
        return .{ .refs = try arena.dupe(u64, ids), .triangles = try arena.dupe(Tri, tris), .internal = try arena.dupe(Pair, internal.items), .divisions = nodes, .seam = changed, .canceled = try arena.dupe(Pair, canceled.items) };
    }
    return null;
}

fn orient(a: V3, b: V3, c: V3) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn simpleOutline(points: []const V3, boundary: std.AutoHashMapUnmanaged(Pair, void)) bool {
    var it = boundary.keyIterator();
    while (it.next()) |e| {
        const a = points[e[0]];
        const b = points[e[1]];
        var rest = it;
        while (rest.next()) |f| {
            if (e[0] == f[0] or e[1] == f[1] or e[0] == f[1] or e[1] == f[0]) continue;
            const c = points[f[0]];
            const d = points[f[1]];
            if (@max(a[0], b[0]) < @min(c[0], d[0]) or @max(c[0], d[0]) < @min(a[0], b[0]) or @max(a[1], b[1]) < @min(c[1], d[1]) or @max(c[1], d[1]) < @min(a[1], b[1])) continue;
            if (orient(a, b, c) * orient(a, b, d) <= 0 and orient(c, d, a) * orient(c, d, b) <= 0) return false;
        }
    }
    return true;
}

pub fn collinear(file: *const @import("../parser/parser.zig").IfcFile, face: u64) bool {
    const bounds = file.faceBoundRefsAt(face) orelse return false;
    if (bounds.len != 1) return false;
    const b = mapping.faceBoundAt(file, bounds[0]) orelse return false;
    const refs = file.polyLoopAt(b.loop_id) orelse return false;
    if (refs.len < 3) return false;
    var origin: V3 = undefined;
    var direction: V3 = .{ 0, 0, 0 };
    for (refs, 0..) |id, i| {
        const point = file.cartesianPointAt(id) orelse return false;
        if (point.n != 3) return false;
        if (i == 0) origin = point.c;
        const d = vec.sub(point.c, origin);
        for (d) |c| if (!std.math.isFinite(c)) return false;
        if (std.meta.eql(direction, V3{ 0, 0, 0 })) direction = d;
        if (!std.meta.eql(vec.cross(d, direction), V3{ 0, 0, 0 })) return false;
    }
    return true;
}
