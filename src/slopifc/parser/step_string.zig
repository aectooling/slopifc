//! Allocation-free decoding of ISO 10303-21 string payloads.
//!
//! Payloads exclude the surrounding apostrophes. Callers provide an output
//! buffer at least as large as the payload; decoded UTF-8 never needs more
//! bytes than the controlled-character escape that represents it.

const std = @import("std");

/// Optional owned decode for names whose original STEP spelling is retained.
/// `text` may be shorter than the allocation, so free the complete `buffer`.
pub const OwnedPayload = struct {
    buffer: []u8,
    text: []const u8,

    pub fn deinit(self: OwnedPayload, allocator: std.mem.Allocator) void {
        allocator.free(self.buffer);
    }
};

pub fn decodeOwnedIfNeeded(allocator: std.mem.Allocator, payload: []const u8) @import("error.zig").Error!?OwnedPayload {
    if (!needsDecoding(payload)) return null;
    const buffer = try allocator.alloc(u8, payload.len);
    errdefer allocator.free(buffer);
    const text = decodeStringPayloadStrict(payload, buffer) catch |err| return switch (err) {
        error.UnsupportedFeature => error.UnsupportedFeature,
        else => error.MalformedToken,
    };
    return .{ .buffer = buffer, .text = text };
}

/// True when `payload` needs escape decoding, line-break stripping, or strict escape validation.
pub fn needsDecoding(payload: []const u8) bool {
    return std.mem.indexOfAny(u8, payload, "'\\\r\n") != null;
}

/// Resolve doubled apostrophes and `\X2\`/`\X4\` controlled-character
/// directives into caller-owned storage. Malformed directives pass through
/// verbatim, matching the parser's historical best-effort behavior.
///
/// Returns an empty slice when `out` is smaller than `payload`.
pub fn decodeStringPayload(payload: []const u8, out: []u8) []u8 {
    return decodeStringPayloadStrict(payload, out) catch {
        if (out.len < payload.len) return out[0..0];
        @memcpy(out[0..payload.len], payload);
        return out[0..payload.len];
    };
}

/// Strict decoder for every string directive in the supported profile.
pub fn decodeStringPayloadStrict(payload: []const u8, out: []u8) error{ MalformedToken, UnsupportedFeature }![]u8 {
    if (out.len < payload.len) return out[0..0];
    var truncated = false;
    const len = processStringPayload(.strict, payload, out, &truncated, {}, null) catch |err| return switch (err) {
        error.NoSpaceLeft => unreachable, // Decoded text never exceeds its exchange spelling.
        error.MalformedToken => error.MalformedToken,
        error.UnsupportedFeature => error.UnsupportedFeature,
    };
    return out[0..len];
}

/// Best-effort decode with byte checkpoints, including within a Unicode escape.
pub fn decodeStringPayloadPolling(payload: []const u8, out: []u8, poll: anytype) ![]u8 {
    if (out.len < payload.len) return out[0..0];
    var truncated = false;
    const len = processStringPayload(.strict, payload, out, &truncated, poll, null) catch |err| switch (err) {
        error.MalformedToken, error.UnsupportedFeature => {
            try poll.restart();
            var offset: usize = 0;
            while (offset < payload.len) {
                try poll.before(offset, 1);
                const end = @min(payload.len, poll.limit);
                @memcpy(out[offset..end], payload[offset..end]);
                offset = end;
            }
            return out[0..payload.len];
        },
        error.NoSpaceLeft => unreachable,
        else => return err,
    };
    return out[0..len];
}

/// Decode into a buffer bounded by decoded size instead of exchange spelling.
/// Useful for allocation-free lookups: arbitrarily many page directives or
/// long Unicode escapes can still encode a short name. Fails on exhaustion.
pub fn decodeStringPayloadBounded(payload: []const u8, out: []u8) ![]u8 {
    var truncated = false;
    const len = try processStringPayload(.strict, payload, out, &truncated, {}, null);
    return out[0..len];
}

pub const PrefixDecode = struct {
    prefix: []u8,
    truncated: bool,
};

/// Strictly validate the entire STEP string payload while capturing as many
/// complete UTF-8 code points as fit into `out`. Never stops early on buffer
/// exhaustion, so malformed escapes after the prefix still fail cleanly.
pub fn decodeStringPayloadPrefixStrict(payload: []const u8, out: []u8) error{ MalformedToken, UnsupportedFeature }!PrefixDecode {
    var truncated = false;
    var len = processStringPayload(.prefix, payload, out, &truncated, {}, null) catch |err| return switch (err) {
        error.NoSpaceLeft => unreachable,
        error.MalformedToken => error.MalformedToken,
        error.UnsupportedFeature => error.UnsupportedFeature,
    };
    if (truncated) {
        len = trimIncompleteTrailingUtf8(out[0..len]);
    }
    return .{ .prefix = out[0..len], .truncated = truncated };
}

fn trimIncompleteTrailingUtf8(slice: []const u8) usize {
    var pos = slice.len;
    var cont: usize = 0;
    while (pos > 0 and cont < 3 and (slice[pos - 1] & 0xC0) == 0x80) : (cont += 1) {
        pos -= 1;
    }
    if (pos == 0) return slice.len;
    const lead_index = pos - 1;
    const expected = std.unicode.utf8ByteSequenceLength(slice[lead_index]) catch return slice.len;
    if (expected > 1 and lead_index + expected > slice.len) {
        return lead_index;
    }
    return slice.len;
}

/// Validate string directives without allocating or materializing UTF-8.
pub fn validateStringPayloadStrict(payload: []const u8) error{ MalformedToken, UnsupportedFeature, NoSpaceLeft }!void {
    var truncated = false;
    _ = try processStringPayload(.none, payload, &.{}, &truncated, {}, null);
}

/// Replay only a rejected payload. The failing directive starts at the
/// decoder's outer cursor, even when its operands span physical lines.
pub fn failureOffset(payload: []const u8) ?usize {
    var offset: usize = undefined;
    var truncated = false;
    _ = processStringPayload(.none, payload, &.{}, &truncated, {}, &offset) catch return offset;
    return null;
}

const OutputMode = enum { none, strict, prefix };

fn PayloadError(comptime Poll: type) type {
    const Base = error{ MalformedToken, UnsupportedFeature, NoSpaceLeft };
    return if (Poll == void) Base else Base || error{ ClosedModel, Cancelled };
}

fn nextSignificantByte(
    src: []const u8,
    index: *usize,
    poll: anytype,
) PayloadError(@TypeOf(poll))!?u8 {
    while (index.* < src.len) {
        if (@TypeOf(poll) != void) try poll.before(index.*, 1);
        const c = src[index.*];
        index.* += 1;
        if (c == '\n' or c == '\r') continue;
        return c;
    }
    return null;
}

fn appendByte(comptime mode: OutputMode, byte: u8, out: []u8, offset: usize, truncated: *bool) error{NoSpaceLeft}!usize {
    switch (mode) {
        .none => return offset + 1,
        .strict => {
            if (offset == out.len) return error.NoSpaceLeft;
            out[offset] = byte;
            return offset + 1;
        },
        .prefix => {
            if (!truncated.* and offset < out.len) {
                out[offset] = byte;
                return offset + 1;
            }
            truncated.* = true;
            return offset;
        },
    }
}

fn processStringPayload(comptime mode: OutputMode, payload: []const u8, out: []u8, truncated: *bool, poll: anytype, failure: ?*usize) PayloadError(@TypeOf(poll))!usize {
    var oi: usize = 0;
    var i: usize = 0;
    var page: u8 = 'A';
    while (i < payload.len) {
        if (@TypeOf(poll) != void) try poll.before(i, 1);
        const start = i;
        errdefer if (failure) |offset| {
            offset.* = start;
        };
        const c = payload[i];
        if (c == '\n' or c == '\r') {
            i += 1;
            continue;
        }
        if (c == '\'') {
            i += 1;
            if ((try nextSignificantByte(payload, &i, poll)) != '\'') return error.MalformedToken;
            oi = try appendByte(mode, '\'', out, oi, truncated);
        } else if (c == '\\') {
            i += 1;
            const directive = (try nextSignificantByte(payload, &i, poll)) orelse return error.MalformedToken;
            switch (directive) {
                '\\' => {
                    oi = try appendByte(mode, '\\', out, oi, truncated);
                },
                'N', 'F' => {
                    // ISO 10303-21 Clause 13: \N\ (newline) and \F\ (form feed)
                    // are printer formatting directives and contribute nothing
                    // to the effective contents of the string.
                    if ((try nextSignificantByte(payload, &i, poll)) != '\\') return error.MalformedToken;
                },
                'P' => {
                    const next_page = (try nextSignificantByte(payload, &i, poll)) orelse return error.MalformedToken;
                    if (next_page < 'A' or next_page > 'I') return error.MalformedToken;
                    if ((try nextSignificantByte(payload, &i, poll)) != '\\') return error.MalformedToken;
                    page = next_page;
                },
                'S' => {
                    if ((try nextSignificantByte(payload, &i, poll)) != '\\') return error.MalformedToken;
                    const byte = (try nextSignificantByte(payload, &i, poll)) orelse return error.MalformedToken;
                    if (byte < 0x20 or byte > 0x7E) return error.MalformedToken;
                    const code: u21 = if (page == 'A') @as(u21, byte) + 0x80 else alphabet_pages[page - 'B'][byte - 0x20];
                    if (code == 0) return error.MalformedToken;
                    oi = try appendCodepoint(mode, code, out, oi, truncated);
                },
                'X' => {
                    const sub = (try nextSignificantByte(payload, &i, poll)) orelse return error.MalformedToken;
                    if (sub == '\\') {
                        const h0 = hexNibble((try nextSignificantByte(payload, &i, poll)) orelse return error.MalformedToken) orelse return error.MalformedToken;
                        const h1 = hexNibble((try nextSignificantByte(payload, &i, poll)) orelse return error.MalformedToken) orelse return error.MalformedToken;
                        const code: u21 = (@as(u21, h0) << 4) | @as(u21, h1);
                        oi = try appendCodepoint(mode, code, out, oi, truncated);
                    } else if (sub == '2' or sub == '4') {
                        if ((try nextSignificantByte(payload, &i, poll)) != '\\') return error.MalformedToken;
                        oi = try processXEscape(mode, payload, &i, sub == '2', out, oi, truncated, poll);
                    } else {
                        return error.MalformedToken;
                    }
                },
                else => return error.MalformedToken,
            }
        } else {
            oi = try appendByte(mode, c, out, oi, truncated);
            i += 1;
        }
    }
    return oi;
}

// ISO 10303-21 6.4.3.2: A..I select ISO 8859-1..9 within one string.
// Unicode Consortium authoritative mappings, https://www.unicode.org/Public/MAPPINGS/ISO8859/
// ISO 8859-7:2003 and ISO 8859-8:1999; zero denotes an undefined slot.
// Only A0..FE are reachable through STEP's graphic shift operand.
pub const alphabet_pages = [8][95]u21{
    .{ 0x00A0, 0x0104, 0x02D8, 0x0141, 0x00A4, 0x013D, 0x015A, 0x00A7, 0x00A8, 0x0160, 0x015E, 0x0164, 0x0179, 0x00AD, 0x017D, 0x017B, 0x00B0, 0x0105, 0x02DB, 0x0142, 0x00B4, 0x013E, 0x015B, 0x02C7, 0x00B8, 0x0161, 0x015F, 0x0165, 0x017A, 0x02DD, 0x017E, 0x017C, 0x0154, 0x00C1, 0x00C2, 0x0102, 0x00C4, 0x0139, 0x0106, 0x00C7, 0x010C, 0x00C9, 0x0118, 0x00CB, 0x011A, 0x00CD, 0x00CE, 0x010E, 0x0110, 0x0143, 0x0147, 0x00D3, 0x00D4, 0x0150, 0x00D6, 0x00D7, 0x0158, 0x016E, 0x00DA, 0x0170, 0x00DC, 0x00DD, 0x0162, 0x00DF, 0x0155, 0x00E1, 0x00E2, 0x0103, 0x00E4, 0x013A, 0x0107, 0x00E7, 0x010D, 0x00E9, 0x0119, 0x00EB, 0x011B, 0x00ED, 0x00EE, 0x010F, 0x0111, 0x0144, 0x0148, 0x00F3, 0x00F4, 0x0151, 0x00F6, 0x00F7, 0x0159, 0x016F, 0x00FA, 0x0171, 0x00FC, 0x00FD, 0x0163 },
    .{ 0x00A0, 0x0126, 0x02D8, 0x00A3, 0x00A4, 0x0000, 0x0124, 0x00A7, 0x00A8, 0x0130, 0x015E, 0x011E, 0x0134, 0x00AD, 0x0000, 0x017B, 0x00B0, 0x0127, 0x00B2, 0x00B3, 0x00B4, 0x00B5, 0x0125, 0x00B7, 0x00B8, 0x0131, 0x015F, 0x011F, 0x0135, 0x00BD, 0x0000, 0x017C, 0x00C0, 0x00C1, 0x00C2, 0x0000, 0x00C4, 0x010A, 0x0108, 0x00C7, 0x00C8, 0x00C9, 0x00CA, 0x00CB, 0x00CC, 0x00CD, 0x00CE, 0x00CF, 0x0000, 0x00D1, 0x00D2, 0x00D3, 0x00D4, 0x0120, 0x00D6, 0x00D7, 0x011C, 0x00D9, 0x00DA, 0x00DB, 0x00DC, 0x016C, 0x015C, 0x00DF, 0x00E0, 0x00E1, 0x00E2, 0x0000, 0x00E4, 0x010B, 0x0109, 0x00E7, 0x00E8, 0x00E9, 0x00EA, 0x00EB, 0x00EC, 0x00ED, 0x00EE, 0x00EF, 0x0000, 0x00F1, 0x00F2, 0x00F3, 0x00F4, 0x0121, 0x00F6, 0x00F7, 0x011D, 0x00F9, 0x00FA, 0x00FB, 0x00FC, 0x016D, 0x015D },
    .{ 0x00A0, 0x0104, 0x0138, 0x0156, 0x00A4, 0x0128, 0x013B, 0x00A7, 0x00A8, 0x0160, 0x0112, 0x0122, 0x0166, 0x00AD, 0x017D, 0x00AF, 0x00B0, 0x0105, 0x02DB, 0x0157, 0x00B4, 0x0129, 0x013C, 0x02C7, 0x00B8, 0x0161, 0x0113, 0x0123, 0x0167, 0x014A, 0x017E, 0x014B, 0x0100, 0x00C1, 0x00C2, 0x00C3, 0x00C4, 0x00C5, 0x00C6, 0x012E, 0x010C, 0x00C9, 0x0118, 0x00CB, 0x0116, 0x00CD, 0x00CE, 0x012A, 0x0110, 0x0145, 0x014C, 0x0136, 0x00D4, 0x00D5, 0x00D6, 0x00D7, 0x00D8, 0x0172, 0x00DA, 0x00DB, 0x00DC, 0x0168, 0x016A, 0x00DF, 0x0101, 0x00E1, 0x00E2, 0x00E3, 0x00E4, 0x00E5, 0x00E6, 0x012F, 0x010D, 0x00E9, 0x0119, 0x00EB, 0x0117, 0x00ED, 0x00EE, 0x012B, 0x0111, 0x0146, 0x014D, 0x0137, 0x00F4, 0x00F5, 0x00F6, 0x00F7, 0x00F8, 0x0173, 0x00FA, 0x00FB, 0x00FC, 0x0169, 0x016B },
    .{ 0x00A0, 0x0401, 0x0402, 0x0403, 0x0404, 0x0405, 0x0406, 0x0407, 0x0408, 0x0409, 0x040A, 0x040B, 0x040C, 0x00AD, 0x040E, 0x040F, 0x0410, 0x0411, 0x0412, 0x0413, 0x0414, 0x0415, 0x0416, 0x0417, 0x0418, 0x0419, 0x041A, 0x041B, 0x041C, 0x041D, 0x041E, 0x041F, 0x0420, 0x0421, 0x0422, 0x0423, 0x0424, 0x0425, 0x0426, 0x0427, 0x0428, 0x0429, 0x042A, 0x042B, 0x042C, 0x042D, 0x042E, 0x042F, 0x0430, 0x0431, 0x0432, 0x0433, 0x0434, 0x0435, 0x0436, 0x0437, 0x0438, 0x0439, 0x043A, 0x043B, 0x043C, 0x043D, 0x043E, 0x043F, 0x0440, 0x0441, 0x0442, 0x0443, 0x0444, 0x0445, 0x0446, 0x0447, 0x0448, 0x0449, 0x044A, 0x044B, 0x044C, 0x044D, 0x044E, 0x044F, 0x2116, 0x0451, 0x0452, 0x0453, 0x0454, 0x0455, 0x0456, 0x0457, 0x0458, 0x0459, 0x045A, 0x045B, 0x045C, 0x00A7, 0x045E },
    .{ 0x00A0, 0x0000, 0x0000, 0x0000, 0x00A4, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x060C, 0x00AD, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x061B, 0x0000, 0x0000, 0x0000, 0x061F, 0x0000, 0x0621, 0x0622, 0x0623, 0x0624, 0x0625, 0x0626, 0x0627, 0x0628, 0x0629, 0x062A, 0x062B, 0x062C, 0x062D, 0x062E, 0x062F, 0x0630, 0x0631, 0x0632, 0x0633, 0x0634, 0x0635, 0x0636, 0x0637, 0x0638, 0x0639, 0x063A, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0640, 0x0641, 0x0642, 0x0643, 0x0644, 0x0645, 0x0646, 0x0647, 0x0648, 0x0649, 0x064A, 0x064B, 0x064C, 0x064D, 0x064E, 0x064F, 0x0650, 0x0651, 0x0652, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000 },
    .{ 0x00A0, 0x2018, 0x2019, 0x00A3, 0x20AC, 0x20AF, 0x00A6, 0x00A7, 0x00A8, 0x00A9, 0x037A, 0x00AB, 0x00AC, 0x00AD, 0x0000, 0x2015, 0x00B0, 0x00B1, 0x00B2, 0x00B3, 0x0384, 0x0385, 0x0386, 0x00B7, 0x0388, 0x0389, 0x038A, 0x00BB, 0x038C, 0x00BD, 0x038E, 0x038F, 0x0390, 0x0391, 0x0392, 0x0393, 0x0394, 0x0395, 0x0396, 0x0397, 0x0398, 0x0399, 0x039A, 0x039B, 0x039C, 0x039D, 0x039E, 0x039F, 0x03A0, 0x03A1, 0x0000, 0x03A3, 0x03A4, 0x03A5, 0x03A6, 0x03A7, 0x03A8, 0x03A9, 0x03AA, 0x03AB, 0x03AC, 0x03AD, 0x03AE, 0x03AF, 0x03B0, 0x03B1, 0x03B2, 0x03B3, 0x03B4, 0x03B5, 0x03B6, 0x03B7, 0x03B8, 0x03B9, 0x03BA, 0x03BB, 0x03BC, 0x03BD, 0x03BE, 0x03BF, 0x03C0, 0x03C1, 0x03C2, 0x03C3, 0x03C4, 0x03C5, 0x03C6, 0x03C7, 0x03C8, 0x03C9, 0x03CA, 0x03CB, 0x03CC, 0x03CD, 0x03CE },
    .{ 0x00A0, 0x0000, 0x00A2, 0x00A3, 0x00A4, 0x00A5, 0x00A6, 0x00A7, 0x00A8, 0x00A9, 0x00D7, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x00AF, 0x00B0, 0x00B1, 0x00B2, 0x00B3, 0x00B4, 0x00B5, 0x00B6, 0x00B7, 0x00B8, 0x00B9, 0x00F7, 0x00BB, 0x00BC, 0x00BD, 0x00BE, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x2017, 0x05D0, 0x05D1, 0x05D2, 0x05D3, 0x05D4, 0x05D5, 0x05D6, 0x05D7, 0x05D8, 0x05D9, 0x05DA, 0x05DB, 0x05DC, 0x05DD, 0x05DE, 0x05DF, 0x05E0, 0x05E1, 0x05E2, 0x05E3, 0x05E4, 0x05E5, 0x05E6, 0x05E7, 0x05E8, 0x05E9, 0x05EA, 0x0000, 0x0000, 0x200E, 0x200F },
    .{ 0x00A0, 0x00A1, 0x00A2, 0x00A3, 0x00A4, 0x00A5, 0x00A6, 0x00A7, 0x00A8, 0x00A9, 0x00AA, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x00AF, 0x00B0, 0x00B1, 0x00B2, 0x00B3, 0x00B4, 0x00B5, 0x00B6, 0x00B7, 0x00B8, 0x00B9, 0x00BA, 0x00BB, 0x00BC, 0x00BD, 0x00BE, 0x00BF, 0x00C0, 0x00C1, 0x00C2, 0x00C3, 0x00C4, 0x00C5, 0x00C6, 0x00C7, 0x00C8, 0x00C9, 0x00CA, 0x00CB, 0x00CC, 0x00CD, 0x00CE, 0x00CF, 0x011E, 0x00D1, 0x00D2, 0x00D3, 0x00D4, 0x00D5, 0x00D6, 0x00D7, 0x00D8, 0x00D9, 0x00DA, 0x00DB, 0x00DC, 0x0130, 0x015E, 0x00DF, 0x00E0, 0x00E1, 0x00E2, 0x00E3, 0x00E4, 0x00E5, 0x00E6, 0x00E7, 0x00E8, 0x00E9, 0x00EA, 0x00EB, 0x00EC, 0x00ED, 0x00EE, 0x00EF, 0x011F, 0x00F1, 0x00F2, 0x00F3, 0x00F4, 0x00F5, 0x00F6, 0x00F7, 0x00F8, 0x00F9, 0x00FA, 0x00FB, 0x00FC, 0x0131, 0x015F },
};

fn appendCodepoint(
    comptime mode: OutputMode,
    codepoint: u21,
    out: []u8,
    offset: usize,
    truncated: *bool,
) !usize {
    var encoded: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &encoded) catch return error.MalformedToken;
    switch (mode) {
        .none => return offset + len,
        .strict => {
            if (len > out.len - offset) return error.NoSpaceLeft;
            @memcpy(out[offset..][0..len], encoded[0..len]);
            return offset + len;
        },
        .prefix => {
            if (!truncated.* and len <= out.len - offset) {
                @memcpy(out[offset..][0..len], encoded[0..len]);
                return offset + len;
            }
            truncated.* = true;
            return offset;
        },
    }
}

fn hexNibble(c: u8) ?u8 {
    return if (c >= '0' and c <= '9')
        c - '0'
    else if (c >= 'A' and c <= 'F')
        c - 'A' + 10
    else if (c >= 'a' and c <= 'f')
        c - 'a' + 10
    else
        null;
}

/// True iff `src[i]` starts `\X2\` or `\X4\` (not `\X0\`, which closes a body).
pub fn startsXEscape(src: []const u8, i: usize) bool {
    if (i + 3 >= src.len) return false;
    return src[i] == '\\' and src[i + 1] == 'X' and (src[i + 2] == '2' or src[i + 2] == '4') and src[i + 3] == '\\';
}

fn processXEscape(
    comptime mode: OutputMode,
    src: []const u8,
    index: *usize,
    is_ucs2: bool,
    out: []u8,
    oi: usize,
    truncated: *bool,
    poll: anytype,
) PayloadError(@TypeOf(poll))!usize {
    const hex_len: usize = if (is_ucs2) 4 else 8;
    var oi_local = oi;

    while (true) {
        const first = (try nextSignificantByte(src, index, poll)) orelse return error.MalformedToken;
        if (first == '\\') {
            if ((try nextSignificantByte(src, index, poll)) != 'X') return error.MalformedToken;
            if ((try nextSignificantByte(src, index, poll)) != '0') return error.MalformedToken;
            if ((try nextSignificantByte(src, index, poll)) != '\\') return error.MalformedToken;
            return oi_local;
        }
        var code: u32 = hexNibble(first) orelse return error.MalformedToken;
        var k: usize = 1;
        while (k < hex_len) : (k += 1) {
            const c = (try nextSignificantByte(src, index, poll)) orelse return error.MalformedToken;
            const d: u32 = hexNibble(c) orelse return error.MalformedToken;
            code = (code << 4) | d;
        }
        var codepoint: u21 = undefined;
        if (is_ucs2 and code >= 0xD800 and code <= 0xDBFF) {
            var low: u32 = 0;
            k = 0;
            while (k < 4) : (k += 1) {
                const c = (try nextSignificantByte(src, index, poll)) orelse return error.MalformedToken;
                const d: u32 = hexNibble(c) orelse return error.MalformedToken;
                low = (low << 4) | d;
            }
            if (low < 0xDC00 or low > 0xDFFF) return error.MalformedToken;
            codepoint = @intCast(((code - 0xD800) << 10) + (low - 0xDC00) + 0x10000);
        } else if (is_ucs2 and code >= 0xDC00 and code <= 0xDFFF) {
            return error.MalformedToken;
        } else {
            codepoint = std.math.cast(u21, code) orelse return error.MalformedToken;
        }
        oi_local = try appendCodepoint(mode, codepoint, out, oi_local, truncated);
    }
}

test "decode STEP string payload forms and malformed fallback" {
    const cases = [_]struct { encoded: []const u8, decoded: []const u8 }{
        .{ .encoded = "It''s", .decoded = "It's" },
        .{ .encoded = "b\\X2\\00E9\\X0\\ton", .decoded = "b\xC3\xA9ton" },
        .{ .encoded = "x\\X4\\0001F600\\X0\\y", .decoded = "x\xF0\x9F\x98\x80y" },
        .{ .encoded = "x\\X2\\D83DDE00\\X0\\y", .decoded = "x\xF0\x9F\x98\x80y" },
        .{ .encoded = "a\\X2\\00E9\\X0\\\\X4\\0001F600\\X0\\''b", .decoded = "a\xC3\xA9\xF0\x9F\x98\x80'b" },
        .{ .encoded = "\\X2\\00E9", .decoded = "\\X2\\00E9" },
        .{ .encoded = "\\X2\\ZZZZ\\X0\\", .decoded = "\\X2\\ZZZZ\\X0\\" },
        .{ .encoded = "\\X2\\0041ZZZZ\\X0\\", .decoded = "\\X2\\0041ZZZZ\\X0\\" },
        .{ .encoded = "\\X2\\D83D0041\\X0\\", .decoded = "\\X2\\D83D0041\\X0\\" },
    };

    var out: [128]u8 = undefined;
    for (cases) |case| {
        try std.testing.expect(needsDecoding(case.encoded));
        try std.testing.expectEqualStrings(case.decoded, decodeStringPayload(case.encoded, &out));
    }
    try std.testing.expect(!needsDecoding("plain text"));
    try std.testing.expect(needsDecoding("a'b"));
    try std.testing.expect(needsDecoding("a\nb"));
    try std.testing.expect(needsDecoding("a\rb"));
    try std.testing.expectEqualStrings("", decodeStringPayload("too long", out[0..4]));
}

test "ISO 10303-21 raw line breaks inside strings and escapes, plus \\N\\ and \\F\\ (#163)" {
    const cases = [_]struct { encoded: []const u8, decoded: []const u8 }{
        // Raw LF, CRLF, and CR-only inside plain strings
        .{ .encoded = "Bodenplatte", .decoded = "Bodenplatte" },
        .{ .encoded = "Boden\nplatte", .decoded = "Bodenplatte" },
        .{ .encoded = "Boden\r\nplatte", .decoded = "Bodenplatte" },
        .{ .encoded = "Boden\rplatte", .decoded = "Bodenplatte" },
        .{ .encoded = "\n\r\nBoden\r\n\nplatte\r\n", .decoded = "Bodenplatte" },
        // Doubled apostrophes split by CR/LF (ISO 10303-21 §5.2/§5.6)
        .{ .encoded = "O'\n'Brien", .decoded = "O'Brien" },
        .{ .encoded = "O'\r\n'Brien", .decoded = "O'Brien" },
        .{ .encoded = "O'\r'Brien", .decoded = "O'Brien" },
        .{ .encoded = "O'\n\r\n'Brien", .decoded = "O'Brien" },
        // Printer formatting directives \N\ and \F\ (including wrapped across line breaks)
        .{ .encoded = "Boden\\N\\platte", .decoded = "Bodenplatte" },
        .{ .encoded = "Boden\\F\\platte", .decoded = "Bodenplatte" },
        .{ .encoded = "Boden\\N\n\\platte", .decoded = "Bodenplatte" },
        .{ .encoded = "Boden\\\r\nN\\platte", .decoded = "Bodenplatte" },
        .{ .encoded = "Boden\\F\r\\platte", .decoded = "Bodenplatte" },
        // Wrapped \X2\ escapes (exact issue #163 reproducers + every split point)
        .{ .encoded = "\\X2\\8E0F\n307F\\X0\\", .decoded = "踏み" },
        .{ .encoded = "\\X2\n\\8E0F307F\\X0\\", .decoded = "踏み" },
        .{ .encoded = "\\X\n2\\8E\r\n0F30\r7F\\X\r\n0\n\\", .decoded = "踏み" },
        .{ .encoded = "\\\nX2\\\n8E0F\r\n307F\\\nX0\\", .decoded = "踏み" },
        // Wrapped \X2\ surrogate pairs & \X4\ escapes
        .{ .encoded = "\\X2\\D83D\r\nDE00\\X0\\", .decoded = "\xF0\x9F\x98\x80" },
        .{ .encoded = "\\X4\n\\0001\r\nF600\\X\n0\\", .decoded = "\xF0\x9F\x98\x80" },
        // Wrapped \X\hh, \\, \P.\ and \S\
        .{ .encoded = "\\X\n\\4\r\n1", .decoded = "A" },
        .{ .encoded = "\\X\\0A", .decoded = "\n" }, // explicit hex LF is preserved!
        .{ .encoded = "\\X\\0D", .decoded = "\r" }, // explicit hex CR is preserved!
        .{ .encoded = "a\\\n\\b", .decoded = "a\\b" },
        .{ .encoded = "\\P\nB\r\n\\\\S\n\\!", .decoded = "\u{0104}" },
        .{ .encoded = "\\S\\\n!", .decoded = "\u{00A1}" },
    };

    var out: [128]u8 = undefined;
    for (cases) |case| {
        try validateStringPayloadStrict(case.encoded);
        try std.testing.expectEqualStrings(case.decoded, try decodeStringPayloadStrict(case.encoded, &out));
        try std.testing.expectEqualStrings(case.decoded, try decodeStringPayloadBounded(case.encoded, out[0..case.decoded.len]));
    }

    // Truncated / malformed directives still fail strictly even with line breaks.
    const invalid = [_][]const u8{
        "Boden\\Nplatte",
        "Boden\\Fplatte",
        "Boden\\N\n",
        "Boden\\F\r\n",
        "\\X2\\8E0\n\\X0\\",
        "\\X2\\8E0F\n",
        "\\X2\\8E0F\\X0",
        "\\X\\4\n",
        "\\S\\\n",
        "\\P\nZ\\",
    };
    for (invalid) |bad| {
        try std.testing.expectError(error.MalformedToken, validateStringPayloadStrict(bad));
        try std.testing.expectError(error.MalformedToken, decodeStringPayloadStrict(bad, &out));
    }
}

test "decodeStringPayloadPrefixStrict preserves whole raw UTF-8 code points across prefix boundary" {
    const emoji = "\xF0\x9F\x98\x80"; // U+1F600 (4-byte UTF-8)
    const payload = "AAAA" ++ emoji ++ "Z";
    var buf: [16]u8 = undefined;

    // 1, 2, or 3 bytes into the 4-byte emoji must trim back to "AAAA" (valid UTF-8).
    inline for (.{ 5, 6, 7 }) |cap| {
        const res = try decodeStringPayloadPrefixStrict(payload, buf[0..cap]);
        try std.testing.expect(res.truncated);
        try std.testing.expect(std.unicode.utf8ValidateSlice(res.prefix));
        try std.testing.expectEqualStrings("AAAA", res.prefix);
    }

    // 4 bytes (full emoji fits, trailing 'Z' causes truncation) keeps the complete emoji.
    const exact_emoji = try decodeStringPayloadPrefixStrict(payload, buf[0..8]);
    try std.testing.expect(exact_emoji.truncated);
    try std.testing.expect(std.unicode.utf8ValidateSlice(exact_emoji.prefix));
    try std.testing.expectEqualStrings("AAAA" ++ emoji, exact_emoji.prefix);

    // Entire payload fits without truncation.
    const full = try decodeStringPayloadPrefixStrict(payload, buf[0..9]);
    try std.testing.expect(!full.truncated);
    try std.testing.expect(std.unicode.utf8ValidateSlice(full.prefix));
    try std.testing.expectEqualStrings(payload, full.prefix);

    // Buffer smaller than a leading 4-byte emoji trims to empty valid UTF-8 prefix.
    inline for (.{ 1, 2, 3 }) |cap| {
        const small = try decodeStringPayloadPrefixStrict(emoji ++ "X", buf[0..cap]);
        try std.testing.expect(small.truncated);
        try std.testing.expect(std.unicode.utf8ValidateSlice(small.prefix));
        try std.testing.expectEqualStrings("", small.prefix);
    }

    // Still rejects malformed escapes past the truncated raw UTF-8 prefix.
    try std.testing.expectError(
        error.MalformedToken,
        decodeStringPayloadPrefixStrict("AAAA" ++ emoji ++ "\\Q\\ZZ", buf[0..6]),
    );
}

// Independent oracle generated with CPython iso8859_2 through iso8859_9 codecs,
// bytes A0..FE in page order. Undefined bytes are zero. No runtime Python needed.
test "alphabet maps match independent CPython codecs" {
    const fixture = @embedFile("iso8859_expected.txt");
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    for (alphabet_pages) |page| {
        for (page) |code| {
            const expected = try std.fmt.parseInt(u21, std.mem.trimEnd(u8, lines.next().?, "\r"), 16);
            try std.testing.expectEqual(expected, code);
        }
    }
    try std.testing.expect(lines.next() == null);
}
