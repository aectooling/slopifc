import { ifcClassName } from '@aectooling/slopifc-wasm'
import { ChevronDown, Ellipsis } from 'lucide-react'
import { forwardRef, useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent, type ReactNode } from 'react'
import { useShallow } from 'zustand/react/shallow'
import { useResultStore } from '../check/element-results'
import Stepper from '../check/Stepper'
import ShellFields from '../components/ShellFields'
import { useEscHint } from '../hooks/use-keys'
import { command, commandTitle, selectionIsolated, selectionLoading, typedDimension } from '../lib/commands'
import { productCategory } from '../lib/byog-preview'
import { firstInstanceForExpressID, levelNameForExpressID, metadataTextForExpressID } from '../lib/model-lookup'
import { topRung, WALK_SPEEDS, type WalkGait } from '../lib/walk-navigation'
import { useWalkStoreys } from '../lib/walk-storeys'
import { formatElevation } from '../lib/model-tree'
import { fieldsForTool } from '../lib/shell-fields'
import { useClashStore } from '../stores/clash-store'
import { authoringStore, chooseStorey, hasTypedValue, hud, isHosted, isPick, isWall, setRoomMode, useAuthoring, type Dimension } from '../stores/authoring-store'
import { openInspector, togglePopover, useUiStore } from '../stores/ui-store'
import { clipShown, cutShown, useViewerStore, viewerStore } from '../stores/viewer-store'
import { changeSpeed, currentRung, currentSpeed, useWalk, walkActions } from '../stores/walk-store'
import { buildElementName } from './build-elements'
import { SMALL_ICON } from './icons'
import { useContextKind, type ContextKind } from './shell-actions'

/**
 * A2, the overflow rule: a bar wider than its room first drops the Esc cell
 * (its text moves to the tool name's tooltip), then lets the description
 * truncate, then moves toggles and secondary fields into the ⋯ popover.
 */
type Fit = 0 | 1 | 2

/** The last cell: what the next Esc press does, after a gesture's own keys while one runs. */
function Esc({ fit, keys = false }: { fit: Fit; keys?: boolean }) {
  const hint = useEscHint()
  if (!hint || fit > 0) return null
  return <span className="c esc">{keys && hint !== 'Esc close' ? `Tab next · Enter apply · ${hint}` : hint}</span>
}


/** The first cell: the tool's name, carrying the Esc hint as its tooltip once the hint cell is dropped. */
function Name({ children, fit }: { children: string; fit: Fit }) {
  const hint = useEscHint()
  return <span className="c" title={fit > 0 && hint ? hint : undefined}><span className="lbl">{children}</span></span>
}

/** The live dimension of a drawing or a dragged grip, written straight to the DOM by the overlay. */
function Readout() {
  return <output ref={hud} className="c data readout" aria-live="off" />
}

const WALK_HINTS: Record<WalkGait, readonly (readonly [string, string])[]> = {
  walk: [['Shift', 'run'], ['Click', 'go there'], ['E', 'fly']],
  fly: [['Shift', 'boost'], ['Click', 'go near'], ['Q', 'land']],
}
/** A bar button must not keep the keyboard: W, A, S and D belong to the view. */
const toView = () => document.querySelector<HTMLElement>('.frame-canvas')?.focus({ preventScroll: true })

/** The storey underfoot, and the menu to go to another. */
function StoreyMenu() {
  const { list, current } = useWalkStoreys()
  const open = useUiStore(state => state.popover === 'menu:storey')
  const menu = useRef<HTMLDivElement>(null)
  useEffect(() => { if (open) menu.current?.querySelector<HTMLElement>('[aria-checked="true"], button')?.focus() }, [open])
  if (list.length < 2) return null
  const keys = (event: KeyboardEvent) => {
    const step = event.key === 'ArrowDown' ? 1 : event.key === 'ArrowUp' ? -1 : 0
    if (!step) return
    event.preventDefault()
    const items = [...menu.current?.querySelectorAll<HTMLElement>('button') ?? []]
    items[(items.indexOf(document.activeElement as HTMLElement) + step + items.length) % items.length]?.focus()
  }
  return <span className="c storey">
    <button type="button" aria-label="Storey" aria-haspopup="menu" aria-expanded={open} data-popover-trigger="menu:storey" title="Storey  PageUp, PageDown" onClick={() => togglePopover('menu:storey')}>
      <span className="ell">{current?.label || 'Storey'}</span><ChevronDown {...SMALL_ICON} /></button>
    {open && <div ref={menu} role="menu" aria-label="Storeys" className="pop menu storey-menu" onKeyDown={keys}>
      {[...list].reverse().map(storey => <button key={storey.key} type="button" role="menuitemradio" aria-checked={storey === current} tabIndex={-1} className="menu-item"
        onClick={() => { togglePopover('menu:storey'); walkActions.goToElevation?.(storey.elevation); toView() }}>{storey.label || 'Unnamed'}<span className="k">{formatElevation(storey.ifcElevation)}</span></button>)}
    </div>}
  </span>
}

/** Walk (spec 3.6): on foot or flying, how fast, what the keys do, and the storey. The toolbar names the tool. */
function Walk({ fit }: { fit: Fit }) {
  const locked = useViewerStore(state => state.walkPointerLocked)
  const gait = useWalk(state => state.gait)
  const rung = useWalk(currentRung)
  const speed = useWalk(currentSpeed)
  const boost = useWalk(state => state.boost)
  const dragLook = useWalk(state => state.dragLook)
  const top = topRung(gait)
  const hint = useEscHint()
  const change = (delta: number) => { changeSpeed(delta); toView() }
  const move = (next: WalkGait) => { walkActions.setGait?.(next); toView() }
  return <>
    <span className="c" title={fit > 0 && hint ? hint : undefined}><span className="seg" role="group" aria-label="Movement">
      <button type="button" aria-pressed={gait === 'walk'} title="On foot: walls and edges stop you" onClick={() => move('walk')}>Walk</button>
      <button type="button" aria-pressed={gait === 'fly'} title="Through the air and through walls  E" onClick={() => move('fly')}>Fly</button>
    </span></span>
    <span className="c speed" role="group" aria-label="Speed" title="Speed  wheel">
      <button type="button" aria-label="Slower" disabled={rung === 0} onClick={() => change(-1)}>−</button>
      <span className="ladder" aria-hidden="true">{WALK_SPEEDS.slice(0, top + 1).map((value, i) => <i key={value} className={i <= rung ? 'on' : ''} style={{ height: 4 + i * 10 / top }} />)}</span>
      <output className={boost ? 'data boost' : 'data'}>{speed} m/s</output>
      <button type="button" aria-label="Faster" disabled={rung === top} onClick={() => change(1)}>+</button>
    </span>
    {fit < 2 && <span className="c walk-hints">{locked
      ? WALK_HINTS[gait].map(([key, action]) => <span key={key}><kbd>{key}</kbd> {action}</span>)
      : dragLook ? 'Drag to look · Click to go there' : 'Click the view to look around'}</span>}
    <StoreyMenu />
    <Esc fit={fit} />
  </>
}

function Measure({ fit }: { fit: Fit }) {
  const kind = useViewerStore(state => state.measureKind)
  const setKind = viewerStore.getState().setMeasureKind
  return <>
    <Name fit={fit}>Measure</Name>
    <span className="c"><span className="seg" role="group" aria-label="Measure mode">
      <button type="button" aria-pressed={kind === 'floating'} aria-label="Measure open space along X, Y, and Z" onClick={() => setKind('floating')}>Clear span</button>
      <button type="button" aria-pressed={kind === 'face'} aria-label="Measure from a face or edge" onClick={() => setKind('face')}>Face or edge</button>
    </span></span>
    <span className="c fill" role="status"><span className="ell mute">{kind === 'floating'
      ? 'Hover a surface for clear X / Y / Z spans'
      : 'Hover a face for clear spans · edges show full length'}</span></span>
    <Esc fit={fit} />
  </>
}

function Section({ fit }: { fit: Fit }) {
  const bounds = useViewerStore(state => clipShown(state) ? state.cropBounds : null)
  const cut = useViewerStore(cutShown)
  const canFit = useViewerStore(state => state.selectedGridAxes.size + state.selectedLevels.size > 0 || (!selectionLoading() && state.models.some(entry => entry.visible && entry.selected.size > 0)))
  const outlinesUnavailable = useViewerStore(state => state.models.some(entry => {
    if (!entry.visible) return false
    const data = entry.model.sceneRenderData ?? entry.model.snapshot.renderData
    return data !== undefined && data.instances.count > 0 && (data.vertexChunks.length === 0 || data.indexChunks.length === 0)
  }))
  const viewer = viewerStore.getState()
  return <>
    <Name fit={fit}>Section</Name>
    <span className="c fill" title="Click a box face, then drag its arrow"><span className="ell data">{bounds
      ? <>{[bounds.sizeX, bounds.sizeZ, bounds.sizeY].map(size => size.toFixed(2)).join(' × ')} <span className="mute">m</span></>
      : cut ? <span className="mute">Viewpoint cut</span> : <span className="mute">No cut</span>}
      {outlinesUnavailable && cut && <span className="mute"> · Cut outlines unavailable on streamed model</span>}
    </span></span>
    <button type="button" className="c" disabled={!canFit} title="Crop to the selected elements, or to the selected grids and levels" onClick={viewer.fitSection}>Fit to selection</button>
    <button type="button" className="c" onClick={viewer.resetSection}>Reset</button>
    <button type="button" className="c" disabled={!cut} onClick={viewer.clearSection}>Remove cut</button>
    <Readout />
    <Esc fit={fit} />
  </>
}

/** A dimension of the element being built, in model units. Esc reverts the field. */
function DimensionField({ field, label, scale, unit }: { field: keyof ReturnType<typeof authoringStore.getState>['defaults']; label: string; scale: number; unit?: string }) {
  const value = useAuthoring(state => state.defaults[field])
  const shown = String(Number((value / scale).toPrecision(10)))
  const revert = (input: HTMLInputElement) => { input.value = shown }
  return <label className="c"><span>{label}</span><input className="inp num" type="number" min="0" step="any" key={`${scale}:${value}`} defaultValue={shown}
    onBlur={event => {
      const next = event.target.valueAsNumber
      if (Number.isFinite(next) && (field.toLowerCase().endsWith('sill') ? next >= 0 : next > 0)) authoringStore.setState(state => ({ defaults: { ...state.defaults, [field]: next * scale } }))
      else revert(event.target)
    }}
    onKeyDown={(event: KeyboardEvent<HTMLInputElement>) => {
      if (event.key === 'Enter') event.currentTarget.blur()
      if (event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); revert(event.currentTarget); event.currentTarget.blur() }
    }} /><span className="mute">{unit}</span></label>
}

const FIELD_LABEL: Record<Dimension, string> = { length: 'Length', height: 'Height', thickness: 'Thickness', width: 'Width', offset: 'Offset', sill: 'Sill' }

function Workplane() {
  const shown = useAuthoring(state => state.showWorkplane)
  return <label className="c"><input type="checkbox" checked={shown} onChange={e => authoringStore.setState({ showWorkplane: e.target.checked })} /> Workplane</label>
}

function Snap() {
  const s = useAuthoring(useShallow(({ tool, snapWorkplane, roomMode }) => ({ tool, snapWorkplane, roomMode })))
  if (isHosted(s.tool) || (s.tool === 'room' && s.roomMode === 'detect')) return null
  return <label className="c"><input type="checkbox" checked={s.snapWorkplane}
    onChange={e => authoringStore.setState({ snapWorkplane: e.target.checked })} /> Snap to grid</label>
}

/** Tool settings: the workplane toggle, and once the bar is short of room (A2) its dimensions and snap. */
function More({ fit, dims }: { fit: Fit; dims: ReactNode }) {
  const s = useAuthoring(useShallow(({ tool, roomMode, shell, plane }) => ({ tool, roomMode, shell, scale: plane?.frame.m ?? 1 })))
  const open = useUiStore(state => state.popover === 'settings')
  const detect = s.tool === 'room' && s.roomMode === 'detect'
  const settings = detect ? ['name', 'longName'] as const : fieldsForTool[s.tool]
  const short = fit >= 2
  return <span className="c more">
    <button type="button" className="ib" aria-label="Tool settings" title="Tool settings" aria-haspopup="dialog" aria-expanded={open} data-popover-trigger="settings"
      onClick={() => togglePopover('settings')}><Ellipsis {...SMALL_ICON} size={16} /></button>
    {open && <div className="pop settings-pop" role="dialog" aria-label="Tool settings">
      {short && <div className="toggles">{dims}</div>}
      <div className="toggles"><Workplane />{short && <Snap />}</div>
      {settings && <div className="fields" key={s.tool + s.roomMode}><ShellFields fields={[...settings]} values={s.shell} scale={s.scale}
        onChange={(key, value) => authoringStore.setState(state => ({ shell: { ...state.shell, [key]: value } }))} /></div>}
    </div>}
  </span>
}

function Build({ fit }: { fit: Fit }) {
  const s = useAuthoring(useShallow(({ model, plane, storey, tool, error, start, host, field, buffer, locked, roomMode, roomStatus, gableRect, notice, hostError, unrecognised, pickSource }) =>
    ({ model, plane, storey, tool, error, start, host, field, buffer, locked, roomMode, roomStatus, gableRect, notice, hostError, unrecognised: unrecognised?.message, pickSource })))
  const menuOpen = useUiStore(state => state.popover === 'build')
  const element = buildElementName(s.tool)
  const m = s.plane?.frame.m
  const drawing = s.tool !== 'select' && !isPick(s.tool)
  // A started wall, or a door or window over its host: Tab, Enter and typed dimensions apply.
  const gesture = typedDimension(s)
  const typed = hasTypedValue(s)
  const dims = isWall(s.tool) ? [['thickness', 'Thickness'], ['height', 'Height']] as const
    : s.tool === 'place-door' ? [['doorWidth', 'Width'], ['doorHeight', 'Height'], ['doorSill', 'Sill']] as const
      : s.tool === 'place-window' ? [['width', 'Width'], ['windowHeight', 'Height'], ['sill', 'Sill']] as const : [] as const
  const message = s.error || s.notice || s.hostError || s.roomStatus || s.unrecognised
    // A pick started from the inspector (Join end…, Clip to roof…) says what to click.
    || (s.tool === 'join-wall' ? `Click the wall that #${s.pickSource} should meet` : s.tool === 'clip-roof' ? `Click the roof to clip #${s.pickSource} to` : '')
    || (s.tool === 'gable-roof' ? s.gableRect ? 'Move toward a side to set the ridge · Click or Enter create' : 'Draw the outline, then pick the ridge' : '')
    || (!s.model ? 'Opening the model for editing…' : s.tool === 'select' ? 'Choose what to build' : '')
  const fields = m ? dims.map(([field, label]) => <DimensionField key={field} field={field} label={label} scale={m} unit={s.plane?.unit} />) : null
  return <>
    <Name fit={fit}>Build</Name>
    <button type="button" className="c" aria-haspopup="menu" aria-expanded={menuOpen} title="Build menu" data-popover-trigger="build" onClick={() => togglePopover('build')}>
      {element ?? 'Element'}<ChevronDown {...SMALL_ICON} /></button>
    {s.model && <label className="c"><span>Storey</span><select className="inp sel" aria-label="Active storey" value={s.storey ?? ''} onChange={e => { chooseStorey(Number(e.target.value)); e.currentTarget.blur() }}>
      {s.model.levels.map(level => <option key={level.expressID} value={level.expressID}>{level.name}</option>)}
    </select></label>}
    {s.tool === 'room' && <span className="c"><span className="seg" role="group" aria-label="Room mode">
      {([['detect', 'Click inside'], ['sketch', 'Sketch outline']] as const).map(([mode, label]) => <button key={mode} type="button" aria-pressed={s.roomMode === mode}
        onClick={e => { setRoomMode(mode); e.currentTarget.blur() }}>{label}</button>)}
    </span></span>}
    {drawing && m && fit < 2 && fields}
    {drawing && m && fit < 2 && <Snap />}
    {gesture && m && <span className="c typed-cell"><span>{s.locked !== null ? `Locked ${FIELD_LABEL[s.field === 'offset' || s.field === 'length' ? s.field : 'length'].toLowerCase()} ${s.locked} · ` : ''}{FIELD_LABEL[s.field]}</span>
      <span className="typed">{s.buffer}<span className="caret" aria-hidden="true" /></span><span className="mute">{s.plane?.unit}</span></span>}
    {/* The typed field already shows the value the readout would repeat. */}
    {!typed && <Readout />}
    {message && <span className="c fill" role="status" title={message} {...(s.notice && message === s.notice ? { 'data-authoring-notice': '' } : {})}><span className="ell">{message}</span></span>}
    {drawing && m && <More fit={fit} dims={fields} />}
    <Esc fit={fit} keys={gesture && !!m} />
  </>
}

/** What is selected: one element by class, name, storey and id; several by count and class. */
function selectionSummary(models: ReturnType<typeof viewerStore.getState>['models'], primary: ReturnType<typeof viewerStore.getState>['primarySelection']) {
  const count = models.reduce((sum, entry) => sum + entry.selected.size, 0)
  if (count === 1 && primary) {
    const entry = models.find(item => item.id === primary.modelId)
    const category = entry ? productCategory(entry.model, primary.expressID) : undefined
    const instance = entry ? firstInstanceForExpressID(entry.model, primary.expressID) : undefined
    const storey = entry ? levelNameForExpressID(entry.model, instance?.levelExpressID) : undefined
    const name = entry
      ? (entry.model.liveIdentity?.get(primary.expressID)?.Name ?? metadataTextForExpressID(entry.model, primary.expressID, 'Name') ?? '')
      : ''
    return { count, title: ifcClassName(category ?? 'Element'), detail: entry?.model.streaming ? 'Details after loading' : [name, storey].filter(Boolean).join(' · '), id: `#${primary.expressID}` }
  }
  const classes = new Map<string, number>()
  for (const entry of models) for (const id of entry.selected) {
    const name = ifcClassName(productCategory(entry.model, id) ?? 'Element')
    classes.set(name, (classes.get(name) ?? 0) + 1)
  }
  const detail = [...classes].sort((a, b) => b[1] - a[1]).map(([name, n]) => `${name} ${n}`).join(' · ')
  return { count, title: `${count} elements`, detail, id: '' }
}

function Selection({ fit }: { fit: Fit }) {
  const { models, primary, ghost } = useViewerStore(useShallow(state => ({ models: state.models, primary: state.primarySelection, ghost: state.ghost })))
  const summary = selectionSummary(models, primary)
  const sceneBusy = models.some(entry => entry.visible && entry.model.sceneStatus && entry.model.sceneStatus.kind !== 'current')
  // Read on each render: the component re-renders with the models.
  const isolated = selectionIsolated(), loading = selectionLoading()
  const viewer = viewerStore.getState()
  const hint = useEscHint()
  return <>
    <button type="button" className="c fill sel-cell" aria-label={`Selected: ${summary.title}${summary.id ? ` ${summary.id}` : ''}`} title={fit > 0 && hint ? `Properties  P · ${hint}` : 'Properties  P'} onClick={openInspector}>
      <span className="sq sel" aria-hidden="true" /><span className="strong">{summary.title}</span>
      {summary.detail && <span className="ell mute">{summary.detail}</span>}
      {summary.id && <span className="data mute">{summary.id}</span>}
    </button>
    <button type="button" className="c" disabled={sceneBusy || loading} onClick={viewer.requestFocusSelected}>Zoom</button>
    <button type="button" className="c" disabled={loading} aria-pressed={isolated} title={commandTitle('view.isolate')} onClick={() => command('view.isolate').run()}>Isolate</button>
    <button type="button" className="c" disabled={loading} title={commandTitle('view.hide')} onClick={() => command('view.hide').run()}>Hide</button>
    <button type="button" className="c" disabled={loading} aria-pressed={ghost} title={commandTitle('view.ghost')} onClick={() => command('view.ghost').run()}>Ghost others</button>
    <Readout />
    <Esc fit={fit} />
  </>
}

/** Selected grid axes and levels; Section ▸ Fit to selection crops to them (A6). */
function Datums({ fit }: { fit: Fit }) {
  const model = useViewerStore(state => state.model)
  const grids = useViewerStore(state => state.selectedGridAxes.size)
  const selectedLevels = useViewerStore(state => state.selectedLevels)
  const levels = model?.levels.filter(item => selectedLevels.has(item.expressID)) ?? []
  const text = levels.length === 1 && grids === 0
    ? levels[0]?.name ?? 'Level'
    : `${grids} grid${grids === 1 ? '' : 's'}, ${selectedLevels.size} level${selectedLevels.size === 1 ? '' : 's'}`
  return <>
    <span className="c fill"><span className="sq sel" aria-hidden="true" /><span className="ell">{text}</span></span>
    <Esc fit={fit} />
  </>
}

/** An authored project with no geometry yet: the bar says where to start. */
function Empty() {
  return <span className="c fill" role="status"><span className="ell">This project has no geometry. Choose Build.</span></span>
}

const BARS: Record<ContextKind, (props: { fit: Fit }) => ReactNode> = { build: Build, walk: Walk, measure: Measure, section: Section, result: Stepper, selection: Selection, datums: Datums, empty: Empty }
const LABEL: Partial<Record<ContextKind, string>> = { build: 'Authoring tools', result: 'Result stepper' }

/** The context bar on the toolbar (spec 6.3): one line that names the tool or the selection, its options, and the next Esc step. */
const ContextBar = forwardRef<HTMLDivElement, { maxWidth: number }>(function ContextBar({ maxWidth }, ref) {
  const kind = useContextKind()
  const content = useAuthoring(state => `${state.tool}:${state.roomMode}:${hasTypedValue(state)}`)
  const selected = useViewerStore(state => state.models.reduce((count, entry) => count + entry.selected.size, 0))
  const clashKey = useClashStore(state => state.focus?.entry.key), resultKey = useResultStore(state => state.focus?.key)
  const result = clashKey ?? resultKey
  const walk = useWalk(state => `${state.gait}:${state.dragLook}`), locked = useViewerStore(state => state.walkPointerLocked), storey = useWalkStoreys().current?.key
  const [readout, setReadout] = useState(false)
  const [fit, setFit] = useState<Fit>(0)
  const own = useRef<HTMLDivElement | null>(null)
  // Start from the full bar whenever the room or the content changes, then step down while it overflows.
  const key = `${maxWidth}:${kind}:${content}:${selected}:${readout}:${result}${kind === 'walk' ? `:${walk}:${locked}:${storey}` : ''}`
  useLayoutEffect(() => { setFit(0) }, [key])
  useLayoutEffect(() => {
    const bar = own.current
    if (bar && fit < 2 && bar.scrollWidth > bar.clientWidth + 1) setFit(level => Math.min(2, level + 1) as Fit)
  }, [fit, key])
  // The readout is written straight to the DOM while a gesture runs: refit when it appears, grows or clears.
  useEffect(() => {
    const bar = own.current
    if (!bar) return
    const observer = new MutationObserver(() => {
      setReadout(!!bar.querySelector('.readout')?.textContent)
      if (bar.scrollWidth > bar.clientWidth + 1) setFit(level => Math.min(2, level + 1) as Fit)
    })
    observer.observe(bar, { subtree: true, childList: true, characterData: true })
    return () => observer.disconnect()
  }, [kind])
  if (!kind) return null
  const Bar = BARS[kind]
  return <div ref={element => { own.current = element; if (typeof ref === 'function') ref(element); else if (ref) ref.current = element }}
    className="ctx" role="group" aria-label={LABEL[kind] ?? 'Context'} data-fit={fit} style={{ maxWidth }}>
    <Bar fit={fit} />
  </div>
})
export default ContextBar
