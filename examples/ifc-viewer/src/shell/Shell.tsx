import { ChevronDown, ChevronUp, X } from 'lucide-react'
import { lazy, Suspense, useCallback, useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from 'react'
import ViewportPanel from '../components/ViewportPanel'
import { phonePeek, SHELL, shellLayout, uncovered } from '../lib/safe-frame'
import { VIEW_CUBE_MARGIN, VIEW_CUBE_RADIUS } from '../lib/view-cube-layout'
import ExportDialog from '../components/ExportDialog'
import { useKeys } from '../hooks/use-keys'
import { ProductDialog } from '../components/AuthoringControls'
import GridLevelDialogs from '../components/GridLevelDialogs'
import { editStore, hasUnsavedWork } from '../stores/edit-store'
import { useBcfStore } from '../stores/bcf-store'
import { useClashStore } from '../stores/clash-store'
import { useCompareStore } from '../stores/compare-store'
import { useIdsStore } from '../stores/ids-store'
import { closeInspector, closeNav, openNav, setPopover, uiStore, useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import type { IfcOpenMode } from '../types'
import CommandPalette from './CommandPalette'
import ContextBar from './ContextBar'
import { useContextKind, useNavAvailable } from './shell-actions'
import { ICON } from './icons'
import InfoDialogs from './InfoDialogs'
import InspectorSheet from './InspectorSheet'
import NavigatorSheet from './NavigatorSheet'
import StatusBlock from './StatusBlock'
import TitleBlock from './TitleBlock'
import Toolbar from './Toolbar'
import ViewStrip from './ViewStrip'
import './shell.css'

const PlanCutDialog = lazy(() => import('../components/PlanCutDialog'))

function useWindowSize() {
  const [size, setSize] = useState(() => ({ width: window.innerWidth, height: window.innerHeight, keyboard: false }))
  useEffect(() => {
    // The tallest height seen at this width: a phone's on-screen keyboard shrinks the viewport below it.
    let tallest = { width: 0, height: 0 }
    const update = () => {
      const width = window.innerWidth, height = Math.round(window.visualViewport?.height ?? window.innerHeight)
      if (width !== tallest.width || height > tallest.height) tallest = { width, height }
      // Only a field in the sheet: the sheet then takes the screen. A field in a bar or a popover
      // (View, Build dimensions) keeps its bars, or hiding them would drop its focus.
      const field = document.activeElement
      const typing = !!field?.matches('input:not([type=checkbox],[type=radio],[type=range],[type=file],[type=button]),textarea,[contenteditable]') && !!field.closest('.sheet')
      const keyboard = typing && tallest.height - height > 120
      setSize(current => current.width === width && current.height === window.innerHeight && current.keyboard === keyboard ? current : { width, height: window.innerHeight, keyboard })
    }
    update()
    window.addEventListener('resize', update)
    window.visualViewport?.addEventListener('resize', update)
    document.addEventListener('focusin', update)
    document.addEventListener('focusout', update)
    return () => {
      window.removeEventListener('resize', update)
      window.visualViewport?.removeEventListener('resize', update)
      document.removeEventListener('focusin', update)
      document.removeEventListener('focusout', update)
    }
  }, [])
  return size
}

/** The width of an element, kept current. */
function useWidth() {
  const [element, setElement] = useState<HTMLElement | null>(null)
  const [width, setWidth] = useState(0)
  useLayoutEffect(() => {
    if (!element) { setWidth(0); return }
    const measure = () => setWidth(element.offsetWidth)
    measure()
    const observer = new ResizeObserver(measure)
    observer.observe(element)
    return () => observer.disconnect()
  }, [element])
  return [width, setElement] as const
}

/** The narrowest status block that still reads; a narrower cell stacks it. */
const STATUS_MIN = 280

/** Room the view cube needs from the safe frame's right edge. */
const VIEW_CUBE_SPACE = VIEW_CUBE_MARGIN + VIEW_CUBE_RADIUS + 8

/** Add product, Grids and Levels, opened from the Build menu on the active model. */
function BuildDialogs() {
  const dialog = useUiStore(state => state.buildDialog)
  const id = useViewerStore(state => state.activeModelId)
  const model = useViewerStore(state => state.model)
  if (!dialog || !id || !model) return null
  const close = () => uiStore.setState({ buildDialog: null })
  return dialog === 'product' ? <ProductDialog model={model} id={id} onClose={close} /> : <GridLevelDialogs model={model} kind={dialog} onClose={close} />
}

const TAB_TITLE = { model: 'Model', check: 'Check', changes: 'Changes' } as const

/** Dragging the sheet header this far below peek closes the sheet. */
const DRAG_CLOSE = 80
/** A drag shorter than this settles back where it started. */
const DRAG_SNAP = 48

/**
 * The phone's bottom sheet header: title, height toggle and close. Dragging it
 * moves the sheet between peek and full; let go, it settles in the direction
 * it was dragged, or closes when pulled well below peek. A tap on the header toggles the height.
 */
function PhoneHead({ title, onClose }: { title: string; onClose: () => void }) {
  const full = useUiStore(state => state.sheetFull)
  const drag = useRef<{ id: number; y: number; start: number; max: number; peek: number; moved: boolean } | null>(null)
  const sheetOf = (element: Element) => element.closest<HTMLElement>('.sheet')
  const release = (element: Element) => {
    const sheet = sheetOf(element)
    sheet?.style.removeProperty('height')
    sheet?.style.removeProperty('top')
  }
  return <div className="sheet-head"
    onPointerDown={event => {
      const sheet = sheetOf(event.currentTarget)
      if (!sheet || event.button !== 0 || (event.target as Element).closest('button')) return
      const top = document.querySelector('.title-block')?.getBoundingClientRect().bottom ?? SHELL.phoneTop
      const box = sheet.getBoundingClientRect()
      // The peek as drawn (Shell sets it, with or without a context bar under the sheet).
      const peek = parseFloat(getComputedStyle(sheet).getPropertyValue('--phone-sheet-height')) || SHELL.phonePeek
      drag.current = { id: event.pointerId, y: event.clientY, start: box.height, max: box.bottom - top, peek, moved: false }
      event.currentTarget.setPointerCapture(event.pointerId)
    }}
    onPointerMove={event => {
      const state = drag.current, sheet = sheetOf(event.currentTarget)
      if (!state || state.id !== event.pointerId || !sheet) return
      const dy = event.clientY - state.y
      if (!state.moved && Math.abs(dy) < 6) return
      state.moved = true
      sheet.style.top = 'auto'
      sheet.style.height = `${Math.max(SHELL.phoneTop, Math.min(state.max, state.start - dy))}px`
    }}
    onPointerUp={event => {
      const state = drag.current
      drag.current = null
      if (!state || state.id !== event.pointerId) return
      release(event.currentTarget)
      if (!state.moved) { uiStore.setState({ sheetFull: !full }); return }
      // The drag's direction decides: up opens full, down returns to peek, and well below peek closes.
      const dy = event.clientY - state.y
      if (state.start - dy < state.peek - DRAG_CLOSE) { uiStore.setState({ sheetFull: false }); onClose(); return }
      if (Math.abs(dy) >= DRAG_SNAP) uiStore.setState({ sheetFull: dy < 0 })
    }}
    onPointerCancel={event => { drag.current = null; release(event.currentTarget) }}>
    <span className="grip" aria-hidden="true" />
    <span className="t">{title}</span>
    <button type="button" className="ib" aria-label={full ? 'Collapse sheet' : 'Expand sheet'} onClick={() => uiStore.setState({ sheetFull: !full })}>
      {full ? <ChevronDown {...ICON} /> : <ChevronUp {...ICON} />}</button>
    <button type="button" className="ib" aria-label="Close sheet" onClick={onClose}><X {...ICON} /></button>
  </div>
}

/** Keeps the shell's state consistent with the stores it presents. */
function useShellRules() {
  const comparing = useCompareStore(state => state.active)
  const idsOpen = useIdsStore(state => !!state.modelId)
  // A check whose task ended elsewhere (a new file closes Clashes) returns the
  // navigator to the model, as the old drawer did. End this check, in the
  // check's ⋯, returns to the list instead: it clears the route first.
  const route = useUiStore(state => state.checkRoute)
  const clashing = useClashStore(state => state.active)
  const reviewing = useBcfStore(state => state.open)
  useEffect(() => {
    if (!(route === 'clash' && !clashing || route === 'ids' && !idsOpen || route === 'topics' && !reviewing)) return
    uiStore.setState(state => ({ checkRoute: null, ...(state.navTab === 'check' ? { navTab: 'model' as const, lastTab: 'model' as const } : {}) }))
  }, [clashing, idsOpen, reviewing, route])
  // Compare shows its results in the Changes tab.
  useEffect(() => { if (comparing) openNav('changes') }, [comparing])
  useEffect(() => { if (comparing && idsOpen) useIdsStore.getState().close() }, [comparing, idsOpen])
  // A popover closes on a press outside it and its trigger (Escape: ui-store).
  const popover = useUiStore(state => state.popover)
  useEffect(() => {
    if (!popover) return
    const outside = (event: PointerEvent) => {
      const target = event.target instanceof Element ? event.target : null
      if (target?.closest('.pop, [data-popover-trigger], .tb-name')) return
      setPopover(null)
    }
    document.addEventListener('pointerdown', outside)
    return () => document.removeEventListener('pointerdown', outside)
  }, [popover])
  // Unsaved work in any open model, shown or hidden, arms the unload warning.
  useEffect(() => {
    const unload = (event: BeforeUnloadEvent) => {
      if (Object.values(editStore.getState().documents).some(hasUnsavedWork)) event.preventDefault()
    }
    window.addEventListener('beforeunload', unload)
    return () => window.removeEventListener('beforeunload', unload)
  }, [])
}

/**
 * The Frame shell (spec 4): a full-bleed canvas with a title block, two
 * summoned sheets, a toolbar with its context bar, a view strip and a status
 * block. Nothing else is fixed on screen.
 */
export default function Shell({ onOpenFile, onNewIfc }: { onOpenFile: (mode: IfcOpenMode) => void; onNewIfc: () => void }) {
  useShellRules()
  useKeys()
  const { width, height, keyboard } = useWindowSize()
  const layout = shellLayout(width)
  const phone = layout === 'phone'
  const hasModels = useViewerStore(state => state.models.length > 0)
  const navAvailable = useNavAvailable()
  const navOpen = useUiStore(state => state.navTab !== null) && navAvailable
  const navTab = useUiStore(state => state.navTab ?? state.lastTab)
  const inspectorOpen = useUiStore(state => state.inspectorOpen) && hasModels
  const sheetFull = useUiStore(state => state.sheetFull)
  const planCutId = useUiStore(state => state.planCut)
  const planCut = useViewerStore(state => planCutId ? state.models.find(entry => entry.id === planCutId) : undefined)
  const context = useContextKind()
  const palette = useUiStore(state => state.popover === 'palette')
  const open = uncovered(width, height, { nav: navOpen, inspector: inspectorOpen, full: sheetFull })
  const [toolbarWidth, toolbarRef] = useWidth()
  const [contextWidth, contextRef] = useWidth()
  const [stripWidth, stripRef] = useWidth()
  // The bottom edge (A3) is one flow container: a stack row, then a
  // `1fr auto 1fr` row of view strip, bar and status block. The centre
  // column holds the context bar on the toolbar, so nothing beside it can
  // reach over it. The row spans the window, so the bar is centred in the
  // window (A1) and its side cells pad out the sheets; when a sheet would
  // cover the bar there, it spans the uncovered area instead.
  const contextMax = Math.max(120, open.right - open.left - 24)
  const barWidth = Math.max(toolbarWidth, Math.min(contextWidth, contextMax))
  const centred = (width - barWidth) / 2
  const windowCentred = centred >= open.left && centred + barWidth <= open.right
  const span = windowCentred ? { left: 0, right: width } : { left: open.left, right: open.right }
  const pad = { left: open.left - span.left, right: span.right - open.right }
  const side = (span.right - span.left - barWidth) / 2
  // A side cell too narrow for its block stacks the block above the bar;
  // the view strip first folds its chips (A3).
  const stackStatus = side - pad.right < STATUS_MIN
  const stackStrip = side - pad.left < stripWidth
  const closeSheet = useCallback(() => {
    // Closing a sheet returns focus to its tab, or for the inspector to where it was.
    const tab = uiStore.getState().navTab
    if (!tab) { closeInspector(); return }
    closeNav()
    document.querySelector<HTMLElement>(`.tb-tab[data-tab="${tab}"]`)?.focus()
  }, [])
  const contextHeight = context ? SHELL.phoneContext : 0
  const peek = phonePeek(height, SHELL.phoneToolbar + contextHeight)
  const style = {
    '--phone-sheet-bottom': `${SHELL.phoneToolbar + contextHeight}px`,
    '--phone-sheet-height': `${peek}px`,
    '--phone-status-bottom': `${SHELL.phoneToolbar + contextHeight + (navOpen || inspectorOpen ? (sheetFull ? 0 : peek) : 0)}px`,
    '--minimap-right': `${width - open.right + 12}px`,
    // The top edge stops short of the view cube at the safe frame's top-right.
    '--top-edge-right': phone ? '0px' : `${width - open.right + VIEW_CUBE_SPACE}px`,
  } as CSSProperties
  return <div className={`frame ${layout}${phone && keyboard ? ' keyboard' : ''}`} style={style}>
    <ViewportPanel onOpenFile={() => onOpenFile('replace')} onNewIfc={onNewIfc} />
    <NavigatorSheet head={phone ? <PhoneHead title={TAB_TITLE[navTab]} onClose={closeSheet} /> : undefined} />
    <InspectorSheet head={phone ? <PhoneHead title="Properties" onClose={closeSheet} /> : undefined} />
    <div className="top-edge">
      <TitleBlock onOpenFile={onOpenFile} onNewIfc={onNewIfc} />
    </div>
    <div className="bottom-edge" style={{ left: span.left, right: width - span.right }}>
      <div className="edge-stack" style={{ paddingLeft: pad.left, paddingRight: pad.right }}>
        {stackStatus && <StatusBlock />}
        {stackStrip && hasModels && <ViewStrip ref={stripRef} maxWidth={side - pad.left} folded={phone} />}
      </div>
      <div className="edge-row">
        <div className="edge-cell" style={{ paddingLeft: pad.left }}>{!stackStrip && hasModels && <ViewStrip ref={stripRef} maxWidth={side - pad.left} folded={phone} />}</div>
        <div className="edge-bar">
          {hasModels && <ContextBar ref={contextRef} maxWidth={phone ? width : contextMax} />}
          {navAvailable && <Toolbar ref={toolbarRef} />}
        </div>
        <div className="edge-cell end" style={{ paddingRight: pad.right }}>{!stackStatus && <StatusBlock />}</div>
      </div>
    </div>
    {/* 560 wide, 96 from the top, centred in the safe frame (spec 6.11); a phone gets the width under the title block. */}
    {palette && (phone
      ? <CommandPalette left={width / 2} width={width - 16} top={52} />
      : <CommandPalette left={(open.left + open.right) / 2} width={Math.min(560, open.right - open.left - 24)} top={96} />)}
    <InfoDialogs />
    <BuildDialogs />
    <ExportDialog />
    {planCut && planCutId && <Suspense fallback={null}>
      <PlanCutDialog key={planCut.id} entry={planCut} onClose={() => uiStore.setState({ planCut: null })} />
    </Suspense>}
  </div>
}
