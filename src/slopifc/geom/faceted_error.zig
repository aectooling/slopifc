//! Positional error relative to the existing interpreted f64 Faceted PL surface.
//! No source-validity, topology, normal-field or exact-decimal claim.
const std = @import("std");
const r = @import("render_rounding.zig");
const f = @import("source_frame.zig");
const Mat4 = @import("mapping.zig").Mat4;
pub const Bound = [3]f64;
// Source errors and an outstanding placement-only check have different references.
// Keep the existing private group slot size; caches still store only ?Bound.
pub const Measurement = union(enum) { none, source: Bound, placement, placement_candidate };
comptime {
    if (@sizeOf(Measurement) != @sizeOf(?Bound) or @alignOf(Measurement) != @alignOf(?Bound))
        @compileError("geometry measurement must retain the optional-bound layout");
}
pub const Groups = struct { allocator: std.mem.Allocator, values: std.ArrayListUnmanaged(Measurement) = .empty };
/// The bound after a second error.
pub fn add(first: Bound, second: Bound) Bound {
    var result: Bound = undefined;
    for (&result, first, second) |*sum, a, b| sum.* = r.nextUp(a + b);
    return result;
}
pub fn box(point: [3]f64, error_bound: Bound) [3]r.Interval {
    var result: [3]r.Interval = undefined;
    for (0..3) |axis| result[axis] = r.subtract(f.exact(point[axis]), .{ .low = -error_bound[axis], .high = error_bound[axis] });
    return result;
}
pub fn affine(matrix: Mat4, point: [3]r.Interval, translation: bool) [3]r.Interval {
    var result: [3]r.Interval = undefined;
    for (0..3) |axis| {
        result[axis] = f.exact(if (translation) matrix.m[axis * 4 + 3] else 0);
        for (0..3) |column| result[axis] = f.add(result[axis], r.multiply(f.exact(matrix.m[axis * 4 + column]), point[column]));
    }
    return result;
}
pub fn include(bound: *Bound, difference: [3]r.Interval) error{IncompleteGeometry}!void {
    for (difference, 0..) |value, axis| {
        if (!f.finite(value)) return error.IncompleteGeometry;
        const rad = r.maxF64(@abs(value.low), @abs(value.high));
        if (rad > bound[axis]) bound[axis] = rad;
    }
}
pub fn cast(bound: *Bound, source: [3]f64, output: [3]f32) error{IncompleteGeometry}!void {
    @setFloatMode(.strict);
    for (0..3) |axis| {
        const a = source[axis];
        const b: f64 = output[axis];
        if (!std.math.isFinite(a) or !std.math.isFinite(b)) return error.IncompleteGeometry;
        const difference = @abs(a - b);
        // A finite larger bound already encloses the next representable radius.
        // Keep the original path for equal differences and nonfinite bounds.
        if (difference < bound[axis] and std.math.isFinite(bound[axis])) continue;
        // Preserve subtract's exact zero/equality cases; otherwise only the
        // outward radius is consumed by include, not the two endpoints.
        const radius = if (a == 0 or b == 0 or a == b) difference else r.nextUp(difference);
        if (!std.math.isFinite(radius)) return error.IncompleteGeometry;
        if (radius > bound[axis]) bound[axis] = radius;
    }
}
pub fn bake(bound: *Bound, before: Bound, source: [3]f32, output: [3]f32, matrix: Mat4) error{IncompleteGeometry}!void {
    var reference = affine(matrix, box(.{ source[0], source[1], source[2] }, before), true);
    for (0..3) |axis| reference[axis] = r.subtract(reference[axis], f.exact(output[axis]));
    try include(bound, reference);
}
// Bind the actual reused/uploaded point to this occurrence before its group dies.
// Translation is subtracted before evaluation, preserving exact common cancellation.
pub fn occurrence(bound: *Bound, before: Bound, source: [3]f32, output: [3]f32, source_world: Mat4, instance: Mat4, scale: f64) error{IncompleteGeometry}!void {
    // scale*M*(source + error) - I*output is exactly
    // M*(scale*source - output + scale*error) + (M-I)*output.
    // Subtract common coefficients/points before evaluation so an identical
    // occurrence does not acquire error from two huge independent sums.
    var delta: [3]r.Interval = undefined;
    for (0..3) |column| {
        const point = r.subtract(r.multiply(f.exact(scale), f.exact(source[column])), f.exact(output[column]));
        delta[column] = f.add(point, r.multiply(f.exact(scale), .{ .low = -before[column], .high = before[column] }));
    }
    var difference: [3]r.Interval = undefined;
    for (0..3) |axis| {
        difference[axis] = r.multiply(r.subtract(f.exact(source_world.m[axis * 4 + 3]), f.exact(instance.m[axis * 4 + 3])), f.exact(scale));
        for (0..3) |column| {
            const coefficient = f.exact(source_world.m[axis * 4 + column]);
            const change = r.subtract(coefficient, f.exact(instance.m[axis * 4 + column]));
            difference[axis] = f.add(difference[axis], f.add(r.multiply(coefficient, delta[column]), r.multiply(change, f.exact(output[column]))));
        }
    }
    try include(bound, difference);
}
/// Batch the same occurrence proof when all point-dependent terms cancel or
/// share the same linear map. Actual source/upload correspondence is still
/// checked for every position.
pub fn occurrences(bound: *Bound, before: Bound, source: []const f32, output: []const f32, stride: usize, count: usize, source_world: Mat4, instance: Mat4, scale: f64) error{IncompleteGeometry}!void {
    @setFloatMode(.strict);
    if ((stride != 3 and stride != 6) or count > source.len / 3 or count > output.len / stride) return error.IncompleteGeometry;
    if (count == 0) return;
    var same_matrix = std.mem.eql(f64, &source_world.m, &instance.m) and std.math.isFinite(scale) and scale > 0;
    if (same_matrix) {
        for (source_world.m) |value| {
            if (!std.math.isFinite(value)) {
                same_matrix = false;
                break;
            }
        }
    }
    if (same_matrix) {
        if (scale == 1) {
            var identical = true;
            points: for (0..count) |i| {
                for (0..3) |axis| {
                    const value = source[3 * i + axis];
                    if (!std.math.isFinite(value) or value != output[stride * i + axis]) {
                        identical = false;
                        break :points;
                    }
                }
            }
            if (identical) {
                // Unit scale and identical finite inputs make every q-dependent
                // difference exactly zero. Reuse the unchanged scalar arithmetic to
                // propagate the prior bound through the common linear transform.
                try occurrence(bound, before, .{ 0, 0, 0 }, .{ 0, 0, 0 }, source_world, instance, 1);
                return;
            }
        } else {
            return scaledUpload(bound, before, source, output, stride, count, source_world, scale);
        }
    }
    for (0..count) |i| {
        try occurrence(bound, before, .{ source[3 * i], source[3 * i + 1], source[3 * i + 2] }, .{ output[stride * i], output[stride * i + 1], output[stride * i + 2] }, source_world, instance, scale);
    }
}

/// Common finite transform and non-unit SI conversion. With no output buffer,
/// predict the direct local upload before committing to a scaled instance.
pub fn scaledUpload(bound: *Bound, before: Bound, source: []const f32, output: ?[]const f32, stride: usize, count: usize, source_world: Mat4, scale: f64) error{IncompleteGeometry}!void {
    @setFloatMode(.strict);
    // Identical finite transforms make translation and (M-I)*output
    // identically zero. Bound |scale*source - output| per column in one
    // pass (entering outward interval arithmetic only on new maxima),
    // then propagate the enclosing box through M once.
    var max_err: [3]f64 = .{ 0, 0, 0 };
    const eps_guard = 8.0 * std.math.floatEps(f64);
    const min_guard = 8.0 * std.math.floatTrueMin(f64);
    for (0..count) |i| {
        const s_base = 3 * i;
        const o_base = stride * i;
        inline for (0..3) |col| {
            const s = source[s_base + col];
            const prod = scale * @as(f64, s);
            const o: f32 = if (output) |fields| fields[o_base + col] else @floatCast(prod);
            if (!std.math.isFinite(s) or !std.math.isFinite(o)) return error.IncompleteGeometry;
            const diff = @abs(prod - @as(f64, o));
            const upper_est = diff + (@abs(prod) + diff) * eps_guard + min_guard;
            if (!(upper_est < max_err[col])) {
                const point = r.subtract(r.multiply(f.exact(scale), f.exact(s)), f.exact(o));
                if (!f.finite(point)) return error.IncompleteGeometry;
                const rad = r.maxF64(@abs(point.low), @abs(point.high));
                if (rad > max_err[col]) max_err[col] = rad;
            }
        }
    }
    var delta: [3]r.Interval = undefined;
    for (0..3) |col| {
        delta[col] = f.add(
            .{ .low = -max_err[col], .high = max_err[col] },
            r.multiply(f.exact(scale), .{ .low = -before[col], .high = before[col] }),
        );
    }
    var difference: [3]r.Interval = undefined;
    for (0..3) |axis| {
        difference[axis] = f.exact(0);
        for (0..3) |col| {
            difference[axis] = f.add(difference[axis], r.multiply(f.exact(source_world.m[axis * 4 + col]), delta[col]));
        }
    }
    try include(bound, difference);
}

/// Whole-box enclosure shared by retained-map selection and final preparation.
/// Returns true only when every vertex in `bounds` is guaranteed within `precision`.
pub fn finalPreparedWholeBox(bounds: [6]f32, error_bound: Bound, instance: Mat4, serialized: []const f32, scale: f64, origin: [3]f64, precision: f64) bool {
    if (!std.math.isFinite(precision) or precision <= 0 or !std.math.isFinite(scale) or scale <= 0 or serialized.len != 16) return false;
    for (error_bound) |value| if (!std.math.isFinite(value) or value < 0) return false;
    var difference: [3]r.Interval = undefined;
    for (0..3) |axis| {
        const row = [4]f32{ serialized[axis], serialized[4 + axis], serialized[8 + axis], serialized[12 + axis] };
        const roundoff = r.rowError(row, bounds) orelse return false;
        const trans = r.subtract(r.multiply(f.exact(instance.m[axis * 4 + 3]), f.exact(scale)), f.exact(origin[axis]));
        if (!f.finite(trans)) return false;
        difference[axis] = r.subtract(f.exact(row[3]), trans);
        for (0..3) |col| {
            const nom = instance.m[axis * 4 + col];
            if (!std.math.isFinite(nom)) return false;
            // Cancel the common coefficient before multiplying by the
            // actual point range. Separate transformed AABBs lose it.
            const change = r.subtract(f.exact(row[col]), f.exact(nom));
            difference[axis] = f.add(difference[axis], r.multiply(change, .{ .low = bounds[col], .high = bounds[col + 3] }));
        }
        difference[axis] = f.add(f.add(difference[axis], .{ .low = -error_bound[axis], .high = error_bound[axis] }), .{ .low = -roundoff, .high = roundoff });
    }
    return r.displacement(difference, .{ 0, 0, 0 }) <= precision;
}

pub fn final(vertices: []const f32, stride: usize, count: usize, bound: Bound, instance: Mat4, serialized: []const f32, scale: f64, origin: [3]f64, precision: f64) bool {
    return finalImpl(vertices, stride, count, bound, instance, serialized, scale, origin, precision, null);
}

/// Preparation-only: bounds must be the numeric extrema of these finite uploaded
/// positions, retained in the same private immutable geometry lifetime. This is
/// not a bounds validator or a cached source/context/occurrence approval.
pub fn finalPrepared(vertices: []const f32, stride: usize, count: usize, bound: Bound, instance: Mat4, serialized: []const f32, scale: f64, origin: [3]f64, precision: f64, uploaded_bounds: [6]f32) bool {
    return finalImpl(vertices, stride, count, bound, instance, serialized, scale, origin, precision, uploaded_bounds);
}

fn finalImpl(vertices: []const f32, stride: usize, count: usize, bound: Bound, instance: Mat4, serialized: []const f32, scale: f64, origin: [3]f64, precision: f64, uploaded_bounds: ?[6]f32) bool {
    if (!std.math.isFinite(precision) or precision <= 0 or !std.math.isFinite(scale) or scale <= 0 or serialized.len != 16 or (stride != 3 and stride != 6) or count > vertices.len / stride) return false;
    for (bound) |value| if (!std.math.isFinite(value) or value < 0) return false;
    if (count > 1) whole: {
        var bounds: [6]f32 = uploaded_bounds orelse .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        if (uploaded_bounds == null) for (0..count) |i| for (0..3) |axis| {
            const q = vertices[i * stride + axis];
            if (!std.math.isFinite(q)) break :whole;
            bounds[axis] = @min(bounds[axis], q);
            bounds[axis + 3] = @max(bounds[axis + 3], q);
        };
        if (finalPreparedWholeBox(bounds, bound, instance, serialized, scale, origin, precision)) return true;
    }
    var rows: [3][4]f32 = undefined;
    var translations: [3]r.Interval = undefined;
    for (0..3) |axis| {
        rows[axis] = .{ serialized[axis], serialized[4 + axis], serialized[8 + axis], serialized[12 + axis] };
        translations[axis] = r.subtract(r.multiply(f.exact(instance.m[axis * 4 + 3]), f.exact(scale)), f.exact(origin[axis]));
    }
    for (0..count) |i| {
        const q: [3]f32 = .{ vertices[i * stride], vertices[i * stride + 1], vertices[i * stride + 2] };
        var difference: [3]r.Interval = undefined;
        for (0..3) |axis| {
            const actual = r.rowInterval(rows[axis], q) orelse return false;
            // Same actual - nominal residual, with cancellation before the
            // remaining terms instead of first rounding a huge nominal sum.
            difference[axis] = actual;
            for (0..3) |column| difference[axis] = r.subtract(difference[axis], r.multiply(f.exact(instance.m[axis * 4 + column]), f.exact(q[column])));
            difference[axis] = f.add(r.subtract(difference[axis], translations[axis]), .{ .low = -bound[axis], .high = bound[axis] });
        }
        if (r.displacement(difference, .{ 0, 0, 0 }) > precision) return false;
    }
    return true;
}

// World exporters receive this final f32 mesh; writer-specific text/plane
// operations are unchanged and are not certified by this mesh-admission check.
pub fn within(bound: Bound, precision: f64) bool {
    if (!std.math.isFinite(precision) or precision <= 0) return false;
    var difference: [3]r.Interval = undefined;
    for (bound, 0..) |value, axis| {
        if (!std.math.isFinite(value) or value < 0) return false;
        difference[axis] = .{ .low = -value, .high = value };
    }
    return r.displacement(difference, .{ 0, 0, 0 }) <= precision;
}
