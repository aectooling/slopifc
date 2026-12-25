//! The one heap of a wasm32 instance.
//!
//! Requests up to half a page use power-of-two slots carved from single pages;
//! slot pages stay with their size class. Everything larger is an exact run of
//! pages from one address-ordered free list that merges neighbours, so a freed
//! block can serve any later size and an array at the end of memory grows in
//! place.
//!
//! `memory.grow` runs in steps proportional to the memory in use. Engines can
//! charge a fixed or size-dependent cost per call (0.4 ms at 256 MB and 2 ms
//! at 1 GB in V8 on Windows), which one call per page turns into seconds.
//!
//! The Compare object is a separate compilation. It has no heap of its own and
//! calls this one through hidden symbols.
const std = @import("std");
const builtin = @import("builtin");
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

pub const page_bytes = 64 * 1024;

const min_shift = 3; // 8 bytes: a free slot holds the next free address
const class_count = 13; // 8 .. 32768 bytes
/// Pages requested per grow: 1/16 of memory, between 1 MiB and 64 MiB.
const min_step = 16;
const max_step = 1024;

/// `Memory` provides `size() u32` and `grow(pages: u32) bool` in pages, and
/// maps page numbers to addresses with `address(page: u32) usize` and
/// `pageAt(address: usize) u32`. Page 0 must never be free.
fn PageHeap(comptime Memory: type) type {
    return struct {
        const Heap = @This();

        /// A free run holds its own list node. `planned` belongs to
        /// `edit/memory.zig`'s allocation-free simulation.
        pub const Run = struct { pages: u32, next: u32, planned: u32 = 0 };

        memory: Memory,
        /// Lowest free run; 0 ends the list.
        free_runs: u32 = 0,
        free_slots: [class_count]usize = @splat(0),
        /// Next unused slot of each class's newest page, 0 when it is full.
        fresh_slots: [class_count]usize = @splat(0),
        /// The final page of a 4 GiB memory stays unused: its end address
        /// does not fit in 32 bits.
        maximum_pages: u32 = 65535,
        /// Smallest step while a bulk edit of known size is running.
        bulk_step: u32 = 0,
        grow_calls: u64 = 0,
        /// Optional OOM callback that evicts rebuildable caches back to this
        /// heap before failing a page allocation. Guarded against re-entrancy.
        oom_reclaim: ?*const fn () bool = null,
        reclaiming: bool = false,

        fn tryReclaim(self: *Heap) bool {
            if (self.reclaiming) return false;
            const cb = self.oom_reclaim orelse return false;
            self.reclaiming = true;
            defer self.reclaiming = false;
            return cb();
        }

        pub fn run(self: *const Heap, first: u32) *Run {
            return @ptrFromInt(self.memory.address(first));
        }

        pub fn freeBytes(self: *const Heap) u64 {
            var pages: u64 = 0;
            var first = self.free_runs;
            while (first != 0) : (first = self.run(first).next) pages += self.run(first).pages;
            return pages * page_bytes;
        }

        /// Pages that can still be added to memory.
        pub fn headroom(self: *const Heap) u32 {
            return self.maximum_pages -| self.memory.size();
        }

        /// The best-fitting run, or the end of memory when only that can grow
        /// to fit. Keeping the end for last keeps it free for growing arrays.
        pub fn takePages(self: *Heap, pages: u32) ?u32 {
            var retried = false;
            while (true) {
                const end = self.memory.size();
                var link = &self.free_runs;
                var best: ?*u32 = null;
                while (link.* != 0) {
                    const entry = self.run(link.*);
                    if (link.* + entry.pages == end) break;
                    if (entry.pages >= pages and (best == null or entry.pages < self.run(best.?.*).pages)) best = link;
                    link = &entry.next;
                }
                const slot = best orelse tail: {
                    if (!self.growTail(pages)) {
                        if (!retried) {
                            retried = true;
                            if (self.tryReclaim()) continue;
                        }
                        return null;
                    }
                    // Growing extends the run at `link` or appends one there.
                    break :tail link;
                };
                const first = slot.*;
                self.split(slot, pages);
                return first;
            }
        }

        /// Take `pages` from the high end of the highest fitting free run
        /// (growing the tail only when no existing run fits). Optional
        /// rebuildable index runs use this so permanent small-class metadata
        /// pages pack at the low end and index eviction coalesces cleanly.
        pub fn takePagesHigh(self: *Heap, pages: u32) ?u32 {
            var retried = false;
            while (true) {
                var link = &self.free_runs;
                var highest: ?*u32 = null;
                while (link.* != 0) {
                    const entry = self.run(link.*);
                    if (entry.pages >= pages) highest = link;
                    link = &entry.next;
                }
                const slot = highest orelse tail: {
                    if (!self.growTail(pages)) {
                        if (!retried) {
                            retried = true;
                            if (self.tryReclaim()) continue;
                        }
                        return null;
                    }
                    // `growTail` either extended the final run or appended one.
                    var tail_link = &self.free_runs;
                    while (tail_link.* != 0) {
                        const entry = self.run(tail_link.*);
                        if (entry.next == 0) break;
                        tail_link = &entry.next;
                    }
                    break :tail tail_link;
                };
                return self.splitHigh(slot, pages);
            }
        }

        /// Remove the last `pages` pages of the run at `link`.
        fn splitHigh(self: *Heap, link: *u32, pages: u32) u32 {
            const first = link.*;
            const entry = self.run(first);
            if (entry.pages == pages) {
                link.* = entry.next;
                return first;
            }
            entry.pages -= pages;
            return first + entry.pages;
        }

        /// Remove the first `pages` pages of the run at `link`.
        fn split(self: *Heap, link: *u32, pages: u32) void {
            const first = link.*;
            const entry = self.run(first).*;
            if (entry.pages == pages) {
                link.* = entry.next;
            } else {
                self.run(first + pages).* = .{ .pages = entry.pages - pages, .next = entry.next };
                link.* = first + pages;
            }
        }

        pub fn releasePages(self: *Heap, first: u32, pages: u32) void {
            var previous: u32 = 0;
            var link = &self.free_runs;
            while (link.* != 0 and link.* < first) {
                previous = link.*;
                link = &self.run(previous).next;
            }
            const following = link.*;
            std.debug.assert((previous == 0 or previous + self.run(previous).pages <= first) and
                (following == 0 or first + pages <= following));
            var merged: Run = .{ .pages = pages, .next = following };
            if (following != 0 and first + pages == following) {
                merged.pages += self.run(following).pages;
                merged.next = self.run(following).next;
            }
            if (previous != 0 and previous + self.run(previous).pages == first) {
                self.run(previous).pages += merged.pages;
                self.run(previous).next = merged.next;
            } else {
                self.run(first).* = merged;
                link.* = first;
            }
        }

        /// Grow memory until a free run of at least `pages` ends it.
        fn growTail(self: *Heap, pages: u32) bool {
            const size = self.memory.size();
            var available: u32 = 0;
            var first = self.free_runs;
            while (first != 0) : (first = self.run(first).next) {
                if (first + self.run(first).pages == size) available = self.run(first).pages;
            }
            if (available >= pages) return true;
            const missing = pages - available;
            const room = self.headroom();
            if (missing > room) return false;
            const step = @max(std.math.clamp(size / 16, min_step, max_step), self.bulk_step);
            var request = @max(missing, @min(step, room));
            self.grow_calls += 1;
            if (!self.memory.grow(request)) {
                // The host may have declared a lower limit than `maximum_pages`.
                if (request == missing) return false;
                request = missing;
                self.grow_calls += 1;
                if (!self.memory.grow(request)) return false;
            }
            self.releasePages(size, request);
            return true;
        }

        /// Grow the block `first..first + old` in place to `new` pages.
        /// Never triggers `oom_reclaim`: when an adjacent block prevents
        /// in-place growth, returning `false` lets `Allocator.realloc` fall
        /// back to `takePages`, which uses free runs or `memory.grow` first
        /// and only reclaims caches on genuine memory exhaustion.
        fn extendPages(self: *Heap, first: u32, old: u32, new: u32) bool {
            const end = first + old;
            const more = new - old;
            var link = &self.free_runs;
            while (link.* != 0 and link.* < end) link = &self.run(link.*).next;
            const available = if (link.* == end) self.run(end).pages else 0;
            if (available < more) {
                if (end + available != self.memory.size() or !self.growTail(more)) return false;
                link = &self.free_runs;
                while (link.* != 0 and link.* < end) link = &self.run(link.*).next;
            }
            self.split(link, more);
            return true;
        }

        pub fn allocator(self: *Heap) Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
        const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

        fn alloc(context: *anyopaque, n: usize, alignment: Alignment, _: usize) ?[*]u8 {
            const self: *Heap = @ptrCast(@alignCast(context));
            const class = slotClass(n, alignment) orelse {
                const first = self.takePages(pagesFor(n) orelse return null) orelse return null;
                return @ptrFromInt(self.memory.address(first));
            };
            const reused = self.free_slots[class];
            if (reused != 0) {
                self.free_slots[class] = @as(*const usize, @ptrFromInt(reused)).*;
                return @ptrFromInt(reused);
            }
            if (self.fresh_slots[class] == 0) {
                self.fresh_slots[class] = self.memory.address(self.takePages(1) orelse return null);
            }
            const slot = self.fresh_slots[class];
            const bytes = @as(usize, 1) << @intCast(class + min_shift);
            self.fresh_slots[class] = if (page_bytes - slot % page_bytes == bytes) 0 else slot + bytes;
            return @ptrFromInt(slot);
        }

        fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, n: usize, _: usize) bool {
            const self: *Heap = @ptrCast(@alignCast(context));
            const old_class = slotClass(memory.len, alignment);
            const new_class = slotClass(n, alignment);
            if (old_class != null or new_class != null) return old_class == new_class;
            const first = self.memory.pageAt(@intFromPtr(memory.ptr));
            const old = pagesFor(memory.len).?;
            const new = pagesFor(n) orelse return false;
            if (new > old) return self.extendPages(first, old, new);
            if (new < old) self.releasePages(first + new, old - new);
            return true;
        }

        fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, n: usize, ret: usize) ?[*]u8 {
            return if (resize(context, memory, alignment, n, ret)) memory.ptr else null;
        }

        fn free(context: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
            const self: *Heap = @ptrCast(@alignCast(context));
            if (slotClass(memory.len, alignment)) |class| {
                @as(*usize, @ptrCast(@alignCast(memory.ptr))).* = self.free_slots[class];
                self.free_slots[class] = @intFromPtr(memory.ptr);
            } else {
                self.releasePages(self.memory.pageAt(@intFromPtr(memory.ptr)), pagesFor(memory.len).?);
            }
        }
    };
}

fn pagesFor(n: usize) ?u32 {
    const padded = std.math.add(usize, n, page_bytes - 1) catch return null;
    return std.math.cast(u32, padded / page_bytes);
}

/// Null for requests that get whole pages.
fn slotClass(n: usize, alignment: Alignment) ?usize {
    std.debug.assert(alignment.toByteUnits() <= page_bytes);
    const bytes = @max(n, alignment.toByteUnits(), 1 << min_shift);
    if (bytes > page_bytes / 2) return null;
    return std.math.log2_int_ceil(usize, bytes) - min_shift;
}

const LinearMemory = struct {
    pub fn size(_: LinearMemory) u32 {
        return @intCast(@wasmMemorySize(0));
    }
    pub fn grow(_: LinearMemory, pages: u32) bool {
        return @wasmMemoryGrow(0, pages) != -1;
    }
    pub fn address(_: LinearMemory, page: u32) usize {
        return @as(usize, page) * page_bytes;
    }
    pub fn pageAt(_: LinearMemory, at: usize) u32 {
        return @intCast(at / page_bytes);
    }
};

const compare_object = @hasDecl(@import("root"), "slopifc_compare_object");

var state: PageHeap(LinearMemory) = .{ .memory = .{} };
/// Page-level access. The Compare object only has `allocator`.
pub const heap = if (compare_object) @compileError("the page heap lives in the main module") else &state;
pub const allocator: Allocator = if (compare_object) .{ .ptr = @ptrFromInt(1), .vtable = &linked.vtable } else state.allocator();

const linked = struct {
    extern fn slopifc_page_heap_alloc(len: usize, alignment: usize) ?[*]u8;
    extern fn slopifc_page_heap_resize(ptr: [*]u8, len: usize, alignment: usize, new_len: usize) bool;
    extern fn slopifc_page_heap_free(ptr: [*]u8, len: usize, alignment: usize) void;

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
    fn alloc(_: *anyopaque, n: usize, alignment: Alignment, _: usize) ?[*]u8 {
        return slopifc_page_heap_alloc(n, alignment.toByteUnits());
    }
    fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, n: usize, _: usize) bool {
        return slopifc_page_heap_resize(memory.ptr, memory.len, alignment.toByteUnits(), n);
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, n: usize, ret: usize) ?[*]u8 {
        return if (resize(context, memory, alignment, n, ret)) memory.ptr else null;
    }
    fn free(_: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
        slopifc_page_heap_free(memory.ptr, memory.len, alignment.toByteUnits());
    }
};

const exported = struct {
    fn alloc(len: usize, alignment: usize) callconv(.c) ?[*]u8 {
        return allocator.rawAlloc(len, .fromByteUnits(alignment), 0);
    }
    fn resize(ptr: [*]u8, len: usize, alignment: usize, new_len: usize) callconv(.c) bool {
        return allocator.rawResize(ptr[0..len], .fromByteUnits(alignment), new_len, 0);
    }
    fn free(ptr: [*]u8, len: usize, alignment: usize) callconv(.c) void {
        allocator.rawFree(ptr[0..len], .fromByteUnits(alignment), 0);
    }
};
comptime {
    if (builtin.target.cpu.arch == .wasm32 and @hasDecl(@import("root"), "slopifc_compare_linked")) {
        @export(&exported.alloc, .{ .name = "slopifc_page_heap_alloc", .visibility = .hidden });
        @export(&exported.resize, .{ .name = "slopifc_page_heap_resize", .visibility = .hidden });
        @export(&exported.free, .{ .name = "slopifc_page_heap_free", .visibility = .hidden });
    }
}

// ---------------------------------------------------------------------------
// Tests: the same heap over a small host buffer that stands in for the pages
// `origin..` of a linear memory with a declared `limit`.

const testing = std.testing;

const FakeMemory = struct {
    bytes: []align(page_bytes) u8,
    origin: u32,
    pages: u32,
    limit: u32,
    grows: std.ArrayList(u32) = .empty,

    fn init(origin: u32, limit: u32) !FakeMemory {
        return .{
            .bytes = try testing.allocator.alignedAlloc(u8, .fromByteUnits(page_bytes), @as(usize, limit - origin) * page_bytes),
            .origin = origin,
            .pages = origin,
            .limit = limit,
        };
    }
    fn deinit(self: *FakeMemory) void {
        testing.allocator.free(self.bytes);
        self.grows.deinit(testing.allocator);
    }
    pub fn size(self: *const FakeMemory) u32 {
        return self.pages;
    }
    pub fn grow(self: *FakeMemory, pages: u32) bool {
        self.grows.append(testing.allocator, pages) catch @panic("out of memory");
        if (pages > self.limit - self.pages) return false;
        self.pages += pages;
        return true;
    }
    pub fn address(self: *const FakeMemory, page: u32) usize {
        return @intFromPtr(self.bytes.ptr) + @as(usize, page - self.origin) * page_bytes;
    }
    pub fn pageAt(self: *const FakeMemory, at: usize) u32 {
        return self.origin + @as(u32, @intCast((at - @intFromPtr(self.bytes.ptr)) / page_bytes));
    }
};
const TestHeap = PageHeap(FakeMemory);

/// Free runs are ordered, inside memory and never touch (all merged).
fn expectFreeList(h: *const TestHeap) !void {
    var end: u32 = h.memory.origin;
    var touching = false;
    var first = h.free_runs;
    while (first != 0) : (first = h.run(first).next) {
        try testing.expect(h.run(first).pages != 0);
        try testing.expect(first >= end and !(touching and first == end));
        end = first + h.run(first).pages;
        touching = true;
    }
    try testing.expect(end <= h.memory.size());
}

/// Compare the heap with a model that knows only the live blocks: contents
/// survive every other operation (no overlap) and all pages are accounted for.
fn randomSequence(seed: u64, maximum_bytes: usize, limit: u32, steps: usize) !TestHeap {
    const Block = struct { bytes: []u8, alignment: Alignment, fill: u8 };
    var h: TestHeap = .{ .memory = try .init(1, limit) };
    errdefer h.memory.deinit();
    const a = h.allocator();
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var slot_pages: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
    defer slot_pages.deinit(testing.allocator);
    var refused: usize = 0;

    for (0..steps) |step| {
        // Log-uniform sizes reach every slot class and many page counts.
        const n = @max(1, random.uintLessThan(usize, maximum_bytes) >> random.uintLessThan(u5, 18));
        const action = random.uintLessThan(u8, 10);
        if (blocks.items.len == 0 or action < 5) {
            const alignment: Alignment = @fromBackingInt(random.uintAtMost(u5, 4));
            const ptr = a.rawAlloc(n, alignment, 0) orelse {
                refused += 1;
                try expectFreeList(&h);
                continue;
            };
            try testing.expect(alignment.check(@intFromPtr(ptr)));
            const block: Block = .{ .bytes = ptr[0..n], .alignment = alignment, .fill = random.int(u8) };
            if (slotClass(n, alignment) != null) {
                try slot_pages.put(testing.allocator, h.memory.pageAt(@intFromPtr(ptr)), {});
            } else try testing.expect(@intFromPtr(ptr) % page_bytes == 0);
            @memset(block.bytes, block.fill);
            try blocks.append(testing.allocator, block);
        } else {
            const index = random.uintLessThan(usize, blocks.items.len);
            const block = &blocks.items[index];
            try testing.expect(std.mem.allEqual(u8, block.bytes, block.fill));
            if (action < 8) {
                a.rawFree(block.bytes, block.alignment, 0);
                _ = blocks.swapRemove(index);
            } else if (a.rawResize(block.bytes, block.alignment, n, 0)) {
                const old = block.bytes.len;
                block.bytes = block.bytes.ptr[0..n];
                if (n > old) @memset(block.bytes[old..], block.fill);
            }
        }
        try expectFreeList(&h);
        if (step % 64 != 0) continue;
        var live: u64 = slot_pages.count();
        for (blocks.items) |block| {
            try testing.expect(std.mem.allEqual(u8, block.bytes, block.fill));
            if (slotClass(block.bytes.len, block.alignment) == null) live += pagesFor(block.bytes.len).?;
        }
        try testing.expectEqual(h.memory.size() - h.memory.origin, live + h.freeBytes() / page_bytes);
    }
    // The limit is meant to refuse some requests, and memory must recover.
    try testing.expect(refused != 0);
    for (blocks.items) |block| {
        try testing.expect(std.mem.allEqual(u8, block.bytes, block.fill));
        a.rawFree(block.bytes, block.alignment, 0);
    }
    try expectFreeList(&h);
    try testing.expectEqual(h.memory.size() - h.memory.origin, slot_pages.count() + h.freeBytes() / page_bytes);
    return h;
}

test "random alloc, resize and free keep blocks apart and account for every page" {
    for (0..4) |seed| {
        var h = try randomSequence(seed, 40 * page_bytes, 200, 4000);
        h.memory.deinit();
    }
}

test "freed page runs merge back to one run" {
    var h: TestHeap = .{ .memory = try .init(1, 400) };
    defer h.memory.deinit();
    const a = h.allocator();
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for (0..20) |_| {
        var blocks: [40][]u8 = undefined;
        for (&blocks) |*block| block.* = try a.alloc(u8, page_bytes / 2 + 1 + random.uintLessThan(usize, 5 * page_bytes));
        random.shuffle([]u8, &blocks);
        for (blocks, 0..) |block, i| {
            a.free(block);
            if (i == blocks.len / 2) try expectFreeList(&h);
        }
        try testing.expectEqual(1, h.free_runs);
        try testing.expectEqual(h.memory.size() - 1, h.run(1).pages);
    }
}

test "slots honour alignment and requests over half a page get whole pages" {
    var h: TestHeap = .{ .memory = try .init(1, 64) };
    defer h.memory.deinit();
    const a = h.allocator();
    for (0..17) |shift| {
        const alignment: Alignment = @fromBackingInt(@intCast(shift));
        for ([_]usize{ 1, 24, 4097, page_bytes / 2, page_bytes / 2 + 1 }) |n| {
            const ptr = a.rawAlloc(n, alignment, 0) orelse return error.OutOfMemory;
            try testing.expect(alignment.check(@intFromPtr(ptr)));
            if (n > page_bytes / 2) try testing.expect(@intFromPtr(ptr) % page_bytes == 0);
            a.rawFree(ptr[0..n], alignment, 0);
        }
    }
}

test "a block at the end of memory grows in place" {
    var h: TestHeap = .{ .memory = try .init(1, 200) };
    defer h.memory.deinit();
    const a = h.allocator();
    const hole = try a.alloc(u8, 4 * page_bytes);
    var block = try a.alloc(u8, 2 * page_bytes);
    // Freed space elsewhere does not end the growth at the tail.
    a.free(hole);
    for (3..150) |pages| {
        try testing.expect(a.resize(block, pages * page_bytes));
        block.len = pages * page_bytes;
    }
    // The hole serves the next fitting request instead of the tail.
    try testing.expectEqual(hole.ptr, (try a.alloc(u8, 3 * page_bytes)).ptr);
}

test "growth takes proportional steps and falls back to the exact need" {
    var h: TestHeap = .{ .memory = try .init(1000, 1100) };
    defer h.memory.deinit();
    const a = h.allocator();
    // 1000 / 16 pages at once serve many small requests.
    for (0..62) |_| _ = try a.alloc(u8, page_bytes);
    try testing.expectEqualSlices(u32, &.{62}, h.memory.grows.items);
    // The next step (66) does not fit under the host limit of 1100; one page does.
    _ = try a.alloc(u8, page_bytes);
    _ = try a.alloc(u8, 37 * page_bytes);
    try testing.expectEqualSlices(u32, &.{ 62, 66, 1, 66, 37 }, h.memory.grows.items);
    // A known limit is never asked for more than it has.
    h.memory.limit = 1100;
    h.maximum_pages = 1100;
    try testing.expectError(error.OutOfMemory, a.alloc(u8, page_bytes));
    try testing.expectEqual(5, h.memory.grows.items.len);
}

test "a refused growth leaves the heap intact" {
    var h: TestHeap = .{ .memory = try .init(1, 40) };
    defer h.memory.deinit();
    const a = h.allocator();
    const first = try a.alloc(u8, 10 * page_bytes);
    const second = try a.alloc(u8, 10 * page_bytes);
    @memset(second, 0x5a);
    a.free(first);
    const pages = h.memory.size();
    const free = h.freeBytes();
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 40 * page_bytes));
    try testing.expectError(error.OutOfMemory, a.alloc(u8, std.math.maxInt(usize)));
    try testing.expect(!a.resize(second, 40 * page_bytes));
    try testing.expectEqual(pages, h.memory.size());
    try testing.expectEqual(free, h.freeBytes());
    try expectFreeList(&h);
    try testing.expect(std.mem.allEqual(u8, second, 0x5a));
    // Everything that fits is still served: the hole, then up to the limit.
    try testing.expectEqual(first.ptr, (try a.alloc(u8, 10 * page_bytes)).ptr);
    try testing.expect(a.resize(second, 29 * page_bytes));
    try testing.expectEqual(40, h.memory.size());
    try testing.expectEqual(0, h.freeBytes());
}

test "the heap stops one page below 4 GiB" {
    // The host would allow the last page; the heap must not ask for it.
    var h: TestHeap = .{ .memory = try .init(65536 - 40, 65536) };
    defer h.memory.deinit();
    const a = h.allocator();
    const large = try a.alloc(u8, 30 * page_bytes);
    // 9 pages remain below the limit, far less than the proportional step.
    var small: [9][]u8 = undefined;
    for (&small) |*block| block.* = try a.alloc(u8, page_bytes);
    try testing.expectEqual(65535, h.memory.size());
    try testing.expectError(error.OutOfMemory, a.alloc(u8, page_bytes));
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 1));
    try testing.expect(!a.resize(small[8], page_bytes + 1));
    for (h.memory.grows.items) |pages| try testing.expect(pages <= 39);
    a.free(large);
    for (small) |block| a.free(block);
    try testing.expectEqual(65536 - 40, h.free_runs);
    try testing.expectEqual(39, h.run(h.free_runs).pages);
    // The last usable page also serves slots.
    _ = try a.alloc(u8, 38 * page_bytes);
    for (0..2) |_| _ = try a.alloc(u8, page_bytes / 2);
    try testing.expectError(error.OutOfMemory, a.alloc(u8, page_bytes / 2));
}

test "oom_reclaim frees optional pages in place before returning OutOfMemory" {
    const State = struct {
        var target: *TestHeap = undefined;
        var optional_block: ?[]u8 = null;
        var calls: usize = 0;

        fn reclaim() bool {
            calls += 1;
            const block = optional_block orelse return false;
            optional_block = null;
            target.allocator().free(block);
            return true;
        }
    };

    var h: TestHeap = .{ .memory = try .init(1, 8) };
    defer h.memory.deinit();
    State.target = &h;
    State.calls = 0;
    h.oom_reclaim = State.reclaim;
    const a = h.allocator();

    State.optional_block = try a.alloc(u8, 3 * page_bytes);
    const pinned = try a.alloc(u8, 3 * page_bytes);
    defer a.free(pinned);

    // Only 1 page remains below limit 8; requesting 3 pages invokes oom_reclaim
    // and reuses the reclaimed 3-page run without growing memory past 7 pages.
    const big = try a.alloc(u8, 3 * page_bytes);
    defer a.free(big);
    try testing.expectEqual(@as(usize, 1), State.calls);
    try testing.expect(State.optional_block == null);
    try testing.expectEqual(@as(usize, 7), h.memory.size());

    // Without optional pages left, a second unfulfillable request returns OutOfMemory.
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 3 * page_bytes));
    try testing.expectEqual(@as(usize, 2), State.calls);
}

test "resize blocked by an adjacent block does not invoke oom_reclaim when headroom exists" {
    const State = struct {
        var calls: usize = 0;
        fn reclaim() bool {
            calls += 1;
            return false;
        }
    };

    var h: TestHeap = .{ .memory = try .init(1, 32) };
    defer h.memory.deinit();
    State.calls = 0;
    h.oom_reclaim = State.reclaim;
    const a = h.allocator();

    const first = try a.alloc(u8, page_bytes);
    const neighbor = try a.alloc(u8, page_bytes);
    defer a.free(neighbor);

    // Resizing `first` in place is blocked by `neighbor`, so resize returns
    // false and realloc moves to fresh tail pages without calling oom_reclaim.
    try testing.expect(!a.resize(first, 2 * page_bytes));
    try testing.expectEqual(@as(usize, 0), State.calls);
    const grown = try a.realloc(first, 2 * page_bytes);
    defer a.free(grown);
    try testing.expectEqual(@as(usize, 0), State.calls);
}

test "takePagesHigh packs optional runs at the tail so eviction coalesces cleanly" {
    var h: TestHeap = .{ .memory = try .init(1, 20) };
    defer h.memory.deinit();
    const high1 = h.takePagesHigh(1).?;
    const high2 = h.takePagesHigh(1).?;
    const low = h.takePages(3).?;
    try testing.expect(low < high2 and high2 < high1);
    h.releasePages(high1, 1);
    h.releasePages(high2, 1);
    try expectFreeList(&h);
    // All remaining pages above `low` form one contiguous free run.
    try testing.expectEqual(low + 3, h.free_runs);
    try testing.expectEqual(@as(u32, h.memory.size() - (low + 3)), h.run(h.free_runs).pages);
}
