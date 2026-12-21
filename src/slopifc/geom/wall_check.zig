//! Finds side walls of a loft that run into each other once they are triangles.
//! A twisted wall is not flat, so its triangles leave the surface that the two
//! sections span and can reach a wall which that surface clears.
const std = @import("std");
const vec = @import("vec.zig");
const V = vec.Vec3;
const Box = struct { low: [2]f64, high: [2]f64, wall: u32 };
const max_pairs = 1 << 28;

/// Whether any two of the walls between two sections touch, other than at the
/// vertices they share. `along` points from one section to the other.
pub noinline fn cross(arena: std.mem.Allocator, points: []const V, walls: []const [3]u32, along: V) !bool {
    @branchHint(.cold);
    const d = vec.normalize(along) orelse return error.UnsupportedEntity;
    const u = vec.normalize(vec.cross(d, if (@abs(d[2]) < 0.9) .{ 0, 0, 1 } else .{ 1, 0, 0 })).?;
    const axes = [2]V{ u, vec.cross(d, u) };
    const boxes = try arena.alloc(Box, walls.len);
    defer arena.free(boxes);
    var widths: [2]f64 = .{ 0, 0 };
    var largest: f64 = 0;
    for (boxes, walls, 0..) |*box, wall, i| {
        box.* = .{ .low = @splat(std.math.inf(f64)), .high = @splat(-std.math.inf(f64)), .wall = @intCast(i) };
        for (wall) |id| {
            for (points[id]) |x| largest = @max(largest, @abs(x));
            for (axes, &box.low, &box.high) |axis, *low, *high| {
                const x = vec.dot(axis, points[id]);
                low.* = @min(low.*, x);
                high.* = @max(high.*, x);
            }
        }
        for (&widths, box.low, box.high) |*w, low, high| w.* += high - low;
    }
    // Far less than any wall thickness that survives storage as float32.
    const tolerance = 64 * std.math.floatEps(f64) * largest;
    // Sweep along the axis on which the walls overlap least.
    const main: usize = if (widths[0] <= widths[1]) 0 else 1;
    std.mem.sortUnstable(Box, boxes, main, struct {
        fn before(axis: usize, p: Box, q: Box) bool {
            return p.low[axis] < q.low[axis];
        }
    }.before);
    var pairs: usize = 0;
    for (boxes, 0..) |p, i| for (boxes[i + 1 ..]) |q| {
        if (q.low[main] > p.high[main] + tolerance) break;
        pairs += 1;
        if (pairs > max_pairs) return error.UnsupportedEntity;
        if (q.low[1 - main] > p.high[1 - main] + tolerance or p.low[1 - main] > q.high[1 - main] + tolerance) continue;
        if (pierces(points, walls[p.wall], walls[q.wall], tolerance) or pierces(points, walls[q.wall], walls[p.wall], tolerance)) return true;
    };
    return false;
}

/// Whether an edge of `wall` that has no corner in common with `other` meets it.
fn pierces(points: []const V, wall: [3]u32, other: [3]u32, tolerance: f64) bool {
    const a = points[other[0]];
    const normal = vec.normalize(vec.cross(vec.sub(points[other[1]], a), vec.sub(points[other[2]], a))) orelse return false;
    var drop: usize = 0;
    for (normal, 0..) |x, axis| if (@abs(x) > @abs(normal[drop])) {
        drop = axis;
    };
    const x = (drop + 1) % 3;
    const y = (drop + 2) % 3;
    for (wall, 0..) |id, i| {
        const next = wall[(i + 1) % 3];
        if (std.mem.findScalar(u32, &other, id) != null or std.mem.findScalar(u32, &other, next) != null) continue;
        const start = vec.dot(normal, vec.sub(points[id], a));
        const end = vec.dot(normal, vec.sub(points[next], a));
        if (@min(start, end) > tolerance or @max(start, end) < -tolerance) continue;
        // Walls in one plane meet at another edge if they meet at all.
        if (@abs(start) <= tolerance and @abs(end) <= tolerance) continue;
        const t = std.math.clamp(start / (start - end), 0, 1);
        const hit = vec.add(points[id], vec.scale(vec.sub(points[next], points[id]), t));
        const inside = for (other, 0..) |corner, k| {
            const p = points[corner];
            const q = points[other[(k + 1) % 3]];
            const side = (q[x] - p[x]) * (hit[y] - p[y]) - (q[y] - p[y]) * (hit[x] - p[x]);
            const length = std.math.hypot(q[x] - p[x], q[y] - p[y]);
            if ((if (normal[drop] > 0) side else -side) < -tolerance * length) break false;
        } else true;
        if (inside) return true;
    }
    return false;
}

test "walls meet across a face, on a shared edge and at a corner, not where they join" {
    const a = std.testing.allocator;
    const points = [_]V{
        // A square wall in two triangles and one that continues it.
        .{ 0, 0, 0 },      .{ 1, 0, 0 },     .{ 1, 0, 1 },     .{ 0, 0, 1 },        .{ 2, 0, 0 },     .{ 2, 0, 1 },
        // Through the middle of a face, through its diagonal, up to it, and short of it.
        .{ 0.7, -1, 0.2 }, .{ 0.7, 1, 0.2 }, .{ 0.7, 1, 0.3 }, .{ 0.5, -1, 0.5 },   .{ 0.5, 1, 0.5 }, .{ 0.5, 1, 0.6 },
        .{ 0.7, 0, 0.2 },  .{ 0.7, 1, 0.1 }, .{ 0.7, 1, 0.3 }, .{ 0.7, 1e-6, 0.2 },
    };
    const wall = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 }, .{ 1, 4, 5 }, .{ 1, 5, 2 } };
    try std.testing.expect(!try cross(a, &points, &wall, .{ 0, 0, 1 }));
    for ([_][3]u32{ .{ 6, 7, 8 }, .{ 9, 10, 11 }, .{ 12, 13, 14 } }) |other| {
        for ([_]V{ .{ 0, 0, 1 }, .{ 1, 0, 0 }, .{ 1, 2, 3 } }) |along|
            try std.testing.expect(try cross(a, &points, &(wall ++ [_][3]u32{other}), along));
    }
    try std.testing.expect(!try cross(a, &points, &(wall ++ [_][3]u32{.{ 15, 13, 14 }}), .{ 0, 0, 1 }));
}
