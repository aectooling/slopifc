import { ArrowUpDown, ChevronDown, Download } from 'lucide-react'
import { useEffect, useId, useRef, useState, type RefObject } from 'react'
import { useShallow } from 'zustand/react/shallow'
import type { IfcPointList, IfcViewSelector } from '@aectooling/slopifc-wasm'
import { isIfcFile } from '../lib/file-open'
import { formatNumber } from '../lib/format'
import { pointChoices, selectorKey, selectorLabel, sideName, type CompareSide, type CompareSummary } from '../lib/compare-run'
import { editorQueue } from '../lib/edit-queue'
import { openExport } from '../lib/edit-actions'
import { compareStore, useCompareStore } from '../stores/compare-store'
import { editStore, useEditStore, type EditDocument } from '../stores/edit-store'
import { useExportStore } from '../stores/export-store'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import type { ViewerModel } from '../types'
import CompareResults, { BeforeGeometry } from './CompareResults'
import { ChangesHeader, LedgerRows } from './Ledger'

type Pair = { from?: CompareSide; to?: CompareSide }
type Which = 'from' | 'to'
/** Fields is the change ledger; Products and Records are a comparison's. */
type View = 'fields' | 'products' | 'entries'
const VIEW_NAMES: Record<View, string> = { fields: 'Fields', products: 'Products', entries: 'Records' }

/** Before = Last save or As opened and After = Now, on one model: the pair whose changes are also the ledger, so it has Fields. */
function ledgerPair({ from, to }: Pair): { modelId: string; at: 'saved' | 'original' } | undefined {
  if (from?.kind !== 'model' || to?.kind !== 'model' || from.modelId !== to.modelId || to.at !== 'current') return undefined
  return from.at === 'saved' || from.at === 'original' ? { modelId: from.modelId, at: from.at } : undefined
}

/**
 * The Changes tab (spec 3.4, 6.6): Undo, Redo and Export IFC…; Before and
 * After; then Fields (the ledger), Products or Records. Fields exists for
 * "Last save → Now" and "As opened → Now"; Products and Records run the pair
 * as a comparison, reached through the switch. Choosing both ends runs a
 * comparison; choosing the ledger pair returns to Fields (A8).
 */
export default function ChangesTab() {
  const compare = useCompareStore(useShallow(s => ({ active: s.active, from: s.from, to: s.to, phase: s.phase, summary: s.summary, view: s.view })))
  const models = useViewerStore(s => s.models)
  const activeModelId = useViewerStore(s => s.activeModelId)
  // The scene shows a ready comparison only through the Changes lens, and its chip ends it.
  const lensChip = useViewerStore(s => s.models.length > 0 && s.lens === 'changes')
  const doc = useEditStore(s => activeModelId && s.editingId === activeModelId ? s.documents[activeModelId] : undefined)
  const [choice, setChoice] = useState<'saved' | 'original'>('saved')
  const points = usePoints(models)
  const fromInput = useRef<HTMLInputElement>(null)
  // Before a first save, "Last save" is the opened file, and the ledger's saved projection is that baseline.
  const baseline = doc?.savedAt ? choice : 'saved'
  const ledger: Pair = activeModelId ? { from: { kind: 'model', modelId: activeModelId, at: doc?.savedAt && choice === 'saved' ? 'saved' : 'original' }, to: { kind: 'model', modelId: activeModelId, at: 'current' } } : {}
  const view: View = compare.active ? compare.view : 'fields'
  const pair: Pair = compare.active ? { from: compare.from, to: compare.to } : ledger
  const own = ledgerPair(pair)
  // A8: the ledger pair shows Fields; that ends a comparison and clears its lens. The ledger is the pair's model's.
  const showFields = (at: NonNullable<ReturnType<typeof ledgerPair>>) => {
    if (compareStore.getState().active) compareStore.getState().leave()
    if (at.modelId !== viewerStore.getState().activeModelId) viewerStore.getState().setActiveModel(at.modelId)
    setChoice(at.at)
  }
  /** A picker choosing the ledger pair returns to Fields (A8); Swap keeps the view it is in. */
  const choose = (next: Pair, keepView = false) => {
    const at = ledgerPair(next)
    if (at && !keepView) return showFields(at)
    compareStore.getState().choose(next)
  }
  const pickView = (next: View) => {
    if (next === view) return
    if (next === 'fields') {
      if (own) showFields(own)
    } else if (compare.active) compareStore.getState().setView(next)
    else {
      compareStore.setState({ view: next })
      compareStore.getState().choose(pair)
    }
  }
  const pick = (which: Which, side: CompareSide | undefined) => choose({ ...pair, [which]: side })
  const empty = (message: string) => <div className="sheet-empty">
    <strong>{message}</strong>
    Edits you make are listed here.
    <div><button type="button" className="edit-button" onClick={() => fromInput.current?.click()}>Compare with another file…</button></div>
  </div>
  const showing = compare.active && compare.phase === 'ready' && compare.summary?.status !== 'schema_mismatch'
  const views: View[] = own ? ['fields', 'products', 'entries'] : ['products', 'entries']
  return <>
    {activeModelId && <ChangesHeader />}
    <div className="ends" role="group" aria-label="Compare">
      <Endpoint which="from" side={pair.from} pair={pair} models={models} points={points} summary={compare.summary} input={fromInput} onPick={pick} />
      <div className="swaprow">
        <button type="button" className="sheet-x" aria-label="Swap Before and After" title={view === 'fields' ? 'Fields lists your edits from Before to Now. Choose Products or Records to swap.' : 'Swap Before and After'}
          disabled={view === 'fields' || !pair.from || !pair.to || compare.phase === 'running'} onClick={() => choose({ from: pair.to, to: pair.from }, true)}><ArrowUpDown size={14} /></button>
      </div>
      <Endpoint which="to" side={pair.to} pair={pair} models={models} points={points} summary={compare.summary} onPick={pick} />
    </div>
    {pair.from && pair.to && <div className="chips changes-view">
      <span className="seg sm" role="group" aria-label="Show">
        {views.map(item => <button key={item} type="button" aria-pressed={view === item} onClick={() => pickView(item)}>{VIEW_NAMES[item]}</button>)}
      </span>
    </div>}
    <div className="sheet-scroll changes-scroll">
      {compare.active ? <CompareResults lensChip={lensChip} /> : doc && activeModelId ? <LedgerRows key={activeModelId} modelId={activeModelId} baseline={baseline} empty={empty} /> : empty('No changes since you opened the file.')}
    </div>
    {showing && lensChip && <BeforeGeometry />}
    <Footer comparing={compare.active} ready={compare.phase === 'ready'} doc={doc} activeModelId={activeModelId} onKept={points.refresh} />
  </>
}

/**
 * One end: a field showing the name and a data line, over a native select
 * (keyboard, screen readers and the phone's picker for free). Its options are
 * every open model at each of its points, the chosen file, and "IFC file…".
 */
function Endpoint({ which, side, pair, models, points, summary, input, onPick }: { which: Which; side?: CompareSide; pair: Pair; models: readonly ViewerModel[]; points: Points; summary?: CompareSummary; input?: RefObject<HTMLInputElement | null>; onPick: (which: Which, side: CompareSide | undefined) => void }) {
  const label = which === 'from' ? 'Before' : 'After'
  const own = useRef<HTMLInputElement>(null)
  const file = input ?? own
  const id = useId()
  const documents = useEditStore(s => s.documents)
  const [over, setOver] = useState(false), [notice, setNotice] = useState('')
  const options: { value: string; label: string; side: CompareSide }[] = []
  models.forEach((entry, index) => {
    const doc = documents[entry.id]
    const choices = points.choices(entry.id)
    if (doc?.savedAt && !choices.includes('saved')) choices.splice(1, 0, 'saved')
    for (const at of choices) options.push({ value: `m:${index}:${selectorKey(at)}`, label: `${entry.model.name} · ${selectorLabel(at)}`, side: { kind: 'model', modelId: entry.id, at } })
  })
  if (pair.from?.kind === 'file' && which === 'from' || pair.to?.kind === 'file' && which === 'to') options.push({ value: 'file', label: (side as { file: File }).file.name, side: side! })
  const value = !side ? '' : side.kind === 'file' ? 'file' : options.find(option => option.side.kind === 'model' && option.side.modelId === side.modelId && selectorKey(option.side.at) === selectorKey(side.at))?.value
  // A side naming a point this list no longer offers still shows as chosen.
  if (side && value === undefined) options.push({ value: 'chosen', label: sideName(side, models), side })
  // Only an IFC changes the pair; anything else leaves it and says why.
  const take = (files: FileList | null) => {
    const list = [...files ?? []], chosen = list.find(isIfcFile)
    setNotice(chosen || !list.length ? '' : `${list[0]!.name} is not an IFC file.`)
    if (chosen) onPick(which, { kind: 'file', file: chosen })
  }
  return <div className={`endpt${over ? ' over' : ''}`}
    onDragOver={event => { if (!event.dataTransfer.types.includes('Files')) return; event.preventDefault(); event.stopPropagation(); setOver(true) }}
    onDragLeave={() => setOver(false)}
    onDrop={event => { if (!event.dataTransfer.files.length) return; event.preventDefault(); event.stopPropagation(); setOver(false); take(event.dataTransfer.files) }}>
    <label className="lbl" htmlFor={id}>{label}</label>
    <div className={`field${side ? '' : ' none'}`}>
      <span className="n"><span className="ell">{side ? sideName(side, models) : 'Choose a file or a model point'}</span><ChevronDown size={12} strokeWidth={1.5} /></span>
      <span className="data mute ell">{side ? endpointDetail(side, models, documents, points, summary?.endpoints[which]) : 'Or drop an IFC here. It is not added to the workspace.'}</span>
      <select id={id} aria-label={`${label} revision`} value={value ?? 'chosen'} onChange={event => {
        setNotice('')
        if (event.target.value === 'pick') { event.target.value = value ?? ''; file.current?.click(); return }
        onPick(which, options.find(option => option.value === event.target.value)?.side)
      }}>
        {!side && <option value="" disabled>Choose…</option>}
        {options.map(option => <option key={option.value} value={option.value}>{option.label}</option>)}
        <option value="pick">IFC file…</option>
      </select>
    </div>
    {notice && <p className="changes-note" role="alert">{notice}</p>}
    <input ref={file} hidden type="file" accept=".ifc" aria-label={`${label} IFC file`} onChange={event => { take(event.target.files); event.target.value = '' }} />
  </div>
}

/** A file and As opened carry their digest; every other point its revision (spec 6.6). */
function endpointDetail(side: CompareSide, models: readonly ViewerModel[], documents: Record<string, EditDocument>, points: Points, info?: CompareSummary['endpoints']['from']) {
  const sha = (hex?: string) => hex ? `sha256 ${hex.slice(0, 12)}` : undefined
  if (side.kind === 'file') return [info?.schema, `${formatNumber(side.file.size)} B`, sha(info?.source_digest)].filter(Boolean).join(' · ')
  const model = models.find(entry => entry.id === side.modelId)?.model
  const schema = info?.schema ?? model?.stats.schema
  // The opened file's own digest, so Fields shows it as a comparison does.
  if (side.at === 'original') return [schema, model ? `${formatNumber(model.stats.fileSize)} B` : undefined, sha(points.digest(side.modelId) ?? info?.source_digest)].filter(Boolean).join(' · ')
  const revision = side.at === 'current' ? documents[side.modelId]?.revision ?? 0 : info?.revision ?? points.revision(side.modelId, side.at)
  return [schema, revision !== undefined ? `revision ${revision}` : undefined].filter(Boolean).join(' · ')
}

/** `refresh`: read the points again (after Keep current or a save). */
type Points = { choices: (modelId: string) => IfcViewSelector[]; revision: (modelId: string, at: IfcViewSelector) => string | undefined; digest: (modelId: string) => string | undefined; refresh: () => void }

/** The point a selector names, in a model's list. */
function pointOf(list: IfcPointList | undefined, at: IfcViewSelector) {
  if (typeof at === 'object' && 'revision' in at) return at.revision
  return list?.points.find(point => at === 'saved' ? point.kind === 'saved' : typeof at === 'object' && point.kind === 'named' && point.name === at.point)?.stamp
}

/**
 * Each open model's revisions, from `session.getPoints()`, read when a model
 * opens or closes, after a save and after Keep current; listed in time order:
 * As opened, then saved and kept points by revision, then Now.
 */
function usePoints(models: readonly ViewerModel[]): Points {
  const [token, setToken] = useState(0)
  const saves = useEditStore(s => Object.values(s.documents).map(doc => doc.savedAt?.time ?? '').join())
  // Selection replaces `models` on every click; the points change only with the models themselves.
  const ids = models.map(entry => entry.id).join()
  const [lists, setLists] = useState<ReadonlyMap<string, IfcPointList | undefined>>(new Map())
  // The opened file's sha256 never changes; read it once per model.
  const [digests, setDigests] = useState<ReadonlyMap<string, string>>(new Map())
  useEffect(() => {
    let live = true
    for (const entry of viewerStore.getState().models) {
      if (digests.has(entry.id)) continue
      void entry.model.session.getSourceDigest().then(hex => { if (live) setDigests(map => new Map(map).set(entry.id, hex)) }, () => {})
    }
    return () => { live = false }
  // eslint-disable-next-line react-hooks/exhaustive-deps -- `digests` only skips models already read
  }, [ids])
  useEffect(() => {
    let live = true
    void Promise.all(viewerStore.getState().models.map(entry => entry.model.session.getPoints().then(list => [entry.id, list] as const, () => [entry.id, undefined] as const)))
      .then(read => { if (live) setLists(new Map(read)) })
    return () => { live = false }
  }, [ids, token, saves])
  return {
    choices: modelId => {
      const list = lists.get(modelId)
      const order = (at: IfcViewSelector) => at === 'original' ? -1 : at === 'current' ? Infinity : Number(pointOf(list, at)?.revision ?? 0)
      return pointChoices(list).sort((a, b) => order(a) - order(b))
    },
    revision: (modelId, at) => pointOf(lists.get(modelId), at)?.revision.toString(),
    digest: modelId => digests.get(modelId),
    refresh: () => setToken(value => value + 1),
  }
}

function receiptWords(state: string, matched: boolean) {
  if (state === 'saved') return matched ? 'verified' : 'saved'
  if (state === 'download-requested') return 'not marked saved'
  return state.replaceAll('-', ' ')
}

/** The footer: the last export's receipt for the ledger, Export JSON for a comparison, Options for both. */
function Footer({ comparing, ready, doc, activeModelId, onKept }: { comparing: boolean; ready: boolean; doc?: EditDocument; activeModelId: string | null; onKept: () => void }) {
  const [open, setOpen] = useState(false)
  const exporting = useCompareStore(s => s.exporting)
  const receipt = useExportStore(s => activeModelId ? s.receipts[activeModelId] : undefined)
  return <>
    {open && <Options doc={doc} activeModelId={activeModelId} onKept={onKept} />}
    <div className="sheet-foot changes-foot">
      <button type="button" className="edit-button quiet" aria-expanded={open} onClick={() => setOpen(!open)}>Options <ChevronDown size={12} strokeWidth={1.5} /></button>
      {comparing && <button type="button" className="edit-button quiet" disabled={!ready || exporting} title="Summary with stamps and coverage, then every product and entry page" onClick={() => void compareStore.getState().exportJson()}><Download size={13} /> {exporting ? 'Exporting…' : 'Export JSON'}</button>}
      <span className="grow" />
      {!comparing && receipt && <span className="last-export">
        <span className="mute">Last export</span>
        <span className="data">{new Date(receipt.time).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}</span>
        <span className="mute">·</span>
        <button type="button" className="edit-button quiet" title={`${receipt.name} · revision ${receipt.revision}. Export IFC…`} onClick={() => void openExport()}>{receiptWords(receipt.state, receipt.readBack?.state === 'matched')} ▸</button>
      </span>}
    </div>
  </>
}

/** GlobalIds only and provenance rerun a shown comparison; Keep current names the active model's edits as a point to compare against. */
function Options({ doc, activeModelId, onKept }: { doc?: EditDocument; activeModelId: string | null; onKept: () => void }) {
  const { mode, provenance, active, from, to } = useCompareStore(useShallow(s => ({ mode: s.mode, provenance: s.provenance, active: s.active, from: s.from, to: s.to })))
  const [name, setName] = useState(''), [message, setMessage] = useState(''), [keeping, setKeeping] = useState(false)
  const set = (request: { mode?: typeof mode; provenance?: boolean }) => {
    if (active && from && to) void compareStore.getState().run(request)
    else compareStore.setState(request)
  }
  const keep = () => {
    const model = doc?.model
    if (!model || !activeModelId) return
    const point = name.trim()
    setKeeping(true); setMessage('')
    // A barrier in the editor queue: every queued edit commits first, as Export waits.
    void editorQueue.drain(async () => { await editStore.getState().waitForIdle(); return model.session.retainPoint(point ? { name: point } : {}) }).then(stamp => {
      setName('')
      onKept()
      setMessage(`Kept ${point ? `“${point}”` : `revision ${stamp.revision}`}. Choose it as Before or After.`)
    }, error => setMessage(error instanceof Error ? error.message : String(error))).finally(() => setKeeping(false))
  }
  return <div className="changes-options" role="group" aria-label="Compare options">
    <label><input type="checkbox" checked={mode === 'guid_only'} onChange={event => set({ mode: event.target.checked ? 'guid_only' : 'semantic' })} /> GlobalIds only (across IFC releases)</label>
    <label><input type="checkbox" disabled={mode === 'guid_only'} checked={provenance && mode === 'semantic'} onChange={event => set({ provenance: event.target.checked })} /> Include provenance (header, owner history)</label>
    {doc && <div className="keep">
      <input aria-label="Point name" placeholder="Point name (optional)" value={name} onChange={event => setName(event.target.value)} />
      <button type="button" className="edit-button" disabled={keeping} onClick={keep}>Keep current</button>
    </div>}
    {message && <p role="status">{message}</p>}
  </div>
}
