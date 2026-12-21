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

const Section = struct {
    station: f64,
    ring: []P,

    fn init(file: *const parser.IfcFile, a: A, curve: Entity, position: Entity, profile: Entity, quality: ?Quality) !Section {
        if (!position.isType("IFCAXIS2PLACEMENTLINEAR")) return error.MalformedGeometry;
        // Explicit section axes and offsets need a different interpolation.
        for (1..3) |i| if ((position.valueAt(i) orelse return error.MalformedGeometry) != .omitted) return error.UnsupportedEntity;
        const expr = file.refAt(position, 0) orelse return error.MalformedGeometry;
        if (!expr.isType("IFCPOINTBYDISTANCEEXPRESSION") or expr.refIdAt(4) != curve.id) return error.UnsupportedEntity;
        for (1..4) |i| if ((expr.valueAt(i) orelse return error.MalformedGeometry) != .omitted) return error.UnsupportedEntity;
        const station = axis.length(expr, 0) orelse return error.UnsupportedEntity;

        // Sample the profile before its derivation: sections derived from one
        // parent at different scales then keep matching points.
        const source = mapping.profileSource(file, profile, null) orelse return error.UnsupportedEntity;
        if (mapping.profileHasVoids(file, source.base)) return error.UnsupportedEntity;
        const rings = try mapping.taperedProfileRings(file, a, source.base, quality);
        const ring = rings[0];
        if (ring.len < 3) return error.MalformedGeometry;
        // A finely sampled section loses this item, not the whole model.
        if (ring.len > 256) return error.UnsupportedEntity;
        for (ring) |*p| {
            const point = source.operator.transformPoint(.{ p[0], p[1], 0 });
            if (!std.math.isFinite(point[0]) or !std.math.isFinite(point[1])) return error.MalformedGeometry;
            p.* = point[0..2].*;
        }
        _ = try mesh.requireSimpleLoop(ring);
        var area: f64 = 0;
        for (ring, 0..) |p, i| {
            const q = ring[(i + 1) % ring.len];
            area += (p[0] - ring[0][0]) * (q[1] - ring[0][1]) - (q[0] - ring[0][0]) * (p[1] - ring[0][1]);
        }
        if (area == 0 or !std.math.isFinite(area)) return error.MalformedGeometry;
        if (area < 0) std.mem.reverse(P, ring);
        return .{ .station = station, .ring = ring };
    }
};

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

    fn addRing(self: *Loft, ring: []const P, basis: Frame) !void {
        if (self.vertices.items.len > max_vertices - ring.len) return error.GeometryTooLarge;
        const points = try self.vertices.addManyAsSlice(self.a, ring.len);
        for (points, ring) |*point, p| point.* = basis.transformPoint(.{ 0, p[0], p[1] });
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
            const ring = try self.a.alloc(P, left.ring.len);
            for (ring, left.ring, right.ring) |*v, p, q| v.* = .{ p[0] + fraction * (q[0] - p[0]), p[1] + fraction * (q[1] - p[1]) };
            const next = Section{ .station = station, .ring = ring };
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
            for (left.ring, right.ring) |p, q| {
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
                const ring = try self.a.alloc(P, left.ring.len);
                for (ring, left.ring, right.ring) |*v, p, q| v.* = .{ (p[0] + q[0]) * 0.5, (p[1] + q[1]) * 0.5 };
                const middle = Section{ .ring = ring, .station = mid };
                try self.span(left, middle, lf, mf, depth + 1);
                return self.span(middle, right, mf, rf, depth + 1);
            }
            // A section that reaches through the bend's centre folds back.
            if (folded) return error.UnsupportedEntity;
        }
        const limit: usize = if (self.quality) |q| q.max_segments else 4096;
        if (self.segments == limit) return error.GeometryTooLarge;
        try self.addRing(right.ring, rf);
        if (self.steps_per_unit == 0) {
            self.segments += 1;
            return;
        }
        const n = right.ring.len;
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
    var loft = Loft{ .a = a, .file = file, .curve = curve, .quality = quality, .chord = chord };
    var fans: std.ArrayListUnmanaged(u16) = .empty;
    var pending = try breakpoints(file, a, curve);
    var prev: Section = undefined;
    var previous_frame: Frame = undefined;
    var first_frame: Frame = undefined;
    for (profiles, positions, 0..) |p, pos, i| {
        const profile = file.byId(p.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        const placement = file.byId(pos.value.asRef() orelse return error.MalformedGeometry) orelse return error.MalformedGeometry;
        var current = try Section.init(file, a, curve, placement, profile, quality);
        if (i != 0 and prev.ring.len != current.ring.len) return error.UnsupportedEntity;
        // Some exporters place the last section beyond the bounded line.
        // End the solid at the directrix endpoint, interpolating the profile.
        if (current.station > limit) {
            if (i == 0 or i + 1 != profiles.len or prev.station >= limit) return error.MalformedGeometry;
            const t = (limit - prev.station) / (current.station - prev.station);
            for (prev.ring, current.ring) |u, *v| v.* = .{ u[0] + t * (v[0] - u[0]), u[1] + t * (v[1] - u[1]) };
            current.station = limit;
        }
        const frame = try loft.frame(current.station);
        if (i == 0) {
            first_frame = frame;
            try loft.addRing(current.ring, frame);
        } else {
            if (prev.station >= current.station) return error.MalformedGeometry;
            var edges: [256]u8 = undefined;
            var count: usize = 0;
            var warp: f64 = 0;
            // Joining reordered or opposing edges can twist a loft closed.
            for (prev.ring, current.ring, 0..) |u, v, j| {
                const k = (j + 1) % prev.ring.len;
                const p1 = prev.ring[k];
                const p2 = current.ring[k];
                const dot = (p1[0] - u[0]) * (p2[0] - v[0]) + (p1[1] - u[1]) * (p2[1] - v[1]);
                if (dot <= 0) return error.UnsupportedEntity;
                const turn = (p1[0] - u[0]) * (p2[1] - v[1]) - (p1[1] - u[1]) * (p2[0] - v[0]);
                if (@abs(turn) > 1e-10 * dot) {
                    edges[count] = @intCast(j);
                    count += 1;
                    // Component of the edge change normal to the mean edge.
                    const mean = P{ (p1[0] - u[0]) + (p2[0] - v[0]), (p1[1] - u[1]) + (p2[1] - v[1]) };
                    warp = @max(warp, 2 * @abs(turn) / vec.length2(mean));
                }
            }
            // A centre fan on a bilinear patch limits normal error to
            // 1/16 of the mixed coefficient. Parallel profiles skip this.
            if (count > 0 and chord == 0)
                chord = if (quality) |q| q.chord_error orelse return error.MalformedGeometry else 0.0005 / units.resolveLength(file).scale_to_metres;
            loft.steps_per_unit = if (count > 0) warp / (16 * chord * (current.station - prev.station)) else 0;
            const start = loft.vertices.items.len - prev.ring.len;
            try loft.interval(prev, current, previous_frame, frame, &pending);
            if (count > 0) {
                const end = loft.vertices.items.len - prev.ring.len;
                const extra = count * ((end - start) / prev.ring.len);
                if (loft.vertices.items.len + fans.items.len + extra > max_vertices) return error.GeometryTooLarge;
                try fans.ensureUnusedCapacity(a, extra);
                var base = start;
                while (base < end) : (base += prev.ring.len)
                    for (edges[0..count]) |j| fans.appendAssumeCapacity(@intCast(base + j));
            }
        }
        prev = current;
        previous_frame = frame;
    }
    if (loft.vertices.items.len + fans.items.len > max_vertices) return error.GeometryTooLarge;
    try loft.vertices.ensureUnusedCapacity(a, fans.items.len);
    const vertices = loft.vertices.items;
    const n = prev.ring.len;
    var triangles: std.ArrayListUnmanaged([3]u32) = .empty;
    try triangles.ensureTotalCapacity(a, 2 * (vertices.len + fans.items.len) - 4);
    for ([_]Frame{ first_frame, previous_frame }, 0..) |basis, end| {
        const offset = if (end == 0) 0 else vertices.len - n;
        const cap = try mesh.triangulateLoop(a, vertices[offset..][0..n], basis.transformVec(.{ 1, 0, 0 }));
        if (cap.len != n - 2) return error.MalformedGeometry;
        const base: u32 = @intCast(offset);
        for (cap) |tri| triangles.appendAssumeCapacity(if (end == 0)
            .{ tri[0], tri[2], tri[1] }
        else
            .{ base + tri[0], base + tri[1], base + tri[2] });
    }
    const width: u32 = @intCast(n);
    var next: usize = 0;
    for (0..vertices.len - n) |i| {
        const j: u32 = @intCast(i);
        const k = if ((j + 1) % width == 0) j + 1 - width else j + 1;
        if (next < fans.items.len and fans.items[next] == j) {
            // Choosing either diagonal biases the signed volume of a
            // twisted side. The bilinear centre gives their exact mean.
            next += 1;
            const center: u32 = @intCast(loft.vertices.items.len);
            const d1 = vec.add(vertices[j], vertices[k + width]);
            const d2 = vec.add(vertices[k], vertices[j + width]);
            loft.vertices.appendAssumeCapacity(vec.scale(vec.add(d1, d2), 0.25));
            triangles.appendSliceAssumeCapacity(&.{ .{ j, k, center }, .{ k, k + width, center }, .{ k + width, j + width, center }, .{ j + width, j, center } });
        } else {
            triangles.appendAssumeCapacity(.{ j, k, k + width });
            triangles.appendAssumeCapacity(.{ j, k + width, j + width });
        }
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

test "section sweep takes rolled, conic and mirrored profiles but no voids" {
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
        "#24=IFCSECTIONEDSOLIDHORIZONTAL(#3,(#10,#15),(#6,#7));",
    });
    var file = try parser.parseBytes(std.testing.allocator, text, "profiles.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const quality = Quality{ .chord_error = 1e-3, .max_angle = 0.1, .max_segments = 4096 };
    for ([_]u64{ 20, 21, 22 }, [_]f64{ 2.24, 2.24, 8 * std.math.pi }) |id, expected| {
        const solid = try build(&file, a, file.byId(id).?, quality);
        var volume: f64 = 0;
        for (solid.tris) |t| volume += vec.dot(solid.verts[t[0]], vec.cross(solid.verts[t[1]], solid.verts[t[2]])) / 6;
        try std.testing.expectApproxEqRel(expected, volume, 2e-3);
    }
    for ([_]u64{ 23, 24 }) |id| try std.testing.expectError(error.UnsupportedEntity, build(&file, a, file.byId(id).?, quality));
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
