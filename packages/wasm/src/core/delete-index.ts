import { IfcInvalidArgumentError } from '../errors.js'

export interface IfcDeleteIndexBudget {
  /** Limits for the immutable base build, in bytes. Omitted limits are unrestricted. */
  maxRetainedBytes?: bigint
  maxRequestedPeakBytes?: bigint
  maxCommittedBytes?: bigint
}

export type IfcDeleteIndexPhase = 'idle' | 'measure' | 'count' | 'fill' | 'ready' | 'deferred' | 'released'

export interface IfcDeleteIndexInfo {
  /** `deferred`: an automatic build did not fit and waits for more full scans.
   * `released`: automatic builds stay off until the next explicit prepare. */
  readonly phase: IfcDeleteIndexPhase
  /** True when the build in progress, or the ready index, was started automatically. */
  readonly automatic: boolean
  /** Rows visited in this phase. Each scan phase starts again at zero. */
  readonly rowsProcessed: number
  readonly totalRows: number
  /** Delete checks answered by scanning every live row. */
  readonly fallbackScans: number
  readonly automaticDue: boolean
  readonly retainedBytes: number
  readonly requestedPeakBytes: number
  readonly committedBytes: number
  readonly deltaBytes: number
}

export type IfcPrepareDeleteIndexOptions = IfcDeleteIndexBudget & {
  /** Called after each chunk. Sessions wait for a returned promise before the
   * next chunk. A throw or a rejection cancels a build that is not yet ready and
   * rejects the prepare with that error. The synchronous `model.edit` build
   * cannot wait: a returned promise cancels it with `IfcInvalidArgumentError`. */
  onProgress?: (info: IfcDeleteIndexInfo) => void
  /** Aborting cancels the build between chunks. */
  signal?: AbortSignal
}

/** Rows per build step: short enough to keep a worker responsive to cancellation. */
export const DELETE_INDEX_CHUNK_ROWS = 32768

/** Read every caller-owned option exactly once. */
export function copyPrepareDeleteIndexOptions(options: IfcPrepareDeleteIndexOptions | undefined): { budget: IfcDeleteIndexBudget; onProgress?: IfcPrepareDeleteIndexOptions['onProgress']; signal?: AbortSignal } {
  if (options === undefined) return { budget: {} }
  if (typeof options !== 'object' || options === null) throw new IfcInvalidArgumentError('delete index options must be an object')
  const { maxRetainedBytes, maxRequestedPeakBytes, maxCommittedBytes, onProgress, signal } = options
  if (onProgress !== undefined && typeof onProgress !== 'function') throw new IfcInvalidArgumentError('onProgress must be a function')
  if (signal !== undefined && (typeof signal !== 'object' || signal === null || typeof signal.aborted !== 'boolean')) throw new IfcInvalidArgumentError('signal must be an AbortSignal')
  const budget: IfcDeleteIndexBudget = {}
  for (const [key, value] of [['maxRetainedBytes', maxRetainedBytes], ['maxRequestedPeakBytes', maxRequestedPeakBytes], ['maxCommittedBytes', maxCommittedBytes]] as const) {
    if (value === undefined) continue
    if (typeof value !== 'bigint' || value < 0n || value > 0xffffffffffffffffn) throw new IfcInvalidArgumentError('delete index budget must be a u64 bigint')
    budget[key] = value
  }
  return { budget, ...(onProgress === undefined ? {} : { onProgress }), ...(signal === undefined ? {} : { signal }) }
}

export function isPromiseLike(value: unknown): value is PromiseLike<unknown> {
  return (typeof value === 'object' || typeof value === 'function') && value !== null && typeof (value as { then?: unknown }).then === 'function'
}

/** Notify a background observer. Its throw or rejection cannot affect the build. */
export function notifyObserver(observer: ((info: IfcDeleteIndexInfo) => unknown) | undefined, info: IfcDeleteIndexInfo): void {
  try {
    const result = observer?.(info)
    if (isPromiseLike(result)) result.then(undefined, () => { /* Background observers cannot interrupt preparation. */ })
  } catch { /* Background observers cannot interrupt preparation. */ }
}

export function abortReason(signal: AbortSignal): unknown {
  return signal.reason ?? Object.assign(new Error('delete index preparation was aborted'), { name: 'AbortError' })
}

/**
 * Drive an explicit build chunk by chunk. Local sessions, worker sessions and
 * the synchronous editor share these cancellation rules: a throwing or
 * rejecting progress callback, or an abort, cancels a build that is not yet
 * ready. The next chunk waits for the callback to settle.
 */
export async function driveDeleteIndex(
  step: () => IfcDeleteIndexInfo,
  cancel: () => void,
  options: { onProgress?: (info: IfcDeleteIndexInfo) => void | PromiseLike<void>; signal?: AbortSignal; cancelled?: () => unknown },
  pause: () => Promise<void>,
): Promise<IfcDeleteIndexInfo> {
  // Cancel only a build this call has stepped; a queued request that is
  // cancelled first leaves any other build alone.
  let started = false
  for (;;) {
    const stop = stopReason(options)
    if (stop !== undefined) {
      if (started) cancel()
      throw stop.reason
    }
    const info = step()
    started = true
    // The ready notification reports a finished index, so it is awaited
    // without racing the abort, as the worker does.
    try { await settleUnlessAborted(options.onProgress?.(info), info.phase === 'ready' ? undefined : options.signal) }
    catch (error) {
      if (info.phase !== 'ready') cancel()
      throw error
    }
    if (info.phase === 'ready') return info
    await pause()
  }
}

/**
 * Wait for a progress callback's promise, or reject with the abort reason as
 * soon as the signal fires, so a pending callback cannot hold the session
 * queue. The callback's `then` is called once, through `Promise.resolve`,
 * which also turns a throwing `then` into a rejection. A later rejection of
 * the abandoned promise settles an already-rejected race and is not reported.
 */
export function settleUnlessAborted(result: void | PromiseLike<void>, signal: AbortSignal | undefined): void | Promise<void> {
  if (!isPromiseLike(result)) return
  const settled = Promise.resolve(result)
  if (signal === undefined) return settled
  return new Promise<void>((resolve, reject) => {
    const onAbort = () => reject(abortReason(signal))
    settled.then(
      () => { signal.removeEventListener('abort', onAbort); resolve() },
      (error: unknown) => { signal.removeEventListener('abort', onAbort); reject(error) },
    )
    if (signal.aborted) onAbort()
    else signal.addEventListener('abort', onAbort, { once: true })
  })
}

function stopReason(options: { signal?: AbortSignal; cancelled?: () => unknown }): { reason: unknown } | undefined {
  if (options.signal?.aborted) return { reason: abortReason(options.signal) }
  const cancelled = options.cancelled?.()
  return cancelled === undefined ? undefined : { reason: cancelled }
}

/** Yield one macrotask without timer clamping. */
export function yieldToEvents(): Promise<void> {
  if (typeof MessageChannel === 'function') {
    return new Promise(resolve => {
      const channel = new MessageChannel()
      channel.port1.onmessage = () => { channel.port1.close(); resolve() }
      channel.port2.postMessage(undefined)
    })
  }
  return new Promise(resolve => setTimeout(resolve, 0))
}
