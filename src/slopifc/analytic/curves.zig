//! Source-exact curves. Never call a renderer, sampler or circle fitter here.
const std = @import("std");
const t = @import("types.zig");
const vec = @import("../geom/vec.zig");
const mapping = @import("../geom/mapping.zig");
const File = @import("../parser/ifc_file.zig").IfcFile;
const E = @import("../parser/entity_instance.zig").EntityInstance;
const Value = @import("../parser/entity_instance.zig").ArgumentValue;
const V3 = t.V3;
pub const Error = error{ OutOfMemory, Malformed, Unsupported, Missing, Cycle, DepthLimit, Ambiguous, TooLarge };
pub const Mat = mapping.Mat4;
pub fn number(e: E, i: usize) Error!f64 {
    const n = (e.valueAt(i) orelse return error.Malformed).asReal() orelse return error.Malformed;
    if (!std.math.isFinite(n)) return error.Malformed;
    return n;
}
pub fn boolean(e: E, i: usize) Error!bool {
    const s = e.enumAt(i) orelse return error.Malformed;
    if (std.ascii.eqlIgnoreCase(s, ".T.")) return true;
    if (std.ascii.eqlIgnoreCase(s, ".F.")) return false;
    return error.Malformed;
}
pub fn ref(file: *const File, e: E, i: usize) Error!E {
    return file.byId(e.refIdAt(i) orelse return error.Malformed) orelse error.Missing;
}
pub fn point(file: *const File, id: u64) Error!V3 {
    const e = file.byId(id) orelse return error.Missing;
    if (!e.isType("IFCCARTESIANPOINT")) return error.Malformed;
    const p = file.cartesianPointAt(id) orelse return error.Malformed;
    if (p.n != 2 and p.n != 3) return error.Malformed;
    for (p.c) |v| if (!std.math.isFinite(v)) return error.Malformed;
    return p.c;
}
/// The references in the only attribute of a face or a loop. A file parsed in
/// full holds them in columns. One projected from the record index leaves them
/// in the source, and then they are read into `a`.
pub fn refList(file: *const File, a: std.mem.Allocator, e: E) Error![]const u64 {
    if (file.polyLoopAt(e.id) orelse file.faceBoundRefsAt(e.id)) |ids| return ids;
    var ids: std.ArrayListUnmanaged(u64) = .empty;
    if (e.args.len == 0) {
        const cursor = file.cursorById(e.id) orelse return error.Malformed;
        var refs = cursor.refListAt(0) catch return error.Malformed;
        while (refs.next() catch return error.Malformed) |id| try ids.append(a, id);
    } else for (e.listAt(0) orelse return error.Malformed) |member| {
        try ids.append(a, member.value.asRef() orelse return error.Malformed);
    }
    return ids.items;
}
pub fn direction(file: *const File, e: E) Error!V3 {
    _ = file;
    if (!e.isType("IFCDIRECTION")) return error.Malformed;
    const ratios = e.listAt(0) orelse return error.Malformed;
    if (ratios.len != 2 and ratios.len != 3) return error.Malformed;
    var p: V3 = .{ 0, 0, 0 };
    for (ratios, 0..) |v, i| p[i] = v.value.asReal() orelse return error.Malformed;
    for (p) |v| if (!std.math.isFinite(v)) return error.Malformed;
    return vec.normalize(p) orelse error.Malformed;
}
pub fn position(file: *const File, e: E, i: usize) Error!Mat {
    const v = e.valueAt(i) orelse return error.Malformed;
    if (v == .omitted) return Mat.identity();
    return mapping.strictAxisPlacementTransform(file, v.asRef() orelse return error.Malformed) orelse error.Malformed;
}
pub fn line(a: V3, b: V3) t.Segment {
    return .{ .type = .line, .a = a, .b = b };
}
pub fn at(s: t.Segment, end: bool) V3 {
    if (s.type == .line) return if (end) s.b.? else s.a.?;
    if (s.type == .polyline) return if (end) s.points[s.points.len - 1] else s.points[0];
    const angle = s.start + if (end) s.sweep else @as(f64, 0);
    const x = vec.scale(s.x_axis.?, s.radius.? * @cos(angle));
    const y = vec.scale(vec.cross(s.normal.?, s.x_axis.?), (s.radius_y orelse s.radius.?) * @sin(angle));
    return vec.add(s.centre.?, vec.add(x, y));
}
/// Local feature-relative authoring tolerance, plus f64 cancellation at the
/// coordinate magnitude. Translating a small feature must not hide a real gap.
pub fn lengthTolerance(points: []const V3, feature: f64) f64 {
    // An overflowed span must never turn a rejection threshold into infinity.
    if (!std.math.isFinite(feature)) return 0;
    var magnitude: f64 = 0;
    for (points) |p| for (p) |v| {
        magnitude = @max(magnitude, @abs(v));
    };
    return 1e-7 * feature + 64 * std.math.floatEps(f64) * magnitude;
}
pub fn closureTolerance(segments: []const t.Segment) f64 {
    if (segments.len == 0) return 0;
    const origin = at(segments[0], false);
    var feature: f64 = 0;
    var tolerance: f64 = 0;
    for (segments) |s| {
        const ends = [_]V3{ at(s, false), at(s, true) };
        for (ends) |p| feature = @max(feature, vec.distance(origin, p));
        for (s.points) |p| feature = @max(feature, vec.distance(origin, p));
        feature = @max(feature, 2 * @max(s.radius orelse 0, s.radius_y orelse 0));
        tolerance = @max(tolerance, lengthTolerance(&ends, 0));
    }
    return lengthTolerance(&.{}, feature) + tolerance;
}
pub fn closed(segments: []const t.Segment) bool {
    if (segments.len == 0) return false;
    const tolerance = closureTolerance(segments);
    for (segments, 0..) |s, i| if (vec.distance(at(s, true), at(segments[(i + 1) % segments.len], false)) > tolerance) return false;
    return true;
}
pub fn reverse(a: std.mem.Allocator, curve: t.Curve) Error!t.Curve {
    const out = try a.dupe(t.Segment, curve.segments);
    std.mem.reverse(t.Segment, out);
    for (out) |*s| switch (s.type) {
        .line => {
            const p = s.a;
            s.a = s.b;
            s.b = p;
        },
        .polyline => {
            const p = try a.dupe(V3, s.points);
            std.mem.reverse(V3, p);
            s.points = p;
        },
        else => {
            s.start += s.sweep;
            s.sweep = -s.sweep;
        },
    };
    const spans = try a.dupe(f64, curve.parameter_spans);
    std.mem.reverse(f64, spans);
    return .{ .segments = out, .closed = curve.closed, .parameter_spans = spans };
}
/// Affine conics are exact only when the transformed principal axes stay
/// orthogonal. Reject sheared/rotated nonuniform cases rather than refitting.
pub fn transform(a: std.mem.Allocator, curve: t.Curve, mat: Mat) Error!t.Curve {
    const out = try a.dupe(t.Segment, curve.segments);
    for (out) |*s| switch (s.type) {
        .line => {
            s.a = mat.transformPoint(s.a.?);
            s.b = mat.transformPoint(s.b.?);
        },
        .polyline => {
            const points = try a.alloc(V3, s.points.len);
            for (s.points, points) |p, *q| q.* = mat.transformPoint(p);
            s.points = points;
        },
        else => {
            const x = mat.transformVec(s.x_axis.?);
            const y = mat.transformVec(vec.cross(s.normal.?, s.x_axis.?));
            const lx = vec.length(x);
            const ly = vec.length(y);
            if (lx < 1e-14 or ly < 1e-14 or @abs(vec.dot(x, y)) > 1e-10 * lx * ly) return error.Unsupported;
            s.centre = mat.transformPoint(s.centre.?);
            s.x_axis = vec.scale(x, 1 / lx);
            // Cross transformed axes preserves the curve sense under reflection.
            s.normal = vec.normalize(vec.cross(x, y)) orelse return error.Malformed;
            const ry = (s.radius_y orelse s.radius.?) * ly;
            s.radius = s.radius.? * lx;
            // A few dozen composed f64 rotations can perturb independent
            // lengths by ulps. 1e-12 relative leaves ample rounding headroom
            // while preserving nonuniform scales above that threshold.
            if (s.type != .ellipse and @abs(s.radius.? - ry) <= 1e-12 * @max(s.radius.?, ry)) {
                // Keep the v1 JSON field for binding parity, but expose only
                // one canonical radius value on both axes.
                s.radius_y = s.radius;
            } else {
                s.radius_y = ry;
                s.type = .ellipse;
            }
        },
    };
    return .{ .segments = out, .closed = curve.closed, .parameter_spans = curve.parameter_spans };
}
pub const Reader = struct {
    file: *const File,
    a: std.mem.Allocator,
    angle_scale: ?f64,
    /// Radians per parameter of an arc in an indexed curve, if the caller
    /// needs its domain. The schema does not define one.
    indexed_angle: ?f64 = null,
    /// Lines and arcs that may still be read into memory.
    pieces: usize = std.math.maxInt(usize),
    path: [32]u64 = undefined,
    /// The entity whose points `points` holds, or zero.
    point_list: u64 = 0,
    points: []const V3 = &.{},
    pub fn read(self: *Reader, e: E) Error!t.Curve {
        return self.readAt(e, 0);
    }
    /// The points of an IFCCARTESIANPOINTLIST2D or 3D. Curves often share one
    /// list, so the last one is kept.
    fn listedPoints(self: *Reader, list: E) Error![]const V3 {
        if (self.point_list == list.id) return self.points;
        const flat = list.isType("IFCCARTESIANPOINTLIST2D");
        if (!flat and !list.isType("IFCCARTESIANPOINTLIST3D")) return error.Malformed;
        var points: std.ArrayListUnmanaged(V3) = .empty;
        if (list.args.len == 0) {
            // Projected from the record index: the list is still in the source.
            const cursor = self.file.cursorById(list.id) orelse return error.Malformed;
            var rows = cursor.cartesianPointList3DCoordinates() orelse return error.Malformed;
            while (rows.next()) |p| {
                for (p) |v| if (!std.math.isFinite(v)) return error.Malformed;
                try points.append(self.a, p);
            }
            if (rows.discarded) return error.Malformed;
        } else for (list.listAt(0) orelse return error.Malformed) |row| {
            try points.append(self.a, try listed(row, if (flat) 2 else 3));
        }
        self.point_list = list.id;
        self.points = points.items;
        return self.points;
    }
    fn reserve(self: *Reader, count: usize) Error!void {
        if (count > self.pieces) return error.TooLarge;
        self.pieces -= count;
    }
    fn readAt(self: *Reader, e: E, depth: usize) Error!t.Curve {
        if (depth == self.path.len) return error.DepthLimit;
        for (self.path[0..depth]) |id| if (id == e.id) return error.Cycle;
        self.path[depth] = e.id;
        var out: std.ArrayListUnmanaged(t.Segment) = .empty;
        var spans: std.ArrayListUnmanaged(f64) = .empty;
        var known_domain = true;
        if (e.isType("IFCPOLYLINE")) {
            const refs = e.listAt(0) orelse return error.Malformed;
            if (refs.len < 2) return error.Malformed;
            try self.reserve(refs.len - 1);
            const pts = try self.a.alloc(V3, refs.len);
            for (refs, pts) |r, *p| p.* = try point(self.file, r.value.asRef() orelse return error.Malformed);
            try out.append(self.a, .{ .type = .polyline, .points = pts });
            try spans.append(self.a, @floatFromInt(pts.len - 1));
        } else if (e.isType("IFCCIRCLE") or e.isType("IFCELLIPSE")) {
            const mat = try position(self.file, e, 0);
            const r = try number(e, 1);
            const ry = if (e.isType("IFCELLIPSE")) try number(e, 2) else r;
            if (r <= 0 or ry <= 0) return error.Malformed;
            const seed = try self.a.alloc(t.Segment, 1);
            seed[0] = .{ .type = if (e.isType("IFCCIRCLE")) .circle else .ellipse, .centre = .{ 0, 0, 0 }, .normal = .{ 0, 0, 1 }, .x_axis = .{ 1, 0, 0 }, .radius = r, .radius_y = ry, .sweep = std.math.tau };
            const domain = if (self.angle_scale) |factor| blk: {
                const values = try self.a.alloc(f64, 1);
                values[0] = std.math.tau / factor;
                break :blk values;
            } else &.{};
            return transform(self.a, .{ .segments = seed, .closed = true, .parameter_spans = domain }, mat);
        } else if (e.isType("IFCTRIMMEDCURVE")) {
            const basis = try ref(self.file, e, 0);
            const sense = try boolean(e, 3);
            const master = e.enumAt(4) orelse return error.Malformed;
            if (basis.isType("IFCLINE")) {
                const p = try point(self.file, (try ref(self.file, basis, 0)).id);
                const vector = try ref(self.file, basis, 1);
                if (!vector.isType("IFCVECTOR")) return error.Malformed;
                const v = vec.scale(try direction(self.file, try ref(self.file, vector, 0)), try number(vector, 1));
                const t0 = try self.trimLine(e, 1, master, p, v);
                const t1 = try self.trimLine(e, 2, master, p, v);
                if ((sense and t1 < t0) or (!sense and t1 > t0)) return error.Malformed;
                try out.append(self.a, line(vec.add(p, vec.scale(v, t0)), vec.add(p, vec.scale(v, t1))));
                try spans.append(self.a, @abs(t1 - t0));
            } else {
                var curve = try self.readAt(basis, depth + 1);
                if (curve.segments.len != 1 or (curve.segments[0].type != .circle and curve.segments[0].type != .ellipse)) return error.Unsupported;
                const s = &@constCast(curve.segments)[0];
                const start = try self.trimAngle(e, 1, master, s.*);
                const end = try self.trimAngle(e, 2, master, s.*);
                var sweep = @mod(end - start, std.math.tau);
                if (sense) {
                    if (sweep < 1e-14) sweep = std.math.tau;
                } else {
                    sweep -= std.math.tau;
                }
                s.start = start;
                s.sweep = sweep;
                if (s.type == .circle) s.type = .arc;
                if (self.angle_scale) |factor| {
                    const domain = try self.a.alloc(f64, 1);
                    domain[0] = @abs(sweep) / factor;
                    curve.parameter_spans = domain;
                } else curve.parameter_spans = &.{};
                curve.closed = @abs(@abs(sweep) - std.math.tau) < 1e-12;
                return curve;
            }
        } else if (e.isType("IFCCOMPOSITECURVE")) {
            const refs = e.listAt(0) orelse return error.Malformed;
            if (refs.len == 0) return error.Malformed;
            for (refs) |r| {
                try self.reserve(1);
                const segment = self.file.byId(r.value.asRef() orelse return error.Malformed) orelse return error.Missing;
                if (!segment.isType("IFCCOMPOSITECURVESEGMENT")) return error.Unsupported;
                var curve = try self.readAt(try ref(self.file, segment, 2), depth + 1);
                if (!try boolean(segment, 1)) curve = try reverse(self.a, curve);
                try out.appendSlice(self.a, curve.segments);
                if (curve.parameter_spans.len != curve.segments.len) known_domain = false;
                try spans.appendSlice(self.a, curve.parameter_spans);
            }
        } else if (e.isType("IFCINDEXEDPOLYCURVE")) {
            known_domain = self.indexed_angle != null;
            const list = try ref(self.file, e, 0);
            const rows = try self.listedPoints(list);
            if (rows.len < 2) return error.Malformed;
            const segments = e.valueAt(1) orelse return error.Malformed;
            if (segments == .omitted) {
                try self.reserve(rows.len - 1);
                try out.append(self.a, .{ .type = .polyline, .points = rows });
                try spans.append(self.a, @floatFromInt(rows.len - 1));
            } else for (segments.asList() orelse return error.Malformed) |v| {
                const wrap = switch (v.value) {
                    .typed_wrapper => |w| w,
                    else => return error.Malformed,
                };
                if (wrap.inner.len != 1) return error.Malformed;
                const indices = wrap.inner[0].value.asList() orelse return error.Malformed;
                if (indices.len < 2) return error.Malformed;
                // The list may hold more points than this curve uses.
                const is_arc = std.ascii.eqlIgnoreCase(wrap.name, "IFCARCINDEX");
                if (is_arc and indices.len != 3) return error.Malformed;
                try self.reserve(if (is_arc) 1 else indices.len - 1);
                const pts = try self.a.alloc(V3, indices.len);
                for (indices, pts) |index, *p| {
                    const n = switch (index.value) {
                        .integer => |n| n,
                        else => return error.Malformed,
                    };
                    if (n < 1 or n > rows.len) return error.Malformed;
                    p.* = rows[@intCast(n - 1)];
                }
                if (is_arc) {
                    const arc = try threePointArc(pts[0], pts[1], pts[2]);
                    try out.append(self.a, arc);
                    if (self.indexed_angle) |unit| try spans.append(self.a, arc.sweep / unit);
                } else if (std.ascii.eqlIgnoreCase(wrap.name, "IFCLINEINDEX")) {
                    try out.append(self.a, .{ .type = .polyline, .points = pts });
                    try spans.append(self.a, @floatFromInt(pts.len - 1));
                } else return error.Unsupported;
            }
        } else return error.Unsupported;
        if (out.items.len == 0) return error.Malformed;
        return .{ .segments = out.items, .closed = closed(out.items), .parameter_spans = if (known_domain) spans.items else &.{} };
    }
    fn trimValue(self: *Reader, e: E, i: usize, master: []const u8) Error!Value {
        _ = self;
        const values = e.listAt(i) orelse return error.Malformed;
        var param: ?Value = null;
        var cart: ?Value = null;
        for (values) |arg| switch (arg.value) {
            .ref_ => {
                if (cart != null) return error.Ambiguous;
                cart = arg.value;
            },
            .typed_wrapper => |w| {
                if (!std.ascii.eqlIgnoreCase(w.name, "IFCPARAMETERVALUE") or w.inner.len != 1 or param != null) return error.Malformed;
                param = w.inner[0].value;
            },
            else => return error.Malformed,
        };
        if (std.ascii.eqlIgnoreCase(master, ".CARTESIAN.")) return cart orelse param orelse error.Malformed;
        if (std.ascii.eqlIgnoreCase(master, ".PARAMETER.")) return param orelse cart orelse error.Malformed;
        if (!std.ascii.eqlIgnoreCase(master, ".UNSPECIFIED.")) return error.Malformed;
        return param orelse cart orelse error.Malformed;
    }
    pub fn trimAngle(self: *Reader, e: E, i: usize, master: []const u8, s: t.Segment) Error!f64 {
        const v = try self.trimValue(e, i, master);
        if (v.asRef()) |id| {
            const p = try point(self.file, id);
            const d = vec.sub(p, s.centre.?);
            const x = vec.dot(d, s.x_axis.?) / s.radius.?;
            const y = vec.dot(d, vec.cross(s.normal.?, s.x_axis.?)) / (s.radius_y orelse s.radius.?);
            const angle = std.math.atan2(y, x);
            var trim = s;
            trim.start = angle;
            const tolerance = lengthTolerance(&.{ p, s.centre.? }, @max(s.radius.?, s.radius_y orelse s.radius.?));
            if (vec.distance(p, at(trim, false)) > tolerance) return error.Malformed;
            return angle;
        }
        const n = v.asReal() orelse return error.Malformed;
        const result = n * (self.angle_scale orelse return error.Unsupported);
        if (!std.math.isFinite(result)) return error.Malformed;
        return result;
    }
    pub fn trimLine(self: *Reader, e: E, i: usize, master: []const u8, p: V3, v: V3) Error!f64 {
        const trim = try self.trimValue(e, i, master);
        const n = if (trim.asRef()) |id| blk: {
            const endpoint = try point(self.file, id);
            const d = vec.sub(endpoint, p);
            const vv = vec.dot(v, v);
            if (vv < 1e-20) return error.Malformed;
            const n = vec.dot(d, v) / vv;
            if (vec.distance(d, vec.scale(v, n)) > lengthTolerance(&.{ p, endpoint }, @max(vec.length(d), vec.length(v)))) return error.Malformed;
            break :blk n;
        } else trim.asReal() orelse return error.Malformed;
        if (!std.math.isFinite(n)) return error.Malformed;
        return n;
    }
};
/// One row of a point list. The missing height of a 2D point is zero.
fn listed(row: anytype, dim: usize) Error!V3 {
    const values = row.value.asList() orelse return error.Malformed;
    if (values.len != dim) return error.Malformed;
    var p = V3{ 0, 0, 0 };
    for (values, p[0..dim]) |v, *x| {
        x.* = v.value.asReal() orelse return error.Malformed;
        if (!std.math.isFinite(x.*)) return error.Malformed;
    }
    return p;
}
pub fn threePointArc(a: V3, b: V3, c: V3) Error!t.Segment {
    const u = vec.sub(b, a);
    const v = vec.sub(c, a);
    const n = vec.cross(u, v);
    const nn = vec.dot(n, n);
    if (nn < 1e-24) return error.Malformed;
    const centre = vec.add(a, vec.scale(vec.add(vec.scale(vec.cross(v, n), vec.dot(u, u)), vec.scale(vec.cross(n, u), vec.dot(v, v))), 1 / (2 * nn)));
    const x = vec.normalize(vec.sub(a, centre)) orelse return error.Malformed;
    const normal = vec.normalize(n) orelse return error.Malformed;
    const d = vec.sub(c, centre);
    var sweep = std.math.atan2(vec.dot(d, vec.cross(normal, x)), vec.dot(d, x));
    if (sweep <= 0) sweep += std.math.tau;
    return .{ .type = .arc, .centre = centre, .normal = normal, .x_axis = x, .radius = vec.distance(a, centre), .start = 0, .sweep = sweep };
}
