//! Finite open sweeps. Each station contributes a polyline, with no closing
//! edge or cap. A full revolution joins its last station back to the first.
const std = @import("std");
const File = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const curves = @import("../analytic/curves.zig");
const units = @import("../units.zig");
const mapping = @import("mapping.zig");
const sections = @import("sectioned_solid.zig");
const axis = @import("linear_axis.zig");
const Quality = @import("curve_quality.zig").Resolved;
const Faceted = @import("taxonomy.zig").Faceted;
const vec = @import("vec.zig");
const A = std.mem.Allocator;
const V = vec.Vec3;
const invalid = error.MalformedGeometry;
const unsupported = error.UnsupportedEntity;
const max_vertices = 65536;

pub fn supports(item: Entity) bool {
    return item.isType("IFCSURFACEOFLINEAREXTRUSION") or item.isType("IFCSURFACEOFREVOLUTION") or item.isType("IFCSECTIONEDSURFACE");
}

fn profile(file: *const File, a: A, item: Entity) ![]V {
    if (item.isType("IFCARBITRARYOPENPROFILEDEF")) {
        const line = file.refAt(item, 2) orelse return invalid;
        if (!line.isType("IFCPOLYLINE")) return unsupported;
        const refs = line.listAt(0) orelse return invalid;
        if (refs.len < 2) return invalid;
        if (refs.len > max_vertices / 2) return error.GeometryTooLarge;
        const points = try a.alloc(V, refs.len);
        for (points, refs) |*point, ref| {
            const id = ref.value.asRef() orelse return invalid;
            if ((file.cartesianPointAt(id) orelse return invalid).n != 2) return unsupported;
            point.* = try curves.point(file, id);
        }
        return points;
    }
    if (!item.isType("IFCOPENCROSSPROFILEDEF")) return unsupported;
    const horizontal = try curves.boolean(item, 2);
    const widths = item.listAt(3) orelse return invalid;
    const slopes = item.listAt(4) orelse return invalid;
    if (widths.len == 0 or widths.len != slopes.len) return invalid;
    if (widths.len >= max_vertices / 2) return error.GeometryTooLarge;
    const factor = units.resolvePlaneAngle(file).factor() orelse return unsupported;
    const points = try a.alloc(V, widths.len + 1);
    points[0] = if (item.refIdAt(6)) |offset| try curves.point(file, offset) else @splat(0);
    for (widths, slopes, 0..) |width, slope, i| {
        const w = width.value.asReal() orelse return invalid;
        const angle = (slope.value.asReal() orelse return invalid) * factor;
        if (!(w > 0) or !std.math.isFinite(angle) or (horizontal and @cos(angle) <= 1e-12)) return invalid;
        const length = if (horizontal) w / @cos(angle) else w;
        points[i + 1] = vec.add(points[i], .{ length * @cos(angle), length * @sin(angle), 0 });
    }
    return points;
}

fn strip(a: A, verts: []V, width: usize, periodic: bool) !Faceted {
    const rows = verts.len / width;
    const spans = if (periodic) rows else rows - 1;
    const tris = try a.alloc([3]u32, 2 * spans * (width - 1));
    var n: usize = 0;
    for (0..spans) |i| {
        for (0..width - 1) |j| {
            const p: u32 = @intCast(i * width + j);
            const q: u32 = @intCast(((i + 1) % rows) * width + j);
            tris[n] = .{ p, p + 1, q };
            tris[n + 1] = .{ q, p + 1, q + 1 };
            n += 2;
        }
    }
    return .{ .verts = verts, .tris = tris, .verts_are_welded = true };
}

fn sectioned(file: *const File, a: A, item: Entity) !Faceted {
    const curve = file.refAt(item, 0) orelse return invalid;
    // Straight intervals are exact. A bend requires additional sampled stations.
    if (!curve.isType("IFCPOLYLINE") or (curve.listAt(0) orelse return invalid).len != 2) return unsupported;
    const placements = item.listAt(1) orelse return invalid;
    const profiles = item.listAt(2) orelse return invalid;
    if (profiles.len < 2 or profiles.len != placements.len) return invalid;
    const first = file.byId(profiles[0].value.asRef() orelse return invalid) orelse return invalid;
    const initial = try profile(file, a, first);
    if (profiles.len > max_vertices / initial.len) return error.GeometryTooLarge;
    const verts = try a.alloc(V, profiles.len * initial.len);
    var last: f64 = -1;
    for (placements, profiles, 0..) |pos, ref, i| {
        const placement = file.byId(pos.value.asRef() orelse return invalid) orelse return invalid;
        const station = try sections.Section.distance(file, curve, placement);
        if (!(station > last)) return invalid;
        last = station;
        const frame = axis.curveFrame(file, curve, station) orelse return invalid;
        const shape = file.byId(ref.value.asRef() orelse return invalid) orelse return invalid;
        if (!shape.isType(first.type_name)) return invalid;
        const points = if (shape.id == first.id) initial else try profile(file, a, shape);
        if (points.len != initial.len) return unsupported;
        for (points, 0..) |p, j| verts[i * points.len + j] = frame.transformPoint(.{ 0, p[0], p[1] });
    }
    return strip(a, verts, initial.len, false);
}

pub fn build(file: *const File, a: A, item: Entity, quality: ?Quality) !Faceted {
    if (item.isType("IFCSECTIONEDSURFACE")) return sectioned(file, a, item);
    const points = try profile(file, a, file.refAt(item, 0) orelse return invalid);
    const frame = if ((item.valueAt(1) orelse return invalid) == .omitted) mapping.Mat4.identity() else mapping.strictAxisPlacementTransform(file, item.refIdAt(1) orelse return invalid) orelse return invalid;
    if (item.isType("IFCSURFACEOFLINEAREXTRUSION")) {
        const direction = mapping.strictPlacementDirection(file, item, 2, 3, @splat(0)) orelse return invalid;
        const depth = try curves.number(item, 3);
        if (!(depth > 0) or item.refIdAt(2) == null) return invalid;
        const offset = vec.scale(direction, depth);
        const verts = try a.alloc(V, points.len * 2);
        for (points, 0..) |p, i| {
            verts[i] = frame.transformPoint(p);
            verts[i + points.len] = frame.transformPoint(vec.add(p, offset));
        }
        return strip(a, verts, points.len, false);
    }
    const placement = file.refAt(item, 2) orelse return invalid;
    if (!placement.isType("IFCAXIS1PLACEMENT")) return invalid;
    const origin = try curves.point(file, placement.refIdAt(0) orelse return invalid);
    const dir = mapping.strictPlacementDirection(file, placement, 1, 3, .{ 0, 0, 1 }) orelse return invalid;
    var radius: f64 = 0;
    var previous: ?V = null;
    const centers = try a.alloc(V, points.len);
    for (points, centers) |p, *center| {
        center.* = vec.add(origin, vec.scale(dir, vec.dot(vec.sub(p, origin), dir)));
        const radial = vec.sub(p, center.*);
        const r = vec.length(radial);
        if (!(r > 0)) return unsupported;
        // The projected segment contains the axis iff its endpoints
        // point in opposite directions. A crossing would fold the strip.
        if (previous) |prev| {
            if (vec.dot(prev, radial) < 0 and vec.length(vec.cross(prev, radial)) <= 32 * std.math.floatEps(f64) * vec.length(prev) * r) return unsupported;
        }
        previous = radial;
        radius = @max(radius, r);
    }
    const steps = if (quality) |q| try q.segments(radius, 2 * std.math.pi, 8) else 64;
    if (steps > max_vertices / points.len) return error.GeometryTooLarge;
    const verts = try a.alloc(V, steps * points.len);
    for (0..steps) |i| {
        const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
        for (points, centers, 0..) |p, center, j| {
            const radial = sections.Path.turn(vec.sub(p, center), dir, angle);
            verts[i * points.len + j] = frame.transformPoint(vec.add(center, radial));
        }
    }
    return strip(a, verts, points.len, true);
}

test "Surface3D linear, circular and road strips have no caps" {
    const parser = @import("../parser/parser.zig");
    const fixture = @import("../testing/step_fixture.zig");
    const text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((1.,0.,0.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCCARTESIANPOINT((0.2,0.));",
        "#5=IFCCARTESIANPOINT((0.5,0.4));",
        "#6=IFCPOLYLINE((#4,#5));",
        "#7=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#6);",
        "#8=IFCDIRECTION((0.,1.,0.));",
        "#9=IFCAXIS1PLACEMENT(#1,#8);",
        "#10=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#3);",
        "#11=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(1.),$,$,$,#3);",
        "#12=IFCAXIS2PLACEMENTLINEAR(#10,$,$);",
        "#13=IFCAXIS2PLACEMENTLINEAR(#11,$,$);",
        "#14=IFCOPENCROSSPROFILEDEF(.CURVE.,$,.T.,(0.4,0.3),(0.1,-0.2),$,$);",
        "#15=IFCDIRECTION((0.,0.,1.));",
        "#16=IFCSURFACEOFLINEAREXTRUSION(#7,$,#15,1.);",
        "#17=IFCSURFACEOFREVOLUTION(#7,$,#9);",
        "#18=IFCSECTIONEDSURFACE(#3,(#12,#13),(#14,#14));",
        "#19=IFCCARTESIANPOINT((-1.,0.));",
        "#20=IFCCARTESIANPOINT((1.,1.));",
        "#21=IFCPOLYLINE((#19,#20));",
        "#22=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#21);",
        "#23=IFCSURFACEOFREVOLUTION(#22,$,#9);",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "surfaces.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(unsupported, build(&file, arena.allocator(), file.byId(23).?, null));
    for ([_]f64{ 0.5, std.math.pi * 0.7 * 0.5, 0.4 / @cos(0.1) + 0.3 / @cos(0.2) }, 16..) |expected, id| {
        const surface = try build(&file, arena.allocator(), file.byId(id).?, null);
        var area: f64 = 0;
        for (surface.tris) |t| {
            const p = surface.verts[t[0]];
            area += vec.length(vec.cross(vec.sub(surface.verts[t[1]], p), vec.sub(surface.verts[t[2]], p))) / 2;
        }
        try std.testing.expectApproxEqRel(expected, area, 0.002);
    }
}
