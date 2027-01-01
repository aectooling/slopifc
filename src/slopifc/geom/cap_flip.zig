//! Recut nearly flat triangles inside one source face.
//!
//! A corner lying almost on a longer diagonal leaves a cap: three distinct
//! corners, no usable altitude. f32 placement can collapse or reverse it. The
//! other diagonal of the same two triangles keeps every corner and boundary
//! edge, and moves the surface by at most the altitude of the cap.

const std = @import("std");
const vec = @import("vec.zig");
const V2 = vec.Vec2;
const V3 = vec.Vec3;

/// Largest cap altitude relative to the two triangles sharing the diagonal.
const max_altitude = 0x1p-20;
// Small, nearly planar quadrilaterals can also lose a corner on placement.
// Require a much larger gain and bound the displacement out of plane.
const planar_altitude = 2e-5;
const quad_lift = 1.5e-5;
const max_aspect = 0x1p-12;
/// A new cut must be clearly better, which also keeps flips from cycling.
const min_gain = 4;
const min_orientation = 1e-18;

/// `flat` holds the projected corners that `tris` indexes. `ring` maps them to
/// `space` when bridges repeat a corner. Altitudes are measured in `space`, so
/// a corner that only looks collinear in the projection of a warped face is
/// left alone. Boundary and bridge edges have no twin and never move.
pub fn flipCaps(flat: []const V2, space: []const V3, ring: ?[]const u32, tris: [][3]u32) void {
    if (tris.len < 2) return;
    const face: Face = .{ .flat = flat, .space = space, .ring = ring };
    // A long neighbour must not make an ordinary short bevel look flat.
    var work = 64 *| tris.len;
    var changed = true;
    while (changed) {
        changed = false;
        for (0..tris.len) |i| {
            const cap = face.altitude(tris[i]);
            if (!(cap.height2 <= cap.length2 * max_aspect * max_aspect)) continue;
            if (work < tris.len) return;
            work -= tris.len;
            if (face.flip(tris, i, cap)) changed = true;
        }
    }
}

const Altitude = struct { side: usize, length2: f64, height2: f64 };

const Face = struct {
    flat: []const V2,
    space: []const V3,
    ring: ?[]const u32,

    fn point(self: Face, i: u32) V3 {
        return self.space[if (self.ring) |ring| ring[i] else i];
    }

    fn edge(self: Face, a: u32, b: u32) V3 {
        return vec.sub(self.point(b), self.point(a));
    }

    fn orient(self: Face, t: [3]u32) f64 {
        const a = self.flat[t[0]];
        const b = self.flat[t[1]];
        const c = self.flat[t[2]];
        return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
    }

    /// Altitude over the longest side.
    fn altitude(self: Face, t: [3]u32) Altitude {
        var side: usize = 0;
        var length2: f64 = 0;
        for (0..3) |i| {
            const d = self.edge(t[i], t[(i + 1) % 3]);
            if (vec.dot(d, d) > length2) {
                length2 = vec.dot(d, d);
                side = i;
            }
        }
        const n = vec.cross(self.edge(t[0], t[1]), self.edge(t[0], t[2]));
        return .{ .side = side, .length2 = length2, .height2 = if (length2 > 0) vec.dot(n, n) / length2 else 0 };
    }

    fn flip(self: Face, tris: [][3]u32, i: usize, cap: Altitude) bool {
        const a = tris[i][cap.side];
        const b = tris[i][(cap.side + 1) % 3];
        const c = tris[i][(cap.side + 2) % 3];
        var twin: ?usize = null;
        var d: u32 = undefined;
        for (tris, 0..) |t, j| {
            for (0..3) |k| {
                if (t[k] != b or t[(k + 1) % 3] != a) continue;
                if (twin != null) return false;
                twin = j;
                d = t[(k + 2) % 3];
            }
        }
        const j = twin orelse return false;
        const left: [3]u32 = .{ a, d, c };
        const right: [3]u32 = .{ d, b, c };
        const other = self.altitude(tris[j]);
        const scale2 = @max(cap.length2, other.length2);
        const wider = cap.height2 > scale2 * max_altitude * max_altitude;
        if (wider) {
            if (self.ring != null or !(cap.height2 <= scale2 * planar_altitude * planar_altitude)) return false;
            // On larger polygons the two triangles are only a patch of the
            // surface. Require coplanarity to within rounding of the corners.
            const max_lift: f64 = if (self.flat.len == 4) quad_lift else 1e-10;
            const n = vec.cross(self.edge(a, b), self.edge(a, d));
            const lift = vec.dot(n, self.edge(a, c));
            if (!(lift * lift <= vec.dot(n, n) * scale2 * max_lift * max_lift)) return false;
        }
        // Both halves must face forward, so the two triangles form a strictly
        // convex quad and the new diagonal stays inside the face.
        const old = @max(0, @min(self.orient(tris[i]), self.orient(tris[j])));
        if (!(@min(self.orient(left), self.orient(right)) > @max(min_orientation, 1e-12 * scale2, min_gain * old))) return false;
        const before = @min(cap.height2, other.height2);
        const after = @min(self.altitude(left).height2, self.altitude(right).height2);
        const gain: f64 = if (wider) 1024 else min_gain;
        if (!(after > gain * gain * before)) return false;
        // Repeated corners can already be joined elsewhere in this face.
        if (self.joined(tris, c, d)) return false;
        tris[i] = left;
        tris[j] = right;
        return true;
    }

    fn joined(self: Face, tris: []const [3]u32, c: u32, d: u32) bool {
        const p = self.point(c);
        const q = self.point(d);
        for (tris) |t| {
            for (0..3) |k| {
                const r = self.point(t[k]);
                const s = self.point(t[(k + 1) % 3]);
                if ((std.meta.eql(p, r) and std.meta.eql(q, s)) or (std.meta.eql(p, s) and std.meta.eql(q, r))) return true;
            }
        }
        return false;
    }
};

fn flatten(comptime n: usize, space: [n]V3) [n]V2 {
    var flat: [n]V2 = undefined;
    for (&flat, space) |*f, p| f.* = .{ p[0], p[1] };
    return flat;
}

fn expectUnchanged(flat: []const V2, space: []const V3, ring: ?[]const u32, comptime n: usize, tris: [n][3]u32) !void {
    var cut = tris;
    flipCaps(flat, space, ring, &cut);
    try std.testing.expectEqual(tris, cut);
}

test "a cap is recut in either winding and at any model scale" {
    for ([_]f64{ 1e-3, 1, 1e3 }) |scale| {
        for ([_]bool{ false, true }) |mirror| {
            // Corner 2 is a hair outside the diagonal 1-3.
            var space = [4]V3{ .{ 0, 2, 0 }, .{ 0, 0, 0 }, .{ 1, -1e-9, 0 }, .{ 3, 0, 0 } };
            for (&space) |*p| {
                for (p) |*x| x.* *= scale;
                if (mirror) p[0] = -p[0];
            }
            const order: [4]u32 = if (mirror) .{ 3, 2, 1, 0 } else .{ 0, 1, 2, 3 };
            var ordered: [4]V3 = undefined;
            for (&ordered, order) |*p, i| p.* = space[i];
            const at: u32 = if (mirror) 1 else 2;
            var cut = [2][3]u32{ .{ (at + 2) % 4, (at + 3) % 4, (at + 1) % 4 }, .{ (at + 3) % 4, at, (at + 1) % 4 } };
            const flat = flatten(4, ordered);
            flipCaps(&flat, &ordered, null, &cut);
            const face: Face = .{ .flat = &flat, .space = &ordered, .ring = null };
            for (cut) |t| {
                try std.testing.expect(face.orient(t) > 0.9 * scale * scale);
                try std.testing.expect(std.mem.indexOfScalar(u32, &t, at) != null);
            }
        }
    }
}

test "a corner that is collinear only in projection keeps its crease" {
    const space = [4]V3{ .{ 0, 2, 0 }, .{ 0, 0, 0 }, .{ 1, -1e-9, 1e-2 }, .{ 3, 0, 0 } };
    try expectUnchanged(&flatten(4, space), &space, null, 2, .{ .{ 0, 1, 3 }, .{ 1, 2, 3 } });
}

test "a cap folded against its neighbour moves only by its altitude" {
    // The cap stands at a right angle to its neighbour but is 1 nm tall.
    const space = [4]V3{ .{ 0, 2, 0 }, .{ 0, 0, 0 }, .{ 1, -1e-12, 1e-9 }, .{ 3, 0, 0 } };
    var cut = [2][3]u32{ .{ 0, 1, 3 }, .{ 1, 2, 3 } };
    flipCaps(&flatten(4, space), &space, null, &cut);
    for (cut) |t| try std.testing.expect(std.mem.indexOfScalar(u32, &t, 0) != null and std.mem.indexOfScalar(u32, &t, 2) != null);
}

test "a concave pair and a boundary edge are never flipped" {
    // The opposite corner is nearly in line with the diagonal, so the other
    // diagonal would leave the quad at corner 3.
    const concave = [4]V3{ .{ 5, 1e-9, 0 }, .{ 0, 0, 0 }, .{ 2.9, -1e-9, 0 }, .{ 3, 0, 0 } };
    try expectUnchanged(&flatten(4, concave), &concave, null, 2, .{ .{ 0, 1, 3 }, .{ 1, 2, 3 } });
    // The cap's long side is the ring itself, so nothing may replace it.
    const ear = [4]V3{ .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 1, 1e-9, 0 }, .{ 0.5, 2, 0 } };
    try expectUnchanged(&flatten(4, ear), &ear, null, 2, .{ .{ 0, 1, 2 }, .{ 0, 2, 3 } });
}

test "corners repeated by a bridge are not joined twice" {
    const space = [5]V3{ .{ 0, 2, 0 }, .{ 0, 0, 0 }, .{ 1, -1e-9, 0 }, .{ 3, 0, 0 }, .{ 0, 4, 0 } };
    // Locals 4 and 5 repeat corners 0 and 2, and already share an edge.
    const ring = [7]u32{ 0, 1, 2, 3, 0, 2, 4 };
    var flat: [7]V2 = undefined;
    for (&flat, ring) |*f, i| f.* = .{ space[i][0], space[i][1] };
    try expectUnchanged(&flat, &space, &ring, 3, .{ .{ 0, 1, 3 }, .{ 1, 2, 3 }, .{ 4, 5, 6 } });
    // A diagonal with more than one twin is ambiguous.
    try expectUnchanged(&flat, &space, &ring, 3, .{ .{ 0, 1, 3 }, .{ 1, 2, 3 }, .{ 6, 1, 3 } });
}

test "a small bevel next to a long edge is not a cap" {
    const points = [4]V3{ .{ 5e-6, 100, 0 }, .{ 0, 0, 0 }, .{ 5e-6, -1e-6, 1e-6 }, .{ 1e-5, 0, 0 } };
    try expectUnchanged(&flatten(4, points), &points, null, 2, .{ .{ 0, 1, 3 }, .{ 1, 2, 3 } });
}

test "a nearly planar quad accepts a large gain but keeps a raised corner" {
    var points = [4]V3{ .{ 0, 2, 0 }, .{ 0, 0, 0 }, .{ 1, -3e-5, 3e-5 }, .{ 3, 0, 0 } };
    const initial = [2][3]u32{ .{ 0, 1, 3 }, .{ 1, 2, 3 } };
    var cut = initial;
    flipCaps(&flatten(4, points), &points, null, &cut);
    try std.testing.expect(!std.meta.eql(initial, cut));
    points[2][2] = 6e-5;
    try expectUnchanged(&flatten(4, points), &points, null, 2, initial);
}

test "a shallow, coplanar subdivision along a pentagon keeps both short edges" {
    const initial = [3][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 4 }, .{ 2, 3, 4 } };
    var space = [5]V3{ .{ 5, 20, 0 }, .{ 0, 20, 0 }, .{ 0, 0, 0 }, .{ 0.1, -0.00003, 0 }, .{ 0.2, 0, 0 } };
    var cut = initial;
    flipCaps(&flatten(5, space), &space, null, &cut);
    try std.testing.expect(!std.meta.eql(cut, initial));
    const face = Face{ .flat = &flatten(5, space), .space = &space, .ring = null };
    try std.testing.expect(face.joined(&cut, 2, 3) and face.joined(&cut, 3, 4));
    space[3][2] = 0.00001;
    try expectUnchanged(&flatten(5, space), &space, null, 3, initial);
}
