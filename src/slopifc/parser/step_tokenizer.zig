//! STEP/IFC tokenizer (ISO 10303-21). Tokens are slices into the source buffer.

const std = @import("std");
const Error = @import("error.zig").Error;
const step_binary = @import("step_binary.zig");
const step_string = @import("step_string.zig");

/// Token slice points into the source buffer; do not retain past buffer lifetime.
pub const Token = union(enum) {
    keyword: []const u8,
    integer: []const u8,
    real: []const u8,
    string: []const u8,
    binary: []const u8,
    enum_: []const u8,
    ref_: []const u8,
    semicolon,
    comma,
    l_paren,
    r_paren,
    equals,
    slash,
    omitted,
    /// ISO 10303-21 derived marker; distinct from `$` (null) for round-trip.
    asterisk,
    eof,

    pub fn format(self: Token, writer: *std.io.Writer) std.io.Writer.Error!void {
        switch (self) {
            .keyword => |k| try writer.print("kw({s})", .{k}),
            .integer => |i| try writer.print("int({s})", .{i}),
            .real => |r| try writer.print("real({s})", .{r}),
            .string => |s| try writer.print("str({s})", .{s}),
            .binary => |b| try writer.print("binary({s})", .{b}),
            .enum_ => |e| try writer.print("enum({s})", .{e}),
            .ref_ => |r| try writer.print("ref({s})", .{r}),
            .semicolon => try writer.writeAll(";"),
            .comma => try writer.writeAll(","),
            .l_paren => try writer.writeAll("("),
            .r_paren => try writer.writeAll(")"),
            .equals => try writer.writeAll("="),
            .slash => try writer.writeAll("/"),
            .omitted => try writer.writeAll("$"),
            .asterisk => try writer.writeAll("*"),
            .eof => try writer.writeAll("<eof>"),
        }
    }
};

/// Eager parsing keeps the STEP whitespace contract. Lazy values historically
/// accept all ASCII whitespace; both use the same scanner implementation.
pub const Tokenizer = TokenizerWithWhitespace(false);
pub const LazyTokenizer = TokenizerWithWhitespace(true);

fn TokenizerWithWhitespace(comptime extended: bool) type {
    return struct {
        const Self = @This();
        buf: []const u8,
        pos: usize,
        validate_value_payloads: bool,
        /// Keep the rejected token (or directive) separate from the consumed
        /// boundary. Lookahead may cross comments and physical lines.
        diagnostic_pos: usize = 0,
        problem: ?Problem = null,

        pub const Problem = enum { comment, escape, string, binary, digits };

        pub fn init(buf: []const u8) Self {
            return .{ .buf = buf, .pos = 0, .validate_value_payloads = false };
        }

        pub fn initStrict(buf: []const u8) Self {
            return .{ .buf = buf, .pos = 0, .validate_value_payloads = true };
        }

        pub fn position(self: *const Self) usize {
            return self.pos;
        }

        /// Panics if out of range — internal use only.
        pub fn bufferSlice(self: *const Self, start: usize, end: usize) []const u8 {
            std.debug.assert(end >= start);
            std.debug.assert(end <= self.buf.len);
            return self.buf[start..end];
        }

        pub fn remaining(self: *const Self) []const u8 {
            return self.buf[self.pos..];
        }

        /// Peek at the next byte without consuming. Returns 0 at EOF.
        pub fn peek(self: *const Self) u8 {
            if (self.pos >= self.buf.len) return 0;
            return self.buf[self.pos];
        }

        /// Peek at byte `n` ahead. Returns 0 at EOF.
        pub fn peekAt(self: *const Self, n: usize) u8 {
            const i = self.pos + n;
            if (i >= self.buf.len) return 0;
            return self.buf[i];
        }

        /// Pull the next token. Skips whitespace and `/* ... */` comments.
        pub fn next(self: *Self) Error!Token {
            try self.skipTrivia();
            self.diagnostic_pos = self.pos;
            if (self.pos >= self.buf.len) return .eof;

            const start = self.pos;
            const c = self.buf[self.pos];

            switch (c) {
                ';' => {
                    self.pos += 1;
                    return .semicolon;
                },
                ',' => {
                    self.pos += 1;
                    return .comma;
                },
                '(' => {
                    self.pos += 1;
                    return .l_paren;
                },
                ')' => {
                    self.pos += 1;
                    return .r_paren;
                },
                '=' => {
                    self.pos += 1;
                    return .equals;
                },
                '/' => {
                    self.pos += 1;
                    return .slash;
                },
                '$' => {
                    self.pos += 1;
                    return .omitted;
                },
                '*' => {
                    self.pos += 1;
                    return .asterisk;
                },
                '#' => {
                    self.pos += 1;
                    const digits_start = self.pos;
                    self.pos += digitRunLen(self.buf, self.pos);
                    if (self.pos == digits_start) {
                        self.problem = .digits;
                        self.diagnostic_pos = digits_start;
                        return Error.MalformedToken;
                    }
                    return .{ .ref_ = self.buf[digits_start..self.pos] };
                },
                '\'' => return .{ .string = try self.readString() },
                '"' => return .{ .binary = try self.readBinary() },
                '.' => {
                    self.pos += 1;
                    const id_start = self.pos;
                    if (self.pos >= self.buf.len or !isIdentStart(self.buf[self.pos])) {
                        return Error.MalformedToken;
                    }
                    while (self.pos < self.buf.len and isIdentChar(self.buf[self.pos])) {
                        self.pos += 1;
                    }
                    if (self.pos == id_start or self.pos >= self.buf.len or self.buf[self.pos] != '.') {
                        return Error.MalformedToken;
                    }
                    self.pos += 1;
                    return .{ .enum_ = self.buf[start..self.pos] };
                },
                '-' => return self.readNumber(),
                '+' => return self.readNumber(),
                else => {
                    if (isDigit(c)) return self.readNumber();
                    if (isIdentStart(c)) {
                        if (exchangeMarkerLength(self.buf[self.pos..])) |marker_len| {
                            self.pos += marker_len;
                            return .{ .keyword = self.buf[start..self.pos] };
                        }
                        self.pos += identRunLen(self.buf, self.pos);
                        return .{ .keyword = self.buf[start..self.pos] };
                    }
                    return Error.MalformedToken;
                },
            }
        }

        // The `take` functions read a token that starts at the current byte,
        // decoding it in the same pass. They leave the tokenizer as `next`
        // would. Without such a token, or with one that is unusual in any way,
        // they return null and change nothing; `next` then decides.

        /// Any one-byte token except the slash, which can open a comment.
        pub inline fn take(self: *Self, comptime byte: u8) bool {
            comptime std.debug.assert(std.mem.indexOfScalar(u8, ";,()=$*", byte) != null);
            if (self.pos >= self.buf.len or self.buf[self.pos] != byte) return false;
            self.diagnostic_pos = self.pos;
            self.pos += 1;
            return true;
        }

        /// `#N` with at most 18 digits, which cannot exceed a u64.
        pub inline fn takeRef(self: *Self) ?u64 {
            if (self.pos >= self.buf.len or self.buf[self.pos] != '#') return null;
            const rest = self.buf[self.pos + 1 ..];
            var value: u64 = 0;
            for (rest[0..@min(rest.len, 19)], 0..) |c, len| {
                const digit = c -% '0';
                if (digit > 9) {
                    if (len == 0) return null;
                    self.diagnostic_pos = self.pos;
                    self.pos += 1 + len;
                    return value;
                }
                value = value * 10 + digit;
            }
            return null;
        }

        pub const Number = struct { value: f64, is_real: bool };

        /// A number that converts exactly; see `parseF64ExactPrefix`.
        pub inline fn takeNumber(self: *Self) ?Number {
            var first = self.pos;
            if (first < self.buf.len and (self.buf[first] == '-' or self.buf[first] == '+')) first += 1;
            if (first >= self.buf.len or !isDigit(self.buf[first])) return null;
            var end = self.pos;
            var is_real = false;
            const value = parseExactPrefix(self.buf, &end, &is_real) orelse return null;
            self.diagnostic_pos = self.pos;
            self.pos = end;
            // The integer `-0` is zero, without a sign.
            return .{ .value = if (is_real) value else value + 0.0, .is_real = is_real };
        }

        /// The payload of a string that reads as it is written.
        pub inline fn takePlainString(self: *Self) ?[]const u8 {
            if (self.validate_value_payloads) return null;
            if (self.pos >= self.buf.len or self.buf[self.pos] != '\'') return null;
            const start = self.pos + 1;
            const end = plainStringEnd(self.buf, start);
            // A quote or a line break here may continue the string.
            if (end + 1 >= self.buf.len or self.buf[end] != '\'') return null;
            switch (self.buf[end + 1]) {
                '\'', '\r', '\n' => return null,
                else => {},
            }
            self.diagnostic_pos = self.pos;
            self.pos = end + 1;
            return self.buf[start..end];
        }

        /// A keyword directly before its `(`, so never an exchange marker.
        pub inline fn takeTypeName(self: *Self) ?[]const u8 {
            if (self.pos >= self.buf.len or !isIdentStart(self.buf[self.pos])) return null;
            const start = self.pos;
            const end = start + identRunLen(self.buf, start);
            if (end >= self.buf.len or self.buf[end] != '(') return null;
            self.diagnostic_pos = start;
            self.pos = end;
            return self.buf[start..end];
        }

        /// Position at the next token without consuming it.
        pub inline fn skipTrivia(self: *Self) Error!void {
            while (self.pos < self.buf.len) {
                const c = self.buf[self.pos];
                if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or
                    (extended and (c == 0x0b or c == 0x0c)))
                {
                    self.pos += 1;
                    continue;
                }
                if (c == '/' and self.peekAt(1) == '*') {
                    self.pos += 2;
                    while (self.pos + 1 < self.buf.len) {
                        if (self.buf[self.pos] == '*' and self.buf[self.pos + 1] == '/') {
                            self.pos += 2;
                            break;
                        }
                        self.pos += 1;
                    } else {
                        self.pos = self.buf.len;
                        self.diagnostic_pos = self.pos;
                        self.problem = .comment;
                        return Error.UnexpectedEof;
                    }
                    continue;
                }
                break;
            }
        }

        fn readNumber(self: *Self) Error!Token {
            const start = self.pos;
            if (self.pos < self.buf.len and (self.buf[self.pos] == '+' or self.buf[self.pos] == '-')) {
                self.pos += 1;
            }
            const int_start = self.pos;
            self.pos += digitRunLen(self.buf, self.pos);
            var is_real = false;
            if (self.pos == int_start) return Error.MalformedToken;

            // Fractional part
            if (self.pos < self.buf.len and self.buf[self.pos] == '.') {
                if (self.pos + 1 < self.buf.len and isDigit(self.buf[self.pos + 1])) {
                    is_real = true;
                    self.pos += 1; // '.'
                    self.pos += digitRunLen(self.buf, self.pos);
                } else {
                    if (self.pos < self.buf.len) {
                        is_real = true;
                        self.pos += 1;
                    }
                }
            }

            // Exponent
            if (self.pos < self.buf.len and (self.buf[self.pos] == 'E' or self.buf[self.pos] == 'e')) {
                is_real = true;
                self.pos += 1;
                if (self.pos < self.buf.len and (self.buf[self.pos] == '+' or self.buf[self.pos] == '-')) {
                    self.pos += 1;
                }
                const exp_start = self.pos;
                self.pos += digitRunLen(self.buf, self.pos);
                if (self.pos == exp_start) return Error.MalformedToken;
            }

            if (is_real) {
                return .{ .real = self.buf[start..self.pos] };
            }
            return .{ .integer = self.buf[start..self.pos] };
        }

        fn readString(self: *Self) Error![]const u8 {
            const start = self.pos;
            self.pos += 1;
            while (std.mem.indexOfScalarPos(u8, self.buf, self.pos, '\'')) |quote| {
                if (doubledQuoteEnd(self.buf, quote)) |after| {
                    self.pos = after;
                    continue;
                }
                // A rejected directive still consumed this complete token.
                self.pos = quote + 1;
                if (self.validate_value_payloads) {
                    const payload = self.buf[start + 1 .. quote];
                    validateStringPayload(payload) catch |err| {
                        if (step_string.failureOffset(payload)) |offset| {
                            self.diagnostic_pos = start + 1 + offset;
                            self.problem = .escape;
                        }
                        return err;
                    };
                }
                return self.buf[start..self.pos];
            }
            self.pos = self.buf.len;
            self.diagnostic_pos = self.pos;
            self.problem = .string;
            return Error.UnexpectedEof;
        }

        fn readBinary(self: *Self) Error![]const u8 {
            errdefer self.problem = .binary;
            const start = self.pos;
            self.pos += 1;
            while (self.pos < self.buf.len and self.buf[self.pos] != '"') {
                const c = self.buf[self.pos];
                if (!isHex(c)) {
                    self.diagnostic_pos = self.pos;
                    return Error.MalformedToken;
                }
                self.pos += 1;
            }
            if (self.pos >= self.buf.len) {
                self.diagnostic_pos = self.pos;
                return Error.UnexpectedEof;
            }
            self.pos += 1;
            const raw = self.buf[start..self.pos];
            if (self.validate_value_payloads) _ = try step_binary.inspect(raw);
            return raw;
        }
    };
}

/// Bytes that `StructuralScanner` returns, or that open a string, a binary or
/// possibly a comment.
const is_structural: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for ("#;,()'\"/") |byte| table[byte] = true;
    break :blk table;
};

/// Walk bytes that are structurally meaningful outside strings and comments.
/// Consumers use this for record, attribute, and section boundaries.
pub const StructuralScanner = struct {
    pub const Item = struct { byte: u8, offset: usize };

    buf: []const u8,
    pos: usize,
    longest_string_span: usize = 0,
    longest_binary_span: usize = 0,

    pub fn init(buf: []const u8, start: usize) StructuralScanner {
        return .{ .buf = buf, .pos = @min(start, buf.len) };
    }

    pub fn next(self: *StructuralScanner) Error!?Item {
        return self.nextInternal(true);
    }

    /// Traverse bytes from a source that has already passed strict indexing.
    /// Delimiter safety is retained, while payload directives are not checked
    /// again for every lazy aggregate lookup.
    pub fn nextTrusted(self: *StructuralScanner) ?Item {
        return self.nextInternal(false) catch null;
    }

    fn nextInternal(self: *StructuralScanner, comptime validate_payloads: bool) Error!?Item {
        while (true) {
            // Most bytes belong to numbers, references and keywords.
            var offset = self.pos;
            while (offset < self.buf.len and !is_structural[self.buf[offset]]) offset += 1;
            self.pos = offset;
            if (offset >= self.buf.len) return null;
            const byte = self.buf[offset];
            if (byte == '\'') {
                self.pos += 1;
                if (comptime !validate_payloads) {
                    while (std.mem.indexOfScalarPos(u8, self.buf, self.pos, '\'')) |quote| {
                        if (doubledQuoteEnd(self.buf, quote)) |after| {
                            self.pos = after;
                            continue;
                        }
                        self.pos = quote + 1;
                        break;
                    } else {
                        self.pos = self.buf.len;
                        return Error.UnexpectedEof;
                    }
                    continue;
                }
                const payload_start = self.pos;
                var needs_validation = false;
                while (self.pos < self.buf.len) {
                    if (self.buf[self.pos] == '\\') needs_validation = true;
                    if (self.buf[self.pos] != '\'') {
                        self.pos += 1;
                        continue;
                    }
                    if (doubledQuoteEnd(self.buf, self.pos)) |after| {
                        needs_validation = true;
                        self.pos = after;
                        continue;
                    }
                    self.longest_string_span = @max(self.longest_string_span, self.pos - payload_start);
                    if (needs_validation) {
                        try validateStringPayload(self.buf[payload_start..self.pos]);
                    }
                    self.pos += 1;
                    break;
                } else return Error.UnexpectedEof;
                continue;
            }
            if (byte == '"') {
                self.pos += 1;
                const payload_start = self.pos;
                while (self.pos < self.buf.len and self.buf[self.pos] != '"') {
                    if (!isHex(self.buf[self.pos])) return Error.MalformedToken;
                    self.pos += 1;
                }
                if (self.pos >= self.buf.len) return Error.UnexpectedEof;
                if (validate_payloads) _ = try step_binary.inspect(self.buf[offset .. self.pos + 1]);
                self.longest_binary_span = @max(
                    self.longest_binary_span,
                    (self.pos - payload_start) / 2,
                );
                self.pos += 1;
                continue;
            }
            if (byte == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '*') {
                self.pos += 2;
                while (self.pos + 1 < self.buf.len and
                    !(self.buf[self.pos] == '*' and self.buf[self.pos + 1] == '/'))
                {
                    self.pos += 1;
                }
                if (self.pos + 1 >= self.buf.len) return Error.UnexpectedEof;
                self.pos += 2;
                continue;
            }
            self.pos += 1;
            // A slash that opens no comment is an ordinary byte.
            if (byte != '/') return .{ .byte = byte, .offset = offset };
        }
    }
};

const use_blocks = std.simd.suggestVectorLength(u8) != null;

/// One bit for each of the 16 bytes of `text` from `pos` that is in `set`, the
/// first byte in bit zero on every target. `text` has at least 16 bytes: near
/// its end the load starts earlier, so it never leaves `text`.
inline fn blockMask(text: []const u8, pos: usize, comptime set: []const u8) u16 {
    const Block = @Vector(16, u8);
    const whole = text.len - pos >= 16;
    const bytes: Block = text[if (whole) pos else text.len - 16..][0..16].*;
    var found: @Vector(16, bool) = @splat(false);
    inline for (set) |byte| found |= bytes == @as(Block, @splat(byte));
    const bits: u16 = @bitCast(found);
    return if (whole) bits else bits >> @intCast(16 - (text.len - pos));
}

/// Where the value at `start` ends: at the comma after it, at the parenthesis
/// that closes the list around it, or at `text.len`. Null leaves the decision
/// to `StructuralScanner`: for a short text, a binary, a comment, anything
/// unterminated, and for a string unless the text is `trusted`.
pub fn valueEnd(text: []const u8, start: usize, comptime trusted: bool) ?usize {
    if (!use_blocks or text.len < 16) return null;
    var pos = start;
    scan: while (pos < text.len) {
        var found = blockMask(text, pos, ",()'\"/");
        while (found != 0) : (found &= found - 1) {
            const at = pos + @ctz(found);
            switch (text[at]) {
                ',', ')' => return at,
                '(' => pos = (listEnd(text, at + 1, trusted) orelse return null) + 1,
                '\'' => pos = if (trusted) stringEnd(text, at) orelse return null else return null,
                '/' => {
                    if (at + 1 < text.len and text[at + 1] == '*') return null;
                    continue;
                },
                else => return null,
            }
            continue :scan;
        }
        pos += 16;
    }
    return text.len;
}

/// The parenthesis that closes the list whose first byte is at `start`. Dense
/// coordinates and indices can span megabytes, so only parentheses count here.
/// Null as for `valueEnd`, and when the list does not end.
pub fn listEnd(text: []const u8, start: usize, comptime trusted: bool) ?usize {
    if (!use_blocks or text.len < 16) return null;
    var pos = start;
    var depth: usize = 1;
    // Numbers and references, until the first other byte or the last stretch.
    const Long = @Vector(64, u8);
    while (pos < text.len and text.len - pos >= 64) : (pos += 64) {
        const bytes: Long = text[pos..][0..64].*;
        if (@reduce(.Or, (bytes == @as(Long, @splat('\''))) |
            (bytes == @as(Long, @splat('"'))) |
            (bytes == @as(Long, @splat('/'))))) break;
        var parens: u64 = @bitCast((bytes == @as(Long, @splat('('))) |
            (bytes == @as(Long, @splat(')'))));
        while (parens != 0) : (parens &= parens - 1) {
            const at = pos + @ctz(parens);
            if (text[at] == '(') depth += 1 else depth -= 1;
            if (depth == 0) return at;
        }
    }
    scan: while (pos < text.len) {
        var found = blockMask(text, pos, "()'\"/");
        while (found != 0) : (found &= found - 1) {
            const at = pos + @ctz(found);
            switch (text[at]) {
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if (depth == 0) return at;
                },
                '\'' => {
                    pos = if (trusted) stringEnd(text, at) orelse return null else return null;
                    continue :scan;
                },
                '/' => if (at + 1 < text.len and text[at + 1] == '*') return null,
                else => return null,
            }
        }
        pos += 16;
    }
    return null;
}

/// The offset after the string that opens at `quote`. `text` has a block.
inline fn stringEnd(text: []const u8, quote: usize) ?usize {
    var pos = quote + 1;
    while (pos < text.len) {
        const found = blockMask(text, pos, "'");
        if (found == 0) {
            pos += 16;
            continue;
        }
        const at = pos + @ctz(found);
        pos = doubledQuoteEnd(text, at) orelse return at + 1;
    }
    return null;
}

/// Given `quote` at `'\''` inside a STEP string, returns the offset right after
/// a doubled apostrophe (`''`, skipping any raw CR/LF octets between the two
/// apostrophes per ISO 10303-21 §5.2/§5.6), or null if `quote` closes the string.
pub inline fn doubledQuoteEnd(buf: []const u8, quote: usize) ?usize {
    var next = quote + 1;
    while (next < buf.len and (buf[next] == '\n' or buf[next] == '\r')) : (next += 1) {}
    return if (next < buf.len and buf[next] == '\'') next + 1 else null;
}

fn validateStringPayload(payload: []const u8) Error!void {
    step_string.validateStringPayloadStrict(payload) catch |err| return switch (err) {
        error.UnsupportedFeature => Error.UnsupportedFeature,
        else => Error.MalformedToken,
    };
}

pub fn isHex(c: u8) bool {
    return isDigit(c) or (c >= 'A' and c <= 'F') or (c >= 'a' and c <= 'f');
}

pub fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

pub fn isIdentStart(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z');
}

pub fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or isDigit(c) or c == '_';
}

pub fn isIdentifier(text: []const u8) bool {
    if (text.len == 0 or !isIdentStart(text[0])) return false;
    for (text[1..]) |c| if (!isIdentChar(c)) return false;
    return true;
}

pub fn isExchangeMarker(text: []const u8) bool {
    return std.ascii.eqlIgnoreCase(text, "ISO-10303-21") or
        std.ascii.eqlIgnoreCase(text, "END-ISO-10303-21");
}

fn exchangeMarkerLength(source: []const u8) ?usize {
    const markers = [_][]const u8{ "END-ISO-10303-21", "ISO-10303-21" };
    for (markers) |marker| {
        if (source.len < marker.len or !std.ascii.eqlIgnoreCase(source[0..marker.len], marker)) {
            continue;
        }
        if (source.len == marker.len or
            (!isIdentChar(source[marker.len]) and source[marker.len] != '-'))
        {
            return marker.len;
        }
    }
    return null;
}

// SIMD identifier/digit run scans. Debug uses scalar (SIMD regresses at -O0).
// Baseline wasm has no SIMD; spelling a 32-lane vector there expands to scalar
// work for every lane, even when a token ends after only one or two bytes.
const builtin = @import("builtin");
const use_simd = builtin.mode != .debug and std.simd.suggestVectorLength(u8) != null;
const Vec32 = @Vector(32, u8);
const Mask32 = @Vector(32, bool);

/// Scalar identifier run length from `pos`.
pub fn identRunLenScalar(buf: []const u8, pos: usize) usize {
    var j = pos;
    const len = buf.len;
    while (j < len) {
        const c = buf[j];
        if (!isIdentChar(c)) break;
        j += 1;
    }
    return j - pos;
}

fn identRunLenSimd(buf: []const u8, pos: usize) usize {
    var i = pos;
    const len = buf.len;
    const splat_0 = @as(Vec32, @splat(@as(u8, '0')));
    const splat_9 = @as(Vec32, @splat(@as(u8, '9')));
    const splat_A = @as(Vec32, @splat(@as(u8, 'A')));
    const splat_Z = @as(Vec32, @splat(@as(u8, 'Z')));
    const splat_a = @as(Vec32, @splat(@as(u8, 'a')));
    const splat_z = @as(Vec32, @splat(@as(u8, 'z')));
    const splat_under = @as(Vec32, @splat(@as(u8, '_')));
    const all_false: Mask32 = @splat(false);

    while (len - i >= 32) {
        const chunk: Vec32 = @as(*const [32]u8, @ptrCast(buf.ptr + i)).*;
        const is_digit = (chunk >= splat_0) & (chunk <= splat_9);
        const is_upper = (chunk >= splat_A) & (chunk <= splat_Z);
        const is_lower = (chunk >= splat_a) & (chunk <= splat_z);
        const is_ident = is_digit | is_upper | is_lower | (chunk == splat_under);
        const stop: Mask32 = (is_ident == all_false);
        // Zig's logical bit order places lane zero at the least-significant bit,
        // so ctz finds the first source byte independently of target endianness.
        const stop_bits: u32 = @bitCast(stop);
        const first_stop = @ctz(stop_bits);

        i += first_stop;
        if (first_stop < 32) return i - pos;
    }
    return (i - pos) + identRunLenScalar(buf, i);
}

/// Maximal identifier run from `pos` (SIMD when enabled by the target).
pub fn identRunLen(buf: []const u8, pos: usize) usize {
    return if (use_simd)
        identRunLenSimd(buf, pos)
    else
        identRunLenScalar(buf, pos);
}

/// Offset of the first byte from `pos` that ends a STEP string or needs
/// decoding, or `buf.len`.
pub fn plainStringEnd(buf: []const u8, pos: usize) usize {
    return findAny(buf, pos, "'\\\r\n");
}

/// Offset of the first byte from `pos` that is in `set`, or `text.len`.
pub inline fn findAny(text: []const u8, pos: usize, comptime set: []const u8) usize {
    var i = pos;
    if (use_blocks and text.len >= 16) {
        while (i < text.len) : (i += 16) {
            const found = blockMask(text, i, set);
            if (found != 0) return i + @ctz(found);
        }
        return text.len;
    }
    while (i < text.len) : (i += 1) {
        inline for (set) |byte| if (text[i] == byte) return i;
    }
    return text.len;
}

/// Scalar digit run length from `pos`.
pub fn digitRunLenScalar(buf: []const u8, pos: usize) usize {
    var j = pos;
    const len = buf.len;
    while (j < len) {
        const c = buf[j];
        if (c < '0' or c > '9') break;
        j += 1;
    }
    return j - pos;
}

fn digitRunLenSimd(buf: []const u8, pos: usize) usize {
    var i = pos;
    const len = buf.len;
    const splat_0 = @as(Vec32, @splat(@as(u8, '0')));
    const splat_9 = @as(Vec32, @splat(@as(u8, '9')));
    const all_false: Mask32 = @splat(false);

    while (len - i >= 32) {
        const chunk: Vec32 = @as(*const [32]u8, @ptrCast(buf.ptr + i)).*;
        const is_digit = (chunk >= splat_0) & (chunk <= splat_9);
        const stop: Mask32 = (is_digit == all_false);
        const stop_bits: u32 = @bitCast(stop);
        const first_stop = @ctz(stop_bits);

        i += first_stop;
        if (first_stop < 32) return i - pos;
    }
    return (i - pos) + digitRunLenScalar(buf, i);
}

/// Maximal digit run from `pos` (SIMD when enabled by the target).
pub fn digitRunLen(buf: []const u8, pos: usize) usize {
    return if (use_simd)
        digitRunLenSimd(buf, pos)
    else
        digitRunLenScalar(buf, pos);
}

/// Fast decimal `u32` parser for `#N` refs (tokenizer guarantees ASCII digits).
pub fn parseU32Decimal(s: []const u8) ?u32 {
    const value = parseU64Decimal(s) orelse return null;
    if (value > std.math.maxInt(u32)) return null;
    return @intCast(value);
}

/// Fast decimal `u64` parser for `#N` references and entity identifiers.
pub fn parseU64Decimal(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var n: u64 = 0;
    // Every sequence of at most 19 decimal digits fits in u64. IFC references
    // usually have 1–8 digits, so avoid two overflow checks per digit there.
    if (s.len <= 19) {
        for (s) |c| {
            if (c < '0' or c > '9') return null;
            n = n * 10 + @as(u64, c - '0');
        }
        return n;
    }
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        const d: u64 = c - '0';
        n = std.math.mul(u64, n, 10) catch return null;
        n = std.math.add(u64, n, d) catch return null;
    }
    return n;
}

/// Fast decimal `i64` parser with optional sign.
pub fn parseI64Decimal(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var i: usize = 0;
    var neg = false;
    if (s[0] == '-') {
        neg = true;
        i = 1;
    } else if (s[0] == '+') {
        i = 1;
    }
    if (i == s.len) return null;

    const n = parseU64Decimal(s[i..]) orelse return null;
    if (neg) {
        const min_mag: u64 = @as(u64, std.math.maxInt(i64)) + 1;
        if (n > min_mag) return null;
        if (n == min_mag) return std.math.minInt(i64);
        return -@as(i64, @intCast(n));
    } else {
        if (n > @as(u64, std.math.maxInt(i64))) return null;
        return @intCast(n);
    }
}

const exact_pow10 = [23]f64{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
    1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

/// Clinger's bit-exact IEEE-754 binary64 fast path for decimal numbers whose
/// integer significand fits in 53 bits and whose effective base-10 exponent is
/// within [-22, 22]. Because both the significand and 10^|exp| are represented
/// exactly in f64, a single IEEE-754 mul or div is guaranteed bit-identical to
/// exact round-to-nearest-even conversion. Coordinates often have 17 to 19 digits;
/// `divPow10` rounds those as exactly. Advances `pos` past the parsed
/// prefix on success, or returns null when fallback to `std.fmt.parseFloat` is needed.
pub inline fn parseF64ExactPrefix(text: []const u8, pos: *usize) ?f64 {
    var is_real = false;
    return parseExactPrefix(text, pos, &is_real);
}

/// `is_real` is set when the number has a decimal point or an exponent.
inline fn parseExactPrefix(text: []const u8, pos: *usize, is_real: *bool) ?f64 {
    var i = pos.*;
    if (i >= text.len) return null;
    const neg = text[i] == '-';
    if (neg or text[i] == '+') i += 1;

    var significand: u64 = 0;
    const int_start = i;
    i = addDigits(text, i, &significand) orelse return null;
    var digits = i - int_start;
    var exp10: i32 = 0;
    if (i < text.len and text[i] == '.') {
        is_real.* = true;
        const frac_start = i + 1;
        i = addDigits(text, frac_start, &significand) orelse return null;
        const frac_digits = i - frac_start;
        if (frac_digits > 1000) return null;
        digits += frac_digits;
        exp10 = -@as(i32, @intCast(frac_digits));
    }
    if (digits == 0) return null;

    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        is_real.* = true;
        i += 1;
        var exp_neg = false;
        if (i < text.len) {
            if (text[i] == '-') {
                exp_neg = true;
                i += 1;
            } else if (text[i] == '+') {
                i += 1;
            }
        }
        const exp_start = i;
        var parsed_exp: i32 = 0;
        while (i < text.len) : (i += 1) {
            const d = text[i] -% '0';
            if (d > 9) break;
            if (parsed_exp < 10000) parsed_exp = parsed_exp * 10 + d;
        }
        if (i == exp_start) return null;
        exp10 += if (exp_neg) -parsed_exp else parsed_exp;
    }

    const value: f64 = if (significand == 0)
        0
    else if (significand < 1 << 53 and exp10 >= -22 and exp10 <= 22) exact: {
        const f: f64 = @floatFromInt(@as(i64, @intCast(significand)));
        break :exact if (exp10 > 0)
            f * exact_pow10[@intCast(exp10)]
        else
            f / exact_pow10[@intCast(-exp10)];
    } else if (is_real.* and exp10 < 0 and exp10 >= -max_scale)
        divPow10(significand, @intCast(-exp10)) orelse return null
    else
        return null;
    pos.* = i;
    return if (neg) -value else value;
}

/// Append the decimal digits at `start` to `value` and return their end.
/// Null when the result may not fit.
inline fn addDigits(text: []const u8, start: usize, value: *u64) ?usize {
    var i = start;
    while (true) {
        const run = leadingDigits(loadEight(text, i));
        if (value.* > append_limit[run.len]) return null;
        value.* = value.* * append_scale[run.len] + run.value;
        i += run.len;
        if (run.len < 8) return i;
    }
}

const append_scale = [9]u64{ 1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8 };
/// The largest value to which that many digits can be appended.
const append_limit: [9]u64 = blk: {
    var limits: [9]u64 = undefined;
    for (&limits, append_scale) |*limit, scale| limit.* = (std.math.maxInt(u64) - (scale - 1)) / scale;
    break :blk limits;
};

/// Eight bytes at `i`, the first one lowest, with zeros after the text.
inline fn loadEight(text: []const u8, i: usize) u64 {
    if (text.len - i >= 8) return std.mem.readInt(u64, text[i..][0..8], .little);
    return loadTail(text, i);
}

fn loadTail(text: []const u8, i: usize) u64 {
    var bytes: u64 = 0;
    for (text[i..], 0..) |c, n| bytes |= @as(u64, c) << @intCast(n * 8);
    return bytes;
}

/// The digits that eight bytes start with, without a branch on their number.
inline fn leadingDigits(bytes: u64) struct { len: usize, value: u64 } {
    const ones: u64 = 0x0101_0101_0101_0101;
    const x = bytes ^ (ones * '0');
    // The top bit of each byte above nine. A carry can only reach bytes after
    // the first of them, and only that first one counts.
    const others = ((x +% ones * 0x76) | x) & (ones * 0x80);
    const len: usize = @ctz(others) / 8;
    // Shift the digits to the end, behind zeros. In two halves, as the whole
    // shift is 64 without digits.
    const half: u6 = @intCast(32 - len * 4);
    var v = x << half << half;
    v = v *% 10 +% (v >> 8);
    const pairs: u64 = 0x0000_00ff_0000_00ff;
    v = ((v & pairs) *% (100 + (1_000_000 << 32)) +% ((v >> 16) & pairs) *% (1 + (10_000 << 32))) >> 32;
    return .{ .len = len, .value = v };
}

const max_scale = 27;
const Reciprocal = struct { factor: u64, bits: u8 };
/// For 10^1 and up, where the power has `bits` bits: 2^(63 + bits) divided by
/// it and rounded down. Every factor has its top bit set.
const reciprocals: [max_scale]Reciprocal = blk: {
    var table: [max_scale]Reciprocal = undefined;
    var power = 10;
    var bits = 1;
    for (&table) |*entry| {
        while (power >= 1 << bits) bits += 1;
        entry.* = .{ .factor = (1 << (63 + bits)) / power, .bits = bits };
        power *= 10;
    }
    break :blk table;
};

/// `significand` / 10^n rounded to the nearest float. Null for the one value
/// in about a thousand that is too near the middle of two floats to tell.
inline fn divPow10(significand: u64, n: usize) ?f64 {
    const reciprocal = reciprocals[n - 1];
    const shift: u6 = @intCast(@clz(significand));
    const product = @as(u128, significand << shift) * reciprocal.factor;
    // Both factors have their top bit set, so this is at least 2^62. Rounding
    // the reciprocal and dropping the low half each lose less than one: the
    // exact quotient is in [high, high + 2).
    const high: u64 = @intCast(product >> 64);
    const drop: u6 = @intCast(11 - @clz(high));
    const half = @as(u64, 1) << (drop - 1);
    const rest = high & (2 * half - 1);
    if (rest == half or rest == half - 1) return null;
    const mantissa: i64 = @intCast((high >> drop) + @intFromBool(rest > half));
    const exponent = @as(i32, drop) + 1 - shift - reciprocal.bits;
    const scale: f64 = @bitCast(@as(u64, @intCast(1023 + exponent)) << 52);
    return @as(f64, @floatFromInt(mantissa)) * scale;
}

pub fn parseF64ExactFast(s: []const u8) ?f64 {
    var pos: usize = 0;
    const v = parseF64ExactPrefix(s, &pos) orelse return null;
    return if (pos == s.len) v else null;
}

/// Fast f64 parse matching `std.fmt.parseFloat(f64, s)` bit-for-bit.
pub fn parseF64Fast(s: []const u8) ?f64 {
    if (parseF64ExactFast(s)) |v| return v;
    return std.fmt.parseFloat(f64, s) catch null;
}

/// Parse the supported REAL form and reject overflow and nonzero underflow.
pub fn parseFiniteF64(s: []const u8) ?f64 {
    // Fast path values are guaranteed finite and never nonzero-underflow.
    if (parseF64ExactFast(s)) |v| return v;
    const value = std.fmt.parseFloat(f64, s) catch return null;
    if (!std.math.isFinite(value)) return null;
    if (value == 0 and hasNonZeroDigit(s)) return null;
    return value;
}

fn hasNonZeroDigit(s: []const u8) bool {
    const exponent = std.mem.indexOfAny(u8, s, "eE") orelse s.len;
    for (s[0..exponent]) |c| {
        if (c >= '1' and c <= '9') return true;
    }
    return false;
}

/// Strip surrounding quotes. Use `unescapeString` when `''` or `\X2\` escapes may appear.
pub fn unquoteString(quoted: []const u8) []const u8 {
    if (quoted.len < 2 or quoted[0] != '\'' or quoted[quoted.len - 1] != '\'') {
        return quoted;
    }
    return quoted[1 .. quoted.len - 1];
}

/// Allocate-and-unescape variant. Always returns a fresh allocation; caller
/// owns. Returns the empty string for an empty input.
pub fn unescapeString(allocator: std.mem.Allocator, quoted: []const u8) Error![]u8 {
    if (quoted.len < 2 or quoted[0] != '\'' or quoted[quoted.len - 1] != '\'') {
        return allocator.dupe(u8, quoted);
    }
    const src = quoted[1 .. quoted.len - 1];
    var out = try allocator.alloc(u8, src.len);
    const oi = step_string.decodeStringPayload(src, out).len;
    if (oi != out.len) {
        out = try allocator.realloc(out, oi);
    }
    return out;
}

test "take functions read what next reads, or leave the tokenizer alone" {
    const texts = [_][]const u8{
        "",                        "#",                      "#1",                     "#12,",          "#007)",         "#x",
        "#999999999999999999,",    "#1234567890123456789,",  "#99999999999999999999,", "0,",            "-0,",           "+5)",
        "-12,",                    "1.,",                    "1.5)",                   "-1.E5,",        "1.5e-3)",       "1E,",
        "1.5E+,",                  ".5,",                    "-.5,",                   "-,",            "1..2",          "9007199254740991,",
        "9007199254740993,",       "0.1234567890123456789,", "1.E400,",                "1.E-400,",      "0.E999,",       "1.5",
        "12",                      "'',",                    "'a',",                   "'a'",           "'a",            "''''",
        "'a''b',",                 "'a'\n'b',",              "'a'\r\n,",               "'a\nb',",       "'a\\S\\b',",    "'0123456789abcdefghijk',",
        "'0123456789abcde\\\\f',", "'\xC3\xA9',",            ";",                      ",",             "(",             ")",
        "=",                       "$",                      "*",                      "/",             "/* */#1,",      " #1,",
        "IFCWALL(",                "IFCWALL (",              "ifcWall_2(",             "ISO-10303-21;", "ISO-10303-21(", "END-ISO-10303-21(",
        "ISO(",                    ".T.,",                   "\"0AB\",",               "1E5,",          "-2e3)",
    };
    for (texts) |text| {
        var model = Tokenizer.init(text);
        const token: ?Token = model.next() catch null;
        inline for (.{ "takeRef", "takeNumber", "takePlainString", "takeTypeName" }) |name| {
            var tk = Tokenizer.init(text);
            if (@field(Tokenizer, name)(&tk)) |value| {
                const want = token.?;
                if (comptime std.mem.eql(u8, name, "takeRef")) {
                    try std.testing.expectEqual(parseU64Decimal(want.ref_).?, value);
                } else if (comptime std.mem.eql(u8, name, "takeNumber")) {
                    if (value.is_real) {
                        try std.testing.expectEqual(@as(u64, @bitCast(parseFiniteF64(want.real).?)), @as(u64, @bitCast(value.value)));
                    } else {
                        const integer: f64 = @floatFromInt(parseI64Decimal(want.integer).?);
                        try std.testing.expectEqual(@as(u64, @bitCast(integer)), @as(u64, @bitCast(value.value)));
                    }
                } else if (comptime std.mem.eql(u8, name, "takePlainString")) {
                    try std.testing.expectEqualStrings(want.string[1 .. want.string.len - 1], value);
                    try std.testing.expect(!step_string.needsDecoding(value));
                } else {
                    try std.testing.expectEqualStrings(want.keyword, value);
                    try std.testing.expect(!isExchangeMarker(value));
                }
                try std.testing.expectEqual(model.pos, tk.pos);
                try std.testing.expectEqual(model.diagnostic_pos, tk.diagnostic_pos);
            } else {
                try std.testing.expectEqual(0, tk.pos);
                try std.testing.expectEqual(0, tk.diagnostic_pos);
            }
        }
        inline for (";,()=$*") |byte| {
            var tk = Tokenizer.init(text);
            const taken = tk.take(byte);
            try std.testing.expectEqual(text.len != 0 and text[0] == byte, taken);
            try std.testing.expectEqual(@intFromBool(taken), tk.pos);
        }
    }
    // The usual forms take the short way.
    var tk = Tokenizer.init("#12,-1.5,7,'a',IFCWALL(");
    try std.testing.expectEqual(12, tk.takeRef().?);
    try std.testing.expect(tk.take(','));
    try std.testing.expectEqual(Tokenizer.Number{ .value = -1.5, .is_real = true }, tk.takeNumber().?);
    try std.testing.expect(tk.take(','));
    try std.testing.expectEqual(Tokenizer.Number{ .value = 7, .is_real = false }, tk.takeNumber().?);
    try std.testing.expect(tk.take(','));
    try std.testing.expectEqualStrings("a", tk.takePlainString().?);
    try std.testing.expect(tk.take(','));
    try std.testing.expectEqualStrings("IFCWALL", tk.takeTypeName().?);
}

test "a plain string ends at the same byte at every length and alignment" {
    var buffer: [80]u8 = @splat('x');
    for ("'\\\r\n") |stop| {
        for (0..buffer.len) |at| {
            buffer[at] = stop;
            defer buffer[at] = 'x';
            for (0..at + 1) |start| {
                try std.testing.expectEqual(at, plainStringEnd(&buffer, start));
                try std.testing.expectEqual(at, plainStringEnd(buffer[0..at], start));
            }
        }
    }
}

test "tokens: strings with embedded quotes" {
    var tk = Tokenizer.init("'hello' 'it''s ok' ''");
    try std.testing.expectEqualStrings("'hello'", (try tk.next()).string);
    try std.testing.expectEqualStrings("'it''s ok'", (try tk.next()).string);
    try std.testing.expectEqualStrings("''", (try tk.next()).string);
}

test "structural scanner ignores punctuation and keywords in strings and comments" {
    const source = "#1=IFCWALL('DATA;,#()',/* ENDSEC; #2=BAD(); */$);#2=OK();";
    var scanner = StructuralScanner.init(source, 0);
    var semicolons: usize = 0;
    var hashes: usize = 0;
    while (try scanner.next()) |item| {
        if (item.byte == ';') semicolons += 1;
        if (item.byte == '#') hashes += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), semicolons);
    try std.testing.expectEqual(@as(usize, 2), hashes);
}

test "tokens: real IFC snippet" {
    var tk = Tokenizer.init(
        \\#1=IFCPROJECT('0YVtwV6JHEyPO$5R0F8hI1',#2,'Test','TestProject',$,$,$,$,$);
        \\#2=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,0);
        \\#3=IFCPERSONANDORGANIZATION(#5,#6,$);
    );
    try std.testing.expectEqualStrings("1", (try tk.next()).ref_);
    try std.testing.expectEqual(Token.equals, try tk.next());
    try std.testing.expectEqualStrings("IFCPROJECT", (try tk.next()).keyword);
    try std.testing.expectEqual(Token.l_paren, try tk.next());
    const s = (try tk.next()).string;
    try std.testing.expectEqualStrings("0YVtwV6JHEyPO$5R0F8hI1", unquoteString(s));
    try std.testing.expectEqual(Token.comma, try tk.next());
    try std.testing.expectEqualStrings("2", (try tk.next()).ref_);
}

test "unescape UTF-16 surrogate pair" {
    // Same codepoint (U+1F600) via UTF-16 surrogate pair: high D83D, low DE00.
    const a = std.testing.allocator;
    const out = try unescapeString(a, "'x\\X2\\D83DDE00\\X0\\y'");
    defer a.free(out);
    try std.testing.expectEqual(@as(usize, 6), out.len);
    try std.testing.expectEqualSlices(u8, "x\xF0\x9F\x98\x80y", out);
}

test "identRunLen: SIMD matches scalar at every position" {
    // A mix of identifier runs of varying length (incl. across the 32-byte
    // SIMD window boundary), digits, hyphens, underscores, and delimiters.
    const cases = [_][]const u8{
        "IFCWALL,",
        "IFCWALLSTANDARDCASE-123,",
        "ISO-10303-21;",
        "a_b-c.d",
        "X", // single char
        "", // empty
        "IFCRELDEFINESBYPROPERTIES", // 24-char run, no delimiter (tail path)
        "ABCDEFGHIJ0123456789abcdefghij_", // 31 ident bytes then... (spans window)
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA(", // 32 ident bytes then '(' at window edge
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA(", // 40 ident bytes (multi-window)
        "\x00\x01", // non-ident immediately
    };
    for (cases) |s| {
        for (0..1 + s.len) |start| {
            const simd = identRunLenSimd(s, start);
            const scalar = identRunLenScalar(s, start);
            try std.testing.expectEqual(scalar, simd);
        }
    }
    // The public dispatcher must agree with the scalar reference too.
    for (cases) |s| {
        for (0..1 + s.len) |start| {
            try std.testing.expectEqual(identRunLenScalar(s, start), identRunLen(s, start));
        }
    }
}

test "digitRunLen: SIMD matches scalar at every position" {
    // A mix of digit runs of varying length (incl. across the 32-byte SIMD
    // window boundary), sign chars, dots, E, commas, etc. Same property as
    // `identRunLen`: SIMD and scalar must agree on every byte offset of every
    // test string, including positions inside the buffer.
    const cases = [_][]const u8{
        "12345,", // short run + delimiter
        "0", // single digit
        "", // empty
        "12345678901234567890123456789012,", // 32 digits then ',' at window edge
        "1234567890123456789012345678901234567890(", // 40 digits (multi-window)
        "\x00\x01", // non-digit immediately
        "1.234567890", // digits then '.'
        "-42", // sign then digits
        "1.0E-3", // digits, '.', 'E', sign, digits
        "987654321.0e+10;", // mixed real
    };
    for (cases) |s| {
        for (0..1 + s.len) |start| {
            const simd = digitRunLenSimd(s, start);
            const scalar = digitRunLenScalar(s, start);
            try std.testing.expectEqual(scalar, simd);
        }
    }
    // The public dispatcher must agree with the scalar reference too.
    for (cases) |s| {
        for (0..1 + s.len) |start| {
            try std.testing.expectEqual(digitRunLenScalar(s, start), digitRunLen(s, start));
        }
    }
}

test "parseF64Fast and parseFiniteF64 match std.fmt.parseFloat bit-for-bit" {
    const cases = [_][]const u8{
        "0.",                      "-0.",               "+0.0",              "0.000",
        "0.001",                   "-0.001",            "1.",                "-1.",
        "1.25",                    "-12345.6789",       "1.E-5",             "1.e-5",
        "1.5E+22",                 "1.5E-22",           "1.5E+23",           "1.5E-23",
        "9007199254740991.",       "9007199254740992.", "9007199254740993.", "0.123456789012345",
        "0.12345678901234567",     "3.141592653589793", "1.0e-308",          "2.2250738585072014e-308",
        "1.7976931348623157e+308", "0.0e999999",        "-0.0e999999",       ".5",
        "-.25",
    };
    for (cases) |s| {
        const expected = try std.fmt.parseFloat(f64, s);
        const fast = parseF64Fast(s).?;
        const finite = parseFiniteF64(s).?;
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(fast)));
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(finite)));
    }
    try std.testing.expectEqual(@as(?f64, null), parseFiniteF64("1e-400"));
    try std.testing.expectEqual(@as(?f64, null), parseFiniteF64("1e400"));
    try std.testing.expectEqual(@as(?f64, null), parseFiniteF64("1.0e"));
    try std.testing.expectEqual(@as(?f64, null), parseFiniteF64("abc"));
    try std.testing.expectEqual(@as(?f64, null), parseFiniteF64("NaN"));
    try std.testing.expectEqual(@as(?f64, null), parseFiniteF64("inf"));
}

/// `StructuralScanner` one byte at a time, without payload checks.
const ModelScanner = struct {
    buf: []const u8,
    pos: usize = 0,

    fn next(self: *ModelScanner) Error!?StructuralScanner.Item {
        while (self.pos < self.buf.len) {
            const offset = self.pos;
            const rest = self.buf[offset..];
            self.pos += 1;
            switch (rest[0]) {
                '#', ';', ',', '(', ')' => return .{ .byte = rest[0], .offset = offset },
                '\'' => while (true) {
                    self.pos = 1 + (std.mem.indexOfScalarPos(u8, self.buf, self.pos, '\'') orelse {
                        self.pos = self.buf.len;
                        return Error.UnexpectedEof;
                    });
                    self.pos = doubledQuoteEnd(self.buf, self.pos - 1) orelse break;
                },
                '"' => while (true) : (self.pos += 1) {
                    if (self.pos >= self.buf.len) return Error.UnexpectedEof;
                    if (self.buf[self.pos] == '"') {
                        self.pos += 1;
                        break;
                    }
                    if (!isHex(self.buf[self.pos])) return Error.MalformedToken;
                },
                '/' => if (std.mem.startsWith(u8, rest, "/*")) {
                    const end = std.mem.indexOf(u8, rest[2..], "*/") orelse return Error.UnexpectedEof;
                    self.pos = offset + 2 + end + 2;
                },
                else => {},
            }
        }
        return null;
    }
};

test "structural scans match a byte-at-a-time model for every byte" {
    // Each byte value alone, so that no ordinary byte is taken for an item.
    for (0..256) |value| {
        const text = [_]u8{ '1', @intCast(value), '2', ',' };
        var scanner = StructuralScanner.init(&text, 0);
        var model: ModelScanner = .{ .buf = &text };
        while (true) {
            const expected = model.next() catch null;
            try std.testing.expectEqual(expected, scanner.nextTrusted());
            if (expected == null) break;
        }
    }
    const pieces = [_][]const u8{ "(", ")", ",", ",", "#12", "1.5E-3", " ", "\n", ";", "$", "/", "*", "/*(,'*/", "'a''b'", "'(,'", "'", "\"0F\"", "\"", "IFCLABEL(", "(1.,2.,3.),(4.,5.,6.)," };
    var prng: std.Random.DefaultPrng = .init(0x57e9);
    const random = prng.random();
    var buffer: [512]u8 = undefined;
    for (0..20_000) |_| {
        var writer: std.Io.Writer = .fixed(&buffer);
        for (0..random.uintLessThan(usize, 20)) |_| try writer.writeAll(pieces[random.uintLessThan(usize, pieces.len)]);
        const text = writer.buffered();
        errdefer std.debug.print("text: {s}\n", .{text});
        var scanner = StructuralScanner.init(text, 0);
        var model: ModelScanner = .{ .buf = text };
        while (true) {
            const expected = model.next() catch null;
            try std.testing.expectEqual(expected, scanner.nextTrusted());
            if (expected == null) break;
            try std.testing.expectEqual(model.pos, scanner.pos);
        }
    }
}

fn modelEnd(text: []const u8, is_list: bool) ?usize {
    var model: ModelScanner = .{ .buf = text };
    var depth: usize = 0;
    while (model.next() catch return null) |item| switch (item.byte) {
        '(' => depth += 1,
        ')' => {
            if (depth == 0) return item.offset;
            depth -= 1;
        },
        ',' => if (depth == 0 and !is_list) return item.offset,
        else => {},
    };
    return if (depth == 0 and !is_list) text.len else null;
}

test "value and list ends are where the scanner finds them" {
    const plain = [_][]const u8{ "(", ")", "),", ",", "#12,", " ", "0.123456789,", "(1.,2.,3.),(4.,5.,6.)," };
    const special = [_][]const u8{ "'),('", "'a''b'", "'(\n'", "/*)(*/", "/", "\"0F\"", "'" };
    var prng: std.Random.DefaultPrng = .init(0xb10c);
    const random = prng.random();
    var buffer: [1024]u8 = undefined;
    var found: usize = 0;
    for (0..40_000) |_| {
        var writer: std.Io.Writer = .fixed(&buffer);
        for (0..random.uintLessThan(usize, 24)) |_| {
            const pieces: []const []const u8 = if (random.uintLessThan(u8, 12) == 0) &special else &plain;
            try writer.writeAll(pieces[random.uintLessThan(usize, pieces.len)]);
        }
        const text = writer.buffered();
        errdefer std.debug.print("text: {s}\n", .{text});
        inline for (.{ false, true }) |is_list| {
            const expected = modelEnd(text, is_list);
            const end = if (is_list) listEnd else valueEnd;
            if (end(text, 0, true)) |at| {
                try std.testing.expectEqual(expected, at);
                found += 1;
                const quoted = std.mem.indexOfScalar(u8, text[0..at], '\'') != null;
                try std.testing.expectEqual(if (quoted) null else expected, end(text, 0, false));
            } else if (use_blocks and text.len >= 16 and std.mem.indexOfAny(u8, text, "/\"") == null) {
                // Only an unusual value is left to the scanner.
                try std.testing.expectEqual(null, expected);
            }
        }
    }
    if (use_blocks) try std.testing.expect(found > 20_000);
}

/// Digits for a u64 but not for a float, with a fraction and no exponent.
fn isWide(number: []const u8) bool {
    const digits = std.mem.trimStart(u8, number, "+-");
    const point = std.mem.indexOfScalar(u8, digits, '.') orelse return false;
    return digits.len >= 18 and digits.len <= 20 and point + 1 < digits.len and
        std.mem.indexOfScalar(u8, digits, 'E') == null;
}

test "the exact number prefix is what std.fmt.parseFloat reads" {
    var prng: std.Random.DefaultPrng = .init(0xf10a7);
    const random = prng.random();
    var buffer: [96]u8 = undefined;
    var wide: usize = 0;
    var total: usize = 0;
    for (0..200_000) |round| {
        var writer: std.Io.Writer = .fixed(&buffer);
        if (random.boolean()) try writer.writeByte(if (random.boolean()) '-' else '+');
        if (round % 8 == 0) {
            // Exactly between two floats, which rounds to the even one.
            const middle = (@as(u64, 1) << 53) + 2 * random.uintLessThan(u64, 1 << 40) + 1;
            try writer.print("{d}.{s}", .{ middle, ([_][]const u8{ "0", "00", "000", "001" })[random.uintLessThan(usize, 4)] });
        } else {
            for (0..random.intRangeAtMost(usize, 1, if (round % 3 == 0) 20 else 6)) |_| try writer.writeByte(random.intRangeAtMost(u8, '0', '9'));
            if (random.uintLessThan(u8, 8) != 0) {
                try writer.writeByte('.');
                const zeros = if (round % 5 == 0) random.uintLessThan(usize, 12) else 0;
                try writer.splatByteAll('0', zeros);
                for (0..random.uintLessThan(usize, 20)) |_| try writer.writeByte(random.intRangeAtMost(u8, '0', '9'));
                if (random.uintLessThan(u8, 4) == 0) try writer.print("E{d}", .{random.intRangeAtMost(i32, -30, 30)});
            }
        }
        const number = writer.buffered();
        // With nothing, a delimiter or more than a block after the number.
        const tails = [_][]const u8{ "", ",", ")", ",1.,2.);\n#9=" };
        const tail = tails[random.uintLessThan(usize, tails.len)];
        try writer.writeAll(tail);
        errdefer std.debug.print("number: {s} tail: {s}\n", .{ number, tail });
        if (round % 8 != 0) total += @intFromBool(isWide(number));
        var pos: usize = 0;
        const value = parseF64ExactPrefix(writer.buffered(), &pos) orelse {
            try std.testing.expectEqual(0, pos);
            continue;
        };
        try std.testing.expectEqual(number.len, pos);
        const expected = try std.fmt.parseFloat(f64, number);
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(value)));
        if (round % 8 != 0) wide += @intFromBool(isWide(number));
    }
    // Nearly every number with more digits than a float holds converts here.
    try std.testing.expect(total > 10_000 and total - wide < total / 200);
}

test "leading digits of every length before every kind of byte" {
    const after = [_]u8{ 0, ' ', ',', ')', '.', '/', ':', 'E', 0x7f, 0x80, 0x8a, 0xb0, 0xff };
    for (0..9) |len| for (after) |c| {
        var bytes: [8]u8 = @splat('7');
        for (bytes[0..len], 1..) |*digit, n| digit.* = '0' + @as(u8, @intCast(n));
        if (len < 8) bytes[len] = c;
        const run = leadingDigits(std.mem.readInt(u64, &bytes, .little));
        try std.testing.expectEqual(len, run.len);
        try std.testing.expectEqual(parseU64Decimal(bytes[0..len]) orelse 0, run.value);
        try std.testing.expectEqual(run, leadingDigits(loadEight(bytes[0..len], 0)));
    };
}
