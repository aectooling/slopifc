//! Non-moving record storage. Body pages are separate from metadata allocations.
const std = @import("std");
const wasm = @import("builtin").target.cpu.arch == .wasm32;
pub const page_bytes = 65536;
pub const bulk_chunk_bytes = 1024 * 1024;
pub const Handle = struct { chunk: u32, offset: u32 };
/// `pins` counts revision pins whose snapshot borrows this chunk's bodies.
/// A pinned chunk may be marked free but is never reused or released.
pub const Chunk = struct {
    bytes: []u8,
    used: usize = 0,
    free: bool = false,
    dedicated: bool = false,
    planning: bool = false,
    retiring: bool = false,
    index_owned: bool = false,
    index_pool: bool = false,
    pins: u32 = 0,

    /// Free for a new writer: not retiring, planned or held by a revision pin.
    pub fn reusable(self: Chunk) bool {
        return self.free and !self.retiring and self.pins == 0;
    }
};

pub const Arena = struct {
    allocator: std.mem.Allocator,
    chunks: std.ArrayList(Chunk) = .empty,
    active: std.ArrayList(u32) = .empty,
    /// One page by default; workload-specific bulk reservation comes later.
    chunk_bytes: usize = page_bytes,
    /// The chunk that small constructed batches fill one after another.
    /// Ordinary bodies never enter it, so clear can still drop whole chunks.
    small_bulk: ?u32 = null,

    /// Exact page runs, deliberately excluded from the body rewind/history list.
    /// Released index runs stay in a separate exact-size pool. Bodies cannot
    /// consume them between release and re-prepare.
    pub fn indexRun(self: *Arena, size: usize) !u32 {
        const capacity = std.mem.alignForward(usize, @max(size, 1), page_bytes);
        var best: ?u32 = null;
        var vacant: ?u32 = null;
        for (self.chunks.items, 0..) |chunk, i| {
            if (chunk.bytes.len == 0 and chunk.pins == 0) vacant = @intCast(i);
            if (chunk.reusable() and chunk.bytes.len == capacity and (best == null or chunk.bytes.len < self.chunks.items[best.?].bytes.len)) best = @intCast(i);
        }
        const index = best orelse acquire: {
            if (vacant == null) try self.chunks.ensureUnusedCapacity(self.allocator, 1);
            const bytes = if (wasm) (@import("memory.zig").growHigh(capacity) orelse return error.OutOfMemory)[0..capacity] else try self.allocator.alloc(u8, capacity);
            if (vacant) |slot| {
                self.chunks.items[slot] = .{ .bytes = bytes };
                break :acquire slot;
            }
            self.chunks.appendAssumeCapacity(.{ .bytes = bytes });
            break :acquire @as(u32, @intCast(self.chunks.items.len - 1));
        };
        const chunk = &self.chunks.items[index];
        chunk.free = false;
        chunk.index_owned = true;
        chunk.index_pool = true;
        chunk.used = size;
        return index;
    }
    pub fn releaseIndexRun(self: *Arena, index: u32) void {
        const chunk = &self.chunks.items[index];
        std.debug.assert(chunk.index_owned);
        chunk.index_owned = false;
        chunk.free = true;
        chunk.used = 0;
    }
    /// True if any released index-pool chunk still holds allocated pages.
    pub fn hasFreeIndexRuns(self: *const Arena) bool {
        for (self.chunks.items) |chunk| {
            if (chunk.reusable() and chunk.index_pool and !chunk.index_owned and chunk.bytes.len != 0) return true;
        }
        return false;
    }
    /// Free all released index-pool page runs without shrinking or freeing
    /// `self.chunks`, so an in-progress `reserveWriteMode` or `PrivateMark` on
    /// the call stack keeps its chunk indices and reserved capacity intact.
    pub fn reclaimFreeIndexPagesOnly(self: *Arena) void {
        for (self.chunks.items) |*chunk| {
            if (!chunk.reusable() or !chunk.index_pool or chunk.index_owned or chunk.bytes.len == 0) continue;
            if (wasm) @import("memory.zig").releasePages(chunk.bytes) else self.allocator.free(chunk.bytes);
            chunk.* = .{ .bytes = &.{}, .free = true };
        }
    }
    /// Free all released index-pool runs so a failed or reclaimed lazy
    /// reference index retains zero bytes against the owner's memory cap.
    /// Trims trailing vacant slots and frees the list when empty so repeated
    /// lazy-index failures do not accumulate chunk metadata.
    pub fn reclaimFreeIndexRuns(self: *Arena) void {
        self.reclaimFreeIndexPagesOnly();
        while (self.chunks.items.len != 0) {
            const last = self.chunks.items[self.chunks.items.len - 1];
            if (last.bytes.len != 0 or last.pins != 0) break;
            self.chunks.items.len -= 1;
        }
        if (self.chunks.items.len == 0) self.chunks.clearAndFree(self.allocator);
    }
    pub fn indexRunCost(self: *const Arena, size: usize) u64 {
        const capacity = std.mem.alignForward(usize, @max(size, 1), page_bytes);
        for (self.chunks.items) |chunk| if (chunk.reusable() and chunk.bytes.len == capacity) return 0;
        return capacity;
    }

    pub const Mark = struct { count: usize, used: usize, small_bulk: ?u32, small_bulk_used: usize };
    pub fn mark(self: *const Arena) Mark {
        return .{ .count = self.active.items.len, .small_bulk = self.small_bulk, .small_bulk_used = if (self.small_bulk) |index| self.chunks.items[index].used else 0, .used = if (self.active.items.len == 0) 0 else self.chunks.items[self.active.items[self.active.items.len - 1]].used };
    }
    pub fn rewind(self: *Arena, checkpoint: Mark) void {
        for (self.active.items[checkpoint.count..]) |index| self.chunks.items[index].free = true;
        self.active.items.len = checkpoint.count;
        if (checkpoint.count != 0) self.chunks.items[self.active.items[checkpoint.count - 1]].used = checkpoint.used;
        self.small_bulk = checkpoint.small_bulk;
        if (checkpoint.small_bulk) |index| self.chunks.items[index].used = checkpoint.small_bulk_used;
    }
    pub fn append(self: *Arena, bytes: []const u8) !Handle {
        const handle = try self.appendForClear(bytes, true);
        self.trimDedicated(handle.chunk);
        return handle;
    }
    /// Clear keeps returned tails out of the page pool until all copies succeed.
    pub fn appendForClear(self: *Arena, bytes: []const u8, allow_tail: bool) !Handle {
        const region = try self.reserveWrite(bytes.len, self.chunk_bytes, if (allow_tail) self.ordinaryTail() else null);
        @memcpy(region.bytes, bytes);
        self.advanceWrite(region.handle, bytes.len);
        return region.handle;
    }
    pub const WriteRegion = struct { handle: Handle, bytes: []u8 };
    /// The chunk ordinary bodies fill, or null when they need a new one.
    pub fn ordinaryTail(self: *const Arena) ?u32 {
        const index = self.active.getLastOrNull() orelse return null;
        return if (self.chunks.items[index].dedicated) null else index;
    }
    /// Continue in chunk `tail` when the bound fits, or take another chunk.
    pub fn reserveWrite(self: *Arena, bound: usize, chunk_bytes: usize, tail: ?u32) !WriteRegion {
        return self.reserveWriteMode(bound, chunk_bytes, tail, true);
    }

    pub fn reservePrivateWrite(self: *Arena, bound: usize, chunk_bytes: usize, tail: ?u32) !WriteRegion {
        return self.reserveWriteMode(bound, chunk_bytes, tail, false);
    }

    fn reserveWriteMode(self: *Arena, bound: usize, chunk_bytes: usize, tail: ?u32, comptime reuse: bool) !WriteRegion {
        if (bound > std.math.maxInt(u32)) return error.RecordTooLarge;
        if (tail) |index| if (bound <= chunk_bytes) {
            const chunk = &self.chunks.items[index];
            if (chunk.bytes.len - chunk.used >= bound) {
                const handle = Handle{ .chunk = index, .offset = @intCast(chunk.used) };
                return .{ .handle = handle, .bytes = chunk.bytes[chunk.used..][0..bound] };
            }
        };
        const size = std.math.add(usize, @max(bound, chunk_bytes), page_bytes - 1) catch return @import("memory.zig").unknownOutOfMemory();
        const capacity = size / page_bytes * page_bytes;
        try self.active.ensureUnusedCapacity(self.allocator, 1);
        var best: ?u32 = null;
        var vacant: ?u32 = null;
        if (reuse) for (self.chunks.items, 0..) |chunk, index| {
            if (chunk.bytes.len == 0 and chunk.pins == 0) vacant = @intCast(index);
            if (chunk.reusable() and !chunk.index_pool and chunk.bytes.len >= capacity and (best == null or chunk.bytes.len < self.chunks.items[best.?].bytes.len)) best = @intCast(index);
        };
        const index = best orelse acquire: {
            // Metadata must succeed before growing exact WASM pages.
            if (vacant == null) {
                if (self.chunks.items.len == std.math.maxInt(u32)) return @import("memory.zig").unknownOutOfMemory();
                try self.chunks.ensureUnusedCapacity(self.allocator, 1);
            }
            const memory = if (wasm) memory: {
                const ptr = @import("memory.zig").grow(capacity) orelse return error.OutOfMemory;
                break :memory ptr[0..capacity];
            } else try self.allocator.alloc(u8, capacity);
            if (vacant) |slot| {
                self.chunks.items[slot] = .{ .bytes = memory };
                break :acquire slot;
            }
            self.chunks.appendAssumeCapacity(.{ .bytes = memory });
            break :acquire @as(u32, @intCast(self.chunks.items.len - 1));
        };
        const chunk = &self.chunks.items[index];
        chunk.free = false;
        chunk.used = 0;
        chunk.dedicated = bound > chunk_bytes;
        self.active.appendAssumeCapacity(index);
        return .{ .handle = .{ .chunk = index, .offset = 0 }, .bytes = chunk.bytes[0..bound] };
    }

    pub const PrivateMark = struct { chunks: usize, chunk_capacity: usize, active_capacity: usize };

    pub fn privateMark(self: *const Arena) PrivateMark {
        return .{ .chunks = self.chunks.items.len, .chunk_capacity = self.chunks.capacity, .active_capacity = self.active.capacity };
    }

    /// Rewind has already restored the active list. All private chunks were
    /// appended, so existing bodies and the pool keep their indices.
    pub fn releasePrivateWrites(self: *Arena, checkpoint: PrivateMark) void {
        for (self.chunks.items[checkpoint.chunks..]) |chunk| {
            std.debug.assert(chunk.reusable() and !chunk.index_owned);
            if (wasm) @import("memory.zig").releasePages(chunk.bytes) else self.allocator.free(chunk.bytes);
        }
        self.chunks.items.len = checkpoint.chunks;
        restoreCapacity(Chunk, self.allocator, &self.chunks, checkpoint.chunk_capacity);
        restoreCapacity(u32, self.allocator, &self.active, checkpoint.active_capacity);
    }
    pub fn finishWrite(self: *Arena, handle: Handle, len: usize) void {
        self.advanceWrite(handle, len);
        self.trimDedicated(handle.chunk);
    }
    fn advanceWrite(self: *Arena, handle: Handle, len: usize) void {
        const chunk = &self.chunks.items[handle.chunk];
        std.debug.assert(handle.offset == chunk.used and len <= chunk.bytes.len - chunk.used);
        chunk.used += len;
    }
    pub fn trimDedicated(self: *Arena, index: u32) void {
        const chunk = &self.chunks.items[index];
        if (!chunk.dedicated) return;
        const capacity = std.mem.alignForward(usize, @max(1, chunk.used), page_bytes);
        if (capacity == chunk.bytes.len) return;
        if (wasm) {
            @import("memory.zig").releasePages(chunk.bytes[capacity..]);
            chunk.bytes = chunk.bytes[0..capacity];
        } else if (self.allocator.resize(chunk.bytes, capacity)) {
            chunk.bytes = chunk.bytes[0..capacity];
        }
    }
    pub fn body(self: *const Arena, handle: Handle, len: u32) []const u8 {
        const chunk = self.chunks.items[handle.chunk];
        std.debug.assert(!chunk.free and @as(usize, handle.offset) + len <= chunk.used);
        return chunk.bytes[handle.offset..][0..len];
    }
    pub fn recycleLargeChunks(self: *Arena) void {
        if (!wasm) return;
        // After history drops an entire large record, coalesce its pages
        // with the previously returned tail for the next worst-case bound.
        for (0..self.chunks.items.len) |index| self.recycleLargeChunk(@intCast(index));
    }
    /// WASM: return one free, unpinned, large dedicated body chunk's pages to
    /// the shared pool. Clear runs this for every chunk; a revision pin's last
    /// release runs it for a chunk the clear had to leave pinned.
    pub fn recycleLargeChunk(self: *Arena, index: u32) void {
        if (!wasm) return;
        const chunk = &self.chunks.items[index];
        if (!chunk.free or chunk.pins != 0 or !chunk.dedicated or chunk.index_pool or chunk.bytes.len <= bulk_chunk_bytes) return;
        @import("memory.zig").releasePages(chunk.bytes);
        chunk.* = .{ .bytes = &.{}, .free = true };
    }
    /// WASM: return all free, unpinned, non-planning body chunks to the shared
    /// page heap without mutating `self.chunks` length, so aborted edits and
    /// OOM recovery coalesce their freed pages with neighboring free runs.
    pub fn reclaimFreeBodyPagesOnly(self: *Arena) bool {
        if (!wasm) return false;
        var reclaimed = false;
        for (self.chunks.items) |*chunk| {
            if (!chunk.reusable() or chunk.planning or chunk.index_pool or chunk.index_owned or chunk.bytes.len == 0) continue;
            @import("memory.zig").releasePages(chunk.bytes);
            chunk.* = .{ .bytes = &.{}, .free = true };
            reclaimed = true;
        }
        return reclaimed;
    }
    /// Trim trailing vacant chunk slots and free empty chunk/active lists back
    /// to the metadata allocator. Call only outside `reserveWriteMode` and
    /// `PrivateMark` (e.g. after `overlay.abort()`).
    pub fn compactEmptyLists(self: *Arena) void {
        while (self.chunks.items.len != 0) {
            const last = self.chunks.items[self.chunks.items.len - 1];
            if (last.bytes.len != 0 or last.pins != 0) break;
            self.chunks.items.len -= 1;
        }
        if (self.chunks.items.len == 0) self.chunks.clearAndFree(self.allocator);
        if (self.active.items.len == 0) self.active.clearAndFree(self.allocator);
    }
    /// Native: after an aborted or refused builder batch, return every free,
    /// unpinned bulk-sized chunk (1 MiB and up, shared or dedicated) to the
    /// allocator. Only another batch could reuse them, and they would
    /// otherwise stay charged to the owner budget until the owner is
    /// reclaimed. Page-sized chunks for ordinary edits stay pooled. WASM
    /// keeps its page-pool policy (`recycleLargeChunks` on clear).
    pub fn releaseFreeBulkChunks(self: *Arena) void {
        if (wasm) return;
        for (self.chunks.items) |*chunk| {
            if (!chunk.reusable() or chunk.planning or chunk.index_pool or chunk.index_owned or chunk.bytes.len < bulk_chunk_bytes) continue;
            self.allocator.free(chunk.bytes);
            chunk.* = .{ .bytes = &.{}, .free = true };
        }
    }
    pub fn usedBytes(self: *const Arena) usize {
        var total: usize = 0;
        for (self.active.items) |index| total += self.chunks.items[index].used;
        return total;
    }
    pub fn retainedBytes(self: *const Arena) usize {
        var total = self.chunks.capacity * @sizeOf(Chunk) + self.active.capacity * @sizeOf(u32);
        for (self.chunks.items) |chunk| total += chunk.bytes.len;
        return total;
    }
    pub fn deinit(self: *Arena) void {
        for (self.chunks.items) |chunk| {
            if (chunk.bytes.len == 0) continue;
            if (wasm) @import("memory.zig").releasePages(chunk.bytes) else self.allocator.free(chunk.bytes);
        }
        self.chunks.deinit(self.allocator);
        self.active.deinit(self.allocator);
    }
};

/// Restore a retained list's capacity if the allocator can shrink in place.
pub fn restoreCapacity(comptime T: type, allocator: std.mem.Allocator, list: *std.ArrayList(T), capacity: usize) void {
    if (list.capacity == capacity) return;
    const old = list.items.ptr[0..list.capacity];
    if (allocator.resize(old, capacity)) {
        if (capacity == 0) list.items = &.{};
        list.capacity = capacity;
    }
}
