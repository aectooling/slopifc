import type { XY } from './authoring-math'

/** Plan geometry for M2b authoring: wall joins, gable roofs and room previews.
 * Everything here is in one storey's local project units. */

export type WallLine = { startLocal: XY; xDir: readonly number[]; length: number; thickness: number }
export type JoinEnd = 'start' | 'end' | 'path'
export type WallJoin = { id: number; at: JoinEnd; kind: 'L' | 'T' }

const cross = (a: readonly number[], b: readonly number[]) => a[0] * b[1] - a[1] * b[0]
const dot = (a: readonly number[], b: readonly number[]) => a[0] * b[0] + a[1] * b[1]
const add = (p: XY, d: readonly number[], s: number): XY => [p[0] + d[0] * s, p[1] + d[1] * s]

/**
 * Where a connected wall meets `wall`. The library records joins as
 * IfcRelConnectsPathElements without exposing the end, so derive it from the
 * centerline intersection. A butt or miter trim moves an end by at most the
 * larger thickness over the corner sine, which bounds the tolerance.
 */
export function classifyJoin(wall: WallLine, other: WallLine): Omit<WallJoin, 'id'> | undefined {
  const sine = cross(wall.xDir, other.xDir)
  if (Math.abs(sine) < 1e-6) return
  const d = [other.startLocal[0] - wall.startLocal[0], other.startLocal[1] - wall.startLocal[1]]
  const tolerance = Math.max(wall.thickness, other.thickness) / Math.abs(sine) + 1e-9
  const end = (station: number, length: number): JoinEnd =>
    station <= Math.min(tolerance, length / 2) ? 'start' : station >= length - Math.min(tolerance, length / 2) ? 'end' : 'path'
  const at = end(cross(d, other.xDir) / sine, wall.length)
  const theirs = end(cross(d, wall.xDir) / sine, other.length)
  return { at, kind: at !== 'path' && theirs !== 'path' ? 'L' : 'T' }
}

export type Rect = { origin: XY; u: XY; v: XY; length: number; width: number }
/** The rectangle aligned to the first edge that bounds a sketched outline. */
export function orientedRect(points: readonly XY[]): Rect | undefined {
  if (points.length < 3) return
  const dx = points[1][0] - points[0][0], dy = points[1][1] - points[0][1], l = Math.hypot(dx, dy)
  if (!(l > 0)) return
  const u: XY = [dx / l, dy / l], v: XY = [-u[1], u[0]]
  let minU = Infinity, maxU = -Infinity, minV = Infinity, maxV = -Infinity
  for (const p of points) {
    const r = [p[0] - points[0][0], p[1] - points[0][1]], a = dot(r, u), b = dot(r, v)
    minU = Math.min(minU, a); maxU = Math.max(maxU, a); minV = Math.min(minV, b); maxV = Math.max(maxV, b)
  }
  const length = maxU - minU, width = maxV - minV
  if (!(length > 0 && width > 0)) return
  return { origin: add(add(points[0], u, minU), v, minV), u, v, length, width }
}
export function rectCorners(r: Rect): XY[] {
  const a = r.origin, b = add(a, r.u, r.length), c = add(b, r.v, r.width), d = add(a, r.v, r.width)
  return [a, b, c, d]
}
export type RidgeAxis = 'u' | 'v'
/** The ridge runs toward the rectangle side nearest the cursor. */
export function ridgeAxisToward(r: Rect, point: XY): RidgeAxis {
  const c = add(add(r.origin, r.u, r.length / 2), r.v, r.width / 2), d = [point[0] - c[0], point[1] - c[1]]
  return Math.abs(dot(d, r.u)) / r.length >= Math.abs(dot(d, r.v)) / r.width ? 'u' : 'v'
}
export type GablePlan = { ridgeStart: XY; ridgeEnd: XY; span: number }
export function gableFromRect(r: Rect, axis: RidgeAxis, overhang: number): GablePlan {
  const [along, across, length, width] = axis === 'u' ? [r.u, r.v, r.length, r.width] : [r.v, r.u, r.width, r.length]
  const ridgeStart = add(add(r.origin, across, width / 2), along, -overhang)
  return { ridgeStart, ridgeEnd: add(ridgeStart, along, length + 2 * overhang), span: width + 2 * overhang }
}
/** Turn the ridge 90 degrees about the roof centre; length and span swap. */
export function rotateGable(g: GablePlan): GablePlan {
  const dx = g.ridgeEnd[0] - g.ridgeStart[0], dy = g.ridgeEnd[1] - g.ridgeStart[1], length = Math.hypot(dx, dy)
  const c: XY = [(g.ridgeStart[0] + g.ridgeEnd[0]) / 2, (g.ridgeStart[1] + g.ridgeEnd[1]) / 2], n = [-dy / length, dx / length]
  return { ridgeStart: add(c, n, -g.span / 2), ridgeEnd: add(c, n, g.span / 2), span: length }
}
/** X or Y when the ridge follows a storey axis, otherwise its bearing. */
export function axisLabel(g: GablePlan) {
  const degrees = ((Math.atan2(g.ridgeEnd[1] - g.ridgeStart[1], g.ridgeEnd[0] - g.ridgeStart[0]) * 180 / Math.PI) % 180 + 180) % 180
  return degrees < .01 || degrees > 179.99 ? 'X' : Math.abs(degrees - 90) < .01 ? 'Y' : `${Number(degrees.toFixed(1))}°`
}

function roofAxes(g: GablePlan) {
  const dx = g.ridgeEnd[0] - g.ridgeStart[0], dy = g.ridgeEnd[1] - g.ridgeStart[1], length = Math.hypot(dx, dy)
  return { u: [dx / length, dy / length], v: [-dy / length, dx / length], length }
}
/** The roof's plan rectangle: the ridge offset by half the span on each side. */
export function roofCorners(g: GablePlan): XY[] {
  const { v } = roofAxes(g), h = g.span / 2
  return [add(g.ridgeStart, v, -h), add(g.ridgeEnd, v, -h), add(g.ridgeEnd, v, h), add(g.ridgeStart, v, h)]
}
/** Walls whose centerline lies inside the roof plan rectangle. */
export function wallsUnder<T extends WallLine>(g: GablePlan, walls: readonly T[], tolerance = 1e-6): T[] {
  const { u, v, length } = roofAxes(g), half = g.span / 2
  return walls.filter(w => [w.startLocal, add(w.startLocal, w.xDir, w.length)].every(p => {
    const r = [p[0] - g.ridgeStart[0], p[1] - g.ridgeStart[1]], a = dot(r, u), b = dot(r, v)
    return a >= -tolerance && a <= length + tolerance && Math.abs(b) <= half + tolerance
  }))
}
// Overhang is measured from wall centrelines, the same reference the gable tool
// sketches on, so a roof drawn with a 0.4 overhang reads back as 0.4.
function extents(g: GablePlan, walls: readonly WallLine[]) {
  const { u, v } = roofAxes(g)
  const rel = walls.flatMap(w => [w.startLocal, add(w.startLocal, w.xDir, w.length)]).map(p => [p[0] - g.ridgeStart[0], p[1] - g.ridgeStart[1]])
  const a = rel.map(p => dot(p, u)), b = rel.map(p => dot(p, v))
  return { minU: Math.min(...a), maxU: Math.max(...a), minV: Math.min(...b), maxV: Math.max(...b) }
}
/** The smallest distance from the wall centrelines to a roof edge. */
export function overhangOf(g: GablePlan, walls: readonly WallLine[]): number | undefined {
  if (!walls.length) return
  const { length } = roofAxes(g), half = g.span / 2, e = extents(g, walls)
  return Math.min(e.minU, length - e.maxU, e.minV + half, half - e.maxV)
}
/** Refit the roof around the walls with a uniform overhang, keeping its ridge direction. */
export function withOverhang(g: GablePlan, walls: readonly WallLine[], overhang: number): GablePlan | undefined {
  if (!walls.length) return
  const { u, v } = roofAxes(g), e = extents(g, walls)
  const ridgeStart = add(add(g.ridgeStart, u, e.minU - overhang), v, (e.minV + e.maxV) / 2)
  return { ridgeStart, ridgeEnd: add(ridgeStart, u, e.maxU - e.minU + 2 * overhang), span: e.maxV - e.minV + 2 * overhang }
}

export function pointInPolygon(p: XY, ring: readonly XY[]) {
  let inside = false
  for (let i = 0, j = ring.length - 1; i < ring.length; j = i++) {
    const a = ring[i], b = ring[j]
    if ((a[1] > p[1]) !== (b[1] > p[1]) && p[0] < (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0]) inside = !inside
  }
  return inside
}
export function centroid(ring: readonly XY[]): XY {
  let area = 0, x = 0, y = 0
  for (let i = 0, j = ring.length - 1; i < ring.length; j = i++) {
    const f = ring[j][0] * ring[i][1] - ring[i][0] * ring[j][1]
    area += f; x += (ring[j][0] + ring[i][0]) * f; y += (ring[j][1] + ring[i][1]) * f
  }
  return Math.abs(area) < 1e-12 ? ring[0] : [x / (3 * area), y / (3 * area)]
}
/** "ROOM · 24.6 m² · 4 walls · h 2.70" for a detected boundary in project units. */
export function roomLabel(area: number, walls: number, height: number, metresPerUnit: number) {
  const m2 = area * metresPerUnit ** 2
  return { title: `ROOM · ${m2.toFixed(1)} m²`, detail: `${walls} ${walls === 1 ? 'wall' : 'walls'} · h ${(height * metresPerUnit).toFixed(2)}` }
}
