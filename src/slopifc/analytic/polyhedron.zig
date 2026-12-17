//! Planar polygon divergence integrals over a closed, oriented source shell.
//! No triangulation. Inconsistent or open edge incidence cannot claim a volume.
const std = @import("std");
const t = @import("types.zig");
const c = @import("curves.zig");
const vec = @import("../geom/vec.zig");
const File = @import("../parser/ifc_file.zig").IfcFile;
const E = @import("../parser/entity_instance.zig").EntityInstance;
const Edge = struct { a: [3]u64, b: [3]u64 };
const Incidence = struct { count: u32 = 0, sense: i32 = 0 };
pub const max_faces = 4096;
pub const max_vertices = 65536;
pub const Result = struct { area: f64, volume: ?f64, faces: ?[]const t.Outline, solid: bool, reason: ?[]const u8 = null };
pub fn measure(file: *const File, a: std.mem.Allocator, brep: E, mat: c.Mat) c.Error!Result {
    return measureBounded(file, a, brep, mat, max_faces, max_vertices);
}
fn measureBounded(file: *const File, a: std.mem.Allocator, brep: E, mat: c.Mat, face_limit: usize, vertex_limit: usize) c.Error!Result {
    const shell = try c.ref(file, brep, 0);
    if (!shell.isType("IFCCLOSEDSHELL")) return error.Malformed;
    const faces = shell.listAt(0) orelse return error.Malformed;
    if (faces.len < 4) return error.Malformed;
    var edges: std.AutoHashMapUnmanaged(Edge, Incidence) = .empty;
    defer edges.deinit(a);
    var area: f64 = 0;
    var volume: f64 = 0;
    var reference: ?t.V3 = null;
    var output: std.ArrayListUnmanaged(t.Outline) = .empty;
    var bounded = faces.len <= face_limit;
    var vertices: usize = 0;
    for (faces) |f| {
        const face = file.byId(f.value.asRef() orelse return error.Malformed) orelse return error.Missing;
        if (!face.isType("IFCFACE")) return error.Unsupported;
        // Typed SoA access avoids materializing parser-owned topology.
        const bound_ids = file.faceBoundRefsAt(face.id);
        const bounds = if (bound_ids == null) face.listAt(0) orelse return error.Malformed else null;
        const n = if (bound_ids) |ids| ids.len else bounds.?.len;
        if (n == 0) return error.Malformed;
        var outer_index: ?usize = null;
        for (0..n) |i| {
            const id = if (bound_ids) |ids| ids[i] else bounds.?[i].value.asRef() orelse return error.Malformed;
            const bound = file.byId(id) orelse return error.Missing;
            if (bound.isType("IFCFACEOUTERBOUND")) {
                if (outer_index != null) return error.Malformed;
                outer_index = i;
            }
        }
        const first = outer_index orelse return error.Malformed;
        var face_origin: ?t.V3 = null;
        var face_normal: ?t.V3 = null;
        var face_area: f64 = 0;
        var face_outer: ?t.Curve = null;
        var face_inner: std.ArrayListUnmanaged(t.Curve) = .empty;
        for (0..n) |j_index| {
            const i = if (j_index == 0) first else if (j_index <= first) j_index - 1 else j_index;
            const id = if (bound_ids) |ids| ids[i] else bounds.?[i].value.asRef() orelse return error.Malformed;
            const bound = file.byId(id) orelse return error.Missing;
            const typed = file.faceOuterBoundAt(id);
            const loop_id = if (typed) |v| v.loop_ref else bound.refIdAt(0) orelse return error.Malformed;
            const sense = if (typed) |v| if (std.ascii.eqlIgnoreCase(v.orientation, ".T.")) true else if (std.ascii.eqlIgnoreCase(v.orientation, ".F.")) false else return error.Malformed else try c.boolean(bound, 1);
            if (!bound.isType("IFCFACEOUTERBOUND") and !bound.isType("IFCFACEBOUND")) return error.Malformed;
            const loop = file.byId(loop_id) orelse return error.Missing;
            if (!loop.isType("IFCPOLYLOOP")) return error.Unsupported;
            const typed_pts = file.polyLoopAt(loop.id);
            const refs = if (typed_pts == null) loop.listAt(0) orelse return error.Malformed else null;
            const count = if (typed_pts) |ids| ids.len else refs.?.len;
            if (count < 3) return error.Malformed;
            if (count > vertex_limit - @min(vertices, vertex_limit)) bounded = false;
            vertices = @min(vertex_limit, vertices +| count);
            const points = try a.alloc(t.V3, count);
            for (points, 0..) |*p, j| {
                const point_id = if (typed_pts) |ids| ids[j] else refs.?[j].value.asRef() orelse return error.Malformed;
                p.* = mat.transformPoint(try c.point(file, point_id));
            }
            if (!sense) std.mem.reverse(t.V3, points);
            if (reference == null) reference = points[0];
            var normal: t.V3 = .{ 0, 0, 0 };
            for (points, 0..) |p, j| {
                const q = points[(j + 1) % count];
                normal = vec.add(normal, vec.cross(vec.sub(p, reference.?), vec.sub(q, reference.?)));
                const kp = key(p);
                const kq = key(q);
                const forward = less(kp, kq);
                if (std.mem.eql(u64, &kp, &kq)) return error.Malformed;
                const edge = try edges.getOrPut(a, if (forward) .{ .a = kp, .b = kq } else .{ .a = kq, .b = kp });
                if (!edge.found_existing) edge.value_ptr.* = .{};
                edge.value_ptr.count += 1;
                edge.value_ptr.sense += if (forward) @as(i32, 1) else -1;
            }
            const magnitude = vec.length(normal);
            if (magnitude < 1e-14) return error.Malformed;
            const unit = vec.scale(normal, 1 / magnitude);
            for (points) |p| if (@abs(vec.dot(vec.sub(p, points[0]), unit)) > 1e-8) return error.Unsupported;
            if (face_normal == null) {
                face_normal = unit;
                face_origin = points[0];
            }
            if (j_index != 0 and vec.dot(unit, face_normal.?) > -1 + 1e-9) return error.Malformed;
            for (points) |p| if (@abs(vec.dot(vec.sub(p, face_origin.?), face_normal.?)) > 1e-8) return error.Malformed;
            face_area += vec.dot(normal, face_normal.?) / 2;
            volume += vec.dot(normal, vec.sub(points[0], reference.?)) / 6;
            if (bounded) {
                const curve = try @import("profiles.zig").polygon(a, points);
                if (j_index == 0) face_outer = curve else try face_inner.append(a, curve);
            }
        }
        if (face_area <= 0) return error.Malformed;
        area += face_area;
        if (bounded) try output.append(a, .{ .outer = face_outer.?, .inner = face_inner.items });
    }
    var it = edges.valueIterator();
    while (it.next()) |edge| if (edge.count != 2 or edge.sense != 0) return .{ .area = area, .volume = null, .faces = null, .solid = false, .reason = "polyhedron_not_closed" };
    if (!std.math.isFinite(volume) or @abs(volume) < 1e-14) return error.Malformed;
    return .{ .area = area, .volume = @abs(volume), .faces = if (bounded) output.items else null, .solid = bounded, .reason = if (bounded) null else "polyhedron_face_limit" };
}
fn key(p: t.V3) [3]u64 {
    var result: [3]u64 = undefined;
    for (p, &result) |v, *k| k.* = @bitCast(if (v == 0) @as(f64, 0) else v);
    return result;
}
fn less(a: [3]u64, b: [3]u64) bool {
    for (a, b) |x, y| {
        if (x < y) return true;
        if (x > y) return false;
    }
    return false;
}
