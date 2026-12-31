//! Allocation-free typed view of one raw STEP attribute.
//!
//! `LazyFile` hands out the verbatim text of an attribute; this module turns
//! that text into a tagged value and walks into aggregates without allocating.
//! The browser ABI needs exactly that: after a model is sealed it may still be
//! asked for `#42`'s third attribute, and it must answer without touching the
//! allocator or growing linear memory.

const std = @import("std");
const Tokenizer_ = @import("step_tokenizer.zig");
const step_string = @import("step_string.zig");
const step_binary = @import("step_binary.zig");

/// Wire-stable discriminant; mirrored by `IfcValue['kind']` in `@aectooling/slopifc-wasm`.
pub const Kind = enum(u32) {
    omitted = 0,
    derived = 1,
    integer = 2,
    real = 3,
    string = 4,
    enum_ = 5,
    ref = 6,
    list = 7,
    typed = 8,
    binary = 9,
};

pub const Value = struct {
    kind: Kind,
    /// The verbatim, trimmed attribute text.
    text: []const u8,
    /// String/enum payload without its quotes or dots; the type name of a
    /// typed wrapper. Empty otherwise. Strings are still STEP-escaped.
    payload: []const u8 = "",
    /// Comma-separated element text of a list or typed wrapper, parens stripped.
    inner: []const u8 = "",
    integer: i64 = 0,
    real: f64 = 0,
    ref: u64 = 0,
    bit_length: u64 = 0,

    pub fn childCount(self: Value) u32 {
        switch (self.kind) {
            .list, .typed => {},
            else => return 0,
        }
        var it = ElementIterator.init(self.inner);
        var n: u32 = 0;
        while (it.next()) |_| n += 1;
        return n;
    }

    /// The `index`-th element of a list or typed wrapper.
    pub fn child(self: Value, index: u32) ?Value {
        switch (self.kind) {
            .list, .typed => {},
            else => return null,
        }
        var it = ElementIterator.init(self.inner);
        var i: u32 = 0;
        while (it.next()) |element| : (i += 1) {
            if (i == index) return scan(element);
        }
        return null;
    }

    /// Stream the direct members of a reference aggregate.
    ///
    /// Unlike `child`, this rejects malformed input instead of treating it as
    /// exhaustion. Each member must be exactly one `#<digits>` token after
    /// whitespace and comments are skipped.
    pub fn refs(self: Value) !RefIterator {
        if (self.kind != .list) return error.MalformedToken;
        return .{ .elements = ElementIterator.init(self.inner) };
    }
};

/// Classify one attribute or aggregate element. Returns null for empty text,
/// which STEP only produces for the elements of an empty aggregate.
pub fn scan(raw: []const u8) ?Value {
    const t = trimTrivia(raw) orelse return null;
    if (t.len == 0) return null;

    if (t.len == 1 and t[0] == '$') return .{ .kind = .omitted, .text = t };
    if (t.len == 1 and t[0] == '*') return .{ .kind = .derived, .text = t };

    if (t[0] == '\'') {
        // Use the same quote/doubling rules as eager parsing, while retaining
        // best-effort escape handling for direct lazy scans.
        var tokens = Tokenizer_.LazyTokenizer.init(t);
        if ((tokens.next() catch return null) != .string or tokens.position() != t.len) return null;
        return .{ .kind = .string, .text = t, .payload = t[1 .. t.len - 1] };
    }

    if (t[0] == '"') {
        const bits = step_binary.inspect(t) catch return null;
        return .{ .kind = .binary, .text = t, .payload = t[1 .. t.len - 1], .bit_length = bits };
    }

    if (t[0] == '.' and t.len >= 2 and t[t.len - 1] == '.') {
        return .{ .kind = .enum_, .text = t, .payload = t[1 .. t.len - 1] };
    }

    if (t[0] == '#') {
        const id = Tokenizer_.parseU64Decimal(t[1..]) orelse return null;
        return .{ .kind = .ref, .text = t, .ref = id };
    }

    if (t[0] == '(') {
        const close = matchingParen(t, 0) orelse return null;
        if (close != t.len - 1) return null;
        return .{ .kind = .list, .text = t, .inner = t[1..close] };
    }

    if (std.ascii.isDigit(t[0]) or t[0] == '-' or t[0] == '+') return scanNumber(t);

    // `IFCRATIOMEASURE(0.5)` and friends.
    // Comments between the keyword and '(' may contain parentheses themselves.
    // Locate the actual opening token rather than the first parenthesis byte.
    var tokens = Tokenizer_.LazyTokenizer.init(t);
    const name = switch (tokens.next() catch return null) {
        .keyword => |keyword| keyword,
        else => return null,
    };
    if ((tokens.next() catch return null) != .l_paren) return null;
    const open = tokens.position() - 1;
    const close = matchingParen(t, open) orelse return null;
    if (close != t.len - 1) return null;
    return .{
        .kind = .typed,
        .text = t,
        .payload = name,
        .inner = t[open + 1 .. close],
    };
}

fn trimTrivia(raw: []const u8) ?[]const u8 {
    var start: usize = 0;
    var end = raw.len;
    while (true) {
        while (start < end and std.ascii.isWhitespace(raw[start])) start += 1;
        if (start + 1 < end and raw[start] == '/' and raw[start + 1] == '*') {
            const close = std.mem.indexOf(u8, raw[start + 2 .. end], "*/") orelse return null;
            start += close + 4;
            continue;
        }
        break;
    }
    while (end > start and std.ascii.isWhitespace(raw[end - 1])) end -= 1;
    if (end >= start + 2 and raw[end - 2] == '*' and raw[end - 1] == '/') {
        // A comment may contain more `/*` bytes. Walk tokens forward only on
        // this uncommon path so the actual opener, and quoted comment-like
        // text before it, are interpreted with the tokenizer's lexical rules.
        var tokens = Tokenizer_.LazyTokenizer.init(raw[start..end]);
        var last_token_end: usize = 0;
        while (true) {
            if ((tokens.next() catch return null) == .eof) break;
            last_token_end = tokens.position();
        }
        end = start + last_token_end;
    }
    return raw[start..end];
}

fn scanNumber(t: []const u8) ?Value {
    const real = std.mem.indexOfAny(u8, t, ".eE") != null;
    if (real) {
        const v = Tokenizer_.parseFiniteF64(t) orelse return null;
        return .{ .kind = .real, .text = t, .real = v };
    }
    const v = Tokenizer_.parseI64Decimal(t) orelse return null;
    return .{ .kind = .integer, .text = t, .integer = v };
}

/// Index of the `)` closing the `(` at `open`, ignoring parens inside strings.
fn matchingParen(t: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var scanner = Tokenizer_.StructuralScanner.init(t, open);
    while (scanner.nextTrusted()) |item| {
        if (item.byte == '(') {
            depth += 1;
            if (depth == 1) {
                scanner.skipNested(&depth);
                if (depth == 0) return scanner.pos - 1;
            }
        } else if (item.byte == ')') {
            depth -= 1;
            if (depth == 0) return item.offset;
        }
    }
    return null;
}

/// Splits aggregate text on depth-zero commas, honouring STEP string quoting.
pub const ElementIterator = struct {
    text: []const u8,
    pos: usize = 0,
    done: bool = false,
    /// Total source bytes traversed by `nextChecked`. It grows by at most
    /// `text.len` and makes the iterator's forward-only behavior testable.
    scanned_bytes: usize = 0,

    pub fn init(inner: []const u8) ElementIterator {
        const trimmed = std.mem.trim(u8, inner, " \t\r\n");
        var tokens = Tokenizer_.LazyTokenizer.init(trimmed);
        // Leave malformed trivia for nextChecked to report, rather than
        // mistaking an unterminated comment for an empty aggregate.
        tokens.skipTrivia() catch return .{ .text = trimmed };
        return .{ .text = trimmed, .done = tokens.position() == trimmed.len };
    }

    fn skipNested(self: *ElementIterator, scanner: *Tokenizer_.StructuralScanner, depth: *usize) void {
        scanner.skipNested(depth);
        // Keep the cursor on the last structural byte even when a partial
        // block is followed by an invalid string, binary or comment.
        if (depth.* == 0) {
            self.pos = scanner.pos;
            return;
        }
        var end = scanner.pos;
        while (end > self.pos) : (end -= 1) {
            switch (self.text[end - 1]) {
                '#', ';', ',', '(', ')' => {
                    self.pos = end;
                    break;
                },
                else => {},
            }
        }
    }

    pub fn next(self: *ElementIterator) ?[]const u8 {
        if (self.done) return null;
        const start = self.pos;
        var depth: usize = 0;
        var scanner = Tokenizer_.StructuralScanner.init(self.text, self.pos);
        while (scanner.nextTrusted()) |item| {
            self.pos = item.offset + 1;
            switch (item.byte) {
                '(' => {
                    depth += 1;
                    if (depth == 1) self.skipNested(&scanner, &depth);
                },
                // A stray ')' means malformed input; clamp instead of trapping.
                ')' => depth -|= 1,
                ',' => if (depth == 0) {
                    return self.text[start..item.offset];
                },
                else => {},
            }
        }
        self.done = true;
        return self.text[start..];
    }

    /// Strict counterpart used when malformed syntax must not look like the
    /// end of an aggregate.
    pub fn nextChecked(self: *ElementIterator) !?[]const u8 {
        if (self.done) return null;
        const start = self.pos;
        var depth: usize = 0;
        var scanner = Tokenizer_.StructuralScanner.init(self.text, self.pos);
        while (try scanner.next()) |item| {
            self.pos = item.offset + 1;
            switch (item.byte) {
                '(' => {
                    depth += 1;
                    if (depth == 1) self.skipNested(&scanner, &depth);
                },
                ')' => {
                    if (depth == 0) return error.MalformedToken;
                    depth -= 1;
                },
                ',' => if (depth == 0) {
                    self.scanned_bytes += self.pos - start;
                    return self.text[start..item.offset];
                },
                else => {},
            }
        }
        self.done = true;
        self.pos = self.text.len;
        self.scanned_bytes += self.pos - start;
        if (depth != 0) return error.UnexpectedEof;
        return self.text[start..];
    }
};

/// Allocation-free iterator over a flat aggregate of STEP references.
pub const RefIterator = struct {
    elements: ElementIterator,
    saw_ref: bool = false,

    pub fn next(self: *RefIterator) !?u64 {
        const raw = try self.elements.nextChecked() orelse return null;
        var tokenizer = Tokenizer_.Tokenizer.init(raw);
        const token = try tokenizer.next();
        switch (token) {
            .eof => {
                // Trivia is a valid empty aggregate only when there was no
                // preceding reference or comma.
                if (!self.saw_ref and self.elements.done) return null;
                return error.MalformedToken;
            },
            .ref_ => |digits| {
                const id = Tokenizer_.parseU64Decimal(digits) orelse
                    return error.ValueOutOfRange;
                if (try tokenizer.next() != .eof) return error.MalformedToken;
                self.saw_ref = true;
                return id;
            },
            else => return error.MalformedToken,
        }
    }
};

/// Resolve STEP escapes into `out`, returning the decoded slice.
///
/// `payload` is the text between the quotes. Escape handling matches the eager
/// parser (`''` doubling plus the `\X2\`/`\X4\` control directives); output
/// never exceeds the input length, so `out.len >= payload.len` always suffices.
pub fn decodeString(payload: []const u8, out: []u8) []const u8 {
    return step_string.decodeStringPayload(payload, out);
}

test "scan classifies every STEP scalar form" {
    try std.testing.expectEqual(Kind.omitted, scan("$").?.kind);
    try std.testing.expectEqual(Kind.derived, scan(" * ").?.kind);
    try std.testing.expectEqual(@as(i64, -42), scan("-42").?.integer);
    try std.testing.expectEqual(@as(f64, 3.5), scan("3.5").?.real);
    try std.testing.expectEqual(@as(f64, 1.0), scan("1.").?.real);
    try std.testing.expectEqualStrings("Wall", scan("'Wall'").?.payload);
    try std.testing.expectEqualStrings("TRUE", scan(".TRUE.").?.payload);
    try std.testing.expectEqual(@as(u64, 17), scan("#17").?.ref);
    for ([_][]const u8{ "#+17", "#1_7", "#18446744073709551616" }) |text| {
        try std.testing.expect(scan(text) == null);
    }
    try std.testing.expectEqual(@as(u64, 4), scan("\"0F\"").?.bit_length);
    try std.testing.expectEqual(@as(?Value, null), scan("   "));
}

test "commas and parens inside strings do not split elements" {
    const list = scan("('a,b','c(d)',#3)").?;
    try std.testing.expectEqual(@as(u32, 3), list.childCount());
    try std.testing.expectEqualStrings("a,b", list.child(0).?.payload);
    try std.testing.expectEqualStrings("c(d)", list.child(1).?.payload);
}

test "partial aggregate keeps the cursor at the last delimiter on scanner errors" {
    const prefix = "(1.,2.,3.,4.,5.,6.,";
    for ([_][]const u8{ "'bad", "/*bad" }) |bad| {
        var buf: [64]u8 = undefined;
        const input = try std.fmt.bufPrint(&buf, "{s}12345{s}", .{ prefix, bad });
        var it = ElementIterator.init(input);
        try std.testing.expectError(error.UnexpectedEof, it.nextChecked());
        try std.testing.expectEqual(prefix.len, it.pos);
    }
}

test "dense nested lists split at the same commas at every alignment" {
    const rows = "(1.,2.,3.),(-4.5E-3,5.,6.),((7,8),(9)),";
    const lasts = [_][]const u8{ "(1.,2.,3.)", "('a),(''b',2.)", "(/* ),( */3.)", "(\"0AF\",(1,2))", "IFCLABEL('x')", "(1.,2.,3.) /* ) */" };
    const blanks: [40]u8 = @splat(' ');
    var buffer: [512]u8 = undefined;
    for (0..blanks.len) |padding| for (lasts) |last| {
        const text = try std.fmt.bufPrint(&buffer, "({s}{s}{s}{s})", .{ rows, blanks[0..padding], rows, last });
        const list = scan(text).?;
        try std.testing.expectEqual(Kind.list, list.kind);
        try std.testing.expectEqual(text.len - 2, list.inner.len);
        try std.testing.expectEqual(@as(u32, 7), list.childCount());

        var trusted = ElementIterator.init(list.inner);
        var checked = ElementIterator.init(list.inner);
        for (0..6) |i| {
            const expected = ([_][]const u8{ "(1.,2.,3.)", "(-4.5E-3,5.,6.)", "((7,8),(9))" })[i % 3];
            const element = trusted.next().?;
            try std.testing.expectEqualStrings(expected, std.mem.trim(u8, element, " "));
            try std.testing.expectEqualStrings(element, (try checked.nextChecked()).?);
            try std.testing.expectEqual(checked.pos, trusted.pos);
        }
        try std.testing.expectEqualStrings(last, trusted.next().?);
        try std.testing.expectEqualStrings(last, (try checked.nextChecked()).?);
        try std.testing.expectEqual(null, trusted.next());
        try std.testing.expectEqual(null, try checked.nextChecked());
        try std.testing.expectEqual(list.inner.len, checked.scanned_bytes);

        // One parenthesis too few or too many is still refused.
        try std.testing.expectEqual(null, scan(text[0 .. text.len - 1]));
        var open = ElementIterator.init(text[0 .. text.len - 1]);
        try std.testing.expectError(error.UnexpectedEof, open.nextChecked());
        const extra = try std.fmt.bufPrint(&buffer, "({s}{s}{s}))", .{ rows, blanks[0..padding], last });
        try std.testing.expectEqual(null, scan(extra));
        var stray = ElementIterator.init(extra[1..]);
        for (0..3) |_| _ = (try stray.nextChecked()).?;
        try std.testing.expectError(error.MalformedToken, stray.nextChecked());
    };
}
