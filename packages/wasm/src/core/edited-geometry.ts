import type { WasmRawApi } from '../abi/raw-api.js'
import type { RawLiveStats } from '../abi/raw-api.types.js'
import type { IfcGeometryPrepareOptions } from './edited-geometry.types.js'
import { withCleanup } from '../cleanup.js'
import { IfcInvalidArgumentError, IfcInvalidStateError } from '../errors.js'
import { copyArray, copyText } from '../abi/edit-values.js'
import type { IfcEditedGeometryOptions } from './edited-geometry.types.js'
import { createOwnedBatchRenderData } from '../tables/render-data.js'
import { resolvePrepareOptions } from './prepare-options.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { IfcEditedGeometry, IfcEditedGeometryIterator, IfcEditedGeometryStats, IfcGeometryAdmission } from './edited-geometry.types.js'

/** Live batches are read through their own registry exports. */
export function liveBatchReader(raw: WasmRawApi): Pick<WasmRawApi, 'batchDescriptor' | 'batchChunk'> {
  return { batchDescriptor: batch => raw.liveBatchDescriptor(batch), batchChunk: (batch, kind, index) => raw.liveBatchChunk(batch, kind, index) }
}

/** Whether a scene with admission `displayed` can take products prepared under `next`. */
export function geometryAdmissionCompatible(displayed: IfcGeometryAdmission, next: IfcGeometryAdmission): boolean {
  return displayed.normalMode === next.normalMode && displayed.normalMode !== 'unknown' && displayed.preflightEnabled === next.preflightEnabled
}

/** Read caller options once, by index, before they cross a worker boundary. */
export function copyEditedOptions<T extends IfcGeometryPrepareOptions>(options: T | undefined): T {
  if (options === undefined) return {} as T
  if (options === null || typeof options !== 'object' || Array.isArray(options)) throw new IfcInvalidArgumentError('edited geometry options must be an object')
  // The spread reads each property once; everything after reads the copy.
  const copy = { ...options }
  if (copy.modelOrigin !== undefined) {
    const origin = copy.modelOrigin
    if (origin === null || typeof origin !== 'object' || origin.length !== 3) throw new IfcInvalidArgumentError('modelOrigin must contain three finite coordinates')
    if (copy.coordinateToOrigin === false) throw new IfcInvalidArgumentError('modelOrigin requires coordinateToOrigin')
    const coordinates = [origin[0]!, origin[1]!, origin[2]!]
    if (!coordinates.every(Number.isFinite)) throw new IfcInvalidArgumentError('modelOrigin must contain three finite coordinates')
    copy.modelOrigin = coordinates
  }
  if (copy.expressIDs !== undefined) {
    if (!Array.isArray(copy.expressIDs)) throw new IfcInvalidArgumentError('expressIDs must be an array')
    copy.expressIDs = copyArray(copy.expressIDs)
  }
  if (copy.entityTypes !== undefined) {
    if (!Array.isArray(copy.entityTypes)) throw new IfcInvalidArgumentError('entityTypes must be an array')
    copy.entityTypes = copyArray(copy.entityTypes, name => copyText(name) as string)
  }
  if (copy.scopes !== undefined) {
    if (!Array.isArray(copy.scopes)) throw new IfcInvalidArgumentError('scopes must be an array')
    copy.scopes = copyArray(copy.scopes)
  }
  return copy
}

/** A serialized async view over a pulled edited-geometry stream. */
export function createAsyncEditedGeometry(
  revision: bigint,
  pull: () => Promise<IteratorResult<IfcRenderData>>,
  finish: () => Promise<void>,
  snapshot: () => { stats: IfcEditedGeometryStats | undefined; memory: import('./geometry-batches.types.js').IfcGeometryBatchMemory | undefined },
  release: () => void,
  assertUsable: () => void,
): import('../snapshot/session.types.js').IfcAsyncEditedGeometryIterator {
  let tail: Promise<unknown> = Promise.resolve()
  let closed = false
  let cleanup: Promise<void> | undefined
  let observed: ReturnType<typeof snapshot> = { stats: undefined, memory: undefined }
  const queue = <T>(operation: () => Promise<T>): Promise<T> => {
    const result = tail.then(operation)
    tail = result.catch(() => {})
    return result
  }
  const finishOnce = () => cleanup ??= (async () => {
    closed = true
    try { await finish() }
    finally {
      try { observed = snapshot() } catch { /* keep the last snapshot */ }
      release()
    }
  })()
  const iterator: import('../snapshot/session.types.js').IfcAsyncEditedGeometryIterator = {
    revision,
    [Symbol.asyncIterator]() { return iterator },
    getStats() { return observed.stats },
    getMemoryStats() { return observed.memory },
    next() {
      return queue(async () => {
        if (closed) return { done: true, value: undefined }
        try {
          assertUsable()
          const result = await pull()
          observed = snapshot()
          if (result.done) await finishOnce()
          return result
        } catch (error) {
          try { await finishOnce() } catch { /* Preserve the pull error. */ }
          throw error
        }
      })
    },
    close() { return queue(finishOnce) },
    async return() { await iterator.close(); return { done: true, value: undefined } },
    async [Symbol.asyncDispose]() { await iterator.close() },
  }
  return iterator
}

/**
 * Every check on copied edited-geometry options that needs no model: the
 * model runs it, and a session runs it before posting options to a worker,
 * so both refuse the same options with `invalid_argument`.
 */
export function validateEditedOptions(options: IfcEditedGeometryOptions) {
  if ('curveQuality' in options && (options as { curveQuality?: unknown }).curveQuality !== undefined) throw new IfcInvalidArgumentError('curveQuality is not supported for edited geometry')
  if (options.expressIDs !== undefined && !Array.isArray(options.expressIDs)) throw new IfcInvalidArgumentError('expressIDs must be an array')
  if (options.scopes !== undefined && !Array.isArray(options.scopes)) throw new IfcInvalidArgumentError('scopes must be an array')
  for (const key of ['subtractOpenings', 'coordinateToOrigin', 'includeBounds', 'includeNormals', 'includeSubtypes'] as const) {
    if (options[key] !== undefined && typeof options[key] !== 'boolean') throw new IfcInvalidArgumentError(`${key} must be boolean`)
  }
  if (options.expectedRevision !== undefined && (typeof options.expectedRevision !== 'bigint' || options.expectedRevision < 0n)) throw new IfcInvalidArgumentError('expectedRevision must be a non-negative bigint')
  const { expectedRevision: _expected, maxRequestBytes: _cap, ...rest } = options
  const render: import('./prepare-options.types.js').RenderOptions = { ...rest, diagnostics: 'best_effort' }
  const resolved = resolvePrepareOptions({ render, metadata: false })
  return { resolved, cap: resolveRequestCap(options.maxRequestBytes) }
}

export function resolveRequestCap(value: number | bigint | undefined): bigint {
  if (value === undefined) return 0n
  const cap = typeof value === 'bigint' ? value : Number.isSafeInteger(value) ? BigInt(value) : -1n
  if (cap <= 0n || cap > 0xffffffffffffffffn) throw new IfcInvalidArgumentError('maxRequestBytes must be a positive integer')
  return cap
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
  view?: number,
): IfcEditedGeometry {
  const pin = view === undefined ? pinCurrent(raw, handle, expected) : undefined
  return withCleanup(() => {
    const batch = raw.livePrepare(handle, pin?.id ?? view!, flags, ids, cap, pin?.owner, origin)
    const renderData = withCleanup(() => createOwnedBatchRenderData(liveBatchReader(raw), memory, batch), () => raw.liveCloseBatch(batch))
    const stats = raw.liveStats(handle)
    return Object.freeze({
      renderData,
      revision: stats.revision,
      scope: ids === undefined ? 'full' as const : 'selected' as const,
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
): { iterator: IfcEditedGeometryIterator; detach: () => void } {
  const pin = pinCurrent(initialRaw, handle, expected)
  try { initialRaw.liveBeginBatches(handle, pin.id, flags, ids, options, cap, pin.owner) }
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
