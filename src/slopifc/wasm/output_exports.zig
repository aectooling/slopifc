//! Streaming conversion, semantics, validation and georeferencing.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
const parser = @import("../parser/parser.zig");
const geom_scope = @import("../geom/scope.zig");
const conversion = @import("../conversion.zig");
const geometry_report = @import("../geometry_report.zig");
const curve_quality = @import("../geom/curve_quality.zig");
const wasm_memory = @import("memory.zig");
const ConversionInfo = @import("types.zig").ConversionInfo;
const Model = @import("model.zig").Model;
const Span = @import("types.zig").Span;
const Status = @import("types.zig").Status;
const abi_allocator = @import("memory.zig").abi_allocator;
const borrowed = @import("memory.zig").borrowed;
const fail = @import("memory.zig").fail;
const is_wasm = @import("types.zig").is_wasm;
const noteWasmPages = @import("memory.zig").noteWasmPages;
const offsetOf = @import("memory.zig").offsetOf;
const ok = @import("types.zig").ok;
const outOfMemory = @import("memory.zig").outOfMemory;
const render_impl = @import("model.zig").render_impl;
const requireReadModel = @import("model.zig").requireReadModel;
const requireBaseModel = @import("model.zig").requireBaseModel;
const requireModel = @import("model.zig").requireModel;
const pin = @import("../edit/pin.zig");
const live_outputs = @import("../edit/live_outputs.zig");
const live_validation = @import("../edit/live_validation.zig");
const edit_memory = @import("../edit/memory.zig");
const saturatingU32 = @import("memory.zig").saturatingU32;
const semanticRowForExpressId = @import("model.zig").semanticRowForExpressId;
const unresolved_entity_index = @import("types.zig").unresolved_entity_index;
const validSlice = @import("memory.zig").validSlice;
const validateOutput = @import("memory.zig").validateOutput;

pub const convert_flag_scope_building: u32 = 0x01;

pub const convert_flag_scope_analytical: u32 = 0x02;

pub const convert_flag_scope_void: u32 = 0x04;

pub const convert_flag_subtract_openings: u32 = 0x08;

// Two-bit fields reserve 3 for future modes. Reject it, and reject
// format-specific bits even if a raw caller bypasses the TS resolver.
const dxf_layers: u32 = 0x30;
const dxf_colors: u32 = 0xc0;
const dxf_units: u32 = 0x300;
const dxf_faces: u32 = 0x400;
const dxf_mask = dxf_layers | dxf_colors | dxf_units | dxf_faces;
const step_mask: u32 = 0x1800;

const convert_flags_all = dxf_mask | step_mask | convert_flag_scope_building |
    convert_flag_scope_analytical |
    convert_flag_scope_void |
    convert_flag_subtract_openings;

const conversion_stream_main: u32 = 0;
const conversion_stream_sidecar: u32 = 1;
const conversion_writer_buffer_bytes: usize = 64 * 1024;

fn emitConversionBytes(stream: u32, bytes: []const u8) std.Io.Writer.Error!void {
    if (bytes.len == 0) return;
    if (!is_wasm) return error.WriteFailed;
    const emit = @extern(
        *const fn (u32, u32, u32) callconv(.c) i32,
        .{ .name = "slopifc_wasm_emit", .library_name = "env" },
    );
    if (emit(stream, offsetOf(bytes.ptr), @intCast(bytes.len)) != 0) {
        return error.WriteFailed;
    }
}

const ConversionWriter = struct {
    writer: std.Io.Writer,
    stream: u32,
    bytes_written: u64 = 0,

    fn init(stream: u32, buffer: []u8) ConversionWriter {
        return .{
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
            .stream = stream,
        };
    }

    fn send(self: *ConversionWriter, bytes: []const u8) std.Io.Writer.Error!void {
        var remaining = bytes;
        while (remaining.len != 0) {
            const chunk_len = @min(remaining.len, conversion_writer_buffer_bytes);
            try emitConversionBytes(self.stream, remaining[0..chunk_len]);
            self.bytes_written = std.math.add(u64, self.bytes_written, chunk_len) catch
                return error.WriteFailed;
            remaining = remaining[chunk_len..];
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *ConversionWriter = @alignCast(@fieldParentPtr("writer", w));
        if (w.end != 0) {
            try self.send(w.buffer[0..w.end]);
            w.end = 0;
        }

        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.send(bytes);
            consumed += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.send(pattern);
            consumed += pattern.len;
        }
        return consumed;
    }
};

fn setU64Parts(value: u64, low: *align(1) u32, high: *align(1) u32) void {
    low.* = @truncate(value);
    high.* = @truncate(value >> 32);
}

const GlbConversionWriter = struct {
    model: *Model,

    pub fn write(self: @This(), file: *parser.IfcFile, writer: *std.Io.Writer, options: geom_scope.ConvertGeomOptions) !@import("../serializers/common.zig").ExportStats {
        const glb = @import("../serializers/serializers.zig").glb;
        // A geometry-only file has no registered ABI type indices. Use the
        // same Express ID lookup as native file conversion in that case.
        if (self.model.schema.bound == null) return glb.write(file, writer, options);
        var result = try render_impl.buildSelectedForGlb(abi_allocator, file, self.model, glb.prepareFlags(options), null, options.express_ids, options.diagnostics, options.curve_quality, .{});
        defer result.render_storage.deinit(abi_allocator);
        return glb.writePrepared(file, &result.render_storage, writer, options);
    }
};

fn conversionFailure(err: anyerror) i32 {
    return switch (err) {
        error.OutOfMemory => outOfMemory(),
        error.WriteFailed => fail(.conversion, "the host could not receive converted output", .{}),
        error.NoGeometryToExport => fail(.conversion, "no geometry could be exported", .{}),
        error.MissingObjSidecar, error.MissingObjSidecarName => fail(.internal, "OBJ conversion was missing its material sidecar", .{}),
        else => fail(.conversion, "conversion failed: {s}", .{@errorName(err)}),
    };
}

/// Stream JSON to the existing host output callback. The host owns copied bytes.
pub export fn slopifc_wasm_query_semantics(handle: u32, ids: ?[*]align(1) const u64, count: u32, include_type: u32) i32 {
    const model = switch (requireReadModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (include_type > 1) return fail(.invalid_argument, "invalid include type flag", .{});
    const selected: []const u64 = if (count == 0) &.{} else blk: {
        const ptr = ids orelse return fail(.invalid_argument, "null semantic IDs", .{});
        if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
            return fail(.invalid_argument, "invalid semantic IDs", .{});
        break :blk @alignCast(ptr[0..count]);
    };
    if (model.semantic_queries == null) {
        const Context = @import("../semantic/queries.zig").Context;
        const context = abi_allocator.create(Context) catch return outOfMemory();
        if (model.overlay != null) {
            context.* = .{ .allocator = abi_allocator, .source = .{ .overlay = model.semanticSource() }, .schema = model.schema.bound.? };
        } else {
            context.* = Context.initRecords(abi_allocator, model.recordStore(), .{
                .context = model,
                .rowForExpressIdFn = semanticRowForExpressId,
            }) catch |err| {
                abi_allocator.destroy(context);
                return fail(.parse, "unsupported semantic source: {s}", .{@errorName(err)});
            };
        }
        model.semantic_queries = context;
    }
    var batch = model.semantic_queries.?.query(abi_allocator, selected, .{ .include_type = include_type != 0 }) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(),
        else => fail(.parse, "semantic source could not be decoded: {s}", .{@errorName(err)}),
    };
    defer batch.deinit();
    const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
    defer abi_allocator.free(buffer);
    var writer = ConversionWriter.init(conversion_stream_main, buffer);
    @import("../semantic/json.zig").write(&writer.writer, &batch) catch
        return fail(.internal, "host could not receive semantic data", .{});
    writer.writer.flush() catch return fail(.internal, "host could not receive semantic data", .{});
    return ok;
}

/// Opt-in exact geometry using the same source projection as validation.
pub export fn slopifc_wasm_query_analytic(handle: u32, ids: ?[*]align(1) const u64, count: u32, kinds: u32) i32 {
    @branchHint(.cold);
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    // Edited models (M4-C) read the committed revision, as validation does.
    // An empty selection reads nothing, so it keeps the base path below.
    if (count != 0 and readsLive(model)) return analyticLive(model, ids, count, kinds);
    const q = @import("../analytic/queries.zig");
    if (kinds & ~q.types.all_kinds != 0) return fail(.invalid_argument, "invalid analytic kinds", .{});
    const selected: []const u64 = if (count == 0) &.{} else blk: {
        const ptr = ids orelse return fail(.invalid_argument, "null analytic IDs", .{});
        if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
            return fail(.invalid_argument, "invalid analytic IDs", .{});
        break :blk @alignCast(ptr[0..count]);
    };
    var temporary = parser.IfcFile.init(abi_allocator, "wasm-model.ifc");
    defer temporary.deinit();
    // Empty selects none without promoting or decoding source records.
    const file = if (count == 0) &temporary else model.operationProjection(true, &temporary) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(),
        else => fail(.parse, "analytic source could not be decoded: {s}", .{@errorName(err)}),
    };
    var context = q.Context.initFile(abi_allocator, file) catch |err| {
        if (count == 0) {
            // A fresh empty projection has no header schema.
            const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
            defer abi_allocator.free(buffer);
            var writer = ConversionWriter.init(conversion_stream_main, buffer);
            writer.writer.writeAll("{\"format_version\":1,\"products\":[]}") catch return fail(.internal, "host could not receive analytic data", .{});
            writer.writer.flush() catch return fail(.internal, "host could not receive analytic data", .{});
            return ok;
        }
        if (err == error.OutOfMemory) return outOfMemory();
        return fail(.parse, "analytic context failed: {s}", .{@errorName(err)});
    };
    defer context.deinit();
    var batch = context.query(abi_allocator, selected, .{ .kinds = kinds }) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(),
        else => fail(.parse, "analytic query failed: {s}", .{@errorName(err)}),
    };
    defer batch.deinit();
    const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
    defer abi_allocator.free(buffer);
    var writer = ConversionWriter.init(conversion_stream_main, buffer);
    batch.writeJson(&writer.writer) catch return fail(.internal, "host could not receive analytic data", .{});
    writer.writer.flush() catch return fail(.internal, "host could not receive analytic data", .{});
    return ok;
}

pub export fn slopifc_wasm_validate(handle: u32, max_diagnostics: u32, work_budget: u64, has_work_budget: u32) i32 {
    // An OOM here must not report an earlier edit's request size.
    edit_memory.last_request = 0;
    // Check state before any allocation: sealed models expose borrowed views.
    const model = switch (@import("model.zig").requireRawModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (readsLive(model)) return validateLive(model, max_diagnostics, work_budget, has_work_budget);
    if (has_work_budget > 1) return fail(.invalid_argument, "invalid work budget flag", .{});
    var temporary = parser.IfcFile.init(abi_allocator, "wasm-model.ifc");
    defer temporary.deinit();
    // Validation needs all topology rows. Reuse the full cache, or release the
    // compact cache before promotion unless an active iterator still borrows it.
    var detail: @import("../parser/record_store.zig").OpenErrorDetail = .{};
    const file = model.operationProjectionWithDetail(true, &temporary, &detail) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(),
        else => fail(.parse, "validation source could not be decoded: {s}", .{detail.slice() orelse @errorName(err)}),
    };
    const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
    defer abi_allocator.free(buffer);
    var writer = ConversionWriter.init(conversion_stream_main, buffer);
    @import("../validator.zig").writeFileJson(abi_allocator, &writer.writer, file, .{
        .max_diagnostics = max_diagnostics,
        .work_budget = if (has_work_budget == 1) work_budget else null,
    }) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(),
        else => fail(.internal, "validation report failed: {s}", .{@errorName(err)}),
    };
    writer.writer.flush() catch return fail(.internal, "host could not receive validation report", .{});
    return ok;
}

/// Edited models take the live path, which reads exactly the saved bytes:
/// validation, IFC/JSON conversion, analytic queries and georeferencing.
/// That includes a header-only overlay: the base projection keeps the base
/// header and encoding, while a stamp rewrites FILE_NAME and can remove the
/// file's only byte >= 0x80. An unedited model, or one whose edits were all
/// undone, keeps the base path. A staged transaction also reads live, where
/// it is refused. Geometry conversion has its own rule (`convertsLive`).
pub fn readsLive(model: *const Model) bool {
    const overlay = model.overlay orelse return false;
    return !overlay.baseReadable() or overlay.header != null;
}

/// IFC and JSON follow `readsLive`. Geometry formats read only the header's
/// schema, which a stamp cannot change, so a header-only overlay keeps the
/// base projection; changed records take the live path (refused until the
/// worker geometry route lands).
fn convertsLive(model: *const Model, format_raw: u32) bool {
    const overlay = model.overlay orelse return false;
    if (!overlay.baseReadable()) return true;
    const text = format_raw == @backingInt(conversion.Format.ifc) or format_raw == @backingInt(conversion.Format.json);
    return text and overlay.header != null;
}

/// Edited models (M4-D): the same v1 report over the committed revision's
/// live rows, without a projection, save or reopen. The worker thread is the
/// owner lock and this call runs to completion, so a call-scoped registry
/// pins the committed revision for exactly this call. The pin's frozen copy
/// of the overlay metadata (`pin.estimateBytes`) is charged to the edit
/// memory budget: it is refused before allocation when it exceeds the bytes
/// left under the configured edit memory limit.
noinline fn validateLive(model: *Model, max_diagnostics: u32, work_budget: u64, has_work_budget: u32) i32 {
    if (has_work_budget > 1) return fail(.invalid_argument, "invalid work budget flag", .{});
    const overlay = model.overlay.?;
    if (overlay.pending != null) return fail(.invalid_state, "validation reads committed data; a transaction is staged", .{});
    var registry: pin.Registry = .{};
    const host: pin.Host = .{
        .registry = &registry,
        .overlay = overlay,
        .base = model.editBase(),
        .id_order = model.id_order,
        .allocator = abi_allocator,
        .headroom = edit_memory.availableBytes(),
        .identity = 0,
    };
    const snapshot = pin.acquire(host, null) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(),
        error.ResourceLimit => fail(.out_of_memory, "out of memory; requested bytes: {d}", .{pin.estimateBytes(host)}),
        else => fail(.internal, "validation could not pin the committed revision: {s}", .{@errorName(err)}),
    };
    defer {
        snapshot.releaseLocked();
        registry.invalidate();
    }
    var borrow = pin.Borrow.begin(snapshot) catch unreachable; // Nothing revokes a call-scoped registry.
    defer borrow.end();
    const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
    defer abi_allocator.free(buffer);
    var writer = ConversionWriter.init(conversion_stream_main, buffer);
    live_validation.writeJson(abi_allocator, &writer.writer, &borrow, .{
        .max_diagnostics = max_diagnostics,
        .work_budget = if (has_work_budget == 1) work_budget else null,
    }) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(),
        error.WriteFailed => fail(.internal, "host could not receive validation report", .{}),
        else => fail(.parse, "validation source could not be decoded: {s}", .{@errorName(err)}),
    };
    writer.writer.flush() catch return fail(.internal, "host could not receive validation report", .{});
    return ok;
}

pub fn georeferencingRow(context: *const anyopaque, id: u64) ?u32 {
    const model: *const Model = @ptrCast(@alignCast(context));
    const row = model.indexOfExpressId(id);
    return if (row == unresolved_entity_index) null else row;
}

/// Opt-in map metadata. The projection includes semantic rows and source-backed
/// Cartesian points; no geometry is prepared or changed.
pub export fn slopifc_wasm_georeferencing(handle: u32) i32 {
    const model = switch (requireModel(handle, @import("types.zig").readable)) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (readsLive(model)) return georeferencingLive(model);
    var subset = parser.IfcFile.init(abi_allocator, "wasm-model.ifc");
    defer subset.deinit();
    // Compact geometry omits the property sets carrying IFC2X3 map operations.
    // Keep the borrowed projection intact and load just the report dependencies.
    const store = model.recordStore();
    const cached = if (!model.projection_full and @import("../georeferencing.zig").isLegacy(store.schema())) null else model.projection_file;
    const file = cached orelse blk: {
        subset.loadDependencyProjection(store, model, georeferencingRow, live_outputs.georeferencingSeeds(store.schema())) catch |err| return switch (err) {
            error.OutOfMemory => outOfMemory(),
            else => fail(.parse, "georeferencing source could not be decoded: {s}", .{@errorName(err)}),
        };
        break :blk &subset;
    };
    const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
    defer abi_allocator.free(buffer);
    var writer = ConversionWriter.init(conversion_stream_main, buffer);
    @import("../georeferencing.zig").writeFileJson(abi_allocator, &writer.writer, file) catch |err| return switch (err) {
        error.OutOfMemory => outOfMemory(),
        else => fail(.internal, "host could not receive georeferencing report", .{}),
    };
    writer.writer.flush() catch return fail(.internal, "host could not receive georeferencing report", .{});
    return ok;
}

/// Convert an open model and synchronously stream copied output chunks to the
/// host's `env.slopifc_wasm_emit(stream, ptr, len)` callback.
export fn slopifc_wasm_convert(
    handle: u32,
    format_raw: u32,
    flags: u32,
    source_name_ptr: ?[*]const u8,
    source_name_len: u32,
    sidecar_name_ptr: ?[*]const u8,
    sidecar_name_len: u32,
    out: *align(1) ConversionInfo,
) i32 {
    return convertSelected(handle, format_raw, flags, source_name_ptr, source_name_len, sidecar_name_ptr, sidecar_name_len, out, null, null);
}

export fn slopifc_wasm_convert_selected(
    handle: u32,
    format_raw: u32,
    flags: u32,
    source_name_ptr: ?[*]const u8,
    source_name_len: u32,
    sidecar_name_ptr: ?[*]const u8,
    sidecar_name_len: u32,
    out: *align(1) ConversionInfo,
    ids: ?[*]align(1) const u64,
    count: u32,
) i32 {
    const selected: []const u64 = if (count == 0) &.{} else blk: {
        const ptr = ids orelse return fail(.invalid_argument, "null selected IDs", .{});
        if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
            return fail(.invalid_argument, "invalid selected IDs", .{});
        break :blk @alignCast(ptr[0..count]);
    };
    return convertSelected(handle, format_raw, flags, source_name_ptr, source_name_len, sidecar_name_ptr, sidecar_name_len, out, selected, null);
}

/// Opt-in conversion coverage. The caller owns report_out bytes and releases them
/// with slopifc_wasm_report_free, including on conversion failure. No model state is retained.
/// Null IDs select all products; a non-null pointer with count zero selects none.
pub export fn slopifc_wasm_convert_reported(
    handle: u32,
    format_raw: u32,
    flags: u32,
    source_name_ptr: ?[*]const u8,
    source_name_len: u32,
    sidecar_name_ptr: ?[*]const u8,
    sidecar_name_len: u32,
    out: *align(1) ConversionInfo,
    ids: ?[*]align(1) const u64,
    count: u32,
    mode: u32,
    capacity: u32,
    report_out: *align(1) Span,
) i32 {
    if (validateOutput(Span, report_out, "invalid conversion report output")) |status| return status;
    report_out.* = .{};
    // Preserve owned failure reports for invalid handles/states, but never
    // allocate a report for a model whose base projection is unavailable.
    if (@import("model.zig").resolve(handle)) |model| {
        if (model.baseReadStatus()) |status| return status;
    }
    if ((mode != 1 and mode != 2) or capacity > std.math.maxInt(usize) / @sizeOf(geometry_report.diagnostics.Record))
        return fail(.invalid_argument, "invalid conversion diagnostics", .{});
    if (format_raw < @backingInt(conversion.Format.obj) or format_raw > @backingInt(conversion.Format.glb))
        return fail(.invalid_argument, "geometry diagnostics require a geometry format", .{});
    const selected: ?[]const u64 = if (ids) |ptr| blk: {
        if (count == 0) break :blk &.{};
        if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
            return fail(.invalid_argument, "invalid selected IDs", .{});
        break :blk @alignCast(ptr[0..count]);
    } else if (count == 0) null else return fail(.invalid_argument, "null selected IDs", .{});
    const owned = geometry_report.Owned.create(abi_allocator, if (mode == 1) .best_effort else .strict, capacity) catch return outOfMemory();
    defer owned.destroy();
    const status = convertSelected(handle, format_raw, flags, source_name_ptr, source_name_len, sidecar_name_ptr, sidecar_name_len, out, selected, &owned.report);
    if (status == @backingInt(Status.out_of_memory)) owned.report.fatal(.out_of_memory);
    if (status == @backingInt(Status.range)) owned.report.fatal(.resource_limit);
    const json = owned.json() catch return if (status != ok) status else outOfMemory();
    report_out.* = Span.of(json);
    owned.json_bytes = null; // Transfer the allocation to the host.
    return status;
}

/// Release exactly the pointer and length returned by reported conversion, once.
pub export fn slopifc_wasm_report_free(ptr: ?[*]u8, len: u32) i32 {
    if (ptr == null and len == 0) return ok;
    const bytes = ptr orelse return fail(.invalid_argument, "null report allocation", .{});
    if (len == 0 or !validSlice(u8, bytes, len))
        return fail(.invalid_argument, "invalid report allocation", .{});
    abi_allocator.free(bytes[0..len]);
    return ok;
}

fn convertSelected(
    handle: u32,
    format_raw: u32,
    flags: u32,
    source_name_ptr: ?[*]const u8,
    source_name_len: u32,
    sidecar_name_ptr: ?[*]const u8,
    sidecar_name_len: u32,
    out: *align(1) ConversionInfo,
    selected: ?[]const u64,
    report: ?*geometry_report.diagnostics.Report,
) i32 {
    if (validateOutput(ConversionInfo, out, "out is not aligned for ConversionInfo")) |status| {
        return status;
    }
    out.* = .{};
    // IFC4X2 has a geometry hierarchy but no schema binding. Admit it
    // only for the two mesh writers, never for prepared views or edits.
    const models = @import("model.zig");
    const mesh = format_raw == @backingInt(conversion.Format.obj) or format_raw == @backingInt(conversion.Format.glb);
    const bridge = if (models.resolve(handle)) |m|
        mesh and m.schema.bound == null and m.overlay == null and std.ascii.eqlIgnoreCase(m.file.schema(), "IFC4X2")
    else
        false;
    const model = switch (if (bridge) models.requireRawModel(handle, &.{.open}) else requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (convertsLive(model, format_raw)) return convertLive(model, format_raw, flags, source_name_ptr, source_name_len, out, selected);
    const format: conversion.Format = switch (format_raw) {
        @backingInt(conversion.Format.ifc) => .ifc,
        @backingInt(conversion.Format.json) => .json,
        @backingInt(conversion.Format.obj) => .obj,
        @backingInt(conversion.Format.step) => .step,
        @backingInt(conversion.Format.dxf) => .dxf,
        @backingInt(conversion.Format.glb) => .glb,
        else => return fail(.invalid_argument, "unknown conversion format {d}", .{format_raw}),
    };
    if (flags & ~convert_flags_all != 0) {
        return fail(.invalid_argument, "unknown conversion flags 0x{x}", .{flags});
    }
    if ((format != .dxf and flags & dxf_mask != 0) or (format != .step and flags & step_mask != 0) or
        flags & dxf_layers == dxf_layers or flags & dxf_colors == dxf_colors or
        flags & dxf_units == dxf_units or flags & step_mask == step_mask)
        return fail(.invalid_argument, "invalid format-specific conversion flags", .{});
    if (format.isGeometry()) {
        if (flags & (convert_flag_scope_building |
            convert_flag_scope_analytical |
            convert_flag_scope_void) == 0)
        {
            return fail(.invalid_argument, "geometry conversion requires at least one scope", .{});
        }
    } else if (flags != 0 or selected != null) {
        return fail(.invalid_argument, "geometry options require a geometry format", .{});
    }

    const source_name = if (source_name_len == 0)
        "model.ifc"
    else if (source_name_ptr) |ptr|
        borrowed(ptr, source_name_len) orelse
            return fail(.invalid_argument, "the source name is outside linear memory", .{})
    else
        return fail(.invalid_argument, "the source name is null", .{});
    const sidecar_name = if (format == .obj)
        if (sidecar_name_ptr) |ptr|
            borrowed(ptr, sidecar_name_len) orelse
                return fail(.invalid_argument, "the OBJ sidecar name is empty", .{})
        else
            return fail(.invalid_argument, "the OBJ sidecar name is null", .{})
    else
        null;

    var temporary = parser.IfcFile.init(abi_allocator, source_name);
    defer temporary.deinit();
    // Unbound store rows are opaque. Parse the original argument lists
    // for this call without changing the model's cached typed projection.
    const file = if (bridge) raw: {
        temporary.loadFullFromRecordStore(&model.file) catch |err| return conversionFailure(err);
        break :raw &temporary;
    } else model.operationProjection(!format.isGeometry(), &temporary) catch |err| return conversionFailure(err);
    file.usable(if (report) |r| r.mode == .best_effort else false) catch return @import("model.zig").unreadableRecord(file);
    // Conversion names are call-scoped borrowed input, never cache them.
    // A header stamp never reaches here for IFC/JSON (`convertsLive`).
    const previous_name = file.source_name;
    file.source_name = source_name;
    defer file.source_name = previous_name;

    const main_buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch
        return outOfMemory();
    defer abi_allocator.free(main_buffer);
    var main_writer = ConversionWriter.init(conversion_stream_main, main_buffer);

    var sidecar_buffer: ?[]u8 = null;
    defer if (sidecar_buffer) |buffer| abi_allocator.free(buffer);
    var sidecar_writer: ?ConversionWriter = null;
    if (format == .obj) {
        const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch
            return outOfMemory();
        sidecar_buffer = buffer;
        sidecar_writer = ConversionWriter.init(conversion_stream_sidecar, buffer);
    }

    const geom_options: geom_scope.ConvertGeomOptions = .{
        .diagnostics = report,
        .express_ids = selected,
        .scopes = .{
            .building = flags & convert_flag_scope_building != 0,
            .analytical = flags & convert_flag_scope_analytical != 0,
            .void = flags & convert_flag_scope_void != 0,
        },
        .subtract_openings = flags & convert_flag_subtract_openings != 0,
        .dxf = if (format == .dxf) .{
            .layers = switch (flags & dxf_layers) {
                0x10 => .single,
                0x20 => .product,
                else => .class,
            },
            .colors = switch (flags & dxf_colors) {
                0x40 => .layer,
                0x80 => .none,
                else => .item,
            },
            .units = switch (flags & dxf_units) {
                0x100 => .m,
                0x200 => .mm,
                else => .model,
            },
            .geometry = if (flags & dxf_faces != 0) .faces else .polyface,
        } else null,
        .step_mode = if (format == .step) switch (flags & step_mask) {
            0x800 => .brep,
            0x1000 => .tessellated,
            else => .auto,
        } else null,
    };
    const result = conversion.writeWithGlb(file, format, .{
        .main = &main_writer.writer,
        .sidecar = if (sidecar_writer) |*writer| &writer.writer else null,
        .sidecar_name = sidecar_name,
    }, geom_options, GlbConversionWriter{ .model = model }) catch |err| return conversionFailure(err);
    main_writer.writer.flush() catch |err| return conversionFailure(err);
    if (sidecar_writer) |*writer| {
        writer.writer.flush() catch |err| return conversionFailure(err);
    }

    out.* = .{
        .format = @backingInt(format),
        .step_mode = @backingInt(result.step_mode),
    };
    setU64Parts(main_writer.bytes_written, &out.main_bytes_low, &out.main_bytes_high);
    if (sidecar_writer) |writer| {
        setU64Parts(writer.bytes_written, &out.sidecar_bytes_low, &out.sidecar_bytes_high);
    }
    if (result.stats) |stats| {
        out.attempted = saturatingU32(stats.attempted);
        out.exported = saturatingU32(stats.exported);
        out.skipped = saturatingU32(stats.skipped);
    }
    wasm_memory.statics.error_len = 0;
    _ = noteWasmPages();
    return ok;
}

// ---------------------------------------------------------------------------
// Edited models (M4-C). The worker thread is the owner lock and each call runs
// to completion, so a call-scoped registry pins the committed revision for
// exactly one call. A staged transaction keeps the existing refusal.

const LivePin = struct {
    registry: pin.Registry = .{},
    snapshot: *pin.Snapshot = undefined,
    borrow: pin.Borrow = undefined,

    /// Null on success; otherwise the failure status, already reported.
    fn acquire(self: *LivePin, model: *Model) ?i32 {
        self.snapshot = pin.acquire(.{
            .registry = &self.registry,
            .overlay = model.overlay.?,
            .base = model.editBase(),
            .id_order = model.id_order,
            .allocator = abi_allocator,
            .headroom = std.math.maxInt(u64),
            .identity = 0,
        }, null) catch |err| return switch (err) {
            error.OutOfMemory => outOfMemory(),
            else => fail(.internal, "could not pin the committed revision: {s}", .{@errorName(err)}),
        };
        self.borrow = pin.Borrow.begin(self.snapshot) catch unreachable; // Nothing revokes a call-scoped registry.
        return null;
    }
    fn release(self: *LivePin) void {
        self.borrow.end();
        self.snapshot.releaseLocked();
        self.registry.invalidate();
    }
};

fn liveFailure(err: anyerror, comptime what: []const u8) i32 {
    return switch (err) {
        error.OutOfMemory => outOfMemory(),
        error.WriteFailed => fail(.internal, "host could not receive " ++ what, .{}),
        else => fail(.parse, what ++ " source could not be decoded: {s}", .{@errorName(err)}),
    };
}

/// The overlay refusal (a staged transaction, or changed records for a
/// geometry format), reported only when it is returned.
fn overlayRefusal(model: *Model) i32 {
    return model.baseReadStatus().?;
}

noinline fn analyticLive(model: *Model, ids: ?[*]align(1) const u64, count: u32, kinds: u32) i32 {
    if (model.overlay.?.pending != null) return overlayRefusal(model);
    const q = @import("../analytic/queries.zig");
    if (kinds & ~q.types.all_kinds != 0) return fail(.invalid_argument, "invalid analytic kinds", .{});
    const ptr = ids orelse return fail(.invalid_argument, "null analytic IDs", .{});
    if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
        return fail(.invalid_argument, "invalid analytic IDs", .{});
    const selected: []const u64 = @alignCast(ptr[0..count]);
    var live: LivePin = .{};
    if (live.acquire(model)) |status| return status;
    defer live.release();
    const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
    defer abi_allocator.free(buffer);
    var writer = ConversionWriter.init(conversion_stream_main, buffer);
    live_outputs.writeAnalyticJson(abi_allocator, &writer.writer, &live.borrow, selected, kinds, .{}) catch |err| return liveFailure(err, "analytic data");
    writer.writer.flush() catch return fail(.internal, "host could not receive analytic data", .{});
    return ok;
}

noinline fn georeferencingLive(model: *Model) i32 {
    if (model.overlay.?.pending != null) return overlayRefusal(model);
    var live: LivePin = .{};
    if (live.acquire(model)) |status| return status;
    defer live.release();
    const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
    defer abi_allocator.free(buffer);
    var writer = ConversionWriter.init(conversion_stream_main, buffer);
    live_outputs.writeGeoreferencingJson(abi_allocator, &writer.writer, &live.borrow, .{}) catch |err| return liveFailure(err, "georeferencing report");
    writer.writer.flush() catch return fail(.internal, "host could not receive georeferencing report", .{});
    return ok;
}

/// IFC and JSON stream the committed revision. Geometry formats keep the
/// existing refusal until the worker geometry route (M4-B part 2) lands;
/// they reach here only with changed records (`convertsLive`).
noinline fn convertLive(
    model: *Model,
    format_raw: u32,
    flags: u32,
    source_name_ptr: ?[*]const u8,
    source_name_len: u32,
    out: *align(1) ConversionInfo,
    selected: ?[]const u64,
) i32 {
    if (model.overlay.?.pending != null) return overlayRefusal(model);
    const format: conversion.Format = switch (format_raw) {
        @backingInt(conversion.Format.ifc) => .ifc,
        @backingInt(conversion.Format.json) => .json,
        @backingInt(conversion.Format.obj), @backingInt(conversion.Format.step), @backingInt(conversion.Format.dxf), @backingInt(conversion.Format.glb) => return overlayRefusal(model),
        else => return fail(.invalid_argument, "unknown conversion format {d}", .{format_raw}),
    };
    if (flags & ~convert_flags_all != 0) return fail(.invalid_argument, "unknown conversion flags 0x{x}", .{flags});
    if (flags != 0 or selected != null) return fail(.invalid_argument, "geometry options require a geometry format", .{});
    const source_name = if (source_name_len == 0)
        "model.ifc"
    else if (source_name_ptr) |ptr|
        borrowed(ptr, source_name_len) orelse
            return fail(.invalid_argument, "the source name is outside linear memory", .{})
    else
        return fail(.invalid_argument, "the source name is null", .{});
    var live: LivePin = .{};
    if (live.acquire(model)) |status| return status;
    defer live.release();
    const buffer = abi_allocator.alloc(u8, conversion_writer_buffer_bytes) catch return outOfMemory();
    defer abi_allocator.free(buffer);
    var main_writer = ConversionWriter.init(conversion_stream_main, buffer);
    const result = live_outputs.convert(abi_allocator, &live.borrow, format, .{ .main = &main_writer.writer }, .{}, .{ .source_name = source_name }) catch |err| return conversionFailure(err);
    main_writer.writer.flush() catch |err| return conversionFailure(err);
    out.* = .{ .format = @backingInt(format), .step_mode = @backingInt(result.step_mode) };
    setU64Parts(main_writer.bytes_written, &out.main_bytes_low, &out.main_bytes_high);
    wasm_memory.statics.error_len = 0;
    _ = noteWasmPages();
    return ok;
}
