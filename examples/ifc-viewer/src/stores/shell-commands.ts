import { IfcError, type IfcWallInput } from '@aectooling/slopifc-wasm'
import type { LoadedIfc } from '../types'
import type { XY } from '../lib/authoring-math'
import { describeEditError } from '../lib/edit-errors'
import { editorQueue } from '../lib/edit-queue'
import type { GablePlan } from '../lib/m2b-geometry'
import type { DetectedRoom, PolygonTool, ShellSettings } from './authoring-store'
import { editStore, type AuthoredSteps, type EditOperation } from './edit-store'

export function commitPolygon(op: EditOperation, tool: PolygonTool, outline: readonly XY[], storeyId: number,
  metresPerUnit: number, settings: ShellSettings, slabId: number | null) {
  const { author } = editStore.getState(), session = op.model.session
  const options = { expectedRevision: op.revision }
  const thickness = settings.thickness / metresPerUnit
  switch (tool) {
    case 'void':
      return slabId === null ? Promise.resolve(false) :
        author('Cut slab void', op, () => session.addSlabVoid({ slabId, voidRing: outline }, options))
    case 'slab':
      return author('Draw slab', op, () => session.createSlab({
        storeyId, outline, thickness, baseZ: -thickness, name: 'Slab',
      }, options), { category: 'IFCSLAB', storeyId })
    case 'room':
      return author('Draw room', op, () => session.createSpace({
        storeyId, outline, height: settings.height / metresPerUnit, name: settings.name, longName: settings.longName,
      }, options), { category: 'IFCSPACE', storeyId })
    case 'roof': {
      const radians = Math.PI / 180, angle = settings.direction * radians
      return author('Draw roof', op, () => session.createRoof({
        storeyId, outline, thickness, eaveZ: settings.eaveZ / metresPerUnit, pitchRadians: settings.pitch * radians,
        slopeDirection: [Math.cos(angle), Math.sin(angle)], name: 'Roof',
      }, options), { category: 'IFCROOF', storeyId })
    }
  }
}

export function commitCurtainWall(op: EditOperation, storeyId: number, start: XY, end: XY,
  metresPerUnit: number, settings: ShellSettings) {
  return editStore.getState().author('Draw curtain wall', op, () => op.model.session.createCurtainWall({
    name: 'Curtain wall', storeyId, start, end, baseZ: 0,
    columns: settings.columns, rows: settings.rows, height: settings.height / metresPerUnit,
    mullionWidth: settings.mullionWidth / metresPerUnit, mullionDepth: settings.mullionDepth / metresPerUnit,
    transomHeight: settings.transomHeight / metresPerUnit, panelThickness: settings.panelThickness / metresPerUnit,
  }, { expectedRevision: op.revision }), { category: 'IFCCURTAINWALL', storeyId })
}

/** Capture an operation for a form or button bound to `revision`, then queue
 * one authored history step. Returns false if the model moved on first. */
export function authorAt(model: LoadedIfc, revision: bigint | number, label: string,
  mutate: (op: EditOperation) => ReturnType<Parameters<ReturnType<typeof editStore.getState>['author']>[2]>) {
  const edit = editStore.getState(), op = edit.captureOperation()
  if (!op) return Promise.resolve(false)
  if (op.model !== model || BigInt(op.revision) !== BigInt(revision)) { edit.cancelOperation(op); return Promise.resolve(false) }
  return editorQueue.enqueue(() => editStore.getState().author(label, op, () => mutate(op)))
}

/** Refusals that are about one wall's shape, as returned by recognizeWall. */
export const WALL_SHAPE_REFUSALS: ReadonlySet<string> = new Set(['not_a_wall', 'mesh_host', 'clipped_solid', 'mapped_representation',
  'non_rectangular_profile', 'non_vertical_extrusion', 'unsupported_placement'])
/** Per-wall refusals of joinWalls (M2b, #492). */
export const JOIN_REFUSALS: ReadonlySet<string> = new Set([...WALL_SHAPE_REFUSALS, 'same_wall_join', 'cross_storey_join', 'disjoint_wall_elevation',
  'parallel_or_collinear_walls', 'acute_wall_join', 'walls_do_not_meet', 'ambiguous_wall_junction', 'invalid_join_geometry', 'join_clips_opening', 'join_collapses_wall'])
/** Per-wall refusals of clipWallToRoof (M2b, #492). */
export const CLIP_REFUSALS: ReadonlySet<string> = new Set([...WALL_SHAPE_REFUSALS, 'wall_outside_roof_footprint', 'wall_below_roof',
  'clip_erases_wall', 'opening_intersects_roof_clip'])
/** Only the listed codes are about one wall; everything else (resource limits,
 * session state, generic invalid arguments) stops the run. */
export const isRefusal = (error: unknown, codes: ReadonlySet<string>): error is IfcError => error instanceof IfcError && codes.has(error.code ?? '')
export type Refused = { id: number; reason: string }

/** Run one command per id as a single undo step, each against the previous
 * revision. Listed refusals change nothing and are skipped. Any other error
 * stops the run: it is rethrown if nothing committed, otherwise reported in `stopped`. */
export async function eachCommand(start: bigint | number, ids: readonly number[], refusals: ReadonlySet<string>,
  command: (id: number, revision: bigint | number) => Promise<{ revision: bigint }>) {
  let revision: bigint | number = start, steps = 0, last: { revision: bigint; id: bigint } | undefined, firstRefusal: unknown, stopped: string | undefined
  const refused: Refused[] = []
  for (const id of ids) {
    try {
      revision = (await command(id, revision)).revision
      last = { revision, id: BigInt(id) }
      steps++
    } catch (error) {
      if (!isRefusal(error, refusals)) {
        if (!last) throw error
        stopped = describeEditError(error)
        break
      }
      firstRefusal ??= error
      refused.push({ id, reason: describeEditError(error) })
    }
  }
  return { last, steps, refused, stopped, firstRefusal }
}

/** Draw one wall-chain segment and join it to the previous segment, and to the
 * first one when the chain closes. The joins share the wall's undo step.
 * Refused or failed joins leave that corner unjoined and are reported in
 * `created.refused`, so the HUD can say which corner and why. */
export function commitChainWall(op: EditOperation, input: IfcWallInput, joinTo: readonly number[], created: { id: number; refused: Refused[]; stopped?: string }) {
  const session = op.model.session
  return editStore.getState().author('Draw wall', op, async (): Promise<AuthoredSteps> => {
    const wall = await session.createWall(input, { expectedRevision: op.revision })
    created.id = Number(wall.wallId)
    // The wall has committed, so even a fatal join error keeps it and its step.
    const joins = await eachCommand(wall.revision, joinTo, JOIN_REFUSALS, (other, expectedRevision) =>
      session.joinWalls({ wallAId: other, wallBId: wall.wallId }, { expectedRevision }))
      .catch(error => ({ last: undefined, steps: 0, refused: [] as Refused[], stopped: describeEditError(error) }))
    created.refused = joins.refused; created.stopped = joins.stopped
    return { result: wall, steps: 1 + joins.steps, revision: joins.last?.revision ?? wall.revision }
  }, { category: 'IFCWALL', storeyId: Number(input.storeyId) })
}

export function commitGableRoof(op: EditOperation, storeyId: number, plan: GablePlan, metresPerUnit: number, settings: ShellSettings) {
  return editStore.getState().author('Draw gable roof', op, () => op.model.session.createGableRoof({
    storeyId, ...plan, eaveZ: settings.eaveZ / metresPerUnit, thickness: settings.thickness / metresPerUnit,
    pitchRadians: settings.gablePitch * Math.PI / 180, name: 'Gable roof',
  }, { expectedRevision: op.revision }), { category: 'IFCROOF', storeyId })
}

export function commitRoom(op: EditOperation, room: DetectedRoom, settings: ShellSettings) {
  return editStore.getState().author('Draw room', op, () => op.model.session.createSpace({
    storeyId: room.storey, outline: room.outline, height: room.recommendedHeight, name: settings.name, longName: settings.longName,
  }, { expectedRevision: op.revision }), { category: 'IFCSPACE', storeyId: room.storey })
}

/** Clip each wall to a roof as one undo step. Throws the first refusal if
 * every wall is refused, so nothing is recorded. */
export type ClipReport = { refused: Refused[]; stopped?: string }
export async function clipWalls(op: EditOperation, roofId: bigint, ids: readonly number[], report: ClipReport): Promise<AuthoredSteps> {
  const done = await eachCommand(op.revision, ids, CLIP_REFUSALS, (wallId, expectedRevision) => op.model.session.clipWallToRoof({ wallId, roofId }, { expectedRevision }))
  report.refused = done.refused; report.stopped = done.stopped
  if (!done.last) throw done.firstRefusal ?? new Error('Choose at least one wall under the roof.')
  return { result: done.last, steps: done.steps, revision: done.last.revision }
}
