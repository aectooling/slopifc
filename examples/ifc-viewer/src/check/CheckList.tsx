import { ChevronDown, X } from 'lucide-react'
import { useEffect, useRef } from 'react'
import ClashPanel from '../components/ClashPanel'
import type { CheckHealth } from '../lib/check-health'
import { endCheck, leaveCheck, startCheck } from '../shell/shell-actions'
import { ICON } from '../shell/icons'
import { openArchive } from '../stores/bcf-store'
import { useClashStore } from '../stores/clash-store'
import { useIdsStore } from '../stores/ids-store'
import { openCheck, useUiStore, type CheckRoute } from '../stores/ui-store'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import GeometryCheck from './GeometryCheck'
import IdsCheck from './IdsCheck'
import Menu from './Menu'
import TopicsCheck from './TopicsCheck'
import { useChecks } from './use-checks'
import './check.css'

/** The row Back returns focus to (spec 3.4). */
let returnTo: string | null = null

function Glyph({ glyph }: { glyph: CheckHealth['glyph'] }) {
  if (glyph === 'pass') return <span className="tick" aria-hidden="true">✓</span>
  return <span className={`sq ${glyph === 'stale' ? 'dash' : glyph}`} aria-hidden="true" />
}

/** A check row (spec 6.6): glyph, title, open count; then one line of detail. A stale check has a dashed frame. */
function CheckRow({ id, route, health, testId, disabled, onDelete }: { id: string; route: CheckRoute; health: CheckHealth; testId?: string; disabled?: boolean; onDelete?: () => void }) {
  const open = () => {
    if (testId) useClashStore.getState().chooseTest(testId)
    startCheck(route)
    // Opening Clash before any test exists creates the default test: Back returns to its row.
    returnTo = route === 'clash' ? `clash:${useClashStore.getState().testId}` : id
  }
  const attention = health.count > 0 && (health.glyph === 'fail' || health.stale)
  // A status word (STALE, PASS, FAIL…) leads the detail in ink.
  const lead = /^[A-Z]{4,}(?= ·|$)/.exec(health.detail)?.[0]
  return <div className={`check-item${health.stale ? ' stale' : ''}`} data-key={id}>
    <button type="button" className="check-row" data-check={route} data-test={testId} data-glyph={health.glyph} disabled={disabled} onClick={open}>
      <span className="l1"><Glyph glyph={health.glyph} /><span className="t">{health.title}</span><span className={`cnt ${attention ? 'att' : 'neu'}`}>{health.count}</span></span>
      <span className="l2 block">{lead ? <><b>{lead}</b>{health.detail.slice(lead.length)}</> : health.detail}</span>
    </button>
    {onDelete && <button type="button" className="ib check-del" aria-label={`Delete ${health.title.replace(/^Clash · /, '')}`} title="Delete test" onClick={onDelete}><X {...ICON} size={14} /></button>}
  </div>
}

/** The Check tab's list (spec 3.4): one row per clash test, then IDS, Geometry coverage and Topics. */
export function CheckList() {
  const checks = useChecks()
  const root = useRef<HTMLDivElement>(null)
  useEffect(() => {
    const key = returnTo
    returnTo = null
    if (key) root.current?.querySelector<HTMLButtonElement>(`[data-key="${CSS.escape(key)}"] .check-row`)?.focus()
  }, [])
  return <div ref={root} className="check-list" role="list" aria-label="Checks">
    {checks.map(({ id, route, health, testId, runnable: can }) => <div role="listitem" key={id}>
      <CheckRow id={id} route={route} testId={testId} health={health} disabled={!can}
        onDelete={testId && !can ? () => useClashStore.getState().removeTest(testId) : undefined} />
    </div>)}
  </div>
}

/** Runs every clash test, then re-runs a loaded IDS file. Coverage and topics have nothing to run. */
async function runAll() {
  const clash = useClashStore.getState()
  // The first run of the session creates the default test, as opening Clash does.
  if (!clash.tests.length) clash.open()
  await useClashStore.getState().runAll()
  const ids = useIdsStore.getState()
  if (ids.source && ids.modelId && !ids.busy) await ids.run()
}

function ListHeader() {
  const running = useClashStore(s => s.phase === 'running')
  const idsBusy = useIdsStore(s => !!s.busy)
  const activeModelId = useViewerStore(s => s.activeModelId)
  const idsInput = useRef<HTMLInputElement>(null), bcfInput = useRef<HTMLInputElement>(null)
  const addTest = () => {
    const store = useClashStore.getState(), had = store.tests.length > 0
    store.open()
    if (had) store.addTest()
    returnTo = `clash:${useClashStore.getState().testId}`
    openCheck('clash')
  }
  return <div className="sheet-ctl check-ctl">
    <button type="button" className="btn-s sm" disabled={running || idsBusy} onClick={() => void runAll()}>Run all</button>
    <span className="grow" />
    <Menu label="Add" trigger={<>Add<ChevronDown size={12} strokeWidth={1.5} /></>} title="Add a check" items={[
      { label: 'Clash test', disabled: running, run: addTest },
      { label: 'IDS file…', disabled: !activeModelId || idsBusy, run: () => idsInput.current?.click() },
      { label: 'BCF archive…', run: () => bcfInput.current?.click() },
    ]} />
    <input ref={idsInput} type="file" accept=".ids,.xml" hidden aria-label="Add IDS file" onChange={event => {
      const file = event.target.files?.[0], id = viewerStore.getState().activeModelId
      event.target.value = ''
      if (!file || !id) return
      if (useIdsStore.getState().modelId !== id) useIdsStore.getState().open(id)
      // The run drops the old report first, so the drill-in never opens onto it.
      void useIdsStore.getState().run(file)
      returnTo = 'ids'
      openCheck('ids')
    }} />
    <input ref={bcfInput} type="file" accept=".bcfzip" hidden aria-label="Add BCF archive" onChange={event => {
      const file = event.target.files?.[0]
      event.target.value = ''
      if (!file) return
      returnTo = 'topics'
      void openArchive(file).then(() => startCheck('topics'), error => viewerStore.setState({ error: error instanceof Error ? error.message : String(error) }))
    }} />
  </div>
}

/** The Check tab: the list, or one check drilled into (spec 3.4). Every check has the same head, rows, stepper and footer. */
export default function CheckTab() {
  const route = useUiStore(state => state.checkRoute)
  const back = leaveCheck
  if (!route) return <><ListHeader /><div className="sheet-scroll"><CheckList /></div></>
  const end = () => endCheck(route)
  if (route === 'clash') return <ClashPanel onBack={back} onEnd={end} />
  if (route === 'ids') return <IdsCheck onBack={back} onEnd={end} />
  if (route === 'geometry') return <GeometryCheck onBack={back} onEnd={end} />
  return <TopicsCheck onBack={back} onEnd={end} />
}
