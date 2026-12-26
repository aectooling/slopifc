// M6 B1 product refresh for the viewer: a thin controller over the SDK's
// refreshGeometry/publishGeometryRefresh. It registers the displayed full
// scene at the revision it shows, coalesces refresh requests (one in
// flight, at most one queued), applies each patch to an owned candidate,
// then publishes. A routed refresh with `fullRefresh: 'stream'` drains the
// full scene's batches into one candidate, then publishes it the same way;
// a request made meanwhile cancels the stream. A refused patch or stream
// leaves the displayed scene intact.
import type {
  IfcEditedGeometry,
  IfcGeometryMoves,
  IfcGeometryPatch,
  IfcAsyncGeometryRefresh,
  IfcGeometryRefreshOptions,
  IfcGeometryRefreshReason,
  IfcGeometryRefreshScene,
  IfcGeometryRefreshSceneOptions,
  IfcModelSession,
  IfcRenderData,
} from '@aectooling/slopifc-wasm'

export type GeometryRefreshSession = Pick<IfcModelSession, 'openGeometryRefreshScene' | 'refreshGeometry' | 'publishGeometryRefresh' | 'discardGeometryRefresh' | 'closeGeometryRefreshScene'>

export type GeometryRefreshStatus =
  | { readonly kind: 'current'; readonly revision: bigint }
  | { readonly kind: 'updating'; readonly revision: bigint }
  /** The scene shows `revision`; `reason` says why it did not advance. */
  /** `capacity`: a full stream hit its byte cap or excluded a product for capacity, and never publishes. */
  | { readonly kind: 'stale'; readonly revision: bigint; readonly reason: IfcGeometryRefreshReason | 'capacity' | 'apply_failed' | 'error'; readonly message?: string }

export interface GeometryPatchSink {
  /** Apply to an owned candidate, then install it when native publication succeeds. */
  apply(patch: IfcGeometryPatch | IfcGeometryMoves): AppliedGeometryPatch | false | Promise<AppliedGeometryPatch | false>
  /** Stage a drained full stream's batches (the whole scene, in stream order) at `revision` as a candidate, the same way. */
  applyFull(batches: readonly IfcRenderData[], revision: bigint): AppliedGeometryPatch | false | Promise<AppliedGeometryPatch | false>
}
export interface AppliedGeometryPatch { install(): void; discard(): void }

/** The displayed full scene: its geometry, the revision it shows and its cache run. */
export interface GeometryRefreshDisplay {
  readonly renderData: IfcRenderData
  /** Registration refuses (`invalid_state`) once the session has moved past it. */
  readonly revision: bigint
  readonly cacheState?: 'unknown' | 'enabled' | 'disabled' | 'snapshot'
  /** Omitted means unknown: mapped edits then route a full refresh. */
  readonly cacheBailedOut?: boolean
}

/** A full edited preparation as the displayed scene. */
export function displayedEdited(geometry: IfcEditedGeometry): GeometryRefreshDisplay {
  return { renderData: geometry.renderData, revision: geometry.revision, cacheState: geometry.stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: geometry.stats.cacheBailedOut }
}

/**
 * The immutable snapshot as the displayed scene: registration takes the
 * cache run its preparation recorded, bailout included.
 */
export function displayedSnapshot(renderData: IfcRenderData, revision: bigint): GeometryRefreshDisplay {
  return { renderData, revision, cacheState: 'snapshot' }
}

/** Rendered products of a scene, for the refresh ceiling. */
export function renderedProducts(data: IfcRenderData): number {
  const ids = new Set<bigint>()
  for (let i = 0; i < data.instances.count; i++) ids.add(data.entities.expressIDs[data.instances.entityIndices[i]!]!)
  return ids.size
}

export interface GeometryRefresher {
  getStatus(): GeometryRefreshStatus
  subscribe(listener: (status: GeometryRefreshStatus) => void): () => void
  /** Ask for a refresh after a commit, undo or redo; coalesced. */
  request(): Promise<void>
  /** Wait for the in-flight and queued refreshes. */
  settled(): Promise<void>
  dispose(): Promise<void>
}

/**
 * Register `displayed` (the full scene at `displayed.revision`) and return
 * its refresher. Pass the render options the scene was prepared with,
 * including `coordinateToOrigin` when it is rebased.
 */
export async function createGeometryRefresher(
  session: GeometryRefreshSession,
  displayed: GeometryRefreshDisplay,
  sink: GeometryPatchSink,
  options: { scene?: Omit<IfcGeometryRefreshSceneOptions, 'modelOrigin' | 'sceneProducts' | 'expectedRevision' | 'cacheState' | 'cacheBailedOut'>; refresh?: IfcGeometryRefreshOptions } = {},
): Promise<GeometryRefresher> {
  let scene: IfcGeometryRefreshScene | undefined = await session.openGeometryRefreshScene({
    ...options.scene,
    modelOrigin: displayed.renderData.modelOrigin,
    // An empty scene has no product count to give: omitted means unknown.
    sceneProducts: renderedProducts(displayed.renderData) || undefined,
    expectedRevision: displayed.revision,
    ...(displayed.cacheState === undefined ? {} : { cacheState: displayed.cacheState }),
    ...(displayed.cacheBailedOut === undefined ? {} : { cacheBailedOut: displayed.cacheBailedOut }),
  })
  let status: GeometryRefreshStatus = { kind: 'current', revision: scene.revision }
  const listeners = new Set<(status: GeometryRefreshStatus) => void>()
  const set = (next: GeometryRefreshStatus) => {
    status = next
    for (const listener of listeners) listener(next)
  }
  let running: Promise<void> | undefined
  let queued = false
  /** The full stream being drained: a new request cancels it. */
  let streaming: { cancel(): Promise<void> } | undefined

  /** A refresh or stream that failed: a byte cap (`resource_limit`) is `capacity`, shown by its reason alone. */
  const failed = (current: IfcGeometryRefreshScene, error: unknown) => {
    if ((error as { code?: unknown } | undefined)?.code === 'resource_limit') set({ kind: 'stale', revision: current.revision, reason: 'capacity' })
    else set({ kind: 'stale', revision: current.revision, reason: 'error', message: error instanceof Error ? error.message : String(error) })
  }

  const discard = async (refresh: IfcAsyncGeometryRefresh) => {
    try { await session.discardGeometryRefresh(refresh) } catch { /* the native patch dies with the session */ }
  }

  const once = async () => {
    const current = scene
    if (!current) return
    set({ kind: 'updating', revision: current.revision })
    let refresh: IfcAsyncGeometryRefresh
    try { refresh = await session.refreshGeometry(current, options.refresh) }
    catch (error) {
      failed(current, error)
      return
    }
    if (refresh.kind === 'full_stream') {
      // Drain the whole scene, pull by pull; a request made meanwhile cancels
      // it, which discards the patch for good, and the queued run follows.
      const batches: IfcRenderData[] = []
      streaming = refresh.stream
      // A request made while the refresh began cancels it as well.
      if (queued) void refresh.stream.cancel()
      try { for await (const batch of refresh.stream) batches.push(batch) }
      catch (error) {
        await discard(refresh)
        failed(current, error)
        return
      } finally { streaming = undefined }
      if (queued || scene !== current) {
        await discard(refresh)
        return
      }
      if ((refresh.stream.getSummary()?.resourceExclusions ?? 0) > 0) {
        await discard(refresh)
        set({ kind: 'stale', revision: current.revision, reason: 'capacity' })
        return
      }
      return publish(current, refresh, () => sink.applyFull(batches, refresh.contentRevision))
    }
    if (refresh.kind !== 'patch' && refresh.kind !== 'moves') {
      await discard(refresh)
      set({ kind: 'stale', revision: current.revision, reason: refresh.reason, ...(refresh.kind === 'stale' ? { message: refresh.message } : {}) })
      return
    }
    if (scene !== current) {
      await discard(refresh)
      return
    }
    return publish(current, refresh, () => sink.apply(refresh))
  }

  /** Stage a candidate, publish natively (refused if the scene moved), install, or keep the old scene. */
  const publish = async (current: IfcGeometryRefreshScene, refresh: IfcAsyncGeometryRefresh, stage: () => AppliedGeometryPatch | false | Promise<AppliedGeometryPatch | false>) => {
    let applied: AppliedGeometryPatch | false
    try { applied = await stage() } catch (error) {
      await discard(refresh)
      set({ kind: 'stale', revision: current.revision, reason: 'apply_failed', message: error instanceof Error ? error.message : String(error) })
      return
    }
    if (!applied) {
      await discard(refresh)
      set({ kind: 'stale', revision: current.revision, reason: 'apply_failed' })
      return
    }
    let next: IfcGeometryRefreshScene
    try { next = await session.publishGeometryRefresh(current, refresh) }
    catch (error) {
      applied.discard()
      await discard(refresh)
      set({ kind: 'stale', revision: current.revision, reason: 'error', message: error instanceof Error ? error.message : String(error) })
      return
    }
    scene = next
    applied.install()
    set({ kind: 'current', revision: next.revision })
  }

  const drain = async () => {
    do {
      queued = false
      await once()
    } while (queued && scene)
    running = undefined
  }

  const refresher: GeometryRefresher = {
    getStatus: () => status,
    subscribe(listener) {
      listeners.add(listener)
      return () => { listeners.delete(listener) }
    },
    request() {
      if (running) {
        queued = true
        // A newer revision supersedes the stream being drained.
        void streaming?.cancel()
        return running
      }
      running = drain()
      return running
    },
    async settled() { while (running) await running },
    async dispose() {
      // Do not wait for a full stream to drain, or for a queued refresh.
      queued = false
      void streaming?.cancel()
      await refresher.settled()
      const current = scene
      scene = undefined
      if (current) await session.closeGeometryRefreshScene(current)
    },
  }
  return refresher
}
