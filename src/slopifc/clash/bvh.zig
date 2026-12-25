const std = @import("std");
const t = @import("types.zig");
const Box = t.Box;
pub const Node = extern struct {
    min: [3]f32,
    first: u32,
    max: [3]f32,
    count: u32,
    noinline fn round(v: f64, lower: bool) f32 {
        const f: f32 = @floatCast(v);
        return if ((lower and f > v) or (!lower and f < v)) std.math.nextAfter(f32, f, if (lower) -std.math.inf(f32) else std.math.inf(f32)) else f;
    }
    noinline fn init(b: Box, first: u32, count: u32) Node {
        var n = Node{ .min = undefined, .max = undefined, .first = first, .count = count };
        for (0..3) |i| {
            n.min[i] = round(@as([3]f64, b.lo)[i], true);
            n.max[i] = round(@as([3]f64, b.hi)[i], false);
        }
        return n;
    }
    pub fn box(n: Node) Box {
        return .{ .lo = .{ n.min[0], n.min[1], n.min[2] }, .hi = .{ n.max[0], n.max[1], n.max[2] } };
    }
};
comptime {
    std.debug.assert(@sizeOf(Node) == 32);
}
pub const Tree = struct {
    nodes: []Node,
    ids: []u32,
    cap: usize = 0,
    pub fn deinit(self: Tree, a: std.mem.Allocator) void {
        if (self.cap != 0) a.free(self.nodes.ptr[0..self.cap]) else if (self.nodes.len != 0) a.free(self.nodes);
        if (self.ids.len != 0) a.free(self.ids);
    }
    // Children are adjacent. `cap` tracks the exact allocated `nodes` capacity
    // so callers building in a general-purpose scratch allocator can free cleanly.
    pub fn build(a: std.mem.Allocator, boxes: []const Box, control: *t.Control) !Tree {
        if (boxes.len == 0) return .{ .nodes = &.{}, .ids = &.{}, .cap = 0 };
        const nodes = try a.alloc(Node, boxes.len * 2);
        errdefer a.free(nodes);
        const ids = try a.alloc(u32, boxes.len);
        errdefer a.free(ids);
        for (ids, 0..) |*id, i| id.* = @intCast(i);
        const Range = struct { node: u32, start: u32, end: u32, depth: u32 };
        var stack: [64]Range = undefined;
        stack[0] = .{ .node = 0, .start = 0, .end = @intCast(ids.len), .depth = 0 };
        var sp: usize = 1;
        var used: u32 = 1;
        while (sp > 0) {
            sp -= 1;
            const r = stack[sp];
            const part = ids[r.start..r.end];
            var bounds = Box{};
            var cent = Box{};
            for (part) |id| {
                try control.tick();
                bounds = bounds.join(boxes[id]);
                cent = cent.join(Box.point(boxes[id].center()));
            }
            nodes[r.node] = Node.init(bounds, r.start, @intCast(part.len));
            if (part.len <= 4) continue;
            var best = t.inf;
            var axis: usize = 0;
            var split: f64 = 0;
            if (r.depth < 32) {
                for (0..3) |k| {
                    const span = @as([3]f64, cent.hi)[k] - @as([3]f64, cent.lo)[k];
                    if (span <= 0) continue;
                    var bins: [8]Box = @splat(.{});
                    var counts: [8]u32 = @splat(0);
                    for (part) |id| {
                        const bin: usize = @intFromFloat(@min(7, (@as([3]f64, boxes[id].center())[k] - @as([3]f64, cent.lo)[k]) / span * 8));
                        bins[bin] = bins[bin].join(boxes[id]);
                        counts[bin] += 1;
                    }
                    var suffix: [8]Box = undefined;
                    suffix[7] = bins[7];
                    for (0..7) |j| {
                        const i = 6 - j;
                        suffix[i] = bins[i].join(suffix[i + 1]);
                    }
                    var left = Box{};
                    var nl: u32 = 0;
                    for (0..7) |i| {
                        left = left.join(bins[i]);
                        nl += counts[i];
                        if (nl == 0 or nl == part.len) continue;
                        const cost = left.area() * @as(f64, @floatFromInt(nl)) + suffix[i + 1].area() * @as(f64, @floatFromInt(part.len - nl));
                        if (cost < best) {
                            best = cost;
                            axis = k;
                            split = @as([3]f64, cent.lo)[k] + span * @as(f64, @floatFromInt(i + 1)) / 8;
                        }
                    }
                }
            }
            var mid: u32 = r.start;
            if (best < t.inf) for (r.start..r.end) |i| {
                if (@as([3]f64, boxes[ids[i]].center())[axis] < split) {
                    std.mem.swap(u32, &ids[mid], &ids[i]);
                    mid += 1;
                }
            };
            if (mid == r.start or mid == r.end) mid = r.start + (r.end - r.start) / 2;
            nodes[r.node].first = used;
            nodes[r.node].count = 0;
            stack[sp] = .{ .node = used, .start = r.start, .end = mid, .depth = r.depth + 1 };
            stack[sp + 1] = .{ .node = used + 1, .start = mid, .end = r.end, .depth = r.depth + 1 };
            used += 2;
            sp += 2;
        }
        return .{ .nodes = nodes[0..used], .ids = ids, .cap = nodes.len };
    }
};
