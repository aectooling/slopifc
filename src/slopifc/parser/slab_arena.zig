//! Arena for a parsed file: a few huge columns next to millions of small lists.
//!
//! `std.heap.ArenaAllocator` sizes each new node at 1.5x (previous node +
//! request), so one small list after a 250 MB column asks for a node of
//! hundreds of MB. Here small requests share fixed-size slabs, and a large one
//! gets a block of exactly its own size that is returned when it is freed.
//! Not thread-safe.
const std = @import("std");
const Alignment = std.mem.Alignment;
const SlabArena = @This();

const slab_bytes = 1 << 20;
const large_bytes = slab_bytes / 4;
const block_align: Alignment = .@"16";
/// At the start of its slab, or in a slab for a large block.
const Node = struct { next: ?*Node, bytes: []u8 };

child: std.mem.Allocator,
slabs: ?*Node = null,
large: ?*Node = null,
/// Unused part of the newest slab.
cursor: usize = 0,
limit: usize = 0,

pub fn init(child: std.mem.Allocator) SlabArena {
    return .{ .child = child };
}

pub fn deinit(self: SlabArena) void {
    // Slabs hold the large blocks' nodes, so they go last.
    for ([_]?*Node{ self.large, self.slabs }) |head| {
        var next = head;
        while (next) |node| {
            next = node.next;
            self.child.rawFree(node.bytes, block_align, @returnAddress());
        }
    }
}

pub fn allocator(self: *SlabArena) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

fn allocSmall(self: *SlabArena, n: usize, alignment: Alignment) ?[*]u8 {
    var at = alignment.forward(self.cursor);
    // Not `at + n`: on wasm32 a slab can sit against the 4 GiB end.
    if (n > self.limit -| at) {
        const slab = self.child.rawAlloc(slab_bytes, block_align, @returnAddress()) orelse return null;
        const node: *Node = @ptrCast(@alignCast(slab));
        node.* = .{ .next = self.slabs, .bytes = slab[0..slab_bytes] };
        self.slabs = node;
        self.limit = @intFromPtr(slab) + slab_bytes;
        at = alignment.forward(@intFromPtr(slab) + @sizeOf(Node));
    }
    self.cursor = at + n;
    return @ptrFromInt(at);
}

fn alloc(context: *anyopaque, n: usize, alignment: Alignment, ret: usize) ?[*]u8 {
    const self: *SlabArena = @ptrCast(@alignCast(context));
    std.debug.assert(alignment.compare(.lte, block_align));
    if (n < large_bytes) return self.allocSmall(n, alignment);
    const node: *Node = @ptrCast(@alignCast(self.allocSmall(@sizeOf(Node), .of(Node)) orelse return null));
    const block = self.child.rawAlloc(n, block_align, ret) orelse return null;
    node.* = .{ .next = self.large, .bytes = block[0..n] };
    self.large = node;
    return block;
}

/// The link to a large block's node. A file has about a dozen of them.
fn findLarge(self: *SlabArena, ptr: [*]u8) *?*Node {
    var link = &self.large;
    while (link.*.?.bytes.ptr != ptr) link = &link.*.?.next;
    return link;
}

fn resize(context: *anyopaque, memory: []u8, _: Alignment, n: usize, ret: usize) bool {
    const self: *SlabArena = @ptrCast(@alignCast(context));
    if ((memory.len >= large_bytes) != (n >= large_bytes)) return false;
    if (memory.len >= large_bytes) {
        const node = self.findLarge(memory.ptr).*.?;
        if (!self.child.rawResize(memory, block_align, n, ret)) return false;
        node.bytes.len = n;
        return true;
    }
    const start = @intFromPtr(memory.ptr);
    if (start + memory.len != self.cursor) return n <= memory.len;
    if (n > self.limit - start) return false;
    self.cursor = start + n;
    return true;
}

fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, n: usize, ret: usize) ?[*]u8 {
    return if (resize(context, memory, alignment, n, ret)) memory.ptr else null;
}

/// Large blocks return at once, so a column that moved leaves no copy behind.
fn free(context: *anyopaque, memory: []u8, _: Alignment, ret: usize) void {
    const self: *SlabArena = @ptrCast(@alignCast(context));
    if (memory.len >= large_bytes) {
        const link = self.findLarge(memory.ptr);
        link.* = link.*.?.next;
        self.child.rawFree(memory, block_align, ret);
    } else if (@intFromPtr(memory.ptr) + memory.len == self.cursor) {
        self.cursor = @intFromPtr(memory.ptr);
    }
}

const testing = std.testing;

test "random use keeps blocks apart and deinit returns everything" {
    // The testing allocator reports leaks, wrong lengths and double frees.
    var arena: SlabArena = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Block = struct { bytes: []u8, alignment: Alignment, fill: u8 };
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    for (0..2000) |_| {
        const n = @max(1, random.uintLessThan(usize, 3 * large_bytes) >> random.uintLessThan(u5, 16));
        if (blocks.items.len == 0 or random.uintLessThan(u8, 10) < 5) {
            const alignment: Alignment = @fromBackingInt(random.uintAtMost(u3, 4));
            const ptr = a.rawAlloc(n, alignment, 0) orelse return error.OutOfMemory;
            try testing.expect(alignment.check(@intFromPtr(ptr)));
            const block: Block = .{ .bytes = ptr[0..n], .alignment = alignment, .fill = random.int(u8) };
            @memset(block.bytes, block.fill);
            try blocks.append(testing.allocator, block);
            continue;
        }
        // Often the newest block, which can move the slab cursor.
        const index = if (random.boolean()) blocks.items.len - 1 else random.uintLessThan(usize, blocks.items.len);
        const block = &blocks.items[index];
        try testing.expect(std.mem.allEqual(u8, block.bytes, block.fill));
        if (random.boolean()) {
            a.rawFree(block.bytes, block.alignment, 0);
            _ = blocks.orderedRemove(index);
        } else if (a.rawResize(block.bytes, block.alignment, n, 0)) {
            block.bytes = block.bytes.ptr[0..n];
            @memset(block.bytes, block.fill);
        }
    }
    for (blocks.items) |block| try testing.expect(std.mem.allEqual(u8, block.bytes, block.fill));
}

test "a small request after a huge column costs one slab" {
    var counted: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var arena: SlabArena = .init(counted.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const column = try a.alloc(u8, 16 * slab_bytes);
    _ = try a.alloc(u64, 100);
    try testing.expectEqual(17 * slab_bytes, counted.allocated_bytes);
    a.free(column);
    try testing.expectEqual(16 * slab_bytes, counted.freed_bytes);
}

test "a request past the end of the address space is refused" {
    const end = std.math.maxInt(usize);
    var arena: SlabArena = .{ .child = testing.failing_allocator, .cursor = end - 127, .limit = end - 15 };
    const a = arena.allocator();
    const last = a.rawAlloc(16, .@"16", 0).?;
    try testing.expect(!a.rawResize(last[0..16], .@"16", 200, 0));
    try testing.expectEqual(null, a.rawAlloc(200, .@"16", 0));
    try testing.expectEqual(end - 111, @intFromPtr(a.rawAlloc(96, .@"16", 0).?));
}

test "a refused block leaves the arena usable" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
    var arena: SlabArena = .init(failing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const small = try a.dupe(u8, "kept");
    try testing.expectError(error.OutOfMemory, a.alloc(u8, slab_bytes));
    failing.fail_index = std.math.maxInt(usize);
    const block = try a.alloc(u8, slab_bytes);
    @memset(block, 1);
    try testing.expectEqualStrings("kept", small);
}
