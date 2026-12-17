//! Local-only exhaustive f32 compatibility census (not part of zig build test).
//! zig build-exe src/slopifc/value_real_sweep.zig -lc -O ReleaseFast -femit-bin=.build/value-real-sweep.exe
//! .build/value-real-sweep.exe [threads=8] [exclusive-end=4294967296]
const std = @import("std");
const real = @import("edit/real.zig");
const tokens = @import("parser/step_tokenizer.zig");
const Result = struct {
    start: u64,
    end: u64,
    finite: u64 = 0,
    extra_digits: u64 = 0,
    encoder_failures: u64 = 0,
    syntax_failures: u64 = 0,
    direct_failures: u64 = 0,
    narrow_failures: u64 = 0,
    shorter_than_ryu: u64 = 0,
};
fn significant(text: []const u8) usize {
    const end = std.mem.indexOfAny(u8, text, "eE") orelse text.len;
    var count: usize = 0;
    var trailing: usize = 0;
    var started = false;
    for (text[0..end]) |c| {
        if (c < '0' or c > '9') continue;
        if (!started and c == '0') continue;
        started = true;
        count += 1;
        trailing = if (c == '0') trailing + 1 else 0;
    }
    return if (!started) 1 else count - trailing;
}
fn sweep(result: *Result) void {
    var b = result.start;
    while (b < result.end) : (b += 1) {
        const bits: u32 = @intCast(b);
        if (bits & 0x7f800000 == 0x7f800000) continue;
        result.finite += 1;
        const value: f32 = @bitCast(bits);
        var buffer: [400]u8 = undefined;
        const text = real.encode(f32, value, &buffer) catch {
            result.encoder_failures += 1;
            continue;
        };
        var tokenizer = tokens.Tokenizer.initStrict(text);
        const token = tokenizer.next() catch {
            result.syntax_failures += 1;
            continue;
        };
        if (token != .real or (tokenizer.next() catch {
            result.syntax_failures += 1;
            continue;
        }) != .eof) {
            result.syntax_failures += 1;
            continue;
        }
        const direct = std.fmt.parseFloat(f32, token.real) catch {
            result.direct_failures += 1;
            continue;
        };
        if (@as(u32, @bitCast(direct)) != bits) result.direct_failures += 1;
        if (tokens.parseFiniteF64(token.real)) |wide| {
            const narrowed: f32 = @floatCast(wide);
            if (@as(u32, @bitCast(narrowed)) != bits) result.narrow_failures += 1;
        } else result.narrow_failures += 1;
        var raw_buffer: [64]u8 = undefined;
        const shortest = std.fmt.float.render(&raw_buffer, value, .{}) catch unreachable;
        const n = significant(text);
        const baseline = significant(shortest);
        if (n > baseline) {
            result.extra_digits += 1;
            std.debug.print("extra_digits bits=0x{X:0>8} original={s} compatible={s}\n", .{ bits, shortest, text });
        }
        if (n < baseline) result.shorter_than_ryu += 1;
    }
    std.debug.print("finished [{d},{d}) finite={d}\n", .{ result.start, result.end, result.finite });
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const worker_count = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 8;
    const end = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else @as(u64, 1) << 32;
    if (worker_count == 0 or worker_count > 64 or end > @as(u64, 1) << 32) return error.InvalidArguments;
    const results = try init.arena.allocator().alloc(Result, worker_count);
    const threads = try init.arena.allocator().alloc(std.Thread, worker_count);
    const started = std.Io.Clock.awake.now(init.io).nanoseconds;
    var spawned: usize = 0;
    errdefer for (threads[0..spawned]) |thread| thread.join();
    for (results, threads, 0..) |*result, *thread, i| {
        result.* = .{ .start = end * i / worker_count, .end = end * (i + 1) / worker_count };
        thread.* = try std.Thread.spawn(.{}, sweep, .{result});
        spawned += 1;
    }
    for (threads) |thread| thread.join();
    spawned = 0;
    const elapsed = std.Io.Clock.awake.now(init.io).nanoseconds - started;
    var total: Result = .{ .start = 0, .end = end };
    for (results) |result| {
        inline for (.{ "finite", "extra_digits", "encoder_failures", "syntax_failures", "direct_failures", "narrow_failures", "shorter_than_ryu" }) |field| @field(total, field) += @field(result, field);
    }
    const failures = total.encoder_failures + total.syntax_failures + total.direct_failures + total.narrow_failures + total.shorter_than_ryu;
    std.debug.print("SWEEP threads={d} patterns={d} finite={d} extra_digits={d} encoder_failures={d} syntax_failures={d} direct_failures={d} narrow_failures={d} shorter_than_ryu={d} failures={d} seconds={d:.6}\n", .{ worker_count, end, total.finite, total.extra_digits, total.encoder_failures, total.syntax_failures, total.direct_failures, total.narrow_failures, total.shorter_than_ryu, failures, @as(f64, @floatFromInt(elapsed)) / std.time.ns_per_s });
    if (end == @as(u64, 1) << 32 and total.finite != 4_278_190_080) return error.IncompleteSweep;
    if (failures != 0) return error.SweepFailed;
}
