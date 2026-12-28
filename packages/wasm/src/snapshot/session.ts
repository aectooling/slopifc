import { clashSources } from '../core/clash-federation.js'
import { withClashCancellation } from '../core/clash-options.js'
import { transformMethods, type TransformCall } from '../core/transform.js'
import { sessionEditTransferables, sessionEditMethods, isSessionEditRead } from './session-edit.js'
import { copyHeaderStamp, type IfcBootstrapOptions } from '../core/authoring.js'
import { acquireSessionReadView, copyViewSelection, copyReadViewCall, readViewError, sessionPointMethods, sessionReadViewStats, sessionReadViewID, type ReadViewCall } from '../core/read-view.js'
import { compareInSession, copyCompareCall, createSharedFlag, openSessionCompareStore, raiseSharedFlag, type CompareCall } from '../core/compare.js'
import { runIds } from '../ids/ids-runner.js'
import { copyValidateCall, sessionPreflight, sessionValidate, type ValidateInvoke } from '../core/validation.js'
import { copyMutationOptions, type IfcMutationOptions } from '../core/named-editor.js'
import { editEntityId } from '../abi/edit-values.js'
import { copyAddPropertySet, copyPropertyEdits, allocatePullOwner } from '../core/property-copies.js'
import { abortReason, copyPrepareDeleteIndexOptions, notifyObserver, type IfcDeleteIndexInfo } from '../core/delete-index.js'
import { checkOptionKeys, checkSessionSnapshotOptions, elementDataKeys, elementIdentityKeys, sessionKeys } from '../core/option-keys.js'
import { toSafeNumber } from '../core/values.js'
import { registerSessionRefresh } from './session-internal.js'
import type { EditValueInput, IfcAttributeEdit, IfcMutationResult } from './editing.types.js'
import { createAsyncBatches, type BatchSnapshot } from './session-batches.js'
import { fromRenderDataWire } from './render-data-wire.js'
import { copyEditedOptions, createAsyncEditedGeometry, createAsyncEditedGeometryStream, copyStreamOptions, assertPatchScene, copyRefreshOptions, copySceneOptions, refreshSources } from '../core/geometry-options.js'
import type { IfcGeometryBatchMemory } from '../core/geometry-batches.types.js'
import { workerInput } from './input-transfer.js'
import { shouldUseWorker, startParserWorker, workerCrashMessage } from './parser-worker.js'
import {
  IfcClosedModelError,
  IfcEnvironmentError,
  IfcError,
  IfcInvalidArgumentError,
  IfcInvalidStateError,
  IfcParseError,
  isWasmInstanceFault,
  restoreWorkerError,
  sessionEditError,
} from '../errors.js'
import type {
  CreateSlopIfcOptions,
  IfcSource,
  SlopIfcEngine,
} from '../core/runtime.types.js'
import {
  type IfcElementDataSnapshot,
} from './element-data.js'
import { cacheLimit, putCached, sessionFaultError, copyAttributeEdits, copyDeleteTarget, elementDataID, DEFAULT_SAVE_CHUNK, assertExpressID, sessionMetrics, EMPTY_RESOLVER_METRICS } from './session-common.js'
import { fromSnapshotWire } from './owned-snapshot.js'
import type {
  ParserWorkerResponse,
  ParserWorkerSessionRequest,
} from './parser-worker-protocol.js'
import { workerWasmUrl } from './worker-wasm-url.js'
import type {
  IfcModelSession,
  OpenSessionOptions,
} from './session.types.js'
import type { PrepareSnapshotOptions } from './snapshot.types.js'

export type {
  IfcAsyncGeometryBatchIterator,
  IfcModelSessionMemoryStats,
  IfcModelSession,
  IfcModelSessionCacheMetrics,
  OpenSessionOptions,
} from './session.types.js'

type PendingWorkerRequest = {
  readonly resolve: (message: ParserWorkerResponse) => void
  readonly reject: (error: unknown) => void
  readonly onProgress?: PrepareSnapshotOptions['onProgress']
  /** Set on a delete-index prepare: dispose asks the worker to cancel it. */
  readonly deleteIndex?: { readonly onProgress?: (info: IfcDeleteIndexInfo) => void }
}

async function openWorkerSession(
  input: { source: IfcSource } | { bootstrap: IfcBootstrapOptions },
  options: OpenSessionOptions,
  createOptions: CreateSlopIfcOptions,
): Promise<{ session: IfcModelSession; source: Blob | undefined }> {
  const limit = cacheLimit(options.maxCacheEntries)
  const onDeleteIndexProgress = options.onDeleteIndexProgress
  options.signal?.throwIfAborted()
  const payload = 'source' in input ? workerInput(input.source, options.transferInput) : undefined
  // Resolve a selected URL before waiting for the worker: the document base
  // may change while the worker starts. A cached module has highest priority.
  const runtimeOptions = createOptions.wasmModule !== undefined
    ? { wasmModule: createOptions.wasmModule }
    : createOptions.wasmBinary !== undefined
      ? {
          wasmBinary: createOptions.wasmBinary,
          ...(createOptions.wasmUrl === undefined
            ? {}
            // Preserve the existing conflicting-options error from the worker.
            : { wasmUrl: typeof createOptions.wasmUrl === 'string'
              ? createOptions.wasmUrl
              : createOptions.wasmUrl.href }),
        }
      : {
          wasmUrl: workerWasmUrl(createOptions.wasmUrl)
            ?? new URL('../slopifc.wasm', import.meta.url).href,
        }
  const { worker, ready: workerReady, terminate } = startParserWorker(options.workerUrl)
  let active: ReturnType<typeof createAsyncBatches> | undefined
  let editedActive = false
  let streamActive = false
  /**
   * A worker stream: one request per window. `token` names a full refresh
   * patch's stream. Cancel is posted at once; the worker sees it on arrival
   * and the pull in flight reports `cancelled` instead of a batch.
   */
  /** This session's worker full refreshes: ownership, checked before anything changes. */
  const workerOwned = new WeakSet<object>()
  // Layout IDs belong to this worker. Stream and scene frames carry
  // their own reference but can never identify a one-shot table.
  const layouts = new WeakMap<object, import('../core/geometry-options.js').RefreshSource>()
  const rememberFrame = (frame: import('../core/geometry-stream.types.js').IfcGeometryStreamFrame | undefined) => {
    if (frame && !refreshSources.has(frame.origin)) refreshSources.set(frame.origin, { origin: [...frame.origin], reference: [...frame.reference] })
  }
  /** Worker full refreshes published or discarded: a later cancel changes nothing. */
  const workerSettled = new WeakSet<object>()
  /** Worker full refreshes cancelled through their stream: never published. */
  const workerCancelled = new WeakSet<object>()
  const assertWorkerOwned = (refresh: { kind: string }) => {
    if (refresh.kind === 'full_stream' && !workerOwned.has(refresh)) throw new IfcInvalidStateError('this full refresh stream belongs to another session')
  }
  /**
   * A worker stream. For a full refresh, `onCancel` returns whether the
   * patch is still held; if so the cancel is sent, even after the stream
   * ended, and the worker discards the patch for good.
   */
  const workerStream = (revision: bigint, token: number | undefined, initial: import('../core/geometry-stream.types.js').IfcEditedGeometryStreamSummary | undefined, release: () => void, onCancel?: () => boolean) => {
    let summary = initial
    const target = token === undefined ? {} : { token }
    return createAsyncEditedGeometryStream(
      revision,
      async () => {
        const response = await request({ type: 'nextEditedGeometryStream', requestID: nextRequestID++, ...target })
        if (response.type !== 'editedGeometryStreamStep') throw new IfcParseError('unexpected edited geometry stream response')
        summary = response.summary ?? summary
        if (response.step === 'batch') {
          const renderData = fromRenderDataWire(response.renderData)
          const frame = summary?.frame
          if (frame) {
            rememberFrame(frame)
            refreshSources.set(renderData.modelOrigin, refreshSources.get(frame.origin)!)
          }
          return { kind: 'batch' as const, renderData }
        }
        return { kind: response.step }
      },
      async () => {
        const response = await request({ type: 'closeEditedGeometryStream', requestID: nextRequestID++, ...target })
        if (response.type !== 'editedGeometryStreamClosed') throw new IfcParseError('unexpected edited geometry stream response')
        summary = response.summary ?? summary
      },
      async () => {
        if (onCancel !== undefined && !onCancel()) return
        const response = await request({ type: 'cancelEditedGeometryBatches', requestID: nextRequestID++, ...target })
        if (response.type !== 'editedGeometryStreamClosed') throw new IfcParseError('unexpected edited geometry stream response')
        summary = response.summary ?? summary
      },
      () => {
        rememberFrame(summary?.frame)
        return summary
      },
      release,
      assertUsable,
      onCancel !== undefined,
    )
  }
  let disposed = false
  // M7 C1b: raised by dispose() before its message, so Compare work in the
  // worker (a paused slice, a running engine job) stops at its next check.
  const disposeFlag = createSharedFlag()
  let ready = false
  let readyReject: ((error: unknown) => void) | undefined
  let nextRequestID = 1
  let disposalRequestID: number | undefined
  let disposalTimer: ReturnType<typeof setTimeout> | undefined
  let elementHits = 0
  let elementMisses = 0
  let resolverMetrics = EMPTY_RESOLVER_METRICS
  let snapshotReady = false
  let snapshotRequested = false
  let cacheGeneration = 0
  let revision = 0
  let editing = false
  const pending = new Map<number, PendingWorkerRequest>()
  const elements = new Map<
    number | string,
    { revision: number; value: Promise<IfcElementDataSnapshot | undefined> }
  >()
  // Settles with the worker's start, or earlier when an abort disposes the session.
  const readyPromise = new Promise<void>((resolve, reject) => {
    readyReject = reject
    workerReady.then(() => { ready = true; resolve() }, reject)
  })

  // Set when the worker reports that its WASM instance trapped.
  let fault: Error | undefined
  const disposedError = () => fault === undefined
    ? new IfcClosedModelError('the model session is disposed')
    : sessionFaultError(fault)
  const cleanupWorker = () => {
    if (disposalTimer !== undefined) clearTimeout(disposalTimer)
    disposalTimer = undefined
    worker.removeEventListener('message', onMessage)
    worker.removeEventListener('messageerror', onMessageError)
    worker.removeEventListener('error', onError)
    terminate()
  }
  const rejectPending = (error: unknown) => {
    readyReject?.(error)
    readyReject = undefined
    for (const request of pending.values()) request.reject(error)
    pending.clear()
  }
  const crash = (message: string) => {
    // Until the worker is ready, `startParserWorker` reports its failures.
    if (disposed || !ready) return
    disposed = true
    elements.clear()
    const error = new IfcEnvironmentError(message)
    active?.invalidate(error)
    rejectPending(error)
    cleanupWorker()
  }
  const onMessage = (event: MessageEvent<ParserWorkerResponse>) => {
    const message = event.data
    if (
      disposed
      && message?.type === 'disposed'
      && message.requestID === disposalRequestID
    ) {
      cleanupWorker()
      return
    }
    if (message?.type === 'deleteIndexProgress') {
      if (message.requestID === undefined) {
        if (!disposed) notifyObserver(onDeleteIndexProgress, message.info)
        return
      }
      pending.get(message.requestID)?.deleteIndex?.onProgress?.(message.info)
      return
    }
    if (message?.type === 'progress' && message.requestID !== undefined) {
      const request = pending.get(message.requestID)
      if (request === undefined) return
      try {
        request.onProgress?.(message.progress)
      } catch (error) {
        pending.delete(message.requestID)
        request.reject(error)
        session.dispose()
      }
      return
    }
    const requestID = 'requestID' in (message ?? {})
      ? (message as { requestID?: number }).requestID
      : undefined
    if (requestID === undefined) return
    const request = pending.get(requestID)
    if (request === undefined) return
    pending.delete(requestID)
    if (message.type !== 'error' && 'revision' in message && message.revision !== undefined && message.revision < revision) {
      request.reject(new IfcInvalidStateError('stale worker response revision'))
      return
    }
    if (message.type !== 'error' && 'revision' in message && message.revision !== undefined) revision = message.revision
    if (editing && (message.type === 'elementData' || message.type === 'elementIdentity') && !('revision' in message)) {
      request.reject(new IfcInvalidStateError('worker response is missing its revision'))
      return
    }
    if (message.type === 'error') {
      const error = sessionEditError(restoreWorkerError(message))
      request.reject(error)
      if (isWasmInstanceFault(error)) {
        // The worker already dropped its trapped session; release ours.
        fault ??= error
        session.dispose()
      } else if (message.sessionClosed) session.dispose()
    } else {
      request.resolve(message)
    }
  }
  const onError = (event: ErrorEvent) => {
    crash(workerCrashMessage(event))
  }
  // Without this, a response that fails to deserialize never settles its request.
  const onMessageError = () => {
    crash('a parser worker message could not be deserialized')
  }
  worker.addEventListener('message', onMessage)
  worker.addEventListener('messageerror', onMessageError)
  worker.addEventListener('error', onError)

  const assertUsable = () => {
    if (disposed) throw disposedError()
  }
  const request = (
    message: ParserWorkerSessionRequest,
    onProgress?: PrepareSnapshotOptions['onProgress'],
    transfer: ArrayBuffer[] = [],
  ) => new Promise<ParserWorkerResponse>((resolve, reject) => {
    assertUsable()
    pending.set(message.requestID, { resolve, reject, onProgress })
    try {
      worker.postMessage(message, transfer)
    } catch (error) {
      pending.delete(message.requestID)
      reject(error)
    }
  })

  const mutate = async (operation: 'commit' | 'undo' | 'redo' | 'clearHistory', edits: readonly IfcAttributeEdit<EditValueInput>[] = [], options: IfcMutationOptions = {}): Promise<IfcMutationResult> => {
    const settings = copyMutationOptions(options)
    const batch = copyAttributeEdits(edits)
    assertUsable()
    elements.clear()
    cacheGeneration++
    const response = await request(operation === 'commit'
      ? { type: operation, requestID: nextRequestID++, edits: batch, options: settings }
      : { type: operation, requestID: nextRequestID++, options: settings })
    if (response.type !== 'mutation') throw new IfcParseError('unexpected mutation response')
    resolverMetrics = EMPTY_RESOLVER_METRICS
    return { contentRevision: response.contentRevision ?? BigInt(response.change.revision), editing: response.editing, change: response.change }
  }
  const propertyMutation = async (message: Extract<ParserWorkerSessionRequest, { type: 'propertyValues' | 'addPropertySet' | 'removeAddedPropertySet' | 'deleteEntities' }>): Promise<IfcMutationResult> => {
    assertUsable(); elements.clear(); cacheGeneration++
    const response = await request(message)
    if (response.type !== 'mutation') throw new IfcParseError('unexpected property mutation response')
    resolverMetrics = EMPTY_RESOLVER_METRICS
    return { contentRevision: response.contentRevision ?? BigInt(response.change.revision), editing: response.editing, change: response.change }
  }
  const workerReadView = async (call: ReadViewCall) => {
    const response = await request({ type: 'readView', requestID: nextRequestID++, call: copyReadViewCall(call) })
    if (response.type !== 'readView') throw new IfcParseError('unexpected read view response')
    return response.result
  }
  const workerCompare = async (call: CompareCall) => {
    const response = await request({ type: 'compare', requestID: nextRequestID++, call: { ...copyCompareCall(call), ...(disposeFlag === undefined ? {} : { closing: disposeFlag }) } })
    if (response.type !== 'compare') throw new IfcParseError('unexpected compare response')
    return response.result
  }
  const workerTransform = async (call: TransformCall) => {
    const transfer = call.op === 'relay' && call.action === 'target_add' && call.input?.buffer instanceof ArrayBuffer ? [call.input.buffer] : []
    const response = await request({ type: 'transform', requestID: nextRequestID++, call }, undefined, transfer)
    if (response.type !== 'transform') throw new IfcParseError('unexpected transform response')
    return response.result
  }
  const workerValidate: ValidateInvoke = async call => {
    const response = await request({ type: 'validate', requestID: nextRequestID++, call: copyValidateCall(call) })
    if (response.type !== 'validate') throw new IfcParseError('unexpected validation response')
    return response.result
  }
  const session: IfcModelSession = {
    ...transformMethods(workerTransform, view => sessionReadViewID(view, workerReadView)),
    ...sessionEditMethods(async call => {
      assertUsable()
      if (!isSessionEditRead(call.method)) { elements.clear(); cacheGeneration++ }
      const response = await request({ type: 'sessionEdit', requestID: nextRequestID++, call }, undefined, sessionEditTransferables(call))
      if (response.type !== 'sessionEdit') throw new IfcParseError('unexpected session edit response')
      if (!isSessionEditRead(call.method)) resolverMetrics = EMPTY_RESOLVER_METRICS
      return response.result
    }),
    async prepareViewGeometry(view, options) {
      assertUsable()
      const selection = view !== null && typeof view === 'object' && 'release' in view ? sessionReadViewID(view, workerReadView) : copyViewSelection(view)
      const copied = copyEditedOptions(options)
      let response
      try { response = await request({ type: 'viewGeometry', requestID: nextRequestID++, selection, options: copied }) }
      catch (error) { throw readViewError(error) }
      if (response.type !== 'editedGeometry') throw new IfcParseError('unexpected view geometry response')
      const renderData = fromRenderDataWire(response.geometry.renderData)
      if (response.layout) layouts.set(renderData.modelOrigin, response.layout)
      return Object.freeze({ ...response.geometry, renderData })
    },
    async prepareEditedGeometry(options) {
      assertUsable()
      const copied = copyEditedOptions(options)
      const response = await request({ type: 'editedGeometry', requestID: nextRequestID++, options: copied })
      if (response.type !== 'editedGeometry') throw new IfcParseError('unexpected edited geometry response')
      const renderData = fromRenderDataWire(response.geometry.renderData)
      if (response.layout !== undefined) layouts.set(renderData.modelOrigin, response.layout)
      return Object.freeze({ ...response.geometry, renderData })
    },
    async iterEditedGeometry(options) {
      assertUsable()
      if (editedActive) throw new IfcInvalidStateError('an edited geometry iterator is already active')
      const copied = copyEditedOptions(options)
      const begun = await request({ type: 'beginEditedGeometryBatches', requestID: nextRequestID++, options: copied })
      if (begun.type !== 'editedGeometryBatchesBegun') throw new IfcParseError('unexpected edited geometry response')
      editedActive = true
      let observed: { stats: import('../core/edited-geometry.types.js').IfcEditedGeometryStats | undefined; memory: IfcGeometryBatchMemory | undefined } = { stats: undefined, memory: undefined }
      return createAsyncEditedGeometry(
        begun.pinnedRevision,
        async () => {
          const response = await request({ type: 'nextEditedGeometryBatch', requestID: nextRequestID++ })
          if (response.type !== 'editedGeometryBatch') throw new IfcParseError('unexpected edited geometry response')
          observed = { stats: response.stats, memory: response.memory }
          if (response.done) return { done: true, value: undefined }
          return { done: false, value: fromRenderDataWire(response.renderData) }
        },
        async () => {
          const response = await request({ type: 'closeEditedGeometryBatches', requestID: nextRequestID++ })
          if (response.type !== 'editedGeometryBatchesClosed') throw new IfcParseError('unexpected edited geometry response')
          observed = { stats: response.stats ?? observed.stats, memory: response.memory ?? observed.memory }
        },
        () => observed,
        () => { editedActive = false },
        assertUsable,
      )
    },
    async streamEditedGeometry(options) {
      assertUsable()
      if (streamActive) throw new IfcInvalidStateError('an edited geometry stream is already active')
      const copied = copyStreamOptions(options)
      const begun = await request({ type: 'beginEditedGeometryStream', requestID: nextRequestID++, options: copied })
      if (begun.type !== 'editedGeometryStreamBegun') throw new IfcParseError('unexpected edited geometry stream response')
      streamActive = true
      return workerStream(begun.pinnedRevision, undefined, begun.summary, () => { streamActive = false })
    },
    async getGeometryAdmission() {
      assertUsable()
      const response = await request({ type: 'geometryAdmission', requestID: nextRequestID++ })
      if (response.type !== 'geometryAdmission') throw new IfcParseError('unexpected geometry admission response')
      return response.admission
    },
    async getEditedGeometryStats() {
      assertUsable()
      const response = await request({ type: 'editedGeometryStats', requestID: nextRequestID++ })
      if (response.type !== 'editedGeometryStats') throw new IfcParseError('unexpected edited geometry response')
      return response.stats
    },
    async openGeometryRefreshScene(options) {
      assertUsable()
      const copied = copySceneOptions(options, layouts)
      const layout = copied.modelOrigin === undefined ? undefined : layouts.get(copied.modelOrigin)
      const response = await request({ type: 'openRefreshScene', requestID: nextRequestID++, options: copied, layout })
      if (response.type !== 'refreshScene') throw new IfcParseError('unexpected geometry refresh response')
      if (!response.scene.frame?.unverified) rememberFrame(response.scene.frame)
      return response.scene
    },
    async refreshGeometry(scene, options) {
      assertUsable()
      const copied = copyRefreshOptions(options)
      const response = await request({ type: 'refreshGeometry', requestID: nextRequestID++, scene, options: copied })
      if (response.type !== 'refreshGeometry') throw new IfcParseError('unexpected geometry refresh response')
      const wire = response.refresh
      if (wire.kind === 'moves') return Object.freeze(wire)
      if (wire.kind === 'patch') {
        const renderData = wire.renderData && fromRenderDataWire(wire.renderData)
        if (renderData && response.layout) layouts.set(renderData.modelOrigin, response.layout)
        return Object.freeze({ ...wire, renderData })
      }
      if (wire.kind === 'full') {
        const renderData = fromRenderDataWire(wire.geometry.renderData)
        if (response.layout !== undefined) layouts.set(renderData.modelOrigin, response.layout)
        return Object.freeze({ ...wire, geometry: Object.freeze({ ...wire.geometry, renderData }) })
      }
      if (wire.kind === 'full_stream') {
        const { summary, ...rest } = wire
        let wrapped: import('../core/geometry-refresh.types.js').IfcAsyncGeometryFullStream
        // The worker discards a cancelled full patch for good.
        const stream = workerStream(wire.contentRevision, wire.token, summary, () => {}, () => {
          if (workerSettled.has(wrapped)) return false
          workerCancelled.add(wrapped)
          return true
        })
        wrapped = Object.freeze({ ...rest, stream })
        workerOwned.add(wrapped)
        return wrapped
      }
      return wire
    },
    async publishGeometryRefresh(scene, refresh) {
      assertUsable()
      assertWorkerOwned(refresh)
      assertPatchScene(scene, refresh)
      if (refresh.kind === 'full_stream' && workerCancelled.has(refresh)) throw new IfcInvalidStateError('this full refresh was cancelled; refresh again')
      if (refresh.kind === 'full_stream' && workerSettled.has(refresh)) throw new IfcInvalidStateError('this full refresh was published, discarded or cancelled')
      if (refresh.kind === 'full_stream' && refresh.stream.getSummary()?.finished !== true) throw new IfcInvalidStateError('drain the full refresh stream before publishing it')
      const response = await request({ type: 'publishRefresh', requestID: nextRequestID++, scene, token: refresh.token, owner: refresh.owner, patchScene: refresh.scene, preparationKey: refresh.preparationKey, kind: refresh.kind })
      if (response.type !== 'refreshScene') throw new IfcParseError('unexpected geometry refresh response')
      // Published: the worker released the patch, and later pulls report the
      // end. A refusal keeps this refresh; if the worker released it anyway
      // (native refused it, or a cancel won), its stream reports the end and
      // a discard is answered as already released.
      if (refresh.kind === 'full_stream') {
        workerSettled.add(refresh)
        await refresh.stream.close().catch(() => {})
      }
      if (!response.scene.frame?.unverified) rememberFrame(response.scene.frame)
      return response.scene
    },
    async discardGeometryRefresh(refresh) {
      if (refresh.kind !== 'moves' && refresh.kind !== 'patch' && refresh.kind !== 'full_refresh_required' && refresh.kind !== 'full_stream') return
      assertWorkerOwned(refresh)
      if (refresh.kind === 'full_stream') {
        if (workerSettled.has(refresh) || workerCancelled.has(refresh)) return
        workerSettled.add(refresh)
      }
      const response = await request({ type: 'discardRefresh', requestID: nextRequestID++, token: refresh.token, owner: refresh.owner })
      if (response.type !== 'refreshReleased') throw new IfcParseError('unexpected geometry refresh response')
      if (refresh.kind === 'full_stream') await refresh.stream.close().catch(() => {})
    },
    async closeGeometryRefreshScene(scene) {
      const response = await request({ type: 'closeRefreshScene', requestID: nextRequestID++, scene })
      if (response.type !== 'refreshReleased') throw new IfcParseError('unexpected geometry refresh response')
    },
    async iterGeometry(options) {
      assertUsable()
      if (active || snapshotRequested) {
        throw new IfcInvalidStateError('session is busy or prepared')
      }
      let snapshot: BatchSnapshot = { report: undefined, memory: undefined }
      const send = async (type: 'beginGeometryBatches' | 'nextGeometryBatch' | 'closeGeometryBatches' | 'cancelGeometryBatches') => {
        const response = await request(type === 'beginGeometryBatches'
          ? { type, requestID: nextRequestID++, ...(options === undefined ? {} : { options }) }
          : { type, requestID: nextRequestID++ })
        if (!('report' in response) || response.type === 'error') throw new IfcParseError('unexpected geometry response')
        snapshot = { report: response.report, memory: response.memory }
        return response
      }
      active = createAsyncBatches(
        async () => {
          const response = await send('nextGeometryBatch')
          if (response.type !== 'geometryBatch') throw new IfcParseError('unexpected geometry response')
          if (response.done) return { done: true, value: undefined }
          return { done: false, value: fromRenderDataWire(response.renderData) }
        },
        async () => { await send('closeGeometryBatches') },
        async () => { await send('cancelGeometryBatches') },
        () => snapshot,
        () => { active = undefined },
        assertUsable,
      )
      const iterator = active
      try {
        await send('beginGeometryBatches')
        iterator.refresh()
        return iterator
      } catch (error) {
        await iterator.close().catch(() => {})
        throw error
      }
    },
    async prepareSnapshot(options = {}) {
      assertUsable()
      checkSessionSnapshotOptions(options)
      if (active) throw new IfcInvalidStateError('geometry iterator is active')
      if (snapshotRequested) {
        throw new IfcInvalidStateError(
          'session.prepareSnapshot() may only be called once',
        )
      }
      snapshotRequested = true
      const requestID = nextRequestID++
      const {
        worker: _worker,
        workerUrl: _workerUrl,
        onProgress,
        ...snapshotOptions
      } = options
      try {
        const response = await request({
          type: 'prepare',
          requestID,
          options: {
            ...snapshotOptions,
            semanticIndex: snapshotOptions.semanticIndex === 'tolerant'
              ? 'tolerant'
              : true,
          },
        }, onProgress)
        if (response.type !== 'snapshot') {
          throw new IfcParseError('parser worker returned an unexpected response')
        }
        const snapshot = fromSnapshotWire(response.snapshot)
        if (response.layout !== undefined && snapshot.renderData) layouts.set(snapshot.renderData.modelOrigin, response.layout)
        snapshotReady = true
        return snapshot
      } catch (error) {
        session.dispose()
        throw error
      }
    },
    async enterEditing(options = {}) {
      assertUsable()
      if (active) throw new IfcInvalidStateError('geometry iterator is active')
      elements.clear()
      cacheGeneration++
      const response = await request({ type: 'enterEdit', requestID: nextRequestID++, options })
      if (response.type !== 'editing') throw new IfcParseError('unexpected editing response')
      editing = true
      resolverMetrics = EMPTY_RESOLVER_METRICS
      return response.editing
    },
    async setPropertyValues(edits, options) {
      const settings = copyMutationOptions(options)
      const batch = copyPropertyEdits(edits)
      return propertyMutation({ type: 'propertyValues', requestID: nextRequestID++, edits: batch, options: settings })
    },
    async removeAddedPropertySet(set, options) {
      const settings = copyMutationOptions(options)
      const id = editEntityId(set)
      return propertyMutation({ type: 'removeAddedPropertySet', requestID: nextRequestID++, set: id, options: settings })
    },
    async addPropertySet(value) {
      const copy = copyAddPropertySet(value)
      return propertyMutation({ type: 'addPropertySet', requestID: nextRequestID++, request: copy })
    },
    async deleteEntities(target, options) {
      const settings = copyMutationOptions(options)
      const copy = copyDeleteTarget(target)
      return propertyMutation({ type: 'deleteEntities', requestID: nextRequestID++, target: copy, options: settings })
    },
    async prepareDeleteIndex(options) {
      const { budget, onProgress, signal } = copyPrepareDeleteIndexOptions(options)
      assertUsable()
      if (signal?.aborted) throw abortReason(signal)
      const requestID = nextRequestID++
      const control = (action: 'continue' | 'cancel') => {
        try { worker.postMessage({ type: 'deleteIndexControl', requestID, action }) } catch { /* The worker is gone. */ }
      }
      let onAbort: (() => void) | undefined
      // The callback for the ready notification settles after the final
      // response; the prepare reports its outcome, as a local session does.
      let readyCallback: Promise<void> | undefined
      // Once the worker reports the index ready, an abort no longer stops the
      // prepare; a local session has returned by then.
      let readySeen = false
      try {
        const response = await new Promise<ParserWorkerResponse>((resolve, reject) => {
          // The worker waits for an answer to each notification before its
          // next chunk, so a throw or rejection stops it where a local
          // session stops.
          const progress = (info: IfcDeleteIndexInfo) => {
            if (info.phase === 'ready') readySeen = true
            if (onProgress === undefined) return
            const settled = (async () => { await onProgress(info) })()
            if (info.phase === 'ready') {
              readyCallback = settled
              settled.catch(() => { /* Reported after the response, unless the request already ended. */ })
              return
            }
            settled.then(
              () => { if (pending.has(requestID)) control('continue') },
              error => {
                if (!pending.delete(requestID)) return
                control('cancel')
                reject(error)
              },
            )
          }
          pending.set(requestID, { resolve, reject, deleteIndex: { onProgress: progress } })
          onAbort = () => {
            if (readySeen || !pending.delete(requestID)) return
            reject(abortReason(signal!))
            control('cancel')
          }
          signal?.addEventListener('abort', onAbort, { once: true })
          try {
            worker.postMessage({ type: 'prepareDeleteIndex', requestID, budget, acknowledge: onProgress !== undefined })
          } catch (error) {
            pending.delete(requestID)
            reject(error)
          }
        })
        if (response.type !== 'deleteIndexInfo') throw new IfcParseError('unexpected delete index response')
        await readyCallback
        return response.info
      } finally {
        if (onAbort !== undefined) signal?.removeEventListener('abort', onAbort)
      }
    },
    async releaseDeleteIndex() {
      const response = await request({ type: 'releaseDeleteIndex', requestID: nextRequestID++ })
      if (response.type !== 'deleteIndexInfo') throw new IfcParseError('unexpected delete index response')
      return response.info
    },
    async getDeleteIndexInfo() {
      const response = await request({ type: 'deleteIndexInfo', requestID: nextRequestID++ })
      if (response.type !== 'deleteIndexInfo') throw new IfcParseError('unexpected delete index response')
      return response.info
    },
    async inspectEdits(expressIDs) {
      assertUsable()
      if (!expressIDs.length || expressIDs.length > 500) throw new IfcInvalidArgumentError('Inspect between 1 and 500 elements.')
      const response = await request({ type: 'inspectEdits', requestID: nextRequestID++, expressIDs: expressIDs.map(editEntityId) })
      if (response.type !== 'editInspections' || response.inspections.some(item => item.revision !== response.revision)) throw new IfcParseError('invalid edit inspection revision')
      return response.inspections
    },
    async inspectEdit(expressID) {
      assertUsable(); const id = editEntityId(expressID)
      const response = await request({ type: 'inspectEdit', requestID: nextRequestID++, expressID: id })
      if (response.type !== 'editInspection' || response.revision === undefined || response.inspection.revision !== response.revision) throw new IfcParseError('invalid edit inspection revision')
      return response.inspection
    },
    async getEditContext(id) {
      assertUsable()
      const response = await request({ type: 'editContext', requestID: nextRequestID++, expressID: toSafeNumber(editEntityId(id)) })
      if (response.type !== 'editContext') throw new IfcParseError('unexpected edit context response')
      return response.context
    },
    async getPropertyScope(set, property, offset = 0, includeIds = false) {
      assertUsable()
      const response = await request({ type: 'propertyScope', requestID: nextRequestID++, set: toSafeNumber(editEntityId(set)), property: toSafeNumber(editEntityId(property)), offset, includeIds })
      if (response.type !== 'propertyScope') throw new IfcParseError('unexpected property scope response')
      return response.scope
    },
    async saveBuffered(options) {
      const settings = copyMutationOptions(options)
      const response = await request({ type: 'saveBuffered', requestID: nextRequestID++, owner: allocatePullOwner(), options: settings })
      if (response.type !== 'bufferedSave' || response.revision === undefined) throw new IfcParseError('invalid buffered save response')
      return { bytes: response.bytes, token: response.token, revision: response.revision, contentRevision: BigInt(response.revision) }
    },
    async diff(baseline = 'saved') {
      assertUsable()
      const response = await request({ type: 'diff', requestID: nextRequestID++, baseline })
      if (response.type !== 'diff') throw new IfcInvalidStateError('unexpected diff response')
      return response.diff
    },
    acquireReadView(options) { return acquireSessionReadView(workerReadView, options) },
    ...sessionPointMethods(workerReadView),
    getReadViewStats() { return sessionReadViewStats(workerReadView) },
    detectClashes(options = {}) {
      return withClashCancellation(options, async settings => {
        assertUsable()
        const reply = await request({ type: 'clash', requestID: nextRequestID++, options: settings })
        if (reply.type !== 'clash') throw new IfcInvalidStateError('Unexpected clash response')
        return reply.clashReport
      })
    },
    compare(request) {
      // M7 C1b: the engine runs in this worker's owner; a shared flag stops
      // a running job when the page is cross-origin isolated.
      return compareInSession({
        invoke: workerCompare, sharedCancel: true, viewId: view => sessionReadViewID(view, workerReadView),
        ownerMemory: async () => { const result = await workerCompare({ op: 'stats' }); return result.op === 'stats' ? result.stats.memoryBytes : 0 },
      }, request)
    },
    openCompareStore(input, options) { return openSessionCompareStore(workerCompare, input, options) },
    runIds(input, options) {
      return runIds(async call => {
        const response = await request({ type: 'ids', requestID: nextRequestID++, call })
        if (response.type !== 'ids') throw new IfcParseError('unexpected IDS response')
        return response.result
      }, input, options)
    },
    validate(options) { return sessionValidate(workerValidate, options) },
    validatePreflight(options) { return sessionPreflight(workerValidate, options) },
    async prepareEditReferences() {
      assertUsable()
      const warm = () => request({ type: 'prepareEditReferences' as const, requestID: nextRequestID++ })
      for (;;) {
        try {
          const response = await warm()
          if (response.type !== 'editReferencesReady') throw new IfcInvalidStateError('unexpected edit references response')
          return
        } catch (error) {
          // Acknowledgements can be overtaken by multiple queued mutations.
          // Revalidate at the latest revision without replaying any edits.
          if (!(error instanceof IfcError) || error.code !== 'stale_revision' || error.message !== 'stale worker response revision') throw error
          assertUsable()
        }
      }
    },
    async getEditLedger(baseline = 'saved') {
      assertUsable()
      const response = await request({ type: 'editLedger', requestID: nextRequestID++, baseline })
      if (response.type !== 'editLedger') throw new IfcInvalidStateError('unexpected edit ledger response')
      return response.ledger
    },
    async getEditLedgers() {
      assertUsable()
      const response = await request({ type: 'editLedgers', requestID: nextRequestID++ })
      if (response.type !== 'editLedgers') throw new IfcInvalidStateError('unexpected edit ledgers response')
      return response.ledgers
    },
    async getLedgerElements(ids, options = {}) {
      assertUsable()
      const response = await request({ type: 'ledgerElements', requestID: nextRequestID++, ids: ids.map(elementDataID), options })
      if (response.type !== 'ledgerElements') throw new IfcInvalidStateError('unexpected ledger elements response')
      return response.elements
    },
    async markSaved(token, options) {
      const settings = copyMutationOptions(options)
      const copy = Number(token)
      await request({ type: 'markSaved', requestID: nextRequestID++, token: copy, options: settings })
    },
    async releaseSave(token) {
      assertUsable()
      const response = await request({ type: 'releaseSave', requestID: nextRequestID++, token })
      if (response.type !== 'saveReleased') throw new IfcInvalidStateError('unexpected save release response')
      return response.released
    },
    async beginSave(options = {}) {
      assertUsable()
      const settings = copyMutationOptions(options), chunkSize = options.chunkSize ?? DEFAULT_SAVE_CHUNK
      const response = await request({ type: 'pullSave', requestID: nextRequestID++, op: 'begin', chunkSize, owner: allocatePullOwner(), options: settings })
      if (response.type !== 'pullSave' || !response.begun) throw new IfcInvalidStateError('unexpected pull save response')
      return response.begun
    },
    async nextSaveChunk(token) {
      assertUsable()
      const response = await request({ type: 'pullSave', requestID: nextRequestID++, op: 'next', token: Number(token) })
      if (response.type !== 'pullSave') throw new IfcInvalidStateError('unexpected pull save response')
      return response.chunk
    },
    async acceptSaveChunk(token) {
      assertUsable()
      const response = await request({ type: 'pullSave', requestID: nextRequestID++, op: 'accept', token: Number(token) })
      if (response.type !== 'pullSave' || typeof response.complete !== 'boolean') throw new IfcInvalidStateError('unexpected pull save response')
      return response.complete
    },
    async cancelSave(token) {
      assertUsable()
      const response = await request({ type: 'pullSave', requestID: nextRequestID++, op: 'cancel', token: Number(token) })
      if (response.type !== 'pullSave') throw new IfcInvalidStateError('unexpected pull save response')
    },
    async saveState(token) {
      assertUsable()
      const response = await request({ type: 'pullSave', requestID: nextRequestID++, op: 'state', token: Number(token) })
      if (response.type !== 'pullSave' || typeof response.state !== 'string') throw new IfcInvalidStateError('unexpected pull save response')
      return response.state
    },
    commit(edits, options) { return mutate('commit', edits, options) },
    undo(options) { return mutate('undo', [], options) },
    redo(options) { return mutate('redo', [], options) },
    clearHistory(options) { return mutate('clearHistory', [], options) },
    async canClearHistory() {
      assertUsable()
      const response = await request({ type: 'clearHistoryPreflight', requestID: nextRequestID++ })
      if (response.type !== 'clearHistoryPreflight') throw new IfcParseError('unexpected preflight response')
      return response.preflight
    },
    async getChangeSummary() {
      assertUsable()
      const response = await request({ type: 'changeSummary', requestID: nextRequestID++ })
      if (response.type !== 'changeSummary') throw new IfcParseError('unexpected change summary response')
      return response.change
    },
    async getElementIdentity(inputID, options = {}) {
      assertUsable()
      checkOptionKeys(options, elementIdentityKeys, 'getElementIdentity()')
      const expressID = elementDataID(inputID)
      if (!snapshotReady) throw new IfcInvalidStateError('prepareSnapshot() must complete before getElementIdentity()')
      const response = await request({ type: 'elementIdentity', requestID: nextRequestID++, expressID, ...(options.includeDescription ? { includeDescription: true } : {}) })
      if (response.type !== 'elementIdentity') throw new IfcParseError('parser worker returned an unexpected response')
      return response.identity
    },
    getElementData(inputID, options = {}) {
      assertUsable()
      checkOptionKeys(options, elementDataKeys, 'getElementData()')
      const expressID = elementDataID(inputID)
      assertExpressID(expressID)
      if (!snapshotReady) {
        return Promise.reject(new IfcInvalidStateError(
          'prepareSnapshot() must complete before getElementData()',
        ))
      }
      const includeContext = options.includeContext === true
      const cacheKey = includeContext ? `context:${expressID}` : expressID
      const cached = elements.get(cacheKey)
      if (cached !== undefined && cached.revision === revision) {
        elementHits += 1
        return cached.value
      }
      elementMisses += 1
      const requestID = nextRequestID++
      const generation = cacheGeneration
      const result = request({ type: 'elementData', requestID, expressID, ...(includeContext ? { includeContext } : {}) })
        .then((response) => {
          if (response.type !== 'elementData') {
            throw new IfcParseError(
              'parser worker returned an unexpected response',
            )
          }
          if (generation === cacheGeneration) resolverMetrics = response.cacheMetrics
          if (elements.get(cacheKey) === entry) entry.revision = response.revision ?? 0
          return response.elementData
        })
      const entry = { revision, value: result }
      putCached(elements, cacheKey, entry, limit)
      result.catch(() => {
        if (elements.get(cacheKey) === entry) elements.delete(cacheKey)
      })
      return result
    },
    async clearCache() {
      assertUsable()
      if (!snapshotReady) {
        throw new IfcInvalidStateError('prepareSnapshot() must complete before clearCache()')
      }
      elements.clear()
      const generation = ++cacheGeneration
      const response = await request({ type: 'clearCache', requestID: nextRequestID++ })
      if (response.type !== 'cacheCleared') {
        throw new IfcParseError('parser worker returned an unexpected response')
      }
      if (generation === cacheGeneration) resolverMetrics = response.cacheMetrics
    },
    async getMemoryStats() {
      assertUsable()
      const response = await request({
        type: 'memoryStats', requestID: nextRequestID++,
      })
      if (response.type !== 'memoryStats') {
        throw new IfcParseError('parser worker returned an unexpected response')
      }
      return response.memoryStats
    },
    async getSourceDigest() {
      assertUsable()
      const response = await request({ type: 'sourceDigest', requestID: nextRequestID++ })
      if (response.type !== 'sourceDigest') throw new IfcParseError('parser worker returned an unexpected response')
      return response.digest
    },
    getCacheMetrics() {
      assertUsable()
      return sessionMetrics(
        elements,
        elementHits,
        elementMisses,
        resolverMetrics,
      )
    },
    isDisposed() {
      return disposed
    },
    dispose() {
      if (disposed) return
      disposed = true
      // First, synchronously: the worker's Compare checks see it before the message.
      raiseSharedFlag(disposeFlag)
      elements.clear()
      // The dispose itself cancels a delete-index prepare waiting for a
      // progress answer, in the worker, so the queued dispose runs.
      rejectPending(disposedError())
      active?.invalidate(disposedError())
      if (!ready) {
        cleanupWorker()
        return
      }
      disposalRequestID = nextRequestID++
      try {
        worker.postMessage({ type: 'dispose', requestID: disposalRequestID })
      } catch {
        cleanupWorker()
        return
      }
      disposalTimer = setTimeout(cleanupWorker, 1_000)
    },
    [Symbol.dispose]() {
      session.dispose()
    },
  }

  clashSources.set(session, async (options, alignment) => {
    assertUsable()
    const reply = await request({ type: 'clashSource', requestID: nextRequestID++, options, alignment })
    if (reply.type !== 'clashSource') throw new IfcInvalidStateError('Unexpected clash source response')
    const { renderData, second } = reply.source
    return { ...reply.source, renderData: fromRenderDataWire(renderData), second: second && fromRenderDataWire(second) }
  })
  registerSessionRefresh(session, async rebuild => {
    assertUsable()
    elements.clear()
    cacheGeneration++
    const response = await request({ type: 'refreshRevision', requestID: nextRequestID++, rebuild })
    if (response.type !== 'editing') throw new IfcParseError('unexpected revision response')
    resolverMetrics = EMPTY_RESOLVER_METRICS
    return response.editing
  })

  const abortSession = () => session.dispose()
  options.signal?.addEventListener('abort', abortSession, { once: true })

  try {
    await readyPromise
    options.signal?.throwIfAborted()
    const requestID = nextRequestID++
    const response = await request({
      type: 'open',
      requestID,
      ...('bootstrap' in input ? { bootstrap: input.bootstrap } : { source: payload!.source }),
      options: {
        ...runtimeOptions,
        ...(createOptions.initialMemoryPages === undefined
          ? {}
          : { initialMemoryPages: createOptions.initialMemoryPages }),
        ...(createOptions.maximumMemoryPages === undefined
          ? {}
          : { maximumMemoryPages: createOptions.maximumMemoryPages }),
        ...(options.sourceName === undefined
          ? {}
          : { sourceName: options.sourceName }),
        ...(options.maxCacheEntries === undefined ? {} : { maxCacheEntries: options.maxCacheEntries }),
      },
    }, undefined, payload?.transfer)
    if (response.type !== 'opened') {
      throw new IfcParseError('parser worker returned an unexpected response')
    }
    options.signal?.removeEventListener('abort', abortSession)
    return { session, source: response.source }
  } catch (error) {
    options.signal?.removeEventListener('abort', abortSession)
    session.dispose()
    options.signal?.throwIfAborted()
    throw error
  }
}

/** Open a parser session locally or in a dedicated browser worker. */
export async function openModelSession(
  runtime: SlopIfcEngine,
  source: IfcSource,
  options: OpenSessionOptions = {},
  createOptions: CreateSlopIfcOptions = {},
): Promise<IfcModelSession> {
  // Capture the option before asynchronous open/prepare or caller mutation.
  checkOptionKeys(options, sessionKeys, 'openSession()')
  cacheLimit(options.maxCacheEntries)
  options = { ...options }
  if (shouldUseWorker(options)) {
    return (await openWorkerSession({ source }, options, createOptions)).session
  }
  return (await import('./local-session.js')).openLocalSession(runtime, source, options)
}

export async function createModelSession(runtime: SlopIfcEngine, bootstrap: IfcBootstrapOptions, options: OpenSessionOptions, createOptions: CreateSlopIfcOptions): Promise<{ session: IfcModelSession; source: Blob }> {
  checkOptionKeys(options, sessionKeys, 'createSession()')
  const { headerStamp, ...rest } = bootstrap
  const request: IfcBootstrapOptions = structuredClone(rest)
  if (headerStamp !== undefined) request.headerStamp = copyHeaderStamp(headerStamp)
  options = { ...options }
  if (shouldUseWorker(options)) {
    const result = await openWorkerSession({ bootstrap: request }, options, createOptions)
    if (result.source === undefined) {
      result.session.dispose()
      throw new IfcParseError('parser worker did not return its authored IFC source')
    }
    return { session: result.session, source: result.source }
  }
  options.signal?.throwIfAborted()
  return (await import('./local-session.js')).createLocalSession(runtime, request, options)
}
