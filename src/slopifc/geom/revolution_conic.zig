//! Analytic support of conics in IfcRevolvedAreaSolid. The inscribed
//! polygon alone can hide a crossing or leave a bore at tangency.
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

/// Reuse the mapper's placement readers and allocated loops. Leave
/// unrelated profiles and positively separated conics unchanged.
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
    if (arbitrary) {
        if (!isConic(shape)) return true;
    } else if (!ellipse and !hollow and !base.isType("IFCCIRCLEPROFILEDEF")) return true;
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
