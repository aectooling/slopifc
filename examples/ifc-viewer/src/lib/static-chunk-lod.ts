import {
  Vector2,
  Vector3,
  type Box3,
  type Camera,
  type Mesh,
  type Object3D,
  type OrthographicCamera,
  type PerspectiveCamera,
  type WebGLRenderer,
} from 'three'

/**
 * Index-only level of detail for static chunks.
 *
 * The coarse level snaps the vertices of each slot to a grid, keeps the first
 * vertex of every cell, and drops the triangles that collapse. It is an extra
 * range at the end of the chunk's own index buffer: no new vertices, materials
 * or draws, and every slot keeps its id, so selection, ghosting and visibility
 * work on it unchanged.
 */
export type ChunkLod = { start: number; count: number }

/** Grid size in metres. */
const LOD_CELL_SIZE = 3
/** The coarse level is used once a cell covers less than this many device pixels. */
const LOD_MAX_CELL_PIXELS = 0.7
/** Chunks below this triangle count draw faster than a second level is worth. */
const MIN_CHUNK_TRIANGLES = 4_096
/** The coarse level has to drop at least a fifth of the triangles. */
const MAX_KEPT_SHARE = 0.8

// Open-addressing table, reused for every slot. Slots are contiguous and mostly
// small, so sizing the used part to the slot keeps the work inside the CPU cache.
let keys = new Float64Array(1 << 12)
let values = new Uint16Array(1 << 12)
let stamps = new Uint32Array(1 << 12)
let stamp = 0
let shift = 0
/** Entries inserted so far; unchanged after a call means the key was known. */
let entries = 0

/** Start an empty table with room for `capacity` entries at no more than half full. */
function resetTable(capacity: number): void {
  const bits = Math.max(4, 33 - Math.clz32(capacity))
  const size = 2 ** bits
  if (size > keys.length || stamp === 0xffff_ffff) {
    const length = Math.max(size, keys.length)
    keys = new Float64Array(length)
    values = new Uint16Array(length)
    stamps = new Uint32Array(length)
    stamp = 0
  }
  shift = 32 - bits
  stamp++
}

/** Value stored under the key (a, b, c), storing `value` first if it is new. */
function getOrInsert(key: number, a: number, b: number, c: number, value: number): number {
  let h = Math.imul(Math.imul(a, 73856093) ^ Math.imul(b, 19349663) ^ Math.imul(c, 83492791), 0x9e3779b1) >>> shift
  while (stamps[h] === stamp) {
    if (keys[h] === key) return values[h]!
    h = (h + 1) & (0xffff_ffff >>> shift)
  }
  stamps[h] = stamp
  keys[h] = key
  values[h] = value
  entries++
  return value
}

/** Map every vertex to the first vertex of the same slot in the same grid cell. */
function clusterVertices(
  positions: Float32Array,
  slots: Float32Array,
  minX: number,
  minY: number,
  minZ: number,
): Uint16Array {
  const inverse = 1 / LOD_CELL_SIZE
  const first = new Uint16Array(slots.length)
  for (let v = 0, end = 0; v < slots.length; v++) {
    if (v === end) {
      while (end < slots.length && slots[end] === slots[v]) end++
      resetTable(end - v)
    }
    const p = v * 3
    const x = Math.round((positions[p]! - minX) * inverse)
    const y = Math.round((positions[p + 1]! - minY) * inverse)
    const z = Math.round((positions[p + 2]! - minZ) * inverse)
    first[v] = getOrInsert((x * 131072 + y) * 131072 + z, x, y, z, v)
  }
  return first
}

/** Re-index through `first`, dropping collapsed and repeated triangles. */
function collapseTriangles(
  source: Uint16Array,
  slots: Float32Array,
  first: Uint16Array,
  target: Uint16Array,
): number {
  let count = 0
  for (let i = 0, end = 0; i < source.length; i += 3) {
    if (i === end) {
      const slot = slots[source[i]!]
      while (end < source.length && slots[source[end]!] === slot) end += 3
      resetTable((end - i) / 3)
    }
    const a = first[source[i]!]!, b = first[source[i + 1]!]!, c = first[source[i + 2]!]!
    if (a === b || b === c || a === c) continue
    const low = Math.min(a, b, c), high = Math.max(a, b, c), middle = a + b + c - low - high
    const before = entries
    getOrInsert((low * 65536 + middle) * 65536 + high, low, middle, high, 0)
    if (entries === before) continue
    target[count] = a
    target[count + 1] = b
    target[count + 2] = c
    count += 3
  }
  return count
}

/** Append the coarse level after the chunk's own indices, if it is worth having. */
export function buildChunkLod(
  positions: Float32Array,
  slots: Float32Array,
  indices: Uint16Array,
  minX: number,
  minY: number,
  minZ: number,
): { indices: Uint16Array; lod: ChunkLod | null } {
  const start = indices.length
  if (start < MIN_CHUNK_TRIANGLES * 3) return { indices, lod: null }
  const combined = new Uint16Array(start * 2)
  combined.set(indices)
  const first = clusterVertices(positions, slots, minX, minY, minZ)
  const count = collapseTriangles(indices, slots, first, combined.subarray(start))
  if (count > start * MAX_KEPT_SHARE) return { indices, lod: null }
  return { indices: combined.slice(0, start + count), lod: { start, count } }
}

const scratchSize = new Vector2()
const scratchEye = new Vector3()
const scratchNearest = new Vector3()

/** Metres covered by one device pixel at the chunk's nearest point. */
function metresPerPixel(renderer: WebGLRenderer, camera: Camera, mesh: Mesh, bounds: Box3): number {
  const height = renderer.getRenderTarget()?.height ?? renderer.getDrawingBufferSize(scratchSize).y
  if ((camera as OrthographicCamera).isOrthographicCamera) {
    const { top, bottom, zoom } = camera as OrthographicCamera
    return (top - bottom) / zoom / height
  }
  // The chunk's axes may be scaled but stay orthogonal, so clamping in its own space finds the nearest point.
  scratchEye.setFromMatrixPosition(camera.matrixWorld)
  bounds.clampPoint(mesh.worldToLocal(scratchNearest.copy(scratchEye)), scratchNearest).applyMatrix4(mesh.matrixWorld)
  // projectionMatrix[5] = 1 / tan(fov / 2), zoom included.
  return scratchEye.distanceTo(scratchNearest) * 2
    / ((camera as PerspectiveCamera).projectionMatrix.elements[5] * height)
}

/** Run `callback` after the first draw of any mesh, keeping the meshes' own draw hooks. */
export function onFirstRender(meshes: readonly Object3D[], callback: () => void): void {
  const hooks = meshes.map((mesh) => mesh.onAfterRender)
  meshes.forEach((mesh, index) => {
    mesh.onAfterRender = (...args) => {
      meshes.forEach((other, i) => { other.onAfterRender = hooks[i]! })
      hooks[index]!.apply(mesh, args)
      callback()
    }
  })
}

/**
 * Pick the level per draw. `drawRange` covers the full geometry outside the
 * draw call, so raycasts and every other CPU reader only ever see full detail.
 */
export function installChunkLod(mesh: Mesh, lod: ChunkLod | null): void {
  if (lod === null) return
  // The coarse range follows the full-detail indices, so it starts where they end.
  // Explode can replace the geometry, so read it from the mesh every time.
  mesh.geometry.setDrawRange(0, lod.start)
  mesh.onBeforeRender = (renderer, _scene, camera) => {
    const cellPixels = LOD_CELL_SIZE / metresPerPixel(renderer, camera, mesh, mesh.geometry.boundingBox!)
    if (cellPixels < LOD_MAX_CELL_PIXELS) mesh.geometry.setDrawRange(lod.start, lod.count)
  }
  mesh.onAfterRender = () => { mesh.geometry.setDrawRange(0, lod.start) }
}
