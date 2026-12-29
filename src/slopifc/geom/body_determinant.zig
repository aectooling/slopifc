//! Filtered scalar triple products for drawn body measurements.
const std = @import("std");
const V = @import("vec.zig").Vec3;

fn norm1(v: V) f64 {
    return @abs(v[0]) + @abs(v[1]) + @abs(v[2]);
}

/// The product of 1-norms bounds the sum of the six absolute monomials.
/// Each path through the translated triple product has at most eight
/// roundings (three differences, two products and three sums). The extra
/// slack covers compensated summation and rounding the positive bound
/// itself (fewer than 2^29 triangles).
/// All nonzero intermediate products of f32 coordinates fit normal f64.
pub fn errorBound(a: V, b: V, c: V) f64 {
    return 32 * std.math.floatEps(f64) * norm1(a) * norm1(b) * norm1(c);
}

// Every finite f32 is mantissa * 2^(shift - 149), including subnormals.
const Factor = struct {
    mantissa: i128,
    shift: u10,

    fn from(x: f32) Factor {
        const bits: u32 = @bitCast(x);
        const exponent = (bits >> 23) & 0xff;
        const fraction = bits & 0x7fffff;
        const magnitude: i128 = if (exponent == 0) fraction else fraction | 0x800000;
        return .{
            .mantissa = if (bits >> 31 == 0) magnitude else -magnitude,
            .shift = @intCast(exponent -| 1),
        };
    }
};

// Three 24-bit mantissas shifted by at most 3*253 bits, with fewer than
// 2^31 signed terms (two per index). Including sign, 863 bits suffice.
const Wide = i896;

fn product(a: Factor, b: Factor, c: Factor) Wide {
    return @as(Wide, a.mantissa * b.mantissa * c.mantissa) << (a.shift + b.shift + c.shift);
}

pub const Exact = struct {
    sum: Wide = 0,

    pub fn add(self: *Exact, a: [3]f32, b: [3]f32, c: [3]f32) void {
        for (0..3) |i| {
            const j = (i + 1) % 3;
            const k = (i + 2) % 3;
            const x = Factor.from(a[i]);
            self.sum += product(x, Factor.from(b[j]), Factor.from(c[k]));
            self.sum -= product(x, Factor.from(b[k]), Factor.from(c[j]));
        }
    }

    pub fn magnitude(self: Exact) f64 {
        // LLVM cannot lower a direct u896-to-f64 conversion on AArch64.
        // Keep 64 leading bits and fold any discarded ones into the low
        // bit. This preserves the guard and sticky bits for the single
        // ties-to-even rounding to 53 bits, including a carry into bit 64.
        const n = @abs(self.sum);
        const shift = (@bitSizeOf(Wide) - 64) -| @clz(n);
        const top: u64 = @truncate(n >> shift);
        const sticky: u64 = @intFromBool((@as(u896, top) << shift) != n);
        const rounded: f64 = @floatFromInt(top | sticky);
        return std.math.ldexp(rounded, @as(i32, shift) - 447);
    }
};

test "exact body magnitude rounds once across discarded bits and exponent carries" {
    const unit = @as(Wide, 1) << 447;
    const half = unit >> 53;
    for ([_]struct { sum: Wide, expected: f64 }{
        .{ .sum = 0, .expected = 0 },
        .{ .sum = -1, .expected = 0x1p-447 },
        .{ .sum = unit + half - 1, .expected = 1 },
        .{ .sum = unit + half, .expected = 1 },
        .{ .sum = -(unit + half + 1), .expected = 0x1.0000000000001p0 },
        .{ .sum = unit + 3 * half, .expected = 0x1.0000000000002p0 },
        .{ .sum = 2 * unit - half, .expected = 2 },
        .{ .sum = (@as(Wide, 1) << 860) - 1, .expected = 0x1p413 },
    }) |case| {
        try std.testing.expectEqual(case.expected, (Exact{ .sum = case.sum }).magnitude());
    }
}

test "exact body determinant preserves the smallest product across large cancellation" {
    const large = std.math.floatMax(f32);
    const tiny = std.math.floatTrueMin(f32);
    var exact: Exact = .{};
    exact.add(.{ large, 0, 0 }, .{ 0, large, 0 }, .{ 0, 0, large });
    const x: f64 = large;
    try std.testing.expectEqual(x * x * x, exact.magnitude());
    exact.add(.{ -tiny, 0, 0 }, .{ 0, tiny, 0 }, .{ 0, 0, tiny });
    exact.add(.{ 0, large, 0 }, .{ large, 0, 0 }, .{ 0, 0, large });
    try std.testing.expectEqual(@as(f64, 0x1p-447), exact.magnitude());
}
