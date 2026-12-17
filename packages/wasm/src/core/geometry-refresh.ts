import type { WasmRawApi } from '../abi/raw-api.js'
import type { RawRefreshInfo, RawRefreshSceneInfo } from '../abi/raw-api.types.js'
import { withCleanup } from '../cleanup.js'
import { IfcError, IfcInvalidArgumentError, IfcInvalidStateError } from '../errors.js'
import { createOwnedBatchRenderData } from '../tables/render-data.js'
import { liveBatchReader, prepareEditedGeometry, resolveRequestCap } from './edited-geometry.js'
import { resolveBatchLimits } from './geometry-batches.js'
import { createEditedGeometryStream, resolveWindowBytes } from './geometry-stream.js'
import type { IfcEditedGeometryStats } from './edited-geometry.types.js'
import type {
  IfcGeometryRefresh,
  IfcGeometryRefreshCounts,
  IfcGeometryRefreshOptions,
  IfcGeometryRefreshReason,
  IfcGeometryRefreshScene,
  IfcGeometryRefreshSceneOptions,
} from './geometry-refresh.types.js'

/** `refresh.Reason` values (`edit/refresh.zig`); 7 is retired. */
const reasons: readonly (IfcGeometryRefreshReason | undefined)[] = [
  undefined, 'scene_wide', 'routing_budget', 'product_ceiling', 'admission', 'index_unavailable', 'unsupported', undefined, 'frame',
]

/** The full-refresh fallback's default cap: the M4 Full geometry scratch gate. */
export const DEFAULT_FULL_REFRESH_BYTES = 128n * 1024n * 1024n

const cacheStates = ['unknown', 'enabled', 'disabled'] as const

function positive(value: number | undefined, name: string, fallback: number, max: number): number {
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

/** Read caller options once and validate them, before they cross a worker boundary. */
export function copyRefreshOptions(options: IfcGeometryRefreshOptions | undefined): IfcGeometryRefreshOptions {
  if (options === undefined) return {}
  if (options === null || typeof options !== 'object' || Array.isArray(options)) throw new IfcInvalidArgumentError('refresh options must be an object')
  const copy = { ...options }
  validateRefreshOptions(copy)
  return copy
}

/** Read scene options once, copying `modelOrigin` by index. */
export function copySceneOptions(options: IfcGeometryRefreshSceneOptions | undefined): IfcGeometryRefreshSceneOptions {
  if (options === undefined) return {}
  if (options === null || typeof options !== 'object' || Array.isArray(options)) throw new IfcInvalidArgumentError('refresh scene options must be an object')
  const copy = { ...options }
  if (copy.modelOrigin !== undefined) {
    const origin = copy.modelOrigin
    if (origin === null || typeof origin !== 'object' || typeof origin.length !== 'number' || origin.length !== 3) throw new IfcInvalidArgumentError('modelOrigin must hold three numbers')
    copy.modelOrigin = [Number(origin[0]), Number(origin[1]), Number(origin[2])]
  }
  if (copy.scopes !== undefined) copy.scopes = Array.isArray(copy.scopes) ? [...copy.scopes] : copy.scopes
  return copy
}

export function preparationKey(flags: number, info: RawRefreshSceneInfo): string {
  const frame = info.hasFrame ? `${info.reference.join(',')}|${info.origin.join(',')}` : 'unrebased'
  return `v1|flags=${flags}|normals=legacy_cached|preflight=${info.preflightEnabled ? 1 : 0}|frame=${frame}`
}

export function sceneOf(flags: number, info: RawRefreshSceneInfo): IfcGeometryRefreshScene {
  return Object.freeze({
    id: info.scene,
    owner: info.owner,
    revision: info.revision,
    storage: info.storage,
    flags,
    preparationKey: preparationKey(flags, info),
    frame: info.hasFrame ? Object.freeze({ reference: Object.freeze([...info.reference]) as unknown as readonly [number, number, number], origin: Object.freeze([...info.origin]) as unknown as readonly [number, number, number], referenceProduct: info.referenceProduct }) : undefined,
    preflightEnabled: info.preflightEnabled,
    cacheState: cacheStates[info.cache] ?? 'unknown',
    cacheBailedOut: info.bail === 0 ? undefined : info.bail === 1,
    sceneProducts: Number(info.products),
  })
}

/**
 * Open a refresh scene for the full scene displayed at the current revision
 * (or `expected`). `flags` are the scene's prepare flags.
 */
export function openGeometryRefreshScene(raw: WasmRawApi, handle: number, flags: number, options: IfcGeometryRefreshSceneOptions, expected: bigint | undefined): IfcGeometryRefreshScene {
  const rebased = (flags & 0x40) !== 0
  if (rebased && options.modelOrigin === undefined) throw new IfcInvalidArgumentError('a rebased scene (coordinateToOrigin) requires its modelOrigin')
  const products = options.sceneProducts === undefined ? 0 : positive(options.sceneProducts, 'sceneProducts', 0, Number.MAX_SAFE_INTEGER)
  const cache = options.cacheState === undefined ? 0 : options.cacheState === 'snapshot' ? 3 : cacheStates.indexOf(options.cacheState)
  if (cache < 0) throw new IfcInvalidArgumentError("cacheState must be 'unknown', 'enabled', 'disabled' or 'snapshot'")
  if (options.cacheBailedOut !== undefined && typeof options.cacheBailedOut !== 'boolean') throw new IfcInvalidArgumentError('cacheBailedOut must be boolean')
  if (cache === 3 && options.cacheBailedOut !== undefined) throw new IfcInvalidArgumentError("cacheState 'snapshot' takes the bailout from the snapshot; omit cacheBailedOut")
  const pin = raw.livePin(handle)
  return withCleanup(() => {
    if (expected !== undefined && pin.revision !== expected) throw new IfcInvalidStateError(`refresh scene: the model is at revision ${pin.revision}, not the expected ${expected}`)
    const origin = rebased ? Array.from(options.modelOrigin!, Number) as [number, number, number] : undefined
    const info = raw.refreshSceneOpen(handle, pin.id, pin.owner, {
      flags,
      origin,
      cache: cache as 0 | 1 | 2 | 3,
      products: BigInt(products),
      limitBytes: resolveRequestCap(options.maxRequestBytes),
      bail: options.cacheBailedOut === undefined ? 0 : options.cacheBailedOut ? 1 : 2,
    })
    return sceneOf(flags, info)
  }, () => raw.livePinRelease(handle, pin.id, pin.owner))
}

/**
 * Refuse a patch for another scene before it reaches WASM, which refuses it
 * too (`SceneMismatch`): its geometry is in that scene's frame.
 */
export function assertPatchScene(scene: IfcGeometryRefreshScene, refresh: IfcGeometryRefresh | import('./geometry-refresh.types.js').IfcAsyncGeometryRefresh): asserts refresh is import('./geometry-refresh.types.js').IfcGeometryPatch | import('./geometry-refresh.types.js').IfcGeometryFullStream | import('./geometry-refresh.types.js').IfcAsyncGeometryFullStream {
  if (refresh.kind !== 'patch' && refresh.kind !== 'full_stream') throw new IfcInvalidArgumentError('only a patch or a full stream can be published; open a new scene after a full refresh')
  if (refresh.owner !== scene.owner) throw new IfcInvalidStateError('another model refreshed this patch; publish it on that model\'s scene')
  if (refresh.scene !== scene.id || refresh.preparationKey !== scene.preparationKey) {
    throw new IfcInvalidStateError(`another refresh scene refreshed this patch (scene ${refresh.scene}, not ${scene.id}); publish it on its own scene`)
  }
}

function countsOf(info: RawRefreshInfo): IfcGeometryRefreshCounts {
  return Object.freeze({
    changedRows: info.changedRows, geometryRows: info.geometryRows, metadataRows: info.metadataRows, overlayRows: info.overlayRows,
    visits: info.visits, affected: info.affected, maps: info.maps, deleted: info.deleted, indexBuilt: info.indexBuilt,
    indexBytes: info.indexBytes, peakBytes: info.peakBytes, retainedBytes: info.retainedBytes, pagesBefore: info.pagesBefore, pagesAfter: info.pagesAfter,
  })
}

/**
 * Refresh `scene` to the current revision. A patch or full-refresh result
 * holds a native patch until `publish`/`discard`. With `fullRefresh:
 * 'capped'` a routed refresh discards its patch and tries a capped full
 * preparation instead.
 */
export function refreshEditedGeometry(raw: WasmRawApi, memory: WebAssembly.Memory, handle: number, scene: IfcGeometryRefreshScene, options: IfcGeometryRefreshOptions, stats: () => IfcEditedGeometryStats, streams?: StreamHooks): IfcGeometryRefresh {
  const info = raw.refresh(handle, scene.id, scene.owner, validateRefreshOptions(options))
  try {
    const counts = countsOf(info)
    const reason = reasons[info.reason]
    if (info.reason !== 0) {
      if (info.batch !== 0) raw.liveCloseBatch(info.batch)
      const routed = reason ?? 'unsupported'
      if (options.fullRefresh === 'stream') {
        raw.refreshDiscard(handle, info.patch, scene.owner)
        return beginFullStream(raw, memory, handle, scene, options, info.fromRevision, info.toRevision, routed, streams)
      }
      if (options.fullRefresh !== 'capped') {
        return Object.freeze({ kind: 'full_refresh_required' as const, token: info.patch, owner: scene.owner, fromRenderedRevision: info.fromRevision, contentRevision: info.toRevision, reason: routed, reasonID: info.reasonID, counts })
      }
      raw.refreshDiscard(handle, info.patch, scene.owner)
      const cap = options.fullMaxRequestBytes === undefined ? DEFAULT_FULL_REFRESH_BYTES : resolveRequestCap(options.fullMaxRequestBytes)
      try {
        const geometry = prepareEditedGeometry(raw, memory, handle, scene.flags, undefined, cap, info.toRevision)
        return Object.freeze({ kind: 'full' as const, owner: scene.owner, fromRenderedRevision: info.fromRevision, contentRevision: geometry.revision, reason: routed, geometry })
      } catch (error) {
        if (!(error instanceof IfcError) || error.code !== 'resource_limit') throw error
        return Object.freeze({ kind: 'stale' as const, owner: scene.owner, fromRenderedRevision: info.fromRevision, contentRevision: info.toRevision, reason: 'capacity' as const, cause: routed, message: error.message })
      }
    }
    const renderData = info.batch === 0 ? undefined : withCleanup(() => createOwnedBatchRenderData(liveBatchReader(raw), memory, info.batch), () => raw.liveCloseBatch(info.batch))
    return Object.freeze({
      kind: 'patch' as const,
      token: info.patch,
      owner: scene.owner,
      scene: scene.id,
      fromRenderedRevision: info.fromRevision,
      contentRevision: info.toRevision,
      preparationKey: scene.preparationKey,
      renderData,
      products: Object.freeze(raw.refreshIds(handle, info.patch, 0, scene.owner)),
      removed: Object.freeze(raw.refreshIds(handle, info.patch, 1, scene.owner)),
      companions: Object.freeze(raw.refreshIds(handle, info.patch, 2, scene.owner)),
      relabeled: Object.freeze(raw.refreshIds(handle, info.patch, 4, scene.owner)),
      metadataOnly: info.metadataOnly,
      counts,
      stats: stats(),
    })
  } catch (error) {
    // A failed copy releases the native patch; the scene is unchanged.
    try { raw.refreshDiscard(handle, info.patch, scene.owner) } catch { /* keep the primary error */ }
    throw error
  }
}

/** The owner's register of open streams, so it can detach them on close or trap. */
export interface StreamHooks {
  opened(stream: import('./geometry-stream.types.js').IfcEditedGeometryStream, detach: () => void): void
  closed(stream: import('./geometry-stream.types.js').IfcEditedGeometryStream): void
}

/**
 * Begin a full patch of `scene` as a stream (`fullRefresh: 'stream'`). The
 * stream holds no pin of its own: the native patch does, until it is
 * published or discarded.
 */
function beginFullStream(
  raw: WasmRawApi,
  memory: WebAssembly.Memory,
  handle: number,
  scene: IfcGeometryRefreshScene,
  options: IfcGeometryRefreshOptions,
  fromRevision: bigint,
  toRevision: bigint,
  reason: IfcGeometryRefreshReason,
  streams: StreamHooks | undefined,
): IfcGeometryRefresh {
  const cap = options.fullMaxRequestBytes === undefined ? DEFAULT_FULL_REFRESH_BYTES : resolveRequestCap(options.fullMaxRequestBytes)
  const token = raw.refreshFullBegin(handle, scene.id, scene.owner, { ...resolveBatchLimits({ diagnostics: 'best_effort' }), windowBytes: resolveWindowBytes(options.windowBytes), limitBytes: cap })
  const owner = scene.owner
  try {
    const created = createEditedGeometryStream(raw, memory, toRevision, {
      next: active => active.refreshFullNext(handle, token, owner),
      info: active => active.refreshFullInfo(handle, token, owner),
      // The patch outlives its stream until publish or discard.
      close: () => {},
    }, () => streams?.closed(created.stream))
    const stream = created.stream
    streams?.opened(stream, created.detach)
    return Object.freeze({ kind: 'full_stream' as const, token, owner, scene: scene.id, fromRenderedRevision: fromRevision, contentRevision: toRevision, preparationKey: scene.preparationKey, reason, stream })
  } catch (error) {
    try { raw.refreshDiscard(handle, token, owner) } catch { /* keep the primary error */ }
    throw error
  }
}
