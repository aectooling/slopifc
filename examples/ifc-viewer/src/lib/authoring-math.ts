import { engineeringToProject, engineeringToViewer, parentLocalToProject, projectToEngineering, projectToParentLocal, viewerToEngineering, type IfcAuthoringContext, type IfcPoint3, type IfcRecognizedWall, type IfcRecognizedWindow } from '@aectooling/slopifc-wasm'
import { Box3, Matrix4, Ray, Vector3 } from 'three'
import type { LoadedIfc } from '../types'

export type XY = readonly [number, number]
export type WindowRect = Pick<IfcRecognizedWindow, 'offsetAlongWall' | 'sillHeight' | 'width' | 'height'>
export type Grip = 'start' | 'end' | 'height' | 'width' | 'move'
const zero: IfcPoint3 = [0, 0, 0]

// Interaction candidates stay in project units. Only Three.js geometry uses metres.
export function storeyFrame(context: IfcAuthoringContext, offset: IfcPoint3 = zero) {
  const { world, metresPerUnit: m } = context
  const toViewer = (p: IfcPoint3, out = new Vector3()) => out.set(...engineeringToViewer(projectToEngineering(parentLocalToProject(p, world), m), offset))
  const toLocal = (p: Vector3) => projectToParentLocal(engineeringToProject(viewerToEngineering(p.toArray(), offset), m), world)
  const [u, v, n] = world.axes.map(axis => new Vector3(...engineeringToViewer(axis, zero)))
  const origin = toViewer(zero)
  const matrix = new Matrix4().makeBasis(u, v, n).setPosition(origin)
  return { origin, u, v, n, toViewer, toLocal, matrix, m }
}
export type Frame = ReturnType<typeof storeyFrame>
export function intersectPlane(ray: Ray, point: Vector3, normal: Vector3, maxRange: number, out: Vector3) {
  const denom = ray.direction.dot(normal)
  if (Math.abs(denom) < 1e-6) return false
  const t = out.subVectors(point, ray.origin).dot(normal) / denom
  if (t <= 0 || t > maxRange) return false
  ray.at(t, out)
  return true
}
export function parseDimension(text: string, m: number) {
  const match = /^(\d+(?:\.\d*)?|\.\d+)\s*(mm|cm|m)?$/i.exec(text.trim())
  if (!match) return NaN
  const scales: Record<string, number> = { mm: .001, cm: .01, m: 1 }
  return Number(match[1]) * (match[2] ? scales[match[2].toLowerCase()] / m : 1)
}
export function wallEnd(start: XY, end: XY, snap: boolean, length?: number): XY {
  if (!snap && length === undefined) return end
  const dx = end[0] - start[0], dy = end[1] - start[1]
  let angle = Math.atan2(dy, dx)
  if (snap) angle = Math.round(angle / (Math.PI / 4)) * Math.PI / 4
  const distance = length ?? Math.hypot(dx, dy)
  return [start[0] + distance * Math.cos(angle), start[1] + distance * Math.sin(angle)]
}
export function wallOffset(wall: IfcRecognizedWall, point: IfcPoint3) {
  return (point[0] - wall.startLocal[0]) * wall.xDir[0] + (point[1] - wall.startLocal[1]) * wall.xDir[1]
}
export function wallPoint(wall: IfcRecognizedWall, x: number, z: number): IfcPoint3 {
  return [wall.startLocal[0] + wall.xDir[0] * x, wall.startLocal[1] + wall.xDir[1] * x, wall.baseZ + z]
}
export function validWindow(wall: IfcRecognizedWall, w: WindowRect, openings: readonly WindowRect[], contactTolerance = 1e-9) {
  const { offsetAlongWall: x, sillHeight: z, width, height } = w
  return width > 0 && height > 0 && x >= 0 && z >= 0 && x + width <= wall.length + 1e-9 && z + height <= wall.height + 1e-9 &&
    !openings.some(o => x < o.offsetAlongWall + o.width - contactTolerance && o.offsetAlongWall < x + width - contactTolerance &&
      z < o.sillHeight + o.height - contactTolerance && o.sillHeight < z + height - contactTolerance)
}
// Recognition supplies opening IDs. Project each opening's oriented mesh bounds onto
// the recognized axes once, retaining the SDK as the final authority at commit.
export function openingRects(model: LoadedIfc, wall: IfcRecognizedWall, frame: Frame, exclude?: bigint) {
  const ids = new Set(wall.openingIds.filter(id => id !== exclude).map(Number))
  const bounds = model.sceneRenderData?.geometries.bounds
  const boxes = new Map<number, Box3>()
  if (bounds && ids.size) for (const item of model.instances) {
    if (!ids.has(item.expressID)) continue
    const box = boxes.get(item.expressID) ?? new Box3()
    const i = item.geometryIndex * 6
    const world = new Matrix4().fromArray(model.renderResources.worldMatrices, item.instanceIndex * 16)
    for (let j = 0; j < 8; j++) {
      const p = new Vector3(bounds[i + (j & 1 ? 3 : 0)], bounds[i + (j & 2 ? 4 : 1)], bounds[i + (j & 4 ? 5 : 2)]).applyMatrix4(world)
      const local = frame.toLocal(p)
      box.expandByPoint(p.set(wallOffset(wall, local), 0, local[2] - wall.baseZ))
    }
    boxes.set(item.expressID, box)
  }
  return [...boxes.values()].map(({ min, max }) => ({ offsetAlongWall: min.x, sillHeight: min.z, width: max.x - min.x, height: max.z - min.z }))
}
export function dragWindow(wall: IfcRecognizedWall, w: WindowRect, grip: Grip, dx: number, dz: number, shift: boolean): WindowRect {
  if (grip === 'width') return { ...w, width: Math.min(wall.length - w.offsetAlongWall, Math.max(0, w.width + dx)) }
  if (grip === 'height') return { ...w, height: Math.min(wall.height - w.sillHeight, Math.max(0, w.height + dz)) }
  const x = w.offsetAlongWall + (shift && Math.abs(dx) < Math.abs(dz) ? 0 : dx)
  const z = w.sillHeight + (shift && Math.abs(dx) >= Math.abs(dz) ? 0 : dz)
  return { ...w, offsetAlongWall: Math.max(0, Math.min(wall.length - w.width, x)), sillHeight: Math.max(0, Math.min(wall.height - w.height, z)) }
}
export function dragWall(w: IfcRecognizedWall, grip: Grip, delta: IfcPoint3, shift: boolean) {
  const { startLocal: start, endLocal: end, height } = w
  if (grip === 'height') return { start, end, height: Math.max(0, height + delta[2]) }
  const p = grip === 'start' ? start : end
  const along = delta[0] * w.xDir[0] + delta[1] * w.xDir[1]
  const next: XY = [p[0] + (shift ? along * w.xDir[0] : delta[0]), p[1] + (shift ? along * w.xDir[1] : delta[1])]
  return { start: grip === 'start' ? next : start, end: grip === 'end' ? next : end, height }
}
export function workplaneLayout(frame: Frame, model: LoadedIfc) {
  const b = model.bounds
  const center = !model.instances.length ? zero : frame.toLocal(new Vector3((b.minX + b.maxX) / 2, (b.minElevation + b.maxElevation) / 2, (b.minZ + b.maxZ) / 2))
  const extent = Math.max(100, model.instances.length ? 2 * Math.hypot(b.maxX - b.minX, b.maxZ - b.minZ, b.maxElevation - b.minElevation) : 0)
  const spacing = .25 * 2 ** Math.ceil(Math.log2(extent / 100))
  const size = spacing * 400
  const x = Number.isFinite(center[0]) ? Math.round(center[0]*frame.m/spacing)*spacing : 0
  const y = Number.isFinite(center[1]) ? Math.round(center[1]*frame.m/spacing)*spacing : 0
  const bounds = new Box3(new Vector3(x - size / 2, y - size / 2, 0), new Vector3(x + size / 2, y + size / 2, 4)).applyMatrix4(frame.matrix)
  return { x, y, size, spacing, bounds }
}
