import type { PreparedGeometryAsset } from '@aectooling/slopifc-wasm'
import type { Box3, Matrix4 } from 'three'
import { create } from 'zustand'
import { flushEditDrafts } from '../lib/edit-drafts'
import { getFieldDrafts } from '../lib/edit-draft-state'
import { canReplaceCategory, productCategory } from '../lib/byog-preview'
import { editorQueue } from '../lib/edit-queue'
import { showUnappliedDrafts } from '../lib/edit-feedback'
import { editStore } from './edit-store'
import { viewerStore } from './viewer-store'
import type { LoadedIfc } from '../types'

export type ImportRequest = {
  id: string; model: LoadedIfc; revision: number; target?: number; replace: boolean; files: readonly File[]
}
export type ImportGhost = {
  modelId: string; asset: PreparedGeometryAsset; colors?: Float64Array; matrix: Matrix4; hiddenTarget?: number
  workplane?: { matrix: Matrix4; metres: number; pick: (x: number, y: number) => void }
}
export const useImportPreview = create<{
  request: ImportRequest | null; ghost: ImportGhost | null; pending: boolean; bounds?: () => Box3
}>(() => ({ request: null, ghost: null, pending: false }))

export function closeImport() {
  useImportPreview.setState({ request: null, ghost: null, pending: false })
  editStore.getState().dismissError()
}

// A request belongs to one revision of its model's edit document: it ends as
// soon as that model stops being the active, edited one, or its revision moves
// on (an undo, another edit) other than by the import's own apply: `pending`
// is set only while that apply holds the editor queue.
function endStaleImport() {
  const { request, pending } = useImportPreview.getState()
  if (!request) return
  const edit = editStore.getState()
  const doc = edit.editingId ? edit.documents[edit.editingId] : undefined
  if (viewerStore.getState().activeModelId !== request.id || doc?.model !== request.model || (!pending && doc.revision !== request.revision)) closeImport()
}
viewerStore.subscribe(endStaleImport)
editStore.subscribe(endStaleImport)

export async function openImport(id: string, replace = false, files: readonly File[] = []) {
  const existing = useImportPreview.getState()
  if (existing.request) {
    if (!existing.pending && existing.request.id === id && files.length > 0) {
      editStore.getState().dismissError()
      useImportPreview.setState({ request: { ...existing.request, files } })
    }
    return
  }
  const workspace = viewerStore.getState(), entry = workspace.models.find(row => row.id === id)
  if (!entry || workspace.activeModelId !== id) return
  const resolveTarget = () => {
    const state = viewerStore.getState()
    const currentEntry = state.models.find(row => row.id === id)
    const selected = state.primarySelection
    if (!currentEntry || !selected || selected.modelId !== id || currentEntry.selected.size !== 1) return undefined
    if (currentEntry.model.unavailableIDs?.has(selected.expressID)) return undefined
    return canReplaceCategory(productCategory(currentEntry.model, selected.expressID)) ? selected.expressID : undefined
  }
  if (replace && resolveTarget() === undefined) return
  const flushing = flushEditDrafts()
  await editorQueue.drain(async () => {
    if (!await flushing || getFieldDrafts(entry.model).size) { showUnappliedDrafts(document.activeElement as HTMLElement); return }
    await editStore.getState().waitForIdle()
    const current = () => viewerStore.getState().activeModelId === id && viewerStore.getState().models.some(e => e.model === entry.model && e.id === id)
    if (!current()) return
    await editStore.getState().enter(id)
    const target = resolveTarget()
    if (replace && target === undefined) return
    const { editingId, documents } = editStore.getState()
    if (current() && editingId === id && documents[id] && !useImportPreview.getState().request)
      useImportPreview.setState({ request: { id, model: entry.model, revision: documents[id].revision, target, replace, files } })
  })
}
