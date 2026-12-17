import { IfcEnvironmentError, IfcError, type IfcRecognizedGableRoof } from '@aectooling/slopifc-wasm'
import type { LoadedIfc } from '../types'
import type { Frame, XY } from '../lib/authoring-math'
import { roofCorners, wallsUnder, type WallLine } from '../lib/m2b-geometry'
import type { AuthoredSteps, EditOperation } from './edit-store'
import { clipWalls, type ClipReport } from './shell-commands'

/**
 * Walls under a gable roof, for the gable inspector. The inspector remounts on
 * every revision, so this per-session store shares one read per roof, revision
 * and displayed scene, and keeps the last Clip all report.
 */
export type UnderWall = WallLine & { id: number; clipCount: number }
export type WallsUnder = { walls: UnderWall[]; skipped: number }
type Session = LoadedIfc['session']
const sessions = new WeakMap<Session, { reads: Map<string, { revision: number; instances: LoadedIfc['instances']; read: Promise<WallsUnder> }>; reports: Map<string, { revision: number; text: string }> }>()
const stateFor = (session: Session) => {
  let state = sessions.get(session)
  if (!state) sessions.set(session, state = { reads: new Map(), reports: new Map() })
  return state
}

/** Wall tops this far below the eave still carry the roof (wall plates, ring beams). */
export const EAVE_TOLERANCE_M = .3
const CHUNK = 64
/** Errors about the session rather than one wall: the read fails instead of skipping the wall. */
const SESSION_ERRORS = new Set(['stale_revision', 'closed_model', 'out_of_memory', 'internal_error', 'invalid_state', 'resource_limit'])
const skippable = (error: unknown) => error instanceof IfcError && !(error instanceof IfcEnvironmentError) && !SESSION_ERRORS.has(error.code ?? '')
const roofTop = (roof: IfcRecognizedGableRoof) => roof.eaveZ + roof.span / 2 * Math.tan(roof.pitchRadians)

/** Walls whose mesh reaches the roof's plan rectangle and starts below its ridge.
 * Clipping lowers a wall's mesh top, so the top is checked on the recognized height. */
function candidates(model: LoadedIfc, roof: IfcRecognizedGableRoof, frame: Frame) {
  const eave = roofCorners(roof).map(p => frame.toViewer([p[0], p[1], roof.eaveZ]))
  const ridge = [roof.ridgeStart, roof.ridgeEnd].map(p => frame.toViewer([p[0], p[1], roofTop(roof)]))
  const all = [...eave, ...ridge], xs = all.map(p => p.x), zs = all.map(p => p.z)
  const minX = Math.min(...xs), maxX = Math.max(...xs), minZ = Math.min(...zs), maxZ = Math.max(...zs), topY = Math.max(...all.map(p => p.y))
  return [...new Set(model.instances.filter(i => i.category.startsWith('IFCWALL') && !model.unavailableIDs?.has(i.expressID) &&
    i.maxX >= minX && i.minX <= maxX && i.maxZ >= minZ && i.minZ <= maxZ && i.minElevation <= topY).map(i => i.expressID))]
}

async function read(model: LoadedIfc, roof: IfcRecognizedGableRoof, revision: number, frameFor: (storey: number) => Promise<Frame>): Promise<WallsUnder> {
  const storey = Number(roof.storeyId), frame = await frameFor(storey), options = { expectedRevision: revision }
  const tolerance = EAVE_TOLERANCE_M / frame.m, top = roofTop(roof), ids = candidates(model, roof, frame)
  const lines: (WallLine & { id: number })[] = []
  let skipped = 0
  for (let i = 0; i < ids.length; i += CHUNK) await Promise.all(ids.slice(i, i + CHUNK).map(async id => {
    try {
      const wall = await model.session.recognizeWall(id, options)
      const from = Number(wall.storeyId) === storey ? null : await frameFor(Number(wall.storeyId))
      const move = (p: XY, z: number) => from ? frame.toLocal(from.toViewer([p[0], p[1], z])) : [p[0], p[1], z]
      const start = move(wall.startLocal, wall.baseZ), end = move(wall.endLocal, wall.baseZ), length = Math.hypot(end[0] - start[0], end[1] - start[1])
      // Untrimmed height: a wall clipped to a lower roof still reaches a raised eave.
      if (!(length > 0) || move(wall.startLocal, wall.baseZ + wall.height)[2] < roof.eaveZ - tolerance || start[2] > top) return
      lines.push({ id, startLocal: [start[0], start[1]], xDir: [(end[0] - start[0]) / length, (end[1] - start[1]) / length], length, thickness: wall.thickness })
    } catch (error) {
      // One wall the library cannot edit (a Revit-style body, say) must not hide the rest.
      if (!skippable(error)) throw error
      skipped++
    }
  }))
  const under = wallsUnder(roof, lines.sort((a, b) => a.id - b.id))
  const details = await Promise.all(under.map(async wall => {
    try { return { ...wall, clipCount: (await model.session.recognizeWallDetails(wall.id, options)).clipCount } }
    catch (error) {
      if (!skippable(error)) throw error
      skipped++
    }
  }))
  return { walls: details.filter(wall => wall !== undefined), skipped }
}

/** The walls under `roof` at `revision`. Remounts at the same revision and displayed
 * scene share one read. Candidates come from the scene's instances, so a scene that
 * catches up after the edit (an undo restoring a wall, say) reads again. A failed read is forgotten. */
export function readWallsUnder(model: LoadedIfc, roof: IfcRecognizedGableRoof, revision: number, frameFor: (storey: number) => Promise<Frame>) {
  const reads = stateFor(model.session).reads, key = String(roof.roofId), cached = reads.get(key)
  if (cached?.revision === revision && cached.instances === model.instances) return cached.read
  const entry = { revision, instances: model.instances, read: read(model, roof, revision, frameFor) }
  // Reads of an older scene are never reused; drop them so their instance arrays can be freed.
  for (const [other, old] of reads) if (old.instances !== model.instances) reads.delete(other)
  reads.set(key, entry)
  entry.read.catch(() => { if (reads.get(key) === entry) reads.delete(key) })
  return entry.read
}

/** Clip walls to the roof as one undo step, and keep its report for the
 * inspector that remounts at the new revision. */
export async function clipToRoof(op: EditOperation, roofId: bigint, ids: readonly number[]): Promise<AuthoredSteps> {
  const report: ClipReport = { refused: [] }
  const result = await clipWalls(op, roofId, ids, report)
  stateFor(op.model.session).reports.set(String(roofId), { revision: Number(result.revision),
    text: [...report.refused.map(r => `Skipped #${r.id}: ${r.reason}`), ...(report.stopped ? [`Stopped: ${report.stopped}`] : [])].join(' ') })
  return result
}
export function clipReport(model: LoadedIfc, roofId: bigint, revision: number) {
  const report = sessions.get(model.session)?.reports.get(String(roofId))
  return report?.revision === revision ? report.text : ''
}
