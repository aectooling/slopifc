import type { IfcGridSnapshot, IfcLevelSnapshot } from '@aectooling/slopifc-wasm'
import { Matrix4, Vector3 } from 'three'
import type { IfcGrid, IfcLevel, ViewerWorldOffset } from '../types'

export function extractModelStructure(
  levelSnapshots: readonly IfcLevelSnapshot[] = [],
  gridSnapshots: readonly IfcGridSnapshot[] = [],
  worldOffset: ViewerWorldOffset = [0, 0, 0],
): { levels: IfcLevel[]; grids: IfcGrid[] } {
  const worldFromIfc = new Matrix4().makeRotationX(-Math.PI / 2)
  const point = new Vector3()
  const levels = levelSnapshots.map((level) => ({
    ...level,
    ifcElevation: level.elevation,
    elevation: level.elevation == null
      ? null
      : point.set(0, 0, level.elevation).applyMatrix4(worldFromIfc).y + worldOffset[1],
  }))
  const grids = gridSnapshots.map((grid) => ({
    expressID: grid.expressID,
    name: grid.name,
    axes: grid.axes.map((axis) => {
      const points = new Float64Array(axis.points.length)
      for (let offset = 0; offset < axis.points.length; offset += 3) {
        point.set(
          axis.points[offset] ?? 0,
          axis.points[offset + 1] ?? 0,
          axis.points[offset + 2] ?? 0,
        ).applyMatrix4(worldFromIfc)
        points[offset] = point.x + worldOffset[0]
        points[offset + 1] = point.y + worldOffset[1]
        points[offset + 2] = point.z + worldOffset[2]
      }
      return { expressID: axis.axisExpressID, tag: axis.tag, points }
    }),
  }))
  return { levels, grids }
}
