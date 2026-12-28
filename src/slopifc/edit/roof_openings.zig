const std = @import("std");
const c = @import("bim_common.zig");
const Graph = @import("authoring_context.zig").Graph;

/// Voids are independent products. Never include them among the owned
/// placements of a roof or slope: changePlacement must branch above them.
pub fn checkHosts(g: *const Graph, host: u64) !void {
    for (try g.related(host, "IFCRELVOIDSELEMENT")) |rel| {
        const opening = try g.link(rel, 5);
        if (try g.link(rel, 4) != host or !g.isA(opening, "IFCOPENINGELEMENT")) return error.UnsupportedBody;
        if ((try g.related(opening, "IFCRELVOIDSELEMENT")).len != 1) return error.AmbiguousHost;
    }
}

pub const Face = struct {
    // In the new roof placement the underside is z = intercept + gradient*y.
    // Shed placement already follows the pitch. Gable placement follows the ridge.
    outline: c.Ring,
    gradient: f64 = 0,
    intercept: f64 = 0,
    depth: f64,
};

/// Intersect every generator of a polygonal cutter with both faces. Checking
/// just its centre would allow an edit to turn a through hole into a recess.
pub fn checkCuts(g: *const Graph, host: u64, at: u64, face: Face, scale: f64) !void {
    const rels = try g.related(host, "IFCRELVOIDSELEMENT");
    if (rels.len == 0) return;
    const bottom = try g.a.alloc(c.Ring, rels.len + 1);
    const top = try g.a.alloc(c.Ring, rels.len + 1);
    bottom[0] = face.outline;
    top[0] = face.outline;
    for (rels, 1..) |rel, i| {
        const opening = try g.link(rel, 5);
        const sweep = try c.readExtrudedPolygon(g, opening);
        if (sweep.loops.len != 1) return error.UnsupportedBody;
        const frame = (try g.relativePlacement(try g.link(opening, 5), at)).compose(sweep.frame);
        const d = frame.axes[2];
        const rate = d[2] - face.gradient * d[1];
        if (@abs(rate) < 1e-9) return error.UnsupportedBody;
        for ([_][]c.Ring{ bottom, top }, [_]f64{ 0, face.depth }) |rings, offset| {
            const points = try g.a.alloc(c.XY, sweep.loops[0].len);
            for (sweep.loops[0], points) |xy, *out| {
                const p = frame.compose(.{ .origin = .{ xy[0], xy[1], 0 } }).origin;
                const t = (face.intercept + offset + face.gradient * p[1] - p[2]) / rate;
                if (!(t >= -1e-9 / scale and t <= sweep.depth + 1e-9 / scale)) return error.UnsupportedBody;
                out.* = .{ p[0] + t * d[0], p[1] + t * d[1] };
            }
            rings[i] = points;
        }
    }
    try c.rings.validate(g.a, bottom, scale);
    try c.rings.validate(g.a, top, scale);
    try checkTravel(bottom, top, c.rings.separation(face.outline, scale));
}

/// Cross-sections translate linearly between faces. In the other ring's
/// moving frame, each vertex follows a segment. Check both directions so
/// even a re-entrant corner cannot enter a cut halfway through the roof.
fn checkTravel(bottom: []const c.Ring, top: []const c.Ring, clearance: f64) !void {
    var budget: usize = c.rings.max_comparisons;
    for (bottom, top, 0..) |ring, end, i| {
        const shift = c.sub(end[0], ring[0]);
        for (bottom, top, 0..) |other, other_end, j| {
            if (i == j) continue;
            const relative = c.sub(shift, c.sub(other_end[0], other[0]));
            if (relative[0] == 0 and relative[1] == 0) continue;
            if (ring.len > budget / other.len) return error.ProfileTooComplex;
            budget -= ring.len * other.len;
            for (ring) |p| {
                const q = c.advance(p, relative, 1);
                for (other, 0..) |a, k| {
                    if (c.rings.segmentDistance(p, q, a, other[(k + 1) % other.len]) < clearance) return error.UnsupportedBody;
                }
            }
        }
    }
}

test "cuts disjoint on both faces may meet within the roof" {
    const a = [_]c.XY{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    const b = [_]c.XY{ .{ 3, 0 }, .{ 4, 0 }, .{ 4, 1 }, .{ 3, 1 } };
    try checkTravel(&.{ &a, &b }, &.{ &a, &b }, 1e-5);
    try std.testing.expectError(error.UnsupportedBody, checkTravel(&.{ &a, &b }, &.{ &b, &a }, 1e-5));
}
