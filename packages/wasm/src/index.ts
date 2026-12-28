export type { IfcCleanupOptions, IfcCleanupResult, IfcDropScope, IfcTableProperty, IfcTableValue, IfcColumnTable, IfcPropertyTable } from './core/bulk.js'
/**
 * `@aectooling/slopifc-wasm` — the supported browser and Node interface to slopifc.
 *
 * The public contract (integer widths, ownership, preparation defaults, the
 * model state machine and every WASM descriptor layout) is specified in
 * `docs/spec-wasm-package-abi.md`.
 */
export type * from './core/clash.types.js'
export {
  IfcAbiError,
  IfcAbiVersionError,
  IfcClosedModelError,
  IfcStaleRevisionError,
  IfcConversionError,
  IfcEnvironmentError,
  IfcError,
  IfcGeometryError,
  IfcIntegerRangeError,
  IfcInvalidArgumentError,
  IfcInvalidStateError,
  IfcOutOfMemoryError,
  IfcParseError,
  IfcUnsupportedProjectionError,
  IfcUnsupportedSchemaError,
} from './errors.js'
export type { IfcEditErrorCode, IfcEditErrorDetails, IfcDeleteReferrer } from './errors.js'

export type {
  IfcConversionFormat,
  IfcConversionGeometryOptions,
  IfcConversionResult,
  IfcConversionScope,
  IfcConvertOptions,
} from './core/conversion.js'

export type {
  IfcEntity,
  IfcEntitySelection,
  IfcEntityStore,
} from './core/entities.js'

export type { IfcValue } from './core/values.js'
export type { IfcGeometryBatchOptions, IfcGeometryBatchIterator, IfcGeometryBatchMemory } from './core/geometry-batches.types.js'
export type { IfcEditedGeometry, IfcEditedGeometryOptions, IfcGeometryPrepareOptions, IfcViewGeometryOptions, IfcEditedGeometryBatchOptions, IfcEditedGeometryIterator, IfcEditedGeometryStats, IfcGeometryAdmission } from './core/edited-geometry.types.js'
export { geometryAdmissionCompatible } from './core/geometry-options.js'
export type { IfcGeometryRefresh, IfcGeometryMoves, IfcGeometryPatch, IfcGeometryFullRefresh, IfcGeometryFullRefreshRequired, IfcGeometryRefreshStale, IfcGeometryRefreshScene, IfcGeometryRefreshSceneOptions, IfcGeometryRefreshOptions, IfcGeometryRefreshReason, IfcGeometryRefreshCounts, IfcGeometryRefreshFrame, IfcGeometryFullStream, IfcAsyncGeometryFullStream, IfcAsyncGeometryRefresh } from './core/geometry-refresh.types.js'
export type { IfcEditedGeometryStream, IfcAsyncEditedGeometryStream, IfcEditedGeometryStreamOptions, IfcEditedGeometryStreamStep, IfcEditedGeometryStreamSummary, IfcGeometryStreamFrame } from './core/geometry-stream.types.js'
export type { IfcValidationOptions, IfcValidationReport, IfcValidationDiagnostic } from './core/validation.types.js'
export type { IfcGeoreferencing, IfcMapOperation, IfcProjectedCRS } from './core/georeferencing.types.js'
export { UNRESOLVED_ENTITY_INDEX, toExpressID, toSafeNumber } from './core/values.js'

export type {
  IfcMetadataColumn,
  IfcMetadataTable,
  IfcIntegerColumn,
  IfcNumberColumn,
  IfcRefColumn,
  IfcUtf8Column,
} from './tables/metadata-table.js'

export type {
  IfcBatchTable,
  IfcGeometryTable,
  IfcInstanceTable,
  IfcMaterialTable,
  IfcRenderData,
  IfcRenderEntityTable,
} from './tables/render-data.js'

export type {
  IfcSemanticEdgeKind,
  IfcSemanticEdgeRange,
  IfcSemanticRelationIndex,
} from './tables/semantic-relation-index.js'

export type {
  IfcModel,
  IfcModelState,
  IfcPreparedModel,
} from './core/model.js'

export type {
  IfcRenderScope,
  MetadataProjection,
  PrepareOptions,
  CurveQualityOptions,
  RenderOptions,
  ResolvedPrepareOptions,
} from './core/prepare-options.js'
export { DEFAULT_RENDER_OPTIONS, resolvePrepareOptions } from './core/prepare-options.js'

export type {
  CreateSlopIfcOptions,
  IfcSource,
  SlopIfcRuntime,
} from './core/runtime.js'
export { createSlopIfc } from './core/runtime.js'

export type {
  IfcOwnedSnapshot,
  IfcModelSession,
  IfcModelSessionCacheMetrics,
  IfcModelSessionMemoryStats,
  OpenSessionOptions,
  IfcElementDataResolver,
  IfcElementDataResolverCacheMetrics,
  IfcElementDataSnapshot,
  IfcElementDataOptions,
  IfcElementIdentitySnapshot,
  IfcElementMaterialSnapshot,
  IfcElementPropertySetSnapshot,
  IfcElementValueSnapshot,
  IfcGridAxisSnapshot,
  IfcGridSnapshot,
  IfcLevelSnapshot,
  IfcProductStructureSnapshot,
  PrepareSnapshotOptions,
  PrepareSnapshotPhase,
  PrepareSnapshotProgress,
  IfcSemanticWarningSummary,
} from './snapshot/snapshot.js'
export {
  createElementDataResolver,
  createOwnedSnapshot,
  prepareSnapshot,
} from './snapshot/snapshot.js'

export type { RawMemoryStats } from './abi/raw-api.js'
export type { IfcSemanticBatch, IfcSemanticNode, IfcSemanticAssignment, IfcSemanticValue, IfcSemanticStatus, IfcSemanticQueryOptions } from './core/semantic.types.js'
export {
  SLOPIFC_WASM_ABI_VERSION,
  INSTANCE_FLAG_HIDDEN,
  INSTANCE_FLAG_MIRRORED,
  INSTANCE_FLAG_NO_INSTANCING,
  INSTANCE_FLAG_TRANSPARENT,
} from './abi/constants.js'
export type { GeometryReport, GeometryDiagnosticRecord, GeometryOrigin } from './core/geometry-report.js'

export type { IfcAsyncGeometryBatchIterator } from './snapshot/session.types.js'

export type * from './core/analytic.types.js'

export { toEditValue } from './abi/edit-values.js'
export type IfcPropertyEditor = import('./core/model.types.js').IfcModel['edit']
export type { EditValue, EditValueInput, IfcBulkBuilders, IfcEditTransaction, IfcCreateAttributes, IfcDeleteOptions, IfcReferenceIndexInfo, IfcRelationshipMembershipEdit, IfcPropertyScope, IfcOwnerHistory, IfcSingleValueProperty, IfcAddPropertySet, IfcPropertyEdit, IfcPullSave, IfcPullSaveState } from './core/property-editor.js'
export type { IfcDeleteIndexBudget, IfcDeleteIndexInfo, IfcDeleteIndexPhase, IfcPrepareDeleteIndexOptions } from './core/delete-index.js'
export type { IfcBootstrapUnits } from './core/bootstrap-units.js'
export type { IfcAuthoringSchema, IfcCreateModelOptions, IfcBootstrapOptions, IfcBootstrapOwner, IfcBootstrapResult, IfcLengthPrefix, IfcHeaderStamp, IfcStorey, IfcAddStoreysOptions } from './core/authoring.js'
export type { IfcPlacedProduct, IfcProductGeometry, IfcProductDeleteOptions, IfcProductDeleteResult, IfcProductDeletePlan, IfcDeletePlanRow } from './core/authoring.js'
export type * from './core/bim-authoring.js'
export { roofAtGeometry, type IfcRoofAtInput, type IfcRoofGeometryInput, type IfcRoofHit } from './core/roof-at.js'
export * from './core/coordinates.js'
export type { IfcCreatedIdRange, IfcTriangleMeshColumns, IfcTriangleMeshMetrics, IfcTriangleMeshOptions, IfcTriangleMeshResult } from './core/triangle-meshes.js'
export { IfcProfileKind, IfcSweepKind, IfcProductKind, IfcBrepItemKind, IfcBrepSurfaceKind, IfcBrepCurveKind, IfcBrepEncoding } from './core/builders.js'
export type { IfcAnalyticBrepColumns, IfcAnalyticBrepOptions, IfcAnalyticBrepResult } from './core/builders.js'
export type { IfcBuilderMetrics, IfcBuilderOptions, IfcBuilderResult, IfcFrameColumns, IfcMappedItemColumns, IfcMappedItemResult, IfcProductAttributes, IfcProductColumns, IfcProductResult, IfcSweptSolidColumns, IfcSweptSolidResult } from './core/builders.js'
export type { EnterEditingOptions, IfcRevisionChange, IfcEditingState, IfcAttributeEdit, IfcDeleteTarget, IfcMutationResult, IfcClearHistoryPreflight } from './snapshot/editing.types.js'

export type { IfcEditableProperty, IfcEditInspection } from './snapshot/edit-inspection.js'
export type { IfcDiffBaseline, IfcEditDiff, IfcRecordChange } from './core/edit-diff.js'
export type { IfcEditLedger, IfcEditLedgers, IfcLedgerRow, IfcLedgerElement, IfcLedgerElements } from './snapshot/edit-ledger.js'
export type { IfcNamedProperty } from './core/property-lookup.js'

export type { IfcEditContext, IfcPropertyScopePreview } from './snapshot/edit-context.js'
export { ifcClassName, ifcScalarKind } from './snapshot/schema-presentation.js'
export type { IfcAttributeName, IfcEntityName, IfcSchemaRelease, IfcEditTarget, IfcNamedAttributeEdit, IfcNamedEditor, IfcNamedEditOptions, IfcNamedPropertyOptions, IfcNamedEditResult, IfcPropertyInput, IfcMutationOptions } from './core/named-editor.js'

// M6 A1a read views over internal revision pins (experimental transport for M6 clients).
export { IfcReadViewError, READ_VIEW_MAX_PAGE_BYTES, READ_VIEW_MIN_PAGE_BYTES, decodeReadViewPage } from './core/read-view.js'
export type { IfcAcquireReadViewOptions, IfcViewAlias, IfcViewSelector, IfcRetainPointOptions, IfcRetainedPoint, IfcPointList } from './core/read-view.js'
export { IfcCompareError, COMPARE_CONTRACT_VERSION, COMPARE_INGEST_CHUNK_BYTES, COMPARE_MAX_PAGE_ROWS, COMPARE_MAX_VALUE_BYTES } from './core/compare.js'
export type { IfcCompareMode, IfcCompareGroupMode, IfcComparePageKind, IfcCompareGroup, IfcCompareGroupDelta, IfcCompareGroupDeltaItem, IfcCompareCategory, IfcCompareSection, IfcCompareKind, IfcCompareProductStatus, IfcCompareLimits, IfcCompareOptions, IfcCompareFile, IfcCompareEndpoint, IfcSessionCompareRequest, IfcFileCompareRequest, IfcCompareFileInput, IfcCompareErrorReason, IfcComparePhase, IfcComparePageFilter, IfcComparePage, IfcCompareReport, IfcCompareTimings, IfcCompareStoreInfo, IfcCompareIngest, IfcCompareJobInfo, IfcCompareOwnerStats, IfcCompareStore } from './core/compare.js'
export { IfcCompareAdmission, createCompareAdmission, COMPARE_OPEN_PEAK_FACTOR, compareScratchEstimate } from './core/compare-admission.js'
export type { IfcCompareCaps, IfcCompareReservation, IfcCompareAdmissionState } from './core/compare-admission.js'
export type { IfcViewStamp, IfcReadViewInfo, IfcReadViewStats, IfcReadViewMode, IfcReadViewRequest, IfcReadViewRowsRequest, IfcReadViewIncomingRequest, IfcReadViewOutgoingRequest, IfcReadViewHeaderRequest, IfcReadViewPage, IfcViewFragment, IfcViewHolder, IfcViewEdge, IfcViewRow, IfcSessionReadView, IfcReadViewErrorReason } from './core/read-view.js'
// M6 A1b live validation and diagnostic-delta preflight over revision pins.
export type { IfcLiveValidationOptions, IfcPreflightOptions, IfcPreflightResult, IfcValidationReportV2, IfcValidationDiagnosticV2, IfcValidationDelta, IfcValidationDeltaRow, IfcValidationDeltaSide, IfcValidationDeltaStatus, IfcValidationDeltaReason, IfcValidationKind, IfcValidationPass, IfcValidationStopReason, IfcValidationStamp } from './core/validation.js'
export { IfcTransformError } from './core/transform.js'
export type { IfcTransformMethods, IfcTransformRequest, IfcTransformPolicy, IfcTransformConflict, IfcTransformExpansion, IfcTransformOmission, IfcTransformMapping, IfcTransformGuidChange, IfcTransformPlan, IfcTransformPlanOptions, IfcTransformWriteOptions, IfcTransformSink, IfcTransformResult } from './core/transform.js'

export type { IfcRoomSnapshot } from './snapshot/grid-axes.js'

export * from './core/byog.js'
export { normalizeGeometryAsset } from './core/byog-normalize.js'
