const std = @import("std");
const vec = @import("vec.zig");
const V = vec.Vec3;
const Tri = [3]u32;

// A row of holes can leave near-collinear ears that vanish when stored as
// f32. Replace an internal diagonal only if the two new triangles have
// positive winding in both representations. No boundary vertex moves.
fn stored(p: V) V {
    return .{ @as(f32, @floatCast(p[0])), @as(f32, @floatCast(p[1])), @as(f32, @floatCast(p[2])) };
}

fn facing(verts: []const V, t: Tri, normal: V, comptime rounded: bool) f64 {
    const a = if (rounded) stored(verts[t[0]]) else verts[t[0]];
    const b = if (rounded) stored(verts[t[1]]) else verts[t[1]];
    const c = if (rounded) stored(verts[t[2]]) else verts[t[2]];
    return vec.dot(normal, vec.cross(vec.sub(b, a), vec.sub(c, a)));
}

pub fn repair(verts: []const V, tris: []Tri, normal: V) void {
    var remaining: usize = 65536;
    for (0..4) |_| {
        var changed = false;
        triangle: for (tris) |*t| {
            if (facing(verts, t.*, normal, true) > 0) continue;
            for (tris) |*q| {
                if (q == t) continue;
                if (remaining == 0) return;
                remaining -= 1;
                for (t.*, 0..) |x, i| {
                    const y = t.*[(i + 1) % 3];
                    for (q.*, 0..) |b, j| {
                        if (b != y or q.*[(j + 1) % 3] != x) continue;
                        const z = t.*[(i + 2) % 3];
                        const w = q.*[(j + 2) % 3];
                        const left = Tri{ z, w, y };
                        const right = Tri{ w, z, x };
                        if (!(facing(verts, left, normal, false) > 0 and facing(verts, right, normal, false) > 0 and
                            facing(verts, left, normal, true) > 0 and facing(verts, right, normal, true) > 0)) continue;
                        t.* = left;
                        q.* = right;
                        changed = true;
                        continue :triangle;
                    }
                }
            }
        }
        if (!changed) return;
    }
}

test "holed planar face repairs a collapsed ear without changing boundary winding" {
    const vertices = [_]V{ .{ 0, 1, 0 }, .{ 2, 1, 0 }, .{ 1, 1 + 1e-9, 0 }, .{ 1, 0, 0 } };
    const normal: V = .{ 0, 0, 1 };
    var tris = [_]Tri{ .{ 0, 1, 2 }, .{ 1, 0, 3 } };
    try std.testing.expect(facing(&vertices, tris[0], normal, false) > 0);
    try std.testing.expectEqual(0, facing(&vertices, tris[0], normal, true));
    repair(&vertices, &tris, normal);
    try std.testing.expectEqual([_]Tri{ .{ 2, 3, 1 }, .{ 3, 2, 0 } }, tris);
    for (tris) |t| {
        try std.testing.expect(facing(&vertices, t, normal, true) > 0);
        try std.testing.expect(facing(&vertices, t, normal, false) > 0);
    }
}

test "planar ear repair preserves nonconvex and resolved triangle pairs" {
    const normal: V = .{ 0, 0, 1 };
    const pair = [_]Tri{ .{ 0, 1, 2 }, .{ 1, 0, 3 } };
    var tris = pair;
    const reflex = [_]V{ .{ 0, 1, 0 }, .{ 2, 1, 0 }, .{ 3, 1 + 1e-9, 0 }, .{ 1, 0, 0 } };
    repair(&reflex, &tris, normal);
    try std.testing.expectEqual(pair, tris);
    const valid = [_]V{ .{ 0, 1, 0 }, .{ 2, 1, 0 }, .{ 1, 1.01, 0 }, .{ 1, 0, 0 } };
    repair(&valid, &tris, normal);
    try std.testing.expectEqual(pair, tris);
}
