//! Bounded decimal arithmetic for STEP conversion factors and offsets.
//! Keep coefficient * 10^exponent exact, or let the caller mark the unit
//! unresolved. No allocation or work proportional to an input exponent.
const std = @import("std");
const Decimal = @This();

coefficient: i128 = 0,
exponent: i32 = 0,

// The caller has already validated the STEP number. Limit each exponent
// and mantissa length to i16 so eight factors and a shift fit easily in i32.
pub fn parse(text: []const u8) ?Decimal {
    const end = std.mem.indexOfAny(u8, text, "eE") orelse text.len;
    if (end == 0 or end > std.math.maxInt(i16)) return null;
    const mantissa = text[0..end];
    var exponent: i32 = if (end == text.len) 0 else std.fmt.parseInt(i16, text[end + 1 ..], 10) catch return null;
    if (std.mem.indexOfScalar(u8, mantissa, '.')) |point| exponent -= @intCast(end - point - 1);
    const start: usize = @intFromBool(mantissa[0] == '-' or mantissa[0] == '+');
    const digits = std.mem.trimEnd(u8, mantissa[start..], "0");
    exponent += @intCast(end - start - digits.len);
    var coefficient: i128 = 0;
    for (digits) |c| {
        if (c == '.') continue;
        if (!std.ascii.isDigit(c)) return null;
        coefficient = std.math.mul(i128, coefficient, 10) catch return null;
        coefficient = std.math.add(i128, coefficient, c - '0') catch return null;
    }
    return normalized(if (mantissa[0] == '-') -coefficient else coefficient, exponent);
}

pub fn fromFloat(value: f64) ?Decimal {
    if (!std.math.isFinite(value)) return null;
    var buf: [64]u8 = undefined;
    return parse(std.fmt.bufPrint(&buf, "{e}", .{value}) catch unreachable);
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

fn aligned(self: Decimal, exponent: i32) ?i128 {
    const power = std.math.powi(i128, 10, self.exponent - exponent) catch return null;
    return std.math.mul(i128, self.coefficient, power) catch null;
}

pub fn sub(a: Decimal, b: Decimal) ?Decimal {
    if (b.coefficient == 0) return a;
    const exponent = if (a.coefficient == 0) b.exponent else @min(a.exponent, b.exponent);
    const lhs = if (a.coefficient == 0) 0 else a.aligned(exponent) orelse return null;
    const rhs = b.aligned(exponent) orelse return null;
    return normalized(std.math.sub(i128, lhs, rhs) catch return null, exponent);
}

// Let the float parser round the entire number once, including subnormals.
pub fn toFloat(self: Decimal, comptime T: type) T {
    if (self.coefficient == 0) return 0;
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}e{d}", .{ self.coefficient, self.exponent }) catch unreachable;
    return std.fmt.parseFloat(T, text) catch unreachable;
}
