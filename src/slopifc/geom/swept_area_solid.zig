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
const Spline = @import("trimmed_surface.zig").Spline;
const tax = @import("taxonomy.zig");
const units = @import("../units.zig");
const diagnostics = @import("diagnostics.zig");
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
    return item.isType("IFCFIXEDREFERENCESWEPTAREASOLID") or item.isType("IFCSURFACECURVESWEPTAREASOLID");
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
            var reader = curves.Reader{ .file = self.file, .a = self.a, .angle_scale = angle, .indexed_angle = angle };
            const curve = reader.read(e) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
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

/// The direction that the section's x axis follows, and how far the directrix
/// point that it belongs to lies from the reference surface.
const Direction = struct { along: V, off: f64 };

const Reference = union(enum) {
    fixed: V,
    plane: struct { origin: V, normal: V },
    cylinder: struct { origin: V, axis: V, radius: f64 },
    extrusion: struct { path: Path, direction: V, frame: mapping.Mat4, inverse: mapping.Mat4 },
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
            return .{ .extrusion = .{
                .path = try Path.read(file, a, work, file.refAt(profile, 2) orelse return invalid),
                .direction = mapping.strictPlacementDirection(file, surface, 2, 3, @splat(0)) orelse return invalid,
                .frame = frame,
                .inverse = frame.invertOrthonormal(),
            } };
        }
        return .{ .spline = try Spline.read(file, a, work, surface) };
    }

    fn at(self: Reference, point: V) Error!Direction {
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
                const steps = 32;
                try s.path.work.spend(@as(u64, s.path.pieces.items.len + 5) * steps * 32);
                var best: struct { piece: Piece, t: f64, distance: f64 } = .{ .piece = undefined, .t = 0, .distance = std.math.inf(f64) };
                for (s.path.pieces.items) |piece| for (0..steps + 1) |k| {
                    const t = @as(f64, @floatFromInt(k)) / steps;
                    const distance = across(piece, t, p, s.direction);
                    if (distance < best.distance) best = .{ .piece = piece, .t = t, .distance = distance };
                };
                if (!std.math.isFinite(best.distance)) return invalid;
                var lo = @max(0, best.t - 1.0 / @as(f64, steps));
                var hi = @min(1, best.t + 1.0 / @as(f64, steps));
                for (0..80) |_| {
                    const left = lo + (hi - lo) * 0.382;
                    const right = lo + (hi - lo) * 0.618;
                    if (across(best.piece, left, p, s.direction) < across(best.piece, right, p, s.direction)) hi = right else lo = left;
                }
                const t = (lo + hi) / 2;
                return .{ .along = s.frame.transformVec(vec.cross(best.piece.at(t).tangent, s.direction)), .off = @min(best.distance, across(best.piece, t, p, s.direction)) };
            },
            .spline => |s| {
                const hit = try s.locate(point, null, 0);
                if (!std.math.isFinite(hit.distance)) return invalid;
                const sample = s.at(hit.uv);
                return .{ .along = vec.cross(sample.du, sample.dv), .off = hit.distance };
            },
        }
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
        const derived = profile.isType("IFCDERIVEDPROFILEDEF");
        const base = if (derived) file.refAt(profile, 2) orelse return invalid else profile;
        const transform = if (derived) mapping.derivedProfileTransform(file, base, profile) orelse return unsupported else mapping.Mat4.identity();
        const rings = try mapping.taperedProfileRings(file, a, base, quality);
        var points: std.ArrayListUnmanaged(P) = .empty;
        const ends = try a.alloc(usize, rings.len);
        var reach: f64 = 0;
        var count: usize = 0;
        for (rings) |ring| count += ring.len;
        if (count > max_section) return error.GeometryTooLarge;
        for (rings, ends, 0..) |ring, *end, i| {
            if (ring.len < 3) return invalid;
            for (ring) |*p| {
                const q = transform.transformPoint(.{ p[0], p[1], 0 });
                if (!std.math.isFinite(q[0] + q[1])) return invalid;
                p.* = .{ q[0], q[1] };
                reach = @max(reach, vec.length2(p.*));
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
pub noinline fn build(file: *const File, a: A, item: Entity, quality: ?Quality, work: *Work, issues: ?*diagnostics.Issues) !tax.Faceted {
    const directrix = file.refAt(item, 2) orelse return invalid;
    var path = try Path.read(file, a, work, directrix);
    var range = [2]f64{ 0, @floatFromInt(path.pieces.items.len) };
    if (normalizedRails(file, item)) {
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, item.id);
    } else for (&range, 3..) |*bound, i| {
        const value = item.valueAt(i) orelse return invalid;
        if (value != .omitted) bound.* = try path.locate(value);
    }
    try path.trim(range);

    const section = try Section.read(file, a, file.refAt(item, 0) orelse return invalid, quality);
    const position = try placement(file, item, 1);
    var loft = Loft{ .file = file, .a = a, .work = work, .reference = try Reference.read(file, a, work, item), .quality = quality, .reach = section.reach };
    try loft.follow(path);

    const stations = loft.stations.items;
    const n = section.points.len;
    if (n > max_vertices / stations.len) return error.GeometryTooLarge;
    const verts = try a.alloc(V, n * stations.len);
    for (stations, 0..) |station, i| try outline(station, section, verts[i * n ..][0..n]);
    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    const spans = if (loft.closed) stations.len else stations.len - 1;
    try tris.ensureTotalCapacity(a, 2 * n * spans + 2 * section.caps.len);
    for (0..spans) |i| {
        const from: u32 = @intCast(i * n);
        const to: u32 = @intCast((i + 1) % stations.len * n);
        var first: usize = 0;
        for (section.ends) |end| {
            for (first..end) |k| {
                const j: u32 = @intCast(k);
                const next: u32 = @intCast(if (k + 1 == end) first else k + 1);
                // A section that reaches past a bend's centre runs backwards.
                if (!(vec.dot(vec.sub(verts[to + j], verts[from + j]), stations[i].out.z) > 0)) return unsupported;
                tris.appendAssumeCapacity(.{ from + j, from + next, to + next });
                tris.appendAssumeCapacity(.{ from + j, to + next, to + j });
            }
            first = end;
        }
    }
    if (!loft.closed) {
        const last: u32 = @intCast((stations.len - 1) * n);
        for (section.caps) |t| tris.appendAssumeCapacity(.{ t[0], t[2], t[1] });
        for (section.caps) |t| tris.appendAssumeCapacity(.{ last + t[0], last + t[1], last + t[2] });
    }
    for (verts) |*p| p.* = position.transformPoint(p.*);
    return .{ .verts = verts, .tris = tris.items, .verts_are_welded = true };
}

/// IFC counts the segments of a polyline: its parameter runs from 0 to n - 1,
/// so 0 to 1 is the first segment. Some writers mean the whole rail by it. A
/// single such solid is valid and stays as it reads. The writer gives itself
/// away only if every polyline rail of the file has these same parameters,
/// over several rails whose further points no solid would ever use.
fn normalizedRails(file: *const File, item: Entity) bool {
    if (!(unitRail(file, item) orelse return false)) return false;
    var first: ?u64 = null;
    var several = false;
    var remaining: usize = 256;
    for ([_][]const u8{ "IFCSURFACECURVESWEPTAREASOLID", "IFCFIXEDREFERENCESWEPTAREASOLID" }) |name| {
        var solids = file.byType(name);
        while (solids.next()) |solid| {
            if (remaining == 0) return several;
            remaining -= 1;
            if (!(unitRail(file, solid) orelse continue)) return false;
            const rail = solid.refIdAt(2).?;
            if (first == null) first = rail;
            if (first.? != rail) several = true;
        }
    }
    return several;
}

/// Does the solid sweep a polyline of several segments with the plain
/// parameters 0 and 1? Null for any other rail.
fn unitRail(file: *const File, solid: Entity) ?bool {
    const rail = file.refAt(solid, 2) orelse return null;
    if (!rail.isType("IFCPOLYLINE") or (rail.listAt(0) orelse return null).len < 3) return null;
    for (3..5, [_]f64{ 0, 1 }) |i, want| {
        const value = solid.valueAt(i) orelse return null;
        if (value == .typed_wrapper or value.asReal() != want) return false;
    }
    return true;
}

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

    fn frame(self: *Loft, piece: Piece, t: f64) Error!Frame {
        // A corner of a polygonal reference surface has no normal of its own.
        // Take it just inside each of the two pieces that meet there.
        const inside = if (piece.shape == .line) std.math.clamp(t, 1e-3, 1 - 1e-3) else t;
        try self.work.spend(32);
        const direction = try self.reference.at(piece.at(inside).point);
        if (!(direction.off <= self.tolerance)) return invalid;
        return Frame.init(piece.at(t).tangent, direction.along);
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
            var in = try self.frame(piece, 0);
            if (i == 0) {
                try self.stations.append(self.a, .{ .point = start, .in = in, .out = in });
            } else {
                const joint = &self.stations.items[self.stations.items.len - 1];
                if (vec.distance(joint.point, piece.at(0).point) > gap) return invalid;
                joint.out = in;
            }
            self.count = @min(max_stations, self.stations.items.len + segments);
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
                    for (1..count) |k| try parameters.append(self.a, @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(count)));
                },
                .spline => |spline| {
                    try spline.curve.divide(self.a, self.work, &parameters, piece.from, piece.to, .{
                        .turn = turn,
                        .sagitta = chord,
                        .offset = self.reach,
                        .count = segments - 1,
                    });
                    for (parameters.items) |*u| u.* = (u.* - piece.from) / (piece.to - piece.from);
                },
            }
            try parameters.append(self.a, 1);
            var from: f64 = 0;
            for (parameters.items) |to| {
                const next = try self.frame(piece, to);
                // Nothing turns a section on a straight run with one normal.
                const steady = piece.shape == .line and (self.reference == .fixed or self.reference == .plane);
                if (!steady) try self.twist(piece, from, in, to, next, 0);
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

    /// Add stations until the section turns little between two of them, as a
    /// rail can roll it without bending, and check the surface between them. A
    /// reference that the tangent passes through flips the section over there,
    /// at any distance.
    fn twist(self: *Loft, piece: Piece, lo: f64, a: Frame, hi: f64, b: Frame, depth: usize) Error!void {
        const mid = (lo + hi) / 2;
        const m = try self.frame(piece, mid);
        if (a.turn(m) + m.turn(b) <= self.turn and a.roll(m) + m.roll(b) <= self.roll) return;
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
        .{ 130, area * pi, .{ 0, 0, -0.1 }, .{ 2.05, 2.05, 0.1 } },
        .{ 131, area * pi, .{ 0, 0, -0.05 }, .{ 2.1, 2.1, 0.05 } },
        .{ 132, area * pi, .{ 0, 0, -0.05 }, .{ 2.1, 2.1, 0.05 } },
        .{ 133, area * span, .{ 0, -0.1, -0.05 }, .{ 1.1, 1, 0.05 } },
        .{ 134, area, .{ 0, -0.15 / half, -roll }, .{ 1, 0.15 / half, roll } },
    }) |case| {
        errdefer std.debug.print("solid #{d}\n", .{case[0]});
        var issues: diagnostics.Issues = .{};
        // A twisted section needs as many stations as its chord error is small.
        var quality = fine;
        if (case[0] == 134) quality.chord_error = 1e-4;
        const solid = try build(&file, a, file.byId(case[0]).?, quality, &work, &issues);
        try testing.expectEqual(0, issues.bits);
        try closed_mesh.expect(a, solid, case[1], case[2], case[3], 3e-5);
    }
    // Two mitred runs of four sides and two caps; four runs without caps.
    try testing.expectEqual(20, (try build(&file, a, file.byId(109).?, null, &work, null)).tris.len);
    try testing.expectEqual(32, (try build(&file, a, file.byId(112).?, null, &work, null)).tris.len);
    for ([_]u64{ 140, 141, 142, 143, 146, 147, 148, 150, 151, 152, 153 }) |id| for ([_]?Quality{ null, fine }) |quality| {
        errdefer std.debug.print("solid #{d}\n", .{id});
        try testing.expectError(invalid, build(&file, a, file.byId(id).?, quality, &work, null));
    };
    // A corner that also rolls the section, and a surface without a reader.
    for ([_]u64{ 144, 145 }) |id| try testing.expectError(unsupported, build(&file, a, file.byId(id).?, null, &work, null));
    // The segment limit, impossible counts and the work allowance.
    var coarse = fine;
    coarse.max_segments = 8;
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(115).?, coarse, &work, null));
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(160).?, fine, &work, null));
    try testing.expectError(invalid, build(&file, a, file.byId(160).?, null, &work, null));
    var little = Work{ .remaining = 1000 };
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(133).?, fine, &little, null));
    const token = @import("work.zig").Cancellation.init(1);
    var cancelled = Work{ .cancellation = &token };
    try testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(133).?, fine, &cancelled, null));
}

test "polyline rails count segments unless a whole file normalizes them" {
    const records = [_][]const u8{
        "#1=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.1);",
        "#2=IFCCARTESIANPOINT((0.,0.,0.));",
        "#3=IFCCARTESIANPOINT((2.,0.,0.));",
        "#4=IFCCARTESIANPOINT((2.,3.,0.));",
        "#5=IFCDIRECTION((0.,0.,1.));",
        "#6=IFCPOLYLINE((#2,#3,#4));",
        "#7=IFCPOLYLINE((#4,#3,#2));",
        "#8=IFCPOLYLINE((#2,#3));",
        "#10=IFCFIXEDREFERENCESWEPTAREASOLID(#1,$,#6,0.,1.,#5);",
        "#11=IFCFIXEDREFERENCESWEPTAREASOLID(#1,$,#8,0.,1.,#5);",
    };
    const second = "#12=IFCFIXEDREFERENCESWEPTAREASOLID(#1,$,#7,0.,1.,#5);";
    // Another solid on the first rail, and one that uses its second segment.
    const same = "#13=IFCFIXEDREFERENCESWEPTAREASOLID(#1,$,#6,0.,1.,#5);";
    const beyond = "#13=IFCFIXEDREFERENCESWEPTAREASOLID(#1,$,#6,1.,2.,#5);";
    const typed = "#13=IFCFIXEDREFERENCESWEPTAREASOLID(#1,$,#6,IFCPARAMETERVALUE(0.),IFCPARAMETERVALUE(1.),#5);";
    const document = @import("../testing/step_fixture.zig").document;
    inline for (.{
        .{ &records, 2.0 },
        .{ &(records ++ [_][]const u8{same}), 2.0 },
        .{ &(records ++ [_][]const u8{second}), 5.0 },
        .{ &(records ++ [_][]const u8{ second, beyond }), 2.0 },
        .{ &(records ++ [_][]const u8{ second, typed }), 2.0 },
    }) |case| {
        var file = try @import("../parser/parser.zig").parseBytes(testing.allocator, document("IFC4", case[0]), "rails.ifc");
        defer file.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const whole = case[1] == 5.0;
        var work: Work = .{};
        var issues: diagnostics.Issues = .{};
        const solid = try build(&file, a, file.byId(10).?, null, &work, &issues);
        try closed_mesh.expect(a, solid, 0.02 * case[1], .{ 0, -0.05, -0.1 }, if (whole) .{ 2.05, 3, 0.1 } else .{ 2, 0.05, 0.1 }, 1e-9);
        try testing.expectEqual(whole, issues.has(.invalid_geometry));
    }
}
