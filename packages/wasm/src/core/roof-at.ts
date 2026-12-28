import { copyArray, editEntityId } from '../abi/edit-values.js'
import { INSTANCE_FLAG_HIDDEN } from '../abi/constants.js'
import { IfcInvalidArgumentError, IfcInvalidStateError } from '../errors.js'
import { resolveLengthScale } from '../snapshot/grid-axes.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { IfcModel } from './model.types.js'
import type { IfcPoint3 } from './coordinates.js'

export interface IfcRoofAtInput {
  /** An IfcRoof (including its component slabs) or a single IfcSlab. */
  roofId: bigint | number
  /** Absolute engineering XY in project length units. */
  points: readonly (readonly [number, number])[]
}

export interface IfcRoofGeometryInput {
  /** One preparation or synchronous batches from the same revision. */
  renderData: IfcRenderData | Iterable<IfcRenderData>
  /** Explicit allowlist of roof and slab bodies, excluding opening products. */
  productIds: readonly (bigint | number)[]
  points: IfcRoofAtInput['points']
  /** Metres per input and output unit. Defaults to 1 (metres). */
  metresPerUnit?: number
}

export interface IfcRoofHit {
  /** Highest and lowest intersection of the winning product, in project units. */
  top: number
  underside: number
  /** Express ID of the slab, or the roof itself for an IfcRoof body. */
  slabId: bigint
}

function roofProducts(model: IfcModel, id: bigint): bigint[] {
  const entities = model.getEntities()
  const type = entities.get(id)?.getTypeName().toUpperCase()
  const isSlab = (name?: string) => name === 'IFCSLAB' || name === 'IFCSLABSTANDARDCASE' || name === 'IFCSLABELEMENTEDCASE'
  if (isSlab(type)) return [id]
  if (type !== 'IFCROOF') throw new IfcInvalidArgumentError('roofId must identify an IfcRoof or IfcSlab')
  const ids = new Set([id])
  for (const relation of entities.byType('IFCRELAGGREGATES')) {
    const parent = relation.get('RelatingObject')
    if (parent.kind !== 'ref' || parent.expressID !== id) continue
    const children = relation.get('RelatedObjects')
    if (children.kind !== 'list') continue
    for (const child of children.values) {
      if (child.kind === 'ref' && isSlab(entities.get(child.expressID)?.getTypeName().toUpperCase())) ids.add(child.expressID)
    }
  }
  return [...ids]
}

export function roofAt(model: IfcModel, { roofId, points }: IfcRoofAtInput): (IfcRoofHit | null)[] {
  const id = editEntityId(roofId)
  const samples = copyPoints(points)
  const products = roofProducts(model, id)
  if (!samples.length) return []
  const scale = resolveLengthScale(model)
  const { renderData } = model.prepareEditedGeometry({
    expressIDs: products, subtractOpenings: true, includeNormals: false, includeBounds: false,
  })
  return sample([renderData], new Set(products), samples, scale)
}

/** Sample already-cut roof geometry without needing a live model or authoring history. */
export function roofAtGeometry({
  renderData, productIds, points, metresPerUnit = 1,
}: IfcRoofGeometryInput): (IfcRoofHit | null)[] {
  if (!Number.isFinite(metresPerUnit) || metresPerUnit <= 0) {
    throw new IfcInvalidArgumentError('metresPerUnit must be positive and finite')
  }
  return sample(Symbol.iterator in renderData ? renderData : [renderData],
    new Set(copyArray(productIds, editEntityId)), copyPoints(points), metresPerUnit)
}

interface Sample {
  x: number
  y: number
  hits: Map<bigint, ProductHit>
}

interface ProductHit {
  slabId: bigint
  top: Height
  underside: number
  exact: boolean
}

interface Height {
  z: number
  error: number
  p: IfcPoint3
  q: IfcPoint3
  r?: IfcPoint3
}

function copyPoints(points: IfcRoofAtInput['points']): Sample[] {
  return copyArray(points, point => {
    const x = point?.[0], y = point?.[1]
    if (point?.length !== 2 || !Number.isFinite(x) || !Number.isFinite(y)) {
      throw new IfcInvalidArgumentError('roofAt requires finite XY pairs')
    }
    return { x, y, hits: new Map() }
  })
}

// A micrometre in engineering space accommodates float32 seams at eaves and ridges.
const tolerance = 1e-6

function sample(batches: Iterable<IfcRenderData>, products: Set<bigint>, points: Sample[], scale: number) {
  for (const p of points) {
    p.x *= scale
    p.y *= scale
  }
  // Index the queries, not the mesh. Each triangle visits only its X interval.
  const sorted = points.slice().sort((a, b) => a.x - b.x)
  for (const data of batches) {
    // Even an empty scene has a 16-value transform in the shared borrowed buffer.
    if (!data.worldFromModel.length) throw new IfcInvalidStateError('render data is detached')
    const { instances, entities, geometries } = data
    for (let i = 0; i < instances.count; i++) {
      const id = entities.expressIDs[instances.entityIndices[i]!]!
      if (!products.has(id) || (instances.flags[i]! & INSTANCE_FLAG_HIDDEN)) continue
      const g = instances.geometryIndices[i]!
      const vertices = data.vertexChunks[geometries.vertexChunkIndices[g]!]!
      const indices = data.indexChunks[geometries.indexChunkIndices[g]!]!
      const m = instances.matrices, base = 16 * i, w = data.worldFromModel
      // Indices already address the chunk. worldFromModel includes modelOrigin.
      const vertex = (j: number): IfcPoint3 => {
        const k = indices[j]! * data.vertexStride
        const x = vertices[k]!, y = vertices[k + 1]!, z = vertices[k + 2]!
        const a = m[base]! * x + m[base + 4]! * y + m[base + 8]! * z + m[base + 12]!
        const b = m[base + 1]! * x + m[base + 5]! * y + m[base + 9]! * z + m[base + 13]!
        const c = m[base + 2]! * x + m[base + 6]! * y + m[base + 10]! * z + m[base + 14]!
        return [
          w[0]! * a + w[4]! * b + w[8]! * c + w[12]!,
          w[1]! * a + w[5]! * b + w[9]! * c + w[13]!,
          w[2]! * a + w[6]! * b + w[10]! * c + w[14]!,
        ]
      }
      const start = geometries.indexOffsets[g]!, end = start + geometries.indexCounts[g]!
      for (let j = start; j < end; j += 3) triangle(sorted, id, vertex(j), vertex(j + 1), vertex(j + 2))
    }
  }
  return points.map(point => {
    let highest: Height | undefined
    for (const { top } of point.hits.values()) {
      if (!highest || above(point, top, highest, 0)) highest = top
    }
    if (!highest) return null
    let winner: ProductHit | undefined
    for (const hit of point.hits.values()) {
      if ((!winner || hit.slabId < winner.slabId) && !above(point, highest, hit.top, tolerance)) winner = hit
    }
    return winner ? { slabId: winner.slabId, top: winner.top.z / scale, underside: winner.underside / scale } : null
  })
}

// The error estimate selects the arithmetic only. It never expands the tie.
function above(point: Sample, a: Height, b: Height, gap: number) {
  if (a === b) return false
  const delta = a.z - b.z
  if (Math.abs(delta - gap) > a.error + b.error + 4 * Number.EPSILON * gap) return delta > gap
  const [az, ad] = exactHeight(point, a), [bz, bd] = exactHeight(point, b)
  return az * bd - bz * ad > binary64Units(gap) * ad * bd
}

// Keep the height in binary64 units as a fraction with positive denominator.
// Use the original triangle or the finite edge chosen by the snap.
function exactHeight({ x, y }: Sample, { p, q, r }: Height): [bigint, bigint] {
  const z = binary64Units(p[2])
  if (p[2] === q[2] && (!r || p[2] === r[2])) return [z, 1n]
  const ax = binary64Units(p[0]), ay = binary64Units(p[1])
  const dx = binary64Units(q[0]) - ax, dy = binary64Units(q[1]) - ay
  const px = binary64Units(x) - ax, py = binary64Units(y) - ay
  const dz = binary64Units(q[2]) - z
  if (!r) {
    const length = dx * dx + dy * dy
    const dot = px * dx + py * dy
    if (dot <= 0n) return [z, 1n]
    if (dot >= length) return [z + dz, 1n]
    return [z * length + dz * dot, length]
  }
  const vx = binary64Units(r[0]) - ax, vy = binary64Units(r[1]) - ay
  const det = dx * vy - dy * vx
  const numerator = z * det + dz * (px * vy - py * vx) + (binary64Units(r[2]) - z) * (dx * py - dy * px)
  return det < 0n ? [-numerator, -det] : [numerator, det]
}

// Outside a triangle, clamping barycentric weights can move the sample far
// along a narrow face. Measure XY distance to the finite edges instead.
function nearestEdgeHeight(x: number, y: number, p: IfcPoint3, q: IfcPoint3, r: IfcPoint3, a: number, b: number, c: number) {
  let best = Infinity
  let height: Height | undefined
  function edge(start: IfcPoint3, end: IfcPoint3) {
    const dx = end[0] - start[0], dy = end[1] - start[1]
    const px = x - start[0], py = y - start[1]
    const t = Math.max(0, Math.min(1, (px * dx + py * dy) / (dx * dx + dy * dy)))
    const distanceSquared = (px - t * dx) ** 2 + (py - t * dy) ** 2
    if (distanceSquared > best) return
    // Projecting onto a long segment can cancel most of px or py.
    // Bound roundoff in local lengths, not relative to the tiny residual.
    const error = 32 * Number.EPSILON * Math.max(tolerance, Math.abs(px), Math.abs(py), Math.abs(dx), Math.abs(dy))
    if (distanceSquared > (tolerance + error) ** 2) return
    if (distanceSquared >= Math.max(0, tolerance - error) ** 2 && !withinEdgeTolerance(x, y, start, end)) return
    best = distanceSquared
    const z = t <= 0.5 ? start[2] + t * (end[2] - start[2]) : end[2] + (1 - t) * (start[2] - end[2])
    const zError = 32 * Number.EPSILON * Math.max(Math.abs(start[2]), Math.abs(end[2]))
      * (1 + Math.max(Math.abs(px), Math.abs(py)) / Math.max(Math.abs(dx), Math.abs(dy)))
    height = { z, error: zError, p: start, q: end }
  }
  // The closest point lies on at least one edge facing the outside sample.
  if (a < 0) edge(q, r)
  if (b < 0) edge(r, p)
  if (c < 0) edge(p, q)
  return height
}

// Every finite binary64 coordinate is an integer multiple of 2^-1074.
// Keep the original bits until after subtraction on the uncertain path.
const bits = new DataView(new ArrayBuffer(8))
function binary64Units(value: number): bigint {
  bits.setFloat64(0, value)
  const raw = bits.getBigUint64(0)
  const exponent = (raw >> 52n) & 0x7ffn
  const fraction = raw & ((1n << 52n) - 1n)
  const magnitude = exponent ? ((1n << 52n) | fraction) << (exponent - 1n) : fraction
  return value < 0 ? -magnitude : magnitude
}

const toleranceSquared = binary64Units(tolerance) ** 2n

function withinEdgeTolerance(x: number, y: number, start: IfcPoint3, end: IfcPoint3) {
  const ax = binary64Units(start[0]), ay = binary64Units(start[1])
  const dx = binary64Units(end[0]) - ax, dy = binary64Units(end[1]) - ay
  const px = binary64Units(x) - ax, py = binary64Units(y) - ay
  const dot = px * dx + py * dy
  if (dot <= 0n) return px * px + py * py <= toleranceSquared
  const lengthSquared = dx * dx + dy * dy
  if (dot >= lengthSquared) return (px - dx) ** 2n + (py - dy) ** 2n <= toleranceSquared
  // In the interior, compare squared perpendicular distances without division.
  const cross = px * dy - py * dx
  return cross * cross <= toleranceSquared * lengthSquared
}

function edgeWeight(ax: number, ay: number, bx: number, by: number, x: number, y: number, det: number) {
  const left = (ax - x) * (by - y), right = (ay - y) * (bx - x)
  const area = left - right
  // Only trust a sign outside the roundoff bound for the differences,
  // products and final subtraction. Axis-aligned edges often give two exact zeros.
  const bound = 4 * Number.EPSILON * (Math.abs(left) + Math.abs(right))
  if (Math.abs(area) > Math.max(bound, 4 * Number.MIN_VALUE)) {
    const weight = area / det
    if (weight !== 0) return weight
  }
  if ((ax === x || by === y) && (ay === y || bx === x)) return 0
  const px = binary64Units(x), py = binary64Units(y)
  const exact = (binary64Units(ax) - px) * (binary64Units(by) - py)
    - (binary64Units(ay) - py) * (binary64Units(bx) - px)
  if (exact === 0n) return 0
  // The determinant has two factors of 2^-1074. Remove an even number
  // of low bits before converting, then undo the scale in two steps.
  const magnitude = exact < 0n ? -exact : exact
  const shift = Math.max(0, Math.floor((magnitude.toString(2).length - 64) / 2))
  const scale = 2 ** (shift - 1074)
  const weight = Number(magnitude >> BigInt(2 * shift)) * scale / Math.abs(det) * scale
  const nonzero = weight || Number.MIN_VALUE // retain the exact side even on underflow
  return (exact < 0n) === (det < 0) ? nonzero : -nonzero
}

function triangle(points: Sample[], slabId: bigint, p: IfcPoint3, q: IfcPoint3, r: IfcPoint3) {
  const [ax, ay, az] = p, [bx, by, bz] = q, [cx, cy, cz] = r
  const ux = bx - ax, uy = by - ay, vx = cx - ax, vy = cy - ay
  const det = ux * vy - uy * vx
  // Translation into distant engineering coordinates can give a vertical
  // face a small spurious XY area. Bound roundoff in the edge differences.
  const magnitude = Math.max(Math.abs(ax), Math.abs(ay), Math.abs(bx), Math.abs(by), Math.abs(cx), Math.abs(cy))
  const extent = Math.max(Math.abs(ux), Math.abs(uy), Math.abs(vx), Math.abs(vy))
  if (Math.abs(det) <= 16 * Number.EPSILON * magnitude * extent) return
  // The area products are bounded by four times extent�. Allow for
  // cancellation in the weights and determinant, then the weighted sum.
  const error = 128 * Number.EPSILON * Math.max(Math.abs(az), Math.abs(bz), Math.abs(cz))
    * (1 + extent * extent / Math.abs(det))
  const minX = Math.min(ax, bx, cx) - tolerance, maxX = Math.max(ax, bx, cx) + tolerance
  const minY = Math.min(ay, by, cy) - tolerance, maxY = Math.max(ay, by, cy) + tolerance
  let lo = 0, hi = points.length
  while (lo < hi) {
    const mid = Math.floor((lo + hi) / 2)
    if (points[mid]!.x < minX) lo = mid + 1
    else hi = mid
  }
  for (let i = lo; i < points.length; i++) {
    const { x, y, hits } = points[i]!
    if (x > maxX) break
    if (y < minY || y > maxY) continue
    // Use the same two products for either orientation of a shared edge.
    // Computing one weight as 1 - b - c can lose a face on an exact rim.
    const a = edgeWeight(bx, by, cx, cy, x, y, det)
    const b = edgeWeight(cx, cy, ax, ay, x, y, det)
    const c = edgeWeight(ax, ay, bx, by, x, y, det)
    // A nearby edge is a fallback only if this product has no actual
    // intersection. Otherwise a snapped internal seam can change its extrema.
    const exact = a >= 0 && b >= 0 && c >= 0
    const hit = hits.get(slabId)
    if (!exact && hit?.exact) continue
    // Anchor at the largest weight so constant heights stay exact.
    let height: Height
    if (!exact) {
      const edge = nearestEdgeHeight(x, y, p, q, r, a, b, c)
      if (!edge) continue
      height = edge
    } else {
      let z: number
      if (a >= b && a >= c) z = az + (b * (bz - az) + c * (cz - az))
      else if (b >= c) z = bz + (a * (az - bz) + c * (cz - bz))
      else z = cz + (a * (az - cz) + b * (bz - cz))
      height = { z, error, p, q, r }
    }
    if (!hit || exact !== hit.exact) hits.set(slabId, { slabId, top: height, underside: height.z, exact })
    else {
      if (above(points[i]!, height, hit.top, 0)) hit.top = height
      hit.underside = Math.min(hit.underside, height.z)
    }
  }
}
