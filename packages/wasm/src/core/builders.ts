import { copyArray, editEntityId, validateEditString, type EditValue } from '../abi/edit-values.js'
import { editErrorContext, namedEditError, IfcInvalidArgumentError } from '../errors.js'
import type { IfcCreatedIdRange, IfcTriangleMeshMetrics, IfcTriangleMeshOptions } from './triangle-meshes.js'

/** Profile kinds for `IfcSweptSolidColumns.profileKinds`. `polyline` takes its outline and
 * voids from the ring columns. */
export const IfcProfileKind = { rectangle: 0, circle: 1, iShape: 2, polyline: 3, circleHollow: 4, rectangleHollow: 5 } as const
/** Sweep kinds for `IfcSweptSolidColumns.kinds`. */
export const IfcSweepKind = { extrusion: 0, revolution: 1 } as const
/** Product kinds for `IfcProductColumns.kinds`. IFC2X3 writes furniture as IfcFurnishingElement. */
export const IfcProductKind = {
  wall: 0, beam: 1, column: 2, slab: 3, buildingElementProxy: 4, furniture: 5, door: 6, window: 7, space: 8,
  member: 9, plate: 10, footing: 11, railing: 12, stair: 13, stairFlight: 14, covering: 15, wallStandardCase: 16, pipeSegment: 17, ductSegment: 18, cableCarrierSegment: 19, cableSegment: 20, elementAssembly: 21, roof: 22, ramp: 23, curtainWall: 24, buildingElementPart: 25,
} as const

export type IfcBuilderOptions = IfcTriangleMeshOptions

export const IfcBrepItemKind = { solid: 0, surface: 1 } as const
export const IfcBrepSurfaceKind = { plane: 0, cylinder: 1, sphere: 2, torus: 3, bspline: 4 } as const
export const IfcBrepCurveKind = { line: 0, circle: 1, ellipse: 2, polyline: 3, bspline: 4 } as const
export const IfcBrepEncoding = { auto: 0, advanced: 1, faceted: 2 } as const
export type IfcBrepEncoding = typeof IfcBrepEncoding[keyof typeof IfcBrepEncoding]

export interface IfcAnalyticBrepOptions extends IfcBuilderOptions {
  /** Default for items without an itemEncodings column. Auto uses faceted encoding for polyhedral items. */
  readonly encoding?: IfcBrepEncoding
}

/**
 * Version 1 analytic B-rep tables. Offsets start at zero, end at their target
 * column's row count, and have one more entry than the owning table.
 * Vertex positions are packed XYZ triples, edge vertices are packed pairs,
 * and all indices are item-local. Geometry reals use project length units.
 */
export interface IfcAnalyticBrepColumns {
  readonly itemKinds: Uint8Array
  readonly itemEncodings?: Uint8Array
  readonly surfaceOffsets: BigUint64Array
  readonly curveOffsets: BigUint64Array
  readonly vertexOffsets: BigUint64Array
  readonly edgeOffsets: BigUint64Array
  readonly shellOffsets: BigUint64Array
  readonly surfaceKinds: Uint8Array
  readonly surfaceRealOffsets: BigUint64Array
  readonly surfaceReals: Float64Array
  readonly surfaceIntOffsets?: BigUint64Array
  readonly surfaceInts?: Uint32Array
  readonly curveKinds: Uint8Array
  readonly curveRealOffsets: BigUint64Array
  readonly curveReals: Float64Array
  readonly curveIntOffsets?: BigUint64Array
  readonly curveInts?: Uint32Array
  readonly vertexPositions: Float64Array
  readonly edgeVertices: Uint32Array
  readonly edgeCurves: Uint32Array
  readonly edgeSameSense: Uint8Array
  readonly shellClosed: Uint8Array
  readonly shellFaceOffsets: BigUint64Array
  readonly faceSurfaces: Uint32Array
  readonly faceSameSense: Uint8Array
  readonly faceLoopOffsets: BigUint64Array
  readonly loopOrientations: Uint8Array
  readonly loopOuter: Uint8Array
  readonly loopEdgeOffsets: BigUint64Array
  readonly loopVertices?: Uint32Array
  readonly useEdges: Uint32Array
  readonly useOrientations: Uint8Array
}

export interface IfcAnalyticBrepResult extends IfcBuilderResult {
  /** One representation item ID per itemKinds row. */
  readonly itemIDs: BigUint64Array
}

/** Wire order, element type, packed row width and whether the column is optional. */
export const brepColumns = [
  ['itemKinds', 'Uint8Array', 1, false],
  ['itemEncodings', 'Uint8Array', 1, true],
  ['surfaceOffsets', 'BigUint64Array', 1, false],
  ['curveOffsets', 'BigUint64Array', 1, false],
  ['vertexOffsets', 'BigUint64Array', 1, false],
  ['edgeOffsets', 'BigUint64Array', 1, false],
  ['shellOffsets', 'BigUint64Array', 1, false],
  ['surfaceKinds', 'Uint8Array', 1, false],
  ['surfaceRealOffsets', 'BigUint64Array', 1, false],
  ['surfaceReals', 'Float64Array', 1, false],
  ['surfaceIntOffsets', 'BigUint64Array', 1, true],
  ['surfaceInts', 'Uint32Array', 1, true],
  ['curveKinds', 'Uint8Array', 1, false],
  ['curveRealOffsets', 'BigUint64Array', 1, false],
  ['curveReals', 'Float64Array', 1, false],
  ['curveIntOffsets', 'BigUint64Array', 1, true],
  ['curveInts', 'Uint32Array', 1, true],
  ['vertexPositions', 'Float64Array', 3, false],
  ['edgeVertices', 'Uint32Array', 2, false],
  ['edgeCurves', 'Uint32Array', 1, false],
  ['edgeSameSense', 'Uint8Array', 1, false],
  ['shellClosed', 'Uint8Array', 1, false],
  ['shellFaceOffsets', 'BigUint64Array', 1, false],
  ['faceSurfaces', 'Uint32Array', 1, false],
  ['faceSameSense', 'Uint8Array', 1, false],
  ['faceLoopOffsets', 'BigUint64Array', 1, false],
  ['loopOrientations', 'Uint8Array', 1, false],
  ['loopOuter', 'Uint8Array', 1, false],
  ['loopEdgeOffsets', 'BigUint64Array', 1, false],
  ['loopVertices', 'Uint32Array', 1, true],
  ['useEdges', 'Uint32Array', 1, false],
  ['useOrientations', 'Uint8Array', 1, false],
] as const

export type OwnedAnalyticBreps = Required<IfcAnalyticBrepColumns>

/** One local frame per row: packed XYZ origins and optional Z and X directions. */
export interface IfcFrameColumns {
  /** Three finite numbers per row. */
  readonly positions: Float64Array
  /** Three numbers per row for the local Z axis. Supply with refDirections, or omit both for the identity orientation. */
  readonly axes?: Float64Array
  /** Three numbers per row projected onto the plane perpendicular to local Z to define X. */
  readonly refDirections?: Float64Array
}

/** Centered parametric profiles and polyline outlines with voids, swept by extrusion or
 * revolution, one solid per row. */
export interface IfcSweptSolidColumns {
  /** One IfcProfileKind value per row. */
  readonly profileKinds: Uint8Array
  /** Four numbers per row. Rectangle: width, height. Circle: radius. I-shape: width, depth,
   * web thickness, flange thickness. Polyline: none. Unused lanes must be zero. */
  readonly profileParameters: Float64Array
  /** Solid position in the representation's coordinate system. */
  readonly placements: IfcFrameColumns
  /** One IfcSweepKind value per row. */
  readonly kinds: Uint8Array
  /** Three numbers per row: the extrusion direction (nonzero Z), or the revolution axis direction (zero Z). */
  readonly directions: Float64Array
  /** Three numbers per row for the revolution axis origin in the profile plane (Z = 0). Required when any row revolves. */
  readonly axisOrigins?: Float64Array
  /** Extrusion depth in project length units, or revolution angle in project plane-angle units. */
  readonly depthsOrAngles: Float64Array
  /** Polyline rings: two numbers (X, Y in the profile plane) per vertex, every ring of the
   * batch in order. Rings list distinct vertices in either winding and from any start; a final
   * vertex equal to the first is ignored. Omit all three ring columns when no row is a polyline. */
  readonly ringPoints?: Float64Array
  /** rings + 1 vertex offsets into ringPoints, starting at 0 and ending at ringPoints.length / 2. */
  readonly ringOffsets?: BigUint64Array
  /** rows + 1 ring offsets into ringOffsets, starting at 0 and ending at the ring count. A
   * polyline row's first ring is its outline and later rings are voids; other rows take an
   * empty range. Only extrusions take voids. */
  readonly profileRingOffsets?: BigUint64Array
}

/** Optional columns in row order. Use null to omit a value in a particular row. */
export interface IfcProductAttributes {
  /** Schema entity names such as IfcPlate. If present, override kinds on those rows. */
  readonly typeNames?: readonly (string | null | undefined)[]
  readonly tags?: readonly (string | null | undefined)[]
  readonly objectTypes?: readonly (string | null | undefined)[]
  readonly predefinedTypes?: readonly (string | null | undefined)[]
  readonly longNames?: readonly (string | null | undefined)[]
  readonly overallHeights?: readonly (number | null | undefined)[] | Float64Array
  readonly overallWidths?: readonly (number | null | undefined)[] | Float64Array
  /** Additional IfcShapeRepresentation IDs per product, after Body. */
  readonly extraRepresentations?: readonly (readonly (number | bigint)[] | null | undefined)[]
}

/** Element occurrences with Body representations, placed relative to their container. */
export interface IfcProductColumns extends IfcProductAttributes {
  /** One IfcProductKind value per row. Optional when every row has a typeName. */
  readonly kinds?: Uint8Array
  /** Product placement relative to its container's local placement. */
  readonly placements: IfcFrameColumns
  /** One spatial container or parent element ID per row. An element parent aggregates its parts. For space rows, supply an IfcBuildingStorey ID. */
  readonly containers: BigUint64Array
  /** The 3D Body subcontext, for example `bootstrap().bodyContext`. Optional (or `0n`) when `items` is empty. */
  readonly bodyContext?: bigint | number
  /** Required for IFC2X3; applied to every product and relationship. */
  readonly ownerHistory?: bigint | number
  /** Representation item IDs, grouped by itemOffsets. Items in one product share a representation type. */
  readonly items: BigUint64Array
  /** rows + 1 offsets into items, starting at 0 and ending at items.length. */
  readonly itemOffsets: BigUint64Array
  /** An array with one name per row; null or undefined writes `$`. Other values are refused. */
  readonly names?: readonly (string | null | undefined)[]
  /** One compressed IFC GlobalId per row. Relationships are derived deterministically.
   * Mutually exclusive with randomBytes. */
  readonly globalIds?: readonly string[]
  /** 16 bytes per product, then 16 per distinct (container, relationship kind) pair in first appearance order.
   * Defaults to crypto.getRandomValues. */
  readonly randomBytes?: Uint8Array
}

/** One shared representation map and one mapped item per transform row. */
export interface IfcMappedItemColumns {
  /** The 3D Body subcontext of the source shape. */
  readonly bodyContext: bigint | number
  /** Source representation items, all of one representation type. */
  readonly items?: BigUint64Array
  /** Reuse an existing IfcRepresentationMap instead of supplying items. */
  readonly representationMap?: number | bigint
  /** One target frame per mapped item. */
  readonly transforms: IfcFrameColumns
  /** Positive uniform scale per row. Omit for unit scale. */
  readonly scales?: Float64Array
  /** One 0 or 1 per row; 1 reverses the frame's Y axis. Requires explicit axes. */
  readonly mirrored?: Uint8Array
}

export interface IfcBuilderMetrics extends IfcTriangleMeshMetrics {
  /** Planning and interning of shared points, directions, placements and profiles. */
  readonly internMs: number
}

export interface IfcBuilderResult extends IfcCreatedIdRange {
  readonly revision: bigint
  readonly metrics: IfcBuilderMetrics
}
export interface IfcSweptSolidResult extends IfcBuilderResult {
  /** One IfcExtrudedAreaSolid or IfcRevolvedAreaSolid ID per row. */
  readonly solidIDs: BigUint64Array
}
export interface IfcProductResult extends IfcBuilderResult {
  /** One product ID per row. */
  readonly productIDs: BigUint64Array
  /** Local placements in row order. */
  readonly placementIDs: BigUint64Array
}
export interface IfcMappedItemResult extends IfcBuilderResult {
  /** The shared IfcRepresentationMap. */
  readonly representationMap: bigint
  /** One IfcMappedItem ID per transform row. */
  readonly mappedItemIDs: BigUint64Array
}

/** Columns read once from caller objects into package-owned typed arrays. */
export interface OwnedFrames { positions: Float64Array; axes: Float64Array; refDirections: Float64Array }
export interface OwnedSweptSolids {
  profileKinds: Uint8Array; profileParameters: Float64Array; placements: OwnedFrames; kinds: Uint8Array
  directions: Float64Array; axisOrigins: Float64Array; depthsOrAngles: Float64Array
  ringPoints: Float64Array; ringOffsets: BigUint64Array; profileRingOffsets: BigUint64Array
}
export interface OwnedProducts extends IfcProductAttributes {
  kinds: Uint8Array; placements: OwnedFrames; containers: BigUint64Array; bodyContext: bigint; ownerHistory?: bigint
  items: BigUint64Array; itemOffsets: BigUint64Array; names?: (string | undefined)[]; randomBytes?: Uint8Array; globalIds?: readonly string[]
}
export interface OwnedMappedItems {
  bodyContext: bigint; items: BigUint64Array; transforms: OwnedFrames; scales: Float64Array; mirrored: Uint8Array
}

// Intrinsic getters read internal slots, so subclasses and other realms
// report their real element type and contents.
const typedArrayName = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Uint8Array.prototype) as object, Symbol.toStringTag)!.get!
const owned = new WeakSet<object>()
const constructors = { Float64Array, Uint8Array, Uint32Array, BigUint64Array } as const
type Columns = keyof typeof constructors
type ColumnOf<K extends Columns> = InstanceType<typeof constructors[K]>

function invalidColumn(builder: string, column: string, message: string, recovery: string, requestIndex?: number): never {
  return namedEditError('invalid_columns', `Cannot add ${builder}: ${message}`, requestIndex === undefined ? { column } : { column, requestIndex }, recovery)
}

function column<K extends Columns>(builder: string, name: string, value: unknown, type: K, width = 1, optional = false): ColumnOf<K> {
  if (value === undefined && optional) return new constructors[type](0) as ColumnOf<K>
  let tag: string | undefined
  try { tag = typedArrayName.call(value) as string | undefined } catch { tag = undefined }
  if (tag !== type) invalidColumn(builder, name, `${name} must be a ${type}`, `Pass ${name} as a ${type}${optional ? ' or omit it' : ''}.`)
  const copy = (() => {
    // Copying a detached or out-of-bounds view throws a bare TypeError.
    try { return new constructors[type](value as ColumnOf<K> & ArrayLike<never>) as ColumnOf<K> } catch {
      return invalidColumn(builder, name, `${name} cannot be read because its buffer is detached or resized`, `Pass ${name} as a ${type} whose buffer is still attached.`)
    }
  })()
  if (copy.length % width !== 0) invalidColumn(builder, name, `${name} has ${copy.length} values, not a multiple of ${width}`, `Pack ${width} values per row in ${name}.`)
  return copy
}

function frames(builder: string, name: string, value: IfcFrameColumns | undefined): OwnedFrames {
  if (typeof value !== 'object' || value === null) invalidColumn(builder, name, `${name} must be an object with positions`, `Pass ${name}: { positions, axes?, refDirections? }.`)
  const { positions, axes, refDirections } = value
  return {
    positions: column(builder, `${name}.positions`, positions, 'Float64Array', 3),
    axes: column(builder, `${name}.axes`, axes, 'Float64Array', 3, true),
    refDirections: column(builder, `${name}.refDirections`, refDirections, 'Float64Array', 3, true),
  }
}

function object<T>(builder: string, value: T): T {
  if (typeof value !== 'object' || value === null) invalidColumn(builder, 'columns', 'columns must be an object', 'Pass one columns object per call.')
  return value
}

function mark<T extends object>(value: T): T {
  owned.add(value)
  return value
}

export function copyAnalyticBrepColumns(input: IfcAnalyticBrepColumns): OwnedAnalyticBreps {
  const builder = 'analytic Breps'
  const source = object(builder, input)
  if (owned.has(source)) return source as OwnedAnalyticBreps
  return mark(Object.fromEntries(brepColumns.map(([name, kind, width, optional]) =>
    [name, column(builder, name, source[name], kind, width, optional)])) as unknown as OwnedAnalyticBreps)
}

export function brepEncoding(encoding: IfcBrepEncoding | undefined): IfcBrepEncoding {
  if (encoding === undefined) return IfcBrepEncoding.auto
  if (encoding !== 0 && encoding !== 1 && encoding !== 2)
    return invalidColumn('analytic Breps', 'encoding', 'encoding must be auto, advanced or faceted', 'Use an IfcBrepEncoding value.')
  return encoding
}

// Shape checks mirror the core's and run before any WASM allocation, so a
// refused batch never grows memory for columns that do not fit it.
function batchRows(builder: string, rows: number, column: string, maximum = 0xffff_ffff): number {
  if (rows === 0) invalidColumn(builder, column, 'the batch has no rows', `Supply at least one row in ${column}.`)
  if (rows > maximum) invalidColumn(builder, column, `the batch has ${rows} rows, more than ${maximum}`, 'Split the batch.')
  return rows
}
function rowsMatch(builder: string, column: string, length: number, rows: number): void {
  if (length !== rows) invalidColumn(builder, column, `${column} has ${length} rows; the batch has ${rows}`, `Give ${column} one entry per row.`)
}
function frameRows(builder: string, name: string, frames: OwnedFrames, rows: number): void {
  rowsMatch(builder, `${name}.positions`, frames.positions.length / 3, rows)
  const axes = frames.axes.length / 3, refs = frames.refDirections.length / 3
  if (axes !== refs || (axes !== 0 && axes !== rows)) {
    const column = axes === 0 || axes === rows ? `${name}.refDirections` : `${name}.axes`
    invalidColumn(builder, column, `${name}.axes and ${name}.refDirections must both be empty or have one entry per row`, `Supply both axis columns with ${rows} rows, or omit both.`)
  }
}
/** Offsets for `rows` ranges over a column of `length` entries. A refusal names the first
 * range at fault, mapped to its request row by `rowOf` (identity by default); a wrong
 * offset count names no row. */
function offsetsMatch(builder: string, column: string, offsets: BigUint64Array, rows: number, length: number, rowOf: (range: number) => number = range => range): void {
  const refuse = (range?: number) => invalidColumn(builder, column, `${column} must hold ${rows + 1} nondecreasing offsets from 0 to ${length}`, `Give ${column} rows + 1 offsets that start at 0 and end at the column length.`, range === undefined || rows === 0 ? undefined : rowOf(Math.min(range, rows - 1)))
  if (offsets.length !== rows + 1) refuse()
  if (offsets[0] !== 0n) refuse(0)
  for (let i = 0; i < rows; i++) if (offsets[i]! > offsets[i + 1]! || offsets[i + 1]! > BigInt(length)) refuse(i)
  if (offsets[rows] !== BigInt(length)) refuse(rows - 1)
}

/** Enum bytes below `count`, checked before upload as the core checks them after. */
function kindBytes(builder: string, column: string, bytes: Uint8Array, count: number): void {
  const row = bytes.findIndex(byte => byte >= count)
  if (row >= 0) invalidColumn(builder, column, `${column}[${row}] is ${bytes[row]}, out of range`, `Use values 0 to ${count - 1} in ${column}.`, row)
}
const profileKindCount = Object.keys(IfcProfileKind).length
const sweepKindCount = Object.keys(IfcSweepKind).length
const productKindCount = Object.keys(IfcProductKind).length

/** A real array, read once by index. Each entry is a string, null or undefined. */
function copyNames(builder: string, names: unknown, col = 'names'): (string | undefined)[] {
  if (!Array.isArray(names)) invalidColumn(builder, col, `${col} must be an array`, `Pass ${col} as an array with one string, null or undefined per row, or omit it.`)
  const length = names.length
  const copy = new Array<string | undefined>(length)
  for (let index = 0; index < length; index++) {
    const name: unknown = names[index]
    if (name === undefined || name === null) { copy[index] = undefined; continue }
    if (typeof name !== 'string') invalidColumn(builder, col, `${col}[${index}] is a ${typeof name}, not a string`, 'Pass one string, null or undefined per row.', index)
    try { validateEditString(name) } catch { invalidColumn(builder, col, `${col}[${index}] contains a lone UTF-16 surrogate`, `Pass well-formed Unicode text in ${col}.`, index) }
    copy[index] = name
  }
  return copy
}
function entity(id: bigint | number, column: string): bigint {
  try { return editEntityId(id) } catch (error) { return editErrorContext(error, { column }) }
}

export function copySweptSolidColumns(input: IfcSweptSolidColumns | OwnedSweptSolids): OwnedSweptSolids {
  if (owned.has(input)) return input as OwnedSweptSolids
  const builder = 'swept solids'
  const { profileKinds, profileParameters, placements, kinds, directions, axisOrigins, depthsOrAngles, ringPoints, ringOffsets, profileRingOffsets } = object(builder, input) as IfcSweptSolidColumns
  const copy = {
    profileKinds: column(builder, 'profileKinds', profileKinds, 'Uint8Array'),
    profileParameters: column(builder, 'profileParameters', profileParameters, 'Float64Array', 4),
    placements: frames(builder, 'placements', placements),
    kinds: column(builder, 'kinds', kinds, 'Uint8Array'),
    directions: column(builder, 'directions', directions, 'Float64Array', 3),
    axisOrigins: column(builder, 'axisOrigins', axisOrigins, 'Float64Array', 3, true),
    depthsOrAngles: column(builder, 'depthsOrAngles', depthsOrAngles, 'Float64Array'),
    ringPoints: column(builder, 'ringPoints', ringPoints, 'Float64Array', 2, true),
    ringOffsets: column(builder, 'ringOffsets', ringOffsets, 'BigUint64Array', 1, true),
    profileRingOffsets: column(builder, 'profileRingOffsets', profileRingOffsets, 'BigUint64Array', 1, true),
  }
  const rows = batchRows(builder, copy.kinds.length, 'kinds')
  rowsMatch(builder, 'profileKinds', copy.profileKinds.length, rows)
  rowsMatch(builder, 'profileParameters', copy.profileParameters.length / 4, rows)
  rowsMatch(builder, 'directions', copy.directions.length / 3, rows)
  rowsMatch(builder, 'depthsOrAngles', copy.depthsOrAngles.length, rows)
  if (copy.axisOrigins.length !== 0) rowsMatch(builder, 'axisOrigins', copy.axisOrigins.length / 3, rows)
  frameRows(builder, 'placements', copy.placements, rows)
  kindBytes(builder, 'profileKinds', copy.profileKinds, profileKindCount)
  kindBytes(builder, 'kinds', copy.kinds, sweepKindCount)
  profileRings(builder, copy, rows)
  return mark(copy)
}

/** Ring offsets valid against their columns, and one ring range per row that is nonempty
 * exactly for polyline rows. The core checks ring topology. */
function profileRings(builder: string, copy: OwnedSweptSolids, rows: number): void {
  const { ringPoints, ringOffsets, profileRingOffsets, profileKinds } = copy
  if (profileRingOffsets.length === 0) {
    if (ringOffsets.length !== 0) invalidColumn(builder, 'profileRingOffsets', 'ringOffsets needs profileRingOffsets', 'Supply profileRingOffsets with rows + 1 ring offsets, or omit every ring column.')
    if (ringPoints.length !== 0) invalidColumn(builder, 'ringOffsets', 'ringPoints needs ringOffsets', 'Supply ringOffsets and profileRingOffsets, or omit every ring column.')
  } else {
    if (ringOffsets.length === 0) invalidColumn(builder, 'ringOffsets', 'profileRingOffsets needs ringOffsets', 'Supply ringOffsets with rings + 1 vertex offsets.')
    const ringCount = ringOffsets.length - 1
    // Rows own rings, so check the row ranges first and name a bad ring by its row.
    offsetsMatch(builder, 'profileRingOffsets', profileRingOffsets, rows, ringCount)
    const rowOfRing = (ring: number) => {
      let row = 0
      while (row + 1 < rows && profileRingOffsets[row + 1]! <= BigInt(ring)) row++
      return row
    }
    offsetsMatch(builder, 'ringOffsets', ringOffsets, ringCount, ringPoints.length / 2, rowOfRing)
  }
  for (let row = 0; row < rows; row++) {
    const ringsInRow = profileRingOffsets.length === 0 ? 0 : Number(profileRingOffsets[row + 1]! - profileRingOffsets[row]!)
    const polyline = profileKinds[row] === IfcProfileKind.polyline
    if (polyline && ringsInRow === 0) invalidColumn(builder, 'profileRingOffsets', `row ${row} is a polyline without rings`, 'Give each polyline row its outline ring, then any voids.', row)
    if (!polyline && ringsInRow !== 0) invalidColumn(builder, 'profileRingOffsets', `row ${row} is a parametric profile with rings`, 'Give parametric rows an empty ring range.', row)
  }
}

function copyGlobalIds(ids: readonly string[]): string[] {
  if (!Array.isArray(ids)) throw new IfcInvalidArgumentError('globalIds must be an array')
  const result = new Array<string>(ids.length)
  for (let i = 0; i < result.length; i++) result[i] = ids[i]!
  return result
}

/** Reverse the IFC 128-bit encoding into the same big-endian blocks consumed
 * by the core. The first of 22 base-64 digits carries only two bits. */
export function globalIdBytes(ids: readonly string[], count: number, entropy?: Uint8Array): Uint8Array {
  if (entropy !== undefined) throw new IfcInvalidArgumentError('supply either globalIds or randomBytes')
  if (!Array.isArray(ids) || ids.length !== count) throw new IfcInvalidArgumentError('supply one GlobalId per row')
  const alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$'
  const bytes = new Uint8Array(count * 16)
  let out = 0
  for (let row = 0; row < count; row++) {
    const id = ids[row]!
    if (typeof id !== 'string' || !/^[0-3][0-9A-Za-z_$]{21}$/.test(id)) {
      throw new IfcInvalidArgumentError(`invalid compressed IFC GlobalId at row ${row}`)
    }
    let buffer = alphabet.indexOf(id[0]!), bits = 2
    for (let i = 1; i < 22; i++) {
      buffer = (buffer << 6) | alphabet.indexOf(id[i]!)
      bits += 6
      if (bits >= 8) {
        bits -= 8
        bytes[out++] = buffer >>> bits
      }
    }
  }
  return bytes
}

function copyAttributes(input: IfcProductAttributes, rows: number): IfcProductAttributes {
  const copy: { -readonly [K in keyof IfcProductAttributes]: IfcProductAttributes[K] } = {}
  for (const key of ['typeNames', 'tags', 'objectTypes', 'predefinedTypes', 'longNames'] as const) {
    const values = input[key]
    if (values === undefined) continue
    rowsMatch('products', key, values.length, rows)
    const copied = copyNames('products', values, key)
    if (key === 'predefinedTypes') {
      for (let row = 0; row < copied.length; row++) {
        const item = copied[row]
        if (item !== undefined && !/^[A-Za-z][A-Za-z0-9_]*$/.test(item)) {
          const shown = JSON.stringify(item.length > 64 ? `${item.slice(0, 64)}...` : item)
          invalidColumn('products', 'predefinedTypes', `predefinedTypes[${row}] has invalid enumeration identifier ${shown}`, 'Use an ASCII IFC enumeration identifier (letters, digits and underscores, starting with a letter), or null to omit.', row)
        }
      }
    }
    copy[key] = copied
  }
  for (const key of ['overallHeights', 'overallWidths'] as const) {
    const values = input[key]
    if (values === undefined) continue
    rowsMatch('products', key, values.length, rows)
    copy[key] = copyArray<number | null | undefined, number | undefined>(values, (value, row) => {
      if (value == null) return undefined
      if (!Number.isFinite(value) || value <= 0) {
        invalidColumn('products', key, `${key} must contain positive finite dimensions`, `Pass positive finite numbers in ${key}, or null to omit.`, row)
      }
      return value
    })
  }
  const extra = input.extraRepresentations
  if (extra !== undefined) {
    rowsMatch('products', 'extraRepresentations', extra.length, rows)
    copy.extraRepresentations = copyArray(extra, ids => ids == null ? undefined : copyArray(ids, editEntityId))
  }
  return copy
}

/** Extended product rows use the compact edit-value wire format. Keep the
 * common fixed-kind path free of per-row allocations. */
export function productAttributes(input: OwnedProducts): EditValue | undefined {
  const { typeNames, tags, objectTypes, predefinedTypes, longNames, overallHeights, overallWidths, extraRepresentations } = input
  if (!(typeNames || tags || objectTypes || predefinedTypes || longNames || overallHeights || overallWidths || extraRepresentations)) return
  const omitted: EditValue = { kind: 'omitted' }
  const text = (value?: string | null, kind: 'string' | 'enumeration' = 'string'): EditValue => value == null ? omitted : { kind, value }
  const real = (value?: number | null): EditValue => value == null ? omitted : { kind: 'real64', value }
  return { kind: 'list', values: Array.from({ length: input.kinds.length }, (_, i): EditValue => {
    const extra = extraRepresentations?.[i]
    return { kind: 'list', values: [
      text(typeNames?.[i]?.toUpperCase()), text(tags?.[i]), text(objectTypes?.[i]),
      text(predefinedTypes?.[i]?.toUpperCase(), 'enumeration'), text(longNames?.[i]),
      real(overallHeights?.[i]), real(overallWidths?.[i]),
      extra?.length ? { kind: 'list', values: extra.map(expressID => ({ kind: 'ref', expressID })) } : omitted,
    ] }
  }) }
}

export function copyProductColumns(input: IfcProductColumns | OwnedProducts): OwnedProducts {
  if (owned.has(input)) return input as OwnedProducts
  const builder = 'products'
  const { kinds, placements, containers, bodyContext, ownerHistory, items, itemOffsets, names, randomBytes, globalIds } = object(builder, input) as IfcProductColumns
  const copiedNames = names === undefined ? undefined : copyNames(builder, names)
  const containerIDs = column(builder, 'containers', containers, 'BigUint64Array')
  const attributes = copyAttributes(input, containerIDs.length)
  const productKinds = kinds === undefined ? new Uint8Array(containerIDs.length) : column(builder, 'kinds', kinds, 'Uint8Array')
  if (attributes.typeNames || kinds === undefined) {
    for (let row = 0; row < productKinds.length; row++) {
      const type = attributes.typeNames?.[row]
      if (type == null) {
        if (kinds === undefined) throw new IfcInvalidArgumentError(`missing product kind or type name at row ${row}`)
      } else {
        productKinds[row] = type.toUpperCase() === 'IFCSPACE' ? IfcProductKind.space : IfcProductKind.wall
      }
    }
  }
  const copiedItems = column(builder, 'items', items, 'BigUint64Array')
  const copy = {
    ...attributes,
    kinds: productKinds,
    placements: frames(builder, 'placements', placements),
    containers: containerIDs,
    bodyContext: copiedItems.length === 0 && (bodyContext === undefined || bodyContext === 0 || bodyContext === 0n)
      ? 0n
      : entity(bodyContext as bigint | number, 'bodyContext'),
    ...(ownerHistory === undefined ? {} : { ownerHistory: entity(ownerHistory, 'ownerHistory') }),
    items: copiedItems,
    itemOffsets: column(builder, 'itemOffsets', itemOffsets, 'BigUint64Array'),
    ...(globalIds === undefined ? {} : { globalIds: copyGlobalIds(globalIds) }),
    ...(copiedNames === undefined ? {} : { names: copiedNames }),
    ...(randomBytes === undefined ? {} : { randomBytes: column(builder, 'randomBytes', randomBytes, 'Uint8Array') }),
  }
  const rows = batchRows(builder, copy.kinds.length, 'kinds', 0x3fff_ffff)
  rowsMatch(builder, 'containers', copy.containers.length, rows)
  kindBytes(builder, 'kinds', copy.kinds, productKindCount)
  offsetsMatch(builder, 'itemOffsets', copy.itemOffsets, rows, copy.items.length)
  if (copy.names !== undefined) rowsMatch(builder, 'names', copy.names.length, rows)
  frameRows(builder, 'placements', copy.placements, rows)
  // A pool shorter than the batch needs is refused as insufficient_entropy by
  // the core, which reports the required size.
  if (copy.randomBytes !== undefined && copy.randomBytes.length >= productEntropyBytes(copy) && copy.randomBytes.length % 16 !== 0) {
    invalidColumn(builder, 'randomBytes', `randomBytes has ${copy.randomBytes.length} bytes, not a multiple of 16`, 'Supply whole 16-byte blocks of entropy.')
  }
  return mark(copy)
}

export function copyMappedItemColumns(input: IfcMappedItemColumns | OwnedMappedItems): OwnedMappedItems {
  if (owned.has(input)) return input as OwnedMappedItems
  const builder = 'mapped items'
  const { bodyContext, items, representationMap, transforms, scales, mirrored } = object(builder, input) as IfcMappedItemColumns
  if (representationMap !== undefined && items !== undefined) throw new IfcInvalidArgumentError('supply either representationMap or items')
  const copy = {
    bodyContext: entity(bodyContext, 'bodyContext'),
    items: representationMap === undefined ? column(builder, 'items', items, 'BigUint64Array') : BigUint64Array.of(editEntityId(representationMap)),
    transforms: frames(builder, 'transforms', transforms),
    scales: column(builder, 'scales', scales, 'Float64Array', 1, true),
    mirrored: column(builder, 'mirrored', mirrored, 'Uint8Array', 1, true),
  }
  const rows = batchRows(builder, copy.transforms.positions.length / 3, 'transforms.positions')
  if (copy.scales.length !== 0) rowsMatch(builder, 'scales', copy.scales.length, rows)
  if (copy.mirrored.length !== 0 && (copy.mirrored.length !== rows || copy.transforms.axes.length === 0)) {
    invalidColumn(builder, 'mirrored', 'mirrored needs one flag per row and explicit transforms.axes', 'Give mirrored one 0 or 1 per row and supply transforms.axes and transforms.refDirections.')
  }
  kindBytes(builder, 'mirrored', copy.mirrored, 2)
  frameRows(builder, 'transforms', copy.transforms, rows)
  return mark(copy)
}

const sharedNameEncoder = new TextEncoder()

const voidingTypes = new Set(['IFCOPENINGELEMENT', 'IFCOPENINGSTANDARDCASE', 'IFCVOIDINGFEATURE', 'IFCEARTHWORKSCUT'])
const surfaceFeatureTypes = new Set(['IFCSURFACEFEATURE'])

/** 16 bytes per product plus 16 per relationship. Each void has its own relationship. */
export function productEntropyBytes(columns: OwnedProducts): number {
  const contained = new Set<bigint>()
  const aggregated = new Set<bigint>()
  const adhered = new Set<bigint>()
  let voids = 0
  columns.containers.forEach((id, i) => {
    const type = columns.typeNames?.[i]
    const upper = type?.toUpperCase()
    if (upper && voidingTypes.has(upper)) voids++
    else if (upper && surfaceFeatureTypes.has(upper)) adhered.add(id)
    else if (columns.kinds[i] === IfcProductKind.space) aggregated.add(id)
    else contained.add(id)
  })
  return 16 * (columns.kinds.length + contained.size + aggregated.size + adhered.size + voids)
}

/** UTF-8 bytes, rows + 1 offsets and, when any name is absent, presence flags. */
export function encodeProductNames(names: readonly (string | undefined)[] | undefined): { bytes: Uint8Array; offsets: BigUint64Array; present: Uint8Array } {
  if (names === undefined) return { bytes: new Uint8Array(0), offsets: new BigUint64Array(0), present: new Uint8Array(0) }
  const count = names.length
  const offsets = new BigUint64Array(count + 1)
  let totalChars = 0
  let hasUndefined = false
  for (let i = 0; i < count; i++) {
    const name = names[i]
    if (name === undefined) hasUndefined = true
    else totalChars += name.length
  }
  const buffer = new Uint8Array(totalChars * 3)
  let pos = 0
  for (let i = 0; i < count; i++) {
    const name = names[i]
    if (name !== undefined && name.length !== 0) {
      pos += sharedNameEncoder.encodeInto(name, buffer.subarray(pos)).written
    }
    offsets[i + 1] = BigInt(pos)
  }
  const present = hasUndefined ? Uint8Array.from(names, name => name === undefined ? 0 : 1) : new Uint8Array(0)
  return { bytes: buffer.subarray(0, pos), offsets, present }
}
/** The reason a cancelled builder batch throws. */
export function builderAbortReason(signal: AbortSignal): unknown {
  return signal.reason ?? Object.assign(new Error('builder batch was aborted'), { name: 'AbortError' })
}
