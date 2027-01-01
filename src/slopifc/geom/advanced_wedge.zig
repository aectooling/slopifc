//! A rounded extrusion cut by a sloping plane can lose the thin end
//! face when an exporter merges nearby vertices. Recover its display mesh
//! from the two supporting planes and the four shared cylindrical sides.
const std = @import("std");
const brep = @import("advanced_brep.zig");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const tax = @import("taxonomy.zig");
const File = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const Quality = @import("curve_quality.zig").Resolved;
const A = std.mem.Allocator;
const V = vec.Vec3;
const Error = mapping.Error;
const Work = @import("work.zig").Work;
const invalid = error.MalformedGeometry;

const Plane = struct {
    origin: V,
    normal: V,

    fn from(file: *const File, surface: Entity) Error!Plane {
        const pos = file.refAt(surface, 0) orelse return invalid;
        if (!pos.isType("IFCAXIS2PLACEMENT3D")) return invalid;
        const frame = mapping.strictAxisPlacementTransform(file, pos.id) orelse return invalid;
        return .{ .origin = frame.transformPoint(@splat(0)), .normal = frame.transformVec(.{ 0, 0, 1 }) };
    }

    fn distance(self: Plane, p: V) f64 {
        return vec.dot(vec.sub(p, self.origin), self.normal);
    }

    fn project(self: Plane, p: V) V {
        return vec.sub(p, vec.scale(self.normal, self.distance(p)));
    }
};

const Edge = struct {
    id: u64,
    from: u64,
    to: u64,
    point: V,
    curve: Entity,
    forward: bool,
};
const Cap = struct { plane: Plane, edges: [8]Edge };
const Side = struct { surface: Entity, edges: [4]u64, len: usize };

fn sense(e: Entity, i: usize) Error!bool {
    const s = e.enumAt(i) orelse return invalid;
    if (std.ascii.eqlIgnoreCase(s, ".T.")) return true;
    if (std.ascii.eqlIgnoreCase(s, ".F.")) return false;
    return invalid;
}

fn edgeAt(file: *const File, id: u64) Error!Edge {
    const oe = file.byId(id) orelse return invalid;
    if (!oe.isType("IFCORIENTEDEDGE")) return invalid;
    const e = file.refAt(oe, 2) orelse return invalid;
    if (!e.isType("IFCEDGECURVE")) return invalid;
    const fwd = try sense(oe, 3);
    const v = file.refAt(e, if (fwd) 0 else 1) orelse return invalid;
    if (!v.isType("IFCVERTEXPOINT")) return invalid;
    const p = mapping.strictCurvePoint(file, v.valueAt(0) orelse return invalid) catch return invalid;
    var curve = file.refAt(e, 2) orelse return invalid;
    var forward = fwd == try sense(e, 3);
    if (curve.isType("IFCTRIMMEDCURVE")) {
        forward = forward == try sense(curve, 3);
        curve = file.refAt(curve, 0) orelse return invalid;
    }
    return .{ .id = e.id, .from = v.id, .to = e.refIdAt(if (fwd) 1 else 0) orelse return invalid, .point = p, .curve = curve, .forward = forward };
}

fn radiusOf(e: Entity) Error!f64 {
    const radius = (e.valueAt(1) orelse return invalid).asReal() orelse return invalid;
    if (!(radius > 0 and std.math.isFinite(radius))) return invalid;
    return radius;
}

pub noinline fn recover(file: *const File, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?Quality, work: *Work) Error!tax.Faceted {
    return reconstruct(file, alloc, item, transform, quality, work, null);
}

/// Exact sections used by the opt-in STEP writer. Only read this after a
/// successful reconstruction, including the closed-shell and depth checks.
pub const Sections = struct {
    base: [8]V,
    centres: [8]?V,
    normal: V,
    top_origin: V,
    top_normal: V,
    radius: f64,
};

pub fn reconstruct(file: *const File, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?Quality, work: *Work, sections: ?*Sections) Error!tax.Faceted {
    const shell = file.refAt(item, 0) orelse return invalid;
    if (!shell.isType("IFCCLOSEDSHELL")) return invalid;
    const faces = shell.listAt(0) orelse return invalid;
    if (faces.len != 9) return invalid;
    var base: ?Cap = null;
    var top: ?Cap = null;
    var sides: [7]Side = undefined;
    var side_count: usize = 0;
    // Two octagonal caps, three planar sides and four fillets. Two
    // fillets end at the one line shared by the caps, losing a generator.
    var paired: [21]struct { edge: Edge, used: bool = false } = undefined;
    var count: usize = 0;
    var collapsed: usize = 0;
    for (faces) |ref| {
        const face = file.byId(ref.value.asRef() orelse return invalid) orelse return invalid;
        if (!face.isType("IFCADVANCEDFACE") or !try sense(face, 2)) return invalid;
        const surface = file.refAt(face, 1) orelse return invalid;
        const bounds = face.listAt(0) orelse return invalid;
        if (bounds.len != 1) return invalid;
        const bound = mapping.faceBoundAt(file, bounds[0].value.asRef() orelse return invalid) orelse return invalid;
        if (!bound.forward) return invalid;
        const loop = file.byId(bound.loop_id) orelse return invalid;
        if (!loop.isType("IFCEDGELOOP")) return invalid;
        const refs = loop.listAt(0) orelse return invalid;
        if (refs.len != 3 and refs.len != 4 and refs.len != 8) return invalid;
        if (refs.len == 8) {
            if (!surface.isType("IFCPLANE") or (base != null and top != null)) return invalid;
        } else if (side_count == sides.len or
            (!surface.isType("IFCCYLINDRICALSURFACE") and (refs.len != 4 or !surface.isType("IFCPLANE")))) return invalid;
        var ring: [8]Edge = undefined;
        var circles: usize = 0;
        var splines: usize = 0;
        for (refs, 0..) |arg, i| {
            const e = try edgeAt(file, arg.value.asRef() orelse return invalid);
            ring[i] = e;
            if (e.curve.isType("IFCCIRCLE")) circles += 1 else if (e.curve.isType("IFCBSPLINECURVEWITHKNOTS")) splines += 1 else if (!e.curve.isType("IFCLINE")) return invalid;
            for (paired[0..count]) |*slot| {
                if (slot.edge.id != e.id) continue;
                if (slot.used or slot.edge.from != e.to or slot.edge.to != e.from) return invalid;
                slot.used = true;
                if (std.mem.eql(f64, &e.point, &slot.edge.point)) {
                    if (e.from == e.to or !e.curve.isType("IFCLINE")) return invalid;
                    const from = file.byId(e.from) orelse return invalid;
                    const to = file.byId(e.to) orelse return invalid;
                    if (from.refIdAt(0) != to.refIdAt(0)) return invalid;
                    collapsed += 1;
                }
                break;
            } else {
                if (count == paired.len) return invalid;
                paired[count] = .{ .edge = e };
                count += 1;
            }
        }
        for (ring[0..refs.len], 0..) |e, i| if (e.to != ring[(i + 1) % refs.len].from) return invalid;
        if (refs.len == 8) {
            const cap = Cap{ .plane = try Plane.from(file, surface), .edges = ring };
            if (circles == 4 and splines == 0 and base == null) base = cap else if (splines == 4 and circles == 0 and top == null) top = cap else return invalid;
        } else {
            if (surface.isType("IFCCYLINDRICALSURFACE")) {
                if (circles != 1 or splines != 1) return invalid;
            } else if (circles + splines != 0) return invalid;
            const side = &sides[side_count];
            side.* = .{ .surface = surface, .edges = undefined, .len = refs.len };
            for (ring[0..refs.len], 0..) |e, i| side.edges[i] = e.id;
            side_count += 1;
        }
    }
    if (count != paired.len or collapsed != 2 or side_count != sides.len) return invalid;
    for (&paired) |slot| if (!slot.used) return invalid;
    return loft(file, alloc, base orelse return invalid, top orelse return invalid, &sides, transform, quality, work, sections);
}

fn loft(file: *const File, alloc: A, base: Cap, top: Cap, sides: *const [7]Side, transform: mapping.Mat4, quality: ?Quality, work: *Work, sections: ?*Sections) Error!tax.Faceted {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = brep.Context{ .file = file, .alloc = a, .work = work, .quality = quality };
    const axis = vec.scale(base.plane.normal, -1);
    const cosine = vec.dot(axis, top.plane.normal);
    if (!(cosine > 0.95)) return invalid;
    var shared: ?usize = null;
    var fillet: f64 = 0;
    for (base.edges, 0..) |e, i| {
        if (e.curve.isType("IFCCIRCLE")) fillet = try radiusOf(e.curve);
        for (top.edges) |other| if (e.id == other.id) {
            if (shared != null or !e.curve.isType("IFCLINE")) return invalid;
            shared = i;
        };
    }
    const seam = shared orelse return invalid;
    const tolerance = fillet * 1e-6;
    if (sections) |out| out.* = .{
        .base = undefined,
        .centres = @splat(null),
        .normal = base.plane.normal,
        .top_origin = top.plane.origin,
        .top_normal = top.plane.normal,
        .radius = fillet,
    };
    var seen: u8 = 0;
    for (base.edges, 0..) |e, i| {
        const p = base.plane.project(e.point);
        const end = base.plane.project(base.edges[(i + 1) % 8].point);
        if (!(@abs(base.plane.distance(e.point)) <= fillet * 0.2)) return invalid;
        if (sections) |out| out.base[i] = p;
        try ctx.verts.append(a, p);
        if ((i % 2 != seam % 2) != e.curve.isType("IFCCIRCLE")) return invalid;
        if (i == seam) {
            if (@abs(top.plane.distance(e.point)) > tolerance) return invalid;
            continue;
        }
        const side = for (sides, 0..) |s, k| {
            if (std.mem.indexOfScalar(u64, s.edges[0..s.len], e.id) == null) continue;
            seen |= @as(u8, 1) << @intCast(k);
            break s;
        } else return invalid;
        const other = for (top.edges) |t| {
            if (std.mem.indexOfScalar(u64, side.edges[0..side.len], t.id) != null) break t;
        } else return invalid;
        if (!(vec.distance(base.plane.project(other.point), end) <= tolerance and @abs(top.plane.distance(other.point)) <= tolerance)) return invalid;
        const frame = try Plane.from(file, side.surface);
        if (side.surface.isType("IFCPLANE")) {
            const tangent = vec.normalize(vec.sub(end, p)) orelse return invalid;
            if (!e.curve.isType("IFCLINE") or !other.curve.isType("IFCLINE") or
                vec.dot(frame.normal, vec.cross(tangent, base.plane.normal)) < 1 - 1e-10) return invalid;
            // A merged point can also alias the origin of a side plane to
            // a spline control. Both parallel trims still locate the side.
            if (@abs(frame.distance(p)) > tolerance) {
                if (@abs(frame.distance(p)) > fillet / 4) return invalid;
                const origin = (file.refAt(side.surface, 0) orelse return invalid).refIdAt(0) orelse return invalid;
                for (top.edges) |t| {
                    if (!t.curve.isType("IFCBSPLINECURVEWITHKNOTS")) continue;
                    const controls = t.curve.listAt(1) orelse return invalid;
                    if (controls.len > 64) return invalid;
                    for (controls) |cp| {
                        if (cp.value.asRef() == origin) break;
                    } else continue;
                    break;
                } else return invalid;
            }
            continue;
        }
        if (!e.curve.isType("IFCCIRCLE") or !other.curve.isType("IFCBSPLINECURVEWITHKNOTS")) return invalid;
        const circle = try Plane.from(file, e.curve);
        const centre = base.plane.project(frame.origin);
        if (sections) |out| out.centres[i] = centre;
        if (!(vec.distance(centre, circle.origin) <= tolerance and @abs(vec.dot(axis, frame.normal)) > 1 - 1e-10 and
            @abs(try radiusOf(e.curve) - fillet) <= tolerance and @abs(try radiusOf(side.surface) - fillet) <= tolerance)) return invalid;
        // Require an exterior quarter turn tangent to both straight sides.
        const u = vec.sub(p, centre);
        const v = vec.sub(end, centre);
        // Do not replace an unrelated spline by a circular intersection.
        // The aliased control net still lies on the cut plane and within
        // the exterior quarter of the corresponding cylindrical corner.
        const controls = other.curve.listAt(1) orelse return invalid;
        if (controls.len < 4 or controls.len > 64) return invalid;
        for (controls) |control| {
            const cp = mapping.strictCurvePoint(file, control.value) catch return invalid;
            const arm = vec.sub(base.plane.project(cp), centre);
            if (!(@abs(top.plane.distance(cp)) <= tolerance and
                @abs(vec.length(arm) - fillet) <= fillet * 0.01 and
                vec.dot(u, arm) >= -tolerance * fillet and vec.dot(v, arm) >= -tolerance * fillet)) return invalid;
        }
        const prev = base.plane.project(base.edges[(i + 7) % 8].point);
        const next = base.plane.project(base.edges[(i + 2) % 8].point);
        const incoming = vec.normalize(vec.sub(p, prev)) orelse return invalid;
        const outgoing = vec.normalize(vec.sub(next, end)) orelse return invalid;
        if (!(vec.dot(v, incoming) > fillet - tolerance and vec.dot(u, outgoing) < tolerance - fillet and
            vec.dot(vec.cross(u, v), base.plane.normal) > fillet * (fillet - tolerance) and
            (vec.dot(circle.normal, base.plane.normal) > 0) == e.forward)) return invalid;
        try ctx.sample(e.curve, .init(p), .init(end), e.forward, false);
    }
    if (seen != 0x7f) return invalid;
    const n: u32 = @intCast(ctx.verts.items.len);
    if (n > brep.max_samples / 4) return error.GeometryTooLarge;
    try ctx.verts.ensureUnusedCapacity(a, n + 2);
    var centre: V = @splat(0);
    var min_depth = std.math.inf(f64);
    var max_depth: f64 = 0;
    for (ctx.verts.items[0..n]) |p| {
        const depth = -top.plane.distance(p) / cosine;
        if (!(depth > tolerance)) return invalid;
        min_depth = @min(min_depth, depth);
        max_depth = @max(max_depth, depth);
        ctx.verts.appendAssumeCapacity(vec.add(p, vec.scale(axis, depth)));
        centre = vec.add(centre, p);
    }
    if (min_depth > 0.2 * fillet or min_depth > max_depth * 0.05) return invalid;
    centre = vec.scale(centre, 1 / @as(f64, @floatFromInt(n)));
    ctx.verts.appendAssumeCapacity(centre);
    ctx.verts.appendAssumeCapacity(vec.sub(centre, vec.scale(axis, top.plane.distance(centre) / cosine)));
    try ctx.tris.ensureUnusedCapacity(a, 4 * n);
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const j = (i + 1) % n;
        ctx.tris.appendAssumeCapacity(.{ 2 * n, i, j });
        ctx.tris.appendAssumeCapacity(.{ 2 * n + 1, j + n, i + n });
        ctx.tris.appendAssumeCapacity(.{ j, i, i + n });
        ctx.tris.appendAssumeCapacity(.{ j, i + n, j + n });
    }
    try brep.checkClosed(&ctx);
    const verts = try alloc.alloc(V, ctx.verts.items.len);
    errdefer alloc.free(verts);
    for (verts, ctx.verts.items) |*v, p| {
        v.* = transform.transformPoint(p);
        for (v.*) |x| if (!std.math.isFinite(x)) return invalid;
    }
    return .{ .verts = verts, .tris = try alloc.dupe([3]u32, ctx.tris.items), .verts_are_welded = true };
}

test "rounded wedge with aliased thin-end vertices retains the sloping cap" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        @embedFile("../testing/advanced_wedge.ifc.txt"),
    });
    const a = std.testing.allocator;
    var file = try @import("../parser/parser.zig").parseBytes(a, src, "wedge.ifc");
    defer file.deinit();
    const item = file.byId(227).?;
    // The original shell has two coincident generators. Only the display
    // retry may use the intersection, never regular solid admission.
    var work: Work = .{};
    try std.testing.expectError(invalid, brep.collect(&file, a, item, .identity(), null, &work));
    const solid = try recover(&file, a, item, .identity(), .{ .chord_error = 0.0001, .max_angle = 0.1, .max_segments = 4096 }, &work);
    defer a.free(solid.verts);
    defer a.free(solid.tris);
    var volume: f64 = 0;
    for (solid.tris) |tri| volume += vec.dot(solid.verts[tri[0]], vec.cross(solid.verts[tri[1]], solid.verts[tri[2]])) / 6;
    // The mean depth is 0.65, with one unit of radius at all four corners.
    try std.testing.expectApproxEqAbs(@as(f64, (14 * 12 - 4 + std.math.pi) * 0.65), volume, 0.001);
    try std.testing.expectEqual(2 * solid.verts.len - 4, solid.tris.len);
    for ([_]u64{ 229, 231 }) |id| try std.testing.expectError(invalid, recover(&file, a, file.byId(id).?, .identity(), null, &work));
}
