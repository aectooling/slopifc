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
const Work = @import("work.zig").Work;
const max_vertices = 65536;

// A symmetric S-bend can put both endpoints and the midpoint on the
// same chord. Split at segment joins and at internal curvature reversals.
fn breakpoints(file: *const parser.IfcFile, a: A, curve: Entity) ![]const f64 {
    if (curve.isType("IFCPOLYLINE")) return &.{};
    const rolled = curve.isType("IFCSEGMENTEDREFERENCECURVE");
    const grade = if (rolled) file.refAt(curve, 2) orelse return error.MalformedGeometry else curve;
    const graded = grade.isType("IFCGRADIENTCURVE");
    const plan = if (graded) file.refAt(grade, 2) orelse return error.MalformedGeometry else grade;
    if (!plan.isType("IFCCOMPOSITECURVE")) return error.UnsupportedEntity;
    const horizontal = plan.listAt(0) orelse return error.MalformedGeometry;
    const vertical = if (graded) grade.listAt(0) orelse return error.MalformedGeometry else &.{};
    const cant = if (rolled) curve.listAt(0) orelse return error.MalformedGeometry else &.{};
    if (horizontal.len > 4096 or vertical.len > 4096 or cant.len > 4096) return error.UnsupportedEntity;
    var boundaries: std.ArrayListUnmanaged(f64) = .empty;
    try boundaries.ensureTotalCapacity(a, 2 * horizontal.len + vertical.len + cant.len);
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
    inline for (.{ vertical, cant }) |segments| for (segments, 0..) |ref, i| {
        if (i == 0) continue;
        const segment = file.byId(ref.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        if (!segment.isType("IFCCURVESEGMENT")) return error.UnsupportedEntity;
        const placement = mapping.strictAxisPlacementTransform(file, segment.refIdAt(1) orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        boundaries.appendAssumeCapacity(placement.m[3]);
    };
    std.mem.sort(f64, boundaries.items, {}, std.sort.asc(f64));
    return boundaries.items;
}

/// All rings of one section, one after the other in `points`.
pub const Section = struct {
    station: f64,
    points: []P,

    pub fn location(file: *const parser.IfcFile, curve: Entity, position: Entity) !struct { station: f64, offset: P } {
        if (!position.isType("IFCAXIS2PLACEMENTLINEAR")) return error.MalformedGeometry;
        // Explicit section axes need a different interpolation.
        for (1..3) |i| if ((position.valueAt(i) orelse return error.MalformedGeometry) != .omitted) return error.UnsupportedEntity;
        const expr = file.refAt(position, 0) orelse return error.MalformedGeometry;
        if (!expr.isType("IFCPOINTBYDISTANCEEXPRESSION") or expr.refIdAt(4) != curve.id) return error.UnsupportedEntity;
        if ((expr.valueAt(3) orelse return error.MalformedGeometry) != .omitted) return error.UnsupportedEntity;
        return .{
            .station = axis.length(expr, 0) orelse return error.UnsupportedEntity,
            .offset = .{
                mapping.parseLinearOffset(expr, 1) orelse return error.MalformedGeometry,
                mapping.parseLinearOffset(expr, 2) orelse return error.MalformedGeometry,
            },
        };
    }

    fn init(a: A, station: f64, rings: []const []P) !Section {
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
fn collides(a: A, from: []const P, to: []const P, following: []const u32, work: *Work) !bool {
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
        try work.spend(swept.len);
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

pub fn supports(item: Entity) bool {
    return item.isType("IFCSECTIONEDSOLIDHORIZONTAL") or item.isType("IFCSECTIONEDSPINE") or item.isType("IFCREVOLVEDAREASOLIDTAPERED");
}

/// All section frames use X along the path, Y and Z in the profile.
pub const Path = union(enum) {
    alignment: Entity,
    spline: @import("sectioned_spline.zig"),
    straight: Frame,
    joints: struct { stations: []const f64, frames: []const Frame, explicit: bool },
    circular: struct { center: V, radial: V, normal: V, radius: f64 },
    revolution: struct { placement: Frame, center: V, radial: V, axis: V },

    // Canonicalize once, before clipping, interpolation and frame lookup.
    // The decimal allowance is local to the joint. Only binary rounding
    // scales with the survey coordinates or the accumulated path length.
    fn snapStation(self: Path, station: f64) f64 {
        if (self != .joints or self.joints.explicit) return station;
        const joints = self.joints;
        var best = station;
        var gap = std.math.inf(f64);
        for (joints.stations, joints.frames, 0..) |distance, basis, i| {
            const delta = @abs(station - distance);
            if (delta == 0) return distance;
            if (delta >= gap) continue;
            const span = if (i == 0) 0 else distance - joints.stations[i - 1];
            const decimal = @import("polyline_station.zig").endSlack(span);
            const scale = if (i == 0) 0 else @max(distance, @abs(basis.m[3]), @abs(basis.m[7]), @abs(joints.frames[0].m[3]), @abs(joints.frames[0].m[7]));
            if (delta <= @max(decimal, 4 * std.math.floatEps(f64) * scale)) {
                best = distance;
                gap = delta;
            }
        }
        return best;
    }

    fn frame(self: Path, file: *const parser.IfcFile, station: f64) !Frame {
        switch (self) {
            .spline => |rail| return rail.frame(station),
            .alignment => |curve| return axis.curveFrame(file, curve, station) orelse error.UnsupportedEntity,
            .joints => |joints| {
                for (joints.stations, joints.frames, 0..) |distance, basis, i| {
                    if (station == distance) return basis;
                    if (station < distance) {
                        if (i == 0 or joints.explicit) return error.MalformedGeometry;
                        const p = joints.frames[i - 1].transformPoint(@splat(0));
                        const x = vec.normalize(vec.sub(basis.transformPoint(@splat(0)), p)) orelse return error.MalformedGeometry;
                        return horizontalFrame(vec.add(p, vec.scale(x, station - joints.stations[i - 1])), x, x);
                    }
                }
                return error.MalformedGeometry;
            },
            .straight => |start| {
                var result = start;
                const p = start.transformPoint(.{ station, 0, 0 });
                for (p, 0..) |v, i| result.m[i * 4 + 3] = v;
                return result;
            },
            .circular => |arc| {
                const radial = turn(arc.radial, arc.normal, station / arc.radius);
                const tangent = vec.cross(arc.normal, radial);
                const y = vec.normalize(.{ -tangent[1], tangent[0], 0 }) orelse return error.UnsupportedEntity;
                return Frame.fromBasis(.{ .origin = vec.add(arc.center, vec.scale(radial, arc.radius)), .x = tangent, .y = y, .z = vec.cross(tangent, y) });
            },
            .revolution => |rev| {
                const radial = turn(rev.radial, rev.axis, station);
                return Frame.mul(rev.placement, Frame.fromBasis(.{ .origin = rev.center, .x = vec.cross(rev.axis, radial), .y = radial, .z = vec.scale(rev.axis, -1) }));
            },
        }
    }

    pub fn turn(radial: V, normal: V, angle: f64) V {
        return vec.add(vec.scale(radial, @cos(angle)), vec.scale(vec.cross(normal, radial), @sin(angle)));
    }

    fn curved(self: Path) bool {
        return switch (self) {
            .alignment => |curve| !curve.isType("IFCPOLYLINE"),
            .straight, .joints => false,
            else => true,
        };
    }
};

const Loft = struct {
    work: *Work,
    frame_cost: usize = 1,
    file: *const parser.IfcFile,
    a: A,
    path: Path,
    quality: ?Quality,
    chord: f64,
    unit_scale: f64,
    anchor: V = .{ 0, 0, 0 },
    vertices: std.ArrayListUnmanaged(V) = .empty,
    segments: usize = 0,
    steps_per_unit: f64 = 0,
    following: []const u32,
    fans: *std.ArrayListUnmanaged(u16),
    profile_edges: []const u16 = &.{},

    fn frame(self: *const Loft, station: f64) !Frame {
        try self.work.spend(self.frame_cost);
        return self.path.frame(self.file, station);
    }

    fn addSection(self: *Loft, points: []const P, basis: Frame) !void {
        if (self.vertices.items.len > max_vertices - points.len) return error.GeometryTooLarge;
        const vertices = try self.vertices.addManyAsSlice(self.a, points.len);
        for (vertices, points) |*point, p| point.* = basis.transformPoint(.{ 0, p[0], p[1] });
    }

    fn ringLocalScale(points: []const P, basis: Frame, anchor: V) f64 {
        const o = vec.sub(basis.transformPoint(.{ 0, 0, 0 }), anchor);
        var scale: f64 = @max(@abs(o[0]), @max(@abs(o[1]), @abs(o[2])));
        for (points) |p| {
            const v = vec.sub(basis.transformPoint(.{ 0, p[0], p[1] }), anchor);
            scale = @max(scale, @max(@abs(v[0]), @max(@abs(v[1]), @abs(v[2]))));
        }
        return scale;
    }

    fn smoothFrames(a: Frame, b: Frame) bool {
        const ax = a.transformVec(.{ 1, 0, 0 });
        const bx = b.transformVec(.{ 1, 0, 0 });
        const az = a.transformVec(.{ 0, 0, 1 });
        const bz = b.transformVec(.{ 0, 0, 1 });
        return vec.dot(ax, bx) >= 1.0 - 1e-6 and vec.dot(az, bz) >= 1.0 - 1e-6;
    }

    fn interval(self: *Loft, left: Section, right: Section, lf: Frame, rf: Frame, pending: *[]const f64) !void {
        var last = left;
        var frame0 = lf;
        const right_scale = ringLocalScale(right.points, rf, self.anchor);
        const max_gap = if (self.chord > 0) 0.5 * self.chord else 0.00025 / self.unit_scale;
        while (pending.len != 0) {
            const station = pending.*[0];
            // Polyline section stations already share exact values with
            // their matching joints. A second tolerance could skip a bend
            // that was deliberately kept separate by snapStation.
            const tiny = if (self.path == .joints) 0 else @import("polyline_station.zig").endSlack(@abs(station));
            if (station >= right.station - tiny) break;
            if (station <= last.station + tiny) {
                pending.* = pending.*[1..];
                continue;
            }
            const local_scale = @max(ringLocalScale(last.points, frame0, self.anchor), right_scale);
            const f32_gap = @min(4 * @import("render_tolerance.zig").step(local_scale), max_gap);
            const slack = @max(tiny, f32_gap);
            const frame1 = try self.frame(station);
            // At a segment breakpoint `frame(station)` evaluates the incoming
            // segment; probe slightly past `station` to verify outgoing tangent
            // continuity before allowing rounding-based sliver suppression.
            const after_station = @min(right.station, station + @max(tiny * 4, 1e-9 * @max(1, @abs(station))));
            const joint_smooth = if (after_station > station) blk: {
                const frame_after = self.frame(after_station) catch break :blk false;
                break :blk smoothFrames(frame1, frame_after);
            } else true;
            // Skip smooth-join slivers that would collapse in localized f32
            // storage, while preserving genuine alignment bends and kinks.
            if (joint_smooth and station <= last.station + slack and smoothFrames(frame0, frame1)) {
                pending.* = pending.*[1..];
                continue;
            }
            if (joint_smooth and station >= right.station - slack and smoothFrames(frame1, rf)) {
                pending.* = pending.*[1..];
                continue;
            }
            pending.* = pending.*[1..];
            const fraction = (station - left.station) / (right.station - left.station);
            const points = try self.a.alloc(P, left.points.len);
            for (points, left.points, right.points) |*v, p, q| v.* = .{ p[0] + fraction * (q[0] - p[0]), p[1] + fraction * (q[1] - p[1]) };
            const next = Section{ .station = station, .points = points };
            try self.span(last, next, frame0, frame1, 0);
            last = next;
            frame0 = frame1;
        }
        try self.span(last, right, frame0, rf, 0);
    }

    fn span(self: *Loft, left: Section, right: Section, lf: Frame, rf: Frame, depth: usize) !void {
        try self.work.spend(left.points.len);
        // Compare the midpoint of every longitudinal edge to its chord.
        // Subdivide varying sections together so all faces share their seams.
        if (self.path == .joints) {
            for (left.points, right.points) |p, q| {
                const edge = vec.sub(rf.transformPoint(.{ 0, q[0], q[1] }), lf.transformPoint(.{ 0, p[0], p[1] }));
                if (vec.dot(edge, lf.transformVec(.{ 1, 0, 0 })) <= 0 or vec.dot(edge, rf.transformVec(.{ 1, 0, 0 })) <= 0) return error.UnsupportedEntity;
            }
        }
        if (self.path.curved()) {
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
        const n = right.points.len;
        const start = self.vertices.items.len - 2 * n;
        var edges = self.profile_edges;
        var placed_edges: std.ArrayListUnmanaged(u16) = .empty;
        defer placed_edges.deinit(self.a);
        var steps = self.steps_per_unit * (right.station - left.station);
        if (self.path == .joints) {
            // A mitre changes the profile edge in space, even when the
            // profile itself is constant. Test each actual span, including
            // those introduced by interval() at unauthored bends.
            const strip = self.vertices.items[start..];
            var warp: f64 = 0;
            for (self.following, 0..) |k, j| {
                const mixed = placedWarp(strip[j], strip[k], strip[n + k], strip[n + j]);
                if (mixed == 0) continue;
                try placed_edges.append(self.a, @intCast(j));
                warp = @max(warp, mixed);
            }
            edges = placed_edges.items;
            if (warp > 0) {
                const chord = if (self.quality) |q| q.chord_error orelse return error.MalformedGeometry else 0.0005 / self.unit_scale;
                // A centre fan bounds bilinear interpolation error by
                // |mixed| / 16. Each longitudinal split scales it by 1/count.
                steps = warp / (16 * chord);
            }
        }
        // Refine the entire strip together to avoid T-junctions.
        steps = @max(1, @ceil(steps));
        const available = @min(limit - self.segments, (max_vertices - self.vertices.items.len) / n + 1);
        if (!(steps <= @as(f64, @floatFromInt(available)))) return error.GeometryTooLarge;
        const count: usize = @intFromFloat(steps);
        const extra = count * edges.len;
        if (self.vertices.items.len + (count - 1) * n + self.fans.items.len + extra > max_vertices) return error.GeometryTooLarge;
        if (extra != 0) {
            try self.fans.ensureUnusedCapacity(self.a, extra);
            for (0..count) |i| {
                for (edges) |j| self.fans.appendAssumeCapacity(@intCast(start + i * n + j));
            }
        }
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

// The lateral vector at a horizontal corner reaches the intersection of
// both offset lines. A reversal has no finite mitre.
fn horizontalFrame(origin: V, incoming: V, outgoing: V) !Frame {
    const x = vec.normalize(vec.add(incoming, outgoing)) orelse return error.UnsupportedEntity;
    const cosine = vec.dot(x, incoming);
    if (!(cosine > 0)) return error.UnsupportedEntity;
    return Frame.fromBasis(.{ .origin = origin, .x = x, .y = .{ -x[1] / cosine, x[0] / cosine, 0 }, .z = .{ 0, 0, 1 } });
}

fn linePoints(file: *const parser.IfcFile, a: A, rail: @import("../analytic/types.zig").Curve) ![]const V {
    var points: std.ArrayListUnmanaged(V) = .empty;
    for (rail.segments) |segment| {
        if (segment.type != .line and segment.type != .polyline) return error.UnsupportedEntity;
        const start = curves.at(segment, false);
        if (points.getLastOrNull()) |end| {
            if (vec.distance(end, start) > mapping.sourceTolerance(file, &.{ start, end }, vec.distance(start, curves.at(segment, true)))) return error.MalformedGeometry;
        } else try points.append(a, start);
        if (segment.type == .line) {
            try points.append(a, curves.at(segment, true));
        } else try points.appendSlice(a, segment.points[1..]);
    }
    return points.items;
}

fn directrixError(err: anyerror) anyerror {
    return switch (err) {
        error.Unsupported, error.UnsupportedEntity => error.UnsupportedDirectrix,
        else => err,
    };
}

/// The caller owns the scratch arena and transforms the finished solid once.
pub noinline fn build(file: *const parser.IfcFile, a: A, item: Entity, quality: ?Quality, work: *Work) !tax.Faceted {
    try work.spend(1);
    if (item.isType("IFCREVOLVEDAREASOLIDTAPERED")) return revolve(file, a, item, quality, work);
    const curve = file.refAt(item, 0) orelse return error.MalformedGeometry;
    const profiles = item.listAt(1) orelse return error.MalformedGeometry;
    const positions = item.listAt(2) orelse return error.MalformedGeometry;
    if (profiles.len < 2 or profiles.len != positions.len) return error.MalformedGeometry;
    if (profiles.len > 256) return error.GeometryTooLarge;
    const areas = try a.alloc(Entity, profiles.len);
    for (areas, profiles) |*area, ref| area.* = file.byId(ref.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
    const stations = try a.alloc(f64, positions.len);
    var path: Path = .{ .alignment = curve };
    var limit: f64 = std.math.inf(f64);
    const offsets = try a.alloc(P, positions.len);
    @memset(offsets, .{ 0, 0 });
    const spine = item.isType("IFCSECTIONEDSPINE");
    const first = if (curve.isType("IFCCOMPOSITECURVE")) blk: {
        const refs = curve.listAt(0) orelse return error.MalformedGeometry;
        if (refs.len == 0) return error.MalformedGeometry;
        break :blk file.byId(refs[0].value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
    } else curve;
    const bent = curve.isType("IFCPOLYLINE") and (curve.listAt(0) orelse return error.MalformedGeometry).len > 2;
    if (spine or bent or curve.isType("IFCINDEXEDPOLYCURVE") or curve.isType("IFCTRIMMEDCURVE") or first.isType("IFCCOMPOSITECURVESEGMENT")) {
        var reader = curves.Reader{ .a = a, .file = file, .angle_scale = units.resolvePlaneAngle(file).factor(), .pieces = 4096 };
        const rail = reader.read(curve) catch |err| return if (spine) err else directrixError(err);
        const segment = rail.segments[0];
        if (segment.type == .line or segment.type == .polyline) {
            const points = linePoints(file, a, rail) catch |err| return if (spine) err else directrixError(err);
            if (spine) {
                // Every bend must have an authored section. A single line
                // may also have intermediate sections anywhere along it.
                if (points.len != 2 and points.len != positions.len) return error.UnsupportedEntity;
                const frames = try a.alloc(Frame, positions.len);
                limit = 0;
                for (positions, frames, stations, 0..) |pos, *basis, *station, i| {
                    const placement = file.byId(pos.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
                    if (!placement.isType("IFCAXIS2PLACEMENT3D")) return error.MalformedGeometry;
                    const local = mapping.strictAxisPlacementTransform(file, placement.id) orelse return error.MalformedGeometry;
                    const origin = local.transformPoint(@splat(0));
                    const k = if (points.len == 2 or i == 0) 0 else i - 1;
                    const delta = vec.sub(points[k + 1], points[k]);
                    const tangent = vec.normalize(delta) orelse return error.MalformedGeometry;
                    const length = vec.distance(points[k], points[k + 1]);
                    const along = if (points.len == 2) std.math.clamp(vec.dot(vec.sub(origin, points[k]), tangent), 0, length) else if (i == 0) @as(f64, 0) else length;
                    // Check the distance to the bounded segment. Projection at
                    // the endpoint can exceed its length by a rounding step.
                    if (vec.distance(origin, vec.add(points[k], vec.scale(tangent, along))) > mapping.sourceTolerance(file, &.{ origin, points[k] }, length)) return error.MalformedGeometry;
                    station.* = limit + along;
                    if (points.len != 2) limit = station.*;
                    basis.* = Frame.fromBasis(.{ .origin = origin, .x = local.transformVec(.{ 0, 0, 1 }), .y = local.transformVec(.{ 1, 0, 0 }), .z = local.transformVec(.{ 0, 1, 0 }) });
                    if (i > 0) {
                        // The profile-space wall checks assume no relative roll.
                        // Remove the bend before comparing the transverse axes.
                        const prev = frames[i - 1];
                        const transported = @import("swept_disk.zig").transport(
                            prev.transformVec(.{ 0, 1, 0 }),
                            prev.transformVec(.{ 1, 0, 0 }),
                            basis.transformVec(.{ 1, 0, 0 }),
                        ) orelse return error.UnsupportedEntity;
                        if (vec.distance(transported, basis.transformVec(.{ 0, 1, 0 })) > 1e-10) return error.UnsupportedEntity;
                    }
                }
                if (points.len == 2) limit = vec.distance(points[0], points[1]);
                path = .{ .joints = .{ .stations = stations, .frames = frames, .explicit = true } };
            } else if (points.len == 2) {
                const x = vec.normalize(vec.sub(points[1], points[0])) orelse return error.MalformedGeometry;
                limit = vec.distance(points[0], points[1]);
                const y = vec.normalize(.{ -x[1], x[0], 0 }) orelse return error.UnsupportedEntity;
                path = .{ .straight = Frame.fromBasis(.{ .origin = points[0], .x = x, .y = y, .z = vec.cross(x, y) }) };
            } else {
                const distances = try a.alloc(f64, points.len);
                const frames = try a.alloc(Frame, points.len);
                limit = 0;
                var incoming = vec.normalize(vec.sub(points[1], points[0])) orelse return error.MalformedGeometry;
                for (points, distances, frames, 0..) |p, *distance, *basis, i| {
                    if (p[2] != points[0][2]) return error.UnsupportedDirectrix;
                    const outgoing = if (i + 1 == points.len) incoming else vec.normalize(vec.sub(points[i + 1], p)) orelse return error.MalformedGeometry;
                    if (i != 0) limit += vec.distance(points[i - 1], p);
                    distance.* = limit;
                    basis.* = try horizontalFrame(p, incoming, outgoing);
                    incoming = outgoing;
                }
                path = .{ .joints = .{ .stations = distances, .frames = frames, .explicit = false } };
            }
        } else if (!spine and rail.segments.len == 1 and (segment.type == .arc or segment.type == .circle)) {
            const normal = segment.normal.?;
            const radius = segment.radius.?;
            path = .{ .circular = .{ .center = segment.centre.?, .radial = Path.turn(segment.x_axis.?, normal, segment.start), .normal = if (segment.sweep < 0) vec.scale(normal, -1) else normal, .radius = radius } };
            limit = @abs(segment.sweep) * radius;
        } else return if (spine) error.UnsupportedEntity else error.UnsupportedDirectrix;
    } else if (curve.isType("IFCPOLYLINE")) {
        const points = curve.listAt(0) orelse return error.MalformedGeometry;
        if (points.len != 2) return error.UnsupportedEntity;
        const p = try curves.point(file, points[0].value.asRef() orelse return error.MalformedGeometry);
        const q = try curves.point(file, points[1].value.asRef() orelse return error.MalformedGeometry);
        limit = vec.distance(p, q);
    } else if (curve.isType("IFCBSPLINECURVEWITHKNOTS")) {
        const spline = @import("nurbs.zig").Curve.read(file, a, curve) catch |err| return directrixError(err);
        const chord = if (quality) |q| q.chord_error orelse return error.MalformedGeometry else 0.0005 / units.resolveLength(file).scale_to_metres;
        const rail = @import("sectioned_spline.zig").init(a, work, spline, chord, if (quality) |q| q.max_angle else 0.1) catch |err| return directrixError(err);
        limit = rail.stations[rail.stations.len - 1];
        path = .{ .spline = rail };
    } else if (!curve.isType("IFCGRADIENTCURVE") and !curve.isType("IFCCOMPOSITECURVE") and !curve.isType("IFCSEGMENTEDREFERENCECURVE")) return error.UnsupportedDirectrix;
    if (!spine) {
        for (positions, stations, offsets) |pos, *station, *offset| {
            const placement = file.byId(pos.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
            const location = try Section.location(file, curve, placement);
            if (path == .joints) try work.spend(path.joints.stations.len);
            station.* = path.snapStation(location.station);
            offset.* = location.offset;
        }
    }
    return buildLoft(file, a, path, areas, stations, offsets, limit, quality, work);
}

fn revolve(file: *const parser.IfcFile, a: A, item: Entity, quality: ?Quality, work: *Work) !tax.Faceted {
    const start = file.refAt(item, 0) orelse return error.MalformedGeometry;
    const end = file.refAt(item, 4) orelse return error.MalformedGeometry;
    const placement = try curves.position(file, item, 1);
    const line = file.refAt(item, 2) orelse return error.MalformedGeometry;
    if (!line.isType("IFCAXIS1PLACEMENT")) return error.MalformedGeometry;
    const center = try curves.point(file, line.refIdAt(0) orelse return error.MalformedGeometry);
    const direction = mapping.strictPlacementDirection(file, line, 1, 3, @splat(0)) orelse return error.MalformedGeometry;
    if (center[2] != 0 or direction[2] != 0) return error.UnsupportedEntity;
    const angle = try curves.number(item, 3) * (units.resolvePlaneAngle(file).factor() orelse return error.MalformedGeometry);
    if (!(angle > 0 and angle < std.math.tau)) return error.UnsupportedEntity;
    const path = Path{ .revolution = .{ .placement = placement, .axis = direction, .center = center, .radial = .{ direction[1], -direction[0], 0 } } };
    return buildLoft(file, a, path, &.{ start, end }, &.{ 0, angle }, null, angle, quality, work);
}

fn buildLoft(file: *const parser.IfcFile, a: A, original: Path, areas: []const Entity, stations: []const f64, offsets: ?[]const P, limit: f64, quality: ?Quality, work: *Work) !tax.Faceted {
    var path = original;
    var chord = if (path.curved()) if (quality) |q| q.chord_error orelse return error.MalformedGeometry else 0.0005 / units.resolveLength(file).scale_to_metres else @as(f64, 0);
    // A finely sampled section loses this item, not the whole model.
    const sections = try mapping.loftRings(file, a, areas, quality, max_vertices / areas.len);
    if (path == .revolution) {
        const rev = &path.revolution;
        const p = sections[0][0][0];
        if (vec.dot(vec.sub(.{ p[0], p[1], 0 }, rev.center), rev.radial) < 0) rev.radial = vec.scale(rev.radial, -1);
        // The loft's transverse coordinates are radius and negative axial
        // distance. Reject profiles crossing the rotation axis.
        // loftRings shares storage for repeated endpoint profiles.
        const distinct = if (areas[0].id == areas[1].id) sections[0..1] else sections;
        for (distinct) |rings| for (rings) |ring| for (ring) |*v| {
            const delta = vec.sub(.{ v[0], v[1], 0 }, rev.center);
            v.* = .{ vec.dot(delta, rev.radial), -vec.dot(delta, rev.axis) };
            if (v.*[0] <= 0) return error.UnsupportedEntity;
        };
    }
    // The next point of the same ring, for every point of a section.
    var following: std.ArrayListUnmanaged(u32) = .empty;
    for (sections[0]) |ring| {
        const base = following.items.len;
        for (try following.addManyAsSlice(a, ring.len), 1..) |*next, j| next.* = @intCast(base + j % ring.len);
    }
    const n = following.items.len;
    const unit_scale = units.resolveLength(file).scale_to_metres;
    var fans: std.ArrayListUnmanaged(u16) = .empty;
    var loft = Loft{ .work = work, .a = a, .file = file, .path = path, .quality = quality, .chord = chord, .unit_scale = unit_scale, .following = following.items, .fans = &fans };
    var pending: []const f64 = switch (path) {
        .alignment => |curve| try breakpoints(file, a, curve),
        .joints => |joints| if (joints.explicit) &.{} else joints.stations,
        .spline => |rail| rail.stations,
        else => &.{},
    };
    // Charge for segment scans or bounded spline length inversion.
    loft.frame_cost += switch (path) {
        .joints => |joints| joints.stations.len,
        .spline => |rail| 54 * 5 * (rail.curve.basis.degree + 1),
        else => pending.len,
    };
    var prev: Section = undefined;
    var previous_frame: Frame = undefined;
    var first_frame: Frame = undefined;
    for (sections, stations, 0..) |rings, station, i| {
        var current = try Section.init(a, station, rings);
        // Section.init owns a copy even when repeated profiles share rings.
        // Translate before clipping or interpolating in the moving frame.
        if (offsets) |values| {
            for (current.points) |*p| {
                p[0] += values[i][0];
                p[1] += values[i][1];
            }
        }
        // Some exporters place the last section beyond the bounded line.
        // End the solid at the directrix endpoint, interpolating the profile.
        if (current.station > limit) {
            if (i == 0 or i + 1 != areas.len or prev.station >= limit) return error.MalformedGeometry;
            const t = (limit - prev.station) / (current.station - prev.station);
            for (prev.points, current.points) |u, *v| v.* = .{ u[0] + t * (v[0] - u[0]), u[1] + t * (v[1] - u[1]) };
            current.station = limit;
        }
        const frame = try loft.frame(current.station);
        if (i == 0) {
            first_frame = frame;
            loft.anchor = frame.transformPoint(.{ 0, 0, 0 });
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
                if (path != .joints and @abs(turn) > 1e-10 * dot) {
                    try edges.append(a, @intCast(j));
                    // Component of the edge change normal to the mean edge.
                    const mean = P{ (p1[0] - u[0]) + (p2[0] - v[0]), (p1[1] - u[1]) + (p2[1] - v[1]) };
                    warp = @max(warp, 2 * @abs(turn) / vec.length2(mean));
                }
            }
            if (try collides(a, prev.points, current.points, following.items, work)) return error.UnsupportedEntity;
            const count = edges.items.len;
            // A centre fan on a bilinear patch limits normal error to
            // 1/16 of the mixed coefficient. Parallel profiles skip this.
            if (count > 0 and chord == 0)
                chord = if (quality) |q| q.chord_error orelse return error.MalformedGeometry else 0.0005 / units.resolveLength(file).scale_to_metres;
            loft.steps_per_unit = if (count > 0) warp / (16 * chord * (current.station - prev.station)) else 0;
            loft.profile_edges = edges.items;
            try loft.interval(prev, current, previous_frame, frame, &pending);
        }
        prev = current;
        previous_frame = frame;
    }
    const initial_verts = loft.vertices.items.len;
    if (initial_verts + fans.items.len > max_vertices) return error.GeometryTooLarge;
    try loft.vertices.ensureUnusedCapacity(a, fans.items.len);
    var triangles: std.ArrayListUnmanaged([3]u32) = .empty;
    try triangles.ensureTotalCapacity(a, 2 * (initial_verts + fans.items.len) + 4 * sections[0].len - 8);
    for ([_]Frame{ first_frame, previous_frame }, 0..) |basis, end| {
        const offset = if (end == 0) 0 else initial_verts - n;
        const cap = try triangulate(a, loft.vertices.items[offset..][0..n], sections[0], basis.transformVec(.{ 1, 0, 0 }));
        if (cap.len != n + 2 * sections[0].len - 4) return error.MalformedGeometry;
        const base: u32 = @intCast(offset);
        for (cap) |tri| triangles.appendAssumeCapacity(if (end == 0)
            .{ tri[0], tri[2], tri[1] }
        else
            .{ base + tri[0], base + tri[1], base + tri[2] });
    }
    const width: u32 = @intCast(n);
    const outer_len = sections[0][0].len;
    const has_holes = outer_len < n;
    const span_count = (initial_verts - n) / n;
    const span_deltas = try a.alloc(f64, span_count);
    defer a.free(span_deltas);
    const span_uniform = try a.alloc(f64, span_count);
    defer a.free(span_uniform);
    const span_sagitta = try a.alloc(f64, span_count);
    defer a.free(span_sagitta);
    const span_has_fan = try a.alloc(bool, span_count);
    defer a.free(span_has_fan);

    {
        var scan_next: usize = 0;
        for (0..span_count) |span_idx| {
            const base_i = span_idx * n;
            span_has_fan[span_idx] = scan_next < fans.items.len and fans.items[scan_next] < base_i + n;
            var parallel_delta: f64 = 0;
            var uniform_delta: f64 = 0;
            var max_sagitta: f64 = 0;
            for (0..n) |local| {
                const j: u32 = @intCast(base_i + local);
                if (scan_next < fans.items.len and fans.items[scan_next] == j) {
                    scan_next += 1;
                    continue;
                }
                const k: u32 = @intCast(base_i + following.items[local]);
                const a0 = loft.vertices.items[j];
                const b0 = loft.vertices.items[k];
                const d1 = loft.vertices.items[k + width];
                const e1 = loft.vertices.items[j + width];
                const q = quadVolumeDiff(a0, b0, d1, e1);
                parallel_delta += if (local >= outer_len) -q else q;
                uniform_delta += q;
                max_sagitta = @max(max_sagitta, quadSagitta(a0, b0, d1, e1));
            }
            span_deltas[span_idx] = parallel_delta;
            span_uniform[span_idx] = uniform_delta;
            span_sagitta[span_idx] = max_sagitta;
        }
    }

    // Emit fan spans first so all fan-centre vertices are already accounted for
    // in loft.vertices.items.len before non-fan bisection checks max_vertices,
    // and their residual quad bias feeds into the unified leaf balancer.
    const StripMode = SectionSpanEmitter.StripMode;
    var fan_bias: f64 = 0;
    var next: usize = 0;
    for (0..span_count) |span_idx| {
        if (!span_has_fan[span_idx]) continue;
        const base_i = span_idx * n;
        const parallel_delta = span_deltas[span_idx];
        const uniform_delta = span_uniform[span_idx];
        const preferred_flip = fan_bias * parallel_delta > 0;
        const candidates = [4]StripMode{
            .{ .outer_alt = preferred_flip, .hole_alt = !preferred_flip, .delta = if (preferred_flip) -parallel_delta else parallel_delta },
            .{ .outer_alt = !preferred_flip, .hole_alt = preferred_flip, .delta = if (!preferred_flip) -parallel_delta else parallel_delta },
            .{ .outer_alt = false, .hole_alt = false, .delta = uniform_delta },
            .{ .outer_alt = true, .hole_alt = true, .delta = -uniform_delta },
        };
        const mode_count: usize = if (has_holes) 4 else 2;
        const strip = triangles.items.len;
        const vert_mark = loft.vertices.items.len;
        const fan_mark = next;
        var accepted = false;
        for (candidates[0..mode_count]) |mode| {
            triangles.items.len = strip;
            loft.vertices.items.len = vert_mark;
            next = fan_mark;
            for (0..n) |local| {
                const j: u32 = @intCast(base_i + local);
                const k: u32 = @intCast(base_i + following.items[local]);
                if (next < fans.items.len and fans.items[next] == j) {
                    // Choosing either diagonal biases the signed volume of a
                    // twisted side. The bilinear centre gives their exact mean.
                    next += 1;
                    const center: u32 = @intCast(loft.vertices.items.len);
                    const d1 = vec.add(loft.vertices.items[j], loft.vertices.items[k + width]);
                    const d2 = vec.add(loft.vertices.items[k], loft.vertices.items[j + width]);
                    try loft.vertices.append(a, vec.scale(vec.add(d1, d2), 0.25));
                    try triangles.appendSlice(a, &.{ .{ j, k, center }, .{ k, k + width, center }, .{ k + width, j + width, center }, .{ j + width, j, center } });
                } else {
                    const use_alt = if (local < outer_len) mode.outer_alt else mode.hole_alt;
                    if (!use_alt) {
                        try triangles.append(a, .{ j, k, k + width });
                        try triangles.append(a, .{ j, k + width, j + width });
                    } else {
                        try triangles.append(a, .{ j, k, j + width });
                        try triangles.append(a, .{ k, k + width, j + width });
                    }
                }
            }
            const along = vec.sub(loft.vertices.items[base_i + n], loft.vertices.items[base_i]);
            try work.spend(triangles.items.len - strip);
            if (try wall_check.cross(a, loft.vertices.items, triangles.items[strip..], along)) continue;
            fan_bias += mode.delta;
            accepted = true;
            break;
        }
        if (!accepted) return error.UnsupportedEntity;
    }

    const scratch_tris = try a.alloc([3]u32, 2 * n);
    defer a.free(scratch_tris);
    var leaves: std.ArrayListUnmanaged(SectionLeaf) = .empty;
    defer leaves.deinit(a);
    try leaves.ensureTotalCapacity(a, span_count);
    var emitter = SectionSpanEmitter{
        .a = a,
        .work = work,
        .vertices = &loft.vertices,
        .triangles = &triangles,
        .scratch_tris = scratch_tris,
        .leaves = &leaves,
        .following = following.items,
        .outer_len = outer_len,
        .has_holes = has_holes,
        .curved = path.curved(),
    };

    var refined_any = false;
    for (0..span_count) |span_idx| {
        if (span_has_fan[span_idx]) continue;
        const base_i = span_idx * n;
        const from: u32 = @intCast(base_i);
        const to: u32 = @intCast(base_i + n);
        if (!emitter.curved) {
            try leaves.append(a, .{ .from = from, .to = to, .delta = span_deltas[span_idx], .depth = 0, .kind = .both_safe });
            continue;
        }
        const along = vec.sub(loft.vertices.items[to], loft.vertices.items[from]);
        const pos_ok = try emitter.modePasses(from, to, .{ .outer_alt = false, .hole_alt = true, .delta = span_deltas[span_idx] }, along);
        const neg_ok = if (span_sagitta[span_idx] == 0)
            pos_ok
        else
            try emitter.modePasses(from, to, .{ .outer_alt = true, .hole_alt = false, .delta = -span_deltas[span_idx] }, along);
        if (pos_ok and neg_ok) {
            try leaves.append(a, .{ .from = from, .to = to, .delta = span_deltas[span_idx], .depth = 0, .kind = .both_safe });
            continue;
        }
        refined_any = true;
        if (loft.vertices.items.len + n <= max_vertices) {
            const mid: u32 = @intCast(loft.vertices.items.len);
            const ring = try loft.vertices.addManyAsSlice(a, n);
            for (ring, 0..) |*dst, k| {
                dst.* = vec.scale(vec.add(loft.vertices.items[from + k], loft.vertices.items[to + k]), 0.5);
            }
            try emitter.collectBisected(from, mid, 1);
            try emitter.collectBisected(mid, to, 1);
            continue;
        }
        try emitter.appendFixedLeaf(from, to, 0, pos_ok, neg_ok, span_deltas[span_idx], span_uniform[span_idx], along);
    }

    var flips: std.ArrayListUnmanaged(bool) = .empty;
    defer flips.deinit(a);
    try flips.resize(a, leaves.items.len);
    var balance = try balanceSectionLeaves(a, leaves.items, fan_bias, flips.items);
    if (refined_any) {
        var total_abs: f64 = 0;
        for (leaves.items) |leaf| total_abs += @abs(leaf.delta);
        var extra_splits: usize = 0;
        while (extra_splits < 8 and loft.vertices.items.len + n <= max_vertices) : (extra_splits += 1) {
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
            const mid: u32 = @intCast(loft.vertices.items.len);
            const ring = try loft.vertices.addManyAsSlice(a, n);
            for (ring, 0..) |*dst, k| {
                dst.* = vec.scale(vec.add(loft.vertices.items[leaf.from + k], loft.vertices.items[leaf.to + k]), 0.5);
            }
            _ = leaves.swapRemove(idx);
            try emitter.collectBisected(leaf.from, mid, 1);
            try emitter.collectBisected(mid, leaf.to, 1);
            try flips.resize(a, leaves.items.len);
            balance = try balanceSectionLeaves(a, leaves.items, fan_bias, flips.items);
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
    return .{ .verts = loft.vertices.items, .tris = triangles.items, .verts_are_welded = true };
}

const SectionLeaf = struct {
    from: u32,
    to: u32,
    delta: f64,
    depth: u8,
    kind: enum { both_safe, fixed_pos, fixed_neg, fixed_u0, fixed_u1 },
};

const SectionBalanceResult = struct { bias: f64, fixed_bias: f64 };

fn balanceSectionLeaves(a: A, leaves: []const SectionLeaf, initial_fixed_bias: f64, flips: []bool) !SectionBalanceResult {
    @memset(flips, false);
    var fixed_bias: f64 = initial_fixed_bias;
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
        fn less(ls: []const SectionLeaf, lhs: usize, rhs: usize) bool {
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

const SectionSpanEmitter = struct {
    const max_bisect_depth = 8;
    const StripMode = struct { outer_alt: bool, hole_alt: bool, delta: f64 };

    a: A,
    work: *Work,
    vertices: *std.ArrayListUnmanaged(V),
    triangles: *std.ArrayListUnmanaged([3]u32),
    scratch_tris: [][3]u32,
    leaves: *std.ArrayListUnmanaged(SectionLeaf),
    following: []const u32,
    outer_len: usize,
    has_holes: bool,
    curved: bool,

    fn fillMode(self: *const SectionSpanEmitter, out: [][3]u32, from: u32, to: u32, mode: StripMode) void {
        const n = self.following.len;
        for (0..n) |local| {
            const j: u32 = from + @as(u32, @intCast(local));
            const k: u32 = from + self.following[local];
            const j_top: u32 = to + @as(u32, @intCast(local));
            const k_top: u32 = to + self.following[local];
            const use_alt = if (local < self.outer_len) mode.outer_alt else mode.hole_alt;
            if (!use_alt) {
                out[2 * local] = .{ j, k, k_top };
                out[2 * local + 1] = .{ j, k_top, j_top };
            } else {
                out[2 * local] = .{ j, k, j_top };
                out[2 * local + 1] = .{ k, k_top, j_top };
            }
        }
    }

    fn emitMode(self: *SectionSpanEmitter, from: u32, to: u32, mode: StripMode) !void {
        const dst = try self.triangles.addManyAsSlice(self.a, 2 * self.following.len);
        self.fillMode(dst, from, to, mode);
    }

    fn modePasses(self: *SectionSpanEmitter, from: u32, to: u32, mode: StripMode, along: V) !bool {
        self.fillMode(self.scratch_tris, from, to, mode);
        try self.work.spend(self.scratch_tris.len);
        return !try wall_check.cross(self.a, self.vertices.items, self.scratch_tris, along);
    }

    fn appendFixedLeaf(
        self: *SectionSpanEmitter,
        from: u32,
        to: u32,
        depth: usize,
        pos_ok: bool,
        neg_ok: bool,
        parallel_delta: f64,
        uniform_delta: f64,
        along: V,
    ) !void {
        if (pos_ok) {
            try self.leaves.append(self.a, .{ .from = from, .to = to, .delta = parallel_delta, .depth = @intCast(depth), .kind = .fixed_pos });
            return;
        }
        if (neg_ok) {
            try self.leaves.append(self.a, .{ .from = from, .to = to, .delta = -parallel_delta, .depth = @intCast(depth), .kind = .fixed_neg });
            return;
        }
        if (self.has_holes) {
            if (try self.modePasses(from, to, .{ .outer_alt = false, .hole_alt = false, .delta = uniform_delta }, along)) {
                try self.leaves.append(self.a, .{ .from = from, .to = to, .delta = uniform_delta, .depth = @intCast(depth), .kind = .fixed_u0 });
                return;
            }
            if (try self.modePasses(from, to, .{ .outer_alt = true, .hole_alt = true, .delta = -uniform_delta }, along)) {
                try self.leaves.append(self.a, .{ .from = from, .to = to, .delta = -uniform_delta, .depth = @intCast(depth), .kind = .fixed_u1 });
                return;
            }
        }
        return error.UnsupportedEntity;
    }

    fn collectBisected(self: *SectionSpanEmitter, from: u32, to: u32, depth: usize) !void {
        const n = self.following.len;
        var parallel_delta: f64 = 0;
        var uniform_delta: f64 = 0;
        var max_sagitta: f64 = 0;
        for (0..n) |local| {
            const j: u32 = from + @as(u32, @intCast(local));
            const k: u32 = from + self.following[local];
            const j_top: u32 = to + @as(u32, @intCast(local));
            const k_top: u32 = to + self.following[local];
            const a0 = self.vertices.items[j];
            const b0 = self.vertices.items[k];
            const d1 = self.vertices.items[k_top];
            const e1 = self.vertices.items[j_top];
            const q = quadVolumeDiff(a0, b0, d1, e1);
            parallel_delta += if (local >= self.outer_len) -q else q;
            uniform_delta += q;
            max_sagitta = @max(max_sagitta, quadSagitta(a0, b0, d1, e1));
        }
        if (!self.curved) {
            try self.leaves.append(self.a, .{ .from = from, .to = to, .delta = parallel_delta, .depth = @intCast(depth), .kind = .both_safe });
            return;
        }
        const along = vec.sub(self.vertices.items[to], self.vertices.items[from]);
        const pos_ok = try self.modePasses(from, to, .{ .outer_alt = false, .hole_alt = true, .delta = parallel_delta }, along);
        const neg_ok = if (max_sagitta == 0)
            pos_ok
        else
            try self.modePasses(from, to, .{ .outer_alt = true, .hole_alt = false, .delta = -parallel_delta }, along);
        if (pos_ok and neg_ok) {
            try self.leaves.append(self.a, .{ .from = from, .to = to, .delta = parallel_delta, .depth = @intCast(depth), .kind = .both_safe });
            return;
        }
        if (depth < max_bisect_depth and self.vertices.items.len + n <= max_vertices) {
            const mid: u32 = @intCast(self.vertices.items.len);
            const ring = try self.vertices.addManyAsSlice(self.a, n);
            for (ring, 0..) |*dst, k| {
                dst.* = vec.scale(vec.add(self.vertices.items[from + k], self.vertices.items[to + k]), 0.5);
            }
            try self.collectBisected(from, mid, depth + 1);
            return self.collectBisected(mid, to, depth + 1);
        }
        return self.appendFixedLeaf(from, to, depth, pos_ok, neg_ok, parallel_delta, uniform_delta, along);
    }
};

/// 6 * (V(a, b, d) + V(a, d, e) - V(a, b, e) - V(b, d, e)).
/// Positive when diagonal a-d encloses more signed volume than diagonal b-e.
fn quadVolumeDiff(a: V, b: V, d: V, e: V) f64 {
    return vec.dot(vec.cross(vec.sub(d, a), vec.sub(b, a)), vec.sub(e, a));
}

/// Mixed coefficient of a nonplanar bilinear side. A planar trapezoid
/// can have unequal diagonals but needs no centre or extra rings. Compare
/// the scalar triple product to coordinate roundoff times an area scale.
fn placedWarp(a: V, b: V, d: V, e: V) f64 {
    const volume = @abs(quadVolumeDiff(a, b, d, e));
    if (volume == 0) return 0;
    var magnitude: f64 = 0;
    for (a ++ b ++ d ++ e) |x| magnitude = @max(magnitude, @abs(x));
    const across = @max(vec.distance(a, b), vec.distance(e, d));
    const along = @max(vec.distance(a, e), vec.distance(b, d));
    if (volume <= 64 * std.math.floatEps(f64) * magnitude * across * along) return 0;
    return vec.length(vec.sub(vec.sub(d, e), vec.sub(b, a)));
}

/// Exact maximum Euclidean deviation between a triangulated quad and its bilinear ruled surface.
fn quadSagitta(a: V, b: V, d: V, e: V) f64 {
    const ad = vec.add(a, d);
    const be = vec.add(b, e);
    return 0.25 * vec.length(vec.sub(ad, be));
}

fn buildTest(file: *const parser.IfcFile, a: A, item: Entity, quality: ?Quality) !tax.Faceted {
    var work = Work{};
    return build(file, a, item, quality, &work);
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
    const solid = try buildTest(&file, a, file.byId(14).?, null);
    try std.testing.expectEqual(8, solid.verts.len);
    try std.testing.expectEqual(12, solid.tris.len);
    var volume: f64 = 0;
    for (solid.tris) |t| volume += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
    try std.testing.expectApproxEqAbs(@as(f64, 10), volume, 1e-10);
    for (solid.verts) |p| try std.testing.expect(p[0] == -2 or p[0] == 0);
    try std.testing.expectError(error.MalformedGeometry, buildTest(&file, a, file.byId(15).?, null));
    try std.testing.expectError(error.MalformedGeometry, buildTest(&file, a, file.byId(16).?, null));
    const clipped = try buildTest(&file, a, file.byId(19).?, null);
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
        const solid = try buildTest(&file, a, file.byId(id).?, quality);
        var volume: f64 = 0;
        for (solid.tris) |t| volume += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
        try std.testing.expectApproxEqRel(expected, volume, 2e-3);
    }
    for ([_]u64{ 24, 54, 55, 56 }) |id| try std.testing.expectError(error.UnsupportedEntity, buildTest(&file, a, file.byId(id).?, quality));
    try std.testing.expectError(error.InvalidPolygon, buildTest(&file, a, file.byId(57).?, quality));
    // The operator's stretch counts: ten times the size needs the big ellipse's chords.
    const chords = try quality.segments(2, 2 * pi, 3);
    for ([_]u64{ 33, 34, 35, 36 }) |id| try std.testing.expectEqual(2 * chords, (try buildTest(&file, a, file.byId(id).?, quality)).verts.len);
    // A tube sampled finer than 256 points in all is still one item's work.
    try std.testing.expect((try buildTest(&file, a, file.byId(41).?, .{ .chord_error = 1e-4, .max_angle = 0.1, .max_segments = 4096 })).verts.len > 512);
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
        try std.testing.expectError(error.UnsupportedEntity, buildTest(&file, fixed.allocator(), file.byId(id).?, quality));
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
        try std.testing.expectError(error.UnsupportedEntity, buildTest(&file, fixed.allocator(), file.byId(id).?, quality));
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
    try std.testing.expectError(error.UnsupportedEntity, buildTest(&file, fixed.allocator(), file.byId(9).?, quality));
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
    const solid = try buildTest(&file, arena.allocator(), item, quality);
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
    try std.testing.expectError(error.GeometryTooLarge, buildTest(&file, arena.allocator(), item, limited));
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
    const solid = try buildTest(&file, a, file.byId(13).?, null);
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
    const solid = try buildTest(&file, a, file.byId(19).?, null);
    try std.testing.expectEqual(2 * solid.verts.len - 4, solid.tris.len);
    var volume: f64 = 0;
    for (solid.tris) |t| volume += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
    try std.testing.expectApproxEqAbs(@as(f64, 10 * std.math.pi), volume, 0.002);
    for (solid.verts[solid.verts.len - 4 ..]) |p| {
        try std.testing.expectApproxEqAbs(@as(f64, 10), p[1], 1e-10);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), @abs(p[2] - 0.035), 1e-10);
    }
    const limited = Quality{ .chord_error = 0.0005, .max_angle = 0.1, .max_segments = 3 };
    try std.testing.expectError(error.GeometryTooLarge, buildTest(&file, a, file.byId(19).?, limited));
}

test "horizontal section follows a parabolic grade and constant cant in the station frame" {
    const text = @import("../testing/step_fixture.zig").document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCDIRECTION((1.,0.));",
        "#4=IFCVECTOR(#3,1.);",
        "#5=IFCLINE(#1,#4);",
        "#6=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(100.),#5);",
        "#7=IFCCOMPOSITECURVE((#6),.F.);",
        "#8=IFCPOLYNOMIALCURVE(#2,(0.,1.),(0.,0.02,-0.0004),$);",
        "#9=IFCDIRECTION((1.,0.02));",
        "#10=IFCAXIS2PLACEMENT2D(#1,#9);",
        "#11=IFCCURVESEGMENT(.CONTINUOUS.,#10,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(50.0033331333619),#8);",
        "#12=IFCGRADIENTCURVE((#11),.F.,#7,$);",
        "#13=IFCCARTESIANPOINT((0.,0.075,0.));",
        "#14=IFCDIRECTION((0.,0.6,0.8));",
        "#15=IFCDIRECTION((1.,0.,0.));",
        "#16=IFCAXIS2PLACEMENT3D(#13,#14,#15);",
        "#17=IFCCURVESEGMENT(.CONTINUOUS.,#16,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(50.),#5);",
        "#18=IFCSEGMENTEDREFERENCECURVE((#17),.F.,#12,$);",
        "#19=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#18);",
        "#20=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(50.),$,$,$,#18);",
        "#21=IFCAXIS2PLACEMENTLINEAR(#19,$,$);",
        "#22=IFCAXIS2PLACEMENTLINEAR(#20,$,$);",
        "#23=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.2);",
        "#24=IFCSECTIONEDSOLIDHORIZONTAL(#18,(#23,#23),(#21,#22));",
        "#25=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(25.),$,$,$,#18);",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "cant.ifc");
    defer file.deinit();
    const crest = axis.pointFrame(&file, file.byId(25).?).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.325), crest.m[11], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), crest.m[6], 1e-12);
    try std.testing.expect(axis.curveFrame(&file, file.byId(12).?, 50.1) == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var token = @import("work.zig").Cancellation.init(1);
    var work = Work{ .cancellation = &token };
    try std.testing.expectError(error.GeometryTooLarge, build(&file, arena.allocator(), file.byId(24).?, null, &work));
    const solid = try buildTest(&file, arena.allocator(), file.byId(24).?, null);
    try std.testing.expectEqual(2 * solid.verts.len - 4, solid.tris.len);
    var top: f64 = 0;
    for (solid.verts) |p| top = @max(top, p[2]);
    try std.testing.expectApproxEqAbs(@as(f64, 0.325 + 0.5 * 0.6 + 0.1 * 0.8), top, 1e-10);
}

test "linear cant interpolates lift and rail height difference across a clothoid" {
    const text = @import("../testing/step_fixture.zig").document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCDIRECTION((1.,0.));",
        "#4=IFCVECTOR(#3,1.);",
        "#5=IFCLINE(#1,#4);",
        "#6=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(20.),#5);",
        "#7=IFCCOMPOSITECURVE((#6),.F.);",
        "#8=IFCGRADIENTCURVE((#6),.F.,#7,$);",
        "#9=IFCCLOTHOID(#2,100.);",
        "#10=IFCCARTESIANPOINT((0.,0.,0.));",
        "#11=IFCDIRECTION((1.,0.01,0.));",
        "#12=IFCDIRECTION((0.,0.,1.));",
        "#13=IFCAXIS2PLACEMENT3D(#10,#12,#11);",
        "#14=IFCCURVESEGMENT(.CONTINUOUS.,#13,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#9);",
        "#15=IFCCARTESIANPOINT((10.,0.1,0.));",
        "#16=IFCDIRECTION((0.,0.2,0.9797958971132712));",
        "#17=IFCDIRECTION((1.,0.,0.));",
        "#18=IFCAXIS2PLACEMENT3D(#15,#16,#17);",
        "#19=IFCCURVESEGMENT(.DISCONTINUOUS.,#18,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#5);",
        "#20=IFCSEGMENTEDREFERENCECURVE((#14,#19),.F.,#8,$);",
        "#21=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#20);",
        "#22=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(20.),$,$,$,#20);",
        "#23=IFCAXIS2PLACEMENTLINEAR(#21,$,$);",
        "#24=IFCAXIS2PLACEMENTLINEAR(#22,$,$);",
        "#25=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.2);",
        "#26=IFCSECTIONEDSOLIDHORIZONTAL(#20,(#25,#25),(#23,#24));",
        "#27=IFCSEGMENTEDREFERENCECURVE((#14),.F.,#8,$);",
        "#28=IFCCLOTHOID(#2,-100.);",
        "#29=IFCCURVESEGMENT(.CONTINUOUS.,#13,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#28);",
        "#30=IFCSEGMENTEDREFERENCECURVE((#29,#19),.F.,#8,$);",
        "#31=IFCDIRECTION((1.,100.,0.));",
        "#32=IFCAXIS2PLACEMENT3D(#10,#12,#31);",
        "#33=IFCCURVESEGMENT(.CONTINUOUS.,#32,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#9);",
        "#34=IFCSEGMENTEDREFERENCECURVE((#33,#19),.F.,#8,$);",
        "#35=IFCDIRECTION((0.,1.));",
        "#36=IFCAXIS2PLACEMENT2D(#1,#35);",
        "#37=IFCCLOTHOID(#36,100.);",
        "#38=IFCCURVESEGMENT(.CONTINUOUS.,#13,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#37);",
        "#39=IFCSEGMENTEDREFERENCECURVE((#38,#19),.F.,#8,$);",
        "#40=IFCCURVESEGMENT(.DISCONTINUOUS.,#13,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#9);",
        "#41=IFCSEGMENTEDREFERENCECURVE((#40,#19),.F.,#8,$);",
        "#42=IFCAXIS2PLACEMENT3D(#10,#16,#11);",
        "#43=IFCCURVESEGMENT(.CONTINUOUS.,#42,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#9);",
        "#44=IFCSEGMENTEDREFERENCECURVE((#43,#19),.F.,#8,$);",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "linear-cant.ifc");
    defer file.deinit();
    const mid = axis.curveFrame(&file, file.byId(20).?, 5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.05), mid.m[11], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), mid.m[6], 1e-12);
    try std.testing.expect(mid.isRigid());
    for ([_]u64{ 27, 30, 34, 39, 41 }) |id| {
        try std.testing.expect(axis.curveFrame(&file, file.byId(id).?, 5) == null);
    }
    const rolled = axis.curveFrame(&file, file.byId(44).?, 5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), rolled.m[6], 1e-12);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const solid = try buildTest(&file, arena.allocator(), file.byId(26).?, null);
    try std.testing.expect(solid.verts.len > 12);
    try std.testing.expectEqual(2 * solid.verts.len - 4, solid.tris.len);
}

test "map-coordinate alignment bend, 6-decimal cant lift, IfcLine cant interpolation, and polynomial constant terms (#264, #114, #115, #153)" {
    const fixture = @import("../testing/step_fixture.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // #264: bend 0.05 m after start at map coordinates (500000, 6000000, 100) must not drop the bend ring.
    const bend_text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCDIRECTION((1.,0.));",
        "#3=IFCVECTOR(#2,1.);",
        "#4=IFCLINE(#1,#3);",
        "#5=IFCCARTESIANPOINT((500000.,6000000.));",
        "#6=IFCAXIS2PLACEMENT2D(#5,#2);",
        "#7=IFCCURVESEGMENT(.CONTINUOUS.,#6,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#4);",
        "#8=IFCCARTESIANPOINT((500010.,6000000.));",
        "#9=IFCDIRECTION((0.9987502603949663,0.04997916927067833));",
        "#10=IFCAXIS2PLACEMENT2D(#8,#9);",
        "#11=IFCCURVESEGMENT(.DISCONTINUOUS.,#10,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#4);",
        "#12=IFCCOMPOSITECURVE((#7,#11),.F.);",
        "#13=IFCCARTESIANPOINT((0.,100.));",
        "#14=IFCAXIS2PLACEMENT2D(#13,#2);",
        "#15=IFCCURVESEGMENT(.DISCONTINUOUS.,#14,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(20.),#4);",
        "#16=IFCGRADIENTCURVE((#15),.F.,#12,$);",
        "#17=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(9.95),$,$,$,#16);",
        "#18=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(15.),$,$,$,#16);",
        "#19=IFCAXIS2PLACEMENTLINEAR(#17,$,$);",
        "#20=IFCAXIS2PLACEMENTLINEAR(#18,$,$);",
        "#21=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.4,0.2);",
        "#22=IFCSECTIONEDSOLIDHORIZONTAL(#16,(#21,#21),(#19,#20));",
    });
    var bend_file = try parser.parseBytes(std.testing.allocator, bend_text, "bend264.ifc");
    defer bend_file.deinit();
    const bend_solid = try buildTest(&bend_file, a, bend_file.byId(22).?, null);
    try std.testing.expect(bend_solid.verts.len >= 12);

    // Near-start bend 1e-6 m before the breakpoint must still preserve the bend ring.
    const bend_close_text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCDIRECTION((1.,0.));",
        "#3=IFCVECTOR(#2,1.);",
        "#4=IFCLINE(#1,#3);",
        "#5=IFCCARTESIANPOINT((500000.,6000000.));",
        "#6=IFCAXIS2PLACEMENT2D(#5,#2);",
        "#7=IFCCURVESEGMENT(.CONTINUOUS.,#6,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#4);",
        "#8=IFCCARTESIANPOINT((500010.,6000000.));",
        "#9=IFCDIRECTION((0.9987502603949663,0.04997916927067833));",
        "#10=IFCAXIS2PLACEMENT2D(#8,#9);",
        "#11=IFCCURVESEGMENT(.DISCONTINUOUS.,#10,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#4);",
        "#12=IFCCOMPOSITECURVE((#7,#11),.F.);",
        "#13=IFCCARTESIANPOINT((0.,100.));",
        "#14=IFCAXIS2PLACEMENT2D(#13,#2);",
        "#15=IFCCURVESEGMENT(.DISCONTINUOUS.,#14,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(20.),#4);",
        "#16=IFCGRADIENTCURVE((#15),.F.,#12,$);",
        "#17=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(9.999999),$,$,$,#16);",
        "#18=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(15.),$,$,$,#16);",
        "#19=IFCAXIS2PLACEMENTLINEAR(#17,$,$);",
        "#20=IFCAXIS2PLACEMENTLINEAR(#18,$,$);",
        "#21=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.4,0.2);",
        "#22=IFCSECTIONEDSOLIDHORIZONTAL(#16,(#21,#21),(#19,#20));",
    });
    var bend_close_file = try parser.parseBytes(std.testing.allocator, bend_close_text, "bend264-close.ifc");
    defer bend_close_file.deinit();
    const bend_close_solid = try buildTest(&bend_close_file, a, bend_close_file.byId(22).?, null);
    try std.testing.expect(bend_close_solid.verts.len >= 12);

    // #114: 6-decimal clothoid cant lift & direction tolerance.
    const cant114_text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCDIRECTION((1.,0.));",
        "#4=IFCVECTOR(#3,1.);",
        "#5=IFCLINE(#1,#4);",
        "#6=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(20.),#5);",
        "#7=IFCCOMPOSITECURVE((#6),.F.);",
        "#8=IFCGRADIENTCURVE((#6),.F.,#7,$);",
        "#9=IFCCLOTHOID(#2,100.);",
        "#10=IFCCARTESIANPOINT((0.,0.,0.));",
        "#11=IFCDIRECTION((1.,0.009999,0.));",
        "#12=IFCDIRECTION((0.,0.,1.));",
        "#13=IFCAXIS2PLACEMENT3D(#10,#12,#11);",
        "#14=IFCCURVESEGMENT(.CONTINUOUS.,#13,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#9);",
        "#15=IFCCARTESIANPOINT((10.000001,0.100001,0.));",
        "#16=IFCDIRECTION((0.,0.2,0.979796));",
        "#17=IFCDIRECTION((1.,0.,0.));",
        "#18=IFCAXIS2PLACEMENT3D(#15,#16,#17);",
        "#19=IFCCURVESEGMENT(.DISCONTINUOUS.,#18,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#5);",
        "#20=IFCSEGMENTEDREFERENCECURVE((#14,#19),.F.,#8,$);",
    });
    var file114 = try parser.parseBytes(std.testing.allocator, cant114_text, "cant114.ifc");
    defer file114.deinit();
    const mid114 = axis.curveFrame(&file114, file114.byId(20).?, 5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), mid114.m[6], 1e-4);
    const join114 = axis.curveFrame(&file114, file114.byId(20).?, 10.0000005).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), join114.m[6], 1e-4);

    // #115: IfcLine parent curve with continuous transition interpolates roll and lift linearly.
    const cant115_text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCDIRECTION((1.,0.));",
        "#4=IFCVECTOR(#3,1.);",
        "#5=IFCLINE(#1,#4);",
        "#6=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(20.),#5);",
        "#7=IFCCOMPOSITECURVE((#6),.F.);",
        "#8=IFCGRADIENTCURVE((#6),.F.,#7,$);",
        "#10=IFCCARTESIANPOINT((0.,0.,0.));",
        "#11=IFCDIRECTION((1.,0.006,0.));",
        "#12=IFCDIRECTION((0.,0.,1.));",
        "#13=IFCAXIS2PLACEMENT3D(#10,#12,#11);",
        "#14=IFCCURVESEGMENT(.CONTINUOUS.,#13,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#5);",
        "#15=IFCCARTESIANPOINT((10.,0.06,0.));",
        "#16=IFCDIRECTION((0.,0.12,0.9927738916792685));",
        "#17=IFCDIRECTION((1.,0.,0.));",
        "#18=IFCAXIS2PLACEMENT3D(#15,#16,#17);",
        "#19=IFCCURVESEGMENT(.DISCONTINUOUS.,#18,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#5);",
        "#20=IFCSEGMENTEDREFERENCECURVE((#14,#19),.F.,#8,$);",
    });
    var file115 = try parser.parseBytes(std.testing.allocator, cant115_text, "cant115.ifc");
    defer file115.deinit();
    const mid115 = axis.curveFrame(&file115, file115.byId(20).?, 5).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.03), mid115.m[11], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.06), mid115.m[6], 1e-12);

    // Constant-cant continuous IfcLine join with 1e-6 station tolerance covers interior join interval.
    const cant_const_text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCDIRECTION((1.,0.));",
        "#4=IFCVECTOR(#3,1.);",
        "#5=IFCLINE(#1,#4);",
        "#6=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(20.),#5);",
        "#7=IFCCOMPOSITECURVE((#6),.F.);",
        "#8=IFCGRADIENTCURVE((#6),.F.,#7,$);",
        "#10=IFCCARTESIANPOINT((0.,0.,0.));",
        "#11=IFCDIRECTION((1.,0.,0.));",
        "#12=IFCDIRECTION((0.,0.,1.));",
        "#13=IFCAXIS2PLACEMENT3D(#10,#12,#11);",
        "#14=IFCCURVESEGMENT(.CONTINUOUS.,#13,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#5);",
        "#15=IFCCARTESIANPOINT((10.000001,0.,0.));",
        "#18=IFCAXIS2PLACEMENT3D(#15,#12,#11);",
        "#19=IFCCURVESEGMENT(.DISCONTINUOUS.,#18,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#5);",
        "#20=IFCSEGMENTEDREFERENCECURVE((#14,#19),.F.,#8,$);",
    });
    var file_const = try parser.parseBytes(std.testing.allocator, cant_const_text, "cant-const.ifc");
    defer file_const.deinit();
    const join_const = axis.curveFrame(&file_const, file_const.byId(20).?, 10.0000005).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0), join_const.m[6], 1e-12);

    // #153: IfcPolynomialCurve with non-zero constant term y[0] = 10.0 produces identical crest.
    const poly153_text = fixture.document("IFC4X3_ADD2", &.{
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCDIRECTION((1.,0.));",
        "#4=IFCVECTOR(#3,1.);",
        "#5=IFCLINE(#1,#4);",
        "#6=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(50.),#5);",
        "#7=IFCCOMPOSITECURVE((#6),.F.);",
        "#8=IFCPOLYNOMIALCURVE(#2,(0.,1.),(10.,0.02,-0.0004),$);",
        "#9=IFCDIRECTION((1.,0.02));",
        "#10=IFCAXIS2PLACEMENT2D(#1,#9);",
        "#11=IFCCURVESEGMENT(.CONTINUOUS.,#10,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(50.0033331333619),#8);",
        "#12=IFCGRADIENTCURVE((#11),.F.,#7,$);",
    });
    var file153 = try parser.parseBytes(std.testing.allocator, poly153_text, "poly153.ifc");
    defer file153.deinit();
    const crest153 = axis.curveFrame(&file153, file153.byId(12).?, 25).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), crest153.m[11], 1e-10);
}

test "cant-rolling sectioned solid alternates quad diagonals for accurate volume (#280)" {
    const fixture = @import("../testing/step_fixture.zig");
    const closed_mesh = @import("../testing/closed_mesh.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, []const u8 };
    // Roll linearly from 0 to +20 deg and -20 deg over 5 m along a straight alignment.
    inline for ([_]Case{
        .{ "0.03420201433256687", "0.17101007166283435", "0.3420201433256687" },
        .{ "-0.03420201433256687", "-0.17101007166283435", "-0.3420201433256687" },
    }) |case| {
        const text = comptime fixture.document("IFC4X3_ADD2", &.{
            "#1=IFCCARTESIANPOINT((0.,0.));",
            "#2=IFCAXIS2PLACEMENT2D(#1,$);",
            "#3=IFCDIRECTION((1.,0.));",
            "#4=IFCVECTOR(#3,1.);",
            "#5=IFCLINE(#1,#4);",
            "#6=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#5);",
            "#7=IFCCOMPOSITECURVE((#6),.F.);",
            "#8=IFCGRADIENTCURVE((#6),.F.,#7,$);",
            "#10=IFCCARTESIANPOINT((0.,0.,0.));",
            "#11=IFCDIRECTION((1.," ++ case[0] ++ ",0.));",
            "#12=IFCDIRECTION((0.,0.,1.));",
            "#13=IFCAXIS2PLACEMENT3D(#10,#12,#11);",
            "#14=IFCCURVESEGMENT(.CONTINUOUS.,#13,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#5);",
            "#15=IFCCARTESIANPOINT((5.," ++ case[1] ++ ",0.));",
            "#16=IFCDIRECTION((0.," ++ case[2] ++ ",0.9396926207859084));",
            "#17=IFCDIRECTION((1.,0.,0.));",
            "#18=IFCAXIS2PLACEMENT3D(#15,#16,#17);",
            "#19=IFCCURVESEGMENT(.DISCONTINUOUS.,#18,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#5);",
            "#20=IFCSEGMENTEDREFERENCECURVE((#14,#19),.F.,#8,$);",
            "#21=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#20);",
            "#22=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#20);",
            "#23=IFCAXIS2PLACEMENTLINEAR(#21,$,$);",
            "#24=IFCAXIS2PLACEMENTLINEAR(#22,$,$);",
            "#25=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.2);",
            "#26=IFCSECTIONEDSOLIDHORIZONTAL(#20,(#25,#25),(#23,#24));",
            "#27=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,1.,0.2,0.01,$,$);",
            "#28=IFCSECTIONEDSOLIDHORIZONTAL(#20,(#27,#27),(#23,#24));",
        });
        var file = try parser.parseBytes(std.testing.allocator, text, "cant-twist.ifc");
        defer file.deinit();
        const solid = try buildTest(&file, a, file.byId(26).?, .{ .chord_error = 5e-5, .max_angle = 0.35, .max_segments = 4096 });
        const metrics = try closed_mesh.measure(a, solid);
        try std.testing.expectEqual(2 * solid.verts.len - 4, solid.tris.len);
        try std.testing.expectApproxEqRel(@as(f64, 5.0 * 1.0 * 0.2), metrics.volume, 2e-4);

        // Hollow 1.0 x 0.2 m, 0.01 m wall cant-rolling solid keeps parallel walls
        // without triggering wall_check crossings or losing volume accuracy.
        const hollow = try buildTest(&file, a, file.byId(28).?, .{ .chord_error = 5e-5, .max_angle = 0.35, .max_segments = 4096 });
        const hollow_metrics = try closed_mesh.measure(a, hollow);
        try std.testing.expectEqual(@as(usize, 136), hollow.verts.len);
        try std.testing.expectEqual(@as(usize, 272), hollow.tris.len);
        try std.testing.expectApproxEqRel(@as(f64, 5.0 * (1.0 * 0.2 - 0.98 * 0.18)), hollow_metrics.volume, 2e-4);
    }
}
