import ShellInspector from './ShellInspector'
import ParametricAuthoringSection from './ParametricAuthoringSection'
import AddPropertySet from './AddPropertySet'
import ScopeUsers from './ScopeUsers'
import { compactType, formatBimNumber, unitFor } from '../lib/bim-context'
import type { IfcEditContext } from '@aectooling/slopifc-wasm'
import { useShallow } from 'zustand/react/shallow'
import Field from './EditField'
import { clearDraftScopes } from '../lib/edit-draft-state'
import { focusEditField, restoreEditField, takeEditFocus } from '../lib/edit-focus'
import { describeEditError } from '../lib/edit-errors'
import { displayEditValue, parseEditValue, editValueKey } from '../lib/edit-values'
import { memo, useEffect, useMemo, useRef, useState } from 'react'
import type { EditValue, IfcEditableProperty, IfcEditInspection, IfcPropertyEdit } from '@aectooling/slopifc-wasm'
import { editFieldKey, editStore, inspectionFields, useEditStore, type EditOperation } from '../stores/edit-store'
import type { LoadedIfc } from '../types'
import EditDialog from './EditDialog'
import Section, { Badge } from '../inspector/Section'
import { IDENTITY, READ_ONLY, useFind } from '../inspector/inspector-state'
import { ReadOnlyRow } from '../inspector/PropertyRow'

// An occurrence override can clone a cleared property to a new express ID.
// Retain its scalar control type by logical field for this loaded model, while
// the actual value remains omitted and is saved as `$`.
const fieldTemplates = new WeakMap<LoadedIfc, Map<string, EditValue>>()

/** Quantities, materials and classification: read here, edited elsewhere. */
const ReadOnlySections = memo(function ReadOnlySections({ context }: { context: IfcEditContext }) {
  const matches = useFind()
  const groups = useMemo(() => [
    { name: 'Quantities', reason: READ_ONLY.quantity, rows: context.data?.propertySets.filter(set => set.kind === 'quantity-set').flatMap(set => set.values.map(value => ({ ...value, set: set.name }))) ?? [] },
    { name: 'Materials', reason: READ_ONLY.material, rows: context.data?.materials.flatMap((material, index, materials) => [{ name: materials.length === 1 ? 'Material' : `Material ${index + 1}`, value: material.name, valueType: 'IFCLABEL', unit: null, fullValue: undefined, set: '' }, ...material.details.map(detail => ({ ...detail, set: material.name }))]) ?? [] },
    { name: 'Classification', reason: READ_ONLY.classification, rows: context.classifications.map(row => ({ ...row, valueType: 'IFCIDENTIFIER', unit: null, fullValue: undefined, set: '' })) },
  ], [context])
  return <>{groups.map(group => {
    const rows = group.rows.filter(row => matches(`${group.name} ${row.set} ${row.name} ${row.value}`))
    if (!rows.length) return null
    return <Section key={group.name} title={group.name}>
      {rows.map((row, index) => {
        const kind = compactType(row.valueType ?? undefined, context.schema), numeric = kind === 'REAL' || kind === 'INT'
        const value = row.fullValue ?? row.value
        return <ReadOnlyRow key={`${row.set}:${row.name}:${index}`} label={row.name} detail={[row.set, row.valueType].filter(Boolean).join(' · ')} reason={group.reason} numeric={numeric} unit={row.unit}
          value={numeric ? formatBimNumber(value, context.precision, row.valueType ?? '', row.unit ?? '', context.units.LENGTHUNIT) : value} />
      })}
    </Section>
  })}</>
}, (before, after) => before.context.readOnlyVersion === after.context.readOnlyVersion)

/** One element of a model with an edit document: every value edits in place. */
export default function EditProperties({ model, expressID, adding, onAdded }: { model: LoadedIfc; expressID: number; adding: boolean; onAdded: () => void }) {
  const state = useEditStore(useShallow(state => ({
    editingId: state.editingId,
    revision: state.editingId ? state.documents[state.editingId]?.revision ?? 0 : 0,
    busy: state.busy, committing: state.committing, error: state.error,
    commit: state.commit, property: state.property,
  })))
  const revision = state.revision
  const [inspection, setInspection] = useState<IfcEditInspection | null>(null)
  const inspectionRef = useRef(inspection); inspectionRef.current = inspection
  const [error, setError] = useState('')
  const [retry, setRetry] = useState(0)
  const [pending, setPending] = useState<{ property: IfcEditableProperty; text: string; origin: EditOperation; resolve: (success: boolean | null) => void; reject: (reason: unknown) => void } | null>(null)
  const mounted = useRef(true)
  useEffect(() => { mounted.current = true; return () => { mounted.current = false; clearDraftScopes(model) } }, [model])
  const pendingRef = useRef(pending); pendingRef.current = pending
  const cancelPending = () => { if (editStore.getState().committing) return; const item = pendingRef.current; if (item) { editStore.getState().cancelOperation(item.origin); item.resolve(null) }; setPending(null) }
  useEffect(() => () => { const item = pendingRef.current; if (item) { editStore.getState().cancelOperation(item.origin); item.resolve(false) } }, [])
  const [context, setContext] = useState<IfcEditContext | null>(null)
  const [contextError, setContextError] = useState('')
  const matches = useFind()
  const hasInspection = inspection !== null && inspection.revision === revision
  const propertyUnits = useMemo(() => {
    const result = new Map<string, string>()
    for (const property of inspection?.properties ?? []) {
      const key = `${property.set}:${property.property}`
      // Never substitute project units while cloned-property metadata is pending.
      result.set(key, context?.propertyUnits[key] ?? (context && inspection && context.revision === inspection.revision ? unitFor(property.template ?? property.value, context) : ''))
    }
    return result
  }, [context, inspection])
  useEffect(() => {
    if (!hasInspection) return
    let live = true
    void model.session.getEditContext(expressID).then(value => { if (live && value.revision === revision) {
      // The SDK validates every revision; retain unchanged presentation objects
      // so an identity rename does not trigger a second panel render.
      setContext(previous => previous?.readOnlyVersion === value.readOnlyVersion && previous.ifcClass === value.ifcClass && previous.predefinedType === value.predefinedType && previous.typeName === value.typeName ? previous : value)
      setContextError('')
    } }, reason => { if (live) setContextError(String(reason)) })
    return () => { live = false }
  }, [model, expressID, revision, hasInspection])
  const matchesProperty = (property: IfcEditableProperty) => matches(`${property.setName} ${property.name} ${displayEditValue(property.value)}`)
  const [previewing, setPreviewing] = useState(false)
  const [scope, setScope] = useState('only')
  const [scopeCount, setScopeCount] = useState(0)
  const restoreField = useRef<string | null>(null)
  useEffect(() => {
    let current = true
    const id = state.editingId ?? ''
    const request = editStore.getState().inspect(id, expressID)
    void request.then(data => {
      if (current && data.revision === revision && (model.revision ?? 0) === revision) {
        const { fields, scopes, descriptors } = inspectionFields(expressID, data)
        for (const property of data.properties) {
          const field = editFieldKey(expressID, `${property.setName}:${property.name}`)
          const templates = fieldTemplates.get(model) ?? new Map<string, EditValue>()
          fieldTemplates.set(model, templates)
          if (property.template) templates.set(field, property.template)
          else property.template = templates.get(field)
        }
        editStore.getState().remember(id, fields, scopes, descriptors)
        setError('')
        setInspection(data)
      }
    }, reason => { if (current) setError(describeEditError(reason)) })
    return () => { current = false }
  }, [model, expressID, revision, retry, state.editingId])
  const data = inspection
  useEffect(() => { if (data && takeEditFocus('field')) focusEditField() }, [data])
  useEffect(() => {
    if (!restoreField.current || pending || data?.revision !== revision) return
    const key = restoreField.current
    restoreField.current = null
    // Run after the modal cleanup, once the new occurrence section exists.
    const frame = requestAnimationFrame(() => restoreEditField(key))
    return () => cancelAnimationFrame(frame)
  }, [data, pending, revision])
  if (error && !data) return <div className="notice" role="alert"><span>Could not load editable values: {error}</span><button type="button" className="btn-q" onClick={() => { setError(''); setRetry(value => value + 1) }}>Try again</button></div>
  if (!data) return <p className="istatus" role="status">Loading editable values…</p>
  const apply = async (job: () => Promise<boolean | null>) => {
    const result = await job()
    if (result === false) {
      const state = editStore.getState()
      throw Object.assign(new Error(state.error || 'The edit was not applied. Press Enter to retry.'), { canClear: state.canClear })
    }
    return result
  }
  const origin = (retryableDraft = false) => {
    const current = editStore.getState(), id = current.editingId
    if (!id || current.documents[id]?.model !== model) return null
    return current.captureOperation(retryableDraft)
  }
  const applyProperty = async (property: IfcEditableProperty, text: string, all = false, bound = origin()) => {
    if (!bound) return false
    const value = parseEditValue(property.value, text, property.template)
    // Shared-definition is one edit on this set, with one named occurrence for
    // validation. Cross-set property reuse is isolated by the core helper.
    const edits: IfcPropertyEdit[] = [{ products: [BigInt(expressID)], propertySet: BigInt(property.set), property: BigInt(property.property), value, scope: all ? 'shared-definition' : 'products', ...(data.ownerHistory ? { ownerHistory: data.ownerHistory } : {}) }]
    const fields = { [editFieldKey(expressID, `${property.setName}:${property.name}`)]: editValueKey(value), ...(all ? { [`set:${property.set}:${property.name}`]: editValueKey(value) } : {}) }
    const dialogDraft = pendingRef.current
    const success = await state.property(edits, fields, bound, property.source)
    if (dialogDraft?.origin === bound && pendingRef.current !== dialogDraft) return success
    if (!success) editStore.getState().cancelOperation(bound)
    if (dialogDraft?.origin === bound && pendingRef.current === dialogDraft) {
      if (success) restoreField.current = editFieldKey(expressID, `${property.setName}:${property.name}`)
      setPending(null)
      if (success) dialogDraft.resolve(true)
      else {
        const state = editStore.getState()
        dialogDraft.reject(Object.assign(new Error(state.error), { canClear: state.canClear, scope: state.oom && mounted.current ? { all } : undefined }))
      }
    }
    return success
  }
  const sets = new Map<string, IfcEditableProperty[]>()
  for (const property of data.properties) {
    const key = `${property.source}:${property.set}`
    sets.set(key, [...sets.get(key) ?? [], property])
  }
  // One row per IDENTITY entry, as before the document opened; edit fields are named by label.
  const identity = IDENTITY.map(row => {
    const field = row.editable ? data.identity.find(candidate => candidate.name === row.label) : undefined
    const value = row.attribute === 'GlobalId' ? data.globalId : row.attribute === 'PredefinedType' ? context?.predefinedType ?? '' : field?.value ?? ''
    return { ...row, field, value, shown: matches(`${row.label} ${value}`) }
  })
  const refreshing = state.busy || (data.revision !== revision ? 'Refreshing values…' : '')
  return <>
    <p className="sr-only" role="status">{refreshing}</p>
    {error && <div className="notice" role="alert"><span>Could not refresh values: {error}</span><button type="button" className="btn-q" onClick={() => setRetry(value => value + 1)}>Try again</button></div>}
    <Section title="Identity" hidden={!identity.some(row => row.shown)}>
      {identity.map(({ attribute, label, field, value, shown }) => field ? <Field key={label} model={model} hidden={!shown} mono={attribute === 'Tag'} valueType={attribute === 'Tag' ? 'IDENT' : attribute === 'Description' ? 'TEXT' : 'LABEL'} label={label} template={{ kind: 'string', value: '' }} fieldKey={editFieldKey(expressID, label)} value={field.omitted ? { kind: 'omitted' } : { kind: 'string', value }} onApply={text => apply(async () => {
        const bound = origin(); if (!bound) return false
        // Identity text remains unwrapped when restoring an omitted attribute.
        const identityValue: EditValue = text === '' ? { kind: 'omitted' } : { kind: 'string', value: text }
        return state.commit([{ expressID, attribute: field.attribute, value: identityValue }], { [editFieldKey(expressID, label)]: editValueKey(identityValue) }, bound)
      })} />
        : <ReadOnlyRow key={label} label={label} value={value} mono={attribute === 'GlobalId'} hidden={!shown}
          reason={attribute === 'GlobalId' ? READ_ONLY.globalId : attribute === 'PredefinedType' ? READ_ONLY.other : READ_ONLY.absent} />)}
    </Section>
    {/* Geometry, when the element has any; empty, it hides. Find matches its field labels. */}
    <Section title="Geometry" className={matches('Geometry') ? 'geo geo-all' : 'geo'}>
      <ShellInspector key={expressID} model={model} expressID={expressID} ifcClass={context?.ifcClass} />
      <ParametricAuthoringSection model={model} expressID={expressID} />
    </Section>
    {[...sets.entries()].map(([key, properties]) => {
      const shared = Math.max(...properties.map(value => value.sharedCount))
      return <Section key={key} title={properties[0].setName} hidden={!properties.some(matchesProperty)}
        badges={<>{properties[0].source === 'type' && <Badge>Type</Badge>}{shared > 1 && <Badge>Shared {shared}</Badge>}</>}>
        {properties.map(property => <Field key={property.name} model={model} onPrepare={() => { if (state.editingId) void editStore.getState().prepareProperties(state.editingId).catch(() => {}) }} hidden={!matchesProperty(property)} precision={context?.precision} unit={propertyUnits.get(`${property.set}:${property.property}`)} projectLengthUnit={context?.units.LENGTHUNIT} label={property.name} fieldKey={editFieldKey(expressID, `${property.setName}:${property.name}`)} value={property.value} template={property.template} onApply={(text, options) => apply(async () => {
          await editStore.getState().waitForIdle()
          const current = editStore.getState()
          if (!current.editingId || current.documents[current.editingId]?.model !== model) return false
          // Only-this can clone set/property IDs: resolve the logical field at dispatch.
          const doc = current.documents[current.editingId]
          const cached = doc.inspection
          const fresh = inspectionRef.current?.revision === doc.revision ? inspectionRef.current
            : cached?.expressID === expressID && cached.revision === doc.revision ? await cached.promise
            : await current.inspect(current.editingId, expressID)
          const latest = fresh.properties.find(item => item.setName === property.setName && item.name === property.name)
          if (latest && !latest.template) latest.template = property.template
          if (!latest) throw new Error('This property is no longer available. Revert the draft or select another property.')
          if (options.scope) return applyProperty(latest, text, options.scope.all)
          if (latest.sharedCount > 1) {
            if (!mounted.current) throw new Error('Choose this element again to confirm the shared scope. Your draft is kept.')
            const bound = origin(true); if (!bound) return false
            setPreviewing(false); setScope('only'); setScopeCount(latest.visibleCount ?? latest.sharedCount); editStore.getState().dismissError()
            if (current.editingId) void current.prepareProperties(current.editingId).catch(() => {})
            return new Promise<boolean | null>((resolve, reject) => setPending({ property: latest, text, origin: bound, resolve, reject }))
          }
          return applyProperty(latest, text)
        })} />)}
      </Section>
    })}
    {context && <ReadOnlySections context={context} />}
    {contextError && <p className="notice" role="alert">Could not load the element's details: {contextError}</p>}
    {pending && <EditDialog title={`Change ${pending.property.name}`} onClose={cancelPending} initialFocus="input[name=scope]:checked" previewing={previewing} onBackToScope={() => setPreviewing(false)} previewSummary={`${scopeCount.toLocaleString('en-US')} elements`}>
      <form onSubmit={event => { event.preventDefault(); if (!state.busy) void applyProperty(pending.property, pending.text, scope === 'all', pending.origin) }}>
        <p className="scope-change"><span className="was">{displayEditValue(pending.property.value) || 'Not set'}</span> → <span>{pending.text || 'Not set'}</span></p>
        <p className="edit-question">{pending.property.setName} · {pending.property.name} is shared by {scopeCount.toLocaleString('en-US')} {scopeCount === 1 ? 'element' : 'elements'}.</p>
        <ScopeUsers model={model} property={pending.property} onTotal={setScopeCount} onPreview={setPreviewing} previewing={previewing} />
        <div className="scope-cards" role="radiogroup" aria-label="Scope">
          <label className={`edit-option ${scope === 'only' ? 'selected' : ''}`}><input autoFocus type="radio" name="scope" checked={scope === 'only'} onChange={() => setScope('only')} /><span><b>Only this element</b><small>#{expressID} gets an occurrence override. Other elements stay as they are.</small></span></label>
          <label className={`edit-option ${scope === 'all' ? 'selected' : ''}`}><input type="radio" name="scope" checked={scope === 'all'} onChange={() => setScope('all')} /><span><b>All {scopeCount.toLocaleString('en-US')} {scopeCount === 1 ? 'element' : 'elements'}</b><small>Edits this shared set. Every element using this property changes.</small></span></label>
        </div>
        {state.error && <p className="edit-note" role="alert">{state.error}</p>}
        <div className="edit-actions"><button type="button" className="edit-button" disabled={state.committing} onClick={cancelPending}>Cancel</button><button type="submit" className="edit-button solid" disabled={!!state.busy}>{scope === 'all' ? `Apply to ${scopeCount.toLocaleString('en-US')}` : 'Apply'}</button></div>
      </form>
    </EditDialog>}
    {adding && <AddPropertySet model={model} products={[expressID]} classes={[context?.ifcClass ?? '']} name={data.identity.find(field => field.name === 'Name')?.value || 'Element'} ownerHistory={data.ownerHistory} existingNames={data.occurrenceSetNames} onClose={onAdded} />}
  </>
}
