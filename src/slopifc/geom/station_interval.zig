//! Bounds on accumulated length for the inclusive polyline snap test.
//! Used when a length or the station comparison no longer fits Decimal.
const std = @import("std");
const Decimal = @import("../parser/step_decimal.zig");
const Interval = @This();

// One unit is 10^-93 times the leading power of ten of max(1, station).
// That leaves 18 guard places after 64 STEP digits and the 11-place
// allowance, including room to accumulate 4096 separate root remainders.
const places = 93;
const Int = i320;
const powers = blk: {
    var table: [places + 1]Int = undefined;
    table[0] = 1;
    for (1..table.len) |i| table[i] = table[i - 1] * 10;
    break :blk table;
};

scale: i32,
remaining: Int,
allowance: Int,
roots: u16 = 0,
truncation: u16 = 0,

// Only coordinate differences are needed. A passed or nearby span is
// smaller than 2 * 10^94 units, well inside i320. Scale modulo 2^320 so
// a large common survey origin cancels even if it would not fit itself.
fn scaled(n: Int, power: i32) Int {
    if (power >= 320) return 0;
    var result = n;
    var left = power;
    while (left > places) : (left -= places) result *%= powers[places];
    return result *% powers[@intCast(left)];
}

fn read(p: anytype, scale: i32, lost: *bool) Int {
    const digits: i32 = @intCast(p.high.len + p.low.len);
    if (digits == 0) return 0; // Zero is exact even on a grid coarser than one.
    const count = @min(64, digits);
    const exponent = p.exponent + digits - count + scale;
    if (exponent < 0) lost.* = true;
    var left: usize = @intCast(@max(0, count + @min(0, exponent)));
    var n: Int = 0;
    for ([_][]const u8{ p.high, p.low }) |chunk| {
        for (chunk[0..@min(chunk.len, left)]) |digit| {
            n = n * 10 + (digit - '0');
            left -= 1;
        }
    }
    return scaled(if (p.negative) -n else n, @max(0, exponent));
}

pub fn init(token: []const u8) ?Interval {
    const p = Decimal.parts(token) orelse return null;
    const leading = p.exponent + @as(i32, @intCast(p.high.len + p.low.len)) - 1;
    // Both the grid scale and the allowance's scale can be negative.
    const scale: i32 = places - @as(i32, @max(0, leading));
    var lost = false;
    const station = read(p, scale, &lost);
    const allowance = if (leading < 0) powers[places - 11] else read(p, scale - 11, &lost);
    return .{
        .scale = scale,
        .remaining = station,
        .allowance = allowance,
        .truncation = @intFromBool(lost),
    };
}

pub fn advance(self: *Interval, a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len or a.len == 0 or a[0].len == 0 or b[0].len == 0) return false;
    var lost = false;
    var squared: u640 = 0;
    var longest: u320 = 0;
    for (a, b) |start, end| {
        if (std.mem.eql(u8, start, end)) continue;
        const x = read(Decimal.parts(start) orelse return false, self.scale, &lost);
        const y = read(Decimal.parts(end) orelse return false, self.scale, &lost);
        const delta = @abs(y -% x);
        if (delta > 20 * powers[places]) return false;
        longest = @max(longest, delta);
        squared += @as(u640, delta) * delta;
    }
    // Truncating both endpoints perturbs the norm by less than
    // 2 * sqrt(3) units. Every non-square contributes strictly (0, 1)
    // more unit than its integer root, including barely tilted lines.
    if (lost) self.truncation += 4;
    const root = if (@as(u640, longest) * longest == squared) longest else std.math.sqrt(squared);
    if (@as(u640, root) * root != squared) self.roots += 1;
    self.remaining -= @intCast(root);
    return true;
}

pub fn snaps(self: *const Interval) bool {
    const lo = self.remaining - self.roots - self.truncation;
    const hi = self.remaining + self.truncation;
    if (lo > self.allowance or hi < -self.allowance) return false;
    if (self.roots != 0 and (lo == self.allowance or hi == -self.allowance)) return false;
    // An interval still straddling an edge is indistinguishable from a tie.
    return true;
}
