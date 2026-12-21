//! Tessellation of a curved advanced face with any boundary, including holes.
//! The boundary vertices are shared with the neighbouring faces: they keep
//! their positions and no vertex is ever added between two of them. The face
//! is triangulated in the surface's parameter plane, then only its interior
//! edges are split until the triangles follow the surface.
const std = @import("std");
const mapping = @import("mapping.zig");
const nurbs = @import("nurbs.zig");
const pure_mesh = @import("pure_mesh.zig");
const vec = @import("vec.zig");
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

    const Hit = struct { uv: UV, distance: f64 };

    pub fn read(file: *const IfcFile, alloc: A, e: Entity) Error!Spline {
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
            return .{ .net = net, .closed = .{ net.closed()[0], false }, .limits = .{ net.u.domain(), endless } };
        }
        const net = try nurbs.Surface.read(file, alloc, e);
        return .{ .net = net, .closed = net.closed(), .limits = .{ net.u.domain(), net.v.domain() } };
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
    pub fn locate(self: Spline, p: V, previous: ?UV, tolerance: f64) Hit {
        if (previous) |start| {
            const hit = self.descend(p, start);
            if (hit.distance <= tolerance) return hit;
        }
        var best = Hit{ .uv = undefined, .distance = std.math.inf(f64) };
        const nu = 2 * (self.net.u.knots.len - self.net.u.degree);
        const nv = 2 * (self.net.v.knots.len - self.net.v.degree);
        for (0..nu + 1) |i| for (0..nv + 1) |j| {
            const seed = UV{ lerp(self.net.u.domain(), ratio(i, nu)), lerp(self.net.v.domain(), ratio(j, nv)) };
            const distance = vec.distance(self.at(seed).point, p);
            if (distance < best.distance) best = .{ .uv = seed, .distance = distance };
        };
        return if (std.math.isFinite(best.distance)) self.descend(p, best.uv) else best;
    }

    // Gauss-Newton. A step that leaves an open side slides along that side.
    fn descend(self: Spline, p: V, start: UV) Hit {
        var best = Hit{ .uv = start, .distance = vec.distance(self.at(start).point, p) };
        for (0..32) |_| {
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
                const bounded = std.math.clamp(best.uv[i] + step[i], self.limits[i][0], self.limits[i][1]) - best.uv[i];
                if (bounded == step[i]) continue;
                const other = 1 - i;
                const size = vec.dot(slopes[other], slopes[other]);
                step[i] = bounded;
                step[other] = if (size > 0) (g[other] - bounded * b) / size else 0;
            }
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
        return .{ .spline = try Spline.read(ctx.file, ctx.alloc, e) };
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
        const out = try ctx.alloc.alloc(UV, loop.len);
        const wraps = self.period();
        // Exporters approximate intersection curves with splines that run
        // slightly off the surface. Neighbours share those samples, so they
        // stay in place, but reject a boundary of a different surface.
        const tolerance = switch (self) {
            .cylinder => |c| c.radius * 0.02,
            .spline => diameter: {
                var bounds = Bounds{};
                for (loop) |id| bounds.add(ctx.verts.items[id]);
                break :diameter vec.distance(bounds.min, bounds.max) * 0.002;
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
                    const hit = s.locate(p, previous, tolerance);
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
        return out;
    }
};

const Bounds = struct {
    min: V = @splat(std.math.inf(f64)),
    max: V = @splat(-std.math.inf(f64)),
    fn add(self: *Bounds, p: V) void {
        for (&self.min, &self.max, p) |*lo, *hi, x| {
            lo.* = @min(lo.*, x);
            hi.* = @max(hi.*, x);
        }
    }
};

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
    const surface = try Surface.read(ctx, e);
    const metric = surface.metric();
    if (!(metric[0] > 0 and metric[1] > 0 and std.math.isFinite(metric[0] + metric[1]))) return invalid;
    const rings = try ctx.alloc.alloc([]UV, loops.len);
    var outer: usize = 0;
    var count: usize = 0;
    for (loops, rings, 0..) |loop, *ring, i| {
        ring.* = try surface.unwrap(ctx, loop);
        count += loop.len;
        if (@abs(area(ring.*)) > @abs(area(rings[outer]))) outer = i;
    }
    // Move every hole next to the outer loop on a surface that wraps around.
    const wraps = surface.period();
    for (rings, 0..) |ring, i| if (i != outer) {
        const shift = for ([_]f64{ 0, 1, -1, 2, -2 }) |k| {
            const by = UV{ k * wraps[0], k * wraps[1] };
            if (contains(rings[outer], .{ ring[0][0] + by[0], ring[0][1] + by[1] })) break by;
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
    if (count > 4096) return error.GeometryTooLarge;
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
        try face.add(t);
    }
    try face.refine();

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

/// A constrained Delaunay triangulation in length-scaled parameters. Sides
/// without a twin are the face boundary.
const Face = struct {
    alloc: A,
    surface: Surface,
    origin: UV,
    scale: UV,
    extent: f64,
    chord: f64,
    turn: f64,
    vertices: std.ArrayListUnmanaged(Vertex) = .empty,
    triangles: std.ArrayListUnmanaged([3]u32) = .empty,
    sides: std.AutoHashMapUnmanaged(Side, u32) = .empty,
    unflipped: std.ArrayListUnmanaged(Side) = .empty,
    unchecked: std.ArrayListUnmanaged(Side) = .empty,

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
            try self.sides.put(self.alloc, side, index);
            try self.unflipped.append(self.alloc, side);
            try self.unchecked.append(self.alloc, side);
        }
    }

    fn opposite(self: Face, index: u32, side: Side) u32 {
        for (self.triangles.items[index]) |id| if (id != side[0] and id != side[1]) return id;
        unreachable;
    }

    fn flip(self: *Face) Error!void {
        while (self.unflipped.pop()) |side| {
            const left = self.sides.get(side) orelse continue;
            const right = self.sides.get(.{ side[1], side[0] }) orelse continue;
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

    // An arc of sagitta s over a half chord c turns by 4 atan(s / c).
    fn follows(self: Face, a: Vertex, b: Vertex) bool {
        const spline = self.surface == .spline;
        const line = vec.sub(b.point, a.point);
        const square = vec.dot(line, line);
        const stops: []const f64 = if (spline) &.{ 0.25, 0.5, 0.75 } else &.{0.5};
        for (stops) |t| {
            const d = vec.sub(self.between(a, b, t).point, a.point);
            const along = if (square > 0) std.math.clamp(vec.dot(d, line) / square, 0, 1) else 0;
            const sagitta = vec.length(vec.sub(d, vec.scale(line, along)));
            if (!(sagitta <= self.chord)) return false;
            // A crease or an apex keeps its angle at any scale. Stop once it
            // is too small to see.
            if (sagitta <= self.extent * @as(f64, if (spline) 1e-5 else 1e-9)) continue;
            if (4 * std.math.atan2(sagitta, @sqrt(square) / 2) > self.turn) return false;
        }
        return true;
    }

    // The boundary stays as the neighbouring face sampled it. Next to a side
    // that is too coarse itself, splitting any shorter edge gains nothing and
    // would approach that side forever.
    fn limited(self: Face, index: u32, side: Side) bool {
        const v = self.vertices.items;
        const length = vec.distance2(v[side[0]].uv, v[side[1]].uv);
        const t = self.triangles.items[index];
        for (t, 0..) |a, i| {
            const b = t[(i + 1) % 3];
            if (self.sides.contains(.{ b, a }) or vec.distance2(v[a].uv, v[b].uv) < length) continue;
            if (!self.follows(v[a], v[b])) return true;
        }
        return false;
    }

    fn refine(self: *Face) Error!void {
        try self.flip();
        const boundary = self.vertices.items.len;
        while (self.unchecked.pop()) |side| {
            const left = self.sides.get(side) orelse continue;
            const right = self.sides.get(.{ side[1], side[0] }) orelse continue;
            const a = self.vertices.items[side[0]];
            const b = self.vertices.items[side[1]];
            if (self.follows(a, b) or self.limited(left, side) or self.limited(right, side)) continue;
            if (self.vertices.items.len - boundary >= max_added) return error.GeometryTooLarge;
            const c = self.opposite(left, side);
            const d = self.opposite(right, side);
            const m: u32 = @intCast(self.vertices.items.len);
            try self.vertices.append(self.alloc, self.between(a, b, 0.5));
            _ = self.sides.remove(side);
            _ = self.sides.remove(.{ side[1], side[0] });
            try self.set(left, .{ side[0], m, c });
            try self.set(right, .{ side[1], m, d });
            try self.add(.{ m, side[1], c });
            try self.add(.{ m, side[0], d });
            try self.flip();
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
    const spline = try Spline.read(&file, a, e);
    var ctx = Context{ .alloc = a, .file = &file, .quality = .{ .chord_error = 0.002, .max_angle = 0.1, .max_segments = 4096 } };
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
        try std.testing.expect(spline.locate(centre, null, 0).distance < 0.004);
        for (0..3) |i| try sides.put(a, .{ t[i], t[(i + 1) % 3] }, {});
    }
    try std.testing.expectApproxEqAbs(@as(f64, 16 - 0.64), plan, 1e-9);
    for (loops) |loop| for (loop, 0..) |id, i| {
        const next = loop[(i + 1) % loop.len];
        try std.testing.expect(sides.contains(.{ id, next }) and !sides.contains(.{ next, id }));
    };
}
