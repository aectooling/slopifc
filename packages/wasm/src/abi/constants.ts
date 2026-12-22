/** ABI values that public tables and viewers read, apart from the adapter so that using one does not load it. */

/** ABI version this package speaks. Bump on any layout or status-code change. */
export const SLOPIFC_WASM_ABI_VERSION = 11
/** Semantic index descriptor feature flags. */
export const SEMANTIC_FEATURE_DEFINITIONS = 0x01
export const SEMANTIC_FEATURE_MATERIAL = 0x02
export const SEMANTIC_FEATURE_TYPE = 0x04
export const SEMANTIC_FEATURE_SPATIAL = 0x08
export const SEMANTIC_FEATURE_AGGREGATE = 0x10
export const SEMANTIC_FEATURE_ALL =
  SEMANTIC_FEATURE_DEFINITIONS |
  SEMANTIC_FEATURE_MATERIAL |
  SEMANTIC_FEATURE_TYPE |
  SEMANTIC_FEATURE_SPATIAL |
  SEMANTIC_FEATURE_AGGREGATE
/** Semantic edge-kind discriminants. */
export const SEMANTIC_EDGE_PROPERTY_DEFINITION = 0
export const SEMANTIC_EDGE_QUANTITY_DEFINITION = 1
export const SEMANTIC_EDGE_MATERIAL_ASSIGNMENT = 2
export const SEMANTIC_EDGE_TYPE_ASSIGNMENT = 3
export const SEMANTIC_EDGE_SPATIAL_CONTAINER = 4
export const SEMANTIC_EDGE_AGGREGATE_PARENT = 5
/** Instance and batch flag bits. */
export const INSTANCE_FLAG_MIRRORED = 0x01
export const INSTANCE_FLAG_TRANSPARENT = 0x02
export const INSTANCE_FLAG_NO_INSTANCING = 0x04
export const INSTANCE_FLAG_HIDDEN = 0x08
