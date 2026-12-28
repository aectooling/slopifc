//! Preparation options, sealing, reports and descriptor exports.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
const semantic = @import("../semantic/relation_index.zig");
const SemanticRelationIndex = semantic.SemanticRelationIndex;
const geometry_report = @import("../geometry_report.zig");
const curve_quality = @import("../geom/curve_quality.zig");
const representation = @import("representation.zig");
const Selector = representation.Selector;
const wasm_memory = @import("memory.zig");
const Model = @import("model.zig").Model;
const NativeSpan = @import("../native_geometry.zig").Span;
const Span = @import("types.zig").Span;
const Status = @import("types.zig").Status;
const abi_allocator = @import("memory.zig").abi_allocator;
const borrowed = @import("memory.zig").borrowed;
const buildMetadata = @import("metadata_projection.zig").buildMetadata;
const fail = @import("memory.zig").fail;
const noteWasmPages = @import("memory.zig").noteWasmPages;
const offsetOf = @import("memory.zig").offsetOf;
const ok = @import("types.zig").ok;
const outOfMemory = @import("memory.zig").outOfMemory;
const render_impl = @import("model.zig").render_impl;
const requireBaseModel = @import("model.zig").requireBaseModel;
const requireModel = @import("model.zig").requireModel;
const semanticRowForExpressId = @import("model.zig").semanticRowForExpressId;
const semantic_features_all = @import("types.zig").semantic_features_all;
const unreadableRecord = @import("model.zig").unreadableRecord;
const validSlice = @import("memory.zig").validSlice;
const validateMetadataProjection = @import("metadata_projection.zig").validateMetadataProjection;
const validateOutput = @import("memory.zig").validateOutput;

pub const prepare_flag_render: u32 = 0x01;

pub const prepare_flag_metadata: u32 = 0x02;

pub const prepare_flag_include_subtypes: u32 = 0x04;

pub const prepare_flag_scope_building: u32 = 0x08;

pub const prepare_flag_scope_analytical: u32 = 0x10;

pub const prepare_flag_subtract_openings: u32 = 0x20;

pub const prepare_flag_coordinate_to_origin: u32 = 0x40;

pub const prepare_flag_include_bounds: u32 = 0x80;

pub const prepare_flag_include_normals: u32 = 0x100;
pub const prepare_flag_crease_normals = @import("../geom/prepared_geometry.zig").prepare_flag_crease_normals;

pub const prepare_flag_semantic_index: u32 = 0x200;

pub const prepare_flag_scope_void: u32 = 0x400;

pub const prepare_flag_semantic_tolerant: u32 = 0x800;

const prepare_flags_all = prepare_flag_render |
    prepare_flag_metadata |
    prepare_flag_include_subtypes |
    prepare_flag_scope_building |
    prepare_flag_scope_analytical |
    prepare_flag_subtract_openings |
    prepare_flag_coordinate_to_origin |
    prepare_flag_include_bounds |
    prepare_flag_include_normals |
    prepare_flag_crease_normals |
    prepare_flag_semantic_index |
    prepare_flag_scope_void |
    prepare_flag_semantic_tolerant;

/// Add one generated-schema entity type to the pending metadata projection.
/// The name is copied because the host's scratch block is reused immediately.
pub export fn slopifc_wasm_metadata_project_type(
    handle: u32,
    ptr: [*]const u8,
    len: u32,
) i32 {
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    const name = borrowed(ptr, len) orelse {
        return fail(.invalid_argument, "the projected entity type is empty", .{});
    };
    const type_id = model.schema.entityIndex(name) orelse {
        return fail(.unsupported_projection, "unknown entity type \"{s}\"", .{name});
    };
    if (std.mem.indexOfScalar(u16, model.projection_types.items, type_id) != null) {
        return fail(.invalid_argument, "duplicate projected entity type \"{s}\"", .{name});
    }
    model.projection_types.append(abi_allocator, type_id) catch return outOfMemory();
    return ok;
}

/// Add one named attribute to the pending metadata projection.
pub export fn slopifc_wasm_metadata_project_attribute(
    handle: u32,
    ptr: [*]const u8,
    len: u32,
) i32 {
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    const name = borrowed(ptr, len) orelse {
        return fail(.invalid_argument, "the projected attribute name is empty", .{});
    };
    for (model.projection_attributes.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing, name)) {
            return fail(.invalid_argument, "duplicate projected attribute \"{s}\"", .{name});
        }
    }
    const owned = abi_allocator.dupe(u8, name) catch return outOfMemory();
    model.projection_attributes.append(abi_allocator, owned) catch {
        abi_allocator.free(owned);
        return outOfMemory();
    };
    return ok;
}

/// Prepare the requested data and seal the model.
pub export fn slopifc_wasm_prepare(handle: u32, flags: u32) i32 {
    return prepareSelected(handle, flags, null, .{});
}

/// Configure immutable curve sampling before render preparation; never allocates.
pub export fn slopifc_wasm_curve_quality(handle: u32, chord_error_metres: f64, max_angle_radians: f64, max_segments: u32) i32 {
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.batch_iterator != null) return fail(.invalid_state, "close the batch iterator before configuring curve quality", .{});
    if (model.curve_quality_options != null) return fail(.invalid_state, "curve quality is already configured", .{});
    const options: curve_quality.Options = .{
        .chord_error_metres = chord_error_metres,
        .max_angle_radians = max_angle_radians,
        .max_segments = max_segments,
    };
    options.validate() catch return fail(.invalid_argument, "invalid curve sampling error, angle or segment cap", .{});
    model.curve_quality_options = options;
    return ok;
}

/// Configure bounded coverage while open. No allocation in mode 0 (off).
pub export fn slopifc_wasm_geometry_diagnostics(handle: u32, mode: u32, capacity: u32) i32 {
    const model = switch (requireModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (mode > 2 or (mode == 0 and capacity != 0) or model.geometry_diagnostics != null or capacity > std.math.maxInt(usize) / @sizeOf(geometry_report.diagnostics.Record))
        return fail(.invalid_argument, "invalid geometry diagnostic options", .{});
    if (mode != 0) model.geometry_diagnostics = geometry_report.Owned.create(abi_allocator, if (mode == 1) .best_effort else .strict, capacity) catch return outOfMemory();
    return ok;
}

/// Read already-serialized coverage on success or failure; never allocates.
pub export fn slopifc_wasm_geometry_report(handle: u32, out: *align(1) Span) i32 {
    if (validateOutput(Span, out, "out is not 4-byte aligned")) |status| return status;
    out.* = .{};
    const model = switch (requireModel(handle, &.{ .open, .preparing, .sealed })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const owned = model.geometry_diagnostics orelse return ok;
    const bytes = owned.json_bytes orelse return if (model.state == .open)
        fail(.invalid_state, "geometry report has not been prepared", .{})
    else
        outOfMemory();
    out.* = Span.of(bytes);
    return ok;
}

/// IDs affect render products only, leaving metadata and dependencies unchanged.
pub export fn slopifc_wasm_prepare_selected(handle: u32, flags: u32, ids: ?[*]align(1) const u64, count: u32) i32 {
    if (flags & prepare_flag_render == 0)
        return fail(.invalid_argument, "geometry selection requires render preparation", .{});
    const selected: []const u64 = if (count == 0) &.{} else blk: {
        const ptr = ids orelse return fail(.invalid_argument, "null selected IDs", .{});
        if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
            return fail(.invalid_argument, "invalid selected IDs", .{});
        break :blk @alignCast(ptr[0..count]);
    };
    return prepareSelected(handle, flags, selected, .{});
}

/// Null IDs mean all products. A non-null empty selection means none.
pub export fn slopifc_wasm_prepare_representation(handle: u32, flags: u32, ids: ?[*]align(1) const u64, count: u32, wire: ?*align(1) const representation.Wire) i32 {
    if (flags & prepare_flag_render == 0 or (ids == null and count != 0))
        return fail(.invalid_argument, "invalid representation preparation", .{});
    const selector = representation.Wire.read(wire) catch return fail(.invalid_argument, "invalid representation selector", .{});
    const selected: ?[]const u64 = if (ids) |ptr| blk: {
        if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !validSlice(u64, ptr, count))
            return fail(.invalid_argument, "invalid selected IDs", .{});
        break :blk @alignCast(ptr[0..count]);
    } else null;
    return prepareSelected(handle, flags, selected, selector);
}

fn prepareSelected(handle: u32, flags: u32, selected: ?[]const u64, selector: Selector) i32 {
    const status = prepareSelectedImpl(handle, flags, selected, selector);
    const model = switch (requireModel(handle, &.{ .open, .preparing })) {
        .status => return status,
        .model => |m| m,
    };
    // A preflight rejection leaves the raw model retryable. Do not cache a
    // report before any work, or a later successful prepare would expose it.
    if (model.state == .open) return status;
    if (model.geometry_diagnostics) |owned| {
        if (status == @backingInt(Status.out_of_memory)) owned.report.fatal(.out_of_memory);
        if (status == @backingInt(Status.range)) owned.report.fatal(.resource_limit);
        _ = owned.json() catch {
            // Preserve the primary geometry error. The report getter will signal
            // that its serialization also failed, without allocating after seal.
            return if (status != ok) status else outOfMemory();
        };
    }
    if (status == ok) model.state = .sealed;
    return status;
}

fn prepareSelectedImpl(handle: u32, flags: u32, selected: ?[]const u64, selector: Selector) i32 {
    const model = switch (requireBaseModel(handle, &.{.open})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.batch_iterator != null) return fail(.invalid_state, "close the batch iterator before preparation", .{});
    // Sealing would make an unsaved header stamp unsaveable. Same literal as
    // slopifc_wasm_edit_require_base so the data segment doesn't grow.
    if (model.overlay) |overlay| {
        if (overlay.headerChanged(model.editBase(), overlay.saved_header))
            return fail(.invalid_state, "operation requires the immutable base; an edit overlay exists", .{});
    }
    if (flags & ~prepare_flags_all != 0) {
        return fail(.invalid_argument, "unknown prepare flags 0x{x}", .{flags});
    }
    if (flags & prepare_flag_render == 0) {
        if (model.geometry_diagnostics != null)
            return fail(.invalid_argument, "geometry diagnostics require render preparation", .{});
        if (model.curve_quality_options != null and !model.curve_quality_used_by_batches)
            return fail(.invalid_argument, "curve quality requires render preparation", .{});
    }
    if (flags & (prepare_flag_render | prepare_flag_metadata | prepare_flag_semantic_index) == 0) {
        return fail(.invalid_argument, "prepare requires render, metadata, or semantic index", .{});
    }
    if (flags & prepare_flag_include_subtypes != 0 and
        flags & prepare_flag_metadata == 0)
    {
        return fail(.invalid_argument, "includeSubtypes requires metadata", .{});
    }
    if (flags & prepare_flag_semantic_tolerant != 0 and
        flags & prepare_flag_semantic_index == 0)
    {
        return fail(.invalid_argument, "semantic tolerance requires semantic index", .{});
    }
    const render_options = flags & (prepare_flag_scope_building |
        prepare_flag_scope_analytical |
        prepare_flag_scope_void |
        prepare_flag_subtract_openings |
        prepare_flag_coordinate_to_origin |
        prepare_flag_include_bounds |
        prepare_flag_include_normals |
        prepare_flag_crease_normals);
    if (flags & prepare_flag_render == 0 and render_options != 0) {
        return fail(.invalid_argument, "render options require render preparation", .{});
    }
    if (flags & prepare_flag_render != 0 and
        flags & (prepare_flag_scope_building | prepare_flag_scope_analytical | prepare_flag_scope_void) == 0)
    {
        return fail(.invalid_argument, "render preparation requires at least one scope", .{});
    }

    model.state = .preparing;
    const include_subtypes = flags & prepare_flag_include_subtypes != 0;
    // Resolve column shapes before expensive tessellation. This catches an
    // invalid projection without retaining full metadata alongside geometry.
    if (flags & prepare_flag_metadata != 0) {
        validateMetadataProjection(model, include_subtypes) catch |err| {
            return switch (err) {
                error.OutOfMemory => outOfMemory(),
                error.UnsupportedProjection => @backingInt(Status.unsupported_projection),
                error.IntegerRange => @backingInt(Status.range),
            };
        };
    }
    if (flags & prepare_flag_semantic_index != 0) {
        const status = rebuildSemanticIndex(model, flags & prepare_flag_semantic_tolerant != 0);
        if (status != ok) return status;
    }
    if (flags & prepare_flag_render != 0) {
        var failure: GeometryFailure = .{};
        buildRender(model, flags, selected, selector, &failure) catch |err| {
            return switch (err) {
                error.OutOfMemory => outOfMemory(),
                error.Parse => if (model.projection_file) |file| unreadableRecord(file) else fail(.parse, "could not parse IFC geometry input", .{}),
                // Render byte/count limits, or a strict per-product work limit.
                error.GeometryTooLarge => blk: {
                    const desc: ?[]const u8 = switch (failure.detail) {
                        .product_scratch_limit => "96 MiB per-product scratch limit",
                        .product_mesh_limit => "128 MiB per-product mesh limit",
                        .sweep_intersection_limit => "swept-disk intersection-pair limit (about 2,828 segments)",
                        else => null,
                    };
                    if (failure.product_id != 0) {
                        break :blk if (desc) |d|
                            fail(.range, "geometry preparation exceeded {s} at IFC #{d} (item #{d})", .{ d, failure.product_id, failure.item_id })
                        else
                            fail(.range, "geometry preparation exceeded a per-product resource limit at IFC #{d} (item #{d}); adjust curveQuality or select fewer products", .{ failure.product_id, failure.item_id });
                    }
                    break :blk fail(.range, "geometry preparation exceeded the 512 MiB render data limit; adjust curveQuality, select fewer products or use iterGeometry", .{});
                },
                else => if (failure.product_id != 0)
                    fail(.geometry, "geometry preparation failed: {s} at IFC #{d} (item #{d})", .{ @errorName(err), failure.product_id, failure.item_id })
                else
                    fail(.geometry, "geometry preparation failed: {s}", .{@errorName(err)}),
            };
        };
    }
    if (flags & prepare_flag_metadata != 0) {
        buildMetadata(model, include_subtypes) catch |err| {
            // A failed prepare is terminal; the host closes the model next.
            return switch (err) {
                error.OutOfMemory => outOfMemory(),
                error.UnsupportedProjection => @backingInt(Status.unsupported_projection),
                error.IntegerRange => @backingInt(Status.range),
            };
        };
    }
    wasm_memory.statics.error_len = 0;
    _ = noteWasmPages();
    return ok;
}

/// Product and item attributed to a terminal preparation error, if known.
const GeometryFailure = struct {
    product_id: u64 = 0,
    item_id: u64 = 0,
    detail: geometry_report.diagnostics.Detail = .unspecified,
};

fn buildRender(model: *Model, flags: u32, selected: ?[]const u64, selector: Selector, failure: *GeometryFailure) render_impl.BuildError!void {
    const geom_file = model.projection(false) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Parse;
    geom_file.usable(if (model.geometry_diagnostics) |owned| owned.report.mode == .best_effort else false) catch return error.Parse;
    // Diagnostics off prepares as best effort; this summary only names a failure.
    var unreported: geometry_report.diagnostics.Report = .{};
    const report = if (model.geometry_diagnostics) |owned| &owned.report else &unreported;
    var result = render_impl.buildSelectedWithFrame(abi_allocator, geom_file, model, flags, null, selected, report, model.curve_quality_options, .{ .clash_translations = model.semantic_index != null }, false, selector) catch |err| {
        failure.* = .{ .product_id = report.failure_product_id, .item_id = report.failure_item_id, .detail = report.failure_detail };
        return switch (err) {
            error.Cancelled => unreachable,
            else => |e| e,
        };
    };
    errdefer result.render_storage.deinit(abi_allocator);
    const storage = &result.render_storage;
    const vertex_chunks = storage.vertex_chunks.spans;
    const chunks = try abi_allocator.alloc(Span, vertex_chunks.len + storage.index_chunks.spans.len);
    for (vertex_chunks, chunks[0..vertex_chunks.len]) |span, *out| out.* = wasmSpan(span);
    for (storage.index_chunks.spans, chunks[vertex_chunks.len..]) |span, *out| out.* = wasmSpan(span);
    inline for (@typeInfo(render_impl.Result).@"struct".field_names) |field_name| {
        if (comptime !std.mem.eql(u8, field_name, "render")) @field(model, field_name) = @field(result, field_name);
    }
    model.render = .{
        .vertex_chunks = Span.ofSlice(Span, chunks[0..vertex_chunks.len]),
        .index_chunks = Span.ofSlice(Span, chunks[vertex_chunks.len..]),
    };
    inline for (@typeInfo(@TypeOf(result.render)).@"struct".field_names) |name| {
        // The product counts stay in `model.products`; this ABI has no field for them yet.
        if (comptime @hasField(@TypeOf(model.render), name) and !std.mem.eql(u8, name, "abi_version") and !std.mem.eql(u8, name, "descriptor_size") and !std.mem.eql(u8, name, "vertex_chunks") and !std.mem.eql(u8, name, "index_chunks")) {
            const value = @field(result.render, name);
            @field(model.render, name) = if (comptime @TypeOf(value) == NativeSpan) wasmSpan(value) else value;
        }
    }
    model.render_chunks = chunks;
    model.render_prepared = true;
}

fn wasmSpan(span: NativeSpan) Span {
    return .{ .ptr = if (span.ptr) |p| offsetOf(p) else 0, .len = @intCast(span.len) };
}

/// Offset of the sealed metadata descriptor. Valid until the model closes.
pub export fn slopifc_wasm_metadata_descriptor(handle: u32, out_ptr: *align(1) u32) i32 {
    if (validateOutput(u32, out_ptr, "out_ptr is not 4-byte aligned")) |status| {
        return status;
    }
    const model = switch (requireBaseModel(handle, &.{.sealed})) {
        .status => |s| return s,
        .model => |m| m,
    };
    out_ptr.* = offsetOf(&model.metadata);
    return ok;
}

/// Offset of the sealed render descriptor. Valid until the model closes.
pub export fn slopifc_wasm_render_descriptor(handle: u32, out_ptr: *align(1) u32) i32 {
    if (validateOutput(u32, out_ptr, "out_ptr is not 4-byte aligned")) |status| {
        return status;
    }
    const model = switch (requireBaseModel(handle, &.{.sealed})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (!model.render_prepared) {
        return fail(.invalid_state, "render data was not prepared", .{});
    }
    out_ptr.* = offsetOf(&model.render);
    return ok;
}

/// Offset of the sealed semantic relationship descriptor. Valid until close.
pub export fn slopifc_wasm_semantic_index_descriptor(handle: u32, out_ptr: *align(1) u32) i32 {
    if (validateOutput(u32, out_ptr, "out_ptr is not 4-byte aligned")) |status| {
        return status;
    }
    const model = switch (requireModel(handle, &.{ .sealed, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    // A sealed descriptor retains the base-only contract. Editing descriptors
    // are rebuilt explicitly over the current semantic source before copying.
    if (model.state == .sealed) {
        if (model.baseReadStatus()) |status| return status;
    }
    if (model.semantic_index == null) {
        return fail(.invalid_state, "semantic relationship index was not prepared", .{});
    }
    out_ptr.* = offsetOf(&model.semantic_descriptor);
    return ok;
}

fn rebuildSemanticIndex(model: *Model, tolerant: bool) i32 {
    var diagnostic: semantic.BuildDiagnostic = .{};
    const result = if (model.overlay != null)
        SemanticRelationIndex.initSource(abi_allocator, model.schema.bound.?, .{ .overlay = model.semanticSource() }, .{ .skip_omitted_subjects = tolerant }, &diagnostic)
    else
        SemanticRelationIndex.initWithOptionsAndDiagnostic(
            abi_allocator,
            model.schema.bound.?,
            model.recordStore(),
            .{
                .context = model,
                .rowForExpressIdFn = semanticRowForExpressId,
            },
            .{
                .skip_omitted_subjects = tolerant,
            },
            &diagnostic,
        );
    const index = result catch |err| {
        return switch (err) {
            error.OutOfMemory => outOfMemory(),
            error.ResourceLimit => fail(
                .range,
                "semantic relationship index exceeds ABI u32 limits",
                .{},
            ),
            else => if (diagnostic.entity_index) |entity_index|
                fail(
                    .parse,
                    "could not build semantic relationship index near IFC #{d}, entity index {d}, attribute {d}: {s}",
                    .{
                        diagnostic.express_id orelse 0,
                        entity_index,
                        diagnostic.attribute_index orelse 0,
                        @errorName(err),
                    },
                )
            else
                fail(
                    .parse,
                    "could not build semantic relationship index: {s}",
                    .{@errorName(err)},
                ),
        };
    };
    model.semantic_index = index;
    const retained = &model.semantic_index.?;
    model.semantic_descriptor = .{
        .feature_flags = semantic_features_all,
        .subject_count = @intCast(retained.subject_entity_indices.len),
        .edge_count = @intCast(retained.edgeCount()),
        .skipped_omitted_subject_count = retained.skipped_omitted_subject_count,
        .subject_entity_indices = Span.ofSlice(u32, retained.subject_entity_indices),
        .edge_offsets = Span.ofSlice(u32, retained.edge_offsets),
        .target_entity_indices = Span.ofSlice(u32, retained.target_entity_indices),
        .edge_kinds = Span.ofSlice(semantic.SemanticEdgeKind, retained.edge_kinds),
    };
    return ok;
}

/// Session has copied its snapshot and drained every borrower before this call.
pub export fn slopifc_wasm_edit_enter(handle: u32, retain_projection: u32) i32 {
    @import("../edit/memory.zig").last_request = 0;
    const model = switch (requireModel(handle, &.{.sealed})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (retain_projection > 1 or model.batch_iterator != null) return fail(.invalid_state, "invalid editing transition", .{});
    if (retain_projection == 0) model.clearProjection();
    const origin = model.render_storage.model_origin;
    if (retain_projection != 0) model.render_storage.model_origin = &.{};
    model.render_storage.deinit(abi_allocator);
    if (retain_projection != 0) model.render_storage.model_origin = origin;
    model.render = .{};
    abi_allocator.free(model.render_chunks);
    model.render_chunks = &.{};
    model.render_prepared = false;
    model.render_data_bytes = 0;
    model.render_capacity_bytes = 0;
    abi_allocator.free(model.entity_indices);
    abi_allocator.free(model.metadata_express_ids);
    abi_allocator.free(model.metadata_type_ids);
    for (model.column_storage.items) |*column| column.deinit();
    model.column_storage.deinit(abi_allocator);
    abi_allocator.free(model.column_descriptors);
    model.entity_indices = &.{};
    model.metadata_express_ids = &.{};
    model.metadata_type_ids = &.{};
    model.column_storage = .empty;
    model.column_descriptors = &.{};
    model.metadata = .{};
    releaseSemanticIndex(model);
    if (model.geometry_diagnostics) |report| report.destroy();
    model.geometry_diagnostics = null;
    model.curve_quality_used_by_batches = false;
    model.state = .editing;
    return ok;
}

fn releaseSemanticIndex(model: *Model) void {
    if (model.semantic_index) |*index| index.deinit();
    model.semantic_index = null;
    model.semantic_descriptor = .{};
    if (model.semantic_queries) |context| {
        context.deinit();
        abi_allocator.destroy(context);
    }
    model.semantic_queries = null;
}

/// Rebuild/copy/release seam. Descriptor is borrowed only until the next call.
/// mode 0 releases all index owners; 1 builds strict, 2 builds tolerant.
pub export fn slopifc_wasm_edit_index(handle: u32, mode: u32) i32 {
    @import("../edit/memory.zig").last_request = 0;
    const model = switch (requireModel(handle, &.{.editing})) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (mode > 2) return fail(.invalid_argument, "invalid editing index mode", .{});
    releaseSemanticIndex(model);
    if (mode == 0) return ok;
    return rebuildSemanticIndex(model, mode == 2);
}
