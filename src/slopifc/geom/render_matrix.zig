//! Shared scalar encoding for the actual ABI matrix and bounded cold preview.
const std = @import("std");
const vec = @import("vec.zig");
const Mat4 = @import("mapping.zig").Mat4;
const rounding = @import("render_rounding.zig");

pub inline fn component(matrix: Mat4, row: usize, column: usize, unit_scale: f64, reference: [3]f64, origin_offset: ?[3]f64) f64 {
    const value = matrix.m[row * 4 + column];
    if (column != 3 or row >= 3) return value;
    return if (origin_offset) |offset|
        (value - reference[row]) * unit_scale - offset[row]
    else
        value * unit_scale;
}

/// Placement only: local completed f32 geometry is the reference. Callers must
/// establish exact group-to-upload correspondence; this is not source/CSG error.
pub fn placementAccurate(vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, nominal: Mat4, serialized: []const f32, unit_scale: f64, origin: [3]f64, precision: f64) error{GeometryTooLarge}!bool {
    return @import("faceted_error.zig").final(vertices, stride, count, .{ 0, 0, 0 }, nominal, serialized, unit_scale, origin, precision) and
        try preservesBaselineClosedSupport(vertices, stride, vertices, stride, count, indices, vertex_offset, nominal, serialized);
}

/// Positive SI casting must not merge distinct completed mesh positions.
/// Coincident source positions (e.g. split normal vertices) remain valid.
pub fn preservesCoordinateSeparation(allocator: std.mem.Allocator, source: []const f32, output: []const f32, stride: usize, count: usize) error{OutOfMemory}!bool {
    if ((stride != 3 and stride != 6) or count > source.len / 3 or count > output.len / stride) return false;
    var positions: std.AutoHashMapUnmanaged([3]u32, [3]f32) = .empty;
    defer positions.deinit(allocator);
    for (0..count) |i| {
        var key: [3]u32 = undefined;
        const point: [3]f32 = source[3 * i ..][0..3].*;
        for (0..3) |axis| {
            const a = point[axis];
            const b = output[stride * i + axis];
            if (!std.math.isFinite(a) or !std.math.isFinite(b)) return false;
            key[axis] = if (b == 0) 0 else @bitCast(b);
        }
        const entry = try positions.getOrPut(allocator, key);
        if (entry.found_existing) {
            if (!std.mem.eql(f32, &entry.value_ptr.*, &point)) return false;
        } else entry.value_ptr.* = point;
    }
    return true;
}

/// Exact signed permutation: each output row evaluates one signed input plus
/// translation. Restrict the scaled placement alternative to this bounded case.
pub fn signedAxis(matrix: Mat4) bool {
    var columns: u8 = 0;
    for (0..3) |row| {
        var active: ?usize = null;
        for (0..3) |column| {
            const value = matrix.m[4 * row + column];
            if (value == 0) continue;
            if (@abs(value) != 1 or active != null) return false;
            active = column;
        }
        const column = active orelse return false;
        const bit = @as(u8, 1) << @intCast(column);
        if (columns & bit != 0) return false;
        columns |= bit;
    }
    return matrix.m[12] == 0 and matrix.m[13] == 0 and matrix.m[14] == 0 and matrix.m[15] == 1;
}

/// Reference is the completed local f32 mesh, before SI upload, not authored
/// CSG. The caller binds identical transforms/indices and the upload residual.
/// Require a singleton render interval at every vertex: the support proof then
/// covers every supported association, contraction and DAZ/FTZ evaluation.
pub fn scaledAxisPlacementAccurate(vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, upload_error: [3]f64, nominal: Mat4, serialized: []const f32, unit_scale: f64, origin: [3]f64, precision: f64) error{GeometryTooLarge}!bool {
    if (!signedAxis(nominal) or serialized.len != 16 or (stride != 3 and stride != 6) or count > vertices.len / stride) return false;
    for (0..3) |row| for (0..3) |column| {
        if (serialized[4 * column + row] != nominal.m[4 * row + column]) return false;
    };
    if (!@import("faceted_error.zig").final(vertices, stride, count, upload_error, nominal, serialized, unit_scale, origin, precision)) return false;
    // Signed-axis check above guarantees each row has exactly one +-1 column.
    var active_col: [3]usize = undefined;
    var active_neg: [3]bool = undefined;
    for (0..3) |axis| {
        if (!std.math.isFinite(serialized[12 + axis])) return false;
        for (0..3) |col| {
            const v = serialized[4 * col + axis];
            if (v != 0) {
                active_col[axis] = col;
                active_neg[axis] = v < 0;
                break;
            }
        }
    }
    for (0..count) |i| {
        const base = i * stride;
        const p0 = vertices[base];
        const p1 = vertices[base + 1];
        const p2 = vertices[base + 2];
        if (!std.math.isFinite(p0) or !std.math.isFinite(p1) or !std.math.isFinite(p2)) return false;
        const point: [3]f32 = .{ p0, p1, p2 };
        inline for (0..3) |axis| {
            const c = point[active_col[axis]];
            const term = if (active_neg[axis]) -c else c;
            const interval = rounding.simpleRowInterval(term, serialized[12 + axis]) orelse return false;
            if (interval.low != interval.high) return false;
        }
    }
    return preservesBaselineClosedSupport(vertices, stride, vertices, stride, count, indices, vertex_offset, nominal, serialized);
}

pub fn roundedPoint(point: [3]f32, rounded: [12]f32) error{GeometryTooLarge}![3]f64 {
    @setFloatMode(.strict);
    const V = @Vector(3, f32);
    const actual = @as(V, .{ rounded[0], rounded[4], rounded[8] }) * @as(V, @splat(point[0])) +
        @as(V, .{ rounded[1], rounded[5], rounded[9] }) * @as(V, @splat(point[1])) +
        @as(V, .{ rounded[2], rounded[6], rounded[10] }) * @as(V, @splat(point[2])) +
        @as(V, .{ rounded[3], rounded[7], rounded[11] });
    if (!@reduce(.And, @abs(actual) < @as(V, @splat(std.math.inf(f32))))) return error.GeometryTooLarge;
    return @as(@Vector(3, f64), @floatCast(actual));
}

// Necessary support/volume in the same canonical f32 evaluation as the
// existing render check. This is not an all-orders topology certificate;
// absolute.final separately bounds positional error for every supported order.
pub fn renderedSupport(vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, serialized: []const f32, closed: bool) error{GeometryTooLarge}!bool {
    return renderedSupportImpl(false, vertices, indices, stride, vertex_offset, count, serialized, closed);
}

/// Prepared open geometry only: the caller has validated every index and
/// proved finite evaluation of these immutable fields/matrix with absolute.final.
/// This is neither a generic mesh/cache assertion nor a closed-volume proof.
pub fn preparedOpenSupport(vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, serialized: []const f32) error{GeometryTooLarge}!bool {
    return renderedSupportImpl(true, vertices, indices, stride, vertex_offset, count, serialized, false);
}

fn renderedSupportImpl(comptime finish_open: bool, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, serialized: []const f32, closed: bool) error{GeometryTooLarge}!bool {
    if ((stride != 3 and stride != 6) or count == 0 or count > vertices.len / stride or indices.len == 0 or indices.len % 3 != 0 or serialized.len != 16) return false;
    var rounded: [12]f32 = undefined;
    for (0..3) |row| for (0..4) |column| {
        rounded[4 * row + column] = serialized[4 * column + row];
    };
    const origin = try roundedPoint(.{ vertices[0], vertices[1], vertices[2] }, rounded);
    var supported = false;
    var volume6: f64 = 0;
    var i: usize = 0;
    while (i < indices.len) : (i += 3) {
        var points: [3][3]f64 = undefined;
        for (0..3) |corner| {
            const index = indices[i + corner];
            if (index < vertex_offset or index - vertex_offset >= count) return false;
            const base = @as(usize, index - vertex_offset) * stride;
            points[corner] = try roundedPoint(.{ vertices[base], vertices[base + 1], vertices[base + 2] }, rounded);
        }
        const cross = vec.cross(vec.sub(points[1], points[0]), vec.sub(points[2], points[0]));
        supported = supported or cross[0] != 0 or cross[1] != 0 or cross[2] != 0;
        if (finish_open and supported) return true;
        if (closed) volume6 += vec.dot(vec.sub(points[0], origin), vec.cross(vec.sub(points[1], origin), vec.sub(points[2], origin)));
    }
    return supported and (!closed or (std.math.isFinite(volume6) and volume6 != 0));
}

/// Preserve every originally supported triangle through one actual conversion.
/// Serialized placements prove orientation over every supported evaluation order.
pub fn preservesPositiveSupport(source: []const f32, source_stride: usize, actual: []const f32, actual_stride: usize, count: usize, indices: []const u32, vertex_offset: u32, linear: Mat4, serialized: ?[]const f32) error{GeometryTooLarge}!bool {
    return preservesSupport(false, true, false, source, source_stride, actual, actual_stride, count, indices, vertex_offset, linear, serialized);
}

/// The same positive-support scan, with the existing actual closed-volume test.
pub fn preservesClosedSupport(source: []const f32, source_stride: usize, actual: []const f32, actual_stride: usize, count: usize, indices: []const u32, vertex_offset: u32, linear: Mat4, serialized: []const f32) error{GeometryTooLarge}!bool {
    return preservesSupport(true, true, false, source, source_stride, actual, actual_stride, count, indices, vertex_offset, linear, serialized);
}

pub const RenderLoss = struct {
    collapsed: u64 = 0,
    reversed: u64 = 0,
    large_collapsed: u64 = 0,
    damage_reversed: u64 = 0,
    large_reversed: u64 = 0,

    pub fn total(self: RenderLoss) u64 {
        return self.collapsed + self.reversed + self.large_collapsed + self.damage_reversed + self.large_reversed;
    }
};

pub const CanonicalLossBounds = struct {
    ready: bool = false,
    /// Minimum of `max(|nx|,|ny|,|nz|) / (|ux|+|uy|+|uz|+|vx|+|vy|+|vz|)` across
    /// all non-coincident triangles of an immutable uploaded geometry.
    min_n_over_l1: f64 = 0,
    /// Minimum of `|ux|+|uy|+|uz|+|vx|+|vy|+|vz|` across all non-coincident triangles.
    min_l1: f64 = 0,
};

/// Honesty check for geometry admitted by the original proof at P. An
/// inconclusive all-orders proof is never damage. Compare the completed source
/// triangle with canonical binary32 evaluation in the final selected frame.
/// No allocations, interval evaluation, or shared index/vertex mutation.
pub fn canonicalLoss(vertices: []const f32, stride: usize, indices: []const u32, vertex_offset: u32, linear: Mat4, serialized: []const f32, bounds: [6]f32, budget: f64) error{GeometryTooLarge}!RenderLoss {
    return canonicalLossCached(vertices, stride, indices, vertex_offset, linear, serialized, bounds, budget, null);
}

/// Same exact check as `canonicalLoss`, caching immutable per-geometry triangle
/// aspect lower bounds on the first scan so subsequent shared instances whose
/// instance transform satisfies the sufficient inequality prove zero loss in O(1).
pub fn canonicalLossCached(vertices: []const f32, stride: usize, indices: []const u32, vertex_offset: u32, linear: Mat4, serialized: []const f32, bounds: [6]f32, budget: f64, cache: ?*CanonicalLossBounds) error{GeometryTooLarge}!RenderLoss {
    // Keep signed-axis dispatch outside the triangle loop. The exact-area cold
    // path must not prevent specialization of the common isometry scan.
    if (signedAxis(linear)) return canonicalLossImpl(true, vertices, stride, indices, vertex_offset, linear, serialized, bounds, budget, cache);
    return canonicalLossImpl(false, vertices, stride, indices, vertex_offset, linear, serialized, bounds, budget, cache);
}

fn canonicalLossImpl(comptime axis_aligned: bool, vertices: []const f32, stride: usize, indices: []const u32, vertex_offset: u32, linear: Mat4, serialized: []const f32, bounds: [6]f32, budget: f64, cache: ?*CanonicalLossBounds) error{GeometryTooLarge}!RenderLoss {
    if (axis_aligned and canonicalEdgesExact(linear, serialized, bounds)) return .{};
    const x = linear.transformVec(.{ 1, 0, 0 });
    const y = linear.transformVec(.{ 0, 1, 0 });
    const z = linear.transformVec(.{ 0, 0, 1 });
    const cofactor = [3][3]f64{ vec.cross(y, z), vec.cross(z, x), vec.cross(x, y) };
    var edge_norm: f64 = 1 + 1e-12;
    var area_scale: f64 = 1;
    if (!axis_aligned) {
        edge_norm = 0;
        for (0..3) |column| edge_norm = rounding.maxF64(edge_norm, @abs(linear.m[column]) + @abs(linear.m[4 + column]) + @abs(linear.m[8 + column]));
        edge_norm *= 1 + 1e-12;
        var coefficient: f64 = 0;
        for ([_][3]f64{ x, y, z }) |column| for (column) |q| {
            coefficient = rounding.maxF64(coefficient, @abs(q));
        };
        const det = vec.dot(x, cofactor[0]);
        const det_error = 128 * std.math.floatEps(f64) * coefficient * coefficient * coefficient + 64 * std.math.floatTrueMin(f64);
        // C^-1 = M^T / det(M): |C*n|inf >= |n|inf * |det(M)| / ||M||1.
        // Bound determinant roundoff downwards once; singular/uncertain cases
        // take the cold path. No cofactor-vector product is needed per triangle.
        area_scale = if (std.math.isFinite(det) and std.math.isFinite(det_error)) rounding.maxF64(0, @abs(det) - det_error) / edge_norm * (1 - 1e-12) else 0;
    }
    var rounded: [12]f32 = undefined;
    var radius: f64 = 0;
    var rendered_magnitude: f64 = 0;
    var source_magnitude: f64 = 0;
    for (bounds) |q| source_magnitude = rounding.maxF64(source_magnitude, @abs(q));
    for (0..3) |row| {
        var magnitude: f64 = @abs(serialized[12 + row]);
        var linear_magnitude: f64 = 0;
        for (0..3) |column| {
            rounded[4 * row + column] = serialized[4 * column + row];
            const extent = rounding.maxF64(@abs(bounds[column]), @abs(bounds[3 + column]));
            const term = @abs(@as(f64, serialized[4 * column + row])) * extent;
            magnitude += term;
            if (!axis_aligned) linear_magnitude += term;
            radius += @abs(linear.m[4 * row + column] - @as(f64, serialized[4 * column + row])) * extent;
        }
        rounded[4 * row + 3] = serialized[12 + row];
        // roundedPoint evaluates the three products and two sums before
        // adding translation. Eight unit roundoffs cover the linear part
        // (at most three roundings per term), including f64 bound rounding.
        // Only the last addition rounds at the translated magnitude.
        const linear_error = if (axis_aligned) 0 else linear_magnitude * 0x1p-21 + 0x1p-120;
        const peak = if (axis_aligned) magnitude else (magnitude + linear_error) * (1 + 8 * std.math.floatEps(f64));
        radius += linear_error + 0.5 * @import("render_tolerance.zig").step(peak);
        rendered_magnitude = rounding.maxF64(rendered_magnitude, magnitude);
    }
    var cofactor_norm: f64 = 0;
    for (0..3) |axis| cofactor_norm = rounding.maxF64(cofactor_norm, @abs(cofactor[0][axis]) + @abs(cofactor[1][axis]) + @abs(cofactor[2][axis]));
    // Conservative absolute roundoff bounds for f64 source cross/cofactor
    // evaluation and the cross of emitted binary32 positions. They certify
    // a positive dot before the exact-area cold path; they grant no admission.
    const source_uncertainty = 128 * std.math.floatEps(f64) * source_magnitude * source_magnitude * cofactor_norm;
    const emitted_uncertainty = 32 * std.math.floatEps(f64) * rendered_magnitude * rendered_magnitude;
    const scan: CanonicalLossScan = .{ .cofactor = cofactor, .rounded = rounded, .source_uncertainty = source_uncertainty, .emitted_uncertainty = emitted_uncertainty, .budget = budget };
    const two_radius = 2 * radius;
    const four_radius_sq = 4 * radius * radius;
    if (cache) |c| {
        if (c.ready and c.min_l1 > 0 and c.min_n_over_l1 > 0 and area_scale > 0 and std.math.isFinite(area_scale) and std.math.isFinite(two_radius) and std.math.isFinite(edge_norm)) {
            const rhs = (two_radius * edge_norm + four_radius_sq / c.min_l1) * (1.0 + 1e-11);
            if (std.math.isFinite(rhs) and area_scale * c.min_n_over_l1 > rhs) return .{};
        }
    }
    const record_cache = if (cache) |c| !c.ready else false;
    var min_n_over_l1: f64 = std.math.inf(f64);
    var min_l1: f64 = std.math.inf(f64);
    var has_non_coincident = false;
    var loss: RenderLoss = .{};
    var i: usize = 0;
    while (i < indices.len) : (i += 3) {
        const b0 = @as(usize, indices[i] - vertex_offset) * stride;
        const b1 = @as(usize, indices[i + 1] - vertex_offset) * stride;
        const b2 = @as(usize, indices[i + 2] - vertex_offset) * stride;
        const p0x = vertices[b0];
        const p0y = vertices[b0 + 1];
        const p0z = vertices[b0 + 2];
        const p1x = vertices[b1];
        const p1y = vertices[b1 + 1];
        const p1z = vertices[b1 + 2];
        const p2x = vertices[b2];
        const p2y = vertices[b2 + 1];
        const p2z = vertices[b2 + 2];

        const ax: f64 = p0x;
        const ay: f64 = p0y;
        const az: f64 = p0z;
        const bx: f64 = p1x;
        const by: f64 = p1y;
        const bz: f64 = p1z;
        const cx: f64 = p2x;
        const cy: f64 = p2y;
        const cz: f64 = p2z;

        const ux = bx - ax;
        const uy = by - ay;
        const uz = bz - az;
        const vx = cx - ax;
        const vy = cy - ay;
        const vz = cz - az;

        const nx = uy * vz - uz * vy;
        const ny = uz * vx - ux * vz;
        const nz = ux * vy - uy * vx;

        if (nx == 0 and ny == 0 and nz == 0 and
            ((ax == bx and ay == by and az == bz) or
                (bx == cx and by == cy and bz == cz) or
                (cx == ax and cy == ay and cz == az))) continue;

        const max_n = rounding.maxF64(rounding.maxF64(@abs(nx), @abs(ny)), @abs(nz));
        const l1 = @abs(ux) + @abs(uy) + @abs(uz) + @abs(vx) + @abs(vy) + @abs(vz);
        if (record_cache) {
            has_non_coincident = true;
            if (l1 < min_l1) min_l1 = l1;
            const ratio = if (l1 > 0) max_n / l1 else 0;
            if (ratio < min_n_over_l1) min_n_over_l1 = ratio;
        }
        const area_lower = area_scale * max_n;
        const edge_upper = edge_norm * l1;
        if (area_lower > two_radius * edge_upper + four_radius_sq) continue;

        const points: [3][3]f32 = .{ .{ p0x, p0y, p0z }, .{ p1x, p1y, p1z }, .{ p2x, p2y, p2z } };
        const source_area: [3]f64 = .{ nx, ny, nz };
        const local_u: [3]f64 = .{ ux, uy, uz };
        const local_v: [3]f64 = .{ vx, vy, vz };
        const u = if (axis_aligned) local_u else linear.transformVec(local_u);
        const v = if (axis_aligned) local_v else linear.transformVec(local_v);
        if (try canonicalTriangleLoss(points, source_area, u, v, &scan)) |kind| switch (kind) {
            .collapsed => loss.collapsed += 1,
            .reversed => loss.reversed += 1,
            .large_collapsed => loss.large_collapsed += 1,
            .damage_reversed => loss.damage_reversed += 1,
            .large_reversed => loss.large_reversed += 1,
        };
    }
    if (record_cache) {
        if (cache) |c| {
            c.ready = true;
            if (has_non_coincident and std.math.isFinite(min_l1) and std.math.isFinite(min_n_over_l1)) {
                c.min_l1 = min_l1;
                c.min_n_over_l1 = min_n_over_l1;
            } else {
                // Either all triangles are coincident (trivially zero loss) or non-finite.
                c.min_l1 = if (!has_non_coincident) 1 else 0;
                c.min_n_over_l1 = if (!has_non_coincident) std.math.inf(f64) else 0;
            }
        }
    }
    return loss;
}

const CanonicalLossKind = enum { collapsed, reversed, large_collapsed, damage_reversed, large_reversed };
const CanonicalLossScan = struct {
    cofactor: [3][3]f64,
    rounded: [12]f32,
    source_uncertainty: f64,
    emitted_uncertainty: f64,
    budget: f64,
};

// Keep exact predicates and diagnostics out of the common triangle scan. This
// also keeps their temporary arrays from increasing hot-loop register pressure.
noinline fn canonicalTriangleLoss(points: [3][3]f32, source_area: [3]f64, u: [3]f64, v: [3]f64, scan: *const CanonicalLossScan) error{GeometryTooLarge}!?CanonicalLossKind {
    const a: [3]f64 = .{ points[0][0], points[0][1], points[0][2] };
    const b: [3]f64 = .{ points[1][0], points[1][1], points[1][2] };
    const c: [3]f64 = .{ points[2][0], points[2][1], points[2][2] };
    const cofactor = scan.cofactor;
    const rounded = scan.rounded;
    const source_uncertainty = scan.source_uncertainty;
    const emitted_uncertainty = scan.emitted_uncertainty;
    const budget = scan.budget;
    var expected: [3]f64 = undefined;
    // The f32 rounding radius dominates f64 subtraction uncertainty, so
    // only this near-resolution path needs an exact source-area fallback.
    // In particular, a zero from the fast cross is not proof of degeneracy.
    var exact_area: ?[3]f64 = null;
    if (source_area[0] == 0 and source_area[1] == 0 and source_area[2] == 0) {
        exact_area = binary32Area(.{ a, b, c }, source_area);
        if (exact_area.?[0] == 0 and exact_area.?[1] == 0 and exact_area.?[2] == 0) return null;
    }
    const p = try roundedPoint(points[0], rounded);
    const q = try roundedPoint(points[1], rounded);
    const r = try roundedPoint(points[2], rounded);
    const approximate_emitted = vec.cross(vec.sub(q, p), vec.sub(r, p));
    const nominal_area = exact_area orelse source_area;
    for (0..3) |axis| expected[axis] = cofactor[0][axis] * nominal_area[0] + cofactor[1][axis] * nominal_area[1] + cofactor[2][axis] * nominal_area[2];
    const dot_guard = source_uncertainty * (@abs(approximate_emitted[0]) + @abs(approximate_emitted[1]) + @abs(approximate_emitted[2])) +
        emitted_uncertainty * (@abs(expected[0]) + @abs(expected[1]) + @abs(expected[2])) + 3 * source_uncertainty * emitted_uncertainty;
    if (vec.dot(expected, approximate_emitted) > dot_guard * (1 + 1e-12)) return null;
    const robust_area = exact_area orelse binary32Area(.{ a, b, c }, source_area);
    const emitted = binary32Area(.{ p, q, r }, approximate_emitted);
    for (0..3) |axis| {
        expected[axis] = cofactor[0][axis] * robust_area[0] + cofactor[1][axis] * robust_area[1] + cofactor[2][axis] * robust_area[2];
    }
    if (expected[0] == 0 and expected[1] == 0 and expected[2] == 0) return null;
    const collapsed = emitted[0] == 0 and emitted[1] == 0 and emitted[2] == 0;
    if (!collapsed and vec.dot(expected, emitted) > 0) return null;
    const area = vec.length(expected);
    const lu = vec.length(u);
    const lv = vec.length(v);
    const longest = rounding.maxF64(rounding.maxF64(lu, lv), vec.length(vec.sub(v, u)));
    const within = area <= rounding.minF64(budget, 0.0001) * longest;
    if (collapsed) return if (within) .collapsed else .large_collapsed;
    if (within) return .reversed;
    return if (area <= budget * longest) .damage_reversed else .large_reversed;
}

/// Oriented area of binary32 positions. Products of two binary32 coordinates
/// are exact in f64. Near cancellation, sum those six products with an exact
/// expansion instead of subtracting edges from a distant first corner.
/// This preserves microscopic support for every cyclic index rotation.
pub inline fn binary32Area(p: [3][3]f64, approximate: [3]f64) [3]f64 {
    @setFloatMode(.strict);
    var result = approximate;
    for (0..3) |axis| {
        const x = (axis + 1) % 3;
        const y = (axis + 2) % 3;
        if ((p[0][x] == p[1][x] and p[1][x] == p[2][x]) or (p[0][y] == p[1][y] and p[1][y] == p[2][y])) {
            result[axis] = 0;
            continue;
        }
        var scale: f64 = 0;
        for (p) |point| scale = rounding.maxF64(scale, rounding.maxF64(@abs(point[x]), @abs(point[y])));
        if (@abs(result[axis]) > 32 * std.math.floatEps(f64) * scale * scale) continue;
        // Sterbenz subtraction (or zero plus one distinct coordinate) makes
        // both edge components exactly binary32. Their products are exact in
        // f64, so this single subtraction already rounds the exact determinant.
        if (binary32EdgesExact(p, x) and binary32EdgesExact(p, y)) continue;
        var expansion: [6]f64 = undefined;
        var len: usize = 0;
        const terms = [6]f64{ p[0][x] * p[1][y], -p[0][y] * p[1][x], p[1][x] * p[2][y], -p[1][y] * p[2][x], p[2][x] * p[0][y], -p[2][y] * p[0][x] };
        for (terms) |term| {
            var q = term;
            var kept: usize = 0;
            for (expansion[0..len]) |e| {
                const sum = q + e;
                const b = sum - q;
                const residual = (q - (sum - b)) + (e - b);
                if (residual != 0) {
                    expansion[kept] = residual;
                    kept += 1;
                }
                q = sum;
            }
            expansion[kept] = q;
            len = kept + 1;
        }
        result[axis] = 0;
        for (expansion[0..len]) |e| result[axis] += e;
    }
    return result;
}

inline fn binary32EdgesExact(p: [3][3]f64, axis: usize) bool {
    const a = p[0][axis];
    const b = p[1][axis];
    const c = p[2][axis];
    if ((a == 0 or b == 0 or c == 0) and (a == b or b == c or c == a)) return true;
    const low = @min(a, @min(b, c));
    const high = @max(a, @max(b, c));
    return (low >= 0 and high <= 2 * low) or (high <= 0 and low >= 2 * high);
}

/// Signed-axis additions preserve every edge exactly when translation is zero,
/// the row is constant, or Sterbenz subtraction is exact over its full bounds.
/// A rounded constant row has no edge component to damage. This skips whole
/// instances without visiting vertices or triangles; it grants no admission.
fn canonicalEdgesExact(linear: Mat4, serialized: []const f32, bounds: [6]f32) bool {
    for (0..3) |row| {
        const t: f64 = serialized[12 + row];
        if (t == 0) continue;
        for (0..3) |column| {
            const sign = linear.m[4 * row + column];
            if (sign == 0) continue;
            const a = sign * bounds[column];
            const b = sign * bounds[column + 3];
            if (a == b) continue;
            const low = @min(a, b);
            const high = @max(a, b);
            const reference = -t;
            if (reference > 0) {
                if (low < reference / 2 or high > reference * 2) return false;
            } else if (low < reference * 2 or high > reference / 2) return false;
        }
    }
    return true;
}

/// Existing placement/closed proof: canonical positive support and volume.
/// Alternative evaluation uncertainty must not tighten admission at P.
pub fn preservesBaselineClosedSupport(source: []const f32, source_stride: usize, actual: []const f32, actual_stride: usize, count: usize, indices: []const u32, vertex_offset: u32, linear: Mat4, serialized: []const f32) error{GeometryTooLarge}!bool {
    return preservesSupport(true, false, false, source, source_stride, actual, actual_stride, count, indices, vertex_offset, linear, serialized);
}

/// Bounded render recovery may discard only #327 sub-resolution slivers.
pub fn visibleSupport(source: []const f32, source_stride: usize, actual: []const f32, actual_stride: usize, count: usize, indices: []const u32, vertex_offset: u32, linear: Mat4, serialized: []const f32) error{GeometryTooLarge}!bool {
    return preservesSupport(true, true, true, source, source_stride, actual, actual_stride, count, indices, vertex_offset, linear, serialized);
}

fn preservesSupport(comptime closed: bool, comptime recovery: bool, comptime tiny: bool, source: []const f32, source_stride: usize, actual: []const f32, actual_stride: usize, count: usize, indices: []const u32, vertex_offset: u32, linear: Mat4, serialized: ?[]const f32) error{GeometryTooLarge}!bool {
    if ((source_stride != 3 and source_stride != 6) or (actual_stride != 3 and actual_stride != 6) or count == 0 or count > source.len / source_stride or count > actual.len / actual_stride or indices.len == 0 or indices.len % 3 != 0) return false;
    var rounded: [12]f32 = undefined;
    if (serialized) |matrix| {
        if (matrix.len != 16) return false;
        for (0..3) |row| for (0..4) |column| {
            rounded[4 * row + column] = matrix[4 * column + row];
        };
    }
    var radius: f64 = 0;
    var simple_rows = true;
    if (recovery and serialized != null) {
        var bounds = [6]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        for (0..count) |j| for (0..3) |axis| {
            const q = actual[j * actual_stride + axis];
            if (!std.math.isFinite(q)) {
                radius = std.math.inf(f64);
                simple_rows = false;
                continue;
            }
            bounds[axis] = @min(bounds[axis], q);
            bounds[axis + 3] = @max(bounds[axis + 3], q);
        };
        for (0..3) |axis| {
            var active: usize = 0;
            for (rounded[4 * axis ..][0..3]) |coefficient| {
                if (coefficient != 0) {
                    active += 1;
                    simple_rows = simple_rows and @abs(coefficient) == 1;
                }
            }
            simple_rows = simple_rows and active <= 1;
            const error_bound = rounding.rowError(rounded[4 * axis ..][0..4].*, bounds) orelse std.math.inf(f64);
            // Both canonical and every alternative lie within error_bound of
            // the exact affine row. L1 bounds Euclidean distance conservatively.
            radius += 2 * error_bound;
        }
        radius = std.math.nextAfter(f64, radius * (1 + 1e-12), std.math.inf(f64));
    }
    // Preserve the old conjunction: positive checks may refuse before an
    // invalid unused origin is evaluated by the closed-volume requirement.
    const origin = if (closed) roundedPoint(.{ actual[0], actual[1], actual[2] }, rounded) catch null else null;
    var volume6: f64 = 0;
    var i: usize = 0;
    while (i < indices.len) : (i += 3) {
        var before: [3][3]f64 = undefined;
        var after: [3][3]f64 = undefined;
        var singleton = simple_rows;
        if (serialized == null) rounded = @splat(0);
        for (0..3) |corner| {
            const index = indices[i + corner];
            if (index < vertex_offset or index - vertex_offset >= count) return false;
            const local: usize = index - vertex_offset;
            before[corner] = .{ source[local * source_stride], source[local * source_stride + 1], source[local * source_stride + 2] };
            const point: [3]f32 = .{ actual[local * actual_stride], actual[local * actual_stride + 1], actual[local * actual_stride + 2] };
            after[corner] = if (serialized != null) try roundedPoint(point, rounded) else .{ point[0], point[1], point[2] };
            // Signed-axis rows reduce every association/fusion to one addition.
            // Exclude subnormal inputs/results from this exact singleton shortcut.
            for (point) |q| singleton = singleton and (q == 0 or @abs(q) >= 0x1p-126);
            for (0..3) |axis| {
                const t = rounded[4 * axis + 3];
                const q = after[corner][axis];
                singleton = singleton and (t == 0 or @abs(t) >= 0x1p-126) and (q == 0 or @abs(q) >= 0x1p-126);
            }
        }
        const expected = vec.cross(linear.transformVec(vec.sub(before[1], before[0])), linear.transformVec(vec.sub(before[2], before[0])));
        const emitted = vec.cross(vec.sub(after[1], after[0]), vec.sub(after[2], after[0]));
        for (expected) |value| if (!std.math.isFinite(value)) return false;
        for (emitted) |value| if (!std.math.isFinite(value)) return false;
        if (expected[0] == 0 and expected[1] == 0 and expected[2] == 0) {
            // Existing zero-area generated triangles have no support to lose
            // in a final open-mesh scan. First-cast/closed proofs still require
            // their established positive source support.
            if (!tiny and (closed or serialized == null)) return false;
            continue;
        }
        const orientation = vec.dot(expected, emitted);
        if (tiny) {
            const u = linear.transformVec(vec.sub(before[1], before[0]));
            const v = linear.transformVec(vec.sub(before[2], before[0]));
            const longest = @max(vec.length(u), @max(vec.length(v), vec.length(vec.sub(v, u))));
            if (vec.length(expected) <= @import("render_tolerance.zig").cleanup_metres * longest) {
                if (closed) if (origin) |o| {
                    volume6 += vec.dot(vec.sub(after[0], o), vec.cross(vec.sub(after[1], o), vec.sub(after[2], o)));
                };
                continue;
            }
        }
        if (!std.math.isFinite(orientation) or orientation <= 0) return false;
        // Five-degree geometric facet cone. Retained (possibly smooth) vertex
        // normals are not compared with face normals or rewritten.
        const tangent: f64 = 0.087488663525924; // tan(5 degrees), rounded down
        const sideways = vec.length(vec.cross(expected, emitted));
        if (recovery and (!std.math.isFinite(sideways) or sideways > (tangent * (1 - 1e-12)) * orientation)) return false;
        if (recovery and serialized != null and !singleton) {
            const u = vec.sub(after[1], after[0]);
            const v = vec.sub(after[2], after[0]);
            const normal_length = vec.length(expected);
            // Cross(u+du,v+dv) perturbation, |du|,|dv| <= 2*radius.
            // The reserve also dominates f64 arithmetic roundoff in this screen.
            const scale = normal_length * vec.length(u) * vec.length(v);
            const variation = normal_length * (2 * radius * (vec.length(u) + vec.length(v)) + 4 * radius * radius);
            const guard = (variation + 1e-12 * scale) * (1 + 1e-12);
            if (!std.math.isFinite(guard) or orientation <= guard or sideways + guard > tangent * (orientation - guard)) {
                // Tight cold proof: independent point boxes enclose all supported
                // associations, contractions and DAZ/FTZ, not just one evaluator.
                var boxes: [3][3]rounding.Interval = undefined;
                for (0..3) |corner| {
                    const local: usize = indices[i + corner] - vertex_offset;
                    const point: [3]f32 = actual[local * actual_stride ..][0..3].*;
                    for (0..3) |axis| boxes[corner][axis] = rounding.rowInterval(rounded[4 * axis ..][0..4].*, point) orelse return false;
                }
                var dot = rounding.Interval{ .low = 0, .high = 0 };
                var normal: [3]rounding.Interval = undefined;
                for (0..3) |axis| {
                    const x = (axis + 1) % 3;
                    const y = (axis + 2) % 3;
                    const area = rounding.projectedArea(.{ .{ boxes[0][x], boxes[0][y] }, .{ boxes[1][x], boxes[1][y] }, .{ boxes[2][x], boxes[2][y] } }) orelse return false;
                    normal[axis] = area;
                    const term = rounding.multiply(area, .{ .low = expected[axis], .high = expected[axis] });
                    dot = @import("source_frame.zig").add(dot, term);
                }
                if (!std.math.isFinite(dot.low) or dot.low <= 0) return false;
                var cone_squared: f64 = 0;
                for (0..3) |axis| {
                    const x = (axis + 1) % 3;
                    const y = (axis + 2) % 3;
                    const cross = rounding.subtract(rounding.multiply(normal[y], .{ .low = expected[x], .high = expected[x] }), rounding.multiply(normal[x], .{ .low = expected[y], .high = expected[y] }));
                    const radius_axis = @max(@abs(cross.low), @abs(cross.high));
                    cone_squared = std.math.nextAfter(f64, cone_squared + std.math.nextAfter(f64, radius_axis * radius_axis, std.math.inf(f64)), std.math.inf(f64));
                }
                if (!std.math.isFinite(cone_squared) or std.math.nextAfter(f64, @sqrt(cone_squared), std.math.inf(f64)) > (tangent * (1 - 1e-12)) * dot.low) return false;
            }
        }
        if (closed) {
            if (origin) |o| volume6 += vec.dot(vec.sub(after[0], o), vec.cross(vec.sub(after[1], o), vec.sub(after[2], o)));
        }
    }
    if (closed and origin == null) return error.GeometryTooLarge;
    return !closed or (std.math.isFinite(volume6) and volume6 != 0);
}

/// Generated seams below 1/1024 of authenticated declared precision may share a
/// rendered position. This changes neither indices nor normal fields; callers
/// must independently preserve every triangle's oriented support and volume.
pub fn checkDistinctPositionsWithin(allocator: std.mem.Allocator, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, rounded: [12]f32, linear: Mat4, tolerance: f64) error{ GeometryTooLarge, IncompleteGeometry, OutOfMemory }!void {
    if (!std.math.isFinite(tolerance) or tolerance < 0) return error.IncompleteGeometry;
    if ((stride != 3 and stride != 6) or count == 0 or count > vertices.len / stride or indices.len == 0 or indices.len % 3 != 0) return error.IncompleteGeometry;
    if (count > std.math.maxInt(u32)) return error.GeometryTooLarge;
    const reserve = @min(count, indices.len);
    // HashMap expands to a u32 power of two. On 32-bit targets its 25-byte
    // slots plus header fit at 2^27 slots, but not at the next power of two.
    const max_capacity = @as(u64, 1) << (if (@sizeOf(usize) == 4) @as(u6, 27) else 31);
    if (reserve > (max_capacity * std.hash_map.default_max_load_percentage - 1) / 100) return error.GeometryTooLarge;
    for (indices) |index| {
        if (index < vertex_offset or index - vertex_offset >= count) return error.IncompleteGeometry;
        const base = @as(usize, index - vertex_offset) * stride;
        for (vertices[base..][0..3]) |value| if (!std.math.isFinite(value)) return error.GeometryTooLarge;
    }
    for (rounded) |value| if (!std.math.isFinite(value)) return error.GeometryTooLarge;
    var positions: std.AutoHashMapUnmanaged([3]u32, [3]f32) = .empty;
    defer positions.deinit(allocator);
    positions.ensureTotalCapacity(allocator, @intCast(reserve)) catch return error.OutOfMemory;
    for (indices) |vertex_index| {
        const base = @as(usize, vertex_index - vertex_offset) * stride;
        const point: [3]f32 = .{ vertices[base], vertices[base + 1], vertices[base + 2] };
        const actual = try roundedPoint(point, rounded);
        var key: [3]u32 = undefined;
        for (0..3) |axis| {
            const value: f32 = @floatCast(actual[axis]);
            key[axis] = if (value == 0) 0 else @bitCast(value);
        }
        const entry = positions.getOrPutAssumeCapacity(key);
        if (entry.found_existing) {
            const prior = entry.value_ptr.*;
            if (prior[0] != point[0] or prior[1] != point[1] or prior[2] != point[2]) {
                const gap = vec.length(linear.transformVec(vec.sub(.{ prior[0], prior[1], prior[2] }, .{ point[0], point[1], point[2] })));
                if (!std.math.isFinite(gap) or gap > tolerance) return error.IncompleteGeometry;
            }
        } else {
            entry.value_ptr.* = point;
        }
    }
}

/// Actual loss during the SI upload, before its original source buffer is freed.
pub fn conversionLoss(source: []const f32, output: []const f32, stride: usize, count: usize, indices: []const u32, offset: u32, linear: Mat4) error{GeometryTooLarge}!RenderLoss {
    var loss: RenderLoss = .{};
    var i: usize = 0;
    while (i < indices.len) : (i += 3) {
        var before: [3][3]f64 = undefined;
        var after: [3][3]f64 = undefined;
        for (0..3) |corner| {
            if (indices[i + corner] < offset or indices[i + corner] - offset >= count) return error.GeometryTooLarge;
            const j: usize = indices[i + corner] - offset;
            before[corner] = .{ source[3 * j], source[3 * j + 1], source[3 * j + 2] };
            after[corner] = .{ output[stride * j], output[stride * j + 1], output[stride * j + 2] };
        }
        const u = linear.transformVec(vec.sub(before[1], before[0]));
        const v = linear.transformVec(vec.sub(before[2], before[0]));
        const expected = vec.cross(u, v);
        if (vec.length(expected) == 0) continue;
        const emitted = vec.cross(vec.sub(after[1], after[0]), vec.sub(after[2], after[0]));
        if (vec.dot(expected, emitted) > 0) continue;
        const longest = @max(vec.length(u), @max(vec.length(v), vec.length(vec.sub(v, u))));
        const tiny = vec.length(expected) <= @import("render_tolerance.zig").cleanup_metres * longest;
        if (vec.length(emitted) == 0) {
            if (tiny) loss.collapsed += 1 else loss.large_collapsed += 1;
        } else {
            if (tiny) loss.reversed += 1 else loss.large_reversed += 1;
        }
    }
    return loss;
}

test "rotated instance still detects a triangle lost to distant translation" {
    const linear: Mat4 = .{ .m = .{ 0.8, -0.6, 0, 0, 0.6, 0.8, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } };
    var matrix = [_]f32{ 0.8, 0.6, 0, 0, -0.6, 0.8, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const vertices = [_]f32{ 0, 0, 0, 0.00001, 0, 0, 0, 1, 0 };
    const bounds = [6]f32{ 0, 0, 0, 0.00001, 1, 0 };
    var cache: CanonicalLossBounds = .{};
    for ([_]f32{ 0, 844, 1024, 0 }) |offset| {
        matrix[12] = offset;
        matrix[13] = offset;
        const loss = try canonicalLossCached(&vertices, 3, &.{ 0, 1, 2 }, 0, linear, &matrix, bounds, 0.0001, &cache);
        try std.testing.expectEqual(@as(u64, @intFromBool(offset != 0)), loss.total());
    }
}
