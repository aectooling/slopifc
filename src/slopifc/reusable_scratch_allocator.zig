//! Reusable chunked bump allocation for short-lived per-product work.

const std = @import("std");

pub const ReusableScratchAllocator = struct {
    const Chunk = struct {
        bytes: []u8 = &.{},
        end_index: usize = 0,
    };

    child: std.mem.Allocator,
    limit_bytes: usize,
    chunk_bytes: usize,
    chunks: std.ArrayListUnmanaged(Chunk) = .empty,
    current_chunk: usize = 0,
    retained_bytes: usize = 0,
    high_water_bytes: usize = 0,
    last_failure_was_limit: bool = false,
    /// Unlike the flag above, these stay set until their owner clears them.
    limit_refused: bool = false,
    child_refused: bool = false,

    pub fn init(
        child: std.mem.Allocator,
        limit_bytes: usize,
        chunk_bytes: usize,
    ) ReusableScratchAllocator {
        return .{
            .child = child,
            .limit_bytes = limit_bytes,
            .chunk_bytes = @max(chunk_bytes, 1),
        };
    }

    pub fn deinit(self: *ReusableScratchAllocator) void {
        for (self.chunks.items) |chunk| self.child.free(chunk.bytes);
        self.chunks.deinit(self.child);
        self.* = undefined;
    }

    pub fn allocator(self: *ReusableScratchAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Invalidates all outstanding allocations while retaining the chunks.
    pub fn reset(self: *ReusableScratchAllocator) void {
        self.current_chunk = 0;
        for (self.chunks.items) |*chunk| chunk.end_index = 0;
    }

    /// Invalidates all outstanding allocations and returns the chunks as well.
    pub fn release(self: *ReusableScratchAllocator) void {
        for (self.chunks.items) |chunk| self.child.free(chunk.bytes);
        self.chunks.clearAndFree(self.child);
        self.current_chunk = 0;
        self.retained_bytes = 0;
    }

    /// Invalidates all outstanding allocations and holds exactly one chunk, as
    /// large as the new limit. What fits then no longer depends on what the
    /// arena was used for before. Without memory for the chunk the arena stays
    /// usable.
    pub fn whole(self: *ReusableScratchAllocator, limit_bytes: usize) void {
        self.limit_bytes = limit_bytes;
        if (self.chunks.items.len == 1 and self.retained_bytes == limit_bytes) return self.reset();
        self.release();
        self.chunks.ensureTotalCapacityPrecise(self.child, 1) catch return;
        const bytes = self.child.alloc(u8, limit_bytes) catch return;
        self.chunks.appendAssumeCapacity(.{ .bytes = bytes });
        self.retained_bytes = bytes.len;
        self.high_water_bytes = @max(self.high_water_bytes, bytes.len);
    }

    fn allocFromChunk(
        chunk: *Chunk,
        len: usize,
        alignment: std.mem.Alignment,
    ) ?[*]u8 {
        const alignment_bytes = alignment.toByteUnits();
        const adjustment = std.mem.alignPointerOffset(
            chunk.bytes.ptr + chunk.end_index,
            alignment_bytes,
        ) orelse return null;
        const aligned_index = std.math.add(usize, chunk.end_index, adjustment) catch return null;
        const new_end = std.math.add(usize, aligned_index, len) catch return null;
        if (new_end > chunk.bytes.len) return null;
        chunk.end_index = new_end;
        return chunk.bytes.ptr + aligned_index;
    }

    fn reclaimInactive(self: *ReusableScratchAllocator, required: usize) void {
        var index = self.chunks.items.len;
        while (required > self.limit_bytes -| self.retained_bytes and index > 0) {
            index -= 1;
            if (self.chunks.items[index].end_index != 0) continue;
            const chunk = self.chunks.orderedRemove(index);
            self.retained_bytes -= chunk.bytes.len;
            self.child.free(chunk.bytes);
        }
    }

    fn addChunk(
        self: *ReusableScratchAllocator,
        len: usize,
        alignment: std.mem.Alignment,
    ) ?*Chunk {
        const alignment_slack = alignment.toByteUnits() - 1;
        const required = std.math.add(usize, len, alignment_slack) catch return null;
        if (required > self.limit_bytes) {
            self.last_failure_was_limit = true;
            self.limit_refused = true;
            return null;
        }
        self.reclaimInactive(required);
        const remaining = self.limit_bytes -| self.retained_bytes;
        if (required > remaining) {
            self.last_failure_was_limit = true;
            self.limit_refused = true;
            return null;
        }
        // Large allocations get a dedicated right-sized chunk. This prevents a
        // run of allocations just over half a standard chunk from wasting most
        // of the retained-byte budget on unusable tails.
        const preferred_capacity = if (required > self.chunk_bytes / 2)
            required
        else
            self.chunk_bytes;
        const capacity = @min(preferred_capacity, remaining);
        self.chunks.ensureUnusedCapacity(self.child, 1) catch {
            self.child_refused = true;
            return null;
        };
        const bytes = self.child.alloc(u8, capacity) catch {
            self.child_refused = true;
            return null;
        };

        self.retained_bytes += bytes.len;
        self.high_water_bytes = @max(self.high_water_bytes, self.retained_bytes);
        self.chunks.appendAssumeCapacity(.{ .bytes = bytes });
        return &self.chunks.items[self.chunks.items.len - 1];
    }

    fn alloc(
        context: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        _ = return_address;
        const self: *ReusableScratchAllocator = @ptrCast(@alignCast(context));
        self.last_failure_was_limit = false;

        var index = self.current_chunk;
        while (index < self.chunks.items.len) : (index += 1) {
            const chunk = &self.chunks.items[index];
            if (allocFromChunk(chunk, len, alignment)) |ptr| {
                self.current_chunk = index;
                return ptr;
            }
        }

        const chunk = self.addChunk(len, alignment) orelse return null;
        self.current_chunk = self.chunks.items.len - 1;
        return allocFromChunk(chunk, len, alignment);
    }

    fn owningChunk(self: *ReusableScratchAllocator, memory: []u8) ?*Chunk {
        const address = @intFromPtr(memory.ptr);
        for (self.chunks.items) |*chunk| {
            const start = @intFromPtr(chunk.bytes.ptr);
            const offset = address -| start;
            if (address >= start and offset <= chunk.bytes.len and
                memory.len <= chunk.bytes.len - offset)
                return chunk;
        }
        return null;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        _ = alignment;
        _ = return_address;
        const self: *ReusableScratchAllocator = @ptrCast(@alignCast(context));
        const chunk = self.owningChunk(memory) orelse return false;
        if (chunk.end_index == 0) return false;

        const start = @intFromPtr(memory.ptr) - @intFromPtr(chunk.bytes.ptr);
        const old_end = std.math.add(usize, start, memory.len) catch return false;
        if (new_len <= memory.len) {
            if (old_end == chunk.end_index) chunk.end_index -= memory.len - new_len;
            return true;
        }
        if (old_end != chunk.end_index) return false;
        const new_end = std.math.add(usize, start, new_len) catch return false;
        if (new_end > chunk.bytes.len) return false;
        chunk.end_index = new_end;
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        return if (resize(context, memory, alignment, new_len, return_address))
            memory.ptr
        else
            null;
    }

    fn free(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        _ = context;
        _ = memory;
        _ = alignment;
        _ = return_address;
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };
};

test "reusable scratch allocator resets without releasing chunks" {
    var scratch = ReusableScratchAllocator.init(std.testing.allocator, 128, 32);
    defer scratch.deinit();
    const allocator = scratch.allocator();

    const first = try allocator.alloc(u8, 24);
    const second = try allocator.alloc(u8, 24);
    try std.testing.expect(first.ptr != second.ptr);
    try std.testing.expectEqual(@as(usize, 48), scratch.high_water_bytes);

    scratch.reset();
    const reused = try allocator.alloc(u8, 24);
    try std.testing.expectEqual(first.ptr, reused.ptr);
    try std.testing.expectEqual(@as(usize, 48), scratch.high_water_bytes);
}
