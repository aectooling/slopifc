//! Width-preserving canonical STEP REAL formatting.
const std = @import("std");
const builtin = @import("builtin");

/// Canonical REAL spelling for an exact EXPRESS integer, even beyond 2^53.
pub fn encodeInteger(value: i64, out: *[21]u8) []const u8 {
    var mantissa = @abs(value);
    var exponent: i32 = 0;
    while (mantissa != 0 and mantissa % 10 == 0) {
        mantissa /= 10;
        exponent += 1;
    }
    const len = formatCanonicalFromDecimal(value < 0, mantissa, exponent, out);
    return out[0..len];
}

pub fn encode(comptime T: type, value: T, out: *[400]u8) ![]const u8 {
    const len = try encodeInto(T, value, out);
    return out[0..len];
}

/// Geometry columns retain their source width. The binary32 census found
/// one magnitude whose shortest spelling double-rounds through binary64.
pub fn encodeMesh(comptime T: type, value: T, out: *[400]u8) ![]const u8 {
    const len = try encodeMeshInto(T, value, out);
    return out[0..len];
}

pub fn encodeInto(comptime T: type, value: T, out: []u8) !usize {
    if (T != f32) return encodeMeshInto(T, value, out);
    if (!std.math.isFinite(value)) return error.NonFiniteReal;
    if (value == 0) return writeZeroCanonical(value, out);
    const d = shortestDecimal(f32, value);
    const len = formatCanonicalFromDecimal(d.sign, d.mantissa, d.exponent, out);
    const wide = try std.fmt.parseFloat(f64, out[0..len]);
    const narrowed: f32 = @floatCast(wide);
    if (@as(u32, @bitCast(narrowed)) != @as(u32, @bitCast(value))) {
        return encodeCompatibleF32Into(value, out);
    }
    return len;
}

pub fn encodeMeshInto(comptime T: type, value: T, out: []u8) !usize {
    if (!std.math.isFinite(value)) return error.NonFiniteReal;
    if (value == 0) return writeZeroCanonical(value, out);
    if (T == f32 and @as(u32, @bitCast(value)) & 0x7fff_ffff == 0x15ae43fd) {
        return encodeCompatibleF32Into(value, out);
    }
    const d = shortestDecimal(T, value);
    return formatCanonicalFromDecimal(d.sign, d.mantissa, d.exponent, out);
}

inline fn writeZeroCanonical(value: anytype, out: []u8) usize {
    if (std.math.signbit(value)) {
        out[0] = '-';
        out[1] = '0';
        out[2] = '.';
        return 3;
    }
    out[0] = '0';
    out[1] = '.';
    return 2;
}

pub const Decimal = struct { sign: bool, mantissa: u64, exponent: i32 };

/// Shortest round-trip decimal for a finite, non-zero f32 or f64 with trailing
/// decimal zeros already folded into `exponent`.
pub inline fn shortestDecimal(comptime T: type, value: T) Decimal {
    const neg = std.math.signbit(value);
    const abs_val = @abs(value);
    // Exact integer fast path: for 1 <= |v| < 1_000_000, both f32 and f64 have
    // ULP <= 0.0625, so the exact integer (with trailing zeros folded into exp)
    // is mathematically guaranteed to be the shortest round-trip decimal.
    // This avoids 128-bit Ryu multiplies on wasm32 for common integer coordinates.
    if (abs_val >= 1.0 and abs_val < 1_000_000.0 and @trunc(abs_val) == abs_val) {
        var m: u32 = @intFromFloat(abs_val);
        var exp: i32 = 0;
        while (m != 0) {
            const q = div10_u32(m);
            if (m - q * 10 != 0) break;
            m = q;
            exp += 1;
        }
        return .{ .sign = neg, .mantissa = m, .exponent = exp };
    }

    if (T == f32) {
        const d32 = f32ToDecimal(@bitCast(value));
        var m32: u32 = d32.mantissa;
        var exp32: i32 = d32.exponent;
        while (m32 != 0) {
            const q = div10_u32(m32);
            if (m32 - q * 10 != 0) break;
            m32 = q;
            exp32 += 1;
        }
        return .{ .sign = d32.sign, .mantissa = m32, .exponent = exp32 };
    }

    const I = @Int(.unsigned, @bitSizeOf(T));
    const tables = if (builtin.mode == .small)
        &std.fmt.float.Backend64_TablesSmall
    else
        &std.fmt.float.Backend64_TablesFull;
    const d = std.fmt.float.binaryToDecimal(
        u64,
        @as(I, @bitCast(value)),
        std.math.floatMantissaBits(T),
        std.math.floatExponentBits(T),
        false,
        tables,
    );
    var m: u64 = d.mantissa;
    var exp: i32 = d.exponent;
    while (m != 0 and m % 10 == 0) {
        m /= 10;
        exp += 1;
    }
    return .{ .sign = d.sign, .mantissa = m, .exponent = exp };
}

/// Format an unsigned 32-bit integer as base-10 ASCII into `dst`.
pub inline fn formatU32(dst: []u8, value: u32) usize {
    if (value < 10) {
        dst[0] = '0' + @as(u8, @intCast(value));
        return 1;
    }
    if (value < 100) {
        const pair = std.fmt.digits2(@intCast(value));
        dst[0] = pair[0];
        dst[1] = pair[1];
        return 2;
    }
    if (value < 1000) {
        // Exact for 0..43_599: floor(value * 5243 / 2^19) == value / 100.
        const q = (value * 5243) >> 19;
        const pair = std.fmt.digits2(@intCast(value - q * 100));
        dst[0] = '0' + @as(u8, @intCast(q));
        dst[1] = pair[0];
        dst[2] = pair[1];
        return 3;
    }
    if (value < 10_000) {
        const q = (value * 5243) >> 19;
        const hi = std.fmt.digits2(@intCast(q));
        const lo = std.fmt.digits2(@intCast(value - q * 100));
        dst[0] = hi[0];
        dst[1] = hi[1];
        dst[2] = lo[0];
        dst[3] = lo[1];
        return 4;
    }
    if (value < 100_000) {
        const q = div100_u32(value);
        const d0 = (q * 5243) >> 19;
        const mid = std.fmt.digits2(@intCast(q - d0 * 100));
        const lo = std.fmt.digits2(@intCast(value - q * 100));
        dst[0] = '0' + @as(u8, @intCast(d0));
        dst[1] = mid[0];
        dst[2] = mid[1];
        dst[3] = lo[0];
        dst[4] = lo[1];
        return 5;
    }
    var n = value;
    var buf: [10]u8 = undefined;
    var i: usize = buf.len;
    while (n >= 100) {
        const q = div100_u32(n);
        const pair = std.fmt.digits2(@intCast(n - q * 100));
        n = q;
        i -= 2;
        buf[i] = pair[0];
        buf[i + 1] = pair[1];
    }
    if (n >= 10) {
        const pair = std.fmt.digits2(@intCast(n));
        i -= 2;
        buf[i] = pair[0];
        buf[i + 1] = pair[1];
    } else {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(n));
    }
    const digits = buf[i..];
    @memcpy(dst[0..digits.len], digits);
    return digits.len;
}

/// Format an unsigned 64-bit integer as base-10 ASCII into `dst`.
pub inline fn formatU64(dst: []u8, value: u64) usize {
    if (value <= std.math.maxInt(u32)) return formatU32(dst, @intCast(value));
    var n = value;
    var buf: [20]u8 = undefined;
    var i: usize = buf.len;
    while (n >= 100) {
        const pair = std.fmt.digits2(@intCast(n % 100));
        n /= 100;
        i -= 2;
        buf[i] = pair[0];
        buf[i + 1] = pair[1];
    }
    if (n >= 10) {
        const pair = std.fmt.digits2(@intCast(n));
        i -= 2;
        buf[i] = pair[0];
        buf[i + 1] = pair[1];
    } else {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(n));
    }
    const digits = buf[i..];
    @memcpy(dst[0..digits.len], digits);
    return digits.len;
}

/// Plain fixed-point decimal formatting (matching `std.fmt.float.render(..., .{ .mode = .decimal })`)
/// for OBJ/DXF export when the decimal point stays within [-24, 24].
pub fn formatDecimalPlain(comptime T: type, value: T, out: []u8) ?usize {
    if (!std.math.isFinite(value)) return null;
    if (value == 0) {
        if (std.math.signbit(value)) {
            out[0] = '-';
            out[1] = '0';
            return 2;
        }
        out[0] = '0';
        return 1;
    }
    const neg = std.math.signbit(value);
    const abs_v = @abs(value);
    if (abs_v >= 1.0 and abs_v < 1_000_000.0 and @trunc(abs_v) == abs_v) {
        var p: usize = 0;
        if (neg) {
            out[0] = '-';
            p = 1;
        }
        return p + formatU32(out[p..], @intFromFloat(abs_v));
    }
    const d = shortestDecimal(T, value);
    var digit_buf: [20]u8 = undefined;
    const n = formatU64(&digit_buf, d.mantissa);
    const digits = digit_buf[0..n];
    const point: i32 = d.exponent + @as(i32, @intCast(n));
    if (point < -24 or point > 24) return null;
    var p: usize = 0;
    if (d.sign) {
        out[0] = '-';
        p = 1;
    }
    if (point <= 0) {
        out[p] = '0';
        out[p + 1] = '.';
        p += 2;
        const zeros: usize = @intCast(-point);
        @memset(out[p..][0..zeros], '0');
        p += zeros;
        @memcpy(out[p..][0..n], digits);
        p += n;
    } else if (point >= n) {
        @memcpy(out[p..][0..n], digits);
        p += n;
        const zeros = @as(usize, @intCast(point)) - n;
        @memset(out[p..][0..zeros], '0');
        p += zeros;
    } else {
        const k: usize = @intCast(point);
        @memcpy(out[p..][0..k], digits[0..k]);
        p += k;
        out[p] = '.';
        p += 1;
        @memcpy(out[p..][0 .. n - k], digits[k..n]);
        p += n - k;
    }
    return p;
}

const F32Decimal = struct { mantissa: u32, exponent: i32, sign: bool };

const f32_pow5_inv_bitcount = 59;
const f32_pow5_bitcount = 61;

fn pow5Bits32(e: u32) u32 {
    return (((e * 1217359) >> 19) + 1);
}

fn log10Pow2_32(e: u32) u32 {
    return (e * 78913) >> 18;
}

fn log10Pow5_32(e: u32) u32 {
    return (e * 732923) >> 20;
}

const f32_pow5_inv_table: [31]u64 = blk: {
    @setEvalBranchQuota(10000);
    var table: [31]u64 = undefined;
    var p5: u256 = 1;
    for (0..31) |q| {
        const b: u32 = pow5Bits32(@intCast(q));
        const k: u32 = f32_pow5_inv_bitcount + b - 1;
        const val: u256 = (@as(u256, 1) << @intCast(k)) / p5 + 1;
        table[q] = @intCast(val);
        p5 *= 5;
    }
    break :blk table;
};

const f32_pow5_table: [48]u64 = blk: {
    @setEvalBranchQuota(10000);
    var table: [48]u64 = undefined;
    var p5: u256 = 1;
    for (0..48) |i| {
        const b: i32 = @intCast(pow5Bits32(@intCast(i)));
        const k: i32 = b - f32_pow5_bitcount;
        const val: u256 = if (k >= 0) (p5 >> @intCast(k)) else (p5 << @intCast(-k));
        table[i] = @intCast(val);
        p5 *= 5;
    }
    break :blk table;
};

inline fn div10_u32(v: u32) u32 {
    return @intCast((@as(u64, v) * 0xcccc_cccd) >> 35);
}

inline fn div100_u32(v: u32) u32 {
    return @intCast((@as(u64, v) * 0x51eb_851f) >> 37);
}

/// Exact floor(v / 10) for 0 <= v <= 7_000_000_000 without 64-bit hardware division.
inline fn div10_u33(v: u64) u64 {
    return ((v >> 1) * 0xcccc_cccd) >> 34;
}

const MulShiftTriple = struct { vr: u64, vp: u64, vm: u64 };

/// Compute mulShift32 for (mv, mv + 2, mv - 1 - mm_shift) using only 2 u64
/// multiplies instead of 6, deriving vp and vm by exact shift/add deltas.
inline fn mulShift32Triple(mv: u32, mm_shift: u32, factor: u64, shift: u32) MulShiftTriple {
    const factor_lo: u64 = factor & 0xffff_ffff;
    const factor_hi: u64 = factor >> 32;
    const bits0 = @as(u64, mv) * factor_lo;
    const bits1 = @as(u64, mv) * factor_hi;
    const sh: u6 = @intCast(shift - 32);

    const sum_v = (bits0 >> 32) + bits1;
    const f2_lo = factor_lo << 1;
    const f2_hi = factor_hi << 1;
    const sum_p = ((bits0 + f2_lo) >> 32) + bits1 + f2_hi;
    const fm_lo = if (mm_shift != 0) f2_lo else factor_lo;
    const fm_hi = if (mm_shift != 0) f2_hi else factor_hi;
    const sum_m = ((bits0 - fm_lo) >> 32) + (bits1 - fm_hi);
    return .{
        .vr = sum_v >> sh,
        .vp = sum_p >> sh,
        .vm = sum_m >> sh,
    };
}

inline fn multipleOfPowerOf5_32(value: u32, p: u32) bool {
    var v = value;
    var count: u32 = 0;
    while (count < p) : (count += 1) {
        if (v % 5 != 0) return false;
        v /= 5;
    }
    return true;
}

inline fn multipleOfPowerOf2_32(value: u32, p: u32) bool {
    return (value & ((@as(u32, 1) << @intCast(p)) - 1)) == 0;
}

/// Pure 32/64-bit Ryu conversion for finite non-zero f32 values. Avoids all
/// 128-bit `__multi3` libcalls and 64-bit divisions on wasm32.
fn f32ToDecimal(bits: u32) F32Decimal {
    const ieee_sign = (bits >> 31) != 0;
    const ieee_mantissa = bits & ((@as(u32, 1) << 23) - 1);
    const ieee_exponent = (bits >> 23) & 0xff;

    var e2: i32 = undefined;
    var m2: u32 = undefined;
    if (ieee_exponent == 0) {
        e2 = 1 - 127 - 23 - 2;
        m2 = ieee_mantissa;
    } else {
        e2 = @as(i32, @intCast(ieee_exponent)) - 127 - 23 - 2;
        m2 = (@as(u32, 1) << 23) | ieee_mantissa;
    }
    const even = (m2 & 1) == 0;
    const accept_bounds = even;
    const mv: u32 = 4 * m2;
    const mm_shift: u32 = @intFromBool(ieee_mantissa != 0 or ieee_exponent == 0);

    var vr: u64 = undefined;
    var vp: u64 = undefined;
    var vm: u64 = undefined;
    var e10: i32 = undefined;
    var vm_is_trailing_zeros = false;
    var vr_is_trailing_zeros = false;
    if (e2 >= 0) {
        const q: u32 = log10Pow2_32(@intCast(e2)) - @intFromBool(e2 > 3);
        e10 = @intCast(q);
        const k: i32 = @intCast(f32_pow5_inv_bitcount + pow5Bits32(q) - 1);
        const shift: u32 = @intCast(-e2 + @as(i32, @intCast(q)) + k);
        const factor = f32_pow5_inv_table[q];
        const t = mulShift32Triple(mv, mm_shift, factor, shift);
        vr = t.vr;
        vp = t.vp;
        vm = t.vm;
        if (q == 0) {
            vr_is_trailing_zeros = true;
            if (accept_bounds) {
                vm_is_trailing_zeros = true;
            } else {
                vp -= 1;
            }
        } else if (q <= 11) {
            if (mv % 5 == 0) {
                vr_is_trailing_zeros = multipleOfPowerOf5_32(mv, q);
            } else if (accept_bounds) {
                vm_is_trailing_zeros = multipleOfPowerOf5_32(mv - 1 - mm_shift, q);
            } else {
                vp -= @intFromBool(multipleOfPowerOf5_32(mv + 2, q));
            }
        }
    } else {
        const neg_e2: u32 = @intCast(-e2);
        const q: u32 = log10Pow5_32(neg_e2) - @intFromBool(neg_e2 > 1);
        e10 = @as(i32, @intCast(q)) + e2;
        const i: u32 = neg_e2 - q;
        const k: i32 = @as(i32, @intCast(pow5Bits32(i))) - f32_pow5_bitcount;
        const shift: u32 = @intCast(@as(i32, @intCast(q)) - k);
        const factor = f32_pow5_table[i];
        const t = mulShift32Triple(mv, mm_shift, factor, shift);
        vr = t.vr;
        vp = t.vp;
        vm = t.vm;
        if (q <= 1) {
            vr_is_trailing_zeros = true;
            if (accept_bounds) {
                vm_is_trailing_zeros = q == 0 or mm_shift == 1;
            } else {
                vp -= 1;
            }
        } else if (q < 31) {
            vr_is_trailing_zeros = multipleOfPowerOf2_32(mv, q);
        }
    }

    var removed: u32 = 0;
    var last_removed_digit: u8 = 0;
    {
        const vp_d10 = div10_u33(vp);
        const vm_d10 = div10_u33(vm);
        if (vp_d10 > vm_d10) {
            // First reduction shrinks vr/vp/vm into u32 range without 64-bit hardware division.
            vm_is_trailing_zeros = vm_is_trailing_zeros and (vm - vm_d10 * 10 == 0);
            vr_is_trailing_zeros = vr_is_trailing_zeros and last_removed_digit == 0;
            const vr_d10 = div10_u33(vr);
            last_removed_digit = @intCast(vr - vr_d10 * 10);
            vr = vr_d10;
            vp = vp_d10;
            vm = vm_d10;
            removed += 1;
        }
    }
    var vr32: u32 = @intCast(vr);
    var vp32: u32 = @intCast(vp);
    var vm32: u32 = @intCast(vm);
    while (true) {
        const vp_d10 = div10_u32(vp32);
        const vm_d10 = div10_u32(vm32);
        if (vp_d10 <= vm_d10) break;
        vm_is_trailing_zeros = vm_is_trailing_zeros and (vm32 - vm_d10 * 10 == 0);
        vr_is_trailing_zeros = vr_is_trailing_zeros and last_removed_digit == 0;
        const vr_d10 = div10_u32(vr32);
        last_removed_digit = @intCast(vr32 - vr_d10 * 10);
        vr32 = vr_d10;
        vp32 = vp_d10;
        vm32 = vm_d10;
        removed += 1;
    }
    if (vm_is_trailing_zeros) {
        while (true) {
            const vm_d10 = div10_u32(vm32);
            if (vm32 - vm_d10 * 10 != 0) break;
            vr_is_trailing_zeros = vr_is_trailing_zeros and last_removed_digit == 0;
            const vr_d10 = div10_u32(vr32);
            last_removed_digit = @intCast(vr32 - vr_d10 * 10);
            vr32 = vr_d10;
            vp32 = div10_u32(vp32);
            vm32 = vm_d10;
            removed += 1;
        }
    }
    if (vr_is_trailing_zeros and last_removed_digit == 5 and (vr32 & 1) == 0) {
        last_removed_digit = 4;
    }
    return .{
        .mantissa = vr32 + @intFromBool((vr32 == vm32 and (!accept_bounds or !vm_is_trailing_zeros)) or last_removed_digit >= 5),
        .exponent = e10 + @as(i32, @intCast(removed)),
        .sign = ieee_sign,
    };
}

noinline fn encodeCompatibleF32Into(value: f32, out: []u8) !usize {
    @branchHint(.cold);
    var digits: [24]u8 = undefined;
    const count = formatU64(&digits, shortestDecimal(f32, value).mantissa);
    var tmp: [400]u8 = undefined;
    const encoded = try compatibleF32(value, count, &tmp);
    @memcpy(out[0..encoded.len], encoded);
    return encoded.len;
}

inline fn formatCanonicalFromDecimal(neg: bool, mantissa: u64, decimal_exp: i32, out: []u8) usize {
    var digit_buf: [20]u8 = undefined;
    const n = formatU64(&digit_buf, mantissa);
    const digits = digit_buf[0..n];
    const negative: usize = @intFromBool(neg);
    const point: i32 = decimal_exp + @as(i32, @intCast(n));
    const fixed_len = negative + n + 1 + if (point <= 0)
        @as(usize, @intCast(1 - point))
    else
        @as(usize, @intCast(@max(0, point - @as(i32, @intCast(n)))));
    var best = fixed_len;
    var split: usize = 0;
    // Scientific notation needs at least `negative + n + 3` chars; skip search when fixed is already <=.
    if (point < -1 or point > @as(i32, @intCast(n)) + 2) {
        for (1..n + 1) |k| {
            const len = negative + n + 2 + exponentLength(point - @as(i32, @intCast(k)));
            if (len < best) {
                best = len;
                split = k;
            }
        }
    }
    var p: usize = 0;
    if (neg) {
        out[0] = '-';
        p = 1;
    }
    if (split != 0) {
        @memcpy(out[p..][0..split], digits[0..split]);
        p += split;
        out[p] = '.';
        p += 1;
        @memcpy(out[p..][0 .. n - split], digits[split..n]);
        p += n - split;
        out[p] = 'E';
        p += 1;
        p += writeSignedExponent(out[p..], point - @as(i32, @intCast(split)));
        return p;
    }
    if (point <= 0) {
        out[p] = '0';
        out[p + 1] = '.';
        p += 2;
        const zeros: usize = @intCast(-point);
        @memset(out[p..][0..zeros], '0');
        p += zeros;
        @memcpy(out[p..][0..n], digits[0..n]);
        p += n;
    } else if (point >= n) {
        @memcpy(out[p..][0..n], digits[0..n]);
        p += n;
        const zeros = @as(usize, @intCast(point)) - n;
        @memset(out[p..][0..zeros], '0');
        p += zeros;
        out[p] = '.';
        p += 1;
    } else {
        const k: usize = @intCast(point);
        @memcpy(out[p..][0..k], digits[0..k]);
        p += k;
        out[p] = '.';
        p += 1;
        @memcpy(out[p..][0 .. n - k], digits[k..n]);
        p += n - k;
    }
    return p;
}

inline fn writeSignedExponent(out: []u8, exponent: i32) usize {
    var p: usize = 0;
    var mag: u32 = undefined;
    if (exponent < 0) {
        out[0] = '-';
        p = 1;
        mag = @intCast(-exponent);
    } else {
        mag = @intCast(exponent);
    }
    if (mag >= 100) {
        out[p] = '0' + @as(u8, @intCast(mag / 100));
        const pair = std.fmt.digits2(@intCast(mag % 100));
        out[p + 1] = pair[0];
        out[p + 2] = pair[1];
        return p + 3;
    }
    if (mag >= 10) {
        const pair = std.fmt.digits2(@intCast(mag));
        out[p] = pair[0];
        out[p + 1] = pair[1];
        return p + 2;
    }
    out[p] = '0' + @as(u8, @intCast(mag));
    return p + 1;
}

fn exponentLength(exponent: i32) usize {
    const magnitude = @abs(exponent);
    return 1 + @as(usize, @intFromBool(exponent < 0)) +
        @as(usize, @intFromBool(magnitude >= 10)) + @as(usize, @intFromBool(magnitude >= 100));
}

fn canonical(raw: []const u8, out: *[400]u8) ![]const u8 {
    const e = std.mem.indexOfScalar(u8, raw, 'e') orelse return error.InvalidFloat;
    const negative: usize = @intFromBool(raw[0] == '-');
    var digits: [24]u8 = undefined;
    var n: usize = 0;
    for (raw[negative..e]) |c| if (c != '.') {
        digits[n] = c;
        n += 1;
    };
    const exp_negative = raw[e + 1] == '-';
    var exponent: i32 = 0;
    for (raw[e + 1 + @as(usize, @intFromBool(exp_negative)) ..]) |c| exponent = 10 * exponent + c - '0';
    if (exp_negative) exponent = -exponent;
    const point = exponent + 1;
    const fixed_len = negative + n + 1 + if (point <= 0)
        @as(usize, @intCast(1 - point))
    else
        @as(usize, @intCast(@max(0, point - @as(i32, @intCast(n)))));
    var best = fixed_len;
    var split: usize = 0;
    // A shifted decimal point can shorten the exponent. Fixed wins ties.
    for (1..n + 1) |k| {
        const len = negative + n + 2 + exponentLength(point - @as(i32, @intCast(k)));
        if (len < best) {
            best = len;
            split = k;
        }
    }
    var p = negative;
    if (negative != 0) out[0] = '-';
    if (split != 0) {
        @memcpy(out[p..][0..split], digits[0..split]);
        p += split;
        out[p] = '.';
        p += 1;
        @memcpy(out[p..][0 .. n - split], digits[split..n]);
        p += n - split;
        out[p] = 'E';
        p += 1;
        const exp = try std.fmt.bufPrint(out[p..], "{d}", .{point - @as(i32, @intCast(split))});
        return out[0 .. p + exp.len];
    }
    if (point <= 0) {
        out[p] = '0';
        out[p + 1] = '.';
        p += 2;
        const zeros: usize = @intCast(-point);
        @memset(out[p..][0..zeros], '0');
        p += zeros;
        @memcpy(out[p..][0..n], digits[0..n]);
        p += n;
    } else if (point >= n) {
        @memcpy(out[p..][0..n], digits[0..n]);
        p += n;
        const zeros = @as(usize, @intCast(point)) - n;
        @memset(out[p..][0..zeros], '0');
        p += zeros;
        out[p] = '.';
        p += 1;
    } else {
        const k: usize = @intCast(point);
        @memcpy(out[p..][0..k], digits[0..k]);
        p += k;
        out[p] = '.';
        p += 1;
        @memcpy(out[p..][0 .. n - k], digits[k..n]);
        p += n - k;
    }
    return out[0..p];
}

fn bothF32(value: f32, text: []const u8) bool {
    const direct = std.fmt.parseFloat(f32, text) catch return false;
    const wide = std.fmt.parseFloat(f64, text) catch return false;
    const narrowed: f32 = @floatCast(wide);
    const bits: u32 = @bitCast(value);
    return @as(u32, @bitCast(direct)) == bits and @as(u32, @bitCast(narrowed)) == bits;
}

/// Only a shortest decimal lying on a binary64 rounding boundary needs this
/// cold path. Search the same digit count first, then add digits one at a time.
/// The rounded center and its neighbors cover either side of that boundary.
fn compatibleF32(value: f32, shortest_digits: usize, out: *[400]u8) ![]const u8 {
    const negative = std.math.signbit(value);
    var count = shortest_digits;
    while (count <= 9) : (count += 1) {
        var scratch: [64]u8 = undefined;
        // f32 is exact in f64. Round its decimal center to this precision;
        // do not serialize the full widened f64 significand.
        const center = try std.fmt.float.render(&scratch, @as(f64, value), .{ .precision = count - 1 });
        const exp_index = std.mem.indexOfScalar(u8, center, 'e').?;
        var mantissa: u64 = 0;
        var digits: i32 = 0;
        for (center[@intFromBool(negative)..exp_index]) |c| if (c != '.') {
            mantissa = mantissa * 10 + c - '0';
            digits += 1;
        };
        const exponent = (try std.fmt.parseInt(i32, center[exp_index + 1 ..], 10)) - digits + 1;
        var best: usize = out.len + 1;
        for ([_]i8{ 0, -1, 1 }) |offset| {
            if (offset == -1 and mantissa == 0) continue;
            var m = if (offset == -1) mantissa - 1 else if (offset == 1) mantissa + 1 else mantissa;
            var exp = exponent;
            while (m != 0 and m % 10 == 0) {
                m /= 10;
                exp += 1;
            }
            var spelling: [400]u8 = undefined;
            const len = formatCanonicalFromDecimal(negative, m, exp, &spelling);
            if (len < best and bothF32(value, spelling[0..len])) {
                @memcpy(out[0..len], spelling[0..len]);
                best = len;
            }
        }
        if (best <= out.len) return out[0..best];
    }
    return error.InvalidFloat;
}

test "real.encode matches render+canonical byte-for-byte on f32 and f64" {
    const f64_cases = [_]f64{
        0.0,               -0.0,      1.0,                    -1.0,
        2.0,               3.0,       10.0,                   100.0,
        1000.0,            10000.0,   100000.0,               1000000.0,
        999999.0,          -999999.0, 0.5,                    0.25,
        0.1,               0.01,      0.001,                  0.0001,
        0.00001,           1.25,      -12345.6789,            1.0 / 12345.0,
        3.141592653589793, 1e-10,     1e10,                   1e-308,
        1e308,             5e-324,    1.7976931348623157e308,
    };
    for (f64_cases) |v| {
        var out_fast: [400]u8 = undefined;
        var out_ref: [400]u8 = undefined;
        var scratch: [64]u8 = undefined;
        const fast = try encode(f64, v, &out_fast);
        const raw = try std.fmt.float.render(&scratch, v, .{});
        const ref = try canonical(raw, &out_ref);
        try std.testing.expectEqualStrings(ref, fast);
    }
    // Check f32 mesh fractions and the single double-rounding exception.
    var i: u32 = 0;
    while (i < 500) : (i += 1) {
        const v: f32 = @floatCast(@as(f64, @floatFromInt(i)) / 12345.0);
        var out_fast: [400]u8 = undefined;
        var out_ref: [400]u8 = undefined;
        var scratch: [64]u8 = undefined;
        const fast = try encodeMesh(f32, v, &out_fast);
        const raw = try std.fmt.float.render(&scratch, v, .{});
        const ref = try canonical(raw, &out_ref);
        try std.testing.expectEqualStrings(ref, fast);
    }
    const special: f32 = @bitCast(@as(u32, 0x15ae43fd));
    var out_special: [400]u8 = undefined;
    const encoded_special = try encode(f32, special, &out_special);
    try std.testing.expect(bothF32(special, encoded_special));

    // Broad sweep across all f32 exponents, subnormals, ties, and random bits.
    var prng: std.Random.DefaultPrng = .init(0x1fc_f32_5eed);
    const rand = prng.random();
    var exp_bits: u32 = 0;
    while (exp_bits < 255) : (exp_bits += 1) {
        const edge_mants = [_]u32{ 0, 1, 2, 3, 0x3fffff, 0x400000, 0x7ffffe, 0x7fffff };
        for (edge_mants) |mant| {
            const bits = (exp_bits << 23) | mant;
            if (bits == 0 or bits == 0x15ae43fd) continue;
            const v: f32 = @bitCast(bits);
            var out_fast: [400]u8 = undefined;
            var out_ref: [400]u8 = undefined;
            var scratch: [64]u8 = undefined;
            const fast = try encodeMesh(f32, v, &out_fast);
            const raw = try std.fmt.float.render(&scratch, v, .{});
            const ref = try canonical(raw, &out_ref);
            try std.testing.expectEqualStrings(ref, fast);
        }
    }
    var n: usize = 0;
    while (n < 10_000) : (n += 1) {
        const bits = rand.int(u32);
        if ((bits & 0x7f80_0000) == 0x7f80_0000) continue; // skip inf/nan
        if ((bits & 0x7fff_ffff) == 0x15ae43fd) continue;
        const v: f32 = @bitCast(bits);
        var out_fast: [400]u8 = undefined;
        var out_ref: [400]u8 = undefined;
        var scratch: [64]u8 = undefined;
        const fast = try encodeMesh(f32, v, &out_fast);
        const raw = try std.fmt.float.render(&scratch, v, .{});
        const ref = try canonical(raw, &out_ref);
        try std.testing.expectEqualStrings(ref, fast);
    }
}
