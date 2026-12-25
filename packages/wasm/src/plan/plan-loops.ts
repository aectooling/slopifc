export type PlanPoint = readonly [number, number]
export type PlanSegment = readonly [PlanPoint, PlanPoint]
export type PlanBounds = readonly [number, number, number, number]
export interface PlanPolygon { outer: PlanPoint[]; holes: PlanPoint[][] }
export interface PlanContours { polygons: PlanPolygon[]; segments: PlanSegment[] }

const weld = 1e-6 // engineering metres
const compare = (a: PlanPoint, b: PlanPoint) => a[0] - b[0] || a[1] - b[1]
const ordered = (a: PlanPoint, b: PlanPoint): PlanSegment => compare(a, b) <= 0 ? [a, b] : [b, a]
export const compareEdges = (a: PlanSegment, b: PlanSegment) => compare(a[0], b[0]) || compare(a[1], b[1])

export function signedArea(ring: readonly PlanPoint[]) {
  // Triangulate about a local vertex to avoid subtracting products of UTM eastings/northings.
  const [x, y] = ring[0]!
  let twice = 0
  for (let i = 2; i < ring.length; i++) {
    const a = ring[i - 1]!, b = ring[i]!
    twice += (a[0] - x) * (b[1] - y) - (b[0] - x) * (a[1] - y)
  }
  return twice / 2
}

function contains(ring: PlanPoint[], [x, y]: PlanPoint) {
  let inside = false
  for (let i = 0, j = ring.length - 1; i < ring.length; j = i++) {
    const a = ring[i]!, b = ring[j]!
    if ((a[1] > y) !== (b[1] > y) && x - a[0] < (b[0] - a[0]) * (y - a[1]) / (b[1] - a[1])) inside = !inside
  }
  return inside
}

function straight(a: PlanPoint, b: PlanPoint, c: PlanPoint) {
  const dx = c[0] - a[0], dy = c[1] - a[1]
  const u = b[0] - a[0], v = b[1] - a[1]
  return u * (b[0] - c[0]) + v * (b[1] - c[1]) <= 0 && Math.abs(dx * v - dy * u) <= weld * Math.hypot(dx, dy)
}

function canonicalRing(ring: PlanPoint[], ccw: boolean) {
  if ((signedArea(ring) > 0) !== ccw) ring.reverse()
  const start = ring.reduce((best, p, i) => compare(p, ring[best]!) < 0 ? i : best, 0)
  return ring.slice(start).concat(ring.slice(0, start))
}

export function ringOrder(a: PlanPoint[], b: PlanPoint[]) {
  const minY = (r: PlanPoint[]) => r.reduce((y, p) => Math.min(y, p[1]), Infinity)
  return a[0]![0] - b[0]![0] || minY(a) - minY(b) || signedArea(a) - signedArea(b) || compare(a[0]!, b[0]!)
}

/** With boundaryOnly, shared edges of adjoining coplanar triangles cancel. */
export function chainSegments(input: PlanSegment[], boundaryOnly = false): PlanContours {
  const points: PlanPoint[] = [], cells = new Map<string, number[]>()
  const ids = new Map<PlanPoint, number>()
  for (const p of input.flat().sort(compare)) {
    if (ids.has(p)) continue
    const x = Math.floor(p[0] / weld), y = Math.floor(p[1] / weld)
    let id = Infinity
    for (const dx of [-1, 0, 1]) for (const dy of [-1, 0, 1]) {
      for (const n of cells.get([x + dx, y + dy].join()) ?? []) {
        const q = points[n]!
        if (Math.hypot(p[0] - q[0], p[1] - q[1]) <= weld) id = Math.min(id, n)
      }
    }
    if (!Number.isFinite(id)) {
      id = points.push(p) - 1
      const key = [x, y].join()
      if (!cells.has(key)) cells.set(key, [])
      cells.get(key)!.push(id)
    }
    ids.set(p, id)
  }
  const graph = points.map(() => new Set<number>())
  function connect(a: number, b: number) {
    if (boundaryOnly && graph[a]!.has(b)) {
      graph[a]!.delete(b)
      graph[b]!.delete(a)
    } else {
      graph[a]!.add(b)
      graph[b]!.add(a)
    }
  }
  // Different triangulations may split overlapping edges at different points.
  // Split at welded endpoints before counting edges, including T-junctions.
  const byAxis = ([0, 1] as const).map(axis =>
    points.map((_, i) => i).sort((a, b) => points[a]![axis] - points[b]![axis]))
  function range(axis: number, limit: number, upper: boolean) {
    const sorted = byAxis[axis]!
    let lo = 0, hi = sorted.length
    while (lo < hi) {
      const mid = Math.floor((lo + hi) / 2), v = points[sorted[mid]!]![axis]!
      if (v < limit || (upper && v === limit)) lo = mid + 1
      else hi = mid
    }
    return lo
  }
  for (const [p, q] of input) {
    const a = ids.get(p)!, b = ids.get(q)!
    if (a === b) continue
    const start = points[a]!, end = points[b]!
    const dx = end[0] - start[0], dy = end[1] - start[1]
    const candidates: { id: number; along: number }[] = []
    const spans = ([0, 1] as const).map(axis => [
      range(axis, Math.min(start[axis], end[axis]) - weld, false),
      range(axis, Math.max(start[axis], end[axis]) + weld, true),
    ] as const)
    const [sx, sy] = [spans[0]!, spans[1]!]
    const axis = sx[1] - sx[0] < sy[1] - sy[0] ? 0 : 1
    const [lo, hi] = spans[axis]!
    for (let j = lo; j < hi; j++) {
      const id = byAxis[axis]![j]!, v = points[id]!
      if (id !== a && id !== b && straight(start, v, end)) {
        candidates.push({ id, along: (v[0] - start[0]) * dx + (v[1] - start[1]) * dy })
      }
    }
    let last = a
    for (const { id } of candidates.sort((u, v) => u.along - v.along)) {
      connect(last, id)
      last = id
    }
    connect(last, b)
  }
  const neighbors = graph.map(s => [...s].sort((a, b) => a - b))
  const rings: PlanPoint[][] = [], segments: PlanSegment[] = []
  function walk(start: number, next: number) {
    let prev = start
    const path = [points[start]!]
    while (graph[prev]!.delete(next)) {
      graph[next]!.delete(prev)
      if (next === start) break
      const p = points[next]!
      while (path.length >= 2 && straight(path.at(-2)!, path.at(-1)!, p)) path.pop()
      path.push(p)
      if (neighbors[next]!.length !== 2 || !graph[next]!.size) break
      prev = next
      next = graph[next]!.values().next().value!
    }
    if (next === start && path.length >= 3) {
      if (straight(path.at(-2)!, path.at(-1)!, path[0]!)) path.pop()
      if (straight(path.at(-1)!, path[0]!, path[1]!)) path.shift()
      if (path.length >= 3 && Math.abs(signedArea(path)) > weld * weld) rings.push(path)
    } else {
      for (let i = 1; i < path.length; i++) segments.push(ordered(path[i - 1]!, path[i]!))
    }
  }
  // Consume open chains up to junctions first, then the isolated cycles.
  for (const junctions of [true, false]) neighbors.forEach((adj, i) => {
    if ((adj.length !== 2) === junctions) for (const j of adj) if (graph[i]!.has(j)) walk(i, j)
  })
  return { polygons: nestRings(rings), segments: segments.sort(compareEdges) }
}

function interiorPoint(ring: PlanPoint[]): PlanPoint {
  const ys = [...new Set(ring.map(p => p[1]))].sort((a, b) => a - b)
  if (ys.length < 2) return ring[0]!
  const y = (ys[0]! + ys[1]!) * 0.5
  const xs: number[] = []
  for (let i = 0, j = ring.length - 1; i < ring.length; j = i++) {
    const a = ring[i]!, b = ring[j]!
    if ((a[1] > y) !== (b[1] > y)) xs.push(a[0] + (y - a[1]) * (b[0] - a[0]) / (b[1] - a[1]))
  }
  if (xs.length < 2) return ring[0]!
  xs.sort((a, b) => a - b)
  return [(xs[0]! + xs[1]!) * 0.5, y]
}

function nestRings(rings: readonly PlanPoint[][]): PlanPolygon[] {
  const sorted = [...rings].sort((a, b) => Math.abs(signedArea(b)) - Math.abs(signedArea(a)))
  const polygons: PlanPolygon[] = []
  const owners: (PlanPolygon | undefined)[] = []
  for (const [i, ring] of sorted.entries()) {
    const sample = interiorPoint(ring)
    let parent = i - 1
    while (parent >= 0 && !contains(sorted[parent]!, sample)) parent--
    const owner = owners[parent]
    if (owner) owner.holes.push(canonicalRing(ring, false))
    else {
      owners[i] = { outer: canonicalRing(ring, true), holes: [] }
      polygons.push(owners[i]!)
    }
  }
  for (const polygon of polygons) polygon.holes.sort(ringOrder)
  return polygons.sort((a, b) => ringOrder(a.outer, b.outer))
}

/**
 * Combine polygons assembled from individual closed instances with polygons
 * stitched from loose edges across open-shell instances. Only polygons that
 * spatially interact with a stitched ring are re-nested so open-shell holes
 * attach to their outer ring while separate closed/overlapping solids stay
 * independent.
 */
export function mergeStitchedPolygons(existing: readonly PlanPolygon[], stitched: readonly PlanPolygon[]): PlanPolygon[] {
  if (!stitched.length) return [...existing].sort((a, b) => ringOrder(a.outer, b.outer))
  if (!existing.length) return [...stitched].sort((a, b) => ringOrder(a.outer, b.outer))
  const stitchedRings: PlanPoint[][] = []
  for (const p of stitched) {
    stitchedRings.push(p.outer)
    for (const h of p.holes) stitchedRings.push(h)
  }
  const stitchedSamples = stitchedRings.map(interiorPoint)
  const kept: PlanPolygon[] = []
  const nestPool: PlanPoint[][] = [...stitchedRings]
  for (const p of existing) {
    const pSample = interiorPoint(p.outer)
    const interacts =
      stitchedSamples.some(sample => contains(p.outer, sample)) ||
      stitchedRings.some(ring => contains(ring, pSample))
    if (interacts) {
      nestPool.push(p.outer)
      for (const h of p.holes) nestPool.push(h)
    } else {
      kept.push(p)
    }
  }
  for (const p of nestRings(nestPool)) kept.push(p)
  return kept.sort((a, b) => ringOrder(a.outer, b.outer))
}

export function ringEdges(ring: PlanPoint[]): PlanSegment[] {
  return ring.map((p, i) => [p, ring[(i + 1) % ring.length]!])
}

/** Clip a parametric line, segment or ray to an engineering XY rectangle. */
export function clipLine([a, b]: PlanSegment, box: PlanBounds, lo = 0, hi = 1): PlanSegment | undefined {
  const d: PlanPoint = [b[0] - a[0], b[1] - a[1]]
  if (!d[0] && !d[1]) return
  for (const axis of [0, 1] as const) {
    if (!d[axis]) {
      if (a[axis] < box[axis] || a[axis] > box[axis + 2]!) return
    } else {
      const u = (box[axis] - a[axis]) / d[axis], v = (box[axis + 2]! - a[axis]) / d[axis]
      lo = Math.max(lo, Math.min(u, v))
      hi = Math.min(hi, Math.max(u, v))
    }
  }
  if (lo >= hi) return
  const at = (t: number): PlanPoint => [a[0] + t * d[0], a[1] + t * d[1]]
  return [at(lo), at(hi)]
}

export function cropContours(contours: PlanContours, box: PlanBounds): PlanContours {
  const polygons: PlanPolygon[] = []
  const segments: PlanSegment[] = []
  // Crop each polygon independently so touching sibling bodies do not fuse
  // into T-junctions when re-chaining, while each polygon's outer and holes
  // still pair their crop-edge crossings together.
  for (const polygon of contours.polygons) {
    let edges = [polygon.outer, ...polygon.holes].flatMap(ringEdges)
    // On each crop edge the inside intervals alternate. Pair crossings across all
    // rings of this polygon so cropped holes open into their outer and concave rings may split.
    for (const side of [0, 1, 2, 3] as const) {
      const axis = side % 2 as 0 | 1, limit = box[side]
      const hits: PlanPoint[] = [], kept: PlanSegment[] = []
      for (const [a, b] of edges) {
        const inside = (p: PlanPoint) => side < 2 ? p[axis] > limit : p[axis] < limit
        if (inside(a) && inside(b)) kept.push([a, b])
        else if (inside(a) !== inside(b)) {
          const t = (limit - a[axis]) / (b[axis] - a[axis])
          const hit: PlanPoint = axis === 0 ? [limit, a[1] + t * (b[1] - a[1])] : [a[0] + t * (b[0] - a[0]), limit]
          hits.push(hit)
          kept.push([inside(a) ? a : b, hit])
        }
      }
      hits.sort(compare)
      for (let i = 1; i < hits.length; i += 2) kept.push([hits[i - 1]!, hits[i]!])
      edges = kept
    }
    const clipped = chainSegments(edges)
    for (const p of clipped.polygons) polygons.push(p)
    for (const s of clipped.segments) segments.push(s)
  }
  for (const edge of contours.segments) {
    const line = clipLine(edge, box)
    if (line) segments.push(line)
  }
  return {
    polygons: polygons.sort((a, b) => ringOrder(a.outer, b.outer)),
    segments: segments.sort(compareEdges),
  }
}
