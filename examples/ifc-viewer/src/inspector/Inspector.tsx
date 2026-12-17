import { ifcClassName } from '@aectooling/slopifc-wasm'
import { Ellipsis, Plus, Search, X } from 'lucide-react'
import { useEffect, useMemo, useRef, useState, type ReactNode } from 'react'
import { useShallow } from 'zustand/react/shallow'
import { DeleteDialog } from '../components/AuthoringControls'
import BulkEditProperties from '../components/BulkEditProperties'
import EditProperties from '../components/EditProperties'
import { EditNotice } from '../components/EditNotices'
import UnappliedDrafts from '../components/UnappliedDrafts'
import { canReplaceCategory, productCategory } from '../lib/byog-preview'
import { requestDelete, useCanDelete, useDeleteRequest, whileSelectionHolds } from '../lib/edit-actions'
import { requestElementProperties } from '../lib/element-property-request'
import { displayEditKey } from '../lib/edit-values'
import { ICON, SMALL_ICON } from '../shell/icons'
import { editFieldKey, MAX_BULK_SELECTION, useEditStore } from '../stores/edit-store'
import { openImport } from '../stores/import-preview-store'
import { closeInspector, openInspector, useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import type { LoadedIfc, PropertySection, ViewerModel as ModelEntry } from '../types'
import ImportGeometry from './ImportGeometry'
import { classHasAttribute, FindQuery, GEOMETRY_LABELS, hasEditableGeometry, IDENTITY, launchEdit, useFind, useImporting } from './inspector-state'
import { ViewRow } from './PropertyRow'
import Section, { Badge } from './Section'
import './inspector.css'

type PropertyResult = { modelId: string; revision: number; expressID: number } & ({ status: 'ready'; sections: readonly PropertySection[] } | { status: 'error'; message: string })

// Identity read from the snapshot's metadata table, by express ID.
const metadataRows = new WeakMap<LoadedIfc, Map<number, number>>()
function metadataText(model: LoadedIfc, id: number, column: string) {
  const table = model.snapshot.metadata
  if (!table) return undefined
  let rows = metadataRows.get(model)
  if (!rows) {
    rows = new Map()
    for (let row = 0; row < table.count; row++) rows.set(Number(table.expressIDs[row]), row)
    metadataRows.set(model, rows)
  }
  const values = table.column(column), row = rows.get(id)
  return values?.kind === 'utf8' && row !== undefined ? values.get(row) ?? undefined : undefined
}

/** Name, type and storey for the header; the name follows an unsaved rename. */
function useElementHeader(entry: ModelEntry, id: number) {
  const renamed = useEditStore(state => state.documents[entry.id]?.model === entry.model ? state.documents[entry.id]?.values[editFieldKey(id, 'Name')] : undefined)
  const { model } = entry
  return useMemo(() => {
    const original = model.liveIdentity?.get(id)?.Name ?? metadataText(model, id, 'Name') ?? ''
    const structure = (model.liveStructure?.productStructure ?? model.snapshot.productStructure)?.find(row => row.expressID === id)
    // The IFC assignment first, as Location showed; else the storey inferred from geometry.
    const level = structure?.levelExpressID ?? model.instances.find(row => row.expressID === id)?.levelExpressID
    return {
      name: renamed === undefined ? original : displayEditKey(renamed, original),
      category: productCategory(model, id),
      type: structure?.typeName ?? '',
      storey: model.levels.find(row => row.expressID === level)?.name ?? '',
    }
  }, [model, id, renamed])
}

function Close() {
  return <button type="button" className="ib" aria-label="Close inspector" title="Close  P" onClick={closeInspector}><X {...SMALL_ICON} /></button>
}

/** ⋯: Delete, Replace geometry…, Copy GlobalId. */
function MoreMenu({ entry, ids }: { entry: ModelEntry; ids: readonly number[] }) {
  const [open, setOpen] = useState(false)
  const [copied, setCopied] = useState('')
  const busy = useEditStore(state => !!state.busy)
  const deletable = useCanDelete()
  const active = useViewerStore(state => state.activeModelId === entry.id)
  const root = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  useEffect(() => {
    if (!open) return
    const outside = (event: PointerEvent) => { if (!root.current?.contains(event.target as Node)) setOpen(false) }
    document.addEventListener('pointerdown', outside)
    return () => document.removeEventListener('pointerdown', outside)
  }, [open])
  const single = ids.length === 1 ? ids[0] : undefined
  const guid = single === undefined ? undefined : entry.model.liveIdentity?.get(single)?.GlobalId ?? metadataText(entry.model, single, 'GlobalId')
  const replaceable = active && single !== undefined && canReplaceCategory(productCategory(entry.model, single))
  const close = (focus = true) => { setOpen(false); if (focus) trigger.current?.focus() }
  return <div className="more" ref={root} onKeyDown={event => { if (event.key === 'Escape' && open) { event.preventDefault(); event.stopPropagation(); close() } }}>
    <button ref={trigger} type="button" className="ib" aria-label="More actions" aria-haspopup="menu" aria-expanded={open} title="More" onClick={() => setOpen(!open)}><Ellipsis {...SMALL_ICON} size={14} /></button>
    {open && <div className="pop menu more-menu" role="menu" aria-label="More actions">
      <button type="button" role="menuitem" className="menu-item" disabled={!deletable} onClick={() => { close(false); requestDelete(trigger.current) }}>Delete</button>
      <button type="button" role="menuitem" className="menu-item" disabled={busy || !replaceable} onClick={() => { close(false); void openImport(entry.id, true) }}>Replace geometry…</button>
      <hr />
      <button type="button" role="menuitem" className="menu-item" disabled={!guid} onClick={() => {
        void navigator.clipboard?.writeText(guid ?? '').then(() => setCopied('GlobalId copied'), () => setCopied('Could not copy the GlobalId'))
        close()
      }}>Copy GlobalId</button>
    </div>}
    <span className="sr-only" role="status">{copied}</span>
  </div>
}

/** Before the model's edit document opens: the values as read from the file, each ready to edit. */
function ViewSections({ entry, expressID }: { entry: ModelEntry; expressID: number }) {
  const active = useViewerStore(state => state.activeModelId === entry.id)
  const editRevision = useEditStore(state => state.documents[entry.id]?.revision)
  const model = entry.model
  const [result, setResult] = useState<PropertyResult | null>(null)
  const [retry, setRetry] = useState(0)
  const matches = useFind()
  useEffect(() => {
    const modelId = entry.id, revision = model.revision ?? 0
    return requestElementProperties(model, expressID, value => setResult({ modelId, expressID, revision, ...value }))
  }, [model, expressID, retry, entry.id, editRevision])
  const current = result?.modelId === entry.id && result.expressID === expressID && result.revision === (model.revision ?? 0) ? result : null
  if (!current) return <p className="istatus" role="status">Loading properties…</p>
  if (current.status === 'error') return <div className="notice" role="alert"><span>Could not load properties: <span className="type-data">{current.message}</span></span>
    <button type="button" className="btn-q" onClick={() => { setResult(null); setRetry(value => value + 1) }}>Try again</button></div>
  // Class, type and storey are in the header. Identity has the rows the open
  // document has. Quantity sets read as one Quantities section.
  const label = (name: string) => IDENTITY.find(row => row.attribute === name)?.label ?? name
  const shown = (section: PropertySection) => section.rows.filter(row => matches(`${section.title} ${label(row.name)} ${row.value}`))
  const sections = current.sections.filter(section => section.key !== 'type' && section.key !== 'location')
  const read = sections.find(section => section.key === 'identity')?.rows ?? []
  const identity: PropertySection = { key: 'identity', title: 'Identity', rows: IDENTITY.map(({ attribute }) => read.find(row => row.name === attribute) ?? { name: attribute, value: '' }) }
  const quantities = sections.filter(section => section.key.startsWith('quantity-set-'))
  const psets = sections.filter(section => section.key.startsWith('property-set-'))
  const row = (section: PropertySection, property: PropertySection['rows'][number], index: number) =>
    <ViewRow key={`${section.key}:${property.name}:${index}`} modelId={entry.id} expressID={expressID} section={section} property={property}
      absent={section.key === 'identity' && !classHasAttribute(productCategory(model, expressID), property.name, model.stats.schema)} />
  const plain = (section: PropertySection) => {
    const rows = shown(section)
    return rows.length > 0 && <Section key={section.key} title={section.title} badges={section.key.endsWith('-type') && <Badge>Type</Badge>}>
      {rows.map((property, index) => row(section, property, index))}
    </Section>
  }
  // The open document's order: Identity, Geometry, property sets, Quantities, Materials.
  return <>
    {plain(identity)}
    {hasEditableGeometry(model, expressID) && GEOMETRY_LABELS.some(matches) && <Section title="Geometry" className="geo">
      <div className="gsub"><p className="istatus">Edit geometry opens the model for editing and reads its dimensions.</p>
        <div className="acts"><button type="button" className="btn-q" disabled={!active} onClick={event => void launchEdit(entry.id, event.currentTarget, () => {})}>Edit geometry</button></div></div>
    </Section>}
    {psets.map(plain)}
    {quantities.some(section => shown(section).length) && <Section title="Quantities">
      {quantities.flatMap(section => shown(section).map((property, index) => row(section, property, index)))}
    </Section>}
    {sections.filter(section => section.key === 'materials').map(section => shown(section).length > 0 && <Section key={section.key} title={section.title}>
      {shown(section).map((property, index) => row(section, property, index))}
    </Section>)}
  </>
}

/**
 * The inspector (spec 3.5, 6.8): the selection and nothing else. Values are
 * text at rest and edit in place; the first edit intent opens the model's
 * edit document. While an import is active, its form is the content.
 */
export default function Inspector({ closable }: { closable: boolean }) {
  const importing = useImporting()
  useEffect(() => { if (importing) openInspector() }, [importing])
  const { models, primary, activeModelId } = useViewerStore(useShallow(state => ({ models: state.models, primary: state.primarySelection, activeModelId: state.activeModelId })))
  const editingId = useEditStore(state => state.editingId)
  const busy = useEditStore(state => !!state.busy)
  const editModel = useEditStore(state => state.editingId ? state.documents[state.editingId]?.model : undefined)
  const entry = models.find(item => item.id === primary?.modelId) ?? null
  const selections = models.filter(item => item.selected.size > 0)
  const ids = useMemo(() => entry ? [...entry.selected] : [], [entry])
  const selectionKey = `${entry?.id}:${ids.slice().sort((a, b) => a - b).join(',')}`
  const editing = !!entry && editingId === entry.id && editModel === entry.model
  const [filter, setFilter] = useState('')
  const [adding, setAdding] = useState(false)
  const deleting = useDeleteRequest(state => state.request)
  const find = useRef<HTMLInputElement>(null)
  // A new selection drops a pending Add property set.
  useEffect(() => { setAdding(false) }, [selectionKey])
  // The delete dialog keeps its place while the deleted selection empties.
  const withDialog = (aside: ReactNode) => <>{aside}{deleting && <DeleteDialog id={deleting.id} products={deleting.products} onClose={() => useDeleteRequest.setState({ request: null })} />}</>
  if (importing) return withDialog(<aside aria-label="Properties" className="inspector"><ImportGeometry /></aside>)
  if (!entry || !primary) return withDialog(<aside aria-label="Properties" className="inspector">
    <div className="ihead"><div className="l1"><span className="lbl">Inspector</span>{closable && <span className="ibs"><Close /></span>}</div></div>
    <div className="empty-insp"><strong className="type-strong">Nothing selected</strong><p>Click an element. Drag to select several.</p></div>
  </aside>)
  const several = ids.length > 1
  return withDialog(<aside aria-label="Properties" className={filter.trim() ? 'inspector finding' : 'inspector'}>
    {several ? <SelectionHeader entry={entry} ids={ids} closable={closable} />
      : <ElementHeader entry={entry} id={primary.expressID} closable={closable} />}
    <div className="ifind"><label className="inp"><Search {...SMALL_ICON} /><input ref={find} type="search" aria-label="Find property" placeholder="Find property   /" value={filter} onChange={event => setFilter(event.target.value)}
      onKeyDown={event => { if (event.key === 'Escape' && filter) { event.preventDefault(); event.stopPropagation(); setFilter('') } }} /></label></div>
    <div className="inotes">
      <ResultNotice />
      <EditNotice />
      {editModel && editingId && <UnappliedDrafts model={editModel} modelId={editingId} selected={entry.id === editingId ? primary.expressID : null} />}
    </div>
    <FindQuery.Provider value={filter.trim().toLowerCase()}>
      {selections.length > 1 ? <p className="notice" role="status">Select elements from one model to edit them together.</p>
        : several ? editing ? <BulkEditProperties key={selectionKey} model={entry.model} ids={ids} adding={adding} onAdded={() => setAdding(false)} />
          : <div className="inotes"><p className="istatus">Edit the fields these {ids.length} elements share, in one undo step.</p>
            <button type="button" className="btn-s" disabled={busy || entry.id !== activeModelId || ids.length > MAX_BULK_SELECTION} onClick={event => void launchEdit(entry.id, event.currentTarget, () => {})}>Edit common fields</button></div>
        : editing ? <EditProperties key={`${entry.id}:${primary.expressID}`} model={entry.model} expressID={primary.expressID} adding={adding} onAdded={() => setAdding(false)} />
          : <ViewSections key={`${entry.id}:${primary.expressID}`} entry={entry} expressID={primary.expressID} />}
    </FindQuery.Provider>
    <div className="ifoot"><button type="button" className="btn-s" disabled={busy || selections.length > 1 || entry.id !== activeModelId || ids.length > MAX_BULK_SELECTION}
      onClick={event => void launchEdit(entry.id, event.currentTarget, whileSelectionHolds(() => setAdding(true)))}><Plus {...ICON} size={14} />Add property set</button></div>
  </aside>)
}

function ElementHeader({ entry, id, closable }: { entry: ModelEntry; id: number; closable: boolean }) {
  const { name, category, type, storey } = useElementHeader(entry, id)
  return <div className="ihead">
    <div className="l1"><span className="lbl">{category ? ifcClassName(category) : 'Element'}</span><span className="type-data mute">#{id}</span>
      <span className="ibs"><MoreMenu entry={entry} ids={[id]} />{closable && <Close />}</span></div>
    <div className="l2">{name || <span className="faint">Unnamed</span>}</div>
    {(type || storey) && <div className="l3">{[type, storey].filter(Boolean).join(' · ')}</div>}
  </div>
}

function SelectionHeader({ entry, ids, closable }: { entry: ModelEntry; ids: readonly number[]; closable: boolean }) {
  const classes = useMemo(() => {
    const counts = new Map<string, number>()
    for (const id of ids) { const name = ifcClassName(productCategory(entry.model, id) ?? 'Element'); counts.set(name, (counts.get(name) ?? 0) + 1) }
    return [...counts].sort((a, b) => b[1] - a[1]).map(([name, count]) => `${name} ${count}`).join(', ')
  }, [entry, ids])
  return <div className="ihead">
    <div className="l1"><span className="lbl">Selection</span><span className="ibs"><MoreMenu entry={entry} ids={ids} />{closable && <Close />}</span></div>
    <div className="l2">{ids.length} elements</div>
    <div className="l3">{classes}</div>
  </div>
}

/** The reason of the result this element was opened from (spec 3.5): a failure has the red bar, a note an ink frame, a stale result a dashed one. */
function ResultNotice() {
  const notice = useUiStore(state => state.resultNotice)
  return notice ? <p className={`notice result-notice${notice.tone === 'stale' ? ' dash' : ''}`} data-tone={notice.tone} role="status">{notice.text}</p> : null
}
