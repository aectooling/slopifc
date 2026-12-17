const std = @import("std");

const empty_index = std.math.maxInt(u32);

/// Sparse direct table for IFC point IDs. A 4K-entry page keeps the directory
/// small for ordinary dense IFC IDs without allocating up to the largest ID.
pub const PointIdTable = struct {
    const page_bits = 12;
    const page_len = 1 << page_bits;
    const max_directory_len = 1 << 16;
    const Page = [page_len]u32;

    pages: std.ArrayListUnmanaged(?*Page) = .empty,

    pub fn supports(id: u64) bool {
        return id < @as(u64, max_directory_len) * page_len;
    }

    pub fn deinit(self: *PointIdTable, alloc: std.mem.Allocator) void {
        for (self.pages.items) |page| {
            if (page) |present| alloc.destroy(present);
        }
        self.pages.deinit(alloc);
    }

    pub fn get(self: *const PointIdTable, id: u64) ?u32 {
        if (id > std.math.maxInt(u32)) return null;
        const compact: u32 = @intCast(id);
        const page_index = @as(usize, compact >> page_bits);
        if (page_index >= self.pages.items.len) return null;
        const page = self.pages.items[page_index] orelse return null;
        const value = page[compact & (page_len - 1)];
        return if (value == empty_index) null else value;
    }

    /// IDs beyond the bounded directory remain correct through position
    /// welding; they merely skip this identity fast path.
    pub fn put(self: *PointIdTable, alloc: std.mem.Allocator, id: u64, value: u32) !void {
        if (id > std.math.maxInt(u32)) return;
        const compact: u32 = @intCast(id);
        const page_index = @as(usize, compact >> page_bits);
        if (page_index >= max_directory_len) return;
        if (page_index >= self.pages.items.len) {
            const old_len = self.pages.items.len;
            try self.pages.resize(alloc, page_index + 1);
            @memset(self.pages.items[old_len..], null);
        }
        if (self.pages.items[page_index] == null) {
            const page = try alloc.create(Page);
            @memset(page, empty_index);
            self.pages.items[page_index] = page;
        }
        self.pages.items[page_index].?[compact & (page_len - 1)] = value;
    }
};

/// Open-addressed table specialized for the exact f32-bit position key used
/// by faceted welding. Its 32-bit mixer compiles to wasm i32 operations and
/// avoids Wyhash's wide multiply helper.
pub const PositionTable = struct {
    const Entry = struct {
        key: [3]u32 = .{ 0, 0, 0 },
        value: u32 = empty_index,
    };

    pub const GetOrPutResult = struct {
        value_ptr: *u32,
        found_existing: bool,
    };

    entries: []Entry = &.{},
    count: usize = 0,

    pub fn deinit(self: *PositionTable, alloc: std.mem.Allocator) void {
        alloc.free(self.entries);
        self.* = .{};
    }

    pub fn ensureTotalCapacity(self: *PositionTable, alloc: std.mem.Allocator, expected: usize) !void {
        if (expected == 0) return;
        const needed = std.math.mul(usize, expected, 10) catch return error.OutOfMemory;
        const min_slots = @max(@as(usize, 16), (needed + 6) / 7);
        const target = std.math.ceilPowerOfTwo(usize, min_slots) catch return error.OutOfMemory;
        if (target <= self.entries.len) return;
        const replacement = try alloc.alloc(Entry, target);
        @memset(replacement, .{});
        for (self.entries) |entry| {
            if (entry.value == empty_index) continue;
            findSlot(replacement, entry.key).* = entry;
        }
        alloc.free(self.entries);
        self.entries = replacement;
    }

    pub fn get(self: *const PositionTable, key: [3]u32) ?u32 {
        if (self.entries.len == 0) return null;
        const value = findSlot(self.entries, key).value;
        return if (value == empty_index) null else value;
    }

    pub fn getOrPut(
        self: *PositionTable,
        alloc: std.mem.Allocator,
        key: [3]u32,
    ) !GetOrPutResult {
        if (self.entries.len == 0 or (self.count + 1) * 10 > self.entries.len * 7) {
            try self.grow(alloc);
        }
        const slot = findSlot(self.entries, key);
        const found_existing = slot.value != empty_index;
        if (!found_existing) {
            slot.key = key;
            self.count += 1;
        }
        return .{ .value_ptr = &slot.value, .found_existing = found_existing };
    }

    fn grow(self: *PositionTable, alloc: std.mem.Allocator) !void {
        const new_len: usize = if (self.entries.len == 0) 16 else self.entries.len * 2;
        const replacement = try alloc.alloc(Entry, new_len);
        @memset(replacement, .{});
        for (self.entries) |entry| {
            if (entry.value == empty_index) continue;
            findSlot(replacement, entry.key).* = entry;
        }
        alloc.free(self.entries);
        self.entries = replacement;
    }

    fn findSlot(entries: []Entry, key: [3]u32) *Entry {
        var index = @as(usize, hashPosition(key)) & (entries.len - 1);
        while (true) : (index = (index + 1) & (entries.len - 1)) {
            const entry = &entries[index];
            if (entry.value == empty_index or
                (entry.key[0] == key[0] and entry.key[1] == key[1] and entry.key[2] == key[2])) return entry;
        }
    }

    fn hashPosition(key: [3]u32) u32 {
        var hash = mix32(key[0]);
        hash ^= rotateLeft(mix32(key[1]), 11);
        hash ^= rotateLeft(mix32(key[2]), 22);
        return mix32(hash);
    }

    fn mix32(input: u32) u32 {
        var value = input;
        value ^= value >> 16;
        value *%= 0x7feb352d;
        value ^= value >> 15;
        value *%= 0x846ca68b;
        value ^= value >> 16;
        return value;
    }

    fn rotateLeft(value: u32, comptime amount: u5) u32 {
        const inverse: u5 = @intCast(32 - @as(u6, amount));
        return (value << amount) | (value >> inverse);
    }
};
