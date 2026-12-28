/** The caller's half of edited geometry: option checks and async iterators, for either kind of session. */
import { copyArray, copyText } from '../abi/edit-values.js'
import { IfcInvalidArgumentError, IfcInvalidStateError } from '../errors.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { IfcGeometryAdmission, IfcGeometryPrepareOptions, IfcEditedGeometryStats, IfcEditedGeometryOptions } from './edited-geometry.types.js'
import type { IfcGeometryBatchOptions } from './geometry-batches.types.js'
import type { RawBatchOptions } from '../abi/raw-api.types.js'
import type { IfcGeometryRefresh, IfcGeometryRefreshOptions, IfcGeometryRefreshScene, IfcGeometryRefreshSceneOptions } from './geometry-refresh.types.js'
import type { IfcEditedGeometryStreamSummary, IfcEditedGeometryStreamStep, IfcAsyncEditedGeometryStream, IfcGeometryStreamFrame } from './geometry-stream.types.js'
import { resolvePrepareOptions } from './prepare-options.js'
import { checkCurveQualityKeys } from './option-keys.js'

export function resolveBatchLimits(options: IfcGeometryBatchOptions): RawBatchOptions {
  const defaults = { targetBytes: 8 << 20, outputLimitBytes: 64 << 20, scratchLimitBytes: 96 << 20, contextLimitBytes: 160 << 20, cacheLimitBytes: 64 << 20 }
  const result = { ...defaults, mode: options.diagnostics === 'strict' ? 1 as const : 0 as const }
  for (const key of Object.keys(defaults) as (keyof typeof defaults)[]) {
    const value = options[key] === undefined ? defaults[key] : options[key]
    if (!Number.isInteger(value) || value < 0 || value > 0xffffffff) throw new IfcInvalidArgumentError(`${key} must be uint32`)
    result[key] = value
  }
  if (!result.targetBytes || result.targetBytes > result.outputLimitBytes || !result.scratchLimitBytes || !result.contextLimitBytes || result.cacheLimitBytes > result.contextLimitBytes) {
    throw new IfcInvalidArgumentError('invalid geometry batch memory limits')
  }
  return result
}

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
/** Whether a scene with admission `displayed` can take products prepared under `next`. */
export function geometryAdmissionCompatible(displayed: IfcGeometryAdmission, next: IfcGeometryAdmission): boolean {
  return displayed.normalMode === next.normalMode && displayed.normalMode !== 'unknown' && displayed.preflightEnabled === next.preflightEnabled
}
function copyCurveQuality(value: unknown): import('./prepare-options.types.js').CurveQualityOptions | null {
  if (value === null) return null
  if (typeof value !== 'object' || Array.isArray(value)) throw new IfcInvalidArgumentError('curveQuality must be an options object or null')
  return { ...(value as import('./prepare-options.types.js').CurveQualityOptions) }
}
/** Read caller options once, by index, before they cross a worker boundary. */
export function copyEditedOptions<T extends IfcGeometryPrepareOptions>(options: T | undefined): T {
  if (options === undefined) return {} as T
  if (options === null || typeof options !== 'object' || Array.isArray(options)) throw new IfcInvalidArgumentError('edited geometry options must be an object')
  // The spread reads each property once; everything after reads the copy.
  const copy = { ...options }
  if (copy.curveQuality !== undefined) copy.curveQuality = copyCurveQuality(copy.curveQuality)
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
export function checkGeometryOptions(options: IfcEditedGeometryOptions | IfcGeometryBatchOptions) {
  if (options.expressIDs !== undefined && !Array.isArray(options.expressIDs)) throw new IfcInvalidArgumentError('expressIDs must be an array')
  if (options.scopes !== undefined && !Array.isArray(options.scopes)) throw new IfcInvalidArgumentError('scopes must be an array')
  for (const key of ['subtractOpenings', 'coordinateToOrigin', 'includeBounds', 'includeNormals', 'creaseNormals', 'includeSubtypes'] as const) {
    if (options[key] !== undefined && typeof options[key] !== 'boolean') throw new IfcInvalidArgumentError(`${key} must be boolean`)
  }
}

/**
 * Every check on copied edited-geometry options that needs no model: the
 * model runs it, and a session runs it before posting options to a worker,
 * so both refuse the same options with `invalid_argument`.
 */
export function validateEditedOptions(options: IfcEditedGeometryOptions) {
  if (options.curveQuality !== undefined) {
    if (options.curveQuality !== null && (typeof options.curveQuality !== 'object' || Array.isArray(options.curveQuality))) {
      throw new IfcInvalidArgumentError('curveQuality must be an options object or null')
    }
    checkCurveQualityKeys(options.curveQuality)
  }
  checkGeometryOptions(options)
  if (options.expectedRevision !== undefined && (typeof options.expectedRevision !== 'bigint' || options.expectedRevision < 0n)) throw new IfcInvalidArgumentError('expectedRevision must be a non-negative bigint')
  const { expectedRevision: _expected, maxRequestBytes: _cap, ...rest } = options
  const render: import('./prepare-options.types.js').RenderOptions = { ...rest, diagnostics: 'best_effort' }
  const resolved = resolvePrepareOptions({ render, metadata: false })
  return { resolved, selector: resolved.render!.selector, cap: resolveRequestCap(options.maxRequestBytes) }
}

export function resolveRequestCap(value: number | bigint | undefined): bigint {
  if (value === undefined) return 0n
  const cap = typeof value === 'bigint' ? value : Number.isSafeInteger(value) ? BigInt(value) : -1n
  if (cap <= 0n || cap > 0xffffffffffffffffn) throw new IfcInvalidArgumentError('maxRequestBytes must be a positive integer')
  return cap
}
export function positive(value: number | undefined, name: string, fallback: number, max: number): number {
  if (value === undefined) return fallback
  if (!Number.isSafeInteger(value) || value < 1 || value > max) throw new IfcInvalidArgumentError(`${name} must be an integer in [1, ${max}]`)
  return value
}
/**
 * Refreshes whose patch native `refresh_publish` consumed: published, or
 * refused after it reached the patch (which destroys it). A refusal before
 * that (an unknown scene, a wrong owner) keeps the patch, and the refresh
 * stays discardable. A session releases its own record of a full refresh
 * only once its refresh is in here.
 */
export const nativePublishConsumed = new WeakSet<object>()
/**
 * Every refresh-option check, with the values native takes. The model runs
 * it, and a session runs it (through `copyRefreshOptions`) before posting
 * options to a worker, so both refuse the same values with `invalid_argument`.
 */
export function validateRefreshOptions(options: IfcGeometryRefreshOptions) {
  if (options.fullRefresh !== undefined && options.fullRefresh !== 'off' && options.fullRefresh !== 'capped' && options.fullRefresh !== 'stream') throw new IfcInvalidArgumentError("fullRefresh must be 'off', 'capped' or 'stream'")
  if (options.buildIndex !== undefined && typeof options.buildIndex !== 'boolean') throw new IfcInvalidArgumentError('buildIndex must be boolean')
  const native = {
    buildIndex: options.buildIndex ?? true,
    maxVisits: BigInt(positive(options.maxVisits, 'maxVisits', 65_536, Number.MAX_SAFE_INTEGER)),
    maxProducts: positive(options.maxProducts, 'maxProducts', 256, 0xffffffff),
    scenePercent: positive(options.scenePercent, 'scenePercent', 5, 100),
    limitBytes: resolveRequestCap(options.maxRequestBytes),
  }
  resolveWindowBytes(options.windowBytes)
  if (options.fullMaxRequestBytes !== undefined) resolveRequestCap(options.fullMaxRequestBytes)
  return native
}

function copyRefreshRecord<T extends IfcGeometryRefreshOptions | IfcGeometryRefreshSceneOptions>(options: T | undefined, name: string): T {
  if (options === undefined) return {} as T
  if (options === null || typeof options !== 'object' || Array.isArray(options)) throw new IfcInvalidArgumentError(`${name} options must be an object`)
  return { ...options }
}

/** Read caller options once and validate them, before they cross a worker boundary. */
export function copyRefreshOptions(options: IfcGeometryRefreshOptions | undefined): IfcGeometryRefreshOptions {
  const copy = copyRefreshRecord(options, 'refresh')
  validateRefreshOptions(copy)
  return copy
}

// A full preparation owns an instance order. Stream and scene frames
// carry only the reference. Neither record retains the geometry.
export type RefreshSource = {
  id?: number
  revision?: bigint
  key?: string
  origin: readonly number[]
  reference?: readonly number[] | undefined
}
export const refreshSources = new WeakMap<object, RefreshSource>()
let nextLayoutID = 1

/** A batch has a frame but never identifies a one-shot row table. */
export function rememberBatch(origin: Float64Array, reference: readonly number[] = [0, 0, 0]) {
  refreshSources.set(origin, { origin: [...origin], reference })
}

export function refreshSource(origin: Float64Array, revision: bigint, key: string, fixed = false): RefreshSource {
  const source = refreshSources.get(origin) ?? { id: nextLayoutID++, revision, key, origin: [...origin], reference: fixed ? [0, 0, 0] : undefined }
  refreshSources.set(origin, source)
  return source
}

/** Read scene options once, copying `modelOrigin` by index. */
export function copySceneOptions(options: IfcGeometryRefreshSceneOptions | undefined, layouts = refreshSources): IfcGeometryRefreshSceneOptions {
  const copy = copyRefreshRecord(options, 'refresh scene')
  if (copy.modelOrigin !== undefined) {
    const origin = copy.modelOrigin
    copy.modelOrigin = triple(origin, 'modelOrigin')
    // Frames survive worker replacement. Never import another worker's row ID.
    const source = refreshSources.get(origin)
    const layout = layouts.get(origin) ?? (source?.id ? undefined : source)
    if (layout?.origin.every((value, i) => value === copy.modelOrigin![i])) layouts.set(copy.modelOrigin, layout)
  }
  if (copy.curveQuality !== undefined) copy.curveQuality = copyCurveQuality(copy.curveQuality)
  if (copy.scopes !== undefined) copy.scopes = Array.isArray(copy.scopes) ? [...copy.scopes] : copy.scopes
  return copy
}
/**
 * Refuse a patch for another scene before it reaches WASM, which refuses it
 * too (`SceneMismatch`): its geometry is in that scene's frame.
 */
export function assertPatchScene(scene: IfcGeometryRefreshScene, refresh: IfcGeometryRefresh | import('./geometry-refresh.types.js').IfcAsyncGeometryRefresh): asserts refresh is Extract<typeof refresh, { kind: 'patch' | 'moves' | 'full_stream' }> {
  if (refresh.kind !== 'patch' && refresh.kind !== 'moves' && refresh.kind !== 'full_stream') throw new IfcInvalidArgumentError('only a patch, moves or a full stream can be published; open a new scene after a full refresh')
  if (refresh.owner !== scene.owner) throw new IfcInvalidStateError('another model refreshed this patch; publish it on that model\'s scene')
  if (refresh.scene !== scene.id || refresh.preparationKey !== scene.preparationKey) {
    throw new IfcInvalidStateError(`another refresh scene refreshed this patch (scene ${refresh.scene}, not ${scene.id}); publish it on its own scene`)
  }
}
