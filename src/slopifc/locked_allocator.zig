//! Lets several threads share an allocator that is not thread-safe itself,
//! such as a byte limit over a thread-safe allocator.

const std = @import("std");
const builtin = @import("builtin");

pub const LockedAllocator = struct {
    child: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,

    pub fn allocator(self: *LockedAllocator) std.mem.Allocator {
        // One thread needs no lock, and WASM keeps its direct calls.
        if (builtin.single_threaded) return self.child;
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    pub fn lock(self: *LockedAllocator) void {
        while (!self.mutex.tryLock()) std.Thread.yield() catch {};
    }

    pub fn unlock(self: *LockedAllocator) void {
        self.mutex.unlock();
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(context));
        self.lock();
        defer self.unlock();
        return self.child.rawAlloc(len, alignment, return_address);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(context));
        self.lock();
        defer self.unlock();
        return self.child.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(context));
        self.lock();
        defer self.unlock();
        return self.child.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(context));
        self.lock();
        defer self.unlock();
        self.child.rawFree(memory, alignment, return_address);
    }
};
