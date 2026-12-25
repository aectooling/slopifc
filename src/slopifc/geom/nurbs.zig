//! B-spline and NURBS evaluation of any degree, for curves and surfaces.
//! Control points are homogeneous, so rational and plain nets share one path.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const entity = @import("../parser/entity_instance.zig");
const Entity = entity.EntityInstance;
const A = std.mem.Allocator;
const V = vec.Vec3;
const Work = @import("work.zig").Work;
const H = [4]f64;
const Error = mapping.Error;
const invalid = error.MalformedGeometry;
pub const max_degree = 15;
const max_controls = 1 << 16;
const Row = [max_degree + 1]f64;

/// One parametric direction: the expanded knot vector and its degree.
pub const Basis = struct {
    degree: usize,
    knots: []const f64,

    pub fn init(degree: usize, knots: []const f64) Error!Basis {
        if (degree == 0) return invalid;
        if (degree > max_degree) return error.UnsupportedEntity;
        if (knots.len < 2 * (degree + 1)) return invalid;
        for (knots, 0..) |k, i| {
            if (!std.math.isFinite(k) or (i > 0 and k < knots[i - 1])) return invalid;
            // IfcConstraintsParamBSpline: an interior knot occurs at most
            // degree times, an end knot once more. A curve may otherwise jump.
            if (i > 0 and i + degree + 1 < knots.len and k == knots[i + degree]) return invalid;
        }
        const self = Basis{ .degree = degree, .knots = knots };
        const range = self.domain();
        if (!(range[1] > range[0])) return invalid;
        return self;
    }

    fn read(alloc: A, e: Entity, count: usize, degree_at: usize, mult_at: usize, knots_at: usize) Error!Basis {
        const degree = try natural((e.valueAt(degree_at) orelse return invalid));
        if (degree > max_degree) return error.UnsupportedEntity;
        const mults = e.listAt(mult_at) orelse return invalid;
        const values = e.listAt(knots_at) orelse return invalid;
        if (mults.len != values.len or values.len < 2) return invalid;
        const knots = try alloc.alloc(f64, count + degree + 1);
        var written: usize = 0;
        for (mults, values, 0..) |mult, value, i| {
            const m = try natural(mult.value);
            const k = value.value.asReal() orelse return invalid;
            if (m == 0 or m > knots.len - written or (i > 0 and !(k > knots[written - 1]))) return invalid;
            @memset(knots[written..][0..m], k);
            written += m;
        }
        if (written != knots.len) return invalid;
        return init(degree, knots);
    }

    pub fn domain(self: Basis) [2]f64 {
        return .{ self.knots[self.degree], self.knots[self.knots.len - 1 - self.degree] };
    }

    /// The nonempty knot spans of the domain, in order.
    pub fn spans(self: Basis) Spans {
        return .{ .knots = self.knots[self.degree .. self.knots.len - self.degree] };
    }

    pub const Spans = struct {
        knots: []const f64,

        pub fn next(self: *Spans) ?[2]f64 {
            while (self.knots.len > 1) {
                const span = self.knots[0..2].*;
                self.knots = self.knots[1..];
                if (span[1] > span[0]) return span;
            }
            return null;
        }
    };

    /// The nonempty span that holds u. A knot belongs to the span after it,
    /// and the end spans extend past the domain.
    pub fn find(self: Basis, u: f64) usize {
        const p = self.degree;
        const k = self.knots;
        var lo = p;
        var hi = k.len - 1 - p;
        // Start from nonempty end spans, so the result is never an empty one.
        while (k[lo] == k[lo + 1]) lo += 1;
        while (k[hi - 1] == k[hi]) hi -= 1;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (k[mid] <= u) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Values and first derivatives at u of the degree + 1 functions that are
    /// nonzero on the span lo, whose polynomial also continues beyond it. The
    /// first of those functions has the index lo - degree.
    fn at(self: Basis, lo: usize, u: f64, value: *Row, slope: *Row) void {
        const p = self.degree;
        const k = self.knots;
        value[0] = 1;
        var lower: Row = undefined;
        for (1..p + 1) |j| {
            if (j == p) lower = value.*;
            var saved: f64 = 0;
            for (0..j) |r| {
                const right = k[lo + r + 1];
                const left = k[lo + 1 + r - j];
                const t = value[r] / (right - left);
                value[r] = saved + (right - u) * t;
                saved = (u - left) * t;
            }
            value[j] = saved;
        }
        const scale: f64 = @floatFromInt(p);
        for (0..p + 1) |r| {
            const before = if (r == 0) 0 else lower[r - 1] / (k[lo + r] - k[lo + r - p]);
            const after = if (r == p) 0 else lower[r] / (k[lo + r + 1] - k[lo + r + 1 - p]);
            slope[r] = scale * (before - after);
        }
    }
};

fn natural(value: entity.ArgumentValue) Error!usize {
    if (value != .integer) return invalid;
    return std.math.cast(usize, value.integer) orelse invalid;
}

fn homogeneous(p: V, w: f64) H {
    return .{ p[0] * w, p[1] * w, p[2] * w, w };
}

fn weightOf(value: entity.ArgumentValue) Error!f64 {
    const w = value.asReal() orelse return invalid;
    return if (w > 0 and std.math.isFinite(w)) w else invalid;
}

fn accumulate(sum: *H, h: H, factor: f64) void {
    for (sum, h) |*s, x| s.* += x * factor;
}

fn project(h: H) V {
    return .{ h[0] / h[3], h[1] / h[3], h[2] / h[3] };
}

// Quotient rule for a homogeneous derivative d at the projected point p.
fn slopeOf(d: H, p: V, w: f64) V {
    return .{ (d[0] - p[0] * d[3]) / w, (d[1] - p[1] * d[3]) / w, (d[2] - p[2] * d[3]) / w };
}

pub const Curve = struct {
    basis: Basis,
    net: []const H,

    pub const Sample = struct { point: V, tangent: V };

    pub fn read(file: *const IfcFile, alloc: A, e: Entity) Error!Curve {
        const rational = e.isType("IFCRATIONALBSPLINECURVEWITHKNOTS");
        if (!rational and !e.isType("IFCBSPLINECURVEWITHKNOTS")) return error.UnsupportedEntity;
        const refs = e.listAt(1) orelse return invalid;
        if (refs.len < 2) return invalid;
        if (refs.len > max_controls) return error.GeometryTooLarge;
        const weights = if (rational) e.listAt(8) orelse return invalid else null;
        if (weights) |w| if (w.len != refs.len) return invalid;
        const net = try alloc.alloc(H, refs.len);
        for (net, refs, 0..) |*h, ref, i| {
            h.* = homogeneous(try mapping.curvePoint(file, ref.value), if (weights) |w| try weightOf(w[i].value) else 1);
        }
        return .{ .basis = try Basis.read(alloc, e, refs.len, 0, 5, 6), .net = net };
    }

    pub fn transformed(self: Curve, alloc: A, frame: mapping.Mat4) Error!Curve {
        const net = try alloc.dupe(H, self.net);
        for (net) |*h| h.* = homogeneous(frame.transformPoint(project(h.*)), h[3]);
        return .{ .basis = self.basis, .net = net };
    }

    pub fn at(self: Curve, u: f64) Sample {
        return self.on(self.basis.find(u), u);
    }

    /// Evaluate the polynomial of one span. At a knot the tangent may break,
    /// so each of the two spans that meet there has its own.
    pub fn on(self: Curve, span: usize, u: f64) Sample {
        var n: Row = undefined;
        var d: Row = undefined;
        self.basis.at(span, u, &n, &d);
        const first = span - self.basis.degree;
        var h: H = @splat(0);
        var dh: H = @splat(0);
        for (self.net[first..][0 .. self.basis.degree + 1], 0..) |cp, i| {
            accumulate(&h, cp, n[i]);
            accumulate(&dh, cp, d[i]);
        }
        const p = project(h);
        return .{ .point = p, .tangent = slopeOf(dh, p, h[3]) };
    }

    /// How far a chord may turn and bow. An offset of the curve by `offset`
    /// has to meet the same sagitta. `count` limits the whole list.
    pub const Limit = struct { turn: f64, sagitta: f64, offset: f64 = 0, count: usize };

    /// True when every control point active on `span` coincides within
    /// normalization tolerance, so the span has zero length.
    pub fn constantSpan(self: Curve, span: usize) bool {
        const first = span - self.basis.degree;
        const p0 = project(self.net[first]);
        for (self.net[first + 1 ..][0..self.basis.degree]) |cp| {
            if (vec.normalize(vec.sub(project(cp), p0)) != null) return false;
        }
        return true;
    }

    /// Append the parameters that divide one knot span within the limit. They
    /// run from `from` to `to`, which may be the lower one, and exclude both.
    pub fn divide(self: Curve, alloc: A, work: *Work, out: *std.ArrayListUnmanaged(f64), from: f64, to: f64, limit: Limit) Error!void {
        const span = self.basis.find((from + to) / 2);
        // A piece this short cannot hide an inflection from its middle.
        const parts = self.basis.degree;
        var lo = from;
        for (1..parts + 1) |i| {
            const hi = if (i == parts) to else from + (to - from) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(parts));
            try self.bisect(alloc, work, out, span, lo, hi, limit, 0);
            if (i < parts) try put(alloc, out, hi, limit);
            lo = hi;
        }
    }

    /// Append one parameter within the count of the limit.
    pub fn put(alloc: A, out: *std.ArrayListUnmanaged(f64), u: f64, limit: Limit) Error!void {
        if (out.items.len >= limit.count) return error.GeometryTooLarge;
        try out.append(alloc, u);
    }

    /// Unit tangent at `u`, or the one-sided limit tangent toward `toward` when
    /// repeated control points make the first derivative vanish at an endpoint.
    fn oneSidedTangent(self: Curve, span: usize, u: f64, toward: f64) ?V {
        if (vec.normalize(self.on(span, u).tangent)) |dir| return dir;
        for ([_]f64{ 1e-4, 1e-3, 1e-2, 5e-2, 2e-1, 5e-1 }) |step| {
            const probe = u + (toward - u) * step;
            if (vec.normalize(self.on(span, probe).tangent)) |dir| return dir;
        }
        return null;
    }

    fn bisect(self: Curve, alloc: A, work: *Work, out: *std.ArrayListUnmanaged(f64), span: usize, lo: f64, hi: f64, limit: Limit, depth: usize) Error!void {
        try work.spend(3 * (16 + self.basis.degree));
        const mid = (lo + hi) / 2;
        const a = self.on(span, lo);
        const m = self.on(span, mid);
        const b = self.on(span, hi);
        const middle = vec.normalize(m.tangent) orelse {
            if (depth == 16) return invalid;
            try self.bisect(alloc, work, out, span, lo, mid, limit, depth + 1);
            try put(alloc, out, mid, limit);
            try self.bisect(alloc, work, out, span, mid, hi, limit, depth + 1);
            return;
        };
        var turn: f64 = 0;
        for ([_]struct { u: f64, tangent: V }{ .{ .u = lo, .tangent = a.tangent }, .{ .u = hi, .tangent = b.tangent } }) |end| {
            const dir = vec.normalize(end.tangent) orelse self.oneSidedTangent(span, end.u, mid) orelse return invalid;
            turn += 2 * std.math.asin(@min(1, vec.distance(dir, middle) / 2));
        }
        const chord = vec.sub(b.point, a.point);
        const width = vec.length(chord);
        const sagitta = if (width > 0) vec.length(vec.cross(vec.sub(m.point, a.point), chord)) / width else std.math.inf(f64);
        if (turn <= limit.turn and sagitta + limit.offset * turn * turn / 8 <= limit.sagitta) return;
        if (depth == 16) return error.GeometryTooLarge;
        try self.bisect(alloc, work, out, span, lo, mid, limit, depth + 1);
        try put(alloc, out, mid, limit);
        try self.bisect(alloc, work, out, span, mid, hi, limit, depth + 1);
    }
};

pub const Surface = struct {
    u: Basis,
    v: Basis,
    /// Row-major: every V control point of the first U row, then the next.
    net: []const H,

    pub const Sample = struct { point: V, du: V, dv: V };

    pub fn read(file: *const IfcFile, alloc: A, e: Entity) Error!Surface {
        const rational = e.isType("IFCRATIONALBSPLINESURFACEWITHKNOTS");
        if (!rational and !e.isType("IFCBSPLINESURFACEWITHKNOTS")) return error.UnsupportedEntity;
        const rows = e.listAt(2) orelse return invalid;
        if (rows.len < 2) return invalid;
        const columns = (rows[0].value.asList() orelse return invalid).len;
        if (columns < 2) return invalid;
        if (rows.len > max_controls / columns) return error.GeometryTooLarge;
        const weights = if (rational) e.listAt(12) orelse return invalid else null;
        if (weights) |w| if (w.len != rows.len) return invalid;
        const net = try alloc.alloc(H, rows.len * columns);
        for (rows, 0..) |row, i| {
            const refs = row.value.asList() orelse return invalid;
            const row_weights = if (weights) |w| w[i].value.asList() orelse return invalid else null;
            if (refs.len != columns) return invalid;
            if (row_weights) |w| if (w.len != columns) return invalid;
            for (refs, 0..) |ref, j| {
                net[i * columns + j] = homogeneous(try mapping.curvePoint(file, ref.value), if (row_weights) |w| try weightOf(w[j].value) else 1);
            }
        }
        return .{ .u = try Basis.read(alloc, e, rows.len, 0, 7, 9), .v = try Basis.read(alloc, e, columns, 1, 8, 10), .net = net };
    }

    /// An extruded spline is a spline whose V direction is a single line.
    pub fn extrude(alloc: A, curve: Curve, sweep: V) Error!Surface {
        const net = try alloc.alloc(H, curve.net.len * 2);
        for (curve.net, 0..) |h, i| {
            net[2 * i] = h;
            net[2 * i + 1] = homogeneous(vec.add(project(h), sweep), h[3]);
        }
        return .{ .u = curve.basis, .v = try Basis.init(1, &.{ 0, 0, 1, 1 }), .net = net };
    }

    pub fn at(self: Surface, u: f64, v: f64) Sample {
        var nu: Row = undefined;
        var du: Row = undefined;
        var nv: Row = undefined;
        var dv: Row = undefined;
        const spans = [2]usize{ self.u.find(u), self.v.find(v) };
        self.u.at(spans[0], u, &nu, &du);
        self.v.at(spans[1], v, &nv, &dv);
        const row = spans[0] - self.u.degree;
        const column = spans[1] - self.v.degree;
        const columns = self.v.knots.len - self.v.degree - 1;
        var h: H = @splat(0);
        var hu: H = @splat(0);
        var hv: H = @splat(0);
        for (0..self.u.degree + 1) |i| for (0..self.v.degree + 1) |j| {
            const cp = self.net[(row + i) * columns + column + j];
            accumulate(&h, cp, nu[i] * nv[j]);
            accumulate(&hu, cp, du[i] * nv[j]);
            accumulate(&hv, cp, nu[i] * dv[j]);
        };
        const p = project(h);
        return .{ .point = p, .du = slopeOf(hu, p, h[3]), .dv = slopeOf(hv, p, h[3]) };
    }

    /// Units of work for one evaluation.
    pub fn cost(self: Surface) u64 {
        return 32 + 3 * (self.u.degree + 1) * (self.v.degree + 1);
    }

    /// Do opposite sides coincide, so that the parameter wraps around? Compare
    /// the two side curves themselves: periodic nets need not be clamped, and
    /// the weights of the sides may differ by a factor.
    pub fn closed(self: Surface, work: *Work) Error![2]bool {
        var result: [2]bool = undefined;
        for (&result, 0..) |*wraps, axis| {
            const across = if (axis == 0) self.u.domain() else self.v.domain();
            const along = if (axis == 0) self.v else self.u;
            // Two rational curves of degree p that agree in 2p + 1 points of a
            // span agree on all of it.
            const steps = 2 * along.degree;
            var spans = along.spans();
            wraps.* = sides: while (spans.next()) |span| {
                for (0..steps + 1) |i| {
                    try work.spend(2 * self.cost());
                    const t = span[0] + (span[1] - span[0]) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
                    const p = (if (axis == 0) self.at(across[0], t) else self.at(t, across[0])).point;
                    const q = (if (axis == 0) self.at(across[1], t) else self.at(t, across[1])).point;
                    if (!(vec.distance(p, q) <= 1e-9 * @max(1, vec.length(p)))) break :sides false;
                }
            } else true;
        }
        return result;
    }
};

const testing = std.testing;

test "nurbs basis is exact for a rational quarter circle and its derivative" {
    const s = @sqrt(0.5);
    const curve = Curve{
        .basis = try Basis.init(2, &.{ 0, 0, 0, 1, 1, 1 }),
        .net = &.{ .{ 1, 0, 0, 1 }, .{ s, s, 0, s }, .{ 0, 1, 0, 1 } },
    };
    for (0..9) |i| {
        const sample = curve.at(@as(f64, @floatFromInt(i)) / 8);
        try testing.expectApproxEqAbs(1.0, vec.length(sample.point), 1e-14);
        try testing.expectApproxEqAbs(0.0, vec.dot(sample.point, sample.tangent), 1e-14);
        try testing.expect(sample.tangent[1] > 0 or i == 8);
    }
}

test "nurbs derivatives match finite differences across interior knots" {
    var net: [5 * 4]H = undefined;
    for (&net, 0..) |*h, i| {
        const x: f64 = @floatFromInt(i / 4);
        const y: f64 = @floatFromInt(i % 4);
        h.* = homogeneous(.{ x, y, @sin(x * 1.3) * @cos(y) }, 1 + 0.2 * @as(f64, @floatFromInt(i % 3)));
    }
    const surface = Surface{
        .u = try Basis.init(3, &.{ 0, 0, 0, 0, 0.4, 1, 1, 1, 1 }),
        .v = try Basis.init(2, &.{ 0, 0, 0, 2, 3, 3, 3 }),
        .net = &net,
    };
    const h = 1e-6;
    for ([_][2]f64{ .{ 0.1, 0.5 }, .{ 0.5, 2.5 }, .{ 0.9, 1.9 } }) |uv| {
        const s = surface.at(uv[0], uv[1]);
        const du = vec.scale(vec.sub(surface.at(uv[0] + h, uv[1]).point, surface.at(uv[0] - h, uv[1]).point), 0.5 / h);
        const dv = vec.scale(vec.sub(surface.at(uv[0], uv[1] + h).point, surface.at(uv[0], uv[1] - h).point), 0.5 / h);
        try testing.expect(vec.distance(s.du, du) < 1e-7 and vec.distance(s.dv, dv) < 1e-7);
    }
    var work: Work = .{};
    try testing.expectEqual([2]bool{ false, false }, try surface.closed(&work));
}

test "nurbs rejects malformed knot vectors" {
    try testing.expectError(invalid, Basis.init(1, &.{ 0, 1, 0, 1 }));
    try testing.expectError(invalid, Basis.init(1, &.{ 0, 0, 0, 0 }));
    try testing.expectError(invalid, Basis.init(2, &.{ 0, 0, 0, 1, 1 }));
    // An interior knot may break the tangent but not the curve.
    _ = try Basis.init(2, &.{ 0, 0, 0, 1, 1, 2, 2, 2 });
    try testing.expectError(invalid, Basis.init(2, &.{ 0, 0, 0, 1, 1, 1, 2, 2, 2 }));
    try testing.expectError(invalid, Basis.init(1, &.{ 0, 0, 1, 1, 2, 2 }));
    try testing.expectError(invalid, Basis.init(1, &.{ 0, 0, 0, 1, 1 }));
    try testing.expectError(invalid, Basis.init(1, &.{ 0, 0, 1, 1, 1 }));
    try testing.expectError(error.UnsupportedEntity, Basis.init(16, &.{ 0, 1 }));
}

test "a corner at a knot belongs to the two spans that meet there" {
    const curve = Curve{
        .basis = try Basis.init(1, &.{ 0, 0, 1, 2, 2 }),
        .net = &.{ .{ 0, 0, 0, 1 }, .{ 1, 0, 0, 1 }, .{ 1, 1, 0, 1 } },
    };
    try testing.expectEqual(V{ 1, 0, 0 }, curve.on(curve.basis.find(0.5), 1).tangent);
    try testing.expectEqual(V{ 0, 1, 0 }, curve.at(1).tangent);
    var work: Work = .{};
    var parameters: std.ArrayListUnmanaged(f64) = .empty;
    var spans = curve.basis.spans();
    while (spans.next()) |span| try curve.divide(testing.allocator, &work, &parameters, span[0], span[1], .{ .turn = 0.1, .sagitta = 1e-3, .count = 0 });
    try testing.expectEqual(0, parameters.items.len);
}

test "a division respects its count" {
    const curve = Curve{ .basis = try Basis.init(2, &.{ 0, 0, 0, 1, 1, 1 }), .net = &.{ .{ 0, 0, 0, 1 }, .{ 1, 0, 0, 1 }, .{ 1, 1, 0, 1 } } };
    var work: Work = .{};
    var parameters: std.ArrayListUnmanaged(f64) = .empty;
    defer parameters.deinit(testing.allocator);
    try testing.expectError(error.GeometryTooLarge, curve.divide(testing.allocator, &work, &parameters, 0, 1, .{ .turn = 0.01, .sagitta = 1, .count = 20 }));
    try testing.expectEqual(20, parameters.items.len);
}

test "opposite sides close an unclamped periodic net and proportional weights" {
    var work: Work = .{};
    // A uniform quadratic net whose first two rows repeat at its end.
    const ring = [_][2]f64{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 }, .{ 1, 0 }, .{ 0, 1 } };
    var net: [12]H = undefined;
    for (ring, 0..) |p, i| for (0..2) |j| {
        net[2 * i + j] = .{ p[0], p[1], @floatFromInt(j), 1 };
    };
    const line = try Basis.init(1, &.{ 0, 0, 1, 1 });
    const periodic = Surface{ .u = try Basis.init(2, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }), .v = line, .net = &net };
    try testing.expectEqual([2]bool{ true, false }, try periodic.closed(&work));
    net[11][2] += 0.1;
    try testing.expectEqual([2]bool{ false, false }, try periodic.closed(&work));
    // The last row repeats the first with three times its weights. The same
    // points with other weights give a different curve only if it bends.
    const clamped = try Basis.init(2, &.{ 0, 0, 0, 1, 1, 1 });
    var sides = [9]H{
        .{ 0, 0, 0, 1 },              .{ 1, 1, 0, 1 },              .{ 2, 0, 0, 1 },
        .{ 0, 0, 2, 1 },              .{ 1, 1, 2, 1 },              .{ 2, 0, 2, 1 },
        homogeneous(.{ 0, 0, 0 }, 3), homogeneous(.{ 1, 1, 0 }, 3), homogeneous(.{ 2, 0, 0 }, 3),
    };
    const rational = Surface{ .u = clamped, .v = clamped, .net = &sides };
    try testing.expectEqual([2]bool{ true, false }, try rational.closed(&work));
    sides[7] = homogeneous(.{ 1, 1, 0 }, 5);
    try testing.expectEqual([2]bool{ false, false }, try rational.closed(&work));
}
