import type { IfcGeometryMoves, IfcGeometryPatch, IfcOwnedSnapshot, IfcRenderData } from '@aectooling/slopifc-wasm'
import { Matrix4 } from 'three'
import type { LoadedIfc } from '../types'
import { createViewerRenderResources, rootTransformFromRenderData } from './batched-mesh-groups'
import { createElementPropertyResolver, PROPERTY_CACHE_ENTRIES } from './element-properties'
import { clearIssueIdentityCache } from './geometry-issues'
import { createGeometryRefresher, displayedSnapshot, type AppliedGeometryPatch, type GeometryRefresher } from './geometry-refresh'
import { boundsFromRenderData, buildInstances, VIEWER_SNAPSHOT_OPTIONS } from './load-ifc'
import { extractModelStructure } from './model-structure'
import { moveRenderData, patchRenderData, streamRenderData } from './patch-render-data'
import { buildRoomsFromSnapshots } from './room-data'
import { SectionOutlineController } from './section-outline-controller'
import { resolveInstanceLevels } from './viewer-spatial'

const { scopes, coordinateToOrigin, subtractOpenings, includeBounds, includeNormals } = VIEWER_SNAPSHOT_OPTIONS.render
const renderOptions = { scopes, coordinateToOrigin, subtractOpenings, includeBounds, includeNormals }

const idsInScene = (scene: Pick<LoadedIfc, 'instances' | 'levels' | 'grids' | 'rooms'>) => new Set([...scene.instances.map(row => row.expressID),
  ...scene.levels.map(row => row.expressID), ...scene.grids.map(row => row.expressID), ...(scene.rooms ?? []).map(row => row.expressID)])

export function createViewerSceneRefresh(model: LoadedIfc, isLive: () => boolean, notify: (removed?: ReadonlySet<number>) => void) {
  const { session } = model
  const base = model.sceneRenderData
  if (!base || (base.instances.count > 0 && (base.vertexChunks.length === 0 || base.indexChunks.length === 0))) return undefined
  model.sceneStatus ??= { kind: 'current', revision: BigInt(model.revision ?? 0) }
  let disposed = false
  const pendingDisposals = new Set<() => void>()
  function retire(release: () => void) {
    pendingDisposals.add(release)
    const flush = () => { if (pendingDisposals.delete(release)) release() }
    if (typeof requestAnimationFrame === 'function') requestAnimationFrame(() => requestAnimationFrame(flush))
    else queueMicrotask(flush)
  }
  let refreshJob = 0
  let currentResources: (() => void) | undefined
  let displayed = displayedSnapshot(base, BigInt(model.revision ?? 0))
  const valid = (revision: bigint) => !disposed && isLive() && BigInt(model.revision ?? 0) === revision
  const release = (task?: Promise<GeometryRefresher | undefined>) => task?.then(value => value?.dispose()).catch(() => {})

  const stage = async (data: IfcRenderData, revision: bigint, patch?: IfcGeometryPatch | IfcGeometryMoves): Promise<AppliedGeometryPatch | false> => {
    const previous = idsInScene(model)
    const structure = await session.readSceneStructure([...new Set(data.entities.typeIDs)], { expectedRevision: revision })
    if (!valid(revision)) return false
    const newIDs = [...new Set(data.instances.entityIndices)].map(index => data.entities.expressIDs[index]).filter(id => !previous.has(Number(id)))
    const identities = await Promise.all(newIDs.map(async id => [Number(id), await session.getElementIdentity(id)] as const))
    if (!valid(revision)) return false
    const liveIdentity = new Map(model.liveIdentity)
    for (const [id, row] of identities) if (row?.identity) liveIdentity.set(id, row.identity)
    for (const room of structure.rooms) liveIdentity.set(room.expressID, {
      ...liveIdentity.get(room.expressID), Name: room.name ?? '', LongName: room.longName ?? '',
    })
    for (const datum of [...structure.levels, ...structure.grids]) {
      if (liveIdentity.has(datum.expressID)) liveIdentity.set(datum.expressID, { ...liveIdentity.get(datum.expressID), Name: datum.name })
    }
    const offset = model.workspaceOffset ?? [0, 0, 0]
    const root = new Matrix4().makeTranslation(...offset).multiply(rootTransformFromRenderData(data))
    const snapshot: IfcOwnedSnapshot = { ...model.snapshot, ...structure, typeNames: new Map([...model.snapshot.typeNames, ...structure.typeNames]), renderData: data }
    const built = buildInstances(data, structure.typeNames, root, structure.productStructure)
    const { levels, grids } = extractModelStructure(structure.levels, structure.grids, offset)
    const instances = resolveInstanceLevels(built.instances, levels)
    const rooms = buildRoomsFromSnapshots(structure.rooms, structure.productStructure, instances)
    const current = idsInScene({ instances, levels, grids, rooms })
    const removedIDs = patch?.kind === 'patch' ? patch.removed.map(Number) : []
    const missing = new Set([...previous, ...removedIDs].filter(id => Number.isSafeInteger(id) && !current.has(id)))
    // A product can lose its last mesh and still have a live IFC identity.
    // Only tombstones should lose selection or persisted visibility filters.
    const removed = new Set<number>()
    await Promise.all([...missing].map(async id => {
      if (model.unavailableIDs?.has(id) || !await session.getElementIdentity(id)) removed.add(id)
    }))
    if (!valid(revision)) return false
    const bounds = boundsFromRenderData(data, root)
    const resources = createViewerRenderResources(data, root)
    const sections = new SectionOutlineController(data, root)
    const properties = createElementPropertyResolver(snapshot, instances, levels, id => session.getElementData(id, { includeContext: true }), PROPERTY_CACHE_ENTRIES, liveIdentity)
    const discard = () => { properties.dispose(); sections.dispose(); resources.dispose() }
    return {
      discard,
      install() {
        // The worker already published this candidate's revision: always
        // show it (a later commit's refresh follows), so what is drawn is
        // what the refresh scene records. Only a disposed scene drops it.
        if (disposed || !isLive()) { discard(); return }
        const oldResources = model.renderResources, oldSections = model.sectionOutlines, oldCache = model.clearPropertyCache
        const oldDispose = currentResources
        currentResources = discard
        Object.assign(model, { instances, levels, grids, rooms, bounds, categories: built.categories, renderResources: resources,
          sectionOutlines: sections, sceneRenderData: data, liveStructure: structure, liveIdentity,
          properties, clearPropertyCache: properties.clearCache,
          stats: { ...model.stats, meshCount: instances.length, triangleCount: built.triangleCount } })
        for (const id of removed) model.issueAnchors?.delete(id)
        clearIssueIdentityCache(model)
        retire(oldDispose ?? (() => { oldCache?.(); oldSections.dispose(); oldResources.dispose() }))
        // The clash quick check re-checks these; a full stream has no product list.
        const changes = model.sceneChanges ??= { products: new Set(), full: false }
        if (patch?.kind === 'moves') {
          for (const row of patch.rows) changes.products.add(Number(data.entities.expressIDs[data.instances.entityIndices[row]]))
        } else if (patch) for (const id of [...patch.products, ...patch.removed]) changes.products.add(Number(id))
        else changes.full = true
        notify(removed)
      },
    }
  }

  // Install a staged candidate as the displayed scene once native publication succeeds.
  const candidateAt = async (data: IfcRenderData, revision: bigint, patch?: IfcGeometryPatch | IfcGeometryMoves): Promise<AppliedGeometryPatch | false> => {
    if (!valid(revision)) return false
    const candidate = await stage(data, revision, patch)
    if (!candidate) return false
    return { discard: candidate.discard, install() { candidate.install(); displayed = { ...displayed, renderData: data, revision } } }
  }
  // B1 patches first; any routed refresh streams the full scene (M6 PR 3).
  const controller: Promise<GeometryRefresher | undefined> = createGeometryRefresher(session, displayed, {
    apply: patch => {
      const data = displayed.renderData
      const candidate = patch.kind === 'moves' ? moveRenderData(data, patch) : patch.metadataOnly ? data : patchRenderData(data, patch)
      return candidateAt(candidate, patch.contentRevision, patch)
    },
    applyFull: (batches, revision) => candidateAt(streamRenderData(batches, displayed.renderData), revision),
  }, { scene: renderOptions, refresh: { buildIndex: false, fullRefresh: 'stream' } }).catch(() => undefined)
  // Begin before the first structural edit so the safe plan can use indexed holders.
  const indexAbort = new AbortController()
  const indexReady = session.prepareDeleteIndex({ signal: indexAbort.signal }).catch(() => undefined)
  model.disposeScene = () => {
    if (disposed) return
    disposed = true
    for (const release of pendingDisposals) release()
    pendingDisposals.clear()
    indexAbort.abort()
    void release(controller)
    currentResources?.()
  }

  return {
    indexReady,
    async refresh(revision: bigint) {
      if (!valid(revision)) return
      const job = ++refreshJob
      const previous = model.sceneStatus?.revision ?? displayed.revision
      model.sceneStatus = { kind: 'updating', revision: previous }
      notify()
      try {
        const refresher = await controller
        if (!refresher) throw new Error('3D refresh is unavailable for this model.')
        if (!valid(revision)) return
        // A patch, or a full stream for any routed reason; a later commit
        // cancels the stream and its own refresh follows.
        await refresher.request()
        if (!valid(revision)) return
        model.sceneStatus = refresher.getStatus()
      } catch (error) {
        if (!valid(revision)) return
        model.sceneStatus = { kind: 'stale', revision: previous, reason: 'error', message: error instanceof Error ? error.message : String(error) }
      } finally {
        if (!disposed && isLive() && job === refreshJob && model.sceneStatus?.kind === 'updating') {
          model.sceneStatus = { kind: 'stale', revision: previous, reason: 'error', message: 'The model changed during refresh.' }
          notify()
        }
      }
      notify()
    },
  }
}
