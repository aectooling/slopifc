import { useEffect, useId, useState, type FormEvent } from 'react'
import { IfcError, type IfcPlacedProduct, type IfcProductDeletePlan, type IfcProductGeometry } from '@aectooling/slopifc-wasm'
import { openInspector, openNav } from '../stores/ui-store'
import { describeEditError } from '../lib/edit-errors'
import { editorQueue } from '../lib/edit-queue'
import { editStore, useEditStore } from '../stores/edit-store'
import { viewerStore } from '../stores/viewer-store'
import type { LoadedIfc } from '../types'
import { enterBuild } from '../stores/authoring-store'
import EditDialog from './EditDialog'

export function NewIfcDialog({ onClose }: { onClose: () => void }) {
  const [error, setError] = useState('')
  const [pending, setPending] = useState(false)
  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const fields = new FormData(event.currentTarget)
    const name = String(fields.get('project')).trim()
    const spatial = { site: String(fields.get('site')).trim(), building: String(fields.get('building')).trim(), storey: String(fields.get('storey')).trim() }
    if (!name || Object.values(spatial).some(value => !value)) { setError('Enter a name for the project, site, building and storey.'); return }
    setError(''); setPending(true)
    try {
      const id = await viewerStore.getState().createIfc(`${name.replace(/\.ifc$/i, '')}.ifc`, {
        projectName: name, spatial, ...(fields.get('units') === 'mm' ? { lengthPrefix: 'milli' } : {}),
      })
      if (!id) throw new Error('The workspace changed while creating the IFC. Try again.')
      await editorQueue.enqueue(() => editStore.getState().enter(id))
      // A new project is built from nothing: open Build on it.
      enterBuild()
      openNav('model')
      onClose()
      requestAnimationFrame(() => document.querySelector<HTMLElement>('[data-authoring-add]')?.focus())
    } catch (reason) { setError(describeEditError(reason)) }
    finally { setPending(false) }
  }
  return <EditDialog title="New IFC" onClose={onClose} initialFocus="[name=project]" pending={pending}>
    <form className="authoring-form" onSubmit={submit}>
      <p className="edit-note">Create an IFC4 project in this workspace.</p>
      <label>Project name<input className="edit-field" name="project" defaultValue="New project" maxLength={255} required /></label>
      <label>Length units<select className="edit-field" name="units"><option value="m">Metres (m)</option><option value="mm">Millimetres (mm)</option></select></label>
      <label>Site<input className="edit-field" name="site" defaultValue="Site" maxLength={255} required /></label>
      <label>Building<input className="edit-field" name="building" defaultValue="Building" maxLength={255} required /></label>
      <label>Storey<input className="edit-field" name="storey" defaultValue="Ground floor" maxLength={255} required /></label>
      {error && <p className="edit-note" role="alert">{error}</p>}
      <div className="edit-actions"><button type="button" className="edit-button" disabled={pending} onClick={onClose}>Cancel</button><button className="edit-button solid" disabled={pending}>{pending ? 'Creating…' : 'Create IFC'}</button></div>
    </form>
  </EditDialog>
}

type Mesh = Extract<IfcProductGeometry, { kind: 'mesh' }>
const meshFileLimit = 512 * 1024
async function readMesh(file: File): Promise<Mesh> {
  if (file.size > meshFileLimit) throw new Error('Choose an indexed mesh JSON file of 512 KiB or less.')
  const input: unknown = JSON.parse(await file.text())
  if (!input || typeof input !== 'object' || !('positions' in input) || !('indices' in input)) throw new Error('The JSON must contain positions and indices arrays.')
  const { positions, indices } = input
  if (!Array.isArray(positions) || positions.length < 9 || positions.length > 60_000 || positions.length % 3 || !positions.every(Number.isFinite)) throw new Error('Positions must contain 3 to 20,000 finite XYZ triples.')
  if (!Array.isArray(indices) || indices.length < 3 || indices.length > 120_000 || indices.length % 3 || indices.some(index => !Number.isInteger(index) || index < 0 || index >= positions.length / 3)) throw new Error('Supply 1 to 40,000 triangles with zero-based indices that reference existing vertices.')
  return { kind: 'mesh', positions: Float64Array.from(positions), indices: Uint32Array.from(indices) }
}

export function ProductDialog({ model, id, onClose }: { model: LoadedIfc; id: string; onClose: () => void }) {
  const busy = useEditStore(state => !!state.busy)
  const [mode, setMode] = useState<'rectangle' | 'mesh'>('rectangle')
  const [unit, setUnit] = useState<{ symbol: string; metresPerUnit: number }>()
  const [mesh, setMesh] = useState<Mesh>()
  const [error, setError] = useState('')
  const [meshError, setMeshError] = useState('')
  const [readingMesh, setReadingMesh] = useState(false)
  const [kind, setKind] = useState<IfcPlacedProduct['kind']>('wall')
  const [pending, setPending] = useState(false)
  const heading = useId()
  useEffect(() => {
    let active = true
    void model.session.getLengthUnit().then(value => { if (active) setUnit(value) }, reason => { if (active) setError(describeEditError(reason)) })
    return () => { active = false }
  }, [model])
  const storey = viewerStore.getState().models.find(entry => entry.id === id)?.selectedLevels.values().next().value ??
    model.instances.find(row => row.expressID === viewerStore.getState().primarySelection?.expressID)?.levelExpressID ?? model.levels[0]?.expressID
  const defaultSize = (metres: number) => unit ? Number((metres / unit.metresPerUnit).toPrecision(8)) : undefined
  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!unit) return
    const fields = new FormData(event.currentTarget)
    const number = (key: string) => Number(fields.get(key))
    const name = String(fields.get('name')).trim()
    if (!name) { setError('Enter a product name.'); return }
    const dimensions = [number('width'), number('length'), number('depth')] as const
    if (mode === 'rectangle') {
      const invalid = dimensions.findIndex(value => !Number.isFinite(value) || value <= 0)
      if (invalid !== -1) {
        const label = (['Width', 'Length', 'Depth'] as const)[invalid]
        setError(`${label} must be greater than 0 ${unit.symbol}.`)
        const field = event.currentTarget.elements.namedItem(label.toLowerCase())
        if (field instanceof HTMLInputElement) field.focus()
        return
      }
    }
    const meshScale = (fields.get('mesh-unit') === 'm' ? 1 : fields.get('mesh-unit') === 'mm' ? 0.001 : unit.metresPerUnit) / unit.metresPerUnit
    const geometry: IfcProductGeometry | undefined = mode === 'mesh'
      ? mesh && { ...mesh, positions: mesh.positions.map(value => value * meshScale) }
      : { kind: 'rectangle', dimensions }
    if (!geometry) { setError('Choose an indexed mesh.'); return }
    setError(''); setPending(true)
    try {
      const product: IfcPlacedProduct = { kind, name, storey: number('storey'), position: [number('x'), number('y'), number('z')], geometry }
      if (await editorQueue.enqueue(() => editStore.getState().createProduct(id, product))) onClose()
    } catch (reason) { setError(describeEditError(reason)) }
    finally { setPending(false) }
  }
  return <EditDialog title="Add product" onClose={onClose} initialFocus="[name=name]" pending={pending}>
    <form className="authoring-form" onSubmit={submit}>
      <label>Name<input className="edit-field" name="name" placeholder="Product name" maxLength={255} required /></label>
      <div className="authoring-pair">
        <label>Class<select className="edit-field" name="class" value={kind} onChange={event => setKind(event.target.value as IfcPlacedProduct['kind'])}><option value="wall">Wall</option><option value="slab">Slab</option><option value="buildingElementProxy">Building element proxy</option></select></label>
        <label>Storey<select className="edit-field" name="storey" defaultValue={storey}>{model.levels.map(level => <option key={level.expressID} value={level.expressID}>{level.name} · #{level.expressID}</option>)}</select></label>
      </div>
      <label>Geometry<select className="edit-field" name="geometry" value={mode} onChange={event => setMode(event.target.value as typeof mode)}><option value="rectangle">Swept rectangle</option><option value="mesh">Indexed mesh</option></select></label>
      <fieldset className="authoring-fields">
        <legend id={heading}>Position relative to storey {unit && `(${unit.symbol})`}</legend>
        {(['x', 'y', 'z'] as const).map(axis => <label key={axis}>{axis.toUpperCase()}<input className="edit-field" name={axis} type="number" step="any" defaultValue={0} required /></label>)}
      </fieldset>
      {mode === 'rectangle' && unit && <fieldset key={kind} className="authoring-fields">
        <legend>Profile and extrusion ({unit.symbol})</legend>
        <label>Width (X)<input className="edit-field" name="width" type="number" step="any" defaultValue={defaultSize(3)} required /></label>
        <label>Length (Y)<input className="edit-field" name="length" type="number" step="any" defaultValue={defaultSize(kind === 'wall' ? 0.2 : 2)} required /></label>
        <label>Depth (Z)<input className="edit-field" name="depth" type="number" step="any" defaultValue={defaultSize(kind === 'wall' ? 2.7 : 0.2)} required /></label>
      </fieldset>}
      {mode === 'mesh' && <>
        <label>Mesh JSON<input className="edit-field" type="file" accept=".json,application/json" onChange={event => {
          const file = event.currentTarget.files?.[0]
          setMesh(undefined); setMeshError('')
          if (!file) return
          setReadingMesh(true)
          void readMesh(file).then(setMesh, reason => setMeshError(describeEditError(reason))).finally(() => setReadingMesh(false))
        }} disabled={readingMesh} /></label>
        <label>Mesh units<select className="edit-field" name="mesh-unit"><option value="model">Project units {unit && `(${unit.symbol})`}</option><option value="m">Metres (m)</option><option value="mm">Millimetres (mm)</option></select></label>
        <p className="edit-note" role="status">{mesh ? `${mesh.positions.length / 3} vertices · ${mesh.indices.length / 3} triangles` : 'JSON with flat XYZ positions and zero-based triangle indices. Maximum 512 KiB.'}</p>
        {meshError && <p className="edit-note" role="alert">{meshError}</p>}
      </>}
      {error && <p className="edit-note" role="alert">{error}</p>}
      <div className="edit-actions"><button type="button" className="edit-button" disabled={pending} onClick={onClose}>Cancel</button><button className="edit-button solid" disabled={busy || pending || !unit || (mode === 'mesh' && !mesh)}>{pending ? 'Creating product…' : 'Create product'}</button></div>
    </form>
  </EditDialog>
}

type Preview = { plan: IfcProductDeletePlan } | { error: unknown }
export function DeleteDialog({ id, products, onClose }: { id: string; products: readonly number[]; onClose: () => void }) {
  const [preview, setPreview] = useState<Preview>()
  const [pending, setPending] = useState(false)
  const [changed, setChanged] = useState(false)
  useEffect(() => {
    let active = true
    void editStore.getState().previewDelete(id, products).then(plan => { if (active) setPreview({ plan }) }, error => { if (active) setPreview({ error }) })
    return () => { active = false }
  }, [id, products])
  const plan = preview && 'plan' in preview ? preview.plan : undefined
  const error = preview && 'error' in preview ? preview.error : undefined
  const blocked = error instanceof IfcError ? error : undefined
  const count = products.length
  const label = `${count} product${count === 1 ? '' : 's'}`
  const describe = (row: IfcProductDeletePlan['products'][number]) => `${row.name ? `${row.name} · ` : ''}${row.type} #${row.id}`
  async function confirm() {
    if (!plan) return
    setPending(true)
    try {
      if (await editorQueue.enqueue(() => editStore.getState().deleteProducts(id, plan))) {
        onClose()
        requestAnimationFrame(() => document.querySelector<HTMLElement>('[data-authoring-add]:not(:disabled), [aria-label="Find element"]')?.focus())
      }
    } catch (reason) {
      if (!(reason instanceof IfcError) || reason.code !== 'stale_revision') setPreview({ error: reason })
      else {
        setChanged(true)
        try { setPreview({ plan: await editStore.getState().previewDelete(id, products) }) }
        catch (error) { setPreview({ error }) }
      }
    } finally { setPending(false) }
  }
  return <EditDialog title={`Delete ${label}?`} onClose={onClose} initialFocus="[data-delete-cancel]" pending={pending}>
    {changed && <p className="edit-note" role="status">The model changed. Review this updated plan before confirming.</p>}
    {!preview && <p role="status">Checking product references…</p>}
    {plan && <div className="authoring-plan">
      <p className="edit-note">Revision {plan.revision.toString()} · One undo step</p>
      <ul aria-label="Selected products">{plan.products.map(row => <li key={row.id.toString()}>{describe(row)}</li>)}</ul>
      <dl><dt>Records to remove</dt><dd>{plan.removed.count}</dd><dt>Relationships removed</dt><dd>{plan.removedRelationships.count}</dd><dt>References to update</dt><dd>{plan.updated.count}</dd><dt>Shared records kept</dt><dd>{plan.retained.count}</dd></dl>
      {([['Relationships removed', plan.removedRelationships], ['Referrers to update', plan.updated], ['Shared records kept', plan.retained]] as const).map(([title, group]) => group.count > 0 && <details key={title} open={title !== 'Shared records kept'}>
        <summary>{title}</summary><ul>{group.rows.map(row => <li key={row.id.toString()}>{describe(row)}</li>)}{group.count > group.rows.length && <li>Showing {group.rows.length} of {group.count} records.</li>}</ul>
      </details>)}
    </div>}
    {error !== undefined && <div role="alert">
      <p className="edit-question">Deletion is blocked.</p><p className="edit-note">{describeEditError(error)}</p>
      {blocked?.referrers?.length ? <><p>{blocked.referrerCount} blocking referrers · showing {blocked.referrers.length}</p><ul className="authoring-referrers">{blocked.referrers.map(holder => <li key={`${holder.entityId}:${holder.referencedId}`}>
        <button className="edit-button" disabled={!Number.isSafeInteger(Number(holder.entityId))} onClick={() => {
          onClose(); viewerStore.getState().select({ modelId: id, expressID: Number(holder.entityId) }); openInspector()
        }}>{holder.entityType} #{holder.entityId.toString()}</button><small> → #{holder.referencedId.toString()}{holder.attributeIndex === undefined ? '' : ` · attribute ${holder.attributeIndex + 1}`}</small>
      </li>)}</ul></> : null}
    </div>}
    <div className="edit-actions"><button type="button" className="edit-button" data-delete-cancel disabled={pending} onClick={onClose}>{error ? 'Close' : 'Cancel'}</button>{plan && <button type="button" className="edit-button solid" disabled={pending} onClick={() => void confirm()}>{pending ? 'Deleting…' : `Delete ${label}`}</button>}</div>
  </EditDialog>
}
