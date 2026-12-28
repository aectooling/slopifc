//! Bounded 3D swept-disk rails. Decode native curve domains before sampling;
//! never close an open rail or bridge a missing segment.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const entity = @import("../parser/entity_instance.zig");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const diag = @import("diagnostics.zig");
const quality_mod = @import("curve_quality.zig");
const absolute = @import("faceted_error.zig");
const Mesh = @import("mesh.zig").Mesh;
const Faceted = @import("taxonomy.zig").Faceted;
const V = [3]f64;
const File = parser.IfcFile;
const Entity = entity.EntityInstance;
const Error = error{ MalformedGeometry, UnsupportedEntity, MissingReference, OutOfMemory, GeometryTooLarge, IncompleteGeometry };

fn unit(v: V) ?V {
    const largest = @max(@abs(v[0]), @max(@abs(v[1]), @abs(v[2])));
    if (!std.math.isFinite(largest) or largest == 0) return null;
    const scaled = V{ v[0] / largest, v[1] / largest, v[2] / largest };
    const length = vec.length(scaled);
    return if (std.math.isFinite(length) and length > 0) vec.scale(scaled, 1 / length) else null;
}

const SplineSeg = struct {
    curve: @import("nurbs.zig").Curve,
    u0: f64,
    u1: f64,
    start_tangent: V,
    end_tangent: V,
    reversed: bool = false,
    id: u64,

    fn param(sp: SplineSeg, t: f64) f64 {
        if (t <= 0) return if (sp.reversed) sp.u1 else sp.u0;
        if (t >= 1) return if (sp.reversed) sp.u0 else sp.u1;
        return if (sp.reversed) sp.u1 - t * (sp.u1 - sp.u0) else sp.u0 + t * (sp.u1 - sp.u0);
    }
};

const Segment = struct {
    a: V,
    b: V,
    // Circle: centre, initial radius vector, oriented unit normal and span.
    arc: ?struct { center: V, x: V, normal: V, span: f64 } = null,
    spline: ?SplineSeg = null,
    domain: f64 = 1,

    fn point(s: Segment, t: f64) V {
        if (s.arc) |c| {
            const angle = c.span * t;
            return vec.add(c.center, vec.add(vec.scale(c.x, @cos(angle)), vec.scale(vec.cross(c.normal, c.x), @sin(angle))));
        }
        if (s.spline) |sp| {
            const u = sp.param(t);
            return sp.curve.on(sp.curve.basis.find(u), u).point;
        }
        return vec.add(s.a, vec.scale(vec.sub(s.b, s.a), t));
    }
    fn tangent(s: Segment, t: f64) ?V {
        if (s.arc) |c| {
            const angle = c.span * t;
            return unit(vec.add(vec.scale(c.x, -@sin(angle)), vec.scale(vec.cross(c.normal, c.x), @cos(angle))));
        }
        if (s.spline) |sp| {
            if (t <= 0) return if (sp.reversed) vec.scale(sp.end_tangent, -1) else sp.start_tangent;
            if (t >= 1) return if (sp.reversed) vec.scale(sp.start_tangent, -1) else sp.end_tangent;
            const u = sp.param(t);
            const raw = unit(sp.curve.on(sp.curve.basis.find(u), u).tangent) orelse return null;
            return if (sp.reversed) vec.scale(raw, -1) else raw;
        }
        return unit(vec.sub(s.b, s.a));
    }
    fn reverse(s: *Segment) void {
        if (s.arc) |*c| {
            c.x = vec.sub(s.b, c.center);
            c.normal = vec.scale(c.normal, -1);
        }
        if (s.spline) |*sp| {
            sp.reversed = !sp.reversed;
        }
        std.mem.swap(V, &s.a, &s.b);
    }
};

const Reader = struct {
    file: *const File,
    alloc: std.mem.Allocator,
    curve_arena: std.heap.ArenaAllocator,
    issues: ?*diag.Issues,
    join_tolerance: f64 = undefined, // Set from the section radius before decoding the rail.
    segments: std.ArrayListUnmanaged(Segment) = .empty,
    ancestors: [16]u64 = undefined,

    fn deinit(r: *Reader) void {
        r.segments.deinit(r.alloc);
        r.curve_arena.deinit();
    }

    fn bad(r: *Reader, id: u64, detail: diag.Detail) Error {
        diag.noteDetail(r.issues, .invalid_geometry, detail, id);
        return error.MalformedGeometry;
    }
    fn unsupported(r: *Reader, id: u64, detail: diag.Detail) Error {
        diag.noteDetail(r.issues, .unsupported_item, detail, id);
        return error.UnsupportedEntity;
    }
    fn ref(r: *Reader, e: Entity, attribute_index: usize) Error!Entity {
        const id = e.refIdAt(attribute_index) orelse return r.bad(e.id, .missing_reference);
        return r.file.byId(id) orelse error.MissingReference;
    }
    fn sense(r: *Reader, e: Entity, attribute_index: usize) Error!bool {
        const value = e.enumAt(attribute_index) orelse return r.bad(e.id, .invalid_attribute);
        if (std.ascii.eqlIgnoreCase(value, ".T.")) return true;
        if (std.ascii.eqlIgnoreCase(value, ".F.")) return false;
        return r.bad(e.id, .invalid_attribute);
    }
    fn validateDirection(r: *Reader, position: Entity, i: usize) Error!void {
        const value = position.valueAt(i) orelse return r.bad(position.id, .invalid_placement);
        if (value == .omitted) return;
        const direction = try r.ref(position, i);
        if (!direction.isType("IFCDIRECTION")) return r.bad(direction.id, .invalid_direction);
        const coords = direction.listAt(0) orelse return r.bad(direction.id, .invalid_direction);
        if (coords.len != 3) return r.bad(direction.id, .invalid_direction);
        var v: V = undefined;
        for (coords, &v) |c, *component| component.* = c.value.asReal() orelse return r.bad(direction.id, .invalid_direction);
        if (unit(v) == null) return r.bad(direction.id, .invalid_direction);
    }
    fn append(r: *Reader, s: Segment) Error!void {
        if (r.segments.items.len == 4096) return error.GeometryTooLarge;
        if (!std.math.isFinite(s.domain) or s.domain <= 0 or
            (!std.math.isFinite(vec.distance(s.a, s.b))) or
            (s.arc == null and s.spline == null and unit(vec.sub(s.b, s.a)) == null)) return r.bad(0, .invalid_dimension);
        try r.segments.append(r.alloc, s);
    }
    fn line(r: *Reader, a: V, b: V) Error!void {
        try r.append(.{ .a = a, .b = b });
    }
    fn point(r: *Reader, value: entity.ArgumentValue) Error!V {
        return mapping.strictCurvePoint(r.file, value);
    }
    fn index(r: *Reader, pool: []const V, arg: entity.Argument) Error!V {
        const i = switch (arg.value) {
            .integer => |i| i,
            else => return r.bad(0, .invalid_index),
        };
        if (i <= 0 or i > pool.len) return r.bad(0, .invalid_index);
        return pool[@intCast(i - 1)];
    }
    fn indexedArc(r: *Reader, a: V, mid: V, b: V) Error!void {
        // Work relative to a: fitting at building/world coordinates loses the
        // small bend to cancellation in squared absolute coordinates.
        const u = vec.sub(mid, a);
        const v = vec.sub(b, a);
        const n = vec.cross(u, v);
        const nn = vec.dot(n, n);
        if (!std.math.isFinite(nn) or nn <= 0) return r.bad(0, .invalid_point);
        const offset = vec.scale(vec.add(vec.scale(vec.cross(v, n), vec.dot(u, u)), vec.scale(vec.cross(n, u), vec.dot(v, v))), 0.5 / nn);
        const center = vec.add(a, offset);
        const normal = unit(n) orelse return r.bad(0, .invalid_point);
        const x = vec.scale(offset, -1);
        const y = vec.cross(normal, x);
        const end = vec.sub(b, center);
        const m = vec.sub(mid, center);
        var span = mapping.normalizeAnglePositive(std.math.atan2(vec.dot(end, y), vec.dot(end, x)));
        var oriented = normal;
        if (mapping.normalizeAnglePositive(std.math.atan2(vec.dot(m, y), vec.dot(m, x))) > span) {
            span = 2 * std.math.pi - span;
            oriented = vec.scale(normal, -1);
        }
        const angle = @import("../units.zig").resolvePlaneAngle(r.file).factor() orelse return r.bad(0, .invalid_attribute);
        try r.append(.{ .a = a, .b = b, .domain = span / angle, .arc = .{ .center = center, .x = x, .normal = oriented, .span = span } });
    }
    fn trim(r: *Reader, e: Entity, i: usize, center: V, x: V, y: V, radius: f64, factor: f64) Error!f64 {
        const set = e.listAt(i) orelse return r.bad(e.id, .invalid_attribute);
        var parameter: ?f64 = null;
        var point_value: ?V = null;
        for (set) |arg| switch (arg.value) {
            .ref_ => point_value = try r.point(arg.value),
            .typed_wrapper => |w| {
                if (!std.ascii.eqlIgnoreCase(w.name, "IFCPARAMETERVALUE") or w.inner.len != 1) return r.bad(e.id, .invalid_attribute);
                parameter = (w.inner[0].value.asReal() orelse return r.bad(e.id, .invalid_attribute)) * factor;
            },
            else => return r.bad(e.id, .invalid_attribute),
        };
        const master = e.enumAt(4) orelse return r.bad(e.id, .invalid_attribute);
        if (!std.ascii.eqlIgnoreCase(master, ".CARTESIAN.") and !std.ascii.eqlIgnoreCase(master, ".PARAMETER.") and !std.ascii.eqlIgnoreCase(master, ".UNSPECIFIED.")) return r.bad(e.id, .invalid_attribute);
        if (parameter != null and (!std.ascii.eqlIgnoreCase(master, ".CARTESIAN.") or point_value == null)) {
            if (!std.math.isFinite(parameter.?)) return r.bad(e.id, .invalid_attribute);
            return parameter.?;
        }
        const p = vec.sub(point_value orelse return r.bad(e.id, .invalid_attribute), center);
        const t = std.math.atan2(vec.dot(p, y), vec.dot(p, x));
        const projected = vec.add(vec.scale(x, radius * @cos(t)), vec.scale(y, radius * @sin(t)));
        if (vec.distance(p, projected) > @max(radius * 1e-8, 1e-9)) return r.bad(e.id, .invalid_point);
        return t;
    }
    fn curve(r: *Reader, e: Entity, depth: usize) Error!void {
        if (depth == r.ancestors.len) return r.unsupported(e.id, .depth_limit);
        for (r.ancestors[0..depth]) |id| if (id == e.id) return r.bad(e.id, .cycle);
        r.ancestors[depth] = e.id;
        if (e.isType("IFCPOLYLINE")) {
            const points = e.listAt(0) orelse return r.bad(e.id, .invalid_attribute);
            if (points.len < 2) return r.bad(e.id, .too_few_points);
            var a = try r.point(points[0].value);
            for (points[1..]) |p| {
                const b = try r.point(p.value);
                try r.line(a, b);
                a = b;
            }
        } else if (e.isType("IFCINDEXEDPOLYCURVE")) {
            if (e.enumAt(2)) |value| if (std.ascii.eqlIgnoreCase(value, ".T.")) return r.bad(e.id, .self_intersecting_loop);
            const list = try r.ref(e, 0);
            if (!list.isType("IFCCARTESIANPOINTLIST3D")) return r.bad(list.id, .invalid_point);
            var points: std.ArrayListUnmanaged(V) = .empty;
            defer points.deinit(r.alloc);
            if (r.file.cursorById(list.id)) |cursor| {
                var coordinates = cursor.cartesianPointList3DCoordinates() orelse return r.bad(list.id, .invalid_point);
                while (coordinates.next()) |p| {
                    if (points.items.len == 16384) return error.GeometryTooLarge;
                    for (p) |v| if (!std.math.isFinite(v)) return r.bad(list.id, .invalid_point);
                    try points.append(r.alloc, p);
                }
                if (coordinates.discarded) return r.bad(list.id, .invalid_point);
            } else {
                const coords = list.listAt(0) orelse return r.bad(list.id, .invalid_point);
                if (coords.len > 16384) return error.GeometryTooLarge;
                for (coords) |row| {
                    const values = switch (row.value) {
                        .list => |v| v,
                        else => return r.bad(list.id, .invalid_point),
                    };
                    if (values.len != 3) return r.bad(list.id, .invalid_point);
                    var p: V = undefined;
                    for (values, &p) |value, *coordinate| {
                        coordinate.* = value.value.asReal() orelse return r.bad(list.id, .invalid_point);
                        if (!std.math.isFinite(coordinate.*)) return r.bad(list.id, .invalid_point);
                    }
                    try points.append(r.alloc, p);
                }
            }
            const pool = points.items;
            if (pool.len < 2) return r.bad(list.id, .too_few_points);
            if (e.valueAt(1) == null) return r.bad(e.id, .invalid_attribute);
            if (e.valueAt(1).? == .omitted) {
                for (pool[0 .. pool.len - 1], pool[1..]) |a, b| try r.line(a, b);
            } else {
                const segments = e.listAt(1) orelse return r.bad(e.id, .invalid_attribute);
                if (segments.len == 0) return r.bad(e.id, .too_few_points);
                for (segments) |seg| {
                    const w = switch (seg.value) {
                        .typed_wrapper => |w| w,
                        else => return r.bad(e.id, .invalid_attribute),
                    };
                    if (w.inner.len != 1) return r.bad(e.id, .invalid_attribute);
                    const indices = switch (w.inner[0].value) {
                        .list => |v| v,
                        else => return r.bad(e.id, .invalid_index),
                    };
                    if (std.ascii.eqlIgnoreCase(w.name, "IFCARCINDEX")) {
                        if (indices.len != 3) return r.bad(e.id, .invalid_index);
                        try r.indexedArc(try r.index(pool, indices[0]), try r.index(pool, indices[1]), try r.index(pool, indices[2]));
                    } else if (std.ascii.eqlIgnoreCase(w.name, "IFCLINEINDEX")) {
                        if (indices.len < 2) return r.bad(e.id, .invalid_index);
                        for (indices[0 .. indices.len - 1], indices[1..]) |a, b| try r.line(try r.index(pool, a), try r.index(pool, b));
                    } else return r.unsupported(e.id, .unsupported_curve);
                }
            }
        } else if (e.isType("IFCCOMPOSITECURVE")) {
            if (e.enumAt(1)) |value| if (std.ascii.eqlIgnoreCase(value, ".T.")) return r.bad(e.id, .self_intersecting_loop);
            const segments = e.listAt(0) orelse return r.bad(e.id, .invalid_attribute);
            if (segments.len == 0) return r.bad(e.id, .too_few_points);
            const begin = r.segments.items.len;
            for (segments, 0..) |arg, i| {
                const id = arg.value.asRef() orelse return r.bad(e.id, .non_reference_member);
                const seg = r.file.byId(id) orelse return error.MissingReference;
                if (!seg.isType("IFCCOMPOSITECURVESEGMENT")) {
                    if (seg.isType("IFCREPARAMETRISEDCOMPOSITECURVESEGMENT")) return r.unsupported(seg.id, .unsupported_curve_parameter);
                    return r.bad(seg.id, .invalid_attribute);
                }
                const transition = seg.enumAt(0) orelse return r.bad(seg.id, .invalid_attribute);
                const open = std.ascii.eqlIgnoreCase(transition, ".DISCONTINUOUS.");
                if (!open and !std.ascii.eqlIgnoreCase(transition, ".CONTINUOUS.") and !std.ascii.eqlIgnoreCase(transition, ".CONTSAMEGRADIENT.") and !std.ascii.eqlIgnoreCase(transition, ".CONTSAMEGRADIENTSAMECURVATURE.")) return r.bad(seg.id, .invalid_attribute);
                if (open and i + 1 != segments.len) return r.bad(seg.id, .disconnected_directrix);
                const start = r.segments.items.len;
                try r.curve(try r.ref(seg, 2), depth + 1);
                if (!try r.sense(seg, 1)) {
                    std.mem.reverse(Segment, r.segments.items[start..]);
                    for (r.segments.items[start..]) |*s| s.reverse();
                }
                if (i > 0) {
                    const previous_id = segments[i - 1].value.asRef().?;
                    const previous = r.file.byId(previous_id).?;
                    const code = previous.enumAt(0).?;
                    if (!std.ascii.eqlIgnoreCase(code, ".CONTINUOUS.")) {
                        const prev_t = r.segments.items[start - 1].tangent(1) orelse return r.bad(previous_id, .invalid_direction);
                        const next_t = r.segments.items[start].tangent(0) orelse return r.bad(previous_id, .invalid_direction);
                        if (vec.dot(prev_t, next_t) < 1 - 1e-8) return r.bad(previous_id, .invalid_direction);
                    }
                }
                if (i + 1 == segments.len and !open and vec.distance(r.segments.items[begin].a, r.segments.items[r.segments.items.len - 1].b) > r.join_tolerance) {
                    // Existing best-effort contract: retain explicit bounded
                    // geometry, report the contradictory declaration as partial.
                    diag.noteDetail(r.issues, .invalid_geometry, .invalid_composite_closure, seg.id);
                }
            }
        } else if (e.isType("IFCTRIMMEDCURVE")) {
            const circle = try r.ref(e, 0);
            if (!circle.isType("IFCCIRCLE")) return r.unsupported(circle.id, .unsupported_curve);
            const pos = try r.ref(circle, 0);
            if (!pos.isType("IFCAXIS2PLACEMENT3D")) return r.bad(pos.id, .invalid_placement);
            _ = try r.point(pos.valueAt(0) orelse return r.bad(pos.id, .invalid_point));
            try r.validateDirection(pos, 1);
            try r.validateDirection(pos, 2);
            const basis = mapping.placement3Basis(r.file, pos) orelse return r.bad(pos.id, .invalid_placement);
            const radius = (circle.valueAt(1) orelse return r.bad(circle.id, .invalid_dimension)).asReal() orelse return r.bad(circle.id, .invalid_dimension);
            if (!std.math.isFinite(radius) or radius <= 0) return r.bad(circle.id, .invalid_dimension);
            const factor = @import("../units.zig").resolvePlaneAngle(r.file).factor() orelse return r.bad(e.id, .invalid_attribute);
            const a = try r.trim(e, 1, basis.origin, basis.x, basis.y, radius, factor);
            const b = try r.trim(e, 2, basis.origin, basis.x, basis.y, radius, factor);
            const sense_value = try r.sense(e, 3);
            var span = mapping.normalizeAnglePositive(if (sense_value) b - a else a - b);
            if (span < 1e-12) {
                if (@abs(b - a) < 1e-12) return r.bad(e.id, .invalid_dimension);
                span = 2 * std.math.pi;
            }
            const x = vec.scale(vec.add(vec.scale(basis.x, @cos(a)), vec.scale(basis.y, @sin(a))), radius);
            var s = Segment{ .a = vec.add(basis.origin, x), .b = undefined, .domain = span / factor, .arc = .{ .center = basis.origin, .x = x, .normal = vec.scale(basis.z, if (sense_value) @as(f64, 1) else -1), .span = span } };
            s.b = s.point(1);
            try r.append(s);
        } else if (e.isType("IFCBSPLINECURVEWITHKNOTS") or e.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
            const Curve = @import("nurbs.zig").Curve;
            if (e.enumAt(4)) |v| if (std.ascii.eqlIgnoreCase(v, ".T.")) return r.bad(e.id, .self_intersecting_loop);
            const spline = try Curve.read(r.file, r.curve_arena.allocator(), e);
            for (e.listAt(1).?) |cp| _ = try r.point(cp.value);
            const dom = spline.basis.domain();
            if (!std.math.isFinite(dom[0]) or !std.math.isFinite(dom[1]) or dom[1] <= dom[0]) return r.bad(e.id, .invalid_dimension);
            const start_s = spline.on(spline.basis.find(dom[0]), dom[0]);
            const end_s = spline.on(spline.basis.find(dom[1]), dom[1]);
            const start_t = unit(start_s.tangent) orelse return r.bad(e.id, .invalid_direction);
            const end_t = unit(end_s.tangent) orelse return r.bad(e.id, .invalid_direction);
            try r.append(.{
                .a = start_s.point,
                .b = end_s.point,
                .spline = .{ .curve = spline, .u0 = dom[0], .u1 = dom[1], .start_tangent = start_t, .end_tangent = end_t, .id = e.id },
                .domain = dom[1] - dom[0],
            });
        } else {
            const Schema = @import("../schema/metadata.zig").Schema;
            if (Schema.forName(r.file.header.schemaName() orelse "")) |schema| {
                const actual = schema.entityIndex(e.type_name) orelse return r.unsupported(e.id, .unsupported_curve);
                const parent = schema.entityIndex("IFCCURVE").?;
                if (!schema.isA(actual, parent)) return r.bad(e.id, .invalid_attribute);
            }
            return r.unsupported(e.id, .unsupported_curve);
        }
    }
};

pub const Result = struct { mesh: Mesh, anchor: V, error_bound: absolute.Bound };

pub fn build(file: *const File, alloc: std.mem.Allocator, scratch: std.mem.Allocator, solid: Entity, transform: mapping.Mat4, quality: ?quality_mod.Resolved, localize: bool, issues: ?*diag.Issues) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Result {
    var reader = Reader{ .file = file, .alloc = scratch, .curve_arena = std.heap.ArenaAllocator.init(scratch), .issues = issues };
    defer reader.deinit();
    return buildImpl(&reader, alloc, solid, transform, quality, localize) catch |err| switch (err) {
        error.OutOfMemory, error.GeometryTooLarge, error.IncompleteGeometry => return @errorCast(err),
        else => {
            const reason: diag.Reason = if (err == error.MissingReference) .missing_reference else if (err == error.UnsupportedEntity) .unsupported_item else .invalid_geometry;
            if (issues == null or !issues.?.has(reason)) diag.noteDetail(issues, reason, if (err == error.MissingReference) .missing_reference else if (err == error.UnsupportedEntity) .unsupported_curve else .invalid_attribute, solid.id);
            return null;
        },
    };
}

/// Collect an exact f64 closed polyhedron for Boolean and opening evaluation.
pub fn collect(file: *const File, alloc: std.mem.Allocator, scratch: std.mem.Allocator, solid: Entity, transform: mapping.Mat4, quality: ?quality_mod.Resolved, issues: ?*diag.Issues) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Faceted {
    var reader = Reader{ .file = file, .alloc = scratch, .curve_arena = std.heap.ArenaAllocator.init(scratch), .issues = issues };
    defer reader.deinit();
    return collectImpl(&reader, alloc, solid, transform, quality) catch |err| switch (err) {
        error.OutOfMemory, error.GeometryTooLarge, error.IncompleteGeometry => return @errorCast(err),
        else => {
            const reason: diag.Reason = if (err == error.MissingReference) .missing_reference else if (err == error.UnsupportedEntity) .unsupported_item else .invalid_geometry;
            if (issues == null or !issues.?.has(reason)) diag.noteDetail(issues, reason, if (err == error.MissingReference) .missing_reference else if (err == error.UnsupportedEntity) .unsupported_curve else .invalid_attribute, solid.id);
            return null;
        },
    };
}

/// Without a plane-angle unit an arc counts radians. Some writers count
/// degrees all the same. Only one such trim is certain: an end past the rail in
/// radians that is exactly its full length in degrees.
fn wholeRailInDegrees(r: *Reader, solid: Entity, domain: f64) bool {
    const units = @import("../units.zig");
    if (units.resolvePlaneAngle(r.file) != .absent) return false;
    const start = solid.args[3].value;
    if (start != .omitted and (start.asReal() orelse 1) != 0) return false;
    const end = solid.args[4].value.asReal() orelse return false;
    var degrees: f64 = 0;
    for (r.segments.items) |s| degrees += if (s.arc) |c| std.math.radiansToDegrees(c.span) else s.domain;
    return end > domain + 1e-9 and @abs(end - degrees) <= 1e-9 * degrees;
}

const Station = struct { point: V, incoming: V, outgoing: V };
const PreparedRail = struct { radius: f64, inner: ?f64, closed: bool, sides: usize };

fn prepareRail(r: *Reader, solid: Entity, quality: ?quality_mod.Resolved, stations: *std.ArrayListUnmanaged(Station)) Error!PreparedRail {
    const polygonal = solid.isType("IFCSWEPTDISKSOLIDPOLYGONAL");
    if (solid.args.len != @as(usize, if (polygonal) 6 else 5)) return r.bad(solid.id, .invalid_attribute);
    var bend: f64 = 0;
    if (polygonal and solid.args[5].value != .omitted) {
        bend = solid.args[5].value.asReal() orelse return r.bad(solid.id, .invalid_dimension);
        if (!std.math.isFinite(bend) or bend < 0) return r.bad(solid.id, .invalid_dimension);
    }
    const radius = solid.args[1].value.asReal() orelse return r.bad(solid.id, .invalid_dimension);
    const inner: ?f64 = if (solid.args[2].value == .omitted) null else solid.args[2].value.asReal() orelse return r.bad(solid.id, .invalid_dimension);
    if (!std.math.isFinite(radius) or radius <= 0) return r.bad(solid.id, .invalid_dimension);
    if (inner) |v| if (!std.math.isFinite(v) or v <= 0 or v >= radius) return r.bad(solid.id, .invalid_dimension);
    if (bend > 0 and bend < radius) return r.bad(solid.id, .bend_radius);
    // Apply the same tolerance to internal joins and end-to-start closure.
    r.join_tolerance = mapping.sourceTolerance(r.file, &.{}, radius);
    const rail = try r.ref(solid, 0);
    // IFC4/IFC4X3 DirectrixIsPolyline: IfcSweptDiskSolidPolygonal only accepts
    // IfcPolyline or IfcIndexedPolyCurve without explicit Segments.
    if (polygonal) {
        const is_polyline = rail.isType("IFCPOLYLINE");
        const is_plain_indexed = rail.isType("IFCINDEXEDPOLYCURVE") and rail.valueAt(1) != null and rail.valueAt(1).? == .omitted;
        if (!is_polyline and !is_plain_indexed) return r.bad(solid.id, .invalid_attribute);
    }
    if (!polygonal and (rail.isType("IFCPOLYNOMIALCURVE") or rail.isType("IFCBSPLINECURVEWITHKNOTS") or rail.isType("IFCRATIONALBSPLINECURVEWITHKNOTS"))) {
        try splineStations(r, solid, rail, radius, quality, stations);
    } else if (rail.isType("IFCGRADIENTCURVE")) {
        try straightGrade(r, solid, rail, stations);
    } else {
        try r.curve(rail, 0);
        if (bend > 0) try fillet(r, solid, bend, radius);
        try segmentStations(r, solid, radius, quality, stations);
    }
    // Collapse strictly interior redundant sub-tolerance collinear stations
    // after trimming so tiny collinear steps cannot make surrounding straight
    // segments appear non-adjacent to checkIntersections (tolerance 1e-9).
    // Always preserve both endpoints (first and last) and every real bend.
    if (stations.items.len > 2) {
        const collapse_tol = @max(r.join_tolerance, 2e-9);
        const last_index = stations.items.len - 1;
        var write: usize = 1;
        for (1..last_index) |idx| {
            const prev = stations.items[write - 1];
            const cur = stations.items[idx];
            const next = stations.items[idx + 1];
            const close_leg = vec.distance(prev.point, cur.point) <= collapse_tol or vec.distance(cur.point, next.point) <= collapse_tol;
            if (close_leg and
                vec.dot(prev.outgoing, cur.incoming) >= 1 - 1e-8 and
                vec.dot(cur.incoming, cur.outgoing) >= 1 - 1e-8 and
                vec.dot(cur.outgoing, next.incoming) >= 1 - 1e-8)
            {
                if (unit(vec.sub(next.point, prev.point))) |chord| {
                    if (vec.dot(chord, cur.incoming) >= 1 - 1e-8 and
                        vec.dot(vec.sub(cur.point, prev.point), chord) >= 0 and
                        vec.dot(vec.sub(next.point, cur.point), chord) >= 0)
                    {
                        continue;
                    }
                }
            }
            stations.items[write] = cur;
            write += 1;
        }
        stations.items[write] = stations.items[last_index];
        write += 1;
        stations.shrinkRetainingCapacity(write);
    }
    const closed = stations.items.len > 2 and vec.distance(stations.items[0].point, stations.items[stations.items.len - 1].point) <= r.join_tolerance;
    if (closed) {
        stations.items[0].incoming = stations.items[stations.items.len - 1].incoming;
        _ = stations.pop();
    }
    if (stations.items.len < 2) return r.bad(solid.id, .too_few_points);
    try checkIntersections(r, stations.items, closed, solid.id);
    var section_radius = radius;
    for (stations.items) |station| {
        const bisector = unit(vec.add(station.incoming, station.outgoing)) orelse return r.bad(solid.id, .invalid_direction);
        const cosine = vec.dot(station.incoming, bisector);
        if (cosine <= 1e-6) return r.bad(solid.id, .invalid_direction);
        section_radius = @max(section_radius, radius / cosine);
    }
    // A mitre stretches the circular section into an ellipse. Its largest
    // radius, rather than the uncut disk radius, bounds section chord sampling.
    if (!std.math.isFinite(section_radius)) return error.GeometryTooLarge;
    const sides: usize = if (quality) |q| try q.segments(section_radius, 2 * std.math.pi, 3) else 64;
    return .{ .radius = radius, .inner = inner, .closed = closed, .sides = sides };
}

fn buildImpl(r: *Reader, alloc: std.mem.Allocator, solid: Entity, transform: mapping.Mat4, quality: ?quality_mod.Resolved, localize: bool) Error!Result {
    var stations: std.ArrayListUnmanaged(Station) = .empty;
    defer stations.deinit(r.alloc);
    const prepared = try prepareRail(r, solid, quality, &stations);
    return sweep(r, alloc, solid, transform, localize, prepared, stations.items);
}

fn collectImpl(r: *Reader, alloc: std.mem.Allocator, solid: Entity, transform: mapping.Mat4, quality: ?quality_mod.Resolved) Error!Faceted {
    var stations: std.ArrayListUnmanaged(Station) = .empty;
    defer stations.deinit(r.alloc);
    const prepared = try prepareRail(r, solid, quality, &stations);
    return collectSweep(r, alloc, solid, transform, prepared, stations.items);
}

/// Round the corners of a polyline with arcs of one radius, tangent to both
/// edges. An arc takes the parameters of the two pieces of edge it replaces,
/// so a trim still counts the edges of the polyline as it was written.
fn fillet(r: *Reader, solid: Entity, radius: f64, disk_radius: f64) Error!void {
    const Corner = struct { setback: f64 = 0, normal: V = undefined, span: f64 = 0 };
    const lines = try r.alloc.dupe(Segment, r.segments.items);
    defer r.alloc.free(lines);
    const n = lines.len;
    if (n == 0) return r.bad(solid.id, .too_few_points);
    const total: f64 = @floatFromInt(n);
    const whole = (solid.args[3].value == .omitted or solid.args[3].value.asReal() == 0) and
        (solid.args[4].value == .omitted or solid.args[4].value.asReal() == total);
    // A whole closed bar has no ends, so its first point is a corner as well.
    const closed = n > 2 and whole and vec.distance(lines[0].a, lines[n - 1].b) <= r.join_tolerance;
    // Corner i lies before line i.
    const corners = try r.alloc.alloc(Corner, n + 1);
    defer r.alloc.free(corners);
    @memset(corners, .{});
    for (corners, 0..) |*corner, i| {
        if (i % n == 0 and !closed) continue;
        const u = lines[(i + n - 1) % n].tangent(1).?;
        const v = lines[i % n].tangent(0).?;
        const cross = vec.cross(u, v);
        const sine = vec.length(cross);
        const cosine = vec.dot(u, v);
        if (cosine < 0 and (sine == 0 or 1 + cosine <= 1e-12)) return r.bad(solid.id, .invalid_direction);
        const setback = radius * sine / (1 + cosine); // tan(turn / 2)
        if (!std.math.isFinite(setback)) return r.bad(solid.id, .invalid_direction);
        if (setback <= r.join_tolerance) continue;
        // Compare scalar radii directly so floating-point rotation rounding on
        // the reconstructed arc vector cannot admit a pinched FilletRadius == Radius bend.
        if (radius <= disk_radius) return r.bad(solid.id, .bend_radius);
        corner.* = .{ .setback = setback, .normal = vec.scale(cross, 1 / sine), .span = std.math.atan2(sine, cosine) };
    }
    r.segments.clearRetainingCapacity();
    // The parameter that the rail has reached.
    var from = corners[0].setback / vec.distance(lines[0].a, lines[0].b);
    for (lines, corners[0..n], corners[1..], 0..) |s, before, after, i| {
        const u = s.tangent(0).?;
        const length = vec.distance(s.a, s.b);
        const rest = length - before.setback - after.setback;
        if (!(rest >= -r.join_tolerance)) return r.bad(solid.id, .bend_radius);
        const at = @as(f64, @floatFromInt(i)) + 1;
        const end = vec.sub(s.b, vec.scale(u, after.setback));
        // Two arcs may use up the whole edge between them, as in a hook.
        // An unfilleted edge (neither corner bent) always keeps its own
        // authored segment and parameter span [i, i + 1].
        if (rest > r.join_tolerance or (before.setback == 0 and after.setback == 0)) {
            const to = at - after.setback / length;
            try r.append(.{ .a = vec.add(s.a, vec.scale(u, before.setback)), .b = end, .domain = to - from });
            from = to;
        }
        if (after.setback > 0) {
            const following = lines[(i + 1) % n];
            const to = at + after.setback / vec.distance(following.a, following.b);
            const inward = vec.scale(vec.cross(after.normal, u), radius);
            try r.append(.{
                .a = end,
                .b = vec.add(following.a, vec.scale(following.tangent(0).?, after.setback)),
                .domain = to - from,
                .arc = .{ .center = vec.add(end, inward), .x = vec.scale(inward, -1), .normal = after.normal, .span = after.span },
            });
            from = to;
        } else if (i + 1 == n and from < total and r.segments.items.len > 0) {
            r.segments.items[r.segments.items.len - 1].domain += total - from;
        }
    }
}

/// Trim in native knot coordinates. Sample each span independently so the
/// two tangents at a repeated knot can form a real mitre.
// A constant grade over one plan line is exactly a 3D line. Its trim
// parameters are horizontal stations, not distances down the slope.
// Alignments commonly finish with a zero-length station marker.
fn straightGrade(r: *Reader, solid: Entity, rail: Entity, stations: *std.ArrayListUnmanaged(Station)) Error!void {
    const axis = @import("linear_axis.zig");
    const plan = try r.ref(rail, 2);
    if (!plan.isType("IFCCOMPOSITECURVE")) return r.unsupported(rail.id, .unsupported_curve);
    var end: f64 = 0;
    for ([_]Entity{ plan, rail }) |curve| {
        const refs = curve.listAt(0) orelse return r.bad(curve.id, .invalid_attribute);
        if (refs.len == 0 or refs.len > 2) return r.unsupported(rail.id, .unsupported_curve);
        for (refs, 0..) |ref, i| {
            const segment = r.file.byId(ref.value.asRef() orelse return r.bad(curve.id, .invalid_attribute)) orelse return error.MissingReference;
            if (!segment.isType("IFCCURVESEGMENT") or !(try r.ref(segment, 4)).isType("IFCLINE")) return r.unsupported(rail.id, .unsupported_curve);
            const span = axis.length(segment, 3) orelse return r.unsupported(rail.id, .unsupported_curve);
            if (i == 1 and span != 0) return r.unsupported(rail.id, .unsupported_curve);
            if (i == 0 and curve.id == plan.id) end = @abs(span);
        }
    }
    if (!(end > 0)) return r.bad(rail.id, .invalid_dimension);
    var range = [2]f64{ 0, end };
    for (solid.args[3..5], &range) |arg, *station| {
        if (arg.value != .omitted) station.* = arg.value.asReal() orelse return r.bad(solid.id, .invalid_attribute);
        if (!std.math.isFinite(station.*) or station.* < 0 or station.* > end) return r.bad(solid.id, .invalid_attribute);
    }
    if (range[0] >= range[1]) return r.bad(solid.id, .invalid_attribute);
    for (range) |station| {
        const frame = axis.curveFrame(r.file, rail, station) orelse return r.unsupported(rail.id, .unsupported_curve);
        const tangent = frame.transformVec(.{ 1, 0, 0 });
        try stations.append(r.alloc, .{ .point = frame.transformPoint(@splat(0)), .incoming = tangent, .outgoing = tangent });
    }
    const first = stations.items[0];
    const last = stations.items[1];
    // Compare analytical directions independently of survey-coordinate
    // subtraction. Check the displacement in length units so endpoint
    // rounding cannot be amplified by normalizing a short trim.
    const tangent = first.incoming;
    if (vec.distance(tangent, last.incoming) > 1e-10) return r.unsupported(rail.id, .unsupported_curve);
    const run = vec.length(.{ tangent[0], tangent[1], 0 });
    if (!(run > 0)) return r.bad(rail.id, .invalid_direction);
    const length = (range[1] - range[0]) / run;
    const delta = vec.sub(last.point, first.point);
    if (!(vec.length(delta) > 0)) return r.bad(rail.id, .invalid_dimension);
    const tolerance = @import("../analytic/curves.zig").lengthTolerance(&.{ first.point, last.point }, length);
    if (vec.distance(delta, vec.scale(tangent, length)) > tolerance) return r.unsupported(rail.id, .unsupported_curve);
}

fn splineStations(r: *Reader, solid: Entity, rail: Entity, radius: f64, quality: ?quality_mod.Resolved, stations: *std.ArrayListUnmanaged(Station)) Error!void {
    const Curve = @import("nurbs.zig").Curve;
    if (rail.enumAt(4)) |v| if (std.ascii.eqlIgnoreCase(v, ".T.")) return r.bad(rail.id, .self_intersecting_loop);
    var arena = std.heap.ArenaAllocator.init(r.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const polynomial = rail.isType("IFCPOLYNOMIALCURVE");
    const sagitta = if (quality) |q| q.chord_error orelse radius / 100 else radius / 100;
    const poly = @import("polynomial.zig");
    const curve = if (polynomial) try poly.read(r.file, a, solid, rail, @min(r.join_tolerance, sagitta / 1000), r.issues) else try Curve.read(r.file, a, rail);
    if (!polynomial) for (rail.listAt(1).?) |cp| {
        _ = try r.point(cp.value);
    };
    const domain = curve.basis.domain();
    var range = domain;
    if (!polynomial) for (solid.args[3..5], &range) |arg, *u| {
        if (arg.value == .omitted) {
            if (std.ascii.startsWithIgnoreCase(r.file.header.schemaName() orelse "", "IFC2X3")) return r.bad(solid.id, .invalid_attribute);
        } else u.* = arg.value.asReal() orelse return r.bad(solid.id, .invalid_attribute);
        if (!std.math.isFinite(u.*) or u.* < domain[0] or u.* > domain[1]) return r.bad(solid.id, .invalid_attribute);
    };
    if (range[0] >= range[1]) return r.bad(solid.id, .invalid_attribute);
    var work: @import("work.zig").Work = .{};
    var params: std.ArrayListUnmanaged(f64) = .empty;
    const cap = if (quality) |q| @min(q.max_segments, 4096) else 4096;
    var spans = curve.basis.spans();
    while (spans.next()) |span| {
        const lo = @max(span[0], range[0]);
        const hi = @min(span[1], range[1]);
        if (lo >= hi) continue;
        const used = stations.items.len -| 1;
        if (used >= cap) return error.GeometryTooLarge;
        const limit = Curve.Limit{
            .turn = if (quality) |q| q.max_angle else std.math.pi / 32.0,
            .sagitta = sagitta,
            .second_derivative_bound = if (polynomial) poly.secondDerivativeBound(curve) else null,
            .offset = radius,
            .count = cap - used - 1,
        };
        params.clearRetainingCapacity();
        try curve.divide(a, &work, &params, lo, hi, limit);
        const index = curve.basis.find(lo);
        for (0..params.items.len + 2) |i| {
            const u = if (i == 0) lo else if (i > params.items.len) hi else params.items[i - 1];
            const sample = curve.on(index, u);
            const tangent = unit(sample.tangent) orelse return r.bad(rail.id, .invalid_direction);
            if (i == 0 and stations.items.len != 0) {
                stations.items[stations.items.len - 1].outgoing = tangent;
            } else try stations.append(r.alloc, .{ .point = sample.point, .incoming = tangent, .outgoing = tangent });
        }
    }
}

/// Double-double accumulator for composite curve parameter domains so tiny
/// knot intervals (e.g. 1e-17 after a unit line) are not lost to f64 rounding.
const DD = struct {
    hi: f64,
    lo: f64 = 0,

    fn twoSum(a: f64, b: f64) DD {
        const s = a + b;
        const v = s - a;
        return .{ .hi = s, .lo = (a - (s - v)) + (b - v) };
    }
    fn addReal(a: DD, b: f64) DD {
        const s = twoSum(a.hi, b);
        return twoSum(s.hi, s.lo + a.lo);
    }
    fn sub(a: DD, b: DD) DD {
        const s = twoSum(a.hi, -b.hi);
        const t = twoSum(a.lo, -b.lo);
        const c = twoSum(s.hi, s.lo + t.hi);
        return twoSum(c.hi, c.lo + t.lo);
    }
    fn cmp(a: DD, b: DD) std.math.Order {
        const d = sub(a, b);
        const v = d.hi + d.lo;
        return if (v < 0) .lt else if (v > 0) .gt else .eq;
    }
    fn min(a: DD, b: DD) DD {
        return if (cmp(a, b) == .lt) a else b;
    }
    fn max(a: DD, b: DD) DD {
        return if (cmp(a, b) == .gt) a else b;
    }
    fn value(a: DD) f64 {
        return a.hi + a.lo;
    }
};

fn segmentStations(r: *Reader, solid: Entity, radius: f64, quality: ?quality_mod.Resolved, stations: *std.ArrayListUnmanaged(Station)) Error!void {
    const segments = r.segments.items;
    if (segments.len == 0) return r.bad(solid.id, .too_few_points);
    var domain: DD = .{ .hi = 0 };
    for (segments, 0..) |s, i| {
        if (i > 0 and vec.distance(segments[i - 1].b, s.a) > r.join_tolerance) return r.bad(solid.id, .disconnected_directrix);
        if (s.arc) |c| if (vec.length(c.x) <= radius) return r.bad(solid.id, .bend_radius);
        domain = domain.addReal(s.domain);
    }
    if (!std.math.isFinite(domain.hi) or !std.math.isFinite(domain.lo)) return r.bad(solid.id, .invalid_dimension);
    var parameters = [2]DD{ .{ .hi = 0 }, domain };
    const whole = wholeRailInDegrees(r, solid, domain.value());
    // The rail is certain, but the file does not say so in its own units.
    if (whole) diag.noteDetail(r.issues, .invalid_geometry, .invalid_attribute, solid.id);
    if (!whole) for (solid.args[3..5], 0..) |arg, i| {
        if (arg.value == .omitted) {
            if (std.ascii.startsWithIgnoreCase(r.file.header.schemaName() orelse "", "IFC2X3")) return r.bad(solid.id, .invalid_attribute);
        } else {
            const v = arg.value.asReal() orelse return r.bad(solid.id, .invalid_attribute);
            if (!std.math.isFinite(v) or v < 0 or DD.sub(.{ .hi = v }, domain).value() > 1e-9) return r.bad(solid.id, .invalid_attribute);
            parameters[i] = DD.min(.{ .hi = v }, domain);
        }
    };
    if (DD.cmp(parameters[0], parameters[1]) != .lt) return r.bad(solid.id, .invalid_attribute);
    const open_start = whole or solid.args[3].value == .omitted;
    const open_end = whole or solid.args[4].value == .omitted;
    var cursor: DD = .{ .hi = 0 };
    for (segments) |s| {
        const next_cursor = cursor.addReal(s.domain);
        const start = if (open_start) cursor else DD.max(parameters[0], cursor);
        const end = if (open_end) next_cursor else DD.min(parameters[1], next_cursor);
        const cursor_f = cursor.value();
        const next_f = next_cursor.value();
        const distinct_bounds = cursor_f < next_f;
        const at_cursor_start = distinct_bounds and !open_start and parameters[0].lo == 0 and parameters[0].hi == cursor_f;
        const at_next_start = distinct_bounds and !open_start and parameters[0].lo == 0 and parameters[0].hi == next_f;
        const at_cursor_end = distinct_bounds and !open_end and parameters[1].lo == 0 and parameters[1].hi == cursor_f;
        const at_next_end = distinct_bounds and !open_end and parameters[1].lo == 0 and parameters[1].hi == next_f;
        const included = !at_cursor_end and !at_next_start and (DD.cmp(end, start) == .gt or
            (open_end and DD.cmp(cursor, parameters[0]) != .lt) or
            (open_start and DD.cmp(next_cursor, parameters[1]) != .gt and DD.cmp(cursor, parameters[1]) == .lt));
        if (included) {
            const lo = if (open_start or at_cursor_start or DD.cmp(parameters[0], cursor) != .gt)
                @as(f64, 0)
            else
                std.math.clamp(DD.sub(start, cursor).value() / s.domain, 0, 1);
            const hi = if (open_end or at_next_end or DD.cmp(parameters[1], next_cursor) != .lt)
                @as(f64, 1)
            else
                std.math.clamp(DD.sub(end, cursor).value() / s.domain, 0, 1);
            if (!(hi > lo)) {
                cursor = next_cursor;
                continue;
            }
            if (s.spline) |sp| {
                const Curve = @import("nurbs.zig").Curve;
                const trim_lo = if (sp.reversed) sp.param(hi) else sp.param(lo);
                const trim_hi = if (sp.reversed) sp.param(lo) else sp.param(hi);
                var local: std.ArrayListUnmanaged(Station) = .empty;
                defer local.deinit(r.alloc);
                var arena = std.heap.ArenaAllocator.init(r.alloc);
                defer arena.deinit();
                const scratch_a = arena.allocator();
                var work: @import("work.zig").Work = .{};
                var params: std.ArrayListUnmanaged(f64) = .empty;
                const cap = if (quality) |q| @min(q.max_segments, 4096) else 4096;
                var spans = sp.curve.basis.spans();
                while (spans.next()) |span| {
                    const s_lo = @max(span[0], trim_lo);
                    const s_hi = @min(span[1], trim_hi);
                    if (s_lo >= s_hi) continue;
                    const used = local.items.len -| 1;
                    if (used >= cap) return error.GeometryTooLarge;
                    const limit = Curve.Limit{
                        .turn = if (quality) |q| q.max_angle else std.math.pi / 32.0,
                        .sagitta = if (quality) |q| q.chord_error orelse radius / 100 else radius / 100,
                        .offset = radius,
                        .count = cap - used - 1,
                    };
                    params.clearRetainingCapacity();
                    try sp.curve.divide(scratch_a, &work, &params, s_lo, s_hi, limit);
                    const index = sp.curve.basis.find(s_lo);
                    for (0..params.items.len + 2) |i| {
                        const u = if (i == 0) s_lo else if (i > params.items.len) s_hi else params.items[i - 1];
                        const sample = sp.curve.on(index, u);
                        const tangent = unit(sample.tangent) orelse return r.bad(sp.id, .invalid_direction);
                        if (i == 0 and local.items.len != 0) {
                            local.items[local.items.len - 1].outgoing = tangent;
                        } else {
                            if (local.items.len + stations.items.len >= 16384) return error.GeometryTooLarge;
                            try local.append(r.alloc, .{ .point = sample.point, .incoming = tangent, .outgoing = tangent });
                        }
                    }
                }
                if (local.items.len < 2) return r.bad(sp.id, .invalid_dimension);
                if (sp.reversed) {
                    std.mem.reverse(Station, local.items);
                    for (local.items) |*st| {
                        const old_in = st.incoming;
                        st.incoming = vec.scale(st.outgoing, -1);
                        st.outgoing = vec.scale(old_in, -1);
                    }
                }
                for (local.items, 0..) |st, i| {
                    if (i == 0 and stations.items.len != 0) {
                        stations.items[stations.items.len - 1].outgoing = st.outgoing;
                    } else try stations.append(r.alloc, st);
                }
            } else {
                const n: usize = if (s.arc) |c| try mapping.qualitySampleCount(quality, vec.length(c.x) + radius, c.span * (hi - lo), 2) else 1;
                if (n >= 16384 - stations.items.len) return error.GeometryTooLarge;
                for (0..n + 1) |i| {
                    const t = lo + (hi - lo) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
                    const tangent = s.tangent(t) orelse return r.bad(solid.id, .invalid_direction);
                    if (i == 0 and stations.items.len != 0) {
                        stations.items[stations.items.len - 1].outgoing = tangent;
                    } else try stations.append(r.alloc, .{ .point = s.point(t), .incoming = tangent, .outgoing = tangent });
                }
            }
        }
        cursor = next_cursor;
    }
}

fn sweep(r: *Reader, alloc: std.mem.Allocator, solid: Entity, transform: mapping.Mat4, localize: bool, prepared: PreparedRail, station_items: []const Station) Error!Result {
    const radius = prepared.radius;
    const inner = prepared.inner;
    const closed = prepared.closed;
    const sides = prepared.sides;
    const rings = station_items.len;
    const layers: usize = if (inner != null) 2 else 1;
    const origin = if (localize) station_items[0].point else V{ 0, 0, 0 };
    // A perimeter fan on an open solid cap has ear height r*(1 - cos(2*pi/sides))
    // in transformed coordinates. On a long thin cable (including scaled mapped
    // cables) with 64 legacy sides, that height can fall below binary32 precision
    // at the far cap and collapse. Insert cap centers when either cap risks collapse.
    const cap_centers: usize = if (!closed and inner == null) blk: {
        const sagitta_ratio = 1.0 - @cos(2.0 * std.math.pi / @as(f64, @floatFromInt(sides)));
        var needs_centers = false;
        for ([_]usize{ 0, rings - 1 }) |end_ring| {
            const station = station_items[end_ring];
            const rel = vec.sub(station.point, origin);
            const p = if (localize) transform.transformVec(rel) else transform.transformPoint(rel);
            var max_coord: f64 = 0;
            for (p) |v| max_coord = @max(max_coord, @abs(v));
            const ulp = @max(max_coord * std.math.floatEps(f32), std.math.floatTrueMin(f32));
            const cap_t = if (end_ring == 0) station.outgoing else station.incoming;
            const ref: V = if (@abs(cap_t[2]) < 0.9) .{ 0, 0, 1 } else .{ 0, 1, 0 };
            const u = unit(vec.cross(ref, cap_t)) orelse continue;
            const w = vec.cross(cap_t, u);
            const tu = transform.transformVec(u);
            const tw = transform.transformVec(w);
            const max_len = @max(vec.length(tu), vec.length(tw));
            const min_scale = if (max_len > 0) vec.length(vec.cross(tu, tw)) / max_len else 0;
            const ear_height = radius * min_scale * sagitta_ratio;
            if (ear_height <= 16.0 * ulp) {
                needs_centers = true;
                break;
            }
        }
        break :blk if (needs_centers) @as(usize, 2) else 0;
    } else 0;
    const ring_vertices = std.math.mul(usize, rings * layers, sides) catch return error.GeometryTooLarge;
    const vertices = std.math.add(usize, ring_vertices, cap_centers) catch return error.GeometryTooLarge;
    const joins = if (closed) rings else rings - 1;
    const caps = if (closed) 0 else std.math.mul(usize, if (inner != null) 4 else 2, if (inner != null or cap_centers != 0) sides else sides - 2) catch return error.GeometryTooLarge;
    const triangles = std.math.add(usize, std.math.mul(usize, joins * layers * 2, sides) catch return error.GeometryTooLarge, caps) catch return error.GeometryTooLarge;
    Mesh.checkCounts(vertices, triangles) catch return error.GeometryTooLarge;
    var mesh = Mesh{ .allocator = alloc, .nv = @intCast(vertices), .nt = @intCast(triangles), .verts = try alloc.alloc(f32, vertices * 3), .norms = &.{}, .tris = &.{} };
    errdefer mesh.deinit();
    mesh.norms = try alloc.alloc(f32, vertices * 3);
    @memset(mesh.norms, 0);
    mesh.tris = try alloc.alloc(u32, triangles * 3);
    const anchor = if (localize) transform.transformPoint(origin) else V{ 0, 0, 0 };
    var bound: absolute.Bound = .{ 0, 0, 0 };
    const first_tangent = station_items[0].outgoing;
    const reference: V = if (@abs(first_tangent[2]) < 0.9) .{ 0, 0, 1 } else .{ 0, 1, 0 };
    var x = unit(vec.cross(reference, first_tangent)).?;
    var previous_tangent = first_tangent;
    var seam_roll: f64 = 0;
    var rail_length: f64 = 0;
    if (closed) {
        var probe = x;
        var previous = first_tangent;
        var first_frame: V = undefined;
        for (station_items, 0..) |station, i| {
            probe = transport(probe, previous, station.incoming) orelse return r.bad(solid.id, .invalid_direction);
            if (i == 0) first_frame = probe;
            probe = transport(probe, station.incoming, station.outgoing) orelse return r.bad(solid.id, .invalid_direction);
            previous = station.outgoing;
            rail_length += vec.distance(station.point, station_items[(i + 1) % rings].point);
        }
        probe = transport(probe, previous, station_items[0].incoming) orelse return r.bad(solid.id, .invalid_direction);
        seam_roll = std.math.atan2(vec.dot(vec.cross(probe, first_frame), station_items[0].incoming), vec.dot(probe, first_frame));
    }
    var travelled: f64 = 0;
    // Parallel transport section frames, using analytic tangents on bends.
    for (station_items, 0..) |station, ring| {
        const tangent = station.incoming;
        x = transport(x, previous_tangent, tangent) orelse return r.bad(solid.id, .invalid_direction);
        if (ring > 0) travelled += vec.distance(station_items[ring - 1].point, station.point);
        // A closed spatial rail can have transport holonomy. Spread the seam
        // roll along it instead of twisting the final strip onto the first ring.
        const roll = if (closed) seam_roll * travelled / rail_length else 0;
        const section_x = vec.add(vec.scale(x, @cos(roll)), vec.scale(vec.cross(tangent, x), @sin(roll)));
        const y = vec.cross(tangent, section_x);
        const bisector = unit(vec.add(tangent, station.outgoing)) orelse return r.bad(solid.id, .invalid_direction);
        const denominator = vec.dot(tangent, bisector);
        if (denominator <= 1e-6) return r.bad(solid.id, .invalid_direction);
        for (0..layers) |layer| for (0..sides) |side| {
            const angle = 2 * std.math.pi * @as(f64, @floatFromInt(side)) / @as(f64, @floatFromInt(sides));
            const radial = vec.scale(vec.add(vec.scale(section_x, @cos(angle)), vec.scale(y, @sin(angle))), if (layer == 0) radius else inner.?);
            const mitred = vec.sub(radial, vec.scale(tangent, vec.dot(radial, bisector) / denominator));
            const relative = vec.add(vec.sub(station.point, origin), mitred);
            const p = if (localize) transform.transformVec(relative) else transform.transformPoint(relative);
            const index = (ring * layers + layer) * sides + side;
            var q: [3]f32 = undefined;
            for (0..3) |axis| {
                q[axis] = @floatCast(p[axis]);
                if (!std.math.isFinite(q[axis])) return error.GeometryTooLarge;
                mesh.verts[index * 3 + axis] = q[axis];
            }
            try absolute.cast(&bound, p, q);
        };
        // Carry a frame perpendicular to the outgoing segment through a mitre.
        x = transport(x, tangent, station.outgoing) orelse return r.bad(solid.id, .invalid_direction);
        previous_tangent = station.outgoing;
    }
    if (cap_centers != 0) for (0..2) |end| {
        const station = station_items[if (end == 0) 0 else rings - 1];
        const relative = vec.sub(station.point, origin);
        const p = if (localize) transform.transformVec(relative) else transform.transformPoint(relative);
        const index = ring_vertices + end;
        var q: [3]f32 = undefined;
        for (0..3) |axis| {
            q[axis] = @floatCast(p[axis]);
            if (!std.math.isFinite(q[axis])) return error.GeometryTooLarge;
            mesh.verts[index * 3 + axis] = q[axis];
        }
        try absolute.cast(&bound, p, q);
    };
    var ti: usize = 0;
    for (0..joins) |ring| for (0..layers) |layer| for (0..sides) |side| {
        const a = (ring * layers + layer) * sides + side;
        const b = (ring * layers + layer) * sides + (side + 1) % sides;
        const c = (((ring + 1) % rings) * layers + layer) * sides + side;
        const d = (((ring + 1) % rings) * layers + layer) * sides + (side + 1) % sides;
        const forward = vec.sub(station_items[(ring + 1) % rings].point, station_items[ring].point);
        const along = transform.transformVec(forward);
        const edge = V{ @as(f64, mesh.verts[c * 3]) - mesh.verts[a * 3], @as(f64, mesh.verts[c * 3 + 1]) - mesh.verts[a * 3 + 1], @as(f64, mesh.verts[c * 3 + 2]) - mesh.verts[a * 3 + 2] };
        if (vec.dot(edge, along) <= 0) return r.bad(solid.id, .precision_loss);
        triangle(&mesh, &ti, a, b, d, layer != 0);
        triangle(&mesh, &ti, a, d, c, layer != 0);
    };
    if (!closed) for (0..2) |end| {
        const offset = end * (rings - 1) * layers * sides;
        if (inner != null) {
            for (0..sides) |side| {
                const next = (side + 1) % sides;
                triangle(&mesh, &ti, offset + side, offset + sides + side, offset + sides + next, end == 1);
                triangle(&mesh, &ti, offset + side, offset + sides + next, offset + next, end == 1);
            }
        } else if (cap_centers != 0) {
            const center = ring_vertices + end;
            for (0..sides) |side| {
                const next = (side + 1) % sides;
                triangle(&mesh, &ti, center, offset + side, offset + next, end == 0);
            }
        } else for (1..sides - 1) |side| triangle(&mesh, &ti, offset, offset + side, offset + side + 1, end == 0);
    };
    std.debug.assert(ti == mesh.tris.len);
    // Transform reflections reverse winding once. Reject collapsed output;
    // diagnostics must never publish it as a successful sampled solid.
    const det = vec.dot(transform.transformVec(.{ 1, 0, 0 }), vec.cross(transform.transformVec(.{ 0, 1, 0 }), transform.transformVec(.{ 0, 0, 1 })));
    for (0..mesh.nt) |i| {
        const ids = mesh.tris[i * 3 ..][0..3];
        if (det < 0) std.mem.swap(u32, &ids[1], &ids[2]);
        var p: [3]V = undefined;
        for (ids, &p) |id, *v| v.* = .{ mesh.verts[id * 3], mesh.verts[id * 3 + 1], mesh.verts[id * 3 + 2] };
        const normal = unit(vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]))) orelse return r.bad(solid.id, .precision_loss);
        for (ids) |id| for (0..3) |axis| {
            mesh.norms[id * 3 + axis] += @floatCast(normal[axis]);
        };
    }
    for (0..mesh.nv) |i| {
        const normal = unit(.{ mesh.norms[i * 3], mesh.norms[i * 3 + 1], mesh.norms[i * 3 + 2] }) orelse return r.bad(solid.id, .invalid_direction);
        for (0..3) |axis| mesh.norms[i * 3 + axis] = @floatCast(normal[axis]);
    }
    return .{ .mesh = mesh, .anchor = anchor, .error_bound = bound };
}

fn collectSweep(r: *Reader, alloc: std.mem.Allocator, solid: Entity, transform: mapping.Mat4, prepared: PreparedRail, station_items: []const Station) Error!Faceted {
    const radius = prepared.radius;
    const inner = prepared.inner;
    const closed = prepared.closed;
    const sides = prepared.sides;
    const rings = station_items.len;
    const layers: usize = if (inner != null) 2 else 1;
    const vertices = std.math.mul(usize, rings * layers, sides) catch return error.GeometryTooLarge;
    const joins = if (closed) rings else rings - 1;
    const caps = if (closed) 0 else std.math.mul(usize, if (inner != null) 4 else 2, if (inner != null) sides else sides - 2) catch return error.GeometryTooLarge;
    const triangles = std.math.add(usize, std.math.mul(usize, joins * layers * 2, sides) catch return error.GeometryTooLarge, caps) catch return error.GeometryTooLarge;
    Mesh.checkCounts(vertices, triangles) catch return error.GeometryTooLarge;
    const verts = try alloc.alloc(V, vertices);
    errdefer alloc.free(verts);
    const tris = try alloc.alloc([3]u32, triangles);
    errdefer alloc.free(tris);
    const first_tangent = station_items[0].outgoing;
    const reference: V = if (@abs(first_tangent[2]) < 0.9) .{ 0, 0, 1 } else .{ 0, 1, 0 };
    var x = unit(vec.cross(reference, first_tangent)).?;
    var previous_tangent = first_tangent;
    var seam_roll: f64 = 0;
    var rail_length: f64 = 0;
    if (closed) {
        var probe = x;
        var previous = first_tangent;
        var first_frame: V = undefined;
        for (station_items, 0..) |station, i| {
            probe = transport(probe, previous, station.incoming) orelse return r.bad(solid.id, .invalid_direction);
            if (i == 0) first_frame = probe;
            probe = transport(probe, station.incoming, station.outgoing) orelse return r.bad(solid.id, .invalid_direction);
            previous = station.outgoing;
            rail_length += vec.distance(station.point, station_items[(i + 1) % rings].point);
        }
        probe = transport(probe, previous, station_items[0].incoming) orelse return r.bad(solid.id, .invalid_direction);
        seam_roll = std.math.atan2(vec.dot(vec.cross(probe, first_frame), station_items[0].incoming), vec.dot(probe, first_frame));
    }
    var travelled: f64 = 0;
    for (station_items, 0..) |station, ring| {
        const tangent = station.incoming;
        x = transport(x, previous_tangent, tangent) orelse return r.bad(solid.id, .invalid_direction);
        if (ring > 0) travelled += vec.distance(station_items[ring - 1].point, station.point);
        const roll = if (closed) seam_roll * travelled / rail_length else 0;
        const section_x = vec.add(vec.scale(x, @cos(roll)), vec.scale(vec.cross(tangent, x), @sin(roll)));
        const y = vec.cross(tangent, section_x);
        const bisector = unit(vec.add(tangent, station.outgoing)) orelse return r.bad(solid.id, .invalid_direction);
        const denominator = vec.dot(tangent, bisector);
        if (denominator <= 1e-6) return r.bad(solid.id, .invalid_direction);
        for (0..layers) |layer| for (0..sides) |side| {
            const angle = 2 * std.math.pi * @as(f64, @floatFromInt(side)) / @as(f64, @floatFromInt(sides));
            const radial = vec.scale(vec.add(vec.scale(section_x, @cos(angle)), vec.scale(y, @sin(angle))), if (layer == 0) radius else inner.?);
            const mitred = vec.sub(radial, vec.scale(tangent, vec.dot(radial, bisector) / denominator));
            const p = transform.transformPoint(vec.add(station.point, mitred));
            for (p) |coord| if (!std.math.isFinite(coord)) return error.GeometryTooLarge;
            verts[(ring * layers + layer) * sides + side] = p;
        };
        x = transport(x, tangent, station.outgoing) orelse return r.bad(solid.id, .invalid_direction);
        previous_tangent = station.outgoing;
    }
    var ti: usize = 0;
    const emit = struct {
        fn push(out: [][3]u32, cursor: *usize, a: usize, b: usize, c: usize, reverse: bool) void {
            out[cursor.*] = .{ @intCast(a), @intCast(if (reverse) c else b), @intCast(if (reverse) b else c) };
            cursor.* += 1;
        }
    }.push;
    for (0..joins) |ring| for (0..layers) |layer| for (0..sides) |side| {
        const a = (ring * layers + layer) * sides + side;
        const b = (ring * layers + layer) * sides + (side + 1) % sides;
        const c = (((ring + 1) % rings) * layers + layer) * sides + side;
        const d = (((ring + 1) % rings) * layers + layer) * sides + (side + 1) % sides;
        const forward = vec.sub(station_items[(ring + 1) % rings].point, station_items[ring].point);
        const along = transform.transformVec(forward);
        if (vec.dot(vec.sub(verts[c], verts[a]), along) <= 0) return r.bad(solid.id, .precision_loss);
        emit(tris, &ti, a, b, d, layer != 0);
        emit(tris, &ti, a, d, c, layer != 0);
    };
    if (!closed) for (0..2) |end| {
        const offset = end * (rings - 1) * layers * sides;
        if (inner != null) {
            for (0..sides) |side| {
                const next = (side + 1) % sides;
                emit(tris, &ti, offset + side, offset + sides + side, offset + sides + next, end == 1);
                emit(tris, &ti, offset + side, offset + sides + next, offset + next, end == 1);
            }
        } else for (1..sides - 1) |side| emit(tris, &ti, offset, offset + side, offset + side + 1, end == 0);
    };
    std.debug.assert(ti == tris.len);
    const det = vec.dot(transform.transformVec(.{ 1, 0, 0 }), vec.cross(transform.transformVec(.{ 0, 1, 0 }), transform.transformVec(.{ 0, 0, 1 })));
    for (tris) |*t| {
        if (det < 0) std.mem.swap(u32, &t[1], &t[2]);
        const p0 = verts[t[0]];
        const p1 = verts[t[1]];
        const p2 = verts[t[2]];
        if (unit(vec.cross(vec.sub(p1, p0), vec.sub(p2, p0))) == null) return r.bad(solid.id, .precision_loss);
    }
    return .{ .verts = verts, .tris = tris, .verts_are_welded = true };
}

pub fn transport(x: V, from: V, to: V) ?V {
    const cosine = vec.dot(from, to);
    if (cosine < -0.999999) return null;
    const cross = vec.cross(from, to);
    const rotated = vec.add(x, vec.add(vec.cross(cross, x), vec.scale(vec.cross(cross, vec.cross(cross, x)), 1 / (1 + cosine))));
    return unit(vec.sub(rotated, vec.scale(to, vec.dot(rotated, to))));
}

fn triangle(mesh: *Mesh, cursor: *usize, a: usize, b: usize, c: usize, reverse: bool) void {
    mesh.tris[cursor.*..][0..3].* = .{ @intCast(a), @intCast(if (reverse) c else b), @intCast(if (reverse) b else c) };
    cursor.* += 3;
}

fn pointSegmentDistance(p: V, a: V, b: V) f64 {
    const u = vec.sub(b, a);
    const t = std.math.clamp(vec.dot(vec.sub(p, a), u) / vec.dot(u, u), 0, 1);
    return vec.distance(p, vec.add(a, vec.scale(u, t)));
}

fn checkIntersections(r: *Reader, stations: []const Station, closed: bool, id: u64) Error!void {
    const n = if (closed) stations.len else stations.len - 1;
    if (n * n > 8_000_000) {
        diag.noteDetail(r.issues, .resource_limit, .sweep_intersection_limit, id);
        return error.GeometryTooLarge;
    }
    for (0..n) |i| {
        if (i + 2 >= n) continue;
        const a = stations[i].point;
        const b = stations[(i + 1) % stations.len].point;
        for (i + 2..n) |j| {
            if (closed and i == 0 and j == n - 1) continue;
            const c = stations[j].point;
            const d = stations[(j + 1) % stations.len].point;
            const tolerance = 1e-9;
            var disjoint = false;
            for (0..3) |axis| if (@max(a[axis], b[axis]) + tolerance < @min(c[axis], d[axis]) or @max(c[axis], d[axis]) + tolerance < @min(a[axis], b[axis])) {
                disjoint = true;
            };
            if (disjoint) continue;
            const u = vec.sub(b, a);
            const v = vec.sub(d, c);
            const w = vec.sub(a, c);
            const aa = vec.dot(u, u);
            const bb = vec.dot(u, v);
            const cc = vec.dot(v, v);
            const dd = vec.dot(u, w);
            const ee = vec.dot(v, w);
            const denominator = aa * cc - bb * bb;
            if (denominator > aa * cc * 1e-12) {
                const t = (bb * ee - cc * dd) / denominator;
                const s = (aa * ee - bb * dd) / denominator;
                if (t >= 0 and t <= 1 and s >= 0 and s <= 1 and vec.distance(vec.add(a, vec.scale(u, t)), vec.add(c, vec.scale(v, s))) <= tolerance) return r.bad(id, .self_intersecting_loop);
            }
            if (@min(@min(pointSegmentDistance(a, c, d), pointSegmentDistance(b, c, d)), @min(pointSegmentDistance(c, a, b), pointSegmentDistance(d, a, b))) <= tolerance) return r.bad(id, .self_intersecting_loop);
        }
    }
}

test "swept disk samples the draped tendon and trims in its native knot domain" {
    const src = @import("../testing/step_fixture.zig").document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.5));#2=IFCCARTESIANPOINT((13.,0.,-0.5));#3=IFCCARTESIANPOINT((26.,0.,0.5));",
        "#4=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3),.PARABOLIC_ARC.,.F.,.F.,(3,3),(5.,7.),.UNSPECIFIED.);",
        "#5=IFCSWEPTDISKSOLID(#4,0.041,$,$,$);#6=IFCSWEPTDISKSOLID(#4,0.041,$,6.,7.);#7=IFCSWEPTDISKSOLID(#4,0.041,$,0.,1.);",
    });
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, src, "tendon.ifc");
    defer file.deinit();
    var issues: diag.Issues = .{};
    const quality = quality_mod.Resolved{ .chord_error = 0.0005, .max_angle = 0.35, .max_segments = 4096 };
    for ([_]u64{ 5, 6 }, [_]f64{ 0.13744, 0.06872 }) |id, expected| {
        var result = (try build(&file, a, a, file.byId(id).?, .identity(), quality, true, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
        if (id == 6) try std.testing.expectEqual(V{ 13, 0, 0 }, result.anchor);
        var volume: f64 = 0;
        for (0..result.mesh.nt) |i| {
            var points: [3]V = undefined;
            for (&points, result.mesh.tris[3 * i ..][0..3]) |*p, j| {
                for (0..3) |k| p[k] = result.mesh.verts[3 * j + k];
            }
            volume += vec.dot(points[0], vec.cross(points[1], points[2])) / 6;
        }
        try std.testing.expectApproxEqRel(expected, volume, 0.02);
    }
    var bounded = quality;
    bounded.max_segments = 3;
    try std.testing.expectError(error.GeometryTooLarge, build(&file, a, a, file.byId(5).?, .identity(), bounded, true, &issues));
    try std.testing.expect(try build(&file, a, a, file.byId(7).?, .identity(), quality, true, &issues) == null);
}

/// The volume that a sweep encloses, after checking that each side of a
/// triangle meets exactly one opposite side.
fn closedVolume(alloc: std.mem.Allocator, mesh: Mesh) !f64 {
    const solid: @import("taxonomy.zig").Faceted = .{ .verts = try alloc.alloc(V, mesh.nv), .tris = try alloc.alloc([3]u32, mesh.nt), .verts_are_welded = true };
    for (@constCast(solid.verts), 0..) |*p, i| for (p, mesh.verts[3 * i ..][0..3]) |*x, value| {
        x.* = value;
    };
    for (@constCast(solid.tris), 0..) |*t, i| t.* = mesh.tris[3 * i ..][0..3].*;
    return (try @import("../testing/closed_mesh.zig").measure(alloc, solid)).volume;
}

test "polygonal disk mitres a corner or rounds it with its fillet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pi = std.math.pi;
    const quarter = 2 - pi / 2.0; // what an arc of radius 1 saves at a right angle
    const s2 = @sqrt(@as(f64, 2));
    const bend = [_]V{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 } };
    const Outcome = union(enum) { length: f64, detail: diag.Detail };
    // Pappus: a bar holds its section times the length of its centre line.
    const cases = [_]struct { []const V, []const u8, Outcome }{
        .{ &bend, "$,$,$", .{ .length = 2 } },
        .{ &bend, "$,$,0.", .{ .length = 2 } },
        .{ &bend, "$,$,0.2", .{ .length = 2 - 0.2 * quarter } },
        // A trim counts edges as written: from the middle of one to the
        // middle of the next, over a whole and over half an arc.
        .{ &bend, "0.5,1.5,0.2", .{ .length = 1 - 0.2 * quarter } },
        .{ &bend, "0.,1.,0.2", .{ .length = 1 - 0.1 * quarter } },
        .{ &bend, "0.,2.,0.2", .{ .length = 2 - 0.2 * quarter } },
        // The arc may use up both edges, but not more.
        .{ &bend, "$,$,1.", .{ .length = pi / 2.0 } },
        .{ &bend, "$,$,1.01", .{ .detail = .bend_radius } },
        // A hook: two arcs meet and leave no straight piece between them.
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 0.4, 0 }, .{ 0, 0.4, 0 } }, "$,$,0.2", .{ .length = 1.6 + 0.2 * pi } },
        // Not in one plane, with a turn of 45 degrees and one of 135.
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 1, 0 }, .{ 2 - 1 / s2, 1 - 1 / s2, 1 } }, "$,$,0.05", .{
            .length = 1 + s2 + s2 - 0.1 * (@tan(pi / 8.0) + @tan(3 * pi / 8.0)) + 0.05 * pi,
        } },
        // A straight corner needs no arc, a reversal has none.
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 } }, "$,$,0.2", .{ .length = 2 } },
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0.5, 0, 0 } }, "$,$,0.2", .{ .detail = .invalid_direction } },
        // A closed link has a corner where it begins, too.
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 0 } }, "$,$,0.2", .{ .length = 4 - 0.8 * quarter } },
        // CorrectRadii: a bend is not tighter than the bar is thick, and an
        // equal-radius bend pinches to a singularity; straight bars accept >=.
        .{ &bend, "$,$,0.01", .{ .detail = .bend_radius } },
        .{ &bend, "$,$,0.02", .{ .detail = .bend_radius } },
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, "$,$,0.01", .{ .detail = .bend_radius } },
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, "$,$,0.02", .{ .length = 1 } },
        .{ &bend, "$,$,-0.05", .{ .detail = .invalid_dimension } },
        // Overlapping fillets on the middle leg of a hook.
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 0.3, 0 }, .{ 0, 0.3, 0 } }, "$,$,0.2", .{ .detail = .bend_radius } },
        // Nearly 180-degree hairpin reversal.
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1e-9, 0 } }, "$,$,0.2", .{ .detail = .invalid_direction } },
        // Sub-tolerance collinear segments preserve authored edge parameters
        // instead of merging into the next edge, and collapse cleanly after
        // trimming so interior tiny steps never trigger false self-intersection.
        .{ &.{ .{ 0, 0, 0 }, .{ 1e-12, 0, 0 }, .{ 2, 0, 0 } }, "1.,2.,0.2", .{ .length = 2 } },
        .{ &.{ .{ 0, 0, 0 }, .{ 1e-12, 0, 0 }, .{ 2, 0, 0 } }, "0.,1.,0.2", .{ .length = 1e-12 } },
        .{ &.{ .{ 10, 0, 0 }, .{ 10 + 1e-12, 0, 0 }, .{ 12, 0, 0 } }, "0.,1.,0.2", .{ .detail = .precision_loss } },
        .{ &.{ .{ 0, 0, 0 }, .{ 1e-12, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 1, 0 } }, "1.,3.,0.2", .{ .length = 3 - 0.2 * quarter } },
        .{ &.{ .{ -1, 0, 0 }, .{ 0, 0, 0 }, .{ 1e-12, 0, 0 }, .{ 2, 0, 0 } }, "$,$,0.2", .{ .length = 3 } },
        .{ &.{ .{ -1, 0, 0 }, .{ 0, 0, 0 }, .{ 1e-12, 0, 0 }, .{ 2, 0, 0 } }, "0.5,2.5,0.2", .{ .length = 1.5 } },
        // Rotated equal-radius bend is rejected regardless of axis orientation.
        .{ &.{ .{ 0, 0, 0 }, .{ 1, 6, 0 }, .{ 1, 6, 1 } }, "$,$,0.02", .{ .detail = .bend_radius } },
    };
    const quality = quality_mod.Resolved{ .chord_error = 1e-5, .max_angle = 0.05, .max_segments = 4096 };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var w = @import("../testing/brep_writer.zig").Writer{ .a = a };
        const id = try w.put("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.02,$,{s})", .{ try w.polyline(case[0]), case[1] });
        var file = try w.parse();
        defer file.deinit();
        var issues: diag.Issues = .{};
        const built = try build(&file, a, a, file.byId(id).?, .identity(), quality, false, &issues);
        switch (case[2]) {
            .length => |length| {
                try std.testing.expect(!issues.incomplete());
                const volume = try closedVolume(a, built.?.mesh);
                try std.testing.expectApproxEqRel(pi * 0.02 * 0.02 * length, volume, 2e-3);
            },
            .detail => |detail| {
                try std.testing.expect(built == null);
                try std.testing.expectEqual(detail, issues.cause_details[0]);
            },
        }
    }
    // Rotated equal-radius bend also rejects at coarser quality settings.
    {
        var w = @import("../testing/brep_writer.zig").Writer{ .a = a };
        const id = try w.put("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.02,$,$,$,0.02)", .{try w.polyline(&.{ .{ 0, 0, 0 }, .{ 1, 6, 0 }, .{ 1, 6, 1 } })});
        var file = try w.parse();
        defer file.deinit();
        var issues: diag.Issues = .{};
        const coarse = quality_mod.Resolved{ .chord_error = 0.001, .max_angle = 0.35, .max_segments = 4096 };
        const built = try build(&file, a, a, file.byId(id).?, .identity(), coarse, false, &issues);
        try std.testing.expect(built == null);
        try std.testing.expectEqual(diag.Detail.bend_radius, issues.cause_details[0]);
    }
    // Sub-tolerance collinear prefix preserves exact X bounds when trimmed to [1,2] and [0,1].
    {
        var w = @import("../testing/brep_writer.zig").Writer{ .a = a };
        const poly = try w.polyline(&.{ .{ 0, 0, 0 }, .{ 1e-12, 0, 0 }, .{ 2, 0, 0 } });
        const seg1 = try w.put("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.02,$,1.,2.,0.2)", .{poly});
        const seg0 = try w.put("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.02,$,0.,1.,0.2)", .{poly});
        var file = try w.parse();
        defer file.deinit();
        var issues: diag.Issues = .{};
        const built1 = (try build(&file, a, a, file.byId(seg1).?, .identity(), quality, false, &issues)).?;
        var min_x1: f32 = std.math.inf(f32);
        var max_x1: f32 = -std.math.inf(f32);
        for (0..built1.mesh.nv) |vi| {
            const x = built1.mesh.verts[vi * 3];
            min_x1 = @min(min_x1, x);
            max_x1 = @max(max_x1, x);
        }
        try std.testing.expect(min_x1 <= 1e-6 and max_x1 >= 1.999);
        const built0 = (try build(&file, a, a, file.byId(seg0).?, .identity(), quality, false, &issues)).?;
        var max_x0: f32 = -std.math.inf(f32);
        for (0..built0.mesh.nv) |vi| max_x0 = @max(max_x0, built0.mesh.verts[vi * 3]);
        try std.testing.expect(max_x0 <= 1e-6);
    }
    // Station compaction preserves trimmed endpoints under declared precision,
    // keeps non-collinear tiny end bends failing with precision_loss, and
    // avoids false self_intersecting_loop even for smaller disk radii.
    {
        const Model = @import("boolean_model.zig").Model;
        var model = try Model.init(a);
        defer model.text.deinit();
        _ = try model.add("IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#3,$)", .{});
        const rail = try model.polyline(&.{
            try model.point(.{ -1, 0, 0 }),
            try model.point(.{ 0, 0, 0 }),
            try model.point(.{ 1, 0, 0 }),
        });
        const id = try model.add("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.02,$,0.999985,1.000009,0.2)", .{rail});
        var file = try model.parse();
        defer file.deinit();
        var issues: diag.Issues = .{};
        const built = (try build(&file, a, a, file.byId(id).?, .identity(), quality, false, &issues)).?;
        try std.testing.expect(!issues.incomplete());
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        for (0..built.mesh.nv) |vi| {
            const x = built.mesh.verts[vi * 3];
            min_x = @min(min_x, x);
            max_x = @max(max_x, x);
        }
        try std.testing.expectApproxEqAbs(@as(f64, 2.4e-5), @as(f64, max_x) - @as(f64, min_x), 1e-7);
    }
    {
        var w = @import("../testing/brep_writer.zig").Writer{ .a = a };
        const id = try w.put("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.02,$,$,$,$)", .{try w.polyline(&.{ .{ -1, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 1e-12, 0 } })});
        var file = try w.parse();
        defer file.deinit();
        var issues: diag.Issues = .{};
        const built = try build(&file, a, a, file.byId(id).?, .identity(), quality, false, &issues);
        try std.testing.expect(built == null);
        try std.testing.expectEqual(diag.Detail.precision_loss, issues.cause_details[0]);
    }
    {
        var w = @import("../testing/brep_writer.zig").Writer{ .a = a };
        const id = try w.put("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.005,$,$,$,0.2)", .{try w.polyline(&.{ .{ -1, 0, 0 }, .{ 0, 0, 0 }, .{ 7.5e-10, 0, 0 }, .{ 2, 0, 0 } })});
        var file = try w.parse();
        defer file.deinit();
        var issues: diag.Issues = .{};
        const built = (try build(&file, a, a, file.byId(id).?, .identity(), quality, false, &issues)).?;
        try std.testing.expect(!issues.incomplete());
        const volume = try closedVolume(a, built.mesh);
        try std.testing.expectApproxEqRel(pi * 0.005 * 0.005 * 3.0, volume, 2e-3);
    }
    // Plain IfcIndexedPolyCurve (omitted Segments) also rounds corners with FilletRadius.
    {
        var w = @import("../testing/brep_writer.zig").Writer{ .a = a };
        const pts = try w.put("IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(1.,1.,0.)))", .{});
        const rail = try w.put("IFCINDEXEDPOLYCURVE(#{d},$,.F.)", .{pts});
        const id = try w.put("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.02,$,0.5,1.5,0.2)", .{rail});
        var file = try w.parse();
        defer file.deinit();
        var issues: diag.Issues = .{};
        const built = try build(&file, a, a, file.byId(id).?, .identity(), quality, false, &issues);
        try std.testing.expect(!issues.incomplete());
        const volume = try closedVolume(a, built.?.mesh);
        try std.testing.expectApproxEqRel(pi * 0.02 * 0.02 * (1 - 0.2 * quarter), volume, 2e-3);
    }
}

test "swept disk distinguishes an open rail from a closed one across project units" {
    const Model = @import("boolean_model.zig").Model;
    const a = std.testing.allocator;
    for ([_]f64{ 1000, 1, 0.001 }) |scale| {
        var model = try Model.init(a);
        defer model.text.deinit();
        _ = try model.add("IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{d:.15},#3,$)", .{scale * 1e-9});
        const prefix: []const u8 = if (scale > 1) ".MILLI." else if (scale < 1) ".KILO." else "$";
        const length = try model.add("IFCSIUNIT(*,.LENGTHUNIT.,{s},.METRE.)", .{prefix});
        const units = try model.add("IFCUNITASSIGNMENT((#{d}))", .{length});
        _ = try model.add("IFCPROJECT('project',$,$,$,$,$,$,(#100),#{d})", .{units});
        for ([_]f64{ 5e-10, 5e-5 }) |gap| {
            const rail = try model.polyline(&.{ 2, try model.point(.{ scale, 0, 0 }), try model.point(.{ scale, scale, 0 }), try model.point(.{ 0, scale, 0 }), try model.point(.{ 0, gap * scale, 0 }) });
            const id = try model.add("IFCSWEPTDISKSOLID(#{d},{d:.15},$,$,$)", .{ rail, scale * 1e-5 });
            var file = try model.parse();
            defer file.deinit();
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            const result = (try build(&file, scratch, scratch, file.byId(id).?, .identity(), null, true, null)) orelse return error.TestUnexpectedResult;
            // Two end caps add two (sides - 2) triangle fans in place of a strip.
            try std.testing.expectEqual(if (gap < 1e-9) 2 * result.mesh.nv else 2 * result.mesh.nv - 4, result.mesh.nt);
        }
    }
}

test "a composite disk rail accepts only gaps within source precision" {
    inline for (.{ "13.000005", "13.001" }, 0..) |z, i| {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((1.,2.,3.));#2=IFCCARTESIANPOINT((1.,2.,13.));",
            "#3=IFCAXIS2PLACEMENT3D(#1,$,$);#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#3,$);",
            "#5=IFCCARTESIANPOINT((0.,0.));#6=IFCAXIS2PLACEMENT2D(#5,$);#7=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Plan',2,1.E-9,#6,$);",
            "#10=IFCCOMPOSITECURVE((#11,#12),.F.);#11=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#13);",
            "#12=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#14);#13=IFCPOLYLINE((#1,#2));",
            "#14=IFCPOLYLINE((#15,#16));#15=IFCCARTESIANPOINT((1.,2.," ++ z ++ "));#16=IFCCARTESIANPOINT((1.,2.,23.));",
            "#17=IFCSWEPTDISKSOLID(#10,2.,$,$,$);",
        });
        var file = try @import("../parser/parser.zig").parseBytes(std.testing.allocator, src, "rail-gap.ifc");
        defer file.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var issues: diag.Issues = .{};
        const result = try build(&file, arena.allocator(), arena.allocator(), file.byId(17).?, .identity(), null, false, &issues);
        try std.testing.expectEqual(i == 0, result != null);
        if (i != 0) try std.testing.expectEqual(.disconnected_directrix, issues.cause_details[0]);
    }
}

test "composite B-spline rail uses analytic knot domain, exact join tangents, quality cap and polygonal guard" {
    const a = std.testing.allocator;
    // 1) Non-uniformly spaced collinear quadratic [0, 1, 10] on [0, 1] evaluates analytically at trim u = 0.25 -> x = 1.0 (not linear chord 1.5/2.5), both forward and reversed.
    inline for (.{
        .{ ".T.", "0.,0.25", @as(f32, 0.0), @as(f32, 1.0) },
        .{ ".F.", "0.,0.75", @as(f32, 1.0), @as(f32, 10.0) },
    }) |case| {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((1.,0.,0.));#3=IFCCARTESIANPOINT((10.,0.,0.));",
            "#4=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.);",
            "#5=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.," ++ case[0] ++ ",#4);#6=IFCCOMPOSITECURVE((#5),.F.);#7=IFCSWEPTDISKSOLID(#6,0.02,$," ++ case[1] ++ ");",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-trim.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        var result = (try build(&file, a, a, file.byId(7).?, .identity(), null, false, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        for (0..result.mesh.nv) |i| {
            min_x = @min(min_x, result.mesh.verts[i * 3]);
            max_x = @max(max_x, result.mesh.verts[i * 3]);
        }
        try std.testing.expectApproxEqAbs(case[2], min_x, 0.05);
        try std.testing.expectApproxEqAbs(case[3], max_x, 0.05);
    }
    // 2) Tangent-continuous CONTSAMEGRADIENT line -> quadratic B-spline succeeds, and rail subdivision honors max_segments independently of disk cross-section (5 sides <= cap 6).
    {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((-2.,0.,0.));#2=IFCCARTESIANPOINT((0.,0.,0.));",
            "#3=IFCCARTESIANPOINT((10.,0.,0.));#4=IFCCARTESIANPOINT((10.,10.,0.));",
            "#5=IFCPOLYLINE((#1,#2));#6=IFCCOMPOSITECURVESEGMENT(.CONTSAMEGRADIENT.,.T.,#5);",
            "#7=IFCBSPLINECURVEWITHKNOTS(2,(#2,#3,#4),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.);",
            "#8=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#7);#9=IFCCOMPOSITECURVE((#6,#8),.F.);",
            "#10=IFCSWEPTDISKSOLID(#9,0.005,$,$,$);",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-tangent.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        // Cross-section at radius 0.005 with chord_error=0.01, max_angle=1.5 needs only 5 sides (<= 6),
        // while the 10 m curved B-spline rail needs > 6 segments.
        const loose = quality_mod.Resolved{ .chord_error = 0.01, .max_angle = 1.5, .max_segments = 64 };
        var result = (try build(&file, a, a, file.byId(10).?, .identity(), loose, false, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
        const tight = quality_mod.Resolved{ .chord_error = 0.01, .max_angle = 1.5, .max_segments = 6 };
        try std.testing.expectError(error.GeometryTooLarge, build(&file, a, a, file.byId(10).?, .identity(), tight, false, &issues));
    }
    // 3) Reversed B-spline segment (SameSense = .F.) preserves CONTSAMEGRADIENT join tangent.
    {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((1.,1.,0.));#2=IFCCARTESIANPOINT((1.,0.,0.));#3=IFCCARTESIANPOINT((0.,0.,0.));",
            "#4=IFCCARTESIANPOINT((-2.,0.,0.));#5=IFCPOLYLINE((#4,#3));",
            "#6=IFCCOMPOSITECURVESEGMENT(.CONTSAMEGRADIENT.,.T.,#5);",
            "#7=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.);",
            "#8=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.F.,#7);#9=IFCCOMPOSITECURVE((#6,#8),.F.);",
            "#10=IFCSWEPTDISKSOLID(#9,0.02,$,$,$);",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-reversed.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        var result = (try build(&file, a, a, file.byId(10).?, .identity(), null, false, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
    }
    // 4) IfcSweptDiskSolidPolygonal rejects a B-spline directrix (DirectrixIsPolyline).
    {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((1.,0.,0.));#3=IFCCARTESIANPOINT((2.,0.,0.));",
            "#4=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.);",
            "#5=IFCSWEPTDISKSOLIDPOLYGONAL(#4,0.02,$,$,$,$);",
        });
        var file = try parser.parseBytes(a, src, "polygonal-spline-rejected.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        try std.testing.expect(try build(&file, a, a, file.byId(5).?, .identity(), null, false, &issues) == null);
        try std.testing.expectEqual(.invalid_attribute, issues.cause_details[0]);
    }
    // 5) Extreme knot-scale cancellation [-1, 0, 1e-17]: untrimmed composite spline (forward & reversed) preserves exact endpoint x=10,
    //    and gradient-continuity join with a zero tangent at u=0 does not panic or mis-evaluate the endpoint tangent.
    inline for (.{ ".T.", ".F." }) |sense| {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((1.,0.,0.));#3=IFCCARTESIANPOINT((2.,0.,0.));",
            "#4=IFCCARTESIANPOINT((6.,0.,0.));#5=IFCCARTESIANPOINT((10.,0.,0.));",
            "#6=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3,#4,#5),.UNSPECIFIED.,.F.,.F.,(3,2,3),(-1.,0.,1.E-17),.UNSPECIFIED.);",
            "#7=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.," ++ sense ++ ",#6);#8=IFCCOMPOSITECURVE((#7),.F.);",
            "#9=IFCSWEPTDISKSOLID(#8,0.02,$,$,$);",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-cancel.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        var result = (try build(&file, a, a, file.byId(9).?, .identity(), null, false, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
        var max_x: f32 = -std.math.inf(f32);
        for (0..result.mesh.nv) |i| max_x = @max(max_x, result.mesh.verts[i * 3]);
        try std.testing.expectApproxEqAbs(@as(f32, 10.0), max_x, 0.05);
    }
    {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((1.,0.,0.));#3=IFCCARTESIANPOINT((2.,0.,0.));",
            "#4=IFCCARTESIANPOINT((2.,0.,0.));#5=IFCCARTESIANPOINT((10.,0.,0.));#6=IFCCARTESIANPOINT((12.,0.,0.));",
            "#7=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3,#4,#5),.UNSPECIFIED.,.F.,.F.,(3,2,3),(-1.,0.,1.E-17),.UNSPECIFIED.);",
            "#8=IFCCOMPOSITECURVESEGMENT(.CONTSAMEGRADIENT.,.T.,#7);",
            "#9=IFCPOLYLINE((#5,#6));#10=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#9);",
            "#11=IFCCOMPOSITECURVE((#8,#10),.F.);#12=IFCSWEPTDISKSOLID(#11,0.02,$,$,$);",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-cancel-tangent.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        // Exact endpoint tangent at u=1e-17 passes CONTSAMEGRADIENT without panicking;
        // the degenerate zero tangent at interior knot u=0 is rejected cleanly during subdivision.
        try std.testing.expect(try build(&file, a, a, file.byId(12).?, .identity(), null, false, &issues) == null);
        try std.testing.expect(issues.has(.invalid_geometry));
    }
    // 6) Tiny-domain spline [0, 1e-17] following a unit-domain line:
    //    untrimmed ($,$), open-ended (1.,$), and explicit trim (1.,1.5) with a trailing unit line all include the spline accurately.
    inline for (.{
        .{ "$,$", @as(f32, 0.0), @as(f32, 10.0), false },
        .{ "1.,$", @as(f32, 2.0), @as(f32, 10.0), false },
        .{ "1.,1.5", @as(f32, 2.0), @as(f32, 11.0), true },
    }) |case| {
        const tail = if (case[3])
            "#11=IFCCARTESIANPOINT((12.,0.,0.));#12=IFCPOLYLINE((#4,#11));#13=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#12);"
        else
            "";
        const segs = if (case[3]) "(#6,#8,#13)" else "(#6,#8)";
        const mid_trans = if (case[3]) ".CONTINUOUS." else ".DISCONTINUOUS.";
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((2.,0.,0.));",
            "#3=IFCCARTESIANPOINT((6.,0.,0.));#4=IFCCARTESIANPOINT((10.,0.,0.));",
            "#5=IFCPOLYLINE((#1,#2));#6=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#5);",
            "#7=IFCBSPLINECURVEWITHKNOTS(2,(#2,#3,#4),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.E-17),.UNSPECIFIED.);",
            "#8=IFCCOMPOSITECURVESEGMENT(" ++ mid_trans ++ ",.T.,#7);" ++ tail ++ "#9=IFCCOMPOSITECURVE(" ++ segs ++ ",.F.);",
            "#10=IFCSWEPTDISKSOLID(#9,0.02,$," ++ case[0] ++ ");",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-tiny-domain.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        var result = (try build(&file, a, a, file.byId(10).?, .identity(), null, false, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        for (0..result.mesh.nv) |i| {
            min_x = @min(min_x, result.mesh.verts[i * 3]);
            max_x = @max(max_x, result.mesh.verts[i * 3]);
        }
        try std.testing.expectApproxEqAbs(case[1], min_x, 0.05);
        try std.testing.expectApproxEqAbs(case[2], max_x, 0.05);
    }
    // 7) Ordinary decimal trim boundaries (e.g. 1.0 + 0.1 vs 1.1, 1.0 + 0.2 vs 1.2) snap f64 representation residuals
    //    instead of creating zero-length slivers on adjacent segments.
    inline for (.{
        .{ "0.1", "1.,1.1", @as(f32, 2.0), @as(f32, 10.0) },
        .{ "0.2", "1.,1.2", @as(f32, 2.0), @as(f32, 10.0) },
        .{ "0.2", "1.2,1.5", @as(f32, 10.0), @as(f32, 10.6) },
    }) |case| {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((2.,0.,0.));",
            "#3=IFCCARTESIANPOINT((6.,0.,0.));#4=IFCCARTESIANPOINT((10.,0.,0.));#11=IFCCARTESIANPOINT((12.,0.,0.));",
            "#5=IFCPOLYLINE((#1,#2));#6=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#5);",
            "#7=IFCBSPLINECURVEWITHKNOTS(2,(#2,#3,#4),.UNSPECIFIED.,.F.,.F.,(3,3),(0.," ++ case[0] ++ "),.UNSPECIFIED.);",
            "#8=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#7);",
            "#12=IFCPOLYLINE((#4,#11));#13=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#12);",
            "#9=IFCCOMPOSITECURVE((#6,#8,#13),.F.);",
            "#10=IFCSWEPTDISKSOLID(#9,0.02,$," ++ case[1] ++ ");",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-decimal-trim.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        var result = (try build(&file, a, a, file.byId(10).?, .identity(), null, false, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        for (0..result.mesh.nv) |i| {
            min_x = @min(min_x, result.mesh.verts[i * 3]);
            max_x = @max(max_x, result.mesh.verts[i * 3]);
        }
        try std.testing.expectApproxEqAbs(case[2], min_x, 0.05);
        try std.testing.expectApproxEqAbs(case[3], max_x, 0.05);
    }
    // 8) Representable interior trims on small-domain splines ([0, 4e-15] spanning 8 units) are preserved without an absolute floor.
    inline for (.{
        .{ "1.E-15,1.5E-15", @as(f32, 2.0), @as(f32, 3.0) },
        .{ "5.E-16,3.5E-15", @as(f32, 1.0), @as(f32, 7.0) },
    }) |case| {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((4.,0.,0.));#3=IFCCARTESIANPOINT((8.,0.,0.));",
            "#4=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#3),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,4.E-15),.UNSPECIFIED.);",
            "#5=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#4);#6=IFCCOMPOSITECURVE((#5),.F.);",
            "#7=IFCSWEPTDISKSOLID(#6,0.02,$," ++ case[0] ++ ");",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-small-interior.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        var result = (try build(&file, a, a, file.byId(7).?, .identity(), null, false, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        for (0..result.mesh.nv) |i| {
            min_x = @min(min_x, result.mesh.verts[i * 3]);
            max_x = @max(max_x, result.mesh.verts[i * 3]);
        }
        try std.testing.expectApproxEqAbs(case[1], min_x, 0.05);
        try std.testing.expectApproxEqAbs(case[2], max_x, 0.05);
    }
    // 9) Representable interior trims 1 ULP from a rounded boundary (line(1) + spline([0, 5.6e-16]) spanning x=2..10) are not snapped.
    inline for (.{
        .{ "1.,1.0000000000000004", @as(f32, 2.0), @as(f32, 8.34413) },
        .{ "1.0000000000000004,$", @as(f32, 8.34413), @as(f32, 10.0) },
    }) |case| {
        const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
            "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((2.,0.,0.));",
            "#3=IFCCARTESIANPOINT((6.,0.,0.));#4=IFCCARTESIANPOINT((10.,0.,0.));",
            "#5=IFCPOLYLINE((#1,#2));#6=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#5);",
            "#7=IFCBSPLINECURVEWITHKNOTS(2,(#2,#3,#4),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,5.6E-16),.UNSPECIFIED.);",
            "#8=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#7);#9=IFCCOMPOSITECURVE((#6,#8),.F.);",
            "#10=IFCSWEPTDISKSOLID(#9,0.02,$," ++ case[0] ++ ");",
        });
        var file = try parser.parseBytes(a, src, "composite-spline-1ulp-interior.ifc");
        defer file.deinit();
        var issues: diag.Issues = .{};
        var result = (try build(&file, a, a, file.byId(10).?, .identity(), null, false, &issues)).?;
        defer result.mesh.deinit();
        try std.testing.expect(!issues.incomplete());
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        for (0..result.mesh.nv) |i| {
            min_x = @min(min_x, result.mesh.verts[i * 3]);
            max_x = @max(max_x, result.mesh.verts[i * 3]);
        }
        try std.testing.expectApproxEqAbs(case[1], min_x, 0.05);
        try std.testing.expectApproxEqAbs(case[2], max_x, 0.05);
    }
}

test "swept_disk: 1.4 km thin cable builds cleanly under both legacy and adaptive quality (#277)" {
    const a = std.testing.allocator;
    const factors = [_]struct { factor: f64, radius: f64 }{
        .{ .factor = 1.0, .radius = 0.006 },
        .{ .factor = 1.000000364, .radius = 0.006 },
        .{ .factor = 0.5, .radius = 0.006 },
        .{ .factor = 1.0, .radius = 0.005 },
        .{ .factor = 1.0, .radius = 0.008 },
    };
    const pts = [_][3]f64{
        .{ 0, 0, 0 },
        .{ 0, 0, -0.530865 },
        .{ 0.45, 0, -0.532114 },
        .{ 402, 21.06, 0.333613 },
        .{ 1374.4, 314.06, -0.0379 },
        .{ 1374.4, 314.06, 1.274291 },
    };
    for (factors) |case| {
        var buf: std.Io.Writer.Allocating = .init(a);
        defer buf.deinit();
        const w = &buf.writer;
        try w.writeAll("ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4X3_ADD2'));ENDSEC;DATA;\n");
        try w.writeAll("#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#2=IFCUNITASSIGNMENT((#1));#3=IFCPROJECT('P',$,$,$,$,$,$,$,#2);\n#4=IFCCARTESIANPOINTLIST3D((");
        for (pts, 0..) |p, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("({d:.12},{d:.12},{d:.12})", .{ p[0] * case.factor, p[1] * case.factor, p[2] });
        }
        try w.print("),$);\n#5=IFCINDEXEDPOLYCURVE(#4,$,.F.);\n#6=IFCSWEPTDISKSOLID(#5,{d:.6},$,$,$);\nENDSEC;END-ISO-10303-21;\n", .{case.radius});
        var file = try parser.parseBytes(a, buf.written(), "cable277.ifc");
        defer file.deinit();
        const adaptive = try quality_mod.Resolved.init(&file, .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35, .max_segments = 4096 });
        for ([_]?quality_mod.Resolved{ null, adaptive }) |q| {
            var issues: diag.Issues = .{};
            var built = (try build(&file, a, a, file.byId(6).?, .identity(), q, true, &issues)) orelse return error.TestUnexpectedResult;
            defer built.mesh.deinit();
            try std.testing.expect(!issues.incomplete());
            try built.mesh.validateForExport();
        }
    }
}
