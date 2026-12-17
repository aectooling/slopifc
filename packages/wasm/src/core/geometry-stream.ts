import type { WasmRawApi } from '../abi/raw-api.js'
import type { RawLiveStreamInfo, RawStreamStep } from '../abi/raw-api.types.js'
import { withCleanup } from '../cleanup.js'
import { IfcInvalidArgumentError, isWasmInstanceFault } from '../errors.js'
import { createOwnedBatchRenderData } from '../tables/render-data.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import { copyEditedOptions, liveBatchReader, validateEditedOptions } from './edited-geometry.js'
import { resolveBatchLimits } from './geometry-batches.js'
import type {
  IfcAsyncEditedGeometryStream,
  IfcEditedGeometryStream,
  IfcEditedGeometryStreamStep,
  IfcEditedGeometryStreamSummary,
  IfcGeometryStreamFrame,
} from './geometry-stream.types.js'

export const DEFAULT_WINDOW_BYTES = 2 * 1024 * 1024

export function resolveWindowBytes(value: number | undefined): number {
  if (value === undefined) return DEFAULT_WINDOW_BYTES
  if (!Number.isSafeInteger(value) || value < 1 || value > 0xffffffff) throw new IfcInvalidArgumentError('windowBytes must be an integer in [1, 4294967295]')
  return value
}

function triple(value: unknown, name: string): [number, number, number] {
  const list = value as ArrayLike<unknown> | null | undefined
  if (list === null || typeof list !== 'object' || typeof list.length !== 'number' || list.length !== 3) throw new IfcInvalidArgumentError(`${name} must hold three numbers`)
  const out = [list[0], list[1], list[2]]
  // No coercion: only finite numbers (a symbol or string is refused, not converted).
  if (out.some(v => typeof v !== 'number' || !Number.isFinite(v))) throw new IfcInvalidArgumentError(`${name} must hold finite numbers`)
  return out as [number, number, number]
}

/** Copy a caller frame once, by index, before it crosses a worker boundary. */
export function copyStreamFrame(frame: { reference: ArrayLike<number>; origin: ArrayLike<number> } | undefined): IfcGeometryStreamFrame | undefined {
  if (frame === undefined) return undefined
  if (frame === null || typeof frame !== 'object') throw new IfcInvalidArgumentError('frame must be an object')
  const { reference, origin } = frame
  return Object.freeze({ reference: Object.freeze(triple(reference, 'frame.reference')), origin: Object.freeze(triple(origin, 'frame.origin')) })
}

/**
 * Read caller stream options once, by index, and run every check that needs
 * no model. The model and both sessions call it first, so a session refuses
 * what the model would (`invalid_argument`) before anything is posted.
 */
export function copyStreamOptions(options: import('./geometry-stream.types.js').IfcEditedGeometryStreamOptions | undefined): import('./geometry-stream.types.js').IfcEditedGeometryStreamOptions {
  const copy = copyEditedOptions(options as import('./edited-geometry.types.js').IfcEditedGeometryBatchOptions | undefined) as import('./geometry-stream.types.js').IfcEditedGeometryStreamOptions & { frame?: unknown }
  const scoped = copy as { expressIDs?: unknown; entityTypes?: unknown }
  if (scoped.expressIDs !== undefined || scoped.entityTypes !== undefined) throw new IfcInvalidArgumentError('streamEditedGeometry() streams the full scene; use iterEditedGeometry() for a selection')
  if (copy.frame !== undefined) {
    const frame = copyStreamFrame(copy.frame as IfcGeometryStreamFrame)
    if (frame !== undefined) copy.frame = frame
  }
  const { frame: _frame, windowBytes, ...rest } = copy
  resolveWindowBytes(windowBytes)
  const batch = rest as import('./edited-geometry.types.js').IfcEditedGeometryBatchOptions
  validateEditedOptions(batch)
  const diagnostics = batch.diagnostics ?? 'best_effort'
  if (!['best_effort', 'strict'].includes(diagnostics)) throw new IfcInvalidArgumentError('edited geometry streams support best_effort/strict counters only')
  resolveBatchLimits({ ...batch, diagnostics })
  return copy
}

export function summaryOf(info: RawLiveStreamInfo): IfcEditedGeometryStreamSummary {
  return Object.freeze({
    revision: info.revision,
    mode: info.mode,
    topology: info.topology,
    finished: info.finished,
    products: info.products,
    windows: info.windows,
    batches: info.batches,
    renderedProducts: info.renderedProducts,
    resourceExclusions: info.resourceExclusions,
    facesAreLeaves: info.facesAreLeaves,
    closureRows: info.closureRows,
    projectedRows: info.projectedRows,
    peakBytes: info.peakBytes,
    tableBytes: info.tableBytes,
    fullWindowBytes: info.fullWindowBytes,
    deltaBytes: info.deltaBytes,
    maxWindowBytes: info.maxWindowBytes,
    cache: Object.freeze({
      preflightEnabled: info.preflightEnabled, preEnabled: info.preEnabled, enabled: info.cacheEnabled, bailedOut: info.cacheBailedOut,
      hits: info.cacheHits, misses: info.cacheMisses, evictions: info.cacheEvictions,
    }),
    frame: info.hasFrame ? Object.freeze({ reference: Object.freeze([...info.reference]), origin: Object.freeze([...info.origin]) }) as IfcGeometryStreamFrame : undefined,
  })
}

/** The native side of a stream: a scene-less live stream or a full refresh patch. */
export interface StreamSource {
  next(raw: WasmRawApi): RawStreamStep
  info(raw: WasmRawApi): RawLiveStreamInfo
  /** Release native state the stream alone holds (a full patch keeps its patch). */
  close(raw: WasmRawApi): void
}

/**
 * A synchronous stream over `source`. `detach` ends it without entering
 * WASM, for a closed or trapped instance: it keeps its last summary.
 */
export function createEditedGeometryStream(
  initialRaw: WasmRawApi,
  initialMemory: WebAssembly.Memory,
  revision: bigint,
  source: StreamSource,
  onClose: () => void,
): { stream: IfcEditedGeometryStream; detach: () => void } {
  let raw: WasmRawApi | undefined = initialRaw
  let memory: WebAssembly.Memory | undefined = initialMemory
  let notify: (() => void) | undefined = onClose
  let summary: IfcEditedGeometryStreamSummary | undefined
  try { summary = summaryOf(source.info(initialRaw)) }
  catch (error) {
    // The open fails with this error, a trap included, and returns no
    // stream. Release what the caller began, unless the instance trapped.
    if (!isWasmInstanceFault(error)) { try { source.close(initialRaw) } catch { /* Preserve the primary error. */ } }
    throw error
  }
  const detach = () => {
    raw = undefined
    memory = undefined
    const done = notify
    notify = undefined
    done?.()
  }
  const stream: IfcEditedGeometryStream = {
    revision,
    getSummary() { return summary },
    getFrame() { return summary?.frame },
    close() {
      if (!raw) return
      const active = raw
      try { summary = summaryOf(source.info(active)) } catch { /* keep the last summary */ }
      try { source.close(active) }
      finally { detach() }
    },
    pull(): IfcEditedGeometryStreamStep {
      if (!raw || !memory) return { kind: 'done' }
      const activeRaw = raw
      const activeMemory = memory
      try {
        const step = source.next(activeRaw)
        summary = summaryOf(source.info(activeRaw))
        if (step.state === 'batch') {
          const renderData = withCleanup(() => createOwnedBatchRenderData(liveBatchReader(activeRaw), activeMemory, step.batch), () => activeRaw.liveCloseBatch(step.batch))
          return { kind: 'batch', renderData }
        }
        if (step.state === 'pending') return { kind: 'pending' }
        stream.close()
        return { kind: 'done' }
      } catch (error) {
        try { stream.close() } catch { /* the native close still ran */ }
        throw error
      }
    },
    next(): IteratorResult<IfcRenderData> {
      for (;;) {
        const step = stream.pull()
        if (step.kind === 'batch') return { done: false, value: step.renderData }
        if (step.kind === 'done') return { done: true, value: undefined }
      }
    },
    return() { stream.close(); return { done: true, value: undefined } },
    [Symbol.iterator]() { return stream },
    [Symbol.dispose]() { stream.close() },
  }
  return { stream, detach }
}

/**
 * A serialized async view over a pulled stream (session). `cancel` is sent
 * at once, not queued behind a pull in flight, so a worker sees it when that
 * pull's window ends; the pull then reports the end.
 */
export function createAsyncEditedGeometryStream(
  revision: bigint,
  pull: () => Promise<IfcEditedGeometryStreamStep | { kind: 'cancelled' }>,
  finish: () => Promise<void>,
  cancelNow: () => Promise<void>,
  observed: () => IfcEditedGeometryStreamSummary | undefined,
  release: () => void,
  assertUsable: () => void,
  /**
   * A full refresh's stream: `cancel()` still runs `cancelNow` after the
   * stream ended (drained or closed), because the patch stays publishable
   * until it is published, discarded or cancelled.
   */
  cancelAfterEnd = false,
): IfcAsyncEditedGeometryStream {
  let tail: Promise<unknown> = Promise.resolve()
  let closed = false
  let cancelled: Promise<void> | undefined
  let cleanup: Promise<void> | undefined
  const queue = <T>(operation: () => Promise<T>): Promise<T> => {
    const result = tail.then(operation)
    tail = result.catch(() => {})
    return result
  }
  const finishOnce = () => cleanup ??= (async () => {
    closed = true
    try { await finish() }
    finally { release() }
  })()
  /** One pull; callers run it inside `queue`. */
  const pullStep = async (): Promise<IfcEditedGeometryStreamStep> => {
    if (closed || cancelled) return { kind: 'done' as const }
    try {
      assertUsable()
      const step = await pull()
      // A cancel sent while this pull was in flight wins: its result is
      // dropped (its arrays are owned, so nothing is leaked).
      if (step.kind === 'cancelled' || cancelled) { await finishOnce(); return { kind: 'done' as const } }
      if (step.kind === 'done') await finishOnce()
      return step
    } catch (error) {
      try { await finishOnce() } catch { /* Preserve the pull error. */ }
      throw error
    }
  }
  const pullOnce = (): Promise<IfcEditedGeometryStreamStep> => queue(pullStep)
  const stream: IfcAsyncEditedGeometryStream = {
    revision,
    [Symbol.asyncIterator]() { return stream },
    getSummary() { return observed() },
    getFrame() { return observed()?.frame },
    pull: pullOnce,
    // The whole skip over pending windows is one queued step, so concurrent
    // `next()` calls get batches in stream order.
    next: () => queue(async (): Promise<IteratorResult<IfcRenderData>> => {
      for (;;) {
        const step = await pullStep()
        if (step.kind === 'batch') return { done: false, value: step.renderData }
        if (step.kind === 'done') return { done: true, value: undefined }
      }
    }),
    cancel() {
      if (closed) {
        if (!cancelAfterEnd) return Promise.resolve()
        cancelled ??= cancelNow().catch(() => {})
        return cancelled
      }
      cancelled ??= cancelNow().catch(() => {}).then(() => queue(finishOnce))
      return cancelled
    },
    close() { return queue(finishOnce) },
    async return() { await stream.close(); return { done: true, value: undefined } },
    async [Symbol.asyncDispose]() { await stream.close() },
  }
  return stream
}
