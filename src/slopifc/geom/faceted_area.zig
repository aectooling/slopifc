const std = @import("std");
const Point3 = @import("taxonomy.zig").Point3;

// In units of 2^-1074, a finite binary64 coordinate has at most 2098 bits.
// Two products per edge and at most maxInt(u32) points need fewer than 4230
// bits including sign. Wraparound operations below represent signed sums
// exactly in this wider accumulator.
const Area = u4288;

const Dyadic = struct {
    significand: u53,
    shift: u11,
    negative: bool,

    fn fromFloat(value: f64) Dyadic {
        const bits: u64 = @bitCast(value);
        const exponent: u11 = @truncate(bits >> 52);
        const fraction: u52 = @truncate(bits);
        return .{
            .significand = @as(u53, fraction) | (if (exponent == 0) @as(u53, 0) else @as(u53, 1) << 52),
            .shift = exponent -| 1,
            .negative = bits >> 63 != 0,
        };
    }
};

fn addProduct(sum: *Area, a: f64, b: f64, subtract: bool) void {
    if (a == 0 or b == 0) return;
    const x = Dyadic.fromFloat(a);
    const y = Dyadic.fromFloat(b);
    const term = @as(Area, @as(u106, x.significand) * y.significand) <<
        @as(std.math.Log2Int(Area), @as(u12, x.shift) + y.shift);
    if ((x.negative != y.negative) != subtract) sum.* -%= term else sum.* +%= term;
}

/// Test the signed polygon area vector exactly for finite binary64 points.
/// This also covers binary32 inputs widened to binary64. Sum the original
/// coordinate products so subtracting a distant anchor cannot erase an edge.
pub fn hasArea(points: []const Point3) bool {
    if (points.len < 3) return false;
    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } }) |axes| {
        var area: Area = 0;
        var previous = points[points.len - 1];
        for (points) |point| {
            addProduct(&area, previous[axes[0]], point[axes[1]], false);
            addProduct(&area, previous[axes[1]], point[axes[0]], true);
            previous = point;
        }
        if (area != 0) return true;
    }
    return false;
}

// A product of two finite binary32 values is exact in binary64: the
// significand needs at most 48 bits and the exponent is in [-298, 255].
// Align the 53-bit binary64 representation in units of 2^-350, grouped
// into buckets spaced 32 bits apart. Each bucket needs at most 53 + 31
// + 33 magnitude bits for two products per edge and u32 points.
const Area32 = struct {
    sums: [18]i128 = @splat(0),

    fn addProduct(self: *Area32, a: f64, b: f64, subtract: bool) void {
        const product = a * b;
        if (product == 0) return;
        const bits: u64 = @bitCast(product);
        const exponent: u11 = @truncate(bits >> 52);
        const shift = exponent - (1023 - 298);
        const significand = (@as(u64, 1) << 52) | @as(u52, @truncate(bits));
        const magnitude = @as(i128, significand) << @as(u5, @truncate(shift));
        const negative = (bits >> 63 != 0) != subtract;
        self.sums[shift / 32] += if (negative) -magnitude else magnitude;
    }

    fn nonzero(self: *const Area32) bool {
        var carry: i128 = 0;
        for (self.sums) |sum| {
            const combined = sum + carry;
            if (@as(u32, @truncate(@as(u128, @bitCast(combined)))) != 0) return true;
            carry = combined >> 32;
        }
        return carry != 0;
    }
};

/// Test the exact area vector of finite binary32 points widened to binary64.
pub fn hasRoundedArea(points: []const Point3) bool {
    if (points.len < 3) return false;
    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 } }) |axes| {
        var area: Area32 = .{};
        var previous = points[points.len - 1];
        for (points) |point| {
            area.addProduct(previous[axes[0]], point[axes[1]], false);
            area.addProduct(previous[axes[1]], point[axes[0]], true);
            previous = point;
        }
        if (area.nonzero()) return true;
    }
    return false;
}
