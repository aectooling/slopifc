//! Cylindrical faces bounded by two generators and two sampled curves.
//! Keep the shared boundary vertices, even when the two rims use different
//! sample counts or one is a spline that changes height along the cylinder.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const Context = @import("advanced_brep.zig").Context;
const V = vec.Vec3;
const Triangles = std.ArrayListUnmanaged([3]u32);
const UV = struct { angle: f64, height: f64 };
const invalid = error.MalformedGeometry;
const unsupported = error.UnsupportedEntity;

pub fn append(ctx: *Context, surface: Entity, same_sense: bool, loops: []const []const u32) mapping.Error!void {
    if (loops.len != 1) return unsupported;
    const pos = ctx.file.refAt(surface, 0) orelse return invalid;
    if (!pos.isType("IFCAXIS2PLACEMENT3D")) return invalid;
    const frame = mapping.strictAxisPlacementTransform(ctx.file, pos.id) orelse return invalid;
    const radius = (surface.valueAt(1) orelse return invalid).asReal() orelse return invalid;
    // Spline trims may approximate the analytical surface. Do not move the
    // edge shared with a neighbouring face, or admit a grossly off-axis rim.
    const chord = if (ctx.quality) |q| q.chord_error orelse return invalid else std.math.inf(f64);
    try strip(ctx.alloc, &ctx.tris, ctx.verts.items, loops[0], frame, radius, @min(chord, radius * 1e-3), same_sense);
}

fn next(i: usize, n: usize) usize {
    return if (i + 1 == n) 0 else i + 1;
}

fn delta(a: f64, b: f64) f64 {
    const d = b - a;
    if (d > std.math.pi) return d - std.math.tau;
    if (d < -std.math.pi) return d + std.math.tau;
    return d;
}

fn strip(alloc: std.mem.Allocator, tris: *Triangles, verts: []const V, loop: []const u32, frame: mapping.Mat4, radius: f64, tolerance: f64, same_sense: bool) mapping.Error!void {
    if (!(radius > 0) or !std.math.isFinite(radius)) return invalid;
    const n = loop.len;
    if (n < 4) return unsupported;
    if (n > 65536) return error.GeometryTooLarge;
    var local: [128]UV = undefined;
    const uv = if (n <= local.len) local[0..n] else try alloc.alloc(UV, n);
    defer if (n > local.len) alloc.free(uv);
    const origin = frame.transformPoint(.{ 0, 0, 0 });
    const x = frame.transformVec(.{ 1, 0, 0 });
    const y = frame.transformVec(.{ 0, 1, 0 });
    const z = frame.transformVec(.{ 0, 0, 1 });
    for (loop, uv) |idx, *q| {
        const v = vec.sub(verts[idx], origin);
        const u = vec.dot(v, x);
        const w = vec.dot(v, y);
        q.* = .{ .angle = std.math.atan2(w, u), .height = vec.dot(v, z) };
        if (!std.math.isFinite(q.height) or !(@abs(@sqrt(u * u + w * w) - radius) <= tolerance)) return invalid;
    }

    // In the unwrapped (angle,height) plane the generators run vertically,
    // one up and one down. Splitting here also handles a rim crossing ±pi.
    var up: ?usize = null;
    var down: ?usize = null;
    for (uv, 0..) |p, i| {
        const q = uv[next(i, n)];
        if (@abs(delta(p.angle, q.angle)) > 1e-9) continue;
        if (p.height == q.height) return invalid;
        const slot = if (p.height < q.height) &up else &down;
        if (slot.* != null) return unsupported;
        slot.* = i;
    }
    var upper = down orelse return unsupported;
    var lower = next(upper, n);
    const end_low = up orelse return unsupported;
    const end_high = next(end_low, n);
    if (lower == end_low or upper == end_high) return unsupported;
    const positive = delta(uv[lower].angle, uv[next(lower, n)].angle) > 0;
    const sign: f64 = if (positive) 1 else -1;
    // Accumulate both rims from the same seam. A reversal, an extra turn
    // or a different sweep on the two sides is not a simple strip.
    for ([_]bool{ true, false }) |forward| {
        var i = if (forward) lower else upper;
        var previous = uv[i].angle;
        uv[i].angle = 0;
        while (i != (if (forward) end_low else end_high)) {
            const j = if (forward) next(i, n) else if (i == 0) n - 1 else i - 1;
            const step = sign * delta(previous, uv[j].angle);
            if (!(step > 0 and step < std.math.pi)) return unsupported;
            previous = uv[j].angle;
            uv[j].angle = uv[i].angle + step;
            if (uv[j].angle > std.math.tau + 1e-9) return unsupported;
            i = j;
        }
    }
    if (@abs(uv[end_high].angle - uv[end_low].angle) > 2e-9) return invalid;
    uv[end_high].angle = uv[end_low].angle;
    const original = tris.items.len;
    try tris.ensureUnusedCapacity(alloc, n - 2);
    errdefer tris.items.len = original;
    // Advance the next angular sample on either rim, retaining every edge.
    while (lower != end_low or upper != end_high) {
        const l = next(lower, n);
        const h = if (upper == 0) n - 1 else upper - 1;
        const advance_low = upper == end_high or (lower != end_low and uv[l].angle <= uv[h].angle);
        const mid = if (advance_low) l else h;
        const a = uv[lower];
        const b = uv[mid];
        const c = uv[upper];
        if (!((b.angle - a.angle) * (c.height - a.height) > (c.angle - a.angle) * (b.height - a.height))) return invalid;
        tris.appendAssumeCapacity(if (positive == same_sense) .{ loop[lower], loop[mid], loop[upper] } else .{ loop[lower], loop[upper], loop[mid] });
        if (advance_low) lower = l else upper = h;
    }
}

test "cylindrical strip crosses the angular seam, preserving both unequal rims and face sense" {
    const a = std.testing.allocator;
    var tris: Triangles = .empty;
    defer tris.deinit(a);
    const v = [_]V{ .{ -0.6, 0.8, 0 }, .{ -1, 0, -0.25 }, .{ -0.6, -0.8, 0 }, .{ -0.6, -0.8, 1 }, .{ -0.8, -0.6, 1 }, .{ -0.8, 0.6, 1 }, .{ -0.6, 0.8, 1 } };
    const forward = [_]u32{ 4, 5, 6, 0, 1, 2, 3 };
    const reverse = [_]u32{ 3, 2, 1, 0, 6, 5, 4 };
    for ([_][]const u32{ &forward, &reverse }) |loop| for ([_]bool{ true, false }) |sense| {
        tris.clearRetainingCapacity();
        try strip(a, &tris, &v, loop, .identity(), 1, 1e-8, sense);
        try std.testing.expectEqual(v.len - 2, tris.items.len);
        var boundary: [v.len]usize = @splat(0);
        for (tris.items) |tri| {
            const n = vec.cross(vec.sub(v[tri[1]], v[tri[0]]), vec.sub(v[tri[2]], v[tri[0]]));
            try std.testing.expect(if (sense) n[0] < 0 else n[0] > 0);
            for (tri, 0..) |idx, i| {
                const j = tri[(i + 1) % 3];
                if (sense and j == next(idx, v.len)) boundary[idx] += 1;
                if (!sense and idx == next(j, v.len)) boundary[j] += 1;
            }
        }
        for (boundary) |count| try std.testing.expectEqual(1, count);
    };
}

test "cylindrical strip refuses a crossed or off-surface boundary" {
    const a = std.testing.allocator;
    var tris: Triangles = .empty;
    defer tris.deinit(a);
    var v = [_]V{ .{ 1, 0, 0 }, .{ 0.6, 0.8, 2 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0.6, 0.8, 1 }, .{ 1, 0, 1 } };
    const loop = [_]u32{ 0, 1, 2, 3, 4, 5 };
    try std.testing.expectError(invalid, strip(a, &tris, &v, &loop, .identity(), 1, 1e-8, true));
    try std.testing.expectEqual(0, tris.items.len);
    v[1] = .{ 0.6, 0.9, 0 };
    try std.testing.expectError(invalid, strip(a, &tris, &v, &loop, .identity(), 1, 1e-8, true));
}
