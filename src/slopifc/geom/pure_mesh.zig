//! Pure-Zig tessellation for polygonal sweeps, profile holes, and revolutions.
//! General boolean CSG is out of scope; supported clipping returns explicit errors.

const std = @import("std");

const mesh_mod = @import("mesh.zig");
const taxonomy = @import("taxonomy.zig");
const vec = @import("vec.zig");
const bridge_holes = @import("bridge_holes.zig");
const spatial_holes = @import("spatial_holes.zig");
const triangulateRings = @import("face_triangulation.zig").triangulateRings;
const absolute = @import("faceted_error.zig");
const render_rounding = @import("render_rounding.zig");
pub const Mesh = mesh_mod.Mesh;
pub const Point3 = taxonomy.Point3;
pub const Vec3 = taxonomy.Vec3;

const Point2 = [2]f64;
const epsilon = 1e-10;
const minF64 = render_rounding.minF64;
const maxF64 = render_rounding.maxF64;

const MeshBuilder = struct {
    allocator: std.mem.Allocator,
    verts: std.ArrayListUnmanaged(f32) = .empty,
    tris: std.ArrayListUnmanaged(u32) = .empty,
    first_cast: ?*absolute.Bound = null,

    fn deinit(self: *MeshBuilder) void {
        self.verts.deinit(self.allocator);
        self.tris.deinit(self.allocator);
    }

    fn addVertex(self: *MeshBuilder, p: Point3) !u32 {
        const index = self.verts.items.len / 3;
        if (index >= std.math.maxInt(u32)) return error.MeshTooLarge;
        try self.verts.appendSlice(self.allocator, &.{
            @as(f32, @floatCast(p[0])),
            @as(f32, @floatCast(p[1])),
            @as(f32, @floatCast(p[2])),
        });
        if (self.first_cast) |bound| absolute.cast(bound, p, .{
            self.verts.items[3 * index], self.verts.items[3 * index + 1], self.verts.items[3 * index + 2],
        }) catch return error.MeshTooLarge;
        return @intCast(index);
    }

    // Sweeps must remain closed and outward-wound after the f32
    // conversion. A discarded or flipped triangle cannot be published as a
    // successful mesh: the caller must report an incomplete profile instead.
    fn addTriangleChecked(self: *MeshBuilder, a: u32, b: u32, c: u32, expected_normal: Vec3) !void {
        if (a == b or b == c or c == a) return error.InvalidPolygon;
        const pa = self.vertex(a);
        const pb = self.vertex(b);
        const pc = self.vertex(c);
        const normal = vec.cross(vec.sub(pb, pa), vec.sub(pc, pa));
        const normal_squared = vec.dot(normal, normal);
        const alignment = vec.dot(normal, expected_normal);
        if (!std.math.isFinite(normal_squared) or normal_squared == 0 or
            !std.math.isFinite(alignment) or alignment <= 0) return error.InvalidPolygon;
        try self.tris.appendSlice(self.allocator, &.{ a, b, c });
    }

    fn vertex(self: *const MeshBuilder, index: u32) Point3 {
        const i: usize = @as(usize, index) * 3;
        return .{
            @as(f64, self.verts.items[i]),
            @as(f64, self.verts.items[i + 1]),
            @as(f64, self.verts.items[i + 2]),
        };
    }

    fn finish(self: *MeshBuilder) !Mesh {
        if (self.verts.items.len == 0 or self.tris.items.len == 0)
            return error.EmptyMesh;

        // Clipping can create vertices whose triangles are later discarded as
        // degenerate. Leaving these unreferenced vertices produces zero normals
        // and invalid meshes in consumers such as Rhino. Compact before normal
        // generation, preserving every triangle and the order of live vertices.
        {
            const vertex_count = self.verts.items.len / 3;
            try Mesh.checkCounts(vertex_count, self.tris.items.len / 3);
            const unused = std.math.maxInt(u32);
            const remap = try self.allocator.alloc(u32, vertex_count);
            defer self.allocator.free(remap);
            @memset(remap, unused);
            for (self.tris.items) |index| {
                if (index >= vertex_count) return error.MeshIndexOutOfBounds;
                remap[index] = 0;
            }
            var live_count: usize = 0;
            for (remap, 0..) |*mapped, old| {
                if (mapped.* == unused) continue;
                mapped.* = @intCast(live_count);
                if (live_count != old)
                    @memcpy(self.verts.items[live_count * 3 ..][0..3], self.verts.items[old * 3 ..][0..3]);
                live_count += 1;
            }
            self.verts.items.len = live_count * 3;
            if (live_count != vertex_count) {
                for (self.tris.items) |*index| index.* = remap[index.*];
            }
        }

        const normals = try self.allocator.alloc(f32, self.verts.items.len);
        errdefer self.allocator.free(normals);
        @memset(normals, 0);

        var ti: usize = 0;
        while (ti < self.tris.items.len) : (ti += 3) {
            const ia = self.tris.items[ti];
            const ib = self.tris.items[ti + 1];
            const ic = self.tris.items[ti + 2];
            const pa = self.vertex(ia);
            const pb = self.vertex(ib);
            const pc = self.vertex(ic);
            const cross = vec.cross(vec.sub(pb, pa), vec.sub(pc, pa));
            const unit = vec.areaUnitNormal(cross) orelse continue;
            for ([_]u32{ ia, ib, ic }) |index| {
                const i: usize = @as(usize, index) * 3;
                normals[i] += @floatCast(unit[0]);
                normals[i + 1] += @floatCast(unit[1]);
                normals[i + 2] += @floatCast(unit[2]);
            }
        }
        var vi: usize = 0;
        while (vi < normals.len) : (vi += 3) {
            const n: Vec3 = .{ normals[vi], normals[vi + 1], normals[vi + 2] };
            if (vec.normalize(n)) |unit| {
                normals[vi] = @floatCast(unit[0]);
                normals[vi + 1] = @floatCast(unit[1]);
                normals[vi + 2] = @floatCast(unit[2]);
            }
        }

        const verts = try self.verts.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(verts);
        const tris = try self.tris.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(tris);
        return Mesh.fromOwned(self.allocator, verts, normals, tris);
    }
};

/// Snapshot-local, bounded, write-once slots. A hash collision is a miss.
/// Mesh consumers can mutate their buffers, so hits return independent copies.
pub const ExtrudeCache = struct {
    const Entry = struct { loop: []Point3, sweep: [4]f64, mesh: Mesh };
    const Slot = std.atomic.Value(?*Entry);
    allocator: std.mem.Allocator,
    slots: [4096]Slot = @splat(.init(null)),

    pub fn deinit(self: *ExtrudeCache) void {
        for (&self.slots) |*slot| if (slot.load(.monotonic)) |entry| self.free(entry);
    }

    fn free(self: *ExtrudeCache, entry: *Entry) void {
        self.allocator.free(entry.loop);
        entry.mesh.deinit();
        self.allocator.destroy(entry);
    }

    fn remember(self: *ExtrudeCache, slot: *Slot, loop: []const Point3, sweep: [4]f64, mesh: Mesh) !void {
        const a = self.allocator;
        const entry = try a.create(Entry);
        errdefer a.destroy(entry);
        const points = try a.dupe(Point3, loop);
        errdefer a.free(points);
        entry.* = .{ .loop = points, .sweep = sweep, .mesh = try mesh.clone(a) };
        if (slot.cmpxchgStrong(null, entry, .release, .monotonic) != null) self.free(entry);
    }
};

pub threadlocal var extrude_cache: ?*ExtrudeCache = null;

/// Tessellate a closed planar loop swept along `direction * depth`.
///
/// Concave caps are ear-clipped after projection to the loop plane. All
/// triangle winding points away from the solid for either input-loop winding.
pub fn tessellateExtrude(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
) !Mesh {
    if (extrude_cache) |cache| if (base_loop.len <= 128) {
        const sweep = [4]f64{ direction[0], direction[1], direction[2], depth };
        const points = std.mem.sliceAsBytes(base_loop);
        const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, std.mem.asBytes(&sweep)), points);
        const slot = &cache.slots[@intCast(hash % cache.slots.len)];
        if (slot.load(.acquire)) |entry| {
            if (std.mem.eql(u8, points, std.mem.sliceAsBytes(entry.loop)) and
                std.mem.eql(u8, std.mem.asBytes(&sweep), std.mem.asBytes(&entry.sweep)))
                return entry.mesh.clone(allocator);
        } else {
            const mesh = try tessellateSimple(allocator, scratch, base_loop, direction, depth);
            cache.remember(slot, base_loop, sweep, mesh) catch {};
            return mesh;
        }
    };
    return tessellateSimple(allocator, scratch, base_loop, direction, depth);
}

fn tessellateSimple(allocator: std.mem.Allocator, scratch: std.mem.Allocator, base_loop: []const Point3, direction: Vec3, depth: f64) !Mesh {
    return tessellateExtrudePolicy(false, allocator, scratch, base_loop, direction, depth) catch |err| switch (err) {
        error.IncompleteGeometry => tessellateExtrudePolicy(true, allocator, scratch, base_loop, direction, depth) catch |retry| switch (retry) {
            error.InvalidPolygon, error.InvalidExtrude => error.IncompleteGeometry,
            else => retry,
        },
        else => err,
    };
}

/// Rounding moves each stored vertex on its own, so a sweep that leaves its cap
/// at a shallow angle can end up on the wrong side of it. Prove the solid as it
/// is stored. `rise` is the cosine between the sweep and the cap normal.
fn requireSolid(scratch: std.mem.Allocator, mesh: *Mesh, rise: f64) !void {
    if (!try @import("slab_source.zig").boundsStoredPrism(scratch, mesh.verts, mesh.tris)) return error.IncompleteGeometry;
    mesh.oblique = @abs(rise) < std.math.sqrt1_2;
}

fn sameStoredEdge(a: Point3, b: Point3, sweep: Vec3) bool {
    for (0..3) |k| {
        if (@as(f32, @floatCast(a[k])) != @as(f32, @floatCast(b[k])) or
            @as(f32, @floatCast(a[k] + sweep[k])) != @as(f32, @floatCast(b[k] + sweep[k]))) return false;
    }
    return true;
}

/// A zero-length stored edge can be removed from both caps together. Keep
/// original f64 endpoints for the plane, orientation and side checks.
pub fn compactStoredLoop(points: []Point3, sweep: Vec3) []Point3 {
    var n: usize = 0;
    for (points) |p| {
        if (n != 0 and sameStoredEdge(points[n - 1], p, sweep)) continue;
        points[n] = p;
        n += 1;
    }
    if (n > 1 and sameStoredEdge(points[0], points[n - 1], sweep)) n -= 1;
    return points[0..n];
}

/// One cap strategy without cache or implicit retry. Measured callers
/// must verify each result against their own source error budget.
pub fn tessellateExtrudePolicy(
    rendered_caps: bool,
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
) !Mesh {
    if (base_loop.len < 3 or !std.math.isFinite(depth) or @abs(depth) <= epsilon)
        return error.InvalidExtrude;
    const unit_dir = vec.normalize(direction) orelse return error.InvalidExtrude;
    const sweep = vec.scale(unit_dir, depth);
    const loop = try cleanLoop(scratch, base_loop);
    defer scratch.free(loop);
    if (loop.len < 3) return error.InvalidExtrude;

    const loop_normal = vec.newellUnitNormal(loop) orelse return error.InvalidExtrude;
    if (!isPlanar(loop, loop_normal, 1e-6)) return error.InvalidExtrude;
    const facing = vec.dot(loop_normal, sweep);
    if (@abs(facing) <= epsilon) return error.InvalidExtrude;

    const cap_tris = if (rendered_caps)
        try triangulateRenderedLoop(scratch, loop, loop_normal, sweep)
    else
        try triangulateLoopPolicy(scratch, loop, loop_normal, true);
    defer scratch.free(cap_tris);
    if (cap_tris.len == 0) return error.InvalidExtrude;

    try widenCaps(scratch, loop, loop_normal, sweep, cap_tris);
    if (loop.len > 128) {
        @import("coplanar_recut.zig").recutLargeCap(scratch, loop, loop_normal, sweep, cap_tris) catch {};
    }

    var builder: MeshBuilder = .{ .allocator = allocator };
    errdefer builder.deinit();
    const base_indices = try scratch.alloc(u32, loop.len);
    defer scratch.free(base_indices);
    const top_indices = try scratch.alloc(u32, loop.len);
    defer scratch.free(top_indices);
    for (loop, 0..) |p, i| {
        base_indices[i] = try builder.addVertex(p);
        top_indices[i] = try builder.addVertex(vec.add(p, sweep));
    }

    // Simple and holed extrusions have the same closed-shell contract.
    // Report a collapsed stored face rather than emitting an open solid.
    appendCheckedCaps(&builder, base_indices, top_indices, cap_tris, loop_normal, facing > 0) catch |err|
        return if (err == error.InvalidPolygon) error.IncompleteGeometry else err;
    appendExtrusionSides(&builder, base_indices, top_indices, 0, loop, sweep, false) catch |err|
        return if (err == error.InvalidPolygon) error.IncompleteGeometry else err;
    var result = try builder.finish();
    errdefer result.deinit();
    try requireSolid(scratch, &result, facing / depth);
    return result;
}

test "a cap that collapses at storage precision cannot leave an open extrusion" {
    const a = std.testing.allocator;
    const loop = [_]Point3{
        .{ 1e8, 0, 0 }, .{ 1e8 + 1, 0, 0 }, .{ 1e8 + 1, 1, 0 }, .{ 1e8, 1, 0 },
    };
    try std.testing.expectError(error.IncompleteGeometry, tessellateExtrude(a, a, &loop, .{ 0, 0, 1 }, 1));
}

test "stored cap retry removes only consecutive vertices coincident on both caps" {
    const a = std.testing.allocator;
    const loop = [_]Point3{ .{ -5, -5, 0 }, .{ 5, -5, 0 }, .{ 5, 5 - 1e-7, 0 }, .{ 5 - 1e-7, 5, 0 }, .{ -5, 5, 0 } };
    try std.testing.expectError(error.IncompleteGeometry, tessellateExtrude(a, a, &loop, .{ 0, 0, 1 }, 3));
    try std.testing.expect(!sameStoredEdge(loop[2], loop[3], .{ -5, 0, 3 }));
}

test "stored cap retry triangulates a fine star without losing boundary vertices" {
    const a = std.testing.allocator;
    const loop = try a.alloc(Point3, 15000);
    defer a.free(loop);
    for (loop, 0..) |*p, i| {
        const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / 15000;
        const radius: f64 = if (i % 2 == 0) 100 else 99.95;
        p.* = .{ @round(radius * @cos(angle) * 1e6) / 1e6, @round(radius * @sin(angle) * 1e6) / 1e6, 0 };
    }
    var mesh = try tessellateExtrude(a, a, loop, .{ 0, 0, 1 }, 3);
    defer mesh.deinit();
    try std.testing.expectEqual(30000, mesh.nv);
    try std.testing.expectEqual(59996, mesh.nt);
}

/// Tessellate an extrusion whose planar profile contains one or more holes.
///
/// Caps are triangulated after greedily bridging the hole rings into the
/// outer ring. Side walls are emitted for both the outer boundary and every
/// hole, with the hole walls wound toward the empty region. This handles
/// `IfcArbitraryProfileDefWithVoids` without constructing and subtracting
/// solids.
pub fn tessellateExtrudeWithHoles(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    outer_loop: []const Point3,
    hole_loops: []const []const Point3,
    direction: Vec3,
    depth: f64,
) !Mesh {
    return tessellateExtrudeWithHolesPolicy(false, allocator, scratch, outer_loop, hole_loops, direction, depth, null, null);
}

/// The same checked producer, with its actual first conversion measured.
/// The bound is relative to emitted interpreted f64 endpoints, not raw curves.
pub fn tessellateExtrudeWithHolesMeasured(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    outer_loop: []const Point3,
    hole_loops: []const []const Point3,
    direction: Vec3,
    depth: f64,
    measured: ?*?absolute.Bound,
) !Mesh {
    return tessellateExtrudeWithHolesPolicy(false, allocator, scratch, outer_loop, hole_loops, direction, depth, null, measured);
}

/// An original-sequence producer, never a geometric/source certificate.
/// The owning caller must validate its authentic source and entire shell, then
/// revalidate actual serialized endpoints/matrix before publication. No public
/// caller uses this entry until that occurrence-local proof is available.
pub fn tessellateExtrudeWithHolesUnvalidatedReference(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    outer_loop: []const Point3,
    hole_loops: []const []const Point3,
    direction: Vec3,
    depth: f64,
    diverged: ?*bool,
) !Mesh {
    if (diverged) |out| out.* = false;
    return tessellateExtrudeWithHolesPolicy(true, allocator, scratch, outer_loop, hole_loops, direction, depth, diverged, null);
}

fn tessellateExtrudeWithHolesPolicy(
    comptime reference: bool,
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    outer_loop: []const Point3,
    hole_loops: []const []const Point3,
    direction: Vec3,
    depth: f64,
    diverged: ?*bool,
    measured: ?*?absolute.Bound,
) !Mesh {
    if (measured) |out| out.* = null;
    var first_cast: absolute.Bound = .{ 0, 0, 0 };
    if (outer_loop.len < 3 or hole_loops.len == 0 or
        !std.math.isFinite(depth) or @abs(depth) <= epsilon)
        return error.InvalidExtrude;
    const unit_dir = vec.normalize(direction) orelse return error.InvalidExtrude;
    const sweep = vec.scale(unit_dir, depth);

    const outer = try cleanLoop(scratch, outer_loop);
    defer scratch.free(outer);
    if (outer.len < 3) return error.InvalidExtrude;
    const outer_normal = vec.newellUnitNormal(outer) orelse return error.InvalidExtrude;
    if (!isPlanar(outer, outer_normal, 1e-6)) return error.InvalidExtrude;
    const facing = vec.dot(outer_normal, sweep);
    if (@abs(facing) <= epsilon) return error.InvalidExtrude;

    const holes = try scratch.alloc([]Point3, hole_loops.len);
    defer scratch.free(holes);
    var holes_initialized: usize = 0;
    defer for (holes[0..holes_initialized]) |hole| scratch.free(hole);
    for (hole_loops, 0..) |hole_input, i| {
        const hole = try cleanLoop(scratch, hole_input);
        holes[i] = hole;
        holes_initialized += 1;
        if (hole.len < 3 or !isPlanar(hole, outer_normal, 1e-6))
            return error.InvalidExtrude;
        for (hole) |p| {
            if (@abs(vec.dot(vec.sub(p, outer[0]), outer_normal)) > 1e-6)
                return error.InvalidExtrude;
        }
    }

    const cap_tris = try triangulateWithHolesPolicy(reference, scratch, outer, holes, outer_normal, null, diverged);
    defer scratch.free(cap_tris);
    if (cap_tris.len == 0) return error.InvalidExtrude;

    var total_points = outer.len;
    for (holes) |hole| total_points += hole.len;
    const base_indices = try scratch.alloc(u32, total_points);
    defer scratch.free(base_indices);
    const top_indices = try scratch.alloc(u32, total_points);
    defer scratch.free(top_indices);

    var builder: MeshBuilder = .{ .allocator = allocator, .first_cast = if (measured != null) &first_cast else null };
    errdefer builder.deinit();
    var point_offset: usize = 0;
    for (outer) |p| {
        base_indices[point_offset] = try builder.addVertex(p);
        top_indices[point_offset] = try builder.addVertex(vec.add(p, sweep));
        point_offset += 1;
    }
    for (holes) |hole| {
        for (hole) |p| {
            base_indices[point_offset] = try builder.addVertex(p);
            top_indices[point_offset] = try builder.addVertex(vec.add(p, sweep));
            point_offset += 1;
        }
    }

    const outer_points_toward_top = facing > 0;
    appendCheckedCaps(&builder, base_indices, top_indices, cap_tris, outer_normal, outer_points_toward_top) catch |err| switch (err) {
        error.InvalidPolygon => {
            // A reference must keep its incidence/accumulation sequence. A
            // collapsed reference declines instead of selecting another field.
            if (reference) return error.InvalidPolygon;
            // An otherwise valid f64 ear may collapse or flip after storage as
            // f32. Retry with both rounded caps checked during ear selection.
            // This slower path is independently bounded and runs only when
            // the ordinary triangulation could not be emitted safely.
            builder.tris.clearRetainingCapacity();
            const rounded_tris = try triangulateWithHoles(scratch, outer, holes, outer_normal, sweep);
            defer scratch.free(rounded_tris);
            try appendCheckedCaps(&builder, base_indices, top_indices, rounded_tris, outer_normal, outer_points_toward_top);
        },
        else => return err,
    };

    try appendExtrusionSides(&builder, base_indices, top_indices, 0, outer, sweep, false);
    point_offset = outer.len;
    for (holes) |hole| {
        try appendExtrusionSides(
            &builder,
            base_indices,
            top_indices,
            point_offset,
            hole,
            sweep,
            true,
        );
        point_offset += hole.len;
    }
    var result = try builder.finish();
    errdefer result.deinit();
    if (!reference) try requireSolid(scratch, &result, facing / depth);
    if (measured) |out| out.* = first_cast;
    return result;
}

/// Tessellate a planar profile swept around an axis.
///
/// Angular subdivision uses a 0.5-radian ceiling and
/// tightens for large radii to respect its 0.1 linear deflection. Full turns
/// close the seam; partial turns receive triangulated start/end caps. Inner
/// loops bound voids and may wind either way.
pub fn tessellateRevolution(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    base_loop: []const Point3,
    axis_point: Point3,
    axis_direction: Vec3,
    angle: f64,
    linear_deflection: f64,
    angular_deflection: f64,
) !Mesh {
    return tessellateRevolutionWithQuality(allocator, scratch, base_loop, &.{}, axis_point, axis_direction, angle, linear_deflection, angular_deflection, null);
}

pub fn tessellateRevolutionWithQuality(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    base_loop: []const Point3,
    inner_loops: []const []const Point3,
    axis_point: Point3,
    axis_direction: Vec3,
    angle: f64,
    linear_deflection: f64,
    angular_deflection: f64,
    quality: ?@import("curve_quality.zig").Resolved,
) !Mesh {
    return tessellateRebasedRevolution(allocator, scratch, base_loop, inner_loops, axis_point, axis_direction, angle, linear_deflection, angular_deflection, quality, null);
}

pub fn tessellateRebasedRevolution(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    base_loop: []const Point3,
    inner_loops: []const []const Point3,
    axis_point: Point3,
    axis_direction: Vec3,
    angle: f64,
    linear_deflection: f64,
    angular_deflection: f64,
    quality: ?@import("curve_quality.zig").Resolved,
    rebase: ?struct { anchor: Point3, origin: Point3, input: Vec3 },
) !Mesh {
    if (base_loop.len < 3 or !std.math.isFinite(angle) or @abs(angle) <= epsilon)
        return error.InvalidRevolution;
    const axis = vec.normalize(axis_direction) orelse return error.InvalidRevolution;
    const outer = try cleanLoop(scratch, base_loop);
    defer scratch.free(outer);
    if (outer.len < 3) return error.InvalidRevolution;
    const profile_normal = vec.newellUnitNormal(outer) orelse return error.InvalidRevolution;

    // All loops in one list. Inner ones run opposite to the outer one, so the
    // same side winding faces out of the solid everywhere.
    var points: std.ArrayListUnmanaged(Point3) = .empty;
    defer points.deinit(scratch);
    try points.appendSlice(scratch, outer);
    const lengths = try scratch.alloc(usize, 1 + inner_loops.len);
    defer scratch.free(lengths);
    lengths[0] = outer.len;
    for (inner_loops, lengths[1..]) |input, *length| {
        const inner = try cleanLoop(scratch, input);
        defer scratch.free(inner);
        if (inner.len < 3) return error.InvalidRevolution;
        if (vec.dot(vec.newellNormal(inner), profile_normal) > 0) std.mem.reverse(Point3, inner);
        try points.appendSlice(scratch, inner);
        length.* = inner.len;
    }
    const loop = points.items;
    const following = try scratch.alloc(usize, loop.len);
    defer scratch.free(following);
    var loop_start: usize = 0;
    for (lengths) |length| {
        for (following[loop_start..][0..length], loop_start + 1..) |*next, i| next.* = i;
        following[loop_start + length - 1] = loop_start;
        loop_start += length;
    }

    const limits = @import("revolution_limits.zig");
    const abs_angle = @abs(angle);
    if (abs_angle > limits.max_angle or !isFinitePoint(axis_point)) return error.InvalidRevolution;
    const full_turn = @abs(abs_angle - limits.full_turn) <= limits.full_turn_tolerance;
    // The profile and the axis define a meridian plane. Signed radii
    // distinguish a pole from a crossing, even for an oblique axis.
    const plane_tolerance = @sqrt(std.math.floatEps(f64));
    if (@abs(vec.dot(axis, profile_normal)) > plane_tolerance) return error.InvalidRevolution;
    const across = vec.normalize(vec.cross(axis, profile_normal)) orelse return error.InvalidRevolution;
    const radii = try scratch.alloc(f64, loop.len);
    defer scratch.free(radii);
    var reach: f64 = 0;
    for (loop) |p| reach = @max(reach, vec.length(vec.sub(p, axis_point)));
    // Points are still f64. Account for cancellation when constructing
    // and subtracting the anchor, projected onto the radial direction.
    // An axial shift cannot perturb a coordinate perpendicular to the axis.
    var anchor_magnitude: f64 = 0;
    var placement_magnitude: f64 = 0;
    if (rebase) |source| {
        for (axis, across, source.anchor, source.origin, source.input) |a, n, anchor, origin, input| {
            placement_magnitude += @abs(n) * input;
            if (a != 0) anchor_magnitude += @abs(n) * (@abs(anchor) + @abs(origin));
        }
    }
    var side: f64 = 0;
    var max_radius: f64 = 0;
    var ambiguous: f64 = 0;
    for (loop, radii) |p, *radius| {
        const rel = vec.sub(p, axis_point);
        if (@abs(vec.dot(rel, profile_normal)) > plane_tolerance * reach) return error.InvalidRevolution;
        const signed = vec.dot(rel, across);
        // Only this point's dot product can contribute further roundoff.
        var magnitude = anchor_magnitude;
        for (rel, across) |x, n| magnitude += @abs(x * n);
        // Near contact the point and axis share the large local offset.
        // Budget one epsilon per input for conversion and placement, without
        // charging the full anchor construction cost again for that offset.
        const tolerance = @max(limits.roundoff(magnitude), 2 * std.math.floatEps(f64) * placement_magnitude);
        radius.* = if (@abs(signed) <= tolerance) 0 else @abs(signed);
        if (radius.* == 0) {
            ambiguous = @max(ambiguous, tolerance);
            continue;
        }
        if (side * signed < 0) return error.InvalidRevolution;
        side = std.math.sign(signed);
        max_radius = @max(max_radius, radius.*);
    }
    // As in authoring, reject a distant anchor if its uncertainty at a
    // possible pole exceeds the radial resolution of the output mesh.
    if (side == 0 or ambiguous > std.math.floatEps(f32) * max_radius) return error.InvalidRevolution;
    const radial_x = vec.scale(across, side);
    // across x axis points along the outer loop normal.
    const reverse_sides = side * angle > 0;
    // A single half-turn chord would put both caps in the same plane.
    const min_segments: u32 = if (full_turn) 3 else if (abs_angle >= std.math.pi) 2 else 1;
    const segments: usize = if (quality) |requested|
        try requested.segments(max_radius, abs_angle, min_segments)
    else legacy: {
        const max_step = revolutionStep(max_radius, linear_deflection, angular_deflection);
        const required = @ceil(abs_angle / max_step);
        if (!std.math.isFinite(required) or required >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return error.MeshTooLarge;
        break :legacy @max(@as(usize, @intFromFloat(required)), min_segments);
    };
    const rings = if (full_turn) segments else std.math.add(usize, segments, 1) catch return error.MeshTooLarge;
    const point_count = std.math.mul(usize, rings, loop.len) catch return error.MeshTooLarge;
    // Two side triangles per segment/profile edge, plus at most two caps.
    const side_count = std.math.mul(usize, std.math.mul(usize, segments, loop.len) catch return error.MeshTooLarge, 2) catch return error.MeshTooLarge;
    const cap_count = if (full_turn) 0 else std.math.mul(usize, loop.len + 2 * inner_loops.len - 2, 2) catch return error.MeshTooLarge;
    try Mesh.checkCounts(point_count, std.math.add(usize, side_count, cap_count) catch return error.MeshTooLarge);
    if (point_count > std.math.maxInt(usize) / @sizeOf(u32)) return error.MeshTooLarge;

    // Even a full turn, which has no caps, needs voids inside the profile.
    const cap_tris: [][3]u32 = if (inner_loops.len != 0) voided: {
        const inner = try scratch.alloc([]Point3, inner_loops.len);
        defer scratch.free(inner);
        var offset = outer.len;
        for (inner, lengths[1..]) |*ring, length| {
            ring.* = loop[offset..][0..length];
            offset += length;
        }
        break :voided try triangulateWithHoles(scratch, outer, inner, profile_normal, null);
    } else if (full_turn) &.{} else try triangulateLoop(scratch, outer, profile_normal);
    defer scratch.free(cap_tris);

    var builder: MeshBuilder = .{ .allocator = allocator };
    errdefer builder.deinit();
    const indices = try scratch.alloc(u32, point_count);
    defer scratch.free(indices);

    // A pole has one stationary index across all rings. On a full turn
    // an isolated contact has two separate fans meeting at the same point.
    // Give each its own pole so their links and normals stay independent.
    // On a partial turn the caps connect the two fans at a single vertex.
    const outgoing = try scratch.alloc(?u32, loop.len);
    defer scratch.free(outgoing);
    @memset(outgoing, null);
    const step = angle / @as(f64, @floatFromInt(segments));
    for (0..rings) |ring| {
        const radial = rotateAroundAxis(radial_x, axis, step * @as(f64, @floatFromInt(ring)));
        for (loop, radii, 0..) |p, radius, i| {
            const index = &indices[ring * loop.len + i];
            if (ring != 0 and radius == 0) {
                index.* = indices[i];
                continue;
            }
            const centre = vec.add(axis_point, vec.scale(axis, vec.dot(vec.sub(p, axis_point), axis)));
            index.* = try builder.addVertex(vec.add(centre, vec.scale(radial, radius)));
        }
    }
    if (full_turn) {
        for (following, 0..) |i, prev| {
            if (radii[i] == 0 and radii[prev] > 0 and radii[following[i]] > 0)
                outgoing[i] = try builder.addVertex(builder.vertex(indices[i]));
        }
    }

    for (0..segments) |segment| {
        const next_ring = if (full_turn) (segment + 1) % rings else segment + 1;
        const theta = step * @as(f64, @floatFromInt(segment));
        const radial = rotateAroundAxis(radial_x, axis, theta);
        const chord = vec.sub(rotateAroundAxis(radial_x, axis, theta + step), radial);
        for (following, 0..) |j, i| {
            if (radii[i] == 0 and radii[j] == 0) continue;
            const a = outgoing[i] orelse indices[segment * loop.len + i];
            const b = indices[segment * loop.len + j];
            const c = indices[next_ring * loop.len + j];
            const d = outgoing[i] orelse indices[next_ring * loop.len + i];
            // Each swept edge is a planar trapezoid, or one triangle
            // at a pole. Never silently discard a collapsed f32 face.
            const edge = vec.add(vec.scale(axis, vec.dot(vec.sub(loop[j], loop[i]), axis)), vec.scale(radial, radii[j] - radii[i]));
            const normal = if (reverse_sides) vec.cross(chord, edge) else vec.cross(edge, chord);
            if (b != c) try builder.addTriangleChecked(a, if (reverse_sides) c else b, if (reverse_sides) b else c, normal);
            if (a != d) try builder.addTriangleChecked(a, if (reverse_sides) d else c, if (reverse_sides) c else d, normal);
        }
    }

    if (!full_turn) {
        const start_normal = if (reverse_sides) profile_normal else vec.scale(profile_normal, -1);
        const end_normal = vec.scale(rotateAroundAxis(start_normal, axis, angle), -1);
        const end = segments * loop.len;
        for (cap_tris) |tri| {
            const first = if (reverse_sides) tri[0] else tri[2];
            const last = if (reverse_sides) tri[2] else tri[0];
            try builder.addTriangleChecked(indices[first], indices[tri[1]], indices[last], start_normal);
            try builder.addTriangleChecked(indices[end + last], indices[end + tri[1]], indices[end + first], end_normal);
        }
    }
    return builder.finish();
}

// Bound the quadratic validation and the potentially cubic bridged ear clip.
// Large simple convex rings retain the linear fan path.
// Independently clipped neighboring fragments can differ by f32 rounding.
// Use the same absolute tolerance as plane classification for their shared edge.
// Positive triangles whose oriented internal edges cancel and whose remaining
// boundary is exactly the original loops cover each material region once.
// This catches invalid ears, lost collinear edges, and accidentally filled holes.
/// Merge mesh fragments; frees `pieces` on success, leaves them intact on failure.
pub fn mergePieces(allocator: std.mem.Allocator, scratch: std.mem.Allocator, pieces: *std.ArrayListUnmanaged(Mesh)) !Mesh {
    if (pieces.items.len == 0) return error.EmptyMesh;
    if (pieces.items.len == 1) {
        const only = pieces.items[0];
        pieces.deinit(scratch);
        return only;
    }

    var total_nv: usize = 0;
    var total_nt: usize = 0;
    for (pieces.items) |m| {
        total_nv = std.math.add(usize, total_nv, m.nv) catch return error.MeshTooLarge;
        total_nt = std.math.add(usize, total_nt, m.nt) catch return error.MeshTooLarge;
    }
    try Mesh.checkCounts(total_nv, total_nt);
    const verts = try allocator.alloc(f32, total_nv * 3);
    errdefer allocator.free(verts);
    const norms = try allocator.alloc(f32, total_nv * 3);
    errdefer allocator.free(norms);
    const tris = try allocator.alloc(u32, total_nt * 3);
    errdefer allocator.free(tris);

    // Safe to consume pieces after fallible allocations succeed.
    var voff: u32 = 0;
    var toff: usize = 0;
    for (pieces.items) |*m| {
        @memcpy(verts[@as(usize, voff) * 3 ..][0 .. @as(usize, m.nv) * 3], m.verts);
        @memcpy(norms[@as(usize, voff) * 3 ..][0 .. @as(usize, m.nv) * 3], m.norms);
        var t: u32 = 0;
        while (t < m.nt) : (t += 1) {
            tris[toff + @as(usize, t) * 3 + 0] = m.tris[@as(usize, t) * 3 + 0] + voff;
            tris[toff + @as(usize, t) * 3 + 1] = m.tris[@as(usize, t) * 3 + 1] + voff;
            tris[toff + @as(usize, t) * 3 + 2] = m.tris[@as(usize, t) * 3 + 2] + voff;
        }
        voff += m.nv;
        toff += @as(usize, m.nt) * 3;
        m.deinit();
    }
    pieces.deinit(scratch);
    return Mesh.fromOwned(allocator, verts, norms, tris);
}

/// Reject loops that touch or cross themselves. True when weakly convex.
pub fn requireSimpleLoop(points: []const Point2) !bool {
    // The O(n) convex check also excludes self-intersecting stars. Preserve the
    // existing clipping path and avoid quadratic validation for large circles.
    if (@import("convex_loop.zig").weakConvexWinding(points) != null) return true;

    // Bound the quadratic simplicity check and cubic worst-case ear clipping.
    // Exceeding support limits must fail explicitly, never return an uncut mesh.
    if (points.len > max_decomposed_prism_points) return error.MeshTooLarge;
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        const c = points[(i + 2) % points.len];
        if (@abs(orient(a, b, c)) <= epsilon and
            (b[0] - a[0]) * (c[0] - b[0]) + (b[1] - a[1]) * (c[1] - b[1]) < 0)
            return error.InvalidPolygon;
        for (i + 1..points.len) |j| {
            if (j == i + 1 or (i == 0 and j == points.len - 1)) continue;
            if (segmentsTouch(a, b, points[j], points[(j + 1) % points.len]))
                return error.InvalidPolygon;
        }
    }
    return false;
}

const max_decomposed_prism_points = 256;
fn segmentsTouch(a: Point2, b: Point2, c: Point2, d: Point2) bool {
    if (maxF64(a[0], b[0]) < minF64(c[0], d[0]) - epsilon or
        maxF64(c[0], d[0]) < minF64(a[0], b[0]) - epsilon or
        maxF64(a[1], b[1]) < minF64(c[1], d[1]) - epsilon or
        maxF64(c[1], d[1]) < minF64(a[1], b[1]) - epsilon) return false;
    if (pointOnSegment(a, c, d) or pointOnSegment(b, c, d) or
        pointOnSegment(c, a, b) or pointOnSegment(d, a, b)) return true;
    const ab_c = orient(a, b, c);
    const ab_d = orient(a, b, d);
    const cd_a = orient(c, d, a);
    const cd_b = orient(c, d, b);
    return ((ab_c > 0 and ab_d < 0) or (ab_c < 0 and ab_d > 0)) and
        ((cd_a > 0 and cd_b < 0) or (cd_a < 0 and cd_b > 0));
}

fn revolutionStep(radius: f64, linear_deflection: f64, angular_deflection: f64) f64 {
    var step = if (angular_deflection > epsilon) angular_deflection else 0.5;
    if (radius > epsilon and linear_deflection > epsilon and linear_deflection < radius) {
        const sagitta_step = 2.0 * std.math.acos(
            std.math.clamp(1.0 - linear_deflection / radius, -1.0, 1.0),
        );
        if (sagitta_step > epsilon) step = minF64(step, sagitta_step);
    }
    return std.math.clamp(step, 1e-3, std.math.pi);
}

fn appendCheckedCaps(
    builder: *MeshBuilder,
    base_indices: []const u32,
    top_indices: []const u32,
    triangles: []const [3]u32,
    outer_normal: Vec3,
    outer_points_toward_top: bool,
) !void {
    const top_normal = if (outer_points_toward_top) outer_normal else vec.scale(outer_normal, -1);
    const base_normal = vec.scale(top_normal, -1);
    for (triangles) |tri| {
        if (outer_points_toward_top) {
            try builder.addTriangleChecked(base_indices[tri[2]], base_indices[tri[1]], base_indices[tri[0]], base_normal);
            try builder.addTriangleChecked(top_indices[tri[0]], top_indices[tri[1]], top_indices[tri[2]], top_normal);
        } else {
            try builder.addTriangleChecked(base_indices[tri[0]], base_indices[tri[1]], base_indices[tri[2]], base_normal);
            try builder.addTriangleChecked(top_indices[tri[2]], top_indices[tri[1]], top_indices[tri[0]], top_normal);
        }
    }
}

fn appendExtrusionSides(
    builder: *MeshBuilder,
    base_indices: []const u32,
    top_indices: []const u32,
    offset: usize,
    loop: []const Point3,
    sweep: Vec3,
    is_hole: bool,
) !void {
    const loop_normal = vec.newellUnitNormal(loop) orelse return error.InvalidExtrude;
    var forward = vec.dot(loop_normal, sweep) > 0;
    if (is_hole) forward = !forward;
    for (0..loop.len) |i| {
        const j = (i + 1) % loop.len;
        const bi = base_indices[offset + i];
        const bj = base_indices[offset + j];
        const ti = top_indices[offset + i];
        const tj = top_indices[offset + j];
        const side_normal = vec.cross(vec.sub(loop[j], loop[i]), sweep);
        const expected = if (forward) side_normal else vec.scale(side_normal, -1);
        if (forward) {
            try builder.addTriangleChecked(bi, bj, tj, expected);
            try builder.addTriangleChecked(bi, tj, ti, expected);
        } else {
            try builder.addTriangleChecked(bi, tj, bj, expected);
            try builder.addTriangleChecked(bi, ti, tj, expected);
        }
    }
}

fn cleanLoop(allocator: std.mem.Allocator, input: []const Point3) ![]Point3 {
    var out: std.ArrayListUnmanaged(Point3) = .empty;
    errdefer out.deinit(allocator);
    for (input) |p| {
        if (!isFinitePoint(p)) return error.InvalidPoint;
        if (out.items.len == 0 or vec.length(vec.sub(p, out.items[out.items.len - 1])) > epsilon)
            try out.append(allocator, p);
    }
    if (out.items.len > 1 and vec.length(vec.sub(out.items[0], out.items[out.items.len - 1])) <= epsilon)
        _ = out.pop();
    return out.toOwnedSlice(allocator);
}

/// Keep projected predicates independent of the project unit for small
/// profiles. Use a common binary scale for all rings so no coordinates are
/// rounded by the rescaling. Indices still address the original vertices.
fn conditionProjectionFactor(points: []Point2) f64 {
    var extent: f64 = 0;
    for (points) |p| extent = @max(extent, @abs(p[0]), @abs(p[1]));
    if (!(extent > 0 and extent < 1)) return 1;
    const factor = std.math.scalbn(@as(f64, 1), -std.math.ilogb(extent));
    for (points) |*p| p.* = .{ p[0] * factor, p[1] * factor };
    return factor;
}

fn conditionProjection(points: []Point2) void {
    _ = conditionProjectionFactor(points);
}

pub fn triangulateLoop(
    allocator: std.mem.Allocator,
    loop: []const Point3,
    normal: Vec3,
) ![][3]u32 {
    return triangulateLoopPolicy(allocator, loop, normal, false);
}

fn triangulateLoopPolicy(
    allocator: std.mem.Allocator,
    loop: []const Point3,
    normal: Vec3,
    extrusion: bool,
) ![][3]u32 {
    if (loop.len > std.math.maxInt(u32)) return error.MeshTooLarge;
    const axis: Vec3 = if (@abs(normal[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const u = vec.normalize(vec.cross(axis, normal)) orelse return error.InvalidPolygon;
    const v = vec.cross(normal, u);
    const points = try allocator.alloc(Point2, loop.len);
    defer allocator.free(points);
    for (loop, 0..) |p, i| {
        const rel = vec.sub(p, loop[0]);
        points[i] = .{ vec.dot(rel, u), vec.dot(rel, v) };
    }

    conditionProjection(points);
    if (convexFanWinding(points)) |clockwise| {
        const tris = try allocator.alloc([3]u32, points.len - 2);
        // Use a deterministic anchor and final triangle. The tested profiles
        // match ear clipping's order, but floating-point containment tests can
        // choose different ears for extremely ill-conditioned coordinates.
        const anchor = ringIndex(points.len - 1, points.len, clockwise);
        for (tris[0 .. tris.len - 1], 0..) |*tri, i| {
            tri.* = .{ anchor, ringIndex(i, points.len, clockwise), ringIndex(i + 1, points.len, clockwise) };
        }
        tris[tris.len - 1] = .{
            ringIndex(points.len - 3, points.len, clockwise),
            ringIndex(points.len - 2, points.len, clockwise),
            anchor,
        };
        return tris;
    }

    var ring: std.ArrayListUnmanaged(u32) = .empty;
    defer ring.deinit(allocator);
    for (0..loop.len) |i| try ring.append(allocator, @intCast(i));
    return earClipRing(allocator, points, ring.items, extrusion);
}

fn ringIndex(index: usize, len: usize, clockwise: bool) u32 {
    return @intCast(if (clockwise) len - 1 - index else index);
}

fn upperHalf(edge: Point2) bool {
    return edge[1] > 0 or (edge[1] == 0 and edge[0] >= 0);
}

/// Verify strict convexity in O(n). Equal turn signs alone also accept stars:
/// edge directions must make exactly one full turn. Collinear, tiny, or
/// non-finite turns use the existing ear clipper instead. This is only used
/// for a single ring, never the bridged rings produced for holes.
fn convexFanWinding(points: []const Point2) ?bool {
    if (points.len < 3 or points.len > std.math.maxInt(u32)) return null;
    var clockwise: ?bool = null;
    var wraps: usize = 0;
    for (points, 0..) |a, i| {
        const b = points[(i + 1) % points.len];
        const c = points[(i + 2) % points.len];
        const turn = orient(a, b, c);
        if (!std.math.isFinite(turn) or @abs(turn) <= epsilon) return null;
        const cw = turn < 0;
        if (clockwise) |previous| {
            if (previous != cw) return null;
        } else clockwise = cw;
        const first: Point2 = .{ b[0] - a[0], b[1] - a[1] };
        const second: Point2 = .{ c[0] - b[0], c[1] - b[1] };
        if (upperHalf(first) != upperHalf(second) and upperHalf(second) != cw) {
            wraps += 1;
            if (wraps > 1) return null;
        }
    }
    if (wraps != 1) return null;

    // A well-conditioned local turn does not guarantee that every triangle
    // from this particular anchor exceeds the ear clipper's area tolerance.
    const cw = clockwise.?;
    const anchor = points[ringIndex(points.len - 1, points.len, cw)];
    for (0..points.len - 2) |i| {
        const area = orient(anchor, points[ringIndex(i, points.len, cw)], points[ringIndex(i + 1, points.len, cw)]);
        if (!std.math.isFinite(area) or area <= epsilon) return null;
    }
    return cw;
}

pub fn triangulateWithHoles(
    allocator: std.mem.Allocator,
    outer: []const Point3,
    holes: []const []Point3,
    normal: Vec3,
    rounded_sweep: ?Vec3,
) ![][3]u32 {
    return triangulateWithHolesPolicy(false, allocator, outer, holes, normal, rounded_sweep, null);
}

fn triangulateWithHolesPolicy(
    comptime reference: bool,
    allocator: std.mem.Allocator,
    outer: []const Point3,
    holes: []const []Point3,
    normal: Vec3,
    rounded_sweep: ?Vec3,
    diverged: ?*bool,
) ![][3]u32 {
    const axis: Vec3 = if (@abs(normal[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const u = vec.normalize(vec.cross(axis, normal)) orelse return error.InvalidPolygon;
    const v = vec.cross(normal, u);

    var total_points = outer.len;
    for (holes) |hole| total_points = std.math.add(usize, total_points, hole.len) catch return error.MeshTooLarge;
    if (total_points > std.math.maxInt(u32)) return error.MeshTooLarge;
    const points = try allocator.alloc(Point2, total_points);
    defer allocator.free(points);
    var point_offset: usize = 0;
    for (outer) |p| {
        const rel = vec.sub(p, outer[0]);
        points[point_offset] = .{ vec.dot(rel, u), vec.dot(rel, v) };
        point_offset += 1;
    }
    for (holes) |hole| {
        for (hole) |p| {
            const rel = vec.sub(p, outer[0]);
            points[point_offset] = .{ vec.dot(rel, u), vec.dot(rel, v) };
            point_offset += 1;
        }
    }
    conditionProjection(points);
    const hole_lens = try allocator.alloc(usize, holes.len);
    defer allocator.free(hole_lens);
    for (holes, 0..) |hole, i| hole_lens[i] = hole.len;
    var work_left: usize = bridge_holes.max_work;
    if (rounded_sweep) |sweep| {
        const winding = try allocator.alloc(bool, holes.len + 1);
        defer allocator.free(winding);
        var offset: usize = 0;
        for (winding, 0..) |*w, i| {
            const len = if (i == 0) outer.len else hole_lens[i - 1];
            w.* = signedArea(points[offset..][0..len]) > 0;
            offset += len;
        }
        const source = try allocator.alloc(Point3, total_points);
        defer allocator.free(source);
        const base = try allocator.alloc(Point3, total_points);
        defer allocator.free(base);
        const top = try allocator.alloc(Point3, total_points);
        defer allocator.free(top);
        point_offset = 0;
        for (0..holes.len + 1) |li| {
            const loop = if (li == 0) outer else holes[li - 1];
            for (loop) |p| {
                const end = vec.add(p, sweep);
                source[point_offset] = p;
                for (0..3) |dimension| {
                    base[point_offset][dimension] = @as(f32, @floatCast(p[dimension]));
                    top[point_offset][dimension] = @as(f32, @floatCast(end[dimension]));
                }
                if (!isFinitePoint(base[point_offset]) or !isFinitePoint(top[point_offset]))
                    return error.InvalidPolygon;
                point_offset += 1;
            }
        }
        // Quantization must preserve ring winding and keep the boundaries
        // simple and disjoint at both ends. Validate the top, then build a
        // visible bridge ring on the rounded base. Both passes are bounded.
        for ([_][]const Point3{ top, base }, 0..) |surface, side| {
            const origin = surface[0];
            for (surface, 0..) |p, i| {
                const rel = vec.sub(p, origin);
                points[i] = .{ vec.dot(rel, u), vec.dot(rel, v) };
            }
            conditionProjection(points);
            var surface_offset: usize = 0;
            for (winding, 0..) |original, i| {
                const len = if (i == 0) outer.len else hole_lens[i - 1];
                const area = signedArea(points[surface_offset..][0..len]);
                if (!std.math.isFinite(area) or @abs(area) <= epsilon or (area > 0) != original)
                    return error.InvalidPolygon;
                surface_offset += len;
            }
            if (side == 0) try bridge_holes.validate(epsilon, allocator, points, outer.len, hole_lens);
        }
        const ring = try bridge_holes.build(epsilon, allocator, points, outer.len, hole_lens);
        defer allocator.free(ring);
        const rounded: RoundedCaps = .{
            .source = source,
            .base = base,
            .top = top,
            .normal = normal,
            .drop = dominantAxis(normal),
        };
        return earClipRingPolicy(false, allocator, points, ring, .{ .work_left = &work_left, .rounded = &rounded });
    }
    if (!reference and holes.len >= 16) {
        const spatial_tris = spatial_holes.triangulateSpatial(epsilon, allocator, points, outer.len, hole_lens) catch |err| switch (err) {
            error.MeshTooLarge => return triangulateRings(allocator, outer, holes, .{ 0, 0, 0 }, normal),
            else => return err,
        };
        errdefer allocator.free(spatial_tris);
        try relaxDiagonals(allocator, points, spatial_tris);
        return spatial_tris;
    }
    const built = if (reference)
        bridge_holes.buildUnvalidatedReference(epsilon, allocator, points, outer.len, hole_lens, diverged)
    else
        bridge_holes.build(epsilon, allocator, points, outer.len, hole_lens);
    const ring = built catch |err| {
        if (reference or err != error.MeshTooLarge) return err;
        const spatial_tris = spatial_holes.triangulateSpatial(epsilon, allocator, points, outer.len, hole_lens) catch |serr| switch (serr) {
            error.MeshTooLarge => return triangulateRings(allocator, outer, holes, .{ 0, 0, 0 }, normal),
            else => return serr,
        };
        errdefer allocator.free(spatial_tris);
        try relaxDiagonals(allocator, points, spatial_tris);
        return spatial_tris;
    };
    defer allocator.free(ring);
    const tris = earClipRingPolicy(reference, allocator, points, ring, .{ .work_left = &work_left, .diverged = diverged }) catch |err|
        return if (reference or err != error.MeshTooLarge) err else triangulateRings(allocator, outer, holes, .{ 0, 0, 0 }, normal);
    errdefer allocator.free(tris);
    if (!reference) try relaxDiagonals(allocator, points, tris);
    return tris;
}

/// Swap diagonals towards a Delaunay triangulation. Ears between a curved
/// outline and its void are otherwise needles too thin for f32 storage.
/// Edge `3 * i + k` runs from corner k of triangle i to the next corner.
fn relaxDiagonals(allocator: std.mem.Allocator, points: []const Point2, tris: [][3]u32) !void {
    if (tris.len < 2) return;
    const none = std.math.maxInt(u32);
    const count = std.math.mul(usize, 3, tris.len) catch return error.MeshTooLarge;
    if (count >= none) return error.MeshTooLarge;
    // The same edge seen from the triangle on its other side.
    const twins = try allocator.alloc(u32, count);
    defer allocator.free(twins);
    @memset(twins, none);
    // Edges to look at, each at most once at a time.
    var pending: std.ArrayListUnmanaged(u32) = try .initCapacity(allocator, count);
    defer pending.deinit(allocator);
    const queued = try allocator.alloc(bool, count);
    defer allocator.free(queued);
    @memset(queued, false);
    {
        const Side = struct { ends: u64, edge: u32 };
        const sides = try allocator.alloc(Side, count);
        defer allocator.free(sides);
        for (sides, 0..) |*side, e| {
            const a = tris[e / 3][e % 3];
            const b = tris[e / 3][(e + 1) % 3];
            side.* = .{ .ends = @as(u64, @min(a, b)) << 32 | @max(a, b), .edge = @intCast(e) };
        }
        std.mem.sortUnstable(Side, sides, {}, struct {
            fn before(_: void, p: Side, q: Side) bool {
                return p.ends < q.ends;
            }
        }.before);
        var start: usize = 0;
        while (start < count) {
            var end = start + 1;
            while (end < count and sides[end].ends == sides[start].ends) end += 1;
            const same = sides[start..end];
            start = end;
            if (same.len != 2) continue;
            const e = same[0].edge;
            const f = same[1].edge;
            // Neighbours run along their common edge in opposite directions.
            if (tris[e / 3][e % 3] == tris[f / 3][f % 3]) continue;
            twins[e] = f;
            twins[f] = e;
            pending.appendAssumeCapacity(e);
            queued[e] = true;
        }
    }
    // Each swap improves the triangulation, so the work ends on its own; the
    // bound only stops cocircular points from cycling through rounding.
    var swaps_left = tris.len *| tris.len;
    while (pending.pop()) |e| {
        queued[e] = false;
        const f = twins[e];
        if (f == none) continue;
        const i = e / 3;
        const j = f / 3;
        const a = tris[i][e % 3];
        const b = tris[i][(e + 1) % 3];
        const c = tris[i][(e + 2) % 3];
        const d = tris[j][(f + 2) % 3];
        if (!insideCircle(points[a], points[b], points[c], points[d]) or
            orient(points[a], points[d], points[c]) <= epsilon or orient(points[d], points[b], points[c]) <= epsilon) continue;
        if (swaps_left == 0) return;
        swaps_left -= 1;
        const bc = twins[3 * i + (e + 1) % 3];
        const ca = twins[3 * i + (e + 2) % 3];
        const ad = twins[3 * j + (f + 1) % 3];
        const db = twins[3 * j + (f + 2) % 3];
        tris[i] = .{ a, d, c };
        tris[j] = .{ d, b, c };
        twins[3 * i + 1] = 3 * j + 2;
        twins[3 * j + 2] = 3 * i + 1;
        // The four edges around the swapped one have a new neighbour.
        for ([_]u32{ 3 * i, 3 * i + 2, 3 * j, 3 * j + 1 }, [_]u32{ ad, ca, db, bc }) |edge, twin| {
            twins[edge] = twin;
            if (twin == none) continue;
            twins[twin] = edge;
            if (queued[edge]) continue;
            queued[edge] = true;
            pending.appendAssumeCapacity(edge);
        }
    }
}

/// Whether d lies clearly inside the circle through counter-clockwise a, b, c.
fn insideCircle(a: Point2, b: Point2, c: Point2, d: Point2) bool {
    var m: [3][3]f64 = undefined;
    var size: f64 = 0;
    for ([_]Point2{ a, b, c }, &m) |p, *row| {
        const x = p[0] - d[0];
        const y = p[1] - d[1];
        row.* = .{ x, y, x * x + y * y };
        size = @max(size, row[2]);
    }
    return vec.dot(m[0], vec.cross(m[1], m[2])) > 1e-9 * size * size;
}

/// Squared height of a triangle over its longest side, and that side squared.
fn lowestHeight(p: Point3, q: Point3, r: Point3) [2]f64 {
    const pq = vec.sub(q, p);
    const pr = vec.sub(r, p);
    const qr = vec.sub(r, q);
    const normal = vec.cross(pq, pr);
    const longest = @max(vec.dot(pq, pq), vec.dot(pr, pr), vec.dot(qr, qr));
    return .{ vec.dot(normal, normal) / longest, longest };
}

/// Ears along a fine arc or a long tangent edge can be too low to survive a
/// placement far from the origin. Recut such a cap inside the same outline so
/// that its lowest triangle is as high as possible, or better proportioned
/// for extreme needles. Require at least a twofold gain in the chosen score.
///
/// A cut of a simple outline into triangles that all keep its winding
/// cannot overlap. Check simplicity and winding in the same projection.
fn widenCaps(scratch: std.mem.Allocator, loop: []const Point3, normal: Vec3, sweep: Vec3, tris: [][3]u32) !void {
    const n = loop.len;
    // The search is cubic.
    if (n < 4 or n > 128 or tris.len != n - 2) return;
    var extent: f64 = 0;
    for (loop) |p| {
        const d = vec.sub(p, loop[0]);
        extent = @max(extent, vec.dot(d, d));
    }
    var lowest = std.math.inf(f64);
    var needle = false;
    var aspect = std.math.inf(f64);
    for (tris) |t| {
        const height, const longest = lowestHeight(loop[t[0]], loop[t[1]], loop[t[2]]);
        lowest = @min(lowest, height);
        aspect = @min(aspect, height / longest);
        needle = needle or height < 0x1p-24 * extent or height < 0x1p-20 * longest;
    }
    if (!needle) return;
    // Two small fillets on a long edge can force a low ear in every cut.
    // For extreme aspect ratios, keep the height (up to rounding of the
    // arc samples) and instead maximize the worst height-to-edge ratio.
    const allow_shape = aspect < 0x1p-30;
    // Every triangulation includes an ear on three consecutive corners.
    // Regular circles often cannot improve on their existing ears.
    for (0..n - 2) |i| {
        const h, const length = lowestHeight(loop[i], loop[i + 1], loop[i + 2]);
        if (h > 4 * lowest or (allow_shape and h >= 0.999999 * lowest and h > 4 * aspect * length)) break;
    } else return;

    const stored = try scratch.alloc(Point3, 2 * n);
    defer scratch.free(stored);
    for (loop, stored[0..n], stored[n..]) |p, *b, *t| for (0..3) |k| {
        b[k] = @as(f32, @floatCast(p[k]));
        t[k] = @as(f32, @floatCast(p[k] + sweep[k]));
        if (!std.math.isFinite(b[k]) or !std.math.isFinite(t[k])) return;
    };
    const caps: RoundedCaps = .{ .source = loop, .base = stored[0..n], .top = stored[n..], .normal = normal, .drop = dominantAxis(normal) };

    if (!simpleCaps(caps)) return;

    // For the part of the outline from i to j, the best minimum score and the
    // apex on edge i-j that gives it. Zero means no acceptable cut.
    const Part = struct { score: f64, apex: u32 };
    const parts = try scratch.alloc(Part, n * n);
    defer scratch.free(parts);
    for (0..n - 1) |i| parts[i * n + i + 1] = .{ .score = std.math.inf(f64), .apex = 0 };
    // Prefer added height. Only pay for a second search when the
    // smallest ear cannot be doubled and the current cut has a needle.
    for ([_]bool{ false, true }) |by_shape| {
        if (by_shape and !allow_shape) return;
        const floor = if (by_shape) 4 * aspect else 4 * lowest;
        for (2..n) |span| for (0..n - span) |i| {
            const j = i + span;
            var best: Part = .{ .score = 0, .apex = 0 };
            for (i + 1..j) |k| {
                var score = @min(parts[i * n + k].score, parts[k * n + j].score);
                // Every triangle has to clear the bar.
                if (!(score > @max(best.score, floor))) continue;
                const h, const length = lowestHeight(loop[i], loop[k], loop[j]);
                if (by_shape and !(h >= 0.999999 * lowest)) continue;
                score = @min(score, if (by_shape) h / length else h);
                if (!(score > @max(best.score, floor))) continue;
                if (caps.supports(@intCast(i), @intCast(k), @intCast(j))) best = .{ .score = score, .apex = @intCast(k) };
            }
            parts[i * n + j] = best;
        };
        if (parts[n - 1].score != 0) break;
    } else return;

    var open: [128][2]u32 = undefined;
    open[0] = .{ 0, @intCast(n - 1) };
    var count: usize = 1;
    for (tris) |*t| {
        count -= 1;
        const i, const j = open[count];
        const k = parts[i * n + j].apex;
        t.* = .{ i, k, j };
        for ([_][2]u32{ .{ i, k }, .{ k, j } }) |part| if (part[1] - part[0] > 1) {
            open[count] = part;
            count += 1;
        };
    }
}

fn simpleCaps(caps: RoundedCaps) bool {
    var points: [128]Point2 = undefined;
    for ([_][]const Point3{ caps.source, caps.base, caps.top }) |ring| {
        for (ring, 0..) |p, i| points[i] = .{ p[(caps.drop + 1) % 3], p[(caps.drop + 2) % 3] };
        var work = bridge_holes.max_work;
        bridge_holes.validateSimple(0, points[0..ring.len], false, &work) catch return false;
    }
    return true;
}

/// Append a quarter circle, both ends included, in `steps` equal parts.
fn testArc(out: *std.ArrayListUnmanaged(Point3), center: Point2, radius: f64, from: f64, turn: f64, steps: usize) !void {
    for (0..steps + 1) |i| {
        const angle = std.math.degreesToRadians(from + turn * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps)));
        try out.append(std.testing.allocator, .{ center[0] + radius * @cos(angle), center[1] + radius * @sin(angle), 0 });
    }
}

/// Lowest cap height after checking that the cut still covers the outline:
/// every outline edge once, every other edge in both directions, same area.
fn testCut(loop: []const Point3, tris: []const [3]u32) !f64 {
    const a = std.testing.allocator;
    var edges: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
    defer edges.deinit(a);
    var lowest = std.math.inf(f64);
    var area: f64 = 0;
    for (tris) |t| {
        lowest = @min(lowest, lowestHeight(loop[t[0]], loop[t[1]], loop[t[2]])[0]);
        const twice = vec.cross(vec.sub(loop[t[1]], loop[t[0]]), vec.sub(loop[t[2]], loop[t[0]]))[2];
        try std.testing.expect(twice > 0);
        area += twice / 2;
        for (0..3) |k| try std.testing.expect(!(try edges.getOrPut(a, .{ t[k], t[(k + 1) % 3] })).found_existing);
    }
    var outline: usize = 0;
    var it = edges.keyIterator();
    while (it.next()) |e| {
        if (edges.contains(.{ e[1], e[0] })) continue;
        try std.testing.expectEqual((e[0] + 1) % loop.len, e[1]);
        outline += 1;
    }
    try std.testing.expectEqual(loop.len, outline);
    var expected: f64 = 0;
    for (loop, 0..) |p, i| {
        const q = loop[(i + 1) % loop.len];
        expected += (p[0] * q[1] - q[0] * p[1]) / 2;
    }
    try std.testing.expectApproxEqRel(expected, area, 1e-9);
    return @sqrt(lowest);
}

test "caps with fine fillets are recut without needles" {
    const a = std.testing.allocator;
    var loop: std.ArrayListUnmanaged(Point3) = .empty;
    defer loop.deinit(a);
    // A concave door rail: two 1.5 mm fillets tangent to 73.5 mm edges.
    try loop.append(a, .{ -50.7, -12.5, 0 });
    try testArc(&loop, .{ 22.8, -11 }, 1.5, -90, 90, 16);
    try loop.appendSlice(a, &.{ .{ 24.3, -7, 0 }, .{ -20.7, -7, 0 }, .{ -20.7, 7, 0 }, .{ 24.3, 7, 0 } });
    try testArc(&loop, .{ 22.8, 11 }, 1.5, 0, 90, 16);
    try loop.append(a, .{ -50.7, 12.5, 0 });
    for ([_]bool{ false, true }) |rounded| {
        const tris = if (rounded)
            try triangulateRenderedLoop(a, loop.items, .{ 0, 0, 1 }, .{ 0, 0, 713 })
        else
            try triangulateLoopPolicy(a, loop.items, .{ 0, 0, 1 }, true);
        defer a.free(tris);
        try std.testing.expect(try testCut(loop.items, tris) < 0.01);
        try widenCaps(a, loop.items, .{ 0, 0, 1 }, .{ 0, 0, 713 }, tris);
        try std.testing.expect(try testCut(loop.items, tris) > 0.02);
    }
}

test "a filleted cap far from the origin keeps its winding in metres" {
    const a = std.testing.allocator;
    // An I section in millimetres, 211 m out, with 12 mm root fillets.
    var loop: std.ArrayListUnmanaged(Point3) = .empty;
    defer loop.deinit(a);
    try loop.appendSlice(a, &.{ .{ -70, -66.5, 0 }, .{ 70, -66.5, 0 }, .{ 70, -58, 0 } });
    try testArc(&loop, .{ 14.75, -46 }, 12, 270, -90, 16);
    try testArc(&loop, .{ 14.75, 46 }, 12, 180, -90, 16);
    try loop.appendSlice(a, &.{ .{ 70, 58, 0 }, .{ 70, 66.5, 0 }, .{ -70, 66.5, 0 }, .{ -70, 58, 0 } });
    try testArc(&loop, .{ -14.75, 46 }, 12, 90, -90, 16);
    try testArc(&loop, .{ -14.75, -46 }, 12, 0, -90, 16);
    try loop.append(a, .{ -70, -58, 0 });
    for (loop.items) |*p| p.* = .{ 211035.666016787 + p[0], 2638.50515013915 + p[1], 176700.388907153 };
    var mesh = try tessellateExtrude(a, a, loop.items, .{ 0, 0, 1 }, 20900);
    defer mesh.deinit();
    try expectClosed(mesh);
    for (0..mesh.nt) |t| {
        var metres: [3]Point3 = undefined;
        var local: [3]Point3 = undefined;
        for (&metres, &local, mesh.tris[3 * t ..][0..3]) |*m, *l, index| {
            l.* = meshPoint(mesh, index);
            for (0..3) |k| m[k] = @as(f32, @floatCast(l[k] * 0.001));
        }
        const before = vec.cross(vec.sub(local[1], local[0]), vec.sub(local[2], local[0]));
        const after = vec.cross(vec.sub(metres[1], metres[0]), vec.sub(metres[2], metres[0]));
        try std.testing.expect(vec.dot(before, after) > 0);
    }
}

test "caps keep their cut when no needle can be avoided" {
    const a = std.testing.allocator;
    // Sound caps, and a real spike whose own corners are the needle.
    for ([_][]const Point3{
        &.{ .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 4, 1, 0 }, .{ 1, 1, 0 }, .{ 1, 3, 0 }, .{ 0, 3, 0 } },
        &.{ .{ 0, 0, 0 }, .{ 100, 0, 0 }, .{ 100, 50, 0 }, .{ 200, 50.001, 0 }, .{ 100, 50.002, 0 }, .{ 100, 100, 0 }, .{ 0, 100, 0 } },
    }) |loop| {
        const tris = try triangulateLoopPolicy(a, loop, .{ 0, 0, 1 }, true);
        defer a.free(tris);
        const before = try a.dupe([3]u32, tris);
        defer a.free(before);
        try widenCaps(a, loop, .{ 0, 0, 1 }, .{ 0, 0, 3 }, tris);
        try std.testing.expectEqualSlices([3]u32, before, tris);
        _ = try testCut(loop, tris);
    }
    // Two 0.5 mm fillets on one 216 mm side. Whatever the cut, some triangle
    // is as low as an ear between two arc steps.
    var loop: std.ArrayListUnmanaged(Point3) = .empty;
    defer loop.deinit(a);
    try loop.appendSlice(a, &.{ .{ -108, -13.8, 0 }, .{ 108, -13.8, 0 } });
    try testArc(&loop, .{ 107.5, 6.7 }, 0.5, 0, 90, 16);
    try testArc(&loop, .{ -107.5, 6.7 }, 0.5, 90, 90, 16);
    const tris = try triangulateLoopPolicy(a, loop.items, .{ 0, 0, 1 }, true);
    defer a.free(tris);
    const lowest = try testCut(loop.items, tris);
    try widenCaps(a, loop.items, .{ 0, 0, 1 }, .{ 0, 0, 6.5 }, tris);
    try std.testing.expect(try testCut(loop.items, tris) >= lowest * 0.999999);
    for (tris) |tri| {
        const h, const length = lowestHeight(loop.items[tri[0]], loop.items[tri[1]], loop.items[tri[2]]);
        try std.testing.expect(h > 0.01 * 0.01 * length);
    }
}

/// A closed triangle index buffer alone cannot prove that a rounded ring
/// is simple. Sweep overlapping edge intervals before choosing new ears.
fn validateStoredRing(points: []const Point2, order: []u32) !void {
    if (points.len < 256) {
        var work = bridge_holes.max_work;
        return bridge_holes.validateSimple(0, points, false, &work);
    }
    const Sort = struct {
        fn left(p: []const Point2, i: usize) f64 {
            return @min(p[i][0], p[(i + 1) % p.len][0]);
        }

        fn less(p: []const Point2, i: u32, j: u32) bool {
            return left(p, i) < left(p, j);
        }
    };
    for (order, 0..) |*index, i| index.* = @intCast(i);
    @import("../wasm_sort.zig").sortUnstable(u32, order, points, Sort.less);
    var work = bridge_holes.max_work;
    for (order, 0..) |index, k| {
        const i: usize = index;
        const next = (i + 1) % points.len;
        const a = points[i];
        const b = points[next];
        const c = points[(next + 1) % points.len];
        if (orient(a, b, c) == 0 and
            (b[0] - a[0]) * (c[0] - b[0]) + (b[1] - a[1]) * (c[1] - b[1]) <= 0) return error.InvalidPolygon;
        for (order[k + 1 ..]) |other| {
            const j: usize = other;
            if (Sort.left(points, j) > @max(a[0], b[0])) break;
            if (work == 0) return error.MeshTooLarge;
            work -= 1;
            const end = (j + 1) % points.len;
            if (j != next and end != i and segmentsTouch(a, b, points[j], points[end])) return error.InvalidPolygon;
        }
    }
}

test "stored cap retry rejects a notch that touches the opposite edge only after rounding" {
    const loop = [_]Point3{ .{ 0, 1, 0 }, .{ 4, 1, 0 }, .{ 4, 4, 0 }, .{ 2, 1 + 1e-8, 0 }, .{ 0, 4, 0 } };
    try std.testing.expectError(error.InvalidPolygon, triangulateRenderedLoop(std.testing.allocator, &loop, .{ 0, 0, 1 }, .{ 0, 0, 1 }));
}

fn dominantAxis(normal: Vec3) usize {
    var drop: usize = 0;
    for (1..3) |axis| if (@abs(normal[axis]) > @abs(normal[drop])) {
        drop = axis;
    };
    return drop;
}

fn triangulateRenderedLoop(allocator: std.mem.Allocator, loop: []const Point3, normal: Vec3, sweep: Vec3) ![][3]u32 {
    const base = try allocator.alloc(Point3, loop.len);
    defer allocator.free(base);
    const top = try allocator.alloc(Point3, loop.len);
    defer allocator.free(top);
    const points = try allocator.alloc(Point2, loop.len);
    defer allocator.free(points);
    const ring = try allocator.alloc(u32, loop.len);
    defer allocator.free(ring);
    const drop = dominantAxis(normal);
    for ([_]Vec3{ sweep, .{ 0, 0, 0 } }, 0..) |delta, cap| {
        for (loop, 0..) |p, i| {
            var stored: Point3 = undefined;
            for (0..3) |axis| stored[axis] = @as(f32, @floatCast(p[axis] + delta[axis]));
            if (!isFinitePoint(stored)) return error.InvalidPolygon;
            (if (cap == 0) top else base)[i] = stored;
            points[i] = .{ stored[(drop + 1) % 3], stored[(drop + 2) % 3] };
        }
        if (cap == 1 or sweep[(drop + 1) % 3] != 0 or sweep[(drop + 2) % 3] != 0)
            try validateStoredRing(points, ring);
    }
    const origin = points[0];
    for (points, 0..) |*p, i| {
        p.* = .{ p[0] - origin[0], p[1] - origin[1] };
        if (normal[drop] < 0) p[0] = -p[0];
        ring[i] = @intCast(i);
    }
    const scale = conditionProjectionFactor(points);
    var max_source_delta: f64 = 0;
    const ax0 = (drop + 1) % 3;
    const ax1 = (drop + 2) % 3;
    for (loop, base) |s, b| {
        max_source_delta = @max(max_source_delta, @abs(s[ax0] - b[ax0]), @abs(s[ax1] - b[ax1]));
    }
    const rounded: RoundedCaps = .{
        .source = loop,
        .base = base,
        .top = top,
        .normal = normal,
        .drop = drop,
        .bound_pad = 2 * max_source_delta * scale,
    };
    // Large rings use the indexed search on retry too, honoring RoundedCaps
    // so near-collinear wavy outlines do not pick collapsed stored ears.
    if (loop.len >= 256) return EarIndex.clipRounded(allocator, points, ring, &rounded);
    var work: usize = bridge_holes.max_work;
    return earClipRingPolicy(false, allocator, points, ring, .{ .work_left = &work, .rounded = &rounded });
}

// Fallback ear choices must stay positive and nondegenerate in the f64 source
// and after conversion at both ends of the sweep. The ordinary path does not
// allocate these arrays.
const RoundedCaps = struct {
    source: []const Point3,
    base: []const Point3,
    top: []const Point3,
    normal: Vec3,
    drop: usize,
    bound_pad: f64 = 0,

    fn projectedPositive(points: []const Point3, a: u32, b: u32, c: u32, drop: usize, want_pos: bool) bool {
        const ax0 = (drop + 1) % 3;
        const ax1 = (drop + 2) % 3;
        const I = render_rounding.Interval;
        const proj: [3][2]I = .{
            .{ .{ .low = points[a][ax0], .high = points[a][ax0] }, .{ .low = points[a][ax1], .high = points[a][ax1] } },
            .{ .{ .low = points[b][ax0], .high = points[b][ax0] }, .{ .low = points[b][ax1], .high = points[b][ax1] } },
            .{ .{ .low = points[c][ax0], .high = points[c][ax0] }, .{ .low = points[c][ax1], .high = points[c][ax1] } },
        };
        return switch (render_rounding.projectedAreaSignFiniteOrdered(proj)) {
            .positive => want_pos,
            .negative => !want_pos,
            .uncertain => blk: {
                const area = render_rounding.projectedAreaFiniteOrdered(proj) orelse break :blk false;
                break :blk if (want_pos) area.low > 0 else area.high < 0;
            },
        };
    }

    fn supports(self: *const RoundedCaps, a: u32, b: u32, c: u32) bool {
        const want_pos = self.normal[self.drop] > 0;
        if (!projectedPositive(self.source, a, b, c, self.drop, want_pos)) return false;
        for ([_][]const Point3{ self.base, self.top }) |points| {
            const n = vec.cross(vec.sub(points[b], points[a]), vec.sub(points[c], points[a]));
            const squared = vec.dot(n, n);
            const alignment = vec.dot(n, self.normal);
            if (!std.math.isFinite(squared) or squared == 0 or
                !std.math.isFinite(alignment) or alignment <= 0) return false;
            if (!projectedPositive(points, a, b, c, self.drop, want_pos)) return false;
        }
        return true;
    }

    fn blocksSource(self: *const RoundedCaps, candidate: u32, a: u32, b: u32, c: u32) bool {
        const ax0 = (self.drop + 1) % 3;
        const ax1 = (self.drop + 2) % 3;
        const pa: Point2 = .{ self.source[a][ax0], self.source[a][ax1] };
        const pb: Point2 = .{ self.source[b][ax0], self.source[b][ax1] };
        const pc: Point2 = .{ self.source[c][ax0], self.source[c][ax1] };
        const p: Point2 = .{ self.source[candidate][ax0], self.source[candidate][ax1] };
        if (self.normal[self.drop] > 0) {
            return orient(pa, pb, p) >= 0 and orient(pb, pc, p) >= 0 and orient(pc, pa, p) >= 0;
        }
        return orient(pa, pb, p) <= 0 and orient(pb, pc, p) <= 0 and orient(pc, pa, p) <= 0;
    }
};

/// A bounding tree in perimeter order. Removing a corner changes only
/// its two links and the live counts on the path to its leaf. The bounds
/// remain conservative. Search uses the same half-plane tests as the
/// scalar path, including the tolerance for thin ears.
const EarIndex = struct {
    const Budget = @import("planar_boolean.zig").Budget;
    const block = 8;
    const Link = struct { prev: usize, next: usize };
    const Bounds = struct {
        lo: Point2 = @splat(std.math.inf(f64)),
        hi: Point2 = @splat(-std.math.inf(f64)),
        count: usize = 0,

        fn outside(self: Bounds, a: Point2, b: Point2, tolerance: f64) bool {
            const furthest = Point2{
                if (b[1] > a[1]) self.lo[0] else self.hi[0],
                if (b[0] > a[0]) self.hi[1] else self.lo[1],
            };
            return orient(a, b, furthest) < -tolerance;
        }
    };
    nodes: []Bounds,
    links: []Link,
    ring: []const u32,
    points: []const Point2,
    rounded: ?*const RoundedCaps = null,

    budget: *Budget,

    fn charge(self: *const EarIndex, count: usize) error{ MeshTooLarge, OutOfMemory }!void {
        self.budget.charge(count) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MeshTooLarge;
    }

    fn contains(self: *const EarIndex, node: usize, a: Point2, b: Point2, c: Point2, va: u32, vb: u32, vc: u32, clearance: f64) error{ MeshTooLarge, OutOfMemory }!bool {
        try self.charge(1);
        const bounds = self.nodes[node];
        if (bounds.count == 0 or bounds.outside(a, b, epsilon) or bounds.outside(b, c, epsilon) or bounds.outside(c, a, clearance)) return false;
        const leaves = self.nodes.len / 2;
        if (node < leaves) return try self.contains(2 * node, a, b, c, va, vb, vc, clearance) or try self.contains(2 * node + 1, a, b, c, va, vb, vc, clearance);
        try self.charge(block);
        const first = (node - leaves) * block;
        for (first..@min(first + block, self.ring.len)) |i| {
            if (self.links[i].next == i) continue;
            const v = self.ring[i];
            if (v == va or v == vb or v == vc) continue;
            const p = self.points[v];
            if (blocksEar(p, a, b, c, clearance)) return true;
            if (self.rounded) |caps| if (caps.blocksSource(v, va, vb, vc)) return true;
        }
        return false;
    }

    fn clipRounded(allocator: std.mem.Allocator, points: []const Point2, ring: []const u32, rounded: *const RoundedCaps) ![][3]u32 {
        var budget: Budget = .{ .scratch = allocator };
        return clipWithBudgetRounded(allocator, points, ring, &budget, rounded, false);
    }

    fn clipWithBudget(allocator: std.mem.Allocator, points: []const Point2, ring: []const u32, budget: *Budget) ![][3]u32 {
        return clipWithBudgetRounded(allocator, points, ring, budget, null, false);
    }

    fn clipWithBudgetRounded(allocator: std.mem.Allocator, points: []const Point2, ring: []const u32, budget: *Budget, rounded: ?*const RoundedCaps, prefer_clearance: bool) ![][3]u32 {
        const leaves = std.math.ceilPowerOfTwo(usize, @divCeil(ring.len, block)) catch return error.MeshTooLarge;
        const levels = std.math.log2_int(usize, leaves) + 1;
        const nodes = try allocator.alloc(Bounds, 2 * leaves);
        defer allocator.free(nodes);
        @memset(nodes, .{});
        const links = try allocator.alloc(Link, ring.len);
        defer allocator.free(links);
        const pad = if (rounded) |caps| caps.bound_pad else 0;
        const tree: EarIndex = .{ .nodes = nodes, .links = links, .points = points, .ring = ring, .rounded = rounded, .budget = budget };
        for (ring, 0..) |v, i| {
            try tree.charge(levels);
            links[i] = .{ .prev = if (i == 0) ring.len - 1 else i - 1, .next = (i + 1) % ring.len };
            var node = leaves + i / block;
            while (node != 0) : (node /= 2) {
                nodes[node].count += 1;
                for (0..2) |axis| {
                    nodes[node].lo[axis] = @min(nodes[node].lo[axis], points[v][axis] - pad);
                    nodes[node].hi[axis] = @max(nodes[node].hi[axis], points[v][axis] + pad);
                }
            }
        }
        const triangles = try allocator.alloc([3]u32, ring.len - 2);
        errdefer allocator.free(triangles);
        var first: usize = 0;
        var start: usize = 0;
        for (triangles[0 .. triangles.len - 1], 0..) |*triangle, step| {
            const is_quad = step + 2 == triangles.len;
            var i = start;
            var blocked = ring.len;
            while (true) {
                const p = links[i].prev;
                const q = links[i].next;
                const a = points[ring[p]];
                const b = points[ring[i]];
                const c = points[ring[q]];
                try tree.charge(1);
                const clearance = diagonalClearance(a, c, prefer_clearance);
                const convex = orient(a, b, c) > clearance;
                var supported = if (rounded) |caps| caps.supports(ring[p], ring[i], ring[q]) else true;
                if (convex and supported and is_quad) {
                    const r = links[q].next;
                    if (orient(a, c, points[ring[r]]) <= clearance) supported = false;
                    if (supported) if (rounded) |caps| if (!caps.supports(ring[p], ring[q], ring[r])) {
                        supported = false;
                    };
                }
                if (convex and supported and !try tree.contains(1, a, b, c, ring[p], ring[i], ring[q], clearance)) {
                    try tree.charge(levels);
                    triangle.* = .{ ring[p], ring[i], ring[q] };
                    links[p].next = q;
                    links[q].prev = p;
                    links[i].next = i;
                    var node = leaves + i / block;
                    while (node != 0) : (node /= 2) nodes[node].count -= 1;
                    if (i == first) first = q;
                    // Only the two adjacent turns changed. Earlier reflex
                    // corners stay ineligible, but any earlier convex corner
                    // could have lost its blocker. Preserve perimeter order.
                    start = @min(p, q, blocked);
                    break;
                }
                if (convex and supported) blocked = @min(blocked, i);
                i = q;
                if (i == start) return error.InvalidPolygon;
            }
        }
        const last: [3]u32 = .{ ring[first], ring[links[first].next], ring[links[first].prev] };
        if (rounded) |caps| if (!caps.supports(last[0], last[1], last[2])) return error.InvalidPolygon;
        triangles[triangles.len - 1] = last;
        return triangles;
    }
};

// orient is twice the area. A height of one f32 epsilon times the
// diagonal length therefore gives a preference independent of file units.
fn diagonalClearance(a: Point2, c: Point2, prefer_clearance: bool) f64 {
    return if (prefer_clearance) @max(epsilon, std.math.floatEps(f32) * distanceSquared2(a, c)) else epsilon;
}

fn blocksEar(candidate: Point2, a: Point2, b: Point2, c: Point2, clearance: f64) bool {
    if (distanceSquared2(candidate, a) <= epsilon or distanceSquared2(candidate, b) <= epsilon or distanceSquared2(candidate, c) <= epsilon) return false;
    return pointInTriangle(candidate, a, b, c, clearance);
}

fn earClipRing(
    allocator: std.mem.Allocator,
    points: []const Point2,
    source_ring: []const u32,
    extrusion: bool,
) ![][3]u32 {
    // A diagonal almost through another corner can strand a collinear
    // chain or leave slivers that flip on conversion to f32 (#362).
    // Prefer a cut with clearance, but keep the ordinary and stored-cap
    // paths for genuine thin features with no such triangulation.
    var budget: EarIndex.Budget = .{ .scratch = allocator };
    return earClipRingPolicy(false, allocator, points, source_ring, .{
        .index_budget = &budget,
        .prefer_clearance = extrusion,
    }) catch |err| {
        if (!extrusion or err != error.InvalidPolygon) return err;
        return earClipRingPolicy(false, allocator, points, source_ring, .{ .index_budget = &budget });
    };
}

const EarOptions = struct {
    index_budget: ?*EarIndex.Budget = null,
    prefer_clearance: bool = false,
    work_left: ?*usize = null,
    rounded: ?*const RoundedCaps = null,
    diverged: ?*bool = null,
};

fn earClipRingPolicy(
    comptime reference: bool,
    allocator: std.mem.Allocator,
    points: []const Point2,
    source_ring: []const u32,
    options: EarOptions,
) ![][3]u32 {
    const work_left = options.work_left;
    const rounded = options.rounded;
    const prefer_clearance = options.prefer_clearance;
    const diverged = options.diverged;
    var ring: std.ArrayListUnmanaged(u32) = .empty;
    defer ring.deinit(allocator);
    try ring.appendSlice(allocator, source_ring);
    if (ringArea(points, ring.items) < 0) std.mem.reverse(u32, ring.items);

    if (options.index_budget) |budget| {
        if (ring.items.len >= 256)
            return EarIndex.clipWithBudgetRounded(allocator, points, ring.items, budget, rounded, prefer_clearance);
    }

    var tris: std.ArrayListUnmanaged([3]u32) = .empty;
    errdefer tris.deinit(allocator);
    // Each pass removes one vertex or returns InvalidPolygon, so the shrinking
    // ring already bounds this loop without an overflow-prone squared limit.
    while (ring.items.len > 3) {
        var clipped = false;
        for (0..ring.items.len) |i| {
            const prev = ring.items[(i + ring.items.len - 1) % ring.items.len];
            const curr = ring.items[i];
            const next = ring.items[(i + 1) % ring.items.len];
            if (work_left) |left| {
                if (left.* == 0) return error.MeshTooLarge;
                left.* -= 1;
            }
            const clearance = diagonalClearance(points[prev], points[next], prefer_clearance);
            if (orient(points[prev], points[curr], points[next]) <= clearance) continue;
            if (rounded) |caps| if (!caps.supports(prev, curr, next)) continue;
            if ((work_left != null or prefer_clearance) and ring.items.len == 4) {
                const last = ring.items[(i + 2) % 4];
                if (orient(points[prev], points[next], points[last]) <= clearance) {
                    if (reference) {
                        if (diverged) |out| out.* = true;
                    } else continue;
                }
                if (rounded) |caps| if (!caps.supports(prev, next, last)) continue;
            }
            if (work_left) |left| {
                if (ring.items.len > left.*) return error.MeshTooLarge;
                left.* -= ring.items.len;
            }
            var contains = false;
            for (ring.items) |candidate| {
                if (candidate == prev or candidate == curr or candidate == next) continue;
                if (blocksEar(points[candidate], points[prev], points[curr], points[next], clearance) or
                    (if (rounded) |caps| caps.blocksSource(candidate, prev, curr, next) else false))
                {
                    contains = true;
                    break;
                }
            }
            if (contains) continue;
            try tris.append(allocator, .{ prev, curr, next });
            _ = ring.orderedRemove(i);
            clipped = true;
            break;
        }
        if (!clipped) return error.InvalidPolygon;
    }
    if (ring.items.len != 3) return error.InvalidPolygon;
    // Every emitted ear is positively oriented; the final triangle must be
    // positive too so no cap boundary is lost as a degenerate face.
    if (work_left != null and orient(points[ring.items[0]], points[ring.items[1]], points[ring.items[2]]) <= epsilon) {
        if (reference) {
            if (diverged) |out| out.* = true;
        } else return error.InvalidPolygon;
    }
    if (rounded) |caps| if (!caps.supports(ring.items[0], ring.items[1], ring.items[2])) return error.InvalidPolygon;
    try tris.append(allocator, .{ ring.items[0], ring.items[1], ring.items[2] });
    return tris.toOwnedSlice(allocator);
}

fn isPlanar(loop: []const Point3, normal: Vec3, tolerance: f64) bool {
    const origin = loop[0];
    for (loop[1..]) |p| {
        if (@abs(vec.dot(vec.sub(p, origin), normal)) > tolerance) return false;
    }
    return true;
}

fn rotateAroundAxis(v: Vec3, axis: Vec3, angle: f64) Vec3 {
    const c = @cos(angle);
    const s = @sin(angle);
    return vec.add(vec.add(vec.scale(v, c), vec.scale(vec.cross(axis, v), s)), vec.scale(axis, vec.dot(axis, v) * (1.0 - c)));
}

fn signedArea(points: []const Point2) f64 {
    var area: f64 = 0;
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        area += p[0] * q[1] - q[0] * p[1];
    }
    return 0.5 * area;
}

fn ringArea(points: []const Point2, ring: []const u32) f64 {
    var area: f64 = 0;
    for (ring, 0..) |index, i| {
        const p = points[index];
        const q = points[ring[(i + 1) % ring.len]];
        area += p[0] * q[1] - q[0] * p[1];
    }
    return 0.5 * area;
}

fn distanceSquared2(a: Point2, b: Point2) f64 {
    const dx = a[0] - b[0];
    const dy = a[1] - b[1];
    return dx * dx + dy * dy;
}

fn orient(a: Point2, b: Point2, c: Point2) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn pointInTriangle(p: Point2, a: Point2, b: Point2, c: Point2, clearance: f64) bool {
    const ab = orient(a, b, p);
    const bc = orient(b, c, p);
    const ca = orient(c, a, p);
    return ab >= -epsilon and bc >= -epsilon and ca >= -clearance;
}

fn pointOnSegment(p: Point2, a: Point2, b: Point2) bool {
    if (@abs(orient(a, b, p)) > epsilon) return false;
    return p[0] >= minF64(a[0], b[0]) - epsilon and
        p[0] <= maxF64(a[0], b[0]) + epsilon and
        p[1] >= minF64(a[1], b[1]) - epsilon and
        p[1] <= maxF64(a[1], b[1]) + epsilon;
}

fn isFinitePoint(p: Point3) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]) and std.math.isFinite(p[2]);
}

test "diagonal clearance is only a preference for thin extrusions (#362)" {
    // Every ear is thinner than f32 epsilon times its diagonal length.
    // The heights themselves are well resolved near zero.
    const loop = [_]Point3{
        .{ 0, 0, 0 },         .{ 10000, 0, 0 },  .{ 10000, 0.0004, 0 },
        .{ 5000, 0.0002, 0 }, .{ 0, 0.0004, 0 },
    };
    const a = std.testing.allocator;
    var mesh = try tessellateExtrudePolicy(false, a, a, &loop, .{ 0, 0, 1 }, 1);
    defer mesh.deinit();
    try expectClosed(mesh);
    try expectVolume(mesh, 3);
}

test "indexed ears match scalar clipping in both directions including partial leaf blocks" {
    const allocator = std.testing.allocator;
    var points: [514]Point2 = undefined;
    var ring: [points.len]u32 = undefined;
    for (&points, &ring, 0..) |*point, *index, i| {
        const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / points.len;
        const radius: f64 = if (i % 2 == 0) 100 else 99.95;
        point.* = .{ radius * @cos(angle), radius * @sin(angle) };
        index.* = @intCast(i);
    }
    for (0..2) |_| {
        var budget = bridge_holes.max_work;
        const scalar = try earClipRingPolicy(false, allocator, &points, &ring, .{ .work_left = &budget });
        defer allocator.free(scalar);
        const indexed = try earClipRing(allocator, &points, &ring, false);
        defer allocator.free(indexed);
        try std.testing.expectEqualSlices([3]u32, scalar, indexed);
        std.mem.reverse(u32, &ring);
    }
}

test "indexed ears skip a leading reflex chain and respect the work limit" {
    const allocator = std.testing.allocator;
    const n = 4096;
    const points = try allocator.alloc(Point2, n + 3);
    defer allocator.free(points);
    const ring = try allocator.alloc(u32, points.len);
    defer allocator.free(ring);
    // The lower boundary bends inward. Start just past the left corner
    // so the entire leading arc is reflex while the right end is peeled.
    for (0..n) |i| {
        const x: f64 = @floatFromInt(i + 1);
        points[i] = .{ x, -x * x };
    }
    points[n] = .{ n, 1 };
    points[n + 1] = .{ 0, 1 };
    points[n + 2] = .{ 0, 0 };
    for (ring, 0..) |*index, i| index.* = @intCast(i);
    var budget: EarIndex.Budget = .{ .scratch = allocator, .work = n * 512 };
    const tris = try EarIndex.clipWithBudget(allocator, points, ring, &budget);
    defer allocator.free(tris);
    try std.testing.expectEqual(n + 1, tris.len);
    for (tris[0..n], 0..) |tri, i| {
        const corner = n - 1 - i;
        const prev = if (corner == 0) n + 2 else corner - 1;
        try std.testing.expectEqual([3]u32{ ring[prev], ring[corner], ring[n] }, tri);
    }
    try std.testing.expectEqual([3]u32{ n, n + 1, n + 2 }, tris[n]);
    budget.work = 1;
    try std.testing.expectError(error.MeshTooLarge, EarIndex.clipWithBudget(allocator, points, ring, &budget));
}

test "many holes preserve boundary winding and face area after repeated bridge splices" {
    const allocator = std.testing.allocator;
    const outer = [_]Point3{ .{ 0, 0, 0 }, .{ 20, 0, 0 }, .{ 20, 20, 0 }, .{ 0, 20, 0 } };
    var corners: [100][4]Point3 = undefined;
    var holes: [100][]const Point3 = undefined;
    for (&corners, &holes, 0..) |*ring, *hole, i| {
        const x: f64 = @floatFromInt((i % 10) * 2 + 1);
        const y: f64 = @floatFromInt((i / 10) * 2 + 1);
        ring.* = .{ .{ x, y, 0 }, .{ x + 0.5, y, 0 }, .{ x + 0.5, y + 0.5, 0 }, .{ x, y + 0.5, 0 } };
        hole.* = ring;
    }
    const triangles = try triangulateRings(allocator, &outer, &holes, .{ 0, 0, 0 }, .{ 0, 0, 1 });
    defer allocator.free(triangles);
    try std.testing.expectEqual(602, triangles.len);
    var area: f64 = 0;
    for (triangles) |tri| {
        var v: [3]Point3 = undefined;
        for (tri, &v) |id, *point| point.* = if (id < 4) outer[id] else corners[(id - 4) / 4][id % 4];
        const normal = vec.cross(vec.sub(v[1], v[0]), vec.sub(v[2], v[0]));
        try std.testing.expect(normal[2] > 0);
        area += normal[2] / 2;
    }
    try std.testing.expectEqual(@as(f64, 375), area);
}

test "extrusion tessellates convex and concave caps with outward winding" {
    const allocator = std.testing.allocator;
    const rectangle = [_]Point3{
        .{ 0, 0, 0 },
        .{ 2, 0, 0 },
        .{ 2, 1, 0 },
        .{ 0, 1, 0 },
    };
    var box = try tessellateExtrude(allocator, allocator, &rectangle, .{ 0, 0, 1 }, 3);
    defer box.deinit();
    try std.testing.expectEqual(@as(u32, 8), box.nv);
    try std.testing.expectEqual(@as(u32, 12), box.nt);
    try expectClosed(box);
    try expectPositiveVolume(box);

    const concave = [_]Point3{
        .{ 0, 0, 0 },
        .{ 2, 0, 0 },
        .{ 2, 2, 0 },
        .{ 1, 1, 0 },
        .{ 0, 2, 0 },
    };
    var prism = try tessellateExtrude(allocator, allocator, &concave, .{ 0, 0, 2 }, 0.5);
    defer prism.deinit();
    try std.testing.expectEqual(@as(u32, 16), prism.nt);
    try expectClosed(prism);
    try expectPositiveVolume(prism);
}

test "extrusion with profile holes is closed and preserves empty volume" {
    const allocator = std.testing.allocator;
    const outer = [_]Point3{
        .{ 0, 0, 0 },
        .{ 4, 0, 0 },
        .{ 4, 4, 0 },
        .{ 0, 4, 0 },
    };
    // Deliberately use the same winding as the outer; the tessellator
    // normalizes IFC rings rather than trusting authoring-tool winding.
    const hole = [_]Point3{
        .{ 1, 1, 0 },
        .{ 3, 1, 0 },
        .{ 3, 3, 0 },
        .{ 1, 3, 0 },
    };
    const holes = [_][]const Point3{&hole};
    var mesh = try tessellateExtrudeWithHoles(
        allocator,
        allocator,
        &outer,
        &holes,
        .{ 0, 0, 1 },
        2,
    );
    defer mesh.deinit();
    try std.testing.expectEqual(@as(u32, 16), mesh.nv);
    try std.testing.expectEqual(@as(u32, 32), mesh.nt);
    try expectClosed(mesh);
    try expectVolume(mesh, 24);
}

test "full and partial revolutions produce finite closed meshes" {
    const allocator = std.testing.allocator;
    const profile = [_]Point3{
        .{ 1, 0, 0 },
        .{ 2, 0, 0 },
        .{ 2, 0, 1 },
        .{ 1, 0, 1 },
    };
    var full = try tessellateRevolution(
        allocator,
        allocator,
        &profile,
        .{ 0, 0, 0 },
        .{ 0, 0, 1 },
        2 * std.math.pi,
        0.1,
        0.5,
    );
    defer full.deinit();
    try expectClosed(full);
    try expectPositiveVolume(full);

    var half = try tessellateRevolution(
        allocator,
        allocator,
        &profile,
        .{ 0, 0, 0 },
        .{ 0, 0, 1 },
        std.math.pi,
        0.1,
        0.5,
    );
    defer half.deinit();
    try expectClosed(half);
    try expectPositiveVolume(half);
}

test "revolution poles and sub-epsilon bores remain distinct at any scale" {
    const a = std.testing.allocator;
    for ([_]f64{ 1, 1000 }) |scale| {
        for ([_]f64{ 0, 1e-11 }) |gap| {
            const r = 0.02 * scale;
            const x = gap * scale;
            const profile = [_]Point3{ .{ x, 0, 0 }, .{ r, 0, 0 }, .{ r, r, 0 }, .{ x, r, 0 } };
            for ([_]f64{ 2 * std.math.pi, -std.math.pi / 2.0 }) |angle| {
                var mesh = try tessellateRevolution(a, a, &profile, @splat(0), .{ 0, 1, 0 }, angle, 1e3, 0.5);
                defer mesh.deinit();
                try expectClosed(mesh);
                const full = angle > 0;
                const n: u32 = if (full) 13 else 4;
                const rings = if (full) n else n + 1;
                try std.testing.expectEqual(if (gap == 0) 2 * rings + 2 else 4 * rings, mesh.nv);
                const count: f64 = @floatFromInt(n);
                const exact = (r * r - x * x) * r / 2 * count * @sin(@abs(angle) / count);
                try std.testing.expectApproxEqRel(exact, signedMeshVolume(mesh), 1e-6);
            }
        }
    }
}

test "revolution refuses crossings, noncoplanar axes and faces lost in storage" {
    const a = std.testing.allocator;
    const profile = [_]Point3{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } };
    for ([_]Point3{ .{ 0.01, 0, 0 }, .{ 0, 0, 1 } }) |origin|
        try std.testing.expectError(error.InvalidRevolution, tessellateRevolution(a, a, &profile, origin, .{ 0, 1, 0 }, 1, 0.1, 0.5));
    const far = [_]Point3{ .{ 0, 1e9, 0 }, .{ 1, 1e9, 0 }, .{ 1, 1e9 + 1, 0 }, .{ 0, 1e9 + 1, 0 } };
    try std.testing.expectError(error.InvalidPolygon, tessellateRevolution(a, a, &far, .{ 0, 1e9, 0 }, .{ 0, 1, 0 }, 1, 0.1, 0.5));
}

test "revolutions subtract voids of either winding and refuse ones outside the profile" {
    const allocator = std.testing.allocator;
    const outer = [_]Point3{ .{ 1, 0, 0 }, .{ 4, 0, 0 }, .{ 4, 0, 3 }, .{ 1, 0, 3 } };
    var hole = [_]Point3{ .{ 2, 0, 1 }, .{ 3, 0, 1 }, .{ 3, 0, 2 }, .{ 2, 0, 2 } };
    for ([_]f64{ 2 * std.math.pi, -2 * std.math.pi, 1, -1 }) |angle| for (0..2) |_| {
        std.mem.reverse(Point3, &hole);
        var mesh = try tessellateRevolutionWithQuality(allocator, allocator, &outer, &.{&hole}, .{ 0, 0, 0 }, .{ 0, 0, 1 }, angle, 0.1, 0.5, null);
        defer mesh.deinit();
        try expectClosed(mesh);
        // Wedges between consecutive sections: area times centroid radius.
        const caps: u32 = if (@abs(angle) > 6) 0 else 2 * 8;
        const segments = (mesh.nt - caps) / 16;
        const step = @abs(angle) / @as(f64, @floatFromInt(segments));
        try expectVolume(mesh, 8 * 2.5 * @as(f64, @floatFromInt(segments)) * @sin(step));
    };
    for (&hole) |*p| p[0] += 1.5;
    for ([_]f64{ 2 * std.math.pi, 1 }) |angle|
        try std.testing.expectError(error.InvalidPolygon, tessellateRevolutionWithQuality(allocator, allocator, &outer, &.{&hole}, .{ 0, 0, 0 }, .{ 0, 0, 1 }, angle, 0.1, 0.5, null));
}

test "caps around a void have no needles" {
    const allocator = std.testing.allocator;
    var rings: [2][63]Point3 = undefined;
    for (&rings, [_]f64{ 1, 0.75 }) |*ring, radius| for (ring, 0..) |*p, i| {
        const t = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / 63;
        p.* = .{ radius * @cos(t), radius * @sin(t), 0 };
    };
    const points = rings[0] ++ rings[1];
    const tris = try triangulateWithHoles(allocator, &rings[0], &.{&rings[1]}, .{ 0, 0, 1 }, null);
    defer allocator.free(tris);
    try std.testing.expectEqual(126, tris.len);
    var area: f64 = 0;
    for (tris) |t| {
        const edges = [_]Vec3{ vec.sub(points[t[1]], points[t[0]]), vec.sub(points[t[2]], points[t[1]]), vec.sub(points[t[0]], points[t[2]]) };
        const double = vec.cross(edges[0], edges[1])[2];
        area += double / 2;
        for (edges) |e| try std.testing.expect(double / vec.length(e) > 0.05);
    }
    try std.testing.expectApproxEqAbs(63.0 / 2.0 * @sin(2 * std.math.pi / 63.0) * 0.4375, area, 1e-12);
}

test "relaxed diagonals leave no edge worth swapping around many voids" {
    const allocator = std.testing.allocator;
    var outer: [200]Point3 = undefined;
    for (&outer, 0..) |*p, i| {
        const t = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / outer.len;
        p.* = .{ 10 * @cos(t), 9 * @sin(t), 0 };
    }
    var circles: [9][40]Point3 = undefined;
    var holes: [9][]Point3 = undefined;
    for (&circles, &holes, 0..) |*circle, *hole, n| {
        for (circle, 0..) |*p, i| {
            const t = -2 * std.math.pi * @as(f64, @floatFromInt(i)) / circle.len;
            p.* = .{ 3.7 * (@as(f64, @floatFromInt(n % 3)) - 1) + @cos(t), 3.3 * (@as(f64, @floatFromInt(n / 3)) - 1) + 0.9 * @sin(t), 0 };
        }
        hole.* = circle;
    }
    const tris = try triangulateWithHoles(allocator, &outer, &holes, .{ 0, 0, 1 }, null);
    defer allocator.free(tris);
    try std.testing.expectEqual(outer.len + 9 * 40 + 2 * 9 - 2, tris.len);
    var points: [outer.len + 9 * 40]Point2 = undefined;
    for (points[0..outer.len], outer) |*q, p| q.* = p[0..2].*;
    for (points[outer.len..], 0..) |*q, i| q.* = circles[i / 40][i % 40][0..2].*;
    var area: f64 = 0;
    var shared: usize = 0;
    for (tris) |t| {
        area += orient(points[t[0]], points[t[1]], points[t[2]]) / 2;
        for (tris) |o| for (0..3) |k| for (0..3) |l| {
            const a, const b, const c = .{ t[k], t[(k + 1) % 3], t[(k + 2) % 3] };
            if (a != o[(l + 1) % 3] or b != o[l]) continue;
            shared += 1;
            const d = o[(l + 2) % 3];
            const convex = orient(points[a], points[d], points[c]) > epsilon and orient(points[d], points[b], points[c]) > epsilon;
            try std.testing.expect(!convex or !insideCircle(points[a], points[b], points[c], points[d]));
        };
    }
    try std.testing.expectEqual(3 * tris.len - points.len, shared);
    try std.testing.expectApproxEqAbs(90 * 100 * @sin(2 * std.math.pi / 200.0) - 9 * 0.9 * 20 * @sin(2 * std.math.pi / 40.0), area, 1e-9);
}

fn expectClosed(mesh: Mesh) !void {
    var edges = std.AutoHashMap([2]u32, u32).init(std.testing.allocator);
    defer edges.deinit();
    var ti: usize = 0;
    while (ti < mesh.tris.len) : (ti += 3) {
        const tri = [3]u32{ mesh.tris[ti], mesh.tris[ti + 1], mesh.tris[ti + 2] };
        for (0..3) |i| {
            const a = tri[i];
            const b = tri[(i + 1) % 3];
            const edge = if (a < b) [2]u32{ a, b } else [2]u32{ b, a };
            const entry = try edges.getOrPut(edge);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
    }
    var it = edges.valueIterator();
    while (it.next()) |count| try std.testing.expectEqual(@as(u32, 2), count.*);
}

fn expectPositiveVolume(mesh: Mesh) !void {
    try std.testing.expect(signedMeshVolume(mesh) > epsilon);
}

fn expectVolume(mesh: Mesh, expected: f64) !void {
    try std.testing.expectApproxEqAbs(expected, signedMeshVolume(mesh), 1e-5);
}

fn signedMeshVolume(mesh: Mesh) f64 {
    var volume6: f64 = 0;
    var ti: usize = 0;
    while (ti < mesh.tris.len) : (ti += 3) {
        const a = meshPoint(mesh, mesh.tris[ti]);
        const b = meshPoint(mesh, mesh.tris[ti + 1]);
        const c = meshPoint(mesh, mesh.tris[ti + 2]);
        volume6 += vec.dot(a, vec.cross(b, c));
    }
    return volume6 / 6.0;
}

fn meshPoint(mesh: Mesh, index: u32) Point3 {
    const i: usize = @as(usize, index) * 3;
    return .{ mesh.verts[i], mesh.verts[i + 1], mesh.verts[i + 2] };
}

// Independent cell oracle for the axis-aligned strip repro. First prove every
// triangle lies on a known cell-boundary plane. Winding at each cell interior
// then determines the entire represented solid, including its exterior area;
// artificial internal cap faces cancel instead of inflating surface area.
// Forward error for supplied-plane distance and edge interpolation, under
// csgPlaneNormal's relative-error domain and exact f32 input endpoints. The
// divisor straddles zero, so its absolute magnitude is a sum; uncertain or
// overflowed bounds conservatively decline. Snapping is a separate operation.
// Transfer closed clipping fragments without merging them between openings.
// This shortcut accepts only an exact stored box, never an AABB approximation
// of arbitrary geometry. Directed edge cancellation, outward face winding,
// and two triangles on each face certify the complete box boundary.
// Near-coincident cuts retain the original clipping tolerance policy.
test "extrusion cache reuses exact input without aliasing mutable output" {
    const a = std.testing.allocator;
    var cache = ExtrudeCache{ .allocator = a };
    defer cache.deinit();
    extrude_cache = &cache;
    defer extrude_cache = null;
    const loop = [_]Point3{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 1, 0 }, .{ 0, 1, 0 } };
    var first = try tessellateExtrude(a, a, &loop, .{ 0, 0, 1 }, 3);
    defer first.deinit();
    first.verts[0] = 99;
    var empty: [0]u8 = .{};
    var scratch = std.heap.FixedBufferAllocator.init(&empty);
    var hit = try tessellateExtrude(a, scratch.allocator(), &loop, .{ 0, 0, 1 }, 3);
    defer hit.deinit();
    try std.testing.expect(hit.verts[0] != 99);
    var taller = try tessellateExtrude(a, a, &loop, .{ 0, 0, 1 }, 4);
    defer taller.deinit();
    try std.testing.expect(!std.mem.eql(f32, hit.verts, taller.verts));
}

test "extrusion with two almost-flat corners flipping in opposite directions at f32 (#323)" {
    const a = std.testing.allocator;
    const ring = [_]Point3{
        .{ 0.05521843, -0.02861594, 0 },
        .{ 0.24473626, -0.01872597, 0 },
        .{ 0.43288963, 0.03138089, 0 },
        .{ 0.45251863, 0.01810403, 0 },
        .{ 0.45947561, -0.00026982, 0 },
        .{ 0.46646374, -0.01872597, 0 },
        .{ 0.90704703, -0.03620755, 0 },
        .{ 1.10227839, 0.03523884, 0 },
        .{ 1.1428824, -0.03620755, 0 },
        .{ 1.22657702, -0.03241055, 0 },
        .{ 1.37288331, 0.02034225, 0 },
        .{ 1.37984283, -0.00024404, 0 },
        .{ 1.38682842, -0.02090735, 0 },
        .{ 1.39389416, -0.03620755, 0 },
        .{ 1.36723526, 0.03620755, 0 },
        .{ 1.1010471, 0.03620755, 0 },
        .{ 0.43170645, 0.03241055, 0 },
    };
    const expected_area = vec.newellNormal(&ring)[2] * 0.5;
    // Ordinary, reversed winding, negative sweep, power-of-2 scale, and inch scale.
    {
        var mesh = try tessellateExtrude(a, a, &ring, .{ 0, 0, 1 }, 2.8);
        defer mesh.deinit();
        try std.testing.expectEqual(@as(u32, 34), mesh.nv);
        try std.testing.expectEqual(@as(u32, 64), mesh.nt);
        try expectClosed(mesh);
        try expectVolume(mesh, expected_area * 2.8);
    }
    {
        var rev = ring;
        std.mem.reverse(Point3, &rev);
        var mesh = try tessellateExtrude(a, a, &rev, .{ 0, 0, -1 }, 2.8);
        defer mesh.deinit();
        try expectClosed(mesh);
        try expectVolume(mesh, expected_area * 2.8);
    }
    for ([_]f64{ 64.0, 1.0 / 0.0254 }) |scale| {
        var scaled: [ring.len]Point3 = undefined;
        for (ring, &scaled) |p, *q| q.* = .{ p[0] * scale, p[1] * scale, 0 };
        var mesh = try tessellateExtrude(a, a, &scaled, .{ 0, 0, 1 }, 2.8 * scale);
        defer mesh.deinit();
        try expectClosed(mesh);
        try std.testing.expectApproxEqRel(expected_area * 2.8 * scale * scale * scale, signedMeshVolume(mesh), 1e-5);
    }
    // Large (>= 256 vertices) ring carrying the same two opposite-flipping corners
    // exercises EarIndex.clipRounded with simultaneous source + stored cap checks.
    {
        const extra = 250;
        const large = try a.alloc(Point3, ring.len + extra);
        defer a.free(large);
        @memcpy(large[0..16], ring[0..16]);
        const p15 = ring[15];
        const p16 = ring[16];
        for (0..extra) |k| {
            const t = @as(f64, @floatFromInt(k + 1)) / @as(f64, @floatFromInt(extra + 1));
            large[16 + k] = .{
                p15[0] + t * (p16[0] - p15[0]),
                p15[1] + t * (p16[1] - p15[1]) + 0.01 * @sin(std.math.pi * t),
                0,
            };
        }
        large[16 + extra] = p16;
        const large_area = vec.newellNormal(large)[2] * 0.5;
        var mesh = try tessellateExtrude(a, a, large, .{ 0, 0, 1 }, 2.8);
        defer mesh.deinit();
        try expectClosed(mesh);
        try expectVolume(mesh, large_area * 2.8);
    }
    // Voided extrusion using the same outer ring exercises RoundedCaps on holes.
    {
        const hole = [_]Point3{
            .{ 0.65, -0.01, 0 },
            .{ 0.75, -0.01, 0 },
            .{ 0.75, 0.01, 0 },
            .{ 0.65, 0.01, 0 },
        };
        var mesh = try tessellateExtrudeWithHoles(a, a, &ring, &.{&hole}, .{ 0, 0, 1 }, 2.8);
        defer mesh.deinit();
        try expectClosed(mesh);
        try expectVolume(mesh, (expected_area - 0.002) * 2.8);
    }
}
