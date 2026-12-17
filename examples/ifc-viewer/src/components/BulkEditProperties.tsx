import { useEffect, useMemo, useRef, useState } from 'react'
import { ifcClassName, type EditValue, type IfcEditInspection, type IfcEditContext } from '@aectooling/slopifc-wasm'
import { useShallow } from 'zustand/react/shallow'
import { bulkFieldKey, bulkFields, commonFields } from '../lib/bulk-edit'
import { fulfillEditFocus } from '../lib/edit-focus'
import { displayEditValue } from '../lib/edit-values'
import { unitFor } from '../lib/bim-context'
import { describeEditError } from '../lib/edit-errors'
import { MAX_BULK_SELECTION, editStore, useEditStore, type EditOperation } from '../stores/edit-store'
import type { LoadedIfc } from '../types'
import BulkField from './BulkField'
import BulkScopeUsers from './BulkScopeUsers'
import AddPropertySet from './AddPropertySet'
import EditDialog from './EditDialog'
import Section, { Badge } from '../inspector/Section'
import { useFind } from '../inspector/inspector-state'

type CommonProperty = ReturnType<typeof commonFields>['properties'][number]
/** Several elements of one model: the common fields, one edit and one undo step for all. */
export default function BulkEditProperties({ model, ids, adding, onAdded }: { model: LoadedIfc; ids: number[]; adding: boolean; onAdded: () => void }) {
  const state = useEditStore(useShallow(state => ({ id: state.editingId, revision: state.editingId ? state.documents[state.editingId]?.revision ?? 0 : 0, ledger: state.editingId ? state.documents[state.editingId]?.ledger : undefined, busy: state.busy, error: state.error })))
  const [context, setContext] = useState<IfcEditContext | null>(null)
  const [inspections, setInspections] = useState<IfcEditInspection[]>([])
  const [error, setError] = useState('')
  const [retry, setRetry] = useState(0)
  const [scope, setScope] = useState('only')
  const [scopeCount, setScopeCount] = useState(0)
  const [previewing, setPreviewing] = useState(false)
  const [pending, setPending] = useState<{ property: CommonProperty; value: EditValue; operation: EditOperation; resolve: (result: boolean | null) => void } | null>(null)
  const pendingRef = useRef(pending); pendingRef.current = pending
  const matches = useFind()
  const signature = ids.join(',')
  useEffect(() => { if (inspections[0]?.revision === state.revision) fulfillEditFocus() }, [inspections, state.revision, ids])
  useEffect(() => {
    if (!state.id || ids.length > MAX_BULK_SELECTION) return
    let live = true
    const controller = new AbortController()
    void editStore.getState().inspectSelection(state.id, ids, controller.signal).then(values => {
      if (!live || values.some(value => value.revision !== state.revision)) return
      setInspections(values); setError('')
    }, reason => { if (live) setError(describeEditError(reason)) })
    return () => { live = false; controller.abort() }
  // IDs are immutable for this mounted selection.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [model, state.id, state.revision, signature, retry])
  useEffect(() => () => { const item = pendingRef.current; if (item) { editStore.getState().cancelOperation(item.operation); item.resolve(false) } }, [])
  useEffect(() => { let live = true; void model.session.getEditContext(ids[0]).then(value => { if (live) setContext(value) }, () => {}); return () => { live = false } }, [model, ids])
  const dirtyFields = useMemo(() => {
    const selected = new Set(ids)
    return new Set((state.ledger?.rows ?? []).filter(row => row.productIDs.some(id => selected.has(id))).map(row => `${row.setName ?? ''}:${row.field}`))
  }, [state.ledger, ids])
  const common = useMemo(() => commonFields(inspections), [inspections])
  const classes = useMemo(() => { const selected = new Set(ids); return [...new Set(model.instances.filter(item => selected.has(item.expressID)).map(item => ifcClassName(item.category)))] }, [model, ids])
  const fresh = inspections.length === ids.length && inspections[0]?.revision === state.revision
  const groups = new Map<string, CommonProperty[]>()
  for (const property of common.properties) groups.set(property.setName, [...groups.get(property.setName) ?? [], property])
  const applyProperty = async (property: CommonProperty, value: EditValue, all: boolean, operation: EditOperation) => {
    const success = await editStore.getState().bulkProperty(ids, property.setName, property.name, value, all, bulkFields(ids, `${property.setName}:${property.name}`, value), operation)
    if (!success) editStore.getState().cancelOperation(operation)
    const item = pendingRef.current
    if (item?.operation === operation) { setPending(null); item.resolve(success) }
    return success
  }
  const key = (field: string) => bulkFieldKey(ids, field)
  return <>
    {ids.length > MAX_BULK_SELECTION ? <p className="notice" role="status">Select up to {MAX_BULK_SELECTION} elements to edit them together. No subset is edited for you.</p> : <>
      {error && <div className="notice" role="alert"><span>{error}</span><button type="button" className="btn-q" onClick={() => setRetry(value => value + 1)}>Try again</button></div>}
      {!inspections.length ? <p role="status" className="istatus">Reading {ids.length} elements…</p> : <>
        <p className="sr-only" role="status">{fresh ? '' : 'Refreshing selected values…'}</p>
        <Section title="Identity" hidden={!common.identity.some(field => matches(field.name))}>
          {common.identity.filter(field => matches(field.name)).map(field => <BulkField key={field.name} model={model} products={ids} label={field.name} fieldKey={key(field.name)} value={field.value} mixed={field.mixed} dirty={dirtyFields.has(`:${field.name}`)} template={{ kind: 'string', value: '' }} valueType={field.name === 'Description' ? 'TEXT' : field.name === 'Tag' ? 'IDENT' : 'LABEL'} onApply={async value => {
            const operation = editStore.getState().captureOperation(); if (!operation) return false
            return editStore.getState().bulkAttribute(ids, field.name.replace('Object type', 'ObjectType') as 'Name' | 'Description' | 'ObjectType' | 'Tag', value, bulkFields(ids, field.name, value), operation)
          }} />)}
        </Section>
        {[...groups].map(([name, properties]) => <Section key={name} title={name} hidden={!properties.some(property => matches(`${name} ${property.name}`))}
          badges={properties.some(property => property.members.some(member => member.source === 'type')) && <Badge>Type</Badge>}>
          {properties.filter(property => matches(`${name} ${property.name}`)).map(property => <BulkField key={property.name} model={model} products={ids} label={property.name} fieldKey={key(`${name}:${property.name}`)} value={property.value} mixed={property.mixed} dirty={dirtyFields.has(`${name}:${property.name}`)} precision={context?.precision} unit={context?.propertyUnits[`${property.set}:${property.property}`] ?? unitFor(property.template ?? property.value, context)} projectLengthUnit={context?.units.LENGTHUNIT} template={property.template} onApply={async value => {
            const operation = editStore.getState().captureOperation(true); if (!operation) return false
            if (property.members.some(member => member.source === 'type' || member.sharedCount > 1)) {
              setScope('only'); setScopeCount(0); setPreviewing(false)
              return new Promise<boolean | null>(resolve => setPending({ property, value, operation, resolve }))
            }
            return applyProperty(property, value, false, operation)
          }} />)}
        </Section>)}
        {!common.properties.length && <p className="istatus">No property with one IFC type is on every selected element. Add a property set to give them common fields.</p>}
      </>}
    </>}
    {pending && <EditDialog title={`Change ${pending.property.name}`} initialFocus="input[name=scope]:checked" previewing={previewing} onBackToScope={() => setPreviewing(false)} previewSummary={`${scopeCount} elements`} onClose={() => { if (editStore.getState().committing) return; editStore.getState().cancelOperation(pending.operation); pending.resolve(null); setPending(null) }}>
      <form onSubmit={event => { event.preventDefault(); void applyProperty(pending.property, pending.value, scope === 'all', pending.operation) }}>
        <p className="scope-change"><span className="was">{pending.property.mixed > 1 ? 'mixed' : displayEditValue(pending.property.value) || 'Not set'}</span> → <span>{displayEditValue(pending.value) || 'Not set'}</span></p>
        <p className="edit-question">{pending.property.setName} · {pending.property.name} is shared beyond the selection.</p>
        <BulkScopeUsers model={model} ids={ids} properties={pending.property.members} onTotal={setScopeCount} onPreview={setPreviewing} />
        {scopeCount === ids.length && <p className="bulk-note">All users are selected. Both choices change the same {ids.length} elements.</p>}
        <div className="scope-cards" role="radiogroup" aria-label="Scope">
          <label className={`edit-option ${scope === 'only' ? 'selected' : ''}`}><input type="radio" name="scope" checked={scope === 'only'} onChange={() => setScope('only')} /><span><b>Only these {ids.length} elements</b><small>Only the selected elements change. Other elements keep their current value.</small></span></label>
          <label className={`edit-option ${scope === 'all' ? 'selected' : ''}`}><input type="radio" name="scope" checked={scope === 'all'} onChange={() => setScope('all')} /><span><b>All {scopeCount} elements</b><small>Every element that shares this value changes too.</small></span></label>
        </div>
        <div className="edit-actions"><button type="button" className="edit-button" disabled={!!state.busy} onClick={() => { editStore.getState().cancelOperation(pending.operation); pending.resolve(null); setPending(null) }}>Cancel</button><button type="submit" className="edit-button solid" disabled={!!state.busy || !scopeCount}>Apply to {scope === 'only' ? ids.length : scopeCount}</button></div>
      </form>
    </EditDialog>}
    {adding && fresh && <AddPropertySet model={model} products={ids} classes={classes} name={`${ids.length} elements`} ownerHistory={inspections[0]?.ownerHistory} existingNames={[...new Set(inspections.flatMap(value => value.occurrenceSetNames))]} onClose={onAdded} />}
  </>
}
