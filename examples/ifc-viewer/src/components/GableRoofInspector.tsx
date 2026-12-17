import { useEffect, useState, type FormEvent } from 'react'
import { IfcError, type IfcRecognizedGableRoof } from '@aectooling/slopifc-wasm'
import type { LoadedIfc } from '../types'
import { describeEditError } from '../lib/edit-errors'
import { axisLabel, overhangOf, rotateGable, withOverhang, type GablePlan } from '../lib/m2b-geometry'
import { planeFor, useAuthoring } from '../stores/authoring-store'
import { useEditStore } from '../stores/edit-store'
import { clipReport, clipToRoof, readWallsUnder, type WallsUnder } from '../stores/roof-walls'
import { authorAt } from '../stores/shell-commands'
import ShellFields from './ShellFields'
import { useFind } from '../inspector/inspector-state'

const frameFor = (model: LoadedIfc) => async (storey: number) => (await planeFor(model, storey)).frame

export default function GableRoofInspector({ model, roof }: { model: LoadedIfc; roof: IfcRecognizedGableRoof }) {
  const revision = model.revision ?? 0
  const busy = useEditStore(s => !!s.busy)
  const matches = useFind(), all = matches('Geometry'), shows = (label: string) => all || matches(label)
  const unit = useAuthoring(s => s.plane?.unit)
  const [walls, setWalls] = useState<{ revision: number; found?: WallsUnder; error?: string }>()
  // Candidates come from the displayed scene: wait until it has caught up with the edit,
  // so Clip all never acts on a list that is missing a restored wall.
  const sceneCurrent = (model.sceneStatus?.kind ?? 'current') === 'current'
  useEffect(() => {
    if (!sceneCurrent) return
    let live = true
    readWallsUnder(model, roof, revision, frameFor(model)).then(
      found => { if (live) setWalls({ revision, found }) },
      error => { if (live) setWalls({ revision, error: error instanceof IfcError ? describeEditError(error) : `Could not read the walls: ${error instanceof Error ? error.message : String(error)}` }) })
    return () => { live = false }
    // The scene installs new instances when it catches up with an edit; read again then.
  }, [model, roof, revision, model.instances, sceneCurrent])
  const plan: GablePlan = { ridgeStart: roof.ridgeStart, ridgeEnd: roof.ridgeEnd, span: roof.span }
  const read = sceneCurrent && walls?.revision === revision ? walls : undefined, under = read?.found?.walls, skipped = read?.found?.skipped ?? 0
  const overhang = under && overhangOf(plan, under)
  const shownOverhang = overhang === undefined ? '' : String(Number(overhang.toPrecision(12)))
  const deg = 180 / Math.PI
  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const form = event.currentTarget, data = new FormData(form), n = (field: string) => Number(data.get(field))
    const rotate = data.get('ridgeAxis') === 'rotate'
    let next = rotate ? rotateGable(plan) : plan
    // The measured overhang can be negative when walls stand outside the roof; only a value the user typed is checked.
    const field = form.elements.namedItem('overhang') as HTMLInputElement | null, typed = field && field.value !== shownOverhang
    if (field && typed && !(Number.isFinite(field.valueAsNumber) && field.valueAsNumber >= 0)) {
      field.setCustomValidity('Enter an overhang of 0 or more.'); field.reportValidity(); return
    }
    if (field && under?.length && (rotate || typed)) next = withOverhang(next, under, field.valueAsNumber) ?? next
    await authorAt(model, roof.revision, 'Update gable roof', op => model.session.updateGableRoof({
      roofId: roof.roofId, ...next, eaveZ: n('eaveZ'), thickness: n('thickness'), pitchRadians: n('gablePitch') / deg,
    }, { expectedRevision: op.revision }))
  }
  async function clipAll() {
    // Re-clips every wall, so walls clipped to an older roof shape follow this one.
    // A refusal of every wall surfaces as the edit error, like any other command.
    const ids = under?.map(w => w.id) ?? []
    if (ids.length) await authorAt(model, roof.revision, 'Clip walls to roof', op => clipToRoof(op, roof.roofId, ids))
  }
  const current = axisLabel(plan), turned = axisLabel(rotateGable(plan))
  const clipped = under?.filter(w => w.clipCount).length ?? 0, note = clipReport(model, roof.roofId, revision)
  return <form key={revision} className="authoring-form edit-section" aria-label="Shell geometry" onSubmit={save}>
    <div className="edit-section-heading">Gable roof #{String(roof.roofId)} <span>{unit}</span></div>
    <ShellFields fields={['gablePitch']} values={{ gablePitch: Number((roof.pitchRadians * deg).toPrecision(12)) }} />
    <label hidden={!shows('Ridge axis')}>Ridge axis<select name="ridgeAxis" className="edit-field" defaultValue="keep">
      <option value="keep">{current}</option><option value="rotate">{turned}</option>
    </select></label>
    <ShellFields fields={['eaveZ']} values={{ eaveZ: roof.eaveZ }} />
    {overhang !== undefined && <label hidden={!shows('Overhang')}>Overhang <input className="w-20" name="overhang" type="number" step="any" required
      defaultValue={shownOverhang} onInput={event => event.currentTarget.setCustomValidity('')} /></label>}
    <ShellFields fields={['thickness']} values={{ thickness: roof.thickness }} />
    <button className="edit-button" disabled={busy}>Apply geometry</button>
    <div hidden={!['Walls under roof', 'Clip all walls to roof'].some(shows)} className="contents">
    <div className="edit-section-heading">Walls under roof <span>{under ? `${under.length} ${under.length === 1 ? 'wall' : 'walls'} · ${clipped} clipped${skipped ? ` · ${skipped} ${skipped === 1 ? 'wall' : 'walls'} not editable` : ''}` : read?.error ? '—' : 'Reading…'}</span></div>
    <div className="m2b-actions">
      <button type="button" className="edit-button" disabled={busy || !under?.length} onClick={() => void clipAll()}
        title="Clip every wall under this roof to its current shape. A wall clipped to another roof is clipped to this one instead.">Clip all walls to roof</button>
    </div>
    {note && <p className="edit-note" role="status">{note}</p>}
    {read?.error && <p className="edit-note" role="status">{read.error}</p>}
    {!under?.length && under && <p className="edit-note">Draw walls inside the roof outline to clip them or set an overhang.</p>}
    </div>
  </form>
}
