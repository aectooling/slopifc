import {
  DEFAULT_RENDER_OPTIONS,
  INSTANCE_FLAG_HIDDEN,
  INSTANCE_FLAG_MIRRORED,
  INSTANCE_FLAG_NO_INSTANCING,
  INSTANCE_FLAG_TRANSPARENT,
  IfcAbiError,
  IfcAbiVersionError,
  IfcBrepEncoding,
  IfcClosedModelError,
  IfcConversionError,
  IfcEnvironmentError,
  IfcError,
  IfcGeometryError,
  IfcIntegerRangeError,
  IfcInvalidArgumentError,
  IfcInvalidStateError,
  IfcOutOfMemoryError,
  IfcParseError,
  IfcProductKind,
  IfcProfileKind,
  IfcSweepKind,
  IfcUnsupportedProjectionError,
  SLOPIFC_WASM_ABI_VERSION,
  UNRESOLVED_ENTITY_INDEX,
  createElementDataResolver,
  createOwnedSnapshot,
  createSlopIfc,
  prepareSnapshot,
  resolvePrepareOptions,
  toEditValue,
  toExpressID,
  toSafeNumber,
} from '@aectooling/slopifc-wasm'
import { ifcAttributes, ifcEntityInfo, type IfcAttributeInfo, type IfcEntityInfo } from '@aectooling/slopifc-wasm/schema'

import type {
  CreateSlopIfcOptions,
  EditValue,
  EditValueInput,
  IfcAnalyticBrepColumns,
  IfcAnalyticBrepResult,
  IfcGeometryBatchIterator,
  IfcAsyncGeometryBatchIterator,
  IfcGeometryBatchOptions,
  IfcGeometryBatchMemory,
  IfcBatchTable,
  IfcConversionFormat,
  IfcConversionGeometryOptions,
  IfcConversionResult,
  IfcConversionScope,
  IfcConvertOptions,
  IfcEntity,
  IfcElementDataResolver,
  IfcElementDataResolverCacheMetrics,
  IfcElementDataSnapshot,
  IfcEntitySelection,
  IfcEntityStore,
  IfcGeometryTable,
  IfcGridAxisSnapshot,
  IfcGridSnapshot,
  IfcInstanceTable,
  IfcIntegerColumn,
  IfcLevelSnapshot,
  IfcMaterialTable,
  IfcMetadataColumn,
  IfcMetadataTable,
  IfcModel,
  IfcModelSession,
  IfcModelSessionCacheMetrics,
  IfcModelSessionMemoryStats,
  IfcModelState,
  IfcNumberColumn,
  IfcOwnedSnapshot,
  IfcPreparedModel,
  IfcRefColumn,
  IfcRenderData,
  IfcSemanticEdgeKind,
  IfcSemanticEdgeRange,
  IfcSemanticRelationIndex,
  IfcRenderEntityTable,
  IfcRenderScope,
  IfcSource,
  IfcUtf8Column,
  IfcValue,
  MetadataProjection,
  OpenSessionOptions,
  PrepareOptions,
  PrepareSnapshotOptions,
  RawMemoryStats,
  RenderOptions,
  ResolvedPrepareOptions,
  SlopIfcRuntime,
} from '@aectooling/slopifc-wasm'

export const schemaEntity: IfcEntityInfo | undefined = ifcEntityInfo('IfcMaterial')
export const schemaAttributes: readonly IfcAttributeInfo[] | undefined = ifcAttributes('IfcMaterial', 'IFC4')

export const publicValues = [
  DEFAULT_RENDER_OPTIONS,
  INSTANCE_FLAG_HIDDEN,
  INSTANCE_FLAG_MIRRORED,
  INSTANCE_FLAG_NO_INSTANCING,
  INSTANCE_FLAG_TRANSPARENT,
  IfcAbiError,
  IfcAbiVersionError,
  IfcClosedModelError,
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
  SLOPIFC_WASM_ABI_VERSION,
  UNRESOLVED_ENTITY_INDEX,
  createElementDataResolver,
  createOwnedSnapshot,
  createSlopIfc,
  prepareSnapshot,
  resolvePrepareOptions,
  toEditValue,
  toExpressID,
  toSafeNumber,
] as const

export type PublicTypes = {
  createOptions: CreateSlopIfcOptions
  editValue: EditValue
  editValueInput: EditValueInput
  batchTable: IfcBatchTable
  conversionFormat: IfcConversionFormat
  conversionGeometryOptions: IfcConversionGeometryOptions
  conversionResult: IfcConversionResult
  conversionScope: IfcConversionScope
  convertOptions: IfcConvertOptions
  entity: IfcEntity
  elementDataResolver: IfcElementDataResolver
  elementDataResolverCacheMetrics: IfcElementDataResolverCacheMetrics
  elementDataSnapshot: IfcElementDataSnapshot
  entitySelection: IfcEntitySelection
  entityStore: IfcEntityStore
  geometryTable: IfcGeometryTable
  gridAxisSnapshot: IfcGridAxisSnapshot
  gridSnapshot: IfcGridSnapshot
  instanceTable: IfcInstanceTable
  integerColumn: IfcIntegerColumn
  levelSnapshot: IfcLevelSnapshot
  materialTable: IfcMaterialTable
  metadataColumn: IfcMetadataColumn
  metadataTable: IfcMetadataTable
  model: IfcModel
  modelSession: IfcModelSession
  modelSessionMemoryStats: IfcModelSessionMemoryStats
  modelSessionCacheMetrics: IfcModelSessionCacheMetrics
  modelState: IfcModelState
  numberColumn: IfcNumberColumn
  ownedSnapshot: IfcOwnedSnapshot
  preparedModel: IfcPreparedModel
  refColumn: IfcRefColumn
  renderData: IfcRenderData
  semanticEdgeKind: IfcSemanticEdgeKind
  semanticEdgeRange: IfcSemanticEdgeRange
  semanticRelationIndex: IfcSemanticRelationIndex
  renderEntityTable: IfcRenderEntityTable
  renderScope: IfcRenderScope
  source: IfcSource
  utf8Column: IfcUtf8Column
  value: IfcValue
  metadataProjection: MetadataProjection
  openSessionOptions: OpenSessionOptions
  prepareOptions: PrepareOptions
  prepareSnapshotOptions: PrepareSnapshotOptions
  memoryStats: RawMemoryStats
  renderOptions: RenderOptions
  resolvedPrepareOptions: ResolvedPrepareOptions
  runtime: SlopIfcRuntime
}

// @ts-expect-error SnapshotWire is private to the parser worker protocol.
import type { SnapshotWire } from '@aectooling/slopifc-wasm'

// @ts-expect-error IfcNotImplementedError was removed from the package root.
import { IfcNotImplementedError } from '@aectooling/slopifc-wasm'

// @ts-expect-error collectSnapshotTransferables is private worker plumbing.
import { collectSnapshotTransferables } from '@aectooling/slopifc-wasm'

// @ts-expect-error toSnapshotWire is private worker plumbing.
import { toSnapshotWire } from '@aectooling/slopifc-wasm'

// @ts-expect-error fromSnapshotWire is private worker plumbing.
import { fromSnapshotWire } from '@aectooling/slopifc-wasm'

export function authorMesh(
  model: IfcModel,
  columns: import('@aectooling/slopifc-wasm').IfcTriangleMeshColumns,
): import('@aectooling/slopifc-wasm').IfcTriangleMeshResult {
  return model.edit.addTriangleMeshes(columns)
}

export function authorBrep(model: IfcModel, session: IfcModelSession, columns: IfcAnalyticBrepColumns) {
  const immediate: IfcAnalyticBrepResult = model.edit.addAnalyticBreps(columns, { encoding: IfcBrepEncoding.auto })
  const queued: Promise<IfcAnalyticBrepResult> = session.addAnalyticBreps(columns, { expectedRevision: immediate.revision })
  return { itemIDs: immediate.itemIDs satisfies BigUint64Array, queued }
}

export function authorBuilding(model: IfcModel, session: IfcModelSession) {
  const { bodyContext, spatial } = model.edit.bootstrap({ projectName: 'Consumer', spatial: { site: 'S', building: 'B', storey: 'G' } })
  const solids: import('@aectooling/slopifc-wasm').IfcSweptSolidResult = model.edit.addSweptSolids({
    profileKinds: Uint8Array.of(IfcProfileKind.rectangle), profileParameters: Float64Array.of(1, 1, 0, 0),
    placements: { positions: new Float64Array(3) }, kinds: Uint8Array.of(IfcSweepKind.extrusion),
    directions: Float64Array.of(0, 0, 1), depthsOrAngles: Float64Array.of(1),
  }, { expectedRevision: 1n, measureTimings: false })
  const mapped: import('@aectooling/slopifc-wasm').IfcMappedItemResult = model.edit.addMappedItems({ bodyContext, items: solids.solidIDs, transforms: { positions: new Float64Array(3) } })
  const columns: import('@aectooling/slopifc-wasm').IfcProductColumns = {
    kinds: Uint8Array.of(IfcProductKind.furniture), placements: { positions: new Float64Array(3) },
    containers: BigUint64Array.of(spatial!.storey), bodyContext, items: mapped.mappedItemIDs, itemOffsets: BigUint64Array.of(0n, 1n), names: ['Chair'],
  }
  const products: import('@aectooling/slopifc-wasm').IfcProductResult = model.edit.addProducts(columns)
  const later: Promise<import('@aectooling/slopifc-wasm').IfcProductResult> = session.addProducts(columns)
  return { products, later, map: mapped.representationMap satisfies bigint, metrics: products.metrics.internMs satisfies number }
}

export function consumeGeometryBatches(model: IfcModel, options: IfcGeometryBatchOptions) {
  const stream: IfcGeometryBatchIterator = model.iterGeometry(options)
  try {
    for (const renderData of stream) renderData.materials.name(0)
    const memory: IfcGeometryBatchMemory | undefined = stream.getMemoryStats()
    return { report: stream.getReport(), memory }
  } finally { stream.close() }
}

export async function consumeSessionBatches(session: IfcModelSession, options: IfcGeometryBatchOptions) {
  await using stream: IfcAsyncGeometryBatchIterator = await session.iterGeometry(options)
  for await (const renderData of stream) renderData.materials.name(0)
  const memory: IfcGeometryBatchMemory | undefined = stream.getMemoryStats()
  return { report: stream.getReport(), memory }
}
