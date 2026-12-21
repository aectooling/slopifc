//! Pure-Zig tessellation for polygonal sweeps, profile holes, and revolutions.
//! General boolean CSG is out of scope; supported clipping returns explicit errors.

const std = @import("std");

const mesh_mod = @import("mesh.zig");
const taxonomy = @import("taxonomy.zig");
const vec = @import("vec.zig");
const bridge_holes = @import("bridge_holes.zig");
const absolute = @import("faceted_error.zig");
const render_rounding = @import("render_rounding.zig");
const fast_hash = @import("../fast_hash.zig");

pub const Mesh = mesh_mod.Mesh;
pub const Point3 = taxonomy.Point3;
pub const Vec3 = taxonomy.Vec3;

const Point2 = [2]f64;
const epsilon = 1e-10;
const minF64 = render_rounding.minF64;
const maxF64 = render_rounding.maxF64;

inline fn clamp01(t: f64) f64 {
    return if (t < 0) 0 else if (t > 1) 1 else t;
}

const FastU32Context = fast_hash.U32Context;

const FastEdgeContext = struct {
    pub fn hash(_: @This(), key: [2]u32) u64 {
        return fast_hash.mix64((@as(u64, key[0]) << 32) | key[1]);
    }
    pub fn eql(_: @This(), a: [2]u32, b: [2]u32) bool {
        return a[0] == b[0] and a[1] == b[1];
    }
};

const FastCrossingContext = struct {
    pub fn hash(_: @This(), key: CrossingKey) u64 {
        const hi = fast_hash.mix64((@as(u64, key.endpoint) << 32) | key.point[0]);
        return fast_hash.mix64(hi ^ ((@as(u64, key.point[1]) << 32) | key.point[2]));
    }
    pub fn eql(_: @This(), a: CrossingKey, b: CrossingKey) bool {
        return a.endpoint == b.endpoint and
            a.point[0] == b.point[0] and
            a.point[1] == b.point[1] and
            a.point[2] == b.point[2];
    }
};

const FastEdgeMap = std.HashMap([2]u32, u32, FastEdgeContext, std.hash_map.default_max_load_percentage);
const FastCrossingMap = std.HashMap(CrossingKey, u32, FastCrossingContext, std.hash_map.default_max_load_percentage);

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

    fn addTriangle(self: *MeshBuilder, a: u32, b: u32, c: u32) !void {
        if (a == b or b == c or c == a) return;
        const pa = self.vertex(a);
        const pb = self.vertex(b);
        const pc = self.vertex(c);
        const n = vec.cross(vec.sub(pb, pa), vec.sub(pc, pa));
        if (vec.dot(n, n) <= epsilon * epsilon) return;
        try self.tris.appendSlice(self.allocator, &.{ a, b, c });
    }

    // Hole-aware sweeps must remain closed and outward-wound after the f32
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
        if (!std.math.isFinite(normal_squared) or normal_squared <= epsilon * epsilon or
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
            const unit = vec.normalize(cross) orelse tiny: {
                const scale = maxF64(@abs(cross[0]), maxF64(@abs(cross[1]), @abs(cross[2])));
                if (!std.math.isFinite(scale) or scale == 0) continue;
                const scaled = vec.scale(cross, 1 / scale);
                const length = vec.length(scaled);
                if (!std.math.isFinite(length) or length == 0) continue;
                break :tiny vec.scale(scaled, 1 / length);
            };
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
    if (extrude_cache) |cache| if (base_loop.len <= 64) {
        const sweep = [4]f64{ direction[0], direction[1], direction[2], depth };
        const points = std.mem.sliceAsBytes(base_loop);
        const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, std.mem.asBytes(&sweep)), points);
        const slot = &cache.slots[@intCast(hash % cache.slots.len)];
        if (slot.load(.acquire)) |entry| {
            if (std.mem.eql(u8, points, std.mem.sliceAsBytes(entry.loop)) and
                std.mem.eql(u8, std.mem.asBytes(&sweep), std.mem.asBytes(&entry.sweep)))
                return entry.mesh.clone(allocator);
        } else {
            const mesh = try tessellateExtrudePolicy(false, allocator, scratch, base_loop, direction, depth);
            cache.remember(slot, base_loop, sweep, mesh) catch {};
            return mesh;
        }
    };
    return tessellateExtrudePolicy(false, allocator, scratch, base_loop, direction, depth);
}

/// Alternate cap diagonals for the measured context-precision retry only.
/// Positions remain the original endpoints cast to f32. The caller must prove
/// the complete source/output product domain and its absolute error budget.
pub fn tessellateExtrudeRenderedCaps(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
) !Mesh {
    return tessellateExtrudePolicy(true, allocator, scratch, base_loop, direction, depth);
}

/// Rounding moves each stored vertex on its own, so a sweep that leaves its cap
/// at a shallow angle can end up on the wrong side of it. Prove the solid as it
/// is stored. `rise` is the cosine between the sweep and the cap normal.
fn requireSolid(scratch: std.mem.Allocator, mesh: *Mesh, rise: f64) !void {
    if (!try @import("slab_source.zig").boundsStoredPrism(scratch, mesh.verts, mesh.tris)) return error.IncompleteGeometry;
    mesh.oblique = @abs(rise) < std.math.sqrt1_2;
}

fn tessellateExtrudePolicy(
    comptime rendered_caps: bool,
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

    const loop_normal = vec.normalize(vec.newellNormal(loop)) orelse return error.InvalidExtrude;
    if (!isPlanar(loop, loop_normal, 1e-6)) return error.InvalidExtrude;
    const facing = vec.dot(loop_normal, sweep);
    if (@abs(facing) <= epsilon) return error.InvalidExtrude;

    const cap_tris = if (rendered_caps) try triangulateRenderedLoop(scratch, loop, loop_normal, sweep) else try triangulateLoop(scratch, loop, loop_normal);
    defer scratch.free(cap_tris);
    if (cap_tris.len == 0) return error.InvalidExtrude;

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

    const loop_points_toward_top = facing > 0;
    if (rendered_caps) {
        try appendCheckedHoledCaps(&builder, base_indices, top_indices, cap_tris, loop_normal, loop_points_toward_top);
    } else {
        for (cap_tris) |tri| {
            if (loop_points_toward_top) {
                try builder.addTriangle(base_indices[tri[2]], base_indices[tri[1]], base_indices[tri[0]]);
                try builder.addTriangle(top_indices[tri[0]], top_indices[tri[1]], top_indices[tri[2]]);
            } else {
                try builder.addTriangle(base_indices[tri[0]], base_indices[tri[1]], base_indices[tri[2]]);
                try builder.addTriangle(top_indices[tri[2]], top_indices[tri[1]], top_indices[tri[0]]);
            }
        }
    }

    for (0..loop.len) |i| {
        const j = (i + 1) % loop.len;
        if (loop_points_toward_top) {
            try builder.addTriangle(base_indices[i], base_indices[j], top_indices[j]);
            try builder.addTriangle(base_indices[i], top_indices[j], top_indices[i]);
        } else {
            try builder.addTriangle(base_indices[i], top_indices[j], base_indices[j]);
            try builder.addTriangle(base_indices[i], top_indices[i], top_indices[j]);
        }
    }
    var result = try builder.finish();
    errdefer result.deinit();
    try requireSolid(scratch, &result, facing / depth);
    return result;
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
    const outer_normal = vec.normalize(vec.newellNormal(outer)) orelse return error.InvalidExtrude;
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
    appendCheckedHoledCaps(&builder, base_indices, top_indices, cap_tris, outer_normal, outer_points_toward_top) catch |err| switch (err) {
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
            try appendCheckedHoledCaps(&builder, base_indices, top_indices, rounded_tris, outer_normal, outer_points_toward_top);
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
    if (base_loop.len < 3 or !std.math.isFinite(angle) or @abs(angle) <= epsilon)
        return error.InvalidRevolution;
    const axis = vec.normalize(axis_direction) orelse return error.InvalidRevolution;
    const outer = try cleanLoop(scratch, base_loop);
    defer scratch.free(outer);
    if (outer.len < 3) return error.InvalidRevolution;
    const profile_normal = vec.normalize(vec.newellNormal(outer)) orelse return error.InvalidRevolution;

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

    var max_radius: f64 = 0;
    var radial_basis: ?Vec3 = null;
    for (loop) |p| {
        const rel = vec.sub(p, axis_point);
        const radial = vec.sub(rel, vec.scale(axis, vec.dot(rel, axis)));
        const radius = vec.length(radial);
        if (radius > max_radius) {
            max_radius = radius;
            radial_basis = vec.normalize(radial);
        }
    }
    const radial_x = radial_basis orelse return error.InvalidRevolution;
    if (!isPlanar(loop, profile_normal, 1e-6)) return error.InvalidRevolution;

    const abs_angle = @abs(angle);
    const revolution_limits = @import("revolution_limits.zig");
    const full_turn = @abs(abs_angle - revolution_limits.full_turn) <= revolution_limits.full_turn_tolerance;
    const min_segments: u32 = if (full_turn) 3 else 1;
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

    // Signed area in radius/axis coordinates sets side-face winding.
    const profile_2d = try scratch.alloc(Point2, outer.len);
    defer scratch.free(profile_2d);
    for (outer, 0..) |p, i| {
        const rel = vec.sub(p, axis_point);
        profile_2d[i] = .{ vec.dot(rel, radial_x), vec.dot(rel, axis) };
    }
    const profile_area = signedArea(profile_2d);
    if (@abs(profile_area) <= epsilon) return error.InvalidRevolution;
    const reverse_sides = profile_area * angle > 0;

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

    // Collapse profile vertices on the revolution axis.
    const axis_indices = try scratch.alloc(?u32, loop.len);
    defer scratch.free(axis_indices);
    @memset(axis_indices, null);

    for (0..rings) |ring| {
        const theta = angle * @as(f64, @floatFromInt(ring)) /
            @as(f64, @floatFromInt(segments));
        for (loop, 0..) |p, pi| {
            const rel = vec.sub(p, axis_point);
            const axial = vec.scale(axis, vec.dot(rel, axis));
            const radial = vec.sub(rel, axial);
            if (vec.length(radial) <= epsilon) {
                if (axis_indices[pi] == null)
                    axis_indices[pi] = try builder.addVertex(vec.add(axis_point, axial));
                indices[ring * loop.len + pi] = axis_indices[pi].?;
            } else {
                indices[ring * loop.len + pi] =
                    try builder.addVertex(vec.add(axis_point, vec.add(axial, rotateAroundAxis(radial, axis, theta))));
            }
        }
    }

    for (0..segments) |segment| {
        const next_ring = if (full_turn) (segment + 1) % rings else segment + 1;
        for (0..loop.len) |i| {
            const j = following[i];
            const a = indices[segment * loop.len + i];
            const b = indices[segment * loop.len + j];
            const c = indices[next_ring * loop.len + j];
            const d = indices[next_ring * loop.len + i];
            if (reverse_sides) {
                try builder.addTriangle(a, c, b);
                try builder.addTriangle(a, d, c);
            } else {
                try builder.addTriangle(a, b, c);
                try builder.addTriangle(a, c, d);
            }
        }
    }

    if (!full_turn) {
        for (cap_tris) |tri| {
            const s0 = indices[tri[0]];
            const s1 = indices[tri[1]];
            const s2 = indices[tri[2]];
            const end = segments * loop.len;
            const e0 = indices[end + tri[0]];
            const e1 = indices[end + tri[1]];
            const e2 = indices[end + tri[2]];
            if (reverse_sides) {
                try builder.addTriangle(s0, s1, s2);
                try builder.addTriangle(e2, e1, e0);
            } else {
                try builder.addTriangle(s2, s1, s0);
                try builder.addTriangle(e0, e1, e2);
            }
        }
    }
    return builder.finish();
}

/// A cut across every generator of an extrusion projects one complete cap
/// onto the plane. Keep its triangles and the side quads, avoiding extra
/// slivers where the plane crosses a long side diagonal near the end.
pub fn clipExtrusionEnd(allocator: std.mem.Allocator, mesh: Mesh, origin: Point3, normal: Vec3) !?Mesh {
    if (mesh.nv < 6 or mesh.nv % 2 != 0 or mesh.nt != 2 * @as(usize, mesh.nv) - 4) return null;
    // Require the paired vertices and mirrored caps of tessellateExtrudePolicy.
    // An earlier general clip will have changed this layout.
    const cap_indices = 3 * @as(usize, mesh.nv - 4);
    var i: usize = 0;
    while (i < cap_indices) : (i += 6) {
        for (0..3) |k| {
            const index = mesh.tris[i + k];
            if (index % 2 != 0 or mesh.tris[i + 5 - k] != index + 1) return null;
        }
    }
    const cut_base = vec.dot(vec.sub(meshPoint(mesh, 0), origin), normal) > 0;
    var builder = MeshBuilder{ .allocator = allocator };
    defer builder.deinit();
    var j: u32 = 0;
    while (j < mesh.nv) : (j += 2) {
        const next = (j + 2) % mesh.nv;
        const side = mesh.tris[cap_indices + 3 * @as(usize, j) ..][0..6];
        if (!std.mem.eql(u32, side, &.{ j, next, next + 1, j, next + 1, j + 1 }) and
            !std.mem.eql(u32, side, &.{ j, next + 1, next, j, j + 1, next + 1 })) return null;
        const a = meshPoint(mesh, j);
        const b = meshPoint(mesh, j + 1);
        const da = vec.dot(vec.sub(a, origin), normal);
        const db = vec.dot(vec.sub(b, origin), normal);
        if (!std.math.isFinite(da) or !std.math.isFinite(db)) return null;
        if (cut_base) {
            if (da < 0 or db >= 0) return null;
        } else if (db < 0 or da >= 0) return null;
        const p = vec.add(a, vec.scale(vec.sub(b, a), da / (da - db)));
        _ = try builder.addVertex(if (cut_base) p else a);
        _ = try builder.addVertex(if (cut_base) b else p);
    }
    i = 0;
    while (i < mesh.tris.len) : (i += 3) {
        const t = mesh.tris[i..][0..3];
        const a = meshPoint(mesh, t[0]);
        const expected = if (i < cap_indices and (t[0] % 2 == 0) == cut_base)
            normal
        else
            vec.cross(vec.sub(meshPoint(mesh, t[1]), a), vec.sub(meshPoint(mesh, t[2]), a));
        try builder.addTriangleChecked(t[0], t[1], t[2], expected);
    }
    return try builder.finish();
}

/// Clip mesh by plane; cap boundary so output stays closed.
pub fn clipMeshByPlane(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    plane_origin: Point3,
    plane_normal: Vec3,
) !Mesh {
    return clipMeshByPlaneImpl(false, allocator, scratch, mesh, plane_origin, plane_normal, null, null);
}

fn clipMeshByPlaneImpl(
    comptime checked: bool,
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    plane_origin: Point3,
    plane_normal: Vec3,
    proof: ?*const CsgPrecision,
    work_left: ?*usize,
) !Mesh {
    if (checked) try validateCsgPrecision(proof.?);
    if (!isFinitePoint(plane_origin)) return error.InvalidPlane;
    const normal = if (checked) try csgPlaneNormal(plane_normal) else vec.normalize(plane_normal) orelse return error.InvalidPlane;

    const dist = try scratch.alloc(f64, mesh.nv);
    defer scratch.free(dist);
    for (0..mesh.nv) |i| {
        const point = meshPoint(mesh, @intCast(i));
        if (!isFinitePoint(point)) return error.InvalidPolygon;
        const d = vec.dot(vec.sub(point, plane_origin), normal);
        if (!std.math.isFinite(d)) return error.InvalidPlane;
        if (checked) if (@abs(d) <= clip_plane_epsilon and @abs(d) > proof.?.precision) return error.InvalidPolygon;
        dist[i] = if (@abs(d) <= clip_plane_epsilon) 0 else d;
    }

    var builder: MeshBuilder = .{ .allocator = allocator };
    errdefer builder.deinit();

    const kept_remap = try scratch.alloc(?u32, mesh.nv);
    defer scratch.free(kept_remap);
    @memset(kept_remap, null);

    var edge_remap = FastEdgeMap.init(scratch);
    defer edge_remap.deinit();
    var crossing_remap = FastCrossingMap.init(scratch);
    defer crossing_remap.deinit();

    var ti: usize = 0;
    while (ti < mesh.tris.len) : (ti += 3) {
        const verts = [3]u32{ mesh.tris[ti], mesh.tris[ti + 1], mesh.tris[ti + 2] };
        const kept = [3]bool{
            dist[verts[0]] <= epsilon,
            dist[verts[1]] <= epsilon,
            dist[verts[2]] <= epsilon,
        };
        const kept_count: u8 = @as(u8, @intFromBool(kept[0])) +
            @as(u8, @intFromBool(kept[1])) + @as(u8, @intFromBool(kept[2]));

        if (kept_count == 3) {
            if (dist[verts[0]] == 0 and dist[verts[1]] == 0 and dist[verts[2]] == 0) {
                const a = meshPoint(mesh, verts[0]);
                const b = meshPoint(mesh, verts[1]);
                const c = meshPoint(mesh, verts[2]);
                if (vec.dot(vec.cross(vec.sub(b, a), vec.sub(c, a)), normal) <= 0) continue;
            }
            const na = try clipKeptVertex(&builder, mesh, kept_remap, verts[0]);
            const nb = try clipKeptVertex(&builder, mesh, kept_remap, verts[1]);
            const nc = try clipKeptVertex(&builder, mesh, kept_remap, verts[2]);
            if (checked) try checkClipPolygon(&builder, &.{ meshPoint(mesh, verts[0]), meshPoint(mesh, verts[1]), meshPoint(mesh, verts[2]) }, &.{ na, nb, nc }, &.{.{ 0, 1, 2 }}, .{ meshPoint(mesh, verts[0]), meshPoint(mesh, verts[1]), meshPoint(mesh, verts[2]) }, .{ 0, 0, 0 }, proof.?);
            try addProvedClipTriangle(checked, &builder, na, nb, nc);
            continue;
        }
        if (kept_count == 0) continue;

        // Singleton corner between two straddling neighbors.
        var singleton: usize = 0;
        for (0..3) |i| {
            if (kept[i] != kept[(i + 1) % 3] and kept[i] != kept[(i + 2) % 3]) {
                singleton = i;
                break;
            }
        }
        const x = verts[singleton];
        const y = verts[(singleton + 2) % 3];
        const z = verts[(singleton + 1) % 3];
        const p_yx = try clipEdgeCrossing(&builder, mesh, dist, kept_remap, &edge_remap, &crossing_remap, y, x);
        const p_xz = try clipEdgeCrossing(&builder, mesh, dist, kept_remap, &edge_remap, &crossing_remap, x, z);

        var source_error: Point3 = .{ 0, 0, 0 };
        if (checked) {
            const e1 = try clipSourceError(mesh, dist, y, x, plane_origin, normal);
            const e2 = try clipSourceError(mesh, dist, x, z, plane_origin, normal);
            for (0..3) |axis| source_error[axis] = maxF64(e1[axis], e2[axis]);
        }
        if (kept_count == 1) {
            const nx = try clipKeptVertex(&builder, mesh, kept_remap, x);
            if (checked) try checkClipPolygon(&builder, &.{ meshPoint(mesh, x), clipSourceCrossing(mesh, dist, x, z), clipSourceCrossing(mesh, dist, y, x) }, &.{ nx, p_xz, p_yx }, &.{.{ 0, 1, 2 }}, .{ meshPoint(mesh, verts[0]), meshPoint(mesh, verts[1]), meshPoint(mesh, verts[2]) }, source_error, proof.?);
            try addProvedClipTriangle(checked, &builder, nx, p_xz, p_yx);
        } else {
            const ny = try clipKeptVertex(&builder, mesh, kept_remap, y);
            const nz = try clipKeptVertex(&builder, mesh, kept_remap, z);
            if (checked) try checkClipPolygon(&builder, &.{ meshPoint(mesh, z), meshPoint(mesh, y), clipSourceCrossing(mesh, dist, y, x), clipSourceCrossing(mesh, dist, x, z) }, &.{ nz, ny, p_yx, p_xz }, &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }, .{ meshPoint(mesh, verts[0]), meshPoint(mesh, verts[1]), meshPoint(mesh, verts[2]) }, source_error, proof.?);
            try addProvedClipTriangle(checked, &builder, nz, ny, p_yx);
            try addProvedClipTriangle(checked, &builder, nz, p_yx, p_xz);
        }
    }

    // Cap actual retained boundary edges. Raw crossing chords include tangent
    // fragments which have no retained volume and would create duplicate caps.
    const on_plane = try scratch.alloc(bool, builder.verts.items.len / 3);
    defer scratch.free(on_plane);
    @memset(on_plane, false);
    for (kept_remap, dist) |mapped, d| {
        if (d == 0) if (mapped) |index| {
            on_plane[index] = true;
        };
    }
    var crossings = edge_remap.valueIterator();
    while (crossings.next()) |index| on_plane[index.*] = true;
    const PlaneEdge = struct { direction: [2]u32, count: u8 };
    var boundary = std.AutoHashMap([2]u32, PlaneEdge).init(scratch);
    defer boundary.deinit();
    var t: usize = 0;
    while (t < builder.tris.items.len) : (t += 3) {
        const tri = builder.tris.items[t..][0..3];
        for (0..3) |i| {
            const a = tri[i];
            const b = tri[(i + 1) % 3];
            // Existing open boundaries away from the plane are not new caps.
            if (!on_plane[a] or !on_plane[b]) continue;
            const key: [2]u32 = if (a < b) .{ a, b } else .{ b, a };
            const entry = try boundary.getOrPut(key);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .direction = .{ a, b }, .count = 1 };
            } else {
                const edge = entry.value_ptr;
                if (edge.count != 1 or edge.direction[0] != b or edge.direction[1] != a)
                    return error.InvalidPolygon;
                edge.count = 2;
            }
        }
    }
    var chords: std.ArrayListUnmanaged([2]u32) = .empty;
    defer chords.deinit(scratch);
    var edges = boundary.valueIterator();
    while (edges.next()) |edge| {
        if (edge.count == 1) try chords.append(scratch, .{ edge.direction[1], edge.direction[0] });
    }
    try capChordLoopsBudgeted(checked, &builder, scratch, chords.items, normal, proof, work_left);
    return builder.finish();
}

fn clipKeptVertex(builder: *MeshBuilder, mesh: Mesh, remap: []?u32, index: u32) !u32 {
    if (remap[index]) |existing| return existing;
    const v = try builder.addVertex(meshPoint(mesh, index));
    remap[index] = v;
    return v;
}

const CrossingKey = struct { endpoint: u32, point: [3]u32 };

fn clipEdgeCrossing(
    builder: *MeshBuilder,
    mesh: Mesh,
    dist: []const f64,
    kept_remap: []?u32,
    edge_remap: *FastEdgeMap,
    crossing_remap: *FastCrossingMap,
    a: u32,
    b: u32,
) !u32 {
    if (dist[a] == 0) return clipKeptVertex(builder, mesh, kept_remap, a);
    if (dist[b] == 0) return clipKeptVertex(builder, mesh, kept_remap, b);
    const key: [2]u32 = if (a < b) .{ a, b } else .{ b, a };
    if (edge_remap.get(key)) |existing| return existing;
    const da = dist[a];
    const db = dist[b];
    const t = da / (da - db);
    const pa = meshPoint(mesh, a);
    const pb = meshPoint(mesh, b);
    const p: Point3 = .{
        pa[0] + (pb[0] - pa[0]) * t,
        pa[1] + (pb[1] - pa[1]) * t,
        pa[2] + (pb[2] - pa[2]) * t,
    };
    // An intersection that collapses onto an off-plane endpoint in f32
    // storage cannot form a reliable boundary. Keeping both indices would
    // silently leave an open, zero-thickness mesh.
    const rounded = [3]f32{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) };
    const ai: usize = @as(usize, a) * 3;
    const bi: usize = @as(usize, b) * 3;
    if (std.mem.eql(f32, &rounded, mesh.verts[ai..][0..3]) or
        std.mem.eql(f32, &rounded, mesh.verts[bi..][0..3])) return error.InvalidPolygon;
    const bits: [3]u32 = .{
        if (rounded[0] == 0) 0 else @bitCast(rounded[0]),
        if (rounded[1] == 0) 0 else @bitCast(rounded[1]),
        if (rounded[2] == 0) 0 else @bitCast(rounded[2]),
    };
    const key_a = CrossingKey{ .endpoint = a, .point = bits };
    const key_b = CrossingKey{ .endpoint = b, .point = bits };
    const from_a = crossing_remap.get(key_a);
    const from_b = crossing_remap.get(key_b);
    if (from_a != null and from_b != null and from_a.? != from_b.?) return error.InvalidPolygon;
    // Adjacent source edges can meet at the same stored intersection after
    // rounding. Reuse it only when the edges share an input endpoint, so
    // unrelated touching fragments do not become welded together.
    const v = from_a orelse from_b orelse try builder.addVertex(p);
    try crossing_remap.put(key_a, v);
    try crossing_remap.put(key_b, v);
    try edge_remap.put(key, v);
    return v;
}

const CapLoop = struct {
    ids: []u32,
    points: []Point2,
    area: f64,
    convex: bool,
    parent: ?usize = null,
    depth: usize = 0,
};

// Bound the quadratic validation and the potentially cubic bridged ear clip.
// Large simple convex rings retain the linear fan path.
const max_cap_work = 10_000_000;

fn spendCapWork(left: *usize, amount: usize) !void {
    if (amount > left.*) {
        left.* = 0;
        return error.MeshTooLarge;
    }
    left.* -= amount;
}

/// Chain oriented chords, classify their containment, and cap each material
/// region with its immediate cavity rings. Invalid or ambiguous boundaries
/// fail explicitly rather than emitting missing caps or filling cavities.
fn capChordLoops(
    comptime checked: bool,
    builder: *MeshBuilder,
    scratch: std.mem.Allocator,
    chords: []const [2]u32,
    normal: Vec3,
    proof: ?*const CsgPrecision,
) !void {
    return capChordLoopsBudgeted(checked, builder, scratch, chords, normal, proof, null);
}

fn capChordLoopsBudgeted(
    comptime checked: bool,
    builder: *MeshBuilder,
    scratch: std.mem.Allocator,
    chords: []const [2]u32,
    normal: Vec3,
    proof: ?*const CsgPrecision,
    shared_work: ?*usize,
) !void {
    if (chords.len == 0) return;
    if (shared_work) |budget| try spendCapWork(budget, chords.len);

    var next = std.HashMap(u32, u32, FastU32Context, std.hash_map.default_max_load_percentage).init(scratch);
    defer next.deinit();
    for (chords) |c| {
        const entry = try next.getOrPut(c[0]);
        if (entry.found_existing) return error.InvalidPolygon;
        entry.value_ptr.* = c[1];
    }

    const axis: Vec3 = if (@abs(normal[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const u = vec.normalize(vec.cross(axis, normal)) orelse return error.InvalidPolygon;
    const v = vec.cross(normal, u);
    const origin = builder.vertex(chords[0][0]);
    const projected = try scratch.alloc(Point2, builder.verts.items.len / 3);
    defer scratch.free(projected);
    for (projected, 0..) |*point, i| {
        const rel = vec.sub(builder.vertex(@intCast(i)), origin);
        point.* = .{ vec.dot(rel, u), vec.dot(rel, v) };
        if (!std.math.isFinite(point[0]) or !std.math.isFinite(point[1])) return error.InvalidPolygon;
    }

    var loops: std.ArrayListUnmanaged(CapLoop) = .empty;
    defer {
        for (loops.items) |loop| {
            scratch.free(loop.ids);
            scratch.free(loop.points);
        }
        loops.deinit(scratch);
    }
    var visited = std.HashMap(u32, void, FastU32Context, std.hash_map.default_max_load_percentage).init(scratch);
    defer visited.deinit();
    var local_work: usize = max_cap_work;
    const work_left = shared_work orelse &local_work;

    for (chords) |start| {
        if (visited.contains(start[0])) continue;
        var chain: std.ArrayListUnmanaged(u32) = .empty;
        defer chain.deinit(scratch);
        var cur = start[0];
        while (!visited.contains(cur)) {
            try visited.put(cur, {});
            try chain.append(scratch, cur);
            cur = next.get(cur) orelse return error.InvalidPolygon;
        }
        if (chain.items.len < 3 or cur != chain.items[0]) return error.InvalidPolygon;

        const points = try scratch.alloc(Point2, chain.items.len);
        errdefer scratch.free(points);
        for (chain.items, 0..) |id, i| points[i] = projected[id];
        const area = signedArea(points);
        if (!std.math.isFinite(area) or @abs(area) <= epsilon) return error.InvalidPolygon;
        const convex = @import("convex_loop.zig").weakConvexWinding(points) != null;
        if (!convex) {
            const checks = std.math.mul(usize, points.len, points.len) catch return error.MeshTooLarge;
            try spendCapWork(work_left, checks);
            for (points, 0..) |a, i| {
                const b = points[(i + 1) % points.len];
                const c = points[(i + 2) % points.len];
                if (distanceSquared2(a, b) == 0 or
                    (@abs(orient(a, b, c)) <= epsilon and
                        (b[0] - a[0]) * (c[0] - b[0]) + (b[1] - a[1]) * (c[1] - b[1]) <= 0))
                    return error.InvalidPolygon;
                for (i + 1..points.len) |j| {
                    if (j == i + 1 or (i == 0 and j == points.len - 1)) continue;
                    if (segmentsTouch(a, b, points[j], points[(j + 1) % points.len]))
                        return error.InvalidPolygon;
                }
            }
        }
        const ids = try chain.toOwnedSlice(scratch);
        errdefer scratch.free(ids);
        try loops.append(scratch, .{ .ids = ids, .points = points, .area = area, .convex = convex });
    }

    // Subtraction represents adjacent solids as separate closed fragments.
    // Their outward loops may touch, but their interiors must remain disjoint.
    // Cavity contacts, crossings, and overlapping material remain ambiguous.
    for (loops.items, 0..) |a, i| {
        for (loops.items[i + 1 ..]) |b| {
            const checks = std.math.mul(usize, a.ids.len, b.ids.len) catch return error.MeshTooLarge;
            try spendCapWork(work_left, checks);
            var touching = false;
            for (a.points, 0..) |p, ai| {
                for (b.points, 0..) |q, bi| {
                    const p_next = a.points[(ai + 1) % a.points.len];
                    const q_next = b.points[(bi + 1) % b.points.len];
                    if (!segmentsTouch(p, p_next, q, q_next)) continue;
                    if (a.area < 0 or b.area < 0 or capEdgesOverlapOrCross(p, p_next, q, q_next))
                        return error.InvalidPolygon;
                    touching = true;
                }
            }
            if (touching and (try capBoundaryEnters(scratch, a.points, b.points, work_left) or
                try capBoundaryEnters(scratch, b.points, a.points, work_left))) return error.InvalidPolygon;
        }
    }
    for (loops.items, 0..) |*loop, i| {
        var parent_area = std.math.inf(f64);
        for (loops.items, 0..) |other, j| {
            if (i == j) continue;
            try spendCapWork(work_left, other.points.len);
            if (!pointStrictlyInsidePolygon(loop.points[0], other.points)) continue;
            loop.depth += 1;
            if (@abs(other.area) <= @abs(loop.area)) return error.InvalidPolygon;
            if (@abs(other.area) < parent_area) {
                loop.parent = j;
                parent_area = @abs(other.area);
            }
        }
        if ((loop.area > 0) != (loop.depth % 2 == 0)) return error.InvalidPolygon;
    }

    for (loops.items, 0..) |outer, outer_index| {
        if (outer.depth % 2 != 0) continue;
        var component: std.ArrayListUnmanaged(usize) = .empty;
        defer component.deinit(scratch);
        try component.append(scratch, outer_index);
        for (loops.items, 0..) |candidate, i| {
            if (candidate.parent != null and candidate.parent.? == outer_index)
                try component.append(scratch, i);
        }

        // An interior fan preserves every sample of a weakly convex boundary,
        // including the densely collinear boundaries left by previous cuts.
        if (component.items.len == 1 and outer.convex) {
            var center: Point3 = .{ 0, 0, 0 };
            for (outer.ids) |id| center = vec.add(center, vec.scale(builder.vertex(id), 1.0 / @as(f64, @floatFromInt(outer.ids.len))));
            var center_error: Point3 = .{ 0, 0, 0 };
            if (checked) {
                for (outer.ids) |id| {
                    const p = builder.vertex(id);
                    for (0..3) |coordinate_axis| center_error[coordinate_axis] = maxF64(center_error[coordinate_axis], @abs(p[coordinate_axis]));
                }
                // Each coordinate is a mean of n exact f32 inputs. Bound the
                // reciprocal, multiply and n additions before f32 insertion.
                for (0..3) |coordinate_axis| center_error[coordinate_axis] = if (center_error[coordinate_axis] == 0) 0 else std.math.nextAfter(f64, 4 * std.math.floatEps(f64) * (@as(f64, @floatFromInt(outer.ids.len)) + 4) * center_error[coordinate_axis], std.math.inf(f64));
            }
            const center_id = try builder.addVertex(center);
            const actual_center = builder.vertex(center_id);
            for (outer.ids, 0..) |a, i| {
                const b = outer.ids[(i + 1) % outer.ids.len];
                const cross = vec.cross(vec.sub(builder.vertex(a), actual_center), vec.sub(builder.vertex(b), actual_center));
                if (vec.dot(cross, normal) <= epsilon) return error.InvalidPolygon;
                if (checked) {
                    const source = [3]Point3{ center, builder.vertex(a), builder.vertex(b) };
                    try checkClipPolygon(builder, &source, &.{ center_id, a, b }, &.{.{ 0, 1, 2 }}, source, center_error, proof.?);
                }
                try builder.addTriangle(center_id, a, b);
            }
            continue;
        }

        const triangles = try triangulateCapComponent(scratch, projected, loops.items, component.items, work_left);
        defer scratch.free(triangles);
        try validateCapTriangles(scratch, projected, loops.items, component.items, triangles);
        for (triangles) |tri| {
            const old_len = builder.tris.items.len;
            try builder.addTriangle(tri[0], tri[1], tri[2]);
            if (builder.tris.items.len != old_len + 3) return error.InvalidPolygon;
        }
    }
}

fn capEdgesOverlapOrCross(a: Point2, b: Point2, c: Point2, d: Point2) bool {
    const ab_c = orient(a, b, c);
    const ab_d = orient(a, b, d);
    const cd_a = orient(c, d, a);
    const cd_b = orient(c, d, b);
    if (((ab_c > 0 and ab_d < 0) or (ab_c < 0 and ab_d > 0)) and
        ((cd_a > 0 and cd_b < 0) or (cd_a < 0 and cd_b > 0))) return true;
    if (@abs(ab_c) > epsilon or @abs(ab_d) > epsilon) return false;
    const ab: Point2 = .{ b[0] - a[0], b[1] - a[1] };
    const cd: Point2 = .{ d[0] - c[0], d[1] - c[1] };
    // Identically directed shared edges put both CCW interiors on the same
    // side. Opposite directions are the boundary between adjacent fragments.
    if (ab[0] * cd[0] + ab[1] * cd[1] <= 0) return false;
    const length_squared = distanceSquared2(a, b);
    const tc = ((c[0] - a[0]) * ab[0] + (c[1] - a[1]) * ab[1]) / length_squared;
    const td = ((d[0] - a[0]) * ab[0] + (d[1] - a[1]) * ab[1]) / length_squared;
    return minF64(1, maxF64(tc, td)) > maxF64(0, minF64(tc, td));
}

fn capBoundaryEnters(allocator: std.mem.Allocator, source: []const Point2, target: []const Point2, work_left: *usize) !bool {
    const capacity = std.math.add(usize, target.len, 2) catch return error.MeshTooLarge;
    var stack_params: [64]f64 = undefined;
    const heap_params = if (capacity > stack_params.len) try allocator.alloc(f64, capacity) else null;
    defer if (heap_params) |buf| allocator.free(buf);
    const parameters = if (heap_params) |buf| buf else stack_params[0..capacity];
    for (source, 0..) |a, i| {
        const b = source[(i + 1) % source.len];
        const edge: Point2 = .{ b[0] - a[0], b[1] - a[1] };
        const length_squared = distanceSquared2(a, b);
        var count: usize = 2;
        parameters[0] = 0;
        parameters[1] = 1;
        try spendCapWork(work_left, target.len);
        // Proper crossings were rejected above. Remaining crossings through a
        // target vertex split this segment into intervals to test separately.
        for (target) |p| {
            if (!pointOnSegment(p, a, b)) continue;
            parameters[count] = clamp01(((p[0] - a[0]) * edge[0] + (p[1] - a[1]) * edge[1]) / length_squared);
            count += 1;
        }
        if (count > 2) {
            if (count <= 32) {
                for (1..count) |k| {
                    const key = parameters[k];
                    var m = k;
                    while (m > 0 and parameters[m - 1] > key) : (m -= 1) {
                        parameters[m] = parameters[m - 1];
                    }
                    parameters[m] = key;
                }
            } else {
                std.mem.sortUnstable(f64, parameters[0..count], {}, std.sort.asc(f64));
            }
        }
        for (parameters[1..count], 0..) |end, j| {
            const start = parameters[j];
            if (end <= start) continue;
            const t = (start + end) * 0.5;
            const sample: Point2 = .{ a[0] + edge[0] * t, a[1] + edge[1] * t };
            try spendCapWork(work_left, target.len);
            if (pointStrictlyInsidePolygon(sample, target)) {
                try spendCapWork(work_left, std.math.mul(usize, target.len, 3) catch return error.MeshTooLarge);
                if (!capPointNearBoundary(sample, target) or !capPointNearBoundary(a, target) or
                    !capPointNearBoundary(b, target)) return true;
            }
        }
    }
    return false;
}

// Independently clipped neighboring fragments can differ by f32 rounding.
// Use the same absolute tolerance as plane classification for their shared edge.
fn capPointNearBoundary(point: Point2, polygon: []const Point2) bool {
    for (polygon, 0..) |a, i| {
        const b = polygon[(i + 1) % polygon.len];
        const edge: Point2 = .{ b[0] - a[0], b[1] - a[1] };
        const length_squared = distanceSquared2(a, b);
        if (length_squared == 0) continue;
        const t = clamp01(((point[0] - a[0]) * edge[0] + (point[1] - a[1]) * edge[1]) / length_squared);
        const nearest: Point2 = .{ a[0] + edge[0] * t, a[1] + edge[1] * t };
        if (distanceSquared2(point, nearest) <= clip_plane_epsilon * clip_plane_epsilon) return true;
    }
    return false;
}

fn capSegmentsConflict(points: []const Point2, a: u32, b: u32, c: u32, d: u32) bool {
    return bridge_holes.segmentsConflict(points, a, b, c, d);
}

fn capBridgeVisible(
    points: []const Point2,
    loops: []const CapLoop,
    component: []const usize,
    bridges: []const [2]u32,
    a: u32,
    b: u32,
    work_left: *usize,
) !bool {
    if (a == b or distanceSquared2(points[a], points[b]) <= epsilon * epsilon) return false;
    for (component) |index| {
        const ids = loops[index].ids;
        try spendCapWork(work_left, ids.len);
        for (ids, 0..) |c, i| {
            if (capSegmentsConflict(points, a, b, c, ids[(i + 1) % ids.len])) return false;
        }
    }
    try spendCapWork(work_left, bridges.len);
    for (bridges) |edge| {
        if (capSegmentsConflict(points, a, b, edge[0], edge[1])) return false;
    }
    const midpoint: Point2 = .{ (points[a][0] + points[b][0]) * 0.5, (points[a][1] + points[b][1]) * 0.5 };
    for (component, 0..) |index, i| {
        const polygon = loops[index].points;
        try spendCapWork(work_left, polygon.len);
        const inside = pointStrictlyInsidePolygon(midpoint, polygon);
        if (i == 0) {
            if (!inside) return false;
        } else {
            if (inside) return false;
            try spendCapWork(work_left, polygon.len);
            for (polygon, 0..) |p, j| {
                if (pointOnSegment(midpoint, p, polygon[(j + 1) % polygon.len])) return false;
            }
        }
    }
    return true;
}

fn triangulateCapComponent(
    allocator: std.mem.Allocator,
    points: []const Point2,
    loops: []const CapLoop,
    component: []const usize,
    work_left: *usize,
) ![][3]u32 {
    var ring: std.ArrayListUnmanaged(u32) = .empty;
    defer ring.deinit(allocator);
    try ring.appendSlice(allocator, loops[component[0]].ids);
    var pending: std.ArrayListUnmanaged(usize) = .empty;
    defer pending.deinit(allocator);
    try pending.appendSlice(allocator, component[1..]);
    var bridges: std.ArrayListUnmanaged([2]u32) = .empty;
    defer bridges.deinit(allocator);
    while (pending.items.len > 0) {
        const Choice = struct { hole: usize, ring_vertex: usize, hole_vertex: usize, distance: f64 };
        var best: ?Choice = null;
        for (pending.items, 0..) |hole_index, hi| {
            for (ring.items, 0..) |a, ri| {
                for (loops[hole_index].ids, 0..) |b, bi| {
                    try spendCapWork(work_left, 1);
                    const distance = distanceSquared2(points[a], points[b]);
                    if (best != null and distance >= best.?.distance) continue;
                    if (try capBridgeVisible(points, loops, component, bridges.items, a, b, work_left))
                        best = .{ .hole = hi, .ring_vertex = ri, .hole_vertex = bi, .distance = distance };
                }
            }
        }
        const choice = best orelse return error.InvalidPolygon;
        const hole = loops[pending.items[choice.hole]].ids;
        const ring_id = ring.items[choice.ring_vertex];
        const hole_id = hole[choice.hole_vertex];
        try bridges.append(allocator, .{ ring_id, hole_id });
        var spliced: std.ArrayListUnmanaged(u32) = .empty;
        defer spliced.deinit(allocator);
        try spliced.appendSlice(allocator, ring.items[0 .. choice.ring_vertex + 1]);
        for (0..hole.len) |i| try spliced.append(allocator, hole[(choice.hole_vertex + i) % hole.len]);
        try spliced.appendSlice(allocator, &.{ hole_id, ring_id });
        try spliced.appendSlice(allocator, ring.items[choice.ring_vertex + 1 ..]);
        ring.clearRetainingCapacity();
        try ring.appendSlice(allocator, spliced.items);
        _ = pending.orderedRemove(choice.hole);
    }
    return triangulateCapRing(allocator, points, ring.items, work_left);
}

fn triangulateCapRing(allocator: std.mem.Allocator, points: []const Point2, source: []const u32, work_left: *usize) ![][3]u32 {
    var ring: std.ArrayListUnmanaged(u32) = .empty;
    defer ring.deinit(allocator);
    try ring.appendSlice(allocator, source);
    var triangles: std.ArrayListUnmanaged([3]u32) = .empty;
    errdefer triangles.deinit(allocator);
    while (ring.items.len > 3) {
        var clipped = false;
        for (0..ring.items.len) |i| {
            const prev = ring.items[(i + ring.items.len - 1) % ring.items.len];
            const curr = ring.items[i];
            const next_id = ring.items[(i + 1) % ring.items.len];
            try spendCapWork(work_left, 1);
            if (orient(points[prev], points[curr], points[next_id]) <= epsilon) continue;
            // Never strand a collinear or repeated final triangle.
            if (ring.items.len == 4) {
                const last = ring.items[(i + 2) % 4];
                if (orient(points[prev], points[next_id], points[last]) <= epsilon) continue;
            }
            var contains = false;
            for (ring.items) |candidate| {
                try spendCapWork(work_left, 1);
                if (candidate == prev or candidate == curr or candidate == next_id) continue;
                if (pointInTriangle(points[candidate], points[prev], points[curr], points[next_id])) {
                    contains = true;
                    break;
                }
            }
            if (contains) continue;
            try triangles.append(allocator, .{ prev, curr, next_id });
            _ = ring.orderedRemove(i);
            clipped = true;
            break;
        }
        if (!clipped) return error.InvalidPolygon;
    }
    if (ring.items.len != 3 or orient(points[ring.items[0]], points[ring.items[1]], points[ring.items[2]]) <= epsilon)
        return error.InvalidPolygon;
    try triangles.append(allocator, .{ ring.items[0], ring.items[1], ring.items[2] });
    return triangles.toOwnedSlice(allocator);
}

// Positive triangles whose oriented internal edges cancel and whose remaining
// boundary is exactly the original loops cover each material region once.
// This catches invalid ears, lost collinear edges, and accidentally filled holes.
fn validateCapTriangles(
    allocator: std.mem.Allocator,
    points: []const Point2,
    loops: []const CapLoop,
    component: []const usize,
    triangles: []const [3]u32,
) !void {
    const Edge = struct { count: u8 = 0, balance: i8 = 0 };
    var edges = std.HashMap([2]u32, Edge, FastEdgeContext, std.hash_map.default_max_load_percentage).init(allocator);
    defer edges.deinit();
    for (triangles) |tri| {
        if (orient(points[tri[0]], points[tri[1]], points[tri[2]]) <= epsilon) return error.InvalidPolygon;
        for (0..3) |i| {
            const a = tri[i];
            const b = tri[(i + 1) % 3];
            if (a == b) return error.InvalidPolygon;
            const key: [2]u32 = if (a < b) .{ a, b } else .{ b, a };
            const entry = try edges.getOrPut(key);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            if (entry.value_ptr.count == 2) return error.InvalidPolygon;
            entry.value_ptr.count += 1;
            entry.value_ptr.balance += if (a < b) 1 else -1;
        }
    }
    for (component) |index| {
        const ids = loops[index].ids;
        for (ids, 0..) |a, i| {
            const b = ids[(i + 1) % ids.len];
            const key: [2]u32 = if (a < b) .{ a, b } else .{ b, a };
            const edge = edges.fetchRemove(key) orelse return error.InvalidPolygon;
            if (edge.value.count != 1 or edge.value.balance != @as(i8, if (a < b) 1 else -1))
                return error.InvalidPolygon;
        }
    }
    var internal = edges.valueIterator();
    while (internal.next()) |edge| {
        if (edge.count != 2 or edge.balance != 0) return error.InvalidPolygon;
    }
}

/// Bounding half-space: interior is `vec.dot(p - origin, normal) <= 0`.
const Plane = struct {
    origin: Point3,
    normal: Vec3,
};

/// Planar loop with consistent turn sign (collinear vertices skipped).
fn isConvexLoop(loop: []const Point3, normal: Vec3) bool {
    if (loop.len < 3) return false;
    var sign: f64 = 0;
    for (0..loop.len) |i| {
        const a = loop[i];
        const b = loop[(i + 1) % loop.len];
        const c = loop[(i + 2) % loop.len];
        const turn = vec.dot(vec.cross(vec.sub(b, a), vec.sub(c, b)), normal);
        if (@abs(turn) <= epsilon) continue;
        if (sign == 0) {
            sign = turn;
        } else if (sign * turn < 0) {
            return false;
        }
    }
    return sign != 0;
}

/// Outward half-spaces of the convex prism `tessellateExtrude` would build.
fn convexPrismPlanes(
    scratch: std.mem.Allocator,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
    bounds_out: *?PrismBounds,
) ![]Plane {
    if (base_loop.len < 3 or !std.math.isFinite(depth) or @abs(depth) <= epsilon)
        return error.InvalidExtrude;
    const unit_dir = vec.normalize(direction) orelse return error.InvalidExtrude;
    const sweep = vec.scale(unit_dir, depth);
    const loop = try cleanLoop(scratch, base_loop);
    defer scratch.free(loop);
    if (loop.len < 3) return error.InvalidExtrude;

    const loop_normal = vec.normalize(vec.newellNormal(loop)) orelse return error.InvalidExtrude;
    if (!isPlanar(loop, loop_normal, 1e-6)) return error.InvalidExtrude;
    const facing = vec.dot(loop_normal, sweep);
    if (@abs(facing) <= epsilon) return error.InvalidExtrude;
    if (!isConvexLoop(loop, loop_normal)) return error.NonConvexPrism;
    const sign: f64 = if (facing > 0) 1 else -1;

    var planes: std.ArrayListUnmanaged(Plane) = .empty;
    errdefer planes.deinit(scratch);
    try planes.append(scratch, .{ .origin = vec.add(loop[0], sweep), .normal = vec.scale(loop_normal, sign) });
    try planes.append(scratch, .{ .origin = loop[0], .normal = vec.scale(loop_normal, -sign) });
    for (0..loop.len) |i| {
        const j = (i + 1) % loop.len;
        const edge = vec.sub(loop[j], loop[i]);
        const n = vec.normalize(vec.scale(vec.cross(edge, sweep), sign)) orelse continue;
        try planes.append(scratch, .{ .origin = loop[i], .normal = n });
    }
    const result = try planes.toOwnedSlice(scratch);
    bounds_out.* = axisPrismBounds(loop, sweep);
    return result;
}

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

/// Subtract a simple planar prism, including concave profiles. A triangulation
/// partitions a concave cutter into disjoint triangular prisms; subtracting
/// their union is successive set difference. As with convex subtraction, the
/// result is a collection of closed fragments, not a welded union boundary.
/// The input mesh is never consumed, including on resource/geometry failures.
pub fn subtractPrism(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
) !Mesh {
    return subtractPrismImpl(false, allocator, scratch, mesh, base_loop, direction, depth, null, .{ false, false }, null, null);
}

/// Subtract the half-space on the positive side of the plane, limited to
/// `boundary` swept without end both ways along `axis`. The mesh is split at the
/// plane and only the part inside the half-space loses the swept boundary, so
/// the result is a collection of closed fragments, as with subtractPrism.
/// `plane_normal` is a unit vector. The input mesh is never consumed.
pub fn subtractBoundedHalfSpace(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    plane_origin: Point3,
    plane_normal: Vec3,
    boundary: []const Point3,
    axis: Vec3,
) !Mesh {
    const range = meshDistRange(mesh, plane_origin, plane_normal);
    if (range.max <= coincidence_epsilon) return mesh.clone(allocator);

    // Long enough for both ends of the swept boundary to clear the mesh.
    const direction = vec.normalize(axis) orelse return error.InvalidExtrude;
    const loop_normal = vec.normalize(vec.newellNormal(boundary)) orelse return error.InvalidExtrude;
    const facing = @abs(vec.dot(loop_normal, direction));
    if (facing <= epsilon) return error.InvalidExtrude;
    var reach: f64 = 0;
    for (0..mesh.nv) |i| reach = maxF64(reach, vec.length(vec.sub(meshPoint(mesh, @intCast(i)), boundary[0])));
    reach = (reach + 1) / facing;
    const base = try scratch.alloc(Point3, boundary.len);
    defer scratch.free(base);
    for (boundary, base) |p, *out| out.* = vec.sub(p, vec.scale(direction, reach));

    var pieces: std.ArrayListUnmanaged(Mesh) = .empty;
    errdefer {
        for (pieces.items) |*piece| piece.deinit();
        pieces.deinit(scratch);
    }
    try pieces.ensureTotalCapacity(scratch, 2);
    var inside: ?Mesh = null;
    defer if (inside) |*part| part.deinit();
    if (range.min < -coincidence_epsilon) {
        pieces.appendAssumeCapacity(try clipMeshByPlane(allocator, scratch, mesh, plane_origin, plane_normal));
        inside = try clipMeshByPlane(allocator, scratch, mesh, plane_origin, vec.scale(plane_normal, -1));
    }
    if (subtractPrism(allocator, scratch, inside orelse mesh, base, direction, 2 * reach)) |rest|
        pieces.appendAssumeCapacity(rest)
    else |err| if (err != error.EmptyMesh) return err;
    return mergePieces(allocator, scratch, &pieces);
}

/// Preserve source-proven end/base material when the actual clipping shortcut
/// would discard it. Unprotected callers retain the ordinary clipping policy.
pub fn subtractPrismProtectingCaps(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
    protected_caps: [2]bool,
) !Mesh {
    return subtractPrismImpl(false, allocator, scratch, mesh, base_loop, direction, depth, null, protected_caps, null, null);
}

fn subtractPrismImpl(
    comptime checked: bool,
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
    proof: ?*const CsgPrecision,
    protected_caps: [2]bool,
    shared_work: ?*usize,
    pieces_out: ?*std.ArrayListUnmanaged(Mesh),
) !Mesh {
    if (checked) try validateCsgPrecision(proof.?);
    const prism = try PreparedPrism.init(scratch, base_loop, direction, depth);
    defer prism.deinit(scratch);
    return subtractPreparedPrismImpl(checked, allocator, scratch, mesh, prism, direction, depth, proof, protected_caps, shared_work, pieces_out);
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

const PreparedPrism = struct {
    loop: []Point3,
    triangles: ?[][3]u32,
    sweep: Vec3,
    bounds: ?PrismBounds,

    fn init(scratch: std.mem.Allocator, base_loop: []const Point3, direction: Vec3, depth: f64) !PreparedPrism {
        if (base_loop.len > std.math.maxInt(u32)) return error.MeshTooLarge;
        const loop = try cleanLoop(scratch, base_loop);
        errdefer scratch.free(loop);
        if (loop.len < 3 or !std.math.isFinite(depth) or @abs(depth) <= epsilon)
            return error.InvalidExtrude;
        const normal = vec.normalize(vec.newellNormal(loop)) orelse return error.InvalidExtrude;
        if (!isPlanar(loop, normal, 1e-6)) return error.InvalidExtrude;
        const unit_dir = vec.normalize(direction) orelse return error.InvalidExtrude;
        const sweep = vec.scale(unit_dir, depth);
        if (!isFinitePoint(sweep) or @abs(vec.dot(normal, sweep)) <= epsilon)
            return error.InvalidExtrude;

        const axis: Vec3 = if (@abs(normal[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        const u = vec.normalize(vec.cross(axis, normal)) orelse return error.InvalidPolygon;
        const v = vec.cross(normal, u);
        const points = try scratch.alloc(Point2, loop.len);
        defer scratch.free(points);
        for (loop, 0..) |p, i| {
            const rel = vec.sub(p, loop[0]);
            points[i] = .{ vec.dot(rel, u), vec.dot(rel, v) };
        }
        if (try requireSimpleLoop(points) or isConvexLoop(loop, normal))
            return .{ .loop = loop, .triangles = null, .sweep = sweep, .bounds = sweptPrismBounds(loop, sweep) };

        const triangles = try triangulateLoop(scratch, loop, normal);
        errdefer scratch.free(triangles);
        // Ear clipping must represent the entire polygon with nondegenerate ears.
        if (triangles.len != loop.len - 2) return error.InvalidPolygon;
        for (triangles) |tri| {
            if (orient(points[tri[0]], points[tri[1]], points[tri[2]]) <= epsilon)
                return error.InvalidPolygon;
        }

        return .{ .loop = loop, .triangles = triangles, .sweep = sweep, .bounds = sweptPrismBounds(loop, sweep) };
    }

    fn deinit(self: PreparedPrism, scratch: std.mem.Allocator) void {
        if (self.triangles) |triangles| scratch.free(triangles);
        scratch.free(self.loop);
    }
};

fn subtractPreparedPrismImpl(
    comptime checked: bool,
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    prism: PreparedPrism,
    direction: Vec3,
    depth: f64,
    proof: ?*const CsgPrecision,
    protected_caps: [2]bool,
    shared_work: ?*usize,
    pieces_out: ?*std.ArrayListUnmanaged(Mesh),
) !Mesh {
    const loop = prism.loop;
    const triangles = prism.triangles orelse
        return subtractConvexPrismImpl(checked, allocator, scratch, mesh, loop, direction, depth, shared_work, proof, protected_caps, true, pieces_out, shared_work, pieces_out != null);
    const sweep = prism.sweep;
    var local_work: usize = max_prism_clip_work;
    const work_left = shared_work orelse &local_work;
    const whole_bounds = axisPrismBounds(loop, sweep);
    const whole_identity = try outsidePrismBounds(checked, mesh, &.{}, whole_bounds, work_left);
    var remaining = Mesh.empty(allocator);
    defer remaining.deinit();
    for (triangles, 0..) |tri, i| {
        const triangle = [3]Point3{ loop[tri[0]], loop[tri[1]], loop[tri[2]] };
        const source = if (i == 0) mesh else remaining;
        const cut = try subtractConvexPrismImpl(checked, allocator, scratch, source, &triangle, direction, depth, work_left, proof, protected_caps, whole_identity, null, shared_work, pieces_out != null);
        remaining.deinit();
        remaining = cut;
    }
    if (pieces_out) |out| {
        try out.append(allocator, remaining);
        remaining = Mesh.empty(allocator);
        return Mesh.empty(allocator);
    }
    const result = remaining;
    remaining = Mesh.empty(allocator);
    return result;
}

// Modest, translation-independent tolerance for f32 drift after prior clips.
// Scaling this by absolute coordinates would erase representable small cuts.
const clip_plane_epsilon = 1e-6;

const max_decomposed_prism_points = 256;
const max_prism_clip_work = 10_000_000;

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

/// Subtract a convex prism from `mesh` via sequential half-space clipping.
/// `mesh` is not consumed. Returns `error.NonConvexPrism` or `error.EmptyMesh`.
pub fn subtractConvexPrism(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
) !Mesh {
    return subtractConvexPrismBudgeted(false, allocator, scratch, mesh, base_loop, direction, depth, null, null, .{ false, false }, true);
}

fn subtractConvexPrismBudgeted(
    comptime checked: bool,
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
    work_left: ?*usize,
    proof: ?*const CsgPrecision,
    protected_caps: [2]bool,
    allow_identity: bool,
) !Mesh {
    return subtractConvexPrismImpl(checked, allocator, scratch, mesh, base_loop, direction, depth, work_left, proof, protected_caps, allow_identity, null, null, false);
}

fn subtractConvexPrismImpl(
    comptime checked: bool,
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: Mesh,
    base_loop: []const Point3,
    direction: Vec3,
    depth: f64,
    work_left: ?*usize,
    proof: ?*const CsgPrecision,
    protected_caps: [2]bool,
    allow_identity: bool,
    pieces_out: ?*std.ArrayListUnmanaged(Mesh),
    cap_work: ?*usize,
    fragment_local: bool,
) !Mesh {
    var prism_bounds: ?PrismBounds = null;
    const planes = try convexPrismPlanes(scratch, base_loop, direction, depth, &prism_bounds);
    defer scratch.free(planes);
    const disjoint = allow_identity and try outsidePrismBounds(checked, mesh, planes, prism_bounds, work_left);
    if (disjoint) {
        var copy = try mesh.clone(allocator);
        errdefer copy.deinit();
        if (pieces_out) |out| {
            try out.append(allocator, copy);
            return Mesh.empty(allocator);
        }
        return copy;
    }

    var remaining = try mesh.clone(allocator);
    var remaining_alive = true;
    defer if (remaining_alive) remaining.deinit();

    var pieces: std.ArrayListUnmanaged(Mesh) = .empty;
    errdefer {
        for (pieces.items) |*m| m.deinit();
        pieces.deinit(scratch);
    }

    for (planes, 0..) |p, plane_index| {
        if (work_left) |budget| {
            const work = std.math.mul(usize, remaining.nt, 2) catch return error.MeshTooLarge;
            if (work > budget.*) {
                budget.* = 0;
                return error.MeshTooLarge;
            }
            budget.* -= work;
        }
        // Skip clip when the plane is coincident (f32 drift after prior clips).
        const range = meshDistRange(remaining, p.origin, p.normal);
        if (fragment_local and ((range.max != 0 and @abs(range.max) <= coincidence_epsilon) or
            (range.min != 0 and @abs(range.min) <= coincidence_epsilon)))
            return error.FragmentCoincidence;
        if (range.max <= coincidence_epsilon) {
            if (plane_index < 2 and protected_caps[plane_index]) return error.BooleanOperationFailed;
            continue;
        }
        if (range.min >= -coincidence_epsilon) {
            pieces.append(scratch, remaining) catch |err| {
                remaining_alive = false;
                remaining.deinit();
                return err;
            };
            remaining_alive = false;
            return finishPrismPieces(allocator, scratch, &pieces, pieces_out);
        }

        if (clipMeshByPlaneImpl(checked, allocator, scratch, remaining, p.origin, vec.scale(p.normal, -1), proof, cap_work)) |outside| {
            pieces.append(scratch, outside) catch |err| {
                var o = outside;
                o.deinit();
                return err;
            };
        } else |err| switch (err) {
            error.EmptyMesh => {},
            else => return err,
        }

        const inside = clipMeshByPlaneImpl(checked, allocator, scratch, remaining, p.origin, p.normal, proof, cap_work) catch |err| switch (err) {
            error.EmptyMesh => {
                remaining_alive = false;
                remaining.deinit();
                return finishPrismPieces(allocator, scratch, &pieces, pieces_out);
            },
            else => return err,
        };
        remaining.deinit();
        remaining = inside;
    }
    remaining_alive = false;
    remaining.deinit();
    return finishPrismPieces(allocator, scratch, &pieces, pieces_out);
}

const PrismBounds = [3]@import("render_rounding.zig").Interval;

// Called only after the existing profile validation and plane construction.
fn axisPrismBounds(loop: []const Point3, sweep: Vec3) ?PrismBounds {
    if (loop.len < 3 or !isFinitePoint(sweep)) return null;
    var axis: ?usize = null;
    for (sweep, 0..) |component, i| if (component != 0) {
        if (axis != null) return null;
        axis = i;
    };
    const fixed = axis orelse return null;
    for (loop) |p| if (p[fixed] != loop[0][fixed]) return null;
    return sweptPrismBounds(loop, sweep);
}

// Conservative world-axis bounds also cover rotated/oblique convex cutters.
fn sweptPrismBounds(loop: []const Point3, sweep: Vec3) ?PrismBounds {
    if (loop.len < 3 or !isFinitePoint(sweep)) return null;
    const rounding = @import("render_rounding.zig");
    var bounds: PrismBounds = @splat(.{ .low = std.math.inf(f64), .high = -std.math.inf(f64) });
    for (loop) |p| {
        if (!isFinitePoint(p)) return null;
        for (0..3) |i| {
            const end = rounding.subtract(.{ .low = p[i], .high = p[i] }, .{ .low = -sweep[i], .high = -sweep[i] });
            if (!std.math.isFinite(end.low) or !std.math.isFinite(end.high)) return null;
            bounds[i].low = minF64(bounds[i].low, minF64(p[i], end.low));
            bounds[i].high = maxF64(bounds[i].high, maxF64(p[i], end.high));
        }
    }
    return bounds;
}

// Prove an input-prism identity before clipping can fragment the host.
// Unsupported frames retain the original clipping route without added scans.
fn outsidePrismBounds(comptime checked: bool, mesh: Mesh, planes: []const Plane, prism_bounds: ?PrismBounds, work_left: ?*usize) !bool {
    const cutter = prism_bounds orelse return false;
    try Mesh.checkCounts(mesh.nv, mesh.nt);
    if (work_left) |budget| {
        const plane_work = std.math.mul(usize, planes.len, 2) catch return error.MeshTooLarge;
        const mesh_work = std.math.add(usize, mesh.nv, mesh.nt) catch return error.MeshTooLarge;
        const work = std.math.add(usize, mesh_work, plane_work) catch return error.MeshTooLarge;
        if (work > budget.*) {
            budget.* = 0;
            return error.MeshTooLarge;
        }
        budget.* -= work;
    }
    try mesh.validateForExport();
    for (mesh.norms) |n| if (!std.math.isFinite(n)) return error.InvalidPolygon;
    for (planes) |p| {
        if (!isFinitePoint(p.origin) or !isFinitePoint(p.normal)) return error.InvalidPlane;
        if (checked) _ = try csgPlaneNormal(p.normal);
    }
    var bounds: PrismBounds = @splat(.{ .low = std.math.inf(f64), .high = -std.math.inf(f64) });
    for (0..mesh.nv) |i| for (0..3) |axis| {
        const x: f64 = mesh.verts[i * 3 + axis];
        bounds[axis].low = minF64(bounds[axis].low, x);
        bounds[axis].high = maxF64(bounds[axis].high, x);
    };
    for (0..3) |axis| {
        if (bounds[axis].high < cutter[axis].low or cutter[axis].high < bounds[axis].low) return true;
    }
    return false;
}

/// Looser than `epsilon` for f32 vertex drift after prior clips.
pub const coincidence_epsilon = 1e-4;

fn meshDistRange(mesh: Mesh, origin: Point3, normal: Vec3) struct { min: f64, max: f64 } {
    var lo = std.math.inf(f64);
    var hi = -std.math.inf(f64);
    var i: u32 = 0;
    while (i < mesh.nv) : (i += 1) {
        const d = vec.dot(vec.sub(meshPoint(mesh, i), origin), normal);
        lo = minF64(lo, d);
        hi = maxF64(hi, d);
    }
    return .{ .min = lo, .max = hi };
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

fn appendCheckedHoledCaps(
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
    const loop_normal = vec.normalize(vec.newellNormal(loop)) orelse return error.InvalidExtrude;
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

pub fn triangulateLoop(
    allocator: std.mem.Allocator,
    loop: []const Point3,
    normal: Vec3,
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
    return earClipRing(allocator, points, ring.items);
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
        const base = try allocator.alloc(Point3, total_points);
        defer allocator.free(base);
        const top = try allocator.alloc(Point3, total_points);
        defer allocator.free(top);
        point_offset = 0;
        for (0..holes.len + 1) |li| {
            const loop = if (li == 0) outer else holes[li - 1];
            for (loop) |p| {
                const end = vec.add(p, sweep);
                for (0..3) |dimension| {
                    base[point_offset][dimension] = @as(f32, @floatCast(p[dimension]));
                    top[point_offset][dimension] = @as(f32, @floatCast(end[dimension]));
                }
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
        const rounded = RoundedCaps{ .base = base, .top = top, .normal = normal };
        return earClipRingBudgeted(allocator, points, ring, &work_left, &rounded);
    }
    const ring = if (reference)
        try bridge_holes.buildUnvalidatedReference(epsilon, allocator, points, outer.len, hole_lens, diverged)
    else
        try bridge_holes.build(epsilon, allocator, points, outer.len, hole_lens);
    defer allocator.free(ring);
    const tris = try earClipRingPolicy(reference, allocator, points, ring, &work_left, null, diverged);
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

fn triangulateRenderedLoop(allocator: std.mem.Allocator, loop: []const Point3, normal: Vec3, sweep: Vec3) ![][3]u32 {
    const base = try allocator.alloc(Point3, loop.len);
    defer allocator.free(base);
    const top = try allocator.alloc(Point3, loop.len);
    defer allocator.free(top);
    const points = try allocator.alloc(Point2, loop.len);
    defer allocator.free(points);
    const ring = try allocator.alloc(u32, loop.len);
    defer allocator.free(ring);
    var drop: usize = 0;
    for (1..3) |axis| if (@abs(normal[axis]) > @abs(normal[drop])) {
        drop = axis;
    };
    for (loop, 0..) |p, i| {
        for (0..3) |axis| {
            base[i][axis] = @as(f32, @floatCast(p[axis]));
            top[i][axis] = @as(f32, @floatCast(p[axis] + sweep[axis]));
        }
        points[i] = .{ base[i][(drop + 1) % 3], base[i][(drop + 2) % 3] };
        // earClipRing emits positive projected winding. Keep it aligned with
        // the original profile normal, including clockwise source profiles.
        if (normal[drop] < 0) points[i][0] = -points[i][0];
        ring[i] = @intCast(i);
    }
    var work: usize = bridge_holes.max_work;
    const rounded: RoundedCaps = .{ .base = base, .top = top, .normal = normal };
    return earClipRingBudgeted(allocator, points, ring, &work, &rounded);
}

// Fallback ear choices must stay positive and nondegenerate after conversion
// at both ends of the sweep. The ordinary path does not allocate these arrays.
const RoundedCaps = struct {
    base: []const Point3,
    top: []const Point3,
    normal: Vec3,

    fn supports(self: *const RoundedCaps, a: u32, b: u32, c: u32) bool {
        for ([_][]const Point3{ self.base, self.top }) |points| {
            const n = vec.cross(vec.sub(points[b], points[a]), vec.sub(points[c], points[a]));
            const squared = vec.dot(n, n);
            const alignment = vec.dot(n, self.normal);
            if (!std.math.isFinite(squared) or squared <= epsilon * epsilon or
                !std.math.isFinite(alignment) or alignment <= 0) return false;
        }
        return true;
    }
};

fn earClipRing(
    allocator: std.mem.Allocator,
    points: []const Point2,
    source_ring: []const u32,
) ![][3]u32 {
    return earClipRingBudgeted(allocator, points, source_ring, null, null);
}

fn earClipRingBudgeted(
    allocator: std.mem.Allocator,
    points: []const Point2,
    source_ring: []const u32,
    work_left: ?*usize,
    rounded: ?*const RoundedCaps,
) ![][3]u32 {
    return earClipRingPolicy(false, allocator, points, source_ring, work_left, rounded, null);
}

fn earClipRingPolicy(
    comptime reference: bool,
    allocator: std.mem.Allocator,
    points: []const Point2,
    source_ring: []const u32,
    work_left: ?*usize,
    rounded: ?*const RoundedCaps,
    diverged: ?*bool,
) ![][3]u32 {
    var ring: std.ArrayListUnmanaged(u32) = .empty;
    defer ring.deinit(allocator);
    try ring.appendSlice(allocator, source_ring);
    if (ringArea(points, ring.items) < 0) std.mem.reverse(u32, ring.items);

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
            if (orient(points[prev], points[curr], points[next]) <= epsilon) continue;
            if (rounded) |caps| if (!caps.supports(prev, curr, next)) continue;
            if (work_left != null and ring.items.len == 4) {
                const last = ring.items[(i + 2) % 4];
                if (orient(points[prev], points[next], points[last]) <= epsilon) {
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
                if (distanceSquared2(points[candidate], points[prev]) <= epsilon or
                    distanceSquared2(points[candidate], points[curr]) <= epsilon or
                    distanceSquared2(points[candidate], points[next]) <= epsilon)
                    continue;
                if (pointInTriangle(points[candidate], points[prev], points[curr], points[next])) {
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

fn pointInTriangle(p: Point2, a: Point2, b: Point2, c: Point2) bool {
    const ab = orient(a, b, p);
    const bc = orient(b, c, p);
    const ca = orient(c, a, p);
    return ab >= -epsilon and bc >= -epsilon and ca >= -epsilon;
}

fn pointStrictlyInsidePolygon(p: Point2, polygon: []const Point2) bool {
    var inside = false;
    for (polygon, 0..) |a, i| {
        const b = polygon[(i + 1) % polygon.len];
        if (pointOnSegment(p, a, b)) return false;
        if ((a[1] > p[1]) != (b[1] > p[1])) {
            const crossing_x = (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0];
            if (p[0] < crossing_x) inside = !inside;
        }
    }
    return inside;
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

test "clipMeshByPlane on an off-center angled plane stays closed and shrinks volume" {
    const allocator = std.testing.allocator;
    const square = [_]Point3{
        .{ 0, 0, 0 },
        .{ 2, 0, 0 },
        .{ 2, 2, 0 },
        .{ 0, 2, 0 },
    };
    var cube = try tessellateExtrude(allocator, allocator, &square, .{ 0, 0, 1 }, 2);
    defer cube.deinit();

    var clipped = try clipMeshByPlane(allocator, allocator, cube, .{ 1.5, 1, 1 }, .{ 1, 1, 1 });
    defer clipped.deinit();
    try expectClosed(clipped);
    const volume = signedMeshVolume(clipped);
    try std.testing.expect(volume > epsilon);
    try std.testing.expect(volume < 8 - epsilon);
}

test "subtractConvexPrism carves a bounded notch out of a box, closed with the right volume" {
    const allocator = std.testing.allocator;
    var wall = try tessellateExtrude(
        allocator,
        allocator,
        &[_]Point3{ .{ -2, -0.1, 0 }, .{ 2, -0.1, 0 }, .{ 2, 0.1, 0 }, .{ -2, 0.1, 0 } },
        .{ 0, 0, 1 },
        3.0,
    );
    defer wall.deinit();

    var cut = try subtractConvexPrism(
        allocator,
        allocator,
        wall,
        &[_]Point3{ .{ 1, -0.1, 0.5 }, .{ 2, -0.1, 0.5 }, .{ 2, 0.1, 0.5 }, .{ 1, 0.1, 0.5 } },
        .{ 0, 0, 1 },
        2.0,
    );
    defer cut.deinit();
    try expectClosed(cut);
    try expectVolume(cut, 2.0);
}

test "clipMeshByPlane preserves a nested cavity in the cap" {
    const allocator = std.testing.allocator;
    const outer = [_]Point3{ .{ -2, -2, 0 }, .{ 2, -2, 0 }, .{ 2, 2, 0 }, .{ -2, 2, 0 } };
    var hole = [_]Point3{ .{ -1, -1, 0 }, .{ 1, -1, 0 }, .{ 1, 1, 0 }, .{ -1, 1, 0 } };
    var tube = try tessellateExtrudeWithHoles(allocator, allocator, &outer, &.{&hole}, .{ 0, 0, 1 }, 2);
    defer tube.deinit();
    var cut = try clipMeshByPlane(allocator, allocator, tube, .{ 0, 0, 1 }, .{ 0, 0, 1 });
    defer cut.deinit();
    try expectClosedOriented(cut);
    try expectVolume(cut, 12);
    try expectCapArea(cut, .{ 0, 0, 1 }, .{ 0, 0, 1 }, 12);
    try expectHorizontalCapCoverage(cut, .{ 0, 0, 1 }, false);
    try expectHorizontalCapCoverage(cut, .{ 1.5, 0, 1 }, true);
    try expectVolume(tube, 24);
    try expectClosed(tube);
}

fn addTestCapRing(builder: *MeshBuilder, chords: *std.ArrayListUnmanaged([2]u32), points: []const Point2) !void {
    const first: u32 = @intCast(builder.verts.items.len / 3);
    for (points) |p| _ = try builder.addVertex(.{ p[0], p[1], 0 });
    for (0..points.len) |i| try chords.append(builder.allocator, .{ first + @as(u32, @intCast(i)), first + @as(u32, @intCast((i + 1) % points.len)) });
}

test "capChordLoops bridges multiple holes inside a concave boundary" {
    const allocator = std.testing.allocator;
    var builder: MeshBuilder = .{ .allocator = allocator };
    defer builder.deinit();
    var chords: std.ArrayListUnmanaged([2]u32) = .empty;
    defer chords.deinit(allocator);
    try addTestCapRing(&builder, &chords, &.{
        .{ 0, 0 }, .{ 8, 0 }, .{ 8, 2 }, .{ 3, 2 }, .{ 3, 6 }, .{ 8, 6 }, .{ 8, 8 }, .{ 0, 8 },
    });
    try addTestCapRing(&builder, &chords, &.{ .{ 1, 6.5 }, .{ 1, 7.5 }, .{ 2, 7.5 }, .{ 2, 6.5 } });
    try addTestCapRing(&builder, &chords, &.{ .{ 6, 0.5 }, .{ 6, 1.5 }, .{ 7, 1.5 }, .{ 7, 0.5 } });
    try capChordLoops(false, &builder, allocator, chords.items, .{ 0, 0, 1 }, null);
    var cap = try builder.finish();
    defer cap.deinit();
    try expectCapArea(cap, .{ 0, 0, 0 }, .{ 0, 0, 1 }, 42);
}

test "subtractPrism subtracts a concave L cutter with correct volume and closed fragments" {
    const allocator = std.testing.allocator;
    var box = try tessellateExtrude(allocator, allocator, &.{
        .{ -2, -2, 0 }, .{ 2, -2, 0 }, .{ 2, 2, 0 }, .{ -2, 2, 0 },
    }, .{ 0, 0, 1 }, 2);
    defer box.deinit();
    var concave = [_]Point3{
        .{ 0, 0, 0.5 },     .{ 1, 0, 0.5 },   .{ 1, 0.5, 0.5 },
        .{ 0.5, 0.5, 0.5 }, .{ 0.5, 1, 0.5 }, .{ 0, 1, 0.5 },
    };
    for (0..2) |_| {
        for ([_]f64{ 0.5, -0.5 }) |depth| {
            var cut = try subtractPrism(allocator, allocator, box, &concave, .{ 0, 0, 1 }, depth);
            defer cut.deinit();
            try expectVolume(cut, 32 - 0.75 * 0.5);
            try expectClosed(cut);
        }
        std.mem.reverse(Point3, &concave);
    }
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

fn expectClosedOriented(mesh: Mesh) !void {
    const Edge = struct { count: u32 = 0, balance: i32 = 0 };
    var edges = std.AutoHashMap([2]u32, Edge).init(std.testing.allocator);
    defer edges.deinit();
    var ti: usize = 0;
    while (ti < mesh.tris.len) : (ti += 3) {
        const tri = mesh.tris[ti..][0..3];
        for (0..3) |i| {
            const a = tri[i];
            const b = tri[(i + 1) % 3];
            const key: [2]u32 = if (a < b) .{ a, b } else .{ b, a };
            const entry = try edges.getOrPut(key);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            entry.value_ptr.count += 1;
            entry.value_ptr.balance += if (a < b) 1 else -1;
        }
    }
    var it = edges.valueIterator();
    while (it.next()) |edge| {
        try std.testing.expectEqual(@as(u32, 2), edge.count);
        try std.testing.expectEqual(@as(i32, 0), edge.balance);
    }
}

fn expectCapArea(mesh: Mesh, origin: Point3, direction: Vec3, expected: f64) !void {
    const normal = vec.normalize(direction).?;
    var area: f64 = 0;
    var ti: usize = 0;
    while (ti < mesh.tris.len) : (ti += 3) {
        const a = meshPoint(mesh, mesh.tris[ti]);
        const b = meshPoint(mesh, mesh.tris[ti + 1]);
        const c = meshPoint(mesh, mesh.tris[ti + 2]);
        if (@abs(vec.dot(vec.sub(a, origin), normal)) > 1e-5 or
            @abs(vec.dot(vec.sub(b, origin), normal)) > 1e-5 or
            @abs(vec.dot(vec.sub(c, origin), normal)) > 1e-5) continue;
        const contribution = vec.dot(vec.cross(vec.sub(b, a), vec.sub(c, a)), normal) * 0.5;
        try std.testing.expect(contribution > 0);
        area += contribution;
    }
    try std.testing.expectApproxEqAbs(expected, area, 1e-5);
}

fn expectHorizontalCapCoverage(mesh: Mesh, point: Point3, expected: bool) !void {
    var covered = false;
    var ti: usize = 0;
    while (ti < mesh.tris.len) : (ti += 3) {
        const a = meshPoint(mesh, mesh.tris[ti]);
        const b = meshPoint(mesh, mesh.tris[ti + 1]);
        const c = meshPoint(mesh, mesh.tris[ti + 2]);
        if (@abs(a[2] - point[2]) > 1e-6 or @abs(b[2] - point[2]) > 1e-6 or @abs(c[2] - point[2]) > 1e-6) continue;
        const p2: Point2 = .{ point[0], point[1] };
        const a2: Point2 = .{ a[0], a[1] };
        const b2: Point2 = .{ b[0], b[1] };
        const c2: Point2 = .{ c[0], c[1] };
        const ab = orient(a2, b2, p2);
        const bc = orient(b2, c2, p2);
        const ca = orient(c2, a2, p2);
        if ((ab >= -epsilon and bc >= -epsilon and ca >= -epsilon) or
            (ab <= epsilon and bc <= epsilon and ca <= epsilon)) covered = true;
    }
    try std.testing.expectEqual(expected, covered);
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

fn testWinding(mesh: Mesh, point: Point3) f64 {
    var angle: f64 = 0;
    var t: usize = 0;
    while (t < mesh.tris.len) : (t += 3) {
        const a = vec.sub(meshPoint(mesh, mesh.tris[t]), point);
        const b = vec.sub(meshPoint(mesh, mesh.tris[t + 1]), point);
        const c = vec.sub(meshPoint(mesh, mesh.tris[t + 2]), point);
        const numerator = vec.dot(a, vec.cross(b, c));
        const denominator = vec.length(a) * vec.length(b) * vec.length(c) + vec.dot(a, b) * vec.length(c) + vec.dot(b, c) * vec.length(a) + vec.dot(c, a) * vec.length(b);
        angle += 2 * std.math.atan2(numerator, denominator);
    }
    return angle / (4 * std.math.pi);
}

// Independent cell oracle for the axis-aligned strip repro. First prove every
// triangle lies on a known cell-boundary plane. Winding at each cell interior
// then determines the entire represented solid, including its exterior area;
// artificial internal cap faces cancel instead of inflating surface area.
fn testStripExteriorArea(mesh: Mesh) !f64 {
    const axes = [_][]const f64{ &.{ -5, -2, -0x1p-14, 0, 2, 5 }, &.{ -2, 2 }, &.{ 0, 1, 3, 4, 6 } };
    const counts = [_]usize{ 5, 1, 4 };
    const strides = [_]usize{ 4, 4, 1 };
    var t: usize = 0;
    while (t < mesh.tris.len) : (t += 3) {
        var on_grid = false;
        for (axes, 0..) |planes, axis| for (planes) |plane| {
            if (meshPoint(mesh, mesh.tris[t])[axis] == plane and
                meshPoint(mesh, mesh.tris[t + 1])[axis] == plane and
                meshPoint(mesh, mesh.tris[t + 2])[axis] == plane) on_grid = true;
        };
        try std.testing.expect(on_grid);
    }
    var inside: [20]bool = undefined;
    for (&inside, 0..) |*occupied, i| {
        const cell = [_]usize{ i / 4, 0, i % 4 };
        var center: Point3 = undefined;
        for (axes, cell, 0..) |planes, c, axis| center[axis] = (planes[c] + planes[c + 1]) / 2;
        const winding = testWinding(mesh, center);
        const expected = !(cell[0] == 1 and cell[2] == 1) and !(cell[0] == 3 and cell[2] == 3);
        try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(@intFromBool(expected))), winding, 1e-8);
        occupied.* = @abs(winding) > 0.5;
    }
    var area: f64 = 0;
    for (inside, 0..) |occupied, i| {
        if (!occupied) continue;
        const cell = [_]usize{ i / 4, 0, i % 4 };
        var widths: Point3 = undefined;
        for (axes, cell, 0..) |planes, c, axis| widths[axis] = planes[c + 1] - planes[c];
        for (0..3) |axis| {
            const face = widths[(axis + 1) % 3] * widths[(axis + 2) % 3];
            if (cell[axis] == 0 or !inside[i - strides[axis]]) area += face;
            if (cell[axis] + 1 == counts[axis] or !inside[i + strides[axis]]) area += face;
        }
    }
    return area;
}

fn thinPartitionCuts(a: std.mem.Allocator, host: Mesh, batch_mode: bool) !Mesh {
    var batch = try OpeningSubtractor.init(a, a, host);
    defer batch.deinit();
    batch.batch = batch_mode;
    batch.rectilinear = batch_mode;
    try batch.subtract(&.{ .{ 0, -4, 4 }, .{ 2, -4, 4 }, .{ 2, 4, 4 }, .{ 0, 4, 4 } }, .{ 0, 0, 1 }, 2);
    try batch.subtract(&.{ .{ -2, -4, 1 }, .{ -0x1p-14, -4, 1 }, .{ -0x1p-14, 4, 1 }, .{ -2, 4, 1 } }, .{ 0, 0, 1 }, 2);
    if (batch_mode) for (0..31) |_| {
        try batch.subtract(&.{ .{ 100, -4, 1 }, .{ 102, -4, 1 }, .{ 102, 4, 1 }, .{ 100, 4, 1 } }, .{ 0, 0, 1 }, 2);
    };
    return batch.finish();
}

test "batch threshold preserves a 61 micrometre material strip at partition faces" {
    const a = std.testing.allocator;
    var host = try tessellateExtrude(a, a, &.{ .{ -5, -2, 0 }, .{ 5, -2, 0 }, .{ 5, 2, 0 }, .{ -5, 2, 0 } }, .{ 0, 0, 1 }, 6);
    defer host.deinit();
    var legacy = try thinPartitionCuts(a, host, false);
    defer legacy.deinit();
    var batched = try thinPartitionCuts(a, host, true);
    defer batched.deinit();
    try expectClosed(batched);
    try std.testing.expectApproxEqAbs(@as(f64, 208.00048828125), @abs(signedMeshVolume(batched)), 1e-9);
    try std.testing.expectApproxEqAbs(@abs(signedMeshVolume(legacy)), @abs(signedMeshVolume(batched)), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 279.999755859375), try testStripExteriorArea(legacy), 1e-8);
    try std.testing.expectApproxEqAbs(try testStripExteriorArea(legacy), try testStripExteriorArea(batched), 1e-8);
    try std.testing.expectEqualDeep(meshBounds(legacy), meshBounds(batched));
    try std.testing.expectEqualSlices(f32, legacy.verts, batched.verts);
    try std.testing.expectEqualSlices(f32, legacy.norms, batched.norms);
    try std.testing.expectEqualSlices(u32, legacy.tris, batched.tris);
    const strip: Point3 = .{ -0x1p-15, 0.123, 2.123 };
    try std.testing.expectApproxEqAbs(@as(f64, 1), testWinding(batched, strip), 1e-8);
    try std.testing.expectApproxEqAbs(testWinding(legacy, strip), testWinding(batched, strip), 1e-8);
    try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(a, struct {
        fn run(allocator: std.mem.Allocator, input: Mesh) !void {
            var result = try thinPartitionCuts(allocator, input, true);
            defer result.deinit();
        }
    }.run, .{host});
}

/// The producer's computed f64 polygon is the reference at this transition;
/// authored operand validity and depth are checked by the caller separately.
pub const CsgPrecision = struct {
    precision: f64,
    /// Additional uncertainty of the computed polygon's f64 endpoints from
    /// outside this kernel, already propagated through any conditioning that
    /// generated those endpoints. Input-vertex error alone is not sufficient.
    /// Kernel supplied-plane distance/interpolation error is added below.
    reference_error: Point3 = .{ 0, 0, 0 },
};

fn validateCsgPrecision(proof: *const CsgPrecision) error{InvalidPolygon}!void {
    if (!std.math.isFinite(proof.precision) or proof.precision <= 0) return error.InvalidPolygon;
    for (proof.reference_error) |e| if (!std.math.isFinite(e) or e < 0 or e > proof.precision) return error.InvalidPolygon;
}

fn csgPlaneNormal(raw: Vec3) error{InvalidPlane}!Vec3 {
    const normal = vec.normalize(raw) orelse return error.InvalidPlane;
    // clipSourceError uses a relative normalization margin. Keep every nonzero
    // supplied and normalized component in the normal binary64 range: a lost
    // or surviving subnormal component can have unbounded relative error.
    // normalize's positive finite squared-length guard bounds its reciprocal;
    // underflowed squares are negligible relative to that guarded length.
    // Inspect encodings so a nonzero raw subnormal never looks like zero here.
    for (raw, normal) |r, n| {
        const raw_bits: u64 = @bitCast(r);
        const normal_bits: u64 = @bitCast(n);
        if ((raw_bits & 0x7fff_ffff_ffff_ffff) == 0) continue;
        if ((raw_bits & 0x7ff0_0000_0000_0000) == 0 or (normal_bits & 0x7ff0_0000_0000_0000) == 0) return error.InvalidPlane;
    }
    return normal;
}

fn checkClipPolygon(builder: *const MeshBuilder, source: []const Point3, indices: []const u32, triangles: []const [3]u32, reference: [3]Point3, source_error: Point3, proof: *const CsgPrecision) !void {
    const checker = @import("source_face_check.zig");
    const I = @import("render_rounding.zig").Interval;
    if (source.len < 3 or source.len > 4 or source.len != indices.len) return error.InvalidPolygon;
    var points: [4]Point3 = undefined;
    var ids: [4]u64 = undefined;
    var possible: [4][3]I = undefined;
    var remap: [4]u32 = undefined;
    var count: usize = 0;
    for (source, indices, 0..) |p, id, i| {
        var found: ?usize = null;
        for (ids[0..count], 0..) |prior, j| if (prior == id) {
            found = j;
            break;
        };
        if (found) |j| {
            if (!std.mem.eql(f64, &p, &points[j])) return error.InvalidPolygon;
            remap[i] = @intCast(j);
            continue;
        }
        points[count] = p;
        ids[count] = id;
        remap[i] = @intCast(count);
        const out = builder.vertex(id);
        for (out, 0..) |coordinate, axis| possible[count][axis] = .{ .low = coordinate, .high = coordinate };
        count += 1;
    }
    // A clipped source triangle can meet the kept halfspace only at a point
    // or edge. Exact repeated source coordinates above prove this is already
    // lower-dimensional before output rounding, rather than a lost corner.
    if (count < 3) return;
    var tris: [2][3]u32 = undefined;
    var nt: usize = 0;
    for (triangles) |tri| {
        const mapped: [3]u32 = .{ remap[tri[0]], remap[tri[1]], remap[tri[2]] };
        if (mapped[0] == mapped[1] or mapped[1] == mapped[2] or mapped[0] == mapped[2]) continue;
        if (nt == tris.len) return error.InvalidPolygon;
        tris[nt] = mapped;
        nt += 1;
    }
    const rounding = @import("render_rounding.zig");
    var uncertainty: Point3 = undefined;
    for (source_error, proof.reference_error, 0..) |local, external, axis| {
        if (!std.math.isFinite(local) or local < 0 or !std.math.isFinite(external) or external < 0) return error.InvalidPolygon;
        uncertainty[axis] = if (local == 0 and external == 0) 0 else std.math.nextAfter(f64, local + external, std.math.inf(f64));
    }
    var source_intervals: [4][3]I = undefined;
    var reference_intervals: [3][3]I = undefined;
    for (points[0..count], 0..) |p, i| source_intervals[i] = csgSourceIntervals(p, uncertainty);
    for (reference, 0..) |p, i| reference_intervals[i] = csgSourceIntervals(p, uncertainty);
    var reference_components: [3]I = undefined;
    for (0..3) |axis| {
        var projected: [3][2]I = undefined;
        for (reference_intervals, 0..) |p, i| projected[i] = .{ p[(axis + 1) % 3], p[(axis + 2) % 3] };
        reference_components[axis] = rounding.projectedArea(projected) orelse return error.InvalidPolygon;
    }
    const ref_normal = vec.cross(vec.sub(reference[1], reference[0]), vec.sub(reference[2], reference[0]));
    var drop: usize = 0;
    for (1..3) |axis| if (@abs(ref_normal[axis]) > @abs(ref_normal[drop])) {
        drop = axis;
    };
    const x = (drop + 1) % 3;
    const y = (drop + 2) % 3;
    var ref_points: [3][2]I = undefined;
    for (reference, 0..) |p, i| ref_points[i] = .{ .{ .low = p[x], .high = p[x] }, .{ .low = p[y], .high = p[y] } };
    const reference_area = rounding.projectedArea(ref_points) orelse return error.InvalidPolygon;
    const positive = reference_area.low > 0;
    if (!positive and reference_area.high >= 0) return error.InvalidPolygon;
    const largest = @abs(ref_normal[drop]);
    if (!std.math.isFinite(largest) or largest == 0) return error.InvalidPolygon;
    const scaled = vec.scale(ref_normal, 1 / largest);
    const unit = vec.scale(scaled, 1 / vec.length(scaled));
    // A clipped triangle/quad belongs to its input triangle's plane. Source
    // nonplanarity may use only the arithmetic enclosure, never IFC precision.
    for (points[0..count]) |p| {
        var allowance: f64 = 0;
        var magnitude: f64 = 0;
        for (0..3) |axis| {
            allowance += uncertainty[axis] * @abs(unit[axis]);
            magnitude += (@abs(p[axis]) + @abs(reference[0][axis])) * @abs(unit[axis]);
        }
        allowance = std.math.nextAfter(f64, allowance + 64 * std.math.floatEps(f64) * magnitude, std.math.inf(f64));
        const residual = @abs(vec.dot(vec.sub(p, reference[0]), unit));
        if (!std.math.isFinite(residual) or residual > allowance) return error.InvalidPolygon;
    }
    for (tris[0..nt]) |tri| {
        var src: [3][2]I = undefined;
        for (tri, 0..) |id, i| src[i] = .{ source_intervals[id][x], source_intervals[id][y] };
        var source_dot: I = .{ .low = 0, .high = 0 };
        var output_dot: I = .{ .low = 0, .high = 0 };
        for (0..3) |axis| {
            const a = (axis + 1) % 3;
            const b = (axis + 2) % 3;
            var sp: [3][2]I = undefined;
            var op: [3][2]I = undefined;
            for (0..3) |i| {
                const si = source_intervals[tri[i]];
                sp[i] = .{ si[a], si[b] };
                op[i] = .{ possible[tri[i]][a], possible[tri[i]][b] };
            }
            const ref_component = reference_components[axis];
            const src_component = rounding.projectedArea(sp) orelse return error.InvalidPolygon;
            const out_component = rounding.projectedArea(op) orelse return error.InvalidPolygon;
            const sd = rounding.multiply(ref_component, src_component);
            const od = rounding.multiply(ref_component, out_component);
            source_dot = rounding.subtract(source_dot, .{ .low = -sd.high, .high = -sd.low });
            output_dot = rounding.subtract(output_dot, .{ .low = -od.high, .high = -od.low });
        }
        if (!std.math.isFinite(source_dot.low) or !std.math.isFinite(source_dot.high) or source_dot.low <= 0 or
            !std.math.isFinite(output_dot.low) or !std.math.isFinite(output_dot.high) or output_dot.low <= 0) return error.InvalidPolygon;
        const orientation = rounding.projectedArea(src) orelse return error.InvalidPolygon;
        if (if (positive) orientation.low <= 0 else orientation.high >= 0) return error.InvalidPolygon;
    }
    var unchanged = count == 3 and nt == 1;
    for (points[0..count], possible[0..count]) |p, q| for (0..3) |axis| if (p[axis] != q[axis].low or uncertainty[axis] != 0) {
        unchanged = false;
    };
    if (unchanged) return;
    // At most four boundary points, no holes: fixed workspace bounds every
    // checker allocation and avoids retaining scratch per clipped triangle.
    var storage: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    if (!try checker.verify(fixed.allocator(), .{ .source_ids = ids[0..count], .source = points[0..count], .source_error = uncertainty, .possible = possible[0..count], .outer_len = count, .hole_lens = &.{}, .triangles = tris[0..nt], .precision = proof.precision })) {
        return error.InvalidPolygon;
    }
}

// Forward error for supplied-plane distance and edge interpolation, under
// csgPlaneNormal's relative-error domain and exact f32 input endpoints. The
// divisor straddles zero, so its absolute magnitude is a sum; uncertain or
// overflowed bounds conservatively decline. Snapping is a separate operation.
fn clipSourceError(mesh: Mesh, dist: []const f64, a: u32, b: u32, origin: Point3, normal: Vec3) !Point3 {
    if (dist[a] == 0 or dist[b] == 0) return .{ 0, 0, 0 };
    const pa = meshPoint(mesh, a);
    const pb = meshPoint(mesh, b);
    const eps = std.math.floatEps(f64);
    var ma: f64 = 0;
    var mb: f64 = 0;
    for (0..3) |axis| {
        ma += (@abs(pa[axis]) + @abs(origin[axis])) * @abs(normal[axis]);
        mb += (@abs(pb[axis]) + @abs(origin[axis])) * @abs(normal[axis]);
    }
    const ea = 64 * eps * ma;
    const eb = 64 * eps * mb;
    if (!std.math.isFinite(ea) or !std.math.isFinite(eb) or ea >= @abs(dist[a]) or eb >= @abs(dist[b])) return error.InvalidPolygon;
    const den = dist[a] - dist[b];
    const t = dist[a] / den;
    const de = ea + eb + 4 * eps * @abs(den);
    const minimum = @abs(den) - de;
    if (!std.math.isFinite(minimum) or minimum <= 0) return error.InvalidPolygon;
    const te = 4 * (ea + @abs(t) * de + 4 * eps * @abs(dist[a])) / minimum;
    var out: Point3 = undefined;
    for (0..3) |axis| {
        const edge = pb[axis] - pa[axis];
        const bound = 4 * (@abs(edge) * te + @abs(t) * 4 * eps * (@abs(pa[axis]) + @abs(pb[axis])) + 8 * eps * (@abs(pa[axis]) + @abs(edge * t)));
        if (!std.math.isFinite(bound)) return error.InvalidPolygon;
        out[axis] = std.math.nextAfter(f64, bound, std.math.inf(f64));
    }
    return out;
}

fn clipSourceCrossing(mesh: Mesh, dist: []const f64, a: u32, b: u32) Point3 {
    if (dist[a] == 0) return meshPoint(mesh, a);
    if (dist[b] == 0) return meshPoint(mesh, b);
    const da = dist[a];
    const db = dist[b];
    const t = da / (da - db);
    const pa = meshPoint(mesh, a);
    const pb = meshPoint(mesh, b);
    return .{ pa[0] + (pb[0] - pa[0]) * t, pa[1] + (pb[1] - pa[1]) * t, pa[2] + (pb[2] - pa[2]) * t };
}

fn addProvedClipTriangle(comptime checked: bool, builder: *MeshBuilder, a: u32, b: u32, c: u32) !void {
    if (a == b or b == c or c == a) return;
    const cross = vec.cross(vec.sub(builder.vertex(b), builder.vertex(a)), vec.sub(builder.vertex(c), builder.vertex(a)));
    const squared = vec.dot(cross, cross);
    if (checked and (!std.math.isFinite(squared) or squared <= 0)) return error.InvalidPolygon;
    if (squared <= epsilon * epsilon) {
        if (!checked) return error.InvalidPolygon;
        // The complete source polygon was checked before reaching this call.
        // Do not pass through addTriangle's absolute-area discard again.
        try builder.tris.appendSlice(builder.allocator, &.{ a, b, c });
        return;
    }
    try builder.addTriangle(a, b, c);
}

fn csgSourceIntervals(point: Point3, uncertainty: Point3) [3]@import("render_rounding.zig").Interval {
    const rounding = @import("render_rounding.zig");
    var out: [3]rounding.Interval = undefined;
    for (point, uncertainty, 0..) |p, e, axis| out[axis] = if (e == 0) .{ .low = p, .high = p } else .{ .low = rounding.subtract(.{ .low = p, .high = p }, .{ .low = e, .high = e }).low, .high = rounding.subtract(.{ .low = p, .high = p }, .{ .low = -e, .high = -e }).high };
    return out;
}

// Transfer closed clipping fragments without merging them between openings.
fn finishPrismPieces(allocator: std.mem.Allocator, scratch: std.mem.Allocator, pieces: *std.ArrayListUnmanaged(Mesh), out: ?*std.ArrayListUnmanaged(Mesh)) !Mesh {
    if (out) |dest| {
        try dest.appendSlice(allocator, pieces.items);
        pieces.deinit(scratch);
        return Mesh.empty(allocator);
    }
    return mergePieces(allocator, scratch, pieces);
}

/// Transactional host CSG. Retain closed fragments and their bounds across cuts:
/// infinite cutter planes must not repeatedly split material outside the prism.
/// The input is borrowed; finish returns an owned mesh. Errors leave this object
/// usable and never consume a caller's mesh. No sorting or welding is performed.
pub const OpeningSubtractor = struct {
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    cut_scratch: @import("../reusable_scratch_allocator.zig").ReusableScratchAllocator,
    fragments: std.ArrayListUnmanaged(Mesh) = .empty,
    bounds: std.ArrayListUnmanaged(PrismBounds) = .empty,
    work_left: usize = max_opening_work,
    legacy_work_left: usize = max_legacy_work,
    original: Mesh,
    history: std.ArrayListUnmanaged(RecordedCut) = .empty,
    history_points: usize = 0,
    incomplete: bool = false,
    committed_any: bool = false,
    initial_work: usize = 0,
    validated_cutter: bool = false,
    whole_clipping: bool = false,
    batch: bool = true,
    rectilinear: bool = false,

    // Metadata uses the freeing mesh allocator: product scratch may be a bump
    // allocator, so rebuilding O(fragment-count) headers there on every cut
    // would retain quadratic scratch memory until the product completes.
    // Covers bounds probes, input validation, and triangle/plane work across
    // the entire host, including concave decomposition. Fits wasm32 usize.
    pub const max_opening_work = 10_000_000;
    // A whole-solid cut visits substantially more geometry than a local cut.
    // Keep a separate, still finite allowance, including failed legacy attempts.
    pub const max_legacy_work = 100_000_000;
    const max_history_points = 64 * 1024;
    const max_history_cuts = 16 * 1024;
    const RecordedCut = struct { loop: []Point3, direction: Vec3, depth: f64 };

    pub fn init(allocator: std.mem.Allocator, scratch: std.mem.Allocator, mesh: Mesh) !OpeningSubtractor {
        var self: OpeningSubtractor = .{
            .allocator = allocator,
            .scratch = scratch,
            .original = mesh,
            .initial_work = @as(usize, mesh.nv) +| @as(usize, mesh.nt),
            .cut_scratch = .init(allocator, 16 * 1024 * 1024, 64 * 1024),
        };
        errdefer self.deinit();
        try mesh.validateForExport();
        try self.bounds.append(allocator, meshBounds(mesh));
        var copy = try mesh.clone(allocator);
        errdefer copy.deinit();
        try self.fragments.append(allocator, copy);
        return self;
    }

    pub fn deinit(self: *OpeningSubtractor) void {
        for (self.fragments.items) |*m| m.deinit();
        self.fragments.deinit(self.allocator);
        self.bounds.deinit(self.allocator);
        self.cut_scratch.deinit();
        self.clearHistory();
        self.history.deinit(self.allocator);
    }

    fn clearHistory(self: *OpeningSubtractor) void {
        for (self.history.items) |cut| self.allocator.free(cut.loop);
        self.history.clearRetainingCapacity();
        self.history_points = 0;
    }

    fn recordCut(self: *OpeningSubtractor, loop: []const Point3, direction: Vec3, depth: f64) !void {
        if (self.history.items.len == max_history_cuts or loop.len > max_history_points - self.history_points)
            return error.OpeningWorkLimit;
        const owned = try self.allocator.dupe(Point3, loop);
        errdefer self.allocator.free(owned);
        try self.history.append(self.allocator, .{ .loop = owned, .direction = direction, .depth = depth });
        self.history_points += loop.len;
    }

    fn spendLegacy(self: *OpeningSubtractor, amount: usize) !void {
        if (amount > self.legacy_work_left) return error.OpeningWorkLimit;
        self.legacy_work_left -= amount;
    }

    fn spend(self: *OpeningSubtractor, amount: usize) !void {
        if (amount > self.work_left) return error.OpeningWorkLimit;
        self.work_left -= amount;
    }

    pub fn subtract(self: *OpeningSubtractor, loop: []const Point3, direction: Vec3, depth: f64) !void {
        errdefer self.incomplete = true;
        self.cut_scratch.last_failure_was_limit = false;
        self.validated_cutter = false;
        if (self.batch and self.whole_clipping) return self.subtractWhole(loop, direction, depth);
        if (self.batch) try self.recordCut(loop, direction, depth);
        self.subtractImpl(loop, direction, depth) catch |err| {
            if (err == error.OutOfMemory and self.cut_scratch.last_failure_was_limit)
                return error.OpeningWorkLimit;
            if (self.batch and self.validated_cutter and (err == error.FragmentCoincidence or err == error.InvalidPolygon or err == error.WholePrismRequired))
                return self.replayWhole();
            return err;
        };
        self.committed_any = true;
    }

    fn subtractImpl(self: *OpeningSubtractor, loop: []const Point3, direction: Vec3, depth: f64) !void {
        // Batch temporaries die at the cut boundary. A bump allocator supplied
        // by the product walker must not retain all intermediate clip work.
        const scratch = if (self.batch) self.cut_scratch.allocator() else self.scratch;
        defer if (self.batch) self.cut_scratch.reset();
        // Keep the exact legacy vertex/triangle order for small hosts. The
        // batching threshold is chosen by the caller from the opening count.
        if (!self.batch) {
            if (self.fragments.items.len == 0) return;
            const cut = subtractPrism(self.allocator, scratch, self.fragments.items[0], loop, direction, depth) catch |err| {
                if (err == error.EmptyMesh) {
                    self.fragments.items[0].deinit();
                    self.fragments.clearRetainingCapacity();
                    self.bounds.clearRetainingCapacity();
                    return;
                }
                return err;
            };
            const bounds = meshBounds(cut);
            self.fragments.items[0].deinit();
            self.fragments.items[0] = cut;
            self.bounds.items[0] = bounds;
            return;
        }
        try self.spend(self.initial_work);
        self.initial_work = 0;
        try self.spend(loop.len +| 1);
        // Validate and decompose once, including disjoint concave cutters.
        // Every simple prism has conservative swept bounds, independent of
        // convexity. Only intersecting fragments enter clipping/decomposition.
        const prism = try PreparedPrism.init(scratch, loop, direction, depth);
        defer prism.deinit(scratch);
        self.validated_cutter = true;
        const cutter_bounds = prism.bounds;
        var active_axes: usize = 0;
        for (prism.sweep) |component| if (component != 0) {
            active_axes += 1;
        };
        // Oblique sweeps cannot use the exact box proof. Keep their original
        // whole-solid clipping/cap context instead of accumulating local caps.
        if (active_axes > 1) {
            var intersects = false;
            for (self.bounds.items) |bounds| {
                try self.spend(1);
                intersects = intersects or !boundsDisjoint(bounds, cutter_bounds);
            }
            if (!intersects) return;
            return error.WholePrismRequired;
        }
        const box_cutter = if (self.rectilinear and prism.triangles == null) exactBoxCutter(prism.loop, direction, depth) else null;
        var next: std.ArrayListUnmanaged(Mesh) = .empty;
        defer next.deinit(self.allocator);
        // New pieces are owned here until commit; unchanged fragments remain
        // borrowed from self. Keep these separate for allocation-failure cleanup.
        var created: std.ArrayListUnmanaged(Mesh) = .empty;
        defer created.deinit(self.allocator);
        errdefer for (created.items) |*m| m.deinit();
        const touched = try self.allocator.alloc(bool, self.fragments.items.len);
        defer self.allocator.free(touched);
        @memset(touched, false);
        var next_bounds: std.ArrayListUnmanaged(PrismBounds) = .empty;
        defer next_bounds.deinit(self.allocator);
        for (self.fragments.items, self.bounds.items, 0..) |m, bounds, i| {
            try self.spend(1);
            if (boundsDisjoint(bounds, cutter_bounds)) {
                try next.append(self.allocator, m);
                try next_bounds.append(self.allocator, bounds);
                continue;
            }
            // Charge validation and bound construction as well as clips.
            try self.spend(@as(usize, m.nv) +| @as(usize, m.nt));
            const start = created.items.len;
            if (box_cutter) |cutter| {
                if (certifiedBox(m, bounds) and stableBoxCut(bounds, cutter)) {
                    try appendBoxDifference(self.allocator, scratch, bounds, cutter, &created);
                    touched[i] = true;
                    for (created.items[start..]) |piece| {
                        try self.spend(piece.nv);
                        try next.append(self.allocator, piece);
                        try next_bounds.append(self.allocator, meshBounds(piece));
                    }
                    continue;
                }
            }
            _ = subtractPreparedPrismImpl(false, self.allocator, scratch, m, prism, direction, depth, null, .{ false, false }, &self.work_left, &created) catch |err| {
                // Only the explicit shared-work exhaustion is product-local.
                // Mesh byte/count and allocator failures retain their meaning.
                if (err == error.MeshTooLarge and self.work_left == 0) return error.OpeningWorkLimit;
                // Concave decomposition may consume this fragment completely.
                // Other host fragments still have to be processed.
                if (err == error.EmptyMesh) {
                    touched[i] = true;
                    continue;
                }
                return err;
            };
            touched[i] = true;
            for (created.items[start..]) |piece| {
                try self.spend(piece.nv);
                try next.append(self.allocator, piece);
                try next_bounds.append(self.allocator, meshBounds(piece));
            }
        }
        for (self.fragments.items, touched) |*m, changed| if (changed) m.deinit();
        self.fragments.deinit(self.allocator);
        self.bounds.deinit(self.allocator);
        self.fragments = next;
        next = .empty;
        self.bounds = next_bounds;
        next_bounds = .empty;
        created.clearRetainingCapacity();
    }

    // A retry from merged fast-path fragments can inherit different internal
    // caps. Rebuild from the original input once, in original opening order,
    // including failed attempts, then stay on the legacy path. This also lets
    // the final incomplete flag reflect the legacy outcomes rather than failed
    // speculative local cuts. The current committed mesh survives replay errors.
    fn replayWhole(self: *OpeningSubtractor) !void {
        try self.spendLegacy(@as(usize, self.original.nv) +| @as(usize, self.original.nt));
        var rebuilt = try self.original.clone(self.allocator);
        errdefer rebuilt.deinit();
        var incomplete = false;
        var committed_any = false;
        for (self.history.items) |cut| {
            const next = self.legacyCut(rebuilt, cut.loop, cut.direction, cut.depth) catch |err| switch (err) {
                error.OpeningWorkLimit, error.OutOfMemory, error.MeshTooLarge => return err,
                else => {
                    incomplete = true;
                    continue;
                },
            };
            rebuilt.deinit();
            rebuilt = next;
            committed_any = true;
            if (rebuilt.nt == 0) break;
        }
        const bounds = meshBounds(rebuilt);
        for (self.fragments.items) |*m| m.deinit();
        if (rebuilt.nt == 0) {
            self.fragments.clearRetainingCapacity();
            self.bounds.clearRetainingCapacity();
        } else {
            self.fragments.items.len = 1;
            self.fragments.items[0] = rebuilt;
            self.bounds.items.len = 1;
            self.bounds.items[0] = bounds;
        }
        self.incomplete = incomplete;
        self.committed_any = committed_any;
        self.whole_clipping = true;
        self.clearHistory();
    }

    fn legacyCut(self: *OpeningSubtractor, source: Mesh, loop: []const Point3, direction: Vec3, depth: f64) !Mesh {
        const scratch = self.cut_scratch.allocator();
        defer self.cut_scratch.reset();
        self.cut_scratch.last_failure_was_limit = false;
        try self.spendLegacy((@as(usize, source.nv) +| @as(usize, source.nt)) +| loop.len);
        return subtractPrismImpl(false, self.allocator, scratch, source, loop, direction, depth, null, .{ false, false }, &self.legacy_work_left, null) catch |err| {
            if ((err == error.MeshTooLarge and self.legacy_work_left == 0) or
                (err == error.OutOfMemory and self.cut_scratch.last_failure_was_limit)) return error.OpeningWorkLimit;
            if (err == error.EmptyMesh) return Mesh.empty(self.allocator);
            return err;
        };
    }

    fn subtractWhole(self: *OpeningSubtractor, loop: []const Point3, direction: Vec3, depth: f64) !void {
        if (self.fragments.items.len == 0) return;
        try self.spendLegacy(loop.len +| 1);
        const disjoint = blk: {
            const scratch = self.cut_scratch.allocator();
            defer self.cut_scratch.reset();
            self.cut_scratch.last_failure_was_limit = false;
            const prism = PreparedPrism.init(scratch, loop, direction, depth) catch |err| {
                if (err == error.OutOfMemory and self.cut_scratch.last_failure_was_limit) return error.OpeningWorkLimit;
                return err;
            };
            defer prism.deinit(scratch);
            break :blk boundsDisjoint(self.bounds.items[0], prism.bounds);
        };
        if (disjoint) {
            self.committed_any = true;
            return;
        }
        const cut = try self.legacyCut(self.fragments.items[0], loop, direction, depth);
        self.committed_any = true;
        const bounds = meshBounds(cut);
        self.fragments.items[0].deinit();
        if (cut.nt == 0) {
            self.fragments.clearRetainingCapacity();
            self.bounds.clearRetainingCapacity();
        } else {
            self.fragments.items[0] = cut;
            self.bounds.items[0] = bounds;
        }
    }

    pub fn finish(self: *OpeningSubtractor) !Mesh {
        if (self.fragments.items.len == 0) return Mesh.empty(self.allocator);
        const result = try mergePieces(self.allocator, self.allocator, &self.fragments);
        self.fragments = .empty;
        return result;
    }
};

fn meshBounds(mesh: Mesh) PrismBounds {
    var bounds: PrismBounds = @splat(.{ .low = std.math.inf(f64), .high = -std.math.inf(f64) });
    for (0..mesh.nv) |i| for (0..3) |axis| {
        const x: f64 = mesh.verts[i * 3 + axis];
        bounds[axis].low = minF64(bounds[axis].low, x);
        bounds[axis].high = maxF64(bounds[axis].high, x);
    };
    return bounds;
}

fn boundsDisjoint(a: PrismBounds, b: ?PrismBounds) bool {
    const cutter = b orelse return false;
    for (0..3) |axis| {
        // Keep touching and near-coincident fragments on the existing clip path.
        if (a[axis].high < cutter[axis].low - coincidence_epsilon or
            cutter[axis].high < a[axis].low - coincidence_epsilon) return true;
    }
    return false;
}

/// Work in the common span of two parallel wall faces. Extending its four
/// end corners back to the source corners preserves mitres without shearing
/// the opening jambs. A failed orientation check declines the entire cut.
const WallFrame = struct {
    axes: [3]Vec3,
    corners: [4]Point3,
    depth: f64,

    fn project(self: WallFrame, v: Vec3) Vec3 {
        var p: Vec3 = undefined;
        for (self.axes, 0..) |axis, i| {
            const value = vec.dot(v, axis);
            p[i] = if (@abs(value) <= epsilon) 0 else value;
        }
        return p;
    }

    fn rotate(self: WallFrame, v: Vec3) Vec3 {
        var out: Vec3 = @splat(0);
        for (self.axes, v) |axis, k| out = vec.add(out, vec.scale(axis, k));
        return out;
    }

    fn restore(self: WallFrame, allocator: std.mem.Allocator, mesh: Mesh, bounds: PrismBounds) !Mesh {
        var builder: MeshBuilder = .{ .allocator = allocator };
        errdefer builder.deinit();
        for (0..mesh.nv) |i| {
            const p = meshPoint(mesh, @intCast(i));
            var point = vec.add(self.corners[0], self.rotate(p));
            if (p[0] == bounds[0].low or p[0] == bounds[0].high) {
                const front: usize = if (p[0] == bounds[0].low) 0 else 1;
                const corner = if (p[1] == 0) front else 3 - front;
                point = vec.add(self.corners[corner], vec.scale(self.axes[2], if (p[2] == 0) 0 else self.depth));
            }
            _ = try builder.addVertex(point);
        }
        var i: usize = 0;
        while (i < mesh.tris.len) : (i += 3) {
            const t = mesh.tris[i..][0..3];
            const a = meshPoint(mesh, t[0]);
            const normal = vec.cross(vec.sub(meshPoint(mesh, t[1]), a), vec.sub(meshPoint(mesh, t[2]), a));
            try builder.addTriangleChecked(t[0], t[1], t[2], self.rotate(normal));
        }
        return builder.finish();
    }
};

/// A rectangular host with disjoint through-openings can be swept once
/// along the cutter axis. Avoid clipping already triangulated faces again.
pub const ThroughBoxes = struct {
    host: PrismBounds,
    frame: ?WallFrame = null,
    axis: ?usize = null,
    count: usize = 0,
    rings: [16][4]Point3 = undefined,
    edges: [16]?usize = @splat(null),

    pub fn init(mesh: Mesh) ?ThroughBoxes {
        if (mesh.nv != 8 or mesh.nt != 12) return null;
        const bounds = meshBounds(mesh);
        if (!certifiedBox(mesh, bounds)) return null;
        return .{ .host = bounds };
    }

    fn rectangle(bounds: PrismBounds, axis: usize, plane: f64) [4]Point3 {
        var points: [4]Point3 = undefined;
        for (&points, 0..) |*p, i| {
            p[axis] = plane;
            const x = (axis + 1) % 3;
            const y = (axis + 2) % 3;
            p[x] = if (i == 1 or i == 2) bounds[x].high else bounds[x].low;
            p[y] = if (i >= 2) bounds[y].high else bounds[y].low;
        }
        return points;
    }

    pub fn oriented(ex: taxonomy.Extrude) ?ThroughBoxes {
        if (ex.base_loop.len != 4 or !(ex.depth > coincidence_epsilon)) return null;
        const z = vec.normalize(ex.dir) orelse return null;
        var best: ?ThroughBoxes = null;
        for (0..2) |start| {
            var corners: [4]Point3 = undefined;
            for (&corners, 0..) |*p, i| p.* = ex.base_loop[(start + i) % 4];
            const edge = vec.sub(corners[1], corners[0]);
            const x = vec.normalize(edge) orelse continue;
            const y = vec.normalize(vec.cross(z, x)) orelse continue;
            if (vec.dot(vec.sub(corners[3], corners[0]), y) < 0) std.mem.reverse(Point3, &corners);
            const frame = WallFrame{ .axes = .{ x, y, z }, .corners = corners, .depth = ex.depth };
            const a = frame.project(vec.sub(corners[1], corners[0]));
            const b = frame.project(vec.sub(corners[2], corners[0]));
            const c = frame.project(vec.sub(corners[3], corners[0]));
            if (a[2] != 0 or b[2] != 0 or c[2] != 0 or a[1] != 0 or @abs(b[1] - c[1]) > epsilon) continue;
            const lo = @max(0, c[0]);
            const hi = @min(a[0], b[0]);
            if (hi - lo <= coincidence_epsilon or c[1] <= coincidence_epsilon) continue;
            if (best) |prior| if (hi - lo <= prior.host[0].high - prior.host[0].low) continue;
            var bounds: PrismBounds = .{ .{ .low = lo, .high = hi }, .{ .low = 0, .high = c[1] }, .{ .low = 0, .high = ex.depth } };
            for (&bounds) |*r| {
                r.low = @as(f32, @floatCast(r.low));
                r.high = @as(f32, @floatCast(r.high));
            }
            best = .{ .host = bounds, .frame = frame };
        }
        return best;
    }

    pub fn add(self: *ThroughBoxes, ex: taxonomy.Extrude) bool {
        const frame = self.frame orelse return self.addLocal(ex);
        if (ex.base_loop.len != 4) return false;
        var points: [4]Point3 = undefined;
        for (&points, ex.base_loop) |*p, world| p.* = frame.project(vec.sub(world, frame.corners[0]));
        if (!self.addLocal(.{ .base_loop = &points, .dir = frame.project(ex.dir), .depth = ex.depth })) return false;
        // Only floor and lintel notches are independent of the mitred ends.
        const edge = self.edges[self.count - 1];
        return self.axis == 1 and (edge == null or edge == 1 or edge == 3);
    }

    fn addLocal(self: *ThroughBoxes, ex: taxonomy.Extrude) bool {
        if (self.count == self.rings.len or ex.base_loop.len != 4 or !(ex.depth > 0)) return false;
        const sweep = vec.scale(vec.normalize(ex.dir) orelse return false, ex.depth);
        const bounds = axisPrismBounds(ex.base_loop, sweep) orelse return false;
        var sweep_axis: usize = 0;
        for (sweep, 0..) |d, i| if (d != 0) {
            sweep_axis = i;
        };
        // Exporters introduce roundoff even along a straight edge. Require
        // exact alignment in storage AND a tiny source-space deviation.
        const u = (sweep_axis + 1) % 3;
        const v_axis = (sweep_axis + 2) % 3;
        for (ex.base_loop, 0..) |p, i| {
            const q = ex.base_loop[(i + 1) % 4];
            const r = ex.base_loop[(i + 2) % 4];
            const vertical = samePlane(p[u], q[u]);
            if (vertical == samePlane(p[v_axis], q[v_axis]) or vertical == samePlane(q[u], r[u])) return false;
        }
        // Accept only cuts spanning the entire stored thickness. Permit
        // coincidence at either end only on the same stored f32 plane.
        // A window may itself be extruded vertically through a horizontal
        // footprint. Find the penetrated axis independently of its sweep.
        const axis = for (self.host, bounds, 0..) |host, cut, k| {
            if (cut.low > host.low + coincidence_epsilon or cut.high < host.high - coincidence_epsilon) continue;
            if (@as(f32, @floatCast(cut.low)) <= host.low and @as(f32, @floatCast(cut.high)) >= host.high) break k;
        } else return false;
        if (self.axis != null and self.axis.? != axis) return false;
        const x = (axis + 1) % 3;
        const y = (axis + 2) % 3;
        const h = self.host[axis];
        var clipped = bounds;
        var edge: ?usize = null;
        for ([_]usize{ x, y }) |k| {
            const side = self.host[k];
            if (bounds[k].low <= side.low or samePlane(bounds[k].low, side.low)) {
                if (edge != null) return false;
                edge = if (k == x) 3 else 0;
                clipped[k].low = side.low;
            }
            if (bounds[k].high >= side.high or samePlane(bounds[k].high, side.high)) {
                if (edge != null) return false;
                edge = if (k == x) 1 else 2;
                clipped[k].high = side.high;
            }
        }
        var ring = rectangle(clipped, axis, h.low);
        for (&ring) |*p| {
            for ([_]usize{ x, y }) |k| {
                const v: f64 = @as(f32, @floatCast(p[k]));
                const gap = @min(p[k] - self.host[k].low, self.host[k].high - p[k]);
                if (gap == 0) continue;
                if (@abs(v - p[k]) > gap / 256 or v <= self.host[k].low + coincidence_epsilon or v >= self.host[k].high - coincidence_epsilon) return false;
                p[k] = v;
            }
        }
        if (ring[2][x] - ring[0][x] <= coincidence_epsilon or ring[2][y] - ring[0][y] <= coincidence_epsilon) return false;
        for (self.rings[0..self.count]) |other| {
            if (ring[0][x] <= other[2][x] + coincidence_epsilon and other[0][x] <= ring[2][x] + coincidence_epsilon and
                ring[0][y] <= other[2][y] + coincidence_epsilon and other[0][y] <= ring[2][y] + coincidence_epsilon) return false;
        }
        self.rings[self.count] = ring;
        self.edges[self.count] = edge;
        self.count += 1;
        self.axis = axis;
        return true;
    }

    fn samePlane(a: f64, b: f64) bool {
        return @abs(a - b) <= epsilon and @as(f32, @floatCast(a)) == @as(f32, @floatCast(b));
    }

    pub fn finish(self: *const ThroughBoxes, allocator: std.mem.Allocator, scratch: std.mem.Allocator) !Mesh {
        const axis = self.axis orelse return error.InvalidPolygon;
        const h = self.host[axis];
        const corners = rectangle(self.host, axis, h.low);
        var outer: [4 + 16 * 4]Point3 = undefined;
        var n: usize = 0;
        var holes: [16][]const Point3 = undefined;
        var nh: usize = 0;
        for (self.rings[0..self.count], 0..) |*ring, i| {
            if (self.edges[i] == null) {
                holes[nh] = ring;
                nh += 1;
            }
        }
        // Walk each edge in perimeter order. Splice notches clockwise into
        // the counterclockwise outline, independent of IFC relation order.
        var pending = self.edges;
        for (corners, 0..) |corner, e| {
            outer[n] = corner;
            n += 1;
            const k = (axis + 1 + e % 2) % 3;
            while (true) {
                var nearest: ?usize = null;
                var distance = std.math.inf(f64);
                for (pending[0..self.count], 0..) |side, i| {
                    if (side != e) continue;
                    const d = @abs(self.rings[i][e][k] - corner[k]);
                    if (d < distance) {
                        distance = d;
                        nearest = i;
                    }
                }
                const i = nearest orelse break;
                pending[i] = null;
                for (0..4) |j| {
                    outer[n] = self.rings[i][(e + 4 - j) % 4];
                    n += 1;
                }
            }
        }
        var dir: Vec3 = @splat(0);
        dir[axis] = 1;
        if (h.low + (h.high - h.low) != h.high) return error.InvalidPolygon;
        var mesh = if (nh == 0) try tessellateExtrudeRenderedCaps(allocator, scratch, outer[0..n], dir, h.high - h.low) else try tessellateExtrudeWithHoles(allocator, scratch, outer[0..n], holes[0..nh], dir, h.high - h.low);
        const frame = self.frame orelse return mesh;
        defer mesh.deinit();
        return frame.restore(allocator, mesh, self.host);
    }
};

test "oriented through boxes preserve reversed mitres and decline unsupported cuts" {
    const a = std.testing.allocator;
    var profile = [_]Point3{ .{ 0, 0, 0 }, .{ 1, 1, 0 }, .{ 9, 1, 0 }, .{ 10, 0, 0 } };
    const host = taxonomy.Extrude{ .base_loop = &profile, .dir = .{ 0, 0, 1 }, .depth = 3 };
    const boxes = ThroughBoxes.oriented(host).?;
    var valid = boxes;
    try std.testing.expect(valid.add(.{
        .base_loop = &.{ .{ 2, 0, 0 }, .{ 3, 0, 0 }, .{ 3, 1, 0 }, .{ 2, 1, 0 } },
        .dir = .{ 0, 0, 1 },
        .depth = 2,
    }));
    var cut = try valid.finish(a, a);
    defer cut.deinit();
    try std.testing.expectEqual(@as(u32, 28), cut.nt);
    var at_end = boxes;
    try std.testing.expect(!at_end.add(.{
        .base_loop = &.{ .{ 0, 0, 1 }, .{ 2, 0, 1 }, .{ 2, 1, 1 }, .{ 0, 1, 1 } },
        .dir = .{ 0, 0, 1 },
        .depth = 1,
    }));
    profile[2][1] = 1.25;
    try std.testing.expect(ThroughBoxes.oriented(host) == null);
}

test "through boxes reject recesses, overlap, skew and corner cuts" {
    const a = std.testing.allocator;
    var host = try tessellateExtrude(a, a, &.{
        .{ 0, 0, 0 }, .{ 10, 0, 0 }, .{ 10, 4, 0 }, .{ 0, 4, 0 },
    }, .{ 0, 0, 1 }, 1);
    defer host.deinit();
    var boxes = ThroughBoxes.init(host).?;
    var points = [_]Point3{ .{ 1, 1, 0 }, .{ 3, 1, 0 }, .{ 3, 3, 0 }, .{ 1, 3, 0 } };
    var cut = taxonomy.Extrude{ .base_loop = &points, .dir = .{ 0, 0, 1 }, .depth = 0.8 };
    try std.testing.expect(!boxes.add(cut));
    cut.depth = 1;
    try std.testing.expect(boxes.add(cut));
    try std.testing.expect(!boxes.add(cut));
    for (&points) |*p| p[0] += 4;
    points[0][0] += 0.01;
    try std.testing.expect(!boxes.add(cut));
    points[0][0] = 5;
    points[0][1] = 0;
    points[1][1] = 0;
    points[1][0] = 10;
    points[2][0] = 10;
    try std.testing.expect(!boxes.add(cut));
    try std.testing.expectEqual(@as(usize, 1), boxes.count);
}

// This shortcut accepts only an exact stored box, never an AABB approximation
// of arbitrary geometry. Directed edge cancellation, outward face winding,
// and two triangles on each face certify the complete box boundary.
fn certifiedBox(mesh: Mesh, bounds: PrismBounds) bool {
    if (mesh.nv != 8 or mesh.nt != 12 or mesh.verts.len != 24 or mesh.tris.len != 36) return false;
    var corners: [8]u3 = undefined;
    var seen: [8]bool = @splat(false);
    for (0..8) |i| {
        var corner: u3 = 0;
        for (0..3) |axis| {
            const x: f64 = mesh.verts[i * 3 + axis];
            if (bounds[axis].high - bounds[axis].low <= coincidence_epsilon) return false;
            if (x == bounds[axis].high) {
                corner |= @as(u3, 1) << @intCast(axis);
            } else if (x != bounds[axis].low) return false;
        }
        if (seen[corner]) return false;
        seen[corner] = true;
        corners[i] = corner;
    }
    var edges: [8][8]i8 = @splat(@splat(0));
    var faces: [6]u8 = @splat(0);
    var t: usize = 0;
    while (t < mesh.tris.len) : (t += 3) {
        const tri = mesh.tris[t..][0..3];
        for (tri) |id| if (id >= 8) return false;
        const a = corners[tri[0]];
        const b = corners[tri[1]];
        const c = corners[tri[2]];
        const normal = vec.cross(vec.sub(meshPoint(mesh, tri[1]), meshPoint(mesh, tri[0])), vec.sub(meshPoint(mesh, tri[2]), meshPoint(mesh, tri[0])));
        var face: ?usize = null;
        for (0..3) |axis| {
            const bit = @as(u3, 1) << @intCast(axis);
            if (a & bit == b & bit and a & bit == c & bit) {
                const high = a & bit != 0;
                if (!std.math.isFinite(normal[axis]) or (if (high) normal[axis] <= 0 else normal[axis] >= 0)) return false;
                face = axis * 2 + @intFromBool(high);
            }
        }
        faces[face orelse return false] += 1;
        for (0..3) |j| {
            const x = corners[tri[j]];
            const y = corners[tri[(j + 1) % 3]];
            if (x == y) return false;
            edges[x][y] += 1;
            edges[y][x] -= 1;
        }
    }
    for (faces) |count| if (count != 2) return false;
    for (edges) |row| for (row) |count| if (count != 0) return false;
    return true;
}

fn exactBoxCutter(loop: []const Point3, direction: Vec3, depth: f64) ?PrismBounds {
    if (loop.len != 4 or !std.math.isFinite(depth)) return null;
    const unit = vec.normalize(direction) orelse return null;
    const sweep = vec.scale(unit, depth);
    _ = axisPrismBounds(loop, sweep) orelse return null;
    var result: PrismBounds = @splat(.{ .low = std.math.inf(f64), .high = -std.math.inf(f64) });
    var fixed: usize = 0;
    for (sweep, 0..) |x, axis| if (x != 0) {
        fixed = axis;
    };
    for (loop) |p| for (0..3) |axis| {
        const end = p[axis] + sweep[axis];
        result[axis].low = minF64(result[axis].low, minF64(p[axis], end));
        result[axis].high = maxF64(result[axis].high, maxF64(p[axis], end));
    };
    for (result) |r| {
        if (!std.math.isFinite(r.low) or !std.math.isFinite(r.high) or r.high - r.low <= coincidence_epsilon) return null;
        // No new rounding policy: exact stored planes only. Nonrepresentable
        // cuts retain the existing edge-intersection and precision checks.
        if (@as(f64, @as(f32, @floatCast(r.low))) != r.low or @as(f64, @as(f32, @floatCast(r.high))) != r.high) return null;
    }
    var seen: [4]bool = @splat(false);
    for (loop) |p| {
        var corner: usize = 0;
        var bit: usize = 1;
        for (0..3) |axis| {
            if (axis == fixed) continue;
            if (p[axis] == result[axis].high) {
                corner |= bit;
            } else if (p[axis] != result[axis].low) return null;
            bit *= 2;
        }
        if (seen[corner]) return null;
        seen[corner] = true;
    }
    return result;
}

fn appendBoxDifference(allocator: std.mem.Allocator, scratch: std.mem.Allocator, host: PrismBounds, cutter: PrismBounds, out: *std.ArrayListUnmanaged(Mesh)) !void {
    var overlap: PrismBounds = undefined;
    for (0..3) |axis| {
        overlap[axis] = .{ .low = maxF64(host[axis].low, cutter[axis].low), .high = minF64(host[axis].high, cutter[axis].high) };
        if (overlap[axis].low >= overlap[axis].high) {
            return appendBox(allocator, scratch, host, out);
        }
    }
    // Six non-overlapping slabs partition host minus the intersection exactly.
    // The residual shrinks along each axis; no infinite-plane subdivisions
    // survive in remote fragments and each output remains a certified box.
    var residual = host;
    for (0..3) |axis| {
        if (residual[axis].low < overlap[axis].low) {
            var slab = residual;
            slab[axis].high = overlap[axis].low;
            try appendBox(allocator, scratch, slab, out);
        }
        if (residual[axis].high > overlap[axis].high) {
            var slab = residual;
            slab[axis].low = overlap[axis].high;
            try appendBox(allocator, scratch, slab, out);
        }
        residual[axis] = overlap[axis];
    }
}

fn appendBox(allocator: std.mem.Allocator, scratch: std.mem.Allocator, b: PrismBounds, out: *std.ArrayListUnmanaged(Mesh)) !void {
    var mesh = try tessellateExtrude(allocator, scratch, &.{
        .{ b[0].low, b[1].low, b[2].low },   .{ b[0].high, b[1].low, b[2].low },
        .{ b[0].high, b[1].high, b[2].low }, .{ b[0].low, b[1].high, b[2].low },
    }, .{ 0, 0, 1 }, b[2].high - b[2].low);
    errdefer mesh.deinit();
    try out.append(allocator, mesh);
}

// Near-coincident cuts retain the original clipping tolerance policy.
fn stableBoxCut(host: PrismBounds, cutter: PrismBounds) bool {
    for (0..3) |axis| {
        const lo = maxF64(host[axis].low, cutter[axis].low);
        const hi = minF64(host[axis].high, cutter[axis].high);
        // Rebuilding an extrusion must reproduce both stored endpoints even
        // for widely separated exponents and opposite signs.
        if (host[axis].low + (lo - host[axis].low) != lo or lo + (hi - lo) != hi or
            hi + (host[axis].high - hi) != host[axis].high) return false;
        for ([_]f64{ hi - lo, lo - host[axis].low, host[axis].high - hi }) |gap| {
            if (gap > 0 and gap <= coincidence_epsilon) return false;
        }
    }
    return true;
}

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
