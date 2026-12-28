import { IfcError, namedEditError } from '../errors.js'
import { copyArray, editEntityId, type EditValue } from '../abi/edit-values.js'
import { entropyBytes } from './entropy.js'
import { copyMutationOptions, type IfcMutationOptions } from './named-editor.js'
import { parentLocalToProject, type IfcPlacementFrame, type IfcPoint3 } from './coordinates.js'

type ID = bigint | number
type XY = readonly [number, number]
type RGBA = readonly [number, number, number, number]
export interface IfcWallInput {
  storeyId: ID
  start: XY
  end: XY
  baseZ: number
  thickness: number
  height: number
  justification?: 'center' | 'left' | 'right'
  name: string
  bodyRgba?: RGBA
  bodyStyleName?: string
  ownerHistory?: ID
  randomBytes?: Uint8Array
}
export interface IfcHostedWindowInput {
  wallId: ID
  offsetAlongWall: number
  sillHeight: number
  width: number
  height: number
  frameWidth: number
  frameDepth: number
  name: string
  frameRgba?: RGBA
  glassRgba?: RGBA
  randomBytes?: Uint8Array
}
export type IfcWallUpdate = {
  wallId: ID
  /** Keep direct joins where possible, or disconnect them. Omit for the existing bounded rejoin behaviour. */
  joints?: 'keep' | 'part'
} & Partial<Pick<IfcWallInput, 'start' | 'end' | 'baseZ' | 'thickness' | 'height'>>
export type IfcHostedWindowUpdate = { windowId: ID } & Partial<
  Pick<IfcHostedWindowInput, 'offsetAlongWall' | 'sillHeight' | 'width' | 'height'>
>
export interface IfcBimResult {
  revision: bigint
  wallId: bigint
  openingId?: bigint
  windowId?: bigint
}
export interface IfcWallUpdateResult extends IfcBimResult {
  /** Other walls whose geometry changed. */
  changed: bigint[]
  /** Neighbours that could not follow a 'keep' request. */
  leftBehind: bigint[]
  /** All neighbours disconnected from the edited wall, including those left behind. */
  partedFrom: bigint[]
}
export interface IfcAuthoringContext {
  revision: bigint
  containerId: bigint
  project: bigint
  modelContext: bigint
  bodyContext: bigint
  axisContext?: bigint
  placement?: bigint
  world: IfcPlacementFrame
  metresPerUnit: number
  ownerHistory?: bigint
}
export interface IfcRecognizedWall {
  revision: bigint
  length: number
  thickness: number
  height: number
  startLocal: XY
  endLocal: XY
  baseZ: number
  storeyId: bigint
  localOrigin: IfcPoint3
  xDir: IfcPoint3
  openingIds: bigint[]
  sharedRepresentation: boolean
  sharedPlacement: boolean
}
export interface IfcRecognizedWindow {
  revision: bigint
  windowId: bigint
  openingId: bigint
  wallId: bigint
  offsetAlongWall: number
  sillHeight: number
  width: number
  height: number
  sharedRepresentation: boolean
  sharedPlacement: boolean
}
export interface IfcGridAxisInput {
  tag: string
  start: XY
  end: XY
}
export interface IfcGridAxisUpdate extends IfcGridAxisInput {
  axisId?: ID
}
export interface IfcRecognizedGridAxis {
  axisId: bigint
  tag: string | undefined
  start: XY
  end: XY
}
export interface IfcSingleId {
  revision: bigint
  id: bigint
}
export interface IfcGridIds {
  revision: bigint
  gridId: bigint
  uAxisIds: bigint[]
  vAxisIds: bigint[]
}
export interface IfcDoorIds {
  revision: bigint
  wallId: bigint
  openingId: bigint
  doorId: bigint
}
export interface IfcCurtainWallIds {
  revision: bigint
  curtainWallId: bigint
  memberIds: bigint[]
  plateIds: bigint[]
}
export interface IfcStoreyInput {
  buildingId: ID
  name: string
  elevation: number
  ownerHistory?: ID
  randomBytes?: Uint8Array
}
export interface IfcStoreyUpdate {
  storeyId: ID
  elevation?: number
  name?: string
}
export interface IfcMoveToStoreyInput {
  ids: readonly ID[]
  storeyId: ID
  /** Preserve world placement (default) or height above the source storey. */
  keep?: 'place' | 'height'
  /** Exactly 16 bytes for a possible new containment GlobalId. */
  randomBytes?: Uint8Array
}
export interface IfcMoveToStoreyResult {
  revision: bigint
  /** Requested roots in input order, excluding implicit dependents. */
  ids: bigint[]
}
export type IfcAssignmentResult = IfcMoveToStoreyResult
export interface IfcSetContainerInput {
  ids: readonly ID[]
  containerId: ID
  randomBytes?: Uint8Array
}
export interface IfcSetTypeInput {
  ids: readonly ID[]
  typeId: ID
  randomBytes?: Uint8Array
}
export interface IfcSetMaterialInput {
  ids: readonly ID[]
  materialId: ID
  randomBytes?: Uint8Array
}
export interface IfcMoveElementsInput {
  /** Distinct element roots. Their owned dependents follow automatically. */
  ids: readonly ID[]
  /** World displacement [dx, dy, dz] in project length units. */
  by: IfcPoint3
}
export interface IfcPartedJoint {
  /** Express ID of the deleted IfcRelConnectsPathElements. */
  relationId: bigint
  movedId: bigint
  outsideId: bigint
}
export interface IfcMoveElementsResult {
  revision: bigint
  /** Requested roots in input order, excluding implicit dependents. */
  ids: bigint[]
  /** One entry per removed boundary joint, ordered by relationId. */
  parted: IfcPartedJoint[]
}
export interface IfcGridInput {
  containerId: ID
  name: string
  elevation?: number
  uAxes: readonly IfcGridAxisInput[]
  vAxes: readonly IfcGridAxisInput[]
  ownerHistory?: ID
  randomBytes?: Uint8Array
}
export interface IfcGridUpdate {
  gridId: ID
  name?: string
  elevation?: number
  uAxes?: readonly IfcGridAxisUpdate[]
  vAxes?: readonly IfcGridAxisUpdate[]
}
export interface IfcSlabInput {
  storeyId: ID
  outline: readonly XY[]
  voids?: readonly (readonly XY[])[]
  baseZ: number
  thickness: number
  predefinedType?: 'FLOOR' | 'ROOF' | 'LANDING' | 'BASESLAB' | 'NOTDEFINED'
  name: string
  bodyRgba?: RGBA
  bodyStyleName?: string
  ownerHistory?: ID
  randomBytes?: Uint8Array
}
export interface IfcSlabUpdate {
  slabId: ID
  outline?: readonly XY[]
  voids?: readonly (readonly XY[])[]
  baseZ?: number
  thickness?: number
  name?: string
}
export interface IfcSlabVoidInput {
  slabId: ID
  voidRing: readonly XY[]
}
export interface IfcHostedDoorInput {
  wallId: ID
  offsetAlongWall: number
  sillHeight?: number
  width: number
  height: number
  frameWidth: number
  frameDepth: number
  name: string
  frameRgba?: RGBA
  panelRgba?: RGBA
  randomBytes?: Uint8Array
}
export interface IfcHostedDoorUpdate {
  doorId: ID
  offsetAlongWall?: number
  sillHeight?: number
  width?: number
  height?: number
}
export interface IfcSpaceInput {
  storeyId: ID
  outline: readonly XY[]
  baseZ?: number
  height: number
  name: string
  longName?: string
  bodyRgba?: RGBA
  bodyStyleName?: string
  ownerHistory?: ID
  randomBytes?: Uint8Array
}
export interface IfcSpaceUpdate {
  spaceId: ID
  outline?: readonly XY[]
  baseZ?: number
  height?: number
  name?: string
  longName?: string
}
export interface IfcRoofInput {
  storeyId: ID
  outline: readonly XY[]
  eaveZ: number
  thickness: number
  pitchRadians?: number
  slopeDirection?: XY
  name: string
  bodyRgba?: RGBA
  bodyStyleName?: string
  ownerHistory?: ID
  randomBytes?: Uint8Array
}
export interface IfcRoofUpdate {
  roofId: ID
  outline?: readonly XY[]
  eaveZ?: number
  thickness?: number
  pitchRadians?: number
  slopeDirection?: XY
  name?: string
}
/** Use 1 to 64 columns and 1 to 32 rows. Leave positive bay widths and heights
 * after subtracting (columns + 1) mullions and (rows + 1) transoms. */
export interface IfcCurtainWallInput {
  storeyId: ID
  start: XY
  end: XY
  baseZ: number
  height: number
  columns: number
  rows: number
  mullionWidth: number
  mullionDepth: number
  transomHeight: number
  panelThickness: number
  name: string
  frameRgba?: RGBA
  glassRgba?: RGBA
  ownerHistory?: ID
  randomBytes?: Uint8Array
}
/** The combined input and existing wall must have 1 to 64 columns and 1 to 32 rows. */
export interface IfcCurtainWallUpdate {
  curtainWallId: ID
  start?: XY
  end?: XY
  baseZ?: number
  height?: number
  columns?: number
  rows?: number
  mullionWidth?: number
  mullionDepth?: number
  transomHeight?: number
  panelThickness?: number
  name?: string
  randomBytes?: Uint8Array
}
export interface IfcRecognizedStorey {
  revision: bigint
  storeyId: bigint
  buildingId: bigint
  name: string | undefined
  elevation: number
  sharedPlacement: boolean
}
export interface IfcRecognizedGrid {
  revision: bigint
  gridId: bigint
  containerId: bigint
  name: string | undefined
  elevation: number
  uAxes: IfcRecognizedGridAxis[]
  vAxes: IfcRecognizedGridAxis[]
  sharedPlacement: boolean
}
export interface IfcRecognizedSlab {
  revision: bigint
  slabId: bigint
  storeyId: bigint
  baseZ: number
  thickness: number
  outline: readonly XY[]
  voids: readonly (readonly XY[])[]
  sharedRepresentation: boolean
  sharedPlacement: boolean
}
export interface IfcRecognizedDoor {
  revision: bigint
  doorId: bigint
  openingId: bigint
  wallId: bigint
  offsetAlongWall: number
  sillHeight: number
  width: number
  height: number
  sharedRepresentation: boolean
  sharedPlacement: boolean
}
export interface IfcRecognizedSpace {
  revision: bigint
  spaceId: bigint
  storeyId: bigint
  name: string | undefined
  longName: string | undefined
  baseZ: number
  height: number
  outline: readonly XY[]
  sharedRepresentation: boolean
  sharedPlacement: boolean
}
export interface IfcRecognizedRoof {
  revision: bigint
  roofId: bigint
  storeyId: bigint
  eaveZ: number
  thickness: number
  pitchRadians: number
  slopeDirection: XY
  outline: readonly XY[]
  sharedRepresentation: boolean
  sharedPlacement: boolean
}
export interface IfcRecognizedCurtainWall {
  revision: bigint
  curtainWallId: bigint
  storeyId: bigint
  startLocal: XY
  endLocal: XY
  baseZ: number
  length: number
  height: number
  columns: number
  rows: number
  mullionWidth: number
  mullionDepth: number
  transomHeight: number
  panelThickness: number
  memberIds: bigint[]
  plateIds: bigint[]
  sharedPlacement: boolean
}

export interface IfcWallJoinInput {
  wallAId: ID
  wallBId: ID
  mode?: 'auto' | 'l_miter' | 'l_butt' | 't_butt'
  maxExtension?: number
  minAngleRadians?: number
  ownerHistory?: ID
  randomBytes?: Uint8Array
}
export interface IfcWallJoinIds {
  revision: bigint
  wallAId: bigint
  wallBId: bigint
  connectionId: bigint
}
export interface IfcGableRoofInput
  extends Pick<
    IfcRoofInput,
    'storeyId' | 'name' | 'ownerHistory' | 'randomBytes' | 'bodyRgba' | 'bodyStyleName' | 'thickness' | 'eaveZ'
  > {
  ridgeStart: XY
  ridgeEnd: XY
  span: number
  pitchRadians: number
}
export type IfcGableRoofUpdate = { roofId: ID } & Partial<
  Omit<IfcGableRoofInput, 'storeyId' | 'ownerHistory' | 'randomBytes' | 'bodyRgba' | 'bodyStyleName'>
>
export interface IfcGableRoofIds {
  revision: bigint
  roofId: bigint
  slab1Id: bigint
  slab2Id: bigint
}
export interface IfcWallDetails {
  revision: bigint
  wallId: bigint
  startSkew: number
  endSkew: number
  safeStartX: number
  safeEndX: number
  clipCount: number
  connectedWallIds: bigint[]
}
export interface IfcRecognizedGableRoof
  extends Pick<IfcGableRoofInput, 'ridgeStart' | 'ridgeEnd' | 'span' | 'eaveZ' | 'thickness' | 'pitchRadians'> {
  revision: bigint
  roofId: bigint
  storeyId: bigint
  /** Highest nominal upper ridge Z in engineering coordinates (project units). Omitted if the storey context cannot be resolved. */
  ridgeZ?: number
  slabIds: [bigint, bigint]
  sharedPlacement: boolean
}
export interface IfcRoomDetectInput {
  storeyId: ID
  point: XY
  snapTolerance?: number
  includeCurtainWalls?: boolean
  extraLines?: readonly (readonly [XY, XY])[]
}
export interface IfcDetectedRoomBoundary {
  revision: bigint
  storeyId: bigint
  outline: XY[]
  area: number
  wallIds: bigint[]
  recommendedHeight: number
}

export interface IfcBimEditor {
  joinWalls(input: IfcWallJoinInput, options?: IfcMutationOptions): IfcWallJoinIds
  unjoinWall(wallId: ID, options?: IfcMutationOptions): IfcSingleId
  createGableRoof(input: IfcGableRoofInput, options?: IfcMutationOptions): IfcGableRoofIds
  updateGableRoof(input: IfcGableRoofUpdate, options?: IfcMutationOptions): IfcGableRoofIds
  clipWallToRoof(input: { wallId: ID; roofId: ID }, options?: IfcMutationOptions): IfcSingleId
  unclipWall(wallId: ID, options?: IfcMutationOptions): IfcSingleId
  recognizeWallDetails(wallId: ID, options?: IfcMutationOptions): IfcWallDetails
  recognizeGableRoof(id: ID, options?: IfcMutationOptions): IfcRecognizedGableRoof
  detectRoomBoundary(input: IfcRoomDetectInput, options?: IfcMutationOptions): IfcDetectedRoomBoundary
  createStorey(input: IfcStoreyInput, options?: IfcMutationOptions): IfcSingleId
  updateStorey(input: IfcStoreyUpdate, options?: IfcMutationOptions): IfcSingleId
  /** Assign elements to a spatial container, preserving world placement. */
  setContainer(input: IfcSetContainerInput, options?: IfcMutationOptions): IfcAssignmentResult
  /** Assign a matching type and refresh mapped shapes in the same revision. */
  setType(input: IfcSetTypeInput, options?: IfcMutationOptions): IfcAssignmentResult
  /** Replace direct material associations without editing inherited materials. */
  setMaterial(input: IfcSetMaterialInput, options?: IfcMutationOptions): IfcAssignmentResult
  moveToStorey(input: IfcMoveToStoreyInput, options?: IfcMutationOptions): IfcMoveToStoreyResult
  /** Translate rigidly, preserving internal joints and both cuts at each parted boundary. */
  moveElements(input: IfcMoveElementsInput, options?: IfcMutationOptions): IfcMoveElementsResult
  createGrid(input: IfcGridInput, options?: IfcMutationOptions): IfcGridIds
  updateGrid(input: IfcGridUpdate, options?: IfcMutationOptions): IfcGridIds
  createSlab(input: IfcSlabInput, options?: IfcMutationOptions): IfcSingleId
  updateSlab(input: IfcSlabUpdate, options?: IfcMutationOptions): IfcSingleId
  addSlabVoid(input: IfcSlabVoidInput, options?: IfcMutationOptions): IfcSingleId
  placeHostedDoor(input: IfcHostedDoorInput, options?: IfcMutationOptions): IfcDoorIds
  updateHostedDoor(input: IfcHostedDoorUpdate, options?: IfcMutationOptions): IfcDoorIds
  createSpace(input: IfcSpaceInput, options?: IfcMutationOptions): IfcSingleId
  updateSpace(input: IfcSpaceUpdate, options?: IfcMutationOptions): IfcSingleId
  createRoof(input: IfcRoofInput, options?: IfcMutationOptions): IfcSingleId
  updateRoof(input: IfcRoofUpdate, options?: IfcMutationOptions): IfcSingleId
  createCurtainWall(input: IfcCurtainWallInput, options?: IfcMutationOptions): IfcCurtainWallIds
  updateCurtainWall(input: IfcCurtainWallUpdate, options?: IfcMutationOptions): IfcCurtainWallIds
  recognizeStorey(id: ID, options?: IfcMutationOptions): IfcRecognizedStorey
  recognizeGrid(id: ID, options?: IfcMutationOptions): IfcRecognizedGrid
  recognizeSlab(id: ID, options?: IfcMutationOptions): IfcRecognizedSlab
  recognizeHostedDoor(id: ID, options?: IfcMutationOptions): IfcRecognizedDoor
  recognizeSpace(id: ID, options?: IfcMutationOptions): IfcRecognizedSpace
  recognizeRoof(id: ID, options?: IfcMutationOptions): IfcRecognizedRoof
  recognizeCurtainWall(id: ID, options?: IfcMutationOptions): IfcRecognizedCurtainWall
  resolveAuthoringContext(containerId: ID, options?: IfcMutationOptions): IfcAuthoringContext
  recognizeWall(wallId: ID, options?: IfcMutationOptions): IfcRecognizedWall
  recognizeHostedWindow(windowId: ID, options?: IfcMutationOptions): IfcRecognizedWindow
  createWall(input: IfcWallInput, options?: IfcMutationOptions): IfcBimResult
  placeHostedWindow(input: IfcHostedWindowInput, options?: IfcMutationOptions): IfcBimResult
  updateWall(input: IfcWallUpdate, options?: IfcMutationOptions): IfcWallUpdateResult
  updateHostedWindow(input: IfcHostedWindowUpdate, options?: IfcMutationOptions): IfcBimResult
}

const contextErrors = new Set<IfcError['code']>([
  'invalid_container', 'missing_parent', 'ambiguous_parent', 'cyclic_aggregation', 'unsupported_placement',
  'missing_model_context', 'ambiguous_model_context', 'missing_body_context', 'ambiguous_body_context',
  'ambiguous_axis_context', 'unresolved_length_unit', 'ambiguous_length_unit', 'owner_history_required', 'invalid_owner_history',
])
const omitted: EditValue = { kind: 'omitted' }
// No BIM field accepts a derived value. Use this wire tag for malformed
// inputs so the schema reports the field and expected type. Only undefined
// may select an optional field's default.
const invalid: EditValue = { kind: 'derived' }
function id(v: ID | undefined, path?: string): EditValue {
  if (v === undefined) return omitted
  if (path && typeof v !== 'number' && typeof v !== 'bigint')
    namedEditError('invalid_entity_id', `${path}: expected a positive entity ID`, {}, 'Use a safe integer or bigint.')
  return { kind: 'ref', expressID: editEntityId(v) }
}
function num(v: number | undefined): EditValue {
  if (v === undefined) return omitted
  return Number.isFinite(v) ? { kind: 'real64', value: v } : invalid
}
function enumeration(value?: string): EditValue {
  if (value === undefined) return omitted
  // The generic Value codec rejects invalid identifiers before BIM decoding.
  return typeof value === 'string' && /^[a-z][a-z0-9_]*$/i.test(value) ? { kind: 'enumeration', value } : invalid
}
const tuple = (values: readonly EditValue[]): EditValue => ({ kind: 'list', values })
function list<T>(values: readonly T[] | undefined, encode: (item: T) => EditValue): EditValue {
  if (values === undefined) return omitted
  return Array.isArray(values) ? tuple(copyArray(values, encode)) : invalid
}
const vec = (v?: readonly number[]) => list(v, num)
const name = (value: string | undefined): EditValue => (value === undefined ? omitted : { kind: 'string', value })
const request = (op: number, payload: EditValue) => tuple([{ kind: 'integer', value: BigInt(op) }, payload])

type Call = (
  command: boolean,
  payload: () => EditValue,
  options?: IfcMutationOptions,
) => { revision: bigint; fields: unknown[] }
type Reply = ReturnType<Call>
type AxisTuple = [bigint, string | undefined, XY, XY]
const gridAxis = ([axisId, tag, start, end]: AxisTuple): IfcRecognizedGridAxis => ({ axisId, tag, start, end })
function integer(command: string, field: 'columns' | 'rows', n?: number): EditValue {
  if (n === undefined) return omitted
  if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) {
    namedEditError(
      'invalid_dimensions',
      `${command}.${field}: expected an integer from 1 to ${field === 'columns' ? 64 : 32}`,
      {},
      'Supply positive integer columns and rows.',
    )
  }
  return { kind: 'integer', value: BigInt(n) }
}
const ring = (points?: readonly XY[]) => list(points, vec)
const holes = (rings?: readonly (readonly XY[])[]) => list(rings, ring)
const axisInputs = (axes: readonly IfcGridAxisInput[]) =>
  list(axes, (a) => a == null ? invalid : tuple([name(a.tag), vec(a.start), vec(a.end)]))
const axisUpdates = (axes?: readonly IfcGridAxisUpdate[]) =>
  list(axes, (a) => a == null ? invalid : tuple([id(a.axisId), name(a.tag), vec(a.start), vec(a.end)]))
function singleId({ revision, fields }: Reply): IfcSingleId {
  return { revision, id: fields[0] as bigint }
}
function gridIds({ revision, fields }: Reply): IfcGridIds {
  const [gridId, uAxisIds, vAxisIds] = fields as [bigint, bigint[], bigint[]]
  return { revision, gridId, uAxisIds, vAxisIds }
}
function curtainIds({ revision, fields }: Reply): IfcCurtainWallIds {
  const [curtainWallId, memberIds, plateIds] = fields as [bigint, bigint[], bigint[]]
  return { revision, curtainWallId, memberIds, plateIds }
}
function gableIds({ revision, fields }: Reply): IfcGableRoofIds {
  const [roofId, slab1Id, slab2Id] = fields as [bigint, bigint, bigint]
  return { revision, roofId, slab1Id, slab2Id }
}
function doorIds({ revision, fields }: Reply): IfcDoorIds {
  const [wallId, openingId, doorId] = fields as [bigint, bigint, bigint]
  return { revision, wallId, openingId, doorId }
}
function curtainEntropy(cols: number, rows: number) {
  return Number.isInteger(cols) && cols >= 1 && cols <= 64 && Number.isInteger(rows) && rows >= 1 && rows <= 32
    ? 16 * (4 + cols * (2 * rows + 2))
    : 0
}
export function bimEditor(call: Call, entropy: (n: number, bytes?: Uint8Array) => Uint8Array): IfcBimEditor {
  const binary = (bytes: Uint8Array): EditValue => ({ kind: 'binary', bytes, bitLength: BigInt(bytes.length * 8) })
  const random = (n: number, bytes?: Uint8Array) => binary(entropy(n, bytes))
  function assign(op: number, ids: readonly ID[], target: ID, bytes?: Uint8Array, options?: IfcMutationOptions) {
    const { revision, fields } = call(
      true,
      () => request(op, tuple([list(ids, value => id(value)), id(target), binary(entropyBytes(16, bytes))])),
      copyMutationOptions(options),
    )
    return { revision, ids: fields[0] as bigint[] }
  }
  function command(op: number, args: () => EditValue[], options?: IfcMutationOptions): IfcBimResult {
    const { revision, fields } = call(true, () => request(op, tuple(args())), options)
    const [wallId, openingId, windowId] = fields as [bigint, bigint | undefined, bigint | undefined]
    return { revision, wallId, ...(openingId && { openingId }), ...(windowId && { windowId }) }
  }
  function resolveAuthoringContext(container: ID, options?: IfcMutationOptions): IfcAuthoringContext {
    const { revision, fields } = call(false, () => request(1, id(container)), options)
    const [containerId, project, modelContext, bodyContext, axisContext, placement, [axes, origin], metresPerUnit, ownerHistory] =
      fields as [
        bigint, bigint, bigint, bigint, bigint | undefined, bigint | undefined,
        [IfcPlacementFrame['axes'], IfcPoint3], number, bigint | undefined,
      ]
    return {
      revision,
      containerId,
      project,
      modelContext,
      bodyContext,
      ...(axisContext && { axisContext }),
      ...(placement && { placement }),
      world: { axes, origin },
      metresPerUnit,
      ...(ownerHistory && { ownerHistory }),
    }
  }
  return {
    joinWalls(i, options) {
      const { revision, fields } = call(
        true,
        () =>
          request(
            20,
            tuple([
              id(i.wallAId),
              id(i.wallBId),
              enumeration(i.mode),
              num(i.maxExtension),
              num(i.minAngleRadians),
              id(i.ownerHistory),
              random(16, i.randomBytes),
            ]),
          ),
        copyMutationOptions(options),
      )
      const [wallAId, wallBId, connectionId] = fields as [bigint, bigint, bigint]
      return { revision, wallAId, wallBId, connectionId }
    },
    unjoinWall(target, options) {
      return singleId(call(true, () => request(21, id(target)), options))
    },
    createGableRoof(i, options) {
      return gableIds(
        call(
          true,
          () =>
            request(
              22,
              tuple([
                id(i.storeyId),
                vec(i.ridgeStart),
                vec(i.ridgeEnd),
                num(i.span),
                num(i.eaveZ),
                num(i.thickness),
                num(i.pitchRadians),
                name(i.name),
                vec(i.bodyRgba),
                id(i.ownerHistory),
                random(80, i.randomBytes),
                ...(i.bodyStyleName === undefined ? [] : [name(i.bodyStyleName)]),
              ]),
            ),
          copyMutationOptions(options),
        ),
      )
    },
    updateGableRoof(i, options) {
      return gableIds(
        call(
          true,
          () =>
            request(
              23,
              tuple([
                id(i.roofId),
                vec(i.ridgeStart),
                vec(i.ridgeEnd),
                num(i.span),
                num(i.eaveZ),
                num(i.thickness),
                num(i.pitchRadians),
                name(i.name),
              ]),
            ),
          copyMutationOptions(options),
        ),
      )
    },
    clipWallToRoof(i, options) {
      return singleId(call(true, () => request(24, tuple([id(i.wallId), id(i.roofId)])), copyMutationOptions(options)))
    },
    unclipWall(target, options) {
      return singleId(call(true, () => request(25, id(target)), options))
    },
    recognizeWallDetails(target, options) {
      const { revision, fields } = call(false, () => request(11, id(target)), options)
      const [wallId, startSkew, endSkew, safeStartX, safeEndX, clipCount, connectedWallIds] = fields as [
        bigint,
        number,
        number,
        number,
        number,
        number,
        bigint[],
      ]
      return { revision, wallId, startSkew, endSkew, safeStartX, safeEndX, clipCount, connectedWallIds }
    },
    recognizeGableRoof(target, options) {
      const { revision, fields } = call(false, () => request(12, id(target)), options)
      const [roofId, storeyId, ridgeStart, ridgeEnd, span, eaveZ, thickness, pitchRadians, slabIds, sharedPlacement] =
        fields as [bigint, bigint, XY, XY, number, number, number, number, [bigint, bigint], boolean]
      const roof: IfcRecognizedGableRoof = {
        revision, roofId, storeyId, ridgeStart, ridgeEnd, span, eaveZ, thickness, pitchRadians, slabIds, sharedPlacement,
      }
      let world: IfcPlacementFrame
      try {
        world = resolveAuthoringContext(storeyId, { expectedRevision: revision }).world
      } catch (error) {
        if (!(error instanceof IfcError) || !contextErrors.has(error.code)) throw error
        return roof
      }
      const z = eaveZ + (span / 2) * Math.tan(pitchRadians) + thickness / Math.cos(pitchRadians)
      const height = (point: XY) => parentLocalToProject([...point, z], world)[2]
      roof.ridgeZ = Math.max(height(ridgeStart), height(ridgeEnd))
      return roof
    },
    detectRoomBoundary(i, options) {
      const { revision, fields } = call(
        false,
        () =>
          request(
            13,
            tuple([
              id(i.storeyId),
              vec(i.point),
              num(i.snapTolerance),
              i.includeCurtainWalls === undefined ? omitted : { kind: 'boolean', value: i.includeCurtainWalls },
              holes(i.extraLines),
            ]),
          ),
        copyMutationOptions(options),
      )
      const [storeyId, outline, area, wallIds, recommendedHeight] = fields as [bigint, XY[], number, bigint[], number]
      return { revision, storeyId, outline, area, wallIds, recommendedHeight }
    },
    createStorey(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(
        call(
          true,
          () =>
            request(
              5,
              tuple([id(i.buildingId), name(i.name), num(i.elevation), id(i.ownerHistory), random(32, i.randomBytes)]),
            ),
          settings,
        ),
      )
    },
    updateStorey(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(call(true, () => request(6, tuple([id(i.storeyId), num(i.elevation), name(i.name)])), settings))
    },
    moveToStorey(i, options) {
      const { revision, fields } = call(
        true,
        () =>
          request(
            26,
            tuple([
              list(i.ids, value => id(value, 'moveToStorey.ids')),
              id(i.storeyId, 'moveToStorey.storeyId'),
              enumeration(i.keep),
              binary(entropyBytes(16, i.randomBytes)),
            ]),
          ),
        copyMutationOptions(options),
      )
      return { revision, ids: fields[0] as bigint[] }
    },
    setContainer(i, options) {
      return assign(28, i.ids, i.containerId, i.randomBytes, options)
    },
    setType(i, options) {
      return assign(29, i.ids, i.typeId, i.randomBytes, options)
    },
    setMaterial(i, options) {
      return assign(30, i.ids, i.materialId, i.randomBytes, options)
    },
    moveElements(i, options) {
      const { revision, fields } = call(
        true,
        () => request(27, tuple([list(i?.ids, value => id(value, 'moveElements.ids')), vec(i?.by)])),
        copyMutationOptions(options),
      )
      const [ids, joints] = fields as [bigint[], [bigint, bigint, bigint][]]
      const parted = joints.map(([relationId, movedId, outsideId]) => ({ relationId, movedId, outsideId }))
      return { revision, ids, parted }
    },
    createGrid(i, options) {
      const settings = copyMutationOptions(options)
      return gridIds(
        call(
          true,
          () =>
            request(
              7,
              tuple([
                id(i.containerId),
                name(i.name),
                num(i.elevation),
                axisInputs(i.uAxes),
                axisInputs(i.vAxes),
                id(i.ownerHistory),
                random(32, i.randomBytes),
              ]),
            ),
          settings,
        ),
      )
    },
    updateGrid(i, options) {
      const settings = copyMutationOptions(options)
      return gridIds(
        call(
          true,
          () =>
            request(
              8,
              tuple([id(i.gridId), name(i.name), num(i.elevation), axisUpdates(i.uAxes), axisUpdates(i.vAxes)]),
            ),
          settings,
        ),
      )
    },
    createSlab(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(
        call(
          true,
          () =>
            request(
              9,
              tuple([
                id(i.storeyId),
                ring(i.outline),
                holes(i.voids),
                num(i.baseZ),
                num(i.thickness),
                enumeration(i.predefinedType),
                name(i.name),
                vec(i.bodyRgba),
                id(i.ownerHistory),
                random(32, i.randomBytes),
                ...(i.bodyStyleName === undefined ? [] : [name(i.bodyStyleName)]),
              ]),
            ),
          settings,
        ),
      )
    },
    updateSlab(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(
        call(
          true,
          () =>
            request(
              10,
              tuple([id(i.slabId), ring(i.outline), holes(i.voids), num(i.baseZ), num(i.thickness), name(i.name)]),
            ),
          settings,
        ),
      )
    },
    addSlabVoid(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(call(true, () => request(11, tuple([id(i.slabId), ring(i.voidRing)])), settings))
    },
    placeHostedDoor(i, options) {
      const settings = copyMutationOptions(options)
      return doorIds(
        call(
          true,
          () =>
            request(
              12,
              tuple([
                id(i.wallId),
                num(i.offsetAlongWall),
                num(i.sillHeight),
                num(i.width),
                num(i.height),
                num(i.frameWidth),
                num(i.frameDepth),
                name(i.name),
                vec(i.frameRgba),
                vec(i.panelRgba),
                random(80, i.randomBytes),
              ]),
            ),
          settings,
        ),
      )
    },
    updateHostedDoor(i, options) {
      const settings = copyMutationOptions(options)
      return doorIds(
        call(
          true,
          () =>
            request(13, tuple([id(i.doorId), num(i.offsetAlongWall), num(i.sillHeight), num(i.width), num(i.height)])),
          settings,
        ),
      )
    },
    createSpace(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(
        call(
          true,
          () =>
            request(
              14,
              tuple([
                id(i.storeyId),
                ring(i.outline),
                num(i.baseZ),
                num(i.height),
                name(i.name),
                name(i.longName),
                vec(i.bodyRgba),
                id(i.ownerHistory),
                random(32, i.randomBytes),
                ...(i.bodyStyleName === undefined ? [] : [name(i.bodyStyleName)]),
              ]),
            ),
          settings,
        ),
      )
    },
    updateSpace(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(
        call(
          true,
          () =>
            request(
              15,
              tuple([id(i.spaceId), ring(i.outline), num(i.baseZ), num(i.height), name(i.name), name(i.longName)]),
            ),
          settings,
        ),
      )
    },
    createRoof(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(
        call(
          true,
          () =>
            request(
              16,
              tuple([
                id(i.storeyId),
                ring(i.outline),
                num(i.eaveZ),
                num(i.thickness),
                num(i.pitchRadians),
                vec(i.slopeDirection),
                name(i.name),
                vec(i.bodyRgba),
                id(i.ownerHistory),
                random(32, i.randomBytes),
                ...(i.bodyStyleName === undefined ? [] : [name(i.bodyStyleName)]),
              ]),
            ),
          settings,
        ),
      )
    },
    updateRoof(i, options) {
      const settings = copyMutationOptions(options)
      return singleId(
        call(
          true,
          () =>
            request(
              17,
              tuple([
                id(i.roofId),
                ring(i.outline),
                num(i.eaveZ),
                num(i.thickness),
                num(i.pitchRadians),
                vec(i.slopeDirection),
                name(i.name),
              ]),
            ),
          settings,
        ),
      )
    },
    createCurtainWall(i, options) {
      const settings = copyMutationOptions(options)
      return curtainIds(
        call(
          true,
          () =>
            request(
              18,
              tuple([
                id(i.storeyId, 'createCurtainWall.storeyId'),
                vec(i.start),
                vec(i.end),
                num(i.baseZ),
                num(i.height),
                integer('createCurtainWall', 'columns', i.columns),
                integer('createCurtainWall', 'rows', i.rows),
                num(i.mullionWidth),
                num(i.mullionDepth),
                num(i.transomHeight),
                num(i.panelThickness),
                name(i.name),
                vec(i.frameRgba),
                vec(i.glassRgba),
                id(i.ownerHistory, 'createCurtainWall.ownerHistory'),
                random(curtainEntropy(i.columns, i.rows), i.randomBytes),
              ]),
            ),
          settings,
        ),
      )
    },
    updateCurtainWall(i, options) {
      const settings = copyMutationOptions(options)
      let fields: EditValue[] | undefined
      let supplied: Uint8Array | undefined
      const send = (required: number) =>
        curtainIds(
          call(
            true,
            () => {
              if (!fields) {
                fields = [
                  id(i.curtainWallId, 'updateCurtainWall.curtainWallId'),
                  vec(i.start),
                  vec(i.end),
                  num(i.baseZ),
                  num(i.height),
                  integer('updateCurtainWall', 'columns', i.columns),
                  integer('updateCurtainWall', 'rows', i.rows),
                  num(i.mullionWidth),
                  num(i.mullionDepth),
                  num(i.transomHeight),
                  num(i.panelThickness),
                  name(i.name),
                ]
                supplied = i.randomBytes
              }
              return request(19, tuple([...fields, random(required, supplied)]))
            },
            settings,
          ),
        )
      try {
        return send(0)
      } catch (error) {
        if (
          supplied !== undefined ||
          !(error instanceof IfcError) ||
          error.code !== 'insufficient_entropy' ||
          error.requiredRandomBytes === undefined
        )
          throw error
        return send(error.requiredRandomBytes)
      }
    },
    recognizeStorey(target, options) {
      const { revision, fields } = call(false, () => request(4, id(target)), options)
      const [storeyId, buildingId, name, elevation, sharedPlacement] = fields as [
        bigint,
        bigint,
        string | undefined,
        number,
        boolean,
      ]
      return { revision, storeyId, buildingId, name, elevation, sharedPlacement }
    },
    recognizeGrid(target, options) {
      const { revision, fields } = call(false, () => request(5, id(target)), options)
      const [gridId, containerId, name, elevation, uAxes, vAxes, sharedPlacement] = fields as [
        bigint,
        bigint,
        string | undefined,
        number,
        AxisTuple[],
        AxisTuple[],
        boolean,
      ]
      return {
        revision,
        gridId,
        containerId,
        name,
        elevation,
        uAxes: uAxes.map(gridAxis),
        vAxes: vAxes.map(gridAxis),
        sharedPlacement,
      }
    },
    recognizeSlab(target, options) {
      const { revision, fields } = call(false, () => request(6, id(target)), options)
      const [slabId, storeyId, baseZ, thickness, outline, voids, sharedRepresentation, sharedPlacement] = fields as [
        bigint,
        bigint,
        number,
        number,
        readonly XY[],
        readonly (readonly XY[])[],
        boolean,
        boolean,
      ]
      return { revision, slabId, storeyId, baseZ, thickness, outline, voids, sharedRepresentation, sharedPlacement }
    },
    recognizeHostedDoor(target, options) {
      const { revision, fields } = call(false, () => request(7, id(target)), options)
      const [
        doorId,
        openingId,
        wallId,
        offsetAlongWall,
        sillHeight,
        width,
        height,
        sharedRepresentation,
        sharedPlacement,
      ] = fields as [bigint, bigint, bigint, number, number, number, number, boolean, boolean]
      return {
        revision,
        doorId,
        openingId,
        wallId,
        offsetAlongWall,
        sillHeight,
        width,
        height,
        sharedRepresentation,
        sharedPlacement,
      }
    },
    recognizeSpace(target, options) {
      const { revision, fields } = call(false, () => request(8, id(target)), options)
      const [spaceId, storeyId, name, longName, baseZ, height, outline, sharedRepresentation, sharedPlacement] =
        fields as [
          bigint,
          bigint,
          string | undefined,
          string | undefined,
          number,
          number,
          readonly XY[],
          boolean,
          boolean,
        ]
      return {
        revision,
        spaceId,
        storeyId,
        name,
        longName,
        baseZ,
        height,
        outline,
        sharedRepresentation,
        sharedPlacement,
      }
    },
    recognizeRoof(target, options) {
      const { revision, fields } = call(false, () => request(9, id(target)), options)
      const [
        roofId,
        storeyId,
        eaveZ,
        thickness,
        pitchRadians,
        slopeDirection,
        outline,
        sharedRepresentation,
        sharedPlacement,
      ] = fields as [bigint, bigint, number, number, number, XY, readonly XY[], boolean, boolean]
      return {
        revision,
        roofId,
        storeyId,
        eaveZ,
        thickness,
        pitchRadians,
        slopeDirection,
        outline,
        sharedRepresentation,
        sharedPlacement,
      }
    },
    recognizeCurtainWall(target, options) {
      const { revision, fields } = call(false, () => request(10, id(target)), options)
      const [
        curtainWallId,
        storeyId,
        startLocal,
        endLocal,
        baseZ,
        length,
        height,
        columns,
        rows,
        mullionWidth,
        mullionDepth,
        transomHeight,
        panelThickness,
        memberIds,
        plateIds,
        sharedPlacement,
      ] = fields as [
        bigint,
        bigint,
        XY,
        XY,
        number,
        number,
        number,
        number,
        number,
        number,
        number,
        number,
        number,
        bigint[],
        bigint[],
        boolean,
      ]
      return {
        revision,
        curtainWallId,
        storeyId,
        startLocal,
        endLocal,
        baseZ,
        length,
        height,
        columns,
        rows,
        mullionWidth,
        mullionDepth,
        transomHeight,
        panelThickness,
        memberIds,
        plateIds,
        sharedPlacement,
      }
    },
    resolveAuthoringContext,
    recognizeWall(wall, options) {
      const { revision, fields } = call(false, () => request(2, id(wall)), options)
      const [
        length,
        thickness,
        height,
        startLocal,
        endLocal,
        baseZ,
        storeyId,
        localOrigin,
        xDir,
        openingIds,
        sharedRepresentation,
        sharedPlacement,
      ] = fields as [number, number, number, XY, XY, number, bigint, IfcPoint3, IfcPoint3, bigint[], boolean, boolean]
      return {
        revision,
        length,
        thickness,
        height,
        startLocal,
        endLocal,
        baseZ,
        storeyId,
        localOrigin,
        xDir,
        openingIds,
        sharedRepresentation,
        sharedPlacement,
      }
    },
    recognizeHostedWindow(window, options) {
      const { revision, fields } = call(false, () => request(3, id(window)), options)
      const [
        windowId,
        openingId,
        wallId,
        offsetAlongWall,
        sillHeight,
        width,
        height,
        sharedRepresentation,
        sharedPlacement,
      ] = fields as [bigint, bigint, bigint, number, number, number, number, boolean, boolean]
      return {
        revision,
        windowId,
        openingId,
        wallId,
        offsetAlongWall,
        sillHeight,
        width,
        height,
        sharedRepresentation,
        sharedPlacement,
      }
    },
    createWall(i, options) {
      const o = copyMutationOptions(options)
      return command(
        1,
        () => [
          id(i.storeyId, 'createWall.storeyId'),
          vec(i.start),
          vec(i.end),
          num(i.baseZ),
          num(i.thickness),
          num(i.height),
          enumeration(i.justification),
          name(i.name),
          vec(i.bodyRgba),
          id(i.ownerHistory, 'createWall.ownerHistory'),
          random(32, i.randomBytes),
          ...(i.bodyStyleName === undefined ? [] : [name(i.bodyStyleName)]),
        ],
        o,
      )
    },
    placeHostedWindow(i, options) {
      const o = copyMutationOptions(options)
      return command(
        2,
        () => [
          id(i.wallId),
          num(i.offsetAlongWall),
          num(i.sillHeight),
          num(i.width),
          num(i.height),
          num(i.frameWidth),
          num(i.frameDepth),
          name(i.name),
          vec(i.frameRgba),
          vec(i.glassRgba),
          random(80, i.randomBytes),
        ],
        o,
      )
    },
    updateWall(i, options) {
      const { revision, fields } = call(
        true,
        () =>
          request(
            3,
            tuple([
              id(i.wallId, 'updateWall.wallId'),
              vec(i.start),
              vec(i.end),
              num(i.baseZ),
              num(i.thickness),
              num(i.height),
              // The seventh slot requests diagnostics even when the policy is omitted.
              enumeration(i.joints),
            ]),
          ),
        copyMutationOptions(options),
      )
      const [wallId, , , changed, leftBehind, partedFrom] = fields as [
        bigint, undefined, undefined, bigint[], bigint[], bigint[],
      ]
      return { revision, wallId, changed, leftBehind, partedFrom }
    },
    updateHostedWindow(i, options) {
      const o = copyMutationOptions(options)
      return command(
        4,
        () => [id(i.windowId), num(i.offsetAlongWall), num(i.sillHeight), num(i.width), num(i.height)],
        o,
      )
    },
  }
}
