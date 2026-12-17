//! Strict allocation-failure checks with deterministic realloc fallback paths.
//!
//! std.testing.checkAllAllocationFailures counts alloc calls, but not successful
//! resize/remap calls. SafeAllocator can grow or shrink a buffer depending on
//! the current bucket fill, so reusing it across attempts changes that count.
//! Refusing resize/remap makes every realloc fallback an injectable allocation;
//! alloc/free still use the supplied backing allocator's safety checks. Normal
//! functional tests continue to exercise the allocator's resize/remap support.

const std = @import("std");

pub fn checkAllAllocationFailures(
    backing_allocator: std.mem.Allocator,
    comptime test_fn: anytype,
    extra_args: ExtraArgs(@TypeOf(test_fn)),
) !void {
    // This outer allocator never rejects an alloc call. Refusing both growth
    // and shrink avoids bucket-dependent remaps, including footer promotion.
    var no_resize = std.testing.FailingAllocator.init(backing_allocator, .{
        .resize_fail_index = 0,
    });
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), test_fn, extra_args);
}

fn ExtraArgs(comptime TestFn: type) type {
    const field_types = @typeInfo(std.meta.ArgsTuple(TestFn)).@"struct".field_types;
    return @Tuple(field_types[1..]);
}

test "allocation checks inject failures into original grow and shrink allocations" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, visited: *[4]usize) !void {
            var stage: usize = 0;
            errdefer visited[stage] += 1;
            var bytes = try allocator.dupe(u8, "abcdefgh");
            defer allocator.free(bytes);
            stage = 1;
            bytes = try allocator.realloc(bytes, 32);
            try std.testing.expectEqualStrings("abcdefgh", bytes[0..8]);
            stage = 2;
            bytes = try allocator.realloc(bytes, 4);
            try std.testing.expectEqualStrings("abcd", bytes);
            visited[3] += 1;
        }
    };
    var visited: [4]usize = .{ 0, 0, 0, 0 };
    try checkAllAllocationFailures(std.testing.allocator, Probe.run, .{&visited});
    try std.testing.expectEqualSlices(usize, &.{ 1, 1, 1, 1 }, &visited);
}

test "allocation checks still reject swallowed out of memory errors" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const bytes = allocator.alloc(u8, 8) catch return;
            defer allocator.free(bytes);
        }
    };
    try std.testing.expectError(
        error.SwallowedOutOfMemoryError,
        checkAllAllocationFailures(std.testing.allocator, Probe.run, .{}),
    );
}

test "allocation checks still reject nondeterministic allocation counts" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, first_run: *bool) !void {
            if (!first_run.*) return;
            first_run.* = false;
            const bytes = try allocator.alloc(u8, 8);
            defer allocator.free(bytes);
        }
    };
    var first_run = true;
    try std.testing.expectError(
        error.NondeterministicMemoryUsage,
        checkAllAllocationFailures(std.testing.allocator, Probe.run, .{&first_run}),
    );
}
