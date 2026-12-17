import { clearResultFocus, useResultStore } from '../check/element-results'
import { closeTopic, useBcfStore } from '../stores/bcf-store'
import { markerLabel } from '../lib/clash-viewer'
import { useClashStore } from '../stores/clash-store'
import { useCompareStore } from '../stores/compare-store'
import { useIdsStore } from '../stores/ids-store'
import { openCheck, uiStore, type CheckRoute } from '../stores/ui-store'
import { clipShown, shownStoreyCut, useViewerStore, viewerStore } from '../stores/viewer-store'
import type { ViewerLens, ViewerModel } from '../types'

export type ContextKind = 'build' | 'walk' | 'measure' | 'section' | 'result' | 'selection' | 'datums' | 'empty'

/** What the context bar shows: the first that applies (spec 3.6): the tool, a focused result, the selection. */
export function useContextKind(): ContextKind | null {
  const tool = useViewerStore(state => state.tool)
  const selected = useViewerStore(state => state.models.some(entry => entry.selected.size > 0))
  const datums = useViewerStore(state => state.selectedGridAxes.size + state.selectedLevels.size > 0)
  const clash = useClashStore(state => !!state.focus), element = useResultStore(state => !!state.focus)
  // An authored project with nothing to draw yet (spec 6.12).
  const empty = useViewerStore(state => state.models.length === 1 && !state.loading && !!state.model?.authored && state.model.stats.meshCount === 0)
  const result = clash || element
  if (tool !== 'select') return tool
  if (result) return 'result'
  if (selected) return 'selection'
  return datums ? 'datums' : empty ? 'empty' : null
}

/** The navigator needs an open model, or a comparison to show in Changes (one runs from an empty workspace). */
export function useNavAvailable() {
  const hasModels = useViewerStore(state => state.models.length > 0)
  const comparing = useCompareStore(state => state.active)
  return hasModels || comparing
}

/** Opens a check from the list; a check that holds a task starts it. */
export function startCheck(route: CheckRoute) {
  if (route === 'clash' && !useClashStore.getState().active) useClashStore.getState().open()
  if (route === 'ids' && !useIdsStore.getState().modelId) {
    const id = viewerStore.getState().activeModelId
    if (id) useIdsStore.getState().open(id)
  }
  if (route === 'topics') useBcfStore.setState({ open: true })
  openCheck(route)
}

/** The scene lens each check turns on while it is drilled into. */
const CHECK_LENS: Partial<Record<CheckRoute, ViewerLens>> = { clash: 'clash', ids: 'ids', geometry: 'geometry' }

/** Back to the list (spec 3.4). The route change cleans up the check left (below). */
export function leaveCheck() {
  uiStore.setState({ checkRoute: null })
}

/**
 * Leaving a check by any route (Back, the palette, another check, End, a task ended elsewhere) leaves
 * the scene neutral (spec 3.4): the check drops its focus, markers and order, its own lens, and a
 * restored viewpoint's section and colours. Its results stay. Closing the sheet keeps the route, so it
 * keeps them too: that is not leaving.
 */
uiStore.subscribe((ui, previous) => {
  const left = previous.checkRoute
  if (!left || left === ui.checkRoute) return
  // The clash focus ends with its lens (below): clash-store ends a focus when the lens leaves Clash.
  if (left === 'clash') useClashStore.setState({ shown: [], order: [] })
  // An IDS failure or a geometry issue in focus belongs to its check.
  if (useResultStore.getState().focus?.source === left) clearResultFocus()
  // A restored viewpoint's cut (a box or planes) and the colours belong to Topics: leaving closes the topic and releases them.
  if (left === 'topics') closeTopic()
  const lens = CHECK_LENS[left]
  if (lens && viewerStore.getState().lens === lens) viewerStore.getState().setLens('authored')
})

// The result's notice in Properties belongs to the focused result: another result, or none, drops it.
// While it stays focused, the notice follows it (element-results `follow`).
useClashStore.subscribe((state, previous) => {
  if (state.focus?.entry.key !== previous.focus?.entry.key && uiStore.getState().resultNotice) uiStore.setState({ resultNotice: null })
})
useResultStore.subscribe((state, previous) => {
  if (state.focus?.key !== previous.focus?.key && uiStore.getState().resultNotice) uiStore.setState({ resultNotice: null })
})

/** Ends a check's task and returns to the list. */
export function endCheck(route: CheckRoute) {
  if (route === 'clash') useClashStore.getState().close()
  if (route === 'ids') useIdsStore.getState().close()
  // Topics' cleanup (its topic, cut and colours) is the route's: below, on leaving.
  if (route === 'topics') useBcfStore.setState({ open: false })
  uiStore.setState({ checkRoute: null })
}

export const LENS_NAME: Record<ViewerLens, string> = {
  authored: 'Authored', class: 'Class', material: 'Material', ids: 'IDS', clash: 'Clash', geometry: 'Geometry', changes: 'Changes',
}

export type ViewChipKind = 'lens' | 'isolated' | 'hidden' | 'ghost' | 'section' | 'storey' | 'rooms' | 'explode'
export type ViewChip = { kind: ViewChipKind; label: string; value?: string }

const countHidden = (models: readonly ViewerModel[]) => models.reduce((sum, entry) => sum + (entry.visible
  ? entry.hidden.size
  : [...entry.model.categories.values()].reduce((count, size) => count + size, 0)), 0)

/** One chip per way the view differs from the file (spec 6.4), in a fixed order. Baseline hidden classes are not a change. */
export function useViewChips(): ViewChip[] {
  const lens = useViewerStore(state => state.lens)
  const isolated = useViewerStore(state => state.models.reduce((sum, entry) => sum + (entry.isolated?.size ?? 0), 0))
  const anyIsolated = useViewerStore(state => state.models.some(entry => entry.isolated))
  const hidden = useViewerStore(state => countHidden(state.models))
  const ghost = useViewerStore(state => state.ghost)
  // A focused clash shows its own section box instead of the workspace's (spec 3.8).
  const clashMarker = useClashStore(state => state.focus?.entry.marker)
  const clashSection = useClashStore(state => state.section)
  const clashFocus = clashMarker === undefined ? undefined : { marker: clashMarker, section: clashSection }
  const workspaceSection = useViewerStore(state => clipShown(state) && !shownStoreyCut(state))
  const section = clashFocus ? clashFocus.section : workspaceSection
  const storey = useViewerStore(state => {
    const cut = shownStoreyCut(state)
    return cut && state.models.find(entry => entry.id === cut.modelId)?.model.levels.find(level => level.expressID === cut.expressID)?.name
  })
  const rooms = useViewerStore(state => state.geometryMode === 'rooms')
  const explode = useViewerStore(state => state.explodeGap)
  const chips: ViewChip[] = []
  if (lens !== 'authored') chips.push({ kind: 'lens', label: 'Lens', value: lens === 'clash' && clashFocus ? `${LENS_NAME[lens]} ${markerLabel(clashFocus.marker)}` : LENS_NAME[lens] })
  if (anyIsolated) chips.push({ kind: 'isolated', label: 'Isolated', value: isolated.toLocaleString() })
  if (hidden) chips.push({ kind: 'hidden', label: 'Hidden', value: hidden.toLocaleString() })
  if (ghost) chips.push({ kind: 'ghost', label: 'Ghost' })
  if (section) chips.push({ kind: 'section', label: 'Section' })
  if (storey !== undefined && storey !== null) chips.push({ kind: 'storey', label: 'Storey', value: storey || 'Unnamed' })
  if (rooms) chips.push({ kind: 'rooms', label: 'Rooms' })
  if (explode > 0) chips.push({ kind: 'explode', label: 'Explode', value: `${explode.toFixed(1)} m` })
  return chips
}

/** Each chip's × removes only its own state. */
export function removeViewChip(kind: ViewChipKind) {
  const viewer = viewerStore.getState()
  if (kind === 'lens') viewer.setLens('authored')
  if (kind === 'isolated') viewer.isolate(null)
  if (kind === 'hidden') viewer.clearHidden()
  if (kind === 'ghost') viewer.setGhost(false)
  if (kind === 'section') {
    if (useClashStore.getState().focus) useClashStore.setState({ section: false })
    else viewer.clearSection()
  }
  if (kind === 'storey') viewer.cutPlan(null)
  if (kind === 'rooms') viewer.setGeometryMode('building')
  if (kind === 'explode') viewer.setExplodeGap(0)
}

/** Hidden and Isolated chips select what they hold; the Section chip reopens Section on its cut. */
export function selectViewChip(kind: ViewChipKind) {
  const viewer = viewerStore.getState()
  if (kind === 'section') { if (!useClashStore.getState().focus) viewer.setTool('section'); return }
  const refs = viewer.models.flatMap(entry => [...(kind === 'hidden' ? entry.hidden : entry.isolated ?? [])].map(expressID => ({ modelId: entry.id, expressID })))
  if (refs.length) viewer.selectMany(refs)
}
