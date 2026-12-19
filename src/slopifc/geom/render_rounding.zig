//! Pure bounds for the four-term f32 matrix/vertex expression.
const std = @import("std");
const taxonomy_mod = @import("taxonomy.zig");
const vec = @import("vec.zig");

pub const Interval = struct { low: f64, high: f64 };

/// Inline NaN-ignoring min/max matching `@min`/`@max` while avoiding wasm32
/// `compiler_rt.fmin`/`fmax` libcalls.
pub inline fn minF64(a: f64, b: f64) f64 {
    return if (a < b or b != b) a else b;
}

pub inline fn maxF64(a: f64, b: f64) f64 {
    return if (a > b or b != b) a else b;
}

/// Bit-exact equivalent of `std.math.nextAfter(f64, x, +inf)`.
pub inline fn nextUp(x: f64) f64 {
    if (x == 0.0) return std.math.floatTrueMin(f64);
    const bits: u64 = @bitCast(x);
    if ((bits & 0x7ff0_0000_0000_0000) == 0x7ff0_0000_0000_0000) {
        // NaN or +inf returns x; -inf steps to -floatMax.
        return if (bits == 0xfff0_0000_0000_0000) -std.math.floatMax(f64) else x;
    }
    return @bitCast(if ((bits >> 63) == 0) bits + 1 else bits - 1);
}

/// Bit-exact equivalent of `std.math.nextAfter(f64, x, -inf)`.
pub inline fn nextDown(x: f64) f64 {
    if (x == 0.0) return -std.math.floatTrueMin(f64);
    const bits: u64 = @bitCast(x);
    if ((bits & 0x7ff0_0000_0000_0000) == 0x7ff0_0000_0000_0000) {
        // NaN or -inf returns x; +inf steps to +floatMax.
        return if (bits == 0x7ff0_0000_0000_0000) std.math.floatMax(f64) else x;
    }
    return @bitCast(if ((bits >> 63) != 0) bits + 1 else bits - 1);
}

pub fn rowInterval(row: [4]f32, point: [3]f32) ?Interval {
    @setFloatMode(.strict);
    for (row) |value| if (!std.math.isFinite(value)) return null;
    for (point) |value| if (!std.math.isFinite(value)) return null;
    var active: ?usize = null;
    var simple = true;
    for (0..3) |axis| if (row[axis] != 0) {
        if (active != null or @abs(row[axis]) != 1) simple = false;
        active = axis;
    };
    if (simple) return simpleRowInterval(if (active) |axis| if (row[axis] == 1) point[axis] else -point[axis] else 0, row[3]);
    // The same product hull covers input DAZ for points and AABBs, including
    // inactive coordinates. Finite validation and exact signed-axis rows above
    // remain shared preconditions; no unsupported-subnormal special case.
    return rowBoundsByOperations(row, .{ point[0], point[1], point[2], point[0], point[1], point[2] });
}

// Both callers validate finite inputs before this signed-unit addition.
pub fn simpleRowInterval(term: f32, translation: f32) ?Interval {
    @setFloatMode(.strict);
    // Fast path: non-subnormal (or zero) inputs producing a finite non-subnormal
    // (or zero) sum have a single exact IEEE-754 f32 outcome under all DAZ/FTZ modes.
    const t_bits: u32 = @bitCast(term);
    const tr_bits: u32 = @bitCast(translation);
    if (((t_bits & 0x7f80_0000) != 0 or (t_bits & 0x7fff_ffff) == 0) and
        ((tr_bits & 0x7f80_0000) != 0 or (tr_bits & 0x7fff_ffff) == 0))
    {
        const sum: f32 = term + translation;
        const s_bits: u32 = @bitCast(sum);
        if ((s_bits & 0x7f80_0000) == 0x7f80_0000) return null;
        if ((s_bits & 0x7f80_0000) != 0 or (s_bits & 0x7fff_ffff) == 0) {
            const v64: f64 = sum;
            return .{ .low = v64, .high = v64 };
        }
    }
    const minimum_normal: f64 = 0x1p-126;
    // Products by signed one and zero are exact. Every order/contraction
    // reduces to this one f32 addition, including exact midpoint ties.
    // Optional input DAZ/product FTZ can replace a subnormal active term
    // or translation with zero; output FTZ can zero a subnormal sum.
    // Numeric intervals identify signed zeros: both are the same position.
    const terms = [_]f32{ term, if (@abs(@as(f64, term)) < minimum_normal) 0 else term };
    const translations = [_]f32{ translation, if (@abs(@as(f64, translation)) < minimum_normal) 0 else translation };
    var result: Interval = .{ .low = std.math.inf(f64), .high = -std.math.inf(f64) };
    const term_count: usize = if (@as(u32, @bitCast(terms[0])) == @as(u32, @bitCast(terms[1]))) 1 else 2;
    const translation_count: usize = if (@as(u32, @bitCast(translations[0])) == @as(u32, @bitCast(translations[1]))) 1 else 2;
    for (terms[0..term_count]) |a| for (translations[0..translation_count]) |b| {
        const value: f32 = a + b;
        if (!std.math.isFinite(value)) return null;
        const v64: f64 = value;
        result.low = minF64(result.low, v64);
        result.high = maxF64(result.high, v64);
        if (@abs(v64) < minimum_normal) {
            result.low = minF64(result.low, 0);
            result.high = maxF64(result.high, 0);
        }
    };
    return result;
}

// Shared expression evaluator for singleton points and cold AABB bounds.
// Initial real term hulls include any input-DAZ alternatives. Every subset
// includes unrounded and f32-rounded choices, enclosing binary orders/fusions.
// Check actual f32 rounding for overflow, rather than comparing an unrounded
// real bound to floatMax. No finite endpoint is clamped.
fn rowTermIntervals(terms: [4]Interval) ?Interval {
    @setFloatMode(.strict);
    const minimum_normal: f64 = 0x1p-126;
    var intervals: [16]Interval = undefined;
    for (terms, 0..) |term, i| {
        const rounded_low: f32 = @floatCast(term.low);
        const rounded_high: f32 = @floatCast(term.high);
        if (!std.math.isFinite(term.low) or !std.math.isFinite(term.high) or term.low > term.high or
            !std.math.isFinite(rounded_low) or !std.math.isFinite(rounded_high)) return null;
        var interval: Interval = .{ .low = minF64(term.low, @as(f64, rounded_low)), .high = maxF64(term.high, @as(f64, rounded_high)) };
        if (interval.low < minimum_normal and interval.high > -minimum_normal) {
            interval.low = minF64(interval.low, 0);
            interval.high = maxF64(interval.high, 0);
        }
        intervals[@as(usize, 1) << @intCast(i)] = interval;
    }
    for (1..16) |mask| {
        if (mask & (mask - 1) == 0) continue;
        var result: Interval = .{ .low = std.math.inf(f64), .high = -std.math.inf(f64) };
        var part: usize = 1;
        while (part < mask) : (part += 1) {
            if (part & mask != part) continue;
            const other = mask ^ part;
            if (part > other) continue;
            // Outward f64 rounding also covers exact sums adjacent to an f32
            // rounding midpoint; a final f64-only epsilon cannot do that.
            const low = nextDown(intervals[part].low + intervals[other].low);
            const high = nextUp(intervals[part].high + intervals[other].high);
            const rounded_low: f32 = @floatCast(low);
            const rounded_high: f32 = @floatCast(high);
            if (!std.math.isFinite(low) or !std.math.isFinite(high) or !std.math.isFinite(rounded_low) or !std.math.isFinite(rounded_high)) return null;
            result.low = minF64(result.low, minF64(low, @as(f64, rounded_low)));
            result.high = maxF64(result.high, maxF64(high, @as(f64, rounded_high)));
        }
        if (result.low < minimum_normal and result.high > -minimum_normal) {
            result.low = minF64(result.low, 0);
            result.high = maxF64(result.high, 0);
        }
        intervals[mask] = result;
    }
    // The last matrix result is f32. Snap inward to the first and last f32
    // values in the conservative real interval, eliminating unattainable
    // unrounded intermediates without excluding any actual output.
    const full = intervals[15];
    var low: f32 = @floatCast(full.low);
    var high: f32 = @floatCast(full.high);
    if (@as(f64, low) < full.low) low = std.math.nextAfter(f32, low, std.math.inf(f32));
    if (@as(f64, high) > full.high) high = std.math.nextAfter(f32, high, -std.math.inf(f32));
    if (!std.math.isFinite(low) or !std.math.isFinite(high) or low > high) return null;
    return .{ .low = low, .high = high };
}

/// Finite ordered input endpoints are required. Outward f64 rounding also
/// encloses exact-real underflow; callers must decline nonfinite results.
fn orderedFinite(a: Interval) bool {
    return std.math.isFinite(a.low) and std.math.isFinite(a.high) and a.low <= a.high;
}

pub fn subtract(a: Interval, b: Interval) Interval {
    return subtractImpl(false, a, b);
}

fn subtractImpl(comptime ordered: bool, a: Interval, b: Interval) Interval {
    @setFloatMode(.strict);
    if (ordered or (orderedFinite(a) and orderedFinite(b))) {
        if (b.low == 0 and b.high == 0) return a;
        if (a.low == 0 and a.high == 0) return .{ .low = -b.high, .high = -b.low };
        if (a.low == a.high and b.low == b.high and a.low == b.low) return .{ .low = 0, .high = 0 };
    }
    return .{
        .low = nextDown(a.low - b.high),
        .high = nextUp(a.high - b.low),
    };
}

pub fn multiply(a: Interval, b: Interval) Interval {
    return multiplyImpl(false, a, b);
}

fn multiplyImpl(comptime ordered: bool, a: Interval, b: Interval) Interval {
    @setFloatMode(.strict);
    const finite_ordered = ordered or (orderedFinite(a) and orderedFinite(b));
    if (finite_ordered) {
        if ((a.low == 0 and a.high == 0) or (b.low == 0 and b.high == 0)) return .{ .low = 0, .high = 0 };
        if (a.low == 1 and a.high == 1) return b;
        if (b.low == 1 and b.high == 1) return a;
        if (a.low == -1 and a.high == -1) return .{ .low = -b.high, .high = -b.low };
        if (b.low == -1 and b.high == -1) return .{ .low = -a.high, .high = -a.low };
        if (a.low == a.high and b.low == b.high) {
            const p = a.low * b.low;
            return .{ .low = nextDown(p), .high = nextUp(p) };
        }
        const p0 = a.low * b.low;
        const p1 = a.low * b.high;
        const p2 = a.high * b.low;
        const p3 = a.high * b.high;
        const low = minF64(minF64(p0, p1), minF64(p2, p3));
        const high = maxF64(maxF64(p0, p1), maxF64(p2, p3));
        return .{ .low = nextDown(low), .high = nextUp(high) };
    }
    const values = [_]f64{ a.low * b.low, a.low * b.high, a.high * b.low, a.high * b.high };
    var low = std.math.inf(f64);
    var high = -std.math.inf(f64);
    for (values) |value| {
        low = @min(low, value);
        high = @max(high, value);
    }
    return .{
        .low = nextDown(low),
        .high = nextUp(high),
    };
}

/// Exact-real projected oriented area of three possible point boxes.
/// Inputs describe positions after all rendering/FTZ choices. The equal-axis
/// shortcut is algebraic identity, not rounded floating arithmetic: every
/// difference in that axis is exactly real zero, including +0 versus -0 and
/// equal subnormals. Independent uncertainty on the other axis is harmless.
/// Unequal values, however tiny, use outward operations (including underflow).
pub fn projectedArea(points: [3][2]Interval) ?Interval {
    for (points) |point| for (point) |component| {
        if (!std.math.isFinite(component.low) or !std.math.isFinite(component.high) or component.low > component.high) return null;
    };
    return projectedAreaFiniteOrdered(points);
}

/// Internal geometry entry: every input endpoint must be finite and ordered.
/// Callers validate their complete projected domain before using this body.
/// Intermediate overflow checks and exact-zero rules remain unchanged.
pub fn projectedAreaFiniteOrdered(points: [3][2]Interval) ?Interval {
    for (0..2) |axis| {
        const common = points[0][axis].low;
        var identical = true;
        for (points) |point| identical = identical and point[axis].low == common and point[axis].high == common;
        if (identical) return .{ .low = 0, .high = 0 };
    }
    // Inputs are finite/ordered by the caller. Outward operations preserve order;
    // the existing finite-result guards reject overflow before the next stage.
    const ax = subtractImpl(true, points[1][0], points[0][0]);
    const ay = subtractImpl(true, points[1][1], points[0][1]);
    const bx = subtractImpl(true, points[2][0], points[0][0]);
    const by = subtractImpl(true, points[2][1], points[0][1]);
    for ([_]Interval{ ax, ay, bx, by }) |interval| if (!std.math.isFinite(interval.low) or !std.math.isFinite(interval.high)) return null;
    const first = multiplyImpl(true, ax, by);
    const second = multiplyImpl(true, ay, bx);
    if (!std.math.isFinite(first.low) or !std.math.isFinite(first.high) or !std.math.isFinite(second.low) or !std.math.isFinite(second.high)) return null;
    const area = subtractImpl(true, first, second);
    return if (std.math.isFinite(area.low) and std.math.isFinite(area.high)) area else null;
}

pub const AreaSign = enum { positive, negative, uncertain };

pub const AreaEstimate = struct { det: f64, err: f64 };

/// Conservative midpoint-radius enclosure of `projectedAreaFiniteOrdered`.
/// For finite ordered inputs, every exact real area in the box lies inside
/// `[det - err, det + err]` whenever both `det` and `err` are finite, and
/// `err` is at least the interval-arithmetic half-width (so a strict sign here
/// implies `projectedAreaFiniteOrdered` has the exact same strict sign).
pub inline fn projectedAreaEstimateFiniteOrdered(points: [3][2]Interval) AreaEstimate {
    @setFloatMode(.strict);
    const eps = std.math.floatEps(f64);
    const x0 = points[0][0];
    const y0 = points[0][1];
    const x1 = points[1][0];
    const y1 = points[1][1];
    const x2 = points[2][0];
    const y2 = points[2][1];

    const mx0 = (x0.low + x0.high) * 0.5;
    const my0 = (y0.low + y0.high) * 0.5;
    const mx1 = (x1.low + x1.high) * 0.5;
    const my1 = (y1.low + y1.high) * 0.5;
    const mx2 = (x2.low + x2.high) * 0.5;
    const my2 = (y2.low + y2.high) * 0.5;

    const rx0 = maxF64(x0.high - mx0, mx0 - x0.low);
    const ry0 = maxF64(y0.high - my0, my0 - y0.low);
    const rx1 = maxF64(x1.high - mx1, mx1 - x1.low);
    const ry1 = maxF64(y1.high - my1, my1 - y1.low);
    const rx2 = maxF64(x2.high - mx2, mx2 - x2.low);
    const ry2 = maxF64(y2.high - my2, my2 - y2.low);

    const ax = mx1 - mx0;
    const ay = my1 - my0;
    const bx = mx2 - mx0;
    const by = my2 - my0;

    const rax = rx1 + rx0;
    const ray = ry1 + ry0;
    const rbx = rx2 + rx0;
    const rby = ry2 + ry0;

    const max_ax = @abs(ax) + rax;
    const max_ay = @abs(ay) + ray;
    const max_bx = @abs(bx) + rbx;
    const max_by = @abs(by) + rby;
    const bound_p1 = max_ax * max_by;
    const bound_p2 = max_ay * max_bx;
    // Refuse to certify any triangle whose exact outward interval stages
    // (edge differences, products, or final subtraction) could overflow to inf.
    const safe_limit: f64 = 0x1p1018;
    const edge_max = maxF64(maxF64(max_ax, max_ay), maxF64(max_bx, max_by));
    if (!(edge_max < safe_limit) or !((bound_p1 + bound_p2) < safe_limit)) {
        return .{ .det = 0, .err = std.math.inf(f64) };
    }

    const p1 = ax * by;
    const p2 = ay * bx;
    const det = p1 - p2;

    const spread = rax * (@abs(by) + rby) + rby * @abs(ax) + ray * (@abs(bx) + rbx) + rbx * @abs(ay);
    const err = spread * (1.0 + 32.0 * eps) + 16.0 * eps * (@abs(p1) + @abs(p2)) + 16.0 * std.math.floatMin(f64);
    return .{ .det = det, .err = err };
}

/// Fast sound sign filter for finite ordered interval triangles. Returns
/// `.uncertain` for degenerate, grazing, near-overflow, or tight cases so the
/// caller falls back to exact `projectedAreaFiniteOrdered`.
pub inline fn projectedAreaSignFiniteOrdered(points: [3][2]Interval) AreaSign {
    const est = projectedAreaEstimateFiniteOrdered(points);
    if (std.math.isFinite(est.det) and std.math.isFinite(est.err) and @abs(est.det) > est.err) {
        return if (est.det > 0) .positive else .negative;
    }
    return .uncertain;
}

pub fn edgeError(a: [3]Interval, b: [3]Interval, expected: taxonomy_mod.Vec3) f64 {
    return displacement(.{ subtract(b[0], a[0]), subtract(b[1], a[1]), subtract(b[2], a[2]) }, expected);
}

/// Enclose each cross-product component with the same projected-area helper
/// used by source-face coverage checks. Interval dependency may overestimate;
/// an inconclusive enclosure declines the exceptional proof.
pub fn triangleAreaError(points: [3][3]Interval, expected: taxonomy_mod.Vec3) f64 {
    var area: [3]Interval = undefined;
    for (0..3) |axis| {
        const x = (axis + 1) % 3;
        const y = (axis + 2) % 3;
        area[axis] = projectedArea(.{ .{ points[0][x], points[0][y] }, .{ points[1][x], points[1][y] }, .{ points[2][x], points[2][y] } }) orelse return std.math.inf(f64);
    }
    return displacement(area, expected);
}

/// Euclidean source-to-render displacement; rows/orders may vary independently.
pub fn displacement(point: [3]Interval, source: [3]f64) f64 {
    @setFloatMode(.strict);
    const infinity = std.math.inf(f64);
    var squared: f64 = 0;
    for (0..3) |axis| {
        if (!std.math.isFinite(source[axis]) or !std.math.isFinite(point[axis].low) or !std.math.isFinite(point[axis].high)) return infinity;
        const delta = nextUp(maxF64(@abs(point[axis].low - source[axis]), @abs(point[axis].high - source[axis])));
        squared = nextUp(squared + nextUp(delta * delta));
    }
    return nextUp(@sqrt(squared));
}

/// Constant-cost enclosure of the serialized row on a local f32 AABB.
/// Each contribution traverses at most one multiply and three additions;
/// gamma(4) bounds any order/contraction. DAZ alternatives enter the term
/// hull itself: a subnormal input can erase a normal-sized product. The
/// small additive allowance covers only intermediate/result FTZ.
pub fn rowBounds(row: [4]f32, bounds: [6]f32) ?Interval {
    return rowEstimate(row, bounds, false);
}

/// Uniform error relative to the unflushed exact-real serialized affine row.
/// Unknown coarse/overflow domains require the caller's per-point evaluator.
pub fn rowError(row: [4]f32, bounds: [6]f32) ?f64 {
    return rowEstimate(row, bounds, true);
}

fn rowEstimate(row: [4]f32, bounds: [6]f32, comptime need_error: bool) ?(if (need_error) f64 else Interval) {
    @setFloatMode(.strict);
    const minimum_normal: f64 = 0x1p-126;
    const infinity = std.math.inf(f64);
    for (row) |value| if (!std.math.isFinite(value)) return null;
    for (0..3) |axis| if (!std.math.isFinite(bounds[axis]) or !std.math.isFinite(bounds[axis + 3]) or bounds[axis] > bounds[axis + 3]) return null;
    var active: ?usize = null;
    var simple = true;
    for (0..3) |axis| if (row[axis] != 0) {
        if (active != null or @abs(row[axis]) != 1) simple = false;
        active = axis;
    };
    // Proven exact rows precede the general overflow reserve. Monotonicity
    // makes the endpoint sums sufficient; the shared addition includes input/result
    // DAZ/FTZ and signed-zero equivalence. No reserve is needed at floatMax.
    if (simple) {
        const low = simpleRowInterval(if (active) |axis| if (row[axis] == 1) bounds[axis] else -bounds[axis] else 0, row[3]) orelse return null;
        const high = simpleRowInterval(if (active) |axis| if (row[axis] == 1) bounds[axis + 3] else -bounds[axis + 3] else 0, row[3]) orelse return null;
        if (!need_error) return .{ .low = @min(low.low, high.low), .high = @max(low.high, high.high) };
        var loss: f64 = if (@abs(@as(f64, row[3])) < minimum_normal) @abs(@as(f64, row[3])) else 0;
        var term: Interval = .{ .low = 0, .high = 0 };
        if (active) |axis| {
            const a = @as(f64, row[axis]) * bounds[axis];
            const b = @as(f64, row[axis]) * bounds[axis + 3];
            term = .{ .low = @min(a, b), .high = @max(a, b) };
            if (term.low < minimum_normal and term.high > -minimum_normal) {
                loss = std.math.nextAfter(f64, loss + @min(@max(@abs(a), @abs(b)), minimum_normal), infinity);
                term = .{ .low = @min(term.low, 0), .high = @max(term.high, 0) };
            }
        }
        if (active != null and row[3] != 0) {
            const t: f64 = row[3];
            const sum = subtract(term, .{ .low = -(if (@abs(t) < minimum_normal) @max(t, 0) else t), .high = -(if (@abs(t) < minimum_normal) @min(t, 0) else t) });
            const roundoff = std.math.nextAfter(f64, std.math.nextAfter(f64, 0x1p-24 * @max(@abs(sum.low), @abs(sum.high)), infinity) + minimum_normal, infinity);
            loss = std.math.nextAfter(f64, loss + roundoff, infinity);
        }
        return loss;
    }
    var low: f64 = row[3];
    var high = low;
    if (@abs(low) < minimum_normal) {
        low = @min(low, 0);
        high = @max(high, 0);
    }
    var magnitude: f64 = @max(@abs(low), @abs(high));
    var positive: f64 = @max(high, 0);
    var negative: f64 = @max(-low, 0);
    var input_loss: f64 = if (@abs(@as(f64, row[3])) < minimum_normal) @abs(@as(f64, row[3])) else 0;
    var linear_magnitude: f64 = 0;
    var active_terms: usize = @intFromBool(row[3] != 0);
    for (0..3) |axis| {
        const coefficient: f64 = row[axis];
        const a = coefficient * bounds[axis];
        const b = coefficient * bounds[axis + 3];
        active_terms += @intFromBool(a != 0 or b != 0);
        var term_low = @min(a, b);
        var term_high = @max(a, b);
        // Optional DAZ of either factor can replace the product with zero.
        // AABB intersection is conservative when only interior coordinates
        // are subnormal; equal zero requires no special handling.
        if (@abs(coefficient) < minimum_normal or (bounds[axis] < minimum_normal and bounds[axis + 3] > -minimum_normal)) {
            term_low = @min(term_low, 0);
            term_high = @max(term_high, 0);
            if (need_error) {
                const loss = if (@abs(coefficient) < minimum_normal) @max(@abs(a), @abs(b)) else @abs(coefficient) * @min(@max(@abs(@as(f64, bounds[axis])), @abs(@as(f64, bounds[axis + 3]))), minimum_normal);
                input_loss = std.math.nextAfter(f64, input_loss + loss, infinity);
            }
        }
        low = std.math.nextAfter(f64, low + term_low, -infinity);
        high = std.math.nextAfter(f64, high + term_high, infinity);
        const extent = @max(@abs(term_low), @abs(term_high));
        if (need_error) linear_magnitude = std.math.nextAfter(f64, linear_magnitude + extent, infinity);
        magnitude = std.math.nextAfter(f64, magnitude + extent, infinity);
        positive = std.math.nextAfter(f64, positive + @max(0, term_high), infinity);
        negative = std.math.nextAfter(f64, negative + @max(0, -term_low), infinity);
    }
    if (!std.math.isFinite(magnitude)) return null;
    if (@max(positive, negative) > @as(f64, std.math.floatMax(f32)) / (1 + 8 * std.math.floatEps(f32))) {
        @branchHint(.cold);
        if (need_error) return null;
        return rowBoundsByOperations(row, bounds);
    }
    const u: f64 = 0x1p-24;
    if (!need_error) {
        const error_bound = std.math.nextAfter(f64, (4 * u / (1 - 4 * u)) * magnitude + 8 * minimum_normal, infinity);
        const result: Interval = .{ .low = std.math.nextAfter(f64, low - error_bound, -infinity), .high = std.math.nextAfter(f64, high + error_bound, infinity) };
        return if (std.math.isFinite(result.low) and std.math.isFinite(result.high)) result else null;
    }
    // One multiply and at most k-1 nonzero additions per surviving term.
    // Zero-add flushes remain covered by the unchanged eight-eta allowance.
    const ku = @as(f64, @floatFromInt(active_terms)) * u;
    const gamma = std.math.nextAfter(f64, ku / (1 - ku), infinity);
    const roundoff = std.math.nextAfter(f64, std.math.nextAfter(f64, gamma * magnitude, infinity) + 8 * minimum_normal, infinity);
    // Translation is already f32. Only the linear terms incur product
    // rounding. Any association has at most k-1 nontrivial additions
    // (including fused ones). Bound each by half a bin at the largest
    // possible partial sum, padded for all preceding operations. Keep
    // the input DAZ allowance separate and cover intermediate flushes.
    const peak = magnitude * (1 + 8 * u) + 16 * minimum_normal;
    const additions: f64 = @floatFromInt(active_terms -| 1);
    const add_error = additions * 0.5 * @import("render_tolerance.zig").step(peak);
    const split = (add_error + u * linear_magnitude) * (1 + 8 * std.math.floatEps(f64)) + 16 * minimum_normal;
    return std.math.nextAfter(f64, input_loss + @min(roundoff, split), infinity);
}

// Product hull shared by singleton row evaluation and the AABB cold path.
// Two f32 inputs multiply exactly in f64; extrema lie at AABB endpoints.
// Include zero for optional input DAZ before the common RN/fusion/FTZ evaluator.
fn rowBoundsByOperations(row: [4]f32, bounds: [6]f32) ?Interval {
    @setFloatMode(.strict);
    const minimum_normal: f64 = 0x1p-126;
    var terms: [4]Interval = undefined;
    for (0..3) |axis| {
        const coefficient: f64 = row[axis];
        const a = coefficient * bounds[axis];
        const b = coefficient * bounds[axis + 3];
        terms[axis] = .{ .low = @min(a, b), .high = @max(a, b) };
        if (@abs(coefficient) < minimum_normal or (bounds[axis] < minimum_normal and bounds[axis + 3] > -minimum_normal)) {
            terms[axis].low = @min(terms[axis].low, 0);
            terms[axis].high = @max(terms[axis].high, 0);
        }
    }
    terms[3] = .{ .low = row[3], .high = row[3] };
    if (@abs(@as(f64, row[3])) < minimum_normal) {
        terms[3].low = @min(terms[3].low, 0);
        terms[3].high = @max(terms[3].high, 0);
    }
    return rowTermIntervals(terms);
}

pub fn outward(value: f64, upper: bool) ?f32 {
    var rounded: f32 = @floatCast(value);
    if (!std.math.isFinite(rounded)) return null;
    if (if (upper) @as(f64, rounded) < value else @as(f64, rounded) > value)
        rounded = std.math.nextAfter(f32, rounded, if (upper) std.math.inf(f32) else -std.math.inf(f32));
    return if (std.math.isFinite(rounded)) rounded else null;
}

/// Same 1/1024 edge and oriented-area budget as triangleRoundingPreserved,
/// for independent possible renderer results rather than one evaluation.
pub fn trianglePreserved(source: [3][3]f64, possible: [3][3]Interval, arithmetic_margin: f64) bool {
    var longest: f64 = 0;
    for (0..3) |i| {
        const j = (i + 1) % 3;
        const edge = vec.sub(source[j], source[i]);
        const length = vec.length(edge);
        const error_bound = edgeError(possible[i], possible[j], edge);
        if (!std.math.isFinite(length) or length == 0 or !std.math.isFinite(error_bound) or error_bound + 4 * arithmetic_margin > length / 1024) return false;
        longest = @max(longest, length);
    }
    const normal = vec.cross(vec.sub(source[1], source[0]), vec.sub(source[2], source[0]));
    const area = vec.length(normal);
    const cross_margin = 64 * std.math.floatEps(f64) * @max(1, longest * longest);
    const error_bound = triangleAreaError(possible, normal);
    const reference_margin = 8 * arithmetic_margin * (longest + 2 * arithmetic_margin);
    return std.math.isFinite(area) and std.math.isFinite(error_bound) and std.math.isFinite(reference_margin) and
        area > cross_margin and error_bound + cross_margin + reference_margin <= (area - cross_margin) / 1024;
}

fn expectMatrixIntervalContains(interval: Interval, value: f32) !void {
    try std.testing.expect(std.math.isFinite(value));
    const v: f64 = value;
    try std.testing.expect(interval.low <= v and v <= interval.high);
}

fn flushTestSubnormal(value: f32) f32 {
    return if (@abs(@as(f64, value)) < 0x1p-126) 0 else value;
}

test "window matrix interval encloses reordered and fused f32 evaluation" {
    @setFloatMode(.strict);
    const cases = [_]struct { row: [4]f32, point: [3]f32 }{
        .{ .row = .{ 0.9914034, -0.13084078, 0.000012345, 12.466 }, .point = .{ -0.399, 0.4625, 1.22 } },
        .{ .row = .{ 1.0000001, -1.0, 0.125, 0.000000059604645 }, .point = .{ 17.000002, 17.0, -0.00000023841858 } },
        .{ .row = .{ 1e-20, -1e-20, 1e-20, 2e-38 }, .point = .{ 1e-20, 1.25e-20, 1.5e-20 } },
    };
    for (cases) |case| {
        const bound = rowInterval(case.row, case.point) orelse return error.TestUnexpectedResult;
        const broad = rowBounds(case.row, .{ case.point[0], case.point[1], case.point[2], case.point[0], case.point[1], case.point[2] }) orelse return error.TestUnexpectedResult;
        try std.testing.expect(broad.low <= bound.low and broad.high >= bound.high);
        const terms = [_]f32{ case.row[0] * case.point[0], case.row[1] * case.point[1], case.row[2] * case.point[2], case.row[3] };
        for (0..4) |i| for (0..4) |j| for (0..4) |k| for (0..4) |l| {
            if (i == j or i == k or i == l or j == k or j == l or k == l) continue;
            const a = terms[i];
            const b = terms[j];
            const c = terms[k];
            const d = terms[l];
            try expectMatrixIntervalContains(bound, ((a + b) + c) + d);
            try expectMatrixIntervalContains(bound, (a + (b + c)) + d);
            try expectMatrixIntervalContains(bound, a + ((b + c) + d));
            try expectMatrixIntervalContains(bound, a + (b + (c + d)));
            try expectMatrixIntervalContains(bound, (a + b) + (c + d));
            try expectMatrixIntervalContains(bound, flushTestSubnormal(flushTestSubnormal(flushTestSubnormal(flushTestSubnormal(a) + flushTestSubnormal(b)) + flushTestSubnormal(c)) + flushTestSubnormal(d)));
        };
        for (0..3) |i| for (0..3) |j| for (0..3) |k| {
            if (i == j or i == k or j == k) continue;
            try expectMatrixIntervalContains(bound, @mulAdd(f32, case.row[i], case.point[i], @mulAdd(f32, case.row[j], case.point[j], @mulAdd(f32, case.row[k], case.point[k], case.row[3]))));
            try expectMatrixIntervalContains(bound, @mulAdd(f32, case.row[i], case.point[i], @mulAdd(f32, case.row[j], case.point[j], terms[k] + case.row[3])));
            try expectMatrixIntervalContains(bound, @mulAdd(f32, case.row[i], case.point[i], terms[j]) + @mulAdd(f32, case.row[k], case.point[k], case.row[3]));
        };
    }
    try expectMatrixIntervalContains(rowInterval(.{ 0x1p-149, 1, 1, 0 }, .{ 1, 1, 1 }).?, 2);
    try std.testing.expect(rowInterval(.{ std.math.floatMax(f32), 1, 1, 0 }, .{ 2, 1, 1 }) == null);
    try std.testing.expect(rowInterval(.{ std.math.nan(f32), 1, 1, 0 }, .{ 1, 1, 1 }) == null);
}

const oracle_eta: f32 = 0x1p-126;

fn flushed(value: f32, enabled: bool) f32 {
    return if (enabled and @abs(value) < oracle_eta) 0 else value;
}
fn flushedAdd(a: f32, b: f32, enabled: bool) f32 {
    @setFloatMode(.strict);
    return flushed(a + b, enabled);
}
fn containsError(radius: f64, reference: f128, output: f32) !void {
    try std.testing.expect(std.math.isFinite(output));
    try std.testing.expect(@abs(@as(f128, output) - reference) <= @as(f128, radius));
}
fn operationOracle(row: [4]f32, point: [3]f32, radius: f64) !void {
    @setFloatMode(.strict);
    var reference: f128 = row[3];
    for (0..3) |axis| reference += @as(f128, row[axis]) * @as(f128, point[axis]);
    var eligible: usize = 0;
    for (row, 0..) |value, i| if (value != 0 and @abs(value) < oracle_eta) {
        eligible |= @as(usize, 1) << @intCast(i);
    };
    for (point, 0..) |value, i| if (value != 0 and @abs(value) < oracle_eta) {
        eligible |= @as(usize, 1) << @intCast(i + 4);
    };
    for (0..128) |mask| {
        if (mask & ~eligible != 0) continue;
        var a = row;
        var q = point;
        for (0..4) |i| if (mask & (@as(usize, 1) << @intCast(i)) != 0) {
            a[i] = 0;
        };
        for (0..3) |i| if (mask & (@as(usize, 1) << @intCast(i + 4)) != 0) {
            q[i] = 0;
        };
        for (0..8) |product_ftz| {
            var terms: [4]f32 = undefined;
            for (0..3) |i| terms[i] = flushed(a[i] * q[i], product_ftz & (@as(usize, 1) << @intCast(i)) != 0);
            terms[3] = a[3];
            for (0..4) |i| for (0..4) |j| for (0..4) |k| for (0..4) |l| {
                if (i == j or i == k or i == l or j == k or j == l or k == l) continue;
                for (0..8) |ftz| {
                    const first = flushedAdd(terms[i], terms[j], ftz & 1 != 0);
                    try containsError(radius, reference, flushedAdd(flushedAdd(first, terms[k], ftz & 2 != 0), terms[l], ftz & 4 != 0));
                    try containsError(radius, reference, flushedAdd(first, flushedAdd(terms[k], terms[l], ftz & 2 != 0), ftz & 4 != 0));
                }
            };
        }
        for (0..3) |i| for (0..3) |j| for (0..3) |k| {
            if (i == j or i == k or j == k) continue;
            for (0..8) |ftz| {
                const first = flushed(@mulAdd(f32, a[k], q[k], a[3]), ftz & 1 != 0);
                const second = flushed(@mulAdd(f32, a[j], q[j], first), ftz & 2 != 0);
                try containsError(radius, reference, flushed(@mulAdd(f32, a[i], q[i], second), ftz & 4 != 0));
            }
            for (0..16) |ftz| {
                const product = flushed(a[j] * q[j], ftz & 1 != 0);
                const left = flushed(@mulAdd(f32, a[i], q[i], product), ftz & 2 != 0);
                const right = flushed(@mulAdd(f32, a[k], q[k], a[3]), ftz & 4 != 0);
                try containsError(radius, reference, flushedAdd(left, right, ftz & 8 != 0));
            }
        };
    }
}

test "uniform error encloses independent orders FMA DAZ and intermediate FTZ" {
    const cases = [_]struct { row: [4]f32, box: [6]f32, interior: [3]f32 }{
        .{ .row = .{ 0.9659258, -0.25881904, 0, 844 }, .box = .{ -1, -1, 0, 1, 1, 0 }, .interior = .{ 0.37, -0.19, 0 } },
        .{ .row = .{ 0.75, -0.25, 0.5, 1023.5 }, .box = .{ -1, -1, -1, 1, 1, 1 }, .interior = .{ 0.5, -0.5, 0.0001 } },
        .{ .row = .{ 1.25, -0.5, 0.25, 2 }, .box = .{ -4, -2, -3, 4, 5, 6 }, .interior = .{ 1.25, -0.75, 2 } },
        .{ .row = .{ 0x1p100, 0.5, 0, 0 }, .box = .{ 0x1p-130, 0, 0, 0x1p-129, 2, 0 }, .interior = .{ 0x1.8p-130, 1, 0 } },
        .{ .row = .{ 0x1p-130, 0.5, 0, 0 }, .box = .{ 0x1p100, 0, 0, 0x1p101, 2, 0 }, .interior = .{ 0x1.8p100, 1, 0 } },
        .{ .row = .{ 1, 0, 0, 0x1p-140 }, .box = .{ -0x1p-125, 0, 0, 0x1p-125, 0, 0 }, .interior = .{ -0x1p-149, 0, 0 } },
        .{ .row = .{ 1, 0, 0, 1 }, .box = .{ 0, 0, 0, 0x1p-23, 0, 0 }, .interior = .{ 0x1p-24, 0, 0 } },
        .{ .row = .{ 1, 0, 0, 0 }, .box = .{ std.math.floatMax(f32), 0, 0, std.math.floatMax(f32), 0, 0 }, .interior = .{ std.math.floatMax(f32), 0, 0 } },
        .{ .row = .{ 0x1p-80, 0.5, 0, 0 }, .box = .{ 0x1p-61, 0, 0, 0x1p-59, 0, 0 }, .interior = .{ 0x1p-60, 0, 0 } },
        .{ .row = .{ 1, -1, 0.5, 0 }, .box = .{ oracle_eta, oracle_eta - 0x1p-149, 0, oracle_eta, oracle_eta - 0x1p-149, 0 }, .interior = .{ oracle_eta, oracle_eta - 0x1p-149, 0 } },
    };
    for (cases) |case| {
        const radius = rowError(case.row, case.box) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.math.isFinite(radius) and radius >= 0);
        try operationOracle(case.row, case.box[0..3].*, radius);
        try operationOracle(case.row, case.box[3..6].*, radius);
        try operationOracle(case.row, case.interior, radius);
    }
    try std.testing.expect(rowError(cases[0].row, cases[0].box).? < 0.0001);
    // The two endpoint additions are exact; the interior midpoint is not.
    try std.testing.expect(rowError(cases[6].row, cases[6].box).? >= 0x1p-24);
    // A box crossing zero must not charge its normal endpoints as DAZ loss.
    try std.testing.expect(rowError(.{ 1, 0.5, 0, 0 }, .{ -100, -100, 0, 100, 100, 0 }).? < 1e-3);
    try std.testing.expectEqual(@as(f64, 0x1p-140), rowError(.{ 0, 0, 0, 0x1p-140 }, .{ -100, -100, -100, 100, 100, 100 }).?);
    try std.testing.expectEqual(@as(f64, 0), rowError(.{ 0, 0, 0, std.math.floatMax(f32) }, .{ -100, -100, -100, 100, 100, 100 }).?);
}

test "nextUp and nextDown match std.math.nextAfter bit for bit" {
    const samples = [_]f64{
        0.0,
        -0.0,
        @bitCast(@as(u64, 1)),
        @bitCast(@as(u64, 0x8000_0000_0000_0001)),
        std.math.floatMin(f64),
        -std.math.floatMin(f64),
        1.0,
        -1.0,
        123.456789,
        -123.456789,
        std.math.floatMax(f64),
        -std.math.floatMax(f64),
    };
    for (samples) |x| {
        const up_expected = std.math.nextAfter(f64, x, std.math.inf(f64));
        const down_expected = std.math.nextAfter(f64, x, -std.math.inf(f64));
        try std.testing.expectEqual(@as(u64, @bitCast(up_expected)), @as(u64, @bitCast(nextUp(x))));
        try std.testing.expectEqual(@as(u64, @bitCast(down_expected)), @as(u64, @bitCast(nextDown(x))));
    }
}

test "projectedAreaSignFiniteOrdered never disagrees with projectedAreaFiniteOrdered" {
    var prng = std.Random.DefaultPrng.init(0x9e37_79b9_7f4a_7c15);
    const rand = prng.random();
    const widths = [_]f64{ 0.0, 1e-12, 1e-7, 1e-3, 1.0, 1e3 };
    for (0..4000) |trial| {
        var pts: [3][2]Interval = undefined;
        const scale: f64 = if (trial % 4 == 0) 1.0 else if (trial % 4 == 1) 1e6 else if (trial % 4 == 2) 1e-6 else 1e140;
        const w = widths[trial % widths.len] * scale;
        for (0..3) |i| for (0..2) |a| {
            const c = (rand.float(f64) * 2.0 - 1.0) * scale;
            const lo = c - w * rand.float(f64);
            const hi = c + w * rand.float(f64);
            pts[i][a] = if (lo <= hi) .{ .low = lo, .high = hi } else .{ .low = hi, .high = lo };
        };
        const fast = projectedAreaSignFiniteOrdered(pts);
        const exact = projectedAreaFiniteOrdered(pts);
        switch (fast) {
            .positive => try std.testing.expect(exact != null and exact.?.low > 0),
            .negative => try std.testing.expect(exact != null and exact.?.high < 0),
            .uncertain => {},
        }
    }
    // Near-overflow singleton whose midpoint product is finite (floatMax) while
    // outward rounding overflows: the fast filter must fall back to uncertain.
    const near_overflow = [3][2]Interval{
        .{ .{ .low = 0, .high = 0 }, .{ .low = 0, .high = 0 } },
        .{ .{ .low = 0x1p512, .high = 0x1p512 }, .{ .low = 0, .high = 0 } },
        .{ .{ .low = 0, .high = 0 }, .{ .low = 0x1.fffffffffffffp511, .high = 0x1.fffffffffffffp511 } },
    };
    try std.testing.expectEqual(AreaSign.uncertain, projectedAreaSignFiniteOrdered(near_overflow));
    try std.testing.expectEqual(@as(?Interval, null), projectedAreaFiniteOrdered(near_overflow));
}

test "minF64 and maxF64 match @min and @max including NaN operands" {
    const nan = std.math.nan(f64);
    try std.testing.expectEqual(@as(f64, 3.0), maxF64(3.0, nan));
    try std.testing.expectEqual(@as(f64, 3.0), maxF64(nan, 3.0));
    try std.testing.expect(std.math.isNan(maxF64(nan, nan)));
    try std.testing.expectEqual(@as(f64, 3.0), minF64(3.0, nan));
    try std.testing.expectEqual(@as(f64, 3.0), minF64(nan, 3.0));
    try std.testing.expect(std.math.isNan(minF64(nan, nan)));
    try std.testing.expectEqual(@as(f64, -2.0), minF64(-2.0, 5.0));
    try std.testing.expectEqual(@as(f64, 5.0), maxF64(-2.0, 5.0));
}
