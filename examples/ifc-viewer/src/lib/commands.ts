import { clearResultFocus, hasResults, stepResult, useResultStore } from '../check/element-results'
import { startCheck } from '../shell/shell-actions'
import { authoringStore, cancelDraft, enterBuild, hasDraft, hasTypedValue, isHosted, isWall, revertTypedValue } from '../stores/authoring-store'
import { changeProjection } from '../stores/bcf-store'
import { useClashStore } from '../stores/clash-store'
import { compareStore } from '../stores/compare-store'
import { editStore } from '../stores/edit-store'
import { closePopover, openDialog, openInspector, openNav, openPalette, toggleInspector, toggleNav, uiStore } from '../stores/ui-store'
import { activeProjection, canWalk, viewerStore } from '../stores/viewer-store'
import { walkActions, walkStore } from '../stores/walk-store'
import type { ViewerTool } from '../types'
import { canDelete, enqueueHistory, openExport, requestDelete } from './edit-actions'
import { fulfillEditFocus, requestEditFocus } from './edit-focus'
import { editorQueue } from './edit-queue'

/**
 * One command: what it is called, its key, whether it can run now, and what
 * it does. The toolbar, the keyboard, the command palette and the Shortcuts
 * dialog all read this registry. `key` is matched against `event.key`: a
 * letter in upper case, `Space`, a character such as `/` or `?`, or a key
 * name, with `Mod+` (Ctrl or Cmd) and `Shift+` prefixes.
 */
export type Command = {
  id: string
  label: string
  key?: string
  enabled: () => boolean
  /** Returns false when the key should keep its default action instead. */
  run: (event?: KeyboardEvent) => void | false
  /** The key is handled in capture, before fields and dialogs (`use-keys` editKey), not by the plain-key dispatcher. */
  capture?: true
  /** Extra words the palette matches. */
  keywords?: string
  /** One line on what a toolbar tool is for, in its hint. */
  hint?: string
  /** Left out of the palette: it is the palette, or makes no sense from it. */
  palette?: false
  /** Offered in the palette only while this holds (the key still works without it). */
  offered?: () => boolean
  /** A view option: listed under View in the palette, with its state. */
  view?: true
  checked?: () => boolean
  /** Leaves a half-drawn element alone (camera, panels, display): only these, and capture keys, run while one is live. */
  keepsDraft?: true
}

export const TOOL_LABEL: Record<ViewerTool, string> = { select: 'Select', measure: 'Measure', section: 'Section', walk: 'Walk', build: 'Build' }

/** Switches to a tool; the active tool's own command returns to Select. */
export function chooseTool(tool: ViewerTool) {
  const viewer = viewerStore.getState()
  const next = viewer.tool === tool && tool !== 'select' ? 'select' : tool
  if (next === 'build') enterBuild()
  else viewer.setTool(next)
}

/** A Section box drag in progress: Esc puts the box back where the drag started. Setting it tells the Esc hint. */
const dragListeners = new Set<() => void>()
export const sectionDrag = {
  cancel: null as (() => void) | null,
  set(cancel: (() => void) | null) {
    if (sectionDrag.cancel === cancel) return
    sectionDrag.cancel = cancel
    dragListeners.forEach(listener => listener())
  },
  subscribe(listener: () => void) {
    dragListeners.add(listener)
    return () => { dragListeners.delete(listener) }
  },
}

/** A wall is started, or a door or window has a host: digits, units, Tab and Enter belong to its typed dimension. */
export function typedDimension(s: Pick<ReturnType<typeof authoringStore.getState>, 'tool' | 'start' | 'host'> = authoringStore.getState()) {
  return (isWall(s.tool) && !!s.start) || (isHosted(s.tool) && !!s.host)
}

/** Something half done that a tool key must not throw away. */
export const drafting = () => hasDraft() || typedDimension() || !!sectionDrag.cancel

const viewer = () => viewerStore.getState()
const hasModel = () => viewer().models.length > 0
const anyVisible = () => viewer().models.some(entry => entry.visible)
const sceneBusy = () => viewer().models.some(entry => entry.visible && (entry.model.streaming || (entry.model.sceneStatus && entry.model.sceneStatus.kind !== 'current')))
const hasSelection = () => viewer().models.some(entry => entry.selected.size > 0)
/** A selection in a model still loading highlights only: its instance table, which the view actions read, comes last. */
export const selectionLoading = () => viewer().models.some(entry => entry.selected.size > 0 && entry.model.streaming)
const hasLoadedSelection = () => hasSelection() && !selectionLoading()
const selectionRefs = () => viewer().models.flatMap(entry => [...entry.selected].map(expressID => ({ modelId: entry.id, expressID })))

/** The selection is exactly what is isolated: Isolate then ends the isolation. */
export function selectionIsolated() {
  const models = viewer().models
  return hasSelection() && models.every(item => item.isolated?.size === item.selected.size && [...item.selected].every(id => item.isolated?.has(id)))
}

/** F2: edit Name of the selection, or find an element to edit when nothing is selected. */
function editName() {
  const id = viewer().activeModelId
  if (!id) return
  const selected = viewer().primarySelection?.modelId === id
  if (selected) openInspector()
  else openNav('model')
  requestEditFocus(selected ? 'field' : 'filter')
  void editorQueue.enqueue(() => editStore.getState().enter(id)).then(() => { fulfillEditFocus(); requestAnimationFrame(fulfillEditFocus) })
}

/** The find field of each list `/` can reach. */
const FIND = {
  model: '.sheet-nav:not([hidden]) [aria-label="Find element"]',
  changes: '.sheet-nav:not([hidden]) .changes-find input',
  inspector: '.sheet-insp:not([hidden]) [aria-label="Find property"]',
} as const
function focusFind(selector: string) {
  const input = document.querySelector<HTMLInputElement>(selector)
  if (!input) return false
  input.focus()
  input.select()
  return true
}

/**
 * `/`: focus the find field of the list in front (spec 3.9). The list in
 * front is the sheet that holds focus, else the navigator, else the
 * inspector. A list with no find field (Check results, a short ledger)
 * leaves focus where it is. With no sheet open, `/` opens the selection's
 * properties to search, or else the Model tree.
 */
export function findInFrontList() {
  const ui = uiStore.getState()
  const nav = ui.navTab === 'model' ? FIND.model : ui.navTab === 'changes' ? FIND.changes : null
  const focus = document.activeElement
  const order = focus?.closest('.sheet-insp') ? [FIND.inspector] : focus?.closest('.sheet-nav') ? [nav] : [nav, FIND.inspector]
  for (const selector of order) if (selector && focusFind(selector)) return
  if (ui.navTab || ui.inspectorOpen) return
  const target = viewer().primarySelection ? FIND.inspector : FIND.model
  if (target === FIND.inspector) openInspector()
  else openNav('model')
  requestAnimationFrame(() => focusFind(target))
}

const hasRooms = () => viewer().models.some(entry => entry.model.rooms?.some(room => room.focusable))
const hasGrids = () => viewer().models.some(entry => entry.model.grids.some(grid => grid.axes.some(axis => axis.points.length >= 6)))
const hasLevels = () => viewer().models.some(entry => entry.model.levels.some(level => level.elevation != null))

/** The View popover's options, for the palette (spec 3.9: "view options"). */
const VIEW_OPTIONS: Command[] = [
  ...(['outline', 'shaded', 'toon'] as const).map(mode => ({
    id: `view.display.${mode}`, label: `Display: ${mode[0]!.toUpperCase()}${mode.slice(1)}`, view: true as const, keepsDraft: true as const, enabled: hasModel,
    checked: () => viewer().displayMode === mode, run: () => viewer().setDisplayMode(mode),
  })),
  ...([['authored', 'As authored'], ['class', 'Class'], ['material', 'Material']] as const).map(([lens, text]) => ({
    id: `view.lens.${lens}`, label: `Lens: ${text}`, keywords: 'colour color', view: true as const, keepsDraft: true as const, enabled: hasModel,
    checked: () => viewer().lens === lens, run: () => viewer().setLens(lens),
  })),
  { id: 'view.geometry.building', label: 'Geometry: Building', view: true, enabled: hasModel, checked: () => viewer().geometryMode === 'building', run: () => viewer().setGeometryMode('building') },
  { id: 'view.geometry.rooms', label: 'Geometry: Rooms', keywords: 'spaces', view: true, enabled: () => hasModel() && hasRooms(), checked: () => viewer().geometryMode === 'rooms', run: () => viewer().setGeometryMode('rooms') },
  { id: 'view.show.grids', label: 'Show grids', view: true, keepsDraft: true, enabled: hasGrids, checked: () => viewer().showGridAxes, run: () => viewer().toggleGridAxes() },
  { id: 'view.show.levels', label: 'Show levels', keywords: 'storeys datums', view: true, keepsDraft: true, enabled: hasLevels, checked: () => viewer().showLevelDatums, run: () => viewer().toggleLevelDatums() },
  { id: 'view.show.minimap', label: 'Show minimap', view: true, keepsDraft: true, enabled: hasModel, checked: () => uiStore.getState().showMinimap, run: () => uiStore.setState(state => ({ showMinimap: !state.showMinimap })) },
  { id: 'view.camera.perspective', label: 'Camera: Perspective', view: true, keepsDraft: true, enabled: hasModel, checked: () => activeProjection(viewer()) === 'perspective', run: () => changeProjection(false) },
  { id: 'view.camera.orthographic', label: 'Camera: Orthographic', view: true, keepsDraft: true, enabled: hasModel, checked: () => activeProjection(viewer()) === 'orthographic', run: () => changeProjection(true) },
]

/** Undo or Redo. A half-drawn element or a typed value is the step back: it is cancelled, and history waits for the next press. */
function history(redo: boolean) {
  if (historyCancelsDraft()) { cancelDraft(); return }
  void enqueueHistory(redo)
}
/** Whether Undo or Redo now cancels a draft instead of stepping through history. */
export const historyCancelsDraft = () => hasDraft() || hasTypedValue()

/**
 * N and Shift+N step through the open check's results, in the list's order (spec 3.8), and only
 * while they are live: a clash run current at every revision it read, a current IDS report, the
 * geometry issues. On the list, or in Topics, they do nothing.
 */
const canStep = () => {
  const route = uiStore.getState().checkRoute
  if (route === 'clash') {
    const clash = useClashStore.getState()
    return clash.live && clash.order.length > 0
  }
  return (route === 'ids' || route === 'geometry') && hasResults(route)
}
function step(delta: 1 | -1) {
  const route = uiStore.getState().checkRoute
  if (route === 'clash') useClashStore.getState().step(delta)
  else if (route === 'ids' || route === 'geometry') stepResult(route, delta)
}

export const COMMANDS: readonly Command[] = [
  { id: 'palette.open', label: 'Command palette', key: 'Mod+K', capture: true, palette: false, enabled: () => true, run: openPalette },
  { id: 'find.list', label: 'Find in list', key: '/', palette: false, keepsDraft: true, enabled: hasModel, run: findInFrontList },
  { id: 'tool.select', label: 'Select', key: 'V', hint: 'Click an element, or drag a window over several.', enabled: hasModel, run: () => chooseTool('select') },
  { id: 'tool.measure', label: 'Measure', key: 'M', hint: 'Clear spans and edge lengths under the cursor.', keywords: 'distance dimension', enabled: () => anyVisible() && !sceneBusy(), run: () => chooseTool('measure') },
  { id: 'tool.section', label: 'Section', key: 'X', hint: 'Cut the model with a box. Drag its faces.', keywords: 'cut clip box', enabled: () => !!viewer().model, run: () => chooseTool('section') },
  {
    id: 'tool.walk', label: 'Walk', key: 'Space', hint: 'Walk or fly through the model. Space starts where you point.', keywords: 'fly navigate first person tour', enabled: () => canWalk(viewer()),
    run: event => {
      if (viewer().tool === 'walk') chooseTool('walk')
      // The key starts where the cursor points; the button, where the view looks.
      else walkActions.enter?.(event ? 'pointer' : 'view')
    },
  },
  { id: 'tool.build', label: 'Build', key: 'B', hint: 'Draw walls, openings, slabs, roofs and rooms.', keywords: 'author draw wall door window slab roof room curtain', enabled: () => !!viewer().activeModelId, run: () => chooseTool('build') },
  { id: 'view.fit', label: 'Fit selection or all', key: 'F', hint: 'Frame the selection, or the whole model.', keywords: 'zoom frame', keepsDraft: true, enabled: hasModel, run: () => hasLoadedSelection() ? viewer().requestFocusSelected() : viewer().requestFit() },
  { id: 'view.fit-all', label: 'Fit all', key: 'Shift+F', keywords: 'zoom frame', keepsDraft: true, enabled: hasModel, run: () => viewer().requestFit() },
  { id: 'view.hide', label: 'Hide', key: 'H', enabled: hasLoadedSelection, run: () => viewer().hide(selectionRefs()) },
  { id: 'view.isolate', label: 'Isolate', key: 'I', enabled: hasLoadedSelection, run: () => viewer().isolate(selectionIsolated() ? null : selectionRefs()) },
  { id: 'view.ghost', label: 'Ghost others', key: 'G', keywords: 'xray transparent', enabled: hasLoadedSelection, run: () => viewer().setGhost(!viewer().ghost) },
  { id: 'view.reset', label: 'Reset view', key: 'Shift+H', keywords: 'show all unhide', enabled: hasModel, run: () => viewer().resetView() },
  { id: 'panel.model', label: 'Model tree', key: 'T', keywords: 'navigator storeys elements', keepsDraft: true, enabled: hasModel, run: () => toggleNav('model') },
  { id: 'panel.check', label: 'Checks', key: 'C', keywords: 'clash ids results', keepsDraft: true, enabled: hasModel, run: () => toggleNav('check') },
  { id: 'panel.changes', label: 'Changes', key: 'R', keywords: 'revisions compare ledger', keepsDraft: true, enabled: () => hasModel() || compareStore.getState().active, run: () => toggleNav('changes') },
  { id: 'panel.inspector', label: 'Inspector', key: 'P', keywords: 'properties', keepsDraft: true, enabled: hasModel, run: () => toggleInspector() },
  { id: 'check.clash', label: 'Clash tests', keywords: 'check', enabled: hasModel, run: () => startCheck('clash') },
  { id: 'check.ids', label: 'IDS check', keywords: 'requirements', enabled: hasModel, run: () => startCheck('ids') },
  { id: 'check.geometry', label: 'Geometry coverage', keywords: 'check', enabled: hasModel, run: () => startCheck('geometry') },
  { id: 'check.topics', label: 'BCF topics', keywords: 'issues check', enabled: hasModel, run: () => startCheck('topics') },
  { id: 'edit.name', label: 'Rename', key: 'F2', capture: true, keywords: 'name edit', enabled: () => !!viewer().activeModelId && !editStore.getState().editingId,
    offered: () => viewer().primarySelection?.modelId === viewer().activeModelId, run: editName },
  { id: 'edit.delete', label: 'Delete', key: 'Delete', enabled: canDelete, run: () => requestDelete(null) },
  { id: 'result.next', label: 'Next result', key: 'N', keywords: 'clash ids geometry step', enabled: canStep, run: () => step(1) },
  { id: 'result.previous', label: 'Previous result', key: 'Shift+N', keywords: 'clash ids geometry step', enabled: canStep, run: () => step(-1) },
  { id: 'edit.undo', label: 'Undo', key: 'Mod+Z', capture: true, enabled: () => !!editStore.getState().editingId, run: () => history(false) },
  { id: 'edit.redo', label: 'Redo', key: 'Mod+Shift+Z', capture: true, enabled: () => !!editStore.getState().editingId, run: () => history(true) },
  { id: 'file.export', label: 'Export IFC…', key: 'Mod+S', capture: true, keywords: 'save download', enabled: () => !!viewer().activeModelId, run: () => { void openExport() } },
  { id: 'file.info', label: 'Model information', keywords: 'schema statistics', keepsDraft: true, enabled: () => !!viewer().model, run: () => openDialog('model') },
  { id: 'help.shortcuts', label: 'Shortcuts', key: '?', keywords: 'keys keyboard help', keepsDraft: true, enabled: () => true, run: () => openDialog('shortcuts') },
  { id: 'help.esc', label: 'One step back', key: 'Escape', capture: true, palette: false, enabled: () => !!escStep(), run: () => escStep()?.run() },
  ...VIEW_OPTIONS,
]

/**
 * Whether a command can run now: enabled, and while a draft is live, one
 * that keeps it (`keepsDraft`). Capture keys (Undo, Export, F2, the palette)
 * decide for themselves. Keys and the palette both ask.
 */
export function canRun(item: Command) {
  return item.enabled() && (!!item.capture || !!item.keepsDraft || !drafting())
}

/** Runs a command from a key, through the draft guard. */
export function runCommand(item: Command, event?: KeyboardEvent) {
  if (!canRun(item)) return false
  return item.run(event)
}

/**
 * The palette's draft rule, the keys' rule without the capture exception:
 * while something is half drawn it offers and runs only commands marked
 * `keepsDraft`. Element results, Select all and every other command (tools,
 * Undo, Geometry: Rooms, Hide…) wait until the draft is finished or
 * cancelled. Pass no command to ask about results.
 */
export function paletteAllows(item?: Command) {
  if (item && !(canRun(item) && (item.offered?.() ?? true))) return false
  return !drafting() || !!item?.keepsDraft
}

export function command(id: string) {
  const found = COMMANDS.find(item => item.id === id)
  if (!found) throw new Error(`Unknown command ${id}`)
  return found
}

/** The key as a tooltip shows it. */
export function keyLabel(key: string) {
  return key.replace('Mod+', 'Ctrl ').replace('Shift+', 'Shift ').replace('Escape', 'Esc')
}

/** A control's tooltip: its command's label and key, from the registry so they cannot drift. */
export function commandTitle(id: string, label = command(id).label) {
  const key = command(id).key
  return key ? `${label}  ${keyLabel(key)}` : label
}

/** The registry's spelling of a key event. */
export function eventKey(event: KeyboardEvent) {
  const name = event.key === ' ' ? 'Space' : event.key.length === 1 ? event.key.toUpperCase() : event.key
  // Shift counts for letters and named keys; for `?` it is part of the character.
  const shift = event.shiftKey && (/^[a-z]$/i.test(event.key) || event.key.length > 1)
  return `${event.ctrlKey || event.metaKey ? 'Mod+' : ''}${shift ? 'Shift+' : ''}${name}`
}

/** The next step of the Esc ladder (spec 3.6), innermost first: one step per press. */
export type EscStep = { hint: string; run: () => void }

export function escStep(): EscStep | null {
  if (uiStore.getState().popover) return { hint: 'Esc close', run: closePopover }
  const v = viewer()
  const authoring = authoringStore.getState()
  if (v.tool === 'build' && hasTypedValue(authoring)) return { hint: 'Esc revert', run: revertTypedValue }
  if (hasDraft(authoring)) return { hint: 'Esc cancel', run: cancelDraft }
  if (sectionDrag.cancel) return { hint: 'Esc cancel', run: sectionDrag.cancel }
  if (v.tool === 'walk' && walkStore.getState().map) return { hint: 'Esc close map', run: () => walkStore.setState({ map: false }) }
  if (v.tool === 'walk' && v.walkPointerLocked) return { hint: 'Esc free cursor', run: () => document.exitPointerLock() }
  if (v.tool !== 'select') return { hint: `Esc exit ${TOOL_LABEL[v.tool]}`, run: () => v.setTool('select') }
  const clash = useClashStore.getState()
  const compare = compareStore.getState()
  if (clash.focus || compare.focusedGhost !== undefined || useResultStore.getState().focus) return {
    hint: 'Esc clear focus',
    run: () => { clash.clearFocus(); clearResultFocus(); if (compare.focusedGhost !== undefined) compareStore.setState({ focusedGhost: undefined }) },
  }
  if (hasSelection() || v.selectedGridAxes.size > 0 || v.selectedLevels.size > 0) return {
    hint: 'Esc clear',
    run: () => { v.select(null); v.clearDatumSelection() },
  }
  return null
}
