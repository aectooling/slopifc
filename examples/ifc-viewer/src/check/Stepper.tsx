import type { ReactNode } from 'react'
import { ChevronLeft, ChevronRight, Ellipsis } from 'lucide-react'
import { useShallow } from 'zustand/react/shallow'
import { useEscHint } from '../hooks/use-keys'
import { markerLabel } from '../lib/clash-viewer'
import { SMALL_ICON } from '../shell/icons'
import { useClashStore } from '../stores/clash-store'
import { togglePopover, useUiStore } from '../stores/ui-store'
import { useIdsStore } from '../stores/ids-store'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import { clashElementA, clashNotice, editClashElement, memberDetail, memberName } from './clash-text'
import { noticeFor, resultOrder, stepResult, useResultStore } from './element-results'

function Ghost() {
  const ghost = useViewerStore(state => state.ghost)
  return <label className="c"><input type="checkbox" checked={ghost} onChange={e => viewerStore.getState().setGhost(e.target.checked)} /> Ghost others</label>
}

function Toggles() {
  const section = useClashStore(state => state.section)
  return <>
    <Ghost />
    <label className="c"><input type="checkbox" checked={section} onChange={e => useClashStore.setState({ section: e.target.checked })} /> Section</label>
  </>
}

/** The ⋯ that holds the toggles when the bar is short of room (A2 level 2). */
function More({ children }: { children: ReactNode }) {
  const settings = useUiStore(state => state.popover === 'settings')
  return <span className="c more">
    <button type="button" className="ib" aria-label="Result view settings" title="Ghost others" aria-haspopup="dialog" aria-expanded={settings} data-popover-trigger="settings"
      onClick={() => togglePopover('settings')}><Ellipsis {...SMALL_ICON} size={16} /></button>
    {settings && <div className="pop settings-pop" role="dialog" aria-label="Result view settings"><div className="toggles">{children}</div></div>}
  </span>
}

const SOURCE_LABEL = { ids: 'IDS', geometry: 'Geometry' } as const

/**
 * The stepper for a result that is one element (an IDS failure, a geometry
 * issue): `IDS 1 / 5 ‹ ›`, the element and why, and Ghost others. The
 * arrows and N step only while the check is open and its results are
 * current: a stale IDS report keeps its focus on screen but steps nowhere.
 * The words after the name are `noticeFor`'s, as Properties shows them: the
 * failure reason only while it still fails, else stale or resolved, muted.
 */
function ElementStepper({ fit }: { fit: 0 | 1 | 2 }) {
  const focus = useResultStore(state => state.focus)
  const route = useUiStore(state => state.checkRoute)
  const hint = useEscHint()
  // The order is read from the stores below: these re-render the bar when it changes.
  useIdsStore(useShallow(state => [state.result, state.stale, state.busy]))
  useViewerStore(state => state.models)
  useResultStore(useShallow(state => [state.grouping, state.filter]))
  if (!focus) return null
  const { short, tone } = noticeFor(focus)
  const order = route === focus.source ? resultOrder(focus.source) : []
  const at = order.findIndex(item => item.key === focus.key)
  const step = (delta: 1 | -1) => stepResult(focus.source, delta)
  return <>
    <span className="c" title={fit > 0 && hint ? hint : undefined}><span className="lbl">{SOURCE_LABEL[focus.source]} {at < 0 ? '–' : `${at + 1} / ${order.length}`}</span></span>
    <button type="button" className="c ib" aria-label="Previous result" title="Previous  Shift N" disabled={!order.length} onClick={() => step(-1)}><ChevronLeft {...SMALL_ICON} size={16} /></button>
    <button type="button" className="c ib" aria-label="Next result" title="Next  N" disabled={!order.length} onClick={() => step(1)}><ChevronRight {...SMALL_ICON} size={16} /></button>
    <span className="c fill" title={`${focus.label} · ${short}`}>
      {/* A live failure has the fail square; stale, checking and resolved read muted without one. */}
      {tone === 'fail' && <span className="sq fail" aria-hidden="true" />}
      <span className="ell">{focus.label} <span className="mute">· {short}</span></span>
    </span>
    {fit < 2 ? <Ghost /> : <More><Ghost /></More>}
    {hint && fit === 0 && <span className="c esc">{hint}</span>}
  </>
}

/** The context bar while a result is focused (spec 3.8): a clash, or a one-element result. */
export default function Stepper({ fit }: { fit: 0 | 1 | 2 }) {
  const clash = useClashStore(state => !!state.focus)
  return clash ? <ClashStepper fit={fit} /> : <ElementStepper fit={fit} />
}

/**
 * The stepper (spec 3.8): the context bar while a result is focused.
 * `CLASH 3 / 12 ‹ ›`, the pair, the figure, then Ghost others, Section and
 * Edit A, and the next Esc step. N and Shift+N step too. Short of room (A2),
 * the Esc cell goes first, then the pair truncates, then the toggles move
 * into ⋯.
 */
function ClashStepper({ fit }: { fit: 0 | 1 | 2 }) {
  const { focus, order, statuses, live } = useClashStore(useShallow(state => ({ focus: state.focus, order: state.order, statuses: state.statuses[state.testId], live: state.live })))
  const hint = useEscHint()
  if (!focus) return null
  // The row as it is now: a re-check may have resolved it since it was focused.
  const entry = statuses?.entries.get(focus.entry.key) ?? focus.entry
  const at = order.indexOf(entry.key)
  const resolved = entry.status === 'resolved'
  const step = (delta: 1 | -1) => useClashStore.getState().step(delta)
  const { reason } = clashElementA(entry)
  const position = at < 0 ? markerLabel(entry.marker) : `${at + 1} / ${order.length}`
  // The figure only while the run is live, as Properties reads it (clashNotice); else a muted word.
  const { short } = clashNotice(entry, 'a', live)
  return <>
    <span className="c" title={fit > 0 && hint ? hint : undefined}>{fit < 2 ? <span className="lbl">Clash {position}</span> : <span className={`tag${resolved ? ' resolved' : ''}`} data-status="focus">{markerLabel(entry.marker)}</span>}</span>
    <button type="button" className="c ib" aria-label="Previous clash" title="Previous  Shift N" disabled={!live || (order.length < 2 && at >= 0)} onClick={() => step(-1)}><ChevronLeft {...SMALL_ICON} size={16} /></button>
    <button type="button" className="c ib" aria-label="Next clash" title="Next  N" disabled={!live || (order.length < 2 && at >= 0)} onClick={() => step(1)}><ChevronRight {...SMALL_ICON} size={16} /></button>
    {/* Shortest (A2 level 2) the marker tag names the clash: the pair would be two bare squares. */}
    {fit < 2 && <span className="c fill pair" title={`${memberDetail(entry.finding.a)} × ${memberDetail(entry.finding.b)}`}>
      <span className={`sq ${resolved ? 'out' : 'fail'}`} aria-hidden="true" /><span className="ell">{memberName(entry.finding.a)}</span>
      <span className="mute">×</span>
      <span className={`sq ${resolved ? 'out' : 'failt'}`} aria-hidden="true" /><span className="ell">{memberName(entry.finding.b)}</span>
    </span>}
    <span className={`c data${fit < 2 ? '' : ' fill'}${live ? '' : ' mute'}`}>{short}</span>
    {fit < 2 && <Toggles />}
    <button type="button" className="c strong" disabled={!!reason} title={reason ?? 'Select element A and open Properties'} onClick={() => editClashElement(entry, live)}>Edit A</button>
    {fit >= 2 && <More><Toggles /></More>}
    {hint && fit === 0 && <span className="c esc">{hint}</span>}
  </>
}
