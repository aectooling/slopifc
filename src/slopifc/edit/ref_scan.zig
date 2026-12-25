//! Edit-only numeric reference scanner. Deliberately independent of the read
//! scanner and its decimal parser (LLVM inlining is part of the read guard).
const std = @import("std");

pub const Scanner = struct {
    text: []const u8,
    pos: usize,

    /// Scan references after the statement's definition ID. Indexed records
    /// start at '#'; verbatim overlays may first contain whitespace/comments.
    pub fn init(text: []const u8) Scanner {
        // Indexed records start at the definition marker: its digit run is ordinary
        // bytes to the loop, exactly as before. Only verbatim trivia takes the slow path.
        return .{ .text = text, .pos = if (text.len != 0 and text[0] == '#') 1 else definitionEnd(text, {}) catch unreachable };
    }
    pub fn initPolling(text: []const u8, poll: anytype) !Scanner {
        if (text.len <= poll.limit) return init(text);
        try poll.restart();
        return .{ .text = text, .pos = if (text.len != 0 and text[0] == '#') 1 else try definitionEnd(text, poll) };
    }
    pub fn initFragment(text: []const u8) Scanner {
        return .{ .text = text, .pos = 0 };
    }
    /// Skip leading whitespace/comments and the definition #digits once, so the
    /// per-reference loop carries no definition state. Indexed records start at '#'.
    noinline fn definitionEnd(text: []const u8, poll: anytype) ScanError(@TypeOf(poll))!usize {
        var i: usize = 0;
        while (i < text.len) {
            if (@TypeOf(poll) != void) try poll.before(i, 1);
            switch (text[i]) {
                '#' => {
                    i += 1;
                    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {
                        if (@TypeOf(poll) != void) try poll.before(i, 1);
                    }
                    return i;
                },
                '/' => if (i + 1 < text.len and text[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < text.len and !(text[i] == '*' and text[i + 1] == '/')) : (i += 1) {
                        if (@TypeOf(poll) != void) try poll.before(i, 1);
                    }
                    i = @min(text.len, i + 2);
                } else return i,
                ' ', 0x09, 0x0d, 0x0a => i += 1,
                else => return i,
            }
        }
        return i;
    }
    pub inline fn next(self: *Scanner) ?u64 {
        return self.nextInternal(false, {}) catch unreachable;
    }

    pub inline fn nextChecked(self: *Scanner) error{IdOverflow}!?u64 {
        return self.nextInternal(true, {});
    }

    pub inline fn nextPolling(self: *Scanner, poll: anytype) !?u64 {
        if (self.text.len <= poll.limit) return self.next();
        return self.nextInternal(false, poll);
    }

    inline fn nextInternal(self: *Scanner, comptime checked: bool, poll: anytype) ScanError(@TypeOf(poll))!?u64 {
        const text = self.text;
        var i = self.pos;
        while (i < text.len) {
            i = try scanEnd(ordinaryEnd, text, i, poll);
            if (i == text.len) break;
            const c = text[i];
            i += 1;
            switch (c) {
                ';' => {
                    self.pos = text.len;
                    return null;
                },
                '\'' => {
                    while (i < text.len) {
                        i = try scanEnd(quoteEnd, text, i, poll);
                        if (i == text.len) break;
                        i += 1;
                        var peek = i;
                        while (peek < text.len and (text[peek] == '\r' or text[peek] == '\n')) : (peek += 1) {}
                        if (peek < text.len and text[peek] == '\'') {
                            if (@TypeOf(poll) != void) try poll.before(i, peek - i + 1);
                            i = peek + 1;
                            continue;
                        }
                        break;
                    }
                },
                '"' => {
                    while (i < text.len and text[i] != '"') : (i += 1) {
                        if (@TypeOf(poll) != void) try poll.before(i, 1);
                        if (!std.ascii.isHex(text[i])) {
                            self.pos = text.len;
                            return null;
                        }
                    }
                    i = @min(i + 1, text.len);
                },
                '/' => if (i < text.len and text[i] == '*') {
                    i += 1;
                    while (i + 1 < text.len and !(text[i] == '*' and text[i + 1] == '/')) : (i += 1) {
                        if (@TypeOf(poll) != void) try poll.before(i, 1);
                    }
                    i = @min(text.len, i + 2);
                },
                '#' => {
                    const start = i;
                    // The common <=9-digit path needs only u32 arithmetic and
                    // no overflow checks. Longer runs share the exact u64 tail,
                    // including arbitrary leading zeros and overflow rejection.
                    const short_end = @min(text.len, i + 9);
                    var small: u32 = 0;
                    while (i < short_end and text[i] >= '0' and text[i] <= '9') : (i += 1) {
                        if (@TypeOf(poll) != void) try poll.before(i, 1);
                        small = small * 10 + (text[i] - '0');
                    }
                    var id: u64 = small;
                    var overflow = false;
                    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {
                        if (@TypeOf(poll) != void) try poll.before(i, 1);
                        const digit: u64 = text[i] - '0';
                        if (id > std.math.maxInt(u64) / 10 or (id == std.math.maxInt(u64) / 10 and digit > std.math.maxInt(u64) % 10)) {
                            overflow = true;
                        } else id = id * 10 + digit;
                    }
                    if (i != start and !overflow) {
                        self.pos = i;
                        return id;
                    }
                    if (checked and overflow) return error.IdOverflow;
                },
                else => {},
            }
        }
        self.pos = i;
        return null;
    }
};

fn ScanError(comptime Poll: type) type {
    return if (Poll == void) error{IdOverflow} else error{ IdOverflow, ClosedModel, Cancelled };
}

inline fn scanEnd(comptime find: anytype, text: []const u8, start: usize, poll: anytype) ScanError(@TypeOf(poll))!usize {
    if (@TypeOf(poll) == void) return find(text, start);
    var i = start;
    while (i < text.len) {
        try poll.before(i, 1);
        const end = @min(text.len, poll.limit);
        i = find(text[0..end], i);
        if (i < end) break;
    }
    return i;
}

// Edit-local word searches avoid introducing callers to the read scanner or
// shared std.mem search instantiations. First marked byte is always exact.
inline fn quoteEnd(text: []const u8, start: usize) usize {
    var i = start;
    while (text.len - i >= 8) : (i += 8) {
        const word = std.mem.readInt(u64, text[i..][0..8], .little) ^ 0x2727272727272727;
        const hits = (word -% 0x0101010101010101) & ~word & 0x8080808080808080;
        if (hits != 0) return i + @as(usize, @intCast(@ctz(hits) / 8));
    }
    while (i < text.len and text[i] != '\'') i += 1;
    return i;
}
inline fn ordinaryEnd(text: []const u8, start: usize) usize {
    var i = start;
    while (text.len - i >= 8) : (i += 8) {
        const word = std.mem.readInt(u64, text[i..][0..8], .little);
        var hits: u64 = 0;
        inline for ("#'\"/;") |byte| {
            const matches = word ^ (@as(u64, byte) * 0x0101010101010101);
            hits |= (matches -% 0x0101010101010101) & ~matches & 0x8080808080808080;
        }
        if (hits != 0) return i + @as(usize, @intCast(@ctz(hits) / 8));
    }
    while (i < text.len) : (i += 1) switch (text[i]) {
        '#', '\'', '"', '/', ';' => return i,
        else => {},
    };
    return i;
}

pub fn contains(text: []const u8, target: u64) bool {
    var scan = Scanner.init(text);
    while (scan.next()) |id| if (id == target) return true;
    return false;
}

/// Returns true if any '#' digit run anywhere in `text` (strings and comments
/// included) exceeds `threshold`, or exceeds 18 digits. False guarantees no
/// reference the scanner can return is larger than `threshold`.
pub fn hasReferenceAbove(text: []const u8, threshold: u64) bool {
    const bound: Bound = .init(threshold);
    // Visit every '#' of each 16-byte block from exact per-byte masks, so a
    // run's first 8 bytes are always in bounds. The tail is scanned bytewise.
    var block: usize = 0;
    while (text.len - block >= 24) : (block += 16) {
        var h0 = hashBits(std.mem.readInt(u64, text[block..][0..8], .little));
        var h1 = hashBits(std.mem.readInt(u64, text[block + 8 ..][0..8], .little));
        if (h0 | h1 == 0) continue;
        while (h0 != 0) : (h0 &= h0 - 1) {
            if (bound.aboveWord(text, block + @ctz(h0) / 8 + 1)) return true;
        }
        while (h1 != 0) : (h1 &= h1 - 1) {
            if (bound.aboveWord(text, block + 8 + @ctz(h1) / 8 + 1)) return true;
        }
    }
    for (block..text.len) |i| if (text[i] == '#' and bound.above(text, i + 1)) return true;
    return false;
}
const Bound = struct {
    threshold: u64,
    min_digits: usize,
    first_digit: u8,
    short_mask: u64,
    exact_end_bit: u64,
    fn init(threshold: u64) Bound {
        var min_digits: usize = 1;
        var leading: u64 = threshold;
        while (leading >= 10) : (leading /= 10) min_digits += 1;
        // Below 8 digits: byte `min_digits` is the first that can end a run
        // as wide as the threshold. From 8: every byte of the word must be a
        // digit, and no single byte decides the width.
        const wide = min_digits >= 8;
        const width: u6 = @intCast(@min(min_digits, 7));
        return .{
            .threshold = threshold,
            .min_digits = min_digits,
            .first_digit = @intCast('0' + leading),
            .short_mask = if (wide) high_bits else ((@as(u64, 1) << (8 * width)) -% 1) & high_bits,
            .exact_end_bit = if (wide) 0 else @as(u64, 0x80) << (8 * width),
        };
    }
    /// Whether the digit run starting at `start` (just after a '#') exceeds
    /// the threshold. Most runs are shorter than its width, or as wide with a
    /// smaller leading digit: the next 8-byte word rejects them in one
    /// branch, without a digit loop. A threshold of 8 or more digits rejects
    /// every run shorter than 8. Everything else, and runs within 8 bytes of
    /// the end, parse exactly (leading zeros included).
    inline fn aboveWord(self: Bound, text: []const u8, start: usize) bool {
        const word = std.mem.readInt(u64, text[start..][0..8], .little);
        const non_digit = nonDigits(word);
        const short = non_digit & self.short_mask != 0;
        const smaller = non_digit & self.exact_end_bit != 0 and @as(u8, @truncate(word)) < self.first_digit;
        if (@intFromBool(short) | @intFromBool(smaller) != 0) return false;
        return self.aboveExact(text, start);
    }
    inline fn above(self: Bound, text: []const u8, start: usize) bool {
        if (text.len - start >= 8) return self.aboveWord(text, start);
        return self.aboveExact(text, start);
    }
    noinline fn aboveExact(self: Bound, text: []const u8, start: usize) bool {
        var i = start;
        while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {}
        const len = i - start;
        if (len < self.min_digits) return false;
        if (len == self.min_digits and text[start] < self.first_digit) return false;
        if (len > 18) return true;
        var id: u64 = 0;
        for (text[start..i]) |c| id = id * 10 + (c - '0');
        return id > self.threshold;
    }
};
const high_bits: u64 = 0x8080808080808080;
/// The high bit of each byte that is not an ASCII digit. Exact per byte: no
/// addition carries across a byte boundary.
inline fn nonDigits(word: u64) u64 {
    const low = word & 0x7F7F7F7F7F7F7F7F;
    return (word | (low +% 0x4646464646464646) | ~(low +% 0x5050505050505050)) & high_bits;
}
/// The high bit of each '#' byte, exactly (no borrow false positives).
inline fn hashBits(word: u64) u64 {
    const matches = word ^ 0x2323232323232323;
    return ~(((matches & 0x7F7F7F7F7F7F7F7F) +% 0x7F7F7F7F7F7F7F7F) | matches | 0x7F7F7F7F7F7F7F7F);
}

/// The original scalar bound, kept as the test oracle.
fn hasReferenceAboveScalar(text: []const u8, threshold: u64) bool {
    var min_digits: usize = 1;
    var leading: u64 = threshold;
    while (leading >= 10) : (leading /= 10) min_digits += 1;
    const first_digit: u8 = @intCast('0' + leading);
    var i: usize = 0;
    while (true) {
        while (i < text.len and text[i] != '#') i += 1;
        if (i == text.len) return false;
        i += 1;
        const start = i;
        while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {}
        const len = i - start;
        if (len < min_digits) continue;
        if (len == min_digits and text[start] < first_digit) continue;
        if (len > 18) return true;
        var id: u64 = 0;
        for (text[start..i]) |c| id = id * 10 + (c - '0');
        if (id > threshold) return true;
    }
}

test "nonDigits and hashBits mark exactly their bytes" {
    for (0..256) |byte| {
        for (0..8) |lane| {
            var bytes: [8]u8 = @splat('5');
            bytes[lane] = @intCast(byte);
            const mask = nonDigits(std.mem.readInt(u64, &bytes, .little));
            const expected: u64 = if (byte >= '0' and byte <= '9') 0 else @as(u64, 0x80) << @intCast(8 * lane);
            try std.testing.expectEqual(expected, mask);
            // Every lane '#' except this one, so borrows would show.
            var marks: [8]u8 = @splat('#');
            marks[lane] = @intCast(byte);
            const others: u64 = high_bits & ~(@as(u64, 0x80) << @intCast(8 * lane));
            const hashes = hashBits(std.mem.readInt(u64, &marks, .little));
            try std.testing.expectEqual(if (byte == '#') high_bits else others, hashes);
            bytes[lane] = '5';
            const single = hashBits(std.mem.readInt(u64, &bytes, .little));
            try std.testing.expectEqual(@as(u64, 0), single);
        }
    }
}

test "hasReferenceAbove matches the scalar bound" {
    const thresholds = [_]u64{ 0, 1, 5, 9, 10, 42, 99, 100, 999, 1000, 4567, 99999, 1234567, 9999999, 10000000, 12345678, 99999999, 100000000, 123456789, 999999999, 1000000000, 999999999999999999, 100000000000000000, 18446744073709551615 };
    const pieces = [_][]const u8{
        "#",                          "##",                    "#0",                    "#00000001", "#1",        "#9",        "#10",       "#12",       "#99",       "#100",                "#999",       "#1000",          "#4566",      "#4567",               "#4568",
        "#1234566",                   "#1234567",              "#1234568",              "#9999999",  "#10000000", "#12345677", "#12345678", "#12345679", "#99999999", "#100000000",          "#123456788", "#123456789",     "#123456790", "#999999999999999999", "#1000000000000000000",
        "#0000000000000000000000001", "#18446744073709551615", "#18446744073709551616", "#\x80",     "#\xff1",    "#/9",       "#9:",       "#9/",       "x",         "=IFCWALL('a',#5,$);", "(#1,#2,#3)", "'#99999999999'", " ",          "\r\n",
    };
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const random = prng.random();
    var buffer: [96]u8 = undefined;
    for (0..20000) |_| {
        var len: usize = 0;
        while (len < 80) {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            if (len + piece.len > buffer.len) break;
            @memcpy(buffer[len..][0..piece.len], piece);
            len += piece.len;
            if (random.uintLessThan(u8, 4) == 0) break;
        }
        // Random raw bytes after a '#', including high-bit bytes.
        if (len + 4 <= buffer.len and random.boolean()) {
            buffer[len] = '#';
            for (buffer[len + 1 .. len + 4]) |*byte| byte.* = random.int(u8);
            len += 4;
        }
        const text = buffer[0..len];
        for (thresholds) |threshold| {
            for ([_]u64{ threshold -| 1, threshold, threshold +| 1 }) |bound| {
                try std.testing.expectEqual(hasReferenceAboveScalar(text, bound), hasReferenceAbove(text, bound));
            }
        }
    }
}

test "hasReferenceAbove covers every tail length and threshold width" {
    const widths = [_]u64{ 5, 42, 1234567, 12345678, 123456789, 123456789012345678 };
    for (widths) |threshold| {
        for ([_]u64{ threshold - 1, threshold, threshold + 1 }) |value| {
            var value_buffer: [24]u8 = undefined;
            const value_digits = std.fmt.bufPrint(&value_buffer, "{d}", .{value}) catch unreachable;
            // '#' at every offset of a 40-byte record, so the run ends in the
            // final 1..15 bytes, straddles words, or is cut short by the end.
            for (0..40) |offset| {
                var text: [64]u8 = undefined;
                @memset(&text, 'a');
                text[offset] = '#';
                const room = @min(value_digits.len, text.len - offset - 1);
                @memcpy(text[offset + 1 ..][0..room], value_digits[0..room]);
                for ([_]usize{ offset + 1 + room, @min(text.len, offset + 1 + room + 1), 40, text.len }) |end| {
                    if (end < offset + 1) continue;
                    try std.testing.expectEqual(hasReferenceAboveScalar(text[0..end], threshold), hasReferenceAbove(text[0..end], threshold));
                }
            }
        }
    }
    // Leading zeros, overlong runs, high-bit bytes and adjacent markers.
    try std.testing.expect(!hasReferenceAbove("#00000001,#000000000000000001)", 5));
    // Over 18 digits always counts as above, even with leading zeros.
    try std.testing.expect(hasReferenceAbove("#0000000000000000001)", 5));
    try std.testing.expect(hasReferenceAbove("#0000000000000000006,", 5));
    try std.testing.expect(hasReferenceAbove("#1234567890123456789,", 999999999999999999));
    try std.testing.expect(!hasReferenceAbove("##\x80\xff#12#\x90123456789", 12));
    try std.testing.expect(hasReferenceAbove("##13", 12));
    try std.testing.expect(hasReferenceAbove("aaaaaaaaaaaaaaaaaaaaaaaaa#13", 12));
    try std.testing.expect(!hasReferenceAbove("aaaaaaaaaaaaaaaaaaaaaaaaa#12", 12));
}
