import { useEffect, useMemo, useRef, useState } from 'react'
import type { IfcEditContext } from '@aectooling/slopifc-wasm'
import { CUSTOM_TYPES, parsePropertyTable, templatesFor, templateValue } from '../lib/pset-templates'
import { compactType, unitFor, unusualType } from '../lib/bim-context'
import { editStore, MAX_BULK_SELECTION, useEditStore } from '../stores/edit-store'
import { editorQueue } from '../lib/edit-queue'
import type { LoadedIfc } from '../types'
import EditDialog from './EditDialog'
import './bulk-edit.css'

type Row = { id: number; name: string; type: string; value: string; template?: boolean; supported?: boolean }
export default function AddPropertySet({ model, products, classes, name, ownerHistory, existingNames, onClose }: { model: LoadedIfc; products: number[]; classes: string[]; name: string; ownerHistory?: bigint; existingNames: string[]; onClose: () => void }) {
  const [setName, setSetName] = useState('')
  const [templateName, setTemplateName] = useState('')
  const [rows, setRows] = useState<Row[]>([{ id: 0, name: '', type: 'IfcLabel', value: '' }])
  const counter = useRef(1)
  const [error, setError] = useState('')
  const [rowErrors, setRowErrors] = useState<Record<number, string>>({})
  const [paste, setPaste] = useState('')
  const [pasteStatus, setPasteStatus] = useState('')
  const [context, setContext] = useState<IfcEditContext | null>(null)
  const busy = useEditStore(state => !!state.busy)
  const coreError = useEditStore(state => state.error)
  const available = useMemo(() => templatesFor(model.stats.schema, classes).filter(template => !existingNames.includes(template.name)), [model.stats.schema, classes, existingNames])
  useEffect(() => { let live = true; void model.session.getEditContext(products[0]).then(value => { if (live) setContext(value) }, () => {}); return () => { live = false } }, [model, products])
  const update = (id: number, change: Partial<Row>) => {
    setRows(rows => rows.map(row => row.id === id ? { ...row, ...change } : row))
    setRowErrors(errors => { const next = { ...errors }; delete next[id]; return next })
    setError(''); editStore.getState().dismissError()
  }
  const rowError = (row: Row) => {
    if (row.supported === false) return ''
    try { templateValue(row.type, row.value, model.stats.schema, row.name || 'Property'); return '' }
    catch (error) { return error instanceof Error ? error.message : String(error) }
  }
  const importPaste = () => {
    try {
      const pasted = parsePropertyTable(paste)
      const template = available.find(template => template.name === templateName)
      const next = rows.filter(row => row.name.trim())
      for (const item of pasted) {
        const definition = template?.properties.find(property => property.name === item.name)
        if (template && !definition) throw new Error(`${item.name} is not part of ${template.name}. Use Custom set for additional properties.`)
        if (definition?.supported === false) throw new Error(`${item.name} uses a structured IFC value. It cannot be pasted as a single value.`)
        const index = next.findIndex(row => row.name === item.name)
        if (index >= 0) next[index] = { ...next[index], value: item.value }
        else next.push({ id: counter.current++, name: item.name, value: item.value, type: definition?.type ?? 'IfcLabel', template: !!definition })
      }
      if (next.length > 100) throw new Error('Use up to 100 property rows in one set.')
      setRows(next); setRowErrors(Object.fromEntries(next.map(row => [row.id, rowError(row)]).filter(([, error]) => error)))
      setError(''); setPasteStatus(`Imported ${pasted.length} rows. Review the values before adding the set. Custom properties use IfcLabel until you choose another type.`)
    } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)) }
  }
  return <EditDialog title="Add property set" onClose={onClose} initialFocus="#set-name">
    <form onSubmit={event => {
      event.preventDefault()
      try {
        const included = rows.filter(row => row.supported !== false && (!row.template || row.value !== ''))
        if (!setName.trim() || !included.length || included.some(row => !row.name.trim())) throw new Error('Enter a set name and at least one named property with a value.')
        if (products.length > MAX_BULK_SELECTION) throw new Error(`Select up to ${MAX_BULK_SELECTION} elements.`)
        if (existingNames.includes(setName.trim())) throw new Error('A selected element already has this property set. Choose another name or edit the common properties.')
        if (new Set(included.map(row => row.name.trim())).size !== included.length) throw new Error('Property names must be unique within a set.')
        const errors = Object.fromEntries(included.map(row => [row.id, rowError(row)]).filter(([, error]) => error))
        setRowErrors(errors)
        if (Object.keys(errors).length) throw new Error('Correct the marked property values before adding this set. No elements changed.')
        const properties = included.map(row => ({ name: row.name.trim(), value: templateValue(row.type, row.value, model.stats.schema, row.name || 'Property') }))
        void editorQueue.enqueue(() => editStore.getState().addSet({ products: products.map(BigInt), name: setName.trim(), properties, ...(ownerHistory ? { ownerHistory } : {}) })).then(success => { if (success) onClose() })
      } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)) }
    }}>
      <label className="edit-label" htmlFor="pset-template">Template · {model.stats.schema}</label>
      <select autoFocus id="pset-template" className="edit-field template-picker" value={templateName} disabled={busy} onChange={event => {
        const name = event.target.value, template = available.find(template => template.name === name)
        setTemplateName(name); setSetName(name); setError(''); setRowErrors({})
        setRows(template ? template.properties.map(property => ({ id: counter.current++, name: property.name, type: property.type ?? '', value: '', template: true, supported: property.supported })) : [{ id: counter.current++, name: '', type: 'IfcLabel', value: '' }])
      }}><option value="">Custom set</option>{available.map(template => <option key={template.name}>{template.name}</option>)}</select>
      <p className="template-coverage">buildingSMART release templates for wall, slab, column, beam, door and window common sets. Only templates valid for every selected class are offered. Sets the selected elements already have are not listed. Blank template rows are skipped; structured values are read-only.</p>
      <label className="edit-label" htmlFor="set-name">Set name</label><input id="set-name" className="edit-field" required value={setName} readOnly={!!templateName} onChange={event => { setSetName(event.target.value); setError('') }} disabled={busy} />
      <div className="edit-label">Properties · IFC types in field tooltips</div>
      <div className="template-rows">{rows.map((row, index) => {
        const disabled = row.supported === false
        const error = rowErrors[row.id]
        const typed = { kind: 'typed' as const, name: row.type, value: { kind: 'real64' as const, value: 0 } }
        const unit = row.template ? unitFor(typed, context) : ''
        const inline = disabled ? '' : unusualType(row.type, compactType(row.type, model.stats.schema), unit)
        return <div className="template-row" key={row.id}>
          {row.template ? <label htmlFor={`new-property-${row.id}`} title={row.type || 'Structured property'}>{row.name}{inline && <small className="inline-type">{inline}</small>}</label> : <div className="template-row-controls">
            <input className="edit-field" aria-label={`Property ${index + 1} name`} placeholder="Name" required value={row.name} disabled={busy} onChange={event => update(row.id, { name: event.target.value })} />
            <select className="edit-field" aria-label={`Property ${index + 1} type`} value={row.type.replace('Ifc', '')} disabled={busy} onChange={event => update(row.id, { type: `Ifc${event.target.value}`, value: event.target.value === 'Boolean' ? 'TRUE' : '' })}>{CUSTOM_TYPES.map(type => <option key={type} value={type.replace('Ifc', '')}>{type.replace('Ifc', '')}</option>)}</select>
          </div>}
          <div className="value-shell template-value">{/^Ifc(Boolean|Logical)$/i.test(row.type) ? <select id={`new-property-${row.id}`} className="edit-field template-value" aria-label={row.template ? row.name : `Property ${index + 1} value`} title={row.type} value={row.value} disabled={busy} onChange={event => update(row.id, { value: event.target.value })}><option value="">Not set</option><option>TRUE</option><option>FALSE</option>{row.type === 'IfcLogical' && <option>UNKNOWN</option>}</select>
            : <input id={`new-property-${row.id}`} className="edit-field template-value" aria-label={row.template ? row.name : `Property ${index + 1} value`} title={row.type || 'Structured property — read-only'} placeholder={disabled ? 'Structured value — read-only' : 'Value'} value={row.value} disabled={busy || disabled} aria-invalid={!!error} aria-describedby={error ? `row-error-${row.id}` : undefined} onChange={event => update(row.id, { value: event.target.value })} onBlur={() => { const error = rowError(row); setRowErrors(errors => ({ ...errors, [row.id]: error })) }} />}{unit && <span className="unit" title={row.type}>{unit}</span>}</div>
          {!row.template && <button type="button" aria-label={`Remove property ${index + 1}`} disabled={busy} onClick={() => setRows(rows.filter(item => item.id !== row.id))}>×</button>}
          {error && <p id={`row-error-${row.id}`} className="template-row-error" role="alert">{error}</p>}
        </div>
      })}</div>
      {!templateName && <button type="button" className="btn-s" disabled={busy || rows.length >= 100} onClick={() => setRows([...rows, { id: counter.current++, name: '', type: 'IfcLabel', value: '' }])}>+ Property</button>}
      <details><summary className="edit-label">Paste name / value table</summary>
        <label className="template-coverage" htmlFor="property-paste">Paste two tab-separated columns from a spreadsheet. An optional Name / Value header is accepted.</label>
        <textarea id="property-paste" className="edit-field template-paste" aria-label="Property table" placeholder={'Name\tValue\nFireRating\tREI 90'} value={paste} disabled={busy} onChange={event => setPaste(event.target.value)} />
        <button type="button" className="edit-button" disabled={busy || !paste} onClick={importPaste}>Import pasted rows</button>
        {pasteStatus && <p className="template-coverage" role="status">{pasteStatus}</p>}
      </details>
      <div className="edit-label">Applies to</div><div className="edit-field readonly">{products.length > 1 ? `${products.length} elements · one atomic edit` : `Selected: ${name} #${products[0]}`}</div>
      {(error || coreError) && <p className="edit-note" role="alert">{error || coreError}</p>}
      <div className="edit-actions"><button type="button" className="edit-button" disabled={busy} onClick={onClose}>Cancel</button><button type="submit" className="edit-button solid" disabled={busy}>Add set</button></div>
    </form>
  </EditDialog>
}
