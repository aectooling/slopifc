import { clashSources } from '../core/clash-federation.js'
/** The session that runs the engine on this thread; loaded only when one opens. */
import { editEntityId } from '../abi/edit-values.js'
import type { IfcBootstrapOptions } from '../core/authoring.js'
import { withClashCancellation } from '../core/clash-options.js'
import { sessionClash } from '../core/clash.js'
import { type CompareCall, copyCompareCall, dispatchCompare, compareInSession, openSessionCompareStore, releaseCompareOwner } from '../core/compare.js'
import { copyPrepareDeleteIndexOptions, abortReason, driveDeleteIndex, yieldToEvents } from '../core/delete-index.js'
import { createAsyncEditedGeometryStream, copyEditedOptions, createAsyncEditedGeometry, copyStreamOptions, copySceneOptions, copyRefreshOptions, nativePublishConsumed } from '../core/geometry-options.js'
import { modelFault, modelEditingControl } from '../core/model-access.js'
import { prepareSelectedViewGeometry } from '../core/model.js'
import type { IfcPreparedModel } from '../core/model.types.js'
import { type IfcMutationOptions, copyMutationOptions, checkExpectedRevision } from '../core/named-editor.js'
import { checkSessionSnapshotOptions, checkOptionKeys, elementIdentityKeys, elementDataKeys } from '../core/option-keys.js'
import { copyPropertyEdits, copyAddPropertySet } from '../core/property-copies.js'
import { type ReadViewCall, copyReadViewCall, dispatchReadView, sessionReadViewID, copyViewSelection, acquireSessionReadView, sessionPointMethods, sessionReadViewStats } from '../core/read-view.js'
import type { SlopIfcEngine, IfcSource } from '../core/runtime.types.js'
import { transformMethods, dispatchTransform } from '../core/transform.js'
import { type ValidateInvoke, copyValidateCall, checkAborted, dispatchValidate, sessionValidate, sessionPreflight } from '../core/validation.js'
import { toSafeNumber } from '../core/values.js'
import { IfcInvalidStateError, IfcClosedModelError, sessionEditError, IfcInvalidArgumentError } from '../errors.js'
import { runIds, dispatchIds } from '../ids/ids-runner.js'
import { readEditContext, readPropertyScope } from './edit-context.js'
import { inspectEditing } from './edit-inspection.js'
import { prepareEditLedger, buildEditLedger, buildEditLedgers, editLedgerElements } from './edit-ledger.js'
import type { EditValueInput, IfcAttributeEdit, IfcMutationResult } from './editing.types.js'
import { type IfcElementDataResolver, type IfcElementDataSnapshot, createElementDataResolver, readElementIdentity } from './element-data.js'
import { prepareSessionSnapshot } from './prepare-snapshot.js'
import { createAsyncBatches } from './session-batches.js'
import { cacheLimit, sessionFaultError, copyAttributeEdits, copyDeleteTarget, elementDataID, DEFAULT_SAVE_CHUNK, assertExpressID, putCached, sessionMetrics, EMPTY_RESOLVER_METRICS } from './session-common.js'
import { sessionEditMethods, isSessionEditRead } from './session-edit.js'
import { bootstrapSessionSource, dispatchSessionEdit } from './session-edit-dispatch.js'
import { registerSessionRefresh } from './session-internal.js'
import type { OpenSessionOptions, IfcModelSession } from './session.types.js'

export async function openLocalSession(
  runtime: SlopIfcEngine,
  source: IfcSource,
  options: OpenSessionOptions,
): Promise<IfcModelSession> {
  const limit = cacheLimit(options.maxCacheEntries)
  const onDeleteIndexProgress = options.onDeleteIndexProgress
  options.signal?.throwIfAborted()
  const model = await runtime.open(source, {
    ...(options.sourceName === undefined ? {} : { sourceName: options.sourceName }),
  })
  if (options.signal?.aborted) {
    model.close()
    options.signal.throwIfAborted()
  }
  let prepared: IfcPreparedModel | undefined
  let preparing = false
  let snapshotReady = false
  let preparationDone = Promise.resolve()
  let finishPreparation: (() => void) | undefined
  let resolver: IfcElementDataResolver | undefined
  let active: ReturnType<typeof createAsyncBatches> | undefined
  let editedActive = false
  let streamActive = false
  /** This session's full-stream refreshes, published, discarded or not: ownership. */
  const ownRefreshes = new WeakSet<object>()
  /**
   * This session's full-stream refreshes still holding a patch, to the
   * model's. An entry leaves on publish, discard or cancel, so a patch is
   * released once.
   */
  const fullRefreshes = new WeakMap<object, import('../core/geometry-refresh.types.js').IfcGeometryRefresh>()
  /** Full refreshes cancelled through their stream: discarded, never published. */
  const cancelledRefreshes = new WeakSet<object>()
  /**
   * A model stream behind the session's serialization. Cancel drops the
   * result of a pull in flight and closes the stream; `onCancel` discards a
   * full refresh's patch for good, even after the stream ended.
   */
  const localStream = (native: import('../core/geometry-stream.types.js').IfcEditedGeometryStream, release: () => void, onCancel?: () => Promise<void>) => createAsyncEditedGeometryStream(
    native.revision,
    async () => serialized(() => native.pull()),
    async () => serialized(() => native.close()),
    onCancel ?? (async () => {}),
    () => native.getSummary(),
    release,
    assertUsable,
    onCancel !== undefined,
  )
  /** Refuse a full refresh this session did not make, before touching anything. */
  const assertOwnRefresh = (refresh: { kind: string }) => {
    if (refresh.kind === 'full_stream' && !ownRefreshes.has(refresh)) throw new IfcInvalidStateError('this full refresh stream belongs to another session')
  }
  let disposed = false
  let elementHits = 0
  let elementMisses = 0
  let cacheBarrier = Promise.resolve()
  const elements = new Map<
    number | string,
    Promise<IfcElementDataSnapshot | undefined>
  >()

  // A trap closes the model from inside the failing call. Observe that here so
  // the session reports itself disposed and keeps reporting the trap.
  const syncFault = () => {
    const fault = modelFault(model)
    if (fault !== undefined && !disposed) session.dispose()
    return fault
  }
  const assertUsable = () => {
    const fault = syncFault()
    if (fault !== undefined) throw sessionFaultError(fault)
    if (disposed) throw new IfcClosedModelError('the model session is disposed')
  }
  const mutate = async (operation: 'commit' | 'undo' | 'redo' | 'clearHistory', edits: readonly IfcAttributeEdit<EditValueInput>[] = [], options: IfcMutationOptions = {}): Promise<IfcMutationResult> => {
    const settings = copyMutationOptions(options)
    const batch = copyAttributeEdits(edits)
    assertUsable()
    elements.clear()
    const result = cacheBarrier.then(() => {
      assertUsable()
      try {
        checkExpectedRevision(model.edit.getRevision(), settings)
        return modelEditingControl(model).mutate(operation, batch, () => { resolver?.dispose(); resolver = undefined })
      } catch (error) {
        if (model.isClosed()) session.dispose()
        throw error
      }
    })
    cacheBarrier = result.then(() => {}, () => {})
    return result.catch(error => { throw sessionEditError(error) })
  }
  const serialized = async <T>(operation: () => T): Promise<T> => {
    assertUsable()
    const result = cacheBarrier.then(() => { assertUsable(); return operation() })
    cacheBarrier = result.then(() => {}, () => {})
    return result.catch(error => { throw sessionEditError(error) })
  }
  const propertyMutation = async (operation: () => unknown): Promise<IfcMutationResult> => {
    elements.clear()
    return serialized(() => {
      if (!['open', 'editing'].includes(model.getState())) throw new IfcInvalidStateError('enter editing first')
      try { operation() }
      catch (error) { if (model.isClosed()) session.dispose(); throw error }
      finally { resolver?.dispose(); resolver = undefined }
      const control = modelEditingControl(model)
      return { contentRevision: model.edit.getRevision(), editing: control.status(), change: control.summary() }
    })
  }
  // M6 A1a: view calls share the session queue, so a pin snapshots committed
  // state between queued requests. Copy caller payloads before queueing.
  // M7 C1b: one invoke per session, so stores and views resolve to it.
  const localCompare = async (call: CompareCall) => {
    const copied = copyCompareCall(call)
    return await (await serialized(() => dispatchCompare(model, copied)))
  }
  const localReadView = (call: ReadViewCall) => {
    const copied = copyReadViewCall(call)
    return serialized(() => dispatchReadView(model, copied))
  }
  // M6 A1b: validation shares the queue too; an abort while queued refuses
  // the call when it reaches the front.
  const localValidate: ValidateInvoke = (call, signal) => {
    const copied = copyValidateCall(call)
    return serialized(() => { checkAborted(signal); return dispatchValidate(model, copied) })
  }
  const runClash = <T>(run: () => T) => serialized(() => {
    try { return run() } finally {
      const rebound = modelEditingControl(model).rebindSessionPrepared()
      if (rebound) {
        prepared = rebound
        resolver?.dispose()
        const sem = rebound.getSemanticIndex()
        resolver = sem ? createElementDataResolver(model, sem, limit === Infinity ? undefined : limit) : undefined
      }
    }
  })
  const session: IfcModelSession = {
    ...transformMethods(call => serialized(() => dispatchTransform(model, call)), view => sessionReadViewID(view, localReadView)),
    ...sessionEditMethods(call => serialized(() => {
      try { return dispatchSessionEdit(model, call) }
      catch (error) { if (model.isClosed()) session.dispose(); throw error }
      finally { if (!isSessionEditRead(call.method)) { elements.clear(); resolver?.dispose(); resolver = undefined } }
    })),
    async prepareViewGeometry(view, options) {
      assertUsable()
      const selection = view !== null && typeof view === 'object' && 'release' in view ? sessionReadViewID(view, localReadView) : copyViewSelection(view)
      const copied = copyEditedOptions(options)
      return serialized(() => prepareSelectedViewGeometry(model, selection, copied))
    },
    async prepareEditedGeometry(options) {
      assertUsable()
      const copied = copyEditedOptions(options)
      return serialized(() => model.prepareEditedGeometry(copied))
    },
    async iterEditedGeometry(options) {
      assertUsable()
      if (editedActive) throw new IfcInvalidStateError('an edited geometry iterator is already active')
      const copied = copyEditedOptions(options)
      const native = await serialized(() => model.iterEditedGeometry(copied))
      editedActive = true
      return createAsyncEditedGeometry(
        native.revision,
        async () => serialized(() => native.next()),
        async () => serialized(() => native.close()),
        () => ({ stats: native.getStats(), memory: native.getMemoryStats() }),
        () => { editedActive = false },
        assertUsable,
      )
    },
    async streamEditedGeometry(options) {
      assertUsable()
      if (streamActive) throw new IfcInvalidStateError('an edited geometry stream is already active')
      const copied = copyStreamOptions(options)
      const native = await serialized(() => model.streamEditedGeometry(copied))
      streamActive = true
      return localStream(native, () => { streamActive = false })
    },
    async getGeometryAdmission() {
      assertUsable()
      return serialized(() => model.getGeometryAdmission())
    },
    async getEditedGeometryStats() {
      assertUsable()
      return serialized(() => model.getEditedGeometryStats())
    },
    async openGeometryRefreshScene(options) {
      assertUsable()
      const copied = copySceneOptions(options)
      return serialized(() => model.openGeometryRefreshScene(copied))
    },
    async refreshGeometry(scene, options) {
      assertUsable()
      const copied = copyRefreshOptions(options)
      const refresh = await serialized(() => model.refreshGeometry(scene, copied))
      if (refresh.kind !== 'full_stream') return refresh
      let wrapped: import('../core/geometry-refresh.types.js').IfcAsyncGeometryFullStream
      const stream = localStream(refresh.stream, () => {}, async () => {
        // Only a patch not yet published or discarded is cancelled.
        if (!fullRefreshes.has(wrapped)) return
        fullRefreshes.delete(wrapped)
        cancelledRefreshes.add(wrapped)
        await serialized(() => model.discardGeometryRefresh(refresh))
      })
      wrapped = Object.freeze({ ...refresh, stream })
      ownRefreshes.add(wrapped)
      fullRefreshes.set(wrapped, refresh)
      return wrapped
    },
    async publishGeometryRefresh(scene, refresh) {
      assertUsable()
      assertOwnRefresh(refresh)
      if (refresh.kind === 'full_stream' && cancelledRefreshes.has(refresh)) throw new IfcInvalidStateError('this full refresh was cancelled; refresh again')
      const native = refresh.kind === 'full_stream' ? fullRefreshes.get(refresh) : refresh
      if (native === undefined) throw new IfcInvalidStateError('this full refresh was published, discarded or cancelled')
      try {
        return await serialized(() => {
          // Checked again right before native publication: a cancel,
          // discard or publish recorded while this one waited wins, as in
          // the worker.
          if (refresh.kind === 'full_stream') {
            if (cancelledRefreshes.has(refresh)) throw new IfcInvalidStateError('this full refresh was cancelled; refresh again')
            if (!fullRefreshes.has(refresh)) throw new IfcInvalidStateError('this full refresh was published, discarded or cancelled')
          }
          try { return model.publishGeometryRefresh(scene, native) }
          finally {
            // Released in this same serialized step, once native consumed the
            // patch; a refusal that keeps it keeps the refresh usable.
            if (refresh.kind === 'full_stream' && nativePublishConsumed.has(native)) fullRefreshes.delete(refresh)
          }
        })
      } finally {
        if (refresh.kind === 'full_stream' && nativePublishConsumed.has(native)) await refresh.stream.close()
      }
    },
    async discardGeometryRefresh(refresh) {
      assertOwnRefresh(refresh)
      const native = refresh.kind === 'full_stream' ? fullRefreshes.get(refresh) : refresh
      // Already published, discarded or cancelled: nothing to release.
      if (native === undefined) return
      if (refresh.kind === 'full_stream') fullRefreshes.delete(refresh)
      await serialized(() => model.discardGeometryRefresh(native))
      if (refresh.kind === 'full_stream') await refresh.stream.close()
    },
    async closeGeometryRefreshScene(scene) {
      return serialized(() => model.closeGeometryRefreshScene(scene))
    },
    async iterGeometry(options) {
      assertUsable()
      if (active || preparing || prepared) {
        throw new IfcInvalidStateError('session is busy or prepared')
      }
      const native = model.iterGeometry(options)
      active = createAsyncBatches(
        async () => native.next(),
        async () => native.close(),
        async () => native.cancel(),
        () => ({ report: native.getReport(), memory: native.getMemoryStats() }),
        () => { active = undefined },
        assertUsable,
      )
      const iterator = active
      try {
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
      if (snapshotReady || prepared !== undefined || preparing) {
        throw new IfcInvalidStateError(
          'session.prepareSnapshot() may only be called once',
        )
      }
      preparing = true
      preparationDone = new Promise(resolve => { finishPreparation = resolve })
      const {
        worker: _worker,
        workerUrl: _workerUrl,
        ...snapshotOptions
      } = options
      try {
        const result = await prepareSessionSnapshot(model, {
          ...snapshotOptions,
          semanticIndex: snapshotOptions.semanticIndex === 'tolerant'
            ? 'tolerant'
            : true,
        })
        prepared = result.prepared
        const semanticIndex = prepared.getSemanticIndex()
        if (semanticIndex === undefined) {
          throw new IfcInvalidStateError(
            'session preparation did not produce a semantic index',
          )
        }
        resolver = createElementDataResolver(model, semanticIndex, limit === Infinity ? undefined : limit)
        snapshotReady = true
        return result.snapshot
      } catch (error) {
        session.dispose()
        throw error
      } finally {
        preparing = false
        finishPreparation?.()
      }
    },
    async enterEditing(options = {}) {
      assertUsable()
      if (active) return Promise.reject(new IfcInvalidStateError('geometry iterator is active'))
      elements.clear()
      const result = cacheBarrier.then(async () => {
        await preparationDone
        assertUsable()
        if (!snapshotReady) throw new IfcInvalidStateError('prepareSnapshot() must complete before enterEditing()')
        const control = modelEditingControl(model)
        const index = control.enter(options, () => { resolver?.dispose(); resolver = undefined })
        resolver = index === undefined ? undefined : createElementDataResolver(model, index, limit === Infinity ? undefined : limit)
        prepared = undefined
        return control.status()
      })
      cacheBarrier = result.then(() => {}, () => {})
      return result
    },
    async prepareEditReferences() { await serialized(() => {
      model.edit.referenceOwners(0n, 'property')
      prepareEditLedger(model)
    }) },
    async setPropertyValues(edits, options) {
      const settings = copyMutationOptions(options)
      const batch = copyPropertyEdits(edits)
      return propertyMutation(() => model.edit.setPropertyValues(batch, undefined, settings))
    },
    async deleteEntities(target, options) {
      const settings = copyMutationOptions(options)
      const copy = copyDeleteTarget(target)
      return propertyMutation(() => model.edit.deleteEntities(copy, onDeleteIndexProgress === undefined ? settings : { ...settings, onIndexProgress: onDeleteIndexProgress }))
    },
    async prepareDeleteIndex(options) {
      const { budget, onProgress, signal } = copyPrepareDeleteIndexOptions(options)
      if (signal?.aborted) throw abortReason(signal)
      // Queued like any other session request; chunks yield to the event loop.
      return await serialized(() => driveDeleteIndex(
        () => model.edit.advanceDeleteIndex(budget),
        () => { try { model.edit.cancelDeleteIndex() } catch { /* Model closed. */ } },
        { ...(onProgress === undefined ? {} : { onProgress }), ...(signal === undefined ? {} : { signal }) },
        yieldToEvents,
      ))
    },
    async releaseDeleteIndex() { return serialized(() => model.edit.releaseDeleteIndex()) },
    async getDeleteIndexInfo() {
      return serialized(() => model.edit.getDeleteIndexInfo())
    },
    async removeAddedPropertySet(set, options) {
      const settings = copyMutationOptions(options)
      const id = editEntityId(set)
      return propertyMutation(() => model.edit.removeAddedPropertySet(id, settings))
    },
    async addPropertySet(request) {
      const copy = copyAddPropertySet(request)
      return propertyMutation(() => model.edit.addPropertySet(copy))
    },
    async inspectEdits(expressIDs) {
      assertUsable()
      if (!expressIDs.length || expressIDs.length > 500) throw new IfcInvalidArgumentError('Inspect between 1 and 500 elements.')
      const ids = expressIDs.map(editEntityId)
      return serialized(() => { const revision = modelEditingControl(model).status().revision; return ids.map(expressID => inspectEditing(model, { expressID }, revision)) })
    },
    async inspectEdit(expressID) {
      assertUsable(); const id = editEntityId(expressID)
      return serialized(() => {
        return inspectEditing(model, { expressID: id }, modelEditingControl(model).status().revision)
      })
    },
    async getEditContext(id) { return serialized(() => readEditContext(model, toSafeNumber(editEntityId(id)))) },
    async getPropertyScope(set, property, offset, includeIds) { return serialized(() => readPropertyScope(model, toSafeNumber(editEntityId(set)), toSafeNumber(editEntityId(property)), offset, includeIds)) },
    async saveBuffered(options = {}) { const settings = copyMutationOptions(options); return serialized(() => {
      const revision = modelEditingControl(model).status().revision
      // Same realm: the editor draws its own owner.
      return { ...model.edit.saveBuffered(settings), revision, contentRevision: BigInt(revision) }
    }) },
    async diff(baseline = 'saved') { return serialized(() => model.edit.diff(baseline)) },
    acquireReadView(options) { return acquireSessionReadView(localReadView, options) },
    ...sessionPointMethods(localReadView),
    getReadViewStats() { return sessionReadViewStats(localReadView) },
    detectClashes(options = {}) {
      return withClashCancellation(options, settings => runClash(() => sessionClash(model, settings)))
    },
    compare(request) {
      // M7 C1b: Compare calls share the session queue; the engine runs in
      // this session's WASM owner. A local run cannot be interrupted.
      return compareInSession({
        invoke: localCompare, sharedCancel: false, viewId: view => sessionReadViewID(view, localReadView),
        ownerMemory: async () => { const result = await localCompare({ op: 'stats' }); return result.op === 'stats' ? result.stats.memoryBytes : 0 },
      }, request)
    },
    openCompareStore(input, options) { return openSessionCompareStore(localCompare, input, options) },
    runIds(input, options) { return runIds(call => serialized(() => dispatchIds(model, call)), input, options) },
    validate(options) { return sessionValidate(localValidate, options) },
    validatePreflight(options) { return sessionPreflight(localValidate, options) },
    async getEditLedger(baseline = 'saved') { return serialized(() => buildEditLedger(model, baseline)) },
    async getEditLedgers() { return serialized(() => buildEditLedgers(model)) },
    async getLedgerElements(ids, options = {}) { return serialized(() => editLedgerElements(model, ids.map(elementDataID), options.filter, options.offset, options.limit)) },
    async markSaved(token, options) {
      const settings = copyMutationOptions(options)
      const copy = Number(token)
      await serialized(() => { modelEditingControl(model).status(); model.edit.markSaved(copy, settings) })
    },
    async releaseSave(token) { return serialized(() => { modelEditingControl(model).status(); return model.edit.releaseSave(token) }) },
    async beginSave(options = {}) {
      const settings = copyMutationOptions(options), chunkSize = options.chunkSize ?? DEFAULT_SAVE_CHUNK
      // Same realm: the editor draws its own owner from this realm's counter,
      // which also issues the worker sessions' owners, so none collide.
      return serialized(() => { modelEditingControl(model).status(); return model.edit.beginSave(chunkSize, settings) })
    },
    async nextSaveChunk(token) { const copy = Number(token); return serialized(() => model.edit.nextSaveChunk(copy)) },
    async acceptSaveChunk(token) { const copy = Number(token); return serialized(() => model.edit.acceptSaveChunk(copy)) },
    async cancelSave(token) { const copy = Number(token); return serialized(() => model.edit.cancelSave(copy)) },
    async saveState(token) { const copy = Number(token); return serialized(() => model.edit.saveState(copy)) },
    commit(edits, options) { return mutate('commit', edits, options) },
    undo(options) { return mutate('undo', [], options) },
    redo(options) { return mutate('redo', [], options) },
    clearHistory(options) { return mutate('clearHistory', [], options) },
    async canClearHistory() {
      assertUsable()
      const result = cacheBarrier.then(() => { assertUsable(); return modelEditingControl(model).canClearHistory() })
      cacheBarrier = result.then(() => {}, () => {})
      return result
    },
    async getChangeSummary() {
      assertUsable()
      const result = cacheBarrier.then(() => { assertUsable(); return modelEditingControl(model).summary() })
      cacheBarrier = result.then(() => {}, () => {})
      return result
    },
    async getElementIdentity(inputID, options = {}) {
      assertUsable()
      checkOptionKeys(options, elementIdentityKeys, 'getElementIdentity()')
      const expressID = elementDataID(inputID)
      if (!snapshotReady) throw new IfcInvalidStateError('prepareSnapshot() must complete before getElementIdentity()')
      const result = cacheBarrier.then(() => { assertUsable(); return readElementIdentity(model, expressID, options.includeDescription) })
      cacheBarrier = result.then(() => {}, () => {})
      return result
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
      if (cached !== undefined) {
        elementHits += 1
        return cached
      }
      elementMisses += 1
      const request = cacheBarrier.then(() => {
        assertUsable()
        resolver ??= createElementDataResolver(model, modelEditingControl(model).index(), limit === Infinity ? undefined : limit)
        return resolver.resolve(expressID, { includeContext })
      })
      cacheBarrier = request.then(() => {}, () => {})
      putCached(elements, cacheKey, request, limit)
      request.catch(() => {
        if (elements.get(cacheKey) === request) elements.delete(cacheKey)
      })
      return request
    },
    async clearCache() {
      assertUsable()
      if (!snapshotReady) {
        throw new IfcInvalidStateError('prepareSnapshot() must complete before clearCache()')
      }
      elements.clear()
      // Earlier synchronous resolutions are registered on this same barrier.
      // Later requests wait for the clear, including when caching is disabled.
      cacheBarrier = cacheBarrier.then(() => {
        assertUsable()
        resolver?.clearCache()
      })
      await cacheBarrier
    },
    async getMemoryStats() {
      assertUsable()
      return model.getMemoryStats()
    },
    async getSourceDigest() {
      assertUsable()
      return model.getSourceDigest()
    },
    getCacheMetrics() {
      assertUsable()
      return sessionMetrics(
        elements,
        elementHits,
        elementMisses,
        resolver?.getCacheMetrics() ?? EMPTY_RESOLVER_METRICS,
      )
    },
    isDisposed() {
      syncFault()
      return disposed
    },
    dispose() {
      if (disposed) return
      disposed = true
      const fault = modelFault(model)
      active?.invalidate(fault === undefined
        ? new IfcClosedModelError('the model session is disposed')
        : sessionFaultError(fault))
      elements.clear()
      resolver?.dispose()
      resolver = undefined
      // M7 C1b: compare stores hold whole sources; release them with the session.
      releaseCompareOwner(model)
      if (prepared === undefined) model.close()
      else prepared.dispose()
      prepared = undefined
    },
    [Symbol.dispose]() {
      session.dispose()
    },
  }
  clashSources.set(session, (options, alignment) => runClash(() => sessionClash(model, options, alignment)))
  registerSessionRefresh(session, async rebuild => {
    assertUsable()
    elements.clear()
    const result = cacheBarrier.then(() => {
      assertUsable()
      const control = modelEditingControl(model)
      const index = control.refresh(control.summary(), () => { resolver?.dispose(); resolver = undefined }, rebuild)
      resolver = index === undefined ? undefined : createElementDataResolver(model, index, limit === Infinity ? undefined : limit)
      return control.status()
    })
    cacheBarrier = result.then(() => {}, () => {})
    return result
  })
  return session
}

/** Author a source with a temporary model, then open it. */
export async function createLocalSession(runtime: SlopIfcEngine, bootstrap: IfcBootstrapOptions, options: OpenSessionOptions): Promise<{ session: IfcModelSession; source: Blob }> {
  const source = await bootstrapSessionSource(runtime, bootstrap)
  return { source, session: await openLocalSession(runtime, source, options) }
}
