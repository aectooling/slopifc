//! Explicit STEP header changes share the entity transaction and save writer.
const std = @import("std");
const edit = @import("overlay.zig");
const Tokenizer = @import("../parser/step_tokenizer.zig").LazyTokenizer;
const AttrIterator = @import("../parser/record_store.zig").AttrIterator;
const statementEnd = @import("writer.zig").statementEnd;

// Part 21 FILE_NAME uses STRING(256), including each entry in author.
pub const max_text_length = 256;

pub const Stamp = struct {
    timestamp: []const u8,
    authors: []const []const u8,
    originating_system: []const u8,
};

fn digits(text: []const u8) !u16 {
    var result: u16 = 0;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidHeaderStamp;
        result = result * 10 + (byte - '0');
    }
    return result;
}

fn monthLength(year: u16, month: u16) u16 {
    if (month == 2) return 28 + @as(u16, @intFromBool(std.time.epoch.isLeapYear(year)));
    // Months alternate between 31 and 30 days, starting over in August.
    return if (month <= 7) 30 + month % 2 else 31 - month % 2;
}

/// Part 21 uses the extended complete calendar date and time, with an optional zone.
pub fn validateTimestamp(text: []const u8) !void {
    if (text.len > max_text_length) return error.StringTooLong;
    if (text.len < 19 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':')
        return error.InvalidHeaderStamp;
    const year = try digits(text[0..4]);
    const month = try digits(text[5..7]);
    const day = try digits(text[8..10]);
    const hour = try digits(text[11..13]);
    const minute = try digits(text[14..16]);
    const second = try digits(text[17..19]);
    if (month < 1 or month > 12 or day < 1 or hour > 24 or minute > 59 or second > 60)
        return error.InvalidHeaderStamp;
    const last_day = monthLength(year, month);
    if (day > last_day) return error.InvalidHeaderStamp;
    if (hour == 24 and (minute != 0 or second != 0)) return error.InvalidHeaderStamp;

    var end: usize = 19;
    if (end < text.len and (text[end] == '.' or text[end] == ',')) {
        end += 1;
        const start = end;
        while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {
            if (hour == 24 and text[end] != '0') return error.InvalidHeaderStamp;
        }
        if (end == start) return error.InvalidHeaderStamp;
    }
    const zone = text[end..];
    if (zone.len == 0) {
        if (second == 60 and day != 1 and day != last_day) return error.InvalidHeaderStamp;
        return;
    }
    var offset: i32 = 0;
    if (!std.mem.eql(u8, zone, "Z")) {
        if ((zone.len != 3 and zone.len != 6) or (zone[0] != '+' and zone[0] != '-')) return error.InvalidHeaderStamp;
        const hours = try digits(zone[1..3]);
        if (hours > 23) return error.InvalidHeaderStamp;
        offset = @as(i32, hours) * 60;
        if (zone.len == 6) {
            if (zone[3] != ':') return error.InvalidHeaderStamp;
            const minutes = try digits(zone[4..6]);
            if (minutes > 59) return error.InvalidHeaderStamp;
            offset += minutes;
        }
        if (zone[0] == '-') offset = -offset;
    }
    // A positive leap second falls at the end of a UTC month.
    if (second == 60) {
        const utc_minute = @as(i32, hour) * 60 + minute - offset;
        if (@mod(utc_minute, 1440) != 1439 or day != (if (utc_minute < 0) @as(u16, 1) else last_day))
            return error.InvalidHeaderStamp;
    }
}

fn validateText(text: []const u8) !void {
    const length = std.unicode.utf8CountCodepoints(text) catch return error.InvalidUtf8;
    if (length > max_text_length) return error.StringTooLong;
}

/// Borrow the argument list of a staged FILE_NAME statement for serialization.
pub fn payload(statement: []const u8) ![]const u8 {
    var tokens = @import("../parser/step_tokenizer.zig").Tokenizer.init(statement);
    if (try tokens.next() != .keyword) return error.InvalidHeaderStamp;
    return @import("../parser/header.zig").readBalancedParens(&tokens);
}

fn fileName(base: edit.Base) ![]const u8 {
    const source = base.store.source;
    var rest = source[try statementEnd(source)..]; // ISO-10303-21;
    var in_header = false;
    while (rest.len != 0) {
        var tokens = Tokenizer.init(rest);
        try tokens.skipTrivia();
        const start = tokens.position();
        const first = try tokens.next();
        if (first != .keyword) break;
        const keyword = first.keyword;
        if (std.ascii.eqlIgnoreCase(keyword, "ENDSEC") or std.ascii.eqlIgnoreCase(keyword, "DATA")) break;
        const end = try statementEnd(rest);
        if (in_header and std.ascii.eqlIgnoreCase(keyword, "FILE_NAME")) return rest[start..end];
        if (!in_header and !std.ascii.eqlIgnoreCase(keyword, "HEADER")) break;
        in_header = true;
        rest = rest[end..];
    }
    return error.MissingFileName;
}

/// Keep the original statement spelling, separators, trivia and unstamped fields.
/// May be called alongside entity edits. Any failed stage aborts the transaction.
pub fn stage(o: *edit.EditOverlay, base: edit.Base, stamp: Stamp) !void {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    if (stamp.authors.len == 0 or stamp.originating_system.len == 0) return error.InvalidHeaderStamp;
    try validateTimestamp(stamp.timestamp);
    for (stamp.authors) |author| try validateText(author);
    try validateText(stamp.originating_system);

    const original = try fileName(base);
    const start = @intFromPtr(original.ptr) - @intFromPtr(base.store.owned.ptr);
    const end = start + original.len;
    const previous = o.pending.?.header orelse o.header;
    const statement = if (previous) |patch| o.bytes(base, patch.body) else original;

    var out: std.Io.Writer.Allocating = .init(o.allocator);
    defer out.deinit();
    writeStamp(&out.writer, statement, stamp) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    if (std.mem.eql(u8, statement, out.written())) return;
    try o.stageHeader(start, end, out.written());
}

fn writeStamp(w: *std.Io.Writer, statement: []const u8, stamp: Stamp) !void {
    var fields = AttrIterator.init(statement);
    var cursor: usize = 0;
    for (0..7) |index| {
        const field = fields.next() orelse return error.InvalidHeaderStamp;
        if (index != 1 and index != 2 and index != 5) continue;
        var tokens = Tokenizer.init(field);
        try tokens.skipTrivia();
        const first = tokens.position();
        var last = first;
        while (true) {
            if (try tokens.next() == .eof) break;
            last = tokens.position();
        }
        if (first == last) return error.InvalidHeaderStamp;
        const offset = @intFromPtr(field.ptr) - @intFromPtr(statement.ptr);
        try w.writeAll(statement[cursor .. offset + first]);
        switch (index) {
            1 => try edit.values.writeStep(.{ .string = stamp.timestamp }, w),
            2 => {
                try w.writeByte('(');
                for (stamp.authors, 0..) |author, i| {
                    if (i != 0) try w.writeByte(',');
                    try edit.values.writeStep(.{ .string = author }, w);
                }
                try w.writeByte(')');
            },
            5 => try edit.values.writeStep(.{ .string = stamp.originating_system }, w),
            else => unreachable,
        }
        cursor = offset + last;
    }
    if (fields.next() != null) return error.InvalidHeaderStamp;
    try w.writeAll(statement[cursor..]);
}
