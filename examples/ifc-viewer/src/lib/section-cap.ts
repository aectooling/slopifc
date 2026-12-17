import { ShapeUtils, Vector2 } from 'three'

type Point3 = [number, number, number]

type Node = {
  point: Point3
  edges: number[]
}

type Edge = {
  a: number
  b: number
  used: boolean
}

type ProjectedLoop = {
  points3: Point3[]
  points2: Vector2[]
  area: number
  parent: number
  depth: number
}

function pointKey(point: Point3, tolerance: number) {
  return `${Math.round(point[0] / tolerance)},${Math.round(point[1] / tolerance)},${Math.round(point[2] / tolerance)}`
}

function sectionLoops(segments: ArrayLike<number>, tolerance: number): Point3[][] {
  const nodes: Node[] = []
  const nodeByPoint = new Map<string, number>()
  const edges: Edge[] = []
  const edgeKeys = new Set<string>()

  const nodeIndex = (point: Point3) => {
    const key = pointKey(point, tolerance)
    const existing = nodeByPoint.get(key)
    if (existing !== undefined) return existing
    const index = nodes.length
    nodes.push({ point, edges: [] })
    nodeByPoint.set(key, index)
    return index
  }

  for (let offset = 0; offset + 5 < segments.length; offset += 6) {
    const a = nodeIndex([
      segments[offset] ?? 0,
      segments[offset + 1] ?? 0,
      segments[offset + 2] ?? 0,
    ])
    const b = nodeIndex([
      segments[offset + 3] ?? 0,
      segments[offset + 4] ?? 0,
      segments[offset + 5] ?? 0,
    ])
    if (a === b) continue
    const key = a < b ? `${a}:${b}` : `${b}:${a}`
    if (edgeKeys.has(key)) continue
    edgeKeys.add(key)
    const edge = edges.length
    edges.push({ a, b, used: false })
    nodes[a]!.edges.push(edge)
    nodes[b]!.edges.push(edge)
  }

  const loops: Point3[][] = []
  for (let startEdge = 0; startEdge < edges.length; startEdge++) {
    if (edges[startEdge]!.used) continue
    const startNode = edges[startEdge]!.a
    let currentNode = startNode
    let currentEdge = startEdge
    const loop: Point3[] = []
    let closed = false

    while (!edges[currentEdge]!.used) {
      const edge = edges[currentEdge]!
      edge.used = true
      loop.push(nodes[currentNode]!.point)
      const nextNode = edge.a === currentNode ? edge.b : edge.a
      if (nextNode === startNode) {
        closed = true
        break
      }
      const nextEdge = nodes[nextNode]!.edges.find((index) => !edges[index]!.used)
      if (nextEdge === undefined) break
      currentNode = nextNode
      currentEdge = nextEdge
    }

    if (closed && loop.length >= 3) loops.push(loop)
  }
  return loops
}

function projectPoint(point: Point3, normal: ArrayLike<number>): Vector2 {
  const nx = Math.abs(normal[0] ?? 0)
  const ny = Math.abs(normal[1] ?? 0)
  const nz = Math.abs(normal[2] ?? 0)
  if (nx >= ny && nx >= nz) return new Vector2(point[1], point[2])
  if (ny >= nz) return new Vector2(point[0], point[2])
  return new Vector2(point[0], point[1])
}

function containsPoint(polygon: readonly Vector2[], point: Vector2): boolean {
  let inside = false
  for (let current = 0, previous = polygon.length - 1; current < polygon.length; previous = current++) {
    const a = polygon[current]!
    const b = polygon[previous]!
    if (
      (a.y > point.y) !== (b.y > point.y)
      && point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x
    ) inside = !inside
  }
  return inside
}

function orientLoop(loop: ProjectedLoop, clockwise: boolean) {
  const points2 = loop.points2.map((point) => point.clone())
  const points3 = [...loop.points3]
  if (ShapeUtils.isClockWise(points2) !== clockwise) {
    points2.reverse()
    points3.reverse()
  }
  return { points2, points3 }
}

export function triangulateSectionSegments(
  segments: ArrayLike<number>,
  planeNormal: ArrayLike<number>,
  tolerance = 1e-5,
): number[] {
  const loops = sectionLoops(segments, tolerance)
    .map((points3): ProjectedLoop => {
      const points2 = points3.map((point) => projectPoint(point, planeNormal))
      return {
        points3,
        points2,
        area: Math.abs(ShapeUtils.area(points2)),
        parent: -1,
        depth: 0,
      }
    })
    .filter((loop) => loop.area > tolerance * tolerance)
    .sort((left, right) => right.area - left.area)

  for (let index = 0; index < loops.length; index++) {
    const loop = loops[index]!
    let parent = -1
    let parentArea = Number.POSITIVE_INFINITY
    for (let candidate = 0; candidate < index; candidate++) {
      const possibleParent = loops[candidate]!
      if (
        possibleParent.area < parentArea
        && containsPoint(possibleParent.points2, loop.points2[0]!)
      ) {
        parent = candidate
        parentArea = possibleParent.area
      }
    }
    loop.parent = parent
    loop.depth = parent < 0 ? 0 : loops[parent]!.depth + 1
  }

  const positions: number[] = []
  for (let index = 0; index < loops.length; index++) {
    const outerLoop = loops[index]!
    if (outerLoop.depth % 2 !== 0) continue
    const outer = orientLoop(outerLoop, true)
    const holes = loops
      .filter((loop) => loop.parent === index && loop.depth === outerLoop.depth + 1)
      .map((loop) => orientLoop(loop, false))
    const points2 = [outer.points2, ...holes.map((hole) => hole.points2)]
    const points3 = [outer.points3, ...holes.map((hole) => hole.points3)].flat()
    const faces = ShapeUtils.triangulateShape(points2[0]!, points2.slice(1))
    for (const face of faces) {
      for (const vertex of face) positions.push(...points3[vertex]!)
    }
  }
  return positions
}
