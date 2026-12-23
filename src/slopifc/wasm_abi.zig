//! Browser-facing WASM ABI for `@aectooling/slopifc-wasm`.
//!
//! This is deliberately *not* the C ABI. Hosts here are JavaScript, so the ABI
//! trades NUL-terminated allocated strings for borrowed `(offset, length)`
//! spans, returns bulk data as descriptor structs that decode into typed-array
//! views, and enforces a model state machine so those views can be zero-copy.
//!
//! The normative contract — integer widths, status codes, state transitions,
//! close/detachment order and every descriptor's byte layout — lives in
//! `docs/spec-wasm-package-abi.md`. Changing anything here without changing
//! that document is a bug.
//!
//! Lifecycle: `open -> preparing -> sealed -> closed`. One WASM instance owns
//! at most one model, so the handle is a validity token rather than a registry
//! key. Every allocation happens before sealing; a sealed model answers only
//! from memory it already owns, which is what makes the exposed typed-array
//! views safe to retain.

// Preserve discovery of core conversion dependencies before the ABI modules.
// This import previously lived in types.zig despite using none of its types.
comptime {
    _ = @import("conversion.zig");
}

// Keep the Zig descriptor API available to the package layout probe.
pub const abi_version = @import("wasm/types.zig").abi_version;
// The standalone read-guard driver imports the same session exports without
// linking the Compare object.
pub const slopifc_compare_linked = true;
pub const bim_dependencies = @import("edit/bim_host.zig");
pub const unresolved_entity_index = @import("wasm/types.zig").unresolved_entity_index;
pub const Status = @import("wasm/types.zig").Status;
pub const State = @import("wasm/types.zig").State;
pub const Span = @import("wasm/types.zig").Span;
pub const ModelInfo = @import("wasm/types.zig").ModelInfo;
pub const MemoryStats = @import("wasm/types.zig").MemoryStats;
pub const MetadataDescriptor = @import("wasm/types.zig").MetadataDescriptor;
pub const semantic_feature_definitions = @import("wasm/types.zig").semantic_feature_definitions;
pub const semantic_feature_material = @import("wasm/types.zig").semantic_feature_material;
pub const semantic_feature_type = @import("wasm/types.zig").semantic_feature_type;
pub const semantic_feature_spatial = @import("wasm/types.zig").semantic_feature_spatial;
pub const semantic_feature_aggregate = @import("wasm/types.zig").semantic_feature_aggregate;
pub const semantic_features_all = @import("wasm/types.zig").semantic_features_all;
pub const SemanticIndexDescriptor = @import("wasm/types.zig").SemanticIndexDescriptor;
pub const RenderDescriptor = @import("wasm/types.zig").RenderDescriptor;
pub const render_feature_chunk_counts = @import("wasm/types.zig").render_feature_chunk_counts;
pub const ColumnDescriptor = @import("wasm/types.zig").ColumnDescriptor;
pub const ValueDescriptor = @import("wasm/types.zig").ValueDescriptor;
pub const ConversionInfo = @import("wasm/types.zig").ConversionInfo;
pub const convert_flag_scope_building = @import("wasm/output_exports.zig").convert_flag_scope_building;
pub const convert_flag_scope_analytical = @import("wasm/output_exports.zig").convert_flag_scope_analytical;
pub const convert_flag_scope_void = @import("wasm/output_exports.zig").convert_flag_scope_void;
pub const convert_flag_subtract_openings = @import("wasm/output_exports.zig").convert_flag_subtract_openings;
pub const prepare_flag_render = @import("wasm/prepare_exports.zig").prepare_flag_render;
pub const prepare_flag_metadata = @import("wasm/prepare_exports.zig").prepare_flag_metadata;
pub const prepare_flag_include_subtypes = @import("wasm/prepare_exports.zig").prepare_flag_include_subtypes;
pub const prepare_flag_scope_building = @import("wasm/prepare_exports.zig").prepare_flag_scope_building;
pub const prepare_flag_scope_analytical = @import("wasm/prepare_exports.zig").prepare_flag_scope_analytical;
pub const prepare_flag_subtract_openings = @import("wasm/prepare_exports.zig").prepare_flag_subtract_openings;
pub const prepare_flag_coordinate_to_origin = @import("wasm/prepare_exports.zig").prepare_flag_coordinate_to_origin;
pub const prepare_flag_include_bounds = @import("wasm/prepare_exports.zig").prepare_flag_include_bounds;
pub const prepare_flag_include_normals = @import("wasm/prepare_exports.zig").prepare_flag_include_normals;
pub const prepare_flag_semantic_index = @import("wasm/prepare_exports.zig").prepare_flag_semantic_index;
pub const prepare_flag_scope_void = @import("wasm/prepare_exports.zig").prepare_flag_scope_void;
pub const prepare_flag_semantic_tolerant = @import("wasm/prepare_exports.zig").prepare_flag_semantic_tolerant;
pub const ValueCursor = @import("wasm/types.zig").ValueCursor;
pub const EditSummary = @import("wasm/types.zig").EditSummary;
pub const serializer_dependencies = @import("serializers/host.zig");
pub const edit_cold_dependencies = @import("edit/cold_host.zig");
pub const root_cold_dependencies = @import("cold_host.zig");

// Import each export group from the canonical WASM build root.
comptime {
    _ = @import("wasm/types.zig");
    _ = @import("wasm/memory.zig");
    _ = @import("wasm/model.zig");
    _ = @import("wasm/session_exports.zig");
    _ = @import("wasm/output_exports.zig");
    _ = @import("wasm/prepare_exports.zig");
    _ = @import("wasm/metadata_projection.zig");
    _ = @import("wasm/entity_exports.zig");
    _ = @import("wasm/schema_exports.zig");
    _ = @import("wasm/batch_exports.zig");
    _ = @import("wasm/live_exports.zig");
    _ = @import("wasm/refresh_exports.zig");
    _ = @import("wasm/view_exports.zig");
    _ = @import("wasm/transform_exports.zig");
    _ = @import("wasm/validate_exports.zig");
    // M7 C1b: the Compare object links separately (build.zig); the main
    // module carries only its bridge.
    _ = @import("wasm/compare_bridge.zig");
}

// Test helpers depend on exports; production modules never import them.
comptime {
    if (@import("builtin").is_test) {
        _ = @import("wasm/page_heap.zig");
        _ = @import("wasm/entity_exports_test.zig");
        _ = @import("wasm/edit_exports_test.zig");
        _ = @import("wasm/overlay_test.zig");
        _ = @import("wasm/prepare_exports_test.zig");
        _ = @import("wasm/session_exports_test.zig");
        _ = @import("wasm/compare_exports_test.zig");
    }
}

pub const PolyContext = @import("geom/geom.zig").PolyContext;
