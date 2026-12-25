import type { IfcTransformMethods } from '../core/transform.js'
import type { IfcSessionEditMethods } from './session-edit.js'
import type { IfcMutationOptions } from '../core/named-editor.js'
import type { IfcDeleteIndexInfo, IfcPrepareDeleteIndexOptions } from '../core/delete-index.js'
import type { EditValueInput, EnterEditingOptions, IfcRevisionChange, IfcEditingState, IfcAttributeEdit, IfcDeleteTarget, IfcMutationResult } from './editing.types.js'
import type { IfcGeometryBatchOptions, IfcGeometryBatchMemory } from '../core/geometry-batches.types.js'
import type { GeometryReport } from '../core/geometry-report.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { RawMemoryStats } from '../abi/raw-api.types.js'
import type { IfcElementDataSnapshot, IfcElementIdentitySnapshot } from './element-data.js'
import type { IfcOwnedSnapshot } from './owned-snapshot.js'
import type { PrepareSnapshotOptions } from './snapshot.types.js'

export interface OpenSessionOptions {
  /** Opt in to worker input ownership transfer (default false). Full ArrayBuffers
   * and full Uint8Arrays detach on successful posting, including all aliases.
   * Slices copy only visible bytes into a transferred buffer; originals remain
   * attached. Shared buffers are rejected. Blob/File and local paths are unchanged.
   * Removes the input structured-clone copy, not native parser/WASM copies.
   */
  transferInput?: boolean

  /** Optional FIFO cap for each element/definition/material cache; 0 disables those caches.
   * Defaults to unlimited. Project units, in-flight requests and caller-held snapshots are separate. */
  maxCacheEntries?: number
  /** Reported in parser errors. Defaults to the File name or `model.ifc`. */
  sourceName?: string
  /** Use a dedicated parser worker when available. */
  worker?: boolean
  /**
   * Where the parser worker is, when the bundler does not emit it or it is
   * hosted elsewhere. A URL on another origin needs CORS headers and, under a
   * content security policy, the sources listed in the README. A relative
   * string is resolved against this package's module, so prefer an absolute URL.
   */
  workerUrl?: URL | string
  /** Cancels worker startup and model opening. */
  signal?: AbortSignal
  /** Observe automatically scheduled delete-index preparation. Read once, at open. Its
   * throw or rejection is ignored. */
  onDeleteIndexProgress?: (info: IfcDeleteIndexInfo) => void
}

export interface IfcModelSessionCacheMetrics {
  readonly elementEntries: number
  readonly elementHits: number
  readonly elementMisses: number
  readonly definitionEntries: number
  readonly definitionHits: number
  readonly definitionMisses: number
  readonly materialEntries: number
  readonly materialHits: number
  readonly materialMisses: number
  readonly projectUnitsResolved: boolean
}

/** Native retained allocations and WASM capacity. JS snapshots/caches are separate. */
export type IfcModelSessionMemoryStats = RawMemoryStats

export interface IfcAsyncGeometryBatchIterator extends AsyncIterableIterator<IfcRenderData>, AsyncDisposable {
  /** Request cancellation after earlier queued pulls. The next pull reports it. */
  cancel(): Promise<void>
  /** Stop new pulls, finish any in-flight pull, and release the producer once. */
  close(): Promise<void>
  return(): Promise<IteratorResult<IfcRenderData>>
  /** Latest observed owned snapshot, including after worker disposal. */
  getReport(): GeometryReport | undefined
  getMemoryStats(): IfcGeometryBatchMemory | undefined
}

export interface IfcAsyncEditedGeometryIterator extends AsyncIterableIterator<IfcRenderData>, AsyncDisposable {
  /** Content revision pinned for the iterator's lifetime. */
  readonly revision: bigint
  close(): Promise<void>
  return(): Promise<IteratorResult<IfcRenderData>>
  getStats(): import('../core/edited-geometry.types.js').IfcEditedGeometryStats | undefined
  getMemoryStats(): IfcGeometryBatchMemory | undefined
}

export interface IfcModelSession extends Disposable, IfcSessionEditMethods, IfcTransformMethods {
  /** Consume owned batches before preparation, with one active stream per session. */
  iterGeometry(options?: IfcGeometryBatchOptions): Promise<IfcAsyncGeometryBatchIterator>
  /** Prepare selected products at a selector or a pinned view of this session.
   * Enter editing first if a prepared snapshot has sealed the model.
   * The returned render data remains valid after releasing the view.
   */
  prepareViewGeometry(view: import('../core/read-view.js').IfcViewSelector | import('../core/read-view.js').IfcSessionReadView, options: import('../core/edited-geometry.types.js').IfcViewGeometryOptions): Promise<import('../core/edited-geometry.types.js').IfcEditedGeometry>
  /**
   * Selected or full geometry of the current edited revision (M4-B), pinned
   * for the request, without save/reopen. A refusal (for example
   * `maxRequestBytes`) rejects and leaves earlier results valid; compare a
   * result's `revision` with the session's to tell whether it is stale.
   */
  prepareEditedGeometry(options?: import('../core/edited-geometry.types.js').IfcGeometryPrepareOptions): Promise<import('../core/edited-geometry.types.js').IfcEditedGeometry>
  /** Owned batches of the current edited revision, pinned until the iterator closes. */
  iterEditedGeometry(options?: import('../core/edited-geometry.types.js').IfcEditedGeometryBatchOptions): Promise<IfcAsyncEditedGeometryIterator>
  /**
   * The current edited revision's full scene as a stream of product windows
   * (M6), one request per window. One stream per session; `cancel` stops it
   * after the window in flight, and dispose stops it with nothing posted.
   */
  streamEditedGeometry(options?: import('../core/geometry-stream.types.js').IfcEditedGeometryStreamOptions): Promise<import('../core/geometry-stream.types.js').IfcAsyncEditedGeometryStream>
  /** Mapped-mesh cache admission of the current revision, without preparing. */
  getGeometryAdmission(): Promise<import('../core/edited-geometry.types.js').IfcGeometryAdmission>
  /** Native counters of the last edited-geometry operation, including a refusal. */
  getEditedGeometryStats(): Promise<import('../core/edited-geometry.types.js').IfcEditedGeometryStats>
  /**
   * Product refresh (M6 B1): register the full scene displayed at the
   * current revision (render options, `modelOrigin`, product count).
   */
  openGeometryRefreshScene(options?: import('../core/geometry-refresh.types.js').IfcGeometryRefreshSceneOptions): Promise<import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene>
  /** Patched geometry of the products affected since the scene's revision, or a full-refresh reason. */
  refreshGeometry(scene: import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene, options?: import('../core/geometry-refresh.types.js').IfcGeometryRefreshOptions): Promise<import('../core/geometry-refresh.types.js').IfcAsyncGeometryRefresh>
  /** After applying a patch: the scene now shows its revision. Rejects with stale_revision once another patch moved it. */
  publishGeometryRefresh(scene: import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene, refresh: import('../core/geometry-refresh.types.js').IfcAsyncGeometryRefresh): Promise<import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene>
  /** Release an unpublished refresh; the scene keeps its revision. */
  discardGeometryRefresh(refresh: import('../core/geometry-refresh.types.js').IfcAsyncGeometryRefresh): Promise<void>
  closeGeometryRefreshScene(scene: import('../core/geometry-refresh.types.js').IfcGeometryRefreshScene): Promise<void>
  /** Prepare and copy the initial owned snapshot while retaining the parser. */
  prepareSnapshot(options?: Omit<PrepareSnapshotOptions, 'transferInput'>): Promise<IfcOwnedSnapshot>
  /** Release borrowed preparation after owning the snapshot; serialized with queries. */
  enterEditing(options?: EnterEditingOptions): Promise<IfcEditingState>
  /** Warm property references without mutating the document. Calling this method is optional; property mutations build the index lazily. */
  prepareEditReferences(): Promise<void>
  /** Atomically publish typed attribute updates after entering editing. */
  commit(edits: readonly IfcAttributeEdit<EditValueInput>[], options?: IfcMutationOptions): Promise<IfcMutationResult>
  /** Delete one or more live entities atomically. Refuses if any surviving entity references a target. Check `change.geometryChanged` for an affected scene. */
  deleteEntities(target: IfcDeleteTarget, options?: IfcMutationOptions): Promise<IfcMutationResult>
  /** Build the complete base index used for delete checks. Chunks yield to the event loop,
   * and the next chunk waits for a promise `onProgress` returns. A throwing or rejecting
   * `onProgress`, or an aborted `signal`, cancels the build and rejects with that error. */
  prepareDeleteIndex(options?: IfcPrepareDeleteIndexOptions): Promise<IfcDeleteIndexInfo>
  /** Return the delete index's pages. Automatic builds stay off until the next prepare. */
  releaseDeleteIndex(): Promise<IfcDeleteIndexInfo>
  getDeleteIndexInfo(): Promise<IfcDeleteIndexInfo>
  /** Atomically edit scalar properties; product scope isolates occurrences and preserves IFC wrapper types. */
  setPropertyValues(edits: readonly import('../core/property-editor.js').IfcPropertyEdit<EditValueInput>[], options?: IfcMutationOptions): Promise<IfcMutationResult>
  /** Add one occurrence set to the requested products as a single undo step. */
  addPropertySet(request: import('../core/property-editor.js').IfcAddPropertySet<EditValueInput>): Promise<IfcMutationResult>
  /** Remove a set added since the last save in one undoable transaction. */
  removeAddedPropertySet(set: bigint | number, options?: IfcMutationOptions): Promise<IfcMutationResult>
  /** Read owned edit fields and provenance at the current revision. Accepts a safe number or u64 bigint. */
  inspectEdit(expressID: number | bigint): Promise<import('./edit-inspection.js').IfcEditInspection>
  /** Inspect a bounded selection in one serialized request, at one revision. */
  inspectEdits(expressIDs: readonly (number | bigint)[]): Promise<import('./edit-inspection.js').IfcEditInspection[]>
  /** Read BIM context separately from the latency-sensitive editable inspection. */
  getEditContext(expressID: number | bigint): Promise<import('./edit-context.js').IfcEditContext>
  /** Page current core-visible users; IDs are copied only for explicit isolation. */
  getPropertyScope(set: number | bigint, property: number | bigint, offset?: number, includeIds?: boolean): Promise<import('./edit-context.js').IfcPropertyScopePreview>
  /** Copy current IFC bytes and retain a token; persist before markSaved and always releaseSave.
   * The token names this session (see beginSave): pass it back unchanged. */
  saveBuffered(options?: IfcMutationOptions): Promise<{ bytes: Uint8Array; token: number; /** @deprecated Use contentRevision. */ revision: number; contentRevision: bigint }>
  diff(baseline?: import('../core/edit-diff.js').IfcDiffBaseline): Promise<import('../core/edit-diff.js').IfcEditDiff>
  getEditLedger(baseline?: import('../core/edit-diff.js').IfcDiffBaseline): Promise<import('./edit-ledger.js').IfcEditLedger>
  /** Project both baselines at one revision, sharing current-side reads. */
  getEditLedgers?(): Promise<import('./edit-ledger.js').IfcEditLedgers>
  getLedgerElements(ids: readonly (number | bigint)[], options?: { filter?: string; offset?: number; limit?: number }): Promise<import('./edit-ledger.js').IfcLedgerElements>
  /** Acknowledge successful storage. A new revision or history clear invalidates the token.
   * A token from another session throws IfcInvalidStateError. */
  markSaved(token: number, options?: IfcMutationOptions): Promise<void>
  /** Free save storage without changing dirty state; true if released, false
   * if no longer active or issued by another session (it releases nothing). */
  releaseSave(token: number): Promise<boolean>
  /**
   * M5 pull save of the current revision, for bounded delivery to a sink.
   * Read each chunk with nextSaveChunk, persist it, then acceptSaveChunk.
   * Accepting the final chunk (when the accepted bytes reach `byteLength`)
   * acknowledges the save as markSaved does, so a host holds that acceptance
   * until its destination has closed. A later edit makes the save fail with
   * IfcStaleRevisionError. cancelSave abandons delivery; always releaseSave.
   * One pull per session: a new beginSave supersedes an earlier token.
   * Every save token (pull and buffered) names the session that issued it:
   * another session's token reads as `foreign` from saveState, the other save
   * calls refuse it, and releaseSave releases nothing for it. A bare native id
   * (a token without its owner) is refused by every call with
   * IfcInvalidArgumentError.
   */
  beginSave(options?: IfcMutationOptions & { /** Bytes per chunk; default 1 MiB. */ chunkSize?: number }): Promise<import('../core/property-editor.js').IfcPullSave>
  /** The next owned chunk, or undefined after the final acceptance. */
  nextSaveChunk(token: number): Promise<Uint8Array | undefined>
  /** Accept the pending chunk; true when it was the final one and the revision is now saved. */
  acceptSaveChunk(token: number): Promise<boolean>
  /** Abandon a pull save without acknowledging it; the token still needs releaseSave. */
  cancelSave(token: number): Promise<void>
  /**
   * Where a pull save is, read without changing it. A host whose final
   * acceptance reply was lost asks this: `complete` means it landed,
   * `pending` that it did not (accept again), `failed` that a newer revision
   * refused the pull for good, `released` that the token is gone (the raw
   * ABI returns invalid_argument for it), `foreign` that another session
   * issued it: decided from the token's owner alone, whatever the native id.
   */
  saveState(token: number): Promise<import('../core/property-editor.js').IfcPullSaveState>
  /** Undo one transaction and publish a new monotonic revision. */
  undo(options?: IfcMutationOptions): Promise<IfcMutationResult>
  /** Redo one transaction and publish a new monotonic revision. */
  redo(options?: IfcMutationOptions): Promise<IfcMutationResult>
  /** Allocation-free estimate of whether history reclamation fits in current memory. */
  canClearHistory(): Promise<import('./editing.types.js').IfcClearHistoryPreflight>
  /** Reclaim history while retaining content, revision and unsaved state. */
  clearHistory(options?: IfcMutationOptions): Promise<IfcMutationResult>
  /** Read the current revision and the last publication's touched IDs and invalidation flags. */
  getChangeSummary(): Promise<IfcRevisionChange>
  /** Resolve/cache semantic data. Pass includeContext for full precision, inferred
   * units and presentation context; plain reads preserve the pre-M1 contract.
   * Positive safe numbers or bigints fitting the snapshot's safe-number range; bad IDs throw invalid_entity_id. */
  getElementData(expressID: number | bigint, options?: import('./element-data.js').IfcElementDataOptions): Promise<IfcElementDataSnapshot | undefined>
  /** Lightweight lazy identity and placement; does not resolve property sets/materials. */
  getElementIdentity(expressID: number | bigint, options?: { includeDescription?: boolean }): Promise<IfcElementIdentitySnapshot | undefined>
  /** Clear JS caches after earlier requests finish; later requests use fresh caches.
   * Await completion before checking counts. Returned snapshots remain valid; hit/miss counters are cumulative. */
  clearCache(): Promise<void>
  /** Query the owning worker, or the local model, without copying model data. */
  getMemoryStats(): Promise<IfcModelSessionMemoryStats>
  /** SHA-256 of the session-owned source; no source copy or export to the host. */
  getSourceDigest(): Promise<string>
  /** Pin a selected revision for bounded paged reads. Defaults to current.
   * An expected stamp must match the selected point. Release the view when done. */
  acquireReadView(options?: import('../core/read-view.js').IfcAcquireReadViewOptions): Promise<import('../core/read-view.js').IfcSessionReadView>
  /** Retain the current revision, optionally under a name that survives clearHistory. */
  retainPoint(options?: import('../core/read-view.js').IfcRetainPointOptions): Promise<import('../core/read-view.js').IfcViewStamp>
  /** Release a named point by name or an anonymous revision point by stamp. */
  releasePoint(point: string | import('../core/read-view.js').IfcViewStamp): Promise<void>
  /** List the original, saved and explicit points, along with capacity counters. */
  getPoints(): Promise<import('../core/read-view.js').IfcPointList>
  /** Pin counters and charged snapshot bytes for this session's model. */
  getReadViewStats(): Promise<import('../core/read-view.js').IfcReadViewStats>
  /**
   * M7 C1b: compare two views of this session's owner, or a view against a
   * file streamed into the same owner (no second parse of this model). The
   * report holds both leases and any streamed store until `release()`.
   */
  runIds(input: string | Uint8Array, options?: import('../ids/ids.types.js').IdsOptions): Promise<import('../ids/ids.types.js').IdsReportV1>
  detectClashes(options?: import('../core/clash.types.js').IfcClashOptions): Promise<import('../core/clash.types.js').IfcClashReportSummaryAndRows>
  compare(request: import('../core/compare.js').IfcSessionCompareRequest): Promise<import('../core/compare.js').IfcCompareReport>
  /** M7 C1b: stream a second file into this owner once and reuse it as `{ store }` across comparisons. */
  openCompareStore(input: import('../core/compare.js').IfcCompareFileInput, options?: { signal?: AbortSignal }): Promise<import('../core/compare.js').IfcCompareStore>
  /** Validate one committed revision without saving or reopening (M6 A1b):
   * the current one, `view`'s, or the current one checked against
   * `expected`/`expectedRevision`. Budget version 2 (default) returns report
   * format 2; version 1 the legacy format. Owned; safe after dispose. A view
   * of another session is refused with `wrong_owner`. `signal` rejects the
   * promise as soon as it aborts; in a worker session a posted run still
   * completes (its result is discarded), so bound it with `workBudget`. */
  validate(options?: import('../core/validation.js').IfcLiveValidationOptions): Promise<import('../core/validation.js').IfcValidationReportV2 | import('../core/validation.js').IfcValidationReport>
  /** The candidate's report and its complete diagnostic delta against the
   * baseline (the opened revision unless `baseline` is given), independent
   * of `maxDiagnostics`. An `unknown` delta needs an explicit export override.
   * Views and `signal` behave as in `validate`. */
  validatePreflight(options?: import('../core/validation.js').IfcPreflightOptions): Promise<import('../core/validation.js').IfcPreflightResult>
  getCacheMetrics(): IfcModelSessionCacheMetrics
  isDisposed(): boolean
  dispose(): void
}
