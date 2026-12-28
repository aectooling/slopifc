//! Session lifecycle, allocation and memory accounting exports.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
comptime {
    _ = @import("edit_exports.zig");
    _ = @import("authoring_exports.zig");
    _ = @import("mesh_exports.zig");
    _ = @import("builder_exports.zig");
}
const LazyFile = @import("../parser/lazy_file.zig").LazyFile;
const TypeLookup = @import("../parser/lazy_file.zig").TypeLookup;
const record_store = @import("../parser/record_store.zig");
const parser = @import("../parser/parser.zig");
const schema_metadata = @import("../schema/metadata.zig");
const Schema = schema_metadata.Schema;
const wasm_memory = @import("memory.zig");
const wasm_model = @import("model.zig");
const MemoryStats = @import("types.zig").MemoryStats;
const Model = @import("model.zig").Model;
const ModelInfo = @import("types.zig").ModelInfo;
const Span = @import("types.zig").Span;
const Status = @import("types.zig").Status;
const abi_allocator = @import("memory.zig").abi_allocator;
const abi_version = @import("types.zig").abi_version;
const allocateTextBuffer = @import("model.zig").allocateTextBuffer;
const buildIdOrder = @import("model.zig").buildIdOrder;
const fail = @import("memory.zig").fail;
const is_wasm = @import("types.zig").is_wasm;
const misaligned = @import("memory.zig").misaligned;
const model_handle = @import("types.zig").model_handle;
const noteWasmPages = @import("memory.zig").noteWasmPages;
const offsetOf = @import("memory.zig").offsetOf;
const ok = @import("types.zig").ok;
const outOfMemory = @import("memory.zig").outOfMemory;
const requireReadModel = @import("model.zig").requireReadModel;
const requireRawModel = @import("model.zig").requireRawModel;
const resolve = @import("model.zig").resolve;
const saturatingU32 = @import("memory.zig").saturatingU32;
const schemaContext = @import("model.zig").schemaContext;
const schemaEntityIndex = @import("model.zig").schemaEntityIndex;
const schemaEntityName = @import("model.zig").schemaEntityName;
const validSlice = @import("memory.zig").validSlice;
const validateOutput = @import("memory.zig").validateOutput;

// ---------------------------------------------------------------------------
// Module-level exports
// ---------------------------------------------------------------------------

export fn slopifc_wasm_abi_version() u32 {
    return abi_version;
}

/// Offset of a scratch block hosts can use for out-parameters. 8-byte aligned
/// and large enough for every descriptor in this ABI.
export fn slopifc_wasm_scratch_ptr() u32 {
    return offsetOf(&wasm_memory.statics.scratch);
}

export fn slopifc_wasm_scratch_len() u32 {
    return wasm_memory.statics.scratch.len;
}

/// The borrowed message for the most recent failing call. Valid until the next
/// ABI call on this instance.
pub export fn slopifc_wasm_last_error(out: *align(1) Span) i32 {
    if (misaligned(Span, out)) return @backingInt(Status.invalid_argument);
    out.* = Span.of(wasm_memory.statics.error_buf[0..wasm_memory.statics.error_len]);
    return ok;
}

pub export fn slopifc_wasm_alloc(len: u32, out_ptr: *align(1) u32) i32 {
    if (misaligned(u32, out_ptr)) {
        return fail(.invalid_argument, "out_ptr is not 4-byte aligned", .{});
    }
    out_ptr.* = 0;
    if (wasm_model.active) |model| {
        if (model.state != .open)
            return fail(.invalid_state, "source allocation requires an open model", .{});
    }
    if (len == 0) {
        return fail(.invalid_argument, "allocation length must not be zero", .{});
    }
    const bytes = abi_allocator.alloc(u8, len) catch return outOfMemory();
    out_ptr.* = offsetOf(bytes.ptr);
    return ok;
}

export fn slopifc_wasm_free(ptr: ?[*]u8, len: u32) i32 {
    const base = ptr orelse {
        if (len == 0) return ok;
        return fail(.invalid_argument, "cannot free a null non-empty span", .{});
    };
    if (len == 0) {
        return fail(.invalid_argument, "cannot free a non-null empty span", .{});
    }
    if (!validSlice(u8, base, len)) {
        return fail(.invalid_argument, "the allocation span is outside linear memory", .{});
    }
    abi_allocator.free(base[0..len]);
    return ok;
}

/// Temporary u64 transfers.
pub export fn slopifc_wasm_ids_alloc(count: u32, out: *align(1) u32) i32 {
    if (validateOutput(u32, out, "invalid ID allocation output")) |status| return status;
    out.* = 0;
    if (wasm_model.active == null or (wasm_model.active.?.state != .open and wasm_model.active.?.state != .editing))
        return fail(.invalid_state, "ID transfers require an open or editing model", .{});
    return allocateIDs(count, out);
}

// Live preparation can also pin a sealed session with a retained source.
pub export fn slopifc_wasm_edit_live_ids_alloc(count: u32, out: *align(1) u32) i32 {
    if (validateOutput(u32, out, "invalid ID allocation output")) |status| return status;
    out.* = 0;
    const model = wasm_model.active orelse return fail(.invalid_state, "missing live model", .{});
    if (model.state != .open and model.state != .editing and model.state != .sealed)
        return fail(.invalid_state, "invalid live model", .{});
    return allocateIDs(count, out);
}

fn allocateIDs(count: u32, out: *align(1) u32) i32 {
    if (count == 0 or count > std.math.maxInt(usize) / @sizeOf(u64))
        return fail(.invalid_argument, "invalid ID allocation count", .{});
    const ids = abi_allocator.alloc(u64, count) catch {
        @import("../edit/memory.zig").last_request = @as(usize, count) * @sizeOf(u64);
        return outOfMemory();
    };
    out.* = offsetOf(ids.ptr);
    return ok;
}

export fn slopifc_wasm_ids_free(ptr: ?[*]align(1) u64, count: u32) i32 {
    if (count == 0 and ptr == null) return ok;
    const ids = ptr orelse return fail(.invalid_argument, "null ID allocation", .{});
    if (count == 0 or @intFromPtr(ids) % @alignOf(u64) != 0 or !validSlice(u64, ids, count))
        return fail(.invalid_argument, "invalid ID allocation", .{});
    if (is_wasm and count >= wasm_memory.wasm_page_bytes / @sizeOf(u64) and @intFromPtr(ids) % wasm_memory.wasm_page_bytes != 0)
        return fail(.invalid_argument, "invalid ID allocation", .{});
    abi_allocator.free(@as([]u64, @alignCast(ids[0..count])));
    return ok;
}

/// Adopt `len` bytes at `ptr` as the model source and build the entity index.
///
/// Ownership transfers on both success and failure, so the host never has to
/// decide whether to free the buffer after an error.
pub export fn slopifc_wasm_open(ptr: ?[*]u8, len: u32, out_handle: *align(1) u32) i32 {
    if (misaligned(u32, out_handle)) {
        return fail(.invalid_argument, "out_handle is not 4-byte aligned", .{});
    }
    out_handle.* = 0;
    const base = ptr orelse {
        return fail(.invalid_argument, "the source buffer is null", .{});
    };
    if (len == 0) {
        return fail(.invalid_argument, "the source buffer is empty", .{});
    }
    if (!validSlice(u8, base, len)) {
        return fail(.invalid_argument, "the source span is outside linear memory", .{});
    }
    const source = base[0..len];
    if (wasm_model.active != null) {
        abi_allocator.free(source);
        return fail(.invalid_state, "this instance already owns a model", .{});
    }

    const model = abi_allocator.create(Model) catch {
        abi_allocator.free(source);
        return outOfMemory();
    };

    // Peek the schema name without consuming the buffer, then index with
    // generated type IDs in one pass.
    var detail: record_store.OpenErrorDetail = .{};
    const schema_name = record_store.schemaNameFromSourceWithDetail(source, &detail) catch |err| {
        abi_allocator.free(source);
        abi_allocator.destroy(model);
        if (detail.slice()) |msg| return fail(.parse, "{s}", .{msg});
        return fail(.parse, "could not index the IFC source: {s}", .{@errorName(err)});
    };
    const schema = Schema.forName(schema_name);
    // The extension index already handles exact type selection, local IDs
    // and diagnostics. With an empty table all records are opaque.
    const lookup: TypeLookup = if (schema) |s| .{
        .context = schemaContext(s),
        .entityIndex = schemaEntityIndex,
        .entityCount = s.entityCount(),
        .entityName = schemaEntityName,
    } else .{
        .context = model,
        .entityIndex = noSchemaIndex,
        .entityCount = 0,
        .entityName = noSchemaName,
    };
    const file = LazyFile.initEditIndex(abi_allocator, source, lookup, true, false, null, &detail) catch |err| return failedOpen(model, err, detail.slice());
    return finishOpen(model, file, schema, len, out_handle);
}

fn noSchemaIndex(_: *const anyopaque, _: []const u8) ?u16 {
    return null;
}

fn noSchemaName(_: *const anyopaque, _: u16) []const u8 {
    unreachable;
}

inline fn finishOpen(model: *Model, file: LazyFile, schema: ?Schema, len: u32, out_handle: *align(1) u32) i32 {
    model.* = .{ .file = file, .schema = .{ .bound = schema }, .source_byte_length = len };
    // Schema type IDs and counts live in the record store — borrow them.
    model.entity_type_ids = model.file.type_ids;
    model.type_instance_counts = model.file.type_counts;

    var detail: record_store.OpenErrorDetail = .{};
    buildIdOrder(model, &detail) catch |err| {
        model.deinit();
        return switch (err) {
            error.DuplicateId => fail(.parse, "{s}", .{detail.slice().?}),
            error.OutOfMemory => outOfMemory(),
        };
    };
    allocateTextBuffer(model) catch {
        model.deinit();
        return outOfMemory();
    };

    if (wasm_model.open_generation == std.math.maxInt(u32) - 1) {
        model.deinit();
        return fail(.range, "model open generation exhausted", .{});
    }
    wasm_model.open_generation +%= 1; // Initial sentinel -> 0, then monotonic.
    wasm_model.active = model;
    out_handle.* = model_handle;
    wasm_memory.statics.error_len = 0;
    _ = noteWasmPages();
    return ok;
}

/// The failed index has already released the source.
noinline fn failedOpen(model: *Model, err: anyerror, detail: ?[]const u8) i32 {
    abi_allocator.destroy(model);
    if (detail) |msg| return fail(.parse, "{s}", .{msg});
    return switch (err) {
        error.OutOfMemory => outOfMemory(),
        error.ComplexEntityNotEditable => fail(.parse, "the IFC source contains a complex entity instance", .{}),
        else => fail(.parse, "could not index the IFC source: {s}", .{@errorName(err)}),
    };
}

/// Read the open diagnostics as [record count, first opaque type ID, type count].
pub export fn slopifc_wasm_edit_open_diagnostics(handle: u32, out: *align(1) [3]u32) i32 {
    if (validateOutput([3]u32, out, "invalid open diagnostics output")) |status| return status;
    const model = resolve(handle) orelse return fail(.invalid_handle, "unknown model handle", .{});
    const diagnostics = model.file.openDiagnostics();
    out.* = .{ diagnostics.opaque_count, @intCast(model.file.schemaTypeCapacity()), @intCast(diagnostics.opaque_types.len) };
    return ok;
}

extern fn slopifc_compare_model_closed() void;

/// Free everything this model owns. Idempotent; detaching the host's views is
/// the host's job (`memory.grow(0)` right after this returns).
pub export fn slopifc_wasm_close(handle: u32) i32 {
    const model = resolve(handle) orelse return ok;
    if (@import("builtin").is_test) {
        @import("compare_exports.zig").modelClosed();
    } else if (@hasDecl(@import("root"), "slopifc_compare_linked")) {
        slopifc_compare_model_closed();
    }
    model.state = .closed;
    wasm_model.active = null;
    wasm_model.uninstallOomReclaimer();
    model.deinit();
    wasm_memory.statics.error_len = 0;
    wasm_memory.wasm_pages_high_water = 0;
    return ok;
}

/// Hash the already-owned input on demand without allocating or exposing source bytes.
pub export fn slopifc_wasm_source_digest(handle: u32, out: *align(1) [32]u8) i32 {
    if (validateOutput([32]u8, out, "invalid digest output")) |status| return status;
    const model = switch (requireRawModel(handle, &.{ .open, .sealed, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    @import("../edit/reader.zig").openingDigest(model.file.owned[0..model.source_byte_length], out);
    return ok;
}

pub export fn slopifc_wasm_model_info(handle: u32, out: *align(1) ModelInfo) i32 {
    if (validateOutput(ModelInfo, out, "out is not aligned for ModelInfo")) |status| {
        return status;
    }
    const model = resolve(handle) orelse return unavailableModelInfo(handle);
    switch (model.state) {
        .open, .preparing, .sealed, .editing => {},
        .closed => return unavailableModelInfo(handle),
    }
    out.* = .{
        .state = @backingInt(model.state),
        .entity_count = model.count(),
        .slot_high_water = model.slotHighWater(),
        .source_byte_length = model.source_byte_length,
        .schema = Span.of(model.file.schema()),
    };
    return ok;
}

noinline fn unavailableModelInfo(handle: u32) i32 {
    return switch (requireReadModel(handle, &.{ .open, .preparing, .sealed, .editing })) {
        .status => |status| status,
        .model => unreachable,
    };
}

/// Open-stage and sealed memory accounting for package benchmarks.
pub export fn slopifc_wasm_memory_stats(handle: u32, out: *align(1) MemoryStats) i32 {
    if (validateOutput(MemoryStats, out, "out is not aligned for MemoryStats")) |status| {
        return status;
    }
    const model = switch (wasm_model.requireDispatchedReadModel(handle, &.{ .open, .preparing, .sealed, .editing }, memoryStatsOverlay, out)) {
        .status => |status| return status,
        .model => |value| value,
    };
    return @call(.always_inline, memoryStatsBody, .{ false, model, out });
}

inline fn memoryStatsOverlay(model: *Model, out: *align(1) MemoryStats) i32 {
    return @call(.never_inline, memoryStatsBody, .{ true, model, out });
}

fn memoryStatsBody(comptime edited: bool, model: *Model, out: *align(1) MemoryStats) i32 {
    const pages = noteWasmPages();
    out.* = .{
        .wasm_pages_current = pages,
        .wasm_pages_high_water = if (is_wasm) wasm_memory.wasm_pages_high_water else 0,
        .source_bytes = @intCast(model.file.source.len),
        .owned_source_bytes = @intCast(model.file.owned.len),
        .record_index_bytes = @intCast(model.file.indexBytes()),
        .express_id_width = switch (model.file.express_ids) {
            .u32 => 4,
            .u64 => 8,
        },
        .entity_count = if (edited) model.count() else @intCast(model.file.count()),
        .prepare_scratch_high_water_bytes = saturatingU32(model.prepare_scratch_high_water_bytes),
        .shared_cache_retained_bytes = saturatingU32(model.shared_cache_retained_bytes +| model.projection_allocator.active_bytes +| (if (model.projection_file != null) @as(usize, @sizeOf(parser.IfcFile)) else 0)),
        .shared_cache_hits = saturatingU32(model.shared_cache_hits),
        .shared_cache_misses = saturatingU32(model.shared_cache_misses),
        .shared_cache_evictions = saturatingU32(model.shared_cache_evictions),
        .reserved0 = if (edited) saturatingU32(if (model.overlay) |overlay| overlay.historyBytes() else 0) else 0,
        .render_data_bytes = saturatingU32(model.render_data_bytes),
        .render_capacity_bytes = saturatingU32(model.render_capacity_bytes),
        .semantic_index_retained_bytes = saturatingU32(
            (if (model.semantic_index) |*index| index.retainedBytes() else 0) +|
                (if (model.semantic_queries) |context| if (context.index) |*index| index.retainedBytes() else 0 else 0),
        ),
        .semantic_edge_count = saturatingU32(
            (if (model.semantic_index) |*index| index.edgeCount() else 0) +|
                (if (model.semantic_queries) |context| if (context.index) |*index| index.edgeCount() else 0 else 0),
        ),
    };
    return ok;
}
