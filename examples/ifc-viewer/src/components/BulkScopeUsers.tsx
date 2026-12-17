import { useEffect, useRef, useState } from 'react'
import type { IfcEditableProperty, IfcLedgerElements } from '@aectooling/slopifc-wasm'
import type { LoadedIfc } from '../types'
import { previewScope, scopeView } from '../lib/scope-preview'
import { viewerStore } from '../stores/viewer-store'
import { frameScope } from '../lib/scope-camera'
import { selectionBox } from '../lib/viewer-spatial'

export default function BulkScopeUsers({ model, ids, properties, onTotal, onPreview }: { model: LoadedIfc; ids: number[]; properties: IfcEditableProperty[]; onTotal: (total: number) => void; onPreview: (preview: boolean) => void }) {
  const [users, setUsers] = useState<number[]>([])
  const [result, setResult] = useState<IfcLedgerElements | null>(null)
  const [offset, setOffset] = useState(0)
  const [error, setError] = useState('')
  const [showing, setShowing] = useState(false)
  const restore = useRef<(() => void) | null>(null)
  useEffect(() => () => restore.current?.(), [])
  useEffect(() => {
    let live = true
    const definitions = [...new Map(properties.map(property => [`${property.set}:${property.property}`, property])).values()]
    void Promise.all(definitions.map(property => model.session.getPropertyScope(property.set, property.property, 0, true))).then(scopes => {
      if (!live) return
      const union = [...new Set([...ids, ...scopes.flatMap(scope => scope.ids)])].sort((a, b) => a - b)
      setUsers(union); onTotal(union.length)
    }, reason => { if (live) setError(String(reason)) })
    return () => { live = false }
  }, [model, properties, ids, onTotal])
  useEffect(() => {
    if (!users.length) return
    let live = true
    void model.session.getLedgerElements(users, { offset, limit: 20 }).then(value => { if (live) setResult(value) }, reason => { if (live) setError(String(reason)) })
    return () => { live = false }
  }, [model, users, offset])
  return <section className="scope-users bulk-scope-users" aria-label="Elements using these properties">
    <div className="edit-section-heading">1 · Review {users.length || '…'} elements</div>
    <p className="bulk-note">These elements use the value you’re changing. Each is listed once.</p>
    <div className="scope-scroll" role="region" aria-label="Bulk scope elements" tabIndex={0}>
      <ul className="scope-user-list">{result?.elements.map(user => <li key={user.expressID}><span title={user.name}>{user.name}</span><small>{user.ifcClass} · #{user.expressID}</small></li>)}</ul>
    </div>
    <p className="bulk-note">{result ? `${offset + 1}–${Math.min(offset + 20, users.length)} of ${users.length}` : 'Loading classes and names…'}</p>
    <div className="edit-actions"><button type="button" className="edit-button" disabled={!offset} onClick={() => setOffset(Math.max(0, offset - 20))}>Previous elements</button><button type="button" className="edit-button" disabled={offset + 20 >= users.length} onClick={() => setOffset(offset + 20)}>Next elements</button></div>
    <button type="button" className="edit-button" disabled={!result} aria-pressed={showing} onClick={() => {
      if (restore.current) { restore.current(); restore.current = null; setShowing(false); onPreview(false); return }
      const previous = viewerStore.getState(), target = previous.models.find(entry => entry.model === model)
      if (!target) return
      const view = scopeView(target, users)
      const undo = previewScope(target.id, view)
      const camera = frameScope(selectionBox(model, view.isolated))
      restore.current = () => { undo(); camera?.() }
      setShowing(true); onPreview(true)
    }}>{showing ? 'Undo show in model' : 'Show in model'}</button>
    {error && <p role="alert" className="bulk-note">Could not preview elements: {error}</p>}
  </section>
}
