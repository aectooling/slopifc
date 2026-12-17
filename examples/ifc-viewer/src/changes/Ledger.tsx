import { ifcClassName } from '@aectooling/slopifc-wasm'
import { Redo2, Undo2 } from 'lucide-react'
import { useCallback, useEffect, useMemo, useState, useSyncExternalStore, type ReactNode } from 'react'
import { openInspector } from '../stores/ui-store'
import { editFieldKey, editStore, unsavedChanges, unsavedLabel, useEditStore, useUnsaved } from '../stores/edit-store'
import { useViewerStore } from '../stores/viewer-store'
import { showProducts } from '../lib/frame-products'
import { ledgerValue, ledgerEntries, groupBulkChanges, scopeLabel, structureExplanation, addedSetProperties, bulkStructureDescription, type LedgerEntry } from '../lib/change-ledger'
import { bulkFieldKey } from '../lib/bulk-edit'
import { fulfillEditFocus, requestEditFocus } from '../lib/edit-focus'
import { announceImplicitEdit } from '../lib/edit-feedback'
import { flushEditDrafts } from '../lib/edit-drafts'
import { describeEditError } from '../lib/edit-errors'
import { enqueueLedgerRevert } from '../lib/revert-ledger'
import { editorQueue } from '../lib/edit-queue'
import { enqueueHistory, openExport } from '../lib/edit-actions'
import { getFieldDrafts, subscribeDrafts } from '../lib/edit-draft-state'
import ResultRow from '../check/ResultRow'
import { resultListKeys } from '../check/result-keys'

const LEDGER_PAGE_SIZE = 20

/** Undo and Redo name what they act on: a field draft, queued actions, or the
 * history entry. The focused field's draft wins. */
function useHistoryNames() {
  const doc = useEditStore(state => state.editingId ? state.documents[state.editingId] : undefined)
  const queued = useSyncExternalStore(editorQueue.subscribe, editorQueue.getPending, editorQueue.getPending)
  const drafts = useSyncExternalStore(subscribeDrafts, () => getFieldDrafts(doc?.model), () => getFieldDrafts(doc?.model))
  const hasDraft = [...drafts.values()].some(draft => draft.phase !== 'queued')
  const [focusedKey, setFocusedKey] = useState<string | null>(null)
  useEffect(() => {
    const update = () => setFocusedKey(document.activeElement?.getAttribute('data-edit-field-key') ?? null)
    update()
    document.addEventListener('focusin', update)
    return () => document.removeEventListener('focusin', update)
  }, [])
  const focusedDraft = focusedKey ? drafts.get(focusedKey) : undefined
  const draftLabel = focusedKey && focusedDraft && focusedDraft.phase !== 'queued' ? focusedKey.slice(focusedKey.indexOf(':') + 1) : ''
  const undo = doc?.fieldHistory[doc.cursor - 1]?.label, redo = doc?.fieldHistory[doc.cursor]?.label
  const name = (verb: string, label?: string) => draftLabel ? `${verb}: discard ${draftLabel} draft` : queued ? `${verb}: after queued actions` : label ? `${verb}: ${label}` : verb
  return {
    undoName: name('Undo', undo),
    redoName: name('Redo', redo),
    canUndo: !!doc && (hasDraft || !!queued || doc.cursor > 0),
    canRedo: !!doc && (hasDraft || !!queued || doc.cursor < doc.history.length),
  }
}

/** The active model's edit state in words. */
function useLedgerText() {
  const state = useEditStore(state => state)
  const doc = state.editingId ? state.documents[state.editingId] : undefined
  // Unsaved records in the other open models: "No changes" must not hide them.
  const elsewhere = useUnsaved(state.editingId)
  const clean = elsewhere ? `No changes in this model · ${elsewhere} unsaved in other models` : 'No changes'
  if (!doc) return clean
  const count = unsavedChanges(doc), clock = (time: string) => new Date(time).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })
  const point = doc.savedAt ? `Saved ${clock(doc.savedAt.time)}` : ''
  return state.busy || (doc.diffPending ? 'Changes unavailable · refresh' : point ? `${point}${count ? ` · ${unsavedLabel(doc)}` : ''}` : count ? unsavedLabel(doc) : clean)
}

/** The edit document's state for assistive tech and tests: always mounted,
 * so it reports while the Changes tab is closed. Absent until the active
 * model's first edit opens its document. */
export function LedgerStatus() {
  const state = useEditStore(state => state)
  const activeId = useViewerStore(viewer => viewer.activeModelId)
  const text = useLedgerText()
  const doc = state.editingId && state.editingId === activeId ? state.documents[state.editingId] : undefined
  if (!doc) return null
  const count = unsavedChanges(doc), undo = doc.fieldHistory[doc.cursor - 1]?.label
  return <span id="ledger-status" aria-live="polite" aria-atomic="true" data-revision={doc.revision} data-busy={!!state.busy} data-unsaved={doc.diffPending ? undefined : count} data-ledger-ms={doc.ledgerMs} data-core-diff-ms={doc.diffMs} data-core-diff-roundtrip-ms={doc.diffRoundtripMs} title={`Revision ${doc.revision} · ${count} record differences${undo ? ` · Next undo: ${undo}` : ''}`}>{text}</span>
}

/** The Changes tab's controls row (spec 6.6): Undo and Redo at the left, the
 * state in words, Export IFC… at the right. */
export function ChangesHeader() {
  const { undoName, redoName, canUndo, canRedo } = useHistoryNames()
  const text = useLedgerText()
  const [exporting, setExporting] = useState(false)
  const exportIfc = async () => {
    setExporting(true)
    try { await openExport() } finally { setExporting(false) }
  }
  return <div className="sheet-ctl changes-head">
    <button className="sheet-x" disabled={!canUndo} aria-label={undoName} title={`${undoName} (Ctrl+Z)`} onPointerDown={event => event.preventDefault()} onClick={() => void enqueueHistory(false)}><Undo2 size={14} /></button>
    <button className="sheet-x" disabled={!canRedo} aria-label={redoName} title={`${redoName} (Ctrl+Shift+Z)`} onPointerDown={event => event.preventDefault()} onClick={() => void enqueueHistory(true)}><Redo2 size={14} /></button>
    <span className="state" title={text}>{text}</span>
    <button className="edit-button solid" data-edit-action="export" title="Export IFC with a validation check (Ctrl/Cmd+S)" disabled={exporting} onPointerDown={event => event.preventDefault()} onClick={() => void exportIfc()}>Export IFC…</button>
  </div>
}

function focusField(key: string) {
  const focus = () => {
    const field = document.getElementById(`edit-${key}`)
    if (!(field instanceof HTMLInputElement || field instanceof HTMLSelectElement) || field.disabled) return false
    field.focus(); field.scrollIntoView({ block: 'nearest' }); return true
  }
  if (focus()) return
  const observer = new MutationObserver(() => { if (focus()) { observer.disconnect(); clearTimeout(timeout) } })
  const timeout = setTimeout(() => observer.disconnect(), 5000)
  observer.observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: ['disabled'] })
}

const fieldName = (entry: LedgerEntry) => entry.setName && entry.kind !== 'structure' && !entry.addedSet ? `${entry.setName}.${entry.field}` : entry.field

function revertLabel(entry: LedgerEntry, structure: boolean) {
  const native = entry.native!
  if (entry.addedSet) {
    const count = addedSetProperties(entry).length
    return `Revert added ${entry.setName} on ${entry.count} ${entry.count === 1 ? 'element' : 'elements'} (removes ${count} ${count === 1 ? 'property' : 'properties'})`
  }
  if (entry.members) return `Revert ${entry.field} on ${entry.count} elements · ${entry.setName || 'Element attribute'}`
  return `Revert ${entry.field} on #${entry.expressID} · ${entry.setName || (structure ? 'Record structure' : 'Element attribute')} · ${native.recordIDs.map(id => `record ${id}`).join(', ')}`
}

/** What an expanded ledger row lists: a bulk edit's source records, an added set's properties, or why its records are structural. */
function LedgerDetail({ entry, onJump }: { entry: LedgerEntry; onJump: (expressID: number) => void }) {
  const [page, setPage] = useState(0)
  if (entry.structureMembers?.length) return <div className="xtable"><p className="rr-note">{bulkStructureDescription(entry)}. These records keep the selected elements' property values and links separate. Undo / Redo restores the set structure.</p></div>
  const rows: { key: string; field: string; id?: number; before: string; after: string }[] = entry.addedSet ? addedSetProperties(entry).map(child => ({ key: child.key, field: child.field, before: '', after: ledgerValue(child.after) }))
    : (entry.members ?? []).map(member => ({ key: member.key, field: `${member.elementName} · #${member.expressID}`, id: member.expressID, before: ledgerValue(member.before), after: ledgerValue(member.after) }))
  const start = page * LEDGER_PAGE_SIZE
  return <div className="xtable">
    <table className="vtable">
      <thead><tr><th scope="col" style={{ width: '38%' }}>{entry.addedSet ? 'Property' : 'Element'}</th><th scope="col">Before</th><th scope="col">After</th></tr></thead>
      <tbody>{rows.slice(start, start + LEDGER_PAGE_SIZE).map(row => <tr key={row.key}><td>{row.id !== undefined ? <button type="button" className="cell-jump" title={`Jump to #${row.id}`} onClick={() => onJump(row.id!)}>{row.field}</button> : row.field}</td>{row.before ? <td className="bf">{row.before}</td> : <td className="abs">—</td>}<td className="af">{row.after}</td></tr>)}</tbody>
    </table>
    {entry.addedSet && <p className="rr-note">The new IFC records contain these properties, their property set and the links to the elements.</p>}
    {rows.length > LEDGER_PAGE_SIZE && <div className="rr-more"><button type="button" className="edit-button quiet" disabled={!page} onClick={() => setPage(page - 1)}>Previous records</button><span>{start + 1}–{Math.min(start + LEDGER_PAGE_SIZE, rows.length)} of {rows.length}</span><button type="button" className="edit-button quiet" disabled={start + LEDGER_PAGE_SIZE >= rows.length} onClick={() => setPage(page + 1)}>Next records</button></div>}
  </div>
}

/**
 * The change ledger (Before = Last save or As opened, After = Now): one row
 * per changed field, each with Revert while the baseline is the last save.
 */
export function LedgerRows({ modelId, baseline, empty }: { modelId: string; baseline: 'saved' | 'original'; empty: (message: string) => ReactNode }) {
  const state = useEditStore(state => state)
  const [error, setError] = useState(''), [working, setWorking] = useState(false), [filter, setFilter] = useState('')
  const [page, setPage] = useState(0), [open, setOpen] = useState<string>(), [focused, setFocused] = useState<string>()
  const doc = state.documents[modelId]
  const model = doc?.model
  const projection = baseline === 'original' ? doc?.originalLedger : doc?.ledger
  const bulkGroups = doc?.bulkGroups
  const entries = useMemo(() => groupBulkChanges(ledgerEntries(projection), bulkGroups), [projection, bulkGroups])
  const selected = useViewerStore(viewer => viewer.models.find(entry => entry.id === modelId)?.selected)
  const [matchingIDs, setMatchingIDs] = useState<Set<number>>(new Set())
  useEffect(() => {
    let current = true
    if (!filter || !model || !projection) return
    const timer = setTimeout(() => { void model.session.getLedgerElements(projection.affectedIDs, { filter, limit: 0 }).then(result => { if (current) setMatchingIDs(new Set(result.elements.map(element => element.expressID))) }, () => { if (current) setMatchingIDs(new Set()) }) }, 120)
    return () => { current = false; clearTimeout(timer) }
  }, [filter, model, projection])
  const shown = useMemo(() => filter ? entries.filter(entry => entry.productIDs?.some(id => matchingIDs.has(id)) || `${entry.field} ${entry.setName ?? ''} ${entry.elementName} ${entry.native?.element?.ifcClass ?? ''} ${entry.native?.element?.globalId ?? ''}`.toLocaleLowerCase().includes(filter.toLocaleLowerCase())) : entries, [entries, filter, matchingIDs])
  const jump = useCallback(async (id: number, entry?: LedgerEntry) => {
    if (!await flushEditDrafts()) return
    await editStore.getState().waitForIdle()
    if (editStore.getState().editingId !== modelId) return
    openInspector()
    const field = entry?.kind === 'value' ? entry.field : 'Name'
    if ((entry?.members || entry?.addedSet) && (entry.productIDs?.length ?? 0) > 1) {
      const ids = entry!.productIDs!
      requestEditFocus('field', bulkFieldKey(ids, entry?.kind === 'value' && entry.setName ? `${entry.setName}:${field}` : field))
      showProducts(modelId, ids)
      requestAnimationFrame(fulfillEditFocus)
      return
    }
    showProducts(modelId, [id])
    focusField(editFieldKey(id, entry?.kind === 'value' && entry.setName ? `${entry.setName}:${field}` : field))
  }, [modelId])
  if (!doc) return null
  const lastPage = Math.max(0, Math.ceil(shown.length / LEDGER_PAGE_SIZE) - 1)
  const pageIndex = Math.min(page, lastPage)
  const start = pageIndex * LEDGER_PAGE_SIZE
  const focusAfterRevert = (index: number, expectedFocus: Element | null) => {
    const focus = () => {
      // A later action owns focus. In particular, never blur a new draft into
      // its scope dialog while an older Revert waits for its painted row.
      if (document.querySelector('dialog[open]') || document.activeElement !== expectedFocus && document.activeElement !== document.body) return true
      const rows = document.querySelectorAll<HTMLButtonElement>('#change-ledger .rr-main'), next = rows[index]
      if (next) next.focus(); else document.querySelector<HTMLElement>('.changes-head .edit-button')?.focus()
      return true
    }
    // The store and inspector finish their busy-state render after the edit
    // promise resolves. Wait two frames for the list to repaint.
    requestAnimationFrame(() => requestAnimationFrame(() => { focus() }))
  }
  const records = !!projection?.records.length
  return <>
    {doc.diffPending && !state.busy && <div className="notice changes-notice" role="alert"><p>Record differences could not be refreshed. Keep this model open and refresh before reviewing.</p><button className="edit-button" disabled={!!state.busy} onClick={() => void state.refreshLedger(modelId)}>Refresh changes</button></div>}
    {projection?.headerChanged && !doc.diffPending && <p className="changes-note">File header (FILE_NAME) differs from {baseline === 'saved' ? 'the saved file' : 'the opened file'}. Undo or Redo the stamp to change it.</p>}
    {!records && !doc.diffPending && empty(doc.savedAt && baseline === 'saved' ? 'No changes since the last save.' : 'No changes since you opened the file.')}
    {entries.length > LEDGER_PAGE_SIZE / 2 && <div className="chips changes-find"><label className="find"><span className="sr-only">Find field, set, name, class or GlobalId</span><input placeholder="Find field, set, name, class or GlobalId" value={filter} onChange={event => { setMatchingIDs(new Set()); setFilter(event.target.value); setPage(0) }} /></label><span className="data mute">{shown.length.toLocaleString()} of {entries.length.toLocaleString()}</span></div>}
    {records && <ul id="change-ledger" className="results" aria-label="Changed fields" data-revision={doc.revision} onKeyDown={resultListKeys}>
      {shown.slice(start, start + LEDGER_PAGE_SIZE).map((entry, index) => {
        const structure = entry.kind === 'structure' && !entry.addedSet, bulk = entry.count > 1 && !!(entry.members || entry.addedSet), native = entry.native!
        const element = native.element
        const title = bulk ? `${entry.count.toLocaleString()} elements · ${entry.addedSet ? `added ${entry.setName}` : fieldName(entry)}`
          : `${entry.expressID ? `#${entry.expressID} ` : ''}${element ? ifcClassName(element.ifcClass) : 'Record'} · ${structure ? `STRUCTURE · ${entry.field}` : entry.addedSet ? `added ${entry.setName}` : fieldName(entry)}`
        const detail = structure ? structureExplanation(entry, entries) ?? 'IFC records differ even when values are equal.'
          : entry.addedSet ? entry.count === 1 ? 'Only this element' : `Only these ${entry.count} elements`
          : `${ledgerValue(entry.before)} → ${ledgerValue(entry.after)}`
        const expandable = !!(entry.members?.length || entry.addedSet || entry.structureMembers?.length)
        const revertable = native.revert !== 'none' || !!entry.addedSet
        const why = native.explanation || 'Use Undo / Redo for this structural record change.'
        const ids = bulk ? entry.productIDs ?? [] : entry.expressID ? [entry.expressID] : []
        return <ResultRow key={entry.key} status={structure ? 'structure' : 'changed'}
          marker={<span className={`sq ${structure ? 'dash' : 'ink'}`} />}
          title={title}
          figure={structure || entry.addedSet ? undefined : scopeLabel(entry)}
          detail={<span title={detail}>{detail}</span>}
          label={bulk ? `Show ${entry.count} elements` : `Jump to ${entry.field} on #${entry.expressID}`}
          selected={!bulk && !!entry.expressID && !!selected?.has(entry.expressID) && selected.size === 1}
          focused={focused === entry.key}
          expanded={expandable ? open === entry.key : undefined}
          onToggle={() => setOpen(open === entry.key ? undefined : entry.key)}
          onStep={() => { setFocused(entry.key); if (ids.length) showProducts(modelId, ids) }}
          onActivate={() => { setFocused(entry.key); if (!state.busy && !working && entry.expressID) void jump(entry.expressID, entry) }}
          note={baseline === 'saved' && !revertable ? why : undefined}
          action={baseline === 'saved' && <button type="button" className="edit-button quiet" disabled={working || !revertable} aria-label={revertLabel(entry, structure)}
            title={!revertable ? why : entry.members ? 'Revert the whole bulk edit as one undoable edit.' : 'Revert as a new undoable edit through a current target'}
            onPointerDown={event => event.preventDefault()} onClick={event => {
              const expectedFocus = document.activeElement
              setWorking(true); setError('')
              void enqueueLedgerRevert(entry, modelId, event.currentTarget).then(message => {
                setError(message); setWorking(false)
                if (!message) { announceImplicitEdit(`Reverted ${entry.addedSet ? `added ${entry.setName}` : entry.field} on ${entry.count} ${entry.count === 1 ? 'element' : 'elements'}`); focusAfterRevert(index, expectedFocus) }
              }, reason => { setError(describeEditError(reason)); setWorking(false) })
            }}>Revert</button>}>
          <LedgerDetail entry={entry} onJump={id => { if (!state.busy && !working) void jump(id, { ...entry, members: undefined, addedSet: undefined }) }} />
        </ResultRow>
      })}
    </ul>}
    {lastPage > 0 && <nav className="rr-more" aria-label="Change pages">
      <button className="edit-button quiet" aria-disabled={pageIndex === 0} onClick={() => setPage(Math.max(0, pageIndex - 1))}>Previous</button>
      <span role="status">{start + 1}–{Math.min(start + LEDGER_PAGE_SIZE, shown.length)} of {shown.length.toLocaleString()} rows</span>
      <button className="edit-button quiet" aria-disabled={pageIndex === lastPage} onClick={() => setPage(Math.min(lastPage, pageIndex + 1))}>Next</button>
    </nav>}
    {error && <div className="notice err changes-notice" role="alert"><p>{error}</p></div>}
  </>
}
