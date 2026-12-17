import type { ViewerGeometryMode, ViewerInstance } from '../types'

/** Hide and Isolate (spec 3.7): the two verbs that remove elements from view. */
export type InstanceVisibilityFilters = {
  hidden: ReadonlySet<number>
  isolated: ReadonlySet<number> | null
}

export type ViewportInstanceVisibility = InstanceVisibilityFilters & {
  geometryMode: ViewerGeometryMode
  showOpenings: boolean
}

export function isOpeningCategory(category: string): boolean {
  return category === 'IFCOPENINGELEMENT' || category === 'IFCVOIDINGFEATURE'
}

/** Filters shared by the rendered scene, its pickers and the material legend. */
export function passesInstanceVisibilityFilters(
  item: ViewerInstance,
  view: InstanceVisibilityFilters,
): boolean {
  return !view.hidden.has(item.expressID) && (view.isolated == null || view.isolated.has(item.expressID))
}

/** Geometry eligible for viewport rendering or window selection. */
export function instanceIsVisible(item: ViewerInstance, view: ViewportInstanceVisibility): boolean {
  const room = item.category === 'IFCSPACE'
  const opening = isOpeningCategory(item.category)
  if (view.geometryMode === 'building' ? room || opening : !room && !(view.showOpenings && opening)) {
    return false
  }
  return passesInstanceVisibilityFilters(item, view)
}

/** Openings use an overlay and dedicated pickers only in the room view. */
export function openingIsVisible(item: ViewerInstance, view: ViewportInstanceVisibility): boolean {
  return view.geometryMode === 'rooms'
    && view.showOpenings
    && isOpeningCategory(item.category)
    && passesInstanceVisibilityFilters(item, view)
}
