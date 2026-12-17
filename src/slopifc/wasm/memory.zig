//! Linear-memory offsets, allocation, scratch and error storage.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
const Status = @import("base_types.zig").Status;
const is_wasm = @import("base_types.zig").is_wasm;

// ---------------------------------------------------------------------------
// Addressable region
//
// Descriptor spans are `u32` byte offsets into linear memory, which on wasm32
// is the whole address space. Off wasm32 — the unit tests below — a pointer no
// longer fits in `u32`, so everything the ABI can hand out an offset to lives
// in one static region and offsets are measured from its base. The exported
// functions are then the same code on both targets rather than a wasm-only
// surface that never gets exercised by `zig build test`.
// ---------------------------------------------------------------------------

/// Host builds carve model memory out of this; wasm32 uses its own allocator.
const heap_size = if (is_wasm) 0 else 16 * 1024 * 1024;

const Statics = struct {
    /// Message for the most recent failing call.
    error_buf: [512]u8 = undefined,
    error_len: usize = 0,
    /// Out-parameter block for hosts that have nowhere else to write.
    scratch: [1024]u8 align(8) = undefined,
    heap: [heap_size]u8 align(16) = undefined,
};

pub var statics: Statics = .{};

pub var host_fba = std.heap.FixedBufferAllocator.init(&statics.heap);

pub const abi_allocator = if (is_wasm) tracked_allocator else host_fba.allocator();
const edit_memory = @import("../edit/memory.zig");
const child_allocator = std.heap.wasm_allocator;
fn trackedAlloc(_: *anyopaque, n: usize, a: std.mem.Alignment, r: usize) ?[*]u8 {
    if (!edit_memory.checkpoint(n)) return null;
    return child_allocator.rawAlloc(n, a, r) orelse {
        edit_memory.last_request = n;
        return null;
    };
}
fn trackedResize(_: *anyopaque, b: []u8, a: std.mem.Alignment, n: usize, r: usize) bool {
    return child_allocator.rawResize(b, a, n, r);
}
fn trackedRemap(_: *anyopaque, b: []u8, a: std.mem.Alignment, n: usize, r: usize) ?[*]u8 {
    return child_allocator.rawRemap(b, a, n, r);
}
fn trackedFree(_: *anyopaque, b: []u8, a: std.mem.Alignment, r: usize) void {
    child_allocator.rawFree(b, a, r);
}
const tracked_allocator: std.mem.Allocator = .{ .ptr = @ptrFromInt(1), .vtable = &.{ .alloc = trackedAlloc, .resize = trackedResize, .remap = trackedRemap, .free = trackedFree } };

pub const wasm_page_bytes: usize = 64 * 1024;

/// Edit transfers and value decoding share large pages with edit storage.
/// Sub-page requests keep the existing ABI heap and its small size classes.
pub const edit_allocator = if (is_wasm) edit_transfer_allocator else abi_allocator;

fn editBacking(n: usize) std.mem.Allocator {
    return if (n >= wasm_page_bytes) edit_memory.exactAllocator(abi_allocator) else abi_allocator;
}
fn editAlloc(_: *anyopaque, n: usize, a: std.mem.Alignment, r: usize) ?[*]u8 {
    return editBacking(n).rawAlloc(n, a, r);
}
fn editResize(_: *anyopaque, b: []u8, a: std.mem.Alignment, n: usize, r: usize) bool {
    if ((b.len >= wasm_page_bytes) != (n >= wasm_page_bytes)) return false;
    return editBacking(b.len).rawResize(b, a, n, r);
}
fn editRemap(_: *anyopaque, b: []u8, a: std.mem.Alignment, n: usize, r: usize) ?[*]u8 {
    if ((b.len >= wasm_page_bytes) != (n >= wasm_page_bytes)) return null;
    return editBacking(b.len).rawRemap(b, a, n, r);
}
fn editFree(_: *anyopaque, b: []u8, a: std.mem.Alignment, r: usize) void {
    editBacking(b.len).rawFree(b, a, r);
}
const edit_transfer_allocator: std.mem.Allocator = .{ .ptr = @ptrFromInt(1), .vtable = &.{
    .alloc = editAlloc,
    .resize = editResize,
    .remap = editRemap,
    .free = editFree,
} };

/// Source bytes are the dominant WASM allocation. `std.heap.wasm_allocator`
/// rounds large allocations to a power-of-two page count, so a 536 MiB source
/// consumes 1 GiB before indexing begins. Source storage instead grows linear
/// memory by the exact number of pages and lives until the instance is dropped.
pub var pending_exact_source: if (is_wasm) ?[]u8 else void = if (is_wasm) null else {};

pub fn allocSourceBytes(len: u32) ?[]u8 {
    if (!is_wasm) return abi_allocator.alloc(u8, len) catch null;
    if (pending_exact_source != null) return null;
    const pages = @divCeil(@as(usize, len), wasm_page_bytes);
    const page_index = @wasmMemoryGrow(0, pages);
    if (page_index == -1) {
        edit_memory.last_request = len;
        return null;
    }
    const ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(page_index)) * wasm_page_bytes);
    const source = ptr[0..len];
    pending_exact_source = source;
    return source;
}

pub fn releaseUnadoptedSource(source: []u8) void {
    if (!is_wasm) {
        abi_allocator.free(source);
        return;
    }
    if (pending_exact_source) |pending| {
        if (pending.ptr == source.ptr and pending.len == source.len) {
            pending_exact_source = null;
        }
    }
}

/// Address that offset 0 refers to. Zero on wasm32, where a pointer already is
/// a linear-memory offset.
inline fn memoryBase() usize {
    return if (is_wasm) 0 else @intFromPtr(&statics);
}

pub fn offsetOf(ptr: *const anyopaque) u32 {
    return @intCast(@intFromPtr(ptr) - memoryBase());
}

/// The address an ABI offset refers to. Only valid for offsets this module
/// produced.
pub fn addressOf(offset: u32) usize {
    return memoryBase() + offset;
}

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

pub fn setError(comptime fmt: []const u8, args: anytype) void {
    const written = std.fmt.bufPrint(&statics.error_buf, fmt, args) catch {
        statics.error_len = 0;
        return;
    };
    statics.error_len = written.len;
}

pub fn fail(status: Status, comptime fmt: []const u8, args: anytype) i32 {
    setError(fmt, args);
    return @backingInt(status);
}

pub fn outOfMemory() i32 {
    if (edit_memory.last_request == 0) return fail(.out_of_memory, "out of memory", .{});
    return fail(.out_of_memory, "out of memory; requested bytes: {d}", .{edit_memory.last_request});
}

pub fn outOfRange(index: u32, count: u32) i32 {
    return fail(.range, "entity index {d} is out of range for {d} entities", .{ index, count });
}

pub fn validateOutput(
    comptime T: type,
    ptr: *align(1) T,
    comptime error_text: []const u8,
) ?i32 {
    if (@intFromPtr(ptr) % @alignOf(T) == 0 and validSlice(T, ptr, 1)) {
        return null;
    }
    setError("{s}", .{error_text});
    return @backingInt(Status.invalid_argument);
}

/// Reject out-parameter pointers a host may have miscomputed.
pub fn misaligned(comptime T: type, ptr: anytype) bool {
    return @intFromPtr(ptr) % @alignOf(T) != 0 or
        !validSlice(T, ptr, 1);
}

pub fn validSlice(comptime T: type, ptr: anytype, count: u32) bool {
    if (!is_wasm) return true;
    return sliceWithinMemory(@intFromPtr(ptr), @as(u64, count) * @sizeOf(T), @wasmMemorySize(0));
}

/// Bounds check in u64: at the wasm32 maximum of 65536 pages the memory size
/// is 2^32 bytes, which wraps to 0 in a 32-bit `usize`.
fn sliceWithinMemory(start: u64, bytes: u64, memory_pages: u64) bool {
    const memory_len = memory_pages * wasm_page_bytes;
    return start <= memory_len and bytes <= memory_len - start;
}

pub fn borrowed(ptr: [*]const u8, len: u32) ?[]const u8 {
    if (len == 0 or !validSlice(u8, ptr, len)) return null;
    return ptr[0..len];
}

pub var wasm_pages_high_water: u32 = 0;

pub fn noteWasmPages() u32 {
    if (!is_wasm) return 0;
    const pages: u32 = @intCast(@wasmMemorySize(0));
    if (pages > wasm_pages_high_water) wasm_pages_high_water = pages;
    return pages;
}

pub fn saturatingU32(value: usize) u32 {
    return @intCast(@min(value, std.math.maxInt(u32)));
}
