import { ChevronLeft, ChevronRight, Ellipsis, X } from 'lucide-react'
import { Fragment, useEffect, useMemo, useRef, useState } from 'react'
import { useShallow } from 'zustand/react/shallow'
import { coverageDownload, reasonLabel, type GeometryCoverage } from '../lib/geometry-coverage'
import { buildIssueArchive, downloadBlob, elementIssueBounds, issuesCsv, packBcf } from '../lib/geometry-export'
import { geometryGuidance } from '../lib/geometry-guidance'
import { ORIGIN_COLORS, ORIGIN_LABELS, resolveIssueIdentities, type IssueElement, type IssueGrouping, type IssueIdentity } from '../lib/geometry-issues'
import { useEditStore } from '../stores/edit-store'
import { closeNav, togglePopover, useUiStore } from '../stores/ui-store'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import type { ViewerModel } from '../types'
import { focusResult, geometryResult, liveGeometrySets, liveIssueElements, shownElements, useResultStore, type IssueFilter } from './element-results'
import Menu from './Menu'
import ResultRow from './ResultRow'
import { resultListKeys } from './result-keys'

const PAGE = 50
/** The legend's short names, on one line. */
const LEGEND: Record<IssueElement['origin'], string> = { model: 'Model', unknown: 'Unclear', engine: 'Viewer', tolerance: 'Clean-up' }
const FILTERS: [IssueFilter, string][] = [['check', 'To check'], ['all', 'All'], ['model', ORIGIN_LABELS.model], ['unknown', ORIGIN_LABELS.unknown], ['engine', ORIGIN_LABELS.engine], ['tolerance', ORIGIN_LABELS.tolerance]]

/** The Geometry lens's mark for an origin: a failure (in the model) is the quiet fail line; the rest, the ramp. */
function Swatch({ origin }: { origin: IssueElement['origin'] }) {
  return origin === 'model' ? <span className="sq failline" /> : <span className="sq swatch" style={{ background: ORIGIN_COLORS[origin] }} />
}

/** An element's guidance and identity, open in place under its row. */
function IssueDetails({ element, identity }: { element: IssueElement; identity?: IssueIdentity }) {
  const [copied, setCopied] = useState('')
  const copy = async (label: string, value: string) => {
    try { await navigator.clipboard.writeText(value); setCopied(`${label} copied`) }
    catch { setCopied(`Could not copy ${label}. Select and copy the text.`) }
  }
  return <div className="issue-detail">
    {identity && <dl>
      <dt className="lbl">GlobalId</dt><dd className="data">{identity.globalId || '—'}{identity.globalId && <button type="button" className="btn-q" onClick={() => void copy('GlobalId', identity.globalId)}>Copy</button>}</dd>
      <dt className="lbl">Tag</dt><dd className="data">{identity.tag || '—'}{identity.tag && <button type="button" className="btn-q" onClick={() => void copy('Tag', identity.tag)}>Copy</button>}</dd>
    </dl>}
    {copied && <p role="status" className="mute">{copied}</p>}
    {element.issues.map(issue => {
      const guidance = geometryGuidance(issue.reason, issue.detail, issue.origin)
      return <div key={`${issue.reason}:${issue.detail}:${issue.origin}`} className="issue-why">
        <p><span className="lbl">What happened</span> {guidance.happened}</p>
        <p><span className="lbl">{issue.origin === 'model' ? 'Check in your authoring tool' : 'Guidance'}</span> {guidance.check}</p>
        <p className="mute data">{ORIGIN_LABELS[issue.origin]} · {issue.occurrences.toLocaleString()}× · {issue.detail.replaceAll('_', ' ')}{issue.sub_id !== '0' && ` · entity #${issue.sub_id}`}</p>
      </div>
    })}
    {identity?.tag && element.issues.some(issue => issue.origin === 'model') && <p className="mute">In Revit, use Manage → Select by ID with this Tag. In Archicad or Tekla, search by GlobalId.</p>}
    {identity?.anchorNote && <p className="mute">{identity.anchorNote}</p>}
  </div>
}

/** BCF options and the export itself, from the footer's Export BCF…: model issues always, others by choice. */
function ExportBcf({ models, onExport }: { models: readonly ViewerModel[]; onExport: (options: BcfOptions) => void }) {
  const open = useUiStore(state => state.popover === 'menu:Export geometry BCF')
  const [options, setOptions] = useState<BcfOptions>({ viewer: false, unknown: false, snapshots: true })
  const set = (key: keyof BcfOptions) => (event: React.ChangeEvent<HTMLInputElement>) => setOptions({ ...options, [key]: event.target.checked })
  return <div className="cmenu up">
    <button type="button" className="btn-q" aria-haspopup="dialog" aria-expanded={open} data-popover-trigger="menu:Export geometry BCF" disabled={!models.length}
      onClick={() => togglePopover('menu:Export geometry BCF')}>Export BCF…</button>
    {open && <div className="pop export-pop" role="dialog" aria-label="Export geometry issues to BCF">
      <span className="lbl">Topics for</span>
      <label className="opt"><input type="checkbox" checked disabled />Issues in your model</label>
      <label className="opt"><input type="checkbox" checked={options.unknown} onChange={set('unknown')} />Unclear issues</label>
      <label className="opt"><input type="checkbox" checked={options.viewer} onChange={set('viewer')} />Viewer limitations and clean-up</label>
      <label className="opt"><input type="checkbox" checked={options.snapshots} onChange={set('snapshots')} />Snapshots where visible</label>
      <button type="button" className="btn-p" onClick={() => { togglePopover('menu:Export geometry BCF'); onExport(options) }}>Export BCF</button>
    </div>}
  </div>
}
type BcfOptions = { viewer: boolean; unknown: boolean; snapshots: boolean }

/** Exports run one model at a time; the status line reports progress and can cancel. */
function useExports(models: readonly ViewerModel[]) {
  const documents = useEditStore(s => s.documents)
  const [status, setStatus] = useState(''), [busy, setBusy] = useState(false)
  const controller = useRef<AbortController | null>(null)
  useEffect(() => () => controller.current?.abort(), [])
  const run = async (format: 'csv' | 'bcf', options: BcfOptions = { viewer: false, unknown: false, snapshots: false }) => {
    const signal = (controller.current = new AbortController()).signal
    setBusy(true)
    try {
      let total = 0
      for (const entry of models) {
        const { model } = entry, name = model.name
        const elements = liveIssueElements(entry, documents[entry.id])
        const exported = format === 'csv' ? elements : elements.filter(element => element.issues.some(issue => issue.origin === 'model'
          || (options.unknown && issue.origin === 'unknown') || (options.viewer && (issue.origin === 'engine' || issue.origin === 'tolerance'))))
        if (!exported.length) continue
        setStatus(`Resolving element details · ${name}`)
        const identities = await resolveIssueIdentities(model, exported, signal, batch => setStatus(`Resolving element details: ${batch.size.toLocaleString()} / ${exported.length.toLocaleString()}`))
        signal.throwIfAborted()
        let blob: Blob
        if (format === 'csv') blob = new Blob([issuesCsv(exported, identities)], { type: 'text/csv;charset=utf-8' })
        else {
          const identity = await model.exportIdentity?.() ?? name
          const archive = await buildIssueArchive([name, exported, identities, id => elementIssueBounds(model, id, identities.get(id)), model.workspaceOffset, options.viewer, undefined, undefined, options.unknown, identity],
            { signal, onProgress: (done, all) => setStatus(`Building BCF: ${done.toLocaleString()} / ${all.toLocaleString()}`), snapshot: options.snapshots && model.captureIssueSnapshot ? (id, box) => model.captureIssueSnapshot!(box, id) : undefined })
          blob = new Blob([await packBcf(archive, signal)], { type: 'application/zip' })
        }
        downloadBlob(`${name}-geometry-issues.${format === 'bcf' ? 'bcfzip' : 'csv'}`, blob)
        total += exported.length
      }
      setStatus(total ? `Exported ${total.toLocaleString()} element${total === 1 ? '' : 's'}.` : 'No issues to export with these options.')
    } catch (reason) {
      if (!signal.aborted) setStatus(`Export failed: ${String(reason)}`)
    } finally { setBusy(false) }
  }
  const cancel = () => { controller.current?.abort(); setStatus('Export cancelled.'); setBusy(false) }
  return { status, busy, run, cancel, clear: () => setStatus('') }
}

/** Identities (name, GlobalId, anchor) of the rows on screen, resolved a batch at a time. */
function useIdentities(entries: readonly { entry: ViewerModel; elements: IssueElement[] }[]) {
  const [identities, setIdentities] = useState<ReadonlyMap<string, IssueIdentity>>(new Map())
  const signature = entries.map(({ entry, elements }) => `${entry.id}:${elements.map(e => e.id).join(',')}`).join('|')
  const entriesRef = useRef(entries)
  entriesRef.current = entries
  useEffect(() => {
    const currentEntries = entriesRef.current
    const controller = new AbortController()
    for (const { entry, elements } of currentEntries) {
      if (!elements.length) continue
      void resolveIssueIdentities(entry.model, elements, controller.signal, batch => {
        if (!controller.signal.aborted) setIdentities(current => new Map([...current, ...[...batch].map(([id, identity]) => [`${entry.id}:${id}`, identity] as const)]))
      }).then(() => { if (viewerStore.getState().lens === 'geometry') viewerStore.getState().refreshIssueMarkers() }, () => undefined)
    }
    return () => controller.abort()
  }, [signature])
  return identities
}

/** Check ▸ Geometry coverage (spec 3.4, 3.7): issues by group as result rows; Highlight is the Geometry lens. */
export default function GeometryCheck({ onBack, onEnd }: { onBack: () => void; onEnd: () => void }) {
  // The list's inputs, not the selection: selecting does not regroup or restart identity lookups.
  useViewerStore(useShallow(s => s.models.flatMap(entry => [entry.id, entry.model, entry.visible])))
  useEditStore(s => s.documents)
  const selection = useViewerStore(useShallow(s => Object.fromEntries(s.models.map(entry => [entry.id, entry.selected]))))
  const lens = useViewerStore(s => s.lens === 'geometry')
  const grouping = useResultStore(s => s.grouping), filter = useResultStore(s => s.filter), focus = useResultStore(s => s.focus)
  const sets = liveGeometrySets()
  const incomplete = useMemo(() => viewerStore.getState().models.filter(entry => entry.visible && entry.model.coverage),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- the sets change with the models' identity and visibility
    [sets])
  const notShown = incomplete.reduce((sum, { model }) => sum + model.coverage!.products.failed + model.coverage!.products.unsupported, 0)
  const units = useMemo(() => sets.flatMap(({ entry, groups }) => groups.map(group => ({ entry, group }))), [sets])
  const [open, setOpen] = useState<ReadonlySet<string>>(new Set())
  const [details, setDetails] = useState<ReadonlySet<string>>(new Set())
  const [requestedPage, setPage] = useState(0)
  const pages = Math.max(1, Math.ceil(units.length / PAGE))
  // A step to an element in a closed group, or on another page, opens it there.
  const [followed, setFollowed] = useState<string | undefined>()
  if (focus?.source === 'geometry' && focus.key !== followed) {
    setFollowed(focus.key)
    const at = units.findIndex(({ entry, group }) => entry.id === focus.modelId && group.elements.some(element => element.id === String(focus.expressID)))
    if (at >= 0) {
      const key = `${units[at]!.entry.id}:${units[at]!.group.key}`
      if (!open.has(key)) setOpen(new Set(open).add(key))
      if (Math.floor(at / PAGE) !== requestedPage) setPage(Math.floor(at / PAGE))
    }
  }
  const page = Math.min(requestedPage, pages - 1)
  const shown = useMemo(() => units.slice(page * PAGE, (page + 1) * PAGE), [units, page])
  const focusKey = focus?.source === 'geometry' ? focus.key : undefined
  const visible = useMemo(() => {
    const byModel = new Map<string, { entry: ViewerModel; elements: IssueElement[] }>()
    for (const { entry, group } of shown) {
      const elements = group.elements.length === 1 || open.has(`${entry.id}:${group.key}`) ? shownElements(entry.id, group.elements, focusKey) : []
      const slot = byModel.get(entry.id) ?? byModel.set(entry.id, { entry, elements: [] }).get(entry.id)!
      slot.elements.push(...elements)
    }
    return [...byModel.values()]
  }, [shown, open, focusKey])
  const identities = useIdentities(visible)
  const exports = useExports(incomplete)
  const list = useRef<HTMLUListElement>(null)
  const several = sets.length > 1
  // The summary counts what the list holds under its filter.
  const total = units.reduce((sum, { group }) => sum + group.elements.length, 0)
  const hasStoredRecords = incomplete.some(({ model }) => (model.coverage?.storedRecords ?? 0) > 0)
  const affectedProducts = incomplete.reduce((sum, { model }) => {
    const p = model.coverage?.products
    return sum + (p ? p.partial + p.failed + p.unsupported : 0)
  }, 0)
  const countersOnlyReasons = useMemo(() => {
    if (hasStoredRecords) return [] as [string, number][]
    const counts = new Map<string, number>()
    for (const { model } of incomplete) {
      for (const [reason, count] of model.coverage?.reasons ?? []) {
        if (count > 0) counts.set(reason, (counts.get(reason) ?? 0) + count)
      }
    }
    return [...counts.entries()].sort((a, b) => b[1] - a[1])
  }, [hasStoredRecords, incomplete])
  const coverageNotes = incomplete.flatMap(({ model }) => notes(model.name, model.coverage!, several))
  const row = (entry: ViewerModel, element: IssueElement, nested: boolean) => {
    const result = geometryResult(entry.id, element), identity = identities.get(`${entry.id}:${element.id}`)
    const key = result.key, expanded = details.has(key)
    return <ResultRow key={key} nested={nested} status={element.origin} focused={focus?.key === key} selected={selection[entry.id]?.has(result.expressID) ?? false}
      marker={lens ? <Swatch origin={element.origin} /> : <span className="sq out" />}
      title={result.label}
      figure={element.hasMesh === false ? 'not in 3D' : undefined}
      detail={<><b>{ORIGIN_LABELS[element.origin]}</b> · {[...new Set(element.issues.map(issue => reasonLabel(issue.reason)))].join('; ')}</>}
      expanded={expanded} onToggle={() => setDetails(current => current.has(key) ? new Set([...current].filter(item => item !== key)) : new Set(current).add(key))}
      onActivate={() => focusResult(result, true)} onStep={() => focusResult(result)}>
      <IssueDetails element={element} identity={identity} />
    </ResultRow>
  }
  return <aside aria-label="Geometry coverage" className="check-panel">
    <div className="sheet-ctl drill-ctl">
      <button type="button" className="back" onClick={onBack}><ChevronLeft size={16} strokeWidth={1.5} />Checks</button>
      <span className="title">Geometry coverage</span>
      <Menu label="Geometry coverage actions" className="ib" trigger={<Ellipsis size={16} strokeWidth={1.5} />} items={[
        { label: 'Export CSV', disabled: !hasStoredRecords || exports.busy, run: () => void exports.run('csv') },
        'rule',
        { label: 'End this check', run: onEnd },
      ]} />
      <button type="button" className="sheet-x" aria-label="Close" title="Close the sheet" onClick={closeNav}><X size={16} strokeWidth={1.5} /></button>
    </div>
    {!incomplete.length ? <p className="sheet-empty"><strong>Geometry is complete</strong>Every visible model shows all of its products in 3D.</p> : <>
      {coverageNotes.map(note => <div key={note} className="notice dash check-note" role="status"><span><span className="lbl">Partial</span> · {note}</span></div>)}
      {exports.status && <div className="notice check-note" role="status"><span>{exports.status}</span>
        {exports.busy ? <button type="button" className="btn-q" onClick={exports.cancel}>Cancel</button>
          : <button type="button" className="btn-q" aria-label="Dismiss export status" onClick={exports.clear}>×</button>}</div>}
      <div className="check-summary">
        <span className="sw" title={`${notShown.toLocaleString()} not shown in 3D. Best effort: not a strict validation of the model.`}>
          <span className="vw">{(hasStoredRecords ? total : affectedProducts).toLocaleString()} {hasStoredRecords ? (filter === 'check' ? 'to check' : 'shown') : 'affected'}</span>{notShown > 0 && <span className="data">{notShown.toLocaleString()} not in 3D</span>}
        </span>
        <span className="grow" />
        <button type="button" className="btn-s sm" aria-pressed={lens} disabled={!hasStoredRecords}
          title={hasStoredRecords ? 'Colour the scene by issue: the Geometry lens' : 'Element-level highlighting is unavailable for streamed summary-only reports'}
          onClick={() => viewerStore.getState().setLens(lens ? 'authored' : 'geometry')}>Highlight</button>
      </div>
      <div className="check-filter">
        <label><span className="lbl">Group by</span><select className="mini" aria-label="Group by" value={grouping} onChange={e => { useResultStore.setState({ grouping: e.target.value as IssueGrouping }); setPage(0) }}>
          <option value="type">Type</option><option value="storey">Storey</option><option value="class">Class</option>
        </select></label>
        <label><span className="lbl">Show</span><select className="mini" aria-label="Show" value={filter} onChange={e => { useResultStore.setState({ filter: e.target.value as IssueFilter }); setPage(0) }}>
          {FILTERS.map(([value, label]) => <option key={value} value={value}>{label}</option>)}
        </select></label>
      </div>
      {/* The ramp is the lens's palette: only under the lens (spec 5.1). */}
      {lens && <div className="check-legend" aria-label="Geometry lens legend">
        {(Object.keys(ORIGIN_LABELS) as IssueElement['origin'][]).map(origin => <span key={origin} className="sw">
          <Swatch origin={origin} />{LEGEND[origin]}</span>)}
      </div>}
      <div className="sheet-scroll">
        {total ? <ul ref={list} className="results" aria-label="Geometry issues" onKeyDown={resultListKeys}>
          {shown.map(({ entry, group }, i) => {
            const key = `${entry.id}:${group.key}`, expanded = open.has(key)
            const head = several && (i === 0 || shown[i - 1]!.entry !== entry) ? <li className="res-head lbl">{entry.model.name}</li> : null
            if (group.elements.length === 1) return <Fragment key={key}>{head}{row(entry, group.elements[0]!, false)}</Fragment>
            const rows = shownElements(entry.id, group.elements, focusKey)
            const toggle = () => setOpen(current => current.has(key) ? new Set([...current].filter(item => item !== key)) : new Set(current).add(key))
            return <Fragment key={key}>{head}
              <ResultRow label={`${group.label}, ${group.elements.length} elements`} marker={<span className="sq out" />} title={group.label} figure={group.elements.length.toLocaleString()}
                detail={`${group.elements.length.toLocaleString()} elements · ${[...new Set(group.elements.map(element => ORIGIN_LABELS[element.origin]))].join(', ')}`}
                expanded={expanded} onToggle={toggle} onActivate={toggle} />
              {expanded && rows.map(element => row(entry, element, true))}
              {expanded && group.elements.length > rows.length && <li className="rr-more"><span>{rows.length} of {group.elements.length.toLocaleString()} · group by storey or class to narrow</span></li>}
            </Fragment>
          })}
        </ul> : !hasStoredRecords && countersOnlyReasons.length > 0 ? <div className="issue-detail">
          <p className="mute">Large streamed models record summary counts only (per-element issue records are omitted to keep streaming fast). Export JSON for the full report.</p>
          <dl>
            {countersOnlyReasons.map(([reason, count]) => <Fragment key={reason}>
              <dt className="lbl">{reasonLabel(reason)}</dt>
              <dd className="data">{count.toLocaleString()}</dd>
            </Fragment>)}
          </dl>
        </div> : <p className="results-empty">No elements match this filter.</p>}
      </div>
      <div className="sheet-foot">
        <ExportBcf models={hasStoredRecords ? incomplete : []} onExport={options => void exports.run('bcf', options)} />
        <button type="button" className="btn-q" onClick={() => { for (const { model } of incomplete) downloadBlob(`${model.name}-geometry-coverage.json`, coverageDownload(model.name, model.coverage!)) }}>Export JSON</button>
        <span className="grow" />
        {units.length > PAGE && <nav className="pager" aria-label="Geometry pages">
          <button type="button" className="ib" aria-label="Previous page" title="Previous page" disabled={!page} onClick={() => setPage(page - 1)}><ChevronLeft size={12} strokeWidth={1.5} /></button>
          <span className="data">{page + 1} / {pages}</span>
          <button type="button" className="ib" aria-label="Next page" title="Next page" disabled={page + 1 >= pages} onClick={() => setPage(page + 1)}><ChevronRight size={12} strokeWidth={1.5} /></button>
        </nav>}
      </div>
    </>}
  </aside>
}

/** Where a model's report is incomplete: captured details overflowed or were truncated. Counts stay complete. */
function notes(name: string, coverage: GeometryCoverage, several: boolean) {
  const of = several ? `${name}: ` : ''
  return [
    ...coverage.detailOverflow > 0 ? [`${of}Some cause details overflowed the capture limit (${coverage.detailOverflow.toLocaleString()} events). Element counts are complete.`] : [],
    ...coverage.truncated ? [`${of}Details truncated: ${coverage.storedRecords.toLocaleString()} of ${coverage.observedRecords.toLocaleString()} records kept. Exports include kept details only.`] : [],
  ]
}

