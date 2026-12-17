import { useSyncExternalStore } from 'react'
import { useEditStore } from '../stores/edit-store'
import EditDialog from './EditDialog'
import { getFieldDrafts, subscribeDrafts } from '../lib/edit-draft-state'
import { editorQueue } from '../lib/edit-queue'
import { useEditFeedback } from '../lib/edit-feedback'

export function DiscardEditsDialog() {
  const request = useEditStore(state => state.discard)
  const resolve = useEditStore(state => state.resolveDiscard)
  return request && <EditDialog title="Discard edits?" onClose={() => resolve(false)}>
    <p className="edit-question">Leave {request.names} and discard its in-memory edits?</p>
    <p className="edit-note">Export IFC to keep a copy before removing or replacing the model.</p>
    <div className="edit-actions"><button className="edit-button" onClick={() => resolve(false)}>Keep model</button><button className="edit-button solid" onClick={() => resolve(true)}>Discard and continue</button></div>
  </EditDialog>
}

export function EditNotice() {
  const state = useEditStore(state => state)
  const model = state.editingId ? state.documents[state.editingId]?.model : undefined
  const drafts = useSyncExternalStore(subscribeDrafts, () => getFieldDrafts(model))
  const covered = drafts.size > 0
  return <>
    {state.displayError && <div className="edit-error" role="alert">
      <strong>Some values could not be refreshed</strong><p>{state.displayError}</p>
      <div className="edit-actions"><button className="edit-button" onClick={state.dismissDisplayError}>Dismiss</button></div>
    </div>}
    {state.error && !covered && <div className="edit-error" role="alert">
      <strong>{state.oom ? 'Out of memory' : 'Could not complete edit'}</strong><p>{state.error}</p>
      <div className="edit-actions">{state.canClear && <button className="edit-button solid" disabled={!!state.busy} onClick={() => void editorQueue.enqueue(state.clearHistory)}>Clear undo history</button>}<button className="edit-button" onClick={state.dismissError}>Dismiss</button></div>
    </div>}
  </>
}

/** A polite live region that stays mounted; empty, it takes no space. */
export function EditFeedbackStatus() {
  // The live value on both snapshots: a server render (the test) shows what is announced now.
  const read = () => useEditFeedback.getState().applied
  const applied = useSyncExternalStore(useEditFeedback.subscribe, read, read)
  return <span className="edit-feedback" data-edit-feedback role="status" aria-live="polite" aria-atomic="true">{applied}</span>
}
