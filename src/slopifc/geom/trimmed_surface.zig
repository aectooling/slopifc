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
const curve_quality = @import("curve_quality.zig");
const tax = @import("taxonomy.zig");
const units = @import("../units.zig");
const advanced_brep = @import("advanced_brep.zig");
const Work = @import("work.zig").Work;
const Context = advanced_brep.Context;
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const A = std.mem.Allocator;
const V = vec.Vec3;
const UV = vec.Vec2;
const Error = mapping.Error;
const invalid = error.MalformedGeometry;
const unsupported = error.UnsupportedEntity;
const max_added = 65536;
/// Leaves room in the item's arena for the output mesh.
const max_display = 48 * 1024;
const large_face = 4096;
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

/// A sphere in the stereographic plane that leaves out one point, the pole.
/// Any point will do that the face does not hold: the plane then has neither a
/// seam nor a singular point. It keeps angles and circles, so a Delaunay
/// triangulation of the plane is one of the sphere.
const Sphere = struct {
    centre: V,
    radius: f64,
    x: V = .{ 1, 0, 0 },
    y: V = .{ 0, 1, 0 },
    pole: V = .{ 0, 0, -1 },

    fn setPole(self: *Sphere, pole: V) void {
        self.pole = pole;
        const side: V = if (@abs(pole[0]) < 0.6) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        self.y = vec.normalize(vec.cross(side, pole)).?;
        // Counterclockwise seen from outside, opposite the pole.
        self.x = vec.cross(self.y, vec.scale(pole, -1));
    }

    fn project(self: Sphere, p: V) UV {
        const d = vec.normalize(vec.sub(p, self.centre)) orelse return @splat(std.math.inf(f64));
        const t = 1 / (1 - vec.dot(d, self.pole));
        return .{ vec.dot(d, self.x) * t, vec.dot(d, self.y) * t };
    }

    fn at(self: Sphere, uv: UV) V {
        const square = uv[0] * uv[0] + uv[1] * uv[1];
        const flat = vec.add(vec.scale(self.x, 2 * uv[0]), vec.scale(self.y, 2 * uv[1]));
        return vec.add(self.centre, vec.scale(vec.add(flat, vec.scale(self.pole, square - 1)), self.radius / (1 + square)));
    }

    /// Choose a pole outside a face that lies to the left of its loops. Around
    /// each loop's own normal the sphere is on the other side of that loop.
    fn avoid(self: *Sphere, ctx: *Context, loops: []const []const u32) Error!void {
        const d = @sqrt(1.0 / 3.0);
        const spare = [_]V{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 }, .{ d, d, d }, .{ d, d, -d }, .{ d, -d, d }, .{ d, -d, -d }, .{ -d, d, d }, .{ -d, d, -d }, .{ -d, -d, d }, .{ -d, -d, -d } };
        var best: ?V = null;
        var furthest: f64 = 0;
        for (0..loops.len + spare.len) |i| {
            if (i >= loops.len and best != null) break;
            const pole = if (i < loops.len) vec.scale(self.normalOf(ctx, loops[i]) orelse continue, -1) else spare[i - loops.len];
            self.setPole(pole);
            var clearance: f64 = 2;
            // Of a face that holds the pole, each loop bounds a hole.
            // Outside a connected face, exactly one loop projects CCW.
            var positive: usize = 0;
            var finite = true;
            for (loops) |loop| {
                try ctx.work.spend(16 * loop.len);
                var sum: f64 = 0;
                const last_p = ctx.verts.items[loop[loop.len - 1]];
                var a = self.project(last_p);
                var prev_u = vec.normalize(vec.sub(last_p, self.centre)) orelse return invalid;
                for (loop) |id| {
                    const p = ctx.verts.items[id];
                    const b = self.project(p);
                    sum += a[0] * b[1] - a[1] * b[0];
                    a = b;
                    const curr_u = vec.normalize(vec.sub(p, self.centre)) orelse return invalid;
                    clearance = @min(clearance, vec.distance(curr_u, pole));
                    if (vec.normalize(vec.add(prev_u, curr_u))) |mid_u| {
                        clearance = @min(clearance, vec.distance(mid_u, pole));
                    }
                    prev_u = curr_u;
                }
                if (!std.math.isFinite(sum)) {
                    finite = false;
                    break;
                }
                if (sum > 0) positive += 1;
            }
            if (!finite or positive != 1 or clearance <= furthest) continue;
            furthest = clearance;
            best = pole;
        }
        if (!(furthest > 1e-6)) return unsupported;
        self.setPole(best.?);
    }

    fn normalOf(self: Sphere, ctx: *Context, loop: []const u32) ?V {
        var sum: V = @splat(0);
        for (loop, 0..) |id, i| {
            const next = loop[(i + 1) % loop.len];
            sum = vec.add(sum, vec.cross(vec.sub(ctx.verts.items[id], self.centre), vec.sub(ctx.verts.items[next], self.centre)));
        }
        return vec.normalize(sum);
    }
};

/// U runs around the axis and V around the tube.
const Torus = struct {
    frame: mapping.Mat4,
    major: f64,
    minor: f64,

    fn locate(self: Torus, p: V) struct { uv: UV, distance: f64 } {
        const d = vec.sub(p, self.frame.transformPoint(@splat(0)));
        const x = vec.dot(d, self.frame.transformVec(.{ 1, 0, 0 }));
        const y = vec.dot(d, self.frame.transformVec(.{ 0, 1, 0 }));
        const z = vec.dot(d, self.frame.transformVec(.{ 0, 0, 1 }));
        const out = vec.length2(.{ x, y }) - self.major;
        return .{ .uv = .{ std.math.atan2(y, x), std.math.atan2(z, out) }, .distance = @abs(vec.length2(.{ out, z }) - self.minor) };
    }

    fn at(self: Torus, uv: UV) V {
        const r = self.major + self.minor * @cos(uv[1]);
        return self.frame.transformPoint(.{ r * @cos(uv[0]), r * @sin(uv[0]), self.minor * @sin(uv[1]) });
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
            if (!profile.isType("IFCARBITRARYOPENPROFILEDEF") and !profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) return unsupported;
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

/// A surface of revolution whose generator is a B-spline or NURBS curve.
/// U is the revolution angle around `axis_dir` (periodic with period tau)
/// and V is the curve parameter along `curve` (periodic when the curve closes).
pub const Revolution = struct {
    curve: nurbs.Curve,
    axis_origin: V,
    axis_dir: V,
    v_closed: bool,
    v_domain: UV,
    max_radius: f64,
    work: *Work,

    pub const Hit = struct { uv: UV, distance: f64 };

    pub fn read(file: *const IfcFile, alloc: A, work: *Work, e: Entity) Error!Revolution {
        if (!e.isType("IFCSURFACEOFREVOLUTION")) return unsupported;
        const profile = file.refAt(e, 0) orelse return invalid;
        if (!profile.isType("IFCARBITRARYOPENPROFILEDEF") and !profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) return unsupported;
        const curve_ent = file.refAt(profile, 2) orelse return invalid;
        const local_curve = try nurbs.Curve.read(file, alloc, curve_ent);
        const frame = if ((e.valueAt(1) orelse return invalid) == .omitted) mapping.Mat4.identity() else try placement(file, e, 1);
        const axis_ent = file.refAt(e, 2) orelse return invalid;
        if (!axis_ent.isType("IFCAXIS1PLACEMENT")) return invalid;
        const local_origin = try mapping.curvePoint(file, axis_ent.valueAt(0) orelse return invalid);
        const local_dir = mapping.strictPlacementDirection(file, axis_ent, 1, 3, .{ 0, 0, 1 }) orelse return invalid;

        const curve = try local_curve.transformed(alloc, frame);
        const axis_origin = frame.transformPoint(local_origin);
        const axis_dir = vec.normalize(frame.transformVec(local_dir)) orelse return invalid;
        const v_domain = curve.basis.domain();
        const p0 = curve.at(v_domain[0]).point;
        const p1 = curve.at(v_domain[1]).point;
        const v_closed = vec.distance(p0, p1) <= 1e-9 * @max(1.0, vec.length(p0));

        var max_radius: f64 = 0;
        var has_active_span = false;
        var spans = curve.basis.spans();
        const steps = curve.basis.degree + 2;
        while (spans.next()) |span| {
            if (!curve.constantSpan(curve.basis.find(0.5 * (span[0] + span[1])))) has_active_span = true;
            for (0..steps + 1) |i| {
                try work.spend(32 + 3 * (curve.basis.degree + 1));
                const v = lerp(span, ratio(i, steps));
                const rel = vec.sub(curve.at(v).point, axis_origin);
                const h = vec.dot(rel, axis_dir);
                const r = vec.length(vec.sub(rel, vec.scale(axis_dir, h)));
                if (!std.math.isFinite(r)) return invalid;
                max_radius = @max(max_radius, r);
            }
        }
        if (!has_active_span or !(max_radius > 0)) return invalid;
        return .{
            .curve = curve,
            .axis_origin = axis_origin,
            .axis_dir = axis_dir,
            .v_closed = v_closed,
            .v_domain = v_domain,
            .max_radius = max_radius,
            .work = work,
        };
    }

    pub fn cost(self: Revolution) u64 {
        return 32 + 3 * (self.curve.basis.degree + 1);
    }

    pub fn wrapV(self: Revolution, v: f64) f64 {
        return if (self.v_closed)
            self.v_domain[0] + @mod(v - self.v_domain[0], self.v_domain[1] - self.v_domain[0])
        else
            std.math.clamp(v, self.v_domain[0], self.v_domain[1]);
    }

    pub fn wrap(self: Revolution, uv: UV) UV {
        return .{ @mod(uv[0], std.math.tau), self.wrapV(uv[1]) };
    }

    pub fn profileRH(self: Revolution, v: f64) struct { height: f64, radius: f64, radial: V, dh: f64, dradial: V } {
        const s = self.curve.at(self.wrapV(v));
        const rel = vec.sub(s.point, self.axis_origin);
        const h = vec.dot(rel, self.axis_dir);
        const radial = vec.sub(rel, vec.scale(self.axis_dir, h));
        const dh = vec.dot(s.tangent, self.axis_dir);
        const dradial = vec.sub(s.tangent, vec.scale(self.axis_dir, dh));
        return .{ .height = h, .radius = vec.length(radial), .radial = radial, .dh = dh, .dradial = dradial };
    }

    pub fn at(self: Revolution, uv: UV) nurbs.Surface.Sample {
        const q = self.wrap(uv);
        const prof = self.profileRH(q[1]);
        const perp = vec.cross(self.axis_dir, prof.radial);
        const cu = @cos(q[0]);
        const su = @sin(q[0]);
        const rot_radial = vec.add(vec.scale(prof.radial, cu), vec.scale(perp, su));
        const point = vec.add(self.axis_origin, vec.add(vec.scale(self.axis_dir, prof.height), rot_radial));
        const du = vec.cross(self.axis_dir, rot_radial);
        const dperp = vec.cross(self.axis_dir, prof.dradial);
        const dv = vec.add(vec.scale(self.axis_dir, prof.dh), vec.add(vec.scale(prof.dradial, cu), vec.scale(dperp, su)));
        return .{ .point = point, .du = du, .dv = dv };
    }

    pub fn metric(self: Revolution) UV {
        var sum_u: f64 = 0;
        var sum_v: f64 = 0;
        for (0..25) |i| {
            const v = lerp(self.v_domain, (ratio(i, 25) + 0.02));
            const s = self.at(.{ 0, v });
            sum_u += vec.length(s.du) / 25.0;
            sum_v += vec.length(s.dv) / 25.0;
        }
        return .{ @max(sum_u, 0.1 * self.max_radius), sum_v };
    }

    pub fn betweenV(self: Revolution, lo: f64, hi: f64) Knots {
        const basis = self.curve.basis;
        const range = self.v_domain;
        const period = if (self.v_closed) range[1] - range[0] else 0;
        const shift = if (period > 0) period * @floor((lo - range[0]) / period) else 0;
        return .{ .basis = basis, .period = period, .shift = shift, .index = basis.find(lo - shift) + 1, .last = lo, .end = hi };
    }

    fn meridianDist(self: Revolution, v: f64, rp: f64, hp: f64) f64 {
        const prof = self.profileRH(v);
        return vec.length2(.{ prof.radius - rp, prof.height - hp });
    }

    fn descendV(self: Revolution, rp: f64, hp: f64, start_v: f64) Error!struct { v: f64, dist: f64 } {
        var best_v = self.wrapV(start_v);
        var best_d = self.meridianDist(best_v, rp, hp);
        const pole_eps = 1e-12 * @max(1.0, self.max_radius, rp);
        for (0..32) |_| {
            try self.work.spend(4 * self.cost());
            const prof = self.profileRH(best_v);
            const er = rp - prof.radius;
            const eh = hp - prof.height;
            var step: f64 = 0;
            if (prof.radius > pole_eps) {
                const drv = vec.dot(prof.radial, prof.dradial) / prof.radius;
                const denom = drv * drv + prof.dh * prof.dh;
                if (denom > 0) step = (er * drv + eh * prof.dh) / denom;
            } else {
                const dr_len = vec.length(prof.dradial);
                const denom = dr_len * dr_len + prof.dh * prof.dh;
                if (denom > 0) {
                    const s_pos = (rp * dr_len + eh * prof.dh) / denom;
                    const s_neg = (-rp * dr_len + eh * prof.dh) / denom;
                    if (s_pos > 0) step = s_pos else if (s_neg < 0) step = s_neg;
                }
            }
            if (!std.math.isFinite(step) or step == 0) break;
            if (!self.v_closed) step = std.math.clamp(best_v + step, self.v_domain[0], self.v_domain[1]) - best_v;
            if (step == 0) break;
            var improved = false;
            for (0..12) |_| {
                const cand = self.wrapV(best_v + step);
                const d = self.meridianDist(cand, rp, hp);
                if (d < best_d) {
                    best_v = cand;
                    best_d = d;
                    improved = true;
                    break;
                }
                step *= 0.5;
            }
            if (!improved) break;
        }
        return .{ .v = best_v, .dist = best_d };
    }

    fn hitAtV(self: Revolution, p: V, rad_p: V, rp: f64, v: f64, previous: ?UV) Hit {
        const prof = self.profileRH(v);
        const pole_eps = 1e-12 * @max(1.0, self.max_radius, rp);
        const u = if (prof.radius > pole_eps and rp > pole_eps)
            std.math.atan2(vec.dot(self.axis_dir, vec.cross(prof.radial, rad_p)), vec.dot(prof.radial, rad_p))
        else if (previous) |prev|
            prev[0]
        else
            0.0;
        const uv = UV{ u, v };
        return .{ .uv = uv, .distance = vec.distance(self.at(uv).point, p) };
    }

    /// Nearest surface point via 1D projection in the meridian (r, h) half-plane
    /// followed by exact analytic azimuth recovery.
    pub fn locate(self: Revolution, p: V, previous: ?UV, tolerance: f64) Error!Hit {
        const rel_p = vec.sub(p, self.axis_origin);
        const hp = vec.dot(rel_p, self.axis_dir);
        const rad_p = vec.sub(rel_p, vec.scale(self.axis_dir, hp));
        const rp = vec.length(rad_p);
        if (previous) |start| {
            const res = try self.descendV(rp, hp, start[1]);
            const hit = self.hitAtV(p, rad_p, rp, res.v, previous);
            if (hit.distance <= tolerance) return hit;
        }
        var best_v = self.v_domain[0];
        var best_d = std.math.inf(f64);
        var spans = self.curve.basis.spans();
        const steps = self.curve.basis.degree + 2;
        while (spans.next()) |span| {
            for (0..steps + 1) |i| {
                try self.work.spend(self.cost());
                const v = lerp(span, ratio(i, steps));
                const d = self.meridianDist(v, rp, hp);
                if (d < best_d) {
                    best_d = d;
                    best_v = v;
                }
            }
        }
        if (!std.math.isFinite(best_d)) return .{ .uv = .{ 0, self.v_domain[0] }, .distance = std.math.inf(f64) };
        const res = try self.descendV(rp, hp, best_v);
        return self.hitAtV(p, rad_p, rp, res.v, previous);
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
        return initKnots(if (spline) |s| s.between(axis, range[0], range[1]) else null, range, parts);
    }

    fn initKnots(knots: ?Knots, range: UV, parts: usize) Samples {
        var self = Samples{ .knots = knots, .parts = parts, .from = range[0], .to = range[0], .end = range[1] };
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
    sphere: Sphere,
    torus: Torus,
    spline: Spline,
    revolution: Revolution,

    fn read(ctx: *Context, e: Entity) Error!Surface {
        if (e.isType("IFCCYLINDRICALSURFACE")) {
            const radius = try number(e, 1);
            if (!(radius > 0)) return invalid;
            return .{ .cylinder = .{ .frame = try placement(ctx.file, e, 0), .radius = radius } };
        }
        if (e.isType("IFCSPHERICALSURFACE")) {
            const radius = try number(e, 1);
            if (!(radius > 0)) return invalid;
            return .{ .sphere = .{ .centre = (try placement(ctx.file, e, 0)).transformPoint(@splat(0)), .radius = radius } };
        }
        if (e.isType("IFCTOROIDALSURFACE")) {
            const torus = Torus{ .frame = try placement(ctx.file, e, 0), .major = try number(e, 1), .minor = try number(e, 2) };
            // MajorLargerMinor: otherwise the surface crosses itself.
            if (!(torus.minor > 0 and torus.minor < torus.major)) return invalid;
            return .{ .torus = torus };
        }
        if (e.isType("IFCSURFACEOFREVOLUTION")) {
            return .{ .revolution = try Revolution.read(ctx.file, ctx.alloc, ctx.work, e) };
        }
        return .{ .spline = try Spline.read(ctx.file, ctx.alloc, ctx.work, e) };
    }

    fn at(self: Surface, uv: UV) V {
        return switch (self) {
            .cylinder => |c| c.frame.transformPoint(.{ c.radius * @cos(uv[0]), c.radius * @sin(uv[0]), uv[1] }),
            .spline => |s| s.at(uv).point,
            .revolution => |r| r.at(uv).point,
            inline .sphere, .torus => |s| s.at(uv),
        };
    }

    /// Zero for a direction that does not wrap around.
    fn period(self: Surface) UV {
        switch (self) {
            .cylinder => return .{ std.math.tau, 0 },
            .sphere => return .{ 0, 0 },
            .torus => return @splat(std.math.tau),
            .spline => |s| {
                var result: UV = .{ 0, 0 };
                for (&result, s.limits, s.closed) |*p, limit, closed| if (closed) {
                    p.* = limit[1] - limit[0];
                };
                return result;
            },
            .revolution => |r| return .{ std.math.tau, if (r.v_closed) r.v_domain[1] - r.v_domain[0] else 0 },
        }
    }

    /// Model length per unit of each parameter, averaged over the surface.
    fn metric(self: Surface) UV {
        switch (self) {
            .cylinder => |c| return .{ c.radius, 1 },
            .sphere => |c| return @splat(2 * c.radius),
            // A step departs from the surface by its radius times the square of
            // its angle. Weigh both directions alike in that.
            .torus => |t| return .{ @sqrt(t.minor * (t.major + t.minor)), t.minor },
            .spline => |s| {
                var sum: UV = .{ 0, 0 };
                for (0..25) |i| {
                    const p = s.at(.{ lerp(s.net.u.domain(), (ratio(i % 5, 5) + 0.1)), lerp(s.net.v.domain(), (ratio(i / 5, 5) + 0.1)) });
                    sum[0] += vec.length(p.du) / 25;
                    sum[1] += vec.length(p.dv) / 25;
                }
                return sum;
            },
            .revolution => |r| return r.metric(),
        }
    }

    /// Parameters of a closed boundary loop, continuous across any seam.
    fn unwrap(self: Surface, ctx: *Context, loop: []const u32) Error!Ring {
        if (loop.len > max_boundary) return error.GeometryTooLarge;
        const out = try ctx.alloc.alloc(UV, loop.len);
        const wraps = self.period();
        const tolerance = switch (self) {
            inline .cylinder, .sphere => |c| ctx.roundTolerance(loop, c.radius),
            .torus => |t| ctx.roundTolerance(loop, t.minor),
            .spline, .revolution => spline: {
                const box = ctx.corners(loop);
                const diameter = vec.distance(box[0], box[1]);
                break :spline if (ctx.approximate) diameter * 0.002 else mapping.sourceTolerance(ctx.file, &box, diameter);
            },
        };
        for (loop, out, 0..) |id, *uv, i| {
            const p = ctx.verts.items[id];
            const previous: ?UV = if (i == 0) null else out[i - 1];
            const distance = switch (self) {
                .sphere => |c| hit: {
                    uv.* = c.project(p);
                    break :hit @abs(vec.distance(p, c.centre) - c.radius);
                },
                inline .cylinder, .torus => |c| hit: {
                    const hit = c.locate(p);
                    uv.* = hit.uv;
                    break :hit hit.distance;
                },
                .spline => |s| hit: {
                    const hit = try s.locate(p, previous, tolerance);
                    uv.* = hit.uv;
                    break :hit hit.distance;
                },
                .revolution => |r| hit: {
                    const hit = try r.locate(p, previous, tolerance);
                    uv.* = hit.uv;
                    break :hit hit.distance;
                },
            };
            if (!(distance <= tolerance)) return invalid;
            if (previous) |q| uv.* = nearest(uv.*, q, wraps);
        }
        // At a collapsed/singular boundary parameter (where a whole interval of
        // parameters maps to one 3D corner), prefer the endpoint of that interval
        // that aligns the incident boundary edges with the surface.
        if (self == .spline and out.len >= 3) {
            const probe = nearest(out[0], out[out.len - 1], wraps);
            const is_wrapping = @abs(probe[0] - out[0][0]) > wraps[0] / 2 or @abs(probe[1] - out[0][1]) > wraps[1] / 2;
            if (!is_wrapping) {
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
        } else if (self == .revolution and out.len >= 3) {
            const probe = nearest(out[0], out[out.len - 1], wraps);
            const is_wrapping = @abs(probe[0] - out[0][0]) > wraps[0] / 2 or @abs(probe[1] - out[0][1]) > wraps[1] / 2;
            if (!is_wrapping) {
                const r = self.revolution;
                const pole_tol = 1e-9 * @max(1.0, r.max_radius);
                for (0..out.len) |i| {
                    if (r.profileRH(out[i][1]).radius > pole_tol) continue;
                    const prev = (i + out.len - 1) % out.len;
                    const next = (i + 1) % out.len;
                    if (r.profileRH(out[prev][1]).radius <= pole_tol or r.profileRH(out[next][1]).radius <= pole_tol) continue;
                    out[i][0] = 0.5 * (out[prev][0] + out[next][0]);
                }
            }
        }
        const back = nearest(out[0], out[out.len - 1], wraps);
        return .{ .ids = loop, .uv = out, .turn = .{ back[0] - out[0][0], back[1] - out[0][1] } };
    }
};

const Ring = struct {
    ids: []const u32,
    uv: []UV,
    /// What a loop around the whole surface gains on its way: a multiple of the
    /// period. Such a loop alone does not bound a parameter region.
    turn: UV,

    fn wraps(self: Ring, period: UV) bool {
        return @abs(self.turn[0]) > period[0] / 2 or @abs(self.turn[1]) > period[1] / 2;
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
    const ring = try surface.unwrap(ctx, loop);
    if (ring.wraps(surface.period())) return unsupported;
    const value = area(ring.uv);
    return if (same_sense) value else -value;
}

/// The loops of a face on a sphere, which lies to their left, without the seams
/// that they follow in both directions. What is left bounds the face, and may be
/// nothing. A seam belongs to this face alone, so its samples are not missed.
fn withoutSeams(ctx: *Context, loops: []const []const u32, same_sense: bool) Error![]const []const u32 {
    var next: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var sides: std.AutoHashMapUnmanaged(Side, void) = .empty;
    for (loops) |loop| for (loop, 0..) |from, i| {
        const to = loop[(i + 1) % loop.len];
        const side: Side = if (same_sense) .{ from, to } else .{ to, from };
        if (sides.remove(.{ side[1], side[0] })) continue;
        if ((try sides.getOrPut(ctx.alloc, side)).found_existing) return invalid;
    };
    var kept = sides.keyIterator();
    while (kept.next()) |side| {
        // Two loops that touch in a vertex.
        if ((try next.getOrPut(ctx.alloc, side[0])).found_existing) return unsupported;
        next.putAssumeCapacity(side[0], side[1]);
    }
    var out: std.ArrayListUnmanaged([]const u32) = .empty;
    for (loops) |loop| for (loop) |start| {
        var at = (next.fetchRemove(start) orelse continue).value;
        var ring: std.ArrayListUnmanaged(u32) = .empty;
        try ring.append(ctx.alloc, start);
        while (at != start) {
            try ring.append(ctx.alloc, at);
            at = (next.fetchRemove(at) orelse return invalid).value;
        }
        if (ring.items.len < 3) return invalid;
        try out.append(ctx.alloc, ring.items);
    };
    return out.items;
}

/// A whole sphere has no boundary. Give it an equator and draw both halves.
fn wholeSphere(ctx: *Context, e: Entity, sphere: Sphere, same_sense: bool) Error!void {
    const n = if (ctx.quality) |q| try q.segments(sphere.radius, std.math.tau, 4) else 32;
    if (n > max_boundary) return error.GeometryTooLarge;
    const rings = [2][]u32{ try ctx.alloc.alloc(u32, n), try ctx.alloc.alloc(u32, n) };
    for (0..n) |i| {
        const angle = std.math.tau * ratio(i, n);
        rings[0][i] = @intCast(ctx.verts.items.len);
        rings[1][n - 1 - i] = rings[0][i];
        try ctx.verts.append(ctx.alloc, vec.add(sphere.centre, vec.scale(.{ @cos(angle), @sin(angle), 0 }, sphere.radius)));
    }
    for (rings) |ring| try append(ctx, e, same_sense, &.{ring});
}

/// Do two segments of the parameter plane meet?
fn meet(a: UV, b: UV, c: UV, d: UV) bool {
    for (0..2) |k| if (@max(a[k], b[k]) < @min(c[k], d[k]) or @max(c[k], d[k]) < @min(a[k], b[k])) return false;
    return orient(a, b, c) * orient(a, b, d) <= 0 and orient(c, d, a) * orient(c, d, b) <= 0;
}

fn plus(a: UV, b: UV, times: f64) UV {
    return .{ a[0] + times * b[0], a[1] + times * b[1] };
}

/// A band around the surface has two loops, neither of which bounds a region.
/// Cut it from one to the other. The ring runs along the first loop, over the
/// cut, back along the second and over the cut again; the last side closes it.
fn cutBand(ctx: *Context, surface: Surface, first: Ring, second: Ring, others: []const Ring, same_sense: bool) Error!Ring {
    const period = surface.period();
    const metric = surface.metric();
    for (first.turn, second.turn, period) |a, b, p| {
        if (@abs(a + b) > p / 2) return unsupported;
        if (p > 0 and @abs(a) > 1.5 * p) return unsupported;
    }
    if (first.wraps(.{ period[0], std.math.inf(f64) }) and first.wraps(.{ std.math.inf(f64), period[1] })) return unsupported;
    const n = first.uv.len;
    const m = second.uv.len;
    const ids = try ctx.alloc.alloc(u32, n + m + 2);
    const uv = try ctx.alloc.alloc(UV, n + m + 2);
    const across: usize = if (@abs(first.turn[0]) > period[0] / 2) 1 else 0;
    const turns = [_]f64{ 0, 1, -1, 2, -2 };
    // On a torus the loops bound two bands. The face lies to their left.
    var offset: UV = @splat(0);
    var smallest = std.math.inf(f64);
    for (turns) |k| {
        if (k != 0 and period[across] == 0) break;
        var by: UV = @splat(0);
        by[across] = k * period[across];
        joined(ids, uv, first, second, 0, 0, by);
        const size = if (same_sense) area(uv) else -area(uv);
        if (size > 0 and size < smallest) {
            smallest = size;
            offset = by;
        }
    }
    if (!std.math.isFinite(smallest)) return invalid;
    var total = n + m;
    for (others) |ring| total += ring.uv.len;
    for (0..n) |i| {
        try ctx.work.spend(64 * total);
        const start = plus(first.uv[i], first.turn, 1);
        var j: usize = 0;
        var by = offset;
        var least = std.math.inf(f64);
        for (second.uv, 0..) |p, k| for (turns) |t| {
            const shift = plus(offset, first.turn, t);
            const q = plus(p, shift, 1);
            const length = vec.length2(.{ (q[0] - start[0]) * metric[0], (q[1] - start[1]) * metric[1] });
            if (length < least) {
                least = length;
                j = k;
                by = shift;
            }
        };
        const cut = [2]UV{ start, plus(second.uv[j], by, 1) };
        if (crosses(cut, first, @splat(0), first.turn, i) or crosses(cut, second, offset, first.turn, j)) continue;
        const clear = for (others) |ring| {
            for (turns) |t| {
                var shift: UV = @splat(0);
                shift[across] = t * period[across];
                if (crosses(cut, ring, shift, first.turn, null)) break;
            } else continue;
            break false;
        } else true;
        if (!clear) continue;
        joined(ids, uv, first, second, i, j, by);
        return .{ .ids = ids, .uv = uv, .turn = @splat(0) };
    }
    return unsupported;
}

/// Does a cut meet a loop, wherever that repeats around the surface? The two
/// sides at the vertex where the cut itself begins or ends do not count.
fn crosses(cut: [2]UV, ring: Ring, offset: UV, period: UV, own: ?usize) bool {
    for (ring.uv, 0..) |p, i| {
        const next = (i + 1) % ring.uv.len;
        if (own) |k| if (i == k or next == k) continue;
        const q = if (next == 0) plus(ring.uv[0], ring.turn, 1) else ring.uv[next];
        for ([_]f64{ 0, 1, -1, 2, -2 }) |t| {
            const shift = plus(offset, period, t);
            if (meet(cut[0], cut[1], plus(p, shift, 1), plus(q, shift, 1))) return true;
        }
    }
    return false;
}

/// The first loop from vertex i once around, then the second from vertex j.
fn joined(ids: []u32, uv: []UV, first: Ring, second: Ring, i: usize, j: usize, by: UV) void {
    const n = first.uv.len;
    for ([_]Ring{ first, second }, [_]usize{ i, j }, [_]UV{ @splat(0), by }, [_]usize{ 0, n + 1 }) |ring, start, shift, at| {
        for (0..ring.uv.len + 1) |k| {
            const from = start + k;
            ids[at + k] = ring.ids[from % ring.uv.len];
            uv[at + k] = plus(plus(ring.uv[from % ring.uv.len], shift, 1), ring.turn, if (from >= ring.uv.len) 1 else 0);
        }
    }
}

/// Sample both sides of a cut alike, as if the file had an edge there.
fn sampleCut(ctx: *Context, face: *Face, ring: *Ring, corner: usize) Error!void {
    var points: std.ArrayListUnmanaged(UV) = .empty;
    const a = ring.uv[corner];
    const b = ring.uv[corner + 1];
    var todo: std.ArrayListUnmanaged(UV) = .empty;
    try todo.append(ctx.alloc, .{ 0, 1 });
    while (todo.pop()) |range| {
        const from = face.vertex(.{ lerp(.{ a[0], b[0] }, range[0]), lerp(.{ a[1], b[1] }, range[0]) });
        const to = face.vertex(.{ lerp(.{ a[0], b[0] }, range[1]), lerp(.{ a[1], b[1] }, range[1]) });
        if (try face.split(from, to)) |at| {
            if (points.items.len + todo.items.len > max_boundary) return error.GeometryTooLarge;
            const mid = lerp(range, at);
            try todo.append(ctx.alloc, .{ mid, range[1] });
            try todo.append(ctx.alloc, .{ range[0], mid });
        } else if (range[1] < 1) try points.append(ctx.alloc, .{ lerp(.{ a[0], b[0] }, range[1]), lerp(.{ a[1], b[1] }, range[1]) });
    }
    const n = points.items.len;
    const ids = try ctx.alloc.alloc(u32, ring.ids.len + 2 * n);
    const uv = try ctx.alloc.alloc(UV, ids.len);
    const last = ring.uv[ring.uv.len - 1];
    @memcpy(ids[0 .. corner + 1], ring.ids[0 .. corner + 1]);
    @memcpy(uv[0 .. corner + 1], ring.uv[0 .. corner + 1]);
    @memcpy(ids[corner + 1 + n ..][0 .. ring.ids.len - corner - 1], ring.ids[corner + 1 ..]);
    @memcpy(uv[corner + 1 + n ..][0 .. ring.uv.len - corner - 1], ring.uv[corner + 1 ..]);
    for (points.items, 0..) |p, i| {
        const id: u32 = @intCast(ctx.verts.items.len);
        try ctx.verts.append(ctx.alloc, face.surface.at(p));
        ids[corner + 1 + i] = id;
        uv[corner + 1 + i] = p;
        ids[ids.len - 1 - i] = id;
        uv[uv.len - 1 - i] = .{ p[0] + last[0] - b[0], p[1] + last[1] - b[1] };
    }
    ring.ids = ids;
    ring.uv = uv;
}

/// Distance from point p to segment ab in normalized parameter coordinates.
fn pointSegmentDistanceScaled(p: UV, a: UV, b: UV, inv_tol: UV) f64 {
    const px = (p[0] - a[0]) * inv_tol[0];
    const py = (p[1] - a[1]) * inv_tol[1];
    const dx = (b[0] - a[0]) * inv_tol[0];
    const dy = (b[1] - a[1]) * inv_tol[1];
    const dd = dx * dx + dy * dy;
    const t = if (dd > 0) std.math.clamp((px * dx + py * dy) / dd, 0, 1) else 0;
    const ex = px - t * dx;
    const ey = py - t * dy;
    return @sqrt(ex * ex + ey * ey);
}

fn strictlyInsideFace(rings: []const Ring, p: UV, inv_tol: UV) bool {
    if (!contains(rings[0].uv, p)) return false;
    for (rings[1..]) |hole| if (contains(hole.uv, p)) return false;
    for (rings) |ring| {
        const uv = ring.uv;
        for (uv, 0..) |a, i| {
            const b = uv[(i + 1) % uv.len];
            if (pointSegmentDistanceScaled(p, a, b, inv_tol) <= 1) return false;
        }
    }
    return true;
}

fn properCross(a: UV, b: UV, c: UV, d: UV, eps: f64) bool {
    for (0..2) |k| if (@max(a[k], b[k]) <= @min(c[k], d[k]) + eps or @max(c[k], d[k]) <= @min(a[k], b[k]) + eps) return false;
    const o1 = orient(a, b, c);
    const o2 = orient(a, b, d);
    const o3 = orient(c, d, a);
    const o4 = orient(c, d, b);
    return ((o1 > eps and o2 < -eps) or (o1 < -eps and o2 > eps)) and
        ((o3 > eps and o4 < -eps) or (o3 < -eps and o4 > eps));
}

/// Detect periodic self-overlap when an unwrapped UV patch spans more than one
/// period in a periodic axis (for example a multi-turn seam-bounded torus loop).
fn overlapsPeriod(ctx: *Context, rings: []const Ring, tris: []const [3]u32, face: *const Face, wraps: UV) Error!bool {
    if (wraps[0] == 0 and wraps[1] == 0) return false;
    var lo: UV = @splat(std.math.inf(f64));
    var hi: UV = @splat(-std.math.inf(f64));
    for (rings[0].uv) |p| {
        lo = .{ @min(lo[0], p[0]), @min(lo[1], p[1]) };
        hi = .{ @max(hi[0], p[0]), @max(hi[1], p[1]) };
    }
    const span = UV{ hi[0] - lo[0], hi[1] - lo[1] };
    const over_u = wraps[0] > 0 and span[0] > wraps[0] * (1 + 1e-6);
    const over_v = wraps[1] > 0 and span[1] > wraps[1] * (1 + 1e-6);
    if (!over_u and !over_v) return false;
    // Doubly periodic surfaces cannot cover more area than one fundamental cell
    // without overlapping themselves.
    if (wraps[0] > 0 and wraps[1] > 0) {
        var net_area = @abs(area(rings[0].uv));
        for (rings[1..]) |hole| net_area -= @abs(area(hole.uv));
        if (net_area > wraps[0] * wraps[1] * (1 + 1e-6)) return true;
    }
    const max_ku: i32 = if (over_u) @intFromFloat(@ceil(span[0] / wraps[0])) else 0;
    const max_kv: i32 = if (over_v) @intFromFloat(@ceil(span[1] / wraps[1])) else 0;
    if (max_ku > 64 or max_kv > 64) return true;
    const tol = UV{
        if (wraps[0] > 0) 1e-6 * wraps[0] else 1e-6 * @max(1, span[0]),
        if (wraps[1] > 0) 1e-6 * wraps[1] else 1e-6 * @max(1, span[1]),
    };
    const inv_tol = UV{ 1 / tol[0], 1 / tol[1] };
    const cross_eps = 1e-9 * tol[0] * tol[1];
    // 1) Any interior triangle centroid landing strictly inside another periodic copy.
    for (tris) |t| {
        try ctx.work.spend(16 * rings[0].uv.len);
        const p0 = face.parameters(face.vertices.items[t[0]]);
        const p1 = face.parameters(face.vertices.items[t[1]]);
        const p2 = face.parameters(face.vertices.items[t[2]]);
        const c = UV{ (p0[0] + p1[0] + p2[0]) / 3, (p0[1] + p1[1] + p2[1]) / 3 };
        var ku: i32 = -max_ku;
        while (ku <= max_ku) : (ku += 1) {
            var kv: i32 = -max_kv;
            while (kv <= max_kv) : (kv += 1) {
                if (ku == 0 and kv == 0) continue;
                const q = UV{ c[0] + @as(f64, @floatFromInt(ku)) * wraps[0], c[1] + @as(f64, @floatFromInt(kv)) * wraps[1] };
                if (q[0] < lo[0] or q[0] > hi[0] or q[1] < lo[1] or q[1] > hi[1]) continue;
                if (strictlyInsideFace(rings, q, inv_tol)) return true;
            }
        }
    }
    // 2) Boundary edge midpoints strictly inside another copy, or proper edge crossings.
    const outer_uv = rings[0].uv;
    var ku: i32 = -max_ku;
    while (ku <= max_ku) : (ku += 1) {
        var kv: i32 = -max_kv;
        while (kv <= max_kv) : (kv += 1) {
            if (ku == 0 and kv == 0) continue;
            const shift = UV{ @as(f64, @floatFromInt(ku)) * wraps[0], @as(f64, @floatFromInt(kv)) * wraps[1] };
            if (hi[0] + shift[0] <= lo[0] + tol[0] or lo[0] + shift[0] >= hi[0] - tol[0]) continue;
            if (hi[1] + shift[1] <= lo[1] + tol[1] or lo[1] + shift[1] >= hi[1] - tol[1]) continue;
            try ctx.work.spend(16 * outer_uv.len * outer_uv.len);
            for (outer_uv, 0..) |a, i| {
                const b = outer_uv[(i + 1) % outer_uv.len];
                const sa = plus(a, shift, 1);
                const sb = plus(b, shift, 1);
                const mid = UV{ (sa[0] + sb[0]) / 2, (sa[1] + sb[1]) / 2 };
                if (mid[0] >= lo[0] and mid[0] <= hi[0] and mid[1] >= lo[1] and mid[1] <= hi[1]) {
                    if (strictlyInsideFace(rings, mid, inv_tol)) return true;
                }
                for (outer_uv, 0..) |c, j| {
                    const d = outer_uv[(j + 1) % outer_uv.len];
                    if (properCross(sa, sb, c, d, cross_eps)) return true;
                }
            }
        }
    }
    return false;
}

pub fn append(ctx: *Context, e: Entity, same_sense: bool, authored: []const []const u32) Error!void {
    var surface = try Surface.read(ctx, e);
    var loops = authored;
    if (surface == .sphere) {
        // Validate every authored vertex (including internal seam samples)
        // against the sphere before withoutSeams strips paired seam edges.
        for (authored) |loop| {
            if (loop.len == 0) continue;
            const tolerance = ctx.roundTolerance(loop, surface.sphere.radius);
            for (loop) |id| {
                if (!(@abs(vec.distance(ctx.verts.items[id], surface.sphere.centre) - surface.sphere.radius) <= tolerance)) return invalid;
            }
        }
        loops = try withoutSeams(ctx, authored, same_sense);
        if (loops.len == 0) return wholeSphere(ctx, e, surface.sphere, same_sense);
        try surface.sphere.avoid(ctx, loops);
    }
    var count: usize = 0;
    for (loops) |loop| count += loop.len;
    if (count > max_boundary) return error.GeometryTooLarge;
    const metric = surface.metric();
    if (!(metric[0] > 0 and metric[1] > 0 and std.math.isFinite(metric[0] + metric[1]))) return invalid;
    const wraps = surface.period();
    var rings = try ctx.alloc.alloc(Ring, loops.len);
    var around: usize = 0;
    for (loops, 0..) |loop, i| {
        rings[i] = try surface.unwrap(ctx, loop);
        if (!rings[i].wraps(wraps)) continue;
        // Bring the loops of a band to the front.
        if (around == 2) return unsupported;
        std.mem.swap(Ring, &rings[around], &rings[i]);
        around += 1;
    }
    const cut_at: ?usize = if (around == 0) null else rings[0].uv.len;
    if (around == 1) return unsupported;
    if (around == 2) {
        rings[1] = try cutBand(ctx, surface, rings[0], rings[1], rings[2..], same_sense);
        rings = rings[1..];
    }
    var outer: usize = 0;
    if (around == 0) for (rings, 0..) |ring, i| if (@abs(area(ring.uv)) > @abs(area(rings[outer].uv))) {
        outer = i;
    };
    // Move every hole next to the outer loop on a surface that wraps around.
    for (rings, 0..) |ring, i| if (i != outer) {
        const turns = [_]f64{ 0, 1, -1, 2, -2 };
        const shift = search: for (turns) |i_u| {
            for (turns) |i_v| {
                const by = UV{ i_u * wraps[0], i_v * wraps[1] };
                if (contains(rings[outer].uv, plus(ring.uv[0], by, 1))) break :search by;
            }
        } else return invalid;
        for (ring.uv) |*uv| uv.* = plus(uv.*, shift, 1);
    };
    std.mem.swap(Ring, &rings[0], &rings[outer]);
    if (surface == .torus and around == 0) {
        const signed = area(rings[0].uv);
        if (signed == 0) return invalid;
        // A contractible torus loop whose winding opposes same_sense bounds
        // the genus-1 complement rather than the loop's interior. Never flip it
        // into the interior patch.
        if ((signed > 0) != same_sense) return unsupported;
    }
    var extent: f64 = 0;
    for (rings[0].uv) |uv| {
        for (0..2) |k| extent = @max(extent, @abs(uv[k] - rings[0].uv[0][k]) * metric[k]);
    }
    if (!(extent > 0 and std.math.isFinite(extent))) return invalid;

    const chord = if (ctx.quality) |q| q.chord_error orelse return invalid else std.math.inf(f64);
    var face = Face{
        .alloc = ctx.alloc,
        .work = ctx.work,
        .surface = surface,
        .origin = rings[0].uv[0],
        .scale = .{ metric[0] / extent, metric[1] / extent },
        .extent = extent,
        // Where a surface bends both ways, the inside of a triangle can leave
        // it by a third more than its sides do, but not by any more than that.
        .chord = if (surface == .sphere or surface == .torus) 0.75 * chord else chord,
        .rim = if (surface == .sphere or surface == .torus) 1.001 * chord else null,
        // Neighbouring rim samples are up to one full step apart.
        .turn = 1.01 * if (ctx.quality) |q| q.max_angle else @as(f64, std.math.pi / 16.0),
    };
    if (ctx.spare) |spare| face.reuse(spare);
    defer ctx.spare = face;
    if (cut_at) |corner| try sampleCut(ctx, &face, &rings[0], corner);
    const flat = try ctx.alloc.alloc([]V, rings.len);
    for (rings, flat) |ring, *points| {
        points.* = try ctx.alloc.alloc(V, ring.uv.len);
        for (ring.uv, points.*) |uv, *p| {
            const vertex = face.vertex(uv);
            p.* = .{ vertex.uv[0], vertex.uv[1], 0 };
            try face.vertices.append(ctx.alloc, vertex);
        }
    }
    const up = V{ 0, 0, 1 };
    const strip_tris = if (flat.len == 1) try triangulateConvexStrip(ctx.alloc, face.vertices.items) else null;
    const triangles = if (strip_tris) |tris| tris else blk: {
        const cut = if (flat.len == 1) pure_mesh.triangulateLoop(ctx.alloc, flat[0], up) else pure_mesh.triangulateWithHoles(ctx.alloc, flat[0], flat[1..], up, null);
        break :blk cut catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MeshTooLarge => return error.GeometryTooLarge,
            else => return invalid,
        };
    };
    for (triangles) |t| {
        const v = face.vertices.items;
        if (!(orient(v[t[0]].uv, v[t[1]].uv, v[t[2]].uv) > 0)) return invalid;
    }
    if (try overlapsPeriod(ctx, rings, triangles, &face, wraps)) return invalid;
    for (triangles) |t| try face.add(t);
    if (!try face.refine(if (ctx.display) max_display else max_added)) return error.GeometryTooLarge;

    const table = try ctx.alloc.alloc(u32, face.vertices.items.len);
    var filled: usize = 0;
    for (rings) |ring| {
        @memcpy(table[filled..][0..ring.ids.len], ring.ids);
        filled += ring.ids.len;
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

fn orientExact(a: UV, b: UV, c: UV) f128 {
    const bx = @as(f128, b[0]) - @as(f128, a[0]);
    const by = @as(f128, b[1]) - @as(f128, a[1]);
    const cx = @as(f128, c[0]) - @as(f128, a[0]);
    const cy = @as(f128, c[1]) - @as(f128, a[1]);
    return bx * cy - by * cx;
}

/// O(N) zigzag triangulation for a simple weakly-convex CCW parameter ring
/// (such as a rectangular UV patch or a seam-cut ruled face). Avoids the O(N^2)
/// fan triangulation produced by ear clipping on long thin two-rail strips.
/// Requires exact non-negative turns in f128, no zero-length edges or
/// 180-degree fold-backs, winding number 1, and exact monotone chains (zero
/// tolerance); any ring failing these checks falls back to general ear clipping.
fn triangulateConvexStrip(alloc: A, verts: []const Vertex) Error!?[][3]u32 {
    const n = verts.len;
    if (n < 8) return null;
    const upperHalf = struct {
        fn check(e: UV) bool {
            return e[1] > 0 or (e[1] == 0 and e[0] >= 0);
        }
    }.check;
    var signed2: f128 = 0;
    var wraps: usize = 0;
    for (0..n) |i| {
        const a = verts[i].uv;
        const b = verts[(i + 1) % n].uv;
        const c = verts[(i + 2) % n].uv;
        const e1 = UV{ b[0] - a[0], b[1] - a[1] };
        const e2 = UV{ c[0] - b[0], c[1] - b[1] };
        const len1_sq = e1[0] * e1[0] + e1[1] * e1[1];
        const len2_sq = e2[0] * e2[0] + e2[1] * e2[1];
        if (!(len1_sq > 0 and len2_sq > 0 and std.math.isFinite(len1_sq + len2_sq))) return null;
        const turn = orientExact(a, b, c);
        if (!std.math.isFinite(turn) or turn < 0) return null;
        // Reject 180-degree fold-backs on collinear consecutive edges.
        const dot = (@as(f128, b[0]) - @as(f128, a[0])) * (@as(f128, c[0]) - @as(f128, b[0])) +
            (@as(f128, b[1]) - @as(f128, a[1])) * (@as(f128, c[1]) - @as(f128, b[1]));
        if (turn == 0 and !(dot > 0)) return null;
        if (upperHalf(e1) != upperHalf(e2) and upperHalf(e2)) {
            wraps += 1;
            if (wraps > 1) return null;
        }
        signed2 += @as(f128, a[0]) * @as(f128, b[1]) - @as(f128, a[1]) * @as(f128, b[0]);
    }
    if (!(signed2 > 0) or wraps != 1) return null;
    var lo_uv = verts[0].uv;
    var hi_uv = verts[0].uv;
    for (verts[1..]) |v| {
        lo_uv = .{ @min(lo_uv[0], v.uv[0]), @min(lo_uv[1], v.uv[1]) };
        hi_uv = .{ @max(hi_uv[0], v.uv[0]), @max(hi_uv[1], v.uv[1]) };
    }
    const axis: usize = if (hi_uv[0] - lo_uv[0] >= hi_uv[1] - lo_uv[1]) 0 else 1;
    const other: usize = 1 - axis;
    const sign: f64 = if (axis == 0) 1 else -1;
    var left: usize = 0;
    var right: usize = 0;
    for (1..n) |i| {
        const p = verts[i].uv;
        const l = verts[left].uv;
        if (p[axis] < l[axis] or (p[axis] == l[axis] and sign * p[other] < sign * l[other])) left = i;
        const r = verts[right].uv;
        if (p[axis] > r[axis] or (p[axis] == r[axis] and sign * p[other] > sign * r[other])) right = i;
    }
    if (left == right) return null;
    const lower_len = (right + n - left) % n + 1;
    const upper_len = (left + n - right) % n + 1;
    if (lower_len < 2 or upper_len < 2) return null;
    for (0..lower_len - 1) |k| {
        if (!(verts[(left + k + 1) % n].uv[axis] >= verts[(left + k) % n].uv[axis])) return null;
    }
    for (0..upper_len - 1) |k| {
        if (!(verts[(left + n - k - 1) % n].uv[axis] >= verts[(left + n - k) % n].uv[axis])) return null;
    }
    const tris = try alloc.alloc([3]u32, n - 2);
    var keep = false;
    defer if (!keep) alloc.free(tris);
    var out: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    if (lower_len > 2 and (upper_len == 2 or verts[(left + 1) % n].uv[axis] < verts[(left + n - 1) % n].uv[axis])) {
        i = 1;
    } else {
        j = 1;
    }
    while (out < n - 2) {
        const li: u32 = @intCast((left + i) % n);
        const uj: u32 = @intCast((left + n - j) % n);
        if (i + 1 == lower_len - 1 and j + 1 == upper_len - 1) {
            const t = [3]u32{ li, @intCast(right), uj };
            if (!(orientExact(verts[t[0]].uv, verts[t[1]].uv, verts[t[2]].uv) > 0 and orient(verts[t[0]].uv, verts[t[1]].uv, verts[t[2]].uv) > 0)) return null;
            tris[out] = t;
            out += 1;
            break;
        }
        const advance_lower = j + 1 == upper_len - 1 or
            (i + 1 < lower_len - 1 and verts[(left + i + 1) % n].uv[axis] <= verts[(left + n - j - 1) % n].uv[axis]);
        if (advance_lower) {
            const nxt: u32 = @intCast((left + i + 1) % n);
            const t = [3]u32{ li, nxt, uj };
            if (!(orientExact(verts[t[0]].uv, verts[t[1]].uv, verts[t[2]].uv) > 0 and orient(verts[t[0]].uv, verts[t[1]].uv, verts[t[2]].uv) > 0)) return null;
            tris[out] = t;
            out += 1;
            i += 1;
        } else {
            const nxt: u32 = @intCast((left + n - j - 1) % n);
            const t = [3]u32{ li, nxt, uj };
            if (!(orientExact(verts[t[0]].uv, verts[t[1]].uv, verts[t[2]].uv) > 0 and orient(verts[t[0]].uv, verts[t[1]].uv, verts[t[2]].uv) > 0)) return null;
            tris[out] = t;
            out += 1;
            j += 1;
        }
    }
    if (out != n - 2) return null;
    keep = true;
    return tris;
}

/// A constrained Delaunay triangulation in length-scaled parameters. Half-edges
/// without a twin (`twins[e] == none`) are the face boundary.
pub const Face = struct {
    const none = std.math.maxInt(u32);
    const InitEdge = struct { ends: u64, edge: u32 };

    alloc: A,
    work: *Work,
    surface: Surface,
    origin: UV,
    scale: UV,
    extent: f64,
    chord: f64,
    /// The chord error that the boundary was sampled with, if not the same.
    rim: ?f64 = null,
    turn: f64,
    vertices: std.ArrayListUnmanaged(Vertex) = .empty,
    triangles: std.ArrayListUnmanaged([3]u32) = .empty,
    /// Half-edge adjacency (`3 * tri + corner -> twin half-edge` or `none`).
    twins: std.ArrayListUnmanaged(u32) = .empty,
    /// Whether half-edge `e` has already met the chord/angle tolerance.
    flat_edges: std.ArrayListUnmanaged(bool) = .empty,
    flip_queued: std.ArrayListUnmanaged(bool) = .empty,
    check_queued: std.ArrayListUnmanaged(bool) = .empty,
    unflipped: std.ArrayListUnmanaged(u32) = .empty,
    unchecked: std.ArrayListUnmanaged(u32) = .empty,
    /// Triangles whose interior is still to be compared with the surface, and
    /// whether each triangle is among them.
    uninspected: std.ArrayListUnmanaged(u32) = .empty,
    waiting: std.ArrayListUnmanaged(bool) = .empty,
    /// Scratch buffer for pairing initial half-edges once before refinement.
    init_edges: std.ArrayListUnmanaged(InitEdge) = .empty,
    /// Where the side at hand crosses knot lines.
    cuts: std.ArrayListUnmanaged(f64) = .empty,
    /// Unsplittable boundary edges whose UV chords exceed the surface tolerance.
    coarse_edges: std.ArrayListUnmanaged(CoarseEdge) = .empty,

    const CoarseEdge = struct {
        a: UV,
        dir: UV,
        len: f64,
    };

    fn reuse(self: *Face, spare: Face) void {
        inline for (.{ "vertices", "triangles", "twins", "flat_edges", "flip_queued", "check_queued", "unflipped", "unchecked", "uninspected", "waiting", "init_edges", "cuts", "coarse_edges" }) |name| {
            @field(self, name) = @field(spare, name);
            @field(self, name).clearRetainingCapacity();
        }
    }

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
    }

    fn bind(self: *Face, e: u32, twin: u32, is_flat: bool) void {
        self.twins.items[e] = twin;
        self.flat_edges.items[e] = is_flat;
        if (twin != none) {
            self.twins.items[twin] = e;
            self.flat_edges.items[twin] = is_flat;
        }
    }

    fn queueFlip(self: *Face, e: u32) Error!void {
        const f = self.twins.items[e];
        if (f == none or self.flip_queued.items[e] or self.flip_queued.items[f]) return;
        self.flip_queued.items[e] = true;
        try self.unflipped.append(self.alloc, e);
    }

    fn queueCheck(self: *Face, e: u32) Error!void {
        const f = self.twins.items[e];
        if (f == none or self.flat_edges.items[e] or self.check_queued.items[e] or self.check_queued.items[f]) return;
        self.check_queued.items[e] = true;
        try self.unchecked.append(self.alloc, e);
    }

    fn queueTriangle(self: *Face, index: u32) Error!void {
        if ((self.surface != .spline and self.surface != .revolution) or self.waiting.items[index]) return;
        self.waiting.items[index] = true;
        try self.uninspected.append(self.alloc, index);
    }

    fn appendTriangleSlot(self: *Face, t: [3]u32) Error!u32 {
        const index: u32 = @intCast(self.triangles.items.len);
        try self.triangles.append(self.alloc, t);
        try self.waiting.append(self.alloc, false);
        try self.twins.appendSlice(self.alloc, &.{ none, none, none });
        try self.flat_edges.appendSlice(self.alloc, &.{ false, false, false });
        try self.flip_queued.appendSlice(self.alloc, &.{ false, false, false });
        try self.check_queued.appendSlice(self.alloc, &.{ false, false, false });
        return index;
    }

    /// Build flat O(1) half-edge adjacency from the initial triangles once.
    fn buildTopology(self: *Face) Error!void {
        const nt = self.triangles.items.len;
        const ne = 3 * nt;
        try self.twins.resize(self.alloc, ne);
        @memset(self.twins.items, none);
        try self.flat_edges.resize(self.alloc, ne);
        @memset(self.flat_edges.items, false);
        try self.flip_queued.resize(self.alloc, ne);
        @memset(self.flip_queued.items, false);
        try self.check_queued.resize(self.alloc, ne);
        @memset(self.check_queued.items, false);
        self.init_edges.clearRetainingCapacity();
        try self.init_edges.ensureTotalCapacity(self.alloc, ne);
        for (self.triangles.items, 0..) |t, ti| {
            inline for (0..3) |k| {
                const a = t[k];
                const b = t[(k + 1) % 3];
                self.init_edges.appendAssumeCapacity(.{
                    .ends = (@as(u64, @min(a, b)) << 32) | @max(a, b),
                    .edge = @intCast(3 * ti + k),
                });
            }
        }
        std.mem.sortUnstable(InitEdge, self.init_edges.items, {}, struct {
            fn less(_: void, p: InitEdge, q: InitEdge) bool {
                return p.ends < q.ends;
            }
        }.less);
        var start: usize = 0;
        while (start < ne) {
            var end = start + 1;
            while (end < ne and self.init_edges.items[end].ends == self.init_edges.items[start].ends) end += 1;
            const group = self.init_edges.items[start..end];
            start = end;
            if (group.len != 2) continue;
            const e = group[0].edge;
            const f = group[1].edge;
            if (self.triangles.items[e / 3][e % 3] == self.triangles.items[f / 3][f % 3]) continue;
            self.twins.items[e] = f;
            self.twins.items[f] = e;
            try self.queueFlip(e);
            try self.queueCheck(e);
        }
        self.coarse_edges.clearRetainingCapacity();
        for (self.twins.items, 0..) |twin, ei| {
            if (twin != none) continue;
            const t = self.triangles.items[ei / 3];
            const ek = ei % 3;
            const va = self.vertices.items[t[ek]];
            const vb = self.vertices.items[t[(ek + 1) % 3]];
            const off = (try self.bow(va, vb)).off;
            if (off <= (self.rim orelse self.chord) and self.gentle(off, vec.distance(va.point, vb.point))) continue;
            const d = UV{ vb.uv[0] - va.uv[0], vb.uv[1] - va.uv[1] };
            const len = vec.length2(d);
            if (len > 0) try self.coarse_edges.append(self.alloc, .{ .a = va.uv, .dir = .{ d[0] / len, d[1] / len }, .len = len });
        }
        if (self.surface == .spline or self.surface == .revolution) {
            for (0..nt) |ti| try self.queueTriangle(@intCast(ti));
        }
    }

    fn flip(self: *Face) Error!void {
        while (self.unflipped.pop()) |e| {
            self.flip_queued.items[e] = false;
            const f = self.twins.items[e];
            if (f == none) continue;
            const i = e / 3;
            const ek = e % 3;
            const j = f / 3;
            const fk = f % 3;
            const a = self.triangles.items[i][ek];
            const b = self.triangles.items[i][(ek + 1) % 3];
            const c = self.triangles.items[i][(ek + 2) % 3];
            const d = self.triangles.items[j][(fk + 2) % 3];
            const v = self.vertices.items;
            if (legal(v[a].uv, v[b].uv, v[c].uv, v[d].uv)) continue;
            // Never trade a side for a triangle that rounding could flatten.
            if (!(proper(v[a].uv, v[d].uv, v[c].uv) and proper(v[d].uv, v[b].uv, v[c].uv))) continue;
            const e_bc = 3 * i + (ek + 1) % 3;
            const e_ca = 3 * i + (ek + 2) % 3;
            const e_ad = 3 * j + (fk + 1) % 3;
            const e_db = 3 * j + (fk + 2) % 3;
            const t_bc = self.twins.items[e_bc];
            const f_bc = self.flat_edges.items[e_bc];
            const t_ca = self.twins.items[e_ca];
            const f_ca = self.flat_edges.items[e_ca];
            const t_ad = self.twins.items[e_ad];
            const f_ad = self.flat_edges.items[e_ad];
            const t_db = self.twins.items[e_db];
            const f_db = self.flat_edges.items[e_db];
            self.triangles.items[i] = .{ a, d, c };
            self.triangles.items[j] = .{ d, b, c };
            self.bind(3 * i + 0, t_ad, f_ad);
            self.bind(3 * i + 2, t_ca, f_ca);
            self.bind(3 * j + 0, t_db, f_db);
            self.bind(3 * j + 1, t_bc, f_bc);
            self.bind(3 * i + 1, 3 * j + 2, false);
            for ([_]u32{ 3 * i + 0, 3 * i + 2, 3 * j + 0, 3 * j + 1 }) |outer| {
                try self.queueFlip(outer);
                try self.queueCheck(outer);
            }
            try self.queueCheck(3 * i + 1);
            try self.queueTriangle(i);
            try self.queueTriangle(j);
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
            .cylinder, .sphere, .torus => 32,
            .spline => |s| s.net.cost(),
            .revolution => |r| r.cost(),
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
            // Along an asymptote the torus leaves a side to both ways.
            .sphere, .torus => parts = 4,
            .spline => |s| {
                parts = s.net.u.degree + s.net.v.degree;
                for (0..2) |k| {
                    var knots = s.between(k, @min(p[k], q[k]), @max(p[k], q[k]));
                    while (knots.next()) |x| try self.cuts.append(self.alloc, (x - p[k]) / (q[k] - p[k]));
                }
                std.mem.sort(f64, self.cuts.items, {}, std.sort.asc(f64));
            },
            .revolution => |r| {
                parts = @max(@as(usize, 4), r.curve.basis.degree + 1);
                var knots = r.betweenV(@min(p[1], q[1]), @max(p[1], q[1]));
                while (knots.next()) |x| try self.cuts.append(self.alloc, (x - p[1]) / (q[1] - p[1]));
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
        return sagitta <= self.chord and self.gentle(sagitta, chord);
    }

    fn gentle(self: Face, sagitta: f64, chord: f64) bool {
        // A crease or an apex keeps its angle at any scale. Stop once it is
        // too small to see.
        if (sagitta <= self.extent * @as(f64, if (self.surface == .spline or self.surface == .revolution) 1e-5 else 1e-9)) return true;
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
        var v: [3]Vertex = undefined;
        var p: [3]UV = undefined;
        for (t, &v, &p) |id, *corner, *uv| {
            corner.* = self.vertices.items[id];
            uv.* = self.parameters(corner.*);
        }
        var longest: f64 = 0;
        var longest_uv: f64 = 0;
        // The boundary keeps the chords of the neighbouring face. Beside a
        // coarse one, no interior vertex can bring the triangle any closer.
        var allowed: f64 = 0;
        for (0..3) |i| {
            const j = (i + 1) % 3;
            longest = @max(longest, vec.distance(v[i].point, v[j].point));
            longest_uv = @max(longest_uv, vec.distance2(v[i].uv, v[j].uv));
            if (self.twins.items[3 * index + i] == none) allowed = @max(allowed, (try self.bow(v[i], v[j])).off);
        }
        const normal = vec.normalize(vec.cross(vec.sub(v[1].point, v[0].point), vec.sub(v[2].point, v[0].point)));
        var worst: f64 = 0;
        var found: ?Vertex = null;
        const u_span = UV{ @min(p[0][0], p[1][0], p[2][0]), @max(p[0][0], p[1][0], p[2][0]) };
        var rows = switch (self.surface) {
            .spline => |spline| Samples.init(spline, 0, u_span, spline.net.u.degree + 1),
            .revolution => Samples.initKnots(null, u_span, 4),
            else => return null,
        };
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
            var columns = switch (self.surface) {
                .spline => |spline| Samples.init(spline, 1, range, spline.net.v.degree + 1),
                .revolution => |rev| Samples.initKnots(rev.betweenV(range[0], range[1]), range, rev.curve.basis.degree + 1),
                else => return null,
            };
            while (columns.next()) |x| {
                try self.charge(1);
                const inside = self.vertex(.{ u, x });
                const d = vec.sub(inside.point, v[0].point);
                // Three corners on one line, as beside a pole, have no plane.
                const off = if (normal) |up| @abs(vec.dot(d, up)) else @min(vec.length(d), vec.distance(inside.point, v[1].point), vec.distance(inside.point, v[2].point));
                if (off <= worst) continue;
                // The sides answer for a place that rounding puts on them.
                if (!(proper(v[0].uv, v[1].uv, inside.uv) and proper(v[1].uv, v[2].uv, inside.uv) and proper(v[2].uv, v[0].uv, inside.uv))) continue;
                if (self.shadowedByCoarseEdge(inside.uv, longest_uv)) continue;
                worst = off;
                found = inside;
            }
        }
        return if (worst <= allowed or self.flat(worst, longest)) null else found;
    }

    // True when inserting `pt` for a split of UV length `edge_len` would
    // encroach tightly alongside an unsplittable coarse boundary edge (such as
    // a straight or nearly straight 3D ruling that curves in parameter space).
    // Without this guard, Delaunay flips repeatedly pull newly inserted
    // midpoints into the boundary triangle and halve their distance to the
    // boundary edge until UV orientation collapses.
    fn shadowedByCoarseEdge(self: *const Face, pt: UV, edge_len: f64) bool {
        for (self.coarse_edges.items) |ce| {
            if (edge_len > ce.len) continue;
            const dx = pt[0] - ce.a[0];
            const dy = pt[1] - ce.a[1];
            const along = dx * ce.dir[0] + dy * ce.dir[1];
            if (along <= 0 or along >= ce.len) continue;
            const perp = @abs(dx * ce.dir[1] - dy * ce.dir[0]);
            if (perp < 0.05 * edge_len) return true;
        }
        return false;
    }

    // The boundary stays as the neighbouring face sampled it. Next to a side
    // that is too coarse itself, splitting any shorter edge gains nothing and
    // would approach that side forever.
    fn limited(self: *Face, index: u32, length: f64) Error!bool {
        const v = self.vertices.items;
        const t = self.triangles.items[index];
        for (t, 0..) |a, i| {
            const b = t[(i + 1) % 3];
            if (self.twins.items[3 * index + i] != none or vec.distance2(v[a].uv, v[b].uv) < length) continue;
            const off = (try self.bow(v[a], v[b])).off;
            if (!(off <= (self.rim orelse self.chord) and self.gentle(off, vec.distance(v[a].point, v[b].point)))) return true;
        }
        return false;
    }

    fn added(self: *Face, v: Vertex) Error!u32 {
        try self.vertices.append(self.alloc, v);
        return @intCast(self.vertices.items.len - 1);
    }

    /// Take the final size of a large face at once. An arena keeps what a
    /// buffer outgrows, which adds up to several times the buffers themselves.
    fn reserve(self: *Face, vertices: usize) Error!void {
        try self.vertices.ensureTotalCapacityPrecise(self.alloc, vertices);
        try self.triangles.ensureTotalCapacityPrecise(self.alloc, 2 * vertices);
        try self.waiting.ensureTotalCapacityPrecise(self.alloc, 2 * vertices);
        try self.uninspected.ensureTotalCapacityPrecise(self.alloc, 2 * vertices);
        try self.twins.ensureTotalCapacityPrecise(self.alloc, 6 * vertices);
        try self.flat_edges.ensureTotalCapacityPrecise(self.alloc, 6 * vertices);
        try self.flip_queued.ensureTotalCapacityPrecise(self.alloc, 6 * vertices);
        try self.check_queued.ensureTotalCapacityPrecise(self.alloc, 6 * vertices);
        try self.unflipped.ensureTotalCapacityPrecise(self.alloc, 6 * vertices);
        try self.unchecked.ensureTotalCapacityPrecise(self.alloc, 6 * vertices);
    }

    /// False if the face needs more than so many interior vertices.
    fn refine(self: *Face, limit: usize) Error!bool {
        try self.buildTopology();
        const boundary = self.vertices.items.len;
        var reserved = false;
        while (true) {
            if (!reserved and self.vertices.items.len >= boundary + large_face) {
                reserved = true;
                try self.reserve(@max(boundary, max_boundary) + limit);
            }
            try self.flip();
            // Sides first: once they follow the surface, few triangles need a
            // vertex of their own.
            if (self.unchecked.pop()) |e| {
                self.check_queued.items[e] = false;
                if (self.flat_edges.items[e]) continue;
                const f = self.twins.items[e];
                if (f == none) continue;
                const left = e / 3;
                const ek = e % 3;
                const right = f / 3;
                const fk = f % 3;
                const a_id = self.triangles.items[left][ek];
                const b_id = self.triangles.items[left][(ek + 1) % 3];
                const a = self.vertices.items[a_id];
                const b = self.vertices.items[b_id];
                const at = try self.split(a, b) orelse {
                    self.flat_edges.items[e] = true;
                    self.flat_edges.items[f] = true;
                    continue;
                };
                const length = vec.distance2(a.uv, b.uv);
                if (try self.limited(left, length) or try self.limited(right, length)) continue;
                const c = self.triangles.items[left][(ek + 2) % 3];
                const d = self.triangles.items[right][(fk + 2) % 3];
                const mid = self.between(a, b, at);
                if (self.shadowedByCoarseEdge(mid.uv, length)) continue;
                const v = self.vertices.items;
                // Never mark an out-of-tolerance edge flat when UV precision
                // collapses the split triangles; fail refinement instead.
                if (!(orient(a.uv, mid.uv, v[c].uv) > 0 and orient(mid.uv, b.uv, v[c].uv) > 0 and
                    orient(b.uv, mid.uv, v[d].uv) > 0 and orient(mid.uv, a.uv, v[d].uv) > 0))
                    return invalid;
                if (self.vertices.items.len - boundary >= limit) return false;
                const m = try self.added(mid);
                const e_bc = 3 * left + (ek + 1) % 3;
                const e_ca = 3 * left + (ek + 2) % 3;
                const e_ad = 3 * right + (fk + 1) % 3;
                const e_db = 3 * right + (fk + 2) % 3;
                const t_bc = self.twins.items[e_bc];
                const f_bc = self.flat_edges.items[e_bc];
                const t_ca = self.twins.items[e_ca];
                const f_ca = self.flat_edges.items[e_ca];
                const t_ad = self.twins.items[e_ad];
                const f_ad = self.flat_edges.items[e_ad];
                const t_db = self.twins.items[e_db];
                const f_db = self.flat_edges.items[e_db];
                self.triangles.items[left] = .{ a_id, m, c };
                self.triangles.items[right] = .{ b_id, m, d };
                const t2 = try self.appendTriangleSlot(.{ m, b_id, c });
                const t3 = try self.appendTriangleSlot(.{ m, a_id, d });
                self.bind(3 * left + 2, t_ca, f_ca);
                self.bind(3 * t2 + 1, t_bc, f_bc);
                self.bind(3 * right + 2, t_db, f_db);
                self.bind(3 * t3 + 1, t_ad, f_ad);
                self.bind(3 * left + 0, 3 * t3 + 0, false);
                self.bind(3 * left + 1, 3 * t2 + 2, false);
                self.bind(3 * t2 + 0, 3 * right + 0, false);
                self.bind(3 * right + 1, 3 * t3 + 2, false);
                for ([_]u32{
                    3 * left + 0, 3 * left + 1, 3 * left + 2,
                    3 * t2 + 0,   3 * t2 + 1,   3 * right + 1,
                    3 * right + 2, 3 * t3 + 1,
                }) |edge| {
                    try self.queueFlip(edge);
                    try self.queueCheck(edge);
                }
                for ([_]u32{ left, right, t2, t3 }) |tri| try self.queueTriangle(tri);
            } else if (self.uninspected.pop()) |index| {
                self.waiting.items[index] = false;
                const inside = try self.bulge(index) orelse continue;
                if (self.vertices.items.len - boundary >= limit) return false;
                const m = try self.added(inside);
                const t = self.triangles.items[index];
                const t01 = self.twins.items[3 * index + 0];
                const f01 = self.flat_edges.items[3 * index + 0];
                const t12 = self.twins.items[3 * index + 1];
                const f12 = self.flat_edges.items[3 * index + 1];
                const t20 = self.twins.items[3 * index + 2];
                const f20 = self.flat_edges.items[3 * index + 2];
                self.triangles.items[index] = .{ t[0], t[1], m };
                const t1 = try self.appendTriangleSlot(.{ t[1], t[2], m });
                const t2 = try self.appendTriangleSlot(.{ t[2], t[0], m });
                self.bind(3 * index + 0, t01, f01);
                self.bind(3 * t1 + 0, t12, f12);
                self.bind(3 * t2 + 0, t20, f20);
                self.bind(3 * index + 1, 3 * t1 + 2, false);
                self.bind(3 * t1 + 1, 3 * t2 + 2, false);
                self.bind(3 * t2 + 1, 3 * index + 2, false);
                for ([_]u32{
                    3 * index + 0, 3 * index + 1,
                    3 * t1 + 0,    3 * t1 + 1,
                    3 * t2 + 0,    3 * t2 + 1,
                }) |edge| {
                    try self.queueFlip(edge);
                    try self.queueCheck(edge);
                }
                for ([_]u32{ index, t1, t2 }) |tri| try self.queueTriangle(tri);
            } else return true;
        }
    }
};

const StandaloneError = Error || error{SegmentCapExceeded};

pub fn supportsStandalone(item: Entity) bool {
    return item.isType("IFCBSPLINESURFACEWITHKNOTS") or
        item.isType("IFCRATIONALBSPLINESURFACEWITHKNOTS") or
        item.isType("IFCRECTANGULARTRIMMEDSURFACE");
}

/// Tessellate a standalone `IfcBSplineSurfaceWithKnots`,
/// `IfcRationalBSplineSurfaceWithKnots`, or `IfcRectangularTrimmedSurface`
/// item from a `Body`/`Surface3D` representation. Supports display coarsening
/// on internal work limits (with `culprit` reporting for `resource_limit`)
/// while strictly enforcing explicit `max_segments` caps without weakening
/// them, and fails closed on unsupported basis surfaces or invalid trim domains.
pub fn collectStandalone(
    file: *const IfcFile,
    alloc: A,
    item: Entity,
    transform: mapping.Mat4,
    quality: ?curve_quality.Resolved,
    work: *Work,
    culprit: *?u64,
    display: bool,
) Error!tax.Faceted {
    if (!supportsStandalone(item)) return unsupported;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var ctx = Context{
        .file = file,
        .alloc = arena.allocator(),
        .work = work,
        .quality = quality,
        .display = display,
        .surface_model = true,
    };
    errdefer culprit.* = if (ctx.at != 0) ctx.at else item.id;
    var tries: usize = 0;
    while (true) : (tries += 1) {
        ctx.at = item.id;
        appendStandalone(&ctx, item) catch |err| switch (err) {
            // Explicit max_segments caps never weaken via display coarsening.
            error.SegmentCapExceeded => return error.GeometryTooLarge,
            error.GeometryTooLarge => {
                if (!ctx.display or tries == 2 or !ctx.coarsen()) return error.GeometryTooLarge;
                culprit.* = if (ctx.at != 0) ctx.at else item.id;
                continue;
            },
            else => |e| return e,
        };
        break;
    }
    if (ctx.tris.items.len == 0) return invalid;
    return try advanced_brep.finishFaceted(&ctx, alloc, transform);
}

fn boolFlag(e: Entity, index: usize) Error!bool {
    const value = e.enumAt(index) orelse return invalid;
    if (std.ascii.eqlIgnoreCase(value, ".T.") or std.ascii.eqlIgnoreCase(value, ".TRUE.")) return true;
    if (std.ascii.eqlIgnoreCase(value, ".F.") or std.ascii.eqlIgnoreCase(value, ".FALSE.")) return false;
    return invalid;
}

fn nonPeriodicRange(t_start: f64, t_end: f64, sense: bool, domain: ?UV) Error!UV {
    if (!std.math.isFinite(t_start) or !std.math.isFinite(t_end) or t_start == t_end) return invalid;
    if (sense != (t_end > t_start)) return invalid;
    var lo = @min(t_start, t_end);
    var hi = @max(t_start, t_end);
    if (domain) |dom| {
        const tol = 1e-12 * @max(1.0, dom[1] - dom[0]);
        if (lo < dom[0] - tol or hi > dom[1] + tol) return invalid;
        lo = @max(lo, dom[0]);
        hi = @min(hi, dom[1]);
    }
    if (!(hi > lo)) return invalid;
    return .{ lo, hi };
}

fn periodicAngleRange(a1: f64, a2: f64, sense: bool) Error!UV {
    if (!std.math.isFinite(a1) or !std.math.isFinite(a2) or a1 == a2) return invalid;
    const raw = if (sense) a2 - a1 else a1 - a2;
    if (!std.math.isFinite(raw) or raw == 0) return invalid;
    const span = if (raw > 0) blk: {
        if (raw > std.math.tau + 1e-9) return invalid;
        break :blk @min(raw, std.math.tau);
    } else blk: {
        if (raw < -std.math.tau - 1e-9) return invalid;
        const wrapped = raw + std.math.tau;
        if (!(wrapped > 1e-12 and wrapped <= std.math.tau + 1e-9)) return invalid;
        break :blk @min(wrapped, std.math.tau);
    };
    return if (sense) .{ a1, a1 + span } else .{ a1 - span, a1 };
}

fn angularSegments(ctx: *Context, radius: f64, span: f64) StandaloneError!usize {
    const min_segs: u32 = @max(@as(u32, 2), @as(u32, @intFromFloat(@ceil(span / (std.math.pi * 0.5)))));
    if (ctx.quality) |q| return q.segments(radius, span, min_segs) catch |err| switch (err) {
        error.GeometryTooLarge => return error.SegmentCapExceeded,
        else => |e| return e,
    };
    return @max(@as(usize, min_segs), @as(usize, @intFromFloat(@ceil(32.0 * span / std.math.tau))));
}

fn appendTriOriented(ctx: *Context, a: u32, b: u32, c: u32, same_sense: bool) Error!void {
    if (a == b or b == c or c == a) return;
    const pa = ctx.verts.items[a];
    const pb = ctx.verts.items[b];
    const pc = ctx.verts.items[c];
    const cross = vec.cross(vec.sub(pb, pa), vec.sub(pc, pa));
    if (cross[0] == 0 and cross[1] == 0 and cross[2] == 0) return;
    if (same_sense) {
        try ctx.tris.append(ctx.alloc, .{ a, b, c });
    } else {
        try ctx.tris.append(ctx.alloc, .{ a, c, b });
    }
}

fn appendQuadOriented(ctx: *Context, q00: u32, q10: u32, q11: u32, q01: u32, same_sense: bool) Error!void {
    try appendTriOriented(ctx, q00, q10, q11, same_sense);
    try appendTriOriented(ctx, q00, q11, q01, same_sense);
}

fn appendStandalone(ctx: *Context, item: Entity) StandaloneError!void {
    if (item.isType("IFCBSPLINESURFACEWITHKNOTS") or item.isType("IFCRATIONALBSPLINESURFACEWITHKNOTS")) {
        const spline = try Spline.read(ctx.file, ctx.alloc, ctx.work, item);
        return tessellateSplineRect(ctx, spline, spline.net.u.domain(), spline.net.v.domain(), true);
    }
    if (!item.isType("IFCRECTANGULARTRIMMEDSURFACE")) return unsupported;
    const basis = ctx.file.refAt(item, 0) orelse return invalid;
    if (basis.id == item.id) return invalid;
    const u_start = try number(item, 1);
    const v_start = try number(item, 2);
    const u_end = try number(item, 3);
    const v_end = try number(item, 4);
    const usense = try boolFlag(item, 5);
    const vsense = try boolFlag(item, 6);
    if (u_start == u_end or v_start == v_end) return invalid;
    const same_sense = usense == vsense;
    ctx.at = basis.id;

    if (basis.isType("IFCPLANE")) {
        const u_range = try nonPeriodicRange(u_start, u_end, usense, null);
        const v_range = try nonPeriodicRange(v_start, v_end, vsense, null);
        const frame = try placement(ctx.file, basis, 0);
        const base: u32 = @intCast(ctx.verts.items.len);
        const corners = [4]V{
            frame.transformPoint(.{ u_range[0], v_range[0], 0 }),
            frame.transformPoint(.{ u_range[1], v_range[0], 0 }),
            frame.transformPoint(.{ u_range[1], v_range[1], 0 }),
            frame.transformPoint(.{ u_range[0], v_range[1], 0 }),
        };
        try ctx.verts.appendSlice(ctx.alloc, &corners);
        try appendQuadOriented(ctx, base, base + 1, base + 2, base + 3, same_sense);
        return;
    }
    if (basis.isType("IFCBSPLINESURFACEWITHKNOTS") or basis.isType("IFCRATIONALBSPLINESURFACEWITHKNOTS")) {
        const spline = try Spline.read(ctx.file, ctx.alloc, ctx.work, basis);
        const u_range = try nonPeriodicRange(u_start, u_end, usense, spline.net.u.domain());
        const v_range = try nonPeriodicRange(v_start, v_end, vsense, spline.net.v.domain());
        return tessellateSplineRect(ctx, spline, u_range, v_range, same_sense);
    }
    if (basis.isType("IFCCYLINDRICALSURFACE")) {
        const frame = try placement(ctx.file, basis, 0);
        const radius = try number(basis, 1);
        if (!(radius > 0)) return invalid;
        const angle_scale = units.resolvePlaneAngle(ctx.file).factor() orelse return invalid;
        const u_range = try periodicAngleRange(u_start * angle_scale, u_end * angle_scale, usense);
        const v_range = try nonPeriodicRange(v_start, v_end, vsense, null);
        return tessellateCylinderRect(ctx, frame, radius, u_range, v_range, same_sense);
    }
    if (basis.isType("IFCSPHERICALSURFACE")) {
        const frame = try placement(ctx.file, basis, 0);
        const radius = try number(basis, 1);
        if (!(radius > 0)) return invalid;
        const angle_scale = units.resolvePlaneAngle(ctx.file).factor() orelse return invalid;
        const u_range = try periodicAngleRange(u_start * angle_scale, u_end * angle_scale, usense);
        const half_pi = std.math.pi * 0.5;
        const v_range = try nonPeriodicRange(v_start * angle_scale, v_end * angle_scale, vsense, .{ -half_pi, half_pi });
        return tessellateSphereRect(ctx, frame, radius, u_range, v_range, same_sense);
    }
    if (basis.isType("IFCTOROIDALSURFACE")) {
        const frame = try placement(ctx.file, basis, 0);
        const major = try number(basis, 1);
        const minor = try number(basis, 2);
        if (!(minor > 0 and minor < major)) return invalid;
        const angle_scale = units.resolvePlaneAngle(ctx.file).factor() orelse return invalid;
        const u_range = try periodicAngleRange(u_start * angle_scale, u_end * angle_scale, usense);
        const v_range = try periodicAngleRange(v_start * angle_scale, v_end * angle_scale, vsense);
        return tessellateTorusRect(ctx, frame, major, minor, u_range, v_range, same_sense);
    }
    if (basis.isType("IFCSURFACEOFLINEAREXTRUSION")) {
        return tessellateTrimmedExtrusion(ctx, basis, u_start, v_start, u_end, v_end, usense, vsense, same_sense);
    }
    if (basis.isType("IFCSURFACEOFREVOLUTION")) {
        return tessellateTrimmedRevolution(ctx, basis, u_start, v_start, u_end, v_end, usense, vsense, same_sense);
    }
    return unsupported;
}

const SplineTriStatus = enum { ok, degenerate, reversed };

/// Verify that triangle `(p0, p1, p2)` on `spline` agrees with the analytic
/// surface normal `du x dv` at its UV centroid (both in f64 and after f32
/// vertex quantization). Degenerate triangles at genuine surface singularities
/// or collapsed pole edges return `.degenerate`; reversed triangles return `.reversed`.
fn splineTriStatus(spline: Spline, uv0: UV, p0: V, uv1: UV, p1: V, uv2: UV, p2: V) SplineTriStatus {
    const tri_n = vec.cross(vec.sub(p1, p0), vec.sub(p2, p0));
    const tri_len = vec.length(tri_n);
    const l01 = vec.distance(p0, p1);
    const l12 = vec.distance(p1, p2);
    const l20 = vec.distance(p2, p0);
    const max_e = @max(l01, l12, l20);
    const min_e = @min(l01, l12, l20);
    const center = UV{ (uv0[0] + uv1[0] + uv2[0]) / 3.0, (uv0[1] + uv1[1] + uv2[1]) / 3.0 };
    const s = spline.at(center);
    const surf_n = vec.cross(s.du, s.dv);
    const du_len = vec.length(s.du);
    const dv_len = vec.length(s.dv);
    const surf_len = vec.length(surf_n);
    if (!(max_e > 0) or tri_len <= 1e-12 * max_e * max_e) {
        if (!(surf_len > 1e-10 * du_len * dv_len) or min_e <= 1e-12 * max_e) return .degenerate;
        return .reversed;
    }
    if (!(surf_len > 1e-12 * du_len * dv_len)) return .ok;
    if (!(vec.dot(tri_n, surf_n) > 0)) return .reversed;
    const f0 = V{ @as(f32, @floatCast(p0[0])), @as(f32, @floatCast(p0[1])), @as(f32, @floatCast(p0[2])) };
    const f1 = V{ @as(f32, @floatCast(p1[0])), @as(f32, @floatCast(p1[1])), @as(f32, @floatCast(p1[2])) };
    const f2 = V{ @as(f32, @floatCast(p2[0])), @as(f32, @floatCast(p2[1])), @as(f32, @floatCast(p2[2])) };
    const fn_32 = vec.cross(vec.sub(f1, f0), vec.sub(f2, f0));
    if (vec.length(fn_32) > 0 and vec.dot(fn_32, surf_n) < 0) return .reversed;
    return .ok;
}

fn pointToTriPlaneDist(pt: V, a: V, b: V, c: V) f64 {
    const n = vec.normalize(vec.cross(vec.sub(b, a), vec.sub(c, a))) orelse return 0.0;
    return @abs(vec.dot(vec.sub(pt, a), n));
}

fn splineFlatEnough(off: f64, span_len: f64, chord: f64, turn: f64, extent: f64) bool {
    if (off > chord) return false;
    if (off <= extent * 1e-5) return true;
    return 4.0 * std.math.atan2(off, span_len * 0.5) <= turn;
}

fn seedAxisParams(
    alloc: A,
    spline: Spline,
    axis: usize,
    range: UV,
    cap_segs: ?usize,
    internal_segs: usize,
) StandaloneError!std.ArrayListUnmanaged(f64) {
    var out: std.ArrayListUnmanaged(f64) = .empty;
    try out.append(alloc, range[0]);
    var knots = spline.between(axis, range[0], range[1]);
    while (knots.next()) |k| {
        if (k > out.items[out.items.len - 1] and k < range[1]) {
            try out.append(alloc, k);
        }
    }
    try out.append(alloc, range[1]);
    const segs = out.items.len - 1;
    if (cap_segs) |cap| if (segs > cap) return error.SegmentCapExceeded;
    if (segs > internal_segs) return error.GeometryTooLarge;
    return out;
}

fn buildProbeCoords(alloc: A, base: []const f64) Error![]f64 {
    var probes: std.ArrayListUnmanaged(f64) = .empty;
    const lo = base[0];
    const hi = base[base.len - 1];
    for (0..5) |k| try probes.append(alloc, lerp(.{ lo, hi }, ratio(k, 4)));
    // Also include up to 8 interior knot midpoints when spans are uneven.
    const step = @max(@as(usize, 1), (base.len - 1) / 8);
    var i: usize = 0;
    while (i + 1 < base.len) : (i += step) {
        try probes.append(alloc, 0.5 * (base[i] + base[i + 1]));
    }
    std.mem.sort(f64, probes.items, {}, std.sort.asc(f64));
    var write: usize = 0;
    for (probes.items) |x| {
        if (write == 0 or x - probes.items[write - 1] > 1e-12 * (hi - lo)) {
            probes.items[write] = x;
            write += 1;
        }
    }
    probes.items.len = write;
    return probes.items;
}

fn refineAxisParams(
    ctx: *Context,
    spline: Spline,
    axis: usize,
    params: *std.ArrayListUnmanaged(f64),
    other_probes: []const f64,
    chord: f64,
    turn: f64,
    extent: f64,
    cap_segs: ?usize,
    internal_segs: usize,
) StandaloneError!void {
    const deg = if (axis == 0) spline.net.u.degree else spline.net.v.degree;
    const parts: usize = @max(@as(usize, 2), deg + 1);
    const domain_span = params.items[params.items.len - 1] - params.items[0];
    const min_step = 1e-12 * domain_span;

    for (0..32) |_| {
        const segs = params.items.len - 1;
        const split = try ctx.alloc.alloc(bool, segs);
        @memset(split, false);
        var split_count: usize = 0;
        for (0..segs) |i| {
            const a = params.items[i];
            const b = params.items[i + 1];
            if (!(b - a > min_step)) continue;
            var needs_split = false;
            for (other_probes) |other| {
                try ctx.work.spend((parts + 1) * spline.net.cost());
                const pa = spline.at(if (axis == 0) UV{ a, other } else UV{ other, a }).point;
                const pb = spline.at(if (axis == 0) UV{ b, other } else UV{ other, b }).point;
                const line = vec.sub(pb, pa);
                const sq = vec.dot(line, line);
                const chord_len = @sqrt(sq);
                var worst: f64 = 0;
                for (1..parts) |k| {
                    const t = lerp(.{ a, b }, ratio(k, parts));
                    const pt = spline.at(if (axis == 0) UV{ t, other } else UV{ other, t }).point;
                    const d = vec.sub(pt, pa);
                    const along = if (sq > 0) std.math.clamp(vec.dot(d, line) / sq, 0.0, 1.0) else 0.0;
                    const off = vec.length(vec.sub(d, vec.scale(line, along)));
                    worst = @max(worst, off);
                }
                if (!splineFlatEnough(worst, chord_len, chord, turn, extent)) {
                    needs_split = true;
                    break;
                }
            }
            if (needs_split) {
                split[i] = true;
                split_count += 1;
            }
        }
        if (split_count == 0) return;
        const new_segs = segs + split_count;
        if (cap_segs) |cap| if (new_segs > cap) return error.SegmentCapExceeded;
        if (new_segs > internal_segs) return error.GeometryTooLarge;
        var next: std.ArrayListUnmanaged(f64) = .empty;
        try next.ensureTotalCapacity(ctx.alloc, new_segs + 1);
        for (0..segs) |i| {
            next.appendAssumeCapacity(params.items[i]);
            if (split[i]) next.appendAssumeCapacity(0.5 * (params.items[i] + params.items[i + 1]));
        }
        next.appendAssumeCapacity(params.items[segs]);
        params.* = next;
    }
}

/// Tessellate a rectangular B-spline patch `[u_range] x [v_range]` on a
/// structured adaptive tensor-product grid. Following the surface's natural
/// isoparametric lines avoids artificial diagonal distortion on skewed
/// parameterizations (such as planar/curved trapezoids), enforces explicit
/// `max_segments` caps per parameter direction without weakening them, and
/// guarantees every emitted regular triangle agrees with `du x dv`.
fn tessellateSplineRect(ctx: *Context, spline: Spline, u_range: UV, v_range: UV, same_sense: bool) StandaloneError!void {
    var metric: UV = .{ 0, 0 };
    for (0..25) |idx| {
        try ctx.work.spend(spline.net.cost());
        const s = spline.at(.{
            lerp(u_range, ratio(idx % 5, 5) + 0.1),
            lerp(v_range, ratio(idx / 5, 5) + 0.1),
        });
        metric[0] += vec.length(s.du) / 25;
        metric[1] += vec.length(s.dv) / 25;
    }
    if (!(metric[0] > 0 and metric[1] > 0 and std.math.isFinite(metric[0] + metric[1]))) return invalid;
    const extent = @max((u_range[1] - u_range[0]) * metric[0], (v_range[1] - v_range[0]) * metric[1]);
    if (!(extent > 0 and std.math.isFinite(extent))) return invalid;

    const chord = if (ctx.quality) |q| q.chord_error orelse return invalid else std.math.inf(f64);
    const turn = 1.01 * if (ctx.quality) |q| q.max_angle else @as(f64, std.math.pi / 16.0);
    const cap_segs: ?usize = if (ctx.quality) |q| @as(usize, q.max_segments) else null;
    const internal_limit: usize = if (ctx.display) max_display else max_added;
    const internal_segs: usize = max_boundary / 2;

    var u_params = try seedAxisParams(ctx.alloc, spline, 0, u_range, cap_segs, internal_segs);
    var v_params = try seedAxisParams(ctx.alloc, spline, 1, v_range, cap_segs, internal_segs);
    const v_probes = try buildProbeCoords(ctx.alloc, v_params.items);
    const u_probes = try buildProbeCoords(ctx.alloc, u_params.items);

    try refineAxisParams(ctx, spline, 0, &u_params, v_probes, chord, turn, extent, cap_segs, internal_segs);
    try refineAxisParams(ctx, spline, 1, &v_params, u_probes, chord, turn, extent, cap_segs, internal_segs);

    const u_min_step = 1e-12 * (u_range[1] - u_range[0]);
    const v_min_step = 1e-12 * (v_range[1] - v_range[0]);

    // Cell-level twist, bulge, and 3D-orientation refinement pass.
    // Stop before mutating u_params/v_params on the final pass so grid_pts and
    // cell_diag ALWAYS match the final parameter grid dimensions.
    var grid_pts: []V = &.{};
    var cell_diag: []u8 = &.{};
    const max_cell_passes: usize = 32;
    for (0..max_cell_passes) |pass| {
        const nu_v = u_params.items.len;
        const nv_v = v_params.items.len;
        const nu = nu_v - 1;
        const nv = nv_v - 1;
        const total_v = std.math.mul(usize, nu_v, nv_v) catch return error.GeometryTooLarge;
        if (total_v > internal_limit or total_v > advanced_brep.max_samples - ctx.verts.items.len) {
            return error.GeometryTooLarge;
        }
        try ctx.work.spend(total_v * spline.net.cost());
        grid_pts = try ctx.alloc.alloc(V, total_v);
        for (0..nu_v) |i| {
            for (0..nv_v) |j| {
                grid_pts[i * nv_v + j] = spline.at(.{ u_params.items[i], v_params.items[j] }).point;
            }
        }
        cell_diag = try ctx.alloc.alloc(u8, nu * nv);
        const split_u = try ctx.alloc.alloc(bool, nu);
        const split_v = try ctx.alloc.alloc(bool, nv);
        @memset(split_u, false);
        @memset(split_v, false);
        var any_split = false;

        for (0..nu) |i| {
            const ua = u_params.items[i];
            const ub = u_params.items[i + 1];
            const um = 0.5 * (ua + ub);
            for (0..nv) |j| {
                const va = v_params.items[j];
                const vb = v_params.items[j + 1];
                const vm = 0.5 * (va + vb);
                const p00 = grid_pts[i * nv_v + j];
                const p10 = grid_pts[(i + 1) * nv_v + j];
                const p11 = grid_pts[(i + 1) * nv_v + (j + 1)];
                const p01 = grid_pts[i * nv_v + (j + 1)];
                const uv00 = UV{ ua, va };
                const uv10 = UV{ ub, va };
                const uv11 = UV{ ub, vb };
                const uv01 = UV{ ua, vb };

                try ctx.work.spend(5 * spline.net.cost());
                const sm = spline.at(.{ um, vm }).point;

                const d0_a = splineTriStatus(spline, uv00, p00, uv10, p10, uv11, p11);
                const d0_b = splineTriStatus(spline, uv00, p00, uv11, p11, uv01, p01);
                const ok0 = d0_a != .reversed and d0_b != .reversed;
                const dev0 = @max(pointToTriPlaneDist(sm, p00, p10, p11), pointToTriPlaneDist(sm, p00, p11, p01));
                const len0 = vec.distance(p00, p11);

                const d1_a = splineTriStatus(spline, uv00, p00, uv10, p10, uv01, p01);
                const d1_b = splineTriStatus(spline, uv10, p10, uv11, p11, uv01, p01);
                const ok1 = d1_a != .reversed and d1_b != .reversed;
                const dev1 = @max(pointToTriPlaneDist(sm, p00, p10, p01), pointToTriPlaneDist(sm, p10, p11, p01));
                const len1 = vec.distance(p10, p01);

                const use_d1 = if (ok0 != ok1)
                    ok1
                else if (@abs(dev0 - dev1) > 1e-12 * extent)
                    dev1 < dev0
                else
                    len1 < len0;
                cell_diag[i * nv + j] = if (use_d1) 1 else 0;

                const chosen_ok = if (use_d1) ok1 else ok0;
                const chosen_dev = if (use_d1) dev1 else dev0;
                const chosen_len = if (use_d1) len1 else len0;

                if (!chosen_ok or !splineFlatEnough(chosen_dev, chosen_len, chord, turn, extent)) {
                    const u_len = @max(vec.distance(p00, p10), vec.distance(p01, p11));
                    const v_len = @max(vec.distance(p00, p01), vec.distance(p10, p11));
                    const can_u = (ub - ua) > u_min_step;
                    const can_v = (vb - va) > v_min_step;
                    if (can_u and (u_len >= 0.5 * v_len or !can_v)) {
                        split_u[i] = true;
                        any_split = true;
                    }
                    if (can_v and (v_len >= 0.5 * u_len or !can_u)) {
                        split_v[j] = true;
                        any_split = true;
                    }
                }
            }
        }
        if (!any_split or pass + 1 == max_cell_passes) break;

        var add_u: usize = 0;
        for (split_u) |s| if (s) {
            add_u += 1;
        };
        var add_v: usize = 0;
        for (split_v) |s| if (s) {
            add_v += 1;
        };
        const new_nu = nu + add_u;
        const new_nv = nv + add_v;
        if (cap_segs) |cap| if (new_nu > cap or new_nv > cap) return error.SegmentCapExceeded;
        if (new_nu > internal_segs or new_nv > internal_segs) return error.GeometryTooLarge;
        const next_v_total = std.math.mul(usize, new_nu + 1, new_nv + 1) catch return error.GeometryTooLarge;
        if (next_v_total > internal_limit) return error.GeometryTooLarge;

        if (add_u > 0) {
            var next_u: std.ArrayListUnmanaged(f64) = .empty;
            try next_u.ensureTotalCapacity(ctx.alloc, new_nu + 1);
            for (0..nu) |i| {
                next_u.appendAssumeCapacity(u_params.items[i]);
                if (split_u[i]) next_u.appendAssumeCapacity(0.5 * (u_params.items[i] + u_params.items[i + 1]));
            }
            next_u.appendAssumeCapacity(u_params.items[nu]);
            u_params = next_u;
        }
        if (add_v > 0) {
            var next_v: std.ArrayListUnmanaged(f64) = .empty;
            try next_v.ensureTotalCapacity(ctx.alloc, new_nv + 1);
            for (0..nv) |j| {
                next_v.appendAssumeCapacity(v_params.items[j]);
                if (split_v[j]) next_v.appendAssumeCapacity(0.5 * (v_params.items[j] + v_params.items[j + 1]));
            }
            next_v.appendAssumeCapacity(v_params.items[nv]);
            v_params = next_v;
        }
    }

    const nu_v = u_params.items.len;
    const nv_v = v_params.items.len;
    const nu = nu_v - 1;
    const nv = nv_v - 1;
    if (grid_pts.len != nu_v * nv_v or cell_diag.len != nu * nv) return invalid;
    const base: u32 = @intCast(ctx.verts.items.len);
    if (grid_pts.len > advanced_brep.max_samples - ctx.verts.items.len) return error.GeometryTooLarge;
    try ctx.verts.appendSlice(ctx.alloc, grid_pts);
    try ctx.tris.ensureUnusedCapacity(ctx.alloc, nu * nv * 2);

    for (0..nu) |i| {
        const ua = u_params.items[i];
        const ub = u_params.items[i + 1];
        for (0..nv) |j| {
            const va = v_params.items[j];
            const vb = v_params.items[j + 1];
            const q00 = base + @as(u32, @intCast(i * nv_v + j));
            const q10 = base + @as(u32, @intCast((i + 1) * nv_v + j));
            const q11 = base + @as(u32, @intCast((i + 1) * nv_v + (j + 1)));
            const q01 = base + @as(u32, @intCast(i * nv_v + (j + 1)));
            const p00 = ctx.verts.items[q00];
            const p10 = ctx.verts.items[q10];
            const p11 = ctx.verts.items[q11];
            const p01 = ctx.verts.items[q01];
            const uv00 = UV{ ua, va };
            const uv10 = UV{ ub, va };
            const uv11 = UV{ ub, vb };
            const uv01 = UV{ ua, vb };

            if (cell_diag[i * nv + j] == 0) {
                const s0 = splineTriStatus(spline, uv00, p00, uv10, p10, uv11, p11);
                const s1 = splineTriStatus(spline, uv00, p00, uv11, p11, uv01, p01);
                if (s0 == .reversed or s1 == .reversed) return invalid;
                if (s0 == .ok) try appendTriOriented(ctx, q00, q10, q11, same_sense);
                if (s1 == .ok) try appendTriOriented(ctx, q00, q11, q01, same_sense);
            } else {
                const s0 = splineTriStatus(spline, uv00, p00, uv10, p10, uv01, p01);
                const s1 = splineTriStatus(spline, uv10, p10, uv11, p11, uv01, p01);
                if (s0 == .reversed or s1 == .reversed) return invalid;
                if (s0 == .ok) try appendTriOriented(ctx, q00, q10, q01, same_sense);
                if (s1 == .ok) try appendTriOriented(ctx, q10, q11, q01, same_sense);
            }
        }
    }
    if (ctx.tris.items.len == 0) return invalid;
}

fn tessellateCylinderRect(ctx: *Context, frame: mapping.Mat4, radius: f64, u_range: UV, v_range: UV, same_sense: bool) StandaloneError!void {
    const span_u = u_range[1] - u_range[0];
    const nu = try angularSegments(ctx, radius, span_u);
    const full_u = @abs(span_u - std.math.tau) <= 1e-9;
    const cols = if (full_u) nu else nu + 1;
    const limit: usize = if (ctx.display) max_display else max_added;
    if (cols * 2 > limit) return error.GeometryTooLarge;
    try ctx.work.spend(16 * cols);

    const base: u32 = @intCast(ctx.verts.items.len);
    try ctx.verts.ensureUnusedCapacity(ctx.alloc, cols * 2);
    for (0..cols) |i| {
        const u = u_range[0] + span_u * ratio(i, nu);
        const cx = radius * @cos(u);
        const cy = radius * @sin(u);
        ctx.verts.appendAssumeCapacity(frame.transformPoint(.{ cx, cy, v_range[0] }));
        ctx.verts.appendAssumeCapacity(frame.transformPoint(.{ cx, cy, v_range[1] }));
    }
    try ctx.tris.ensureUnusedCapacity(ctx.alloc, nu * 2);
    for (0..nu) |i| {
        const next = if (full_u) (i + 1) % nu else i + 1;
        const q00 = base + @as(u32, @intCast(2 * i));
        const q01 = base + @as(u32, @intCast(2 * i + 1));
        const q10 = base + @as(u32, @intCast(2 * next));
        const q11 = base + @as(u32, @intCast(2 * next + 1));
        try appendQuadOriented(ctx, q00, q10, q11, q01, same_sense);
    }
}

fn tessellateSphereRect(ctx: *Context, frame: mapping.Mat4, radius: f64, u_range: UV, v_range: UV, same_sense: bool) StandaloneError!void {
    const span_u = u_range[1] - u_range[0];
    const span_v = v_range[1] - v_range[0];
    const nu = try angularSegments(ctx, radius, span_u);
    const nv = try angularSegments(ctx, radius, span_v);
    const full_u = @abs(span_u - std.math.tau) <= 1e-9;
    const cols = if (full_u) nu else nu + 1;
    const limit: usize = if (ctx.display) max_display else max_added;
    const est_verts = std.math.mul(usize, cols, nv + 1) catch return error.GeometryTooLarge;
    if (est_verts > limit) return error.GeometryTooLarge;
    try ctx.work.spend(16 * est_verts);

    const half_pi = std.math.pi * 0.5;
    const row_ids = try ctx.alloc.alloc([]u32, nv + 1);
    for (0..nv + 1) |j| {
        const v = v_range[0] + span_v * ratio(j, nv);
        const at_south = @abs(v + half_pi) <= 1e-12;
        const at_north = @abs(v - half_pi) <= 1e-12;
        if (at_south or at_north) {
            const pole_id: u32 = @intCast(ctx.verts.items.len);
            try ctx.verts.append(ctx.alloc, frame.transformPoint(.{ 0, 0, if (at_north) radius else -radius }));
            row_ids[j] = try ctx.alloc.alloc(u32, 1);
            row_ids[j][0] = pole_id;
        } else {
            const r_lat = radius * @cos(v);
            const z = radius * @sin(v);
            const row = try ctx.alloc.alloc(u32, cols);
            for (0..cols) |i| {
                const u = u_range[0] + span_u * ratio(i, nu);
                row[i] = @intCast(ctx.verts.items.len);
                try ctx.verts.append(ctx.alloc, frame.transformPoint(.{ r_lat * @cos(u), r_lat * @sin(u), z }));
            }
            row_ids[j] = row;
        }
    }
    for (0..nv) |j| {
        const bot = row_ids[j];
        const top = row_ids[j + 1];
        for (0..nu) |i| {
            const next = if (full_u) (i + 1) % nu else i + 1;
            const q00 = if (bot.len == 1) bot[0] else bot[i];
            const q10 = if (bot.len == 1) bot[0] else bot[next];
            const q01 = if (top.len == 1) top[0] else top[i];
            const q11 = if (top.len == 1) top[0] else top[next];
            if (bot.len == 1) {
                try appendTriOriented(ctx, q00, q11, q01, same_sense);
            } else if (top.len == 1) {
                try appendTriOriented(ctx, q00, q10, q01, same_sense);
            } else {
                try appendQuadOriented(ctx, q00, q10, q11, q01, same_sense);
            }
        }
    }
}

fn tessellateTorusRect(ctx: *Context, frame: mapping.Mat4, major: f64, minor: f64, u_range: UV, v_range: UV, same_sense: bool) StandaloneError!void {
    const span_u = u_range[1] - u_range[0];
    const span_v = v_range[1] - v_range[0];
    const nu = try angularSegments(ctx, major + minor, span_u);
    const nv = try angularSegments(ctx, minor, span_v);
    const full_u = @abs(span_u - std.math.tau) <= 1e-9;
    const full_v = @abs(span_v - std.math.tau) <= 1e-9;
    const cols = if (full_u) nu else nu + 1;
    const rows = if (full_v) nv else nv + 1;
    const limit: usize = if (ctx.display) max_display else max_added;
    const total = std.math.mul(usize, cols, rows) catch return error.GeometryTooLarge;
    if (total > limit) return error.GeometryTooLarge;
    try ctx.work.spend(16 * total);

    const base: u32 = @intCast(ctx.verts.items.len);
    try ctx.verts.ensureUnusedCapacity(ctx.alloc, total);
    for (0..rows) |j| {
        const v = v_range[0] + span_v * ratio(j, nv);
        const r = major + minor * @cos(v);
        const z = minor * @sin(v);
        for (0..cols) |i| {
            const u = u_range[0] + span_u * ratio(i, nu);
            ctx.verts.appendAssumeCapacity(frame.transformPoint(.{ r * @cos(u), r * @sin(u), z }));
        }
    }
    try ctx.tris.ensureUnusedCapacity(ctx.alloc, nu * nv * 2);
    for (0..nv) |j| {
        const next_j = if (full_v) (j + 1) % nv else j + 1;
        for (0..nu) |i| {
            const next_i = if (full_u) (i + 1) % nu else i + 1;
            const q00 = base + @as(u32, @intCast(j * cols + i));
            const q10 = base + @as(u32, @intCast(j * cols + next_i));
            const q01 = base + @as(u32, @intCast(next_j * cols + i));
            const q11 = base + @as(u32, @intCast(next_j * cols + next_i));
            try appendQuadOriented(ctx, q00, q10, q11, q01, same_sense);
        }
    }
}

fn readProfileDirection(file: *const IfcFile, owner: Entity, index: usize) Error!V {
    const dir_ent = file.refAt(owner, index) orelse return invalid;
    if (!dir_ent.isType("IFCDIRECTION")) return invalid;
    const ratios = dir_ent.listAt(0) orelse return invalid;
    if (ratios.len != 2 and ratios.len != 3) return invalid;
    var v: V = .{ 0, 0, 0 };
    for (ratios, 0..) |r, i| {
        const c = r.value.asReal() orelse return invalid;
        if (!std.math.isFinite(c)) return invalid;
        v[i] = c;
    }
    return vec.normalize(v) orelse invalid;
}

/// Sample a profile curve over parameter interval `[t1, t2]` with sense `sense`.
fn sampleTrimmedProfileCurve(ctx: *Context, curve: Entity, t1: f64, t2: f64, sense: bool) StandaloneError![]V {
    const limit: usize = if (ctx.display) max_display else max_added;
    if (curve.isType("IFCLINE")) {
        const range = try nonPeriodicRange(t1, t2, sense, null);
        const origin = try mapping.curvePoint(ctx.file, curve.valueAt(0) orelse return invalid);
        const vec_ent = ctx.file.refAt(curve, 1) orelse return invalid;
        if (!vec_ent.isType("IFCVECTOR")) return invalid;
        const mag = try number(vec_ent, 1);
        if (!(mag > 0)) return invalid;
        const dir = try readProfileDirection(ctx.file, vec_ent, 0);
        const step = vec.scale(dir, mag);
        const pts = try ctx.alloc.alloc(V, 2);
        pts[0] = vec.add(origin, vec.scale(step, range[0]));
        pts[1] = vec.add(origin, vec.scale(step, range[1]));
        return pts;
    }
    if (curve.isType("IFCPOLYLINE")) {
        const refs = curve.listAt(0) orelse return invalid;
        if (refs.len < 2) return invalid;
        if (refs.len > limit) return error.GeometryTooLarge;
        const max_u: f64 = @floatFromInt(refs.len - 1);
        const range = try nonPeriodicRange(t1, t2, sense, .{ 0.0, max_u });
        const raw = try ctx.alloc.alloc(V, refs.len);
        for (refs, raw) |ref, *p| p.* = try mapping.curvePoint(ctx.file, ref.value);
        const evalPoly = struct {
            fn at(pts: []const V, u: f64) V {
                const max_idx = pts.len - 1;
                const clamped = std.math.clamp(u, 0.0, @as(f64, @floatFromInt(max_idx)));
                const seg: usize = @min(max_idx - 1, @as(usize, @intFromFloat(@floor(clamped))));
                const frac = clamped - @as(f64, @floatFromInt(seg));
                return vec.add(pts[seg], vec.scale(vec.sub(pts[seg + 1], pts[seg]), frac));
            }
        }.at;
        var out: std.ArrayListUnmanaged(V) = .empty;
        try out.append(ctx.alloc, evalPoly(raw, range[0]));
        const first_int: usize = @intFromFloat(@floor(range[0]) + 1.0);
        const last_int: usize = @min(refs.len - 1, @as(usize, @intFromFloat(@ceil(range[1]) - 1.0)));
        if (first_int <= last_int) {
            for (first_int..last_int + 1) |k| {
                const kf: f64 = @floatFromInt(k);
                if (kf > range[0] + 1e-12 and kf < range[1] - 1e-12) {
                    try out.append(ctx.alloc, raw[k]);
                }
            }
        }
        try out.append(ctx.alloc, evalPoly(raw, range[1]));
        if (out.items.len < 2) return invalid;
        return out.items;
    }
    if (curve.isType("IFCCIRCLE")) {
        const pos = ctx.file.refAt(curve, 0) orelse return invalid;
        const frame = mapping.strictAxisPlacementTransform(ctx.file, pos.id) orelse return invalid;
        const radius = try number(curve, 1);
        if (!(radius > 0)) return invalid;
        const angle_scale = units.resolvePlaneAngle(ctx.file).factor() orelse return invalid;
        const range = try periodicAngleRange(t1 * angle_scale, t2 * angle_scale, sense);
        const span = range[1] - range[0];
        const n = try angularSegments(ctx, radius, span);
        if (n + 1 > limit) return error.GeometryTooLarge;
        const pts = try ctx.alloc.alloc(V, n + 1);
        for (0..n + 1) |i| {
            const a = range[0] + span * ratio(i, n);
            pts[i] = frame.transformPoint(.{ radius * @cos(a), radius * @sin(a), 0 });
        }
        return pts;
    }
    if (curve.isType("IFCBSPLINECURVEWITHKNOTS") or curve.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
        const c = try nurbs.Curve.read(ctx.file, ctx.alloc, curve);
        const range = try nonPeriodicRange(t1, t2, sense, c.basis.domain());
        const chord = if (ctx.quality) |q| q.chord_error orelse return invalid else 1e-3;
        const max_angle = if (ctx.quality) |q| q.max_angle else std.math.pi / 16.0;
        const cap_segs: ?usize = if (ctx.quality) |q| @as(usize, q.max_segments) else null;
        const internal_count = @min(limit, max_boundary);
        const effective_count = if (cap_segs) |cap| @min(internal_count, cap) else internal_count;
        const div_limit = nurbs.Curve.Limit{
            .turn = max_angle,
            .sagitta = chord,
            .count = effective_count,
        };
        var params: std.ArrayListUnmanaged(f64) = .empty;
        try params.append(ctx.alloc, range[0]);
        var spans = c.basis.spans();
        while (spans.next()) |sp| {
            const lo = @max(sp[0], range[0]);
            const hi = @min(sp[1], range[1]);
            if (!(hi > lo)) continue;
            if (lo > range[0]) nurbs.Curve.put(ctx.alloc, &params, lo, div_limit) catch |err| switch (err) {
                error.GeometryTooLarge => if (cap_segs != null and effective_count == cap_segs.? and !ctx.work.cancelled())
                    return error.SegmentCapExceeded
                else
                    return error.GeometryTooLarge,
                else => |e| return e,
            };
            if (!c.constantSpan(c.basis.find((lo + hi) * 0.5))) {
                c.divide(ctx.alloc, ctx.work, &params, lo, hi, div_limit) catch |err| switch (err) {
                    error.GeometryTooLarge => if (cap_segs != null and effective_count == cap_segs.? and !ctx.work.cancelled())
                        return error.SegmentCapExceeded
                    else
                        return error.GeometryTooLarge,
                    else => |e| return e,
                };
            }
        }
        try params.append(ctx.alloc, range[1]);
        if (cap_segs) |cap| if (params.items.len - 1 > cap) return error.SegmentCapExceeded;
        const pts = try ctx.alloc.alloc(V, params.items.len);
        for (params.items, pts) |u, *p| p.* = c.at(u).point;
        return pts;
    }
    return unsupported;
}

fn tessellateTrimmedExtrusion(ctx: *Context, basis: Entity, u_start: f64, v_start: f64, u_end: f64, v_end: f64, usense: bool, vsense: bool, same_sense: bool) StandaloneError!void {
    const profile = ctx.file.refAt(basis, 0) orelse return invalid;
    if (!profile.isType("IFCARBITRARYOPENPROFILEDEF") and !profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) return unsupported;
    const curve = ctx.file.refAt(profile, 2) orelse return invalid;
    const direction = mapping.strictPlacementDirection(ctx.file, basis, 2, 3, @splat(0)) orelse return invalid;
    const depth = try number(basis, 3);
    if (!(depth > 0) or basis.refIdAt(2) == null) return invalid;
    const frame = if ((basis.valueAt(1) orelse return invalid) == .omitted) mapping.Mat4.identity() else try placement(ctx.file, basis, 1);
    const v_range = try nonPeriodicRange(v_start, v_end, vsense, null);

    if (curve.isType("IFCBSPLINECURVEWITHKNOTS") or curve.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
        const spline = try Spline.read(ctx.file, ctx.alloc, ctx.work, basis);
        const u_range = try nonPeriodicRange(u_start, u_end, usense, spline.net.u.domain());
        return tessellateSplineRect(ctx, spline, u_range, v_range, same_sense);
    }

    const pts = try sampleTrimmedProfileCurve(ctx, curve, u_start, u_end, usense);
    const axis_vec = vec.scale(direction, depth);
    const off0 = vec.scale(axis_vec, v_range[0]);
    const off1 = vec.scale(axis_vec, v_range[1]);
    const base: u32 = @intCast(ctx.verts.items.len);
    const limit: usize = if (ctx.display) max_display else max_added;
    if (pts.len * 2 > limit) return error.GeometryTooLarge;
    try ctx.verts.ensureUnusedCapacity(ctx.alloc, pts.len * 2);
    for (pts) |p| {
        ctx.verts.appendAssumeCapacity(frame.transformPoint(vec.add(p, off0)));
        ctx.verts.appendAssumeCapacity(frame.transformPoint(vec.add(p, off1)));
    }
    try ctx.tris.ensureUnusedCapacity(ctx.alloc, (pts.len - 1) * 2);
    for (0..pts.len - 1) |i| {
        const q00 = base + @as(u32, @intCast(2 * i));
        const q01 = base + @as(u32, @intCast(2 * i + 1));
        const q10 = base + @as(u32, @intCast(2 * (i + 1)));
        const q11 = base + @as(u32, @intCast(2 * (i + 1) + 1));
        try appendQuadOriented(ctx, q00, q10, q11, q01, same_sense);
    }
}

fn rotateAroundAxis(radial: V, axis_dir: V, angle: f64) V {
    const c = @cos(angle);
    const s = @sin(angle);
    const perp = vec.cross(axis_dir, radial);
    return vec.add(vec.scale(radial, c), vec.scale(perp, s));
}

fn tessellateTrimmedRevolution(ctx: *Context, basis: Entity, u_start: f64, v_start: f64, u_end: f64, v_end: f64, usense: bool, vsense: bool, same_sense: bool) StandaloneError!void {
    const profile = ctx.file.refAt(basis, 0) orelse return invalid;
    if (!profile.isType("IFCARBITRARYOPENPROFILEDEF") and !profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) return unsupported;
    const curve = ctx.file.refAt(profile, 2) orelse return invalid;
    const frame = if ((basis.valueAt(1) orelse return invalid) == .omitted) mapping.Mat4.identity() else try placement(ctx.file, basis, 1);
    const axis_ent = ctx.file.refAt(basis, 2) orelse return invalid;
    if (!axis_ent.isType("IFCAXIS1PLACEMENT")) return invalid;
    const axis_origin = try mapping.curvePoint(ctx.file, axis_ent.valueAt(0) orelse return invalid);
    const axis_dir = mapping.strictPlacementDirection(ctx.file, axis_ent, 1, 3, .{ 0, 0, 1 }) orelse return invalid;

    const angle_scale = units.resolvePlaneAngle(ctx.file).factor() orelse return invalid;
    const u_range = try periodicAngleRange(u_start * angle_scale, u_end * angle_scale, usense);
    const pts = try sampleTrimmedProfileCurve(ctx, curve, v_start, v_end, vsense);

    var max_radius: f64 = 0;
    const centers = try ctx.alloc.alloc(V, pts.len);
    const radials = try ctx.alloc.alloc(V, pts.len);
    for (pts, centers, radials) |p, *center, *radial| {
        const rel = vec.sub(p, axis_origin);
        center.* = vec.add(axis_origin, vec.scale(axis_dir, vec.dot(rel, axis_dir)));
        radial.* = vec.sub(p, center.*);
        max_radius = @max(max_radius, vec.length(radial.*));
    }
    if (!(max_radius > 0 and std.math.isFinite(max_radius))) return invalid;

    const span_u = u_range[1] - u_range[0];
    const nu = try angularSegments(ctx, max_radius, span_u);
    const full_u = @abs(span_u - std.math.tau) <= 1e-9;
    const cols = if (full_u) nu else nu + 1;
    const limit: usize = if (ctx.display) max_display else max_added;
    const est_verts = std.math.mul(usize, cols, pts.len) catch return error.GeometryTooLarge;
    if (est_verts > limit) return error.GeometryTooLarge;
    try ctx.work.spend(16 * est_verts);

    const row_ids = try ctx.alloc.alloc([]u32, pts.len);
    for (pts, centers, radials, 0..) |_, center, radial, j| {
        const r = vec.length(radial);
        if (r <= 1e-12 * max_radius) {
            const pole_id: u32 = @intCast(ctx.verts.items.len);
            try ctx.verts.append(ctx.alloc, frame.transformPoint(center));
            row_ids[j] = try ctx.alloc.alloc(u32, 1);
            row_ids[j][0] = pole_id;
        } else {
            const row = try ctx.alloc.alloc(u32, cols);
            for (0..cols) |i| {
                const angle = u_range[0] + span_u * ratio(i, nu);
                row[i] = @intCast(ctx.verts.items.len);
                try ctx.verts.append(ctx.alloc, frame.transformPoint(vec.add(center, rotateAroundAxis(radial, axis_dir, angle))));
            }
            row_ids[j] = row;
        }
    }
    for (0..pts.len - 1) |j| {
        const bot = row_ids[j];
        const top = row_ids[j + 1];
        for (0..nu) |i| {
            const next = if (full_u) (i + 1) % nu else i + 1;
            const q00 = if (bot.len == 1) bot[0] else bot[i];
            const q10 = if (bot.len == 1) bot[0] else bot[next];
            const q01 = if (top.len == 1) top[0] else top[i];
            const q11 = if (top.len == 1) top[0] else top[next];
            if (bot.len == 1 and top.len == 1) continue;
            if (bot.len == 1) {
                try appendTriOriented(ctx, q00, q11, q01, same_sense);
            } else if (top.len == 1) {
                try appendTriOriented(ctx, q00, q10, q01, same_sense);
            } else {
                try appendQuadOriented(ctx, q00, q10, q11, q01, same_sense);
            }
        }
    }
}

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

test "narrow knot span never silently accepts an out-of-tolerance mesh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Writer = @import("../testing/brep_writer.zig").Writer;
    // Degree-(1,1) surface with a narrow U knot span trimmed to the first patch:
    // z = x * y has midpoint Z error 0.25 (125x chord=0.002) across a 2-triangle
    // quad. Refinement must either subdivide within tolerance or fail closed
    // (MalformedGeometry / GeometryTooLarge), never silently mark the diagonal flat.
    inline for (.{ "3.E-10", "1.E-18" }) |knot| {
        var w = Writer{ .a = a };
        const p00 = try w.point(.{ 0, 0, 0 });
        const p01 = try w.point(.{ 0, 1, 0 });
        const p10 = try w.point(.{ 1, 0, 0 });
        const p11 = try w.point(.{ 1, 1, 1 });
        const p20 = try w.point(.{ 2, 0, 0 });
        const p21 = try w.point(.{ 2, 1, 1 });
        const id = try w.put(
            "IFCBSPLINESURFACEWITHKNOTS(1,1,((#{d},#{d}),(#{d},#{d}),(#{d},#{d})),.UNSPECIFIED.,.F.,.F.,.F.,(2,1,2),(2,2),(0.," ++ knot ++ ",1.),(0.,1.),.UNSPECIFIED.)",
            .{ p00, p01, p10, p11, p20, p21 },
        );
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var ctx = Context{ .alloc = a, .file = &file, .work = &work, .quality = .{ .chord_error = 0.002, .max_angle = 0.1, .max_segments = 4096 } };
        try ctx.verts.appendSlice(a, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 1 }, .{ 0, 1, 0 } });
        if (append(&ctx, file.byId(id).?, true, &.{&.{ 0, 1, 2, 3 }})) {
            try std.testing.expect(ctx.tris.items.len > 2);
            for (ctx.tris.items) |t| {
                for ([_]V{
                    .{ 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0 },
                    .{ 0.5, 0.5, 0.0 },
                    .{ 0.0, 0.5, 0.5 },
                    .{ 0.5, 0.0, 0.5 },
                }) |weights| {
                    var q: V = @splat(0);
                    for (weights, t) |weight, corner| q = vec.add(q, vec.scale(ctx.verts.items[corner], weight));
                    try std.testing.expect(@abs(q[2] - q[0] * q[1]) <= 0.0025);
                }
            }
        } else |err| {
            try std.testing.expect(err == error.MalformedGeometry or err == error.GeometryTooLarge);
        }
    }
}

test "triangulateConvexStrip declines narrow self-intersecting UV rings and cylinder append rejects them (#313)" {
    const a = std.testing.allocator;
    const uv_ring = [_]UV{
        .{ 0.0, 0.0 },
        .{ 2e-13, -0.1 },
        .{ 3e-13, 0.1 },
        .{ 1e-13, 0.2 },
        .{ 0.5e-13, 0.0 },
        .{ 1e-13, -0.1 },
        .{ 0.5, -0.1 },
        .{ 1.0, 0.0 },
        .{ 1e-13, 0.0 },
    };
    var verts: [uv_ring.len]Vertex = undefined;
    for (uv_ring, &verts) |uv, *v| v.* = .{ .uv = uv, .point = .{ uv[0], uv[1], 0 } };
    try std.testing.expectEqual(@as(?[][3]u32, null), try triangulateConvexStrip(a, &verts));

    // Through trimmed_surface.append on a unit cylinder, the exact same 9-point UV
    // ring must be rejected as MalformedGeometry rather than emitting overlapping tris.
    const fixture = @import("../testing/step_fixture.zig");
    const src = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCCYLINDRICALSURFACE(#2,1.);",
    });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var file = try @import("../parser/parser.zig").parseBytes(aa, src, "self_intersect_cyl.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = aa, .file = &file, .work = &work, .quality = .{ .chord_error = 0.001, .max_angle = 0.2, .max_segments = 4096 } };
    var loop: [uv_ring.len]u32 = undefined;
    for (uv_ring, &loop, 0..) |uv, *id, i| {
        id.* = @intCast(i);
        try ctx.verts.append(aa, .{ @cos(uv[0]), @sin(uv[0]), uv[1] });
    }
    try std.testing.expectError(error.MalformedGeometry, append(&ctx, file.byId(3).?, true, &.{&loop}));

    // (0,0), (1,0.1), (5,0.5) evaluates to 0.0 in f64 but has a negative f128
    // determinant; triangulateConvexStrip must decline any ring containing it.
    const f64_tie_ring = [_]UV{
        .{ 0.0, 0.0 },
        .{ 1.0, 0.1 },
        .{ 5.0, 0.5 },
        .{ 5.0, 1.0 },
        .{ 4.0, 1.0 },
        .{ 3.0, 1.0 },
        .{ 2.0, 1.0 },
        .{ 0.0, 1.0 },
    };
    var tie_verts: [f64_tie_ring.len]Vertex = undefined;
    for (f64_tie_ring, &tie_verts) |uv, *v| v.* = .{ .uv = uv, .point = .{ uv[0], uv[1], 0 } };
    try std.testing.expectEqual(@as(f64, 0.0), orient(f64_tie_ring[0], f64_tie_ring[1], f64_tie_ring[2]));
    try std.testing.expect(orientExact(f64_tie_ring[0], f64_tie_ring[1], f64_tie_ring[2]) < 0);
    try std.testing.expectEqual(@as(?[][3]u32, null), try triangulateConvexStrip(a, &tie_verts));
}
