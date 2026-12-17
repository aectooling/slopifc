import { create } from 'zustand'
import { PHONE_MAX, shellLayout, TWO_SHEETS_MIN, uncovered } from '../lib/safe-frame'
import { viewerStore } from './viewer-store'

/** The navigator's three tabs. */
export type NavTab = 'model' | 'check' | 'changes'
/** A check opened from the Check tab's list. */
export type CheckRoute = 'clash' | 'ids' | 'geometry' | 'topics'
/** Open popovers, menus and the command palette: one at a time, and Esc closes it (ladder step 1). `menu:<label>`: a check's Add ▾ or a ⋯ menu (check/Menu). */
export type ShellPopover = 'file' | 'view' | 'build' | 'settings' | 'strip' | 'palette' | `menu:${string}`
export type InfoDialog = 'model' | 'shortcuts' | 'about'
/** A dialog from the Build menu. */
/** A Build dialog on the active model. */
export type BuildDialog = 'product' | 'grid' | 'level'

export { PHONE_MAX, TWO_SHEETS_MIN }

const STORAGE_KEY = 'slopifc.viewer.shell'

type UiState = {
  /** The tab the navigator sheet shows; `null` while the sheet is closed. */
  navTab: NavTab | null
  /** The tab the navigator reopens on. */
  lastTab: NavTab
  checkRoute: CheckRoute | null
  inspectorOpen: boolean
  /** The inspector opens on the first selection of a session, once. */
  inspectorShown: boolean
  /** Phone: the bottom sheet at full height instead of peek. */
  sheetFull: boolean
  popover: ShellPopover | null
  dialog: InfoDialog | null
  buildDialog: BuildDialog | null
  showMinimap: boolean
  /** The model the 2D plan cut dialog is open for. */
  planCut: string | null
  /** A result's reason, shown at the top of the inspector while its element is the selection (spec 3.5). */
  resultNotice: ResultNotice | null
}

/**
 * The inspector's result notice. `fail` (an IDS failure, a new or active clash) has the red bar;
 * `note` (a geometry note, a resolved result) an ink frame; `stale` a dashed frame and no claim.
 */
export type ResultNotice = { modelId: string; expressID: number; text: string; tone: 'fail' | 'note' | 'stale' }
/** A focused result as it reads now: the notice, and `short`, the stepper's words after the element. */
export type LiveNotice = Pick<ResultNotice, 'text' | 'tone'> & { short: string }

function stored(): Partial<Pick<UiState, 'lastTab' | 'navTab' | 'inspectorOpen'>> {
  try {
    const value = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? '{}') as Record<string, unknown>
    const tab = (name: unknown) => name === 'model' || name === 'check' || name === 'changes' ? name : undefined
    return { lastTab: tab(value.lastTab), navTab: tab(value.navTab) ?? null, inspectorOpen: value.inspectorOpen === true }
  } catch { return {} }
}

/** One sheet at a time (a phone, or below two sheets' width). */
export const single = () => typeof window !== 'undefined' && window.innerWidth < TWO_SHEETS_MIN

export const uiStore = create<UiState>()(() => {
  const saved = stored()
  return {
    navTab: saved.navTab ?? null,
    lastTab: saved.lastTab ?? 'model',
    checkRoute: null,
    inspectorOpen: !!saved.inspectorOpen && !(saved.navTab && single()),
    inspectorShown: false,
    sheetFull: false,
    popover: null,
    dialog: null,
    buildDialog: null,
    showMinimap: false,
    planCut: null,
    resultNotice: null,
  }
})
export const useUiStore = uiStore

uiStore.subscribe((state, previous) => {
  if (state.navTab === previous.navTab && state.lastTab === previous.lastTab && state.inspectorOpen === previous.inspectorOpen) return
  try { localStorage.setItem(STORAGE_KEY, JSON.stringify({ navTab: state.navTab, lastTab: state.lastTab, inspectorOpen: state.inspectorOpen })) }
  catch { /* Private windows and blocked storage keep the defaults. */ }
})

/** Opens the navigator on a tab. Below 1100 px it replaces the inspector. */
export function openNav(tab: NavTab, patch: Partial<UiState> = {}) {
  uiStore.setState(state => ({ navTab: tab, lastTab: tab, popover: null, inspectorOpen: single() ? false : state.inspectorOpen, ...patch }))
}
export function closeNav() { uiStore.setState({ navTab: null }) }
/** A tab click: opens the sheet on it, or closes the sheet when it is the active tab. */
export function toggleNav(tab: NavTab) {
  if (uiStore.getState().navTab === tab) closeNav()
  else openNav(tab)
}
/** Opens the Check tab on one check, or on its list. */
export function openCheck(route: CheckRoute | null) {
  // One update: the tab and its destination arrive together, so no one sees the old route open.
  openNav('check', { checkRoute: route })
}
/** What had focus when the inspector opened; closing it returns focus there, or to the canvas. */
let inspectorReturn: HTMLElement | null = null

export function openInspector() {
  const active = document.activeElement
  if (!uiStore.getState().inspectorOpen) inspectorReturn = active instanceof HTMLElement && active !== document.body && !active.closest('.sheet-insp') ? active : null
  uiStore.setState(state => ({ inspectorOpen: true, inspectorShown: true, popover: null, navTab: single() ? null : state.navTab }))
}
/**
 * Every framing on a phone (Zoom, Fit, a scope or clash step, an opened model) aims at the model
 * above the sheet: a full sheet drops to peek first, and a sheet that would leave less than 48 px
 * of model closes.
 */
export function makeRoomToFrame(width: number, height: number) {
  if (shellLayout(width) !== 'phone') return
  uiStore.setState({ sheetFull: false })
  const { navTab, inspectorOpen } = uiStore.getState()
  const open = uncovered(width, height, { nav: navTab !== null, inspector: inspectorOpen })
  if (open.bottom - open.top < 48) uiStore.setState({ navTab: null, inspectorOpen: false })
}

export function closeInspector() {
  const inside = !!document.activeElement?.closest('.sheet-insp')
  uiStore.setState({ inspectorOpen: false })
  if (!inside) return
  const target = inspectorReturn?.isConnected ? inspectorReturn : null
  target?.focus({ preventScroll: true })
  if (document.activeElement !== target) document.querySelector<HTMLElement>('.frame-canvas')?.focus({ preventScroll: true })
}
export function toggleInspector() {
  if (uiStore.getState().inspectorOpen) closeInspector()
  else openInspector()
}
export function setPopover(popover: ShellPopover | null) { uiStore.setState({ popover }) }
export function togglePopover(popover: ShellPopover) {
  uiStore.setState(state => ({ popover: state.popover === popover ? null : popover }))
}
export function openDialog(dialog: InfoDialog | null) { uiStore.setState({ dialog, popover: null }) }

let quietSelection = 0
/** Select inside `run` without opening the inspector: a result row's step only selects and frames (spec 6.7). */
export function selectQuietly(run: () => void) {
  quietSelection++
  try { run() } finally { quietSelection-- }
}

// The inspector opens on the first selection of a session, then keeps the state
// it is left in (spec 3.5; P toggles it). On a phone, where P is out of reach,
// any new selection opens it while no sheet is open (the mock does the same).
// A replaced workspace closes popovers: their triggers may now be disabled.
viewerStore.subscribe((state, previous) => {
  const ui = uiStore.getState()
  const notice = ui.resultNotice
  if (notice && (state.primarySelection?.modelId !== notice.modelId || state.primarySelection.expressID !== notice.expressID)) uiStore.setState({ resultNotice: null })
  if (ui.popover && (state.activeModelId !== previous.activeModelId || state.models.length !== previous.models.length)) setPopover(null)
  if (!state.primarySelection || state.primarySelection === previous.primarySelection || quietSelection || typeof window === 'undefined') return
  const phone = window.innerWidth <= PHONE_MAX && !ui.navTab && !ui.inspectorOpen
  if (phone || !previous.primarySelection && !ui.inspectorShown) openInspector()
})

/** What had focus when the palette opened: closing it returns there. */
let paletteReturn: HTMLElement | null = null
/** Opens the command palette (spec 6.11), or closes it when it is open. */
export function openPalette() {
  const state = uiStore.getState()
  if (state.popover === 'palette') { closePopover(); return }
  const active = document.activeElement
  paletteReturn = active instanceof HTMLElement && active !== document.body && !active.closest('.pop') ? active : null
  // Walk's pointer lock would keep the cursor from the palette.
  if (document.pointerLockElement) document.exitPointerLock()
  uiStore.setState({ popover: 'palette' })
}

/** Closes the open popover, menu or palette: the first step of the Esc ladder (spec 3.6). */
export function closePopover() {
  const { popover } = uiStore.getState()
  if (!popover) return
  const trigger = popover === 'palette'
    ? paletteReturn?.isConnected ? paletteReturn : document.querySelector<HTMLElement>('.frame-canvas')
    : document.querySelector<HTMLElement>(popover === 'file' ? '.tb-name' : `[data-popover-trigger="${popover}"]`)
  const active = document.activeElement
  // Focus returns to the trigger only from the popover, the trigger or nowhere.
  const owned = !active || active === document.body || !!trigger?.contains(active) || !!active.closest('.pop')
  setPopover(null)
  if (owned) trigger?.focus({ preventScroll: true })
}
/** The window narrowed below two sheets: keep the inspector, close the navigator. */
function narrowed() {
  const state = uiStore.getState()
  if (single() && state.navTab && state.inspectorOpen) uiStore.setState({ navTab: null })
}
if (typeof window !== 'undefined') {
  window.addEventListener('resize', narrowed)
  import.meta.hot?.dispose(() => {
    window.removeEventListener('resize', narrowed)
  })
}
