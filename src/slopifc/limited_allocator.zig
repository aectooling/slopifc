//! Allocator wrapper that enforces a byte limit and records its high-water use.

const std = @import("std");

pub const LimitedAllocator = struct {
    child: std.mem.Allocator,
    limit_bytes: usize,
    active_bytes: usize = 0,
    high_water_bytes: usize = 0,
    last_failure_was_limit: bool = false,
    /// Unlike the flag above, these stay set until their owner clears them, so
    /// a refusal that the caller recovered from is still visible afterwards.
    limit_refused: bool = false,
    child_refused: bool = false,

    pub fn init(child: std.mem.Allocator, limit_bytes: usize) LimitedAllocator {
        return .{ .child = child, .limit_bytes = limit_bytes };
    }

    pub fn allocator(self: *LimitedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn reserve(self: *LimitedAllocator, additional: usize) bool {
        if (additional > self.limit_bytes -| self.active_bytes) return false;
        self.active_bytes += additional;
        self.high_water_bytes = @max(self.high_water_bytes, self.active_bytes);
        return true;
    }

    fn release(self: *LimitedAllocator, bytes: usize) void {
        std.debug.assert(bytes <= self.active_bytes);
        self.active_bytes -= bytes;
    }

    fn alloc(
        context: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(context));
        self.last_failure_was_limit = false;
        if (!self.reserve(len)) {
            self.last_failure_was_limit = true;
            self.limit_refused = true;
            return null;
        }
        return self.child.rawAlloc(len, alignment, return_address) orelse {
            self.release(len);
            self.child_refused = true;
            return null;
        };
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        const self: *LimitedAllocator = @ptrCast(@alignCast(context));
        if (new_len > memory.len and !self.reserve(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, return_address)) {
            if (new_len > memory.len) self.release(new_len - memory.len);
            return false;
        }
        if (new_len < memory.len) self.release(memory.len - new_len);
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(context));
        if (new_len > memory.len and !self.reserve(new_len - memory.len)) return null;
        const result = self.child.rawRemap(memory, alignment, new_len, return_address) orelse {
            if (new_len > memory.len) self.release(new_len - memory.len);
            return null;
        };
        if (new_len < memory.len) self.release(memory.len - new_len);
        return result;
    }

    fn free(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *LimitedAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, return_address);
        self.release(memory.len);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };
};

test "LimitedAllocator accounts resize and free" {
    // Exercise realloc's allocate/copy/free fallback independently of whether
    // the testing allocator can grow an allocation in place.
    var no_resize = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var limited = LimitedAllocator.init(no_resize.allocator(), 32);
    const allocator = limited.allocator();

    var bytes = try allocator.alloc(u8, 8);
    bytes = try allocator.realloc(bytes, 20);
    try std.testing.expectEqual(@as(usize, 20), limited.active_bytes);
    // Generic realloc briefly owns both the old and new buffers.
    try std.testing.expectEqual(@as(usize, 28), limited.high_water_bytes);
    bytes = try allocator.realloc(bytes, 4);
    try std.testing.expectEqual(@as(usize, 4), limited.active_bytes);
    allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), limited.active_bytes);
}
