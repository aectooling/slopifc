//! ISO 10303-21 binary literal validation and decoding.

const std = @import("std");
const Error = @import("error.zig").Error;

pub const Binary = struct {
    data: []const u8,
    bit_length: u64,

    pub fn format(self: Binary, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeByte('"');
        if (self.bit_length == 0) {
            try writer.writeAll("0\"");
            return;
        }

        const digit_count = (self.bit_length + 3) / 4;
        const unused: u8 = @intCast(digit_count * 4 - self.bit_length);
        try writer.writeByte('0' + unused);
        const hex = "0123456789ABCDEF";
        for (0..@as(usize, @intCast(digit_count))) |index| {
            const byte = self.data[index / 2];
            const nibble: u8 = if (index % 2 == 0) byte >> 4 else byte & 0x0f;
            try writer.writeByte(hex[nibble]);
        }
        try writer.writeByte('"');
    }
};

pub fn decode(allocator: std.mem.Allocator, raw: []const u8) Error!Binary {
    const bit_length = try inspect(raw);
    const digits = raw[2 .. raw.len - 1];
    const bytes = try allocator.alloc(u8, (digits.len + 1) / 2);
    _ = decodeDigits(digits, bytes);
    return .{ .data = bytes, .bit_length = bit_length };
}

pub fn decodeInto(raw: []const u8, out: []u8) Error![]const u8 {
    _ = try inspect(raw);
    const digits = raw[2 .. raw.len - 1];
    const byte_len = (digits.len + 1) / 2;
    if (out.len < byte_len) return Error.ResourceLimit;
    return decodeDigits(digits, out[0..byte_len]);
}

fn decodeDigits(digits: []const u8, out: []u8) []const u8 {
    @memset(out, 0);
    for (digits, 0..) |digit, i| {
        const shift: u3 = if (i % 2 == 0) 4 else 0;
        out[i / 2] |= hexValue(digit).? << shift;
    }
    return out;
}

pub fn inspect(raw: []const u8) Error!u64 {
    if (raw.len < 3 or raw[0] != '"' or raw[raw.len - 1] != '"') {
        return Error.MalformedToken;
    }
    const body = raw[1 .. raw.len - 1];
    const unused = hexValue(body[0]) orelse return Error.MalformedToken;
    if (unused > 3) return Error.MalformedToken;
    const digits = body[1..];
    if (digits.len == 0 and unused != 0) return Error.MalformedToken;
    for (digits) |digit| _ = hexValue(digit) orelse return Error.MalformedToken;

    const total_bits = std.math.mul(u64, @intCast(digits.len), 4) catch return Error.ValueOutOfRange;
    if (unused > total_bits) return Error.MalformedToken;
    if (digits.len != 0 and unused != 0) {
        const last = hexValue(digits[digits.len - 1]).?;
        const padding_mask: u8 = (@as(u8, 1) << @intCast(unused)) - 1;
        if ((last & padding_mask) != 0) return Error.MalformedToken;
    }

    return total_bits - unused;
}

fn hexValue(c: u8) ?u8 {
    return if (c >= '0' and c <= '9')
        c - '0'
    else if (c >= 'A' and c <= 'F')
        c - 'A' + 10
    else if (c >= 'a' and c <= 'f')
        c - 'a' + 10
    else
        null;
}
