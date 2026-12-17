import { Vector3 } from 'three'
import type { LoadedIfc, ViewerInstance } from '../types'
import type { Frame, XY } from './authoring-math'
import { gridTargets, type Axis, type SnapGeometry } from './authoring-snap'

/** Recognition runs once per drawing session/revision, outside pointer handling. */
async function readGrids(model: LoadedIfc, frame: Frame, signal: AbortSignal) {
  const result: SnapGeometry = { axes: [], intersections: [], vertices: [] }
  const options = { expectedRevision: model.revision ?? 0 }
  for (const grid of model.grids) {
    if (signal.aborted) return result
    const recognized = await model.session.recognizeGrid(grid.expressID, options).catch(() => undefined)
    const uIDs = new Set(recognized?.uAxes.map(a => Number(a.axisId)))
    const vIDs = new Set(recognized?.vAxes.map(a => Number(a.axisId)))
    const u: Axis[] = [], v: Axis[] = []
    for (const axis of grid.axes) {
      for (let i = 3; i < axis.points.length; i += 3) {
        const local = (offset: number): XY => {
          const p = frame.toLocal(new Vector3().fromArray(axis.points, offset))
          return [p[0], p[1]]
        }
        const segment = { tag: axis.tag, start: local(i-3), end: local(i) }
        result.axes.push(segment)
        if (uIDs.has(axis.expressID)) u.push(segment)
        if (vIDs.has(axis.expressID)) v.push(segment)
      }
    }
    result.intersections.push(...gridTargets(u, v))
  }
  return result
}

async function verticesOf(model: LoadedIfc, item: ViewerInstance, storey: number, revision: number): Promise<readonly XY[]> {
  const session = model.session, id = item.expressID, options = { expectedRevision: revision }
  if (item.category.startsWith('IFCWALL')) {
    const wall = await session.recognizeWall(id, options)
    return Number(wall.storeyId) === storey ? [wall.startLocal, wall.endLocal] : []
  }
  if (item.category === 'IFCSLAB') {
    const slab = await session.recognizeSlab(id, options)
    return Number(slab.storeyId) === storey ? [...slab.outline, ...slab.voids.flat()] : []
  }
  const shape = item.category === 'IFCSPACE' ? await session.recognizeSpace(id, options) : await session.recognizeRoof(id, options)
  return Number(shape.storeyId) === storey ? shape.outline : []
}

/** Keep worker queries off pointermove. Only recognize products near the current
 * metre-sized cursor cell, once per revision, even if they have multiple meshes. */
export function drawingTargets(model: LoadedIfc, storey: number, frame: Frame, repaint: () => void) {
  const controller = new AbortController(), { signal } = controller
  const revision = model.revision ?? 0
  let resolvedGrids: SnapGeometry | null = null
  const grids = readGrids(model, frame, signal).then(value => {
    if (!signal.aborted) resolvedGrids = value
    return value
  })
  const candidates = model.instances.filter(i => i.levelExpressID === storey &&
    (i.category.startsWith('IFCWALL') || ['IFCSLAB', 'IFCSPACE', 'IFCROOF'].includes(i.category)))
  const cache = new Map<number, Promise<readonly XY[]>>()
  const resolvedVertices = new Map<number, readonly XY[]>()
  let cellX = NaN, cellZ = NaN, generation = 0
  let current: SnapGeometry | null = null
  let pending: Promise<void> = Promise.resolve()

  function nearbyItems(x: number, z: number) {
    const seen = new Set<number>(), items: ViewerInstance[] = []
    for (const item of candidates) {
      if (seen.has(item.expressID) || item.maxX < x-1 || item.minX > x+2 || item.maxZ < z-1 || item.minZ > z+2) continue
      seen.add(item.expressID)
      items.push(item)
    }
    return items
  }

  function assemble(geometry: SnapGeometry, items: readonly ViewerInstance[]): SnapGeometry {
    const vertices: XY[] = []
    for (const item of items) {
      const points = resolvedVertices.get(item.expressID)
      if (points) for (const point of points) vertices.push(point)
    }
    return { ...geometry, vertices }
  }

  async function readCell(x: number, z: number, version: number) {
    const geometry = resolvedGrids ?? await grids
    const items = nearbyItems(x, z)
    for (const item of items) {
      if (signal.aborted || version !== generation) return
      if (resolvedVertices.has(item.expressID)) continue
      let request = cache.get(item.expressID)
      if (!request) {
        // Imported products may have unsupported geometry.
        request = verticesOf(model, item, storey, revision).catch(() => []).then(value => {
          if (!signal.aborted) resolvedVertices.set(item.expressID, value)
          return value
        })
        cache.set(item.expressID, request)
      }
      await request
    }
    if (!signal.aborted && version === generation) {
      current = assemble(geometry, items)
      repaint()
    }
  }
  return {
    dispose: () => controller.abort(),
    at(hit: Vector3) {
      const x = Math.floor(hit.x), z = Math.floor(hit.z)
      if (x !== cellX || z !== cellZ) {
        cellX = x; cellZ = z
        const items = nearbyItems(x, z)
        if (resolvedGrids) {
          current = assemble(resolvedGrids, items)
          if (items.every(item => resolvedVertices.has(item.expressID))) {
            ++generation
            pending = Promise.resolve()
          } else {
            pending = readCell(x, z, ++generation)
          }
        } else {
          current = null
          pending = readCell(x, z, ++generation)
        }
      }
      return { geometry: current, pending }
    },
  }
}
