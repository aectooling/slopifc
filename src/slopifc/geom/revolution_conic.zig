//! Axis contact of profiles in IfcRevolvedAreaSolid. A conic needs its
//! analytic support: the inscribed polygon alone can hide a crossing or leave
//! a bore at tangency. Any other outline meets the axis at its own points.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const limits = @import("revolution_limits.zig");
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const File = @import("../parser/ifc_file.zig").IfcFile;
const V2 = [2]f64;

fn dimension(entity: Entity, index: usize) ?f64 {
    return (entity.valueAt(index) orelse return null).asReal();
}

/// Reparameterize C + X cos(t) + Y sin(t) so t=0 maximizes the
/// projection on the axis normal. X and Y include the profile placement
/// and any derived profile transform, including reflection and stretch.
const Meridian = struct {
    centre: V2,
    radial: V2,
    tangent: V2,
    support: f64,

    fn init(op: mapping.Mat4, basis: anytype, rx: f64, ry: f64, normal: V2) ?Meridian {
        const centre = op.transformPoint(.{ basis.origin[0], basis.origin[1], 0 });
        const x = op.transformVec(.{ rx * basis.x[0], rx * basis.x[1], 0 });
        const y = op.transformVec(.{ ry * basis.y[0], ry * basis.y[1], 0 });
        const a = normal[0] * x[0] + normal[1] * x[1];
        const b = normal[0] * y[0] + normal[1] * y[1];
        const support = std.math.hypot(a, b);
        if (!(support > 0) or !std.math.isFinite(support)) return null;
        // The maximizing (cos t, sin t) is parallel to (a,b).
        const u = a / support;
        const v = b / support;
        const winding = std.math.sign(x[0] * y[1] - x[1] * y[0]);
        return .{
            .centre = centre[0..2].*,
            .radial = .{ u * x[0] + v * y[0], u * x[1] + v * y[1] },
            .tangent = .{ winding * (u * y[0] - v * x[0]), winding * (u * y[1] - v * x[1]) },
            .support = support,
        };
    }

    /// Keep the original angular steps and major-radius chord bound.
    /// A negative scale starts at the opposite support point.
    fn sample(self: Meridian, loop: []V2, scale: f64) void {
        for (loop, 0..) |*p, i| {
            const t = limits.full_turn * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(loop.len));
            const c = scale * @cos(t);
            const s = scale * @sin(t);
            for (0..2) |k| p[k] = self.centre[k] + (self.radial[k] * c + self.tangent[k] * s);
        }
    }
};

fn isConic(curve: Entity) bool {
    return curve.isType("IFCCIRCLE") or curve.isType("IFCELLIPSE");
}

/// Put outline points on the axis when their distance from it is only the
/// coordinate rounding of the two points it is measured between. An exporter
/// that computes both can leave an edge a few ulps across the axis, or a bore
/// too thin for any triangle. Only coordinates across the axis count, so the
/// length of the profile along it never widens the contact.
fn alignOutline(outer: []V2, origin: [3]f64, direction: [3]f64) void {
    const normal = vec.normalize2(.{ direction[1], -direction[0] }) orelse return;
    const foot: V2 = origin[0..2].*;
    var reach: f64 = 0;
    for (outer) |p| reach = @max(reach, @abs(distance(p, foot, normal)));
    for (outer) |*p| {
        const gap = distance(p.*, foot, normal);
        const rounding = coordinateRounding(p.*, normal) + coordinateRounding(foot, normal);
        // A distant axis whose rounding the output could resolve proves nothing.
        if (gap == 0 or !(@abs(gap) <= rounding) or rounding > std.math.floatEps(f32) * reach) continue;
        // A component can round to one on a slightly tilted axis.
        if (normal[0] == 0) {
            p[1] = foot[1];
        } else if (normal[1] == 0) {
            p[0] = foot[0];
        } else {
            for (p, normal) |*x, n| x.* -= n * gap;
        }
    }
}

fn distance(p: V2, origin: V2, normal: V2) f64 {
    return normal[0] * (p[0] - origin[0]) + normal[1] * (p[1] - origin[1]);
}

fn coordinateRounding(p: V2, normal: V2) f64 {
    const across = @abs(normal[0] * p[0]) + @abs(normal[1] * p[1]);
    return @import("../analytic/curves.zig").lengthTolerance(&.{.{ across, 0, 0 }}, 0);
}

/// Reuse the mapper's placement readers and allocated loops. Leave
/// positively separated profiles unchanged.
pub fn alignContact(
    alloc: std.mem.Allocator,
    file: *const File,
    profile: Entity,
    outer: []V2,
    inner: [][]V2,
    origin: [3]f64,
    direction: [3]f64,
    comptime profileBasis: anytype,
    comptime readConic: anytype,
) error{OutOfMemory}!bool {
    const source = mapping.profileSource(file, profile, null) orelse return false;
    const base = source.base;
    const op = source.operator;
    const hollow = base.isType("IFCCIRCLEHOLLOWPROFILEDEF");
    const arbitrary = base.isType("IFCARBITRARYCLOSEDPROFILEDEF") or base.isType("IFCARBITRARYPROFILEDEFWITHVOIDS");
    const ellipse = base.isType("IFCELLIPSEPROFILEDEF");
    const shape = if (arbitrary) file.refAt(base, 2) orelse return false else base;
    const conical = if (arbitrary) isConic(shape) else ellipse or hollow or base.isType("IFCCIRCLEPROFILEDEF");
    if (!conical) {
        alignOutline(outer, origin, direction);
        return true;
    }
    const normal = vec.normalize2(.{ direction[1], -direction[0] }) orelse return false;
    const meridian = if (arbitrary) curve: {
        const conic = readConic(file, shape) catch return false;
        break :curve Meridian.init(op, conic.basis, conic.radius, conic.radius * conic.flattening, normal) orelse return false;
    } else parametric: {
        const rx = dimension(base, 3) orelse return false;
        const ry = if (ellipse) dimension(base, 4) orelse return false else rx;
        break :parametric Meridian.init(op, profileBasis(file, base), rx, ry, normal) orelse return false;
    };

    const dx = normal[0] * (origin[0] - meridian.centre[0]);
    const dy = normal[1] * (origin[1] - meridian.centre[1]);
    const gap = @abs(dx + dy) - meridian.support;
    const tolerance = limits.roundoff(@abs(dx) + @abs(dy) + meridian.support);
    if (!std.math.isFinite(tolerance) or gap < -tolerance) return false;
    if (gap > tolerance) return true;
    if (tolerance > std.math.floatEps(f32) * meridian.support) return false;

    const side = std.math.sign(dx + dy);
    meridian.sample(outer, side);
    // Axis-aligned projections have no cancellation allowance in the
    // tessellator. Make the contact exact in the constrained coordinate.
    if (normal[0] == 0) outer[0][1] = origin[1];
    if (normal[1] == 0) outer[0][0] = origin[0];

    // Keep concentric rings in phase so a thin wall cannot invert.
    if (hollow) {
        const radius = dimension(base, 3) orelse return false;
        const wall = dimension(base, 4) orelse return false;
        meridian.sample(inner[0], side * ((radius - wall) / radius));
    } else if (arbitrary and inner.len > 0) {
        // A dropped loop already has a diagnostic. Without a one-to-one
        // correspondence we cannot safely associate curves and samples.
        const holes = base.listAt(3) orelse return true;
        if (holes.len != inner.len) return true;
        for (holes, inner) |hole, *loop| {
            const boundary = file.byId(hole.value.asRef() orelse return false) orelse return false;
            if (!isConic(boundary)) continue;
            const conic = readConic(file, boundary) catch return false;
            const ring = Meridian.init(op, conic.basis, conic.radius, conic.radius * conic.flattening, normal) orelse return false;
            // Separate IfcCircles can straddle a chord-count threshold.
            // Match the outer circle's already budgeted count, just as
            // for IfcCircleHollowProfileDef, to keep every spoke aligned.
            if (loop.len < outer.len and shape.isType("IFCCIRCLE") and boundary.isType("IFCCIRCLE") and
                std.meta.eql(ring.centre, meridian.centre))
            {
                loop.* = try alloc.realloc(loop.*, outer.len);
            }
            ring.sample(loop.*, side);
        }
    }
    return true;
}

test "a nearly horizontal revolution axis retains both signs of tilt" {
    for ([_]f64{ 1e-9, -1e-9 }) |tilt| {
        const y = 0.5 + 3000 * tilt;
        var points = [_]V2{ .{ 0, 0.5 }, .{ 3000, y }, .{ 3000, 100.5 }, .{ 0, 100.5 } };
        alignOutline(&points, .{ 0, 0.5, 0 }, .{ 1, tilt, 0 });
        try std.testing.expectApproxEqAbs(y, points[1][1], 1e-15);
    }
}
