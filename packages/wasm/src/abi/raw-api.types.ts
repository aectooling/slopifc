/** Caller-owned route slots, filled by the property transaction's native output. */
export interface RawEditPropertyRoute { expressID: bigint; propertySet: bigint; property: bigint }

import type { Span } from './memory-views.types.js'

export interface RawRenderDescriptor {
  featureFlags: number
  vertexStride: number
  vertexData: Span
  indices: Span
  geometryCount: number
  instanceCount: number
  batchCount: number
  materialCount: number
  entityCount: number
  geometryVertexOffsets: Span
  geometryVertexCounts: Span
  geometryIndexOffsets: Span
  geometryIndexCounts: Span
  geometryBounds: Span
  geometryRepresentationItemIDs: Span
  instanceGeometryIndices: Span
  instanceMaterialIndices: Span
  instanceEntityIndices: Span
  instanceMatrices: Span
  instanceFlags: Span
  batchGeometryIndices: Span
  batchMaterialIndices: Span
  batchInstanceOffsets: Span
  batchInstanceCounts: Span
  batchFlags: Span
  materialRgba: Span
  materialNameData: Span
  materialNameOffsets: Span
  entityExpressIDs: Span
  entityTypeIDs: Span
  modelOrigin: Span
  worldFromModel: Span
  modelBounds: Span
  vertexChunks: Span
  indexChunks: Span
  geometryVertexChunkIndices: Span
  geometryIndexChunkIndices: Span
}

export interface RawColumnDescriptor {
  kind: number
  name: Span
  present: Span
  values: Span
  aux0: Span
}

export interface RawMetadataDescriptor {
  rowCount: number
  columnCount: number
  entityIndices: Span
  expressIDs: Span
  typeIDs: Span
  columns: readonly RawColumnDescriptor[]
}

export interface RawSemanticIndexDescriptor {
  readonly featureFlags: number
  readonly subjectCount: number
  readonly edgeCount: number
  readonly skippedOmittedSubjectCount: number
  readonly subjectEntityIndices: Span
  readonly edgeOffsets: Span
  readonly targetEntityIndices: Span
  readonly edgeKinds: Span
}

export interface RawEditIndexInfo {
  scanMode: boolean
  lazyBuildDeferred: boolean
  lazyBuildFallbacks: number
  segmentBytes: number
  deltaBytes: number
  filterBytes: number
  coveredTargets: number
  edges: number
  buildPeak: number
  fallbackScans: number
  scannedBodies: number
  linkOperations: number
  present: boolean
}

export interface WasmAbiExports {
  slopifc_wasm_edit_clash_abi_version?: () => number
  slopifc_wasm_edit_clash_last_error?: (out: number) => number
  slopifc_wasm_edit_clash_scene_create?: (limit: bigint, out: number) => number
  slopifc_wasm_edit_clash_scene_add_sealed?: (scene: number, handle: number, options: number) => number
  slopifc_wasm_edit_clash_scene_alloc?: (scene: number, bytes: number, out: number) => number
  slopifc_wasm_edit_clash_scene_free?: (scene: number, ptr: number) => number
  slopifc_wasm_edit_clash_scene_add_buffers?: (scene: number, desc: number, view: number) => number
  slopifc_wasm_edit_clash_translations?: (handle: number, batch: number, out: number) => number
  slopifc_wasm_edit_clash_scene_add_prepared?: (scene: number, desc: number, view: number, spans: number) => number
  slopifc_wasm_edit_clash_run?: (scene: number, request: number, out: number) => number
  slopifc_wasm_edit_clash_job_info?: (job: number, out: number) => number
  slopifc_wasm_edit_clash_summary?: (job: number, out: number) => number
  slopifc_wasm_edit_clash_page?: (job: number, request: number, out: number) => number
  slopifc_wasm_edit_clash_job_release?: (job: number) => number
  slopifc_wasm_edit_clash_scene_close?: (scene: number) => number
  slopifc_wasm_edit_clash_reset?: () => number

  [name: string]: WebAssembly.ExportValue | undefined
  slopifc_wasm_edit_prepare?: (handle: number, capBytes: bigint) => number
  slopifc_wasm_edit_delete_index_v1?: (handle: number, command: number, rows: number, retained: bigint, peak: bigint, committed: bigint, out: number) => number
  slopifc_wasm_edit_index_info?: (handle: number, out: number) => number
  slopifc_wasm_edit_index_release?: (handle: number) => number
  slopifc_wasm_edit_memory_limit?: (pages: number) => number
  slopifc_wasm_edit_input_alloc?: (count: number, out: number) => number
  slopifc_wasm_edit_clear_history_preflight?: (handle: number, out: number) => number
  slopifc_wasm_edit_clear_history?: (handle: number, out: number) => number
  slopifc_wasm_edit_properties?: (handle: number, operation: number, version: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_global_id?: (ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_entity_index_for_global_id?: (handle: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_schema?: (handle: number, out: number) => number
  slopifc_wasm_edit_create_model?: (schema: number, timestampPtr: number, timestampLen: number, outHandle: number) => number
  slopifc_wasm_edit_require_base?: (handle: number) => number
  slopifc_wasm_edit_live_version?: () => number
  slopifc_wasm_edit_live_pin?: (handle: number, nonce: bigint, out: number) => number
  slopifc_wasm_edit_live_pin_release?: (handle: number, pin: number, owner: bigint) => number
  slopifc_wasm_edit_live_prepare_view?: (handle: number, view: number, flags: number, ids: number, count: number, options: number, out: number) => number
  slopifc_wasm_edit_live_prepare?: (handle: number, pin: number, owner: bigint, flags: number, ids: number, count: number, options: number, out: number) => number
  slopifc_wasm_edit_live_begin_batches?: (handle: number, pin: number, owner: bigint, flags: number, ids: number, count: number, options: number) => number
  slopifc_wasm_edit_live_next_batch?: (handle: number, out: number) => number
  slopifc_wasm_edit_live_close_batches?: (handle: number) => number
  slopifc_wasm_edit_live_batch_memory?: (handle: number, out: number) => number
  slopifc_wasm_edit_live_stats?: (handle: number, out: number) => number
  slopifc_wasm_edit_live_batch_stats?: (handle: number, out: number) => number
  slopifc_wasm_edit_live_admission?: (handle: number, pin: number, owner: bigint, out: number) => number
  slopifc_wasm_edit_live_reset?: (handle: number) => number
  slopifc_wasm_edit_live_curve_quality?: (handle: number, mode: number, chordErrorMetres: number, maxAngleRadians: number, maxSegments: number) => number
  slopifc_wasm_edit_live_batch_descriptor?: (batch: number, out: number) => number
  slopifc_wasm_edit_live_batch_chunk?: (batch: number, kind: number, index: number, out: number) => number
  slopifc_wasm_edit_live_close_batch?: (batch: number) => number
  slopifc_wasm_edit_live_begin_stream?: (handle: number, pin: number, owner: bigint, flags: number, options: number) => number
  slopifc_wasm_edit_live_stream_next?: (handle: number, outBatch: number, outState: number) => number
  slopifc_wasm_edit_live_stream_info?: (handle: number, out: number) => number
  slopifc_wasm_edit_live_close_stream?: (handle: number) => number
  slopifc_wasm_edit_refresh_version?: () => number
  slopifc_wasm_edit_refresh_precision?: (vertices: number, floats: number, stride: number, indices: number, count: number, first: number, out: number) => number
  slopifc_wasm_edit_refresh_scene_open?: (handle: number, pin: number, owner: bigint, options: number, out: number) => number
  slopifc_wasm_edit_refresh_scene_info?: (handle: number, scene: number, owner: bigint, out: number) => number
  slopifc_wasm_edit_refresh_scene_close?: (handle: number, scene: number, owner: bigint) => number
  slopifc_wasm_edit_refresh?: (handle: number, scene: number, owner: bigint, nonce: bigint, options: number, out: number) => number
  slopifc_wasm_edit_refresh_ids?: (handle: number, patch: number, kind: number, owner: bigint, out: number) => number
  slopifc_wasm_edit_refresh_publish?: (handle: number, scene: number, patch: number, owner: bigint) => number
  slopifc_wasm_edit_refresh_discard?: (handle: number, patch: number, owner: bigint) => number
  slopifc_wasm_edit_refresh_full_begin?: (handle: number, scene: number, owner: bigint, nonce: bigint, options: number, outPatch: number) => number
  slopifc_wasm_edit_refresh_full_next?: (handle: number, patch: number, owner: bigint, outBatch: number, outState: number) => number
  slopifc_wasm_edit_refresh_full_info?: (handle: number, patch: number, owner: bigint, out: number) => number
  slopifc_wasm_edit_bootstrap?: (handle: number, version: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_bim_query?: (handle: number, version: number, ptr: number, len: number, out: number, capacity: number, needed: number) => number
  slopifc_wasm_edit_bim_command?: (handle: number, version: number, ptr: number, len: number, out: number, capacity: number, needed: number) => number
  slopifc_wasm_edit_bim_exec?: (handle: number, version: number, ptr: number, len: number, command: number, out: number) => number
  slopifc_wasm_edit_storeys?: (handle: number, version: number, ptr: number, len: number, out: number, count: number) => number
  slopifc_wasm_edit_bulk_v1?: (handle: number, op: number, flag: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_bulk_release_v1?: () => void
  slopifc_wasm_edit_remove_products_v2?: (handle: number, ptr: number, len: number, preview: number, cascadeParts: number, out: number) => number
  slopifc_wasm_edit_remove_products?: (handle: number, ptr: number, len: number, preview: number, out: number) => number
  slopifc_wasm_edit_create_product?: (handle: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_triangle_meshes?: (handle: number, request: number, out: number) => number
  slopifc_wasm_edit_mesh_input_alloc?: (handle: number, count: number, out: number) => number
  slopifc_wasm_edit_mesh_input_free?: (ptr: number, count: number) => number
  slopifc_wasm_edit_swept_solids?: (handle: number, request: number, out: number) => number
  slopifc_wasm_edit_products_v2?: (handle: number, request: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_products?: (handle: number, request: number, out: number) => number
  slopifc_wasm_edit_mapped_items?: (handle: number, request: number, out: number) => number
  slopifc_wasm_edit_byog?: (handle: number, request: number, out: number) => number
  slopifc_wasm_edit_analytic_breps?: (handle: number, request: number, out: number) => number
  slopifc_wasm_edit_summary_range?: (handle: number, first: number, count: number) => number
  slopifc_wasm_edit_stamp_header?: (handle: number, version: number, ptr: number, len: number) => number
  slopifc_wasm_edit_ensure_owner_history?: (handle: number, version: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_create_typed_at?: (handle: number, id: bigint, typeID: number, version: number, ptr: number, len: number) => number
  slopifc_wasm_edit_create_typed?: (handle: number, typeID: number, version: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_set_typed?: (handle: number, id: bigint, attribute: number, version: number, ptr: number, len: number) => number
  slopifc_wasm_edit_compose_builders?: (handle: number) => number
  slopifc_wasm_edit_begin?: (handle: number) => number
  slopifc_wasm_edit_abort?: (handle: number) => number
  slopifc_wasm_edit_replace_raw?: (handle: number, id: bigint, ptr: number, len: number) => number
  slopifc_wasm_edit_reserve_ids?: (handle: number, count: bigint, out: number) => number
  slopifc_wasm_edit_create_raw?: (handle: number, ptr: number, len: number, out: number) => number
  slopifc_wasm_edit_delete?: (handle: number, id: bigint) => number
  slopifc_wasm_edit_guarded_delete_version?: () => number
  slopifc_wasm_edit_delete_referrer?: (handle: number, index: number, out: number) => number
  slopifc_wasm_edit_commit?: (handle: number, out: number) => number
  slopifc_wasm_edit_undo?: (handle: number, out: number) => number
  slopifc_wasm_edit_redo?: (handle: number, out: number) => number
  slopifc_wasm_edit_revision?: (handle: number, out: number) => number
  slopifc_wasm_edit_dirty?: (handle: number, out: number) => number
  slopifc_wasm_edit_summary?: (handle: number, ids: number, capacity: number, out: number) => number
  slopifc_wasm_edit_save_buffered?: (handle: number, out: number, outToken: number) => number
  slopifc_wasm_edit_diff?: (handle: number, baseline: number, out: number) => number
  slopifc_wasm_edit_references?: (handle: number, id: bigint, kind: number, out: number) => number
  slopifc_wasm_edit_visible_users?: (handle: number, set: bigint, property: bigint, out: number) => number
  slopifc_wasm_edit_mark_saved?: (handle: number, token: number) => number
  slopifc_wasm_edit_save_begin?: (handle: number, chunkSize: number, outToken: number) => number
  slopifc_wasm_edit_save_chunk?: (handle: number, token: number, out: number) => number
  slopifc_wasm_edit_save_accept?: (handle: number, token: number) => number
  slopifc_wasm_edit_save_cancel?: (handle: number, token: number) => number
  slopifc_wasm_edit_save_release?: (handle: number, token: number) => number
  slopifc_wasm_edit_save_length?: (handle: number, token: number, owner: bigint, outLength: number) => number
  slopifc_wasm_edit_save_chunk_owned?: (handle: number, token: number, owner: bigint, out: number) => number
  slopifc_wasm_edit_save_accept_owned?: (handle: number, token: number, owner: bigint) => number
  slopifc_wasm_edit_save_cancel_owned?: (handle: number, token: number, owner: bigint) => number
  slopifc_wasm_edit_save_release_owned?: (handle: number, token: number, owner: bigint) => number
  slopifc_wasm_edit_save_buffered_owned?: (handle: number, owner: bigint, out: number, outToken: number) => number
  slopifc_wasm_edit_mark_saved_owned?: (handle: number, token: number, owner: bigint) => number
  slopifc_wasm_edit_save_state?: (handle: number, token: number, owner: bigint, outState: number) => number
  slopifc_wasm_edit_save_begin_owned?: (handle: number, chunkSize: number, owner: bigint, outToken: number) => number
  slopifc_wasm_source_digest?: (handle: number, out: number) => number
  /** M6 A1a read views over M4-A revision pins (`src/slopifc/wasm/view_exports.zig`). */
  slopifc_wasm_edit_transform_plan?: (handle: number, view: number, nonce: bigint, input: number, len: number, out: number) => number
  slopifc_wasm_edit_transform_control?: (handle: number, id: number, op: number, view: number, bytes: number, out: number) => number
  slopifc_wasm_edit_transform_relay?: (handle: number, id: number, op: number, view: number, nonce: bigint, input: number, len: number, out: number) => number
  slopifc_wasm_edit_view_acquire?: (handle: number, flags: number, owner: bigint, revision: bigint, storage: bigint, nonce: bigint, out: number) => number
  slopifc_wasm_edit_view_acquire_point?: (handle: number, flags: number, owner: bigint, revision: bigint, storage: bigint, nonce: bigint, name: number, length: number, out: number) => number
  slopifc_wasm_edit_point_retain?: (handle: number, nonce: bigint, name: number, length: number, checkRevision: number, revision: bigint, out: number) => number
  slopifc_wasm_edit_point_release?: (handle: number, nonce: bigint, name: number, length: number, owner: bigint, revision: bigint, storage: bigint) => number
  slopifc_wasm_edit_point_list?: (handle: number, nonce: bigint, out: number) => number
  slopifc_wasm_edit_view_retain?: (handle: number, view: number, out: number) => number
  slopifc_wasm_edit_view_release?: (handle: number, view: number) => number
  slopifc_wasm_edit_view_info?: (handle: number, view: number, out: number) => number
  slopifc_wasm_edit_view_read?: (handle: number, view: number, request: number, cursor: number, out: number) => number
  /** M7 C1b Compare object (`src/slopifc/wasm/compare_exports.zig`). */
  slopifc_wasm_edit_compare_abi_version?: () => number
  slopifc_wasm_edit_compare_last_error?: (out: number) => number
  slopifc_wasm_edit_compare_source_alloc?: (len: number, out: number) => number
  slopifc_wasm_edit_compare_source_free?: (ptr: number, len: number) => number
  slopifc_wasm_edit_compare_store_open?: (ptr: number, len: number, nonce: bigint, limit: bigint, out: number) => number
  slopifc_wasm_edit_compare_store_info?: (id: number, out: number) => number
  slopifc_wasm_edit_compare_store_close?: (id: number) => number
  slopifc_wasm_edit_compare_run?: (handle: number, request: number, out: number) => number
  slopifc_wasm_edit_compare_job_info?: (job: number, out: number) => number
  slopifc_wasm_edit_compare_summary?: (job: number, contentOnly: number, out: number) => number
  slopifc_wasm_edit_compare_page?: (job: number, request: number, cursor: number, cursorLen: number, out: number) => number
  slopifc_wasm_edit_compare_value?: (job: number, side: number, id: bigint, attribute: number, offset: bigint, len: number, out: number) => number
  slopifc_wasm_edit_compare_release?: (job: number) => number
  slopifc_wasm_edit_compare_reset?: () => number
  slopifc_wasm_edit_compare_stats?: (out: number) => number
  slopifc_wasm_edit_view_stats?: (handle: number, out: number) => number
  /** M6 A1b live validation (`src/slopifc/wasm/validate_exports.zig`). */
  slopifc_wasm_edit_ids_abi_version?: () => number
  slopifc_wasm_edit_ids_last_error?: (out: number) => number
  slopifc_wasm_edit_ids_evaluate_view?: (handle: number, view: number, program: number, len: number, maxFailures: number, work: bigint, memory: number, out: number) => number
  slopifc_wasm_edit_view_validate?: (handle: number, view: number, request: number, nonce: bigint, out: number) => number
  slopifc_wasm_edit_view_preflight?: (handle: number, baseline: number, candidate: number, request: number, nonce: bigint, out: number, flags: number) => number
  slopifc_wasm_product_anchor?: (handle: number, expressID: bigint, out: number) => number
  slopifc_wasm_batch_descriptor_version?: () => number
  slopifc_wasm_batch_descriptor_size?: () => number
  slopifc_wasm_begin_batches_v1?: (a0: number, a1: number, a2: number, a3: number, a4: number) => number
  slopifc_wasm_next_batch?: (a0: number, a1: number) => number
  slopifc_wasm_batch_descriptor?: (a0: number, a1: number) => number
  slopifc_wasm_batch_chunk?: (a0: number, a1: number, a2: number, a3: number) => number
  slopifc_wasm_close_batch?: (a0: number) => number
  slopifc_wasm_close_batch_iterator?: (a0: number) => number
  slopifc_wasm_cancel_batches?: (a0: number) => number
  slopifc_wasm_batch_memory_v1?: (a0: number, a1: number) => number
  slopifc_wasm_batch_report_copy?: (a0: number, a1: number) => number
  slopifc_wasm_batch_report_json?: (a0: number, a1: number) => number
  slopifc_wasm_close_batch_report?: (a0: number) => number

  __wasm_apply_data_relocs?: () => void
  slopifc_wasm_abi_version(): number
  slopifc_wasm_scratch_ptr(): number
  slopifc_wasm_scratch_len(): number
  slopifc_wasm_last_error(out: number): number
  slopifc_wasm_alloc(len: number, out: number): number
  slopifc_wasm_free(ptr: number, len: number): number
  slopifc_wasm_ids_alloc(count: number, out: number): number
  slopifc_wasm_ids_free(ptr: number, count: number): number
  slopifc_wasm_open(ptr: number, len: number, outHandle: number): number
  slopifc_wasm_edit_open_diagnostics?(handle: number, out: number): number
  slopifc_wasm_close(handle: number): number
  slopifc_wasm_model_info(handle: number, out: number): number
  slopifc_wasm_memory_stats(handle: number, out: number): number
  slopifc_wasm_validate?(handle: number, maxDiagnostics: number, workBudget: bigint, hasWorkBudget: number): number
  slopifc_wasm_georeferencing?(handle: number): number
  slopifc_wasm_query_analytic?(handle: number, ids: number, count: number, kinds: number): number
  slopifc_wasm_query_semantics?(handle: number, ids: number, count: number, includeType: number): number
  slopifc_wasm_convert(
    handle: number,
    format: number,
    flags: number,
    sourceNamePtr: number,
    sourceNameLen: number,
    sidecarNamePtr: number,
    sidecarNameLen: number,
    out: number,
  ): number
  slopifc_wasm_convert_selected(
    handle: number,
    format: number,
    flags: number,
    sourceNamePtr: number,
    sourceNameLen: number,
    sidecarNamePtr: number,
    sidecarNameLen: number,
    out: number,
    ids: number,
    count: number,
  ): number
  slopifc_wasm_metadata_project_type(
    handle: number,
    ptr: number,
    len: number,
  ): number
  slopifc_wasm_metadata_project_attribute(
    handle: number,
    ptr: number,
    len: number,
  ): number
  slopifc_wasm_prepare(handle: number, flags: number): number
  slopifc_wasm_geometry_diagnostics(handle: number, mode: number, capacity: number): number
  slopifc_wasm_curve_quality(handle: number, chordErrorMetres: number, maxAngleRadians: number, maxSegments: number): number
  slopifc_wasm_geometry_report(handle: number, out: number): number
  slopifc_wasm_prepare_representation(handle: number, flags: number, ids: number, count: number, selector: number): number
  slopifc_wasm_edit_live_ids_alloc(count: number, out: number): number
  slopifc_wasm_prepare_selected(handle: number, flags: number, ids: number, count: number): number
  slopifc_wasm_render_descriptor(handle: number, out: number): number
  slopifc_wasm_metadata_descriptor(handle: number, out: number): number
  slopifc_wasm_semantic_index_descriptor(handle: number, out: number): number
  slopifc_wasm_entity_index_for_express_id(
    handle: number,
    expressID: bigint,
    out: number,
  ): number
  slopifc_wasm_entity_index_for_guid(
    handle: number,
    ptr: number,
    len: number,
    out: number,
  ): number
  slopifc_wasm_entity_express_id(
    handle: number,
    entityIndex: number,
    out: number,
  ): number
  slopifc_wasm_entity_type_id(
    handle: number,
    entityIndex: number,
    out: number,
  ): number
  slopifc_wasm_entity_line(
    handle: number,
    entityIndex: number,
    out: number,
  ): number
  slopifc_wasm_entity_attribute_count(
    handle: number,
    entityIndex: number,
    out: number,
  ): number
  slopifc_wasm_attribute_index(
    handle: number,
    typeID: number,
    ptr: number,
    len: number,
    out: number,
  ): number
  slopifc_wasm_entity_value(
    handle: number,
    entityIndex: number,
    pathPtr: number,
    pathLen: number,
    out: number,
  ): number
  slopifc_wasm_value_cursor(
    handle: number,
    entityIndex: number,
    attributeIndex: number,
    out: number,
  ): number
  slopifc_wasm_value_next(
    handle: number,
    cursor: number,
    out: number,
  ): number
  slopifc_wasm_type_count(handle: number, out: number): number
  slopifc_wasm_type_name(handle: number, typeID: number, out: number): number
  slopifc_wasm_type_instance_count(
    handle: number,
    typeID: number,
    out: number,
  ): number
  slopifc_wasm_type_is_a(
    handle: number,
    instanceTypeID: number,
    queryTypeID: number,
    out: number,
  ): number
  slopifc_wasm_type_id_for_name(
    handle: number,
    ptr: number,
    len: number,
    out: number,
  ): number
  slopifc_wasm_next_entity_of_type(
    handle: number,
    typeID: number,
    fromIndex: number,
    out: number,
  ): number
  slopifc_wasm_type_selection_count(
    handle: number,
    typeID: number,
    includeSubtypes: number,
    out: number,
  ): number
  slopifc_wasm_type_selection_ids(handle: number, typeID: number, includeSubtypes: number, out: number, capacity: number): number
  /** Optional: borrowed base row columns (spec §8.9). */
  slopifc_wasm_base_rows?(handle: number, out: number): number
  /** Optional: kind and string/enum text of one attribute (spec §8.9). */
  slopifc_wasm_entity_string?(handle: number, entityIndex: number, attributeIndex: number, out: number): number
  slopifc_wasm_next_entity_matching_type(
    handle: number,
    typeID: number,
    includeSubtypes: number,
    fromIndex: number,
    out: number,
  ): number
}

export interface RawModelInfo {
  readonly state: number
  readonly entityCount: number
  readonly slotHighWater: number
  readonly sourceByteLength: number
  readonly schema: string
}

export interface RawEditSummary {
  readonly revision: bigint
  readonly touchedIDs: readonly bigint[]
  readonly createdRange?: import('../core/triangle-meshes.js').IfcCreatedIdRange
  readonly relationshipRecordsChanged: boolean
  readonly geometryAffectingChanged: boolean
}
export interface RawEditBufferedSave {
  readonly bytes: Uint8Array
  readonly token: number
}

export interface RawMemoryStats {
  readonly wasmPagesCurrent: number
  readonly wasmPagesHighWater: number
  readonly sourceBytes: number
  readonly ownedSourceBytes: number
  readonly recordIndexBytes: number
  readonly expressIdWidth: number
  readonly entityCount: number
  readonly prepareScratchHighWaterBytes: number
  readonly sharedCacheRetainedBytes: number
  readonly sharedCacheHits: number
  readonly sharedCacheMisses: number
  readonly sharedCacheEvictions: number
  readonly renderDataBytes: number
  readonly renderCapacityBytes: number
  /** Combined legacy snapshot and owned-query index storage, if both were requested. */
  readonly semanticIndexRetainedBytes: number
  readonly semanticEdgeCount: number
}

export interface RawValueDescriptor {
  readonly kind: number
  readonly childCount: number
  /** Native validation guarantees <=16 scalar children and <=512 source bytes. */
  readonly smallFlatAggregate?: boolean
  readonly integer: bigint
  readonly real: number
  readonly text: string
  /** True when `kind` is string and the decoded STEP bytes were not valid UTF-8. */
  readonly invalidUtf8?: true
  /** Caller-owned raw decoded STEP bytes when `invalidUtf8` is true. */
  readonly rawBytes?: Uint8Array
  readonly binary: Uint8Array
  readonly bitLength: number
  readonly expressID: bigint
  readonly entityIndex?: number
}

export interface RawBatchOptions {
  targetBytes: number
  outputLimitBytes: number
  scratchLimitBytes: number
  contextLimitBytes: number
  cacheLimitBytes: number
  mode: 0 | 1
}
/** `LiveStreamOptionsV1`: the batch limits plus the window cut and frame. */
export interface RawStreamOptions extends RawBatchOptions {
  windowBytes: number
  limitBytes: bigint
  /** A fixed frame; omitted, the first batch captures one. */
  frame?: { reference: readonly [number, number, number]; origin: readonly [number, number, number] }
}

/** One pull of a geometry stream: an owned live batch, a window without instances, or the end. */
export type RawStreamStep = { state: 'batch'; batch: number } | { state: 'pending' } | { state: 'done' }

/** `LiveStreamInfoV1`: a stream's mode, windows, frame, exclusions and cache run. */
export interface RawLiveStreamInfo {
  mode: 'base' | 'window' | 'walk'
  topology: 'hook' | 'window'
  finished: boolean
  hasFrame: boolean
  facesAreLeaves: boolean
  preEnabled: boolean
  preflightEnabled: boolean
  cacheEnabled: boolean
  cacheBailedOut: boolean
  revision: bigint
  storage: bigint
  products: number
  windows: number
  batches: number
  renderedProducts: number
  resourceExclusions: number
  closureRows: number
  projectedRows: number
  peakBytes: number
  tableBytes: number
  fullWindowBytes: number
  deltaBytes: number
  maxWindowBytes: number
  cacheHits: number
  cacheMisses: number
  cacheEvictions: number
  reference: [number, number, number]
  origin: [number, number, number]
}

/** A pinned revision of the WASM owner (M4-A). */
export interface RawLivePin {
  id: number
  revision: bigint
  storage: bigint
  /** Owner identity of the stamp, mixed from the host nonce. */
  owner: bigint
}

/** Statistics of the last live geometry operation (LiveStatsV1). */
export interface RawLiveStats {
  topology: 'hook' | 'window'
  scope: 'full' | 'selected'
  status: number
  normalMode: 'legacy_cached' | 'unknown'
  preflightEnabled: boolean
  cacheEnabled: boolean
  cacheBailedOut: boolean
  instanceCount: number
  revision: bigint
  storage: bigint
  closureRows: number
  projectedRows: number
  patchedRows: number
  windowRows: number
  windowBytes: number
  unresolvedReferences: number
  mappedItems: number
  representationMaps: number
  cacheHits: number
  cacheMisses: number
  cacheEvictions: number
  peakBytes: number
  retainedBytes: number
  indexBytes: number
  deltaBytes: number
  pagesBefore: number
  pagesAfter: number
  livePins: number
  pinBytes: number
  /** Live iteration: projection, window and selection, charged as context. */
  projectionBytes: number
}

/** SceneOptionsV3 (`wasm/refresh_exports.zig`). */
export interface RawRefreshSceneOptions {
  flags: number
  /** The displayed scene's rebase origin (metres), when it is rebased. */
  origin?: readonly [number, number, number] | undefined
  /** 0 unknown, 1 enabled, 2 disabled, 3 the model's recorded immutable run (`bail` ignored). */
  cache: 0 | 1 | 2 | 3
  products: bigint
  limitBytes: bigint
  /** The displayed preparation's bailout: 0 unknown, 1 bailed out, 2 none. */
  bail: 0 | 1 | 2
  /** Original scene order. The native scene takes its own copy. */
  instances?: { products: BigUint64Array; matrices: Float32Array; precision: Float32Array } | undefined
  /** Automatic, fixed model origin, unknown or explicit stream frame. */
  originKind?: 1 | 2 | 3 | 4
  reference?: readonly number[] | undefined
}

/** SceneInfoV1: a displayed scene's revision, frame and cache record. */
export interface RawRefreshSceneInfo {
  scene: number
  preflightEnabled: boolean
  cache: 0 | 1 | 2
  /** 0 absent, 1 known, 2 redraw origin only. */
  hasFrame: number
  /** 0 unknown, 1 bailed out, 2 none. */
  bail: 0 | 1 | 2
  revision: bigint
  storage: bigint
  owner: bigint
  referenceProduct: bigint
  reference: [number, number, number]
  origin: [number, number, number]
  /** Rendered products behind the percentage ceiling, after publications. */
  products: bigint
}

/** RefreshOptionsV1. */
export interface RawRefreshOptions {
  buildIndex: boolean
  maxVisits: bigint
  maxProducts: number
  scenePercent: number
  limitBytes: bigint
}

/** RefreshInfoV2: one patch or full-refresh reason. */
export interface RawRefreshInfo {
  /** Offsets into patch-owned memory, valid until publication or discard. */
  moveCount: number
  moveRows: number
  moveMatrices: number
  batchReference: number[] | undefined
  patch: number
  reason: number
  batch: number
  metadataOnly: boolean
  fromRevision: bigint
  toRevision: bigint
  reasonID: bigint
  counts: import('../core/geometry-refresh.types.js').IfcGeometryRefreshCounts
}

export interface RawBatchMemory {
  outputPeak: number
  scratchCurrent: number
  scratchPeak: number
  contextCurrent: number
  contextPeak: number
  cacheCurrent: number
  consumerPinnedCurrent: number
  consumerPinnedPeak: number
  controlBytes: number
}
