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

const Level = [2]f64;
const Section = struct { ring: [4]V, sill: Level, head: Level };

fn samePlane(a: f64, b: f64) bool {
    // The host comes from f32 storage, but cutter and placement are f64.
    const delta = @abs(a - b);
    return delta <= 1e-12 or (delta <= eps and @as(f32, @floatCast(a)) == @as(f32, @floatCast(b)));
}

// A stepped opening can have a wider reveal entirely outside the wall.
// Require every triangle entering the wall to lie on one of four outward
// facing planes. The head and sill may slope across the wall thickness.
fn throughSection(cutter: tax.Faceted, y_min: f64, y_max: f64) ?Section {
    if (y_max - y_min <= 2 * eps) return null;
    var sides: [2][2]?Level = @splat(@splat(null));
    for (cutter.tris) |t| {
        const p = cutter.verts[t[0]];
        const q = cutter.verts[t[1]];
        const r = cutter.verts[t[2]];
        const low = @min(p[1], q[1], r[1]);
        const high = @max(p[1], q[1], r[1]);
        if (low >= y_max or high <= y_min or samePlane(low, y_max) or samePlane(high, y_min)) continue;
        if ((low > y_min and !samePlane(low, y_min)) or (high < y_max and !samePlane(high, y_max))) return null;
        const normal = vec.cross(vec.sub(q, p), vec.sub(r, p));
        const axis: usize = if (@abs(normal[0]) > @abs(normal[2])) 0 else 2;
        if (normal[axis] == 0) return null;
        const side = &sides[axis / 2][@intFromBool(normal[axis] > 0)];
        const slope = if (axis == 2) -normal[1] / normal[2] else 0;
        const ends = side.* orelse Level{ p[axis] + slope * (y_min - p[1]), p[axis] + slope * (y_max - p[1]) };
        for ([_]V{ p, q, r }) |v| {
            const x = ends[0] + (v[1] - y_min) / (y_max - y_min) * (ends[1] - ends[0]);
            if (!std.math.isFinite(x) or @abs(v[axis] - x) > 1e-12) return null;
        }
        side.* = ends;
    }
    const x0 = (sides[0][0] orelse return null)[0];
    const x1 = (sides[0][1] orelse return null)[0];
    const sill = sides[1][0] orelse return null;
    const head = sides[1][1] orelse return null;
    const z0 = sill[0];
    const z1 = head[0];
    if (x1 - x0 <= eps or z1 - z0 <= eps or head[1] - sill[1] <= eps or
        @as(f32, @floatCast(x0)) == @as(f32, @floatCast(x1)) or
        @as(f32, @floatCast(z0)) == @as(f32, @floatCast(z1)) or
        @as(f32, @floatCast(sill[1])) == @as(f32, @floatCast(head[1]))) return null;
    const y = y_min - (y_max - y_min);
    return .{ .ring = .{ .{ x0, y, z1 }, .{ x1, y, z1 }, .{ x1, y, z0 }, .{ x0, y, z0 } }, .sill = sill, .head = head };
}

pub fn throughRectangle(cutter: tax.Faceted, y_min: f64, y_max: f64) ?[4]V {
    const section = throughSection(cutter, y_min, y_max) orelse return null;
    if (section.sill[0] != section.sill[1] or section.head[0] != section.head[1]) return null;
    return section.ring;
}

// Each level has one height on either face of the wall. If their order
// agrees on both faces, the cell decomposition is valid across the wall.
pub fn throughGrid(a: A, host: tax.Faceted, cutters: []const tax.Faceted) !?tax.Faceted {
    const poly = @import("poly_csg.zig");
    if (host.tris.len != 12 or cutters.len > max_planes) return null;
    const b = poly.Box.of(host.verts);
    const boxes = try a.alloc(tax.Faceted, cutters.len);
    var levels: [max_planes]Level = undefined;
    var n: usize = 0;
    for (cutters, boxes) |cutter, *box| {
        const section = throughSection(cutter, b.lo[1], b.hi[1]) orelse return null;
        for ([_]Level{ section.sill, section.head }) |h| {
            if (@min(h[0], h[1]) <= b.lo[2] + eps or @max(h[0], h[1]) >= b.hi[2] - eps) return null;
            for (levels[0..n]) |v| {
                if (samePlane(h[0], v[0]) and samePlane(h[1], v[1])) break;
                if ((h[0] > v[0]) != (h[1] > v[1]) or @abs(h[0] - v[0]) <= eps or @abs(h[1] - v[1]) <= eps) return null;
            } else {
                if (n == levels.len) return null;
                levels[n] = h;
                n += 1;
            }
        }
        box.* = try poly.extrude(a, &section.ring, .{ 0, 1, 0 }, 3 * (b.hi[1] - b.lo[1]));
    }
    const solid = try subtract(a, host, boxes) orelse return null;
    const points = try a.dupe(V, solid.verts);
    for (points) |*p| {
        if (p[1] != b.hi[1]) continue;
        for (levels[0..n]) |h| {
            if (@abs(p[2] - h[0]) > eps) continue;
            p[2] = h[1];
            break;
        }
    }
    return .{ .verts = points, .tris = solid.tris, .verts_are_welded = true };
}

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

test "through grid preserves sloping sills and refuses crossing levels" {
    const poly = @import("poly_csg.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try poly.extrude(a, &.{ .{ 0, 0, 0 }, .{ 5, 0, 0 }, .{ 5, 1, 0 }, .{ 0, 1, 0 } }, .{ 0, 0, 1 }, 3);
    const left = try poly.extrude(a, &.{ .{ 1, 0, 1 }, .{ 1, 1, 1.5 }, .{ 1, 1, 2 }, .{ 1, 0, 2 } }, .{ 1, 0, 0 }, 1);
    const right = try poly.extrude(a, &.{ .{ 3, 0, 1 }, .{ 3, 1, 1.5 }, .{ 3, 1, 2 }, .{ 3, 0, 2 } }, .{ 1, 0, 0 }, 1);
    const result = (try throughGrid(a, host, &.{ left, right })).?;
    var budget = poly.Budget{};
    try poly.validate(a, &budget, result);
    var volume6: f64 = 0;
    const pts = result.verts;
    for (result.tris) |t| volume6 += vec.dot(pts[t[0]], vec.cross(pts[t[1]], pts[t[2]]));
    try std.testing.expectEqual(@as(f64, 6 * (15 - 2 * 0.75)), volume6);
    try std.testing.expect(throughRectangle(left, 0, 1) == null);
    const level = try poly.extrude(a, &.{ .{ 3, 0, 1.25 }, .{ 3, 1, 1.25 }, .{ 3, 1, 2 }, .{ 3, 0, 2 } }, .{ 1, 0, 0 }, 1);
    try std.testing.expect(try throughGrid(a, host, &.{ left, level }) == null);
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
