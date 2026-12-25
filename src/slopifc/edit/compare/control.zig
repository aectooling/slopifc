//! Polling independent of the semantic work budget.
const std = @import("std");
const wasm_sort = @import("../../wasm_sort.zig");
const pin = @import("../pin.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Phase = enum { digest, traversal, relationship_merge, walk, hashing, join_cleanup, join_deinit, finalization, paging, page_entry, record_scan, leaf_fallback, routing_edge, string_decode, preview_copy, preview_decode, serialization, page_filter, census_publish };
pub const rows_per_check = 256;
pub const bytes_per_check = 64 << 10;

pub const Probe = struct {
    context: *anyopaque,
    observe: *const fn (*anyopaque, Phase, usize, bool) void,
};

/// A host poll (the C1b WASM worker): true stops the job with `Cancelled`.
/// It runs at every check, so a host that crosses a boundary to answer it
/// throttles the crossings itself (`wasm/compare_exports.zig`).
pub const Poll = struct {
    context: *const anyopaque,
    requested: *const fn (*const anyopaque) bool,
};

pub const BytePoll = struct {
    control: Control,
    phase: Phase,
    limit: usize = bytes_per_check,

    pub inline fn before(self: *BytePoll, offset: usize, width: usize) error{ ClosedModel, Cancelled }!void {
        if (offset +| width <= self.limit) return;
        try self.control.check(self.phase, offset);
        self.limit = offset +| bytes_per_check;
    }

    pub fn restart(self: *BytePoll) !void {
        try self.control.check(self.phase, 0);
        self.limit = bytes_per_check;
    }
};

pub const Control = struct {
    closed: [2]?*const std.atomic.Value(bool) = @splat(null),
    cancellation: ?*const std.atomic.Value(u32) = null,
    poll: ?Poll = null,
    probe: ?Probe = null,

    pub fn bytePoll(self: Control, phase: Phase) BytePoll {
        return .{ .control = self, .phase = phase };
    }

    pub fn check(self: Control, phase: Phase, progress: usize) error{ ClosedModel, Cancelled }!void {
        if (self.probe) |probe| probe.observe(probe.context, phase, progress, false);
        for (self.closed) |flag| if (flag) |value| if (value.load(.seq_cst)) return error.ClosedModel;
        if (self.cancellation) |value| if (value.load(.acquire) != 0) return error.Cancelled;
        if (self.poll) |poll| if (poll.requested(poll.context)) return error.Cancelled;
        if (self.probe) |probe| probe.observe(probe.context, phase, progress, true);
    }

    pub fn rows(self: Control, phase: Phase, index: usize) !void {
        if (index % rows_per_check == 0) try self.check(phase, index);
    }

    /// Poll both owners even when the row iterator skips a run of slots.
    pub fn nextRow(self: Control, iterator: *pin.Rows) !?pin.Row {
        while (true) {
            const limit = iterator.scanned + rows_per_check;
            return iterator.nextWithin(limit) catch |err| switch (err) {
                error.ClosedModel => return err,
                error.ScanBudget => {
                    try self.check(.traversal, @intCast(iterator.scanned));
                    continue;
                },
            };
        }
    }

    pub fn update(self: Control, hash: *Sha256, phase: Phase, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            try self.check(phase, offset);
            const end = offset + @min(bytes_per_check, bytes.len - offset);
            hash.update(bytes[offset..end]);
            offset = end;
        }
        try self.check(phase, offset);
    }

    pub fn digest(self: Control, phase: Phase, bytes: []const u8) ![32]u8 {
        var hash = Sha256.init(.{});
        try self.update(&hash, phase, bytes);
        return hash.finalResult();
    }

    /// Stable order, with checks even while sorting a large single group.
    /// Sort bounded runs first, then merge runs with the same tie order.
    pub fn sort(self: Control, a: std.mem.Allocator, phase: Phase, comptime T: type, items: []T, context: anytype, comptime less: fn (@TypeOf(context), T, T) bool) !void {
        if (items.len <= 1) return self.check(phase, items.len);
        var sorted = true;
        for (items[1..], 1..) |item, i| {
            try self.rows(phase, i);
            if (less(context, item, items[i - 1])) {
                sorted = false;
                break;
            }
        }
        if (sorted) return self.check(phase, items.len);
        if (self.closed[0] == null and self.closed[1] == null and self.cancellation == null and self.poll == null and self.probe == null) {
            wasm_sort.sort(T, items, context, less);
            return;
        }
        var at: usize = 0;
        while (at < items.len) : (at += rows_per_check) {
            try self.check(phase, at);
            wasm_sort.sort(T, items[at..@min(at + rows_per_check, items.len)], context, less);
        }
        if (items.len <= rows_per_check) return self.check(phase, items.len);
        const scratch = try a.alloc(T, items.len);
        defer a.free(scratch);
        var input = items;
        var output = scratch;
        var run: usize = rows_per_check;
        while (run < items.len) : (run *= 2) {
            at = 0;
            while (at < items.len) {
                const mid = @min(at + run, items.len);
                const end = @min(mid + run, items.len);
                var left = at;
                var right = mid;
                while (at < end) : (at += 1) {
                    try self.rows(phase, at);
                    if (left == mid or (right < end and less(context, input[right], input[left]))) {
                        output[at] = input[right];
                        right += 1;
                    } else {
                        output[at] = input[left];
                        left += 1;
                    }
                }
            }
            std.mem.swap([]T, &input, &output);
        }
        if (input.ptr != items.ptr) {
            at = 0;
            while (at < items.len) : (at += rows_per_check) {
                try self.check(phase, at);
                const end = @min(at + rows_per_check, items.len);
                @memcpy(items[at..end], input[at..end]);
            }
        }
        try self.check(phase, items.len);
    }
};
