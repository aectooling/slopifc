import { useEffect, useState, type FormEvent } from 'react'
import type { LoadedIfc } from '../types'
import { fieldsForTool, GABLE_LABELS, shellFields } from '../lib/shell-fields'
import { useFind } from '../inspector/inspector-state'
import { describeEditError } from '../lib/edit-errors'
import { authoringStore, categoryOf, chooseStorey, setTool, useAuthoring } from '../stores/authoring-store'
import { useEditStore } from '../stores/edit-store'
import { authorAt } from '../stores/shell-commands'
import GridLevelDialogs from './GridLevelDialogs'
import ShellFields from './ShellFields'
import GableRoofInspector from './GableRoofInspector'

async function read(model: LoadedIfc, id: number, category: string, revision: number) {
  const session = model.session, options = { expectedRevision: revision }
  switch (category) {
    // A gable roof is an IfcRoof with two IfcSlab slopes; either one opens the gable inspector.
    case 'IFCSLAB': try { return { tool: 'slab', shape: await session.recognizeSlab(id, options) } as const }
      catch (error) { return { tool: 'gable-roof', shape: await session.recognizeGableRoof(id, options).catch(() => { throw error }) } as const }
    case 'IFCSPACE': return { tool: 'room', shape: await session.recognizeSpace(id, options) } as const
    case 'IFCROOF': try { return { tool: 'gable-roof', shape: await session.recognizeGableRoof(id, options) } as const }
      catch { return { tool: 'roof', shape: await session.recognizeRoof(id, options) } as const }
    case 'IFCMEMBER': case 'IFCPLATE': case 'IFCCURTAINWALL':
      return { tool: 'curtain-wall', shape: await session.recognizeCurtainWall(id, options) } as const
  }
}
export default function ShellInspector({ model, expressID, ifcClass }: { model: LoadedIfc; expressID: number; ifcClass?: string }) {
  const category = categoryOf(model, expressID) || ifcClass?.toUpperCase() || (model.rooms?.some(row => row.expressID === expressID) ? 'IFCSPACE' : '')
  const [record, setRecord] = useState<Awaited<ReturnType<typeof read>>>()
  const [error, setError] = useState('')
  const [dialog, setDialog] = useState(false)
  const busy = useEditStore(s => !!s.busy)
  const unit = useAuthoring(s => s.plane?.unit)
  const revision = model.revision ?? 0
  useEffect(() => {
    let live = true
    setRecord(undefined); setError('')
    void read(model, expressID, category, revision).then(value => { if (live) setRecord(value) }, e => { if (live) setError(describeEditError(e)) })
    return () => { live = false }
  }, [category, model, expressID, revision])
  const datum = model.levels.some(r => r.expressID === expressID) ? 'level' : model.grids.some(r => r.expressID === expressID) ? 'grid' : null
  // Find shows the shell's form when any of its labels match.
  const matches = useFind()
  const all = matches('Geometry')
  const labels = datum ? ['Edit ' + datum] : record ? [...(fieldsForTool[record.tool] ?? []).map(field => shellFields[field][0]),
    ...(record.tool === 'slab' ? ['Base elevation', 'Add void'] : record.tool === 'gable-roof' ? GABLE_LABELS : [])] : []
  const shown = all || labels.some(label => matches(label))
  if (datum) return <><button type="button" className="edit-button" hidden={!shown} disabled={busy} onClick={() => setDialog(true)}>Edit {datum}</button>
    {dialog && <GridLevelDialogs kind={datum} model={model} initialId={expressID} onClose={() => setDialog(false)} />}</>
  if (error) return <p className="edit-note" hidden={!matches('Geometry')}>{error}</p>
  if (!record || record.shape.revision !== BigInt(revision)) return null
  if (record.tool === 'gable-roof') return <div hidden={!shown}><GableRoofInspector model={model} roof={record.shape} /></div>
  const shell = record
  const deg = 180/Math.PI
  const values = record.tool === 'roof' ? { ...record.shape, pitch: record.shape.pitchRadians*deg,
    direction: Math.atan2(record.shape.slopeDirection[1], record.shape.slopeDirection[0])*deg } : record.shape
  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const data = new FormData(event.currentTarget), n = (field: string) => Number(data.get(field))
    const session = model.session
    await authorAt(model, shell.shape.revision, 'Update '+(shell.tool === 'curtain-wall' ? 'curtain wall' : shell.tool), op => {
      const options = { expectedRevision: op.revision }
      switch (shell.tool) {
        case 'slab': return session.updateSlab({ slabId: expressID, thickness: n('thickness'), baseZ: n('baseZ') }, options)
        case 'room': return session.updateSpace({ spaceId: expressID, name: String(data.get('name')), longName: String(data.get('longName')), height: n('height') }, options)
        case 'roof': return session.updateRoof({ roofId: expressID, eaveZ: n('eaveZ'), thickness: n('thickness'), pitchRadians: n('pitch')/deg,
          slopeDirection: [Math.cos(n('direction')/deg), Math.sin(n('direction')/deg)] }, options)
        case 'curtain-wall': return session.updateCurtainWall({ curtainWallId: shell.shape.curtainWallId, columns: n('columns'), rows: n('rows'),
          height: n('height'), mullionWidth: n('mullionWidth'), mullionDepth: n('mullionDepth'), transomHeight: n('transomHeight'), panelThickness: n('panelThickness') }, options)
      }
    })
  }
  return <form key={revision} className="authoring-form edit-section" aria-label="Shell geometry" hidden={!shown} onSubmit={save}>
    <div className="edit-section-heading">{record.tool === 'curtain-wall' ? 'Curtain wall #'+record.shape.curtainWallId : record.tool+' geometry'} <span>{unit}</span></div>
    <ShellFields fields={fieldsForTool[record.tool]!} values={values} />
    {record.tool === 'slab' && <>
      <label hidden={!all && !matches('Base elevation')}>Base elevation<input name="baseZ" type="number" step="any" required defaultValue={record.shape.baseZ} /></label>
      <button className="edit-button" type="button" hidden={!all && !matches('Add void')} disabled={busy} onClick={() => {
        chooseStorey(Number(record.shape.storeyId)); setTool('void'); authoringStore.setState({ slabId: expressID })
      }}>Add void</button>
    </>}
    <button className="edit-button" disabled={busy}>Apply geometry</button>
  </form>
}
