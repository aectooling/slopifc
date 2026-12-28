import type { WasmRawApi } from '../abi/raw-api.js'
import type { ResolvedRepresentation } from './prepare-options.js'
import type { RawLivePin, RawLiveStats } from '../abi/raw-api.types.js'
import { withCleanup } from '../cleanup.js'
import { IfcInvalidStateError } from '../errors.js'
import { createOwnedBatchRenderData } from '../tables/render-data.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { IfcEditedGeometry, IfcEditedGeometryIterator, IfcEditedGeometryStats, IfcGeometryAdmission } from './edited-geometry.types.js'

/** Live batches are read through their own registry exports. */
export function liveBatchReader(raw: WasmRawApi): Pick<WasmRawApi, 'batchDescriptor' | 'batchChunk'> {
  return { batchDescriptor: batch => raw.liveBatchDescriptor(batch), batchChunk: (batch, kind, index) => raw.liveBatchChunk(batch, kind, index) }
}

function statsOf(raw: RawLiveStats): IfcEditedGeometryStats {
  const { status: _status, ...stats } = raw
  return Object.freeze(stats)
}

function admissionOf(raw: RawLiveStats): IfcGeometryAdmission {
  return Object.freeze({ revision: raw.revision, normalMode: raw.normalMode, preflightEnabled: raw.preflightEnabled, mappedItems: raw.mappedItems, representationMaps: raw.representationMaps })
}

/** Pin the current revision, refusing a stale `expected` revision. */
export function pinCurrent(raw: WasmRawApi, handle: number, expected: bigint | undefined) {
  const pin = raw.livePin(handle)
  if (expected !== undefined && pin.revision !== expected) {
    raw.livePinRelease(handle, pin.id, pin.owner)
    throw new IfcInvalidStateError(`edited geometry: the model is at revision ${pin.revision}, not the expected ${expected}`)
  }
  return pin
}

export function prepareEditedGeometry(
  raw: WasmRawApi,
  memory: WebAssembly.Memory,
  handle: number,
  flags: number,
  ids: readonly bigint[] | undefined,
  cap: bigint,
  expected: bigint | undefined,
  origin?: ArrayLike<number>,
  source?: number | RawLivePin,
  selector?: ResolvedRepresentation,
  onClashTranslations?: (offsets: Float64Array) => void,
): IfcEditedGeometry {
  const pin = source === undefined ? pinCurrent(raw, handle, expected) : undefined
  const revision = source ?? pin!
  return withCleanup(() => {
    const batch = raw.livePrepare(handle, typeof revision === 'number' ? revision : revision.id, flags, ids, cap, typeof revision === 'number' ? undefined : revision.owner, origin, selector)
    const renderData = withCleanup(() => {
      onClashTranslations?.(raw.liveClashTranslations(handle, batch))
      return createOwnedBatchRenderData(liveBatchReader(raw), memory, batch)
    }, () => raw.liveCloseBatch(batch))
    const stats = raw.liveStats(handle)
    return Object.freeze({
      renderData,
      revision: stats.revision,
      scope: ids === undefined && !selector ? 'full' as const : 'selected' as const,
      admission: admissionOf(stats),
      stats: statsOf(stats),
    })
  }, () => { if (pin) raw.livePinRelease(handle, pin.id, pin.owner) })
}

export function editedGeometryAdmission(raw: WasmRawApi, handle: number): IfcGeometryAdmission {
  const pin = raw.livePin(handle)
  return withCleanup(() => admissionOf(raw.liveAdmission(handle, pin.id, pin.owner)), () => raw.livePinRelease(handle, pin.id, pin.owner))
}

/** Statistics of the last failed or successful live operation. */
export function lastEditedGeometryStats(raw: WasmRawApi, handle: number): IfcEditedGeometryStats {
  return statsOf(raw.liveStats(handle))
}

/**
 * The pin is held until close; each pulled batch is copied and released.
 * `cap` bounds every byte the iteration holds requested at once (0n: none).
 * `detach` ends the iterator without entering WASM, for a closed or trapped
 * instance: it keeps its last statistics and holds nothing.
 */
export function createEditedGeometryIterator(
  initialRaw: WasmRawApi,
  initialMemory: WebAssembly.Memory,
  handle: number,
  flags: number,
  ids: readonly bigint[] | undefined,
  options: Parameters<WasmRawApi['liveBeginBatches']>[4],
  cap: bigint,
  expected: bigint | undefined,
  onClose: () => void,
  selector?: ResolvedRepresentation,
): { iterator: IfcEditedGeometryIterator; detach: () => void } {
  const pin = pinCurrent(initialRaw, handle, expected)
  try { initialRaw.liveBeginBatches(handle, pin.id, flags, ids, options, cap, pin.owner, selector) }
  catch (error) {
    try { initialRaw.livePinRelease(handle, pin.id, pin.owner) } catch { /* Preserve the primary error. */ }
    throw error
  }
  let raw: WasmRawApi | undefined = initialRaw
  let memory: WebAssembly.Memory | undefined = initialMemory
  let notify: (() => void) | undefined = onClose
  let stats: IfcEditedGeometryStats | undefined
  let memoryStats: ReturnType<WasmRawApi['liveBatchMemory']> | undefined
  const detach = () => {
    raw = undefined
    memory = undefined
    const done = notify
    notify = undefined
    done?.()
  }
  // The iterator's own record: later prepares and commits never change it.
  try { stats = statsOf(initialRaw.liveBatchStats(handle)) } catch { /* read again on demand */ }
  const iterator: IfcEditedGeometryIterator = {
    revision: pin.revision,
    getStats() {
      if (raw) stats = statsOf(raw.liveBatchStats(handle))
      return stats
    },
    getMemoryStats() {
      if (raw) memoryStats = raw.liveBatchMemory(handle)
      return memoryStats
    },
    close() {
      if (!raw) return
      const active = raw
      let failure: unknown
      try { stats = statsOf(active.liveBatchStats(handle)) } catch (error) { failure = error }
      try { memoryStats = active.liveBatchMemory(handle) } catch (error) { failure ??= error }
      try { active.liveCloseBatches(handle) } catch (error) { failure ??= error }
      try { active.livePinRelease(handle, pin.id, pin.owner) }
      finally { detach() }
      if (failure !== undefined) throw failure
    },
    next(): IteratorResult<IfcRenderData> {
      if (!raw || !memory) return { done: true, value: undefined }
      try {
        const batch = raw.liveNextBatch(handle)
        if (batch === 0) {
          iterator.close()
          return { done: true, value: undefined }
        }
        const activeRaw = raw
        const activeMemory = memory
        const value = withCleanup(() => createOwnedBatchRenderData(liveBatchReader(activeRaw), activeMemory, batch), () => activeRaw.liveCloseBatch(batch))
        return { done: false, value }
      } catch (error) {
        try { iterator.close() } catch { /* the native close still ran */ }
        throw error
      }
    },
    return() { iterator.close(); return { done: true, value: undefined } },
    [Symbol.iterator]() { return iterator },
    [Symbol.dispose]() { iterator.close() },
  }
  return { iterator, detach }
}
