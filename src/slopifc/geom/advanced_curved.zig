//! Tessellation of spline edges and trimmed surfaces in an advanced shell.
//! Face boundaries always reuse the edge sampler's vertices, including seams.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const nurbs = @import("nurbs.zig");
const trimmed = @import("trimmed_surface.zig");
const Context = @import("advanced_brep.zig").Context;
const End = @import("advanced_brep.zig").End;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const Work = @import("work.zig").Work;
const V = @import("taxonomy.zig").Point3;
const Error = mapping.Error;
const invalid = error.MalformedGeometry;
const unsupported = error.UnsupportedEntity;

fn lerp(a: V, b: V, t: f64) V {
    return vec.add(a, vec.scale(vec.sub(b, a), t));
}

fn number(e: Entity, i: usize) Error!f64 {
    const x = (e.valueAt(i) orelse return invalid).asReal() orelse return invalid;
    if (!std.math.isFinite(x)) return invalid;
    return x;
}

fn location(ctx: *Context, e: Entity, i: usize) Error!V {
    return mapping.strictCurvePoint(ctx.file, e.valueAt(i) orelse return invalid) catch return invalid;
}

fn knots(ctx: *Context, e: Entity, n: usize, mi: usize, ki: usize) Error![]const f64 {
    const mult = e.listAt(mi) orelse return invalid;
    const values = e.listAt(ki) orelse return invalid;
    if (n < 4 or values.len < 2 or values.len != mult.len) return invalid;
    if (n > 4096) return error.GeometryTooLarge;
    const out = try ctx.alloc.alloc(f64, n + 4);
    var written: usize = 0;
    for (values, mult, 0..) |arg, count, i| {
        const u = arg.value.asReal() orelse return invalid;
        if (!std.math.isFinite(u) or (written > 0 and u <= out[written - 1])) return invalid;
        if (count.value != .integer) return invalid;
        const m = std.math.cast(usize, count.value.integer) orelse return invalid;
        if (i == 0 or i + 1 == values.len) {
            if (m != 4) return unsupported;
        } else if (m == 0 or m > 3) return invalid;
        if (m > out.len - written) return invalid;
        @memset(out[written..][0..m], u);
        written += m;
    }
    if (written != out.len or !std.math.isFinite(out[written - 1] - out[0])) return invalid;
    return out;
}

const Cubic = [4]V;

// de Boor's triangular scheme with a distinct argument per column (blossom).
// The four combinations of span endpoints give the exact Bezier control net.
fn bezier(cp: []const V, k: []const f64, i: usize, start: f64, end: f64) Cubic {
    var result: Cubic = undefined;
    for (0..4) |j| {
        var d = cp[i - 3 ..][0..4].*;
        for (1..4) |r| {
            const u = if (r <= j) end else start;
            var h: usize = 3;
            while (h >= r) : (h -= 1) {
                const lo = k[i - 3 + h];
                const hi = k[i + 1 + h - r];
                d[h] = lerp(d[h - 1], d[h], (u - lo) / (hi - lo));
            }
        }
        result[j] = d[3];
    }
    return result;
}

fn bisect(b: Cubic) [2]Cubic {
    const ab = lerp(b[0], b[1], 0.5);
    const bc = lerp(b[1], b[2], 0.5);
    const cd = lerp(b[2], b[3], 0.5);
    const left = lerp(ab, bc, 0.5);
    const right = lerp(bc, cd, 0.5);
    const mid = lerp(left, right, 0.5);
    return .{ .{ b[0], ab, left, mid }, .{ mid, right, cd, b[3] } };
}

const Sampler = struct {
    ctx: *Context,
    chord: f64,
    cos_turn: f64,
    remaining: usize,
    params: ?*std.ArrayListUnmanaged(f64) = null,

    fn flat(self: Sampler, b: Cubic) bool {
        const line = vec.sub(b[3], b[0]);
        const direction = vec.normalize(line) orelse return false;
        // The entire convex hull must lie inside the chord's error tube.
        for (b[1..3]) |p| if (!(vec.length(vec.cross(direction, vec.sub(p, b[0]))) <= self.chord)) return false;
        for (b[1..], b[0..3]) |p, q| {
            const delta = vec.sub(p, q);
            if (!(vec.dot(delta, direction) >= self.cos_turn * vec.length(delta))) return false;
        }
        return true;
    }

    fn degenerate(b: Cubic) bool {
        for (b[1..]) |p| if (vec.normalize(vec.sub(p, b[0])) != null) return false;
        return true;
    }

    fn emit(self: *Sampler, b: Cubic, lo: f64, hi: f64, depth: usize) Error!void {
        if (degenerate(b)) return;
        if (self.remaining == 0) return error.GeometryTooLarge;
        try self.ctx.work.spend(64);
        if (self.flat(b)) {
            self.remaining -= 1;
            try self.ctx.verts.append(self.ctx.alloc, b[3]);
            if (self.params) |ps| try ps.append(self.ctx.alloc, hi);
            return;
        }
        if (depth >= 16) return error.GeometryTooLarge;
        const mid = 0.5 * (lo + hi);
        const parts = bisect(b);
        try self.emit(parts[0], lo, mid, depth + 1);
        try self.emit(parts[1], mid, hi, depth + 1);
    }
};

/// Append the interior samples of a spline edge. A curve that still ends at
/// the authored place of a corrected vertex is sheared onto the vertex.
pub fn sample(ctx: *Context, curve: Entity, start: End, end: End, forward: bool) Error!void {
    return sampleWithParams(ctx, curve, start, end, forward, null);
}

/// Same as `sample`, optionally recording the full curve parameter list
/// (including start and end parameters in traversal order) for shared-edge
/// surface refinement.
pub fn sampleWithParams(ctx: *Context, curve: Entity, start: End, end: End, forward: bool, out_params: ?*std.ArrayListUnmanaged(f64)) Error!void {
    const first = ctx.verts.items.len;
    errdefer ctx.verts.shrinkRetainingCapacity(first);
    var interior_params: std.ArrayListUnmanaged(f64) = .empty;
    var domain: [2]f64 = .{ 0, 1 };
    const want_params = out_params != null;
    var ends = if (curve.isType("IFCBSPLINECURVEWITHKNOTS") and try number(curve, 0) == 3)
        // Its reader takes clamped nets only.
        cubic(ctx, curve, if (want_params) &interior_params else null, &domain) catch |err| blk: {
            if (err != unsupported) return err;
            interior_params.clearRetainingCapacity();
            break :blk try general(ctx, curve, if (want_params) &interior_params else null, &domain);
        }
    else
        try general(ctx, curve, if (want_params) &interior_params else null, &domain);
    const added = ctx.verts.items[first..];
    if (!forward) {
        std.mem.reverse(V, added);
        std.mem.swap(V, &ends[0], &ends[1]);
        if (want_params) {
            std.mem.reverse(f64, interior_params.items);
            std.mem.swap(f64, &domain[0], &domain[1]);
        }
    }
    const tol = @import("../analytic/curves.zig").lengthTolerance(&.{ start.at, end.at }, vec.distance(start.at, end.at));
    if (!(start.fits(ends[0], tol) and end.fits(ends[1], tol))) return invalid;
    if (out_params) |ps| {
        ps.clearRetainingCapacity();
        try ps.ensureTotalCapacity(ctx.alloc, interior_params.items.len + 2);
        ps.appendAssumeCapacity(domain[0]);
        ps.appendSliceAssumeCapacity(interior_params.items);
        ps.appendAssumeCapacity(domain[1]);
    }
    if (!start.corrected() and !end.corrected()) return;
    for (added, 1..) |*p, i| p.* = vec.add(p.*, lerp(vec.sub(start.at, ends[0]), vec.sub(end.at, ends[1]), fraction(i, added.len + 1)));
}

/// Interior samples of a spline of any degree or weights, and its two ends.
fn general(ctx: *Context, e: Entity, out_params: ?*std.ArrayListUnmanaged(f64), out_domain: *[2]f64) Error![2]V {
    const curve = try nurbs.Curve.read(ctx.file, ctx.alloc, e);
    const q = ctx.quality;
    const limit = nurbs.Curve.Limit{
        .turn = if (q) |v| v.max_angle else std.math.pi / 16.0,
        .sagitta = if (q) |v| v.chord_error orelse return invalid else std.math.inf(f64),
        .count = @max(@as(usize, 1), @as(usize, if (q) |v| @min(v.max_segments, 65536) else 4096)) - 1,
    };
    var parameters: std.ArrayListUnmanaged(f64) = .empty;
    var spans = curve.basis.spans();
    var active_start: f64 = 0;
    var active_end: f64 = 0;
    var had_active = false;
    while (spans.next()) |span| {
        if (curve.constantSpan(curve.basis.find((span[0] + span[1]) / 2))) continue;
        // A joint between two active spans ends a segment too.
        if (had_active) {
            try nurbs.Curve.put(ctx.alloc, &parameters, span[0], limit);
        } else {
            active_start = span[0];
        }
        active_end = span[1];
        try curve.divide(ctx.alloc, ctx.work, &parameters, span[0], span[1], limit);
        had_active = true;
    }
    if (!had_active) return invalid;
    for (parameters.items) |u| try ctx.verts.append(ctx.alloc, curve.at(u).point);
    const range = curve.basis.domain();
    out_domain.* = .{ active_start, active_end };
    if (out_params) |ps| try ps.appendSlice(ctx.alloc, parameters.items);
    return .{ curve.at(range[0]).point, curve.at(range[1]).point };
}

/// Interior samples of a clamped cubic, and its two ends.
fn cubic(ctx: *Context, curve: Entity, out_params: ?*std.ArrayListUnmanaged(f64), out_domain: *[2]f64) Error![2]V {
    const refs = curve.listAt(1) orelse return invalid;
    const k = try knots(ctx, curve, refs.len, 5, 6);
    const cp = try ctx.alloc.alloc(V, refs.len);
    for (cp, refs) |*p, arg| p.* = mapping.strictCurvePoint(ctx.file, arg.value) catch return invalid;
    const q = ctx.quality;
    var sampler = Sampler{
        .ctx = ctx,
        .chord = if (q) |v| v.chord_error orelse return invalid else std.math.inf(f64),
        .cos_turn = @cos(if (q) |v| v.max_angle / 2 else @as(f64, std.math.pi / 32.0)),
        .remaining = if (q) |v| @min(v.max_segments, 65536) else 4096,
        .params = out_params,
    };
    const first = ctx.verts.items.len;
    var active_start: f64 = k[3];
    var active_end: f64 = k[cp.len];
    var had_active = false;
    for (3..cp.len) |i| if (k[i] < k[i + 1]) {
        const b = bezier(cp, k, i, k[i], k[i + 1]);
        if (Sampler.degenerate(b)) continue;
        if (!had_active) {
            active_start = k[i];
            had_active = true;
        }
        active_end = k[i + 1];
        try sampler.emit(b, k[i], k[i + 1], 0);
    };
    if (ctx.verts.items.len == first) return invalid;
    // The edge already owns its exact end points.
    _ = ctx.verts.pop();
    if (out_params) |ps| _ = ps.pop();
    out_domain.* = .{ active_start, active_end };
    return .{ cp[0], cp[cp.len - 1] };
}

pub fn append(ctx: *Context, surface: Entity, same_sense: bool, loops: []const []const u32, edge_sizes: []const usize) Error!void {
    const is_rev = surface.isType("IFCSURFACEOFREVOLUTION");
    if (loops.len != 1 or (edge_sizes.len != 3 and edge_sizes.len != 4 and !(is_rev and (edge_sizes.len == 1 or edge_sizes.len == 2)))) return unsupported;
    const ring = loops[0];
    var edges: [4][]u32 = undefined;
    var offset: usize = 0;
    for (edge_sizes, 0..) |n, i| {
        if (n == 0 or n > ring.len - offset) return invalid;
        edges[i] = try ctx.alloc.alloc(u32, n + 1);
        @memcpy(edges[i][0..n], ring[offset..][0..n]);
        offset += n;
        edges[i][n] = ring[offset % ring.len];
    }
    if (offset != ring.len) return invalid;
    if (is_rev) return revolve(ctx, surface, same_sense, edges[0..edge_sizes.len]);
    if (surface.isType("IFCSPHERICALSURFACE") or surface.isType("IFCTOROIDALSURFACE")) return round(ctx, surface, same_sense, edges[0..edge_sizes.len]);
    if (surface.isType("IFCRATIONALBSPLINESURFACEWITHKNOTS") and edge_sizes.len == 4) return ruled(ctx, surface, edges);
    return unsupported;
}

// Join two polylines traversed in the same direction, including unequal
// segment counts. A one-vertex row is a pole of the surface.
fn strip(ctx: *Context, a: []const u32, b: []const u32) Error!void {
    const na = a.len - 1;
    const nb = b.len - 1;
    var i: usize = 0;
    var j: usize = 0;
    try ctx.tris.ensureUnusedCapacity(ctx.alloc, na + nb);
    while (i < na or j < nb) {
        if (j == nb or (i < na and (2 * i + 1) * @as(u64, nb) <= (2 * j + 1) * @as(u64, na))) {
            ctx.tris.appendAssumeCapacity(.{ a[i], a[i + 1], b[j] });
            i += 1;
        } else {
            ctx.tris.appendAssumeCapacity(.{ a[i], b[j + 1], b[j] });
            j += 1;
        }
    }
}

const Axis = struct {
    origin: V,
    normal: V,
    fn split(self: Axis, p: V) struct { height: f64, radius: f64, radial: V } {
        const delta = vec.sub(p, self.origin);
        const h = vec.dot(delta, self.normal);
        const d = vec.sub(delta, vec.scale(self.normal, h));
        return .{ .height = h, .radius = vec.length(d), .radial = d };
    }
    fn turn(self: Axis, a: V, b: V) f64 {
        return std.math.atan2(vec.dot(self.normal, vec.cross(a, b)), vec.dot(a, b));
    }
    fn rim(self: Axis, ctx: *Context, edge: []const u32) ?f64 {
        if (edge.len < 3) return null;
        const start = self.split(ctx.verts.items[edge[0]]);
        const tol = 1e-7 * @max(1, start.radius);
        if (start.radius < tol) return null;
        var previous = start.radial;
        var angle: f64 = 0;
        for (edge[1..]) |i| {
            const next = self.split(ctx.verts.items[i]);
            if (@abs(next.height - start.height) > tol or @abs(next.radius - start.radius) > tol) return null;
            const step = self.turn(previous, next.radial);
            if (step == 0 or step * angle < 0 or @abs(step) >= std.math.pi) return null;
            angle += step;
            previous = next.radial;
        }
        if (!(@abs(angle) <= std.math.tau + 1e-7)) return null;
        return angle;
    }
};

fn fraction(index: usize, total: usize) f64 {
    return @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(total));
}

const GeneratorLine = struct { origin: V, direction: V };

// Face edges bound the sweep. We only need the supporting line here.
// Keep accepting exported 3D lines, but require consistent dimensions.
fn generatorLine(ctx: *Context, curve: Entity) Error!GeneratorLine {
    if (curve.isType("IFCPOLYLINE")) {
        const points = curve.listAt(0) orelse return invalid;
        if (points.len != 2) return unsupported;
        const a = mapping.curveCoordinates(ctx.file, points[0].value) catch return invalid;
        const b = mapping.curveCoordinates(ctx.file, points[1].value) catch return invalid;
        if (a.n != b.n) return invalid;
        return .{ .origin = a.c, .direction = vec.normalize(vec.sub(b.c, a.c)) orelse return invalid };
    }
    const coords = mapping.curveCoordinates(ctx.file, curve.valueAt(0) orelse return invalid) catch return invalid;
    const vector = ctx.file.refAt(curve, 1) orelse return invalid;
    if (!vector.isType("IFCVECTOR") or vector.refIdAt(0) == null or !(try number(vector, 1) > 0)) return invalid;
    const dir = mapping.strictPlacementDirection(ctx.file, vector, 0, coords.n, @splat(0)) orelse return invalid;
    return .{ .origin = coords.c, .direction = dir };
}

const Sides = struct { []u32, []u32, []u32, []u32, f64, f64 };

/// Two edges around the axis, or one and a pole, with the edges between them
/// and the angles that both cover.
fn sides(ctx: *Context, axis: Axis, edges: []const []u32) Error!Sides {
    // The other two edges follow the generator, possibly at a varying
    // longitude where a pipe elbow meets another cylindrical surface.
    const first = for (edges, 0..) |edge, i| {
        if (axis.rim(ctx, edge) != null) break i;
    } else return unsupported;
    const top = edges[first];
    const right = edges[(first + 1) % edges.len];
    const left = edges[(first + edges.len - 1) % edges.len];
    const bottom = if (edges.len == 4) edges[(first + 2) % 4] else right[right.len - 1 ..];
    std.mem.reverse(u32, left);
    std.mem.reverse(u32, bottom);
    const sweep = axis.rim(ctx, top).?;
    const end_sweep = if (bottom.len == 1) sweep else axis.rim(ctx, bottom) orelse return unsupported;
    if (!(end_sweep * sweep > 0)) return invalid;
    return .{ top, right, bottom, left, sweep, end_sweep };
}

/// A patch of a sphere or a torus between two of its own parallels needs far
/// fewer triangles as a grid. Any other face (including a complementary patch
/// whose orientation opposes the grid's analytic normal) is triangulated as
/// trimmed.
fn round(ctx: *Context, surface: Entity, same_sense: bool, edges: []const []u32) Error!void {
    const frame = ctx.file.refAt(surface, 0) orelse return invalid;
    if (!frame.isType("IFCAXIS2PLACEMENT3D")) return invalid;
    const position = mapping.strictAxisPlacementTransform(ctx.file, frame.id) orelse return invalid;
    const torus = surface.isType("IFCTOROIDALSURFACE");
    const tube = Tube{
        .axis = .{ .origin = position.transformPoint(@splat(0)), .normal = position.transformVec(.{ 0, 0, 1 }) },
        .major = if (torus) try number(surface, 1) else 0,
        .height = 0,
        .minor = try number(surface, if (torus) 2 else 1),
    };
    if (!(tube.minor > 0 and (!torus or tube.minor < tube.major))) return invalid;
    const top, const right, const bottom, const left, const sweep, const end_sweep = try sides(ctx, tube.axis, edges);
    const tri_start = ctx.tris.items.len;
    try tube.fill(ctx, .{ top, right, bottom, left }, sweep, end_sweep);
    const expected: f64 = if (same_sense) 1 else -1;
    for (ctx.tris.items[tri_start..]) |tri| {
        const a = ctx.verts.items[tri[0]];
        const b = ctx.verts.items[tri[1]];
        const c = ctx.verts.items[tri[2]];
        const n = vec.cross(vec.sub(b, a), vec.sub(c, a));
        const mid = vec.scale(vec.add(a, vec.add(b, c)), 1.0 / 3.0);
        const out = if (torus) blk: {
            const split = tube.axis.split(mid);
            const radial = vec.normalize(split.radial) orelse return unsupported;
            const ring_centre = vec.add(tube.axis.origin, vec.scale(radial, tube.major));
            break :blk vec.sub(mid, ring_centre);
        } else vec.sub(mid, tube.axis.origin);
        if (!(vec.dot(n, out) * expected > 0)) return unsupported;
    }
}

fn revolve(ctx: *Context, surface: Entity, same_sense: bool, edges: []const []u32) Error!void {
    const profile = ctx.file.refAt(surface, 0) orelse return invalid;
    if (profile.isType("IFCARBITRARYOPENPROFILEDEF") or profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) {
        const prof_curve = ctx.file.refAt(profile, 2) orelse return invalid;
        if (prof_curve.isType("IFCBSPLINECURVEWITHKNOTS") or prof_curve.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
            return revolveBSpline(ctx, surface, same_sense, edges);
        }
    }
    if (edges.len == 1 or edges.len == 2) return unsupported;
    // Position carries both the generator and its axis into the shell.
    // Compare heights and radii in their respective frames.
    const position: mapping.Mat4 = if ((surface.valueAt(1) orelse return invalid) == .omitted) .identity() else blk: {
        const frame = ctx.file.refAt(surface, 1) orelse return invalid;
        if (!frame.isType("IFCAXIS2PLACEMENT3D")) return invalid;
        break :blk mapping.strictAxisPlacementTransform(ctx.file, frame.id) orelse return invalid;
    };
    const placement = ctx.file.refAt(surface, 2) orelse return invalid;
    if (!placement.isType("IFCAXIS1PLACEMENT")) return invalid;
    const local = Axis{ .origin = try location(ctx, placement, 0), .normal = mapping.strictPlacementDirection(ctx.file, placement, 1, 3, .{ 0, 0, 1 }) orelse return invalid };
    const axis = Axis{ .origin = position.transformPoint(local.origin), .normal = position.transformVec(local.normal) };
    if (!profile.isType("IFCARBITRARYOPENPROFILEDEF")) return unsupported;
    const curve = ctx.file.refAt(profile, 2) orelse return invalid;
    const basis = if (curve.isType("IFCTRIMMEDCURVE"))
        ctx.file.refAt(curve, 0) orelse return invalid
    else if (curve.isType("IFCPOLYLINE")) curve else return unsupported;

    const top, const right, const bottom, const left, const sweep, const end_sweep = try sides(ctx, axis, edges);
    const a = axis.split(ctx.verts.items[top[0]]);
    const b = axis.split(ctx.verts.items[bottom[0]]);
    const tol = 1e-7 * @max(1, a.radius, b.radius);
    if (bottom.len == 1 and b.radius > tol) return unsupported;
    if (basis.isType("IFCLINE") or basis.isType("IFCPOLYLINE")) {
        if (left.len != 2 or right.len != 2 or @abs(sweep - end_sweep) > 1e-6) return unsupported;
        const line = try generatorLine(ctx, basis);
        const p = local.split(line.origin);
        const dir = line.direction;
        const radial = vec.normalize(p.radial) orelse return unsupported;
        const dz = vec.dot(dir, local.normal);
        const dr = vec.dot(dir, radial);
        if (@abs(vec.dot(dir, vec.cross(radial, local.normal))) > 1e-7) return unsupported;
        for ([_]V{ ctx.verts.items[top[0]], ctx.verts.items[bottom[0]] }) |point| {
            const v = axis.split(point);
            if (@abs((v.height - p.height) * dr - (v.radius - p.radius) * dz) > tol) return unsupported;
        }
        if (bottom.len > 1 and @abs(axis.turn(a.radial, b.radial)) > 1e-6) return unsupported;
        return strip(ctx, top, bottom);
    }
    if (!basis.isType("IFCCIRCLE")) return unsupported;
    const frame = ctx.file.refAt(basis, 0) orelse return invalid;
    const circle = mapping.strictAxisPlacementTransform(ctx.file, frame.id) orelse return invalid;
    const normal = circle.transformVec(.{ 0, 0, 1 });
    const centre = local.split(circle.transformPoint(@splat(0)));
    const radius = try number(basis, 1);
    if (!(radius > 0) or @abs(vec.dot(normal, local.normal)) > 1e-7 or @abs(vec.dot(normal, centre.radial)) > tol) return unsupported;
    // The arc can bulge away from a centre beyond the axis. Its major radius
    // is then negative on the side of the axis that the face occupies.
    const outer = if (a.radius > b.radius) a else b;
    var major = centre.radius;
    const across = outer.height - centre.height;
    const offset = [2]f64{ @abs(vec.length2(.{ outer.radius - major, across }) - radius), @abs(vec.length2(.{ outer.radius + major, across }) - radius) };
    if (offset[1] < offset[0]) major = -major;
    const tube = Tube{ .axis = axis, .major = major, .height = centre.height, .minor = radius };
    try tube.fill(ctx, .{ top, right, bottom, left }, sweep, end_sweep);
}

const RevSample = struct { v: f64, u: f64 };

fn revSampleInterval(ctx: *Context, curve: nurbs.Curve, from: f64, to: f64, out: *std.ArrayListUnmanaged(f64)) Error!void {
    const q = ctx.quality;
    const limit = nurbs.Curve.Limit{
        .turn = if (q) |v| v.max_angle else std.math.pi / 16.0,
        .sagitta = if (q) |v| v.chord_error orelse return invalid else std.math.inf(f64),
        .count = @max(@as(usize, 1), @as(usize, if (q) |v| @min(v.max_segments, 65536) else 4096)) - 1,
    };
    const lo_all = @min(from, to);
    const hi_all = @max(from, to);
    var active: std.ArrayListUnmanaged([2]f64) = .empty;
    var spans = curve.basis.spans();
    while (spans.next()) |sp| {
        const lo = @max(sp[0], lo_all);
        const hi = @min(sp[1], hi_all);
        if (!(hi > lo)) continue;
        try active.append(ctx.alloc, .{ lo, hi });
    }
    const forward = to >= from;
    for (0..active.items.len) |idx| {
        const k = if (forward) idx else active.items.len - 1 - idx;
        const sp = active.items[k];
        const a = if (forward) sp[0] else sp[1];
        const b = if (forward) sp[1] else sp[0];
        if (idx > 0) try nurbs.Curve.put(ctx.alloc, out, a, limit);
        if (!curve.constantSpan(curve.basis.find(0.5 * (sp[0] + sp[1])))) {
            try curve.divide(ctx.alloc, ctx.work, out, a, b, limit);
        }
    }
}

fn revLongitude(side: []const RevSample, v: f64, cursor: *usize) f64 {
    while (cursor.* + 1 < side.len - 1 and (side[cursor.* + 1].v - v) * (side[0].v - v) > 0) cursor.* += 1;
    const a = side[cursor.*];
    const b = side[cursor.* + 1];
    const t = if (a.v == b.v) 0.0 else (v - a.v) / (b.v - a.v);
    return a.u + t * (b.u - a.u);
}

/// Join two polylines traversed in the same meridian direction, advancing by
/// actual meridian parameter `v` (signed by `dir` = +1 or -1) instead of raw
/// array index ratios so non-uniformly knot-inserted seams never skew.
fn stripByV(ctx: *Context, a: []const u32, a_v: []const f64, b: []const u32, b_v: []const f64, dir: f64) Error!void {
    const na = a.len - 1;
    const nb = b.len - 1;
    var i: usize = 0;
    var j: usize = 0;
    try ctx.tris.ensureUnusedCapacity(ctx.alloc, na + nb);
    while (i < na or j < nb) {
        const take_a = if (j == nb)
            true
        else if (i == na)
            false
        else
            0.5 * (a_v[i] + a_v[i + 1]) * dir <= 0.5 * (b_v[j] + b_v[j + 1]) * dir;
        if (take_a) {
            ctx.tris.appendAssumeCapacity(.{ a[i], a[i + 1], b[j] });
            i += 1;
        } else {
            ctx.tris.appendAssumeCapacity(.{ a[i], b[j + 1], b[j] });
            j += 1;
        }
    }
}

fn revSideParameters(ctx: *Context, rev: trimmed.Revolution, edge: []const u32, start_u: ?f64) Error![]RevSample {
    const samples = try ctx.alloc.alloc(RevSample, edge.len);
    const box = ctx.corners(edge);
    const diameter = vec.distance(box[0], box[1]);
    const tol = if (ctx.approximate) diameter * 0.002 else mapping.sourceTolerance(ctx.file, &box, diameter);
    const pole_tol = @max(1e-7 * @max(1.0, rev.max_radius), tol);
    var prev_uv: ?[2]f64 = null;
    var start_is_pole = false;
    for (edge, 0..) |id, i| {
        const p = ctx.verts.items[id];
        const hit = try rev.locate(p, prev_uv, tol);
        if (!(hit.distance <= tol)) return invalid;
        var u = hit.uv[0];
        const v = hit.uv[1];
        const prof = rev.profileRH(v);
        if (i == 0) {
            if (prof.radius <= pole_tol) {
                start_is_pole = true;
            } else if (start_u) |base_u| {
                u += std.math.tau * @round((base_u - u) / std.math.tau);
            }
        } else {
            if (prof.radius <= pole_tol) {
                if (i != edge.len - 1) return unsupported;
                u = samples[i - 1].u;
            } else if (i == 1 and start_is_pole) {
                if (start_u) |base_u| u += std.math.tau * @round((base_u - u) / std.math.tau);
                samples[0].u = u;
            } else {
                u += std.math.tau * @round((samples[i - 1].u - u) / std.math.tau);
            }
            const dv = v - samples[i - 1].v;
            if (dv == 0 or dv * (samples[i - 1].v - samples[0].v) < 0) return unsupported;
        }
        samples[i] = .{ .v = v, .u = u };
        prev_uv = .{ u, v };
    }
    return samples;
}

fn mergeMeridianRows(
    alloc: std.mem.Allocator,
    v_start: f64,
    v_end: f64,
    base: []const f64,
    l: []const RevSample,
    r: []const RevSample,
    column: f64,
) Error![]f64 {
    const v_span = v_end - v_start;
    const dir: f64 = if (v_span > 0) 1.0 else -1.0;
    // Keep the profile knots and adaptive subdivisions. Projecting every
    // side sample across a whole parallel can put two rings almost on top
    // of one another, even when both edges are well spaced. Only add a
    // supplementary row if it clears a quarter of the finer local step.
    // A densely sampled side can still refine a coarse profile interval.
    // stripByV below always consumes all vertices of both shared edges.
    const same = 1e-9 * @abs(v_span);
    const eps = 1e-5 * @abs(v_span);
    // A knot within rounding distance of a rim supplies no interior row.
    // In that case the side samples alone may support a closed seam.
    const has_profile_row = for (base) |v| {
        if ((v - v_start) * dir > same and (v_end - v) * dir > same) break true;
    } else false;
    var merged: std.ArrayListUnmanaged(f64) = .empty;
    try merged.ensureTotalCapacity(alloc, base.len + l.len + r.len);
    var left: usize = 1;
    var right: usize = 1;
    var previous = v_start;
    for (0..base.len + 1) |i| {
        const next = if (i == base.len) v_end else base[i];
        const step = @abs(next - previous);
        while (left < l.len - 1 or right < r.len - 1) {
            const take_left = right == r.len - 1 or (left < l.len - 1 and (l[left].v - r[right].v) * dir <= 0);
            const side = if (take_left) l else r;
            const j = if (take_left) left else right;
            const v = side[j].v;
            if ((v - next) * dir > 0) break;
            if (take_left) left += 1 else right += 1;
            // A short pair alone should not force a dense grid. Compare
            // the longer incident step with the local profile spacing.
            // Keep sharp longitude changes so the side cannot cut across
            // the first interior column when a parallel is omitted.
            const spacing = @max(@abs(v - side[j - 1].v), @abs(side[j + 1].v - v));
            const turn = @max(@abs(side[j].u - side[j - 1].u), @abs(side[j + 1].u - side[j].u));
            const gap = if (has_profile_row and turn < 0.25 * column) @max(eps, @min(step, spacing) * 0.25) else eps;
            if ((v - previous) * dir > gap and (next - v) * dir > gap) {
                merged.appendAssumeCapacity(v);
                previous = v;
            }
        }
        if (i < base.len and (next - previous) * dir > same and (v_end - next) * dir > same) {
            merged.appendAssumeCapacity(next);
            previous = next;
        }
    }
    return merged.items;
}

fn revolveBSpline(ctx: *Context, surface: Entity, same_sense: bool, edges: []const []u32) Error!void {
    const rev = try trimmed.Revolution.read(ctx.file, ctx.alloc, ctx.work, surface);
    const axis = Axis{ .origin = rev.axis_origin, .normal = rev.axis_dir };
    const expected: f64 = if (same_sense) 1.0 else -1.0;
    const domain_span = rev.v_domain[1] - rev.v_domain[0];

    // 1-edge seamless dome/cap bounded by a single full circle closing at a pole.
    if (edges.len == 1) {
        const top = edges[0];
        const sweep = axis.rim(ctx, top) orelse return unsupported;
        if (@abs(@abs(sweep) - std.math.tau) > 1e-5) return unsupported;
        const box = ctx.corners(top);
        const diameter = vec.distance(box[0], box[1]);
        const tol = if (ctx.approximate) diameter * 0.002 else mapping.sourceTolerance(ctx.file, &box, diameter);
        for (top) |id| {
            const hit = try rev.locate(ctx.verts.items[id], null, tol);
            if (!(hit.distance <= tol)) return invalid;
        }
        const hit0 = try rev.locate(ctx.verts.items[top[0]], null, tol);
        const v_rim = hit0.uv[1];
        const base_u = hit0.uv[0];
        const pole_tol = @max(1e-7 * @max(1.0, rev.max_radius), tol);
        const s_u: f64 = if (sweep > 0) 1.0 else -1.0;
        var v_pole: ?f64 = null;
        for ([_]f64{ rev.v_domain[0], rev.v_domain[1] }) |end_v| {
            if (@abs(end_v - v_rim) <= 1e-9 * domain_span) continue;
            if (rev.profileRH(end_v).radius > pole_tol) continue;
            const s_v: f64 = if (end_v > v_rim) 1.0 else -1.0;
            if (s_u * s_v * expected > 0) {
                v_pole = end_v;
                break;
            }
        }
        const target_v = v_pole orelse return unsupported;
        var v_rows: std.ArrayListUnmanaged(f64) = .empty;
        try revSampleInterval(ctx, rev.curve, v_rim, target_v, &v_rows);
        if (ctx.quality) |q| if (v_rows.items.len + 1 > q.max_segments) return error.GeometryTooLarge;
        const rim_segments = top.len - 1;
        if (rim_segments < 3) return invalid;
        var remaining: usize = 65536 -| rim_segments;
        var prev: []const u32 = top;
        for (v_rows.items) |v| {
            const prof = rev.profileRH(v);
            if (!(prof.radius > pole_tol)) return unsupported;
            var nu = rim_segments;
            if (ctx.quality) |q| nu = @max(nu, try q.segments(prof.radius, @abs(sweep), 3));
            if (nu > remaining) return error.GeometryTooLarge;
            remaining -= nu;
            try ctx.work.spend(16 * nu);
            const row = try ctx.alloc.alloc(u32, nu + 1);
            for (0..nu) |i| {
                const u = base_u + sweep * fraction(i, nu);
                row[i] = @intCast(ctx.verts.items.len);
                try ctx.verts.append(ctx.alloc, rev.at(.{ u, v }).point);
            }
            row[nu] = row[0];
            try strip(ctx, prev, row);
            prev = row;
        }
        const pole_id: u32 = @intCast(ctx.verts.items.len);
        try ctx.verts.append(ctx.alloc, rev.at(.{ base_u, target_v }).point);
        try strip(ctx, prev, &.{pole_id});
        return;
    }

    var top: []u32 = undefined;
    var right: []u32 = undefined;
    var bottom: []u32 = undefined;
    var left: []u32 = undefined;
    var sweep: f64 = undefined;
    var end_sweep: f64 = undefined;
    var l: []RevSample = undefined;
    var r: []RevSample = undefined;
    var pole_tol: f64 = 1e-7 * @max(1.0, rev.max_radius);
    var min_rim_segments: usize = 2;

    if (edges.len == 2) {
        // Single-face two-pole spindle (or lune): two meridian edges meeting at
        // both poles on the revolution axis.
        right = edges[0];
        left = edges[1];
        std.mem.reverse(u32, left);
        if (right.len < 3 or left.len < 3) return unsupported;
        if (right[0] != left[0] or right[right.len - 1] != left[left.len - 1]) return unsupported;
        const a_split = axis.split(ctx.verts.items[right[0]]);
        const b_split = axis.split(ctx.verts.items[right[right.len - 1]]);
        if (a_split.radius > pole_tol or b_split.radius > pole_tol) return unsupported;
        top = right[0..1];
        bottom = right[right.len - 1 ..];
        l = try revSideParameters(ctx, rev, left, null);
        const v_span_2 = l[l.len - 1].v - l[0].v;
        if (!(@abs(v_span_2) > 1e-9 * domain_span)) return unsupported;
        const s_v_2: f64 = if (v_span_2 > 0) 1.0 else -1.0;
        const want_dir: f64 = s_v_2 * expected;
        if (std.mem.eql(u32, left, right)) {
            sweep = want_dir * std.math.tau;
            r = try ctx.alloc.alloc(RevSample, l.len);
            for (l, r) |src, *dst| dst.* = .{ .v = src.v, .u = src.u + sweep };
        } else {
            const r_raw = try revSideParameters(ctx, rev, right, null);
            var delta = @mod(r_raw[1].u - l[1].u, std.math.tau);
            if (want_dir < 0) delta = if (delta > 0) delta - std.math.tau else -std.math.tau;
            if (@abs(delta) <= 1e-6) return unsupported;
            sweep = delta;
            const shift = (l[1].u + sweep) - r_raw[1].u;
            for (r_raw) |*dst| dst.u += shift;
            r = r_raw;
        }
        end_sweep = sweep;
        min_rim_segments = 3;
    } else {
        top, right, bottom, left, sweep, end_sweep = try sides(ctx, axis, edges);
        const a_split = axis.split(ctx.verts.items[top[0]]);
        const b_split = axis.split(ctx.verts.items[bottom[0]]);
        pole_tol = 1e-7 * @max(1.0, a_split.radius, b_split.radius, rev.max_radius);
        if (bottom.len == 1 and b_split.radius > pole_tol) return unsupported;
        // Validate top and bottom rims against the surface.
        for ([_][]const u32{ top, bottom }) |rim_edge| {
            const box = ctx.corners(rim_edge);
            const diameter = vec.distance(box[0], box[1]);
            const tol = if (ctx.approximate) diameter * 0.002 else mapping.sourceTolerance(ctx.file, &box, diameter);
            var prev_uv: ?[2]f64 = null;
            for (rim_edge) |id| {
                const hit = try rev.locate(ctx.verts.items[id], prev_uv, tol);
                if (!(hit.distance <= tol)) return invalid;
                prev_uv = hit.uv;
            }
        }
        l = try revSideParameters(ctx, rev, left, null);
        r = try revSideParameters(ctx, rev, right, l[0].u + sweep);
    }

    const v_start = l[0].v;
    const v_end = l[l.len - 1].v;
    const v_span = v_end - v_start;
    if (!(@abs(v_span) > 1e-9 * domain_span and
        @abs(r[0].v - v_start) <= 1e-5 * domain_span and
        @abs(r[r.len - 1].v - v_end) <= 1e-5 * domain_span and
        @abs(r[0].u - (l[0].u + sweep)) <= 1e-5 and
        @abs(sweep) <= std.math.tau + 1e-7 and
        @abs(end_sweep) <= std.math.tau + 1e-7)) return unsupported;
    if (bottom.len > 1 and @abs((r[r.len - 1].u - l[l.len - 1].u) - end_sweep) > 1e-5) return unsupported;

    const s_u: f64 = if (sweep > 0) 1.0 else -1.0;
    const s_v: f64 = if (v_span > 0) 1.0 else -1.0;
    if (!(s_u * s_v * expected > 0)) return unsupported;

    // Verify longitude span stays strictly within (0, tau] at every side breakpoint.
    var min_span = @abs(sweep);
    var lc_check: usize = 0;
    var rc_check: usize = 0;
    for (l) |pt| {
        const span = revLongitude(r, pt.v, &rc_check) - pt.u;
        if (!(span * sweep > 0 and @abs(span) <= std.math.tau + 1e-7)) return unsupported;
        min_span = @min(min_span, @abs(span));
    }
    for (r) |pt| {
        const span = pt.u - revLongitude(l, pt.v, &lc_check);
        if (!(span * sweep > 0 and @abs(span) <= std.math.tau + 1e-7)) return unsupported;
        min_span = @min(min_span, @abs(span));
    }

    var base_v: std.ArrayListUnmanaged(f64) = .empty;
    try revSampleInterval(ctx, rev.curve, v_start, v_end, &base_v);
    const rim_segments = @max(min_rim_segments, @max(top.len, bottom.len) - 1);
    // Bound the angular width of a column using the narrowest sweep and
    // largest radius. This estimate must not consume a segment plan entry.
    var columns = rim_segments;
    if (ctx.quality) |quality| {
        var q = quality;
        q.plan = null;
        columns = @max(columns, q.segments(rev.max_radius, min_span, 2) catch q.max_segments);
    }
    const column = min_span / @as(f64, @floatFromInt(columns));
    const v_rows = try mergeMeridianRows(ctx.alloc, v_start, v_end, base_v.items, l, r, column);
    if (v_rows.len == 0) {
        if (left.len == 2 and right.len == 2 and top.len > 1) {
            return strip(ctx, top, bottom);
        }
        return unsupported;
    }

    const nv = v_rows.len + 1;
    if (ctx.quality) |q| if (nv > q.max_segments) return error.GeometryTooLarge;
    if (rim_segments < 2 or rim_segments > 65536 / nv) return error.GeometryTooLarge;
    var remaining: usize = 65536 - rim_segments;
    var prev: []const u32 = top;
    const near_left = try ctx.alloc.alloc(u32, v_rows.len);
    const near_right = try ctx.alloc.alloc(u32, v_rows.len);
    var lc: usize = 0;
    var rc: usize = 0;
    for (v_rows, 0..) |v, j| {
        const prof = rev.profileRH(v);
        if (!(prof.radius > pole_tol)) return unsupported;
        const from = revLongitude(l, v, &lc);
        const span = revLongitude(r, v, &rc) - from;
        if (!(span * sweep > 0 and @abs(span) <= std.math.tau + 1e-7)) return unsupported;
        var nu = rim_segments;
        if (ctx.quality) |q| nu = @max(nu, try q.segments(prof.radius, @abs(span), @intCast(min_rim_segments)));
        if (nu > remaining) return error.GeometryTooLarge;
        remaining -= nu;
        try ctx.work.spend(16 * nu);
        const row = try ctx.alloc.alloc(u32, nu - 1);
        for (1..nu) |i| {
            const u = from + span * fraction(i, nu);
            row[i - 1] = @intCast(ctx.verts.items.len);
            try ctx.verts.append(ctx.alloc, rev.at(.{ u, v }).point);
        }
        near_left[j] = row[0];
        near_right[j] = row[row.len - 1];
        try strip(ctx, prev, row);
        prev = row;
    }
    try strip(ctx, prev, bottom);
    const l_v = try ctx.alloc.alloc(f64, l.len);
    for (l, l_v) |pt, *dst| dst.* = pt.v;
    const r_v = try ctx.alloc.alloc(f64, r.len);
    for (r, r_v) |pt, *dst| dst.* = pt.v;
    try stripByV(ctx, right, r_v, near_right, v_rows, s_v);
    try stripByV(ctx, near_left, v_rows, left, l_v, s_v);
}

const Tube = struct {
    axis: Axis,
    /// Signed distance from the axis to the arc centre, along the face.
    major: f64,
    height: f64,
    minor: f64,

    const Side = struct { angle: f64, azimuth: f64 };
    fn parameters(self: Tube, ctx: *Context, edge: []const u32) Error![]Side {
        const samples = try ctx.alloc.alloc(Side, edge.len);
        const tolerance = ctx.roundTolerance(edge, self.minor);
        var previous = self.axis.split(ctx.verts.items[edge[0]]).radial;
        var azimuth: f64 = 0;
        for (edge, 0..) |id, i| {
            const p = self.axis.split(ctx.verts.items[id]);
            const x = p.radius - self.major;
            const y = p.height - self.height;
            const off = @abs(@sqrt(x * x + y * y) - self.minor);
            // This may also be a surface or a trim that has no reader here.
            if (!(off <= @max(tolerance, 0.02 * self.minor))) return unsupported;
            if (off > tolerance) return invalid;
            if (p.radius > @max(1e-7 * @max(1, self.minor), self.minor * 0.001)) {
                azimuth += self.axis.turn(previous, p.radial);
                previous = p.radial;
            } else if (i != edge.len - 1) return unsupported;
            var angle = std.math.atan2(y, x);
            if (i != 0) {
                const prior = samples[i - 1].angle;
                if (angle - prior > std.math.pi) angle -= std.math.tau;
                if (angle - prior < -std.math.pi) angle += std.math.tau;
                if ((angle - prior) * (prior - samples[0].angle) < 0) return unsupported;
            }
            samples[i] = .{ .angle = angle, .azimuth = azimuth };
        }
        return samples;
    }
    fn longitude(side: []const Side, t: f64, cursor: *usize) f64 {
        const theta = side[0].angle + (side[side.len - 1].angle - side[0].angle) * t;
        while (cursor.* + 1 < side.len - 1 and (side[cursor.* + 1].angle - theta) * (side[0].angle - theta) > 0) cursor.* += 1;
        const a = side[cursor.*];
        const b = side[cursor.* + 1];
        const u = if (a.angle == b.angle) 0 else (theta - a.angle) / (b.angle - a.angle);
        return a.azimuth + u * (b.azimuth - a.azimuth);
    }
    fn fill(self: Tube, ctx: *Context, edges: [4][]u32, sweep: f64, end_sweep: f64) Error!void {
        const top, const right, const bottom, const left = edges;
        const l = try self.parameters(ctx, left);
        const r = try self.parameters(ctx, right);
        const arc = l[l.len - 1].angle - l[0].angle;
        if (!(@abs(arc) > 1e-8 and @abs(arc) <= std.math.tau + 1e-7 and
            @abs(sweep) <= std.math.tau + 1e-7 and @abs(end_sweep) <= std.math.tau + 1e-7 and
            @abs(arc - (r[r.len - 1].angle - r[0].angle)) < 1e-5 and
            @abs(end_sweep - sweep - r[r.len - 1].azimuth + l[l.len - 1].azimuth) < 1e-5)) return unsupported;
        // Both side azimuths are piecewise linear in meridian angle, so the
        // exact extrema of the longitude span occur at the breakpoints of `l`
        // and `r`, not only at the generated grid rows.
        const r_arc = r[r.len - 1].angle - r[0].angle;
        var lc_check: usize = 0;
        var rc_check: usize = 0;
        for (l) |pt| {
            const t = std.math.clamp((pt.angle - l[0].angle) / arc, 0, 1);
            const span = sweep + longitude(r, t, &rc_check) - pt.azimuth;
            if (!(span * sweep > 0 and @abs(span) <= std.math.tau + 1e-7)) return unsupported;
        }
        for (r) |pt| {
            const t = std.math.clamp((pt.angle - r[0].angle) / r_arc, 0, 1);
            const span = sweep + pt.azimuth - longitude(l, t, &lc_check);
            if (!(span * sweep > 0 and @abs(span) <= std.math.tau + 1e-7)) return unsupported;
        }
        const x = vec.normalize(self.axis.split(ctx.verts.items[top[0]]).radial) orelse return invalid;
        const y = vec.cross(self.axis.normal, x);
        const rim_segments = @max(top.len, bottom.len) - 1;
        var nv = @max(left.len, right.len, 3) - 1;
        if (ctx.quality) |q| nv = @max(nv, try q.segments(self.minor, @abs(arc), 2));
        if (rim_segments < 2 or rim_segments > 65536 / nv) return error.GeometryTooLarge;
        var remaining: usize = 65536 - rim_segments;
        var prev: []const u32 = top;
        const near_left = try ctx.alloc.alloc(u32, nv - 1);
        const near_right = try ctx.alloc.alloc(u32, nv - 1);
        var lc: usize = 0;
        var rc: usize = 0;
        for (1..nv) |j| {
            const t = fraction(j, nv);
            const h = self.height + self.minor * @sin(l[0].angle + arc * t);
            const radius = self.major + self.minor * @cos(l[0].angle + arc * t);
            if (!(radius > 0)) return unsupported;
            const centre = vec.add(self.axis.origin, vec.scale(self.axis.normal, h));
            const from = longitude(l, t, &lc);
            const span = sweep + longitude(r, t, &rc) - from;
            if (!(span * sweep > 0 and @abs(span) <= std.math.tau + 1e-7)) return unsupported;
            // A sphere's equator or a torus's outer arc can be much
            // wider than either rim. Size each parallel independently
            // without changing any vertices shared with adjacent faces.
            var nu = rim_segments;
            if (ctx.quality) |q| nu = @max(nu, try q.segments(radius, @abs(span), 2));
            if (nu > remaining) return error.GeometryTooLarge;
            remaining -= nu;
            try ctx.work.spend(16 * nu);
            const row = try ctx.alloc.alloc(u32, nu - 1);
            for (1..nu) |i| {
                const angle = from + span * fraction(i, nu);
                const delta = vec.add(vec.scale(x, @cos(angle)), vec.scale(y, @sin(angle)));
                row[i - 1] = @intCast(ctx.verts.items.len);
                try ctx.verts.append(ctx.alloc, vec.add(centre, vec.scale(delta, radius)));
            }
            near_left[j - 1] = row[0];
            near_right[j - 1] = row[row.len - 1];
            try strip(ctx, prev, row);
            prev = row;
        }
        try strip(ctx, prev, bottom);
        try strip(ctx, right, near_right);
        try strip(ctx, near_left, left);
    }
};

// An interior control point can lie outside the tolerance ball even
// when the entire curve stays inside it. Tighten the convex hull bound
// with a bounded number of subdivisions before rejecting the patch.
fn withinTolerance(diff: Cubic, tol: f64, depth: usize) bool {
    if (!(vec.length(diff[0]) <= tol and vec.length(diff[3]) <= tol)) return false;
    if (vec.length(diff[1]) <= tol and vec.length(diff[2]) <= tol) return true;
    if (depth == 0) return false;
    for (bisect(diff)) |part| if (!withinTolerance(part, tol, depth - 1)) return false;
    return true;
}

fn ruled(ctx: *Context, surface: Entity, edges: [4][]u32) Error!void {
    // A clamped two-column net is linear along each ruling. For unit
    // weights the opposite cubic rails share a common U parameter.
    if (try number(surface, 0) != 3 or try number(surface, 1) != 1 or
        !std.ascii.eqlIgnoreCase(surface.enumAt(3) orelse return invalid, ".RULED_SURF.")) return unsupported;
    if (edges[1].len != 2 or edges[3].len != 2) return unsupported;
    const rows = surface.listAt(2) orelse return invalid;
    const weights = surface.listAt(12) orelse return invalid;
    const k = try knots(ctx, surface, rows.len, 7, 9);
    const vm = surface.listAt(8) orelse return invalid;
    const vk = surface.listAt(10) orelse return invalid;
    if (weights.len != rows.len or vm.len != 2 or vk.len != 2) return invalid;
    for (vm) |m| if (m.value != .integer or m.value.integer != 2) return invalid;
    const v0 = vk[0].value.asReal() orelse return invalid;
    const v1 = vk[1].value.asReal() orelse return invalid;
    if (!(v1 > v0 and std.math.isFinite(v1 - v0))) return invalid;

    std.mem.reverse(u32, edges[2]);
    // Restrict a single strip to parallel rails related by positive
    // scale and translation. A twisted ruled surface needs interior rows.
    const first = try ctx.alloc.alloc(V, rows.len);
    const second = try ctx.alloc.alloc(V, rows.len);
    for ([_][]u32{ edges[0], edges[2] }, [_][]V{ first, second }, 0..) |edge, cp, column| {
        for (rows, weights, cp) |row, weight, *point| {
            const pair = row.value.asList() orelse return invalid;
            const w = weight.value.asList() orelse return invalid;
            if (pair.len != 2 or w.len != 2) return invalid;
            if ((w[column].value.asReal() orelse return invalid) != 1) return unsupported;
            point.* = mapping.strictCurvePoint(ctx.file, pair[column].value) catch return invalid;
        }
        // Only zip full-length rails with trims matching the surface
        // parameterization. Reject partial or mismatched bounds.
        const diameter = vec.distance(cp[0], cp[cp.len - 1]);
        const tol = if (ctx.quality) |q| q.chord_error orelse return invalid else diameter * (1 - @cos(std.math.pi / 32.0));
        if (!(tol > 0 and std.math.isFinite(tol))) return invalid;
        // The chords may bow that far, but the samples lie on the surface.
        const box = ctx.corners(edge);
        const source = mapping.sourceTolerance(ctx.file, &box, vec.distance(box[0], box[1]));
        var span: usize = 3;
        var start_u = k[3];
        for (edge[1..], 1..) |id, j| {
            const end_u = if (j == edge.len - 1) k[cp.len] else k[3] + fraction(j, edge.len - 1) * (k[cp.len] - k[3]);
            if (!(end_u > start_u and end_u <= k[cp.len])) return invalid;
            const a = ctx.verts.items[edge[j - 1]];
            const b = ctx.verts.items[id];
            // On each knot interval the difference between the rail and
            // this linear segment is itself a cubic. Bound its whole hull,
            // so a large excursion between two trim samples cannot pass.
            var lo = start_u;
            while (lo < end_u) {
                while (span + 1 < cp.len and lo >= k[span + 1]) span += 1;
                const hi = @min(k[span + 1], end_u);
                const net = bezier(cp, k, span, lo, hi);
                const from = (lo - start_u) / (end_u - start_u);
                const delta = (hi - lo) / (end_u - start_u);
                var diff: Cubic = undefined;
                for (net, 0..) |p, i| {
                    const target = lerp(a, b, from + fraction(i, 3) * delta);
                    diff[i] = vec.sub(p, target);
                }
                if (!withinTolerance(diff, tol, 4)) return unsupported;
                if ((lo == start_u and !(vec.length(diff[0]) <= source)) or
                    (hi == end_u and !(vec.length(diff[3]) <= source))) return unsupported;
                lo = hi;
            }
            start_u = end_u;
        }
    }
    const width = vec.distance(second[0], second[second.len - 1]);
    const scale = width / vec.distance(first[0], first[first.len - 1]);
    for (first, second) |a, b| {
        const delta = vec.scale(vec.sub(a, first[0]), scale);
        if (!(vec.distance(delta, vec.sub(b, second[0])) <= width * 1e-7)) return unsupported;
    }
    return strip(ctx, edges[0], edges[2]);
}

const document = @import("../testing/step_fixture.zig").document;
const parseBytes = @import("../parser/parser.zig").parseBytes;

test "advanced curved cubic samples reverse, retain interior knots and respect budgets" {
    const source = document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((0.,1.,0.));",
        "#3=IFCCARTESIANPOINT((1.,1.,0.));",
        "#4=IFCCARTESIANPOINT((1.,0.,0.));",
        "#5=IFCBSPLINECURVEWITHKNOTS(3,(#1,#2,#3,#4),.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.);",
        "#6=IFCBSPLINECURVEWITHKNOTS(3,(#1,#2,#3,#4),.UNSPECIFIED.,.F.,.F.,(4,4),(1.,1.),.UNSPECIFIED.);",
        "#7=IFCCARTESIANPOINT((2.,0.,0.));",
        "#8=IFCBSPLINECURVEWITHKNOTS(3,(#1,#2,#3,#4,#7),.UNSPECIFIED.,.F.,.F.,(4,1,4),(0.,0.5,1.),.UNSPECIFIED.);",
        "#10=IFCBSPLINECURVEWITHKNOTS(1,(#1,#2,#3,#4,#7),.UNSPECIFIED.,.F.,.F.,(2,1,1,1,2),(0.,1.,2.,3.,4.),.UNSPECIFIED.);",
        // Without clamped ends the curve starts and ends between its controls.
        "#9=IFCBSPLINECURVEWITHKNOTS(3,(#1,#2,#3,#4),.UNSPECIFIED.,.F.,.F.,(1,1,1,1,1,1,1,1),(0.,1.,2.,3.,4.,5.,6.,7.),.UNSPECIFIED.);",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var file = try parseBytes(alloc, source, "cubic.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = alloc, .file = &file, .work = &work, .quality = null };
    const a = V{ 0, 0, 0 };
    const b = V{ 1, 0, 0 };
    const curve = file.byId(5).?;
    try sample(&ctx, curve, .init(a), .init(b), true);
    const n = ctx.verts.items.len;
    try std.testing.expect(n > 1);
    try std.testing.expectEqual(V{ 0.5, 0.75, 0 }, ctx.verts.items[n / 2]);
    try sample(&ctx, curve, .init(b), .init(a), false);
    try std.testing.expectEqual(2 * n, ctx.verts.items.len);
    for (ctx.verts.items[0..n], 0..) |p, i| try std.testing.expectEqual(p, ctx.verts.items[2 * n - 1 - i]);
    try std.testing.expectError(invalid, sample(&ctx, curve, .init(b), .init(a), true));
    try std.testing.expectError(invalid, sample(&ctx, file.byId(6).?, .init(a), .init(b), true));
    ctx.quality = .{ .chord_error = 0.001, .max_angle = 0.1, .max_segments = 3 };
    try std.testing.expectError(error.GeometryTooLarge, sample(&ctx, curve, .init(a), .init(b), true));
    try std.testing.expectEqual(2 * n, ctx.verts.items.len);
    // Four straight spans of one degree are four segments.
    const zigzag = file.byId(10).?;
    try std.testing.expectError(error.GeometryTooLarge, sample(&ctx, zigzag, .init(a), .init(.{ 2, 0, 0 }), true));
    try std.testing.expectEqual(2 * n, ctx.verts.items.len);
    ctx.quality.?.max_segments = 4;
    try sample(&ctx, zigzag, .init(a), .init(.{ 2, 0, 0 }), true);
    try std.testing.expectEqual(2 * n + 3, ctx.verts.items.len);
    ctx.verts.shrinkRetainingCapacity(2 * n);
    ctx.quality = null;
    const sixth = 1.0 / 6.0;
    try sample(&ctx, file.byId(9).?, .init(.{ sixth, 1 - sixth, 0 }), .init(.{ 1 - sixth, 1 - sixth, 0 }), true);
    ctx.verts.shrinkRetainingCapacity(2 * n);
    try sample(&ctx, file.byId(8).?, .init(a), .init(.{ 2, 0, 0 }), true);
    for (ctx.verts.items[2 * n ..]) |p| {
        if (std.meta.eql(p, V{ 0.75, 0.75, 0 })) return;
    }
    return error.MissingKnot;
}

test "advanced curved revolution preserves a single pole and the directed boundary" {
    const source = document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCDIRECTION((0.,1.,0.));",
        "#3=IFCDIRECTION((1.,0.,0.));",
        "#4=IFCAXIS2PLACEMENT2D(#10,$);",
        "#5=IFCCIRCLE(#4,1.);",
        "#6=IFCTRIMMEDCURVE(#5,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(1.5707963267948966)),.T.,.PARAMETER.);",
        "#7=IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#6);",
        "#8=IFCAXIS1PLACEMENT(#1,#2);",
        "#9=IFCSURFACEOFREVOLUTION(#7,#11,#8);",
        "#10=IFCCARTESIANPOINT((0.,0.));",
        "#11=IFCAXIS2PLACEMENT3D(#1,#12,#3);",
        "#12=IFCDIRECTION((0.,-1.,0.));",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var file = try parseBytes(alloc, source, "dome.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = alloc, .file = &file, .work = &work, .quality = null };
    const d = @sqrt(0.5);
    try ctx.verts.appendSlice(alloc, &.{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ -1, 0, 0 }, .{ -d, 0, d }, .{ 0, 0, 1 }, .{ d, 0, d } });
    const ring = [_]u32{ 0, 1, 2, 3, 4, 5 };
    try append(&ctx, file.byId(9).?, true, &.{&ring}, &.{ 2, 2, 2 });
    try std.testing.expectEqual(7, ctx.verts.items.len);
    try std.testing.expectEqual(6, ctx.tris.items.len);
    try std.testing.expect(vec.distance(.{ 0, d, d }, ctx.verts.items[6]) < 1e-12);
    for (ring, 0..) |id, i| {
        const next = ring[(i + 1) % ring.len];
        var count: usize = 0;
        for (ctx.tris.items) |tri| {
            for (tri, 0..) |v, j| {
                if (v == id and tri[(j + 1) % 3] == next) count += 1;
            }
        }
        try std.testing.expectEqual(1, count);
    }
}

test "advanced curved ruled patch rejects an excursion hidden between matching endpoints" {
    const source = document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((1.,0.,0.));",
        "#3=IFCCARTESIANPOINT((2.,0.,0.));",
        "#4=IFCCARTESIANPOINT((3.,0.,0.));",
        "#5=IFCCARTESIANPOINT((0.,1.,0.));",
        "#6=IFCCARTESIANPOINT((1.,1.,0.));",
        "#7=IFCCARTESIANPOINT((2.,1.,0.));",
        "#8=IFCCARTESIANPOINT((3.,1.,0.));",
        "#9=IFCCARTESIANPOINT((1.,1.,2.));",
        "#10=IFCRATIONALBSPLINESURFACEWITHKNOTS(3,1,((#1,#5),(#2,#6),(#3,#7),(#4,#8)),.RULED_SURF.,.F.,.F.,.U.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.,((1.,1.),(1.,1.),(1.,1.),(1.,1.)));",
        "#11=IFCRATIONALBSPLINESURFACEWITHKNOTS(3,1,((#1,#5),(#2,#9),(#3,#7),(#4,#8)),.RULED_SURF.,.F.,.F.,.U.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.,((1.,1.),(1.,1.),(1.,1.),(1.,1.)));",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var file = try parseBytes(alloc, source, "ruled.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = alloc, .file = &file, .work = &work, .quality = null };
    try ctx.verts.appendSlice(alloc, &.{ .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 3, 1, 0 }, .{ 0, 1, 0 } });
    const ring = [_]u32{ 0, 1, 2, 3 };
    const sizes = [_]usize{ 1, 1, 1, 1 };
    try append(&ctx, file.byId(10).?, true, &.{&ring}, &sizes);
    try std.testing.expectError(unsupported, append(&ctx, file.byId(11).?, true, &.{&ring}, &sizes));
    try std.testing.expectEqual(2, ctx.tris.items.len);
}

test "advanced curved interior parallels respect sagitta and segment limits beyond small rims" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var file = try parseBytes(alloc, document("IFC4", &.{"#1=IFCCARTESIANPOINT((0.,0.,0.));"}), "sphere.ifc");
    defer file.deinit();
    const q = @import("curve_quality.zig").Resolved{ .chord_error = 0.001, .max_angle = 0.1, .max_segments = 4096 };
    var work: Work = .{};
    var ctx = Context{ .alloc = alloc, .file = &file, .work = &work, .quality = q };
    const sphere = Tube{
        .axis = .{ .origin = .{ 0, 0, 0 }, .normal = .{ 0, 0, 1 } },
        .major = 0,
        .minor = 10,
        .height = 0,
    };
    const sweep = std.math.pi;
    const latitude = 1.5;
    // Round up to an even number of rows so one lies on the equator.
    const nv = (try q.segments(10, 2 * latitude, 2) + 1) & ~@as(usize, 1);
    const nu = try q.segments(10 * @cos(latitude), sweep, 2);
    var edges: [4][]u32 = undefined;
    for (&edges, 0..) |*edge, k| {
        const rim = k % 2 == 0;
        const count = if (rim) nu else nv;
        edge.* = try alloc.alloc(u32, count + 1);
        for (edge.*, 0..) |*id, j| {
            const t = fraction(j, count);
            if (!rim and (j == 0 or j == count)) continue;
            const phi = if (!rim) latitude * (1 - 2 * t) else if (k == 0) @as(f64, latitude) else -latitude;
            const theta = if (rim) sweep * t else if (k == 1) @as(f64, sweep) else 0;
            id.* = @intCast(ctx.verts.items.len);
            try ctx.verts.append(alloc, .{ 10 * @cos(phi) * @cos(theta), 10 * @cos(phi) * @sin(theta), 10 * @sin(phi) });
        }
    }
    edges[1][0] = edges[0][nu];
    edges[1][nv] = edges[2][nu];
    edges[3][0] = edges[0][0];
    edges[3][nv] = edges[2][0];
    const boundary = try alloc.dupe(V, ctx.verts.items);
    try sphere.fill(&ctx, edges, sweep, sweep);
    try std.testing.expectEqualSlices(V, boundary, ctx.verts.items[0..boundary.len]);
    var equator_edges: usize = 0;
    for (ctx.tris.items) |tri| {
        for (tri, 0..) |id, j| {
            const a = ctx.verts.items[id];
            const b = ctx.verts.items[tri[(j + 1) % 3]];
            if (@abs(a[2]) > 1e-10 or @abs(b[2]) > 1e-10) continue;
            try std.testing.expect(10 - vec.length(lerp(a, b, 0.5)) <= q.chord_error.?);
            equator_edges += 1;
        }
    }
    const required = try q.segments(10, sweep, 2);
    try std.testing.expect(required > nu);
    try std.testing.expectEqual(2 * required, equator_edges);
    ctx.quality.?.max_segments = @intCast(required - 1);
    try std.testing.expectError(error.GeometryTooLarge, sphere.fill(&ctx, edges, sweep, sweep));
}

test "advanced curved spline hull refinement preserves the tolerance" {
    // A cubic with these interior control values peaks at 0.9375.
    const diff = Cubic{ .{ 0, 0, 0 }, .{ 1.25, 0, 0 }, .{ 1.25, 0, 0 }, .{ 0, 0, 0 } };
    try std.testing.expect(withinTolerance(diff, 1, 4));
    try std.testing.expect(!withinTolerance(diff, 0.93, 4));
}

test "advanced curved splines skip zero-length cubic and general spans without duplicate vertices (#285)" {
    const source = document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((0.333333333,0.,1.));",
        "#3=IFCCARTESIANPOINT((0.666666667,0.,1.));",
        "#4=IFCCARTESIANPOINT((1.,0.,1.));",
        "#5=IFCCARTESIANPOINT((0.5,0.,1.));",
        // Leading and trailing zero-length cubic spans.
        "#10=IFCBSPLINECURVEWITHKNOTS(3,(#1,#1,#1,#1,#2,#3,#4,#4,#4,#4),.UNSPECIFIED.,.F.,.F.,(4,3,3,4),(0.,1.,2.,3.),.UNSPECIFIED.);",
        // Middle zero-length cubic span.
        "#11=IFCBSPLINECURVEWITHKNOTS(3,(#1,#2,#5,#5,#5,#5,#5,#3,#4,#4),.UNSPECIFIED.,.F.,.F.,(4,3,3,4),(0.,1.,2.,3.),.UNSPECIFIED.);",
        // Degree-2 spline with leading and trailing zero-length spans (general path).
        "#12=IFCBSPLINECURVEWITHKNOTS(2,(#1,#1,#1,#5,#4,#4,#4),.UNSPECIFIED.,.F.,.F.,(3,2,2,3),(0.,1.,2.,3.),.UNSPECIFIED.);",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var file = try parseBytes(alloc, source, "zero-span.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = alloc, .file = &file, .work = &work, .quality = .{ .chord_error = 0.0005, .max_angle = 0.35, .max_segments = 4096 } };
    const a = V{ 0, 0, 1 };
    const b = V{ 1, 0, 1 };
    try sample(&ctx, file.byId(10).?, .init(a), .init(b), true);
    try std.testing.expectEqual(@as(usize, 0), ctx.verts.items.len);
    try sample(&ctx, file.byId(10).?, .init(b), .init(a), false);
    try std.testing.expectEqual(@as(usize, 0), ctx.verts.items.len);
    try sample(&ctx, file.byId(11).?, .init(a), .init(b), true);
    try std.testing.expectEqual(@as(usize, 1), ctx.verts.items.len);
    try std.testing.expectEqual(V{ 0.5, 0, 1 }, ctx.verts.items[0]);
    ctx.verts.clearRetainingCapacity();
    try sample(&ctx, file.byId(12).?, .init(a), .init(b), true);
    // Degree-2 general curve divides its single active span into degree=2 parts (1 midpoint),
    // skipping both collapsed end spans with no duplicate endpoints.
    try std.testing.expectEqual(@as(usize, 1), ctx.verts.items.len);
    try std.testing.expectEqual(V{ 0.5, 0, 1 }, ctx.verts.items[0]);
}

test "rational cubic and quadratic splines with collapsed spans handle stationary endpoints and reject wholly collapsed curves" {
    const source = document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((1.,0.,1.));",
        // Rational cubic (A,A,A,A,B) with unit weights, knots (0,1,2) mults (4,1,4).
        "#10=IFCRATIONALBSPLINECURVEWITHKNOTS(3,(#1,#1,#1,#1,#2),.UNSPECIFIED.,.F.,.F.,(4,1,4),(0.,1.,2.),.UNSPECIFIED.,(1.,1.,1.,1.,1.));",
        // Quadratic (A,A,A,B) with knots (0,1,2) mults (3,1,3).
        "#11=IFCBSPLINECURVEWITHKNOTS(2,(#1,#1,#1,#2),.UNSPECIFIED.,.F.,.F.,(3,1,3),(0.,1.,2.),.UNSPECIFIED.);",
        // Trailing collapsed spans: stationary end tangents.
        "#12=IFCRATIONALBSPLINECURVEWITHKNOTS(3,(#1,#2,#2,#2,#2),.UNSPECIFIED.,.F.,.F.,(4,1,4),(0.,1.,2.),.UNSPECIFIED.,(1.,1.,1.,1.,1.));",
        "#13=IFCBSPLINECURVEWITHKNOTS(2,(#1,#2,#2,#2),.UNSPECIFIED.,.F.,.F.,(3,1,3),(0.,1.,2.),.UNSPECIFIED.);",
        // Entirely collapsed cubic and rational cubic curves.
        "#14=IFCBSPLINECURVEWITHKNOTS(3,(#1,#1,#1,#1),.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.);",
        "#15=IFCRATIONALBSPLINECURVEWITHKNOTS(3,(#1,#1,#1,#1),.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.,(1.,1.,1.,1.));",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var file = try parseBytes(alloc, source, "stationary-and-collapsed.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = alloc, .file = &file, .work = &work, .quality = .{ .chord_error = 0.0005, .max_angle = 0.35, .max_segments = 4096 } };
    const a = V{ 0, 0, 1 };
    const b = V{ 1, 0, 1 };
    for ([_]u64{ 10, 11, 12, 13 }) |id| {
        for ([_]bool{ true, false }) |forward| {
            ctx.verts.clearRetainingCapacity();
            try sample(&ctx, file.byId(id).?, .init(if (forward) a else b), .init(if (forward) b else a), forward);
            try std.testing.expect(ctx.verts.items.len > 0);
            for (ctx.verts.items) |p| {
                try std.testing.expect(p[0] > 0 and p[0] < 1);
                try std.testing.expectApproxEqAbs(@as(f64, 0), p[1], 1e-12);
                try std.testing.expectApproxEqAbs(@as(f64, 1), p[2], 1e-12);
            }
        }
    }
    for ([_]u64{ 14, 15 }) |id| {
        ctx.verts.clearRetainingCapacity();
        try std.testing.expectError(error.MalformedGeometry, sample(&ctx, file.byId(id).?, .init(a), .init(a), true));
    }
}

test "high-degree stationary endpoints and far-coordinate rational splines sample cleanly" {
    const source = document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((1.,0.,1.));",
        "#3=IFCCARTESIANPOINT((1.E8,0.,0.));",
        "#4=IFCCARTESIANPOINT((1.E8,1.,0.));",
        // Degree-9 leading and trailing stationary endpoints: mults (10,1,10), knots (0,1,2).
        "#10=IFCBSPLINECURVEWITHKNOTS(9,(#1,#1,#1,#1,#1,#1,#1,#1,#1,#1,#2),.UNSPECIFIED.,.F.,.F.,(10,1,10),(0.,1.,2.),.UNSPECIFIED.);",
        "#11=IFCBSPLINECURVEWITHKNOTS(9,(#1,#2,#2,#2,#2,#2,#2,#2,#2,#2,#2),.UNSPECIFIED.,.F.,.F.,(10,1,10),(0.,1.,2.),.UNSPECIFIED.);",
        // Degree-15 leading and trailing stationary endpoints: mults (16,1,16), knots (0,1,2).
        "#12=IFCBSPLINECURVEWITHKNOTS(15,(#1,#1,#1,#1,#1,#1,#1,#1,#1,#1,#1,#1,#1,#1,#1,#1,#2),.UNSPECIFIED.,.F.,.F.,(16,1,16),(0.,1.,2.),.UNSPECIFIED.);",
        "#13=IFCBSPLINECURVEWITHKNOTS(15,(#1,#2,#2,#2,#2,#2,#2,#2,#2,#2,#2,#2,#2,#2,#2,#2,#2),.UNSPECIFIED.,.F.,.F.,(16,1,16),(0.,1.,2.),.UNSPECIFIED.);",
        // Rational cubic (A,A,A,A,B) and (A,B,B,B,B) with unit weights at x = 1e8.
        "#14=IFCRATIONALBSPLINECURVEWITHKNOTS(3,(#3,#3,#3,#3,#4),.UNSPECIFIED.,.F.,.F.,(4,1,4),(0.,1.,2.),.UNSPECIFIED.,(1.,1.,1.,1.,1.));",
        "#15=IFCRATIONALBSPLINECURVEWITHKNOTS(3,(#3,#4,#4,#4,#4),.UNSPECIFIED.,.F.,.F.,(4,1,4),(0.,1.,2.),.UNSPECIFIED.,(1.,1.,1.,1.,1.));",
        // Rational degree-9 leading with unequal weights at x = 1e8.
        "#16=IFCRATIONALBSPLINECURVEWITHKNOTS(9,(#3,#3,#3,#3,#3,#3,#3,#3,#3,#3,#4),.UNSPECIFIED.,.F.,.F.,(10,1,10),(0.,1.,2.),.UNSPECIFIED.,(0.5,1.2,0.8,2.1,0.3,1.7,0.9,1.1,0.6,1.4,2.5));",
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var file = try parseBytes(alloc, source, "high-degree-and-far.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = alloc, .file = &file, .work = &work, .quality = .{ .chord_error = 0.0005, .max_angle = 0.35, .max_segments = 4096 } };
    const a = V{ 0, 0, 1 };
    const b = V{ 1, 0, 1 };
    for ([_]u64{ 10, 11, 12, 13 }) |id| {
        for ([_]bool{ true, false }) |forward| {
            ctx.verts.clearRetainingCapacity();
            try sample(&ctx, file.byId(id).?, .init(if (forward) a else b), .init(if (forward) b else a), forward);
            try std.testing.expect(ctx.verts.items.len > 0);
            for (ctx.verts.items) |p| {
                try std.testing.expect(p[0] >= 0 and p[0] <= 1);
                try std.testing.expectApproxEqAbs(@as(f64, 0), p[1], 1e-12);
                try std.testing.expectApproxEqAbs(@as(f64, 1), p[2], 1e-12);
            }
        }
    }
    const fa = V{ 1e8, 0, 0 };
    const fb = V{ 1e8, 1, 0 };
    for ([_]u64{ 14, 15, 16 }) |id| {
        for ([_]bool{ true, false }) |forward| {
            ctx.verts.clearRetainingCapacity();
            try sample(&ctx, file.byId(id).?, .init(if (forward) fa else fb), .init(if (forward) fb else fa), forward);
            try std.testing.expect(ctx.verts.items.len > 0);
            for (ctx.verts.items) |p| {
                try std.testing.expectApproxEqAbs(@as(f64, 1e8), p[0], 1e-9);
                try std.testing.expect(p[1] >= 0 and p[1] <= 1);
                try std.testing.expectApproxEqAbs(@as(f64, 0), p[2], 1e-12);
            }
        }
    }
}

test "revolution merges nearly coincident side rows but keeps required profile knots in either direction" {
    const samples = [_]RevSample{
        .{ .v = 0, .u = 0 }, .{ .v = 0.25, .u = 0 }, .{ .v = 0.500001, .u = 0 }, .{ .v = 1, .u = 0 },
    };
    const other = [_]RevSample{
        .{ .v = 0, .u = 1 }, .{ .v = 0.250001, .u = 1 }, .{ .v = 0.499999, .u = 1 }, .{ .v = 0.8, .u = 1 }, .{ .v = 1, .u = 1 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A projected rim may land a few ulps on the other side of a knot.
    var base = [_]f64{ 1e-12, 0.5, 0.500002, 1 - 1e-12 };
    const rows = try mergeMeridianRows(a, 0, 1, &base, &samples, &other, 0.1);
    try std.testing.expectEqualSlices(f64, &.{ 0.25, 0.5, 0.500002, 0.8 }, rows);
    var l = samples;
    var r = other;
    std.mem.reverse(RevSample, &l);
    std.mem.reverse(RevSample, &r);
    std.mem.reverse(f64, &base);
    const back = try mergeMeridianRows(a, 1, 0, &base, &l, &r, 0.1);
    try std.testing.expectEqualSlices(f64, &.{ 0.8, 0.500002, 0.5, 0.250001 }, back);
}

test "revolution row spacing follows the finer local sampling on either seam" {
    // Scaled to a 10 mm profile, the first seam pair is 0.2 micrometres
    // apart. The second pair straddles an adaptive profile sample.
    const left = [_]RevSample{
        .{ .v = 0, .u = 0 }, .{ .v = 0.25, .u = 0 }, .{ .v = 0.4998, .u = 0 }, .{ .v = 1, .u = 0 },
    };
    const right = [_]RevSample{
        .{ .v = 0, .u = 1 },   .{ .v = 0.25002, .u = 1 }, .{ .v = 0.5002, .u = 1 },
        .{ .v = 0.8, .u = 1 }, .{ .v = 0.81, .u = 1 },    .{ .v = 1, .u = 1 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try mergeMeridianRows(arena.allocator(), 0, 1, &.{0.5}, &left, &right, 0.025);
    try std.testing.expectEqualSlices(f64, &.{ 0.25, 0.5, 0.8 }, rows);
    // A turn across several angular columns needs its own parallel.
    var wavy = right;
    wavy[4].u -= 0.08;
    const kept = try mergeMeridianRows(arena.allocator(), 0, 1, &.{0.5}, &left, &wavy, 0.025);
    try std.testing.expectEqualSlices(f64, &.{ 0.25, 0.5, 0.8, 0.81 }, kept);

    const seam = [_]RevSample{ .{ .v = 0, .u = 0 }, .{ .v = 0.1, .u = 0 }, .{ .v = 1, .u = 0 } };
    const rim = try mergeMeridianRows(arena.allocator(), 0, 1, &.{1e-12}, &seam, &seam, 0.025);
    try std.testing.expectEqualSlices(f64, &.{0.1}, rim);
}
