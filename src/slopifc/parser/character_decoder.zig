//! Character decoding for STEP files (ASCII, ISO 8859-1, or UTF-8 with BOM).

const std = @import("std");
const builtin = @import("builtin");
const Error = @import("error.zig").Error;

/// UTF-8 BOM. If we see this at offset 0, the rest is plain UTF-8.
pub const utf8_bom = "\xEF\xBB\xBF";

/// Result of decoding. The buffer is owned by the caller.
pub const Decoded = struct {
    bytes: []u8,
    encoding: Encoding,

    pub fn deinit(self: Decoded, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};

pub const Encoding = enum {
    ascii,
    utf8,
    iso_8859_1,
};

// SIMD high-bit scan; Debug uses scalar.
const _HiVec8 = @Vector(8, u8);
const _HiMask8: _HiVec8 = @splat(0x80);

/// Classify encoding via O(n) scan. BOM → UTF-8; any high bit → ISO 8859-1; else ASCII.
pub fn classify(raw: []const u8) Encoding {
    if (raw.len >= 3 and std.mem.eql(u8, raw[0..3], utf8_bom)) return .utf8;

    const len = raw.len;
    var i: usize = 0;
    if (builtin.mode != .debug) {
        while (i + 8 <= len) {
            const chunk: _HiVec8 = @as(*const [8]u8, @ptrCast(raw.ptr + i)).*;
            if (@reduce(.Or, chunk & _HiMask8) != 0) return .iso_8859_1;
            i += 8;
        }
    }
    while (i < len) {
        if (raw[i] >= 0x80) return .iso_8859_1;
        i += 1;
    }
    return .ascii;
}

/// Detect encoding and return owned copy (BOM stripped for UTF-8).
pub fn detect(allocator: std.mem.Allocator, raw: []const u8) Error!Decoded {
    const enc = classify(raw);
    return switch (enc) {
        .utf8 => .{ .bytes = try allocator.dupe(u8, raw[3..]), .encoding = .utf8 },
        .ascii => .{ .bytes = try allocator.dupe(u8, raw), .encoding = .ascii },
        .iso_8859_1 => .{ .bytes = try allocator.dupe(u8, raw), .encoding = .iso_8859_1 },
    };
}

/// Strict profile: ASCII source bytes, or a UTF-8 BOM followed by valid UTF-8.
/// A lone high-bit byte never selects an implicit legacy encoding.
pub fn validateStrict(raw: []const u8) Error!void {
    if (raw.len >= utf8_bom.len and std.mem.eql(u8, raw[0..utf8_bom.len], utf8_bom)) {
        if (!std.unicode.utf8ValidateSlice(raw[utf8_bom.len..])) return Error.InvalidEncoding;
        return;
    }
    for (raw) |byte| if (byte >= 0x80) return Error.InvalidEncoding;
}
