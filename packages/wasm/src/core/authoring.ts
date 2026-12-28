import { bootstrapUnitMask, type IfcBootstrapUnits } from './bootstrap-units.js'
import { editEntityId, validateEditString, type EditValue } from '../abi/edit-values.js'
import { IfcInvalidArgumentError, namedEditError } from '../errors.js'
import { copyMutationOptions, type IfcMutationOptions } from './named-editor.js'
import { IfcProductKind } from './builders.js'

export type IfcAuthoringSchema = 'IFC4' | 'IFC2X3' | 'IFC4X3_ADD2'
export interface IfcCreateModelOptions {
  /** Defaults to IFC4. */
  schema?: IfcAuthoringSchema
  /** Extended ISO 8601 FILE_NAME creation timestamp. Defaults to the host's current UTC time. */
  timestamp?: string
}

/** STEP FILE_DESCRIPTION and FILE_NAME fields to update explicitly. */
export interface IfcHeaderStamp {
  /** Extended ISO 8601 calendar date and time with seconds and an optional time zone. */
  timestamp: string
  authors: readonly string[]
  originatingSystem: string
  /** First FILE_NAME field. Omission preserves the current name (initially model.ifc), independent of the save path. */
  name?: string
  description?: readonly string[]
  organizations?: readonly string[]
  preprocessorVersion?: string
}

export type IfcLengthPrefix =
  | 'exa' | 'peta' | 'tera' | 'giga' | 'mega' | 'kilo' | 'hecto' | 'deca'
  | 'deci' | 'centi' | 'milli' | 'micro' | 'nano' | 'pico' | 'femto' | 'atto'

export interface IfcBootstrapOwner {
  /** Written to IfcPerson.FamilyName. */
  person: string
  organization: string
  application: string
  applicationIdentifier: string
  applicationVersion: string
  /** Seconds since the Unix epoch. */
  timestamp: bigint
}

export interface IfcBootstrapOptions extends IfcMutationOptions {
  projectName: string
  /** Metre length-unit prefix. Context precision is 1e-5 metres, expressed in that unit. */
  lengthPrefix?: IfcLengthPrefix | Uppercase<IfcLengthPrefix>
  /** Additional project units, independent of lengthPrefix. */
  units?: IfcBootstrapUnits
  spatial?: { site: string; building: string; storey: string }
  /** Required in IFC2X3. When supplied, creates owner records for every rooted entity. */
  owner?: IfcBootstrapOwner
  headerStamp?: IfcHeaderStamp
  /** Project ID followed by site, building and storey IDs when spatial is set. Omit randomBytes. */
  globalIds?: readonly string[]
  /** Exactly 16 bytes for a project, or 112 with a spatial tree. Defaults to crypto.getRandomValues. */
  randomBytes?: Uint8Array
}

/** Express IDs for the entities created in a single bootstrap transaction. */
export interface IfcBootstrapResult {
  project: bigint
  units: bigint
  modelContext: bigint
  bodyContext: bigint
  axisContext: bigint
  spatial?: { site: bigint; building: bigint; storey: bigint }
  ownerHistory?: bigint
}

export interface IfcStorey {
  name: string
  /** Building-local Z in project length units. */
  elevation: number
}

export interface IfcAddStoreysOptions extends IfcMutationOptions {
  /** Existing IfcOwnerHistory Express ID, required in IFC2X3. */
  ownerHistory?: bigint | number
  /** One compressed IFC GlobalId per storey, mutually exclusive with randomBytes. */
  globalIds?: readonly string[]
  /** Sixteen bytes per storey plus sixteen for their aggregate relationship. Defaults to crypto.getRandomValues. */
  randomBytes?: Uint8Array
}

export type IfcProductGeometry =
  | { kind: 'rectangle'; dimensions: readonly [number, number, number] }
  | { kind: 'mesh'; positions: Float64Array; indices: Uint32Array }

/** Place one product relative to a storey. Lengths are in project units. */
export interface IfcPlacedProduct {
  kind: 'wall' | 'slab' | 'buildingElementProxy'
  storey: bigint | number
  name: string
  position: readonly [number, number, number]
  geometry: IfcProductGeometry
}

export interface IfcDeletePlanRow { id: bigint; type: string; name?: string; relationship: boolean }
export interface IfcProductDeleteOptions extends IfcMutationOptions {
  /** Recursively remove exclusively owned non-spatial parts, including nested ports. Off by default. */
  cascadeParts?: boolean
}
export function copyProductDeleteOptions(options?: IfcProductDeleteOptions) {
  // Capture the revision before caller-controlled cascade and ID getters run.
  const mutation = copyMutationOptions(options)
  const cascadeParts = options?.cascadeParts
  if (cascadeParts !== undefined && typeof cascadeParts !== 'boolean')
    throw new IfcInvalidArgumentError('cascadeParts must be a boolean.')
  return { ...mutation, cascadeParts: cascadeParts === true }
}
export interface IfcProductDeleteResult {
  revision: bigint
  /** All surviving products that lost a direct owner, sorted by ID. */
  survivingPartIds: bigint[]
}
export interface IfcProductDeletePlan {
  /** Complete list, independent of row sampling. Absent with older WASM binaries. */
  survivingPartIds?: bigint[]
  revision: bigint
  products: IfcDeletePlanRow[]
  removed: { count: number; rows: IfcDeletePlanRow[] }
  removedRelationships: { count: number; rows: IfcDeletePlanRow[] }
  updated: { count: number; rows: IfcDeletePlanRow[] }
  retained: { count: number; rows: IfcDeletePlanRow[] }
}

export function copyPlacedProduct(input: IfcPlacedProduct): IfcPlacedProduct {
  const { kind, storey, name, position, geometry } = input
  const finiteTriple = (values: readonly number[]) => values.length === 3 && values.every(Number.isFinite)
  const copiedPosition = [...position] as typeof position
  validateEditString(name)
  if (!['wall', 'slab', 'buildingElementProxy'].includes(kind) || !finiteTriple(copiedPosition)) {
    throw new IfcInvalidArgumentError('Choose a supported product and enter finite X, Y and Z positions.')
  }
  if (geometry.kind === 'rectangle') {
    const dimensions = [...geometry.dimensions] as typeof geometry.dimensions
    if (!finiteTriple(dimensions) || dimensions.some(value => value <= 0)) throw new IfcInvalidArgumentError('Profile dimensions and depth must be positive and finite.')
    return { kind, storey: editEntityId(storey), name, position: copiedPosition, geometry: { kind: 'rectangle', dimensions } }
  }
  if (geometry.kind !== 'mesh' || !(geometry.positions instanceof Float64Array) || !(geometry.indices instanceof Uint32Array) ||
    geometry.positions.length > 60_000 || geometry.indices.length > 120_000 || geometry.positions.length < 9 ||
    geometry.indices.length < 3 || geometry.positions.length % 3 || geometry.indices.length % 3) {
    throw new IfcInvalidArgumentError('Supply at least one indexed triangle, with up to 20,000 vertices and 40,000 triangles.')
  }
  const positions = new Float64Array(geometry.positions), indices = new Uint32Array(geometry.indices)
  if (!positions.every(Number.isFinite) || indices.some(index => index >= positions.length / 3)) {
    throw new IfcInvalidArgumentError('Mesh coordinates must be finite and indices must reference existing vertices.')
  }
  return { kind, storey: editEntityId(storey), name, position: copiedPosition, geometry: { kind: 'mesh', positions, indices } }
}

const binary = (bytes: Uint8Array): EditValue => ({ kind: 'binary', bytes, bitLength: BigInt(bytes.length) * 8n })
const vector = (numbers: readonly number[]): EditValue => list(numbers.map(value => ({ kind: 'real64', value })))
export function encodePlacedProduct(product: IfcPlacedProduct, body: bigint, owner: bigint | undefined, entropy: Uint8Array): EditValue {
  const { geometry } = product
  let shape: EditValue
  if (geometry.kind === 'rectangle') shape = vector(geometry.dimensions)
  else {
    const positions = new Uint8Array(geometry.positions.byteLength), indices = new Uint8Array(geometry.indices.byteLength)
    const positionView = new DataView(positions.buffer), indexView = new DataView(indices.buffer)
    geometry.positions.forEach((value, i) => positionView.setFloat64(i * 8, value, true))
    geometry.indices.forEach((value, i) => indexView.setUint32(i * 4, value, true))
    shape = list([binary(positions), binary(indices)])
  }
  return list([
    { kind: 'integer', value: BigInt(IfcProductKind[product.kind]) },
    { kind: 'ref', expressID: editEntityId(product.storey) },
    { kind: 'ref', expressID: body },
    owner === undefined ? omitted : { kind: 'ref', expressID: owner },
    list([text(product.name), vector(product.position)]), binary(entropy), shape,
  ])
}

const text = (value: string): EditValue => ({ kind: 'string', value })
const list = (values: readonly EditValue[]): EditValue => ({ kind: 'list', values })
const omitted: EditValue = { kind: 'omitted' }

function checkHeaderStampKeys(stamp: IfcHeaderStamp): void {
  for (const key of Object.keys(stamp)) {
    if (!['timestamp', 'authors', 'originatingSystem', 'description', 'organizations', 'preprocessorVersion', 'name'].includes(key))
      throw new IfcInvalidArgumentError(`Unknown header stamp field: ${key}`)
  }
}

// Snapshot getters before handing a request to an async session or worker.
export function copyHeaderStamp(stamp: IfcHeaderStamp): IfcHeaderStamp {
  checkHeaderStampKeys(stamp)
  const { timestamp, authors, originatingSystem, name, description, organizations, preprocessorVersion } = stamp
  const strings = (items: readonly string[]) => {
    if (!Array.isArray(items)) throw new IfcInvalidArgumentError('Expected an array of header strings')
    return [...items]
  }
  const copy: IfcHeaderStamp = { timestamp, authors: strings(authors), originatingSystem }
  if (name !== undefined) copy.name = name
  if (description !== undefined) copy.description = strings(description)
  if (organizations !== undefined) copy.organizations = strings(organizations)
  if (preprocessorVersion !== undefined) copy.preprocessorVersion = preprocessorVersion
  return copy
}

export function encodeHeaderStamp(stamp: IfcHeaderStamp): EditValue {
  checkHeaderStampKeys(stamp)
  const { timestamp, authors, originatingSystem, name, description, organizations, preprocessorVersion } = stamp
  const fields = [text(timestamp), list(authors.map(text)), text(originatingSystem)]
  if (description !== undefined || organizations !== undefined || preprocessorVersion !== undefined || name !== undefined) {
    fields.push(description === undefined ? omitted : list(description.map(text)),
      organizations === undefined ? omitted : list(organizations.map(text)),
      preprocessorVersion === undefined ? omitted : text(preprocessorVersion))
    if (name !== undefined) fields.push(text(name))
  }
  return list(fields)
}

export function encodeBootstrap(options: IfcBootstrapOptions, random: EditValue, stable = false): EditValue {
  const { spatial, owner, headerStamp, lengthPrefix } = options
  const units = bootstrapUnitMask(options.units)
  return list([
    text(options.projectName),
    lengthPrefix === undefined ? omitted : text(lengthPrefix),
    spatial === undefined ? omitted : list([text(spatial.site), text(spatial.building), text(spatial.storey)]),
    owner === undefined ? omitted : list([
      text(owner.person), text(owner.organization), text(owner.application), text(owner.applicationIdentifier),
      text(owner.applicationVersion), { kind: 'integer', value: owner.timestamp },
    ]),
    headerStamp === undefined ? omitted : encodeHeaderStamp(headerStamp),
    random,
    ...(stable || units ? [{ kind: 'boolean' as const, value: stable }] : []),
    ...(units ? [{ kind: 'integer' as const, value: BigInt(units) }] : []),
  ])
}

export function encodeStoreys(building: bigint | number, storeys: readonly IfcStorey[], owner: bigint | number | undefined, random: EditValue, stable = false, placements = false): EditValue {
  return list([
    { kind: 'ref', expressID: editEntityId(building) },
    owner === undefined ? omitted : { kind: 'ref', expressID: editEntityId(owner) },
    list(storeys.map(({ name, elevation }, requestIndex) => {
      if (typeof elevation !== 'number' || !Number.isFinite(elevation)) {
        namedEditError('invalid_argument', `Storey row ${requestIndex} has an invalid elevation`, { requestIndex, column: 'elevation' }, 'Supply a finite number in project length units.')
      }
      return list([text(name), { kind: 'real64', value: elevation }])
    })),
    random,
    { kind: 'boolean', value: stable },
    { kind: 'boolean', value: placements },
  ])
}
