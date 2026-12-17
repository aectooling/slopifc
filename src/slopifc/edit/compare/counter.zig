const std = @import("std");
const builtin = @import("builtin");
pub const Counter = struct {
    child: std.mem.Allocator,
    limit: u64 = 0,
    live: u64 = 0,
    peak: u64 = 0,
    refused: bool = false,
    lock: if (builtin.single_threaded) void else std.atomic.Mutex = if (builtin.single_threaded) {} else .unlocked,

    pub fn interface(self: *Counter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn enter(self: *Counter) void {
        if (!builtin.single_threaded) while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }
    fn leave(self: *Counter) void {
        if (!builtin.single_threaded) self.lock.unlock();
    }
    fn reserve(self: *Counter, add: u64) bool {
        self.enter();
        defer self.leave();
        if (self.limit != 0 and add > self.limit -| self.live) {
            self.refused = true;
            return false;
        }
        self.live += add;
        self.peak = @max(self.peak, self.live);
        return true;
    }
    pub fn unreserve(self: *Counter, sub: u64) void {
        self.enter();
        defer self.leave();
        self.live -= sub;
    }
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        if (!self.reserve(n)) return null;
        return self.child.rawAlloc(n, alignment, ra) orelse {
            self.unreserve(n);
            return null;
        };
    }
    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        if (n > bytes.len and !self.reserve(n - bytes.len)) return false;
        if (!self.child.rawResize(bytes, alignment, n, ra)) {
            if (n > bytes.len) self.unreserve(n - bytes.len);
            return false;
        }
        if (n < bytes.len) self.unreserve(bytes.len - n);
        return true;
    }
    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        if (n > bytes.len and !self.reserve(n - bytes.len)) return null;
        const p = self.child.rawRemap(bytes, alignment, n, ra) orelse {
            if (n > bytes.len) self.unreserve(n - bytes.len);
            return null;
        };
        if (n < bytes.len) self.unreserve(bytes.len - n);
        return p;
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.child.rawFree(bytes, alignment, ra);
        self.unreserve(bytes.len);
    }
};
