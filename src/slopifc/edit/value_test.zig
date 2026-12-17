const std = @import("std");
const codec = @import("value.zig");
const Value = codec.Value;
const real = @import("real.zig");
const tok = @import("../parser/step_tokenizer.zig");
const strings = @import("../parser/step_string.zig");
const binary = @import("../parser/step_binary.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
fn readBack(v: Value, tokens: *tok.Tokenizer) anyerror!void {
    const t = try tokens.next();
    switch (v) {
        .omitted => try expect(t == .omitted),
        .derived => try expect(t == .asterisk),
        .integer => |x| {
            try expect(t == .integer);
            try std.testing.expectEqual(x, try std.fmt.parseInt(i64, t.integer, 10));
        },
        .real32 => |x| {
            try expect(t == .real);
            try std.testing.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(try std.fmt.parseFloat(f32, t.real))));
            const narrowed: f32 = @floatCast(tok.parseFiniteF64(t.real).?);
            try std.testing.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(narrowed)));
        },
        .real64 => |x| {
            try expect(t == .real);
            try std.testing.expectEqual(@as(u64, @bitCast(x)), @as(u64, @bitCast(tok.parseFiniteF64(t.real).?)));
        },
        .boolean => |x| {
            try expect(t == .enum_);
            try std.testing.expectEqualStrings(if (x) ".T." else ".F.", t.enum_);
        },
        .logical => |x| {
            try expect(t == .enum_);
            try std.testing.expectEqualStrings(switch (x) {
                .false_ => ".F.",
                .true_ => ".T.",
                .unknown => ".U.",
            }, t.enum_);
        },
        .enumeration => |x| {
            try expect(t == .enum_);
            try expect(std.ascii.eqlIgnoreCase(x, t.enum_[1 .. t.enum_.len - 1]));
        },
        .string => |x| {
            try expect(t == .string);
            const buf = try a.alloc(u8, t.string.len);
            defer a.free(buf);
            try std.testing.expectEqualStrings(x, try strings.decodeStringPayloadStrict(t.string[1 .. t.string.len - 1], buf));
        },
        .binary => |x| {
            try expect(t == .binary);
            const d = try binary.decode(a, t.binary);
            defer a.free(d.data);
            try std.testing.expectEqual(x.bit_length, d.bit_length);
            try std.testing.expectEqualSlices(u8, x.data, d.data);
        },
        .ref => |x| {
            try expect(t == .ref_);
            try std.testing.expectEqual(x, try std.fmt.parseInt(u64, t.ref_, 10));
        },
        .typed => |x| {
            try expect(t == .keyword and std.ascii.eqlIgnoreCase(x.name, t.keyword));
            try expect(try tokens.next() == .l_paren);
            try readBack(x.value.*, tokens);
            try expect(try tokens.next() == .r_paren);
        },
        .list => |xs| {
            try expect(t == .l_paren);
            for (xs, 0..) |x, i| {
                if (i != 0) try expect(try tokens.next() == .comma);
                try readBack(x, tokens);
            }
            try expect(try tokens.next() == .r_paren);
        },
    }
}
fn property(v: Value) !void {
    const wire = try codec.encode(a, v);
    defer a.free(wire);
    var decoded = try codec.decode(a, wire);
    defer decoded.deinit();
    const again = try codec.encode(a, decoded.value);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, wire, again);
    const text = try codec.stepAlloc(a, decoded.value);
    defer a.free(text);
    for (text) |c| try expect(c < 128);
    var tokens = tok.Tokenizer.initStrict(text);
    try readBack(v, &tokens);
    try expect(try tokens.next() == .eof);
}
test "value codec all tags nested typed lists and every binary padding" {
    const label: Value = .{ .string = "it's \\text é 😀" };
    const vs = [_]Value{ .omitted, .derived, .{ .integer = std.math.minInt(i64) }, .{ .integer = std.math.maxInt(i64) }, .{ .real32 = -0.0 }, .{ .real64 = 0.0 }, .{ .boolean = true }, .{ .boolean = false }, .{ .logical = .unknown }, .{ .logical = .false_ }, .{ .logical = .true_ }, label, .{ .enumeration = "user_defined" }, .{ .ref = std.math.maxInt(u64) }, .{ .typed = .{ .name = "IfcLabel", .value = &label } }, .{ .list = &.{ .{ .list = &.{} }, .{ .list = &.{.{ .integer = 123 }} } } } };
    try property(.{ .list = &vs });
    for (0..65) |bits| {
        var bytes = [_]u8{ 255, 255, 255, 255, 255, 255, 255, 255 };
        if (bits % 8 != 0) bytes[bits / 8] &= @as(u8, 255) << @intCast(8 - bits % 8);
        try property(.{ .binary = .{ .data = bytes[0 .. (bits + 7) / 8], .bit_length = bits } });
    }
}
test "value strings all controls DEL C1 astral apostrophes and backslashes" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..160) |cp| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(@intCast(cp), &buf);
        try text.appendSlice(a, buf[0..n]);
    }
    try text.appendSlice(a, "'\\X2\\0000\\X0\\😀𐀀􏿿é\u{2028}");
    try property(.{ .string = text.items });
    var random = std.Random.DefaultPrng.init(0x51ab421);
    for (0..1000) |_| {
        text.clearRetainingCapacity();
        for (0..32) |_| {
            const cp = random.random().intRangeAtMost(u21, 0, 0x10ffff);
            if (cp >= 0xd800 and cp <= 0xdfff) continue;
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(cp, &buf);
            try text.appendSlice(a, buf[0..n]);
        }
        try property(.{ .string = text.items });
    }
}
