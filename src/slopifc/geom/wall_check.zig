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
    const d = unit(along) orelse return error.UnsupportedEntity;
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
    // A wall usually comes up in many pairs.
    const faces = try arena.alloc(?Face, walls.len);
    defer arena.free(faces);
    for (faces, walls) |*face, wall| face.* = .of(points, wall, tolerance);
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
        const f = faces[p.wall] orelse continue;
        const g = faces[q.wall] orelse continue;
        if (meet(points, walls[p.wall], walls[q.wall], f, g, tolerance)) return true;
    };
    return false;
}

/// Unit vector at any scale; `vec.normalize` refuses short ones.
fn unit(v: V) ?V {
    const longest = @max(@abs(v[0]), @abs(v[1]), @abs(v[2]));
    if (!(longest > 0) or !std.math.isFinite(longest)) return null;
    return vec.normalize(vec.scale(v, 1 / longest));
}

const Face = struct {
    origin: V,
    normal: V,
    /// The coordinates to keep when looking at the face from its front.
    x: usize,
    y: usize,

    /// Null for a triangle too thin to have a direction.
    fn of(points: []const V, wall: [3]u32, tolerance: f64) ?Face {
        const a = points[wall[0]];
        const u = vec.sub(points[wall[1]], a);
        const v = vec.sub(points[wall[2]], a);
        const area = vec.cross(u, v);
        const longest = @max(vec.length(u), vec.length(v), vec.distance(u, v));
        if (!(vec.length(area) > tolerance * longest)) return null;
        const normal = unit(area) orelse return null;
        var drop: usize = 0;
        for (normal, 0..) |c, axis| if (@abs(c) > @abs(normal[drop])) {
            drop = axis;
        };
        const x = (drop + 1) % 3;
        const y = (drop + 2) % 3;
        const front = normal[drop] > 0;
        return .{ .origin = a, .normal = normal, .x = if (front) x else y, .y = if (front) y else x };
    }

    fn height(self: Face, p: V) f64 {
        return vec.dot(self.normal, vec.sub(p, self.origin));
    }

    /// Distance of `r` to the left of the line from `p` to `q`, seen from the front.
    fn left(self: Face, p: V, q: V, r: V) f64 {
        const x = q[self.x] - p[self.x];
        const y = q[self.y] - p[self.y];
        return (x * (r[self.y] - p[self.y]) - y * (r[self.x] - p[self.x])) / std.math.hypot(x, y);
    }
};

fn shares(wall: [3]u32, id: u32) bool {
    return std.mem.findScalar(u32, &wall, id) != null;
}

/// Whether `wall`, with face `f`, and `other`, with face `g`, touch.
fn meet(points: []const V, wall: [3]u32, other: [3]u32, f: Face, g: Face, tolerance: f64) bool {
    for (wall) |id| {
        if (@abs(g.height(points[id])) > tolerance) break;
    } else return overlap(points, g, wall, other, tolerance);
    for (other) |id| {
        if (@abs(f.height(points[id])) > tolerance) break;
    } else return overlap(points, f, wall, other, tolerance);
    return pierces(points, wall, other, g, tolerance) or pierces(points, other, wall, f, tolerance);
}

/// Whether two walls in one plane overlap, or touch without sharing a corner.
/// They are apart when an edge of one has all of the other on its far side.
fn overlap(points: []const V, face: Face, wall: [3]u32, other: [3]u32, tolerance: f64) bool {
    var gap = -std.math.inf(f64);
    for ([_][2][3]u32{ .{ wall, other }, .{ other, wall } }) |pair| for (0..3) |i| {
        const p = points[pair[0][i]];
        const q = points[pair[0][(i + 1) % 3]];
        const inner = face.left(p, q, points[pair[0][(i + 2) % 3]]);
        var nearest = std.math.inf(f64);
        for (pair[1]) |id| {
            const d = face.left(p, q, points[id]);
            nearest = @min(nearest, if (inner > 0) -d else d);
        }
        gap = @max(gap, nearest);
    };
    const joined = for (wall) |id| {
        if (shares(other, id)) break true;
    } else false;
    return if (joined) gap < -tolerance else gap <= tolerance;
}

/// Whether an edge of `wall` that has no corner in common with `other` meets it.
fn pierces(points: []const V, wall: [3]u32, other: [3]u32, face: Face, tolerance: f64) bool {
    for (wall, 0..) |id, i| {
        const next = wall[(i + 1) % 3];
        if (shares(other, id) or shares(other, next)) continue;
        const start = face.height(points[id]);
        const end = face.height(points[next]);
        if (@min(start, end) > tolerance or @max(start, end) < -tolerance) continue;
        // An edge in the plane meets the wall where another edge does, if at all.
        if (@abs(start) <= tolerance and @abs(end) <= tolerance) continue;
        const t = std.math.clamp(start / (start - end), 0, 1);
        const hit = vec.add(points[id], vec.scale(vec.sub(points[next], points[id]), t));
        for (other, 0..) |corner, k| {
            if (face.left(points[corner], points[other[(k + 1) % 3]], hit) < -tolerance) break;
        } else return true;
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

test "walls in one plane meet when they overlap or fold back, at any scale" {
    const a = std.testing.allocator;
    const points = [_]V{
        .{ 0, 0, 0 },       .{ 1, 0, 0 },     .{ 1, 0, 1 },     .{ 0, 0, 1 },
        // Inside the first wall, astride its edge, against its edge, and apart.
        .{ 0.5, 0, 0.1 },   .{ 0.8, 0, 0.1 }, .{ 0.8, 0, 0.4 }, .{ 2, 0, 0.5 },
        .{ 2, 0, 0.6 },     .{ 1, 0, 0.5 },   .{ 1.1, 0, 0.5 },
        // Folds back over the first wall, off its plane once.
        .{ 0.9, 0, 0.2 },
        .{ 0.9, 0.1, 0.2 },
    };
    const Case = struct { [3]u32, [3]u32, bool };
    for ([_]f64{ 1, 5e-6, 1e-12, 1e6 }) |scale| {
        var scaled: [points.len]V = undefined;
        // Off the axes, so that nothing is flat by construction.
        for (&scaled, points) |*q, p| q.* = vec.scale(.{ 0.8 * p[0] - 0.6 * p[1], 0.6 * p[0] + 0.8 * p[1], p[2] }, scale);
        for ([_]Case{
            .{ .{ 0, 1, 2 }, .{ 0, 2, 3 }, false },
            .{ .{ 0, 1, 2 }, .{ 4, 5, 6 }, true },
            .{ .{ 0, 1, 2 }, .{ 6, 5, 4 }, true },
            .{ .{ 0, 1, 2 }, .{ 4, 7, 8 }, true },
            .{ .{ 0, 1, 2 }, .{ 9, 7, 8 }, true },
            .{ .{ 0, 1, 2 }, .{ 10, 7, 8 }, false },
            // One shared edge, then one shared corner.
            .{ .{ 0, 1, 2 }, .{ 0, 2, 11 }, true },
            .{ .{ 0, 1, 2 }, .{ 0, 2, 12 }, false },
            .{ .{ 0, 1, 2 }, .{ 0, 5, 6 }, true },
            .{ .{ 0, 1, 2 }, .{ 2, 7, 8 }, false },
        }) |case| {
            errdefer std.debug.print("{any} at {e}\n", .{ case, scale });
            try std.testing.expectEqual(case[2], try cross(a, &scaled, &.{ case[0], case[1] }, .{ 0, 0, scale }));
            try std.testing.expectEqual(case[2], try cross(a, &scaled, &.{ case[1], case[0] }, .{ 0, 0, scale }));
        }
        // Across each other at that scale.
        const crossing = [_]V{ scaled[0], scaled[1], scaled[2], vec.scale(.{ 0.8, 0.1, 0.2 }, scale), vec.scale(.{ 0.4, 0.8, 0.2 }, scale), vec.scale(.{ 0.4, 0.8, 0.3 }, scale) };
        try std.testing.expect(try cross(a, &crossing, &.{ .{ 0, 1, 2 }, .{ 3, 4, 5 } }, .{ 0, 0, scale }));
    }
}
