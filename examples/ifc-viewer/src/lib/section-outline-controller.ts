import type { IfcRenderData } from '@aectooling/slopifc-wasm'
import { INSTANCE_FLAG_TRANSPARENT } from '@aectooling/slopifc-wasm'
import { Box3, Matrix4, Plane, Vector3 } from 'three'
import { isOpaque } from './batched-mesh-groups'
import type {
  SectionCacheGeometryMessage,
  SectionDrawMessage,
  SectionGeometryPayload,
  SectionWorkerResponse,
} from './section-outline-protocol'

export type SectionOutlineResult =
  | {
    status: 'ready'
    sections: {
      planeIndex: number
      positions: Float32Array<ArrayBufferLike>
      fillPositions: Float32Array<ArrayBufferLike>
    }[]
  }
  | { status: 'limited'; segmentLimit: number }
  | { status: 'error'; message: string }

type SectionOutlineListener = (result: SectionOutlineResult) => void

export type SectionWorkerLike = Pick<Worker, 'onmessage' | 'onerror' | 'postMessage' | 'terminate'>

export type SectionWorkerFactory = () => SectionWorkerLike

export type SectionPlacement = {
  expressID: number
  geometryId: number
  matrix: Matrix4
  minX: number
  minY: number
  minZ: number
  maxX: number
  maxY: number
  maxZ: number
  opaque: boolean
}

type PendingSlice = {
  planeValues: Float64Array<ArrayBuffer>
  visibleExpressIDs: ReadonlySet<number>
}

type ActiveChunk = {
  geometryId: number
  placements: SectionPlacement[]
}

type ActiveSlice = {
  requestId: number
  planeValues: Float64Array<ArrayBuffer>
  chunks: ActiveChunk[]
  nextChunk: number
}

type PlacementCache = {
  placements: readonly SectionPlacement[]
  geometryIds: readonly number[]
}

const SECTION_TRIANGLE_TESTS_PER_CHUNK = 250_000

function flattenPlanes(planes: readonly Plane[]): Float64Array<ArrayBuffer> {
  const values = new Float64Array(planes.length * 4)
  planes.forEach((plane, index) => {
    const offset = index * 4
    values[offset] = plane.normal.x
    values[offset + 1] = plane.normal.y
    values[offset + 2] = plane.normal.z
    values[offset + 3] = plane.constant
  })
  return values
}

function placementIntersectsPlane(
  placement: SectionPlacement,
  planeValues: Float64Array<ArrayBuffer>,
  offset: number,
): boolean {
  const nx = planeValues[offset] ?? 0
  const ny = planeValues[offset + 1] ?? 0
  const nz = planeValues[offset + 2] ?? 0
  const constant = planeValues[offset + 3] ?? 0
  const minimum = constant
    + nx * (nx < 0 ? placement.maxX : placement.minX)
    + ny * (ny < 0 ? placement.maxY : placement.minY)
    + nz * (nz < 0 ? placement.maxZ : placement.minZ)
  const maximum = constant
    + nx * (nx < 0 ? placement.minX : placement.maxX)
    + ny * (ny < 0 ? placement.minY : placement.maxY)
    + nz * (nz < 0 ? placement.minZ : placement.maxZ)
  return minimum <= 0 && maximum >= 0
}

function placementIntersectsAnyPlane(
  placement: SectionPlacement,
  planeValues: Float64Array<ArrayBuffer>,
): boolean {
  for (let offset = 0; offset < planeValues.length; offset += 4) {
    if (placementIntersectsPlane(placement, planeValues, offset)) return true
  }
  return false
}

const defaultWorkerFactory: SectionWorkerFactory = () => new Worker(
  new URL('../section-outline.worker.ts', import.meta.url),
  { type: 'module' },
)

function geometryPayloadFromRenderData(
  renderData: IfcRenderData,
  geometryId: number,
): SectionGeometryPayload {
  const vertexOffset = renderData.geometries.vertexOffsets[geometryId] ?? 0
  const vertexCount = renderData.geometries.vertexCounts[geometryId] ?? 0
  const indexOffset = renderData.geometries.indexOffsets[geometryId] ?? 0
  const indexCount = renderData.geometries.indexCounts[geometryId] ?? 0
  const stride = renderData.vertexStride
  return {
    vertexChunk: renderData.geometries.vertexChunkIndices[geometryId] ?? 0,
    indexChunk: renderData.geometries.indexChunkIndices[geometryId] ?? 0,
    positionCount: vertexCount,
    positionOffset: vertexOffset,
    positionStride: stride,
    indexOffset,
    indexCount,
  }
}

/**
 * Build section placements in Y-up world space (root transform baked in).
 */
export function buildSectionPlacements(
  renderData: IfcRenderData,
  rootMatrix: Matrix4,
): SectionPlacement[] {
  const placements: SectionPlacement[] = []
  const local = new Matrix4()
  const world = new Box3()
  const scratch = new Box3()
  const min = new Vector3()
  const max = new Vector3()

  for (let instanceIndex = 0; instanceIndex < renderData.instances.count; instanceIndex++) {
    const flags = renderData.instances.flags[instanceIndex] ?? 0
    if ((flags & INSTANCE_FLAG_TRANSPARENT) !== 0) continue
    const materialIndex = renderData.instances.materialIndices[instanceIndex] ?? 0
    const opacity = renderData.materials.rgba[materialIndex * 4 + 3] ?? 1
    if (!isOpaque(opacity)) continue

    const geometryId = renderData.instances.geometryIndices[instanceIndex] ?? 0
    const bounds = renderData.geometries.bounds
    if (bounds === undefined) continue
    const offset = geometryId * 6
    scratch.set(
      min.set(bounds[offset] ?? 0, bounds[offset + 1] ?? 0, bounds[offset + 2] ?? 0),
      max.set(bounds[offset + 3] ?? 0, bounds[offset + 4] ?? 0, bounds[offset + 5] ?? 0),
    )
    local.fromArray(renderData.instances.matrices, instanceIndex * 16)
    local.premultiply(rootMatrix)
    world.copy(scratch).applyMatrix4(local)
    if (world.isEmpty()) continue

    const entityIndex = renderData.instances.entityIndices[instanceIndex] ?? 0
    placements.push({
      expressID: Number(renderData.entities.expressIDs[entityIndex] ?? 0n),
      geometryId,
      matrix: local.clone(),
      minX: world.min.x,
      minY: world.min.y,
      minZ: world.min.z,
      maxX: world.max.x,
      maxY: world.max.y,
      maxZ: world.max.z,
      opaque: true,
    })
  }
  return placements
}

export class SectionOutlineController {
  private readonly listeners = new Set<SectionOutlineListener>()
  private readonly renderData: IfcRenderData
  private readonly rootMatrix: Matrix4
  private placementCache: PlacementCache | null = null
  private worker: SectionWorkerLike | null = null
  private workerReady = false
  private cacheSent = false
  private disposed = false
  private pending: PendingSlice | null = null
  private active: ActiveSlice | null = null
  private nextRequestId = 0

  constructor(
    renderData: IfcRenderData,
    rootMatrix: Matrix4,
    private readonly workerFactory: SectionWorkerFactory = defaultWorkerFactory,
  ) {
    this.renderData = renderData
    this.rootMatrix = rootMatrix.clone()
  }

  get isDisposed() {
    return this.disposed
  }

  /** Test helper: unique geometries that will be cached once in the worker. */
  get cachedGeometryCount() {
    return this.placementCache?.geometryIds.length ?? 0
  }

  subscribe(listener: SectionOutlineListener) {
    this.assertActive()
    this.listeners.add(listener)
    return () => {
      this.listeners.delete(listener)
    }
  }

  request(planes: readonly Plane[], visibleExpressIDs: ReadonlySet<number>) {
    this.assertActive()
    if (this.renderData.instances.count > 0 && (this.renderData.vertexChunks.length === 0 || this.renderData.indexChunks.length === 0)) {
      // Streamed mega-models release raw CPU mesh chunks after GPU upload.
      // Clipping planes still clip GPU geometry; report explicitly that CPU cut outlines are unavailable.
      this.emit({ status: 'error', message: 'Section cut outlines are unavailable for large streamed models.' })
      return
    }
    this.ensurePlacementCache()
    this.pending = { planeValues: flattenPlanes(planes), visibleExpressIDs }
    this.ensureWorker()
    this.startPending()
  }

  dispose() {
    if (this.disposed) return
    this.disposed = true
    this.release()
    this.listeners.clear()
  }

  /** Release section-only CPU copies while keeping the controller reusable. */
  release() {
    this.pending = null
    this.active = null
    this.workerReady = false
    this.cacheSent = false
    this.placementCache = null
    if (!this.worker) return
    this.worker.postMessage({ type: 'dispose' })
    this.worker.terminate()
    this.worker = null
  }

  private ensureWorker() {
    if (this.worker) return
    const worker = this.workerFactory()
    this.worker = worker
    this.workerReady = false
    this.cacheSent = false
    worker.onmessage = (event) => this.handleMessage(event.data)
    worker.onerror = (event) => {
      if (this.worker !== worker || this.disposed) return
      this.active = null
      this.workerReady = false
      this.cacheSent = false
      this.worker = null
      worker.terminate()
      this.emit({ status: 'error', message: event.message || 'Section outline worker failed' })
      if (this.pending) this.ensureWorker()
    }
  }

  private sendGeometryCache() {
    if (!this.worker || this.cacheSent) return
    const { geometryIds } = this.ensurePlacementCache()
    const sourceVertexChunks = new Set<number>()
    const sourceIndexChunks = new Set<number>()
    for (const geometryId of geometryIds) {
      sourceVertexChunks.add(
        this.renderData.geometries.vertexChunkIndices[geometryId] ?? 0,
      )
      sourceIndexChunks.add(
        this.renderData.geometries.indexChunkIndices[geometryId] ?? 0,
      )
    }
    const vertexChunkIds = [...sourceVertexChunks].sort((a, b) => a - b)
    const indexChunkIds = [...sourceIndexChunks].sort((a, b) => a - b)
    const vertexChunks = vertexChunkIds.map(
      (sourceId) => Float32Array.from(this.renderData.vertexChunks[sourceId] ?? []),
    )
    const indexChunks = indexChunkIds.map(
      (sourceId) => Uint32Array.from(this.renderData.indexChunks[sourceId] ?? []),
    )
    const workerVertexChunk = new Map(vertexChunkIds.map((sourceId, index) => [sourceId, index]))
    const workerIndexChunk = new Map(indexChunkIds.map((sourceId, index) => [sourceId, index]))
    const chunkTransfer = [
      ...vertexChunks.map((chunk) => chunk.buffer),
      ...indexChunks.map((chunk) => chunk.buffer),
    ]
    this.worker.postMessage(
      { type: 'cacheChunks', vertexChunks, indexChunks },
      chunkTransfer,
    )
    for (const geometryId of geometryIds) {
      const geometry = geometryPayloadFromRenderData(this.renderData, geometryId)
      geometry.vertexChunk = workerVertexChunk.get(geometry.vertexChunk) ?? 0
      geometry.indexChunk = workerIndexChunk.get(geometry.indexChunk) ?? 0
      const message: SectionCacheGeometryMessage = {
        type: 'cacheGeometry',
        geometryId,
        geometry,
      }
      this.worker.postMessage(message)
    }
    this.cacheSent = true
  }

  private startPending() {
    if (!this.worker || !this.workerReady || this.active || !this.pending) return
    this.sendGeometryCache()
    const next = this.pending
    this.pending = null
    const requestId = ++this.nextRequestId
    const byGeometry = new Map<number, SectionPlacement[]>()
    const { placements } = this.ensurePlacementCache()
    for (const placement of placements) {
      if (!next.visibleExpressIDs.has(placement.expressID)) continue
      if (!placementIntersectsAnyPlane(placement, next.planeValues)) continue
      const list = byGeometry.get(placement.geometryId)
      if (list) list.push(placement)
      else byGeometry.set(placement.geometryId, [placement])
    }
    const chunks: ActiveChunk[] = []
    for (const [geometryId, placements] of byGeometry) {
      const indexCount = this.renderData.geometries.indexCounts[geometryId] ?? 0
      const triangleCount = Math.max(1, Math.ceil(indexCount / 3))
      const testsPerPlacement = triangleCount * Math.max(1, next.planeValues.length / 4)
      const placementsPerChunk = Math.max(
        1,
        Math.floor(SECTION_TRIANGLE_TESTS_PER_CHUNK / testsPerPlacement),
      )
      for (let start = 0; start < placements.length; start += placementsPerChunk) {
        chunks.push({
          geometryId,
          placements: placements.slice(start, start + placementsPerChunk),
        })
      }
    }
    this.active = { requestId, planeValues: next.planeValues, chunks, nextChunk: 0 }
    this.worker.postMessage({ type: 'start', requestId, planeValues: next.planeValues })
    this.sendNextChunk()
  }

  private sendNextChunk() {
    if (!this.worker || !this.active) return
    if (this.pending) {
      this.active = null
      this.startPending()
      return
    }

    const chunk = this.active.chunks[this.active.nextChunk++]
    if (!chunk) {
      this.worker.postMessage({ type: 'finish', requestId: this.active.requestId })
      return
    }

    const placementMatrices = new Float32Array(chunk.placements.length * 16)
    chunk.placements.forEach((placement, index) => {
      placement.matrix.toArray(placementMatrices, index * 16)
    })
    const message: SectionDrawMessage = {
      type: 'draw',
      requestId: this.active.requestId,
      geometryId: chunk.geometryId,
      placementMatrices,
    }
    this.worker.postMessage(message, [placementMatrices.buffer])
  }

  private handleMessage(message: SectionWorkerResponse) {
    if (this.disposed) return
    if (message.type === 'ready') {
      this.workerReady = true
      this.startPending()
      return
    }
    if (!this.active || message.requestId !== this.active.requestId) return

    if (message.type === 'chunk') {
      this.sendNextChunk()
      return
    }

    this.active = null
    if (!this.pending) {
      if (message.type === 'error') {
        this.emit({ status: 'error', message: message.message })
      } else if (message.type === 'limit') {
        this.emit({ status: 'limited', segmentLimit: message.segmentLimit })
      } else {
        this.emit({
          status: 'ready',
          sections: message.sections.map((section) => ({
            planeIndex: section.planeIndex,
            positions: section.positions.subarray(0, section.length),
            fillPositions: section.fillPositions.subarray(0, section.fillLength),
          })),
        })
      }
    }
    this.startPending()
  }

  private emit(result: SectionOutlineResult) {
    for (const listener of this.listeners) listener(result)
  }

  private assertActive() {
    if (this.disposed) throw new Error('SectionOutlineController has been disposed')
  }

  private ensurePlacementCache() {
    if (this.placementCache) return this.placementCache
    const placements = buildSectionPlacements(this.renderData, this.rootMatrix)
    const geometryIds = new Set<number>()
    for (const placement of placements) geometryIds.add(placement.geometryId)
    this.placementCache = { placements, geometryIds: [...geometryIds] }
    return this.placementCache
  }
}
