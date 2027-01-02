//! Entity -> taxonomy mapping. Resolves IFC swept solids and faceted bodies
//! into closed world-space loops the tessellator consumes.

const std = @import("std");

const entity_mod = @import("../parser/entity_instance.zig");
const EntityCursor = @import("../parser/entity_cursor.zig").EntityCursor;
const isTriangulatedFaceSet = @import("../parser/entity_cursor.zig").isTriangulatedFaceSet;
const ifc_file_mod = @import("../parser/ifc_file.zig");
const tax = @import("taxonomy.zig");
pub const advanced_brep = @import("advanced_brep.zig");
const swept_area_solid = @import("swept_area_solid.zig");
const vec = @import("vec.zig");
const void_match = @import("void_match.zig");
const bridge_holes = @import("bridge_holes.zig");
const faceted_vertex_maps = @import("faceted_vertex_maps.zig");
const planarity = @import("face_planarity.zig");
const flipCaps = @import("cap_flip.zig").flipCaps;
const step_fixture = @import("../testing/step_fixture.zig");
const diagnostics = @import("diagnostics.zig");
const curve_quality = @import("curve_quality.zig");
const sections = @import("profile_sections.zig");
const units = @import("../units.zig");

const EntityInstance = entity_mod.EntityInstance;
const IfcFile = ifc_file_mod.IfcFile;
const Node = tax.Node;

pub const Error = error{
    MalformedGeometry,
    GeometryTooLarge,
    UnsupportedEntity,
    OutOfMemory,
};

pub const StraightSweptDisk = struct {
    start: tax.Point3,
    direction: tax.Vec3,
    depth: f64,
    radius: f64,
    inner_radius: ?f64,
};

const StraightCurveError = error{ MalformedGeometry, UnsupportedEntity, MissingReference };

fn curveReference(file: *const IfcFile, value: entity_mod.ArgumentValue) StraightCurveError!EntityInstance {
    const id = value.asRef() orelse return error.MalformedGeometry;
    return file.byId(id) orelse error.MissingReference;
}

pub fn strictCurvePoint(file: *const IfcFile, value: entity_mod.ArgumentValue) StraightCurveError!V3 {
    const coordinates = try curveCoordinates(file, value);
    if (coordinates.n != 3) return error.MalformedGeometry;
    return coordinates.c;
}

/// A curve's point in either dimension. Profile-plane points get a zero Z.
pub fn curvePoint(file: *const IfcFile, value: entity_mod.ArgumentValue) Error!V3 {
    return (curveCoordinates(file, value) catch return error.MalformedGeometry).c;
}

/// Retain the dimension when checking a curve's other points or direction.
pub fn curveCoordinates(file: *const IfcFile, value: entity_mod.ArgumentValue) StraightCurveError!ifc_file_mod.CartesianPoint {
    const point = try curveReference(file, value);
    if (!point.isType("IFCCARTESIANPOINT")) return error.MalformedGeometry;
    const coordinates = file.cartesianPointAt(point.id) orelse return error.MalformedGeometry;
    if (coordinates.n != 2 and coordinates.n != 3) return error.MalformedGeometry;
    for (coordinates.c) |coordinate| if (!std.math.isFinite(coordinate)) return error.MalformedGeometry;
    return coordinates;
}

/// How far source geometry may lie from the surface that it is declared to lie
/// on: the smallest precision that the file's 3D contexts declare, or coordinate
/// rounding if that is coarser. A precision too coarse for the feature itself
/// is no evidence, so it cannot exceed a thousandth of it.
pub fn sourceTolerance(file: *const IfcFile, points: []const V3, feature: f64) f64 {
    return sourceToleranceWithPrecision(sourcePrecision(file), points, feature);
}

fn sourcePrecision(file: *const IfcFile) f64 {
    var declared = std.math.inf(f64);
    var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
    while (contexts.next()) |context| {
        // A plan can declare a much tighter tolerance than the 3D model.
        if (((context.valueAt(2) orelse continue).asReal() orelse continue) != 3) continue;
        const value = (context.valueAt(3) orelse continue).asReal() orelse continue;
        if (value > 0) declared = @min(declared, value);
    }
    return declared;
}

fn sourceToleranceWithPrecision(declared: f64, points: []const V3, feature: f64) f64 {
    const rounding = @import("../analytic/curves.zig").lengthTolerance(points, feature);
    return if (std.math.isFinite(declared)) @min(@max(declared, rounding), @max(1e-3 * feature, rounding)) else rounding;
}

fn unsupportedCurveType(file: *const IfcFile, value: EntityInstance, expected: []const u8) StraightCurveError {
    const Schema = @import("../schema/metadata.zig").Schema;
    const schema = Schema.forName(file.header.schemaName() orelse "") orelse return error.UnsupportedEntity;
    const actual = schema.entityIndex(value.type_name) orelse return error.UnsupportedEntity;
    const parent = schema.entityIndex(expected) orelse return error.UnsupportedEntity;
    return if (schema.isA(actual, parent)) error.UnsupportedEntity else error.MalformedGeometry;
}

/// This initial slice accepts a single line, including composite wrappers.
/// Other bounded curves retain an explicit unsupported result.
fn straightCurve(file: *const IfcFile, curve: EntityInstance, ancestors: *[16]u64, depth: usize, issues: ?*diagnostics.Issues) StraightCurveError![2]V3 {
    if (depth == ancestors.len) return error.MalformedGeometry;
    for (ancestors[0..depth]) |id| if (id == curve.id) return error.MalformedGeometry;
    ancestors[depth] = curve.id;
    if (curve.isType("IFCPOLYLINE")) {
        const points = curve.listAt(0) orelse return error.MalformedGeometry;
        if (points.len < 2) return error.MalformedGeometry;
        if (points.len != 2) return error.UnsupportedEntity;
        return .{ try strictCurvePoint(file, points[0].value), try strictCurvePoint(file, points[1].value) };
    }
    if (curve.isType("IFCINDEXEDPOLYCURVE")) {
        const points = try curveReference(file, curve.valueAt(0) orelse return error.MalformedGeometry);
        if (!points.isType("IFCCARTESIANPOINTLIST3D")) return error.MalformedGeometry;
        const cursor_coordinates = if (file.cursorById(points.id)) |cursor| cursor.attribute(0) orelse return error.MalformedGeometry else null;
        if (cursor_coordinates) |coordinates| if (coordinates.kind != .list) return error.MalformedGeometry;
        const coordinates = if (cursor_coordinates == null) points.listAt(0) orelse return error.MalformedGeometry else null;
        const coordinate_count = if (cursor_coordinates) |list| list.childCount() else coordinates.?.len;
        if (coordinate_count < 2) return error.MalformedGeometry;
        var indices: [2]usize = .{ 0, 1 };
        const segments = curve.valueAt(1) orelse return error.MalformedGeometry;
        if (segments == .omitted) {
            if (coordinate_count != 2) return error.UnsupportedEntity;
        } else {
            const list = switch (segments) {
                .list => |list| list,
                else => return error.MalformedGeometry,
            };
            if (list.len == 0) return error.MalformedGeometry;
            if (list.len != 1) return error.UnsupportedEntity;
            const segment = switch (list[0].value) {
                .typed_wrapper => |segment| segment,
                else => return error.MalformedGeometry,
            };
            if (std.ascii.eqlIgnoreCase(segment.name, "IFCARCINDEX")) return error.UnsupportedEntity;
            if (!std.ascii.eqlIgnoreCase(segment.name, "IFCLINEINDEX") or segment.inner.len != 1) return error.MalformedGeometry;
            const line = switch (segment.inner[0].value) {
                .list => |line| line,
                else => return error.MalformedGeometry,
            };
            if (line.len < 2) return error.MalformedGeometry;
            if (line.len != 2) return error.UnsupportedEntity;
            for (line, 0..) |index, i| {
                const one_based = positiveStepIndex(index) orelse return error.MalformedGeometry;
                if (one_based > coordinate_count) return error.MalformedGeometry;
                indices[i] = one_based - 1;
            }
        }
        var result: [2]V3 = undefined;
        for (indices, 0..) |index, i| {
            if (cursor_coordinates) |list| {
                const row = list.child(@intCast(index)) orelse return error.MalformedGeometry;
                if (row.kind != .list or row.childCount() != 3) return error.MalformedGeometry;
                for (0..3) |axis| {
                    const coordinate = row.child(@intCast(axis)) orelse return error.MalformedGeometry;
                    result[i][axis] = switch (coordinate.kind) {
                        .integer => @floatFromInt(coordinate.integer),
                        .real => coordinate.real,
                        else => return error.MalformedGeometry,
                    };
                    if (!std.math.isFinite(result[i][axis])) return error.MalformedGeometry;
                }
                continue;
            }
            const row = switch (coordinates.?[index].value) {
                .list => |row| row,
                else => return error.MalformedGeometry,
            };
            if (row.len != 3) return error.MalformedGeometry;
            for (row, 0..) |coordinate, axis| {
                result[i][axis] = coordinate.value.asReal() orelse return error.MalformedGeometry;
                if (!std.math.isFinite(result[i][axis])) return error.MalformedGeometry;
            }
        }
        return result;
    }
    if (curve.isType("IFCCOMPOSITECURVE")) {
        const segments = curve.listAt(0) orelse return error.MalformedGeometry;
        if (segments.len == 0) return error.MalformedGeometry;
        if (segments.len != 1) return error.UnsupportedEntity;
        const segment = try curveReference(file, segments[0].value);
        if (!segment.isType("IFCCOMPOSITECURVESEGMENT")) return unsupportedCurveType(file, segment, "IFCCOMPOSITECURVESEGMENT");
        const transition = segment.enumAt(0) orelse return error.MalformedGeometry;
        if (!std.ascii.eqlIgnoreCase(transition, ".DISCONTINUOUS.")) {
            if (!std.ascii.eqlIgnoreCase(transition, ".CONTINUOUS.") and
                !std.ascii.eqlIgnoreCase(transition, ".CONTSAMEGRADIENT.") and
                !std.ascii.eqlIgnoreCase(transition, ".CONTSAMEGRADIENTSAMECURVATURE.")) return error.MalformedGeometry;
        }
        const sense = segment.enumAt(1) orelse return error.MalformedGeometry;
        if (!std.ascii.eqlIgnoreCase(sense, ".T.") and !std.ascii.eqlIgnoreCase(sense, ".F.")) return error.MalformedGeometry;
        const parent = try curveReference(file, segment.valueAt(2) orelse return error.MalformedGeometry);
        const endpoints = try straightCurve(file, parent, ancestors, depth + 1, issues);
        // The declared closed composite cannot be a nonzero straight line.
        // Preserve its explicit bounded geometry, but never certify it.
        if (!std.ascii.eqlIgnoreCase(transition, ".DISCONTINUOUS.")) diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, segment.id);
        return if (std.ascii.eqlIgnoreCase(sense, ".T.")) endpoints else .{ endpoints[1], endpoints[0] };
    }
    return unsupportedCurveType(file, curve, "IFCCURVE");
}

/// Sweep parameters remain in the directrix's domain: a two-point polyline
/// has domain [0,1], irrespective of its physical length.
pub fn mapStraightSweptDisk(file: *const IfcFile, solid: EntityInstance, issues: ?*diagnostics.Issues) ?StraightSweptDisk {
    const mapped = straightSweptDisk(file, solid, issues) catch |err| {
        diagnostics.noteDetail(issues, switch (err) {
            error.UnsupportedEntity => .unsupported_item,
            error.MissingReference => .missing_reference,
            error.MalformedGeometry => .invalid_geometry,
        }, switch (err) {
            error.UnsupportedEntity => .unsupported_curve,
            error.MissingReference => .missing_reference,
            error.MalformedGeometry => .invalid_attribute,
        }, solid.id);
        return null;
    };
    return mapped;
}

fn straightSweptDisk(file: *const IfcFile, solid: EntityInstance, issues: ?*diagnostics.Issues) StraightCurveError!StraightSweptDisk {
    if (solid.args.len != 5) return error.MalformedGeometry;
    const radius = realArg(solid, 1) orelse return error.MalformedGeometry;
    if (!std.math.isFinite(radius) or radius <= 0) return error.MalformedGeometry;
    const inner: ?f64 = if (solid.args[2].value == .omitted) null else realArg(solid, 2) orelse return error.MalformedGeometry;
    if (inner) |r| if (!std.math.isFinite(r) or r <= 0 or r >= radius) return error.MalformedGeometry;
    const curve = try curveReference(file, solid.args[0].value);
    var ancestors: [16]u64 = undefined;
    const endpoints = try straightCurve(file, curve, &ancestors, 0, issues);
    const schema = file.header.schemaName() orelse return error.MalformedGeometry;
    const is_ifc2x3 = std.ascii.startsWithIgnoreCase(schema, "IFC2X3");
    var parameters: [2]f64 = .{ 0, 1 };
    for (solid.args[3..5], 0..) |parameter, index| {
        if (parameter.value == .omitted) {
            if (is_ifc2x3) return error.MalformedGeometry;
        } else parameters[index] = parameter.value.asReal() orelse return error.MalformedGeometry;
        if (!std.math.isFinite(parameters[index]) or parameters[index] < 0 or parameters[index] > 1) return error.MalformedGeometry;
    }
    if (parameters[0] >= parameters[1]) return error.MalformedGeometry;
    const delta = vec.sub(endpoints[1], endpoints[0]);
    const direction = strictNormalize(delta) orelse return error.MalformedGeometry;
    const depth = vec.dot(delta, direction) * (parameters[1] - parameters[0]);
    if (!std.math.isFinite(depth) or depth <= 0) return error.MalformedGeometry;
    return .{
        .start = vec.add(endpoints[0], vec.scale(delta, parameters[0])),
        .direction = direction,
        .depth = depth,
        .radius = radius,
        .inner_radius = inner,
    };
}

const V2 = vec.Vec2;
const V3 = tax.Vec3;

fn realArg(inst: EntityInstance, i: usize) ?f64 {
    const value = inst.valueAt(i) orelse return null;
    return value.asReal();
}

/// IFC BOOLEAN; defaults true when absent (sense-agreement convention).
fn boolArg(inst: EntityInstance, i: usize) bool {
    if (i >= inst.args.len) return true;
    return switch (inst.args[i].value) {
        .enum_ => |e| !(std.ascii.eqlIgnoreCase(e, ".F.") or std.ascii.eqlIgnoreCase(e, ".FALSE.")),
        else => true,
    };
}

// Required profile sense flags cannot use the legacy optional/default policy.
fn requiredProfileSense(inst: EntityInstance, index: usize) Error!bool {
    const value = inst.enumAt(index) orelse return error.MalformedGeometry;
    if (std.ascii.eqlIgnoreCase(value, ".T.") or std.ascii.eqlIgnoreCase(value, ".TRUE.")) return true;
    if (std.ascii.eqlIgnoreCase(value, ".F.") or std.ascii.eqlIgnoreCase(value, ".FALSE.")) return false;
    return error.MalformedGeometry;
}

/// IFCCARTESIANPOINT coords live in `cartesian_points` SoA; other point-like types use args.
fn pointN(file: *const IfcFile, inst: EntityInstance) ?V3 {
    if (file.cartesianPointAt(inst.id)) |cp| return cp.c;
    if (inst.args.len < 1) return null;
    const coords = switch (inst.args[0].value) {
        .list => |l| l,
        else => return null,
    };
    if (coords.len < 1) return null;
    var p: V3 = .{ 0, 0, 0 };
    const n = @min(coords.len, 3);
    for (coords[0..n], 0..) |c, j| {
        p[j] = c.value.asReal() orelse return null;
    }
    return p;
}

fn point2(file: *const IfcFile, inst: EntityInstance) ?V2 {
    if (file.cartesianPointAt(inst.id)) |cp| {
        if (cp.n < 2) return null;
        return .{ cp.c[0], cp.c[1] };
    }
    if (inst.args.len < 1) return null;
    const coords = switch (inst.args[0].value) {
        .list => |l| l,
        else => return null,
    };
    if (coords.len < 2) return null;
    var p: V2 = .{ 0, 0 };
    for (coords[0..2], 0..) |c, j| {
        p[j] = c.value.asReal() orelse return null;
    }
    return p;
}

const Basis3 = struct {
    origin: V3,
    /// `z` is extrusion axis / profile-plane normal.
    x: V3,
    y: V3,
    z: V3,
};

const Basis2 = struct {
    origin: V2,
    x: V2,
    y: V2,
};

fn defaultBasis3() Basis3 {
    return .{ .origin = .{ 0, 0, 0 }, .x = .{ 1, 0, 0 }, .y = .{ 0, 1, 0 }, .z = .{ 0, 0, 1 } };
}

/// IfcAxis2Placement3D -> orthonormal basis.
pub fn placement3Basis(file: *const IfcFile, inst: EntityInstance) ?Basis3 {
    const origin = if (file.refAt(inst, 0)) |p| (pointN(file, p) orelse return null) else return null;

    var z: V3 = .{ 0, 0, 1 };
    if (file.refAt(inst, 1)) |a| {
        if (pointN(file, a)) |d| {
            if (vec.length(d) > 1e-12) z = d;
        }
    }
    var xa: V3 = .{ 1, 0, 0 };
    if (file.refAt(inst, 2)) |r| {
        if (pointN(file, r)) |d| {
            if (vec.length(d) > 1e-12) xa = d;
        }
    }

    const zn = vec.normalize(z) orelse return null;
    // Project the approximate X onto the plane perpendicular to Z.
    xa = vec.sub(xa, vec.scale(zn, vec.dot(xa, zn)));
    const xn = vec.normalize(xa) orelse return null;
    const yn = vec.cross(zn, xn);
    return .{ .origin = origin, .x = xn, .y = yn, .z = zn };
}

/// Placement origin + Z axis as plane normal.
pub fn planeOriginNormal(file: *const IfcFile, inst: EntityInstance) ?struct { origin: V3, normal: V3 } {
    const b = placement3Basis(file, inst) orelse return null;
    return .{ .origin = b.origin, .normal = b.z };
}

/// IfcAxis2Placement2D -> 2D basis.
fn placement2Basis(file: *const IfcFile, inst: EntityInstance) ?Basis2 {
    const origin = if (file.refAt(inst, 0)) |p| (point2(file, p) orelse return null) else return null;
    var rx: V2 = .{ 1, 0 };
    if (file.refAt(inst, 1)) |r| {
        if (point2(file, r)) |d| {
            if (vec.length2(d) > 1e-12) rx = d;
        }
    }
    const xn = vec.normalize2(rx) orelse return null;
    const yn: V2 = .{ -xn[1], xn[0] };
    return .{ .origin = origin, .x = xn, .y = yn };
}

fn profileBasis2(file: *const IfcFile, prof: EntityInstance) Basis2 {
    const default_basis: Basis2 = .{ .origin = .{ 0, 0 }, .x = .{ 1, 0 }, .y = .{ 0, 1 } };
    const position = file.refAt(prof, 2) orelse return default_basis;
    return placement2Basis(file, position) orelse default_basis;
}

fn mapPoint2(b: Basis2, p: V2) V2 {
    return .{
        b.origin[0] + p[0] * b.x[0] + p[1] * b.y[0],
        b.origin[1] + p[0] * b.x[1] + p[1] * b.y[1],
    };
}

fn map2to3(b: Basis3, p: V2) V3 {
    return .{
        b.origin[0] + p[0] * b.x[0] + p[1] * b.y[0],
        b.origin[1] + p[0] * b.x[1] + p[1] * b.y[1],
        b.origin[2] + p[0] * b.x[2] + p[1] * b.y[2],
    };
}

fn mapVec3(b: Basis3, v: V3) V3 {
    return .{
        v[0] * b.x[0] + v[1] * b.y[0] + v[2] * b.z[0],
        v[0] * b.x[1] + v[1] * b.y[1] + v[2] * b.z[1],
        v[0] * b.x[2] + v[1] * b.y[2] + v[2] * b.z[2],
    };
}

fn threeDistinctProfilePoints(points: []const V2) bool {
    if (points.len < 3) return false;
    const first = points[0];
    var second: ?V2 = null;
    for (points[1..]) |point| {
        if (point[0] == first[0] and point[1] == first[1]) continue;
        if (second) |other| {
            if (point[0] != other[0] or point[1] != other[1]) return true;
        } else second = point;
    }
    return false;
}

/// Classify two rectangular components in a common local frame. Keep
/// disjoint solids separate, and remove the shared edge of a touching pair.
pub const RectanglePair = union(enum) {
    separate,
    joined: struct { points: [8]V2, len: usize },
};

pub fn rectanglePair(file: *const IfcFile, profile: EntityInstance) ?RectanglePair {
    const parts = profile.listAt(2) orelse return null;
    if (parts.len != 2) return null;
    var lo: [2]V2 = undefined;
    var hi: [2]V2 = undefined;
    var frame: Basis2 = undefined;
    for (parts, 0..) |part, i| {
        const component = file.byId(part.value.asRef() orelse return null) orelse return null;
        if (!component.isType("IFCRECTANGLEPROFILEDEF")) return null;
        const basis = profileBasis2(file, component);
        if (i == 0) frame = basis;
        if (!std.meta.eql(frame.x, basis.x) or !std.meta.eql(frame.y, basis.y)) return null;
        const dx = basis.origin[0] - frame.origin[0];
        const dy = basis.origin[1] - frame.origin[1];
        for ([_]V2{ frame.x, frame.y }, 0..) |axis, k| {
            const size = realArg(component, 3 + k) orelse return null;
            if (!(size > 0)) return null;
            const center = dx * axis[0] + dy * axis[1];
            lo[i][k] = center - size / 2;
            hi[i][k] = center + size / 2;
        }
    }
    for (0..2) |axis| {
        const span = @min(hi[0][axis], hi[1][axis]) - @max(lo[0][axis], lo[1][axis]);
        const tolerance = 1e-12 * @min(hi[0][axis] - lo[0][axis], hi[1][axis] - lo[1][axis]);
        if (span < -tolerance) return .separate;
        if (span > tolerance) continue;
        const k = 1 - axis;
        if (@min(hi[0][k], hi[1][k]) <= @max(lo[0][k], lo[1][k])) return .separate;
        const a: usize = @intFromBool(lo[1][axis] < lo[0][axis]);
        const b = 1 - a;
        const joint = hi[a][axis];
        var result: RectanglePair = .{ .joined = .{ .points = undefined, .len = 0 } };
        const outline = &result.joined;
        for ([_]V2{
            .{ lo[a][k], lo[a][axis] }, .{ hi[a][k], lo[a][axis] },
            .{ hi[a][k], joint },       .{ hi[b][k], joint },
            .{ hi[b][k], hi[b][axis] }, .{ lo[b][k], hi[b][axis] },
            .{ lo[b][k], joint },       .{ lo[a][k], joint },
        }, 0..) |p, i| {
            if ((i == 2 or i == 3) and hi[a][k] == hi[b][k]) continue;
            if ((i == 6 or i == 7) and lo[a][k] == lo[b][k]) continue;
            outline.points[outline.len] = mapPoint2(frame, if (axis == 1) p else .{ p[1], p[0] });
            outline.len += 1;
        }
        if (axis == 0) std.mem.reverse(V2, outline.points[0..outline.len]);
        return result;
    }
    return null;
}

// A rectangular core filling the entire hollow profile has exactly the
// shell's outer boundary. Do not fuse unrelated or offset components.
fn filledRectangle(file: *const IfcFile, alloc: std.mem.Allocator, profile: EntityInstance, issues: ?*diagnostics.Issues) Error!?[]V2 {
    const parts = profile.listAt(2) orelse return null;
    if (parts.len != 2) return null;
    var shell = file.byId(parts[0].value.asRef() orelse return null) orelse return null;
    var core = file.byId(parts[1].value.asRef() orelse return null) orelse return null;
    if (core.isType("IFCRECTANGLEHOLLOWPROFILEDEF")) std.mem.swap(EntityInstance, &shell, &core);
    if (!shell.isType("IFCRECTANGLEHOLLOWPROFILEDEF") or !core.isType("IFCRECTANGLEPROFILEDEF")) return null;
    inspectPlacementAttribute(file, shell, 2, issues);
    inspectPlacementAttribute(file, core, 2, issues);
    if (!std.meta.eql(profileBasis2(file, shell), profileBasis2(file, core))) return null;
    const t = realArg(shell, 5) orelse return null;
    if (!(t > 0) or (realArg(shell, 6) orelse 0) != 0 or (realArg(shell, 7) orelse 0) != 0) return null;
    inline for (.{ 3, 4 }) |axis| {
        const outer = realArg(shell, axis) orelse return null;
        const inner = realArg(core, axis) orelse return null;
        if (!(inner > 0) or @abs(outer - 2 * t - inner) > 1e-12 * outer) return null;
    }
    return rectangleLoop2D(file, alloc, shell);
}

/// The profile an IfcDerivedProfileDef chain starts from, and the composed
/// operator that maps it to the derived profile.
pub const ProfileSource = struct {
    base: EntityInstance,
    operator: Mat4,

    fn loop(self: ProfileSource, points: []V2) void {
        for (points) |*p| p.* = self.operator.transformPoint(.{ p[0], p[1], 0 })[0..2].*;
        // A mirroring operator turns the loop around.
        if (planarDeterminant(self.operator) < 0) std.mem.reverse(V2, points);
    }
};

const max_derived_profile_depth = 32;

/// Any other profile is its own source. The depth limit also ends cycles.
pub fn profileSource(file: *const IfcFile, profile: EntityInstance, issues: ?*diagnostics.Issues) ?ProfileSource {
    var result: ProfileSource = .{ .base = profile, .operator = Mat4.identity() };
    var depth: usize = 0;
    while (isDerivedProfile(result.base)) : (depth += 1) {
        const derived = result.base;
        inspectProfileType(derived, issues);
        if (depth == max_derived_profile_depth) {
            diagnostics.noteDetail(issues, .unsupported_item, .depth_limit, derived.id);
            return null;
        }
        const operator = derivedProfileOperator(file, derived) orelse {
            diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, derived.refIdAt(3) orelse derived.id);
            return null;
        };
        result.operator = Mat4.mul(result.operator, operator);
        result.base = file.refAt(derived, 2) orelse {
            diagnostics.noteDetail(issues, .invalid_geometry, .missing_reference, derived.refIdAt(2) orelse derived.id);
            return null;
        };
    }
    return result;
}

pub fn profileHasVoids(file: *const IfcFile, profile: EntityInstance) bool {
    // Hot callers ask this for every extrusion: rule out plain profiles by length.
    switch (profile.type_name.len) {
        "IFCRECTANGLEHOLLOWPROFILEDEF".len, "IFCCIRCLEHOLLOWPROFILEDEF".len, "IFCARBITRARYPROFILEDEFWITHVOIDS".len, "IFCDERIVEDPROFILEDEF".len, "IFCMIRROREDPROFILEDEF".len => {},
        else => return false,
    }
    const base = (profileSource(file, profile, null) orelse return false).base;
    return base.isType("IFCARBITRARYPROFILEDEFWITHVOIDS") or
        base.isType("IFCRECTANGLEHOLLOWPROFILEDEF") or base.isType("IFCCIRCLEHOLLOWPROFILEDEF");
}

/// Solids sweep areas. A profile declared as a curve is still filled, but reported.
fn inspectProfileType(prof: EntityInstance, issues: ?*diagnostics.Issues) void {
    if (!sameType(prof.enumAt(0) orelse "", ".AREA.")) diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, prof.id);
}

fn profileLoop2D(file: *const IfcFile, alloc: std.mem.Allocator, prof: EntityInstance, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved) Error!?[]V2 {
    const diagnostic_context = diagnostics.enter(issues, prof.id);
    defer diagnostics.leave(issues, diagnostic_context);
    if (isDerivedProfile(prof)) {
        const source = profileSource(file, prof, issues) orelse return null;
        const loop = (try profileLoop2D(file, alloc, source.base, issues, if (quality) |q| try q.withTransform(source.operator.m) else null)) orelse return null;
        source.loop(loop);
        return loop;
    }
    inspectProfileType(prof, issues);
    if (prof.isType("IFCCENTERLINEPROFILEDEF")) {
        const curve = file.refAt(prof, 2) orelse return null;
        const thickness = realArg(prof, 3) orelse return null;
        if (curve.isType("IFCTRIMMEDCURVE")) {
            const basis = file.refAt(curve, 0) orelse return error.MalformedGeometry;
            if (basis.isType("IFCCIRCLE")) {
                const arc = (try readProfileArc(file, alloc, curve, issues)) orelse return null;
                return arc.strip(alloc, thickness, quality);
            }
        }
        var path: std.ArrayListUnmanaged(V2) = .empty;
        defer path.deinit(alloc);
        if (isConic(curve)) return error.UnsupportedEntity;
        if (curve.isType("IFCCOMPOSITECURVE"))
            try compositeCurveLoop2D(file, alloc, curve, &path, issues, quality, null)
        else
            try curveForwardPoints2D(file, alloc, curve, &path, issues, quality, null);
        return sections.centreLine(alloc, path.items, thickness);
    }
    if (prof.isType("IFCCOMPOSITEPROFILEDEF")) {
        if (rectanglePair(file, prof)) |pair| {
            if (pair == .joined) {
                for (prof.listAt(2).?) |part| inspectPlacementAttribute(file, file.byId(part.value.asRef().?).?, 2, issues);
                return try alloc.dupe(V2, pair.joined.points[0..pair.joined.len]);
            }
        }
        const loop = try filledRectangle(file, alloc, prof, issues);
        if (loop == null) diagnostics.noteDetail(issues, .unsupported_item, .unsupported_profile, prof.id);
        return loop;
    }
    if (prof.isType("IFCARBITRARYCLOSEDPROFILEDEF")) {
        const curve = file.refAt(prof, 2) orelse {
            diagnostics.noteDetail(issues, .invalid_geometry, .missing_reference, prof.refIdAt(2) orelse prof.id);
            return null;
        };
        return closedCurveLoop2D(file, alloc, curve, issues, quality, null);
    }
    const loop = if (prof.isType("IFCRECTANGLEPROFILEDEF"))
        try rectangleLoop2D(file, alloc, prof)
    else if (prof.isType("IFCCIRCLEPROFILEDEF"))
        try ellipseLoop2D(file, alloc, prof, realArg(prof, 3), realArg(prof, 3), quality)
    else if (prof.isType("IFCELLIPSEPROFILEDEF"))
        try ellipseLoop2D(file, alloc, prof, realArg(prof, 3), realArg(prof, 4), quality)
    else if (isSection(prof))
        try sectionLoop2D(file, alloc, prof, quality, issues)
    else {
        diagnostics.noteDetail(issues, .unsupported_item, .unsupported_profile, prof.id);
        return null;
    };
    inspectPlacementAttribute(file, prof, 2, issues);
    if (loop == null) diagnostics.noteDetail(issues, .invalid_geometry, .invalid_dimension, prof.id);
    return loop;
}

/// Rectangle profile -> 4 corners (optional 2D Position).
fn rectangleLoop2D(file: *const IfcFile, alloc: std.mem.Allocator, prof: EntityInstance) Error!?[]V2 {
    const xdim = realArg(prof, 3) orelse return null;
    const ydim = realArg(prof, 4) orelse return null;

    return try rectangleDimensionsLoop2D(file, alloc, prof, xdim, ydim);
}

fn rectangleDimensionsLoop2D(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    prof: EntityInstance,
    xdim: f64,
    ydim: f64,
) Error!?[]V2 {
    if (xdim <= 0 or ydim <= 0) return null;

    const b = profileBasis2(file, prof);
    const hx = xdim / 2.0;
    const hy = ydim / 2.0;
    const corners = [_]V2{ .{ -hx, -hy }, .{ hx, -hy }, .{ hx, hy }, .{ -hx, hy } };

    const out = try alloc.alloc(V2, corners.len);
    for (corners, 0..) |corner, i| out[i] = mapPoint2(b, corner);
    return out;
}

/// Rounded rectangle with the same centered dimensions and optional profile
/// placement as `IfcRectangleProfileDef`.
fn roundedRectangleDimensionsLoop2D(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    prof: EntityInstance,
    xdim: f64,
    ydim: f64,
    radius: f64,
    quality: ?curve_quality.Resolved,
) Error!?[]V2 {
    if (xdim <= 0 or ydim <= 0 or radius < 0 or radius > xdim / 2.0 or radius > ydim / 2.0)
        return null;
    if (radius == 0) return rectangleDimensionsLoop2D(file, alloc, prof, xdim, ydim);

    const b = profileBasis2(file, prof);
    const hx = xdim / 2.0;
    const hy = ydim / 2.0;
    const centers = [_]V2{
        .{ hx - radius, -hy + radius },
        .{ hx - radius, hy - radius },
        .{ -hx + radius, hy - radius },
        .{ -hx + radius, -hy + radius },
    };
    const starts = [_]f64{
        -std.math.pi / 2.0,
        0,
        std.math.pi / 2.0,
        std.math.pi,
    };
    const segments = try qualitySampleCount(quality, radius, std.math.pi / 2.0, 2);
    if (quality != null) {
        const count = std.math.mul(usize, std.math.add(usize, segments, 1) catch return error.GeometryTooLarge, 4) catch return error.GeometryTooLarge;
        try curve_quality.checkPointCount(count, V2);
    }

    var out: std.ArrayListUnmanaged(V2) = .empty;
    defer out.deinit(alloc);
    for (centers, starts) |center, start| {
        for (0..segments + 1) |i| {
            const t = start + (std.math.pi / 2.0) *
                @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segments));
            const local: V2 = .{
                center[0] + radius * @cos(t),
                center[1] + radius * @sin(t),
            };
            const placed = mapPoint2(b, local);
            if (out.items.len == 0 or vec.distance2(out.items[out.items.len - 1], placed) > 1e-12)
                try out.append(alloc, placed);
        }
    }
    if (out.items.len > 1 and vec.distance2(out.items[0], out.items[out.items.len - 1]) <= 1e-12)
        _ = out.pop();
    if (out.items.len < 3) return null;
    return try out.toOwnedSlice(alloc);
}

/// Ellipse about the profile origin; a circle has equal semi-axes.
fn ellipseLoopWithCount2D(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    prof: EntityInstance,
    rx: f64,
    ry: f64,
    n: usize,
    quality: ?curve_quality.Resolved,
) Error![]V2 {
    const b = profileBasis2(file, prof);
    if (quality != null) try curve_quality.checkPointCount(n, V2);
    const out = try alloc.alloc(V2, n);
    for (0..n) |i| {
        const t = (2.0 * std.math.pi * @as(f64, @floatFromInt(i))) / @as(f64, @floatFromInt(n));
        out[i] = mapPoint2(b, .{ rx * @cos(t), ry * @sin(t) });
    }
    return out;
}

fn ellipseLoop2D(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    prof: EntityInstance,
    semi_x: ?f64,
    semi_y: ?f64,
    quality: ?curve_quality.Resolved,
) Error!?[]V2 {
    const rx = semi_x orelse return null;
    const ry = semi_y orelse return null;
    if (rx <= 0 or ry <= 0) return null;

    const n = try qualitySampleCount(quality, @max(rx, ry), 2.0 * std.math.pi, 3);
    return try ellipseLoopWithCount2D(file, alloc, prof, rx, ry, n, quality);
}

/// An omitted optional measure takes `default`; an unusable one is an error.
fn optionalReal(inst: EntityInstance, i: usize, default: f64) ?f64 {
    const value = inst.valueAt(i) orelse return default;
    return if (value == .omitted) default else value.asReal();
}

fn isSection(prof: EntityInstance) bool {
    return prof.isType("IFCTRAPEZIUMPROFILEDEF") or prof.isType("IFCASYMMETRICISHAPEPROFILEDEF") or
        prof.isType("IFCCRANERAILASHAPEPROFILEDEF") or prof.isType("IFCCRANERAILFSHAPEPROFILEDEF") or
        prof.isType("IFCISHAPEPROFILEDEF") or prof.isType("IFCLSHAPEPROFILEDEF") or prof.isType("IFCTSHAPEPROFILEDEF") or
        prof.isType("IFCUSHAPEPROFILEDEF") or prof.isType("IFCZSHAPEPROFILEDEF") or prof.isType("IFCCSHAPEPROFILEDEF") or
        prof.isType("IFCROUNDEDRECTANGLEPROFILEDEF");
}

/// The trailing CentreOfGravity attributes of IFC2X3 describe the section and
/// do not move it, so all schemas read the same leading attributes.
pub fn sectionOutline(file: *const IfcFile, prof: EntityInstance, issues: ?*diagnostics.Issues) Error!?sections.Outline {
    const asymmetric = prof.isType("IFCASYMMETRICISHAPEPROFILEDEF");
    if (asymmetric or prof.isType("IFCISHAPEPROFILEDEF")) {
        // IFC2X3 has no edge radii or slopes. In its asymmetric profile
        // slot 11 is CentreOfGravityInY, not BottomFlangeEdgeRadius.
        const legacy = std.ascii.startsWithIgnoreCase(file.header.schemaName() orelse "", "IFC2X3");
        const bottom = sections.Flange{
            .width = realArg(prof, 3) orelse return null,
            .thickness = realArg(prof, 6) orelse return null,
            .fillet = optionalReal(prof, 7, 0) orelse return null,
            .edge = if (legacy) 0 else optionalReal(prof, if (asymmetric) 11 else 8, 0) orelse return null,
            .slope = if (legacy) 0 else (try slopeAngle(file, prof, if (asymmetric) 12 else 9, issues)) orelse return null,
        };
        const top = if (asymmetric) sections.Flange{
            .width = realArg(prof, 8) orelse return null,
            .thickness = optionalReal(prof, 9, bottom.thickness) orelse return null,
            .fillet = optionalReal(prof, 10, 0) orelse return null,
            .edge = if (legacy) 0 else optionalReal(prof, 13, 0) orelse return null,
            .slope = if (legacy) 0 else (try slopeAngle(file, prof, 14, issues)) orelse return null,
        } else bottom;
        return sections.iShape(realArg(prof, 4) orelse return null, realArg(prof, 5) orelse return null, bottom, top);
    }
    if (prof.isType("IFCTRAPEZIUMPROFILEDEF")) return sections.trapezium(
        realArg(prof, 3) orelse return null,
        realArg(prof, 4) orelse return null,
        realArg(prof, 5) orelse return null,
        realArg(prof, 6) orelse return null,
    );
    const rail_a = prof.isType("IFCCRANERAILASHAPEPROFILEDEF");
    if (rail_a or prof.isType("IFCCRANERAILFSHAPEPROFILEDEF")) {
        return (sections.CraneRail{
            .radius = optionalReal(prof, 5, 0) orelse return null,
            .height = realArg(prof, 3) orelse return null,
            .head = realArg(prof, if (rail_a) 6 else 4) orelse return null,
            .head_depth = realArg(prof, if (rail_a) 7 else 6) orelse return null,
            .head_edge = realArg(prof, if (rail_a) 8 else 7) orelse return null,
            .web = realArg(prof, if (rail_a) 9 else 8) orelse return null,
            .base = realArg(prof, 4) orelse return null,
            .base_edge = realArg(prof, if (rail_a) 11 else 9) orelse return null,
            .base_depth = realArg(prof, if (rail_a) 12 else 10) orelse return null,
            .shoulder = if (rail_a) .{ realArg(prof, 10) orelse return null, realArg(prof, 13) orelse return null } else null,
        }).outline();
    }
    if (prof.isType("IFCROUNDEDRECTANGLEPROFILEDEF")) return sections.roundedRectangle(
        realArg(prof, 3) orelse return null,
        realArg(prof, 4) orelse return null,
        realArg(prof, 5) orelse return null,
    );
    const depth = realArg(prof, 3) orelse return null;
    if (prof.isType("IFCUSHAPEPROFILEDEF") or prof.isType("IFCZSHAPEPROFILEDEF")) return (sections.Channel{
        .depth = depth,
        .width = realArg(prof, 4) orelse return null,
        .web = realArg(prof, 5) orelse return null,
        .flange = realArg(prof, 6) orelse return null,
        .fillet = optionalReal(prof, 7, 0) orelse return null,
        .edge = optionalReal(prof, 8, 0) orelse return null,
        .kind = if (prof.isType("IFCZSHAPEPROFILEDEF")) .z else .{ .u = (try slopeAngle(file, prof, 9, issues)) orelse return null },
    }).outline();
    if (prof.isType("IFCCSHAPEPROFILEDEF")) return sections.cShape(
        depth,
        realArg(prof, 4) orelse return null,
        realArg(prof, 5) orelse return null,
        realArg(prof, 6) orelse return null,
        optionalReal(prof, 7, 0) orelse return null,
    );
    if (prof.isType("IFCLSHAPEPROFILEDEF")) return sections.lShape(
        depth,
        optionalReal(prof, 4, depth) orelse return null,
        realArg(prof, 5) orelse return null,
        optionalReal(prof, 6, 0) orelse return null,
        optionalReal(prof, 7, 0) orelse return null,
        (try slopeAngle(file, prof, 8, issues)) orelse return null,
    );
    if (prof.isType("IFCTSHAPEPROFILEDEF")) return (sections.TShape{
        .depth = depth,
        .width = realArg(prof, 4) orelse return null,
        .web = realArg(prof, 5) orelse return null,
        .flange = realArg(prof, 6) orelse return null,
        .fillet = optionalReal(prof, 7, 0) orelse return null,
        .flange_edge = optionalReal(prof, 8, 0) orelse return null,
        .web_edge = optionalReal(prof, 9, 0) orelse return null,
        .web_slope = (try slopeAngle(file, prof, 10, issues)) orelse return null,
        .flange_slope = (try slopeAngle(file, prof, 11, issues)) orelse return null,
    }).outline();
    return null;
}

fn slopeAngle(file: *const IfcFile, prof: EntityInstance, i: usize, issues: ?*diagnostics.Issues) Error!?f64 {
    const angle = optionalReal(prof, i, 0) orelse return null;
    return if (angle == 0) 0 else angle * try planeAngleFactor(file, issues);
}

/// Sample the same section for ordinary, clipped and tapered extrusions.
fn sectionLoop2D(file: *const IfcFile, alloc: std.mem.Allocator, prof: EntityInstance, quality: ?curve_quality.Resolved, issues: ?*diagnostics.Issues) Error!?[]V2 {
    const outline = (try sectionOutline(file, prof, issues)) orelse return null;
    // Oversized radii keep a reported sharp approximation in best effort.
    const out = outline.sample(alloc, quality) catch |err| switch (err) {
        error.UnsupportedEntity => approximate: {
            diagnostics.noteDetail(issues, .unsupported_item, .unsupported_profile, prof.id);
            break :approximate try outline.sharp(alloc);
        },
        else => return err,
    };
    const b = profileBasis2(file, prof);
    for (out) |*point| point.* = mapPoint2(b, point.*);
    return out;
}

const closure_tolerance = 1e-7;

/// Authoring errors in a boundary that its reader can still trace. The reader
/// keeps the first of each kind, in curve order, while it reads the points.
const Boundary = struct {
    /// Largest gap that still counts as the same point.
    tolerance: f64 = closure_tolerance,
    /// For half-spaces only, distinguish a join already snapped by the
    /// curve reader within file precision from a gap bridged by a line.
    accept_snapped: bool = false,
    /// A gap that the reader bridges with a straight line.
    open: bool = false,
    /// A point that is not two-dimensional, or segments that break the schema.
    invalid: ?ProfileDefect = null,

    fn join(self: *Boundary, distance: f64) void {
        if (!(distance <= self.tolerance)) self.open = true;
    }

    fn compositeJoin(self: *Boundary, gap: f64, snapped: bool, declared: f64) void {
        if (self.accept_snapped and snapped and std.math.isFinite(declared) and gap <= declared) return;
        self.join(gap);
    }

    fn reject(self: *Boundary, detail: diagnostics.Detail, id: u64) void {
        if (self.invalid == null) self.invalid = .{ .detail = detail, .id = id };
    }

    /// Drops the repeated end point of a loop that closes.
    fn close(self: *Boundary, loop: *std.ArrayListUnmanaged(V2)) void {
        const gap = vec.distance2(loop.items[0], loop.items[loop.items.len - 1]);
        self.join(gap);
        if (gap < closure_tolerance) _ = loop.pop();
    }

    /// What is wrong with the boundary `curve`. Broken segments explain a gap.
    fn defect(self: Boundary, curve: u64) ?ProfileDefect {
        return self.invalid orelse if (self.open) .{ .detail = .invalid_composite_closure, .id = curve } else null;
    }
};

/// Closed curve -> loop without the repeated end point. Gaps are bridged by a
/// straight line. A caller that passes `boundary` learns what was wrong.
fn closedCurveLoop2D(file: *const IfcFile, alloc: std.mem.Allocator, curve: EntityInstance, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, boundary: ?*Boundary) Error!?[]V2 {
    var out: std.ArrayListUnmanaged(V2) = .empty;
    defer out.deinit(alloc);
    collectCurveLoop2D(file, alloc, curve, &out, issues, quality, boundary) catch |err| switch (err) {
        error.OutOfMemory, error.GeometryTooLarge, error.MalformedGeometry => return err,
        error.UnsupportedEntity => {
            diagnostics.noteDetail(issues, .unsupported_item, .unsupported_curve, curve.id);
            return null;
        },
    };
    if (out.items.len < 3) {
        diagnostics.noteDetail(issues, .invalid_geometry, .too_few_points, curve.id);
        return null;
    }
    var unasked: Boundary = .{};
    (boundary orelse &unasked).close(&out);
    if (!threeDistinctProfilePoints(out.items)) diagnostics.noteDetail(issues, .invalid_geometry, .too_few_points, curve.id);
    if (out.items.len < 3) return null;
    return try out.toOwnedSlice(alloc);
}

fn bsplinePoints2D(file: *const IfcFile, alloc: std.mem.Allocator, curve: EntityInstance, out: *std.ArrayListUnmanaged(V2), quality: ?curve_quality.Resolved, boundary: ?*Boundary) Error!void {
    const Curve = @import("nurbs.zig").Curve;
    if (boundary) |b| {
        if (curve.listAt(1)) |cps| for (cps) |cp| {
            const ref_id = cp.value.asRef() orelse {
                b.reject(.invalid_point, curve.id);
                break;
            };
            if (!planarPoint(file, ref_id)) {
                b.reject(.invalid_point, curve.id);
                break;
            }
        };
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const spline = try Curve.read(file, scratch, curve);
    var work: @import("work.zig").Work = .{};
    var params: std.ArrayListUnmanaged(f64) = .empty;
    const length_scale = units.resolveLength(file).scale_to_metres;
    const default_sagitta = if (std.math.isFinite(length_scale) and length_scale > 0) 0.0005 / length_scale else 0.0005;
    const cap: usize = if (quality) |q| @min(q.max_segments, 4096) else 4096;
    const turn: f64 = if (quality) |q| q.max_angle else 0.1;
    const sagitta: f64 = if (quality) |q| q.chord_error orelse default_sagitta else default_sagitta;
    var spans = spline.basis.spans();
    var segments: usize = 0;
    var first_span = true;
    while (spans.next()) |span| {
        if (segments >= cap) return error.GeometryTooLarge;
        params.clearRetainingCapacity();
        try spline.divide(scratch, &work, &params, span[0], span[1], .{ .turn = turn, .sagitta = sagitta, .count = cap - segments - 1 });
        const index = spline.basis.find(span[0]);
        const start_i: usize = if (first_span) 0 else 1;
        for (start_i..params.items.len + 2) |i| {
            const u = if (i == 0) span[0] else if (i > params.items.len) span[1] else params.items[i - 1];
            const pt = spline.on(index, u).point;
            try out.append(alloc, .{ pt[0], pt[1] });
        }
        segments += params.items.len + 1;
        first_span = false;
    }
}

fn collectCurveLoop2D(file: *const IfcFile, alloc: std.mem.Allocator, curve: EntityInstance, out: *std.ArrayListUnmanaged(V2), issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, boundary: ?*Boundary) Error!void {
    if (curve.isType("IFCCOMPOSITECURVE")) {
        try compositeCurveLoop2D(file, alloc, curve, out, issues, quality, boundary);
    } else if (curve.isType("IFCPOLYLINE")) {
        try polylinePoints2D(file, alloc, curve, out, issues, quality, boundary);
    } else if (curve.isType("IFCINDEXEDPOLYCURVE")) {
        try indexedPolyCurvePoints2D(file, alloc, curve, out, issues, quality, boundary);
    } else if (isConic(curve)) {
        if (boundary) |b| if (!planarPlacement(file, curve)) b.reject(.invalid_point, curve.id);
        try conicPoints2D(file, alloc, curve, out, quality);
    } else if (curve.isType("IFCBSPLINECURVEWITHKNOTS") or curve.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
        try bsplinePoints2D(file, alloc, curve, out, quality, boundary);
    } else {
        return error.UnsupportedEntity;
    }
}

fn isConic(curve: EntityInstance) bool {
    return curve.isType("IFCCIRCLE") or curve.isType("IFCELLIPSE");
}

/// Indexed polycurve -> ordered 2D points.
fn indexedPolyCurvePoints2D(file: *const IfcFile, alloc: std.mem.Allocator, ipc: EntityInstance, out: *std.ArrayListUnmanaged(V2), issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, boundary: ?*Boundary) Error!void {
    const cpl = file.refAt(ipc, 0) orelse return error.MalformedGeometry; // Points
    if (boundary) |b| if (!cpl.isType("IFCCARTESIANPOINTLIST2D")) b.reject(.invalid_point, ipc.id);
    const coord_list = cpl.listAt(0) orelse return error.MalformedGeometry;
    const segments = ipc.listAt(1);
    // Without segments the curve runs through every point.
    if (segments == null) if (quality) |q| try q.spendLines(coord_list.len);
    var pool: std.ArrayListUnmanaged(V2) = .empty;
    defer pool.deinit(alloc);
    for (coord_list) |pair| {
        const coords = switch (pair.value) {
            .list => |l| l,
            else => {
                diagnostics.noteDetail(issues, .dropped_profile, .invalid_point, ipc.id);
                continue;
            },
        };
        if (boundary) |b| if (coords.len != 2) b.reject(.invalid_point, ipc.id);
        if (coords.len < 2) {
            diagnostics.noteDetail(issues, .dropped_profile, .invalid_point, ipc.id);
            continue;
        }
        const x = coords[0].value.asReal() orelse {
            diagnostics.noteDetail(issues, .dropped_profile, .invalid_point, ipc.id);
            continue;
        };
        const y = coords[1].value.asReal() orelse {
            diagnostics.noteDetail(issues, .dropped_profile, .invalid_point, ipc.id);
            continue;
        };
        try pool.append(alloc, .{ x, y });
    }
    if (pool.items.len < 2) {
        diagnostics.noteDetail(issues, .dropped_profile, .too_few_points, ipc.id);
        return;
    }

    if (segments) |segs| {
        const first = out.items.len;
        const ends = consecutiveSegments(segs);
        // The points below merge or are sampled. A boundary is judged by the
        // authored points at its ends.
        defer if (boundary != null and ends != null and out.items.len > first) {
            if (indexedPoint(pool.items, ends.?[0])) |p| out.items[first] = p;
            if (indexedPoint(pool.items, ends.?[1])) |p| out.items[out.items.len - 1] = p;
        };
        if (boundary) |b| if (ends == null) b.reject(.invalid_index, ipc.id);
        var end: ?V2 = null;
        for (segs) |seg| {
            const seg_info = indexedPolyCurveSegment(seg) orelse {
                diagnostics.noteDetail(issues, .dropped_profile, .unsupported_curve, ipc.id);
                continue;
            };
            const arc = seg_info.kind == .arc and seg_info.idxs.len >= 3;
            const idxs = if (arc) seg_info.idxs[0..3] else seg_info.idxs;
            if (idxs.len != 0) {
                const start = indexedPoint(pool.items, idxs[0]);
                if (boundary) |b| if (end) |p| if (start) |q| b.join(vec.distance2(p, q));
                end = indexedPoint(pool.items, idxs[idxs.len - 1]);
            }
            if (arc) {
                try appendIndexedArcSegment(alloc, pool.items, idxs, out, issues, quality);
            } else {
                if (quality) |q| try q.spendLines(idxs.len);
                for (idxs) |idx_arg| {
                    if (indexedPoint(pool.items, idx_arg)) |p| try appendPointDedup(alloc, out, p) else diagnostics.noteDetail(issues, .dropped_profile, .invalid_index, ipc.id);
                }
            }
        }
    } else {
        if (boundary) |b| if (ipc.valueAt(1)) |value| if (value != .omitted) b.reject(.invalid_index, ipc.id);
        // No segments -> polyline through every point in pool order.
        for (pool.items) |p| try out.append(alloc, p);
    }
}

const IndexedPolyCurveSegmentKind = enum { line, arc };

const IndexedPolyCurveSegment = struct {
    kind: IndexedPolyCurveSegmentKind,
    idxs: []const entity_mod.Argument,
};

fn indexedPolyCurveSegment(seg: entity_mod.Argument) ?IndexedPolyCurveSegment {
    return switch (seg.value) {
        .list => |l| .{ .kind = .line, .idxs = l },
        .typed_wrapper => |w| {
            if (w.inner.len == 0) return null;
            const idxs = switch (w.inner[0].value) {
                .list => |l| l,
                else => null,
            };
            if (idxs == null) return null;
            const kind: IndexedPolyCurveSegmentKind = if (std.ascii.eqlIgnoreCase(w.name, "IFCARCINDEX")) .arc else .line;
            return .{ .kind = kind, .idxs = idxs.? };
        },
        else => null,
    };
}

/// IfcIndexedPolyCurve.Consecutive, with the sizes its segment types state: a
/// line has two or more indices, an arc has three, and each segment starts at
/// the index where the one before it ended. Returns the first and last index,
/// or null when the segments break these rules.
fn consecutiveSegments(segs: []const entity_mod.Argument) ?[2]entity_mod.Argument {
    if (segs.len == 0) return null;
    var ends: [2]entity_mod.Argument = undefined;
    for (segs, 0..) |seg, i| {
        const wrapper = switch (seg.value) {
            .typed_wrapper => |w| w,
            else => return null,
        };
        if (wrapper.inner.len != 1) return null;
        const idxs = wrapper.inner[0].value.asList() orelse return null;
        if (std.ascii.eqlIgnoreCase(wrapper.name, "IFCLINEINDEX")) {
            if (idxs.len < 2) return null;
        } else if (!std.ascii.eqlIgnoreCase(wrapper.name, "IFCARCINDEX") or idxs.len != 3) return null;
        for (idxs) |index| if (positiveStepIndex(index) == null) return null;
        if (i == 0) {
            ends[0] = idxs[0];
        } else if (positiveStepIndex(idxs[0]).? != positiveStepIndex(ends[1]).?) return null;
        ends[1] = idxs[idxs.len - 1];
    }
    return ends;
}

fn indexedPoint(pool: []const V2, idx_arg: entity_mod.Argument) ?V2 {
    const i = positiveStepIndex(idx_arg) orelse return null;
    if (i > pool.len) return null;
    return pool[i - 1];
}

fn positiveStepIndex(arg: entity_mod.Argument) ?usize {
    return switch (arg.value) {
        .integer => |value| if (value > 0) std.math.cast(usize, value) else null,
        else => null,
    };
}

fn appendPointDedup(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(V2), p: V2) Error!void {
    if (out.items.len > 0 and vec.distance2(out.items[out.items.len - 1], p) < 1e-10) return;
    try out.append(alloc, p);
}

fn appendIndexedArcSegment(
    alloc: std.mem.Allocator,
    pool: []const V2,
    idxs: []const entity_mod.Argument,
    out: *std.ArrayListUnmanaged(V2),
    issues: ?*diagnostics.Issues,
    quality: ?curve_quality.Resolved,
) Error!void {
    const p0 = indexedPoint(pool, idxs[0]) orelse {
        diagnostics.noteDetail(issues, .dropped_profile, .invalid_index, 0);
        return;
    };
    const pm = indexedPoint(pool, idxs[1]) orelse {
        diagnostics.noteDetail(issues, .dropped_profile, .invalid_index, 0);
        return;
    };
    const p1 = indexedPoint(pool, idxs[2]) orelse {
        diagnostics.noteDetail(issues, .dropped_profile, .invalid_index, 0);
        return;
    };
    const center = circleCenter2(p0, pm, p1) orelse {
        try appendPointDedup(alloc, out, p0);
        try appendPointDedup(alloc, out, pm);
        try appendPointDedup(alloc, out, p1);
        return;
    };
    const r = vec.distance2(center, p0);
    if (r < 1e-12) {
        diagnostics.noteDetail(issues, .dropped_profile, .invalid_dimension, 0);
        return;
    }

    const a0 = std.math.atan2(p0[1] - center[1], p0[0] - center[0]);
    const am = std.math.atan2(pm[1] - center[1], pm[0] - center[0]);
    const a1 = std.math.atan2(p1[1] - center[1], p1[0] - center[0]);
    var span_ccw = normalizeAnglePositive(a1 - a0);
    const mid_ccw = normalizeAnglePositive(am - a0);
    if (mid_ccw > span_ccw) span_ccw -= 2.0 * std.math.pi;

    const n = try qualitySampleCount(quality, r, @abs(span_ccw), 2);
    if (quality != null) try checkArcPointCount(out.items.len, n);
    // Adjacent segments share the authored vertices exactly.
    try appendPointDedup(alloc, out, p0);
    const start = out.items.len;
    for (1..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        const a = a0 + span_ccw * t;
        try appendPointDedup(alloc, out, .{ center[0] + r * @cos(a), center[1] + r * @sin(a) });
    }
    try appendPointDedup(alloc, out, p1);
    if (quality) |q| if (q.samples) |samples| if (out.items.len == start + n)
        try samples.ranges.append(alloc, .{ .start = start, .end = start + n - 1 });
}

fn circleCenter2(a: V2, b: V2, c: V2) ?V2 {
    // Solve for the centre relative to a. Squaring project coordinates
    // loses the digits that describe the radius of a small fillet.
    const x = b[0] - a[0];
    const y = b[1] - a[1];
    const u = c[0] - a[0];
    const v = c[1] - a[1];
    const d = 2.0 * (x * v - y * u);
    const b2 = x * x + y * y;
    const c2 = u * u + v * v;
    if (@abs(d) <= std.math.floatEps(f64) * @max(b2, c2)) return null;
    return .{ a[0] + (b2 * v - c2 * y) / d, a[1] + (c2 * x - b2 * u) / d };
}

pub fn normalizeAnglePositive(a: f64) f64 {
    var out = @mod(a, 2.0 * std.math.pi);
    if (out < 0) out += 2.0 * std.math.pi;
    return out;
}

/// Composite curve segments concatenated; SameSense reverses; junctions deduped.
fn compositeCurveLoop2D(file: *const IfcFile, alloc: std.mem.Allocator, cc: EntityInstance, out: *std.ArrayListUnmanaged(V2), issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, boundary: ?*Boundary) Error!void {
    if (cc.args.len < 1) return error.MalformedGeometry;
    const segs = switch (cc.args[0].value) {
        .list => |l| l,
        else => return error.MalformedGeometry,
    };

    const precision = sourcePrecision(file);
    for (segs) |seg_arg| {
        const seg_id = switch (seg_arg.value) {
            .ref_ => |id| id,
            else => {
                diagnostics.noteDetail(issues, .dropped_profile, .non_reference_member, cc.id);
                return error.MalformedGeometry;
            },
        };
        const seg = file.byId(seg_id) orelse {
            diagnostics.noteDetail(issues, .dropped_profile, .missing_reference, seg_id);
            return error.MalformedGeometry;
        };
        const same_sense = try requiredProfileSense(seg, 1); // arg[1] SameSense
        const curve = file.refAt(seg, 2) orelse {
            diagnostics.noteDetail(issues, .dropped_profile, .missing_reference, seg.id);
            return error.MalformedGeometry;
        }; // arg[2] ParentCurve

        var tmp: std.ArrayListUnmanaged(V2) = .empty;
        defer tmp.deinit(alloc);
        // A missing segment would otherwise become a chord when the next
        // segment is appended or the profile closes.
        try curveForwardPoints2D(file, alloc, curve, &tmp, issues, quality, boundary);
        if (tmp.items.len == 0) {
            diagnostics.noteDetail(issues, .dropped_profile, .too_few_points, curve.id);
            return error.MalformedGeometry;
        }
        if (!same_sense) std.mem.reverse(V2, tmp.items);

        if (out.items.len != 0) {
            const last = out.items[out.items.len - 1];
            const gap = vec.distance2(tmp.items[0], last);
            const snapped = gap < closure_tolerance or gap <= segmentTolerance(precision, tmp.items);
            if (boundary) |b| b.compositeJoin(gap, snapped, precision);
            if (snapped) tmp.items[0] = last;
        }
        for (tmp.items) |p| try appendPointDedup(alloc, out, p);
    }
    if (out.items.len > 1) {
        const last = &out.items[out.items.len - 1];
        const gap = vec.distance2(out.items[0], last.*);
        const snapped = gap <= segmentTolerance(precision, out.items);
        if (boundary) |b| b.compositeJoin(gap, snapped, precision);
        if (snapped) last.* = out.items[0];
    }
}

fn segmentTolerance(precision: f64, points: []const V2) f64 {
    var extent: f64 = 0;
    for (points) |p| extent = @max(extent, vec.distance2(points[0], p));
    return sourceToleranceWithPrecision(precision, &.{.{ points[0][0], points[0][1], 0 }}, extent);
}

fn curveForwardPoints2D(file: *const IfcFile, alloc: std.mem.Allocator, curve: EntityInstance, out: *std.ArrayListUnmanaged(V2), issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, boundary: ?*Boundary) Error!void {
    if (curve.isType("IFCPOLYLINE")) {
        try polylinePoints2D(file, alloc, curve, out, issues, quality, boundary);
    } else if (curve.isType("IFCTRIMMEDCURVE")) {
        const basis = file.refAt(curve, 0) orelse return error.MalformedGeometry;
        if (basis.isType("IFCLINE")) {
            const ends = try trimmedLine2D(file, alloc, curve, basis);
            try out.appendSlice(alloc, &ends);
        } else if (basis.isType("IFCCIRCLE") or basis.isType("IFCELLIPSE")) {
            if (boundary) |b| if (!planarConic(file, curve, basis)) b.reject(.invalid_point, curve.id);
            try arcForwardPoints2D(file, alloc, curve, out, issues, quality);
        } else return error.UnsupportedEntity;
    } else if (curve.isType("IFCINDEXEDPOLYCURVE")) {
        try indexedPolyCurvePoints2D(file, alloc, curve, out, issues, quality, boundary);
    } else if (curve.isType("IFCBSPLINECURVEWITHKNOTS") or curve.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
        try bsplinePoints2D(file, alloc, curve, out, quality, boundary);
    } else {
        return error.UnsupportedEntity;
    }
}

fn planarPoint(file: *const IfcFile, id: u64) bool {
    if (file.cartesianPointAt(id)) |point| return point.n == 2;
    const point = file.byId(id) orelse return false;
    return point.isType("IFCCARTESIANPOINT") and (point.listAt(0) orelse return false).len == 2;
}

fn planarPlacement(file: *const IfcFile, conic: EntityInstance) bool {
    const position = file.refAt(conic, 0) orelse return false;
    return position.isType("IFCAXIS2PLACEMENT2D") and planarPoint(file, position.refIdAt(0) orelse return false);
}

/// Whether the centre and each authored trim point have two coordinates.
/// `trimmedLine2D` makes the same demand of a line.
fn planarConic(file: *const IfcFile, curve: EntityInstance, conic: EntityInstance) bool {
    if (!planarPlacement(file, conic)) return false;
    for (1..3) |i| for (curve.listAt(i) orelse return false) |arg| {
        if (arg.value.asRef()) |id| if (!planarPoint(file, id)) return false;
    };
    return true;
}

// A line parameter multiplies the full IfcVector, independent of angle units.
// Trim1 is always the start. The composite segment handles SameSense separately.
fn trimmedLine2D(file: *const IfcFile, alloc: std.mem.Allocator, curve: EntityInstance, basis: EntityInstance) Error![2]V2 {
    const curves = @import("../analytic/curves.zig");
    const origin = file.refAt(basis, 0) orelse return error.MalformedGeometry;
    const vector = file.refAt(basis, 1) orelse return error.MalformedGeometry;
    if (!vector.isType("IFCVECTOR")) return error.MalformedGeometry;
    const orientation = file.refAt(vector, 0) orelse return error.MalformedGeometry;
    if ((orientation.listAt(0) orelse return error.MalformedGeometry).len != 2 or
        (file.cartesianPointAt(origin.id) orelse return error.MalformedGeometry).n != 2) return error.MalformedGeometry;
    const p = curves.point(file, origin.id) catch return error.MalformedGeometry;
    const magnitude = curves.number(vector, 1) catch return error.MalformedGeometry;
    if (magnitude <= 0) return error.MalformedGeometry;
    const v = vec.scale(curves.direction(file, orientation) catch return error.MalformedGeometry, magnitude);
    const master = curve.enumAt(4) orelse return error.MalformedGeometry;
    var reader = curves.Reader{ .file = file, .a = alloc, .angle_scale = null };
    var result: [2]V2 = undefined;
    var parameters: [2]f64 = undefined;
    for (&result, &parameters, 1..) |*xy, *t, i| {
        for (curve.listAt(i) orelse return error.MalformedGeometry) |arg| {
            if (arg.value.asRef()) |id| {
                if ((file.cartesianPointAt(id) orelse return error.MalformedGeometry).n != 2) return error.MalformedGeometry;
            }
        }
        t.* = reader.trimLine(curve, i, master, p, v) catch return error.MalformedGeometry;
        const point = vec.add(p, vec.scale(v, t.*));
        if (!std.math.isFinite(point[0]) or !std.math.isFinite(point[1])) return error.MalformedGeometry;
        xy.* = point[0..2].*;
    }
    if (std.meta.eql(result[0], result[1]) or
        (parameters[1] > parameters[0]) != try requiredProfileSense(curve, 3)) return error.MalformedGeometry;
    return result;
}

fn polylinePoints2D(file: *const IfcFile, alloc: std.mem.Allocator, pl: EntityInstance, out: *std.ArrayListUnmanaged(V2), issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, boundary: ?*Boundary) Error!void {
    if (pl.args.len < 1) return error.MalformedGeometry;
    const pts = switch (pl.args[0].value) {
        .list => |l| l,
        else => return error.MalformedGeometry,
    };
    if (quality) |q| try q.spendLines(pts.len);
    for (pts) |pa| {
        const id = switch (pa.value) {
            .ref_ => |x| x,
            else => {
                diagnostics.noteDetail(issues, .dropped_profile, .non_reference_member, pl.id);
                continue;
            },
        };
        const p_inst = file.byId(id) orelse {
            diagnostics.noteDetail(issues, .dropped_profile, .missing_reference, id);
            continue;
        };
        if (boundary) |b| if (!planarPoint(file, id)) b.reject(.invalid_point, pl.id);
        const p = point2(file, p_inst) orelse {
            diagnostics.noteDetail(issues, .dropped_profile, .invalid_point, p_inst.id);
            continue;
        };
        try out.append(alloc, p);
    }
}

/// Arc sample count (~0.1 rad/segment, clamped [2, 64]).
fn sampleCount(span: f64) usize {
    // Clamp first: a long span does not fit the integer.
    return @intFromFloat(std.math.clamp(@ceil(span / 0.1), 2, 64));
}

pub fn qualitySampleCount(quality: ?curve_quality.Resolved, radius: f64, span: f64, minimum: u32) Error!usize {
    // Legacy sampling needs the same numeric checks as explicit quality. In
    // particular, a circle fit can overflow even when its input points are finite.
    if (!std.math.isFinite(radius) or radius <= 0 or !std.math.isFinite(span) or span <= 0)
        return error.MalformedGeometry;
    return if (quality) |requested| try requested.segments(radius, span, minimum) else sampleCount(span);
}

fn checkArcPointCount(existing: usize, segments: usize) Error!void {
    const added = std.math.add(usize, segments, 1) catch return error.GeometryTooLarge;
    const total = std.math.add(usize, existing, added) catch return error.GeometryTooLarge;
    try curve_quality.checkPointCount(total, V2);
}

fn containsCI(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn planeAngleFactor(file: *const IfcFile, issues: ?*diagnostics.Issues) Error!f64 {
    return units.resolvePlaneAngle(file).factor() orelse {
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, 0);
        return error.MalformedGeometry;
    };
}

/// IfcCircle or IfcEllipse in the profile plane.
const Conic = struct {
    basis: Basis2,
    radius: f64,
    /// Second semi-axis over the first; exactly 1 for a circle.
    flattening: f64,

    /// Largest distance from the profile plane, relative to the radius.
    const plane_tolerance = 1e-6;

    fn read(file: *const IfcFile, curve: EntityInstance) Error!Conic {
        const radius = realArg(curve, 1) orelse return error.MalformedGeometry;
        const flattening = if (curve.isType("IFCELLIPSE")) (realArg(curve, 2) orelse return error.MalformedGeometry) / radius else 1;
        if (!std.math.isFinite(flattening) or flattening <= 0) return error.MalformedGeometry;
        const position = strictAxisPlacementTransform(file, curve.refIdAt(0) orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        // A 3D placement must keep the conic in the profile plane. Its axis
        // may point down, which reverses the direction of travel.
        const m = position.m;
        if (@max(@abs(m[2]), @abs(m[6])) > plane_tolerance or @abs(m[11]) > plane_tolerance * radius) return error.UnsupportedEntity;
        const basis: Basis2 = .{ .origin = .{ m[3], m[7] }, .x = .{ m[0], m[4] }, .y = .{ m[1], m[5] } };
        return .{ .basis = basis, .radius = radius, .flattening = flattening };
    }

    fn majorRadius(self: Conic) f64 {
        return self.radius * @max(1, self.flattening);
    }

    fn point(self: Conic, t: f64) V2 {
        const b = self.basis;
        const ct = @cos(t);
        const st = self.flattening * @sin(t);
        return .{
            b.origin[0] + self.radius * (ct * b.x[0] + st * b.y[0]),
            b.origin[1] + self.radius * (ct * b.x[1] + st * b.y[1]),
        };
    }
};

/// Whole conic as a loop that repeats its first point, like a closed polyline.
fn conicPoints2D(file: *const IfcFile, alloc: std.mem.Allocator, curve: EntityInstance, out: *std.ArrayListUnmanaged(V2), quality: ?curve_quality.Resolved) Error!void {
    const conic = try Conic.read(file, curve);
    const n = try qualitySampleCount(quality, conic.majorRadius(), 2.0 * std.math.pi, 3);
    try checkArcPointCount(out.items.len, n);
    const points = try out.addManyAsSlice(alloc, n + 1);
    for (points[0..n], 0..) |*p, i| p.* = conic.point(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
    points[n] = points[0];
}

const ProfileArc = struct {
    conic: Conic,
    start: f64,
    sweep: f64,

    fn angle(self: ProfileArc, i: usize, n: usize) f64 {
        return self.start + self.sweep * (@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
    }

    /// Offset the circle before sampling so both end caps stay radial.
    fn strip(self: ProfileArc, alloc: std.mem.Allocator, thickness: f64, quality: ?curve_quality.Resolved) Error!?[]V2 {
        const half = thickness / 2;
        if (!(half > 0 and half < self.conic.radius) or @abs(self.sweep) >= 2 * std.math.pi) return null;
        var outer = self.conic;
        var inner = self.conic;
        outer.radius += half;
        inner.radius -= half;
        const n = try qualitySampleCount(quality, outer.radius, @abs(self.sweep), 2);
        try checkArcPointCount(0, n);
        try curve_quality.checkPointCount(2 * (n + 1), V2);
        const loop = try alloc.alloc(V2, 2 * (n + 1));
        for (0..n + 1) |i| {
            const t = self.angle(i, n);
            loop[i] = outer.point(t);
            loop[loop.len - 1 - i] = inner.point(t);
        }
        return loop;
    }
};

/// Trimmed circle or ellipse arc. SenseAgreement=false takes complement; wraps through 2*pi when Trim2 < Trim1.
fn readProfileArc(file: *const IfcFile, alloc: std.mem.Allocator, tc: EntityInstance, issues: ?*diagnostics.Issues) Error!?ProfileArc {
    const circle = file.refAt(tc, 0) orelse return error.MalformedGeometry;
    const conic = try Conic.read(file, circle);
    const b = conic.basis;

    // Trim selectors are unordered. Follow MasterRepresentation and check
    // Cartesian trims against the same conic used to sample the profile.
    const curves = @import("../analytic/curves.zig");
    var reader = curves.Reader{ .file = file, .a = alloc, .angle_scale = try planeAngleFactor(file, issues) };
    const master = tc.enumAt(4) orelse return error.MalformedGeometry;
    const exact: @import("../analytic/types.zig").Segment = .{
        .type = if (circle.isType("IFCELLIPSE")) .ellipse else .circle,
        .centre = .{ b.origin[0], b.origin[1], 0 },
        .normal = .{ 0, 0, if (b.x[0] * b.y[1] - b.x[1] * b.y[0] < 0) -1 else 1 },
        .x_axis = .{ b.x[0], b.x[1], 0 },
        .radius = conic.radius,
        .radius_y = conic.radius * conic.flattening,
    };
    const t1 = try profileTrimAngle(&reader, tc, 1, master, exact);
    const t2 = try profileTrimAngle(&reader, tc, 2, master, exact);
    if (!std.math.isFinite(t1) or !std.math.isFinite(t2) or !std.math.isFinite(t2 - t1)) {
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, tc.id);
        return error.MalformedGeometry;
    }
    const agree = try requiredProfileSense(tc, 3); // arg[3] SenseAgreement

    const two_pi = 2.0 * std.math.pi;
    var fwd_span = normalizeAnglePositive(t2 - t1);
    if (fwd_span < 1e-9) {
        // Trim1 == Trim2 modulo the period. A nonzero angular difference
        // means a full circle; apply this tolerance in radians too.
        if (@abs(t2 - t1) > 1e-9) fwd_span = two_pi else return null;
    }
    const span = if (agree) fwd_span else two_pi - fwd_span;
    if (span < 1e-9) return null;
    return .{ .conic = conic, .start = t1, .sweep = if (agree) span else -span };
}

fn arcForwardPoints2D(file: *const IfcFile, alloc: std.mem.Allocator, tc: EntityInstance, out: *std.ArrayListUnmanaged(V2), issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved) Error!void {
    const arc = (try readProfileArc(file, alloc, tc, issues)) orelse return;
    const n = try qualitySampleCount(quality, arc.conic.majorRadius(), @abs(arc.sweep), 2);
    if (quality != null) try checkArcPointCount(out.items.len, n);
    var i: usize = 0;
    while (i <= n) : (i += 1) {
        try out.append(alloc, arc.conic.point(arc.angle(i, n)));
    }
}

fn profileTrimAngle(reader: *@import("../analytic/curves.zig").Reader, tc: EntityInstance, i: usize, master: []const u8, conic: @import("../analytic/types.zig").Segment) Error!f64 {
    const curves = @import("../analytic/curves.zig");
    return reader.trimAngle(tc, i, master, conic) catch |err| {
        // Some writers round the redundant Cartesian endpoint to 0.001 mm.
        // Accept the supplied parameter only when it reproduces that point
        // to within a micron. Keep the exact analytic reader unchanged.
        if (err != error.Malformed or !sameType(master, ".CARTESIAN.")) return error.MalformedGeometry;
        const trims = tc.listAt(i) orelse return error.MalformedGeometry;
        if (trims.len != 2) return error.MalformedGeometry;
        const id = trims[0].value.asRef() orelse trims[1].value.asRef() orelse return error.MalformedGeometry;
        const point = curves.point(reader.file, id) catch return error.MalformedGeometry;
        const angle = reader.trimAngle(tc, i, ".PARAMETER.", conic) catch return error.MalformedGeometry;
        var arc = conic;
        arc.start = angle;
        const scale = units.resolveLengthStrict(reader.file) orelse return error.MalformedGeometry;
        const roundoff = curves.lengthTolerance(&.{point}, 0);
        if (!(vec.distance(point, curves.at(arc, false)) <= 1e-6 / scale + roundoff)) return error.MalformedGeometry;
        return angle;
    };
}

/// Preserve the legacy direction fallback while exposing unusable supplied data.
fn extrusionDirection(file: *const IfcFile, solid: EntityInstance, issues: ?*diagnostics.Issues) V3 {
    if (issues != null and (solid.refIdAt(2) == null or strictPlacementDirection(file, solid, 2, 3, .{ 0, 0, 1 }) == null))
        diagnostics.noteDetail(issues, .extrusion_direction_fallback, .invalid_direction, solid.refIdAt(2) orelse solid.id);
    if (file.refAt(solid, 2)) |direction| {
        if (pointN(file, direction)) |value| {
            const length = vec.length(value);
            if (!std.math.isFinite(length)) diagnostics.noteDetail(issues, .extrusion_direction_fallback, .invalid_direction, direction.id);
            if (length > 1e-12) return value;
        }
    }
    diagnostics.noteDetail(issues, .extrusion_direction_fallback, .invalid_direction, solid.refIdAt(2) orelse solid.id);
    return .{ 0, 0, 1 };
}

pub fn mapExtrudedAreaSolidWithQuality(file: *const IfcFile, alloc: std.mem.Allocator, solid: EntityInstance, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved) Error!?Node {
    inspectPlacementAttribute(file, solid, 1, issues);
    if (!solid.isType("IFCEXTRUDEDAREASOLID")) return null;

    const prof = file.refAt(solid, 0) orelse {
        diagnostics.noteDetail(issues, .invalid_geometry, .missing_reference, solid.refIdAt(0) orelse solid.id);
        return null;
    }; // arg[0] SweptArea
    var sampling = quality;
    if (sampling) |*q| if (q.samples) |samples| {
        // Only these decoders preserve the sampler's vertex indices.
        samples.conic = prof.isType("IFCCIRCLEPROFILEDEF") or prof.isType("IFCELLIPSEPROFILEDEF");
        const curve = if (prof.isType("IFCARBITRARYCLOSEDPROFILEDEF")) file.refAt(prof, 2) else null;
        if (curve) |c| samples.conic = isConic(c);
        if (curve == null or !curve.?.isType("IFCINDEXEDPOLYCURVE")) q.samples = null;
    };
    const maybe_loop = try profileLoop2D(file, alloc, prof, issues, sampling);
    const loop2d = maybe_loop orelse return null;
    defer alloc.free(loop2d);
    if (loop2d.len < 3) return null;
    var basis: Basis3 = defaultBasis3();
    if (file.refAt(solid, 1)) |pos| {
        if (placement3Basis(file, pos)) |bb| basis = bb else diagnostics.noteDetail(issues, .invalid_placement, .invalid_placement, pos.id);
    }

    const depth = realArg(solid, 3) orelse {
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, solid.id);
        return null;
    }; // arg[3] Depth
    const dir = extrusionDirection(file, solid, issues);
    const dir_world = mapVec3(basis, dir);

    // Profile readers already return open arrays for closed rings. A short
    // final edge is part of the profile, especially in kilometre projects.
    const world = try alloc.alloc(V3, loop2d.len);
    for (loop2d, world) |p, *dest| dest.* = map2to3(basis, p);
    return Node{ .extrude = .{
        .base_loop = world,
        .dir = dir_world,
        .depth = depth,
    } };
}

pub fn mapHalfSpaceSolidReported(file: *const IfcFile, inst: EntityInstance, issues: ?*diagnostics.Issues) ?struct { origin: V3, normal: V3 } {
    const surface = file.refAt(inst, 0) orelse return null; // BaseSurface
    if (!surface.isType("IFCPLANE")) return null;
    const position = file.refAt(surface, 0) orelse return null; // IfcPlane.Position
    inspectPlacementAttribute(file, surface, 0, issues);
    const plane = planeOriginNormal(file, position) orelse return null;
    const agrees = boolArg(inst, 1); // AgreementFlag
    return .{
        .origin = plane.origin,
        .normal = if (agrees) plane.normal else vec.scale(plane.normal, -1.0),
    };
}

/// IfcPolygonalBoundedHalfSpace limits its plane to `points`, placed by `frame`
/// and swept without end both ways along the frame's Z axis.
pub const HalfSpaceBoundary = struct { points: []V2, frame: Mat4, open: bool };

/// Never returns a boundary that lost points: it would cut the wrong material.
/// A gap is closed by a straight line and reported as `open`. Callers check for crossings.
pub fn mapHalfSpaceBoundary(file: *const IfcFile, alloc: std.mem.Allocator, inst: EntityInstance, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved) Error!HalfSpaceBoundary {
    const position = file.refAt(inst, 2) orelse return error.MalformedGeometry;
    const curve = file.refAt(inst, 3) orelse return error.MalformedGeometry;
    if (!position.isType("IFCAXIS2PLACEMENT3D")) return error.MalformedGeometry;
    const agreement = inst.enumAt(1) orelse return error.MalformedGeometry;
    if (!sameType(agreement, ".T.") and !sameType(agreement, ".F.")) return error.MalformedGeometry;
    const frame = strictAxisPlacementTransform(file, position.id) orelse return error.MalformedGeometry;
    var curve_issues: diagnostics.Issues = .{};
    defer if (issues) |observed| observed.merge(curve_issues);
    var boundary: Boundary = .{ .accept_snapped = true };
    const points = (try closedCurveLoop2D(file, alloc, curve, &curve_issues, quality, &boundary)) orelse
        return if (curve_issues.has(.unsupported_item)) error.UnsupportedEntity else error.MalformedGeometry;
    errdefer alloc.free(points);
    if (curve_issues.incomplete()) return error.MalformedGeometry;
    if (boundary.open) diagnostics.noteDetail(&curve_issues, .invalid_geometry, .invalid_composite_closure, curve.id);
    return .{ .points = points, .frame = frame, .open = boundary.open };
}

pub const ExtrudedWithVoids = struct {
    outer_loop: []const tax.Point3,
    inner_loops: []const []const tax.Point3,
    dir: tax.Vec3,
    depth: f64,

    pub fn deinit(self: ExtrudedWithVoids, alloc: std.mem.Allocator) void {
        alloc.free(self.outer_loop);
        for (self.inner_loops) |loop| alloc.free(loop);
        alloc.free(self.inner_loops);
    }
};

const ProfileLoopsWithVoids2D = struct {
    outer: []V2,
    inner: [][]V2,

    fn deinit(self: *ProfileLoopsWithVoids2D, alloc: std.mem.Allocator) void {
        alloc.free(self.outer);
        for (self.inner) |loop| alloc.free(loop);
        alloc.free(self.inner);
        self.* = undefined;
    }
};

/// Boundary of any profile; `inner` is empty unless the profile has voids.
/// `order` lists the authored voids in the order to return them.
fn profileLoops2D(file: *const IfcFile, alloc: std.mem.Allocator, prof: EntityInstance, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, order: ?[]const u32) Error!?ProfileLoopsWithVoids2D {
    if (profileHasVoids(file, prof)) return profileLoopsWithVoids2D(file, alloc, prof, issues, quality, order);
    const outer = (try profileLoop2D(file, alloc, prof, issues, quality)) orelse return null;
    return .{ .outer = outer, .inner = &.{} };
}

fn profileLoopsWithVoids2D(file: *const IfcFile, alloc: std.mem.Allocator, prof: EntityInstance, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, order: ?[]const u32) Error!?ProfileLoopsWithVoids2D {
    // Simple profiles take the ordinary extrusion path without constructing void rings.
    if (!profileHasVoids(file, prof)) return null;
    const result = try profileLoopsWithVoidsCore(file, alloc, prof, issues, quality, order);
    if (result == null and (prof.isType("IFCRECTANGLEHOLLOWPROFILEDEF") or prof.isType("IFCCIRCLEHOLLOWPROFILEDEF")))
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_dimension, prof.id);
    return result;
}

/// Drops the repeated end point. A boundary with a gap, there or between its
/// segments, is joined by a straight line, but reported.
fn closeVoidedBoundary(loop: *std.ArrayListUnmanaged(V2), boundary: *Boundary, curve: EntityInstance, issues: ?*diagnostics.Issues) void {
    boundary.close(loop);
    if (!boundary.open) return;
    const defect = boundary.defect(curve.id).?;
    diagnostics.noteDetail(issues, .invalid_geometry, defect.detail, defect.id);
}

fn profileLoopsWithVoidsCore(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    prof: EntityInstance,
    issues: ?*diagnostics.Issues,
    quality: ?curve_quality.Resolved,
    order: ?[]const u32,
) Error!?ProfileLoopsWithVoids2D {
    const diagnostic_context = diagnostics.enter(issues, prof.id);
    defer diagnostics.leave(issues, diagnostic_context);
    if (isDerivedProfile(prof)) {
        const source = profileSource(file, prof, issues) orelse return null;
        const loops = (try profileLoopsWithVoids2D(file, alloc, source.base, issues, if (quality) |q| try q.withTransform(source.operator.m) else null, order)) orelse return null;
        source.loop(loops.outer);
        for (loops.inner) |loop| source.loop(loop);
        return loops;
    }
    inspectProfileType(prof, issues);
    if (prof.isType("IFCRECTANGLEHOLLOWPROFILEDEF")) {
        const xdim = realArg(prof, 3) orelse return null;
        const ydim = realArg(prof, 4) orelse return null;
        const thickness = realArg(prof, 5) orelse return null;
        const inner_radius = realArg(prof, 6) orelse 0;
        const outer_radius = realArg(prof, 7) orelse 0;
        if (thickness <= 0 or 2.0 * thickness >= xdim or 2.0 * thickness >= ydim) return null;
        if (inner_radius < 0 or
            inner_radius > xdim / 2.0 - thickness or
            inner_radius > ydim / 2.0 - thickness or
            outer_radius < 0 or
            outer_radius > xdim / 2.0 or
            outer_radius > ydim / 2.0)
            return null;

        const outer = (try roundedRectangleDimensionsLoop2D(
            file,
            alloc,
            prof,
            xdim,
            ydim,
            outer_radius,
            quality,
        )) orelse return null;
        errdefer alloc.free(outer);
        const hole = (try roundedRectangleDimensionsLoop2D(
            file,
            alloc,
            prof,
            xdim - 2.0 * thickness,
            ydim - 2.0 * thickness,
            inner_radius,
            quality,
        )) orelse {
            alloc.free(outer);
            return null;
        };
        errdefer alloc.free(hole);
        const inner = try alloc.alloc([]V2, 1);
        inner[0] = hole;
        return .{ .outer = outer, .inner = inner };
    }

    if (prof.isType("IFCCIRCLEHOLLOWPROFILEDEF")) {
        const radius = realArg(prof, 3) orelse return null;
        const thickness = realArg(prof, 4) orelse return null;
        if (thickness <= 0 or thickness >= radius) return null;

        // Sample both concentric circles with the outer radius's segment count
        // so coarse chord budgets never assign different N to thin-walled rings.
        // Call qualitySampleCount twice to keep loftRings' two-slot Plan synced.
        const outer_n = try qualitySampleCount(quality, radius, 2.0 * std.math.pi, 3);
        const hole_n = try qualitySampleCount(quality, radius, 2.0 * std.math.pi, 3);
        const n = @max(outer_n, hole_n);
        const outer = try ellipseLoopWithCount2D(file, alloc, prof, radius, radius, n, quality);
        errdefer alloc.free(outer);
        const hole = try ellipseLoopWithCount2D(file, alloc, prof, radius - thickness, radius - thickness, n, quality);
        errdefer alloc.free(hole);
        const inner = try alloc.alloc([]V2, 1);
        inner[0] = hole;
        return .{ .outer = outer, .inner = inner };
    }

    if (!prof.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) return null;

    const outer_curve = file.refAt(prof, 2) orelse {
        diagnostics.noteDetail(issues, .invalid_geometry, .missing_reference, prof.refIdAt(2) orelse prof.id);
        return null;
    };
    var outer: std.ArrayListUnmanaged(V2) = .empty;
    defer outer.deinit(alloc);
    var boundary: Boundary = .{};
    collectCurveLoop2D(file, alloc, outer_curve, &outer, issues, quality, &boundary) catch |err| switch (err) {
        error.OutOfMemory, error.GeometryTooLarge => return err,
        else => {
            if (issues) |observed| if (observed.bits == 0) observed.addDetail(if (err == error.UnsupportedEntity) .unsupported_item else .invalid_geometry, if (err == error.UnsupportedEntity) .unsupported_curve else .invalid_attribute, outer_curve.id);
            return null;
        },
    };
    if (outer.items.len < 3) {
        diagnostics.noteDetail(issues, .invalid_geometry, .too_few_points, outer_curve.id);
        return null;
    }
    closeVoidedBoundary(&outer, &boundary, outer_curve, issues);
    if (outer.items.len < 3) {
        diagnostics.noteDetail(issues, .invalid_geometry, .too_few_points, outer_curve.id);
        return null;
    }

    var inner: std.ArrayListUnmanaged([]V2) = .empty;
    errdefer {
        for (inner.items) |loop| alloc.free(loop);
        inner.deinit(alloc);
    }
    if (prof.listAt(3)) |inner_curves| {
        try inner.ensureTotalCapacity(alloc, inner_curves.len);
        for (0..inner_curves.len) |i| {
            const inner_curve = switch (inner_curves[if (order) |o| o[i] else i].value) {
                .ref_ => |id| file.byId(id) orelse {
                    diagnostics.noteDetail(issues, .dropped_profile, .missing_reference, id);
                    continue;
                },
                else => {
                    diagnostics.noteDetail(issues, .dropped_profile, .non_reference_member, prof.id);
                    continue;
                },
            };
            var loop: std.ArrayListUnmanaged(V2) = .empty;
            defer loop.deinit(alloc);
            boundary = .{};
            collectCurveLoop2D(file, alloc, inner_curve, &loop, issues, quality, &boundary) catch |err| switch (err) {
                error.OutOfMemory, error.GeometryTooLarge => return err,
                else => {
                    diagnostics.noteDetail(issues, .dropped_profile, .unsupported_curve, inner_curve.id);
                    continue;
                },
            };
            if (loop.items.len < 3) {
                diagnostics.noteDetail(issues, .dropped_profile, .too_few_points, inner_curve.id);
                continue;
            }
            closeVoidedBoundary(&loop, &boundary, inner_curve, issues);
            // Count distinct coordinates, not aggregate entries: A,B,A,B also
            // has too little support. Preserve the established geometry route.
            if (!threeDistinctProfilePoints(loop.items)) diagnostics.noteDetail(issues, .dropped_profile, .too_few_points, inner_curve.id);
            if (loop.items.len < 3) continue;
            inner.appendAssumeCapacity(try loop.toOwnedSlice(alloc));
        }
    } else diagnostics.noteDetail(issues, .dropped_profile, .invalid_attribute, prof.id);

    const outer_owned = try outer.toOwnedSlice(alloc);
    errdefer alloc.free(outer_owned);
    const inner_owned = try inner.toOwnedSlice(alloc);
    return .{ .outer = outer_owned, .inner = inner_owned };
}

pub fn mapExtrudedWithVoidsWithQuality(file: *const IfcFile, alloc: std.mem.Allocator, solid: EntityInstance, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved) Error!?ExtrudedWithVoids {
    inspectPlacementAttribute(file, solid, 1, issues);
    if (!solid.isType("IFCEXTRUDEDAREASOLID")) return null;
    const prof = file.refAt(solid, 0) orelse {
        diagnostics.noteDetail(issues, .invalid_geometry, .missing_reference, solid.refIdAt(0) orelse solid.id);
        return null;
    };
    var profile = (try profileLoopsWithVoids2D(file, alloc, prof, issues, quality, null)) orelse return null;
    defer profile.deinit(alloc);
    var basis: Basis3 = defaultBasis3();
    if (file.refAt(solid, 1)) |pos| {
        if (placement3Basis(file, pos)) |bb| basis = bb else diagnostics.noteDetail(issues, .invalid_placement, .invalid_placement, pos.id);
    }
    const depth = realArg(solid, 3) orelse {
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, solid.id);
        return null;
    };
    const dir = extrusionDirection(file, solid, issues);
    const dir_world = mapVec3(basis, dir);
    const outer = try mapLoop3(alloc, basis, profile.outer);
    errdefer alloc.free(outer);
    return ExtrudedWithVoids{
        .outer_loop = outer,
        .inner_loops = try mapLoops3(alloc, basis, profile.inner),
        .dir = dir_world,
        .depth = depth,
    };
}

fn mapLoop3(alloc: std.mem.Allocator, basis: Basis3, loop: []const V2) error{OutOfMemory}![]V3 {
    const out = try alloc.alloc(V3, loop.len);
    for (out, loop) |*q, p| q.* = map2to3(basis, p);
    return out;
}

fn mapLoops3(alloc: std.mem.Allocator, basis: Basis3, loops: []const []V2) error{OutOfMemory}![]const []const V3 {
    const out = try alloc.alloc([]const V3, loops.len);
    errdefer alloc.free(out);
    for (loops, out, 0..) |loop, *mapped, i| {
        errdefer for (out[0..i]) |done| alloc.free(done);
        mapped.* = try mapLoop3(alloc, basis, loop);
    }
    return out;
}

pub const RevolvedSolid = struct {
    base_loop: []const tax.Point3,
    inner_loops: []const []const tax.Point3,
    axis_pt: tax.Point3,
    axis_input: tax.Vec3,
    axis_dir: tax.Vec3,
    angle: f64,

    pub fn deinit(self: RevolvedSolid, alloc: std.mem.Allocator) void {
        alloc.free(self.base_loop);
        for (self.inner_loops) |loop| alloc.free(loop);
        alloc.free(self.inner_loops);
    }
};

pub fn mapRevolvedAreaSolidWithQuality(file: *const IfcFile, alloc: std.mem.Allocator, solid: EntityInstance, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved) Error!?RevolvedSolid {
    inspectPlacementAttribute(file, solid, 1, issues);
    if (!solid.isType("IFCREVOLVEDAREASOLID")) return null;

    const prof = file.refAt(solid, 0) orelse {
        diagnostics.noteDetail(issues, .invalid_geometry, .missing_reference, solid.refIdAt(0) orelse solid.id);
        return null;
    }; // arg[0] SweptArea
    var profile = (try profileLoops2D(file, alloc, prof, issues, quality, null)) orelse return null;
    defer profile.deinit(alloc);
    if (profile.outer.len < 3) return null;
    var basis: Basis3 = defaultBasis3();
    if (file.refAt(solid, 1)) |pos| {
        if (placement3Basis(file, pos)) |bb| basis = bb else diagnostics.noteDetail(issues, .invalid_placement, .invalid_placement, pos.id);
    }
    // direction (IfcDirection). Both positioned by the solid's Position.
    const axis_placement = file.refAt(solid, 2) orelse return null;
    const axis_loc_inst = file.refAt(axis_placement, 0) orelse return null;
    const axis_loc = pointN(file, axis_loc_inst) orelse return null;
    var axis_dir: V3 = .{ 0, 1, 0 };
    if (file.refAt(axis_placement, 1)) |d| {
        if (pointN(file, d)) |dv| {
            if (vec.length(dv) > 1e-12) axis_dir = dv;
        }
    }

    const raw_angle = realArg(solid, 3) orelse return null;
    const angle = raw_angle * try planeAngleFactor(file, issues);
    if (!std.math.isFinite(angle) or angle <= 0 or angle > @import("revolution_limits.zig").max_angle) {
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_dimension, solid.id);
        return error.MalformedGeometry;
    }

    if (!try @import("revolution_conic.zig").alignContact(alloc, file, prof, profile.outer, profile.inner, axis_loc, axis_dir, profileBasis2, Conic.read)) {
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_dimension, solid.id);
        return error.MalformedGeometry;
    }

    const axis_pt_world = vec.add(basis.origin, mapVec3(basis, axis_loc));
    const axis_dir_world = mapVec3(basis, axis_dir);
    // Placement can cancel large local coordinates before the mesh sees them.
    // Keep the absolute contributions only where axial motion affects this coordinate.
    var axis_input: V3 = @splat(0);
    for (basis.x, basis.y, &axis_input) |x, y, *m| {
        if (x * axis_dir[0] != 0 or y * axis_dir[1] != 0)
            m.* = @abs(x * axis_loc[0]) + @abs(y * axis_loc[1]);
    }

    const outer = try mapLoop3(alloc, basis, profile.outer);
    errdefer alloc.free(outer);
    return RevolvedSolid{
        .base_loop = outer,
        .inner_loops = try mapLoops3(alloc, basis, profile.inner),
        .axis_pt = axis_pt_world,
        .axis_input = axis_input,
        .axis_dir = axis_dir_world,
        .angle = angle,
    };
}

/// Row-major 4x4 transform (column-vector convention).
pub const Mat4 = struct {
    m: [16]f64 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },

    pub fn identity() Mat4 {
        return .{ .m = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } };
    }

    pub fn isIdentity(self: Mat4) bool {
        const identity_matrix = Mat4.identity();
        return std.mem.eql(f64, &self.m, &identity_matrix.m);
    }

    pub fn fromBasis(b: Basis3) Mat4 {
        var r = Mat4.identity();
        r.m[0] = b.x[0];
        r.m[4] = b.x[1];
        r.m[8] = b.x[2]; // col 0 = x axis
        r.m[1] = b.y[0];
        r.m[5] = b.y[1];
        r.m[9] = b.y[2]; // col 1 = y axis
        r.m[2] = b.z[0];
        r.m[6] = b.z[1];
        r.m[10] = b.z[2]; // col 2 = z axis
        r.m[3] = b.origin[0];
        r.m[7] = b.origin[1];
        r.m[11] = b.origin[2];
        return r;
    }

    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        var r: Mat4 = .{};
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            var j: usize = 0;
            while (j < 4) : (j += 1) {
                var s: f64 = 0;
                var k: usize = 0;
                while (k < 4) : (k += 1) s += a.m[i * 4 + k] * b.m[k * 4 + j];
                r.m[i * 4 + j] = s;
            }
        }
        return r;
    }

    pub fn transformPoint(self: Mat4, p: V3) V3 {
        return .{
            self.m[0] * p[0] + self.m[1] * p[1] + self.m[2] * p[2] + self.m[3],
            self.m[4] * p[0] + self.m[5] * p[1] + self.m[6] * p[2] + self.m[7],
            self.m[8] * p[0] + self.m[9] * p[1] + self.m[10] * p[2] + self.m[11],
        };
    }

    pub fn transformVec(self: Mat4, v: V3) V3 {
        return .{
            self.m[0] * v[0] + self.m[1] * v[1] + self.m[2] * v[2],
            self.m[4] * v[0] + self.m[5] * v[1] + self.m[6] * v[2],
            self.m[8] * v[0] + self.m[9] * v[1] + self.m[10] * v[2],
        };
    }

    /// Extrusion directions are ratios: depth measures distance along their
    /// unit vector. Carry the affine stretch into depth before tessellation
    /// normalizes the transformed direction again.
    pub fn transformExtrusionDepth(self: Mat4, direction: V3, depth: f64) f64 {
        const unit_direction = vec.normalize(direction) orelse return std.math.nan(f64);
        return depth * vec.length(self.transformVec(unit_direction));
    }

    pub fn isRigid(self: Mat4) bool {
        const tol = 1e-9;

        // Column 0 norm.
        const c0n = self.m[0] * self.m[0] + self.m[4] * self.m[4] + self.m[8] * self.m[8];
        const d0 = c0n - 1.0;
        if (d0 > tol or d0 < -tol) return false;

        // Column 1 norm.
        const c1n = self.m[1] * self.m[1] + self.m[5] * self.m[5] + self.m[9] * self.m[9];
        const d1 = c1n - 1.0;
        if (d1 > tol or d1 < -tol) return false;

        // Column 2 norm.
        const c2n = self.m[2] * self.m[2] + self.m[6] * self.m[6] + self.m[10] * self.m[10];
        const d2 = c2n - 1.0;
        if (d2 > tol or d2 < -tol) return false;

        // Column orthogonality (dot products near zero).
        const c0c1 = self.m[0] * self.m[1] + self.m[4] * self.m[5] + self.m[8] * self.m[9];
        if (c0c1 > tol or c0c1 < -tol) return false;

        const c0c2 = self.m[0] * self.m[2] + self.m[4] * self.m[6] + self.m[8] * self.m[10];
        if (c0c2 > tol or c0c2 < -tol) return false;

        const c1c2 = self.m[1] * self.m[2] + self.m[5] * self.m[6] + self.m[9] * self.m[10];
        if (c1c2 > tol or c1c2 < -tol) return false;

        // Determinant > 0 (no reflection).
        // For a 3x3 orthonormal matrix, det = ±1.
        // det = c0 . (c1 × c2)
        const det = self.m[0] * (self.m[5] * self.m[10] - self.m[6] * self.m[9]) +
            self.m[1] * (self.m[6] * self.m[8] - self.m[4] * self.m[10]) +
            self.m[2] * (self.m[4] * self.m[9] - self.m[5] * self.m[8]);
        if (det <= tol) return false;

        return true;
    }

    pub fn invertOrthonormal(self: Mat4) Mat4 {
        var r = Mat4.identity();
        r.m[0] = self.m[0];
        r.m[1] = self.m[4];
        r.m[2] = self.m[8];
        r.m[4] = self.m[1];
        r.m[5] = self.m[5];
        r.m[6] = self.m[9];
        r.m[8] = self.m[2];
        r.m[9] = self.m[6];
        r.m[10] = self.m[10];
        const tx = self.m[3];
        const ty = self.m[7];
        const tz = self.m[11];
        r.m[3] = -(r.m[0] * tx + r.m[1] * ty + r.m[2] * tz);
        r.m[7] = -(r.m[4] * tx + r.m[5] * ty + r.m[6] * tz);
        r.m[11] = -(r.m[8] * tx + r.m[9] * ty + r.m[10] * tz);
        return r;
    }
};

/// Strict axis placement for metadata/diagnostics. Never substitutes identity
/// for malformed supplied references, dimensions, directions or coordinates.
pub fn strictAxisPlacementTransform(file: *const IfcFile, placement_id: u64) ?Mat4 {
    const inst = file.byId(placement_id) orelse return null;
    const dimension: usize = if (inst.isType("IFCAXIS2PLACEMENT3D")) 3 else if (inst.isType("IFCAXIS2PLACEMENT2D")) 2 else return null;
    const origin = strictPlacementOrigin(file, inst, dimension) orelse return null;
    var basis = defaultBasis3();
    basis.origin = origin;
    if (dimension == 2) {
        basis.x = strictPlacementDirection(file, inst, 1, 2, .{ 1, 0, 0 }) orelse return null;
        basis.y = .{ -basis.x[1], basis.x[0], 0 };
    } else {
        const axis = inst.valueAt(1) orelse return null;
        const reference = inst.valueAt(2) orelse return null;
        if ((axis == .omitted) != (reference == .omitted)) return null;
        basis.z = strictPlacementDirection(file, inst, 1, 3, .{ 0, 0, 1 }) orelse return null;
        const approximate_x = strictPlacementDirection(file, inst, 2, 3, .{ 1, 0, 0 }) orelse return null;
        basis.y = strictNormalize(vec.cross(basis.z, approximate_x)) orelse return null;
        basis.x = vec.cross(basis.y, basis.z);
    }
    return Mat4.fromBasis(basis);
}

fn strictPlacementOrigin(file: *const IfcFile, inst: EntityInstance, dimension: usize) ?V3 {
    const origin_id = inst.refIdAt(0) orelse return null;
    const point = file.byId(origin_id) orelse return null;
    if (!point.isType("IFCCARTESIANPOINT")) return null;
    const coords = file.cartesianPointAt(origin_id) orelse return null;
    if (coords.n != dimension) return null;
    for (coords.c[0..dimension]) |value| if (!std.math.isFinite(value)) return null;
    return coords.c;
}

// Local parents compose with linear stations. Project their original STEP
// ratios before rounding to f64, including when inspecting a cached prefix.
// Keep the permissive reader for malformed placements and representation maps.
fn localAxisTransform(file: *const IfcFile, inst: EntityInstance) ?Mat4 {
    if (inst.isType("IFCAXIS2PLACEMENT2D")) {
        if (strictPlacementOrigin(file, inst, 2)) |origin| {
            if (@import("linear_axis.zig").localReference2D(file, inst)) |x| {
                return Mat4.fromBasis(.{ .origin = origin, .x = x, .y = .{ -x[1], x[0], 0 }, .z = .{ 0, 0, 1 } });
            }
        }
    } else if (inst.isType("IFCAXIS2PLACEMENT3D") and inst.refIdAt(1) != null and inst.refIdAt(2) != null) {
        if (strictPlacementOrigin(file, inst, 3)) |origin| {
            if (@import("linear_axis.zig").placementOrientation(file, inst)) |rotation| {
                var transform = rotation;
                transform.m[3] = origin[0];
                transform.m[7] = origin[1];
                transform.m[11] = origin[2];
                return transform;
            }
        }
    }
    return relativeAxisTransform(file, inst);
}

pub fn strictPlacementDirection(file: *const IfcFile, owner: EntityInstance, index: usize, dimension: usize, default: V3) ?V3 {
    const value = owner.valueAt(index) orelse return null;
    if (value == .omitted) return default;
    const direction = file.byId(value.asRef() orelse return null) orelse return null;
    if (!direction.isType("IFCDIRECTION")) return null;
    const ratios = direction.listAt(0) orelse return null;
    if (ratios.len != dimension) return null;
    var result: V3 = .{ 0, 0, 0 };
    for (ratios, 0..) |ratio, i| result[i] = ratio.value.asReal() orelse return null;
    return strictNormalize(result);
}

fn strictNormalize(value: V3) ?V3 {
    for (value) |component| if (!std.math.isFinite(component)) return null;
    // Scaling first avoids overflow/underflow for finite, nonzero directions.
    const magnitude = @max(@abs(value[0]), @abs(value[1]), @abs(value[2]));
    if (magnitude == 0) return null;
    const scaled: V3 = .{ value[0] / magnitude, value[1] / magnitude, value[2] / magnitude };
    return vec.scale(scaled, 1 / @sqrt(vec.dot(scaled, scaled)));
}

/// Placement ref -> Mat4 (2D embedded in XY).
fn placementRefTransform(file: *const IfcFile, ref_inst: ?EntityInstance) Mat4 {
    return relativeAxisTransform(file, ref_inst orelse return Mat4.identity()) orelse Mat4.identity();
}

fn relativeAxisTransform(file: *const IfcFile, inst: EntityInstance) ?Mat4 {
    if (inst.isType("IFCAXIS2PLACEMENT3D")) {
        const b = placement3Basis(file, inst) orelse return null;
        return Mat4.fromBasis(b);
    } else if (inst.isType("IFCAXIS2PLACEMENT2D")) {
        const b2 = placement2Basis(file, inst) orelse return null;
        var b3 = defaultBasis3();
        b3.origin = .{ b2.origin[0], b2.origin[1], 0 };
        b3.x = .{ b2.x[0], b2.x[1], 0 };
        b3.y = .{ b2.y[0], b2.y[1], 0 };
        b3.z = .{ 0, 0, 1 };
        return Mat4.fromBasis(b3);
    }
    return null;
}

fn localPlacementParent(file: *const IfcFile, placement: EntityInstance) ?EntityInstance {
    const parent = file.refAt(placement, 0) orelse return null;
    return if (parent.isType("IFCLOCALPLACEMENT") or parent.isType("IFCLINEARPLACEMENT")) parent else null;
}

/// Collapsing a parent chain changes the order of matrix products. Cache
/// translations only when every partial sum in either order is exact. The
/// sum of absolute displacements bounds every partial sum, and the finest
/// binary grid among the inputs is a grid common to all of them.
const ExactTranslation = struct {
    offset: V3 = @splat(0),
    magnitude: f64 = 0,
    limit: f64 = std.math.inf(f64),

    fn append(self: *ExactTranslation, transform: Mat4) bool {
        var axes = transform;
        for ([_]usize{ 3, 7, 11 }, 0..) |at, k| {
            const value = axes.m[at];
            if (value == 0) continue;
            axes.m[at] = 0;
            const bits: u64 = @bitCast(@abs(value));
            const exponent: i32 = @intCast(bits >> 52);
            if (exponent == 0 or exponent == 2047) return false;
            // 2^52 grid steps, leaving a bit of headroom for the bound.
            const mantissa = (bits & 0xfffffffffffff) | (1 << 52);
            self.limit = @min(self.limit, std.math.scalbn(@as(f64, 1), exponent - 1023 + @ctz(mantissa)));
            self.magnitude += @abs(value);
            self.offset[k] += value;
        }
        return axes.isIdentity() and self.magnitude <= self.limit and std.math.isFinite(self.magnitude);
    }

    fn join(self: ExactTranslation, parent: ExactTranslation) ?ExactTranslation {
        const magnitude = self.magnitude + parent.magnitude;
        const limit = @min(self.limit, parent.limit);
        if (magnitude > limit or !std.math.isFinite(magnitude)) return null;
        return .{ .offset = vec.add(self.offset, parent.offset), .magnitude = magnitude, .limit = limit };
    }
};

// Axis IDs may differ even when the generated placements are identical.
// Compare all bits (including signed zeros) before reusing a rounded product.
fn sameTransform(a: *const Mat4, b: *const Mat4) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a.m), std.mem.asBytes(&b.m));
}

const PlacementPrefix = struct {
    exact: ?ExactTranslation = null,
    repeated: ?Mat4 = null,

    fn append(self: *PlacementPrefix, transform: Mat4) void {
        if (self.exact) |*sum| {
            if (!sum.append(transform)) self.exact = null;
        }
        if (self.repeated) |*first| {
            if (!sameTransform(first, &transform)) self.repeated = null;
        }
    }

    // Only revisit the validated prefix of deep chains. The composed
    // matrix cannot tell us whether individual factors rounded or cancelled.
    noinline fn inspect(file: *const IfcFile, id: u64, depth: usize) PlacementPrefix {
        var next = id;
        var prefix: PlacementPrefix = .{ .exact = .{} };
        for (0..depth) |index| {
            const placement = file.byId(next) orelse return .{};
            if (!placement.isType("IFCLOCALPLACEMENT")) return .{};
            const axis = file.refAt(placement, 1) orelse return .{};
            const transform = localAxisTransform(file, axis) orelse return .{};
            if (index == 0) prefix.repeated = transform;
            prefix.append(transform);
            if (prefix.exact == null and prefix.repeated == null) break;
            next = placement.refIdAt(0) orelse return .{};
        }
        return prefix;
    }
};

/// Consecutive fasteners, piles and other parts often share one station.
/// Cache the last relative frame and one fully validated identity ancestor
/// chain for the immutable preparation pass. Workers never wait for another
/// worker to finish a curve evaluation.
pub const LinearPlacementCache = struct {
    mutex: std.atomic.Mutex = .unlocked,
    last: ?struct { id: u64, frame: Mat4 } = null,
    identity_parent: ?u64 = null,
    // A bounded working set accommodates interleaved placement chains from
    // several workers. Single-threaded WASM needs fewer slots, avoiding two
    // 36 KiB static init templates in linear memory. Eviction only costs another walk.
    chains: [chain_count]?Entry = @splat(null),
    hints: [chain_count]std.atomic.Value(usize) = @splat(.init(0)),

    const chain_count: usize = if (@import("builtin").single_threaded) 16 else 128;
    const slot_shift: u6 = if (@import("builtin").single_threaded) 60 else 57;

    const Chain = union(enum) {
        translation: ExactTranslation,
        repeated: struct { axis: Mat4, world: Mat4 },
    };
    const Entry = struct { id: u64, chain: Chain };
    // IFC generators often allocate IDs at a fixed stride. Mix the high
    // bits into the index so the same stride does not evict every entry.
    fn slot(id: u64) usize {
        return @intCast((id *% 0x9e3779b97f4a7c15) >> slot_shift);
    }

    fn chain(self: *LinearPlacementCache, id: u64) ?Chain {
        // A stale hint can only lose a hit. Check the actual ID under
        // the lock, and avoid touching the mutex on ordinary misses.
        if (self.hints[slot(id)].load(.monotonic) != @as(usize, @truncate(id))) return null;
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock();
        const entry = self.chains[slot(id)] orelse return null;
        return if (entry.id == id) entry.chain else null;
    }

    fn rememberChain(self: *LinearPlacementCache, id: u64, value: Chain) void {
        if (!self.mutex.tryLock()) return;
        defer self.mutex.unlock();
        self.chains[slot(id)] = .{ .id = id, .chain = value };
        self.hints[slot(id)].store(@truncate(id), .monotonic);
    }

    fn joinTranslation(self: *LinearPlacementCache, id: u64, sum: ExactTranslation, tail: ExactTranslation) ?Mat4 {
        const combined = sum.join(tail) orelse return null;
        self.rememberChain(id, .{ .translation = combined });
        var world = Mat4.identity();
        for ([_]usize{ 3, 7, 11 }, combined.offset) |at, value| world.m[at] = value;
        return world;
    }

    fn extend(self: *LinearPlacementCache, placement: EntityInstance, transform: Mat4) ?Mat4 {
        const parent = self.chain(placement.refIdAt(0) orelse return null) orelse return null;
        switch (parent) {
            .translation => |tail| {
                var first: ExactTranslation = .{};
                if (!first.append(transform)) return null;
                return self.joinTranslation(placement.id, first, tail);
            },
            .repeated => |run| {
                // Every factor is the same matrix A. Extending the chain
                // is exactly one more A * result, even when A rotates or
                // successive additions have rounded.
                if (!sameTransform(&transform, &run.axis)) return null;
                const world = Mat4.mul(transform, run.world);
                self.rememberChain(placement.id, .{ .repeated = .{ .axis = run.axis, .world = world } });
                return world;
            },
        }
    }

    fn knownIdentity(self: *LinearPlacementCache, id: u64) bool {
        if (!self.mutex.tryLock()) return false;
        defer self.mutex.unlock();
        return self.identity_parent == id;
    }

    fn rememberIdentity(self: *LinearPlacementCache, id: u64) void {
        if (!self.mutex.tryLock()) return;
        defer self.mutex.unlock();
        self.identity_parent = id;
    }

    fn get(self: *LinearPlacementCache, id: u64) ?Mat4 {
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock();
        const hit = self.last orelse return null;
        return if (hit.id == id) hit.frame else null;
    }

    fn put(self: *LinearPlacementCache, id: u64, matrix: Mat4) void {
        if (!self.mutex.tryLock()) return;
        defer self.mutex.unlock();
        self.last = .{ .id = id, .frame = matrix };
    }
};

const LinearMeasure = union(enum) {
    length: f64,
    parameter: f64,
};

fn parseLinearMeasure(e: EntityInstance, index: usize) ?LinearMeasure {
    const value = e.valueAt(index) orelse return null;
    if (value != .typed_wrapper) return null;
    const wrapper = value.typed_wrapper;
    if (wrapper.inner.len != 1) return null;
    const x = wrapper.inner[0].value.asReal() orelse return null;
    if (!std.math.isFinite(x)) return null;
    if (std.ascii.eqlIgnoreCase(wrapper.name, "IFCLENGTHMEASURE")) return .{ .length = x };
    if (std.ascii.eqlIgnoreCase(wrapper.name, "IFCNONNEGATIVELENGTHMEASURE")) {
        return if (x >= 0) .{ .length = x } else null;
    }
    if (std.ascii.eqlIgnoreCase(wrapper.name, "IFCPARAMETERVALUE")) return .{ .parameter = x };
    return null;
}

pub fn parseLinearOffset(e: EntityInstance, index: usize) ?f64 {
    const value = e.valueAt(index) orelse return null;
    if (value == .omitted) return 0;
    const x = value.asReal() orelse return null;
    return if (std.math.isFinite(x)) x else null;
}

fn tangentFrame(point: V3, raw_tangent: V3) ?Mat4 {
    const x = scaledNormalize(raw_tangent) orelse return null;
    // Horizontal left-normal cross((0,0,1), x) = (-x[1], x[0], 0), matching linear_axis.zig.
    // Fall back safely when the tangent is vertical or nearly vertical (never force-unwrap).
    const y: V3 = if (scaledNormalize(.{ -x[1], x[0], 0 })) |horiz|
        horiz
    else blk: {
        const perp = vec.sub(.{ 0, 1, 0 }, vec.scale(x, x[1]));
        break :blk scaledNormalize(perp) orelse .{ 0, 1, 0 };
    };
    const z = scaledNormalize(vec.cross(x, y)) orelse return null;
    for (point ++ x ++ y ++ z) |v| if (!std.math.isFinite(v)) return null;
    return Mat4.fromBasis(.{ .origin = point, .x = x, .y = y, .z = z });
}

/// Overflow/underflow-safe normalization for tangents on arbitrarily scaled knot domains.
fn scaledNormalize(v: V3) ?V3 {
    const m = @max(@abs(v[0]), @max(@abs(v[1]), @abs(v[2])));
    if (!(m > 0) or !std.math.isFinite(m)) return null;
    const s = V3{ v[0] / m, v[1] / m, v[2] / m };
    const len = vec.length(s);
    if (!(len > 0) or !std.math.isFinite(len)) return null;
    return .{ s[0] / len, s[1] / len, s[2] / len };
}

fn gl8ArcLength(curve: @import("nurbs.zig").Curve, span: usize, a: f64, b: f64) f64 {
    const nodes = [_]f64{ 0.1834346424956498, 0.525532409916329, 0.7966664774136267, 0.9602898564975363 };
    const weights = [_]f64{ 0.362683783378362, 0.3137066458778873, 0.2223810344533745, 0.1012285362903763 };
    const mid = 0.5 * (a + b);
    const half = 0.5 * (b - a);
    var sum: f64 = 0;
    for (nodes, weights) |x, w| {
        const s0 = vec.length(curve.on(span, mid - half * x).tangent);
        const s1 = vec.length(curve.on(span, mid + half * x).tangent);
        sum += w * (s0 + s1);
    }
    return half * sum;
}

const RebasedBSpline = struct {
    curve: @import("nurbs.zig").Curve,
    u_origin: f64,
    orig_domain: [2]f64,
    p_origin: V3,
};

/// Read a B-spline curve and rebase both its knot vector (domain starting at 0)
/// and its Cartesian control points (starting at the origin). Preserves full
/// 53-bit f64 precision on both large shifted knot domains (e.g. `[1e15, 1e15+1]`)
/// and large world-coordinate translations (e.g. `1e4..1e8` m).
fn readRebasedBSplineCurve(file: *const IfcFile, alloc: std.mem.Allocator, curve_ent: EntityInstance) ?RebasedBSpline {
    const nurbs = @import("nurbs.zig");
    var curve = nurbs.Curve.read(file, alloc, curve_ent) catch return null;
    const orig_dom = curve.basis.domain();
    const u_origin = orig_dom[0];
    if (u_origin != 0.0) {
        const shifted_knots = alloc.alloc(f64, curve.basis.knots.len) catch return null;
        for (curve.basis.knots, shifted_knots) |k, *dst| {
            dst.* = k - u_origin;
            if (!std.math.isFinite(dst.*)) return null;
        }
        curve.basis = nurbs.Basis.init(curve.basis.degree, shifted_knots) catch return null;
    }
    var p_origin: V3 = .{ 0, 0, 0 };
    if (curve.cartesian) |pts| {
        if (pts.len > 0) {
            p_origin = pts[0];
            if (p_origin[0] != 0.0 or p_origin[1] != 0.0 or p_origin[2] != 0.0) {
                const shifted_pts = alloc.alloc(V3, pts.len) catch return null;
                for (pts, shifted_pts) |pt, *dst| {
                    dst.* = vec.sub(pt, p_origin);
                    for (dst.*) |c| if (!std.math.isFinite(c)) return null;
                }
                curve.cartesian = shifted_pts;
            }
        }
    }
    return .{ .curve = curve, .u_origin = u_origin, .orig_domain = orig_dom, .p_origin = p_origin };
}

/// Adaptive GL8 integration of ||C'(t)|| over [a, b] on a single knot span.
/// Enforces the exact geometric chord lower bound `len >= |P(b) - P(a)|` on
/// every sub-interval so ultra-narrow rational spikes cannot be silently skipped,
/// and fails closed (returns null) if convergence is not reached within budget.
fn integrateBSplineInterval(curve: @import("nurbs.zig").Curve, span: usize, a: f64, b: f64, scale_ref: f64, sub_budget: *usize) ?f64 {
    if (!(b > a)) return 0.0;
    const Interval = struct { a: f64, b: f64, len: f64, pa: V3, pb: V3, depth: u8 };
    var stack: [80]Interval = undefined;
    const full_len = gl8ArcLength(curve, span, a, b);
    if (!std.math.isFinite(full_len)) return null;
    const pa0 = curve.on(span, a).point;
    const pb0 = curve.on(span, b).point;
    stack[0] = .{ .a = a, .b = b, .len = full_len, .pa = pa0, .pb = pb0, .depth = 0 };
    var top: usize = 1;
    var total: f64 = 0;
    const span_chord = vec.distance(pa0, pb0);
    if (!std.math.isFinite(span_chord)) return null;
    const ref_scale = @max(scale_ref, @max(full_len, span_chord));
    while (top > 0) {
        top -= 1;
        const cur = stack[top];
        const mid = 0.5 * (cur.a + cur.b);
        const pm = curve.on(span, mid).point;
        const left_len = gl8ArcLength(curve, span, cur.a, mid);
        const right_len = gl8ArcLength(curve, span, mid, cur.b);
        if (!std.math.isFinite(left_len) or !std.math.isFinite(right_len)) return null;
        const left_chord = vec.distance(cur.pa, pm);
        const right_chord = vec.distance(pm, cur.pb);
        if (!std.math.isFinite(left_chord + right_chord)) return null;
        const broken_chord = left_chord + right_chord;
        const refined = left_len + right_len;
        const err = @abs(refined - cur.len);
        const local_scale = @max(refined, broken_chord);
        const tol = @max(1e-13 * @max(1e-12, local_scale), 1e-14 * @max(1.0, @max(ref_scale, broken_chord)));
        const max_coord = @max(
            @max(@abs(cur.pa[0]), @max(@abs(cur.pa[1]), @abs(cur.pa[2]))),
            @max(
                @max(@abs(pm[0]), @max(@abs(pm[1]), @abs(pm[2]))),
                @max(@abs(cur.pb[0]), @max(@abs(cur.pb[1]), @abs(cur.pb[2]))),
            ),
        );
        const chord_tol = tol + 64.0 * std.math.floatEps(f64) * max_coord;
        const missed_spike = (left_len + chord_tol < left_chord) or (right_len + chord_tol < right_chord) or (refined + chord_tol < broken_chord);
        if (err > tol or missed_spike) {
            if (cur.depth >= 56 or top + 2 > stack.len or sub_budget.* == 0 or mid == cur.a or mid == cur.b) {
                return null;
            }
            sub_budget.* -= 1;
            stack[top] = .{ .a = mid, .b = cur.b, .len = right_len, .pa = pm, .pb = cur.pb, .depth = cur.depth + 1 };
            stack[top + 1] = .{ .a = cur.a, .b = mid, .len = left_len, .pa = cur.pa, .pb = pm, .depth = cur.depth + 1 };
            top += 2;
            continue;
        }
        total += refined;
    }
    return total;
}

fn invertBSplineArcLength(curve: @import("nurbs.zig").Curve, span: usize, a: f64, b: f64, rem: f64) ?f64 {
    if (!(rem > 0)) return a;
    var budget: usize = 8192;
    const total = integrateBSplineInterval(curve, span, a, b, rem, &budget) orelse return null;
    if (!std.math.isFinite(total)) return null;
    const len_tol = 1e-11 * @max(total, 1e-12);
    if (rem >= total - len_tol) {
        return if (rem <= total + len_tol) b else null;
    }
    var lo = a;
    var hi = b;
    var u = a + (b - a) * (rem / total);
    const param_tol = 1e-14 * (b - a);
    for (0..64) |_| {
        var iter_budget: usize = 4096;
        const s_u = integrateBSplineInterval(curve, span, a, u, total, &iter_budget) orelse return null;
        const f = s_u - rem;
        if (!std.math.isFinite(f)) return null;
        if (@abs(f) <= len_tol) return u;
        if (f < 0) lo = u else hi = u;
        const mid = 0.5 * (lo + hi);
        if (hi - lo <= param_tol or mid == lo or mid == hi) {
            var chk_budget: usize = 4096;
            const s_mid = integrateBSplineInterval(curve, span, a, mid, total, &chk_budget) orelse return null;
            return if (std.math.isFinite(s_mid) and @abs(s_mid - rem) <= len_tol) mid else null;
        }
        const speed = vec.length(curve.on(span, u).tangent);
        const cand = if (speed > 0 and std.math.isFinite(speed)) u - f / speed else mid;
        u = if (cand > lo and cand < hi) cand else mid;
    }
    const mid = 0.5 * (lo + hi);
    var final_budget: usize = 4096;
    const s_mid = integrateBSplineInterval(curve, span, a, mid, total, &final_budget) orelse return null;
    return if (std.math.isFinite(s_mid) and @abs(s_mid - rem) <= len_tol) mid else null;
}

fn evalBSplineTangent(curve: @import("nurbs.zig").Curve, span: usize, u: f64, span_lo: f64, span_hi: f64) ?V3 {
    const sample = curve.on(span, u);
    if (scaledNormalize(sample.tangent)) |t| return t;
    // Stationary endpoint/point fallback: probe slightly inside the span.
    const width = span_hi - span_lo;
    if (!(width > 0)) return null;
    for ([_]f64{ 1e-6, 1e-4, 1e-2 }) |frac| {
        const eps = width * frac;
        const probe_u = if (u - span_lo < span_hi - u) @min(span_hi, u + eps) else @max(span_lo, u - eps);
        if (scaledNormalize(curve.on(span, probe_u).tangent)) |t| return t;
    }
    return null;
}

/// Left-sided span lookup for IFC4.3 `IfcPointByDistanceExpression`: at an
/// interior knot `u > domain[0]`, choose the preceding non-empty span so the
/// tangent agrees with `IfcLengthMeasure`; only at `u == domain[0]` choose the
/// right-sided starting span.
fn findLeftBSplineSpan(basis: @import("nurbs.zig").Basis, u: f64) usize {
    const p = basis.degree;
    const k = basis.knots;
    var lo = p;
    var hi = k.len - 1 - p;
    while (k[lo] == k[lo + 1]) lo += 1;
    while (k[hi - 1] == k[hi]) hi -= 1;
    if (u <= k[lo]) return lo;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (k[mid] < u) lo = mid else hi = mid;
    }
    while (lo > p and k[lo] == k[lo + 1]) lo -= 1;
    return lo;
}

fn bsplineArcLengthAtParam(file: *const IfcFile, curve_ent: EntityInstance, u: f64) ?f64 {
    const fallback = if (@import("builtin").target.cpu.arch == .wasm32) @import("../wasm/page_heap.zig").allocator else std.heap.page_allocator;
    var arena = std.heap.ArenaAllocator.init(fallback);
    defer arena.deinit();
    const rebased = readRebasedBSplineCurve(file, arena.allocator(), curve_ent) orelse return null;
    const curve = rebased.curve;
    const orig_dom = rebased.orig_domain;
    const tol = 1e-12 * (orig_dom[1] - orig_dom[0]);
    if (u < orig_dom[0] - tol or u > orig_dom[1] + tol) return null;
    const dom = curve.basis.domain();
    const uc = std.math.clamp(u - rebased.u_origin, dom[0], dom[1]);
    var s_acc: f64 = 0;
    var sub_budget: usize = 65536;
    var has_nonconstant = false;
    var spans = curve.basis.spans();
    while (spans.next()) |sp| {
        const span = curve.basis.find(0.5 * (sp[0] + sp[1]));
        if (curve.constantSpan(span)) continue;
        has_nonconstant = true;
        if (uc <= sp[0]) break;
        const hi = @min(sp[1], uc);
        if (hi > sp[0]) {
            const seg_len = integrateBSplineInterval(curve, span, sp[0], hi, s_acc, &sub_budget) orelse return null;
            s_acc += seg_len;
        }
        if (uc <= sp[1]) break;
    }
    if (!has_nonconstant) return null;
    return s_acc;
}

pub const LinearFrameSpan = struct {
    frame: Mat4,
    /// Smooth basis segment [seg_lo, seg_hi] containing the evaluated station.
    seg_lo: f64,
    seg_hi: f64,
    /// On a straight segment with constant axes, origin speed per station.
    /// A nested offset can change this speed even when its tangent is fixed.
    linear_speed: ?f64 = null,
};

fn linearBSplineFrameSpan(file: *const IfcFile, curve_ent: EntityInstance, measure: LinearMeasure) ?LinearFrameSpan {
    const fallback = if (@import("builtin").target.cpu.arch == .wasm32) @import("../wasm/page_heap.zig").allocator else std.heap.page_allocator;
    var arena = std.heap.ArenaAllocator.init(fallback);
    defer arena.deinit();
    const rebased = readRebasedBSplineCurve(file, arena.allocator(), curve_ent) orelse return null;
    const curve = rebased.curve;

    switch (measure) {
        .parameter => |u| {
            const orig_dom = rebased.orig_domain;
            const tol = 1e-12 * (orig_dom[1] - orig_dom[0]);
            if (u < orig_dom[0] - tol or u > orig_dom[1] + tol) return null;
            const dom = curve.basis.domain();
            const uc = std.math.clamp(u - rebased.u_origin, dom[0], dom[1]);
            const span = findLeftBSplineSpan(curve.basis, uc);
            const k = curve.basis.knots;
            const pt = vec.add(rebased.p_origin, curve.on(span, uc).point);
            const tan = evalBSplineTangent(curve, span, uc, k[span], k[span + 1]) orelse return null;
            return .{ .frame = tangentFrame(pt, tan) orelse return null, .seg_lo = 0, .seg_hi = std.math.inf(f64) };
        },
        .length => |target| {
            if (!(target >= 0) or !std.math.isFinite(target)) return null;
            const slack = 1e-10 * @max(1.0, target);
            var s_acc: f64 = 0;
            const SpanInfo = struct { span: usize, lo: f64, hi: f64, s_lo: f64, s_hi: f64 };
            var last_valid: ?SpanInfo = null;
            var sub_budget: usize = 65536;
            var spans = curve.basis.spans();
            while (spans.next()) |sp| {
                const span = curve.basis.find(0.5 * (sp[0] + sp[1]));
                if (curve.constantSpan(span)) continue;
                const span_len = integrateBSplineInterval(curve, span, sp[0], sp[1], @max(target, s_acc), &sub_budget) orelse return null;
                const s_next = s_acc + span_len;
                last_valid = .{ .span = span, .lo = sp[0], .hi = sp[1], .s_lo = s_acc, .s_hi = s_next };
                if (target == 0) {
                    const pt = vec.add(rebased.p_origin, curve.on(span, sp[0]).point);
                    const tan = evalBSplineTangent(curve, span, sp[0], sp[0], sp[1]) orelse return null;
                    return .{ .frame = tangentFrame(pt, tan) orelse return null, .seg_lo = 0, .seg_hi = span_len };
                }
                // Snap stations within length tolerance of a knot boundary onto
                // the preceding span's end (left-sided tangent per IFC4.3).
                const boundary_tol = 1e-10 * @max(1.0, @max(target, s_next));
                if (target <= s_next + boundary_tol) {
                    const u_star = if (target >= s_next - boundary_tol)
                        sp[1]
                    else
                        invertBSplineArcLength(curve, span, sp[0], sp[1], @max(0.0, target - s_acc)) orelse return null;
                    const pt = vec.add(rebased.p_origin, curve.on(span, u_star).point);
                    const tan = evalBSplineTangent(curve, span, u_star, sp[0], sp[1]) orelse return null;
                    return .{ .frame = tangentFrame(pt, tan) orelse return null, .seg_lo = s_acc, .seg_hi = s_next };
                }
                s_acc = s_next;
            }
            const last = last_valid orelse return null;
            if (target <= s_acc + slack) {
                const pt = vec.add(rebased.p_origin, curve.on(last.span, last.hi).point);
                const tan = evalBSplineTangent(curve, last.span, last.hi, last.lo, last.hi) orelse return null;
                return .{ .frame = tangentFrame(pt, tan) orelse return null, .seg_lo = last.s_lo, .seg_hi = last.s_hi };
            }
            return null;
        },
    }
}

/// Single-pass O(N) decode of `IfcCartesianPointList2D` / `IfcCartesianPointList3D`.
fn decodePointListLinear(file: *const IfcFile, alloc: std.mem.Allocator, points: EntityInstance, max_points: usize) ?[]V3 {
    const dim: usize = if (points.isType("IFCCARTESIANPOINTLIST3D")) 3 else if (points.isType("IFCCARTESIANPOINTLIST2D")) 2 else return null;
    if (file.cursorById(points.id)) |cursor| {
        const list = cursor.attribute(0) orelse return null;
        if (list.kind != .list) return null;
        const lazy_val = @import("../parser/lazy_value.zig");
        var out: std.ArrayListUnmanaged(V3) = .empty;
        var rows = lazy_val.ElementIterator.init(list.inner);
        while (rows.nextChecked() catch return null) |row_raw| {
            if (out.items.len >= max_points) return null;
            const row = lazy_val.scan(row_raw) orelse return null;
            if (row.kind != .list) return null;
            var p: V3 = .{ 0, 0, 0 };
            var cols = lazy_val.ElementIterator.init(row.inner);
            var axis: usize = 0;
            while (cols.nextChecked() catch return null) |col_raw| : (axis += 1) {
                if (axis >= dim) return null;
                const c = lazy_val.scan(col_raw) orelse return null;
                p[axis] = switch (c.kind) {
                    .integer => @floatFromInt(c.integer),
                    .real => c.real,
                    else => return null,
                };
                if (!std.math.isFinite(p[axis])) return null;
            }
            if (axis != dim) return null;
            out.append(alloc, p) catch return null;
        }
        return out.items;
    }
    const list = points.listAt(0) orelse return null;
    if (list.len > max_points) return null;
    const out = alloc.alloc(V3, list.len) catch return null;
    for (list, out) |entry, *p| {
        const row = switch (entry.value) {
            .list => |l| l,
            else => return null,
        };
        if (row.len != dim) return null;
        p.* = .{ 0, 0, 0 };
        for (0..dim) |axis| {
            p.*[axis] = row[axis].value.asReal() orelse return null;
            if (!std.math.isFinite(p.*[axis])) return null;
        }
    }
    return out;
}

const SegmentEval = union(enum) {
    hit: struct { frame: Mat4, len: f64 },
    advance: struct { len: f64, end_frame: Mat4 },
};

fn evalLinearLineSegment(a: V3, b: V3, d: f64) ?SegmentEval {
    const delta = vec.sub(b, a);
    const span = vec.length(delta);
    if (!(span > 0) or !std.math.isFinite(span)) return null;
    const snap = 1e-12 * @max(1.0, span);
    if (d <= span + snap) {
        const dc = @min(d, span);
        const p = if (dc <= 0) a else if (span - dc <= 1e-15 * span) b else vec.add(a, vec.scale(delta, dc / span));
        return .{ .hit = .{ .frame = tangentFrame(p, delta) orelse return null, .len = span } };
    }
    return .{ .advance = .{ .len = span, .end_frame = tangentFrame(b, delta) orelse return null } };
}

/// Cancellation-free 3-point circular arc evaluation anchored at `p0` via the
/// inscribed-angle and tangent-chord theorems. Maintains full `f64` precision
/// even for near-collinear arcs with huge radii (e.g. R > 1e14 m).
fn evalLinearArcSegment(p0: V3, pm: V3, p1: V3, d: f64) ?SegmentEval {
    const e1 = vec.sub(pm, p0);
    const e2 = vec.sub(p1, pm);
    const chord = vec.sub(p1, p0);
    const len1 = vec.length(e1);
    const len2 = vec.length(e2);
    const len_c = vec.length(chord);
    if (!(len1 > 0 and len2 > 0) or !std.math.isFinite(len1 + len2 + len_c)) return null;
    const cross_12 = vec.cross(e1, e2);
    const area2 = vec.length(cross_12);
    if (!std.math.isFinite(area2)) return null;
    // Exact collinearity: valid only when pm lies strictly between p0 and p1.
    if (area2 == 0) {
        if (!(len_c > 0 and vec.dot(e1, e2) > 0)) return null;
        return evalLinearLineSegment(p0, p1, d);
    }
    // Inscribed-angle theorem: exterior turning angle at pm is alpha, so the
    // central sweep angle from p0 through pm to p1 is strictly 2 * alpha.
    const alpha = std.math.atan2(area2, vec.dot(e1, e2));
    const span = 2.0 * alpha;
    if (!(span > 0 and span < std.math.tau) or !std.math.isFinite(span)) return null;
    // Exact circumradius: R = |e1| * |e2| * |chord| / (2 * |e1 x e2|).
    const r = (len1 * len2 * len_c) / (2.0 * area2);
    if (!(r > 0) or !std.math.isFinite(r)) {
        if (!(len_c > 0 and vec.dot(e1, e2) > 0)) return null;
        return evalLinearLineSegment(p0, p1, d);
    }
    const arc_len = r * span;
    if (!(arc_len > 0) or !std.math.isFinite(arc_len)) return null;

    // Local orthonormal frame (u_hat along p0->pm, v_hat toward the arc interior).
    const n_hat = vec.scale(cross_12, 1.0 / area2);
    const u_hat = vec.scale(e1, 1.0 / len1);
    const v_hat = vec.cross(n_hat, u_hat);
    // Tangent-chord theorem: inscribed angle gamma = angle(p0, p1, pm) equals
    // the angle from start tangent t0 to chord u_hat (so t0 is rotated -gamma from u_hat).
    const gamma = std.math.atan2(area2, vec.dot(chord, e2));
    const cg = @cos(gamma);
    const sg = @sin(gamma);
    const t0 = vec.sub(vec.scale(u_hat, cg), vec.scale(v_hat, sg));
    const n0 = vec.add(vec.scale(u_hat, sg), vec.scale(v_hat, cg));

    const snap = 1e-12 * @max(1.0, arc_len);
    if (d <= arc_len + snap) {
        const dc = @min(d, arc_len);
        const phi = dc / r;
        const pt = if (dc <= 0)
            p0
        else if (arc_len - dc <= 1e-15 * arc_len)
            p1
        else blk: {
            // Displacement from p0: R*sin(phi)*t0 + 2*R*sin^2(phi/2)*n0.
            // Uses sinc for tiny phi so R*sin(d/R) -> d with zero cancellation.
            const sin_half = @sin(0.5 * phi);
            const along = if (@abs(phi) < 1e-6) dc * (1.0 - phi * phi / 6.0) else r * @sin(phi);
            const inward = 2.0 * r * sin_half * sin_half;
            break :blk vec.add(p0, vec.add(vec.scale(t0, along), vec.scale(n0, inward)));
        };
        const tan = vec.add(vec.scale(t0, @cos(phi)), vec.scale(n0, @sin(phi)));
        return .{ .hit = .{ .frame = tangentFrame(pt, tan) orelse return null, .len = arc_len } };
    }
    const end_tan = vec.add(vec.scale(t0, @cos(span)), vec.scale(n0, @sin(span)));
    return .{ .advance = .{ .len = arc_len, .end_frame = tangentFrame(p1, end_tan) orelse return null } };
}

fn linearIndexedPolyCurveFrameSpan(file: *const IfcFile, curve: EntityInstance, measure: LinearMeasure) ?LinearFrameSpan {
    const target = switch (measure) {
        .length => |l| l,
        .parameter => return null,
    };
    if (!(target >= 0) or !std.math.isFinite(target)) return null;
    const points_ent = file.refAt(curve, 0) orelse return null;
    const max_linear_segments = 65536;
    const max_points = max_linear_segments + 1;
    const fallback = if (@import("builtin").target.cpu.arch == .wasm32) @import("../wasm/page_heap.zig").allocator else std.heap.page_allocator;
    var arena = std.heap.ArenaAllocator.init(fallback);
    defer arena.deinit();
    const points = decodePointListLinear(file, arena.allocator(), points_ent, max_points) orelse return null;
    if (points.len < 2) return null;

    const slack = 1e-11 * @max(1.0, target);
    var d = target;
    var s_acc: f64 = 0;
    var last_span: ?LinearFrameSpan = null;

    const segments_val = curve.valueAt(1) orelse return null;
    if (segments_val == .omitted) {
        if (points.len - 1 > max_linear_segments) return null;
        var prev = points[0];
        for (points[1..]) |cur| {
            switch (evalLinearLineSegment(prev, cur, d) orelse return null) {
                .hit => |h| return .{ .frame = h.frame, .seg_lo = s_acc, .seg_hi = s_acc + h.len },
                .advance => |adv| {
                    d -= adv.len;
                    last_span = .{ .frame = adv.end_frame, .seg_lo = s_acc, .seg_hi = s_acc + adv.len };
                    s_acc += adv.len;
                },
            }
            prev = cur;
        }
    } else {
        const segs = switch (segments_val) {
            .list => |l| l,
            else => return null,
        };
        if (consecutiveSegments(segs) == null) return null;
        // Validate ALL segment indices and segment count up front before any early hit return.
        var total_segs: usize = 0;
        for (segs) |seg| {
            const wrapper = seg.value.typed_wrapper;
            const idxs = wrapper.inner[0].value.asList().?;
            for (idxs) |idx_arg| {
                const one_based = positiveStepIndex(idx_arg) orelse return null;
                if (one_based > points.len) return null;
            }
            const seg_n = if (std.ascii.eqlIgnoreCase(wrapper.name, "IFCLINEINDEX")) idxs.len - 1 else 1;
            total_segs += seg_n;
            if (total_segs > max_linear_segments) return null;
        }
        for (segs) |seg| {
            const wrapper = seg.value.typed_wrapper;
            const idxs = wrapper.inner[0].value.asList().?;
            if (std.ascii.eqlIgnoreCase(wrapper.name, "IFCLINEINDEX")) {
                var prev = points[positiveStepIndex(idxs[0]).? - 1];
                for (idxs[1..]) |idx_arg| {
                    const cur = points[positiveStepIndex(idx_arg).? - 1];
                    switch (evalLinearLineSegment(prev, cur, d) orelse return null) {
                        .hit => |h| return .{ .frame = h.frame, .seg_lo = s_acc, .seg_hi = s_acc + h.len },
                        .advance => |adv| {
                            d -= adv.len;
                            last_span = .{ .frame = adv.end_frame, .seg_lo = s_acc, .seg_hi = s_acc + adv.len };
                            s_acc += adv.len;
                        },
                    }
                    prev = cur;
                }
            } else {
                const p0 = points[positiveStepIndex(idxs[0]).? - 1];
                const pm = points[positiveStepIndex(idxs[1]).? - 1];
                const p1 = points[positiveStepIndex(idxs[2]).? - 1];
                switch (evalLinearArcSegment(p0, pm, p1, d) orelse return null) {
                    .hit => |h| return .{ .frame = h.frame, .seg_lo = s_acc, .seg_hi = s_acc + h.len },
                    .advance => |adv| {
                        d -= adv.len;
                        last_span = .{ .frame = adv.end_frame, .seg_lo = s_acc, .seg_hi = s_acc + adv.len };
                        s_acc += adv.len;
                    },
                }
            }
        }
    }
    if (d <= slack) return last_span;
    return null;
}

/// Evaluate a polyline or alignment curve via `linear_axis.zig` and compute
/// the smooth basis segment interval `[seg_lo, seg_hi]` containing `station`
/// so offset-curve differentiation never crosses a basis corner or join.
fn linearAxisCurveFrameSpan(file: *const IfcFile, curve: EntityInstance, station: f64, source: ?*const EntityInstance) ?LinearFrameSpan {
    const linear_axis = @import("linear_axis.zig");
    if (curve.isType("IFCPOLYLINE")) {
        const distance = linear_axis.polylineDistance(file, source, station);
        return linear_axis.polylineFrameSpan(file, curve, distance, @splat(0));
    }
    const frame = linear_axis.curveFrame(file, curve, station) orelse return null;
    const slack = 1e-11 * @max(1.0, station);
    var lo: f64 = 0;
    var hi: f64 = std.math.inf(f64);
    const rolled = curve.isType("IFCSEGMENTEDREFERENCECURVE");
    const grade = if (rolled) file.refAt(curve, 2) orelse return null else curve;
    const gradient = grade.isType("IFCGRADIENTCURVE");
    const base = if (gradient) file.refAt(grade, 2) orelse return null else grade;
    if (base.isType("IFCCOMPOSITECURVE")) {
        if (base.listAt(0)) |refs| {
            var s_acc: f64 = 0;
            for (refs) |ref| {
                const seg = file.byId(ref.value.asRef() orelse break) orelse break;
                const span_len = @abs(linear_axis.length(seg, 3) orelse break);
                if (station <= s_acc + span_len + slack) {
                    lo = @max(lo, s_acc);
                    hi = @min(hi, s_acc + span_len);
                    break;
                }
                s_acc += span_len;
            }
        }
    }
    inline for (.{ .{ gradient, grade }, .{ rolled, curve } }) |pair| {
        if (pair[0]) {
            if (pair[1].listAt(0)) |refs| {
                var prev_s: ?f64 = null;
                for (refs) |ref| {
                    const seg = file.byId(ref.value.asRef() orelse break) orelse break;
                    const ax = file.refAt(seg, 1) orelse break;
                    const m = strictAxisPlacementTransform(file, ax.id) orelse break;
                    const s_k = m.m[3];
                    if (s_k > station) {
                        hi = @min(hi, s_k);
                        break;
                    }
                    prev_s = s_k;
                }
                if (prev_s) |ps| lo = @max(lo, ps);
            }
        }
    }
    return .{ .frame = frame, .seg_lo = lo, .seg_hi = hi };
}

const OffsetPiece = struct {
    /// Offset vector in basis frame `.{ long, lat, vert }` at `s_ref`.
    s_ref: f64,
    o_ref: V3,
    /// Linear slope d(long, lat, vert)/ds on the active segment.
    slope: V3,
    seg_lo: f64,
    seg_hi: f64,
    right_sided: bool,

    fn at(self: OffsetPiece, s: f64) V3 {
        return vec.add(self.o_ref, vec.scale(self.slope, s - self.s_ref));
    }
};

fn resolveOffsetEntryStation(file: *const IfcFile, basis: EntityInstance, e: EntityInstance) ?f64 {
    return switch (parseLinearMeasure(e, 0) orelse return null) {
        .length => |l| l,
        .parameter => |u| if (basis.isType("IFCBSPLINECURVEWITHKNOTS") or basis.isType("IFCRATIONALBSPLINECURVEWITHKNOTS"))
            bsplineArcLengthAtParam(file, basis, u)
        else
            null,
    };
}

fn resolveOffsetPiece(file: *const IfcFile, basis: EntityInstance, vals: []const entity_mod.Argument, station: f64) ?OffsetPiece {
    const Entry = struct { s: f64, o: V3 };
    var prev: ?Entry = null;
    var first: ?Entry = null;
    var last: ?Entry = null;
    // Active interval:
    // - When station == 0 (start of curve), use right-sided interval [s_k, s_{k+1}] with s_k <= 0 < s_{k+1}.
    // - When station > 0, use left-sided interval [s_k, s_{k+1}] with s_k < station <= s_{k+1}.
    var active_a: ?Entry = null;
    var active_b: ?Entry = null;
    for (vals) |arg| {
        const e = file.byId(arg.value.asRef() orelse return null) orelse return null;
        if (!e.isType("IFCPOINTBYDISTANCEEXPRESSION")) return null;
        if (e.valueAt(4)) |basis_val| {
            if (basis_val != .omitted) {
                if ((basis_val.asRef() orelse return null) != basis.id) return null;
            }
        }
        const cur = Entry{
            .s = resolveOffsetEntryStation(file, basis, e) orelse return null,
            .o = .{
                parseLinearOffset(e, 3) orelse return null, // longitudinal -> X
                parseLinearOffset(e, 1) orelse return null, // lateral -> Y
                parseLinearOffset(e, 2) orelse return null, // vertical -> Z
            },
        };
        if (prev) |p| {
            if (cur.s < p.s) return null;
            // Reject duplicate offset stations with conflicting offsets cleanly.
            if (cur.s - p.s <= 1e-12 * @max(1.0, @abs(p.s))) {
                const o_tol = 1e-9 * @max(1.0, @max(vec.length(cur.o), vec.length(p.o)));
                if (vec.distance(cur.o, p.o) > o_tol) return null;
                continue;
            }
            if (station == 0) {
                if (active_b == null and p.s <= 0 and cur.s > 0) {
                    active_a = p;
                    active_b = cur;
                }
            } else {
                if (p.s < station and station <= cur.s) {
                    active_a = p;
                    active_b = cur;
                }
            }
        }
        if (first == null) first = cur;
        last = cur;
        prev = cur;
    }
    const f = first orelse return null;
    const l = last.?;
    if (active_a != null and active_b != null) {
        const a = active_a.?;
        const b = active_b.?;
        const ds = b.s - a.s;
        const slope = vec.scale(vec.sub(b.o, a.o), 1.0 / ds);
        const o_at = vec.add(a.o, vec.scale(slope, station - a.s));
        return .{
            .s_ref = station,
            .o_ref = o_at,
            .slope = slope,
            .seg_lo = a.s,
            .seg_hi = b.s,
            .right_sided = station == 0,
        };
    }
    if (station == 0) {
        if (0 < f.s) {
            return .{ .s_ref = 0, .o_ref = f.o, .slope = .{ 0, 0, 0 }, .seg_lo = 0, .seg_hi = f.s, .right_sided = true };
        }
        return .{ .s_ref = 0, .o_ref = l.o, .slope = .{ 0, 0, 0 }, .seg_lo = l.s, .seg_hi = std.math.inf(f64), .right_sided = true };
    }
    if (station <= f.s) {
        return .{ .s_ref = station, .o_ref = f.o, .slope = .{ 0, 0, 0 }, .seg_lo = 0, .seg_hi = f.s, .right_sided = false };
    }
    return .{ .s_ref = station, .o_ref = l.o, .slope = .{ 0, 0, 0 }, .seg_lo = l.s, .seg_hi = std.math.inf(f64), .right_sided = false };
}

fn sameFrameRotation(a: Mat4, b: Mat4, tol: f64) bool {
    inline for (0..3) |r| {
        inline for (0..3) |c| {
            if (@abs(a.m[4 * r + c] - b.m[4 * r + c]) > tol) return false;
        }
    }
    return true;
}

fn linearOffsetCurveFrameSpan(file: *const IfcFile, curve: EntityInstance, measure: LinearMeasure, ancestors: *[8]u64, depth: usize, source: ?*const EntityInstance) ?LinearFrameSpan {
    const basis = file.refAt(curve, 0) orelse return null;
    const station = switch (measure) {
        .length => |l| l,
        .parameter => |u| if (basis.isType("IFCBSPLINECURVEWITHKNOTS") or basis.isType("IFCRATIONALBSPLINECURVEWITHKNOTS"))
            (bsplineArcLengthAtParam(file, basis, u) orelse return null)
        else
            return null,
    };
    if (!(station >= 0) or !std.math.isFinite(station)) return null;
    const vals = curve.listAt(1) orelse return null;
    if (vals.len == 0 or vals.len > 65536) return null;
    const piece = resolveOffsetPiece(file, basis, vals, station) orelse return null;
    const base_span = linearCurveFrameSpan(file, basis, .{ .length = station }, ancestors, depth + 1, source) orelse return null;
    const base = base_span.frame;
    const p = base.transformPoint(piece.o_ref);
    for (p) |c| if (!std.math.isFinite(c)) return null;

    // Intersect the active offset-table segment and the smooth basis-curve
    // segment so differentiation never crosses a basis corner or knot join.
    const smooth_lo = @max(piece.seg_lo, base_span.seg_lo);
    const smooth_hi = @min(piece.seg_hi, base_span.seg_hi);

    // Zero offset and zero slope coincides identically with the basis curve.
    if (piece.o_ref[0] == 0 and piece.o_ref[1] == 0 and piece.o_ref[2] == 0 and
        piece.slope[0] == 0 and piece.slope[1] == 0 and piece.slope[2] == 0)
    {
        return .{ .frame = base, .seg_lo = smooth_lo, .seg_hi = smooth_hi, .linear_speed = base_span.linear_speed };
    }

    // On a polyline segment the moving axes are constant. Differentiate
    // the affine offset directly, even at a snapped station where a finite
    // difference could sample the other tangent or two identical points.
    if (base_span.linear_speed) |speed| {
        var velocity = piece.slope;
        velocity[0] += speed;
        const next_speed = vec.length(velocity);
        const min_speed = @max(1e-7, 1e-9 * (speed + vec.length(piece.slope)));
        if (!(next_speed > min_speed) or !std.math.isFinite(next_speed)) return null;
        const frame = tangentFrame(p, base.transformVec(velocity)) orelse return null;
        return .{ .frame = frame, .seg_lo = smooth_lo, .seg_hi = smooth_hi, .linear_speed = next_speed };
    }

    const avail_left = @max(0.0, station - smooth_lo);
    const avail_right = if (std.math.isFinite(smooth_hi)) @max(0.0, smooth_hi - station) else @max(1.0, station);
    const eps_bound = 1e-14 * @max(1.0, station);
    const step_right = if (piece.right_sided)
        true
    else if (avail_right <= eps_bound)
        false
    else if (avail_left <= eps_bound)
        true
    else
        (avail_left < 1e-4 * @max(1.0, station) and avail_right > avail_left);

    const avail = if (step_right) avail_right else avail_left;
    const sign: f64 = if (step_right) 1.0 else -1.0;
    var h = @min(1e-4 * @max(1.0, station), 0.1 * avail);
    if (!(h > 0) or !std.math.isFinite(h)) h = 0;

    // Check if the basis curve has constant orientation and linear velocity on
    // the active smooth segment (straight line, straight B-spline, or nested
    // straight offset). Measuring over a macroscopic step avoids amplifying
    // arc-length inversion residuals while preserving true basis speed (e.g.
    // speed != 1 on nested straight offsets). Curved bases always use BDF2.
    const step_macro = @min(1.0, 0.5 * avail);
    if (step_macro > 1e-12 * @max(1.0, station)) {
        const s_mid = station + sign * 0.5 * step_macro;
        const s_far = station + sign * step_macro;
        if (s_mid >= smooth_lo and s_mid <= smooth_hi and s_mid >= 0 and
            s_far >= smooth_lo and s_far <= smooth_hi and s_far >= 0)
        {
            if (linearCurveFrameSpan(file, basis, .{ .length = s_mid }, ancestors, depth + 1, null)) |sp_mid| {
                if (linearCurveFrameSpan(file, basis, .{ .length = s_far }, ancestors, depth + 1, null)) |sp_far| {
                    if (sameFrameRotation(base, sp_mid.frame, 1e-11) and sameFrameRotation(base, sp_far.frame, 1e-11)) {
                        const b0 = base.transformPoint(.{ 0, 0, 0 });
                        const bm = sp_mid.frame.transformPoint(.{ 0, 0, 0 });
                        const bf = sp_far.frame.transformPoint(.{ 0, 0, 0 });
                        const v_mid = vec.scale(vec.sub(bm, b0), sign / (0.5 * step_macro));
                        const v_far = vec.scale(vec.sub(bf, b0), sign / step_macro);
                        const v_scale = @max(1.0, vec.length(v_far));
                        if (vec.distance(v_mid, v_far) <= 1e-7 * v_scale) {
                            const dp_ds = vec.add(v_far, base.transformVec(piece.slope));
                            const slope_scale = v_scale + vec.length(piece.slope);
                            const inv_noise = 1e-10 * @max(1.0, station) / step_macro;
                            const min_speed = @max(1e-7, 1e-9 * slope_scale + inv_noise);
                            if (!(vec.length(dp_ds) > min_speed)) return null;
                            const frame = tangentFrame(p, dp_ds) orelse return null;
                            return .{ .frame = frame, .seg_lo = smooth_lo, .seg_hi = smooth_hi };
                        }
                    }
                }
            }
        }
    }

    var dp_ds_opt: ?V3 = null;
    var used_h: f64 = h;
    if (h > 0) {
        for (0..6) |_| {
            const s1 = station + sign * h;
            const s2 = station + sign * 2.0 * h;
            const in_bounds_1 = s1 >= smooth_lo and s1 <= smooth_hi and s1 >= 0;
            const in_bounds_2 = s2 >= smooth_lo and s2 <= smooth_hi and s2 >= 0;
            if (in_bounds_1) {
                if (linearCurveFrameSpan(file, basis, .{ .length = s1 }, ancestors, depth + 1, null)) |sp1| {
                    const p1 = sp1.frame.transformPoint(piece.at(s1));
                    if (in_bounds_2) {
                        if (linearCurveFrameSpan(file, basis, .{ .length = s2 }, ancestors, depth + 1, null)) |sp2| {
                            const p2 = sp2.frame.transformPoint(piece.at(s2));
                            // BDF2: sign * (-3*p + 4*p1 - p2) / (2*h)
                            const raw = vec.add(vec.scale(p, -3.0), vec.sub(vec.scale(p1, 4.0), p2));
                            dp_ds_opt = vec.scale(raw, sign / (2.0 * h));
                            used_h = h;
                            break;
                        }
                    }
                    dp_ds_opt = vec.scale(vec.sub(p1, p), sign / h);
                    used_h = h;
                    break;
                }
            }
            h *= 0.25;
            if (!(h > 1e-12 * @max(1.0, station))) break;
        }
    }
    const coord_scale = @max(1.0, @max(@abs(p[0]), @max(@abs(p[1]), @abs(p[2]))));
    const slope_scale = 1.0 + vec.length(piece.slope);
    const inv_noise = if (used_h > 0) 1e-10 * @max(1.0, station) / used_h else 0.0;
    const min_speed = @max(1e-6, 1e-9 * slope_scale + inv_noise + (if (used_h > 0) 1e-11 * coord_scale / used_h else 0.0));
    const dp_ds = dp_ds_opt orelse base.transformVec(.{ 1.0 + piece.slope[0], piece.slope[1], piece.slope[2] });
    // Fail closed on collapsed / stationary offset curves instead of normalizing roundoff noise.
    if (!(vec.length(dp_ds) > min_speed)) return null;
    const frame = tangentFrame(p, dp_ds) orelse return null;
    return .{ .frame = frame, .seg_lo = smooth_lo, .seg_hi = smooth_hi };
}

fn linearCurveFrameSpan(file: *const IfcFile, curve: EntityInstance, measure: LinearMeasure, ancestors: *[8]u64, depth: usize, source: ?*const EntityInstance) ?LinearFrameSpan {
    if (depth >= ancestors.len) return null;
    for (ancestors[0..depth]) |id| if (id == curve.id) return null;
    ancestors[depth] = curve.id;
    if (curve.isType("IFCOFFSETCURVEBYDISTANCES")) {
        return linearOffsetCurveFrameSpan(file, curve, measure, ancestors, depth, source);
    }
    if (curve.isType("IFCBSPLINECURVEWITHKNOTS") or curve.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
        return linearBSplineFrameSpan(file, curve, measure);
    }
    if (curve.isType("IFCINDEXEDPOLYCURVE")) {
        return linearIndexedPolyCurveFrameSpan(file, curve, measure);
    }
    return switch (measure) {
        .length => |l| linearAxisCurveFrameSpan(file, curve, l, source),
        .parameter => null,
    };
}

fn linearPointFrame(file: *const IfcFile, expr: EntityInstance) ?Mat4 {
    if (!expr.isType("IFCPOINTBYDISTANCEEXPRESSION")) return null;
    const measure = parseLinearMeasure(expr, 0) orelse return null;
    const curve = file.refAt(expr, 4) orelse return null;
    const off_lat = parseLinearOffset(expr, 1) orelse return null;
    const off_vert = parseLinearOffset(expr, 2) orelse return null;
    const off_long = parseLinearOffset(expr, 3) orelse return null;
    // Apply offsets before rounding a survey-scale station to Mat4.
    if (measure == .length and curve.isType("IFCPOLYLINE"))
        return @import("linear_axis.zig").polylineFrame(file, curve, expr, measure.length, .{ off_long, off_lat, off_vert });
    var ancestors: [8]u64 = undefined;
    var frame = (linearCurveFrameSpan(file, curve, measure, &ancestors, 0, &expr) orelse return null).frame;
    const p = frame.transformPoint(.{ off_long, off_lat, off_vert });
    for (p, 0..) |x, i| {
        if (!std.math.isFinite(x)) return null;
        frame.m[4 * i + 3] = x;
    }
    return frame;
}

noinline fn linearRelative(file: *const IfcFile, placement: EntityInstance, cache: ?*LinearPlacementCache) ?Mat4 {
    if (cache) |c| if (c.get(placement.id)) |hit| return hit;
    const position = file.refAt(placement, 1) orelse return null;
    if (!position.isType("IFCAXIS2PLACEMENTLINEAR")) return null;
    const point = file.refAt(position, 0) orelse return null;
    if (!point.isType("IFCPOINTBYDISTANCEEXPRESSION")) return null;
    const axis = position.valueAt(1) orelse return null;
    const reference = position.valueAt(2) orelse return null;
    const frame = if (linearPointFrame(file, point)) |station| oriented: {
        // Axis and RefDirection are relative to the moving curve frame.
        if (axis == .omitted and reference == .omitted) break :oriented station;
        const rotation = @import("linear_axis.zig").placementOrientation(file, position) orelse return null;
        break :oriented Mat4.mul(station, rotation);
    } else fallback: {
        // IFC4.3 permits an explicit CartesianPosition when the application
        // cannot evaluate the referenced alignment.
        const cartesian = file.refAt(placement, 2) orelse return null;
        if (!cartesian.isType("IFCAXIS2PLACEMENT3D")) return null;
        break :fallback strictAxisPlacementTransform(file, cartesian.id) orelse return null;
    };
    for (frame.m) |v| if (!std.math.isFinite(v)) return null;
    if (!frame.isRigid()) return null;
    if (cache) |c| c.put(placement.id, frame);
    return frame;
}

fn relativePlacement(file: *const IfcFile, placement: EntityInstance) Mat4 {
    if (placement.isType("IFCLINEARPLACEMENT")) return linearRelative(file, placement, null) orelse Mat4.identity();
    return localAxisTransform(file, file.refAt(placement, 1) orelse return Mat4.identity()) orelse Mat4.identity();
}

/// Brent's cycle detector observes the same parent walk used for composition.
/// Unlike a separate tortoise/hare pass, it needs no additional IFC lookups.
const PlacementCycleGuard = struct {
    checkpoint: u64,
    power: usize = 1,
    span: usize = 0,

    fn repeated(self: *PlacementCycleGuard, id: u64) bool {
        self.span += 1;
        if (id == self.checkpoint) return true;
        if (self.span == self.power) {
            self.checkpoint = id;
            self.power *|= 2;
            self.span = 0;
        }
        return false;
    }
};

fn composeLocalPlacement(file: *const IfcFile, start: EntityInstance) PlacementError!Mat4 {
    // Validation can retain duplicate IDs: the supplied start row need not
    // be the canonical byId row. All parent lookups resolve canonical rows.
    const relative_start = relativePlacement(file, start);
    var result = Mat4.mul(relative_start, Mat4.identity());
    var current = localPlacementParent(file, start);
    var cycle: PlacementCycleGuard = .{ .checkpoint = (current orelse return result).id };
    while (current) |placement| {
        const relative = relativePlacement(file, placement);
        result = Mat4.mul(relative, result);
        current = localPlacementParent(file, placement);
        if (current) |parent| if (cycle.repeated(parent.id)) return error.LocalPlacementCycle;
    }
    return result;
}

/// IfcLocalPlacement chain -> world Mat4 without recursive stack growth.
fn localPlacementTransform(file: *const IfcFile, placement: EntityInstance) Mat4 {
    return composeLocalPlacement(file, placement) catch Mat4.identity();
}

pub fn productPlacementTransform(file: *const IfcFile, product: EntityInstance) Mat4 {
    const op_id = switch (file.productPlacementAttr(product)) {
        .ref_ => |id| id,
        else => return Mat4.identity(),
    };
    const op = file.byId(op_id) orelse return Mat4.identity();
    if (op.isType("IFCLOCALPLACEMENT") or op.isType("IFCLINEARPLACEMENT")) return localPlacementTransform(file, op);
    return placementRefTransform(file, op);
}

fn inspectPlacementAttribute(file: *const IfcFile, owner: EntityInstance, index: usize, issues: ?*diagnostics.Issues) void {
    const observed = issues orelse return;
    const value = owner.valueAt(index) orelse return;
    if (value == .omitted) return;
    const id = value.asRef() orelse {
        observed.addDetail(.invalid_placement, .non_reference_member, owner.id);
        return;
    };
    const placement = file.byId(id) orelse {
        observed.addDetail(.invalid_placement, .missing_reference, id);
        return;
    };
    if (!placement.isType("IFCAXIS2PLACEMENT3D") and !placement.isType("IFCAXIS2PLACEMENT2D")) {
        observed.addDetail(.unsupported_placement, .unsupported_type, id);
        return;
    }
    if (strictAxisPlacementTransform(file, id) == null) observed.addDetail(.invalid_placement, .invalid_placement, id);
}

/// Resolve and diagnose the same placement chain in one composition pass.
/// An omitted ObjectPlacement is identity; an invalid supplied placement is not.
pub fn productPlacementReported(file: *const IfcFile, product: EntityInstance, issues: *diagnostics.Issues) Mat4 {
    return productPlacementCached(file, product, issues, null) orelse Mat4.identity();
}

pub fn productPlacementCached(file: *const IfcFile, product: EntityInstance, issues: *diagnostics.Issues, cache: ?*LinearPlacementCache) ?Mat4 {
    const id = switch (file.productPlacementAttr(product)) {
        .ref_ => |ref_id| ref_id,
        .omitted => return Mat4.identity(),
        .invalid => {
            issues.addDetail(.invalid_placement, .invalid_placement, product.id);
            return Mat4.identity();
        },
    };
    var current = file.byId(id) orelse {
        issues.addDetail(.missing_reference, .missing_reference, id);
        issues.addDetail(.invalid_placement, .invalid_placement, id);
        return Mat4.identity();
    };
    var cycle: PlacementCycleGuard = .{ .checkpoint = current.id };
    const previous_issues = issues.*;
    var result = Mat4.identity();
    var identity_parent: ?u64 = null;
    var prefix: PlacementPrefix = .{};
    var depth: usize = 0;
    while (true) : (depth += 1) {
        if (depth == 8 and cache != null and issues.bits == 0) {
            prefix = PlacementPrefix.inspect(file, id, depth);
        }
        if (current.isType("IFCLOCALPLACEMENT")) {
            const relative = file.refAt(current, 1);
            inspectPlacementAttribute(file, current, 1, issues);
            const transform = if (relative) |position| localAxisTransform(file, position) orelse invalid: {
                if (position.isType("IFCAXIS2PLACEMENT3D") or position.isType("IFCAXIS2PLACEMENT2D")) {
                    issues.addDetail(.invalid_placement, .invalid_placement, position.id);
                } else issues.addDetail(.unsupported_placement, .unsupported_type, position.id);
                break :invalid Mat4.identity();
            } else invalid: {
                issues.addDetail(.invalid_placement, .invalid_placement, current.id);
                break :invalid Mat4.identity();
            };
            if (identity_parent != null and !transform.isIdentity()) identity_parent = null;
            if (depth >= 8) {
                if (issues.bits == 0) prefix.append(transform) else prefix = .{};
            }
            if (depth == 0 and cache != null and issues.bits == 0) {
                if (cache.?.extend(current, transform)) |world| return world;
            }
            result = Mat4.mul(transform, result);
        } else if (current.isType("IFCLINEARPLACEMENT")) {
            prefix = .{};
            const relative = linearRelative(file, current, cache) orelse {
                issues.addDetail(.unsupported_placement, .unsupported_type, current.id);
                return null;
            };
            result = Mat4.mul(relative, result);
            if (cache) |c| {
                // Parts along an alignment often share several identity local
                // ancestors. Only skip a previously validated, acyclic chain.
                identity_parent = current.refIdAt(0);
                if (identity_parent) |parent| if (c.knownIdentity(parent)) return result;
            }
        } else {
            issues.addDetail(.unsupported_placement, .unsupported_type, current.id);
            return result;
        }
        const parent_id = current.refIdAt(0) orelse {
            if (current.valueAt(0)) |value| if (value != .omitted) issues.addDetail(.invalid_placement, .invalid_placement, current.id);
            if (depth >= 8 and cache != null and issues.bits == 0) {
                if (prefix.exact) |sum| {
                    cache.?.rememberChain(id, .{ .translation = sum });
                } else if (prefix.repeated) |axis| {
                    cache.?.rememberChain(id, .{ .repeated = .{ .axis = axis, .world = result } });
                }
            }
            if (identity_parent) |parent| if (issues.bits == 0) cache.?.rememberIdentity(parent);
            return result;
        };
        if (prefix.exact) |sum| {
            if (cache.?.chain(parent_id)) |parent| {
                if (parent == .translation) {
                    if (cache.?.joinTranslation(id, sum, parent.translation)) |world| return world;
                }
                prefix.exact = null;
            }
        }
        current = file.byId(parent_id) orelse {
            issues.addDetail(.missing_reference, .missing_reference, parent_id);
            issues.addDetail(.invalid_placement, .invalid_placement, parent_id);
            return result;
        };
        if (cycle.repeated(current.id)) {
            // The previous preflight returned only the cycle issue, without
            // exposing diagnostics from invalid positions inside that cycle.
            issues.* = previous_issues;
            issues.addDetail(.placement_cycle, .cycle, current.id);
            return Mat4.identity();
        }
    }
}

/// CartesianTransformationOperator -> Mat4.
fn cartesianTransform(file: *const IfcFile, ct: EntityInstance, issues: ?*diagnostics.Issues) Mat4 {
    const Kind = enum { three, three_nonuniform, two, two_nonuniform };
    const kind: Kind = if (ct.isType("IFCCARTESIANTRANSFORMATIONOPERATOR3D"))
        .three
    else if (ct.isType("IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM"))
        .three_nonuniform
    else if (ct.isType("IFCCARTESIANTRANSFORMATIONOPERATOR2D"))
        .two
    else if (ct.isType("IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM"))
        .two_nonuniform
    else {
        diagnostics.noteDetail(issues, .unsupported_placement, .unsupported_type, ct.id);
        return legacyCartesianTransform(file, ct);
    };
    return strictCartesianTransform(file, ct, kind == .two or kind == .two_nonuniform, kind == .two_nonuniform or kind == .three_nonuniform) orelse {
        diagnostics.noteDetail(issues, .invalid_placement, .invalid_placement, ct.id);
        return legacyCartesianTransform(file, ct);
    };
}

fn cartesianScale(ct: EntityInstance, index: usize, default: f64) ?f64 {
    const value = ct.valueAt(index) orelse return null;
    if (value == .omitted) return default;
    const scale = value.asReal() orelse return null;
    return if (std.math.isFinite(scale) and scale > 0) scale else null;
}

/// Implements IfcBaseAxis and its projection functions. A 2D transform is
/// embedded in XY, leaving the third coordinate unchanged.
fn strictCartesianTransform(file: *const IfcFile, ct: EntityInstance, is_2d: bool, nonuniform: bool) ?Mat4 {
    const dimension: usize = if (is_2d) 2 else 3;
    const origin = file.refAt(ct, 2) orelse return null;
    if (!origin.isType("IFCCARTESIANPOINT")) return null;
    const coords = file.cartesianPointAt(origin.id) orelse return null;
    if (coords.n != dimension) return null;
    for (coords.c) |coordinate| if (!std.math.isFinite(coordinate)) return null;

    const scale = cartesianScale(ct, 3, 1) orelse return null;
    const scale2 = if (nonuniform) cartesianScale(ct, if (is_2d) 4 else 5, scale) orelse return null else scale;
    const scale3 = if (is_2d) 1 else if (nonuniform) cartesianScale(ct, 6, scale) orelse return null else scale;
    const axis1 = ct.valueAt(0) orelse return null;
    const axis2 = ct.valueAt(1) orelse return null;
    var x: V3 = .{ 1, 0, 0 };
    var y: V3 = .{ 0, 1, 0 };
    var z: V3 = .{ 0, 0, 1 };

    if (is_2d) {
        if (axis1 != .omitted) {
            x = strictPlacementDirection(file, ct, 0, dimension, x) orelse return null;
            y = .{ -x[1], x[0], 0 };
            if (axis2 != .omitted) {
                const supplied_y = strictPlacementDirection(file, ct, 1, dimension, y) orelse return null;
                if (vec.dot(supplied_y, y) < 0) y = vec.scale(y, -1);
            }
        } else if (axis2 != .omitted) {
            y = strictPlacementDirection(file, ct, 1, dimension, y) orelse return null;
            x = .{ y[1], -y[0], 0 };
        }
    } else if (axis1 != .omitted or axis2 != .omitted or (ct.valueAt(4) orelse return null) != .omitted) {
        // The all-default 3D basis bypasses this projection entirely.
        z = strictPlacementDirection(file, ct, 4, dimension, z) orelse return null;
        const supplied_x = strictPlacementDirection(file, ct, 0, dimension, x) orelse return null;
        var perpendicular = vec.cross(z, supplied_x);
        if (axis1 == .omitted and perpendicular[0] == 0 and perpendicular[1] == 0 and perpendicular[2] == 0) {
            // IfcFirstProjAxis chooses Y instead of X when Z is +X. Also
            // handle -X, for which the default X projection is likewise zero.
            perpendicular = vec.cross(z, .{ 0, 1, 0 });
        }
        y = strictNormalize(perpendicular) orelse return null;
        x = vec.cross(y, z);
        const supplied_y = strictPlacementDirection(file, ct, 1, dimension, .{ 0, 1, 0 }) orelse return null;
        const factor = vec.dot(supplied_y, y);
        // A dot product that cancels to roundoff cannot determine the sign
        // of the projection. A relative error bound still permits very small
        // but unambiguous perpendicular components.
        const dot_error = 8 * std.math.floatEps(f64) *
            (@abs(supplied_y[0] * y[0]) + @abs(supplied_y[1] * y[1]) + @abs(supplied_y[2] * y[2]));
        if (@abs(factor) <= dot_error) {
            if (axis2 != .omitted) return null;
            // The omitted default can coincide with X or Z; choose the
            // perpendicular when it has no reliable second projection.
        } else if (factor < 0) {
            y = vec.scale(y, -1);
        }
    }

    return Mat4.fromBasis(.{
        .origin = coords.c,
        .x = vec.scale(x, scale),
        .y = vec.scale(y, scale2),
        .z = vec.scale(z, scale3),
    });
}

/// Retain the previous best-effort geometry for malformed operators.
fn legacyCartesianTransform(file: *const IfcFile, ct: EntityInstance) Mat4 {
    var origin: V3 = .{ 0, 0, 0 };
    if (file.refAt(ct, 2)) |o| if (pointN(file, o)) |op| {
        origin = op;
    };
    var s: f64 = 1.0;
    if (realArg(ct, 3)) |sv| s = sv;

    var az: V3 = .{ 0, 0, 1 }; // Axis3 (Z) default (0,0,1)
    if (file.refAt(ct, 4)) |a| if (pointN(file, a)) |d| {
        if (vec.length(d) > 1e-12) az = d;
    };
    var ax: V3 = .{ 1, 0, 0 }; // Axis1 (X) default (1,0,0)
    if (file.refAt(ct, 0)) |a| if (pointN(file, a)) |d| {
        if (vec.length(d) > 1e-12) ax = d;
    };

    // Original fallback: Axis2 and the nonuniform scales were ignored.
    const zn = vec.normalize(az) orelse .{ 0, 0, 1 };
    const xa = vec.sub(ax, vec.scale(zn, vec.dot(ax, zn)));
    const xn = vec.normalize(xa) orelse .{ 1, 0, 0 };
    const yn = vec.cross(zn, xn);

    var r = Mat4.identity();
    r.m[0] = s * xn[0];
    r.m[4] = s * xn[1];
    r.m[8] = s * xn[2]; // col 0
    r.m[1] = s * yn[0];
    r.m[5] = s * yn[1];
    r.m[9] = s * yn[2]; // col 1
    r.m[2] = s * zn[0];
    r.m[6] = s * zn[1];
    r.m[10] = s * zn[2]; // col 2
    r.m[3] = origin[0];
    r.m[7] = origin[1];
    r.m[11] = origin[2];
    return r;
}

fn cartesianTransformRef(file: *const IfcFile, ct_ref: ?EntityInstance, issues: ?*diagnostics.Issues) Mat4 {
    const ct = ct_ref orelse {
        diagnostics.noteDetail(issues, .invalid_placement, .missing_reference, 0);
        return Mat4.identity();
    };
    if (containsCI(ct.type_name, "CARTESIANTRANSFORMATIONOPERATOR")) return cartesianTransform(file, ct, issues);
    diagnostics.noteDetail(issues, .unsupported_placement, .unsupported_type, ct.id);
    return Mat4.identity();
}

/// Exact metadata consumers must reject malformed mappings instead of using the
/// renderer's legacy fallback. Shares the same operator and placement algebra.
pub fn strictMappedItemTransform(file: *const IfcFile, item: EntityInstance) ?Mat4 {
    if (!item.isType("IFCMAPPEDITEM")) return null;
    const map = file.refAt(item, 0) orelse return null;
    if (!map.isType("IFCREPRESENTATIONMAP")) return null;
    const origin = strictAxisPlacementTransform(file, map.refIdAt(0) orelse return null) orelse return null;
    const target = file.refAt(item, 1) orelse return null;
    const two = target.isType("IFCCARTESIANTRANSFORMATIONOPERATOR2D") or target.isType("IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM");
    const three = target.isType("IFCCARTESIANTRANSFORMATIONOPERATOR3D") or target.isType("IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM");
    if (!two and !three) return null;
    const nonuniform = target.isType("IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM") or target.isType("IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM");
    const transform = strictCartesianTransform(file, target, two, nonuniform) orelse return null;
    return Mat4.mul(transform, origin.invertOrthonormal());
}

const ResolvedSolid = struct {
    solid: EntityInstance,
    transform: Mat4,
};

/// Maximum number of nested IfcMappedItems followed by representation walks.
const ColorIndex = @import("../materials/color.zig").ColorIndex;
const max_representation_depth: usize = 16;

/// One non-mapped representation item, with its accumulated mapping context.
pub const BodyItem = struct {
    item: EntityInstance,
    transform: Mat4,
    /// Reached via IFCMAPPEDITEM (cache eligibility).
    via_map: bool = false,
    first_item_id: u64 = 0,
    mapped_style_id: ?u64 = null,
    /// Outermost IfcRepresentationMap, retained as a grouping hint.
    representation_map_id: ?u64 = null,
};

const RepresentationFrame = struct {
    representation_id: u64,
    items: []const entity_mod.Argument,
    next_item: usize = 0,
    transform: Mat4,
    map_depth: usize,
    /// Map used to enter this frame, for active-path cycle detection.
    incoming_map_id: ?u64,
    outermost_map_id: ?u64,
    first_item_id: ?u64 = null,
    mapped_style_id: ?u64 = null,
};

/// Depth-first shape-representation iterator. It is deliberately allocation-free:
/// IFC source order is preserved by an explicit, bounded stack.
const RepresentationWalker = struct {
    colors: ?*const ColorIndex = null,
    file: *const IfcFile,
    frames: [max_representation_depth + 1]RepresentationFrame = undefined,
    frame_count: usize = 0,
    observer: ?*diagnostics.Product = null,

    fn rejected(self: *RepresentationWalker, item_id: u64, reason: diagnostics.Reason) void {
        self.rejectedDetail(item_id, reason, diagnostics.defaultDetail(reason), item_id);
    }
    fn rejectedDetail(self: *RepresentationWalker, item_id: u64, reason: diagnostics.Reason, detail: diagnostics.Detail, sub_id: u64) void {
        if (self.observer) |observer| {
            var issues: diagnostics.Issues = .{};
            issues.addDetail(reason, detail, sub_id);
            const frame = if (self.frame_count != 0) self.frames[self.frame_count - 1] else null;
            const source_id = if (self.file.byId(item_id)) |item| if (item.isType("IFCMAPPEDITEM")) item.refIdAt(0) orelse 0 else item_id else item_id;
            observer.beginSource(if (frame) |f| f.first_item_id orelse item_id else item_id, if (frame) |f| f.outermost_map_id orelse source_id else source_id);
            observer.item(item_id, .failed, issues);
            observer.begin(0);
        }
    }

    fn init(file: *const IfcFile, representation: EntityInstance) RepresentationWalker {
        var walker = RepresentationWalker{ .file = file };
        if (representation.listAt(3)) |items| {
            walker.frames[0] = .{
                .representation_id = representation.id,
                .items = items,
                .transform = Mat4.identity(),
                .map_depth = 0,
                .incoming_map_id = null,
                .outermost_map_id = null,
            };
            walker.frame_count = 1;
        }
        return walker;
    }

    fn mapIsActive(self: *const RepresentationWalker, map_id: u64) bool {
        for (self.frames[0..self.frame_count]) |frame| {
            if (frame.incoming_map_id == map_id) return true;
        }
        return false;
    }

    /// Whether the item just returned comes from a map that the file itself
    /// declares as curves outside the body, such as a door's FootPrint. Roots
    /// of that kind are never selected, so a mapped one is not missing either.
    fn atMappedCurves(self: *const RepresentationWalker, preferred: []const u8, item: EntityInstance) bool {
        const frame = self.frames[self.frame_count - 1];
        if (frame.map_depth == 0) return false;
        const source = self.file.byId(frame.representation_id) orelse return false;
        if (selectsRepresentation(source, null) or selectsRepresentation(source, preferred)) return false;
        const isA = @import("../serializers/common.zig").schemaIsAFor(self.file.header.schemaName() orelse "") orelse return false;
        if (!isA(item.type_name, "IFCCURVE")) return false;
        const kind = source.stringAt(2) orelse return false;
        for ([_][]const u8{ "Curve", "Curve2D", "Curve3D" }) |name| {
            if (std.ascii.eqlIgnoreCase(kind, name)) return true;
        }
        return false;
    }

    fn next(self: *RepresentationWalker) ?BodyItem {
        while (self.frame_count > 0) {
            const frame = &self.frames[self.frame_count - 1];
            if (frame.next_item >= frame.items.len) {
                self.frame_count -= 1;
                continue;
            }

            const arg = frame.items[frame.next_item];
            frame.next_item += 1;
            const item = switch (arg.value) {
                .ref_ => |id| self.file.byId(id) orelse {
                    self.rejected(id, .missing_reference);
                    continue;
                },
                else => {
                    self.rejectedDetail(0, .invalid_representation, .non_reference_member, frame.representation_id);
                    continue;
                },
            };
            if (!item.isType("IFCMAPPEDITEM")) {
                return .{
                    .item = item,
                    .transform = frame.transform,
                    .via_map = frame.map_depth > 0,
                    .representation_map_id = frame.outermost_map_id,
                    .first_item_id = frame.first_item_id orelse item.id,
                    .mapped_style_id = frame.mapped_style_id,
                };
            }

            if (frame.map_depth >= max_representation_depth) {
                self.rejected(item.id, .mapping_depth);
                continue;
            }
            const rmap = self.file.refAt(item, 0) orelse {
                self.rejectedDetail(item.id, .missing_reference, .missing_reference, item.refIdAt(0) orelse item.id);
                continue;
            };
            if (self.mapIsActive(rmap.id)) {
                self.rejectedDetail(item.id, .mapping_cycle, .cycle, rmap.id);
                continue;
            }
            const mapped_rep = self.file.refAt(rmap, 1) orelse {
                self.rejectedDetail(item.id, .missing_reference, .missing_reference, rmap.refIdAt(1) orelse rmap.id);
                continue;
            };
            const mapped_items = mapped_rep.listAt(3) orelse {
                self.rejectedDetail(item.id, .invalid_representation, .invalid_attribute, mapped_rep.id);
                continue;
            };
            if (self.observer != null and (!rmap.isType("IFCREPRESENTATIONMAP") or !mapped_rep.isType("IFCSHAPEREPRESENTATION"))) {
                self.rejectedDetail(item.id, .invalid_representation, .unexpected_type, mapped_rep.id);
                continue;
            }
            if (self.observer != null and mapped_items.len == 0) {
                self.rejectedDetail(item.id, .invalid_representation, .empty_representation, mapped_rep.id);
                continue;
            }

            // IFC mapping maps from MappingOrigin into MappingTarget.
            var issues: diagnostics.Issues = .{ .context_id = item.refIdAt(1) orelse item.id };
            const target = cartesianTransformRef(self.file, self.file.refAt(item, 1), if (self.observer != null) &issues else null);
            if (self.observer) |observer| {
                const origin = self.file.refAt(rmap, 0);
                if (origin == null) issues.addDetail(.invalid_placement, .invalid_placement, rmap.id);
                inspectPlacementAttribute(self.file, rmap, 0, &issues);
                observer.beginSource(frame.first_item_id orelse item.id, frame.outermost_map_id orelse rmap.id);
                if (issues.bits != 0) observer.record(item.id, issues);
                observer.begin(0);
            }
            const origin_inverse = placementRefTransform(self.file, self.file.refAt(rmap, 0)).invertOrthonormal();
            const level = Mat4.mul(target, origin_inverse);
            self.frames[self.frame_count] = .{
                .representation_id = mapped_rep.id,
                .items = mapped_items,
                .transform = Mat4.mul(frame.transform, level),
                .map_depth = frame.map_depth + 1,
                .incoming_map_id = rmap.id,
                .outermost_map_id = frame.outermost_map_id orelse rmap.id,
                .first_item_id = frame.first_item_id orelse item.id,
                // An outer occurrence can override a style inside a shared map.
                .mapped_style_id = frame.mapped_style_id orelse if (self.colors) |colors|
                    (if (colors.colorForItem(self.file, item.id) != null) item.id else null)
                else
                    null,
            };
            self.frame_count += 1;
        }
        return null;
    }
};

const representation_mod = @import("representation.zig");
const selectsRepresentation = representation_mod.matchesDefault;

fn findFirstRepresentationItem(
    file: *const IfcFile,
    reps: []const entity_mod.Argument,
    identifier: ?[]const u8,
    comptime matches: fn (EntityInstance) bool,
) ?BodyItem {
    for (reps) |rep_arg| {
        const rep = switch (rep_arg.value) {
            .ref_ => |id| file.byId(id) orelse continue,
            else => continue,
        };
        if (!selectsRepresentation(rep, identifier)) continue;

        var walker = RepresentationWalker.init(file, rep);
        while (walker.next()) |walked| {
            if (matches(walked.item)) return walked;
        }
    }
    return null;
}

fn firstMatching(
    file: *const IfcFile,
    product: EntityInstance,
    identifier: []const u8,
    fallback: bool,
    comptime matches: fn (EntityInstance) bool,
) ?BodyItem {
    const pds = file.refAt(product, 6) orelse return null;
    const reps = pds.listAt(2) orelse return null;
    if (findFirstRepresentationItem(file, reps, identifier, matches)) |item| return item;
    return if (fallback) findFirstRepresentationItem(file, reps, null, matches) else null;
}

fn isExtrudedAreaSolid(item: EntityInstance) bool {
    return item.isType("IFCEXTRUDEDAREASOLID");
}

fn resolveProductSolidMatching(file: *const IfcFile, product: EntityInstance, identifier: []const u8, fallback: bool) ?ResolvedSolid {
    const walked = firstMatching(file, product, identifier, fallback, isExtrudedAreaSolid) orelse return null;
    return .{ .solid = walked.item, .transform = walked.transform };
}

/// Product -> first mappable extrusion, preferring Body.
pub fn resolveProductSolid(file: *const IfcFile, product: EntityInstance) ?ResolvedSolid {
    return resolveProductSolidMatching(file, product, "Body", true);
}

pub fn isFacetedBrep(item: EntityInstance) bool {
    return item.isType("IFCFACETEDBREP") or item.isType("IFCFACETEDBREPWITHVOIDS");
}

pub fn isAdvancedBrep(item: EntityInstance) bool {
    return item.isType("IFCADVANCEDBREP") or item.isType("IFCADVANCEDBREPWITHVOIDS");
}

pub fn isSweptDisk(item: EntityInstance) bool {
    return item.isType("IFCSWEPTDISKSOLID") or item.isType("IFCSWEPTDISKSOLIDPOLYGONAL");
}

/// Mappable body item (includes IFCBOOLEANRESULT alongside IFCBOOLEANCLIPPINGRESULT).
fn isGeometryItem(item: EntityInstance) bool {
    return item.isType("IFCEXTRUDEDAREASOLID") or
        item.isType("IFCREVOLVEDAREASOLID") or
        isFacetedBrep(item) or isAdvancedBrep(item) or
        item.isType("IFCSWEPTDISKSOLIDPOLYGONAL") or
        item.isType("IFCSHELLBASEDSURFACEMODEL") or
        item.isType("IFCFACEBASEDSURFACEMODEL") or
        item.isType("IFCPOLYGONALFACESET") or
        isTriangulatedFaceSet(item.type_name) or
        item.isType("IFCTESSELLATEDFACESET") or
        item.isType("IFCBOOLEANCLIPPINGRESULT") or
        @import("sectioned_solid.zig").supports(item) or
        @import("swept_surface.zig").supports(item) or
        @import("trimmed_surface.zig").supportsStandalone(item) or
        swept_area_solid.supports(item) or
        solidTail(item, "IFCBOOLEANRESULT", "IFCSWEPTDISKSOLID");
}

pub noinline fn solidTail(item: EntityInstance, first: []const u8, second: []const u8) bool {
    @branchHint(.cold);
    const name = item.type_name;
    if (name.len == first.len) return sameType(name, first);
    if (name.len == second.len) return sameType(name, second);
    return additionalSolid(item);
}

pub noinline fn sameType(actual: []const u8, expected: []const u8) bool {
    @branchHint(.cold);
    return std.ascii.eqlIgnoreCase(actual, expected);
}

inline fn additionalSolid(item: EntityInstance) bool {
    // The low five bits of the length select a bucket. Full names are checked
    // below, including longer names that happen to share a bucket.
    const lengths = comptime mask: {
        var bits: u32 = 0;
        for (.{ "IFCEXTRUDEDAREASOLIDTAPERED", "IFCCSGSOLID", "IFCBLOCK", "IFCSPHERE", "IFCRECTANGULARPYRAMID", "IFCRIGHTCIRCULARCYLINDER", "IFCRIGHTCIRCULARCONE" }) |name| {
            bits |= @as(u32, 1) << name.len;
        }
        break :mask bits;
    };
    const bit = @as(u32, 1) << @truncate(item.type_name.len);
    return lengths & bit != 0 and additionalSolidNamed(item);
}

noinline fn additionalSolidNamed(item: EntityInstance) bool {
    @branchHint(.cold);
    return sameType(item.type_name, "IFCEXTRUDEDAREASOLIDTAPERED") or sameType(item.type_name, "IFCCSGSOLID") or
        @import("csg_primitives.zig").kind(item) != null;
}

fn isDerivedProfile(profile: EntityInstance) bool {
    return profile.isType("IFCDERIVEDPROFILEDEF") or profile.isType("IFCMIRROREDPROFILEDEF");
}

fn derivedProfileOperator(file: *const IfcFile, derived: EntityInstance) ?Mat4 {
    if (derived.isType("IFCMIRROREDPROFILEDEF")) {
        if ((derived.valueAt(3) orelse return null) != .derived) return null;
        var mirror = Mat4.identity();
        mirror.m[0] = -1;
        return mirror;
    }
    const op = file.refAt(derived, 3) orelse return null;
    const nonuniform = sameType(op.type_name, "IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM");
    if (!nonuniform and !sameType(op.type_name, "IFCCARTESIANTRANSFORMATIONOPERATOR2D")) return null;
    const transform = strictCartesianTransform(file, op, true, nonuniform) orelse return null;
    const det = planarDeterminant(transform);
    return if (std.math.isFinite(det) and det != 0) transform else null;
}

fn planarDeterminant(transform: Mat4) f64 {
    const m = transform.m;
    return m[0] * m[5] - m[1] * m[4];
}

/// Whether a tapered solid's end profile is derived from its start. A mirrored
/// end would turn the sides inside out.
pub noinline fn derivesProfile(file: *const IfcFile, start: EntityInstance, end: EntityInstance) bool {
    @branchHint(.cold);
    if (!sameType(end.type_name, "IFCDERIVEDPROFILEDEF") or end.refIdAt(2) != start.id) return false;
    return planarDeterminant(derivedProfileOperator(file, end) orelse return false) > 0;
}

/// Outlines of a profile with rounded corners, outer first; others have none.
fn roundedOutlines(file: *const IfcFile, profile: EntityInstance, buffer: *[2]sections.Outline) ![]const sections.Outline {
    const base = (profileSource(file, profile, null) orelse return error.MalformedGeometry).base;
    if (sameType(base.type_name, "IFCRECTANGLEHOLLOWPROFILEDEF")) {
        const x = realArg(base, 3) orelse return error.InvalidDimension;
        const y = realArg(base, 4) orelse return error.InvalidDimension;
        const t = realArg(base, 5) orelse return error.InvalidDimension;
        if (!(t > 0)) return error.InvalidDimension;
        buffer.* = .{
            sections.rectangle(x, y, realArg(base, 7) orelse 0) orelse return error.InvalidDimension,
            sections.rectangle(x - 2 * t, y - 2 * t, realArg(base, 6) orelse 0) orelse return error.InvalidDimension,
        };
        return if (buffer[0].rounded() or buffer[1].rounded()) buffer else &.{};
    }
    if (!isSection(base)) return &.{};
    buffer[0] = (try sectionOutline(file, base, null)) orelse return error.InvalidDimension;
    return if (buffer[0].rounded()) buffer[0..1] else &.{};
}

/// Rings of the sections of one loft, outer first. Equal indices are the same
/// place on every section. Everything belongs to the caller's scratch arena.
/// Sections of more than `max_points` points are refused.
pub noinline fn loftRings(file: *const IfcFile, arena: std.mem.Allocator, profiles: []const EntityInstance, quality: ?curve_quality.Resolved, max_points: usize) ![]const []const []V2 {
    @branchHint(.cold);
    var first_buffer: [2]sections.Outline = undefined;
    const first = try roundedOutlines(file, profiles[0], &first_buffer);
    for (profiles[1..]) |profile| {
        var buffer: [2]sections.Outline = undefined;
        const outlines = try roundedOutlines(file, profile, &buffer);
        if (first.len != outlines.len) return error.UnsupportedEntity;
        for (first, outlines) |*a, *b| if (!try a.sameTopology(b)) return error.UnsupportedEntity;
    }
    var plan: curve_quality.Plan = .{ .alloc = arena, .limit = max_points };
    var sampling = quality;
    if (sampling) |*q| q.plan = &plan;
    // Settle the order of the voids and the chord counts one section at a time,
    // keeping no points. Counts only grow, so the last section sees them all.
    const orders = try arena.alloc(?[]const u32, profiles.len);
    {
        var scratch = std.heap.ArenaAllocator.init(arena);
        defer scratch.deinit();
        var centres: []V2 = &.{};
        var previous_base: u64 = 0;
        var curves: usize = 0;
        for (profiles, orders, 0..) |profile, *order, i| {
            if (i != 0 and profile.id == profiles[i - 1].id) {
                order.* = orders[i - 1];
                continue;
            }
            order.* = null;
            _ = scratch.reset(.retain_capacity);
            const base = (profileSource(file, profile, null) orelse return error.MalformedGeometry).base;
            const voids = if (sameType(base.type_name, "IFCARBITRARYPROFILEDEFWITHVOIDS")) base.listAt(3) orelse return error.MalformedGeometry else &.{};
            // Other profiles have no more than one void.
            if (voids.len > 1) {
                var rough: curve_quality.Plan = .{ .alloc = scratch.allocator(), .limit = max_points };
                var unordered = quality;
                if (unordered) |*q| q.plan = &rough;
                const rings = try profileRings(file, scratch.allocator(), profile, unordered, null);
                const found = try scratch.allocator().alloc(V2, rings.len - 1);
                for (found, rings[1..]) |*c, ring| c.* = void_match.centroid(ring) orelse return error.MalformedGeometry;
                // Sections derived from one profile share its list of voids.
                if (i == 0) {
                    centres = try arena.alloc(V2, found.len);
                } else order.* = if (base.id == previous_base) orders[i - 1] else try arena.dupe(u32, try void_match.match(scratch.allocator(), centres, found));
                for (centres, 0..) |*c, k| c.* = found[if (order.*) |o| o[k] else k];
            }
            previous_base = base.id;
            plan.restart();
            var points: usize = 0;
            for (try profileRings(file, scratch.allocator(), profile, sampling, order.*)) |ring| points += ring.len;
            if (points > max_points) return error.UnsupportedEntity;
            if (i == 0) curves = plan.next;
            if (plan.next != curves) return error.UnsupportedEntity;
        }
    }
    const result = try arena.alloc([]const []V2, profiles.len);
    for (profiles, orders, result, 0..) |profile, order, *rings, i| {
        plan.restart();
        rings.* = if (i != 0 and profile.id == profiles[i - 1].id) result[i - 1] else try profileRings(file, arena, profile, sampling, order);
        if (rings.len != result[0].len) return error.UnsupportedEntity;
        for (rings.*, result[0]) |ring, expected| if (ring.len != expected.len or ring.len < 3) return error.UnsupportedEntity;
    }
    return result;
}

/// Rings of a profile that must be complete: no approximation, no lost void.
pub fn profileRings(file: *const IfcFile, arena: std.mem.Allocator, profile: EntityInstance, quality: ?curve_quality.Resolved, order: ?[]const u32) ![][]V2 {
    @branchHint(.cold);
    var issues: diagnostics.Issues = .{};
    const base = (profileSource(file, profile, null) orelse return error.MalformedGeometry).base;
    if (@import("../analytic/profiles.zig").parameterized(base)) {
        if (base.refIdAt(2)) |id| {
            const pos = file.byId(id) orelse return error.MalformedGeometry;
            if (!sameType(pos.type_name, "IFCAXIS2PLACEMENT2D") or strictAxisPlacementTransform(file, id) == null) return error.MalformedGeometry;
        } else if ((base.valueAt(2) orelse return error.MalformedGeometry) != .omitted) return error.MalformedGeometry;
    }
    const loops = profileLoops2D(file, arena, profile, &issues, quality, order) catch |err| {
        // Too many points for this loft loses the item, not the whole model.
        if (err == error.GeometryTooLarge) if (quality) |q| if (q.plan) |plan| if (plan.exceeded()) return error.UnsupportedEntity;
        return err;
    };
    if (issues.retains(.unsupported_item, .unsupported_profile)) return error.UnsupportedProfile;
    if (issues.has(.unsupported_item)) return error.UnsupportedEntity;
    const complete = loops orelse return error.MalformedGeometry;
    if (issues.bits != 0 or (complete.inner.len == 0 and profileHasVoids(file, profile))) return error.MalformedGeometry;
    const rings = try arena.alloc([]V2, 1 + complete.inner.len);
    rings[0] = complete.outer;
    @memcpy(rings[1..], complete.inner);
    return rings;
}

fn collectRepresentationItems(
    selector: representation_mod.Selector,
    file: *const IfcFile,
    reps: []const entity_mod.Argument,
    identifier: ?[]const u8,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(BodyItem),
    colors: ?*const ColorIndex,
) !void {
    for (reps) |rep_arg| {
        const rep = switch (rep_arg.value) {
            .ref_ => |id| file.byId(id) orelse continue,
            else => continue,
        };
        if (!selector.matches(file, rep, identifier)) continue;
        var walker = RepresentationWalker.init(file, rep);
        walker.colors = colors;
        while (walker.next()) |walked| {
            if (isGeometryItem(walked.item)) try out.append(alloc, walked);
        }
    }
}

pub fn resolveProductBodyItems(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance) !?[]BodyItem {
    return resolveStyledBodyItems(file, alloc, product, null);
}

pub fn resolveStyledBodyItems(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, colors: ?*const ColorIndex) !?[]BodyItem {
    return resolveStyledProductItems(file, alloc, product, false, colors);
}

fn preferredRepresentation(file: *const IfcFile, reps: []const entity_mod.Argument, analytical: bool) []const u8 {
    if (analytical) for (reps) |arg| {
        const rep = file.byId(arg.value.asRef() orelse continue) orelse continue;
        if (selectsRepresentation(rep, "FootPrint")) return "FootPrint";
    };
    return "Body";
}

pub fn resolveStyledProductItems(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, analytical: bool, colors: ?*const ColorIndex) !?[]BodyItem {
    return resolveStyledProductItemsSelected(file, alloc, product, analytical, colors, .{});
}

pub fn resolveStyledProductItemsSelected(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, analytical: bool, colors: ?*const ColorIndex, selector: representation_mod.Selector) !?[]BodyItem {
    var out: std.ArrayListUnmanaged(BodyItem) = .empty;
    defer out.deinit(alloc);
    const pds = file.refAt(product, 6) orelse return null;
    const reps = pds.listAt(2) orelse return null;
    try collectRepresentationItems(selector, file, reps, preferredRepresentation(file, reps, analytical), alloc, &out, colors);
    if (selector.isDefault() and out.items.len == 0) try collectRepresentationItems(selector, file, reps, null, alloc, &out, colors);

    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(alloc);
}

/// Observe every selected representation leaf before the supported-type filter.
/// Record the preferred representation's coverage before trying alternatives.
pub fn resolveProductItemsReported(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, observer: *diagnostics.Product, analytical: bool, colors: ?*const ColorIndex) !?[]BodyItem {
    return resolveProductItemsReportedSelected(file, alloc, product, observer, analytical, colors, .{});
}

pub fn resolveProductItemsReportedSelected(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, observer: *diagnostics.Product, analytical: bool, colors: ?*const ColorIndex, selector: representation_mod.Selector) !?[]BodyItem {
    var out: std.ArrayListUnmanaged(BodyItem) = .empty;
    defer out.deinit(alloc);
    const representation_id = product.refIdAt(6) orelse {
        var issues: diagnostics.Issues = .{};
        if (product.valueAt(6)) |value| if (value != .omitted) {
            issues.addDetail(.invalid_representation, .invalid_attribute, product.id);
            observer.item(0, .failed, issues);
            return null;
        };
        issues.add(.absent_representation);
        observer.record(0, issues);
        return null;
    };
    const pds = file.byId(representation_id) orelse {
        var issues: diagnostics.Issues = .{};
        issues.addDetail(.missing_reference, .missing_reference, representation_id);
        observer.item(0, .failed, issues);
        return null;
    };
    const reps = pds.listAt(2) orelse {
        var issues: diagnostics.Issues = .{};
        issues.addDetail(.invalid_representation, .invalid_attribute, pds.id);
        observer.item(0, .failed, issues);
        return null;
    };
    if (!pds.isType("IFCPRODUCTDEFINITIONSHAPE") or reps.len == 0) {
        var issues: diagnostics.Issues = .{};
        issues.addDetail(.invalid_representation, if (reps.len == 0) .empty_representation else .unexpected_type, pds.id);
        observer.item(0, .failed, issues);
        return null;
    }
    // A mapped annotation can accompany a body. If it is all we found,
    // keep every unsupported occurrence and its original map provenance.
    var curves: std.ArrayListUnmanaged(UnsupportedItem) = .empty;
    defer curves.deinit(alloc);
    const preferred = preferredRepresentation(file, reps, analytical);
    const passes: usize = if (selector.isDefault()) 2 else 1;
    for (0..passes) |pass| {
        for (reps) |arg| {
            const rep_id = switch (arg.value) {
                .ref_ => |id| id,
                else => 0,
            };
            const rep = file.byId(rep_id) orelse {
                if (pass == 0) {
                    var issues: diagnostics.Issues = .{};
                    issues.addDetail(if (rep_id == 0) .invalid_representation else .missing_reference, if (rep_id == 0) .non_reference_member else .missing_reference, rep_id);
                    observer.item(rep_id, .failed, issues);
                }
                continue;
            };
            const matches = selector.matches(file, rep, preferred);
            if ((pass == 0) != matches) continue;
            var walker = RepresentationWalker.init(file, rep);
            walker.observer = observer;
            walker.colors = colors;
            if (!rep.isType("IFCSHAPEREPRESENTATION")) {
                walker.rejected(rep.id, .invalid_representation);
                continue;
            }
            if (rep.listAt(3) == null or rep.listAt(3).?.len == 0) walker.rejected(rep.id, .invalid_representation);
            if (pass == 1 and !selectsRepresentation(rep, null)) continue;
            while (walker.next()) |walked| {
                if (isGeometryItem(walked.item)) {
                    try out.append(alloc, walked);
                } else {
                    const item = UnsupportedItem{
                        .id = walked.item.id,
                        .first = walked.first_item_id,
                        .source = walked.representation_map_id orelse walked.item.id,
                    };
                    if (selector.isDefault() and walker.atMappedCurves(preferred, walked.item)) {
                        try curves.append(alloc, item);
                    } else item.report(observer);
                }
            }
        }
        if (out.items.len != 0) {
            if (pass == 1) {
                var issues: diagnostics.Issues = .{};
                issues.addDetail(.representation_fallback, .alternate_representation, 0);
                observer.record(0, issues);
            }
            return try out.toOwnedSlice(alloc);
        }
    }
    for (curves.items) |item| item.report(observer);
    return null;
}

const UnsupportedItem = struct {
    id: u64,
    first: u64,
    source: u64,

    fn report(self: UnsupportedItem, observer: *diagnostics.Product) void {
        var issues: diagnostics.Issues = .{};
        issues.addDetail(.unsupported_item, .unsupported_type, self.id);
        observer.beginSource(self.first, self.source);
        observer.item(self.id, .unsupported, issues);
        observer.begin(0);
    }
};

const failure_classifier = @import("failure_classifier.zig");
const FailureSource = struct {
    rings: []const FaceRingScratch.Ring = &.{},
    outer_index: usize = 0,
    file: *const IfcFile,
    transform: ?*const Mat4 = null,
};

// Context ambiguity must not invent model blame. Below every declared
// precision a loop is planar; above all of them it is non-planar. Intermediate
// deviations remain unknown. This bounded lookup runs only after failure.
fn failureTolerances(source: ?*const FailureSource) failure_classifier.Tolerances {
    var low: f64 = std.math.inf(f64);
    var high: f64 = 0;
    var scale: f64 = 1;
    if (source) |src| {
        var contexts = src.file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
        if (contexts.count() > 64) return .{ .low = 0, .high = std.math.inf(f64) };
        while (contexts.next()) |context| {
            const dimension = context.valueAt(2) orelse continue;
            if (dimension != .integer or dimension.integer != 3) continue;
            const placement = src.file.refAt(context, 4) orelse continue;
            if (strictAxisPlacementTransform(src.file, placement.id) == null) continue;
            const precision = realArg(context, 3) orelse continue;
            if (!std.math.isFinite(precision) or precision <= 0) continue;
            low = @min(low, precision);
            high = @max(high, precision);
        }
        if (src.transform) |matrix| scale = curve_quality.stretchBound(matrix.m) catch return .{ .low = 0, .high = std.math.inf(f64) };
    }
    if (high == 0) {
        low = 1e-5;
        high = 1e-5;
    }
    return .{ .low = low * scale, .high = high * scale };
}

// Failure-path inspection only. Bound the quadratic crossing scan so reporting
// cannot turn an adversarial loop into unbounded work. A capped scan does not
// claim the input was proved simple. Plane tolerance respects declared source
// precision plus scale-aware numerical noise; the strongest anchor triangle also handles cancelling Newell sums.
fn failedLoopDetail(points: []const V3, projected: []const V2, source: ?*const FailureSource) diagnostics.Detail {
    _ = projected;
    var budget: failure_classifier.Budget = .{};
    return failure_classifier.loop(points, failureTolerances(source), &budget);
}

fn noteFailedRings(issues: ?*diagnostics.Issues, source: ?*const FailureSource, pts3: []const V3, pts2: []const V2, outer_len: usize, hole_lens: []const usize) void {
    _ = pts2;
    if (issues == null) return;
    if (hole_lens.len > 65536) {
        diagnostics.noteDetail(issues, .dropped_topology, .classification_limit, 0);
        return;
    }
    var stack_holes: [256][]const V3 = undefined;
    const alloc = @import("preparation_context.zig").targetAllocator();
    const heap_holes = if (hole_lens.len > stack_holes.len)
        (alloc.alloc([]const V3, hole_lens.len) catch {
            diagnostics.noteDetail(issues, .dropped_topology, .classification_limit, 0);
            return;
        })
    else
        null;
    defer if (heap_holes) |h| alloc.free(h);
    const holes = heap_holes orelse stack_holes[0..hole_lens.len];
    var offset = outer_len;
    for (hole_lens, 0..) |len, h| {
        holes[h] = pts3[offset..][0..len];
        offset += len;
    }
    var budget: failure_classifier.Budget = .{};
    const result = failure_classifier.configuration(pts3[0..outer_len], holes, failureTolerances(source), &budget);
    var id: u64 = 0;
    if (source) |src| if (src.rings.len != 0) {
        const index = if (result.ring == 0) src.outer_index else if (result.ring == src.outer_index) 0 else result.ring;
        const ring = src.rings[index];
        id = if (result.detail == .hole_outside_boundary or result.detail == .overlapping_holes) ring.bound_id else ring.loop_id;
    };
    diagnostics.noteDetail(issues, .dropped_topology, result.detail, id);
}

/// Used only when profile-hole tessellation has already failed.
pub fn noteFailedProfile(file: *const IfcFile, item: EntityInstance, transform: *const Mat4, outer: []const V3, holes: []const []const V3, issues: ?*diagnostics.Issues) void {
    const observed = issues orelse return;
    // Malformed/skipped input holes already explain the rejected cut.
    for (observed.cause_reasons[0..observed.cause_count], observed.cause_details[0..observed.cause_count], observed.cause_ids[0..observed.cause_count]) |reason, detail, id| {
        if ((reason == .dropped_profile or reason == .profile_void_fallback) and diagnostics.origin(reason, detail) == .model) {
            observed.addDetail(.profile_void_fallback, detail, id);
            return;
        }
    }
    const defect = inspectProfile(file, item, transform, outer, holes);
    observed.addDetail(.profile_void_fallback, defect.detail, defect.id);
}

pub const ProfileDefect = struct { detail: diagnostics.Detail, id: u64 };

/// Classify an extrusion's rings and name the curve that is at fault.
fn inspectProfile(file: *const IfcFile, item: EntityInstance, transform: *const Mat4, outer: []const V3, holes: []const []const V3) ProfileDefect {
    var budget: failure_classifier.Budget = .{};
    const result = failure_classifier.configuration(outer, holes, failureTolerances(&.{ .file = file, .transform = transform }), &budget);
    const profile_id = item.refIdAt(0) orelse item.id;
    var id = profile_id;
    if (file.byId(profile_id)) |profile| if (profile.isType("IFCARBITRARYPROFILEDEFWITHVOIDS") or profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) {
        if (result.ring == 0) {
            id = profile.refIdAt(2) orelse profile_id;
        } else if (profile.listAt(3)) |inner| {
            if (result.ring <= inner.len) id = inner[result.ring - 1].value.asRef() orelse profile_id;
        }
    };
    return .{ .detail = result.detail, .id = id };
}

/// First authored ring defect in an extrusion, or in the extrusions along a
/// chain of Boolean results.
fn authoredProfileDefect(file: *const IfcFile, alloc: std.mem.Allocator, root: EntityInstance, quality: ?curve_quality.Resolved) error{ OutOfMemory, GeometryTooLarge }!?ProfileDefect {
    var item = root;
    for (0..64) |_| {
        if (!item.isType("IFCBOOLEANRESULT") and !item.isType("IFCBOOLEANCLIPPINGRESULT")) break;
        if (file.refAt(item, 2)) |cutter| if (try extrusionDefect(file, alloc, cutter, quality)) |defect| return defect;
        item = file.refAt(item, 1) orelse return null;
    }
    return extrusionDefect(file, alloc, item, quality);
}

fn extrusionDefect(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, quality: ?curve_quality.Resolved) error{ OutOfMemory, GeometryTooLarge }!?ProfileDefect {
    if (!item.isType("IFCEXTRUDEDAREASOLID")) return null;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var outer: []const V3 = undefined;
    var holes: []const []const V3 = &.{};
    const voided = mapExtrudedWithVoidsWithQuality(file, a, item, null, quality) catch |err| {
        try @import("errors.zig").propagateResource(err);
        return null;
    };
    if (voided) |rings| {
        outer = rings.outer_loop;
        holes = rings.inner_loops;
    } else {
        const node = (mapExtrudedAreaSolidWithQuality(file, a, item, null, quality) catch |err| {
            try @import("errors.zig").propagateResource(err);
            return null;
        }) orelse return null;
        if (node != .extrude) return null;
        outer = node.extrude.base_loop;
    }
    const defect = inspectProfile(file, item, &Mat4.identity(), outer, holes);
    return if (diagnostics.origin(.invalid_geometry, defect.detail) == .model) defect else null;
}

/// An authoring error in a voided extrusion that the ring reader would bridge
/// or ignore: a profile that is not an area, a depth that is not positive, or
/// a boundary that is open, not two-dimensional or indexed out of sequence.
/// Points closer than `precision` count as one, up to the reader's own limit.
/// A derived profile is judged by every profile that it comes from. A missing
/// profile, depth or curve is not judged here, because the reader reports it.
pub fn voidedExtrusionDefect(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, precision: ?f64, quality: ?curve_quality.Resolved) error{ OutOfMemory, GeometryTooLarge }!?ProfileDefect {
    var types: diagnostics.Issues = .{};
    const source = profileSource(file, file.refAt(item, 0) orelse return null, &types) orelse return null;
    const profile = source.base;
    inspectProfileType(profile, &types);
    if (types.cause_count != 0) return .{ .detail = types.cause_details[0], .id = types.cause_ids[0] };
    if (!((realArg(item, 3) orelse return null) > 0)) return .{ .detail = .invalid_dimension, .id = item.id };
    if (!profile.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) return null;
    const holes = profile.listAt(3) orelse return null;
    const scale = curve_quality.stretchBound(source.operator.m) catch return null;
    const tolerance = @min(closure_tolerance, (precision orelse closure_tolerance) / scale);
    for (0..holes.len + 1) |i| {
        const id = (if (i == 0) profile.refIdAt(2) else holes[i - 1].value.asRef()) orelse continue;
        const curve = file.byId(id) orelse continue;
        var boundary: Boundary = .{ .tolerance = tolerance };
        const loop = closedCurveLoop2D(file, alloc, curve, null, quality, &boundary) catch |err| failed: {
            try @import("errors.zig").propagateResource(err);
            break :failed null;
        };
        if (loop) |points| alloc.free(points);
        if (boundary.defect(id)) |defect| return defect;
    }
    return null;
}

/// Explain an item that produced no geometry. A cause already recorded for one
/// of its parts stays the cause. Otherwise an authored ring defect is. `sound`
/// is what the caller's stage means for a source without either.
pub fn noteRejectedItem(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, sound: diagnostics.Detail, issues: *diagnostics.Issues, quality: ?curve_quality.Resolved) error{ OutOfMemory, GeometryTooLarge }!void {
    for (issues.cause_details[0..issues.cause_count], issues.cause_ids[0..issues.cause_count]) |detail, id| {
        if (detail == .unspecified or !diagnostics.catalogued(.invalid_geometry, detail)) continue;
        return issues.addDetail(.invalid_geometry, detail, id);
    }
    if (try authoredProfileDefect(file, alloc, item, quality)) |defect| return issues.addDetail(.invalid_geometry, defect.detail, defect.id);
    issues.addDetail(.invalid_geometry, sound, item.id);
}

/// Ear-clip a planar polygon (not a fan — concave picture-frame rings need it).
fn appendPolygon(
    alloc: std.mem.Allocator,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    points: []const V3,
    issues: ?*diagnostics.Issues,
    source: ?*const FailureSource,
) !void {
    return appendPolygonWithBudget(alloc, verts, tris, points, issues, null, source);
}

fn earclipSmallPolygon(
    alloc: std.mem.Allocator,
    points: []const V3,
    pts2_buf: *[32]V2,
    tris_buf: *[32][3]u32,
    local_tris: *std.ArrayListUnmanaged([3]u32),
    budget: ?*usize,
) !bool {
    const n_unit = vec.newellUnitNormal(points) orelse .{ 0, 0, 1 };
    const axis: V3 = if (@abs(n_unit[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const u = vec.normalize(vec.cross(axis, n_unit)) orelse .{ 1, 0, 0 };
    const v = vec.cross(n_unit, u);
    var idx_buf: [32]u32 = undefined;
    for (points, 0..) |p, pi| {
        const d = vec.sub(p, points[0]);
        pts2_buf[pi] = .{ vec.dot(d, u), vec.dot(d, v) };
        idx_buf[pi] = @intCast(pi);
    }
    var local_idx: std.ArrayListUnmanaged(u32) = .initBuffer(&idx_buf);
    local_idx.items.len = points.len;
    local_tris.* = .initBuffer(tris_buf);
    return earclip2Budgeted(alloc, pts2_buf[0..points.len], &local_idx, local_tris, budget);
}

// The ordinary clipper remains the admission test. Only swap diagonals on a
// strictly convex projection, with the same sliver guard as ear clipping.
// A concave quad has only one interior diagonal, regardless of its length.
fn foldQuad(prefer_02: bool, flat: *const [4]V2, triangles: [][3]u32) void {
    if (triangles.len != 2) return;
    const area = orient2(flat[0], flat[1], flat[2]) + orient2(flat[0], flat[2], flat[3]);
    const slack = @max(face_orientation_epsilon, area * 0.5e-10);
    for (0..4) |i| {
        if (!(orient2(flat[i], flat[(i + 1) % 4], flat[(i + 2) % 4]) > slack)) return;
    }
    triangles[0] = if (prefer_02) .{ 0, 1, 2 } else .{ 3, 0, 1 };
    triangles[1] = if (prefer_02) .{ 0, 2, 3 } else .{ 1, 2, 3 };
}

// On a plane, either interior diagonal describes the same surface. If one
// cut strands less than one f32 relative step of the face area in a corner,
// world placement can destroy that triangle's normal. Keep the clipper's
// choice unless the other diagonal avoids the sliver on both sides.
fn stabilizePlanarQuad(p: *const [4]V2, tris: [][3]u32) void {
    if (tris.len != 2) return;
    const a = orient2(p[0], p[1], p[2]);
    const b = orient2(p[0], p[2], p[3]);
    const limit = (a + b) * std.math.floatEps(f32);
    const c = orient2(p[3], p[0], p[1]);
    const d = orient2(p[1], p[2], p[3]);
    if (@min(a, b, c, d) <= face_orientation_epsilon) return;
    const chosen = tris[0];
    const first = orient2(p[chosen[0]], p[chosen[1]], p[chosen[2]]);
    if (@min(first, a + b - first) > limit) return;
    if (@min(a, b) <= limit and @min(c, d) > limit) {
        foldQuad(false, p, tris);
    } else if (@min(c, d) <= limit and @min(a, b) > limit) {
        foldQuad(true, p, tris);
    }
}

test "a planar quad with a nearly subdivided edge retains four corners without a sliver" {
    const p = [4]V2{ .{ 0, 100 }, .{ 0, 0 }, .{ 0.5, -1e-6 }, .{ 1, 0 } };
    var cut = [2][3]u32{ .{ 3, 0, 1 }, .{ 1, 2, 3 } };
    stabilizePlanarQuad(&p, &cut);
    try std.testing.expectEqual([2][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }, cut);
    const concave = [4]V2{ .{ 0, 100 }, .{ 0, 0 }, .{ 0.5, 1e-6 }, .{ 1, 0 } };
    stabilizePlanarQuad(&concave, &cut);
    try std.testing.expectEqual([2][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }, cut);
}

/// Explicit source repair must retain every corner and the original winding.
/// Use the same projection, clipper and diagonal rule as faceted export, but
/// refuse touching or crossing edges instead of attempting a best-effort mesh.
pub fn splitWarpedRing(alloc: std.mem.Allocator, points: []const V3, precision: f64) !?[][3]u32 {
    if (points.len < 4 or points.len > 512) return null;
    const lift = planarity.deviation(points, &.{});
    if (lift.lower_bound <= precision * (1 + 1e-10)) return null;
    _ = vec.newellUnitNormal(points) orelse return null;
    const projection = try projectRings2d(alloc, points, &.{});
    defer alloc.free(projection.pts3);
    defer alloc.free(projection.pts2);
    defer alloc.free(projection.hole_lens);
    const p = projection.pts2;
    for (p, 0..) |a, i| {
        const b = p[(i + 1) % p.len];
        if (i + 2 >= p.len) break;
        for (i + 2..p.len) |j| {
            if (i == 0 and j + 1 == p.len) continue;
            const c = p[j];
            const d = p[(j + 1) % p.len];
            if (@min(a[0], b[0]) > @max(c[0], d[0]) or @min(c[0], d[0]) > @max(a[0], b[0]) or
                @min(a[1], b[1]) > @max(c[1], d[1]) or @min(c[1], d[1]) > @max(a[1], b[1])) continue;
            if (sameSide(a, b, c, d) or sameSide(c, d, a, b)) continue;
            return null;
        }
    }
    var idx: std.ArrayListUnmanaged(u32) = .empty;
    defer idx.deinit(alloc);
    try idx.resize(alloc, p.len);
    for (idx.items, 0..) |*index, i| index.* = @intCast(i);
    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer tris.deinit(alloc);
    if (!try earclip2(alloc, p, &idx, &tris) or tris.items.len != p.len - 2) return null;
    if (p.len == 4) foldQuad(planarity.prefer02(points[0..4]), p[0..4], tris.items);
    flipCaps(p, points, null, tris.items);
    for (tris.items) |t| {
        const area = orient2(p[t[0]], p[t[1]], p[t[2]]);
        if (!std.math.isFinite(area) or area <= face_orientation_epsilon) return null;
    }
    return try tris.toOwnedSlice(alloc);
}

fn sameSide(a: V2, b: V2, c: V2, d: V2) bool {
    const x = orient2(a, b, c);
    const y = orient2(a, b, d);
    return (x < 0 and y < 0) or (x > 0 and y > 0);
}

fn appendPolygonWithBudget(alloc: std.mem.Allocator, verts: *std.ArrayListUnmanaged(tax.Point3), tris: *std.ArrayListUnmanaged([3]u32), points: []const V3, issues: ?*diagnostics.Issues, budget: ?*usize, source: ?*const FailureSource) !void {
    if (points.len < 3) {
        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, 0);
        return;
    }
    if (points.len == 3) {
        const base: u32 = @intCast(verts.items.len);
        try verts.appendSlice(alloc, points);
        try tris.append(alloc, .{ base, base + 1, base + 2 });
        return;
    }
    if (points.len <= 32) {
        var pts2_buf: [32]V2 = undefined;
        var tris_buf: [32][3]u32 = undefined;
        var local_tris: std.ArrayListUnmanaged([3]u32) = undefined;
        if (!try earclipSmallPolygon(alloc, points, &pts2_buf, &tris_buf, &local_tris, budget)) {
            noteFailedRings(issues, source, points, pts2_buf[0..points.len], points.len, &.{});
            return;
        }
        flipCaps(pts2_buf[0..points.len], points, null, local_tris.items);
        const base: u32 = @intCast(verts.items.len);
        try verts.appendSlice(alloc, points);
        try tris.ensureUnusedCapacity(alloc, local_tris.items.len);
        for (local_tris.items) |t| {
            tris.appendAssumeCapacity(.{ base + t[0], base + t[1], base + t[2] });
        }
        return;
    }

    // Project onto the best-fit plane and ear-clip in 2D.
    const proj = try projectRings2d(alloc, points, &.{});
    defer {
        alloc.free(proj.pts3);
        alloc.free(proj.pts2);
        alloc.free(proj.hole_lens);
    }

    var local_idx: std.ArrayListUnmanaged(u32) = .empty;
    defer local_idx.deinit(alloc);
    try local_idx.ensureTotalCapacity(alloc, points.len);
    for (0..points.len) |i| local_idx.appendAssumeCapacity(@intCast(i));

    var local_tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer local_tris.deinit(alloc);
    const complete = try earclip2Budgeted(alloc, proj.pts2, &local_idx, &local_tris, budget);
    // A partial triangulation is worse than dropping a malformed face: it
    // leaves an apparently valid but open mesh. Do not publish any vertices or
    // triangles unless the complete polygon was consumed.
    if (!complete) {
        noteFailedRings(issues, source, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens);
        return;
    }
    flipCaps(proj.pts2, proj.pts3, null, local_tris.items);

    const base: u32 = @intCast(verts.items.len);
    try verts.appendSlice(alloc, proj.pts3);
    try tris.ensureUnusedCapacity(alloc, local_tris.items.len);
    for (local_tris.items) |t| {
        tris.appendAssumeCapacity(.{ base + t[0], base + t[1], base + t[2] });
    }
}

const face_orientation_epsilon = 1e-18;

fn orient2(a: V2, b: V2, c: V2) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn pointInTri2(p: V2, a: V2, b: V2, c: V2, epsilon: f64) bool {
    const o1 = orient2(a, b, p);
    const o2 = orient2(b, c, p);
    const o3 = orient2(c, a, p);
    const has_neg = (o1 < -epsilon) or (o2 < -epsilon) or (o3 < -epsilon);
    const has_pos = (o1 > epsilon) or (o2 > epsilon) or (o3 > epsilon);
    return !(has_neg and has_pos);
}

fn earclip2(
    alloc: std.mem.Allocator,
    pts2: []const V2,
    idx: *std.ArrayListUnmanaged(u32),
    out_tris: *std.ArrayListUnmanaged([3]u32),
) !bool {
    return earclip2Budgeted(alloc, pts2, idx, out_tris, null);
}

fn earclip2Budgeted(
    alloc: std.mem.Allocator,
    pts2: []const V2,
    idx: *std.ArrayListUnmanaged(u32),
    out_tris: *std.ArrayListUnmanaged([3]u32),
    work_left: ?*usize,
) !bool {
    return earclip2WithPolicy(alloc, pts2, idx, out_tris, work_left);
}

fn earclip2WithPolicy(alloc: std.mem.Allocator, pts2: []const V2, idx: *std.ArrayListUnmanaged(u32), out_tris: *std.ArrayListUnmanaged([3]u32), work_left: ?*usize) !bool {
    return earclipPass(alloc, pts2, idx, out_tris, work_left, work_left == null);
}

fn earclipPass(alloc: std.mem.Allocator, pts2: []const V2, idx: *std.ArrayListUnmanaged(u32), out_tris: *std.ArrayListUnmanaged([3]u32), work_left: ?*usize, prefer_robust: bool) !bool {
    const tri_start = out_tris.items.len;
    // Ensure CCW so ear tips have positive orientation. Area is taken in
    // current `idx` order (pts2 itself may be a larger pool).
    const signed_area = blk: {
        var a: f64 = 0;
        const n = idx.items.len;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const p = pts2[idx.items[i]];
            const q = pts2[idx.items[(i + 1) % n]];
            a += p[0] * q[1] - q[0] * p[1];
        }
        break :blk 0.5 * a;
    };
    if (signed_area < 0) {
        var a: usize = 0;
        var b: usize = idx.items.len;
        while (a + 1 < b) {
            b -= 1;
            const tmp = idx.items[a];
            idx.items[a] = idx.items[b];
            idx.items[b] = tmp;
            a += 1;
        }
    }

    // On subdivided straight sides, a rotation can make collinear points
    // appear to form an ear, or put one just outside a proposed diagonal.
    // Prefer robust ears without moving or removing perimeter vertices.
    // Budgeted hole cuts first try the historical order, then retry with slack.
    var edge_slack = if (prefer_robust) @abs(signed_area) * 1e-10 else 0;
    var guard: usize = 0;
    const guard_max = idx.items.len * idx.items.len + 8;
    while (idx.items.len > 3 and guard < guard_max) : (guard += 1) {
        var clipped = false;
        var i: usize = 0;
        while (i < idx.items.len) : (i += 1) {
            const n = idx.items.len;
            const i_prev = (i + n - 1) % n;
            const i_next = (i + 1) % n;
            const ia = idx.items[i_prev];
            const ib = idx.items[i];
            const ic = idx.items[i_next];
            const a = pts2[ia];
            const b = pts2[ib];
            const c = pts2[ic];
            if (work_left) |left| {
                if (left.* == 0) return error.GeometryTooLarge;
                left.* -= 1;
            }
            // Reflex vertex → not an ear.
            if (orient2(a, b, c) <= @max(face_orientation_epsilon, edge_slack)) continue;

            if (work_left) |left| {
                if (n > left.*) return error.GeometryTooLarge;
                left.* -= n;
            }
            // Any other vertex inside triangle → not an ear. Skip points that
            // coincide with a/b/c — hole bridges duplicate the bridge endpoints
            // and those duplicates would otherwise reject every ear.
            var inside = false;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                if (k == i_prev or k == i or k == i_next) continue;
                const pk = pts2[idx.items[k]];
                if (vec.distance2(pk, a) < 1e-12 or vec.distance2(pk, b) < 1e-12 or vec.distance2(pk, c) < 1e-12) continue;
                if (pointInTri2(pk, a, b, c, edge_slack)) {
                    inside = true;
                    break;
                }
            }
            if (inside) continue;
            try out_tris.append(alloc, .{ ia, ib, ic });
            _ = idx.orderedRemove(i);
            clipped = true;
            break;
        }
        if (!clipped) {
            if (edge_slack == 0) break;
            // A real thin feature may have no other valid diagonal.
            edge_slack = 0;
        }
    }
    if (idx.items.len == 3) {
        try out_tris.append(alloc, .{ idx.items[0], idx.items[1], idx.items[2] });
        try relaxDiagonals2(alloc, pts2, out_tris.items[tri_start..]);
        return true;
    }
    return false;
}

/// Swap interior diagonals towards a Delaunay triangulation so collinear or
/// nearly-collinear corners along a straight side do not leave zero-area
/// slivers that collapse or flip under f32 placement.
fn relaxDiagonals2(alloc: std.mem.Allocator, points: []const V2, tris: [][3]u32) !void {
    if (tris.len < 2) return;
    const none = std.math.maxInt(u32);
    const count = std.math.mul(usize, 3, tris.len) catch return error.GeometryTooLarge;
    if (count >= none) return error.GeometryTooLarge;
    const Side = struct { ends: u64, edge: u32 };
    const stack_edges = 96;
    var twins_buf: [stack_edges]u32 = undefined;
    var queued_buf: [stack_edges]bool = undefined;
    var pending_buf: [stack_edges]u32 = undefined;
    var sides_buf: [stack_edges]Side = undefined;

    const use_heap = count > stack_edges;
    const twins = if (use_heap) try alloc.alloc(u32, count) else twins_buf[0..count];
    defer if (use_heap) alloc.free(twins);
    @memset(twins, none);
    const queued = if (use_heap) try alloc.alloc(bool, count) else queued_buf[0..count];
    defer if (use_heap) alloc.free(queued);
    @memset(queued, false);
    const pending = if (use_heap) try alloc.alloc(u32, count) else pending_buf[0..count];
    defer if (use_heap) alloc.free(pending);
    var pending_len: usize = 0;

    {
        const sides = if (use_heap) try alloc.alloc(Side, count) else sides_buf[0..count];
        defer if (use_heap) alloc.free(sides);
        for (sides, 0..) |*side, e| {
            const a = tris[e / 3][e % 3];
            const b = tris[e / 3][(e + 1) % 3];
            side.* = .{ .ends = @as(u64, @min(a, b)) << 32 | @max(a, b), .edge = @intCast(e) };
        }
        std.mem.sortUnstable(Side, sides, {}, struct {
            fn before(_: void, p: Side, q: Side) bool {
                return p.ends < q.ends;
            }
        }.before);
        var start: usize = 0;
        while (start < count) {
            var end = start + 1;
            while (end < count and sides[end].ends == sides[start].ends) end += 1;
            const same = sides[start..end];
            start = end;
            if (same.len != 2) continue;
            const e = same[0].edge;
            const f = same[1].edge;
            if (tris[e / 3][e % 3] == tris[f / 3][f % 3]) continue;
            twins[e] = f;
            twins[f] = e;
            pending[pending_len] = e;
            pending_len += 1;
            queued[e] = true;
        }
    }

    var swaps_left = @min(tris.len *| tris.len, 64 *| tris.len);
    while (pending_len != 0) {
        pending_len -= 1;
        const e = pending[pending_len];
        queued[e] = false;
        const f = twins[e];
        if (f == none) continue;
        const i = e / 3;
        const j = f / 3;
        const a = tris[i][e % 3];
        const b = tris[i][(e + 1) % 3];
        const c = tris[i][(e + 2) % 3];
        const d = tris[j][(f + 2) % 3];
        if (!insideCircle2(points[a], points[b], points[c], points[d]) or
            orient2(points[a], points[d], points[c]) <= face_orientation_epsilon or
            orient2(points[d], points[b], points[c]) <= face_orientation_epsilon) continue;
        if (swaps_left == 0) return;
        swaps_left -= 1;
        const bc = twins[3 * i + (e + 1) % 3];
        const ca = twins[3 * i + (e + 2) % 3];
        const ad = twins[3 * j + (f + 1) % 3];
        const db = twins[3 * j + (f + 2) % 3];
        tris[i] = .{ a, d, c };
        tris[j] = .{ d, b, c };
        twins[3 * i + 1] = 3 * j + 2;
        twins[3 * j + 2] = 3 * i + 1;
        for ([_]u32{ 3 * i, 3 * i + 2, 3 * j, 3 * j + 1 }, [_]u32{ ad, ca, db, bc }) |edge, twin| {
            twins[edge] = twin;
            if (twin == none) continue;
            twins[twin] = edge;
            if (queued[edge]) continue;
            queued[edge] = true;
            pending[pending_len] = edge;
            pending_len += 1;
        }
    }
}

fn insideCircle2(a: V2, b: V2, c: V2, d: V2) bool {
    var m: [3][3]f64 = undefined;
    var size: f64 = 0;
    for ([_]V2{ a, b, c }, &m) |p, *row| {
        const x = p[0] - d[0];
        const y = p[1] - d[1];
        row.* = .{ x, y, x * x + y * y };
        size = @max(size, row[2]);
    }
    return vec.dot(m[0], vec.cross(m[1], m[2])) > 1e-5 * size * size;
}

test "faceted cuts preserve subdivided edges without clipping sliver ears" {
    // The first ordering starts at a corner whose diagonal nearly coincides
    // with the opposite edge. The second starts on the subdivided edge.
    const ring = [_]V3{
        .{ 0, 2, 0 },      .{ 0, 0, 0 },      .{ 1, -1e-12, 0 },
        .{ 2, -1e-12, 0 }, .{ 3, -1e-12, 0 }, .{ 4, 0, 0 },
    };
    for (0..ring.len) |start| {
        var points: [ring.len]V3 = undefined;
        for (&points, 0..) |*p, i| p.* = ring[(start + i) % ring.len];
        var projected: [32]V2 = undefined;
        var storage: [32][3]u32 = undefined;
        var triangles: std.ArrayListUnmanaged([3]u32) = undefined;
        try std.testing.expect(try earclipSmallPolygon(std.testing.allocator, &points, &projected, &storage, &triangles, null));
        try std.testing.expectEqual(ring.len - 2, triangles.items.len);
        var edges: [ring.len][ring.len]i8 = @splat(@splat(0));
        for (triangles.items) |t| {
            try std.testing.expect(orient2(projected[t[0]], projected[t[1]], projected[t[2]]) > 1);
            for (t, 0..) |a, i| {
                const b = t[(i + 1) % 3];
                edges[a][b] += 1;
                edges[b][a] -= 1;
            }
        }
        for (0..ring.len) |i| try std.testing.expectEqual(1, edges[i][(i + 1) % ring.len]);
    }
}

// Every ring edge once, every diagonal twice, and no cap left behind.
fn expectSoundCut(points: []const V3, tris: []const [3]u32) !void {
    try std.testing.expectEqual(points.len - 2, tris.len);
    var edges: [16][16]i8 = @splat(@splat(0));
    for (tris) |t| {
        var longest: f64 = 0;
        for (t, 0..) |a, i| {
            const b = t[(i + 1) % 3];
            edges[a][b] += 1;
            longest = @max(longest, vec.distance(points[a], points[b]));
        }
        const n = vec.cross(vec.sub(points[t[1]], points[t[0]]), vec.sub(points[t[2]], points[t[0]]));
        try std.testing.expect(vec.length(n) > 1e-5 * longest * longest);
    }
    for (0..points.len) |a| for (0..points.len) |b| {
        const ring = b == (a + 1) % points.len;
        const reverse = a == (b + 1) % points.len;
        try std.testing.expect(edges[a][b] <= 1);
        if (ring) try std.testing.expectEqual(1, edges[a][b]) else if (reverse) try std.testing.expectEqual(0, edges[a][b]) else try std.testing.expectEqual(edges[a][b], edges[b][a]);
    };
}

test "exported rings with almost straight corners leave no cap" {
    const alloc = std.testing.allocator;
    // schependomlaan #804065
    var ring = [_]V3{
        .{ 44.9999773423, 150.000301257, -52.0000054185 }, .{ 0, 150.000301257, -52.0000054185 },
        .{ 0, 250.000301257, -52.0000054185 },             .{ 44.9999773423, 250.000301257, -52.0000054185 },
        .{ 44.9999773423, 209.999454092, -52.0000054185 }, .{ 3999.99966548, 210.000099139, -52.0000054185 },
        .{ 3999.99968114, 114.000450015, -52.0000054185 }, .{ 3951.99973297, 114.000450015, -52.0000054185 },
        .{ 3951.99973297, 110.000091311, -52.0000054185 }, .{ 44.9999854972, 109.999454092, -52.0000054185 },
    };
    for (&ring) |*p| p.* = vec.scale(p.*, 1e-3);
    // school #1058137, lifted off its plane by 0.4 nm
    var quad = [_]V3{
        .{ -250.119934170407, 0.00164004297671843, 90.2413681667432 }, .{ -242.556197547913, -58.6505261421204, 64.1716825962067 },
        .{ -242.564318418503, -58.6504443883896, 73.2765183806419 },   .{ -242.57243853506, -58.6503620792763, 82.381356609572 },
    };
    for (&quad) |*p| p.* = vec.scale(p.*, 1e-3);
    for ([_][]V3{ &ring, &quad }) |points| {
        for (0..2) |_| {
            for (0..points.len) |_| {
                var tris: std.ArrayListUnmanaged([3]u32) = .empty;
                defer tris.deinit(alloc);
                const indices = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
                const fold: ?bool = if (points.len == 4) planarity.prefer02(points[0..4]) else null;
                // The source is only read to explain a failed ring.
                const failure = try appendIndexedPolygon(alloc, points, indices[0..points.len], &tris, true, false, undefined, 0, fold);
                try std.testing.expectEqual(null, failure);
                try expectSoundCut(points, tris.items);
                std.mem.rotate(V3, points, 1);
            }
            std.mem.reverse(V3, points);
        }
    }
}

fn projectRings2d(
    alloc: std.mem.Allocator,
    outer: []const V3,
    holes: []const []const V3,
) !struct { pts3: []V3, pts2: []V2, outer_len: usize, hole_lens: []usize } {
    const n = vec.newellUnitNormal(outer) orelse .{ 0, 0, 1 };
    // Build an orthonormal tangent basis.
    const axis: V3 = if (@abs(n[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const u = vec.normalize(vec.cross(axis, n)) orelse .{ 1, 0, 0 };
    const v = vec.cross(n, u);

    var total: usize = outer.len;
    for (holes) |h| total += h.len;
    var pts3 = try alloc.alloc(V3, total);
    errdefer alloc.free(pts3);
    var pts2 = try alloc.alloc(V2, total);
    errdefer alloc.free(pts2);
    var hole_lens = try alloc.alloc(usize, holes.len);
    errdefer alloc.free(hole_lens);

    var o: usize = 0;
    for (outer) |p| {
        pts3[o] = p;
        pts2[o] = .{ vec.dot(vec.sub(p, outer[0]), u), vec.dot(vec.sub(p, outer[0]), v) };
        o += 1;
    }
    for (holes, 0..) |h, hi| {
        hole_lens[hi] = h.len;
        for (h) |p| {
            pts3[o] = p;
            pts2[o] = .{ vec.dot(vec.sub(p, outer[0]), u), vec.dot(vec.sub(p, outer[0]), v) };
            o += 1;
        }
    }
    return .{ .pts3 = pts3, .pts2 = pts2, .outer_len = outer.len, .hole_lens = hole_lens };
}

// Every successfully clipped ear scans the current ring length. The stitched
// ring for one hole has outer + hole + 2 vertices; the final triangle does not
// incur a scan. Use this lower bound to avoid an inevitably exhausted scan.
fn pairedEarBudgetExceeded(outer_len: usize, hole_len: usize) bool {
    const count = std.math.add(usize, outer_len, hole_len) catch return true;
    const ring_len = std.math.add(usize, count, 2) catch return true;
    const next = std.math.add(usize, ring_len, 1) catch return true;
    const product = std.math.mul(usize, ring_len, next) catch return true;
    return product / 2 - 6 > bridge_holes.max_work;
}

// Return true when the face was handled, including a diagnosed invalid face;
// false means the bounded certified-strip optimization could not prove it.
fn appendCertifiedPair(
    alloc: std.mem.Allocator,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    pts3: []const V3,
    pts2: []const V2,
    outer_len: usize,
    hole_lens: []const usize,
    issues: ?*diagnostics.Issues,
    source: ?*const FailureSource,
) !bool {
    const paired = bridge_holes.triangulatePaired(face_orientation_epsilon, alloc, pts2, outer_len, hole_lens) catch |err| switch (err) {
        error.InvalidPolygon => {
            noteFailedRings(issues, source, pts3, pts2, outer_len, hole_lens);
            return true;
        },
        error.MeshTooLarge => return error.GeometryTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
    } orelse return false;
    defer alloc.free(paired);
    const vertex_count = std.math.add(usize, verts.items.len, pts3.len) catch return error.GeometryTooLarge;
    if (vertex_count > std.math.maxInt(u32)) return error.GeometryTooLarge;
    const triangle_count = std.math.add(usize, tris.items.len, paired.len) catch return error.GeometryTooLarge;
    try verts.ensureTotalCapacity(alloc, vertex_count);
    try tris.ensureTotalCapacity(alloc, triangle_count);
    const base: u32 = @intCast(verts.items.len);
    for (pts3) |point| verts.appendAssumeCapacity(point);
    for (paired) |tri| tris.appendAssumeCapacity(.{ base + tri[0], base + tri[1], base + tri[2] });
    return true;
}

/// A face whose holes cost the bridge search too much.
fn appendManyHoles(alloc: std.mem.Allocator, verts: *std.ArrayListUnmanaged(tax.Point3), tris: *std.ArrayListUnmanaged([3]u32), outer: []const V3, holes: []const []const V3, pts3: []const V3, pts2: []const V2, hole_lens: []const usize, issues: ?*diagnostics.Issues, source: ?*const FailureSource) !void {
    // Near the face, storage rounding is as small as in the finished mesh.
    const cut = @import("face_triangulation.zig").triangulateRings(alloc, outer, holes, outer[0], vec.newellUnitNormal(outer) orelse .{ 0, 0, 1 }) catch |err| switch (err) {
        error.InvalidPolygon => return noteFailedRings(issues, source, pts3, pts2, outer.len, hole_lens),
        error.MeshTooLarge => return error.GeometryTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer alloc.free(cut);
    const base: u32 = @intCast(verts.items.len);
    try verts.appendSlice(alloc, pts3);
    for (cut) |t| try tris.append(alloc, .{ base + t[0], base + t[1], base + t[2] });
}

/// Cut rings on which ear clipping got stuck. Rounding in the projection can
/// give the corners along a subdivided straight side signs that contradict each
/// other, until no ear is left. The exact cut reads the signs from stored
/// coordinates. False means that the rings do not bound an area.
fn appendStuckRings(
    out_alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    outer: []const V3,
    holes: []const []const V3,
    indices: []const u32,
    tris: *std.ArrayListUnmanaged([3]u32),
) error{OutOfMemory}!bool {
    const normal = vec.newellUnitNormal(outer) orelse return false;
    const cut = @import("face_triangulation.zig").triangulateRings(scratch, outer, holes, outer[0], normal) catch |err| switch (err) {
        error.InvalidPolygon, error.MeshTooLarge => return false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    try tris.ensureUnusedCapacity(out_alloc, cut.len);
    for (cut) |t| tris.appendAssumeCapacity(.{ indices[t[0]], indices[t[1]], indices[t[2]] });
    return true;
}

/// Triangulate an already-indexed polygonal ring (no holes) directly into `tris`
/// without duplicating vertices in `verts`. Uses stack buffers for <=32 vertices
/// and a resettable per-face scratch arena for larger rings.
fn appendPolygonalIndexedRing(
    out_alloc: std.mem.Allocator,
    face_scratch: *std.heap.ArenaAllocator,
    verts: []const tax.Point3,
    outer_indices: []const u32,
    outer_points: *std.ArrayListUnmanaged(V3),
    tris: *std.ArrayListUnmanaged([3]u32),
    issues: ?*diagnostics.Issues,
    source: ?*const FailureSource,
) !void {
    if (outer_indices.len < 3) {
        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, 0);
        return;
    }
    if (outer_indices.len == 3) {
        try tris.append(out_alloc, .{ outer_indices[0], outer_indices[1], outer_indices[2] });
        return;
    }
    try outer_points.resize(out_alloc, outer_indices.len);
    for (outer_indices, outer_points.items) |vi, *pt| pt.* = verts[vi];
    const points = outer_points.items;
    const deviation: planarity.Deviation = if (issues != null or points.len == 4) planarity.deviation(points, &.{}) else .{};
    const fold = points.len == 4 and deviation.maximum > 0;
    const prefer_02 = fold and planarity.prefer02(points[0..4]);
    if (source) |src| if (src.transform) |matrix| if (!matrix.isIdentity()) {
        for (points) |*p| p.* = matrix.transformPoint(p.*);
    };
    const start = tris.items.len;
    defer if (tris.items.len > start) {
        if (issues) |observed| observed.face_deviation.merge(deviation);
    };
    if (points.len <= 32) {
        var pts2_buf: [32]V2 = undefined;
        var tris_buf: [32][3]u32 = undefined;
        var local_tris: std.ArrayListUnmanaged([3]u32) = undefined;
        if (!try earclipSmallPolygon(face_scratch.allocator(), points, &pts2_buf, &tris_buf, &local_tris, null)) {
            defer _ = face_scratch.reset(.retain_capacity);
            if (!try appendStuckRings(out_alloc, face_scratch.allocator(), points, &.{}, outer_indices, tris))
                noteFailedRings(issues, source, points, pts2_buf[0..points.len], points.len, &.{});
            return;
        }
        if (fold) {
            foldQuad(prefer_02, pts2_buf[0..4], local_tris.items);
        } else if (points.len == 4) stabilizePlanarQuad(pts2_buf[0..4], local_tris.items);
        flipCaps(pts2_buf[0..points.len], points, null, local_tris.items);
        try tris.ensureUnusedCapacity(out_alloc, local_tris.items.len);
        for (local_tris.items) |t| {
            tris.appendAssumeCapacity(.{ outer_indices[t[0]], outer_indices[t[1]], outer_indices[t[2]] });
        }
        return;
    }

    defer _ = face_scratch.reset(.retain_capacity);
    const scratch = face_scratch.allocator();
    const proj = try projectRings2d(scratch, points, &.{});
    var local_idx: std.ArrayListUnmanaged(u32) = .empty;
    try local_idx.ensureTotalCapacity(scratch, points.len);
    for (0..points.len) |i| local_idx.appendAssumeCapacity(@intCast(i));
    var local_tris: std.ArrayListUnmanaged([3]u32) = .empty;
    const complete = try earclip2Budgeted(scratch, proj.pts2, &local_idx, &local_tris, null);
    if (!complete) {
        if (!try appendStuckRings(out_alloc, scratch, points, &.{}, outer_indices, tris))
            noteFailedRings(issues, source, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens);
        return;
    }
    flipCaps(proj.pts2, proj.pts3, null, local_tris.items);
    try tris.ensureUnusedCapacity(out_alloc, local_tris.items.len);
    for (local_tris.items) |t| {
        tris.appendAssumeCapacity(.{ outer_indices[t[0]], outer_indices[t[1]], outer_indices[t[2]] });
    }
}

/// Triangulate an already-indexed polygon with holes directly into `tris`,
/// running all temporary projection/bridging/ear-clipping buffers inside a
/// resettable per-face scratch arena so large polygonal face sets never retain
/// per-face allocations in the product scratch arena.
fn appendPolygonalIndexedWithHoles(
    out_alloc: std.mem.Allocator,
    face_scratch: *std.heap.ArenaAllocator,
    outer_points: []const V3,
    outer_indices: []const u32,
    hole_points: []const []const V3,
    hole_indices: []const []const u32,
    tris: *std.ArrayListUnmanaged([3]u32),
    issues: ?*diagnostics.Issues,
    source: ?*const FailureSource,
) !void {
    defer _ = face_scratch.reset(.retain_capacity);
    const scratch = face_scratch.allocator();
    const proj = try projectRings2d(scratch, outer_points, hole_points);
    const all_indices = try scratch.alloc(u32, proj.pts3.len);
    var offset: usize = 0;
    @memcpy(all_indices[0..outer_indices.len], outer_indices);
    offset += outer_indices.len;
    for (hole_indices) |hi| {
        @memcpy(all_indices[offset..][0..hi.len], hi);
        offset += hi.len;
    }

    const emitPaired = struct {
        fn run(
            o_alloc: std.mem.Allocator,
            s_alloc: std.mem.Allocator,
            out_tris: *std.ArrayListUnmanaged([3]u32),
            pts3: []const V3,
            pts2: []const V2,
            o_len: usize,
            h_lens: []const usize,
            indices: []const u32,
            iss: ?*diagnostics.Issues,
            src: ?*const FailureSource,
        ) !bool {
            const paired = bridge_holes.triangulatePaired(face_orientation_epsilon, s_alloc, pts2, o_len, h_lens) catch |err| switch (err) {
                error.InvalidPolygon => {
                    noteFailedRings(iss, src, pts3, pts2, o_len, h_lens);
                    return true;
                },
                error.MeshTooLarge => return error.GeometryTooLarge,
                error.OutOfMemory => return error.OutOfMemory,
            } orelse return false;
            const triangle_count = std.math.add(usize, out_tris.items.len, paired.len) catch return error.GeometryTooLarge;
            try out_tris.ensureTotalCapacity(o_alloc, triangle_count);
            for (paired) |tri| out_tris.appendAssumeCapacity(.{ indices[tri[0]], indices[tri[1]], indices[tri[2]] });
            return true;
        }
    }.run;

    const emitMany = struct {
        fn run(
            o_alloc: std.mem.Allocator,
            s_alloc: std.mem.Allocator,
            out_tris: *std.ArrayListUnmanaged([3]u32),
            o_pts: []const V3,
            h_pts: []const []const V3,
            pts3: []const V3,
            pts2: []const V2,
            h_lens: []const usize,
            indices: []const u32,
            iss: ?*diagnostics.Issues,
            src: ?*const FailureSource,
        ) !void {
            const cut = @import("face_triangulation.zig").triangulateRings(s_alloc, o_pts, h_pts, o_pts[0], vec.newellUnitNormal(o_pts) orelse .{ 0, 0, 1 }) catch |err| switch (err) {
                error.InvalidPolygon => return noteFailedRings(iss, src, pts3, pts2, o_pts.len, h_lens),
                error.MeshTooLarge => return error.GeometryTooLarge,
                error.OutOfMemory => return error.OutOfMemory,
            };
            try out_tris.ensureUnusedCapacity(o_alloc, cut.len);
            for (cut) |t| out_tris.appendAssumeCapacity(.{ indices[t[0]], indices[t[1]], indices[t[2]] });
        }
    }.run;

    if (hole_points.len == 1 and pairedEarBudgetExceeded(proj.outer_len, proj.hole_lens[0])) {
        if (try emitPaired(out_alloc, scratch, tris, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens, all_indices, issues, source)) return;
        return error.GeometryTooLarge;
    }

    const ring = bridge_holes.buildMapping(face_orientation_epsilon, scratch, proj.pts2, proj.outer_len, proj.hole_lens) catch |err| switch (err) {
        error.InvalidPolygon => {
            if (try @import("face_triangulation.zig").pinched(scratch, outer_points, hole_points, proj.pts2, proj.hole_lens)) |cut| {
                try tris.ensureUnusedCapacity(out_alloc, cut.len);
                for (cut) |t| tris.appendAssumeCapacity(.{ all_indices[t[0]], all_indices[t[1]], all_indices[t[2]] });
                return;
            }
            noteFailedRings(issues, source, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens);
            return;
        },
        error.MeshTooLarge => {
            if (hole_points.len == 1 and try emitPaired(out_alloc, scratch, tris, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens, all_indices, issues, source)) return;
            return emitMany(out_alloc, scratch, tris, outer_points, hole_points, proj.pts3, proj.pts2, proj.hole_lens, all_indices, issues, source);
        },
        error.OutOfMemory => return error.OutOfMemory,
    };

    var local_tris: std.ArrayListUnmanaged([3]u32) = .empty;
    const pts2_ring = try scratch.alloc(V2, ring.len);
    var local_idx: std.ArrayListUnmanaged(u32) = .empty;
    try local_idx.ensureTotalCapacity(scratch, ring.len);
    for (ring, 0..) |rid, li| {
        pts2_ring[li] = proj.pts2[rid];
        local_idx.appendAssumeCapacity(@intCast(li));
    }
    var work_left: usize = bridge_holes.max_work;
    const complete = earclip2WithPolicy(scratch, pts2_ring, &local_idx, &local_tris, &work_left) catch |err| {
        if (err != error.GeometryTooLarge) return err;
        if (hole_points.len == 1 and try emitPaired(out_alloc, scratch, tris, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens, all_indices, issues, source)) return;
        return emitMany(out_alloc, scratch, tris, outer_points, hole_points, proj.pts3, proj.pts2, proj.hole_lens, all_indices, issues, source);
    };
    if (!complete) {
        if (!try appendStuckRings(out_alloc, scratch, outer_points, hole_points, all_indices, tris))
            noteFailedRings(issues, source, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens);
        return;
    }
    flipCaps(pts2_ring, proj.pts3, ring, local_tris.items);

    try tris.ensureUnusedCapacity(out_alloc, local_tris.items.len);
    for (local_tris.items) |t| {
        tris.appendAssumeCapacity(.{ all_indices[ring[t[0]]], all_indices[ring[t[1]]], all_indices[ring[t[2]]] });
    }
}

/// Bridge holes greedily (nearest first — list order tangles multi-hole faces), then ear-clip.
pub fn appendPolygonWithHoles(
    alloc: std.mem.Allocator,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    outer: []const V3,
    holes: []const []const V3,
    issues: ?*diagnostics.Issues,
    source: ?*const FailureSource,
) !void {
    return appendPolygonWithHolesPolicy(alloc, verts, tris, outer, holes, issues, source);
}

// A nearly collinear ear can strand an entire straight side. On failure
// discard the partial cut and prefer robust ears, charging both attempts
// to the original budget. Already successful cuts keep their exact order.
fn clipBridged(alloc: std.mem.Allocator, points: []const V2, indices: *std.ArrayList(u32), tris: *std.ArrayList([3]u32), left: *usize) !bool {
    if (try earclip2WithPolicy(alloc, points, indices, tris, left)) return true;
    tris.clearRetainingCapacity();
    try indices.resize(alloc, points.len);
    for (indices.items, 0..) |*index, i| index.* = @intCast(i);
    if (!try earclipPass(alloc, points, indices, tris, left, true)) return false;
    // A retry is only a recovery if even its final ear is a real,
    // forward triangle and the bridges cancel in the signed area.
    var target: f64 = 0;
    for (points, 0..) |p, i| target += orient2(points[0], p, points[(i + 1) % points.len]);
    var area: f64 = 0;
    for (tris.items) |t| {
        const twice = orient2(points[t[0]], points[t[1]], points[t[2]]);
        if (!(twice > face_orientation_epsilon)) return false;
        area += twice;
    }
    return std.math.isFinite(area) and @abs(area - @abs(target)) <= area * 1e-10;
}

fn appendPolygonWithHolesPolicy(alloc: std.mem.Allocator, verts: *std.ArrayListUnmanaged(tax.Point3), tris: *std.ArrayListUnmanaged([3]u32), outer: []const V3, holes: []const []const V3, issues: ?*diagnostics.Issues, source: ?*const FailureSource) !void {
    if (outer.len < 3) {
        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, 0);
        return;
    }
    if (holes.len == 0) {
        try appendPolygon(alloc, verts, tris, outer, issues, source);
        return;
    }

    const proj = try projectRings2d(alloc, outer, holes);
    defer {
        alloc.free(proj.pts3);
        alloc.free(proj.pts2);
        alloc.free(proj.hole_lens);
    }

    // Preserve the tie-stable ordinary path; use a certified strip when even
    // the minimum possible ear scans would exceed the work limit.
    if (holes.len == 1 and pairedEarBudgetExceeded(proj.outer_len, proj.hole_lens[0])) {
        if (try appendCertifiedPair(alloc, verts, tris, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens, issues, source)) return;
        return error.GeometryTooLarge;
    }

    // Retain a validated historical bridge, falling back to a visible bridge
    // only when the nearest attachment is obstructed.
    const ring = bridge_holes.buildMapping(face_orientation_epsilon, alloc, proj.pts2, proj.outer_len, proj.hole_lens) catch |err| switch (err) {
        error.InvalidPolygon => {
            noteFailedRings(issues, source, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens);
            return;
        },
        error.MeshTooLarge => {
            if (holes.len == 1 and try appendCertifiedPair(alloc, verts, tris, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens, issues, source)) return;
            return appendManyHoles(alloc, verts, tris, outer, holes, proj.pts3, proj.pts2, proj.hole_lens, issues, source);
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer alloc.free(ring);

    // Ear-clip the bridged ring. Triangles reference indices into pts2/pts3.
    var local_tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer local_tris.deinit(alloc);
    // Build pts2_ring as contiguous 2d coords matching `ring` order, and map
    // earclip's local 0..n-1 indices back to ring's pts3 indices.
    var pts2_ring = try alloc.alloc(V2, ring.len);
    defer alloc.free(pts2_ring);
    var local_idx: std.ArrayListUnmanaged(u32) = .empty;
    defer local_idx.deinit(alloc);
    for (ring, 0..) |rid, li| {
        pts2_ring[li] = proj.pts2[rid];
        try local_idx.append(alloc, @intCast(li));
    }
    var work_left: usize = bridge_holes.max_work;
    const complete = clipBridged(alloc, pts2_ring, &local_idx, &local_tris, &work_left) catch |err| {
        if (err != error.GeometryTooLarge) return err;
        if (holes.len == 1 and try appendCertifiedPair(alloc, verts, tris, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens, issues, source)) return;
        return appendManyHoles(alloc, verts, tris, outer, holes, proj.pts3, proj.pts2, proj.hole_lens, issues, source);
    };
    // Never degrade a void face to its outer ring: that fills the very opening
    // represented by InnerCoordIndices. Keep the output unchanged on failure.
    if (!complete) {
        noteFailedRings(issues, source, proj.pts3, proj.pts2, proj.outer_len, proj.hole_lens);
        return;
    }

    const base: u32 = @intCast(verts.items.len);
    flipCaps(pts2_ring, proj.pts3, ring, local_tris.items);
    for (ring) |rid| try verts.append(alloc, proj.pts3[rid]);
    for (local_tris.items) |t| {
        try tris.append(alloc, .{ base + t[0], base + t[1], base + t[2] });
    }
}

// Keep cuts in call order: the same IFC loop can occur more than once, with
// different orientation or diagnostic context. A replay walks topology again
// to preserve issue order, but only cuts polygons with changed inputs.
const FacetedReplay = struct {
    const Triangle = [3]u32;
    const Polygon = struct { start: usize, end: usize, failure: ?diagnostics.Detail };
    const HoleCut = struct {
        start: usize,
        end: usize,
        issues: diagnostics.Issues,
        limited: bool,
        welded_collapse: bool,
    };

    polygons: std.ArrayListUnmanaged(Polygon) = .empty,
    hole_cuts: std.ArrayListUnmanaged(HoleCut) = .empty,
    changed: std.bit_set.Dynamic = .{},
    previous: ?[]const Triangle = null,
    next_polygon: usize = 0,
    next_hole_cut: usize = 0,

    fn deinit(self: *FacetedReplay, alloc: std.mem.Allocator) void {
        self.polygons.deinit(alloc);
        self.hole_cuts.deinit(alloc);
        self.changed.deinit(alloc);
    }

    fn markChanged(self: *FacetedReplay, alloc: std.mem.Allocator, vertex: u32) !void {
        if (vertex >= self.changed.bit_length) {
            try self.changed.resize(alloc, @max(@as(usize, vertex) + 1, self.changed.bit_length *| 2), false);
        }
        self.changed.set(vertex);
    }

    fn touchesChange(self: *const FacetedReplay, indices: []const u32) bool {
        for (indices) |index| {
            if (index < self.changed.bit_length and self.changed.isSet(index)) return true;
        }
        return false;
    }
};

const FacetedVertexMaps = struct {
    const Representative = struct { id: u64, vertex: u32 };
    const sparse_token = @as(u32, 1) << 31;

    edge_scratch: std.heap.ArenaAllocator.State = .init,
    edge_work: @import("work.zig").Work = .{},
    by_point_id: faceted_vertex_maps.PointIdTable = .{},
    by_position: faceted_vertex_maps.PositionTable = .{},
    split_positions: std.AutoHashMapUnmanaged([6]u32, u32) = .empty,
    sparse_representatives: std.ArrayListUnmanaged(Representative) = .empty,
    origin: V3 = .{ 0, 0, 0 },
    scan_bounds: ?*FacetedBounds = null,
    replay: ?*FacetedReplay = null,
    polygon_indices: std.ArrayListUnmanaged(u32) = .empty,
    polygon_points: std.ArrayListUnmanaged(V3) = .empty,

    fn splitKey(self: *const FacetedVertexMaps, absolute: [3]u32, point: V3, primary: V3) ?[6]u32 {
        if (std.meta.eql(self.origin, @as(V3, @splat(0))) or std.meta.eql(point, primary)) return null;
        const local = facetedPositionKey(vec.sub(point, self.origin));
        const primary_local = facetedPositionKey(vec.sub(primary, self.origin));
        return if (std.meta.eql(local, primary_local)) null else absolute ++ local;
    }

    fn positionIndex(self: *const FacetedVertexMaps, point: V3, verts: []const V3) ?u32 {
        const absolute = facetedPositionKey(point);
        const primary = self.representative(self.by_position.get(absolute) orelse return null).vertex;
        const split = self.splitKey(absolute, point, verts[primary]) orelse return primary;
        return self.representative(self.split_positions.get(split) orelse return null).vertex;
    }

    // Store a source ID in the existing weld slot and let the point-ID table
    // supply its vertex index. Sparse source IDs use out-of-band tokens.
    fn representative(self: *const FacetedVertexMaps, token: u32) Representative {
        if (token >= sparse_token) return self.sparse_representatives.items[token - sparse_token];
        return .{ .id = token, .vertex = self.by_point_id.get(token).? };
    }

    fn setRepresentative(self: *FacetedVertexMaps, alloc: std.mem.Allocator, slot: *u32, exists: bool, id: u64, vertex: u32) !void {
        if (faceted_vertex_maps.PointIdTable.supports(id)) {
            slot.* = @intCast(id);
        } else if (exists and slot.* >= sparse_token) {
            self.sparse_representatives.items[slot.* - sparse_token].id = id;
        } else {
            const index = self.sparse_representatives.items.len;
            if (index >= std.math.maxInt(u32) - sparse_token) return error.OutOfMemory;
            try self.sparse_representatives.append(alloc, .{ .id = id, .vertex = vertex });
            slot.* = sparse_token + @as(u32, @intCast(index));
        }
    }

    fn deinit(self: *FacetedVertexMaps, alloc: std.mem.Allocator) void {
        self.edge_scratch.promote(alloc).deinit();
        self.by_point_id.deinit(alloc);
        self.by_position.deinit(alloc);
        self.split_positions.deinit(alloc);
        self.sparse_representatives.deinit(alloc);
        self.polygon_indices.deinit(alloc);
        self.polygon_points.deinit(alloc);
    }
};

const FacetedBounds = struct {
    low: V3 = @splat(std.math.inf(f64)),
    high: V3 = @splat(-std.math.inf(f64)),

    fn origin(self: *const FacetedBounds) V3 {
        // Entirely distant axes use the midpoint to minimize the largest offset.
        // Keep zero on axes that meet the legacy origin window. A wide item can
        // still run out of relative resolution. RhinoBrepTables mirrors this rule.
        var result: V3 = @splat(0);
        for (self.low, self.high, &result) |low, high, *axis| {
            if (low <= high and (low >= 1024 or high <= -1024)) axis.* = low * 0.5 + high * 0.5;
        }
        return result;
    }

    fn fixedAtZero(self: *const FacetedBounds) bool {
        // Bounds only expand, so these axes can no longer move off zero.
        for (self.low, self.high) |low, high| if (low >= 1024 or high <= -1024) return false;
        return true;
    }

    fn includeRefs(self: *FacetedBounds, file: *const IfcFile, accum: Mat4, refs: anytype) void {
        while (!self.fixedAtZero()) {
            const id = refs.next() orelse break;
            const point = file.cartesianPointAt(id) orelse continue;
            const mapped = accum.transformPoint(point.c);
            for (mapped, &self.low, &self.high) |value, *low, *high| {
                if (!std.math.isFinite(value)) continue;
                low.* = @min(low.*, value);
                high.* = @max(high.*, value);
            }
        }
    }
};

/// Resolve a source point at most once for this faceted item. IFC identity is
/// the cheap primary key; coincident point entities share an item-relative f32
/// position key. Keep the mapped coordinates in f64 for triangulation.
fn internFacetedPointWithSource(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    accum: Mat4,
    point_id: u64,
    maps: *FacetedVertexMaps,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    issues: ?*diagnostics.Issues,
    source_out: ?*V3,
) !?u32 {
    if (maps.by_point_id.get(point_id)) |index| {
        if (source_out) |out| {
            const point = file.cartesianPointAt(point_id) orelse {
                diagnostics.noteDetail(issues, .dropped_topology, if (file.byId(point_id) == null) .missing_reference else .invalid_point, point_id);
                return null;
            };
            out.* = point.c;
        }
        return index;
    }

    const point = file.cartesianPointAt(point_id) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, if (file.byId(point_id) == null) .missing_reference else .invalid_point, point_id);
        return null;
    };
    const transformed = accum.transformPoint(point.c);
    if (source_out) |out| out.* = point.c;
    const absolute = facetedPositionKey(transformed);
    const position = try maps.by_position.getOrPut(alloc, absolute);
    var slot = position.value_ptr;
    var existing = if (position.found_existing) maps.representative(slot.*) else null;
    if (existing) |primary| {
        // Only absolute collisions need a relative comparison. Store the pair
        // for split positions, so this never merges different absolute keys.
        if (maps.splitKey(absolute, transformed, verts.items[primary.vertex])) |key| {
            const split = try maps.split_positions.getOrPut(alloc, key);
            slot = split.value_ptr;
            existing = if (split.found_existing) maps.representative(slot.*) else null;
        }
    }
    const index = if (existing) |known| known.vertex else blk: {
        const next: u32 = @intCast(verts.items.len);
        try verts.append(alloc, transformed);
        break :blk next;
    };
    try maps.by_point_id.put(alloc, point_id, index);
    // The minimum source ID is stable when shells or faces are reordered.
    if (existing == null or point_id < existing.?.id) {
        try maps.setRepresentative(alloc, slot, existing != null, point_id, index);
        if (existing != null and !std.meta.eql(verts.items[index], transformed)) {
            verts.items[index] = transformed;
            if (maps.replay) |replay| {
                if (replay.polygons.items.len != 0) try replay.markChanged(alloc, index);
            }
        }
    }
    return index;
}

fn internFacetedPoint(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    accum: Mat4,
    point_id: u64,
    maps: *FacetedVertexMaps,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    issues: ?*diagnostics.Issues,
) !?u32 {
    return internFacetedPointWithSource(file, alloc, accum, point_id, maps, verts, issues, null);
}

noinline fn sourceLoopFailureRefs(file: *const IfcFile, refs: anytype, transform: Mat4, welded: []const V3) diagnostics.Detail {
    var original: [2048]V3 = undefined;
    var count: usize = 0;
    var changed = false;
    while (refs.next()) |id| {
        if (count == original.len) return .classification_limit;
        const point = file.cartesianPointAt(id) orelse return if (file.byId(id) == null) .missing_reference else .invalid_point;
        original[count] = point.c;
        const mapped = transform.transformPoint(point.c);
        if (count >= welded.len or !std.meta.eql(mapped, welded[count])) changed = true;
        count += 1;
    }
    const detail = failedLoopDetail(original[0..count], &.{}, &.{ .file = file });
    return if (detail == .triangulation_failed and changed) .welded_collapse else detail;
}

fn sourceLoopFailure(file: *const IfcFile, loop_id: u64, transform: Mat4, welded: []const V3) diagnostics.Detail {
    if (file.cursorById(loop_id)) |cursor| {
        var refs = cursor.denseRefList() orelse return .empty_bound;
        const detail = sourceLoopFailureRefs(file, &refs, transform, welded);
        return if (refs.discarded) .non_reference_member else detail;
    }
    if (file.polyLoopAt(loop_id)) |points| {
        var refs: SliceRefIterator = .{ .refs = points };
        return sourceLoopFailureRefs(file, &refs, transform, welded);
    }
    const loop = file.byId(loop_id) orelse return .missing_reference;
    const args = loop.listAt(0) orelse return .empty_bound;
    var refs: MaterializedRefIterator = .{ .args = args };
    return sourceLoopFailureRefs(file, &refs, transform, welded);
}

/// Triangulate a polygon whose vertices have already been interned. The
/// overwhelmingly common triangle case never reaches this generic routine.
fn appendIndexedPolygon(
    alloc: std.mem.Allocator,
    points: []const V3,
    vertex_indices: []const u32,
    tris: *std.ArrayListUnmanaged([3]u32),
    forward: bool,
    report_issues: bool,
    source: *const FailureSource,
    loop_id: u64,
    fold: ?bool,
) !?diagnostics.Detail {
    if (points.len < 3) return .too_few_points;
    if (points.len == 3) {
        try tris.append(alloc, orientFacetedTriangle(.{ vertex_indices[0], vertex_indices[1], vertex_indices[2] }, forward));
        return null;
    }
    if (points.len <= 32) {
        var pts2_buf: [32]V2 = undefined;
        var tris_buf: [32][3]u32 = undefined;
        var local_tris: std.ArrayListUnmanaged([3]u32) = undefined;
        if (!try earclipSmallPolygon(alloc, points, &pts2_buf, &tris_buf, &local_tris, null)) {
            if (report_issues) return sourceLoopFailure(source.file, loop_id, if (source.transform) |matrix| matrix.* else Mat4.identity(), points);
            return null;
        }
        if (fold) |prefer_02| {
            foldQuad(prefer_02, pts2_buf[0..4], local_tris.items);
        } else if (points.len == 4) stabilizePlanarQuad(pts2_buf[0..4], local_tris.items);
        flipCaps(pts2_buf[0..points.len], points, null, local_tris.items);
        try tris.ensureUnusedCapacity(alloc, local_tris.items.len);
        for (local_tris.items) |t| {
            tris.appendAssumeCapacity(orientFacetedTriangle(.{
                vertex_indices[t[0]],
                vertex_indices[t[1]],
                vertex_indices[t[2]],
            }, forward));
        }
        return null;
    }

    const proj = try projectRings2d(alloc, points, &.{});
    defer {
        alloc.free(proj.pts3);
        alloc.free(proj.pts2);
        alloc.free(proj.hole_lens);
    }
    var local_idx: std.ArrayListUnmanaged(u32) = .empty;
    defer local_idx.deinit(alloc);
    try local_idx.ensureTotalCapacity(alloc, points.len);
    for (0..points.len) |i| local_idx.appendAssumeCapacity(@intCast(i));

    var local_tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer local_tris.deinit(alloc);
    const complete = try earclip2(alloc, proj.pts2, &local_idx, &local_tris);
    if (!complete) {
        if (report_issues) return sourceLoopFailure(source.file, loop_id, if (source.transform) |matrix| matrix.* else Mat4.identity(), points);
        return null;
    }
    flipCaps(proj.pts2, proj.pts3, null, local_tris.items);
    for (local_tris.items) |t| {
        try tris.append(alloc, orientFacetedTriangle(.{
            vertex_indices[t[0]],
            vertex_indices[t[1]],
            vertex_indices[t[2]],
        }, forward));
    }
    return null;
}

fn orientFacetedTriangle(triangle: [3]u32, forward: bool) [3]u32 {
    return if (forward) triangle else .{ triangle[0], triangle[2], triangle[1] };
}

const MaterializedRefIterator = struct {
    args: []const entity_mod.Argument,
    index: usize = 0,
    issues: ?*diagnostics.Issues = null,

    fn next(self: *MaterializedRefIterator) ?u64 {
        while (self.index < self.args.len) {
            const arg = self.args[self.index];
            self.index += 1;
            switch (arg.value) {
                .ref_ => |id| return id,
                else => {
                    diagnostics.noteDetail(self.issues, .dropped_topology, .non_reference_member, 0);
                    continue;
                },
            }
        }
        return null;
    }
};

const SliceRefIterator = struct {
    refs: []const u64,
    index: usize = 0,

    fn next(self: *SliceRefIterator) ?u64 {
        if (self.index >= self.refs.len) return null;
        defer self.index += 1;
        return self.refs[self.index];
    }
};

fn collectPolyLoopRefs(
    file: *const IfcFile,
    loop_id: u64,
    alloc: std.mem.Allocator,
    accum: Mat4,
    maps: *FacetedVertexMaps,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    refs: anytype,
    forward: bool,
    issues: ?*diagnostics.Issues,
) !void {
    if (maps.scan_bounds) |bounds| return bounds.includeRefs(file, accum, refs);
    const first = refs.next() orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, 0);
        return;
    };
    const second = refs.next() orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, 0);
        return;
    };
    const third = refs.next() orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, 0);
        return;
    };
    const fourth = refs.next();

    // 96%+ of model_6 loops are triangles. Stream those directly: no point-ref
    // list, point list, projection, or per-face allocation.
    if (fourth == null) {
        const a = try internFacetedPoint(file, alloc, accum, first, maps, verts, issues) orelse {
            return;
        };
        const b = try internFacetedPoint(file, alloc, accum, second, maps, verts, issues) orelse {
            return;
        };
        const c = try internFacetedPoint(file, alloc, accum, third, maps, verts, issues) orelse {
            return;
        };
        try tris.append(alloc, orientFacetedTriangle(.{ a, b, c }, forward));
        return;
    }

    const indices = &maps.polygon_indices;
    indices.clearRetainingCapacity();
    const points = &maps.polygon_points;
    points.clearRetainingCapacity();
    var pending: ?u64 = first;
    const staged = [_]u64{ second, third, fourth.? };
    var staged_index: usize = 0;
    while (pending != null) {
        const point_id = pending.?;
        var point: V3 = undefined;
        if (try internFacetedPointWithSource(file, alloc, accum, point_id, maps, verts, issues, &point)) |index| {
            try indices.append(alloc, index);
            try points.append(alloc, point);
        }
        if (staged_index < staged.len) {
            pending = staged[staged_index];
            staged_index += 1;
        } else {
            pending = refs.next();
        }
    }
    const start = tris.items.len;
    const deviation: planarity.Deviation = if (issues != null or points.items.len == 4) planarity.deviation(points.items, &.{}) else .{};
    defer if (tris.items.len > start) {
        if (issues) |observed| observed.face_deviation.merge(deviation);
    };
    if (maps.replay) |replay| {
        if (replay.previous) |previous| {
            const cached = replay.polygons.items[replay.next_polygon];
            replay.next_polygon += 1;
            if (!replay.touchesChange(indices.items)) {
                try tris.appendSlice(alloc, previous[cached.start..cached.end]);
                if (cached.failure) |failure| diagnostics.noteDetail(issues, .dropped_topology, failure, loop_id);
                return;
            }
        }
    }

    const fold = if (points.items.len == 4 and deviation.maximum > 0) planarity.prefer02(points.items[0..4]) else null;
    for (indices.items, points.items) |index, *point| point.* = verts.items[index];
    const failure = try appendIndexedPolygon(alloc, points.items, indices.items, tris, forward, issues != null, &.{ .file = file, .transform = &accum }, loop_id, fold);
    if (failure) |detail| diagnostics.noteDetail(issues, .dropped_topology, detail, loop_id);
    if (maps.replay) |replay| {
        if (replay.previous == null) try replay.polygons.append(alloc, .{ .start = start, .end = tris.items.len, .failure = failure });
    }
}

fn edgeLoopRefs(file: *const IfcFile, alloc: std.mem.Allocator, maps: *FacetedVertexMaps, loop_id: u64, issues: ?*diagnostics.Issues) Error!?[]const u64 {
    const loop = file.byId(loop_id) orelse return null;
    if (!loop.isType("IFCEDGELOOP")) {
        diagnostics.noteDetail(issues, .dropped_topology, .unexpected_type, loop_id);
        return null;
    }
    var scratch = maps.edge_scratch.promote(alloc);
    defer {
        _ = scratch.reset(.retain_capacity);
        maps.edge_scratch = scratch.state;
    }
    return advanced_brep.linearLoopPoints(file, alloc, loop, scratch.allocator(), &maps.edge_work) catch |err| {
        switch (err) {
            error.OutOfMemory, error.GeometryTooLarge => return err,
            error.UnsupportedEntity => diagnostics.noteDetail(issues, .unsupported_item, .unsupported_curve, loop_id),
            error.MalformedGeometry => diagnostics.noteDetail(issues, .dropped_topology, .invalid_attribute, loop_id),
        }
        return null;
    };
}

fn collectPolyLoop(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    loop_id: u64,
    accum: Mat4,
    maps: *FacetedVertexMaps,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    forward: bool,
    issues: ?*diagnostics.Issues,
) !void {
    const diagnostic_context = diagnostics.enter(issues, loop_id);
    defer diagnostics.leave(issues, diagnostic_context);
    if (file.cursorById(loop_id)) |cursor| {
        if (!std.ascii.eqlIgnoreCase(cursor.typeName(), "IFCPOLYLOOP")) {
            const ids = try edgeLoopRefs(file, alloc, maps, loop_id, issues) orelse return;
            defer alloc.free(ids);
            var refs: SliceRefIterator = .{ .refs = ids };
            return collectPolyLoopRefs(file, loop_id, alloc, accum, maps, verts, tris, &refs, forward, issues);
        }
        var refs = cursor.denseRefList() orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, loop_id);
            return;
        };
        defer if (refs.discarded) diagnostics.noteDetail(issues, .dropped_topology, .non_reference_member, loop_id);
        return collectPolyLoopRefs(file, loop_id, alloc, accum, maps, verts, tris, &refs, forward, issues);
    }

    if (file.polyLoopAt(loop_id)) |point_refs| {
        var refs: SliceRefIterator = .{ .refs = point_refs };
        return collectPolyLoopRefs(file, loop_id, alloc, accum, maps, verts, tris, &refs, forward, issues);
    }

    const loop = file.byId(loop_id) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, loop_id);
        return;
    };
    if (!std.ascii.eqlIgnoreCase(loop.type_name, "IFCPOLYLOOP")) {
        const ids = try edgeLoopRefs(file, alloc, maps, loop_id, issues) orelse return;
        defer alloc.free(ids);
        var refs: SliceRefIterator = .{ .refs = ids };
        return collectPolyLoopRefs(file, loop_id, alloc, accum, maps, verts, tris, &refs, forward, issues);
    }
    const args = loop.listAt(0) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, loop_id);
        return;
    };
    var refs: MaterializedRefIterator = .{ .args = args, .issues = issues };
    return collectPolyLoopRefs(file, loop_id, alloc, accum, maps, verts, tris, &refs, forward, issues);
}

// Cursor enums omit dots; eager argument and typed outer-bound enums retain them.
fn faceBoundForward(orientation: ?[]const u8) bool {
    const token = std.mem.trim(u8, orientation orelse return true, ".");
    return !(std.ascii.eqlIgnoreCase(token, "F") or std.ascii.eqlIgnoreCase(token, "FALSE"));
}

const FaceBound = struct { loop_id: u64, forward: bool, outer: bool };

pub fn faceBoundAt(file: *const IfcFile, id: u64) ?FaceBound {
    if (file.cursorById(id)) |cursor| {
        return .{
            .loop_id = cursor.faceBoundLoopRef() orelse return null,
            .forward = faceBoundForward(cursor.enumAt(1)),
            .outer = std.ascii.eqlIgnoreCase(cursor.typeName(), "IFCFACEOUTERBOUND"),
        };
    }
    if (file.faceOuterBoundAt(id)) |bound| return .{
        .loop_id = bound.loop_ref,
        .forward = faceBoundForward(bound.orientation),
        .outer = true,
    };
    const bound = file.byId(id) orelse return null;
    return .{
        .loop_id = if (file.refAt(bound, 0)) |loop| loop.id else return null,
        .forward = faceBoundForward(bound.enumAt(1)),
        .outer = std.ascii.eqlIgnoreCase(bound.type_name, "IFCFACEOUTERBOUND"),
    };
}

fn collectFaceBound(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    bound_id: u64,
    accum: Mat4,
    maps: *FacetedVertexMaps,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    issues: ?*diagnostics.Issues,
) !void {
    const bound = faceBoundAt(file, bound_id) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, bound_id);
        return;
    };
    try collectPolyLoop(file, alloc, bound.loop_id, accum, maps, verts, tris, bound.forward, issues);
}

// One scratch set per shell, retained across faces. In particular the streaming
// single-bound triangle fast path performs no per-face allocation.
const FaceRingScratch = struct {
    const Ring = struct { start: usize, end: usize, loop_id: u64, bound_id: u64 };
    ids: std.ArrayListUnmanaged(u64) = .empty,
    points: std.ArrayListUnmanaged(V3) = .empty,
    rings: std.ArrayListUnmanaged(Ring) = .empty,
    slices: std.ArrayListUnmanaged([]const V3) = .empty,
    cut_verts: std.ArrayListUnmanaged(V3) = .empty,
    cut_tris: std.ArrayListUnmanaged([3]u32) = .empty,
    remap: std.ArrayListUnmanaged(u32) = .empty,

    fn deinit(self: *FaceRingScratch, alloc: std.mem.Allocator) void {
        inline for (@typeInfo(FaceRingScratch).@"struct".field_names) |field| @field(self, field).deinit(alloc);
    }
};

fn collectFaceRingRefs(file: *const IfcFile, alloc: std.mem.Allocator, accum: Mat4, maps: *FacetedVertexMaps, verts: *std.ArrayListUnmanaged(V3), points: *std.ArrayListUnmanaged(V3), refs: anytype, issues: ?*diagnostics.Issues) !void {
    while (refs.next()) |id| {
        // Intern source identities and coincident positions just like the
        // single-bound path. Keep f64 coordinates for triangulation, even when
        // the faceted mesh's f32 welding key coalesces nearby source points.
        var source: V3 = undefined;
        _ = try internFacetedPointWithSource(file, alloc, accum, id, maps, verts, issues, &source) orelse continue;
        if (issues != null) try maps.polygon_points.append(alloc, source);
        try points.append(alloc, accum.transformPoint(source));
    }
}

fn collectFaceRing(file: *const IfcFile, alloc: std.mem.Allocator, loop_id: u64, accum: Mat4, maps: *FacetedVertexMaps, verts: *std.ArrayListUnmanaged(V3), points: *std.ArrayListUnmanaged(V3), issues: ?*diagnostics.Issues) !void {
    const previous = diagnostics.enter(issues, loop_id);
    defer diagnostics.leave(issues, previous);
    if (file.cursorById(loop_id)) |cursor| {
        if (!std.ascii.eqlIgnoreCase(cursor.typeName(), "IFCPOLYLOOP")) {
            const ids = try edgeLoopRefs(file, alloc, maps, loop_id, issues) orelse return;
            defer alloc.free(ids);
            var refs: SliceRefIterator = .{ .refs = ids };
            return collectFaceRingRefs(file, alloc, accum, maps, verts, points, &refs, issues);
        }
        var refs = cursor.denseRefList() orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, loop_id);
            return;
        };
        defer if (refs.discarded) diagnostics.noteDetail(issues, .dropped_topology, .non_reference_member, loop_id);
        return collectFaceRingRefs(file, alloc, accum, maps, verts, points, &refs, issues);
    }
    if (file.polyLoopAt(loop_id)) |point_refs| {
        var refs: SliceRefIterator = .{ .refs = point_refs };
        return collectFaceRingRefs(file, alloc, accum, maps, verts, points, &refs, issues);
    }
    const loop = file.byId(loop_id) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, loop_id);
        return;
    };
    if (!std.ascii.eqlIgnoreCase(loop.type_name, "IFCPOLYLOOP")) {
        const ids = try edgeLoopRefs(file, alloc, maps, loop_id, issues) orelse return;
        defer alloc.free(ids);
        var refs: SliceRefIterator = .{ .refs = ids };
        return collectFaceRingRefs(file, alloc, accum, maps, verts, points, &refs, issues);
    }
    const args = loop.listAt(0) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, loop_id);
        return;
    };
    var refs: MaterializedRefIterator = .{ .args = args, .issues = issues };
    return collectFaceRingRefs(file, alloc, accum, maps, verts, points, &refs, issues);
}

fn facetedPositionKey(point: V3) [3]u32 {
    return .{
        @bitCast(@as(f32, @floatCast(point[0]))),
        @bitCast(@as(f32, @floatCast(point[1]))),
        @bitCast(@as(f32, @floatCast(point[2]))),
    };
}

inline fn facetedRingAreaVector(points: []const V3) V3 {
    if (points.len < 3) return .{ 0, 0, 0 };
    const anchor = points[0];
    var area: V3 = .{ 0, 0, 0 };
    for (points, 0..) |point, i| {
        area = vec.add(area, vec.cross(vec.sub(point, anchor), vec.sub(points[(i + 1) % points.len], anchor)));
    }
    return area;
}

fn facetedRingAreaSquared(points: []const V3) f64 {
    const area = facetedRingAreaVector(points);
    return vec.dot(area, area);
}

const exact_faceted_area = @import("faceted_area.zig");

pub const FacetedFaceCheck = struct {
    rings_survive: bool = false,
    rounded_collapse: bool = false,
};

fn f64PositionKey(point: V3) [3]u64 {
    return .{
        @bitCast(if (point[0] == 0) @as(f64, 0) else point[0]),
        @bitCast(if (point[1] == 0) @as(f64, 0) else point[1]),
        @bitCast(if (point[2] == 0) @as(f64, 0) else point[2]),
    };
}

fn f32Position(point: V3) V3 {
    const key = facetedPositionKey(point);
    return .{ @as(f32, @bitCast(key[0])), @as(f32, @bitCast(key[1])), @as(f32, @bitCast(key[2])) };
}

test "small faceted rings retain their holes in kilometre units" {
    const face = try checkFacetedFace(std.testing.allocator, &.{
        .{ 0, 0, 0 },       .{ 1e-5, 0, 0 },    .{ 1e-5, 1e-5, 0 }, .{ 0, 1e-5, 0 },
        .{ 3e-6, 3e-6, 0 }, .{ 3e-6, 7e-6, 0 }, .{ 7e-6, 7e-6, 0 }, .{ 7e-6, 3e-6, 0 },
    }, &.{ 4, 4 }, true);
    try std.testing.expect(face.rings_survive);
    try std.testing.expect(!face.rounded_collapse);
}

/// Check an unplaced, oriented face using the reader's f64 ring-area check, projection,
/// bridge, and triangulation. A per-bound fallback cannot preserve a hole. The optional
/// display check rounds the same mapped points separately and never affects acceptance.
pub fn checkFacetedFace(alloc: std.mem.Allocator, points: []const V3, lengths: []const u32, check_display: bool) error{ OutOfMemory, InvalidArgument }!FacetedFaceCheck {
    var result: FacetedFaceCheck = .{};
    for (points) |point| {
        for (point) |component| if (!std.math.isFinite(component)) return error.InvalidArgument;
    }
    if (lengths.len == 0 or points.len > std.math.maxInt(u32)) return result;
    const mapped = try alloc.alloc(V3, points.len);
    defer alloc.free(mapped);
    const rounded: []V3 = if (check_display) try alloc.alloc(V3, points.len) else &.{};
    defer if (check_display) alloc.free(rounded);
    var vertices: std.AutoHashMapUnmanaged([3]u64, u32) = .empty;
    defer vertices.deinit(alloc);
    var f64_rejected = false;
    const multiple_bounds = lengths.len > 1;
    for (points, mapped, 0..) |point, *out, i| {
        out.* = Mat4.identity().transformPoint(point);
        const entry = try vertices.getOrPut(alloc, f64PositionKey(out.*));
        if (entry.found_existing) f64_rejected = true;
        entry.value_ptr.* = @intCast(i);
        if (check_display) rounded[i] = f32Position(out.*);
    }

    const holes = try alloc.alloc([]const V3, lengths.len - 1);
    defer alloc.free(holes);
    var offset: usize = 0;
    for (lengths, 0..) |len, i| {
        if (len > mapped.len - offset) return result;
        const ring = mapped[offset..][0..len];
        const area_squared = if (multiple_bounds) facetedRingAreaSquared(ring) else 0;
        const degenerate = multiple_bounds and (area_squared == 0 or !std.math.isFinite(area_squared));
        // Keep checking the later rings for display collapse even if this face
        // cannot reach f64 triangulation.
        if (len < 3 or degenerate) f64_rejected = true;
        if (check_display and !result.rounded_collapse) {
            const rounded_ring = rounded[offset..][0..len];
            const rounded_area = facetedRingAreaSquared(rounded_ring);
            if ((!std.math.isFinite(rounded_area) or
                (multiple_bounds and !degenerate and rounded_area == 0) or
                !exact_faceted_area.hasRoundedArea(rounded_ring)) and exact_faceted_area.hasArea(ring))
            {
                result.rounded_collapse = true;
            }
        }
        if (i > 0) holes[i - 1] = ring;
        offset += len;
    }
    if (f64_rejected or offset != mapped.len) return result;

    var cut_verts: std.ArrayListUnmanaged(V3) = .empty;
    defer cut_verts.deinit(alloc);
    var cut_tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer cut_tris.deinit(alloc);
    appendPolygonWithHolesPolicy(alloc, &cut_verts, &cut_tris, mapped[0..lengths[0]], holes, null, null) catch |err| switch (err) {
        error.GeometryTooLarge => return result,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (cut_tris.items.len == 0) return result;

    const remap = try alloc.alloc(u32, cut_verts.items.len);
    defer alloc.free(remap);
    for (cut_verts.items, remap) |point, *index| index.* = vertices.get(f64PositionKey(point)) orelse return result;
    var edges: std.AutoHashMapUnmanaged([2]u32, u8) = .empty;
    defer edges.deinit(alloc);
    for (cut_tris.items) |tri| {
        if (check_display and !result.rounded_collapse) {
            const a, const b, const c = .{ remap[tri[0]], remap[tri[1]], remap[tri[2]] };
            const rounded_triangle = [_]V3{ rounded[a], rounded[b], rounded[c] };
            if ((!std.math.isFinite(facetedRingAreaSquared(&rounded_triangle)) or !exact_faceted_area.hasRoundedArea(&rounded_triangle)) and
                exact_faceted_area.hasArea(&.{ mapped[a], mapped[b], mapped[c] }))
                result.rounded_collapse = true;
        }
        for (tri, 0..) |index, side| {
            const a = remap[index];
            const b = remap[tri[(side + 1) % 3]];
            if (a == b) return result;
            const entry = try edges.getOrPut(alloc, .{ @min(a, b), @max(a, b) });
            if (!entry.found_existing) entry.value_ptr.* = 0;
            if (entry.value_ptr.* == 2) return result;
            entry.value_ptr.* += 1;
        }
    }
    var first: u32 = 0;
    for (lengths) |len| {
        for (0..len) |i| {
            const a = first + @as(u32, @intCast(i));
            const b = first + @as(u32, @intCast((i + 1) % len));
            const found = edges.fetchRemove(.{ @min(a, b), @max(a, b) }) orelse return result;
            if (found.value != 1) return result;
        }
        first += len;
    }
    var counts = edges.valueIterator();
    while (counts.next()) |count| if (count.* != 2) return result;
    result.rings_survive = true;
    return result;
}

// Stage all rings before publishing triangles. Failed cuts, including bounded
// triangulator work, retain separately triangulated per-bound surfaces. All output
// routes now apply Orientation consistently (including typed outer bounds).
fn collectFaceRings(file: *const IfcFile, alloc: std.mem.Allocator, ids: []const u64, accum: Mat4, maps: *FacetedVertexMaps, verts: *std.ArrayListUnmanaged(tax.Point3), tris: *std.ArrayListUnmanaged([3]u32), scratch: *FaceRingScratch, issues: ?*diagnostics.Issues) !void {
    if (ids.len <= 1 or maps.scan_bounds != null) {
        for (ids) |id| try collectFaceBound(file, alloc, id, accum, maps, verts, tris, issues);
        if (ids.len == 0) diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, 0);
        return;
    }
    scratch.points.clearRetainingCapacity();
    maps.polygon_points.clearRetainingCapacity();
    scratch.rings.clearRetainingCapacity();
    scratch.slices.clearRetainingCapacity();
    scratch.cut_verts.clearRetainingCapacity();
    scratch.cut_tris.clearRetainingCapacity();
    scratch.remap.clearRetainingCapacity();
    var outer_index: usize = 0;
    var outer_count: usize = 0;
    var conflicting_outer_id: u64 = 0;
    var largest: f64 = 0;
    for (ids) |id| {
        const bound = faceBoundAt(file, id) orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, id);
            continue;
        };
        const start = scratch.points.items.len;
        try collectFaceRing(file, alloc, bound.loop_id, accum, maps, verts, &scratch.points, issues);
        const points = scratch.points.items[start..];
        if (!bound.forward) std.mem.reverse(V3, points);
        const magnitude = facetedRingAreaSquared(points);
        if (points.len < 3 or magnitude == 0 or !std.math.isFinite(magnitude)) {
            diagnostics.noteDetail(issues, .dropped_topology, if (points.len < 3) .too_few_points else if (magnitude == 0) .degenerate_ring else .precision_loss, bound.loop_id);
            continue;
        }
        if (bound.outer) {
            outer_count += 1;
            if (outer_count == 2) conflicting_outer_id = id;
        }
        if (bound.outer or (outer_count == 0 and magnitude > largest)) {
            outer_index = scratch.rings.items.len;
            largest = magnitude;
        }
        try scratch.rings.append(alloc, .{ .start = start, .end = scratch.points.items.len, .loop_id = bound.loop_id, .bound_id = id });
    }
    // Multiple surviving explicit outer markers are ambiguous in either order.
    // Diagnose and use the per-bound fallback rather than choosing the last.
    if (outer_count > 1) {
        diagnostics.noteDetail(issues, .face_void_fallback, .multiple_outer_bounds, conflicting_outer_id);
        for (ids) |id| try collectFaceBound(file, alloc, id, accum, maps, verts, tris, issues);
        return;
    }
    if (scratch.rings.items.len == 0) return;
    const deviation: planarity.Deviation = if (issues != null) measured: {
        const raw = maps.polygon_points.items;
        for (scratch.rings.items) |ring| try scratch.slices.append(alloc, raw[ring.start..ring.end]);
        std.mem.swap([]const V3, &scratch.slices.items[0], &scratch.slices.items[outer_index]);
        defer scratch.slices.clearRetainingCapacity();
        break :measured planarity.deviation(scratch.slices.items[0], scratch.slices.items[1..]);
    } else .{};
    for (scratch.rings.items) |ring| try scratch.slices.append(alloc, scratch.points.items[ring.start..ring.end]);
    std.mem.swap([]const V3, &scratch.slices.items[0], &scratch.slices.items[outer_index]);
    // A discarded degenerate hole does not constitute a failed hole cut.
    const has_holes = scratch.slices.items.len > 1;
    const outer_loop = scratch.rings.items[outer_index].loop_id;
    var cut: FacetedReplay.HoleCut = .{
        .start = tris.items.len,
        .end = tris.items.len,
        .issues = .{ .context_id = outer_loop },
        .limited = false,
        .welded_collapse = false,
    };
    const previous = if (maps.replay) |replay| replay.previous else null;
    if (previous) |triangles| {
        const replay = maps.replay.?;
        cut = replay.hole_cuts.items[replay.next_hole_cut];
        replay.next_hole_cut += 1;
        if (issues) |observed| observed.merge(cut.issues);
        if (cut.welded_collapse) diagnostics.noteDetail(issues, .dropped_topology, .welded_collapse, outer_loop);
        if (cut.start != cut.end or cut.welded_collapse) {
            try tris.appendSlice(alloc, triangles[cut.start..cut.end]);
            if (cut.end > cut.start) if (issues) |observed| observed.face_deviation.merge(deviation);
            return;
        }
    } else {
        appendPolygonWithHoles(alloc, &scratch.cut_verts, &scratch.cut_tris, scratch.slices.items[0], scratch.slices.items[1..], if (issues != null) &cut.issues else null, &.{ .file = file, .transform = &accum, .rings = scratch.rings.items, .outer_index = outer_index }) catch |err| switch (err) {
            // appendPolygonWithHoles normalizes bridge MeshTooLarge to this error.
            error.GeometryTooLarge => cut.limited = true,
            else => return err,
        };
        if (issues) |observed| observed.merge(cut.issues);
        if (scratch.cut_tris.items.len != 0) {
            // Source coordinates determine the cut. Remap bridge duplicates and
            // shared points onto the interned mesh vertices.
            for (scratch.cut_verts.items) |point| try scratch.remap.append(alloc, maps.positionIndex(point, verts.items).?);
            for (scratch.cut_tris.items) |tri| {
                const welded: [3]u32 = .{ scratch.remap.items[tri[0]], scratch.remap.items[tri[1]], scratch.remap.items[tri[2]] };
                if (welded[0] == welded[1] or welded[0] == welded[2] or welded[1] == welded[2]) {
                    diagnostics.noteDetail(issues, .dropped_topology, .welded_collapse, outer_loop);
                    cut.welded_collapse = true;
                    continue;
                }
                try tris.append(alloc, welded);
            }
            cut.end = tris.items.len;
            if (cut.end > cut.start) if (issues) |observed| observed.face_deviation.merge(deviation);
        }
        if (maps.replay) |replay| try replay.hole_cuts.append(alloc, cut);
        if (scratch.cut_tris.items.len != 0) return;
    }
    if (has_holes) {
        const cause = cut.issues.modelCause();
        const detail: diagnostics.Detail = if (cut.limited) .resource_limit else if (cause) |c| c.detail else if (cut.issues.cause_count != 0) cut.issues.cause_details[0] else .unspecified;
        const id = if (cause) |c| c.id else outer_loop;
        diagnostics.noteDetail(issues, .face_void_fallback, detail, id);
    }
    // The shared configuration diagnosis already explains this failure.
    // Preserve fallback geometry without restarting a budget per bound.
    for (ids) |id| try collectFaceBound(file, alloc, id, accum, maps, verts, tris, null);
}

fn collectFaceBoundRefs(file: *const IfcFile, alloc: std.mem.Allocator, refs: anytype, accum: Mat4, maps: *FacetedVertexMaps, verts: *std.ArrayListUnmanaged(V3), tris: *std.ArrayListUnmanaged([3]u32), scratch: *FaceRingScratch, issues: ?*diagnostics.Issues) !void {
    if (maps.scan_bounds != null) {
        while (refs.next()) |id| try collectFaceBound(file, alloc, id, accum, maps, verts, tris, null);
        return;
    }
    const first = refs.next() orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, 0);
        return;
    };
    const second = refs.next() orelse return collectFaceBound(file, alloc, first, accum, maps, verts, tris, issues);
    scratch.ids.clearRetainingCapacity();
    try scratch.ids.appendSlice(alloc, &.{ first, second });
    while (refs.next()) |id| try scratch.ids.append(alloc, id);
    try collectFaceRings(file, alloc, scratch.ids.items, accum, maps, verts, tris, scratch, issues);
}

/// Shell faces -> unique verts/tris. Dense topology is streamed directly from
/// source; the triangle fast path performs no per-face allocation.
fn collectShell(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    shell: EntityInstance,
    accum: Mat4,
    maps: *FacetedVertexMaps,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    issues: ?*diagnostics.Issues,
    skip_advanced: bool,
) !void {
    const diagnostic_context = diagnostics.enter(issues, shell.id);
    defer diagnostics.leave(issues, diagnostic_context);
    const faces = shell.listAt(0) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, shell.id);
        return;
    };
    if (faces.len == 0) {
        diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, shell.id);
        return;
    }
    var scratch: FaceRingScratch = .{};
    defer scratch.deinit(alloc);
    for (faces) |f| {
        if (maps.scan_bounds) |bounds| if (bounds.fixedAtZero()) return;
        const face_id = switch (f.value) {
            .ref_ => |id| id,
            else => {
                diagnostics.noteDetail(issues, .dropped_topology, .non_reference_member, shell.id);
                continue;
            },
        };
        if (skip_advanced and faceNeedsAdvanced(file, face_id)) continue;
        const face_context = diagnostics.enter(issues, face_id);
        defer diagnostics.leave(issues, face_context);
        if (file.cursorById(face_id)) |cursor| {
            if (std.ascii.eqlIgnoreCase(cursor.typeName(), "IFCFACE")) {
                var bounds = cursor.denseRefList() orelse {
                    diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, face_id);
                    continue;
                };
                defer if (bounds.discarded) diagnostics.noteDetail(issues, .dropped_topology, .non_reference_member, face_id);
                try collectFaceBoundRefs(file, alloc, &bounds, accum, maps, verts, tris, &scratch, issues);
                continue;
            }
        }
        if (file.faceBoundRefsAt(face_id)) |bound_refs| {
            try collectFaceRings(file, alloc, bound_refs, accum, maps, verts, tris, &scratch, issues);
            continue;
        }
        const face = file.byId(face_id) orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, face_id);
            continue;
        };
        const args = face.listAt(0) orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, 0);
            continue;
        };
        var bounds: MaterializedRefIterator = .{ .args = args, .issues = issues };
        try collectFaceBoundRefs(file, alloc, &bounds, accum, maps, verts, tris, &scratch, issues);
    }
}

fn internTransformedPoint(
    alloc: std.mem.Allocator,
    transform: ?Mat4,
    raw_point: V3,
    positions: *faceted_vertex_maps.PositionTable,
    verts: *std.ArrayListUnmanaged(tax.Point3),
) !u32 {
    const point = if (transform) |matrix| matrix.transformPoint(raw_point) else raw_point;
    const x: f32 = @floatCast(point[0]);
    const y: f32 = @floatCast(point[1]);
    const z: f32 = @floatCast(point[2]);
    const entry = try positions.getOrPut(
        alloc,
        .{ @bitCast(x), @bitCast(y), @bitCast(z) },
    );
    if (!entry.found_existing) {
        if (verts.items.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        entry.value_ptr.* = @intCast(verts.items.len);
        try verts.append(alloc, point);
    }
    return entry.value_ptr.*;
}

fn resolveDenseFaceIndex(one_based: u32, pn_index: ?[]const u32, raw_len: usize) ?usize {
    if (one_based == 0) return null;
    var index: usize = one_based - 1;
    if (pn_index) |mapping_| {
        if (index >= mapping_.len or mapping_[index] == 0) return null;
        index = mapping_[index] - 1;
    }
    return if (index < raw_len) index else null;
}

/// The Flags of an IfcTriangulatedIrregularNetwork: one integer per face.
const Terrain = struct {
    flags: []const entity_mod.Argument = &.{},
    is: bool = false,

    fn read(inst: EntityInstance, issues: ?*diagnostics.Issues) Terrain {
        if (!inst.isType("IFCTRIANGULATEDIRREGULARNETWORK")) return .{};
        // A terrain is a surface: the schema forbids a closed one.
        if (inst.enumAt(2)) |closed| if (std.ascii.eqlIgnoreCase(closed, ".T."))
            diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, inst.id);
        const flags = inst.listAt(5) orelse &.{};
        for (flags) |flag| if (flag.value != .integer) {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, inst.id);
            break;
        };
        return .{ .flags = flags, .is = true };
    }

    /// A negative flag marks a face that only closes a void or a hole of the
    /// terrain, and that applications shall not display.
    fn hides(self: Terrain, face: usize) bool {
        return face < self.flags.len and self.flags[face].value == .integer and self.flags[face].value.integer < 0;
    }

    fn check(self: Terrain, faces: usize, id: u64, issues: ?*diagnostics.Issues) void {
        if (self.is and self.flags.len != faces) diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, id);
    }
};

fn collectSourceTriangulatedFaceSet(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    cursor: EntityCursor,
    id: u64,
    terrain: Terrain,
    transform: ?Mat4,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    issues: ?*diagnostics.Issues,
) !void {
    const point_list_id = cursor.refAt(0) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, 0);
        return;
    };
    const point_cursor = file.cursorById(point_list_id) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, point_list_id);
        return;
    };
    var coordinates = point_cursor.cartesianPointList3DCoordinates() orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, point_list_id);
        return;
    };

    var positions: faceted_vertex_maps.PositionTable = .{};
    defer positions.deinit(alloc);
    var point_indices: std.ArrayListUnmanaged(u32) = .empty;
    defer point_indices.deinit(alloc);
    const est_pts = @min(@as(usize, 1 << 18), (coordinates.text.len - coordinates.pos) / 36);
    if (est_pts > 8) {
        try point_indices.ensureTotalCapacity(alloc, est_pts);
        try verts.ensureTotalCapacity(alloc, verts.items.len + est_pts);
        try positions.ensureTotalCapacity(alloc, est_pts);
    }
    while (coordinates.next()) |raw_point| {
        try point_indices.append(
            alloc,
            try internTransformedPoint(alloc, transform, raw_point, &positions, verts),
        );
    }
    if (point_indices.items.len == 0) {
        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, point_list_id);
        return;
    }

    if (coordinates.discarded) diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, point_list_id);
    const triangle_start = tris.items.len;
    var coord_indices = cursor.triangulatedFaceCoordIndices() orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
        return;
    };
    const est_tris = @min(@as(usize, 1 << 19), (coord_indices.text.len - coord_indices.pos) / 14);
    if (est_tris > 8) try tris.ensureTotalCapacity(alloc, tris.items.len + est_tris);
    while (coord_indices.next()) |raw_triangle| {
        // The ordinal counts malformed triples too, as the flags do.
        if (!terrain.hides(coord_indices.seen - 1)) try tris.append(alloc, raw_triangle);
    }
    terrain.check(coord_indices.seen, id, issues);

    if (coord_indices.discarded) diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
    var pn_indices: std.ArrayListUnmanaged(u32) = .empty;
    defer pn_indices.deinit(alloc);
    var has_pn_indices = false;
    if (coord_indices.followingIndexList()) |raw_pn_indices| {
        has_pn_indices = true;
        var iterator = raw_pn_indices;
        while (iterator.next()) |index| try pn_indices.append(alloc, index);
        if (iterator.discarded) diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
    } else if (issues != null) {
        if (cursor.attribute(4)) |value| if (value.kind != .omitted) diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
    }
    const pn_index: ?[]const u32 = if (has_pn_indices) pn_indices.items else null;

    var write_index = triangle_start;
    for (tris.items[triangle_start..]) |raw_triangle| {
        var triangle: [3]u32 = undefined;
        var valid = true;
        for (raw_triangle, 0..) |one_based, corner| {
            const point_index = resolveDenseFaceIndex(
                one_based,
                pn_index,
                point_indices.items.len,
            ) orelse {
                diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
                valid = false;
                break;
            };
            triangle[corner] = point_indices.items[point_index];
        }
        if (valid) {
            tris.items[write_index] = triangle;
            write_index += 1;
        }
    }
    tris.items.len = write_index;
}

/// TriangulatedFaceSet or TriangulatedIrregularNetwork -> verts + triangle indices.
fn collectTriangulatedFaceSet(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    inst: EntityInstance,
    accum: Mat4,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    issues: ?*diagnostics.Issues,
) !void {
    const diagnostic_context = diagnostics.enter(issues, inst.id);
    defer diagnostics.leave(issues, diagnostic_context);
    const transform: ?Mat4 = if (accum.isIdentity()) null else accum;
    const terrain = Terrain.read(inst, issues);
    if (file.cursorById(inst.id)) |cursor| {
        return collectSourceTriangulatedFaceSet(file, alloc, cursor, inst.id, terrain, transform, verts, tris, issues);
    }

    const cpl_ref = file.refAt(inst, 0) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, inst.refIdAt(0) orelse inst.id);
        return;
    };
    // The parsed argument tree already owns these coordinates. Intern
    // directly into the welded pool instead of keeping a second f64 copy
    // alive in product scratch. Keep the original compact numbering when
    // malformed coordinates are discarded, including when PnIndex is used.
    var positions: faceted_vertex_maps.PositionTable = .{};
    defer positions.deinit(alloc);
    var point_indices: std.ArrayListUnmanaged(u32) = .empty;
    defer point_indices.deinit(alloc);
    if (file.cursorById(cpl_ref.id)) |cursor| {
        // A materialized item may still reference a source-backed list.
        var coordinates = cursor.cartesianPointList3DCoordinates() orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
            return;
        };
        while (coordinates.next()) |p| {
            try point_indices.append(alloc, try internTransformedPoint(alloc, transform, p, &positions, verts));
        }
        if (coordinates.discarded) diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
    } else {
        const coord_list = cpl_ref.listAt(0) orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
            return;
        };
        if (coord_list.len > std.math.maxInt(u32)) return error.OutOfMemory;
        try point_indices.ensureTotalCapacityPrecise(alloc, coord_list.len);
        for (coord_list) |triplet| {
            const coords = switch (triplet.value) {
                .list => |l| l,
                else => {
                    diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
                    continue;
                },
            };
            var p: V3 = .{ 0, 0, 0 };
            if (coords.len != 3) diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
            const n = @min(coords.len, 3);
            var ok = true;
            for (coords[0..n], 0..) |c, j| {
                p[j] = c.value.asReal() orelse {
                    ok = false;
                    break;
                };
            }
            if (!ok) {
                diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
                continue;
            }
            point_indices.appendAssumeCapacity(try internTransformedPoint(alloc, transform, p, &positions, verts));
        }
    }

    var pn_index: ?[]const entity_mod.Argument = null;
    if (inst.listAt(4)) |pnl| {
        pn_index = pnl;
    } else if (issues != null) {
        if (inst.valueAt(4)) |value| if (value != .omitted) diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, inst.id);
    }

    const coord_index = inst.listAt(3) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, inst.id);
        return;
    }; // LIST OF LIST[3] of ints
    terrain.check(coord_index.len, inst.id, issues);
    // Each ordinary triangle contributes at most one triple. Terrain
    // can hide most faces, so keep its output proportional to visible ones.
    if (!terrain.is) try tris.ensureTotalCapacityPrecise(alloc, tris.items.len +| coord_index.len);
    for (coord_index, 0..) |tri, face| {
        const idxs = switch (tri.value) {
            .list => |l| l,
            else => {
                diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, inst.id);
                continue;
            },
        };
        if (idxs.len != 3) diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, inst.id);
        if (idxs.len < 3) {
            diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, inst.id);
            continue;
        }
        if (terrain.hides(face)) continue;
        var triangle: [3]u32 = undefined;
        var ok = true;
        for (idxs[0..3], 0..) |c, j| {
            const pi = resolveFaceIndex(c, pn_index, point_indices.items.len) orelse {
                diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, inst.id);
                ok = false;
                break;
            };
            triangle[j] = point_indices.items[pi];
        }
        if (!ok) {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, inst.id);
            continue;
        }
        try tris.append(alloc, triangle);
    }
}

fn resolveFaceIndex(
    one_based_arg: entity_mod.Argument,
    pn_index: ?[]const entity_mod.Argument,
    raw_len: usize,
) ?usize {
    var pi = (positiveStepIndex(one_based_arg) orelse return null) - 1;
    if (pn_index) |pnl| {
        if (pi >= pnl.len) return null;
        pi = (positiveStepIndex(pnl[pi]) orelse return null) - 1;
    }
    if (pi >= raw_len) return null;
    return pi;
}

fn resolvePolygonalVertex(
    one_based: u32,
    pn_index: ?[]const entity_mod.Argument,
    point_count: usize,
    issues: ?*diagnostics.Issues,
) ?u32 {
    if (one_based == 0) {
        diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
        return null;
    }
    var pi: usize = one_based - 1;
    if (pn_index) |pnl| {
        if (pi >= pnl.len) {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
            return null;
        }
        const mapped = positiveStepIndex(pnl[pi]) orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
            return null;
        };
        pi = mapped - 1;
    }
    if (pi >= point_count) {
        diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
        return null;
    }
    return @intCast(pi);
}

fn appendIndexedRingVertexIds(
    alloc: std.mem.Allocator,
    idx_list: []const entity_mod.Argument,
    pn_index: ?[]const entity_mod.Argument,
    point_count: usize,
    out: *std.ArrayListUnmanaged(u32),
    issues: ?*diagnostics.Issues,
) !void {
    for (idx_list) |c| {
        const pi = resolveFaceIndex(c, pn_index, point_count) orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, 0);
            continue;
        };
        try out.append(alloc, @intCast(pi));
    }
}

/// PolygonalFaceSet -> full-f64 indexed coordinate pool + ear-clipped faces
/// (holes bridged) with reusable per-face scratch buffers and in-place
/// compaction of referenced vertices. Avoids premature f32 welding before
/// triangulation so large-coordinate rebasing stays intact.
fn collectPolygonalFaceSet(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    inst: EntityInstance,
    accum: Mat4,
    verts: *std.ArrayListUnmanaged(tax.Point3),
    tris: *std.ArrayListUnmanaged([3]u32),
    tri_faces: ?*std.ArrayListUnmanaged(u32),
    source_face_count: ?*u32,
    issues: ?*diagnostics.Issues,
) !void {
    const diagnostic_context = diagnostics.enter(issues, inst.id);
    defer diagnostics.leave(issues, diagnostic_context);
    const cpl_ref = file.refAt(inst, 0) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, inst.refIdAt(0) orelse inst.id);
        return;
    };

    const transform: ?Mat4 = if (accum.isIdentity()) null else accum;
    const vert_base = verts.items.len;

    if (file.cursorById(cpl_ref.id)) |point_cursor| {
        var coordinates = point_cursor.cartesianPointList3DCoordinates() orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
            return;
        };
        const est_pts = @min(@as(usize, 1 << 20), (coordinates.text.len - coordinates.pos) / 28);
        if (est_pts > 8) {
            try verts.ensureTotalCapacity(alloc, vert_base + est_pts);
        }
        while (coordinates.next()) |raw_point| {
            if (verts.items.len - vert_base >= std.math.maxInt(u32)) return error.OutOfMemory;
            try verts.append(alloc, raw_point);
        }
        if (coordinates.discarded) diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
    } else {
        const coord_list = cpl_ref.listAt(0) orelse {
            diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
            return;
        };
        if (coord_list.len > 8) {
            try verts.ensureTotalCapacityPrecise(alloc, vert_base + coord_list.len);
        }
        for (coord_list) |triplet| {
            const coords = switch (triplet.value) {
                .list => |l| l,
                else => {
                    diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
                    continue;
                },
            };
            var p: V3 = .{ 0, 0, 0 };
            if (coords.len != 3) diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
            const n = @min(coords.len, 3);
            var ok = true;
            for (coords[0..n], 0..) |c, j| {
                p[j] = c.value.asReal() orelse {
                    ok = false;
                    break;
                };
            }
            if (!ok) {
                diagnostics.noteDetail(issues, .dropped_topology, .invalid_point, cpl_ref.id);
                continue;
            }
            if (verts.items.len - vert_base >= std.math.maxInt(u32)) return error.OutOfMemory;
            try verts.append(alloc, p);
        }
    }
    const point_count = verts.items.len - vert_base;
    if (point_count == 0) {
        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, cpl_ref.id);
        return;
    }

    var pn_index: ?[]const entity_mod.Argument = null;
    if (inst.listAt(3)) |pnl| {
        pn_index = pnl;
    } else if (issues != null) {
        if (inst.valueAt(3)) |value| if (value != .omitted) diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, inst.id);
    }

    const faces = inst.listAt(2) orelse {
        diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, inst.id);
        return;
    }; // Faces (arg2; Closed is arg1)
    if (source_face_count) |count| count.* = std.math.cast(u32, faces.len) orelse 0;
    const est_tris = @min(@as(usize, 1 << 20), faces.len);
    if (est_tris > 8) {
        try tris.ensureTotalCapacityPrecise(alloc, tris.items.len + est_tris);
        if (tri_faces) |out| try out.ensureTotalCapacityPrecise(alloc, out.items.len + est_tris);
    }

    var face_scratch = std.heap.ArenaAllocator.init(alloc);
    defer face_scratch.deinit();
    var outer_indices: std.ArrayListUnmanaged(u32) = .empty;
    defer outer_indices.deinit(alloc);
    var outer_points: std.ArrayListUnmanaged(V3) = .empty;
    defer outer_points.deinit(alloc);
    var hole_indices_flat: std.ArrayListUnmanaged(u32) = .empty;
    defer hole_indices_flat.deinit(alloc);
    var hole_points_flat: std.ArrayListUnmanaged(V3) = .empty;
    defer hole_points_flat.deinit(alloc);
    var hole_ranges: std.ArrayListUnmanaged([2]usize) = .empty;
    defer hole_ranges.deinit(alloc);
    var hole_point_slices: std.ArrayListUnmanaged([]const V3) = .empty;
    defer hole_point_slices.deinit(alloc);
    var hole_index_slices: std.ArrayListUnmanaged([]const u32) = .empty;
    defer hole_index_slices.deinit(alloc);

    const pool = verts.items[vert_base..];
    const tri_base = tris.items.len;
    const failure_source: FailureSource = .{ .file = file, .transform = &accum };
    for (faces, 0..) |f, face_index| {
        const tri_start = tris.items.len;
        face_body: {
            const id = switch (f.value) {
                .ref_ => |ref_id| ref_id,
                else => {
                    diagnostics.noteDetail(issues, .dropped_topology, .non_reference_member, inst.id);
                    break :face_body;
                },
            };
            if (file.cursorById(id)) |cursor| {
                if (cursor.indexedPolygonalFaceCoordIndices()) |indices_val| {
                    var indices = indices_val;
                    outer_indices.clearRetainingCapacity();
                    while (indices.next()) |one_based| {
                        const vi = resolvePolygonalVertex(one_based, pn_index, point_count, issues) orelse continue;
                        try outer_indices.append(alloc, vi);
                    }
                    if (!indices.finishSingleListRecord()) {
                        diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, id);
                        break :face_body;
                    }
                    if (outer_indices.items.len < 3) {
                        diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, id);
                        break :face_body;
                    }
                    if (outer_indices.items.len == 3) {
                        try tris.append(alloc, .{ outer_indices.items[0], outer_indices.items[1], outer_indices.items[2] });
                        break :face_body;
                    }
                    try appendPolygonalIndexedRing(alloc, &face_scratch, pool, outer_indices.items, &outer_points, tris, issues, &failure_source);
                    break :face_body;
                }
            }
            const face = file.byId(id) orelse {
                diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, id);
                break :face_body;
            };
            const idx_list = face.listAt(0) orelse {
                diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, face.id);
                break :face_body;
            }; // CoordIndex
            outer_indices.clearRetainingCapacity();
            try appendIndexedRingVertexIds(alloc, idx_list, pn_index, point_count, &outer_indices, issues);
            if (outer_indices.items.len < 3) {
                diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, face.id);
                break :face_body;
            }
            if (face.isType("IFCINDEXEDPOLYGONALFACEWITHVOIDS")) {
                if (face.listAt(1)) |inner_lists| {
                    hole_indices_flat.clearRetainingCapacity();
                    hole_points_flat.clearRetainingCapacity();
                    hole_ranges.clearRetainingCapacity();
                    hole_point_slices.clearRetainingCapacity();
                    hole_index_slices.clearRetainingCapacity();
                    for (inner_lists) |inner| {
                        const hole_idx = switch (inner.value) {
                            .list => |l| l,
                            else => {
                                diagnostics.noteDetail(issues, .dropped_topology, .invalid_index, face.id);
                                continue;
                            },
                        };
                        const start = hole_indices_flat.items.len;
                        try appendIndexedRingVertexIds(alloc, hole_idx, pn_index, point_count, &hole_indices_flat, issues);
                        const len = hole_indices_flat.items.len - start;
                        if (len < 3) {
                            diagnostics.noteDetail(issues, .dropped_topology, .too_few_points, face.id);
                            hole_indices_flat.shrinkRetainingCapacity(start);
                            continue;
                        }
                        try hole_ranges.append(alloc, .{ start, hole_indices_flat.items.len });
                    }
                    if (hole_ranges.items.len > 0) {
                        try outer_points.resize(alloc, outer_indices.items.len);
                        for (outer_indices.items, outer_points.items) |vi, *pt| pt.* = pool[vi];
                        try hole_points_flat.resize(alloc, hole_indices_flat.items.len);
                        for (hole_indices_flat.items, hole_points_flat.items) |vi, *pt| pt.* = pool[vi];
                        for (hole_ranges.items) |r| {
                            try hole_point_slices.append(alloc, hole_points_flat.items[r[0]..r[1]]);
                            try hole_index_slices.append(alloc, hole_indices_flat.items[r[0]..r[1]]);
                        }
                        const deviation: planarity.Deviation = if (issues != null) planarity.deviation(outer_points.items, hole_point_slices.items) else .{};
                        if (transform) |matrix| {
                            for (outer_points.items) |*p| p.* = matrix.transformPoint(p.*);
                            for (hole_points_flat.items) |*p| p.* = matrix.transformPoint(p.*);
                        }
                        try appendPolygonalIndexedWithHoles(
                            alloc,
                            &face_scratch,
                            outer_points.items,
                            outer_indices.items,
                            hole_point_slices.items,
                            hole_index_slices.items,
                            tris,
                            issues,
                            &failure_source,
                        );
                        if (tris.items.len > tri_start) if (issues) |observed| observed.face_deviation.merge(deviation);
                        break :face_body;
                    }
                }
                diagnostics.noteDetail(issues, .dropped_topology, .empty_bound, face.id);
                diagnostics.noteDetail(issues, .face_void_fallback, .empty_bound, face.id);
            }
            if (outer_indices.items.len == 3) {
                try tris.append(alloc, .{ outer_indices.items[0], outer_indices.items[1], outer_indices.items[2] });
                break :face_body;
            }
            try appendPolygonalIndexedRing(alloc, &face_scratch, pool, outer_indices.items, &outer_points, tris, issues, &failure_source);
        }
        if (tri_faces) |out| {
            const added = tris.items.len - tri_start;
            if (added != 0) {
                const index = std.math.cast(u32, face_index) orelse return error.GeometryTooLarge;
                try out.appendNTimes(alloc, index, added);
            }
        }
    }

    // The pool stayed in source coordinates for the measurements above.
    if (transform) |matrix| for (pool) |*p| {
        p.* = matrix.transformPoint(p.*);
    };
    // Compact away unreferenced coordinates so unused entries in
    // IfcCartesianPointList3D never corrupt mesh bounds or inflate welding.
    const emitted = tris.items[tri_base..];
    if (emitted.len == 0) {
        verts.shrinkRetainingCapacity(vert_base);
        return;
    }
    var used = try std.bit_set.DynamicBitSetUnmanaged.initEmpty(alloc, point_count);
    defer used.deinit(alloc);
    for (emitted) |t| {
        used.set(t[0]);
        used.set(t[1]);
        used.set(t[2]);
    }
    const live_count = used.count();
    if (live_count == point_count) {
        if (vert_base != 0) {
            const offset: u32 = @intCast(vert_base);
            for (emitted) |*t| {
                t[0] += offset;
                t[1] += offset;
                t[2] += offset;
            }
        }
        return;
    }
    const remap = try alloc.alloc(u32, point_count);
    defer alloc.free(remap);
    var next_live: usize = 0;
    for (0..point_count) |old| {
        if (!used.isSet(old)) continue;
        remap[old] = @intCast(vert_base + next_live);
        if (next_live != old) verts.items[vert_base + next_live] = verts.items[vert_base + old];
        next_live += 1;
    }
    verts.shrinkRetainingCapacity(vert_base + live_count);
    for (emitted) |*t| {
        t[0] = remap[t[0]];
        t[1] = remap[t[1]];
        t[2] = remap[t[2]];
    }
}

/// True when a face in a surface model must go through `advanced_brep` rather
/// than the flat polygon reader: any `IfcAdvancedFace`, any `IfcFaceSurface`
/// whose `FaceSurface` is missing or non-planar, or any planar `IfcFaceSurface`
/// whose bounds use `IfcEdgeLoop` (so curved planar trim edges and `SameSense`
/// are respected).
fn faceNeedsAdvanced(file: *const IfcFile, face_id: u64) bool {
    if (file.cursorById(face_id)) |cursor| {
        const tn = cursor.typeName();
        if (std.ascii.eqlIgnoreCase(tn, "IFCFACE")) return false;
        if (std.ascii.eqlIgnoreCase(tn, "IFCADVANCEDFACE")) return true;
        if (!std.ascii.eqlIgnoreCase(tn, "IFCFACESURFACE")) return false;
    }
    const face = file.byId(face_id) orelse return false;
    if (face.isType("IFCADVANCEDFACE")) return true;
    if (!face.isType("IFCFACESURFACE")) return false;
    const surface = file.refAt(face, 1) orelse return true;
    if (!surface.isType("IFCPLANE")) return true;
    const bounds = face.listAt(0) orelse return false;
    for (bounds) |ref| {
        const bid = ref.value.asRef() orelse continue;
        const bound = faceBoundAt(file, bid) orelse continue;
        if (file.cursorById(bound.loop_id)) |lc| {
            if (!std.ascii.eqlIgnoreCase(lc.typeName(), "IFCPOLYLOOP")) return true;
            continue;
        }
        if (file.polyLoopAt(bound.loop_id) != null) continue;
        const loop = file.byId(bound.loop_id) orelse continue;
        if (!loop.isType("IFCPOLYLOOP")) return true;
    }
    return false;
}

fn isSurfaceModelCurveCulprit(file: *const IfcFile, id: u64) bool {
    const e = file.byId(id) orelse return false;
    return e.isType("IFCEDGECURVE") or e.isType("IFCEDGELOOP") or
        e.isType("IFCTRIMMEDCURVE") or e.isType("IFCBSPLINECURVEWITHKNOTS") or
        e.isType("IFCRATIONALBSPLINECURVEWITHKNOTS") or e.isType("IFCCIRCLE") or
        e.isType("IFCELLIPSE") or e.isType("IFCLINE") or e.isType("IFCPOLYLINE") or
        e.isType("IFCCOMPOSITECURVE") or e.isType("IFCINDEXEDPOLYCURVE") or
        e.isType("IFCPCURVE") or e.isType("IFCSURFACECURVE");
}

fn scanSurfaceModelFaces(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    item: EntityInstance,
    adv_faces: *std.ArrayListUnmanaged(u64),
    has_faceted: *bool,
    has_malformed: *bool,
) !void {
    const face_based = item.isType("IFCFACEBASEDSURFACEMODEL");
    const shells = item.listAt(0) orelse {
        has_malformed.* = true;
        return;
    };
    if (shells.len == 0) {
        has_malformed.* = true;
        return;
    }
    for (shells) |member| {
        const shell_id = member.value.asRef() orelse {
            has_malformed.* = true;
            continue;
        };
        const shell = file.byId(shell_id) orelse {
            has_malformed.* = true;
            continue;
        };
        const target = if (face_based or shell.isType("IFCCLOSEDSHELL") or shell.isType("IFCOPENSHELL") or shell.isType("IFCCONNECTEDFACESET"))
            shell
        else if (shell.isType("IFCFACETEDBREP"))
            file.refAt(shell, 0) orelse {
                has_malformed.* = true;
                continue;
            }
        else {
            has_malformed.* = true;
            continue;
        };
        const faces = target.listAt(0) orelse {
            has_malformed.* = true;
            continue;
        };
        if (faces.len == 0) {
            has_malformed.* = true;
            continue;
        }
        for (faces) |f| {
            const face_id = f.value.asRef() orelse {
                has_malformed.* = true;
                continue;
            };
            if (file.cursorById(face_id) == null and file.faceBoundRefsAt(face_id) == null and file.byId(face_id) == null) {
                has_malformed.* = true;
                continue;
            }
            if (faceNeedsAdvanced(file, face_id)) {
                try adv_faces.append(alloc, face_id);
            } else {
                has_faceted.* = true;
            }
        }
    }
}

fn collectFacetedShells(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, accum: Mat4, maps: *FacetedVertexMaps, verts: *std.ArrayListUnmanaged(V3), tris: *std.ArrayListUnmanaged([3]u32), issues: ?*diagnostics.Issues, skip_advanced: bool) Error!void {
    if (isFacetedBrep(item)) {
        const shell = file.refAt(item, 0) orelse return;
        try collectShell(file, alloc, shell, accum, maps, verts, tris, issues, false);
        if (item.isType("IFCFACETEDBREPWITHVOIDS")) {
            const voids = item.listAt(1) orelse return error.MalformedGeometry;
            if (voids.len == 0 or !shell.isType("IFCCLOSEDSHELL")) return error.MalformedGeometry;
            for (voids) |entry| {
                const inner = file.byId(entry.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
                if (!inner.isType("IFCCLOSEDSHELL")) return error.MalformedGeometry;
                // The faces of a void already point into the cavity.
                try collectShell(file, alloc, inner, accum, maps, verts, tris, issues, false);
            }
        }
        return;
    }
    const face_based = item.isType("IFCFACEBASEDSURFACEMODEL");
    const shells = item.listAt(0) orelse return;
    for (shells) |member| {
        if (maps.scan_bounds) |bounds| if (bounds.fixedAtZero()) return;
        const shell = switch (member.value) {
            .ref_ => |id| file.byId(id) orelse {
                diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, id);
                continue;
            },
            else => {
                diagnostics.noteDetail(issues, .dropped_topology, .non_reference_member, item.id);
                continue;
            },
        };
        // A face-based set has the same face list shape as a shell.
        if (face_based or shell.isType("IFCCLOSEDSHELL") or shell.isType("IFCOPENSHELL") or shell.isType("IFCCONNECTEDFACESET")) {
            try collectShell(file, alloc, shell, accum, maps, verts, tris, issues, skip_advanced);
        } else if (shell.isType("IFCFACETEDBREP")) {
            const inner = file.refAt(shell, 0) orelse {
                diagnostics.noteDetail(issues, .dropped_topology, .missing_reference, shell.refIdAt(0) orelse shell.id);
                continue;
            };
            try collectShell(file, alloc, inner, accum, maps, verts, tris, issues, skip_advanced);
        } else diagnostics.noteDetail(issues, .dropped_topology, .unsupported_type, shell.id);
    }
}

/// Faceted body item -> taxonomy.Faceted.
pub fn collectFacetedReported(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, accum: Mat4, issues: ?*diagnostics.Issues) Error!?tax.Faceted {
    return collectFacetedWithReplay(file, alloc, item, accum, issues, false, null);
}

pub fn collectFacetedWithReplay(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, accum: Mat4, issues: ?*diagnostics.Issues, comptime full_replay: bool, cancellation: ?*const @import("work.zig").Cancellation) Error!?tax.Faceted {
    return collectFacetedWithQuality(file, alloc, item, accum, issues, full_replay, null, true, null, cancellation);
}

pub fn collectFacetedWithQuality(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    item: EntityInstance,
    accum: Mat4,
    issues: ?*diagnostics.Issues,
    comptime full_replay: bool,
    quality: ?curve_quality.Resolved,
    allow_display_coarsening: bool,
    reduced_surface: ?*?u64,
    cancellation: ?*const @import("work.zig").Cancellation,
) Error!?tax.Faceted {
    var verts: std.ArrayListUnmanaged(tax.Point3) = .empty;
    defer verts.deinit(alloc);
    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer tris.deinit(alloc);
    var tri_faces: std.ArrayListUnmanaged(u32) = .empty;
    defer tri_faces.deinit(alloc);
    var source_face_count: u32 = 0;

    const surface_model = item.isType("IFCSHELLBASEDSURFACEMODEL") or item.isType("IFCFACEBASEDSURFACEMODEL");
    const shell_based = isFacetedBrep(item) or surface_model;
    var verts_are_welded = shell_based or isTriangulatedFaceSet(item.type_name);

    if (shell_based) {
        var adv_faces: std.ArrayListUnmanaged(u64) = .empty;
        defer adv_faces.deinit(alloc);
        var has_faceted = !surface_model;
        var has_malformed = false;
        if (surface_model) {
            try scanSurfaceModelFaces(file, alloc, item, &adv_faces, &has_faceted, &has_malformed);
        }
        var adv_faceted: ?tax.Faceted = null;
        errdefer if (adv_faceted) |af| {
            alloc.free(af.verts);
            alloc.free(af.tris);
        };
        if (adv_faces.items.len != 0) {
            const effective_quality: ?curve_quality.Resolved = if (quality) |q| q else blk: {
                // Resolved.init gives 0.5 mm physical error for valid or absent units
                // and chord_error = null for cyclic/unusable units so curved faces
                // never silently flatten on unit errors.
                const default_q = curve_quality.Resolved.init(file, .{
                    .chord_error_metres = 0.0005,
                    .max_angle_radians = 0.35,
                    .max_segments = 4096,
                }) catch |err| switch (err) {
                    error.GeometryTooLarge => return error.GeometryTooLarge,
                    error.InvalidOptions => return error.MalformedGeometry,
                };
                break :blk default_q.withTransform(accum.m) catch |err| {
                    diagnostics.noteDetail(issues, .invalid_geometry, .invalid_placement, item.id);
                    return err;
                };
            };
            var work: @import("work.zig").Work = .{ .cancellation = cancellation };
            var culprit: ?u64 = null;
            adv_faceted = advanced_brep.collectSurfaceFaces(file, alloc, adv_faces.items, accum, effective_quality, &work, &culprit, allow_display_coarsening) catch |err| {
                const culprit_id = culprit orelse item.id;
                switch (err) {
                    error.UnsupportedEntity => diagnostics.noteDetail(
                        issues,
                        .unsupported_item,
                        if (isSurfaceModelCurveCulprit(file, culprit_id)) .unsupported_curve else .unsupported_type,
                        culprit_id,
                    ),
                    error.MalformedGeometry => diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, culprit_id),
                    error.GeometryTooLarge => diagnostics.noteDetail(issues, .resource_limit, .resource_limit, culprit_id),
                    error.OutOfMemory => {},
                }
                return err;
            };
            // Propagate display coarsening diagnostics so strict mode rejects
            // coarsened surface models, best-effort reports resource_limit, and
            // opening hosts do not cut coarsened geometry.
            if (culprit) |id| {
                diagnostics.noteDetail(issues, .resource_limit, .resource_limit, id);
                if (reduced_surface) |out| out.* = id;
            }
            if (!has_faceted and !has_malformed) return adv_faceted;
        }
        const skip_advanced = adv_faces.items.len != 0;
        var replay: FacetedReplay = .{};
        defer replay.deinit(alloc);
        var vertex_maps: FacetedVertexMaps = .{ .replay = if (full_replay) null else &replay };
        vertex_maps.edge_work.cancellation = cancellation;
        defer vertex_maps.deinit(alloc);
        var bounds: FacetedBounds = .{};
        // Reuse the topology traversal without allocating a point list or emitting
        // triangles. Each bound reference is visited at most once in this pass.
        vertex_maps.scan_bounds = &bounds;
        try collectFacetedShells(file, alloc, item, accum, &vertex_maps, &verts, &tris, null, skip_advanced);
        vertex_maps.origin = bounds.origin();
        vertex_maps.scan_bounds = null;
        const initial_issues = if (issues) |observed| observed.* else undefined;
        try collectFacetedShells(file, alloc, item, accum, &vertex_maps, &verts, &tris, issues, skip_advanced);
        if (full_replay or replay.changed.bit_length != 0) {
            if (issues) |observed| observed.* = initial_issues;
            var replacement: std.ArrayListUnmanaged([3]u32) = .empty;
            defer replacement.deinit(alloc);
            try replacement.ensureTotalCapacity(alloc, tris.items.len);
            replay.previous = tris.items;
            try collectFacetedShells(file, alloc, item, accum, &vertex_maps, &verts, &replacement, issues, skip_advanced);
            std.debug.assert(replay.next_polygon == replay.polygons.items.len);
            std.debug.assert(replay.next_hole_cut == replay.hole_cuts.items.len);
            std.mem.swap(std.ArrayListUnmanaged([3]u32), &tris, &replacement);
        }
        if (adv_faceted) |af| {
            adv_faceted = null;
            defer {
                alloc.free(af.verts);
                alloc.free(af.tris);
            }
            const had_faceted_verts = verts.items.len != 0;
            const base = std.math.cast(u32, verts.items.len) orelse return error.GeometryTooLarge;
            if (verts.items.len + af.verts.len > std.math.maxInt(u32)) return error.GeometryTooLarge;
            try verts.appendSlice(alloc, af.verts);
            try tris.ensureUnusedCapacity(alloc, af.tris.len);
            for (af.tris) |t| tris.appendAssumeCapacity(.{ base + t[0], base + t[1], base + t[2] });
            if (had_faceted_verts) verts_are_welded = false;
        }
    } else if (isTriangulatedFaceSet(item.type_name)) {
        try collectTriangulatedFaceSet(file, alloc, item, accum, &verts, &tris, issues);
    } else if (item.isType("IFCPOLYGONALFACESET") or item.isType("IFCTESSELLATEDFACESET")) {
        const track_faces = item.isType("IFCPOLYGONALFACESET") and file.byType("IFCINDEXEDCOLOURMAP").count() != 0;
        try collectPolygonalFaceSet(file, alloc, item, accum, &verts, &tris, if (track_faces) &tri_faces else null, if (track_faces) &source_face_count else null, issues);
        verts_are_welded = false;
    } else {
        return null;
    }

    if (tris.items.len == 0 or verts.items.len == 0) return null;
    const owned_verts = try verts.toOwnedSlice(alloc);
    errdefer alloc.free(owned_verts);
    const owned_tris = try tris.toOwnedSlice(alloc);
    errdefer alloc.free(owned_tris);
    const owned_faces = if (tri_faces.items.len == owned_tris.len and source_face_count != 0)
        try tri_faces.toOwnedSlice(alloc)
    else
        &.{};
    return tax.Faceted{
        .verts = owned_verts,
        .tris = owned_tris,
        .tri_faces = owned_faces,
        .source_face_count = if (owned_faces.len != 0) source_face_count else 0,
        .verts_are_welded = verts_are_welded,
    };
}

/// Whether the analytical representation has its own extrusion. Body-only
/// products must use the grouped walker so every Body item is evaluated.
pub fn hasAnalyticalFootprint(file: *const IfcFile, product: EntityInstance) bool {
    return resolveProductSolidMatching(file, product, "FootPrint", false) != null;
}

/// Analytical product extrude (FootPrint, then Body).
pub fn mapProductExtrudeAnalytical(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance) Error!?Node {
    if (resolveProductSolidMatching(file, product, "FootPrint", false)) |resolved| {
        return mapResolvedExtrude(file, alloc, product, resolved, null, true);
    }
    if (resolveProductSolid(file, product)) |resolved| {
        return mapResolvedExtrude(file, alloc, product, resolved, null, true);
    }
    return null;
}

pub fn mapProductExtrudeAnalyticalWithQuality(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, quality: ?curve_quality.Resolved, bake_placement: bool) Error!?Node {
    const resolved = resolveProductSolidMatching(file, product, "FootPrint", false) orelse
        resolveProductSolid(file, product) orelse return null;
    return mapResolvedExtrude(file, alloc, product, resolved, quality, bake_placement);
}

fn mapResolvedExtrude(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    product: EntityInstance,
    resolved: ResolvedSolid,
    quality: ?curve_quality.Resolved,
    bake_placement: bool,
) Error!?Node {
    const placement = if (bake_placement or quality != null) productPlacementTransform(file, product) else Mat4.identity();
    const world_xform = if (bake_placement or quality != null) Mat4.mul(placement, resolved.transform) else resolved.transform;
    const local_quality = if (quality) |requested| try requested.withTransform(world_xform.m) else null;
    const local_node = (try mapExtrudedAreaSolidWithQuality(file, alloc, resolved.solid, null, local_quality)) orelse return null;
    if (local_node != .extrude) return null;
    const ex = local_node.extrude;
    defer alloc.free(ex.base_loop);
    const output_transform = if (bake_placement) world_xform else resolved.transform;

    var world: std.ArrayListUnmanaged(V3) = .empty;
    defer world.deinit(alloc);
    for (ex.base_loop) |p| try world.append(alloc, output_transform.transformPoint(p));

    return Node{ .extrude = .{
        .base_loop = try world.toOwnedSlice(alloc),
        .dir = output_transform.transformVec(ex.dir),
        .depth = output_transform.transformExtrusionDepth(ex.dir, ex.depth),
    } };
}

pub fn isRepresentationEntity(file: *const IfcFile, rep: EntityInstance) bool {
    if (rep.isType("IFCSHAPEREPRESENTATION")) return true;
    const schema = file.header.schemaName() orelse return false;
    const isA = @import("../serializers/common.zig").schemaIsAFor(schema) orelse return false;
    return isA(rep.type_name, "IFCREPRESENTATION");
}

/// Explicit hosts use only matching Body roots. The default policy retains
/// the legacy fallback to other representations when there is no Body.
pub fn openingItems(file: *const IfcFile, alloc: std.mem.Allocator, opening: EntityInstance, observed: *diagnostics.Issues, selector: representation_mod.Selector) error{OutOfMemory}![]BodyItem {
    const pds = file.refAt(opening, 6) orelse {
        observed.addDetail(.opening_fallback, .missing_reference, opening.refIdAt(6) orelse opening.id);
        return &.{};
    };
    if (!pds.isType("IFCPRODUCTDEFINITIONSHAPE")) {
        observed.addDetail(.opening_fallback, .invalid_attribute, pds.id);
        return &.{};
    }
    const reps = pds.listAt(2) orelse {
        observed.addDetail(.opening_fallback, .invalid_attribute, pds.id);
        return &.{};
    };
    var items: std.ArrayList(BodyItem) = .empty;
    errdefer items.deinit(alloc);
    var local_report: diagnostics.Report = .{};
    var observation = diagnostics.Product{ .report = &local_report, .id = opening.id };
    var has_body = !selector.isDefault();
    if (!has_body) for (reps) |arg| {
        const rep = file.byId(arg.value.asRef() orelse continue) orelse continue;
        if (!rep.isType("IFCSHAPEREPRESENTATION")) continue;
        if (rep.stringAt(1)) |name| if (std.ascii.eqlIgnoreCase(name, "Body")) {
            has_body = true;
            break;
        };
    };
    if (!has_body) observed.addDetail(.opening_fallback, .alternate_representation, pds.id);
    for (reps) |arg| {
        const rep = file.byId(arg.value.asRef() orelse {
            observed.addDetail(.opening_fallback, .non_reference_member, pds.id);
            continue;
        }) orelse {
            observed.addDetail(.opening_fallback, .missing_reference, arg.value.asRef() orelse 0);
            continue;
        };
        if (!isRepresentationEntity(file, rep)) {
            observed.addDetail(.opening_fallback, .invalid_attribute, rep.id);
            observed.addDetail(.invalid_representation, .unexpected_type, rep.id);
            continue;
        }
        if (has_body) {
            if (!rep.isType("IFCSHAPEREPRESENTATION")) continue;
            if (!selector.matches(file, rep, "Body")) continue;
        }
        if (!rep.isType("IFCSHAPEREPRESENTATION") or rep.listAt(3) == null or rep.listAt(3).?.len == 0) {
            observed.addDetail(.opening_fallback, .empty_representation, rep.id);
            observed.addDetail(.invalid_representation, .empty_representation, rep.id);
            continue;
        }
        var walker = RepresentationWalker.init(file, rep);
        walker.observer = &observation;
        while (walker.next()) |leaf| try items.append(alloc, leaf);
    }
    observed.merge(observation.issues);
    if (items.items.len == 0) observed.addDetail(.opening_fallback, .unsupported_opening, opening.id);
    return items.toOwnedSlice(alloc);
}

/// The sweep that is the only item of an opening, in world coordinates.
pub fn mapOpeningExtrude(file: *const IfcFile, alloc: std.mem.Allocator, opening: EntityInstance, observed: *diagnostics.Issues, quality: ?curve_quality.Resolved, selector: representation_mod.Selector) Error!?tax.Extrude {
    const items = try openingItems(file, alloc, opening, observed, selector);
    defer alloc.free(items);
    if (items.len != 1 or !items[0].item.isType("IFCEXTRUDEDAREASOLID")) return null;
    const transform = Mat4.mul(productPlacementReported(file, opening, observed), items[0].transform);
    const local_quality = if (quality) |requested| try requested.withTransform(transform.m) else null;
    const node = (try mapExtrudedAreaSolidWithQuality(file, alloc, items[0].item, observed, local_quality)) orelse return null;
    const ex = node.extrude;
    defer alloc.free(ex.base_loop);
    const world = try alloc.alloc(V3, ex.base_loop.len);
    for (ex.base_loop, world) |point, *p| p.* = transform.transformPoint(point);
    return .{ .base_loop = world, .dir = transform.transformVec(ex.dir), .depth = transform.transformExtrusionDepth(ex.dir, ex.depth) };
}

pub const PlacementError = error{LocalPlacementCycle};

/// IfcLocalPlacement chain -> Mat4; pointer walking detects cycles.
pub fn resolveLocalPlacement(file: *const IfcFile, lp: EntityInstance) PlacementError!Mat4 {
    return composeLocalPlacement(file, lp);
}

const parser = @import("../parser/parser.zig");

test "placement cache composes exact translations and never reorders rounded sums" {
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.125,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCLOCALPLACEMENT($,#2);",
        "#4=IFCLOCALPLACEMENT(#3,#2);",
        "#5=IFCLOCALPLACEMENT(#4,#2);",
        "#6=IFCBEAM('a',$,$,$,$,#4,$,$,$);",
        "#7=IFCBEAM('b',$,$,$,$,#5,$,$,$);",
        "#8=IFCCARTESIANPOINT((0.1,0.,0.));",
        "#9=IFCAXIS2PLACEMENT3D(#8,$,$);",
        "#10=IFCLOCALPLACEMENT(#5,#9);",
        "#11=IFCBEAM('c',$,$,$,$,#10,$,$,$);",
        "#12=IFCLOCALPLACEMENT(#5,#2);",
        "#13=IFCLOCALPLACEMENT(#12,#2);",
        "#14=IFCLOCALPLACEMENT(#13,#2);",
        "#15=IFCLOCALPLACEMENT(#14,#2);",
        "#16=IFCLOCALPLACEMENT(#15,#2);",
        "#17=IFCLOCALPLACEMENT(#16,#2);",
        "#18=IFCLOCALPLACEMENT(#17,#2);",
        "#19=IFCLOCALPLACEMENT(#18,#2);",
        "#20=IFCBEAM('deep',$,$,$,$,#19,$,$,$);",
        "#21=IFCLOCALPLACEMENT(#19,#2);",
        "#22=IFCBEAM('hit',$,$,$,$,#21,$,$,$);",
        "#23=IFCLOCALPLACEMENT(#19,#9);",
        "#24=IFCBEAM('rounded',$,$,$,$,#23,$,$,$);",
    });
    var file = try parser.parseBytes(std.testing.allocator, src, "local.ifc");
    defer file.deinit();
    var cache: LinearPlacementCache = .{};
    var issues: diagnostics.Issues = .{};
    for ([_]u64{ 6, 7, 11, 20, 22, 24 }) |id| {
        const beam = file.byId(id).?;
        const expected = productPlacementCached(&file, beam, &issues, null).?;
        const cached = productPlacementCached(&file, beam, &issues, &cache).?;
        try std.testing.expectEqual(expected.m, cached.m);
        if (id == 11) for (cache.chains) |entry| try std.testing.expect(entry == null);
        if (id == 20) try std.testing.expectEqual(@as(f64, 1.375), cache.chain(19).?.translation.offset[0]);
    }
    try std.testing.expectEqual(@as(f64, 1.5), cache.chain(21).?.translation.offset[0]);
    try std.testing.expectEqual(0, issues.bits);
}

test "placement cache preserves decimal and rotating repeated chains and rejects a different axis" {
    inline for (.{ "$,$", "#33,#30" }) |axes| {
        const src = step_fixture.document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.1,0.,0.));",
            "#40=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#41=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#42=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#43=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#44=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#45=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#46=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#47=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#48=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#49=IFCAXIS2PLACEMENT3D(#1," ++ axes ++ ");",
            "#3=IFCLOCALPLACEMENT($,#40);",
            "#4=IFCLOCALPLACEMENT(#3,#41);",
            "#5=IFCLOCALPLACEMENT(#4,#42);",
            "#6=IFCLOCALPLACEMENT(#5,#43);",
            "#7=IFCLOCALPLACEMENT(#6,#44);",
            "#8=IFCLOCALPLACEMENT(#7,#45);",
            "#9=IFCLOCALPLACEMENT(#8,#46);",
            "#10=IFCLOCALPLACEMENT(#9,#47);",
            "#11=IFCLOCALPLACEMENT(#10,#48);",
            "#12=IFCLOCALPLACEMENT(#11,#49);",
            "#13=IFCLOCALPLACEMENT(#12,#31);",
            "#20=IFCBEAM('root',$,$,$,$,#11,$,$,$);",
            "#21=IFCBEAM('repeat',$,$,$,$,#12,$,$,$);",
            "#22=IFCBEAM('mixed',$,$,$,$,#13,$,$,$);",
            "#30=IFCDIRECTION((1.,2.,0.));",
            "#31=IFCAXIS2PLACEMENT3D(#32,$,$);",
            "#32=IFCCARTESIANPOINT((3.,0.,0.));",
            "#33=IFCDIRECTION((0.,0.,1.));",
        });
        var file = try parser.parseBytes(std.testing.allocator, src, "repeated.ifc");
        defer file.deinit();
        var cache: LinearPlacementCache = .{};
        var issues: diagnostics.Issues = .{};
        for (20..23) |id| {
            const beam = file.byId(id).?;
            const expected = productPlacementCached(&file, beam, &issues, null).?;
            const cached = productPlacementCached(&file, beam, &issues, &cache).?;
            try std.testing.expectEqual(expected.m, cached.m);
            if (id != 22) try std.testing.expect(cache.chain(id - 9).? == .repeated);
        }
        try std.testing.expect(cache.chain(13) == null);
        try std.testing.expectEqual(0, issues.bits);
    }
}

test "linear placement composes offsets, direction overrides and local parents without caching cycles" {
    const src = step_fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((0.,20.,0.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(3.),4.,6.,2.,#3);",
        "#5=IFCAXIS2PLACEMENTLINEAR(#4,$,$);",
        "#6=IFCCARTESIANPOINT((100.,200.,300.));",
        "#7=IFCAXIS2PLACEMENT3D(#6,$,$);",
        "#8=IFCLOCALPLACEMENT($,#7);",
        "#9=IFCLINEARPLACEMENT(#8,#5,$);",
        "#10=IFCREFERENT('r',$,$,$,$,#9,$,$);",
        "#11=IFCDIRECTION((0.,1.,0.));",
        "#12=IFCAXIS2PLACEMENTLINEAR(#4,$,#11);",
        "#13=IFCLINEARPLACEMENT(#8,#12,$);",
        "#14=IFCCARTESIANPOINT((1.,2.,3.));",
        "#15=IFCAXIS2PLACEMENT3D(#14,$,$);",
        "#16=IFCLOCALPLACEMENT(#13,#15);",
        "#17=IFCBEAM('b',$,$,$,$,#16,$,$,$);",
        "#18=IFCLINEARPLACEMENT(#19,#5,$);",
        "#19=IFCLOCALPLACEMENT(#18,#15);",
        "#20=IFCBEAM('c',$,$,$,$,#19,$,$,$);",
        "#21=IFCAXIS2PLACEMENTLINEAR(#4,#11,#11);",
        "#22=IFCLINEARPLACEMENT(#8,#21,$);",
        "#23=IFCBEAM('bad',$,$,$,$,#22,$,$,$);",
        "#24=IFCELLIPSE(#15,2.,1.);",
        "#25=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(3.),$,$,$,#24);",
        "#26=IFCAXIS2PLACEMENTLINEAR(#25,$,$);",
        "#27=IFCLINEARPLACEMENT(#8,#26,#15);",
        "#28=IFCBEAM('fallback',$,$,$,$,#27,$,$,$);",
        "#29=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#30=IFCLOCALPLACEMENT($,#29);",
        "#31=IFCLOCALPLACEMENT(#30,#29);",
        "#32=IFCLINEARPLACEMENT(#31,#5,$);",
        "#33=IFCBEAM('identity',$,$,$,$,#32,$,$,$);",
        "#34=IFCLOCALPLACEMENT(#30,#404);",
        "#35=IFCLINEARPLACEMENT(#34,#5,$);",
        "#36=IFCBEAM('missing',$,$,$,$,#35,$,$,$);",
    });
    var file = try parser.parseBytes(std.testing.allocator, src, "linear.ifc");
    defer file.deinit();
    var issues: diagnostics.Issues = .{};
    var cache: LinearPlacementCache = .{};
    const station = productPlacementCached(&file, file.byId(10).?, &issues, &cache).?;
    try std.testing.expectEqual(V3{ 96, 205, 306 }, station.transformPoint(.{ 0, 0, 0 }));
    try std.testing.expectEqual(V3{ 0, 1, 0 }, station.transformVec(.{ 1, 0, 0 }));
    const beam = file.byId(17).?;
    const transform = productPlacementCached(&file, beam, &issues, &cache).?;
    try std.testing.expectEqual(V3{ 95, 203, 309 }, transform.transformPoint(.{ 0, 0, 0 }));
    try std.testing.expectEqual(V3{ -1, 0, 0 }, transform.transformVec(.{ 1, 0, 0 }));
    try std.testing.expectEqual(transform.m, productPlacementCached(&file, beam, &issues, &cache).?.m);
    try std.testing.expectEqual(transform.m, productPlacementTransform(&file, beam).m);
    const fallback = productPlacementCached(&file, file.byId(28).?, &issues, &cache).?;
    try std.testing.expectEqual(V3{ 101, 202, 303 }, fallback.transformPoint(.{ 0, 0, 0 }));
    try std.testing.expect(!cache.knownIdentity(8));
    const shared = file.byId(33).?;
    const expected = productPlacementTransform(&file, shared);
    for (0..2) |_| {
        try std.testing.expectEqual(expected.m, productPlacementCached(&file, shared, &issues, &cache).?.m);
        try std.testing.expect(cache.knownIdentity(31));
    }
    try std.testing.expect(!issues.incomplete());
    for (0..2) |_| {
        var malformed: diagnostics.Issues = .{};
        _ = productPlacementCached(&file, file.byId(36).?, &malformed, &cache);
        try std.testing.expect(malformed.has(.invalid_placement));
        try std.testing.expect(!cache.knownIdentity(34));
    }
    _ = productPlacementCached(&file, file.byId(20).?, &issues, &cache);
    try std.testing.expect(issues.has(.placement_cycle));
    try std.testing.expectError(error.LocalPlacementCycle, resolveLocalPlacement(&file, file.byId(19).?));
    issues = .{};
    try std.testing.expect(productPlacementCached(&file, file.byId(23).?, &issues, &cache) == null);
    try std.testing.expect(issues.has(.unsupported_placement));
}

test "linear placement evaluates B-splines, rational B-splines, indexed arcs and offset curves (#283)" {
    const R: f64 = 10.0;
    const S: f64 = 7.5;
    const expected_x = R * @sin(S / R);
    const expected_z = R - R * @cos(S / R);
    const k = 4.0 / 3.0 * (@sqrt(2.0) - 1.0) * R;
    const w_mid = @sqrt(0.5);
    const mid_x = R * @sin(std.math.pi * 0.25);
    const mid_z = R - R * @cos(std.math.pi * 0.25);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const a = std.testing.allocator;
    const text = try std.fmt.allocPrint(a,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('linear283.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));
        \\#2=IFCCARTESIANPOINT(({e},0.,0.));
        \\#3=IFCCARTESIANPOINT((10.,0.,{e}));
        \\#4=IFCCARTESIANPOINT((10.,0.,10.));
        \\#5=IFCBSPLINECURVEWITHKNOTS(3,(#1,#2,#3,#4),.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.);
        \\#6=IFCCARTESIANPOINT((10.,0.,0.));
        \\#7=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#1,#6,#4),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,{e},1.));
        \\#8=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),({e},0.,{e}),(10.,0.,10.)));
        \\#9=IFCINDEXEDPOLYCURVE(#8,(IFCARCINDEX((1,2,3))),.F.);
        \\#10=IFCCARTESIANPOINTLIST2D(((0.,0.),(5.,0.),(5.,5.)));
        \\#11=IFCINDEXEDPOLYCURVE(#10,(IFCLINEINDEX((1,2)),IFCLINEINDEX((2,3))),.F.);
        \\#12=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(7.5),$,$,$,#5);
        \\#13=IFCAXIS2PLACEMENTLINEAR(#12,$,$);
        \\#14=IFCLINEARPLACEMENT($,#13,$);
        \\#15=IFCBUILDINGELEMENTPROXY('p1',$,$,$,$,#14,$,$,$);
        \\#16=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(7.5),$,$,$,#7);
        \\#17=IFCAXIS2PLACEMENTLINEAR(#16,$,$);
        \\#18=IFCLINEARPLACEMENT($,#17,$);
        \\#19=IFCBUILDINGELEMENTPROXY('p2',$,$,$,$,#18,$,$,$);
        \\#20=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(7.5),$,$,$,#9);
        \\#21=IFCAXIS2PLACEMENTLINEAR(#20,$,$);
        \\#22=IFCLINEARPLACEMENT($,#21,$);
        \\#23=IFCBUILDINGELEMENTPROXY('p3',$,$,$,$,#22,$,$,$);
        \\#24=IFCPOINTBYDISTANCEEXPRESSION(IFCNONNEGATIVELENGTHMEASURE(7.5),$,$,$,#11);
        \\#25=IFCAXIS2PLACEMENTLINEAR(#24,$,$);
        \\#26=IFCLINEARPLACEMENT($,#25,$);
        \\#27=IFCBUILDINGELEMENTPROXY('p4',$,$,$,$,#26,$,$,$);
        \\#28=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),2.,1.,$,#7);
        \\#29=IFCOFFSETCURVEBYDISTANCES(#7,(#28),$);
        \\#30=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(7.5),$,$,$,#29);
        \\#31=IFCAXIS2PLACEMENTLINEAR(#30,$,$);
        \\#32=IFCLINEARPLACEMENT($,#31,$);
        \\#33=IFCBUILDINGELEMENTPROXY('p5',$,$,$,$,#32,$,$,$);
        \\#34=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(0.5),$,$,$,#7);
        \\#35=IFCAXIS2PLACEMENTLINEAR(#34,$,$);
        \\#36=IFCLINEARPLACEMENT($,#35,$);
        \\#37=IFCBUILDINGELEMENTPROXY('p6',$,$,$,$,#36,$,$,$);
        \\#38=IFCOFFSETCURVEBYDISTANCES(#38,(#28),$);
        \\#39=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1.),$,$,$,#38);
        \\#40=IFCAXIS2PLACEMENTLINEAR(#39,$,$);
        \\#41=IFCLINEARPLACEMENT($,#40,$);
        \\#42=IFCBUILDINGELEMENTPROXY('cycle',$,$,$,$,#41,$,$,$);
        \\#43=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(999.),$,$,$,#7);
        \\#44=IFCAXIS2PLACEMENTLINEAR(#43,$,$);
        \\#45=IFCLINEARPLACEMENT($,#44,$);
        \\#46=IFCBUILDINGELEMENTPROXY('oob',$,$,$,$,#45,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    , .{ k, R - k, w_mid, mid_x, mid_z });
    defer a.free(text);

    var file = try parser.parseBytes(a, text, "linear283.ifc");
    defer file.deinit();

    // 1. Cubic Bezier approximation to quarter circle (within 1 mm).
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(15).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(expected_x, p[0], 1e-3);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), p[1], 1e-10);
        try std.testing.expectApproxEqAbs(expected_z, p[2], 1e-3);
    }
    // 2. Exact rational quadratic NURBS quarter circle (sub-nanometre!).
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(19).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(expected_x, p[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), p[1], 1e-12);
        try std.testing.expectApproxEqAbs(expected_z, p[2], 1e-9);
        const tan = m.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(@cos(S / R), tan[0], 1e-9);
        try std.testing.expectApproxEqAbs(@sin(S / R), tan[2], 1e-9);
    }
    // 3. Exact 3D IfcIndexedPolyCurve with IfcArcIndex.
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(23).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(expected_x, p[0], 1e-10);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), p[1], 1e-12);
        try std.testing.expectApproxEqAbs(expected_z, p[2], 1e-10);
    }
    // 4. 2D IfcIndexedPolyCurve with IfcNonNegativeLengthMeasure.
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(27).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 5.0), p[0], 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 2.5), p[1], 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), p[2], 1e-12);
    }
    // 5. IfcOffsetCurveByDistances on rational B-spline (+2 lateral, +1 vertical).
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(33).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(expected_x - @sin(S / R), p[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), p[1], 1e-9);
        try std.testing.expectApproxEqAbs(expected_z + @cos(S / R), p[2], 1e-9);
    }
    // 6. IfcParameterValue(0.5) on rational quarter circle hits exact midpoint.
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(37).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(mid_x, p[0], 1e-10);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), p[1], 1e-12);
        try std.testing.expectApproxEqAbs(mid_z, p[2], 1e-10);
    }
    // 7. Self-cyclic IfcOffsetCurveByDistances and out-of-range DistanceAlong fail cleanly.
    for ([_]u64{ 42, 46 }) |bad_id| {
        var issues: diagnostics.Issues = .{};
        try std.testing.expect(productPlacementCached(&file, file.byId(bad_id).?, &issues, null) == null);
        try std.testing.expect(issues.has(.unsupported_placement));
    }
}

test "linear placement edge cases: vertical tangents, knot discontinuities, offsets, quadrature, near-collinear arcs, trailing indices, O(N) decode" {
    const a = std.testing.allocator;
    const text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('linear_round1.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\/* #1: Nearly vertical tangents (1e-10, 1e-11, 0) */
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));
        \\#2=IFCCARTESIANPOINT((1.E-10,0.,10.));
        \\#3=IFCCARTESIANPOINT((1.E-11,0.,10.));
        \\#4=IFCCARTESIANPOINT((0.,0.,10.));
        \\#5=IFCBSPLINECURVEWITHKNOTS(1,(#1,#2),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.);
        \\#6=IFCBSPLINECURVEWITHKNOTS(1,(#1,#3),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.);
        \\#7=IFCBSPLINECURVEWITHKNOTS(1,(#1,#4),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.);
        \\#10=IFCLINEARPLACEMENT($,#11,$);#11=IFCAXIS2PLACEMENTLINEAR(#12,$,$);#12=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#5);#13=IFCBUILDINGELEMENTPROXY('v1',$,$,$,$,#10,$,$,$);
        \\#14=IFCLINEARPLACEMENT($,#15,$);#15=IFCAXIS2PLACEMENTLINEAR(#16,$,$);#16=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#6);#17=IFCBUILDINGELEMENTPROXY('v2',$,$,$,$,#14,$,$,$);
        \\#18=IFCLINEARPLACEMENT($,#19,$);#19=IFCAXIS2PLACEMENTLINEAR(#20,$,$);#20=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#7);#21=IFCBUILDINGELEMENTPROXY('v3',$,$,$,$,#18,$,$,$);
        \\/* #2: B-spline knot discontinuity left-sided tangent */
        \\#30=IFCCARTESIANPOINT((5.,0.,0.));
        \\#31=IFCCARTESIANPOINT((10.,0.,0.));
        \\#32=IFCCARTESIANPOINT((10.,5.,0.));
        \\#33=IFCCARTESIANPOINT((10.,10.,0.));
        \\#34=IFCBSPLINECURVEWITHKNOTS(2,(#1,#30,#31,#32,#33),.UNSPECIFIED.,.F.,.F.,(3,2,3),(0.,1.,2.),.UNSPECIFIED.);
        \\#35=IFCLINEARPLACEMENT($,#36,$);#36=IFCAXIS2PLACEMENTLINEAR(#37,$,$);#37=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),2.,$,$,#34);#38=IFCBUILDINGELEMENTPROXY('k_len',$,$,$,$,#35,$,$,$);
        \\#39=IFCLINEARPLACEMENT($,#40,$);#40=IFCAXIS2PLACEMENTLINEAR(#41,$,$);#41=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(1.),2.,$,$,#34);#42=IFCBUILDINGELEMENTPROXY('k_par',$,$,$,$,#39,$,$,$);
        \\/* #3A: Offset curve straight 10m ramp 0->10 at endpoints + extra 1m lateral offset */
        \\#50=IFCBSPLINECURVEWITHKNOTS(1,(#1,#31),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.);
        \\#51=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,0.,#50);
        \\#52=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),10.,0.,0.,#50);
        \\#53=IFCOFFSETCURVEBYDISTANCES(#50,(#51,#52),$);
        \\#54=IFCLINEARPLACEMENT($,#55,$);#55=IFCAXIS2PLACEMENTLINEAR(#56,$,$);#56=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#53);#57=IFCBUILDINGELEMENTPROXY('ramp0',$,$,$,$,#54,$,$,$);
        \\#58=IFCLINEARPLACEMENT($,#59,$);#59=IFCAXIS2PLACEMENTLINEAR(#60,$,$);#60=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),1.,$,$,#53);#61=IFCBUILDINGELEMENTPROXY('ramp10',$,$,$,$,#58,$,$,$);
        \\/* #3B: Piecewise offset breakpoint (0,0),(5,5),(10,0) at s=5 */
        \\#62=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),5.,0.,0.,#50);
        \\#63=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),0.,0.,0.,#50);
        \\#64=IFCOFFSETCURVEBYDISTANCES(#50,(#51,#62,#63),$);
        \\#65=IFCLINEARPLACEMENT($,#66,$);#66=IFCAXIS2PLACEMENTLINEAR(#67,$,$);#67=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#64);#68=IFCBUILDINGELEMENTPROXY('bp5',$,$,$,$,#65,$,$,$);
        \\/* #3C: Circular arc R=10 in XY with constant longitudinal offset g=2 */
        \\#70=IFCCARTESIANPOINTLIST2D(((10.,0.),(7.0710678118654755,7.0710678118654755),(0.,10.)));
        \\#71=IFCINDEXEDPOLYCURVE(#70,(IFCARCINDEX((1,2,3))),.F.);
        \\#72=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,2.,#71);
        \\#73=IFCOFFSETCURVEBYDISTANCES(#71,(#72),$);
        \\#74=IFCLINEARPLACEMENT($,#75,$);#75=IFCAXIS2PLACEMENTLINEAR(#76,$,$);#76=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#73);#77=IFCBUILDINGELEMENTPROXY('circ_long',$,$,$,$,#74,$,$,$);
        \\/* #4A: Rational quadratic X=[0,5,10], weights=[1,100000,1] */
        \\#80=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#1,#30,#31),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,100000.,1.));
        \\#81=IFCLINEARPLACEMENT($,#82,$);#82=IFCAXIS2PLACEMENTLINEAR(#83,$,$);#83=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#80);#84=IFCBUILDINGELEMENTPROXY('w5',$,$,$,$,#81,$,$,$);
        \\#85=IFCLINEARPLACEMENT($,#86,$);#86=IFCAXIS2PLACEMENTLINEAR(#87,$,$);#87=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(8.),$,$,$,#80);#88=IFCBUILDINGELEMENTPROXY('w8',$,$,$,$,#85,$,$,$);
        \\#89=IFCLINEARPLACEMENT($,#90,$);#90=IFCAXIS2PLACEMENTLINEAR(#91,$,$);#91=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(9.),$,$,$,#80);#92=IFCBUILDINGELEMENTPROXY('w9',$,$,$,$,#89,$,$,$);
        \\#93=IFCLINEARPLACEMENT($,#94,$);#94=IFCAXIS2PLACEMENTLINEAR(#95,$,$);#95=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),$,$,$,#80);#96=IFCBUILDINGELEMENTPROXY('w10',$,$,$,$,#93,$,$,$);
        \\/* #4B: Ordinary quadratic X=[0,2,10] with tiny knot domain [0, 1e-16] */
        \\#100=IFCCARTESIANPOINT((2.,0.,0.));
        \\#101=IFCBSPLINECURVEWITHKNOTS(2,(#1,#100,#31),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.E-16),.UNSPECIFIED.);
        \\#102=IFCLINEARPLACEMENT($,#103,$);#103=IFCAXIS2PLACEMENTLINEAR(#104,$,$);#104=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1.),$,$,$,#101);#105=IFCBUILDINGELEMENTPROXY('tiny_dom',$,$,$,$,#102,$,$,$);
        \\/* #5: Near-collinear indexed arc (0,0),(500,1e-9),(1000,0) */
        \\#110=IFCCARTESIANPOINTLIST2D(((0.,0.),(500.,1.E-9),(1000.,0.)));
        \\#111=IFCINDEXEDPOLYCURVE(#110,(IFCARCINDEX((1,2,3))),.F.);
        \\#112=IFCLINEARPLACEMENT($,#113,$);#113=IFCAXIS2PLACEMENTLINEAR(#114,$,$);#114=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#111);#115=IFCBUILDINGELEMENTPROXY('nc0',$,$,$,$,#112,$,$,$);
        \\#116=IFCLINEARPLACEMENT($,#117,$);#117=IFCAXIS2PLACEMENTLINEAR(#118,$,$);#118=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(500.),$,$,$,#111);#119=IFCBUILDINGELEMENTPROXY('nc500',$,$,$,$,#116,$,$,$);
        \\#120=IFCLINEARPLACEMENT($,#121,$);#121=IFCAXIS2PLACEMENTLINEAR(#122,$,$);#122=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1000.),$,$,$,#111);#123=IFCBUILDINGELEMENTPROXY('nc1000',$,$,$,$,#120,$,$,$);
        \\/* #9: Invalid trailing indices in LineIndex and ArcIndex */
        \\#130=IFCCARTESIANPOINTLIST2D(((0.,0.),(10.,0.)));
        \\#131=IFCINDEXEDPOLYCURVE(#130,(IFCLINEINDEX((1,2,99))),.F.);
        \\#132=IFCLINEARPLACEMENT($,#133,$);#133=IFCAXIS2PLACEMENTLINEAR(#134,$,$);#134=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(2.),$,$,$,#131);#135=IFCBUILDINGELEMENTPROXY('bad_line',$,$,$,$,#132,$,$,$);
        \\#136=IFCINDEXEDPOLYCURVE(#130,(IFCLINEINDEX((1,2)),IFCARCINDEX((2,3,99))),.F.);
        \\#137=IFCLINEARPLACEMENT($,#138,$);#138=IFCAXIS2PLACEMENTLINEAR(#139,$,$);#139=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(2.),$,$,$,#136);#140=IFCBUILDINGELEMENTPROXY('bad_arc',$,$,$,$,#137,$,$,$);
        \\/* #10: Parameter-valued offset entries on B-spline */
        \\#150=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(0.),3.,1.,0.,#50);
        \\#151=IFCOFFSETCURVEBYDISTANCES(#50,(#150),$);
        \\#152=IFCLINEARPLACEMENT($,#153,$);#153=IFCAXIS2PLACEMENTLINEAR(#154,$,$);#154=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(4.),$,$,$,#151);#155=IFCBUILDINGELEMENTPROXY('param_off',$,$,$,$,#152,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;

    var file = try parser.parseBytes(a, text, "linear_round1.ifc");
    defer file.deinit();

    // #1: Nearly vertical tangents do not panic and produce valid orthonormal frames.
    for ([_]u64{ 13, 17, 21 }) |id| {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(id).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 5.0), p[2], 1e-9);
        const x = m.transformVec(.{ 1, 0, 0 });
        const y = m.transformVec(.{ 0, 1, 0 });
        const z = m.transformVec(.{ 0, 0, 1 });
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), vec.length(x), 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), vec.length(y), 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), vec.length(z), 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), vec.dot(x, y), 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), x[2], 1e-9);
    }

    // #2: Knot discontinuity at u=1 / s=10 agrees identically on left-sided tangent +X -> (10, 2, 0).
    for ([_]u64{ 38, 42 }) |id| {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(id).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 10.0), p[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), p[1], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), p[2], 1e-9);
        const tan = m.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), tan[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), tan[1], 1e-9);
    }

    // #3A: Linear lateral ramp 0->10 has 45 deg tangent at BOTH endpoints.
    const inv_sqrt2 = 1.0 / @sqrt(2.0);
    {
        var issues: diagnostics.Issues = .{};
        const m0 = productPlacementCached(&file, file.byId(57).?, &issues, null).?;
        const t0 = m0.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(inv_sqrt2, t0[0], 1e-7);
        try std.testing.expectApproxEqAbs(inv_sqrt2, t0[1], 1e-7);

        const m10 = productPlacementCached(&file, file.byId(61).?, &issues, null).?;
        const t10 = m10.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(inv_sqrt2, t10[0], 1e-7);
        try std.testing.expectApproxEqAbs(inv_sqrt2, t10[1], 1e-7);
        const p10 = m10.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(10.0 - inv_sqrt2, p10[0], 1e-6);
        try std.testing.expectApproxEqAbs(10.0 + inv_sqrt2, p10[1], 1e-6);
    }

    // #3B: Piecewise offset breakpoint at s=5 uses left-sided +45 deg derivative.
    {
        var issues: diagnostics.Issues = .{};
        const mb = productPlacementCached(&file, file.byId(68).?, &issues, null).?;
        const tb = mb.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(inv_sqrt2, tb[0], 1e-7);
        try std.testing.expectApproxEqAbs(inv_sqrt2, tb[1], 1e-7);
    }

    // #3C: Constant longitudinal offset g=2 on R=10 circle rotates tangent by atan(2/10).
    {
        var issues: diagnostics.Issues = .{};
        const mc = productPlacementCached(&file, file.byId(77).?, &issues, null).?;
        const phi = 5.0 / 10.0;
        const base_t = V3{ -@sin(phi), @cos(phi), 0 };
        const base_n = V3{ -@cos(phi), -@sin(phi), 0 };
        const expected_tan = vec.normalize(vec.add(base_t, vec.scale(base_n, 2.0 / 10.0))).?;
        const tc = mc.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(expected_tan[0], tc[0], 1e-6);
        try std.testing.expectApproxEqAbs(expected_tan[1], tc[1], 1e-6);
    }

    // #4A: Sharp rational weight spike [1, 100000, 1] converges accurately at 5, 8, 9, 10.
    for ([_]struct { id: u64, x: f64 }{
        .{ .id = 84, .x = 5.0 },
        .{ .id = 88, .x = 8.0 },
        .{ .id = 92, .x = 9.0 },
        .{ .id = 96, .x = 10.0 },
    }) |tc| {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(tc.id).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        try std.testing.expectApproxEqAbs(tc.x, m.transformPoint(.{ 0, 0, 0 })[0], 1e-6);
    }

    // #4B: Tiny knot domain [0, 1e-16] evaluates station 1 to exact X=1.0.
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(105).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), m.transformPoint(.{ 0, 0, 0 })[0], 1e-9);
    }

    // #5: Near-collinear indexed arc (0,0),(500,1e-9),(1000,0) retains sub-micrometre accuracy.
    for ([_]struct { id: u64, x: f64, y: f64 }{
        .{ .id = 115, .x = 0.0, .y = 0.0 },
        .{ .id = 119, .x = 500.0, .y = 1e-9 },
        .{ .id = 123, .x = 1000.0, .y = 0.0 },
    }) |tc| {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(tc.id).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(tc.x, p[0], 1e-7);
        try std.testing.expectApproxEqAbs(tc.y, p[1], 1e-7);
    }

    // #9: Invalid trailing indices rejected even when station lands on valid first segment.
    for ([_]u64{ 135, 140 }) |bad_id| {
        var issues: diagnostics.Issues = .{};
        try std.testing.expect(productPlacementCached(&file, file.byId(bad_id).?, &issues, null) == null);
        try std.testing.expect(issues.has(.unsupported_placement));
    }

    // #10: Parameter-valued offset entry succeeds on B-spline basis.
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(155).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 4.0), p[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 3.0), p[1], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), p[2], 1e-9);
    }

    // #8: 4000-point IfcIndexedPolyCurve evaluates in linear O(N) time.
    var big: std.ArrayListUnmanaged(u8) = .empty;
    defer big.deinit(a);
    try big.appendSlice(a,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('big_ipc.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINTLIST2D((
    );
    const n_pts: usize = 4000;
    for (0..n_pts) |i| {
        if (i > 0) try big.append(a, ',');
        var tmp: [32]u8 = undefined;
        try big.appendSlice(a, std.fmt.bufPrint(&tmp, "({d}.,0.)", .{i}) catch unreachable);
    }
    try big.appendSlice(a,
        \\));
        \\#2=IFCINDEXEDPOLYCURVE(#1,$,.F.);
        \\#3=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(3500.25),$,$,$,#2);
        \\#4=IFCAXIS2PLACEMENTLINEAR(#3,$,$);
        \\#5=IFCLINEARPLACEMENT($,#4,$);
        \\#6=IFCBUILDINGELEMENTPROXY('big',$,$,$,$,#5,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    );
    var big_file = try parser.parseBytes(a, big.items, "big_ipc.ifc");
    defer big_file.deinit();
    var big_issues: diagnostics.Issues = .{};
    const big_m = productPlacementCached(&big_file, big_file.byId(6).?, &big_issues, null).?;
    try std.testing.expect(!big_issues.incomplete());
    try std.testing.expectApproxEqAbs(@as(f64, 3500.25), big_m.transformPoint(.{ 0, 0, 0 })[0], 1e-9);
}

test "linear placement Round-2 edge cases: rational kinks, basis-corner offsets, collapsed offsets, 1e20 spike, shifted knots" {
    const a = std.testing.allocator;
    const text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('linear_round2.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\/* #2: Rational quadratic kink with weights [1, 50/100/1000, 1, 1, 1] */
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));
        \\#2=IFCCARTESIANPOINT((5.,0.,0.));
        \\#3=IFCCARTESIANPOINT((10.,0.,0.));
        \\#4=IFCCARTESIANPOINT((10.,5.,0.));
        \\#5=IFCCARTESIANPOINT((10.,10.,0.));
        \\#10=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#1,#2,#3,#4,#5),.UNSPECIFIED.,.F.,.F.,(3,2,3),(0.,1.,2.),.UNSPECIFIED.,(1.,50.,1.,1.,1.));
        \\#11=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#1,#2,#3,#4,#5),.UNSPECIFIED.,.F.,.F.,(3,2,3),(0.,1.,2.),.UNSPECIFIED.,(1.,100.,1.,1.,1.));
        \\#12=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#1,#2,#3,#4,#5),.UNSPECIFIED.,.F.,.F.,(3,2,3),(0.,1.,2.),.UNSPECIFIED.,(1.,1000.,1.,1.,1.));
        \\#20=IFCLINEARPLACEMENT($,#21,$);#21=IFCAXIS2PLACEMENTLINEAR(#22,$,$);#22=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),2.,$,$,#10);#23=IFCBUILDINGELEMENTPROXY('rk50_l',$,$,$,$,#20,$,$,$);
        \\#24=IFCLINEARPLACEMENT($,#25,$);#25=IFCAXIS2PLACEMENTLINEAR(#26,$,$);#26=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(1.),2.,$,$,#10);#27=IFCBUILDINGELEMENTPROXY('rk50_p',$,$,$,$,#24,$,$,$);
        \\#28=IFCLINEARPLACEMENT($,#29,$);#29=IFCAXIS2PLACEMENTLINEAR(#30,$,$);#30=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),2.,$,$,#11);#31=IFCBUILDINGELEMENTPROXY('rk100_l',$,$,$,$,#28,$,$,$);
        \\#32=IFCLINEARPLACEMENT($,#33,$);#33=IFCAXIS2PLACEMENTLINEAR(#34,$,$);#34=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(1.),2.,$,$,#11);#35=IFCBUILDINGELEMENTPROXY('rk100_p',$,$,$,$,#32,$,$,$);
        \\#36=IFCLINEARPLACEMENT($,#37,$);#37=IFCAXIS2PLACEMENTLINEAR(#38,$,$);#38=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),2.,$,$,#12);#39=IFCBUILDINGELEMENTPROXY('rk1000_l',$,$,$,$,#36,$,$,$);
        \\#40=IFCLINEARPLACEMENT($,#41,$);#41=IFCAXIS2PLACEMENTLINEAR(#42,$,$);#42=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(1.),2.,$,$,#12);#43=IFCBUILDINGELEMENTPROXY('rk1000_p',$,$,$,$,#40,$,$,$);
        \\/* #3A: Offset curve across polyline basis corner (0,0)->(5,0)->(5,5) */
        \\#50=IFCCARTESIANPOINT((5.,5.,0.));
        \\#51=IFCPOLYLINE((#1,#2,#50));
        \\#52=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,1.,0.,#51);
        \\#53=IFCOFFSETCURVEBYDISTANCES(#51,(#52),$);
        \\#54=IFCLINEARPLACEMENT($,#55,$);#55=IFCAXIS2PLACEMENTLINEAR(#56,$,$);#56=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.000001),1.,$,$,#53);#57=IFCBUILDINGELEMENTPROXY('corner_past',$,$,$,$,#54,$,$,$);
        \\#58=IFCLINEARPLACEMENT($,#59,$);#59=IFCAXIS2PLACEMENTLINEAR(#60,$,$);#60=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),1.,$,$,#53);#61=IFCBUILDINGELEMENTPROXY('corner_at',$,$,$,$,#58,$,$,$);
        \\/* #3B: Collapsed offset curves (circle inward by R, and ramp cancelling motion) */
        \\#70=IFCCARTESIANPOINTLIST2D(((10.,0.),(7.0710678118654755,7.0710678118654755),(0.,10.)));
        \\#71=IFCINDEXEDPOLYCURVE(#70,(IFCARCINDEX((1,2,3))),.F.);
        \\#72=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),10.,0.,0.,#71);
        \\#73=IFCOFFSETCURVEBYDISTANCES(#71,(#72),$);
        \\#74=IFCLINEARPLACEMENT($,#75,$);#75=IFCAXIS2PLACEMENTLINEAR(#76,$,$);#76=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#73);#77=IFCBUILDINGELEMENTPROXY('col_arc',$,$,$,$,#74,$,$,$);
        \\#78=IFCBSPLINECURVEWITHKNOTS(1,(#1,#3),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.);
        \\#79=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,0.,#78);
        \\#80=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),0.,0.,-10.,#78);
        \\#81=IFCOFFSETCURVEBYDISTANCES(#78,(#79,#80),$);
        \\#82=IFCLINEARPLACEMENT($,#83,$);#83=IFCAXIS2PLACEMENTLINEAR(#84,$,$);#84=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#81);#85=IFCBUILDINGELEMENTPROXY('col_ramp',$,$,$,$,#82,$,$,$);
        \\/* #3C: Duplicate conflicting offset stations vs duplicate identical stations */
        \\#86=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),1.,0.,0.,#78);
        \\#87=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),3.,0.,0.,#78);
        \\#88=IFCOFFSETCURVEBYDISTANCES(#78,(#86,#87),$);
        \\#89=IFCLINEARPLACEMENT($,#90,$);#90=IFCAXIS2PLACEMENTLINEAR(#91,$,$);#91=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#88);#92=IFCBUILDINGELEMENTPROXY('dup_bad',$,$,$,$,#89,$,$,$);
        \\#93=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),1.,0.,0.,#78);
        \\#94=IFCOFFSETCURVEBYDISTANCES(#78,(#86,#93),$);
        \\#95=IFCLINEARPLACEMENT($,#96,$);#96=IFCAXIS2PLACEMENTLINEAR(#97,$,$);#97=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#94);#98=IFCBUILDINGELEMENTPROXY('dup_ok',$,$,$,$,#95,$,$,$);
        \\/* #4: Extreme 1e20 rational spike fails closed instead of skipping span 0 */
        \\#100=IFCCARTESIANPOINT((15.,0.,0.));
        \\#101=IFCCARTESIANPOINT((20.,0.,0.));
        \\#102=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#1,#2,#3,#100,#101),.UNSPECIFIED.,.F.,.F.,(3,2,3),(0.,1.,2.),.UNSPECIFIED.,(1.,1.E20,1.,1.,1.));
        \\#103=IFCLINEARPLACEMENT($,#104,$);#104=IFCAXIS2PLACEMENTLINEAR(#105,$,$);#105=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1.),$,$,$,#102);#106=IFCBUILDINGELEMENTPROXY('spike20_1',$,$,$,$,#103,$,$,$);
        \\#107=IFCLINEARPLACEMENT($,#108,$);#108=IFCAXIS2PLACEMENTLINEAR(#109,$,$);#109=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#102);#110=IFCBUILDINGELEMENTPROXY('spike20_5',$,$,$,$,#107,$,$,$);
        \\/* #5: Large shifted knot domain [1e15, 1e15 + 1] */
        \\#120=IFCCARTESIANPOINT((2.,0.,0.));
        \\#121=IFCBSPLINECURVEWITHKNOTS(2,(#1,#120,#3),.UNSPECIFIED.,.F.,.F.,(3,3),(1000000000000000.,1000000000000001.),.UNSPECIFIED.);
        \\#122=IFCLINEARPLACEMENT($,#123,$);#123=IFCAXIS2PLACEMENTLINEAR(#124,$,$);#124=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1.),$,$,$,#121);#125=IFCBUILDINGELEMENTPROXY('shift_len',$,$,$,$,#122,$,$,$);
        \\#126=IFCLINEARPLACEMENT($,#127,$);#127=IFCAXIS2PLACEMENTLINEAR(#128,$,$);#128=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(1000000000000000.5),$,$,$,#121);#129=IFCBUILDINGELEMENTPROXY('shift_par',$,$,$,$,#126,$,$,$);
        \\/* #5B: Multi-span un-shiftable second span [0, 1e15, 1e15 + 1] fails closed on unconverged inversion */
        \\#130=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3,#100,#101),.UNSPECIFIED.,.F.,.F.,(3,2,3),(0.,1000000000000000.,1000000000000001.),.UNSPECIFIED.);
        \\#131=IFCLINEARPLACEMENT($,#132,$);#132=IFCAXIS2PLACEMENTLINEAR(#133,$,$);#133=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(11.),$,$,$,#130);#134=IFCBUILDINGELEMENTPROXY('unshift_fail',$,$,$,$,#131,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;

    var file = try parser.parseBytes(a, text, "linear_round2.ifc");
    defer file.deinit();

    // #2: Rational knot discontinuities agree identically for weights 50, 100, 1000.
    for ([_]u64{ 23, 27, 31, 35, 39, 43 }) |id| {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(id).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 10.0), p[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), p[1], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), p[2], 1e-9);
        const tan = m.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), tan[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), tan[1], 1e-9);
    }

    // #3A: Polyline basis corner at s=5.000001 stays in +Y segment -> (4, 0.000001, 1); at s=5.0 uses +X -> (5, 1, 1).
    {
        var issues: diagnostics.Issues = .{};
        const m_past = productPlacementCached(&file, file.byId(57).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m_past.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 4.0), p[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0.000001), p[1], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), p[2], 1e-9);
        const t_past = m_past.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), t_past[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), t_past[1], 1e-9);

        const m_at = productPlacementCached(&file, file.byId(61).?, &issues, null).?;
        const p_at = m_at.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 5.0), p_at[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), p_at[1], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), p_at[2], 1e-9);
        const t_at = m_at.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), t_at[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), t_at[1], 1e-9);
    }

    // #3B & #3C: Collapsed offset curves and conflicting duplicate stations fail closed.
    for ([_]u64{ 77, 85, 92 }) |bad_id| {
        var issues: diagnostics.Issues = .{};
        try std.testing.expect(productPlacementCached(&file, file.byId(bad_id).?, &issues, null) == null);
        try std.testing.expect(issues.has(.unsupported_placement));
    }
    // Identical duplicate offset station succeeds cleanly.
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(98).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 5.0), p[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), p[1], 1e-9);
    }

    // #4: 1e20 rational spike fails closed instead of skipping span 0.
    for ([_]u64{ 106, 110 }) |bad_id| {
        var issues: diagnostics.Issues = .{};
        try std.testing.expect(productPlacementCached(&file, file.byId(bad_id).?, &issues, null) == null);
        try std.testing.expect(issues.has(.unsupported_placement));
    }

    // #5: Shifted knot domain [1e15, 1e15 + 1] retains full f64 precision.
    {
        var issues: diagnostics.Issues = .{};
        const m_len = productPlacementCached(&file, file.byId(125).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), m_len.transformPoint(.{ 0, 0, 0 })[0], 1e-9);

        const m_par = productPlacementCached(&file, file.byId(129).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        // Quadratic Bezier (0, 2, 10) at t=0.5: 0.25*0 + 0.5*2 + 0.25*10 = 3.5.
        try std.testing.expectApproxEqAbs(@as(f64, 3.5), m_par.transformPoint(.{ 0, 0, 0 })[0], 1e-9);
    }
    // #5B: Un-shiftable coarse-ULP second span fails closed when residual exceeds len_tol.
    {
        var issues: diagnostics.Issues = .{};
        try std.testing.expect(productPlacementCached(&file, file.byId(134).?, &issues, null) == null);
        try std.testing.expect(issues.has(.unsupported_placement));
    }
}

test "linear placement Round-3 edge cases: translated B-splines (1e4..1e8 m) and collapsed longitudinal ramps" {
    const a = std.testing.allocator;
    const text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('linear_round3.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\/* #1: Translated ordinary and rational quadratics at 1e4, 1e6, 1e8 m */
        \\#1=IFCCARTESIANPOINT((10000.,0.,0.));
        \\#2=IFCCARTESIANPOINT((10002.,0.,0.));
        \\#3=IFCCARTESIANPOINT((10010.,0.,0.));
        \\#4=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.);
        \\#5=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#1,#2,#3),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,50.,1.));
        \\#10=IFCCARTESIANPOINT((1000000.,0.,0.));
        \\#11=IFCCARTESIANPOINT((1000002.,0.,0.));
        \\#12=IFCCARTESIANPOINT((1000010.,0.,0.));
        \\#13=IFCBSPLINECURVEWITHKNOTS(2,(#10,#11,#12),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.);
        \\#14=IFCCARTESIANPOINT((100000000.,0.,0.));
        \\#15=IFCCARTESIANPOINT((100000002.,0.,0.));
        \\#16=IFCCARTESIANPOINT((100000010.,0.,0.));
        \\#17=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#14,#15,#16),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,50.,1.));
        \\#20=IFCLINEARPLACEMENT($,#21,$);#21=IFCAXIS2PLACEMENTLINEAR(#22,$,$);#22=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1.),$,$,$,#4);#23=IFCBUILDINGELEMENTPROXY('t4_1',$,$,$,$,#20,$,$,$);
        \\#24=IFCLINEARPLACEMENT($,#25,$);#25=IFCAXIS2PLACEMENTLINEAR(#26,$,$);#26=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#4);#27=IFCBUILDINGELEMENTPROXY('t4_5',$,$,$,$,#24,$,$,$);
        \\#28=IFCLINEARPLACEMENT($,#29,$);#29=IFCAXIS2PLACEMENTLINEAR(#30,$,$);#30=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#5);#31=IFCBUILDINGELEMENTPROXY('tr4_5',$,$,$,$,#28,$,$,$);
        \\#32=IFCLINEARPLACEMENT($,#33,$);#33=IFCAXIS2PLACEMENTLINEAR(#34,$,$);#34=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#13);#35=IFCBUILDINGELEMENTPROXY('t6_5',$,$,$,$,#32,$,$,$);
        \\#36=IFCLINEARPLACEMENT($,#37,$);#37=IFCAXIS2PLACEMENTLINEAR(#38,$,$);#38=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#17);#39=IFCBUILDINGELEMENTPROXY('tr8_5',$,$,$,$,#36,$,$,$);
        \\/* #2: Collapsed longitudinal ramps (0,0)->(10,-10) on ordinary & rational [1,50,1] quadratics */
        \\#50=IFCCARTESIANPOINT((0.,0.,0.));
        \\#51=IFCCARTESIANPOINT((2.,0.,0.));
        \\#52=IFCCARTESIANPOINT((10.,0.,0.));
        \\#53=IFCBSPLINECURVEWITHKNOTS(2,(#50,#51,#52),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.);
        \\#54=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#50,#51,#52),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,50.,1.));
        \\#55=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,0.,#53);
        \\#56=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),0.,0.,-10.,#53);
        \\#57=IFCOFFSETCURVEBYDISTANCES(#53,(#55,#56),$);
        \\#58=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,0.,#54);
        \\#59=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),0.,0.,-10.,#54);
        \\#60=IFCOFFSETCURVEBYDISTANCES(#54,(#58,#59),$);
        \\#61=IFCLINEARPLACEMENT($,#62,$);#62=IFCAXIS2PLACEMENTLINEAR(#63,$,$);#63=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#57);#64=IFCBUILDINGELEMENTPROXY('co_0',$,$,$,$,#61,$,$,$);
        \\#65=IFCLINEARPLACEMENT($,#66,$);#66=IFCAXIS2PLACEMENTLINEAR(#67,$,$);#67=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#57);#68=IFCBUILDINGELEMENTPROXY('co_5',$,$,$,$,#65,$,$,$);
        \\#69=IFCLINEARPLACEMENT($,#70,$);#70=IFCAXIS2PLACEMENTLINEAR(#71,$,$);#71=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),$,$,$,#57);#72=IFCBUILDINGELEMENTPROXY('co_10',$,$,$,$,#69,$,$,$);
        \\#73=IFCLINEARPLACEMENT($,#74,$);#74=IFCAXIS2PLACEMENTLINEAR(#75,$,$);#75=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#60);#76=IFCBUILDINGELEMENTPROXY('cr_0',$,$,$,$,#73,$,$,$);
        \\#77=IFCLINEARPLACEMENT($,#78,$);#78=IFCAXIS2PLACEMENTLINEAR(#79,$,$);#79=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#60);#80=IFCBUILDINGELEMENTPROXY('cr_5',$,$,$,$,#77,$,$,$);
        \\#81=IFCLINEARPLACEMENT($,#82,$);#82=IFCAXIS2PLACEMENTLINEAR(#83,$,$);#83=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),$,$,$,#60);#84=IFCBUILDINGELEMENTPROXY('cr_10',$,$,$,$,#81,$,$,$);
        \\/* #2B: Cancelling longitudinal ramp WITH nonzero lateral ramp yields exact +Y tangent */
        \\#90=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),5.,0.,-10.,#54);
        \\#91=IFCOFFSETCURVEBYDISTANCES(#54,(#58,#90),$);
        \\#92=IFCLINEARPLACEMENT($,#93,$);#93=IFCAXIS2PLACEMENTLINEAR(#94,$,$);#94=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),$,$,$,#91);#95=IFCBUILDINGELEMENTPROXY('lat_only',$,$,$,$,#92,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;

    var file = try parser.parseBytes(a, text, "linear_round3.ifc");
    defer file.deinit();

    // #1: Translated quadratics at 1e4, 1e6, 1e8 m evaluate exact coordinates.
    for ([_]struct { id: u64, x: f64 }{
        .{ .id = 23, .x = 10001.0 },
        .{ .id = 27, .x = 10005.0 },
        .{ .id = 31, .x = 10005.0 },
        .{ .id = 35, .x = 1000005.0 },
        .{ .id = 39, .x = 100000005.0 },
    }) |tc| {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(tc.id).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        try std.testing.expectApproxEqAbs(tc.x, m.transformPoint(.{ 0, 0, 0 })[0], 1e-6);
    }

    // #2: Collapsed longitudinal ramps on ordinary & rational quadratics fail closed at s=0, 5, 10.
    for ([_]u64{ 64, 68, 72, 76, 80, 84 }) |bad_id| {
        var issues: diagnostics.Issues = .{};
        try std.testing.expect(productPlacementCached(&file, file.byId(bad_id).?, &issues, null) == null);
        try std.testing.expect(issues.has(.unsupported_placement));
    }

    // #2B: Cancelling longitudinal ramp with nonzero lateral ramp yields exact +Y tangent at (0, 5, 0).
    {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(95).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const p = m.transformPoint(.{ 0, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), p[0], 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 5.0), p[1], 1e-9);
        const tan = m.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), tan[0], 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), tan[1], 1e-12);
    }
}

test "linear placement offset curves inherit the selected polyline span and speed" {
    const text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('','',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINT((500000.,6000000.));
        \\#2=IFCCARTESIANPOINT((500000.,6000010.1));
        \\#3=IFCCARTESIANPOINT((500100.,6000010.1));
        \\#4=IFCPOLYLINE((#1,#2,#3));
        \\#5=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,0.,#4);
        \\#6=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(20.),$,$,20.,#4);
        \\#7=IFCOFFSETCURVEBYDISTANCES(#4,(#5,#6),$);
        \\#8=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,$,$,#7);
        \\#9=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(20.),20.,$,$,#7);
        \\#10=IFCOFFSETCURVEBYDISTANCES(#7,(#8,#9),$);
        \\#11=IFCPOLYLINE((#1,#2));
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try parser.parseBytes(std.testing.allocator, text, "offset.ifc");
    defer file.deinit();
    var ancestors: [8]u64 = undefined;
    const curve = file.byId(10).?;
    for ([_]f64{ 10.0995, 10.1, 10.10000000005, 10.1000000002, 10.1005 }) |s| {
        const span = linearCurveFrameSpan(&file, curve, .{ .length = s }, &ancestors, 0, null).?;
        const incoming = s <= 10.10000000005;
        try std.testing.expectEqual(if (incoming) @as(f64, 0) else 10.1, span.seg_lo);
        try std.testing.expectEqual(if (incoming) @as(f64, 10.1) else 20, span.seg_hi);
        // Inner longitudinal slope doubles speed, outer lateral slope is one.
        const velocity: V3 = if (incoming) .{ -1, 2, 0 } else .{ 2, 1, 0 };
        const tangent = span.frame.transformVec(.{ 1, 0, 0 });
        for (velocity, tangent) |v, t| try std.testing.expectApproxEqAbs(v, span.linear_speed.? * t, 1e-12);
    }
    const extended = linearAxisCurveFrameSpan(&file, file.byId(11).?, 120, null).?;
    try std.testing.expectEqual(std.math.inf(f64), extended.seg_hi);
    try std.testing.expect(linearAxisCurveFrameSpan(&file, file.byId(4).?, 120, null) == null);
}

test "linear placement Round-4 edge cases: curved d_long=-1 ramps and nested straight collapsed offsets" {
    const a = std.testing.allocator;
    const text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('linear_round4.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\/* #1: Radius-10 quarter circle (indexed arc & rational B-spline) with d_long=-1, d_lat=+0.5 at s=5 */
        \\#1=IFCCARTESIANPOINTLIST2D(((10.,0.),(7.0710678118654755,7.0710678118654755),(0.,10.)));
        \\#2=IFCINDEXEDPOLYCURVE(#1,(IFCARCINDEX((1,2,3))),.F.);
        \\#3=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,0.,#2);
        \\#4=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),5.,0.,-10.,#2);
        \\#5=IFCOFFSETCURVEBYDISTANCES(#2,(#3,#4),$);
        \\#6=IFCLINEARPLACEMENT($,#7,$);#7=IFCAXIS2PLACEMENTLINEAR(#8,$,$);#8=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#5);#9=IFCBUILDINGELEMENTPROXY('arc_curved',$,$,$,$,#6,$,$,$);
        \\#10=IFCCARTESIANPOINT((10.,0.,0.));
        \\#11=IFCCARTESIANPOINT((10.,10.,0.));
        \\#12=IFCCARTESIANPOINT((0.,10.,0.));
        \\#13=IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#10,#11,#12),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,0.7071067811865476,1.));
        \\#14=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,0.,#13);
        \\#15=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),5.,0.,-10.,#13);
        \\#16=IFCOFFSETCURVEBYDISTANCES(#13,(#14,#15),$);
        \\#17=IFCLINEARPLACEMENT($,#18,$);#18=IFCAXIS2PLACEMENTLINEAR(#19,$,$);#19=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#16);#20=IFCBUILDINGELEMENTPROXY('rat_curved',$,$,$,$,#17,$,$,$);
        \\/* #2: Nested straight 10m basis: inner +10 ramp (speed 2.0), outer -20 ramp (collapsed identically) */
        \\#30=IFCCARTESIANPOINT((0.,0.,0.));
        \\#31=IFCBSPLINECURVEWITHKNOTS(1,(#30,#10),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.);
        \\#32=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,0.,#31);
        \\#33=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),0.,0.,10.,#31);
        \\#34=IFCOFFSETCURVEBYDISTANCES(#31,(#32,#33),$);
        \\#35=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),0.,0.,0.,#34);
        \\#36=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),0.,0.,-20.,#34);
        \\#37=IFCOFFSETCURVEBYDISTANCES(#34,(#35,#36),$);
        \\#38=IFCLINEARPLACEMENT($,#39,$);#39=IFCAXIS2PLACEMENTLINEAR(#40,$,$);#40=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#37);#41=IFCBUILDINGELEMENTPROXY('nest_0',$,$,$,$,#38,$,$,$);
        \\#42=IFCLINEARPLACEMENT($,#43,$);#43=IFCAXIS2PLACEMENTLINEAR(#44,$,$);#44=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#37);#45=IFCBUILDINGELEMENTPROXY('nest_5',$,$,$,$,#42,$,$,$);
        \\#46=IFCLINEARPLACEMENT($,#47,$);#47=IFCAXIS2PLACEMENTLINEAR(#48,$,$);#48=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),$,$,$,#37);#49=IFCBUILDINGELEMENTPROXY('nest_10',$,$,$,$,#46,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;

    var file = try parser.parseBytes(a, text, "linear_round4.ifc");
    defer file.deinit();

    // #1: At s=5 on R=10 circle (phi=0.5), P'(5) = (1 - 1 - 0.1*2.5)*T + (0.1*(-5) + 0.5)*N = -0.25*T -> unit tangent -T(5)!
    const phi: f64 = 0.5;
    const expected_tan = V3{ @sin(phi), -@cos(phi), 0.0 };
    for ([_]u64{ 9, 20 }) |id| {
        var issues: diagnostics.Issues = .{};
        const m = productPlacementCached(&file, file.byId(id).?, &issues, null).?;
        try std.testing.expect(!issues.incomplete());
        const tan = m.transformVec(.{ 1, 0, 0 });
        try std.testing.expectApproxEqAbs(expected_tan[0], tan[0], 1e-6);
        try std.testing.expectApproxEqAbs(expected_tan[1], tan[1], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), tan[2], 1e-9);
    }

    // #2: Nested straight +10 inner / -20 outer collapsed offset fails closed at stations 0, 5, 10.
    for ([_]u64{ 41, 45, 49 }) |bad_id| {
        var issues: diagnostics.Issues = .{};
        try std.testing.expect(productPlacementCached(&file, file.byId(bad_id).?, &issues, null) == null);
        try std.testing.expect(issues.has(.unsupported_placement));
    }
}

test "profile arcs respect unordered Cartesian and parameter trims" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC2X3", &.{
        "#1=IFCCARTESIANPOINT((10.,20.));",
        "#2=IFCDIRECTION((0.,1.));",
        "#3=IFCAXIS2PLACEMENT2D(#1,#2);",
        "#4=IFCELLIPSE(#3,4.,2.);",
        "#5=IFCCARTESIANPOINT((10.,24.));",
        "#6=IFCCARTESIANPOINT((8.,20.));",
        "#7=IFCCARTESIANPOINT((7.,20.));",
        "#8=IFCTRIMMEDCURVE(#4,(#5,IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(3.141592653589793),#6),.T.,.CARTESIAN.);",
        "#9=IFCTRIMMEDCURVE(#4,(#5,IFCPARAMETERVALUE(0.)),(#6,IFCPARAMETERVALUE(3.141592653589793)),.T.,.PARAMETER.);",
        "#10=IFCTRIMMEDCURVE(#4,(#5),(#7),.T.,.CARTESIAN.);",
        "#11=IFCCARTESIANPOINT((7.999999,20.));",
        "#12=IFCTRIMMEDCURVE(#4,(#5),(IFCPARAMETERVALUE(1.5707963267948966),#11),.T.,.CARTESIAN.);",
        "#13=IFCTRIMMEDCURVE(#4,(#5),(#7,IFCPARAMETERVALUE(1.5707963267948966)),.T.,.CARTESIAN.);",
        "#14=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#15=IFCUNITASSIGNMENT((#14));",
        "#16=IFCPROJECT('p',$,$,$,$,$,$,(),#15);",
    });
    var file = try parser.parseBytes(a, src, "trim.ifc");
    defer file.deinit();
    var pts: std.ArrayListUnmanaged(V2) = .empty;
    defer pts.deinit(a);
    try arcForwardPoints2D(&file, a, file.byId(8).?, &pts, null, null);
    try std.testing.expectApproxEqAbs(@as(f64, 0), vec.distance2(pts.items[pts.items.len - 1], .{ 8, 20 }), 1e-10);
    pts.clearRetainingCapacity();
    try arcForwardPoints2D(&file, a, file.byId(9).?, &pts, null, null);
    try std.testing.expectApproxEqAbs(@as(f64, 0), vec.distance2(pts.items[pts.items.len - 1], .{ 10, 16 }), 1e-10);
    try std.testing.expectError(error.MalformedGeometry, arcForwardPoints2D(&file, a, file.byId(10).?, &pts, null, null));
    pts.clearRetainingCapacity();
    try arcForwardPoints2D(&file, a, file.byId(12).?, &pts, null, null);
    try std.testing.expectApproxEqAbs(@as(f64, 0), vec.distance2(pts.items[pts.items.len - 1], .{ 8, 20 }), 1e-10);
    try std.testing.expectError(error.MalformedGeometry, arcForwardPoints2D(&file, a, file.byId(13).?, &pts, null, null));
}

test "Cartesian mapped transforms follow IFC bases and per-axis scales" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((10.,20.,30.));",
        "#2=IFCCARTESIANPOINT((10.,20.));",
        "#3=IFCDIRECTION((2.,0.,2.));",
        "#4=IFCDIRECTION((1.,-3.,8.));",
        "#5=IFCDIRECTION((1.,0.,0.));",
        "#6=IFCDIRECTION((-1.,0.,0.));",
        "#7=IFCDIRECTION((1.,0.));",
        "#8=IFCDIRECTION((1.,1.));",
        "#9=IFCDIRECTION((1.,-1.));",
        "#10=IFCDIRECTION((0.,-1.,0.));",
        "#11=IFCDIRECTION((1.,-1.E-20,0.));",
        "#101=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,2.,$,3.,4.);",
        "#102=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,2.,$,$,$);",
        "#103=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,$,$);",
        "#104=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM(#3,#4,#1,2.,$,3.,4.);",
        "#105=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#6,$,#1,1.,$);",
        "#106=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,#5);",
        "#107=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,#6);",
        "#108=IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM($,$,#2,2.,3.);",
        "#109=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,#7,#2,1.);",
        "#110=IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM(#8,#9,#2,2.,3.);",
        "#111=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#2,$);",
        "#112=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,#10,#1,1.,$);",
        "#113=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,2.,$,$,4.);",
        "#114=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,$,$,3.,$);",
        "#115=IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM($,$,#2,2.,$);",
        "#116=IFCCARTESIANTRANSFORMATIONOPERATOR2D(#8,$,#2,2.);",
        "#117=IFCCARTESIANTRANSFORMATIONOPERATOR2D(#7,#7,#2,1.);",
        "#118=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,#11,#1,1.,$);",
    });
    var file = try parser.parseBytes(a, src, "cartesian-bases.ifc");
    defer file.deinit();
    const owned = try a.dupe(u8, src);
    var store = try parser.RecordStore.initOwned(a, owned);
    defer store.deinit();
    var sparse = IfcFile.init(a, "cartesian-bases-sparse.ifc");
    defer sparse.deinit();
    try sparse.loadFromRecordStore(&store);

    const q = @sqrt(@as(f64, 0.5));
    const cases = [_]struct { id: u64, expected: V3 }{
        .{ .id = 101, .expected = .{ 12, 26, 42 } },
        .{ .id = 102, .expected = .{ 12, 24, 36 } },
        .{ .id = 103, .expected = .{ 11, 22, 33 } },
        .{ .id = 104, .expected = .{ 12, 14, 42 } },
        // Default Axis2 is projected from global Y, which can give a
        // reflection even when Axis2 itself is omitted.
        .{ .id = 105, .expected = .{ 9, 22, 33 } },
        .{ .id = 106, .expected = .{ 13, 21, 32 } },
        .{ .id = 107, .expected = .{ 7, 21, 28 } },
        .{ .id = 108, .expected = .{ 12, 26, 3 } },
        .{ .id = 109, .expected = .{ 12, 19, 3 } },
        .{ .id = 110, .expected = .{ 10 + 8 * q, 20 - 4 * q, 3 } },
        .{ .id = 111, .expected = .{ 11, 22, 3 } },
        .{ .id = 112, .expected = .{ 11, 18, 33 } },
        .{ .id = 113, .expected = .{ 12, 24, 42 } },
        .{ .id = 114, .expected = .{ 11, 26, 33 } },
        .{ .id = 115, .expected = .{ 12, 24, 3 } },
        .{ .id = 116, .expected = .{ 10 - 2 * q, 20 + 6 * q, 3 } },
        // IfcBaseAxis chooses the positive complement for zero 2D dot.
        .{ .id = 117, .expected = .{ 11, 22, 3 } },
        // Even a tiny but unambiguous Axis2 projection chooses reflection.
        .{ .id = 118, .expected = .{ 11, 18, 33 } },
    };
    for (cases) |case| {
        var issues: diagnostics.Issues = .{};
        const ct = file.byId(case.id).?;
        const reported = cartesianTransform(&file, ct, &issues);
        try std.testing.expectEqual(@as(u32, 0), issues.bits);
        const unreported = cartesianTransform(&file, ct, null);
        try std.testing.expectEqualSlices(f64, &reported.m, &unreported.m);
        const actual = reported.transformPoint(.{ 1, 2, 3 });
        for (actual, case.expected) |got, expected| try std.testing.expectApproxEqAbs(expected, got, 1e-12);
        var sparse_issues: diagnostics.Issues = .{};
        const sparse_transform = cartesianTransform(&sparse, sparse.byId(case.id).?, &sparse_issues);
        try std.testing.expectEqual(@as(u32, 0), sparse_issues.bits);
        try std.testing.expectEqualSlices(f64, &reported.m, &sparse_transform.m);
    }
}

test "physical selection skips non-body roots but explicit FootPrint and alternate bodies still resolve (#134)" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,4.);",
        "#4=IFCEXTRUDEDAREASOLID(#2,$,#1,5.);",
        "#5=IFCEXTRUDEDAREASOLID(#2,$,#1,6.);",
        "#10=IFCSHAPEREPRESENTATION($,'aXiS','SweptSolid',(#3));",
        "#11=IFCSHAPEREPRESENTATION($,'CoG','SweptSolid',(#3));",
        "#12=IFCSHAPEREPRESENTATION($,'Box','SweptSolid',(#3));",
        "#13=IFCSHAPEREPRESENTATION($,'Annotation','SweptSolid',(#3));",
        "#14=IFCSHAPEREPRESENTATION($,'FOOTPRINT','SweptSolid',(#4));",
        "#15=IFCSHAPEREPRESENTATION($,'Profile','SweptSolid',(#3));",
        "#16=IFCSHAPEREPRESENTATION($,'Surface','SweptSolid',(#3));",
        "#17=IFCSHAPEREPRESENTATION($,'Reference','SweptSolid',(#3));",
        "#18=IFCSHAPEREPRESENTATION($,'clearance','SweptSolid',(#3));",
        "#19=IFCSHAPEREPRESENTATION($,'Lighting','SweptSolid',(#3));",
        "#20=IFCSHAPEREPRESENTATION($,'Body-FallBack','SweptSolid',(#5));",
        "#21=IFCSHAPEREPRESENTATION($,'Bdy','SweptSolid',(#5));",
        "#22=IFCSHAPEREPRESENTATION($,$,'SweptSolid',(#5));",
        "#23=IFCSHAPEREPRESENTATION($,'bOdY','SweptSolid',(#5));",
        "#30=IFCPRODUCTDEFINITIONSHAPE($,$,(#10,#11,#12,#13,#14,#15,#16,#17,#18,#19));",
        "#31=IFCPRODUCTDEFINITIONSHAPE($,$,(#10,#20,#18));",
        "#32=IFCPRODUCTDEFINITIONSHAPE($,$,(#18,#21,#14));",
        "#33=IFCPRODUCTDEFINITIONSHAPE($,$,(#22,#18));",
        "#34=IFCPRODUCTDEFINITIONSHAPE($,$,(#14,#21,#23,#18));",
        "#40=IFCSPACE('s',$,$,$,$,$,#30,$,$,$,$);",
        "#41=IFCWALL('a',$,$,$,$,$,#31,$,$);",
        "#42=IFCWALL('b',$,$,$,$,$,#32,$,$);",
        "#43=IFCWALL('c',$,$,$,$,$,#33,$,$);",
        "#44=IFCSPACE('d',$,$,$,$,$,#34,$,$,$,$);",
    });
    var file = try parser.parseBytes(a, src, "identifier.ifc");
    defer file.deinit();
    for (40..45) |id| {
        const product = file.byId(id).?;
        const solid = resolveProductSolid(&file, product);
        const items = try resolveProductBodyItems(&file, a, product);
        defer if (items) |owned| a.free(owned);
        var report: diagnostics.Report = .{ .capture_details = false };
        var observer = diagnostics.Product{ .report = &report, .id = id };
        const reported = try resolveProductItemsReported(&file, a, product, &observer, false, null);
        defer if (reported) |owned| a.free(owned);
        try std.testing.expectEqual(0, observer.counts.attempted_items);
        try std.testing.expectEqual(id >= 41 and id <= 43, observer.issues.has(.representation_fallback));
        if (id == 40) {
            try std.testing.expect(solid == null and items == null and reported == null);
        } else {
            try std.testing.expectEqual(5, solid.?.solid.id);
            for ([_][]const BodyItem{ items.?, reported.? }) |resolved| {
                try std.testing.expectEqual(1, resolved.len);
                try std.testing.expectEqual(5, resolved[0].item.id);
            }
        }
        if (product.isType("IFCSPACE")) {
            try std.testing.expect(hasAnalyticalFootprint(&file, product));
            const analytical = (try resolveProductItemsReported(&file, a, product, &observer, true, null)).?;
            defer a.free(analytical);
            try std.testing.expectEqual(1, analytical.len);
            try std.testing.expectEqual(4, analytical[0].item.id);
            try std.testing.expectEqual(0, observer.issues.bits);
        }
    }
}

test "representation walker: direct and nested mapped solids and facets compose transforms" {
    const a = std.testing.allocator;
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('mapped traversal'),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));
        \\#2=IFCCARTESIANPOINT((10.,0.,0.));
        \\#3=IFCCARTESIANPOINT((0.,20.,0.));
        \\#4=IFCCARTESIANPOINT((1.,2.,0.));
        \\#5=IFCAXIS2PLACEMENT3D(#1,$,$);
        \\#6=IFCAXIS2PLACEMENT3D(#4,$,$);
        \\#7=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#2,1.,$);
        \\#8=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#3,1.,$);
        \\#9=IFCDIRECTION((0.,0.,1.));
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);
        \\#11=IFCEXTRUDEDAREASOLID(#10,$,#9,3.);
        \\#12=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#11));
        \\#13=IFCREPRESENTATIONMAP(#5,#12);
        \\#14=IFCMAPPEDITEM(#13,#7);
        \\#15=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#14));
        \\#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
        \\#17=IFCCOLUMN('direct-solid',$,'direct',$,$,$,#16,$);
        \\#20=IFCREPRESENTATIONMAP(#6,#12);
        \\#21=IFCMAPPEDITEM(#20,#8);
        \\#22=IFCSHAPEREPRESENTATION($,$,'MappedRepresentation',(#21));
        \\#23=IFCREPRESENTATIONMAP(#5,#22);
        \\#24=IFCMAPPEDITEM(#23,#7);
        \\#25=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#24));
        \\#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));
        \\#27=IFCCOLUMN('nested-solid',$,'nested',$,$,$,#26,$);
        \\#30=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));
        \\#31=IFCTRIANGULATEDFACESET(#30,$,.T.,((1,2,3)),$);
        \\#32=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#31));
        \\#33=IFCREPRESENTATIONMAP(#5,#32);
        \\#34=IFCMAPPEDITEM(#33,#7);
        \\#35=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#34));
        \\#36=IFCPRODUCTDEFINITIONSHAPE($,$,(#35));
        \\#37=IFCCOLUMN('direct-facet',$,'direct facet',$,$,$,#36,$);
        \\#40=IFCREPRESENTATIONMAP(#6,#32);
        \\#41=IFCMAPPEDITEM(#40,#8);
        \\#42=IFCSHAPEREPRESENTATION($,$,'MappedRepresentation',(#41));
        \\#43=IFCREPRESENTATIONMAP(#5,#42);
        \\#44=IFCMAPPEDITEM(#43,#7);
        \\#45=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#44));
        \\#46=IFCPRODUCTDEFINITIONSHAPE($,$,(#45));
        \\#47=IFCCOLUMN('nested-facet',$,'nested facet',$,$,$,#46,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try parser.parseBytes(a, src, "mapped-traversal.ifc");
    defer file.deinit();

    var colors: ColorIndex = .{};
    defer colors.deinit(a);
    for ([_]u64{ 11, 21, 24 }) |id| try colors.by_item.put(a, id, .{ .r = 1, .g = 0, .b = 0 });
    for ([_]?u64{ 24, 21, null }) |expected| {
        const styled = (try resolveStyledBodyItems(&file, a, file.byId(27).?, &colors)).?;
        defer a.free(styled);
        try std.testing.expectEqual(expected, styled[0].mapped_style_id);
        try std.testing.expectEqual(@as(u64, 11), styled[0].item.id);
        if (expected) |id| _ = colors.by_item.remove(id);
    }

    const direct_solid = resolveProductSolid(&file, file.byId(17).?).?;
    try std.testing.expectEqual(@as(u32, 11), direct_solid.solid.id);
    const direct_origin = direct_solid.transform.transformPoint(.{ 0, 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f64, 10), direct_origin[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), direct_origin[1], 1e-9);

    const nested_solid = resolveProductSolid(&file, file.byId(27).?).?;
    try std.testing.expectEqual(@as(u32, 11), nested_solid.solid.id);
    const nested_origin = nested_solid.transform.transformPoint(.{ 0, 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f64, 9), nested_origin[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 18), nested_origin[1], 1e-9);

    const direct_facets = (try resolveProductBodyItems(&file, a, file.byId(37).?)).?;
    defer a.free(direct_facets);
    try std.testing.expectEqual(@as(usize, 1), direct_facets.len);
    try std.testing.expectEqual(@as(u32, 31), direct_facets[0].item.id);
    const direct_facet_origin = direct_facets[0].transform.transformPoint(.{ 0, 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f64, 10), direct_facet_origin[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), direct_facet_origin[1], 1e-9);

    const nested_facets = (try resolveProductBodyItems(&file, a, file.byId(47).?)).?;
    defer a.free(nested_facets);
    try std.testing.expectEqual(@as(usize, 1), nested_facets.len);
    try std.testing.expectEqual(@as(u32, 31), nested_facets[0].item.id);
    const nested_facet_origin = nested_facets[0].transform.transformPoint(.{ 0, 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f64, 9), nested_facet_origin[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 18), nested_facet_origin[1], 1e-9);

    const body_items = (try resolveProductBodyItems(&file, a, file.byId(27).?)).?;
    defer a.free(body_items);
    try std.testing.expectEqual(@as(usize, 1), body_items.len);
    try std.testing.expect(body_items[0].via_map);
    try std.testing.expectEqual(@as(?u64, 23), body_items[0].representation_map_id);
    const body_origin = body_items[0].transform.transformPoint(.{ 0, 0, 0 });
    try std.testing.expectApproxEqAbs(nested_origin[0], body_origin[0], 1e-9);
    try std.testing.expectApproxEqAbs(nested_origin[1], body_origin[1], 1e-9);
}

test "IfcIndexedPolygonalFaceWithVoids: window-frame hole is not filled" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(4.,0.,0.),(4.,3.,0.),(0.,3.,0.),(0.5,0.5,0.),(3.5,0.5,0.),(3.5,2.5,0.),(0.5,2.5,0.)));",
        "#2=IFCINDEXEDPOLYGONALFACEWITHVOIDS((1,2,3,4),((5,6,7,8)));",
        "#3=IFCPOLYGONALFACESET(#1,.T.,(#2),$);",
        "#10=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#3));",
        "#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));",
        "#20=IFCWINDOW('G',$,'Win',$,$,$,#11,$,1.0,1.0,.WINDOW.,.NOTDEFINED.,$);",
    });
    var file = try parser.parseBytes(a, src, "window_void.ifc");
    defer file.deinit();
    const item = file.byId(3).?;
    const faceted = (try collectFaceted(&file, a, item, Mat4.identity())) orelse return error.TestUnexpectedResult;
    defer {
        a.free(faceted.verts);
        a.free(faceted.tris);
    }

    // Outer 4x3=12, hole 3x2=6 → frame area 6. Fan-only would emit area 12
    // (2 tris). Hole-aware triangulation emits more tris covering ~6.
    try std.testing.expect(faceted.tris.len >= 4);
    var area: f64 = 0;
    for (faceted.tris) |t| {
        const p0 = faceted.verts[t[0]];
        const p1 = faceted.verts[t[1]];
        const p2 = faceted.verts[t[2]];
        const e1 = vec.sub(p1, p0);
        const e2 = vec.sub(p2, p0);
        const c = vec.cross(e1, e2);
        area += 0.5 * @sqrt(c[0] * c[0] + c[1] * c[1] + c[2] * c[2]);
    }
    // Expect ~6 (frame), not ~12 (filled outer). Allow generous float slop.
    try std.testing.expect(area > 5.0 and area < 7.5);
}

/// Cut one indexed face and check that its triangles cover exactly the area
/// between the rings, which hold the points in source order.
fn expectFaceCut(comptime points: []const u8, comptime face: []const u8, ring_lens: []const usize) !void {
    const a = std.testing.allocator;
    const source = comptime step_fixture.document("IFC4", &.{ "#1=IFCCARTESIANPOINTLIST3D((" ++ points ++ "));", face, "#3=IFCPOLYGONALFACESET(#1,$,(#2),$);" });
    var file = try parser.parseBytes(a, source, "stuck.ifc");
    defer file.deinit();
    var issues: diagnostics.Issues = .{};
    const faceted = (try collectFacetedReported(&file, a, file.byId(3).?, Mat4.identity(), &issues)) orelse return error.TestUnexpectedResult;
    defer {
        a.free(faceted.verts);
        a.free(faceted.tris);
    }
    try std.testing.expect(!issues.has(.dropped_topology));
    var edges: [64][64]i8 = @splat(@splat(0));
    var area: f64 = 0;
    for (faceted.tris) |t| {
        const twice = vec.length(vec.cross(vec.sub(faceted.verts[t[1]], faceted.verts[t[0]]), vec.sub(faceted.verts[t[2]], faceted.verts[t[0]])));
        try std.testing.expect(twice > 0);
        area += twice / 2;
        for (t, 0..) |from, i| {
            edges[from][t[(i + 1) % 3]] += 1;
            edges[t[(i + 1) % 3]][from] -= 1;
        }
    }
    var expected: f64 = 0;
    var first: usize = 0;
    for (ring_lens, 0..) |len, r| {
        const ring = faceted.verts[first..][0..len];
        var sum: V3 = .{ 0, 0, 0 };
        for (ring, 0..) |p, i| {
            sum = vec.add(sum, vec.cross(vec.sub(p, ring[0]), vec.sub(ring[(i + 1) % len], ring[0])));
            // Each boundary edge is used once. What remains must cancel.
            const from = first + i;
            const to = first + (i + 1) % len;
            try std.testing.expectEqual(1, @abs(edges[from][to]));
            edges[from][to] = 0;
            edges[to][from] = 0;
        }
        expected += if (r == 0) vec.length(sum) / 2 else -vec.length(sum) / 2;
        first += len;
    }
    try std.testing.expectEqual(first, faceted.verts.len);
    try std.testing.expectEqual(first + 2 * (ring_lens.len - 1) - 2, faceted.tris.len);
    for (edges[0..first]) |row| for (row[0..first]) |count| try std.testing.expectEqual(0, count);
    try std.testing.expectApproxEqRel(expected, area, 1e-9);
}

test "indexed faces with subdivided straight sides are cut when ear clipping gets stuck" {
    // gni-2025-168 #32499, a thin triangle
    try expectFaceCut(
        "(-0.443795878053677,8.60724225592449,0.101599999999994),(-0.451986612360705,8.59746585394735,0.101599999999994)," ++
            "(-0.450343786649527,8.59630884854983,0.101824883934885),(-0.449971289806012,8.59604650735792,0.1018758744683)," ++
            "(-0.449598792962497,8.59578416616601,0.101926865001715),(-0.449226296118981,8.5955218249741,0.10197785553513)," ++
            "(-0.448853799275466,8.59525948378219,0.102028846068545),(-0.448108805588436,8.59473480139837,0.102130827135376)," ++
            "(-0.447363811901405,8.59421011901455,0.102232808202206)",
        "#2=IFCINDEXEDPOLYGONALFACE((1,2,3,4,5,6,7,8,9));",
        &.{9},
    );
    // gni-2025-194 #21572, a wall with an opening
    try expectFaceCut(
        "(3.24191226027392E-15,0.150000000000001,0.),(1.07617800167714E-15,0.150000000000001,3.69),(0.300000000000002,0.150000000000003,3.69)," ++
            "(13.,0.150000000000001,3.69),(13.3,0.150000000000003,3.69),(13.3,0.150000000000003,0.),(13.,0.150000000000001,0.)," ++
            "(9.36999999999998,0.150000000000003,0.),(9.16999999999998,0.150000000000003,0.),(0.300000000000001,0.150000000000003,0.)," ++
            "(12.4100000000004,0.150000000000003,2.16),(10.5000000000004,0.150000000000003,2.16),(10.5000000000004,0.150000000000003,1.2),(12.4100000000004,0.150000000000003,1.2)",
        "#2=IFCINDEXEDPOLYGONALFACEWITHVOIDS((1,2,3,4,5,6,7,8,9,10),((11,12,13,14)));",
        &.{ 10, 4 },
    );
}

test "rings that do not bound an area are refused after ear clipping got stuck" {
    const a = std.testing.allocator;
    const square = [_]V3{ .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 4, 4, 0 }, .{ 0, 4, 0 } };
    const crossing = [_]V3{ .{ 0, 0, 0 }, .{ 4, 4, 0 }, .{ 4, 0, 0 }, .{ 0, 3, 0 } };
    const outside = [_]V3{ .{ 5, 1, 0 }, .{ 6, 1, 0 }, .{ 6, 2, 0 } };
    const across = [_]V3{ .{ 3, 1, 0 }, .{ 6, 1, 0 }, .{ 6, 2, 0 } };
    const line = [_]V3{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 } };
    const indices = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7 };
    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer tris.deinit(a);
    for ([_][]const V3{ &crossing, &line }) |outer| {
        try std.testing.expect(!try appendStuckRings(a, a, outer, &.{}, &indices, &tris));
    }
    for ([_][]const V3{ &crossing, &outside, &across, &line }) |hole| {
        try std.testing.expect(!try appendStuckRings(a, a, &square, &.{hole}, &indices, &tris));
    }
    try std.testing.expectEqual(0, tris.items.len);
}

test "multi-hole face: greedy bridge order triangulates far-listed holes" {
    // model_126.ifc IFCROOF #368663 has large IfcIndexedPolygonalFaceWithVoids
    // planes with ~18 skylight holes. Bridging holes in IFC list order (often
    // far cluster first) makes later holes attach to the bridge corridor;
    // ear-clipping then stalls and the whole roof plane was dropped. Greedy
    // nearest-hole bridging keeps the face complete.
    //
    // Synthetic repro: 20×10 outer, right-side hole cluster listed before the
    // left-side cluster (far-from-origin first). Outer area 200 − 16×1 = 184.
    const a = std.testing.allocator;
    const outer = [_]V3{ .{ 0, 0, 0 }, .{ 20, 0, 0 }, .{ 20, 10, 0 }, .{ 0, 10, 0 } };
    const hole = struct {
        fn sq(x: f64, y: f64) [4]V3 {
            return .{ .{ x, y, 0 }, .{ x + 1, y, 0 }, .{ x + 1, y + 1, 0 }, .{ x, y + 1, 0 } };
        }
    };
    // Right cluster (far) then left cluster (near) — list order that stalls
    // sequential bridging.
    const h0 = hole.sq(12, 1);
    const h1 = hole.sq(14.5, 1);
    const h2 = hole.sq(17, 1);
    const h3 = hole.sq(12, 4);
    const h4 = hole.sq(14.5, 4);
    const h5 = hole.sq(17, 4);
    const h6 = hole.sq(12, 7);
    const h7 = hole.sq(14.5, 7);
    const h8 = hole.sq(1, 1);
    const h9 = hole.sq(3.5, 1);
    const h10 = hole.sq(6, 1);
    const h11 = hole.sq(1, 4);
    const h12 = hole.sq(3.5, 4);
    const h13 = hole.sq(6, 4);
    const h14 = hole.sq(1, 7);
    const h15 = hole.sq(3.5, 7);
    const holes = [_][]const V3{
        &h0, &h1, &h2,  &h3,  &h4,  &h5,  &h6,  &h7,
        &h8, &h9, &h10, &h11, &h12, &h13, &h14, &h15,
    };

    var verts: std.ArrayListUnmanaged(tax.Point3) = .empty;
    defer verts.deinit(a);
    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer tris.deinit(a);
    try appendPolygonWithHoles(a, &verts, &tris, &outer, &holes, null, null);

    try std.testing.expect(tris.items.len > 0);
    var area: f64 = 0;
    for (tris.items) |t| {
        const p0 = verts.items[t[0]];
        const p1 = verts.items[t[1]];
        const p2 = verts.items[t[2]];
        const e1 = vec.sub(p1, p0);
        const e2 = vec.sub(p2, p0);
        const c = vec.cross(e1, e2);
        area += 0.5 * @sqrt(c[0] * c[0] + c[1] * c[1] + c[2] * c[2]);
    }
    try std.testing.expectEqual(@as(usize, 98), tris.items.len);
    try std.testing.expectApproxEqAbs(@as(f64, 184), area, 1e-8);
    for (holes) |hole_loop| {
        const center: V2 = .{ hole_loop[0][0] + 0.5, hole_loop[0][1] + 0.5 };
        for (tris.items) |tri| {
            const p = verts.items[tri[0]];
            const q = verts.items[tri[1]];
            const r = verts.items[tri[2]];
            try std.testing.expect(!pointInTri2(center, .{ p[0], p[1] }, .{ q[0], q[1] }, .{ r[0], r[1] }, 0));
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}

pub fn collectFaceted(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, accum: Mat4) Error!?tax.Faceted {
    return collectFacetedReported(file, alloc, item, accum, null);
}

const ShellFaceTest = struct {
    const source = step_fixture.document("IFC2X3", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((4.,0.,0.));",
        "#3=IFCCARTESIANPOINT((4.,4.,0.));",
        "#4=IFCCARTESIANPOINT((0.,4.,0.));",
        "#5=IFCCARTESIANPOINT((1.,1.,0.));",
        "#6=IFCCARTESIANPOINT((2.,1.,0.));",
        "#7=IFCCARTESIANPOINT((2.,2.,0.));",
        "#8=IFCCARTESIANPOINT((1.,2.,0.));",
        "#9=IFCPOLYLOOP((#1,#2,#3,#4));",
        "#10=IFCPOLYLOOP((#5,#6,#7,#8));",
        "#11=IFCFACEOUTERBOUND(#9,.T.);",
        "#12=IFCFACEBOUND(#10,.F.);",
        "#13=IFCFACE((#11,#12));",
        "#14=IFCCLOSEDSHELL((#13));",
    });
    fn load(a: std.mem.Allocator, text: []const u8, mode: usize, store: *const parser.RecordStore) !IfcFile {
        if (mode == 1) return parser.parseBytes(a, text, "shell-parse.ifc");
        var file = IfcFile.init(a, "shell-face.ifc");
        errdefer file.deinit();
        if (mode == 0) try file.loadFromBytesOptions(text, true, true) else if (mode == 3) try file.loadFullFromRecordStore(store) else try file.loadFromRecordStore(store);
        return file;
    }

    fn signedArea(verts: []const V3, tris: []const [3]u32) f64 {
        var area: f64 = 0;
        for (tris) |tri| area += vec.cross(vec.sub(verts[tri[1]], verts[tri[0]]), vec.sub(verts[tri[2]], verts[tri[0]]))[2] / 2;
        return area;
    }
};

test "shell face cuts inner bounds" {
    const a = std.testing.allocator;
    const src = ShellFaceTest.source;
    const variants = [_]struct { from: []const u8, to: []const u8, area: f64, dropped: bool, fallback: bool }{
        .{ .from = ".F.", .to = ".F.", .area = 15, .dropped = false, .fallback = false },
        .{ .from = ".F.", .to = ".T.", .area = 15, .dropped = false, .fallback = false },
        .{ .from = "IFCFACEOUTERBOUND", .to = "IFCFACEBOUND", .area = 15, .dropped = false, .fallback = false },
        .{ .from = "(#5,#6,#7,#8)", .to = "(#5,#5,#5)", .area = 16, .dropped = true, .fallback = false },
        .{ .from = "(1.,1.,0.)", .to = "(0.,0.,0.)", .area = 18, .dropped = true, .fallback = true },
    };
    for (variants) |variant| {
        const text = try std.mem.replaceOwned(u8, a, src, variant.from, variant.to);
        defer a.free(text);
        var store = try parser.RecordStore.initOwned(a, try a.dupe(u8, text));
        defer store.deinit();
        for (0..3) |mode| {
            var file = try ShellFaceTest.load(a, text, mode, &store);
            defer file.deinit();
            var maps: FacetedVertexMaps = .{};
            defer maps.deinit(a);
            var verts: std.ArrayListUnmanaged(tax.Point3) = .empty;
            defer verts.deinit(a);
            var tris: std.ArrayListUnmanaged([3]u32) = .empty;
            defer tris.deinit(a);
            var issues: diagnostics.Issues = .{};
            try collectShell(&file, a, file.byId(14).?, Mat4.identity(), &maps, &verts, &tris, &issues, false);
            var area: f64 = 0;
            for (tris.items) |tri| {
                const cross = vec.cross(vec.sub(verts.items[tri[1]], verts.items[tri[0]]), vec.sub(verts.items[tri[2]], verts.items[tri[0]]));
                area += @sqrt(vec.dot(cross, cross)) / 2;
            }
            try std.testing.expectApproxEqAbs(variant.area, area, 1e-8);
            try std.testing.expectEqual(variant.dropped, issues.has(.dropped_topology));
            try std.testing.expectEqual(variant.fallback, issues.has(.face_void_fallback));
        }
    }
}

test "a mapped FootPrint curve is no missing body item, but a mapped Body curve is" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCDIRECTION((0.,0.,1.));",
        "#4=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);",
        "#5=IFCEXTRUDEDAREASOLID(#4,$,#3,4.);",
        "#6=IFCCARTESIANPOINT((0.,0.));",
        "#7=IFCCARTESIANPOINT((1.,0.));",
        "#8=IFCPOLYLINE((#6,#7));",
        "#9=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);",
        "#10=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#5));",
        "#11=IFCSHAPEREPRESENTATION($,'FootPrint','Curve2D',(#8));",
        "#12=IFCSHAPEREPRESENTATION($,'Body','Curve2D',(#8));",
        "#13=IFCSHAPEREPRESENTATION($,'FootPrint','SweptSolid',(#8));",
        "#14=IFCSHAPEREPRESENTATION($,'FootPrint','Curve2D',(#1));",
        "#24=IFCREPRESENTATIONMAP(#2,#14);",
        "#34=IFCMAPPEDITEM(#24,#9);",
        "#44=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#34));",
        "#54=IFCPRODUCTDEFINITIONSHAPE($,$,(#10,#44));",
        "#55=IFCPRODUCTDEFINITIONSHAPE($,$,(#41));",
        "#64=IFCPLATE('wrong-item',$,$,$,$,$,#54,$,$);",
        "#65=IFCPLATE('no-body',$,$,$,$,$,#55,$,$);",
        "#21=IFCREPRESENTATIONMAP(#2,#11);",
        "#22=IFCREPRESENTATIONMAP(#2,#12);",
        "#23=IFCREPRESENTATIONMAP(#2,#13);",
        "#31=IFCMAPPEDITEM(#21,#9);",
        "#32=IFCMAPPEDITEM(#22,#9);",
        "#33=IFCMAPPEDITEM(#23,#9);",
        "#41=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#31));",
        "#42=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#32));",
        "#43=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#33));",
        "#51=IFCPRODUCTDEFINITIONSHAPE($,$,(#10,#41));",
        "#52=IFCPRODUCTDEFINITIONSHAPE($,$,(#10,#42));",
        "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#10,#43));",
        "#61=IFCPLATE('footprint',$,$,$,$,$,#51,$,$);",
        "#62=IFCPLATE('body',$,$,$,$,$,#52,$,$);",
        "#63=IFCPLATE('mislabelled',$,$,$,$,$,#53,$,$);",
    });
    const a = std.testing.allocator;
    var file = try @import("../parser/parser.zig").parseBytes(a, src, "mapped-footprint.ifc");
    defer file.deinit();
    for ([_]struct { id: u64, selector: representation_mod.Selector = .{}, unsupported: u64 }{
        .{ .id = 61, .unsupported = 0 },
        .{ .id = 61, .selector = .{ .identifier = "Body" }, .unsupported = 1 },
        .{ .id = 62, .unsupported = 1 },
        .{ .id = 63, .unsupported = 1 },
        .{ .id = 64, .unsupported = 1 },
    }) |case| {
        var report: diagnostics.Report = .{ .mode = .best_effort };
        var observer = diagnostics.Product{ .report = &report, .id = case.id };
        const items = (try resolveProductItemsReportedSelected(&file, a, file.byId(case.id).?, &observer, false, null, case.selector)).?;
        defer a.free(items);
        try std.testing.expectEqual(1, items.len);
        try std.testing.expectEqual(5, items[0].item.id);
        try std.testing.expectEqual(case.unsupported, observer.counts.unsupported_items);
    }
    var report: diagnostics.Report = .{ .mode = .best_effort };
    var observer = diagnostics.Product{ .report = &report, .id = 65 };
    try std.testing.expect(try resolveProductItemsReportedSelected(&file, a, file.byId(65).?, &observer, false, null, .{}) == null);
    try std.testing.expectEqual(1, observer.counts.unsupported_items);
}

test "bridged windows keep the hole when collinear sill vertices strand the first clip" {
    const a = std.testing.allocator;
    const y = 0.100000000000001;
    const outer = [_]V3{
        .{ 32.0522188983279, 0.1, 3.19999999999994 }, .{ 32.0522188983279, 0.1, 1.14999999999994 },
        .{ 32.0522188983279, 0.1, 0 },                .{ 26.2522188983278, y, 0 },
        .{ 26.2522188983278, y, 3.19999999999994 },   .{ 28.0522188983563, 0.1, 3.19999999999994 },
        .{ 29.2522188983563, 0.1, 3.19999999999994 }, .{ 31.6522188983278, y, 3.19999999999994 },
    };
    const opening = [_]V3{
        .{ 27.2522188983279, 0.1, 1.64999999999994 }, .{ 27.2522188983279, 0.1, 2.84999999999994 },
        .{ 26.4522188983279, 0.1, 2.84999999999994 }, .{ 26.4522188983279, 0.1, 1.64999999999994 },
    };
    var v: std.ArrayList(V3) = .empty;
    defer v.deinit(a);
    var tris: std.ArrayList([3]u32) = .empty;
    defer tris.deinit(a);
    var observed: diagnostics.Issues = .{};
    try appendPolygonWithHoles(a, &v, &tris, &outer, &.{&opening}, &observed, null);
    try std.testing.expect(!observed.incomplete());
    try std.testing.expectEqual(12, tris.items.len);
    var area: f64 = 0;
    for (tris.items) |t| {
        const x = v.items[t[0]];
        const twice = vec.cross(vec.sub(v.items[t[1]], x), vec.sub(v.items[t[2]], x))[1];
        try std.testing.expect(twice > 0);
        area += 0.5 * twice;
    }
    try std.testing.expectApproxEqAbs(5.8 * 3.2 - 0.8 * 1.2, area, 1e-10);
}

test "only snapped half-space joins within declared precision are coincident" {
    var half: Boundary = .{ .accept_snapped = true };
    half.compositeJoin(2e-6, true, 1e-5);
    try std.testing.expect(!half.open);
    half.compositeJoin(2e-6, false, 1e-5);
    try std.testing.expect(half.open);
    var fine: Boundary = .{ .accept_snapped = true };
    fine.compositeJoin(2e-6, true, 1e-6);
    try std.testing.expect(fine.open);
    var profile: Boundary = .{};
    profile.compositeJoin(2e-6, true, 1e-5);
    try std.testing.expect(profile.open);
}

test "tree face sets keep compact PnIndex numbering after invalid points and exact welding" {
    const a = std.testing.allocator;
    const src = comptime step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),$,(1.,0.,0.),(0.,1.,0.),(0.,0.,0.)));",
        "#2=IFCTRIANGULATEDFACESET(#1,$,.F.,((1,2,3),(1,2,4)),(4,2,3,5));",
    });
    var file = try parser.parseBytes(a, src, "remap.ifc");
    defer file.deinit();
    var verts: std.ArrayListUnmanaged(tax.Point3) = .empty;
    defer verts.deinit(a);
    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    defer tris.deinit(a);
    var issues: diagnostics.Issues = .{};
    try collectTriangulatedFaceSet(&file, a, file.byId(2).?, Mat4.identity(), &verts, &tris, &issues);
    try std.testing.expect(issues.has(.dropped_topology));
    try std.testing.expectEqual(3, verts.items.len);
    try std.testing.expectEqual(1, tris.items.len);
    try std.testing.expectEqual([3]u32{ 0, 1, 2 }, tris.items[0]);
}
