//! Horizontal sections follow station distance along the alignment. Section
//! coordinates are lateral and vertical in its moving frame, not world XY.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const mapping = @import("mapping.zig");
const axis = @import("linear_axis.zig");
const tax = @import("taxonomy.zig");
const vec = @import("vec.zig");
const curves = @import("../analytic/curves.zig");
const units = @import("../units.zig");
const mesh = @import("pure_mesh.zig");
const wall_check = @import("wall_check.zig");
const Quality = @import("curve_quality.zig").Resolved;
const A = std.mem.Allocator;
const P = vec.Vec2;
const V = vec.Vec3;
const Frame = mapping.Mat4;
const max_vertices = 65536;

// A symmetric S-bend can put both endpoints and the midpoint on the
// same chord. Split at segment joins and at internal curvature reversals.
fn breakpoints(file: *const parser.IfcFile, a: A, curve: Entity) ![]const f64 {
    if (curve.isType("IFCPOLYLINE")) return &.{};
    const graded = curve.isType("IFCGRADIENTCURVE");
    const plan = if (graded) file.refAt(curve, 2) orelse return error.MalformedGeometry else curve;
    if (!plan.isType("IFCCOMPOSITECURVE")) return error.UnsupportedEntity;
    const horizontal = plan.listAt(0) orelse return error.MalformedGeometry;
    const vertical = if (graded) curve.listAt(0) orelse return error.MalformedGeometry else &.{};
    if (horizontal.len > 4096 or vertical.len > 4096) return error.UnsupportedEntity;
    var boundaries: std.ArrayListUnmanaged(f64) = .empty;
    try boundaries.ensureTotalCapacity(a, 2 * horizontal.len + vertical.len);
    var station: f64 = 0;
    for (horizontal, 0..) |ref, i| {
        const segment = file.byId(ref.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        if (!segment.isType("IFCCURVESEGMENT")) return error.UnsupportedEntity;
        if (i != 0) boundaries.appendAssumeCapacity(station);
        const span = axis.length(segment, 3) orelse return error.UnsupportedEntity;
        const parent = file.refAt(segment, 4) orelse return error.MalformedGeometry;
        if (parent.isType("IFCCLOTHOID")) {
            // Curvature changes sign at parameter zero, including when the
            // segment runs backwards from a positive start parameter.
            const start = axis.length(segment, 2) orelse return error.UnsupportedEntity;
            const offset = if (span < 0) start else -start;
            if (offset > 0 and offset < @abs(span)) boundaries.appendAssumeCapacity(station + offset);
        }
        station += @abs(span);
    }
    for (vertical, 0..) |ref, i| {
        if (i == 0) continue;
        const segment = file.byId(ref.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        if (!segment.isType("IFCCURVESEGMENT")) return error.UnsupportedEntity;
        const placement = mapping.strictAxisPlacementTransform(file, segment.refIdAt(1) orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        boundaries.appendAssumeCapacity(placement.m[3]);
    }
    std.mem.sort(f64, boundaries.items, {}, std.sort.asc(f64));
    return boundaries.items;
}

/// All rings of one section, one after the other in `points`.
const Section = struct {
    station: f64,
    points: []P,

    fn init(file: *const parser.IfcFile, a: A, curve: Entity, position: Entity, rings: []const []P) !Section {
        if (!position.isType("IFCAXIS2PLACEMENTLINEAR")) return error.MalformedGeometry;
        // Explicit section axes and offsets need a different interpolation.
        for (1..3) |i| if ((position.valueAt(i) orelse return error.MalformedGeometry) != .omitted) return error.UnsupportedEntity;
        const expr = file.refAt(position, 0) orelse return error.MalformedGeometry;
        if (!expr.isType("IFCPOINTBYDISTANCEEXPRESSION") or expr.refIdAt(4) != curve.id) return error.UnsupportedEntity;
        for (1..4) |i| if ((expr.valueAt(i) orelse return error.MalformedGeometry) != .omitted) return error.UnsupportedEntity;
        const station = axis.length(expr, 0) orelse return error.UnsupportedEntity;

        for (rings, 0..) |ring, k| {
            for (ring) |p| if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return error.MalformedGeometry;
            _ = mesh.requireSimpleLoop(ring) catch |err| return if (err == error.MeshTooLarge) error.UnsupportedEntity else err;
            var area: f64 = 0;
            for (ring, 0..) |p, i| {
                const q = ring[(i + 1) % ring.len];
                area += (p[0] - ring[0][0]) * (q[1] - ring[0][1]) - (q[0] - ring[0][0]) * (p[1] - ring[0][1]);
            }
            if (area == 0 or !std.math.isFinite(area)) return error.MalformedGeometry;
            // Voids run clockwise, so their sides face into them.
            if ((area < 0) == (k == 0)) std.mem.reverse(P, ring);
        }
        const points = try std.mem.concat(a, P, rings);
        if (rings.len > 1) {
            // Every section needs its voids inside its outline.
            const flat = try a.alloc(V, points.len);
            for (flat, points) |*v, p| v.* = .{ p[0], p[1], 0 };
            _ = try triangulate(a, flat, rings, .{ 0, 0, 1 });
        }
        return .{ .station = station, .points = points };
    }
};

/// Cap triangles over concatenated rings, which may have been bridged.
fn triangulate(a: A, points: []V, rings: []const []P, normal: V) ![][3]u32 {
    const outer = points[0..rings[0].len];
    if (rings.len == 1) return mesh.triangulateLoop(a, outer, normal);
    const voids = try a.alloc([]V, rings.len - 1);
    var offset = outer.len;
    for (voids, rings[1..]) |*v, ring| {
        v.* = points[offset..][0..ring.len];
        offset += ring.len;
    }
    return mesh.triangulateWithHoles(a, outer, voids, normal, null) catch |err| if (err == error.MeshTooLarge) error.UnsupportedEntity else err;
}

/// Whether two sections that are sound themselves touch or cross in between,
/// where each point moves along a straight line. Rings that start apart first
/// meet when a point lands on an edge.
fn collides(a: A, from: []const P, to: []const P, following: []const u32) !bool {
    const shift = P{ to[0][0] - from[0][0], to[0][1] - from[0][1] };
    for (from, to) |p, q| {
        if (q[0] - p[0] != shift[0] or q[1] - p[1] != shift[1]) break;
    } else return false;
    // Bounds of everything each edge sweeps over.
    const swept = try a.alloc([2]P, from.len);
    defer a.free(swept);
    for (swept, following, 0..) |*box, k, i| for (0..2) |d| {
        box[0][d] = @min(from[i][d], to[i][d], from[k][d], to[k][d]);
        box[1][d] = @max(from[i][d], to[i][d], from[k][d], to[k][d]);
    };
    for (from, to, 0..) |p, q, i| {
        const low = P{ @min(p[0], q[0]), @min(p[1], q[1]) };
        const high = P{ @max(p[0], q[0]), @max(p[1], q[1]) };
        for (swept, following, 0..) |box, k, j| {
            if (low[0] > box[1][0] or high[0] < box[0][0] or low[1] > box[1][1] or high[1] < box[0][1]) continue;
            if (i != j and i != k and lands(.{ p, q }, .{ from[j], to[j] }, .{ from[k], to[k] })) return true;
        }
    }
    return false;
}

/// Whether moving point `p` lies on the moving edge from `u` to `v` at any time.
fn lands(p: [2]P, u: [2]P, v: [2]P) bool {
    const Linear = struct {
        at: P,
        rate: P,
        fn between(s: [2]P, e: [2]P) @This() {
            const start = P{ e[0][0] - s[0][0], e[0][1] - s[0][1] };
            return .{ .at = start, .rate = .{ e[1][0] - s[1][0] - start[0], e[1][1] - s[1][1] - start[1] } };
        }
        fn position(self: @This(), t: f64) P {
            return .{ self.at[0] + t * self.rate[0], self.at[1] + t * self.rate[1] };
        }
    };
    const edge = Linear.between(u, v);
    const arm = Linear.between(u, p);
    // They are in line at the roots of cross(edge, arm), a quadratic in time.
    const c0 = cross(edge.at, arm.at);
    const c1 = cross(edge.at, arm.rate) + cross(edge.rate, arm.at);
    const c2 = cross(edge.rate, arm.rate);
    const square = c1 * c1 - 4 * c2 * c0;
    if (square < 0) return false;
    const half = -0.5 * (c1 + std.math.copysign(@sqrt(square), c1));
    for ([_]f64{ half / c2, c0 / half }) |t| {
        if (!(t >= 0 and t <= 1)) continue;
        const e = edge.position(t);
        const w = arm.position(t);
        const along = e[0] * w[0] + e[1] * w[1];
        if (along >= 0 and along <= vec.length2(e) * vec.length2(e)) return true;
    }
    return false;
}

fn cross(p: P, q: P) f64 {
    return p[0] * q[1] - p[1] * q[0];
}

const Loft = struct {
    file: *const parser.IfcFile,
    a: A,
    curve: Entity,
    quality: ?Quality,
    chord: f64,
    vertices: std.ArrayListUnmanaged(V) = .empty,
    segments: usize = 0,
    steps_per_unit: f64 = 0,

    fn frame(self: *const Loft, station: f64) !Frame {
        return axis.curveFrame(self.file, self.curve, station) orelse error.UnsupportedEntity;
    }

    fn addSection(self: *Loft, points: []const P, basis: Frame) !void {
        if (self.vertices.items.len > max_vertices - points.len) return error.GeometryTooLarge;
        const vertices = try self.vertices.addManyAsSlice(self.a, points.len);
        for (vertices, points) |*point, p| point.* = basis.transformPoint(.{ 0, p[0], p[1] });
    }

    fn interval(self: *Loft, left: Section, right: Section, lf: Frame, rf: Frame, pending: *[]const f64) !void {
        var last = left;
        var frame0 = lf;
        while (pending.len != 0) {
            const station = pending.*[0];
            const slack = 1e-11 * @max(1, station);
            if (station >= right.station - slack) break;
            pending.* = pending.*[1..];
            if (station <= last.station + slack) continue;
            const fraction = (station - left.station) / (right.station - left.station);
            const points = try self.a.alloc(P, left.points.len);
            for (points, left.points, right.points) |*v, p, q| v.* = .{ p[0] + fraction * (q[0] - p[0]), p[1] + fraction * (q[1] - p[1]) };
            const next = Section{ .station = station, .points = points };
            const frame1 = try self.frame(station);
            try self.span(last, next, frame0, frame1, 0);
            last = next;
            frame0 = frame1;
        }
        try self.span(last, right, frame0, rf, 0);
    }

    fn span(self: *Loft, left: Section, right: Section, lf: Frame, rf: Frame, depth: usize) !void {
        // Compare the midpoint of every longitudinal edge to its chord.
        // Subdivide varying sections together so all faces share their seams.
        if (!self.curve.isType("IFCPOLYLINE")) {
            const mid = (left.station + right.station) * 0.5;
            const mf = try self.frame(mid);
            const angle = if (self.quality) |q| q.max_angle else 0.1;
            const x: V = .{ 1, 0, 0 };
            const x0 = lf.transformVec(x);
            const x1 = rf.transformVec(x);
            var split = vec.dot(x0, x1) < @cos(angle);
            var folded = false;
            for (left.points, right.points) |p, q| {
                const v0 = lf.transformPoint(.{ 0, p[0], p[1] });
                const v1 = rf.transformPoint(.{ 0, q[0], q[1] });
                const vm = mf.transformPoint(.{ 0, (p[0] + q[0]) * 0.5, (p[1] + q[1]) * 0.5 });
                // Station is measured in plan. On a steep grade or across
                // a step, its midpoint need not bisect the 3D chord.
                const edge = vec.sub(v1, v0);
                const len2 = vec.dot(edge, edge);
                if (!(len2 > 0)) return error.MalformedGeometry;
                if (vec.dot(edge, x0) <= 0 or vec.dot(edge, x1) <= 0) folded = true;
                const t = std.math.clamp(vec.dot(vec.sub(vm, v0), edge) / len2, 0, 1);
                if (vec.distance(vec.add(v0, vec.scale(edge, t)), vm) > self.chord) {
                    split = true;
                    break;
                }
            }
            if (split) {
                // A genuine kink cannot be resolved by subdividing a
                // smooth span. Reject that item, not the entire model.
                if (depth == 24 or mid <= left.station or mid >= right.station) return error.UnsupportedEntity;
                const points = try self.a.alloc(P, left.points.len);
                for (points, left.points, right.points) |*v, p, q| v.* = .{ (p[0] + q[0]) * 0.5, (p[1] + q[1]) * 0.5 };
                const middle = Section{ .station = mid, .points = points };
                try self.span(left, middle, lf, mf, depth + 1);
                return self.span(middle, right, mf, rf, depth + 1);
            }
            // A section that reaches through the bend's centre folds back.
            if (folded) return error.UnsupportedEntity;
        }
        const limit: usize = if (self.quality) |q| q.max_segments else 4096;
        if (self.segments == limit) return error.GeometryTooLarge;
        try self.addSection(right.points, rf);
        if (self.steps_per_unit == 0) {
            self.segments += 1;
            return;
        }
        const n = right.points.len;
        const start = self.vertices.items.len - 2 * n;
        // Refine the entire strip together to avoid T-junctions.
        const steps = @max(1, @ceil(self.steps_per_unit * (right.station - left.station)));
        const available = @min(limit - self.segments, (max_vertices - self.vertices.items.len) / n + 1);
        if (!(steps <= @as(f64, @floatFromInt(available)))) return error.GeometryTooLarge;
        const count: usize = @intFromFloat(steps);
        self.segments += count;
        if (count == 1) return;
        _ = try self.vertices.addManyAsSlice(self.a, (count - 1) * n);
        const strip = self.vertices.items[start..];
        @memcpy(strip[count * n ..], strip[n..][0..n]);
        for (1..count) |i| {
            const t = @as(f64, @floatFromInt(i)) / steps;
            for (strip[i * n ..][0..n], strip[0..n], strip[count * n ..]) |*p, u, v| p.* = vec.add(u, vec.scale(vec.sub(v, u), t));
        }
    }
};

/// The caller owns the scratch arena and transforms the finished solid once.
pub noinline fn build(file: *const parser.IfcFile, a: A, item: Entity, quality: ?Quality) !tax.Faceted {
    const curve = file.refAt(item, 0) orelse return error.MalformedGeometry;
    var limit: f64 = std.math.inf(f64);
    var chord: f64 = 0;
    if (curve.isType("IFCPOLYLINE")) {
        const points = curve.listAt(0) orelse return error.MalformedGeometry;
        if (points.len != 2) return error.UnsupportedEntity;
        const p = try curves.point(file, points[0].value.asRef() orelse return error.MalformedGeometry);
        const q = try curves.point(file, points[1].value.asRef() orelse return error.MalformedGeometry);
        limit = vec.distance(p, q);
    } else {
        if (!curve.isType("IFCGRADIENTCURVE") and !curve.isType("IFCCOMPOSITECURVE")) return error.UnsupportedEntity;
        chord = if (quality) |q| q.chord_error orelse return error.MalformedGeometry else 0.0005 / units.resolveLength(file).scale_to_metres;
    }
    const profiles = item.listAt(1) orelse return error.MalformedGeometry;
    const positions = item.listAt(2) orelse return error.MalformedGeometry;
    if (profiles.len < 2 or profiles.len != positions.len) return error.MalformedGeometry;
    if (profiles.len > 256) return error.GeometryTooLarge;
    const areas = try a.alloc(Entity, profiles.len);
    for (areas, profiles) |*area, ref| area.* = file.byId(ref.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
    // A finely sampled section loses this item, not the whole model.
    const sections = try mapping.loftRings(file, a, areas, quality, max_vertices / profiles.len);
    // The next point of the same ring, for every point of a section.
    var following: std.ArrayListUnmanaged(u32) = .empty;
    for (sections[0]) |ring| {
        const base = following.items.len;
        for (try following.addManyAsSlice(a, ring.len), 1..) |*next, j| next.* = @intCast(base + j % ring.len);
    }
    const n = following.items.len;
    var loft = Loft{ .a = a, .file = file, .curve = curve, .quality = quality, .chord = chord };
    var fans: std.ArrayListUnmanaged(u16) = .empty;
    var pending = try breakpoints(file, a, curve);
    var prev: Section = undefined;
    var previous_frame: Frame = undefined;
    var first_frame: Frame = undefined;
    for (sections, positions, 0..) |rings, pos, i| {
        const placement = file.byId(pos.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        var current = try Section.init(file, a, curve, placement, rings);
        // Some exporters place the last section beyond the bounded line.
        // End the solid at the directrix endpoint, interpolating the profile.
        if (current.station > limit) {
            if (i == 0 or i + 1 != profiles.len or prev.station >= limit) return error.MalformedGeometry;
            const t = (limit - prev.station) / (current.station - prev.station);
            for (prev.points, current.points) |u, *v| v.* = .{ u[0] + t * (v[0] - u[0]), u[1] + t * (v[1] - u[1]) };
            current.station = limit;
        }
        const frame = try loft.frame(current.station);
        if (i == 0) {
            first_frame = frame;
            try loft.addSection(current.points, frame);
        } else {
            if (prev.station >= current.station) return error.MalformedGeometry;
            var edges: std.ArrayListUnmanaged(u16) = .empty;
            var warp: f64 = 0;
            // Joining reordered or opposing edges can twist a loft closed.
            for (prev.points, current.points, following.items, 0..) |u, v, k, j| {
                const p1 = prev.points[k];
                const p2 = current.points[k];
                const dot = (p1[0] - u[0]) * (p2[0] - v[0]) + (p1[1] - u[1]) * (p2[1] - v[1]);
                if (dot <= 0) return error.UnsupportedEntity;
                const turn = (p1[0] - u[0]) * (p2[1] - v[1]) - (p1[1] - u[1]) * (p2[0] - v[0]);
                if (@abs(turn) > 1e-10 * dot) {
                    try edges.append(a, @intCast(j));
                    // Component of the edge change normal to the mean edge.
                    const mean = P{ (p1[0] - u[0]) + (p2[0] - v[0]), (p1[1] - u[1]) + (p2[1] - v[1]) };
                    warp = @max(warp, 2 * @abs(turn) / vec.length2(mean));
                }
            }
            if (try collides(a, prev.points, current.points, following.items)) return error.UnsupportedEntity;
            const count = edges.items.len;
            // A centre fan on a bilinear patch limits normal error to
            // 1/16 of the mixed coefficient. Parallel profiles skip this.
            if (count > 0 and chord == 0)
                chord = if (quality) |q| q.chord_error orelse return error.MalformedGeometry else 0.0005 / units.resolveLength(file).scale_to_metres;
            loft.steps_per_unit = if (count > 0) warp / (16 * chord * (current.station - prev.station)) else 0;
            const start = loft.vertices.items.len - n;
            try loft.interval(prev, current, previous_frame, frame, &pending);
            if (count > 0) {
                const end = loft.vertices.items.len - n;
                const extra = count * ((end - start) / n);
                if (loft.vertices.items.len + fans.items.len + extra > max_vertices) return error.GeometryTooLarge;
                try fans.ensureUnusedCapacity(a, extra);
                var base = start;
                while (base < end) : (base += n)
                    for (edges.items) |j| fans.appendAssumeCapacity(@intCast(base + j));
            }
        }
        prev = current;
        previous_frame = frame;
    }
    if (loft.vertices.items.len + fans.items.len > max_vertices) return error.GeometryTooLarge;
    try loft.vertices.ensureUnusedCapacity(a, fans.items.len);
    const vertices = loft.vertices.items;
    var triangles: std.ArrayListUnmanaged([3]u32) = .empty;
    try triangles.ensureTotalCapacity(a, 2 * (vertices.len + fans.items.len) + 4 * sections[0].len - 8);
    for ([_]Frame{ first_frame, previous_frame }, 0..) |basis, end| {
        const offset = if (end == 0) 0 else vertices.len - n;
        const cap = try triangulate(a, vertices[offset..][0..n], sections[0], basis.transformVec(.{ 1, 0, 0 }));
        if (cap.len != n + 2 * sections[0].len - 4) return error.MalformedGeometry;
        const base: u32 = @intCast(offset);
        for (cap) |tri| triangles.appendAssumeCapacity(if (end == 0)
            .{ tri[0], tri[2], tri[1] }
        else
            .{ base + tri[0], base + tri[1], base + tri[2] });
    }
    const width: u32 = @intCast(n);
    var next: usize = 0;
    var strip = triangles.items.len;
    var twisted = false;
    for (0..vertices.len - n) |i| {
        const j: u32 = @intCast(i);
        const k = j - j % width + following.items[i % n];
        if (next < fans.items.len and fans.items[next] == j) {
            // Choosing either diagonal biases the signed volume of a
            // twisted side. The bilinear centre gives their exact mean.
            next += 1;
            twisted = true;
            const center: u32 = @intCast(loft.vertices.items.len);
            const d1 = vec.add(vertices[j], vertices[k + width]);
            const d2 = vec.add(vertices[k], vertices[j + width]);
            loft.vertices.appendAssumeCapacity(vec.scale(vec.add(d1, d2), 0.25));
            triangles.appendSliceAssumeCapacity(&.{ .{ j, k, center }, .{ k, k + width, center }, .{ k + width, j + width, center }, .{ j + width, j, center } });
        } else {
            triangles.appendAssumeCapacity(.{ j, k, k + width });
            triangles.appendAssumeCapacity(.{ j, k + width, j + width });
        }
        if (i % n != n - 1) continue;
        // `collides` settles flat walls. Triangles stand off twisted ones, and
        // a bend twists even the walls of an unchanging section.
        if (twisted or !curve.isType("IFCPOLYLINE")) {
            const along = vec.sub(vertices[i + 1], vertices[i + 1 - n]);
            if (try wall_check.cross(a, loft.vertices.items, triangles.items[strip..], along)) return error.UnsupportedEntity;
        }
        strip = triangles.items.len;
        twisted = false;
    }
    return .{ .verts = loft.vertices.items, .tris = triangles.items, .verts_are_welded = true };
}

test "horizontal section sweep preserves a derived profile along a sloping polyline" {
    const fixture = @import("../testing/step_fixture.zig");
    const text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((1.,2.,3.));",
        "#2=IFCCARTESIANPOINT((1.,6.,6.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCCARTESIANPOINTLIST2D(((1.,0.),(-1.,0.),(-1.,1.),(1.,1.)),$);",
        "#5=IFCINDEXEDPOLYCURVE(#4,(IFCLINEINDEX((1,2,3,4,1))),$);",
        "#6=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#5);",
        "#7=IFCCARTESIANPOINT((2.,0.));",
        "#8=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#7,$);",
        "#9=IFCDERIVEDPROFILEDEF(.AREA.,$,#6,#8,$);",
        "#10=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#3);",
        "#11=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#3);",
        "#12=IFCAXIS2PLACEMENTLINEAR(#10,$,$);",
        "#13=IFCAXIS2PLACEMENTLINEAR(#11,$,$);",
        "#14=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#9,#9),(#12,#13));",
        "#15=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#9,#9),(#13,#12));",
        "#16=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#9,#9),(#12));",
        "#17=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.2),$,$,$,#3);",
        "#18=IFCAXIS2PLACEMENTLINEAR(#17,$,$);",
        "#19=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#9,#9),(#12,#18));",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "sections.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const solid = try build(&file, a, file.byId(14).?, null);
    try std.testing.expectEqual(8, solid.verts.len);
    try std.testing.expectEqual(12, solid.tris.len);
    var volume: f64 = 0;
    for (solid.tris) |t| volume += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
    try std.testing.expectApproxEqAbs(@as(f64, 10), volume, 1e-10);
    for (solid.verts) |p| try std.testing.expect(p[0] == -2 or p[0] == 0);
    try std.testing.expectError(error.MalformedGeometry, build(&file, a, file.byId(15).?, null));
    try std.testing.expectError(error.MalformedGeometry, build(&file, a, file.byId(16).?, null));
    const clipped = try build(&file, a, file.byId(19).?, null);
    try std.testing.expectEqualSlices(V, solid.verts, clipped.verts);
}

test "section sweep takes rolled, conic, mirrored, changing and voided profiles" {
    const fixture = @import("../testing/step_fixture.zig");
    const text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((0.,4.,0.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#3);",
        "#5=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(4.),$,$,$,#3);",
        "#6=IFCAXIS2PLACEMENTLINEAR(#4,$,$);",
        "#7=IFCAXIS2PLACEMENTLINEAR(#5,$,$);",
        "#10=IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.,0.2,$,$,$);",
        "#11=IFCDIRECTION((-1.,0.));",
        "#12=IFCDIRECTION((0.,1.));",
        "#13=IFCCARTESIANPOINT((0.,0.));",
        "#14=IFCCARTESIANTRANSFORMATIONOPERATOR2D(#11,#12,#13,1.);",
        "#15=IFCDERIVEDPROFILEDEF(.AREA.,$,#10,#14,$);",
        "#16=IFCELLIPSEPROFILEDEF(.AREA.,$,$,2.,1.);",
        "#17=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,1.,0.1);",
        "#20=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#10,#10),(#6,#7));",
        "#21=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#15,#15),(#6,#7));",
        "#22=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#16,#16),(#6,#7));",
        "#23=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#17,#17),(#6,#7));",
        // The same small ellipse grows tenfold, by dimensions and by operator.
        "#30=IFCELLIPSEPROFILEDEF(.AREA.,$,$,0.2,0.1);",
        "#31=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#13,10.);",
        "#32=IFCDERIVEDPROFILEDEF(.AREA.,$,#30,#31,$);",
        "#33=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#30,#16),(#6,#7));",
        "#34=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#30,#32),(#6,#7));",
        "#35=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#32,#30),(#6,#7));",
        "#36=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#32,#32),(#6,#7));",
        "#37=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.1,0.02);",
        "#38=IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.,0.2);",
        "#39=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#37,#38),(#6,#7));",
        // Voids: a tube, one that grows, a mirrored hollow rectangle and two holes.
        "#40=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,2.,0.2);",
        "#41=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#17,#40),(#6,#7));",
        "#42=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,2.,1.,0.25,$,$);",
        "#43=IFCDERIVEDPROFILEDEF(.AREA.,$,#42,#14,$);",
        "#44=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#43,#43),(#6,#7));",
        "#45=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(1.,1.),(-1.,1.),(-0.5,0.2),(0.5,0.2),(0.5,0.6),(-0.5,0.6),(-0.5,-0.6),(-0.5,-0.2),(0.5,-0.2),(0.5,-0.6),(0.5,0.),(1.5,0.),(1.5,0.5),(0.5,0.5)),$);",
        "#46=IFCINDEXEDPOLYCURVE(#45,(IFCLINEINDEX((1,2,3,4,1))),$);",
        "#47=IFCINDEXEDPOLYCURVE(#45,(IFCLINEINDEX((5,6,7,8,5))),$);",
        "#48=IFCINDEXEDPOLYCURVE(#45,(IFCLINEINDEX((9,10,11,12,9))),$);",
        "#49=IFCINDEXEDPOLYCURVE(#45,(IFCLINEINDEX((13,14,15,16,13))),$);",
        "#50=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#46,(#47,#48));",
        "#51=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#46,(#47));",
        "#52=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#46,(#49));",
        "#53=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#50,#50),(#6,#7));",
        // Refused: other topology, other void counts, a void outside its outline.
        "#54=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#50,#51),(#6,#7));",
        "#55=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#17,#16),(#6,#7));",
        "#56=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#42,#38),(#6,#7));",
        "#57=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#51,#52),(#6,#7));",
        "#24=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#10,#15),(#6,#7));",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "profiles.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const quality = Quality{ .chord_error = 1e-3, .max_angle = 0.1, .max_segments = 4096 };
    const pi = std.math.pi;
    const rounded = 2 - (4 - pi) * 0.04;
    const Case = struct { u64, f64 };
    for ([_]Case{
        .{ 20, 2.24 },                            .{ 21, 2.24 },                            .{ 22, 8 * pi },
        .{ 23, 4 * pi * 0.19 },                   .{ 33, 4 * pi * (0.02 + 0.2 + 2) / 3.0 }, .{ 34, 4 * pi * (0.02 + 0.2 + 2) / 3.0 },
        .{ 35, 4 * pi * (0.02 + 0.2 + 2) / 3.0 }, .{ 36, 8 * pi },                          .{ 39, 4 * rounded * 1.11 / 3.0 },
        .{ 41, 4 * pi * 0.19 * 7 / 3.0 },         .{ 44, 4 * 1.25 },                        .{ 53, 4 * 3.2 },
    }) |case| {
        const id, const expected = case;
        errdefer std.debug.print("solid #{d}", .{id});
        const solid = try build(&file, a, file.byId(id).?, quality);
        var volume: f64 = 0;
        for (solid.tris) |t| volume += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
        try std.testing.expectApproxEqRel(expected, volume, 2e-3);
    }
    for ([_]u64{ 24, 54, 55, 56 }) |id| try std.testing.expectError(error.UnsupportedEntity, build(&file, a, file.byId(id).?, quality));
    try std.testing.expectError(error.InvalidPolygon, build(&file, a, file.byId(57).?, quality));
    // The operator's stretch counts: ten times the size needs the big ellipse's chords.
    const chords = try quality.segments(2, 2 * pi, 3);
    for ([_]u64{ 33, 34, 35, 36 }) |id| try std.testing.expectEqual(2 * chords, (try build(&file, a, file.byId(id).?, quality)).verts.len);
    // A tube sampled finer than 256 points in all is still one item's work.
    try std.testing.expect((try build(&file, a, file.byId(41).?, .{ .chord_error = 1e-4, .max_angle = 0.1, .max_segments = 4096 })).verts.len > 512);
}

fn repeated(comptime text: []const u8, comptime count: usize) []const u8 {
    comptime var result: []const u8 = text;
    inline for (1..count) |_| result = result ++ "," ++ text;
    return result;
}

test "a finely sampled section stops the loft before the others are sampled" {
    const fixture = @import("../testing/step_fixture.zig");
    const text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((0.,4.,0.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#3);",
        "#5=IFCAXIS2PLACEMENTLINEAR(#4,$,$);",
        "#6=IFCELLIPSEPROFILEDEF(.AREA.,$,$,2.,1.);",
        "#7=IFCELLIPSEPROFILEDEF(.AREA.,$,$,2.,1.);",
        "#8=IFCSECTIONEDSOLIDHORIZONTAL(#3,(" ++ repeated("#6,#6", 128) ++ "),(" ++ repeated("#5,#5", 128) ++ "));",
        "#9=IFCSECTIONEDSOLIDHORIZONTAL(#3,(" ++ repeated("#6,#7", 128) ++ "),(" ++ repeated("#5,#5", 128) ++ "));",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "fine.ifc");
    defer file.deinit();
    const memory = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(memory);
    const quality = Quality{ .chord_error = 1e-6, .max_angle = 0.1, .max_segments = 4096 };
    for ([_]u64{ 8, 9 }) |id| {
        var fixed = std.heap.FixedBufferAllocator.init(memory);
        try std.testing.expectError(error.UnsupportedEntity, build(&file, fixed.allocator(), file.byId(id).?, quality));
        // Counting 256 sections holds no more than one of them at a time.
        fixed.reset();
        var sections: [256]Entity = undefined;
        for (&sections, file.byId(id).?.listAt(1).?) |*section, ref| section.* = file.byId(ref.value.asRef().?).?;
        const coarse = Quality{ .chord_error = 2.5e-4, .max_angle = 0.1, .max_segments = 4096 };
        try std.testing.expectEqual(256, (try mapping.loftRings(&file, fixed.allocator(), &sections, coarse, 256)).len);
    }
}

test "a section with many fine voids stops at the limit before sampling them all" {
    const fixture = @import("../testing/step_fixture.zig");
    @setEvalBranchQuota(200000);
    comptime var circles: []const u8 = "";
    comptime var voids: []const u8 = "#102";
    inline for (0..48) |i| {
        const id = 100 + 3 * i;
        circles = circles ++ std.fmt.comptimePrint("#{d}=IFCCARTESIANPOINT(({d}.,0.));\n#{d}=IFCAXIS2PLACEMENT2D(#{d},$);\n#{d}=IFCCIRCLE(#{d},1.);\n", .{ id, 3 * i, id + 1, id, id + 2, id + 1 });
        if (i != 0) voids = voids ++ std.fmt.comptimePrint(",#{d}", .{id + 2});
    }
    const text = comptime fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((0.,4.,0.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#3);",
        "#5=IFCAXIS2PLACEMENTLINEAR(#4,$,$);",
        "#6=IFCCARTESIANPOINTLIST2D(((-2.,-2.),(143.,-2.),(143.,2.),(-2.,2.)),$);",
        "#7=IFCINDEXEDPOLYCURVE(#6,(IFCLINEINDEX((1,2,3,4,1))),$);",
        circles,
        "#8=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#7,(" ++ voids ++ "));",
        "#9=IFCSECTIONEDSOLIDHORIZONTAL(#3,(" ++ repeated("#8,#8", 128) ++ "),(" ++ repeated("#5,#5", 128) ++ "));",
        // One boundary that repeats an arc, far too long before it ends.
        "#10=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#12);",
        "#11=IFCCOMPOSITECURVE((" ++ repeated("#10", 200) ++ "),.F.);",
        "#12=IFCTRIMMEDCURVE(#102,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(3.)),.T.,.PARAMETER.);",
        "#13=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#11);",
        "#14=IFCSECTIONEDSOLIDHORIZONTAL(#3,(" ++ repeated("#13,#13", 128) ++ "),(" ++ repeated("#5,#5", 128) ++ "));",
        "#15=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
        "#16=IFCUNITASSIGNMENT((#15));",
        "#17=IFCPROJECT('project',$,$,$,$,$,$,$,#16);",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "voids.ifc");
    defer file.deinit();
    const memory = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(memory);
    const quality = Quality{ .chord_error = 1e-6, .max_angle = 0.1, .max_segments = 4096 };
    for ([_]u64{ 9, 14 }) |id| {
        errdefer std.debug.print("solid #{d}\n", .{id});
        var fixed = std.heap.FixedBufferAllocator.init(memory);
        try std.testing.expectError(error.UnsupportedEntity, build(&file, fixed.allocator(), file.byId(id).?, quality));
    }
}

test "a long indexed curve without segments is counted before its points are read" {
    const fixture = @import("../testing/step_fixture.zig");
    var points: std.ArrayListUnmanaged(u8) = .empty;
    defer points.deinit(std.testing.allocator);
    try points.appendSlice(std.testing.allocator, "#6=IFCCARTESIANPOINTLIST2D(((0.,0.)");
    for (0..100000) |i| {
        var buffer: [32]u8 = undefined;
        try points.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&buffer, ",({d}.,1.)", .{100000 - i}));
    }
    try points.appendSlice(std.testing.allocator, "),$);");
    const lines = comptime fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((0.,4.,0.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#3);",
        "#5=IFCAXIS2PLACEMENTLINEAR(#4,$,$);",
        "#6=POINTS;",
        "#7=IFCINDEXEDPOLYCURVE(#6,$,$);",
        "#8=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#7);",
        "#9=IFCSECTIONEDSOLIDHORIZONTAL(#3,(" ++ repeated("#8,#8", 128) ++ "),(" ++ repeated("#5,#5", 128) ++ "));",
    });
    const text = try std.mem.replaceOwned(u8, std.testing.allocator, lines, "#6=POINTS;", points.items);
    defer std.testing.allocator.free(text);
    var file = try parser.parseBytes(std.testing.allocator, text, "points.ifc");
    defer file.deinit();
    const memory = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(memory);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    const quality = Quality{ .chord_error = 1e-6, .max_angle = 0.1, .max_segments = 4096 };
    try std.testing.expectError(error.UnsupportedEntity, build(&file, fixed.allocator(), file.byId(9).?, quality));
}

test "changing crossfall preserves a thin section's volume and refines its warped faces" {
    const fixture = @import("../testing/step_fixture.zig");
    const text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((20.,0.,0.));",
        "#3=IFCPOLYLINE((#1,#2));",
        "#4=IFCCARTESIANPOINTLIST2D(((0.,0.),(4.,0.),(4.,0.04),(0.,0.04)),$);",
        "#5=IFCINDEXEDPOLYCURVE(#4,(IFCLINEINDEX((1,2,3,4,1))),$);",
        "#6=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#5);",
        "#7=IFCCARTESIANPOINTLIST2D(((0.,0.),(4.,0.2),(4.,0.24),(0.,0.04)),$);",
        "#8=IFCINDEXEDPOLYCURVE(#7,(IFCLINEINDEX((1,2,3,4,1))),$);",
        "#9=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#8);",
        "#10=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#3);",
        "#11=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(20.),$,$,$,#3);",
        "#12=IFCAXIS2PLACEMENTLINEAR(#10,$,$);",
        "#13=IFCAXIS2PLACEMENTLINEAR(#11,$,$);",
        "#14=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#6,#9),(#12,#13));",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "crossfall.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const quality = Quality{ .chord_error = 0.001, .max_angle = 0.1, .max_segments = 64 };
    const item = file.byId(14).?;
    const solid = try build(&file, arena.allocator(), item, quality);
    try std.testing.expectEqual(2 * solid.verts.len - 4, solid.tris.len);
    var volume: f64 = 0;
    for (solid.tris) |t| {
        const p = solid.verts[t[0]];
        const q = solid.verts[t[1]];
        const r = solid.verts[t[2]];
        volume += vec.dot(p, vec.cross(q, r)) / 6;
        const c = vec.scale(vec.add(vec.add(p, q), r), 1.0 / 3.0);
        if (c[0] > 0 and c[0] < 20 and c[1] > 0 and c[1] < 4) {
            const z = c[2] - c[0] * c[1] * 0.0025;
            try std.testing.expect(@min(@abs(z), @abs(z - 0.04)) <= quality.chord_error.?);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f64, 3.2), volume, 1e-10);
    var limited = quality;
    limited.max_segments = 3;
    try std.testing.expectError(error.GeometryTooLarge, build(&file, arena.allocator(), item, limited));
}

test "sectioned sweep resolves an inflection inside a single clothoid in either direction" {
    const fixture = @import("../testing/step_fixture.zig");
    const text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCCLOTHOID(#2,160.);",
        "#4=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(-50.),IFCLENGTHMEASURE(100.),#3);",
        "#5=IFCCOMPOSITECURVE((#4),.F.);",
        "#6=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(50.),IFCLENGTHMEASURE(-100.),#3);",
        "#7=IFCCOMPOSITECURVE((#6),.F.);",
        "#8=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#5);",
        "#9=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(100.),$,$,$,#5);",
        "#10=IFCAXIS2PLACEMENTLINEAR(#8,$,$);",
        "#11=IFCAXIS2PLACEMENTLINEAR(#9,$,$);",
        "#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,1.);",
        "#13=IFCSECTIONEDSOLIDHORIZONTAL(#5,(#12,#12),(#10,#11));",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "inflection.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u64{ 5, 7 }) |id| {
        try std.testing.expectEqualSlices(f64, &.{50}, try breakpoints(&file, a, file.byId(id).?));
    }
    const solid = try build(&file, a, file.byId(13).?, null);
    try std.testing.expect(solid.verts.len > 12);
    var volume: f64 = 0;
    for (solid.tris) |t| volume += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
    try std.testing.expectApproxEqAbs(@as(f64, 50), volume, 0.001);
}

test "horizontal section sweep samples a graded arc around a station discontinuity" {
    const fixture = @import("../testing/step_fixture.zig");
    const text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCCIRCLE(#2,10.);",
        "#4=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(15.707963267948966),#3);",
        "#5=IFCCOMPOSITECURVE((#4),.F.);",
        "#6=IFCDIRECTION((1.,0.));",
        "#7=IFCVECTOR(#6,1.);",
        "#8=IFCLINE(#1,#7);",
        "#9=IFCCARTESIANPOINT((7.,0.035));",
        "#10=IFCAXIS2PLACEMENT2D(#9,$);",
        "#11=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(7.),#8);",
        "#12=IFCCURVESEGMENT(.DISCONTINUOUS.,#10,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(9.),#8);",
        "#13=IFCGRADIENTCURVE((#11,#12),.F.,#5,$);",
        "#14=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#13);",
        "#15=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(15.707963267948966),$,$,$,#13);",
        "#16=IFCAXIS2PLACEMENTLINEAR(#14,$,$);",
        "#17=IFCAXIS2PLACEMENTLINEAR(#15,$,$);",
        "#18=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.);",
        "#19=IFCSECTIONEDSOLIDHORIZONTAL(#13,(#18,#18),(#16,#17));",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "graded.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const solid = try build(&file, a, file.byId(19).?, null);
    try std.testing.expectEqual(2 * solid.verts.len - 4, solid.tris.len);
    var volume: f64 = 0;
    for (solid.tris) |t| volume += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
    try std.testing.expectApproxEqAbs(@as(f64, 10 * std.math.pi), volume, 0.002);
    for (solid.verts[solid.verts.len - 4 ..]) |p| {
        try std.testing.expectApproxEqAbs(@as(f64, 10), p[1], 1e-10);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), @abs(p[2] - 0.035), 1e-10);
    }
    const limited = Quality{ .chord_error = 0.0005, .max_angle = 0.1, .max_segments = 3 };
    try std.testing.expectError(error.GeometryTooLarge, build(&file, a, file.byId(19).?, limited));
}
