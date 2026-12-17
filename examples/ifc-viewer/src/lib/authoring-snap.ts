import type { XY } from './authoring-math'

export type Axis = { tag: string; start: XY; end: XY }
type Target = { point: XY; badge: string }
export type SnapGeometry = { intersections: Target[]; axes: Axis[]; vertices: XY[] }
const cross = (ax: number, ay: number, bx: number, by: number) => ax * by - ay * bx
const distance = (a: XY, b: XY) => Math.hypot(a[0] - b[0], a[1] - b[1])

/** Finite axis segments, already transformed into the active storey's project units. */
export function gridTargets(uAxes: Axis[], vAxes: Axis[]): Target[] {
  const targets: Target[] = []
  for (const u of uAxes) for (const v of vAxes) {
    const dx = u.end[0] - u.start[0], dy = u.end[1] - u.start[1]
    const vx = v.end[0] - v.start[0], vy = v.end[1] - v.start[1]
    const det = cross(dx, dy, vx, vy)
    if (Math.abs(det) <= 1e-12 * Math.hypot(dx, dy) * Math.hypot(vx, vy)) continue
    const x = v.start[0] - u.start[0], y = v.start[1] - u.start[1]
    const t = cross(x, y, vx, vy) / det, s = cross(x, y, dx, dy) / det
    if (Math.min(t, s) < -1e-12 || Math.max(t, s) > 1 + 1e-12) continue
    targets.push({ point: [u.start[0] + dx*t, u.start[1] + dy*t], badge: u.tag + ' / ' + v.tag })
  }
  return targets
}

export function snapPoint(point: XY, geometry: SnapGeometry, tolerance: number, anchor: XY | null,
  ortho: boolean, spacing: number, draft: readonly XY[] = []): Target {
  let best: Target | undefined
  let limit = tolerance
  function consider(p: XY, badge: string) {
    const d = distance(point, p)
    if (d <= tolerance && (!best || d < limit)) { best = { point: p, badge }; limit = d }
  }
  for (const target of geometry.intersections) consider(target.point, target.badge)
  if (best) return best
  for (const p of draft) consider(p, 'Vertex')
  for (const p of geometry.vertices) consider(p, 'Vertex')
  if (best) return best
  for (const { start, end, tag } of geometry.axes) {
    const dx = end[0] - start[0], dy = end[1] - start[1], length2 = dx*dx + dy*dy
    if (!length2) continue
    const t = Math.min(1, Math.max(0, ((point[0]-start[0])*dx + (point[1]-start[1])*dy) / length2))
    consider([start[0] + t*dx, start[1] + t*dy], 'Grid ' + tag)
  }
  if (best) return best
  if (ortho && anchor) return { point: Math.abs(point[0]-anchor[0]) >= Math.abs(point[1]-anchor[1])
    ? [point[0], anchor[1]] : [anchor[0], point[1]], badge: 'Ortho' }
  if (spacing > 0) return { point: [Math.round(point[0]/spacing)*spacing, Math.round(point[1]/spacing)*spacing], badge: 'Workplane grid' }
  return { point, badge: '' }
}
