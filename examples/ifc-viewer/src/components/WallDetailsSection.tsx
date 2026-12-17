import { useEffect, useState } from 'react'
import type { IfcRecognizedWall } from '@aectooling/slopifc-wasm'
import type { LoadedIfc } from '../types'
import { describeEditError } from '../lib/edit-errors'
import { classifyJoin, type WallJoin } from '../lib/m2b-geometry'
import { setTool, useAuthoring, type PickTool } from '../stores/authoring-store'
import { useEditStore } from '../stores/edit-store'
import { authorAt } from '../stores/shell-commands'
import { useFind } from '../inspector/inspector-state'

type Details = { revision: number; joins: (Omit<WallJoin, 'at'> & { at: WallJoin['at'] | 'unknown' })[]; clipCount: number }

async function readDetails(model: LoadedIfc, wallId: number, wall: IfcRecognizedWall, revision: number): Promise<Details> {
  const session = model.session, options = { expectedRevision: revision }
  const details = await session.recognizeWallDetails(wallId, options)
  const joins = await Promise.all(details.connectedWallIds.map(async id => {
    const other = await session.recognizeWall(id, options).catch(() => undefined)
    const join = other && classifyJoin(wall, other)
    return { id: Number(id), at: join?.at ?? 'unknown' as const, kind: join?.kind ?? 'T' as const }
  }))
  return { revision, joins, clipCount: details.clipCount }
}

/** M2b wall ends (joins) and top (roof clip) for the selected wall. */
export default function WallDetailsSection({ model, wallId, wall }: { model: LoadedIfc; wallId: number; wall: IfcRecognizedWall }) {
  const revision = model.revision ?? 0
  const [details, setDetails] = useState<Details>()
  const [error, setError] = useState('')
  const busy = useEditStore(s => !!s.busy)
  const matches = useFind(), all = matches('Geometry')
  const picking = useAuthoring(s => s.pickSource === wallId ? s.tool : null)
  useEffect(() => {
    let live = true
    setError('')
    // The inspector recognizes the wall once per revision; wait for its current read.
    if (Number(wall.revision) !== revision) return
    void readDetails(model, wallId, wall, revision).then(value => { if (live) setDetails(value) }, e => { if (live) { setDetails(undefined); setError(describeEditError(e)) } })
    return () => { live = false }
  }, [model, wallId, wall, revision])
  if (error) return <p className="istatus" role="status">{error}</p>
  if (!details || details.revision !== revision) return null
  // A pick is a tool: the context bar names it and Esc leaves it.
  const pick = (tool: PickTool) => setTool(picking === tool ? 'select' : tool, picking === tool ? null : wallId)
  const end = (at: 'start' | 'end') => details.joins.filter(j => j.at === at).map(j => `${j.kind} → #${j.id}`).join(', ') || 'Free'
  const side = details.joins.filter(j => j.at === 'path' || j.at === 'unknown')
  return <>
    <div className="gsub" role="group" aria-label="Wall ends" hidden={!all && !['Ends', 'Join'].some(matches)}>
      <div className="hd"><span className="lbl">Ends</span><span className="lbl">{details.joins.length} {details.joins.length === 1 ? 'join' : 'joins'}</span></div>
      <div className="ln"><span className="k">Start</span><span>{end('start')}</span></div>
      <div className="ln"><span className="k">End</span><span>{end('end')}</span></div>
      {side.length > 0 && <div className="ln"><span className="k">Side</span><span>{side.map(j => `T ← #${j.id}`).join(', ')}</span></div>}
      <div className="acts">
        <button type="button" className="btn-q" aria-pressed={picking === 'join-wall'} disabled={busy} onClick={() => pick('join-wall')}>Join end…</button>
        <button type="button" className="btn-q" disabled={busy || !details.joins.length}
          onClick={() => void authorAt(model, details.revision, 'Unjoin wall', op => model.session.unjoinWall(wallId, { expectedRevision: op.revision }))}>Unjoin</button>
      </div>
    </div>
    <div className="gsub" role="group" aria-label="Wall top" hidden={!all && !['Top', 'Roof', 'Clip'].some(matches)}>
      <div className="hd"><span className="lbl">Top</span></div>
      <div className="ln"><span className="k">Top</span><span>{details.clipCount ? `Roof · ${details.clipCount} ${details.clipCount === 1 ? 'plane' : 'planes'}` : 'Flat'}</span></div>
      <div className="acts">
        <button type="button" className="btn-q" aria-pressed={picking === 'clip-roof'} disabled={busy} onClick={() => pick('clip-roof')}>Clip to roof…</button>
        <button type="button" className="btn-q" disabled={busy || !details.clipCount}
          onClick={() => void authorAt(model, details.revision, 'Unclip wall', op => model.session.unclipWall(wallId, { expectedRevision: op.revision }))}>Unclip</button>
      </div>
    </div>
  </>
}
