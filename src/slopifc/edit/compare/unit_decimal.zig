//! Bounded decimal arithmetic for STEP conversion factors and offsets.
//! Keep coefficient * 10^exponent exact, or let the caller mark the unit
//! unresolved. No allocation or work proportional to an input exponent.
const std = @import("std");
const Decimal = @This();

coefficient: i128 = 0,
exponent: i32 = 0,

pub const one: Decimal = .{ .coefficient = 1 };

// Keep the significant digits as two slices around the decimal point. Even
// coefficients too wide for arithmetic need spelling-independent evidence.
const Parts = struct {
    negative: bool = false,
    high: []const u8 = "",
    low: []const u8 = "",
    exponent: i32 = 0,
};

// The caller has already validated the STEP number. Limit each exponent
// and mantissa length to i16 so eight factors and a shift fit easily in i32.
pub fn parts(text: []const u8) ?Parts {
    const end = std.mem.indexOfAny(u8, text, "eE") orelse text.len;
    if (end == 0 or end > std.math.maxInt(i16)) return null;
    const mantissa = text[0..end];
    var exponent: i32 = if (end == text.len) 0 else std.fmt.parseInt(i16, text[end + 1 ..], 10) catch return null;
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
    return .{ .negative = mantissa[0] == '-', .high = high, .low = low, .exponent = exponent };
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

/// Write this ratio as n / d with a decimal n and the smallest integer d.
/// Return the factor shared with the offset's divisor separately, since
/// that factor need not divide the offset numerator.
pub fn reduce(self: Decimal, divisor: Decimal) ?struct { numerator: Decimal, denominator: Decimal, shared: Decimal } {
    if (divisor.coefficient <= 0) return null;
    if (self.coefficient == 0) return .{ .numerator = .{}, .denominator = one, .shared = divisor };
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
    return .{
        .numerator = n,
        .denominator = .{ .coefficient = d },
        .shared = .{ .coefficient = @divExact(divisor.coefficient, d), .exponent = divisor.exponent },
    };
}

/// Only a terminating decimal can be carried into the next local unit
/// without rounding. Otherwise the contribution stays in SI.
pub fn divideExact(self: Decimal, divisor: Decimal) ?Decimal {
    const reduced = self.reduce(divisor) orelse return null;
    return if (reduced.denominator.coefficient == 1) reduced.numerator else null;
}

// Shortest binary64 decimals have at most 17 significant digits. Work
// with the mantissa in [0.1, 1) so SI prefixes cannot change the test.
fn shortMantissa(self: Decimal) ?struct { value: Decimal, power: u128 } {
    if (self.coefficient <= 0 or self.coefficient >= 100_000_000_000_000_000) return null;
    var value: Decimal = .{ .coefficient = self.coefficient };
    var power: u128 = 1;
    while (power <= self.coefficient) : (power *= 10) value.exponent -= 1;
    return .{ .value = value, .power = power };
}

pub fn hasShortestMantissa(self: Decimal) bool {
    const mantissa = self.shortMantissa() orelse return false;
    const roundtrip = fromFloat(mantissa.value.toFloat(f64)) orelse return false;
    return std.meta.eql(roundtrip, mantissa.value);
}

/// Recover a short decimal divisor only when its reciprocal reproduces
/// all significant digits of the composed scale, both at its last digit and
/// as the shortest binary64 spelling of its mantissa in [0.1, 1).
/// For c * 10^e, try 10^k / d rounded to integer c.
/// With d² <= c there is at most one such rational: distinct fractions
/// with these denominators differ by >= 1/c after scaling c into [0.1,1).
/// This excludes apparent reciprocals such as (1+x)(1-x) losing x².
pub fn roundedDivisor(self: Decimal) ?Decimal {
    if (self.coefficient == 1) return null;
    const mantissa = self.shortMantissa() orelse return null;
    const c: u128 = @intCast(self.coefficient);
    var power = mantissa.power;
    var exponent: i32 = 0;
    while (true) : ({
        power *= 10;
        exponent -= 1;
    }) {
        const d = (power + c / 2) / c;
        if (d * d > c) return null;
        const product = d * c;
        if (product == power) return null; // Already exact.
        const error_digits = @max(power, product) - @min(power, product);
        if (2 * error_digits > d) continue;
        // A power of ten can change how the binary64 division rounds.
        // Check the mantissa once and restore the decimal exponent exactly.
        var divisor: Decimal = .{ .coefficient = @intCast(d), .exponent = exponent };
        const roundtrip = fromFloat(1 / divisor.toFloat(f64)) orelse return null;
        if (!std.meta.eql(roundtrip, mantissa.value)) return null;
        divisor.exponent += mantissa.value.exponent - self.exponent;
        return divisor;
    }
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

fn aligned(self: Decimal, exponent: i32) ?i128 {
    const power = std.math.powi(i128, 10, self.exponent - exponent) catch return null;
    return std.math.mul(i128, self.coefficient, power) catch null;
}

pub fn sub(a: Decimal, b: Decimal) ?Decimal {
    return combine(a, b, true);
}

pub fn add(a: Decimal, b: Decimal) ?Decimal {
    return combine(a, b, false);
}

fn combine(a: Decimal, b: Decimal, comptime subtract: bool) ?Decimal {
    if (b.coefficient == 0) return a;
    const exponent = if (a.coefficient == 0) b.exponent else @min(a.exponent, b.exponent);
    const lhs = if (a.coefficient == 0) 0 else a.aligned(exponent) orelse return null;
    const rhs = b.aligned(exponent) orelse return null;
    const result = if (subtract) std.math.sub(i128, lhs, rhs) else std.math.add(i128, lhs, rhs);
    return normalized(result catch return null, exponent);
}

// Let the float parser round the entire number once, including subnormals.
pub fn toFloat(self: Decimal, comptime T: type) T {
    if (self.coefficient == 0) return 0;
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}e{d}", .{ self.coefficient, self.exponent }) catch unreachable;
    return std.fmt.parseFloat(T, text) catch unreachable;
}
