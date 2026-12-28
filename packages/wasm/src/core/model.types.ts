import type { IfcTransformMethods } from './transform.js'
import type { IfcAnalyticBatch, IfcAnalyticQueryOptions } from './analytic.types.js'
import type { IfcConversionResult, IfcConvertOptions } from './conversion.types.js'
import type { IfcValidationOptions, IfcValidationReport } from './validation.types.js'
import type { IfcGeoreferencing } from './georeferencing.types.js'
import type { IfcSemanticBatch, IfcSemanticQueryOptions } from './semantic.types.js'
import type { IfcEntityStore } from './entities.types.js'
import type { IfcMetadataTable } from '../tables/metadata-table.types.js'
import type { PrepareOptions } from './prepare-options.types.js'
import type { RawMemoryStats } from '../abi/raw-api.types.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { IfcSemanticRelationIndex } from '../tables/semantic-relation-index.types.js'
import type { IfcGeometryBatchIterator, IfcGeometryBatchOptions } from './geometry-batches.types.js'

/**
 * Prepared, sealed model data.
 *
 * Owns the borrowed views in {@link renderData}, metadata, and the semantic
 * index. Disposing it closes the underlying model and detaches every view, so a
 * Three.js scene built from this data must be disposed first.
 */
export interface IfcPreparedModel extends Disposable {
  readonly model: IfcModel
  readonly renderData?: IfcRenderData
  readonly report?: import('./geometry-report.js').GeometryReport
  getMetadata(): IfcMetadataTable | undefined
  getSemanticIndex(): IfcSemanticRelationIndex | undefined
  isDisposed(): boolean
  dispose(): void
}

/** Sealed models may explicitly enter editing after owning their snapshot; see spec section 5. */
export type IfcModelState = 'open' | 'preparing' | 'sealed' | 'editing' | 'closed'

export interface IfcModel extends Disposable, IfcTransformMethods {
  /** Edit and author on open/editing models. Call enterEditing() before mutating sealed models. */
  readonly edit: import('./property-editor.js').IfcPropertyEditor & {
    /** Sample a roof or slab in absolute project coordinates while open or editing. For a sealed scene use roofAtGeometry. */
    roofAt(input: import('./roof-at.js').IfcRoofAtInput): (import('./roof-at.js').IfcRoofHit | null)[]
  }
  getSchema(): string
  /** Number of live records; this is not an iteration bound after edits. */
  getEntityCount(): number
  /** ABI-10 slotHighWater bound. Iterate [0,count) with entities.at(), skipping undefined slots. */
  getEntitySlotCount(): number
  getSourceByteLength(): number
  /** SHA-256 of the retained input, computed on demand without copying it. */
  getSourceDigest(): string
  getMemoryStats(): RawMemoryStats
  getEntities(): IfcEntityStore
  getOpenDiagnostics(): { readonly opaqueCount: number; readonly opaqueTypes: readonly string[] }
  /** Existing product OwnerHistory ID, available without geometry preparation. */
  getOwnerHistory(id: number | bigint): bigint | undefined
  /** Owned property and quantity definitions. Omit ids to select all assigned objects. */
  readProperties(ids?: readonly (number | bigint)[], options?: { includeType?: boolean }): import('./bulk.js').IfcPropertyTable
  /** One column per attribute name, zero-based position or 'type', in request order. */
  readColumns(ids: readonly (number | bigint)[], columns: readonly (string | number)[]): import('./bulk.js').IfcColumnTable
  /** One relationship pass for all requested IDs, including inherited sets, results in input order. Throws on ambiguous matches. */
  findPropertiesByName(ids: readonly (number | bigint)[], setName: string, propertyName: string): (import('./property-lookup.js').IfcNamedProperty | undefined)[]
  /** Read-only scan including type-inherited sets; occurrence properties win. Throws on ambiguous matches. */
  findPropertyByName(elementId: number | bigint, setName: string, propertyName: string): import('./property-lookup.js').IfcNamedProperty | undefined
  /** Lazy placement origin in render-output metres, Z-up; undefined if unresolved. */
  getProductAnchor(expressID: bigint | number): readonly [number, number, number] | undefined
  getState(): IfcModelState
  isPrepared(): boolean
  isClosed(): boolean
  /**
   * Turn a sealed model into an editing model in place, without reopening its
   * source. Prepared views are released, as after `prepared.dispose()`, and
   * the semantic index is rebuilt on demand when none was prepared. Anchors
   * default to `'owned'` after render preparation and `'none'` otherwise.
   */
  enterEditing(options?: import('../snapshot/editing.types.js').EnterEditingOptions): void

  /** IFC/JSON output of an edited model reads its committed revision; geometry formats require an unedited model. */
  convert(options: IfcConvertOptions): Promise<IfcConversionResult>
  /** Opt-in partial instance report. Call before prepare(); does not repeat strict STEP syntax checks. An edited model reports its committed revision exactly as a reopen of its saved bytes would. */
  validate(options?: IfcValidationOptions): Promise<IfcValidationReport>
  /** Owned map metadata of the committed revision; call before prepare(). Does not change render coordinates. */
  getGeoreferencing(): Promise<IfcGeoreferencing>
  /** Owned raw semantic data of the committed revision. Call before prepare(); empty IDs select none. */
  queryAnalytic(expressIDs: readonly (bigint | number)[], options?: IfcAnalyticQueryOptions): Promise<IfcAnalyticBatch>
  querySemantics(expressIDs: readonly (bigint | number)[], options?: IfcSemanticQueryOptions): Promise<IfcSemanticBatch>
  prepare(options?: PrepareOptions): Promise<IfcPreparedModel>
  /** Pull owned geometry before prepare(). One active iterator per model. */
  iterGeometry(options?: IfcGeometryBatchOptions): IfcGeometryBatchIterator
  /**
   * Selected or full geometry of the current edited revision, pinned for the
   * call, without save/reopen (M4-B). Owned output; a refusal leaves earlier
   * results valid. Works while open, sealed or editing.
   */
  prepareEditedGeometry(options?: import('./edited-geometry.types.js').IfcGeometryPrepareOptions): import('./edited-geometry.types.js').IfcEditedGeometry
  /** Owned batches of the current edited revision, which stays pinned until close. */
  iterEditedGeometry(options?: import('./edited-geometry.types.js').IfcEditedGeometryBatchOptions): import('./edited-geometry.types.js').IfcEditedGeometryIterator
  /**
   * The current edited revision's full scene as a stream of product windows
   * (M6), every byte it holds under `maxRequestBytes`. The revision stays
   * pinned until the stream closes. One stream per model.
   */
  streamEditedGeometry(options?: import('./geometry-stream.types.js').IfcEditedGeometryStreamOptions): import('./geometry-stream.types.js').IfcEditedGeometryStream
  /** Mapped-mesh cache admission of the current revision, without preparing. */
  getGeometryAdmission(): import('./edited-geometry.types.js').IfcGeometryAdmission
  /** Native counters of the last edited-geometry operation, including a refusal. */
  getEditedGeometryStats(): import('./edited-geometry.types.js').IfcEditedGeometryStats
  /**
   * Product refresh (M6 B1). Register the full scene displayed at the current
   * revision: its render options, `modelOrigin` and product count. The scene
   * holds that revision until a patch is published or the scene closes.
   */
  openGeometryRefreshScene(options?: import('./geometry-refresh.types.js').IfcGeometryRefreshSceneOptions): import('./geometry-refresh.types.js').IfcGeometryRefreshScene
  /**
   * Geometry of the products the edits since the scene's revision affect, in
   * the scene's frame, plus removals; or a full-refresh reason. Publish or
   * discard a `patch`/`full_refresh_required` result.
   */
  refreshGeometry(scene: import('./geometry-refresh.types.js').IfcGeometryRefreshScene, options?: import('./geometry-refresh.types.js').IfcGeometryRefreshOptions): import('./geometry-refresh.types.js').IfcGeometryRefresh
  /** The scene now shows the patch's revision. Refused (stale_revision) once another patch moved it. */
  publishGeometryRefresh(scene: import('./geometry-refresh.types.js').IfcGeometryRefreshScene, refresh: import('./geometry-refresh.types.js').IfcGeometryRefresh): import('./geometry-refresh.types.js').IfcGeometryRefreshScene
  /** Release an unpublished refresh; the scene keeps its revision. */
  discardGeometryRefresh(refresh: import('./geometry-refresh.types.js').IfcGeometryRefresh): void
  closeGeometryRefreshScene(scene: import('./geometry-refresh.types.js').IfcGeometryRefreshScene): void
  /** Idempotent. Runs the ABI close and detaches every derived view. */
  close(): void
}
