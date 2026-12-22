import { BufferGeometry, DoubleSide, Matrix4, Mesh, MeshBasicMaterial, Ray, Raycaster, Sphere, Vector3, type Intersection, type Plane } from 'three'
import type { LoadedIfc } from '../types'
import type { ViewerRenderGroup, ViewerRenderResources, ViewerStaticChunkGroup } from './batched-mesh-groups'

/** Minimum instance count before building a flat BVH (smaller scenes raycast in <1 ms directly). */
export const BVH_INSTANCE_THRESHOLD = 2_000
const LEAF_MAX = 8
const MAX_STACK = 128

export type BvhPickHit = {
  distance: number
  point: Vector3
  expressID: number
  seeThrough: boolean
}

type StaticPickBvh = {
  /** 6 floats per node: minX, minY, minZ, maxX, maxY, maxZ (world space). */
  nodeBounds: Float32Array
  /** >= 0: left child node index; < 0: leaf start index encoded as -(start + 1). */
  nodeLeft: Int32Array
  /** Internal: right child node index; Leaf: item count. */
  nodeRight: Int32Array
  /** Ordered indices into the parallel item arrays below. */
  itemOrder: Int32Array
  /** 6 floats per item: world AABB minX..maxZ. */
  itemBounds: Float32Array
  /** Parallel per-item static group index in `resources.groups`. */
  itemGroupIndex: Int32Array
  /** Parallel per-item slot index in `group.sourceInstanceIndices`. */
  itemSlotIndex: Int32Array
  /** Parallel per-item expressID (Float64 preserves full 53-bit JS integer precision). */
  itemExpressID: Float64Array
  /** Per-group cached inverse matrixWorld for fast ray transformation into chunk-local space. */
  groupInvMatrices: (Matrix4 | null)[]
  /** Number of groups when built (invalidates if streaming appended more groups). */
  groupCount: number
  /** Static chunk matrix revision when groupInvMatrices were computed (refreshes after Explode promotion). */
  staticMatrixRevision: number
}

const bvhCache = new WeakMap<ViewerRenderResources, StaticPickBvh>()

function buildStaticPickBvh(model: LoadedIfc): StaticPickBvh | null {
  const resources = model.renderResources
  const groups = resources.groups
  const instances = model.instances
  if (instances.length < BVH_INSTANCE_THRESHOLD) return null

  // Map instanceIndex -> ViewerInstance world AABB.
  const maxInstIdx = instances.reduce((m, item) => Math.max(m, item.instanceIndex), -1)
  if (maxInstIdx < 0) return null
  const instAabb = new Float32Array((maxInstIdx + 1) * 6)
  const instHasAabb = new Uint8Array(maxInstIdx + 1)
  const instExpress = new Float64Array(maxInstIdx + 1)
  for (let i = 0; i < instances.length; i++) {
    const item = instances[i]!
    const idx = item.instanceIndex
    if (idx < 0 || idx > maxInstIdx) continue
    const o = idx * 6
    instAabb[o] = item.minX
    instAabb[o + 1] = item.minElevation
    instAabb[o + 2] = item.minZ
    instAabb[o + 3] = item.maxX
    instAabb[o + 4] = item.maxElevation
    instAabb[o + 5] = item.maxZ
    instHasAabb[idx] = 1
    instExpress[idx] = item.expressID
  }

  let count = 0
  for (let g = 0; g < groups.length; g++) {
    const group = groups[g]!
    if (group.kind === 'static') count += group.sourceInstanceIndices.length
  }
  if (count === 0) return null

  const itemBounds = new Float32Array(count * 6)
  const itemGroupIndex = new Int32Array(count)
  const itemSlotIndex = new Int32Array(count)
  const itemExpressID = new Float64Array(count)
  const itemOrder = new Int32Array(count)
  const groupInvMatrices: (Matrix4 | null)[] = new Array(groups.length).fill(null)

  let cursor = 0
  for (let g = 0; g < groups.length; g++) {
    const group = groups[g]!
    if (group.kind !== 'static') continue
    groupInvMatrices[g] = group.mesh.matrixWorld.clone().invert()
    // Conservatively pad world item bounds by the chunk's tile-local half-step quantization error
    // transformed by the root matrix (preserved even after Float32 promotion so dequantized vertices
    // never protrude outside their BVH AABB).
    let padX = 0, padY = 0, padZ = 0
    if (group.quantHalfStep !== undefined) {
      const rw = resources.group.matrixWorld.elements
      const hx = group.quantHalfStep[0], hy = group.quantHalfStep[1], hz = group.quantHalfStep[2]
      padX = Math.abs(rw[0]!) * hx + Math.abs(rw[4]!) * hy + Math.abs(rw[8]!) * hz + 1e-5
      padY = Math.abs(rw[1]!) * hx + Math.abs(rw[5]!) * hy + Math.abs(rw[9]!) * hz + 1e-5
      padZ = Math.abs(rw[2]!) * hx + Math.abs(rw[6]!) * hy + Math.abs(rw[10]!) * hz + 1e-5
    }
    const src = group.sourceInstanceIndices
    for (let slot = 0; slot < src.length; slot++) {
      const instIdx = src[slot]!
      if (instIdx < 0 || instIdx > maxInstIdx || instHasAabb[instIdx] === 0) continue
      const bo = instIdx * 6
      const dst = cursor * 6
      itemBounds[dst] = instAabb[bo]! - padX
      itemBounds[dst + 1] = instAabb[bo + 1]! - padY
      itemBounds[dst + 2] = instAabb[bo + 2]! - padZ
      itemBounds[dst + 3] = instAabb[bo + 3]! + padX
      itemBounds[dst + 4] = instAabb[bo + 4]! + padY
      itemBounds[dst + 5] = instAabb[bo + 5]! + padZ
      itemGroupIndex[cursor] = g
      itemSlotIndex[cursor] = slot
      itemExpressID[cursor] = instExpress[instIdx]!
      itemOrder[cursor] = cursor
      cursor++
    }
  }
  if (cursor === 0) return null

  // Precompute centroids once for fast midpoint partitioning.
  const centroids = new Float32Array(cursor * 3)
  for (let i = 0; i < cursor; i++) {
    const o = i * 6
    const c = i * 3
    centroids[c] = (itemBounds[o]! + itemBounds[o + 3]!) * 0.5
    centroids[c + 1] = (itemBounds[o + 1]! + itemBounds[o + 4]!) * 0.5
    centroids[c + 2] = (itemBounds[o + 2]! + itemBounds[o + 5]!) * 0.5
  }

  const maxNodes = Math.max(2, cursor * 2)
  const nodeBounds = new Float32Array(maxNodes * 6)
  const nodeLeft = new Int32Array(maxNodes)
  const nodeRight = new Int32Array(maxNodes)
  let nodeCount = 0

  const buildNode = (start: number, len: number): number => {
    const nodeIdx = nodeCount++
    let minX = Infinity, minY = Infinity, minZ = Infinity
    let maxX = -Infinity, maxY = -Infinity, maxZ = -Infinity
    let cMinX = Infinity, cMinY = Infinity, cMinZ = Infinity
    let cMaxX = -Infinity, cMaxY = -Infinity, cMaxZ = -Infinity

    for (let i = start; i < start + len; i++) {
      const id = itemOrder[i]!
      const o = id * 6
      const x0 = itemBounds[o]!, y0 = itemBounds[o + 1]!, z0 = itemBounds[o + 2]!
      const x1 = itemBounds[o + 3]!, y1 = itemBounds[o + 4]!, z1 = itemBounds[o + 5]!
      if (x0 < minX) minX = x0; if (y0 < minY) minY = y0; if (z0 < minZ) minZ = z0
      if (x1 > maxX) maxX = x1; if (y1 > maxY) maxY = y1; if (z1 > maxZ) maxZ = z1
      const c = id * 3
      const cx = centroids[c]!, cy = centroids[c + 1]!, cz = centroids[c + 2]!
      if (cx < cMinX) cMinX = cx; if (cy < cMinY) cMinY = cy; if (cz < cMinZ) cMinZ = cz
      if (cx > cMaxX) cMaxX = cx; if (cy > cMaxY) cMaxY = cy; if (cz > cMaxZ) cMaxZ = cz
    }

    const no = nodeIdx * 6
    nodeBounds[no] = minX; nodeBounds[no + 1] = minY; nodeBounds[no + 2] = minZ
    nodeBounds[no + 3] = maxX; nodeBounds[no + 4] = maxY; nodeBounds[no + 5] = maxZ

    if (len <= LEAF_MAX) {
      nodeLeft[nodeIdx] = -(start + 1)
      nodeRight[nodeIdx] = len
      return nodeIdx
    }

    const sx = cMaxX - cMinX, sy = cMaxY - cMinY, sz = cMaxZ - cMinZ
    let axis = 0
    if (sy > sx && sy >= sz) axis = 1
    else if (sz > sx && sz > sy) axis = 2

    const span = axis === 0 ? sx : axis === 1 ? sy : sz
    let mid = start + (len >> 1)
    if (span > 1e-6) {
      const split = (axis === 0 ? cMinX + cMaxX : axis === 1 ? cMinY + cMaxY : cMinZ + cMaxZ) * 0.5
      let i = start
      let j = start + len - 1
      while (i <= j) {
        if (centroids[itemOrder[i]! * 3 + axis]! < split) {
          i++
        } else {
          const tmp = itemOrder[i]!
          itemOrder[i] = itemOrder[j]!
          itemOrder[j] = tmp
          j--
        }
      }
      if (i > start && i < start + len) mid = i
    }

    const leftLen = mid - start
    const leftChild = buildNode(start, leftLen)
    const rightChild = buildNode(mid, len - leftLen)
    nodeLeft[nodeIdx] = leftChild
    nodeRight[nodeIdx] = rightChild
    return nodeIdx
  }

  buildNode(0, cursor)

  const bvh: StaticPickBvh = {
    nodeBounds: nodeBounds.subarray(0, nodeCount * 6),
    nodeLeft: nodeLeft.subarray(0, nodeCount),
    nodeRight: nodeRight.subarray(0, nodeCount),
    itemOrder: itemOrder.subarray(0, cursor),
    itemBounds,
    itemGroupIndex,
    itemSlotIndex,
    itemExpressID,
    groupInvMatrices,
    groupCount: groups.length,
    staticMatrixRevision: resources.staticMatrixRevision,
  }
  bvhCache.set(resources, bvh)
  return bvh
}

function rayBoxDistance(
  ox: number, oy: number, oz: number,
  invX: number, invY: number, invZ: number,
  bounds: Float32Array | Float64Array, offset: number,
  maxDist: number,
): number {
  const tx1 = (bounds[offset]! - ox) * invX
  const tx2 = (bounds[offset + 3]! - ox) * invX
  let tmin = tx1 < tx2 ? tx1 : tx2
  let tmax = tx1 > tx2 ? tx1 : tx2

  const ty1 = (bounds[offset + 1]! - oy) * invY
  const ty2 = (bounds[offset + 4]! - oy) * invY
  const tyMin = ty1 < ty2 ? ty1 : ty2
  const tyMax = ty1 > ty2 ? ty1 : ty2
  if (tyMin > tmin) tmin = tyMin
  if (tyMax < tmax) tmax = tyMax

  const tz1 = (bounds[offset + 2]! - oz) * invZ
  const tz2 = (bounds[offset + 5]! - oz) * invZ
  const tzMin = tz1 < tz2 ? tz1 : tz2
  const tzMax = tz1 > tz2 ? tz1 : tz2
  if (tzMin > tmin) tmin = tzMin
  if (tzMax < tmax) tmax = tzMax

  if (tmax < 0 || tmin > tmax || tmin >= maxDist) return Infinity
  return tmin < 0 ? 0 : tmin
}

const EPSILON = 1e-8
const scratchLocalRay = new Ray()
const scratchHitLocal = new Vector3()
const scratchHitWorld = new Vector3()

function intersectStaticSlotTriangles(
  group: ViewerStaticChunkGroup,
  slot: number,
  invMatrix: Matrix4,
  worldRay: Ray,
  minDist: number,
  maxDist: number,
  clipping: boolean,
  clippingPlanes: readonly Plane[],
  outPoint: Vector3,
): number {
  const posAttr = group.mesh.geometry.getAttribute('position')
  const idxAttr = group.mesh.geometry.getIndex()
  if (!posAttr || !idxAttr) return Infinity
  const pos = posAttr.array as Float32Array | Uint16Array
  const idx = idxAttr.array as Uint16Array | Uint32Array
  const iStart = group.slotIndexStarts[slot] ?? 0
  const iEnd = iStart + (group.slotIndexCounts[slot] ?? 0)
  if (iEnd <= iStart) return Infinity

  scratchLocalRay.copy(worldRay).applyMatrix4(invMatrix)
  const roxNorm = scratchLocalRay.origin.x
  const royNorm = scratchLocalRay.origin.y
  const rozNorm = scratchLocalRay.origin.z
  const rdxNorm = scratchLocalRay.direction.x
  const rdyNorm = scratchLocalRay.direction.y
  const rdzNorm = scratchLocalRay.direction.z
  // When positions are normalized Uint16 [0..1], scale both the ray and vertex coordinates by
  // quantScale into physical metres so Möller-Trumbore's EPSILON stays scale-invariant for tiny triangles.
  const qScale = posAttr.normalized ? group.quantScale : undefined
  const scaleX = qScale !== undefined ? qScale[0] : 1
  const scaleY = qScale !== undefined ? qScale[1] : 1
  const scaleZ = qScale !== undefined ? qScale[2] : 1
  const posScaleX = posAttr.normalized ? scaleX / 65535 : 1
  const posScaleY = posAttr.normalized ? scaleY / 65535 : 1
  const posScaleZ = posAttr.normalized ? scaleZ / 65535 : 1
  const rox = roxNorm * scaleX
  const roy = royNorm * scaleY
  const roz = rozNorm * scaleZ
  // Renormalize physical-space direction after scaling by quantScale (Ray.applyMatrix4 normalized
  // the non-uniformly scaled local direction, which shrinks components along wide axes when another axis is tiny).
  let rdx = rdxNorm * scaleX
  let rdy = rdyNorm * scaleY
  let rdz = rdzNorm * scaleZ
  const rdLen = Math.hypot(rdx, rdy, rdz)
  if (rdLen <= 1e-12) return Infinity
  const invRdLen = 1 / rdLen
  rdx *= invRdLen
  rdy *= invRdLen
  rdz *= invRdLen
  const mw = group.mesh.matrixWorld

  let bestT = maxDist
  for (let i = iStart; i < iEnd; i += 3) {
    const ia = idx[i]! * 3
    const ib = idx[i + 1]! * 3
    const ic = idx[i + 2]! * 3
    if (ia === ib || ib === ic || ia === ic) continue

    const ax = pos[ia]! * posScaleX, ay = pos[ia + 1]! * posScaleY, az = pos[ia + 2]! * posScaleZ
    const e1x = pos[ib]! * posScaleX - ax, e1y = pos[ib + 1]! * posScaleY - ay, e1z = pos[ib + 2]! * posScaleZ - az
    const e2x = pos[ic]! * posScaleX - ax, e2y = pos[ic + 1]! * posScaleY - ay, e2z = pos[ic + 2]! * posScaleZ - az

    const px = rdy * e2z - rdz * e2y
    const py = rdz * e2x - rdx * e2z
    const pz = rdx * e2y - rdy * e2x
    const det = e1x * px + e1y * py + e1z * pz
    if (det > -EPSILON && det < EPSILON) continue

    const invDet = 1 / det
    const tx = rox - ax, ty = roy - ay, tz = roz - az
    const u = (tx * px + ty * py + tz * pz) * invDet
    if (u < 0 || u > 1) continue

    const qx = ty * e1z - tz * e1y
    const qy = tz * e1x - tx * e1z
    const qz = tx * e1y - ty * e1x
    const v = (rdx * qx + rdy * qy + rdz * qz) * invDet
    if (v < 0 || u + v > 1) continue

    const tLocal = (e2x * qx + e2y * qy + e2z * qz) * invDet
    if (tLocal < 0) continue

    const tNorm = tLocal * invRdLen
    scratchHitLocal.set(roxNorm + rdxNorm * tNorm, royNorm + rdyNorm * tNorm, rozNorm + rdzNorm * tNorm)
    scratchHitWorld.copy(scratchHitLocal).applyMatrix4(mw)
    const dist = worldRay.origin.distanceTo(scratchHitWorld)
    if (dist < minDist || dist >= bestT) continue
    if (clipping && !clippingPlanes.every(plane => plane.distanceToPoint(scratchHitWorld) >= 0)) continue

    bestT = dist
    outPoint.copy(scratchHitWorld)
  }

  return bestT
}

/**
 * Pick the nearest static-chunk instance along `worldRay` using a flat midpoint BVH.
 * Returns `null` if no static chunk is hit; returns `undefined` if BVH is not applicable
 * (small model, non-static groups, or exploded storeys) so caller can use Three.js raycaster.
 */
export function pickStaticChunksWithBvh(
  model: LoadedIfc,
  worldRay: Ray,
  clipping: boolean,
  clippingPlanes: readonly Plane[],
  hasVerticalOffsets: boolean,
  near = 0,
  far = Infinity,
): { solid: BvhPickHit | null; veiled: BvhPickHit | null } | undefined {
  if (hasVerticalOffsets || model.streaming || model.renderResources.disposed) return undefined
  const resources = model.renderResources
  let bvh = bvhCache.get(resources)
  if (bvh === undefined || bvh.groupCount !== resources.groups.length) {
    const built = buildStaticPickBvh(model)
    if (built === null) return undefined
    bvh = built
  } else if (bvh.staticMatrixRevision !== resources.staticMatrixRevision) {
    // Refresh cached inverse world matrices after lazy Float32 chunk promotion (e.g. Explode -> Collapse).
    for (let g = 0; g < resources.groups.length; g++) {
      const group = resources.groups[g]!
      bvh.groupInvMatrices[g] = group.kind === 'static' ? group.mesh.matrixWorld.clone().invert() : null
    }
    bvh.staticMatrixRevision = resources.staticMatrixRevision
  }

  const ox = worldRay.origin.x, oy = worldRay.origin.y, oz = worldRay.origin.z
  const invX = Math.abs(worldRay.direction.x) > 1e-12 ? 1 / worldRay.direction.x : 1e12
  const invY = Math.abs(worldRay.direction.y) > 1e-12 ? 1 / worldRay.direction.y : 1e12
  const invZ = Math.abs(worldRay.direction.z) > 1e-12 ? 1 / worldRay.direction.z : 1e12

  const { nodeBounds, nodeLeft, nodeRight, itemOrder, itemBounds, itemGroupIndex, itemSlotIndex, itemExpressID, groupInvMatrices } = bvh
  const groups = resources.groups
  if (rayBoxDistance(ox, oy, oz, invX, invY, invZ, nodeBounds, 0, far) === Infinity) {
    return { solid: null, veiled: null }
  }

  const stack = new Int32Array(MAX_STACK)
  let top = 0
  stack[top++] = 0

  let bestSolidDist = far
  let bestSolid: BvhPickHit | null = null
  let bestVeiledDist = far
  let bestVeiled: BvhPickHit | null = null
  const hitPoint = new Vector3()

  while (top > 0) {
    const nodeIdx = stack[--top]!
    const left = nodeLeft[nodeIdx]!
    if (left < 0) {
      const start = -(left + 1)
      const count = nodeRight[nodeIdx]!
      for (let i = start; i < start + count; i++) {
        const itemId = itemOrder[i]!
        const aabbDist = rayBoxDistance(ox, oy, oz, invX, invY, invZ, itemBounds, itemId * 6, bestSolidDist)
        if (aabbDist >= bestSolidDist) continue
        const g = itemGroupIndex[itemId]!
        const group = groups[g]
        if (group?.kind !== 'static') continue
        const slot = itemSlotIndex[itemId]!
        if (group.visibility[slot] === 0) continue
        const invMat = groupInvMatrices[g]
        if (!invMat) continue

        const expressID = itemExpressID[itemId]!
        const seeThrough = resources.isSeeThrough(expressID, group.mesh)
        const maxTestDist = seeThrough ? Math.min(bestSolidDist, bestVeiledDist) : bestSolidDist
        if (aabbDist >= maxTestDist) continue

        const dist = intersectStaticSlotTriangles(
          group,
          slot,
          invMat,
          worldRay,
          near,
          maxTestDist,
          clipping,
          clippingPlanes,
          hitPoint,
        )
        if (dist >= maxTestDist) continue

        if (seeThrough) {
          bestVeiledDist = dist
          bestVeiled = { distance: dist, point: hitPoint.clone(), expressID, seeThrough: true }
        } else {
          bestSolidDist = dist
          bestSolid = { distance: dist, point: hitPoint.clone(), expressID, seeThrough: false }
        }
      }
    } else {
      const right = nodeRight[nodeIdx]!
      const dL = rayBoxDistance(ox, oy, oz, invX, invY, invZ, nodeBounds, left * 6, bestSolidDist)
      const dR = rayBoxDistance(ox, oy, oz, invX, invY, invZ, nodeBounds, right * 6, bestSolidDist)
      if (dL < bestSolidDist && dR < bestSolidDist) {
        // Push farther child first so nearer child pops first for aggressive pruning.
        if (dL < dR) {
          if (top + 2 <= MAX_STACK) { stack[top++] = right; stack[top++] = left }
        } else {
          if (top + 2 <= MAX_STACK) { stack[top++] = left; stack[top++] = right }
        }
      } else if (dL < bestSolidDist) {
        if (top + 1 <= MAX_STACK) stack[top++] = left
      } else if (dR < bestSolidDist) {
        if (top + 1 <= MAX_STACK) stack[top++] = right
      }
    }
  }

  return { solid: bestSolid, veiled: bestVeiled }
}

const slotPicker = new Mesh(new BufferGeometry(), new MeshBasicMaterial({ side: DoubleSide }))
// Mesh.raycast must not measure the shared attributes; the box test already chose the slot.
slotPicker.geometry.boundingSphere = new Sphere(undefined, Infinity)
const slotMatrix = new Matrix4()

/** Three's exact raycast of one drawn slot, on the live mesh's own vertices and matrices. */
function raycastSlot(group: ViewerRenderGroup, slot: number, raycaster: Raycaster, hits: Intersection[]) {
  const { mesh } = group
  const { geometry } = slotPicker
  geometry.index = mesh.geometry.index
  geometry.attributes = mesh.geometry.attributes
  let start = 0, count = Infinity
  slotPicker.matrixWorld.copy(mesh.matrixWorld)
  if (group.kind === 'static') {
    start = group.slotIndexStarts[slot]!
    count = group.slotIndexCounts[slot]!
  } else if (group.kind !== 'fallback') {
    group.mesh.getMatrixAt(slot, slotMatrix)
    slotPicker.matrixWorld.multiply(slotMatrix)
    if (group.kind === 'batched') ({ start, count } = group.mesh.getGeometryRangeAt(group.mesh.getGeometryIdAt(slot))!)
  }
  geometry.setDrawRange(start, count)
  slotPicker.raycast(raycaster, hits)
  geometry.index = null
  geometry.attributes = {}
}

/**
 * Pick one element of a model that is still streaming. Works only from what the live scene already
 * holds and keeps nothing: every drawn instance's box against the ray, then triangles nearest first.
 * O(drawn instances) per call, so for clicks, not hover. Same result as {@link pickStaticChunksWithBvh}.
 */
export function pickStreamingModel(
  model: LoadedIfc,
  worldRay: Ray,
  clipping: boolean,
  clippingPlanes: readonly Plane[],
  hasVerticalOffsets = false,
  near = 0,
  far = Infinity,
): { solid: BvhPickHit | null; veiled: BvhPickHit | null } | undefined {
  const resources = model.renderResources
  const renderData = model.sceneRenderData
  const bounds = renderData?.geometries.bounds
  if (hasVerticalOffsets || resources.disposed || !renderData || !bounds) return undefined
  const { geometryIndices, matrices: source } = renderData.instances
  const matrices = resources.worldMatrices
  const rootScale = resources.rootMatrix.getMaxScaleOnAxis()
  const { origin, direction } = worldRay
  const invX = Math.abs(direction.x) > 1e-12 ? 1 / direction.x : 1e12
  const invY = Math.abs(direction.y) > 1e-12 ? 1 / direction.y : 1e12
  const invZ = Math.abs(direction.z) > 1e-12 ? 1 / direction.z : 1e12

  const candidates: { distance: number; group: ViewerRenderGroup; slot: number }[] = []
  const box = new Float64Array(6)
  const test = (instance: number, group: ViewerRenderGroup, slot: number, quantized: number) => {
    const m = instance * 16, b = geometryIndices[instance]! * 6
    const cx = (bounds[b]! + bounds[b + 3]!) / 2, cy = (bounds[b + 1]! + bounds[b + 4]!) / 2, cz = (bounds[b + 2]! + bounds[b + 5]!) / 2
    const hx = bounds[b + 3]! - cx, hy = bounds[b + 4]! - cy, hz = bounds[b + 5]! - cz
    // Drawn vertices may lie off the source box by quantization and by Float32 rounding, before and after the root moves them.
    const moved = Math.abs(source[m + 12]!) + Math.abs(source[m + 13]!) + Math.abs(source[m + 14]!)
    for (let axis = 0; axis < 3; axis++) {
      const x = matrices[m + axis]!, y = matrices[m + 4 + axis]!, z = matrices[m + 8 + axis]!, t = matrices[m + 12 + axis]!
      const centre = x * cx + y * cy + z * cz + t
      const half = Math.abs(x) * hx + Math.abs(y) * hy + Math.abs(z) * hz
      const pad = quantized + 1e-5 + 5e-7 * (Math.abs(x * cx) + Math.abs(y * cy) + Math.abs(z * cz) + Math.abs(t) + half + moved)
      box[axis] = centre - half - pad
      box[axis + 3] = centre + half + pad
    }
    const distance = rayBoxDistance(origin.x, origin.y, origin.z, invX, invY, invZ, box, 0, far)
    if (distance < far) candidates.push({ distance, group, slot })
  }
  for (const group of resources.groups) {
    if (group.kind === 'fallback') {
      if (group.visible) test(group.instanceIndex, group, 0, 0)
    } else if (group.kind === 'instanced') {
      group.drawnInstanceIndices.forEach((instance, slot) => test(instance, group, slot, 0))
    } else {
      const source = group.sourceInstanceIndices
      const quantized = group.kind === 'static' && group.quantHalfStep ? Math.hypot(...group.quantHalfStep) * rootScale : 0
      for (let slot = 0; slot < source.length; slot++) if (group.visibility[slot] !== 0) test(source[slot]!, group, slot, quantized)
    }
  }
  candidates.sort((a, b) => a.distance - b.distance)

  let solid: BvhPickHit | null = null
  let veiled: BvhPickHit | null = null
  const raycaster = new Raycaster(origin, direction, near, far)
  const hits: Intersection[] = []
  for (const { distance, group, slot } of candidates) {
    if (solid && distance >= solid.distance) break
    hits.length = 0
    raycastSlot(group, slot, raycaster, hits)
    if (!hits.length) continue
    const expressID = resources.getExpressID(group.mesh, slot)!
    const seeThrough = resources.isSeeThrough(expressID, group.mesh)
    for (const hit of hits) {
      if (clipping && !clippingPlanes.every(plane => plane.distanceToPoint(hit.point) >= 0)) continue
      const best: BvhPickHit | null = seeThrough ? veiled : solid
      if (best && hit.distance >= best.distance) continue
      const next = { distance: hit.distance, point: hit.point, expressID, seeThrough }
      if (seeThrough) veiled = next
      else solid = next
    }
  }
  return { solid, veiled }
}
