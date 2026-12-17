import {
  SECTION_SEGMENT_LIMIT,
  type SectionGeometryPayload,
  type SectionWorkerRequest,
  type SectionWorkerResponse,
} from './lib/section-outline-protocol'
import { triangulateSectionSegments } from './lib/section-cap'

export {}

type ActiveSlice = {
  requestId: number
  planeValues: Float64Array<ArrayBuffer>
  outputs: SegmentBuffer[]
  fills: TriangleBuffer[]
  segmentCount: number
}

const geometryCache = new Map<number, SectionGeometryPayload>()
let vertexChunks: Float32Array[] = []
let indexChunks: Uint32Array[] = []
let active: ActiveSlice | null = null

class SegmentBuffer {
  private values = new Float32Array(4096)
  length = 0

  get segmentCount() {
    return this.length / 6
  }

  push(a: ArrayLike<number>, b: ArrayLike<number>) {
    if (this.segmentCount >= SECTION_SEGMENT_LIMIT) return false
    this.ensure(this.length + 6)
    this.values[this.length] = a[0]!
    this.values[this.length + 1] = a[1]!
    this.values[this.length + 2] = a[2]!
    this.values[this.length + 3] = b[0]!
    this.values[this.length + 4] = b[1]!
    this.values[this.length + 5] = b[2]!
    this.length += 6
    return true
  }

  take() {
    return this.values
  }

  private ensure(required: number) {
    if (required <= this.values.length) return
    const maximum = SECTION_SEGMENT_LIMIT * 6
    const capacity = Math.min(maximum, Math.max(required, this.values.length * 2))
    const next = new Float32Array(capacity)
    next.set(this.values.subarray(0, this.length))
    this.values = next
  }
}

class TriangleBuffer {
  private values = new Float32Array(4096)
  length = 0

  append(positions: readonly number[]) {
    this.ensure(this.length + positions.length)
    this.values.set(positions, this.length)
    this.length += positions.length
  }

  take() {
    return this.values
  }

  private ensure(required: number) {
    if (required <= this.values.length) return
    let capacity = this.values.length
    while (capacity < required) capacity *= 2
    const next = new Float32Array(capacity)
    next.set(this.values.subarray(0, this.length))
    this.values = next
  }
}

function pointAt(
  positions: Float32Array,
  geometry: SectionGeometryPayload,
  vertex: number,
  target: Float64Array,
) {
  const source = vertex * geometry.positionStride
  target[0] = positions[source]
  target[1] = positions[source + 1]
  target[2] = positions[source + 2]
}

function transformPoint(
  point: Float64Array,
  placementMatrices: Float32Array,
  matrixOffset: number,
  target: Float64Array,
) {
  const x = point[0]
  const y = point[1]
  const z = point[2]
  target[0] = placementMatrices[matrixOffset] * x
    + placementMatrices[matrixOffset + 4] * y
    + placementMatrices[matrixOffset + 8] * z
    + placementMatrices[matrixOffset + 12]
  target[1] = placementMatrices[matrixOffset + 1] * x
    + placementMatrices[matrixOffset + 5] * y
    + placementMatrices[matrixOffset + 9] * z
    + placementMatrices[matrixOffset + 13]
  target[2] = placementMatrices[matrixOffset + 2] * x
    + placementMatrices[matrixOffset + 6] * y
    + placementMatrices[matrixOffset + 10] * z
    + placementMatrices[matrixOffset + 14]
}

function intersectEdge(
  a: Float64Array,
  b: Float64Array,
  da: number,
  db: number,
  epsilon: number,
  target: Float64Array,
) {
  if (Math.abs(da) <= epsilon) {
    target.set(a)
    return true
  }
  if (Math.abs(db) <= epsilon) {
    target.set(b)
    return true
  }
  if (da * db > 0) return false
  const amount = da / (da - db)
  target[0] = a[0] + (b[0] - a[0]) * amount
  target[1] = a[1] + (b[1] - a[1]) * amount
  target[2] = a[2] + (b[2] - a[2]) * amount
  return true
}

function samePoint(a: Float64Array, b: Float64Array, epsilon: number) {
  const dx = a[0] - b[0]
  const dy = a[1] - b[1]
  const dz = a[2] - b[2]
  return dx * dx + dy * dy + dz * dz < epsilon * epsilon
}

function appendGeometry(
  geometry: SectionGeometryPayload,
  placementMatrices: Float32Array,
  slice: ActiveSlice,
) {
  const positions = vertexChunks[geometry.vertexChunk]
  if (positions === undefined) throw new Error(`missing vertex chunk ${geometry.vertexChunk}`)
  const indices = indexChunks[geometry.indexChunk]
  if (indices === undefined) throw new Error(`missing index chunk ${geometry.indexChunk}`)
  const epsilon = 1e-5
  const a = new Float64Array(3)
  const b = new Float64Array(3)
  const c = new Float64Array(3)
  const localHits = [new Float64Array(3), new Float64Array(3), new Float64Array(3)]
  const worldHits = [new Float64Array(3), new Float64Array(3), new Float64Array(3)]
  const localPlanes = new Float64Array(slice.planeValues.length)

  const placementCount = placementMatrices.length / 16
  for (let placement = 0; placement < placementCount; placement++) {
    const matrixOffset = placement * 16
    const placementSegments = Array.from(
      { length: slice.planeValues.length / 4 },
      () => [] as number[],
    )
    for (let planeOffset = 0; planeOffset < slice.planeValues.length; planeOffset += 4) {
      const nx = slice.planeValues[planeOffset] ?? 0
      const ny = slice.planeValues[planeOffset + 1] ?? 0
      const nz = slice.planeValues[planeOffset + 2] ?? 0
      localPlanes[planeOffset] = nx * placementMatrices[matrixOffset]
        + ny * placementMatrices[matrixOffset + 1]
        + nz * placementMatrices[matrixOffset + 2]
      localPlanes[planeOffset + 1] = nx * placementMatrices[matrixOffset + 4]
        + ny * placementMatrices[matrixOffset + 5]
        + nz * placementMatrices[matrixOffset + 6]
      localPlanes[planeOffset + 2] = nx * placementMatrices[matrixOffset + 8]
        + ny * placementMatrices[matrixOffset + 9]
        + nz * placementMatrices[matrixOffset + 10]
      localPlanes[planeOffset + 3] = nx * placementMatrices[matrixOffset + 12]
        + ny * placementMatrices[matrixOffset + 13]
        + nz * placementMatrices[matrixOffset + 14]
        + (slice.planeValues[planeOffset + 3] ?? 0)
    }

    for (let triangle = 0; triangle < geometry.indexCount; triangle += 3) {
      const at = geometry.indexOffset + triangle
      pointAt(positions, geometry, indices[at]!, a)
      pointAt(positions, geometry, indices[at + 1]!, b)
      pointAt(positions, geometry, indices[at + 2]!, c)
      for (let planeOffset = 0; planeOffset < localPlanes.length; planeOffset += 4) {
        const planeA = localPlanes[planeOffset] ?? 0
        const planeB = localPlanes[planeOffset + 1] ?? 0
        const planeC = localPlanes[planeOffset + 2] ?? 0
        const planeD = localPlanes[planeOffset + 3] ?? 0
        const da = planeA * a[0] + planeB * a[1] + planeC * a[2] + planeD
        const db = planeA * b[0] + planeB * b[1] + planeC * b[2] + planeD
        const dc = planeA * c[0] + planeB * c[1] + planeC * c[2] + planeD
        if (Math.abs(da) <= epsilon && Math.abs(db) <= epsilon && Math.abs(dc) <= epsilon) continue
        if (da > epsilon && db > epsilon && dc > epsilon) continue
        if (da < -epsilon && db < -epsilon && dc < -epsilon) continue

        let hitCount = 0
        if (intersectEdge(a, b, da, db, epsilon, localHits[hitCount]!)) hitCount++
        if (intersectEdge(b, c, db, dc, epsilon, localHits[hitCount]!)) hitCount++
        if (intersectEdge(c, a, dc, da, epsilon, localHits[hitCount]!)) hitCount++

        let uniqueCount = 0
        for (let hit = 0; hit < hitCount; hit++) {
          transformPoint(localHits[hit]!, placementMatrices, matrixOffset, worldHits[uniqueCount]!)
          let duplicate = false
          for (let prior = 0; prior < uniqueCount; prior++) {
            if (samePoint(worldHits[uniqueCount]!, worldHits[prior]!, epsilon)) {
              duplicate = true
              break
            }
          }
          if (!duplicate) uniqueCount++
        }
        if (uniqueCount !== 2) continue
        if (slice.segmentCount >= SECTION_SEGMENT_LIMIT) return false
        const output = slice.outputs[planeOffset / 4]
        if (!output || !output.push(worldHits[0]!, worldHits[1]!)) return false
        placementSegments[planeOffset / 4]!.push(
          worldHits[0]![0], worldHits[0]![1], worldHits[0]![2],
          worldHits[1]![0], worldHits[1]![1], worldHits[1]![2],
        )
        slice.segmentCount++
      }
    }
    for (let planeIndex = 0; planeIndex < placementSegments.length; planeIndex++) {
      const segments = placementSegments[planeIndex]!
      if (segments.length === 0) continue
      const planeOffset = planeIndex * 4
      const fillPositions = triangulateSectionSegments(
        segments,
        slice.planeValues.subarray(planeOffset, planeOffset + 3),
        epsilon,
      )
      slice.fills[planeIndex]!.append(fillPositions)
    }
  }
  return true
}

const workerGlobal = self as typeof self & { close?: () => void }

workerGlobal.onmessage = (event: MessageEvent<SectionWorkerRequest>) => {
  const message = event.data
  if (message.type === 'cacheChunks') {
    vertexChunks = message.vertexChunks
    indexChunks = message.indexChunks
    return
  }
  if (message.type === 'cacheGeometry') {
    geometryCache.set(message.geometryId, message.geometry)
    return
  }
  if (message.type === 'start') {
    if (message.planeValues.length % 4 !== 0) {
      throw new Error('section worker received malformed plane values')
    }
    active = {
      requestId: message.requestId,
      planeValues: message.planeValues,
      outputs: Array.from({ length: message.planeValues.length / 4 }, () => new SegmentBuffer()),
      fills: Array.from({ length: message.planeValues.length / 4 }, () => new TriangleBuffer()),
      segmentCount: 0,
    }
    return
  }
  if (message.type === 'dispose') {
    active = null
    geometryCache.clear()
    vertexChunks = []
    indexChunks = []
    workerGlobal.close?.()
    return
  }
  if (!active || message.requestId !== active.requestId) return

  try {
    if (message.type === 'draw') {
      const geometry = geometryCache.get(message.geometryId)
      if (geometry === undefined) {
        throw new Error(`section worker missing cached geometry ${message.geometryId}`)
      }
      if (appendGeometry(geometry, message.placementMatrices, active)) {
        workerGlobal.postMessage({
          type: 'chunk',
          requestId: message.requestId,
        } satisfies SectionWorkerResponse)
        return
      }
      workerGlobal.postMessage({
        type: 'limit',
        requestId: message.requestId,
        segmentLimit: SECTION_SEGMENT_LIMIT,
      } satisfies SectionWorkerResponse)
      active = null
      return
    }

    const completed = active
    const sections = completed.outputs.map((output, planeIndex) => ({
      planeIndex,
      positions: output.take(),
      length: output.length,
      fillPositions: completed.fills[planeIndex]!.take(),
      fillLength: completed.fills[planeIndex]!.length,
    }))
    active = null
    workerGlobal.postMessage({
      type: 'result',
      requestId: message.requestId,
      sections,
    } satisfies SectionWorkerResponse, {
      transfer: sections.flatMap((section) => [
        section.positions.buffer,
        section.fillPositions.buffer,
      ]),
    })
  } catch (reason) {
    active = null
    workerGlobal.postMessage({
      type: 'error',
      requestId: message.requestId,
      message: reason instanceof Error ? reason.message : String(reason),
    } satisfies SectionWorkerResponse)
  }
}

workerGlobal.postMessage({ type: 'ready' } satisfies SectionWorkerResponse)
