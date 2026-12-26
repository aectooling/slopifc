import { sessionClash } from './core/clash.js'
import { prepareSelectedViewGeometry } from './core/model.js'
import { dispatchTransform } from './core/transform.js'
import { readEditContext, readPropertyScope } from './snapshot/edit-context.js'
import { isSessionEditRead } from './snapshot/session-edit.js'
import { dispatchSessionEdit, bootstrapSessionSource } from './snapshot/session-edit-dispatch.js'
import { dispatchReadView, readViewTransferables } from './core/read-view.js'
import { compareCallDisposed, compareTransferables, dispatchCompare, releaseCompareOwner, type CompareCall } from './core/compare.js'
import { dispatchIds } from './ids/ids-runner.js'
import { dispatchValidate } from './core/validation.js'
import { checkExpectedRevision } from './core/named-editor.js'
import { profileSync, profileBytes } from './diagnostics/edit-profile.js'
import { inspectEditing } from './snapshot/edit-inspection.js'
import { buildEditLedger, buildEditLedgers, editLedgerElements, prepareEditLedger } from './snapshot/edit-ledger.js'
import { modelEditingControl } from './core/model-access.js'
import { nativePublishConsumed } from './core/geometry-options.js'
import { withCallerSaveOwner } from './core/property-copies.js'
import { driveDeleteIndex, yieldToEvents } from './core/delete-index.js'
import { workerDeleteIndexPrepares } from './snapshot/worker-delete-index-controls.js'
import type { IfcGeometryBatchIterator, IfcGeometryBatchMemory } from './core/geometry-batches.types.js'
import type { GeometryReport } from './core/geometry-report.js'
import { toRenderDataWire } from './snapshot/render-data-wire.js'
import type { IfcModel, IfcPreparedModel } from './core/model.js'
import { createEngine } from './core/engine.js'
import { SLOPIFC_VERSION } from './core/version.js'
import type { CreateSlopIfcOptions, SlopIfcEngine } from './core/runtime.types.js'
import {
  IfcInvalidStateError,
  IfcInvalidArgumentError,
  isWasmInstanceFault,
  serializeWorkerError,
} from './errors.js'
import {
  createElementDataResolver,
  readElementIdentity,
  type IfcElementDataResolver,
} from './snapshot/element-data.js'
import {
  collectSnapshotTransferables,
  toSnapshotWire,
} from './snapshot/owned-snapshot.js'
import type {
  ParserWorkerOneShotPrepareRequest,
  ParserWorkerRequest,
  ParserWorkerResponse,
  ParserWorkerSessionRequest,
} from './snapshot/parser-worker-protocol.js'
import {
  prepareSessionSnapshot,
  prepareSnapshotLocal,
} from './snapshot/prepare-snapshot.js'

const workerGlobal = self as unknown as {
  onmessage: ((event: MessageEvent<ParserWorkerRequest>) => void) | null
  postMessage: (
    message: ParserWorkerResponse,
    options?: { transfer?: Transferable[] },
  ) => void
}

let runtime: SlopIfcEngine | undefined
let model: IfcModel | undefined
let prepared: IfcPreparedModel | undefined
let resolver: IfcElementDataResolver | undefined
let maxCacheEntries: number | undefined
let batches: IfcGeometryBatchIterator | undefined
let editedBatches: import('./core/edited-geometry.types.js').IfcEditedGeometryIterator | undefined
/** The scene-less geometry stream, and full refresh patches by token. */
let editedStream: import('./core/geometry-stream.types.js').IfcEditedGeometryStream | undefined
const fullStreams = new Map<number, import('./core/geometry-refresh.types.js').IfcGeometryFullStream>()
/**
 * Set on arrival, outside the queue: streams the host cancelled. A pull in
 * flight sees them once its window ends. A worker serves one session
 * (`served`), so these are keyed by stream alone.
 */
const cancelledStreams = new Set<string>()
/**
 * Full patch tokens published, discarded or cancelled: their streams answer
 * `done`, and no publish of any kind reaches them. Bounded: past
 * `MAX_RELEASED_TOKENS` the oldest is forgotten (a pull on it then reports
 * no such stream).
 */
const releasedTokens = new Set<number>()
const MAX_RELEASED_TOKENS = 4096
/**
 * One session per worker, and a dispose retires the worker. From the moment
 * a dispose arrives (outside the queue) the worker ignores every message but
 * `dispose`: queued requests never run, a running one posts nothing more,
 * and an in-flight delete-index prepare stops at its next chunk.
 */
let retired = false
/** Set by the first `open`: the worker refuses another. */
let served = false
const streamKey = (token: number | undefined) => token === undefined ? 'live' : `full:${token}`
/** A full patch was published, discarded or cancelled: its token never publishes again. */
function releaseFullStream(token: number): void {
  fullStreams.delete(token)
  cancelledStreams.delete(streamKey(token))
  releasedTokens.add(token)
  if (releasedTokens.size > MAX_RELEASED_TOKENS) releasedTokens.delete(releasedTokens.values().next().value!)
}
let lastBatchReport: GeometryReport | undefined
let lastBatchMemory: IfcGeometryBatchMemory | undefined
let queue = Promise.resolve()
/**
 * The Compare reply gate, checked right before a reply is posted: no reply
 * once a dispose has arrived (`retired`) or the session's shared dispose
 * flag (`call.closing`) is up. A Compare request paused ahead of the dispose
 * (a store streaming its Blob) checks `retired` too and stops without a
 * WASM write or store open (M7 C1b).
 */
function compareReplyClosed(call: CompareCall): boolean {
  return retired || compareCallDisposed(call)
}
// Delete-index controls bypass the queue: the prepare they steer holds it.
const prepares = workerDeleteIndexPrepares
/** The running delete-index prepare's own control: only it can hold the queue. */
let activePrepare: { cancelled: boolean; resume?: (() => void) | undefined } | undefined
let snapshotReady = false
let revision = 0

function postResponse(message: ParserWorkerResponse, options?: { transfer?: Transferable[] }): void {
  // Once a dispose has arrived, its own reply is the only one posted.
  if (retired && message.type !== 'disposed') return
  const response = 'requestID' in message && message.requestID !== undefined
    ? { ...message, revision }
    : message
  if ((globalThis as typeof globalThis & { __editProfile?: unknown }).__editProfile) {
    const size = (value: unknown): number => typeof value === 'string' ? value.length * 2 : typeof value === 'bigint' || typeof value === 'number' ? 8 : value instanceof ArrayBuffer ? value.byteLength : ArrayBuffer.isView(value) ? value.byteLength : value && typeof value === 'object' ? Object.values(value).reduce<number>((sum, child) => sum + size(child), 0) : 0
    profileBytes(`wire.${response.type}`, size(response))
    if ('change' in response) profileBytes(`change.${JSON.stringify(response.change, (_key, value) => typeof value === 'bigint' ? value.toString() : value)}`, 0)
  }
  profileSync(`post.${response.type}`, () => {
    if (options === undefined) workerGlobal.postMessage(response)
    else workerGlobal.postMessage(response, options)
  })
}

function closeEditedBatches(): void {
  const active = editedBatches
  editedBatches = undefined
  active?.close()
}

function closeEditedStreams(): void {
  const active = editedStream
  editedStream = undefined
  try { active?.close() }
  finally {
    // The model's close releases the patches themselves.
    for (const refresh of fullStreams.values()) refresh.stream.close()
    fullStreams.clear()
  }
}

/** Whether a publish request's own identity names this stored full patch. */
function ownsFullStream(full: import('./core/geometry-refresh.types.js').IfcGeometryFullStream, owner: bigint, scene: number, key: string, target: import('./core/geometry-refresh.types.js').IfcGeometryRefreshScene): boolean {
  return full.owner === owner && full.scene === scene && full.preparationKey === key && target.id === scene && target.owner === owner && target.preparationKey === key
}

/**
 * The pause after each stream window, in which a cancel or dispose that
 * arrived during the window is seen. Tests may supply their own pause
 * (`__slopifcStreamYield`) to deliver messages exactly there.
 */
function streamYield(): Promise<void> {
  const hook = (globalThis as { __slopifcStreamYield?: () => Promise<void> }).__slopifcStreamYield
  return hook ? hook() : yieldToEvents()
}

function targetStream(token: number | undefined) {
  const stream = token === undefined ? editedStream : fullStreams.get(token)?.stream
  if (!stream) throw new IfcInvalidStateError('no such edited geometry stream')
  return stream
}

/** Immutable batches only: an edited iteration has its own lifetime. */
function closeBatches(): void {
  const active = batches
  batches = undefined
  if (!active) return
  try { active.close() }
  finally {
    lastBatchReport = active.getReport()
    lastBatchMemory = active.getMemoryStats()
  }
}

function disposeSession(): void {
  try {
    try {
      try { closeEditedBatches() }
      finally {
        try { closeEditedStreams() }
        finally { closeBatches() }
      }
    } finally { resolver?.dispose() }
  } finally {
    try {
      // M7 C1b: compare stores hold whole sources; release them first.
      if (model !== undefined) releaseCompareOwner(model)
      if (prepared === undefined) model?.close()
      else prepared.dispose()
    } finally {
      snapshotReady = false
      revision = 0
      resolver = undefined
      prepared = undefined
      model = undefined
      runtime = undefined
      maxCacheEntries = undefined
      lastBatchReport = undefined
      lastBatchMemory = undefined
    }
  }
}

async function handleOneShot(
  message: ParserWorkerOneShotPrepareRequest,
): Promise<void> {
  if (model !== undefined) {
    throw new IfcInvalidStateError('a persistent parser session is already open')
  }
  const started = performance.now()
  const snapshot = await prepareSnapshotLocal(message.source, {
    ...message.options,
    worker: false,
    onProgress: (progress) => {
      postResponse({ type: 'progress', progress })
    },
  })
  const wire = toSnapshotWire(snapshot)
  const transfer = collectSnapshotTransferables(snapshot, wire.productStructure)
  postResponse({
    type: 'progress',
    progress: {
      phase: 'transferring',
      elapsedMs: performance.now() - started,
      schema: snapshot.schema,
      entityCount: snapshot.entityCount,
      sourceByteLength: snapshot.sourceByteLength,
    },
  })
  postResponse({ type: 'result', snapshot: wire }, { transfer })
}

async function handleSession(
  message: ParserWorkerSessionRequest,
): Promise<void> {
  const requestID = message.requestID
  switch (message.type) {
    case 'open': {
      // One session per worker, and a dispose ends the worker: the SDK makes
      // a new worker for each session, so no stream token, scene ID or
      // cancel record outlives its session.
      if (served) throw new IfcInvalidStateError('this parser worker already served a session; open a new worker')
      served = true
      maxCacheEntries = message.options.maxCacheEntries
      const {
        sourceName,
        wasmUrl,
        wasmBinary,
        wasmModule,
        initialMemoryPages,
        maximumMemoryPages,
      } = message.options
      const createOptions: CreateSlopIfcOptions = {}
      if (wasmModule !== undefined) createOptions.wasmModule = wasmModule
      if (wasmUrl !== undefined) createOptions.wasmUrl = wasmUrl
      if (wasmBinary !== undefined) createOptions.wasmBinary = wasmBinary
      if (initialMemoryPages !== undefined) {
        createOptions.initialMemoryPages = initialMemoryPages
      }
      if (maximumMemoryPages !== undefined) {
        createOptions.maximumMemoryPages = maximumMemoryPages
      }
      runtime = await createEngine(createOptions)
      const source = 'bootstrap' in message ? await bootstrapSessionSource(runtime, message.bootstrap) : undefined
      model = await runtime.open('source' in message ? message.source : source!, {
        ...(sourceName === undefined ? {} : { sourceName }),
      })
      postResponse({ type: 'opened', requestID, ...(source === undefined ? {} : { source }) })
      return
    }
    case 'beginGeometryBatches': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      if (batches) throw new IfcInvalidStateError('geometry batches already begun; close them first')
      lastBatchReport = undefined
      lastBatchMemory = undefined
      batches = model.iterGeometry(message.options)
      try {
        postResponse({ type: 'geometryBatchesBegun', requestID, report: batches.getReport(), memory: batches.getMemoryStats() })
      } catch (error) {
        try { closeBatches() } catch { /* Preserve the operation error. */ }
        throw error
      }
      return
    }
    case 'nextGeometryBatch': {
      if (!batches) throw new IfcInvalidStateError('geometry batches have not begun')
      try {
        const result = batches.next()
        const report = lastBatchReport = batches.getReport()
        const memory = lastBatchMemory = batches.getMemoryStats()
        if (result.done) {
          batches = undefined
          postResponse({ type: 'geometryBatch', requestID, done: true, report, memory })
        } else {
          const transfer = collectSnapshotTransferables({ renderData: result.value, metadata: undefined, grids: undefined })
          postResponse({
            type: 'geometryBatch', requestID, done: false,
            renderData: toRenderDataWire(result.value), report, memory,
          }, { transfer })
        }
      } catch (error) {
        try { closeBatches() } catch { /* Preserve the operation error. */ }
        throw error
      }
      return
    }
    case 'cancelGeometryBatches':
    case 'closeGeometryBatches': {
      if (message.type === 'cancelGeometryBatches') {
        if (!model) throw new IfcInvalidStateError('the parser session is not open')
        batches?.cancel()
      } else closeBatches() // Closing remains idempotent even after session disposal.
      const report = batches?.getReport() ?? lastBatchReport
      const memory = batches?.getMemoryStats() ?? lastBatchMemory
      postResponse({ type: message.type === 'cancelGeometryBatches' ? 'geometryBatchesCancelled' : 'geometryBatchesClosed', requestID, report, memory })
      return
    }
    case 'viewGeometry':
    case 'editedGeometry': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      const geometry = message.type === 'viewGeometry' ? prepareSelectedViewGeometry(model, message.selection, message.options) : model.prepareEditedGeometry(message.options)
      const transfer = collectSnapshotTransferables({ renderData: geometry.renderData, metadata: undefined, grids: undefined })
      postResponse({ type: 'editedGeometry', requestID, geometry: { ...geometry, renderData: toRenderDataWire(geometry.renderData) } }, { transfer })
      return
    }
    case 'beginEditedGeometryBatches': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      if (editedBatches) throw new IfcInvalidStateError('edited geometry batches already begun; close them first')
      editedBatches = model.iterEditedGeometry(message.options)
      postResponse({ type: 'editedGeometryBatchesBegun', requestID, pinnedRevision: editedBatches.revision })
      return
    }
    case 'nextEditedGeometryBatch': {
      const active = editedBatches
      if (!active) throw new IfcInvalidStateError('edited geometry batches have not begun')
      try {
        const result = active.next()
        const stats = active.getStats()
        const memory = active.getMemoryStats()
        if (result.done) {
          editedBatches = undefined
          postResponse({ type: 'editedGeometryBatch', requestID, done: true, stats, memory })
        } else {
          const transfer = collectSnapshotTransferables({ renderData: result.value, metadata: undefined, grids: undefined })
          postResponse({ type: 'editedGeometryBatch', requestID, done: false, renderData: toRenderDataWire(result.value), stats, memory }, { transfer })
        }
      } catch (error) {
        try { closeEditedBatches() } catch { /* Preserve the operation error. */ }
        throw error
      }
      return
    }
    case 'closeEditedGeometryBatches': {
      const active = editedBatches
      const stats = active?.getStats()
      const memory = active?.getMemoryStats()
      closeEditedBatches()
      postResponse({ type: 'editedGeometryBatchesClosed', requestID, stats, memory })
      return
    }
    case 'beginEditedGeometryStream': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      if (editedStream) throw new IfcInvalidStateError('an edited geometry stream is already active; close it first')
      cancelledStreams.delete(streamKey(undefined))
      editedStream = model.streamEditedGeometry(message.options)
      postResponse({ type: 'editedGeometryStreamBegun', requestID, pinnedRevision: editedStream.revision, summary: editedStream.getSummary() })
      return
    }
    case 'nextEditedGeometryStream': {
      const key = streamKey(message.token)
      if (message.token !== undefined && releasedTokens.has(message.token)) {
        postResponse({ type: 'editedGeometryStreamStep', requestID, step: 'done', summary: undefined })
        return
      }
      const stream = targetStream(message.token)
      if (cancelledStreams.has(key)) {
        postResponse({ type: 'editedGeometryStreamStep', requestID, step: 'cancelled', summary: stream.getSummary() })
        return
      }
      let step: import('./core/geometry-stream.types.js').IfcEditedGeometryStreamStep
      try { step = stream.pull() }
      catch (error) {
        if (message.token === undefined && editedStream === stream) editedStream = undefined
        throw error
      }
      // One window ran; let a cancel or dispose that arrived meanwhile be
      // seen. A cancelled window's batch is dropped, never posted.
      await streamYield()
      if (retired) return
      if (cancelledStreams.has(key)) {
        postResponse({ type: 'editedGeometryStreamStep', requestID, step: 'cancelled', summary: stream.getSummary() })
        return
      }
      if (step.kind === 'batch') {
        const transfer = collectSnapshotTransferables({ renderData: step.renderData, metadata: undefined, grids: undefined })
        postResponse({ type: 'editedGeometryStreamStep', requestID, step: 'batch', renderData: toRenderDataWire(step.renderData), summary: stream.getSummary() }, { transfer })
      } else {
        if (step.kind === 'done' && message.token === undefined && editedStream === stream) editedStream = undefined
        postResponse({ type: 'editedGeometryStreamStep', requestID, step: step.kind, summary: stream.getSummary() })
      }
      return
    }
    case 'closeEditedGeometryStream':
    case 'cancelEditedGeometryBatches': {
      const full = message.token === undefined ? undefined : fullStreams.get(message.token)
      const stream = message.token === undefined ? editedStream : full?.stream
      if (message.token === undefined) editedStream = undefined
      stream?.close()
      // Cancelling a full patch discards it for good: its token can never
      // publish. Closing one keeps the patch until publish or discard.
      if (message.type === 'cancelEditedGeometryBatches' && message.token !== undefined) {
        if (full !== undefined) {
          releaseFullStream(message.token)
          model?.discardGeometryRefresh(full)
        } else cancelledStreams.delete(streamKey(message.token))
      }
      postResponse({ type: 'editedGeometryStreamClosed', requestID, summary: stream?.getSummary() })
      return
    }
    case 'editedGeometryStats': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({ type: 'editedGeometryStats', requestID, stats: model.getEditedGeometryStats() })
      return
    }
    case 'geometryAdmission': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({ type: 'geometryAdmission', requestID, admission: model.getGeometryAdmission() })
      return
    }
    case 'openRefreshScene': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({ type: 'refreshScene', requestID, scene: model.openGeometryRefreshScene(message.options) })
      return
    }
    case 'refreshGeometry': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      const refresh = model.refreshGeometry(message.scene, message.options)
      if (refresh.kind === 'moves') {
        postResponse({ type: 'refreshGeometry', requestID, refresh }, { transfer: [refresh.rows.buffer, refresh.matrices.buffer] })
      } else if (refresh.kind === 'patch') {
        const transfer = refresh.renderData === undefined ? [] : collectSnapshotTransferables({ renderData: refresh.renderData, metadata: undefined, grids: undefined })
        postResponse({ type: 'refreshGeometry', requestID, refresh: { ...refresh, renderData: refresh.renderData === undefined ? undefined : toRenderDataWire(refresh.renderData) } }, { transfer })
      } else if (refresh.kind === 'full') {
        const transfer = collectSnapshotTransferables({ renderData: refresh.geometry.renderData, metadata: undefined, grids: undefined })
        postResponse({ type: 'refreshGeometry', requestID, refresh: { ...refresh, geometry: { ...refresh.geometry, renderData: toRenderDataWire(refresh.geometry.renderData) } } }, { transfer })
      } else if (refresh.kind === 'full_stream') {
        fullStreams.set(refresh.token, refresh)
        const { stream, ...wire } = refresh
        postResponse({ type: 'refreshGeometry', requestID, refresh: { ...wire, summary: stream.getSummary() } })
      } else postResponse({ type: 'refreshGeometry', requestID, refresh })
      return
    }
    case 'publishRefresh': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      const stored = fullStreams.get(message.token)
      // A full-stream token is only ever published as one, with every check
      // below: never through the plain patch path, whatever `kind` claims.
      if (message.kind !== 'full_stream' && (stored !== undefined || releasedTokens.has(message.token))) {
        throw new IfcInvalidStateError('this token is a full refresh stream; publish it as one')
      }
      // The request's own owner, scene and key must name the stored full patch.
      const full = message.kind === 'full_stream' && stored !== undefined && ownsFullStream(stored, message.owner, message.patchScene, message.preparationKey, message.scene) ? stored : undefined
      if (message.kind === 'full_stream' && full === undefined) {
        throw new IfcInvalidStateError(releasedTokens.has(message.token) ? 'this full refresh was published, discarded or cancelled' : 'no full refresh stream of this session has this token')
      }
      // A cancel recorded on arrival wins over a publish queued before it:
      // the patch is never published, and the queued cancel discards it.
      if (full && cancelledStreams.has(streamKey(full.token))) throw new IfcInvalidStateError('this full refresh was cancelled; refresh again')
      // The model refuses an undrained stream before reaching WASM; keep
      // the patch for a later publish or discard then.
      if (full && full.stream.getSummary()?.finished !== true) throw new IfcInvalidStateError('drain the full refresh stream before publishing it')
      const request = full ?? { kind: message.kind ?? 'patch', token: message.token, owner: message.owner, scene: message.patchScene, preparationKey: message.preparationKey } as import('./core/geometry-refresh.types.js').IfcGeometryRefresh
      try {
        const scene = model.publishGeometryRefresh(message.scene, request)
        postResponse({ type: 'refreshScene', requestID, scene })
      } finally {
        // Native publication releases the patch, published or refused; a
        // refusal before it (the model's own checks) keeps it.
        if (full && nativePublishConsumed.has(full)) releaseFullStream(full.token)
      }
      return
    }
    case 'discardRefresh': {
      const stored = fullStreams.get(message.token)
      // Discard names its patch by token and owner, as native does, and a
      // wrong owner is an error there too. Close and cancel name only the
      // stream, which this worker's one session owns, so they have no owner.
      if (stored !== undefined && stored.owner !== message.owner) throw new IfcInvalidStateError('another owner holds this full refresh stream')
      // Already released: nothing to discard.
      if (stored === undefined && releasedTokens.has(message.token)) {
        postResponse({ type: 'refreshReleased', requestID })
        return
      }
      if (model) model.discardGeometryRefresh(stored ?? { kind: 'patch', token: message.token, owner: message.owner } as import('./core/geometry-refresh.types.js').IfcGeometryRefresh)
      if (stored) releaseFullStream(message.token)
      postResponse({ type: 'refreshReleased', requestID })
      return
    }
    case 'closeRefreshScene': {
      if (model) model.closeGeometryRefreshScene(message.scene)
      postResponse({ type: 'refreshReleased', requestID })
      return
    }
    case 'prepare': {
      if (batches) throw new IfcInvalidStateError('close geometry batches before preparing')
      if (model === undefined) throw new IfcInvalidStateError('the parser session is not open')
      if (snapshotReady || prepared !== undefined) {
        throw new IfcInvalidStateError('session.prepareSnapshot() may only be called once')
      }
      const started = performance.now()
      const result = await prepareSessionSnapshot(model, {
        ...message.options,
        semanticIndex: message.options.semanticIndex === 'tolerant'
          ? 'tolerant'
          : true,
        onProgress: (progress) => {
          postResponse({ type: 'progress', requestID, progress })
        },
      })
      snapshotReady = true
      prepared = result.prepared
      const semanticIndex = prepared.getSemanticIndex()
      if (semanticIndex === undefined) {
        throw new IfcInvalidStateError('session preparation did not produce a semantic index')
      }
      resolver = createElementDataResolver(model, semanticIndex, maxCacheEntries)
      const snapshot = result.snapshot
      const wire = toSnapshotWire(snapshot)
      const transfer = collectSnapshotTransferables(snapshot, wire.productStructure)
      postResponse({
        type: 'progress',
        requestID,
        progress: {
          phase: 'transferring',
          elapsedMs: performance.now() - started,
          schema: snapshot.schema,
          entityCount: snapshot.entityCount,
          sourceByteLength: snapshot.sourceByteLength,
        },
      })
      postResponse(
        { type: 'snapshot', requestID, snapshot: wire },
        { transfer },
      )
      return
    }
    case 'enterEdit': {
      if (!model || !snapshotReady || batches) throw new IfcInvalidStateError('complete snapshot preparation before enterEditing()')
      const control = modelEditingControl(model)
      const index = control.enter(message.options, () => { resolver?.dispose(); resolver = undefined })
      resolver = index === undefined ? undefined : createElementDataResolver(model, index, maxCacheEntries)
      prepared = undefined
      postResponse({ type: 'editing', requestID, revision, editing: control.status() })
      return
    }
    case 'changeSummary': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({ type: 'changeSummary', requestID, change: modelEditingControl(model).summary() })
      return
    }
    case 'refreshRevision': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      const control = modelEditingControl(model)
      const change = control.summary()
      const index = control.refresh(change, () => { resolver?.dispose(); resolver = undefined }, message.rebuild)
      resolver = index === undefined ? undefined : createElementDataResolver(model, index, maxCacheEntries)
      revision = change.revision
      postResponse({ type: 'editing', requestID, editing: control.status() })
      return
    }
    case 'sessionEdit': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      let result
      try { result = dispatchSessionEdit(model, message.call) }
      finally { if (!isSessionEditRead(message.call.method)) { resolver?.dispose(); resolver = undefined } }
      if (!isSessionEditRead(message.call.method)) revision = Number(model.edit.getRevision())
      postResponse({ type: 'sessionEdit', requestID, revision, result })
      return
    }
    case 'propertyValues':
    case 'deleteEntities':
    case 'removeAddedPropertySet':
    case 'addPropertySet': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      // model.edit refreshes the model's owned semantics; discard the old resolver too.
      try {
        if (message.type === 'propertyValues') model.edit.setPropertyValues(message.edits, undefined, message.options)
        else if (message.type === 'deleteEntities') model.edit.deleteEntities(message.target, {
          ...message.options, onIndexProgress: info => postResponse({ type: 'deleteIndexProgress', info }),
        })
        else if (message.type === 'removeAddedPropertySet') model.edit.removeAddedPropertySet(message.set, message.options)
        else model.edit.addPropertySet(message.request)
      } finally { resolver?.dispose(); resolver = undefined }
      const control = modelEditingControl(model)
      const change = control.summary()
      revision = change.revision
      postResponse({ type: 'mutation', requestID, contentRevision: model.edit.getRevision(), editing: control.status(), change })
      return
    }
    case 'prepareDeleteIndex': {
      const control = prepares.get(requestID) ?? { cancelled: false }
      prepares.set(requestID, control)
      activePrepare = control
      try {
        if (!model) throw new IfcInvalidStateError('the parser session is not open')
        const edit = model.edit
        const info = await driveDeleteIndex(
          () => edit.advanceDeleteIndex(message.budget),
          () => { try { edit.cancelDeleteIndex() } catch { /* Model closed. */ } },
          {
            cancelled: () => control.cancelled ? new IfcInvalidStateError('delete index preparation was cancelled') : undefined,
            onProgress: info => {
              postResponse({ type: 'deleteIndexProgress', requestID, info })
              // A dispose cancels the build: it never waits for an ack again.
              if (!message.acknowledge || info.phase === 'ready' || control.cancelled) return
              return new Promise<void>(resolve => { control.resume = resolve })
            },
          },
          // An acknowledged build already waits for the host between chunks.
          // Otherwise yield one macrotask per chunk so a cancel, from an abort
          // or from dispose, is seen before the next chunk.
          message.acknowledge ? async () => {} : yieldToEvents,
        )
        postResponse({ type: 'deleteIndexInfo', requestID, info })
      } finally {
        prepares.delete(requestID)
        activePrepare = undefined
      }
      return
    }
    case 'releaseDeleteIndex':
    case 'deleteIndexInfo': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      const info = message.type === 'releaseDeleteIndex' ? model.edit.releaseDeleteIndex() : model.edit.getDeleteIndexInfo()
      postResponse({ type: 'deleteIndexInfo', requestID, info })
      return
    }
    case 'prepareEditReferences': {
      if (!model || model.getState() !== 'editing') throw new IfcInvalidStateError('enter editing first')
      model.edit.referenceOwners(0n, 'property')
      prepareEditLedger(model)
      postResponse({ type: 'editReferencesReady', requestID })
      return
    }
    case 'inspectEdits': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      if (!message.expressIDs.length || message.expressIDs.length > 500) throw new IfcInvalidArgumentError('Inspect between 1 and 500 elements.')
      postResponse({ type: 'editInspections', requestID, inspections: message.expressIDs.map(expressID => inspectEditing(model!, { expressID }, revision)) })
      return
    }
    case 'inspectEdit': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      postResponse({ type: 'editInspection', requestID, inspection: inspectEditing(model, { expressID: message.expressID }, revision) })
      return
    }
    case 'editContext': {
      if (!model || model.getState() !== 'editing') throw new IfcInvalidStateError('enter editing first')
      postResponse({ type: 'editContext', requestID, context: readEditContext(model, message.expressID) })
      return
    }
    case 'propertyScope': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      postResponse({ type: 'propertyScope', requestID, scope: readPropertyScope(model, message.set, message.property, message.offset, message.includeIds) })
      return
    }
    case 'pullSave': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      // The worker's own owner counter is not the caller's: never default it.
      if (message.op === 'begin' && (!Number.isInteger(message.owner) || message.owner < 1)) throw new IfcInvalidArgumentError('beginSave needs the owner its caller drew.')
      if (message.op === 'begin') { const { chunkSize, options, owner } = message, edit = model.edit; postResponse({ type: 'pullSave', requestID, begun: withCallerSaveOwner(owner, () => edit.beginSave(chunkSize, options)) }); return }
      if (message.op === 'next') {
        const chunk = model.edit.nextSaveChunk(message.token)
        postResponse(chunk ? { type: 'pullSave', requestID, chunk } : { type: 'pullSave', requestID }, chunk ? { transfer: [chunk.buffer as ArrayBuffer] } : undefined)
        return
      }
      if (message.op === 'accept') { postResponse({ type: 'pullSave', requestID, complete: model.edit.acceptSaveChunk(message.token) }); return }
      if (message.op === 'state') { postResponse({ type: 'pullSave', requestID, state: model.edit.saveState(message.token) }); return }
      model.edit.cancelSave(message.token)
      postResponse({ type: 'pullSave', requestID })
      return
    }
    case 'saveBuffered': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      // The worker's own issuer counter is not the caller's: never default it.
      if (!Number.isInteger(message.owner) || message.owner < 1) throw new IfcInvalidArgumentError('saveBuffered needs the owner its caller drew.')
      const edit = model.edit, options = message.options
      const saved = withCallerSaveOwner(message.owner, () => edit.saveBuffered(options))
      try { postResponse({ type: 'bufferedSave', requestID, ...saved }, { transfer: [saved.bytes.buffer as ArrayBuffer] }) }
      catch (error) { model.edit.releaseSave(saved.token); throw error }
      return
    }
    case 'readView': {
      // M6 A1a: one bounded page or pin operation per queued request, so a
      // pin snapshots committed state between requests. Pages transfer.
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      const result = dispatchReadView(model, message.call)
      postResponse({ type: 'readView', requestID, result }, { transfer: readViewTransferables(result) })
      return
    }
    case 'clash': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      let clashReport
      try {
        clashReport = sessionClash(model, message.options)
      } finally {
        const rebound = modelEditingControl(model).rebindSessionPrepared()
        if (rebound) {
          prepared = rebound
          resolver?.dispose()
          const sem = rebound.getSemanticIndex()
          resolver = sem ? createElementDataResolver(model, sem, maxCacheEntries) : undefined
        }
      }
      postResponse({ type: 'clash', requestID, clashReport })
      return
    }
    case 'compare': {
      // M7 C1b: one Compare call per queued request; a store streams its
      // Blob in bounded slices inside this request.
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      const result = await dispatchCompare(model, message.call, () => retired)
      // The SDK rejected this request when it disposed; post nothing.
      if (compareReplyClosed(message.call)) return
      postResponse({ type: 'compare', requestID, result }, { transfer: compareTransferables(result) })
      return
    }
    case 'transform': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      const call = message.call
      const deadline = performance.now() + 16
      let result = dispatchTransform(model, call)
      if (call.op === 'relay' && call.batch && (call.action === 'single_step' || call.action === 'target_plan')) {
        // Keep the same bounded WASM slices while avoiding a host round trip
        // for every slice. Leave the worker queue before continuing planning.
        for (let steps = 1; steps < 128 && performance.now() < deadline; steps++) {
          if (result.op !== 'relay' || result.bytes.length !== 0) break
          result = dispatchTransform(model, call)
        }
      }
      const chunk = result.op === 'next' ? result.chunk : result.op === 'relay' ? result.bytes : undefined
      postResponse({ type: 'transform', requestID, result }, { transfer: chunk?.buffer instanceof ArrayBuffer ? [chunk.buffer] : [] })
      return
    }
    case 'ids': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({ type:'ids', requestID, result:dispatchIds(model,message.call) })
      return
    }
    case 'validate': {
      // M6 A1b: one validation or preflight per queued request, over pins
      // of committed state; the JSON crosses as a string.
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({ type: 'validate', requestID, result: dispatchValidate(model, message.call) })
      return
    }
    case 'diff': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      postResponse({ type: 'diff', requestID, diff: model.edit.diff(message.baseline) })
      return
    }
    case 'editLedger': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      postResponse({ type: 'editLedger', requestID, ledger: buildEditLedger(model, message.baseline) })
      return
    }
    case 'editLedgers': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      postResponse({ type: 'editLedgers', requestID, ledgers: buildEditLedgers(model) })
      return
    }
    case 'ledgerElements': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      postResponse({ type: 'ledgerElements', requestID, elements: editLedgerElements(model, message.ids, message.options.filter, message.options.offset, message.options.limit) })
      return
    }
    case 'markSaved':
    case 'releaseSave': {
      if (!model || !['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      if (message.type === 'markSaved') model.edit.markSaved(message.token, message.options)
      else { postResponse({ type: 'saveReleased', requestID, released: model.edit.releaseSave(message.token) }); return }
      postResponse({ type: 'saveAcknowledged', requestID })
      return
    }
    case 'clearHistoryPreflight': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({ type: 'clearHistoryPreflight', requestID, preflight: modelEditingControl(model).canClearHistory() })
      return
    }
    case 'clearHistory':
    case 'commit':
    case 'undo':
    case 'redo': {
      if (!model) throw new IfcInvalidStateError('the parser session is not open')
      checkExpectedRevision(model.edit.getRevision(), message.options)
      const result = modelEditingControl(model).mutate(message.type, message.type === 'commit' ? message.edits : [], () => { resolver?.dispose(); resolver = undefined })
      revision = result.change.revision
      postResponse({ type: 'mutation', requestID, revision, ...result })
      return
    }
    case 'elementIdentity': {
      if (!model || !snapshotReady) throw new IfcInvalidStateError('prepareSnapshot() must complete before getElementIdentity()')
      postResponse({ type: 'elementIdentity', requestID, revision, identity: readElementIdentity(model, message.expressID, message.includeDescription) })
      return
    }
    case 'elementData': {
      if (!model || !snapshotReady) {
        throw new IfcInvalidStateError('prepareSnapshot() must complete before getElementData()')
      }
      resolver ??= createElementDataResolver(model, modelEditingControl(model).index(), maxCacheEntries)
      const elementData = resolver.resolve(message.expressID, { includeContext: message.includeContext === true })
      postResponse({
        type: 'elementData',
        revision,
        requestID,
        elementData,
        cacheMetrics: resolver.getCacheMetrics(),
      })
      return
    }
    case 'sourceDigest': {
      if (model === undefined) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({ type: 'sourceDigest', requestID, digest: model.getSourceDigest() })
      return
    }
    case 'memoryStats': {
      if (model === undefined) throw new IfcInvalidStateError('the parser session is not open')
      postResponse({
        type: 'memoryStats', requestID, memoryStats: model.getMemoryStats(),
      })
      return
    }
    case 'clearCache': {
      if (!snapshotReady) {
        throw new IfcInvalidStateError('prepareSnapshot() must complete before clearCache()')
      }
      resolver?.clearCache()
      postResponse({ type: 'cacheCleared', requestID, revision, cacheMetrics: resolver?.getCacheMetrics() ?? { definitionEntries: 0, definitionHits: 0, definitionMisses: 0, materialEntries: 0, materialHits: 0, materialMisses: 0, projectUnitsResolved: false } })
      return
    }
    case 'dispose': {
      // The session's records go with it (`disposeSession`).
      disposeSession()
      postResponse({ type: 'disposed', requestID })
      return
    }
  }
}

async function dispatch(message: Exclude<ParserWorkerRequest, { type: 'deleteIndexControl' }>): Promise<void> {
  // A request queued before a dispose never runs; only the dispose does.
  if (retired && message.type !== 'dispose') return
  if (
    message.type === 'prepare'
    && !('requestID' in message)
  ) {
    try {
      await handleOneShot(message)
    } catch (error) {
      postResponse({
        type: 'error',
        ...serializeWorkerError(error),
      })
    }
    return
  }

  try {
    await handleSession(message)
  } catch (error) {
    const sessionClosed = model?.isClosed() === true || isWasmInstanceFault(error)
    if (
      message.type === 'open'
      || (message.type === 'prepare' && batches === undefined)
      || model?.isClosed()
      || isWasmInstanceFault(error)
    ) {
      // A trapped instance is closed by the model without re-entering WASM;
      // drop the rest of the session so later requests cannot reach it.
      try { disposeSession() } catch { /* Report the operation error. */ }
    }
    // A Compare request skipped or stopped by a dispose: the SDK has already
    // rejected it, so the reply gate posts nothing.
    if (message.type === 'compare' && compareReplyClosed(message.call)) return
    postResponse({
      type: 'error',
      requestID: message.requestID,
      ...serializeWorkerError(error),
      ...(sessionClosed ? { sessionClosed: true } : {}),
    })
  }
}

workerGlobal.onmessage = (event) => {
  const message = event.data
  // A retired worker ignores everything but `dispose`, answered each time.
  if (retired && message?.type !== 'dispose') return
  if (message?.type === 'deleteIndexControl') {
    const control = prepares.get(message.requestID)
    if (control === undefined) return
    if (message.action === 'cancel') control.cancelled = true
    const resume = control.resume
    control.resume = undefined
    resume?.()
    return
  }
  // Register a prepare on arrival: a cancel can reach it while it is queued.
  if (message?.type === 'prepareDeleteIndex') prepares.set(message.requestID, { cancelled: false })
  // Seen by a stream pull in flight, before these run in the queue.
  if (message?.type === 'cancelEditedGeometryBatches') cancelledStreams.add(streamKey(message.token))
  if (message?.type === 'dispose') {
    // Retire: queued requests are skipped (`dispatch`), a running one posts
    // nothing (`postResponse`), a Compare call stops (`retired`, M7 C1b),
    // and the running delete-index prepare is cancelled and released from
    // its ack. Queued prepares never run, so their registrations just go.
    retired = true
    if (activePrepare) {
      activePrepare.cancelled = true
      const resume = activePrepare.resume
      activePrepare.resume = undefined
      resume?.()
    }
    prepares.clear()
  }
  queue = queue.then(() => dispatch(message))
}

postResponse({ type: 'ready', version: SLOPIFC_VERSION })
