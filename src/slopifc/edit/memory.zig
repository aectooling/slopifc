//! Edit metadata size classes over the shared page heap, plus whole-page
//! allocations for edits, transfers and streamed saves. Body pages never enter
//! the size classes. Keeping metadata in its own classes makes reclamation's
//! no-allocation headroom query exact and inspectable.
const std = @import("std");
const page_heap = @import("../wasm/page_heap.zig");
pub const is_wasm = @import("builtin").target.cpu.arch == .wasm32;
pub const page: u64 = page_heap.page_bytes;
const page_alignment: std.mem.Alignment = .fromByteUnits(page_heap.page_bytes);
pub var last_request: usize = 0;
/// Non-allocation resource/size limits have no failed allocation request.
/// WASM failure diagnostic. Native owners report errors per operation and
/// never write this instance-wide value, so independent owners cannot race.
pub inline fn noteRequest(bytes: usize) void {
    if (is_wasm) last_request = bytes;
}
pub fn unknownOutOfMemory() error{OutOfMemory} {
    if (is_wasm) last_request = 0;
    return error.OutOfMemory;
}
pub const Clock = *const fn () f64;
pub var bulk_clock: ?Clock = null;
pub var bulk_grow_ms: f64 = 0;

/// The declared maximum of the instance's memory, which WASM cannot inspect.
pub fn setMaximumPages(pages: u32) void {
    page_heap.heap.maximum_pages = @min(pages, 65535);
}
pub fn growCalls() u64 {
    return if (is_wasm) page_heap.heap.grow_calls else 0;
}
pub fn committedSlack() u64 {
    return if (is_wasm) page_heap.heap.freeBytes() else 0;
}
/// Reserve a bulk edit of known size in few steps.
pub fn setBulkBound(bytes: u64) void {
    page_heap.heap.bulk_step = @intCast(@min(1024, @divCeil(bytes, page)));
}

pub fn releasePages(bytes: []u8) void {
    std.debug.assert(is_wasm and bytes.len != 0 and bytes.len % page == 0 and @intFromPtr(bytes.ptr) % page == 0);
    page_heap.allocator.rawFree(bytes, page_alignment, 0);
}
const class_count = 29; // 8 .. 2^31 bytes
const small_class_count = 13;
const large_class_count = class_count - small_class_count;
var funded_large: std.StaticBitSet(large_class_count) = .empty;
var small_multi_page: std.StaticBitSet(small_class_count) = .empty;
var small_free_heads: [small_class_count]usize = @splat(0);
var small_single_page: [small_class_count]usize = @splat(0);
var small_live: [small_class_count]usize = @splat(0);
// Large slots are page-aligned, so a u16 page index can address every head
// through the final wasm32 page. Page zero is reserved as the empty sentinel.
var large_free_heads: [large_class_count]u16 = @splat(0);
// Each small-class tail ends at a page boundary. Its cursor alone tracks
// the remaining slots, with zero for an empty tail.
var next: [small_class_count]usize = @splat(0); // 8 .. 32768 bytes

fn freeHead(c: usize) usize {
    return if (c < small_class_count) small_free_heads[c] else @as(usize, large_free_heads[c - small_class_count]) * @as(usize, page);
}
fn setFreeHead(c: usize, address: usize) void {
    if (c < small_class_count) {
        small_free_heads[c] = address;
    } else {
        std.debug.assert(address % page == 0);
        large_free_heads[c - small_class_count] = @intCast(address / page);
    }
}

fn bytesToPageEnd(address: usize) usize {
    return @as(usize, page) - address % @as(usize, page);
}

pub fn grow(bytes: usize) ?[*]u8 {
    if (!is_wasm) unreachable;
    std.debug.assert(bytes != 0 and bytes % page == 0);
    const start = if (bulk_clock) |clock| clock() else 0;
    const pages = page_heap.allocator.rawAlloc(bytes, page_alignment, 0);
    if (bulk_clock) |clock| bulk_grow_ms += clock() - start;
    if (pages == null) last_request = bytes;
    return pages;
}
pub fn growHigh(bytes: usize) ?[*]u8 {
    if (!is_wasm) unreachable;
    std.debug.assert(bytes != 0 and bytes % page == 0);
    const start = if (bulk_clock) |clock| clock() else 0;
    const first = page_heap.heap.takePagesHigh(@intCast(bytes / page)) orelse {
        if (bulk_clock) |clock| bulk_grow_ms += clock() - start;
        last_request = bytes;
        return null;
    };
    if (bulk_clock) |clock| bulk_grow_ms += clock() - start;
    return @ptrFromInt(page_heap.heap.memory.address(first));
}
pub fn availableBytes() u64 {
    if (!is_wasm) return std.math.maxInt(u64);
    return @as(u64, page_heap.heap.headroom()) * page + committedSlack();
}

/// Simulate the heap's page allocations without allocating: best fit among
/// the holes, then the end of memory with everything it can still grow by.
/// Each hole has a scratch count initialized at the start of every plan.
pub const PagePlan = struct {
    /// Pages left at the end of memory, committed or not.
    tail: u32,
    spent: u32 = 0,
    available_on_failure: ?u64 = null,

    pub fn init() ?PagePlan {
        const heap = page_heap.heap;
        const end = heap.memory.size();
        var plan: PagePlan = .{ .tail = heap.headroom() };
        var holes = false;
        var first = heap.free_runs;
        while (first != 0) : (first = heap.run(first).next) {
            const entry = heap.run(first);
            if (first + entry.pages == end) {
                entry.planned = 0;
                plan.tail += entry.pages;
            } else {
                entry.planned = entry.pages;
                holes = true;
            }
        }
        // Without holes all free pages are contiguous and a sum is exact.
        return if (holes) plan else null;
    }

    pub fn take(self: *PagePlan, bytes: usize) void {
        if (!is_wasm) unreachable;
        if (self.available_on_failure != null) return;
        std.debug.assert(bytes != 0 and bytes % page == 0);
        const pages: u32 = @intCast(bytes / page);
        const heap = page_heap.heap;
        var best: ?*u32 = null;
        var largest = self.tail;
        var first = heap.free_runs;
        while (first != 0) : (first = heap.run(first).next) {
            const planned = &heap.run(first).planned;
            if (planned.* >= pages and (best == null or planned.* < best.?.*)) best = planned;
            largest = @max(largest, planned.*);
        }
        const source = best orelse if (self.tail >= pages) &self.tail else {
            self.available_on_failure = @as(u64, self.spent + largest) * page;
            return;
        };
        source.* -= pages;
        self.spent += pages;
    }
};

fn pageCapacity(n: usize) ?usize {
    const page_bytes: usize = @intCast(page);
    const rounded = std.math.add(usize, n, page_bytes - 1) catch return null;
    return rounded / page_bytes * page_bytes;
}
fn allocPages(_: *anyopaque, n: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const bytes = pageCapacity(n) orelse {
        last_request = n;
        return null;
    };
    std.debug.assert(alignment.toByteUnits() <= page);
    return grow(bytes) orelse {
        last_request = n;
        return null;
    };
}
fn freePages(_: *anyopaque, bytes: []u8, _: std.mem.Alignment, _: usize) void {
    releasePages(bytes.ptr[0..pageCapacity(bytes.len).?]);
}
const page_allocator: std.mem.Allocator = .{ .ptr = @ptrFromInt(1), .vtable = &.{
    .alloc = allocPages,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = freePages,
} };
pub fn exactAllocator(native: std.mem.Allocator) std.mem.Allocator {
    return if (is_wasm) page_allocator else native;
}
fn slot(n: usize, alignment: std.mem.Alignment) ?usize {
    return std.math.ceilPowerOfTwo(usize, @max(n, alignment.toByteUnits(), 8)) catch null;
}
fn class(size: usize) usize {
    return std.math.log2_int(usize, size) - 3;
}
pub const Request = struct { bytes: usize, alignment: std.mem.Alignment, replaced_bytes: usize = 0 };
pub const Cost = struct { needed: u64 = 0, reused: u64 = 0 };
/// Simulate the exact allocation sequence by advancing private list cursors.
pub fn cost(requests: []const Request) Cost {
    return costWithPages(requests, null);
}
pub fn costWithPages(requests: []const Request, pages: ?*PagePlan) Cost {
    var heads: [class_count]usize = undefined;
    for (&heads, 0..) |*head, c| head.* = freeHead(c);
    var tails: [next.len]usize = undefined;
    for (next, 0..) |address, c| {
        tails[c] = if (address != 0) bytesToPageEnd(address) / (@as(usize, 8) << @intCast(c)) else 0;
    }
    var fresh_tails: [small_class_count]u64 = @splat(0);
    var released: [class_count]usize = @splat(0);
    var result: Cost = .{};
    for (requests) |request| {
        if (request.bytes == 0) continue;
        const size = slot(request.bytes, request.alignment) orelse return .{ .needed = std.math.maxInt(u64) };
        const c = class(size);
        if (released[c] != 0 or heads[c] != 0) {
            if (released[c] != 0) released[c] -= 1 else heads[c] = nextFree(heads[c]);
            result.needed += size;
            result.reused += size;
        } else if (size < page) {
            if (tails[c] != 0) {
                tails[c] -= 1;
                result.needed += size;
                result.reused += size;
            } else if (fresh_tails[c] != 0) {
                fresh_tails[c] -= 1;
            } else {
                result.needed += page;
                fresh_tails[c] = page / size - 1;
                if (pages) |plan| plan.take(@intCast(page));
            }
        } else {
            result.needed += size;
            if (pages) |plan| plan.take(size);
        }
        if (request.replaced_bytes != 0) released[class(slot(request.replaced_bytes, request.alignment).?)] += 1;
    }
    return result;
}
fn nextFree(address: usize) usize {
    return @as(*const usize, @ptrFromInt(address)).*;
}
fn alloc(_: *anyopaque, n: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const size = slot(n, alignment) orelse {
        last_request = 0;
        return null;
    };
    const c = class(size);
    const address = freeHead(c);
    const ptr: [*]u8 = if (address != 0) reuse: {
        setFreeHead(c, nextFree(address));
        break :reuse @ptrFromInt(address);
    } else if (size < page) small: {
        if (next[c] == 0) {
            const bytes = grow(@intCast(page)) orelse return null;
            if (!small_multi_page.isSet(c)) {
                if (small_single_page[c] == 0) {
                    small_single_page[c] = @intFromPtr(bytes);
                } else {
                    small_single_page[c] = 0;
                    small_multi_page.set(c);
                }
            }
            next[c] = @intFromPtr(bytes);
        }
        const cursor = next[c];
        next[c] = if (bytesToPageEnd(cursor) == size) 0 else cursor + size;
        break :small @ptrFromInt(cursor);
    } else grow(size) orelse return null;
    if (c < small_class_count) small_live[c] += 1 else funded_large.set(c - small_class_count);
    return ptr;
}
fn resize(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, _: usize) bool {
    // Growth uses alloc/copy/free, matching cost() even within a size class.
    if (n > bytes.len) return false;
    return slot(n, alignment) == slot(bytes.len, alignment);
}
fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ret: usize) ?[*]u8 {
    return if (resize(ctx, bytes, alignment, n, ret)) bytes.ptr else null;
}
fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, _: usize) void {
    const c = class(slot(bytes.len, alignment).?);
    if (c < small_class_count) {
        std.debug.assert(small_live[c] != 0);
        small_live[c] -= 1;
    }
    @as(*usize, @ptrCast(@alignCast(bytes.ptr))).* = freeHead(c);
    setFreeHead(c, @intFromPtr(bytes.ptr));
}
pub const allocator: std.mem.Allocator = .{ .ptr = @ptrFromInt(1), .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

/// Fund cold edit metadata in one grow, including helper arena scratch and the
/// touched bitset. No requested allocation is retained. Already-funded large
/// classes need no second reservation when their block is in use by live edits.
fn largeClasses(rows: usize) [2]usize {
    const bitset = @divCeil(rows, 32) * 4;
    const size = slot(bitset, .of(u32)) orelse return .{ 13, 28 };
    return .{ 13, class(size) };
}
pub fn prepareCost(rows: usize) usize {
    if (!is_wasm) return 0;
    var bytes: usize = 0;
    for (0..next.len) |c| if (next[c] == 0 and freeHead(c) == 0) {
        bytes += page;
    };
    const classes = largeClasses(rows);
    for (classes, 0..) |c, i| {
        if (c < small_class_count or (i != 0 and c == classes[0]) or funded_large.isSet(c - small_class_count) or freeHead(c) != 0) continue;
        bytes += @as(usize, 8) << @intCast(c);
    }
    return bytes;
}
var reference_index_borrows: u32 = 0;

/// RAII borrow pin preventing WASM page-heap OOM reclamation from freeing a
/// reference index while a stack frame holds a pointer or slice into it (or
/// while one is being built). Compiled away on native targets.
pub const ReferenceIndexBorrow = struct {
    pub fn release(_: ReferenceIndexBorrow) void {
        if (is_wasm) {
            std.debug.assert(reference_index_borrows != 0);
            reference_index_borrows -= 1;
        }
    }
};

pub fn borrowReferenceIndex() ReferenceIndexBorrow {
    if (is_wasm) reference_index_borrows += 1;
    return .{};
}

pub fn referenceIndexBorrowed() bool {
    return is_wasm and reference_index_borrows != 0;
}

/// Return untouched pre-funded small-class pages and free large-class runs
/// back to the shared WASM page heap so general allocations (such as
/// `editSchema`) and tight-memory retries can reuse them. Never touches any
/// page that holds a live allocation.
pub fn reclaimUnusedPages() bool {
    if (!is_wasm) return false;
    var reclaimed = false;
    for (0..next.len) |c| {
        if (small_live[c] == 0 and small_single_page[c] != 0) {
            const addr = small_single_page[c];
            small_single_page[c] = 0;
            small_free_heads[c] = 0;
            next[c] = 0;
            releasePages(@as([*]u8, @ptrFromInt(addr))[0..@intCast(page)]);
            reclaimed = true;
            continue;
        }
        const addr = next[c];
        if (addr != 0 and addr % page == 0) {
            next[c] = 0;
            if (small_single_page[c] == addr) small_single_page[c] = 0;
            releasePages(@as([*]u8, @ptrFromInt(addr))[0..@intCast(page)]);
            reclaimed = true;
        }
    }
    for (small_class_count..class_count) |c| {
        const size: usize = @as(usize, 8) << @intCast(c);
        var released_any = false;
        while (freeHead(c) != 0) {
            const addr = freeHead(c);
            setFreeHead(c, nextFree(addr));
            releasePages(@as([*]u8, @ptrFromInt(addr))[0..size]);
            released_any = true;
            reclaimed = true;
        }
        if (released_any) funded_large.unset(c - small_class_count);
    }
    return reclaimed;
}

/// Pre-commit cold edit metadata pages in one grow and return them to the
/// shared page heap as one contiguous free run so subsequent edits allocate
/// only the size classes they actually touch contiguously without creating
/// checkerboard page fragmentation across untouched classes.
pub fn prepareForEdit(rows: usize) !void {
    if (!is_wasm) return;
    const size = prepareCost(rows);
    if (size == 0) return;
    const bytes = grow(size) orelse return error.OutOfMemory;
    releasePages(bytes[0..size]);
}
