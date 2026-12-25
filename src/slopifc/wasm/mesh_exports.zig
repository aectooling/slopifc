//! Additive v1 mesh transfer ABI. Raw columns are borrowed only for this call.
const std = @import("std");
const meshes = @import("../edit/meshes.zig");
const memory = @import("../edit/memory.zig");
const editing = @import("edit_exports.zig");
const mem = @import("memory.zig");
const models = @import("model.zig");
const types = @import("types.zig");
const transfer = memory.exactAllocator(mem.abi_allocator);
const timing_flag: u32 = 1 << 31;
/// Poll the host for cancellation between chunks (see `hostCancellation`).
pub const cancel_flag: u32 = 1 << 30;

const Request = extern struct {
    version: u32,
    width: u32,
    positions: types.Span,
    indices: types.Span,
    offsets: types.Span,
    closed: types.Span,
    ids: types.Span,
};
const Result = extern struct {
    first_id: u64,
    revision: u64,
    record_count: u32,
    reserved: u32 = 0,
    metrics: meshes.Metrics,
};

pub fn clock() f64 {
    if (!types.is_wasm) return 0;
    // Reuse the existing host callback so older raw instantiation code still
    // links the module. This reserved stream requests a timestamp in place.
    const emit = @extern(
        *const fn (u32, u32, u32) callconv(.c) i32,
        .{ .name = "slopifc_wasm_emit", .library_name = "env" },
    );
    var timestamp: f64 = 0;
    if (emit(std.math.maxInt(u32), mem.offsetOf(&timestamp), @sizeOf(f64)) != 0) return 0;
    return timestamp;
}
/// Host cancellation poll for the core builders. Like the clock, it reuses
/// the existing callback: reserved stream `maxInt(u32) - 1` asks the host to
/// write a u32 in place, nonzero to cancel. A host that does not know the
/// stream returns nonzero, which never cancels.
pub fn hostCancellation() @import("../edit/overlay.zig").EditOverlay.BulkCancellation {
    return .{ .context = &host_poll_context, .requested = hostCancelled };
}
const host_poll_context: u8 = 0;
fn hostCancelled(_: *const anyopaque) bool {
    if (!types.is_wasm) return false;
    const emit = @extern(
        *const fn (u32, u32, u32) callconv(.c) i32,
        .{ .name = "slopifc_wasm_emit", .library_name = "env" },
    );
    var requested: u32 = 0;
    if (emit(std.math.maxInt(u32) - 1, mem.offsetOf(&requested), @sizeOf(u32)) != 0) return false;
    return requested != 0;
}
pub fn input(comptime T: type, span: types.Span) ?[]T {
    if (span.ptr == 0 or span.len == 0 or span.ptr % @alignOf(T) != 0) return null;
    const ptr: [*]T = @ptrFromInt(mem.addressOf(span.ptr));
    if (!mem.validSlice(T, ptr, span.len)) return null;
    return ptr[0..span.len];
}

pub fn requireEditable(model: *const models.Model) !void {
    if (model.batch_iterator != null) return error.InvalidState;
    if (model.overlay) |overlay| {
        if (overlay.pending != null) return error.TransactionActive;
    }
}

pub fn requireBuilder(model: *const models.Model) !void {
    if (!editing.composing(model)) return requireEditable(model);
    if (model.batch_iterator != null) return error.InvalidState;
}

pub export fn slopifc_wasm_edit_mesh_input_alloc(handle: u32, count: u32, out: *align(1) u32) i32 {
    memory.last_request = 0;
    if (mem.misaligned(u32, out)) return invalidColumns();
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return status,
        .model => |m| m,
    };
    requireBuilder(model) catch |err| return editing.failure(err);
    if (count == 0 or count > std.math.maxInt(usize) / @sizeOf(u64)) return invalidColumns();
    const buffer = transfer.alloc(u64, count) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk transfer.alloc(u64, count) catch |retry_err| return editing.failure(retry_err);
        }
        return editing.failure(err);
    };
    out.* = mem.offsetOf(buffer.ptr);
    return types.ok;
}

pub export fn slopifc_wasm_edit_mesh_input_free(ptr: u32, count: u32) i32 {
    if (types.is_wasm and ptr % memory.page != 0) return invalidColumns();
    const buffer = input(u64, .{ .ptr = ptr, .len = count }) orelse return invalidColumns();
    transfer.free(buffer);
    return types.ok;
}

pub export fn slopifc_wasm_edit_triangle_meshes(handle: u32, request: *align(1) const Request, out: *align(1) Result) i32 {
    if (mem.misaligned(Request, request) or mem.misaligned(Result, out)) return invalidColumns();
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return status,
        .model => |m| m,
    };
    requireBuilder(model) catch |err| return editing.failure(err);
    const columns = request.*;
    if (columns.version != 1) return mem.fail(.abi_version, "mesh input version {d}", .{columns.version});
    const width = columns.width & ~(timing_flag | cancel_flag);
    const positions: meshes.Positions = switch (width) {
        4 => .{ .f32 = input(f32, columns.positions) orelse return invalidColumns() },
        8 => .{ .f64 = input(f64, columns.positions) orelse return invalidColumns() },
        else => return invalidColumns(),
    };
    const indices = input(u32, columns.indices) orelse return invalidColumns();
    const offsets = input(u32, columns.offsets) orelse return invalidColumns();
    const closed = input(u8, columns.closed) orelse return invalidColumns();
    // Flag bytes outside 0/1 are column refusals, as in the native adapter.
    for (closed, 0..) |flag, row| if (flag > 1)
        return mem.fail(.invalid_argument, "edit: InvalidColumns; request_index {d}; column closed", .{row});
    const ids = input(u64, columns.ids) orelse return invalidColumns();
    for ([_]struct { types.Span, u32 }{
        .{ columns.positions, width },
        .{ columns.indices, 4 },
        .{ columns.offsets, 4 },
        .{ columns.closed, 1 },
    }) |column| {
        const first = @as(u64, column[0].ptr);
        const end = first + @as(u64, column[0].len) * column[1];
        const ids_start = @as(u64, columns.ids.ptr);
        const ids_end = ids_start + @as(u64, columns.ids.len) * 8;
        if (ids_start < end and first < ids_end) return invalidColumns();
    }
    const out_start = @as(u64, mem.offsetOf(out));
    if (out_start < @as(u64, columns.ids.ptr) + @as(u64, columns.ids.len) * 8 and
        @as(u64, columns.ids.ptr) < out_start + @sizeOf(Result)) return invalidColumns();

    const before_grows = memory.growCalls();
    const before_grow_ms = memory.bulk_grow_ms;
    memory.bulk_clock = if (types.is_wasm and columns.width & timing_flag != 0) clock else null;
    defer memory.bulk_clock = null;
    const now = memory.bulk_clock;
    const is_composing = editing.composing(model);
    const can_retry = !is_composing or model.pendingIsEmpty();
    const id_mark: @import("../edit/overlay.zig").EditOverlay.IdCursor = if (model.overlay) |o| o.idCursor() else .{ .next = 0, .first = null, .exhausted = false };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        const bookkeeping = if (now) |read| read() else 0;
        const status = editing.beginBuilder(handle, model);
        if (status != types.ok) return status;
        const setup_ms = if (now) |read| read() - bookkeeping else 0;
        var metrics: meshes.Metrics = .{};
        if (columns.width & cancel_flag != 0) model.overlay.?.bulk_cancellation = hostCancellation();
        const staged = meshes.stage(model.overlay.?, model.editBase(), .{
            .positions = positions,
            .indices = indices,
            .offsets = offsets,
            .closed = closed,
        }, ids, &metrics, memory.bulk_clock);
        model.overlay.?.bulk_cancellation = null;
        staged catch |err| {
            model.abortTransaction();
            if (err == error.OutOfMemory and attempt == 0 and can_retry and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| {
                    o.restoreIdCursor(id_mark);
                    if (is_composing) {
                        o.begin() catch return editing.failure(error.OutOfMemory);
                        o.composeBuilders();
                    }
                }
                continue;
            }
            return editing.failure(err);
        };
        metrics.bookkeeping_ms += setup_ms;
        const commit = if (now) |read| read() else 0;
        const summary = editing.finishBuilder(model) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and can_retry and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| {
                    o.restoreIdCursor(id_mark);
                    if (is_composing) {
                        o.begin() catch return editing.failure(error.OutOfMemory);
                        o.composeBuilders();
                    }
                }
                continue;
            }
            return editing.failure(err);
        };
        metrics.commit_ms = if (now) |read| read() - commit else 0;
        metrics.grow_calls = memory.growCalls() - before_grows;
        metrics.grow_ms = memory.bulk_grow_ms - before_grow_ms;
        metrics.committed_slack = memory.committedSlack();
        metrics.committed_bytes = @as(u64, mem.noteWasmPages()) * memory.page;
        const range = summary.created_range.?;
        out.* = .{ .first_id = range.first, .revision = summary.revision, .record_count = range.count, .metrics = metrics };
        return types.ok;
    }
}

fn invalidColumns() i32 {
    return editing.failure(error.InvalidMeshColumns);
}
