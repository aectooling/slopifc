//! Geometry module. Exposes the taxonomy, mapping, and pure-Zig mesh backend,
//! plus the top-level product walkers serializers use to turn an IfcProduct
//! into a tessellated world-space mesh.

const std = @import("std");
const builtin = @import("builtin");
const fast_hash = @import("../fast_hash.zig");
const absolute = @import("faceted_error.zig");

const parser = @import("../parser/parser.zig");
const entity_mod = @import("../parser/entity_instance.zig");
const taxonomy_mod = @import("taxonomy.zig");
const vec = @import("vec.zig");
const render_rounding = @import("render_rounding.zig");
const mapping_mod = @import("mapping.zig");
const scope_mod = @import("scope.zig");
const void_graph_mod = @import("void_graph.zig");
const mesh_cache_mod = @import("mesh_cache.zig");
const structural_cache_mod = @import("structural_cache.zig");
const spatial_holes_mod = @import("spatial_holes.zig");
const preparation_context_mod = @import("preparation_context.zig");
const mesh_mod = @import("mesh.zig");
const pure_mesh_mod = @import("pure_mesh.zig");
const coplanar_recut = @import("coplanar_recut.zig");
const profile_curves_mod = @import("profile_curves.zig");
const step_fixture = @import("../testing/step_fixture.zig");

const taxonomy = taxonomy_mod;
const mapping = mapping_mod;
pub const scope = scope_mod;
const void_graph = void_graph_mod;
const pure_mesh = pure_mesh_mod;
pub const profile_curves = profile_curves_mod;
pub const PreparationContext = preparation_context_mod.PreparationContext;
pub const targetAllocator = preparation_context_mod.targetAllocator;

/// Arc-bearing extrusion metadata for the faceted-B-Rep STEP writer only.
/// `edges` is owned by the preparation context's allocator.
pub const AnalyticExtrude = struct {
    edges: []profile_curves_mod.ProfileEdge,
    dir: taxonomy_mod.Vec3,
    depth: f64,

    /// Product placement preserves arc radii, winding and extrusion depth.
    pub fn place(self: *AnalyticExtrude, placement: mapping_mod.Mat4) bool {
        if (!placement.isRigid()) return false;
        self.dir = placement.transformVec(self.dir);
        for (self.edges) |*edge| switch (edge.*) {
            .line => |*line| {
                line.a = placement.transformPoint(line.a);
                line.b = placement.transformPoint(line.b);
            },
            .arc => |*arc| {
                arc.a = placement.transformPoint(arc.a);
                arc.b = placement.transformPoint(arc.b);
                arc.center = placement.transformPoint(arc.center);
                arc.axis = placement.transformVec(arc.axis);
            },
        };
        return true;
    }
};

pub const ConvertGeomOptions = scope_mod.ConvertGeomOptions;

const IfcFile = parser.IfcFile;
const EntityInstance = entity_mod.EntityInstance;
pub const Mesh = mesh_mod.Mesh;
const errors = @import("errors.zig");
const swept_area_solid = @import("swept_area_solid.zig");
const Work = @import("work.zig").Work;
const Cancellation = @import("work.zig").Cancellation;
const isTriangulatedFaceSet = @import("../parser/entity_cursor.zig").isTriangulatedFaceSet;
pub const Error = errors.Error;
pub const diagnostics = @import("diagnostics.zig");
pub const curve_quality = @import("curve_quality.zig");
test {
    _ = @import("diagnostics_test.zig");
    _ = @import("coplanar_recut.zig");
    _ = @import("advanced_brep_test.zig");
    _ = @import("invalid_geometry_test.zig");
    _ = @import("profile_test.zig");
    _ = @import("scaled_map_test.zig");
    _ = @import("profile_sections.zig");
    _ = @import("sectioned_solid.zig");
    _ = @import("spatial_holes.zig");
    _ = @import("structural_cache.zig");
    _ = @import("swept_area_solid.zig");
    _ = @import("trimmed_surface.zig");
    _ = @import("nurbs.zig");
    _ = @import("void_match.zig");
    _ = @import("wall_check.zig");
    _ = @import("work.zig");
}

/// Build + tessellate the extrude node a product mapper returned. Null when the
/// sweep backend can't handle the loop (non-planar, degenerate, self-touching).
fn tessellateExtrude(
    mesh_alloc: std.mem.Allocator,
    alloc: std.mem.Allocator,
    node_opt: ?taxonomy_mod.Node,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    const n = node_opt orelse return null;
    if (n != .extrude) return null;
    defer alloc.free(n.extrude.base_loop);
    try checkExtrudeCoordinates(alloc, n.extrude.base_loop, n.extrude.dir, n.extrude.depth);
    return pure_mesh_mod.tessellateExtrude(
        mesh_alloc,
        alloc,
        n.extrude.base_loop,
        n.extrude.dir,
        n.extrude.depth,
    ) catch |err| fallback: {
        try errors.propagateExtrude(err);
        break :fallback null;
    };
}

/// Rebase an extrude node through `tf` (e.g. world -> host-local). Frees the
/// input `base_loop` on both success and failure and returns a new owned loop.
fn transformExtrude(alloc: std.mem.Allocator, ex: taxonomy_mod.Extrude, tf: mapping_mod.Mat4) !taxonomy_mod.Extrude {
    defer alloc.free(ex.base_loop);
    var world: std.ArrayListUnmanaged(taxonomy_mod.Point3) = .empty;
    errdefer world.deinit(alloc);
    for (ex.base_loop) |p| try world.append(alloc, tf.transformPoint(p));
    return .{
        .base_loop = try world.toOwnedSlice(alloc),
        .dir = tf.transformVec(ex.dir),
        .depth = tf.transformExtrusionDepth(ex.dir, ex.depth),
    };
}

fn roundedExtrudePoint(point: taxonomy_mod.Point3) taxonomy_mod.Point3 {
    var result: taxonomy_mod.Point3 = undefined;
    for (point, 0..) |value, axis| {
        const rounded: f32 = @floatCast(value);
        result[axis] = rounded;
    }
    return result;
}

/// Check the actual rounded edge when a global error bound is inconclusive.
fn roundedExtrudeEdgePreserved(a: taxonomy_mod.Point3, b: taxonomy_mod.Point3, sweep: taxonomy_mod.Vec3) bool {
    const edge = vec.sub(b, a);
    const length = vec.length(edge);
    if (!std.math.isFinite(length) or length == 0) return false;
    for ([_]taxonomy_mod.Vec3{ .{ 0, 0, 0 }, sweep }) |offset| {
        const ra = roundedExtrudePoint(vec.add(a, offset));
        const rb = roundedExtrudePoint(vec.add(b, offset));
        if (vec.length(vec.sub(vec.sub(rb, ra), edge)) > length / 256) return false;
    }
    return true;
}

/// Adjacent short edges alone cannot detect a flattened, narrow triangle.
fn roundedExtrudeCornerPreserved(a: taxonomy_mod.Point3, b: taxonomy_mod.Point3, c: taxonomy_mod.Point3, sweep: taxonomy_mod.Vec3, tolerance: f64) bool {
    const ab = vec.sub(b, a);
    const ac = vec.sub(c, a);
    const normal = vec.cross(ab, ac);
    const area = vec.length(normal);
    const longest = @max(vec.length(ab), @max(vec.length(ac), vec.length(vec.sub(c, b))));
    if (!std.math.isFinite(area) or !std.math.isFinite(longest)) return false;
    if (area == 0 or area > longest * tolerance) return true;
    // A subdivision of a straight edge can acquire a tiny cross product
    // from the source coordinates. Keep all the vertices, but treat this
    // as straight only if both stored caps are exactly straight and the
    // source point lies between its neighbours to f64 roundoff.
    const subdivision = area <= 16 * std.math.floatEps(f64) * longest * longest and vec.dot(ab, vec.sub(c, b)) > 0;
    for ([_]taxonomy_mod.Vec3{ .{ 0, 0, 0 }, sweep }) |offset| {
        const ra = roundedExtrudePoint(vec.add(a, offset));
        const rb = roundedExtrudePoint(vec.add(b, offset));
        const rc = roundedExtrudePoint(vec.add(c, offset));
        const rounded_normal = vec.cross(vec.sub(rb, ra), vec.sub(rc, ra));
        if (subdivision and rounded_normal[0] == 0 and rounded_normal[1] == 0 and rounded_normal[2] == 0 and
            vec.dot(vec.sub(rb, ra), vec.sub(rc, rb)) > 0) continue;
        if (vec.length(vec.sub(rounded_normal, normal)) > area / 256) return false;
    }
    return true;
}

test "straight extrude subdivisions tolerate source arithmetic noise without hiding a real turn" {
    const sweep = taxonomy_mod.Vec3{ 0, 0, 4.578 };
    const a = taxonomy_mod.Point3{ 0, -0.062, 0 };
    const c = taxonomy_mod.Point3{ 1.235, -0.062, 0 };
    try std.testing.expect(roundedExtrudeCornerPreserved(a, .{ 1.06, -0.062 + 4e-16, 0 }, c, sweep, 1e-5));
    try std.testing.expect(!roundedExtrudeCornerPreserved(a, .{ 1.06, -0.062 + 1e-10, 0 }, c, sweep, 1e-5));
    try std.testing.expect(!roundedExtrudeCornerPreserved(a, .{ 1.5, -0.062 + 4e-16, 0 }, c, sweep, 1e-5));
}

/// An IFC context can permit a small absolute change in a nearly straight
/// chord even when the relative change in its tiny turn is large. The vector
/// form also accounts for rounding out of the original profile plane.
fn roundedExtrudeCornerWithinPrecision(a: taxonomy_mod.Point3, b: taxonomy_mod.Point3, c: taxonomy_mod.Point3, sweep: taxonomy_mod.Vec3, precision: f64, generated: bool) bool {
    const chord = vec.sub(c, a);
    const length = vec.length(chord);
    if (!std.math.isFinite(length) or length == 0) return false;
    const height = vec.scale(vec.cross(vec.sub(b, a), chord), 1 / length);
    for ([_]taxonomy_mod.Vec3{ .{ 0, 0, 0 }, sweep }) |offset| {
        const ra = roundedExtrudePoint(vec.add(a, offset));
        const rb = roundedExtrudePoint(vec.add(b, offset));
        const rc = roundedExtrudePoint(vec.add(c, offset));
        const rounded_chord = vec.sub(rc, ra);
        const rounded_length = vec.length(rounded_chord);
        if (!std.math.isFinite(rounded_length) or rounded_length == 0) return false;
        const rounded_height = vec.scale(vec.cross(vec.sub(rb, ra), rounded_chord), 1 / rounded_length);
        const difference = vec.length(vec.sub(rounded_height, height));
        if (!std.math.isFinite(difference) or difference > precision) return false;
        // Coarse quality must never authorize a flattened or reversed turn.
        if (generated and difference >= vec.length(height)) return false;
    }
    return true;
}

/// Check a potentially close pair in both caps using its actual f32 points.
fn roundedExtrudeSeparationPreserved(a: taxonomy_mod.Point3, b: taxonomy_mod.Point3, c: taxonomy_mod.Point3, d: taxonomy_mod.Point3, sweep: taxonomy_mod.Vec3, normal: taxonomy_mod.Vec3) bool {
    const origin = a;
    const distance = sourceSegmentDistance(.{ 0, 0, 0 }, vec.sub(b, origin), vec.sub(c, origin), vec.sub(d, origin));
    if (!std.math.isFinite(distance) or distance <= 0) return false;
    const side = struct {
        fn at(p: taxonomy_mod.Point3, q: taxonomy_mod.Point3, r: taxonomy_mod.Point3, n: taxonomy_mod.Vec3) f64 {
            return vec.dot(vec.cross(vec.sub(q, p), vec.sub(r, p)), n);
        }
    }.at;
    const pointProjectsOnto = struct {
        fn check(p: taxonomy_mod.Point3, q: taxonomy_mod.Point3, r: taxonomy_mod.Point3) bool {
            const edge = vec.sub(q, p);
            const length_squared = vec.dot(edge, edge);
            if (!std.math.isFinite(length_squared) or length_squared == 0) return true;
            const projected = vec.dot(vec.sub(r, p), edge) / length_squared;
            return !std.math.isFinite(projected) or (projected >= 0 and projected <= 1);
        }
    }.check;
    const original_sides = [_]f64{ side(a, b, c, normal), side(a, b, d, normal), side(c, d, a, normal), side(c, d, b, normal) };
    for ([_]taxonomy_mod.Vec3{ .{ 0, 0, 0 }, sweep }) |offset| {
        const ra = roundedExtrudePoint(vec.add(a, offset));
        const rb = roundedExtrudePoint(vec.add(b, offset));
        const rc = roundedExtrudePoint(vec.add(c, offset));
        const rd = roundedExtrudePoint(vec.add(d, offset));
        const rounded = sourceSegmentDistance(.{ 0, 0, 0 }, vec.sub(rb, ra), vec.sub(rc, ra), vec.sub(rd, ra));
        if (!std.math.isFinite(rounded) or rounded <= 0 or @abs(rounded - distance) > distance / 256) return false;
        // Unsigned distances alone cannot detect two edges exchanging sides.
        const rounded_sides = [_]f64{ side(ra, rb, rc, normal), side(ra, rb, rd, normal), side(rc, rd, ra, normal), side(rc, rd, rb, normal) };
        const relevant = [_]bool{
            pointProjectsOnto(a, b, c) or pointProjectsOnto(ra, rb, rc),
            pointProjectsOnto(a, b, d) or pointProjectsOnto(ra, rb, rd),
            pointProjectsOnto(c, d, a) or pointProjectsOnto(rc, rd, ra),
            pointProjectsOnto(c, d, b) or pointProjectsOnto(rc, rd, rb),
        };
        for (original_sides, rounded_sides, 0..) |before, after, i| {
            if (!relevant[i]) continue;
            if (!std.math.isFinite(before) or !std.math.isFinite(after) or
                (before > 0 and after <= 0) or (before < 0 and after >= 0)) return false;
        }
    }
    return true;
}

// The coordinate and cache feature checks sort the same profile intervals.
const ProfileEdgeInterval = struct {
    index: usize,
    low: f64,
    high: f64,
    fn less(_: void, a: ProfileEdgeInterval, b: ProfileEdgeInterval) bool {
        return a.low < b.low;
    }
    inline fn sort(intervals: []ProfileEdgeInterval) void {
        @call(.never_inline, std.sort.pdq, .{ ProfileEdgeInterval, intervals, {}, less });
    }
};

const max_ring_pairs = 1_000_000;

// Count candidates before the distance tests. Long teeth can all overlap
// on the widest axis of a comb, yet separate easily on another projection.
fn fitsRingBudget(segments: []const ProfileEdgeInterval, tolerance: f64) bool {
    var remaining: usize = max_ring_pairs;
    if (@as(u64, segments.len) * (segments.len - 1) / 2 <= remaining) return true;
    for (segments, 0..) |segment, i| {
        var lo = i + 1;
        var hi = segments.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (segments[mid].low - segment.high > tolerance) hi = mid else lo = mid + 1;
        }
        const count = lo - (i + 1);
        if (count > remaining) return false;
        remaining -= count;
    }
    return true;
}

fn sourceRingResolvesRounding(alloc: std.mem.Allocator, points: []const taxonomy_mod.Point3, sweep: taxonomy_mod.Vec3, normal: taxonomy_mod.Vec3, tolerance: f64, precision: ?f64, used_precision: ?*bool, samples: ?*const curve_quality.Samples) error{ OutOfMemory, GeometryTooLarge }!bool {
    if (points.len < 3) return false;
    if (points.len > 100_000) return error.GeometryTooLarge;
    var low: [3]f64 = @splat(std.math.inf(f64));
    var high: [3]f64 = @splat(-std.math.inf(f64));
    for (points) |point| for (0..3) |axis| {
        low[axis] = @min(low[axis], point[axis]);
        high[axis] = @max(high[axis], point[axis]);
    };
    var axis: usize = 0;
    if (high[1] - low[1] > high[axis] - low[axis]) axis = 1;
    if (high[2] - low[2] > high[axis] - low[axis]) axis = 2;
    var small_segments: [max_certified_profile_points]ProfileEdgeInterval = undefined;
    const segments = if (points.len <= small_segments.len) small_segments[0..points.len] else try alloc.alloc(ProfileEdgeInterval, points.len);
    defer if (points.len > small_segments.len) alloc.free(segments);
    for (0..points.len) |i| {
        const p = points[i];
        const q = points[(i + 1) % points.len];
        if (vec.length(vec.sub(p, q)) <= tolerance and !roundedExtrudeEdgePreserved(p, q, sweep)) return false;
        const r = points[(i + 2) % points.len];
        if (!roundedExtrudeCornerPreserved(p, q, r, sweep, tolerance)) {
            // A generated turn gets shallower as sampling gets finer.
            // Bound its height error by the chord budget, leaving authored
            // corners, edge lengths and separation checks unchanged.
            const generated = if (samples) |record| record.contains((i + 1) % points.len) else false;
            if (generated and roundedExtrudeCornerWithinPrecision(p, q, r, sweep, samples.?.tolerance, true)) continue;
            const permitted = precision orelse return false;
            if (!roundedExtrudeCornerWithinPrecision(p, q, r, sweep, permitted, generated)) return false;
            if (used_precision) |used| used.* = true;
        }
    }
    for (0..3) |offset| {
        const projection = (axis + offset) % 3;
        if (offset != 0 and high[projection] - low[projection] <= tolerance) continue;
        for (segments, 0..) |*segment, i| {
            const p = points[i][projection];
            const q = points[(i + 1) % points.len][projection];
            segment.* = .{ .index = i, .low = @min(p, q), .high = @max(p, q) };
        }
        ProfileEdgeInterval.sort(segments);
        if (fitsRingBudget(segments, tolerance)) break;
    } else return checkRingBlocks(segments, points, axis, sweep, normal, tolerance);
    for (segments, 0..) |segment, i| {
        for (segments[i + 1 ..]) |other| {
            if (other.low - segment.high > tolerance) break;
            if (!ringPairPreserved(points, segment.index, other.index, sweep, normal, tolerance)) return false;
        }
    }
    return true;
}

// When every single-axis sweep is too dense, reject whole runs of
// neighbouring edges on any of the three axes. Charge both the box tests
// and the surviving edge pairs against the same limit.
fn checkRingBlocks(scratch: []ProfileEdgeInterval, points: []const taxonomy_mod.Point3, axis: usize, sweep: taxonomy_mod.Vec3, normal: taxonomy_mod.Vec3, tolerance: f64) error{GeometryTooLarge}!bool {
    const Box = @import("planar_boolean.zig").Box;
    const width = 4;
    const groups = scratch[0..@divCeil(points.len, width)];
    // A failed sweep has at least 1,415 intervals. Each run needs one
    // sort key and a box (two more interval slots on native and wasm32).
    const storage = std.mem.sliceAsBytes(scratch[groups.len..]);
    if (groups.len > storage.len / @sizeOf(Box)) return error.GeometryTooLarge;
    const boxes = std.mem.bytesAsSlice(Box, storage[0 .. groups.len * @sizeOf(Box)]);
    for (groups, boxes, 0..) |*group, *box, i| {
        const first = i * width;
        const end = @min(first + width, points.len);
        box.* = .of(points[first..end]);
        box.add(points[end % points.len]);
        group.* = .{ .index = i, .low = box.lo[axis], .high = box.hi[axis] };
    }
    ProfileEdgeInterval.sort(groups);
    var remaining: usize = max_ring_pairs;
    for (groups, 0..) |left, i| {
        for (groups[i..]) |right| {
            if (remaining == 0) return error.GeometryTooLarge;
            remaining -= 1;
            if (right.low - left.high > tolerance) break;
            if (boxes[left.index].apart(boxes[right.index], tolerance)) continue;
            const lhs = left.index * width;
            const rhs = right.index * width;
            for (lhs..@min(lhs + width, points.len)) |a| {
                const start = if (lhs == rhs) a + 1 else rhs;
                for (start..@min(rhs + width, points.len)) |b| {
                    if (remaining == 0) return error.GeometryTooLarge;
                    remaining -= 1;
                    if (!ringPairPreserved(points, a, b, sweep, normal, tolerance)) return false;
                }
            }
        }
    }
    return true;
}

fn ringPairPreserved(points: []const taxonomy_mod.Point3, a: usize, b: usize, sweep: taxonomy_mod.Vec3, normal: taxonomy_mod.Vec3, tolerance: f64) bool {
    if ((a + 1) % points.len == b or (b + 1) % points.len == a) return true;
    const a0 = points[a];
    const a1 = points[(a + 1) % points.len];
    const b0 = points[b];
    const b1 = points[(b + 1) % points.len];
    var separated = false;
    for (0..3) |dimension| {
        if (@min(a0[dimension], a1[dimension]) - @max(b0[dimension], b1[dimension]) > tolerance or
            @min(b0[dimension], b1[dimension]) - @max(a0[dimension], a1[dimension]) > tolerance) separated = true;
    }
    if (!separated and sourceSegmentDistance(vec.sub(a0, points[0]), vec.sub(a1, points[0]), vec.sub(b0, points[0]), vec.sub(b1, points[0])) <= tolerance and
        !roundedExtrudeSeparationPreserved(a0, a1, b0, b1, sweep, normal)) return false;
    return true;
}

test "rounding proof keeps a 60000-corner star within the pair budget" {
    const a = std.testing.allocator;
    const points = try a.alloc(taxonomy_mod.Point3, 60_000);
    defer a.free(points);
    for (points, 0..) |*p, i| {
        const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / 60_000;
        const radius: f64 = if (i % 2 == 0) 100 else 99.95;
        p.* = .{ @round(radius * @cos(angle) * 1e6) / 1e6, @round(radius * @sin(angle) * 1e6) / 1e6, 0 };
    }
    // The failed interval sweep is the only scratch allocation.
    var limited = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
    try checkExtrudeCoordinates(limited.allocator(), points, .{ 0, 0, 1 }, 0.25);
}

test "rounding proof checks the closing edge of a partial block on both caps" {
    // A notch ends just below the closing edge. The last block starts at
    // x=6 and reaches x=0. Only the translated cap loses the gap.
    const points = [_]taxonomy_mod.Point3{
        .{ 0, 0.000001, 0 }, .{ 0, -4, 0 }, .{ 1, -4, 0 }, .{ 2, 0, 0 },
        .{ 3, -4, 0 },       .{ 4, -4, 0 }, .{ 5, -4, 0 }, .{ 6, -4, 0 },
        .{ 6, 0.000001, 0 },
    };
    var scratch: [points.len]ProfileEdgeInterval = undefined;
    const normal = taxonomy_mod.Vec3{ 0, 0, 1 };
    try std.testing.expect(try checkRingBlocks(&scratch, &points, 0, normal, normal, 0.001));
    try std.testing.expect(!try checkRingBlocks(&scratch, &points, 0, .{ 0, 100, 1 }, normal, 0.001));
}

test "rounding proof sweeps across the teeth of a long comb" {
    const teeth = 600;
    var points: [teeth * 4]taxonomy_mod.Point3 = undefined;
    points[0] = .{ 0, 0, 0 };
    for (0..teeth) |i| {
        const y = @as(f64, @floatFromInt(i)) * 0.05;
        points[i * 4 + 1] = .{ 40, y, 0 };
        points[i * 4 + 2] = .{ 40, y + 0.025, 0 };
        points[i * 4 + 3] = .{ if (i + 1 == teeth) 0 else 0.1, y + 0.025, 0 };
        if (i + 1 < teeth) points[i * 4 + 4] = .{ 0.1, y + 0.05, 0 };
    }
    try checkExtrudeCoordinates(std.testing.allocator, &points, .{ 0, 0, 1 }, 0.25);

    // Turn the teeth diagonally so their projections overlap on both axes.
    for (&points) |*p| p.* = .{ p[0] - p[1], p[0] + p[1], 0 };
    try std.testing.expectError(error.GeometryTooLarge, checkExtrudeCoordinates(std.testing.allocator, &points, .{ 0, 0, 1 }, 0.25));
}

/// A common rounding displacement translates the whole mesh without changing
/// its features. Bound only differences from the first point's displacement.
fn updateRoundingVariation(point: taxonomy_mod.Point3, reference: *?taxonomy_mod.Point3, variation: *f64) error{GeometryTooLarge}!void {
    var displacement: taxonomy_mod.Point3 = undefined;
    for (point, 0..) |coordinate, axis| {
        const rounded: f32 = @floatCast(coordinate);
        if (!std.math.isFinite(rounded)) return error.GeometryTooLarge;
        displacement[axis] = @as(f64, rounded) - coordinate;
    }
    if (reference.*) |origin| {
        for (0..3) |axis| variation.* = @max(variation.*, @abs(displacement[axis] - origin[axis]));
    } else {
        reference.* = displacement;
    }
}

fn checkExtrudeCoordinates(alloc: std.mem.Allocator, points: []const taxonomy_mod.Point3, dir: taxonomy_mod.Vec3, depth: f64) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
    return checkExtrudeCoordinatesWithPrecision(alloc, points, dir, depth, null, null, null);
}

// The ordinary successful path pays no context lookup. A failed corner check
// may use the existing absolute alternative only in a measured transaction.
pub fn checkOrdinaryExtrudeCoordinates(alloc: std.mem.Allocator, file: *const IfcFile, precision_product: ?EntityInstance, item: EntityInstance, points: []const taxonomy_mod.Point3, dir: taxonomy_mod.Vec3, depth: f64, used_precision: *bool) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
    return checkSampledExtrudeCoordinates(alloc, file, precision_product, item, points, dir, depth, used_precision, null);
}

fn checkSampledExtrudeCoordinates(alloc: std.mem.Allocator, file: *const IfcFile, precision_product: ?EntityInstance, item: EntityInstance, points: []const taxonomy_mod.Point3, dir: taxonomy_mod.Vec3, depth: f64, used_precision: *bool, samples: ?*const curve_quality.Samples) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
    checkExtrudeCoordinatesWithPrecision(alloc, points, dir, depth, null, null, samples) catch |err| {
        if (err != error.IncompleteGeometry) return err;
        const product = precision_product orelse return err;
        _ = @import("../units.zig").resolveLengthStrict(file) orelse return err;
        const precision = (ordinaryExtrusionPrecision(alloc, file, product, item, false) catch |resource| switch (resource) {
            error.InvalidContext, error.IncompleteGeometry => return error.IncompleteGeometry,
            error.OutOfMemory => return error.OutOfMemory,
            error.GeometryTooLarge => return error.GeometryTooLarge,
        }) orelse return err;
        return checkExtrudeCoordinatesWithPrecision(alloc, points, dir, depth, precision, used_precision, samples);
    };
}

fn checkExtrudeCoordinatesWithPrecision(alloc: std.mem.Allocator, points: []const taxonomy_mod.Point3, dir: taxonomy_mod.Vec3, depth: f64, precision: ?f64, used_precision: ?*bool, samples: ?*const curve_quality.Samples) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
    const unit = vec.normalize(dir) orelse return;
    const sweep = vec.scale(unit, depth);
    var max_error: f64 = 0;
    var reference: ?taxonomy_mod.Point3 = null;
    for (points) |point| {
        try updateRoundingVariation(point, &reference, &max_error);
        try updateRoundingVariation(vec.add(point, sweep), &reference, &max_error);
    }
    if (max_error == 0 or points.len < 3) return;
    // After removing the common displacement, each endpoint can move by at
    // most sqrt(3) times this bound. The margin also covers both endpoints.
    const tolerance = 256 * max_error;
    const normal = vec.newellUnitNormal(points) orelse return;
    const height = vec.dot(normal, sweep);
    if (@abs(height) <= tolerance) {
        if (height == 0) return error.IncompleteGeometry;
        for (points) |point| {
            const actual = vec.dot(normal, vec.sub(roundedExtrudePoint(vec.add(point, sweep)), roundedExtrudePoint(point)));
            if (@abs(actual - height) > @abs(height) / 256) return error.IncompleteGeometry;
        }
    }
    if (!try sourceRingResolvesRounding(alloc, points, sweep, normal, tolerance, precision, used_precision, samples)) return error.IncompleteGeometry;
}

/// 2D-BVH accelerated hole-separation proof: checks only ring/edge pairs whose
/// projected 2D bounding boxes overlap within `tolerance`, keeping multi-thousand
/// hole slabs O(N log N) regardless of aspect ratio.
const max_hole_edge_pairs = 1 << 26;

pub fn checkExtrudeHoleSeparation(alloc: std.mem.Allocator, outer: []const taxonomy_mod.Point3, holes: []const []const taxonomy_mod.Point3, dir: taxonomy_mod.Vec3, depth: f64) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
    if (holes.len == 0) return;
    if (@import("planar_boolean.zig").cancellation) |token| if (token.load(.monotonic) != 0) return error.OutOfMemory;
    const unit = vec.normalize(dir) orelse return;
    const sweep = vec.scale(unit, depth);
    var count = outer.len;
    for (holes) |hole| count = std.math.add(usize, count, hole.len) catch return error.GeometryTooLarge;
    if (count > 250_000) return error.GeometryTooLarge;
    var max_error: f64 = 0;
    var max_coord: f64 = 1;
    var reference: ?taxonomy_mod.Point3 = null;
    for (0..holes.len + 1) |ring| {
        const points = if (ring == 0) outer else holes[ring - 1];
        for (points) |point| {
            updateRoundingVariation(point, &reference, &max_error) catch return error.IncompleteGeometry;
            updateRoundingVariation(vec.add(point, sweep), &reference, &max_error) catch return error.IncompleteGeometry;
            for (point) |c| max_coord = @max(max_coord, @abs(c));
        }
    }
    if (max_error == 0) return;
    const tolerance = 1024 * max_error;
    const normal = vec.newellUnitNormal(outer) orelse return error.IncompleteGeometry;
    const ref_axis: taxonomy_mod.Vec3 = if (@abs(normal[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const u = vec.normalize(vec.cross(ref_axis, normal)) orelse return error.IncompleteGeometry;
    const v = vec.cross(normal, u);
    const origin = outer[0];
    // Orthonormal projection onto (u, v) is a contraction (dist_2d <= dist_3d);
    // add a small projection-rounding margin so no 3D pair within `tolerance`
    // can ever be culled.
    const proj_tol = tolerance + 16 * std.math.floatEps(f64) * max_coord;

    const project2 = struct {
        inline fn pt(p: taxonomy_mod.Point3, orig: taxonomy_mod.Point3, bu: taxonomy_mod.Vec3, bv: taxonomy_mod.Vec3) [2]f64 {
            const rel = vec.sub(p, orig);
            return .{ vec.dot(rel, bu), vec.dot(rel, bv) };
        }
    }.pt;

    const hole_boxes = try alloc.alloc(spatial_holes_mod.Bounds, holes.len);
    defer alloc.free(hole_boxes);
    const hole_items = try alloc.alloc(spatial_holes_mod.Bvh2D.Item, holes.len);
    defer alloc.free(hole_items);
    for (holes, 0..) |hole, h| {
        var box: spatial_holes_mod.Bounds = .{};
        for (hole) |p| box.include(project2(p, origin, u, v));
        hole_boxes[h] = box;
        hole_items[h] = .{
            .bounds = box,
            .id = @intCast(h),
            .centroid = .{ (box.lo[0] + box.hi[0]) * 0.5, (box.lo[1] + box.hi[1]) * 0.5 },
        };
    }

    var comparisons: usize = 0;
    const checkPair = struct {
        fn check(
            a0: taxonomy_mod.Point3,
            a1: taxonomy_mod.Point3,
            b0: taxonomy_mod.Point3,
            b1: taxonomy_mod.Point3,
            tol: f64,
            sw: taxonomy_mod.Vec3,
            n: taxonomy_mod.Vec3,
            cmp: *usize,
        ) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
            cmp.* += 1;
            if (cmp.* > max_hole_edge_pairs) return error.GeometryTooLarge;
            if (cmp.* % 4096 == 0) if (@import("planar_boolean.zig").cancellation) |token| if (token.load(.monotonic) != 0) return error.OutOfMemory;
            for (0..3) |dimension| {
                if (@min(a0[dimension], a1[dimension]) - @max(b0[dimension], b1[dimension]) > tol or
                    @min(b0[dimension], b1[dimension]) - @max(a0[dimension], a1[dimension]) > tol) return;
            }
            if (sourceSegmentDistance(a0, a1, b0, b1) <= tol and
                !roundedExtrudeSeparationPreserved(a0, a1, b0, b1, sw, n)) return error.IncompleteGeometry;
        }
    }.check;

    const checkRings = struct {
        fn rings(
            a_alloc: std.mem.Allocator,
            ring_a: []const taxonomy_mod.Point3,
            ring_b: []const taxonomy_mod.Point3,
            orig: taxonomy_mod.Point3,
            bu: taxonomy_mod.Vec3,
            bv: taxonomy_mod.Vec3,
            ptol: f64,
            tol: f64,
            sw: taxonomy_mod.Vec3,
            n: taxonomy_mod.Vec3,
            cmp: *usize,
        ) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
            if ((ring_a.len *| ring_b.len) <= 256) {
                for (ring_a, 0..) |a0, ai| {
                    const a1 = ring_a[(ai + 1) % ring_a.len];
                    for (ring_b, 0..) |b0, bi| {
                        const b1 = ring_b[(bi + 1) % ring_b.len];
                        try checkPair(a0, a1, b0, b1, tol, sw, n, cmp);
                    }
                }
                return;
            }
            const small = if (ring_a.len <= ring_b.len) ring_a else ring_b;
            const large = if (ring_a.len <= ring_b.len) ring_b else ring_a;
            const eitems = try a_alloc.alloc(spatial_holes_mod.Bvh2D.Item, small.len);
            defer a_alloc.free(eitems);
            for (small, 0..) |p0, i| {
                const p1 = small[(i + 1) % small.len];
                const q0 = project2(p0, orig, bu, bv);
                const q1 = project2(p1, orig, bu, bv);
                var eb: spatial_holes_mod.Bounds = .{};
                eb.include(q0);
                eb.include(q1);
                eitems[i] = .{ .bounds = eb, .id = @intCast(i), .centroid = .{ (q0[0] + q1[0]) * 0.5, (q0[1] + q1[1]) * 0.5 } };
            }
            var ebvh = try spatial_holes_mod.Bvh2D.build(a_alloc, eitems);
            defer ebvh.deinit(a_alloc);

            const EdgeCtx = struct {
                small: []const taxonomy_mod.Point3,
                b0: taxonomy_mod.Point3,
                b1: taxonomy_mod.Point3,
                tol: f64,
                sw: taxonomy_mod.Vec3,
                n: taxonomy_mod.Vec3,
                cmp: *usize,
                err: ?error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry } = null,
            };
            for (large, 0..) |b0, i| {
                const b1 = large[(i + 1) % large.len];
                const q0 = project2(b0, orig, bu, bv);
                const q1 = project2(b1, orig, bu, bv);
                var qbox: spatial_holes_mod.Bounds = .{};
                qbox.include(q0);
                qbox.include(q1);
                var ectx: EdgeCtx = .{ .small = small, .b0 = b0, .b1 = b1, .tol = tol, .sw = sw, .n = n, .cmp = cmp };
                ebvh.queryBounds(qbox, ptol, &ectx, struct {
                    fn visit(c: *EdgeCtx, idx: u32) bool {
                        const a0 = c.small[idx];
                        const a1 = c.small[(idx + 1) % c.small.len];
                        checkPair(a0, a1, c.b0, c.b1, c.tol, c.sw, c.n, c.cmp) catch |err| {
                            c.err = err;
                            return false;
                        };
                        return true;
                    }
                }.visit);
                if (ectx.err) |err| return err;
            }
        }
    }.rings;

    // 1. Check outer-vs-hole only for outer edges whose 2D AABB overlaps each hole.
    if (outer.len > 16) {
        const oitems = try alloc.alloc(spatial_holes_mod.Bvh2D.Item, outer.len);
        defer alloc.free(oitems);
        for (outer, 0..) |p0, i| {
            const p1 = outer[(i + 1) % outer.len];
            const q0 = project2(p0, origin, u, v);
            const q1 = project2(p1, origin, u, v);
            var eb: spatial_holes_mod.Bounds = .{};
            eb.include(q0);
            eb.include(q1);
            oitems[i] = .{ .bounds = eb, .id = @intCast(i), .centroid = .{ (q0[0] + q1[0]) * 0.5, (q0[1] + q1[1]) * 0.5 } };
        }
        var outer_bvh = try spatial_holes_mod.Bvh2D.build(alloc, oitems);
        defer outer_bvh.deinit(alloc);

        const OuterCtx = struct {
            outer: []const taxonomy_mod.Point3,
            hole: []const taxonomy_mod.Point3,
            orig: taxonomy_mod.Point3,
            bu: taxonomy_mod.Vec3,
            bv: taxonomy_mod.Vec3,
            ptol: f64,
            tol: f64,
            sw: taxonomy_mod.Vec3,
            n: taxonomy_mod.Vec3,
            cmp: *usize,
            err: ?error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry } = null,
        };
        for (holes, 0..) |hole, h| {
            if (h % 64 == 0) if (@import("planar_boolean.zig").cancellation) |token| if (token.load(.monotonic) != 0) return error.OutOfMemory;
            var octx: OuterCtx = .{ .outer = outer, .hole = hole, .orig = origin, .bu = u, .bv = v, .ptol = proj_tol, .tol = tolerance, .sw = sweep, .n = normal, .cmp = &comparisons };
            outer_bvh.queryBounds(hole_boxes[h], proj_tol, &octx, struct {
                fn visit(c: *OuterCtx, idx: u32) bool {
                    const a0 = c.outer[idx];
                    const a1 = c.outer[(idx + 1) % c.outer.len];
                    var ebox: spatial_holes_mod.Bounds = .{};
                    ebox.include(project2(a0, c.orig, c.bu, c.bv));
                    ebox.include(project2(a1, c.orig, c.bu, c.bv));
                    for (c.hole, 0..) |b0, bi| {
                        const b1 = c.hole[(bi + 1) % c.hole.len];
                        var hbox: spatial_holes_mod.Bounds = .{};
                        hbox.include(project2(b0, c.orig, c.bu, c.bv));
                        hbox.include(project2(b1, c.orig, c.bu, c.bv));
                        if (!ebox.overlaps(hbox, c.ptol)) continue;
                        checkPair(a0, a1, b0, b1, c.tol, c.sw, c.n, c.cmp) catch |err| {
                            c.err = err;
                            return false;
                        };
                    }
                    return true;
                }
            }.visit);
            if (octx.err) |err| return err;
        }
    } else {
        var outer_edge_boxes: [16]spatial_holes_mod.Bounds = undefined;
        for (outer, 0..) |p0, i| {
            const p1 = outer[(i + 1) % outer.len];
            var eb: spatial_holes_mod.Bounds = .{};
            eb.include(project2(p0, origin, u, v));
            eb.include(project2(p1, origin, u, v));
            outer_edge_boxes[i] = eb;
        }
        for (holes, 0..) |hole, h| {
            if (h % 64 == 0) if (@import("planar_boolean.zig").cancellation) |token| if (token.load(.monotonic) != 0) return error.OutOfMemory;
            for (outer, 0..) |a0, oi| {
                if (!outer_edge_boxes[oi].overlaps(hole_boxes[h], proj_tol)) continue;
                const a1 = outer[(oi + 1) % outer.len];
                for (hole, 0..) |b0, bi| {
                    const b1 = hole[(bi + 1) % hole.len];
                    try checkPair(a0, a1, b0, b1, tolerance, sweep, normal, &comparisons);
                }
            }
        }
    }

    // 2. Check hole-vs-hole via 2D ring BVH.
    if (holes.len > 1) {
        var hole_bvh = try spatial_holes_mod.Bvh2D.build(alloc, hole_items);
        defer hole_bvh.deinit(alloc);

        const HoleCtx = struct {
            alloc: std.mem.Allocator,
            holes: []const []const taxonomy_mod.Point3,
            hole_boxes: []const spatial_holes_mod.Bounds,
            current: usize,
            orig: taxonomy_mod.Point3,
            bu: taxonomy_mod.Vec3,
            bv: taxonomy_mod.Vec3,
            ptol: f64,
            tol: f64,
            sw: taxonomy_mod.Vec3,
            n: taxonomy_mod.Vec3,
            cmp: *usize,
            err: ?error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry } = null,
        };
        for (holes, 0..) |_, h| {
            if (h % 64 == 0) if (@import("planar_boolean.zig").cancellation) |token| if (token.load(.monotonic) != 0) return error.OutOfMemory;
            var hctx: HoleCtx = .{
                .alloc = alloc,
                .holes = holes,
                .hole_boxes = hole_boxes,
                .current = h,
                .orig = origin,
                .bu = u,
                .bv = v,
                .ptol = proj_tol,
                .tol = tolerance,
                .sw = sweep,
                .n = normal,
                .cmp = &comparisons,
            };
            hole_bvh.queryBounds(hole_boxes[h], proj_tol, &hctx, struct {
                fn visit(c: *HoleCtx, other_u32: u32) bool {
                    const other: usize = other_u32;
                    if (other <= c.current) return true;
                    if (!c.hole_boxes[c.current].overlaps(c.hole_boxes[other], c.ptol)) return true;
                    checkRings(c.alloc, c.holes[c.current], c.holes[other], c.orig, c.bu, c.bv, c.ptol, c.tol, c.sw, c.n, c.cmp) catch |err| {
                        c.err = err;
                        return false;
                    };
                    return true;
                }
            }.visit);
            if (hctx.err) |err| return err;
        }
    }
}

/// 2D profile-hole path for co-extruded openings: parallel sweeps, full host
/// depth. Returns null if any opening is incompatible.
fn tessellateCompatibleHostVoids(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    host: EntityInstance,
    host_ex: taxonomy_mod.Extrude,
    existing_holes: []const []const taxonomy_mod.Point3,
    world_to_host: mapping_mod.Mat4,
    openings_index: *const void_graph_mod.OpeningsIndex,
    mesh_alloc: std.mem.Allocator,
    issues: ?*diagnostics.Issues,
    quality: ?curve_quality.Resolved,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    return tessellateCompatibleHostVoidsMeasured(file, alloc, host, host_ex, existing_holes, world_to_host, openings_index, mesh_alloc, issues, quality, null);
}

fn tessellateCompatibleHostVoidsMeasured(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    host: EntityInstance,
    host_ex: taxonomy_mod.Extrude,
    existing_holes: []const []const taxonomy_mod.Point3,
    world_to_host: mapping_mod.Mat4,
    openings_index: *const void_graph_mod.OpeningsIndex,
    mesh_alloc: std.mem.Allocator,
    issues: ?*diagnostics.Issues,
    quality: ?curve_quality.Resolved,
    measured: ?*?absolute.Bound,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    if (host_ex.base_loop.len < 3) return null;
    const host_axis = vec.normalize(host_ex.dir) orelse return null;
    const host_plane = vec.dot(host_ex.base_loop[0], host_axis);
    var extent: f64 = 0;
    for (host_ex.base_loop) |p| for (p, host_axis) |x, n| {
        extent = @max(extent, @abs(x), @abs(x + n * host_ex.depth));
    };
    const tolerance = poly.toleranceOf(file, extent);
    for (host_ex.base_loop[1..]) |p| {
        if (@abs(vec.dot(p, host_axis) - host_plane) > tolerance) return null;
    }
    const host_end = host_plane + host_ex.depth;
    const host_min = @min(host_plane, host_end);
    const host_max = @max(host_plane, host_end);

    var openings: std.ArrayListUnmanaged(EntityInstance) = .empty;
    defer openings.deinit(alloc);
    const direct_count = try void_graph_mod.openingsForHostIndexed(alloc, openings_index, host.id, &openings);
    if (openings.items.len == 0) return null;

    const progress = void_graph_mod.progressOf(openings_index, host.id);
    const missed = try alloc.alloc(bool, openings.items.len);
    defer alloc.free(missed);
    var observed: diagnostics.Issues = .{};
    var holes: std.ArrayListUnmanaged([]const taxonomy_mod.Point3) = .empty;
    defer {
        for (holes.items[@min(existing_holes.len, holes.items.len)..]) |hole| alloc.free(hole);
        holes.deinit(alloc);
    }
    try holes.appendSlice(alloc, existing_holes);
    for (openings.items, missed) |opening, *miss| {
        switch (classifyNonCuttingOpening(file, opening, &observed)) {
            .none => {},
            .silent => {
                miss.* = false;
                continue;
            },
            .with_issues => return null,
        }
        const sweep = (mapping_mod.mapOpeningExtrude(file, alloc, opening, &observed, quality, if (progress) |p| p.selector else .{}) catch |err| {
            try errors.propagateResource(err);
            return null;
        }) orelse return null;
        const opening_ex = try transformExtrude(alloc, sweep, world_to_host);
        defer alloc.free(opening_ex.base_loop);
        // It can belong entirely to another item or part.
        miss.* = extrudeBoundsDisjoint(host_ex, opening_ex, tolerance);
        if (miss.*) continue;
        if (opening_ex.base_loop.len < 3) return null;

        const opening_axis = vec.normalize(opening_ex.dir) orelse return null;
        const alignment = vec.dot(opening_axis, host_axis);
        // How far the hole moves sideways on its way through the host.
        if (vec.length(vec.cross(opening_axis, host_axis)) * @abs(host_ex.depth) > tolerance) return null;

        var opening_base_min = std.math.inf(f64);
        var opening_base_max = -std.math.inf(f64);
        for (opening_ex.base_loop) |p| {
            const projection = vec.dot(p, host_axis);
            opening_base_min = @min(opening_base_min, projection);
            opening_base_max = @max(opening_base_max, projection);
        }
        if (opening_base_max - opening_base_min > tolerance) return null;
        const opening_end_min = opening_base_min + alignment * opening_ex.depth;
        const opening_end_max = opening_base_max + alignment * opening_ex.depth;
        const opening_min = @min(opening_base_min, opening_end_min);
        const opening_max = @max(opening_base_max, opening_end_max);
        if (opening_min > host_min + tolerance or opening_max < host_max - tolerance)
            return null;

        const shift_denominator = vec.dot(opening_axis, host_axis);
        var projected: std.ArrayListUnmanaged(taxonomy_mod.Point3) = .empty;
        defer projected.deinit(alloc);
        for (opening_ex.base_loop) |p| {
            const distance = (host_plane - vec.dot(p, host_axis)) / shift_denominator;
            projected.append(alloc, .{
                p[0] + opening_axis[0] * distance,
                p[1] + opening_axis[1] * distance,
                p[2] + opening_axis[2] * distance,
            }) catch {
                return error.OutOfMemory;
            };
        }
        const owned = projected.toOwnedSlice(alloc) catch {
            return error.OutOfMemory;
        };
        holes.append(alloc, owned) catch {
            alloc.free(owned);
            return error.OutOfMemory;
        };
    }

    if (holes.items.len == existing_holes.len) return null;

    const mesh = (pure_mesh_mod.tessellateExtrudeWithHolesMeasured(
        mesh_alloc,
        alloc,
        host_ex.base_loop,
        holes.items,
        host_ex.dir,
        host_ex.depth,
        measured,
    ) catch |err| fallback: {
        try errors.propagateExtrude(err);
        break :fallback null;
    }) orelse return null;
    // Only the route that succeeds reports what it saw of the openings.
    if (issues) |seen| seen.mergeCauses(observed);
    if (progress) |p| {
        p.cut = true;
        for (p.met, missed[0..direct_count]) |*met, miss| met.* = met.* or !miss;
    }
    return mesh;
}

fn extrudeBoundsDisjoint(a: taxonomy_mod.Extrude, b: taxonomy_mod.Extrude, tolerance: f64) bool {
    if (a.base_loop.len == 0 or b.base_loop.len == 0) return false;
    for (0..3) |axis| {
        var a_min = std.math.inf(f64);
        var a_max = -std.math.inf(f64);
        var b_min = std.math.inf(f64);
        var b_max = -std.math.inf(f64);
        for (a.base_loop) |p| {
            a_min = @min(a_min, @min(p[axis], p[axis] + a.dir[axis] * a.depth));
            a_max = @max(a_max, @max(p[axis], p[axis] + a.dir[axis] * a.depth));
        }
        for (b.base_loop) |p| {
            b_min = @min(b_min, @min(p[axis], p[axis] + b.dir[axis] * b.depth));
            b_max = @max(b_max, @max(p[axis], p[axis] + b.dir[axis] * b.depth));
        }
        if (!std.math.isFinite(a_min) or !std.math.isFinite(a_max) or !std.math.isFinite(b_min) or !std.math.isFinite(b_max)) return false;
        if (a_min > b_max + tolerance or b_min > a_max + tolerance) return true;
    }
    return false;
}

const firstOpeningId = void_graph_mod.firstOpeningId;

/// Tessellate a bare `IfcExtrudedAreaSolid` in solid-local frame.
pub fn tessellateBareExtrudedSolid(
    mesh_alloc: std.mem.Allocator,
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    solid: EntityInstance,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    return tessellateBareExtrudedSolidWithQuality(mesh_alloc, file, alloc, solid, null);
}

pub fn tessellateBareExtrudedSolidWithQuality(
    mesh_alloc: std.mem.Allocator,
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    solid: EntityInstance,
    quality: ?curve_quality.Resolved,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    var incomplete_profile = false;
    const void_mesh = try mapExtrudeWithVoidsMesh(
        mesh_alloc,
        file,
        alloc,
        solid,
        mapping_mod.Mat4.identity(),
        null,
        quality,
        null,
        &incomplete_profile,
    );
    if (incomplete_profile) {
        if (void_mesh) |mesh| {
            var incomplete_mesh = mesh;
            incomplete_mesh.deinit();
            return error.IncompleteGeometry;
        }
        // An unsupported profile which produced no mesh remains a skip. Do
        // not replace a missing voided profile with its outer boundary.
        if (hasVoidedProfile(file, solid)) return null;
    }
    if (void_mesh) |mesh| {
        if (invalidSolidPlacement(file, solid)) {
            var invalid_mesh = mesh;
            invalid_mesh.deinit();
            return error.IncompleteGeometry;
        }
        return try validateBareSolidMesh(file, alloc, solid, mesh, quality);
    }
    const node = mapping_mod.mapExtrudedAreaSolidWithQuality(file, alloc, solid, null, quality) catch |err| {
        try errors.propagateResource(err);
        return null;
    };
    const n = node orelse return null;
    if (n != .extrude) return null;
    const mesh = (try tessellateExtrude(mesh_alloc, alloc, n)) orelse return null;
    if (invalidSolidPlacement(file, solid)) {
        var invalid_mesh = mesh;
        invalid_mesh.deinit();
        return error.IncompleteGeometry;
    }
    return try validateBareSolidMesh(file, alloc, solid, mesh, quality);
}

fn validateBareSolidMesh(file: *const IfcFile, alloc: std.mem.Allocator, solid: EntityInstance, output: Mesh, quality: ?curve_quality.Resolved) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!Mesh {
    var mesh = output;
    errdefer mesh.deinit();
    mesh.validateForExport() catch return error.IncompleteGeometry;
    if (mesh.nt == 0 or mesh.nv == 0 or !nondegenerateMeshTriangles(mesh) or !closedMeshHasVolume(mesh)) return error.IncompleteGeometry;
    if (!worldMeshHasResolution(mesh)) {
        const accurate = sourceExtrudeOutputAccurate(file, alloc, solid, mapping_mod.Mat4.identity(), mesh, quality) catch |err| {
            try errors.propagateResource(err);
            return error.IncompleteGeometry;
        };
        if (accurate) |valid| {
            if (!valid) return error.IncompleteGeometry;
        } else {
            const no_openings: void_graph_mod.OpeningsIndex = .empty;
            const valid = worldMeshMatchesRebasedSource(@constCast(file), alloc, &no_openings, solid, mapping_mod.Mat4.identity(), null, false, mesh, quality, null) catch |err| {
                try errors.propagateResource(err);
                return error.IncompleteGeometry;
            };
            if (!valid) return error.IncompleteGeometry;
        }
    }
    return mesh;
}

/// Resolve an IfcSpace (analytical) geometry â€” prefers FootPrint reps, then Body.
pub fn walkAnalytical(
    mesh_alloc: std.mem.Allocator,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    space: EntityInstance,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    if (try hasInvalidMappedTransform(file, alloc, space, true)) return error.IncompleteGeometry;
    const placement = try checkedUnreportedPlacement(file, space);
    const node = mapping_mod.mapProductExtrudeAnalytical(file, alloc, space) catch |err| fallback: {
        if (err == error.MalformedGeometry) return error.IncompleteGeometry;
        try errors.propagateResource(err);
        break :fallback null;
    };
    return tessellateExtrude(mesh_alloc, alloc, node) catch |err| fallback: {
        if (err != error.IncompleteGeometry) return err;
        break :fallback (try retryAnalyticalExtrude(mesh_alloc, file, alloc, space, placement, true, null, null)) orelse return err;
    };
}

/// A bounded cofactor matrix transforms surface normals by inverse transpose.
/// Scaling first also lets us reject singular or numerically unusable mappings
/// before they can produce an apparently valid mesh.
const AffineFrame = struct {
    cofactors: [3]taxonomy_mod.Vec3,
    reflected: bool,

    fn init(transform: mapping_mod.Mat4) ?AffineFrame {
        for (transform.m) |value| if (!std.math.isFinite(value)) return null;
        if (transform.m[12] != 0 or transform.m[13] != 0 or transform.m[14] != 0 or transform.m[15] != 1) return null;
        var largest: f64 = 0;
        for (0..3) |row| for (0..3) |column| {
            largest = @max(largest, @abs(transform.m[4 * row + column]));
        };
        if (largest == 0) return null;
        const x: taxonomy_mod.Vec3 = .{ transform.m[0] / largest, transform.m[4] / largest, transform.m[8] / largest };
        const y: taxonomy_mod.Vec3 = .{ transform.m[1] / largest, transform.m[5] / largest, transform.m[9] / largest };
        const z: taxonomy_mod.Vec3 = .{ transform.m[2] / largest, transform.m[6] / largest, transform.m[10] / largest };
        const cofactors = [3]taxonomy_mod.Vec3{ vec.cross(y, z), vec.cross(z, x), vec.cross(x, y) };
        const det = vec.dot(x, cofactors[0]);
        if (!std.math.isFinite(det) or @abs(det) <= 64 * std.math.floatEps(f64)) return null;
        return .{ .cofactors = cofactors, .reflected = det < 0 };
    }

    fn normal(self: AffineFrame, n: taxonomy_mod.Vec3) ?taxonomy_mod.Vec3 {
        var transformed = vec.add(vec.add(vec.scale(self.cofactors[0], n[0]), vec.scale(self.cofactors[1], n[1])), vec.scale(self.cofactors[2], n[2]));
        if (self.reflected) transformed = vec.scale(transformed, -1);
        const largest = @max(@abs(transformed[0]), @max(@abs(transformed[1]), @abs(transformed[2])));
        if (!std.math.isFinite(largest) or largest == 0) return null;
        return vec.normalize(.{ transformed[0] / largest, transformed[1] / largest, transformed[2] / largest });
    }
};

fn reverseMeshOrientation(mesh: *Mesh) void {
    std.debug.assert(!mesh.borrowed);
    var i: usize = 0;
    while (i < mesh.tris.len) : (i += 3) std.mem.swap(u32, &mesh.tris[i + 1], &mesh.tris[i + 2]);
    for (mesh.norms) |*component| component.* = -component.*;
}

fn nondegenerateMeshTriangles(mesh: Mesh) bool {
    // A large output offset can collapse distinct f64 points in f32 storage.
    // Do not publish triangles that became degenerate after the transform.
    var i: usize = 0;
    while (i < mesh.tris.len) : (i += 3) {
        const a = @as(usize, mesh.tris[i]) * 3;
        const b = @as(usize, mesh.tris[i + 1]) * 3;
        const c = @as(usize, mesh.tris[i + 2]) * 3;
        const p: taxonomy_mod.Vec3 = .{ mesh.verts[a], mesh.verts[a + 1], mesh.verts[a + 2] };
        const q: taxonomy_mod.Vec3 = .{ mesh.verts[b], mesh.verts[b + 1], mesh.verts[b + 2] };
        const r: taxonomy_mod.Vec3 = .{ mesh.verts[c], mesh.verts[c + 1], mesh.verts[c + 2] };
        const cross = vec.cross(vec.sub(q, p), vec.sub(r, p));
        if (cross[0] == 0 and cross[1] == 0 and cross[2] == 0) return false;
    }
    return true;
}

// Necessary support check, not a source-topology or manifold certificate.
fn meshHasPositiveSupport(mesh: Mesh) bool {
    var i: usize = 0;
    while (i < mesh.tris.len) : (i += 3) {
        var points: [3]taxonomy_mod.Point3 = undefined;
        for (0..3) |corner| {
            const index = @as(usize, mesh.tris[i + corner]) * 3;
            points[corner] = .{ mesh.verts[index], mesh.verts[index + 1], mesh.verts[index + 2] };
        }
        const cross = vec.cross(vec.sub(points[1], points[0]), vec.sub(points[2], points[0]));
        if (cross[0] != 0 or cross[1] != 0 or cross[2] != 0) return true;
    }
    return false;
}

fn minimumMeshAltitude(mesh: Mesh) ?f64 {
    var feature = std.math.inf(f64);
    var i: usize = 0;
    while (i < mesh.tris.len) : (i += 3) {
        const a = @as(usize, mesh.tris[i]) * 3;
        const b = @as(usize, mesh.tris[i + 1]) * 3;
        const c = @as(usize, mesh.tris[i + 2]) * 3;
        const p: taxonomy_mod.Vec3 = .{ mesh.verts[a], mesh.verts[a + 1], mesh.verts[a + 2] };
        const q: taxonomy_mod.Vec3 = .{ mesh.verts[b], mesh.verts[b + 1], mesh.verts[b + 2] };
        const r: taxonomy_mod.Vec3 = .{ mesh.verts[c], mesh.verts[c + 1], mesh.verts[c + 2] };
        const pq = vec.sub(q, p);
        const pr = vec.sub(r, p);
        const qr = vec.sub(r, q);
        const longest = @sqrt(@max(vec.dot(pq, pq), @max(vec.dot(pr, pr), vec.dot(qr, qr))));
        const area2 = vec.length(vec.cross(pq, pr));
        if (!std.math.isFinite(longest) or !std.math.isFinite(area2) or longest == 0 or area2 == 0) return null;
        feature = @min(feature, area2 / longest);
    }
    return if (std.math.isFinite(feature) and feature > 0) feature else null;
}

/// These producers measure every f64 vertex as their indexed triangles are cast.
pub fn ordinaryFacetedItem(item: EntityInstance) bool {
    if (@import("sectioned_solid.zig").supports(item) or @import("swept_surface.zig").supports(item) or @import("trimmed_surface.zig").supportsStandalone(item)) return true;
    if (item.isType("IFCFACETEDBREPWITHVOIDS") or item.isType("IFCADVANCEDBREPWITHVOIDS")) return true;
    return switch (item.type_name.len) {
        "IFCFACETEDBREP".len => mapping_mod.isFacetedBrep(item),
        "IFCADVANCEDBREP".len => mapping_mod.isAdvancedBrep(item),
        "IFCSHELLBASEDSURFACEMODEL".len => item.isType("IFCSHELLBASEDSURFACEMODEL"),
        "IFCFACEBASEDSURFACEMODEL".len => item.isType("IFCFACEBASEDSURFACEMODEL"),
        "IFCPOLYGONALFACESET".len => item.isType("IFCPOLYGONALFACESET"),
        "IFCTRIANGULATEDFACESET".len => item.isType("IFCTRIANGULATEDFACESET"),
        "IFCTESSELLATEDFACESET".len => item.isType("IFCTESSELLATEDFACESET"),
        "IFCEXTRUDEDAREASOLIDTAPERED".len => mapping_mod.sameType(item.type_name, "IFCEXTRUDEDAREASOLIDTAPERED"),
        else => isTriangulatedFaceSet(item.type_name) or swept_area_solid.supports(item),
    };
}

fn closedFacetedItem(file: *const IfcFile, item: EntityInstance) bool {
    if (mapping_mod.isFacetedBrep(item)) return true;
    // An irregular network is an open terrain surface by definition.
    const index: usize = if (item.isType("IFCTRIANGULATEDFACESET")) 2 else if (item.isType("IFCPOLYGONALFACESET")) 1 else return false;
    const value = if (item.valueAt(index)) |decoded|
        decoded.asEnum() orelse return false
    else raw: {
        const token = @import("source_frame.zig").rawAttribute(file, item, @intCast(index)) orelse return false;
        if (token.kind != .enum_) return false;
        break :raw token.text;
    };
    return std.ascii.eqlIgnoreCase(value, ".T.") or std.ascii.eqlIgnoreCase(value, ".TRUE.");
}

pub fn closedSolidItem(file: *const IfcFile, item: EntityInstance) bool {
    return item.isType("IFCEXTRUDEDAREASOLID") or item.isType("IFCREVOLVEDAREASOLID") or
        mapping_mod.isSweptDisk(item) or @import("sectioned_solid.zig").supports(item) or swept_area_solid.supports(item) or
        closedFacetedItem(file, item) or mapping_mod.solidTail(item, "IFCEXTRUDEDAREASOLIDTAPERED", "IFCCSGSOLID");
}

pub fn meshSignedVolume6(mesh: Mesh) f64 {
    if (mesh.nv == 0) return 0;
    const origin: taxonomy_mod.Vec3 = .{ mesh.verts[0], mesh.verts[1], mesh.verts[2] };
    var volume6: f64 = 0;
    var i: usize = 0;
    while (i < mesh.tris.len) : (i += 3) {
        const a = @as(usize, mesh.tris[i]) * 3;
        const b = @as(usize, mesh.tris[i + 1]) * 3;
        const c = @as(usize, mesh.tris[i + 2]) * 3;
        const p = vec.sub(.{ mesh.verts[a], mesh.verts[a + 1], mesh.verts[a + 2] }, origin);
        const q = vec.sub(.{ mesh.verts[b], mesh.verts[b + 1], mesh.verts[b + 2] }, origin);
        const r = vec.sub(.{ mesh.verts[c], mesh.verts[c + 1], mesh.verts[c + 2] }, origin);
        volume6 += vec.dot(p, vec.cross(q, r));
    }
    return volume6;
}

fn closedMeshHasVolume(mesh: Mesh) bool {
    const volume6 = meshSignedVolume6(mesh);
    return std.math.isFinite(volume6) and volume6 != 0;
}

/// The mesh owns its buffers; failure leaves it safe to deinit, but unusable.
fn applyAffineMesh(mesh: *Mesh, transform: mapping_mod.Mat4, frame: AffineFrame, error_out: ?*?absolute.Bound) bool {
    std.debug.assert(!mesh.borrowed);
    mesh.raw_bounds = null;
    const before = if (error_out) |out| out.* else null;
    if (error_out) |out| out.* = if (before != null) absolute.Bound{ 0, 0, 0 } else null;
    for (0..mesh.nv) |i| {
        const old_point: [3]f32 = .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
        const p = transform.transformPoint(.{ old_point[0], old_point[1], old_point[2] });
        const n = frame.normal(.{ mesh.norms[3 * i], mesh.norms[3 * i + 1], mesh.norms[3 * i + 2] }) orelse return false;
        for (0..3) |component| {
            const coordinate: f32 = @floatCast(p[component]);
            if (!std.math.isFinite(coordinate)) return false;
            mesh.verts[3 * i + component] = coordinate;
            mesh.norms[3 * i + component] = @floatCast(n[component]);
        }
        if (error_out) |out| if (before) |bound| {
            absolute.bake(&out.*.?, bound, old_point, .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] }, transform) catch return false;
        };
    }
    if (frame.reflected) {
        var i: usize = 0;
        while (i < mesh.tris.len) : (i += 3) std.mem.swap(u32, &mesh.tris[i + 1], &mesh.tris[i + 2]);
    }
    return true;
}

/// Bake retained placement and propagate measured faceted error. Other sources
/// retain their relative altitude check. Overflow remains a resource error.
fn applyWorldTransform(mesh: *Mesh, transform: mapping_mod.Mat4, ordinary_faceted: bool, error_out: ?*?absolute.Bound) error{ GeometryTooLarge, IncompleteGeometry }!void {
    std.debug.assert(!mesh.borrowed);
    mesh.raw_bounds = null;
    const frame = AffineFrame.init(transform) orelse return error.IncompleteGeometry;
    var max_error: f64 = 0;
    for (0..mesh.nv) |i| {
        const p = transform.transformPoint(.{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] });
        for (p) |coordinate| {
            const rounded: f32 = @floatCast(coordinate);
            if (!std.math.isFinite(rounded)) return error.GeometryTooLarge;
            max_error = @max(max_error, @abs(@as(f64, rounded) - coordinate));
        }
    }
    if (!applyAffineMesh(mesh, transform, frame, error_out)) return error.IncompleteGeometry;
    if (ordinary_faceted) return;
    const feature = minimumMeshAltitude(mesh.*) orelse return error.IncompleteGeometry;
    if (max_error > feature / 1024) return error.IncompleteGeometry;
}

/// For a mesh already tessellated in its final frame, conservatively reject
/// offsets whose f32 spacing can consume a material part of a triangle.
fn worldMeshHasResolution(mesh: Mesh) bool {
    const feature = minimumMeshAltitude(mesh) orelse return false;
    var magnitude: f64 = 0;
    for (mesh.verts) |coordinate| magnitude = @max(magnitude, @abs(@as(f64, coordinate)));
    return std.math.floatEps(f32) * magnitude <= feature / 64;
}

// Preserve explicit STEP point identity through the profile mapper. This
// adapter handles linear indexed rings only; sampled curves need provenance.
fn authoredProfileRingMatches(file: *const IfcFile, curve: EntityInstance, points: []const taxonomy_mod.Point3, basis: mapping_mod.Mat4) bool {
    if (!curve.isType("IFCINDEXEDPOLYCURVE") or (curve.valueAt(1) orelse return false) != .omitted) return false;
    const self_intersect = curve.valueAt(2) orelse return false;
    if (self_intersect != .omitted and !std.ascii.eqlIgnoreCase(self_intersect.asEnum() orelse return false, ".F.")) return false;
    const list = file.refAt(curve, 0) orelse return false;
    if (!list.isType("IFCCARTESIANPOINTLIST2D")) return false;
    const values = list.listAt(0) orelse return false;
    if (points.len < 3 or values.len != points.len + 1) return false;
    var first: [2]f64 = undefined;
    for (values, 0..) |value, i| {
        const pair = value.value.asList() orelse return false;
        if (pair.len != 2) return false;
        var raw: [2]f64 = undefined;
        for (0..2) |axis| {
            raw[axis] = pair[axis].value.asReal() orelse return false;
            if (!std.math.isFinite(raw[axis])) return false;
        }
        if (i == 0) first = raw;
        if (i == points.len) return std.mem.eql(f64, &first, &raw);
        const expected = basis.transformPoint(.{ raw[0], raw[1], 0 });
        if (!std.mem.eql(f64, &points[i], &expected)) return false;
    }
    return false;
}

/// Exceptional source check for an intact local extrusion. It changes no
/// positions, normals, indices, matrices or cache entries. Only a unique path
/// with explicit precision may explain a failure of the global render bound.
fn sourceExtrudeRenderAccurate(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, item: EntityInstance, mesh: Mesh, world: mapping_mod.Mat4, unit_scale: f64, analytical: bool) Error!bool {
    if (!item.isType("IFCEXTRUDEDAREASOLID") or !hasVoidedProfile(file, item) or !world.isRigid() or
        AffineFrame.init(world) == null or !std.math.isFinite(unit_scale) or unit_scale <= 0) return false;
    const precision = (try productItemPrecision(alloc, file, product, item, analytical) orelse return false) * unit_scale;
    if (!std.math.isFinite(precision) or precision <= 0) return false;
    var issues: diagnostics.Issues = .{};
    const mapped = (mapping_mod.mapExtrudedWithVoidsWithQuality(file, alloc, item, &issues, null) catch |err| {
        try errors.propagateResource(err);
        return false;
    }) orelse return false;
    defer mapped.deinit(alloc);
    if (issues.incomplete()) return false;
    const profile = file.refAt(item, 0) orelse return false;
    if (!profile.isType("IFCARBITRARYPROFILEDEFWITHVOIDS") or !std.ascii.eqlIgnoreCase(profile.enumAt(0) orelse return false, ".AREA.")) return false;
    const holes = profile.listAt(3) orelse return false;
    if (holes.len != mapped.inner_loops.len) return false;
    const position = item.valueAt(1) orelse return false;
    const basis = if (position == .omitted) mapping_mod.Mat4.identity() else mapping_mod.strictAxisPlacementTransform(file, position.asRef() orelse return false) orelse return false;
    if (!basis.isRigid() or !authoredProfileRingMatches(file, file.refAt(profile, 2) orelse return false, mapped.outer_loop, basis)) return false;
    for (holes, mapped.inner_loops) |hole, points| {
        if (!authoredProfileRingMatches(file, file.byId(hole.value.asRef() orelse return false) orelse return false, points, basis)) return false;
    }
    var count = mapped.outer_loop.len;
    for (mapped.inner_loops) |loop| count = std.math.add(usize, count, loop.len) catch return false;
    if (count < 3 or count > max_certified_profile_points or mesh.nv != 2 * count or mesh.nt != 4 * count + 4 * mapped.inner_loops.len - 4) return false;
    // Existing source-profile checks established simple rings and contained,
    // separated holes before this unchanged local mesh was tessellated.
    const feature = ((try sourceExtrudeFeature(file, alloc, item, world, null)) orelse return false) * unit_scale;
    if (!std.math.isFinite(feature) or feature <= 0) return false;
    const source = try alloc.alloc(taxonomy_mod.Point3, mesh.nv);
    defer alloc.free(source);
    const possible = try alloc.alloc([3]render_rounding.Interval, mesh.nv);
    defer alloc.free(possible);
    var matrix: [3][4]f32 = undefined;
    for (0..3) |axis| for (0..4) |column| {
        matrix[axis][column] = @floatCast(world.m[4 * axis + column] * (if (column == 3) unit_scale else @as(f64, 1)));
    };
    const sweep = vec.scale(vec.normalize(mapped.dir) orelse return false, mapped.depth);
    var vertex: usize = 0;
    var magnitude: f64 = 1;
    var max_distance: f64 = 0;
    var max_component: f64 = 0;
    for (0..mapped.inner_loops.len + 1) |ring| {
        const points = if (ring == 0) mapped.outer_loop else mapped.inner_loops[ring - 1];
        for (points) |point| for ([_]taxonomy_mod.Point3{ point, vec.add(point, sweep) }) |p| {
            var local: [3]f32 = undefined;
            for (0..3) |axis| {
                const stored: f32 = @floatCast(p[axis]);
                if (mesh.verts[3 * vertex + axis] != stored) return false;
                local[axis] = @floatCast(@as(f64, stored) * unit_scale);
            }
            const expected = vec.scale(world.transformPoint(p), unit_scale);
            source[vertex] = vec.scale(world.transformVec(vec.sub(p, mapped.outer_loop[0])), unit_scale);
            for (0..3) |axis| {
                possible[vertex][axis] = render_rounding.rowInterval(matrix[axis], local) orelse return false;
                max_component = @max(max_component, @max(@abs(possible[vertex][axis].low - expected[axis]), @abs(possible[vertex][axis].high - expected[axis])));
                magnitude = @max(magnitude, @abs(world.m[4 * axis + 3]) * unit_scale);
                for (0..3) |column| magnitude = @max(magnitude, @abs(world.m[4 * axis + column] * p[column]) * unit_scale);
            }
            max_distance = @max(max_distance, render_rounding.displacement(possible[vertex], expected));
            vertex += 1;
        };
    }
    const margin = 64 * std.math.floatEps(f64) * magnitude;
    if (!std.math.isFinite(max_distance) or max_distance + 2 * margin > precision or max_component + margin > feature / 1024) return false;
    // Authored corners, including shallow notches/teeth, cannot become flat.
    var offset: usize = 0;
    for (0..mapped.inner_loops.len + 1) |ring| {
        const points = if (ring == 0) mapped.outer_loop else mapped.inner_loops[ring - 1];
        for (0..points.len) |i| for (0..2) |cap| {
            const a = 2 * (offset + i) + cap;
            const b = 2 * (offset + (i + 1) % points.len) + cap;
            const c = 2 * (offset + (i + 2) % points.len) + cap;
            if (!render_rounding.trianglePreserved(.{ source[a], source[b], source[c] }, .{ possible[a], possible[b], possible[c] }, margin)) return false;
        };
        offset += points.len;
    }
    const cap_triangles = 2 * (count + 2 * mapped.inner_loops.len - 2);
    var side_triangle: usize = cap_triangles;
    offset = 0;
    for (0..mapped.inner_loops.len + 1) |ring| {
        const points = if (ring == 0) mapped.outer_loop else mapped.inner_loops[ring - 1];
        const normal = vec.newellUnitNormal(points) orelse return false;
        const forward = (vec.dot(normal, sweep) > 0) != (ring != 0);
        for (0..points.len) |i| {
            const a: u32 = @intCast(2 * (offset + i));
            const b: u32 = @intCast(2 * (offset + (i + 1) % points.len));
            const expected = if (forward) [_]u32{ a, b, b + 1, a, b + 1, a + 1 } else [_]u32{ a, b + 1, b, a, a + 1, b + 1 };
            if (!std.mem.eql(u32, mesh.tris[3 * side_triangle ..][0..6], &expected)) return false;
            side_triangle += 2;
        }
        offset += points.len;
    }
    // Directed edge cancellation plus the explicit side boundary identifies
    // the authored cap rings. Positive cap orientation retains their domain.
    const edges = try alloc.alloc(PrecisionMeshEdge, mesh.tris.len);
    defer alloc.free(edges);
    const world_sweep = world.transformVec(sweep);
    for (0..mesh.nt) |i| {
        const ids = mesh.tris[3 * i ..][0..3];
        for (ids, 0..) |id, j| {
            if (id >= vertex) return false;
            const next = ids[(j + 1) % 3];
            edges[3 * i + j] = .{ .low = @min(id, next), .high = @max(id, next), .forward = id < next };
        }
        if (i < cap_triangles) {
            if (ids[0] % 2 != ids[1] % 2 or ids[1] % 2 != ids[2] % 2) return false;
            const normal = vec.cross(vec.sub(source[ids[1]], source[ids[0]]), vec.sub(source[ids[2]], source[ids[0]]));
            const facing = vec.dot(normal, world_sweep);
            if (!std.math.isFinite(facing) or if (ids[0] % 2 == 0) facing >= 0 else facing <= 0) return false;
        }
        if (!render_rounding.trianglePreserved(.{ source[ids[0]], source[ids[1]], source[ids[2]] }, .{ possible[ids[0]], possible[ids[1]], possible[ids[2]] }, margin)) return false;
    }
    std.sort.pdq(PrecisionMeshEdge, edges, {}, struct {
        fn less(_: void, a: PrecisionMeshEdge, b: PrecisionMeshEdge) bool {
            return a.low < b.low or (a.low == b.low and a.high < b.high);
        }
    }.less);
    var edge: usize = 0;
    while (edge < edges.len) : (edge += 2) {
        if (edge + 1 >= edges.len) return false;
        const a = edges[edge];
        const b = edges[edge + 1];
        if (a.low != b.low or a.high != b.high or a.forward == b.forward) return false;
        if (edge + 2 < edges.len and edges[edge + 2].low == a.low and edges[edge + 2].high == a.high) return false;
    }
    return true;
}

// Exact signed-axis permutations preserve every length. Unlike isRigid(),
// this predicate has no tolerance that could hide contraction or shear.
fn exactSignedAxes(transform: mapping_mod.Mat4) bool {
    var columns: u3 = 0;
    for (0..3) |row| {
        var active = false;
        for (0..3) |column| {
            const value = transform.m[4 * row + column];
            if (value == 0) continue;
            const bit = @as(u3, 1) << @intCast(column);
            if (active or @abs(value) != 1 or columns & bit != 0) return false;
            columns |= bit;
            active = true;
        }
        if (!active) return false;
    }
    return columns == 7;
}

/// Unrebased rendering serializes both vertices and matrices to f32. Check the
/// effect of that serialization and of adding the instance translation in
/// f32 before recording an item as complete.
fn checkUnrebasedRenderMesh(mesh: Mesh, transform: mapping_mod.Mat4, unit_scale: f64) error{ GeometryTooLarge, IncompleteGeometry }!void {
    if (transform.isIdentity() and unit_scale == 1) return;
    var matrix: [12]f32 = undefined;
    for (0..3) |row| for (0..4) |column| {
        const value = transform.m[4 * row + column] * (if (column == 3) unit_scale else @as(f64, 1));
        matrix[4 * row + column] = @floatCast(value);
        if (!std.math.isFinite(matrix[4 * row + column])) return error.GeometryTooLarge;
    };
    var max_error: f64 = 0;
    for (0..3) |axis| {
        const expected = transform.m[4 * axis + 3] * unit_scale;
        max_error = @max(max_error, @abs(@as(f64, matrix[4 * axis + 3]) - expected));
    }
    for (0..mesh.nv) |i| {
        const point: taxonomy_mod.Point3 = .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
        const scaled: [3]f32 = .{ @floatCast(point[0] * unit_scale), @floatCast(point[1] * unit_scale), @floatCast(point[2] * unit_scale) };
        for (scaled) |component| if (!std.math.isFinite(component)) return error.GeometryTooLarge;
        const ideal = transform.transformVec(point);
        for (0..3) |axis| {
            const row = 4 * axis;
            const translation = matrix[row + 3];
            const actual: f32 = matrix[row] * scaled[0] + matrix[row + 1] * scaled[1] + matrix[row + 2] * scaled[2] + translation;
            if (!std.math.isFinite(actual)) return error.GeometryTooLarge;
            const relative = @as(f64, actual) - @as(f64, translation);
            max_error = @max(max_error, @abs(relative - ideal[axis] * unit_scale));
        }
    }
    if (max_error == 0) return;
    // The remaining render transforms are rigid or a baked translation in the
    // usual path. A conservative linear scale bound also covers other frames.
    const feature = minimumMeshAltitude(mesh) orelse return error.IncompleteGeometry;
    const frame = AffineFrame.init(transform) orelse return error.IncompleteGeometry;
    const x = transform.transformVec(.{ 1, 0, 0 });
    const y = transform.transformVec(.{ 0, 1, 0 });
    const z = transform.transformVec(.{ 0, 0, 1 });
    const maximum = @max(vec.length(x), @max(vec.length(y), vec.length(z)));
    const determinant = @abs(vec.dot(x, vec.cross(y, z)));
    _ = frame;
    if (!std.math.isFinite(maximum) or !std.math.isFinite(determinant) or maximum == 0) return error.IncompleteGeometry;
    const minimum_scale = if (exactSignedAxes(transform)) 1 else determinant / (3 * maximum * maximum);
    if (max_error > feature * minimum_scale * @abs(unit_scale) / 1024) return error.IncompleteGeometry;
}

/// Large coordinates are not necessarily inaccurate: values already aligned
/// to the f32 grid can be exact. Compare against a fresh tessellation shifted
/// near the origin before rejecting such a mesh.
fn worldMeshMatchesRebasedSource(
    file: *IfcFile,
    alloc: std.mem.Allocator,
    openings_index: *const void_graph_mod.OpeningsIndex,
    item: EntityInstance,
    transform: mapping_mod.Mat4,
    host: ?EntityInstance,
    subtract_voids: bool,
    mesh: Mesh,
    quality: ?curve_quality.Resolved,
    issues: ?*const diagnostics.Issues,
) Error!bool {
    const feature = minimumMeshAltitude(mesh) orelse return false;
    var anchor: taxonomy_mod.Point3 = .{ 0, 0, 0 };
    var largest: f64 = 0;
    for (0..mesh.nv) |i| {
        const point: taxonomy_mod.Point3 = .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
        const distance = vec.dot(point, point);
        if (distance > largest) {
            largest = distance;
            anchor = point;
        }
    }
    var shifted = transform;
    shifted.m[3] -= anchor[0];
    shifted.m[7] -= anchor[1];
    shifted.m[11] -= anchor[2];
    var probe_placement = mapping_mod.Mat4.identity();
    probe_placement.m[3] = anchor[0];
    probe_placement.m[7] = anchor[1];
    probe_placement.m[11] = anchor[2];
    var probe_issues: diagnostics.Issues = .{};
    var probe = (mapBodyItemMeshUncached(alloc, openings_index, file, alloc, item, shifted, host, subtract_voids, probe_placement, null, if (issues != null) &probe_issues else null, quality, null, null) catch |err| {
        try errors.propagateResource(err);
        return false;
    }) orelse return false;
    defer probe.deinit();
    probe.validateForExport() catch return false;
    if (mesh.nv != probe.nv or mesh.nt != probe.nt or !std.mem.eql(u32, mesh.tris, probe.tris)) return false;
    if (issues) |original| if (original.bits != probe_issues.bits) return false;
    for (0..mesh.nv) |i| {
        for (0..3) |axis| {
            const expected = @as(f64, mesh.verts[3 * i + axis]) - anchor[axis];
            if (@abs(expected - @as(f64, probe.verts[3 * i + axis])) > feature / 1024) return false;
        }
        const n: taxonomy_mod.Vec3 = .{ mesh.norms[3 * i], mesh.norms[3 * i + 1], mesh.norms[3 * i + 2] };
        const pn: taxonomy_mod.Vec3 = .{ probe.norms[3 * i], probe.norms[3 * i + 1], probe.norms[3 * i + 2] };
        const delta = vec.length(vec.sub(n, pn));
        if (!std.math.isFinite(delta) or delta > 0.01) return false;
    }
    return true;
}

fn isSimilarity(transform: mapping_mod.Mat4) bool {
    var largest: f64 = 0;
    for (0..3) |row| for (0..3) |column| {
        largest = @max(largest, @abs(transform.m[4 * row + column]));
    };
    if (!std.math.isFinite(largest) or largest == 0) return false;
    const x: taxonomy_mod.Vec3 = .{ transform.m[0] / largest, transform.m[4] / largest, transform.m[8] / largest };
    const y: taxonomy_mod.Vec3 = .{ transform.m[1] / largest, transform.m[5] / largest, transform.m[9] / largest };
    const z: taxonomy_mod.Vec3 = .{ transform.m[2] / largest, transform.m[6] / largest, transform.m[10] / largest };
    const xx = vec.dot(x, x);
    const tolerance = 1e-10 * xx;
    return @abs(vec.dot(y, y) - xx) <= tolerance and @abs(vec.dot(z, z) - xx) <= tolerance and
        @abs(vec.dot(x, y)) <= tolerance and @abs(vec.dot(x, z)) <= tolerance and @abs(vec.dot(y, z)) <= tolerance;
}

/// Package profile arcs as `AnalyticExtrude` for STEP B-Rep export. Null when
/// there are no arcs, the sweep is oblique (no cylindrical lateral surface),
/// with allocation failures propagated to the caller.
fn buildAnalyticExtrude(
    mesh_alloc: std.mem.Allocator,
    base_loop: []const taxonomy_mod.Point3,
    dir: taxonomy_mod.Vec3,
    depth: f64,
) std.mem.Allocator.Error!?AnalyticExtrude {
    const edges = (profile_curves_mod.buildProfileEdges(mesh_alloc, base_loop) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    }) orelse return null;
    var has_arc = false;
    for (edges) |e| {
        if (e == .arc) {
            has_arc = true;
            break;
        }
    }
    if (!has_arc) {
        mesh_alloc.free(edges);
        return null;
    }
    const unit_dir = vec.normalize(dir) orelse {
        mesh_alloc.free(edges);
        return null;
    };
    const loop_normal = vec.newellUnitNormal(base_loop) orelse {
        mesh_alloc.free(edges);
        return null;
    };
    if (@abs(@abs(vec.dot(unit_dir, loop_normal)) - 1.0) > 1e-4) {
        mesh_alloc.free(edges);
        return null;
    }
    return .{ .edges = edges, .dir = dir, .depth = depth };
}

// Preserve the established scalar normal field, including finite small sums.
// Source-normal recovery is intentionally deferred; geometry is checked separately.
fn finishFacetedNormals(normals: []f32) error{IncompleteGeometry}!bool {
    @setFloatMode(.strict);
    var used_fallback = false;
    var base: usize = 0;
    while (base < normals.len) : (base += 3) {
        const nx = normals[base];
        const ny = normals[base + 1];
        const nz = normals[base + 2];
        if (!std.math.isFinite(nx) or !std.math.isFinite(ny) or !std.math.isFinite(nz)) return error.IncompleteGeometry;
        const length = @sqrt(nx * nx + ny * ny + nz * nz);
        if (std.math.isFinite(length)) {
            if (length > 1e-12) {
                normals[base] = nx / length;
                normals[base + 1] = ny / length;
                normals[base + 2] = nz / length;
            } else {
                used_fallback = true;
                normals[base] = 0;
                normals[base + 1] = 0;
                normals[base + 2] = 1;
            }
        } else {
            // Existing finite-component length-overflow safeguard, outside
            // exact HEAD finite-length parity. No source-area recovery.
            const scale = @max(@abs(nx), @max(@abs(ny), @abs(nz)));
            const x = @as(f64, nx) / @as(f64, scale);
            const y = @as(f64, ny) / @as(f64, scale);
            const z = @as(f64, nz) / @as(f64, scale);
            const scaled_length = @sqrt(x * x + y * y + z * z);
            normals[base] = @floatCast(x / scaled_length);
            normals[base + 1] = @floatCast(y / scaled_length);
            normals[base + 2] = @floatCast(z / scaled_length);
        }
    }
    return used_fallback;
}

// Shared original scalar cross and authored corner-order f32 accumulation.
// Replay preserves the raw result independently of the finishing policy.
inline fn accumulateFacetedTriangle(p0: taxonomy_mod.Point3, p1: taxonomy_mod.Point3, p2: taxonomy_mod.Point3, out: [3]u32, normals: []f32) void {
    const nx = (p1[1] - p0[1]) * (p2[2] - p0[2]) - (p1[2] - p0[2]) * (p2[1] - p0[1]);
    const ny = (p1[2] - p0[2]) * (p2[0] - p0[0]) - (p1[0] - p0[0]) * (p2[2] - p0[2]);
    const nz = (p1[0] - p0[0]) * (p2[1] - p0[1]) - (p1[1] - p0[1]) * (p2[0] - p0[0]);
    const rounded: [3]f32 = .{ @floatCast(nx), @floatCast(ny), @floatCast(nz) };
    for (out) |index| {
        const base = @as(usize, index) * 3;
        normals[base] += rounded[0];
        normals[base + 1] += rounded[1];
        normals[base + 2] += rounded[2];
    }
}

/// Copy an already-indexed faceted pool directly into exact final mesh arrays,
/// accumulating normals in place. No coordinate hash or growable f32 staging
/// arrays are needed.
fn buildMeshFromIndexedFaceted(
    mesh_alloc: std.mem.Allocator,
    f: taxonomy_mod.Faceted,
    error_out: ?*?absolute.Bound,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    if (error_out) |out| out.* = .{ 0, 0, 0 };
    var valid: usize = 0;
    for (f.tris) |t| {
        if (t[0] < f.verts.len and t[1] < f.verts.len and t[2] < f.verts.len) valid += 1;
    }
    if (valid == 0 or f.verts.len == 0) return null;
    Mesh.checkCounts(f.verts.len, valid) catch return error.GeometryTooLarge;

    const nv: u32 = @intCast(f.verts.len);
    const nt: u32 = @intCast(valid);
    const verts = try mesh_alloc.alloc(f32, f.verts.len * 3);
    errdefer mesh_alloc.free(verts);
    const norms = try mesh_alloc.alloc(f32, f.verts.len * 3);
    errdefer mesh_alloc.free(norms);
    @memset(norms, 0);
    const tris = try mesh_alloc.alloc(u32, valid * 3);
    errdefer mesh_alloc.free(tris);
    var ti: usize = 0;
    for (f.tris) |t| {
        if (t[0] >= f.verts.len or t[1] >= f.verts.len or t[2] >= f.verts.len) continue;
        const p0 = f.verts[t[0]];
        const p1 = f.verts[t[1]];
        const p2 = f.verts[t[2]];
        accumulateFacetedTriangle(p0, p1, p2, t, norms);
        tris[3 * ti + 0] = t[0];
        tris[3 * ti + 1] = t[1];
        tris[3 * ti + 2] = t[2];
        ti += 1;
    }
    const used_fallback = try finishFacetedNormals(norms);

    for (f.verts, 0..) |p, i| {
        verts[3 * i + 0] = @floatCast(p[0]);
        verts[3 * i + 1] = @floatCast(p[1]);
        verts[3 * i + 2] = @floatCast(p[2]);
        if (error_out) |out| try absolute.cast(&out.*.?, p, .{ verts[3 * i], verts[3 * i + 1], verts[3 * i + 2] });
    }

    return .{
        .allocator = mesh_alloc,
        .nv = nv,
        .nt = nt,
        .verts = verts,
        .norms = norms,
        .tris = tris,
        .faceted_normal_fallback = used_fallback,
        .raw_bounds = Mesh.computeRawBounds(verts, nv),
    };
}

// An exporter can round the incident support planes and lines differently
// from their shared topological vertices. Keep those vertices and require
// both the support residual and the f32 cast to fit half the declared budget.
fn retryPlanarBrep(mesh_alloc: std.mem.Allocator, alloc: std.mem.Allocator, file: *const IfcFile, item: EntityInstance, transform: mapping_mod.Mat4, precision: f64, measured: *?absolute.Bound) Error!?Mesh {
    const budget = precision * 0.5;
    const faces = (mapping_mod.advanced_brep.collectPlanar(file, alloc, item, transform, budget) catch |err| {
        try errors.propagateResource(err);
        return null;
    }) orelse return null;
    defer alloc.free(faces.verts);
    defer alloc.free(faces.tris);
    var bound: ?absolute.Bound = null;
    var mesh = (buildMeshFromIndexedFaceted(mesh_alloc, faces, &bound) catch |err| {
        try errors.propagateResource(err);
        return null;
    }) orelse return null;
    if (!absolute.within(bound.?, budget) or !nondegenerateMeshTriangles(mesh) or !closedMeshHasVolume(mesh)) {
        mesh.deinit();
        return null;
    }
    measured.* = bound;
    return mesh;
}

fn facetedWeldCapacity(vertex_count: usize, triangle_count: usize) error{GeometryTooLarge}!u32 {
    Mesh.checkCounts(0, triangle_count) catch return error.GeometryTooLarge;
    const reserve = @min(vertex_count, triangle_count * 3);
    // HashMap capacity is a u32 power of two. Its load-factor expansion must
    // also fit before ensureTotalCapacity can safely accept this reservation.
    // On 32-bit targets, 17 bytes per slot (metadata, [3]u32 key, u32 value)
    // plus the header fit at 2^27 slots, but the next power overflows usize.
    const max_capacity = @as(u64, 1) << (if (@sizeOf(usize) == 4) @as(u6, 27) else 31);
    const max_reserve = (max_capacity * std.hash_map.default_max_load_percentage - 1) / 100;
    if (reserve > max_reserve) return error.GeometryTooLarge;
    return @intCast(reserve);
}

/// 64-bit hash context for exact f32-bit position welding keys; avoids
/// Wyhash's u128 multiply libcalls on wasm32 while spreading all 64 hash bits.
const FastPositionKeyContext = struct {
    pub fn hash(_: @This(), key: [3]u32) u64 {
        const hi = fast_hash.mix64((@as(u64, key[0]) << 32) | key[1]);
        return fast_hash.mix64(hi ^ key[2]);
    }

    pub fn eql(_: @This(), a: [3]u32, b: [3]u32) bool {
        return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
    }
};

/// Weld duplicated faceted corners into a preparation-owned mesh.
fn buildMeshFromFaceted(
    mesh_alloc: std.mem.Allocator,
    alloc: std.mem.Allocator,
    f: taxonomy_mod.Faceted,
    error_out: ?*?absolute.Bound,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    if (f.verts_are_welded) return buildMeshFromIndexedFaceted(mesh_alloc, f, error_out);
    if (error_out) |out| out.* = .{ 0, 0, 0 };
    var valid: usize = 0;
    for (f.tris) |t| {
        if (t[0] < f.verts.len and t[1] < f.verts.len and t[2] < f.verts.len) valid += 1;
    }
    if (valid == 0) return null;
    const reserve = try facetedWeldCapacity(f.verts.len, valid);
    const nt: u32 = @intCast(valid);
    var weld: std.HashMapUnmanaged([3]u32, u32, FastPositionKeyContext, std.hash_map.default_max_load_percentage) = .empty;
    defer weld.deinit(alloc);
    try weld.ensureTotalCapacity(alloc, reserve);
    const tris = try mesh_alloc.alloc(u32, valid * 3);
    errdefer mesh_alloc.free(tris);
    const has_face_map = f.tri_faces.len == f.tris.len and f.source_face_count != 0;
    const tri_faces: []u32 = if (has_face_map) try mesh_alloc.alloc(u32, valid) else &.{};
    errdefer if (tri_faces.len != 0) mesh_alloc.free(tri_faces);

    var stack_remap: [1024]u32 = undefined;
    const heap_remap = if (f.verts.len > stack_remap.len) try alloc.alloc(u32, f.verts.len) else null;
    defer if (heap_remap) |buf| alloc.free(buf);
    const remap = if (heap_remap) |buf| buf else stack_remap[0..f.verts.len];
    const unmapped = std.math.maxInt(u32);
    @memset(remap, unmapped);

    var ti: usize = 0;
    for (f.tris, 0..) |t, src_i| {
        if (t[0] >= f.verts.len or t[1] >= f.verts.len or t[2] >= f.verts.len) continue;
        inline for (0..3) |corner| {
            const source_index = t[corner];
            const cached = remap[source_index];
            if (cached != unmapped) {
                tris[3 * ti + corner] = cached;
            } else {
                const p = f.verts[source_index];
                const q: [3]f32 = .{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) };
                if (error_out) |out| try absolute.cast(&out.*.?, p, q);
                const key: [3]u32 = .{ @bitCast(q[0]), @bitCast(q[1]), @bitCast(q[2]) };
                // Every possible key fits the reservation before this traversal.
                const entry = weld.getOrPutAssumeCapacity(key);
                if (!entry.found_existing) entry.value_ptr.* = weld.count() - 1;
                const mapped = entry.value_ptr.*;
                remap[source_index] = mapped;
                tris[3 * ti + corner] = mapped;
            }
        }
        if (has_face_map) tri_faces[ti] = f.tri_faces[src_i];
        ti += 1;
    }

    const nv = weld.count();
    const norms = try mesh_alloc.alloc(f32, @as(usize, nv) * 3);
    errdefer mesh_alloc.free(norms);
    @memset(norms, 0);
    ti = 0;
    for (f.tris) |t| {
        if (t[0] >= f.verts.len or t[1] >= f.verts.len or t[2] >= f.verts.len) continue;
        accumulateFacetedTriangle(f.verts[t[0]], f.verts[t[1]], f.verts[t[2]], .{ tris[3 * ti], tris[3 * ti + 1], tris[3 * ti + 2] }, norms);
        ti += 1;
    }
    const used_fallback = try finishFacetedNormals(norms);
    const verts = try mesh_alloc.alloc(f32, @as(usize, nv) * 3);
    errdefer mesh_alloc.free(verts);
    var entries = weld.iterator();
    while (entries.next()) |entry| {
        const base = @as(usize, entry.value_ptr.*) * 3;
        for (entry.key_ptr.*, 0..) |bits, axis| verts[base + axis] = @bitCast(bits);
    }
    return .{
        .allocator = mesh_alloc,
        .nv = nv,
        .nt = nt,
        .verts = verts,
        .norms = norms,
        .tris = tris,
        .tri_faces = tri_faces,
        .source_face_count = if (has_face_map) f.source_face_count else 0,
        .faceted_normal_fallback = used_fallback,
        .raw_bounds = Mesh.computeRawBounds(verts, nv),
    };
}

/// Reserve a little stretch for floating-point rotations at every level.
const quality_cache_stretch = 1.0 + 1e-8;

const MapSampling = struct {
    level: u8 = 0,
    stretch: f64 = quality_cache_stretch,
    // Occurrence-specific. Never part of the master or its sampling key.
    precision: ?f64 = null,

    fn fits(self: MapSampling, mesh: Mesh, before: ?absolute.Bound, placement: mapping_mod.Mat4, transform: mapping_mod.Mat4, unit_scale: ?f64) bool {
        if (mesh.faceted_normal_fallback) return false;
        const bound = before orelse return false;
        const scale = unit_scale orelse return false;
        const sf = @import("source_frame.zig");
        const precision = if (self.precision) |p|
            render_rounding.multiply(sf.exact(p), sf.exact(scale)).low
        else
            @import("render_tolerance.zig").displacement_metres;

        // Only the linear part changes when we bake. Translation and the
        // final batch origin are still checked together after placement.
        var linear = mapping_mod.Mat4.mul(placement, transform);
        for (0..3) |row| linear.m[4 * row + 3] = 0;
        var rounded: [16]f32 = undefined;
        for (0..4) |row| for (0..4) |col| {
            rounded[4 * col + row] = @floatCast(linear.m[4 * row + col]);
        };
        var bounds = mesh.raw_bounds orelse Mesh.computeRawBounds(mesh.verts, mesh.nv) orelse return false;
        var placed: absolute.Bound = @splat(0);
        if (scale == 1) {
            absolute.occurrence(&placed, bound, @splat(0), @splat(0), linear, linear, 1) catch return false;
        } else {
            // Predict the same direct binary32 SI upload as the shared table.
            absolute.scaledUpload(&placed, bound, mesh.verts, null, 3, mesh.nv, linear, scale) catch return false;
            for (&bounds) |*v| v.* = @floatCast(@as(f64, v.*) * scale);
        }
        return absolute.within(placed, precision) and
            absolute.finalPreparedWholeBox(bounds, placed, linear, &rounded, scale, @splat(0), precision);
    }
};

/// Keep shear and reflections on the baked path. The emitted f32 basis
/// must also remain finite and invertible for inverse-transpose normals.
fn scaledAxes(matrix: mapping_mod.Mat4) bool {
    var axes = matrix;
    var rounded = matrix;
    for (0..3) |col| {
        const axis = vec.normalize(.{ matrix.m[col], matrix.m[4 + col], matrix.m[8 + col] }) orelse return false;
        for (0..3) |row| {
            axes.m[4 * row + col] = axis[row];
            rounded.m[4 * row + col] = @as(f32, @floatCast(matrix.m[4 * row + col]));
        }
    }
    const frame = AffineFrame.init(rounded) orelse return false;
    return !frame.reflected and axes.isRigid();
}

/// Only measured render consumers can discharge source error after scaling.
/// Flat sources need no new samples. For a perpendicular sweep every curved
/// chord lies in the positioned profile plane, even at the far cap.
fn scaledMapSampling(file: *const IfcFile, item: EntityInstance, world: mapping_mod.Mat4, quality: ?curve_quality.Resolved, crease_normals: bool) ?MapSampling {
    if (!scaledAxes(world) or (crease_normals and !isSimilarity(world))) return null;
    if (isTriangulatedFaceSet(item.type_name) or item.isType("IFCPOLYGONALFACESET") or
        item.isType("IFCTESSELLATEDFACESET") or mapping_mod.isFacetedBrep(item)) return .{};
    if (!item.isType("IFCEXTRUDEDAREASOLID") or invalidSolidPlacement(file, item)) return null;
    const dir = mapping_mod.strictPlacementDirection(file, item, 2, 3, .{ 0, 0, 0 }) orelse return null;
    if (dir[0] != 0 or dir[1] != 0 or @abs(dir[2]) != 1) return null;
    var plane = world;
    if (file.refAt(item, 1)) |position| {
        const basis = mapping_mod.placement3Basis(file, position) orelse return null;
        plane = mapping_mod.Mat4.mul(world, mapping_mod.Mat4.fromBasis(basis));
        if (!scaledAxes(plane)) return null;
    }
    const profile = file.refAt(item, 0) orelse return null;
    if (profile.isType("IFCRECTANGLEPROFILEDEF")) return .{};
    if (profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) {
        const curve = file.refAt(profile, 2) orelse return null;
        if (curve.isType("IFCPOLYLINE")) return .{};
    }
    const q = quality orelse return .{}; // Legacy fixed-angle sampling.
    for (0..3) |row| plane.m[4 * row + 2] = 0;
    const stretch = curve_quality.stretchBound(plane.m) catch return null;
    // Deterministic upper bounds keep sampling independent of worker order.
    // Only group enlarged curves whose entire segment budget we can check.
    // Hollow circles use the outer radius for both rings.
    const circle = profile.isType("IFCCIRCLEPROFILEDEF") or profile.isType("IFCCIRCLEHOLLOWPROFILEDEF");
    if (!circle and !profile.isType("IFCELLIPSEPROFILEDEF")) {
        // Contraction might fit a segment cap that the master exceeds.
        if ((curve_quality.stretchBound(world.m) catch return null) < quality_cache_stretch) return null;
        return if (stretch <= quality_cache_stretch) .{} else null;
    }
    const radius = (profile.valueAt(3) orelse return null).asReal() orelse return null;
    const other = if (circle) radius else (profile.valueAt(4) orelse return null).asReal() orelse return null;
    var sampling: MapSampling = .{};
    while (sampling.stretch < stretch) {
        sampling.stretch *= 2;
        sampling.level += 1;
    }
    // If the upper bound would exceed max_segments, let the exact path
    // decide. A cache optimization must not turn a valid copy into an error.
    const resolved = q.withStretch(sampling.stretch) catch return null;
    _ = resolved.segments(@max(radius, other), std.math.tau, 3) catch return null;
    return sampling;
}

/// Bound the source numbers too: an identity-frame f32 tessellation can drop
/// whole features, so inspecting only the surviving mesh is not sufficient.
/// This includes dimensions and placement parameters, but excludes topology
/// indices: an index is not a coordinate and may be much larger than a mesh.
/// An uncertain or unusually large source simply uses the uncached path.
const CacheSourceNumbers = struct { magnitude: f64, exact_points: bool };

fn cacheSourceNumbers(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance) error{OutOfMemory}!?CacheSourceNumbers {
    const tokenizer = @import("../parser/step_tokenizer.zig");
    var pending: std.ArrayListUnmanaged(u64) = .empty;
    defer pending.deinit(alloc);
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer visited.deinit(alloc);
    try pending.append(alloc, item.id);
    var magnitude: f64 = 0;
    var exact_points = true;
    var number_count: usize = 0;
    while (pending.pop()) |id| {
        if (visited.count() >= 1_000_000) return null;
        const entry = try visited.getOrPut(alloc, id);
        if (entry.found_existing) continue;
        const record: struct { source: []const u8, type_name: []const u8 } = if (file.cursorById(id)) |cursor|
            .{ .source = cursor.record(), .type_name = cursor.typeName() }
        else if (file.byId(id)) |entity|
            .{ .source = entity.source, .type_name = entity.type_name }
        else
            return null;
        if (record.source.len == 0) return null;
        const indices_only = isTriangulatedFaceSet(record.type_name) or
            std.ascii.eqlIgnoreCase(record.type_name, "IFCPOLYGONALFACESET") or
            std.ascii.eqlIgnoreCase(record.type_name, "IFCTESSELLATEDFACESET") or
            std.ascii.startsWithIgnoreCase(record.type_name, "IFCINDEXEDPOLYGONALFACE") or
            std.ascii.eqlIgnoreCase(record.type_name, "IFCINDEXEDPOLYCURVE");
        const point_coordinates = std.ascii.eqlIgnoreCase(record.type_name, "IFCCARTESIANPOINT") or
            std.ascii.eqlIgnoreCase(record.type_name, "IFCCARTESIANPOINTLIST2D") or
            std.ascii.eqlIgnoreCase(record.type_name, "IFCCARTESIANPOINTLIST3D");
        var tokens = tokenizer.LazyTokenizer.init(record.source);
        while (true) {
            const token = tokens.next() catch return null;
            const number: ?f64 = switch (token) {
                .eof => break,
                .ref_ => |raw| blk: {
                    const ref = tokenizer.parseU64Decimal(raw) orelse return null;
                    if (pending.items.len == 1_000_000) return null;
                    try pending.append(alloc, ref);
                    break :blk null;
                },
                .real => |raw| if (indices_only) null else tokenizer.parseFiniteF64(raw) orelse return null,
                .integer => |raw| if (indices_only) null else @as(f64, @floatFromInt(tokenizer.parseI64Decimal(raw) orelse return null)),
                else => null,
            };
            if (number) |value| {
                // Do not let a source certificate consume unbounded scratch.
                if (number_count == 1_000_000) return null;
                number_count += 1;
                magnitude = @max(magnitude, @abs(value));
                if (point_coordinates) {
                    const rounded: f32 = @floatCast(value);
                    if (!std.math.isFinite(rounded) or @as(f64, rounded) != value) exact_points = false;
                }
            }
        }
    }
    return .{ .magnitude = magnitude, .exact_points = exact_points };
}

const max_certified_profile_points = 256;

fn sourceSegmentDistance(a: taxonomy_mod.Point3, b: taxonomy_mod.Point3, c: taxonomy_mod.Point3, d: taxonomy_mod.Point3) f64 {
    const u = vec.sub(b, a);
    const v = vec.sub(d, c);
    const w = vec.sub(a, c);
    const aa = vec.dot(u, u);
    const cc = vec.dot(v, v);
    if (!std.math.isFinite(aa) or !std.math.isFinite(cc) or aa == 0 or cc == 0) return 0;
    const pointDistance = struct {
        fn distance(point: taxonomy_mod.Point3, start: taxonomy_mod.Point3, direction: taxonomy_mod.Vec3, length_squared: f64) f64 {
            const offset = vec.sub(point, start);
            const t = std.math.clamp(vec.dot(offset, direction) / length_squared, 0, 1);
            return vec.length(vec.sub(offset, vec.scale(direction, t)));
        }
    }.distance;
    var distance = @min(
        @min(pointDistance(a, c, v, cc), pointDistance(b, c, v, cc)),
        @min(pointDistance(c, a, u, aa), pointDistance(d, a, u, aa)),
    );

    // Cross products avoid the cancellation in aa*cc - dot(u,v)^2 for
    // nearly parallel edges. The closest pair is either interior to both
    // segments or includes an endpoint.
    const normal = vec.cross(u, v);
    const denominator = vec.dot(normal, normal);
    const scale = aa * cc;
    if (!std.math.isFinite(denominator) or !std.math.isFinite(scale)) return 0;
    const parallel_limit = 64 * std.math.floatEps(f64);
    if (denominator <= parallel_limit * parallel_limit * scale) {
        // If the projections overlap, the distance between infinite lines is a
        // conservative lower bound even when the directions are indistinct at
        // f64 precision. Disjoint parallel segments use the endpoint distance.
        const c_projection = vec.dot(vec.sub(c, a), u) / aa;
        const d_projection = vec.dot(vec.sub(d, a), u) / aa;
        if (@max(c_projection, d_projection) >= 0 and @min(c_projection, d_projection) <= 1) {
            distance = @min(distance, vec.length(vec.cross(w, u)) / @sqrt(aa));
        }
    } else {
        const s = vec.dot(vec.cross(v, w), normal) / denominator;
        const t = vec.dot(vec.cross(u, w), normal) / denominator;
        if (s >= 0 and s <= 1 and t >= 0 and t <= 1) {
            distance = @min(distance, vec.length(vec.sub(vec.add(w, vec.scale(u, s)), vec.scale(v, t))));
        }
    }
    if (!std.math.isFinite(distance)) return 0;
    // Never certify a feature based on the last few bits of the f64 distance.
    const extent = @max(@sqrt(aa), @max(@sqrt(cc), vec.length(w)));
    return @max(0, distance - 64 * std.math.floatEps(f64) * @max(1, extent));
}

fn sourceRingFeature(alloc: std.mem.Allocator, points: []const taxonomy_mod.Point3, transform: mapping_mod.Mat4) error{OutOfMemory}!?f64 {
    // For finely sampled profiles, bound the closest non-adjacent edges with
    // an interval sweep instead of rejecting the profile at the stack limit.
    // The comparison limit keeps pathological, highly overlapping rings from
    // spending unbounded time on a cache certificate.
    if (points.len < 3 or points.len > 8192) return null;
    var small_points: [max_certified_profile_points]taxonomy_mod.Point3 = undefined;
    const local = if (points.len <= small_points.len) small_points[0..points.len] else try alloc.alloc(taxonomy_mod.Point3, points.len);
    defer if (points.len > small_points.len) alloc.free(local);
    var small_segments: [max_certified_profile_points]ProfileEdgeInterval = undefined;
    const segments = if (points.len <= small_segments.len) small_segments[0..points.len] else try alloc.alloc(ProfileEdgeInterval, points.len);
    defer if (points.len > small_segments.len) alloc.free(segments);
    var low: [3]f64 = @splat(std.math.inf(f64));
    var high: [3]f64 = @splat(-std.math.inf(f64));
    for (points, 0..) |point, i| {
        local[i] = transform.transformVec(vec.sub(point, points[0]));
        for (local[i], 0..) |coordinate, axis| {
            if (!std.math.isFinite(coordinate)) return null;
            low[axis] = @min(low[axis], coordinate);
            high[axis] = @max(high[axis], coordinate);
        }
    }
    var axis: usize = 0;
    if (high[1] - low[1] > high[axis] - low[axis]) axis = 1;
    if (high[2] - low[2] > high[axis] - low[axis]) axis = 2;
    var feature = std.math.inf(f64);
    for (0..points.len) |i| {
        const length = vec.length(vec.sub(local[(i + 1) % points.len], local[i]));
        if (!std.math.isFinite(length) or length <= 0) return null;
        feature = @min(feature, length);
        segments[i] = .{ .index = i, .low = @min(local[i][axis], local[(i + 1) % points.len][axis]), .high = @max(local[i][axis], local[(i + 1) % points.len][axis]) };
    }
    ProfileEdgeInterval.sort(segments);
    var comparisons: usize = 0;
    for (segments, 0..) |segment, i| {
        for (segments[i + 1 ..]) |other| {
            if (other.low - segment.high > feature) break;
            const a = segment.index;
            const b = other.index;
            if ((a + 1) % points.len == b or (b + 1) % points.len == a) continue;
            comparisons += 1;
            if (comparisons > 1_000_000) return null;
            const a0 = local[a];
            const a1 = local[(a + 1) % points.len];
            const b0 = local[b];
            const b1 = local[(b + 1) % points.len];
            var separated = false;
            for (0..3) |dimension| {
                if (@min(a0[dimension], a1[dimension]) - @max(b0[dimension], b1[dimension]) > feature or
                    @min(b0[dimension], b1[dimension]) - @max(a0[dimension], a1[dimension]) > feature) separated = true;
            }
            if (separated) continue;
            const distance = sourceSegmentDistance(a0, a1, b0, b1);
            if (!std.math.isFinite(distance) or distance <= 0) return null;
            feature = @min(feature, distance);
        }
    }
    return feature;
}

fn sourceLoopsFeature(alloc: std.mem.Allocator, outer: []const taxonomy_mod.Point3, inner: []const []const taxonomy_mod.Point3, transform: mapping_mod.Mat4) error{OutOfMemory}!?f64 {
    var count = outer.len;
    for (inner) |loop| count = std.math.add(usize, count, loop.len) catch return null;
    if (count > 8192) return null;
    var feature = (try sourceRingFeature(alloc, outer, transform)) orelse return null;
    for (inner) |loop| {
        feature = @min(feature, (try sourceRingFeature(alloc, loop, transform)) orelse return null);
    }
    if (inner.len == 0) return feature;

    // Only pairs of edges from different rings can reduce the feature found
    // above. Sweep their widest-coordinate intervals, with a bounded amount
    // of work for pathological overlaps.
    const Segment = struct { a: taxonomy_mod.Point3, b: taxonomy_mod.Point3, ring: usize, low: f64 = 0, high: f64 = 0 };
    var small_segments: [max_certified_profile_points]Segment = undefined;
    const segments = if (count <= small_segments.len) small_segments[0..count] else try alloc.alloc(Segment, count);
    defer if (count > small_segments.len) alloc.free(segments);
    var low: [3]f64 = @splat(std.math.inf(f64));
    var high: [3]f64 = @splat(-std.math.inf(f64));
    var next: usize = 0;
    for (0..inner.len + 1) |ring| {
        const points = if (ring == 0) outer else inner[ring - 1];
        for (points, 0..) |point, i| {
            const a = transform.transformVec(vec.sub(point, outer[0]));
            const b = transform.transformVec(vec.sub(points[(i + 1) % points.len], outer[0]));
            for (0..3) |axis| {
                if (!std.math.isFinite(a[axis]) or !std.math.isFinite(b[axis])) return null;
                low[axis] = @min(low[axis], @min(a[axis], b[axis]));
                high[axis] = @max(high[axis], @max(a[axis], b[axis]));
            }
            segments[next] = .{ .a = a, .b = b, .ring = ring };
            next += 1;
        }
    }
    var axis: usize = 0;
    if (high[1] - low[1] > high[axis] - low[axis]) axis = 1;
    if (high[2] - low[2] > high[axis] - low[axis]) axis = 2;
    for (segments) |*segment| {
        segment.low = @min(segment.a[axis], segment.b[axis]);
        segment.high = @max(segment.a[axis], segment.b[axis]);
    }
    std.sort.pdq(Segment, segments, {}, struct {
        fn less(_: void, a: Segment, b: Segment) bool {
            return a.low < b.low;
        }
    }.less);
    var comparisons: usize = 0;
    for (segments, 0..) |segment, i| {
        for (segments[i + 1 ..]) |other| {
            if (other.low - segment.high > feature) break;
            comparisons += 1;
            if (comparisons > 1_000_000) return null;
            if (segment.ring == other.ring) continue;
            var separated = false;
            for (0..3) |dimension| {
                if (@min(segment.a[dimension], segment.b[dimension]) - @max(other.a[dimension], other.b[dimension]) > feature or
                    @min(other.a[dimension], other.b[dimension]) - @max(segment.a[dimension], segment.b[dimension]) > feature) separated = true;
            }
            if (separated) continue;
            const distance = sourceSegmentDistance(segment.a, segment.b, other.a, other.b);
            if (!std.math.isFinite(distance) or distance <= 0) return null;
            feature = @min(feature, distance);
        }
    }
    return feature;
}

fn sourceExtrudeFeature(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, transform: mapping_mod.Mat4, quality: ?curve_quality.Resolved) Error!?f64 {
    var issues: diagnostics.Issues = .{};
    if (hasVoidedProfile(file, item)) {
        const mapped = (mapping_mod.mapExtrudedWithVoidsWithQuality(file, alloc, item, &issues, quality) catch |err| {
            try errors.propagateResource(err);
            return null;
        }) orelse return null;
        defer mapped.deinit(alloc);
        if (issues.incomplete()) return null;
        var feature = (try sourceLoopsFeature(alloc, mapped.outer_loop, mapped.inner_loops, transform)) orelse return null;
        const unit = vec.normalize(mapped.dir) orelse return null;
        const normal = vec.newellUnitNormal(mapped.outer_loop) orelse return null;
        const frame = AffineFrame.init(transform) orelse return null;
        const mapped_normal = frame.normal(normal) orelse return null;
        const height = @abs(vec.dot(mapped_normal, transform.transformVec(vec.scale(unit, mapped.depth))));
        if (!std.math.isFinite(height) or height <= 0) return null;
        feature = @min(feature, height);
        return feature;
    }
    const node = (mapping_mod.mapExtrudedAreaSolidWithQuality(file, alloc, item, &issues, quality) catch |err| {
        try errors.propagateResource(err);
        return null;
    }) orelse return null;
    if (node != .extrude) return null;
    const ex = node.extrude;
    defer alloc.free(ex.base_loop);
    if (issues.incomplete()) return null;
    var feature = (try sourceRingFeature(alloc, ex.base_loop, transform)) orelse return null;
    const unit = vec.normalize(ex.dir) orelse return null;
    const normal = vec.newellUnitNormal(ex.base_loop) orelse return null;
    const frame = AffineFrame.init(transform) orelse return null;
    const mapped_normal = frame.normal(normal) orelse return null;
    const height = @abs(vec.dot(mapped_normal, transform.transformVec(vec.scale(unit, ex.depth))));
    if (!std.math.isFinite(height) or height <= 0) return null;
    feature = @min(feature, height);
    return feature;
}

fn triangleRoundingPreserved(source: [3]taxonomy_mod.Point3, rounded: [3]taxonomy_mod.Point3) bool {
    var original_edges: [3]taxonomy_mod.Vec3 = undefined;
    var rounded_edges: [3]taxonomy_mod.Vec3 = undefined;
    for (0..3) |edge| {
        const next = (edge + 1) % 3;
        original_edges[edge] = vec.sub(source[next], source[edge]);
        rounded_edges[edge] = vec.sub(rounded[next], rounded[edge]);
        const length = vec.length(original_edges[edge]);
        if (!std.math.isFinite(length) or length == 0 or vec.length(vec.sub(rounded_edges[edge], original_edges[edge])) > length / 1024) return false;
    }
    const original_normal = vec.cross(original_edges[0], original_edges[1]);
    const rounded_normal = vec.cross(rounded_edges[0], rounded_edges[1]);
    const area = vec.length(original_normal);
    return std.math.isFinite(area) and area > 0 and vec.length(vec.sub(rounded_normal, original_normal)) <= area / 1024;
}

/// Validate rounded triangle edges and area when a global rounding bound is
/// inconclusive. The source vertices use the tessellator's interleaved
/// base/top order; all vertices must survive compaction in that order.
fn extrudeMeshRoundingPreserved(alloc: std.mem.Allocator, outer: []const taxonomy_mod.Point3, inner: []const []const taxonomy_mod.Point3, sweep: taxonomy_mod.Vec3, transform: mapping_mod.Mat4, mesh: Mesh) error{OutOfMemory}!bool {
    const expected = try alloc.alloc(taxonomy_mod.Point3, mesh.nv);
    defer alloc.free(expected);
    var vertex: usize = 0;
    for (0..inner.len + 1) |ring| {
        const points = if (ring == 0) outer else inner[ring - 1];
        for (points) |point| for ([_]taxonomy_mod.Point3{ point, vec.add(point, sweep) }) |p| {
            if (vertex >= expected.len) return false;
            expected[vertex] = transform.transformPoint(p);
            for (expected[vertex], 0..) |coordinate, axis| {
                const rounded: f32 = @floatCast(coordinate);
                if (!std.math.isFinite(rounded) or mesh.verts[3 * vertex + axis] != rounded) return false;
            }
            vertex += 1;
        };
    }
    if (vertex != expected.len) return false;
    var index: usize = 0;
    while (index + 2 < mesh.tris.len) : (index += 3) {
        var source: [3]taxonomy_mod.Point3 = undefined;
        var rounded: [3]taxonomy_mod.Point3 = undefined;
        for (0..3) |corner| {
            const id: usize = mesh.tris[index + corner];
            if (id >= expected.len) return false;
            source[corner] = expected[id];
            rounded[corner] = .{ mesh.verts[3 * id], mesh.verts[3 * id + 1], mesh.verts[3 * id + 2] };
        }
        if (!triangleRoundingPreserved(source, rounded)) return false;
    }
    return true;
}

/// Compare f64 profile and sweep endpoints to their f32 output and require the
/// expected vertex and triangle counts. Topology relies on the tessellator and
/// on the profile checks performed before this certificate.
fn sourceExtrudeOutputAccurate(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, transform: mapping_mod.Mat4, mesh: Mesh, quality: ?curve_quality.Resolved) Error!?bool {
    if (!item.isType("IFCEXTRUDEDAREASOLID")) return null;
    if (hasVoidedProfile(file, item)) {
        var issues: diagnostics.Issues = .{};
        const mapped = (mapping_mod.mapExtrudedWithVoidsWithQuality(file, alloc, item, &issues, quality) catch |err| {
            try errors.propagateResource(err);
            return null;
        }) orelse return null;
        defer mapped.deinit(alloc);
        if (issues.incomplete()) return null;
        var point_count = mapped.outer_loop.len;
        for (mapped.inner_loops) |loop| point_count = std.math.add(usize, point_count, loop.len) catch return null;
        const sides_and_caps = std.math.mul(usize, point_count, 4) catch return null;
        const holes = std.math.mul(usize, mapped.inner_loops.len, 4) catch return null;
        const expected_tris = std.math.sub(usize, std.math.add(usize, sides_and_caps, holes) catch return null, 4) catch return null;
        if (mesh.nt != expected_tris) return null;
        const expected_vertices = std.math.mul(usize, point_count, 2) catch return null;
        if (mesh.nv != expected_vertices) return false;
        const feature = minimumMeshAltitude(mesh) orelse return false;
        const unit = vec.normalize(mapped.dir) orelse return null;
        const sweep = vec.scale(unit, mapped.depth);
        var max_error: f64 = 0;
        var vertex: usize = 0;
        for (0..mapped.inner_loops.len + 1) |ring| {
            const points = if (ring == 0) mapped.outer_loop else mapped.inner_loops[ring - 1];
            for (points) |point| for ([_]taxonomy_mod.Point3{ point, vec.add(point, sweep) }) |p| {
                for (transform.transformPoint(p), 0..) |coordinate, axis| {
                    const rounded: f32 = @floatCast(coordinate);
                    if (!std.math.isFinite(rounded)) return false;
                    if (mesh.verts[3 * vertex + axis] != rounded) return false;
                    max_error = @max(max_error, @abs(coordinate - @as(f64, rounded)));
                }
                vertex += 1;
            };
        }
        // Both rings and the gap between them were checked before the mesh was
        // built. When the global bound is inconclusive, check each triangle's
        // actual change rather than comparing unrelated coordinate errors.
        if (max_error <= feature / 1024) return true;
        return try extrudeMeshRoundingPreserved(alloc, mapped.outer_loop, mapped.inner_loops, sweep, transform, mesh);
    }
    var issues: diagnostics.Issues = .{};
    const node = (mapping_mod.mapExtrudedAreaSolidWithQuality(file, alloc, item, &issues, quality) catch |err| {
        try errors.propagateResource(err);
        return null;
    }) orelse return null;
    if (node != .extrude) return null;
    const ex = node.extrude;
    defer alloc.free(ex.base_loop);
    if (issues.incomplete()) return null;
    const feature = @min((try sourceRingFeature(alloc, ex.base_loop, transform)) orelse return null, minimumMeshAltitude(mesh) orelse return false);
    const expected_tris = std.math.sub(usize, std.math.mul(usize, ex.base_loop.len, 4) catch return null, 4) catch return null;
    if (mesh.nt != expected_tris) return false;
    const unit = vec.normalize(ex.dir) orelse return null;
    const sweep = vec.scale(unit, ex.depth);
    var max_error: f64 = 0;
    for (ex.base_loop) |point| {
        for ([_]taxonomy_mod.Point3{ point, vec.add(point, sweep) }) |p| {
            const transformed = transform.transformPoint(p);
            for (transformed) |coordinate| {
                const rounded: f32 = @floatCast(coordinate);
                if (!std.math.isFinite(rounded)) return false;
                max_error = @max(max_error, @abs(coordinate - @as(f64, rounded)));
            }
        }
    }
    if (max_error <= feature / 1024) return true;
    return try extrudeMeshRoundingPreserved(alloc, ex.base_loop, &.{}, sweep, transform, mesh);
}

fn sourceTriangleFeature(points: []const taxonomy_mod.Point3, indices: [3]u32, pn_indices: ?[]const u32, transform: mapping_mod.Mat4) ?f64 {
    var source: [3]taxonomy_mod.Point3 = undefined;
    var rounded: [3]taxonomy_mod.Point3 = undefined;
    var max_error: f64 = 0;
    for (indices, 0..) |one_based, i| {
        if (one_based == 0) return null;
        var index: usize = one_based - 1;
        if (pn_indices) |mapping_indices| {
            if (index >= mapping_indices.len or mapping_indices[index] == 0) return null;
            index = mapping_indices[index] - 1;
        }
        if (index >= points.len) return null;
        source[i] = transform.transformPoint(points[index]);
        for (0..3) |axis| {
            const value: f32 = @floatCast(source[i][axis]);
            if (!std.math.isFinite(value)) return null;
            rounded[i][axis] = value;
            max_error = @max(max_error, @abs(@as(f64, value) - source[i][axis]));
        }
    }
    const ab = vec.sub(source[1], source[0]);
    const ac = vec.sub(source[2], source[0]);
    const bc = vec.sub(source[2], source[1]);
    const normal = vec.cross(ab, ac);
    const longest = @sqrt(@max(vec.dot(ab, ab), @max(vec.dot(ac, ac), vec.dot(bc, bc))));
    const area = vec.length(normal);
    const rounded_normal = vec.cross(vec.sub(rounded[1], rounded[0]), vec.sub(rounded[2], rounded[0]));
    if (!std.math.isFinite(area) or !std.math.isFinite(longest) or longest == 0 or area == 0 or vec.dot(normal, rounded_normal) <= 0) return null;
    const feature = area / longest;
    if (max_error > feature / 1024) return null;
    return feature;
}

/// Validate indexed triangles against their original f64 points, before the
/// facet collector welds or rounds them. Unrecognized or malformed index
/// forms decline certification and use the uncached path.
fn sourceTriangulatedFeature(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, transform: mapping_mod.Mat4) Error!?f64 {
    const point_id = if (file.cursorById(item.id)) |cursor| cursor.refAt(0) orelse return null else item.refIdAt(0) orelse return null;
    var points: std.ArrayListUnmanaged(taxonomy_mod.Point3) = .empty;
    defer points.deinit(alloc);
    if (file.cursorById(point_id)) |cursor| {
        var iterator = cursor.cartesianPointList3DCoordinates() orelse return null;
        while (iterator.next()) |point| {
            if (points.items.len == 333_333) return null;
            try points.append(alloc, point);
        }
        if (iterator.discarded) return null;
    } else {
        const entity = file.byId(point_id) orelse return null;
        const rows = entity.listAt(0) orelse return null;
        if (rows.len > 333_333) return null;
        for (rows) |row| {
            const values = row.value.asList() orelse return null;
            if (values.len != 3) return null;
            var point: taxonomy_mod.Point3 = undefined;
            for (values, 0..) |value, axis| point[axis] = value.value.asReal() orelse return null;
            try points.append(alloc, point);
        }
    }
    var triangles: std.ArrayListUnmanaged([3]u32) = .empty;
    defer triangles.deinit(alloc);
    var pn_indices: std.ArrayListUnmanaged(u32) = .empty;
    defer pn_indices.deinit(alloc);
    var has_pn_indices = false;
    if (file.cursorById(item.id)) |cursor| {
        var iterator = cursor.triangulatedFaceCoordIndices() orelse return null;
        while (iterator.next()) |triangle| try triangles.append(alloc, triangle);
        if (iterator.discarded) return null;
        if (iterator.followingIndexList()) |raw| {
            has_pn_indices = true;
            var indices = raw;
            while (indices.next()) |index| try pn_indices.append(alloc, index);
            if (indices.discarded) return null;
        } else if (cursor.attribute(4)) |value| {
            if (value.kind != .omitted) return null;
        }
    } else {
        const rows = item.listAt(3) orelse return null;
        for (rows) |row| {
            const values = row.value.asList() orelse return null;
            if (values.len != 3) return null;
            var triangle: [3]u32 = undefined;
            for (values, 0..) |value, i| {
                const index = switch (value.value) {
                    .integer => |n| n,
                    else => return null,
                };
                if (index <= 0 or index > std.math.maxInt(u32)) return null;
                triangle[i] = @intCast(index);
            }
            try triangles.append(alloc, triangle);
        }
        if (item.listAt(4)) |values| {
            has_pn_indices = true;
            for (values) |value| {
                const index = switch (value.value) {
                    .integer => |n| n,
                    else => return null,
                };
                if (index <= 0 or index > std.math.maxInt(u32)) return null;
                try pn_indices.append(alloc, @intCast(index));
            }
        } else if (item.valueAt(4)) |value| {
            if (value != .omitted) return null;
        }
    }
    if (triangles.items.len == 0) return null;
    const indices: ?[]const u32 = if (has_pn_indices) pn_indices.items else null;
    var feature = std.math.inf(f64);
    for (triangles.items) |triangle| feature = @min(feature, sourceTriangleFeature(points.items, triangle, indices, transform) orelse return null);
    return feature;
}

fn sourceCsgPrimitiveFeature(file: *const IfcFile, item: EntityInstance, shape: primitives.Kind, transform: mapping_mod.Mat4, quality: ?curve_quality.Resolved) ?f64 {
    const pos = additionalPosition(file, item, false) orelse return null;
    const combined = mapping_mod.Mat4.mul(transform, pos);
    _ = AffineFrame.init(combined) orelse return null;
    const min_scale: f64 = if (combined.isRigid()) 1.0 else blk: {
        const x_axis = combined.transformVec(.{ 1, 0, 0 });
        const y_axis = combined.transformVec(.{ 0, 1, 0 });
        const z_axis = combined.transformVec(.{ 0, 0, 1 });
        const max_axis = @max(vec.length(x_axis), @max(vec.length(y_axis), vec.length(z_axis)));
        const det = @abs(vec.dot(x_axis, vec.cross(y_axis, z_axis)));
        if (!std.math.isFinite(max_axis) or !std.math.isFinite(det) or max_axis == 0 or det == 0) return null;
        break :blk det / (3.0 * max_axis * max_axis);
    };
    const rectangular = shape == .block or shape == .pyramid;
    const x = primitives.dimension(item, 1) catch return null;
    const y = if (shape == .sphere) x else (primitives.dimension(item, 2) catch return null);
    const height = if (rectangular) (primitives.dimension(item, 3) catch return null) else x;
    const radius = y;
    const local_quality = transformedQuality(quality, mapping_mod.Mat4.identity(), combined, null) catch return null;
    const local_feature: f64 = switch (shape) {
        .block, .pyramid => @min(x, @min(y, height)),
        .cylinder, .cone => blk: {
            const n = mapping_mod.qualitySampleCount(local_quality, radius, 2 * std.math.pi, 12) catch return null;
            if (n < 3) return null;
            const chord = 2.0 * radius * @sin(std.math.pi / @as(f64, @floatFromInt(n)));
            break :blk @min(height, chord);
        },
        .sphere => blk: {
            const n = mapping_mod.qualitySampleCount(local_quality, radius, 2 * std.math.pi, 16) catch return null;
            if (n < 3) return null;
            const rings = @max(n / 2 + (n & 1), 8) - 1;
            const d_lat = std.math.pi / @as(f64, @floatFromInt(rings + 1));
            const meridional = 2.0 * radius * @sin(d_lat * 0.5);
            const polar_ring = 2.0 * (radius * @sin(d_lat)) * @sin(std.math.pi / @as(f64, @floatFromInt(n)));
            break :blk @min(meridional, polar_ring);
        },
    };
    const feature = local_feature * min_scale;
    return if (std.math.isFinite(feature) and feature > 0) feature else null;
}

fn sourceGeometryFeature(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, transform: mapping_mod.Mat4, quality: ?curve_quality.Resolved, exact_points: bool) Error!?f64 {
    if (item.isType("IFCEXTRUDEDAREASOLID")) return sourceExtrudeFeature(file, alloc, item, transform, quality);
    if (primitives.kind(item)) |shape| return sourceCsgPrimitiveFeature(file, item, shape, transform, quality);
    if (item.isType("IFCCSGSOLID")) {
        const root = file.refAt(item, 0) orelse return null;
        if (primitives.kind(root)) |shape| return sourceCsgPrimitiveFeature(file, root, shape, transform, quality);
        if (root.isType("IFCBOOLEANRESULT") or root.isType("IFCBOOLEANCLIPPINGRESULT")) {
            return sourceGeometryFeature(file, alloc, root, transform, quality, exact_points);
        }
        return null;
    }
    if (item.isType("IFCREVOLVEDAREASOLID")) {
        var issues: diagnostics.Issues = .{};
        const mapped = (mapping_mod.mapRevolvedAreaSolidWithQuality(file, alloc, item, &issues, quality) catch |err| {
            try errors.propagateResource(err);
            return null;
        }) orelse return null;
        defer mapped.deinit(alloc);
        if (issues.incomplete()) return null;
        var feature = (try sourceLoopsFeature(alloc, mapped.base_loop, mapped.inner_loops, transform)) orelse return null;
        const axis = vec.normalize(transform.transformVec(mapped.axis_dir)) orelse return null;
        var has_radius = false;
        for (0..1 + mapped.inner_loops.len) |ring| for (if (ring == 0) mapped.base_loop else mapped.inner_loops[ring - 1]) |point| {
            const radial = transform.transformVec(vec.sub(point, mapped.axis_pt));
            const radius = vec.length(vec.cross(radial, axis));
            if (!std.math.isFinite(radius)) return null;
            if (radius > 0) {
                has_radius = true;
                feature = @min(feature, radius * @min(@abs(mapped.angle), 1));
            }
        };
        return if (has_radius) feature else null;
    }
    if (mapping_mod.isSweptDisk(item)) {
        var issues: diagnostics.Issues = .{};
        const sweep = mapping_mod.mapStraightSweptDisk(file, item, &issues) orelse return null;
        // A non-discontinuous composite straight directrix has explicit
        // bounded fallback geometry but an invalid-geometry diagnostic. Its
        // dimensions can still be checked for a reusable partial mesh; the
        // cached issue remains attached to every occurrence.
        if (issues.incomplete() and issues.bits != (@as(u32, 1) << @backingInt(diagnostics.Reason.invalid_geometry))) return null;
        var feature = @min(sweep.radius, sweep.depth);
        if (sweep.inner_radius) |inner| feature = @min(feature, sweep.radius - inner);
        // This certificate is used for rigid masters; non-rigid render frames
        // fall back if the transform cannot preserve the same feature bound.
        if (!transform.isRigid()) return null;
        return if (std.math.isFinite(feature) and feature > 0) feature else null;
    }
    const faceted = mapping_mod.isFacetedBrep(item) or item.isType("IFCSHELLBASEDSURFACEMODEL") or
        item.isType("IFCFACEBASEDSURFACEMODEL") or item.isType("IFCPOLYGONALFACESET") or
        isTriangulatedFaceSet(item.type_name) or item.isType("IFCTESSELLATEDFACESET");
    if (faceted) {
        if (exact_points and transform.isIdentity()) return std.math.inf(f64);
        if (isTriangulatedFaceSet(item.type_name)) return sourceTriangulatedFeature(file, alloc, item, transform);
        return null;
    }
    if (item.isType("IFCBOOLEANRESULT") or item.isType("IFCBOOLEANCLIPPINGRESULT")) {
        const operator = item.enumAt(0) orelse return null;
        const first = file.refAt(item, 1) orelse return null;
        const second = file.refAt(item, 2) orelse return null;
        if (!std.ascii.eqlIgnoreCase(operator, ".DIFFERENCE.") or !first.isType("IFCEXTRUDEDAREASOLID") or
            hasVoidedProfile(file, first) or !second.isType("IFCHALFSPACESOLID")) return null;
        var feature = (try sourceExtrudeFeature(file, alloc, first, transform, quality)) orelse return null;
        var issues: diagnostics.Issues = .{};
        const node = (mapping_mod.mapExtrudedAreaSolidWithQuality(file, alloc, first, &issues, quality) catch |err| {
            try errors.propagateResource(err);
            return null;
        }) orelse return null;
        if (node != .extrude) return null;
        const ex = node.extrude;
        defer alloc.free(ex.base_loop);
        const plane = mapping_mod.mapHalfSpaceSolidReported(file, second, &issues) orelse return null;
        if (issues.incomplete()) return null;
        const frame = AffineFrame.init(transform) orelse return null;
        const normal = frame.normal(plane.normal) orelse return null;
        const unit = vec.normalize(ex.dir) orelse return null;
        const sweep = vec.scale(unit, ex.depth);
        for (ex.base_loop) |point| {
            for ([_]taxonomy_mod.Point3{ point, vec.add(point, sweep) }) |p| {
                const distance = @abs(vec.dot(normal, transform.transformVec(vec.sub(p, plane.origin))));
                if (!std.math.isFinite(distance)) return null;
                if (distance > 0) feature = @min(feature, distance);
            }
        }
        return feature;
    }
    // Unknown, composite, or unanalysable source kinds never certify a master.
    return null;
}

/// The surviving mesh and the original f64 source must both have enough
/// resolution. Independent scalar dimensions are not treated as a feature.
fn cacheMasterFeature(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, transform: mapping_mod.Mat4, mesh: Mesh, quality: ?curve_quality.Resolved) Error!?f64 {
    const source = (try cacheSourceNumbers(file, alloc, item)) orelse return null;
    mesh.validateForExport() catch return null;
    const altitude = minimumMeshAltitude(mesh) orelse return null;
    if (closedSolidItem(file, item) and !closedMeshHasVolume(mesh)) return null;
    var mesh_magnitude: f64 = 0;
    for (mesh.verts) |coordinate| {
        mesh_magnitude = @max(mesh_magnitude, @abs(@as(f64, coordinate)));
    }
    const source_feature = (try sourceGeometryFeature(file, alloc, item, transform, quality, source.exact_points)) orelse return null;
    const feature = @min(altitude, source_feature);
    if (!std.math.isFinite(source.magnitude) or !std.math.isFinite(mesh_magnitude) or feature <= 0) return null;
    // When `transform` shifts the solid into a localized frame in f64 before
    // binary32 storage, f32 quantization scales with `mesh_magnitude`, while
    // `source.magnitude` contributes only f64 cancellation rounding.
    const rounding_bound = if (transform.isIdentity())
        4 * std.math.floatEps(f32) * @max(source.magnitude, mesh_magnitude)
    else
        4 * std.math.floatEps(f32) * mesh_magnitude + 4 * std.math.floatEps(f64) * source.magnitude;
    if (rounding_bound > feature / 256) {
        // A magnitude-only bound is too pessimistic for finely sampled curves.
        // An extrusion can instead prove its actual endpoint rounding and
        // expected topology; the shifted-mesh comparison still follows below.
        const accurate = (try sourceExtrudeOutputAccurate(file, alloc, item, transform, mesh, quality)) orelse return null;
        if (!accurate) return null;
    }
    return feature;
}

/// A small depth must not make harmless rounding in a much wider profile
/// inconclusive. Compare per-axis displacement and local triangle changes;
/// the caller must validate the probe's source profile and matching topology.
fn shiftedExtrudeMeshPreserved(mesh: Mesh, shifted: Mesh, anchor: taxonomy_mod.Point3) bool {
    var low: taxonomy_mod.Point3 = @splat(std.math.inf(f64));
    var high: taxonomy_mod.Point3 = @splat(-std.math.inf(f64));
    var error_by_axis: taxonomy_mod.Point3 = @splat(0);
    for (0..mesh.nv) |vertex| {
        for (0..3) |axis| {
            const value: f64 = mesh.verts[3 * vertex + axis];
            low[axis] = @min(low[axis], value);
            high[axis] = @max(high[axis], value);
            error_by_axis[axis] = @max(error_by_axis[axis], @abs(value - anchor[axis] - @as(f64, shifted.verts[3 * vertex + axis])));
        }
    }
    var minimum_span = std.math.inf(f64);
    for (0..3) |axis| {
        const span = high[axis] - low[axis];
        if (span > 0) minimum_span = @min(minimum_span, span);
    }
    if (!std.math.isFinite(minimum_span)) return false;
    for (0..3) |axis| {
        const span = high[axis] - low[axis];
        if (error_by_axis[axis] > (if (span > 0) span else minimum_span) / 1024) return false;
    }
    var index: usize = 0;
    while (index + 2 < mesh.tris.len) : (index += 3) {
        var original: [3]taxonomy_mod.Point3 = undefined;
        var rounded: [3]taxonomy_mod.Point3 = undefined;
        for (0..3) |corner| {
            const id: usize = mesh.tris[index + corner];
            original[corner] = .{ mesh.verts[3 * id], mesh.verts[3 * id + 1], mesh.verts[3 * id + 2] };
            rounded[corner] = .{ shifted.verts[3 * id], shifted.verts[3 * id + 1], shifted.verts[3 * id + 2] };
        }
        if (!triangleRoundingPreserved(original, rounded)) return false;
    }
    return true;
}

/// A second tessellation in a translated frame catches topology and normal
/// changes caused by rounding before the source coordinates were localized.
/// It runs once per cached master, and before retaining a non-rigid map's
/// translation. Both paths fall back to mapping the original f64 source.
fn certifyLocalMesh(file: *const IfcFile, alloc: std.mem.Allocator, item: EntityInstance, frame: mapping_mod.Mat4, placement: mapping_mod.Mat4, mesh: Mesh, quality: ?curve_quality.Resolved, issues: ?*const diagnostics.Issues, measured: bool) Error!bool {
    if (measured and ordinaryFacetedItem(item)) {
        mesh.validateForExport() catch return false;
        for (mesh.norms) |value| if (!std.math.isFinite(value)) return false;
        // A collapsed local master can lose detail that the occurrence's f64
        // translation would preserve. Decline retention and use direct mapping.
        return meshHasPositiveSupport(mesh) and (!closedSolidItem(file, item) or closedMeshHasVolume(mesh));
    }
    const feature = (try cacheMasterFeature(file, alloc, item, frame, mesh, quality)) orelse return false;
    var anchor: taxonomy_mod.Point3 = .{ 0, 0, 0 };
    var farthest: f64 = 0;
    for (0..mesh.nv) |i| {
        const p: taxonomy_mod.Point3 = .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
        const distance = vec.dot(p, p);
        if (distance > farthest) {
            farthest = distance;
            anchor = p;
        }
    }
    var shifted = frame;
    shifted.m[3] -= anchor[0];
    shifted.m[7] -= anchor[1];
    shifted.m[11] -= anchor[2];
    const no_openings: void_graph_mod.OpeningsIndex = .empty;
    var probe_issues: diagnostics.Issues = .{};
    var probe = (mapBodyItemMeshUncached(alloc, &no_openings, @constCast(file), alloc, item, shifted, null, false, placement, null, if (issues != null) &probe_issues else null, quality, null, null) catch |err| {
        try errors.propagateResource(err);
        return false;
    }) orelse return false;
    defer probe.deinit();
    probe.validateForExport() catch return false;
    if (mesh.nv != probe.nv or mesh.nt != probe.nt or !std.mem.eql(u32, mesh.tris, probe.tris)) return false;
    if (issues) |original| if (original.bits != probe_issues.bits) return false;
    const tolerance = feature / 256;
    var within_bound = true;
    for (0..mesh.nv) |i| {
        for (0..3) |axis| {
            const expected = @as(f64, mesh.verts[3 * i + axis]) - anchor[axis];
            if (@abs(expected - @as(f64, probe.verts[3 * i + axis])) > tolerance) within_bound = false;
        }
        const n: taxonomy_mod.Vec3 = .{ mesh.norms[3 * i], mesh.norms[3 * i + 1], mesh.norms[3 * i + 2] };
        const pn: taxonomy_mod.Vec3 = .{ probe.norms[3 * i], probe.norms[3 * i + 1], probe.norms[3 * i + 2] };
        const normal_delta = vec.length(vec.sub(n, pn));
        if (!std.math.isFinite(normal_delta) or normal_delta > 0.01) return false;
    }
    if (!within_bound and (!item.isType("IFCEXTRUDEDAREASOLID") or !shiftedExtrudeMeshPreserved(mesh, probe, anchor))) return false;
    return true;
}

fn buildCacheMaster(
    file: *const IfcFile,
    output_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    item: EntityInstance,
    quality: ?curve_quality.Resolved,
    issues: ?*diagnostics.Issues,
    error_out: ?*?absolute.Bound,
    origin: ?taxonomy_mod.Point3,
    used_origin: ?*?taxonomy_mod.Point3,
) Error!?Mesh {
    if (used_origin) |slot| slot.* = null;
    const frame = if (origin) |point| translationBy(vec.scale(point, -1)) else mapping_mod.Mat4.identity();
    const no_openings: void_graph_mod.OpeningsIndex = .empty;
    var master_issues: diagnostics.Issues = .{};
    var master = (mapBodyItemMeshUncached(output_alloc, &no_openings, @constCast(file), scratch_alloc, item, frame, null, false, mapping_mod.Mat4.identity(), null, if (issues != null) &master_issues else null, quality, error_out, null) catch |err| {
        try propagateResourceDetail(err, &master_issues, issues);
        return null;
    }) orelse return null;
    var master_owned = true;
    errdefer if (master_owned) master.deinit();
    if (try certifyLocalMesh(file, scratch_alloc, item, frame, mapping_mod.Mat4.identity(), master, quality, if (issues != null) &master_issues else null, error_out != null)) {
        if (issues) |observed| observed.merge(master_issues);
        return master;
    }
    // When a mapped part sits off its map's origin (e.g., bolts >= 1.3 m away),
    // thin cap triangles can fail f32 certification at the raw map offset.
    // Retry once localized around the deterministic AABB midpoint and return
    // that anchor so every rigid occurrence still shares one master mesh.
    if (origin == null and used_origin != null and master.nv > 0) {
        var lo: taxonomy_mod.Point3 = @splat(std.math.inf(f64));
        var hi: taxonomy_mod.Point3 = @splat(-std.math.inf(f64));
        for (0..master.nv) |i| for (0..3) |axis| {
            const v: f64 = master.verts[3 * i + axis];
            lo[axis] = @min(lo[axis], v);
            hi[axis] = @max(hi[axis], v);
        };
        const mid: taxonomy_mod.Point3 = .{ (lo[0] + hi[0]) * 0.5, (lo[1] + hi[1]) * 0.5, (lo[2] + hi[2]) * 0.5 };
        if (std.math.isFinite(mid[0]) and std.math.isFinite(mid[1]) and std.math.isFinite(mid[2]) and
            @max(@abs(mid[0]), @max(@abs(mid[1]), @abs(mid[2]))) > 1e-6)
        {
            master_owned = false;
            master.deinit();
            master_issues = .{};
            if (error_out) |out| out.* = null;
            const loc_frame = translationBy(vec.scale(mid, -1));
            var localized = (mapBodyItemMeshUncached(output_alloc, &no_openings, @constCast(file), scratch_alloc, item, loc_frame, null, false, mapping_mod.Mat4.identity(), null, if (issues != null) &master_issues else null, quality, error_out, null) catch |err| {
                try propagateResourceDetail(err, &master_issues, issues);
                return null;
            }) orelse return null;
            errdefer localized.deinit();
            if (try certifyLocalMesh(file, scratch_alloc, item, loc_frame, mapping_mod.Mat4.identity(), localized, quality, if (issues != null) &master_issues else null, error_out != null)) {
                used_origin.?.* = mid;
                if (issues) |observed| observed.merge(master_issues);
                return localized;
            }
            localized.deinit();
            return null;
        }
    }
    master_owned = false;
    master.deinit();
    return null;
}

fn qualityCacheEligible(context: *const PreparationContext, placement: mapping_mod.Mat4, transform: mapping_mod.Mat4) bool {
    if (context.curve_quality == null) return true;
    // Reserve the same small stretch in every quality master. This admits
    // floating-point rotations without varying the cache's sampling tolerance.
    return (curve_quality.stretchBound(mapping_mod.Mat4.mul(placement, transform).m) catch return false) <= quality_cache_stretch;
}

// Precision profile proofs use a 256-vertex stack fast path and heap-allocate
// up to 4096 vertices so large wavy outlines do not drop with precision_loss.
const stack_precision_profile_points = 256;
const max_precision_profile_points = 4096;

pub const item_precision = @import("item_precision.zig");
const SourceSelection = struct { representation_id: u64, root_representation_id: u64, precision: f64 };

pub fn productItemPrecision(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, reported_analytical: bool) error{OutOfMemory}!?f64 {
    return (try productItemSelection(alloc, file, product, item, reported_analytical, false) orelse return null).precision;
}

pub fn directSourceSelection(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, analytical: bool) error{OutOfMemory}!?SourceSelection {
    if (try item_precision.hasMappedItems(file, product, analytical)) return null;
    return productItemSelection(alloc, file, product, item, analytical, true);
}

fn directSourceMarker(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, analytical: bool, ordinal: usize) error{OutOfMemory}!?preparation_context_mod.SourceMarker {
    const selected = try directSourceSelection(alloc, file, product, item, analytical) orelse return null;
    return .{ .kind = .axis_voided, .product_id = product.id, .item_id = item.id, .shape_id = product.refIdAt(6) orelse return null, .representation_id = selected.representation_id, .analytical = analytical, .group_ordinal = ordinal };
}

const identity_map_source = @import("identity_map_source.zig");
pub const MappedSourceSelection = struct { selection: SourceSelection, path: identity_map_source.Path };

/// Same preferred/unique selection and tightest path precision as the walker.
/// The qualifier adds only the restricted one-level exact identity relation.
pub fn mappedVoidedSelection(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, analytical: bool) error{OutOfMemory}!?MappedSourceSelection {
    // The raw-point witness only represents authored points swept along an axis.
    // Everything else stays on the ordinary measured path.
    if (!@import("slab_source.zig").straightSweep(file, item)) return null;
    const selection = try productItemSelection(alloc, file, product, item, analytical, true) orelse return null;
    const root = file.byId(selection.root_representation_id) orelse return null;
    const items = root.listAt(3) orelse return null;
    if (items.len != 1) return null;
    const mapped_id = items[0].value.asRef() orelse return null;
    const path = identity_map_source.qualify(file, root.id, mapped_id, item.id) orelse return null;
    if (path.mapped_representation_id != selection.representation_id) return null;
    return .{ .selection = selection, .path = path };
}

fn mappedSourceOrder(file: *const IfcFile, path: identity_map_source.Path, items: []const mapping_mod.BodyItem, ordinal: usize) bool {
    const representation = file.byId(path.mapped_representation_id) orelse return false;
    const leaves = representation.listAt(3) orelse return false;
    if (items.len != leaves.len or ordinal != path.leaf_ordinal) return false;
    for (items, leaves) |item, leaf| {
        if (!item.via_map or item.representation_map_id != path.source_map_id or
            !item.transform.isIdentity() or leaf.value.asRef() != item.item.id) return false;
    }
    return true;
}

// UNVALIDATED until the scalar marker reaches the actual serialized consumer.
// Authenticate source correspondence before generating a single reference mesh.
fn mappedVoidedReference(mesh_alloc: std.mem.Allocator, alloc: std.mem.Allocator, file: *const IfcFile, item: EntityInstance, quality: ?curve_quality.Resolved) Error!?Mesh {
    const source_frame = @import("source_frame.zig");
    const slab_source = @import("slab_source.zig");
    var issues: diagnostics.Issues = .{};
    const mapped = (slab_source.mapForCapture(alloc, file, item, &issues, quality) catch |err| {
        try errors.propagateResource(err);
        return error.IncompleteGeometry;
    }) orelse return error.IncompleteGeometry;
    defer mapped.deinit(alloc);
    if (issues.incomplete()) return error.IncompleteGeometry;
    var witness = (try slab_source.captureVoided(alloc, file, item, source_frame.Frame.identity(), &mapped)) orelse return error.IncompleteGeometry;
    defer witness.deinit(alloc);
    return slab_source.referenceMesh(mesh_alloc, alloc, &mapped) catch |err| {
        try errors.propagateResource(err);
        return error.IncompleteGeometry;
    };
}

// Borrowed caller workspace, same scalar encoding and final proof. This is a
// preflight only: the marker still verifies actual serialized bytes later.
fn unrebasedSourcePreview(alloc: std.mem.Allocator, file: *const IfcFile, marker: preparation_context_mod.SourceMarker, mesh: Mesh, fields: []f32, world: mapping_mod.Mat4, unit_scale: f64, normals: bool, quality: ?curve_quality.Resolved, best_effort: bool) Error!bool {
    const stride: usize = if (normals) 6 else 3;
    if (mesh.nv > fields.len / stride) return false;
    mesh.validateForExport() catch return false;
    for (mesh.norms) |value| if (!std.math.isFinite(value)) return false;
    for (0..mesh.nv) |i| for (0..3) |axis| {
        fields[stride * i + axis] = @floatCast(@as(f64, mesh.verts[3 * i + axis]) * unit_scale);
        if (!std.math.isFinite(fields[stride * i + axis])) return error.GeometryTooLarge;
        if (normals) fields[stride * i + 3 + axis] = @floatCast(@as(f64, mesh.norms[3 * i + axis]));
    };
    var matrix: [16]f32 = undefined;
    for (0..4) |column| for (0..4) |row| {
        matrix[4 * column + row] = @floatCast(@import("render_matrix.zig").component(world, row, column, unit_scale, .{ 0, 0, 0 }, null));
        if (!std.math.isFinite(matrix[4 * column + row])) return error.GeometryTooLarge;
    };
    return @import("final_source_witness.zig").verifyReported(alloc, file, marker, fields[0 .. stride * mesh.nv], mesh.tris, stride, 0, mesh.nv, &matrix, .{ 0, 0, 0 }, unit_scale, quality, null, null, if (best_effort) world else null, !best_effort) catch |err| {
        try errors.propagateResource(err);
        return false;
    };
}

fn mappedSourceMarker(product: EntityInstance, item: EntityInstance, selected: MappedSourceSelection, analytical: bool, ordinal: usize) preparation_context_mod.SourceMarker {
    return .{
        .kind = .mapped_axis_voided,
        .product_id = product.id,
        .item_id = item.id,
        .shape_id = product.refIdAt(6).?,
        .representation_id = selected.selection.representation_id,
        .analytical = analytical,
        .group_ordinal = ordinal,
        .mapped_path = selected.path,
    };
}

fn mappedSourcePreview(alloc: std.mem.Allocator, file: *const IfcFile, marker: preparation_context_mod.SourceMarker, mesh: Mesh, world: mapping_mod.Mat4, unit_scale: f64, normals: bool, quality: ?curve_quality.Resolved, best_effort: bool) Error!bool {
    const stride: usize = if (normals) 6 else 3;
    const fields = try alloc.alloc(f32, @as(usize, mesh.nv) * stride);
    defer alloc.free(fields);
    return unrebasedSourcePreview(alloc, file, marker, mesh, fields, world, unit_scale, normals, quality, best_effort);
}

fn productItemSelection(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, analytical: bool, unique_leaf: bool) error{OutOfMemory}!?SourceSelection {
    const found = (item_precision.find(alloc, file, product, item.id, analytical, .strict) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    if (found.invalid or found.absent or (unique_leaf and found.paths != 1)) return null;
    return .{ .representation_id = found.representation_id, .root_representation_id = found.root_representation_id, .precision = found.precision orelse return null };
}

fn productPrecisionContext(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, analytical: bool) error{ OutOfMemory, IncompleteGeometry }!item_precision.Item {
    return (item_precision.find(alloc, file, product, item.id, analytical, .lenient) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.IncompleteGeometry) orelse return error.IncompleteGeometry;
}

/// Return the selected positional budget, absence, or invalid context separately.
/// Invalid context never authorizes an exception; ordinary extrusion callers may
/// retain their unchanged legacy screen without treating it as a precision proof.
pub fn ordinaryProductPrecision(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, analytical: bool) error{ OutOfMemory, InvalidContext, IncompleteGeometry }!?f64 {
    const found = try productPrecisionContext(alloc, file, product, item, analytical);
    if (found.invalid) return if (found.precision != null) error.IncompleteGeometry else error.InvalidContext;
    return found.precision;
}

const PrecisionMeshEdge = struct { low: u32, high: u32, forward: bool };

/// Dominant component of a finite sweep.
fn sweepAxis(sweep: taxonomy_mod.Vec3) ?usize {
    var axis: usize = 0;
    for (sweep, 0..) |value, k| {
        if (!std.math.isFinite(value)) return null;
        if (@abs(value) > @abs(sweep[axis])) axis = k;
    }
    return if (sweep[axis] == 0) null else axis;
}

fn sweepsAlongAxis(sweep: taxonomy_mod.Vec3) bool {
    const axis = sweepAxis(sweep) orelse return false;
    return sweep[(axis + 1) % 3] == 0 and sweep[(axis + 2) % 3] == 0;
}

/// Use the same normalized sweep as tessellateExtrude for source measurement.
fn measureExtrudeOutput(alloc: std.mem.Allocator, ex: taxonomy_mod.Extrude, mesh: Mesh, measured: *?absolute.Bound) error{OutOfMemory}!bool {
    measured.* = null;
    const unit = vec.normalize(ex.dir) orelse return false;
    return measureExtrudeDomain(alloc, ex.base_loop, vec.scale(unit, ex.depth), mesh, measured);
}

/// Bind the unchanged producer's interpreted endpoints and prove its complete
/// single-ring product domain. The cached result contains error, never P approval.
fn measureExtrudeDomain(alloc: std.mem.Allocator, points: []const taxonomy_mod.Point3, sweep: taxonomy_mod.Vec3, mesh: Mesh, measured: *?absolute.Bound) error{OutOfMemory}!bool {
    measured.* = null;
    const n = points.len;
    if (n < 3 or n > max_precision_profile_points or mesh.nv != 2 * n or mesh.nt != 4 * n - 4) return false;
    mesh.validateForExport() catch return false;
    for (mesh.norms) |value| if (!std.math.isFinite(value)) return false;
    const axis = sweepAxis(sweep) orelse return false;
    const frame = @import("source_frame.zig");
    const slab = @import("slab_source.zig");
    const heap = n > stack_precision_profile_points;
    var stack_source: [2 * stack_precision_profile_points][3]f64 = undefined;
    var stack_boxes: [2 * stack_precision_profile_points][3]render_rounding.Interval = undefined;
    var stack_possible: [2 * stack_precision_profile_points][3]render_rounding.Interval = undefined;
    const source = if (!heap) stack_source[0 .. 2 * n] else try alloc.alloc([3]f64, 2 * n);
    defer if (heap) alloc.free(source);
    const boxes = if (!heap) stack_boxes[0 .. 2 * n] else try alloc.alloc([3]render_rounding.Interval, 2 * n);
    defer if (heap) alloc.free(boxes);
    const possible = if (!heap) stack_possible[0 .. 2 * n] else try alloc.alloc([3]render_rounding.Interval, 2 * n);
    defer if (heap) alloc.free(possible);
    var bound: absolute.Bound = .{ 0, 0, 0 };
    for (points, 0..) |point, i| for (0..2) |cap| {
        const j = 2 * i + cap;
        source[j] = if (cap == 0) point else vec.add(point, sweep);
        const q: [3]f32 = .{ mesh.verts[3 * j], mesh.verts[3 * j + 1], mesh.verts[3 * j + 2] };
        for (0..3) |k| {
            const expected: f32 = @floatCast(source[j][k]);
            if (!std.math.isFinite(expected) or expected != q[k]) return false;
            boxes[j][k] = frame.exact(source[j][k]);
            possible[j][k] = frame.exact(q[k]);
        }
        absolute.cast(&bound, source[j], q) catch return false;
    };
    const data: slab.Sweep = .{ .n = n, .ring_lens = &.{n}, .source = source, .boxes = boxes, .source_error = .{ 0, 0, 0 }, .sweep = sweep, .axis = axis };
    if (!(slab.verifySweepProductDomain(alloc, &data, mesh.tris, 0, possible) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MeshTooLarge => return false,
    })) return false;
    measured.* = bound;
    return true;
}

/// Retry only a simple product extrusion whose strict corner test failed.
/// Context-dependent results are deliberately not inserted in the map cache.
fn retryExtrudeWithContextPrecision(
    mesh_alloc: std.mem.Allocator,
    alloc: std.mem.Allocator,
    file: *const IfcFile,
    product: EntityInstance,
    item: EntityInstance,
    reported_analytical: bool,
    accum: mapping_mod.Mat4,
    map_transform: mapping_mod.Mat4,
    product_placement: mapping_mod.Mat4,
    quality_placement: mapping_mod.Mat4,
    has_openings: bool,
    analytic_out: ?*?AnalyticExtrude,
    quality: ?curve_quality.Resolved,
    allow_axis_voided: bool,
    measured_out: ?*?absolute.Bound,
) Error!?Mesh {
    if (!item.isType("IFCEXTRUDEDAREASOLID") or has_openings or invalidSolidPlacement(file, item)) return null;
    if (hasVoidedProfile(file, item)) {
        if (measured_out) |out| measured_retry: {
            const precision = (ordinaryExtrusionPrecision(alloc, file, product, item, reported_analytical) catch |err| switch (err) {
                error.InvalidContext => break :measured_retry,
                error.IncompleteGeometry => return error.IncompleteGeometry,
                error.OutOfMemory => return error.OutOfMemory,
                error.GeometryTooLarge => return error.GeometryTooLarge,
            }) orelse break :measured_retry;
            const local_quality = transformedQuality(quality, quality_placement, accum, null) catch |err| {
                try errors.propagateResource(err);
                break :measured_retry;
            };
            var bound: ?absolute.Bound = null;
            var observed: diagnostics.Issues = .{};
            const ordinary = mapExtrudeWithVoidsMeshMeasured(mesh_alloc, file, alloc, item, accum, &observed, local_quality, null, null, &bound, product) catch |err| {
                try errors.propagateResource(err);
                break :measured_retry;
            };
            if (ordinary) |value| {
                var mesh = value;
                if (!observed.incomplete()) if (bound) |measured| if (absolute.within(measured, precision)) {
                    out.* = measured;
                    return mesh;
                };
                mesh.deinit();
            }
        }
        return if (allow_axis_voided) retryStraightVoidedSource(mesh_alloc, alloc, file, product, item, reported_analytical, accum, map_transform, product_placement, quality_placement, quality) else null;
    }
    if (AffineFrame.init(accum) == null or AffineFrame.init(map_transform) == null or AffineFrame.init(product_placement) == null or
        !accum.isRigid() or !map_transform.isRigid() or !product_placement.isRigid()) return null;
    if (measured_out != null and !map_transform.isIdentity()) return null;
    _ = @import("../units.zig").resolveLengthStrict(file) orelse return null;
    const precision = try productItemPrecision(alloc, file, product, item, reported_analytical) orelse return null;
    const local_quality = transformedQuality(quality, quality_placement, accum, null) catch |err| {
        try errors.propagateResource(err);
        return null;
    };
    var mapping_issues: diagnostics.Issues = .{};
    const node = (mapping_mod.mapExtrudedAreaSolidWithQuality(file, alloc, item, &mapping_issues, local_quality) catch |err| {
        try errors.propagateResource(err);
        return null;
    }) orelse return null;
    if (node != .extrude) return null;
    const ex = try transformExtrude(alloc, node.extrude, accum);
    defer alloc.free(ex.base_loop);
    if (mapping_issues.incomplete() or ex.base_loop.len > max_precision_profile_points) return null;
    var mesh = (try measuredExtrudeWithinPrecision(mesh_alloc, alloc, ex, precision, measured_out)) orelse return null;
    errdefer mesh.deinit();
    if (analytic_out) |out| if (isSimilarity(accum)) {
        out.* = try buildAnalyticExtrude(mesh_alloc, ex.base_loop, ex.dir, ex.depth);
    };
    return mesh;
}

/// Prove both caps and every side against the original extrusion, including
/// short edges for which a relative rounding screen alone is inconclusive.
fn measuredExtrudeWithinPrecision(mesh_alloc: std.mem.Allocator, alloc: std.mem.Allocator, original: taxonomy_mod.Extrude, precision: f64, measured_out: ?*?absolute.Bound) Error!?Mesh {
    // Consecutive endpoints may encode the same stored vertex on both
    // caps. Prove the remaining ring and charge every original endpoint
    // against its stored position, including those on collapsed edges.
    var ex = original;
    const sweep = vec.scale(vec.normalize(ex.dir) orelse return null, ex.depth);
    const copy = try alloc.dupe(taxonomy_mod.Point3, ex.base_loop);
    defer alloc.free(copy);
    ex.base_loop = pure_mesh_mod.compactStoredLoop(copy, sweep);
    if (ex.base_loop.len < 3) return null;
    // A stored triangle can pass the vertex checks but fail the domain
    // proof. Try each set of diagonals at most once, including that case.
    for ([_]bool{ false, true }) |rendered_caps| {
        var mesh = pure_mesh_mod.tessellateExtrudePolicy(rendered_caps, mesh_alloc, alloc, ex.base_loop, ex.dir, ex.depth) catch |err| {
            try errors.propagateResource(err);
            if (!rendered_caps and err == error.IncompleteGeometry) continue;
            return null;
        };
        errdefer mesh.deinit();
        var measured: ?absolute.Bound = null;
        if (!try measureExtrudeOutput(alloc, ex, mesh, &measured)) {
            mesh.deinit();
            continue;
        }
        if (ex.base_loop.len != original.base_loop.len) {
            for (original.base_loop) |p| for ([_]taxonomy_mod.Point3{ p, vec.add(p, sweep) }) |point| {
                absolute.cast(&measured.?, point, .{ @floatCast(point[0]), @floatCast(point[1]), @floatCast(point[2]) }) catch {
                    mesh.deinit();
                    return null;
                };
            };
        }
        if (!absolute.within(measured.?, precision)) {
            mesh.deinit();
            return null;
        }
        if (measured_out) |out| out.* = measured;
        return mesh;
    }
    return null;
}

test "stored cap retry charges collapsed edges against model precision" {
    const a = std.testing.allocator;
    const loop = [_]taxonomy_mod.Point3{ .{ -5, -5, 0 }, .{ 5, -5, 0 }, .{ 5, 5 - 1e-7, 0 }, .{ 5 - 1e-7, 5, 0 }, .{ -5, 5, 0 } };
    const ex: taxonomy_mod.Extrude = .{ .base_loop = &loop, .dir = .{ 0, 0, 1 }, .depth = 3 };
    var mesh = (try measuredExtrudeWithinPrecision(a, a, ex, 1e-5, null)).?;
    defer mesh.deinit();
    try std.testing.expectEqual(8, mesh.nv);
    try std.testing.expectEqual(12, mesh.nt);
    try std.testing.expect(try measuredExtrudeWithinPrecision(a, a, ex, 1e-9, null) == null);
    const far = [_]taxonomy_mod.Point3{ .{ 999990, 999990, 0 }, .{ 1000000, 999990, 0 }, .{ 1000000, 999999.99, 0 }, .{ 999999.99, 1000000, 0 }, .{ 999990, 1000000, 0 } };
    var distant = ex;
    distant.base_loop = &far;
    try std.testing.expect(try measuredExtrudeWithinPrecision(a, a, distant, 1e-5, null) == null);
}

/// Failed-map-only straight voided-profile adapter. Context approval is never
/// cached. All later grouped/serialized placement, origin and bounds checks stay.
fn retryStraightVoidedSource(
    mesh_alloc: std.mem.Allocator,
    alloc: std.mem.Allocator,
    file: *const IfcFile,
    product: EntityInstance,
    item: EntityInstance,
    reported_analytical: bool,
    accum: mapping_mod.Mat4,
    map_transform: mapping_mod.Mat4,
    product_placement: mapping_mod.Mat4,
    quality_placement: mapping_mod.Mat4,
    quality: ?curve_quality.Resolved,
) Error!?Mesh {
    const source_frame = @import("source_frame.zig");
    const slab_source = @import("slab_source.zig");
    const rendering = @import("render_rounding.zig");
    if (!map_transform.isIdentity() or try item_precision.hasMappedItems(file, product, reported_analytical)) return null;
    const precision = try productItemPrecision(alloc, file, product, item, reported_analytical) orelse return null;
    const placed = source_frame.product(file, product) orelse return null;
    if (!std.mem.eql(f64, &placed.nominal.m, &product_placement.m)) return null;
    const outer = if (accum.isIdentity()) source_frame.Frame.identity() else if (std.mem.eql(f64, &accum.m, &placed.nominal.m)) placed else return null;
    const local_quality = transformedQuality(quality, quality_placement, accum, null) catch |err| {
        try errors.propagateResource(err);
        return null;
    };
    var observed: diagnostics.Issues = .{};
    const mapped = (mapping_mod.mapExtrudedWithVoidsWithQuality(file, alloc, item, &observed, local_quality) catch |err| {
        try errors.propagateResource(err);
        return null;
    }) orelse return null;
    defer mapped.deinit(alloc);
    if (observed.incomplete()) return null;
    var witness = (try slab_source.captureVoided(alloc, file, item, outer, &mapped)) orelse return null;
    defer witness.deinit(alloc);
    const base = try alloc.alloc(taxonomy_mod.Point3, mapped.outer_loop.len);
    defer alloc.free(base);
    for (mapped.outer_loop, base) |p, *out| out.* = accum.transformPoint(p);
    const holes = try alloc.alloc([]const taxonomy_mod.Point3, mapped.inner_loops.len);
    defer alloc.free(holes);
    var initialized: usize = 0;
    defer for (holes[0..initialized]) |hole| alloc.free(hole);
    for (mapped.inner_loops, 0..) |ring, ri| {
        const points = try alloc.alloc(taxonomy_mod.Point3, ring.len);
        holes[ri] = points;
        initialized += 1;
        for (ring, points) |p, *out| out.* = accum.transformPoint(p);
    }
    var mesh = pure_mesh_mod.tessellateExtrudeWithHoles(mesh_alloc, alloc, base, holes, accum.transformVec(mapped.dir), accum.transformExtrusionDepth(mapped.dir, mapped.depth)) catch |err| {
        try errors.propagateResource(err);
        return null;
    };
    var keep_mesh = false;
    defer if (!keep_mesh) mesh.deinit();
    const possible = try alloc.alloc([3]rendering.Interval, mesh.nv);
    defer alloc.free(possible);
    // This mesh is already in accum's output frame. Identity row intervals
    // include supported input/result FTZ choices; later retained product/model
    // origin evaluations still require the ordinary final serialized guards.
    for (0..mesh.nv) |i| {
        const p = [3]f32{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
        for (0..3) |axis| {
            var row = [4]f32{ 0, 0, 0, 0 };
            row[axis] = 1;
            possible[i][axis] = rendering.rowInterval(row, p) orelse return null;
        }
    }
    const proved = slab_source.verifyAxisSweep(alloc, &witness, mesh, possible, precision) catch |err| {
        try errors.propagateResource(err);
        return null;
    };
    if (!proved) return null;
    keep_mesh = true;
    return mesh;
}

/// Resolve the same first FootPrint extrusion used by the analytical mapper.
/// Check that the selected graph can be read before asking the
/// normal reported walker for its leaf and accumulated mapping transform.
fn selectedAnalyticalExtrude(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance) error{ OutOfMemory, GeometryTooLarge }!?mapping_mod.BodyItem {
    if (!try item_precision.readable(alloc, file, product, true)) return null;
    var report: diagnostics.Report = .{};
    var observer = diagnostics.Product{ .report = &report, .id = product.id };
    const items = (try mapping_mod.resolveProductItemsReported(file, alloc, product, &observer, true, null)) orelse return null;
    defer alloc.free(items);
    for (items) |body| if (body.item.isType("IFCEXTRUDEDAREASOLID")) return body;
    return null;
}

fn retryAnalyticalExtrude(
    mesh_alloc: std.mem.Allocator,
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    product: EntityInstance,
    placement: mapping_mod.Mat4,
    bake_placement: bool,
    quality: ?curve_quality.Resolved,
    measured_out: ?*?absolute.Bound,
) error{ OutOfMemory, GeometryTooLarge }!?Mesh {
    const body = (try selectedAnalyticalExtrude(file, alloc, product)) orelse return null;
    const accum = if (bake_placement) mapping_mod.Mat4.mul(placement, body.transform) else body.transform;
    return retryExtrudeWithContextPrecision(mesh_alloc, alloc, file, product, body.item, true, accum, body.transform, placement, if (bake_placement) mapping_mod.Mat4.identity() else placement, false, null, quality, false, measured_out) catch |err| {
        try errors.propagateResource(err);
        return null;
    };
}

fn mapBodyItemMesh(
    context: *PreparationContext,
    openings_index: *const void_graph_mod.OpeningsIndex,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    mesh_alloc: std.mem.Allocator,
    masters: ?*mesh_cache_mod.Masters,
    item: EntityInstance,
    accum: mapping_mod.Mat4,
    host: ?EntityInstance,
    subtract_voids: bool,
    placement: mapping_mod.Mat4,
    via_map: bool,
    sampling: ?MapSampling,
    master_origin: ?taxonomy_mod.Point3,
    master_anchor_out: ?*?taxonomy_mod.Point3,
    master_meta_out: ?*mesh_cache_mod.MasterMeta,
    preserve_map_transform: *bool,
    defer_map_translation: *bool,
    allow_deferred_translation: bool,
    analytic_out: ?*?AnalyticExtrude,
    issues: ?*diagnostics.Issues,
    error_out: ?*?absolute.Bound,
) Error!?Mesh {
    // STEP's local candidate still needs its full analytic transform.
    const render_output = allow_deferred_translation and analytic_out == null;
    if (error_out) |out| out.* = null;
    if (master_anchor_out) |out| out.* = null;
    if (master_meta_out) |out| out.* = .{};
    if (sampling) |plan| cache: {
        std.debug.assert(via_map and preserve_map_transform.* and analytic_out == null);
        const buildLocalized = struct {
            fn build(f: *const IfcFile, output_alloc: std.mem.Allocator, scratch_alloc: std.mem.Allocator, it: EntityInstance, quality: ?curve_quality.Resolved, observed: ?*diagnostics.Issues, out: ?*?absolute.Bound, origin: ?taxonomy_mod.Point3, used_origin: *?taxonomy_mod.Point3) Error!?Mesh {
                return buildCacheMaster(f, output_alloc, scratch_alloc, it, quality, observed, out, origin, used_origin);
            }
        }.build;
        const master_alloc = if (masters) |own| own.meshes else mesh_alloc;
        const build_alloc = if (masters) |own| own.scratch() else alloc;
        const quality = if (context.curve_quality) |q| q.withStretch(plan.stretch) catch return error.GeometryTooLarge else null;
        // Apart from what `issues` has already: a held master brings its own
        // to every use.
        var found: diagnostics.Issues = .{};
        defer if (issues) |observed| observed.merge(found);
        const observed = if (issues != null) &found else null;
        // A zero-budget cache must not build a master using the bounded
        // context allocator just to evict it immediately.
        const cached: mesh_cache_mod.MapMeshCache.ObservedResult = if (context.map_meshes.budget_bytes == 0)
            .{ .mesh = null, .resolved = false }
        else
            try context.map_meshes.getOrBuildLocalized(file, item, mapping_mod.Mat4.identity(), master_alloc, build_alloc, .{ .build = buildLocalized, .origin = master_origin, .retain_origin = true, .sampling_level = plan.level }, quality, observed, error_out);
        const key = mesh_cache_mod.Masters.Key{ .id = item.id, .anchored = master_origin != null, .sampling_level = plan.level };
        var master = cached.mesh;
        var used_origin = cached.origin;
        var master_meta = cached.master_meta;
        if (!cached.resolved and master == null) build: {
            if (masters) |own| if (own.held.getPtr(key)) |held| if (held.measured or error_out == null) {
                if (error_out) |out| out.* = held.error_bound;
                master = held.borrow();
                used_origin = held.origin;
                master_meta = .{ .id = held.master_id, .flags = held.master_flags };
                found = held.issues;
                break :build;
            };
            master = try buildCacheMaster(file, master_alloc, if (masters) |own| own.scratch() else alloc, item, quality, observed, error_out, master_origin, &used_origin);
            // As the cache returns it: whether it still admits meshes
            // depends on timing, and must not show in the normals.
            if (master) |*built| if (mesh_cache_mod.canonicalizeIdentityMaster(built)) {
                master_meta.flags = mesh_cache_mod.computeMasterFlags(built.*);
            };
        }
        if (master) |mesh| {
            // Baking from f64 can avoid errors in the source, SI upload,
            // rounded scale or local normals that a master would amplify.
            // An automatic midpoint would also introduce an extra frame
            // unknown to placement refresh.
            if (!accum.isRigid() and (used_origin != null or error_out == null or !plan.fits(mesh, error_out.?.*, placement, accum, context.strict_unit_scale))) {
                var refused = mesh;
                refused.deinit();
                found = .{};
                break :cache;
            }
            if (master_anchor_out) |out| out.* = used_origin;
            if (master_meta_out) |out| out.* = master_meta;
            const own = masters orelse return mesh;
            const held = try own.hold(key, .{ .mesh = mesh, .measured = error_out != null, .error_bound = if (error_out) |out| out.* else null, .origin = used_origin, .issues = found, .master_id = master_meta.id, .master_flags = master_meta.flags });
            if (master_meta_out) |out| out.* = held.meta;
            return held.mesh;
        }
    }
    preserve_map_transform.* = false;

    // Even a non-rigid or reflected map can keep its translation in f64 for
    // render rebasing: bake its linear part, then retain only the translation.
    // A large source that needs the translation for cancellation is rejected
    // by the same resolution check and mapped in the original frame instead.
    const host_has_openings = subtract_voids and if (host) |h| openings_index.contains(h.id) else false;
    if (render_output and via_map and master_origin == null and !host_has_openings and
        (accum.m[3] != 0 or accum.m[7] != 0 or accum.m[11] != 0))
    {
        var linear = accum;
        linear.m[3] = 0;
        linear.m[7] = 0;
        linear.m[11] = 0;
        var local_issues: diagnostics.Issues = .{};
        var retry_in_frame = false;
        const local = mapBodyItemMeshUncached(mesh_alloc, openings_index, file, alloc, item, linear, null, false, placement, null, if (issues != null) &local_issues else null, context.curve_quality, error_out, context.cancellation) catch |err| fallback: {
            try propagateResourceDetail(err, &local_issues, issues);
            retry_in_frame = true;
            break :fallback null;
        };
        if (local) |mesh| {
            var owned = mesh;
            const safe = certifyLocalMesh(file, alloc, item, linear, placement, owned, context.curve_quality, if (issues != null) &local_issues else null, error_out != null) catch |err| {
                owned.deinit();
                return err;
            };
            if (safe) {
                if (issues) |observed| observed.merge(local_issues);
                defer_map_translation.* = true;
                return owned;
            }
            owned.deinit();
        } else if (!retry_in_frame and mapping_mod.isAdvancedBrep(item)) {
            // Translation cannot repair rejected source topology. Precision
            // failures throw IncompleteGeometry and still retry below.
            if (issues) |observed| observed.merge(local_issues);
            if (error_out) |out| out.* = null;
            return null;
        }
    }

    if (error_out) |out| out.* = null;
    return mapBodyItemMeshUncached(mesh_alloc, openings_index, file, alloc, item, accum, host, subtract_voids, placement, analytic_out, issues, context.curve_quality, error_out, context.cancellation);
}

fn sameProjectedRing(hole: []const taxonomy_mod.Point3, ring: []const taxonomy_mod.Point3, anchor: taxonomy_mod.Point3) bool {
    for (0..ring.len) |start| {
        for ([_]usize{ 1, ring.len - 1 }) |step| {
            for (hole, 0..) |p, i| {
                const q = vec.sub(ring[(start + i * step) % ring.len], anchor);
                if (@abs(q[0] - p[0]) > 1e-8 or @abs(q[1] - p[1]) > 1e-8) break;
            } else return true;
        }
    }
    return false;
}

// Extra vertices must follow the sides monotonically between matching
// corners. Matching only the bounding box would also admit notches.
fn matchSubdividedRectangle(ring: []taxonomy_mod.Point3, rect: []const taxonomy_mod.Point3, anchor: taxonomy_mod.Point3) ?[]taxonomy_mod.Point3 {
    if (rect.len != 4 or ring.len <= 4) return null;
    const tolerance = 1e-8;
    const start = for (ring, 0..) |p, i| {
        if (vec.distance(p, vec.sub(rect[0], anchor)) <= tolerance) break i;
    } else return null;
    directions: for ([_]usize{ 1, 3 }) |step| {
        var next: usize = 1;
        var corners: [4]taxonomy_mod.Point3 = undefined;
        for (&corners, 0..) |*corner, j| {
            const u = vec.sub(rect[(j * step) % 4], anchor);
            const w = vec.sub(rect[((j + 1) * step) % 4], anchor);
            const edge = vec.sub(w, u);
            const length2 = vec.dot(edge, edge);
            if (length2 <= 4 * tolerance * tolerance) return null;
            corner.* = ring[(start + next - 1) % ring.len];
            var last: f64 = 0;
            while (next <= ring.len) {
                const p = ring[(start + next) % ring.len];
                next += 1;
                if (vec.distance(p, w) <= tolerance) break;
                const delta = vec.sub(p, u);
                const t = vec.dot(delta, edge) / length2;
                if (t <= last or t >= 1 or vec.distance(delta, vec.scale(edge, t)) > tolerance) continue :directions;
                last = t;
            } else continue :directions;
        }
        if (next != ring.len + 1) continue;
        @memcpy(ring[0..4], &corners);
        return ring[0..4];
    }
    return null;
}

const LocalSweep = struct {
    mesh: Mesh,
    offset: mapping_mod.Mat4,
    bound: ?absolute.Bound,
    projected_openings: bool = false,
};

/// The ordinary holed sweep with its first point moved to the origin in f64.
fn localVoidedSweep(mesh_alloc: std.mem.Allocator, scratch: std.mem.Allocator, file: *IfcFile, item: EntityInstance, quality: ?curve_quality.Resolved, host: ?EntityInstance, openings: *const void_graph_mod.OpeningsIndex) !?LocalSweep {
    if (host) |h| if (openings.contains(h.id)) return null;
    var observed: diagnostics.Issues = .{};
    const source = (try mapping_mod.mapExtrudedWithVoidsWithQuality(file, scratch, item, &observed, quality)) orelse return null;
    if (observed.incomplete() or source.outer_loop.len == 0) return null;
    var offset = mapping_mod.Mat4.identity();
    var recentre = offset;
    for (source.outer_loop[0], 0..) |value, k| {
        offset.m[4 * k + 3] = value;
        recentre.m[4 * k + 3] = -value;
    }
    var bound: ?absolute.Bound = null;
    var incomplete = false;
    var mesh = (try mapExtrudeWithVoidsMeshMeasured(mesh_alloc, file, scratch, item, recentre, &observed, quality, null, &incomplete, &bound, host)) orelse return null;
    if (incomplete or observed.incomplete() or bound == null) {
        mesh.deinit();
        return null;
    }
    return .{ .mesh = mesh, .offset = offset, .bound = bound };
}

// Retry vertical through-cuts as one planar domain. Recenter in f64 before
// building the mesh so distant profiles retain their small features.
fn localSweep(mesh_alloc: std.mem.Allocator, scratch: std.mem.Allocator, file: *IfcFile, root: EntityInstance, quality: ?curve_quality.Resolved, host: ?EntityInstance, placement: mapping_mod.Mat4, openings: *const void_graph_mod.OpeningsIndex) !?LocalSweep {
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const a = arena.allocator();
    var cuts: [64]EntityInstance = undefined;
    var count: usize = 0;
    var item = root;
    while (item.isType("IFCBOOLEANRESULT")) {
        if (count == cuts.len or !mapping_mod.sameType(item.enumAt(0) orelse return null, ".DIFFERENCE.")) return null;
        cuts[count] = file.refAt(item, 2) orelse return null;
        count += 1;
        item = file.refAt(item, 1) orelse return null;
    }
    // A blind recess can be encoded twice, as a half-space and a matching
    // extrusion reaching the same outer face of the slab.
    var pocket: ?poly.Pocket = null;
    if (item.isType("IFCBOOLEANCLIPPINGRESULT")) {
        if (count == 0 or !mapping_mod.sameType(item.enumAt(0) orelse return null, ".DIFFERENCE.")) return null;
        const half = file.refAt(item, 2) orelse return null;
        if (!half.isType("IFCPOLYGONALBOUNDEDHALFSPACE")) return null;
        pocket = try poly.horizontalPocket(a, file, half);
        item = file.refAt(item, 1) orelse return null;
        std.mem.swap(EntityInstance, &cuts[0], &cuts[count - 1]);
    }
    if (count == 0 and hasVoidedProfile(file, item)) return localVoidedSweep(mesh_alloc, a, file, item, quality, host, openings);
    var loops: [65][]const taxonomy_mod.Point3 = undefined;
    var offset = mapping_mod.Mat4.identity();
    var anchor: taxonomy_mod.Point3 = undefined;
    var sweep: taxonomy_mod.Vec3 = undefined;
    var height: f64 = undefined;
    var observed: diagnostics.Issues = .{};
    for (0..count + 1) |i| {
        const solid = if (i == 0) item else cuts[i - 1];
        if (!solid.isType("IFCEXTRUDEDAREASOLID") or hasVoidedProfile(file, solid)) return null;
        const node = (try mapping_mod.mapExtrudedAreaSolidWithQuality(file, a, solid, &observed, quality)) orelse return null;
        if (node != .extrude or observed.incomplete()) return null;
        const ex = node.extrude;
        if (ex.base_loop.len < 3) return null;
        const delta = vec.scale(vec.normalize(ex.dir) orelse return null, ex.depth);
        if (i == 0) {
            anchor = ex.base_loop[0];
            if (count == 0 and host != null and openings.contains(host.?.id)) {
                // Minimize the largest coordinate at both the f32 cast and
                // the metre conversion. The first point can lie on an edge.
                var lo = anchor;
                var hi = anchor;
                for (ex.base_loop) |p| for (0..3) |k| {
                    lo[k] = @min(lo[k], p[k]);
                    hi[k] = @max(hi[k], p[k]);
                };
                anchor = vec.add(lo, vec.scale(vec.sub(hi, lo), 0.5));
            }
            for (0..3) |k| offset.m[k * 4 + 3] = anchor[k];
            sweep = delta;
            height = ex.depth;
        }
        if (pocket != null and i == count) {
            const ring = pocket.?.ring;
            const sign = pocket.?.direction;
            if (delta[0] != 0 or delta[1] != 0 or delta[2] * sign <= 0 or sweep[2] >= 0) return null;
            for (ring) |*pt| pt.* = vec.sub(pt.*, anchor);
            if (ring.len == ex.base_loop.len) {
                if (!sameProjectedRing(ring, ex.base_loop, anchor)) return null;
            } else {
                if (!(file.refAt(solid, 0) orelse return null).isType("IFCRECTANGLEPROFILEDEF")) return null;
                pocket.?.ring = matchSubdividedRectangle(ring, ex.base_loop, anchor) orelse return null;
            }
            const end_z = if (sign > 0) 0 else sweep[2];
            for (ex.base_loop) |pt| {
                if (@abs(pt[2] - anchor[2] - ring[0][2]) > 1e-8 or @abs(pt[2] + delta[2] - anchor[2] - end_z) > 1e-8) return null;
            }
            if (ring[0][2] >= 0 or ring[0][2] <= sweep[2]) return null;
            count -= 1;
            break;
        }
        const points = try a.alloc(taxonomy_mod.Point3, ex.base_loop.len);
        for (points, ex.base_loop) |*q, pt| {
            q.* = vec.sub(pt, anchor);
            if (count != 0) {
                if (delta[0] != 0 or delta[1] != 0 or sweep[2] == 0) return null;
                const z0 = q[2] / sweep[2];
                const z1 = (q[2] + delta[2]) / sweep[2];
                if (i == 0 and z0 != 0) return null;
                if (@min(z0, z1) > 1e-12 or @max(z0, z1) < 1 - 1e-12) return null;
                q[2] = 0;
            }
        }
        loops[i] = points;
    }
    if (host) |h| if (openings.contains(h.id)) {
        if (!placement.isRigid()) return null;
        if (count == 0) {
            // A distant curved slab can lose small turns when stored in f32.
            // Keep the sampled profile and project the through-openings into
            // the same local frame before either is stored.
            if (pocket != null or !root.isType("IFCEXTRUDEDAREASOLID")) return null;
            const ex = taxonomy_mod.Extrude{ .base_loop = loops[0], .dir = sweep, .depth = height };
            try checkExtrudeCoordinates(a, ex.base_loop, ex.dir, ex.depth);
            const world_to_local = mapping_mod.Mat4.mul(offset.invertOrthonormal(), placement.invertOrthonormal());
            var measured: ?absolute.Bound = null;
            var mesh = (try tessellateCompatibleHostVoidsMeasured(file, a, h, ex, &.{}, world_to_local, openings, mesh_alloc, &observed, quality, &measured)) orelse return null;
            if (observed.incomplete() or measured == null) {
                mesh.deinit();
                return null;
            }
            return .{ .mesh = mesh, .offset = offset, .bound = measured.?, .projected_openings = true };
        }
        // Some exporters encode the same through-cut both in the boolean
        // expression and in IfcRelVoidsElement. Require matching rings.
        var related: std.ArrayListUnmanaged(EntityInstance) = .empty;
        _ = try void_graph_mod.openingsForHostIndexed(a, openings, h.id, &related);
        const progress = void_graph_mod.progressOf(openings, h.id);
        for (related.items) |opening| {
            switch (classifyNonCuttingOpening(file, opening, null)) {
                .none => {},
                .silent => continue,
                .with_issues => return null,
            }
            const world = (try mapping_mod.mapOpeningExtrude(file, a, opening, &observed, quality, if (progress) |p| p.selector else .{})) orelse return null;
            if (observed.incomplete()) return null;
            const ex = try transformExtrude(a, world, placement.invertOrthonormal());
            if (@abs(ex.dir[0]) > 1e-12 or @abs(ex.dir[1]) > 1e-12) return null;
            const ring = ex.base_loop;
            if (ring.len < 3 or ring.len > 1024) return null;
            for (loops[1 .. count + 1]) |hole| {
                if (hole.len != ring.len) continue;
                if (sameProjectedRing(hole, ring, anchor)) break;
            } else return null;
        }
    };
    var bound: ?absolute.Bound = null;
    const mesh = if (count == 0) plain: {
        const ex = taxonomy_mod.Extrude{ .base_loop = loops[0], .dir = sweep, .depth = height };
        var m = try pure_mesh_mod.tessellateExtrude(mesh_alloc, a, loops[0], sweep, height);
        errdefer m.deinit();
        _ = try measureExtrudeOutput(a, ex, m, &bound);
        break :plain m;
    } else try pure_mesh_mod.tessellateExtrudeWithHolesMeasured(mesh_alloc, a, loops[0], loops[1 .. count + 1], sweep, height, &bound);
    if (bound == null) {
        var rejected = mesh;
        rejected.deinit();
        return null;
    }
    if (pocket) |recess| {
        var base = mesh;
        defer base.deinit();
        const cut = try poly.subtractSweep(mesh_alloc, a, file, base, recess.ring, .{ 0, 0, recess.direction }, height + 1);
        return .{ .mesh = cut, .offset = offset, .bound = null };
    }
    return .{ .mesh = mesh, .offset = offset, .bound = bound.? };
}

/// Uncached item mapping core. Cache master builds pass an empty openings index:
/// they have no host and never subtract voids, so a full model index is unused.
fn mapBodyItemMeshUncached(
    mesh_alloc: std.mem.Allocator,
    openings_index: *const void_graph_mod.OpeningsIndex,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    item: EntityInstance,
    accum: mapping_mod.Mat4,
    host: ?EntityInstance,
    subtract_voids: bool,
    placement: mapping_mod.Mat4,
    analytic_out: ?*?AnalyticExtrude,
    issues: ?*diagnostics.Issues,
    quality: ?curve_quality.Resolved,
    error_out: ?*?absolute.Bound,
    cancellation: ?*const Cancellation,
) Error!?Mesh {
    const mesh = try mapBodyItemMeshWithBooleans(mesh_alloc, openings_index, file, alloc, item, accum, host, subtract_voids, placement, analytic_out, issues, quality, error_out, cancellation);
    if (mesh == null) if (issues) |observed| if (observed.bits == 0) try mapping_mod.noteRejectedItem(file, alloc, item, .source_walk, observed, quality);
    return mesh;
}

fn translationBy(by: taxonomy_mod.Point3) mapping_mod.Mat4 {
    return withTranslation(mapping_mod.Mat4.identity(), by);
}

fn withTranslation(transform: mapping_mod.Mat4, by: taxonomy_mod.Point3) mapping_mod.Mat4 {
    var result = transform;
    for (by, 0..) |x, axis| result.m[4 * axis + 3] = x;
    return result;
}

/// Build an item about a nearby point, which the caller keeps in f64. Its
/// openings are cut in the same frame.
fn propagateResourceDetail(err: anyerror, from: *const diagnostics.Issues, to: ?*diagnostics.Issues) error{ OutOfMemory, GeometryTooLarge }!void {
    if (err == error.GeometryTooLarge and from.has(.resource_limit)) {
        const sub = from.subId(.resource_limit, .resource_limit);
        if (sub != 0) diagnostics.noteDetail(to, .resource_limit, .resource_limit, sub);
    }
    try errors.propagateResource(err);
}

fn anchoredMesh(
    context: *const PreparationContext,
    mesh_alloc: std.mem.Allocator,
    openings_index: *const void_graph_mod.OpeningsIndex,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    item: EntityInstance,
    transform: mapping_mod.Mat4,
    host: ?EntityInstance,
    subtract_voids: bool,
    placement: mapping_mod.Mat4,
    at: taxonomy_mod.Point3,
    issues: ?*diagnostics.Issues,
    measured: *?absolute.Bound,
) Error!?Mesh {
    const local = mapping_mod.Mat4.mul(translationBy(vec.scale(at, -1)), transform);
    const frame = mapping_mod.Mat4.mul(placement, translationBy(at));
    return mapBodyItemMeshUncached(mesh_alloc, openings_index, file, alloc, item, local, host, subtract_voids, frame, null, issues, context.curve_quality, measured, context.cancellation) catch |err| {
        try errors.propagateResource(err);
        return null;
    };
}

/// A solid's Position belongs to the product frame. Its profile and axis
/// belong to the solid frame, so walking the first profile point instead can
/// miss the entire translation. For a difference, follow the host operand.
/// `limit` is the binary32 spacing in metres beyond which a position is distant.
fn distantSolidOrigin(file: *const IfcFile, root: EntityInstance, strict_unit_scale: ?f64, allow_faceted: bool, limit: f64) ?taxonomy_mod.Point3 {
    const tolerance = @import("render_tolerance.zig");
    var solid = root;
    if (solid.isType("IFCCSGSOLID")) solid = file.refAt(solid, 0) orelse return null;
    var remaining: usize = poly.max_nodes;
    while (solid.isType("IFCBOOLEANRESULT") or solid.isType("IFCBOOLEANCLIPPINGRESULT")) {
        if (remaining == 0) return null;
        remaining -= 1;
        solid = file.refAt(solid, 1) orelse return null;
    }
    const swept = solid.isType("IFCEXTRUDEDAREASOLID") or solid.isType("IFCREVOLVEDAREASOLID") or
        mapping_mod.sameType(solid.type_name, "IFCEXTRUDEDAREASOLIDTAPERED");
    const faceted = !swept and primitives.kind(solid) == null and allow_faceted and ordinaryFacetedItem(solid);
    const point: taxonomy_mod.Point3 = if (swept or primitives.kind(solid) != null) blk: {
        const position = file.refAt(solid, if (swept) 1 else 0) orelse return null;
        const location = file.refAt(position, 0) orelse return null;
        break :blk (file.cartesianPointAt(location.id) orelse return null).c;
    } else if (faceted) blk: {
        break :blk sourcePoint(file, solid) orelse return null;
    } else return null;
    if (!std.math.isFinite(point[0]) or !std.math.isFinite(point[1]) or !std.math.isFinite(point[2])) return null;
    const magnitude = @max(@abs(point[0]), @abs(point[1]), @abs(point[2]));
    if (!std.math.isFinite(magnitude) or magnitude == 0) return null;
    const scale = strict_unit_scale orelse return null;
    if (!(tolerance.step(magnitude) * scale > limit)) return null;
    if (!solid.isType("IFCREVOLVEDAREASOLID")) return point;

    // A remote Position can cancel a large profile offset. Project onto the
    // axis so the starting radius never becomes a translation of the mesh.
    const profile = file.refAt(solid, 0) orelse return point;
    if (!profile.isType("IFCARBITRARYCLOSEDPROFILEDEF") and !profile.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) return point;
    const outer = file.refAt(profile, 2) orelse return point;
    if (!outer.isType("IFCPOLYLINE")) return point;
    const position = file.refAt(solid, 1) orelse return point;
    const frame = mapping_mod.strictAxisPlacementTransform(file, position.id) orelse return point;
    const line = file.refAt(solid, 2) orelse return point;
    const location = file.refAt(line, 0) orelse return point;
    const origin = (file.cartesianPointAt(location.id) orelse return point).c;
    const direction = mapping_mod.strictPlacementDirection(file, line, 1, 3, .{ 0, 1, 0 }) orelse return point;
    var budget: usize = 2;
    const vertex = firstPoint(file, outer, &budget) orelse return point;
    const anchor = projectToAxis(frame.transformPoint(origin), frame.transformVec(direction), frame.transformPoint(.{ vertex[0], vertex[1], 0 })) orelse return point;
    for (anchor) |v| if (!std.math.isFinite(v)) return point;
    // Require cancellation in the same component. Elevation alone can
    // trigger distant storage even when XY are below the distance cutoff.
    for (point, anchor) |from, to| {
        if (@abs(to) < @min(@abs(from), @abs(from - to))) return anchor;
    }
    return point;
}

/// Some f64 source point of a faceted or swept item, in the item's own frame.
fn sourcePoint(file: *const IfcFile, item: EntityInstance) ?taxonomy_mod.Point3 {
    const swept = swept_area_solid.supports(item);
    const root = if (swept) file.refAt(item, 2) orelse return null else item;
    var budget: usize = 256;
    const point = firstPoint(file, root, &budget) orelse return null;
    if (!swept) return point;
    const position = file.refAt(item, 1) orelse return point;
    return (mapping_mod.strictAxisPlacementTransform(file, position.id) orelse return null).transformPoint(point);
}

fn pointAtIndex3D(file: *const IfcFile, list_id: u64, zero_based: usize) ?taxonomy_mod.Point3 {
    const point: taxonomy_mod.Point3 = if (file.cursorById(list_id)) |cursor| blk: {
        var points = cursor.cartesianPointList3DCoordinates() orelse return null;
        var idx: usize = 0;
        while (points.next()) |pt| : (idx += 1) {
            if (idx == zero_based) break :blk pt;
        }
        return null;
    } else blk: {
        const list = file.byId(list_id) orelse return null;
        if (!list.isType("IFCCARTESIANPOINTLIST3D")) return null;
        const rows = list.listAt(0) orelse return null;
        if (zero_based >= rows.len) return null;
        const coords = switch (rows[zero_based].value) {
            .list => |l| l,
            else => return null,
        };
        if (coords.len != 3) return null;
        break :blk .{
            coords[0].value.asReal() orelse return null,
            coords[1].value.asReal() orelse return null,
            coords[2].value.asReal() orelse return null,
        };
    };
    if (!std.math.isFinite(point[0]) or !std.math.isFinite(point[1]) or !std.math.isFinite(point[2])) return null;
    return point;
}

fn resolveLazyPnIndex(pn_attr: ?@import("../parser/lazy_value.zig").Value, one_based: u32) ?usize {
    if (one_based == 0) return null;
    const pn = pn_attr orelse return one_based - 1;
    if (pn.kind == .omitted) return one_based - 1;
    if (pn.kind != .list) return null;
    const entry = pn.child(one_based - 1) orelse return null;
    if (entry.kind != .integer or entry.integer <= 0) return null;
    return std.math.cast(usize, entry.integer - 1);
}

fn argInt(v: entity_mod.ArgumentValue) ?i64 {
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

fn resolveDecodedPnIndex(pn_list: ?[]const entity_mod.Argument, one_based: i64) ?usize {
    if (one_based <= 0) return null;
    const idx = std.math.cast(usize, one_based - 1) orelse return null;
    const pn = pn_list orelse return idx;
    if (idx >= pn.len) return null;
    const mapped = argInt(pn[idx].value) orelse return null;
    if (mapped <= 0) return null;
    return std.math.cast(usize, mapped - 1);
}

fn firstTriangulatedFaceSetPoint(file: *const IfcFile, e: EntityInstance) ?taxonomy_mod.Point3 {
    const is_tin = e.isType("IFCTRIANGULATEDIRREGULARNETWORK");
    if (file.cursorById(e.id)) |cursor| {
        const cpl_id = cursor.refAt(0) orelse return null;
        const pn_attr = cursor.attribute(4);
        const flags_attr = if (is_tin) cursor.attribute(5) else null;
        if (cursor.triangulatedFaceCoordIndices()) |coord_init| {
            var coord_indices = coord_init;
            var face_i: u32 = 0;
            while (coord_indices.next()) |tri| : (face_i += 1) {
                if (flags_attr) |fa| if (fa.kind == .list) {
                    if (fa.child(face_i)) |fv| if (fv.kind == .integer and fv.integer < 0) continue;
                };
                for (tri) |one_based| {
                    const target = resolveLazyPnIndex(pn_attr, one_based) orelse continue;
                    if (pointAtIndex3D(file, cpl_id, target)) |pt| return pt;
                }
            }
            return null;
        }
        const coord_attr = cursor.attribute(3) orelse return null;
        if (coord_attr.kind != .list) return null;
        var face_i: u32 = 0;
        while (coord_attr.child(face_i)) |tri_attr| : (face_i += 1) {
            if (flags_attr) |fa| if (fa.kind == .list) {
                if (fa.child(face_i)) |fv| if (fv.kind == .integer and fv.integer < 0) continue;
            };
            if (tri_attr.kind != .list) continue;
            var vi: u32 = 0;
            while (tri_attr.child(vi)) |entry| : (vi += 1) {
                if (entry.kind != .integer or entry.integer <= 0) continue;
                const one_based = std.math.cast(u32, entry.integer) orelse continue;
                const target = resolveLazyPnIndex(pn_attr, one_based) orelse continue;
                if (pointAtIndex3D(file, cpl_id, target)) |pt| return pt;
            }
        }
        return null;
    }
    const cpl_id = e.refIdAt(0) orelse return null;
    const coord_index = e.listAt(3) orelse return null;
    const pn_list = e.listAt(4);
    const flags_list = if (is_tin) e.listAt(5) else null;
    for (coord_index, 0..) |tri_arg, face_i| {
        if (flags_list) |fl| if (face_i < fl.len) {
            if (argInt(fl[face_i].value)) |fv| if (fv < 0) continue;
        };
        const idxs = switch (tri_arg.value) {
            .list => |l| l,
            else => continue,
        };
        for (idxs) |arg| {
            const one_based = argInt(arg.value) orelse continue;
            const target = resolveDecodedPnIndex(pn_list, one_based) orelse continue;
            if (pointAtIndex3D(file, cpl_id, target)) |pt| return pt;
        }
    }
    return null;
}

fn firstPolygonalFacePoint(
    file: *const IfcFile,
    cpl_id: u64,
    face_id: u64,
    pn_lazy: ?@import("../parser/lazy_value.zig").Value,
    pn_decoded: ?[]const entity_mod.Argument,
) ?taxonomy_mod.Point3 {
    // Handle both cursor-backed and decoded IfcIndexedPolygonalFace /
    // IfcIndexedPolygonalFaceWithVoids children regardless of whether the
    // parent IfcPolygonalFaceSet is cursor-backed or decoded.
    if (file.cursorById(face_id)) |face_cursor| {
        if (face_cursor.indexedPolygonalFaceCoordIndices()) |idx_init| {
            var idx_it = idx_init;
            while (idx_it.next()) |one_based| {
                const target = if (pn_lazy != null)
                    resolveLazyPnIndex(pn_lazy, one_based)
                else
                    resolveDecodedPnIndex(pn_decoded, @intCast(one_based));
                if (pointAtIndex3D(file, cpl_id, target orelse continue)) |pt| return pt;
            }
            return null;
        }
        const coord_attr = face_cursor.attribute(0) orelse return null;
        if (coord_attr.kind != .list) return null;
        var ci: u32 = 0;
        while (coord_attr.child(ci)) |entry| : (ci += 1) {
            if (entry.kind != .integer or entry.integer <= 0) continue;
            const target = if (pn_lazy != null) blk: {
                const one_based = std.math.cast(u32, entry.integer) orelse continue;
                break :blk resolveLazyPnIndex(pn_lazy, one_based);
            } else resolveDecodedPnIndex(pn_decoded, entry.integer);
            if (pointAtIndex3D(file, cpl_id, target orelse continue)) |pt| return pt;
        }
        return null;
    }
    const face = file.byId(face_id) orelse return null;
    const coord_idx = face.listAt(0) orelse return null;
    for (coord_idx) |arg| {
        const one_based_i = argInt(arg.value) orelse continue;
        const target = if (pn_lazy != null) blk: {
            const one_based = std.math.cast(u32, one_based_i) orelse continue;
            break :blk resolveLazyPnIndex(pn_lazy, one_based);
        } else resolveDecodedPnIndex(pn_decoded, one_based_i);
        if (pointAtIndex3D(file, cpl_id, target orelse continue)) |pt| return pt;
    }
    return null;
}

fn firstPolygonalFaceSetPoint(file: *const IfcFile, e: EntityInstance) ?taxonomy_mod.Point3 {
    if (file.cursorById(e.id)) |cursor| {
        const cpl_id = cursor.refAt(0) orelse return null;
        const pn_attr = cursor.attribute(3);
        var faces = cursor.refListAt(2) catch return null;
        while (faces.next() catch null) |face_id| {
            if (firstPolygonalFacePoint(file, cpl_id, face_id, pn_attr, null)) |pt| return pt;
        }
        return null;
    }
    const cpl_id = e.refIdAt(0) orelse return null;
    const faces = e.listAt(2) orelse return null;
    const pn_list = e.listAt(3);
    for (faces) |face_arg| {
        const face_id = face_arg.value.asRef() orelse continue;
        if (firstPolygonalFacePoint(file, cpl_id, face_id, null, pn_list)) |pt| return pt;
    }
    return null;
}

/// Depth first, so that a shell leads to a corner of its first face.
/// Alignment gradient/cant curves store station-elevation or roll offsets in
/// attribute 0 (`Segments`) and world/map XY in attribute 2 (`BaseCurve`), so
/// follow `BaseCurve` first to obtain a genuine world anchor point.
fn firstPoint(file: *const IfcFile, e: EntityInstance, budget: *usize) ?taxonomy_mod.Point3 {
    if (budget.* == 0) return null;
    budget.* -= 1;
    if (e.isType("IFCCARTESIANPOINT")) return (file.cartesianPointAt(e.id) orelse return null).c;
    if (isTriangulatedFaceSet(e.type_name)) return firstTriangulatedFaceSetPoint(file, e);
    if (e.isType("IFCPOLYGONALFACESET")) return firstPolygonalFaceSetPoint(file, e);
    if (e.isType("IFCCARTESIANPOINTLIST3D")) return pointAtIndex3D(file, e.id, 0);
    if (file.faceBoundRefsAt(e.id)) |bounds| {
        for (bounds) |bid| {
            if (file.byId(bid)) |child| {
                if (firstPoint(file, child, budget)) |point| return point;
            }
        }
        return null;
    }
    if (file.faceBoundLoopRefAt(e.id)) |loop_id| {
        if (file.byId(loop_id)) |child| return firstPoint(file, child, budget);
        return null;
    }
    if (file.polyLoopAt(e.id)) |pts| {
        for (pts) |pid| {
            if (file.cartesianPointAt(pid)) |pt| return pt.c;
        }
        return null;
    }
    if (e.isType("IFCGRADIENTCURVE") or e.isType("IFCSEGMENTEDREFERENCECURVE")) {
        if (file.refAt(e, 2)) |base| {
            if (firstPoint(file, base, budget)) |point| {
                if (e.isType("IFCGRADIENTCURVE") and point[2] == 0) {
                    if (e.listAt(0)) |segs| if (segs.len != 0) if (segs[0].value.asRef()) |sid| {
                        if (file.byId(sid)) |seg| if (firstPoint(file, seg, budget)) |sp| {
                            return .{ point[0], point[1], sp[1] };
                        };
                    };
                }
                return point;
            }
        }
    }
    if (e.args.len == 0) {
        if (file.cursorById(e.id)) |cursor| {
            const count = cursor.attrCount();
            for (0..count) |i| {
                const idx: u16 = std.math.cast(u16, i) orelse break;
                if (cursor.refAt(idx)) |ref_id| {
                    if (file.byId(ref_id)) |child| {
                        if (firstPoint(file, child, budget)) |point| return point;
                    }
                } else if (cursor.refListAt(idx) catch null) |refs_init| {
                    var refs = refs_init;
                    while (refs.next() catch null) |ref_id| {
                        if (file.byId(ref_id)) |child| {
                            if (firstPoint(file, child, budget)) |point| return point;
                        }
                    }
                }
            }
            return null;
        }
    }
    for (0..e.args.len) |i| {
        if (file.refAt(e, i)) |child| {
            if (firstPoint(file, child, budget)) |point| return point;
        } else if (e.listAt(i)) |list| for (list) |entry| {
            const id = entry.value.asRef() orelse break;
            if (firstPoint(file, file.byId(id) orelse continue, budget)) |point| return point;
        };
    }
    return null;
}

// IfcBooleanOperand SELECT roots from codegen/schemas/*.exp. Generated
// inheritance tables include every legal concrete subtype in each release.
fn legalBooleanOperand(file: *const IfcFile, item: EntityInstance) bool {
    const Schema = @import("../schema/metadata.zig").Schema;
    const schema = Schema.forName(file.header.schema_name orelse "IFC4") orelse return true;
    const actual = schema.entityIndex(item.type_name) orelse return false;
    for ([_][]const u8{ "IFCBOOLEANRESULT", "IFCCSGPRIMITIVE3D", "IFCHALFSPACESOLID", "IFCSOLIDMODEL", "IFCTESSELLATEDFACESET" }) |root| {
        if (schema.entityIndex(root)) |base| if (schema.isA(actual, base)) return true;
    }
    return false;
}

/// A reduced display surface cannot stand in for an exact Boolean operand.
/// Decide before entering CSG so it cannot re-tessellate the host or fall
/// back to cutting the display mesh when that tessellation exceeds a limit.
fn finishHostMesh(mesh_alloc: std.mem.Allocator, openings: *const void_graph_mod.OpeningsIndex, file: *IfcFile, host: EntityInstance, item: EntityInstance, accum: mapping_mod.Mat4, original: ?Mesh, placement: mapping_mod.Mat4, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, error_out: ?*?absolute.Bound, reduced_surface: ?u64) Error!?Mesh {
    var mesh = original;
    errdefer if (mesh) |*m| m.deinit();
    if (mesh == null or mesh.?.nt == 0) return mesh;
    if (reduced_surface != null) {
        if (void_graph_mod.progressOf(openings, host.id)) |progress| @memset(progress.met, true);
        diagnostics.noteDetail(issues, .opening_fallback, .resource_limit, firstOpeningId(openings, host.id));
    } else {
        const result = try poly.subtractOpenings(mesh_alloc, openings, file, host, item, accum, &mesh, placement, issues, quality, error_out);
        if (!result.incomplete) return mesh;
    }
    if (issues == null and !accum.isIdentity()) return error.IncompleteGeometry;
    return mesh;
}

fn mapBodyItemMeshWithBooleans(
    mesh_alloc: std.mem.Allocator,
    openings_index: *const void_graph_mod.OpeningsIndex,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    item: EntityInstance,
    accum: mapping_mod.Mat4,
    host: ?EntityInstance,
    subtract_voids: bool,
    placement: mapping_mod.Mat4,
    analytic_out: ?*?AnalyticExtrude,
    issues: ?*diagnostics.Issues,
    quality: ?curve_quality.Resolved,
    error_out: ?*?absolute.Bound,
    cancellation: ?*const Cancellation,
) Error!?Mesh {
    const diagnostic_context = diagnostics.enter(issues, item.id);
    defer diagnostics.leave(issues, diagnostic_context);
    const tn = item.type_name;
    const affine = AffineFrame.init(accum) orelse {
        diagnostics.noteDetail(issues, .invalid_placement, .invalid_placement, item.id);
        return error.IncompleteGeometry;
    };
    if (issues == null and invalidSolidPlacement(file, item)) return error.IncompleteGeometry;
    // Openings cut the finished item, whatever it is made of. Only a sweep can
    // take them up in its profile first.
    const boolean = item.isType("IFCBOOLEANCLIPPINGRESULT") or item.isType("IFCBOOLEANRESULT");
    const advanced = mapping_mod.isAdvancedBrep(item);
    const surface_model_host = item.isType("IFCSHELLBASEDSURFACEMODEL") or item.isType("IFCFACEBASEDSURFACEMODEL");
    const cut_host = if (subtract_voids and !boolean and !item.isType("IFCEXTRUDEDAREASOLID") and host != null and openings_index.contains(host.?.id)) host else null;
    if (!advanced and !surface_model_host) if (cut_host) |h| {
        const mesh = try mapBodyItemMeshWithBooleans(mesh_alloc, openings_index, file, alloc, item, accum, h, false, placement, null, issues, quality, error_out, cancellation);
        return finishHostMesh(mesh_alloc, openings_index, file, h, item, accum, mesh, placement, issues, quality, error_out, null);
    };

    if (std.ascii.eqlIgnoreCase(tn, "IFCEXTRUDEDAREASOLID")) {
        const local_quality = transformedQuality(quality, placement, accum, issues) catch |err| {
            try errors.propagateResource(err);
            return null;
        };
        var pending_openings = false;
        var incomplete_profile = false;
        const host_openings: ?HostOpenings = if (subtract_voids) if (host) |h| .{
            .host = h,
            .index = openings_index,
            .world_to_host = placement.invertOrthonormal(),
            .quality = quality,
            .pending = &pending_openings,
        } else null else null;
        // Profiles with their own voids can also have IfcRelVoidsElement openings.
        const void_mesh = try mapExtrudeWithVoidsMeshMeasured(mesh_alloc, file, alloc, item, accum, issues, local_quality, host_openings, &incomplete_profile, error_out, if (error_out != null) host else null);
        if (void_mesh != null) {
            var mesh = void_mesh;
            errdefer mesh.?.deinit();
            if (incomplete_profile and issues == null) return error.IncompleteGeometry;
            if (pending_openings) {
                const result = try poly.subtractOpenings(mesh_alloc, openings_index, file, host.?, item, accum, &mesh, placement, issues, quality, null);
                if (result.incomplete and issues == null) return error.IncompleteGeometry;
                if (result.cut_any) if (error_out) |out| {
                    out.* = null;
                };
            }
            return mesh;
        }
        if (incomplete_profile and issues == null) return error.IncompleteGeometry;
        // Disconnected closed profiles form separate solids. Reuse the ordinary
        // extrusion path so openings are applied to every intersected component.
        if (file.refAt(item, 0)) |profile| {
            if (profile.isType("IFCCOMPOSITEPROFILEDEF") and item.args.len == 4) composite: {
                const parts = profile.listAt(2) orelse break :composite;
                if (parts.len < 2) break :composite;
                if (mapping_mod.rectanglePair(file, profile)) |pair| {
                    if (pair != .separate) break :composite;
                } else {
                    for (parts) |part| {
                        const component = file.byId(part.value.asRef() orelse break :composite) orelse break :composite;
                        if (!component.isType("IFCARBITRARYCLOSEDPROFILEDEF")) break :composite;
                    }
                }
                var pieces: std.ArrayListUnmanaged(Mesh) = .empty;
                errdefer {
                    for (pieces.items) |*piece| piece.deinit();
                    pieces.deinit(alloc);
                }
                try pieces.ensureTotalCapacity(alloc, parts.len);
                var combined: absolute.Bound = .{ 0, 0, 0 };
                var all_measured = true;
                for (parts) |part| {
                    var bound: ?absolute.Bound = null;
                    var component = item;
                    const args = [_]@TypeOf(part){ part, item.args[1], item.args[2], item.args[3] };
                    component.args = &args;
                    const piece = (mapBodyItemMeshWithBooleans(mesh_alloc, openings_index, file, alloc, component, accum, host, subtract_voids, placement, null, issues, quality, if (error_out != null) &bound else null, cancellation) catch |failure| retry: {
                        if (failure != error.IncompleteGeometry or host == null or !accum.isIdentity() or error_out == null) return failure;
                        break :retry try retryExtrudeWithContextPrecision(mesh_alloc, alloc, file, host.?, component, false, accum, accum, placement, placement, subtract_voids and openings_index.contains(host.?.id), null, quality, false, &bound);
                    }) orelse return error.IncompleteGeometry;
                    if (bound) |b| {
                        for (&combined, b) |*axis, value| axis.* = @max(axis.*, value);
                    } else all_measured = false;
                    pieces.appendAssumeCapacity(piece);
                }
                if (all_measured) if (error_out) |out| {
                    out.* = combined;
                };
                return pure_mesh_mod.mergePieces(mesh_alloc, alloc, &pieces) catch |err| {
                    try errors.propagateResource(err);
                    return error.IncompleteGeometry;
                };
            }
        }
        var sampling = local_quality;
        var samples = curve_quality.Samples{ .tolerance = 0 };
        defer samples.ranges.deinit(alloc);
        if (sampling) |*q| if (q.chord_error) |chord| {
            // A host and its openings require a common storage frame.
            // Retain the existing joint recentering check for that case.
            if (!(subtract_voids and host != null and openings_index.contains(host.?.id))) q.samples = &samples;
            samples.tolerance = chord;
        };
        const node = mapping_mod.mapExtrudedAreaSolidWithQuality(file, alloc, item, issues, sampling) catch |err| {
            if (err == error.MalformedGeometry) return error.IncompleteGeometry;
            try errors.propagateResource(err);
            return null;
        };
        const n = node orelse return null;
        if (n != .extrude) return null;
        const ex = try transformExtrude(alloc, n.extrude, accum);
        defer alloc.free(ex.base_loop);
        var used_precision = false;
        try checkSampledExtrudeCoordinates(alloc, file, if (error_out != null) host else null, item, ex.base_loop, ex.dir, ex.depth, &used_precision, &samples);
        if (subtract_voids) {
            if (host) |h| {
                const world_to_host = placement.invertOrthonormal();
                if (try tessellateCompatibleHostVoids(
                    file,
                    alloc,
                    h,
                    ex,
                    &.{},
                    world_to_host,
                    openings_index,
                    mesh_alloc,
                    issues,
                    quality,
                )) |mesh| {
                    if (used_precision) {
                        var unsupported = mesh;
                        unsupported.deinit();
                        return error.IncompleteGeometry;
                    }
                    return mesh;
                }
                const required_host_precision = if (used_precision) (ordinaryExtrusionPrecision(alloc, file, h, item, false) catch |err| switch (err) {
                    error.InvalidContext, error.IncompleteGeometry => return error.IncompleteGeometry,
                    error.OutOfMemory => return error.OutOfMemory,
                    error.GeometryTooLarge => return error.GeometryTooLarge,
                }) orelse return error.IncompleteGeometry else @as(?f64, null);
                if (openings_index.contains(h.id)) {
                    var cut: ?Mesh = null;
                    var bound: ?absolute.Bound = .{ 0, 0, 0 };
                    const result = try poly.subtractOpenings(mesh_alloc, openings_index, file, h, item, accum, &cut, placement, issues, quality, &bound);
                    if (cut) |*mesh| {
                        errdefer mesh.deinit();
                        if (required_host_precision) |precision| if (!absolute.within(bound.?, precision)) return error.IncompleteGeometry;
                        if (result.incomplete and issues == null and !accum.isIdentity()) return error.IncompleteGeometry;
                        return mesh.*;
                    }
                }
                if (issues == null and !accum.isIdentity() and openings_index.contains(h.id)) return error.IncompleteGeometry;
            }
        }
        // Degrade to uncut extrude when void subtraction fails.
        var mesh = pure_mesh_mod.tessellateExtrude(
            mesh_alloc,
            alloc,
            ex.base_loop,
            ex.dir,
            ex.depth,
        ) catch |err| {
            try errors.propagateExtrude(err);
            return null;
        };
        errdefer mesh.deinit();
        if (error_out) |out| {
            // Slanted sweeps and large sampled curves that pass the ordinary
            // screen keep using it; only precision-assisted extrusions need
            // the measured domain beyond the 256-point fast path.
            if (used_precision or (sweepsAlongAxis(ex.dir) and ex.base_loop.len <= stack_precision_profile_points)) _ = try measureExtrudeOutput(alloc, ex, mesh, out);
        }
        if (used_precision and (if (error_out) |out| out.* == null else true)) return error.IncompleteGeometry;
        if (analytic_out) |out| if (isSimilarity(accum)) {
            out.* = try buildAnalyticExtrude(mesh_alloc, ex.base_loop, ex.dir, ex.depth);
        };
        return mesh;
    }

    if (std.ascii.eqlIgnoreCase(tn, "IFCREVOLVEDAREASOLID")) {
        const local_quality = transformedQuality(quality, placement, accum, issues) catch |err| {
            try errors.propagateResource(err);
            return null;
        };
        const rs = mapping_mod.mapRevolvedAreaSolidWithQuality(file, alloc, item, issues, local_quality) catch |err| {
            try errors.propagateResource(err);
            return null;
        };
        const r = rs orelse return null;
        defer r.deinit(alloc);
        // Rotation does not commute with a general affine map. Construct the
        // revolution in its original frame, then transform the resulting mesh.
        // Shift to the point on the axis nearest the profile before f32
        // tessellation. Axis placements may be far along the same axis line.
        const anchor = revolutionAnchor(r) orelse return null;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const local_loops = try arena.allocator().alloc([]const taxonomy_mod.Point3, 1 + r.inner_loops.len);
        for (local_loops, 0..) |*local, ring| {
            const loop = if (ring == 0) r.base_loop else r.inner_loops[ring - 1];
            const points = try arena.allocator().alloc(taxonomy_mod.Point3, loop.len);
            for (loop, points) |point, *p| p.* = vec.sub(point, anchor);
            local.* = points;
        }
        const mapped_origin = accum.transformPoint(anchor);
        var rebased = accum;
        rebased.m[3] = mapped_origin[0];
        rebased.m[7] = mapped_origin[1];
        rebased.m[11] = mapped_origin[2];
        const stretch = curve_quality.stretchBound(accum.m) catch |err| {
            try errors.propagateResource(err);
            diagnostics.noteDetail(issues, .invalid_placement, .invalid_placement, item.id);
            return error.IncompleteGeometry;
        };
        const legacy_deflection = 0.1 / stretch;
        if (!std.math.isFinite(legacy_deflection) or legacy_deflection <= 0) return error.GeometryTooLarge;
        var mesh = pure_mesh_mod.tessellateRebasedRevolution(
            mesh_alloc,
            alloc,
            local_loops[0],
            local_loops[1..],
            .{ 0, 0, 0 },
            r.axis_dir,
            r.angle,
            legacy_deflection,
            0.5,
            local_quality,
            .{ .anchor = anchor, .origin = r.axis_pt, .input = r.axis_input },
        ) catch |err| fallback: {
            try errors.propagateResource(err);
            break :fallback null;
        } orelse return null;
        if (!applyAffineMesh(&mesh, rebased, affine, null) or !nondegenerateMeshTriangles(mesh)) {
            mesh.deinit();
            diagnostics.noteDetail(issues, .invalid_geometry, .precision_loss, item.id);
            return error.IncompleteGeometry;
        }
        return mesh;
    }

    if (advanced) {
        const local_quality = transformedQuality(quality, placement, accum, issues) catch |err| {
            try errors.propagateResource(err);
            return null;
        };
        const brep = mapping_mod.advanced_brep;
        var work = Work{ .cancellation = cancellation };
        var open = false;
        var reduced_surface: ?u64 = null;
        const faces = brep.collectForDisplay(file, alloc, item, accum, local_quality, &work, &reduced_surface) catch |err| recover: {
            const culprit = reduced_surface orelse item.id;
            reduced_surface = null;
            if (err == error.GeometryTooLarge) diagnostics.noteDetail(issues, .resource_limit, .resource_limit, culprit);
            try errors.propagateResource(err);
            const unsupported = err == error.UnsupportedEntity;
            diagnostics.noteDetail(issues, if (unsupported) .unsupported_item else .invalid_geometry, if (unsupported) .unsupported_type else .invalid_attribute, if (unsupported) culprit else item.id);
            // Whatever a repair draws, the source stays defective: keep the
            // diagnostic, and never use such geometry as a Boolean operand or
            // opening. From the least change to the source to the greatest.
            if (err != error.MalformedGeometry or item.isType("IFCADVANCEDBREPWITHVOIDS")) return null;
            if (@import("advanced_intersection.zig").recover(file, alloc, item, accum, local_quality, &work)) |solid| break :recover solid else |failed| try errors.propagateResource(failed);
            if (@import("advanced_wedge.zig").recover(file, alloc, item, accum, local_quality, &work)) |solid| break :recover solid else |failed| try errors.propagateResource(failed);
            open = true;
            break :recover brep.collectOpen(file, alloc, item, accum, local_quality, &work) catch |failed| {
                try errors.propagateResource(failed);
                return null;
            };
        } orelse return null;
        defer alloc.free(faces.verts);
        defer alloc.free(faces.tris);
        if (reduced_surface) |id| diagnostics.noteDetail(issues, .resource_limit, .resource_limit, id);
        var mesh = (try buildMeshFromIndexedFaceted(mesh_alloc, faces, error_out)) orelse return null;
        if (affine.reflected) reverseMeshOrientation(&mesh);
        if (!nondegenerateMeshTriangles(mesh) or (!open and !closedMeshHasVolume(mesh))) {
            mesh.deinit();
            diagnostics.noteDetail(issues, .invalid_geometry, .precision_loss, item.id);
            return error.IncompleteGeometry;
        }
        if (cut_host) |h| return finishHostMesh(mesh_alloc, openings_index, file, h, item, accum, mesh, placement, issues, quality, error_out, reduced_surface);
        return mesh;
    }

    if (mapping_mod.isFacetedBrep(item) or
        std.ascii.eqlIgnoreCase(tn, "IFCSHELLBASEDSURFACEMODEL") or
        std.ascii.eqlIgnoreCase(tn, "IFCFACEBASEDSURFACEMODEL") or
        std.ascii.eqlIgnoreCase(tn, "IFCPOLYGONALFACESET") or
        isTriangulatedFaceSet(tn) or
        std.ascii.eqlIgnoreCase(tn, "IFCTESSELLATEDFACESET"))
    {
        // Even without a report, the caller must not receive a partial face
        // set as successful geometry after a malformed face was dropped.
        var local_issues: diagnostics.Issues = .{};
        const track_unreported = issues == null and item.isType("IFCPOLYGONALFACESET");
        const observed: ?*diagnostics.Issues = if (track_unreported) &local_issues else issues;
        const surface_model = std.ascii.eqlIgnoreCase(tn, "IFCSHELLBASEDSURFACEMODEL") or
            std.ascii.eqlIgnoreCase(tn, "IFCFACEBASEDSURFACEMODEL");
        const local_quality = if (surface_model) blk: {
            const base_quality: ?curve_quality.Resolved = quality orelse (curve_quality.Resolved.init(file, .{
                .chord_error_metres = 0.0005,
                .max_angle_radians = 0.35,
                .max_segments = 4096,
            }) catch |err| switch (err) {
                error.GeometryTooLarge => return error.GeometryTooLarge,
                error.InvalidOptions => return null,
            });
            break :blk transformedQuality(base_quality, placement, accum, issues) catch |err| {
                try errors.propagateResource(err);
                return null;
            };
        } else null;
        var reduced_surface: ?u64 = null;
        const f = mapping_mod.collectFacetedWithQuality(file, alloc, item, accum, observed, false, local_quality, true, &reduced_surface, cancellation) catch |err| {
            try errors.propagateResource(err);
            return null;
        };
        if (track_unreported and local_issues.has(.dropped_topology)) {
            if (f) |partial| {
                alloc.free(partial.verts);
                alloc.free(partial.tris);
                if (partial.tri_faces.len != 0) alloc.free(partial.tri_faces);
            }
            return error.IncompleteGeometry;
        }
        var mesh = build: {
            const source = f orelse return null;
            defer alloc.free(source.verts);
            defer alloc.free(source.tris);
            defer if (source.tri_faces.len != 0) alloc.free(source.tri_faces);

            // The per-master bump arena keeps every temporary until reset.
            // Its first spill reserves almost 100 MiB. Return the optional
            // adjacency tables to the mesh allocator as soon as the cut is
            // known, including on cancellation or allocation failure.
            var scratch = @import("../limited_allocator.zig").LimitedAllocator.init(mesh_alloc, 32 * 1024 * 1024);
            const recut = if (!isTriangulatedFaceSet(tn) and coplanar_recut.hasCandidateFaceted(source.verts, source.tris)) cut: {
                const unit_scale = @import("../units.zig").resolveLengthStrict(file) orelse 1.0;
                break :cut coplanar_recut.recutFaceted(scratch.allocator(), source.verts, source.tris, source.tri_faces, unit_scale, cancellation) catch null;
            } else null;
            defer if (recut) |tris| scratch.allocator().free(tris);
            var faces = source;
            if (recut) |tris| faces.tris = tris;
            break :build (try buildMeshFromFaceted(mesh_alloc, alloc, faces, error_out)) orelse return null;
        };
        if (affine.reflected) reverseMeshOrientation(&mesh);
        if (surface_model) if (cut_host) |h| return finishHostMesh(mesh_alloc, openings_index, file, h, item, accum, mesh, placement, issues, quality, error_out, reduced_surface);
        return mesh;
    }

    const bounded_surface = @import("trimmed_surface.zig").supportsStandalone(item);
    if (bounded_surface) {
        const base_quality: ?curve_quality.Resolved = quality orelse (curve_quality.Resolved.init(file, .{
            .chord_error_metres = 0.0005,
            .max_angle_radians = 0.35,
            .max_segments = 4096,
        }) catch |err| switch (err) {
            error.GeometryTooLarge => return error.GeometryTooLarge,
            error.InvalidOptions => return null,
        });
        const local_quality = transformedQuality(base_quality, placement, accum, issues) catch |err| {
            try errors.propagateResource(err);
            return null;
        };
        var work = Work{ .cancellation = cancellation };
        var reduced_surface: ?u64 = null;
        const faces = @import("trimmed_surface.zig").collectStandalone(file, alloc, item, accum, local_quality, &work, &reduced_surface, issues != null) catch |err| {
            const culprit = reduced_surface orelse item.id;
            if (err == error.GeometryTooLarge) diagnostics.noteDetail(issues, .resource_limit, .resource_limit, culprit);
            try errors.propagateResource(err);
            if (err == error.UnsupportedEntity) {
                diagnostics.noteDetail(issues, .unsupported_item, .unsupported_type, culprit);
                return null;
            }
            diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, item.id);
            return error.IncompleteGeometry;
        };
        defer alloc.free(faces.verts);
        defer alloc.free(faces.tris);
        if (reduced_surface) |id| diagnostics.noteDetail(issues, .resource_limit, .resource_limit, id);
        var mesh = (try buildMeshFromIndexedFaceted(mesh_alloc, faces, error_out)) orelse return null;
        if (affine.reflected) reverseMeshOrientation(&mesh);
        if (!nondegenerateMeshTriangles(mesh)) {
            mesh.deinit();
            diagnostics.noteDetail(issues, .invalid_geometry, .precision_loss, item.id);
            return error.IncompleteGeometry;
        }
        return mesh;
    }

    const sectioned = @import("sectioned_solid.zig").supports(item);
    const surface = @import("swept_surface.zig").supports(item);
    if (sectioned or surface or swept_area_solid.supports(item)) {
        const local_quality = transformedQuality(quality, placement, accum, issues) catch |err| {
            try errors.propagateResource(err);
            return null;
        };
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const scratch = arena.allocator();
        var work = Work{ .cancellation = cancellation };
        const built = if (surface)
            @import("swept_surface.zig").build(file, scratch, item, local_quality)
        else if (sectioned)
            @import("sectioned_solid.zig").build(file, scratch, item, local_quality, &work) catch |err| retry: {
                // Default sampling divides even millimetre fillets by angle.
                // Along a long alignment that alone can exhaust the vertex
                // limit. Keep the same 0.5 mm chord error with fewer points on
                // small arcs. An explicit quality is a contract: never relax it.
                if (err != error.GeometryTooLarge or quality != null or work.cancelled()) break :retry err;
                const chordal = curve_quality.Resolved.init(file, .{
                    .chord_error_metres = 0.0005,
                    .max_angle_radians = 0.35,
                    .max_segments = 4096,
                }) catch break :retry err;
                // Without a trusted unit there is no chord error to keep.
                if (chordal.chord_error == null) break :retry err;
                const mapped = (transformedQuality(chordal, placement, accum, null) catch break :retry err).?;
                _ = arena.reset(.retain_capacity);
                break :retry @import("sectioned_solid.zig").build(file, scratch, item, mapped, &work);
            }
        else
            swept_area_solid.build(file, scratch, item, local_quality, &work);
        const solid = built catch |err| {
            try errors.propagateResource(err);
            if (err == error.UnsupportedDirectrix) {
                diagnostics.noteDetail(issues, .unsupported_item, .unsupported_curve, item.refIdAt(0).?);
                return null;
            }
            if (err == error.UnsupportedEntity or err == error.UnsupportedProfile) {
                diagnostics.noteDetail(issues, .unsupported_item, if (err == error.UnsupportedProfile) .unsupported_profile else .unsupported_type, item.id);
                return null;
            }
            diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, item.id);
            return error.IncompleteGeometry;
        };
        if (!accum.isIdentity()) for (@constCast(solid.verts)) |*p| {
            p.* = accum.transformPoint(p.*);
        };
        var mesh = (try buildMeshFromIndexedFaceted(mesh_alloc, solid, error_out)) orelse return null;
        if (affine.reflected) reverseMeshOrientation(&mesh);
        if (!nondegenerateMeshTriangles(mesh) or (!surface and !closedMeshHasVolume(mesh))) {
            mesh.deinit();
            diagnostics.noteDetail(issues, .invalid_geometry, .precision_loss, item.id);
            return error.IncompleteGeometry;
        }
        return mesh;
    }

    if (mapping_mod.isSweptDisk(item)) {
        const local_quality = transformedQuality(quality, placement, accum, issues) catch |err| {
            try errors.propagateResource(err);
            return null;
        };
        const built = try @import("swept_disk.zig").build(file, mesh_alloc, alloc, item, accum, local_quality, false, issues);
        return if (built) |value| value.mesh else null;
    }

    if (boolean) return try poly.evaluateBooleanTree(mesh_alloc, openings_index, file, item, accum, if (subtract_voids) host else null, placement, issues, quality, error_out);

    return mapAdditionalSolid(mesh_alloc, openings_index, file, alloc, item, accum, host, placement, issues, quality, error_out);
}

/// The point on the axis next to the profile, around which the mesh of a
/// revolution is stored first.
fn revolutionAnchor(r: mapping_mod.RevolvedSolid) ?taxonomy_mod.Point3 {
    return projectToAxis(r.axis_pt, r.axis_dir, r.base_loop[0]);
}

fn projectToAxis(origin: taxonomy_mod.Point3, direction: taxonomy_mod.Point3, point: taxonomy_mod.Point3) ?taxonomy_mod.Point3 {
    const axis = vec.normalize(direction) orelse return null;
    return vec.add(origin, vec.scale(axis, vec.dot(vec.sub(point, origin), axis)));
}

pub const PolyContext = struct {
    pub const bridge_holes = @import("bridge_holes.zig");
    pub const step_fixture = @import("../testing/step_fixture.zig");
    pub const step_parser = @import("../parser/parser.zig");
    pub const profiles = @import("../analytic/profiles.zig");
    pub const check_caps = checkOrdinaryExtrudeCoordinates;
    pub const check_holes = checkExtrudeHoleSeparation;
    pub const vec = @import("vec.zig");
    pub const wall_check = @import("wall_check.zig");
    pub const taxonomy = taxonomy_mod;
    pub const mapping = mapping_mod;
    pub const file = @import("../parser/ifc_file.zig");
    pub const entity = entity_mod;
    pub const mesh_ops = pure_mesh_mod;
    pub const GeomError = Error;
    pub const Instance = EntityInstance;
    pub const SchemaFile = IfcFile;
    pub const openings = void_graph_mod;
    pub const diagnostic = diagnostics;
    pub const quality_options = curve_quality;
    pub const primitive = primitives;
    pub const solid_position = additionalPosition;
    pub const is_closed = closedSolidItem;
    pub const invalid_placement = invalidSolidPlacement;
    pub const has_voids = hasVoidedProfile;
    pub const closed_faceted = closedFacetedItem;
    pub const ordinary_faceted = ordinaryFacetedItem;
    pub const Bound = absolute.Bound;
    pub const absolute_error = absolute;
    pub const ordinary_precision = ordinaryExtrusionPrecision;
    pub const add_bounds = absolute.add;
    pub const units = @import("../units.zig");
    pub const map_item = mapBodyItemMeshWithBooleans;
    pub const revolution_anchor = revolutionAnchor;
    pub const Work = @import("work.zig").Work;
    pub const reference = booleanReference;
    pub const legal_operand = legalBooleanOperand;
    pub const issue = booleanIssue;
    pub const transform_quality = transformedQuality;
    pub const affine = AffineFrame.init;
    pub const build_mesh = buildMeshFromIndexedFaceted;
    pub const errors_mod = errors;
    pub const MeshType = Mesh;
    pub const tapered = @import("tapered_extrude.zig");
    pub const swept_disk = @import("swept_disk.zig");
    pub const OpeningSkip = OpeningDisposition;
    pub const classify_opening = classifyNonCuttingOpening;
    pub const source_point = sourcePoint;
    pub const limit = @import("../limited_allocator.zig");
};
const poly = @import("poly_csg.zig");

const primitives = @import("csg_primitives.zig");

noinline fn mapAdditionalSolid(mesh_alloc: std.mem.Allocator, openings: *const void_graph_mod.OpeningsIndex, file: *IfcFile, alloc: std.mem.Allocator, item: EntityInstance, accum: mapping_mod.Mat4, host: ?EntityInstance, placement: mapping_mod.Mat4, issues: ?*diagnostics.Issues, quality: ?curve_quality.Resolved, error_out: ?*?absolute.Bound) Error!?Mesh {
    @branchHint(.cold);
    if (mapping_mod.sameType(item.type_name, "IFCCSGSOLID")) {
        const root = try booleanReference(file, item, 0, issues);
        if (root.isType("IFCBOOLEANRESULT") or root.isType("IFCBOOLEANCLIPPINGRESULT"))
            return try poly.evaluateBooleanTree(mesh_alloc, openings, file, root, accum, null, placement, issues, quality, error_out);
        if (primitives.kind(root) == null) return booleanIssue(issues, error.InvalidBoolean, .unexpected_type, root.id);
        return mapAdditionalSolid(mesh_alloc, openings, file, alloc, root, accum, host, placement, issues, quality, error_out);
    }
    const tapered = mapping_mod.sameType(item.type_name, "IFCEXTRUDEDAREASOLIDTAPERED");
    const kind = primitives.kind(item);
    if (!tapered and kind == null) return null;
    if (tapered) {
        const schema_name = file.header.schemaName() orelse "";
        if (std.ascii.eqlIgnoreCase(schema_name, "IFC2X3") or std.ascii.eqlIgnoreCase(schema_name, "IFC2X3TC1")) return null;
    }
    const pos = additionalPosition(file, item, tapered) orelse {
        diagnostics.noteDetail(issues, .invalid_placement, .invalid_placement, item.id);
        return error.IncompleteGeometry;
    };
    const transform = mapping_mod.Mat4.mul(accum, pos);
    const frame = AffineFrame.init(transform) orelse return error.IncompleteGeometry;
    const local_quality = transformedQuality(quality, placement, transform, issues) catch |err| {
        try errors.propagateResource(err);
        return error.IncompleteGeometry;
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var used_precision = false;
    var tapered_bound: ?absolute.Bound = null;
    const faces = (if (kind) |shape| primitives.build(arena.allocator(), item, shape, local_quality) else @import("tapered_extrude.zig").buildWithBound(file, arena.allocator(), item, transform, frame.reflected, local_quality, if (error_out != null) host else null, &used_precision, &tapered_bound)) catch |err| {
        try errors.propagateResource(err);
        switch (err) {
            error.InvalidDimension => diagnostics.noteDetail(issues, .invalid_geometry, .invalid_dimension, item.id),
            error.InvalidDirection => diagnostics.noteDetail(issues, .invalid_geometry, .invalid_direction, item.id),
            error.IncompleteGeometry => diagnostics.noteDetail(issues, .invalid_geometry, .precision_loss, item.id),
            error.UnsupportedEntity, error.UnsupportedProfile => {
                diagnostics.noteDetail(issues, .unsupported_item, .unsupported_profile, item.id);
                return null;
            },
            else => diagnostics.noteDetail(issues, .invalid_geometry, .invalid_attribute, item.id),
        }
        return error.IncompleteGeometry;
    };
    var mesh = (try buildMeshFromIndexedFaceted(mesh_alloc, faces, if (tapered) error_out else null)) orelse return error.IncompleteGeometry;
    errdefer mesh.deinit();
    if (tapered and used_precision) {
        if (error_out) |out| {
            if (tapered_bound) |tb| {
                if (out.*) |lb| {
                    out.* = .{ @max(tb[0], lb[0]), @max(tb[1], lb[1]), @max(tb[2], lb[2]) };
                } else out.* = tb;
            }
        }
    }
    if ((!tapered and !applyAffineMesh(&mesh, transform, frame, null)) or !nondegenerateMeshTriangles(mesh) or
        !(meshSignedVolume6(mesh) > 0) or (used_precision and (if (error_out) |out| out.* == null else true)))
    {
        diagnostics.noteDetail(issues, .invalid_geometry, .precision_loss, item.id);
        return error.IncompleteGeometry;
    }
    return mesh;
}

test "CSG wrapper is a clipping operand" {
    const a = std.testing.allocator;
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCBLOCK(#2,3.,4.,2.);",                "#4=IFCCSGSOLID(#3);",
        "#5=IFCCARTESIANPOINT((0.,0.,1.));",        "#6=IFCAXIS2PLACEMENT3D(#5,$,$);",
        "#7=IFCPLANE(#6);",                         "#8=IFCHALFSPACESOLID(#7,.T.);",
        "#9=IFCBOOLEANRESULT(.DIFFERENCE.,#4,#8);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(a, source, "clipped.ifc");
    defer file.deinit();
    const openings: void_graph_mod.OpeningsIndex = .empty;
    const identity = mapping_mod.Mat4.identity();
    var issues = diagnostics.Issues{};
    var clipped = (try mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(9).?, identity, null, false, identity, null, &issues, null, null, null)).?;
    defer clipped.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 72), meshSignedVolume6(clipped), 1e-5);
    try std.testing.expect(!issues.incomplete());
}

noinline fn additionalPosition(file: *const IfcFile, item: EntityInstance, tapered: bool) ?mapping_mod.Mat4 {
    @branchHint(.cold);
    const value = item.valueAt(if (tapered) 1 else 0) orelse return null;
    if (value == .omitted and tapered) return mapping_mod.Mat4.identity();
    const id = value.asRef() orelse return null;
    const pos = file.byId(id) orelse return null;
    if (!mapping_mod.sameType(pos.type_name, "IFCAXIS2PLACEMENT3D")) return null;
    return mapping_mod.strictAxisPlacementTransform(file, id);
}

noinline fn invalidAdditionalPlacement(file: *const IfcFile, item: EntityInstance) bool {
    @branchHint(.cold);
    const tapered = mapping_mod.sameType(item.type_name, "IFCEXTRUDEDAREASOLIDTAPERED");
    return (tapered or primitives.kind(item) != null) and additionalPosition(file, item, tapered) == null;
}

fn transformedQuality(quality: ?curve_quality.Resolved, placement: mapping_mod.Mat4, mapping_transform: mapping_mod.Mat4, issues: ?*diagnostics.Issues) curve_quality.Error!?curve_quality.Resolved {
    return if (quality) |requested| requested.withTransform(mapping_mod.Mat4.mul(placement, mapping_transform).m) catch |err| {
        diagnostics.noteDetail(issues, .invalid_geometry, .invalid_placement, 0);
        return err;
    } else null;
}

fn booleanIssue(issues: ?*diagnostics.Issues, err: Error, detail: diagnostics.Detail, sub_id: u64) Error {
    const reason: diagnostics.Reason = switch (err) {
        error.UnsupportedBooleanOperator, error.UnsupportedBooleanOperand => .unsupported_boolean,
        error.InvalidBoolean => .invalid_boolean,
        error.BooleanCycle => .boolean_cycle,
        error.BooleanDepthExceeded => .boolean_depth,
        error.BooleanOperationFailed => .boolean_failed,
        else => unreachable,
    };
    diagnostics.noteDetail(issues, reason, detail, sub_id);
    return err;
}

fn booleanReference(file: *const IfcFile, item: EntityInstance, index: usize, issues: ?*diagnostics.Issues) Error!EntityInstance {
    return file.refAt(item, index) orelse {
        const id = item.refIdAt(index);
        const value = item.valueAt(index);
        const detail: diagnostics.Detail = if (id != null or value == null or value.? == .omitted) .missing_reference else .non_reference_member;
        return booleanIssue(issues, error.InvalidBoolean, detail, id orelse item.id);
    };
}

const HostOpenings = struct {
    host: EntityInstance,
    index: *const void_graph_mod.OpeningsIndex,
    world_to_host: mapping_mod.Mat4,
    quality: ?curve_quality.Resolved,
    /// Set when the profile cannot take up the openings.
    pending: *bool,
};

pub fn hasVoidedProfile(file: *const IfcFile, item: EntityInstance) bool {
    return mapping_mod.profileHasVoids(file, file.refAt(item, 0) orelse return false);
}

/// Build a mesh for an IfcExtrudedAreaSolid whose swept profile contains
/// voids. Compatible planar rings go through the hole-aware extrusion path;
/// rings it rejects degrade to the outer loop with no voids. The result is in
/// product-local frame.
fn mapExtrudeWithVoidsMesh(
    mesh_alloc: std.mem.Allocator,
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    item: EntityInstance,
    accum: mapping_mod.Mat4,
    issues: ?*diagnostics.Issues,
    quality: ?curve_quality.Resolved,
    host_openings: ?HostOpenings,
    incomplete_profile: ?*bool,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    return mapExtrudeWithVoidsMeshMeasured(mesh_alloc, file, alloc, item, accum, issues, quality, host_openings, incomplete_profile, null, null);
}

fn mapExtrudeWithVoidsMeshMeasured(
    mesh_alloc: std.mem.Allocator,
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    item: EntityInstance,
    accum: mapping_mod.Mat4,
    issues: ?*diagnostics.Issues,
    quality: ?curve_quality.Resolved,
    host_openings: ?HostOpenings,
    incomplete_profile: ?*bool,
    measured: ?*?absolute.Bound,
    precision_product: ?EntityInstance,
) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!?Mesh {
    if (measured) |out| out.* = null;
    errdefer {
        if (measured) |out| out.* = null;
    }
    var local_issues: diagnostics.Issues = .{};
    const observed = issues orelse if (incomplete_profile != null) &local_issues else null;
    const wv = mapping_mod.mapExtrudedWithVoidsWithQuality(file, alloc, item, observed, quality) catch |err| {
        try errors.propagateResource(err);
        if (err == error.MalformedGeometry) diagnostics.noteDetail(observed, .invalid_geometry, .invalid_attribute, item.refIdAt(0) orelse item.id);
        if (incomplete_profile) |incomplete| if (hasVoidedProfile(file, item)) {
            incomplete.* = true;
            diagnostics.noteDetail(observed, .profile_void_fallback, .invalid_attribute, item.refIdAt(0) orelse item.id);
        };
        return null;
    };
    if (incomplete_profile) |incomplete| {
        if (observed) |seen| if (seen.has(.dropped_profile)) {
            incomplete.* = true;
        };
        if (wv == null and hasVoidedProfile(file, item)) {
            incomplete.* = true;
            diagnostics.noteDetail(observed, .profile_void_fallback, .unsupported_profile, item.refIdAt(0) orelse item.id);
        }
    }
    const w = wv orelse return null;
    defer w.deinit(alloc);
    if (observed) |seen| seen.copyReason(.dropped_profile, .profile_void_fallback);

    const dir = accum.transformVec(w.dir);
    const depth = accum.transformExtrusionDepth(w.dir, w.depth);

    // Outer prism.
    var outer_world: std.ArrayListUnmanaged(taxonomy_mod.Point3) = .empty;
    defer outer_world.deinit(alloc);
    for (w.outer_loop) |p| try outer_world.append(alloc, accum.transformPoint(p));

    const inner_world = try alloc.alloc([]const taxonomy_mod.Point3, w.inner_loops.len);
    defer alloc.free(inner_world);
    var inner_count: usize = 0;
    defer for (inner_world[0..inner_count]) |inner| alloc.free(inner);
    for (w.inner_loops) |inner| {
        var transformed: std.ArrayListUnmanaged(taxonomy_mod.Point3) = .empty;
        defer transformed.deinit(alloc);
        for (inner) |p| transformed.append(alloc, accum.transformPoint(p)) catch {
            return error.OutOfMemory;
        };
        inner_world[inner_count] = transformed.toOwnedSlice(alloc) catch {
            return error.OutOfMemory;
        };
        inner_count += 1;
    }
    var used_precision = false;
    try checkOrdinaryExtrudeCoordinates(alloc, file, precision_product, item, outer_world.items, dir, depth, &used_precision);
    for (inner_world) |inner| try checkOrdinaryExtrudeCoordinates(alloc, file, precision_product, item, inner, dir, depth, &used_precision);
    try checkExtrudeHoleSeparation(alloc, outer_world.items, inner_world, dir, depth);

    if (host_openings) |opening| if (opening.index.contains(opening.host.id)) {
        const host_ex: taxonomy_mod.Extrude = .{ .base_loop = outer_world.items, .dir = dir, .depth = depth };
        if (try tessellateCompatibleHostVoidsMeasured(
            file,
            alloc,
            opening.host,
            host_ex,
            inner_world[0..inner_count],
            opening.world_to_host,
            opening.index,
            mesh_alloc,
            issues,
            opening.quality,
            measured,
        )) |mesh| return mesh;
    };

    const mesh = (pure_mesh_mod.tessellateExtrudeWithHolesMeasured(
        mesh_alloc,
        alloc,
        outer_world.items,
        inner_world[0..inner_count],
        dir,
        depth,
        measured,
    ) catch |err| fallback: {
        try errors.propagateExtrude(err);
        break :fallback null;
    }) orelse fallback: {
        if (used_precision) return error.IncompleteGeometry;
        // Hole-aware path rejected: emit outer sweep without profile voids.
        mapping_mod.noteFailedProfile(file, item, &accum, outer_world.items, inner_world[0..inner_count], issues);
        if (incomplete_profile) |incomplete| incomplete.* = true;
        break :fallback (pure_mesh_mod.tessellateExtrude(
            mesh_alloc,
            alloc,
            outer_world.items,
            dir,
            depth,
        ) catch |err| {
            try errors.propagateExtrude(err);
            return null;
        });
    };
    if (host_openings) |opening| {
        if (opening.index.contains(opening.host.id)) {
            opening.pending.* = true;
        }
    }
    if (used_precision and (if (measured) |out| out.* == null else true)) {
        var unsupported = mesh;
        unsupported.deinit();
        return error.IncompleteGeometry;
    }
    return mesh;
}

// Decorative surfaces in multipart bodies can be declared closed despite
// containing only opposite triangle pairs. Require an exact pairing.
fn pairedSheets(mesh: Mesh) bool {
    if (mesh.nt == 0 or mesh.nt > 256 or mesh.nt % 2 != 0) return false;
    var paired: [256]bool = @splat(false);
    for (0..mesh.nt) |i| {
        if (paired[i]) continue;
        const face = mesh.tris[3 * i ..][0..3];
        for (i + 1..mesh.nt) |j| {
            if (paired[j]) continue;
            const other = mesh.tris[3 * j ..][0..3];
            for (0..3) |k| {
                if (face[0] == other[k] and face[1] == other[(k + 2) % 3] and face[2] == other[(k + 1) % 3]) {
                    paired[j] = true;
                    break;
                }
            }
            if (paired[j]) break;
        } else return false;
    }
    return true;
}

/// One world-space mesh with its source representation-item id (for per-item materials).
pub const ItemMesh = struct {
    double_sided_surface: bool = false,
    projected_openings: bool = false,
    /// Whether it is bound to follow source faces within the declared precision.
    faceted: bool = false,
    mesh: Mesh,
    /// An inconclusive render proof must be discharged on the final upload/matrix.
    deferred_render: bool = false,
    source_issues: diagnostics.Issues = .{},
    source_ordinal: usize = 0,
    diagnostic_location: diagnostics.Location = .{},
    item_id: u64,
    mapped_style_id: ?u64 = null,
    /// Outermost representation-map grouping hint, not the leaf cache key.
    /// Render meshes that cannot safely be shared omit this hint.
    representation_map_id: ?u64 = null,
    /// Only retained, certified map masters can carry a sampling level.
    map_sampling_level: ?u8 = null,
    /// The map's mesh is stored about its solid's Position. Products of one map
    /// can differ in this when their contexts declare different precisions.
    map_anchored: bool = false,
    /// Remaining render map transform. An isolated affine mesh may retain
    /// just its translation while its linear part is baked into `mesh`.
    map_transform: mapping_mod.Mat4 = mapping_mod.Mat4.identity(),
    /// False when the render path retained a map transform or translation.
    map_transform_baked: bool = true,
    /// Product ObjectPlacement; retained separately by the render path.
    placement_transform: mapping_mod.Mat4 = mapping_mod.Mat4.identity(),
    /// Set when `want_analytic` and the profile has arcs; context-owned.
    analytic_extrude: ?AnalyticExtrude = null,
    /// Non-null when this unmapped solid reused a content-addressed canonical master.
    structural_master: ?*const structural_cache_mod.Master = null,
    /// Non-zero when `mesh` borrows an immutable MapMeshCache master entry
    /// whose buffers stay pinned for the entire PreparationContext lifetime.
    immutable_master_id: usize = 0,
    pub fn diagnosticLocation(self: ItemMesh) diagnostics.Location {
        return if (self.diagnostic_location.item_id != 0) self.diagnostic_location else .{ .item_id = self.item_id, .source_id = self.item_id };
    }
};

/// Per-item world-space meshes (not merged), for per-part material assignment.
/// Unsupported items are skipped; allocation failures abort the whole product.
/// The preparation cache reuses MappedItem masters; `want_analytic` enables arc detection.
pub fn walkElementGrouped(
    context: *PreparationContext,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    inst: EntityInstance,
    opts: ConvertGeomOptions,
    want_analytic: bool,
) Error!?[]ItemMesh {
    return walkElementGroupedImpl(context, file, alloc, context.allocator, inst, opts, want_analytic, true, null, null, null);
}

/// STEP's independent analytic candidate for an admitted product-local mesh.
/// Keep both the mesh and the detected arcs in the product frame until matched.
pub fn walkElementGroupedForLocalAnalytic(context: *PreparationContext, file: *IfcFile, alloc: std.mem.Allocator, inst: EntityInstance, opts: ConvertGeomOptions) Error!?[]ItemMesh {
    return walkElementGroupedImpl(context, file, alloc, context.allocator, inst, opts, true, false, null, null, null);
}

/// Render-package variant: retain the product ObjectPlacement in f64 instead
/// of baking it into f32 vertices, so large-coordinate rebasing happens before
/// precision is lost.
pub fn walkElementGroupedForRender(
    context: *PreparationContext,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    mesh_alloc: std.mem.Allocator,
    inst: EntityInstance,
    opts: ConvertGeomOptions,
) Error!?[]ItemMesh {
    return walkElementGroupedImpl(context, file, alloc, mesh_alloc, inst, opts, false, false, opts.internal_unrebased_render_unit_scale, null, null);
}

pub fn walkElementGroupedForRenderMeasured(context: *PreparationContext, file: *IfcFile, alloc: std.mem.Allocator, mesh_alloc: std.mem.Allocator, inst: EntityInstance, opts: ConvertGeomOptions, markers: *preparation_context_mod.SourceMarkers, measurements: *absolute.Groups) Error!?[]ItemMesh {
    measurements.values.clearRetainingCapacity();
    errdefer measurements.values.clearRetainingCapacity();
    return walkElementGroupedImpl(context, file, alloc, mesh_alloc, inst, opts, false, false, opts.internal_unrebased_render_unit_scale, markers, measurements);
}

/// Shared measured source preparation with a mandatory f64 text consumer.
/// It owes the same selected source witness as render, but no upload preview.
pub fn walkElementGroupedForTextMeasured(context: *PreparationContext, file: *IfcFile, alloc: std.mem.Allocator, mesh_alloc: std.mem.Allocator, inst: EntityInstance, opts: ConvertGeomOptions, markers: *preparation_context_mod.SourceMarkers, measurements: *absolute.Groups) Error!?[]ItemMesh {
    var options = opts;
    options.internal_text_output = true;
    measurements.values.clearRetainingCapacity();
    errdefer measurements.values.clearRetainingCapacity();
    return walkElementGroupedImpl(context, file, alloc, mesh_alloc, inst, options, false, false, null, markers, measurements);
}

fn invalidSolidPlacement(file: *const IfcFile, item: EntityInstance) bool {
    if (!item.isType("IFCEXTRUDEDAREASOLID") and !item.isType("IFCREVOLVEDAREASOLID")) return invalidAdditionalPlacement(file, item);
    const value = item.valueAt(1) orelse return true;
    if (value == .omitted) return false;
    const id = value.asRef() orelse return true;
    const placement = file.byId(id) orelse return true;
    return !placement.isType("IFCAXIS2PLACEMENT3D") or mapping_mod.strictAxisPlacementTransform(file, id) == null;
}

fn checkedUnreportedPlacement(file: *const IfcFile, product: EntityInstance) error{IncompleteGeometry}!mapping_mod.Mat4 {
    var issues: diagnostics.Issues = .{};
    const placement = mapping_mod.productPlacementReported(file, product, &issues);
    if (issues.has(.invalid_placement) or issues.has(.unsupported_placement) or issues.has(.placement_cycle) or
        AffineFrame.init(placement) == null) return error.IncompleteGeometry;
    return placement;
}

fn mappedTransformIssues(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, analytical: bool, selector: @import("representation.zig").Selector) !diagnostics.Issues {
    const Preflight = struct {
        file: *const IfcFile,
        records: usize = 0,
        invalid_item: u64 = 0,
        fn observe(raw: *anyopaque, item_id: u64, issues: *const diagnostics.Issues) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.records += @popCount(issues.bits);
            if (!issues.has(.missing_reference) and !issues.has(.invalid_representation)) return;
            if (self.file.byId(item_id)) |entity| if (entity.isType("IFCMAPPEDITEM")) {
                self.invalid_item = entity.id;
            };
            // Shape-container failures are product-level records in v2; their
            // original container ID is retained as the nested entity instead.
            if (item_id == 0) for ([_]diagnostics.Reason{ .missing_reference, .invalid_representation }) |reason| {
                var mask = issues.detailsMask(reason);
                while (mask != 0) {
                    const d = @ctz(mask);
                    mask &= mask - 1;
                    if (self.file.byId(issues.subId(reason, @fromBackingInt(@intCast(d))))) |entity| if (entity.isType("IFCMAPPEDITEM")) {
                        self.invalid_item = entity.id;
                    };
                }
            };
        }
    };
    var preflight: Preflight = .{ .file = file };
    var report: diagnostics.Report = .{ .capture_details = false };
    var observed = diagnostics.Product{ .report = &report, .id = product.id };
    observed.issue_observer = .{ .context = &preflight, .notify = Preflight.observe };
    const items = try mapping_mod.resolveProductItemsReportedSelected(file, alloc, product, &observed, analytical, null, selector);
    defer if (items) |owned| alloc.free(owned);
    var result: diagnostics.Issues = .{};
    if (observed.issues.has(.invalid_placement)) result.add(.invalid_placement);
    if (observed.issues.has(.unsupported_placement)) result.add(.unsupported_placement);
    if (observed.issues.has(.mapping_cycle) or observed.issues.has(.mapping_depth)) result.add(.invalid_placement);
    if (preflight.invalid_item != 0) result.addDetail(.invalid_placement, .invalid_placement, preflight.invalid_item);
    // Preserve the old bounded preflight's conservative overflow decision,
    // counting raw events rather than the newly merged public record keys.
    if (preflight.records > 64 and (observed.issues.has(.missing_reference) or observed.issues.has(.invalid_representation))) result.add(.invalid_placement);
    if (items) |owned| for (owned) |item| {
        if (item.via_map and AffineFrame.init(item.transform) == null) result.add(.invalid_placement);
        if (invalidSolidPlacement(file, item.item)) result.add(.invalid_placement);
    };
    return result;
}

fn hasInvalidMappedTransform(file: *const IfcFile, alloc: std.mem.Allocator, product: EntityInstance, analytical: bool) !bool {
    return (try mappedTransformIssues(file, alloc, product, analytical, .{})).bits != 0;
}

pub const OpeningDisposition = enum {
    /// Normal opening that may carry cutting geometry.
    none,
    /// Valid non-cutting opening: skip silently with zero diagnostics.
    silent,
    /// Malformed opening target or representation that must never cut the host;
    /// record `issues_out` as `opening_fallback` and fail strict mode.
    with_issues,
};

/// Classify openings that carry no cutting geometry or have an invalid target:
/// - a resolved non-`IfcFeatureElementSubtraction` target (e.g. `IfcWall`,
///   `IfcProject`, `IfcProjectLibrary`) returns `.with_issues` so it can never
///   subtract `Reference` or arbitrary geometry from the host,
/// - `Representation` omitted (`$`) on an `IfcFeatureElementSubtraction`,
/// - an `IfcProductDefinitionShape` with empty `Representations = ()` on an
///   `IfcFeatureElementSubtraction`,
/// - per IFC4/4X3, a `Reference` shape representation with no `Body` on an
///   `IfcFeatureElementSubtraction` (never cut even if malformed siblings exist;
///   malformed siblings return `.with_issues` so they are reported without
///   subtracting the `Reference` shape),
/// - a non-`IfcProductDefinitionShape` `Representation` target (such as
///   `IfcPresentationLayerAssignment` or `IfcMaterialDefinitionRepresentation`),
///   which returns `.with_issues` so its items cannot masquerade as a cutter.
fn classifyNonCuttingOpening(file: *const IfcFile, opening: EntityInstance, issues_out: ?*diagnostics.Issues) OpeningDisposition {
    if (!scope_mod.isFeatureSubtraction(file, opening.type_name)) {
        // Synthetic placeholder for a dangling IfcRelVoidsElement target has an
        // empty type_name and keeps its existing missing_reference diagnostic.
        if (opening.type_name.len == 0) return .none;
        if (issues_out) |dst| dst.addDetail(.opening_fallback, .invalid_attribute, opening.id);
        return .with_issues;
    }
    const rep_value = opening.valueAt(6) orelse return .none;
    if (rep_value == .omitted) return .silent;
    const pds_id = rep_value.asRef() orelse return .none;
    const pds = file.byId(pds_id) orelse return .none;
    if (!pds.isType("IFCPRODUCTDEFINITIONSHAPE")) {
        if (issues_out) |dst| dst.addDetail(.opening_fallback, .invalid_attribute, pds.id);
        return .with_issues;
    }
    const reps = pds.listAt(2) orelse return .none;
    if (reps.len == 0) return .silent;
    var has_body = false;
    var has_reference = false;
    var malformed: diagnostics.Issues = .{};
    for (reps) |arg| {
        const rep_id = arg.value.asRef() orelse {
            malformed.addDetail(.opening_fallback, .non_reference_member, pds.id);
            continue;
        };
        const rep = file.byId(rep_id) orelse {
            malformed.addDetail(.opening_fallback, .missing_reference, rep_id);
            continue;
        };
        if (!mapping_mod.isRepresentationEntity(file, rep)) {
            malformed.addDetail(.opening_fallback, .invalid_attribute, rep.id);
            continue;
        }
        if (!rep.isType("IFCSHAPEREPRESENTATION")) continue;
        const name = rep.stringAt(1) orelse continue;
        if (std.ascii.eqlIgnoreCase(name, "Body")) {
            has_body = true;
            break;
        }
        if (std.ascii.eqlIgnoreCase(name, "Reference")) {
            has_reference = true;
        }
    }
    if (has_body) return .none;
    if (has_reference) {
        if (malformed.bits == 0) return .silent;
        if (issues_out) |dst| dst.merge(malformed);
        return .with_issues;
    }
    return .none;
}

/// Opening mapping has its own representation and placement. Check those
/// before cutting the host, so a fallback transform cannot cut the wrong area.
/// A host gets a private view of its openings, which follows what they do.
fn validatedOpeningIndex(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
    index: *const void_graph_mod.OpeningsIndex,
    host: EntityInstance,
    observer: ?*diagnostics.Product,
    filtered: *void_graph_mod.OpeningsIndex,
    progress: *void_graph_mod.Progress,
) Error!?*const void_graph_mod.OpeningsIndex {
    const entry = index.get(host.id) orelse return index;
    var openings: std.ArrayListUnmanaged(EntityInstance) = .empty;
    defer openings.deinit(alloc);
    var direct_count = try void_graph_mod.openingsForHostIndexed(alloc, index, host.id, &openings);
    var kept: usize = 0;
    {
        const direct = direct_count;
        for (openings.items, 0..) |opening, i| {
            // A feature with no root in this selection neither cuts the host
            // nor creates a missing-cut obligation or a placement diagnostic.
            if (!progress.selector.includesProduct(file, opening)) {
                if (i < direct) direct_count -= 1;
                continue;
            }
            var issues: diagnostics.Issues = .{};
            switch (classifyNonCuttingOpening(file, opening, &issues)) {
                .none => {
                    openings.items[kept] = opening;
                    kept += 1;
                },
                .silent => {
                    if (i < direct) direct_count -= 1;
                },
                .with_issues => {
                    if (i < direct) direct_count -= 1;
                    if (observer) |observed| {
                        observed.record(opening.id, issues);
                    } else return error.IncompleteGeometry;
                },
            }
        }
        openings.shrinkRetainingCapacity(kept);
        kept = 0;
        if (openings.items.len == 0) return filtered;
    }
    if (file.damage) |damage| {
        // One that cannot be read cuts nothing. The host stays, and says so.
        const direct = direct_count;
        for (openings.items, 0..) |opening, i| {
            const unreadable = try damage.neededBy(opening);
            if (unreadable == 0) {
                openings.items[kept] = opening;
                kept += 1;
                continue;
            }
            if (i < direct) direct_count -= 1;
            var issues: diagnostics.Issues = .{};
            issues.addDetail(.opening_fallback, .invalid_attribute, unreadable);
            if (observer) |observed| observed.record(opening.id, issues);
        }
        openings.shrinkRetainingCapacity(kept);
        kept = 0;
    }
    const direct_after_damage = direct_count;
    for (openings.items, 0..) |opening, i| {
        var issues = try mappedTransformIssues(file, alloc, opening, false, progress.selector);
        _ = mapping_mod.productPlacementReported(file, opening, &issues);
        if (issues.has(.invalid_placement) or issues.has(.unsupported_placement) or issues.has(.placement_cycle)) {
            issues.addDetail(.opening_fallback, .invalid_placement, opening.id);
            // The relationship belongs to an ancestor. Its broken placement
            // cannot establish a cut on this part or invalidate the part.
            if (i >= direct_after_damage) {
                if (observer) |observed| observed.record(opening.id, issues);
                continue;
            }
            if (observer) |observed| {
                observed.item(opening.id, .failed, issues);
                return null;
            }
            return error.IncompleteGeometry;
        }
        openings.items[kept] = opening;
        kept += 1;
    }
    if (kept == 0) return filtered;

    progress.met = try alloc.alloc(bool, direct_count);
    @memset(progress.met, false);
    const parent = if (kept > direct_count) entry.ancestor else null;
    try filtered.put(alloc, host.id, .{ .ancestor = parent, .progress = progress });
    try filtered.getPtr(host.id).?.direct.appendSlice(alloc, openings.items[0..direct_count]);
    if (parent) |id| {
        try filtered.put(alloc, id, .{});
        try filtered.getPtr(id).?.direct.appendSlice(alloc, openings.items[direct_count..kept]);
    }
    return filtered;
}

fn walkElementGroupedImpl(
    context: *PreparationContext,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    mesh_alloc: std.mem.Allocator,
    inst: EntityInstance,
    options: ConvertGeomOptions,
    want_analytic: bool,
    bake_product_placement: bool,
    unrebased_unit_scale: ?f64,
    markers: ?*preparation_context_mod.SourceMarkers,
    measurements: ?*absolute.Groups,
) Error!?[]ItemMesh {
    const checkpoint = if (markers) |sink| sink.committed else 0;
    var opts = options;
    if (context.projections.features.get(inst.id)) |owner| {
        const selector = opts.internal_representation;
        if (selector.isDefault()) return null;
        if (file.byId(owner)) |host| {
            if (selector.includesProduct(file, host) and selector.usesBodyFeatures(file, host)) {
                opts.internal_representation.omit_body = true;
                if (!opts.internal_representation.includesProduct(file, inst)) return null;
            }
        }
    }
    errdefer if (markers) |sink| sink.rollback(checkpoint);
    if (opts.diagnostics) |report| {
        var observer = diagnostics.Product{ .report = report, .id = inst.id, .unit_scale = context.strict_unit_scale, .diagnostic_allocator = if (markers) |sink| sink.allocator else context.allocator };
        if (file.damage) |damage| {
            const unreadable = try damage.neededBy(inst);
            if (unreadable != 0) {
                var issues: diagnostics.Issues = .{};
                issues.addDetail(.invalid_geometry, .invalid_attribute, unreadable);
                observer.record(0, issues);
                observer.aborted = true;
                observer.finishExcluded();
                return if (observer.aggregation_failed) error.OutOfMemory else null;
            }
        }
        const groups = walkElementGroupedCore(context, file, alloc, mesh_alloc, inst, opts, want_analytic, bake_product_placement, unrebased_unit_scale, &observer, markers, measurements) catch |err| {
            // Work budgets, mesh size limits and per-product scratch limits
            // belong to this product. Only the caller's allocator is global.
            const limited = err == error.GeometryTooLarge or (err == error.OutOfMemory and opts.productLimitHit());
            const reason: diagnostics.Reason = if (limited) .resource_limit else switch (err) {
                error.OutOfMemory => if (poly.cancelled()) .cancelled else .out_of_memory,
                error.UnsupportedBooleanOperator, error.UnsupportedBooleanOperand => .unsupported_boolean,
                error.InvalidBoolean => .invalid_boolean,
                error.BooleanCycle => .boolean_cycle,
                error.BooleanDepthExceeded => .boolean_depth,
                error.BooleanOperationFailed => .boolean_failed,
                else => .invalid_geometry,
            };
            const exclude = report.mode == .best_effort and (limited or err != error.OutOfMemory);
            if (limited and err == error.OutOfMemory) {
                const flags = opts.internal_product_limit_flags;
                if (flags[0] != null and flags[0].?.*) observer.limit_detail = .product_scratch_limit;
                if (flags[1] != null and flags[1].?.*) observer.limit_detail = .product_mesh_limit;
            }
            if (limited or err == error.OutOfMemory or exclude) observer.abort(reason) else observer.aborted = true;
            if (exclude) observer.finishExcluded() else _ = observer.finish();
            if (observer.aggregation_failed) return error.OutOfMemory;
            if (exclude) {
                // Best effort excludes the whole product. Its groups were freed
                // by the walk; discard its pending source obligations too.
                if (markers) |sink| sink.rollback(checkpoint);
                if (measurements) |out| out.values.clearRetainingCapacity();
                return null;
            }
            if (limited or err == error.OutOfMemory) {
                report.fatal(reason);
                report.attribute(inst.id, observer.current_item);
            }
            return err;
        };
        if (observer.finish()) {
            if (groups) |owned| {
                for (owned) |*g| {
                    g.mesh.deinit();
                    if (g.analytic_extrude) |ae| mesh_alloc.free(ae.edges);
                }
                alloc.free(owned);
            }
            return if (observer.aggregation_failed) error.OutOfMemory else error.IncompleteGeometry;
        }
        return groups;
    }
    return walkElementGroupedCore(context, file, alloc, mesh_alloc, inst, opts, want_analytic, bake_product_placement, unrebased_unit_scale, null, markers, measurements);
}

fn walkElementGroupedCore(
    context: *PreparationContext,
    file: *IfcFile,
    alloc: std.mem.Allocator,
    mesh_alloc: std.mem.Allocator,
    inst: EntityInstance,
    opts: ConvertGeomOptions,
    want_analytic: bool,
    bake_product_placement: bool,
    unrebased_unit_scale: ?f64,
    observer: ?*diagnostics.Product,
    markers: ?*preparation_context_mod.SourceMarkers,
    measurements: ?*absolute.Groups,
) Error!?[]ItemMesh {
    const selector = opts.internal_representation;
    // Physical host features are not part of a service volume or alternate state.
    const physical = selector.usesBodyFeatures(file, inst);
    const subtract_voids = physical and opts.subtractHostVoids();
    var filtered: void_graph_mod.OpeningsIndex = .empty;
    defer void_graph_mod.deinitOpeningsIndex(&filtered, alloc);
    const feature_selector = selector.bodyFeatures();
    var progress: void_graph_mod.Progress = .{ .selector = feature_selector };
    defer alloc.free(progress.met);
    const openings_index = if (subtract_voids)
        (try validatedOpeningIndex(file, alloc, &context.openings, inst, observer, &filtered, &progress)) orelse return null
    else
        &context.openings;

    // Select all leaves of the preferred representation, including mixed
    // and mapped FootPrint items, regardless of diagnostic reporting.
    const analytical = opts.scopes.analytical and scope_mod.isSpace(file, inst.type_name);
    const items = if (observer) |observed|
        try mapping_mod.resolveProductItemsReportedSelected(file, alloc, inst, observed, analytical, opts.internal_colors, selector)
    else
        try mapping_mod.resolveStyledProductItemsSelected(file, alloc, inst, analytical, opts.internal_colors, selector);
    defer if (items) |owned| alloc.free(owned);
    // A broken map can leave an explicitly selected FootPrint with no leaves.
    if (observer == null and (items != null or analytical) and try item_precision.hasMappedItems(file, inst, analytical) and
        (try mappedTransformIssues(file, alloc, inst, analytical, selector)).bits != 0) return error.IncompleteGeometry;
    const body_items = items orelse return null;

    var placement_issues: diagnostics.Issues = .{};
    const placement = mapping_mod.productPlacementCached(file, inst, &placement_issues, &context.linear_placement) orelse {
        if (observer) |observed| {
            observed.item(0, .unsupported, placement_issues);
            return null;
        }
        return error.IncompleteGeometry;
    };
    if (observer) |observed| {
        // Unsupported placement types leave only a partial transform.
        // Do not draw infrastructure bodies at the origin or change the
        // existing placement fallback for elements, sites and spaces.
        if (placement_issues.incomplete() and scope_mod.requiresBody(file, inst)) {
            observed.item(0, if (placement_issues.has(.unsupported_placement)) .unsupported else .failed, placement_issues);
            return null;
        }
        observed.record(0, placement_issues);
    } else if (placement_issues.incomplete()) return error.IncompleteGeometry;
    if (AffineFrame.init(placement) == null) {
        if (observer) |observed| {
            var issues: diagnostics.Issues = .{};
            issues.addDetail(.invalid_placement, .invalid_placement, inst.refIdAt(5) orelse inst.id);
            observed.item(0, .failed, issues);
            return null;
        }
        return error.IncompleteGeometry;
    }
    const host: ?EntityInstance = inst;

    var groups: std.ArrayListUnmanaged(ItemMesh) = .empty;
    errdefer {
        for (groups.items) |*g| {
            g.mesh.deinit();
            if (g.analytic_extrude) |ae| mesh_alloc.free(ae.edges);
        }
        groups.deinit(alloc);
    }
    const projections = selected: {
        if (!physical) break :selected null;
        const features = context.projections.hosts.get(inst.id) orelse break :selected null;
        // Keep the ordinary host path when there is nothing to unite.
        for (features.items) |feature| {
            if (feature_selector.includesProduct(file, feature)) break :selected features;
        }
        break :selected null;
    };
    if (projections) |features| {
        if (body_items.len == 0) return error.IncompleteGeometry;
        const first = body_items[0];
        if (observer) |observed| observed.beginSource(first.item.id, first.item.id);
        var issues: diagnostics.Issues = .{};
        var operands: std.ArrayList(mapping_mod.BodyItem) = .empty;
        defer operands.deinit(alloc);
        const frame = if (bake_product_placement) mapping_mod.Mat4.identity() else placement;
        const local = frame.invertOrthonormal();
        for (body_items) |body| try operands.append(alloc, .{
            .item = body.item,
            .transform = if (bake_product_placement) mapping_mod.Mat4.mul(placement, body.transform) else body.transform,
        });
        for (features.items) |feature| {
            if (!feature_selector.includesProduct(file, feature)) continue;
            const position = mapping_mod.productPlacementReported(file, feature, &issues);
            if (issues.incomplete()) return error.IncompleteGeometry;
            // Account for every rejected leaf of the incorporated roots,
            // even if a sibling can still be united.
            const resolved = if (observer) |observed|
                try mapping_mod.resolveProductItemsReportedSelected(file, alloc, feature, observed, false, null, feature_selector)
            else
                try mapping_mod.resolveStyledProductItemsSelected(file, alloc, feature, false, null, feature_selector);
            const addition = resolved orelse return error.UnsupportedBooleanOperand;
            defer alloc.free(addition);
            if (addition.len == 0) return error.UnsupportedBooleanOperand;
            const to_host = mapping_mod.Mat4.mul(local, position);
            for (addition) |body| try operands.append(alloc, .{
                .item = body.item,
                .transform = mapping_mod.Mat4.mul(to_host, body.transform),
            });
        }
        var bound: ?absolute.Bound = null;
        if (observer) |observed| observed.beginSource(first.item.id, first.item.id);
        var result = try poly.evaluateBodies(mesh_alloc, openings_index, file, operands.items, if (subtract_voids) host else null, frame, if (observer != null) &issues else null, context.curve_quality, &bound);
        errdefer result.deinit();
        if (unrebased_unit_scale) |scale| try checkUnrebasedRenderMesh(result, placement, scale);
        if (measurements) |out| try out.values.append(out.allocator, if (bound) |b| .{ .source = b } else .none);
        if (observer) |observed| observed.item(first.item.id, if (result.nt == 0) .empty else if (issues.incomplete()) .partial else .complete, issues);
        try groups.append(alloc, .{
            .mesh = result,
            .item_id = first.item.id,
            .faceted = bound != null,
            .source_issues = issues,
            .placement_transform = placement,
            .mapped_style_id = first.mapped_style_id,
        });
    }
    const separate = if (projections == null) body_items else body_items[0..0];
    // A product can hold thousands of independent faceted solids. Their
    // face loops and triangulation scratch need only live until each mesh
    // has been copied into its own storage by mapBodyItemMesh.
    var item_arena = std.heap.ArenaAllocator.init(mesh_alloc);
    defer item_arena.deinit();
    for (separate, 0..) |bi, body_ordinal| {
        progress.cut = false;
        progress.faceted = null;
        if (observer) |observed| observed.beginSource(if (bi.first_item_id == 0) bi.item.id else bi.first_item_id, bi.representation_map_id orelse bi.item.id);
        // Content-addressed structural instancing for unmapped IfcExtrudedAreaSolid:
        // factor out rigid Position into f64 map_transform and share one validated,
        // canonicalized local-frame master mesh + absolute error bound across all
        // structurally identical occurrences.
        if (context.structural_meshes.enabled.load(.acquire) and
            !bi.via_map and bi.transform.isIdentity() and placement.isRigid() and
            !bake_product_placement and !want_analytic and
            measurements != null and !placement_issues.incomplete() and
            !(subtract_voids and openings_index.contains(inst.id)) and
            bi.item.isType("IFCEXTRUDEDAREASOLID") and !hasVoidedProfile(file, bi.item))
        structural: {
            var key_buf: [4096]u8 = undefined;
            const extracted = structural_cache_mod.tryExtractExtruded(file, bi.item, &key_buf) orelse break :structural;
            if (!qualityCacheEligible(context, placement, extracted.position)) break :structural;
            var local_solid = bi.item;
            const local_args = [4]entity_mod.Argument{
                bi.item.args[0],
                .{ .value = .omitted },
                bi.item.args[2],
                bi.item.args[3],
            };
            local_solid.args = &local_args;
            const fixed_quality = if (context.curve_quality) |q| q.withStretch(quality_cache_stretch) catch return error.GeometryTooLarge else null;
            const build_alloc = if (!builtin.single_threaded) (if (opts.internal_masters) |m| m.scratch() else alloc) else alloc;
            const buildStructural = struct {
                fn build(
                    f: *const IfcFile,
                    output_alloc: std.mem.Allocator,
                    scratch_alloc: std.mem.Allocator,
                    solid: EntityInstance,
                    q: ?curve_quality.Resolved,
                    out_bound: *?absolute.Bound,
                ) Error!?Mesh {
                    var local_issues: diagnostics.Issues = .{};
                    var m = (try buildCacheMaster(f, output_alloc, scratch_alloc, solid, q, &local_issues, out_bound, null, null)) orelse return null;
                    errdefer m.deinit();
                    if (local_issues.bits != 0 or m.nv == 0 or m.nt == 0) {
                        m.deinit();
                        return null;
                    }
                    m.validateForExport() catch {
                        m.deinit();
                        return null;
                    };
                    if (m.oblique and !try @import("slab_source.zig").boundsStoredPrism(scratch_alloc, m.verts, m.tris)) {
                        m.deinit();
                        return null;
                    }
                    for (m.norms) |c| if (!std.math.isFinite(c)) {
                        m.deinit();
                        return null;
                    };
                    if (!nondegenerateMeshTriangles(m) or !closedMeshHasVolume(m)) {
                        m.deinit();
                        return null;
                    }
                    return m;
                }
            }.build;
            var lookup = (try context.structural_meshes.getOrBuild(
                file,
                local_solid,
                extracted.key_hash,
                key_buf[0..extracted.key_len],
                mesh_alloc,
                build_alloc,
                fixed_quality,
                buildStructural,
            )) orelse break :structural;
            var adopted = false;
            defer if (!adopted) lookup.mesh.deinit();
            var deferred_structural = false;
            if (unrebased_unit_scale) |unit_scale| {
                const world = mapping_mod.Mat4.mul(placement, extracted.position);
                const ok = if (lookup.error_bound) |bound|
                    (measuredExtrudeRenderAccurate(alloc, file, inst, bi.item, analytical, lookup.mesh, bound, world, unit_scale) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        break :structural;
                    })
                else blk: {
                    checkUnrebasedRenderMesh(lookup.mesh, world, unit_scale) catch break :blk false;
                    break :blk true;
                };
                if (!ok) {
                    if (observer != null and observer.?.report.mode == .best_effort) {
                        _ = ordinaryProductPrecision(alloc, file, inst, bi.item, analytical) catch |err| {
                            if (err == error.OutOfMemory) return error.OutOfMemory;
                            break :structural;
                        };
                        deferred_structural = true;
                    } else break :structural;
                }
            }
            try groups.append(alloc, .{
                .mesh = lookup.mesh,
                .deferred_render = deferred_structural,
                .source_ordinal = body_ordinal,
                .mapped_style_id = bi.mapped_style_id,
                .item_id = bi.item.id,
                .diagnostic_location = .{ .item_id = bi.item.id, .source_id = bi.item.id },
                .map_transform = extracted.position,
                .map_transform_baked = false,
                .placement_transform = placement,
                .structural_master = lookup.master,
            });
            adopted = true;
            try measurements.?.values.append(measurements.?.allocator, if (lookup.error_bound) |b| .{ .source = b } else .none);
            if (observer) |observed| observed.item(bi.item.id, .complete, .{});
            continue;
        }
        // Retain the rail anchor in f64 until render rebasing. Quantizing the
        // section at kilometre-sized coordinates loses thin reinforcement.
        if (mapping_mod.isSweptDisk(bi.item) and !bake_product_placement and measurements != null and !want_analytic) {
            var sweep_issues: diagnostics.Issues = .{};
            if (AffineFrame.init(bi.transform) == null) {
                sweep_issues.addDetail(.invalid_placement, .invalid_placement, bi.item.id);
                if (observer) |observed| observed.item(bi.item.id, .failed, sweep_issues);
                continue;
            }
            const sweep_quality = transformedQuality(context.curve_quality, placement, bi.transform, &sweep_issues) catch |err| {
                try errors.propagateResource(err);
                if (observer) |observed| observed.item(bi.item.id, .failed, sweep_issues);
                continue;
            };
            const retain_linear = bi.transform.isRigid();
            const built = @import("swept_disk.zig").build(file, mesh_alloc, alloc, bi.item, if (retain_linear) mapping_mod.Mat4.identity() else bi.transform, sweep_quality, true, &sweep_issues) catch |err| {
                if (observer) |observed| {
                    if (sweep_issues.retains(.resource_limit, .sweep_intersection_limit)) observed.limit_detail = .sweep_intersection_limit;
                }
                return err;
            };
            if (built) |value| {
                var owned: ?Mesh = value.mesh;
                errdefer if (owned) |*m| m.deinit();
                var remaining = mapping_mod.Mat4.identity();
                remaining.m[3] = value.anchor[0];
                remaining.m[7] = value.anchor[1];
                remaining.m[11] = value.anchor[2];
                if (retain_linear) remaining = mapping_mod.Mat4.mul(bi.transform, remaining);
                var bound: ?absolute.Bound = value.error_bound;
                var cut_any = false;
                if (subtract_voids and openings_index.contains(inst.id)) {
                    const item_to_local = if (retain_linear)
                        translationBy(vec.scale(value.anchor, -1))
                    else
                        mapping_mod.Mat4.mul(translationBy(vec.scale(value.anchor, -1)), bi.transform);
                    const local_to_world = mapping_mod.Mat4.mul(placement, remaining);
                    const sub = try poly.subtractOpenings(mesh_alloc, openings_index, file, inst, bi.item, item_to_local, &owned, local_to_world, if (observer != null) &sweep_issues else null, context.curve_quality, &bound);
                    cut_any = sub.cut_any;
                    if (sub.incomplete and observer == null) return error.IncompleteGeometry;
                }
                if (observer) |observed| {
                    const outcome: diagnostics.Outcome = if (owned == null or owned.?.nt == 0 or owned.?.nv == 0) .empty else if (sweep_issues.incomplete()) .partial else .complete;
                    observed.item(bi.item.id, outcome, sweep_issues);
                }
                if (owned) |m| {
                    try measurements.?.values.append(measurements.?.allocator, .{ .source = bound orelse value.error_bound });
                    try groups.append(alloc, .{
                        .mesh = m,
                        .faceted = progress.faceted != null,
                        .source_issues = sweep_issues,
                        .representation_map_id = if (retain_linear and !cut_any) bi.representation_map_id else null,
                        .source_ordinal = body_ordinal,
                        .mapped_style_id = bi.mapped_style_id,
                        .item_id = bi.item.id,
                        .diagnostic_location = .{ .item_id = if (bi.first_item_id == 0) bi.item.id else bi.first_item_id, .source_id = bi.representation_map_id orelse bi.item.id },
                        .map_transform = remaining,
                        .map_transform_baked = false,
                        .placement_transform = placement,
                    });
                }
            } else {
                if (observer) |observed| observed.item(bi.item.id, if (sweep_issues.has(.unsupported_item)) .unsupported else .failed, sweep_issues);
            }
            continue;
        }
        var measured: ?absolute.Bound = null;
        var placement_owed = false;
        var deferred_render = false;
        var item_issues: diagnostics.Issues = .{};
        var analytic_slot: ?AnalyticExtrude = null;
        const analytic_out: ?*?AnalyticExtrude = if (want_analytic) &analytic_slot else null;
        // Compose before any point is converted to f32: a large map offset may
        // cancel the product placement (or vice versa).
        const item_transform = if (bake_product_placement) mapping_mod.Mat4.mul(placement, bi.transform) else bi.transform;
        const item_placement = if (bake_product_placement) mapping_mod.Mat4.identity() else placement;
        // A map shares one source between occurrences. Check what its author
        // stated before choosing a reader, so no reader decides validity.
        if (!bake_product_placement and bi.via_map and bi.item.isType("IFCEXTRUDEDAREASOLID") and hasVoidedProfile(file, bi.item)) {
            const precision = ordinaryProductPrecision(alloc, file, inst, bi.item, analytical) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else null;
            if (try mapping_mod.voidedExtrusionDefect(file, alloc, bi.item, precision, context.curve_quality)) |defect| {
                const observed = observer orelse return error.IncompleteGeometry;
                item_issues.addDetail(.invalid_geometry, defect.detail, defect.id);
                observed.item(bi.item.id, .failed, item_issues);
                continue;
            }
        }
        const sampling: ?MapSampling = eligible: {
            if (want_analytic or !bi.via_map or (subtract_voids and openings_index.contains(inst.id))) break :eligible null;
            const affine = AffineFrame.init(item_transform) orelse break :eligible null;
            if (item_transform.isRigid())
                break :eligible if (qualityCacheEligible(context, item_placement, item_transform)) .{} else null;
            if (affine.reflected or bake_product_placement or measurements == null or opts.internal_text_output or
                !placement.isRigid() or placement_issues.incomplete()) break :eligible null;
            if (opts.internal_bake_scaled) break :eligible null;
            var scaled = scaledMapSampling(file, bi.item, mapping_mod.Mat4.mul(placement, item_transform), context.curve_quality, opts.internal_render_crease_normals) orelse break :eligible null;
            scaled.precision = ordinaryProductPrecision(alloc, file, inst, bi.item, analytical) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                break :eligible null;
            };
            break :eligible scaled;
        };
        var preserve_map_transform = sampling != null;
        var defer_map_translation = false;
        var axis_voided_retry = false;
        var adopted_preview_matches = false;
        const boolean = bi.item.isType("IFCBOOLEANRESULT") or bi.item.isType("IFCBOOLEANCLIPPINGRESULT") or bi.item.isType("IFCCSGSOLID");
        var ordinary_faceted = ordinaryFacetedItem(bi.item);
        var mapped_source: ?MappedSourceSelection = null;
        // Faces authored kilometres from their own origin outgrow binary32.
        // Store them about a local anchor, which stays in the f64 transform.
        var anchor: ?taxonomy_mod.Point3 = null;
        var master_auto_origin: ?taxonomy_mod.Point3 = null;
        var master_meta: mesh_cache_mod.MasterMeta = .{};
        const anchorable = ordinary_faceted and measurements != null and !bake_product_placement and !want_analytic and
            if (ordinaryProductPrecision(alloc, file, inst, bi.item, analytical)) |_| true else |err| if (err == error.OutOfMemory) return error.OutOfMemory else false;
        // Strict holds stored positions to the declared precision. Do not let
        // an extrusion's distance from its origin use up that precision: one
        // binary32 bin may take a quarter of it. Openings keep their own frame.
        // Without a render origin, the placed coordinates hold that distance.
        const spacing_limit = limit: {
            const displacement = @import("render_tolerance.zig").displacement_metres;
            const observed = observer orelse break :limit displacement;
            if (observed.report.mode != .strict or unrebased_unit_scale != null or opts.internal_text_output or measurements == null or bake_product_placement or want_analytic or
                !bi.item.isType("IFCEXTRUDEDAREASOLID") or
                (subtract_voids and openings_index.contains(inst.id))) break :limit displacement;
            const declared = ordinaryProductPrecision(alloc, file, inst, bi.item, analytical) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else null;
            break :limit @min(displacement, (declared orelse break :limit displacement) * (context.strict_unit_scale orelse break :limit displacement) / 4);
        };
        // Use the source position as a common origin for retained occurrences.
        // The occurrence carries its transformed origin in f64.
        const solid_origin = if (measurements != null and !bake_product_placement and !want_analytic and !placement_issues.incomplete())
            distantSolidOrigin(file, bi.item, context.strict_unit_scale, anchorable and (!opts.internal_text_output or (subtract_voids and openings_index.contains(inst.id))), spacing_limit)
        else
            null;
        if (markers != null and !bake_product_placement and !want_analytic and bi.via_map and
            hasVoidedProfile(file, bi.item) and !placement_issues.incomplete() and
            !(subtract_voids and openings_index.contains(inst.id)))
        {
            mapped_source = try mappedVoidedSelection(alloc, file, inst, bi.item, analytical);
            // This restricted source decoder is eligibility, not ordinary
            // placement validation. General valid frames and non-canonical
            // contexts keep their ordinary measured route.
            if (mapped_source) |selected| {
                const source_frame = @import("source_frame.zig");
                const unit_scale = context.strict_unit_scale;
                if (source_frame.product(file, inst) == null or
                    !source_frame.canonicalContext(file, selected.selection.root_representation_id) or
                    !source_frame.canonicalContext(file, selected.selection.representation_id) or
                    unit_scale == null or source_frame.explicitLengthScale(file, unit_scale.?) == null)
                {
                    mapped_source = null;
                }
            }
        }
        // No ordinary/cache mesh is built first, and no pending mesh is cached.
        // The witness covers a narrow set of sources. Failing to bind one says
        // nothing about validity, so the item then takes the ordinary route.
        const witnessed: ?Mesh = if (mapped_source) |selected| reference: {
            if (!mappedSourceOrder(file, selected.path, body_items, body_ordinal) or !item_transform.isIdentity()) break :reference null;
            break :reference mappedVoidedReference(mesh_alloc, alloc, file, bi.item, context.curve_quality) catch |err| {
                try errors.propagateResource(err);
                break :reference null;
            };
        } else null;
        if (witnessed != null) preserve_map_transform = true else mapped_source = null;
        var mapped: ?Mesh = (if (witnessed) |mesh| mesh else built: {
            // A distorted but still closed mesh need not fail validation.
            // Choose the storage frame before the first binary32 conversion.
            const origin = if (solid_origin) |point| item_transform.transformPoint(point) else null;
            // Only extrusions have an endpoint proof for a distant master.
            const master_origin = if (preserve_map_transform and bi.item.isType("IFCEXTRUDEDAREASOLID")) solid_origin else null;
            if (origin != null and master_origin == null) preserve_map_transform = false;
            const storage = if (origin) |at| mapping_mod.Mat4.mul(translationBy(vec.scale(at, -1)), item_transform) else item_transform;
            const frame = if (origin) |at| mapping_mod.Mat4.mul(item_placement, translationBy(at)) else item_placement;
            const reuse_scratch = opts.internal_text_output and separate.len > 1 and mapping_mod.isFacetedBrep(bi.item);
            const item_scratch = if (reuse_scratch) item_arena.allocator() else alloc;
            const direct = mapBodyItemMesh(context, openings_index, file, item_scratch, mesh_alloc, if (builtin.single_threaded) null else opts.internal_masters, bi.item, storage, host, subtract_voids, frame, bi.via_map and (origin == null or master_origin != null), if (preserve_map_transform) sampling else null, master_origin, &master_auto_origin, &master_meta, &preserve_map_transform, &defer_map_translation, !bake_product_placement or !want_analytic, analytic_out, if (observer != null) &item_issues else null, if ((ordinary_faceted or boolean or (!bake_product_placement and bi.item.isType("IFCEXTRUDEDAREASOLID"))) and (measurements != null or bake_product_placement)) &measured else null);
            if (reuse_scratch) _ = item_arena.reset(.{ .retain_with_limit = 512 * 1024 });
            // Features thinner than the binary32 grid at the authored distance
            // are gone from a direct build. Go back to the f64 source. A brep
            // reports that as an error, and null for invalid topology.
            const gone = if (direct) |mesh| missing: {
                if (mesh != null) anchor = if (origin != null) origin else if (master_auto_origin) |point| item_transform.transformPoint(point) else null;
                break :missing mesh == null and !mapping_mod.isAdvancedBrep(bi.item);
            } else |err| err == error.IncompleteGeometry;
            if (gone and anchorable and !placement_issues.incomplete()) if (sourcePoint(file, bi.item)) |point| {
                const at = item_transform.transformPoint(point);
                var local_issues: diagnostics.Issues = .{};
                var local_bound: ?absolute.Bound = null;
                if (anchoredMesh(context, mesh_alloc, openings_index, file, alloc, bi.item, item_transform, host, subtract_voids, item_placement, at, if (observer != null) &local_issues else null, &local_bound) catch |err| {
                    if (err == error.GeometryTooLarge and local_issues.has(.resource_limit)) {
                        const sub = local_issues.subId(.resource_limit, .resource_limit);
                        if (sub != 0) item_issues.addDetail(.resource_limit, .resource_limit, sub);
                    }
                    break :built err;
                }) |mesh| {
                    item_issues = local_issues;
                    measured = local_bound;
                    anchor = at;
                    preserve_map_transform = false;
                    defer_map_translation = false;
                    break :built mesh;
                }
            };
            break :built direct;
        }) catch |err| retry: {
            if (err == error.IncompleteGeometry and !item_issues.incomplete() and !placement_issues.incomplete()) {
                const retry_mesh = try retryExtrudeWithContextPrecision(
                    mesh_alloc,
                    alloc,
                    file,
                    inst,
                    bi.item,
                    analytical,
                    item_transform,
                    bi.transform,
                    placement,
                    item_placement,
                    subtract_voids and openings_index.contains(inst.id),
                    analytic_out,
                    context.curve_quality,
                    markers != null,
                    if (measurements != null or bake_product_placement) &measured else null,
                );
                if (retry_mesh) |mesh| {
                    axis_voided_retry = hasVoidedProfile(file, bi.item) and measured == null;
                    preserve_map_transform = false;
                    defer_map_translation = false;
                    break :retry mesh;
                }
            }
            if ((err == error.IncompleteGeometry or err == error.BooleanOperationFailed) and
                measurements != null and !bake_product_placement and !want_analytic and bi.transform.isIdentity() and
                !placement_issues.incomplete() and placement.isRigid() and
                (bi.item.isType("IFCBOOLEANRESULT") or bi.item.isType("IFCEXTRUDEDAREASOLID")))
            {
                const local = localSweep(mesh_alloc, alloc, file, bi.item, context.curve_quality, if (subtract_voids) host else null, placement, openings_index) catch |failure| failed: {
                    try errors.propagateResource(failure);
                    break :failed null;
                };
                if (local) |value| {
                    var owned = value.mesh;
                    errdefer owned.deinit();
                    try measurements.?.values.append(measurements.?.allocator, if (value.bound) |b| .{ .source = b } else .none);
                    try groups.append(alloc, .{ .mesh = owned, .source_issues = .{}, .source_ordinal = body_ordinal, .item_id = bi.item.id, .diagnostic_location = .{ .item_id = bi.item.id, .source_id = bi.item.id }, .representation_map_id = null, .map_transform = value.offset, .map_transform_baked = false, .placement_transform = placement, .projected_openings = value.projected_openings });
                    if (observer) |observed| observed.item(bi.item.id, .complete, .{});
                    continue;
                }
            }
            if (err == error.OutOfMemory or err == error.GeometryTooLarge or observer == null) {
                if (err == error.GeometryTooLarge) if (observer) |observed| {
                    const sub = item_issues.subId(.resource_limit, .resource_limit);
                    if (sub != 0) observed.limit_sub_id = sub;
                };
                return err;
            }
            const reason: diagnostics.Reason = switch (err) {
                error.UnsupportedBooleanOperator, error.UnsupportedBooleanOperand => .unsupported_boolean,
                error.InvalidBoolean => .invalid_boolean,
                error.BooleanCycle => .boolean_cycle,
                error.BooleanDepthExceeded => .boolean_depth,
                error.IncompleteGeometry => if (item_issues.has(.invalid_placement)) .invalid_placement else .invalid_geometry,
                else => .boolean_failed,
            };
            if (!item_issues.has(reason)) {
                if (reason == .invalid_geometry)
                    try mapping_mod.noteRejectedItem(file, alloc, bi.item, .precision_loss, &item_issues, context.curve_quality)
                else
                    item_issues.addDetail(reason, diagnostics.defaultDetail(reason), bi.item.id);
            }
            observer.?.item(bi.item.id, if (reason == .unsupported_boolean) .unsupported else .failed, item_issues);
            continue;
        };
        // An item with faceted operands or openings owes the precision that they
        // owe.
        if (measurements != null or bake_product_placement) if (progress.faceted) |bound| {
            measured = bound;
        };
        if ((boolean or progress.faceted != null) and measured != null) ordinary_faceted = true;
        // A missing precision on one path prevents render certification but
        // does not erase the finest declared threshold for a face diagnostic.
        const precision_context: item_precision.Item = if (ordinary_faceted) productPrecisionContext(alloc, file, inst, bi.item, analytical) catch |err| invalid: {
            if (err == error.OutOfMemory) {
                if (mapped) |*mesh| mesh.deinit();
                if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                return error.OutOfMemory;
            }
            break :invalid .{ .invalid = true };
        } else .{};
        const ordinary_context_valid = !precision_context.invalid;
        const ordinary_precision = if (ordinary_context_valid) precision_context.precision else null;
        const precision_faceted = ordinary_faceted and ordinary_precision != null;
        // An occurrence's declared precision does not belong to a shared
        // map master. Retry only missing planar shells in their own frame,
        // preserving the original source diagnostic and strict rejection.
        if (mapped == null and precision_faceted and mapping_mod.isAdvancedBrep(bi.item) and
            item_placement.isRigid() and !placement_issues.incomplete() and
            !(subtract_voids and openings_index.contains(inst.id)))
        {
            mapped = try retryPlanarBrep(mesh_alloc, alloc, file, bi.item, item_transform, ordinary_precision.?, &measured);
            preserve_map_transform = false;
            defer_map_translation = false;
        }
        if (anchorable and anchor == null and mapped != null and mapped.?.nv > 0) {
            const mesh = &mapped.?;
            errdefer mesh.deinit();
            const scale = context.strict_unit_scale orelse 0;
            if (measured) |bound| if (vec.length(bound) * scale > @import("render_tolerance.zig").displacement_metres / 8) {
                const corner = taxonomy_mod.Point3{ mesh.verts[0], mesh.verts[1], mesh.verts[2] };
                var at = if (preserve_map_transform) item_transform.transformPoint(corner) else corner;
                if (defer_map_translation) at = vec.add(at, .{ item_transform.m[3], item_transform.m[7], item_transform.m[11] });
                var local_bound: ?absolute.Bound = null;
                var local_issues: diagnostics.Issues = .{};
                if (anchoredMesh(context, mesh_alloc, openings_index, file, alloc, bi.item, item_transform, host, subtract_voids, item_placement, at, &local_issues, &local_bound) catch |err| {
                    if (err == error.GeometryTooLarge) if (observer) |observed| {
                        const sub = local_issues.subId(.resource_limit, .resource_limit);
                        if (sub != 0) observed.limit_sub_id = sub;
                    };
                    return err;
                }) |local| {
                    mesh.deinit();
                    mapped = local;
                    // The coarse build may have dropped faces that this keeps.
                    if (observer != null) item_issues = local_issues;
                    measured = local_bound;
                    anchor = at;
                    preserve_map_transform = false;
                    defer_map_translation = false;
                }
            };
        }
        {
            errdefer if (mapped) |*mesh| mesh.deinit();
            var opening_only: diagnostics.Issues = .{};
            opening_only.add(.opening_fallback);
            // Only this leaf's unchanged profile may use its reference. It comes
            // before a frame chosen only for the declared precision.
            const strict_frame = spacing_limit < @import("render_tolerance.zig").displacement_metres and
                distantSolidOrigin(file, bi.item, context.strict_unit_scale, false, @import("render_tolerance.zig").displacement_metres) == null;
            if (mapped != null and (anchor == null or strict_frame) and mapped_source == null and !axis_voided_retry and markers != null and
                !bake_product_placement and !want_analytic and item_transform.isIdentity() and
                hasVoidedProfile(file, bi.item) and !placement_issues.incomplete() and
                (item_issues.bits == 0 or item_issues.bits == opening_only.bits) and !progress.cut)
            reference: {
                const source_frame = @import("source_frame.zig");
                const outer = source_frame.product(file, inst) orelse break :reference;
                if (!std.mem.eql(f64, &outer.nominal.m, &placement.m)) break :reference;
                const unit_scale = context.strict_unit_scale orelse break :reference;
                if (source_frame.explicitLengthScale(file, unit_scale) == null) break :reference;
                var marker: preparation_context_mod.SourceMarker = undefined;
                var selected_map: ?MappedSourceSelection = null;
                if (bi.via_map) {
                    selected_map = try mappedVoidedSelection(alloc, file, inst, bi.item, analytical) orelse break :reference;
                    if (!mappedSourceOrder(file, selected_map.?.path, body_items, body_ordinal)) break :reference;
                    if (!source_frame.canonicalContext(file, selected_map.?.selection.root_representation_id) or
                        !source_frame.canonicalContext(file, selected_map.?.selection.representation_id)) break :reference;
                    marker = mappedSourceMarker(inst, bi.item, selected_map.?, analytical, groups.items.len);
                } else {
                    marker = try directSourceMarker(alloc, file, inst, bi.item, analytical, groups.items.len) orelse break :reference;
                    if (!source_frame.canonicalContext(file, marker.representation_id)) break :reference;
                }
                var candidate = (mappedVoidedReference(mesh_alloc, alloc, file, bi.item, context.curve_quality) catch |err| {
                    try errors.propagateResource(err);
                    break :reference;
                }) orelse break :reference;
                var adopted = false;
                defer if (!adopted) candidate.deinit();
                // The text consumer verifies this selected witness against
                // actual f64 output; GLB keeps its unchanged f32 preview.
                if (!opts.internal_text_output and !try mappedSourcePreview(alloc, file, marker, candidate, placement, unit_scale, opts.internal_render_include_normals orelse true, context.curve_quality, false)) break :reference;
                if (unrebased_unit_scale) |render_scale| {
                    const render_world = mapping_mod.Mat4.mul(placement, bi.transform);
                    adopted_preview_matches = render_scale == unit_scale and
                        std.mem.eql(u8, std.mem.asBytes(&placement.m), std.mem.asBytes(&render_world.m));
                }
                mapped.?.deinit();
                mapped = candidate;
                measured = null;
                anchor = null;
                adopted = true;
                preserve_map_transform = true;
                defer_map_translation = false;
                mapped_source = selected_map;
                axis_voided_retry = selected_map == null;
            }
        }
        const measured_extrude = !ordinary_faceted and measured != null;
        {
            if (mapped) |*mesh| if (mesh.nt != 0 and mesh.nv != 0) {
                var retained_local = preserve_map_transform or defer_map_translation;
                if (ordinary_faceted and ordinary_precision == null and retained_local) {
                    var frame = if (preserve_map_transform) (if (master_auto_origin) |pt| translationBy(vec.scale(pt, -1)) else mapping_mod.Mat4.identity()) else item_transform;
                    if (defer_map_translation) {
                        frame.m[3] = 0;
                        frame.m[7] = 0;
                        frame.m[11] = 0;
                    }
                    const certified = certifyLocalMesh(file, alloc, bi.item, frame, item_placement, mesh.*, context.curve_quality, if (observer != null) &item_issues else null, false) catch |err| {
                        mesh.deinit();
                        if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                        return err;
                    };
                    if (!certified) {
                        // A local cache refusal must retain the ordinary direct-f64
                        // fallback, where mapping and placement can cancel first.
                        mesh.deinit();
                        item_issues = .{};
                        measured = null;
                        const direct = mapBodyItemMeshUncached(mesh_alloc, openings_index, file, alloc, bi.item, item_transform, host, subtract_voids, item_placement, analytic_out, if (observer != null) &item_issues else null, context.curve_quality, &measured, context.cancellation) catch |err| {
                            if (err == error.GeometryTooLarge) if (observer) |observed| {
                                const sub = item_issues.subId(.resource_limit, .resource_limit);
                                if (sub != 0) observed.limit_sub_id = sub;
                            };
                            try errors.propagateResource(err);
                            if (item_issues.bits == 0) item_issues.addDetail(.invalid_geometry, .source_walk, bi.item.id);
                            if (observer) |observed| observed.item(bi.item.id, .failed, item_issues) else return err;
                            continue;
                        };
                        mesh.* = direct orelse {
                            if (item_issues.bits == 0) item_issues.addDetail(.invalid_geometry, .source_walk, bi.item.id);
                            if (observer) |observed| observed.item(bi.item.id, .failed, item_issues) else return error.IncompleteGeometry;
                            continue;
                        };
                        preserve_map_transform = false;
                        defer_map_translation = false;
                        retained_local = false;
                    }
                }
                if (bake_product_placement and retained_local) {
                    var output_transform = if (preserve_map_transform) item_transform else mapping_mod.Mat4.identity();
                    if (defer_map_translation) {
                        output_transform.m[3] = item_transform.m[3];
                        output_transform.m[7] = item_transform.m[7];
                        output_transform.m[11] = item_transform.m[11];
                    }
                    if (anchor) |at| {
                        output_transform = withTranslation(output_transform, at);
                        anchor = null;
                    }
                    applyWorldTransform(mesh, output_transform, precision_faceted, if (ordinary_faceted) &measured else null) catch |err| {
                        mesh.deinit();
                        if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                        if (err == error.GeometryTooLarge) return err;
                        item_issues.addDetail(.invalid_geometry, .precision_loss, bi.item.id);
                        if (observer) |observed| {
                            observed.item(bi.item.id, .failed, item_issues);
                        } else return error.IncompleteGeometry;
                        continue;
                    };
                }
                const use_cached_flags = master_meta.flags.checked and !bake_product_placement and retained_local and mesh.borrowed and !mesh.oblique;
                const structurally_valid = if (use_cached_flags) master_meta.flags.export_valid else valid: {
                    mesh.validateForExport() catch break :valid false;
                    if (mesh.oblique) {
                        const sound = @import("slab_source.zig").boundsStoredPrism(alloc, mesh.verts, mesh.tris) catch |err| {
                            mesh.deinit();
                            if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                            return err;
                        };
                        if (!sound) break :valid false;
                    }
                    for (mesh.norms) |component| if (!std.math.isFinite(component)) break :valid false;
                    break :valid true;
                };
                const world_accurate = if (bake_product_placement and ordinary_faceted and !ordinary_context_valid) false else if (bake_product_placement and (precision_faceted or measured_extrude)) valid: {
                    _ = @import("../units.zig").resolveLengthStrict(file) orelse {
                        item_issues.addDetail(.invalid_geometry, .invalid_attribute, bi.item.id);
                        break :valid false;
                    };
                    const bound = measured orelse break :valid false;
                    const precision = (productItemPrecision(alloc, file, inst, bi.item, analytical) catch |err| {
                        mesh.deinit();
                        if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                        return err;
                    }) orelse break :valid false;
                    break :valid absolute.within(bound, precision);
                } else true;
                // Without a measured consumer, no later proof can authorize collapsed local faces.
                const require_triangles = (ordinary_faceted and measurements == null and !bake_product_placement) or
                    (!precision_faceted and !measured_extrude and (bake_product_placement or !preserve_map_transform));
                const valid = structurally_valid and world_accurate and
                    (!require_triangles or (if (use_cached_flags) master_meta.flags.nondegenerate else nondegenerateMeshTriangles(mesh.*))) and
                    (!ordinary_faceted or (if (use_cached_flags) master_meta.flags.positive_support else meshHasPositiveSupport(mesh.*))) and
                    (!(ordinary_faceted or require_triangles) or !closedSolidItem(file, bi.item) or (if (use_cached_flags) master_meta.flags.closed_volume else closedMeshHasVolume(mesh.*)));

                if (!valid) {
                    mesh.deinit();
                    if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                    if (!item_issues.has(.invalid_geometry)) item_issues.addDetail(.invalid_geometry, .precision_loss, bi.item.id);
                    if (observer) |observed| {
                        observed.item(bi.item.id, .failed, item_issues);
                    } else return error.IncompleteGeometry;
                    continue;
                }
                if (!precision_faceted and !measured_extrude and bake_product_placement and !retained_local and !worldMeshHasResolution(mesh.*)) {
                    const exact_extrude = if (!subtract_voids or !openings_index.contains(inst.id))
                        sourceExtrudeOutputAccurate(file, alloc, bi.item, item_transform, mesh.*, context.curve_quality) catch |err| {
                            mesh.deinit();
                            if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                            return err;
                        }
                    else
                        null;
                    const matches = if (exact_extrude) |accurate| accurate else worldMeshMatchesRebasedSource(file, alloc, openings_index, bi.item, item_transform, host, subtract_voids, mesh.*, context.curve_quality, if (observer != null) &item_issues else null) catch |err| {
                        mesh.deinit();
                        if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                        return err;
                    };
                    if (!matches) {
                        mesh.deinit();
                        if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                        item_issues.addDetail(.invalid_geometry, .precision_loss, bi.item.id);
                        if (observer) |observed| {
                            observed.item(bi.item.id, .failed, item_issues);
                        } else return error.IncompleteGeometry;
                        continue;
                    }
                }
                if (unrebased_unit_scale) |unit_scale| if (mapped_source != null or axis_voided_retry) {
                    const normals = opts.internal_render_include_normals orelse true;
                    const marker = if (mapped_source) |selected| mappedSourceMarker(inst, bi.item, selected, analytical, groups.items.len) else (directSourceMarker(alloc, file, inst, bi.item, analytical, groups.items.len) catch |err| {
                        mesh.deinit();
                        if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                        return err;
                    }) orelse {
                        mesh.deinit();
                        return error.IncompleteGeometry;
                    };
                    // Adoption already checked this unchanged mesh with the same inputs.
                    const accurate = adopted_preview_matches or (mappedSourcePreview(alloc, file, marker, mesh.*, mapping_mod.Mat4.mul(placement, bi.transform), unit_scale, normals, context.curve_quality, if (observer) |observed| observed.report.mode == .best_effort else false) catch |err| {
                        mesh.deinit();
                        return err;
                    });
                    if (!accurate) {
                        mesh.deinit();
                        if (axis_voided_retry) {
                            item_issues.addDetail(.invalid_geometry, .precision_loss, bi.item.id);
                            if (observer) |observed| if (observed.report.mode == .strict) {
                                observed.item(bi.item.id, .failed, item_issues);
                                observed.report.fatal(.invalid_geometry);
                            };
                            // Best effort attributes this item and excludes its product.
                            if (observer) |observed| observed.abort_detail = .precision_loss;
                            return error.IncompleteGeometry;
                        }
                        item_issues.addDetail(.invalid_geometry, .precision_loss, bi.item.id);
                        if (observer) |observed| observed.item(bi.item.id, .failed, item_issues) else return error.IncompleteGeometry;
                        continue;
                    }
                };
                if (if (mapped_source == null and !axis_voided_retry and !precision_faceted) unrebased_unit_scale else null) |unit_scale| {
                    var remaining = if (preserve_map_transform) bi.transform else mapping_mod.Mat4.identity();
                    if (defer_map_translation) {
                        remaining.m[3] = bi.transform.m[3];
                        remaining.m[7] = bi.transform.m[7];
                        remaining.m[11] = bi.transform.m[11];
                    }
                    if (anchor) |at| remaining = withTranslation(remaining, at);
                    const world = mapping_mod.Mat4.mul(placement, remaining);
                    render_check: {
                        const rendering: Error!void = if (measured_extrude and measuredExtrusionItem(file, bi.item))
                            if (measuredExtrudeRenderAccurate(alloc, file, inst, bi.item, analytical, mesh.*, measured.?, world, unit_scale)) |accurate| (if (accurate) {} else error.IncompleteGeometry) else |err| err
                        else
                            checkUnrebasedRenderMesh(mesh.*, world, unit_scale);
                        rendering catch |err| {
                            // The completed ordinary mesh is the reference only for
                            // this placement stage. Keep its final obligation separate
                            // from source conversion error and never cache approval.
                            if (err == error.IncompleteGeometry and measurements != null and
                                measured == null and !axis_voided_retry and !want_analytic and !bake_product_placement and
                                bi.item.isType("IFCEXTRUDEDAREASOLID") and subtract_voids and openings_index.contains(inst.id) and
                                unit_scale == 1 and remaining.isIdentity() and placement.isRigid())
                            stage: {
                                const declared = ordinaryProductPrecision(alloc, file, inst, bi.item, analytical) catch |failure| {
                                    if (failure != error.OutOfMemory) break :stage;
                                    mesh.deinit();
                                    if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                                    return error.OutOfMemory;
                                };
                                const precision = declared orelse break :stage;
                                if ((@import("../units.zig").resolveLengthStrict(file) orelse break :stage) != unit_scale) break :stage;
                                var serialized: [16]f32 = undefined;
                                for (0..4) |column| for (0..4) |row| {
                                    serialized[4 * column + row] = @floatCast(@import("render_matrix.zig").component(world, row, column, unit_scale, .{ 0, 0, 0 }, null));
                                };
                                const accurate_stage = @import("render_matrix.zig").placementAccurate(mesh.verts, mesh.tris, 3, 0, mesh.nv, world, &serialized, unit_scale, .{ 0, 0, 0 }, precision) catch |failure| {
                                    mesh.deinit();
                                    if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                                    return failure;
                                };
                                if (accurate_stage) {
                                    placement_owed = true;
                                    break :render_check;
                                }
                            }
                            const accurate = if (err == error.IncompleteGeometry and preserve_map_transform and !defer_map_translation and
                                anchor == null and !item_issues.incomplete() and !placement_issues.incomplete() and
                                !(subtract_voids and openings_index.contains(inst.id)))
                                sourceExtrudeRenderAccurate(file, alloc, inst, bi.item, mesh.*, world, unit_scale, analytical) catch |resource| {
                                    mesh.deinit();
                                    if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                                    return resource;
                                }
                            else
                                false;
                            if (accurate) break :render_check;
                            // A straight zero-hole source uses the same axis-product
                            // proof, only after the unchanged ordinary mesh failed.
                            if (err == error.IncompleteGeometry and markers != null and !bake_product_placement and !want_analytic and
                                bi.via_map and preserve_map_transform and !defer_map_translation and item_transform.isIdentity() and
                                !item_issues.incomplete() and !placement_issues.incomplete() and
                                !(subtract_voids and openings_index.contains(inst.id)) and
                                @import("slab_source.zig").straightClosedProfile(file, bi.item))
                            source_retry: {
                                const selected = (mappedVoidedSelection(alloc, file, inst, bi.item, analytical) catch |failure| {
                                    mesh.deinit();
                                    if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                                    return failure;
                                }) orelse break :source_retry;
                                if (!mappedSourceOrder(file, selected.path, body_items, body_ordinal)) break :source_retry;
                                const marker = mappedSourceMarker(inst, bi.item, selected, analytical, groups.items.len);
                                const proved = mappedSourcePreview(alloc, file, marker, mesh.*, world, unit_scale, opts.internal_render_include_normals orelse true, context.curve_quality, false) catch |resource| {
                                    mesh.deinit();
                                    if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                                    return resource;
                                };
                                if (proved) {
                                    mapped_source = selected;
                                    break :render_check;
                                }
                            }

                            if (err == error.IncompleteGeometry and measurements != null and observer != null and observer.?.report.mode == .best_effort) {
                                _ = ordinaryProductPrecision(alloc, file, inst, bi.item, analytical) catch |failure| {
                                    mesh.deinit();
                                    if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                                    if (failure == error.OutOfMemory) return error.OutOfMemory;
                                    if (observer) |observed| observed.abort_detail = .missing_precision;
                                    return error.IncompleteGeometry;
                                };
                                deferred_render = true;
                                break :render_check;
                            }
                            mesh.deinit();
                            if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                            if (err == error.GeometryTooLarge) return err;
                            item_issues.addDetail(.invalid_geometry, .precision_loss, bi.item.id);
                            if (observer) |observed| {
                                observed.item(bi.item.id, .failed, item_issues);
                            } else return error.IncompleteGeometry;
                            continue;
                        };
                    }
                }
            };
        }
        const sheet = measurements != null and body_items.len > 1 and observer != null and
            observer.?.report.mode == .best_effort and bi.item.isType("IFCPOLYGONALFACESET") and
            closedFacetedItem(file, bi.item) and mapped != null and pairedSheets(mapped.?);
        if (sheet) item_issues.addDetail(.invalid_geometry, .invalid_attribute, bi.item.id);
        if (observer) |observed| {
            if (mapped) |mesh| {
                // Compare after cache lookup and any local rebasing retry. The
                // precision belongs to the item's representation paths, while
                // the measurement belongs to its untransformed source.
                // Each lift accounts for its own coordinate rounding before
                // aggregation. The report still gives the unadjusted maximum.
                const empty = mesh.nt == 0 or mesh.nv == 0;
                if (!empty and item_issues.face_deviation.lower_bound > (precision_context.precision orelse 1e-5) * (1 + 1e-10) and
                    (bi.item.isType("IFCPOLYGONALFACESET") or mapping_mod.isFacetedBrep(bi.item)))
                    item_issues.addDetail(.invalid_geometry, .non_planar_face, bi.item.id);
                const outcome: diagnostics.Outcome = if (empty) .empty else if (item_issues.incomplete()) .partial else .complete;
                observed.item(bi.item.id, outcome, item_issues);
            } else {
                if (item_issues.bits == 0) item_issues.addDetail(.invalid_geometry, .source_walk, bi.item.id);
                observed.item(bi.item.id, if (item_issues.has(.unsupported_item)) .unsupported else .failed, item_issues);
            }
        }
        if (mapped) |m| {
            var mm = m;
            // Isolated render meshes already contain the map's linear part.
            // They cannot be shared or reflect that part a second time.
            const isolated_render_mesh = !bake_product_placement and bi.via_map and
                !preserve_map_transform;
            var remaining_map = if (isolated_render_mesh) mapping_mod.Mat4.identity() else bi.transform;
            if (defer_map_translation) {
                remaining_map.m[3] = bi.transform.m[3];
                remaining_map.m[7] = bi.transform.m[7];
                remaining_map.m[11] = bi.transform.m[11];
            }
            if (anchor) |at| remaining_map = withTranslation(if (preserve_map_transform) remaining_map else mapping_mod.Mat4.identity(), at);
            groups.append(alloc, .{
                .mesh = mm,
                .faceted = ordinary_faceted,
                .double_sided_surface = sheet,
                .deferred_render = deferred_render,
                .source_issues = item_issues,
                .source_ordinal = body_ordinal,
                .mapped_style_id = bi.mapped_style_id,
                .item_id = bi.item.id,
                .diagnostic_location = .{ .item_id = if (bi.first_item_id == 0) bi.item.id else bi.first_item_id, .source_id = bi.representation_map_id orelse bi.item.id },
                .representation_map_id = if (isolated_render_mesh or mapped_source != null) null else bi.representation_map_id,
                .map_sampling_level = if (preserve_map_transform and sampling != null) sampling.?.level else null,
                .map_anchored = preserve_map_transform and anchor != null and solid_origin != null,
                .map_transform = remaining_map,
                .map_transform_baked = anchor == null and (bake_product_placement or (!preserve_map_transform and !defer_map_translation)),
                .placement_transform = placement,
                .analytic_extrude = analytic_slot,
                .immutable_master_id = if (preserve_map_transform and !defer_map_translation and anchor == null and mm.borrowed and mapped_source == null and !axis_voided_retry) master_meta.id else 0,
            }) catch {
                mm.deinit();
                if (analytic_slot) |ae| mesh_alloc.free(ae.edges);
                return error.OutOfMemory;
            };
            if (measurements) |out| try out.values.append(out.allocator, if (placement_owed) .placement else if (measured) |bound| .{ .source = bound } else .none);
            if (axis_voided_retry) {
                try markers.?.append(try directSourceMarker(alloc, file, inst, bi.item, analytical, groups.items.len - 1) orelse return error.IncompleteGeometry);
            } else if (mapped_source) |selected| {
                try markers.?.append(mappedSourceMarker(inst, bi.item, selected, analytical, groups.items.len - 1));
            }
        }
    }
    if (observer) |observed| observed.begin(0);
    // An opening may miss some items, but an item that failed says nothing
    // about it.
    if (projections != null or groups.items.len == body_items.len) for (progress.met, 0..) |met, i| if (!met) {
        const opening = openings_index.get(inst.id).?.direct.items[i].id;
        const observed = observer orelse return error.IncompleteGeometry;
        var issues: diagnostics.Issues = .{};
        issues.addDetail(.opening_fallback, .opening_no_intersection, opening);
        observed.record(opening, issues);
    };
    if (groups.items.len == 0) return null;
    return try groups.toOwnedSlice(alloc);
}

const GroupedTestGeometry = struct {
    allocator: std.mem.Allocator,
    context: PreparationContext,
    groups: []ItemMesh,

    fn init(
        allocator: std.mem.Allocator,
        file: *IfcFile,
        product: EntityInstance,
        opts: ConvertGeomOptions,
    ) !GroupedTestGeometry {
        var context = try PreparationContext.init(allocator, file);
        errdefer context.deinit();
        const groups = (try walkElementGrouped(
            &context,
            file,
            allocator,
            product,
            opts,
            true,
        )) orelse return error.TestUnexpectedResult;
        return .{ .allocator = allocator, .context = context, .groups = groups };
    }

    fn deinit(self: *GroupedTestGeometry) void {
        for (self.groups) |*group| {
            group.mesh.deinit();
            if (group.analytic_extrude) |analytic| self.context.allocator.free(analytic.edges);
        }
        self.allocator.free(self.groups);
        self.context.deinit();
        self.* = undefined;
    }

    fn onlyMesh(self: *const GroupedTestGeometry) !Mesh {
        try std.testing.expectEqual(@as(usize, 1), self.groups.len);
        return self.groups[0].mesh;
    }

    fn vertexCount(self: *const GroupedTestGeometry) u32 {
        var count: u32 = 0;
        for (self.groups) |group| count += group.mesh.nv;
        return count;
    }

    fn triangleCount(self: *const GroupedTestGeometry) u32 {
        var count: u32 = 0;
        for (self.groups) |group| count += group.mesh.nt;
        return count;
    }
};

test "horizontal section sweep maps an S-bend beam through product preparation" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4X3_ADD2", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCCIRCLE(#2,100.);",
        "#4=IFCCURVESEGMENT(.CONTINUOUS.,#2,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(50.),#3);",
        "#5=IFCCARTESIANPOINT((47.942553860420304,12.241743810962724));",
        "#6=IFCDIRECTION((0.8775825618903728,0.479425538604203));",
        "#7=IFCAXIS2PLACEMENT2D(#5,#6);",
        "#8=IFCCURVESEGMENT(.CONTSAMEGRADIENT.,#7,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(-50.),#3);",
        "#9=IFCCOMPOSITECURVE((#4,#8),.F.);",
        "#10=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#9);",
        "#11=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(100.),$,$,$,#9);",
        "#12=IFCAXIS2PLACEMENTLINEAR(#10,$,$);",
        "#13=IFCAXIS2PLACEMENTLINEAR(#11,$,$);",
        "#14=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.);",
        "#15=IFCSECTIONEDSOLIDHORIZONTAL(#9,(#14,#14),(#12,#13));",
        "#16=IFCSHAPEREPRESENTATION(#990003,'Body','SectionedSolidHorizontal',(#15));",
        "#17=IFCPRODUCTDEFINITIONSHAPE($,$,(#16));",
        "#18=IFCBEAM('beam',$,$,$,$,$,#17,$,$);",
        // A 0.5 radian tangent jump at the same join is an unsupported
        // corner, and must not abort unrelated products as a resource error.
        "#19=IFCAXIS2PLACEMENT2D(#5,$);",
        "#20=IFCCURVESEGMENT(.CONTINUOUS.,#19,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(-50.),#3);",
        "#21=IFCCOMPOSITECURVE((#4,#20),.F.);",
        "#22=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#21);",
        "#23=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(100.),$,$,$,#21);",
        "#24=IFCAXIS2PLACEMENTLINEAR(#22,$,$);",
        "#25=IFCAXIS2PLACEMENTLINEAR(#23,$,$);",
        "#26=IFCSECTIONEDSOLIDHORIZONTAL(#21,(#14,#14),(#24,#25));",
        "#27=IFCSHAPEREPRESENTATION(#990003,'Body','SectionedSolidHorizontal',(#26));",
        "#28=IFCPRODUCTDEFINITIONSHAPE($,$,(#27));",
        "#29=IFCBEAM('corner',$,$,$,$,$,#28,$,$);",
    });
    var file = try parser.parseBytes(a, src, "s-bend.ifc");
    defer file.deinit();
    var rejected = diagnostics.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, GroupedTestGeometry.init(a, &file, file.byId(29).?, .{ .diagnostics = &rejected }));
    var report = diagnostics.Report{ .mode = .strict };
    var grouped = try GroupedTestGeometry.init(a, &file, file.byId(18).?, .{
        .diagnostics = &report,
        .curve_quality = .{ .chord_error_metres = 0.0001 },
    });
    defer grouped.deinit();
    const beam = try grouped.onlyMesh();
    try beam.validateForExport();
    try std.testing.expectEqual(@as(u64, 15), grouped.groups[0].item_id);
    try std.testing.expect(beam.nv > 8);
    try std.testing.expectApproxEqAbs(@as(f64, 200), meshSignedVolume6(beam) / 6, 0.001);
}

fn sweptDiskFixture(comptime schema: []const u8, comptime curves: []const u8, comptime sweep_args: []const u8) []const u8 {
    return step_fixture.document(schema, &.{
        "#1=IFCCARTESIANPOINT((1.,2.,3.));",
        "#2=IFCCARTESIANPOINT((1.,2.,13.));",
        curves,
        "#7=IFCSWEPTDISKSOLID(" ++ sweep_args ++ ");",
        "#20=IFCSHAPEREPRESENTATION($,'Body','AdvancedSweptSolid',(#7));",
        "#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));",
        "#30=IFCCOLUMN('column',$,$,$,$,$,#21,$);",
    });
}

test "straight swept disks preserve trimming, reversed curves and annular volume" {
    const a = std.testing.allocator;
    inline for (.{
        .{ "#10=IFCPOLYLINE((#11,#12));\n#11=IFCCARTESIANPOINT((0.,0.,0.));\n#12=IFCCARTESIANPOINT((6.,8.,0.));", "#10,2.,$,0.2,0.7", @as(f64, -2), @as(f64, 2), @as(f64, 0), @as(f64, 5) },
        .{ "#10=IFCPOLYLINE((#1,#2));", "#10,2.,1.,$,$", @as(f64, 3), @as(f64, 13), @as(f64, 1), @as(f64, 10) },
        .{ "#10=IFCCOMPOSITECURVE((#11),.F.);\n#11=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.F.,#12);\n#12=IFCPOLYLINE((#1,#2));", "#10,2.,$,0.2,0.7", @as(f64, 6), @as(f64, 11), @as(f64, 0), @as(f64, 5) },
        .{ "#10=IFCINDEXEDPOLYCURVE(#11,(IFCLINEINDEX((2,1))),.F.);\n#11=IFCCARTESIANPOINTLIST3D(((1.,2.,3.),(1.,2.,13.)));", "#10,2.,$,0.2,0.7", @as(f64, 6), @as(f64, 11), @as(f64, 0), @as(f64, 5) },
        .{ "#10=IFCINDEXEDPOLYCURVE(#11,$,.F.);\n#11=IFCCARTESIANPOINTLIST3D(((1.,2.,3.),(1.,2.,13.)));", "#10,2.,$,$,$", @as(f64, 3), @as(f64, 13), @as(f64, 0), @as(f64, 10) },
    }) |case| {
        var file = try parser.parseBytes(a, sweptDiskFixture("IFC4", case[0], case[1]), "straight-disk.ifc");
        defer file.deinit();
        var store = try parser.RecordStore.initOwned(a, try a.dupe(u8, sweptDiskFixture("IFC4", case[0], case[1])));
        defer store.deinit();
        var lazy = IfcFile.init(a, "straight-disk-lazy.ifc");
        defer lazy.deinit();
        try lazy.loadFromRecordStore(&store);
        for ([_]*IfcFile{ &file, &lazy }) |input| {
            var report = diagnostics.Report{ .mode = .strict };
            var grouped = try GroupedTestGeometry.init(a, input, input.byId(30).?, .{ .diagnostics = &report });
            defer grouped.deinit();
            const mesh = try grouped.onlyMesh();
            try mesh.validateForExport();
            for (mesh.norms) |component| try std.testing.expect(std.math.isFinite(component));
            var low: f64 = std.math.inf(f64);
            var high: f64 = -std.math.inf(f64);
            var i: usize = 2;
            while (i < mesh.verts.len) : (i += 3) {
                low = @min(low, mesh.verts[i]);
                high = @max(high, mesh.verts[i]);
            }
            try std.testing.expectApproxEqAbs(case[2], low, 1e-5);
            try std.testing.expectApproxEqAbs(case[3], high, 1e-5);
            const volume = std.math.pi * (4.0 - case[4] * case[4]) * case[5];
            try std.testing.expectApproxEqRel(volume, signedVolume(mesh), 0.002);
            try std.testing.expectEqual(@as(u64, 1), report.counts.products[@backingInt(diagnostics.Outcome.complete)]);
        }
    }
}

test "indexed arcs advance a disk rail by their angle in the assigned unit, or in radians" {
    const a = std.testing.allocator;
    const rail = "#10=IFCINDEXEDPOLYCURVE(#11,(IFCLINEINDEX((1,2)),IFCARCINDEX((2,3,4)),IFCLINEINDEX((4,5))),.F.);\n" ++
        "#11=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(10.,0.,0.),(14.,4.,0.),(10.,8.,0.),(5.,8.,0.)));\n";
    const assigned = "#41=IFCUNITASSIGNMENT((#40));\n#42=IFCPROJECT('p',$,$,$,$,$,$,$,#41);";
    const radians = "#40=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n" ++ assigned;
    const degrees = "#40=IFCCONVERSIONBASEDUNIT(#43,.PLANEANGLEUNIT.,'DEGREE',#44);\n#43=IFCDIMENSIONALEXPONENTS(0,0,0,0,0,0,0);\n" ++
        "#44=IFCMEASUREWITHUNIT(IFCPLANEANGLEMEASURE(0.017453292519943295),#45);\n#45=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n" ++ assigned;
    const pi = std.math.pi;
    const Reading = enum { valid, repaired, invalid };
    inline for (.{
        .{ rail, "$,$", 15 + 4 * pi, Reading.valid },
        .{ rail, "0.,0.5", 5, Reading.valid },
        .{ rail, "0.,2.5707963267948966", 10 + 2 * pi, Reading.valid },
        .{ rail ++ radians, "0.,5.141592653589793", 15 + 4 * pi, Reading.valid },
        .{ rail ++ degrees, "0.,182.", 15 + 4 * pi, Reading.valid },
        .{ rail ++ degrees, "0.5,91.", 5 + 2 * pi, Reading.valid },
        // Without a unit only the whole rail is certain to be in degrees. The
        // end parameter carries the rounding of its exporter.
        .{ rail, "0.,182.00000000000017", 15 + 4 * pi, Reading.repaired },
        .{ rail, "0.,91.", 0, Reading.invalid },
        .{ rail, "0.5,182.", 0, Reading.invalid },
        .{ rail, "0.,183.", 0, Reading.invalid },
        .{ rail ++ radians, "0.,182.", 0, Reading.invalid },
    }) |case| {
        errdefer std.debug.print("sweep {s}\n", .{case[1]});
        var file = try parser.parseBytes(a, sweptDiskFixture("IFC4", case[0], "#10,1.,$," ++ case[1]), "indexed-arc.ifc");
        defer file.deinit();
        for ([_]diagnostics.Mode{ .strict, .best_effort }) |mode| {
            var report = diagnostics.Report{ .mode = mode };
            var grouped = GroupedTestGeometry.init(a, &file, file.byId(30).?, .{ .diagnostics = &report, .curve_quality = .{ .chord_error_metres = 0.001 } }) catch |err| {
                try std.testing.expect(case[3] == .invalid or (case[3] == .repaired and mode == .strict));
                try std.testing.expectEqual(if (mode == .strict) error.IncompleteGeometry else error.TestUnexpectedResult, err);
                continue;
            };
            defer grouped.deinit();
            try std.testing.expect(case[3] == .valid or (case[3] == .repaired and mode == .best_effort));
            const mesh = try grouped.onlyMesh();
            try mesh.validateForExport();
            try std.testing.expectApproxEqRel(@as(f64, pi * case[2]), signedVolume(mesh), 0.003);
            try std.testing.expectEqual(1, report.counts.products[@backingInt(@as(diagnostics.Outcome, if (case[3] == .valid) .complete else .partial))]);
        }
    }
}

test "terrain networks share the triangulated face set path and hide faces with negative flags" {
    const a = std.testing.allocator;
    const points = "#10=IFCCARTESIANPOINTLIST3D(((0.,0.,1.),(4.,0.,2.),(4.,4.,3.),(0.,4.,2.),(9.,9.,9.)),$);";
    inline for (.{
        .{ "$,.F.,((1,2,3),(1,3,4)),$,(0,5)", 2, true },
        .{ "$,.F.,((1,2,3),(1,3,4)),$,(-1,0)", 1, true },
        .{ "$,.F.,((1,2,3),(1,3,4)),$,(1,-2)", 1, true },
        // PnIndex reverses the four corners of the terrain.
        .{ "$,$,((4,3,2),(4,2,1)),(4,3,2,1),(0,0)", 2, true },
        // One integer per face, and an open surface.
        .{ "$,.F.,((1,2,3),(1,3,4)),$,(0)", 2, false },
        .{ "$,.F.,((1,2,3),(1,3,4)),$,(0,0,0)", 2, false },
        .{ "$,.F.,((1,2,3),(1,3,4)),$,(0,-1.)", 2, false },
        .{ "$,.F.,((1,2,3),(1,3,4)),$,$", 2, false },
        .{ "$,.T.,((1,2,3),(1,3,4)),$,(0,0)", 2, false },
        // A malformed face still owns its flag.
        .{ "$,.F.,((1,2,3),(1,2),(1,3,4)),$,(0,-1,0)", 2, false },
        .{ "$,.F.,((1,2,3),(1,2),(1,3,4)),$,(0,0,-1)", 1, false },
    }) |case| {
        errdefer std.debug.print("network {s}\n", .{case[0]});
        const src = step_fixture.document("IFC4X3_ADD2", &.{
            test_model_context,
            points,
            "#11=IFCTRIANGULATEDIRREGULARNETWORK(#10," ++ case[0] ++ ");",
            "#12=IFCSHAPEREPRESENTATION(#990003,'Body','Tessellation',(#11));",
            "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));",
            "#14=IFCGEOGRAPHICELEMENT('terrain',$,$,$,$,$,#13,$,.TERRAIN.);",
        });
        var file = try parser.parseBytes(a, src, "terrain.ifc");
        defer file.deinit();
        var store = try parser.RecordStore.initOwned(a, try a.dupe(u8, src));
        defer store.deinit();
        var lazy = IfcFile.init(a, "terrain-lazy.ifc");
        defer lazy.deinit();
        try lazy.loadFromRecordStore(&store);
        for ([_]*IfcFile{ &file, &lazy }) |input| {
            if (!case[2]) {
                var strict = diagnostics.Report{ .mode = .strict };
                try std.testing.expectError(error.IncompleteGeometry, GroupedTestGeometry.init(a, input, input.byId(14).?, .{ .diagnostics = &strict }));
            }
            try std.testing.expect(!closedSolidItem(input, input.byId(11).?));
            var report = diagnostics.Report{ .mode = if (case[2]) .strict else .best_effort };
            var grouped = try GroupedTestGeometry.init(a, input, input.byId(14).?, .{ .diagnostics = &report });
            defer grouped.deinit();
            const mesh = try grouped.onlyMesh();
            try mesh.validateForExport();
            try std.testing.expectEqual(case[1], mesh.nt);
            // Every face looks up, whichever index list names its corners.
            for (mesh.norms, 0..) |component, i| if (i % 3 == 2) try std.testing.expect(component > 0.5);
            try std.testing.expectEqual(1, report.counts.products[@backingInt(@as(diagnostics.Outcome, if (case[2]) .complete else .partial))]);
        }
    }
}

test "faces authored kilometres from their origin keep a local f64 anchor for rendering" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4X3_ADD2", &.{
        test_model_context,
        // At 42 km a binary32 step is 4 mm.
        "#10=IFCCARTESIANPOINTLIST3D(((42412.963,36819.602,78.003),(42413.463,36819.602,78.103),(42413.463,36820.102,78.203),(42412.963,36820.101,78.153)));",
        "#11=IFCTRIANGULATEDIRREGULARNETWORK(#10,$,.F.,((1,2,3),(1,3,4)),$,(0,0));",
        "#12=IFCSHAPEREPRESENTATION(#990003,'Body','Tessellation',(#11));",
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));",
        "#14=IFCGEOGRAPHICELEMENT('direct',$,$,$,$,$,#13,$,.TERRAIN.);",
        "#15=IFCDIRECTION((0.,1.,0.));#16=IFCDIRECTION((-1.,0.,0.));#17=IFCCARTESIANPOINT((100.,0.,0.));",
        "#18=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#15,#16,#17,1.,$);",
        "#19=IFCREPRESENTATIONMAP(#990002,#12);",
        "#20=IFCMAPPEDITEM(#19,#18);",
        "#21=IFCSHAPEREPRESENTATION(#990003,'Body','MappedRepresentation',(#20));",
        "#22=IFCPRODUCTDEFINITIONSHAPE($,$,(#21));",
        "#23=IFCGEOGRAPHICELEMENT('mapped',$,$,$,$,$,#22,$,.TERRAIN.);",
    });
    var file = try parser.parseBytes(a, src, "far-terrain.ifc");
    defer file.deinit();
    for ([_]struct { u64, [3]f64 }{
        .{ 14, .{ 42412.963, 36819.602, 78.003 } },
        .{ 23, .{ 100 - 36819.602, 42412.963, 78.003 } },
    }) |case| {
        var context = try PreparationContext.init(a, &file);
        defer context.deinit();
        var measurements = absolute.Groups{ .allocator = a };
        defer measurements.values.deinit(a);
        const groups = (try walkElementGroupedImpl(&context, &file, a, a, file.byId(case[0]).?, .{}, false, false, null, null, &measurements)).?;
        defer {
            for (groups) |*group| group.mesh.deinit();
            a.free(groups);
        }
        try std.testing.expectEqual(1, groups.len);
        const group = groups[0];
        try std.testing.expect(!group.map_transform_baked);
        const world = mapping_mod.Mat4.mul(group.placement_transform, group.map_transform);
        const p = world.transformPoint(.{ group.mesh.verts[0], group.mesh.verts[1], group.mesh.verts[2] });
        try std.testing.expect(vec.distance(p, case[1]) < 1e-6);
        for (group.mesh.verts) |x| try std.testing.expect(@abs(x) < 1);
    }
}

test "an opening is cut in the frame of a host that is built about an anchor" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const Model = @import("boolean_model.zig").Model;
    // A wall 42 km from its origin, where a binary32 step is 4 mm.
    const lo = vec.Vec3{ 42412.9631, 36819.6023, 78.0034 };
    const hi = vec.add(lo, .{ 4, 0.2, 3 });
    for ([_]bool{ false, true }) |mapped| {
        errdefer std.debug.print("mapped {}\n", .{mapped});
        var m = try Model.init(arena.allocator());
        try m.declare(1e-6);
        var item = try m.brep(lo, hi);
        // The map turns x to y.
        const turn = mapping_mod.Mat4{ .m = if (mapped) .{ 0, -1, 0, 100, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } else mapping_mod.Mat4.identity().m };
        if (mapped) {
            const shape = try m.add("IFCSHAPEREPRESENTATION(#{d},'Body','Brep',(#{d}))", .{ m.context.?, item });
            const map = try m.add("IFCREPRESENTATIONMAP(#3,#{d})", .{shape});
            const operator = try m.add("IFCCARTESIANTRANSFORMATIONOPERATOR3D(#{d},#{d},#{d},1.,$)", .{ try m.direction(.{ 0, 1, 0 }), try m.direction(.{ -1, 0, 0 }), try m.point(.{ 100, 0, 0 }) });
            item = try m.add("IFCMAPPEDITEM(#{d},#{d})", .{ map, operator });
        }
        const p = turn.transformPoint(vec.add(lo, .{ 1, -0.1, 1 }));
        const q = turn.transformPoint(vec.add(lo, .{ 2, 0.3, 2.5 }));
        const wall = try m.wall(item, &.{try m.brep(.{ @min(p[0], q[0]), p[1], p[2] }, .{ @max(p[0], q[0]), q[1], q[2] })});
        var file = try m.parse();
        defer file.deinit();
        var context = try PreparationContext.init(a, &file);
        defer context.deinit();
        var report: diagnostics.Report = .{};
        var measurements = absolute.Groups{ .allocator = a };
        defer measurements.values.deinit(a);
        const groups = (try walkElementGroupedImpl(&context, &file, a, a, file.byId(wall).?, .{ .diagnostics = &report }, false, false, null, null, &measurements)).?;
        defer {
            for (groups) |*group| group.mesh.deinit();
            a.free(groups);
        }
        try std.testing.expectEqual(1, groups.len);
        const mesh = groups[0].mesh;
        const world = mapping_mod.Mat4.mul(groups[0].placement_transform, groups[0].map_transform);
        const from = turn.transformPoint(lo);
        // Every corner is one of the wall or of the hole through it.
        for (0..mesh.nv) |i| {
            const c = vec.sub(world.transformPoint(.{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] }), from);
            const along = if (mapped) .{ c[1], -c[0], c[2] } else c;
            const hole = along[0] > 0.5 and along[0] < 3;
            for (along, if (hole) [3][2]f64{ .{ 1, 2 }, .{ 0, 0.2 }, .{ 1, 2.5 } } else [3][2]f64{ .{ 0, 4 }, .{ 0, 0.2 }, .{ 0, 3 } }) |x, ends| {
                try std.testing.expect(@min(@abs(x - ends[0]), @abs(x - ends[1])) < 1e-6);
            }
        }
        try std.testing.expectApproxEqAbs(4 * 0.2 * 3 - 0.2 * 1.5, meshSignedVolume6(mesh) / 6, 1e-6);
    }
}

test "slabs thinner than the binary32 grid at their distance are built about an anchor" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const Writer = @import("../testing/brep_writer.zig").Writer;
    // A context need not declare its precision.
    for ([_][]const u8{ "1.E-5", "$" }) |precision| {
        var w = Writer{ .a = arena.allocator() };
        const products = try w.farSlabs(precision);
        var file = try w.parse();
        defer file.deinit();
        var context = try PreparationContext.init(a, &file);
        defer context.deinit();
        for ([_]?diagnostics.Mode{ null, .strict, .best_effort }) |mode| for (products, 0..) |product, i| {
            errdefer std.debug.print("slab {d} {any} {s}\n", .{ i, mode, precision });
            var report = diagnostics.Report{ .mode = mode orelse .strict };
            var measurements = absolute.Groups{ .allocator = a };
            defer measurements.values.deinit(a);
            const groups = (try walkElementGroupedImpl(&context, &file, a, a, file.byId(product).?, .{ .diagnostics = if (mode == null) null else &report }, false, false, null, null, &measurements)).?;
            defer {
                for (groups) |*group| group.mesh.deinit();
                a.free(groups);
            }
            try std.testing.expectEqual(1, groups.len);
            if (mode != null) try std.testing.expectEqual(1, report.counts.products[@backingInt(diagnostics.Outcome.complete)]);
            const group = groups[0];
            try std.testing.expectApproxEqRel(@as(f64, 0.001), signedVolume(group.mesh), 1e-4);
            const world = mapping_mod.Mat4.mul(group.placement_transform, group.map_transform);
            var lo: [3]f64 = @splat(std.math.inf(f64));
            for (0..group.mesh.nv) |k| for (&lo, world.transformPoint(.{ group.mesh.verts[3 * k], group.mesh.verts[3 * k + 1], group.mesh.verts[3 * k + 2] })) |*x, y| {
                x.* = @min(x.*, y);
            };
            const o = Writer.far_corner;
            const corner = if (i % 2 == 0) o else [3]f64{ -o[1] - 0.5, o[0], o[2] };
            try std.testing.expect(vec.distance(lo, corner) < 1e-6);
        };
    }
}

test "a face set that collapses to one binary32 point is built about an anchor" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        test_model_context,
        "#10=IFCCARTESIANPOINTLIST3D(((42412.963,36819.602,42412.963),(42412.964,36819.602,42412.963),(42412.963,36819.603,42412.963),(42412.963,36819.602,42412.964)));",
        "#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((1,3,2),(1,2,4),(2,3,4),(1,4,3)),$);",
        "#12=IFCSHAPEREPRESENTATION(#990003,'Body','Tessellation',(#11));",
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));",
        "#14=IFCBUILDINGELEMENTPROXY('bead',$,$,$,$,$,#13,$,$);",
    });
    var file = try parser.parseBytes(a, src, "bead.ifc");
    defer file.deinit();
    var context = try PreparationContext.init(a, &file);
    defer context.deinit();
    var measurements = absolute.Groups{ .allocator = a };
    defer measurements.values.deinit(a);
    var report = diagnostics.Report{ .mode = .strict };
    const groups = (try walkElementGroupedImpl(&context, &file, a, a, file.byId(14).?, .{ .diagnostics = &report }, false, false, null, null, &measurements)).?;
    defer {
        for (groups) |*group| group.mesh.deinit();
        a.free(groups);
    }
    try std.testing.expectApproxEqRel(@as(f64, 1e-9 / 6.0), signedVolume(groups[0].mesh), 1e-3);
}

test "swept areas are complete, open shells and every repaired brep stay partial" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const shapes = @import("advanced_brep_test.zig");
    const Writer = @import("../testing/brep_writer.zig").Writer;
    // Half a unit disc. One corner is stored on its cylinder, or 0.5 mm or
    // 20 mm off it, or the whole cylinder is 0.4 mm too large for its edges.
    // An occurrence may enlarge the defect with the solid.
    for ([_][2]f64{ .{ 1, 1 }, .{ 0.9995, 1 }, .{ 0.98, 1 }, .{ 1, 1.0004 } }) |case| for ([_]f64{ 1, 100 }) |scale| {
        const radius, const wall = case;
        errdefer std.debug.print("radius {d} wall {d} scale {d}\n", .{ radius, wall, scale });
        var w = Writer{ .a = arena.allocator() };
        var item = try shapes.halfDisc(&w, radius, 0, wall);
        if (scale != 1) {
            const origin = try w.point(@splat(0));
            const map = try w.put("IFCREPRESENTATIONMAP(#{d},#{d})", .{ try w.put("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{origin}), try w.put("IFCSHAPEREPRESENTATION($,'Body',$,(#{d}))", .{item}) });
            item = try w.put("IFCMAPPEDITEM(#{d},#{d})", .{ map, try w.put("IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#{d},{e},$)", .{ origin, scale }) });
        }
        try expectProductOutcome(&w, item, radius == 1 and wall == 1, std.math.pi / 2.0 * scale * scale * scale);
    };
    var w = Writer{ .a = arena.allocator() };
    const corners = [3][3]f64{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    var edges: [3]i64 = undefined;
    var ids: [3]u64 = undefined;
    for (corners, &ids) |p, *id| id.* = try w.vertex(p);
    for (&edges, 0..) |*edge, i| edge.* = try w.straight(ids[i], ids[(i + 1) % 3], corners[i], corners[(i + 1) % 3]);
    const sheet = try w.face(try w.plane(.{ 0, 0, 1 }, .{ 1, 0, 0 }, @splat(0)), true, &.{&edges});
    try expectProductOutcome(&w, try w.brep(&.{sheet}), false, 0);

    w = Writer{ .a = arena.allocator() };
    const profile = try w.put("IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.)", .{});
    const rail = try w.polyline(&.{ .{ 0, 0, 0 }, .{ 5, 0, 0 }, .{ 5, 5, 0 } });
    const up = try w.put("IFCDIRECTION((0.,0.,1.))", .{});
    try expectProductOutcome(&w, try w.put("IFCFIXEDREFERENCESWEPTAREASOLID(#{d},$,#{d},$,$,#{d})", .{ profile, rail, up }), true, 20);
}

fn expectProductOutcome(w: *@import("../testing/brep_writer.zig").Writer, item: u64, complete: bool, volume: f64) !void {
    const a = std.testing.allocator;
    const shape = try w.put("IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}))", .{try w.put("IFCSHAPEREPRESENTATION($,'Body',$,(#{d}))", .{item})});
    const product = try w.put("IFCBUILDINGELEMENTPROXY('p',$,$,$,$,$,#{d},$,$)", .{shape});
    var file = try w.parse();
    defer file.deinit();
    var report = diagnostics.Report{ .mode = .best_effort };
    var grouped = try GroupedTestGeometry.init(a, &file, file.byId(product).?, .{ .diagnostics = &report });
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try mesh.validateForExport();
    try std.testing.expectApproxEqAbs(volume, signedVolume(mesh), 0.02 * @max(1, volume));
    try std.testing.expectEqual(1, report.counts.products[@backingInt(if (complete) diagnostics.Outcome.complete else .partial)]);
    var strict = diagnostics.Report{ .mode = .strict };
    if (GroupedTestGeometry.init(a, &file, file.byId(product).?, .{ .diagnostics = &strict })) |value| {
        var kept = value;
        kept.deinit();
        try std.testing.expect(complete);
    } else |err| {
        try std.testing.expectEqual(error.IncompleteGeometry, err);
        try std.testing.expect(!complete);
    }
}

test "invalid inherited opening placement keeps the part and its valid cuts" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((0.,0.,0.));",
        "#3=IFCAXIS2PLACEMENT3D(#2,$,$);",
        "#4=IFCLOCALPLACEMENT($,#3);",
        "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,0.2);",
        "#6=IFCEXTRUDEDAREASOLID(#5,#3,#1,3.);",
        "#7=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#6));",
        "#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#7));",
        "#9=IFCWALL('w',$,$,$,$,#4,$,$,$);",
        "#10=IFCBUILDINGELEMENTPART('part',$,$,$,$,#4,#8,$,$);",
        "#11=IFCRELAGGREGATES('parts',$,$,$,#9,(#10));",
        "#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.2);",
        "#13=IFCEXTRUDEDAREASOLID(#12,#3,#1,2.);",
        "#14=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#13));",
        "#15=IFCPRODUCTDEFINITIONSHAPE($,$,(#14));",
        "#16=IFCAXIS2PLACEMENT3D(#2,#1,#1);",
        "#17=IFCLOCALPLACEMENT(#4,#16);",
        "#18=IFCOPENINGELEMENT('bad',$,$,$,$,#17,#15,$,$);",
        "#19=IFCRELVOIDSELEMENT('r1',$,$,$,#9,#18);",
        "#20=IFCCARTESIANPOINT((1.5,0.,0.5));",
        "#21=IFCAXIS2PLACEMENT3D(#20,$,$);",
        "#22=IFCLOCALPLACEMENT(#4,#21);",
        "#23=IFCOPENINGELEMENT('good',$,$,$,$,#22,#15,$,$);",
        "#24=IFCRELVOIDSELEMENT('r2',$,$,$,#9,#23);",
    });
    var file = try parser.parseBytes(a, src, "inherited-placement.ifc");
    defer file.deinit();
    const part = file.byId(10).?;
    var records: [4]diagnostics.Record = undefined;
    var report = diagnostics.Report{ .records = &records };
    var partial = try GroupedTestGeometry.init(a, &file, part, .{ .diagnostics = &report });
    defer partial.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 2), signedVolume(try partial.onlyMesh()), 1e-4);
    try std.testing.expectEqual(1, report.counts.products[@backingInt(diagnostics.Outcome.partial)]);
    for (report.details()) |record| {
        if (record.reason == .opening_fallback and record.detail == .invalid_placement and record.sub_id == 18) break;
    } else return error.TestUnexpectedResult;
    var strict = diagnostics.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, GroupedTestGeometry.init(a, &file, part, .{ .diagnostics = &strict }));
}

test "an opening with hundreds of concave corners cuts beside a plain one" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((0.,0.,0.));",
        "#3=IFCAXIS2PLACEMENT3D(#2,$,$);",
        "#4=IFCLOCALPLACEMENT($,#3);",
        "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,800.,20.);",
        "#6=IFCEXTRUDEDAREASOLID(#5,#3,#1,30.);",
        "#7=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#6));",
        "#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#7));",
        "#9=IFCWALL('w',$,$,$,$,#4,#8,$,$);",
        "#10=IFCCARTESIANPOINT((-200.,0.,5.));",
        "#11=IFCAXIS2PLACEMENT3D(#10,$,$);",
        "#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,100.,20.);",
        "#13=IFCEXTRUDEDAREASOLID(#12,#11,#1,20.);",
        "#14=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#13));",
        "#15=IFCPRODUCTDEFINITIONSHAPE($,$,(#14));",
        "#16=IFCOPENINGELEMENT('cut',$,$,$,$,#4,#15,$,$);",
        "#17=IFCRELVOIDSELEMENT('r',$,$,$,#9,#16);",
        "#20=IFCCARTESIANPOINTLIST2D((" ++ comptime zigzag: {
            @setEvalBranchQuota(100_000);
            var points: []const u8 = "(0.,-1.)";
            for (0..300) |i| points = points ++ std.fmt.comptimePrint(",({d}.,{d}.)", .{ i, 1 + i % 2 });
            break :zigzag points;
        } ++ ",(299.,-1.),(0.,-1.)));",
        "#21=IFCINDEXEDPOLYCURVE(#20,$,.F.);",
        "#22=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#21);",
        "#23=IFCEXTRUDEDAREASOLID(#22,#3,#1,30.);",
        "#24=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#23));",
        "#25=IFCPRODUCTDEFINITIONSHAPE($,$,(#24));",
        "#26=IFCOPENINGELEMENT('limit',$,$,$,$,#4,#25,$,$);",
        "#27=IFCRELVOIDSELEMENT('r2',$,$,$,#9,#26);",
    });
    var file = try parser.parseBytes(a, src, "large-opening.ifc");
    defer file.deinit();
    var strict = diagnostics.Report{ .mode = .strict };
    var cut = try GroupedTestGeometry.init(a, &file, file.byId(9).?, .{ .diagnostics = &strict });
    defer cut.deinit();
    const mesh = try cut.onlyMesh();
    try std.testing.expectApproxEqAbs(@as(f64, 480000 - 40000 - 299 * 2.5 * 30), signedVolume(mesh), 0.1);
    try std.testing.expect(mesh.nt < 1300);
    try std.testing.expectEqual(1, strict.counts.products[@backingInt(diagnostics.Outcome.complete)]);
}

test "IfcRelVoidsElement subtracts an opening from its host wall" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCDIRECTION((1.,0.,0.));",
        "#3=IFCCARTESIANPOINT((0.,0.,0.));",
        "#4=IFCAXIS2PLACEMENT3D(#3,#1,#2);",
        "#5=IFCLOCALPLACEMENT($,#4);",
        "#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.0,0.2);",
        "#11=IFCEXTRUDEDAREASOLID(#10,#4,#1,3.0);",
        "#12=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#11));",
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));",
        "#20=IFCWALL('GW',$,'Wall',$,$,#5,#13,$);",
        "#30=IFCCARTESIANPOINT((1.5,0.,0.5));",
        "#31=IFCAXIS2PLACEMENT3D(#30,#1,#2);",
        "#32=IFCLOCALPLACEMENT(#5,#31);",
        "#40=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.0,0.2);",
        "#41=IFCEXTRUDEDAREASOLID(#40,$,#1,2.0);",
        "#42=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#41));",
        "#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));",
        "#50=IFCOPENINGELEMENT('GO',$,'Opening',$,$,#32,#43,$,$);",
        "#60=IFCRELVOIDSELEMENT('GV',$,$,$,#20,#50);",
        "#61=IFCBUILDINGELEMENTPART('GP',$,$,$,$,#5,#13,$,$);",
        "#62=IFCRELAGGREGATES('GA',$,$,$,#20,(#61,#69,#88));",
        "#63=IFCCARTESIANPOINT((4.,0.,0.));",
        "#64=IFCAXIS2PLACEMENT3D(#63,#1,#2);",
        "#65=IFCEXTRUDEDAREASOLID(#10,#64,#1,3.0);",
        "#66=IFCBOOLEANRESULT(.UNION.,#11,#65);",
        "#67=IFCSHAPEREPRESENTATION($,'Body','CSG',(#66));",
        "#68=IFCPRODUCTDEFINITIONSHAPE($,$,(#67));",
        "#69=IFCBUILDINGELEMENTPART('GP2',$,$,$,$,#5,#68,$,$);",
        // The opening misses a sibling with an existing inner profile loop.
        "#71=IFCCARTESIANPOINT((10.,0.,0.));",
        "#72=IFCAXIS2PLACEMENT3D(#71,#1,#2);",
        "#73=IFCLOCALPLACEMENT(#5,#72);",
        "#74=IFCCARTESIANPOINT((0.,0.));",
        "#75=IFCCARTESIANPOINT((2.,0.));",
        "#76=IFCCARTESIANPOINT((2.,2.));",
        "#77=IFCCARTESIANPOINT((0.,2.));",
        "#78=IFCCARTESIANPOINT((0.5,0.5));",
        "#79=IFCCARTESIANPOINT((1.,0.5));",
        "#80=IFCCARTESIANPOINT((1.,1.));",
        "#81=IFCCARTESIANPOINT((0.5,1.));",
        "#82=IFCPOLYLINE((#74,#75,#76,#77,#74));",
        "#83=IFCPOLYLINE((#78,#81,#80,#79,#78));",
        "#84=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#82,(#83));",
        "#85=IFCEXTRUDEDAREASOLID(#84,#4,#1,3.);",
        "#86=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#85));",
        "#87=IFCPRODUCTDEFINITIONSHAPE($,$,(#86));",
        "#88=IFCBUILDINGELEMENTPART('other',$,$,$,$,#73,#87,$,$);",
        "#89=IFCBUILDINGELEMENTPART('direct',$,$,$,$,#73,#87,$,$);",
        "#90=IFCOPENINGELEMENT('distant',$,$,$,$,#32,#43,$,$);",
        "#91=IFCRELVOIDSELEMENT('direct_void',$,$,$,#89,#90);",
    });
    var file = try parser.parseBytes(a, src, "wall_with_opening.ifc");
    defer file.deinit();

    const wall = file.byId(20).?;
    const opening = file.byId(50).?;

    const building_opts = ConvertGeomOptions.defaultOptions();

    var plain_opts = building_opts;
    plain_opts.subtract_openings = false;
    var plain = try GroupedTestGeometry.init(a, &file, wall, plain_opts);
    defer plain.deinit();
    const mesh_plain = try plain.onlyMesh();
    var cut = try GroupedTestGeometry.init(a, &file, wall, building_opts);
    defer cut.deinit();
    const mesh_cut = try cut.onlyMesh();
    try std.testing.expectEqual(@as(u64, 11), cut.groups[0].item_id);

    // Bounded opening uses mesh CSG; volume 2.4 - 0.4 = 2.0.
    try std.testing.expect(mesh_cut.nt > 0);
    try std.testing.expect(mesh_cut.nt != mesh_plain.nt);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), signedVolume(mesh_cut), 1e-4);
    // The same geometry on an aggregate part inherits its wall's opening.
    var part = try GroupedTestGeometry.init(a, &file, file.byId(61).?, building_opts);
    defer part.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), signedVolume(try part.onlyMesh()), 1e-4);
    // The opening is applied to the completed union, not to a single operand.
    var joined = try GroupedTestGeometry.init(a, &file, file.byId(69).?, building_opts);
    defer joined.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 4.4), signedVolume(try joined.onlyMesh()), 1e-4);
    var report = diagnostics.Report{ .mode = .strict };
    var sibling = try GroupedTestGeometry.init(a, &file, file.byId(88).?, .{ .diagnostics = &report });
    defer sibling.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 11.25), signedVolume(try sibling.onlyMesh()), 1e-4);
    try std.testing.expectEqual(1, report.counts.products[@backingInt(diagnostics.Outcome.complete)]);
    // The same disjoint geometry linked directly still indicates a model error.
    var records: [4]diagnostics.Record = undefined;
    var direct_report = diagnostics.Report{ .records = &records };
    var direct = try GroupedTestGeometry.init(a, &file, file.byId(89).?, .{ .diagnostics = &direct_report });
    defer direct.deinit();
    try std.testing.expectEqual(1, direct_report.details().len);
    try std.testing.expectEqual(diagnostics.Detail.opening_no_intersection, direct_report.details()[0].detail);
    try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(a, checkGroupedAllocations, .{ &file, @as(u64, 20), true, building_opts, cut.groups });

    // Opening excluded under building-only scope.
    try std.testing.expect(!scope_mod.shouldExportProduct(&file, opening.type_name, opening, building_opts));

    var void_opts = ConvertGeomOptions.defaultOptions();
    void_opts.scopes = .{ .void = true };
    try std.testing.expect(scope_mod.shouldExportProduct(&file, opening.type_name, opening, void_opts));
    var void_geometry = try GroupedTestGeometry.init(a, &file, opening, void_opts);
    defer void_geometry.deinit();
    const mesh_void = try void_geometry.onlyMesh();
    try std.testing.expectEqual(@as(u64, 41), void_geometry.groups[0].item_id);
    try std.testing.expect(mesh_void.nt > 0);
}

const test_model_context =
    "#990001=IFCCARTESIANPOINT((0.,0.,0.));#990002=IFCAXIS2PLACEMENT3D(#990001,$,$);" ++
    "#990003=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#990002,$);" ++
    "#990004=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#990005=IFCUNITASSIGNMENT((#990004));" ++
    "#990006=IFCPROJECT('test-project',$,$,$,$,$,$,(#990003),#990005);";

test "advanced planar retry respects occurrence precision and keeps the authored vertex" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        test_model_context,
        @embedFile("../testing/advanced_tetrahedron.ifc.txt"),
        "#7100=IFCSHAPEREPRESENTATION(#990003,'Body','AdvancedBrep',(#7099));",
        "#7101=IFCPRODUCTDEFINITIONSHAPE($,$,(#7100));",
        "#7102=IFCBUILDINGELEMENTPROXY('frame',$,$,$,$,$,#7101,$,$);",
    });
    // Perturb one topological point without changing the incident supports.
    const text = try std.mem.replaceOwned(u8, a, src, "#7004=IFCCARTESIANPOINT((0.,0.,1.))", "#7004=IFCCARTESIANPOINT((0.000004,0.,1.))");
    defer a.free(text);
    var file = try parser.parseBytes(a, text, "planar-precision.ifc");
    defer file.deinit();
    const product = file.byId(7102).?;
    var report = diagnostics.Report{ .mode = .best_effort };
    var grouped = try GroupedTestGeometry.init(a, &file, product, .{ .diagnostics = &report });
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try mesh.validateForExport();
    try std.testing.expectEqual(4, mesh.nt);
    try std.testing.expect(std.mem.indexOfScalar(f32, mesh.verts, 0.000004) != null);
    try std.testing.expect(grouped.groups[0].source_issues.has(.invalid_geometry));
    var strict = diagnostics.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, GroupedTestGeometry.init(a, &file, product, .{ .diagnostics = &strict }));
    var measured: ?absolute.Bound = null;
    try std.testing.expect(try retryPlanarBrep(a, a, &file, file.byId(7099).?, .identity(), 1e-6, &measured) == null);
}

test "recovered advanced wedge remains partial and strict rejects it" {
    const src = step_fixture.document("IFC4", &.{
        test_model_context,
        @embedFile("../testing/advanced_wedge.ifc.txt"),
        "#232=IFCSHAPEREPRESENTATION(#990003,'Body','AdvancedBrep',(#227));",
        "#233=IFCPRODUCTDEFINITIONSHAPE($,$,(#232));",
        "#234=IFCBUILDINGELEMENTPROXY('wedge',$,$,$,$,$,#233,$,$);",
    });
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, src, "partial-wedge.ifc");
    defer file.deinit();
    const product = file.byId(234).?;
    var report = diagnostics.Report{ .mode = .best_effort };
    var grouped = try GroupedTestGeometry.init(a, &file, product, .{ .diagnostics = &report });
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try mesh.validateForExport();
    try std.testing.expect(grouped.groups[0].source_issues.has(.invalid_geometry));
    try std.testing.expectEqual(1, report.counts.partial_items);
    var strict = diagnostics.Report{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, GroupedTestGeometry.init(a, &file, product, .{ .diagnostics = &strict }));
}

test "opening with an auxiliary Box retains both opposed Body sweeps" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCDIRECTION((1.,0.,0.));",
        "#3=IFCDIRECTION((0.,1.,0.));",
        "#4=IFCDIRECTION((0.,0.,-1.));",
        "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,1.);",
        "#6=IFCEXTRUDEDAREASOLID(#5,$,#1,3.);",
        "#7=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#6));",
        "#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#7));",
        "#9=IFCWALL('w',$,$,$,$,$,#8,$,$);",
        "#10=IFCCARTESIANPOINT((0.,0.,1.5));",
        "#11=IFCAXIS2PLACEMENT3D(#10,#3,#2);",
        "#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);",
        "#13=IFCEXTRUDEDAREASOLID(#12,#11,#1,0.6);",
        "#14=IFCEXTRUDEDAREASOLID(#12,#11,#4,0.6);",
        "#15=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#13,#14));",
        "#16=IFCCARTESIANPOINT((-0.5,-0.6,1.));",
        "#17=IFCBOUNDINGBOX(#16,1.,1.2,1.);",
        "#18=IFCSHAPEREPRESENTATION($,'Box','BoundingBox',(#17));",
        "#19=IFCPRODUCTDEFINITIONSHAPE($,$,(#18,#15));",
        "#20=IFCOPENINGELEMENT('o',$,$,$,$,$,#19,$,$);",
        "#21=IFCRELVOIDSELEMENT('r',$,$,$,#9,#20);",
    });
    var file = try parser.parseBytes(a, src, "opposed-sweeps.ifc");
    defer file.deinit();
    var report = diagnostics.Report{ .mode = .strict };
    var grouped = try GroupedTestGeometry.init(a, &file, file.byId(9).?, .{ .diagnostics = &report });
    defer grouped.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 11), signedVolume(try grouped.onlyMesh()), 1e-5);
    try std.testing.expectEqual(1, report.counts.products[@backingInt(diagnostics.Outcome.complete)]);
}

test "IfcFacetedBrep opening cuts the wall only with a closed shell" {
    const a = std.testing.allocator;
    inline for (.{ .valid, .broken, .mixed, .disjoint }) |case| {
        const src = step_fixture.document("IFC4", &.{
            "#1=IFCDIRECTION((0.,0.,1.));",
            "#2=IFCCARTESIANPOINT((20.,10.,0.));",
            "#3=IFCAXIS2PLACEMENT3D(#2,$,$);",
            "#4=IFCLOCALPLACEMENT($,#3);",
            "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,1.);",
            "#6=IFCEXTRUDEDAREASOLID(#5,$,#1,3.);",
            "#7=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#6));",
            "#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#7));",
            "#9=IFCWALL('w',$,$,$,$,#4,#8,$,$);",
            "#10=IFCCARTESIANPOINT((0.,0.,0.));",
            "#11=IFCCARTESIANPOINT((1.,0.,0.));",
            "#12=IFCCARTESIANPOINT((0.,1.,0.));",
            "#13=IFCCARTESIANPOINT((0.,0.,1.));",
            "#20=IFCPOLYLOOP((#10,#12,#11));",
            "#21=IFCPOLYLOOP((#10,#11,#13));",
            "#22=IFCPOLYLOOP((#10,#13,#12));",
            "#23=IFCPOLYLOOP((#11,#12,#13));",
            "#30=IFCFACEOUTERBOUND(#20,.T.);",
            "#31=IFCFACEOUTERBOUND(#21,.T.);",
            "#32=IFCFACEOUTERBOUND(#22,.T.);",
            "#33=IFCFACEOUTERBOUND(#23,.T.);",
            "#40=IFCFACE((#30));",
            "#41=IFCFACE((#31));",
            "#42=IFCFACE((#32));",
            "#43=IFCFACE((#33));",
            if (case == .broken) "#50=IFCCLOSEDSHELL((#40,#41,#42));" else "#50=IFCCLOSEDSHELL((#40,#41,#42,#43));",
            "#51=IFCFACETEDBREP(#50);",
            "#52=IFCSHAPEREPRESENTATION($,'Body','Brep',(#51));",
            "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));",
            if (case == .disjoint) "#54=IFCCARTESIANPOINT((5.,0.,1.));" else "#54=IFCCARTESIANPOINT((0.,0.,1.));",
            "#55=IFCAXIS2PLACEMENT3D(#54,$,$);",
            "#56=IFCLOCALPLACEMENT(#4,#55);",
            "#57=IFCOPENINGELEMENT('o',$,$,$,$,#56,#53,$,$);",
            "#58=IFCRELVOIDSELEMENT('r',$,$,$,#9,#57);",
            "#60=IFCOPENSHELL((#40,#41,#42,#43));",
            "#61=IFCFACETEDBREP(#60);",
            "#62=IFCSHAPEREPRESENTATION($,'Body','Brep',(#61));",
            "#63=IFCPRODUCTDEFINITIONSHAPE($,$,(#62));",
            "#67=IFCOPENINGELEMENT('bad',$,$,$,$,#56,#63,$,$);",
            if (case == .mixed) "#68=IFCRELVOIDSELEMENT('badrel',$,$,$,#9,#67);" else "",
            "#70=IFCCARTESIANPOINT((5.,0.,0.));",
            "#71=IFCAXIS2PLACEMENT3D(#70,$,$);",
            "#72=IFCLOCALPLACEMENT(#4,#71);",
            "#73=IFCBUILDINGELEMENTPART('near',$,$,$,$,#4,#8,$,$);",
            "#74=IFCBUILDINGELEMENTPART('far',$,$,$,$,#72,#8,$,$);",
            if (case == .broken) "#75=IFCRELAGGREGATES('parts',$,$,$,#9,(#73,#74));" else "",
        });
        var file = try parser.parseBytes(a, src, "faceted-opening.ifc");
        defer file.deinit();
        var records: [4]diagnostics.Record = undefined;
        var report: diagnostics.Report = .{ .records = &records };
        var grouped = try GroupedTestGeometry.init(a, &file, file.byId(9).?, .{ .diagnostics = &report });
        defer grouped.deinit();
        // The wall contains the lower half in Y, or 7/8 of the tetrahedron.
        try std.testing.expectApproxEqAbs(@as(f64, if (case == .valid or case == .mixed) 12.0 - 7.0 / 48.0 else 12.0), signedVolume(try grouped.onlyMesh()), 1e-5);
        try std.testing.expectEqual(@as(u64, 1), report.counts.products[@backingInt(if (case == .valid) diagnostics.Outcome.complete else diagnostics.Outcome.partial)]);
        if (case == .mixed) try std.testing.expectEqual(61, report.details()[0].sub_id);
        if (case == .disjoint) try std.testing.expectEqual(diagnostics.Detail.opening_no_intersection, report.details()[0].detail);
        if (case == .broken) {
            var near_report: diagnostics.Report = .{};
            var near = try GroupedTestGeometry.init(a, &file, file.byId(73).?, .{ .diagnostics = &near_report });
            defer near.deinit();
            try std.testing.expectEqual(1, near_report.counts.products[@backingInt(diagnostics.Outcome.partial)]);
            var far_report = diagnostics.Report{ .mode = .strict };
            var far = try GroupedTestGeometry.init(a, &file, file.byId(74).?, .{ .diagnostics = &far_report });
            defer far.deinit();
            try std.testing.expectEqual(1, far_report.counts.products[@backingInt(diagnostics.Outcome.complete)]);
            try std.testing.expectApproxEqAbs(@as(f64, 12), signedVolume(try far.onlyMesh()), 1e-5);
        }
    }
}

test "IfcAdvancedBrep opening uses the opening placement and requires a closed shell" {
    const a = std.testing.allocator;
    inline for (.{ true, false }) |closed| {
        const src = step_fixture.document("IFC4", &.{
            @embedFile("../testing/advanced_tetrahedron.ifc.txt"),
            "#1=IFCDIRECTION((0.,0.,1.));",
            "#2=IFCCARTESIANPOINT((20.,10.,0.));",
            "#3=IFCAXIS2PLACEMENT3D(#2,$,$);",
            "#4=IFCLOCALPLACEMENT($,#3);",
            "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,1.);",
            "#6=IFCEXTRUDEDAREASOLID(#5,$,#1,3.);",
            "#7=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#6));",
            "#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#7));",
            "#9=IFCWALL('w',$,$,$,$,#4,#8,$,$);",
            "#10=IFCCLOSEDSHELL((#7094,#7095,#7096));",
            "#11=IFCADVANCEDBREP(#10);",
            if (closed) "#12=IFCSHAPEREPRESENTATION($,'Body','AdvancedBrep',(#7099));" else "#12=IFCSHAPEREPRESENTATION($,'Body','AdvancedBrep',(#11));",
            "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));",
            "#14=IFCCARTESIANPOINT((0.,0.,1.));",
            "#15=IFCAXIS2PLACEMENT3D(#14,$,$);",
            "#16=IFCLOCALPLACEMENT(#4,#15);",
            "#17=IFCOPENINGELEMENT('o',$,$,$,$,#16,#13,$,$);",
            "#18=IFCRELVOIDSELEMENT('r',$,$,$,#9,#17);",
        });
        var file = try parser.parseBytes(a, src, "advanced-opening.ifc");
        defer file.deinit();
        var report: diagnostics.Report = .{};
        var grouped = try GroupedTestGeometry.init(a, &file, file.byId(9).?, .{ .diagnostics = &report });
        defer grouped.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, if (closed) 12.0 - 7.0 / 48.0 else 12.0), signedVolume(try grouped.onlyMesh()), 1e-5);
        try std.testing.expectEqual(1, report.counts.products[@backingInt(if (closed) diagnostics.Outcome.complete else diagnostics.Outcome.partial)]);
    }
}

test "IfcFacetedBrep box resolves via direct passthrough" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        test_model_context,
        "#10=IFCCARTESIANPOINT((0.,0.,0.));",
        "#11=IFCCARTESIANPOINT((1.,0.,0.));",
        "#12=IFCCARTESIANPOINT((1.,1.,0.));",
        "#13=IFCCARTESIANPOINT((0.,1.,0.));",
        "#14=IFCCARTESIANPOINT((0.,0.,1.));",
        "#15=IFCCARTESIANPOINT((1.,0.,1.));",
        "#16=IFCCARTESIANPOINT((1.,1.,1.));",
        "#17=IFCCARTESIANPOINT((0.,1.,1.));",
        "#20=IFCPOLYLOOP((#10,#13,#12,#11));",
        "#21=IFCPOLYLOOP((#14,#15,#16,#17));",
        "#22=IFCPOLYLOOP((#10,#11,#15,#14));",
        "#23=IFCPOLYLOOP((#13,#17,#16,#12));",
        "#24=IFCPOLYLOOP((#10,#14,#17,#13));",
        "#25=IFCPOLYLOOP((#11,#12,#16,#15));",
        "#30=IFCFACEOUTERBOUND(#20,.T.);",
        "#31=IFCFACEOUTERBOUND(#21,.T.);",
        "#32=IFCFACEOUTERBOUND(#22,.T.);",
        "#33=IFCFACEOUTERBOUND(#23,.T.);",
        "#34=IFCFACEOUTERBOUND(#24,.T.);",
        "#35=IFCFACEOUTERBOUND(#25,.T.);",
        "#40=IFCFACE((#30));",
        "#41=IFCFACE((#31));",
        "#42=IFCFACE((#32));",
        "#43=IFCFACE((#33));",
        "#44=IFCFACE((#34));",
        "#45=IFCFACE((#35));",
        "#100=IFCCLOSEDSHELL((#40,#41,#42,#43,#44,#45));",
        "#101=IFCFACETEDBREP(#100);",
        "#110=IFCSHAPEREPRESENTATION(#990003,'Body','Brep',(#101));",
        "#111=IFCPRODUCTDEFINITIONSHAPE($,$,(#110));",
        "#120=IFCFURNISHINGELEMENT('G',$,'Table',$,$,$,#111,$);",
    });
    var file = try parser.parseBytes(a, src, "brep.ifc");
    defer file.deinit();
    const furn = file.byId(120).?;

    var grouped = try GroupedTestGeometry.init(a, &file, furn, .{});
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try std.testing.expectEqual(@as(u64, 101), grouped.groups[0].item_id);

    // 6 quads -> 12 tris; welded corners -> 8 vertices.
    try std.testing.expectEqual(@as(u32, 12), mesh.nt);
    try std.testing.expectEqual(@as(u32, 8), mesh.nv);

    // Unit cube bbox [0,1]^3 (identity placement).
    var minp = [3]f32{ std.math.floatMax(f32), std.math.floatMax(f32), std.math.floatMax(f32) };
    var maxp = [3]f32{ -std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
    var i: u32 = 0;
    while (i < mesh.nv) : (i += 1) {
        var c: usize = 0;
        while (c < 3) : (c += 1) {
            const v = mesh.verts[3 * i + c];
            if (v < minp[c]) minp[c] = v;
            if (v > maxp[c]) maxp[c] = v;
        }
    }
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), minp[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), maxp[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), maxp[2], 1e-4);
}

test "clipping a near-collinear extrusion succeeds whatever precision its context declares" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC2X3", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINT((0.,0.));",
        "#2=IFCCARTESIANPOINT((4.,0.));",
        "#3=IFCCARTESIANPOINT((4.,1.));",
        "#4=IFCCARTESIANPOINT((2.,1.00000001));",
        "#5=IFCCARTESIANPOINT((0.,1.));",
        "#6=IFCPOLYLINE((#1,#2,#3,#4,#5,#1));",
        "#7=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#6);",
        "#8=IFCDIRECTION((0.,0.,1.));",
        "#9=IFCEXTRUDEDAREASOLID(#7,#990002,#8,3.);",
        "#10=IFCCARTESIANPOINT((0.,0.,1.));",
        "#11=IFCAXIS2PLACEMENT3D(#10,$,$);",
        "#12=IFCPLANE(#11);",
        "#13=IFCHALFSPACESOLID(#12,.T.);",
        "#14=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#9,#13);",
        "#15=IFCPLANE(#990002);",
        "#16=IFCHALFSPACESOLID(#15,.T.);",
        "#17=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#14,#16);",
        "#20=IFCSHAPEREPRESENTATION(#990003,'Body','Clipping',(#17));",
        "#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));",
        "#22=IFCWALL('loose',$,$,$,$,$,#21,$);",
        "#30=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-10,#990002,$);",
        "#31=IFCSHAPEREPRESENTATION(#30,'Body','Clipping',(#17));",
        "#32=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));",
        "#33=IFCWALL('tight',$,$,$,$,$,#32,$);",
    });
    var file = try parser.parseBytes(a, src, "clipped.ifc");
    defer file.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const openings: void_graph_mod.OpeningsIndex = .empty;
    const identity = mapping_mod.Mat4.identity();
    for ([_]u64{ 22, 33 }) |wall| {
        var mesh = (try mapBodyItemMeshUncached(a, &openings, &file, scratch.allocator(), file.byId(17).?, identity, file.byId(wall), true, identity, null, null, null, null, null)).?;
        defer mesh.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, 8), signedVolume(mesh), 1e-5);
        // The finest precision of the file keeps the corner that is hardly one.
        try std.testing.expectEqual(16, mesh.nt);
    }
}

test "IfcBooleanClippingResult subtracts an extruded operand" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC2X3", &.{
        "#11=IFCDIRECTION((0.,0.,1.));",
        "#8=IFCCARTESIANPOINT((0.,0.,-1.));",
        "#9=IFCAXIS2PLACEMENT3D(#8,$,$);",
        "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.0,2.0);",
        "#21=IFCEXTRUDEDAREASOLID(#20,#9,#11,2.0);",
        "#12=IFCCARTESIANPOINT((0.5,0.5,0.));",
        "#13=IFCAXIS2PLACEMENT3D(#12,$,$);",
        "#30=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.0,1.0);",
        "#31=IFCEXTRUDEDAREASOLID(#30,#13,#11,1.0);",
        "#50=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#21,#31);",
        "#60=IFCSHAPEREPRESENTATION($,'Body','Clipping',(#50));",
        "#61=IFCPRODUCTDEFINITIONSHAPE($,$,(#60));",
        "#70=IFCWALL('G',$,'W',$,$,$,#61,$);",
    });
    var file = try parser.parseBytes(a, src, "clip.ifc");
    defer file.deinit();
    const wall = file.byId(70).?;

    var grouped = try GroupedTestGeometry.init(a, &file, wall, .{});
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try std.testing.expectEqual(@as(u64, 50), grouped.groups[0].item_id);
    try std.testing.expect(mesh.nt > 0);
    try std.testing.expect(mesh.nv > 0);

    // 2x2x2 block minus 1x1x1 cutter -> volume 7.
    const loop = [_]taxonomy_mod.Point3{
        .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ 1, 1, -1 }, .{ -1, 1, -1 },
    };
    var plain = try pure_mesh_mod.tessellateExtrude(a, a, &loop, .{ 0, 0, 1 }, 2.0);
    defer plain.deinit();
    try std.testing.expect(mesh.nt != plain.nt);
    try std.testing.expectApproxEqAbs(@as(f64, 7.0), signedVolume(mesh), 1e-4);
}

test "grouped analytical FootPrint keeps mesh and mapped siblings with or without diagnostics (#134)" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(2.,0.,0.),(0.,2.,0.)));",
        "#2=IFCTRIANGULATEDFACESET(#1,$,.F.,((1,2,3)),$);",
        "#3=IFCDIRECTION((0.,0.,1.));",
        "#4=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);",
        "#5=IFCEXTRUDEDAREASOLID(#4,$,#3,4.);",
        "#6=IFCEXTRUDEDAREASOLID(#4,$,#3,5.);",
        "#7=IFCSHAPEREPRESENTATION(#990003,'fOoTpRiNt','Tessellation',(#2));",
        "#8=IFCSHAPEREPRESENTATION(#990003,'Body','SweptSolid',(#6));",
        "#9=IFCSHAPEREPRESENTATION(#990003,'Body','Tessellation',(#2));",
        "#10=IFCREPRESENTATIONMAP(#990002,#9);",
        "#11=IFCCARTESIANPOINT((8.,0.,0.));",
        "#12=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#11,1.,$);",
        "#13=IFCMAPPEDITEM(#10,#12);",
        "#14=IFCSHAPEREPRESENTATION(#990003,'FootPrint','MappedRepresentation',(#13));",
        "#15=IFCSHAPEREPRESENTATION(#990003,'FootPrint','SweptSolid',(#5));",
        "#20=IFCPRODUCTDEFINITIONSHAPE($,$,(#7));",
        "#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#8,#7));",
        "#22=IFCPRODUCTDEFINITIONSHAPE($,$,(#8,#15,#14));",
        "#30=IFCSPACE('mesh',$,$,$,$,$,#20,$,$,$,$);",
        "#31=IFCSPACE('both',$,$,$,$,$,#21,$,$,$,$);",
        "#32=IFCSPACE('siblings',$,$,$,$,$,#22,$,$,$,$);",
        "#33=IFCWALL('physical',$,$,$,$,$,#21,$,$);",
    });
    var file = try parser.parseBytes(a, src, "analytical.ifc");
    defer file.deinit();
    const Case = struct { id: u64, analytical: bool = true, items: []const u64 };
    for ([_]Case{
        .{ .id = 30, .items = &.{2} },
        .{ .id = 31, .items = &.{2} },
        .{ .id = 32, .items = &.{ 5, 2 } },
        .{ .id = 33, .items = &.{6} },
        .{ .id = 31, .analytical = false, .items = &.{6} },
    }) |case| {
        for ([_]?diagnostics.Mode{ null, .best_effort, .strict }) |mode| {
            var report: diagnostics.Report = .{ .mode = mode orelse .best_effort };
            var grouped = try GroupedTestGeometry.init(a, &file, file.byId(case.id).?, .{
                .scopes = .{ .building = true, .analytical = case.analytical },
                .diagnostics = if (mode != null) &report else null,
            });
            defer grouped.deinit();
            try std.testing.expectEqual(0, report.observed_count);
            try std.testing.expectEqual(case.items.len, grouped.groups.len);
            for (case.items, grouped.groups) |id, group| try std.testing.expectEqual(id, group.item_id);
            if (case.id == 32) {
                const mesh = grouped.groups[1].mesh;
                try std.testing.expectEqual(1, mesh.nt);
                for (0..mesh.nv) |i| try std.testing.expect(mesh.verts[3 * i] >= 8);
            }
        }
    }
}

test "grouped analytical FootPrint checks only selected mapped transforms (#134)" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(2.,0.,0.),(0.,2.,0.)));",
        "#2=IFCTRIANGULATEDFACESET(#1,$,.F.,((1,2,3)),$);",
        "#3=IFCSHAPEREPRESENTATION(#990003,'Body','Tessellation',(#2));",
        "#4=IFCREPRESENTATIONMAP(#990002,#3);",
        "#5=IFCMAPPEDITEM(#4,#999);",
        "#6=IFCSHAPEREPRESENTATION(#990003,'FootPrint','MappedRepresentation',(#5));",
        "#7=IFCSHAPEREPRESENTATION(#990003,'Body','MappedRepresentation',(#5));",
        "#8=IFCSHAPEREPRESENTATION(#990003,'FootPrint','Tessellation',(#2));",
        "#9=IFCMAPPEDITEM(#999,#999);",
        "#10=IFCPRODUCTDEFINITIONSHAPE($,$,(#3,#6));",
        "#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#7,#8));",
        "#12=IFCSHAPEREPRESENTATION(#990003,'FootPrint','MappedRepresentation',(#9));",
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));",
        "#20=IFCSPACE('bad-footprint',$,$,$,$,$,#10,$,$,$,$);",
        "#21=IFCSPACE('bad-body',$,$,$,$,$,#11,$,$,$,$);",
        "#22=IFCSPACE('missing-map',$,$,$,$,$,#13,$,$,$,$);",
    });
    var file = try parser.parseBytes(a, src, "invalid-map.ifc");
    defer file.deinit();
    for ([_]bool{ false, true }) |strict| {
        var report: diagnostics.Report = .{ .mode = .strict };
        const opts = ConvertGeomOptions{ .scopes = .{ .analytical = true }, .diagnostics = if (strict) &report else null };
        var grouped = try GroupedTestGeometry.init(a, &file, file.byId(21).?, opts);
        defer grouped.deinit();
        try std.testing.expectEqual(1, (try grouped.onlyMesh()).nt);
        try std.testing.expectEqual(0, report.observed_count);
        try std.testing.expectError(error.IncompleteGeometry, GroupedTestGeometry.init(a, &file, file.byId(20).?, opts));
        if (strict) try std.testing.expect(report.observed_count > 0);
        try std.testing.expectError(error.IncompleteGeometry, GroupedTestGeometry.init(a, &file, file.byId(22).?, opts));
    }
}

test "IFC4 IfcTriangulatedFaceSet resolves" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        test_model_context,
        "#10=IFCCARTESIANPOINTLIST3D(((1.,0.,0.),(0.,1.,0.),(-1.,0.,0.),(0.,-1.,0.),(0.,0.,1.),(0.,0.,-1.)));",
        "#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((1,2,5),(2,3,5),(3,4,5),(4,1,5),(2,1,6),(3,2,6),(4,3,6),(1,4,6)),$);",
        "#20=IFCSHAPEREPRESENTATION(#990003,'Body','Tessellation',(#11));",
        "#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));",
        "#30=IFCCOLUMN('G',$,'Col',$,$,$,#21,$);",
    });
    var file = try parser.parseBytes(a, src, "tfs.ifc");
    defer file.deinit();
    const col = file.byId(30).?;

    var grouped = try GroupedTestGeometry.init(a, &file, col, .{});
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try std.testing.expectEqual(@as(u64, 11), grouped.groups[0].item_id);
    // 8 tris; welded octahedron -> 6 vertices.
    try std.testing.expectEqual(@as(u32, 8), mesh.nt);
    try std.testing.expectEqual(@as(u32, 6), mesh.nv);
}

fn translatedSharingFixture(comptime geometry: []const u8, comptime item: []const u8, comptime x1: []const u8, comptime x2: []const u8, comptime x3: []const u8) []const u8 {
    return step_fixture.document("IFC4", &.{
        test_model_context,
        "#901=IFCCARTESIANPOINT((0.,0.,0.));",
        "#902=IFCAXIS2PLACEMENT3D(#901,$,$);",
        geometry,
        "#904=IFCSHAPEREPRESENTATION(#990003,'Body','Model',(" ++ item ++ "));",
        "#905=IFCREPRESENTATIONMAP(#902,#904);",
        "#920=IFCCARTESIANPOINT((" ++ x1 ++ ",0.,0.));",
        "#921=IFCCARTESIANPOINT((" ++ x2 ++ ",0.,0.));",
        "#922=IFCCARTESIANPOINT((" ++ x3 ++ ",0.,0.));",
        "#923=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#920,1.,$);",
        "#924=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#921,1.,$);",
        "#925=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#922,1.,$);",
        "#930=IFCMAPPEDITEM(#905,#923);",
        "#931=IFCMAPPEDITEM(#905,#924);",
        "#932=IFCMAPPEDITEM(#905,#925);",
        "#940=IFCSHAPEREPRESENTATION(#990003,'Body','MappedRepresentation',(#930,#931,#932));",
        "#941=IFCPRODUCTDEFINITIONSHAPE($,$,(#940));",
        "#950=IFCCOLUMN('mapped',$,$,$,$,$,#941,$);",
    });
}

test "translated mapped solids share certified masters and render batches" {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    inline for (.{
        .{ "#10=IFCDIRECTION((0.,0.,1.));\n#11=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);\n#12=IFCEXTRUDEDAREASOLID(#11,$,#10,1.);", "#12" },
        .{ "#10=IFCCARTESIANPOINTLIST3D(((1.,0.,0.),(0.,1.,0.),(-1.,0.,0.),(0.,-1.,0.),(0.,0.,1.),(0.,0.,-1.)));\n" ++
            "#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((1,2,5),(2,3,5),(3,4,5),(4,1,5),(2,1,6),(3,2,6),(4,3,6),(1,4,6)),$);", "#11" },
        .{ "#10=IFCCARTESIANPOINT((1.,0.));\n#11=IFCAXIS2PLACEMENT2D(#10,$);\n#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,#11,1.,1.);\n" ++
            "#13=IFCDIRECTION((0.,1.,0.));\n#14=IFCAXIS1PLACEMENT(#901,#13);\n#15=IFCREVOLVEDAREASOLID(#12,$,#14,1.5707963267948966);", "#15" },
        .{ "#10=IFCDIRECTION((0.,0.,1.));\n#11=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);\n#12=IFCEXTRUDEDAREASOLID(#11,$,#10,2.);\n" ++
            "#13=IFCCARTESIANPOINT((0.,0.,1.));\n#14=IFCAXIS2PLACEMENT3D(#13,$,$);\n#15=IFCPLANE(#14);\n" ++
            "#16=IFCHALFSPACESOLID(#15,.T.);\n#17=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#12,#16);", "#17" },
    }) |case| {
        const source = translatedSharingFixture(case[0], case[1], "2.", "10.", "20.");
        var eager = try parser.parseBytes(a, source, "translated-sharing.ifc");
        defer eager.deinit();
        var store = try parser.RecordStore.initOwned(a, try a.dupe(u8, source));
        defer store.deinit();
        var lazy = IfcFile.init(a, "translated-sharing-lazy.ifc");
        defer lazy.deinit();
        try lazy.loadFromRecordStore(&store);
        for ([_]*IfcFile{ &eager, &lazy }) |file| {
            var strict = diagnostics.Report{ .mode = .strict };
            var result = try native.buildSelectedReported(a, file, prepared.prepare_flag_scope_building | prepared.prepare_flag_include_bounds, null, &.{950}, &strict);
            defer result.render_storage.deinit(a);
            try std.testing.expectEqual(@as(u32, 1), result.render.geometry_count);
            try std.testing.expectEqual(@as(u32, 3), result.render.instance_count);
            try std.testing.expectEqual(@as(u32, 1), result.render.batch_count);
            try std.testing.expectEqual(@as(u32, 3), result.render_storage.batch_instance_counts[0]);
            try std.testing.expectEqual(@as(usize, 1), result.shared_cache_misses);
            try std.testing.expectEqual(@as(usize, 2), result.shared_cache_hits);
            try std.testing.expectEqual(@as(u64, 1), strict.counts.products[@backingInt(diagnostics.Outcome.complete)]);
        }
    }
}

test "large mapped translation retains full cube through render rebasing" {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    const source = translatedSharingFixture(
        "#10=IFCDIRECTION((0.,0.,1.));\n#11=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);\n#12=IFCEXTRUDEDAREASOLID(#11,$,#10,1.);",
        "#12",
        "1000000000.",
        "1000000000.",
        "1000000000.",
    );
    var file = try parser.parseBytes(a, source, "large-mapped-translation.ifc");
    defer file.deinit();
    var report = diagnostics.Report{ .mode = .strict };
    var result = try native.buildSelectedReported(a, &file, prepared.prepare_flag_scope_building | prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals, null, &.{950}, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), result.render.geometry_count);
    try std.testing.expectEqual(@as(u32, 3), result.render.instance_count);
    try std.testing.expectEqual(@as(u32, 1), result.render.batch_count);
    try std.testing.expectEqual(@as(u32, 36), result.render_storage.geometry_index_counts[0]);
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), result.render_storage.geometry_bounds[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), result.render_storage.geometry_bounds[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1000000000), result.render_storage.model_origin[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), result.render_storage.instance_matrices[12], 1e-6);
    try std.testing.expectEqual(@as(u64, 1), report.counts.products[@backingInt(diagnostics.Outcome.complete)]);
    // A world-space f32 mesh cannot represent this cube and must not be
    // reported as complete when no origin-rebased instance is available.
    try std.testing.expectError(error.IncompleteGeometry, GroupedTestGeometry.init(a, &file, file.byId(950).?, .{}));

    var context = try PreparationContext.init(a, &file);
    defer context.deinit();
    context.map_meshes.disabled.store(true, .monotonic);
    const groups = (try walkElementGroupedForRender(&context, &file, a, a, file.byId(950).?, .{})) orelse return error.TestUnexpectedResult;
    defer {
        for (groups) |*group| group.mesh.deinit();
        a.free(groups);
    }
    try std.testing.expectEqual(@as(usize, 3), groups.len);
    for (groups) |group| {
        try std.testing.expect(!group.map_transform_baked);
        try std.testing.expectEqual(@as(u32, 12), group.mesh.nt);
        try std.testing.expectApproxEqAbs(@as(f64, 1), signedVolume(group.mesh), 1e-6);
    }
}

fn mappedWindowFrameFixture(comptime precision: []const u8, comptime length_unit: []const u8) []const u8 {
    return step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCCARTESIANPOINT((3.548,-0.417,0.1));",
        "#4=IFCAXIS2PLACEMENT3D(#3,$,$);",
        "#5=IFCLOCALPLACEMENT($,#4);",
        "#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3," ++ precision ++ ",#2,$);",
        length_unit,
        "#8=IFCUNITASSIGNMENT((#7));",
        "#9=IFCPROJECT('project',$,$,$,$,$,$,(#6),#8);",
        "#10=IFCCARTESIANPOINTLIST2D(((-2.3985,-1.191),(2.3985,-1.191),(2.3985,1.191),(-2.3985,1.191),(-2.3985,-1.191)));",
        "#11=IFCINDEXEDPOLYCURVE(#10,$,$);",
        "#12=IFCCARTESIANPOINTLIST2D(((-2.3545,-1.147),(-2.3545,1.147),(2.3545,1.147),(2.3545,-1.147),(-2.3545,-1.147)));",
        "#13=IFCINDEXEDPOLYCURVE(#12,$,$);",
        "#14=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#11,(#13));",
        "#15=IFCDIRECTION((0.,0.,1.));",
        "#16=IFCDIRECTION((0.,1.,0.));",
        "#17=IFCDIRECTION((1.,0.,0.));",
        "#18=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);",
        "#20=IFCCARTESIANPOINT((20.4175,0.354,1.21));",
        "#21=IFCAXIS2PLACEMENT3D(#20,#16,#17);",
        "#22=IFCEXTRUDEDAREASOLID(#14,#21,#15,0.044);",
        "#23=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#22));",
        "#24=IFCREPRESENTATIONMAP(#2,#23);",
        "#25=IFCMAPPEDITEM(#24,#18);",
        "#26=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#25));",
        "#27=IFCPRODUCTDEFINITIONSHAPE($,$,(#26));",
        "#28=IFCWINDOW('near',$,$,$,$,#5,#27,$,$,$,$,$,$);",
        "#30=IFCCARTESIANPOINT((100002.4175,0.354,1.21));",
        "#31=IFCAXIS2PLACEMENT3D(#30,#16,#17);",
        "#32=IFCEXTRUDEDAREASOLID(#14,#31,#15,0.044);",
        "#33=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#32));",
        "#34=IFCREPRESENTATIONMAP(#2,#33);",
        "#35=IFCMAPPEDITEM(#34,#18);",
        "#36=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#35));",
        "#37=IFCPRODUCTDEFINITIONSHAPE($,$,(#36));",
        "#38=IFCWINDOW('far',$,$,$,$,#5,#37,$,$,$,$,$,$);",
        "#40=IFCCARTESIANPOINT((500000.3,3000000.123,50.2));",
        "#41=IFCAXIS2PLACEMENT3D(#40,$,$);",
        "#42=IFCLOCALPLACEMENT($,#41);",
        "#45=IFCMAPPEDITEM(#24,#18);",
        "#46=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#45));",
        "#47=IFCPRODUCTDEFINITIONSHAPE($,$,(#46));",
        "#48=IFCWINDOW('site',$,$,$,$,#42,#47,$,$,$,$,$,$);",
    });
}

fn checkMappedWindowFrame(file: *IfcFile, flags: u32, scale: f64, report: ?*diagnostics.Report) !void {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    var result = try native.buildSelectedReported(a, file, flags, null, &.{28}, report);
    defer result.render_storage.deinit(a);
    if (report) |r| try std.testing.expectEqual(@as(u64, 1), r.counts.products[@backingInt(diagnostics.Outcome.complete)]);
    try std.testing.expectEqual(@as(u32, 1), result.render.instance_count);
    try std.testing.expectEqual(@as(u32, 3 * 32), result.render_storage.geometry_index_counts[0]);
    for ([_]f64{ 18.019, 0.354, 0.019, 22.816, 0.398, 2.401 }, result.render_storage.geometry_bounds[0..6]) |expected, actual|
        try std.testing.expectApproxEqAbs(expected * scale, actual, 2e-6);
}

fn windowConversionUnit(comptime name: []const u8, comptime ratio: []const u8, comptime prefix: []const u8) []const u8 {
    return "#7=IFCCONVERSIONBASEDUNIT(#50,.LENGTHUNIT.,'" ++ name ++ "',#51);\n" ++
        "#50=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);\n" ++
        "#51=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(" ++ ratio ++ "),#52);\n" ++
        "#52=IFCSIUNIT(*,.LENGTHUNIT.," ++ prefix ++ ",.METRE.);";
}

test "a mapped window frame in feet retains its void and metre bounds" {
    const a = std.testing.allocator;
    const prepared = @import("prepared_geometry.zig");
    const feet = comptime windowConversionUnit("FOOT", "0.3048", "$");
    inline for (.{ "1.E-9", "1.E-5", "1.E-2" }) |precision| {
        const source = comptime mappedWindowFrameFixture(precision, feet);
        var file = try parser.parseBytes(a, source, "mapped-window-feet.ifc");
        defer file.deinit();
        for ([_]u32{ 0, prepared.prepare_flag_coordinate_to_origin }) |origin| {
            const flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_include_bounds | origin;
            var report: diagnostics.Report = .{};
            try checkMappedWindowFrame(&file, flags, 0.3048, &report);
            try checkMappedWindowFrame(&file, flags, 0.3048, null);
            var strict: diagnostics.Report = .{ .mode = .strict };
            if (comptime std.mem.eql(u8, precision, "1.E-9")) {
                try std.testing.expectError(error.IncompleteGeometry, checkMappedWindowFrame(&file, flags, 0.3048, &strict));
            } else {
                try checkMappedWindowFrame(&file, flags, 0.3048, &strict);
            }
        }
    }
}

test "a mapped window frame with conversion units uses metres once in strict render and STEP" {
    const a = std.testing.allocator;
    const prepared = @import("prepared_geometry.zig");
    const conversion = @import("../conversion.zig");
    inline for (comptime .{
        .{ windowConversionUnit("FOOT", "0.3048", "$"), 0.3048 },
        .{ windowConversionUnit("FOOT", "304.8", ".MILLI."), 0.3048 },
        .{ windowConversionUnit("INCH", "25.4", ".MILLI."), 0.0254 },
    }) |case| {
        const source = comptime mappedWindowFrameFixture("1.E-5", case[0]);
        var file = try parser.parseBytes(a, source, "mapped-window-conversion.ifc");
        defer file.deinit();
        var render_report: diagnostics.Report = .{ .mode = .strict };
        try checkMappedWindowFrame(&file, prepared.prepare_flag_scope_building | prepared.prepare_flag_include_bounds, case[1], &render_report);

        // A successful export alone could be the independent world mesh fallback.
        const tess = @import("../serializers/serializers.zig").tess;
        var source_report: diagnostics.Report = .{ .mode = .strict };
        var text = try tess.PreparedGeometry.init(&file, .{ .express_ids = &.{28}, .diagnostics = &source_report }, true, .collect, a);
        defer text.deinit();
        try std.testing.expectEqualSlices(tess.SourceProof, &.{.none}, text.fallback_reasons);

        var text_report: diagnostics.Report = .{ .mode = .strict };
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const result = try conversion.write(&file, .step, .{ .main = &out.writer }, .{ .express_ids = &.{28}, .diagnostics = &text_report });
        try std.testing.expectEqual(@as(usize, 1), result.stats.?.exported);
        try std.testing.expectEqual(conversion.StepMode.faceted_brep, result.step_mode);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "SI_UNIT($,.METRE.)") != null);
        var output = try parser.parseBytes(a, out.written(), "mapped-window.step");
        defer output.deinit();
        var points = output.byType("CARTESIAN_POINT");
        var max_x: f64 = -std.math.inf(f64);
        while (points.next()) |point| {
            const xyz = point.listAt(1) orelse return error.BadPoint;
            max_x = @max(max_x, xyz[0].value.asReal() orelse return error.BadPoint);
        }
        // STEP flattens both the product placement and local profile into metres.
        try std.testing.expectApproxEqAbs(@as(f64, (3.548 + 22.816) * case[1]), max_x, 2e-6);
    }
}

test "a mapped window frame survives a precision below f32 storage" {
    // The first frame is stored 20 m from its own placement, so its rounding
    // exceeds the bins of the rebased coordinates. The second is stored 100 km
    // away, where rounding really moves its vertices. The third is the first one
    // on a site far from the origin, which only fits after rebasing.
    const source = comptime mappedWindowFrameFixture("1.E-9", "#7=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);");
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    var file = try parser.parseBytes(a, source, "mapped-window-frame.ifc");
    defer file.deinit();
    for ([_]u32{ 0, prepared.prepare_flag_coordinate_to_origin }) |origin| {
        const flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_include_bounds | origin;
        var report: diagnostics.Report = .{};
        try checkMappedWindowFrame(&file, flags, 1, &report);

        var far: diagnostics.Report = .{};
        var refused = try native.buildSelectedReported(a, &file, flags, null, &.{38}, &far);
        defer refused.render_storage.deinit(a);
        try std.testing.expectEqual(@as(u32, 0), refused.render.instance_count);
        try std.testing.expectEqual(@as(u64, 1), far.counts.products[@backingInt(diagnostics.Outcome.failed)]);

        var strict: diagnostics.Report = .{ .mode = .strict };
        try std.testing.expectError(error.IncompleteGeometry, native.buildSelectedReported(a, &file, flags, null, &.{28}, &strict));

        if (origin != 0) {
            var site = try native.buildSelectedReported(a, &file, flags, null, &.{48}, null);
            defer site.render_storage.deinit(a);
            try std.testing.expectEqual(@as(u32, 1), site.render.instance_count);
        }
    }
}

test "IfcRevolvedAreaSolid resolves a half-tube column" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((1.,0.));",
        "#2=IFCAXIS2PLACEMENT2D(#1,$);",
        "#3=IFCRECTANGLEPROFILEDEF(.AREA.,$,#2,1.0,1.0);",
        "#4=IFCCARTESIANPOINT((0.,0.,0.));",
        "#5=IFCDIRECTION((0.,1.,0.));",
        "#6=IFCAXIS1PLACEMENT(#4,#5);",
        "#7=IFCREVOLVEDAREASOLID(#3,$,#6,3.14159265358979);",
        "#20=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#7));",
        "#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));",
        "#30=IFCCOLUMN('G',$,'Col',$,$,$,#21,$);",
    });
    var file = try parser.parseBytes(a, src, "rev.ifc");
    defer file.deinit();
    const col = file.byId(30).?;

    var grouped = try GroupedTestGeometry.init(a, &file, col, .{});
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try std.testing.expectEqual(@as(u64, 7), grouped.groups[0].item_id);
    try std.testing.expect(mesh.nt > 0);
    try std.testing.expect(mesh.nv > 0);
}

test "IfcArbitraryProfileDefWithVoids slab cuts a hole" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((0.,0.));",
        "#3=IFCCARTESIANPOINT((4.,0.));",
        "#4=IFCCARTESIANPOINT((4.,4.));",
        "#5=IFCCARTESIANPOINT((0.,4.));",
        "#6=IFCPOLYLINE((#2,#3,#4,#5,#2));",
        "#10=IFCCARTESIANPOINT((1.5,1.5));",
        "#11=IFCCARTESIANPOINT((2.5,1.5));",
        "#12=IFCCARTESIANPOINT((2.5,2.5));",
        "#13=IFCCARTESIANPOINT((1.5,2.5));",
        "#14=IFCPOLYLINE((#10,#11,#12,#13,#10));",
        "#20=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#6,(#14));",
        "#21=IFCEXTRUDEDAREASOLID(#20,$,#1,0.2);",
        "#30=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#21));",
        "#31=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));",
        "#40=IFCSLAB('G',$,'Floor',$,$,$,#31,$,.FLOOR.);",
    });
    var file = try parser.parseBytes(a, src, "voidslab.ifc");
    defer file.deinit();
    const slab = file.byId(40).?;

    var grouped = try GroupedTestGeometry.init(a, &file, slab, .{});
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try std.testing.expectEqual(@as(u64, 21), grouped.groups[0].item_id);
    try std.testing.expect(mesh.nt > 0);
    try std.testing.expect(mesh.nv > 0);

    // Holed slab has more triangles than the plain outer sweep.
    const loop = [_]taxonomy_mod.Point3{
        .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 4, 4, 0 }, .{ 0, 4, 0 },
    };
    var plain = try pure_mesh_mod.tessellateExtrude(a, a, &loop, .{ 0, 0, 1 }, 0.2);
    defer plain.deinit();
    try std.testing.expect(mesh.nt > plain.nt);
}

fn signedVolume(mesh: Mesh) f64 {
    var volume6: f64 = 0;
    var ti: usize = 0;
    while (ti < mesh.tris.len) : (ti += 3) {
        const ia: usize = @as(usize, mesh.tris[ti]) * 3;
        const ib: usize = @as(usize, mesh.tris[ti + 1]) * 3;
        const ic: usize = @as(usize, mesh.tris[ti + 2]) * 3;
        const a = [3]f64{ mesh.verts[ia], mesh.verts[ia + 1], mesh.verts[ia + 2] };
        const b = [3]f64{ mesh.verts[ib], mesh.verts[ib + 1], mesh.verts[ib + 2] };
        const c = [3]f64{ mesh.verts[ic], mesh.verts[ic + 1], mesh.verts[ic + 2] };
        const cross = [3]f64{
            b[1] * c[2] - b[2] * c[1],
            b[2] * c[0] - b[0] * c[2],
            b[0] * c[1] - b[1] * c[0],
        };
        volume6 += a[0] * cross[0] + a[1] * cross[1] + a[2] * cross[2];
    }
    return volume6 / 6.0;
}

/// Clips a 2x2x3 box (z = [0,3]) at z = 1 with the given AgreementFlag and
/// asserts the retained z range and absolute volume.
fn expectHalfSpaceClip(
    agreement_flag: []const u8,
    expect_z_min: f64,
    expect_z_max: f64,
    expect_volume: f64,
) !void {
    const a = std.testing.allocator;
    const src = try a.print(
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('halfspace clip'),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCDIRECTION((0.,0.,1.));
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.0,2.0);
        \\#11=IFCEXTRUDEDAREASOLID(#10,$,#1,3.0);
        \\#20=IFCCARTESIANPOINT((0.,0.,1.));
        \\#21=IFCDIRECTION((1.,0.,0.));
        \\#22=IFCAXIS2PLACEMENT3D(#20,#1,#21);
        \\#23=IFCPLANE(#22);
        \\#24=IFCHALFSPACESOLID(#23,{s});
        \\#25=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#11,#24);
        \\#30=IFCSHAPEREPRESENTATION($,'Body','CSG',(#25));
        \\#31=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));
        \\#40=IFCFURNISHINGELEMENT('G',$,'Box',$,$,$,#31,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    , .{agreement_flag});
    defer a.free(src);

    var file = try parser.parseBytes(a, src, "halfspace_clip.ifc");
    defer file.deinit();
    const box = file.byId(40).?;

    var grouped = try GroupedTestGeometry.init(a, &file, box, .{});
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try std.testing.expectEqual(@as(u64, 25), grouped.groups[0].item_id);

    var z_min: f32 = std.math.floatMax(f32);
    var z_max: f32 = -std.math.floatMax(f32);
    var i: u32 = 0;
    while (i < mesh.nv) : (i += 1) {
        const z = mesh.verts[3 * i + 2];
        if (z < z_min) z_min = z;
        if (z > z_max) z_max = z;
    }
    try std.testing.expectApproxEqAbs(expect_z_min, z_min, 1e-4);
    try std.testing.expectApproxEqAbs(expect_z_max, z_max, 1e-4);
    try std.testing.expectApproxEqAbs(expect_volume, @abs(signedVolume(mesh)), 1e-4);
}

test "IfcHalfSpaceSolid with AgreementFlag .T. keeps the complement above the plane" {
    try expectHalfSpaceClip(".T.", 1, 3, 8);
}

test "oblique half-space through the unrounded top edge of an extrusion" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC2X3", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCCARTESIANPOINT((40.,105.,0.));",
        "#3=IFCAXIS2PLACEMENT3D(#2,$,$);",
        "#4=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,80.,190.);",
        "#5=IFCEXTRUDEDAREASOLID(#4,#3,#1,315.000133946);",
        "#6=IFCCARTESIANPOINT((0.,162.500066973,162.500066973));",
        "#7=IFCDIRECTION((0.,-1.,-1.));",
        "#15=IFCDIRECTION((0.,1.,-1.));",
        "#8=IFCAXIS2PLACEMENT3D(#6,#7,#15);",
        "#9=IFCPLANE(#8);",
        "#10=IFCHALFSPACESOLID(#9,.T.);",
        "#11=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#5,#10);",
        "#12=IFCSHAPEREPRESENTATION($,'Body','Clipping',(#11));",
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));",
        "#14=IFCBUILDINGELEMENTPROXY('G',$,$,$,$,$,#13,$,$);",
    });
    var file = try parser.parseBytes(a, src, "edge.ifc");
    defer file.deinit();
    var grouped = try GroupedTestGeometry.init(a, &file, file.byId(14).?, .{});
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    try std.testing.expectApproxEqRel(@as(f64, 80 * (190 * 315.000133946 - 190 * 190 / 2)), signedVolume(mesh), 1e-6);
}

test "clipped I-section retains all four web fillets" {
    const a = std.testing.allocator;
    const src = step_fixture.document("IFC2X3", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCISHAPEPROFILEDEF(.AREA.,'HEA180',$,180.,171.,6.,9.5,15.);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,400.);",
        "#4=IFCCARTESIANPOINT((0.,0.,300.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#6=IFCPLANE(#5);",
        "#7=IFCHALFSPACESOLID(#6,.F.);",
        "#8=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#3,#7);",
        "#9=IFCSHAPEREPRESENTATION($,'Body','Clipping',(#17));",
        "#10=IFCPRODUCTDEFINITIONSHAPE($,$,(#9));",
        "#11=IFCBEAM('G',$,$,$,$,$,#10,$);",
        "#12=IFCCARTESIANPOINT((0.,0.,50.));",
        "#13=IFCDIRECTION((0.1,0.,1.));",
        "#14=IFCAXIS2PLACEMENT3D(#12,#13,#18);",
        "#15=IFCPLANE(#14);",
        "#16=IFCHALFSPACESOLID(#15,.T.);",
        "#17=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#8,#16);",
        "#18=IFCDIRECTION((0.,1.,0.));",
    });
    var file = try parser.parseBytes(a, src, "fillets.ifc");
    defer file.deinit();
    var grouped = try GroupedTestGeometry.init(a, &file, file.byId(11).?, .{});
    defer grouped.deinit();
    const mesh = try grouped.onlyMesh();
    // The oblique end cuts the symmetric section at z = 50 - 0.1 x.
    // Each generator has just two endpoints, one on each plane.
    for (0..mesh.nv) |i| {
        const x = mesh.verts[3 * i];
        const z = mesh.verts[3 * i + 2];
        try std.testing.expect(z == 300 or @abs(z - (50 - 0.1 * x)) < 1e-5);
    }
    const area = 2 * 180 * 9.5 + (171 - 2 * 9.5) * 6 + (4 - std.math.pi) * 15 * 15;
    try std.testing.expectApproxEqRel(@as(f64, area * 250), @abs(signedVolume(mesh)), 0.001);
}

fn affineFixture(comptime geometry: []const u8, comptime item: []const u8, comptime operator: []const u8) []const u8 {
    return step_fixture.document("IFC4", &.{
        test_model_context,
        "#901=IFCCARTESIANPOINT((0.,0.,0.));",
        "#902=IFCAXIS2PLACEMENT3D(#901,$,$);",
        "#903=IFCDIRECTION((0.,-1.,0.));",
        geometry,
        "#904=IFCSHAPEREPRESENTATION(#990003,'Body','Model',(" ++ item ++ "));",
        "#905=IFCREPRESENTATIONMAP(#902,#904);",
        operator,
        "#907=IFCMAPPEDITEM(#905,#906);",
        "#908=IFCSHAPEREPRESENTATION(#990003,'Body','MappedRepresentation',(#907));",
        "#909=IFCPRODUCTDEFINITIONSHAPE($,$,(#908));",
        "#910=IFCCOLUMN('mapped',$,$,$,$,$,#909,$);",
        "#911=IFCPRODUCTDEFINITIONSHAPE($,$,(#904));",
        "#912=IFCCOLUMN('original',$,$,$,$,$,#911,$);",
    });
}

fn expectAffineRender(file: *IfcFile, expected_volume: f64, tolerance: f64, quality: ?curve_quality.Resolved) !void {
    const a = std.testing.allocator;
    var context = try PreparationContext.init(a, file);
    defer context.deinit();
    context.curve_quality = quality;
    const groups = (try walkElementGroupedForRender(&context, file, a, a, file.byId(910).?, .{})) orelse return error.TestUnexpectedResult;
    defer a.free(groups);
    defer for (groups) |*group| group.mesh.deinit();
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expect(groups[0].map_transform_baked);
    try std.testing.expectApproxEqRel(expected_volume, signedVolume(groups[0].mesh), tolerance);
    if (quality != null) {
        // At 45 degrees the transformed 1.5-radius circle has ellipse normal
        // (x/4, z/9), whose x/z component ratio is -3/2.
        const mesh = groups[0].mesh;
        var matched: usize = 0;
        for (0..mesh.nv) |i| {
            const x = mesh.verts[3 * i];
            const z = mesh.verts[3 * i + 2];
            if (@abs(x - 3 / @sqrt(@as(f32, 2))) > 0.08 or @abs(z + 4.5 / @sqrt(@as(f32, 2))) > 0.08) continue;
            const nx = mesh.norms[3 * i];
            const nz = mesh.norms[3 * i + 2];
            try std.testing.expect(nx > 0 and nz < 0);
            try std.testing.expectApproxEqAbs(@as(f32, 1.5), nx / -nz, 0.08);
            matched += 1;
        }
        try std.testing.expect(matched != 0);
    }
}

fn expectNativeAffineBounds(file: *IfcFile, min_x: f32, max_x: f32) !void {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    var report = diagnostics.Report{ .mode = .strict };
    var result = try native.buildSelectedReported(a, file, prepared.prepare_flag_scope_building | prepared.prepare_flag_include_bounds, null, &.{910}, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), result.render.instance_count);
    try std.testing.expectEqual(@as(u8, 0), result.render_storage.instance_flags[0] & 0x01);
    try std.testing.expectEqual(@as(usize, 6), result.render_storage.geometry_bounds.len);
    try std.testing.expectApproxEqAbs(min_x, result.render_storage.geometry_bounds[0], 1e-5);
    try std.testing.expectApproxEqAbs(max_x, result.render_storage.geometry_bounds[3], 1e-5);
}

test "affine mapped faceted IFC preserves outward winding and normals" {
    const a = std.testing.allocator;
    const octahedron = "#10=IFCCARTESIANPOINTLIST3D(((1.,0.,0.),(0.,1.,0.),(-1.,0.,0.),(0.,-1.,0.),(0.,0.,1.),(0.,0.,-1.)));\n" ++
        "#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((1,2,5),(2,3,5),(3,4,5),(4,1,5),(2,1,6),(3,2,6),(4,3,6),(1,4,6)),$);";
    const cube = "#10=IFCCARTESIANPOINT((0.,0.,0.));\n#11=IFCCARTESIANPOINT((1.,0.,0.));\n" ++
        "#12=IFCCARTESIANPOINT((1.,1.,0.));\n#13=IFCCARTESIANPOINT((0.,1.,0.));\n" ++
        "#14=IFCCARTESIANPOINT((0.,0.,1.));\n#15=IFCCARTESIANPOINT((1.,0.,1.));\n" ++
        "#16=IFCCARTESIANPOINT((1.,1.,1.));\n#17=IFCCARTESIANPOINT((0.,1.,1.));\n" ++
        "#20=IFCPOLYLOOP((#10,#13,#12,#11));\n#21=IFCPOLYLOOP((#14,#15,#16,#17));\n" ++
        "#22=IFCPOLYLOOP((#10,#11,#15,#14));\n#23=IFCPOLYLOOP((#13,#17,#16,#12));\n" ++
        "#24=IFCPOLYLOOP((#10,#14,#17,#13));\n#25=IFCPOLYLOOP((#11,#12,#16,#15));\n" ++
        "#30=IFCFACEOUTERBOUND(#20,.T.);\n#31=IFCFACEOUTERBOUND(#21,.T.);\n" ++
        "#32=IFCFACEOUTERBOUND(#22,.T.);\n#33=IFCFACEOUTERBOUND(#23,.T.);\n" ++
        "#34=IFCFACEOUTERBOUND(#24,.T.);\n#35=IFCFACEOUTERBOUND(#25,.T.);\n" ++
        "#40=IFCFACE((#30));\n#41=IFCFACE((#31));\n#42=IFCFACE((#32));\n" ++
        "#43=IFCFACE((#33));\n#44=IFCFACE((#34));\n#45=IFCFACE((#35));\n" ++
        "#50=IFCCLOSEDSHELL((#40,#41,#42,#43,#44,#45));\n#51=IFCFACETEDBREP(#50);";
    inline for (.{ .{ octahedron, "#11", @as(f64, 8), taxonomy_mod.Point3{ 0, 0, 0 } }, .{ cube, "#51", @as(f64, 6), taxonomy_mod.Point3{ 1, -0.5, 1.5 } } }) |case| {
        const source = affineFixture(case[0], case[1], "#906=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,#903,#901,2.,$,1.,3.);");
        var eager = try parser.parseBytes(a, source, "reflected-facets.ifc");
        defer eager.deinit();
        var store = try parser.RecordStore.initOwned(a, try a.dupe(u8, source));
        defer store.deinit();
        var lazy = IfcFile.init(a, "reflected-facets-lazy.ifc");
        defer lazy.deinit();
        try lazy.loadFromRecordStore(&store);
        for ([_]*IfcFile{ &eager, &lazy }) |file| {
            var strict = diagnostics.Report{ .mode = .strict };
            var grouped = try GroupedTestGeometry.init(a, file, file.byId(910).?, .{ .diagnostics = &strict });
            defer grouped.deinit();
            const mesh = try grouped.onlyMesh();
            try std.testing.expectApproxEqAbs(case[2], signedVolume(mesh), 1e-5);
            try std.testing.expectEqual(@as(u64, 1), strict.counts.products[@backingInt(diagnostics.Outcome.complete)]);
            for (0..mesh.nv) |i| {
                const d: taxonomy_mod.Vec3 = .{ mesh.verts[3 * i] - case[3][0], mesh.verts[3 * i + 1] - case[3][1], mesh.verts[3 * i + 2] - case[3][2] };
                const n: taxonomy_mod.Vec3 = .{ mesh.norms[3 * i], mesh.norms[3 * i + 1], mesh.norms[3 * i + 2] };
                try std.testing.expect(vec.dot(d, n) > 0);
            }
            try expectAffineRender(file, case[2], 1e-6, null);
            try expectNativeAffineBounds(file, if (case[3][0] == 0) -2 else 0, 2);
        }
    }
}

fn checkGroupedAllocations(allocator: std.mem.Allocator, file: *IfcFile, product_id: u64, analytic: bool, opts: ConvertGeomOptions, expected: []const ItemMesh) !void {
    var context = try PreparationContext.init(allocator, file);
    defer context.deinit();
    const groups = (try walkElementGrouped(&context, file, allocator, file.byId(product_id).?, opts, analytic)) orelse return error.TestUnexpectedResult;
    defer {
        for (groups) |*g| {
            g.mesh.deinit();
            if (g.analytic_extrude) |ae| allocator.free(ae.edges);
        }
        allocator.free(groups);
    }
    try std.testing.expectEqual(expected.len, groups.len);
    for (expected, groups) |want, actual| {
        try std.testing.expectEqual(want.item_id, actual.item_id);
        try std.testing.expectEqualSlices(f32, want.mesh.verts, actual.mesh.verts);
        try std.testing.expectEqualSlices(f32, want.mesh.norms, actual.mesh.norms);
        try std.testing.expectEqualSlices(u32, want.mesh.tris, actual.mesh.tris);
        try std.testing.expectEqual(want.analytic_extrude != null, actual.analytic_extrude != null);
    }
}

/// Same product proof at upload and final evaluation. This does not approve P.
/// Source is the previously proved mesh; all index bytes remain borrowed/const.
pub fn extrusionDomainBetween(alloc: std.mem.Allocator, source_fields: []const f32, source_stride: usize, actual_fields: []const f32, actual_stride: usize, count: usize, indices: []const u32, vertex_offset: u32, serialized: ?[]const f32) error{OutOfMemory}!bool {
    if ((source_stride != 3 and source_stride != 6) or (actual_stride != 3 and actual_stride != 6) or count < 6 or count > 2 * max_precision_profile_points or count % 2 != 0 or count > source_fields.len / source_stride or count > actual_fields.len / actual_stride) return false;
    var source_axes = [3]usize{ 0, 1, 2 };
    var source_signs = [3]f64{ 1, 1, 1 };
    const frame = @import("source_frame.zig");
    const slab = @import("slab_source.zig");
    const heap = count > 2 * stack_precision_profile_points;
    var stack_source: [2 * stack_precision_profile_points][3]f64 = undefined;
    var stack_boxes: [2 * stack_precision_profile_points][3]render_rounding.Interval = undefined;
    var stack_possible: [2 * stack_precision_profile_points][3]render_rounding.Interval = undefined;
    const source = if (!heap) stack_source[0..count] else try alloc.alloc([3]f64, count);
    defer if (heap) alloc.free(source);
    const boxes = if (!heap) stack_boxes[0..count] else try alloc.alloc([3]render_rounding.Interval, count);
    defer if (heap) alloc.free(boxes);
    const possible = if (!heap) stack_possible[0..count] else try alloc.alloc([3]render_rounding.Interval, count);
    defer if (heap) alloc.free(possible);
    var proper_axes = false;
    if (serialized) |matrix| {
        if (matrix.len != 16) return false;
        proper_axes = exact_axes: {
            if (matrix[3] != 0 or matrix[7] != 0 or matrix[11] != 0 or matrix[15] != 1) break :exact_axes false;
            var used: u8 = 0;
            for (0..3) |row| {
                var found = false;
                for (0..3) |column| {
                    const coefficient = matrix[4 * column + row];
                    if (coefficient == 0) continue;
                    const bit = @as(u8, 1) << @intCast(column);
                    if (found or (coefficient != 1 and coefficient != -1) or used & bit != 0) break :exact_axes false;
                    found = true;
                    used |= bit;
                    source_axes[row] = column;
                    source_signs[row] = coefficient;
                }
                if (!found) break :exact_axes false;
            }
            var orientation = source_signs[0] * source_signs[1] * source_signs[2];
            for (0..3) |i| for (i + 1..3) |j| {
                if (source_axes[i] > source_axes[j]) orientation = -orientation;
            };
            break :exact_axes orientation == 1;
        };
        if (!proper_axes) {
            source_axes = .{ 0, 1, 2 };
            source_signs = .{ 1, 1, 1 };
        }
    }
    if (serialized) |matrix| {
        if (proper_axes) {
            if (!std.math.isFinite(matrix[12]) or !std.math.isFinite(matrix[13]) or !std.math.isFinite(matrix[14])) return false;
            for (0..count) |i| {
                const q: [3]f32 = .{ actual_fields[i * actual_stride], actual_fields[i * actual_stride + 1], actual_fields[i * actual_stride + 2] };
                if (!std.math.isFinite(q[0]) or !std.math.isFinite(q[1]) or !std.math.isFinite(q[2])) return false;
                for (0..3) |k| {
                    source[i][k] = source_signs[k] * source_fields[i * source_stride + source_axes[k]];
                    boxes[i][k] = frame.exact(source[i][k]);
                    const term = if (source_signs[k] > 0) q[source_axes[k]] else -q[source_axes[k]];
                    possible[i][k] = render_rounding.simpleRowInterval(term, matrix[12 + k]) orelse return false;
                }
            }
        } else {
            for (0..count) |i| {
                const q: [3]f32 = .{ actual_fields[i * actual_stride], actual_fields[i * actual_stride + 1], actual_fields[i * actual_stride + 2] };
                for (0..3) |k| {
                    source[i][k] = source_fields[i * source_stride + k];
                    boxes[i][k] = frame.exact(source[i][k]);
                    possible[i][k] = render_rounding.rowInterval(.{ matrix[k], matrix[4 + k], matrix[8 + k], matrix[12 + k] }, q) orelse return false;
                }
            }
        }
    } else {
        for (0..count) |i| {
            const q: [3]f32 = .{ actual_fields[i * actual_stride], actual_fields[i * actual_stride + 1], actual_fields[i * actual_stride + 2] };
            for (0..3) |k| {
                source[i][k] = source_fields[i * source_stride + k];
                boxes[i][k] = frame.exact(source[i][k]);
                possible[i][k] = frame.exact(q[k]);
            }
        }
    }
    const sweep = vec.sub(source[1], source[0]);
    const axis = sweepAxis(sweep) orelse return false;
    const n = count / 2;
    const data: slab.Sweep = .{ .n = n, .ring_lens = &.{n}, .source = source[0..count], .boxes = boxes[0..count], .source_error = .{ 0, 0, 0 }, .sweep = sweep, .axis = axis };
    return slab.verifySweepProductDomain(alloc, &data, indices, vertex_offset, possible[0..count]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MeshTooLarge => false,
    };
}

fn measuredExtrudeRenderAccurate(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, analytical: bool, mesh: Mesh, before: absolute.Bound, world: mapping_mod.Mat4, unit_scale: f64) Error!bool {
    const ordinary_holed = hasVoidedProfile(file, item);
    if (!ordinary_holed and mesh.nv > 2 * max_precision_profile_points) return false;
    const source_precision = (ordinaryExtrusionPrecision(alloc, file, product, item, analytical) catch |err| switch (err) {
        error.InvalidContext => null,
        error.IncompleteGeometry => return error.IncompleteGeometry,
        error.OutOfMemory => return error.OutOfMemory,
        error.GeometryTooLarge => return error.GeometryTooLarge,
    }) orelse {
        // No context authority: retain only the existing ordinary screen.
        try checkUnrebasedRenderMesh(mesh, world, unit_scale);
        return true;
    };
    const declared = @import("../units.zig").resolveLengthStrict(file) orelse return false;
    if (declared != unit_scale) return false;
    const precision = render_rounding.multiply(.{ .low = source_precision, .high = source_precision }, .{ .low = unit_scale, .high = unit_scale }).low;
    var stack_fields: [6 * stack_precision_profile_points]f32 = undefined;
    const field_count = std.math.mul(usize, mesh.nv, 3) catch return error.GeometryTooLarge;
    const fields = if (field_count <= stack_fields.len) stack_fields[0..field_count] else try alloc.alloc(f32, field_count);
    defer if (field_count > stack_fields.len) alloc.free(fields);
    var matrix: [16]f32 = undefined;
    var bound: absolute.Bound = .{ 0, 0, 0 };
    for (0..mesh.nv) |i| {
        for (0..3) |k| {
            fields[3 * i + k] = @floatCast(@as(f64, mesh.verts[3 * i + k]) * unit_scale);
            if (!std.math.isFinite(fields[3 * i + k])) return error.GeometryTooLarge;
        }
        try absolute.occurrence(&bound, before, .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] }, .{ fields[3 * i], fields[3 * i + 1], fields[3 * i + 2] }, world, world, unit_scale);
    }
    for (0..4) |row| for (0..4) |column| {
        matrix[4 * column + row] = @floatCast(@import("render_matrix.zig").component(world, row, column, unit_scale, .{ 0, 0, 0 }, null));
        if (!std.math.isFinite(matrix[4 * column + row])) return error.GeometryTooLarge;
    };
    const actual = fields[0 .. 3 * @as(usize, mesh.nv)];
    if (ordinary_holed) {
        var scale = mapping_mod.Mat4.identity();
        scale.m[0] = unit_scale;
        scale.m[5] = unit_scale;
        scale.m[10] = unit_scale;
        const support = @import("render_matrix.zig");
        return try support.preservesPositiveSupport(mesh.verts, 3, actual, 3, mesh.nv, mesh.tris, 0, scale, null) and
            try support.preservesPositiveSupport(actual, 3, actual, 3, mesh.nv, mesh.tris, 0, world, &matrix) and
            try support.renderedSupport(actual, mesh.tris, 3, 0, mesh.nv, &matrix, true) and
            absolute.final(actual, 3, mesh.nv, bound, world, &matrix, unit_scale, .{ 0, 0, 0 }, precision);
    }
    if (!try extrusionDomainBetween(alloc, mesh.verts, 3, actual, 3, mesh.nv, mesh.tris, 0, null) or
        !absolute.final(actual, 3, mesh.nv, bound, world, &matrix, unit_scale, .{ 0, 0, 0 }, precision)) return false;
    if (!try extrusionDomainBetween(alloc, actual, 3, actual, 3, mesh.nv, mesh.tris, 0, &matrix))
        checkUnrebasedRenderMesh(mesh, world, unit_scale) catch return false;
    return true;
}

/// Classification only: a non-null measurement establishes this producer route.
pub fn measuredExtrusionItem(file: *const IfcFile, item: EntityInstance) bool {
    return item.isType("IFCEXTRUDEDAREASOLID") or scope_mod.isSpace(file, item.type_name);
}
pub fn ordinaryExtrusionPrecision(alloc: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item: EntityInstance, analytical: bool) error{ OutOfMemory, GeometryTooLarge, InvalidContext, IncompleteGeometry }!?f64 {
    if (item.isType("IFCEXTRUDEDAREASOLID") or mapping_mod.sameType(item.type_name, "IFCEXTRUDEDAREASOLIDTAPERED")) return ordinaryProductPrecision(alloc, file, product, item, analytical);
    if (item.id != product.id or !scope_mod.isSpace(file, item.type_name)) return error.InvalidContext;
    const selected = (try selectedAnalyticalExtrude(file, alloc, product)) orelse return error.InvalidContext;
    return ordinaryProductPrecision(alloc, file, product, selected.item, true);
}

test "nested CSG and oblique bounded half-spaces" {
    const a = std.testing.allocator;
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",            "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCBLOCK(#2,4.,4.,4.);",                    "#4=IFCCARTESIANPOINT((0.,0.,1.));",
        "#5=IFCDIRECTION((0.,-1.,2.));",                "#21=IFCDIRECTION((1.,0.,0.));",
        "#6=IFCAXIS2PLACEMENT3D(#4,#5,#21);",           "#7=IFCPLANE(#6);",
        "#8=IFCCARTESIANPOINT((1.,1.));",               "#9=IFCCARTESIANPOINT((3.,1.));",
        "#10=IFCCARTESIANPOINT((3.,3.));",              "#11=IFCCARTESIANPOINT((1.,3.));",
        "#12=IFCPOLYLINE((#8,#9,#10,#11,#8));",         "#13=IFCPOLYGONALBOUNDEDHALFSPACE(#7,.T.,#2,#12);",
        "#14=IFCBOOLEANRESULT(.DIFFERENCE.,#3,#13);",   "#15=IFCBOOLEANRESULT(.INTERSECTION.,#3,#14);",
        "#16=IFCCSGSOLID(#15);",                        "#17=IFCCARTESIANPOINT((2.,1.5));",
        "#18=IFCPOLYLINE((#8,#9,#17,#10,#11,#8));",     "#19=IFCPOLYGONALBOUNDEDHALFSPACE(#7,.T.,#2,#18);",
        "#20=IFCBOOLEANRESULT(.DIFFERENCE.,#3,#19);",   "#22=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#3,#13);",
        "#23=IFCBOOLEANRESULT(.INTERSECTION.,#3,#22);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(a, source, "bounded.ifc");
    defer file.deinit();
    const openings: void_graph_mod.OpeningsIndex = .empty;
    const id = mapping_mod.Mat4.identity();
    var issues = diagnostics.Issues{};
    var result = (try mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(16).?, id, null, false, id, null, &issues, null, null, null)).?;
    defer result.deinit();
    // Removed depth z = 1 + y/2 averages 2 over the 2 x 2 square.
    try std.testing.expectApproxEqAbs(@as(f64, 56 * 6), meshSignedVolume6(result), 1e-5);
    // The concave boundary leaves out a triangle of area 1 at mean y = 11/6.
    var concave = (try mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(20).?, id, null, false, id, null, &issues, null, null, null)).?;
    defer concave.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 64 - 8 + 23.0 / 12.0), meshSignedVolume6(concave) / 6, 1e-5);
    try std.testing.expect(!issues.incomplete());
    var scoped = (try mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(23).?, id, null, false, id, null, null, null, null, null)).?;
    defer scoped.deinit();
    try std.testing.expectApproxEqAbs(meshSignedVolume6(result), meshSignedVolume6(scoped), 1e-5);
    var clipped = (try mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(22).?, id, null, false, id, null, null, null, null, null)).?;
    defer clipped.deinit();
    try std.testing.expectApproxEqAbs(meshSignedVolume6(result), meshSignedVolume6(clipped), 1e-5);
}

test "adjacent bounded roof cuts preserve a doorway through a thin wall" {
    const a = std.testing.allocator;
    const source = step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCDIRECTION((0.,0.,1.));",
        "#4=IFCCARTESIANPOINT((0.85,0.));",
        "#5=IFCAXIS2PLACEMENT2D(#4,$);",
        "#6=IFCRECTANGLEPROFILEDEF(.AREA.,$,#5,1.7,0.125);",
        "#7=IFCEXTRUDEDAREASOLID(#6,#2,#3,4.25360372736966);",
        "#8=IFCLOCALPLACEMENT($,#2);",
        "#9=IFCCARTESIANPOINT((1.075,0.45));",
        "#10=IFCAXIS2PLACEMENT2D(#9,$);",
        "#11=IFCRECTANGLEPROFILEDEF(.AREA.,$,#10,2.15,0.9);",
        "#12=IFCCARTESIANPOINT((0.585,-0.0625,0.));",
        "#13=IFCAXIS2PLACEMENT3D(#12,#20,#3);",
        "#14=IFCEXTRUDEDAREASOLID(#11,#13,#3,0.125);",
        "#15=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#14));",
        "#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));",
        "#17=IFCWALL('w',$,$,$,$,#8,$,$,$);",
        "#18=IFCOPENINGELEMENT('o',$,$,$,$,#8,#16,$,$);",
        "#19=IFCRELVOIDSELEMENT('r',$,$,$,#17,#18);",
        "#20=IFCDIRECTION((0.,1.,0.));",
        "#21=IFCCARTESIANPOINT((0.,-0.0625,4.23380567232909));",
        "#22=IFCDIRECTION((0.,0.156434465040231,-0.987688340595138));",
        "#23=IFCDIRECTION((1.,0.,0.));",
        "#24=IFCAXIS2PLACEMENT3D(#21,#22,#23);",
        "#25=IFCPLANE(#24);",
        "#26=IFCAXIS2PLACEMENT3D(#21,$,$);",
        "#27=IFCCARTESIANPOINT((0.,0.));",
        "#28=IFCCARTESIANPOINT((0.2,0.));",
        "#29=IFCCARTESIANPOINT((0.2,0.125));",
        "#30=IFCCARTESIANPOINT((0.,0.125));",
        "#31=IFCPOLYLINE((#27,#28,#29,#30,#27));",
        "#32=IFCPOLYGONALBOUNDEDHALFSPACE(#25,.T.,#26,#31);",
        "#33=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#7,#32);",
        "#34=IFCCARTESIANPOINT((1.7,0.));",
        "#35=IFCCARTESIANPOINT((1.7,0.125));",
        "#36=IFCPOLYLINE((#28,#34,#35,#29,#28));",
        "#37=IFCPOLYGONALBOUNDEDHALFSPACE(#25,.T.,#26,#36);",
        "#38=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#33,#37);",
    });
    var file = try parser.parseBytes(a, source, "roof.ifc");
    defer file.deinit();
    var openings = try void_graph_mod.buildOpeningsIndex(&file, a);
    defer void_graph_mod.deinitOpeningsIndex(&openings, a);
    const id = mapping_mod.Mat4.identity();
    var issues = diagnostics.Issues{};
    var wall = (try mapBodyItemMeshUncached(a, &openings, &file, a, file.byId(38).?, id, file.byId(17).?, true, id, null, &issues, null, null, null)).?;
    defer wall.deinit();
    try std.testing.expect(!issues.incomplete());
    const height = (4.23380567232909 + 4.25360372736966) / 2.0;
    try std.testing.expectApproxEqAbs(@as(f64, (1.7 * height - 0.9 * 2.15) * 0.125), meshSignedVolume6(wall) / 6, 1e-6);
}

test "polygonal clipping results cut solids, walls with openings and mapped walls" {
    const a = std.testing.allocator;
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        // Wall 4 x 1 x 3 with a 1 x 1 opening through its thickness.
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCDIRECTION((0.,0.,1.));",
        "#4=IFCCARTESIANPOINT((2.,0.5));",
        "#5=IFCAXIS2PLACEMENT2D(#4,$);",
        "#6=IFCRECTANGLEPROFILEDEF(.AREA.,$,#5,4.,1.);",
        "#7=IFCEXTRUDEDAREASOLID(#6,#2,#3,3.);",
        "#8=IFCLOCALPLACEMENT($,#2);",
        "#9=IFCCARTESIANPOINT((1.5,0.5));",
        "#10=IFCAXIS2PLACEMENT2D(#9,$);",
        "#11=IFCRECTANGLEPROFILEDEF(.AREA.,$,#10,1.,2.);",
        "#12=IFCCARTESIANPOINT((0.,0.,0.75));",
        "#13=IFCAXIS2PLACEMENT3D(#12,$,$);",
        "#14=IFCEXTRUDEDAREASOLID(#11,#13,#3,1.);",
        "#15=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#14));",
        "#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));",
        "#17=IFCWALL('w',$,$,$,$,#8,$,$,$);",
        "#18=IFCOPENINGELEMENT('o',$,$,$,$,#8,#16,$,$);",
        "#19=IFCRELVOIDSELEMENT('r',$,$,$,#17,#18);",
        // Above z = 2 + x/2 where x < 2, then above z = 2 inside an L where x > 2.
        "#20=IFCCARTESIANPOINT((0.,0.,2.));",
        "#21=IFCDIRECTION((-1.,0.,2.));",
        "#22=IFCDIRECTION((2.,0.,1.));",
        "#23=IFCAXIS2PLACEMENT3D(#20,#21,#22);",
        "#24=IFCPLANE(#23);",
        "#25=IFCAXIS2PLACEMENT3D(#20,$,$);",
        "#26=IFCPLANE(#25);",
        "#30=IFCCARTESIANPOINT((0.,0.));",
        "#31=IFCCARTESIANPOINT((2.,0.));",
        "#32=IFCCARTESIANPOINT((2.,1.));",
        "#33=IFCCARTESIANPOINT((0.,1.));",
        "#34=IFCPOLYLINE((#30,#31,#32,#33,#30));",
        "#35=IFCPOLYGONALBOUNDEDHALFSPACE(#24,.F.,#2,#34);",
        "#36=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#7,#35);",
        "#40=IFCCARTESIANPOINT((4.,0.));",
        "#41=IFCCARTESIANPOINT((4.,1.));",
        "#42=IFCCARTESIANPOINT((3.,1.));",
        "#43=IFCCARTESIANPOINT((3.,0.5));",
        "#44=IFCCARTESIANPOINT((2.,0.5));",
        "#45=IFCPOLYLINE((#31,#40,#41,#42,#43,#44,#31));",
        "#46=IFCPOLYGONALBOUNDEDHALFSPACE(#26,.F.,#2,#45);",
        "#47=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#36,#46);",
        // A boundary that crosses itself, and a surface that is not a plane.
        "#50=IFCPOLYLINE((#30,#32,#31,#33,#30));",
        "#51=IFCPOLYGONALBOUNDEDHALFSPACE(#26,.F.,#2,#50);",
        "#52=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#7,#51);",
        "#53=IFCCYLINDRICALSURFACE(#2,1.);",
        "#54=IFCPOLYGONALBOUNDEDHALFSPACE(#53,.F.,#2,#34);",
        "#55=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#7,#54);",
        // An open boundary, one with gaps, a missing agreement flag, and a
        // concave boundary with hundreds of points.
        "#60=IFCPOLYLINE((#30,#31,#32,#33));",
        "#61=IFCPOLYGONALBOUNDEDHALFSPACE(#26,.F.,#2,#60);",
        "#62=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#7,#61);",
        "#63=IFCPOLYLINE((#30,#31));",
        "#64=IFCPOLYLINE((#32,#33));",
        "#65=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#63);",
        "#66=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#64);",
        "#67=IFCCOMPOSITECURVE((#65,#66),.F.);",
        "#68=IFCPOLYGONALBOUNDEDHALFSPACE(#26,.F.,#2,#67);",
        "#69=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#7,#68);",
        "#70=IFCPOLYGONALBOUNDEDHALFSPACE(#26,$,#2,#34);",
        "#71=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#7,#70);",
        "#72=IFCCARTESIANPOINTLIST2D((" ++ comptime zigzag: {
            @setEvalBranchQuota(100_000);
            var points: []const u8 = "(0.,-1.)";
            for (0..300) |i| points = points ++ std.fmt.comptimePrint(",({d}.,{d}.)", .{ i, 1 + i % 2 });
            break :zigzag points;
        } ++ ",(299.,-1.),(0.,-1.)));",
        "#73=IFCINDEXEDPOLYCURVE(#72,$,$);",
        "#74=IFCPOLYGONALBOUNDEDHALFSPACE(#26,.F.,#2,#73);",
        "#75=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#7,#74);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(a, source, "clippings.ifc");
    defer file.deinit();
    var openings = try void_graph_mod.buildOpeningsIndex(&file, a);
    defer void_graph_mod.deinitOpeningsIndex(&openings, a);
    const id = mapping_mod.Mat4.identity();
    const wall = file.byId(17).?;
    // Use the same cuttable host to isolate the display-only handoff.
    // An opening must never cut a coarsened mesh, even without diagnostics.
    for ([_]bool{ true, false }) |report| {
        var met = [_]bool{false};
        var progress = void_graph_mod.Progress{ .met = &met };
        openings.getPtr(wall.id).?.progress = &progress;
        defer openings.getPtr(wall.id).?.progress = null;
        const item = file.byId(7).?;
        var issues: diagnostics.Issues = .{};
        const original = try mapBodyItemMeshWithBooleans(a, &openings, &file, a, item, id, wall, false, id, null, null, null, null, null);
        var gross = (try finishHostMesh(a, &openings, &file, wall, item, id, original, id, if (report) &issues else null, null, null, 123)).?;
        defer gross.deinit();
        try std.testing.expectApproxEqRel(@as(f64, 12), meshSignedVolume6(gross) / 6, 1e-6);
        try std.testing.expect(met[0] and !progress.cut);
        try std.testing.expectEqual(report, issues.retains(.opening_fallback, .resource_limit));
    }
    // Metres to millimetres, mirrored in x and moved.
    var mapped = id;
    mapped.m[0] = -1000;
    mapped.m[5] = 1000;
    mapped.m[10] = 1000;
    mapped.m[3] = 7000;
    for ([_]struct { mapping_mod.Mat4, f64 }{ .{ id, 1 }, .{ mapped, 1e9 } }) |case| {
        const transform, const scale = case;
        for ([_]struct { u64, bool, f64 }{
            .{ 36, false, 12 - 1 },
            .{ 47, false, 12 - 1 - 1.5 },
            .{ 36, true, 12 - 1 - 1 },
            .{ 47, true, 12 - 1 - 1 - 1.5 },
            .{ 75, false, 12 - 4 },
        }) |expected| {
            const item, const cut_openings, const volume = expected;
            // Openings are placed by the product, not by the mapping.
            if (cut_openings and scale != 1) continue;
            var issues = diagnostics.Issues{};
            var mesh = (try mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(item).?, transform, wall, cut_openings, id, null, &issues, null, null, null)).?;
            defer mesh.deinit();
            try std.testing.expectApproxEqRel(volume * scale, meshSignedVolume6(mesh) / 6, 1e-6);
            try std.testing.expect(!issues.incomplete());
        }
    }
    for ([_]u64{ 62, 69 }) |item| {
        // Drawn with the gaps closed, but reported.
        var issues = diagnostics.Issues{};
        var mesh = (try mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(item).?, id, wall, false, id, null, &issues, null, null, null)).?;
        defer mesh.deinit();
        try std.testing.expectApproxEqRel(@as(f64, 12 - 2), meshSignedVolume6(mesh) / 6, 1e-6);
        try std.testing.expect(issues.has(.invalid_geometry));
    }
    for ([_]struct { u64, anyerror }{ .{ 52, error.InvalidBoolean }, .{ 55, error.UnsupportedBooleanOperand }, .{ 71, error.InvalidBoolean } }) |case| {
        var issues = diagnostics.Issues{};
        try std.testing.expectError(case[1], mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(case[0]).?, id, wall, false, id, null, &issues, null, null, null));
    }
}

test "adaptive curved slab recenters its full-depth opening with the host" {
    const a = std.testing.allocator;
    const source = step_fixture.document("IFC4", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINT((194.48854,219.62223,-0.32));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCDIRECTION((0.,0.,1.));",
        "#4=IFCCIRCLEPROFILEDEF(.AREA.,$,$,2.1);",
        "#5=IFCEXTRUDEDAREASOLID(#4,#2,#3,0.47);",
        "#6=IFCSHAPEREPRESENTATION(#990003,'Body','SweptSolid',(#5));",
        "#7=IFCPRODUCTDEFINITIONSHAPE($,$,(#6));",
        "#8=IFCSLAB('slab',$,$,$,$,$,#7,$,.ROOF.);",
        "#9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.8);",
        "#10=IFCEXTRUDEDAREASOLID(#9,#2,#3,0.47);",
        "#11=IFCSHAPEREPRESENTATION(#990003,'Body','SweptSolid',(#10));",
        "#12=IFCPRODUCTDEFINITIONSHAPE($,$,(#11));",
        "#13=IFCOPENINGELEMENT('opening',$,$,$,$,$,#12,$,$);",
        "#14=IFCRELVOIDSELEMENT('void',$,$,$,#8,#13);",
    });
    var file = try parser.parseBytes(a, source, "curved-slab.ifc");
    defer file.deinit();
    var context = try PreparationContext.initWithQuality(a, &file, 0, .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35 });
    defer context.deinit();
    var markers: preparation_context_mod.SourceMarkers = .{ .allocator = a };
    defer markers.deinit();
    var measurements: absolute.Groups = .{ .allocator = a };
    defer measurements.values.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const groups = (try walkElementGroupedForRenderMeasured(&context, &file, arena.allocator(), a, file.byId(8).?, .{}, &markers, &measurements)).?;
    defer for (groups) |*group| group.mesh.deinit();
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    const n: f64 = @floatFromInt(try context.curve_quality.?.segments(2.1, std.math.tau, 3));
    const area = n * 2.1 * 2.1 * @sin(std.math.tau / n) / 2;
    try std.testing.expect(groups[0].projected_openings);
    try std.testing.expectApproxEqAbs((area - 0.8) * 0.47, signedVolume(groups[0].mesh), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f64, 194.48854), groups[0].map_transform.m[3], 0.001);
}

test "a duplicate bottom recess accepts edge subdivisions but never a notch" {
    const a = std.testing.allocator;
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,2.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCDIRECTION((0.,0.,-1.));",
        "#4=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,6.,4.);",
        "#5=IFCEXTRUDEDAREASOLID(#4,#2,#3,2.);",
        "#6=IFCCARTESIANPOINT((0.,0.,0.5));",
        "#7=IFCDIRECTION((1.,0.,0.));",
        "#8=IFCAXIS2PLACEMENT3D(#6,#3,#7);",
        "#9=IFCPLANE(#8);",
        "#10=IFCCARTESIANPOINT((-1.,-1.));",
        "#11=IFCCARTESIANPOINT((1.,-1.));",
        "#12=IFCCARTESIANPOINT((1.,1.));",
        "#13=IFCCARTESIANPOINT((-1.,1.));",
        "#14=IFCCARTESIANPOINT((0.,-1.));",
        "#15=IFCPOLYLINE((#10,#14,#11,#12,#13,#10));",
        "#16=IFCPOLYGONALBOUNDEDHALFSPACE(#9,.F.,#2,#15);",
        "#17=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#5,#16);",
        "#18=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);",
        "#19=IFCAXIS2PLACEMENT3D(#6,$,$);",
        "#20=IFCEXTRUDEDAREASOLID(#18,#19,#3,0.5);",
        "#21=IFCBOOLEANRESULT(.DIFFERENCE.,#17,#20);",
        "#22=IFCCARTESIANPOINT((0.,-0.9));",
        "#23=IFCPOLYLINE((#10,#22,#11,#12,#13,#10));",
        "#24=IFCPOLYGONALBOUNDEDHALFSPACE(#9,.F.,#2,#23);",
        "#25=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#5,#24);",
        "#26=IFCBOOLEANRESULT(.DIFFERENCE.,#25,#20);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(a, source, "recess.ifc");
    defer file.deinit();
    const id = mapping_mod.Mat4.identity();
    var result = (try localSweep(a, a, &file, file.byId(21).?, null, null, id, &.empty)).?;
    defer result.mesh.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 46), meshSignedVolume6(result.mesh) / 6, 1e-6);
    try std.testing.expect(try localSweep(a, a, &file, file.byId(26).?, null, null, id, &.empty) == null);
}

test "tiled cuts on a horizontal beam can trim the opposite end" {
    const a = std.testing.allocator;
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCDIRECTION((1.,0.,0.));",
        "#3=IFCDIRECTION((0.,0.,1.));",
        "#4=IFCAXIS2PLACEMENT3D(#1,#2,#3);",
        "#5=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);",
        "#6=IFCEXTRUDEDAREASOLID(#5,#4,#3,5.);",
        "#7=IFCCARTESIANPOINT((4.,0.,0.));",
        "#8=IFCAXIS2PLACEMENT3D(#7,#2,#3);",
        "#9=IFCPLANE(#8);",
        "#10=IFCCARTESIANPOINT((-1.,-1.));",
        "#11=IFCCARTESIANPOINT((1.,-1.));",
        "#12=IFCCARTESIANPOINT((1.,1.));",
        "#13=IFCCARTESIANPOINT((-1.,1.));",
        "#14=IFCCARTESIANPOINT((0.,-1.));",
        "#15=IFCCARTESIANPOINT((0.,1.));",
        "#16=IFCPOLYLINE((#10,#14,#15,#13,#10));",
        "#17=IFCPOLYLINE((#14,#11,#12,#15,#14));",
        "#18=IFCPOLYGONALBOUNDEDHALFSPACE(#9,.F.,#4,#16);",
        "#19=IFCPOLYGONALBOUNDEDHALFSPACE(#9,.F.,#4,#17);",
        "#20=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#6,#18);",
        "#21=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#20,#19);",
        "#22=IFCCARTESIANPOINT((0.25,0.,0.));",
        "#23=IFCDIRECTION((1.,0.1,0.));",
        "#24=IFCAXIS2PLACEMENT3D(#22,#23,#3);",
        "#25=IFCPLANE(#24);",
        "#26=IFCHALFSPACESOLID(#25,.T.);",
        "#27=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#21,#26);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(a, source, "beam.ifc");
    defer file.deinit();
    const id = mapping_mod.Mat4.identity();
    var mesh = (try mapBodyItemMeshWithBooleans(a, &.empty, &file, a, file.byId(27).?, id, null, false, id, null, null, null, null, null)).?;
    defer mesh.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 15), meshSignedVolume6(mesh) / 6, 1e-6);
    // The seam between the two cuts is not an edge of the result.
    try std.testing.expectEqual(12, mesh.nt);
}

test "polygonal clipping boundary follows trimmed lines and conic arcs" {
    const a = std.testing.allocator;
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCBLOCK(#2,10.,10.,2.);",
        "#4=IFCCARTESIANPOINT((0.,0.,1.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#6=IFCPLANE(#5);",
        // Upper half of a 4 x 2 ellipse or of a circle of radius 2 around (5,5).
        "#7=IFCCARTESIANPOINT((5.,5.));",
        "#8=IFCAXIS2PLACEMENT2D(#7,$);",
        "#9=IFCELLIPSE(#8,4.,2.);",
        "#10=IFCTRIMMEDCURVE(#9,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(3.141592653589793)),.T.,.PARAMETER.);",
        "#11=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#10);",
        "#12=IFCCARTESIANPOINT((1.,5.));",
        "#13=IFCCARTESIANPOINT((9.,5.));",
        "#14=IFCPOLYLINE((#12,#13));",
        "#15=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#14);",
        "#16=IFCCOMPOSITECURVE((#11,#15),.F.);",
        "#17=IFCPOLYGONALBOUNDEDHALFSPACE(#6,.F.,#2,#16);",
        "#18=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#3,#17);",
        "#20=IFCCIRCLE(#8,2.);",
        "#21=IFCTRIMMEDCURVE(#20,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(3.141592653589793)),.T.,.PARAMETER.);",
        "#22=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#21);",
        "#23=IFCCARTESIANPOINT((3.,5.));",
        "#24=IFCCARTESIANPOINT((7.,5.));",
        "#25=IFCPOLYLINE((#23,#24));",
        "#26=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#25);",
        "#27=IFCCOMPOSITECURVE((#22,#26),.F.);",
        "#28=IFCPOLYGONALBOUNDEDHALFSPACE(#6,.F.,#2,#27);",
        "#29=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#3,#28);",
        // Replace the ellipse's closing chord with equivalent trimmed lines.
        "#30=IFCDIRECTION((3.,0.));",
        "#31=IFCVECTOR(#30,2.);",
        "#32=IFCLINE(#7,#31);",
        "#33=IFCTRIMMEDCURVE(#32,(IFCPARAMETERVALUE(2.)),(IFCPARAMETERVALUE(-2.)),.F.,.PARAMETER.);",
        "#34=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.F.,#33);",
        "#35=IFCCOMPOSITECURVE((#11,#34),.F.);",
        "#36=IFCPOLYGONALBOUNDEDHALFSPACE(#6,.F.,#2,#35);",
        "#37=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#3,#36);",
        "#38=IFCTRIMMEDCURVE(#32,(#12),(#13),.T.,.CARTESIAN.);",
        "#39=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#38);",
        "#40=IFCCOMPOSITECURVE((#11,#39),.F.);",
        "#41=IFCPOLYGONALBOUNDEDHALFSPACE(#6,.F.,#2,#40);",
        "#42=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#3,#41);",
        "#43=IFCCARTESIANPOINT((9.,6.));",
        "#44=IFCTRIMMEDCURVE(#32,(#12),(#43),.T.,.CARTESIAN.);",
        "#45=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#44);",
        "#46=IFCCOMPOSITECURVE((#11,#45),.F.);",
        "#47=IFCPOLYGONALBOUNDEDHALFSPACE(#6,.F.,#2,#46);",
    });
    var file = try @import("../parser/parser.zig").parseBytes(a, source, "arcs.ifc");
    defer file.deinit();
    const openings: void_graph_mod.OpeningsIndex = .empty;
    const id = mapping_mod.Mat4.identity();
    try std.testing.expectError(error.MalformedGeometry, mapping_mod.mapHalfSpaceBoundary(&file, a, file.byId(47).?, null, null));
    for ([_]struct { u64, f64 }{ .{ 18, 4 * std.math.pi }, .{ 29, 2 * std.math.pi }, .{ 37, 4 * std.math.pi }, .{ 42, 4 * std.math.pi } }) |case| {
        var issues = diagnostics.Issues{};
        var mesh = (try mapBodyItemMeshWithBooleans(a, &openings, &file, a, file.byId(case[0]).?, id, null, false, id, null, &issues, null, null, null)).?;
        defer mesh.deinit();
        // The removed half disc is one deep; sampled arcs lose under 1 % of it.
        try std.testing.expect(!issues.incomplete());
        const removed = 200 - meshSignedVolume6(mesh) / 6;
        try std.testing.expect(removed < case[1] + 1e-4 and removed > 0.99 * case[1]);
    }
}

test "model precision cannot restore a collapsed generated turn" {
    const points = [_]taxonomy_mod.Point3{ .{ 0, 1, 0 }, .{ 1, 1 + 1e-9, 0 }, .{ 2, 1, 0 }, .{ 2, 2, 0 }, .{ 0, 2, 0 } };
    try std.testing.expectError(error.IncompleteGeometry, checkExtrudeCoordinatesWithPrecision(std.testing.allocator, &points, .{ 0, 0, 1 }, 1, 1e-5, null, &.{ .conic = true, .tolerance = 0.0005 }));
}

test "distant solid occurrences reuse one local master with distinct transforms" {
    const a = std.testing.allocator;
    const source = step_fixture.document("IFC4", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINT((412345.678,212345.678,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCDIRECTION((0.,0.,1.));",
        "#4=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.);",
        "#5=IFCEXTRUDEDAREASOLID(#4,#2,#3,3.);",
        "#6=IFCSHAPEREPRESENTATION(#990003,'Body','SweptSolid',(#5));",
        "#7=IFCREPRESENTATIONMAP(#990002,#6);",
        "#8=IFCDIRECTION((0.,1.,0.));",
        "#9=IFCDIRECTION((-1.,0.,0.));",
        "#10=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#990001,1.,$);",
        "#11=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#8,#9,#990001,1.,$);",
        "#12=IFCMAPPEDITEM(#7,#10);",
        "#13=IFCMAPPEDITEM(#7,#11);",
        "#14=IFCSHAPEREPRESENTATION(#990003,'Body','MappedRepresentation',(#12,#13));",
        "#15=IFCPRODUCTDEFINITIONSHAPE($,$,(#14));",
        "#16=IFCBUILDINGELEMENTPROXY('mapped',$,$,$,$,$,#15,$,$);",
    });
    var file = try parser.parseBytes(a, source, "distant-map.ifc");
    defer file.deinit();
    var context = try PreparationContext.init(a, &file);
    defer context.deinit();
    var markers: preparation_context_mod.SourceMarkers = .{ .allocator = a };
    defer markers.deinit();
    var measurements: absolute.Groups = .{ .allocator = a };
    defer measurements.values.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const groups = (try walkElementGroupedForRenderMeasured(&context, &file, arena.allocator(), a, file.byId(16).?, .{}, &markers, &measurements)).?;
    defer for (groups) |*group| group.mesh.deinit();
    try std.testing.expectEqual(@as(usize, 2), groups.len);
    try std.testing.expectEqual(@as(usize, 1), context.map_meshes.misses);
    try std.testing.expectEqual(@as(usize, 1), context.map_meshes.hits);
    for (groups) |group| {
        try std.testing.expectEqual(@as(?u64, 7), group.representation_map_id);
        try std.testing.expect(!group.map_transform_baked);
        try std.testing.expectApproxEqAbs(@as(f64, 6), signedVolume(group.mesh), 1e-6);
        for (group.mesh.verts) |v| try std.testing.expect(@abs(v) <= 3);
    }
    const point = taxonomy_mod.Point3{ 1, 0, 0 };
    const first = groups[0].map_transform.transformPoint(point);
    const second = groups[1].map_transform.transformPoint(point);
    try std.testing.expectApproxEqAbs(@as(f64, 412346.678), first[0], 1e-8);
    try std.testing.expectApproxEqAbs(@as(f64, -212345.678), second[0], 1e-8);
    try std.testing.expectApproxEqAbs(first[0], second[1], 1e-8);
}

test "exhausted advanced brep coarsening preserves culprit sub-id in best-effort report" {
    const a = std.testing.allocator;
    const source = step_fixture.document("IFC4", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCDIRECTION((0.,0.,1.));",
        "#3=IFCDIRECTION((1.,0.,0.));",
        "#4=IFCAXIS2PLACEMENT3D(#1,#2,#3);",
        "#5=IFCCARTESIANPOINT((1.,0.,0.));",
        "#6=IFCVERTEXPOINT(#5);",
        "#7=IFCCIRCLE(#4,1.);",
        "#8=IFCEDGECURVE(#6,#6,#7,.T.);",
        "#9=IFCORIENTEDEDGE(*,*,#8,.T.);",
        "#10=IFCEDGELOOP((#9));",
        "#11=IFCFACEOUTERBOUND(#10,.T.);",
        "#12=IFCSPHERICALSURFACE(#4,1.);",
        "#13=IFCADVANCEDFACE((#11),#12,.T.);",
        "#14=IFCDIRECTION((0.,0.,-1.));",
        "#15=IFCAXIS2PLACEMENT3D(#1,#14,#3);",
        "#16=IFCPLANE(#15);",
        "#17=IFCORIENTEDEDGE(*,*,#8,.F.);",
        "#18=IFCEDGELOOP((#17));",
        "#19=IFCFACEOUTERBOUND(#18,.T.);",
        "#20=IFCADVANCEDFACE((#19),#16,.T.);",
        "#21=IFCCLOSEDSHELL((#13,#20));",
        "#22=IFCADVANCEDBREP(#21);",
        "#23=IFCSHAPEREPRESENTATION(#990003,'Body','AdvancedBrep',(#22));",
        "#24=IFCPRODUCTDEFINITIONSHAPE($,$,(#23));",
        "#25=IFCBUILDINGELEMENTPROXY('dome',$,$,$,$,$,#24,$,$);",
    });
    var file = try parser.parseBytes(a, source, "dome-culprit.ifc");
    defer file.deinit();
    var context = try PreparationContext.init(a, &file);
    defer context.deinit();
    context.curve_quality = .{ .chord_error = 1e-3, .max_angle = 0.35, .max_segments = 3 };
    var records: [8]diagnostics.Record = undefined;
    var report = diagnostics.Report{ .mode = .best_effort, .records = &records };
    const groups = try walkElementGrouped(&context, &file, a, file.byId(25).?, .{ .diagnostics = &report }, false);
    try std.testing.expectEqual(@as(?[]ItemMesh, null), groups);
    try std.testing.expectEqual(@as(usize, 1), report.details().len);
    const rec = report.details()[0];
    try std.testing.expectEqual(diagnostics.Reason.resource_limit, rec.reason);
    try std.testing.expectEqual(diagnostics.Detail.resource_limit, rec.detail);
    try std.testing.expectEqual(@as(u64, 7), rec.sub_id);
}

test "cached resource failures preserve culprit sub-id after an unreported lookup" {
    const a = std.testing.allocator;
    const source = step_fixture.document("IFC4", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCDIRECTION((0.,0.,1.));",
        "#3=IFCDIRECTION((1.,0.,0.));",
        "#4=IFCAXIS2PLACEMENT3D(#1,#2,#3);",
        "#5=IFCCARTESIANPOINT((1.,0.,0.));",
        "#6=IFCVERTEXPOINT(#5);",
        "#7=IFCCIRCLE(#4,1.);",
        "#8=IFCEDGECURVE(#6,#6,#7,.T.);",
        "#9=IFCORIENTEDEDGE(*,*,#8,.T.);",
        "#10=IFCEDGELOOP((#9));",
        "#11=IFCFACEOUTERBOUND(#10,.T.);",
        "#12=IFCSPHERICALSURFACE(#4,1.);",
        "#13=IFCADVANCEDFACE((#11),#12,.T.);",
        "#14=IFCDIRECTION((0.,0.,-1.));",
        "#15=IFCAXIS2PLACEMENT3D(#1,#14,#3);",
        "#16=IFCPLANE(#15);",
        "#17=IFCORIENTEDEDGE(*,*,#8,.F.);",
        "#18=IFCEDGELOOP((#17));",
        "#19=IFCFACEOUTERBOUND(#18,.T.);",
        "#20=IFCADVANCEDFACE((#19),#16,.T.);",
        "#21=IFCCLOSEDSHELL((#13,#20));",
        "#22=IFCADVANCEDBREP(#21);",
        "#23=IFCSHAPEREPRESENTATION(#990003,'Body','AdvancedBrep',(#22));",
        "#24=IFCREPRESENTATIONMAP(#4,#23);",
        "#25=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);",
        "#26=IFCMAPPEDITEM(#24,#25);",
        "#27=IFCSHAPEREPRESENTATION(#990003,'Body','MappedRepresentation',(#26));",
        "#28=IFCPRODUCTDEFINITIONSHAPE($,$,(#27));",
        "#29=IFCBUILDINGELEMENTPROXY('dome-a',$,$,$,$,$,#28,$,$);",
        "#30=IFCMAPPEDITEM(#24,#25);",
        "#31=IFCSHAPEREPRESENTATION(#990003,'Body','MappedRepresentation',(#30));",
        "#32=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));",
        "#33=IFCBUILDINGELEMENTPROXY('dome-b',$,$,$,$,$,#32,$,$);",
    });
    var file = try parser.parseBytes(a, source, "dome-cached-culprit.ifc");
    defer file.deinit();
    var context = try PreparationContext.init(a, &file);
    defer context.deinit();
    context.curve_quality = .{ .chord_error = 1e-3, .max_angle = 0.35, .max_segments = 3 };
    // First product walks without diagnostics, populating an unreported negative cache entry.
    try std.testing.expectError(error.GeometryTooLarge, walkElementGrouped(&context, &file, a, file.byId(29).?, .{}, false));
    // Second product shares the same representation map and preparation context with diagnostics.
    var records: [8]diagnostics.Record = undefined;
    var report = diagnostics.Report{ .mode = .best_effort, .records = &records };
    const groups = try walkElementGrouped(&context, &file, a, file.byId(33).?, .{ .diagnostics = &report }, false);
    try std.testing.expectEqual(@as(?[]ItemMesh, null), groups);
    try std.testing.expectEqual(@as(usize, 1), report.details().len);
    const rec = report.details()[0];
    try std.testing.expectEqual(diagnostics.Reason.resource_limit, rec.reason);
    try std.testing.expectEqual(diagnostics.Detail.resource_limit, rec.detail);
    try std.testing.expectEqual(@as(u64, 7), rec.sub_id);
}

test "mapped CSG primitives and IfcCsgSolid certify a shared master mesh" {
    const a = std.testing.allocator;
    const solid_defs = [_][]const u8{
        "#11=IFCSPHERE(#4,0.055);",
        "#11=IFCRIGHTCIRCULARCYLINDER(#4,0.12,0.055);",
        "#11=IFCRIGHTCIRCULARCONE(#4,0.12,0.055);",
        "#11=IFCBLOCK(#4,0.055,0.055,0.12);",
        "#11=IFCRECTANGULARPYRAMID(#4,0.055,0.055,0.12);",
        "#10=IFCSPHERE(#4,0.055);#11=IFCCSGSOLID(#10);",
    };
    const angles = [_]f64{ 0.8, 0.35, 0.1 };
    for (solid_defs) |solid_def| {
        const source = try std.fmt.allocPrint(a,
            \\ISO-10303-21;
            \\HEADER;
            \\FILE_DESCRIPTION((''),'2;1');
            \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
            \\FILE_SCHEMA(('IFC4'));
            \\ENDSEC;
            \\DATA;
            \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
            \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
            \\#3=IFCUNITASSIGNMENT((#5));
            \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
            \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
            \\#6=IFCCARTESIANPOINT((0.,0.,0.));
            \\{s}
            \\#12=IFCSHAPEREPRESENTATION(#2,'Body','SolidModel',(#11));
            \\#13=IFCREPRESENTATIONMAP(#4,#12);
            \\#14=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#6,$,$);
            \\#15=IFCMAPPEDITEM(#13,#14);
            \\#16=IFCSHAPEREPRESENTATION(#2,'Body','MappedRepresentation',(#15));
            \\#17=IFCPRODUCTDEFINITIONSHAPE($,$,(#16));
            \\#20=IFCCARTESIANPOINT((1.,0.,0.));
            \\#21=IFCAXIS2PLACEMENT3D(#20,$,$);
            \\#22=IFCLOCALPLACEMENT($,#21);
            \\#23=IFCMECHANICALFASTENER('0000000000000000000023',$,'A',$,$,#22,#17,$,$,$,.BOLT.);
            \\#24=IFCCARTESIANPOINT((2.,0.,0.));
            \\#25=IFCAXIS2PLACEMENT3D(#24,$,$);
            \\#26=IFCLOCALPLACEMENT($,#25);
            \\#27=IFCMECHANICALFASTENER('0000000000000000000027',$,'B',$,$,#26,#17,$,$,$,.BOLT.);
            \\#28=IFCCARTESIANPOINT((3.,0.,0.));
            \\#29=IFCAXIS2PLACEMENT3D(#28,$,$);
            \\#30=IFCLOCALPLACEMENT($,#29);
            \\#31=IFCMECHANICALFASTENER('0000000000000000000031',$,'C',$,$,#30,#17,$,$,$,.BOLT.);
            \\ENDSEC;
            \\END-ISO-10303-21;
        , .{solid_def});
        defer a.free(source);
        var file = try parser.parseBytes(a, source, "csg-prim-map.ifc");
        defer file.deinit();
        for (angles) |angle| {
            var context = try PreparationContext.initWithQuality(a, &file, mesh_cache_mod.defaultBudgetBytes, .{ .chord_error_metres = 0.01, .max_angle_radians = angle });
            defer context.deinit();
            context.map_meshes.disabled.store(false, .release);
            context.map_meshes.borrow_identity_masters = true;
            for ([_]u64{ 23, 27, 31 }) |pid| {
                const groups = (try walkElementGroupedForRender(&context, &file, a, a, file.byId(pid).?, .{})).?;
                defer {
                    for (groups) |*g| g.mesh.deinit();
                    a.free(groups);
                }
                try std.testing.expectEqual(@as(usize, 1), groups.len);
                try std.testing.expectEqual(@as(?u64, 13), groups[0].representation_map_id);
                try std.testing.expect(!groups[0].map_transform_baked);
                try std.testing.expect(groups[0].mesh.nt > 0);
            }
            try std.testing.expectEqual(@as(usize, 1), context.map_meshes.misses);
            try std.testing.expectEqual(@as(usize, 2), context.map_meshes.hits);
        }
    }

    // Negative controls: degenerate dimension and precision-collapsed far offset decline certification.
    const bad_source = step_fixture.document("IFC4", &.{
        test_model_context,
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCSPHERE(#2,0.);",
        "#4=IFCBLOCK(#2,-1.,1.,1.);",
        "#5=IFCCARTESIANPOINT((1.E12,0.,0.));",
        "#6=IFCAXIS2PLACEMENT3D(#5,$,$);",
        "#7=IFCSPHERE(#6,0.055);",
    });
    var bad_file = try parser.parseBytes(a, bad_source, "csg-prim-bad.ifc");
    defer bad_file.deinit();
    try std.testing.expectEqual(@as(?f64, null), try sourceGeometryFeature(&bad_file, a, bad_file.byId(3).?, mapping_mod.Mat4.identity(), null, false));
    try std.testing.expectEqual(@as(?f64, null), try sourceGeometryFeature(&bad_file, a, bad_file.byId(4).?, mapping_mod.Mat4.identity(), null, false));
    // Extreme offset (1e12) fails f64 rounding bound in cacheMasterFeature.
    const openings: void_graph_mod.OpeningsIndex = .empty;
    var used_origin: ?taxonomy_mod.Point3 = null;
    const far_master = try buildCacheMaster(&bad_file, a, a, bad_file.byId(7).?, null, null, null, null, &used_origin);
    _ = openings;
    try std.testing.expect(far_master == null);
}
