import Field from './EditField'
import WallDetailsSection from './WallDetailsSection'
import { recognisable, recognize, retryRecognition, useAuthoring } from '../stores/authoring-store'
import { useFind } from '../inspector/inspector-state'
import { editStore } from '../stores/edit-store'
import { viewerStore } from '../stores/viewer-store'
import { wallEnd } from '../lib/authoring-math'
import type { LoadedIfc } from '../types'

/**
 * Dimensions of a wall, or of the window or door it hosts, when the authoring
 * tools recognise it. A shape they refuse (a wall modelled as an elevation
 * extruded through its thickness, say) reads as not parametric, quietly: it is
 * not an edit that failed. A failed read is an error, with Retry.
 */
export default function ParametricAuthoringSection({ model, expressID }: { model: LoadedIfc; expressID: number }) {
  const selected = useAuthoring(s => s.selected)
  const unrecognised = useAuthoring(s => s.unrecognised?.id === expressID ? s.unrecognised : null)
  const matches = useFind()
  const all = matches('Geometry')
  if (!selected || selected.id !== expressID) {
    if (!all || !recognisable(model, expressID)) return null
    if (!unrecognised) return <p className="istatus" role="status">Reading geometry…</p>
    if (unrecognised.message === undefined) return <p className="istatus">Not parametric: this shape has no editable dimensions.</p>
    return <div className="notice" role="alert"><span>Could not read the geometry: {unrecognised.message}</span><button type="button" className="btn-q" onClick={retryRecognition}>Retry</button></div>
  }
  const { window: w, wall, plane: { unit } } = selected
  const fields: [string, string, number][] = w ?
    [['Offset','offsetAlongWall',w.offsetAlongWall],['Sill height','sillHeight',w.sillHeight],['Width','width',w.width],['Height','height',w.height]] :
    [['Length','length',wall.length],['Thickness','thickness',wall.thickness],['Height','height',wall.height]]
  return <><div role="group" aria-label="Parametric geometry">
    {fields.map(([label, key, value]) => <Field key={key} model={model} label={label} unit={unit} hidden={!all && !matches(label)} fieldKey={`${expressID}:geometry.${key}`}
      value={{ kind:'real64', value }} onApply={async text => {
        const n = Number(text)
        if (!Number.isFinite(n) || !text.trim() || n < 0 || (!['offsetAlongWall','sillHeight'].includes(key) && !n)) throw new Error('Enter a valid dimension.')
        const currentWall = key === 'length' && BigInt(model.revision ?? 0) !== wall.revision
          ? (await recognize(model, expressID))?.wall : wall
        const edit = editStore.getState(), doc = edit.documents[edit.editingId ?? '']
        if (doc?.model !== model || !currentWall || (key === 'length' && currentWall.revision !== BigInt(doc.revision))) return false
        const origin = edit.captureOperation()
        if (!origin) return false
        if (w && 'doorId' in w) return edit.author('Update door', origin, () => model.session.updateHostedDoor({ doorId: w.doorId, [key]: n }, { expectedRevision: origin.revision }))
        if (w) return edit.updateHostedWindow({ windowId: w.windowId, [key]: n }, origin)
        const change = key === 'length' ? { end: wallEnd(currentWall.startLocal, currentWall.endLocal, false, n) } : { [key]: n }
        return edit.updateWall({ wallId: expressID, ...change }, origin)
      }}/> )}
    {w && <div className="gsub" hidden={!all && !matches('Host')}><div className="ln"><span className="k">Host</span><button type="button" className="btn-q link" onClick={() => viewerStore.getState().select(Number(w.wallId))}>{'doorId' in w ? 'Door' : 'Window'} in wall #{String(w.wallId)}</button></div></div>}
  </div>
  {!w && <WallDetailsSection model={model} wallId={expressID} wall={wall} />}</>
}
