import type { IfcRenderData } from '../tables/render-data.js'
import type { SnapshotWire } from './snapshot.types.js'
export type RenderDataWire = NonNullable<SnapshotWire['renderData']>
/** Input must already own its arrays (as model.iterGeometry results do). */
export function toRenderDataWire(data: IfcRenderData): RenderDataWire {
  const { name: _, ...materials } = data.materials
  return { ...data, materials }
}
export { rebindRenderData as fromRenderDataWire } from './owned-snapshot.js'
