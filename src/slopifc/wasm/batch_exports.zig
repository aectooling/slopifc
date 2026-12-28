//! Owned batch and report registries and their exports.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
const geometry_report = @import("../geometry_report.zig");
const batches = @import("../geometry_batches.zig");
const BatchOptionsV1 = @import("types.zig").BatchOptionsV1;
const RenderDescriptor = @import("types.zig").RenderDescriptor;
const Span = @import("types.zig").Span;
const abi_allocator = @import("memory.zig").abi_allocator;
const abi_version = @import("types.zig").abi_version;
const fail = @import("memory.zig").fail;
const offsetOf = @import("memory.zig").offsetOf;
const ok = @import("types.zig").ok;
const outOfMemory = @import("memory.zig").outOfMemory;
const render_feature_chunk_counts = @import("types.zig").render_feature_chunk_counts;
const requireBaseModel = @import("model.zig").requireBaseModel;
const requireModel = @import("model.zig").requireModel;
const unreadableRecord = @import("model.zig").unreadableRecord;
const validSlice = @import("memory.zig").validSlice;
const validateOutput = @import("memory.zig").validateOutput;
const BatchEntry = struct { id: u32, batch: *batches.Batch };

pub var batch_handles: std.ArrayList(BatchEntry) = .empty;

var next_batch_id: u64 = 1;

fn releaseEmptyBatchRegistry() void {
    if (batch_handles.items.len == 0) {
        batch_handles.deinit(abi_allocator);
        batch_handles = .empty;
    }
}

fn batchFailure(err: anyerror) i32 {
    return fail(switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.InvalidOptions => .invalid_argument,
        error.InvalidState, error.IteratorActive, error.IteratorClosed => .invalid_state,
        else => .geometry,
    }, "batch operation failed: {s}", .{@errorName(err)});
}

pub export fn slopifc_wasm_begin_batches(handle: u32, flags: u32, ids: ?[*]align(1) const u64, count: u32, target_bytes: u32) i32 {
    const model = switch (requireBaseModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (target_bytes == 0 or (ids == null and count != 0)) return fail(.invalid_argument, "invalid batch arguments", .{});
    const selected: ?[]const u64 = if (ids) |ptr| blk: {
        if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count)) return fail(.invalid_argument, "invalid selected IDs", .{});
        break :blk @alignCast(ptr[0..count]);
    } else null;
    model.beginBatches(flags, selected, .{ .target_bytes = target_bytes }) catch |err| return if (err == error.UnreadableRecord) unreadableRecord(model.projection_file.?) else batchFailure(err);
    return ok;
}

pub export fn slopifc_wasm_next_batch(handle: u32, out: *align(1) u32) i32 {
    if (validateOutput(u32, out, "invalid batch output")) |s| return s;
    out.* = 0;
    const model = switch (requireBaseModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (next_batch_id > std.math.maxInt(u32)) return fail(.range, "batch handles exhausted", .{});
    batch_handles.ensureUnusedCapacity(abi_allocator, 1) catch |err| return batchFailure(err);
    const batch = model.nextBatch() catch |err| {
        releaseEmptyBatchRegistry();
        return batchFailure(err);
    };
    if (batch) |value| {
        const id: u32 = @intCast(next_batch_id);
        next_batch_id += 1;
        batch_handles.appendAssumeCapacity(.{ .id = id, .batch = value });
        out.* = id;
    }
    releaseEmptyBatchRegistry();
    return ok;
}

export fn slopifc_wasm_close_batch_iterator(handle: u32) i32 {
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    model.closeBatchIterator();
    return ok;
}

pub export fn slopifc_wasm_close_batch(handle: u32) i32 {
    for (batch_handles.items, 0..) |entry, i| {
        if (entry.id == handle) {
            entry.batch.destroy();
            _ = batch_handles.swapRemove(i);
            releaseEmptyBatchRegistry();
            return ok;
        }
    }
    return ok; // close follows the existing idempotent model-close contract
}

/// Batch descriptors use the existing WASM render layout; chunk tables are
/// obtained with batch_chunk rather than exposing native pointer/u64 spans.
export fn slopifc_wasm_batch_descriptor_version() u32 {
    return abi_version;
}

export fn slopifc_wasm_batch_descriptor_size() u32 {
    return @sizeOf(RenderDescriptor);
}

export fn slopifc_wasm_batch_descriptor(handle: u32, out: *align(1) RenderDescriptor) i32 {
    if (validateOutput(RenderDescriptor, out, "invalid batch descriptor output")) |s| return s;
    out.* = .{};
    for (batch_handles.items) |entry| {
        if (entry.id != handle) continue;
        const source = entry.batch.result.render;
        var result: RenderDescriptor = .{};
        inline for (@typeInfo(RenderDescriptor).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "abi_version") and !std.mem.eql(u8, name, "descriptor_size") and !std.mem.eql(u8, name, "vertex_data") and !std.mem.eql(u8, name, "indices") and !std.mem.eql(u8, name, "vertex_chunks") and !std.mem.eql(u8, name, "index_chunks")) {
                if (comptime @TypeOf(@field(result, name)) == Span) {
                    const span = @field(source, name);
                    @field(result, name) = .{ .ptr = if (span.ptr) |p| offsetOf(p) else 0, .len = std.math.cast(u32, span.len) orelse return fail(.range, "batch span too large", .{}) };
                } else @field(result, name) = @field(source, name);
            }
        }
        // Lengths identify the number of separately queried chunks. The native
        // span tables have a different layout and must not be exposed directly.
        result.feature_flags |= render_feature_chunk_counts;
        result.vertex_chunks.len = std.math.cast(u32, source.vertex_chunks.len) orelse return fail(.range, "too many vertex chunks", .{});
        result.index_chunks.len = std.math.cast(u32, source.index_chunks.len) orelse return fail(.range, "too many index chunks", .{});
        out.* = result;
        return ok;
    }
    return fail(.invalid_handle, "invalid batch handle", .{});
}

/// kind 0 selects vertex floats, kind 1 selects index u32 values.
export fn slopifc_wasm_batch_chunk(handle: u32, kind: u32, index: u32, out: *align(1) Span) i32 {
    if (validateOutput(Span, out, "invalid batch chunk output")) |s| return s;
    out.* = .{};
    for (batch_handles.items) |entry| {
        if (entry.id != handle) continue;
        const storage = &entry.batch.result.render_storage;
        const spans = switch (kind) {
            0 => storage.vertex_chunks.spans,
            1 => storage.index_chunks.spans,
            else => return fail(.invalid_argument, "invalid chunk kind", .{}),
        };
        if (index >= spans.len) return fail(.range, "invalid chunk index", .{});
        const span = spans[index];
        out.* = .{ .ptr = if (span.ptr) |p| offsetOf(p) else 0, .len = std.math.cast(u32, span.len) orelse return fail(.range, "chunk too large", .{}) };
        return ok;
    }
    return fail(.invalid_handle, "invalid batch handle", .{});
}

pub export fn slopifc_wasm_begin_batches_v1(handle: u32, flags: u32, ids: ?[*]align(1) const u64, count: u32, options: *align(1) const BatchOptionsV1) i32 {
    const model = switch (requireBaseModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (@intFromPtr(options) == 0 or @intFromPtr(options) % @alignOf(BatchOptionsV1) != 0 or !validSlice(BatchOptionsV1, @as([*]align(1) const BatchOptionsV1, @ptrCast(options)), 1)) return fail(.invalid_argument, "invalid options pointer", .{});
    const o = options.*;
    const selector: @import("representation.zig").Selector = switch (o.version) {
        1 => .{},
        2 => @import("representation.zig").appended(BatchOptionsV1, options) catch |err| return batchFailure(err),
        else => return batchFailure(error.InvalidOptions),
    };
    if (o.mode > 1 or (ids == null and count != 0)) return fail(.invalid_argument, "invalid options", .{});
    const selected: ?[]const u64 = if (ids) |ptr| blk: {
        if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count)) return fail(.invalid_argument, "invalid selection", .{});
        break :blk @alignCast(ptr[0..count]);
    } else null;
    model.beginBatches(flags, selected, .{ .representation = selector, .target_bytes = o.target_bytes, .output_limit_bytes = o.output_limit_bytes, .scratch_limit_bytes = o.scratch_limit_bytes, .context_limit_bytes = o.context_limit_bytes, .cache_limit_bytes = o.cache_limit_bytes, .mode = if (o.mode == 0) .best_effort else .strict }) catch |err| return if (err == error.UnreadableRecord) unreadableRecord(model.projection_file.?) else batchFailure(err);
    return ok;
}

/// Single-thread WASM cancellation is observed on the next call, not during a synchronous next.
pub export fn slopifc_wasm_cancel_batches(handle: u32) i32 {
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.batch_iterator == null) return batchFailure(error.IteratorClosed);
    model.batch_cancel.store(1, .release);
    return ok;
}

/// v1 counters are copied into caller storage as nine u32 values, in core Memory field order.
export fn slopifc_wasm_batch_memory_v1(handle: u32, out: *align(1) [9]u32) i32 {
    if (validateOutput([9]u32, out, "invalid memory output")) |s| return s;
    out.* = @splat(0);
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    const iterator = model.batch_iterator orelse return batchFailure(error.IteratorClosed);
    const memory = iterator.memory();
    var result: [9]u32 = undefined;
    inline for (@typeInfo(batches.Memory).@"struct".field_names, 0..) |field, i| {
        result[i] = std.math.cast(u32, @field(memory, field)) orelse return fail(.range, "memory counter overflow", .{});
    }
    out.* = result;
    return ok;
}

const BatchReportEntry = struct { id: u32, owned: *geometry_report.Owned };

pub var batch_reports: std.ArrayList(BatchReportEntry) = .empty;

// Share the monotonic owned-batch ID sequence; no stale ID can alias a new snapshot.
pub export fn slopifc_wasm_batch_report_copy(handle: u32, out: *align(1) u32) i32 {
    if (validateOutput(u32, out, "invalid report output")) |status| return status;
    out.* = 0;
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |status| return status,
        .model => |m| m,
    };
    if (next_batch_id > std.math.maxInt(u32)) return fail(.range, "handles exhausted", .{});
    const owned = model.batchReportSnapshot() catch |err| return batchFailure(err);
    _ = owned.json() catch {
        owned.destroy();
        return outOfMemory();
    };
    batch_reports.append(abi_allocator, .{ .id = @intCast(next_batch_id), .owned = owned }) catch {
        owned.destroy();
        return outOfMemory();
    };
    out.* = @intCast(next_batch_id);
    next_batch_id += 1;
    return ok;
}

/// Snapshot JSON is counters-only and remains valid until close_batch_report, even after model close.
pub export fn slopifc_wasm_batch_report_json(handle: u32, out: *align(1) Span) i32 {
    if (validateOutput(Span, out, "invalid report span")) |status| return status;
    out.* = .{};
    for (batch_reports.items) |entry| if (entry.id == handle) {
        out.* = Span.of(entry.owned.json_bytes.?);
        return ok;
    };
    return fail(.invalid_handle, "invalid report handle", .{});
}

pub export fn slopifc_wasm_close_batch_report(handle: u32) i32 {
    for (batch_reports.items, 0..) |entry, i| if (entry.id == handle) {
        entry.owned.destroy();
        _ = batch_reports.swapRemove(i);
        if (batch_reports.items.len == 0) {
            batch_reports.deinit(abi_allocator);
            batch_reports = .empty;
        }
        return ok;
    };
    return ok;
}
