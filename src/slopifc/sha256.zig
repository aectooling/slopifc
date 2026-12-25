//! Drop-in SHA-256 with runtime x86_64 CPUID dispatch to SHA-NI + SSSE3 + SSE4.1.
//!
//! Baseline x86_64 release builds (such as `-Dtarget=x86_64-windows-gnu` without
//! `-Dcpu=...`) omit compile-time SHA-NI features, causing `std.crypto.hash.sha2.Sha256`
//! to fall back to scalar compression. This module detects SHA-NI + SSSE3 + SSE4.1
//! once via CPUID and uses inline SHA-NI instructions when available, falling back
//! safely to `std.crypto.hash.sha2.Sha256` on older x86_64 CPUs and all non-x86_64
//! targets (including `wasm32-freestanding` and `aarch64`).
const std = @import("std");
const builtin = @import("builtin");

pub const StdSha256 = std.crypto.hash.sha2.Sha256;
pub const digest_length = StdSha256.digest_length;
pub const block_length = StdSha256.block_length;
pub const Options = StdSha256.Options;

var sha_ni_state: std.atomic.Value(u8) = .init(0); // 0 = unprobed, 1 = unsupported, 2 = supported

/// Returns true when the current CPU supports runtime SHA-NI acceleration.
pub fn hasHardwareAcceleration() bool {
    if (comptime builtin.cpu.arch != .x86_64) return false;
    const cached = sha_ni_state.load(.acquire);
    if (cached != 0) return cached == 2;
    const supported = detectShaNi();
    sha_ni_state.store(if (supported) 2 else 1, .release);
    return supported;
}

fn cpuid(leaf: u32, subleaf: u32) struct { eax: u32, ebx: u32, ecx: u32, edx: u32 } {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (subleaf),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

fn detectShaNi() bool {
    if (comptime builtin.cpu.arch != .x86_64) return false;
    if (cpuid(0, 0).eax < 7) return false;
    const leaf1 = cpuid(1, 0);
    const has_ssse3 = (leaf1.ecx & (1 << 9)) != 0;
    const has_sse41 = (leaf1.ecx & (1 << 19)) != 0;
    if (!has_ssse3 or !has_sse41) return false;
    const leaf7 = cpuid(7, 0);
    return (leaf7.ebx & (1 << 29)) != 0;
}

pub const Sha256 = if (builtin.cpu.arch == .x86_64) struct {
    pub const digest_length = StdSha256.digest_length;
    pub const block_length = StdSha256.block_length;
    pub const Options = StdSha256.Options;

    impl: union(enum) {
        ni: ShaNi,
        fallback: StdSha256,
    },

    pub fn init(options: StdSha256.Options) Sha256 {
        if (hasHardwareAcceleration()) {
            return .{ .impl = .{ .ni = ShaNi.init() } };
        }
        return .{ .impl = .{ .fallback = StdSha256.init(options) } };
    }

    pub fn update(self: *Sha256, b: []const u8) void {
        switch (self.impl) {
            .ni => |*ni| ni.update(b),
            .fallback => |*fb| fb.update(b),
        }
    }

    pub fn final(self: *Sha256, out: *align(1) [StdSha256.digest_length]u8) void {
        switch (self.impl) {
            .ni => |*ni| ni.final(out),
            .fallback => |*fb| {
                var aligned: [StdSha256.digest_length]u8 = undefined;
                fb.final(&aligned);
                out.* = aligned;
            },
        }
    }

    pub fn finalResult(self: *Sha256) [StdSha256.digest_length]u8 {
        var out: [StdSha256.digest_length]u8 = undefined;
        self.final(&out);
        return out;
    }

    pub fn hash(b: []const u8, out: *align(1) [StdSha256.digest_length]u8, options: StdSha256.Options) void {
        var d = Sha256.init(options);
        d.update(b);
        d.final(out);
    }
} else struct {
    pub const digest_length = StdSha256.digest_length;
    pub const block_length = StdSha256.block_length;
    pub const Options = StdSha256.Options;

    inner: StdSha256,

    pub fn init(options: StdSha256.Options) @This() {
        return .{ .inner = StdSha256.init(options) };
    }

    pub fn update(self: *@This(), b: []const u8) void {
        self.inner.update(b);
    }

    pub fn final(self: *@This(), out: *align(1) [StdSha256.digest_length]u8) void {
        var aligned: [StdSha256.digest_length]u8 = undefined;
        self.inner.final(&aligned);
        out.* = aligned;
    }

    pub fn finalResult(self: *@This()) [StdSha256.digest_length]u8 {
        return self.inner.finalResult();
    }

    pub fn hash(b: []const u8, out: *align(1) [StdSha256.digest_length]u8, options: StdSha256.Options) void {
        var d = @This().init(options);
        d.update(b);
        d.final(out);
    }
};

pub fn init(options: Options) Sha256 {
    return Sha256.init(options);
}

pub fn hash(b: []const u8, out: *align(1) [digest_length]u8, options: Options) void {
    Sha256.hash(b, out, options);
}

const ShaNi = struct {
    s: [8]u32 align(16),
    buf: [64]u8 = undefined,
    buf_len: u8 = 0,
    total_len: u64 = 0,

    fn init() ShaNi {
        return .{ .s = .{
            0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
            0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
        } };
    }

    fn update(d: *ShaNi, b: []const u8) void {
        var off: usize = 0;
        if (d.buf_len != 0 and d.buf_len + b.len >= 64) {
            off = 64 - d.buf_len;
            @memcpy(d.buf[d.buf_len..][0..off], b[0..off]);
            d.compressBlocks(&d.buf);
            d.buf_len = 0;
        }
        const full = (b.len - off) & ~@as(usize, 63);
        if (full != 0) {
            d.compressBlocks(b[off..][0..full]);
            off += full;
        }
        const rest = b[off..];
        @memcpy(d.buf[d.buf_len..][0..rest.len], rest);
        d.buf_len += @intCast(rest.len);
        d.total_len +%= b.len;
    }

    fn final(d: *ShaNi, out: *align(1) [32]u8) void {
        @memset(d.buf[d.buf_len..], 0);
        d.buf[d.buf_len] = 0x80;
        d.buf_len += 1;
        if (64 - d.buf_len < 8) {
            d.compressBlocks(&d.buf);
            @memset(&d.buf, 0);
        }
        std.mem.writeInt(u64, d.buf[56..64], d.total_len << 3, .big);
        d.compressBlocks(&d.buf);
        for (d.s, 0..) |word, j| {
            std.mem.writeInt(u32, out[4 * j ..][0..4], word, .big);
        }
    }

    // Keep SHA-NI instructions isolated inside a noinline function so the
    // fallback path can never execute or hoist SHA-NI/SSSE3 opcodes.
    noinline fn compressBlocks(d: *ShaNi, data: []const u8) void {
        if (comptime builtin.cpu.arch != .x86_64) unreachable;
        const Wk = [64]u32{
            0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
            0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
            0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
            0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
            0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
            0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
            0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
            0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
        };
        const V4u32 = @Vector(4, u32);
        var x: V4u32 = .{ d.s[5], d.s[4], d.s[1], d.s[0] };
        var y: V4u32 = .{ d.s[7], d.s[6], d.s[3], d.s[2] };

        var off: usize = 0;
        while (off + 64 <= data.len) : (off += 64) {
            const b = data[off..][0..64];
            var s: [64]u32 align(16) = undefined;
            for (@as(*align(1) const [16]u32, @ptrCast(b)), 0..) |*elem, i| {
                s[i] = std.mem.readInt(u32, std.mem.asBytes(elem), .big);
            }
            const saved_x = x;
            const saved_y = y;
            const s_v = @as(*[16]V4u32, @ptrCast(&s));
            comptime var k: u8 = 0;
            inline while (k < 16) : (k += 1) {
                if (k < 12) {
                    var tmp = s_v[k];
                    // Uses only SSE2 (movdqa, paddd), SSSE3 (palignr), and SHA-NI
                    // (sha256msg1, sha256msg2) — never AVX vpalignr.
                    s_v[k + 4] = asm (
                        \\ sha256msg1 %[w4_7], %[tmp]
                        \\ movdqa %[w12_15], %[result]
                        \\ palignr $0x4, %[w8_11], %[result]
                        \\ paddd %[tmp], %[result]
                        \\ sha256msg2 %[w12_15], %[result]
                        : [tmp] "=&x" (tmp),
                          [result] "=&x" (-> V4u32),
                        : [_] "0" (tmp),
                          [w4_7] "x" (s_v[k + 1]),
                          [w8_11] "x" (s_v[k + 2]),
                          [w12_15] "x" (s_v[k + 3]),
                    );
                }
                const w: V4u32 = s_v[k] +% @as(V4u32, Wk[4 * k ..][0..4].*);
                y = asm ("sha256rnds2 %[x], %[y]"
                    : [y] "=x" (-> V4u32),
                    : [_] "0" (y),
                      [x] "x" (x),
                      [_] "{xmm0}" (w),
                );
                x = asm ("sha256rnds2 %[y], %[x]"
                    : [x] "=x" (-> V4u32),
                    : [_] "0" (x),
                      [y] "x" (y),
                      [_] "{xmm0}" (@as(V4u32, @bitCast(@as(u128, @bitCast(w)) >> 64))),
                );
            }
            x +%= saved_x;
            y +%= saved_y;
        }
        d.s[0] = x[3];
        d.s[1] = x[2];
        d.s[4] = x[1];
        d.s[5] = x[0];
        d.s[2] = y[3];
        d.s[3] = y[2];
        d.s[6] = y[1];
        d.s[7] = y[0];
    }
};

test "sha256 matches std across empty, block boundaries, unaligned, streaming and large buffers" {
    const allocator = std.testing.allocator;
    const lengths = [_]usize{ 0, 1, 2, 3, 7, 31, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129, 255, 256, 1024, 65537 };
    var storage: [65550]u8 = undefined;
    var x: u64 = 0x9e3779b97f4a7c15;
    for (&storage) |*byte| {
        x = x *% 0x5851f42d4c957f2d +% 1;
        byte.* = @truncate(x >> 33);
    }

    for (lengths) |len| {
        // Test both aligned (offset 0) and unaligned (offset 1..7) slices.
        for ([_]usize{ 0, 1, 3, 7 }) |offset| {
            const slice = storage[offset .. offset + len];
            var expected: [32]u8 = undefined;
            StdSha256.hash(slice, &expected, .{});

            // One-shot into unaligned destination.
            var unaligned_out: [35]u8 = undefined;
            hash(slice, unaligned_out[3..][0..32], .{});
            try std.testing.expectEqualSlices(u8, &expected, unaligned_out[3..][0..32]);

            // Streaming with odd chunk sizes.
            var stream = init(.{});
            var pos: usize = 0;
            var step: usize = 1;
            while (pos < slice.len) {
                const end = @min(slice.len, pos + step);
                stream.update(slice[pos..end]);
                pos = end;
                step = (step * 7) % 131 + 1;
            }
            const streamed = stream.finalResult();
            try std.testing.expectEqualSlices(u8, &expected, &streamed);
        }
    }

    // Large buffer (2 MiB) spanning many blocks.
    const large = try allocator.alloc(u8, 2 * 1024 * 1024 + 13);
    defer allocator.free(large);
    for (large, 0..) |*byte, i| byte.* = @truncate(i *% 131 +% (i >> 8));
    var expected_large: [32]u8 = undefined;
    StdSha256.hash(large, &expected_large, .{});
    var actual_large: [32]u8 = undefined;
    hash(large, &actual_large, .{});
    try std.testing.expectEqualSlices(u8, &expected_large, &actual_large);

    // Explicit fallback equivalence when SHA-NI is available on x86_64.
    if (comptime builtin.cpu.arch == .x86_64) {
        var fb = Sha256{ .impl = .{ .fallback = StdSha256.init(.{}) } };
        fb.update(large[0..1000]);
        fb.update(large[1000..]);
        try std.testing.expectEqualSlices(u8, &expected_large, &fb.finalResult());
    }
}
