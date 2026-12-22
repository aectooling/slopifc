import { create } from 'zustand'
import { launchEdit } from '../inspector/inspector-state'
import { editStore, MAX_BULK_SELECTION, useEditStore } from '../stores/edit-store'
import { authoringStore, endChain, gesture, useAuthoring } from '../stores/authoring-store'
import { exportStore } from '../stores/export-store'
import { useImportPreview } from '../stores/import-preview-store'
import { uiStore, type BuildDialog } from '../stores/ui-store'
import { useViewerStore, viewerStore, type ViewerStore } from '../stores/viewer-store'
import { flushEditDrafts } from './edit-drafts'
import { getFieldDrafts, keepFieldDraft } from './edit-draft-state'
import { showUnappliedDrafts } from './edit-feedback'
import { editorQueue } from './edit-queue'
import { modalDialogOpen } from './modal'

// The selection epoch moves each time the selection's contents change, so an
// action can tell the same selection from one that came back (A, then B, then
// A again). A store update that leaves the contents alone (removing another,
// unselected model, say) does not move it.
type SelectionSnapshot = {
  primaryModelId: string | null
  primaryExpressID: number | null
  entries: { id: string; selected: ReadonlySet<number> }[]
}
function snapshotSelection(state: ViewerStore): SelectionSnapshot {
  const entries: { id: string; selected: ReadonlySet<number> }[] = []
  for (const entry of state.models) {
    if (entry.selected.size > 0) entries.push({ id: entry.id, selected: entry.selected })
  }
  return {
    primaryModelId: state.primarySelection?.modelId ?? null,
    primaryExpressID: state.primarySelection?.expressID ?? null,
    entries,
  }
}
function sameSelectionSnapshot(a: SelectionSnapshot, b: SelectionSnapshot): boolean {
  if (a.primaryModelId !== b.primaryModelId || a.primaryExpressID !== b.primaryExpressID) return false
  if (a.entries.length !== b.entries.length) return false
  for (let i = 0; i < a.entries.length; i++) {
    const left = a.entries[i]!, right = b.entries[i]!
    if (left.id !== right.id) return false
    if (left.selected === right.selected) continue
    if (left.selected.size !== right.selected.size) return false
    for (const id of left.selected) if (!right.selected.has(id)) return false
  }
  return true
}
const selectionRefs = (state: ViewerStore) => [state.primarySelection, ...state.models.map(entry => entry.selected)]
let selectionEpoch = 0
let lastRefs: unknown[] = selectionRefs(viewerStore.getState())
let lastSnapshot = snapshotSelection(viewerStore.getState())
viewerStore.subscribe(state => {
  const refs = selectionRefs(state)
  if (refs.length === lastRefs.length && refs.every((value, index) => value === lastRefs[index])) return
  lastRefs = refs
  const next = snapshotSelection(state)
  if (!sameSelectionSnapshot(lastSnapshot, next)) { lastSnapshot = next; selectionEpoch++ }
})

/** Wraps `then` to run only if the selection has not changed since this call. */
export function whileSelectionHolds(then: () => void) {
  const epoch = selectionEpoch
  return () => { if (epoch === selectionEpoch) then() }
}

// Pointers held down on a canvas: an orbit, pan, marquee or grip drag is in
// progress. Watched in the capture phase, so no canvas handler can hide them.
// A held pointer never outlives its drag: it ends on release, cancel or lost
// capture, and any later pointer movement with no button down ends them all,
// so a touch or pen release that never arrives cannot hold Delete off.
const heldPointers = new Set<number>()
if (typeof window !== 'undefined') {
  window.addEventListener('pointerdown', event => { if (event.target instanceof HTMLCanvasElement) heldPointers.add(event.pointerId) }, true)
  const release = (event: PointerEvent) => { heldPointers.delete(event.pointerId) }
  window.addEventListener('pointerup', release, true)
  window.addEventListener('pointercancel', release, true)
  window.addEventListener('lostpointercapture', release, true)
  window.addEventListener('pointermove', event => { if (event.buttons === 0) heldPointers.clear() }, true)
  window.addEventListener('blur', () => heldPointers.clear())
}

/** What Delete would delete: the selection, from the active model only, within the bulk limit. */
function deletion() {
  const viewer = viewerStore.getState()
  const selected = viewer.models.filter(entry => entry.selected.size > 0)
  const entry = selected.length === 1 ? selected[0] : undefined
  if (!entry || entry.model.streaming || entry.id !== viewer.activeModelId || entry.selected.size > MAX_BULK_SELECTION) return null
  if ([...entry.selected].some(id => entry.model.unavailableIDs?.has(id))) return null
  return { id: entry.id, model: entry.model, products: [...entry.selected] }
}

/**
 * Whether Delete applies now: the shell's Select tool (not Build, Measure or
 * Walk) with no Section, no import, edit, modal dialog or pointer drag (orbit,
 * pan, marquee, grip) in progress, and an editable selection in the active model. Complete on its own:
 * every caller, menu or key, goes through it.
 */
export function canDelete() {
  const viewer = viewerStore.getState(), authoring = authoringStore.getState()
  // A kept cut is a view setting: under Select it does not hold Delete off.
  if (viewer.tool !== 'select') return false
  if (authoring.tool !== 'select' || gesture.cancel || heldPointers.size > 0) return false
  if (useImportPreview.getState().request || editStore.getState().busy || modalDialogOpen()) return false
  return !!deletion()
}

/** `canDelete`, re-read as the stores it depends on change. */
export function useCanDelete() {
  useViewerStore(canDelete)
  useAuthoring(canDelete)
  useImportPreview(canDelete)
  return useEditStore(canDelete)
}

/** The delete plan dialog's request, while it is open. */
export const useDeleteRequest = create<{ request: { id: string; products: readonly number[] } | null }>(() => ({ request: null }))

/**
 * Delete: opens the selection's delete plan. The request is bound to the model
 * and the selection it started from, and checks `canDelete` again once the edit
 * document is ready: if anything changed while it opened, the request lapses.
 */
export function requestDelete(invoker: HTMLElement | null) {
  const target = canDelete() ? deletion() : null
  if (!target) return
  void launchEdit(target.id, invoker, whileSelectionHolds(() => {
    if (editStore.getState().documents[target.id]?.model !== target.model || !canDelete()) return
    useDeleteRequest.setState({ request: { id: target.id, products: target.products } })
  }))
}

/** Opens a Build dialog on the active model's edit document, once pending field edits are applied. */
export async function openBuildDialog(dialog: BuildDialog, invoker: HTMLElement | null = null) {
  const id = viewerStore.getState().activeModelId
  if (!id) return
  const flushed = flushEditDrafts()
  await editorQueue.drain(async () => {
    if (!await flushed) { if (invoker) showUnappliedDrafts(invoker); return }
    await editStore.getState().enter(id)
    if (editStore.getState().editingId === id) { editStore.getState().dismissError(); uiStore.setState({ buildDialog: dialog }) }
  })
}

/**
 * Export IFC… and Ctrl/Cmd+S. On a model with no edit document yet, this is
 * the first edit intent and opens one. Drafts are flushed first; the dialog
 * starts its validation check as it opens.
 */
export async function openExport(returnTo: HTMLElement | null = document.querySelector<HTMLElement>('[data-edit-action="export"]')) {
  const id = viewerStore.getState().activeModelId
  if (!id) return
  // Capture and submit drafts synchronously, before the action barrier.
  const flushing = flushEditDrafts()
  await editorQueue.drain(async () => {
    await flushing
    await editStore.getState().waitForIdle()
    if (viewerStore.getState().activeModelId !== id) return
    await editStore.getState().enter(id)
    // The model may have changed while its document opened: never export a
    // model other than the one in view.
    if (viewerStore.getState().activeModelId !== id) return
    const doc = editStore.getState().documents[id]
    if (!doc) return
    if (getFieldDrafts(doc.model).size) { showUnappliedDrafts(returnTo); return }
    exportStore.getState().openFor(id)
  })
}

export function enqueueHistory(redo: boolean) {
  const state = editStore.getState(), id = state.editingId
  if (!id) return Promise.resolve()
  const model = state.documents[id]?.model
  const field = document.activeElement?.getAttribute('data-edit-field-key')
  const draft = model && field ? getFieldDrafts(model).get(field) : undefined
  // Buttons preserve focus. Like native text undo, they resolve the draft
  // before model history; an already submitted field instead queues history.
  if (model && field && draft && draft.phase !== 'queued') {
    keepFieldDraft(model, field); state.dismissError()
    return Promise.resolve()
  }
  return editorQueue.enqueue(async () => {
    await editStore.getState().waitForIdle()
    const current = editStore.getState(), doc = current.documents[id]
    if (current.editingId !== id || doc?.model !== model) return
    if (!(redo ? doc.cursor < doc.history.length : doc.cursor > 0)) return
    // Toolbar and keyboard history share this path. A wall chain must not join
    // its next segment to a wall that undo or redo just changed or removed.
    endChain()
    await (redo ? current.redo() : current.undo())
  })
}
