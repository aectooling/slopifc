import { ifcClassName, type IfcClashElement } from '@aectooling/slopifc-wasm'
import { markerLabel, type ClashEntry } from '../lib/clash-viewer'
import { openInspector, uiStore, type LiveNotice } from '../stores/ui-store'
import { viewerStore } from '../stores/viewer-store'

const kindOf = (element: IfcClashElement) => element.ifc_class ? ifcClassName(element.ifc_class) : 'Element'

/**
 * A clash member as a row or the stepper names it: the distinctive tail of
 * its name first (`South D–E · W300 Concrete facade`), or `IfcBeam #42`
 * without a name. Class and type are in `memberDetail`, for the tooltip.
 */
export function memberName(element: IfcClashElement) {
  if (!element.name) return `${kindOf(element)} #${element.express_id}`
  // Only the spaced middle dot separates; a Revit-style `Family:Type:123456` stays whole.
  const parts = element.name.split(/\s+·\s+/).filter(Boolean)
  return parts.length > 1 ? [parts.at(-1), ...parts.slice(0, -1)].join(' · ') : element.name
}

/** Class, then the name as authored: `IfcWall · W300 Concrete facade · South D–E`. */
export function memberDetail(element: IfcClashElement) {
  return `${kindOf(element)} · ${element.name || '#' + element.express_id}`
}

const mm = (metres: number) => `${(metres * 1000).toLocaleString(undefined, { maximumFractionDigits: 2 })} mm`

/** `hard 42 mm` (the overlap), `gap 18 mm` (the clearance left); a resolved clash `was 31 mm`. */
export function clashFigure(entry: ClashEntry) {
  const row = entry.finding
  const metres = row.kind === 'hard' ? row.penetration_depth_m : row.clearance_distance_m
  if (entry.status === 'resolved') return `was ${mm(metres)}`
  return `${row.kind === 'hard' ? 'hard' : 'gap'} ${mm(metres)}`
}

/**
 * Why the element is in front of the user, for the inspector's notice (spec 3.5).
 * It names the counterpart as the rows do, tail first: B for A, or A `(deleted)`
 * when Properties shows B because A is gone.
 */
export function clashReason(entry: ClashEntry, shown: 'a' | 'b' = 'a') {
  const status = entry.status === 'resolved' ? ' · resolved' : ''
  const other = shown === 'a' ? entry.finding.b : entry.finding.a
  const name = other.name ? `${memberName(other)} #${other.express_id}` : memberName(other)
  return `Clash ${markerLabel(entry.marker)}${status}: ${clashFigure(entry)} with ${name}${shown === 'b' ? ' (deleted)' : ''}.`
}

/**
 * A clash as it reads now, for the inspector and the stepper: a failure, with
 * the red bar, while new or active in a live run; ink once resolved; dashed,
 * with no failure claim, while the run is not live (an edit since, a re-check).
 */
export function clashNotice(entry: ClashEntry, shown: 'a' | 'b', live: boolean): LiveNotice {
  if (!live) return { text: `Clash ${markerLabel(entry.marker)} · stale: the model changed since this run. Run the test again to check it.`, tone: 'stale', short: 'stale' }
  return { text: clashReason(entry, shown), tone: entry.status === 'resolved' ? 'note' : 'fail', short: clashFigure(entry) }
}

function present(modelId: string, expressID: number) {
  const model = viewerStore.getState().models.find(item => item.id === modelId)?.model
  return !!model?.instances.some(item => item.expressID === expressID) && !model.unavailableIDs?.has(expressID)
}

/** Element A of the clash, or why it cannot be edited. */
export function clashElementA(entry: ClashEntry) {
  const [modelId] = entry.models, expressID = Number(entry.finding.a.express_id)
  return { modelId, expressID, reason: present(modelId, expressID) ? undefined : 'Element A was deleted.' }
}

/**
 * Edit A (spec 3.8): selects element A and opens the inspector with the
 * clash as its notice. The clash stays focused, and Ghost others stays on.
 * With A deleted (a resolved clash; Edit A is then disabled) a row opens B.
 */
export function editClashElement(entry: ClashEntry, live: boolean) {
  const a = clashElementA(entry), b = { modelId: entry.models[1], expressID: Number(entry.finding.b.express_id) }
  const shown = !a.reason ? 'a' : present(b.modelId, b.expressID) ? 'b' : undefined
  if (!shown) return
  const { modelId, expressID } = shown === 'a' ? a : b
  // The clash is focused, so its lens holds Ghost others through the selection.
  viewerStore.getState().select({ modelId, expressID })
  const { text, tone } = clashNotice(entry, shown, live)
  uiStore.setState({ resultNotice: { modelId, expressID, text, tone } })
  openInspector()
}
