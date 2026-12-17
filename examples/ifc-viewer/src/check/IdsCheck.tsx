import type { IdsSpecification } from '@aectooling/slopifc-wasm/ids'
import { ChevronLeft, Ellipsis, X } from 'lucide-react'
import { Fragment, useRef, useState } from 'react'
import { useShallow } from 'zustand/react/shallow'
import { idsVerdict } from '../lib/check-health'
import { downloadBlob } from '../lib/geometry-export'
import { occurrenceFailure } from '../lib/ids-to-bcf'
import { useEditStore } from '../stores/edit-store'
import { useIdsStore } from '../stores/ids-store'
import { closeNav } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import { focusResult, idsElements, idsResult, useResultStore } from './element-results'
import Menu from './Menu'
import ResultRow from './ResultRow'
import { resultListKeys } from './result-keys'

const STATUS_WORD: Record<IdsSpecification['status'], string> = { pass: 'PASS', fail: 'FAIL', indeterminate: 'INDETERMINATE', unsupported_pattern: 'UNSUPPORTED', skipped: 'SKIPPED' }
const PAGE = 20

/** Busy, failure, stale and partial lines above the verdict. Only a failure is an alert. */
function Notices() {
  const { busy, error, stale, result, cancel, run } = useIdsStore(useShallow(s => ({ busy: s.busy, error: s.error, stale: s.stale, result: s.result, cancel: s.cancel, run: s.run })))
  const report = result?.report
  return <>
    {busy && <div className="notice check-note" role="status"><span>{busy}</span><button type="button" className="btn-q" onClick={cancel}>Cancel</button></div>}
    {error && <p className="notice check-note fail" role="alert">{error}</p>}
    {stale && report && !busy && <div className="notice dash check-note" role="status">
      <span><span className="lbl">Stale</span> · edited since revision {report.stamp.revision}</span>
      <button type="button" className="btn-q" onClick={() => void run()}>Re-run</button>
    </div>}
    {report && (report.stop || report.truncated) && <div className="notice dash check-note" role="status">
      <span><span className="lbl">Partial</span> · {report.stop ? `Evaluation stopped at its ${report.stop.replaceAll('_', ' ')}.` : `Showing ${report.failures.length.toLocaleString()} of ${report.totalFailures.toLocaleString()} failures.`}</span>
    </div>}
  </>
}

/**
 * The verdict line (spec 6.6 summary): `FAIL · 2 of 5 specifications`; under
 * the lens, a legend row below it naming what 3D paints (Failing, Passing,
 * N/A), so it does not repeat the verdict's word. A report with no failures
 * has no Failing swatch.
 */
function Verdict() {
  const result = useIdsStore(s => s.result)
  const stale = useIdsStore(s => s.stale)
  const lens = useViewerStore(s => s.lens === 'ids')
  if (!result) return null
  const verdict = idsVerdict(result.report)
  return <>
    <div className="check-summary" data-verdict={result.report.verdict}>
      <span className={`sw verdict${stale ? ' stale' : ''}`} data-status={result.report.verdict}>
        {result.report.verdict === 'pass' ? <span className="tick">✓</span> : <span className={`sq ${result.report.verdict === 'fail' ? 'fail' : 'out'}`} />}
        <span className="vw">{verdict.word}</span><span className="data">{verdict.detail}</span>
      </span>
    </div>
    {/* Its own row, as Geometry's: the verdict reads in full beside it. */}
    {lens && !stale && <div className="check-legend" aria-label="IDS lens legend">
      {result.report.verdict !== 'pass' && <span className="sw"><span className="sq failline" />Failing</span>}
      {result.applicable && <><span className="sw"><span className="sq lens-pass" />Passing</span><span className="sw"><span className="sq lens-na" />N/A</span></>}
    </div>}
  </>
}

function Results() {
  const { modelId, result, stale, busy } = useIdsStore(useShallow(s => ({ modelId: s.modelId, result: s.result, stale: s.stale, busy: s.busy })))
  // Names follow edits: a renamed element reads as the tree does. Rows are named as they show.
  useEditStore(s => s.documents)
  const selection = useViewerStore(s => s.models.find(entry => entry.id === modelId)?.selected)
  const focus = useResultStore(s => s.focus)
  const report = result?.report
  const groups = report ? idsElements(report) : []
  // Failing specifications open at first; each shows 20 failing elements, then 20 more at a time.
  const [state, setState] = useState<{ report: unknown; open: ReadonlySet<number>; limits: Record<number, number> }>({ report: null, open: new Set(), limits: {} })
  let view = state
  if (state.report !== report) {
    view = { report, open: new Set(report?.specifications.flatMap((spec, i) => spec.status === 'fail' ? [i] : []) ?? []), limits: {} }
    setState(view)
  }
  // A step to a failure in a closed specification, or past its page, opens it far enough to show the row.
  const [followed, setFollowed] = useState<string | undefined>()
  if (focus?.source === 'ids' && focus.key !== followed) {
    setFollowed(focus.key)
    const [, spec, id] = focus.key.split(':').map(Number) as [number, number, number]
    const index = groups[spec]?.findIndex(element => element.expressID === id) ?? -1
    const limit = view.limits[spec] ?? PAGE
    if (index >= 0 && (!view.open.has(spec) || index >= limit)) setState(view = { ...view, open: new Set(view.open).add(spec), limits: { ...view.limits, [spec]: Math.max(limit, (Math.floor(index / PAGE) + 1) * PAGE) } })
  }
  const list = useRef<HTMLUListElement>(null)
  if (!report || !modelId) return <div className="sheet-scroll" />
  const toggle = (spec: number) => setState({ ...view, open: view.open.has(spec) ? new Set([...view.open].filter(i => i !== spec)) : new Set(view.open).add(spec) })
  return <div className="sheet-scroll">
    <ul ref={list} className="results" aria-label="IDS results" onKeyDown={resultListKeys}>
      {report.specifications.map((spec, i) => {
        const rows = groups[i] ?? [], open = view.open.has(i), limit = view.limits[i] ?? PAGE
        const expandable = rows.length > 0
        const unsupported = spec.unsupportedCount ? ` · ${spec.unsupportedCount} unsupported` : ''
        return <Fragment key={i}>
          <ResultRow status={spec.status} label={spec.name} disabled={!!busy}
            marker={null} title={spec.name}
            figure={<b className="word" data-status={spec.status}>{STATUS_WORD[spec.status]}</b>}
            detail={`${spec.applicableCount} applicable · ${spec.passedCount} pass · ${spec.failedCount} fail${unsupported}`}
            note={spec.status === 'fail' ? occurrenceFailure(spec) || undefined : undefined}
            expanded={expandable ? open : undefined} onToggle={() => toggle(i)}
            onActivate={() => { if (expandable) toggle(i) }} />
          {open && rows.slice(0, limit).map(element => {
            const row = idsResult(report, modelId, i, element)
            return <ResultRow key={row.key} nested status="fail" disabled={stale || !!busy}
              focused={focus?.key === row.key} selected={selection?.has(row.expressID) ?? false}
              marker={<span className="sq fail" />} title={row.label} detail={row.reason}
              onActivate={() => focusResult(row, true)} onStep={() => focusResult(row)} />
          })}
          {open && rows.length > limit && <li className="rr-more">
            <span>{limit} of {rows.length.toLocaleString()}</span>
            <button type="button" className="btn-q" onClick={() => setState({ ...view, limits: { ...view.limits, [i]: limit + PAGE } })}>Show more</button>
          </li>}
        </Fragment>
      })}
    </ul>
  </div>
}

/** Check ▸ IDS (spec 3.4, 6.6, screen 4): the file line, notices, verdict, specifications with their failures, and the footer. */
export default function IdsCheck({ onBack, onEnd }: { onBack: () => void; onEnd: () => void }) {
  const ids = useIdsStore(useShallow(s => ({ modelId: s.modelId, source: s.source, result: s.result, stale: s.stale, busy: s.busy, run: s.run, cancel: s.cancel, exportFailures: s.exportFailures })))
  const model = useViewerStore(s => s.models.find(entry => entry.id === ids.modelId)?.model)
  const file = useRef<HTMLInputElement>(null)
  const report = ids.result?.report
  const choose = () => file.current?.click()
  const failures = !!report && (report.totalFailures > 0 || report.specifications.some(spec => spec.status === 'fail'))
  return <aside aria-label="IDS checks" className="check-panel">
    <div className="sheet-ctl drill-ctl">
      <button type="button" className="back" onClick={onBack}><ChevronLeft size={16} strokeWidth={1.5} />Checks</button>
      <span className="title" title={ids.source?.name}>{ids.source ? `IDS · ${ids.source.name}` : 'IDS'}</span>
      {ids.busy ? <button type="button" className="btn-s sm" onClick={ids.cancel}>Cancel</button>
        : ids.source ? <button type="button" className="btn-s sm" disabled={!model} onClick={() => void ids.run()}>{report ? 'Re-run' : 'Run'}</button>
          : <button type="button" className="btn-s sm" disabled={!model} onClick={choose}>Choose file…</button>}
      <Menu label="IDS actions" className="ib" trigger={<Ellipsis size={16} strokeWidth={1.5} />} items={[
        { label: 'End this check', run: onEnd },
      ]} />
      {/* Closes the sheet only: the results, focus and lens stay. Ending the check is in ⋯. */}
      <button type="button" className="sheet-x" aria-label="Close" title="Close the sheet" onClick={closeNav}><X size={16} strokeWidth={1.5} /></button>
    </div>
    <input ref={file} type="file" accept=".ids,.xml" hidden aria-label="IDS file" onChange={event => {
      const chosen = event.target.files?.[0]
      event.target.value = ''
      if (chosen) void useIdsStore.getState().run(chosen)
    }} />
    {!model ? <p className="sheet-empty"><strong>No model to check</strong>Open a model, then add an IDS file.</p> : <>
      <button type="button" className="setup-line" title="Replace the IDS file" disabled={!!ids.busy} onClick={choose}>
        <span className="lbl">File</span><span className="ell">{ids.source?.name ?? 'No IDS file'}</span>
        <span className="mute">·</span><span className="ell">{model.name}</span>
        <span className="grow" /><span className="act">{ids.source ? 'Replace file…' : 'Choose file…'}</span>
      </button>
      <Notices />
      <Verdict />
      {report ? <Results /> : <div className="sheet-scroll">{!ids.busy && <p className="results-empty">{ids.source ? 'Not run.' : 'Choose an IDS file to check this model against.'}</p>}</div>}
      <div className="sheet-foot">
        <button type="button" className="btn-q" disabled={!failures || ids.stale || !!ids.busy} onClick={() => void ids.exportFailures()}>Export BCF…</button>
        <button type="button" className="btn-q" disabled={!report || ids.stale} onClick={() => report && downloadBlob(model.name.replace(/\.ifc$/i, '') + '-ids.json', new Blob([JSON.stringify(report)], { type: 'application/json' }))}>Export JSON</button>
      </div>
    </>}
  </aside>
}
