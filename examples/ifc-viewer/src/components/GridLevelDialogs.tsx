import { useEffect, useState, type FormEvent } from 'react'
import type { IfcGridAxisUpdate } from '@aectooling/slopifc-wasm'
import type { LoadedIfc } from '../types'
import { describeEditError } from '../lib/edit-errors'
import { editorQueue } from '../lib/edit-queue'
import { editStore, useEditStore } from '../stores/edit-store'
import { useAuthoring } from '../stores/authoring-store'
import EditDialog from './EditDialog'

type Kind = 'grid' | 'level'
type AxisRow = IfcGridAxisUpdate & { key: number }
type Values = { name: string; elevation: number; buildingId?: bigint; u: AxisRow[]; v: AxisRow[]; unit: string; span: number }

async function readValues(model: LoadedIfc, kind: Kind, id: number, storey: number, revision: number): Promise<Values> {
  const opts = { expectedRevision: revision }
  const unit = await model.session.getLengthUnit()
  const span = 4 / unit.metresPerUnit
  const initial: Values = { name: kind === 'grid' ? 'Grid' : 'Level', elevation: 0, u: [], v: [], unit: unit.symbol, span }
  if (kind === 'level') {
    const level = await model.session.recognizeStorey(id || storey, opts)
    return { ...initial, buildingId: level.buildingId, name: id ? level.name ?? '' : 'Level',
      elevation: id ? level.elevation : level.elevation + 3/unit.metresPerUnit }
  }
  if (!id) return { ...initial,
    u: [{ key: 0, tag: 'A', start: [-span,-span], end: [-span,span] }, { key: 1, tag: 'B', start: [span,-span], end: [span,span] }],
    v: [{ key: 0, tag: '1', start: [-span,-span], end: [span,-span] }, { key: 1, tag: '2', start: [-span,span], end: [span,span] }] }
  const grid = await model.session.recognizeGrid(id, opts)
  const rows = (axes: typeof grid.uAxes) => axes.map((a, key) => ({ ...a, tag: a.tag ?? '', key }))
  return { ...initial, name: grid.name ?? '', elevation: grid.elevation, u: rows(grid.uAxes), v: rows(grid.vAxes) }
}

function AxisFields({ family, rows, span }: { family: 'U' | 'V'; rows: AxisRow[]; span: number }) {
  const [axes, setAxes] = useState(rows)
  return <fieldset><legend>{family} axes</legend>
    {axes.map((axis, index) => <div className="grid grid-cols-6 gap-1" key={axis.key} data-axis={family} data-id={axis.axisId?.toString()}>
      <label>Tag<input className="edit-field" name="tag" aria-label={family+' tag '+(index+1)} defaultValue={axis.tag} required /></label>
      {(['start','end'] as const).flatMap(p => ([0,1] as const).map(i => {
        const field = p+(i ? 'Y' : 'X')
        return <label key={field}>{field}<input name={field} aria-label={family+' '+field+' '+(index+1)} type="number" className="edit-field" step="any" required defaultValue={axis[p][i]} /></label>
      }))}
      <button type="button" className="edit-button" disabled={axes.length === 1} aria-label={'Remove '+family+' axis '+(index+1)}
        onClick={() => setAxes(axes.filter(a => a !== axis))}>Remove</button>
    </div>)}
    <button className="edit-button" type="button" onClick={() => {
      const key = Math.max(-1, ...axes.map(a => a.key)) + 1
      const offset = span * key
      setAxes([...axes, { key, tag: family === 'U' ? String.fromCharCode(65+key%26)+(key>=26 ? key : '') : String(key+1),
        start: family === 'U' ? [offset,-span] : [-span,offset], end: family === 'U' ? [offset,span] : [span,offset] }])
    }}>Add {family} axis</button>
  </fieldset>
}

function axesFrom(form: HTMLFormElement, family: string): IfcGridAxisUpdate[] {
  return Array.from(form.querySelectorAll<HTMLElement>('[data-axis="'+family+'"]'), row => {
    const field = (name: string) => row.querySelector<HTMLInputElement>('[name="'+name+'"]')!
    return { axisId: row.dataset.id ? BigInt(row.dataset.id) : undefined, tag: field('tag').value.trim(),
      start: [field('startX').valueAsNumber, field('startY').valueAsNumber], end: [field('endX').valueAsNumber, field('endY').valueAsNumber] }
  })
}

export default function GridLevelDialogs({ model, kind, initialId = 0, onClose }: {
  model: LoadedIfc; kind: Kind; initialId?: number; onClose: () => void
}) {
  const [id, setId] = useState(initialId)
  const storey = useAuthoring(s => s.storey) ?? model.levels[0]?.expressID
  const busy = useEditStore(s => !!s.busy)
  const [values, setValues] = useState<Values>()
  const [error, setError] = useState('')
  const revision = model.revision ?? 0
  const noun = kind === 'level' ? 'level' : 'grid'
  useEffect(() => {
    let live = true
    setValues(undefined); setError('')
    void readValues(model, kind, id, storey, revision).then(v => { if (live) setValues(v) },
      e => { if (live) setError(describeEditError(e)) })
    return () => { live = false }
  }, [id, kind, model, revision, storey])
  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const form = event.currentTarget, data = new FormData(form)
    const name = String(data.get('name')).trim(), elevation = Number(data.get('elevation'))
    if (!values) return
    const op = editStore.getState().captureOperation()
    if (!op) return
    if (op.model !== model || op.revision !== revision) { editStore.getState().cancelOperation(op); return }
    const options = { expectedRevision: revision }
    const uAxes = axesFrom(form, 'U'), vAxes = axesFrom(form, 'V')
    const label = (id ? 'Update ' : 'Create ') + noun
    const ok = await editorQueue.enqueue(() => editStore.getState().author(label, op, () => {
      if (kind === 'level') return id ? model.session.updateStorey({ storeyId: id, name, elevation }, options)
        : model.session.createStorey({ buildingId: values.buildingId!, name, elevation }, options)
      return id ? model.session.updateGrid({ gridId: id, name, elevation, uAxes, vAxes }, options)
        : model.session.createGrid({ containerId: storey, name, elevation, uAxes, vAxes }, options)
    }))
    if (ok) onClose()
  }
  return <EditDialog title={kind === 'grid' ? 'Manage grids' : 'Manage levels'} onClose={onClose} pending={busy}>
    <form className="authoring-form" onSubmit={save}>
      <label>{kind === 'grid' ? 'Grid' : 'Level'}<select aria-label={kind === 'grid' ? 'Grid' : 'Level'} className="edit-field" value={id} onChange={e => setId(Number(e.target.value))}>
        <option value={0}>New {noun}</option>{(kind === 'grid' ? model.grids : model.levels).map(row => <option value={row.expressID} key={row.expressID}>{row.name}</option>)}
      </select></label>
      {values && <fieldset key={id+':'+revision} disabled={busy}>
        <label>Name<input className="edit-field" name="name" defaultValue={values.name} required /></label>
        <label>Elevation ({values.unit})<input className="edit-field" name="elevation" type="number" step="any" defaultValue={values.elevation} required /></label>
        {kind === 'grid' && <><AxisFields family="U" rows={values.u} span={values.span} /><AxisFields family="V" rows={values.v} span={values.span} /></>}
      </fieldset>}
      {error && <p role="alert">{error}</p>}
      <div className="edit-actions"><button type="button" className="edit-button" disabled={busy} onClick={onClose}>Cancel</button>
        <button className="edit-button solid" disabled={busy || !values}>{id ? 'Update' : 'Create'} {noun}</button></div>
    </form>
  </EditDialog>
}
