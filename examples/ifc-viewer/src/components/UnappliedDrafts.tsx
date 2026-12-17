import { useEffect, useSyncExternalStore } from 'react'
import { getFieldDrafts, keepFieldDraft, subscribeDrafts } from '../lib/edit-draft-state'
import { requestEditFocus } from '../lib/edit-focus'
import { viewerStore, useViewerStore } from '../stores/viewer-store'
import { editStore } from '../stores/edit-store'
import { focusAfterDiscard, useEditFeedback } from '../lib/edit-feedback'
import type { LoadedIfc } from '../types'
import { openInspector } from '../stores/ui-store'

/** Failed drafts remain reachable when their element is no longer selected. */
export default function UnappliedDrafts({ model, modelId, selected }: { model: LoadedIfc; modelId: string; selected: number | null }) {
  const drafts = useSyncExternalStore(subscribeDrafts, () => getFieldDrafts(model))
  const blocked = useEditFeedback(state => state.blocked)
  const blockedRequest = useEditFeedback(state => state.blockedRequest)
  const selectedIDs = useViewerStore(state => state.models.find(entry => entry.id === modelId)?.selected)
  const failed = [...drafts].filter(([key, draft]) => {
    if (draft.phase === 'queued') return false
    const visibleHere = draft.products ? draft.products.length === selectedIDs?.size && draft.products.every(id => selectedIDs.has(id)) : selectedIDs?.size === 1 && Number(key.split(':')[0]) === selected
    return blocked || !visibleHere || !!draft.products && draft.paused
  })
  useEffect(() => {
    if (!blocked || !failed.length) return
    openInspector()
    requestAnimationFrame(() => document.querySelector<HTMLElement>('[aria-label="Unapplied drafts"]')?.focus())
  }, [blocked, blockedRequest, failed.length])
  if (!failed.length) return null
  return <section className="edit-note unapplied-drafts" aria-label="Unapplied drafts" tabIndex={-1}>
    <strong role={blocked ? 'alert' : undefined}>{blocked ? `Resolve or discard ${failed.length} unapplied draft${failed.length === 1 ? '' : 's'}` : 'Not applied · drafts kept'}</strong>
    {failed.map(([key, draft]) => <div key={key}>
      <p>{draft.products ? `${draft.label} on ${draft.products.length} elements` : `#${key.split(':')[0]} · ${key.slice(key.indexOf(':') + 1)}`} → {draft.text || 'Not set'}</p>
      <div className="edit-field-actions"><button className="edit-button" onClick={() => {
        openInspector()
        requestEditFocus('field', key)
        if (draft.products) {
          viewerStore.getState().selectMany(draft.products.map(expressID => ({ modelId, expressID })))
          keepFieldDraft(model, key, { ...draft, reviewRequested: true })
        } else viewerStore.getState().select({ modelId, expressID: Number(key.split(':')[0]) })
      }}>Review and retry</button><button className="edit-button" onClick={() => {
        if (failed.length === 1) focusAfterDiscard(blocked)
        keepFieldDraft(model, key); editStore.getState().dismissError()
      }}>Discard draft</button></div>
    </div>)}
  </section>
}
