//! Shared runtime-width sorting for `wasm32` targets.
//!
//! Zig's `std.mem.sort` (`sort.block`) and `std.mem.sortUnstable` (`sort.pdq`)
//! monomorphize 15-80 KB of code per `(T, Context, lessThan)` callsite under
//! `-O ReleaseFast`. On `wasm32`, cold edit, compare, validation, and export
//! paths share one runtime-width stable in-place merge sort and one
//! runtime-width heapsort (~3 KB total across all types and comparators).
//! Native builds delegate directly to `std.mem.sort` / `std.mem.sortUnstable`.
const std = @import("std");
const builtin = @import("builtin");

const Comparator = struct {
    context: *const anyopaque,
    less: *const fn (*const anyopaque, [*]const u8, [*]const u8) bool,
};

fn elemPtr(base: [*]u8, index: usize, width: usize) [*]u8 {
    return base + index * width;
}

noinline fn swapBytes(a: [*]u8, b: [*]u8, width: usize) void {
    var tmp: [64]u8 = undefined;
    var off: usize = 0;
    while (off < width) {
        const n = @min(tmp.len, width - off);
        @memcpy(tmp[0..n], a[off .. off + n]);
        @memcpy(a[off .. off + n], b[off .. off + n]);
        @memcpy(b[off .. off + n], tmp[0..n]);
        off += n;
    }
}

noinline fn reverseRange(base: [*]u8, first: usize, last: usize, width: usize) void {
    if (last <= first or last - first <= 1) return;
    var lo = first;
    var hi = last - 1;
    while (lo < hi) {
        swapBytes(elemPtr(base, lo, width), elemPtr(base, hi, width), width);
        lo += 1;
        hi -= 1;
    }
}

noinline fn rotateRange(base: [*]u8, first: usize, mid: usize, last: usize, width: usize) void {
    if (first == mid or mid == last) return;
    reverseRange(base, first, mid, width);
    reverseRange(base, mid, last, width);
    reverseRange(base, first, last, width);
}

noinline fn insertionSortBytes(base: [*]u8, first: usize, last: usize, width: usize, cmp: Comparator) void {
    if (last <= first or last - first <= 1) return;
    var tmp: [64]u8 = undefined;
    var i = first + 1;
    while (i < last) : (i += 1) {
        if (width <= tmp.len) {
            @memcpy(tmp[0..width], elemPtr(base, i, width)[0..width]);
            var j = i;
            while (j > first and cmp.less(cmp.context, &tmp, elemPtr(base, j - 1, width))) : (j -= 1) {
                @memcpy(elemPtr(base, j, width)[0..width], elemPtr(base, j - 1, width)[0..width]);
            }
            @memcpy(elemPtr(base, j, width)[0..width], tmp[0..width]);
        } else {
            var j = i;
            while (j > first and cmp.less(cmp.context, elemPtr(base, j, width), elemPtr(base, j - 1, width))) : (j -= 1) {
                swapBytes(elemPtr(base, j, width), elemPtr(base, j - 1, width), width);
            }
        }
    }
}

noinline fn lowerBoundBytes(base: [*]u8, first: usize, last: usize, target: usize, width: usize, cmp: Comparator) usize {
    var lo = first;
    var hi = last;
    const tptr = elemPtr(base, target, width);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cmp.less(cmp.context, elemPtr(base, mid, width), tptr)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

noinline fn upperBoundBytes(base: [*]u8, first: usize, last: usize, target: usize, width: usize, cmp: Comparator) usize {
    var lo = first;
    var hi = last;
    const tptr = elemPtr(base, target, width);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cmp.less(cmp.context, tptr, elemPtr(base, mid, width))) {
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }
    return lo;
}

noinline fn mergeInPlaceBytes(base: [*]u8, first: usize, mid: usize, last: usize, width: usize, cmp: Comparator) void {
    if (first >= mid or mid >= last) return;
    if (!cmp.less(cmp.context, elemPtr(base, mid, width), elemPtr(base, mid - 1, width))) return;
    if (last - first == 2) {
        swapBytes(elemPtr(base, first, width), elemPtr(base, mid, width), width);
        return;
    }
    const len1 = mid - first;
    const len2 = last - mid;
    var first_cut: usize = undefined;
    var second_cut: usize = undefined;
    if (len1 >= len2) {
        first_cut = first + len1 / 2;
        second_cut = lowerBoundBytes(base, mid, last, first_cut, width, cmp);
    } else {
        second_cut = mid + len2 / 2;
        first_cut = upperBoundBytes(base, first, mid, second_cut, width, cmp);
    }
    rotateRange(base, first_cut, mid, second_cut, width);
    const new_mid = first_cut + (second_cut - mid);
    mergeInPlaceBytes(base, first, first_cut, new_mid, width, cmp);
    mergeInPlaceBytes(base, new_mid, second_cut, last, width, cmp);
}

noinline fn sortStableBytes(base: [*]u8, first: usize, last: usize, width: usize, cmp: Comparator) void {
    if (last <= first or last - first <= 24) {
        insertionSortBytes(base, first, last, width, cmp);
        return;
    }
    const mid = first + (last - first) / 2;
    sortStableBytes(base, first, mid, width, cmp);
    sortStableBytes(base, mid, last, width, cmp);
    mergeInPlaceBytes(base, first, mid, last, width, cmp);
}

noinline fn siftDownBytes(base: [*]u8, start: usize, count: usize, width: usize, cmp: Comparator) void {
    var root = start;
    while (true) {
        const left = root * 2 + 1;
        if (left >= count) break;
        var largest = root;
        if (cmp.less(cmp.context, elemPtr(base, largest, width), elemPtr(base, left, width))) {
            largest = left;
        }
        const right = left + 1;
        if (right < count and cmp.less(cmp.context, elemPtr(base, largest, width), elemPtr(base, right, width))) {
            largest = right;
        }
        if (largest == root) break;
        swapBytes(elemPtr(base, root, width), elemPtr(base, largest, width), width);
        root = largest;
    }
}

noinline fn sortUnstableBytes(base: [*]u8, count: usize, width: usize, cmp: Comparator) void {
    if (count <= 24) {
        insertionSortBytes(base, 0, count, width, cmp);
        return;
    }
    var start = count / 2;
    while (start > 0) {
        start -= 1;
        siftDownBytes(base, start, count, width, cmp);
    }
    var end = count;
    while (end > 1) {
        end -= 1;
        swapBytes(elemPtr(base, 0, width), elemPtr(base, end, width), width);
        siftDownBytes(base, 0, end, width, cmp);
    }
}

fn comparatorFor(comptime T: type, context_ptr: anytype, comptime less: fn (@TypeOf(context_ptr.*), T, T) bool) Comparator {
    const C = @TypeOf(context_ptr.*);
    const adapter = struct {
        fn compare(opaque_context: *const anyopaque, a: [*]const u8, b: [*]const u8) bool {
            const ctx: *const C = @ptrCast(@alignCast(opaque_context));
            const left: *align(1) const T = @ptrCast(a);
            const right: *align(1) const T = @ptrCast(b);
            return less(ctx.*, left.*, right.*);
        }
    };
    return .{ .context = @ptrCast(context_ptr), .less = adapter.compare };
}

/// Stable, allocation-free sort. Uses a shared runtime-width in-place merge
/// sort on `wasm32` and `std.mem.sort` on native targets.
pub fn sort(comptime T: type, items: []T, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) void {
    if (builtin.cpu.arch == .wasm32) {
        sortShared(T, items, context, less);
        return;
    }
    std.mem.sort(T, items, context, less);
}

/// Unstable, allocation-free sort. Uses a shared runtime-width heapsort on
/// `wasm32` and `std.mem.sortUnstable` on native targets.
pub fn sortUnstable(comptime T: type, items: []T, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) void {
    if (builtin.cpu.arch == .wasm32) {
        sortUnstableShared(T, items, context, less);
        return;
    }
    std.mem.sortUnstable(T, items, context, less);
}

pub fn sortShared(comptime T: type, items: []T, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) void {
    if (items.len <= 1 or @sizeOf(T) == 0) return;
    const bytes = std.mem.sliceAsBytes(items);
    sortStableBytes(bytes.ptr, 0, items.len, @sizeOf(T), comparatorFor(T, &context, less));
}

pub fn sortUnstableShared(comptime T: type, items: []T, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) void {
    if (items.len <= 1 or @sizeOf(T) == 0) return;
    const bytes = std.mem.sliceAsBytes(items);
    sortUnstableBytes(bytes.ptr, items.len, @sizeOf(T), comparatorFor(T, &context, less));
}

test "wasm_sort stable sort preserves equal-key order across sizes and wide records" {
    const WideEntry = struct {
        key: u64,
        seq: u32,
        pad: [64]u8 = @splat(0x5a),

        fn less(desc: bool, a: @This(), b: @This()) bool {
            return if (desc) a.key > b.key else a.key < b.key;
        }
    };
    comptime std.debug.assert(@sizeOf(WideEntry) > 64);

    const sizes = [_]usize{ 0, 1, 2, 3, 15, 24, 25, 64, 513, 1500 };
    for (sizes) |n| {
        const buf = try std.testing.allocator.alloc(WideEntry, n);
        defer std.testing.allocator.free(buf);
        for ([_]bool{ false, true }) |desc| {
            for (buf, 0..) |*e, i| {
                e.* = .{ .key = (i * 37 + 11) % 29, .seq = @intCast(i) };
            }
            sortShared(WideEntry, buf, desc, WideEntry.less);
            if (n > 1) {
                for (buf[1..], buf[0 .. n - 1]) |next, prev| {
                    try std.testing.expect(!WideEntry.less(desc, next, prev));
                    if (next.key == prev.key) try std.testing.expect(next.seq > prev.seq);
                }
            }
        }
    }
}

test "wasm_sort unstable sort matches std.mem.sort across edge cases and scalar/wide types" {
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    const rand = prng.random();
    const sizes = [_]usize{ 0, 1, 2, 16, 24, 25, 100, 1024 };
    for (sizes) |n| {
        const a = try std.testing.allocator.alloc(u64, n);
        defer std.testing.allocator.free(a);
        const b = try std.testing.allocator.alloc(u64, n);
        defer std.testing.allocator.free(b);
        for (a, b) |*x, *y| {
            const v = rand.intRangeAtMost(u64, 0, 40);
            x.* = v;
            y.* = v;
        }
        sortUnstableShared(u64, a, {}, std.sort.asc(u64));
        std.mem.sort(u64, b, {}, std.sort.asc(u64));
        try std.testing.expectEqualSlices(u64, b, a);
    }

    const Big = struct {
        k: i32,
        blob: [72]u8,
        fn less(_: void, x: @This(), y: @This()) bool {
            return x.k < y.k;
        }
    };
    var bigs: [40]Big = undefined;
    for (&bigs, 0..) |*item, i| item.* = .{ .k = @intCast(40 - i), .blob = @splat(@intCast(i)) };
    sortUnstableShared(Big, &bigs, {}, Big.less);
    for (bigs, 0..) |item, i| {
        try std.testing.expectEqual(@as(i32, @intCast(i + 1)), item.k);
        try std.testing.expectEqual(@as(u8, @intCast(39 - i)), item.blob[71]);
    }
}
