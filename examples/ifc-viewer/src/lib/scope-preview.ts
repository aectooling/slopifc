import { viewerStore } from '../stores/viewer-store'
import type { ViewerModel } from '../types'

type ScopeView = { isolated: Set<number>; hidden: Set<number>; selectedLevels: Set<number> }

/**
 * A scope's view of its model: isolated to the scope, its hidden members
 * shown, no level filter. Hides outside the scope stay (the isolation hides
 * those anyway), so a reveal during the preview unhides from the user's own
 * set, which the undo then keeps.
 */
export function scopeView(entry: ViewerModel, ids: Iterable<number>): ScopeView {
  const isolated = new Set(ids)
  const hidden = [...entry.hidden].some(id => isolated.has(id)) ? new Set([...entry.hidden].filter(id => !isolated.has(id))) : entry.hidden
  return { isolated, hidden, selectedLevels: entry.selectedLevels.size ? new Set<number>() : entry.selectedLevels }
}

/**
 * Shows only a scope of one model: its entry isolated to the scope, every
 * other model hidden, no Ghost, and the cut it starts over not drawn
 * (`scopePreview`; the cut itself is not written, and a cut made since
 * draws). Returns the undo. It puts back each override only while it is
 * still what the preview set: one changed since (a reveal, the user) stays.
 */
export function previewScope(targetId: string, view: ScopeView) {
  const previous = viewerStore.getState()
  const shown = previous.models.map(entry => entry.id === targetId ? { ...entry, ...view, visible: true } : entry.visible ? { ...entry, visible: false } : entry)
  viewerStore.setState({
    models: shown, ...(previous.activeModelId === targetId ? view : {}), ghost: false, scopePreview: previous.clipVersion,
  })
  return () => {
    const current = viewerStore.getState()
    const models = current.models.map(entry => {
      const saved = previous.models.find(item => item.id === entry.id), set = shown.find(item => item.id === entry.id)
      if (!saved || !set) return entry
      const back = <K extends 'visible' | 'isolated' | 'hidden' | 'selectedLevels'>(key: K) => entry[key] === set[key] ? saved[key] : entry[key]
      return { ...entry, visible: back('visible'), isolated: back('isolated'), hidden: back('hidden'), selectedLevels: back('selectedLevels') }
    })
    const active = models.find(entry => entry.id === current.activeModelId)
    viewerStore.setState({
      models, ...(active ? { isolated: active.isolated, hidden: active.hidden, selectedLevels: active.selectedLevels } : {}),
      ghost: current.ghost || previous.ghost, scopePreview: null,
    })
  }
}
