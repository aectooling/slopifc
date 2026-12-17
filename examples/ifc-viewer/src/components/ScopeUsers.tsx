import { useEffect, useRef, useState } from 'react'
import type { IfcEditableProperty, IfcPropertyScopePreview } from '@aectooling/slopifc-wasm'
import type { LoadedIfc } from '../types'
import { previewScope, scopeView } from '../lib/scope-preview'
import { viewerStore } from '../stores/viewer-store'
import { instanceIsVisible } from '../lib/instance-visibility'
import { frameScope } from '../lib/scope-camera'
import { levelVerticalOffsets, productVerticalOffsets, selectionBox } from '../lib/viewer-spatial'

export default function ScopeUsers({ model, property, onTotal, onPreview, previewing }: { model: LoadedIfc; property: IfcEditableProperty; onTotal: (total: number) => void; onPreview: (showing: boolean) => void; previewing: boolean }) {
  const [result, setResult] = useState<IfcPropertyScopePreview | null>(null)
  const [offset, setOffset] = useState(0)
  const [loadedOffset, setLoadedOffset] = useState(0)
  const [error, setError] = useState('')
  const [showing, setShowing] = useState(false)
  const [working, setWorking] = useState(false)
  const restore = useRef<(() => void) | null>(null)
  const restoreCamera = useRef<(() => void) | undefined>(undefined)
  const alive = useRef(true)
  useEffect(() => { alive.current = true; return () => { alive.current = false; restore.current?.(); restoreCamera.current?.() } }, [])
  useEffect(() => { if (!previewing) { restoreCamera.current?.(); restoreCamera.current = undefined } }, [previewing])
  useEffect(() => {
    let live = true
    void model.session.getPropertyScope(property.set, property.property, offset).then(value => {
      if (live) { setResult(value); setLoadedOffset(offset); onTotal(value.total); setError('') }
    }, reason => { if (live) setError(String(reason)) })
    return () => { live = false }
  }, [model, property.set, property.property, offset, onTotal])
  const isolate = async () => {
    if (restore.current) { restore.current(); restore.current = null; setShowing(false); onPreview(false); return }
    setWorking(true)
    try {
      const scope = await model.session.getPropertyScope(property.set, property.property, offset, true)
      if (!alive.current) return
      const state = viewerStore.getState(), target = state.models.find(entry => entry.model === model)
      if (!target || scope.revision !== (model.revision ?? 0)) return
      const { isolated, hidden, selectedLevels } = scopeView(target, scope.ids)
      const frame = () => {
        const offsets = state.explodeGap > 0 ? productVerticalOffsets(model, levelVerticalOffsets(model.levels, state.explodeGap)) : undefined
        restoreCamera.current = frameScope(selectionBox(model, isolated, offsets))
      }
      const nextView = { ...target, isolated, hidden, selectedLevels, geometryMode: state.geometryMode, showOpenings: state.showOpenings }
      const currentView = { ...target, geometryMode: state.geometryMode, showOpenings: state.showOpenings }
      // A cohort can already cover the entire visible model. Do not invalidate
      // the WebGL tree (and its expensive shadow pass) for an identical view.
      // The modal owns this preview until undo/close, so a no-op is reversible.
      // Raw `clipping`: a cut that is on, drawn or not, is one the preview has to hide.
      if (target.visible && !state.models.some(entry => entry.id !== target.id && entry.visible) && !state.clipping && !state.ghost
        && !model.instances.some(item => instanceIsVisible(item, currentView) !== instanceIsVisible(item, nextView))) {
        restore.current = () => {}; frame(); setShowing(true); onPreview(true); return
      }
      // View state only. The immutable model, instances and render resources keep
      // their identities, including for the 17,747-product scope.
      restore.current = previewScope(target.id, { isolated, hidden, selectedLevels })
      frame(); setShowing(true); onPreview(true)
    } catch (reason) { setError(String(reason)) }
    finally { setWorking(false) }
  }
  const total = result?.total ?? property.visibleCount ?? property.sharedCount
  return <section className="scope-users" aria-label="Elements using this property">
    <div className="edit-section-heading">1 · Review {total.toLocaleString('en-US')} elements</div>
    <p className="scope-breakdown">{result ? result.groups.map(group => `${group.label} × ${group.count.toLocaleString('en-US')}`).join(' · ') : 'Loading classes and names…'}</p>
    <p className="scope-range">{result ? `Elements ${(offset + 1).toLocaleString('en-US')}–${Math.min(offset + 20, total).toLocaleString('en-US')} of ${total.toLocaleString('en-US')} · scroll for more` : 'Reading current scope…'}</p>
    <div className="scope-scroll" tabIndex={0} role="region" aria-label="Scope elements, scroll to browse" onScroll={event => {
      const start = Math.min(Math.max(0, total - 20), Math.floor(event.currentTarget.scrollTop / 32))
      if (start !== offset) setOffset(start)
    }}>
      <div style={{ height: total * 32, position: 'relative' }}>
        <ul className="scope-user-list" style={{ transform: `translateY(${loadedOffset * 32}px)` }} aria-label="Current elements">
          {result?.elements.map((user, index) => <li key={user.expressID} aria-posinset={loadedOffset + index + 1} aria-setsize={total}><span title={user.name}>{user.name}</span><small>{user.ifcClass} · #{user.expressID}</small></li>)}
        </ul>
      </div>
    </div>
    <button type="button" className="edit-button" disabled={!result} aria-disabled={working || undefined} aria-busy={working} aria-pressed={showing} onClick={() => { if (!working) void isolate() }}>{working ? 'Isolating…' : showing ? 'Undo show in model' : 'Show in model'}</button>
    <p className="scope-range" role="status">{showing ? 'Elements isolated. Undo or close this dialog to restore the previous view. No edits applied.' : 'Preview only. Choose scope below, then Apply to confirm.'}</p>
    {error && <p className="edit-note" role="alert">Could not preview elements: {error}<button type="button" className="edit-button" onClick={() => setOffset(value => value === 0 ? 1 : 0)}>Retry</button></p>}
  </section>
}
