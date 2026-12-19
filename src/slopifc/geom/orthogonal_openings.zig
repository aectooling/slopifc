//! Exact cell decomposition of a wall with orthogonal, possibly stepped cuts.
//! The callers have already admitted each closed, oriented boundary.
const std = @import("std");
const tax = @import("taxonomy.zig");
const vec = @import("vec.zig");
const V = tax.Point3;
const A = std.mem.Allocator;
const Index = [3]usize;
const max_planes = 96;
// A ray can cross each triangle at most once. Keep the worst possible
// intermediate winding representable, even for overlapping openings.
const max_triangles = std.math.maxInt(i16);
const eps = 1e-8;
const Grid = struct {
    axes: [3]std.ArrayList(f64) = @splat(.empty),
    shape: Index = undefined,
    ends: [2][2]f64 = undefined,

    // A mitred wall has two parallel faces and straight ends. Keep its end
    // strips intact by requiring all cutters to lie inside their common span.
    fn init(a: A, host: tax.Faceted, cutters: []const tax.Faceted) !?Grid {
        var grid: Grid = .{};
        var lo: V = @splat(std.math.inf(f64));
        var hi: V = @splat(-std.math.inf(f64));
        for (host.verts) |p| for (0..3) |axis| {
            lo[axis] = @min(lo[axis], p[axis]);
            hi[axis] = @max(hi[axis], p[axis]);
        };
        grid.ends = .{ .{ hi[0], hi[0] }, .{ lo[0], lo[0] } };
        for (host.verts) |p| {
            if (p[2] != lo[2] and p[2] != hi[2]) return null;
            const side: usize = if (p[1] == lo[1]) 0 else if (p[1] == hi[1]) 1 else return null;
            grid.ends[0][side] = @min(grid.ends[0][side], p[0]);
            grid.ends[1][side] = @max(grid.ends[1][side], p[0]);
        }
        // Every face must belong to one of the six boundary planes.
        for (host.tris) |t| {
            const p = host.verts[t[0]];
            const q = host.verts[t[1]];
            const r = host.verts[t[2]];
            if (p[1] == q[1] and p[1] == r[1] or p[2] == q[2] and p[2] == r[2]) continue;
            for (grid.ends) |end| {
                for (t) |i| {
                    const v = host.verts[i];
                    if (v[0] != end[@intFromBool(v[1] == hi[1])]) break;
                } else break;
            } else return null;
        }
        lo[0] = @max(grid.ends[0][0], grid.ends[0][1]);
        hi[0] = @min(grid.ends[1][0], grid.ends[1][1]);
        for (0..3) |i| {
            if (hi[i] - lo[i] <= eps) return null;
            try grid.axes[i].appendSlice(a, &.{ lo[i], hi[i] });
        }
        var work: usize = 2_000_000;
        var ntris: usize = 0;
        for (cutters) |cutter| {
            if (cutter.tris.len > max_triangles - ntris) return null;
            ntris += cutter.tris.len;
            for (cutter.verts) |p| {
                if ((grid.ends[0][0] != grid.ends[0][1] and p[0] <= lo[0]) or
                    (grid.ends[1][0] != grid.ends[1][1] and p[0] >= hi[0])) return null;
                for (p, 0..) |x, axis| {
                    if (x <= lo[axis] or x >= hi[axis]) continue;
                    const planes = &grid.axes[axis];
                    if (planes.items.len > work) return null;
                    work -= planes.items.len;
                    for (planes.items) |v| {
                        // Allow placement noise only. Two distinct planes
                        // can round to one f32 far from the local origin.
                        if (@abs(x - v) <= eps) break;
                        if (@as(f32, @floatCast(v)) == @as(f32, @floatCast(x))) return null;
                    } else {
                        if (planes.items.len == max_planes) return null;
                        try planes.append(a, x);
                    }
                }
            }
        }
        for (&grid.axes, 0..) |*axis, i| {
            std.mem.sort(f64, axis.items, {}, std.sort.asc(f64));
            grid.shape[i] = axis.items.len;
        }
        // Each triangle visits at most one ray per YZ cell. Each ray takes
        // one coverage check and at most nx - 1 winding updates. Repeated
        // rows of windows share planes, so input face count alone is a poor
        // predictor of this cost.
        const nx, const ny, const nz = grid.shape;
        const per_triangle = nx * (ny - 1) * (nz - 1);
        if (grid.size() > 16384 or ntris > work / per_triangle) return null;
        return grid;
    }

    fn size(self: *const Grid) usize {
        return self.shape[0] * self.shape[1] * self.shape[2];
    }

    fn index(self: *const Grid, p: Index) usize {
        return (p[2] * self.shape[1] + p[1]) * self.shape[0] + p[0];
    }

    fn point(self: *const Grid, p: Index) V {
        var v: V = undefined;
        for (p, 0..) |k, i| v[i] = self.axes[i].items[k];
        if (p[0] == 0 or p[0] + 1 == self.shape[0]) {
            const end = self.ends[@intFromBool(p[0] != 0)];
            const y = self.axes[1].items;
            const t = (v[1] - y[0]) / (y[y.len - 1] - y[0]);
            v[0] = end[0] + (end[1] - end[0]) * t;
        }
        return v;
    }

    fn midpoint(self: *const Grid, i: usize, k: usize) f64 {
        const axis = self.axes[i].items;
        return (axis[k] + axis[k + 1]) * 0.5;
    }
};

// Half-open edge crossings count a ray on a shared diagonal exactly once.
fn covers(points: [3]V, y: f64, z: f64) bool {
    var inside = false;
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % 3];
        if ((p[2] > z) == (q[2] > z)) continue;
        const l, const h = if (q[2] > p[2]) .{ p, q } else .{ q, p };
        if ((y - l[1]) * (h[2] - l[2]) < (h[1] - l[1]) * (z - l[2])) inside = !inside;
    }
    return inside;
}

// Only faces normal to X contribute to the grid's ray crossings. A face
// triangulation can contain a collinear run perturbed by placement roundoff.
// Skip it only if two coordinates coincide in storage and to f64 roundoff.
fn crossesX(pts: [3]V) ?bool {
    var axis: ?usize = null;
    for (0..3) |i| {
        if (@abs(pts[0][i] - pts[1][i]) > eps or @abs(pts[0][i] - pts[2][i]) > eps) continue;
        if (axis) |prior| {
            var extent: f64 = 1;
            for (pts) |p| extent = @max(extent, @abs(p[0]), @abs(p[1]), @abs(p[2]));
            const rounding = 64 * std.math.floatEps(f64) * extent;
            for ([_]usize{ prior, i }) |k| {
                const x = pts[0][k];
                for (pts[1..]) |p| {
                    if (@abs(x - p[k]) > rounding or @as(f32, @floatCast(x)) != @as(f32, @floatCast(p[k]))) return null;
                }
            }
            return false;
        }
        axis = i;
    }
    return (axis orelse return null) == 0;
}

test "grid distinguishes collinear placement noise from a thin sloped face" {
    try std.testing.expectEqual(@as(?bool, false), crossesX(.{ .{ 14, 0.2, 2.5 }, .{ 14 + 2e-14, 0.2 - 1e-14, -0.045 }, .{ 14 + 2e-14, 0.2 - 1e-14, -0.05 } }));
    try std.testing.expect(crossesX(.{ .{ 14, 0.2, 2.5 }, .{ 14 + 2e-9, 0.2 - 1e-9, -0.045 }, .{ 14 + 2e-9, 0.2 - 1e-9, -0.05 } }) == null);
}

const Batch = struct {
    grid: tax.Faceted,
    remaining: []const tax.Faceted,
};

// A mitred wall can have one oblique opening at its end. Cut the straight
// openings together, leaving at most one general Boolean on the grid. Keep
// the original order intact for retries if either operation fails.
pub fn batch(a: A, host: tax.Faceted, cutters: []const tax.Faceted) !?Batch {
    var oblique: ?usize = null;
    var ntris: usize = 0;
    for (cutters, 0..) |cutter, i| {
        if (cutter.tris.len > max_triangles - ntris) return null;
        ntris += cutter.tris.len;
        for (cutter.tris) |t| {
            if (crossesX(.{ cutter.verts[t[0]], cutter.verts[t[1]], cutter.verts[t[2]] }) != null) continue;
            if (oblique != null or cutters.len == 1) return null;
            oblique = i;
            break;
        }
    }
    if (oblique) |i| {
        const straight = try a.alloc(tax.Faceted, cutters.len - 1);
        @memcpy(straight[0..i], cutters[0..i]);
        @memcpy(straight[i..], cutters[i + 1 ..]);
        return .{ .grid = try subtract(a, host, straight) orelse return null, .remaining = cutters[i..][0..1] };
    }
    return .{ .grid = try subtract(a, host, cutters) orelse return null, .remaining = &.{} };
}

pub fn subtract(a: A, host: tax.Faceted, cutters: []const tax.Faceted) !?tax.Faceted {
    const grid = try Grid.init(a, host, cutters) orelse return null;
    const depth = try a.alloc(i16, grid.size());
    @memset(depth, 0);
    const nx, const ny, const nz = grid.shape;
    for (cutters) |cutter| for (cutter.tris) |t| {
        const pts = [3]V{ cutter.verts[t[0]], cutter.verts[t[1]], cutter.verts[t[2]] };
        if (!(crossesX(pts) orelse return null)) continue;
        const normal = vec.cross(vec.sub(pts[1], pts[0]), vec.sub(pts[2], pts[0]));
        for (0..nz - 1) |z| for (0..ny - 1) |y| {
            if (!covers(pts, grid.midpoint(1, y), grid.midpoint(2, z))) continue;
            for (0..nx - 1) |x| {
                if (grid.midpoint(0, x) >= pts[0][0]) break;
                depth[grid.index(.{ x, y, z })] += if (normal[0] > 0) @as(i16, 1) else -1;
            }
        };
    };
    var verts: std.ArrayList(V) = .empty;
    var tris: std.ArrayList([3]u32) = .empty;
    const ids = try a.alloc(?u32, grid.size());
    @memset(ids, null);
    for (0..nz - 1) |z| for (0..ny - 1) |y| for (0..nx - 1) |x| {
        const cell = Index{ x, y, z };
        const winding = depth[grid.index(cell)];
        if (winding < 0) return null;
        if (winding != 0) continue;
        for (0..3) |i| for (0..2) |side| {
            var near = cell;
            if (if (side == 0) cell[i] > 0 else cell[i] + 2 < grid.shape[i]) {
                near[i] = if (side == 0) cell[i] - 1 else cell[i] + 1;
                if (depth[grid.index(near)] == 0) continue;
            }
            if (tris.items.len >= 4096) return null;
            var face: [4]u32 = undefined;
            for (&face, 0..) |*index, j| {
                var p = cell;
                p[i] += side;
                p[(i + 1) % 3] += @intFromBool(j == 1 or j == 2);
                p[(i + 2) % 3] += @intFromBool(j >= 2);
                const id = &ids[grid.index(p)];
                if (id.* == null) {
                    id.* = @intCast(verts.items.len);
                    try verts.append(a, grid.point(p));
                }
                index.* = id.*.?;
            }
            if (side == 0) std.mem.swap(u32, &face[1], &face[3]);
            try tris.append(a, .{ face[0], face[1], face[2] });
            try tris.append(a, .{ face[0], face[2], face[3] });
        };
    };
    return .{ .verts = verts.items, .tris = tris.items, .verts_are_welded = true };
}

test "orthogonal openings cut all one hundred windows in a ten by ten grid" {
    const poly = @import("poly_csg.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const up: V = .{ 0, 0, 1 };
    const wall = try poly.extrude(a, &.{ .{ 0, 0, 0 }, .{ 21, 0, 0 }, .{ 21, 1, 0 }, .{ 0, 1, 0 } }, up, 21);
    const cutters = try a.alloc(tax.Faceted, 100);
    for (cutters, 0..) |*cut, i| {
        const x: f64 = @floatFromInt(2 * (i % 10) + 1);
        const z: f64 = @floatFromInt(2 * (i / 10) + 1);
        cut.* = try poly.extrude(a, &.{ .{ x, -1, z }, .{ x + 1, -1, z }, .{ x + 1, 2, z }, .{ x, 2, z } }, up, 1);
    }
    const result = (try batch(a, wall, cutters)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(0, result.remaining.len);
    var budget = poly.Budget{};
    try poly.validate(a, &budget, result.grid);
    var volume6: f64 = 0;
    const pts = result.grid.verts;
    for (result.grid.tris) |t| volume6 += vec.dot(pts[t[0]], vec.cross(pts[t[1]], pts[t[2]]));
    try std.testing.expectEqual(@as(f64, 6 * (21 * 21 - 100)), volume6);
}
