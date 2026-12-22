import {
  Box3,
  Matrix4,
  Vector3,
} from 'three'
import {
  createSlopIfc,
  IfcError,
  IfcIntegerRangeError,
  toSafeNumber,
  type GeometryReport,
  type IfcModelSession,
  type IfcOwnedSnapshot,
  type IfcBootstrapOptions,
  type IfcRenderData,
  type PrepareSnapshotPhase,
  type PrepareSnapshotProgress,
} from '@aectooling/slopifc-wasm'
import { coverageSummary, GEOMETRY_DIAGNOSTIC_CAPACITY, geometryCoverage } from './geometry-coverage'
import { createViewerRenderResources, rootTransformFromRenderData, rootTransformWithOffset, type StreamedBatchDelta, type ViewerRenderResources } from './batched-mesh-groups'
import { clearIssueIdentityCache } from './geometry-issues'
import { clearModelLookup } from './model-lookup'
import { disposeStreamedDelta, StreamedRenderBuilder } from './stream-render-resources'
import { extractModelStructure } from './model-structure'
import { SectionOutlineController } from './section-outline-controller'
import { resolveInstanceLevels } from './viewer-spatial'
import { createElementPropertyResolver, PROPERTY_CACHE_ENTRIES } from './element-properties'
import { extractRooms } from './room-data'
import { LoadPerformance } from './load-performance'
import { createExportIdentity } from './export-identity'
import type {
  IfcLoadProgress,
  IfcLoadSource,
  LoadedIfc,
  ViewerInstance,
  ViewerWorldOffset,
} from '../types'

let runtimePromise: ReturnType<typeof createSlopIfc> | undefined

export function viewerRuntime() {
  if (runtimePromise !== undefined) return runtimePromise
  const wasmUrl = new URL(
    `${import.meta.env.BASE_URL}slopifc.wasm`,
    window.location.href,
  ).href
  runtimePromise = createSlopIfc({ wasmUrl })
  runtimePromise.catch(() => {
    runtimePromise = undefined
  })
  return runtimePromise
}

function abortError() {
  return new DOMException('The IFC load was cancelled.', 'AbortError')
}

export const VIEWER_SNAPSHOT_OPTIONS = {
  includeGridAxes: true,
  includeLevels: true,
  includeProductStructure: true,
  semanticIndex: 'tolerant',
  render: {
    // Keep voids for optional room-view overlays. Native preparation chooses
    // the primary building/analytical frame independently of these overlays.
    scopes: ['building', 'analytical', 'void'],
    // Keep every product that prepares and report the rest. Strict mode
    // rejects the whole model on the first partial product or fallback; the
    // viewer discloses coverage instead (see geometry-coverage.ts).
    diagnostics: 'best_effort',
    diagnosticCapacity: GEOMETRY_DIAGNOSTIC_CAPACITY,
    coordinateToOrigin: true,
    subtractOpenings: true,
    includeBounds: true,
    // The viewer uses flat shading, so face normals come from screen-space
    // derivatives. Omitting unused vertex normals halves the vertex payload.
    includeNormals: false,
  },
  metadata: {
    entityTypes: ['IFCPRODUCT', 'IFCPROJECT'],
    includeSubtypes: true,
    attributes: [
      'Name',
      'GlobalId',
      'Description',
      'ObjectType',
      'PredefinedType',
      'Tag',
      'LongName',
    ],
  },
} as const

/** Files at or above this size stream geometry batches directly into GPU meshes. */
export const STREAMING_FILE_THRESHOLD_BYTES = 200 * 1024 * 1024
// 4 MiB batches give fast first paint (~150-250 ms), tighter per-batch origins
// (fewer f32 precision losses), and smooth ~50 ms progressive streaming frames.
const STREAM_BATCH_TARGET_BYTES = 4 * 1024 * 1024
const STREAM_BATCH_OUTPUT_LIMIT_BYTES = 64 * 1024 * 1024

function yieldFrame(): Promise<void> {
  if (typeof requestAnimationFrame === 'function') {
    return new Promise((resolve) => {
      let settled = false
      const done = () => {
        if (settled) return
        settled = true
        resolve()
      }
      requestAnimationFrame(done)
      // Fallback ensures background tabs keep streaming instead of stalling.
      setTimeout(done, 32)
    })
  }
  return Promise.resolve()
}

function createPlaceholderSnapshot(sourceByteLength: number): IfcOwnedSnapshot {
  let disposed = false
  return {
    schema: '',
    entityCount: 0,
    sourceByteLength,
    typeNames: new Map(),
    semanticWarnings: undefined,
    report: undefined,
    get levels() { return disposed ? undefined : [] },
    get grids() { return disposed ? undefined : [] },
    get productStructure() { return disposed ? undefined : [] },
    get elementData() { return undefined },
    get renderData() { return undefined },
    get metadata() { return undefined },
    retainedByteLength: () => 0,
    isDisposed: () => disposed,
    dispose: () => { disposed = true },
    [Symbol.dispose]: () => { disposed = true },
  }
}

function isResourceLimitError(reason: unknown): boolean {
  if (!(reason instanceof Error)) return false
  const report = reason instanceof IfcError ? reason.report : undefined
  if (report?.failure === 'resource_limit') return true
  return reason instanceof IfcIntegerRangeError && /resource limit/i.test(reason.message)
}

function attachStreamedReport(
  base: IfcOwnedSnapshot,
  report: GeometryReport | undefined,
): IfcOwnedSnapshot {
  if (report === undefined) return base
  return {
    schema: base.schema,
    entityCount: base.entityCount,
    sourceByteLength: base.sourceByteLength,
    typeNames: base.typeNames,
    semanticWarnings: base.semanticWarnings,
    report,
    get levels() { return base.levels },
    get grids() { return base.grids },
    get productStructure() { return base.productStructure },
    get elementData() { return base.elementData },
    get renderData() { return base.renderData },
    get metadata() { return base.metadata },
    retainedByteLength: () => base.retainedByteLength(),
    isDisposed: () => base.isDisposed(),
    dispose: () => base.dispose(),
    [Symbol.dispose]: () => base.dispose(),
  }
}

function mergeGeometryReports(
  primary: GeometryReport | undefined,
  secondary: GeometryReport | undefined,
): GeometryReport | undefined {
  if (primary === undefined) return secondary
  if (secondary === undefined || secondary.counts.attempted_products === 0) return primary
  const mergeRecord = <K extends string>(
    a: Readonly<Record<K, number>>,
    b: Readonly<Record<K, number>>,
  ): Record<K, number> => {
    const out = { ...a } as Record<K, number>
    for (const [key, value] of Object.entries(b) as [K, number][]) {
      out[key] = (out[key] ?? 0) + value
    }
    return out
  }
  const mergedRecords = primary.records.length >= GEOMETRY_DIAGNOSTIC_CAPACITY
    ? primary.records
    : [...primary.records, ...secondary.records.slice(0, GEOMETRY_DIAGNOSTIC_CAPACITY - primary.records.length)]
  const observed = primary.observed_count + secondary.observed_count
  return {
    ...primary,
    failure: primary.failure ?? secondary.failure,
    failure_product_id: primary.failure ? primary.failure_product_id : secondary.failure_product_id,
    failure_item_id: primary.failure ? primary.failure_item_id : secondary.failure_item_id,
    observed_count: observed,
    stored_count: mergedRecords.length,
    truncated: primary.truncated || secondary.truncated || mergedRecords.length < observed,
    counts: {
      attempted_products: primary.counts.attempted_products + secondary.counts.attempted_products,
      exported_products: primary.counts.exported_products + secondary.counts.exported_products,
      skipped_products: primary.counts.skipped_products + secondary.counts.skipped_products,
      products: mergeRecord(primary.counts.products, secondary.counts.products),
      reasons: mergeRecord(primary.counts.reasons, secondary.counts.reasons),
      origins: mergeRecord(primary.counts.origins, secondary.counts.origins),
      fallback_products: primary.counts.fallback_products + secondary.counts.fallback_products,
      occurrences: {
        attempted_items: primary.counts.occurrences.attempted_items + secondary.counts.occurrences.attempted_items,
        emitted_items: primary.counts.occurrences.emitted_items + secondary.counts.occurrences.emitted_items,
        empty_items: primary.counts.occurrences.empty_items + secondary.counts.occurrences.empty_items,
        unsupported_items: primary.counts.occurrences.unsupported_items + secondary.counts.occurrences.unsupported_items,
        failed_items: primary.counts.occurrences.failed_items + secondary.counts.occurrences.failed_items,
        partial_items: primary.counts.occurrences.partial_items + secondary.counts.occurrences.partial_items,
        fallback_events: primary.counts.occurrences.fallback_events + secondary.counts.occurrences.fallback_events,
        ...(primary.counts.occurrences.detail_overflow !== undefined || secondary.counts.occurrences.detail_overflow !== undefined
          ? { detail_overflow: (primary.counts.occurrences.detail_overflow ?? 0) + (secondary.counts.occurrences.detail_overflow ?? 0) }
          : {}),
        reasons: mergeRecord(primary.counts.occurrences.reasons, secondary.counts.occurrences.reasons),
      },
    },
    records: mergedRecords,
  }
}

function hideStreamedDeltaGroups(delta: StreamedBatchDelta): void {
  for (const group of delta.groups) {
    if (group.kind === 'fallback') {
      group.visible = false
      group.mesh.visible = false
    } else if (group.kind === 'static') {
      group.visibility.fill(0)
      group.visibleCount = 0
      group.opaqueVisibleCount = 0
      group.ghostVisibleCount = 0
      group.lodActive = false
      group.mesh.visible = false
      if (group.lodMesh !== undefined) group.lodMesh.visible = false
      for (let s = 0; s < group.sourceInstanceIndices.length; s++) {
        group.slotAtlas.writeSlotAlpha(group.slotBase + s, 0)
      }
    } else if (group.kind === 'batched') {
      group.visibility.fill(0)
      for (let s = 0; s < group.sourceInstanceIndices.length; s++) {
        group.mesh.setVisibleAt(s, false)
      }
    } else {
      group.visibility.fill(0)
      group.drawnInstanceIndices.length = 0
      group.mesh.count = 0
    }
  }
}

type StreamedLoadResult = {
  snapshot: IfcOwnedSnapshot
  renderData: IfcRenderData
  renderResources: ViewerRenderResources
  sectionOutlines: SectionOutlineController
  workspaceOffset: ViewerWorldOffset
  root: Matrix4
  disposeOwned: () => void
  isDisposed: () => boolean
  markDisposed: () => void
  onStreamFinalized: (finalized: LoadedIfc) => void
}

async function runProgressiveStream(params: {
  name: string
  fileSize: number
  started: number
  slopifcVersion: string
  receiptSource: Blob
  session: IfcModelSession
  measurement: LoadPerformance
  requestedWorkspaceOffset: ViewerWorldOffset | undefined
  onProgress: ((progress: IfcLoadProgress) => void) | undefined
  onStreamStart: ((model: LoadedIfc) => void) | undefined
  signal: AbortSignal | undefined
}): Promise<StreamedLoadResult> {
  const {
    name,
    fileSize,
    started,
    slopifcVersion,
    receiptSource,
    session,
    measurement,
    requestedWorkspaceOffset,
    onProgress,
    onStreamStart,
    signal,
  } = params

  const streamAbort = new AbortController()
  const onParentAbort = () => streamAbort.abort()
  signal?.addEventListener('abort', onParentAbort, { once: true })
  const isAborted = () => Boolean(signal?.aborted || streamAbort.signal.aborted)

  const builder = new StreamedRenderBuilder()
  let renderResources: ViewerRenderResources | undefined
  let sectionOutlines: SectionOutlineController | undefined
  let finalSnapshot: IfcOwnedSnapshot | undefined
  let finalModel: LoadedIfc | undefined
  const pendingVoidDeltas: StreamedBatchDelta[] = []
  let disposed = false

  const disposeOwned = () => {
    if (disposed) return
    disposed = true
    streamAbort.abort()
    for (const delta of pendingVoidDeltas) disposeStreamedDelta(delta)
    pendingVoidDeltas.length = 0
    try {
      measurement.dispose()
    } finally {
      try {
        finalModel?.disposeScene?.()
      } finally {
        try {
          sectionOutlines?.dispose()
        } finally {
          try {
            renderResources?.dispose()
          } finally {
            try {
              builder.dispose()
            } finally {
              try {
                finalSnapshot?.dispose()
              } finally {
                session.dispose()
              }
            }
          }
        }
      }
    }
  }

  let report: GeometryReport | undefined
  let workspaceOffset: ViewerWorldOffset | undefined
  let root: Matrix4 | undefined
  let partialModel: LoadedIfc | undefined
  let lastPaintYield = performance.now()

  try {
    onProgress?.({ phase: 'preparing', progress: 0.14 })
    // Stream physical building scope first so spaces (IFCSPACE in 'analytical') and
    // openings (IFCOPENINGELEMENT in 'void') never flash as solid boxes while streaming.
    const primaryScopes = VIEWER_SNAPSHOT_OPTIONS.render.scopes.filter((scope) => scope === 'building')
    const deferredScopes = VIEWER_SNAPSHOT_OPTIONS.render.scopes.filter((scope) => scope !== 'building')
    const iter = await session.iterGeometry({
      scopes: primaryScopes.length > 0 ? primaryScopes : [...VIEWER_SNAPSHOT_OPTIONS.render.scopes],
      diagnostics: VIEWER_SNAPSHOT_OPTIONS.render.diagnostics,
      coordinateToOrigin: VIEWER_SNAPSHOT_OPTIONS.render.coordinateToOrigin,
      subtractOpenings: VIEWER_SNAPSHOT_OPTIONS.render.subtractOpenings,
      includeBounds: VIEWER_SNAPSHOT_OPTIONS.render.includeBounds,
      includeNormals: VIEWER_SNAPSHOT_OPTIONS.render.includeNormals,
      targetBytes: STREAM_BATCH_TARGET_BYTES,
      outputLimitBytes: STREAM_BATCH_OUTPUT_LIMIT_BYTES,
    })
    const cancelIter = () => { void iter.cancel().catch(() => {}) }
    streamAbort.signal.addEventListener('abort', cancelIter, { once: true })

    try {
      // Pipeline worker next() with main-thread GPU packing so worker WASM
      // tessellation overlaps with chunk uploads and frame paints.
      let pendingNext = iter.next()
      while (true) {
        const step = await pendingNext
        if (step.done) break
        if (isAborted()) throw abortError()
        pendingNext = iter.next()

        const delta = builder.addBatch(step.value)
        if (isAborted() || renderResources?.disposed) {
          disposeStreamedDelta(delta)
          throw abortError()
        }

        if (renderResources === undefined && delta.instanceCount > 0) {
          const liveRenderData = builder.liveRenderDataView()
          const authoredRoot = rootTransformFromRenderData(liveRenderData)
          const authoredBounds = boundsFromRenderData(liveRenderData, authoredRoot)
          workspaceOffset = requestedWorkspaceOffset ?? [
            -(authoredBounds.minX + authoredBounds.maxX) / 2,
            -authoredBounds.minElevation,
            -(authoredBounds.minZ + authoredBounds.maxZ) / 2,
          ]
          root = rootTransformWithOffset(liveRenderData, workspaceOffset)
          renderResources = builder.attachToNewResources(root)
          sectionOutlines = new SectionOutlineController(liveRenderData, root)

          const mountedResources = renderResources
          const afterRender = () => {
            for (const group of mountedResources.groups) {
              group.mesh.onAfterRender = () => {}
              if (group.kind === 'static' && group.lodMesh !== undefined) group.lodMesh.onAfterRender = () => {}
            }
            measurement.rendered(false)
          }
          for (const group of mountedResources.groups) {
            group.mesh.onAfterRender = afterRender
            if (group.kind === 'static' && group.lodMesh !== undefined) group.lodMesh.onAfterRender = afterRender
          }

          if (onStreamStart !== undefined) {
            partialModel = {
              name,
              streaming: true,
              authored: false,
              sceneRenderData: liveRenderData,
              receiptSource,
              performance: measurement,
              session,
              snapshot: createPlaceholderSnapshot(fileSize),
              instances: [],
              renderResources,
              sectionOutlines,
              categories: new Map(),
              rooms: [],
              levels: [],
              grids: [],
              stats: {
                schema: 'Streaming…',
                entityCount: 0,
                meshCount: builder.instanceCount,
                triangleCount: builder.triangleCount,
                fileSize,
                parseMs: performance.now() - started,
                slopifcVersion,
                retainedCpuBytes: 0,
              },
              bounds: boundsFromRenderData(liveRenderData, root),
              workspaceOffset,
              properties: () => Promise.reject(new Error('Properties are available once loading finishes.')),
              dispose: disposeOwned,
            }
            onStreamStart(partialModel)
            // Paint batch 1 immediately before packing batch 2!
            await yieldFrame()
            lastPaintYield = performance.now()
            if (isAborted()) throw abortError()
          }
        } else if (renderResources !== undefined && delta.instanceCount > 0) {
          const liveRenderData = builder.liveRenderDataView()
          // Update partialModel bounds BEFORE appendStreamedBatch notifies listeners (CameraRig).
          if (partialModel !== undefined && root !== undefined) {
            partialModel.sceneRenderData = liveRenderData
            partialModel.bounds = boundsFromRenderData(liveRenderData, root)
            partialModel.stats.meshCount = builder.instanceCount
            partialModel.stats.triangleCount = builder.triangleCount
          }
          renderResources.appendStreamedBatch(delta, liveRenderData)
        }

        const fraction = 1 - Math.exp(-builder.streamedBatchCount / 80)
        onProgress?.({
          phase: 'preparing',
          streaming: partialModel !== undefined,
          progress: 0.14 + 0.72 * fraction,
          geometryCount: builder.geometryCount,
          instanceCount: builder.instanceCount,
        })

        // Yield periodically so the browser paints new batches and stays responsive to orbit/zoom.
        if (partialModel !== undefined && performance.now() - lastPaintYield >= 28) {
          await yieldFrame()
          lastPaintYield = performance.now()
          if (isAborted()) throw abortError()
        }
      }
      report = iter.getReport()
      const tail = builder.flushPendingTiles()
      if (tail !== null) {
        if (isAborted() || renderResources?.disposed) {
          disposeStreamedDelta(tail)
          throw abortError()
        }
        if (renderResources !== undefined) {
          const liveRenderData = builder.liveRenderDataView()
          if (partialModel !== undefined && root !== undefined) {
            partialModel.sceneRenderData = liveRenderData
            partialModel.bounds = boundsFromRenderData(liveRenderData, root)
            partialModel.stats.meshCount = builder.instanceCount
            partialModel.stats.triangleCount = builder.triangleCount
          }
          renderResources.appendStreamedBatch(tail, liveRenderData)
        }
      }
    } finally {
      streamAbort.signal.removeEventListener('abort', cancelIter)
      await iter.close().catch(() => {})
    }
    if (isAborted()) throw abortError()

    // Collect deferred scopes ('analytical' for IfcSpace and 'void' for IfcOpeningElement)
    // after building batches, keeping their GPU groups hidden until finalize so neither
    // spaces nor openings ever flash as solids during streaming or on the final mount frame.
    if (primaryScopes.length > 0 && deferredScopes.length > 0) {
      const deferredIter = await session.iterGeometry({
        scopes: deferredScopes,
        diagnostics: VIEWER_SNAPSHOT_OPTIONS.render.diagnostics,
        coordinateToOrigin: VIEWER_SNAPSHOT_OPTIONS.render.coordinateToOrigin,
        subtractOpenings: VIEWER_SNAPSHOT_OPTIONS.render.subtractOpenings,
        includeBounds: VIEWER_SNAPSHOT_OPTIONS.render.includeBounds,
        includeNormals: VIEWER_SNAPSHOT_OPTIONS.render.includeNormals,
        targetBytes: STREAM_BATCH_TARGET_BYTES,
        outputLimitBytes: STREAM_BATCH_OUTPUT_LIMIT_BYTES,
      })
      const cancelDeferred = () => { void deferredIter.cancel().catch(() => {}) }
      streamAbort.signal.addEventListener('abort', cancelDeferred, { once: true })
      try {
        while (true) {
          const step = await deferredIter.next()
          if (step.done) break
          if (isAborted()) throw abortError()
          const delta = builder.addBatch(step.value)
          if (isAborted() || renderResources?.disposed) {
            disposeStreamedDelta(delta)
            throw abortError()
          }
          if (renderResources === undefined && delta.instanceCount > 0) {
            const liveRenderData = builder.liveRenderDataView()
            const authoredRoot = rootTransformFromRenderData(liveRenderData)
            const authoredBounds = boundsFromRenderData(liveRenderData, authoredRoot)
            workspaceOffset = requestedWorkspaceOffset ?? [
              -(authoredBounds.minX + authoredBounds.maxX) / 2,
              -authoredBounds.minElevation,
              -(authoredBounds.minZ + authoredBounds.maxZ) / 2,
            ]
            root = rootTransformWithOffset(liveRenderData, workspaceOffset)
            renderResources = builder.attachToNewResources(root)
            sectionOutlines = new SectionOutlineController(liveRenderData, root)
          } else if (delta.groups.length > 0 || delta.instanceCount > 0) {
            pendingVoidDeltas.push(delta)
          }
        }
        const deferredTail = builder.flushPendingTiles()
        if (deferredTail !== null) {
          if (isAborted() || renderResources?.disposed) {
            disposeStreamedDelta(deferredTail)
            throw abortError()
          }
          if (renderResources !== undefined) pendingVoidDeltas.push(deferredTail)
        }
        report = mergeGeometryReports(report, deferredIter.getReport())
      } finally {
        streamAbort.signal.removeEventListener('abort', cancelDeferred)
        await deferredIter.close().catch(() => {})
      }
      if (isAborted()) throw abortError()
    }

    onProgress?.({
      phase: 'structure',
      streaming: partialModel !== undefined,
      progress: 0.90,
      geometryCount: builder.geometryCount,
      instanceCount: builder.instanceCount,
    })
    const metadataSnapshot = await session.prepareSnapshot({
      includeGridAxes: VIEWER_SNAPSHOT_OPTIONS.includeGridAxes,
      includeLevels: VIEWER_SNAPSHOT_OPTIONS.includeLevels,
      includeProductStructure: VIEWER_SNAPSHOT_OPTIONS.includeProductStructure,
      semanticIndex: VIEWER_SNAPSHOT_OPTIONS.semanticIndex,
      render: false,
      metadata: {
        entityTypes: [...VIEWER_SNAPSHOT_OPTIONS.metadata.entityTypes],
        includeSubtypes: VIEWER_SNAPSHOT_OPTIONS.metadata.includeSubtypes,
        attributes: [...VIEWER_SNAPSHOT_OPTIONS.metadata.attributes],
      },
      onProgress: (progress: PrepareSnapshotProgress) => {
        if (isAborted()) throw abortError()
        if (progress.phase === 'structure' || progress.phase === 'copying' || progress.phase === 'transferring') {
          const metadataProgress = progress.phase === 'structure' ? 0.92 : progress.phase === 'copying' ? 0.95 : 0.98
          onProgress?.({
            phase: progress.phase,
            streaming: partialModel !== undefined,
            progress: metadataProgress,
            ...(progress.schema === undefined ? {} : { schema: progress.schema }),
            ...(progress.entityCount === undefined ? {} : { entityCount: progress.entityCount }),
            geometryCount: builder.geometryCount,
            instanceCount: builder.instanceCount,
          })
        }
      },
    })
    if (isAborted()) {
      metadataSnapshot.dispose()
      throw abortError()
    }

    const snapshot = attachStreamedReport(metadataSnapshot, report)
    finalSnapshot = snapshot
    const finalRenderData = builder.buildRenderData()
    if (finalRenderData.instances.count === 0 || renderResources === undefined || sectionOutlines === undefined || workspaceOffset === undefined || root === undefined) {
      const coverage = geometryCoverage(snapshot.report)
      throw new Error(`The IFC parsed successfully, but it contains no renderable geometry${coverage === undefined ? '' : ` (products: ${coverageSummary(coverage)})`}`)
    }
    if (pendingVoidDeltas.length > 0) {
      const drained = pendingVoidDeltas.splice(0, pendingVoidDeltas.length)
      for (const delta of drained) {
        // Append deferred spaces/openings hidden so they never flash before React applies
        // building/room visibility filters on finalize.
        hideStreamedDeltaGroups(delta)
        renderResources.appendStreamedBatch(delta, finalRenderData)
      }
    }
    renderResources.finalizeStream(finalRenderData)
    builder.dispose()
    return {
      snapshot,
      renderData: finalRenderData,
      renderResources,
      sectionOutlines,
      workspaceOffset,
      root,
      disposeOwned,
      isDisposed: () => disposed,
      markDisposed: () => { disposed = true },
      onStreamFinalized: (finalized) => { finalModel = finalized },
    }
  } catch (reason) {
    // Capture abort state BEFORE disposeOwned() aborts streamAbort, so real errors are never masked as AbortError.
    const wasAborted = isAborted()
    disposeOwned()
    throw wasAborted ? abortError() : reason
  } finally {
    signal?.removeEventListener('abort', onParentAbort)
  }
}

const SNAPSHOT_PHASE_PROGRESS: Record<PrepareSnapshotPhase, number> = {
  initializing: 0.04,
  opening: 0.1,
  preparing: 0.42,
  structure: 0.46,
  copying: 0.88,
  transferring: 0.95,
}

export function boundsFromRenderData(renderData: IfcRenderData, root: Matrix4) {
  const box = new Box3(
    new Vector3(
      renderData.modelBounds[0] ?? 0,
      renderData.modelBounds[1] ?? 0,
      renderData.modelBounds[2] ?? 0,
    ),
    new Vector3(
      renderData.modelBounds[3] ?? 0,
      renderData.modelBounds[4] ?? 0,
      renderData.modelBounds[5] ?? 0,
    ),
  )
  box.applyMatrix4(root)
  return {
    minElevation: box.min.y,
    maxElevation: box.max.y,
    minX: box.min.x,
    maxX: box.max.x,
    minZ: box.min.z,
    maxZ: box.max.z,
  }
}

export function buildInstances(
  renderData: IfcRenderData,
  typeNames: ReadonlyMap<number, string>,
  root: Matrix4,
  productStructure: NonNullable<IfcOwnedSnapshot['productStructure']> = [],
): { instances: ViewerInstance[]; categories: Map<string, number>; triangleCount: number } {
  const instances: ViewerInstance[] = []
  const categories = new Map<string, number>()
  const counted = new Set<number>()
  const local = new Matrix4()
  const world = new Box3()
  const scratch = new Box3()
  const min = new Vector3()
  const max = new Vector3()
  let triangleCount = 0
  const structureByExpressID = new Map(
    productStructure.map((item) => [item.expressID, item]),
  )

  for (let instanceIndex = 0; instanceIndex < renderData.instances.count; instanceIndex++) {
    const geometryIndex = renderData.instances.geometryIndices[instanceIndex] ?? 0
    const materialIndex = renderData.instances.materialIndices[instanceIndex] ?? 0
    const entityIndex = renderData.instances.entityIndices[instanceIndex] ?? 0
    const expressID = toSafeNumber(
      renderData.entities.expressIDs[entityIndex] ?? 0n,
      'express ID',
    )
    const typeID = renderData.entities.typeIDs[entityIndex] ?? 0
    const category = typeNames.get(typeID) ?? `TYPE_${typeID}`
    const structure = structureByExpressID.get(expressID)
    if (!counted.has(expressID)) {
      counted.add(expressID)
      categories.set(category, (categories.get(category) ?? 0) + 1)
    }

    const indexCount = renderData.geometries.indexCounts[geometryIndex] ?? 0
    triangleCount += Math.floor(indexCount / 3)

    const bounds = renderData.geometries.bounds
    let minElevation = 0
    let maxElevation = 0
    let minX = 0
    let maxX = 0
    let minZ = 0
    let maxZ = 0
    if (bounds !== undefined) {
      const offset = geometryIndex * 6
      scratch.set(
        min.set(bounds[offset] ?? 0, bounds[offset + 1] ?? 0, bounds[offset + 2] ?? 0),
        max.set(bounds[offset + 3] ?? 0, bounds[offset + 4] ?? 0, bounds[offset + 5] ?? 0),
      )
      local.fromArray(renderData.instances.matrices, instanceIndex * 16)
      local.premultiply(root)
      world.copy(scratch).applyMatrix4(local)
      minElevation = world.min.y
      maxElevation = world.max.y
      minX = world.min.x
      maxX = world.max.x
      minZ = world.min.z
      maxZ = world.max.z
    }

    const opacity = renderData.materials.rgba[materialIndex * 4 + 3] ?? 1
    instances.push({
      key: `${expressID}-${instanceIndex}`,
      expressID,
      entityIndex,
      category,
      levelExpressID: structure?.levelExpressID ?? null,
      geometryIndex,
      instanceIndex,
      minElevation,
      maxElevation,
      minX,
      maxX,
      minZ,
      maxZ,
      opacity,
    })
  }

  return {
    instances,
    categories: new Map([...categories].sort(([a], [b]) => a.localeCompare(b))),
    triangleCount,
  }
}

export function sourceByteLength(source: IfcLoadSource): number {
  if (source instanceof Uint8Array) return source.byteLength
  if (source instanceof ArrayBuffer) return source.byteLength
  if (typeof Blob !== 'undefined' && source instanceof Blob) return source.size
  return 0
}

export async function loadIfc(
  name: string,
  source: IfcLoadSource,
  onProgress?: (progress: IfcLoadProgress) => void,
  signal?: AbortSignal,
  requestedWorkspaceOffset?: ViewerWorldOffset,
  onStreamStart?: (model: LoadedIfc) => void,
): Promise<LoadedIfc> {
  const measurement = new LoadPerformance(name)
  try {
    return await loadMeasuredIfc(
      measurement,
      name,
      source,
      onProgress,
      signal,
      requestedWorkspaceOffset,
      onStreamStart,
    )
  } catch (reason) {
    measurement.dispose()
    throw reason
  }
}

export async function loadNewIfc(name: string, bootstrap: IfcBootstrapOptions, signal: AbortSignal, offset?: ViewerWorldOffset): Promise<LoadedIfc> {
  const measurement = new LoadPerformance(name)
  try { return await loadMeasuredIfc(measurement, name, bootstrap, undefined, signal, offset) }
  catch (error) { measurement.dispose(); throw error }
}

async function loadMeasuredIfc(
  measurement: LoadPerformance,
  name: string,
  source: IfcLoadSource | IfcBootstrapOptions,
  onProgress?: (progress: IfcLoadProgress) => void,
  signal?: AbortSignal,
  requestedWorkspaceOffset?: ViewerWorldOffset,
  onStreamStart?: (model: LoadedIfc) => void,
): Promise<LoadedIfc> {
  const started = performance.now()
  const timings: Record<string, number> = {}
  let phaseStarted = started
  const authored = 'projectName' in source
  // Copy mutable byte inputs synchronously before handing them to the worker.
  const receipt = 'projectName' in source ? undefined : source instanceof Blob ? source : new Blob([source instanceof Uint8Array ? new Uint8Array(source).buffer : source.slice(0)])

  onProgress?.({ phase: 'initializing', progress: 0.02 })
  signal?.throwIfAborted()

  const runtime = await viewerRuntime()
  signal?.throwIfAborted()
  timings.runtimeReadyMs = performance.now() - phaseStarted
  phaseStarted = performance.now()

  const reportSnapshotProgress = (progress: PrepareSnapshotProgress) => {
    timings[`${progress.phase}AtMs`] = progress.elapsedMs
    onProgress?.({
      phase: progress.phase,
      progress: SNAPSHOT_PHASE_PROGRESS[progress.phase],
      ...(progress.schema === undefined ? {} : { schema: progress.schema }),
      ...(progress.entityCount === undefined ? {} : { entityCount: progress.entityCount }),
    })
  }

  // One session and one best-effort preparation. File/Blob sources stream
  // into the parser worker without a main-thread copy; caller-provided
  // buffers use the immutable receipt snapshot, so parser and verifier receive
  // identical bytes even if the caller mutates its original buffer.
  const sessionOptions = { sourceName: name, signal, maxCacheEntries: PROPERTY_CACHE_ENTRIES }
  const openFreshSession = () => ('projectName' in source
    ? runtime.createSession(source, sessionOptions)
    : runtime.openSession(receipt!, sessionOptions).then(s => ({ session: s, source: receipt! })))
    .catch((reason: unknown) => { throw signal?.aborted ? abortError() : reason })

  onProgress?.({ phase: 'opening', progress: 0.08 })
  let opened = await openFreshSession()
  let session = opened.session
  const receiptSource = opened.source
  const fileSize = receiptSource.size
  const slopifcVersion = `slopifc ${runtime.version} (ABI ${runtime.abiVersion})`
  let activeSession = session
  const abortSession = () => activeSession.dispose()
  signal?.addEventListener('abort', abortSession, { once: true })
  let snapshot: IfcOwnedSnapshot
  let streamedResult: StreamedLoadResult | undefined
  try {
    signal?.throwIfAborted()
    if (!authored && fileSize >= STREAMING_FILE_THRESHOLD_BYTES) {
      streamedResult = await runProgressiveStream({
        name,
        fileSize,
        started,
        slopifcVersion,
        receiptSource,
        session,
        measurement,
        requestedWorkspaceOffset,
        onProgress,
        onStreamStart,
        signal,
      })
      snapshot = streamedResult.snapshot
    } else {
      try {
        snapshot = await session.prepareSnapshot({
          ...VIEWER_SNAPSHOT_OPTIONS,
          onProgress: (progress: PrepareSnapshotProgress) => {
            if (signal?.aborted) throw abortError()
            reportSnapshotProgress(progress)
          },
        })
      } catch (reason) {
        if (!authored && !signal?.aborted && receipt !== undefined && isResourceLimitError(reason)) {
          // A smaller-on-disk file expanded past the monolithic render budget.
          // Reopen once and stream geometry batches instead.
          session.dispose()
          opened = await openFreshSession()
          session = opened.session
          activeSession = session
          streamedResult = await runProgressiveStream({
            name,
            fileSize,
            started,
            slopifcVersion,
            receiptSource,
            session,
            measurement,
            requestedWorkspaceOffset,
            onProgress,
            onStreamStart,
            signal,
          })
          snapshot = streamedResult.snapshot
        } else {
          throw reason
        }
      }
    }
  } catch (reason) {
    if (streamedResult === undefined) session.dispose()
    throw signal?.aborted ? abortError() : reason
  } finally {
    signal?.removeEventListener('abort', abortSession)
  }
  if (signal?.aborted) {
    if (streamedResult !== undefined) streamedResult.disposeOwned()
    else {
      snapshot.dispose()
      session.dispose()
    }
    throw abortError()
  }
  timings.prepareSnapshotMs = performance.now() - phaseStarted

  measurement.snapshotReady(snapshot.retainedByteLength())
  void session.getMemoryStats?.().then((stats) => measurement.setWasmPages(stats.wasmPagesCurrent)).catch(() => {})
  const renderData = streamedResult !== undefined ? streamedResult.renderData : snapshot.renderData
  if (renderData === undefined || (!authored && renderData.instances.count === 0)) {
    const coverage = geometryCoverage(snapshot.report)
    if (streamedResult !== undefined) streamedResult.disposeOwned()
    else {
      snapshot.dispose()
      session.dispose()
    }
    throw new Error(`The IFC parsed successfully, but it contains no renderable geometry${coverage === undefined ? '' : ` (products: ${coverageSummary(coverage)})`}`)
  }

  let renderResources: ViewerRenderResources | undefined = streamedResult?.renderResources
  let sectionOutlines: SectionOutlineController | undefined = streamedResult?.sectionOutlines
  const disposeOwned = streamedResult?.disposeOwned ?? (() => {
    try {
      sectionOutlines?.dispose()
    } finally {
      try {
        renderResources?.dispose()
      } finally {
        try {
          snapshot.dispose()
        } finally {
          session.dispose()
        }
      }
    }
  })

  try {
    phaseStarted = performance.now()
    const exportIdentity = createExportIdentity(snapshot, session)
    // Returned session callbacks share this lexical scope. Release our input
    // reference now; the retained parser already owns its independent source.
    source = new ArrayBuffer(0)
    signal?.throwIfAborted()
    if (streamedResult === undefined) {
      onProgress?.({
        phase: 'scene',
        progress: 0.98,
        performance: { ...measurement.report },
        schema: snapshot.schema,
        entityCount: snapshot.entityCount,
        geometryCount: renderData.geometries.count,
        instanceCount: renderData.instances.count,
      })
    }
    const authoredRoot = rootTransformFromRenderData(renderData)
    const authoredBounds = boundsFromRenderData(renderData, authoredRoot)
    const workspaceOffset: ViewerWorldOffset = streamedResult?.workspaceOffset ?? requestedWorkspaceOffset ?? (authored ? [0, 0, 0] : [
      -(authoredBounds.minX + authoredBounds.maxX) / 2,
      -authoredBounds.minElevation,
      -(authoredBounds.minZ + authoredBounds.maxZ) / 2,
    ])
    const root = streamedResult?.root ?? rootTransformWithOffset(renderData, workspaceOffset)
    const built = buildInstances(
      renderData,
      snapshot.typeNames,
      root,
      snapshot.productStructure,
    )
    if (streamedResult === undefined) {
      renderResources = createViewerRenderResources(renderData, root)
      sectionOutlines = new SectionOutlineController(renderData, root)
    }
    const resources = renderResources!
    const outlines = sectionOutlines!
    const { levels, grids } = extractModelStructure(snapshot.levels, snapshot.grids, workspaceOffset)
    const instances = resolveInstanceLevels(built.instances, levels)
    const rooms = extractRooms(snapshot, instances)
    const liveIdentity = new Map<number, Readonly<Record<string, string>>>()
    const properties = createElementPropertyResolver(
      snapshot,
      instances,
      levels,
      // This loader runs when properties become visible, never during plain
      // identity/geometry inspection or the initial snapshot.
      (expressID) => session.getElementData(expressID, { includeContext: true }),
      PROPERTY_CACHE_ENTRIES,
      liveIdentity,
    )
    // The viewer owns this session: its public clear operation clears both layers.
    const clearSessionCache = session.clearCache.bind(session)
    session.clearCache = () => {
      properties.clearCache()
      return clearSessionCache()
    }
    timings.renderResourcesMs = performance.now() - phaseStarted
    timings.totalMs = performance.now() - started

    measurement.sceneBuilt(resources)
    if (streamedResult === undefined) {
      const afterRender = () => {
        for (const group of resources.groups) {
          group.mesh.onAfterRender = () => {}
          if (group.kind === 'static' && group.lodMesh !== undefined) group.lodMesh.onAfterRender = () => {}
        }
        measurement.rendered(true)
      }
      for (const group of resources.groups) {
        group.mesh.onAfterRender = afterRender
        if (group.kind === 'static' && group.lodMesh !== undefined) group.lodMesh.onAfterRender = afterRender
      }
    } else {
      measurement.markInteractive()
    }
    let disposed = false
    // Computed once per model; the notice renders from this summary.
    const coverage = geometryCoverage(snapshot.report)
    const skippedRelationships =
      snapshot.semanticWarnings?.skippedOmittedSubjectCount ?? 0
    const warnings = skippedRelationships === 0
      ? []
      : [
          `Ignored ${skippedRelationships} invalid IFC relationship${skippedRelationships === 1 ? '' : 's'} because required RelatedObjects was omitted. Geometry is unaffected, but relationship data is incomplete.`,
        ]
    const model: LoadedIfc = {
      name,
      streaming: false,
      authored,
      sceneRenderData: renderData,
      receiptSource,
      exportIdentity,
      performance: measurement,
      warnings,
      coverage,
      session,
      snapshot,
      instances,
      renderResources: resources,
      sectionOutlines: outlines,
      categories: built.categories,
      rooms,
      levels,
      grids,
      stats: {
        schema: snapshot.schema,
        entityCount: snapshot.entityCount,
        meshCount: instances.length,
        triangleCount: built.triangleCount,
        fileSize,
        parseMs: timings.totalMs,
        slopifcVersion,
        retainedCpuBytes: snapshot.retainedByteLength(),
      },
      bounds: boundsFromRenderData(renderData, root),
      workspaceOffset,
      properties,
      liveIdentity,
      clearPropertyCache: properties.clearCache,
      dispose: () => {
        if (disposed || streamedResult?.isDisposed()) return
        disposed = true
        properties.dispose()
        if (streamedResult !== undefined) {
          streamedResult.disposeOwned()
        } else {
          measurement.dispose()
          model.disposeScene?.()
          disposeOwned()
        }
        // Clear CPU references so idle React alternate fibers cannot pin ~200 MB post-removal.
        clearModelLookup(model)
        clearIssueIdentityCache(model)
        instances.length = 0
        built.categories.clear()
        liveIdentity.clear()
        model.issueAnchors?.clear()
        model.sceneRenderData = undefined
      },
    }
    streamedResult?.onStreamFinalized(model)
    return model
  } catch (reason) {
    try {
      disposeOwned()
    } catch {
      // Preserve the load error; cleanup is best effort after construction fails.
    }
    throw reason
  }
}
