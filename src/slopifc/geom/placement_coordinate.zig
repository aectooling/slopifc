//! A unit direction can act on a displacement of millions of metres.
//! Keep the rounding remainder until after subtracting two positions.
const std = @import("std");
const Decimal = @import("../parser/step_decimal.zig");
const Coordinate = @This();

hi: f128 = 0,
lo: f128 = 0,

// TwoSum recovers the roundoff even when the operands nearly cancel.
fn sum(a: f128, b: f128) Coordinate {
    const s = a + b;
    const v = s - a;
    return .{ .hi = s, .lo = (a - (s - v)) + (b - v) };
}

pub fn add(a: Coordinate, b: Coordinate) Coordinate {
    if (a.hi == 0) return b;
    if (b.hi == 0) return a;
    const s = sum(a.hi, b.hi);
    return sum(s.hi, s.lo + (a.lo + b.lo));
}

pub fn sub(a: Coordinate, b: Coordinate) Coordinate {
    return a.add(.{ .hi = -b.hi, .lo = -b.lo });
}

pub fn mul(a: Coordinate, b: f128) Coordinate {
    if (b == 1 or a.hi == 0) return a;
    if (b == -1) return .{ .hi = -a.hi, .lo = -a.lo };
    const p = a.hi * b;
    return sum(p, @mulAdd(f128, a.hi, b, -p) + a.lo * b);
}

pub fn product(a: Coordinate, b: Coordinate) Coordinate {
    const p = a.mul(b.hi);
    return if (b.lo == 0) p else p.add(.{ .hi = a.hi * b.lo });
}

pub fn div(a: Coordinate, b: Coordinate) Coordinate {
    const q = a.hi / b.hi;
    const remainder = @mulAdd(f128, -q, b.hi, a.hi) + (a.lo - q * b.lo);
    return sum(q, remainder / b.hi);
}

// All powers in the table and all 32-digit chunks are exact in binary128.
const powers = blk: {
    var result: [33]f128 = undefined;
    result[0] = 1;
    for (1..result.len) |i| result[i] = result[i - 1] * 10;
    break :blk result;
};

fn scale(a: Coordinate, exponent: i32) Coordinate {
    var n = @abs(exponent);
    var v = a;
    while (n != 0) {
        const chunk = @min(32, n);
        const factor = powers[chunk];
        v = if (exponent < 0) v.div(.{ .hi = factor }) else v.mul(factor);
        n -= chunk;
    }
    return v;
}

/// The token has already passed the finite STEP number check. Preserve
/// up to 64 significant digits, independently of padding and exponent.
pub fn fromStep(value: f128, token: []const u8) Coordinate {
    const simple: Coordinate = .{ .hi = value };
    if (value == 0 or token.len == 0 or
        (@abs(value) < 0x1p53 and token[token.len - 1] == '.')) return simple;
    const p = Decimal.parts(token) orelse return simple;
    var chunks: [2]u128 = .{ 0, 0 };
    var used: usize = 0;
    for ([_][]const u8{ p.high, p.low }) |part| {
        for (part[0..@min(64 - used, part.len)]) |digit| {
            chunks[used / 32] = chunks[used / 32] * 10 + (digit - '0');
            used += 1;
        }
    }
    const exponent = p.exponent + @as(i32, @intCast(p.high.len + p.low.len - used));
    // A nonzero finite binary64 input needs at most 324 + 64 places.
    if (@abs(exponent) > 388) return simple;
    var v: Coordinate = .{ .hi = @floatFromInt(chunks[0]) };
    if (used > 32) v = v.mul(powers[used - 32]).add(.{ .hi = @floatFromInt(chunks[1]) });
    if (p.negative) v = v.mul(-1);
    return v.scale(exponent);
}

pub fn fromDecimal(d: Decimal) Coordinate {
    // Only finite binary64 scales and spans need the compensated path.
    // Bound the number of chunks even for an extreme input exponent.
    if (@abs(d.exponent) > 388) return .{ .hi = d.toFloat(f128) };
    const n = @abs(d.coefficient);
    const high: u64 = @truncate(n >> 64);
    const low: u64 = @truncate(n);
    const v = sum(@as(f128, @floatFromInt(high)) * 0x1p64, @floatFromInt(low));
    return (if (d.coefficient < 0) v.mul(-1) else v).scale(d.exponent);
}
