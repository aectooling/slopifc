import { Box3, type Camera, type Matrix4, Vector3 } from 'three'

export type ScreenPoint = { x: number; y: number }
export type ScreenRect = { minX: number; minY: number; maxX: number; maxY: number }
export type WindowSelectionMode = 'window' | 'crossing'

const BOX_EDGES = [
  [0, 1], [0, 2], [0, 4],
  [1, 3], [1, 5],
  [2, 3], [2, 6],
  [3, 7],
  [4, 5], [4, 6],
  [5, 7],
  [6, 7],
] as const

export function windowSelectionMode(startX: number, endX: number): WindowSelectionMode {
  return endX >= startX ? 'window' : 'crossing'
}

export function screenRect(start: ScreenPoint, end: ScreenPoint): ScreenRect {
  return {
    minX: Math.min(start.x, end.x),
    minY: Math.min(start.y, end.y),
    maxX: Math.max(start.x, end.x),
    maxY: Math.max(start.y, end.y),
  }
}

function boxCorners(box: Box3): Vector3[] {
  const { min, max } = box
  return [
    new Vector3(min.x, min.y, min.z),
    new Vector3(min.x, min.y, max.z),
    new Vector3(min.x, max.y, min.z),
    new Vector3(min.x, max.y, max.z),
    new Vector3(max.x, min.y, min.z),
    new Vector3(max.x, min.y, max.z),
    new Vector3(max.x, max.y, min.z),
    new Vector3(max.x, max.y, max.z),
  ]
}

function visibleProjectedCorners(
  box: Box3,
  camera: Camera,
  width: number,
  height: number,
  worldTransform?: Matrix4,
): ScreenPoint[] {
  const cameraPoints = boxCorners(box).map((point) => {
    if (worldTransform !== undefined) point.applyMatrix4(worldTransform)
    return point.applyMatrix4(camera.matrixWorldInverse)
  })
  const points: Vector3[] = []
  const clippingCamera = camera as Camera & { near?: number; far?: number }
  const nearDepth = clippingCamera.near ?? 0.1
  const farDepth = clippingCamera.far ?? Number.POSITIVE_INFINITY
  const insideDepth = (point: Vector3) => -point.z >= nearDepth && -point.z <= farDepth

  for (const point of cameraPoints) {
    if (insideDepth(point)) points.push(point.clone())
  }
  for (const [startIndex, endIndex] of BOX_EDGES) {
    const start = cameraPoints[startIndex]!
    const end = cameraPoints[endIndex]!
    const startDepth = -start.z
    const endDepth = -end.z
    for (const depth of [nearDepth, farDepth]) {
      if ((startDepth < depth) === (endDepth < depth) || startDepth === endDepth) continue
      const amount = (depth - startDepth) / (endDepth - startDepth)
      points.push(start.clone().lerp(end, amount))
    }
  }

  const projected: ScreenPoint[] = []
  for (const point of points) {
    point.applyMatrix4(camera.projectionMatrix)
    if (!Number.isFinite(point.x) || !Number.isFinite(point.y)) continue
    projected.push({
      x: (point.x + 1) * width / 2,
      y: (1 - point.y) * height / 2,
    })
  }
  return projected
}

function cross(origin: ScreenPoint, left: ScreenPoint, right: ScreenPoint): number {
  return (left.x - origin.x) * (right.y - origin.y)
    - (left.y - origin.y) * (right.x - origin.x)
}

function convexHull(points: readonly ScreenPoint[]): ScreenPoint[] {
  const ordered = [...points]
    .sort((left, right) => left.x - right.x || left.y - right.y)
    .filter((point, index, sorted) => (
      index === 0 || point.x !== sorted[index - 1]!.x || point.y !== sorted[index - 1]!.y
    ))
  if (ordered.length <= 1) return ordered
  const half = (input: readonly ScreenPoint[]) => {
    const result: ScreenPoint[] = []
    for (const point of input) {
      while (result.length >= 2 && cross(result.at(-2)!, result.at(-1)!, point) <= 0) result.pop()
      result.push(point)
    }
    return result
  }
  const lower = half(ordered)
  const upper = half([...ordered].reverse())
  lower.pop()
  upper.pop()
  return [...lower, ...upper]
}

function pointInRect(point: ScreenPoint, rect: ScreenRect): boolean {
  return point.x >= rect.minX && point.x <= rect.maxX
    && point.y >= rect.minY && point.y <= rect.maxY
}

function pointInConvexPolygon(point: ScreenPoint, polygon: readonly ScreenPoint[]): boolean {
  if (polygon.length === 0) return false
  if (polygon.length === 1) return polygon[0]!.x === point.x && polygon[0]!.y === point.y
  if (polygon.length === 2) {
    return Math.abs(cross(polygon[0]!, polygon[1]!, point)) < 1e-9
      && point.x >= Math.min(polygon[0]!.x, polygon[1]!.x)
      && point.x <= Math.max(polygon[0]!.x, polygon[1]!.x)
      && point.y >= Math.min(polygon[0]!.y, polygon[1]!.y)
      && point.y <= Math.max(polygon[0]!.y, polygon[1]!.y)
  }
  let sign = 0
  for (let index = 0; index < polygon.length; index++) {
    const value = cross(polygon[index]!, polygon[(index + 1) % polygon.length]!, point)
    if (Math.abs(value) < 1e-9) continue
    const nextSign = Math.sign(value)
    if (sign !== 0 && nextSign !== sign) return false
    sign = nextSign
  }
  return true
}

function segmentsIntersect(a: ScreenPoint, b: ScreenPoint, c: ScreenPoint, d: ScreenPoint): boolean {
  if (
    Math.max(a.x, b.x) < Math.min(c.x, d.x)
    || Math.max(c.x, d.x) < Math.min(a.x, b.x)
    || Math.max(a.y, b.y) < Math.min(c.y, d.y)
    || Math.max(c.y, d.y) < Math.min(a.y, b.y)
  ) return false
  const abC = cross(a, b, c)
  const abD = cross(a, b, d)
  const cdA = cross(c, d, a)
  const cdB = cross(c, d, b)
  return abC * abD <= 0 && cdA * cdB <= 0
}

function polygonIntersectsRect(polygon: readonly ScreenPoint[], rect: ScreenRect): boolean {
  if (polygon.some((point) => pointInRect(point, rect))) return true
  const corners = [
    { x: rect.minX, y: rect.minY },
    { x: rect.maxX, y: rect.minY },
    { x: rect.maxX, y: rect.maxY },
    { x: rect.minX, y: rect.maxY },
  ]
  if (corners.some((point) => pointInConvexPolygon(point, polygon))) return true
  if (polygon.length < 2) return false
  for (let polygonIndex = 0; polygonIndex < polygon.length; polygonIndex++) {
    const a = polygon[polygonIndex]!
    const b = polygon[(polygonIndex + 1) % polygon.length]!
    for (let rectIndex = 0; rectIndex < corners.length; rectIndex++) {
      if (segmentsIntersect(a, b, corners[rectIndex]!, corners[(rectIndex + 1) % corners.length]!)) {
        return true
      }
    }
  }
  return false
}

function projectedBoundsIntersectRect(points: readonly ScreenPoint[], rect: ScreenRect): boolean {
  let minX = Number.POSITIVE_INFINITY
  let minY = Number.POSITIVE_INFINITY
  let maxX = Number.NEGATIVE_INFINITY
  let maxY = Number.NEGATIVE_INFINITY
  for (const point of points) {
    minX = Math.min(minX, point.x)
    minY = Math.min(minY, point.y)
    maxX = Math.max(maxX, point.x)
    maxY = Math.max(maxY, point.y)
  }
  return maxX >= rect.minX && minX <= rect.maxX && maxY >= rect.minY && minY <= rect.maxY
}

/** Test a world-space box, or a transformed local box, against a screen rectangle. */
export function boxMatchesWindowSelection(
  box: Box3,
  camera: Camera,
  viewport: { width: number; height: number },
  rect: ScreenRect,
  mode: WindowSelectionMode,
  worldTransform?: Matrix4,
): boolean {
  if (box.isEmpty() || viewport.width <= 0 || viewport.height <= 0) return false
  const projected = visibleProjectedCorners(
    box,
    camera,
    viewport.width,
    viewport.height,
    worldTransform,
  )
  if (projected.length === 0) return false
  if (mode === 'window') return projected.every((point) => pointInRect(point, rect))
  if (!projectedBoundsIntersectRect(projected, rect)) return false
  return polygonIntersectsRect(convexHull(projected), rect)
}
