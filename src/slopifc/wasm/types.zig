//! WASM ABI types, flags and descriptor layout assertions.
//! Moved from src/slopifc/wasm_abi.zig.

const std = @import("std");
pub const is_wasm = @import("base_types.zig").is_wasm;
pub const Status = @import("base_types.zig").Status;

const addressOf = @import("memory.zig").addressOf;
const offsetOf = @import("memory.zig").offsetOf;

pub const abi_version: u32 = 11;

/// The one handle this instance ever hands out. Zero is always invalid.
pub const model_handle: u32 = 1;

/// `entityIndex` sentinel for "present, but not resolvable to an entity".
pub const unresolved_entity_index: u32 = 0xffff_ffff;

pub const State = enum(u32) { open = 0, preparing = 1, sealed = 2, closed = 3, editing = 4 };

pub const ok = @backingInt(Status.ok);

// ---------------------------------------------------------------------------
// Descriptors (spec section 8). Layout is load-bearing: the comptime asserts
// below check sizes and selected offsets; packages/wasm/tests/abi-layout.test.ts
// checks every field against wasm32 Zig layouts and the TypeScript decoders.
// ---------------------------------------------------------------------------

/// `(byte offset, element count)`. `ptr == 0 and len == 0` means absent.
pub const Span = extern struct {
    ptr: u32 = 0,
    len: u32 = 0,

    pub fn of(data: []const u8) Span {
        if (data.len == 0) return .{};
        return .{ .ptr = offsetOf(data.ptr), .len = @intCast(data.len) };
    }

    pub fn ofSlice(comptime T: type, items: []const T) Span {
        if (items.len == 0) return .{};
        return .{ .ptr = offsetOf(items.ptr), .len = @intCast(items.len) };
    }

    /// The bytes an outgoing span refers to. Used by the tests and by nothing
    /// else: the host decodes spans itself.
    pub fn bytes(self: Span) []const u8 {
        if (self.len == 0) return &.{};
        const base: [*]const u8 = @ptrFromInt(addressOf(self.ptr));
        return base[0..self.len];
    }
};

pub const ModelInfo = extern struct {
    abi_version: u32 = abi_version,
    descriptor_size: u32 = @sizeOf(ModelInfo),
    state: u32 = 0,
    entity_count: u32 = 0,
    source_byte_length: u32 = 0,
    schema: Span = .{},
    slot_high_water: u32 = 0,
};

pub const MemoryStats = extern struct {
    abi_version: u32 = abi_version,
    descriptor_size: u32 = @sizeOf(MemoryStats),
    wasm_pages_current: u32 = 0,
    wasm_pages_high_water: u32 = 0,
    source_bytes: u32 = 0,
    owned_source_bytes: u32 = 0,
    record_index_bytes: u32 = 0,
    express_id_width: u32 = 0,
    entity_count: u32 = 0,
    prepare_scratch_high_water_bytes: u32 = 0,
    shared_cache_retained_bytes: u32 = 0,
    shared_cache_hits: u32 = 0,
    shared_cache_misses: u32 = 0,
    shared_cache_evictions: u32 = 0,
    render_data_bytes: u32 = 0,
    render_capacity_bytes: u32 = 0,
    semantic_index_retained_bytes: u32 = 0,
    semantic_edge_count: u32 = 0,
    /// Retained edit history bytes (saturating); zero before the first edit.
    reserved0: u32 = 0,
};

pub const MetadataDescriptor = extern struct {
    abi_version: u32 = abi_version,
    descriptor_size: u32 = @sizeOf(MetadataDescriptor),
    row_count: u32 = 0,
    column_count: u32 = 0,
    entity_indices: Span = .{},
    express_ids: Span = .{},
    type_ids: Span = .{},
    columns: u32 = 0,
    reserved0: u32 = 0,
};

pub const semantic_feature_definitions: u32 = 0x01;

pub const semantic_feature_material: u32 = 0x02;

pub const semantic_feature_type: u32 = 0x04;

pub const semantic_feature_spatial: u32 = 0x08;

pub const semantic_feature_aggregate: u32 = 0x10;

pub const semantic_features_all: u32 = semantic_feature_definitions |
    semantic_feature_material |
    semantic_feature_type |
    semantic_feature_spatial |
    semantic_feature_aggregate;

pub const SemanticIndexDescriptor = extern struct {
    abi_version: u32 = abi_version,
    descriptor_size: u32 = @sizeOf(SemanticIndexDescriptor),
    feature_flags: u32 = 0,
    subject_count: u32 = 0,
    edge_count: u32 = 0,
    skipped_omitted_subject_count: u32 = 0,
    subject_entity_indices: Span = .{},
    edge_offsets: Span = .{},
    target_entity_indices: Span = .{},
    edge_kinds: Span = .{},
};

pub const RenderDescriptor = extern struct {
    abi_version: u32 = abi_version,
    descriptor_size: u32 = @sizeOf(RenderDescriptor),
    feature_flags: u32 = 0,
    vertex_stride: u32 = 6,
    vertex_data: Span = .{},
    indices: Span = .{},
    geometry_count: u32 = 0,
    instance_count: u32 = 0,
    batch_count: u32 = 0,
    material_count: u32 = 0,
    entity_count: u32 = 0,
    reserved0: u32 = 0,
    geometry_vertex_offsets: Span = .{},
    geometry_vertex_counts: Span = .{},
    geometry_index_offsets: Span = .{},
    geometry_index_counts: Span = .{},
    geometry_bounds: Span = .{},
    geometry_representation_item_ids: Span = .{},
    instance_geometry_indices: Span = .{},
    instance_material_indices: Span = .{},
    instance_entity_indices: Span = .{},
    instance_matrices: Span = .{},
    instance_flags: Span = .{},
    batch_geometry_indices: Span = .{},
    batch_material_indices: Span = .{},
    batch_instance_offsets: Span = .{},
    batch_instance_counts: Span = .{},
    batch_flags: Span = .{},
    material_rgba: Span = .{},
    material_name_data: Span = .{},
    material_name_offsets: Span = .{},
    entity_express_ids: Span = .{},
    entity_type_ids: Span = .{},
    model_origin: Span = .{},
    world_from_model: Span = .{},
    model_bounds: Span = .{},
    vertex_chunks: Span = .{},
    index_chunks: Span = .{},
    geometry_vertex_chunk_indices: Span = .{},
    geometry_index_chunk_indices: Span = .{},
};

/// Batch descriptors expose chunk counts; hosts query spans through batch_chunk.
pub const render_feature_chunk_counts: u32 = 0x02;

pub const ColumnDescriptor = extern struct {
    kind: u32 = 0,
    flags: u32 = 0,
    name: Span = .{},
    present: Span = .{},
    values: Span = .{},
    aux0: Span = .{},
    aux1: Span = .{},
    reserved0: u32 = 0,
    reserved1: u32 = 0,
};

/// One decoded attribute value. `child_count` is non-zero only for lists and
/// typed wrappers; their elements are reached by extending the lookup path.
pub const ValueDescriptor = extern struct {
    kind: u32 = 0,
    child_count: u32 = 0,
    integer: i64 = 0,
    real: f64 = 0,
    /// Decoded string, enum name or typed-wrapper type name. Borrowed until the
    /// next ABI call on this instance.
    text: Span = .{},
    express_id: u64 = 0,
    entity_index: u32 = unresolved_entity_index,
    /// Bit 0: a validated flat aggregate with at most 16 scalar children and
    /// 512 source bytes. Other bits are reserved. Introduced in ABI 9.
    flags: u32 = 0,
    bit_length: u64 = 0,
};

/// Summary for a completed conversion. Output bytes are delivered through the
/// host callback rather than retained in linear memory.
pub const ConversionInfo = extern struct {
    abi_version: u32 = abi_version,
    descriptor_size: u32 = @sizeOf(ConversionInfo),
    format: u32 = 0,
    step_mode: u32 = 0,
    main_bytes_low: u32 = 0,
    main_bytes_high: u32 = 0,
    sidecar_bytes_low: u32 = 0,
    sidecar_bytes_high: u32 = 0,
    attempted: u32 = 0,
    exported: u32 = 0,
    skipped: u32 = 0,
    reserved0: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Span) == 8);
    std.debug.assert(@sizeOf(ModelInfo) == 32);
    std.debug.assert(@sizeOf(MemoryStats) == 76);
    std.debug.assert(@sizeOf(MetadataDescriptor) == 48);
    std.debug.assert(@sizeOf(SemanticIndexDescriptor) == 56);
    std.debug.assert(@sizeOf(RenderDescriptor) == 280);
    std.debug.assert(@sizeOf(ColumnDescriptor) == 56);
    std.debug.assert(@sizeOf(ValueDescriptor) == 56);
    std.debug.assert(@sizeOf(ConversionInfo) == 48);
    std.debug.assert(@offsetOf(MetadataDescriptor, "columns") == 40);
    std.debug.assert(@offsetOf(MemoryStats, "semantic_index_retained_bytes") == 64);
    std.debug.assert(@offsetOf(MemoryStats, "semantic_edge_count") == 68);
    std.debug.assert(@offsetOf(MemoryStats, "reserved0") == 72);
    std.debug.assert(@offsetOf(SemanticIndexDescriptor, "subject_entity_indices") == 24);
    std.debug.assert(@offsetOf(SemanticIndexDescriptor, "edge_offsets") == 32);
    std.debug.assert(@offsetOf(SemanticIndexDescriptor, "target_entity_indices") == 40);
    std.debug.assert(@offsetOf(SemanticIndexDescriptor, "edge_kinds") == 48);
    std.debug.assert(@offsetOf(RenderDescriptor, "geometry_vertex_offsets") == 56);
    std.debug.assert(@offsetOf(RenderDescriptor, "model_bounds") == 240);
    std.debug.assert(@offsetOf(ColumnDescriptor, "present") == 16);
    std.debug.assert(@offsetOf(ColumnDescriptor, "values") == 24);
    std.debug.assert(@offsetOf(ValueDescriptor, "text") == 24);
    std.debug.assert(@offsetOf(ValueDescriptor, "express_id") == 32);
    std.debug.assert(@offsetOf(ValueDescriptor, "entity_index") == 40);
    std.debug.assert(@offsetOf(ValueDescriptor, "flags") == 44);
    std.debug.assert(@offsetOf(ValueDescriptor, "bit_length") == 48);
}

/// States in which lazy entity reads are legal. Reads do not borrow prepared storage.
pub const readable: []const State = &.{ .open, .sealed, .editing };

/// Region-relative byte range for a forward attribute token stream. Host-owned
/// cursors need no model allocation; revision changes invalidate them.
pub const ValueCursor = extern struct {
    offset: u32 = 0,
    end: u32 = 0,
    /// 0 = immutable source; n+1 = overlay arena chunk n.
    region: u32 = 0,
    generation: u32 = 0,
    revision: u64 = 0,
};

pub const EditSummary = extern struct {
    revision: u64 = 0,
    touched_count: u32 = 0,
    /// Bit 0: relationships changed; bit 1: geometry may be stale.
    flags: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(ValueCursor) == 24);
    std.debug.assert(@offsetOf(ValueCursor, "region") == 8);
    std.debug.assert(@offsetOf(ValueCursor, "revision") == 16);
    std.debug.assert(@sizeOf(EditSummary) == 16);
    std.debug.assert(@offsetOf(EditSummary, "flags") == 12);
}

/// Additive v1 layout: seven little-endian u32 fields, 28 bytes.
pub const BatchOptionsV1 = extern struct {
    version: u32,
    target_bytes: u32,
    output_limit_bytes: u32,
    scratch_limit_bytes: u32,
    context_limit_bytes: u32,
    cache_limit_bytes: u32,
    mode: u32,
};
