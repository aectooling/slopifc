//! Contiguous constructed records. One end offset per row, one directory
//! entry per body chunk, and one type run per homogeneous group.
const std = @import("std");
const storage = @import("arena.zig");
const memory = @import("memory.zig");

pub const IdRange = struct { first: u64, count: u32 };
/// `start` is the offset of the batch's first record there: small batches share chunks.
const Chunk = struct { first: u32, index: u32, start: u32 };
pub const TypeRun = struct { first: u32, type_id: u16 };

pub const Batch = struct {
    ids: IdRange,
    first_row: u32,
    /// Number of ordinary appended slots preceding this batch.
    ordinary_before: u32,
    live: bool = false,
    saved: bool = false,
    /// Revision pins reading this batch. Clear defers releasing a dead,
    /// pinned batch until the last pin drops (`release_deferred`).
    pins: u32 = 0,
    release_deferred: bool = false,
    used_bytes: u64 = 0,
    /// Mesh batches are self-contained. Other builders can reference live
    /// rows outside their range, and can contain rooted records.
    cross_range_refs: bool = false,
    /// The records become ordinary ones of the open transaction.
    composing: bool = false,
    ends: []u32,
    chunks: std.ArrayList(Chunk) = .empty,
    types: std.ArrayList(TypeRun) = .empty,
    /// Interned records occupy the prefix in key order. Keep the keys for
    /// targeted invalidation when an individual record or the batch changes.
    intern_keys: []const @import("authoring_intern.zig").Key = &.{},

    pub fn offsetAllocator(a: std.mem.Allocator, count: u32) std.mem.Allocator {
        return if (count >= storage.page_bytes / @sizeOf(u32)) memory.exactAllocator(a) else a;
    }
    pub fn release(self: *Batch, a: std.mem.Allocator) void {
        offsetAllocator(a, self.ids.count).free(self.ends);
        self.chunks.deinit(a);
        self.types.deinit(a);
        a.free(self.intern_keys);
        self.ends = &.{};
        self.chunks = .empty;
        self.types = .empty;
        self.intern_keys = &.{};
    }

    pub fn pin(self: Batch, arena: *storage.Arena) void {
        if (self.live or self.saved) for (self.chunks.items) |chunk| {
            arena.chunks.items[chunk.index].planning = true;
        };
    }

    /// The reverse index omits self-contained batches. Verify their references
    /// stay in range. Cross-range builders are covered by the batch index.
    pub fn assertInternalReferences(self: Batch, arena: *const storage.Arena) void {
        const builtin = @import("builtin");
        if (comptime builtin.mode != .debug and !builtin.is_test) return;
        if (self.cross_range_refs) return;
        var index: u32 = 0;
        while (index < self.ids.count) {
            const group = self.span(arena, index, self.ids.count);
            var start: usize = 0;
            for (index..index + group.count) |row| {
                const end = self.ends[row] - group.start;
                var refs = @import("ref_scan.zig").Scanner.init(group.bytes[start..end]);
                while (refs.next()) |id| {
                    std.debug.assert(id >= self.ids.first and id - self.ids.first < self.ids.count);
                }
                start = end;
            }
            index += group.count;
        }
    }

    pub fn beginRecord(self: *Batch, arena: *storage.Arena, index: u32, bound: usize, chunk_bytes: usize) !storage.Arena.WriteRegion {
        const region = try arena.reserveWrite(bound, chunk_bytes, self.tail(arena, index, chunk_bytes));
        return self.trackRegion(arena.allocator, index, region);
    }

    pub fn beginPrivateRecord(self: *Batch, arena: *storage.Arena, index: u32, bound: usize, chunk_bytes: usize) !storage.Arena.WriteRegion {
        const region = try arena.reservePrivateWrite(bound, chunk_bytes, self.tail(arena, index, chunk_bytes));
        return self.trackRegion(arena.allocator, index, region);
    }

    fn tail(self: *const Batch, arena: *const storage.Arena, index: u32, chunk_bytes: usize) ?u32 {
        if (index != 0) {
            const last = self.chunks.getLast().index;
            return if (arena.chunks.items[last].dedicated and arena.small_bulk != last) null else last;
        }
        if (self.composing) return arena.ordinaryTail();
        return if (chunk_bytes <= storage.page_bytes) arena.small_bulk else null;
    }

    fn trackRegion(self: *Batch, allocator: std.mem.Allocator, index: u32, region: storage.Arena.WriteRegion) !storage.Arena.WriteRegion {
        if (self.chunks.items.len == 0 or self.chunks.getLast().index != region.handle.chunk) {
            try self.chunks.append(allocator, .{ .first = index, .index = region.handle.chunk, .start = region.handle.offset });
        }
        return region;
    }

    pub fn finishRecord(self: *Batch, arena: *storage.Arena, index: u32, handle: storage.Handle, len: usize) void {
        arena.finishWrite(handle, len);
        self.ends[index] = @intCast(handle.offset + len);
        self.used_bytes += len;
    }

    pub const Record = struct { type_id: u16, handle: storage.Handle, len: u32 };

    pub fn record(self: Batch, index: u32) Record {
        const chunk = containing(Chunk, self.chunks.items, index);
        const start = if (index == chunk.first) chunk.start else self.ends[index - 1];
        return .{
            .type_id = containing(TypeRun, self.types.items, index).type_id,
            .handle = .{ .chunk = chunk.index, .offset = start },
            .len = self.ends[index] - start - 1, // Exclude the delivery LF.
        };
    }
    pub fn span(self: Batch, arena: *const storage.Arena, index: u32, limit: u32) struct { bytes: []const u8, count: u32, start: u32 } {
        const chunks = self.chunks.items;
        const i = containingIndex(Chunk, chunks, index);
        const chunk = chunks[i];
        const end = @min(limit, if (i + 1 < chunks.len) chunks[i + 1].first else self.ids.count);
        const start_offset = if (index == chunk.first) chunk.start else self.ends[index - 1];
        const handle: storage.Handle = .{ .chunk = chunk.index, .offset = start_offset };
        return .{ .bytes = arena.body(handle, self.ends[end - 1] - start_offset), .count = end - index, .start = start_offset };
    }
};

fn containing(comptime T: type, runs: []const T, index: u32) T {
    return runs[containingIndex(T, runs, index)];
}
fn containingIndex(comptime T: type, runs: []const T, index: u32) usize {
    var lo: usize = 0;
    var hi = runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (runs[mid].first <= index) lo = mid + 1 else hi = mid;
    }
    return lo - 1;
}
