//! Merge coplanar mesh triangles back into polygon faces for STEP B-Rep export.
//! Curved revolution surfaces stay faceted (non-coplanar ring segments).

const std = @import("std");

const taxonomy = @import("taxonomy.zig");
const mesh_mod = @import("mesh.zig");
const vec = @import("vec.zig");

pub const Mesh = mesh_mod.Mesh;
pub const Point3 = taxonomy.Point3;
pub const Vec3 = taxonomy.Vec3;

const epsilon = 1e-10;

pub const FacePlane = struct { origin: Point3, normal: Vec3 };

/// One reconstructed planar face (outer loop + optional holes), outward CCW winding.
pub const Face = struct {
    outer: []Point3,
    holes: [][]Point3,
    /// A fitted plane for approximately coplanar, f32-quantized groups.
    /// Null means that the plane is derived from the face's outer loop.
    plane: ?FacePlane = null,

    fn deinit(self: *Face, allocator: std.mem.Allocator) void {
        allocator.free(self.outer);
        for (self.holes) |h| allocator.free(h);
        allocator.free(self.holes);
    }
};

/// Reconstruct every planar face of a closed mesh. Returns an owned slice of
/// `Face`; the caller frees it with `freeFaces`. `mesh` is not consumed.
pub fn extractPlanarFaces(allocator: std.mem.Allocator, scratch: std.mem.Allocator, mesh: anytype) ![]Face {
    if (mesh.nt == 0) return &.{};

    const planes = try scratch.alloc(Plane, mesh.nt);
    defer scratch.free(planes);
    for (0..mesh.nt) |ti| planes[ti] = trianglePlane(mesh, @intCast(ti));

    var edge_tris = try buildEdgeTriangles(scratch, mesh);
    defer edge_tris.deinit();
    const assigned = try scratch.alloc(bool, mesh.nt);
    defer scratch.free(assigned);
    @memset(assigned, false);
    var group: std.ArrayListUnmanaged(u32) = .empty;
    defer group.deinit(scratch);

    var faces: std.ArrayListUnmanaged(Face) = .empty;
    errdefer {
        for (faces.items) |*f| f.deinit(allocator);
        faces.deinit(allocator);
    }

    for (0..mesh.nt) |ti| {
        if (assigned[ti]) continue;
        group.clearRetainingCapacity();
        try collectCoplanarGroup(scratch, mesh, planes, &edge_tris, assigned, @intCast(ti), &group);
        try appendGroupFaces(allocator, scratch, mesh, planes, group.items, null, null, &faces);
    }
    return faces.toOwnedSlice(allocator);
}

const MergeTolerance = struct { scale: f64, distance: f64 };

/// Reconstruct faces within an absolute tolerance in output units. A candidate
/// group is admitted only after *all* its triangle vertices, including interior
/// ones, have been checked against the exact plane that will be emitted.
/// A failed candidate is partitioned into the original exact planar groups.
pub fn extractPlanarFacesWithin(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: anytype,
    coordinate_scale: f64,
    distance: f64,
) ![]Face {
    if (mesh.nt == 0) return &.{};
    if (!std.math.isFinite(coordinate_scale) or coordinate_scale <= 0 or
        !std.math.isFinite(distance) or distance <= 0) return extractPlanarFaces(allocator, scratch, mesh);
    const precision: MergeTolerance = .{ .scale = coordinate_scale, .distance = distance };
    const planes = try scratch.alloc(Plane, mesh.nt);
    defer scratch.free(planes);
    for (0..mesh.nt) |ti| planes[ti] = trianglePlane(mesh, @intCast(ti));
    var edge_tris = try buildEdgeTriangles(scratch, mesh);
    defer edge_tris.deinit();
    const assigned = try scratch.alloc(bool, mesh.nt);
    defer scratch.free(assigned);
    @memset(assigned, false);
    var candidate: std.ArrayListUnmanaged(u32) = .empty;
    defer candidate.deinit(scratch);
    var exact: std.ArrayListUnmanaged(u32) = .empty;
    defer exact.deinit(scratch);
    var faces: std.ArrayListUnmanaged(Face) = .empty;
    errdefer {
        for (faces.items) |*face| face.deinit(allocator);
        faces.deinit(allocator);
    }
    // Directed edges, loop tracing and simplification only live for one
    // group. Keep them separate from the faces returned to the caller.
    var boundary = std.heap.ArenaAllocator.init(scratch);
    defer boundary.deinit();
    for (0..mesh.nt) |seed| {
        if (assigned[seed]) continue;
        candidate.clearRetainingCapacity();
        try collectParallelGroup(scratch, mesh, planes, &edge_tris, assigned, @intCast(seed), &candidate);
        if (candidate.items.len > 1) {
            if (fitGroupPlane(mesh, candidate.items, precision)) |plane| {
                try appendGroupFaces(allocator, boundary.allocator(), mesh, planes, candidate.items, plane, precision, &faces);
                _ = boundary.reset(.retain_capacity);
                continue;
            }
        }
        // Tolerance matching is not transitive. On a nonplanar candidate,
        // perform one exact flood per triangle, not repeated growing scans.
        for (candidate.items) |ti| assigned[ti] = false;
        for (candidate.items) |ti| {
            if (assigned[ti]) continue;
            exact.clearRetainingCapacity();
            try collectCoplanarGroup(scratch, mesh, planes, &edge_tris, assigned, ti, &exact);
            try appendGroupFaces(allocator, boundary.allocator(), mesh, planes, exact.items, null, null, &faces);
            _ = boundary.reset(.retain_capacity);
        }
    }
    return faces.toOwnedSlice(allocator);
}

fn appendGroupFaces(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: anytype,
    planes: []const Plane,
    group: []const u32,
    plane: ?FacePlane,
    precision: ?MergeTolerance,
    faces: *std.ArrayListUnmanaged(Face),
) !void {
    if (try faceFromGroup(allocator, scratch, mesh, planes, group, plane, precision)) |face| {
        var owned = face;
        errdefer owned.deinit(allocator);
        try faces.append(allocator, face);
    } else if (group.len > 1) {
        // A pinched or otherwise ambiguous boundary must not discard mesh
        // triangles. Preserve each triangle when the loops cannot be traced.
        for (group) |triangle| {
            if (try faceFromGroup(allocator, scratch, mesh, planes, &.{triangle}, null, null)) |face| {
                var owned = face;
                errdefer owned.deinit(allocator);
                try faces.append(allocator, face);
            }
        }
    }
}

pub fn freeFaces(allocator: std.mem.Allocator, faces: []Face) void {
    for (faces) |*f| f.deinit(allocator);
    allocator.free(faces);
}

// The anchor is already stored in the mesh; keep its index to avoid copying
// three f64 coordinates for every triangle.
const Plane = struct { normal: Vec3, anchor_vertex: u32 };

fn trianglePlane(mesh: anytype, ti: u32) Plane {
    const v = triVerts(mesh, ti);
    const a = meshPoint(mesh, v[0]);
    const b = meshPoint(mesh, v[1]);
    const c = meshPoint(mesh, v[2]);
    const n = vec.normalize(vec.cross(vec.sub(b, a), vec.sub(c, a))) orelse Vec3{ 0, 0, 0 };
    return .{ .normal = n, .anchor_vertex = v[0] };
}

/// Compare each triangle against the original group's plane, never a plane
/// that was admitted later. Tolerant plane matching is not transitive.
fn triangleMatchesPlane(mesh: anytype, ti: u32, candidate: Plane, representative: Plane, seed: u32) bool {
    if (vec.dot(representative.normal, representative.normal) <= epsilon or
        vec.dot(candidate.normal, candidate.normal) <= epsilon) return false;
    if (vec.dot(representative.normal, candidate.normal) < 1.0 - 1e-6) return false;
    const seed_vertices = triVerts(mesh, seed);
    const a = meshPoint(mesh, seed_vertices[0]);
    const b = meshPoint(mesh, seed_vertices[1]);
    const c = meshPoint(mesh, seed_vertices[2]);
    for (triVerts(mesh, ti)) |vi| {
        if (vi == seed_vertices[0] or vi == seed_vertices[1] or vi == seed_vertices[2]) continue;
        if (!exactCoplanar(a, b, c, meshPoint(mesh, vi))) return false;
    }
    return true;
}

/// Express up to four f32 coordinates on one axis as exact integers with a
/// shared power-of-two scale. Restrict the exponent range so differences fit
/// in i64 and their three-dimensional determinant fits in i256. Rejecting an
/// unusually wide range is conservative: it produces more faces, not a warped
/// face. Zero does not constrain the scale.
fn integerAxis(points: []const Point3, axis: usize) ?[4]i64 {
    var mantissas: [4]u32 = @splat(0);
    var exponents: [4]i32 = @splat(0);
    var negatives: [4]bool = @splat(false);
    var min_exponent: i32 = 1000;
    for (points, 0..) |point, i| {
        const value: f32 = @floatCast(point[axis]);
        // Refuse the exact fallback if narrowing changes any actual coordinate.
        // The bounded fit may have refused a bent f64 patch: keep its original
        // triangles instead of erasing the bend in an f32 determinant.
        if (@as(f64, value) != point[axis]) return null;
        const bits: u32 = @bitCast(value);
        const biased: u32 = (bits >> 23) & 0xff;
        if (biased == 0xff) return null;
        const fraction = bits & 0x7fffff;
        const mantissa = if (biased == 0) fraction else fraction | 0x800000;
        if (mantissa == 0) continue;
        const exponent = if (biased == 0) -149 else @as(i32, @intCast(biased)) - 150;
        mantissas[i] = mantissa;
        exponents[i] = exponent;
        negatives[i] = bits >> 31 != 0;
        min_exponent = @min(min_exponent, exponent);
    }
    var result: [4]i64 = @splat(0);
    for (0..points.len) |i| {
        if (mantissas[i] == 0) continue;
        const shift = exponents[i] - min_exponent;
        if (shift > 37) return null;
        const magnitude = @as(i64, mantissas[i]) << @as(u6, @intCast(shift));
        result[i] = if (negatives[i]) -magnitude else magnitude;
    }
    return result;
}

/// Test the determinant exactly on the f32 values, not their original
/// pre-quantization intent. A translated, rounded quadrilateral need not be
/// planar; retaining its triangles is safer than guessing a tolerance.
fn exactCoplanar(a: Point3, b: Point3, c: Point3, p: Point3) bool {
    // This common case also avoids rejecting axis-aligned planes with a very
    // wide range of tangential coordinates.
    inline for (0..3) |axis| {
        if (a[axis] == b[axis] and a[axis] == c[axis]) return p[axis] == a[axis];
    }
    const points = [_]Point3{ a, b, c, p };
    const x = integerAxis(&points, 0) orelse return false;
    const y = integerAxis(&points, 1) orelse return false;
    const z = integerAxis(&points, 2) orelse return false;
    const ux: i256 = x[1] - x[0];
    const uy: i256 = y[1] - y[0];
    const uz: i256 = z[1] - z[0];
    const vx: i256 = x[2] - x[0];
    const vy: i256 = y[2] - y[0];
    const vz: i256 = z[2] - z[0];
    const wx: i256 = x[3] - x[0];
    const wy: i256 = y[3] - y[0];
    const wz: i256 = z[3] - z[0];
    return (uy * vz - uz * vy) * wx + (uz * vx - ux * vz) * wy + (ux * vy - uy * vx) * wz == 0;
}

fn exactCollinear(a: Point3, b: Point3, c: Point3) bool {
    const points = [_]Point3{ a, b, c };
    const x = integerAxis(&points, 0) orelse return false;
    const y = integerAxis(&points, 1) orelse return false;
    const z = integerAxis(&points, 2) orelse return false;
    const ux: i128 = x[1] - x[0];
    const uy: i128 = y[1] - y[0];
    const uz: i128 = z[1] - z[0];
    const vx: i128 = x[2] - x[0];
    const vy: i128 = y[2] - y[0];
    const vz: i128 = z[2] - z[0];
    return uy * vz == uz * vy and uz * vx == ux * vz and ux * vy == uy * vx;
}

fn triVerts(mesh: anytype, ti: u32) [3]u32 {
    const base: usize = @as(usize, ti) * 3;
    return .{ mesh.tris[base], mesh.tris[base + 1], mesh.tris[base + 2] };
}

fn meshPoint(mesh: anytype, index: u32) Point3 {
    const i: usize = @as(usize, index) * 3;
    return .{ mesh.verts[i], mesh.verts[i + 1], mesh.verts[i + 2] };
}

const EdgeTriangles = std.AutoHashMap([2]u32, [2]?u32);

fn edgeKey(a: u32, b: u32) [2]u32 {
    return if (a < b) .{ a, b } else .{ b, a };
}

fn buildEdgeTriangles(scratch: std.mem.Allocator, mesh: anytype) !EdgeTriangles {
    var edge_tris = EdgeTriangles.init(scratch);
    errdefer edge_tris.deinit();
    for (0..mesh.nt) |ti| {
        const t: u32 = @intCast(ti);
        const verts = triVerts(mesh, t);
        for (0..3) |i| {
            const entry = try edge_tris.getOrPut(edgeKey(verts[i], verts[(i + 1) % 3]));
            if (!entry.found_existing) entry.value_ptr.* = .{ null, null };
            if (entry.value_ptr[0] == null) {
                entry.value_ptr[0] = t;
            } else if (entry.value_ptr[1] == null) {
                entry.value_ptr[1] = t;
            }
            // Later triangles on a non-manifold edge do not join this pair.
        }
    }
    return edge_tris;
}

/// Flood only through shared edges, testing every newly reached triangle
/// against the seed. Each triangle is assigned once, and at most three edge
/// lookups and candidate checks are made per triangle.
fn collectCoplanarGroup(
    scratch: std.mem.Allocator,
    mesh: anytype,
    planes: []const Plane,
    edge_tris: *const EdgeTriangles,
    assigned: []bool,
    seed: u32,
    group: *std.ArrayListUnmanaged(u32),
) !void {
    try group.append(scratch, seed);
    assigned[seed] = true;
    var index: usize = 0;
    while (index < group.items.len) : (index += 1) {
        const ti = group.items[index];
        const verts = triVerts(mesh, ti);
        for (0..3) |i| {
            const pair = edge_tris.get(edgeKey(verts[i], verts[(i + 1) % 3])).?;
            const neighbor = if (pair[0] == ti) pair[1] else if (pair[1] == ti) pair[0] else null;
            const other = neighbor orelse continue;
            if (assigned[other] or !triangleMatchesPlane(mesh, other, planes[other], planes[seed], seed)) continue;
            try group.append(scratch, other);
            assigned[other] = true;
        }
    }
}

/// Collect a linear-time provisional region. Its angular test only limits
/// the search; it never establishes coplanarity or authorizes a merge.
fn collectParallelGroup(
    scratch: std.mem.Allocator,
    mesh: anytype,
    planes: []const Plane,
    edge_tris: *const EdgeTriangles,
    assigned: []bool,
    seed: u32,
    group: *std.ArrayListUnmanaged(u32),
) !void {
    try group.append(scratch, seed);
    assigned[seed] = true;
    var index: usize = 0;
    while (index < group.items.len) : (index += 1) {
        const ti = group.items[index];
        const verts = triVerts(mesh, ti);
        for (0..3) |i| {
            const pair = edge_tris.get(edgeKey(verts[i], verts[(i + 1) % 3])).?;
            const other = (if (pair[0] == ti) pair[1] else if (pair[1] == ti) pair[0] else null) orelse continue;
            if (assigned[other]) continue;
            if (vec.dot(planes[seed].normal, planes[other].normal) < 1.0 - 1e-6) continue;
            try group.append(scratch, other);
            assigned[other] = true;
        }
    }
}

fn pointWithinPlane(point: Point3, plane: FacePlane, precision: MergeTolerance) bool {
    const p = vec.scale(point, precision.scale);
    const origin = vec.scale(plane.origin, precision.scale);
    const displacement = vec.sub(p, origin);
    const eps = std.math.floatEps(f64);
    var roundoff: f64 = 0;
    for (0..3) |axis| {
        roundoff += 2 * eps * @abs(plane.normal[axis]) * (@abs(p[axis]) + @abs(origin[axis]));
        roundoff += 4 * eps * @abs(displacement[axis]);
    }
    const residual = @abs(vec.dot(plane.normal, displacement)) + roundoff;
    return std.math.isFinite(residual) and residual <= precision.distance;
}

/// Area weighting suppresses the normal noise of tiny f32 triangles. Use a
/// mean offset, then validate every vertex in the provisional region against
/// that exact plane. No tolerance depends on world-coordinate magnitude.
fn fitGroupPlane(mesh: anytype, triangles: []const u32, precision: MergeTolerance) ?FacePlane {
    if (triangles.len == 0) return null;
    const anchor = meshPoint(mesh, triVerts(mesh, triangles[0])[0]);
    var area_normal: Vec3 = .{ 0, 0, 0 };
    for (triangles) |ti| {
        const ids = triVerts(mesh, ti);
        const p = meshPoint(mesh, ids[0]);
        area_normal = vec.add(area_normal, vec.cross(vec.sub(meshPoint(mesh, ids[1]), p), vec.sub(meshPoint(mesh, ids[2]), p)));
    }
    const normal = vec.normalize(area_normal) orelse return null;
    var offset: f64 = 0;
    for (triangles) |ti| for (triVerts(mesh, ti)) |vi| {
        offset += vec.dot(normal, vec.sub(meshPoint(mesh, vi), anchor));
    };
    offset /= @as(f64, @floatFromInt(triangles.len * 3));
    const plane: FacePlane = .{ .origin = vec.add(anchor, vec.scale(normal, offset)), .normal = normal };
    for (triangles) |ti| for (triVerts(mesh, ti)) |vi| {
        if (!pointWithinPlane(meshPoint(mesh, vi), plane, precision)) return null;
    };
    return plane;
}

/// Build one `Face` from a coplanar group of triangle indices: trace the
/// group's boundary into loop(s) via directed-edge cancellation (an edge
/// shared by two triangles in the SAME group appears once in each
/// direction and cancels; a boundary edge appears in only one direction),
/// classify the largest-area loop as the outer boundary and the rest as
/// holes, and drop collinear points. Returns null for a degenerate group
/// (fewer than 3 boundary vertices survive).
fn faceFromGroup(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: anytype,
    planes: []const Plane,
    tri_indices: []const u32,
    plane: ?FacePlane,
    precision: ?MergeTolerance,
) !?Face {
    var directed = std.AutoHashMap([2]u32, void).init(scratch);
    defer directed.deinit();
    for (tri_indices) |ti| {
        const v = triVerts(mesh, ti);
        for (0..3) |i| {
            const entry = try directed.getOrPut(.{ v[i], v[(i + 1) % 3] });
            if (entry.found_existing) return null;
        }
    }

    var next = std.AutoHashMap(u32, u32).init(scratch);
    defer next.deinit();
    var boundary_starts: std.ArrayListUnmanaged(u32) = .empty;
    defer boundary_starts.deinit(scratch);
    var dit = directed.keyIterator();
    while (dit.next()) |edge| {
        const reverse: [2]u32 = .{ edge[1], edge[0] };
        if (directed.contains(reverse)) continue; // interior edge, cancels
        const entry = try next.getOrPut(edge[0]);
        if (entry.found_existing) return null;
        entry.value_ptr.* = edge[1];
        try boundary_starts.append(scratch, edge[0]);
    }
    if (next.count() == 0) return null;

    const group_normal = if (plane) |p| p.normal else planes[tri_indices[0]].normal;
    var loops: std.ArrayListUnmanaged([]Point3) = .empty;
    defer {
        for (loops.items) |l| scratch.free(l);
        loops.deinit(scratch);
    }
    var visited = std.AutoHashMap(u32, void).init(scratch);
    defer visited.deinit();

    for (boundary_starts.items) |start| {
        if (visited.contains(start)) continue;
        var ids: std.ArrayListUnmanaged(u32) = .empty;
        defer ids.deinit(scratch);
        var cur = start;
        while (!visited.contains(cur)) {
            try visited.put(cur, {});
            try ids.append(scratch, cur);
            cur = next.get(cur) orelse break;
        }
        if (ids.items.len < 3 or cur != ids.items[0]) return null;

        const pts = try scratch.alloc(Point3, ids.items.len);
        errdefer scratch.free(pts);
        for (ids.items, 0..) |vid, i| pts[i] = meshPoint(mesh, vid);
        try loops.append(scratch, pts);
    }
    if (loops.items.len == 0) return null;
    for (loops.items) |*loop| {
        const original = loop.*;
        // Preserve hole boundaries exactly. A nearby hole can make an
        // otherwise harmless chord change the face's topology.
        const simplified = if (precision != null and loops.items.len == 1)
            try simplifyWithinTolerance(scratch, original, group_normal, precision.?)
        else
            try simplifyCollinear(scratch, original);
        loop.* = simplified;
        scratch.free(original);
        if (simplified.len < 3) return null;
    }

    var outer_idx: usize = 0;
    var outer_area: f64 = -1;
    for (loops.items, 0..) |loop, i| {
        const a = @abs(polygonSignedArea(loop, group_normal));
        if (a > outer_area) {
            outer_area = a;
            outer_idx = i;
        }
    }
    if (outer_area <= 0) return null;
    const outer_signed_area = polygonSignedArea(loops.items[outer_idx], group_normal);
    for (loops.items, 0..) |loop, i| {
        if (i != outer_idx and polygonSignedArea(loop, group_normal) * outer_signed_area >= 0) return null;
    }

    const outer = try allocator.dupe(Point3, loops.items[outer_idx]);
    errdefer allocator.free(outer);
    var holes: std.ArrayListUnmanaged([]Point3) = .empty;
    errdefer {
        for (holes.items) |h| allocator.free(h);
        holes.deinit(allocator);
    }
    for (loops.items, 0..) |loop, i| {
        if (i == outer_idx) continue;
        const owned = try allocator.dupe(Point3, loop);
        errdefer allocator.free(owned);
        try holes.append(allocator, owned);
    }

    return Face{ .outer = outer, .holes = try holes.toOwnedSlice(allocator), .plane = plane };
}

/// Drop exactly collinear (or duplicate) vertices from a closed loop. The
/// exporter checks that simplified loops still match neighboring faces.
/// Always returns a freshly `scratch`-owned
/// slice (falling back to a plain copy of `points` when fewer than 3 survive
/// or the loop is too short to simplify), so the caller can free it
/// unconditionally without tracking which branch produced it.
fn simplifyCollinear(scratch: std.mem.Allocator, points: []const Point3) ![]Point3 {
    const n = points.len;
    if (n < 4) return scratch.dupe(Point3, points);

    var out: std.ArrayListUnmanaged(Point3) = .empty;
    errdefer out.deinit(scratch);
    for (0..n) |i| {
        const prev = points[(i + n - 1) % n];
        const cur = points[i];
        const nxt = points[(i + 1) % n];
        const e1 = vec.sub(cur, prev);
        const e2 = vec.sub(nxt, cur);
        const len1_sq = vec.dot(e1, e1);
        const len2_sq = vec.dot(e2, e2);
        if (len1_sq == 0 or len2_sq == 0) continue;
        if (vec.dot(e1, e2) > 0 and exactCollinear(prev, cur, nxt)) continue;
        try out.append(scratch, cur);
    }
    if (out.items.len < 3) {
        out.deinit(scratch);
        return scratch.dupe(Point3, points);
    }
    return out.toOwnedSlice(scratch);
}

fn pointWithinSegment(point: Point3, a: Point3, b: Point3, precision: MergeTolerance) bool {
    const p = vec.scale(point, precision.scale);
    const start = vec.scale(a, precision.scale);
    const end = vec.scale(b, precision.scale);
    const edge = vec.sub(end, start);
    const displacement = vec.sub(p, start);
    const length_sq = vec.dot(edge, edge);
    if (!std.math.isFinite(length_sq) or length_sq == 0) return false;
    const t = vec.dot(displacement, edge) / length_sq;
    if (!std.math.isFinite(t) or t < 0 or t > 1) return false;
    const distance = vec.length(vec.sub(displacement, vec.scale(edge, t)));
    const eps = std.math.floatEps(f64);
    var roundoff: f64 = 0;
    for (0..3) |axis| {
        roundoff += 2 * eps * (@abs(p[axis]) + @abs(start[axis]) + @abs(end[axis]));
        roundoff += 8 * eps * (@abs(displacement[axis]) + @abs(edge[axis]));
    }
    return std.math.isFinite(distance + roundoff) and distance + roundoff <= precision.distance;
}

/// Mark near-collinear runs, then check every removed point against its final
/// replacement segment. A run that exceeds the output-unit tolerance is kept
/// in full. Each point is examined a constant number of times.
fn simplifyWithinTolerance(scratch: std.mem.Allocator, points: []const Point3, normal: Vec3, precision: MergeTolerance) ![]Point3 {
    const n = points.len;
    if (n < 4) return scratch.dupe(Point3, points);
    const keep = try scratch.alloc(bool, n);
    defer scratch.free(keep);
    var keep_count: usize = 0;
    var first: usize = 0;
    for (0..n) |i| {
        const e1 = vec.sub(points[i], points[(i + n - 1) % n]);
        const e2 = vec.sub(points[(i + 1) % n], points[i]);
        const len1 = vec.dot(e1, e1);
        const len2 = vec.dot(e2, e2);
        const cross = vec.cross(e1, e2);
        const removable = len1 == 0 or len2 == 0 or
            // This is only a cheap candidate filter. The complete run is
            // checked against its replacement chord below, so a genuinely
            // shallow bend cannot be erased merely by this angular bound.
            (vec.dot(e1, e2) > 0 and vec.dot(cross, cross) <= 1e-6 * len1 * len2);
        keep[i] = !removable;
        if (keep[i]) {
            if (keep_count == 0) first = i;
            keep_count += 1;
        }
    }
    if (keep_count < 3) return scratch.dupe(Point3, points);
    var result: std.ArrayListUnmanaged(Point3) = .empty;
    errdefer result.deinit(scratch);
    var current = first;
    while (current < first + n) {
        try result.append(scratch, points[current % n]);
        var next = current + 1;
        while (next < first + n and !keep[next % n]) : (next += 1) {}
        var valid = true;
        for (current + 1..next) |i| {
            if (!pointWithinSegment(points[i % n], points[current % n], points[next % n], precision)) {
                valid = false;
                break;
            }
        }
        if (!valid) for (current + 1..next) |i| try result.append(scratch, points[i % n]);
        current = next;
    }
    if (!convexSimpleLoop(result.items, normal) or
        polygonSignedArea(result.items, normal) * polygonSignedArea(points, normal) <= 0)
    {
        result.deinit(scratch);
        return simplifyCollinear(scratch, points);
    }
    return result.toOwnedSlice(scratch);
}

/// Approximate edge removal is limited to a convex, single-winding outer
/// loop; concave or self-intersecting candidates retain their exact boundary.
fn convexSimpleLoop(points: []const Point3, normal: Vec3) bool {
    if (points.len < 3) return false;
    var orientation: f64 = 0;
    var total_turn: f64 = 0;
    for (points, 0..) |point, i| {
        const previous = points[(i + points.len - 1) % points.len];
        const next = points[(i + 1) % points.len];
        const edge1 = vec.sub(point, previous);
        const edge2 = vec.sub(next, point);
        const a = vec.sub(edge1, vec.scale(normal, vec.dot(edge1, normal)));
        const b = vec.sub(edge2, vec.scale(normal, vec.dot(edge2, normal)));
        if (vec.dot(a, a) == 0 or vec.dot(b, b) == 0) return false;
        const turn = vec.dot(normal, vec.cross(a, b));
        if (turn != 0) {
            if (orientation != 0 and orientation * turn < 0) return false;
            orientation = turn;
        }
        total_turn += std.math.atan2(turn, vec.dot(a, b));
    }
    return orientation != 0 and std.math.isFinite(total_turn) and
        @abs(@abs(total_turn) - 2 * std.math.pi) <= 1e-6;
}

fn polygonSignedArea(loop: []const Point3, normal: Vec3) f64 {
    if (loop.len < 3) return 0;
    var sum = Vec3{ 0, 0, 0 };
    const origin = loop[0];
    for (1..loop.len - 1) |i| {
        const cr = vec.cross(vec.sub(loop[i], origin), vec.sub(loop[i + 1], origin));
        sum = vec.add(sum, cr);
    }
    return vec.dot(sum, normal) / 2.0;
}

const pure_mesh = @import("pure_mesh.zig");

test "extractPlanarFaces: a plain box reconstructs to 6 quad faces" {
    const a = std.testing.allocator;
    var box = try pure_mesh.tessellateExtrude(
        a,
        a,
        &[_]Point3{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 2, 0 }, .{ 0, 2, 0 } },
        .{ 0, 0, 1 },
        2.0,
    );
    defer box.deinit();

    const faces = try extractPlanarFaces(a, a, box);
    defer freeFaces(a, faces);

    try std.testing.expectEqual(@as(usize, 6), faces.len);
    try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(a, checkPlanarFaceAllocations, .{box});
    for (faces) |f| {
        try std.testing.expectEqual(@as(usize, 4), f.outer.len);
        try std.testing.expectEqual(@as(usize, 0), f.holes.len);
    }
}

fn checkPlanarFaceAllocations(allocator: std.mem.Allocator, mesh: Mesh) !void {
    const faces = try extractPlanarFaces(allocator, allocator, mesh);
    defer freeFaces(allocator, faces);
    try std.testing.expectEqual(@as(usize, 6), faces.len);
    for (faces) |face| try std.testing.expectEqual(@as(usize, 4), face.outer.len);
}

/// Inspect the actual members, including interior vertices that are not
/// necessarily present in the reconstructed face boundary.
fn expectGroupPlaneConsistency(mesh: anytype, distance_limit: f64) !usize {
    const allocator = std.testing.allocator;
    const planes = try allocator.alloc(Plane, mesh.nt);
    defer allocator.free(planes);
    for (0..mesh.nt) |i| planes[i] = trianglePlane(mesh, @intCast(i));
    var edge_tris = try buildEdgeTriangles(allocator, mesh);
    defer edge_tris.deinit();
    const assigned = try allocator.alloc(bool, mesh.nt);
    defer allocator.free(assigned);
    @memset(assigned, false);
    var group: std.ArrayListUnmanaged(u32) = .empty;
    defer group.deinit(allocator);
    var group_count: usize = 0;
    var triangle_count: usize = 0;
    for (0..mesh.nt) |seed| {
        if (assigned[seed]) continue;
        group.clearRetainingCapacity();
        try collectCoplanarGroup(allocator, mesh, planes, &edge_tris, assigned, @intCast(seed), &group);
        const representative = planes[seed];
        const anchor = meshPoint(mesh, representative.anchor_vertex);
        group_count += 1;
        triangle_count += group.items.len;
        for (group.items) |ti| {
            try std.testing.expect(vec.dot(representative.normal, planes[ti].normal) >= 1.0 - 1e-6 - 1e-12);
            for (triVerts(mesh, ti)) |vi| {
                const displacement = vec.sub(meshPoint(mesh, vi), anchor);
                try std.testing.expect(@abs(vec.dot(representative.normal, displacement)) <= distance_limit);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, mesh.nt), triangle_count);
    return group_count;
}

test "extractPlanarFaces: shallow roof remains two planes at any offset" {
    const allocator = std.testing.allocator;
    const tris = [_]u32{ 0, 1, 4, 0, 4, 3, 1, 2, 5, 1, 5, 4 };
    const cases = [_]struct { offset: f32, rise: f32 }{
        .{ .offset = 0, .rise = 0.0000001 },
        .{ .offset = 0, .rise = 0.125 },
        .{ .offset = 1_000, .rise = 0.125 },
        .{ .offset = 1_000_000, .rise = 0.125 },
        .{ .offset = -1_000_000, .rise = 0.125 },
    };
    for (cases) |case| {
        const offset = case.offset;
        const rise = case.rise;
        const verts = [_]f32{
            -1000, 0,  offset, 0, 0,  offset, 1000, 0,  offset + rise,
            -1000, 10, offset, 0, 10, offset, 1000, 10, offset + rise,
        };
        const norms: [18]f32 = @splat(0);
        var mesh = try Mesh.initCopy(allocator, &verts, &norms, &tris);
        defer mesh.deinit();
        const faces = try extractPlanarFaces(allocator, allocator, mesh);
        defer freeFaces(allocator, faces);
        try std.testing.expectEqual(@as(usize, 2), faces.len);
        try std.testing.expectEqual(@as(usize, 2), try expectGroupPlaneConsistency(mesh, 1e-9));
        for (faces) |face| try std.testing.expectEqual(@as(usize, 4), face.outer.len);
        const bounded = try extractPlanarFacesWithin(allocator, allocator, mesh, 1, 1e-7);
        defer freeFaces(allocator, bounded);
        if (rise > 1e-6) try std.testing.expectEqual(@as(usize, 2), bounded.len);
        try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(allocator, checkTwoRoofFaces, .{mesh});
    }
}

fn checkTwoRoofFaces(allocator: std.mem.Allocator, mesh: Mesh) !void {
    const faces = try extractPlanarFaces(allocator, allocator, mesh);
    defer freeFaces(allocator, faces);
    try std.testing.expectEqual(@as(usize, 2), faces.len);
}

test "extractPlanarFaces: coplanar caps retain their hole" {
    const allocator = std.testing.allocator;
    const outer = [_]Point3{ .{ -2, -2, 0 }, .{ 2, -2, 0 }, .{ 2, 2, 0 }, .{ -2, 2, 0 } };
    const hole = [_]Point3{ .{ -1, -1, 0 }, .{ 1, -1, 0 }, .{ 1, 1, 0 }, .{ -1, 1, 0 } };
    var mesh = try pure_mesh.tessellateExtrudeWithHoles(allocator, allocator, &outer, &.{&hole}, .{ 0, 0, 1 }, 2);
    defer mesh.deinit();
    const faces = try extractPlanarFaces(allocator, allocator, mesh);
    defer freeFaces(allocator, faces);
    try std.testing.expectEqual(@as(usize, 10), faces.len);
    var caps: usize = 0;
    for (faces) |face| {
        if (face.holes.len == 0) continue;
        caps += 1;
        try std.testing.expectEqual(@as(usize, 1), face.holes.len);
        try std.testing.expectEqual(@as(usize, 4), face.outer.len);
        try std.testing.expectEqual(@as(usize, 4), face.holes[0].len);
        const outer_normal = vec.newellNormal(face.outer);
        const hole_normal = vec.newellNormal(face.holes[0]);
        try std.testing.expect(vec.dot(outer_normal, hole_normal) < 0);
        try std.testing.expectApproxEqAbs(@as(f64, 16), vec.length(outer_normal) / 2, 1e-10);
        try std.testing.expectApproxEqAbs(@as(f64, 4), vec.length(hole_normal) / 2, 1e-10);
    }
    try std.testing.expectEqual(@as(usize, 2), caps);
}
