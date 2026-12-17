//! Thompson bytecode. State zero is the entry. A closure visits each state once,
//! including cycles formed by repetitions of nullable expressions.
const std = @import("std");
pub const State = [4]u32;
pub const Op = enum(u32) { accept, range, dot, split, jump, digit, non_digit, word, non_word };
pub fn valid(states: []align(1) const State) bool {
    if (states.len == 0 or states.len > 512) return false;
    for (states) |s| switch (s[0]) {
        0 => {},
        1 => if (s[1] >= states.len or s[2] > s[3] or s[3] > 0x10ffff) return false,
        2, 4...8 => if (s[1] >= states.len) return false,
        3 => if (s[1] >= states.len or s[2] >= states.len) return false,
        else => return false,
    };
    return true;
}
const Bits = struct {
    words: [8]u64 = @splat(0),
    fn insert(self: *Bits, i: u32) bool {
        const bit = @as(u64, 1) << @truncate(i);
        const word = &self.words[i >> 6];
        if (word.* & bit != 0) return false;
        word.* |= bit;
        return true;
    }
};
fn closure(states: []align(1) const State, bits: *Bits, start: u32) void {
    var stack: [512]u16 = undefined;
    if (!bits.insert(start)) return;
    stack[0] = @intCast(start);
    var n: usize = 1;
    while (n != 0) {
        n -= 1;
        const s = states[stack[n]];
        if (s[0] == 4 or s[0] == 3) {
            if (bits.insert(s[1])) {
                stack[n] = @intCast(s[1]);
                n += 1;
            }
            if (s[0] == 3 and bits.insert(s[2])) {
                stack[n] = @intCast(s[2]);
                n += 1;
            }
        }
    }
}
// Unicode 15.0 general-category transitions. Each little-endian word holds
// (first codepoint << 2) | class. Class 2 is Nd, class 1 is the remaining
// XSD word characters (categories L, M, N, S); class 0 is P, Z or C.
fn category(ch: u21) u32 {
    const table = std.mem.bytesAsSlice(u32, @embedFile("unicode-categories.bin")[0..]);
    var lo: usize = 0;
    var hi: usize = table.len;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (table[mid] >> 2 <= ch) lo = mid else hi = mid;
    }
    return table[lo] & 3;
}
pub fn matches(states: []align(1) const State, text: []const u8) bool {
    return matchesControlled(states, text, struct {
        pub fn rows(_: @This(), _: enum { traversal }, _: usize) !void {}
    }{}) catch unreachable;
}
pub fn matchesControlled(states: []align(1) const State, text: []const u8, control: anytype) !bool {
    var chars = (std.unicode.Utf8View.init(text) catch return false).iterator();
    var index: usize = 0;
    var active: Bits = .{};
    closure(states, &active, 0);
    while (chars.nextCodepoint()) |ch| {
        try control.rows(.traversal, index);
        index += 1;
        var next: Bits = .{};
        for (active.words, 0..) |word, i| {
            var w = word;
            while (w != 0) : (w &= w - 1) {
                const s = states[i * 64 + @ctz(w)];
                if (switch (s[0]) {
                    1 => ch >= s[2] and ch <= s[3],
                    2 => ch != 10 and ch != 13,
                    5 => category(ch) == 2,
                    6 => category(ch) != 2,
                    7 => category(ch) != 0,
                    8 => category(ch) == 0,
                    else => false,
                }) closure(states, &next, s[1]);
            }
        }
        active = next;
    }
    for (states, 0..) |s, i| if (s[0] == 0 and active.words[i >> 6] & (@as(u64, 1) << @truncate(i)) != 0) return true;
    return false;
}
