//! Render-only crease normals. Work on uploaded triangles after all topology
//! checks so a shading seam cannot turn into a hole during validation.
const std = @import("std");
const vec = @import("vec.zig");
const V = vec.Vec3;

// Store the smaller endpoint for the common comparison. The other endpoint
// lives in the source triangle and is needed only to break ties.
const Edge = struct {
    low: u32,
    corner: u32,

    fn high(e: Edge, indices: []const u32) u32 {
        return @max(indices[e.corner], indices[next(e.corner)]);
    }

    fn less(indices: []const u32, l: Edge, r: Edge) bool {
        return if (l.low != r.low) l.low < r.low else l.high(indices) < r.high(indices);
    }
};

fn next(i: u32) u32 {
    return if (i % 3 == 2) i - 2 else i + 1;
}

fn root(parent: []u32, start: u32) u32 {
    var i = start;
    while (parent[i] != i) {
        parent[i] = parent[parent[i]];
        i = parent[i];
    }
    return i;
}

fn join(parent: []u32, i: u32, j: u32) void {
    const a = root(parent, i);
    const b = root(parent, j);
    parent[@max(a, b)] = @min(a, b);
}

fn position(fields: []const f32, index: u32) V {
    const point = fields[3 * @as(usize, index) ..][0..3];
    return .{ point[0], point[1], point[2] };
}

fn unit(n: V) V {
    const length = vec.length(n);
    return if (length > 0 and std.math.isFinite(length)) vec.scale(n, 1 / length) else .{ 0, 0, 0 };
}

/// One set of arrays per input chunk, reused by all its meshes.
pub const Scratch = struct {
    parents: []u32,
    faces: []V,
    edges: []Edge,
    cancellation: ?*const std.atomic.Value(u32),

    pub fn init(arena: std.mem.Allocator, corners: usize, cancellation: ?*const std.atomic.Value(u32)) !Scratch {
        return .{
            .parents = try arena.alloc(u32, corners),
            .faces = try arena.alloc(V, corners / 3),
            .edges = try arena.alloc(Edge, corners),
            .cancellation = cancellation,
        };
    }

    fn poll(self: Scratch, index: usize) !void {
        if (index % 1024 == 0) if (self.cancellation) |token| if (token.load(.monotonic) != 0) return error.Cancelled;
    }

    // Reuse the union-find array as a counting-sort directory before any
    // joins. Most meshes use far fewer vertices than triangle corners.
    fn orderEdges(self: Scratch, base: u32, vertex_count: usize, indices: []const u32) !void {
        const edges = self.edges[0..indices.len];
        const sort = @import("../wasm_sort.zig").sortUnstable;
        if (vertex_count > indices.len or indices.len < 24) {
            for (indices, 0..) |a, k| {
                try self.poll(k);
                const i: u32 = @intCast(k);
                edges[i] = .{ .low = @min(a, indices[next(i)]), .corner = i };
            }
            sort(Edge, edges, indices, Edge.less);
            return;
        }

        const ends = self.parents[0..vertex_count];
        @memset(ends, 0);
        for (indices, 0..) |a, k| {
            try self.poll(k);
            const low = @min(a, indices[next(@intCast(k))]);
            ends[low - base] += 1;
        }
        var total: u32 = 0;
        for (ends, 0..) |*slot, i| {
            try self.poll(i);
            const n = slot.*;
            slot.* = total;
            total += n;
        }
        for (indices, 0..) |a, k| {
            try self.poll(k);
            const i: u32 = @intCast(k);
            const low = @min(a, indices[next(i)]);
            const slot = &ends[low - base];
            edges[slot.*] = .{ .low = low, .corner = i };
            slot.* += 1;
        }
        // Few edges normally share a low endpoint. Keep a bounded sort
        // for high-valence fans and non-manifold inputs.
        var first: usize = 0;
        for (ends, 0..) |end, i| {
            try self.poll(i);
            const group = edges[first..end];
            if (group.len > 16) {
                sort(Edge, group, indices, Edge.less);
            } else if (group.len > 1) {
                std.sort.insertion(Edge, group, indices, Edge.less);
            }
            first = end;
        }
    }

    /// Each smooth fan has one output vertex. Only manifold edges with opposite
    /// directed uses can join two fans. Sharing just a point is not sufficient.
    pub fn prepare(self: Scratch, fields: []const f32, base: u32, indices: []const u32) !usize {
        const parents = self.parents[0..indices.len];
        const faces = self.faces[0 .. indices.len / 3];
        const edges = self.edges[0..indices.len];
        for (faces, 0..) |*n, ti| {
            try self.poll(ti);
            const t = indices[ti * 3 ..][0..3];
            const a = position(fields, t[0] - base);
            const b = position(fields, t[1] - base);
            const c = position(fields, t[2] - base);
            n.* = unit(vec.cross(vec.sub(b, a), vec.sub(c, a)));
        }
        try self.orderEdges(base, fields.len / 3, indices);
        for (parents, 0..) |*p, i| p.* = @intCast(i);
        var first: usize = 0;
        while (first < edges.len) {
            const e = edges[first];
            try self.poll(first);
            const high = e.high(indices);
            var end = first + 1;
            while (end < edges.len and edges[end].low == e.low and edges[end].high(indices) == high) : (end += 1)
                try self.poll(end);
            if (end - first == 2 and e.low != high) {
                const i = e.corner;
                const j = edges[first + 1].corner;
                if (indices[i] != indices[j] and vec.dot(faces[i / 3], faces[j / 3]) >= @cos(std.math.pi / 6.0)) {
                    join(parents, i, next(j));
                    join(parents, next(i), j);
                }
            }
            first = end;
        }
        // Roots always precede their members. Flatten first, then replace each
        // root with its new vertex index as we visit the corners in input order.
        var count: usize = 0;
        for (parents, 0..) |*p, k| {
            try self.poll(k);
            p.* = root(parents, @intCast(k));
            if (p.* == k) count += 1;
        }
        return std.math.mul(usize, count, 6) catch error.GeometryTooLarge;
    }

    pub fn write(self: Scratch, fields: []const f32, base: u32, indices: []u32, out: []f32, offset: u32) !void {
        const parents = self.parents[0..indices.len];
        const faces = self.faces[0 .. indices.len / 3];
        const count = out.len / 6;
        var written: u32 = 0;
        for (faces, 0..) |normal, ti| {
            try self.poll(ti);
            const t = indices[ti * 3 ..][0..3];
            const original = t.*;
            const p = [3]V{ position(fields, t[0] - base), position(fields, t[1] - base), position(fields, t[2] - base) };
            for (0..3) |corner| {
                const k = ti * 3 + corner;
                if (parents[k] == k) {
                    parents[k] = written;
                    const dst = out[6 * @as(usize, written) ..][0..6];
                    @memcpy(dst[0..3], fields[3 * @as(usize, original[corner] - base) ..][0..3]);
                    @memset(dst[3..6], 0);
                    written += 1;
                } else parents[k] = parents[parents[k]];
                const index = parents[k];
                t[corner] = offset + index;
                // Interior angles make a planar face's contribution independent
                // of how that face was triangulated.
                const a = vec.sub(p[(corner + 1) % 3], p[corner]);
                const b = vec.sub(p[(corner + 2) % 3], p[corner]);
                const angle = std.math.atan2(vec.length(vec.cross(a, b)), vec.dot(a, b));
                for (0..3) |axis| out[6 * @as(usize, index) + 3 + axis] += @floatCast(normal[axis] * angle);
            }
        }
        for (0..count) |i| {
            try self.poll(i);
            const n = out[6 * i + 3 ..][0..3];
            const average = unit(.{ n[0], n[1], n[2] });
            for (0..3) |axis| n[axis] = @floatCast(average[axis]);
        }
    }
};

test "crease edges match the unordered endpoint pairs of a full sort" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = try Scratch.init(arena.allocator(), 768, null);
    var prng = std.Random.DefaultPrng.init(73);
    const random = prng.random();
    var data: [768]u32 = undefined;
    var reference: [768]Edge = undefined;
    const base = 129;
    // Include high-valence vertices, repeated/degenerate triangles and
    // sparse geometry with more vertices than referenced corners.
    for ([_]u32{ 1, 2, 3, 8, 53, 256, 1024 }) |n| {
        for ([_]usize{ 0, 3, 21, 24, 27, 285, 768 }) |count| {
            const indices = data[0..count];
            for (indices) |*index| index.* = base + random.uintLessThan(u32, n);
            for (indices, 0..) |a, k| {
                const i: u32 = @intCast(k);
                reference[k] = .{ .low = @min(a, indices[next(i)]), .corner = i };
            }
            std.mem.sortUnstable(Edge, reference[0..count], indices, Edge.less);
            try scratch.orderEdges(base, n, indices);
            var seen: [768]bool = @splat(false);
            for (reference[0..count], scratch.edges[0..count]) |expected, actual| {
                try std.testing.expect(!seen[actual.corner]);
                seen[actual.corner] = true;
                try std.testing.expectEqual(expected.low, actual.low);
                try std.testing.expectEqual(expected.high(indices), actual.high(indices));
            }
        }
    }
}
