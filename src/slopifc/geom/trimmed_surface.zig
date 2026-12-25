//! Tessellation of a curved advanced face with any boundary, including holes.
//! The boundary vertices are shared with the neighbouring faces: they keep
//! their positions and no vertex is ever added between two of them. The face
//! is triangulated in the surface's parameter plane. Its interior edges are
//! split, and its triangles get interior vertices, until they follow the
//! surface.
const std = @import("std");
const mapping = @import("mapping.zig");
const nurbs = @import("nurbs.zig");
const pure_mesh = @import("pure_mesh.zig");
const vec = @import("vec.zig");
const Work = @import("work.zig").Work;
const Context = @import("advanced_brep.zig").Context;
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const A = std.mem.Allocator;
const V = vec.Vec3;
const UV = vec.Vec2;
const Error = mapping.Error;
const invalid = error.MalformedGeometry;
const unsupported = error.UnsupportedEntity;
const max_added = 65536;
const max_boundary = 4096;

const Cylinder = struct {
    frame: mapping.Mat4,
    radius: f64,

    fn locate(self: Cylinder, p: V) struct { uv: UV, distance: f64 } {
        const d = vec.sub(p, self.frame.transformPoint(@splat(0)));
        const x = vec.dot(d, self.frame.transformVec(.{ 1, 0, 0 }));
        const y = vec.dot(d, self.frame.transformVec(.{ 0, 1, 0 }));
        const z = vec.dot(d, self.frame.transformVec(.{ 0, 0, 1 }));
        return .{ .uv = .{ std.math.atan2(y, x), z }, .distance = @abs(vec.length2(.{ x, y }) - self.radius) };
    }
};

/// A spline surface, or the extrusion of a spline curve.
pub const Spline = struct {
    net: nurbs.Surface,
    closed: [2]bool,
    limits: [2]UV,
    work: *Work,

    const Hit = struct { uv: UV, distance: f64 };

    pub fn read(file: *const IfcFile, alloc: A, work: *Work, e: Entity) Error!Spline {
        if (e.isType("IFCSURFACEOFLINEAREXTRUSION")) {
            const profile = file.refAt(e, 0) orelse return invalid;
            if (!profile.isType("IFCARBITRARYOPENPROFILEDEF")) return unsupported;
            const curve = try nurbs.Curve.read(file, alloc, file.refAt(profile, 2) orelse return invalid);
            const direction = mapping.strictPlacementDirection(file, e, 2, 3, @splat(0)) orelse return invalid;
            const depth = try number(e, 3);
            if (!(depth > 0)) return invalid;
            const frame = if ((e.valueAt(1) orelse return invalid) == .omitted) mapping.Mat4.identity() else try placement(file, e, 1);
            const net = try nurbs.Surface.extrude(alloc, try curve.transformed(alloc, frame), frame.transformVec(vec.scale(direction, depth)));
            // The extrusion direction is a line. Faces may pass its depth.
            const endless = UV{ -std.math.inf(f64), std.math.inf(f64) };
            return .{ .net = net, .closed = .{ (try net.closed(work))[0], false }, .limits = .{ net.u.domain(), endless }, .work = work };
        }
        const net = try nurbs.Surface.read(file, alloc, e);
        return .{ .net = net, .closed = try net.closed(work), .limits = .{ net.u.domain(), net.v.domain() }, .work = work };
    }

    fn wrap(self: Spline, uv: UV) UV {
        var result = uv;
        for (&result, self.limits, self.closed) |*x, limit, closed| {
            x.* = if (closed) limit[0] + @mod(x.* - limit[0], limit[1] - limit[0]) else std.math.clamp(x.*, limit[0], limit[1]);
        }
        return result;
    }

    pub fn at(self: Spline, uv: UV) nurbs.Surface.Sample {
        const q = self.wrap(uv);
        return self.net.at(q[0], q[1]);
    }

    /// Nearest surface point: from the previous boundary vertex if that
    /// succeeds, otherwise from the closest of several points on every span.
    pub fn locate(self: Spline, p: V, previous: ?UV, tolerance: f64) Error!Hit {
        if (previous) |start| {
            const hit = try self.descend(p, start);
            if (hit.distance <= tolerance) return hit;
        }
        var best = Hit{ .uv = undefined, .distance = std.math.inf(f64) };
        const domain = [2]UV{ self.net.u.domain(), self.net.v.domain() };
        var rows = Samples.init(self, 0, domain[0], self.net.u.degree + 2);
        var u: ?f64 = domain[0][0];
        while (u) |x| : (u = rows.next() orelse if (x < domain[0][1]) domain[0][1] else null) {
            var columns = Samples.init(self, 1, domain[1], self.net.v.degree + 2);
            var v: ?f64 = domain[1][0];
            while (v) |y| : (v = columns.next() orelse if (y < domain[1][1]) domain[1][1] else null) {
                try self.work.spend(self.net.cost());
                const distance = vec.distance(self.at(.{ x, y }).point, p);
                if (distance < best.distance) best = .{ .uv = .{ x, y }, .distance = distance };
            }
        }
        return if (std.math.isFinite(best.distance)) try self.descend(p, best.uv) else best;
    }

    // Gauss-Newton. A step that leaves an open side slides along that side.
    fn descend(self: Spline, p: V, start: UV) Error!Hit {
        var best = Hit{ .uv = start, .distance = vec.distance(self.at(start).point, p) };
        for (0..32) |_| {
            try self.work.spend(4 * self.net.cost());
            const s = self.at(best.uv);
            const r = vec.sub(p, s.point);
            const slopes = [2]V{ s.du, s.dv };
            const a = vec.dot(s.du, s.du);
            const b = vec.dot(s.du, s.dv);
            const c = vec.dot(s.dv, s.dv);
            const det = a * c - b * b;
            const g = UV{ vec.dot(r, s.du), vec.dot(r, s.dv) };
            var step: UV = if (det > 1e-12 * a * c)
                .{ (c * g[0] - b * g[1]) / det, (a * g[1] - b * g[0]) / det }
            else if (a > c)
                .{ g[0] / a, 0 }
            else
                .{ 0, if (c > 0) g[1] / c else 0 };
            for (0..2) |i| {
                if (self.closed[i]) continue;
                const target = std.math.clamp(best.uv[i] + step[i], self.limits[i][0], self.limits[i][1]);
                if (target == best.uv[i] + step[i]) continue;
                const other = 1 - i;
                const size = vec.dot(slopes[other], slopes[other]);
                step[i] = target - best.uv[i];
                step[other] = if (size > 0) (g[other] - step[i] * b) / size else 0;
            }
            // Sliding along one open side can end at a corner.
            for (&step, best.uv, self.limits, self.closed) |*d, x, limit, closed| if (!closed) {
                d.* = std.math.clamp(x + d.*, limit[0], limit[1]) - x;
            };
            var improved = false;
            for (0..12) |_| {
                const next = UV{ best.uv[0] + step[0], best.uv[1] + step[1] };
                const distance = vec.distance(self.at(next).point, p);
                if (distance < best.distance) {
                    best = .{ .uv = next, .distance = distance };
                    improved = true;
                    break;
                }
                step = .{ step[0] / 2, step[1] / 2 };
            }
            if (!improved) break;
        }
        for (&best.uv, self.limits, self.closed) |*x, limit, closed| if (!closed) {
            x.* = std.math.clamp(x.*, limit[0], limit[1]);
        };
        return best;
    }

    /// The knots strictly between two parameters of one axis. Each may carry a
    /// crease, and the surface may bend anew on either side of it.
    pub fn between(self: Spline, axis: usize, lo: f64, hi: f64) Knots {
        const basis = if (axis == 0) self.net.u else self.net.v;
        const range = basis.domain();
        const period = if (self.closed[axis]) range[1] - range[0] else 0;
        const shift = if (period > 0) period * @floor((lo - range[0]) / period) else 0;
        return .{ .basis = basis, .period = period, .shift = shift, .index = basis.find(lo - shift) + 1, .last = lo, .end = hi };
    }
};

/// Every distinct knot of an axis in order, over and over around a closed one.
const Knots = struct {
    basis: nurbs.Basis,
    period: f64,
    shift: f64,
    index: usize,
    last: f64,
    end: f64,

    pub fn next(self: *Knots) ?f64 {
        const first = self.basis.degree;
        const final = self.basis.knots.len - 1 - first;
        while (true) {
            if (self.index >= final) {
                if (!(self.period > 0)) return null;
                self.index = first;
                self.shift += self.period;
            }
            const x = self.basis.knots[self.index] + self.shift;
            self.index += 1;
            if (x <= self.last) continue;
            if (!(x < self.end)) return null;
            self.last = x;
            return x;
        }
    }
};

/// Parameters strictly inside a range: its knots, and the points that divide
/// each interval between them into equal parts.
const Samples = struct {
    knots: ?Knots,
    parts: usize,
    from: f64,
    to: f64,
    end: f64,
    i: usize = 0,

    fn init(spline: ?Spline, axis: usize, range: UV, parts: usize) Samples {
        var self = Samples{ .knots = if (spline) |s| s.between(axis, range[0], range[1]) else null, .parts = parts, .from = range[0], .to = range[0], .end = range[1] };
        self.advance();
        return self;
    }

    fn advance(self: *Samples) void {
        self.from = self.to;
        self.to = (if (self.knots) |*knots| knots.next() else null) orelse self.end;
        self.i = 0;
    }

    fn next(self: *Samples) ?f64 {
        self.i += 1;
        if (self.i < self.parts) return lerp(.{ self.from, self.to }, ratio(self.i, self.parts));
        if (!(self.to < self.end)) return null;
        const knot = self.to;
        self.advance();
        return knot;
    }
};

const Surface = union(enum) {
    cylinder: Cylinder,
    spline: Spline,

    fn read(ctx: *Context, e: Entity) Error!Surface {
        if (e.isType("IFCCYLINDRICALSURFACE")) {
            const radius = try number(e, 1);
            if (!(radius > 0)) return invalid;
            return .{ .cylinder = .{ .frame = try placement(ctx.file, e, 0), .radius = radius } };
        }
        return .{ .spline = try Spline.read(ctx.file, ctx.alloc, ctx.work, e) };
    }

    fn at(self: Surface, uv: UV) V {
        return switch (self) {
            .cylinder => |c| c.frame.transformPoint(.{ c.radius * @cos(uv[0]), c.radius * @sin(uv[0]), uv[1] }),
            .spline => |s| s.at(uv).point,
        };
    }

    /// Zero for a direction that does not wrap around.
    fn period(self: Surface) UV {
        switch (self) {
            .cylinder => return .{ std.math.tau, 0 },
            .spline => |s| {
                var result: UV = .{ 0, 0 };
                for (&result, s.limits, s.closed) |*p, limit, closed| if (closed) {
                    p.* = limit[1] - limit[0];
                };
                return result;
            },
        }
    }

    /// Model length per unit of each parameter, averaged over the surface.
    fn metric(self: Surface) UV {
        switch (self) {
            .cylinder => |c| return .{ c.radius, 1 },
            .spline => |s| {
                var sum: UV = .{ 0, 0 };
                for (0..25) |i| {
                    const p = s.at(.{ lerp(s.net.u.domain(), (ratio(i % 5, 5) + 0.1)), lerp(s.net.v.domain(), (ratio(i / 5, 5) + 0.1)) });
                    sum[0] += vec.length(p.du) / 25;
                    sum[1] += vec.length(p.dv) / 25;
                }
                return sum;
            },
        }
    }

    /// Parameters of a closed boundary loop, continuous across any seam.
    fn unwrap(self: Surface, ctx: *Context, loop: []const u32) Error![]UV {
        if (loop.len > max_boundary) return error.GeometryTooLarge;
        const out = try ctx.alloc.alloc(UV, loop.len);
        const wraps = self.period();
        const tolerance = switch (self) {
            .cylinder => |c| ctx.roundTolerance(loop, c.radius),
            .spline => spline: {
                const box = ctx.corners(loop);
                const diameter = vec.distance(box[0], box[1]);
                break :spline if (ctx.approximate) diameter * 0.002 else mapping.sourceTolerance(ctx.file, &box, diameter);
            },
        };
        for (loop, out, 0..) |id, *uv, i| {
            const p = ctx.verts.items[id];
            const previous: ?UV = if (i == 0) null else out[i - 1];
            const distance = switch (self) {
                .cylinder => |c| hit: {
                    const hit = c.locate(p);
                    uv.* = hit.uv;
                    break :hit hit.distance;
                },
                .spline => |s| hit: {
                    const hit = try s.locate(p, previous, tolerance);
                    uv.* = hit.uv;
                    break :hit hit.distance;
                },
            };
            if (!(distance <= tolerance)) return invalid;
            if (previous) |q| uv.* = nearest(uv.*, q, wraps);
        }
        // A loop around the whole surface does not bound a parameter region.
        const back = nearest(out[0], out[out.len - 1], wraps);
        for (back, out[0], wraps) |a, b, p| if (@abs(a - b) > p / 2) return unsupported;
        // At a collapsed/singular boundary parameter (where a whole interval of
        // parameters maps to one 3D corner), prefer the endpoint of that interval
        // that aligns the incident boundary edges with the surface.
        if (self == .spline and out.len >= 3) {
            const s = self.spline;
            for (loop, 0..) |id, i| {
                const sample = s.at(out[i]);
                const area_n = vec.length(vec.cross(sample.du, sample.dv));
                const scale_n = vec.length(sample.du) * vec.length(sample.dv);
                if (area_n > 1e-12 * scale_n and scale_n > 0) continue;
                const prev = (i + out.len - 1) % out.len;
                const next = (i + 1) % out.len;
                const p = ctx.verts.items[id];
                const p_prev = ctx.verts.items[loop[prev]];
                const p_next = ctx.verts.items[loop[next]];
                const cur_err = edgeMidpointError(s, out[prev], out[i], p_prev, p) + edgeMidpointError(s, out[i], out[next], p, p_next);
                var best_uv = out[i];
                var best_err = cur_err;
                for ([_]usize{ prev, next }) |nb| {
                    const hit = try s.descend(p, out[nb]);
                    if (!(hit.distance <= tolerance)) continue;
                    const cand = nearest(hit.uv, out[i], wraps);
                    const err = edgeMidpointError(s, out[prev], cand, p_prev, p) + edgeMidpointError(s, cand, out[next], p, p_next);
                    if (err + 1e-12 < best_err) {
                        best_err = err;
                        best_uv = cand;
                    }
                }
                out[i] = best_uv;
            }
        }
        return out;
    }
};

fn edgeMidpointError(s: Spline, uv0: UV, uv1: UV, p0: V, p1: V) f64 {
    const mid = s.at(.{ (uv0[0] + uv1[0]) / 2, (uv0[1] + uv1[1]) / 2 }).point;
    const line = vec.sub(p1, p0);
    const sq = vec.dot(line, line);
    const d = vec.sub(mid, p0);
    const along = if (sq > 0) std.math.clamp(vec.dot(d, line) / sq, 0, 1) else 0;
    return vec.length(vec.sub(d, vec.scale(line, along)));
}

fn number(e: Entity, index: usize) Error!f64 {
    const value = (e.valueAt(index) orelse return invalid).asReal() orelse return invalid;
    return if (std.math.isFinite(value)) value else invalid;
}

fn placement(file: *const IfcFile, e: Entity, index: usize) Error!mapping.Mat4 {
    const position = file.refAt(e, index) orelse return invalid;
    if (!position.isType("IFCAXIS2PLACEMENT3D")) return invalid;
    return mapping.strictAxisPlacementTransform(file, position.id) orelse invalid;
}

fn lerp(range: UV, t: f64) f64 {
    return range[0] + (range[1] - range[0]) * t;
}

fn ratio(i: usize, n: usize) f64 {
    return @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
}

fn nearest(uv: UV, to: UV, wraps: UV) UV {
    var result = uv;
    for (&result, to, wraps) |*x, t, p| if (p > 0) {
        x.* += p * @round((t - x.*) / p);
    };
    return result;
}

fn orient(a: UV, b: UV, c: UV) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn area(ring: []const UV) f64 {
    var sum: f64 = 0;
    for (1..ring.len - 1) |i| sum += orient(ring[0], ring[i], ring[i + 1]);
    return sum / 2;
}

fn contains(ring: []const UV, p: UV) bool {
    var inside = false;
    for (ring, 0..) |a, i| {
        const b = ring[(i + 1) % ring.len];
        if ((a[1] > p[1]) == (b[1] > p[1])) continue;
        if (p[0] < a[0] + (p[1] - a[1]) / (b[1] - a[1]) * (b[0] - a[0])) inside = !inside;
    }
    return inside;
}

/// Positive if the loop runs counterclockwise around the face's own normal.
pub fn signedArea(ctx: *Context, e: Entity, same_sense: bool, loop: []const u32) Error!f64 {
    const surface = try Surface.read(ctx, e);
    const value = area(try surface.unwrap(ctx, loop));
    return if (same_sense) value else -value;
}

pub fn append(ctx: *Context, e: Entity, same_sense: bool, loops: []const []const u32) Error!void {
    var count: usize = 0;
    for (loops) |loop| count += loop.len;
    if (count > max_boundary) return error.GeometryTooLarge;
    const surface = try Surface.read(ctx, e);
    const metric = surface.metric();
    if (!(metric[0] > 0 and metric[1] > 0 and std.math.isFinite(metric[0] + metric[1]))) return invalid;
    const rings = try ctx.alloc.alloc([]UV, loops.len);
    var outer: usize = 0;
    for (loops, rings, 0..) |loop, *ring, i| {
        ring.* = try surface.unwrap(ctx, loop);
        if (@abs(area(ring.*)) > @abs(area(rings[outer]))) outer = i;
    }
    // Move every hole next to the outer loop on a surface that wraps around.
    const wraps = surface.period();
    for (rings, 0..) |ring, i| if (i != outer) {
        const turns = [_]f64{ 0, 1, -1, 2, -2 };
        const shift = search: for (turns) |i_u| {
            for (turns) |i_v| {
                const by = UV{ i_u * wraps[0], i_v * wraps[1] };
                if (contains(rings[outer], .{ ring[0][0] + by[0], ring[0][1] + by[1] })) break :search by;
            }
        } else return invalid;
        for (ring) |*uv| uv.* = .{ uv[0] + shift[0], uv[1] + shift[1] };
    };
    var extent: f64 = 0;
    for (rings[outer]) |uv| {
        for (0..2) |k| extent = @max(extent, @abs(uv[k] - rings[outer][0][k]) * metric[k]);
    }
    if (!(extent > 0 and std.math.isFinite(extent))) return invalid;

    std.mem.swap([]UV, &rings[0], &rings[outer]);
    const ids = try ctx.alloc.dupe([]const u32, loops);
    std.mem.swap([]const u32, &ids[0], &ids[outer]);
    var face = Face{
        .alloc = ctx.alloc,
        .work = ctx.work,
        .surface = surface,
        .origin = rings[0][0],
        .scale = .{ metric[0] / extent, metric[1] / extent },
        .extent = extent,
        .chord = if (ctx.quality) |q| q.chord_error orelse return invalid else std.math.inf(f64),
        // Neighbouring rim samples are up to one full step apart.
        .turn = 1.01 * if (ctx.quality) |q| q.max_angle else @as(f64, std.math.pi / 16.0),
    };
    try face.vertices.ensureTotalCapacity(ctx.alloc, count);
    const flat = try ctx.alloc.alloc([]V, rings.len);
    for (rings, flat) |ring, *points| {
        points.* = try ctx.alloc.alloc(V, ring.len);
        for (ring, points.*) |uv, *p| {
            const vertex = face.vertex(uv);
            p.* = .{ vertex.uv[0], vertex.uv[1], 0 };
            face.vertices.appendAssumeCapacity(vertex);
        }
    }
    const up = V{ 0, 0, 1 };
    const cut = if (flat.len == 1) pure_mesh.triangulateLoop(ctx.alloc, flat[0], up) else pure_mesh.triangulateWithHoles(ctx.alloc, flat[0], flat[1..], up, null);
    const triangles = cut catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MeshTooLarge => return error.GeometryTooLarge,
        else => return invalid,
    };
    for (triangles) |t| {
        const v = face.vertices.items;
        if (!(orient(v[t[0]].uv, v[t[1]].uv, v[t[2]].uv) > 0)) return invalid;
    }
    if (try face.tessellate(triangles, max_added, ctx.reduced_surface != null)) {
        const reduced = ctx.reduced_surface.?;
        if (reduced.* == null) reduced.* = e.id;
    }

    const table = try ctx.alloc.alloc(u32, face.vertices.items.len);
    var filled: usize = 0;
    for (ids) |loop| {
        @memcpy(table[filled..][0..loop.len], loop);
        filled += loop.len;
    }
    for (table[filled..], face.vertices.items[filled..]) |*id, vertex| {
        id.* = @intCast(ctx.verts.items.len);
        try ctx.verts.append(ctx.alloc, vertex.point);
    }
    try ctx.tris.ensureUnusedCapacity(ctx.alloc, face.triangles.items.len);
    for (face.triangles.items) |t| {
        const b: usize = if (same_sense) 1 else 2;
        ctx.tris.appendAssumeCapacity(.{ table[t[0]], table[t[b]], table[t[3 - b]] });
    }
}

const Vertex = struct { uv: UV, point: V };
const Side = [2]u32;
/// How far a side leaves the surface, and where to split it.
const Bow = struct { off: f64 = 0, at: f64 = 0.5 };

/// A constrained Delaunay triangulation in length-scaled parameters. Sides
/// without a twin are the face boundary.
const Face = struct {
    // A flip or split can relink an unchanged side many times. Whether it
    // meets the chord tolerance depends only on its immutable endpoints.
    const Link = packed struct(u32) { triangle: u31, flat: bool };

    alloc: A,
    work: *Work,
    surface: Surface,
    origin: UV,
    scale: UV,
    extent: f64,
    chord: f64,
    turn: f64,
    vertices: std.ArrayListUnmanaged(Vertex) = .empty,
    triangles: std.ArrayListUnmanaged([3]u32) = .empty,
    sides: std.AutoHashMapUnmanaged(Side, Link) = .empty,
    unflipped: std.ArrayListUnmanaged(Side) = .empty,
    unchecked: std.ArrayListUnmanaged(Side) = .empty,
    /// Triangles whose interior is still to be compared with the surface, and
    /// whether each triangle is among them.
    uninspected: std.ArrayListUnmanaged(u32) = .empty,
    waiting: std.ArrayListUnmanaged(bool) = .empty,
    /// Where the side at hand crosses knot lines.
    cuts: std.ArrayListUnmanaged(f64) = .empty,

    fn vertex(self: Face, uv: UV) Vertex {
        return .{
            .uv = .{ (uv[0] - self.origin[0]) * self.scale[0], (uv[1] - self.origin[1]) * self.scale[1] },
            .point = self.surface.at(uv),
        };
    }

    fn between(self: Face, a: Vertex, b: Vertex, t: f64) Vertex {
        var uv: UV = undefined;
        for (&uv, a.uv, b.uv, self.origin, self.scale) |*x, p, q, origin, scale| x.* = origin + (p + (q - p) * t) / scale;
        return self.vertex(uv);
    }

    fn add(self: *Face, t: [3]u32) Error!void {
        try self.triangles.append(self.alloc, t);
        try self.waiting.append(self.alloc, false);
        try self.link(@intCast(self.triangles.items.len - 1));
    }

    fn set(self: *Face, index: u32, t: [3]u32) Error!void {
        self.triangles.items[index] = t;
        try self.link(index);
    }

    fn link(self: *Face, index: u32) Error!void {
        const t = self.triangles.items[index];
        for (t, 0..) |a, i| {
            const side = Side{ a, t[(i + 1) % 3] };
            const entry = try self.sides.getOrPut(self.alloc, side);
            const checked = entry.found_existing and entry.value_ptr.flat;
            entry.value_ptr.* = .{ .triangle = @intCast(index), .flat = checked };
            try self.unflipped.append(self.alloc, side);
            if (!checked) try self.unchecked.append(self.alloc, side);
        }
        if (self.surface != .spline or self.waiting.items[index]) return;
        self.waiting.items[index] = true;
        try self.uninspected.append(self.alloc, index);
    }

    fn opposite(self: Face, index: u32, side: Side) u32 {
        for (self.triangles.items[index]) |id| if (id != side[0] and id != side[1]) return id;
        unreachable;
    }

    fn flip(self: *Face) Error!void {
        while (self.unflipped.pop()) |side| {
            const left = (self.sides.get(side) orelse continue).triangle;
            const right = (self.sides.get(.{ side[1], side[0] }) orelse continue).triangle;
            const c = self.opposite(left, side);
            const d = self.opposite(right, side);
            const v = self.vertices.items;
            if (legal(v[side[0]].uv, v[side[1]].uv, v[c].uv, v[d].uv)) continue;
            // Never trade a side for a triangle that rounding could flatten.
            if (!(proper(v[side[0]].uv, v[d].uv, v[c].uv) and proper(v[d].uv, v[side[1]].uv, v[c].uv))) continue;
            _ = self.sides.remove(side);
            _ = self.sides.remove(.{ side[1], side[0] });
            try self.set(left, .{ side[0], d, c });
            try self.set(right, .{ d, side[1], c });
        }
    }

    fn proper(a: UV, b: UV, c: UV) bool {
        const longest = @max(vec.distance2(a, b), vec.distance2(b, c), vec.distance2(c, a));
        return orient(a, b, c) > 1e-9 * longest * longest;
    }

    // Delaunay's rule for the side ab: its two opposite angles c and d sum
    // to at most a half turn. The sine is relative, so slivers count too.
    fn legal(a: UV, b: UV, c: UV, d: UV) bool {
        const sin_c = orient(c, a, b);
        const sin_d = orient(d, b, a);
        const cos_c = (a[0] - c[0]) * (b[0] - c[0]) + (a[1] - c[1]) * (b[1] - c[1]);
        const cos_d = (a[0] - d[0]) * (b[0] - d[0]) + (a[1] - d[1]) * (b[1] - d[1]);
        const size = (sin_c + @abs(cos_c)) * (sin_d + @abs(cos_d));
        return sin_c * cos_d + cos_c * sin_d >= -1e-12 * size;
    }

    fn parameters(self: Face, v: Vertex) UV {
        return .{ self.origin[0] + v.uv[0] / self.scale[0], self.origin[1] + v.uv[1] / self.scale[1] };
    }

    fn charge(self: Face, evaluations: usize) Error!void {
        return self.work.spend(evaluations * switch (self.surface) {
            .cylinder => 32,
            .spline => |s| s.net.cost(),
        });
    }

    /// The largest distance between a side and the surface above it. Between
    /// two knot lines the surface is a polynomial along the side, of both
    /// degrees together. It cannot vanish at that many samples and both ends.
    fn bow(self: *Face, a: Vertex, b: Vertex) Error!Bow {
        const line = vec.sub(b.point, a.point);
        const square = vec.dot(line, line);
        const p = self.parameters(a);
        const q = self.parameters(b);
        self.cuts.clearRetainingCapacity();
        var parts: usize = 2;
        switch (self.surface) {
            .cylinder => {},
            .spline => |s| {
                parts = s.net.u.degree + s.net.v.degree;
                for (0..2) |k| {
                    var knots = s.between(k, @min(p[k], q[k]), @max(p[k], q[k]));
                    while (knots.next()) |x| try self.cuts.append(self.alloc, (x - p[k]) / (q[k] - p[k]));
                }
                std.mem.sort(f64, self.cuts.items, {}, std.sort.asc(f64));
            },
        }
        try self.cuts.append(self.alloc, 1);
        var worst = Bow{};
        var from: f64 = 0;
        for (self.cuts.items) |to| {
            if (!(to > from)) continue;
            try self.charge(parts);
            for (1..parts + 1) |i| {
                const t = lerp(.{ from, to }, ratio(i, parts));
                if (t == 1) break;
                const d = vec.sub(self.between(a, b, t).point, a.point);
                const along = if (square > 0) std.math.clamp(vec.dot(d, line) / square, 0, 1) else 0;
                const off = vec.length(vec.sub(d, vec.scale(line, along)));
                // Split at a knot line rather than approach it by halves.
                if (!(off <= worst.off)) worst = .{ .off = off, .at = if (i == parts and @min(t, 1 - t) > 1e-3) t else 0.5 };
            }
            from = to;
        }
        return worst;
    }

    // An arc of sagitta s over a half chord c turns by 4 atan(s / c).
    fn flat(self: Face, sagitta: f64, chord: f64) bool {
        if (!(sagitta <= self.chord)) return false;
        // A crease or an apex keeps its angle at any scale. Stop once it is
        // too small to see.
        if (sagitta <= self.extent * @as(f64, if (self.surface == .spline) 1e-5 else 1e-9)) return true;
        return 4 * std.math.atan2(sagitta, chord / 2) <= self.turn;
    }

    /// Where to split a side, or null if it follows the surface.
    fn split(self: *Face, a: Vertex, b: Vertex) Error!?f64 {
        const worst = try self.bow(a, b);
        return if (self.flat(worst.off, vec.distance(a.point, b.point))) null else worst.at;
    }

    /// Where the surface leaves the inside of a triangle furthest, or null if
    /// the triangle follows it. All three sides can lie on the surface while
    /// it bulges between them. The samples follow every knot line across the
    /// triangle, and lines between them.
    fn bulge(self: *Face, index: u32) Error!?Vertex {
        const t = self.triangles.items[index];
        const spline = self.surface.spline;
        var v: [3]Vertex = undefined;
        var p: [3]UV = undefined;
        for (t, &v, &p) |id, *corner, *uv| {
            corner.* = self.vertices.items[id];
            uv.* = self.parameters(corner.*);
        }
        var longest: f64 = 0;
        // The boundary keeps the chords of the neighbouring face. Beside a
        // coarse one, no interior vertex can bring the triangle any closer.
        var allowed: f64 = 0;
        for (0..3) |i| {
            const j = (i + 1) % 3;
            longest = @max(longest, vec.distance(v[i].point, v[j].point));
            if (!self.sides.contains(.{ t[j], t[i] })) allowed = @max(allowed, (try self.bow(v[i], v[j])).off);
        }
        const normal = vec.normalize(vec.cross(vec.sub(v[1].point, v[0].point), vec.sub(v[2].point, v[0].point)));
        var worst: f64 = 0;
        var found: ?Vertex = null;
        var rows = Samples.init(spline, 0, .{ @min(p[0][0], p[1][0], p[2][0]), @max(p[0][0], p[1][0], p[2][0]) }, spline.net.u.degree + 1);
        while (rows.next()) |u| {
            // The part of this line inside the triangle.
            var range = UV{ std.math.inf(f64), -std.math.inf(f64) };
            for (p, 0..) |a, i| {
                const b = p[(i + 1) % 3];
                if ((a[0] < u) == (b[0] < u)) continue;
                const x = a[1] + (u - a[0]) / (b[0] - a[0]) * (b[1] - a[1]);
                range = .{ @min(range[0], x), @max(range[1], x) };
            }
            if (!(range[0] < range[1])) continue;
            var columns = Samples.init(spline, 1, range, spline.net.v.degree + 1);
            while (columns.next()) |x| {
                try self.charge(1);
                const inside = self.vertex(.{ u, x });
                const d = vec.sub(inside.point, v[0].point);
                // Three corners on one line, as beside a pole, have no plane.
                const off = if (normal) |up| @abs(vec.dot(d, up)) else @min(vec.length(d), vec.distance(inside.point, v[1].point), vec.distance(inside.point, v[2].point));
                if (off <= worst) continue;
                // The sides answer for a place that rounding puts on them.
                if (!(proper(v[0].uv, v[1].uv, inside.uv) and proper(v[1].uv, v[2].uv, inside.uv) and proper(v[2].uv, v[0].uv, inside.uv))) continue;
                worst = off;
                found = inside;
            }
        }
        return if (worst <= allowed or self.flat(worst, longest)) null else found;
    }

    // The boundary stays as the neighbouring face sampled it. Next to a side
    // that is too coarse itself, splitting any shorter edge gains nothing and
    // would approach that side forever.
    fn limited(self: *Face, index: u32, side: Side) Error!bool {
        const v = self.vertices.items;
        const length = vec.distance2(v[side[0]].uv, v[side[1]].uv);
        const t = self.triangles.items[index];
        for (t, 0..) |a, i| {
            const b = t[(i + 1) % 3];
            if (self.sides.contains(.{ b, a }) or vec.distance2(v[a].uv, v[b].uv) < length) continue;
            if (try self.split(v[a], v[b]) != null) return true;
        }
        return false;
    }

    /// Retry only a full vertex table. Work exhaustion, cancellation and
    /// allocation errors propagate immediately. Keep the same charged Work,
    /// boundary samples and backing storage for both passes.
    fn tessellate(self: *Face, seed: []const [3]u32, limit: usize, display: bool) Error!bool {
        const boundary = self.vertices.items.len;
        for (seed) |t| try self.add(t);
        // Reserve room for the output mesh before another growth of
        // the triangulation's scratch buffers consumes the item arena.
        const retry = display and self.surface == .spline and std.math.isFinite(self.chord * 4);
        const capacity = if (retry) @min(limit, 48 * 1024) else limit;
        if (try self.refine(capacity)) return false;
        if (!retry) return error.GeometryTooLarge;
        self.vertices.shrinkRetainingCapacity(boundary);
        self.triangles.clearRetainingCapacity();
        self.sides.clearRetainingCapacity();
        self.unflipped.clearRetainingCapacity();
        self.unchecked.clearRetainingCapacity();
        self.uninspected.clearRetainingCapacity();
        self.waiting.clearRetainingCapacity();
        self.cuts.clearRetainingCapacity();
        self.chord *= 4;
        for (seed) |t| try self.add(t);
        if (!try self.refine(capacity)) return error.GeometryTooLarge;
        return true;
    }

    fn added(self: *Face, v: Vertex) Error!u32 {
        try self.vertices.append(self.alloc, v);
        return @intCast(self.vertices.items.len - 1);
    }

    fn refine(self: *Face, limit: usize) Error!bool {
        const boundary = self.vertices.items.len;
        while (true) {
            try self.flip();
            // Sides first: once they follow the surface, few triangles need a
            // vertex of their own.
            if (self.unchecked.pop()) |side| {
                const edge = self.sides.getPtr(side) orelse continue;
                if (edge.flat) continue;
                const twin = self.sides.getPtr(.{ side[1], side[0] }) orelse continue;
                const left = edge.triangle;
                const right = twin.triangle;
                const a = self.vertices.items[side[0]];
                const b = self.vertices.items[side[1]];
                const at = try self.split(a, b) orelse {
                    edge.flat = true;
                    twin.flat = true;
                    continue;
                };
                if (try self.limited(left, side) or try self.limited(right, side)) continue;
                const c = self.opposite(left, side);
                const d = self.opposite(right, side);
                const mid = self.between(a, b, at);
                const v = self.vertices.items;
                if (!(proper(a.uv, mid.uv, v[c].uv) and proper(mid.uv, b.uv, v[c].uv) and
                    proper(b.uv, mid.uv, v[d].uv) and proper(mid.uv, a.uv, v[d].uv)))
                {
                    edge.flat = true;
                    twin.flat = true;
                    continue;
                }
                if (self.vertices.items.len - boundary >= limit) return false;
                const m = try self.added(mid);
                _ = self.sides.remove(side);
                _ = self.sides.remove(.{ side[1], side[0] });
                try self.set(left, .{ side[0], m, c });
                try self.set(right, .{ side[1], m, d });
                try self.add(.{ m, side[1], c });
                try self.add(.{ m, side[0], d });
            } else if (self.uninspected.pop()) |index| {
                self.waiting.items[index] = false;
                const inside = try self.bulge(index) orelse continue;
                if (self.vertices.items.len - boundary >= limit) return false;
                const m = try self.added(inside);
                const t = self.triangles.items[index];
                try self.set(index, .{ t[0], t[1], m });
                try self.add(.{ t[1], t[2], m });
                try self.add(.{ t[2], t[0], m });
            } else return true;
        }
    }
};

test "a doubly curved face with a hole follows its surface and keeps its boundary" {
    const fixture = @import("../testing/step_fixture.zig");
    const text = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((0.,2.,1.));#3=IFCCARTESIANPOINT((0.,4.,0.));",
        "#4=IFCCARTESIANPOINT((2.,0.,1.));#5=IFCCARTESIANPOINT((2.,2.,4.));#6=IFCCARTESIANPOINT((2.,4.,1.));",
        "#7=IFCCARTESIANPOINT((4.,0.,0.));#8=IFCCARTESIANPOINT((4.,2.,1.));#9=IFCCARTESIANPOINT((4.,4.,0.));",
        "#10=IFCBSPLINESURFACEWITHKNOTS(2,2,((#1,#2,#3),(#4,#5,#6),(#7,#8,#9)),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.);",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try @import("../parser/parser.zig").parseBytes(a, text, "patch.ifc");
    defer file.deinit();
    const e = file.byId(10).?;
    var work: Work = .{};
    const spline = try Spline.read(&file, a, &work, e);
    var ctx = Context{ .alloc = a, .file = &file, .work = &work, .quality = .{ .chord_error = 0.002, .max_angle = 0.1, .max_segments = 4096 } };
    // The patch covers x and y evenly, so a loop's plan is its parameters.
    var loops: [2][]u32 = undefined;
    for (&loops, [_]UV{ .{ 0, 1 }, .{ 0.4, 0.6 } }, 0..) |*loop, range, hole| {
        const corners = [4]UV{ .{ range[0], range[0] }, .{ range[1], range[0] }, .{ range[1], range[1] }, .{ range[0], range[1] } };
        loop.* = try a.alloc(u32, 4 * 24);
        for (loop.*, 0..) |*id, i| {
            const p = corners[i / 24];
            const q = corners[(i / 24 + 1) % 4];
            id.* = @intCast(ctx.verts.items.len);
            try ctx.verts.append(a, spline.at(.{ lerp(.{ p[0], q[0] }, ratio(i % 24, 24)), lerp(.{ p[1], q[1] }, ratio(i % 24, 24)) }).point);
        }
        if (hole == 1) std.mem.reverse(u32, loop.*);
    }
    const boundary = ctx.verts.items.len;
    try std.testing.expect(try signedArea(&ctx, e, true, loops[0]) > 0);
    try std.testing.expect(try signedArea(&ctx, e, true, loops[1]) < 0);
    // The hole may come first.
    try append(&ctx, e, true, &.{ loops[1], loops[0] });
    try std.testing.expect(ctx.verts.items.len > boundary);
    var plan: f64 = 0;
    var sides: std.AutoHashMapUnmanaged(Side, void) = .empty;
    for (ctx.tris.items) |t| {
        const p = [3]V{ ctx.verts.items[t[0]], ctx.verts.items[t[1]], ctx.verts.items[t[2]] };
        plan += vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]))[2] / 2;
        const centre = vec.scale(vec.add(p[0], vec.add(p[1], p[2])), 1.0 / 3.0);
        try std.testing.expect((try spline.locate(centre, null, 0)).distance < 0.004);
        for (0..3) |i| try sides.put(a, .{ t[i], t[(i + 1) % 3] }, {});
    }
    try std.testing.expectApproxEqAbs(@as(f64, 16 - 0.64), plan, 1e-9);
    for (loops) |loop| for (loop, 0..) |id, i| {
        const next = loop[(i + 1) % loop.len];
        try std.testing.expect(sides.contains(.{ id, next }) and !sides.contains(.{ next, id }));
    };
}

test "a face whose sides are all straight still follows the surface inside" {
    const fixture = @import("../testing/step_fixture.zig");
    // S(u, v) = (u, v, u v (1 - u - v)) as a biquadratic net. It vanishes on
    // all three sides of the triangle u, v >= 0, u + v <= 1.
    const text = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((0.,0.5,0.));#3=IFCCARTESIANPOINT((0.,1.,0.));",
        "#4=IFCCARTESIANPOINT((0.5,0.,0.));#5=IFCCARTESIANPOINT((0.5,0.5,0.25));#6=IFCCARTESIANPOINT((0.5,1.,0.));",
        "#7=IFCCARTESIANPOINT((1.,0.,0.));#8=IFCCARTESIANPOINT((1.,0.5,0.));#9=IFCCARTESIANPOINT((1.,1.,-1.));",
        "#10=IFCBSPLINESURFACEWITHKNOTS(2,2,((#1,#2,#3),(#4,#5,#6),(#7,#8,#9)),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.);",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try @import("../parser/parser.zig").parseBytes(a, text, "triangle.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = a, .file = &file, .work = &work, .quality = .{ .chord_error = 0.001, .max_angle = 0.5, .max_segments = 4096 } };
    try ctx.verts.appendSlice(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } });
    try append(&ctx, file.byId(10).?, true, &.{&.{ 0, 1, 2 }});
    var volume: f64 = 0;
    for (ctx.tris.items) |t| {
        const p = [3]V{ ctx.verts.items[t[0]], ctx.verts.items[t[1]], ctx.verts.items[t[2]] };
        const plan = vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]))[2] / 2;
        try std.testing.expect(plan > 0);
        volume += plan * (p[0][2] + p[1][2] + p[2][2]) / 3;
        for ([_]V{ .{ 1, 1, 1 }, .{ 4, 1, 1 }, .{ 1, 4, 1 }, .{ 1, 1, 4 } }) |weights| {
            var q: V = @splat(0);
            for (weights, p) |w, corner| q = vec.add(q, vec.scale(corner, w / (weights[0] + weights[1] + weights[2])));
            try std.testing.expect(@abs(q[2] - q[0] * q[1] * (1 - q[0] - q[1])) < 0.0015);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 / 120.0), volume, 5e-4);
    // Its three sides are shared with other faces, so none may be split.
    var boundary: usize = 0;
    for (ctx.tris.items) |t| for (0..3) |i| {
        if (t[i] < 3 and t[(i + 1) % 3] < 3) boundary += 1;
    };
    try std.testing.expectEqual(3, boundary);
}

test "a spline face retries its interior once at the vertex limit only for display" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var net: [9][4]f64 = undefined;
    for (&net, 0..) |*p, i| p.* = .{ @floatFromInt(i / 3), @floatFromInt(i % 3), if (i == 4) 1 else 0, 1 };
    const basis = try nurbs.Basis.init(2, &.{ 0, 0, 0, 1, 1, 1 });
    const seed = &[_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
    for ([_]bool{ false, true }) |display| {
        var work: Work = .{};
        var face = Face{
            .alloc = a,
            .work = &work,
            .surface = .{ .spline = .{ .net = .{ .u = basis, .v = basis, .net = &net }, .closed = @splat(false), .limits = @splat(.{ 0, 1 }), .work = &work } },
            .origin = @splat(0),
            .scale = @splat(1),
            .extent = 2,
            .chord = 0.01,
            .turn = 1.5,
        };
        for ([_]UV{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |uv| try face.vertices.append(a, face.vertex(uv));
        if (!display) {
            try std.testing.expectError(error.GeometryTooLarge, face.tessellate(seed, 20, false));
        } else {
            try std.testing.expect(try face.tessellate(seed, 20, true));
            try std.testing.expectEqual(0.04, face.chord);
            try std.testing.expect(face.vertices.items.len > 4 and face.vertices.items.len <= 24);
            try std.testing.expectEqual(2 * face.vertices.items.len - 6, face.triangles.items.len);
        }
    }
}

test "a bump between the samples of a coarse net is found by its knots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var work: Work = .{};
    // A flat 8 by 8 sheet of 1 by 1 cells with a single raised corner.
    var net: [81][4]f64 = undefined;
    for (&net, 0..) |*h, i| h.* = .{ @floatFromInt(i / 9), @floatFromInt(i % 9), if (i == 9 * 3 + 6) 0.5 else 0, 1 };
    const basis = try nurbs.Basis.init(1, &.{ 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 8 });
    var face = Face{
        .alloc = a,
        .work = &work,
        .surface = .{ .spline = .{ .net = .{ .u = basis, .v = basis, .net = &net }, .closed = @splat(false), .limits = @splat(.{ 0, 8 }), .work = &work } },
        .origin = @splat(0),
        .scale = @splat(0.125),
        .extent = 8,
        .chord = 0.01,
        .turn = 0.2,
    };
    for ([_]UV{ .{ 0, 0 }, .{ 8, 0 }, .{ 8, 8 }, .{ 0, 8 } }) |uv| try face.vertices.append(a, face.vertex(uv));
    try face.add(.{ 0, 1, 2 });
    try face.add(.{ 0, 2, 3 });
    try std.testing.expect(try face.refine(max_added));
    var peak: f64 = 0;
    for (face.vertices.items) |v| peak = @max(peak, v.point[2]);
    try std.testing.expect(peak > 0.45);
}

test "uneven knots hide no bump, however narrow, from a triangle or a side" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One raised control point of a flat degree 1 net, close to a corner, far
    // from any even sample, and on the diagonal side of the triangle.
    for ([_]struct { [2]f64, [2]f64 }{
        .{ .{ 0.01, 0.02 }, .{ 0.01, 0.02 } },
        .{ .{ 0.3001, 0.3002 }, .{ 0.4303, 0.4304 } },
        .{ .{ 0.3701, 0.3702 }, .{ 0.6299, 0.63 } },
    }) |case| {
        errdefer std.debug.print("bump at {any}\n", .{case});
        const u = [4]f64{ 0, case[0][0], case[0][1], 1 };
        const v = [4]f64{ 0, case[1][0], case[1][1], 1 };
        const Writer = @import("../testing/brep_writer.zig").Writer;
        var w = Writer{ .a = a };
        var rows: [4][]const u8 = undefined;
        for (u, &rows, 0..) |x, *row, i| {
            var ids: [4]u64 = undefined;
            for (v, &ids, 0..) |y, *id, j| id.* = try w.point(.{ x, y, if (i == 1 and j == 1) 0.1 else 0 });
            row.* = try w.refs(&ids);
        }
        const id = try w.put("IFCBSPLINESURFACEWITHKNOTS(1,1,({s},{s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(2,1,1,2),(2,1,1,2),(0.,{e},{e},1.),(0.,{e},{e},1.),.UNSPECIFIED.)", .{ rows[0], rows[1], rows[2], rows[3], u[1], u[2], v[1], v[2] });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var ctx = Context{ .alloc = a, .file = &file, .work = &work, .quality = .{ .chord_error = 0.001, .max_angle = 0.5, .max_segments = 4096 } };
        // Its four sides lie on the flat border of the net.
        try ctx.verts.appendSlice(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } });
        try append(&ctx, file.byId(id).?, true, &.{&.{ 0, 1, 2, 3 }});
        var peak: f64 = 0;
        for (ctx.verts.items) |p| peak = @max(peak, p[2]);
        try std.testing.expect(peak > 0.099);
        if (case[0][0] != 0.01) continue;
        // The reported case: a single triangle, of which no side sees the bump.
        ctx.verts.shrinkRetainingCapacity(4);
        ctx.tris.clearRetainingCapacity();
        try append(&ctx, file.byId(id).?, true, &.{&.{ 0, 1, 3 }});
        const spline = try Spline.read(&file, a, &work, file.byId(id).?);
        // Splitting at the knots keeps the four slopes to a few hundred.
        try std.testing.expect(ctx.tris.items.len < 1000);
        for (ctx.tris.items) |t| for (0..13) |i| for (0..13 - i) |j| {
            const weights = V{ ratio(i, 12), ratio(j, 12), 1 - ratio(i + j, 12) };
            var q: V = @splat(0);
            for (weights, t) |weight, corner| q = vec.add(q, vec.scale(ctx.verts.items[corner], weight));
            try std.testing.expect((try spline.locate(q, .{ q[0], q[1] }, 0.00101)).distance <= 0.00101);
        };
    }
}

test "a hole on a surface that wraps in both directions moves in each on its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Writer = @import("../testing/brep_writer.zig").Writer;
    var w = Writer{ .a = a };
    // A square ring: both directions of a bilinear net close.
    var rows: [5][]const u8 = undefined;
    for ([_]UV{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 }, .{ 1, 0 } }, &rows) |d, *row| {
        var ids: [5]u64 = undefined;
        for ([_]UV{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 }, .{ 1, 0 } }, &ids) |s, *id| id.* = try w.point(.{ d[0] * (4 + s[0]), d[1] * (4 + s[0]), s[1] });
        row.* = try w.refs(&ids);
    }
    const id = try w.put("IFCBSPLINESURFACEWITHKNOTS(1,1,({s},{s},{s},{s},{s}),.UNSPECIFIED.,.T.,.T.,.F.,(2,1,1,1,2),(2,1,1,1,2),(0.,1.,2.,3.,4.),(0.,1.,2.,3.,4.),.UNSPECIFIED.)", .{ rows[0], rows[1], rows[2], rows[3], rows[4] });
    var file = try w.parse();
    defer file.deinit();
    var work: Work = .{};
    const spline = try Spline.read(&file, a, &work, file.byId(id).?);
    try std.testing.expectEqual([2]bool{ true, true }, spline.closed);
    // The outer loop crosses only the U seam, or both; the hole starts on the
    // other side of it.
    for ([_]UV{ .{ 3.5, 1.2 }, .{ 1.2, 3.5 }, .{ 3.5, 3.5 } }) |low| {
        var ctx = Context{ .alloc = a, .file = &file, .work = &work, .quality = null };
        var loops: [2][]u32 = undefined;
        for (&loops, [_]UV{ .{ 0, 1 }, .{ 0.6, 0.8 } }, 0..) |*loop, range, hole| {
            const corners = [4]UV{ .{ range[0], range[0] }, .{ range[1], range[0] }, .{ range[1], range[1] }, .{ range[0], range[1] } };
            loop.* = try a.alloc(u32, 4 * 20);
            for (loop.*, 0..) |*vertex, i| {
                const p = corners[i / 20];
                const q = corners[(i / 20 + 1) % 4];
                vertex.* = @intCast(ctx.verts.items.len);
                try ctx.verts.append(a, spline.at(.{ low[0] + lerp(.{ p[0], q[0] }, ratio(i % 20, 20)), low[1] + lerp(.{ p[1], q[1] }, ratio(i % 20, 20)) }).point);
            }
            if (hole == 1) std.mem.reverse(u32, loop.*);
        }
        try append(&ctx, file.byId(id).?, true, &loops);
        try std.testing.expect(ctx.tris.items.len > 160);
    }
}
