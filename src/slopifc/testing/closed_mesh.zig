const std = @import("std");
const tax = @import("../geom/taxonomy.zig");
const vec = @import("../geom/vec.zig");

pub const Measure = struct { volume: f64, lo: tax.Point3, hi: tax.Point3 };

/// The enclosed volume and bounds, after checking that every directed edge
/// meets exactly one opposite edge.
pub fn measure(a: std.mem.Allocator, solid: tax.Faceted) !Measure {
    var edges: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
    defer edges.deinit(a);
    var out = Measure{ .volume = 0, .lo = @splat(std.math.inf(f64)), .hi = @splat(-std.math.inf(f64)) };
    for (solid.tris) |t| {
        for (0..3) |i| {
            const slot = try edges.getOrPut(a, .{ t[i], t[(i + 1) % 3] });
            try std.testing.expect(!slot.found_existing);
        }
        const p = solid.verts[t[0]];
        out.volume += vec.dot(p, vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
        for (t) |i| for (solid.verts[i], &out.lo, &out.hi) |value, *lo, *hi| {
            lo.* = @min(lo.*, value);
            hi.* = @max(hi.*, value);
        };
    }
    var directed = edges.keyIterator();
    while (directed.next()) |edge| try std.testing.expect(edges.contains(.{ edge[1], edge[0] }));
    return out;
}

pub fn expect(a: std.mem.Allocator, solid: tax.Faceted, volume: f64, lo: tax.Point3, hi: tax.Point3, tolerance: f64) !void {
    const found = try measure(a, solid);
    try std.testing.expectApproxEqAbs(volume, found.volume, tolerance);
    for (lo, found.lo) |want, have| try std.testing.expectApproxEqAbs(want, have, tolerance);
    for (hi, found.hi) |want, have| try std.testing.expectApproxEqAbs(want, have, tolerance);
}
