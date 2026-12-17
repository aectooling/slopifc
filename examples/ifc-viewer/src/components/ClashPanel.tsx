import { ChevronDown, ChevronLeft, ChevronRight, Ellipsis, X } from 'lucide-react'
import { useEffect, useMemo, useRef, useState } from 'react'
import { useShallow } from 'zustand/react/shallow'
import Menu from '../check/Menu'
import ResultRow from '../check/ResultRow'
import { clashFigure, editClashElement, memberDetail, memberName } from '../check/clash-text'
import { resultListKeys } from '../check/result-keys'
import { clashRule, clashTestState, staleReason } from '../lib/check-health'
import { clashJson, elementLabel, groupRows, markerLabel, NO_STATUSES, STATUS_LABEL, type ClashEntry, type ClashFilter, type ClashGroup, type ClashTest } from '../lib/clash-viewer'
import { downloadBlob } from '../lib/geometry-export'
import { activeTest, useClashStore } from '../stores/clash-store'
import { editStore, useEditStore } from '../stores/edit-store'
import { useViewerStore } from '../stores/viewer-store'
import { closeNav } from '../stores/ui-store'
import type { ViewerModel } from '../types'
import './clash.css'

const MODES: [ClashTest['mode'], string][] = [['both', 'Hard + clearance'], ['hard', 'Hard'], ['clearance', 'Clearance']]

/** Adds or removes values in the filter of one kind; values OR within a kind. */
function withValues(filters: ClashFilter[], by: ClashFilter['by'], values: (string | number)[], remove = false): ClashFilter[] {
  const old = filters.find(filter => filter.by === by)
  const current: (string | number)[] = !old ? [] : old.by === 'class' ? old.names : old.ids
  const next = remove ? current.filter(value => !values.includes(value)) : [...new Set([...current, ...values])]
  const filter = by === 'class' ? { by, names: next as string[] } : { by, ids: next as number[] }
  if (!old) return next.length ? [...filters, filter] : filters
  return next.length ? filters.map(item => item === old ? filter : item) : filters.filter(item => item !== old)
}

/** One set's filters as words: `IfcBeam, IfcColumn`, a storey, `selection 4`, or `all`. */
function filterWords(filters: readonly ClashFilter[], models: ViewerModel[], modelId: string) {
  const levels = new Map(models.find(item => item.id === modelId)?.model.levels.map(level => [level.expressID, level.name]))
  const words = filters.flatMap(filter => filter.by === 'class' ? filter.names
    : filter.by === 'storey' ? filter.ids.map(id => levels.get(id) ?? `storey #${id}`) : [`selection ${filter.ids.length}`])
  return words.length ? words.join(', ') : 'all'
}

function SetBox({ side, test, models }: { side: 'a' | 'b'; test: ClashTest; models: ViewerModel[] }) {
  const configure = useClashStore(s => s.configure)
  const spec = test[side], name = 'Set ' + side.toUpperCase()
  const entry = models.find(item => item.id === spec.model)
  const selected = entry?.selected.size ?? 0
  const levels = new Map(entry?.model.levels.map(level => [level.expressID, level.name]))
  const pool = entry ? [entry] : models.filter(m => m.id !== test.a.model)
  const classes = [...new Set(pool.flatMap(m => [...m.model.categories.keys()]))].sort()
  const update = (filters: ClashFilter[]) => configure({ [side]: { ...spec, filters } })
  const chooseModel = (model: string) => configure({ [side]: { model, filters: spec.filters.filter(filter => filter.by === 'class') } })
  const add = (value: string) => {
    const [by, item] = value.split(':') as [ClashFilter['by'], string]
    if (by === 'selection') update(withValues(spec.filters, 'selection', [...entry!.selected]))
    else update(withValues(spec.filters, by, [by === 'class' ? item : Number(item)]))
  }
  const pills = spec.filters.flatMap(filter => filter.by === 'selection'
    ? [{ label: 'Selection · ' + filter.ids.length, remove: () => update(spec.filters.filter(item => item !== filter)) }]
    : (filter.by === 'class' ? filter.names : filter.ids).map(value => ({
      label: filter.by === 'storey' ? levels.get(value as number) ?? 'Storey #' + value : String(value),
      remove: () => update(withValues(spec.filters, filter.by, [value], true)),
    })))
  return <div role="group" aria-label={name} className="clash-set">
    <span className="lbl">{side.toUpperCase()}</span>
    <select className="clash-pill" aria-label={name + ' model'} value={spec.model} onChange={e => chooseModel(e.target.value)}>
      {side === 'b' && models.length > 1 && <option value="others">All other models</option>}
      {models.map(m => <option key={m.id} value={m.id}>{m.model.name}{side === 'b' && m.id === test.a.model ? ' (within A)' : ''}</option>)}
    </select>
    {pills.map(pill => <span key={pill.label} className="clash-pill">{pill.label}
      <button type="button" aria-label={'Remove ' + pill.label + ' from ' + name} onClick={pill.remove}><X size={12} strokeWidth={1.5} /></button></span>)}
    {classes.length > 0 && <select className="clash-pill clash-add" aria-label={'Add filter to ' + name} value="" onChange={e => add(e.target.value)}>
      <option value="">{entry ? '+ class / storey / selection' : '+ class'}</option>
      <optgroup label="Class">{classes.map(c => <option key={c} value={'class:' + c}>{c}</option>)}</optgroup>
      {levels.size > 0 && <optgroup label="Storey">{[...levels].map(([id, label]) => <option key={id} value={'storey:' + id}>{label}</option>)}</optgroup>}
      {entry && <option value="selection" disabled={!selected}>Current selection ({selected})</option>}
    </select>}
  </div>
}

/** The setup line (spec 6.6): one line that expands to the form. A test that has never run opens expanded. */
function Setup({ test, models }: { test: ClashTest; models: ViewerModel[] }) {
  const configure = useClashStore(s => s.configure)
  const running = useClashStore(s => s.phase === 'running')
  const notRun = useClashStore(s => ['not-run', 'failed'].includes(clashTestState(s, test.id, id => editStore.getState().documents[id]?.revision ?? 0)))
  const [chosen, setChosen] = useState<boolean | null>(null)
  const open = chosen ?? notRun
  const modelName = (id: string) => id === 'others' ? 'all other models' : models.find(m => m.id === id)?.model.name.replace(/\.ifc$/i, '') ?? id
  const within = test.a.model === test.b.model
  return <>
    <button type="button" className="clash-setup" aria-expanded={open} aria-controls="clash-setup-form" onClick={() => setChosen(!open)}>
      <span className="lbl">A</span><span className="ell">{modelName(test.a.model)} · {filterWords(test.a.filters, models, test.a.model)}</span>
      <span className="mute">×</span>
      <span className="lbl">B</span><span className="ell">{within ? 'within A' : modelName(test.b.model)} · {filterWords(test.b.filters, models, test.b.model)} · {clashRule(test)}</span>
      <span className="grow" />{open ? <ChevronDown size={12} strokeWidth={1.5} /> : <ChevronRight size={12} strokeWidth={1.5} />}
    </button>
    {open && <form id="clash-setup-form" className="clash-form" aria-label="Clash test setup" onSubmit={event => { event.preventDefault(); void useClashStore.getState().run() }}>
      <fieldset disabled={running}>
        <label className="clash-name">Name<input value={test.name} onChange={e => configure({ name: e.target.value })} /></label>
        <SetBox side="a" test={test} models={models} />
        <SetBox side="b" test={test} models={models} />
        <div className="clash-rule">
          <span className="seg sm" role="group" aria-label="Mode">{MODES.map(([mode, label]) =>
            <button key={mode} type="button" aria-pressed={test.mode === mode} onClick={() => configure({ mode })}>{label}</button>)}</span>
        </div>
        <div className="clash-rule">
          <label>Hard tolerance (mm)<input className="inp num" required type="number" min="0" step="any" value={test.toleranceMm} onChange={e => configure({ toleranceMm: e.target.value })} /></label>
          {test.mode !== 'hard' && <label>Clearance (mm)<input className="inp num" required type="number" min="0" step="any" value={test.clearanceMm} onChange={e => configure({ clearanceMm: e.target.value })} /></label>}
        </div>
        {within && <div className="clash-rule">
          <label><input type="checkbox" checked={test.quickCheck} onChange={e => configure({ quickCheck: e.target.checked })} /> Re-check after edits</label>
          <details><summary>Exclusions</summary>
            {(['Hosted openings', 'Path connections', 'Aggregate families'] as const).map((name, i) => <label key={name}>
              <input type="checkbox" checked={!!(test.exclusionFlags & (1 << i))} onChange={() => configure({ exclusionFlags: test.exclusionFlags ^ (1 << i) })} /> {name}
            </label>)}</details>
        </div>}
      </fieldset>
    </form>}
  </>
}

/** Stale, running, failure and export lines above the results. Only a failure is an alert. */
function Notice({ test }: { test: ClashTest }) {
  const { phase, message, stale } = useClashStore(useShallow(s => ({ phase: s.phase, message: s.message, stale: s.stale })))
  const run = useClashStore(s => s.runs[test.id])
  const documents = useEditStore(s => s.documents)
  if (phase === 'running') return <p className="notice clash-note" role="status">Checking for clashes…</p>
  if (phase === 'failed') return <p className="notice clash-note" role="alert">{message}</p>
  if (stale) {
    const reason = staleReason(run, id => documents[id]?.revision ?? 0)
    return <div className="notice dash clash-note" role="status">
      <span><span className="lbl">Stale</span> · {reason === 'run again to review' && message ? message : reason}</span>
      <button type="button" className="btn-q" onClick={() => void useClashStore.getState().run()}>Re-run</button>
    </div>
  }
  const partial = run?.current && run.report.summary.partial
  if (!partial) return message ? <p className="notice clash-note" role="status">{message}</p> : null
  // A run that hit its budget can miss clashes (spec 5.1, 6.6): dashed like Stale, it never reads as complete.
  return <div className="notice dash clash-note" role="status">
    <span><span className="lbl">Partial</span> · The check stopped at its budget, so it may miss clashes. Narrow Set A or B and run it again.{message ? ` ${message}` : ''}</span>
  </div>
}

const PAGE_SIZE = 50

function Results({ test }: { test: ClashTest }) {
  const { report, stale, live, focus, select, exporting, exportBcf, checking } = useClashStore(useShallow(s => ({
    report: s.report, stale: s.stale, live: s.live, focus: s.focus, select: s.select, exporting: s.exporting, exportBcf: s.exportBcf, checking: s.checking })))
  const statuses = useClashStore(s => s.statuses[test.id] ?? NO_STATUSES)
  const entries = useMemo(() => [...statuses.entries.values()], [statuses])
  const models = useViewerStore(s => s.models)
  const [group, setGroup] = useState<ClashGroup>('all')
  const [bucket, setBucket] = useState('')
  const [kind, setKind] = useState('all')
  const [requestedPage, setRequestedPage] = useState(0)
  const list = useRef<HTMLUListElement>(null)
  const modelLabel = useMemo(() => (id: string) => {
    const index = models.findIndex(entry => entry.id === id)
    return index < 0 ? id : 'Model ' + (index + 1) + ' · ' + models[index].model.name
  }, [models])
  const groups = useMemo(() => groupRows(entries, group, kind, modelLabel), [entries, group, kind, modelLabel])
  const chosen = groups.has(bucket) ? bucket : groups.keys().next().value ?? ''
  const rows = useMemo(() => groups.get(chosen) ?? [], [groups, chosen])
  const pages = Math.max(1, Math.ceil(rows.length / PAGE_SIZE))
  // Stepping past the page turns it; a re-run or filter that shrinks the rows clamps it.
  const focusedAt = focus ? rows.findIndex(entry => entry.key === focus.entry.key) : -1
  const [followed, setFollowed] = useState<string | undefined>()
  if (focus && focus.entry.key !== followed) {
    setFollowed(focus.entry.key)
    if (focusedAt >= 0 && Math.floor(focusedAt / PAGE_SIZE) !== requestedPage) setRequestedPage(Math.floor(focusedAt / PAGE_SIZE))
  }
  const page = Math.min(requestedPage, pages - 1)
  const shown = rows.slice(page * PAGE_SIZE, (page + 1) * PAGE_SIZE)
  const shownKeys = shown.map(entry => entry.key).join('\n'), orderKeys = rows.map(entry => entry.key).join('\n')
  useEffect(() => { useClashStore.setState({ shown: shownKeys ? shownKeys.split('\n') : [], order: orderKeys ? orderKeys.split('\n') : [] }) }, [shownKeys, orderKeys])
  useEffect(() => { list.current?.querySelector('[aria-current=true]')?.scrollIntoView({ block: 'nearest' }) }, [focus, page])
  const isSelected = (entry: ClashEntry) => [entry.finding.a, entry.finding.b].some((element, side) =>
    models.find(item => item.id === entry.models[side])?.selected.has(Number(element.express_id)))
  const counts = { new: 0, active: 0, resolved: 0, hard: 0, clearance: 0 }
  for (const entry of entries) {
    counts[entry.status]++
    // Quick checks change rows, not the last full report: count what is still open.
    if (entry.status !== 'resolved') counts[entry.finding.kind]++
  }
  const footer = <div className="sheet-foot clash-foot">
    <button type="button" className="btn-q" disabled={!report || stale || exporting || checking || !entries.length} onClick={() => void exportBcf()}>Export BCF…</button>
    <button type="button" className="btn-q" disabled={!report || stale || checking} onClick={() => report && downloadBlob('clashes.json', new Blob([JSON.stringify(clashJson(report.summary, entries))], { type: 'application/json' }))}>Export JSON</button>
    <span className="grow" />
    {rows.length > 0 && <nav className="pager" aria-label="Clash pages">
      <button type="button" className="ib" aria-label="Previous page" title="Previous page" disabled={!page} onClick={() => setRequestedPage(page - 1)}><ChevronLeft size={12} strokeWidth={1.5} /></button>
      <span className="data">{page + 1} / {pages}</span>
      <button type="button" className="ib" aria-label="Next page" title="Next page" disabled={page + 1 >= pages} onClick={() => setRequestedPage(page + 1)}><ChevronRight size={12} strokeWidth={1.5} /></button>
    </nav>}
  </div>
  if (!entries.length && !report) return <><div className="sheet-scroll" />{footer}</>
  return <>
    <div className="clash-summary">
      <span className="sw"><span className="sq fail" aria-hidden="true" />New <span className="data">{counts.new}</span></span>
      <span className="sw"><span className="sq out" aria-hidden="true" />Active <span className="data">{counts.active}</span></span>
      <span className="sw resolved"><span className="tick" aria-hidden="true">✓</span>Resolved <span className="data">{counts.resolved}</span></span>
      <span className="grow" />
      <select className="mini" aria-label="Group by" value={group} onChange={e => { setGroup(e.target.value as ClashGroup); setBucket(''); setRequestedPage(0) }}>
        <option value="all">Group</option><option value="storey">Storey</option><option value="discipline">Discipline pair</option><option value="class">Class pair</option><option value="element">Element</option>
      </select>
      <select className="mini" aria-label="Kind" value={kind} onChange={e => { setKind(e.target.value); setRequestedPage(0) }}>
        <option value="all">Kind</option><option value="hard">Hard {counts.hard}</option><option value="clearance">Clearance {counts.clearance}</option>
      </select>
    </div>
    {group !== 'all' && groups.size > 0 && <div className="clash-bucket"><select className="mini" aria-label="Group" value={chosen} onChange={e => { setBucket(e.target.value); setRequestedPage(0) }}>
      {Array.from(groups, ([key, items]) => <option key={key} value={key}>{key} ({items.length})</option>)}
    </select></div>}
    <div className="sheet-scroll">
      {rows.length ? <ul ref={list} className="results" aria-label="Clash results" onKeyDown={resultListKeys}>
        {shown.map(entry => {
          const row = entry.finding, focused = focus?.entry.key === entry.key, resolved = entry.status === 'resolved'
          const label = 'Focus ' + row.kind + ' clash between ' + elementLabel(row.a) + ' and ' + elementLabel(row.b) + ', marker ' + markerLabel(entry.marker) + ', ' + STATUS_LABEL[entry.status]
          return <ResultRow key={entry.key} status={entry.status} focused={focused} selected={isSelected(entry)} disabled={!live} label={label}
            marker={<span className="tag" data-status={focused ? 'focus' : entry.status}>{markerLabel(entry.marker)}</span>}
            title={<>
              <span className="pp" title={memberDetail(row.a) + ' · ' + modelLabel(entry.models[0])}><span className={`sq ${resolved ? 'out' : 'fail'}`} aria-hidden="true" /><span className="pc">{memberName(row.a)}</span></span>
              <span className="mute">×</span>
              <span className="pp" title={memberDetail(row.b) + ' · ' + modelLabel(entry.models[1])}><span className={`sq ${resolved ? 'out' : 'failt'}`} aria-hidden="true" /><span className="pc">{memberName(row.b)}</span></span>
            </>}
            figure={clashFigure(entry)}
            detail={<><b data-status={entry.status}>{STATUS_LABEL[entry.status].toUpperCase()}</b> · {[row.a.storey, row.b.storey !== row.a.storey && row.b.storey].filter(Boolean).join(' / ') || 'No storey'}{row.b.guid ? ` · ${row.b.guid.slice(0, 10)}…` : ''}</>}
            // Activation also selects A (or B when A was deleted) and opens Properties (spec 6.7); ↑ ↓ only focus.
            onActivate={() => { if (select(entry)) editClashElement(entry, true) }} onStep={() => select(entry)}
            action={<Menu label={`More for clash ${markerLabel(entry.marker)}`} className="ib" trigger={<Ellipsis size={14} strokeWidth={1.5} />}
              items={[{ label: `Export clash ${markerLabel(entry.marker)} to BCF`, disabled: !report || stale || exporting || checking, run: () => void exportBcf(entry) }]} />} />
        })}
      </ul> : <p className="results-empty">{entries.length ? 'No clashes match this filter.'
        : report?.summary.partial ? 'No clashes found before the budget ran out.' : <><b className="pass">PASS</b> · No clashes in this test.</>}</p>}
    </div>
    {footer}
  </>
}

/** Check ▸ Clash · test (spec 3.4, 6.6): its setup line, summary, results and footer. */
export default function ClashPanel({ onBack, onEnd }: { onBack: () => void; onEnd: () => void }) {
  const state = useClashStore(useShallow(s => ({ tests: s.tests, testId: s.testId, phase: s.phase })))
  const test = activeTest(state)
  const models = useViewerStore(s => s.models)
  if (!test) return null
  const running = state.phase === 'running'
  const store = useClashStore.getState()
  return <aside id="clash-panel" aria-label="Clash detection" className="clash-panel">
    <div className="sheet-ctl drill-ctl">
      <button type="button" className="back" onClick={onBack}><ChevronLeft size={16} strokeWidth={1.5} />Checks</button>
      <span className="title" title={test.name}>{test.name}</span>
      {running ? <button type="button" className="btn-s sm" onClick={store.cancel}>Cancel</button>
        : <button type="button" className="btn-s sm" onClick={() => void store.run()}>Run</button>}
      <Menu label="Clash test actions" className="ib" trigger={<Ellipsis size={16} strokeWidth={1.5} />} items={[
        { label: 'New clash test', disabled: running, run: store.addTest },
        { label: 'Delete test', disabled: running || state.tests.length < 2, run: () => store.removeTest() },
        'rule',
        { label: 'End this check', run: onEnd },
      ]} />
      {/* Closes the sheet only: the focus, stepper and markers stay. Ending the check is in ⋯. */}
      <button type="button" className="sheet-x" aria-label="Close" title="Close the sheet" onClick={closeNav}><X size={16} strokeWidth={1.5} /></button>
    </div>
    {/* A new key per test resets its setup, grouping and page. */}
    <Setup key={'setup' + test.id} test={test} models={models} />
    <Notice test={test} />
    <Results key={test.id} test={test} />
  </aside>
}
