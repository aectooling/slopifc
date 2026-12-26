//! On-demand measurements of the final, local, metre-valued render mesh.
const std = @import("std");
const vec = @import("vec.zig");
const determinant = @import("body_determinant.zig");
const binary32Area = @import("render_matrix.zig").binary32Area;
const V = vec.Vec3;
const none = std.math.maxInt(u32);

// Compensate for cancellation between tetrahedra (including cavity shells).
const Sum = struct {
    value: f64 = 0,
    correction: f64 = 0,

    fn add(self: *Sum, x: f64) void {
        const s = self.value + x;
        self.correction += if (@abs(self.value) >= @abs(x)) (self.value - s) + x else (x - s) + self.value;
        self.value = s;
    }

    fn total(self: Sum) f64 {
        return self.value + self.correction;
    }
};

fn next(i: u32) u32 {
    return if (i % 3 == 2) i - 2 else i + 1;
}

fn manifold(scratch: std.mem.Allocator, ids: []const u32, vertex_count: u32) !bool {
    if (ids.len < 12 or ids.len % 2 != 0) return false;
    var edges: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer edges.deinit(scratch);
    try edges.ensureTotalCapacity(scratch, @intCast(ids.len / 2));
    const twin = try scratch.alloc(u32, ids.len);
    defer scratch.free(twin);
    for (ids, 0..) |a, i| {
        const b = ids[next(@intCast(i))];
        const key = (@as(u64, @min(a, b)) << 32) | @max(a, b);
        if (edges.getPtr(key)) |first| {
            if (first.* == none or ids[first.*] != b) return false;
            twin[i] = first.*;
            twin[first.*] = @intCast(i);
            first.* = none; // A third use must fail even if a fourth would balance it.
        } else {
            if (edges.count() == ids.len / 2) return false;
            edges.putAssumeCapacity(key, @intCast(i));
        }
    }
    // Each edge now occurs twice in opposite directions. Walking across the
    // twin and around its face permutes the outgoing corners of each vertex.
    // More cycles than vertices means a pinch (two fans sharing just a point).
    var fans: usize = 0;
    for (twin, 0..) |other, start| {
        if (other == none) continue;
        fans += 1;
        var i: u32 = @intCast(start);
        var size: usize = 0;
        while (twin[i] != none) {
            const j = next(twin[i]);
            twin[i] = none;
            i = j;
            size += 1;
        }
        if (size < 3) return false; // Coincident, oppositely wound triangle pair.
    }
    return fans == vertex_count;
}

pub const Facts = struct { closed: bool, area: f64, volume: f64 };

pub const Shape = struct {
    local: Facts,
    // Twice the oriented area of each face. Under nonuniform scale, surface
    // area depends on direction and cannot be recovered from one scalar.
    normals: []const V,
    areas: std.AutoHashMapUnmanaged([9]u32, f64) = .empty,

    /// Column-major render matrix. Translation and the optional model origin
    /// cancel from all three measurements, even far outside f32 resolution.
    pub fn placed(self: *Shape, scratch: std.mem.Allocator, m: *const [16]f32) !Facts {
        const x: V = .{ m[0], m[1], m[2] };
        const y: V = .{ m[4], m[5], m[6] };
        const z: V = .{ m[8], m[9], m[10] };
        const yz = vec.cross(y, z);
        var det = @abs(vec.dot(x, yz));
        if (!std.math.isFinite(det)) return error.InvalidGeometry;
        if (self.local.closed and det <= determinant.errorBound(x, y, z)) {
            var exact: determinant.Exact = .{};
            exact.add(m[0..3].*, m[4..7].*, m[8..11].*);
            det = exact.magnitude();
        }
        const closed = self.local.closed and det != 0;
        const scale2 = vec.dot(x, x);
        const area = if (scale2 == vec.dot(y, y) and scale2 == vec.dot(z, z) and
            vec.dot(x, y) == 0 and vec.dot(y, z) == 0 and vec.dot(z, x) == 0)
            self.local.area * scale2
        else area: {
            const key: [9]u32 = @bitCast(m[0..3].* ++ m[4..7].* ++ m[8..11].*);
            const entry = try self.areas.getOrPut(scratch, key);
            if (!entry.found_existing) {
                // (M a) x (M b) = cofactor(M) (a x b), including reflections.
                const zx = vec.cross(z, x);
                const xy = vec.cross(x, y);
                var sum: Sum = .{};
                for (self.normals) |n| {
                    const t = vec.add(vec.add(vec.scale(yz, n[0]), vec.scale(zx, n[1])), vec.scale(xy, n[2]));
                    sum.add(vec.length(t));
                }
                entry.value_ptr.* = sum.total() / 2;
            }
            break :area entry.value_ptr.*;
        };
        return .{ .closed = closed, .area = area, .volume = if (closed) self.local.volume * det else std.math.nan(f64) };
    }
};

// Opposite edge uses cancel the origin terms on a manifold. Summing the
// original f32 triples directly avoids any rounding in vertex differences.
fn exactVolume6(vertices: []const f32, stride: usize, base: u32, indices: []const u32) f64 {
    var exact: determinant.Exact = .{};
    for (0..indices.len / 3) |i| {
        var p: [3][3]f32 = undefined;
        for (&p, 0..) |*xyz, k| {
            xyz.* = vertices[(indices[3 * i + k] - base) * stride ..][0..3].*;
        }
        exact.add(p[0], p[1], p[2]);
    }
    return exact.magnitude();
}

/// The caller resets the scratch arena after the last placement of this shape.
/// Indices are chunk-relative, while vertices starts at the geometry's base.
pub fn measure(scratch: std.mem.Allocator, vertices: []const f32, stride: usize, base: u32, indices: []const u32) !Shape {
    if ((stride != 3 and stride != 6) or vertices.len % stride != 0 or indices.len % 3 != 0) return error.InvalidGeometry;
    // Both maps use a u32 power-of-two capacity with a load factor below one.
    if (indices.len > (1 << 30)) return error.GeometryTooLarge;
    var positions: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
    defer positions.deinit(scratch);
    try positions.ensureTotalCapacity(scratch, @intCast(@min(indices.len, vertices.len / stride)));
    const ids = try scratch.alloc(u32, indices.len);
    const normals = try scratch.alloc(V, indices.len / 3);
    var origin: V = undefined;
    var area2: Sum = .{};
    var volume6: Sum = .{};
    var bound: f64 = 0;
    var degenerate = false;
    for (normals, 0..) |*n, i| {
        var p: [3]V = undefined;
        for (0..3) |k| {
            const index = indices[3 * i + k];
            if (index < base or index - base >= vertices.len / stride) return error.InvalidGeometry;
            const xyz = vertices[(index - base) * stride ..][0..3];
            // Shading splits copy the exact xyz. Normalize signed zero only.
            var key: [3]u32 = undefined;
            for (xyz, 0..) |v, axis| {
                if (!std.math.isFinite(v)) return error.InvalidGeometry;
                key[axis] = if (v == 0) 0 else @bitCast(v);
                p[k][axis] = v;
            }
            const entry = positions.getOrPutAssumeCapacity(key);
            if (!entry.found_existing) entry.value_ptr.* = positions.count() - 1;
            ids[3 * i + k] = entry.value_ptr.*;
        }
        if (i == 0) origin = p[0];
        const a = vec.sub(p[0], origin);
        const b = vec.sub(p[1], p[0]);
        const c = vec.sub(p[2], p[0]);
        // Subtracting a distant corner can erase a short edge or give a
        // collinear face a nonzero cross. Resolve cancellation per component.
        n.* = binary32Area(p, vec.cross(b, c));
        const length = vec.length(n.*);
        if (length == 0) degenerate = true;
        area2.add(length);
        volume6.add(vec.dot(a, n.*));
        bound += determinant.errorBound(a, b, c);
    }
    const valid = !degenerate and try manifold(scratch, ids, positions.count());
    const estimate = @abs(volume6.total());
    const volume = if (valid and estimate <= bound) exactVolume6(vertices, stride, base, indices) / 6 else estimate / 6;
    const closed = valid and volume != 0;
    return .{
        .local = .{ .closed = closed, .area = area2.total() / 2, .volume = if (closed) volume else std.math.nan(f64) },
        .normals = normals,
    };
}

const tetra = [_]u32{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3 };

test "body metrics recover cancelled normal components and reject collinear faces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = 0x1.4p-54;
    for ([_][3]u32{ .{ 0, 1, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 } }) |face| {
        const thin = try measure(a, &.{ 1, 3, 0, 0, 0, 0, t, 0, t }, 3, 0, &face);
        try std.testing.expectEqual(V{ -3 * t, t, 3 * t }, thin.normals[0]);
        // 1 - t rounds down, but 3 - 3t rounds to 3. The naive cross
        // therefore gives a spurious nonzero area from the first corner.
        const line = try measure(a, &.{ 1, 3, 0, 0, 0, 0, t, 3 * t, 0 }, 3, 0, &face);
        try std.testing.expectEqual(V{ 0, 0, 0 }, line.normals[0]);
        try std.testing.expectEqual(0, line.local.area);
    }
}

test "body metrics reuse nonuniform area across translated copies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var shape = try measure(a, &.{ 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3 }, 3, 0, &tetra);
    var m = [_]f32{ -2, 0, 0, 0, 0, 1, 0, 0, 0, 0, 3, 0, 0, 0, 0, 1 };
    for (0..100) |i| {
        m[12] = @as(f32, @floatFromInt(i)) * 1e12;
        const facts = try shape.placed(a, &m);
        try std.testing.expect(facts.closed);
        try std.testing.expectApproxEqAbs(20 + @sqrt(@as(f64, 166)), facts.area, 1e-12);
        try std.testing.expectEqual(6, facts.volume);
    }
    try std.testing.expectEqual(1, shape.areas.count());
}

test "body metrics require one fan and exactly two opposite uses of each edge" {
    const a = std.testing.allocator;
    try std.testing.expect(try manifold(a, &tetra, 4));
    try std.testing.expect(!try manifold(a, &(tetra ++ tetra), 4));
    var flipped = tetra;
    std.mem.swap(u32, &flipped[0], &flipped[1]);
    try std.testing.expect(!try manifold(a, &flipped, 4));
    // The second tetrahedron shares only point zero.
    const touching = tetra ++ [_]u32{ 0, 5, 4, 0, 4, 6, 0, 6, 5, 4, 5, 6 };
    try std.testing.expect(!try manifold(a, &touching, 7));
    const separate = tetra ++ [_]u32{ 7, 5, 4, 7, 4, 6, 7, 6, 5, 4, 5, 6 };
    try std.testing.expect(try manifold(a, &separate, 8));
}

test "body metrics match exact positions across shading splits and preserve a one-ulp gap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const points = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 2, 0 }, .{ 0, 0, 3 } };
    var vertices: [6 * tetra.len]f32 = undefined;
    var indices: [tetra.len]u32 = undefined;
    for (tetra, 0..) |id, k| {
        vertices[6 * k ..][0..6].* = points[id] ++ [3]f32{ @floatFromInt(k), 0, 0 };
        indices[k] = @intCast(k + 8);
    }
    vertices[0] = -0.0;
    const whole = (try measure(a, &vertices, 6, 8, &indices)).local;
    try std.testing.expectEqual(Facts{ .closed = true, .area = 9, .volume = 1 }, whole);
    vertices[12] = std.math.nextAfter(f32, 1, 2);
    const gap = (try measure(a, &vertices, 6, 8, &indices)).local;
    try std.testing.expect(!gap.closed and std.math.isNan(gap.volume));
    try std.testing.expectError(error.InvalidGeometry, measure(a, &vertices, 6, 9, &indices));
}

test "body metrics handle empty, collapsed and translated triangles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty = (try measure(a, &.{}, 3, 0, &.{})).local;
    try std.testing.expect(!empty.closed and empty.area == 0 and std.math.isNan(empty.volume));
    const q = 1048576;
    const points = [_]f32{ q, q, q, q + 1, q, q, q, q + 2, q, q, q, q + 3, q + 2, q, q };
    const whole = (try measure(a, &points, 3, 0, &tetra)).local;
    try std.testing.expectEqual(Facts{ .closed = true, .area = 9, .volume = 1 }, whole);
    for ([_][3]u32{ .{ 0, 1, 1 }, .{ 0, 1, 4 } }) |extra| {
        const broken = (try measure(a, &points, 3, 0, &(tetra ++ extra))).local;
        try std.testing.expect(!broken.closed and broken.area == 9 and std.math.isNan(broken.volume));
    }
}
