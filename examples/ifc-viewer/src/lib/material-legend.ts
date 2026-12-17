import type { Plane } from 'three'
import type { ViewerInstance, ViewerModel } from '../types'
import { diagramColorMap, viewerMaterial, type ViewerMaterial } from './material-colors'

export function materialForInstance(
  model: ViewerModel['model'],
  instance: ViewerInstance,
): ViewerMaterial | null {
  const renderData = model.sceneRenderData ?? model.snapshot.renderData
  if (renderData == null) return null
  const materialIndex = renderData.instances.materialIndices[instance.instanceIndex]
  return materialIndex === undefined ? null : viewerMaterial(renderData, materialIndex)
}

export function materialDiagramColors(models: readonly ViewerModel[]): Map<string, string> {
  const materials: ViewerMaterial[] = []
  for (const entry of models) {
    const renderData = entry.model.sceneRenderData ?? entry.model.snapshot.renderData
    if (renderData == null) continue
    for (let index = 0; index < renderData.materials.count; index++) {
      materials.push(viewerMaterial(renderData, index))
    }
  }
  return diagramColorMap(materials)
}

export function instanceIntersectsClippingPlanes(
  instance: ViewerInstance,
  planes: readonly Plane[],
  verticalOffset = 0,
): boolean {
  const minY = instance.minElevation + verticalOffset
  const maxY = instance.maxElevation + verticalOffset
  return planes.every((plane) => {
    const x = plane.normal.x >= 0 ? instance.maxX : instance.minX
    const y = plane.normal.y >= 0 ? maxY : minY
    const z = plane.normal.z >= 0 ? instance.maxZ : instance.minZ
    return plane.normal.x * x + plane.normal.y * y + plane.normal.z * z + plane.constant >= 0
  })
}
