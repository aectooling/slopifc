import { RefreshCw } from 'lucide-react'
import { useState, type ReactNode } from 'react'
import { useShallow } from 'zustand/react/shallow'
import type { IfcCompareProductStatus, IfcCompareSection } from '@aectooling/slopifc-wasm'
import { formatNumber } from '../lib/format'
import { SECTION_LABELS, STATUS_LABELS, className, fieldLabel, fieldSource, kindLabel, locatorText, ownerOf, productName, unitText, valueText, type CompareEntryRow, type CompareProductRow, type CompareSummary, type CompareValue, type SceneTarget } from '../lib/compare-run'
import { frameProduct } from '../lib/scope-camera'
import { showProducts } from '../lib/frame-products'
import { compareStore, useCompareStore, HIGHLIGHT_ROW_CAP } from '../stores/compare-store'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import ResultRow from '../check/ResultRow'
import { resultListKeys } from '../check/result-keys'

const STATUSES: IfcCompareProductStatus[] = ['added', 'removed', 'changed', 'unresolved']
const SECTIONS: IfcCompareSection[] = ['entity', 'relationship', 'property', 'representation', 'placement', 'unresolved', 'provenance']
const CATEGORY_WORDS: Record<IfcCompareSection, string> = { entity: 'Entity', relationship: 'Relationship', property: 'Property', representation: 'Representation', placement: 'Placement', provenance: 'Provenance', unresolved: 'Unresolved' }
const GLYPH: Record<IfcCompareProductStatus, string> = { added: '+', changed: '~', removed: '−', unresolved: '?' }
const actions = () => compareStore.getState()
const count = (value: number | null) => value === null ? '…' : formatNumber(value)
/** Select a product and frame it from above (spec 6.7); `inspect` also opens Properties. */
function show(target: SceneTarget, inspect = false) {
  if (compareStore.getState().focusedGhost !== undefined) compareStore.setState({ focusedGhost: undefined })
  showProducts(target.modelId, [target.expressID], inspect)
}
const plural = (n: number, word: string) => `${formatNumber(n)} ${word}${n === 1 ? '' : 's'}`

function Notice({ kind = '', label, children, action, alert }: { kind?: '' | 'dash' | 'err'; label?: string; children: ReactNode; action?: ReactNode; alert?: boolean }) {
  return <div className={`notice changes-notice ${kind}`} role={alert ? 'alert' : 'status'}>
    {label && <strong>{label}</strong>}
    <p>{children}</p>
    {action && <div className="acts">{action}</div>}
  </div>
}

/** A comparison that is not showing a result has no lens chip to end it, so it carries its own way out. */
const endButton = <button type="button" className="edit-button quiet" onClick={() => actions().leave()}>End comparison</button>

/** Running, cancelled, failed, stale, releases differ, partial and units differ (spec 6.12), each with the existing wording and action. */
function Notices({ lensChip }: { lensChip: boolean }) {
  const { phase, error, stale, summary, mode, from, to } = useCompareStore(useShallow(s => ({ phase: s.phase, error: s.error, stale: s.stale, summary: s.summary, mode: s.mode, from: s.from, to: s.to })))
  const run = () => void actions().run()
  const blocks: ReactNode[] = []
  if (phase === 'idle') blocks.push(<Notice key="idle" kind="dash" action={endButton}>{error || (from || to ? 'Choose the other end to compare.' : 'Choose a Before and an After. The comparison starts once both are set.')}</Notice>)
  if (phase === 'running') blocks.push(<div key="run" className="notice changes-notice" role="status">
    <strong>Comparing</strong>
    <div className="changes-progress loading-stripes" role="progressbar" aria-label="Comparison progress" aria-busy="true" />
    <p>Matching GlobalIds and owners, then comparing each pair.{typeof crossOriginIsolated !== 'undefined' && crossOriginIsolated ? '' : ' Cancel hides the result at once; the run itself finishes in the background and is then released.'}</p>
    <div className="acts"><button type="button" className="edit-button" onClick={() => actions().cancel()}>Cancel</button></div>
  </div>)
  if (phase === 'cancelled') blocks.push(<Notice key="cancel" kind="dash" label="Cancelled" action={<><button type="button" className="edit-button" onClick={run}>Run again</button>{endButton}</>}>No result is shown. Your workspace is unchanged.</Notice>)
  if (phase === 'failed') blocks.push(<Notice key="fail" kind="err" alert label="Comparison failed" action={<><button type="button" className="edit-button" onClick={run}>Try again</button>{endButton}</>}>{error}</Notice>)
  // One rule for no workspace model and a view reset during the run: no chip, so End comparison here.
  if (phase === 'ready' && !lensChip) blocks.push(<Notice key="nochip" kind="dash" action={endButton}>The scene does not show this comparison.</Notice>)
  if (phase === 'ready' && error) blocks.push(<Notice key="err" kind="err" alert>{error}</Notice>)
  if (stale) blocks.push(<Notice key="stale" kind="dash" label="Stale" action={<button type="button" className="edit-button solid" onClick={run}><RefreshCw size={13} /> Refresh</button>}>{stale} Filters stay as they are.</Notice>)
  if (phase === 'ready' && summary?.status === 'schema_mismatch') blocks.push(<Notice key="schema" kind="dash" label="Different IFC releases"
    action={mode === 'semantic' && <button type="button" className="edit-button solid" onClick={() => void actions().run({ mode: 'guid_only' })}>Compare GlobalIds only</button>}>
    {summary.endpoints.from.schema} and {summary.endpoints.to.schema} cannot be compared attribute by attribute. A GlobalId comparison matches keys and entity types only.
  </Notice>)
  if (phase === 'ready' && summary && summary.status !== 'schema_mismatch') {
    const partial = Object.entries(summary.coverage).filter(([, value]) => value?.state === 'partial')
    if (summary.status === 'partial' || partial.length) blocks.push(<Notice key="partial" kind="dash" label="Partial result">
      Some changes may be missing: {partial.map(([category, value]) => `${category}${value?.reason ? ` (${value.reason.replaceAll('_', ' ')})` : ''}`).join(', ') || 'see Unresolved'}.{summary.counts.issues_dropped ? ` ${formatNumber(summary.counts.issues_dropped)} unresolved items were not kept.` : ''}
    </Notice>)
    if (summary.frame === 'incompatible' || summary.units.length) blocks.push(<Notice key="units" label="Units differ">
      {summary.units.map(unit => `${unitText(unit.unit_type)}: ${unit.from ?? '?'} → ${unit.to ?? '?'}`).join('; ') || 'Length units differ.'} Lengths, representation and placement are not compared across these units.
    </Notice>)
    if (summary.mode === 'guid_only') blocks.push(<Notice key="guid">GlobalIds only: attributes, properties and geometry were not compared.</Notice>)
  }
  if (from && to && ownerOf(from, to) !== undefined && phase === 'running') blocks.push(<p key="prep" className="changes-note">Comparing a workspace model prepares it for editing. It keeps that memory after the comparison ends, until you close the model.</p>)
  return <>{blocks}</>
}

/** The products and records of a shown comparison, or its state. */
export default function CompareResults({ lensChip }: { lensChip: boolean }) {
  const { phase, summary } = useCompareStore(useShallow(s => ({ phase: s.phase, summary: s.summary })))
  return <>
    <Notices lensChip={lensChip} />
    {phase === 'ready' && summary && summary.status !== 'schema_mismatch' && <Results summary={summary} />}
  </>
}

/** Removed and Before (changed) as dashed ink outlines (spec 5.6). */
export function BeforeGeometry() {
  const { showRemovedGhost, showModifiedBeforeGhost, ghostCapped, ghostError, stale } = useCompareStore(useShallow(s => ({
    showRemovedGhost: s.showRemovedGhost, showModifiedBeforeGhost: s.showModifiedBeforeGhost, ghostCapped: s.ghostCapped, ghostError: s.ghostError, stale: s.stale,
  })))
  const exploded = useViewerStore(s => s.explodeGap > 0)
  return <fieldset className="changes-before" disabled={!!stale || exploded}>
    <legend>Before geometry</legend>
    <div className="opts">
      <label><input type="checkbox" checked={showRemovedGhost} onChange={e => actions().setGhostVisibility(e.target.checked, showModifiedBeforeGhost)} /> Removed</label>
      <label><input type="checkbox" checked={showModifiedBeforeGhost} onChange={e => actions().setGhostVisibility(showRemovedGhost, e.target.checked)} /> Before (changed)</label>
    </div>
    {exploded && <small>Return to an unexploded view to see Before geometry.</small>}
    {ghostCapped && <small role="status">Some Before geometry exceeds the outline limit.</small>}
    {ghostError && <small role="status">{ghostError}</small>}
  </fieldset>
}

function Results({ summary }: { summary: CompareSummary }) {
  const { view, status, section, list, highlighted, highlightCapped, startedAt } = useCompareStore(useShallow(s => ({ view: s.view, status: s.status, section: s.section, list: s.view === 'products' ? s.products : s.entries, highlighted: s.highlighted, highlightCapped: s.highlightCapped, startedAt: s.startedAt })))
  // Product keys and record indexes are both numbers: each view keeps its own stepped row.
  const [focused, setFocused] = useState<string>()
  const productTotal = STATUSES.reduce((sum, key) => sum + summary.counts.products[key], 0)
  const entryTotal = SECTIONS.reduce((sum, key) => sum + summary.counts.entries[key], 0)
  const empty = productTotal === 0 && entryTotal === 0
  const chip = (key: string, label: string, value: number, on: boolean, pick: () => void) =>
    <button key={key} type="button" className="fchip" aria-pressed={on} onClick={pick}>{label} <span className="v">{formatNumber(value)}</span></button>
  return <>
    {view === 'products' ? <div className="chips wrap" role="group" aria-label="Product status">
      {chip('all', 'All', productTotal, status === undefined, () => actions().setStatus(undefined))}
      {STATUSES.filter(key => key !== 'unresolved' || summary.counts.products.unresolved > 0).map(key => chip(key, STATUS_LABELS[key], summary.counts.products[key], status === key, () => actions().setStatus(key)))}
    </div> : <div className="chips wrap" role="group" aria-label="Record section">
      {SECTIONS.filter(key => (key !== 'provenance' || summary.coverage.provenance?.state !== 'not_requested') && (key !== 'unresolved' || summary.counts.entries.unresolved > 0)).map(key => chip(key, SECTION_LABELS[key], summary.counts.entries[key], section === key, () => actions().setSection(key)))}
    </div>}
    <div className="chips"><span className="grow" />{list.rows.length > 0 && <span className="data mute">{formatNumber(list.rows.length)} of {count(list.total)}</span>}</div>
    {view === 'entries' && unpairedNote(summary)}
    <ul key={startedAt} className="results" aria-label={view === 'products' ? 'Affected products' : 'Changed records'} aria-busy={list.loading} data-total={list.total ?? undefined} onKeyDown={resultListKeys}>
      {empty ? <li className="results-empty">No differences in the compared categories.</li>
        : list.rows.length === 0 ? <li className="results-empty">{list.loading ? 'Loading…' : 'Nothing in this filter.'}</li>
        : view === 'products' ? (list.rows as CompareProductRow[]).map(row => <ProductRow key={row.key} row={row} focused={focused === `products:${row.key}`} onFocus={() => setFocused(`products:${row.key}`)} />)
        : (list.rows as CompareEntryRow[]).map(row => <RecordRow key={row.index} row={row} focused={focused === `records:${row.index}`} onFocus={() => setFocused(`records:${row.index}`)} />)}
    </ul>
    {list.next && <div className="rr-more"><button type="button" className="edit-button quiet" disabled={list.loading} onClick={() => void actions().loadMore()}>{list.loading ? 'Loading…' : 'Show more'}</button></div>}
    {(highlightCapped || highlighted > 0) && <p className="changes-note">{highlightCapped ? `The scene shows the first ${formatNumber(HIGHLIGHT_ROW_CAP)} products.` : `The scene shows ${plural(highlighted, 'product')} found in the workspace.`}</p>}
  </>
}

function unpairedNote(summary: CompareSummary) {
  const { duplicate_groups: duplicates, invalid, unmatched } = summary.counts
  const unpaired = duplicates + invalid.from + invalid.to + unmatched.from + unmatched.to
  if (!unpaired) return null
  return <p className="changes-note">Unpaired keys: {plural(duplicates, 'duplicate GlobalId group')}, {formatNumber(invalid.from + invalid.to)} invalid, {formatNumber(unmatched.from + unmatched.to)} unmatched. They are listed under Records and never paired by Express ID.</p>
}

/**
 * A product: a step selects and frames it, activating it also opens Properties
 * (a removed product frames its Before outline); the chevron opens its fields.
 */
function ProductRow({ row, focused, onFocus }: { row: CompareProductRow; focused: boolean; onFocus: () => void }) {
  const open = useCompareStore(s => s.expanded === row.key)
  const ghostId = row.status === 'removed' && row.from ? Number(row.from.id) : undefined
  const ghostBox = useCompareStore(s => ghostId === undefined ? undefined : s.ghostBounds.get(ghostId))
  const detail = useCompareStore(s => s.expanded === row.key && s.detail?.key === row.key ? s.detail : undefined)
  const models = useViewerStore(s => s.models)
  const target = actions().targetOf(row)
  const selected = useViewerStore(s => !!target?.inScene && s.primarySelection?.modelId === target.modelId && s.primarySelection.expressID === target.expressID)
  const name = productName(target, models)
  const locator = row.to ?? row.from
  const title = `${className(locator?.type)}${name ? ` · ${name}` : ''}`
  // A removed product has nothing live to inspect: both frame its Before outline.
  const go = (inspect: boolean) => {
    onFocus()
    if (ghostBox) { viewerStore.getState().select(null); frameProduct(ghostBox); compareStore.setState({ focusedGhost: ghostId }) }
    else if (target?.inScene) show(target, inspect)
  }
  const facts = [locator?.guid ?? row.method.replace('_', ' '), row.categories.join(', '), row.type_changed ? 'type changed' : '', row.coverage === 'partial' ? 'partial' : ''].filter(Boolean).join(' · ')
  return <ResultRow status={row.status} focused={focused} selected={selected}
    marker={<span className="gl">{GLYPH[row.status]}</span>}
    title={<span className="ell" title={`${title} · ${locatorText(row.from)} → ${locatorText(row.to)}`}>{title}</span>}
    figure={row.status === 'changed' && row.entries ? plural(row.entries, 'field') : undefined}
    detail={<><b>{STATUS_LABELS[row.status]}</b> · {facts}</>}
    expanded={open} onToggle={() => void actions().expand(row.key)}
    onStep={() => go(false)}
    onActivate={() => go(true)}>
    <div className="xtable">
      {!ghostBox && !target?.inScene && <p className="rr-note">{target ? 'No mesh in the scene for this product.' : 'Not in an open workspace model.'}</p>}
      {row.unresolved?.length ? <p className="rr-note">Unresolved: {row.unresolved.join(', ').replaceAll('_', ' ')}</p> : null}
      {!detail || (detail.loading && detail.rows.length === 0) ? <p className="rr-note">Loading details…</p>
        : detail.rows.length === 0 ? <p className="rr-note">{row.status === 'added' || row.status === 'removed' ? `${STATUS_LABELS[row.status]} as a whole.` : 'No detail rows.'}</p>
        : <ValuesTable rows={detail.rows} />}
      {detail?.next && <div className="rr-more"><span>{formatNumber(detail.rows.length)} of {count(detail.total)}</span><button type="button" className="edit-button quiet" disabled={detail.loading} onClick={() => void actions().loadMoreDetail()}>Show more</button></div>}
    </div>
  </ResultRow>
}

function entryStatus(row: CompareEntryRow): IfcCompareProductStatus {
  return row.kind === 'added' ? 'added' : row.kind === 'removed' ? 'removed' : row.category === 'unresolved' ? 'unresolved' : 'changed'
}

/** A record (entity-level change): its row steps to and activates its first product, as a product row does. */
function RecordRow({ row, focused, onFocus }: { row: CompareEntryRow; focused: boolean; onFocus: () => void }) {
  const open = useCompareStore(s => s.expanded === row.index)
  const product = row.products.length ? actions().productOf(row.products[0]!) : undefined
  const target = product ? actions().targetOf(product) : undefined
  const locator = row.to ?? row.from
  const status = entryStatus(row)
  return <ResultRow status={status} focused={focused}
    marker={<span className="gl">{GLYPH[status]}</span>}
    title={<span className="ell">{className(locator?.type)} · {fieldLabel(row)}</span>}
    figure={row.products.length ? plural(row.products.length, 'product') : undefined}
    detail={<><b>{kindLabel(row.kind)}</b> · {row.key || row.method.replace('_', ' ')} · {locatorText(row.from)} → {locatorText(row.to)}</>}
    expanded={open} onToggle={() => void actions().expand(row.index)}
    onStep={() => { onFocus(); if (target?.inScene) show(target) }}
    onActivate={() => { onFocus(); if (target?.inScene) show(target, true) }}>
    <div className="xtable">
      <ValuesTable rows={[row]} />
      {(row.reason || row.detail || row.locators?.length) && <p className="rr-note">{[row.reason?.replaceAll('_', ' '), row.detail, row.locators?.map(item => `${item.side === 'from' ? 'Before' : 'After'} #${item.id} ${className(item.type)}${item.name ? ` ${item.name}` : ''}`).join(', ')].filter(Boolean).join(' · ')}</p>}
    </div>
  </ResultRow>
}

function Value({ value, source, side }: { value: CompareValue | null; source?: string; side: 'bf' | 'af' }) {
  if (!value) return <td className="abs">—</td>
  const notes = [value.type ? className(value.type) : undefined, unitText(value.unit), source, value.truncated ? `preview of ${formatNumber(value.length)} B` : undefined].filter(Boolean)
  return <td className={side}><span className={value.truncated ? 'truncated' : undefined}>{valueText(value)}</span>
    {notes.length > 0 && <small>{notes.join(' · ')}</small>}
  </td>
}

function ValuesTable({ rows }: { rows: readonly CompareEntryRow[] }) {
  return <table className="vtable">
    <thead><tr><th scope="col" style={{ width: '38%' }}>Field</th><th scope="col">Before</th><th scope="col">After</th></tr></thead>
    <tbody>{rows.map(row => <tr key={row.index}>
      <td className="fn" title={[fieldLabel(row), CATEGORY_WORDS[row.category], fieldLabel(row) === kindLabel(row.kind) ? undefined : kindLabel(row.kind)].filter(Boolean).join(' · ')}>{fieldLabel(row)}</td>
      <Value value={row.before} source={fieldSource(row, 'from')} side="bf" />
      <Value value={row.after} source={fieldSource(row, 'to')} side="af" />
    </tr>)}</tbody>
  </table>
}
