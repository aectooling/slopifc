//! Swept surfaces have no caps. A closed generator and a full revolution
//! independently wrap the two directions of the strip.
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

const Generator = struct {
    points: []const V,
    closed: bool = false,
    segments: []const @import("../analytic/types.zig").Segment = &.{},

    /// A short excursion through the axis can occur between two samples.
    /// Check both signed-radius extrema of every circular generator.
    fn checkArcs(self: Generator, origin: V, dir: V) !void {
        for (self.segments) |s| {
            if (s.type != .arc and s.type != .circle) continue;
            if (origin[2] != 0 or dir[2] != 0) return unsupported;
            const radial = V{ dir[1], -dir[0], 0 };
            const offset = vec.dot(vec.sub(s.centre.?, origin), radial);
            const first = vec.dot(vec.sub(curves.at(s, false), origin), radial);
            const last = vec.dot(vec.sub(curves.at(s, true), origin), radial);
            var low = @min(first, last);
            var high = @max(first, last);
            const x = s.x_axis.?;
            const maximum = std.math.atan2(vec.dot(vec.cross(s.normal.?, x), radial), vec.dot(x, radial));
            const sense: f64 = if (s.sweep > 0) 1 else -1;
            if (mapping.normalizeAnglePositive(sense * (maximum - s.start)) <= @abs(s.sweep)) high = offset + s.radius.?;
            if (mapping.normalizeAnglePositive(sense * (maximum + std.math.pi - s.start)) <= @abs(s.sweep)) low = offset - s.radius.?;
            if (low <= 0 and high >= 0) return unsupported;
        }
    }
};

fn generator(file: *const File, a: A, shape: Entity, quality: ?Quality) !Generator {
    if (!shape.isType("IFCARBITRARYOPENPROFILEDEF")) return .{ .points = try profile(file, a, shape) };
    const source = file.refAt(shape, 2) orelse return invalid;
    if (source.isType("IFCPOLYLINE")) return .{ .points = try profile(file, a, shape) };
    const cap = max_vertices / 2;
    var reader = curves.Reader{ .file = file, .a = a, .angle_scale = units.resolvePlaneAngle(file).factor(), .pieces = cap };
    const curve = reader.read(source) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.GeometryTooLarge,
        error.Unsupported => unsupported,
        else => invalid,
    };
    var points: std.ArrayList(V) = .empty;
    const tolerance = curves.closureTolerance(curve.segments);
    for (curve.segments) |s| {
        const start = curves.at(s, false);
        if (points.items.len == 0) {
            try points.append(a, start);
        } else if (vec.distance(points.items[points.items.len - 1], start) > tolerance) return invalid;
        switch (s.type) {
            .line => try points.append(a, s.b.?),
            .polyline => try points.appendSlice(a, s.points[1..]),
            .arc, .circle => {
                const n = try mapping.qualitySampleCount(quality, s.radius.?, @abs(s.sweep), if (@abs(s.sweep) > std.math.pi) 4 else 2);
                if (n > cap - points.items.len) return error.GeometryTooLarge;
                for (1..n + 1) |i| {
                    var partial = s;
                    partial.sweep *= @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
                    try points.append(a, curves.at(partial, true));
                }
            },
            else => return unsupported,
        }
        if (points.items.len > cap) return error.GeometryTooLarge;
    }
    for (points.items) |p| if (p[2] != 0) return unsupported;
    if (curve.closed) _ = points.pop();
    if (points.items.len < (if (curve.closed) @as(usize, 3) else 2)) return invalid;
    return .{ .points = points.items, .closed = curve.closed, .segments = curve.segments };
}

fn strip(a: A, verts: []V, width: usize, periodic: bool, closed: bool) !Faceted {
    const rows = verts.len / width;
    const spans = if (periodic) rows else rows - 1;
    const edges = if (closed) width else width - 1;
    const tris = try a.alloc([3]u32, 2 * spans * edges);
    var n: usize = 0;
    for (0..spans) |i| {
        for (0..edges) |j| {
            const next = (j + 1) % width;
            const p = i * width;
            const q = ((i + 1) % rows) * width;
            tris[n] = .{ @intCast(p + j), @intCast(p + next), @intCast(q + j) };
            tris[n + 1] = .{ @intCast(q + j), @intCast(p + next), @intCast(q + next) };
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
        const location = try sections.Section.location(file, curve, placement);
        const station = location.station;
        if (!(station > last)) return invalid;
        last = station;
        const frame = axis.curveFrame(file, curve, station) orelse return invalid;
        const shape = file.byId(ref.value.asRef() orelse return invalid) orelse return invalid;
        if (!shape.isType(first.type_name)) return invalid;
        const points = if (shape.id == first.id) initial else try profile(file, a, shape);
        if (points.len != initial.len) return unsupported;
        for (points, 0..) |p, j| verts[i * points.len + j] = frame.transformPoint(.{ 0, p[0] + location.offset[0], p[1] + location.offset[1] });
    }
    return strip(a, verts, initial.len, false, false);
}

pub fn build(file: *const File, a: A, item: Entity, quality: ?Quality) !Faceted {
    if (item.isType("IFCSECTIONEDSURFACE")) return sectioned(file, a, item);
    const path = try generator(file, a, file.refAt(item, 0) orelse return invalid, quality);
    const points = path.points;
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
        return strip(a, verts, points.len, false, path.closed);
    }
    const placement = file.refAt(item, 2) orelse return invalid;
    if (!placement.isType("IFCAXIS1PLACEMENT")) return invalid;
    const origin = try curves.point(file, placement.refIdAt(0) orelse return invalid);
    const dir = mapping.strictPlacementDirection(file, placement, 1, 3, .{ 0, 0, 1 }) orelse return invalid;
    try path.checkArcs(origin, dir);
    var radius: f64 = 0;
    var previous: ?V = null;
    const centers = try a.alloc(V, points.len);
    for (0..points.len + @as(usize, @intFromBool(path.closed))) |i| {
        const p = points[i % points.len];
        const center = &centers[i % points.len];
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
    return strip(a, verts, points.len, true, path.closed);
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
        "#24=IFCCARTESIANPOINT((2.,0.));#25=IFCAXIS2PLACEMENT2D(#24,$);#26=IFCCIRCLE(#25,0.5);",
        "#27=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#26);#28=IFCSURFACEOFLINEAREXTRUSION(#27,$,#15,1.);",
        "#29=IFCSURFACEOFREVOLUTION(#27,$,#9);",
        "#30=IFCTRIMMEDCURVE(#26,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(1.5707963267948966)),.T.,.PARAMETER.);",
        "#31=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#30);#32=IFCSURFACEOFLINEAREXTRUSION(#31,$,#15,1.);",
        "#33=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.F.,#30);#34=IFCCOMPOSITECURVE((#33),.F.);",
        "#35=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#34);#36=IFCSURFACEOFREVOLUTION(#35,$,#9);",
        "#37=IFCCARTESIANPOINT((0.9999,0.));#38=IFCAXIS2PLACEMENT2D(#37,$);#39=IFCCIRCLE(#38,1.);",
        "#40=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#39);#41=IFCSURFACEOFREVOLUTION(#40,$,#9);",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "surfaces.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(unsupported, build(&file, arena.allocator(), file.byId(23).?, null));
    try std.testing.expectError(unsupported, build(&file, arena.allocator(), file.byId(41).?, null));
    const pi: f64 = std.math.pi;
    for ([_]f64{ 0.5, pi * 0.7 * 0.5, 0.4 / @cos(0.1) + 0.3 / @cos(0.2), pi, 4 * pi * pi, pi / 4, pi * (pi + 0.5) }, [_]u64{ 16, 17, 18, 28, 29, 32, 36 }) |expected, id| {
        const surface = try build(&file, arena.allocator(), file.byId(id).?, null);
        if (id == 29) try std.testing.expectEqual(2 * surface.verts.len, surface.tris.len);
        var area: f64 = 0;
        for (surface.tris) |t| {
            const p = surface.verts[t[0]];
            area += vec.length(vec.cross(vec.sub(surface.verts[t[1]], p), vec.sub(surface.verts[t[2]], p))) / 2;
        }
        try std.testing.expectApproxEqRel(expected, area, 0.002);
    }
}
