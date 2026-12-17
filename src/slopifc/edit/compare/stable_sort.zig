//! Comparison and clash reports share a stable, allocation-free sort. Keep
//! one implementation of the standard block sorter per record width. Its
//! default specialization also duplicates the entire sorter per comparator.
const std = @import("std");

const Comparator = struct {
    context: *const anyopaque,
    less: *const fn (*const anyopaque, [*]const u8, [*]const u8) bool,
};

noinline fn sortWidth(comptime width: usize, bytes: []u8, cmp: Comparator) void {
    const Record = [width]u8;
    const records = std.mem.bytesAsSlice(Record, bytes);
    std.mem.sort(Record, records, cmp, struct {
        fn less(c: Comparator, a: Record, b: Record) bool {
            return c.less(c.context, &a, &b);
        }
    }.less);
}

pub fn sort(comptime T: type, items: []T, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) void {
    if (@import("builtin").cpu.arch == .wasm32) {
        return sortShared(T, items, context, less);
    }
    std.mem.sort(T, items, context, less);
}

fn sortShared(comptime T: type, items: []T, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) void {
    if (items.len <= 1 or @sizeOf(T) == 0) return;
    const C = @TypeOf(context);
    const adapter = struct {
        fn compare(opaque_context: *const anyopaque, a: [*]const u8, b: [*]const u8) bool {
            const ctx: *const C = @ptrCast(@alignCast(opaque_context));
            const left: *align(1) const T = @ptrCast(a);
            const right: *align(1) const T = @ptrCast(b);
            return less(ctx.*, left.*, right.*);
        }
    };
    sortWidth(@sizeOf(T), std.mem.sliceAsBytes(items), .{ .context = &context, .less = adapter.compare });
}

test "typed sort preserves equal-key order across runs and different comparators" {
    const Entry = struct {
        key: u64,
        sequence: u32,
        // The slice also exercises non-scalar records and their alignment.
        name: []const u8,
        fn before(descending: bool, a: @This(), b: @This()) bool {
            return if (descending) a.key > b.key else a.key < b.key;
        }
    };
    var entries: [1100]Entry = undefined;
    for ([_]bool{ false, true }) |descending| {
        for (&entries, 0..) |*entry, i| entry.* = .{ .key = (i * 47) % 53, .sequence = @intCast(i), .name = "stable" };
        sortShared(Entry, &entries, descending, Entry.before);
        for (entries[1..], entries[0 .. entries.len - 1]) |next, prev| {
            try std.testing.expect(!Entry.before(descending, next, prev));
            if (next.key == prev.key) try std.testing.expect(next.sequence > prev.sequence);
            try std.testing.expectEqualStrings("stable", next.name);
        }
    }
}
