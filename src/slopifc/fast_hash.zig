//! Fast 64-bit mixing hash contexts that avoid wasm32 `__multi3` Wyhash calls
//! while spreading entropy across all 64 bits (including std.HashMap's top
//! 7-bit fingerprint).
const std = @import("std");

/// SplitMix64 finalizer: full 64-bit avalanche using native 64-bit multiplies.
pub inline fn mix64(v: u64) u64 {
    var x = v;
    x ^= x >> 30;
    x *%= 0xbf58_476d_1ce4_e5b9;
    x ^= x >> 27;
    x *%= 0x94d0_49bb_1331_11eb;
    return x ^ (x >> 31);
}

/// Fast 64-bit byte-slice hash with full 64-bit output spread.
pub inline fn hashBytes(bytes: []const u8) u64 {
    var h: u64 = @as(u64, bytes.len) *% 0x9e37_79b9_7f4a_7c15;
    var i: usize = 0;
    while (bytes.len - i >= 8) : (i += 8) {
        h ^= std.mem.readInt(u64, bytes[i..][0..8], .little);
        h = std.math.rotl(u64, h, 27) *% 0x9e37_79b9_7f4a_7c15;
    }
    if (bytes.len - i >= 4) {
        h ^= std.mem.readInt(u32, bytes[i..][0..4], .little);
        h = std.math.rotl(u64, h, 27) *% 0x9e37_79b9_7f4a_7c15;
        i += 4;
    }
    while (i < bytes.len) : (i += 1) {
        h = (h ^ bytes[i]) *% 0x100_0000_01b3;
    }
    return mix64(h);
}

pub const U32Context = struct {
    pub fn hash(_: @This(), k: u32) u64 {
        return mix64(k);
    }
    pub fn eql(_: @This(), a: u32, b: u32) bool {
        return a == b;
    }
};

pub const U64Context = struct {
    pub fn hash(_: @This(), k: u64) u64 {
        return mix64(k);
    }
    pub fn eql(_: @This(), a: u64, b: u64) bool {
        return a == b;
    }
};

pub fn BytesContext(comptime N: usize) type {
    return struct {
        pub fn hash(_: @This(), key: [N]u8) u64 {
            return hashBytes(&key);
        }
        pub fn eql(_: @This(), a: [N]u8, b: [N]u8) bool {
            return std.mem.eql(u8, &a, &b);
        }
    };
}

pub const SliceContext = struct {
    pub fn hash(_: @This(), s: []const u8) u64 {
        return hashBytes(s);
    }
    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

test "mix64 and hashBytes spread entropy into high fingerprint bits" {
    const h0 = mix64(1);
    const h1 = mix64(2);
    try std.testing.expect((h0 >> 57) != 0 or (h1 >> 57) != 0);
    try std.testing.expect(h0 != h1);
    const s0 = hashBytes("IFCWALL");
    const s1 = hashBytes("IFCSLAB");
    try std.testing.expect(s0 != s1);
    try std.testing.expect((s0 >> 57) != 0 or (s1 >> 57) != 0);
}
