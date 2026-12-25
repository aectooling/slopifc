//! A profile swept along a directrix with its x axis held to a reference:
//! IfcFixedReferenceSweptAreaSolid projects one fixed direction onto every
//! section plane, IfcSurfaceCurveSweptAreaSolid uses the normal of the surface
//! that the directrix lies on. The two differ only in that direction, so they
//! share the reader, the parameter trims, the frames and the loft.
//!
//! The section's z axis is the directrix tangent. Neighbouring segments that
//! meet at a corner are mitred on their bisector plane. A closed directrix
//! gives a closed ring of sections and no caps.
const std = @import("std");
const entity = @import("../parser/entity_instance.zig");
const Entity = entity.EntityInstance;
const File = @import("../parser/ifc_file.zig").IfcFile;
const mapping = @import("mapping.zig");
const curves = @import("../analytic/curves.zig");
const types = @import("../analytic/types.zig");
const nurbs = @import("nurbs.zig");
const pure_mesh = @import("pure_mesh.zig");
const spatial_holes = @import("spatial_holes.zig");
const wall_check = @import("wall_check.zig");
const Spline = @import("trimmed_surface.zig").Spline;
const tax = @import("taxonomy.zig");
const units = @import("../units.zig");
const Work = @import("work.zig").Work;
const vec = @import("vec.zig");
const Quality = @import("curve_quality.zig").Resolved;
const A = std.mem.Allocator;
const P = vec.Vec2;
const V = vec.Vec3;
const Error = mapping.Error;
const invalid = error.MalformedGeometry;
const unsupported = error.UnsupportedEntity;
const max_stations = 16384;
const max_vertices = 1 << 20;
const max_section = 4096;

/// Work limits stay work limits. Any other failure is malformed input.
fn failure(err: anyerror) Error {
    @import("errors.zig").propagateResource(err) catch |resource| return resource;
    return invalid;
}

pub fn supports(item: Entity) bool {
    return item.isType("IFCFIXEDREFERENCESWEPTAREASOLID") or item.isType("IFCSURFACECURVESWEPTAREASOLID") or item.isType("IFCDIRECTRIXDERIVEDREFERENCESWEPTAREASOLID");
}

const Sample = struct { point: V, tangent: V };

/// One smooth stretch of a curve over a unit interval of t.
const Piece = struct {
    /// A spline piece lies within one knot span.
    shape: union(enum) { line: [2]V, conic: types.Segment, spline: struct { curve: nurbs.Curve, span: usize } },
    from: f64 = 0,
    to: f64 = 1,
    /// Length of the piece in the directrix parameter.
    span: f64,

    fn at(self: Piece, t: f64) Sample {
        const u = self.from + (self.to - self.from) * t;
        const sample: Sample = switch (self.shape) {
            .line => |ends| .{ .point = vec.add(ends[0], vec.scale(vec.sub(ends[1], ends[0]), u)), .tangent = vec.sub(ends[1], ends[0]) },
            .conic => |s| conic: {
                const angle = s.start + s.sweep * u;
                const x = vec.scale(s.x_axis.?, s.radius.?);
                const y = vec.scale(vec.cross(s.normal.?, s.x_axis.?), s.radius_y orelse s.radius.?);
                break :conic .{
                    .point = vec.add(s.centre.?, vec.add(vec.scale(x, @cos(angle)), vec.scale(y, @sin(angle)))),
                    .tangent = vec.scale(vec.sub(vec.scale(y, @cos(angle)), vec.scale(x, @sin(angle))), s.sweep),
                };
            },
            .spline => |spline| spline: {
                const s = spline.curve.on(spline.span, u);
                break :spline .{ .point = s.point, .tangent = s.tangent };
            },
        };
        return .{ .point = sample.point, .tangent = vec.scale(sample.tangent, self.to - self.from) };
    }

    fn cut(self: Piece, lo: f64, hi: f64) Piece {
        const width = self.to - self.from;
        return .{ .shape = self.shape, .from = self.from + width * lo, .to = self.from + width * hi, .span = self.span * (hi - lo) };
    }

    // Gauss-Legendre on enough panels for one knot span or a full ellipse.
    fn length(self: Piece, work: *Work, hi: f64) Error!f64 {
        if (self.shape == .line) return vec.length(self.at(0).tangent) * hi;
        try work.spend(16 * 5 * 32);
        const nodes = [_][2]f64{ .{ 0, 128.0 / 225.0 }, .{ 0.5384693101056831, 0.47862867049936647 }, .{ 0.906179845938664, 0.23692688505618908 } };
        const half = hi / 32;
        var sum: f64 = 0;
        for (0..16) |i| {
            const middle = half * @as(f64, @floatFromInt(2 * i + 1));
            for (nodes) |node| {
                const offset = node[0] * half;
                sum += node[1] * half * vec.length(self.at(middle + offset).tangent);
                if (offset > 0) sum += node[1] * half * vec.length(self.at(middle - offset).tangent);
            }
        }
        return sum;
    }

    fn atLength(self: Piece, work: *Work, target: f64) Error!f64 {
        var lo: f64 = 0;
        var hi: f64 = 1;
        for (0..60) |_| {
            const mid = (lo + hi) / 2;
            if (try self.length(work, mid) < target) lo = mid else hi = mid;
        }
        return (lo + hi) / 2;
    }
};

const Path = struct {
    file: *const File,
    a: A,
    work: *Work,
    pieces: std.ArrayListUnmanaged(Piece) = .empty,
    /// Parameter of the start of the curve. Only a bare spline is not zero.
    origin: f64 = 0,

    fn read(file: *const File, a: A, work: *Work, curve: Entity) Error!Path {
        var self = Path{ .file = file, .a = a, .work = work };
        try self.append(curve, 0);
        return self;
    }

    fn append(self: *Path, e: Entity, depth: usize) Error!void {
        if (depth == 16) return invalid;
        const start = self.pieces.items.len;
        if (e.isType("IFCSURFACECURVE") or e.isType("IFCINTERSECTIONCURVE") or e.isType("IFCSEAMCURVE")) {
            try self.append(self.file.refAt(e, 0) orelse return invalid, depth + 1);
        } else if (e.isType("IFCBSPLINECURVEWITHKNOTS") or e.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
            const curve = try nurbs.Curve.read(self.file, self.a, e);
            if (depth == 0) self.origin = curve.basis.domain()[0];
            // The tangent may only break at a knot, so keep the spans apart.
            var spans = curve.basis.spans();
            while (spans.next()) |span| {
                const index = curve.basis.find((span[0] + span[1]) / 2);
                try self.add(.{ .shape = .{ .spline = .{ .curve = curve, .span = index } }, .from = span[0], .to = span[1], .span = span[1] - span[0] });
            }
        } else if (e.isType("IFCCOMPOSITECURVE")) {
            for (e.listAt(0) orelse return invalid) |ref| {
                const segment = self.file.byId(ref.value.asRef() orelse return invalid) orelse return invalid;
                if (!segment.isType("IFCCOMPOSITECURVESEGMENT")) return unsupported;
                const first = self.pieces.items.len;
                try self.append(self.file.refAt(segment, 2) orelse return invalid, depth + 1);
                if (curves.boolean(segment, 1) catch return invalid) continue;
                const reversed = self.pieces.items[first..];
                std.mem.reverse(Piece, reversed);
                for (reversed) |*piece| std.mem.swap(f64, &piece.from, &piece.to);
            }
        } else {
            const angle = units.resolvePlaneAngle(self.file).factor() orelse return invalid;
            var reader = curves.Reader{ .file = self.file, .a = self.a, .angle_scale = angle, .indexed_angle = angle, .pieces = max_stations - self.pieces.items.len };
            const curve = reader.read(e) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooLarge => error.GeometryTooLarge,
                error.Unsupported => unsupported,
                else => invalid,
            };
            if (curve.parameter_spans.len != curve.segments.len) return unsupported;
            for (curve.segments, curve.parameter_spans) |segment, span| switch (segment.type) {
                .line => try self.add(.{ .shape = .{ .line = .{ segment.a.?, segment.b.? } }, .span = span }),
                .polyline => for (segment.points[0 .. segment.points.len - 1], segment.points[1..]) |p, q| {
                    try self.add(.{ .shape = .{ .line = .{ p, q } }, .span = 1 });
                },
                else => try self.add(.{ .shape = .{ .conic = segment }, .span = span }),
            };
        }
        if (self.pieces.items.len == start) return invalid;
    }

    fn add(self: *Path, piece: Piece) Error!void {
        if (self.pieces.items.len == max_stations) return error.GeometryTooLarge;
        if (!(piece.span > 0 and std.math.isFinite(piece.span))) return invalid;
        try self.pieces.append(self.a, piece);
    }

    /// A trim value is a parameter of the directrix, or in IFC4X3 a length
    /// along it. Returns the piece index plus the position within that piece.
    fn locate(self: Path, value: entity.ArgumentValue) Error!f64 {
        var plain = value;
        var measured = false;
        if (value == .typed_wrapper) {
            const wrapper = value.typed_wrapper;
            // The two alternatives of IfcCurveMeasureSelect.
            measured = std.ascii.eqlIgnoreCase(wrapper.name, "IFCLENGTHMEASURE");
            if (wrapper.inner.len != 1 or (!measured and !std.ascii.eqlIgnoreCase(wrapper.name, "IFCPARAMETERVALUE"))) return invalid;
            plain = wrapper.inner[0].value;
        }
        var rest = plain.asReal() orelse return invalid;
        if (!measured) rest -= self.origin;
        var total: f64 = 0;
        for (self.pieces.items) |piece| total += if (measured) try piece.length(self.work, 1) else piece.span;
        // Exporters add the spans up in their own order. Allow for rounding.
        const slack = 1e-9 * @max(1, total);
        if (!(rest >= -slack and rest <= total + slack)) return invalid;
        for (self.pieces.items, 0..) |piece, i| {
            const size = if (measured) try piece.length(self.work, 1) else piece.span;
            if (rest < size) return @as(f64, @floatFromInt(i)) + if (measured) try piece.atLength(self.work, rest) else @max(0, rest / size);
            rest -= size;
        }
        return @floatFromInt(self.pieces.items.len);
    }

    fn trim(self: *Path, range: [2]f64) Error!void {
        if (!(range[1] > range[0])) return invalid;
        var kept: std.ArrayListUnmanaged(Piece) = .empty;
        for (self.pieces.items, 0..) |piece, i| {
            const base: f64 = @floatFromInt(i);
            const lo = std.math.clamp(range[0] - base, 0, 1);
            const hi = std.math.clamp(range[1] - base, 0, 1);
            // A trim that lands on a joint leaves no usable stub behind it.
            if (hi - lo > 1e-9) try kept.append(self.a, piece.cut(lo, hi));
        }
        if (kept.items.len == 0) return invalid;
        self.pieces = kept;
    }
};

/// The direction that the section's x axis follows, how far the directrix
/// point that it belongs to lies from the reference surface, and where on that
/// surface it is.
const Direction = struct { along: V, off: f64, place: Place = .{} };

/// Surface parameters, with the model length of one unit of each. A surface
/// without edges between its parts leaves them at zero.
const Place = struct { uv: P = .{ 0, 0 }, unit: P = .{ 0, 0 } };

const Reference = union(enum) {
    fixed: V,
    plane: struct { origin: V, normal: V },
    cylinder: struct { origin: V, axis: V, radius: f64 },
    extrusion: struct { path: Path, closed: bool, direction: V, frame: mapping.Mat4, inverse: mapping.Mat4 },
    spline: Spline,

    fn read(file: *const File, a: A, work: *Work, item: Entity) Error!Reference {
        if (item.isType("IFCFIXEDREFERENCESWEPTAREASOLID"))
            return .{ .fixed = mapping.strictPlacementDirection(file, item, 5, 3, @splat(0)) orelse return invalid };
        var surface = file.refAt(item, 5) orelse return invalid;
        if (surface.isType("IFCCURVEBOUNDEDPLANE") or surface.isType("IFCRECTANGULARTRIMMEDSURFACE"))
            surface = file.refAt(surface, 0) orelse return invalid;
        if (surface.isType("IFCPLANE")) {
            const frame = try placement(file, surface, 0);
            return .{ .plane = .{ .origin = frame.transformPoint(@splat(0)), .normal = frame.transformVec(.{ 0, 0, 1 }) } };
        }
        if (surface.isType("IFCCYLINDRICALSURFACE")) {
            const frame = try placement(file, surface, 0);
            const radius = (surface.valueAt(1) orelse return invalid).asReal() orelse return invalid;
            if (!(radius > 0 and std.math.isFinite(radius))) return invalid;
            return .{ .cylinder = .{ .origin = frame.transformPoint(@splat(0)), .axis = frame.transformVec(.{ 0, 0, 1 }), .radius = radius } };
        }
        if (surface.isType("IFCSURFACEOFLINEAREXTRUSION")) {
            const profile = file.refAt(surface, 0) orelse return invalid;
            if (!profile.isType("IFCARBITRARYOPENPROFILEDEF") and !profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) return unsupported;
            const depth = (surface.valueAt(3) orelse return invalid).asReal() orelse return invalid;
            if (!(depth > 0 and std.math.isFinite(depth))) return invalid;
            const frame = try placement(file, surface, 1);
            const path = try Path.read(file, a, work, file.refAt(profile, 2) orelse return invalid);
            const pieces = path.pieces.items;
            const ends = [2]V{ pieces[0].at(0).point, pieces[pieces.len - 1].at(1).point };
            return .{ .extrusion = .{
                .path = path,
                .closed = vec.distance(ends[0], ends[1]) <= curves.lengthTolerance(&ends, 1),
                .direction = mapping.strictPlacementDirection(file, surface, 2, 3, @splat(0)) orelse return invalid,
                .frame = frame,
                .inverse = frame.invertOrthonormal(),
            } };
        }
        return .{ .spline = try Spline.read(file, a, work, surface) };
    }

    /// The nearest point of the surface. `near` may name a place close to it,
    /// which is taken if that is within the tolerance.
    fn at(self: Reference, point: V, near: ?Place, tolerance: f64) Error!Direction {
        switch (self) {
            .fixed => |direction| return .{ .along = direction, .off = 0 },
            .plane => |p| return .{ .along = p.normal, .off = @abs(vec.dot(vec.sub(point, p.origin), p.normal)) },
            .cylinder => |c| {
                const d = vec.sub(point, c.origin);
                const radial = vec.sub(d, vec.scale(c.axis, vec.dot(d, c.axis)));
                return .{ .along = radial, .off = @abs(vec.length(radial) - c.radius) };
            },
            .extrusion => |s| {
                // The nearest ruling, seen along the extrusion.
                const p = s.inverse.transformPoint(point);
                var best: struct { index: usize, t: f64, distance: f64 } = .{ .index = 0, .t = 0, .distance = std.math.inf(f64) };
                for (s.path.pieces.items, 0..) |piece, index| {
                    const steps: usize = if (piece.shape == .line) 1 else 32;
                    try s.path.work.spend(32 * steps);
                    for (0..steps + 1) |k| {
                        const t = if (piece.shape == .line) foot(piece, p, s.direction) else @as(f64, @floatFromInt(k)) / 32;
                        const distance = across(piece, t, p, s.direction);
                        if (distance < best.distance) best = .{ .index = index, .t = t, .distance = distance };
                    }
                }
                if (!std.math.isFinite(best.distance)) return invalid;
                const piece = s.path.pieces.items[best.index];
                if (piece.shape != .line) {
                    try s.path.work.spend(160 * 32);
                    var lo = @max(0, best.t - 1.0 / 32.0);
                    var hi = @min(1, best.t + 1.0 / 32.0);
                    for (0..80) |_| {
                        const left = lo + (hi - lo) * 0.382;
                        const right = lo + (hi - lo) * 0.618;
                        if (across(piece, left, p, s.direction) < across(piece, right, p, s.direction)) hi = right else lo = left;
                    }
                    best.t = (lo + hi) / 2;
                    best.distance = @min(best.distance, across(piece, best.t, p, s.direction));
                }
                const tangent = piece.at(best.t).tangent;
                return .{
                    .along = s.frame.transformVec(vec.cross(tangent, s.direction)),
                    .off = best.distance,
                    .place = .{ .uv = .{ @as(f64, @floatFromInt(best.index)) + best.t, 0 }, .unit = .{ vec.length(tangent), 0 } },
                };
            },
            .spline => |s| {
                const hit = try s.locate(point, if (near) |place| place.uv else null, tolerance);
                if (!std.math.isFinite(hit.distance)) return invalid;
                const sample = s.at(hit.uv);
                return .{
                    .along = vec.cross(sample.du, sample.dv),
                    .off = hit.distance,
                    .place = .{ .uv = hit.uv, .unit = .{ vec.length(sample.du), vec.length(sample.dv) } },
                };
            },
        }
    }

    /// Does an edge between two smooth parts of the surface lie between two
    /// places, further than the tolerance from either?
    fn divides(self: Reference, a: Place, b: Place, tolerance: f64) bool {
        for (0..2) |k| {
            var other = b.uv[k];
            switch (self) {
                .fixed, .plane, .cylinder => return false,
                .extrusion => |s| if (s.closed) {
                    const n: f64 = @floatFromInt(s.path.pieces.items.len);
                    other += n * @round((a.uv[k] - other) / n);
                },
                .spline => |s| if (s.closed[k]) {
                    const period = s.limits[k][1] - s.limits[k][0];
                    other += period * @round((a.uv[k] - other) / period);
                },
            }
            const rising = a.uv[k] < other;
            const from = if (rising) a.uv[k] + tolerance / a.unit[k] else other + tolerance / b.unit[k];
            const to = if (rising) other - tolerance / b.unit[k] else a.uv[k] - tolerance / a.unit[k];
            if (!(from < to)) continue;
            switch (self) {
                .extrusion => if (@floor(from) + 1 < to) return true,
                .spline => |s| {
                    var knots = s.between(k, from, to);
                    if (knots.next() != null) return true;
                },
                else => unreachable,
            }
        }
        return false;
    }

    /// Is a place on an edge between two smooth parts, within the tolerance?
    fn joins(self: Reference, place: Place, tolerance: f64) bool {
        for (place.uv, place.unit, 0..) |x, size, k| {
            if (!(size > 0)) continue;
            const from = x - tolerance / size;
            const to = x + tolerance / size;
            switch (self) {
                .fixed, .plane, .cylinder => return false,
                .extrusion => if (@floor(from) + 1 < to) return true,
                .spline => |s| {
                    var knots = s.between(k, from, to);
                    if (knots.next() != null) return true;
                },
            }
        }
        return false;
    }

    /// Where a straight piece passes nearest to p, seen along the direction.
    fn foot(piece: Piece, p: V, direction: V) f64 {
        const s = piece.at(0);
        const run = vec.cross(s.tangent, direction);
        const square = vec.dot(run, run);
        return if (square > 0) std.math.clamp(vec.dot(vec.cross(vec.sub(p, s.point), direction), run) / square, 0, 1) else 0;
    }

    fn across(piece: Piece, t: f64, p: V, direction: V) f64 {
        return vec.length(vec.cross(vec.sub(piece.at(t).point, p), direction));
    }
};

fn placement(file: *const File, e: Entity, index: usize) Error!mapping.Mat4 {
    const value = e.valueAt(index) orelse return invalid;
    if (value == .omitted) return mapping.Mat4.identity();
    const position = file.byId(value.asRef() orelse return invalid) orelse return invalid;
    if (!position.isType("IFCAXIS2PLACEMENT3D")) return invalid;
    return mapping.strictAxisPlacementTransform(file, position.id) orelse invalid;
}

fn unit(v: V) ?V {
    const size = @max(@abs(v[0]), @abs(v[1]), @abs(v[2]));
    if (!(size > 0 and std.math.isFinite(size))) return null;
    const scaled = vec.scale(v, 1 / size);
    return vec.scale(scaled, 1 / vec.length(scaled));
}

const Frame = struct {
    x: V,
    y: V,
    z: V,

    fn init(tangent: V, reference: V) Error!Frame {
        const z = unit(tangent) orelse return invalid;
        const r = unit(reference) orelse return invalid;
        const projected = vec.sub(r, vec.scale(z, vec.dot(r, z)));
        // A reference along the directrix leaves the section free to spin.
        if (vec.length(projected) < 1e-6) return invalid;
        const x = unit(projected).?;
        return .{ .x = x, .y = vec.cross(z, x), .z = z };
    }

    /// The angle between two frames, or slightly less.
    fn turn(a: Frame, b: Frame) f64 {
        const reach = @max(vec.distance(a.x, b.x), vec.distance(a.y, b.y), vec.distance(a.z, b.z));
        return 2 * std.math.asin(@min(1, reach / 2));
    }

    /// The part of that angle that rolls the section about the directrix.
    fn roll(a: Frame, b: Frame) f64 {
        return @abs(vec.dot(vec.sub(b.x, a.x), a.y) - vec.dot(vec.sub(b.y, a.y), a.x)) / 2;
    }
};

const Station = struct { point: V, in: Frame, out: Frame };

const Section = struct {
    points: []const P,
    /// End of each ring in points. The first ring is the outer boundary.
    ends: []const usize,
    reach: f64,
    caps: []const [3]u32,

    fn read(file: *const File, a: A, profile: Entity, quality: ?Quality) !Section {
        const rings = try mapping.profileRings(file, a, profile, quality, null);
        var points: std.ArrayListUnmanaged(P) = .empty;
        const ends = try a.alloc(usize, rings.len);
        var reach: f64 = 0;
        var count: usize = 0;
        for (rings) |ring| count += ring.len;
        if (count > max_section) return error.GeometryTooLarge;
        for (rings, ends, 0..) |ring, *end, i| {
            if (ring.len < 3) return invalid;
            for (ring) |p| {
                if (!std.math.isFinite(p[0] + p[1])) return invalid;
                reach = @max(reach, vec.length2(p));
            }
            _ = pure_mesh.requireSimpleLoop(ring) catch |err| return failure(err);
            var area: f64 = 0;
            for (ring, 0..) |p, k| {
                const q = ring[(k + 1) % ring.len];
                area += (p[0] - ring[0][0]) * (q[1] - ring[0][1]) - (q[0] - ring[0][0]) * (p[1] - ring[0][1]);
            }
            if (!(@abs(area) > 0)) return invalid;
            // Material lies to the left of the outer ring and of every hole.
            if ((area > 0) != (i == 0)) std.mem.reverse(P, ring);
            try points.appendSlice(a, ring);
            end.* = points.items.len;
        }
        // The triangulator's tolerances are absolute. Give it a unit section.
        const loops = try a.alloc([]V, rings.len);
        for (rings, loops) |ring, *loop| {
            loop.* = try a.alloc(V, ring.len);
            for (ring, loop.*) |p, *q| q.* = .{ (p[0] - rings[0][0][0]) / reach, (p[1] - rings[0][0][1]) / reach, 0 };
        }
        const up = V{ 0, 0, 1 };
        const cut = if (loops.len == 1) pure_mesh.triangulateLoop(a, loops[0], up) else pure_mesh.triangulateWithHoles(a, loops[0], loops[1..], up, null);
        const caps = cut catch |err| return failure(err);
        if (caps.len + 2 != points.items.len + 2 * (loops.len - 1)) return invalid;
        return .{ .points = points.items, .ends = ends, .reach = reach, .caps = caps };
    }
};

/// The caller owns the scratch arena.
pub noinline fn build(file: *const File, a: A, item: Entity, quality: ?Quality, work: *Work) !tax.Faceted {
    const directrix = file.refAt(item, 2) orelse return invalid;
    var path = try Path.read(file, a, work, directrix);
    var range = [2]f64{ 0, @floatFromInt(path.pieces.items.len) };
    for (&range, 3..) |*bound, i| {
        const value = item.valueAt(i) orelse return invalid;
        if (value != .omitted) bound.* = try path.locate(value);
    }
    try path.trim(range);

    const section = try Section.read(file, a, file.refAt(item, 0) orelse return invalid, quality);
    const position = try placement(file, item, 1);
    // On a planar directrix the derived reference is the normal of the
    // containing plane. Reuse the surface sweep's checks along the path.
    const reference: Reference = if (item.isType("IFCDIRECTRIXDERIVEDREFERENCESWEPTAREASOLID"))
        .{ .plane = .{ .origin = path.pieces.items[0].at(0).point, .normal = mapping.strictPlacementDirection(file, item, 5, 3, @splat(0)) orelse return invalid } }
    else
        try Reference.read(file, a, work, item);
    var loft = Loft{ .file = file, .a = a, .work = work, .reference = reference, .quality = quality, .reach = section.reach };
    try loft.follow(path);

    const stations = loft.stations.items;
    const n = section.points.len;
    if (n > max_vertices / stations.len) return error.GeometryTooLarge;
    var verts: std.ArrayListUnmanaged(V) = .empty;
    try verts.ensureTotalCapacity(a, n * stations.len);
    verts.items.len = n * stations.len;
    for (stations, 0..) |station, i| try outline(station, section, verts.items[i * n ..][0..n]);

    const spans = if (loft.closed) stations.len else stations.len - 1;
    const span_deltas = try a.alloc(f64, spans);
    defer a.free(span_deltas);
    const span_uniform = try a.alloc(f64, spans);
    defer a.free(span_uniform);
    const span_sagitta = try a.alloc(f64, spans);
    defer a.free(span_sagitta);
    const span_must_check = try a.alloc(bool, spans);
    defer a.free(span_must_check);
    var max_span_sagitta: f64 = 0;
    for (0..spans) |i| {
        const from: u32 = @intCast(i * n);
        const next_station = (i + 1) % stations.len;
        const to: u32 = @intCast(next_station * n);
        var parallel_delta: f64 = 0;
        var uniform_delta: f64 = 0;
        var max_sagitta: f64 = 0;
        var first: usize = 0;
        for (section.ends, 0..) |end, ring_idx| {
            const is_hole = ring_idx != 0;
            for (first..end) |k| {
                const j: u32 = @intCast(k);
                const next: u32 = @intCast(if (k + 1 == end) first else k + 1);
                // A section that reaches past a bend's centre runs backwards.
                if (!(vec.dot(vec.sub(verts.items[to + j], verts.items[from + j]), stations[i].out.z) > 0)) return unsupported;
                const a0 = verts.items[from + j];
                const b0 = verts.items[from + next];
                const d1 = verts.items[to + next];
                const e1 = verts.items[to + j];
                const q = quadVolumeDiff(a0, b0, d1, e1);
                parallel_delta += if (is_hole) -q else q;
                uniform_delta += q;
                max_sagitta = @max(max_sagitta, quadSagitta(a0, b0, d1, e1));
            }
            first = end;
        }
        span_deltas[i] = parallel_delta;
        span_uniform[i] = uniform_delta;
        span_sagitta[i] = max_sagitta;
        max_span_sagitta = @max(max_span_sagitta, max_sagitta);
        const s0 = stations[i];
        const s1 = stations[next_station];
        const unmitred = vec.dot(s0.in.z, s0.out.z) > 1.0 - 1e-12 and vec.dot(s1.in.z, s1.out.z) > 1.0 - 1e-12;
        const turn = s0.out.turn(s1.in);
        const span_len = vec.distance(s0.point, s1.point);
        span_must_check[i] = !unmitred or turn >= 0.25 or span_len <= 2.0 * section.reach * @sin(turn * 0.5);
    }

    const min_clearance: f64 = if (max_span_sagitta == 0)
        std.math.inf(f64)
    else
        try sectionMinClearance(a, section, 4.0 * max_span_sagitta);

    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    try tris.ensureTotalCapacity(a, 2 * n * spans + 2 * section.caps.len);
    const scratch_tris = try a.alloc([3]u32, 2 * n);
    defer a.free(scratch_tris);
    var leaves: std.ArrayListUnmanaged(LeafSpan) = .empty;
    defer leaves.deinit(a);
    try leaves.ensureTotalCapacity(a, spans);
    var emitter = SpanEmitter{
        .a = a,
        .work = work,
        .section = section,
        .verts = &verts,
        .tris = &tris,
        .scratch_tris = scratch_tris,
        .leaves = &leaves,
        .min_clearance = min_clearance,
    };

    var refined_any = false;
    for (0..spans) |i| {
        const from: u32 = @intCast(i * n);
        const to: u32 = @intCast((i + 1) % stations.len * n);
        const need_check = span_sagitta[i] > 0 and (span_must_check[i] or 4.0 * span_sagitta[i] >= min_clearance);
        if (!need_check) {
            try leaves.append(a, .{
                .from = from,
                .to = to,
                .delta = span_deltas[i],
                .force_check = span_must_check[i],
                .depth = 0,
                .kind = .both_safe,
            });
            continue;
        }
        const along = vec.sub(verts.items[to], verts.items[from]);
        const pos_ok = try emitter.modePasses(from, to, .{ .outer_alt = false, .hole_alt = true, .delta = span_deltas[i] }, along);
        const neg_ok = try emitter.modePasses(from, to, .{ .outer_alt = true, .hole_alt = false, .delta = -span_deltas[i] }, along);
        if (pos_ok and neg_ok) {
            try leaves.append(a, .{
                .from = from,
                .to = to,
                .delta = span_deltas[i],
                .force_check = span_must_check[i],
                .depth = 0,
                .kind = .both_safe,
            });
            continue;
        }
        refined_any = true;
        if (verts.items.len + n <= max_vertices) {
            const mid: u32 = @intCast(verts.items.len);
            const ring = try verts.addManyAsSlice(a, n);
            for (ring, 0..) |*dst, k| {
                dst.* = vec.scale(vec.add(verts.items[from + k], verts.items[to + k]), 0.5);
            }
            try emitter.collectBisected(from, mid, span_must_check[i], 1);
            try emitter.collectBisected(mid, to, span_must_check[i], 1);
            continue;
        }
        try emitter.appendFixedLeaf(from, to, span_must_check[i], 0, pos_ok, neg_ok, span_deltas[i], span_uniform[i], along);
    }

    var flips: std.ArrayListUnmanaged(bool) = .empty;
    defer flips.deinit(a);
    try flips.resize(a, leaves.items.len);
    var balance = try balanceLeaves(a, leaves.items, flips.items);
    if (refined_any) {
        var total_abs: f64 = 0;
        for (leaves.items) |leaf| total_abs += @abs(leaf.delta);
        var extra_splits: usize = 0;
        while (extra_splits < 8 and verts.items.len + n <= max_vertices) : (extra_splits += 1) {
            if (!(@abs(balance.bias) > 1e-9 * total_abs + @abs(balance.fixed_bias))) break;
            var best_idx: ?usize = null;
            var best_abs: f64 = 0;
            for (leaves.items, 0..) |leaf, idx| {
                if (leaf.kind != .both_safe or leaf.depth != 0) continue;
                const ad = @abs(leaf.delta);
                if (ad > best_abs) {
                    best_abs = ad;
                    best_idx = idx;
                }
            }
            const idx = best_idx orelse break;
            if (!(best_abs > 0)) break;
            const leaf = leaves.items[idx];
            const mid: u32 = @intCast(verts.items.len);
            const ring = try verts.addManyAsSlice(a, n);
            for (ring, 0..) |*dst, k| {
                dst.* = vec.scale(vec.add(verts.items[leaf.from + k], verts.items[leaf.to + k]), 0.5);
            }
            _ = leaves.swapRemove(idx);
            try emitter.collectBisected(leaf.from, mid, leaf.force_check, 1);
            try emitter.collectBisected(mid, leaf.to, leaf.force_check, 1);
            try flips.resize(a, leaves.items.len);
            balance = try balanceLeaves(a, leaves.items, flips.items);
        }
    }

    for (leaves.items, flips.items) |leaf, flip| {
        const mode: StripMode = switch (leaf.kind) {
            .both_safe => .{ .outer_alt = flip, .hole_alt = !flip, .delta = if (flip) -leaf.delta else leaf.delta },
            .fixed_pos => .{ .outer_alt = false, .hole_alt = true, .delta = leaf.delta },
            .fixed_neg => .{ .outer_alt = true, .hole_alt = false, .delta = leaf.delta },
            .fixed_u0 => .{ .outer_alt = false, .hole_alt = false, .delta = leaf.delta },
            .fixed_u1 => .{ .outer_alt = true, .hole_alt = true, .delta = leaf.delta },
        };
        try emitter.emitMode(leaf.from, leaf.to, mode);
    }
    if (!loft.closed) {
        try tris.ensureUnusedCapacity(a, 2 * section.caps.len);
        const last: u32 = @intCast((stations.len - 1) * n);
        for (section.caps) |t| tris.appendAssumeCapacity(.{ t[0], t[2], t[1] });
        for (section.caps) |t| tris.appendAssumeCapacity(.{ last + t[0], last + t[1], last + t[2] });
    }
    for (verts.items) |*p| p.* = position.transformPoint(p.*);
    return .{ .verts = verts.items, .tris = tris.items, .verts_are_welded = true };
}

/// 6 * (V(a, b, d) + V(a, d, e) - V(a, b, e) - V(b, d, e)).
/// Positive when diagonal a-d encloses more signed volume than diagonal b-e.
fn quadVolumeDiff(a: V, b: V, d: V, e: V) f64 {
    return vec.dot(vec.cross(vec.sub(d, a), vec.sub(b, a)), vec.sub(e, a));
}

/// Exact maximum Euclidean deviation between a triangulated quad and its bilinear ruled surface.
fn quadSagitta(a: V, b: V, d: V, e: V) f64 {
    const ad = vec.add(a, d);
    const be = vec.add(b, e);
    return 0.25 * vec.length(vec.sub(ad, be));
}

const LeafSpan = struct {
    from: u32,
    to: u32,
    delta: f64,
    force_check: bool,
    depth: u8,
    kind: enum { both_safe, fixed_pos, fixed_neg, fixed_u0, fixed_u1 },
};

const BalanceResult = struct { bias: f64, fixed_bias: f64 };

fn balanceLeaves(a: A, leaves: []const LeafSpan, flips: []bool) !BalanceResult {
    @memset(flips, false);
    var fixed_bias: f64 = 0;
    var count: usize = 0;
    for (leaves) |leaf| {
        if (leaf.kind == .both_safe) {
            count += 1;
        } else {
            fixed_bias += leaf.delta;
        }
    }
    if (count == 0) return .{ .bias = fixed_bias, .fixed_bias = fixed_bias };
    const order = try a.alloc(usize, count);
    defer a.free(order);
    var out: usize = 0;
    for (leaves, 0..) |leaf, i| if (leaf.kind == .both_safe) {
        order[out] = i;
        out += 1;
    };
    std.sort.pdq(usize, order, leaves, struct {
        fn less(ls: []const LeafSpan, lhs: usize, rhs: usize) bool {
            const al = @abs(ls[lhs].delta);
            const ar = @abs(ls[rhs].delta);
            if (al != ar) return al > ar;
            return lhs < rhs;
        }
    }.less);
    var bias: f64 = fixed_bias;
    for (order) |idx| {
        const d = leaves[idx].delta;
        const flip = bias * d > 0;
        flips[idx] = flip;
        bias += if (flip) -d else d;
    }
    return .{ .bias = bias, .fixed_bias = fixed_bias };
}

fn pointSegmentDistSq2(p: P, a: P, b: P) f64 {
    const abx = b[0] - a[0];
    const aby = b[1] - a[1];
    const len2 = abx * abx + aby * aby;
    const t = if (len2 > 0) std.math.clamp(((p[0] - a[0]) * abx + (p[1] - a[1]) * aby) / len2, 0, 1) else 0;
    const dx = p[0] - (a[0] + t * abx);
    const dy = p[1] - (a[1] + t * aby);
    return dx * dx + dy * dy;
}

fn segmentDistSq2(a: P, b: P, c: P, d: P) f64 {
    return @min(
        @min(pointSegmentDistSq2(a, c, d), pointSegmentDistSq2(b, c, d)),
        @min(pointSegmentDistSq2(c, a, b), pointSegmentDistSq2(d, a, b)),
    );
}

/// Minimum 2D clearance of `section` (across both acute adjacent corners and
/// non-adjacent edges) if at most `threshold`; otherwise returns +inf so
/// callers can safely skip wall_check.
fn sectionMinClearance(a: A, section: Section, threshold: f64) !f64 {
    const n = section.points.len;
    const next_idx = try a.alloc(u32, n);
    defer a.free(next_idx);
    const thresh2 = threshold * threshold;
    var min_d2 = std.math.inf(f64);
    var first: usize = 0;
    for (section.ends) |end| {
        for (first..end) |k| {
            const prev = if (k == first) end - 1 else k - 1;
            const next = if (k + 1 == end) first else k + 1;
            next_idx[k] = @intCast(next);
            const p = section.points[k];
            const pp = section.points[prev];
            const pn = section.points[next];
            const ux = pp[0] - p[0];
            const uy = pp[1] - p[1];
            const wx = pn[0] - p[0];
            const wy = pn[1] - p[1];
            if (ux * wx + uy * wy > 0) {
                const d2 = @min(pointSegmentDistSq2(pp, p, pn), pointSegmentDistSq2(pn, p, pp));
                if (d2 < min_d2) min_d2 = d2;
            }
        }
        first = end;
    }
    if (min_d2 == 0) return 0;
    if (n <= 128) {
        for (0..n) |i| {
            const ni = next_idx[i];
            const pa = section.points[i];
            const pb = section.points[ni];
            for (i + 1..n) |j| {
                const nj = next_idx[j];
                if (ni == j or nj == i) continue;
                const d2 = segmentDistSq2(pa, pb, section.points[j], section.points[nj]);
                if (d2 < min_d2) min_d2 = d2;
            }
        }
        return if (min_d2 <= thresh2) @sqrt(min_d2) else std.math.inf(f64);
    }
    const items = try a.alloc(spatial_holes.Bvh2D.Item, n);
    defer a.free(items);
    for (0..n) |i| {
        const pa = section.points[i];
        const pb = section.points[next_idx[i]];
        var box: spatial_holes.Bounds = .{};
        box.include(pa);
        box.include(pb);
        items[i] = .{ .bounds = box, .id = @intCast(i), .centroid = .{ (pa[0] + pb[0]) * 0.5, (pa[1] + pb[1]) * 0.5 } };
    }
    var bvh = try spatial_holes.Bvh2D.build(a, items);
    defer bvh.deinit(a);
    const Ctx = struct {
        pts: []const P,
        next: []const u32,
        i: usize,
        ni: usize,
        pa: P,
        pb: P,
        min_d2: f64,
    };
    var ctx = Ctx{ .pts = section.points, .next = next_idx, .i = 0, .ni = 0, .pa = .{ 0, 0 }, .pb = .{ 0, 0 }, .min_d2 = min_d2 };
    for (0..n) |i| {
        const ni = next_idx[i];
        const pa = section.points[i];
        const pb = section.points[ni];
        var qbox: spatial_holes.Bounds = .{};
        qbox.include(pa);
        qbox.include(pb);
        ctx.i = i;
        ctx.ni = ni;
        ctx.pa = pa;
        ctx.pb = pb;
        const radius = if (ctx.min_d2 < thresh2) @sqrt(ctx.min_d2) else threshold;
        bvh.queryBounds(qbox, radius, &ctx, struct {
            fn visit(c: *Ctx, j_u32: u32) bool {
                const j: usize = j_u32;
                if (j <= c.i) return true;
                const nj = c.next[j];
                if (c.ni == j or nj == c.i) return true;
                const d2 = segmentDistSq2(c.pa, c.pb, c.pts[j], c.pts[nj]);
                if (d2 < c.min_d2) c.min_d2 = d2;
                return true;
            }
        }.visit);
    }
    return if (ctx.min_d2 <= thresh2) @sqrt(ctx.min_d2) else std.math.inf(f64);
}

const StripMode = struct { outer_alt: bool, hole_alt: bool, delta: f64 };

const SpanEmitter = struct {
    const max_bisect_depth = 8;

    a: A,
    work: *Work,
    section: Section,
    verts: *std.ArrayListUnmanaged(V),
    tris: *std.ArrayListUnmanaged([3]u32),
    scratch_tris: [][3]u32,
    leaves: *std.ArrayListUnmanaged(LeafSpan),
    min_clearance: f64,

    fn fillMode(self: *const SpanEmitter, out: [][3]u32, from: u32, to: u32, mode: StripMode) void {
        var idx: usize = 0;
        var first: usize = 0;
        for (self.section.ends, 0..) |end, ring_idx| {
            const use_alt = if (ring_idx == 0) mode.outer_alt else mode.hole_alt;
            for (first..end) |k| {
                const j: u32 = @intCast(k);
                const next: u32 = @intCast(if (k + 1 == end) first else k + 1);
                if (!use_alt) {
                    out[idx] = .{ from + j, from + next, to + next };
                    out[idx + 1] = .{ from + j, to + next, to + j };
                } else {
                    out[idx] = .{ from + j, from + next, to + j };
                    out[idx + 1] = .{ from + next, to + next, to + j };
                }
                idx += 2;
            }
            first = end;
        }
    }

    fn emitMode(self: *SpanEmitter, from: u32, to: u32, mode: StripMode) Error!void {
        const dst = try self.tris.addManyAsSlice(self.a, 2 * self.section.points.len);
        self.fillMode(dst, from, to, mode);
    }

    fn modePasses(self: *SpanEmitter, from: u32, to: u32, mode: StripMode, along: V) Error!bool {
        self.fillMode(self.scratch_tris, from, to, mode);
        try self.work.spend(self.scratch_tris.len);
        const crosses = wall_check.cross(self.a, self.verts.items, self.scratch_tris, along) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return unsupported,
        };
        return !crosses;
    }

    fn appendFixedLeaf(
        self: *SpanEmitter,
        from: u32,
        to: u32,
        force_check: bool,
        depth: usize,
        pos_ok: bool,
        neg_ok: bool,
        parallel_delta: f64,
        uniform_delta: f64,
        along: V,
    ) Error!void {
        if (pos_ok) {
            try self.leaves.append(self.a, .{
                .from = from,
                .to = to,
                .delta = parallel_delta,
                .force_check = force_check,
                .depth = @intCast(depth),
                .kind = .fixed_pos,
            });
            return;
        }
        if (neg_ok) {
            try self.leaves.append(self.a, .{
                .from = from,
                .to = to,
                .delta = -parallel_delta,
                .force_check = force_check,
                .depth = @intCast(depth),
                .kind = .fixed_neg,
            });
            return;
        }
        if (self.section.ends.len > 1) {
            if (try self.modePasses(from, to, .{ .outer_alt = false, .hole_alt = false, .delta = uniform_delta }, along)) {
                try self.leaves.append(self.a, .{
                    .from = from,
                    .to = to,
                    .delta = uniform_delta,
                    .force_check = force_check,
                    .depth = @intCast(depth),
                    .kind = .fixed_u0,
                });
                return;
            }
            if (try self.modePasses(from, to, .{ .outer_alt = true, .hole_alt = true, .delta = -uniform_delta }, along)) {
                try self.leaves.append(self.a, .{
                    .from = from,
                    .to = to,
                    .delta = -uniform_delta,
                    .force_check = force_check,
                    .depth = @intCast(depth),
                    .kind = .fixed_u1,
                });
                return;
            }
        }
        return unsupported;
    }

    fn collectBisected(self: *SpanEmitter, from: u32, to: u32, force_check: bool, depth: usize) Error!void {
        const n = self.section.points.len;
        var parallel_delta: f64 = 0;
        var uniform_delta: f64 = 0;
        var max_sagitta: f64 = 0;
        var first: usize = 0;
        for (self.section.ends, 0..) |end, ring_idx| {
            const is_hole = ring_idx != 0;
            for (first..end) |k| {
                const j: u32 = @intCast(k);
                const next: u32 = @intCast(if (k + 1 == end) first else k + 1);
                const a0 = self.verts.items[from + j];
                const b0 = self.verts.items[from + next];
                const d1 = self.verts.items[to + next];
                const e1 = self.verts.items[to + j];
                const q = quadVolumeDiff(a0, b0, d1, e1);
                parallel_delta += if (is_hole) -q else q;
                uniform_delta += q;
                max_sagitta = @max(max_sagitta, quadSagitta(a0, b0, d1, e1));
            }
            first = end;
        }
        const need_check = max_sagitta > 0 and (force_check or 4.0 * max_sagitta >= self.min_clearance);
        if (!need_check) {
            try self.leaves.append(self.a, .{
                .from = from,
                .to = to,
                .delta = parallel_delta,
                .force_check = force_check,
                .depth = @intCast(depth),
                .kind = .both_safe,
            });
            return;
        }
        const along = vec.sub(self.verts.items[to], self.verts.items[from]);
        const pos_ok = try self.modePasses(from, to, .{ .outer_alt = false, .hole_alt = true, .delta = parallel_delta }, along);
        const neg_ok = try self.modePasses(from, to, .{ .outer_alt = true, .hole_alt = false, .delta = -parallel_delta }, along);
        if (pos_ok and neg_ok) {
            try self.leaves.append(self.a, .{
                .from = from,
                .to = to,
                .delta = parallel_delta,
                .force_check = force_check,
                .depth = @intCast(depth),
                .kind = .both_safe,
            });
            return;
        }
        if (depth < max_bisect_depth and self.verts.items.len + n <= max_vertices) {
            const mid: u32 = @intCast(self.verts.items.len);
            const ring = try self.verts.addManyAsSlice(self.a, n);
            for (ring, 0..) |*dst, k| {
                dst.* = vec.scale(vec.add(self.verts.items[from + k], self.verts.items[to + k]), 0.5);
            }
            try self.collectBisected(from, mid, force_check, depth + 1);
            return self.collectBisected(mid, to, force_check, depth + 1);
        }
        return self.appendFixedLeaf(from, to, force_check, depth, pos_ok, neg_ok, parallel_delta, uniform_delta, along);
    }
};

/// Extend the section along both tangents of a station to its bisector plane.
fn outline(station: Station, section: Section, out: []V) Error!void {
    const normal = unit(vec.add(station.in.z, station.out.z)) orelse return invalid;
    if (!(vec.dot(normal, station.in.z) > 1e-3)) return unsupported;
    for (section.points, out) |p, *q| {
        var sides: [2]V = undefined;
        for ([_]Frame{ station.in, station.out }, &sides) |frame, *side| {
            const offset = vec.add(vec.scale(frame.x, p[0]), vec.scale(frame.y, p[1]));
            side.* = vec.sub(offset, vec.scale(frame.z, vec.dot(offset, normal) / vec.dot(frame.z, normal)));
        }
        // A corner that also rolls the section has no single mitred outline.
        if (vec.distance(sides[0], sides[1]) > 1e-3 * section.reach) return unsupported;
        q.* = vec.add(station.point, vec.scale(vec.add(sides[0], sides[1]), 0.5));
    }
}

const Loft = struct {
    file: *const File,
    a: A,
    work: *Work,
    reference: Reference,
    quality: ?Quality,
    reach: f64,
    closed: bool = false,
    /// How far the directrix may leave the reference surface.
    tolerance: f64 = 0,
    /// How far the section may turn between two stations, and roll.
    turn: f64 = 0,
    roll: f64 = 0,
    /// Most stations up to the end of the current piece.
    count: usize = 0,
    stations: std.ArrayListUnmanaged(Station) = .empty,
    /// Where the current piece crosses edges between parts of the surface.
    joints: std.ArrayListUnmanaged(f64) = .empty,
    /// Its frames in every part that it crosses, in order.
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    /// How far from its ends a straight piece takes its frames there.
    inset: f64 = 0,
    /// The last place found, to start the next search from.
    near: ?Place = null,

    const Node = struct { t: f64, frame: Frame };
    /// More steps than the degree of any part, so that no roll hides in one.
    const steps = 16;

    fn frame(self: *Loft, piece: Piece, t: f64) Error!Frame {
        // A corner of a polygonal reference surface has no normal of its own.
        // Take it just inside each of the two pieces that meet there.
        const inside = if (piece.shape == .line) std.math.clamp(t, self.inset, 1 - self.inset) else t;
        return Frame.init(piece.at(t).tangent, (try self.touch(piece, inside)).along);
    }

    /// The reference at a point of the directrix, which must lie on it.
    fn touch(self: *Loft, piece: Piece, t: f64) Error!Direction {
        try self.work.spend(32);
        const direction = try self.reference.at(piece.at(t).point, self.near, self.tolerance);
        self.near = direction.place;
        return if (direction.off <= self.tolerance) direction else invalid;
    }

    /// Check that a piece of the directrix lies on the reference surface. That
    /// surface may leave the directrix and come back within any one of its
    /// parts, so close in on every edge that the directrix crosses, and note
    /// the joint there.
    fn verify(self: *Loft, piece: Piece, lo: f64, a: Place, hi: f64, b: Place, depth: usize) Error!void {
        if (depth >= comptime std.math.log2_int(usize, steps)) {
            if (vec.distance(piece.at(lo).point, piece.at(hi).point) <= self.tolerance) return;
            if (!self.reference.divides(a, b, self.tolerance)) return;
        }
        if (depth == 48) return invalid;
        const mid = (lo + hi) / 2;
        const m = (try self.touch(piece, mid)).place;
        try self.verify(piece, lo, a, mid, m, depth + 1);
        if (self.reference.joins(m, self.tolerance)) {
            if (self.joints.items.len == max_stations) return error.GeometryTooLarge;
            try self.joints.append(self.a, mid);
        }
        try self.verify(piece, mid, m, hi, b, depth + 1);
    }

    fn follow(self: *Loft, path: Path) Error!void {
        const pieces = path.pieces.items;
        const start = pieces[0].at(0).point;
        const finish = pieces[pieces.len - 1].at(1).point;
        var length: f64 = 0;
        for (pieces) |piece| length = @max(length, vec.distance(start, piece.at(0.5).point), vec.distance(start, piece.at(1).point));
        const gap = curves.lengthTolerance(&.{ start, finish }, @max(length, self.reach));
        self.tolerance = mapping.sourceTolerance(self.file, &.{ start, finish }, length);
        const turn = if (self.quality) |q| q.max_angle else std.math.pi / 16.0;
        const chord = if (self.quality) |q| q.chord_error orelse return invalid else std.math.inf(f64);
        const segments: usize = if (self.quality) |q| q.max_segments else 4096;
        // Samples that already use up the angle carry some rounding. Rolling
        // by an angle lifts a side of length s off its two triangles by a
        // quarter of s times the angle.
        self.turn = @min(1.01 * turn, @sqrt(8 * chord / self.reach));
        self.roll = 2 * chord / self.reach;
        var parameters: std.ArrayListUnmanaged(f64) = .empty;
        for (pieces, 0..) |piece, i| {
            // Nothing turns a section on a straight run with one normal.
            const steady = piece.shape == .line and (self.reference == .fixed or self.reference == .plane);
            try self.survey(piece, steady);
            var in = try self.frame(piece, 0);
            if (i == 0) {
                try self.stations.append(self.a, .{ .point = start, .in = in, .out = in });
            } else {
                const joint = &self.stations.items[self.stations.items.len - 1];
                if (vec.distance(joint.point, piece.at(0).point) > gap) return invalid;
                joint.out = in;
            }
            // The spans of one spline share the segments of a single curve.
            const continued = i > 0 and piece.shape == .spline and pieces[i - 1].shape == .spline and
                piece.shape.spline.curve.net.ptr == pieces[i - 1].shape.spline.curve.net.ptr;
            if (!continued) self.count = @min(max_stations, self.stations.items.len + segments);
            // First follow the directrix, then the turning of the section.
            parameters.clearRetainingCapacity();
            switch (piece.shape) {
                .line => {},
                .conic => |s| {
                    // The outside of the section follows a larger circle. An
                    // ellipse turns fastest at the ends of its major axis.
                    const radii = [2]f64{ s.radius.?, s.radius_y orelse s.radius.? };
                    const major = @max(radii[0], radii[1]);
                    const angle = @abs(s.sweep * (piece.to - piece.from));
                    const turning = angle * (major / @min(radii[0], radii[1]));
                    if (!std.math.isFinite(turning)) return error.GeometryTooLarge;
                    const count = try mapping.qualitySampleCount(self.quality, major + self.reach, turning, 2);
                    if (count > self.count - self.stations.items.len) return error.GeometryTooLarge;
                    for (1..count) |k| try parameters.append(self.a, @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(count)));
                },
                .spline => |spline| {
                    // One of the stations left is for the end of the piece.
                    const left = self.count - self.stations.items.len;
                    if (left == 0) return error.GeometryTooLarge;
                    try spline.curve.divide(self.a, self.work, &parameters, piece.from, piece.to, .{
                        .turn = turn,
                        .sagitta = chord,
                        .offset = self.reach,
                        .count = left - 1,
                    });
                    for (parameters.items) |*u| u.* = (u.* - piece.from) / (piece.to - piece.from);
                },
            }
            try parameters.append(self.a, 1);
            var from: f64 = 0;
            var nodes = self.nodes.items;
            for (parameters.items) |to| {
                const next = try self.frame(piece, to);
                var between: usize = 0;
                while (between < nodes.len and nodes[between].t < to) between += 1;
                if (!steady) try self.settle(piece, from, in, self.apart(piece, from, nodes[0..between], to), to, next);
                nodes = nodes[between..];
                try self.add(piece, to, next);
                from = to;
                in = next;
            }
        }
        const last = self.stations.items[self.stations.items.len - 1];
        const first = &self.stations.items[0];
        if (self.stations.items.len > 3 and vec.distance(first.point, last.point) <= gap) {
            self.closed = true;
            first.in = last.in;
            _ = self.stations.pop();
        }
    }

    /// Check a piece against the reference surface, and take the frames that
    /// show how the surface rolls the section along it.
    fn survey(self: *Loft, piece: Piece, steady: bool) Error!void {
        self.near = null;
        self.inset = 1e-3;
        self.joints.clearRetainingCapacity();
        self.nodes.clearRetainingCapacity();
        if (self.reference == .fixed) return;
        const start = (try self.touch(piece, 0)).place;
        try self.verify(piece, 0, start, 1, (try self.touch(piece, 1)).place, 0);
        if (steady) return;
        const joints = self.joints.items;
        if (joints.len > 0) self.inset *= @min(joints[0], 1 - joints[joints.len - 1]);
        try self.joints.append(self.a, 1);
        var from: f64 = 0;
        for (self.joints.items) |to| {
            for (1..steps + 1) |k| {
                const t = from + (to - from) * @as(f64, @floatFromInt(k)) / steps;
                if (t < 1) try self.nodes.append(self.a, .{ .t = t, .frame = try self.frame(piece, t) });
            }
            from = to;
        }
    }

    /// The nodes that a station would keep apart from both ends.
    fn apart(self: Loft, piece: Piece, lo: f64, nodes: []const Node, hi: f64) []const Node {
        var rest = nodes;
        while (rest.len > 0 and vec.distance(piece.at(rest[0].t).point, piece.at(lo).point) <= self.tolerance) rest = rest[1..];
        while (rest.len > 0 and vec.distance(piece.at(rest[rest.len - 1].t).point, piece.at(hi).point) <= self.tolerance) rest = rest[0 .. rest.len - 1];
        return rest;
    }

    /// Add stations at nodes until none turns the section much away from the
    /// stations on either side, wherever along the piece that happens.
    fn settle(self: *Loft, piece: Piece, lo: f64, a: Frame, nodes: []const Node, hi: f64, b: Frame) Error!void {
        if (nodes.len == 0) return self.twist(piece, lo, a, hi, b, 0);
        try self.work.spend(16 * @as(u64, nodes.len));
        for (nodes) |node| {
            if (!self.follows(a, node.frame, b)) break;
        } else return;
        const middle = nodes.len / 2;
        const m = nodes[middle];
        try self.settle(piece, lo, a, nodes[0..middle], m.t, m.frame);
        try self.add(piece, m.t, m.frame);
        try self.settle(piece, m.t, m.frame, nodes[middle + 1 ..], hi, b);
    }

    fn follows(self: Loft, a: Frame, m: Frame, b: Frame) bool {
        return a.turn(m) + m.turn(b) <= self.turn and a.roll(m) + m.roll(b) <= self.roll;
    }

    /// Add stations until the section turns little between two of them, as a
    /// surface can roll it along a straight rail. A reference that the tangent
    /// passes through flips the section over there, at any distance.
    fn twist(self: *Loft, piece: Piece, lo: f64, a: Frame, hi: f64, b: Frame, depth: usize) Error!void {
        const mid = (lo + hi) / 2;
        const m = try self.frame(piece, mid);
        if (self.follows(a, m, b)) return;
        if (depth == 20) return invalid;
        try self.twist(piece, lo, a, mid, m, depth + 1);
        try self.add(piece, mid, m);
        try self.twist(piece, mid, m, hi, b, depth + 1);
    }

    fn add(self: *Loft, piece: Piece, t: f64, f: Frame) Error!void {
        if (self.stations.items.len >= self.count) return error.GeometryTooLarge;
        try self.stations.append(self.a, .{ .point = piece.at(t).point, .in = f, .out = f });
    }
};

const testing = std.testing;
const closed_mesh = @import("../testing/closed_mesh.zig");
const fine = Quality{ .chord_error = 1e-5, .max_angle = 0.02, .max_segments = 4096 };
const quarter = "#52,0.,1.5707963267948966,";

const test_solids = @import("../testing/step_fixture.zig").document("IFC4", &.{
    "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
    "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
    "#3=IFCUNITASSIGNMENT((#1,#2));",
    "#4=IFCPROJECT('p',$,$,$,$,$,$,$,#3);",
    "#10=IFCCARTESIANPOINT((0.,0.,0.));",
    "#11=IFCDIRECTION((0.,0.,1.));",
    "#12=IFCDIRECTION((1.,0.,0.));",
    "#13=IFCAXIS2PLACEMENT3D(#10,#11,#12);",
    "#14=IFCCARTESIANPOINT((10.,20.,30.));",
    "#15=IFCAXIS2PLACEMENT3D(#14,$,$);",
    "#16=IFCDIRECTION((0.,0.,-1.E-8));",
    "#17=IFCDIRECTION((1.,0.,1.));",
    // Profiles. #35 moves the rectangle by (0.03, -0.02).
    "#30=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.1);",
    "#31=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,0.2,0.1,0.02,$,$);",
    "#33=IFCCARTESIANPOINT((0.03,-0.02));",
    "#34=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#33,$);",
    "#35=IFCDERIVEDPROFILEDEF(.AREA.,$,#30,#34,$);",
    // A section with a computed outline, and #35 moved once more.
    "#36=IFCLSHAPEPROFILEDEF(.AREA.,$,$,0.1,0.2,0.02,$,$,$);",
    "#37=IFCDERIVEDPROFILEDEF(.AREA.,$,#35,#34,$);",
    // Directrices: circle, quarter circle, corner, closed rectangle.
    "#50=IFCCARTESIANPOINT((0.,0.));",
    "#51=IFCAXIS2PLACEMENT2D(#50,$);",
    "#41=IFCCIRCLE(#51,2.);",
    "#52=IFCTRIMMEDCURVE(#41,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(1.5707963267948966)),.T.,.PARAMETER.);",
    "#53=IFCCARTESIANPOINT((2.,0.));",
    "#54=IFCCARTESIANPOINT((2.,3.));",
    "#55=IFCPOLYLINE((#50,#53,#54));",
    "#56=IFCCARTESIANPOINT((0.,3.));",
    "#57=IFCPOLYLINE((#50,#53,#54,#56,#50));",
    // A straight run, stored backwards, that joins the quarter circle.
    "#58=IFCCARTESIANPOINT((2.,-3.));",
    "#59=IFCPOLYLINE((#53,#58));",
    "#60=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.F.,#59);",
    "#61=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#52);",
    "#62=IFCCOMPOSITECURVE((#60,#61),.F.);",
    // One quadratic span from (0,0) over (1,0) to (1,1), and its extrusion.
    "#63=IFCCARTESIANPOINT((1.,0.));",
    "#64=IFCCARTESIANPOINT((1.,1.));",
    "#65=IFCBSPLINECURVEWITHKNOTS(2,(#50,#63,#64),.UNSPECIFIED.,.F.,.F.,(3,3),(5.,7.),.UNSPECIFIED.);",
    "#66=IFCCARTESIANPOINT((0.,0.,-1.));",
    "#67=IFCCARTESIANPOINT((0.,0.,1.));",
    "#68=IFCCARTESIANPOINT((1.,0.,-1.));",
    "#69=IFCCARTESIANPOINT((1.,0.,1.));",
    "#70=IFCCARTESIANPOINT((1.,1.,-1.));",
    "#71=IFCCARTESIANPOINT((1.,1.,1.));",
    "#72=IFCELLIPSE(#51,3.,2.);",
    "#73=IFCCARTESIANPOINTLIST2D(((0.,0.),(2.,0.),(3.,1.),(2.,2.)));",
    "#74=IFCINDEXEDPOLYCURVE(#73,(IFCLINEINDEX((1,2)),IFCARCINDEX((2,3,4))),.F.);",
    "#75=IFCLINE(#50,#76);",
    "#76=IFCVECTOR(#77,2.);",
    "#77=IFCDIRECTION((0.,1.));",
    "#78=IFCTRIMMEDCURVE(#75,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(1.5)),.T.,.PARAMETER.);",
    // Reference surfaces for the quarter circle and the quadratic span.
    "#80=IFCPLANE(#13);",
    "#81=IFCCYLINDRICALSURFACE(#13,2.);",
    "#82=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#52);",
    "#83=IFCSURFACEOFLINEAREXTRUSION(#82,#13,#11,1.);",
    "#84=IFCBSPLINESURFACEWITHKNOTS(2,1,((#66,#67),(#68,#69),(#70,#71)),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.);",
    "#85=IFCSPHERICALSURFACE(#13,2.);",
    // Fixed reference.
    "#100=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13," ++ quarter ++ "#11);",
    "#101=IFCFIXEDREFERENCESWEPTAREASOLID(#30,$,#52,$,$,#11);",
    "#102=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#52,IFCPARAMETERVALUE(0.),IFCPARAMETERVALUE(1.5707963267948966),#11);",
    "#103=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#52,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(1.5707963267948966),#11);",
    "#104=IFCFIXEDREFERENCESWEPTAREASOLID(#31,#13," ++ quarter ++ "#11);",
    "#105=IFCFIXEDREFERENCESWEPTAREASOLID(#35,#13," ++ quarter ++ "#11);",
    "#106=IFCFIXEDREFERENCESWEPTAREASOLID(#35,#13," ++ quarter ++ "#16);",
    "#107=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#15," ++ quarter ++ "#11);",
    "#108=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#41,$,$,#11);",
    "#109=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#55,$,$,#11);",
    "#110=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#55,0.,1.,#11);",
    "#111=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#55,0.5,1.5,#11);",
    "#112=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#57,$,$,#11);",
    "#113=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#62,$,$,#11);",
    "#114=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#62,0.5,$,#11);",
    "#115=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#65,$,$,#11);",
    "#116=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#65,5.,6.,#11);",
    "#117=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#72,$,$,#11);",
    "#118=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#74,$,$,#11);",
    "#119=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#78,0.5,1.,#11);",
    "#120=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#59,$,$,#17);",
    "#121=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#55,IFCPARAMETERVALUE(0.),IFCPARAMETERVALUE(1.),#11);",
    "#122=IFCFIXEDREFERENCESWEPTAREASOLID(#36,#13,#59,$,$,#11);",
    "#123=IFCFIXEDREFERENCESWEPTAREASOLID(#37,#13,#59,$,$,#11);",
    // Surface normal.
    "#130=IFCSURFACECURVESWEPTAREASOLID(#30,#13," ++ quarter ++ "#80);",
    "#131=IFCSURFACECURVESWEPTAREASOLID(#30,#13," ++ quarter ++ "#81);",
    "#132=IFCSURFACECURVESWEPTAREASOLID(#30,#13," ++ quarter ++ "#83);",
    "#133=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#65,$,$,#84);",
    // z = x y, whose normal turns by 45 degrees along the x axis.
    "#86=IFCCARTESIANPOINT((0.,1.,0.));",
    "#87=IFCBSPLINESURFACEWITHKNOTS(1,1,((#10,#86),(#88,#71)),.UNSPECIFIED.,.F.,.F.,.F.,(2,2),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.);",
    "#88=IFCCARTESIANPOINT((1.,0.,0.));",
    "#89=IFCPOLYLINE((#10,#88));",
    "#134=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#89,$,$,#87);",
    // Invalid or unsupported.
    "#140=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#59,$,$,#79);",
    "#79=IFCDIRECTION((0.,1.,0.));",
    "#141=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#52,1.,0.5,#11);",
    "#142=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#52,0.,1.6,#11);",
    "#143=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#52,0.,IFCBOOLEAN(.T.),#11);",
    "#144=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#55,$,$,#17);",
    "#145=IFCSURFACECURVESWEPTAREASOLID(#30,#13," ++ quarter ++ "#85);",
    "#146=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13," ++ quarter ++ "$);",
    "#147=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#52,0.,IFCNONNEGATIVELENGTHMEASURE(1.),#11);",
    // The reference is parallel to the tangent halfway along the rail.
    "#148=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13," ++ quarter ++ "#90);",
    "#90=IFCDIRECTION((-1.,1.001,0.));",
    // Rails off their surface: beside a cylinder, above a plane, and one that
    // leaves the surface only between its ends.
    "#91=IFCCYLINDRICALSURFACE(#13,2.01);",
    "#92=IFCPLANE(#15);",
    "#93=IFCCARTESIANPOINT((0.,2.));",
    "#94=IFCPOLYLINE((#53,#93));",
    "#95=IFCCYLINDRICALSURFACE(#13,-2.);",
    "#150=IFCSURFACECURVESWEPTAREASOLID(#30,#13," ++ quarter ++ "#91);",
    "#151=IFCSURFACECURVESWEPTAREASOLID(#30,#13," ++ quarter ++ "#92);",
    "#152=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#94,$,$,#81);",
    "#153=IFCSURFACECURVESWEPTAREASOLID(#30,#13," ++ quarter ++ "#95);",
    // A straight rail on a bilinear surface that is level at both ends and in
    // the middle, but rises to 0.1 at x = 0.25. The same bump 1e-4 wide, and as
    // an extruded polyline.
    "#200=IFCCARTESIANPOINT((0.,-1.,0.));#201=IFCCARTESIANPOINT((0.,1.,0.));",
    "#202=IFCCARTESIANPOINT((0.2,-1.,0.));#203=IFCCARTESIANPOINT((0.2,1.,0.));",
    "#204=IFCCARTESIANPOINT((0.25,-1.,0.1));#205=IFCCARTESIANPOINT((0.25,1.,0.1));",
    "#206=IFCCARTESIANPOINT((0.3,-1.,0.));#207=IFCCARTESIANPOINT((0.3,1.,0.));",
    "#208=IFCCARTESIANPOINT((1.,-1.,0.));#209=IFCCARTESIANPOINT((1.,1.,0.));",
    "#210=IFCBSPLINESURFACEWITHKNOTS(1,1,((#200,#201),(#202,#203),(#204,#205),(#206,#207),(#208,#209)),.UNSPECIFIED.,.F.,.F.,.F.,(2,1,1,1,2),(2,2),(0.,0.2,0.25,0.3,1.),(0.,1.),.UNSPECIFIED.);",
    "#211=IFCCARTESIANPOINT((0.24995,-1.,0.));#212=IFCCARTESIANPOINT((0.24995,1.,0.));",
    "#213=IFCCARTESIANPOINT((0.25005,-1.,0.));#214=IFCCARTESIANPOINT((0.25005,1.,0.));",
    "#215=IFCBSPLINESURFACEWITHKNOTS(1,1,((#200,#201),(#211,#212),(#204,#205),(#213,#214),(#208,#209)),.UNSPECIFIED.,.F.,.F.,.F.,(2,1,1,1,2),(2,2),(0.,0.24995,0.25,0.25005,1.),(0.,1.),.UNSPECIFIED.);",
    "#216=IFCPOLYLINE((#200,#202,#204,#206,#208));",
    "#217=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#216);",
    "#218=IFCSURFACEOFLINEAREXTRUSION(#217,#13,#79,2.);",
    "#219=IFCPOLYLINE((#200,#211,#204,#213,#208));",
    "#220=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#219);",
    "#221=IFCSURFACEOFLINEAREXTRUSION(#220,#13,#79,2.);",
    "#154=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#89,$,$,#210);",
    "#155=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#89,$,$,#215);",
    "#156=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#89,$,$,#218);",
    "#157=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#89,$,$,#221);",
    // The same rail on surfaces that tilt by 45 degrees and back, level again
    // at both ends and in the middle: between three knots, and as one quartic.
    "#230=IFCCARTESIANPOINT((0.25,-1.,-1.));#231=IFCCARTESIANPOINT((0.25,1.,1.));",
    "#232=IFCBSPLINESURFACEWITHKNOTS(1,1,((#200,#201),(#202,#203),(#230,#231),(#206,#207),(#208,#209)),.UNSPECIFIED.,.F.,.F.,.F.,(2,1,1,1,2),(2,2),(0.,0.2,0.25,0.3,1.),(0.,1.),.UNSPECIFIED.);",
    "#233=IFCCARTESIANPOINT((0.25,-1.,-4.));#234=IFCCARTESIANPOINT((0.25,1.,4.));",
    "#235=IFCCARTESIANPOINT((0.5,-1.,5.333333333333333));#236=IFCCARTESIANPOINT((0.5,1.,-5.333333333333333));",
    "#237=IFCCARTESIANPOINT((0.75,-1.,-4.));#238=IFCCARTESIANPOINT((0.75,1.,4.));",
    "#239=IFCBSPLINESURFACEWITHKNOTS(4,1,((#200,#201),(#233,#234),(#235,#236),(#237,#238),(#208,#209)),.UNSPECIFIED.,.F.,.F.,.F.,(5,5),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.);",
    "#137=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#89,$,$,#232);",
    "#138=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#89,$,$,#239);",
    // Along the crest itself, where the surface parts join, the rail lies on
    // all of them.
    "#222=IFCPOLYLINE((#204,#205));",
    "#135=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#222,$,$,#210);",
    "#136=IFCSURFACECURVESWEPTAREASOLID(#30,#13,#222,$,$,#218);",
    // Four straight spans of one spline.
    "#223=IFCBSPLINECURVEWITHKNOTS(1,(#50,#63,#64,#54,#56),.UNSPECIFIED.,.F.,.F.,(2,1,1,1,2),(0.,1.,2.,3.,4.),.UNSPECIFIED.);",
    "#161=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#223,$,$,#11);",
    // An ellipse so flat that no sample count can follow it.
    "#96=IFCELLIPSE(#51,3.,1.E-30);",
    "#160=IFCFIXEDREFERENCESWEPTAREASOLID(#30,#13,#96,$,$,#11);",
});

test "swept areas follow every directrix, trim and reference with a closed section loft" {
    var file = try @import("../parser/parser.zig").parseBytes(testing.allocator, test_solids, "swept.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The sections are symmetric about the directrix, so that the volume is
    // the area times the length of the curve.
    const area: f64 = 0.02;
    var work: Work = .{};
    const pi: f64 = std.math.pi;
    const span = 1 + std.math.asinh(@as(f64, 1)) / std.math.sqrt2;
    const half = @sqrt(@as(f64, 2));
    // The section stands on the normal of either slope, (2, 0, 1) or (-2, 0, 1).
    const crest = [2]f64{ 0.25 / @sqrt(@as(f64, 5)), 0.2 / @sqrt(@as(f64, 5)) };
    const roll = @sqrt(@as(f64, 0.0125));
    const Case = struct { u64, f64, V, V };
    for ([_]Case{
        .{ 100, area * pi, .{ 0, 0, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        .{ 101, area * pi, .{ 0, 0, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        .{ 102, area * pi, .{ 0, 0, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        .{ 103, area * pi / 2, .{ 1.95 / half, 0, -0.1 }, .{ 2.05, 2.05 / half, 0.1 } },
        .{ 104, 0.0104 * pi, .{ 0, 0, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        // Its centroid moves along z and towards the centre by 0.02.
        .{ 105, area * 1.98 * pi / 2, .{ 0, 0, -0.07 }, .{ 2.03, 2.03, 0.13 } },
        .{ 106, area * 2.02 * pi / 2, .{ 0, 0, -0.13 }, .{ 2.07, 2.07, 0.07 } },
        .{ 107, area * pi, .{ 10, 20, 29.9 }, .{ 12.05, 22.05, 30.1 } },
        .{ 108, area * 4 * pi, .{ -2.05, -2.05, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        .{ 109, area * 5, .{ 0, -0.05, -0.1 }, .{ 2.05, 3, 0.1 } },
        // The first segment alone.
        .{ 110, area * 2, .{ 0, -0.05, -0.1 }, .{ 2, 0.05, 0.1 } },
        .{ 121, area * 2, .{ 0, -0.05, -0.1 }, .{ 2, 0.05, 0.1 } },
        .{ 135, area * 2, .{ 0.25 - crest[0], -1, 0.1 - crest[1] }, .{ 0.25 + crest[0], 1, 0.1 + crest[1] } },
        .{ 136, area * 2, .{ 0.25 - crest[0], -1, 0.1 - crest[1] }, .{ 0.25 + crest[0], 1, 0.1 + crest[1] } },
        .{ 111, area * 2.5, .{ 1, -0.05, -0.1 }, .{ 2.05, 1.5, 0.1 } },
        .{ 112, area * 10, .{ -0.05, -0.05, -0.1 }, .{ 2.05, 3.05, 0.1 } },
        .{ 113, area * (3 + pi), .{ 0, -3, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        .{ 114, area * (1.5 + pi), .{ 0, -1.5, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        .{ 115, area * span, .{ 0, -0.05, -0.1 }, .{ 1.05, 1, 0.1 } },
        .{ 116, area * span / 2, .{ 0, -0.05, -0.1 }, .{ 0.75 + 0.05 / half, 0.25 + 0.05 / half, 0.1 } },
        // The perimeter of a 3 by 2 ellipse.
        .{ 117, area * 15.86543959, .{ -3.05, -2.05, -0.1 }, .{ 3.05, 2.05, 0.1 } },
        .{ 118, area * (2 + pi), .{ 0, -0.05, -0.1 }, .{ 3.05, 2.05, 0.1 } },
        .{ 119, area * 1, .{ -0.05, 1, -0.1 }, .{ 0.05, 2, 0.1 } },
        .{ 120, area * 3, .{ 2 - 0.15 / half, -3, -0.15 / half }, .{ 2 + 0.15 / half, 0, 0.15 / half } },
        .{ 122, 0.0056 * 3, .{ 1.95, -3, -0.1 }, .{ 2.05, 0, 0.1 } },
        .{ 123, area * 3, .{ 1.99, -3, -0.04 }, .{ 2.09, 0, 0.16 } },
        .{ 130, area * pi, .{ 0, 0, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        .{ 131, area * pi, .{ 0, 0, -0.05 }, .{ 2.1, 2.1, 0.05 } },
        .{ 132, area * pi, .{ 0, 0, -0.05 }, .{ 2.1, 2.1, 0.05 } },
        .{ 133, area * span, .{ 0, -0.1, -0.05 }, .{ 1.1, 1, 0.05 } },
        .{ 134, area, .{ 0, -0.15 / half, -roll }, .{ 1, 0.15 / half, roll } },
        .{ 137, area, .{ 0, -0.15 / half, -roll }, .{ 1, 0.15 / half, roll } },
        .{ 138, area, .{ 0, -0.15 / half, -roll }, .{ 1, 0.15 / half, roll } },
    }) |case| {
        errdefer std.debug.print("solid #{d}\n", .{case[0]});
        // A twisted section needs as many stations as its chord error is small.
        var quality = fine;
        if (case[0] == 134 or case[0] == 137 or case[0] == 138) quality.chord_error = 1e-4;
        const solid = try build(&file, a, file.byId(case[0]).?, quality, &work);
        try closed_mesh.expect(a, solid, case[1], case[2], case[3], 3e-5);
    }
    // Two mitred runs of four sides and two caps; four runs without caps.
    try testing.expectEqual(20, (try build(&file, a, file.byId(109).?, null, &work)).tris.len);
    try testing.expectEqual(32, (try build(&file, a, file.byId(112).?, null, &work)).tris.len);
    for ([_]u64{ 140, 141, 142, 143, 146, 147, 148, 150, 151, 152, 153, 154, 155, 156, 157 }) |id| for ([_]?Quality{ null, fine }) |quality| {
        errdefer std.debug.print("solid #{d}\n", .{id});
        try testing.expectError(invalid, build(&file, a, file.byId(id).?, quality, &work));
    };
    // A corner that also rolls the section, and a surface without a reader.
    for ([_]u64{ 144, 145 }) |id| try testing.expectError(unsupported, build(&file, a, file.byId(id).?, null, &work));
    // The segment limit, impossible counts and the work allowance.
    var coarse = fine;
    coarse.max_segments = 8;
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(115).?, coarse, &work));
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(160).?, fine, &work));
    try testing.expectError(invalid, build(&file, a, file.byId(160).?, null, &work));
    coarse.max_segments = 3;
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(161).?, coarse, &work));
    coarse.max_segments = 4;
    _ = try build(&file, a, file.byId(161).?, coarse, &work);
    // Coarse sections still see a roll that is gone by the middle.
    for ([_]u64{ 137, 138 }) |id| {
        var widest: f64 = 0;
        for ((try build(&file, a, file.byId(id).?, null, &work)).verts) |p| widest = @max(widest, @abs(p[1]));
        try testing.expect(widest > 0.1);
    }
    // Far more spline samples than stations. None is kept past that limit.
    const memory = try a.alloc(u8, 1 << 20);
    var bounded = std.heap.FixedBufferAllocator.init(memory);
    try testing.expectError(error.GeometryTooLarge, build(&file, bounded.allocator(), file.byId(115).?, .{ .chord_error = 1e-5, .max_angle = 0.00002, .max_segments = 200000 }, &work));
    var little = Work{ .remaining = 1000 };
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(133).?, fine, &little));
    const token = @import("work.zig").Cancellation.init(1);
    var cancelled = Work{ .cancellation = &token };
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(133).?, fine, &cancelled));
}

test "twisted surface-curve and fixed-reference sweeps alternate quad diagonals for accurate volume (#280)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: f64 = 5.0;
    const wide: f64 = 0.08;
    const thick: f64 = 0.05;
    const expected_vol = long * wide * thick;
    const default_quality = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };
    for ([_]f64{ 20.0, -20.0 }) |degrees| {
        for ([_]usize{ 4, 12, 36 }) |pieces| {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            try buf.appendSlice(
                a,
                "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');\n" ++
                    "FILE_NAME('twist.ifc','2026-01-01T00:00:00',(''),(''),'','','');\n" ++
                    "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
                    "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
                    "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n" ++
                    "#3=IFCUNITASSIGNMENT((#1,#2));\n" ++
                    "#4=IFCPROJECT('p',$,$,$,$,$,$,$,#3);\n" ++
                    "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.05,0.08);\n",
            );
            var next_id: usize = 10;
            const curve_pts = try a.alloc(usize, pieces + 1);
            const surf_lo = try a.alloc(usize, pieces + 1);
            const surf_hi = try a.alloc(usize, pieces + 1);
            for (0..pieces + 1) |k| {
                const frac = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(pieces));
                const angle = degrees * std.math.pi / 180.0 * frac;
                const x = long * frac;
                const cy = @cos(angle);
                const sy = @sin(angle);
                curve_pts[k] = next_id;
                try buf.print(a, "#{d}=IFCCARTESIANPOINT(({d:.9},0.,0.));\n", .{ next_id, x });
                next_id += 1;
                surf_hi[k] = next_id;
                try buf.print(a, "#{d}=IFCCARTESIANPOINT(({d:.9},{d:.9},{d:.9}));\n", .{ next_id, x, (wide / 2) * cy, (wide / 2) * sy });
                next_id += 1;
                surf_lo[k] = next_id;
                try buf.print(a, "#{d}=IFCCARTESIANPOINT(({d:.9},{d:.9},{d:.9}));\n", .{ next_id, x, -(wide / 2) * cy, -(wide / 2) * sy });
                next_id += 1;
            }
            const curve_id = next_id;
            next_id += 1;
            try buf.print(a, "#{d}=IFCBSPLINECURVEWITHKNOTS(1,(", .{curve_id});
            for (curve_pts, 0..) |id, k| {
                if (k != 0) try buf.append(a, ',');
                try buf.print(a, "#{d}", .{id});
            }
            try buf.appendSlice(a, "),.UNSPECIFIED.,.F.,.F.,(2");
            for (1..pieces) |_| try buf.appendSlice(a, ",1");
            try buf.appendSlice(a, ",2),(0.");
            for (1..pieces + 1) |k| try buf.print(a, ",{d}.", .{k});
            try buf.appendSlice(a, "),.UNSPECIFIED.);\n");

            const surf_id = next_id;
            next_id += 1;
            try buf.print(a, "#{d}=IFCBSPLINESURFACEWITHKNOTS(1,1,(", .{surf_id});
            for (0..pieces + 1) |k| {
                if (k != 0) try buf.append(a, ',');
                try buf.print(a, "(#{d},#{d})", .{ surf_hi[k], surf_lo[k] });
            }
            try buf.appendSlice(a, "),.UNSPECIFIED.,.F.,.F.,.F.,(2");
            for (1..pieces) |_| try buf.appendSlice(a, ",1");
            try buf.appendSlice(a, ",2),(2,2),(0.");
            for (1..pieces + 1) |k| try buf.print(a, ",{d}.", .{k});
            try buf.appendSlice(a, "),(0.,1.),.UNSPECIFIED.);\n");

            const solid_id = next_id;
            try buf.print(a, "#{d}=IFCSURFACECURVESWEPTAREASOLID(#5,$,#{d},$,$,#{d});\nENDSEC;\nEND-ISO-10303-21;\n", .{ solid_id, curve_id, surf_id });

            var file = try @import("../parser/parser.zig").parseBytes(testing.allocator, buf.items, "twist.ifc");
            defer file.deinit();
            var work: Work = .{};
            const solid = try build(&file, a, file.byId(solid_id).?, default_quality, &work);
            const metrics = try closed_mesh.measure(a, solid);
            // Zero extra triangles: 2 triangles per side quad + 2 per end cap.
            try testing.expectEqual(2 * solid.verts.len - 4, solid.tris.len);
            const rel_err = @abs(metrics.volume - expected_vol) / expected_vol;
            try testing.expect(rel_err < 1e-4);
        }
    }

    // Fixed-reference sweep along a 3D twisting curve (quarter-turn helix)
    // stays watertight with accurate volume.
    const helix_text = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
        "#3=IFCUNITASSIGNMENT((#1,#2));",
        "#4=IFCPROJECT('p',$,$,$,$,$,$,$,#3);",
        "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.05,0.08);",
        "#6=IFCDIRECTION((0.,0.,1.));",
        "#10=IFCCARTESIANPOINT((1.,0.,0.));",
        "#11=IFCCARTESIANPOINT((1.,0.55228475,0.33333333));",
        "#12=IFCCARTESIANPOINT((0.55228475,1.,0.66666667));",
        "#13=IFCCARTESIANPOINT((0.,1.,1.));",
        "#14=IFCBSPLINECURVEWITHKNOTS(3,(#10,#11,#12,#13),.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.);",
        "#15=IFCFIXEDREFERENCESWEPTAREASOLID(#5,$,#14,$,$,#6);",
    });
    var helix_file = try @import("../parser/parser.zig").parseBytes(testing.allocator, helix_text, "helix.ifc");
    defer helix_file.deinit();
    var work: Work = .{};
    const helix_solid = try build(&helix_file, a, helix_file.byId(15).?, fine, &work);
    const helix_metrics = try closed_mesh.measure(a, helix_solid);
    try testing.expectEqual(2 * helix_solid.verts.len - 4, helix_solid.tris.len);
    const path = try Path.read(&helix_file, a, &work, helix_file.byId(14).?);
    const arc_len = try path.pieces.items[0].length(&work, 1.0);
    try testing.expectApproxEqRel(arc_len * wide * thick, helix_metrics.volume, 5e-4);
}

test "hollow and reversing twisted sweeps avoid wall intersections and fold amplification (#280)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: f64 = 5.0;
    const wide: f64 = 0.08;
    const thick: f64 = 0.05;
    const default_quality = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };

    const Helper = struct {
        fn run(alloc: A, angles: []const f64, wall_t: ?f64, quality: Quality) !tax.Faceted {
            const pieces = angles.len - 1;
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            try buf.appendSlice(
                alloc,
                "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');\n" ++
                    "FILE_NAME('twist.ifc','2026-01-01T00:00:00',(''),(''),'','','');\n" ++
                    "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
                    "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
                    "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n" ++
                    "#3=IFCUNITASSIGNMENT((#1,#2));\n" ++
                    "#4=IFCPROJECT('p',$,$,$,$,$,$,$,#3);\n",
            );
            if (wall_t) |t| {
                try buf.print(alloc, "#5=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,0.05,0.08,{d:.6},$,$);\n", .{t});
            } else {
                try buf.appendSlice(alloc, "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.05,0.08);\n");
            }
            var next_id: usize = 10;
            const curve_pts = try alloc.alloc(usize, pieces + 1);
            const surf_lo = try alloc.alloc(usize, pieces + 1);
            const surf_hi = try alloc.alloc(usize, pieces + 1);
            for (angles, 0..) |deg, k| {
                const frac = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(pieces));
                const angle = deg * std.math.pi / 180.0;
                const x = long * frac;
                const cy = @cos(angle);
                const sy = @sin(angle);
                curve_pts[k] = next_id;
                try buf.print(alloc, "#{d}=IFCCARTESIANPOINT(({d:.9},0.,0.));\n", .{ next_id, x });
                next_id += 1;
                surf_hi[k] = next_id;
                try buf.print(alloc, "#{d}=IFCCARTESIANPOINT(({d:.9},{d:.9},{d:.9}));\n", .{ next_id, x, (wide / 2) * cy, (wide / 2) * sy });
                next_id += 1;
                surf_lo[k] = next_id;
                try buf.print(alloc, "#{d}=IFCCARTESIANPOINT(({d:.9},{d:.9},{d:.9}));\n", .{ next_id, x, -(wide / 2) * cy, -(wide / 2) * sy });
                next_id += 1;
            }
            const curve_id = next_id;
            next_id += 1;
            try buf.print(alloc, "#{d}=IFCBSPLINECURVEWITHKNOTS(1,(", .{curve_id});
            for (curve_pts, 0..) |id, k| {
                if (k != 0) try buf.append(alloc, ',');
                try buf.print(alloc, "#{d}", .{id});
            }
            try buf.appendSlice(alloc, "),.UNSPECIFIED.,.F.,.F.,(2");
            for (1..pieces) |_| try buf.appendSlice(alloc, ",1");
            try buf.appendSlice(alloc, ",2),(0.");
            for (1..pieces + 1) |k| try buf.print(alloc, ",{d}.", .{k});
            try buf.appendSlice(alloc, "),.UNSPECIFIED.);\n");

            const surf_id = next_id;
            next_id += 1;
            try buf.print(alloc, "#{d}=IFCBSPLINESURFACEWITHKNOTS(1,1,(", .{surf_id});
            for (0..pieces + 1) |k| {
                if (k != 0) try buf.append(alloc, ',');
                try buf.print(alloc, "(#{d},#{d})", .{ surf_hi[k], surf_lo[k] });
            }
            try buf.appendSlice(alloc, "),.UNSPECIFIED.,.F.,.F.,.F.,(2");
            for (1..pieces) |_| try buf.appendSlice(alloc, ",1");
            try buf.appendSlice(alloc, ",2),(2,2),(0.");
            for (1..pieces + 1) |k| try buf.print(alloc, ",{d}.", .{k});
            try buf.appendSlice(alloc, "),(0.,1.),.UNSPECIFIED.);\n");

            const solid_id = next_id;
            try buf.print(alloc, "#{d}=IFCSURFACECURVESWEPTAREASOLID(#5,$,#{d},$,$,#{d});\nENDSEC;\nEND-ISO-10303-21;\n", .{ solid_id, curve_id, surf_id });
            var file = try @import("../parser/parser.zig").parseBytes(testing.allocator, buf.items, "hollow.ifc");
            defer file.deinit();
            var work: Work = .{};
            return build(&file, alloc, file.byId(solid_id).?, quality, &work);
        }
    };

    // 1. 0.3 mm hollow bar twisting +/-20 deg over 36 pieces: zero inner/outer crossings and accurate volume.
    for ([_]f64{ -20.0, 20.0 }) |deg| {
        var angles: [37]f64 = undefined;
        for (&angles, 0..) |*slot, k| slot.* = deg * @as(f64, @floatFromInt(k)) / 36.0;
        const t = 0.0003;
        const expected = long * (wide * thick - (wide - 2 * t) * (thick - 2 * t));
        const solid = try Helper.run(a, &angles, t, default_quality);
        const metrics = try closed_mesh.measure(a, solid);
        try testing.expect(@abs(metrics.volume - expected) / expected < 1e-4);
        // Every span's 16 wall triangles (8 outer + 8 inner) must be intersection-free.
        const spans = (solid.verts.len / 8) - 1;
        for (0..spans) |s| {
            const strip = solid.tris[s * 16 ..][0..16];
            const along = vec.sub(solid.verts[(s + 1) * 8], solid.verts[s * 8]);
            try testing.expect(!try wall_check.cross(a, solid.verts, strip, along));
        }
    }

    // 2. Reversing twist (0, 1, 0 deg) over 2 pieces: both solid and 1 mm hollow stay near -0.005% error.
    const rev_angles = [_]f64{ 0.0, 1.0, 0.0 };
    for ([_]?f64{ null, 0.001 }) |wall_t| {
        const area = if (wall_t) |t| wide * thick - (wide - 2 * t) * (thick - 2 * t) else wide * thick;
        const expected = long * area;
        const solid = try Helper.run(a, &rev_angles, wall_t, default_quality);
        const metrics = try closed_mesh.measure(a, solid);
        try testing.expect(@abs(metrics.volume - expected) / expected < 2e-4);
        if (wall_t != null) {
            const spans = (solid.verts.len / 8) - 1;
            for (0..spans) |s| {
                const strip = solid.tris[s * 16 ..][0..16];
                const along = vec.sub(solid.verts[(s + 1) * 8], solid.verts[s * 8]);
                try testing.expect(!try wall_check.cross(a, solid.verts, strip, along));
            }
        }
    }

    // 3. Equal-span reversing twist [0, 0.5, 1, 0] deg via LPT balancing stays < 0.01% error.
    const rev3_angles = [_]f64{ 0.0, 0.5, 1.0, 0.0 };
    for ([_]?f64{ null, 0.001 }) |wall_t| {
        const area = if (wall_t) |t| wide * thick - (wide - 2 * t) * (thick - 2 * t) else wide * thick;
        const expected = long * area;
        const solid = try Helper.run(a, &rev3_angles, wall_t, default_quality);
        const metrics = try closed_mesh.measure(a, solid);
        try testing.expect(@abs(metrics.volume - expected) / expected < 1e-4);
    }

    // 4. Acute-corner clearance catches a razor-sharp 0.1 mm x 60 mm solid triangle.
    const acute_pts = [_]P{ .{ -0.00005, -0.03 }, .{ 0.00005, -0.03 }, .{ 0.0, 0.03 } };
    const acute_ends = [_]usize{3};
    const acute_section = Section{ .points = &acute_pts, .ends = &acute_ends, .reach = 0.03, .caps = &.{} };
    const acute_clearance = try sectionMinClearance(a, acute_section, 0.01);
    try testing.expect(acute_clearance < 1.1e-4 and acute_clearance > 9.0e-5);
}
