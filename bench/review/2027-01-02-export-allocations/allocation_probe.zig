const std = @import("std");
const Alignment = std.mem.Alignment;
const backing = std.heap.c_allocator;
const Counter = std.atomic.Value(usize);
var calls = Counter.init(0);
var frees = Counter.init(0);
var bytes = Counter.init(0);
var live = Counter.init(0);
var peak = Counter.init(0);
var growths = Counter.init(0);
var active: bool = false;

pub const allocator: std.mem.Allocator = .{
    .ptr = &active,
    .vtable = &.{ .alloc = alloc, .free = free, .resize = resize, .remap = remap },
};

fn adjust(old: usize, new: usize) void {
    if (old >= new) {
        _ = live.fetchSub(old - new, .monotonic);
        return;
    }
    const extra = new - old;
    if (old != 0) _ = growths.fetchAdd(1, .monotonic);
    _ = bytes.fetchAdd(extra, .monotonic);
    const size = live.fetchAdd(extra, .monotonic) + extra;
    _ = peak.fetchMax(size, .monotonic);
}

fn alloc(_: *anyopaque, n: usize, a: Alignment, ra: usize) ?[*]u8 {
    const result = backing.rawAlloc(n, a, ra) orelse return null;
    _ = calls.fetchAdd(1, .monotonic);
    adjust(0, n);
    return result;
}

fn free(_: *anyopaque, buf: []u8, a: Alignment, ra: usize) void {
    adjust(buf.len, 0);
    _ = frees.fetchAdd(1, .monotonic);
    backing.rawFree(buf, a, ra);
}

fn resize(_: *anyopaque, buf: []u8, a: Alignment, n: usize, ra: usize) bool {
    if (!backing.rawResize(buf, a, n, ra)) return false;
    adjust(buf.len, n);
    return true;
}

fn remap(_: *anyopaque, buf: []u8, a: Alignment, n: usize, ra: usize) ?[*]u8 {
    const result = backing.rawRemap(buf, a, n, ra) orelse return null;
    adjust(buf.len, n);
    return result;
}

pub fn report() void {
    std.debug.print("ALLOC {d} {d} {d} {d} {d} {d}\n", .{
        calls.load(.monotonic), frees.load(.monotonic), growths.load(.monotonic),
        bytes.load(.monotonic), peak.load(.monotonic),  live.load(.monotonic),
    });
}
