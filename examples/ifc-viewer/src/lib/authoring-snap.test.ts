import { Vector3 } from 'three'
import { expect, it } from 'vitest'
import type { LoadedIfc } from '../types'
import { gridTargets, snapPoint, type Axis, type SnapGeometry } from './authoring-snap'
import { drawingTargets } from './authoring-targets'
import type { Frame, XY } from './authoring-math'

it('snaps by feature priority in local units, including stable distance ties', () => {
  const u: Axis = { tag: 'A', start: [1000,-5000], end: [1000,5000] }
  const v: Axis = { tag: '1', start: [0,500], end: [2000,500] }
  const geometry: SnapGeometry = { axes: [u,v], intersections: gridTargets([u],[v]), vertices: [[990,510], [1010,990],[1020,990]] }
  const snap = (p: XY) => snapPoint(p,geometry,25,[0,0],true,100)
  expect(snap([990,510])).toEqual({ point: [1000,500], badge: 'A / 1' })
  expect(snap([1015,990])).toEqual({ point: [1010,990], badge: 'Vertex' })
  expect(snap([1010,1500])).toEqual({ point: [1000,1500], badge: 'Grid A' })
  expect(snap([160,350])).toEqual({ point: [0,350], badge: 'Ortho' })
  expect(snapPoint([160,350],geometry,25,null,false,100)).toEqual({ point: [200,400], badge: 'Workplane grid' })
  expect(gridTargets([u],[u,{...v,start:[1100,500]}])).toEqual([])
})
it('intersects skew segments without reducing project coordinates to float32', () => {
  const n = 1e8
  const a: Axis = { tag: 'C', start:[n,0], end:[n+.5,.5] }
  const b: Axis = { tag: '2', start:[n,.5], end:[n+.5,0] }
  expect(gridTargets([a],[b])).toEqual([{ point:[n+.25,.25], badge:'C / 2' }])
})
it('keeps cached 1m cell crossings synchronous and excludes foreign-storey walls', async () => {
  const model = {
    revision: 1,
    grids: [],
    instances: [
      { expressID: 10, category: 'IFCWALL', levelExpressID: 1, minX: 0, maxX: 2, minZ: 0, maxZ: 2 },
      { expressID: 20, category: 'IFCWALL', levelExpressID: 1, minX: 0, maxX: 2, minZ: 0, maxZ: 2 },
    ],
    session: {
      recognizeWall: async (id: number) => id === 10
        ? { storeyId: 1n, startLocal: [0, 0], endLocal: [2, 0] }
        : { storeyId: 2n, startLocal: [9, 9], endLocal: [11, 9] },
    },
  } as unknown as LoadedIfc
  const frame = { toLocal: (v: Vector3) => [v.x, -v.z, v.y] } as unknown as Frame
  const targets = drawingTargets(model, 1, frame, () => {})
  const first = targets.at(new Vector3(0.5, 0, 0.5))
  expect(first.geometry).toBeNull()
  await first.pending
  expect(targets.at(new Vector3(0.5, 0, 0.5)).geometry?.vertices).toEqual([[0, 0], [2, 0]])
  const crossed = targets.at(new Vector3(1.5, 0, 0.5))
  expect(crossed.geometry?.vertices).toEqual([[0, 0], [2, 0]])
  const emptyCell = targets.at(new Vector3(20.5, 0, 20.5))
  expect(emptyCell.geometry?.vertices).toEqual([])
  targets.dispose()
})
