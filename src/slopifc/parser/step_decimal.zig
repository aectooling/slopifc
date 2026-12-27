//! Bounded decimal arithmetic for STEP units and coordinates.
//! Keep coefficient * 10^exponent exact or return null. No allocation
//! or work proportional to an input exponent.
const std = @import("std");
const Tokenizer = @import("step_tokenizer.zig").LazyTokenizer;
const Decimal = @This();

coefficient: i128 = 0,
exponent: i32 = 0,

pub const one: Decimal = .{ .coefficient = 1 };

// lazy.scan parses integers strictly, but its floating-point fallback also
// accepts Zig spellings such as 1_0. and 0x1.0p1. Require one STEP real.
pub fn validReal(text: []const u8) bool {
    if (text.len == 2 and std.ascii.isDigit(text[0]) and text[1] == '.') return true;
    var tokens = Tokenizer.init(text);
    return (tokens.next() catch return false) == .real and tokens.position() == text.len;
}

// Keep the significant digits as two slices around the decimal point. Even
// coefficients too wide for arithmetic need spelling-independent evidence.
const Parts = struct {
    negative: bool = false,
    high: []const u8 = "",
    low: []const u8 = "",
    exponent: i32 = 0,
};

// The caller has already validated the STEP number. Normalize before
// bounding the exponent: a long run of zeros can cancel an explicit
// exponent, or pad a short coefficient without changing its value.
pub fn parts(text: []const u8) ?Parts {
    const end = std.mem.indexOfAny(u8, text, "eE") orelse text.len;
    if (end == 0 or end > std.math.maxInt(u32)) return null;
    const mantissa = text[0..end];
    var exponent: i64 = if (end == text.len) 0 else std.fmt.parseInt(i32, text[end + 1 ..], 10) catch return null;
    const start: usize = @intFromBool(mantissa[0] == '-' or mantissa[0] == '+');
    const point = std.mem.indexOfScalar(u8, mantissa, '.') orelse end;
    var high = std.mem.trimStart(u8, mantissa[start..point], "0");
    var low = if (point == end) "" else std.mem.trimEnd(u8, mantissa[point + 1 ..], "0");
    exponent -= @intCast(low.len);
    if (high.len == 0) {
        low = std.mem.trimStart(u8, low, "0");
        if (low.len == 0) return .{};
    } else if (low.len == 0) {
        const trimmed = std.mem.trimEnd(u8, high, "0");
        exponent += @intCast(high.len - trimmed.len);
        high = trimmed;
    }
    // Leave room for eight conversion factors, shifts and exponent
    // differences in i32, including the digits dropped by a ratio.
    const limit = std.math.maxInt(i32) / 32;
    if (@abs(exponent) > limit or high.len + low.len > limit) return null;
    return .{ .negative = mantissa[0] == '-', .high = high, .low = low, .exponent = @intCast(exponent) };
}

pub fn parse(text: []const u8) ?Decimal {
    const p = parts(text) orelse return null;
    var coefficient: i128 = 0;
    for ([_][]const u8{ p.high, p.low }) |digits| for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        coefficient = std.math.mul(i128, coefficient, 10) catch return null;
        coefficient = std.math.add(i128, coefficient, c - '0') catch return null;
    };
    return .{ .coefficient = if (p.negative) -coefficient else coefficient, .exponent = p.exponent };
}

pub fn fromFloat(value: f64) ?Decimal {
    if (!std.math.isFinite(value)) return null;
    var buf: [64]u8 = undefined;
    return parse(std.fmt.bufPrint(&buf, "{e}", .{value}) catch unreachable);
}

/// Divide without rounding. A ratio terminates exactly when its reduced
/// denominator has no prime factors other than two and five.
pub fn divideExact(self: Decimal, divisor: Decimal) ?Decimal {
    if (divisor.coefficient <= 0) return null;
    if (self.coefficient == 0) return .{};
    const common: i128 = @intCast(std.math.gcd(@abs(self.coefficient), @abs(divisor.coefficient)));
    var n: Decimal = .{
        .coefficient = @divExact(self.coefficient, common),
        .exponent = self.exponent - divisor.exponent,
    };
    var d = @divExact(divisor.coefficient, common);
    // Factors of two and five can be absorbed into a finite decimal.
    inline for (.{ 2, 5 }) |prime| {
        while (@rem(d, prime) == 0) {
            d = @divExact(d, prime);
            n = n.mul(.{ .coefficient = 10 / prime, .exponent = -1 }) orelse return null;
        }
    }
    return if (d == 1) n else null;
}

pub fn ratio(self: Decimal, divisor: Decimal) f64 {
    if (std.meta.eql(divisor, one)) return self.toFloat(f64);
    return @floatCast(self.toFloat(f128) / divisor.toFloat(f128));
}

fn normalized(coefficient: i128, exponent: i32) Decimal {
    if (coefficient == 0) return .{};
    var result: Decimal = .{ .coefficient = coefficient, .exponent = exponent };
    while (@rem(result.coefficient, 10) == 0) {
        result.coefficient = @divExact(result.coefficient, 10);
        result.exponent += 1;
    }
    return result;
}

pub fn mul(a: Decimal, b: Decimal) ?Decimal {
    return normalized(std.math.mul(i128, a.coefficient, b.coefficient) catch return null, a.exponent + b.exponent);
}

// Comparing two valid ratios must not require either cross product to fit
// back into a coefficient. Two i128s always multiply exactly in i256.
pub fn equalProducts(a: Decimal, b: Decimal, c: Decimal, d: Decimal) bool {
    const lhs = @as(i256, a.coefficient) * b.coefficient;
    const rhs = @as(i256, c.coefficient) * d.coefficient;
    if (lhs == 0 or rhs == 0) return lhs == rhs;
    const difference = (a.exponent + b.exponent) - (c.exponent + d.exponent);
    if (difference == 0) return lhs == rhs;
    const power = std.math.powi(i256, 10, @abs(difference)) catch return false;
    const aligned_product = std.math.mul(i256, if (difference > 0) lhs else rhs, power) catch return false;
    return aligned_product == if (difference > 0) rhs else lhs;
}

/// Coefficient at a common exponent no greater than this number's.
pub fn aligned(self: Decimal, exponent: i32) ?i128 {
    const power = std.math.powi(i128, 10, self.exponent - exponent) catch return null;
    return std.math.mul(i128, self.coefficient, power) catch null;
}

pub fn sub(a: Decimal, b: Decimal) ?Decimal {
    if (b.coefficient == 0) return a;
    const exponent = if (a.coefficient == 0) b.exponent else @min(a.exponent, b.exponent);
    const lhs = if (a.coefficient == 0) 0 else a.aligned(exponent) orelse return null;
    const rhs = b.aligned(exponent) orelse return null;
    const result = std.math.sub(i128, lhs, rhs);
    return normalized(result catch return null, exponent);
}

// Let the float parser round the entire number once, including subnormals.
pub fn toFloat(self: Decimal, comptime T: type) T {
    if (self.coefficient == 0) return 0;
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}e{d}", .{ self.coefficient, self.exponent }) catch unreachable;
    return std.fmt.parseFloat(T, text) catch unreachable;
}
