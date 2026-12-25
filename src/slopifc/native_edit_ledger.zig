//! Native edit ledger (M5 PR 2b): TS `getEditLedger` and `getLedgerElements`
//! from packages/wasm/src/snapshot/edit-ledger.ts, ported row by row over the
//! committed native state. The ledger is a presentation projection of the
//! record diff (both baselines), the reference roles and the visible users
//! that #386 ships; it keeps no state between calls. Each result is JSON from
//! one revision. Comments name the TS expression each step mirrors.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const helpers = @import("native_edit_helpers.zig");
const named = @import("native_edit_named.zig");
const diff = @import("edit/diff.zig");
const properties = @import("edit/properties.zig");
const step_string = @import("parser/step_string.zig");
const a = session.a;
const Allocator = std.mem.Allocator;
const Owner = session.Owner;
const Result = session.Result;
const Cancellation = session.Cancellation;
const Status = abi.Status;
const Error = abi.Error;
const Context = abi.Context;
const Json = std.json.Stringify;

/// Edit ledger rows (`get_edit_ledger`, `get_ledger_elements`). Bits 22–23
/// are Grasshopper E2's `OVERLAY_BASE` and `EDIT_LIST_V1` (#394).
pub const feature_edit_ledger: u64 = 1 << 24;

/// TS ABSENT_EDIT_FIELD.
pub const absent_field = "\x00new property";

// ---------------------------------------------------------------- lexical layer

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}
fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
}

/// End of the TS `'(?:''|[^'])*'` match starting at `start`, with the regex
/// backtracking: an unterminated literal closes at the first quote of its
/// last doubled pair.
fn singleQuoted(raw: []const u8, start: usize) ?usize {
    var fallback: ?usize = null;
    var j = start + 1;
    while (j < raw.len) {
        if (raw[j] == '\'') {
            var next = j + 1;
            while (next < raw.len and (raw[next] == '\r' or raw[next] == '\n')) : (next += 1) {}
            if (next < raw.len and raw[next] == '\'') {
                fallback = j;
                j = next + 1;
                continue;
            }
            return j;
        }
        j += 1;
    }
    return fallback;
}

const Strings = enum { drop, keep, ignore };
/// TS `.replace(/'(?:''|[^'])*'|"[^"]*"|\/\*[\s\S]*?\*\//g, …)`: comments are
/// always removed; quoted literals are dropped, kept, or not recognised.
fn scrub(s: Allocator, raw: []const u8, strings: Strings) ![]const u8 {
    if (std.mem.indexOfAny(u8, raw, "'\"/") == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (strings != .ignore and c == '\'') {
            if (singleQuoted(raw, i)) |end| {
                if (strings == .keep) try out.appendSlice(s, raw[i .. end + 1]);
                i = end + 1;
                continue;
            }
        } else if (strings != .ignore and c == '"') {
            if (std.mem.indexOfScalarPos(u8, raw, i + 1, '"')) |end| {
                if (strings == .keep) try out.appendSlice(s, raw[i .. end + 1]);
                i = end + 1;
                continue;
            }
        } else if (c == '/' and i + 1 < raw.len and raw[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, raw, i + 2, "*/")) |end| {
                i = end + 2;
                continue;
            }
        }
        try out.append(s, c);
        i += 1;
    }
    return out.items;
}

/// TS editRecordArguments: top-level argument tokens of a record.
pub fn recordArguments(s: Allocator, raw: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    var quote: u8 = 0;
    var comment = false;
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const char = raw[i];
        const next: u8 = if (i + 1 < raw.len) raw[i + 1] else 0;
        if (comment) {
            if (char == '*' and next == '/') {
                comment = false;
                i += 1;
            }
            continue;
        }
        if (quote != 0) {
            if (char == quote) {
                if (quote == '\'') {
                    var peek = i + 1;
                    while (peek < raw.len and (raw[peek] == '\r' or raw[peek] == '\n')) : (peek += 1) {}
                    if (peek < raw.len and raw[peek] == '\'') {
                        i = peek;
                        continue;
                    }
                    quote = 0;
                } else if (next == quote) {
                    i += 1;
                } else {
                    quote = 0;
                }
            }
            continue;
        }
        if (char == '/' and next == '*') {
            comment = true;
            i += 1;
            continue;
        }
        if (char == '\'' or char == '"') {
            quote = char;
            continue;
        }
        if (char == '(') {
            if (depth == 0) start = i + 1;
            depth += 1;
        } else if (char == ')') {
            if (depth == 0) continue;
            depth -= 1;
            if (depth == 0) {
                if (start != i) try result.append(s, trim(raw[start..i]));
                return result.items;
            }
        } else if (char == ',' and depth == 1) {
            try result.append(s, trim(raw[start..i]));
            start = i + 1;
        }
    }
    return result.items;
}

/// TS recordType: the first `=\s*(\w+)` after removing comments, upper-cased.
fn recordType(s: Allocator, raw: []const u8) ![]const u8 {
    const text = try scrub(s, raw, .ignore);
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, from, '=')) |eq| {
        var j = eq + 1;
        while (j < text.len and isSpace(text[j])) j += 1;
        const begin = j;
        while (j < text.len and isWord(text[j])) j += 1;
        if (j > begin) return std.ascii.allocUpperString(s, text[begin..j]);
        from = eq + 1;
    }
    return "";
}

/// TS parseRefs: `#(\d+)` outside quoted literals and comments.
fn parseRefs(s: Allocator, raw: []const u8) ![]const u64 {
    const text = try scrub(s, raw, .drop);
    var out: std.ArrayList(u64) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '#')) |hash| {
        var j = hash + 1;
        var id: u64 = 0;
        while (j < text.len and std.ascii.isDigit(text[j])) : (j += 1) id = id *| 10 +| (text[j] - '0');
        if (j > hash + 1) try out.append(s, id);
        i = j;
    }
    return out.items;
}

fn pushCodePoint(s: Allocator, out: *std.ArrayList(u16), cp: u21) !void {
    if (cp >= 0x10000) {
        const v = cp - 0x10000;
        try out.append(s, @intCast(0xD800 + (v >> 10)));
        try out.append(s, @intCast(0xDC00 + (v & 0x3FF)));
    } else try out.append(s, @intCast(cp));
}
/// One UTF-8 code point, as TextDecoder (non-fatal) reads it.
fn nextCodePoint(bytes: []const u8, i: usize) struct { cp: u21, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (i + len > bytes.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[i..][0..len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = len };
}
fn hexValue(bytes: []const u8) ?u32 {
    var value: u32 = 0;
    for (bytes) |c| value = value * 16 + (std.fmt.charToDigit(c, 16) catch return null);
    return value;
}
fn hexRun(raw: []const u8, start: usize, width: usize) usize {
    var j = start;
    while (j + width <= raw.len and hexValue(raw[j..][0..width]) != null) j += width;
    return j;
}
/// WHATWG iso-8859-N byte FF for pages B..I (zero: undefined).
const page_ff = [8]u21{ 0x02D9, 0x02D9, 0x02D9, 0x045F, 0, 0, 0, 0x00FF };

/// TS stepString: STEP literal (with its quotes) to UTF-16 code units,
/// including lone surrogates from `\X2\`. Per ISO 10303-21 §5.2/§5.6/Clause 13,
/// raw CR/LF octets inside the literal are stripped before interpreting escapes
/// and `\N\`/`\F\` printer directives are dropped.
fn stepString(s: Allocator, raw: []const u8) ![]const u16 {
    const raw_body = if (raw.len >= 2) raw[1 .. raw.len - 1] else "";
    const body = if (std.mem.indexOfAny(u8, raw_body, "\r\n") != null) blk: {
        const cleaned = try s.alloc(u8, raw_body.len);
        var oi: usize = 0;
        for (raw_body) |b| {
            if (b != '\r' and b != '\n') {
                cleaned[oi] = b;
                oi += 1;
            }
        }
        break :blk cleaned[0..oi];
    } else raw_body;
    var out: std.ArrayList(u16) = .empty;
    var page: u8 = 'A';
    var i: usize = 0;
    while (i < body.len) {
        const rest = body[i..];
        if (std.mem.startsWith(u8, rest, "''")) {
            try out.append(s, '\'');
            i += 2;
            continue;
        }
        if (rest.len >= 3 and rest[0] == '\\' and (rest[1] == 'N' or rest[1] == 'F') and rest[2] == '\\') {
            i += 3;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "\\X2\\") or std.mem.startsWith(u8, rest, "\\X4\\")) {
            const width: usize = if (rest[2] == '2') 4 else 8;
            const end = hexRun(body, i + 4, width);
            if (std.mem.startsWith(u8, body[end..], "\\X0\\")) {
                var j = i + 4;
                while (j < end) : (j += width) {
                    const code = hexValue(body[j..][0..width]).?;
                    if (width == 4) try out.append(s, @intCast(code)) else {
                        if (code > 0x10FFFF) return error.InvalidCodePoint;
                        try pushCodePoint(s, &out, @intCast(code));
                    }
                }
                i = end + 4;
                continue;
            }
        }
        if (rest.len >= 4 and rest[0] == '\\' and rest[1] == 'P' and rest[2] >= 'A' and rest[2] <= 'I' and rest[3] == '\\') {
            page = rest[2];
            i += 4;
            continue;
        }
        if (rest.len >= 4 and std.mem.startsWith(u8, rest, "\\S\\")) {
            // `[\s\S]` takes one UTF-16 code unit.
            const next = nextCodePoint(body, i + 3);
            var units: [2]u16 = undefined;
            var count: usize = 1;
            if (next.cp >= 0x10000) {
                const v = next.cp - 0x10000;
                units = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) };
                count = 2;
            } else units[0] = @intCast(next.cp);
            try decodeByte(s, &out, page, @as(u32, units[0]) + 128);
            if (count == 2) try out.append(s, units[1]);
            i += 3 + next.len;
            continue;
        }
        if (rest.len >= 5 and std.mem.startsWith(u8, rest, "\\X\\")) {
            if (hexValue(rest[3..5])) |byte| {
                // ISO 10303-21: \X\xx always decodes as ISO 8859-1 (U+0000..U+00FF),
                // independent of active \PA\..\PI\ codepage directives (which apply only to \S\).
                try out.append(s, @truncate(byte));
                i += 5;
                continue;
            }
        }
        if (std.mem.startsWith(u8, rest, "\\\\")) {
            try out.append(s, '\\');
            i += 2;
            continue;
        }
        const next = nextCodePoint(body, i);
        try pushCodePoint(s, &out, next.cp);
        i += next.len;
    }
    return out.items;
}
/// TS decodeByte: Latin-1 below 160 or on page A, else the page's decoder.
fn decodeByte(s: Allocator, out: *std.ArrayList(u16), page: u8, code: u32) !void {
    if (code < 160 or page == 'A') return out.append(s, @truncate(code));
    const byte: u8 = @truncate(code);
    const cp: u21 = if (byte < 0xA0) byte else if (byte == 0xFF) page_ff[page - 'B'] else step_string.alphabet_pages[page - 'B'][byte - 0xA0];
    try out.append(s, if (cp == 0) 0xFFFD else @intCast(cp));
}

/// UTF-16 to WTF-8: lone surrogates keep their own three-byte form so equal
/// TS strings stay equal; output sanitizes them.
fn wtf8(s: Allocator, units: []const u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        var cp: u21 = units[i];
        if (cp >= 0xD800 and cp < 0xDC00 and i + 1 < units.len and units[i + 1] >= 0xDC00 and units[i + 1] < 0xE000) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (units[i + 1] - 0xDC00);
            i += 1;
        }
        if (cp >= 0xD800 and cp < 0xE000) {
            try out.appendSlice(s, &.{ @intCast(0xE0 | (cp >> 12)), @intCast(0x80 | ((cp >> 6) & 0x3F)), @intCast(0x80 | (cp & 0x3F)) });
            continue;
        }
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
        try out.appendSlice(s, buffer[0..len]);
    }
    return out.items;
}

/// JSON.stringify of a UTF-16 string.
fn writeJsString(s: Allocator, out: *std.ArrayList(u8), units: []const u16) !void {
    try out.append(s, '"');
    var i: usize = 0;
    while (i < units.len) : (i += 1) {
        const u = units[i];
        switch (u) {
            '"' => try out.appendSlice(s, "\\\""),
            '\\' => try out.appendSlice(s, "\\\\"),
            0x08 => try out.appendSlice(s, "\\b"),
            0x0c => try out.appendSlice(s, "\\f"),
            '\n' => try out.appendSlice(s, "\\n"),
            '\r' => try out.appendSlice(s, "\\r"),
            '\t' => try out.appendSlice(s, "\\t"),
            else => {
                if (u < 0x20) {
                    try out.print(s, "\\u{x:0>4}", .{u});
                } else if (u >= 0xD800 and u < 0xDC00 and i + 1 < units.len and units[i + 1] >= 0xDC00 and units[i + 1] < 0xE000) {
                    try out.appendSlice(s, try wtf8(s, units[i .. i + 2]));
                    i += 1;
                } else if (u >= 0xD800 and u < 0xE000) {
                    try out.print(s, "\\u{x:0>4}", .{u});
                } else try out.appendSlice(s, try wtf8(s, units[i .. i + 1]));
            },
        }
    }
    try out.append(s, '"');
}

/// ECMAScript Number::toString(10) of a finite double.
pub fn writeJsNumber(s: Allocator, out: *std.ArrayList(u8), value: f64) !void {
    if (value == 0) return out.append(s, '0');
    var buffer: [64]u8 = undefined;
    const sci = std.fmt.float.render(&buffer, value, .{ .mode = .scientific }) catch unreachable;
    var rest = sci;
    if (rest[0] == '-') {
        try out.append(s, '-');
        rest = rest[1..];
    }
    const e = std.mem.indexOfScalar(u8, rest, 'e').?;
    var digits_buffer: [32]u8 = undefined;
    var k: usize = 0;
    for (rest[0..e]) |c| if (c != '.') {
        digits_buffer[k] = c;
        k += 1;
    };
    while (k > 1 and digits_buffer[k - 1] == '0') k -= 1;
    const digits = digits_buffer[0..k];
    const n: i64 = (std.fmt.parseInt(i64, rest[e + 1 ..], 10) catch unreachable) + 1;
    const count: i64 = @intCast(k);
    if (count <= n and n <= 21) {
        try out.appendSlice(s, digits);
        try out.appendNTimes(s, '0', @intCast(n - count));
    } else if (0 < n and n <= 21) {
        const at: usize = @intCast(n);
        try out.appendSlice(s, digits[0..at]);
        try out.append(s, '.');
        try out.appendSlice(s, digits[at..]);
    } else if (-6 < n and n <= 0) {
        try out.appendSlice(s, "0.");
        try out.appendNTimes(s, '0', @intCast(-n));
        try out.appendSlice(s, digits);
    } else {
        try out.append(s, digits[0]);
        if (k > 1) {
            try out.append(s, '.');
            try out.appendSlice(s, digits[1..]);
        }
        try out.print(s, "e{s}{d}", .{ if (n - 1 >= 0) "+" else "-", @abs(n - 1) });
    }
}

/// ECMAScript StringToNumber for a trimmed token; null is NaN.
fn jsNumber(raw: []const u8) ?f64 {
    if (raw.len == 0) return 0;
    if (raw.len > 2 and raw[0] == '0') {
        const base: ?u8 = switch (raw[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => null,
        };
        if (base) |radix| {
            var value: f64 = 0;
            for (raw[2..]) |c| value = value * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(std.fmt.charToDigit(c, radix) catch return null));
            return value;
        }
    }
    var i: usize = 0;
    const negative = raw[0] == '-';
    if (raw[0] == '+' or raw[0] == '-') i = 1;
    if (std.mem.eql(u8, raw[i..], "Infinity")) return if (negative) -std.math.inf(f64) else std.math.inf(f64);
    const int_start = i;
    while (i < raw.len and std.ascii.isDigit(raw[i])) i += 1;
    const int_part = raw[int_start..i];
    var frac_part: []const u8 = "";
    if (i < raw.len and raw[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < raw.len and std.ascii.isDigit(raw[i])) i += 1;
        frac_part = raw[frac_start..i];
    }
    if (int_part.len + frac_part.len == 0) return null;
    var exponent: []const u8 = "";
    if (i < raw.len and (raw[i] == 'e' or raw[i] == 'E')) {
        const exp_start = i + 1;
        i += 1;
        if (i < raw.len and (raw[i] == '+' or raw[i] == '-')) i += 1;
        const digits_start = i;
        while (i < raw.len and std.ascii.isDigit(raw[i])) i += 1;
        if (i == digits_start) return null;
        exponent = raw[exp_start..i];
    }
    if (i != raw.len) return null;
    var buffer: [512]u8 = undefined;
    const normalized = std.fmt.bufPrint(&buffer, "{s}{s}.{s}{s}{s}", .{
        if (negative) "-" else "",
        if (int_part.len == 0) "0" else int_part,
        if (frac_part.len == 0) "0" else frac_part,
        if (exponent.len == 0) "" else "e",
        exponent,
    }) catch return std.fmt.parseFloat(f64, raw) catch null;
    return std.fmt.parseFloat(f64, normalized) catch null;
}

/// TS EditValue as editTokenValue builds it from a changed token.
const Token = union(enum) {
    omitted,
    derived,
    string: []const u16,
    enumeration: []const u8,
    integer: []const u8,
    real: f64,
    boolean: bool,
    /// null: unknown.
    logical: ?bool,
    typed: struct { name: []const u8, value: *const Token },
};

fn upperIs(text: []const u8, wanted: []const u8) bool {
    return std.ascii.eqlIgnoreCase(text, wanted);
}

/// TS editTokenValue. error.NotScalar where TS throws.
fn tokenValue(s: Allocator, token: []const u8) !Token {
    const raw = trim(try scrub(s, token, .keep));
    if (std.mem.eql(u8, raw, "$")) return .omitted;
    if (std.mem.eql(u8, raw, "*")) return .derived;
    if (raw.len > 0 and raw[0] == '\'') return .{ .string = try stepString(s, raw) };
    var n: usize = 0;
    while (n < raw.len and isWord(raw[n])) n += 1;
    if (n > 0) {
        var m = n;
        while (m < raw.len and isSpace(raw[m])) m += 1;
        if (m < raw.len and raw[m] == '(') {
            // raw.slice(typed[0].length, -1)
            const inner = if (m + 1 <= raw.len - 1) raw[m + 1 .. raw.len - 1] else "";
            var value = try tokenValue(s, inner);
            const name = try std.ascii.allocUpperString(s, raw[0..n]);
            if (value == .enumeration) {
                const literal = value.enumeration;
                if (std.mem.eql(u8, name, "IFCBOOLEAN")) value = .{ .boolean = upperIs(literal, "T") };
                if (std.mem.eql(u8, name, "IFCLOGICAL")) value = .{ .logical = if (upperIs(literal, "U")) null else upperIs(literal, "T") };
            }
            const boxed = try s.create(Token);
            boxed.* = value;
            return .{ .typed = .{ .name = name, .value = boxed } };
        }
    }
    if (raw.len >= 3 and raw[0] == '.' and raw[raw.len - 1] == '.') {
        const literal = raw[1 .. raw.len - 1];
        for (literal) |c| {
            if (!isWord(c)) break;
        } else return .{ .enumeration = literal };
    }
    integer: {
        var i: usize = 0;
        if (raw.len > 0 and (raw[0] == '+' or raw[0] == '-')) i = 1;
        if (i == raw.len) break :integer;
        for (raw[i..]) |c| if (!std.ascii.isDigit(c)) break :integer;
        // BigInt(raw).toString()
        var digits = raw[i..];
        while (digits.len > 1 and digits[0] == '0') digits = digits[1..];
        const negative = raw[0] == '-' and !std.mem.eql(u8, digits, "0");
        return .{ .integer = if (negative) try std.fmt.allocPrint(s, "-{s}", .{digits}) else digits };
    }
    if (jsNumber(raw)) |value| if (std.math.isFinite(value)) return .{ .real = value };
    return error.NotScalar;
}

fn writeKey(s: Allocator, out: *std.ArrayList(u8), value: Token) !void {
    switch (value) {
        .typed => |typed| {
            try out.appendSlice(s, typed.name);
            try out.append(s, '(');
            try writeKey(s, out, typed.value.*);
            try out.append(s, ')');
        },
        .omitted => try out.append(s, '$'),
        .derived => try out.appendSlice(s, "{\"kind\":\"derived\"}"),
        .string => |units| {
            try out.appendSlice(s, "{\"kind\":\"string\",\"value\":");
            try writeJsString(s, out, units);
            try out.append(s, '}');
        },
        .enumeration => |literal| try out.print(s, "{{\"kind\":\"enumeration\",\"value\":\"{s}\"}}", .{literal}),
        .integer => |digits| try out.print(s, "{{\"kind\":\"integer\",\"value\":\"{s}\"}}", .{digits}),
        .real => |number| {
            try out.appendSlice(s, "{\"kind\":\"real64\",\"value\":");
            try writeJsNumber(s, out, number);
            try out.append(s, '}');
        },
        .boolean => |b| try out.print(s, "{{\"kind\":\"boolean\",\"value\":{s}}}", .{if (b) "true" else "false"}),
        .logical => |l| try out.print(s, "{{\"kind\":\"logical\",\"value\":{s}}}", .{if (l) |b| (if (b) "true" else "false") else "\"unknown\""}),
    }
}

/// TS editTokenKey: a comparable presentation key, or the raw token when it is
/// not a scalar editor value. Null is the absent field.
pub fn tokenKey(s: Allocator, raw: ?[]const u8) ![]const u8 {
    const token = raw orelse return absent_field;
    const value = tokenValue(s, token) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return token,
    };
    var out: std.ArrayList(u8) = .empty;
    try writeKey(s, &out, value);
    return out.items;
}

/// TS text(): a decoded STEP literal, else the raw token, else ''.
fn decodeText(s: Allocator, raw: ?[]const u8) ![]const u8 {
    const token = raw orelse return "";
    if (token.len > 0 and token[0] == '\'') return wtf8(s, stepString(s, token) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidPropertyGraph,
    });
    return token;
}

/// Valid UTF-8 for the JSON writer (TextDecoder replacement for the rest).
fn sanitized(s: Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const next = nextCodePoint(bytes, i);
        const cp: u21 = if (next.cp >= 0xD800 and next.cp < 0xE000) 0xFFFD else next.cp;
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
        try out.appendSlice(s, buffer[0..len]);
        i += next.len;
    }
    return out.items;
}

/// toLocaleLowerCase for the Latin (including the Latin Extended-B letters
/// with a comma below), Greek and Cyrillic blocks and fullwidth ASCII, with
/// final sigma folded to sigma as the TS filter does; other scripts compare
/// as written.
fn lowerCodePoint(cp: u21, out: *std.ArrayList(u8), s: Allocator) !void {
    const lower: u21 = switch (cp) {
        'A'...'Z' => cp + 32,
        0xC0...0xD6, 0xD8...0xDE => cp + 32,
        0x0130 => return out.appendSlice(s, "i\u{307}"),
        0x0100...0x012F, 0x0132...0x0137, 0x014A...0x0177 => cp | 1,
        0x0139...0x0148, 0x0179...0x017E => if (cp & 1 == 1) cp + 1 else cp,
        0x0178 => 0xFF,
        0x0200...0x021F, 0x0222...0x0233 => cp | 1,
        0x0386 => 0x03AC,
        0x0388...0x038A => cp + 37,
        0x038C => 0x03CC,
        0x038E, 0x038F => cp + 63,
        0x0391...0x03A1, 0x03A3...0x03AB => cp + 32,
        // Final sigma: TS lowers word-final Σ to ς, so both sides fold ς to σ.
        0x03C2 => 0x03C3,
        0x0400...0x040F => cp + 80,
        0x0410...0x042F => cp + 32,
        0x0460...0x0481, 0x048A...0x04BF, 0x04D0...0x052F => cp | 1,
        0x04C0 => 0x04CF,
        0x04C1...0x04CE => if (cp & 1 == 1) cp + 1 else cp,
        0x1E00...0x1E95, 0x1EA0...0x1EFF => cp | 1,
        0x1E9E => 0xDF,
        0xFF21...0xFF3A => cp + 32,
        else => cp,
    };
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(lower, &buffer) catch unreachable;
    try out.appendSlice(s, buffer[0..len]);
}
fn lowered(s: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const next = nextCodePoint(bytes, i);
        try lowerCodePoint(next.cp, &out, s);
        i += next.len;
    }
    return out.items;
}

// ---------------------------------------------------------------- diff records

const Attribute = struct { index: u32, before: ?[]const u8, after: ?[]const u8 };
const Change = struct {
    id: u64,
    kind: u32,
    geometry: bool,
    before: ?[]const u8,
    after: ?[]const u8,
    attributes: []const Attribute,
};
const Diff = struct {
    revision: u64,
    baseline_revision: u64,
    header_changed: bool,
    records: []Change,
};

/// Decode the edit diff wire (edit/diff.zig) the TS ledger also reads,
/// ordered by Express ID as decodeEditDiff orders it.
fn decodeDiff(s: Allocator, bytes: []const u8) !Diff {
    var offset: usize = 0;
    const Reader = struct {
        fn int(comptime T: type, data: []const u8, at: *usize) T {
            const value = std.mem.readInt(T, data[at.*..][0..@sizeOf(T)], .little);
            at.* += @sizeOf(T);
            return value;
        }
        fn string(data: []const u8, at: *usize) ?[]const u8 {
            const length = int(u32, data, at);
            if (length == std.math.maxInt(u32)) return null;
            const value = data[at.*..][0..length];
            at.* += length;
            return value;
        }
    };
    const version = Reader.int(u32, bytes, &offset);
    const count = Reader.int(u32, bytes, &offset);
    const revision = Reader.int(u64, bytes, &offset);
    const baseline_revision = Reader.int(u64, bytes, &offset);
    const header_changed = version == 2 and Reader.int(u32, bytes, &offset) == 1;
    const records = try s.alloc(Change, count);
    for (records) |*record| {
        const id = Reader.int(u64, bytes, &offset);
        const kind = Reader.int(u32, bytes, &offset);
        const geometry = Reader.int(u32, bytes, &offset) != 0;
        const before = Reader.string(bytes, &offset);
        const after = Reader.string(bytes, &offset);
        const attributes = try s.alloc(Attribute, Reader.int(u32, bytes, &offset));
        for (attributes) |*attribute| attribute.* = .{ .index = Reader.int(u32, bytes, &offset), .before = Reader.string(bytes, &offset), .after = Reader.string(bytes, &offset) };
        record.* = .{ .id = id, .kind = kind, .geometry = geometry, .before = before, .after = after, .attributes = attributes };
    }
    std.mem.sortUnstable(Change, records, {}, struct {
        fn less(_: void, l: Change, r: Change) bool {
            return l.id < r.id;
        }
    }.less);
    return .{ .revision = revision, .baseline_revision = baseline_revision, .header_changed = header_changed, .records = records };
}

// ---------------------------------------------------------------- projection

const View = struct { id: u64, type: []const u8, args: []const []const u8 };
const Role = enum(u32) { property = 0, set = 1, type = 2, product = 3, assigned_type = 4 };
const Source = enum {
    occurrence,
    type,
    fn name(self: Source) []const u8 {
        return @tagName(self);
    }
};
const Binding = struct { set: u64, property: u64, source: Source, value: []const u8 };
const Users = struct { ids: []const u64, source: Source };
const Delta = struct { remove: std.ArrayList(u64) = .empty, add: std.ArrayList(u64) = .empty };
const IdSet = std.AutoArrayHashMapUnmanaged(u64, void);
const Edge = struct { target: u64, owner: u64 };

fn isType(type_name: []const u8) bool {
    return std.mem.endsWith(u8, type_name, "TYPE") or std.mem.endsWith(u8, type_name, "STYLE");
}
fn typeIs(view: ?*const View, wanted: []const u8) bool {
    return if (view) |v| std.mem.eql(u8, v.type, wanted) else false;
}
fn arg(view: ?*const View, index: usize) ?[]const u8 {
    const v = view orelse return null;
    return if (index < v.args.len) v.args[index] else null;
}
fn optionalEql(l: ?[]const u8, r: ?[]const u8) bool {
    if (l == null or r == null) return l == null and r == null;
    return std.mem.eql(u8, l.?, r.?);
}
fn sortIds(ids: []u64) void {
    std.mem.sortUnstable(u64, ids, {}, std.sort.asc(u64));
}

pub const Element = struct { id: u64, name: []const u8, ifc_class: []const u8, global_id: []const u8, type_name: []const u8 };

const Scope = enum {
    only_this,
    all,
    type_override,
    added_set,
    fn label(self: Scope) []const u8 {
        return switch (self) {
            .only_this => "only this",
            .all => "all",
            .type_override => "type override",
            .added_set => "added set",
        };
    }
};
const Revert = enum { attribute, definition, products, none };
const Row = struct {
    key: []const u8,
    structure: bool,
    field: []const u8,
    set_name: ?[]const u8 = null,
    before: []const u8,
    after: []const u8,
    product_ids: []const u64,
    element: ?Element,
    set: ?u64 = null,
    property: ?u64 = null,
    attribute: ?u32 = null,
    source: ?Source = null,
    scope: Scope,
    revert: Revert,
    record_ids: []const u64,
    explanation: ?[]const u8 = null,
};

const OwnerKey = struct { id: u64, role: Role, before: bool };
const BindingKey = struct { before: bool, set: u64, property: u64, source: Source };

const Ledger = struct {
    s: Allocator,
    model: *Owner,
    token: ?*Cancellation,
    context: *Context,
    records: []const Change,
    changes: std.AutoHashMapUnmanaged(u64, *const Change) = .empty,
    current: std.AutoHashMapUnmanaged(u64, ?*const View) = .empty,
    prior: std.AutoHashMapUnmanaged(u64, ?*const View) = .empty,
    references: std.StringHashMapUnmanaged([]const u64) = .empty,
    owner_cache: std.AutoHashMapUnmanaged(OwnerKey, []const u64) = .empty,
    edge_deltas: [5]?std.AutoArrayHashMapUnmanaged(u64, Delta) = @splat(null),
    visible_cache: std.AutoHashMapUnmanaged([2]u64, []const u64) = .empty,
    bindings: std.AutoHashMapUnmanaged(BindingKey, *const Binding) = .empty,
    elements: std.AutoHashMapUnmanaged(u64, Element) = .empty,
    product_type: ?u16 = null,
    object_type: ?u16 = null,
    element_type: ?u16 = null,

    fn refs(self: *Ledger, raw: ?[]const u8) ![]const u64 {
        const token = raw orelse return &.{};
        if (self.references.get(token)) |cached| return cached;
        const result = try parseRefs(self.s, token);
        try self.references.put(self.s, token, result);
        return result;
    }

    /// TS read(): the diff's side for changed records, else the live record.
    fn read(self: *Ledger, id: u64, before: bool) !?*const View {
        const cache = if (before) &self.prior else &self.current;
        if (cache.get(id)) |cached| return cached;
        const raw: ?[]const u8 = if (self.changes.get(id)) |change|
            (if (before) change.before else change.after)
        else
            properties.record(&self.model.overlay, self.model.base(), id) catch null;
        var value: ?*const View = null;
        if (raw) |bytes| if (bytes.len != 0) {
            const view = try self.s.create(View);
            view.* = .{ .id = id, .type = try recordType(self.s, bytes), .args = try recordArguments(self.s, bytes) };
            value = view;
        };
        try cache.put(self.s, id, value);
        return value;
    }

    fn text(self: *Ledger, raw: ?[]const u8) ![]const u8 {
        return decodeText(self.s, raw);
    }

    fn key(self: *Ledger, set_name: []const u8, field: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.s, "{s}\x01{s}", .{ set_name, field });
    }

    /// TS inverseEdges: (target, owner) edges of one record for a role.
    fn inverseEdges(self: *Ledger, record: ?*const View, role: Role) ![]const Edge {
        const r = record orelse return &.{};
        var out: std.ArrayList(Edge) = .empty;
        if (role == .property and std.mem.eql(u8, r.type, "IFCPROPERTYSET")) {
            for (try self.refs(arg(r, 4))) |id| try out.append(self.s, .{ .target = id, .owner = r.id });
            return out.items;
        }
        if (role == .set and (std.mem.eql(u8, r.type, "IFCRELDEFINESBYPROPERTIES") or isType(r.type))) {
            for (try self.refs(arg(r, 5))) |id| try out.append(self.s, .{ .target = id, .owner = r.id });
            return out.items;
        }
        if (role == .product and std.mem.eql(u8, r.type, "IFCRELDEFINESBYPROPERTIES")) {
            for (try self.refs(arg(r, 4))) |id| try out.append(self.s, .{ .target = id, .owner = r.id });
            return out.items;
        }
        if (std.mem.eql(u8, r.type, "IFCRELDEFINESBYTYPE")) {
            if (role == .type) for (try self.refs(arg(r, 5))) |t| for (try self.refs(arg(r, 4))) |id| try out.append(self.s, .{ .target = t, .owner = id });
            if (role == .assigned_type) for (try self.refs(arg(r, 4))) |id| for (try self.refs(arg(r, 5))) |t| try out.append(self.s, .{ .target = id, .owner = t });
        }
        return out.items;
    }

    /// TS deltas(kind): owner edges to remove from / add to the current ones
    /// to reach the baseline, from the record deltas only.
    fn deltas(self: *Ledger, role: Role) !*std.AutoArrayHashMapUnmanaged(u64, Delta) {
        const slot = &self.edge_deltas[@backingInt(role)];
        if (slot.*) |*cached| return cached;
        var result: std.AutoArrayHashMapUnmanaged(u64, Delta) = .empty;
        const s = self.s;
        const add = struct {
            fn add(map: *std.AutoArrayHashMapUnmanaged(u64, Delta), alloc: Allocator, target: u64, owner: u64, remove: bool) !void {
                const entry = try map.getOrPut(alloc, target);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                try (if (remove) &entry.value_ptr.remove else &entry.value_ptr.add).append(alloc, owner);
            }
        }.add;
        for (self.records) |record| {
            const previous = try self.read(record.id, true);
            const current = try self.read(record.id, false);
            if (role == .product and (typeIs(previous, "IFCRELDEFINESBYPROPERTIES") or typeIs(current, "IFCRELDEFINESBYPROPERTIES"))) {
                var old: IdSet = .empty;
                var now: IdSet = .empty;
                if (typeIs(previous, "IFCRELDEFINESBYPROPERTIES")) for (try self.refs(arg(previous, 4))) |id| try old.put(s, id, {});
                if (typeIs(current, "IFCRELDEFINESBYPROPERTIES")) for (try self.refs(arg(current, 4))) |id| try now.put(s, id, {});
                for (now.keys()) |id| if (!old.contains(id)) try add(&result, s, id, record.id, true);
                for (old.keys()) |id| if (!now.contains(id)) try add(&result, s, id, record.id, false);
                continue;
            }
            const old = try self.inverseEdges(previous, role);
            const now = try self.inverseEdges(current, role);
            var old_keys: std.AutoHashMapUnmanaged(Edge, void) = .empty;
            var now_keys: std.AutoHashMapUnmanaged(Edge, void) = .empty;
            for (old) |edge| try old_keys.put(s, edge, {});
            for (now) |edge| try now_keys.put(s, edge, {});
            for (now) |edge| if (!old_keys.contains(edge)) try add(&result, s, edge.target, edge.owner, true);
            for (old) |edge| if (!now_keys.contains(edge)) try add(&result, s, edge.target, edge.owner, false);
        }
        slot.* = result;
        return &slot.*.?;
    }

    /// TS owners(): current reference owners by role, or the baseline owners
    /// reached by reversing the record deltas.
    fn owners(self: *Ledger, id: u64, role: Role, before: bool) ![]const u64 {
        const cache_key: OwnerKey = .{ .id = id, .role = role, .before = before };
        if (self.owner_cache.get(cache_key)) |cached| return cached;
        var result: []const u64 = undefined;
        if (before) {
            const current = try self.owners(id, role, false);
            if ((try self.deltas(role)).get(id)) |delta| {
                var values: IdSet = .empty;
                for (current) |owner| try values.put(self.s, owner, {});
                for (delta.remove.items) |owner| _ = values.orderedRemove(owner);
                for (delta.add.items) |owner| try values.put(self.s, owner, {});
                result = values.keys();
            } else result = current;
        } else {
            try Cancellation.check(self.token);
            result = try self.s.dupe(u64, try helpers.referenceOwners(self.model, self.token, id, @backingInt(role), self.s));
        }
        try self.owner_cache.put(self.s, cache_key, result);
        return result;
    }

    /// TS model.edit.visiblePropertyUsers with its target checks.
    fn visibleUncached(self: *Ledger, set: u64, property: u64) ![]const u64 {
        try helpers.requireTarget(self.model, set, "IFCPROPERTYSET", self.context);
        try helpers.requireTarget(self.model, property, "IFCPROPERTYSINGLEVALUE", self.context);
        return self.s.dupe(u64, try helpers.visibleUsers(self.model, self.token, set, property, self.s));
    }
    /// TS visibleUsers (visibleCache).
    fn visible(self: *Ledger, set: u64, property: u64) ![]const u64 {
        if (self.visible_cache.get(.{ set, property })) |cached| return cached;
        const ids = try self.visibleUncached(set, property);
        try self.visible_cache.put(self.s, .{ set, property }, ids);
        return ids;
    }

    /// TS binding(): one canonical binding per (side, set, property, source).
    fn binding(self: *Ledger, value: ?Binding, before: bool) !?*const Binding {
        const v = value orelse return null;
        const entry = try self.bindings.getOrPut(self.s, .{ .before = before, .set = v.set, .property = v.property, .source = v.source });
        if (!entry.found_existing) {
            const owned = try self.s.create(Binding);
            owned.* = v;
            entry.value_ptr.* = owned;
        }
        return entry.value_ptr.*;
    }

    /// TS productField: the first occurrence, then type, definition of a field.
    fn productField(self: *Ledger, product: u64, field_key: []const u8, before: bool, type_only: bool) !?Binding {
        const Definition = struct { set: u64, source: Source };
        var definitions: std.ArrayList(Definition) = .empty;
        if (!type_only) for (try self.owners(product, .product, before)) |rel| {
            for (try self.refs(arg(try self.read(rel, before), 5))) |set| try definitions.append(self.s, .{ .set = set, .source = .occurrence });
        };
        for (try self.owners(product, .assigned_type, before)) |t| {
            for (try self.refs(arg(try self.read(t, before), 5))) |set| try definitions.append(self.s, .{ .set = set, .source = .type });
        }
        for (definitions.items) |definition| {
            const set = try self.read(definition.set, before);
            for (try self.refs(arg(set, 4))) |id| {
                const property = try self.read(id, before);
                if (!typeIs(property, "IFCPROPERTYSINGLEVALUE")) continue;
                if (std.mem.eql(u8, try self.key(try self.text(arg(set, 2)), try self.text(arg(property, 0))), field_key))
                    return .{ .set = definition.set, .property = id, .source = definition.source, .value = try tokenKey(self.s, arg(property, 2)) };
            }
        }
        return null;
    }

    /// TS setUsers: users of a set per owner, with their source.
    fn setUsers(self: *Ledger, set: u64, before: bool) ![]const Users {
        var out: std.ArrayList(Users) = .empty;
        for (try self.owners(set, .set, before)) |owner| {
            const item = try self.read(owner, before) orelse continue;
            const occurrence = std.mem.eql(u8, item.type, "IFCRELDEFINESBYPROPERTIES");
            try out.append(self.s, .{ .ids = if (occurrence) try self.refs(arg(item, 4)) else try self.owners(owner, .type, before), .source = if (occurrence) .occurrence else .type });
        }
        return out.items;
    }

    fn setSource(self: *Ledger, set: u64) !Source {
        for (try self.owners(set, .set, false)) |owner| if (isType(if (try self.read(owner, false)) |v| v.type else "")) return .type;
        return .occurrence;
    }

    fn typeIndex(self: *Ledger, comptime field: []const u8, name: []const u8) u16 {
        if (@field(self, field) == null) @field(self, field) = self.model.schema.entityIndex(name) orelse std.math.maxInt(u16);
        return @field(self, field).?;
    }
    /// TS byType(name, { includeSubtypes: true }).has(id) on the live entity.
    fn liveIsA(self: *Ledger, id: u64, comptime field: []const u8, name: []const u8) bool {
        const t = named.typeOf(self.model, id) orelse return false;
        const wanted = self.typeIndex(field, name);
        return wanted != std.math.maxInt(u16) and self.model.schema.isA(t, wanted);
    }

    /// TS ledgerElement (fresh labels; the TS identity cache only memoizes these).
    fn element(self: *Ledger, id: u64) !Element {
        if (self.elements.get(id)) |cached| return cached;
        var type_name: []const u8 = "";
        for (try self.owners(id, .assigned_type, false)) |t| {
            type_name = named.text(self.model, t, 2, self.s) orelse "";
            break;
        }
        const result = try elementOf(self.model, id, type_name, self.s);
        try self.elements.put(self.s, id, result);
        return result;
    }
};

fn elementOf(model: *Owner, id: u64, type_name: []const u8, s: Allocator) !Element {
    const t = named.typeOf(model, id);
    const name = if (t != null) named.text(model, id, 2, s) orelse "" else "";
    const global = if (t != null) named.text(model, id, 0, s) orelse "" else "";
    return .{
        .id = id,
        .name = if (name.len == 0) "Unnamed element" else name,
        // TS entity.getTypeName(): the STEP entity name.
        .ifc_class = if (t) |type_id| model.schema.entityName(type_id) else "Removed element",
        .global_id = global,
        .type_name = type_name,
    };
}

const Cohort = struct { old: ?Binding, current: ?Binding, ids: std.ArrayList(u64) };
fn sameBinding(l: ?Binding, r: ?Binding, with_identity: bool) bool {
    if (l == null or r == null) return l == null and r == null;
    if (!std.mem.eql(u8, l.?.value, r.?.value) or l.?.source != r.?.source) return false;
    return !with_identity or (l.?.set == r.?.set and l.?.property == r.?.property);
}
fn valueOr(b: ?Binding) []const u8 {
    return if (b) |v| v.value else absent_field;
}
fn valueOrPtr(b: ?*const Binding) []const u8 {
    return if (b) |v| v.value else absent_field;
}
fn splitKey(field_key: []const u8) struct { []const u8, []const u8 } {
    var parts = std.mem.splitScalar(u8, field_key, 1);
    const set_name = parts.first();
    return .{ set_name, parts.next() orelse "" };
}

/// TS cohortProjection eligibility: value, set-membership and identity edits only.
fn cohortEligible(ledger: *Ledger) !bool {
    for (ledger.records) |change| {
        const record = (try ledger.read(change.id, false)) orelse (try ledger.read(change.id, true)) orelse return false;
        const modified = change.kind == 0;
        const property_like = std.mem.eql(u8, record.type, "IFCPROPERTYSINGLEVALUE") or std.mem.eql(u8, record.type, "IFCPROPERTYSET") or std.mem.eql(u8, record.type, "IFCRELDEFINESBYPROPERTIES");
        const allowed: []const u32 = if (std.mem.eql(u8, record.type, "IFCPROPERTYSINGLEVALUE")) &.{2} else if (std.mem.eql(u8, record.type, "IFCPROPERTYSET")) &.{4} else if (std.mem.eql(u8, record.type, "IFCRELDEFINESBYPROPERTIES")) &.{ 4, 5 } else &.{ 2, 3, 4, 7 };
        if (property_like and !modified) continue;
        if (!property_like and (!modified or std.mem.startsWith(u8, record.type, "IFCREL") or isType(record.type))) return false;
        for (change.attributes) |attribute| if (std.mem.indexOfScalar(u32, allowed, attribute.index) == null) return false;
    }
    return true;
}

fn build(ledger: *Ledger, rows: *std.ArrayList(Row), affected_out: *IdSet) !void {
    const s = ledger.s;
    const records = ledger.records;
    // const routing = new Set<number>()
    var routing: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (records) |record| for ([_]bool{ false, true }) |side| {
        const item = try ledger.read(record.id, side);
        if (typeIs(item, "IFCRELDEFINESBYPROPERTIES") or typeIs(item, "IFCRELDEFINESBYTYPE")) for (try ledger.refs(arg(item, 4))) |id| try routing.put(s, id, {});
    };
    var sets: IdSet = .empty;
    var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (records) |record| for ([_]bool{ false, true }) |before| {
        try Cancellation.check(ledger.token);
        const item = try ledger.read(record.id, before);
        if (typeIs(item, "IFCPROPERTYSINGLEVALUE")) for (try ledger.owners(item.?.id, .property, before)) |set| {
            try sets.put(s, set, {});
            try keys.put(s, try ledger.key(try ledger.text(arg(try ledger.read(set, before), 2)), try ledger.text(arg(item, 0))), {});
        };
        if (typeIs(item, "IFCPROPERTYSET")) try sets.put(s, item.?.id, {});
        if (typeIs(item, "IFCRELDEFINESBYPROPERTIES")) for (try ledger.refs(arg(item, 5))) |id| try sets.put(s, id, {});
    };
    // Pure membership edits can change existing values without editing a scalar.
    if (keys.count() == 0) for (sets.keys()) |set| for ([_]bool{ false, true }) |before| {
        const view = try ledger.read(set, before);
        for (try ledger.refs(arg(view, 4))) |property| {
            const p = try ledger.read(property, before);
            if (typeIs(p, "IFCPROPERTYSINGLEVALUE")) try keys.put(s, try ledger.key(try ledger.text(arg(view, 2)), try ledger.text(arg(p, 0))), {});
        }
    };
    const scalar_only = for (records) |change| {
        const item = try ledger.read(change.id, false);
        if (change.kind != 0) break false;
        const ok = if (typeIs(item, "IFCPROPERTYSINGLEVALUE")) all: {
            for (change.attributes) |attribute| if (attribute.index != 2) break :all false;
            break :all true;
        } else others: {
            const type_name = if (item) |v| v.type else "";
            if (item != null and (std.mem.startsWith(u8, type_name, "IFCPROPERTY") or std.mem.startsWith(u8, type_name, "IFCREL"))) break :others false;
            for (change.attributes) |attribute| switch (attribute.index) {
                2, 3, 4, 7 => {},
                else => break :others false,
            };
            break :others true;
        };
        if (!ok) break false;
    } else true;
    var routed: IdSet = .empty;
    var cohort_projection = !scalar_only and try cohortEligible(ledger);
    const Route = struct {
        fn route(set: *IdSet, alloc: Allocator, ids: []const u64, projection: *bool) !void {
            for (ids) |id| {
                try set.put(alloc, id, {});
                if (set.count() > 100) {
                    projection.* = false;
                    break;
                }
            }
        }
    };
    const SetKeys = struct {
        fn add(l: *Ledger, k: *std.StringArrayHashMapUnmanaged(void), id: u64, before: bool) !void {
            const set = try l.read(id, before);
            for (try l.refs(arg(set, 4))) |property| {
                const field = try l.read(property, before);
                if (typeIs(field, "IFCPROPERTYSINGLEVALUE")) try k.put(l.s, try l.key(try l.text(arg(set, 2)), try l.text(arg(field, 0))), {});
            }
        }
    };
    // Include fields affected only by topology, even when another scalar field
    // changed in the same history. This candidate list comes from record deltas.
    for (records) |change| {
        const old = try ledger.read(change.id, true);
        const now = try ledger.read(change.id, false);
        const either = now orelse old;
        if (typeIs(either, "IFCRELDEFINESBYPROPERTIES")) {
            for (try ledger.refs(arg(old, 5))) |id| try SetKeys.add(ledger, &keys, id, true);
            for (try ledger.refs(arg(now, 5))) |id| try SetKeys.add(ledger, &keys, id, false);
        }
        if (typeIs(either, "IFCPROPERTYSET")) {
            if (old == null or now == null or !optionalEql(arg(old, 2), arg(now, 2))) {
                try SetKeys.add(ledger, &keys, change.id, true);
                try SetKeys.add(ledger, &keys, change.id, false);
            } else {
                var old_ids: IdSet = .empty;
                var new_ids: IdSet = .empty;
                for (try ledger.refs(arg(old, 4))) |id| try old_ids.put(s, id, {});
                for (try ledger.refs(arg(now, 4))) |id| try new_ids.put(s, id, {});
                for (old_ids.keys()) |id| if (!new_ids.contains(id)) try keys.put(s, try ledger.key(try ledger.text(arg(old, 2)), try ledger.text(arg(try ledger.read(id, true), 0))), {});
                for (new_ids.keys()) |id| if (!old_ids.contains(id)) try keys.put(s, try ledger.key(try ledger.text(arg(now, 2)), try ledger.text(arg(try ledger.read(id, false), 0))), {});
            }
        }
    }
    if (cohort_projection) for (records) |change| {
        const old = try ledger.read(change.id, true);
        const now = try ledger.read(change.id, false);
        const either = now orelse old;
        if (typeIs(either, "IFCRELDEFINESBYPROPERTIES")) {
            var before_ids: IdSet = .empty;
            var after_ids: IdSet = .empty;
            for (try ledger.refs(arg(old, 4))) |id| try before_ids.put(s, id, {});
            for (try ledger.refs(arg(now, 4))) |id| try after_ids.put(s, id, {});
            const changed_set = !optionalEql(arg(old, 5), arg(now, 5));
            var first: std.ArrayList(u64) = .empty;
            for (before_ids.keys()) |id| if (changed_set or !after_ids.contains(id)) try first.append(s, id);
            try Route.route(&routed, s, first.items, &cohort_projection);
            var second: std.ArrayList(u64) = .empty;
            for (after_ids.keys()) |id| if (changed_set or !before_ids.contains(id)) try second.append(s, id);
            try Route.route(&routed, s, second.items, &cohort_projection);
            for (try ledger.refs(arg(old, 5))) |id| try SetKeys.add(ledger, &keys, id, true);
            for (try ledger.refs(arg(now, 5))) |id| try SetKeys.add(ledger, &keys, id, false);
        }
        if (typeIs(either, "IFCPROPERTYSET")) {
            var old_names: std.StringArrayHashMapUnmanaged(void) = .empty;
            var names: std.StringArrayHashMapUnmanaged(void) = .empty;
            for (try ledger.refs(arg(old, 4))) |id| try old_names.put(s, try ledger.text(arg(try ledger.read(id, true), 0)), {});
            for (try ledger.refs(arg(now, 4))) |id| try names.put(s, try ledger.text(arg(try ledger.read(id, false), 0)), {});
            const different = old_names.count() != names.count() or for (old_names.keys()) |n| {
                if (!names.contains(n)) break true;
            } else false;
            if (different or old == null or now == null) {
                for (try ledger.setUsers(change.id, true)) |group| try Route.route(&routed, s, group.ids, &cohort_projection);
                for (try ledger.setUsers(change.id, false)) |group| try Route.route(&routed, s, group.ids, &cohort_projection);
            }
            var old_ids: IdSet = .empty;
            var new_ids: IdSet = .empty;
            for (try ledger.refs(arg(old, 4))) |id| try old_ids.put(s, id, {});
            for (try ledger.refs(arg(now, 4))) |id| try new_ids.put(s, id, {});
            for (old_ids.keys()) |id| if (!new_ids.contains(id)) try keys.put(s, try ledger.key(try ledger.text(arg(old, 2)), try ledger.text(arg(try ledger.read(id, true), 0))), {});
            for (new_ids.keys()) |id| if (!old_ids.contains(id)) try keys.put(s, try ledger.key(try ledger.text(arg(now, 2)), try ledger.text(arg(try ledger.read(id, false), 0))), {});
        }
        if (!cohort_projection) break;
    };
    const Fields = std.AutoArrayHashMapUnmanaged(u64, *const Binding);
    var maps: [2]std.StringArrayHashMapUnmanaged(Fields) = .{ .empty, .empty };
    if (!scalar_only and !cohort_projection) for ([_]bool{ true, false }) |before| for (sets.keys()) |id| {
        try Cancellation.check(ledger.token);
        const set = try ledger.read(id, before) orelse continue;
        for (try ledger.refs(arg(set, 4))) |property_id| {
            const property = try ledger.read(property_id, before);
            if (!typeIs(property, "IFCPROPERTYSINGLEVALUE")) continue;
            const field_key = try ledger.key(try ledger.text(arg(set, 2)), try ledger.text(arg(property, 0)));
            if (!keys.contains(field_key)) continue;
            const entry = try maps[if (before) 0 else 1].getOrPut(s, field_key);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            const fields = entry.value_ptr;
            var visible: ?std.AutoHashMapUnmanaged(u64, void) = null;
            if ((try ledger.read(id, false)) != null and (try ledger.read(property_id, false)) != null) {
                visible = .empty;
                for (try ledger.visible(id, property_id)) |user| try visible.?.put(s, user, {});
            }
            const value = try tokenKey(s, arg(property, 2));
            for (try ledger.setUsers(id, before)) |users| {
                const cohort = (try ledger.binding(.{ .set = id, .property = property_id, .source = users.source, .value = value }, before)).?;
                for (users.ids) |product| {
                    if (!before and visible != null and !visible.?.contains(product)) continue;
                    if (before and users.source == .type) {
                        if (routing.contains(product)) {
                            const field = try ledger.productField(product, field_key, true, false);
                            if (field == null or field.?.property != property_id) continue;
                        } else if (visible != null and !visible.?.contains(product)) continue;
                    }
                    const existing = fields.get(product);
                    if (existing == null or users.source == .occurrence) try fields.put(s, product, cohort);
                }
            }
        }
    };
    var value_records: std.AutoHashMapUnmanaged(u64, void) = .empty;
    if (scalar_only) for (records) |change| {
        try Cancellation.check(ledger.token);
        const item = try ledger.read(change.id, false);
        if (!typeIs(item, "IFCPROPERTYSINGLEVALUE")) continue;
        const previous = try ledger.read(item.?.id, true);
        const before = try tokenKey(s, arg(previous, 2));
        const after = try tokenKey(s, arg(item, 2));
        if (std.mem.eql(u8, before, after)) continue;
        for (try ledger.owners(item.?.id, .property, false)) |set| {
            const ids = try s.dupe(u64, try ledger.visibleUncached(set, item.?.id));
            sortIds(ids);
            if (ids.len == 0) continue;
            const set_name = try ledger.text(arg(try ledger.read(set, false), 2));
            const field = try ledger.text(arg(item, 0));
            try rows.append(s, .{
                .key = try std.fmt.allocPrint(s, "value:{s}\x01{s}:{d}", .{ set_name, field, ids[0] }),
                .structure = false,
                .field = field,
                .set_name = set_name,
                .before = before,
                .after = after,
                .product_ids = ids,
                .element = try ledger.element(ids[0]),
                .set = set,
                .property = item.?.id,
                .source = try ledger.setSource(set),
                .scope = if (ids.len > 1) .all else .only_this,
                .revert = .definition,
                .record_ids = try s.dupe(u64, &.{item.?.id}),
            });
            try value_records.put(s, item.?.id, {});
            for (ids) |product| try affected_out.put(s, product, {});
        }
    };
    if (cohort_projection) for (keys.keys()) |field_key| {
        try Cancellation.check(ledger.token);
        const set_name, const field = splitKey(field_key);
        var cohorts: std.ArrayList(Cohort) = .empty;
        const Add = struct {
            fn add(list: *std.ArrayList(Cohort), alloc: Allocator, old: ?Binding, current: ?Binding, ids: []const u64) !void {
                if (std.mem.eql(u8, valueOr(old), valueOr(current)) or ids.len == 0) return;
                for (list.items) |*existing| if (sameBinding(existing.old, old, false) and sameBinding(existing.current, current, true)) {
                    try existing.ids.appendSlice(alloc, ids);
                    return;
                };
                var copy: std.ArrayList(u64) = .empty;
                try copy.appendSlice(alloc, ids);
                try list.append(alloc, .{ .old = old, .current = current, .ids = copy });
            }
        };
        for (sets.keys()) |id| {
            const set = try ledger.read(id, false) orelse continue;
            const old_set = try ledger.read(id, true) orelse continue;
            if (!std.mem.eql(u8, try ledger.text(arg(set, 2)), set_name)) continue;
            const previous = for (try ledger.refs(arg(old_set, 4))) |property| {
                const p = try ledger.read(property, true);
                if (typeIs(p, "IFCPROPERTYSINGLEVALUE") and std.mem.eql(u8, try ledger.text(arg(p, 0)), field)) break p.?;
            } else continue; // New fields' current users are routed individually.
            for (try ledger.refs(arg(set, 4))) |property_id| {
                const property = try ledger.read(property_id, false);
                if (!typeIs(property, "IFCPROPERTYSINGLEVALUE") or !std.mem.eql(u8, try ledger.text(arg(property, 0)), field)) continue;
                const before = try tokenKey(s, arg(previous, 2));
                const after = try tokenKey(s, arg(property, 2));
                if (std.mem.eql(u8, before, after)) continue;
                const source = try ledger.setSource(id);
                var ids: std.ArrayList(u64) = .empty;
                for (try ledger.visible(id, property_id)) |product| if (!routed.contains(product)) try ids.append(s, product);
                try Add.add(&cohorts, s, .{ .set = id, .property = previous.id, .source = source, .value = before }, .{ .set = id, .property = property_id, .source = source, .value = after }, ids.items);
            }
        }
        for (routed.keys()) |id| try Add.add(&cohorts, s, try ledger.productField(id, field_key, true, false), try ledger.productField(id, field_key, false, false), &.{id});
        for (cohorts.items) |*cohort| {
            const b = cohort.current orelse cohort.old.?;
            const ids = cohort.ids.items;
            sortIds(ids);
            const complete = cohort.current != null and (try ledger.visible(b.set, b.property)).len == ids.len;
            try rows.append(s, .{
                .key = try std.fmt.allocPrint(s, "value:{s}:{d}", .{ field_key, ids[0] }),
                .structure = false,
                .field = field,
                .set_name = set_name,
                .before = valueOr(cohort.old),
                .after = valueOr(cohort.current),
                .product_ids = ids,
                .element = try ledger.element(ids[0]),
                .set = b.set,
                .property = b.property,
                .source = b.source,
                .scope = if (cohort.old == null) .added_set else if (cohort.old.?.source == .type and cohort.current != null and cohort.current.?.source == .occurrence) .type_override else if (complete and ids.len > 1) .all else .only_this,
                .revert = if (cohort.old == null or cohort.current == null) .none else if (complete) .definition else .products,
                .record_ids = try s.dupe(u64, &.{b.property}),
            });
            try value_records.put(s, b.property, {});
            for (ids) |product| try affected_out.put(s, product, {});
        }
    };
    if (!scalar_only and !cohort_projection) for (keys.keys()) |field_key| {
        try Cancellation.check(ledger.token);
        const empty: Fields = .empty;
        const old_fields = maps[0].getPtr(field_key) orelse &empty;
        const new_fields = maps[1].getPtr(field_key) orelse &empty;
        const Group = struct { old: ?*const Binding, current: ?*const Binding, ids: std.ArrayList(u64) };
        var groups: std.ArrayList(Group) = .empty;
        var products: IdSet = .empty;
        for (old_fields.keys()) |product| try products.put(s, product, {});
        for (new_fields.keys()) |product| try products.put(s, product, {});
        for (products.keys()) |product| {
            const old = old_fields.get(product) orelse try ledger.binding(try ledger.productField(product, field_key, true, false), true);
            const now = new_fields.get(product) orelse try ledger.binding(try ledger.productField(product, field_key, false, false), false);
            if (std.mem.eql(u8, valueOrPtr(old), valueOrPtr(now))) continue;
            // Map<old, Map<now, Group>>: groups ordered by first old, then first now.
            var insert_at: usize = groups.items.len;
            var found = false;
            for (groups.items, 0..) |*group, index| {
                if (group.old != old) continue;
                insert_at = index + 1;
                if (group.current == now) {
                    try group.ids.append(s, product);
                    found = true;
                    break;
                }
            }
            if (found) continue;
            var ids: std.ArrayList(u64) = .empty;
            try ids.append(s, product);
            try groups.insert(s, insert_at, .{ .old = old, .current = now, .ids = ids });
        }
        const set_name, const field = splitKey(field_key);
        for (groups.items) |*group| {
            const b = (group.current orelse group.old.?).*;
            const ids = group.ids.items;
            sortIds(ids);
            const complete = group.current != null and (try ledger.visible(b.set, b.property)).len == ids.len;
            const all = ids.len > 1 and complete;
            try rows.append(s, .{
                .key = try std.fmt.allocPrint(s, "value:{s}:{d}", .{ field_key, ids[0] }),
                .structure = false,
                .field = field,
                .set_name = set_name,
                .before = valueOrPtr(group.old),
                .after = valueOrPtr(group.current),
                .product_ids = ids,
                .element = try ledger.element(ids[0]),
                .set = b.set,
                .property = b.property,
                .source = b.source,
                .scope = if (group.old == null) .added_set else if (group.old.?.source == .type and group.current != null and group.current.?.source == .occurrence) .type_override else if (all) .all else .only_this,
                .revert = if (group.old == null or group.current == null) .none else if (complete) .definition else .products,
                .record_ids = try s.dupe(u64, &.{b.property}),
            });
            try value_records.put(s, b.property, {});
            for (ids) |product| try affected_out.put(s, product, {});
        }
    };
    for (records) |record| {
        try Cancellation.check(ledger.token);
        const id = record.id;
        const item = (try ledger.read(id, false)) orelse (try ledger.read(id, true)).?;
        const structural = std.mem.eql(u8, item.type, "IFCPROPERTYSET") or std.mem.startsWith(u8, item.type, "IFCREL") or record.kind != 0;
        const live = named.typeOf(ledger.model, id) != null;
        const is_product = live and !std.mem.startsWith(u8, item.type, "IFCPROPERTY") and !std.mem.startsWith(u8, item.type, "IFCREL") and ledger.liveIsA(id, "product_type", "IFCPRODUCT");
        if (is_product and record.kind == 0) for (record.attributes) |attribute| {
            const field: []const u8 = switch (attribute.index) {
                2 => "Name",
                3 => "Description",
                4 => if (ledger.liveIsA(id, "object_type", "IFCOBJECT")) "Object type" else continue,
                7 => if (ledger.liveIsA(id, "element_type", "IFCELEMENT")) "Tag" else continue,
                else => continue,
            };
            const before = try tokenKey(s, attribute.before);
            const after = try tokenKey(s, attribute.after);
            if (std.mem.eql(u8, before, after)) continue;
            try rows.append(s, .{
                .key = try std.fmt.allocPrint(s, "identity:{d}:{d}", .{ id, attribute.index }),
                .structure = false,
                .field = field,
                .before = before,
                .after = after,
                .product_ids = try s.dupe(u64, &.{id}),
                .element = try ledger.element(id),
                .attribute = attribute.index,
                .scope = .only_this,
                .revert = .attribute,
                .record_ids = try s.dupe(u64, &.{id}),
            });
            try affected_out.put(s, id, {});
            try value_records.put(s, id, {});
        };
        if (!(structural or !value_records.contains(id))) continue;
        var products: IdSet = .empty;
        if (std.mem.eql(u8, item.type, "IFCPROPERTYSET")) {
            for (try ledger.setUsers(id, false)) |group| for (group.ids) |product| try products.put(s, product, {});
            for (try ledger.setUsers(id, true)) |group| for (group.ids) |product| try products.put(s, product, {});
        } else if (std.mem.startsWith(u8, item.type, "IFCRELDEFINES")) {
            for (try ledger.refs(arg(try ledger.read(id, false), 4))) |product| try products.put(s, product, {});
            for (try ledger.refs(arg(try ledger.read(id, true), 4))) |product| try products.put(s, product, {});
        } else if (std.mem.eql(u8, item.type, "IFCPROPERTYSINGLEVALUE")) {
            for (rows.items) |row| if (!row.structure and std.mem.indexOfScalar(u64, row.record_ids, id) != null) for (row.product_ids) |product| try products.put(s, product, {});
        } else if (isType(item.type)) {
            for (try ledger.owners(id, .type, false)) |product| try products.put(s, product, {});
            for (try ledger.owners(id, .type, true)) |product| try products.put(s, product, {});
        } else if (is_product) try products.put(s, id, {});
        for (products.keys()) |product| try affected_out.put(s, product, {});
        const ids = products.keys();
        const set_name: ?[]const u8 = if (std.mem.eql(u8, item.type, "IFCPROPERTYSET")) try ledger.text(arg(item, 2)) else null;
        const named_set = set_name != null and set_name.?.len != 0;
        const same_as_type = named_set and ids.len == 1 and for (try ledger.refs(arg(item, 4))) |property| {
            const value = try ledger.read(property, false);
            const inherited = try ledger.productField(ids[0], try ledger.key(set_name.?, try ledger.text(arg(value, 0))), false, true);
            if (inherited == null or inherited.?.source != .type or !std.mem.eql(u8, inherited.?.value, try tokenKey(s, arg(value, 2)))) break false;
        } else true;
        var type_set = false;
        if (named_set) {
            const current_owners = try ledger.owners(id, .set, false);
            const set_owners = if (current_owners.len != 0) current_owners else try ledger.owners(id, .set, true);
            for (set_owners) |owner| {
                const view = (try ledger.read(owner, false)) orelse (try ledger.read(owner, true));
                if (isType(if (view) |v| v.type else "")) {
                    type_set = true;
                    break;
                }
            }
        }
        const label = if (named_set)
            try std.fmt.allocPrint(s, "{s} {s}", .{ if (type_set) "Type" else "Occurrence", set_name.? })
        else if (std.mem.eql(u8, item.type, "IFCPROPERTYSINGLEVALUE"))
            try std.fmt.allocPrint(s, "Property {s}", .{try ledger.text(arg(item, 0))})
        else if (std.mem.eql(u8, item.type, "IFCRELDEFINESBYPROPERTIES"))
            "Property set links"
        else
            try std.fmt.allocPrint(s, "{s} record", .{item.type});
        try rows.append(s, .{
            .key = try std.fmt.allocPrint(s, "structure:{d}", .{id}),
            .structure = true,
            .field = label,
            .set_name = if (named_set) set_name else null,
            .before = record.before orelse absent_field,
            .after = record.after orelse absent_field,
            .product_ids = ids,
            .element = if (ids.len != 0) try ledger.element(ids[0]) else null,
            .scope = if (record.kind == 1 and std.mem.eql(u8, item.type, "IFCPROPERTYSET")) .added_set else if (ids.len > 1) .all else .only_this,
            .revert = .none,
            .record_ids = try s.dupe(u64, &.{id}),
            .explanation = try std.fmt.allocPrint(s, "{s} structure. {s}The IFC records differ even if field values are equal. Use Undo / Redo for this structural change. After clearing history, reopen your last download or original file to discard structural edits.", .{
                switch (record.kind) {
                    1 => "Added",
                    2 => "Removed",
                    else => "Changed",
                },
                if (same_as_type) "Occurrence set has the same value as its type. " else "",
            }),
        });
    }
}

// ---------------------------------------------------------------- JSON

fn writeId(json: *Json, id: u64) !void {
    var buffer: [20]u8 = undefined;
    try json.write(std.fmt.bufPrint(&buffer, "{d}", .{id}) catch unreachable);
}
fn writeIds(json: *Json, ids: []const u64) !void {
    try json.beginArray();
    for (ids) |id| try writeId(json, id);
    try json.endArray();
}
fn writeText(json: *Json, s: Allocator, value: []const u8) !void {
    try json.write(try sanitized(s, value));
}
fn writeOptionalText(json: *Json, s: Allocator, value: ?[]const u8) !void {
    if (value) |v| try writeText(json, s, v) else try json.write(null);
}
fn writeElement(json: *Json, s: Allocator, e: Element) !void {
    try json.beginObject();
    try json.objectField("expressID");
    try writeId(json, e.id);
    try json.objectField("name");
    try writeText(json, s, e.name);
    try json.objectField("ifcClass");
    try writeText(json, s, e.ifc_class);
    try json.objectField("globalId");
    try writeText(json, s, e.global_id);
    try json.objectField("typeName");
    try writeText(json, s, e.type_name);
    try json.endObject();
}

fn writeLedger(json: *Json, s: Allocator, baseline: diff.Baseline, d: Diff, rows: []const Row, affected: []const u64) !void {
    try json.beginObject();
    try json.objectField("baseline");
    try json.write(@tagName(baseline));
    try json.objectField("revision");
    try json.write(d.revision);
    try json.objectField("baselineRevision");
    try json.write(d.baseline_revision);
    if (d.header_changed) {
        try json.objectField("headerChanged");
        try json.write(true);
    }
    try json.objectField("records");
    try json.beginArray();
    for (d.records) |record| {
        try json.beginObject();
        try json.objectField("expressID");
        try writeId(json, record.id);
        try json.objectField("kind");
        try json.write(([_][]const u8{ "modified", "added", "removed" })[record.kind]);
        try json.objectField("before");
        try writeOptionalText(json, s, record.before);
        try json.objectField("after");
        try writeOptionalText(json, s, record.after);
        try json.objectField("geometryChanged");
        try json.write(record.geometry);
        try json.objectField("attributes");
        try json.beginArray();
        for (record.attributes) |attribute| {
            try json.beginObject();
            try json.objectField("attribute");
            try json.write(attribute.index);
            try json.objectField("before");
            try writeOptionalText(json, s, attribute.before);
            try json.objectField("after");
            try writeOptionalText(json, s, attribute.after);
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("rows");
    try json.beginArray();
    for (rows) |row| {
        try json.beginObject();
        try json.objectField("key");
        try writeText(json, s, row.key);
        try json.objectField("kind");
        try json.write(if (row.structure) "structure" else "value");
        try json.objectField("field");
        try writeText(json, s, row.field);
        if (row.set_name) |set_name| {
            try json.objectField("setName");
            try writeText(json, s, set_name);
        }
        try json.objectField("before");
        try writeText(json, s, row.before);
        try json.objectField("after");
        try writeText(json, s, row.after);
        try json.objectField("productIDs");
        try writeIds(json, row.product_ids);
        try json.objectField("element");
        if (row.element) |e| try writeElement(json, s, e) else try json.write(null);
        if (row.set) |set| {
            try json.objectField("set");
            try writeId(json, set);
        }
        if (row.property) |property| {
            try json.objectField("property");
            try writeId(json, property);
        }
        if (row.attribute) |attribute| {
            try json.objectField("attribute");
            try json.write(attribute);
        }
        if (row.source) |source| {
            try json.objectField("source");
            try json.write(source.name());
        }
        try json.objectField("scope");
        try json.write(row.scope.label());
        try json.objectField("count");
        try json.write(row.product_ids.len);
        try json.objectField("revert");
        try json.write(@tagName(row.revert));
        try json.objectField("recordIDs");
        try writeIds(json, row.record_ids);
        if (row.explanation) |explanation| {
            try json.objectField("explanation");
            try writeText(json, s, explanation);
        }
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("affectedIDs");
    try writeIds(json, affected);
    try json.endObject();
}

// ---------------------------------------------------------------- queries

/// Overlay diagnostics are write state; a read query leaves them as found.
fn preserveFailure(model: *Owner) @TypeOf(model.overlay.last_write_failure) {
    return model.overlay.last_write_failure;
}

fn ledgerQuery(model: *Owner, context: *Context, baseline: diff.Baseline, token: ?*Cancellation) !*Result {
    try Cancellation.check(token);
    if (model.overlay.pending != null) return error.TransactionActive;
    const saved_failure = preserveFailure(model);
    defer model.overlay.last_write_failure = saved_failure;
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const s = scratch.allocator();
    const d = try decodeDiff(s, try diff.encode(s, model.base(), &model.overlay, baseline));
    var ledger: Ledger = .{ .s = s, .model = model, .token = token, .context = context, .records = d.records };
    for (d.records) |*record| try ledger.changes.put(s, record.id, record);
    var rows: std.ArrayList(Row) = .empty;
    var affected: IdSet = .empty;
    try build(&ledger, &rows, &affected);
    const ids = try s.dupe(u64, affected.keys());
    sortIds(ids);
    try Cancellation.check(token);
    var output: std.Io.Writer.Allocating = .init(s);
    var json: Json = .{ .writer = &output.writer };
    try writeLedger(&json, s, baseline, d, rows.items, ids);
    return helpers.bytesResult(model, output.written());
}

/// TS getEditLedger(baseline): the diff records plus the ledger rows and
/// affected product IDs. baseline: 0 original, 1 saved (the TS default).
pub export fn slopifc_native_edit_get_edit_ledger(owner: ?*Owner, baseline: u32, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    const which = std.enums.fromInt(diff.Baseline, baseline) orelse return abi.fail(err_out, error.InvalidArgument, .{});
    var context: Context = .{};
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, ledgerQuery, .{ which, token });
}

pub const max_page = 100;

fn elementsQuery(model: *Owner, context: *Context, ids: []const u64, filter: []const u8, offset: u64, limit: u64, token: ?*Cancellation) !*Result {
    _ = context;
    try Cancellation.check(token);
    if (model.overlay.pending != null) return error.TransactionActive;
    const saved_failure = preserveFailure(model);
    defer model.overlay.last_write_failure = saved_failure;
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const s = scratch.allocator();
    const query = try lowered(s, filter);
    const cap: u64 = if (limit == 0) std.math.maxInt(u64) else @min(max_page, limit);
    var groups: std.StringArrayHashMapUnmanaged(u64) = .empty;
    var elements: std.ArrayList(Element) = .empty;
    var total: u64 = 0;
    for (ids, 0..) |id, index| {
        if (index % 4096 == 0) try Cancellation.check(token);
        var type_name: []const u8 = "";
        for (try helpers.referenceOwners(model, token, id, 4, s)) |t| {
            type_name = named.text(model, t, 2, s) orelse "";
            break;
        }
        const e = try elementOf(model, id, type_name, s);
        if (query.len != 0) {
            const haystack = try lowered(s, try std.fmt.allocPrint(s, "{s} {s} {s} {s} #{d}", .{ e.name, e.ifc_class, e.global_id, e.type_name, id }));
            if (std.mem.indexOf(u8, haystack, query) == null) continue;
        }
        const label = if (e.type_name.len != 0) try std.fmt.allocPrint(s, "{s} \u{b7} {s}", .{ e.ifc_class, e.type_name }) else e.ifc_class;
        const entry = try groups.getOrPut(s, label);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
        if (total >= offset and elements.items.len < cap) try elements.append(s, e);
        total += 1;
    }
    var output: std.Io.Writer.Allocating = .init(s);
    var json: Json = .{ .writer = &output.writer };
    try json.beginObject();
    try json.objectField("total");
    try json.write(total);
    try json.objectField("groups");
    try json.beginArray();
    for (groups.keys(), groups.values()) |label, count| {
        try json.beginObject();
        try json.objectField("label");
        try writeText(&json, s, label);
        try json.objectField("count");
        try json.write(count);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("elements");
    try json.beginArray();
    for (elements.items) |e| try writeElement(&json, s, e);
    try json.endArray();
    try json.endObject();
    return helpers.bytesResult(model, output.written());
}

/// TS getLedgerElements(ids, { filter, offset, limit }): identity labels,
/// class/type groups and one page. limit 0 returns every match; other limits
/// are capped at 100 (the TS default is 50). The filter is UTF-8 and matches
/// case-insensitively.
pub export fn slopifc_native_edit_get_ledger_elements(owner: ?*Owner, ids_ptr: ?[*]const u64, count: u64, filter: ?[*]const u8, filter_len: u64, offset: u64, limit: u64, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    const ids = helpers.ids(ids_ptr, count) catch |err| return abi.fail(err_out, err, .{});
    for (ids) |id| if (id == 0) return abi.fail(err_out, error.InvalidEntityId, .{});
    const text_filter: []const u8 = if (filter_len == 0) "" else if (filter) |ptr| ptr[0 .. std.math.cast(usize, filter_len) orelse return abi.fail(err_out, error.InvalidArgument, .{})] else return abi.fail(err_out, error.InvalidArgument, .{});
    if (!std.unicode.utf8ValidateSlice(text_filter)) return abi.fail(err_out, error.InvalidArgument, .{});
    var context: Context = .{};
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, elementsQuery, .{ ids, text_filter, offset, limit, token });
}

test "JS number formatting matches Number::toString" {
    const cases = .{
        .{ 2.5, "2.5" },                                        .{ 1.0, "1" },                                   .{ -1.5, "-1.5" },     .{ 0.1, "0.1" },
        .{ 1e21, "1e+21" },                                     .{ 1e20, "100000000000000000000" },              .{ 1.5e-7, "1.5e-7" }, .{ 0.000001, "0.000001" },
        .{ 123.456, "123.456" },                                .{ 1e-7, "1e-7" },                               .{ -0.0, "0" },        .{ 5e-324, "5e-324" },
        .{ 1.7976931348623157e308, "1.7976931348623157e+308" }, .{ 0.30000000000000004, "0.30000000000000004" },
    };
    inline for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try writeJsNumber(std.testing.allocator, &out, case[0]);
        try std.testing.expectEqualStrings(case[1], out.items);
    }
}
