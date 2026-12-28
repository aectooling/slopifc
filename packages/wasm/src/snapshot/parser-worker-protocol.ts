import type { EnterEditingOptions, IfcRevisionChange, IfcEditingState, IfcAttributeEdit, IfcDeleteTarget } from './editing.types.js'
/** Message types shared by the parser worker and the main-thread host. */

/** Edited geometry with its render data in wire form. */
export type EditedGeometryWire = Omit<import('../core/edited-geometry.types.js').IfcEditedGeometry, 'renderData'> & { renderData: RenderDataWire }
type Refresh = import('../core/geometry-refresh.types.js').IfcGeometryRefresh
/** A refresh result with its owned arrays in transfer form. */
export type GeometryRefreshWire =
  | (Omit<Extract<Refresh, { kind: 'patch' }>, 'renderData'> & { renderData?: RenderDataWire | undefined })
  | Extract<Refresh, { kind: 'moves' | 'full_refresh_required' | 'stale' }>
  | (Omit<Extract<Refresh, { kind: 'full' }>, 'geometry'> & { geometry: EditedGeometryWire })
  | (Omit<Extract<Refresh, { kind: 'full_stream' }>, 'stream'> & { summary: StreamSummary | undefined })

type StreamSummary = import('../core/geometry-stream.types.js').IfcEditedGeometryStreamSummary
/**
 * A geometry stream request names the scene-less stream (no `token`) or a
 * full refresh patch's stream (its `token`).
 */
type StreamTarget = { token?: number }

import type { IfcGeometryBatchOptions, IfcGeometryBatchMemory } from '../core/geometry-batches.types.js'
import type { GeometryReport } from '../core/geometry-report.js'
import type { IfcDeleteIndexBudget, IfcDeleteIndexInfo } from '../core/delete-index.js'
import type { RenderDataWire } from './render-data-wire.js'
import type { CreateSlopIfcOptions, IfcSource } from '../core/runtime.types.js'
import type {
  IfcElementDataResolverCacheMetrics,
  IfcElementDataSnapshot,
  IfcElementIdentitySnapshot,
} from './element-data.js'
import type { IfcModelSessionMemoryStats, OpenSessionOptions } from './session.types.js'
import type {
  PrepareSnapshotOptions,
  PrepareSnapshotProgress,
  SnapshotWire,
} from './snapshot.types.js'

type WorkerRuntimeOptions = Pick<
  CreateSlopIfcOptions,
  'wasmUrl' | 'wasmBinary' | 'wasmModule' | 'initialMemoryPages' | 'maximumMemoryPages'
>

/** Kept for the one-shot compatibility API. */
export type ParserWorkerOneShotPrepareRequest = {
  type: 'prepare'
  source: IfcSource
  options?: Omit<PrepareSnapshotOptions, 'onProgress'> & WorkerRuntimeOptions
}

export type ParserWorkerSessionRequest =
  | ({
      type: 'open'
      requestID: number
      options: WorkerRuntimeOptions & Pick<OpenSessionOptions, 'sourceName' | 'maxCacheEntries'>
    } & ({ source: IfcSource } | { bootstrap: import('../core/authoring.js').IfcBootstrapOptions }))
  | {
      type: 'prepare'
      requestID: number
      options: Omit<PrepareSnapshotOptions, 'onProgress' | 'worker' | 'workerUrl'>
    }
  | { type: 'sessionEdit'; requestID: number; call: import('./session-edit.js').SessionEditCall }
  | { type: 'readView'; requestID: number; call: import('../core/read-view.js').ReadViewCall }
  | { type: 'clashSource'; requestID: number; options: import('../core/clash.js').ClashCallOptions; alignment: 'auto' | 'local' }
  | { type: 'clash'; requestID: number; options: import('../core/clash.js').ClashCallOptions }
  | { type: 'compare'; requestID: number; call: import('../core/compare.js').CompareCall }
  | { type: 'transform'; requestID: number; call: import('../core/transform.js').TransformCall }
  | { type: 'ids'; requestID: number; call: import('../ids/ids-runner.js').IdsCall }
  | { type: 'validate'; requestID: number; call: import('../core/validation.js').ValidateCall }
  | { type: 'propertyValues'; options?: import('../core/named-editor.js').IfcMutationOptions; requestID: number; edits: readonly import('../core/property-editor.js').IfcPropertyEdit[] }
  | { type: 'removeAddedPropertySet'; requestID: number; set: bigint | number; options?: import('../core/named-editor.js').IfcMutationOptions }
  | { type: 'deleteEntities'; requestID: number; target: IfcDeleteTarget; options?: import('../core/named-editor.js').IfcMutationOptions }
  | { type: 'addPropertySet'; requestID: number; request: import('../core/property-editor.js').IfcAddPropertySet }
  | { type: 'inspectEdits'; requestID: number; expressIDs: readonly (number | bigint)[] }
  | { type: 'inspectEdit'; requestID: number; expressID: number | bigint }
  | { type: 'editContext'; requestID: number; expressID: number }
  | { type: 'propertyScope'; requestID: number; set: number; property: number; offset: number; includeIds: boolean }
  | { type: 'prepareEditReferences'; requestID: number }
  /** `acknowledge`: wait for the host's progress callback after each chunk. */
  | { type: 'prepareDeleteIndex'; requestID: number; budget: IfcDeleteIndexBudget; acknowledge: boolean }
  | { type: 'releaseDeleteIndex'; requestID: number }
  | { type: 'deleteIndexInfo'; requestID: number }
  | { type: 'saveBuffered'; /** Issuer drawn on the calling side (allocatePullOwner). */ owner: number; options?: import('../core/named-editor.js').IfcMutationOptions; requestID: number }
  /** M5 pull save, one step per request (`IfcModelSession.beginSave`). */
  | { type: 'pullSave'; requestID: number; op: 'begin'; chunkSize: number; /** Issuer drawn on the calling side (allocatePullOwner). */ owner: number; options?: import('../core/named-editor.js').IfcMutationOptions }
  | { type: 'pullSave'; requestID: number; op: 'next' | 'accept' | 'cancel' | 'state'; token: number }
  | { type: 'diff'; requestID: number; baseline: import('../core/edit-diff.js').IfcDiffBaseline }
  | { type: 'editLedger'; requestID: number; baseline: import('../core/edit-diff.js').IfcDiffBaseline }
  | { type: 'editLedgers'; requestID: number }
  | { type: 'ledgerElements'; requestID: number; ids: number[]; options: { filter?: string; offset?: number; limit?: number } }
  | { type: 'markSaved' | 'releaseSave'; options?: import('../core/named-editor.js').IfcMutationOptions; requestID: number; token: number }
  | { type: 'enterEdit'; requestID: number; options?: EnterEditingOptions }
  | { type: 'changeSummary'; requestID: number }
  | { type: 'refreshRevision'; requestID: number; rebuild: boolean }
  | { type: 'commit'; options?: import('../core/named-editor.js').IfcMutationOptions; requestID: number; edits: readonly IfcAttributeEdit[] }
  | { type: 'undo' | 'redo' | 'clearHistory' | 'clearHistoryPreflight'; options?: import('../core/named-editor.js').IfcMutationOptions; requestID: number }
  | { type: 'elementData'; requestID: number; expressID: number; includeContext?: boolean }
  | { type: 'elementIdentity'; requestID: number; expressID: number; includeDescription?: boolean }
  | { type: 'sourceDigest'; requestID: number }
  | { type: 'memoryStats'; requestID: number }
  | { type: 'clearCache'; requestID: number }
  | { type: 'beginGeometryBatches'; requestID: number; options?: IfcGeometryBatchOptions }
  | { type: 'nextGeometryBatch' | 'cancelGeometryBatches' | 'closeGeometryBatches'; requestID: number }
  | { type: 'editedGeometry'; requestID: number; options: import('../core/edited-geometry.types.js').IfcGeometryPrepareOptions }
  | { type: 'viewGeometry'; requestID: number; selection: import('../core/read-view.js').ViewSelection | number; options: import('../core/edited-geometry.types.js').IfcViewGeometryOptions }
  | { type: 'beginEditedGeometryBatches'; requestID: number; options: import('../core/edited-geometry.types.js').IfcEditedGeometryBatchOptions }
  | { type: 'nextEditedGeometryBatch' | 'closeEditedGeometryBatches' | 'editedGeometryStats' | 'geometryAdmission'; requestID: number }
  | { type: 'openRefreshScene'; requestID: number; options: import('../core/geometry-refresh.types.js').IfcGeometryRefreshSceneOptions; layout?: import('../core/geometry-options.js').RefreshSource | undefined }
  | { type: 'refreshGeometry'; requestID: number; scene: import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene; options: import('../core/geometry-refresh.types.js').IfcGeometryRefreshOptions }
  | { type: 'publishRefresh'; requestID: number; scene: import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene; token: number; owner: bigint; patchScene: number; preparationKey: string; kind?: 'patch' | 'moves' | 'full_stream' }
  | { type: 'beginEditedGeometryStream'; requestID: number; options: import('../core/geometry-stream.types.js').IfcEditedGeometryStreamOptions }
  | ({ type: 'nextEditedGeometryStream' | 'closeEditedGeometryStream'; requestID: number } & StreamTarget)
  /**
   * Also seen on arrival: a pull in flight releases its window's batch
   * instead of posting it, and reports `cancelled`.
   */
  | ({ type: 'cancelEditedGeometryBatches'; requestID: number } & StreamTarget)
  | { type: 'discardRefresh'; requestID: number; token: number; owner: bigint }
  | { type: 'closeRefreshScene'; requestID: number; scene: import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene }
  | { type: 'dispose'; requestID: number }

/** Handled on arrival, outside the request queue. */
export type ParserWorkerControl = { type: 'deleteIndexControl'; requestID: number; action: 'continue' | 'cancel' }

export type ParserWorkerRequest =
  | ParserWorkerOneShotPrepareRequest
  | ParserWorkerSessionRequest
  | ParserWorkerControl

/** One-shot compatibility responses omit revision; session responses always carry it. */
export type ParserWorkerResponse = { revision?: number } & (
  | { type: 'sessionEdit'; requestID: number; result: import('./session-edit.js').SessionEditResult }
  | { type: 'readView'; requestID: number; result: import('../core/read-view.js').ReadViewCallResult }
  | { type: 'clashSource'; requestID: number; source: import('../core/clash-federation.js').ClashWire }
  | { type: 'clash'; requestID: number; clashReport: import('../core/clash.types.js').IfcClashReportSummaryAndRows }
  | { type: 'compare'; requestID: number; result: import('../core/compare.js').CompareCallResult }
  | { type: 'transform'; requestID: number; result: import('../core/transform.js').TransformReply }
  | { type: 'ids'; requestID: number; result: import('../ids/ids.types.js').IdsReportV1 }
  | { type: 'validate'; requestID: number; result: import('../core/validation.js').ValidateCallResult }
  | { type: 'editInspections'; requestID: number; inspections: import('./edit-inspection.js').IfcEditInspection[] }
  | { type: 'editInspection'; requestID: number; inspection: import('./edit-inspection.js').IfcEditInspection }
  | { type: 'editContext'; requestID: number; context: import('./edit-context.js').IfcEditContext }
  | { type: 'propertyScope'; requestID: number; scope: import('./edit-context.js').IfcPropertyScopePreview }
  | { type: 'bufferedSave'; requestID: number; bytes: Uint8Array; token: number }
  | { type: 'diff'; requestID: number; diff: import('../core/edit-diff.js').IfcEditDiff }
  | { type: 'editLedger'; requestID: number; ledger: import('./edit-ledger.js').IfcEditLedger }
  | { type: 'editLedgers'; requestID: number; ledgers: import('./edit-ledger.js').IfcEditLedgers }
  | { type: 'ledgerElements'; requestID: number; elements: import('./edit-ledger.js').IfcLedgerElements }
  | { type: 'saveAcknowledged'; requestID: number }
  | { type: 'pullSave'; requestID: number; begun?: import('../core/property-editor.js').IfcPullSave; chunk?: Uint8Array; complete?: boolean; state?: import('../core/property-editor.js').IfcPullSaveState }
  | { type: 'saveReleased'; requestID: number; released: boolean }
  | { type: 'editReferencesReady'; requestID: number }
  | { type: 'deleteIndexInfo'; requestID: number; info: IfcDeleteIndexInfo }
  /** Without a requestID: automatic preparation scheduled by a delete. */
  | { type: 'deleteIndexProgress'; requestID?: number; info: IfcDeleteIndexInfo }
  | { type: 'clearHistoryPreflight'; requestID: number; preflight: import('./editing.types.js').IfcClearHistoryPreflight }
  | { type: 'editing'; requestID: number; editing: IfcEditingState }
  | { type: 'mutation'; requestID: number; contentRevision?: bigint; editing: IfcEditingState; change: IfcRevisionChange }
  | { type: 'changeSummary'; requestID: number; change: IfcRevisionChange }
  | { type: 'geometryBatchesBegun' | 'geometryBatchesCancelled' | 'geometryBatchesClosed'; requestID: number; report: GeometryReport | undefined; memory: IfcGeometryBatchMemory | undefined }
  | ({ type: 'geometryBatch'; requestID: number; report: GeometryReport | undefined; memory: IfcGeometryBatchMemory | undefined } &
      ({ done: false; renderData: RenderDataWire } | { done: true; renderData?: never }))
  | { type: 'editedGeometry'; requestID: number; geometry: EditedGeometryWire; layout?: import('../core/geometry-options.js').RefreshSource | undefined }
  | { type: 'editedGeometryBatchesBegun'; requestID: number; pinnedRevision: bigint }
  | ({ type: 'editedGeometryBatch'; requestID: number; stats: import('../core/edited-geometry.types.js').IfcEditedGeometryStats | undefined; memory: IfcGeometryBatchMemory | undefined } &
      ({ done: false; renderData: RenderDataWire } | { done: true; renderData?: never }))
  | { type: 'editedGeometryBatchesClosed'; requestID: number; stats: import('../core/edited-geometry.types.js').IfcEditedGeometryStats | undefined; memory: IfcGeometryBatchMemory | undefined }
  | { type: 'editedGeometryStats'; requestID: number; stats: import('../core/edited-geometry.types.js').IfcEditedGeometryStats }
  | { type: 'geometryAdmission'; requestID: number; admission: import('../core/edited-geometry.types.js').IfcGeometryAdmission }
  | { type: 'refreshScene'; requestID: number; scene: import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene }
  | { type: 'refreshGeometry'; requestID: number; refresh: GeometryRefreshWire; layout?: import('../core/geometry-options.js').RefreshSource | undefined }
  | { type: 'refreshReleased'; requestID: number }
  | { type: 'editedGeometryStreamBegun'; requestID: number; pinnedRevision: bigint; summary: StreamSummary | undefined }
  | ({ type: 'editedGeometryStreamStep'; requestID: number; summary: StreamSummary | undefined } &
      ({ step: 'batch'; renderData: RenderDataWire } | { step: 'pending' | 'done' | 'cancelled'; renderData?: never }))
  | { type: 'editedGeometryStreamClosed'; requestID: number; summary: StreamSummary | undefined }
  | { type: 'ready'; version: string }
  | {
      type: 'progress'
      requestID?: number
      progress: PrepareSnapshotProgress
    }
  | { type: 'result'; snapshot: SnapshotWire }
  | { type: 'opened'; requestID: number; source?: Blob }
  | { type: 'elementIdentity'; requestID: number; identity: IfcElementIdentitySnapshot | undefined }
  | { type: 'snapshot'; requestID: number; snapshot: SnapshotWire; layout?: import('../core/geometry-options.js').RefreshSource | undefined }
  | {
      type: 'elementData'
      requestID: number
      elementData: IfcElementDataSnapshot | undefined
      cacheMetrics: IfcElementDataResolverCacheMetrics
    }
  | { type: 'sourceDigest'; requestID: number; digest: string }
  | { type: 'memoryStats'; requestID: number; memoryStats: IfcModelSessionMemoryStats }
  | { type: 'cacheCleared'; requestID: number; cacheMetrics: IfcElementDataResolverCacheMetrics }
  | { type: 'disposed'; requestID: number }
  | {
      type: 'error'
      requestID?: number
      name?: string
      message: string
      editError?: import('../errors.js').IfcEditErrorDetails & { code: import('../errors.js').IfcEditErrorCode }
      report?: import('../core/geometry-report.js').GeometryReport
      /** The worker's WASM instance trapped; its session has been disposed. */
      instanceFault?: boolean
      /** A post-publication host failure closed the worker's model. */
      sessionClosed?: boolean
      expectedAbiVersion?: number
      actualAbiVersion?: number
      schema?: string
    }
)
