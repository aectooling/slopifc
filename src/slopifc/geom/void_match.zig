//! Pairs the voids of two sections of a loft. IFC lists them as a set, so
//! only their positions tell which void continues which.
const std = @import("std");
const P = @import("vec.zig").Vec2;
const max_voids = 128;

/// Area centroid of a simple loop.
pub fn centroid(loop: []const P) ?P {
    var sum: P = .{ 0, 0 };
    var area: f64 = 0;
    for (loop, 0..) |p, i| {
        const q = loop[(i + 1) % loop.len];
        const u = P{ p[0] - loop[0][0], p[1] - loop[0][1] };
        const v = P{ q[0] - loop[0][0], q[1] - loop[0][1] };
        const twice = u[0] * v[1] - u[1] * v[0];
        area += twice;
        for (&sum, u, v) |*s, x, y| s.* += twice * (x + y);
    }
    const result = P{ loop[0][0] + sum[0] / (3 * area), loop[0][1] + sum[1] / (3 * area) };
    return if (std.math.isFinite(result[0]) and std.math.isFinite(result[1])) result else null;
}

fn centred(arena: std.mem.Allocator, points: []const P) ![]P {
    var mean: P = .{ 0, 0 };
    for (points) |p| for (&mean, p) |*m, x| {
        m.* += x / @as(f64, @floatFromInt(points.len));
    };
    const result = try arena.alloc(P, points.len);
    for (result, points) |*r, p| r.* = .{ p[0] - mean[0], p[1] - mean[1] };
    return result;
}

/// For each void of `from`, the index of its continuation in `to`: the pairing
/// with the least total squared movement. Shifting or scaling a whole section
/// does not change it. Refuses a pairing that is not the only best one.
pub noinline fn match(arena: std.mem.Allocator, from: []const P, to: []const P) ![]const u32 {
    @branchHint(.cold);
    const n = from.len;
    if (n != to.len or n > max_voids) return error.UnsupportedEntity;
    const a = try centred(arena, from);
    const b = try centred(arena, to);
    var largest: f64 = 0;
    const costs = try arena.alloc(f64, n * n);
    for (costs, 0..) |*cost, k| {
        const dx = a[k / n][0] - b[k % n][0];
        const dy = a[k / n][1] - b[k % n][1];
        cost.* = dx * dx + dy * dy;
        if (!std.math.isFinite(cost.*)) return error.MalformedGeometry;
        largest = @max(largest, cost.*);
    }
    // Hungarian method: grow the pairing by one row at a time along the
    // cheapest alternating path. Column n is where each path starts.
    const row_price = try arena.alloc(f64, n);
    const column_price = try arena.alloc(f64, n + 1);
    const owner = try arena.alloc(?usize, n + 1);
    const slack = try arena.alloc(f64, n);
    const via = try arena.alloc(usize, n);
    const visited = try arena.alloc(bool, n + 1);
    @memset(row_price, 0);
    @memset(column_price, 0);
    @memset(owner, null);
    for (0..n) |start| {
        @memset(slack, std.math.inf(f64));
        @memset(visited, false);
        owner[n] = start;
        var column = n;
        while (owner[column]) |row| {
            visited[column] = true;
            var next: usize = n;
            for (0..n) |j| if (!visited[j]) {
                const reduced = costs[row * n + j] - row_price[row] - column_price[j];
                if (reduced < slack[j]) {
                    slack[j] = reduced;
                    via[j] = column;
                }
                if (next == n or slack[j] < slack[next]) next = j;
            };
            const step = slack[next];
            for (visited, 0..) |seen, j| {
                if (seen) {
                    row_price[owner[j].?] += step;
                    column_price[j] -= step;
                } else if (j < n) slack[j] -= step;
            }
            column = next;
        }
        while (column != n) : (column = via[column]) owner[column] = owner[via[column]];
    }
    // Another pairing is as good when voids can trade places in a circle at no
    // cost. Drop voids that have nowhere to go until only such circles remain.
    // The tolerance only covers rounding, in the positions and in the prices.
    var reach: f64 = @sqrt(largest);
    for (from, to) |p, q| reach = @max(reach, @abs(p[0]), @abs(p[1]), @abs(q[0]), @abs(q[1]));
    const tolerance = 16 * std.math.floatEps(f64) * @as(f64, @floatFromInt(n)) * reach * @sqrt(largest);
    const open = visited[0..n];
    @memset(open, true);
    var left = n;
    var changed = true;
    while (changed) {
        changed = false;
        for (0..n) |j| if (open[j]) {
            const row = owner[j].?;
            const movable = for (0..n) |k| {
                if (k != j and open[k] and costs[row * n + k] - row_price[row] - column_price[k] <= tolerance) break true;
            } else false;
            if (movable) continue;
            open[j] = false;
            left -= 1;
            changed = true;
        };
    }
    if (left != 0) return error.UnsupportedEntity;
    const result = try arena.alloc(u32, n);
    for (owner[0..n], 0..) |row, j| result[row.?] = @intCast(j);
    return result;
}

test "voids pair by least movement whatever their order, shift or scale" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const row = [_]P{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 } };
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, try match(a, &row, &row));
    // One whole spacing to the side, and stretched: nearest voids would mispair.
    try std.testing.expectEqualSlices(u32, &.{ 3, 1, 0, 2 }, try match(a, &row, &.{ .{ 3, 5 }, .{ 2, 5 }, .{ 4, 5 }, .{ 1, 5 } }));
    try std.testing.expectEqualSlices(u32, &.{ 3, 2, 1, 0 }, try match(a, &row, &.{ .{ 1012, 0 }, .{ 1008, 0 }, .{ 1004, 0 }, .{ 1000, 0 } }));
    // A distant void does not make its close neighbours interchangeable.
    const spread = [_]P{ .{ 0, 0 }, .{ 0.5, 0 }, .{ 1000, 0 } };
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, try match(a, &spread, &spread));
    try std.testing.expectEqualSlices(u32, &.{ 2, 0, 1 }, try match(a, &spread, &.{ spread[1], spread[2], spread[0] }));
    try std.testing.expectError(error.UnsupportedEntity, match(a, &.{ .{ 0, 0 }, .{ 0.5, 0 }, .{ 1000, 0 } }, &.{ .{ 0.25, 0.25 }, .{ 0.25, -0.25 }, .{ 1000, 0 } }));
    // A quarter turn leaves two equal choices, half a step round a triangle three.
    try std.testing.expectError(error.UnsupportedEntity, match(a, &.{ .{ -1, 0 }, .{ 1, 0 } }, &.{ .{ 0, -1 }, .{ 0, 1 } }));
    const h = @sqrt(3.0) / 2.0;
    try std.testing.expectError(error.UnsupportedEntity, match(a, &.{ .{ 1, 0 }, .{ -0.5, h }, .{ -0.5, -h } }, &.{ .{ -1, 0 }, .{ 0.5, h }, .{ 0.5, -h } }));

    // Against every pairing of five scattered voids.
    var random = std.Random.DefaultPrng.init(26);
    for (0..200) |_| {
        var from: [5]P = undefined;
        var to: [5]P = undefined;
        for (&from, &to) |*p, *q| {
            for (p) |*x| x.* = random.random().float(f64);
            for (q) |*x| x.* = random.random().float(f64);
        }
        const found = try match(a, &from, &to);
        var best = std.math.inf(f64);
        for (0..3125) |code| {
            var total: f64 = 0;
            var used: u32 = 0;
            var rest = code;
            for (from) |p| {
                const q = to[rest % 5];
                used |= @as(u32, 1) << @intCast(rest % 5);
                rest /= 5;
                total += (p[0] - q[0]) * (p[0] - q[0]) + (p[1] - q[1]) * (p[1] - q[1]);
            }
            if (used == 31) best = @min(best, total);
        }
        var total: f64 = 0;
        for (from, found) |p, j| total += (p[0] - to[j][0]) * (p[0] - to[j][0]) + (p[1] - to[j][1]) * (p[1] - to[j][1]);
        try std.testing.expectApproxEqAbs(best, total, 1e-12);
    }
}
