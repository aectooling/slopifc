import type { WasmRawApi } from '../abi/raw-api.js'
import type { RawRefreshInfo, RawRefreshSceneInfo } from '../abi/raw-api.types.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { CurveQualityOptions } from './prepare-options.types.js'
import { withCleanup } from '../cleanup.js'
import { IfcError, IfcInvalidArgumentError, IfcInvalidStateError } from '../errors.js'
import { createOwnedBatchRenderData } from '../tables/render-data.js'
import { liveBatchReader, prepareEditedGeometry } from './edited-geometry.js'
import { positive, refreshSource, refreshSources, resolveBatchLimits, resolveRequestCap, validateRefreshOptions, resolveWindowBytes } from './geometry-options.js'
import { createEditedGeometryStream } from './geometry-stream.js'
import { captureRefreshPrecision } from './refresh-precision.js'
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

/** Keep the full preparation's instance columns and precision summaries. The render data itself
 * may be detached by enterEditing or transferred out of the worker. */
export function captureRefreshInstances(raw: WasmRawApi, data: IfcRenderData, revision: bigint, flags: number, quality: Required<CurveQualityOptions> | null, sealed: boolean, fixedOrigin = false) {
  const { entityIndices, matrices } = data.instances
  const { expressIDs } = data.entities
  const products = new BigUint64Array(entityIndices.length)
  for (let i = 0; i < products.length; i++) products[i] = expressIDs[entityIndices[i]!]!
  const layout = { id: refreshSource(data.modelOrigin, fixedOrigin).id, revision, flags, quality, products, matrices: matrices.slice(), precision: captureRefreshPrecision(raw, data, sealed) }
  return layout
}

export function preparationKey(flags: number, info: RawRefreshSceneInfo): string {
  const frame = info.hasFrame ? `${info.reference.join(',')}|${info.origin.join(',')}` : 'unrebased'
  return `v1|flags=${flags}|normals=legacy_cached|preflight=${info.preflightEnabled ? 1 : 0}|frame=${frame}`
}

export function sceneOf(flags: number, info: RawRefreshSceneInfo): IfcGeometryRefreshScene {
  const frame = info.hasFrame ? Object.freeze({ reference: Object.freeze(info.reference), origin: Object.freeze(info.origin), referenceProduct: info.referenceProduct }) : undefined
  if (frame?.referenceProduct === 0n) refreshSources.set(frame.origin, frame)
  return Object.freeze({
    id: info.scene,
    owner: info.owner,
    revision: info.revision,
    storage: info.storage,
    flags,
    preparationKey: preparationKey(flags, info),
    frame,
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
export function openGeometryRefreshScene(raw: WasmRawApi, handle: number, flags: number, options: IfcGeometryRefreshSceneOptions, expected: bigint | undefined, layout?: ReturnType<typeof captureRefreshInstances>): IfcGeometryRefreshScene {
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
    const source = options.modelOrigin && refreshSources.get(options.modelOrigin)
    const info = raw.refreshSceneOpen(handle, pin.id, pin.owner, {
      flags,
      origin,
      originKind: !source ? 3 : !source.reference ? 1 : source.id ? 2 : 4,
      reference: source?.reference,
      // copySceneOptions validated the origin. Only its current owning
      // table can identify rows, even if the frame is known independently.
      instances: layout && source?.id && source.id === layout.id && layout.revision === pin.revision && layout.flags === flags ? layout : undefined,
      cache: cache as 0 | 1 | 2 | 3,
      products: BigInt(products),
      limitBytes: resolveRequestCap(options.maxRequestBytes),
      bail: options.cacheBailedOut === undefined ? 0 : options.cacheBailedOut ? 1 : 2,
    })
    return sceneOf(flags, info)
  }, () => raw.livePinRelease(handle, pin.id, pin.owner))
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
export function refreshEditedGeometry(raw: WasmRawApi, memory: WebAssembly.Memory, handle: number, scene: IfcGeometryRefreshScene, options: IfcGeometryRefreshOptions, stats: () => IfcEditedGeometryStats, streams?: StreamHooks, beforeFullPrepare?: () => void): IfcGeometryRefresh {
  const info = raw.refresh(handle, scene.id, scene.owner, validateRefreshOptions(options))
  try {
    const revisions = { owner: scene.owner, fromRenderedRevision: info.fromRevision, contentRevision: info.toRevision }
    const token = { ...revisions, token: info.patch, counts: countsOf(info) }
    const reason = reasons[info.reason]
    if (info.reason !== 0) {
      if (info.batch !== 0) raw.liveCloseBatch(info.batch)
      const routed = reason ?? 'unsupported'
      if (options.fullRefresh === 'stream') {
        raw.refreshDiscard(handle, info.patch, scene.owner)
        return beginFullStream(raw, memory, handle, scene, options, info.fromRevision, info.toRevision, routed, streams)
      }
      if (options.fullRefresh !== 'capped') {
        return Object.freeze({ ...token, kind: 'full_refresh_required' as const, reason: routed, reasonID: info.reasonID })
      }
      raw.refreshDiscard(handle, info.patch, scene.owner)
      const cap = options.fullMaxRequestBytes === undefined ? DEFAULT_FULL_REFRESH_BYTES : resolveRequestCap(options.fullMaxRequestBytes)
      try {
        beforeFullPrepare?.()
        const geometry = prepareEditedGeometry(raw, memory, handle, scene.flags, undefined, cap, info.toRevision, scene.frame?.origin)
        return Object.freeze({ ...revisions, kind: 'full' as const, contentRevision: geometry.revision, reason: routed, geometry })
      } catch (error) {
        if (!(error instanceof IfcError) || error.code !== 'resource_limit') throw error
        return Object.freeze({ ...revisions, kind: 'stale' as const, reason: 'capacity' as const, cause: routed, message: error.message })
      }
    }
    const patch = { ...token, scene: scene.id, preparationKey: scene.preparationKey }
    if (info.moveCount !== 0) {
      const rows = new Uint32Array(memory.buffer, info.moveRows, info.moveCount).slice()
      const matrices = new Float32Array(memory.buffer, info.moveMatrices, 16 * info.moveCount).slice()
      return Object.freeze({ ...patch, kind: 'moves' as const, rows, matrices })
    }
    const renderData = info.batch === 0 ? undefined : withCleanup(() => createOwnedBatchRenderData(liveBatchReader(raw), memory, info.batch), () => raw.liveCloseBatch(info.batch))
    const ids = (kind: 0 | 1 | 2 | 4) => Object.freeze(raw.refreshIds(handle, info.patch, kind, scene.owner))
    return Object.freeze({
      ...patch, kind: 'patch' as const, renderData,
      products: ids(0), removed: ids(1), companions: ids(2), relabeled: ids(4),
      metadataOnly: info.metadataOnly,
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
