//! Resolve cross products and the 1e-12 cutoff from STEP direction ratios.
//! Each vector may be multiplied by its own positive power of ten. Keep
//! 38 decimal places from its leading digit, with bounds for longer tails.
const std = @import("std");
const Decimal = @import("../../parser/step_decimal.zig");

const digits = 38;
const scale: comptime_int = std.math.powi(i128, 10, digits) catch unreachable;

const Vector = struct {
    values: [3]i128 = @splat(0),
    truncated: bool = false,

    fn parse(tokens: [3][]const u8) ?Vector {
        var significant: [3][]const u8 = @splat("");
        var orders: [3]i64 = undefined;
        var largest: i64 = std.math.minInt(i64);
        for (tokens, 0..) |token, i| {
            const s = std.mem.trimStart(u8, token, "+-");
            const end = std.mem.indexOfAny(u8, s, "eE") orelse s.len;
            const mantissa = s[0..end];
            const tail = std.mem.trimStart(u8, mantissa, "0.");
            if (tail.len == 0) continue;
            const exponent = if (end == s.len) 0 else std.fmt.parseInt(i32, s[end + 1 ..], 10) catch return null;
            const point = std.mem.indexOfScalar(u8, mantissa, '.') orelse mantissa.len;
            const first = mantissa.len - tail.len;
            const zeros = first - @as(usize, @intFromBool(first > point));
            orders[i] = @as(i64, @intCast(point)) - @as(i64, @intCast(zeros)) + exponent;
            largest = @max(largest, orders[i]);
            significant[i] = tail;
        }

        var result: Vector = .{};
        for (significant, 0..) |tail, i| {
            if (tail.len == 0) continue;
            var remaining = digits - (largest - orders[i]);
            var n: i128 = 0;
            for (tail) |c| {
                if (c == '.') continue;
                if (!std.ascii.isDigit(c)) return null;
                if (remaining <= 0) {
                    if (c != '0') result.truncated = true;
                    continue;
                }
                n = n * 10 + (c - '0');
                remaining -= 1;
            }
            while (remaining > 0) : (remaining -= 1) n *= 10;
            result.values[i] = if (tokens[i][0] == '-') -n else n;
        }
        return result;
    }

    fn squared(self: Vector) i256 {
        var sum: i256 = 0;
        for (self.values) |v| sum += @as(i256, v) * v;
        return sum;
    }

    fn crossComponent(a: Vector, b: Vector, i: usize) i256 {
        const j = (i + 1) % 3;
        const k = (i + 2) % 3;
        return @as(i256, a.values[j]) * b.values[k] - @as(i256, a.values[k]) * b.values[j];
    }
};

// Keep 64 significant digits per operand, independent of the other
// coordinates' exponents. Even at the 1e-12 cutoff, discarding further
// digits leaves over 50 digits of absolute accuracy in the unit normal.
const Ratio = struct {
    coefficient: i256,
    exponent: i32,

    fn read(token: []const u8) ?Ratio {
        const p = Decimal.parts(token) orelse return null;
        var n: i256 = 0;
        var used: usize = 0;
        for ([_][]const u8{ p.high, p.low }) |part| {
            for (part[0..@min(64 - used, part.len)]) |d| {
                n = n * 10 + (d - '0');
                used += 1;
            }
        }
        return .{
            .coefficient = if (p.negative) -n else n,
            .exponent = p.exponent + @as(i32, @intCast(p.high.len + p.low.len - used)),
        };
    }
};

// Subtract the two products before rounding. If aligning them overflows
// 512 bits, their magnitudes differ by more than 24 orders and the
// ordinary binary128 subtraction has no cancellation to recover.
pub fn crossComponent(axis: [3][]const u8, ref: [3][]const u8, j: usize, k: usize, binary: f128) ?f128 {
    const aj = Ratio.read(axis[j]) orelse return null;
    const ak = Ratio.read(axis[k]) orelse return null;
    const bj = Ratio.read(ref[j]) orelse return null;
    const bk = Ratio.read(ref[k]) orelse return null;
    var lhs = @as(i512, aj.coefficient) * bk.coefficient;
    var rhs = @as(i512, ak.coefficient) * bj.coefficient;
    const le = aj.exponent + bk.exponent;
    const re = ak.exponent + bj.exponent;
    if (le != re) {
        const factor = std.math.powi(i512, 10, @abs(le - re)) catch return binary;
        const larger_exponent = if (le > re) &lhs else &rhs;
        larger_exponent.* = std.math.mul(i512, larger_exponent.*, factor) catch return binary;
    }
    if (lhs == rhs) return 0;
    const diff = std.math.sub(i512, lhs, rhs) catch return null;
    var buf: [176]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}e{d}", .{ diff, @min(le, re) }) catch unreachable;
    return std.fmt.parseFloat(f128, text) catch null;
}

// |component| < 10^38, so norm squares and cross components fit in
// i256. Even after multiplying by 10^24 the fourth powers fit in i640.
noinline fn product(a: i256, b: i256) i640 {
    return @as(i640, a) * b;
}

/// Return null only when dropped digits could change the decision.
pub fn above(axis: [3][]const u8, ref: [3][]const u8) ?bool {
    const a = Vector.parse(axis) orelse return null;
    const b = Vector.parse(ref) orelse return null;
    // Truncation toward zero loses < 1 per component, hence < 2*scale
    // per product, < 4*scale per cross component and < 6*scale per norm².
    const da: i256 = if (a.truncated) 6 * scale else 0;
    const db: i256 = if (b.truncated) 6 * scale else 0;
    const dc: i256 = if (a.truncated or b.truncated) 4 * scale else 0;
    var lower: i640 = 0;
    var upper: i640 = 0;
    for (0..3) |i| {
        const c: i256 = @intCast(@abs(a.crossComponent(b, i)));
        const lo: i256 = @max(c - dc, 0);
        const hi = c + dc;
        lower += product(lo, lo);
        upper += product(hi, hi);
    }
    const aa = a.squared();
    const bb = b.squared();
    const factor = 1_000_000_000_000_000_000_000_000;
    if (lower * factor > product(aa + da, bb + db)) return true;
    if (upper * factor <= product(aa, bb)) return false;
    return null;
}

test "direction cutoff resolves tiny tails and preserves an unresolved boundary" {
    const t = std.testing;
    const a = [3][]const u8{ "1.", "1.", "0." };
    try t.expectEqual(false, above(a, .{ "3.000000000003", "2.999999999997", "0." }));
    try t.expectEqual(true, above(a, .{ "3.000000000003", "2.999999999997", "1.E-23" }));
    try t.expectEqual(true, above(.{ "+01.000000000002e+280", "1000000000001.E268", "0." }, .{
        "0.999999999998e-300", "0.999999999999e-300", "1.E-320",
    }));
    try t.expectEqual(@as(?bool, null), above(.{ "1.", "0.", "0." }, .{
        "1.", "1.00000000000000000000000050000000000000001E-12", "0.",
    }));
}
