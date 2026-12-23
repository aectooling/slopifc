//! SI budgets for render conversion. Source proofs keep their declared
//! precision; text also allows its own f32 storage rounding
//! (`text_geometry.storageRounding`). See docs/geometry-diagnostics.md for the render contract.
const std = @import("std");

/// One binary32 bin at this magnitude. Include the larger bin at boundaries.
pub fn step(magnitude: f64) f64 {
    const q: f32 = @floatCast(@abs(magnitude));
    if (!std.math.isFinite(q)) return std.math.inf(f64);
    return @as(f64, std.math.nextAfter(f32, q, std.math.inf(f32))) - @as(f64, q);
}

/// Two Euclidean bins cover upload + placement quantization. Never increase
/// the declared budget by more than the 0.1 mm render resolution ceiling.
/// A distant model must still fail rather than buy metres of render error.
pub fn absolute(declared: f64, magnitude: [3]f64) f64 {
    if (!std.math.isFinite(declared) or declared <= 0) return declared;
    var sum: f64 = 0;
    for (magnitude) |v| {
        const bin = step(v);
        sum += bin * bin;
    }
    return r.maxF64(declared, r.minF64(0.0001, 2 * @sqrt(sum)));
}

/// Compute the rendered magnitude from uploaded extrema, once per instance.
/// This is an allowance, never a substitute for the actual residual proof.
pub fn forBounds(declared: f64, bounds: [6]f32, matrix: []const f32) f64 {
    var magnitude: [3]f64 = undefined;
    for (0..3) |axis| {
        var low: f64 = matrix[12 + axis];
        var high = low;
        for (0..3) |column| {
            const a = @as(f64, matrix[4 * column + axis]) * bounds[column];
            const b = @as(f64, matrix[4 * column + axis]) * bounds[3 + column];
            low += r.minF64(a, b);
            high += r.maxF64(a, b);
        }
        magnitude[axis] = r.maxF64(@abs(low), @abs(high));
    }
    return absolute(declared, magnitude);
}

pub fn relative(length: f64, declared: f64) f64 {
    // Only authenticated declared precision supplies the floor. Coordinate
    // magnitude cannot make a shape-distortion test arbitrarily permissive.
    return r.maxF64(length / 1024, r.minF64(declared, 0.0001));
}

pub fn seam(declared: f64) f64 {
    return r.minF64(declared, 0.0001) / 1024;
}

const Mat4 = @import("mapping.zig").Mat4;
const render = @import("render_matrix.zig");
const vec = @import("vec.zig");
const r = @import("render_rounding.zig");
const f = @import("source_frame.zig");

/// Maximum Euclidean displacement of final binary32 positions in metres.
/// IFC Precision continues to govern source construction, never this budget.
pub const displacement_metres: f64 = 0.001;
/// Existing #327 threshold for tolerance-origin triangulation clean-up.
pub const cleanup_metres: f64 = 0.0001;

/// Bound all supported f32 shader evaluations against the ideal f64
/// placement of the completed upload. The optional source/upload residual is
/// retained conservatively; this does not waive any source witness obligation.
/// Cancel common coefficients before multiplication; enclose every remaining
/// operation outward so f64 cancellation cannot erase the displacement.
pub fn acceptable(vertices: []const f32, indices: []const u32, stride: usize, offset: u32, count: usize, nominal: Mat4, serialized: []const f32, scale: f64, reference: [3]f64, origin_offset: [3]f64, source_error: [3]f64, closed: bool) bool {
    return acceptableImpl(vertices, indices, stride, offset, count, nominal, serialized, scale, reference, origin_offset, source_error, closed, null);
}

pub fn acceptableWithBounds(vertices: []const f32, indices: []const u32, stride: usize, offset: u32, count: usize, nominal: Mat4, serialized: []const f32, scale: f64, reference: [3]f64, origin_offset: [3]f64, source_error: [3]f64, closed: bool, uploaded_bounds: [6]f32) bool {
    return acceptableImpl(vertices, indices, stride, offset, count, nominal, serialized, scale, reference, origin_offset, source_error, closed, uploaded_bounds);
}

fn acceptableImpl(vertices: []const f32, indices: []const u32, stride: usize, offset: u32, count: usize, nominal: Mat4, serialized: []const f32, scale: f64, reference: [3]f64, origin_offset: [3]f64, source_error: [3]f64, closed: bool, uploaded_bounds: ?[6]f32) bool {
    @setFloatMode(.strict);
    if ((stride != 3 and stride != 6) or count == 0 or count > vertices.len / stride or serialized.len != 16 or indices.len == 0 or indices.len % 3 != 0) return false;
    var rounded: [12]f32 = undefined;
    var translations: [3]r.Interval = undefined;
    if (!std.math.isFinite(scale) or scale <= 0) return false;
    for (0..3) |row| {
        for (0..4) |column| {
            const value = serialized[4 * column + row];
            if (!std.math.isFinite(value)) return false;
            rounded[4 * row + column] = value;
        }
        translations[row] = r.subtract(r.multiply(r.subtract(f.exact(nominal.m[4 * row + 3]), f.exact(reference[row])), f.exact(scale)), f.exact(origin_offset[row]));
        if (!f.finite(translations[row]) or !std.math.isFinite(source_error[row]) or source_error[row] < 0) return false;
    }
    var positions_proved = false;
    if (count > 1) whole: {
        var bounds: [6]f32 = uploaded_bounds orelse .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        if (uploaded_bounds == null) {
            for (0..count) |i| for (0..3) |axis| {
                const q = vertices[i * stride + axis];
                if (!std.math.isFinite(q)) break :whole;
                bounds[axis] = @min(bounds[axis], q);
                bounds[axis + 3] = @max(bounds[axis + 3], q);
            };
        }
        var difference: [3]r.Interval = undefined;
        for (0..3) |axis| {
            const row = rounded[4 * axis ..][0..4].*;
            const roundoff = r.rowError(row, bounds) orelse break :whole;
            difference[axis] = r.subtract(f.exact(row[3]), translations[axis]);
            for (0..3) |column| {
                const nom = nominal.m[4 * axis + column];
                if (!std.math.isFinite(nom)) break :whole;
                const change = r.subtract(f.exact(row[column]), f.exact(nom));
                difference[axis] = f.add(difference[axis], r.multiply(change, .{ .low = bounds[column], .high = bounds[column + 3] }));
            }
            difference[axis] = f.add(f.add(difference[axis], .{ .low = -roundoff, .high = roundoff }), .{ .low = -source_error[axis], .high = source_error[axis] });
        }
        if (r.displacement(difference, .{ 0, 0, 0 }) <= displacement_metres) positions_proved = true;
    }
    if (!positions_proved) {
        for (0..count) |i| {
            const point = vertices[i * stride ..][0..3].*;
            var difference: [3]r.Interval = undefined;
            for (0..3) |axis| {
                const row = rounded[4 * axis ..][0..4].*;
                const actual = r.rowInterval(row, point) orelse return false;
                // Separate shader roundoff from the serialized-to-nominal change,
                // as in faceted_error.finalImpl. Products of two f32s are exact
                // in f64; all sums and nominal coefficient differences are outward.
                var serialized_ideal = f.exact(row[3]);
                difference[axis] = r.subtract(f.exact(row[3]), translations[axis]);
                for (0..3) |column| {
                    const q = f.exact(point[column]);
                    serialized_ideal = f.add(serialized_ideal, f.exact(@as(f64, row[column]) * point[column]));
                    const change = r.subtract(f.exact(row[column]), f.exact(nominal.m[4 * axis + column]));
                    difference[axis] = f.add(difference[axis], r.multiply(change, q));
                }
                difference[axis] = f.add(f.add(difference[axis], r.subtract(actual, serialized_ideal)), .{ .low = -source_error[axis], .high = source_error[axis] });
            }
            if (r.displacement(difference, .{ 0, 0, 0 }) > displacement_metres) return false;
        }
    }
    // A failed proof is not damage. Classify actual loss separately using
    // #327's canonicalLoss/report contract; never mutate shared upload fields.
    var supported = false;
    var volume6: f64 = 0;
    var volume_origin: ?[3]f64 = null;
    var i: usize = 0;
    while (i < indices.len) : (i += 3) {
        var source: [3][3]f64 = undefined;
        var actual: [3][3]f64 = undefined;
        for (0..3) |corner| {
            const index = indices[i + corner];
            if (index < offset or index - offset >= count) return false;
            const point = vertices[@as(usize, index - offset) * stride ..][0..3].*;
            source[corner] = .{ point[0], point[1], point[2] };
            actual[corner] = render.roundedPoint(point, rounded) catch return false;
        }
        if (closed) {
            const o = volume_origin orelse actual[0];
            volume_origin = o;
            volume6 += vec.dot(vec.sub(actual[0], o), vec.cross(vec.sub(actual[1], o), vec.sub(actual[2], o)));
        }
        const e0 = nominal.transformVec(vec.sub(source[1], source[0]));
        const e1 = nominal.transformVec(vec.sub(source[2], source[0]));
        const e2 = nominal.transformVec(vec.sub(source[2], source[1]));
        const expected = vec.cross(e0, e1);
        for (expected) |value| if (!std.math.isFinite(value)) return false;
        if (expected[0] == 0 and expected[1] == 0 and expected[2] == 0) continue;
        const emitted = vec.cross(vec.sub(actual[1], actual[0]), vec.sub(actual[2], actual[0]));
        const orientation = vec.dot(expected, emitted);
        if (!std.math.isFinite(orientation)) return false;
        const longest = r.maxF64(vec.length(e0), r.maxF64(vec.length(e1), vec.length(e2)));
        if (orientation > 0) {
            // A triangle whose altitude is smaller than (2 * displacement) / tan(5 deg)
            // can legitimately tilt more than 5 deg under legal <= displacement_metres
            // binary32 corner quantization without losing thickness or flipping.
            if (vec.length(expected) * 0.087488663525924 > 2 * displacement_metres * longest) {
                const sideways = vec.length(vec.cross(expected, emitted));
                if (!std.math.isFinite(sideways) or sideways > 0.087488663525924 * orientation) return false;
            }
            supported = true;
            continue;
        }
        // Very thin triangulation slivers (e.g. rounded profile cap fans)
        // can reverse under micrometre rounding without losing a visible
        // surface. Only loss within the displacement budget is recoverable.
        // The report retains the tighter 0.1 mm tolerance-origin cap. Require
        // positive support elsewhere: an entirely collapsed product fails.
        const altitude = vec.length(expected) / longest;
        if (!std.math.isFinite(altitude) or altitude > displacement_metres) return false;
    }
    return supported and (!closed or (std.math.isFinite(volume6) and volume6 != 0));
}

/// Completed local mesh -> immutable SI upload. Source witnesses are independent.
pub fn uploadAcceptable(source: []const f32, output: []const f32, stride: usize, count: usize, indices: []const u32, offset: u32, linear: Mat4) bool {
    // Upload is already materialized: no shader association/contraction remains
    // here. The later placement proof bounds every supported evaluation of it.
    @setFloatMode(.strict);
    if ((stride != 3 and stride != 6) or count == 0 or count > source.len / 3 or count > output.len / stride) return false;
    for (0..count) |i| {
        const ideal = @import("faceted_error.zig").affine(linear, .{ f.exact(source[3 * i]), f.exact(source[3 * i + 1]), f.exact(source[3 * i + 2]) }, false);
        var difference: [3]r.Interval = undefined;
        for (0..3) |axis| difference[axis] = r.subtract(ideal[axis], f.exact(output[stride * i + axis]));
        if (r.displacement(difference, .{ 0, 0, 0 }) > displacement_metres) return false;
    }
    // The same visible-facet and closed-support checks are used at placement.
    const identity = [_]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    return render.visibleSupport(source, 3, output, stride, count, indices, offset, linear, &identity) catch false;
}
