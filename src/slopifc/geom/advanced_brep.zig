//! Read an advanced shell once in its local frame. Both faces of a shared
//! edge reuse exactly the same samples, in opposite traversal order.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const tax = @import("taxonomy.zig");
const curve_quality = @import("curve_quality.zig");
const trimmed = @import("trimmed_surface.zig");
const Rulings = @import("advanced_ruling.zig").Rulings;
const Work = @import("work.zig").Work;
const Corrections = @import("advanced_intersection.zig").Corrections;
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const entity = @import("../parser/entity_instance.zig");
const Entity = entity.EntityInstance;
const A = std.mem.Allocator;
const V = tax.Point3;
const Error = mapping.Error;
const malformed = error.MalformedGeometry;
pub const max_samples = 1 << 20;

const Edge = struct {
    start: u32,
    end: u32,
    first: u32,
    count: u32,
    uses: u8 = 0,
    curve_id: u64 = 0,
    forward: bool = true,
    corrected: bool = false,
    params: ?[]const f64 = null,
};

/// One end of an edge. A correction moves the vertex, and nothing else: only a
/// curve that ends at that vertex may still end where it was authored.
pub const End = struct {
    at: V,
    authored: V,

    pub fn init(p: V) End {
        return .{ .at = p, .authored = p };
    }

    pub fn corrected(self: End) bool {
        return !std.mem.eql(f64, &self.at, &self.authored);
    }

    pub fn fits(self: End, p: V, tolerance: f64) bool {
        return vec.distance(p, self.at) <= tolerance or vec.distance(p, self.authored) <= tolerance;
    }

    /// The place of the vertex that lies on an infinite line, if either does.
    fn onLine(self: End, origin: V, direction: V, tolerance: f64) ?V {
        for ([_]V{ self.at, self.authored }) |p| {
            if (vec.length(vec.cross(vec.sub(p, origin), direction)) <= tolerance) return p;
        }
        return null;
    }

    /// The line was authored through a vertex that a correction has moved.
    fn anchors(self: End, origin: V, direction: V, tolerance: f64) bool {
        return self.corrected() and vec.length(vec.cross(vec.sub(self.authored, origin), direction)) <= tolerance;
    }
};

/// A group verified by the strict reader. Indices are in file order, with
/// the bounds of all faces in the group concatenated.
pub const Join = struct { first: u64, count: usize, outer: usize };
pub const Joins = struct { allocator: A, groups: std.ArrayList(Join) = .empty };

pub const Context = struct {
    joins: ?*Joins = null,
    file: *const IfcFile,
    alloc: A,
    /// The surface or edge curve at hand. A failure names it.
    at: u64 = 0,
    /// Leave room for the mesh that a display preparation builds next.
    display: bool = false,
    work: *Work,
    quality: ?curve_quality.Resolved,
    planar_precision: f64 = 0,
    /// A display repair: accept trims that only approximate their surface.
    approximate: bool = false,
    /// Accept IfcFaceSurface alongside IfcAdvancedFace and allow open/shared edges.
    surface_model: bool = false,
    corrections: ?*const Corrections = null,
    verts: std.ArrayListUnmanaged(V) = .empty,
    tris: std.ArrayListUnmanaged([3]u32) = .empty,
    vertices: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    edges: std.AutoHashMapUnmanaged(u64, Edge) = .empty,
    /// The buffers of the last trimmed face, for the next one.
    spare: ?trimmed.Face = null,
    rulings: Rulings = .{},

    /// Start again with fresh work, but in the same memory: the arena below
    /// may not take any back.
    pub fn coarsen(ctx: *Context) bool {
        const q = ctx.quality orelse return false;
        const chord = q.chord_error orelse return false;
        if (!std.math.isFinite(4 * chord) or ctx.work.cancelled()) return false;
        ctx.quality.?.chord_error = 4 * chord;
        ctx.rulings.reset();
        ctx.work.* = .{ .cancellation = ctx.work.cancellation };
        inline for (.{ "verts", "tris", "vertices", "edges" }) |name| @field(ctx, name).clearRetainingCapacity();
        return true;
    }

    pub fn corners(ctx: *const Context, ids: []const u32) [2]V {
        var min: V = @splat(std.math.inf(f64));
        var max: V = @splat(-std.math.inf(f64));
        for (ids) |id| for (&min, &max, ctx.verts.items[id]) |*lo, *hi, x| {
            lo.* = @min(lo.*, x);
            hi.* = @max(hi.*, x);
        };
        return .{ min, max };
    }

    /// How far the boundary of a face may lie from its surface, here one of
    /// the given radius. Exporters approximate intersection curves with
    /// splines that run off the surface. Neighbours share those samples, so
    /// they stay in place. Only a display repair accepts them, and none
    /// accepts a boundary of a different surface.
    pub fn roundTolerance(ctx: *const Context, ids: []const u32, radius: f64) f64 {
        if (ctx.approximate) return radius * 0.02;
        const box = ctx.corners(ids);
        return mapping.sourceTolerance(ctx.file, &box, @min(radius, vec.distance(box[0], box[1])));
    }

    fn vertex(ctx: *Context, id: u64) Error!u32 {
        const slot = try ctx.vertices.getOrPut(ctx.alloc, id);
        if (slot.found_existing) return slot.value_ptr.*;
        const point = ctx.file.byId(id) orelse return malformed;
        if (!point.isType("IFCVERTEXPOINT")) return malformed;
        const p = mapping.strictCurvePoint(ctx.file, point.valueAt(0) orelse return malformed) catch return malformed;
        if (ctx.verts.items.len >= max_samples) return error.GeometryTooLarge;
        slot.value_ptr.* = @intCast(ctx.verts.items.len);
        const resolved = if (ctx.corrections) |map| map.positions.get(id) orelse p else p;
        try ctx.verts.append(ctx.alloc, resolved);
        return slot.value_ptr.*;
    }

    fn sampleEdgeOnce(ctx: *Context, id: u64) Error!*Edge {
        if (ctx.edges.getPtr(id)) |existing| return existing;
        const e = ctx.file.byId(id) orelse return malformed;
        const surface = ctx.at;
        ctx.at = e.id;
        if (!e.isType("IFCEDGECURVE")) return error.UnsupportedEntity;
        const start_id = e.refIdAt(0) orelse return malformed;
        const end_id = e.refIdAt(1) orelse return malformed;
        const start = try ctx.vertex(start_id);
        const end = try ctx.vertex(end_id);
        const curve = ctx.file.refAt(e, 2) orelse return malformed;
        const sense = try flag(e, 3);
        const from_end = try ctx.endAt(start_id, start);
        const to_end = try ctx.endAt(end_id, end);
        const first = ctx.verts.items.len;
        ctx.at = curve.id;
        var resolved_curve_id: u64 = curve.id;
        var resolved_forward: bool = sense;
        var params: ?[]const f64 = null;
        try ctx.sampleTracked(curve, from_end, to_end, sense, start == end, &resolved_curve_id, &resolved_forward, &params);
        ctx.at = surface;
        if (ctx.verts.items.len > max_samples) return error.GeometryTooLarge;
        try ctx.edges.put(ctx.alloc, id, .{
            .start = start,
            .end = end,
            .first = @intCast(first),
            .count = @intCast(ctx.verts.items.len - first),
            .curve_id = resolved_curve_id,
            .forward = resolved_forward,
            .corrected = from_end.corrected() or to_end.corrected(),
            .params = params,
        });
        return ctx.edges.getPtr(id).?;
    }

    fn edge(ctx: *Context, id: u64) Error!Edge {
        const e = try ctx.sampleEdgeOnce(id);
        if (!ctx.surface_model and e.uses >= 2) return malformed;
        e.uses +|= 1;
        return e.*;
    }

    fn endAt(ctx: *Context, id: u64, index: u32) Error!End {
        var result = End.init(ctx.verts.items[index]);
        if (ctx.corrections) |map| if (map.positions.contains(id)) {
            const point = ctx.file.byId(id) orelse return malformed;
            result.authored = mapping.strictCurvePoint(ctx.file, point.valueAt(0) orelse return malformed) catch return malformed;
        };
        return result;
    }

    pub fn sample(ctx: *Context, original: Entity, from_end: End, to_end: End, sense: bool, closed: bool) Error!void {
        return ctx.sampleTracked(original, from_end, to_end, sense, closed, null, null, null);
    }

    fn sampleTracked(
        ctx: *Context,
        original: Entity,
        from_end: End,
        to_end: End,
        sense: bool,
        closed: bool,
        resolved_curve_id: ?*u64,
        resolved_forward: ?*bool,
        out_params: ?*?[]const f64,
    ) Error!void {
        var curve = original;
        var forward = sense;
        const start = from_end.at;
        const end = to_end.at;
        if (curve.isType("IFCTRIMMEDCURVE")) {
            const from = try trimPoint(ctx.file, curve, 1);
            const to = try trimPoint(ctx.file, curve, 2);
            const tol = 1e-7 * @max(1, vec.distance(start, end));
            if (!from_end.fits(if (sense) from else to, tol) or !to_end.fits(if (sense) to else from, tol)) return malformed;
            forward = sense == try flag(curve, 3);
            curve = ctx.file.refAt(curve, 0) orelse return malformed;
        }
        if (resolved_curve_id) |ptr| ptr.* = curve.id;
        if (resolved_forward) |ptr| ptr.* = forward;
        if (curve.isType("IFCLINE")) {
            // The topological vertices bound an infinite straight line.
            const origin = mapping.strictCurvePoint(ctx.file, curve.valueAt(0) orelse return malformed) catch return malformed;
            const tangent = ctx.file.refAt(curve, 1) orelse return malformed;
            if (!tangent.isType("IFCVECTOR") or !(try number(tangent, 1) > 0)) return malformed;
            const u = mapping.strictPlacementDirection(ctx.file, tangent, 0, 3, @splat(0)) orelse return malformed;
            const delta = vec.sub(end, start);
            const along = vec.dot(delta, u);
            if (!std.math.isFinite(along) or along == 0 or (along > 0) != forward) return malformed;
            const length = vec.length(delta);
            const tol = 1e-7 * @max(1, length);
            if (ctx.planar_precision > 0) {
                // Keep the topological endpoints. Both must lie on the
                // supporting line within the selected representation budget.
                if (!(ctx.planar_precision <= length * 0.01 and
                    vec.length(vec.cross(vec.sub(start, origin), u)) <= ctx.planar_precision and
                    vec.length(vec.cross(vec.sub(end, origin), u)) <= ctx.planar_precision)) return malformed;
                return;
            }
            if (from_end.onLine(origin, u, tol)) |p| if (to_end.onLine(p, u, tol) != null) return;
            // A line through the authored place of a moved vertex moves with
            // it. Its direction must still join both corrected vertices.
            if (!from_end.anchors(origin, u, tol) and !to_end.anchors(origin, u, tol)) return malformed;
            if (!(vec.length(vec.cross(delta, u)) <= tol)) return malformed;
            return;
        }
        if (ctx.planar_precision > 0) return malformed;
        if (curve.isType("IFCBSPLINECURVEWITHKNOTS") or curve.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
            if (curve.id != original.id) return error.UnsupportedEntity;
            if (out_params) |ptr| {
                var ps: std.ArrayListUnmanaged(f64) = .empty;
                try @import("advanced_curved.zig").sampleWithParams(ctx, curve, from_end, to_end, forward, &ps);
                ptr.* = ps.items;
                return;
            }
            return @import("advanced_curved.zig").sample(ctx, curve, from_end, to_end, forward);
        }
        if (curve.isType("IFCPOLYLINE")) return ctx.samplePolyline(curve, from_end, to_end, forward);
        if (curve.isType("IFCELLIPSE")) return ctx.sampleEllipse(curve, start, end, forward, closed, out_params);
        if (!curve.isType("IFCCIRCLE")) return error.UnsupportedEntity;
        const frame = try placement(ctx.file, curve);
        const radius = try number(curve, 1);
        if (radius <= 0) return malformed;
        const centre = frame.transformPoint(@splat(0));
        const axis = frame.transformVec(.{ 0, 0, if (forward) 1 else -1 });
        const a = vec.sub(start, centre);
        const b = vec.sub(end, centre);
        for ([_]V{ a, b }) |p| {
            if (@abs(vec.length(p) - radius) > radius * 1e-6 or @abs(vec.dot(axis, p)) > radius * 1e-6) return malformed;
        }
        const tangent = vec.cross(axis, a);
        // The triple product of a closed edge is only mathematically zero.
        // Roundoff about a tilted axis can turn a full turn into a tiny arc.
        var span = if (closed) std.math.tau else std.math.atan2(vec.dot(b, tangent), vec.dot(a, b));
        if (span <= 0) span += std.math.tau;
        if (!std.math.isFinite(span)) return malformed;
        const n = if (ctx.quality) |q| try q.segments(radius, span, 3) else @max(3, @as(usize, @intFromFloat(@ceil(32 * span / std.math.tau))));
        try ctx.reserve(n);
        const angles: ?[]f64 = if (out_params != null) try ctx.alloc.alloc(f64, n + 1) else null;
        if (angles) |ps| {
            ps[0] = 0;
            ps[n] = span;
        }
        for (1..n) |i| {
            const angle = span * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            if (angles) |ps| ps[i] = angle;
            ctx.verts.appendAssumeCapacity(vec.add(centre, vec.add(vec.scale(a, @cos(angle)), vec.scale(tangent, @sin(angle)))));
        }
        if (out_params) |ptr| ptr.* = angles;
    }

    /// Pay for n samples of an edge and make room for them.
    fn reserve(ctx: *Context, n: usize) Error!void {
        if (n > max_samples - ctx.verts.items.len) return error.GeometryTooLarge;
        try ctx.work.spend(8 * n);
        try ctx.verts.ensureUnusedCapacity(ctx.alloc, n);
    }

    fn samplePolyline(ctx: *Context, curve: Entity, start: End, end: End, forward: bool) Error!void {
        const refs = curve.listAt(0) orelse return malformed;
        if (refs.len < 2) return malformed;
        try ctx.reserve(refs.len);
        const tol = 1e-7 * @max(1, vec.distance(start.at, end.at));
        for ([_]End{ start, end }, [_]bool{ forward, !forward }) |vertex_end, first| {
            const p = try mapping.curvePoint(ctx.file, refs[if (first) 0 else refs.len - 1].value);
            if (!vertex_end.fits(p, tol)) return malformed;
        }
        for (1..refs.len - 1) |i| {
            const p = try mapping.curvePoint(ctx.file, refs[if (forward) i else refs.len - 1 - i].value);
            ctx.verts.appendAssumeCapacity(p);
        }
    }

    fn sampleEllipse(ctx: *Context, curve: Entity, start: V, end: V, forward: bool, closed: bool, out_params: ?*?[]const f64) Error!void {
        const frame = try placement(ctx.file, curve);
        const size = [2]f64{ try number(curve, 1), try number(curve, 2) };
        if (!(size[0] > 0 and size[1] > 0)) return malformed;
        const centre = frame.transformPoint(@splat(0));
        const x = frame.transformVec(.{ 1, 0, 0 });
        const y = frame.transformVec(.{ 0, if (forward) 1 else -1, 0 });
        const major = @max(size[0], size[1]);
        const minor = @min(size[0], size[1]);
        var angles: [2]f64 = undefined;
        for ([_]V{ start, end }, &angles) |p, *angle| {
            const d = vec.sub(p, centre);
            angle.* = std.math.atan2(vec.dot(d, y) / size[1], vec.dot(d, x) / size[0]);
            const on = vec.add(vec.scale(x, size[0] * @cos(angle.*)), vec.scale(y, size[1] * @sin(angle.*)));
            if (!(vec.distance(on, d) <= major * 1e-6)) return malformed;
        }
        var span = if (closed) std.math.tau else angles[1] - angles[0];
        if (span <= 0) span += std.math.tau;
        // Equal parameter steps: the tangent turns fastest at the ends of the
        // major axis, by the ratio of the two axes.
        var n = @max(3, @as(usize, @intFromFloat(@ceil(32 * span / std.math.tau))));
        if (ctx.quality) |q| {
            n = try q.segments(major, span, 3);
            const turning = @ceil(span * major / minor / q.max_angle);
            if (!(turning <= @as(f64, @floatFromInt(q.max_segments)))) return error.GeometryTooLarge;
            n = @max(n, @as(usize, @intFromFloat(turning)));
        }
        try ctx.reserve(n);
        const params: ?[]f64 = if (out_params != null) try ctx.alloc.alloc(f64, n + 1) else null;
        if (params) |ps| {
            ps[0] = angles[0];
            ps[n] = angles[0] + span;
        }
        for (1..n) |i| {
            const angle = angles[0] + span * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            if (params) |ps| ps[i] = angle;
            ctx.verts.appendAssumeCapacity(vec.add(centre, vec.add(vec.scale(x, size[0] * @cos(angle)), vec.scale(y, size[1] * @sin(angle)))));
        }
        if (out_params) |ptr| ptr.* = params;
    }

    fn buildEdgeCurve(ctx: *Context, e: *const Edge) Error!?trimmed.EdgeCurve {
        if (e.corrected) return null;
        const curve = ctx.file.byId(e.curve_id) orelse return malformed;
        if (curve.isType("IFCLINE") or curve.isType("IFCPOLYLINE")) return .linear;
        if (curve.isType("IFCBSPLINECURVEWITHKNOTS") or curve.isType("IFCRATIONALBSPLINECURVEWITHKNOTS")) {
            if (e.params == null) return null;
            return .{ .nurbs = try @import("nurbs.zig").Curve.read(ctx.file, ctx.alloc, curve) };
        }
        if (curve.isType("IFCCIRCLE")) {
            if (e.params == null) return null;
            const frame = try placement(ctx.file, curve);
            const radius = try number(curve, 1);
            if (!(radius > 0)) return malformed;
            const centre = frame.transformPoint(@splat(0));
            const axis = frame.transformVec(.{ 0, 0, if (e.forward) 1 else -1 });
            const a = vec.sub(ctx.verts.items[e.start], centre);
            const x = vec.normalize(a) orelse return malformed;
            const y = vec.cross(axis, x);
            return .{ .circle = .{ .centre = centre, .x = x, .y = y, .radius = radius } };
        }
        if (curve.isType("IFCELLIPSE")) {
            if (e.params == null) return null;
            const frame = try placement(ctx.file, curve);
            const rx = try number(curve, 1);
            const ry = try number(curve, 2);
            if (!(rx > 0 and ry > 0)) return malformed;
            const centre = frame.transformPoint(@splat(0));
            const x = frame.transformVec(.{ 1, 0, 0 });
            const y = frame.transformVec(.{ 0, if (e.forward) 1 else -1, 0 });
            return .{ .ellipse = .{ .centre = centre, .x = x, .y = y, .rx = rx, .ry = ry } };
        }
        return null;
    }

    /// Pre-validate intermediate points of every edge bounding a curved face
    /// against its surface (rejecting off-surface chords/seams) and subdivide
    /// shared edges whose UV chords bow past tolerance so all incident faces
    /// (curved and planar alike) reuse identical watertight boundary samples.
    fn prepareCurvedFace(ctx: *Context, f: Entity) Error!void {
        if (ctx.planar_precision > 0) return;
        if (!f.isType("IFCADVANCEDFACE") and !(ctx.surface_model and f.isType("IFCFACESURFACE"))) return;
        const surface = ctx.file.refAt(f, 1) orelse return;
        ctx.at = surface.id;
        const surf = (try trimmed.Surface.readCurvedForEdgePass(ctx, surface)) orelse return;
        const bounds = f.listAt(0) orelse return;
        if (bounds.len == 0 or bounds.len > max_samples) return;

        var edge_ids: std.ArrayListUnmanaged(u64) = .empty;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var face_box = [2]V{ @splat(std.math.inf(f64)), @splat(-std.math.inf(f64)) };
        for (bounds) |ref| {
            const bound = ctx.file.byId(ref.value.asRef() orelse return) orelse return;
            const b = mapping.faceBoundAt(ctx.file, bound.id) orelse return;
            const loop = ctx.file.byId(b.loop_id) orelse return;
            if (!loop.isType("IFCEDGELOOP")) return;
            const refs = loop.listAt(0) orelse return;
            if (refs.len == 0 or refs.len > max_samples) return;
            for (refs) |oe_ref| {
                const oe = ctx.file.byId(oe_ref.value.asRef() orelse return) orelse return;
                if (!oe.isType("IFCORIENTEDEDGE")) return;
                const e_id = oe.refIdAt(2) orelse return;
                const e = try ctx.sampleEdgeOnce(e_id);
                const gop = try seen.getOrPut(ctx.alloc, e_id);
                if (!gop.found_existing) {
                    try edge_ids.append(ctx.alloc, e_id);
                    for ([_]V{ ctx.verts.items[e.start], ctx.verts.items[e.end] }) |pt| {
                        for (&face_box[0], &face_box[1], pt) |*lo, *hi, x| {
                            lo.* = @min(lo.*, x);
                            hi.* = @max(hi.*, x);
                        }
                    }
                    for (ctx.verts.items[e.first..][0..e.count]) |pt| {
                        for (&face_box[0], &face_box[1], pt) |*lo, *hi, x| {
                            lo.* = @min(lo.*, x);
                            hi.* = @max(hi.*, x);
                        }
                    }
                }
            }
        }
        if (edge_ids.items.len == 0) return;

        ctx.at = surface.id;
        for (edge_ids.items) |e_id| {
            const e = ctx.edges.getPtr(e_id).?;
            const ec = (try ctx.buildEdgeCurve(e)) orelse continue;
            const pts = try ctx.alloc.alloc(V, e.count + 2);
            pts[0] = ctx.verts.items[e.start];
            @memcpy(pts[1 .. e.count + 1], ctx.verts.items[e.first..][0..e.count]);
            pts[e.count + 1] = ctx.verts.items[e.end];

            var new_pts: std.ArrayListUnmanaged(V) = .empty;
            var new_params: std.ArrayListUnmanaged(f64) = .empty;
            const modified = try surf.refineEdge(ctx, ec, pts, e.params, face_box, &new_pts, &new_params);
            if (modified) {
                if (new_pts.items.len > max_samples - ctx.verts.items.len) return error.GeometryTooLarge;
                const new_first: u32 = @intCast(ctx.verts.items.len);
                try ctx.verts.appendSlice(ctx.alloc, new_pts.items);
                e.first = new_first;
                e.count = @intCast(new_pts.items.len);
                if (e.params != null) e.params = new_params.items;
            }
        }
        if (surf == .spline and bounds.len == 1 and edge_ids.items.len == 4 and surface.isType("IFCBSPLINESURFACEWITHKNOTS"))
            try ctx.rulings.inspect(ctx, surf.spline.net, edge_ids.items);
    }

    fn isVertexLoop(ctx: *const Context, bound: Entity, surface: Entity) Error!bool {
        const b = mapping.faceBoundAt(ctx.file, bound.id) orelse return malformed;
        const loop = ctx.file.byId(b.loop_id) orelse return malformed;
        if (!loop.isType("IFCVERTEXLOOP")) return false;
        const vertex_id = loop.refIdAt(0) orelse return malformed;
        const v = ctx.file.byId(vertex_id) orelse return malformed;
        if (!v.isType("IFCVERTEXPOINT")) return malformed;
        const p = mapping.strictCurvePoint(ctx.file, v.valueAt(0) orelse return malformed) catch return malformed;
        const frame = try placement(ctx.file, surface);
        const radius = try number(surface, 1);
        if (!(radius > 0)) return malformed;
        const centre = frame.transformPoint(@splat(0));
        const tol = if (ctx.approximate) radius * 0.02 else mapping.sourceTolerance(ctx.file, &.{p}, radius);
        if (!(@abs(vec.distance(p, centre) - radius) <= tol)) return malformed;
        return true;
    }

    fn ring(ctx: *Context, bound: Entity, sizes: ?*std.ArrayListUnmanaged(usize)) Error![]u32 {
        const b = mapping.faceBoundAt(ctx.file, bound.id) orelse return malformed;
        const loop = ctx.file.byId(b.loop_id) orelse return malformed;
        return ctx.edgeLoop(loop, b.forward, sizes);
    }

    fn edgeLoop(ctx: *Context, loop: Entity, positive: bool, sizes: ?*std.ArrayListUnmanaged(usize)) Error![]u32 {
        if (!loop.isType("IFCEDGELOOP")) {
            ctx.at = loop.id;
            return error.UnsupportedEntity;
        }
        const refs = loop.listAt(0) orelse return malformed;
        if (refs.len == 0) return malformed;
        if (refs.len > max_samples) return error.GeometryTooLarge;
        var indices: std.ArrayListUnmanaged(u32) = .empty;
        var previous: ?u32 = null;
        for (0..refs.len) |k| {
            const oe = ctx.file.byId(refs[if (positive) k else refs.len - 1 - k].value.asRef() orelse return malformed) orelse return malformed;
            if (!oe.isType("IFCORIENTEDEDGE")) return malformed;
            const e_id = oe.refIdAt(2) orelse return malformed;
            const e = try ctx.edge(e_id);
            const forward = positive == try flag(oe, 3);
            const begin = if (forward) e.start else e.end;
            if (previous != null and previous.? != begin) {
                ctx.at = e_id;
                return malformed;
            }
            previous = if (forward) e.end else e.start;
            if (e.count + 1 > max_samples - indices.items.len) return error.GeometryTooLarge;
            try ctx.work.spend(8 * @as(u64, e.count + 1));
            if (sizes) |counts| try counts.append(ctx.alloc, e.count + 1);
            try indices.ensureUnusedCapacity(ctx.alloc, e.count + 1);
            indices.appendAssumeCapacity(begin);
            for (0..e.count) |j| {
                indices.appendAssumeCapacity(e.first + @as(u32, @intCast(if (forward) j else e.count - 1 - j)));
            }
        }
        if (indices.items.len < 3 or previous != indices.items[0]) return malformed;
        return indices.items;
    }

    // Some exporters split the rings of one face into adjacent records
    // that share the exact surface and sense. The first record contains an
    // inward loop mislabeled as outer. Only join this pattern if the original
    // edge loops identify exactly one outward boundary. The bridge validator
    // checks nesting, then checkClosed verifies the shell's directed edges.
    fn handleAdjacentFaces(ctx: *Context, first: Entity, rest: []const entity.Argument) Error!?usize {
        if (rest.len == 0 or !first.isType("IFCADVANCEDFACE")) return null;
        const surface_id = first.refIdAt(1) orelse return malformed;
        const first_bounds = first.listAt(0) orelse return malformed;
        if (first_bounds.len != 1) return null;
        var loops: std.ArrayListUnmanaged([]const u32) = .empty;
        var extra: usize = 0;
        for (rest) |ref| {
            const other = ctx.file.byId(ref.value.asRef() orelse return malformed) orelse return malformed;
            if (!other.isType("IFCADVANCEDFACE") or other.refIdAt(1) != surface_id or try flag(first, 2) != try flag(other, 2)) break;
            const bounds = other.listAt(0) orelse return malformed;
            if (bounds.len == 0) return malformed;
            const b = mapping.faceBoundAt(ctx.file, bounds[0].value.asRef() orelse return malformed) orelse return malformed;
            if (b.outer or b.forward) break;
            if (extra == 0) {
                const surface = ctx.file.byId(surface_id) orelse return malformed;
                const planar = surface.isType("IFCPLANE");
                if (!planar and !surface.isType("IFCCYLINDRICALSURFACE")) return null;
                const id = first_bounds[0].value.asRef() orelse return malformed;
                const first_bound = mapping.faceBoundAt(ctx.file, id) orelse return malformed;
                if (!first_bound.outer or !first_bound.forward) return null;
                const indices = try ctx.ring(ctx.file.byId(id) orelse return malformed, null);
                // A correctly wound first face can be next to an independent
                // face on the same surface. Consume this face alone.
                const sense = try flag(first, 2);
                const signed_area = if (planar) try planeArea(ctx, surface, sense, indices) else try trimmed.signedArea(ctx, surface, sense, indices);
                if (signed_area >= 0) {
                    if (planar) try plane(ctx, surface, sense, &.{indices}, 0, null) else try cylinder(ctx, surface, sense, &.{indices});
                    return 0;
                }
                try loops.append(ctx.alloc, indices);
            }
            for (bounds) |bound| {
                if (loops.items.len >= 64) return error.GeometryTooLarge;
                const ent = ctx.file.byId(bound.value.asRef() orelse return malformed) orelse return malformed;
                if (!ent.isType("IFCFACEBOUND") or try flag(ent, 1)) return malformed;
                const ring_indices = try ctx.ring(ent, null);
                std.mem.reverse(u32, ring_indices);
                try loops.append(ctx.alloc, ring_indices);
            }
            extra += 1;
        }
        if (extra == 0) return null;
        const surface = ctx.file.byId(surface_id).?;
        const sense = try flag(first, 2);
        var outer: usize = undefined;
        if (surface.isType("IFCPLANE")) {
            try plane(ctx, surface, sense, loops.items, null, &outer);
        } else {
            var outward: usize = 0;
            for (loops.items, 0..) |loop, i| if (try trimmed.signedArea(ctx, surface, sense, loop) > 0) {
                outer = i;
                outward += 1;
            };
            if (outward != 1) return malformed;
            try trimmed.append(ctx, surface, sense, loops.items);
        }
        if (ctx.joins) |out| try out.groups.append(out.allocator, .{ .first = first.id, .count = extra + 1, .outer = outer });
        return extra;
    }

    fn face(ctx: *Context, f: Entity) Error!void {
        if (!f.isType("IFCADVANCEDFACE") and !(ctx.surface_model and f.isType("IFCFACESURFACE"))) return error.UnsupportedEntity;
        const bounds = f.listAt(0) orelse return malformed;
        if (bounds.len == 0) return malformed;
        if (bounds.len > max_samples) return error.GeometryTooLarge;
        const surface = ctx.file.refAt(f, 1) orelse return malformed;
        const sense = try flag(f, 2);
        const planar = surface.isType("IFCPLANE");
        if (ctx.planar_precision > 0 and !planar) return malformed;
        const cylindrical = surface.isType("IFCCYLINDRICALSURFACE");
        const spherical = surface.isType("IFCSPHERICALSURFACE");
        const loops = try ctx.alloc.alloc([]const u32, bounds.len);
        var outer: ?usize = null;
        var sizes: std.ArrayListUnmanaged(usize) = .empty;
        for (bounds, 0..) |ref, i| {
            const bound = ctx.file.byId(ref.value.asRef() orelse return malformed) orelse return malformed;
            if (bound.isType("IFCFACEOUTERBOUND")) {
                if (outer != null) return malformed;
                outer = i;
            } else if (!bound.isType("IFCFACEBOUND")) return malformed;
            // A lone vertex bounds nothing: the face is the whole sphere.
            loops[i] = if (spherical and try ctx.isVertexLoop(bound, surface)) &.{} else try ctx.ring(bound, if (planar or cylindrical) null else &sizes);
        }
        if (planar) return plane(ctx, surface, sense, loops, outer, null);
        if (cylindrical) return cylinder(ctx, surface, sense, loops);
        const round = spherical or surface.isType("IFCTOROIDALSURFACE");
        const before = .{ ctx.verts.items.len, ctx.tris.items.len };
        return @import("advanced_curved.zig").append(ctx, surface, sense, loops, sizes.items) catch |err| {
            if (err != error.UnsupportedEntity and !(round and err == malformed)) return err;
            ctx.verts.shrinkRetainingCapacity(before[0]);
            ctx.tris.shrinkRetainingCapacity(before[1]);
            return trimmed.append(ctx, surface, sense, loops);
        };
    }
};

/// Preserve the original Cartesian point IDs for the indexed faceted
/// reader. A curve with interior samples cannot be shortened to a chord.
pub fn linearLoopPoints(file: *const IfcFile, alloc: A, loop: Entity, scratch: A, work: *Work) Error![]const u64 {
    var ctx: Context = .{ .alloc = scratch, .file = file, .quality = null, .work = work };
    const ring = try ctx.edgeLoop(loop, true, null);
    if (ctx.vertices.count() != ctx.verts.items.len) return error.UnsupportedEntity;
    const ids = try ctx.alloc.alloc(u64, ctx.verts.items.len);
    var vertices = ctx.vertices.iterator();
    while (vertices.next()) |vertex| {
        const origin = file.byId(vertex.key_ptr.*) orelse return malformed;
        ids[vertex.value_ptr.*] = origin.refIdAt(0) orelse return malformed;
    }
    const result = try alloc.alloc(u64, ring.len);
    for (result, ring) |*id, index| id.* = ids[index];
    return result;
}

fn flag(e: Entity, index: usize) Error!bool {
    const value = e.enumAt(index) orelse return malformed;
    if (std.ascii.eqlIgnoreCase(value, ".T.")) return true;
    if (std.ascii.eqlIgnoreCase(value, ".F.")) return false;
    return malformed;
}

fn number(e: Entity, index: usize) Error!f64 {
    const value = (e.valueAt(index) orelse return malformed).asReal() orelse return malformed;
    return if (std.math.isFinite(value)) value else malformed;
}

fn placement(file: *const IfcFile, e: Entity) Error!mapping.Mat4 {
    const pos = file.refAt(e, 0) orelse return malformed;
    if (!pos.isType("IFCAXIS2PLACEMENT3D")) return malformed;
    return mapping.strictAxisPlacementTransform(file, pos.id) orelse malformed;
}

fn trimPoint(file: *const IfcFile, tc: Entity, index: usize) Error!V {
    const refs = tc.listAt(index) orelse return malformed;
    if (refs.len != 1 or refs[0].value.asRef() == null) return error.UnsupportedEntity;
    return mapping.strictCurvePoint(file, refs[0].value) catch return malformed;
}

fn key(p: V) [3]u64 {
    var result: [3]u64 = undefined;
    for (&result, p) |*slot, x| slot.* = if (x == 0) 0 else @bitCast(x);
    return result;
}

// Plain strips need no interior vertices. Anything else is triangulated in
// the surface's parameter plane.
fn cylinder(ctx: *Context, surface: Entity, sense: bool, loops: []const []const u32) Error!void {
    return @import("advanced_cylinder.zig").append(ctx, surface, sense, loops) catch |err| switch (err) {
        error.UnsupportedEntity, malformed => trimmed.append(ctx, surface, sense, loops),
        else => err,
    };
}

fn planeArea(ctx: *Context, surface: Entity, sense: bool, loop: []const u32) Error!f64 {
    const frame = try placement(ctx.file, surface);
    const normal = frame.transformVec(.{ 0, 0, if (sense) 1 else -1 });
    const origin = ctx.verts.items[loop[0]];
    var signed_area: f64 = 0;
    for (1..loop.len - 1) |i| {
        const a = vec.sub(ctx.verts.items[loop[i]], origin);
        const b = vec.sub(ctx.verts.items[loop[i + 1]], origin);
        signed_area += vec.dot(normal, vec.cross(a, b));
    }
    return signed_area;
}

fn plane(ctx: *Context, surface: Entity, sense: bool, loops: []const []const u32, outer: ?usize, split: ?*usize) Error!void {
    if (loops.len == 1) ctx.rulings.noteCap(loops[0]);
    const frame = try placement(ctx.file, surface);
    const origin = frame.transformPoint(@splat(0));
    const n = frame.transformVec(.{ 0, 0, if (sense) 1 else -1 });
    const rings = try ctx.alloc.alloc([]const V, loops.len);
    var outward: ?usize = null;
    var largest: f64 = 0;
    var biggest: usize = 0;
    var max_abs: f64 = 0;
    for (loops, 0..) |ring, i| {
        const points = try ctx.alloc.alloc(V, ring.len);
        // Boundary samples are shared with adjacent faces. Keep them in
        // place when the supporting plane agrees to source precision.
        const box = ctx.corners(ring);
        const tolerance = if (ctx.planar_precision > 0) ctx.planar_precision else mapping.sourceTolerance(ctx.file, &box, vec.distance(box[0], box[1]));
        for (ring, points) |id, *p| {
            p.* = ctx.verts.items[id];
            if (loops.len > 1) max_abs = @max(max_abs, @abs(p.*[0]), @abs(p.*[1]), @abs(p.*[2]));
            const d = vec.sub(p.*, origin);
            if (!(@abs(vec.dot(d, n)) <= tolerance)) return malformed;
        }
        rings[i] = points;
        const signed_area = vec.dot(vec.newellNormal(points), n);
        if (split != null and signed_area > 0) {
            if (outward != null or i == 0) return malformed;
            outward = i;
        }
        const area = @abs(signed_area);
        if (!(area > 0)) return malformed;
        if (area > largest) {
            largest = area;
            biggest = i;
        }
    }
    if (split) |index| {
        if (outward != biggest) return malformed;
        index.* = biggest;
    }
    if (outer != null and biggest != outer.?) return malformed;
    std.mem.swap([]const V, &rings[0], &rings[biggest]);
    // Reuse the faceted triangulator, including its bounded hole bridging.
    // The face surface determines the normal even for a reversed bound.
    var pts: std.ArrayListUnmanaged(V) = .empty;
    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    if (rings.len == 1 and rings[0].len > 4096) return error.GeometryTooLarge;
    try mapping.appendPolygonWithHoles(ctx.alloc, &pts, &tris, rings[0], rings[1..], null, null);
    if (tris.items.len == 0) return malformed;
    var remap: []const u32 = loops[0];
    if (rings.len > 1) {
        var table: std.AutoHashMapUnmanaged([3]u64, u32) = .empty;
        for (loops) |ring| for (ring) |id| {
            const entry = try table.getOrPut(ctx.alloc, key(ctx.verts.items[id]));
            if (entry.found_existing) return malformed;
            entry.value_ptr.* = id;
        };
        const indices = try ctx.alloc.alloc(u32, pts.items.len);
        for (indices, pts.items) |*index, p| index.* = table.get(key(p)) orelse return malformed;
        remap = indices;
    }
    if (remap.len != pts.items.len) return malformed;
    try ctx.tris.ensureUnusedCapacity(ctx.alloc, tris.items.len);
    const face_start = ctx.tris.items.len;
    // Rounding either endpoint to f32 changes each edge component by at
    // most delta. For a unit normal the projected cross-product error is
    // bounded by 6 * delta * span + 3 * delta^2. Allow extra rounding slack.
    const delta = @as(f64, std.math.floatEps(f32)) * max_abs + std.math.floatMin(f32);
    var at_risk = false;
    for (tris.items) |t| {
        const a = pts.items[t[0]];
        const ab = vec.sub(pts.items[t[1]], a);
        const ac = vec.sub(pts.items[t[2]], a);
        const area = vec.dot(n, vec.cross(ab, ac));
        if (!std.math.isFinite(area) or area == 0) return malformed;
        if (rings.len > 1 and !at_risk) {
            const span = @max(@abs(ab[0]), @abs(ab[1]), @abs(ab[2]), @abs(ac[0]), @abs(ac[1]), @abs(ac[2]));
            at_risk = @abs(area) <= 16 * delta * (span + delta);
        }
        var triangle = [3]u32{ remap[t[0]], remap[t[1]], remap[t[2]] };
        if (area < 0) std.mem.swap(u32, &triangle[1], &triangle[2]);
        ctx.tris.appendAssumeCapacity(triangle);
    }
    if (at_risk) @import("advanced_planar.zig").repair(ctx.verts.items, ctx.tris.items[face_start..], n);
}

pub fn checkClosed(ctx: *Context) Error!void {
    return checkSides(ctx, false);
}

fn checkSides(ctx: *Context, open: bool) Error!void {
    var sides: std.AutoHashMapUnmanaged([2]u32, u2) = .empty;
    if (ctx.tris.items.len < @as(usize, if (open) 1 else 4)) return malformed;
    // Every internal side occurs exactly twice. Reserve the closed shell's
    // side count once so the scratch arena does not retain old hash tables.
    try sides.ensureTotalCapacity(ctx.alloc, @intCast(ctx.tris.items.len * 3 / @as(usize, if (open) 1 else 2)));
    var volume: f64 = 0;
    const ref = ctx.verts.items[0];
    for (ctx.tris.items) |tri| {
        for (tri, 0..) |a, j| {
            const b = tri[(j + 1) % 3];
            if (a == b) return malformed;
            const slot = try sides.getOrPut(ctx.alloc, .{ @min(a, b), @max(a, b) });
            if (!slot.found_existing) slot.value_ptr.* = 0;
            const direction: u2 = if (a < b) 1 else 2;
            if ((slot.value_ptr.* & direction) != 0) return malformed;
            slot.value_ptr.* |= direction;
        }
        const a = vec.sub(ctx.verts.items[tri[0]], ref);
        const b = vec.sub(ctx.verts.items[tri[1]], ref);
        const c = vec.sub(ctx.verts.items[tri[2]], ref);
        volume += vec.dot(a, vec.cross(b, c));
    }
    if (open) return;
    if (!std.math.isFinite(volume) or volume <= 0 or sides.count() * 2 != ctx.tris.items.len * 3) return malformed;
}

pub fn collect(file: *const IfcFile, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?curve_quality.Resolved, work: *Work) Error!?tax.Faceted {
    return collectImpl(file, alloc, item, transform, quality, work, .{});
}

/// Record only the joins that the exact reading already makes. Discard
/// the list on failure, including a failure of the final shell checks.
pub fn collectForRepair(file: *const IfcFile, alloc: A, item: Entity, quality: ?curve_quality.Resolved, work: *Work, joins: ?*Joins) Error!?tax.Faceted {
    return collectImpl(file, alloc, item, .identity(), quality, work, .{ .joins = joins });
}

/// Only display meshes can trade chord error for a complete solid. Boolean
/// operands, opening cutters and repair paths retain their requested quality.
/// A solid that exceeds its limits starts again with four times the chord
/// error and fresh work, up to twice. All of its edges are sampled anew, so its
/// faces still share them. `culprit` names the surface or curve at which the
/// last failure stopped, also when a coarser try then succeeds.
pub fn collectForDisplay(file: *const IfcFile, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?curve_quality.Resolved, work: *Work, culprit: *?u64) Error!?tax.Faceted {
    return collectImpl(file, alloc, item, transform, quality, work, .{ .culprit = culprit });
}

/// Best effort for a closed shell whose trims only approximate its surfaces,
/// with some vertices moved. Callers keep reporting the authored defect.
pub fn collectRepaired(file: *const IfcFile, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?curve_quality.Resolved, work: *Work, corrections: *const Corrections) Error!?tax.Faceted {
    return collectImpl(file, alloc, item, transform, quality, work, .{ .corrections = corrections, .approximate = true });
}

/// Occurrence-specific retry. The caller reserves half the precision for
/// rounding. Never change vertices, relax trim selectors or admit curved edges.
pub fn collectPlanar(file: *const IfcFile, alloc: A, item: Entity, transform: mapping.Mat4, precision: f64) Error!?tax.Faceted {
    if (!(precision > 0 and std.math.isFinite(precision)) or !transform.isRigid()) return malformed;
    var work: Work = .{};
    return collectImpl(file, alloc, item, transform, null, &work, .{ .planar_precision = precision });
}

/// Best effort for a shell that leaves some edges unpaired: the faces that it
/// does have, consistently wound. Never a solid, so callers keep reporting it.
pub fn collectOpen(file: *const IfcFile, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?curve_quality.Resolved, work: *Work) Error!tax.Faceted {
    return (try collectImpl(file, alloc, item, transform, quality, work, .{ .approximate = true, .open = true })) orelse malformed;
}

/// What a retry changes. The defaults are the exact reading.
const Retry = struct {
    joins: ?*Joins = null,
    /// Set for a display mesh.
    culprit: ?*?u64 = null,
    corrections: ?*const Corrections = null,
    planar_precision: f64 = 0,
    approximate: bool = false,
    open: bool = false,
};

fn collectFaces(ctx: *Context, faces: []const entity.Argument) Error!void {
    if (faces.len > max_samples) return error.GeometryTooLarge;
    const file = ctx.file;
    if (ctx.planar_precision == 0) {
        for (faces) |ref| {
            const f = file.byId(ref.value.asRef() orelse return malformed) orelse return malformed;
            try ctx.prepareCurvedFace(f);
        }
    }
    var i: usize = 0;
    while (i < faces.len) : (i += 1) {
        const ref = faces[i];
        const f = file.byId(ref.value.asRef() orelse return malformed) orelse return malformed;
        ctx.at = f.refIdAt(1) orelse f.id;
        if (try ctx.handleAdjacentFaces(f, faces[i + 1 ..])) |extra| {
            i += extra;
        } else try ctx.face(f);
        if (ctx.tris.items.len > max_samples or ctx.verts.items.len > max_samples) return error.GeometryTooLarge;
    }
}

fn collectShells(ctx: *Context, item: Entity, faces: []const entity.Argument, open: bool) Error!void {
    try collectFaces(ctx, faces);
    if (item.isType("IFCADVANCEDBREPWITHVOIDS")) {
        const voids = item.listAt(1) orelse return malformed;
        if (voids.len == 0) return malformed;
        for (voids) |entry| {
            const inner = ctx.file.byId(entry.value.asRef() orelse return malformed) orelse return malformed;
            if (!inner.isType("IFCCLOSEDSHELL")) return malformed;
            const inner_faces = inner.listAt(0) orelse return malformed;
            if (inner_faces.len == 0) return malformed;
            try collectFaces(ctx, inner_faces);
        }
    }
    ctx.at = 0;
    var edges = ctx.edges.valueIterator();
    var unpaired: usize = 0;
    while (edges.next()) |e| unpaired += @intFromBool(e.uses != 2);
    if ((unpaired != 0) != open) return malformed;
    try ctx.rulings.finish(ctx);
    try checkSides(ctx, open);
}

/// Tessellate `IfcAdvancedFace` / `IfcFaceSurface` faces collected from an
/// `IfcShellBasedSurfaceModel` or `IfcFaceBasedSurfaceModel`. Shared edges
/// reuse exact samples; unsupported surfaces or curves fail with
/// `error.UnsupportedEntity` and are never flattened to chords.
pub fn collectSurfaceFaces(
    file: *const IfcFile,
    alloc: A,
    faces: []const u64,
    transform: mapping.Mat4,
    quality: ?curve_quality.Resolved,
    work: *Work,
    culprit: *?u64,
    display: bool,
) Error!tax.Faceted {
    if (faces.len == 0) return malformed;
    if (faces.len > max_samples) return error.GeometryTooLarge;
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
    errdefer culprit.* = if (ctx.at != 0) ctx.at else null;
    const n: u32 = @intCast(@min(faces.len, 128));
    try ctx.edges.ensureTotalCapacity(ctx.alloc, 2 * n);
    try ctx.vertices.ensureTotalCapacity(ctx.alloc, n + 2);
    try ctx.verts.ensureTotalCapacity(ctx.alloc, n + 2);
    try ctx.tris.ensureTotalCapacity(ctx.alloc, 2 * n);
    var tries: usize = 0;
    while (true) : (tries += 1) {
        collectSurfaceFaceIds(&ctx, faces) catch |err| {
            if (!ctx.display or err != error.GeometryTooLarge or tries == 2 or !ctx.coarsen()) return err;
            culprit.* = if (ctx.at != 0) ctx.at else faces[0];
            continue;
        };
        break;
    }
    if (ctx.tris.items.len == 0) return malformed;
    return try finishFaceted(&ctx, alloc, transform);
}

fn collectSurfaceFaceIds(ctx: *Context, faces: []const u64) Error!void {
    const file = ctx.file;
    if (ctx.planar_precision == 0) {
        for (faces) |face_id| {
            const f = file.byId(face_id) orelse return malformed;
            try ctx.prepareCurvedFace(f);
        }
    }
    for (faces) |face_id| {
        const f = file.byId(face_id) orelse return malformed;
        ctx.at = f.refIdAt(1) orelse f.id;
        try ctx.face(f);
        if (ctx.tris.items.len > max_samples or ctx.verts.items.len > max_samples) return error.GeometryTooLarge;
    }
    ctx.at = 0;
}

pub fn finishFaceted(ctx: *Context, alloc: A, transform: mapping.Mat4) Error!tax.Faceted {
    // Compact away any unreferenced vertices (for example interior samples of
    // dropped sphere seam edges) so exported bounds and vertex tables stay exact.
    const unused = std.math.maxInt(u32);
    const remap = try ctx.alloc.alloc(u32, ctx.verts.items.len);
    @memset(remap, unused);
    var used: u32 = 0;
    for (ctx.tris.items) |tri| for (tri) |vi| if (remap[vi] == unused) {
        remap[vi] = used;
        used += 1;
    };
    const vertices = try alloc.alloc(V, used);
    errdefer alloc.free(vertices);
    if (used == ctx.verts.items.len) {
        for (vertices, ctx.verts.items) |*out, p| {
            out.* = transform.transformPoint(p);
            for (out.*) |x| if (!std.math.isFinite(x)) return malformed;
        }
        return .{ .verts = vertices, .tris = try alloc.dupe([3]u32, ctx.tris.items), .verts_are_welded = true };
    }
    for (ctx.verts.items, remap) |p, dst| if (dst != unused) {
        vertices[dst] = transform.transformPoint(p);
        for (vertices[dst]) |x| if (!std.math.isFinite(x)) return malformed;
    };
    const tris = try alloc.alloc([3]u32, ctx.tris.items.len);
    for (tris, ctx.tris.items) |*out, tri| out.* = .{ remap[tri[0]], remap[tri[1]], remap[tri[2]] };
    return .{ .verts = vertices, .tris = tris, .verts_are_welded = true };
}

fn collectImpl(file: *const IfcFile, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?curve_quality.Resolved, work: *Work, retry: Retry) Error!?tax.Faceted {
    if (!mapping.isAdvancedBrep(item)) return null;
    const shell = file.refAt(item, 0) orelse return malformed;
    if (!shell.isType("IFCCLOSEDSHELL")) return malformed;
    const faces = shell.listAt(0) orelse return malformed;
    if (faces.len == 0) return malformed;
    if (faces.len > max_samples) return error.GeometryTooLarge;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var ctx = Context{ .file = file, .alloc = arena.allocator(), .work = work, .quality = quality, .joins = retry.joins, .corrections = retry.corrections, .planar_precision = retry.planar_precision, .approximate = retry.approximate, .display = retry.culprit != null };
    errdefer if (retry.culprit) |id| {
        id.* = if (ctx.at != 0) ctx.at else null;
    };
    // Estimate the common quadrilateral shell. Cap the initial allocation
    // so a malformed large list cannot force proportional scratch storage.
    const n: u32 = @intCast(@min(faces.len, 128));
    try ctx.edges.ensureTotalCapacity(ctx.alloc, 2 * n);
    try ctx.vertices.ensureTotalCapacity(ctx.alloc, n + 2);
    try ctx.verts.ensureTotalCapacity(ctx.alloc, n + 2);
    try ctx.tris.ensureTotalCapacity(ctx.alloc, 2 * n);
    var tries: usize = 0;
    while (true) : (tries += 1) {
        collectShells(&ctx, item, faces, retry.open) catch |err| {
            if (!ctx.display or err != error.GeometryTooLarge or tries == 2 or !ctx.coarsen()) return err;
            retry.culprit.?.* = if (ctx.at != 0) ctx.at else item.id;
            continue;
        };
        break;
    }
    return try finishFaceted(&ctx, alloc, transform);
}

test "shell surface shares linear edge-loop decoding with the advanced reader" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        @embedFile("../testing/advanced_tetrahedron.ifc.txt"),
        "#7100=IFCFACESURFACE((#7054),#7058,.T.);",
        "#7101=IFCOPENSHELL((#7100));",
        "#7102=IFCSHELLBASEDSURFACEMODEL((#7101));",
    });
    const a = std.testing.allocator;
    var file = try @import("../parser/parser.zig").parseBytes(a, src, "edge-face.ifc");
    defer file.deinit();
    const mesh = (try mapping.collectFaceted(&file, a, file.byId(7102).?, .identity())).?;
    defer a.free(mesh.verts);
    defer a.free(mesh.tris);
    try std.testing.expectEqual(3, mesh.verts.len);
    try std.testing.expectEqual(1, mesh.tris.len);
}

test "advanced shell shares its edges, transforms once and rejects an open or inverted shell" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        @embedFile("../testing/advanced_tetrahedron.ifc.txt"),
        "#7100=IFCCLOSEDSHELL((#7094,#7095,#7096));",
        "#7101=IFCADVANCEDBREP(#7100);",
        "#7102=IFCADVANCEDFACE((#7074),#7078,.F.);",
        "#7103=IFCCLOSEDSHELL((#7094,#7095,#7096,#7102));",
        "#7104=IFCADVANCEDBREP(#7103);",
    });
    const a = std.testing.allocator;
    var file = try @import("../parser/parser.zig").parseBytes(a, src, "advanced-tetra.ifc");
    defer file.deinit();
    var t = mapping.Mat4.identity();
    t.m[3] = 3;
    var work: Work = .{};
    const mesh = (try collect(&file, a, file.byId(7099).?, t, null, &work)).?;
    defer a.free(mesh.verts);
    defer a.free(mesh.tris);
    try std.testing.expectEqual(4, mesh.verts.len);
    try std.testing.expectEqual(4, mesh.tris.len);
    var volume6: f64 = 0;
    for (mesh.verts) |v| try std.testing.expect(v[0] == 3 or v[0] == 4);
    for (mesh.tris) |tri| volume6 += vec.dot(mesh.verts[tri[0]], vec.cross(mesh.verts[tri[1]], mesh.verts[tri[2]]));
    try std.testing.expectEqual(1.0, volume6);
    for ([_]u64{ 7101, 7104 }) |id| try std.testing.expectError(malformed, collect(&file, a, file.byId(id).?, t, null, &work));
}

test "advanced shell split plane needs one opposite enclosing boundary" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCPLANE(#2);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(std.testing.allocator, src, "split.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = arena.allocator(), .work = &work, .file = &file, .quality = null };
    try ctx.verts.appendSlice(ctx.alloc, &.{
        .{ 1, 1, 0 }, .{ 1, 2, 0 }, .{ 2, 2, 0 }, .{ 2, 1, 0 },
        .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 3, 3, 0 }, .{ 0, 3, 0 },
        .{ 4, 1, 0 }, .{ 4, 2, 0 }, .{ 5, 2, 0 }, .{ 5, 1, 0 },
    });
    const outer = &[_]u32{ 4, 5, 6, 7 };
    const hole = &[_]u32{ 0, 1, 2, 3 };
    const surface = file.byId(3).?;
    var index: usize = undefined;
    try std.testing.expectError(malformed, plane(&ctx, surface, true, &.{ &.{ 3, 2, 1, 0 }, outer }, null, &index));
    try std.testing.expectError(malformed, plane(&ctx, surface, true, &.{ hole, outer, &.{ 8, 9, 10, 11 } }, null, &index));
    try std.testing.expectEqual(0, ctx.tris.items.len);
    try plane(&ctx, surface, true, &.{ hole, outer }, null, &index);
    try std.testing.expectEqual(1, index);
    try std.testing.expectEqual(8, ctx.tris.items.len);
    var area: f64 = 0;
    for (ctx.tris.items) |tri| {
        const p = ctx.verts.items[tri[0]];
        area += vec.cross(vec.sub(ctx.verts.items[tri[1]], p), vec.sub(ctx.verts.items[tri[2]], p))[2] * 0.5;
    }
    try std.testing.expectEqual(8.0, area);
}

test "advanced shell circular trims follow the edge sense and segment budget" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCCIRCLE(#2,1.);",
        "#4=IFCCARTESIANPOINT((1.,0.,0.));",
        "#5=IFCCARTESIANPOINT((0.,1.,0.));",
        "#6=IFCTRIMMEDCURVE(#3,(#4),(#5),.T.,.CARTESIAN.);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(std.testing.allocator, src, "arc.ifc");
    defer file.deinit();
    var work: Work = .{};
    var ctx = Context{
        .alloc = std.testing.allocator,
        .work = &work,
        .file = &file,
        .quality = .{ .chord_error = 1, .max_angle = std.math.pi / 8.0, .max_segments = 4 },
    };
    defer ctx.verts.deinit(ctx.alloc);
    const x = V{ 1, 0, 0 };
    const y = V{ 0, 1, 0 };
    const arc = file.byId(6).?;
    try ctx.sample(arc, .init(y), .init(x), false, false);
    try std.testing.expectEqual(3, ctx.verts.items.len);
    try std.testing.expect(ctx.verts.items[0][1] > ctx.verts.items[2][1]);
    for (ctx.verts.items) |p| {
        try std.testing.expect(p[0] > 0 and p[1] > 0);
        try std.testing.expectApproxEqAbs(1.0, vec.length(p), 1e-12);
    }
    try std.testing.expectError(malformed, ctx.sample(arc, .init(x), .init(y), false, false));
    try std.testing.expectError(error.GeometryTooLarge, ctx.sample(file.byId(3).?, .init(y), .init(x), true, false));
}

test "advanced shell full circle on a tilted axis stays a full turn" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCDIRECTION((1.,2.,3.));",
        "#3=IFCDIRECTION((1.,1.,-1.));",
        "#4=IFCAXIS2PLACEMENT3D(#1,#2,#3);",
        "#5=IFCCIRCLE(#4,1.7320508075688772);",
        "#6=IFCCARTESIANPOINT((1.,1.,-1.));",
        "#7=IFCVERTEXPOINT(#6);",
        "#8=IFCEDGECURVE(#7,#7,#5,.T.);",
        "#9=IFCEDGECURVE(#7,#7,#5,.F.);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(std.testing.allocator, src, "closed-circle.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = arena.allocator(), .work = &work, .file = &file, .quality = null };
    for ([_]u64{ 8, 9 }) |id| {
        const edge = try ctx.edge(id);
        try std.testing.expectEqual(31, edge.count);
        const opposite = ctx.verts.items[edge.first + 15];
        try std.testing.expect(vec.distance(opposite, .{ -1, -1, 1 }) < 1e-12);
    }
}

test "advanced shell preserves a correctly wound first face on a shared plane" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        @embedFile("../testing/advanced_tetrahedron.ifc.txt"),
        "#7100=IFCFACEBOUND(#7043,.F.);",
        "#7101=IFCADVANCEDFACE((#7100),#7048,.T.);",
        "#7102=IFCCLOSEDSHELL((#7094,#7101));",
    });
    var file = try @import("../parser/parser.zig").parseBytes(std.testing.allocator, src, "adjacent.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = arena.allocator(), .work = &work, .file = &file, .quality = null };
    const faces = file.byId(7102).?.listAt(0).?;
    try std.testing.expectEqual(@as(?usize, 0), try ctx.handleAdjacentFaces(file.byId(7094).?, faces[1..]));
    try std.testing.expectEqual(1, ctx.tris.items.len);
    var edges = ctx.edges.valueIterator();
    while (edges.next()) |e| try std.testing.expectEqual(@as(u8, 1), e.uses);
}

test "planar face accepts shared edge samples only within source precision" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCPLANE(#2);",
        "#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(std.testing.allocator, src, "plane.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var work: Work = .{};
    var ctx = Context{ .alloc = arena.allocator(), .work = &work, .file = &file, .quality = null };
    try ctx.verts.appendSlice(ctx.alloc, &.{ .{ 0, 0, 5e-6 }, .{ 1, 0, 5e-6 }, .{ 0, 1, 5e-6 } });
    const loops: []const []const u32 = &.{&.{ 0, 1, 2 }};
    try plane(&ctx, file.byId(3).?, true, loops, 0, null);
    try std.testing.expectEqual(1, ctx.tris.items.len);
    ctx.verts.items[0][2] = 2e-5;
    try std.testing.expectError(malformed, plane(&ctx, file.byId(3).?, true, loops, 0, null));
}
