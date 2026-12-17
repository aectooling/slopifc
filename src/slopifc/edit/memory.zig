//! Edit metadata size classes and shared exact-page allocations for edits,
//! transfers and streamed saves. Body pages never enter the size classes.
//! Keeping this allocator separate leaves immutable allocation policy unchanged
//! and makes reclamation's no-allocation headroom query exact and inspectable.
const std = @import("std");
pub const is_wasm = @import("builtin").target.cpu.arch == .wasm32;
pub const page: u64 = 65536;
pub var maximum_pages: u32 = 65535;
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
pub var requested_current: u64 = 0;
pub var requested_peak: u64 = 0;
pub var grow_calls: u64 = 0;
pub var grown_bytes: u64 = 0;
pub const Clock = *const fn () f64;
pub var bulk_clock: ?Clock = null;
pub var bulk_grow_ms: f64 = 0;
const reserve_step = 1024;
var bulk_step: u16 = 0;
// Free runs hold their own list nodes. Page indices and counts are u32 so
// their sum can represent the end of the final page in a 4 GiB memory.
const Run = struct { pages: u32, next: u32, planned: u32 = 0 };
var free_pages: u32 = 0;

fn pagePtr(first: u32) [*]u8 {
    return @ptrFromInt(@as(usize, first) * @as(usize, page));
}
fn run(first: u32) *Run {
    return @ptrCast(@alignCast(pagePtr(first)));
}
pub fn committedSlack() u64 {
    var pages: u64 = 0;
    var first = free_pages;
    while (first != 0) : (first = run(first).next) pages += run(first).pages;
    return pages * page;
}
pub fn setBulkBound(bytes: u64) void {
    bulk_step = @intCast(@min(reserve_step, @divCeil(bytes, page)));
}

fn returnRun(first: u32, pages: u32) void {
    var previous: u32 = 0;
    var link = &free_pages;
    while (link.* != 0 and link.* < first) {
        previous = link.*;
        link = &run(previous).next;
    }
    const following = link.*;
    std.debug.assert((previous == 0 or previous + run(previous).pages <= first) and
        (following == 0 or first + pages <= following));
    const merged: Run = if (following != 0 and first + pages == following)
        .{ .pages = pages + run(following).pages, .next = run(following).next }
    else
        .{ .pages = pages, .next = following };
    if (previous != 0 and previous + run(previous).pages == first) {
        run(previous).pages += merged.pages;
        run(previous).next = merged.next;
    } else {
        run(first).* = merged;
        link.* = first;
    }
}

pub fn releasePages(bytes: []u8) void {
    std.debug.assert(is_wasm and bytes.len != 0 and bytes.len % page == 0 and @intFromPtr(bytes.ptr) % page == 0);
    returnRun(@intCast(@intFromPtr(bytes.ptr) / page), @intCast(bytes.len / page));
}
// Test/measurement seams, never exported by the production ABI.
pub var fail_after: ?usize = null;
pub var allocation_calls: usize = 0;
pub var fail_grow_after: ?usize = null;
pub var grow_attempts: usize = 0;
const class_count = 29; // 8 .. 2^31 bytes
const small_class_count = 13;
const large_class_count = class_count - small_class_count;
var funded_large: std.StaticBitSet(large_class_count) = .empty;
var small_free_heads: [small_class_count]usize = @splat(0);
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

pub fn checkpoint(n: usize) bool {
    const call = allocation_calls;
    allocation_calls += 1;
    if (fail_after) |limit| if (call >= limit) {
        last_request = n;
        return false;
    };
    return true;
}
pub fn grow(bytes: usize) ?[*]u8 {
    const call = grow_attempts;
    grow_attempts += 1;
    if (fail_grow_after) |limit| if (call >= limit) {
        last_request = bytes;
        return null;
    };
    if (!is_wasm) unreachable;
    std.debug.assert(bytes != 0 and bytes % page == 0);
    const pages: u32 = @intCast(bytes / page);
    const current: u32 = @intCast(@wasmMemorySize(0));
    var link = &free_pages;
    var best: ?*u32 = null;
    var adjacent: u32 = 0;
    var tail: *u32 = undefined;
    while (link.* != 0) {
        const entry = run(link.*);
        if (entry.pages >= pages and (best == null or entry.pages < run(best.?.*).pages)) best = link;
        if (link.* + entry.pages == current) {
            adjacent = entry.pages;
            tail = link;
        }
        link = &entry.next;
    }
    if (best) |slot_ptr| {
        const first = slot_ptr.*;
        const entry = run(first).*;
        if (entry.pages == pages) {
            slot_ptr.* = entry.next;
        } else {
            const rest = first + pages;
            run(rest).* = .{ .pages = entry.pages - pages, .next = entry.next };
            slot_ptr.* = rest;
        }
        return pagePtr(first);
    }
    const available = maximum_pages -| current;
    const missing = pages - adjacent;
    if (missing > available) {
        last_request = bytes;
        return null;
    }
    const request = @max(missing, @min(bulk_step, available));
    const start = if (bulk_clock) |clock| clock() else 0;
    grow_calls += 1;
    var first = @wasmMemoryGrow(0, request);
    var committed = request;
    // A raw host may declare a lower limit than the SDK's configured limit.
    if (first == -1 and request != missing) {
        grow_calls += 1;
        first = @wasmMemoryGrow(0, missing);
        committed = missing;
    }
    if (bulk_clock) |clock| bulk_grow_ms += clock() - start;
    if (first == -1) {
        last_request = bytes;
        return null;
    }
    grown_bytes += @as(u64, committed) * page;
    const first_page = @as(u32, @intCast(first)) - adjacent;
    if (adjacent != 0) tail.* = 0;
    if (committed > missing) returnRun(first_page + pages, committed - missing);
    return pagePtr(first_page);
}
pub fn availableBytes() u64 {
    if (!is_wasm) return std.math.maxInt(u64);
    return (maximum_pages -| @as(u64, @wasmMemorySize(0))) * page + committedSlack();
}

/// Simulate best-fit page allocations without allocating or changing ownership.
/// Each free run has a scratch count initialized at the start of every plan.
pub const PagePlan = struct {
    current: u32,
    spent: u32 = 0,
    available_on_failure: ?u64 = null,

    pub fn init() ?PagePlan {
        const current: u32 = @intCast(@wasmMemorySize(0));
        if (free_pages == 0) return null;
        const first_run = run(free_pages);
        if (first_run.next == 0 and (free_pages + first_run.pages == current or current >= maximum_pages)) return null;
        var first = free_pages;
        while (first != 0) : (first = run(first).next) run(first).planned = run(first).pages;
        return .{ .current = current };
    }

    pub fn take(self: *PagePlan, bytes: usize) void {
        if (self.available_on_failure != null) return;
        std.debug.assert(bytes != 0 and bytes % page == 0);
        const pages: u32 = @intCast(bytes / page);
        var first = free_pages;
        var best: ?*Run = null;
        var adjacent: ?*Run = null;
        var largest: u32 = 0;
        while (first != 0) : (first = run(first).next) {
            const entry = run(first);
            if (entry.planned >= pages and (best == null or entry.planned < best.?.planned)) best = entry;
            if (first + entry.pages == self.current) adjacent = entry;
            largest = @max(largest, entry.planned);
        }
        if (best) |entry| {
            entry.planned -= pages;
        } else {
            const trailing = if (adjacent) |entry| entry.planned else 0;
            const headroom = maximum_pages -| self.current;
            const missing = pages - trailing;
            if (missing > headroom) {
                self.available_on_failure = @as(u64, self.spent + @max(largest, headroom + trailing)) * page;
                return;
            }
            if (adjacent) |entry| entry.planned = 0;
            self.current += missing;
        }
        self.spent += pages;
    }
};

fn pageCapacity(n: usize) ?usize {
    const page_bytes: usize = @intCast(page);
    const rounded = std.math.add(usize, n, page_bytes - 1) catch return null;
    return rounded / page_bytes * page_bytes;
}
fn allocPages(_: *anyopaque, n: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    if (!checkpoint(n)) return null;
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
    if (!checkpoint(n)) return null;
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
            next[c] = @intFromPtr(bytes);
        }
        const cursor = next[c];
        next[c] = if (bytesToPageEnd(cursor) == size) 0 else cursor + size;
        break :small @ptrFromInt(cursor);
    } else grow(size) orelse return null;
    if (c >= small_class_count) funded_large.set(c - small_class_count);
    requested_current += n;
    requested_peak = @max(requested_peak, requested_current);
    return ptr;
}
fn resize(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, _: usize) bool {
    // Growth uses alloc/copy/free, matching cost() even within a size class.
    if (n > bytes.len) return false;
    if (slot(n, alignment) != slot(bytes.len, alignment)) return false;
    requested_current -= bytes.len - n;
    return true;
}
fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ret: usize) ?[*]u8 {
    return if (resize(ctx, bytes, alignment, n, ret)) bytes.ptr else null;
}
fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, _: usize) void {
    const c = class(slot(bytes.len, alignment).?);
    @as(*usize, @ptrCast(@alignCast(bytes.ptr))).* = freeHead(c);
    setFreeHead(c, @intFromPtr(bytes.ptr));
    requested_current -= bytes.len;
}
pub const allocator: std.mem.Allocator = .{ .ptr = @ptrFromInt(1), .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

/// Fund cold edit metadata in one grow, including helper arena scratch and the
/// touched bitset. No requested allocation is retained. Already-funded large
/// classes need no second reservation when their block is in use by live edits.
fn largeClasses(rows: usize) [2]usize {
    const bitset = (rows + 31) / 32 * 4;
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
pub fn prepareForEdit(rows: usize) !void {
    if (!is_wasm) return;
    const size = prepareCost(rows);
    if (size == 0) return;
    const bytes = grow(size) orelse return error.OutOfMemory;
    var offset: usize = 0;
    for (0..next.len) |c| {
        if (next[c] != 0 or freeHead(c) != 0) continue;
        next[c] = @intFromPtr(bytes + offset);
        offset += page;
    }
    const classes = largeClasses(rows);
    for (classes, 0..) |c, i| {
        if (c < small_class_count or (i != 0 and c == classes[0]) or funded_large.isSet(c - small_class_count) or freeHead(c) != 0) continue;
        @as(*usize, @ptrCast(@alignCast(bytes + offset))).* = 0;
        setFreeHead(c, @intFromPtr(bytes + offset));
        funded_large.set(c - small_class_count);
        offset += @as(usize, 8) << @intCast(c);
    }
    std.debug.assert(offset == size);
}
