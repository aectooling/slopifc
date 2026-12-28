import { BatchedMesh, BufferGeometry, InstancedMesh, InterleavedBufferAttribute, Matrix4, Mesh, Ray, Vector3, type Intersection } from 'three'

export type MeasurementEdge = {
  start: Vector3
  end: Vector3
}

/** Structural subset of BufferAttribute / InterleavedBufferAttribute. */
export type PositionReader = {
  getX: (index: number) => number
  getY: (index: number) => number
  getZ: (index: number) => number
}

// Vertices within a 0.1 mm grid cell weld into one topological vertex, so
// tessellation seams do not split otherwise continuous edges.
const WELD_PRECISION = 1e4
// Two adjacent triangles this close to coplanar make an interior tessellation
// edge (e.g. a quad diagonal), which is meaningless as a building dimension.
const COPLANAR_NORMAL_DOT = 0.999
// Consecutive feature edges within ~0.6 degrees chain into one dimension line.
const COLLINEAR_DOT = 0.99995

function closestPointOnSegment(point: Vector3, start: Vector3, end: Vector3) {
  const direction = end.clone().sub(start)
  const lengthSquared = direction.lengthSq()
  if (lengthSquared === 0) return start.clone()
  const t = Math.max(0, Math.min(1, point.clone().sub(start).dot(direction) / lengthSquared))
  return start.clone().addScaledVector(direction, t)
}

/**
 * Extract the architectural feature edges of one indexed triangle range:
 * boundary edges plus creases between non-coplanar faces. Interior
 * tessellation edges are discarded and collinear runs are merged, so a wall
 * edge reports its full length rather than one triangle's segment.
 * Coordinates are in the geometry's local space.
 */
export function extractFeatureEdges(
  position: PositionReader,
  index: ArrayLike<number>,
  start: number,
  count: number,
  scale: readonly [number, number, number] = [1, 1, 1],
): MeasurementEdge[] {
  const sx = Math.abs(scale[0]) > 1e-12 ? Math.abs(scale[0]) : 1
  const sy = Math.abs(scale[1]) > 1e-12 ? Math.abs(scale[1]) : 1
  const sz = Math.abs(scale[2]) > 1e-12 ? Math.abs(scale[2]) : 1
  const vertexIds = new Map<string, number>()
  const localPoints: Vector3[] = []
  const points: Vector3[] = []
  const weld = (bufferIndex: number) => {
    const lx = position.getX(bufferIndex)
    const ly = position.getY(bufferIndex)
    const lz = position.getZ(bufferIndex)
    const x = lx * sx
    const y = ly * sy
    const z = lz * sz
    const key = `${Math.round(x * WELD_PRECISION)},${Math.round(y * WELD_PRECISION)},${Math.round(z * WELD_PRECISION)}`
    let id = vertexIds.get(key)
    if (id === undefined) {
      id = points.length
      vertexIds.set(key, id)
      localPoints.push(new Vector3(lx, ly, lz))
      points.push(new Vector3(x, y, z))
    }
    return id
  }

  const edgeFaces = new Map<string, { a: number, b: number, normals: Vector3[] }>()
  const ab = new Vector3()
  const ac = new Vector3()
  const triangleCount = Math.floor(count / 3)
  for (let triangle = 0; triangle < triangleCount; triangle++) {
    const offset = start + triangle * 3
    const a = weld(index[offset] ?? 0)
    const b = weld(index[offset + 1] ?? 0)
    const c = weld(index[offset + 2] ?? 0)
    if (a === b || b === c || c === a) continue
    ab.subVectors(points[b]!, points[a]!)
    ac.subVectors(points[c]!, points[a]!)
    const normal = new Vector3().crossVectors(ab, ac)
    if (normal.lengthSq() < 1e-12) continue
    normal.normalize()
    for (const [first, second] of [[a, b], [b, c], [c, a]] as const) {
      const key = first < second ? `${first}_${second}` : `${second}_${first}`
      const entry = edgeFaces.get(key)
      if (entry === undefined) edgeFaces.set(key, { a: first, b: second, normals: [normal] })
      else entry.normals.push(normal)
    }
  }

  const featureEdges: { a: number, b: number }[] = []
  for (const edge of edgeFaces.values()) {
    // Coincident double-sided faces yield antiparallel normals along the same
    // plane, so compare orientations by absolute dot product.
    const interior = edge.normals.length >= 2 && edge.normals.every((normal, i) => (
      i === 0 || Math.abs(normal.dot(edge.normals[0]!)) > COPLANAR_NORMAL_DOT
    ))
    if (!interior) featureEdges.push({ a: edge.a, b: edge.b })
  }

  const adjacency = new Map<number, number[]>()
  featureEdges.forEach((edge, edgeIndex) => {
    for (const vertex of [edge.a, edge.b]) {
      const list = adjacency.get(vertex)
      if (list === undefined) adjacency.set(vertex, [edgeIndex])
      else list.push(edgeIndex)
    }
  })

  const used = new Uint8Array(featureEdges.length)
  const candidate = new Vector3()
  const extend = (from: number, direction: Vector3): number => {
    let vertex = from
    for (;;) {
      let nextVertex = -1
      for (const edgeIndex of adjacency.get(vertex) ?? []) {
        if (used[edgeIndex] === 1) continue
        const edge = featureEdges[edgeIndex]!
        const other = edge.a === vertex ? edge.b : edge.a
        candidate.subVectors(points[other]!, points[vertex]!).normalize()
        if (candidate.dot(direction) < COLLINEAR_DOT) continue
        used[edgeIndex] = 1
        nextVertex = other
        break
      }
      if (nextVertex < 0) return vertex
      vertex = nextVertex
    }
  }

  const merged: MeasurementEdge[] = []
  const direction = new Vector3()
  for (let edgeIndex = 0; edgeIndex < featureEdges.length; edgeIndex++) {
    if (used[edgeIndex] === 1) continue
    used[edgeIndex] = 1
    const edge = featureEdges[edgeIndex]!
    direction.subVectors(points[edge.b]!, points[edge.a]!)
    if (direction.lengthSq() === 0) continue
    direction.normalize()
    const endVertex = extend(edge.b, direction)
    const startVertex = extend(edge.a, direction.clone().negate())
    const start = localPoints[startVertex]!.clone()
    const end = localPoints[endVertex]!.clone()
    merged.push({ start, end })
  }
  return merged
}

export function nearestFeatureEdge(
  point: Vector3,
  edges: readonly MeasurementEdge[],
  maxDistance: number,
): MeasurementEdge | null {
  let closest: MeasurementEdge | null = null
  let closestDistance = maxDistance
  for (const edge of edges) {
    const distance = closestPointOnSegment(point, edge.start, edge.end).distanceTo(point)
    if (distance > closestDistance) continue
    closestDistance = distance
    closest = edge
  }
  return closest
}

/**
 * Find where a forward ray reaches a feature edge. A small tolerance allows a
 * probe offset from a face to still meet that face's boundary edge.
 */
export function rayFeatureEdgePoint(
  origin: Vector3,
  direction: Vector3,
  edges: readonly MeasurementEdge[],
  maxDistance: number,
): Vector3 | null {
  const ray = new Ray(origin, direction.clone().normalize())
  const rayPoint = new Vector3()
  const edgePoint = new Vector3()
  let nearest: Vector3 | null = null
  let nearestDistance = Infinity
  for (const edge of edges) {
    const distanceSquared = ray.distanceSqToSegment(edge.start, edge.end, rayPoint, edgePoint)
    if (distanceSquared > maxDistance * maxDistance) continue
    const forwardDistance = rayPoint.clone().sub(origin).dot(ray.direction)
    if (forwardDistance <= maxDistance || forwardDistance >= nearestDistance) continue
    nearestDistance = forwardDistance
    nearest = rayPoint.clone()
  }
  return nearest
}

export function formatDistance(metres: number): string {
  if (metres < 0.01) return `${Math.round(metres * 1000)} mm`
  if (metres < 1) return `${(metres * 1000).toFixed(0)} mm`
  return `${metres.toFixed(metres < 10 ? 2 : 1)} m`
}

// Welding and crease detection depend on scale. Keep only the last result per
// range start, and invalidate it on in-place position updates (e.g. Explode).
type CachedFeatureEdges = { version: number; count: number; scale: Vector3; edges: MeasurementEdge[] }
const featureEdgeCache = new WeakMap<BufferGeometry, Map<number, CachedFeatureEdges>>()

export function hitFeatureEdges(hit: Intersection): MeasurementEdge[] | null {
  const geometry = (hit.object as Mesh).geometry
  const index = geometry?.getIndex()
  const position = geometry?.getAttribute('position')
  if (geometry == null || index == null || position == null) return null
  let start = geometry.drawRange.start
  let count = Math.min(geometry.drawRange.count, index.count - start)
  let worldMatrix = hit.object.matrixWorld
  if (hit.object instanceof BatchedMesh) {
    if (hit.batchId == null) return null
    const range = hit.object.getGeometryRangeAt(hit.object.getGeometryIdAt(hit.batchId))
    if (range == null) return null
    start = range.start
    count = range.count
    worldMatrix = hit.object.getMatrixAt(hit.batchId, new Matrix4()).premultiply(worldMatrix)
  } else if (hit.object instanceof InstancedMesh && hit.instanceId != null) {
    const instanceMatrix = new Matrix4()
    hit.object.getMatrixAt(hit.instanceId, instanceMatrix)
    worldMatrix = instanceMatrix.premultiply(worldMatrix)
  }
  let byRange = featureEdgeCache.get(geometry)
  if (byRange === undefined) {
    byRange = new Map()
    featureEdgeCache.set(geometry, byRange)
  }
  const version = position instanceof InterleavedBufferAttribute ? position.data.version : position.version
  const cached = byRange.get(start)
  const scale = new Vector3().setFromMatrixScale(worldMatrix)
  if (cached?.version === version && cached.count === count && cached.scale.equals(scale)) return cached.edges
  const edges = extractFeatureEdges(
    position,
    index.array as ArrayLike<number>,
    start,
    count,
    [scale.x, scale.y, scale.z],
  )
  byRange.set(start, { version, count, scale, edges })
  return edges
}

/** Transform geometry-local feature edges into world metres and snap in world space (avoids anisotropic local-scale distortion). */
export function snapHitFeatureEdge(
  hitPoint: Vector3,
  worldEdges: readonly MeasurementEdge[],
  snapDistance: number,
): MeasurementEdge | null {
  return worldEdges.length > 0 ? nearestFeatureEdge(hitPoint, worldEdges, snapDistance) : null
}

/** Transform geometry-local feature edges to world coordinates using `worldMatrix`. */
export function toWorldFeatureEdges(
  localEdges: readonly MeasurementEdge[],
  worldMatrix: Matrix4,
): MeasurementEdge[] {
  return localEdges.map((edge) => ({
    start: edge.start.clone().applyMatrix4(worldMatrix),
    end: edge.end.clone().applyMatrix4(worldMatrix),
  }))
}
