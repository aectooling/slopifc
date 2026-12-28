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
        // WebAssembly cannot convert this width. The top 64 bits round the same
        // when their last bit says that something was cut off.
        const n = @abs(self.sum);
        const cut = @bitSizeOf(Wide) - @as(u32, @clz(n)) -| 64;
        const top: u64 = @truncate(n >> @intCast(cut));
        const rest = @intFromBool(@ctz(n) < cut);
        return std.math.ldexp(@as(f64, @floatFromInt(top | rest)), @as(i32, @intCast(cut)) - 447);
    }
};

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

test "a magnitude rounds like the whole integer" {
    if (@import("builtin").target.cpu.arch.isWasm()) return error.SkipZigTest;
    var random = std.Random.DefaultPrng.init(7);
    for (0..20000) |i| {
        var words: [14]u64 = undefined;
        for (&words) |*w| w.* = random.random().int(u64);
        const whole: Wide = @bitCast(words);
        var n = whole >> @intCast(34 + i % 862);
        // Close to halfway between two numbers.
        if (i % 3 == 0) n &= ~(@as(Wide, 0x3ff) << 20);
        const exact: Exact = .{ .sum = n };
        try std.testing.expectEqual(@as(f64, @floatFromInt(@abs(n))) * 0x1p-447, exact.magnitude());
    }
}
