import { IfcInvalidArgumentError, IfcInvalidStateError, IfcOutOfMemoryError } from '../errors.js'
import { modelReadViewAccess } from './model-access.js'
import type { IfcSessionReadView, IfcViewStamp } from './read-view.js'
import { checkAborted } from './validation.js'

type ExpressID = bigint | number
const defaultMemoryLimit = 96 << 20

export type IfcTransformRequest =
  | { readonly kind: 'extract'; readonly products?: readonly ExpressID[]; readonly spatialBranches?: readonly ExpressID[] }
  | { readonly kind: 'strip'; readonly profiles: readonly ('geometry' | 'properties')[] }
  | {
    readonly kind: 'merge'
    readonly donor: IfcTransformMethods
    readonly donorView?: IfcSessionReadView
    readonly donorExpected?: IfcViewStamp
    /** Join compatible IfcSpace and IfcSpatialZone anchors before resolving GlobalId collisions. */
    readonly joinSpacesAndZones?: boolean
    readonly regenerateDonorConflicts?: boolean
    /** Caller-provided 16 bytes, required if a colliding donor GlobalId is regenerated. */
    readonly entropy?: Uint8Array
  }

export type IfcTransformPolicy =
  | { readonly kind: 'extract' }
  | { readonly kind: 'strip'; readonly profiles: readonly ('geometry' | 'properties')[] }
  | { readonly kind: 'merge'; readonly regenerateDonorConflicts: boolean; readonly joinSpacesAndZones: boolean }

export interface IfcTransformConflict {
  readonly kind: 'invalid_selection' | 'missing_reference' | 'required_reference' | 'missing_required_inverse' |
    'inverse_cardinality' | 'invalid_endpoint' | 'list_cardinality' | 'spatial_unreachable' | 'spatial_cycle' | 'unsupported_edge' |
    'incompatible_schema' | 'incompatible_encoding' | 'incompatible_units' | 'incompatible_context' |
    'spatial_anchor_conflict' | 'invalid_global_id' | 'duplicate_global_id' | 'duplicate_unique' | 'id_overflow' | 'missing_entropy'
  readonly side?: 'target' | 'donor'
  readonly holderSide?: 'target' | 'donor'
  readonly entity: bigint
  readonly holder: bigint | null
  readonly blockingHolder: bigint | null
  readonly role: string
  readonly min: number | null
  readonly max: number | null
}

export interface IfcTransformExpansion {
  readonly entity: bigint
  readonly holder: bigint
  readonly reason: 'descendants' | 'spatial_ancestry' | 'aggregate_parent' | 'opening_host' | 'host_opening' | 'fill_opening' | 'required_owner'
}

export interface IfcTransformOmission {
  readonly entity: bigint
  readonly keptEntity: bigint
  readonly typeName: string
  readonly reason: 'excluded_endpoint' | 'unsupported_relationship'
}

export interface IfcTransformMapping {
  readonly donor: bigint
  /** Zero for pruned donor rows, which have no output ID. */
  readonly target: bigint
  readonly kind: 'remapped' | 'project' | 'units' | 'context' | 'subcontext' | 'coordinate_operation' | 'spatial' | 'placement' | 'relationship' | 'unique' | 'pruned'
  readonly metadataDiffers: boolean
  readonly metadataFields?: readonly string[]
  readonly metadataFieldsTruncated?: boolean
}

export interface IfcTransformGuidChange {
  readonly donor: bigint
  readonly old: string
  readonly new: string
}

export interface IfcTransformPlan extends AsyncDisposable {
  readonly input: IfcViewStamp
  readonly donor?: IfcViewStamp
  readonly policy: IfcTransformPolicy
  readonly inputRows: number
  readonly outputRows: number
  readonly rewrittenRows: number
  readonly outputBytes: number
  readonly expandedProducts: number
  readonly omittedRelationships: number
  readonly ignoredIDs: number
  /** Per-plan byte limit used for planning and every write. */
  readonly memoryLimitBytes: number
  readonly scratchPeakBytes: number
  readonly pinnedBytes: number
  /** First conflict, when the graph cannot be emitted. */
  readonly conflict: IfcTransformConflict | null
  /** First 64 product expansions in traversal order. */
  readonly expansions: readonly IfcTransformExpansion[]
  /** True when a conflicted plan has further expansions beyond the available preview. */
  readonly expansionsTruncated: boolean
  /** First 64 omitted relationships attached to retained entities, in source order. */
  readonly omissions: readonly IfcTransformOmission[]
  /** True when a conflicted plan has further omissions beyond the available preview. */
  readonly omissionsTruncated: boolean
  readonly mappingCount: number
  readonly guidChangeCount: number
  readExpansions(offset?: number, limit?: number): Promise<readonly IfcTransformExpansion[]>
  readOmissions(offset?: number, limit?: number): Promise<readonly IfcTransformOmission[]>
  readMappings(offset?: number, limit?: number): Promise<readonly IfcTransformMapping[]>
  readGuidChanges(offset?: number, limit?: number): Promise<readonly IfcTransformGuidChange[]>
  release(): Promise<void>
}

export interface IfcTransformPlanOptions {
  /** Scratch budget in bytes (1 to 4294967295, default 96 MiB). Merges include both pins and relay buffers. */
  readonly memoryLimitBytes?: number
  /** A currently retained read view from this session. Omit to plan Current. */
  readonly view?: IfcSessionReadView
  /** Require this Current stamp at planning time. */
  readonly expected?: IfcViewStamp
  readonly signal?: AbortSignal
  /** Runs after each donor page has been acknowledged by the target. */
  readonly onDonorPage?: (page: { readonly index: number; readonly bytes: number }) => void | Promise<void>
  /** Called between planning slices, while the input revision remains pinned. */
  readonly onPlanningCheckpoint?: () => void | Promise<void>
}

export interface IfcTransformWriteOptions {
  /** Maximum transfer size, at most 1 MiB. Defaults to 256 KiB. */
  readonly chunkBytes?: number
  readonly signal?: AbortSignal
  readonly onDonorPage?: IfcTransformPlanOptions['onDonorPage']
}

/** The owned chunk is safe to retain. Its completion acknowledges consumption. */
export type IfcTransformSink = (chunk: Uint8Array) => void | Promise<void>

export interface IfcTransformResult {
  readonly input: IfcViewStamp
  readonly donor?: IfcViewStamp
  readonly policy: IfcTransformPolicy
  readonly emittedBytes: number
  readonly digest: string
  readonly digestAlgorithm: 'blake2s-256'
  readonly scratchPeakBytes: number
  readonly pinnedBytes: number
}

/** The stream has failed. A sink may already hold a prefix when incomplete is true. */
export class IfcTransformError extends IfcInvalidStateError {
  constructor(readonly reason: string, readonly incomplete: boolean, options?: ErrorOptions) {
    super('transform: ' + reason, options)
  }
}

type ExpansionWire = Omit<IfcTransformExpansion, 'entity' | 'holder'> & { entity: ExpressID | string; holder: ExpressID | string }
type OmissionWire = { entity: ExpressID | string; kept_entity: ExpressID | string; type_name: string; reason: IfcTransformOmission['reason'] }
type MappingWire = {
  donor: ExpressID | string
  target: ExpressID | string
  kind: IfcTransformMapping['kind']
  metadata_differs: boolean
  metadata_fields?: readonly string[]
  metadata_fields_truncated?: boolean
}
type GuidChangeWire = { donor: ExpressID | string; old: string; new: string }
type StampWire = { owner: ExpressID | string; revision: ExpressID | string; storage: ExpressID | string }
type DonorWire = { stamp: StampWire; schema: number; bom: boolean; rows: number; pin_bytes: number }
type PlanWire = {
  stamp: StampWire
  donor_stamp?: StampWire
  summary: { input_rows: number; output_rows: number; rewritten_rows: number; output_bytes: number; expanded_products: number; omitted_relationships?: number; ignored_ids: number }
  conflict: (Omit<IfcTransformConflict, 'entity' | 'holder' | 'blockingHolder'> & {
    entity: ExpressID | string; holder: ExpressID | string | null; blocking_holder: ExpressID | string | null
  }) | null
  expansions: ExpansionWire[]
  expansions_truncated?: boolean
  omissions?: OmissionWire[]
  omissions_truncated?: boolean
  conflict_side?: IfcTransformConflict['side'] | null
  conflict_holder_side?: IfcTransformConflict['holderSide'] | null
  mapping_count?: number
  guid_change_count?: number
  scratch_peak: number
  pin_bytes?: number
}
type ResultWire = { emitted_bytes: number; digest: string; digest_algorithm: IfcTransformResult['digestAlgorithm']; scratch_peak: number; pin_bytes?: number }

const CONTROL = { start: 1, next: 2, accept: 3, finish: 4, cancel: 5, release: 6, expansions: 7, mappings: 8, guidChanges: 9, omissions: 10 } as const
const RELAY = { donor_open: 1, donor_next: 2, donor_check: 3, donor_close: 4, target_open: 5, target_add: 6, target_plan: 7, single_open: 8, single_step: 9 } as const

export type TransformCall =
  | { op: 'plan'; view: number; input: Uint8Array }
  | { op: 'start'; view: number; id: number; chunkBytes: number }
  | { op: 'expansions' | 'omissions' | 'mappings' | 'guidChanges'; id: number; offset: number; limit: number }
  | { op: 'relay'; action: keyof typeof RELAY; id?: number; view?: number; input?: Uint8Array; batch?: boolean }
  | { op: 'next' | 'accept' | 'finish' | 'cancel' | 'release'; id: number }
export type TransformReply =
  | { op: 'plan'; id: number; report: PlanWire }
  | { op: 'next'; chunk?: Uint8Array }
  | { op: 'finish'; report: ResultWire }
  | { op: 'expansions'; items: ExpansionWire[] }
  | { op: 'omissions'; items: OmissionWire[] }
  | { op: 'mappings'; items: MappingWire[] }
  | { op: 'guidChanges'; items: GuidChangeWire[] }
  | { op: 'relay'; id: number; bytes: Uint8Array }
  | { op: 'start' | 'accept' | 'cancel' | 'release' }

export function dispatchTransform(model: object, call: TransformCall): TransformReply {
  const { raw, handle } = modelReadViewAccess(model)
  if (call.op === 'plan') {
    const { id, bytes } = raw.transformPlan(handle, call.view, call.input)
    return { op: 'plan', id, report: JSON.parse(decoder.decode(bytes)) as PlanWire }
  }
  if (call.op === 'relay')
    return { op: 'relay', ...raw.transformRelay(handle, call.id ?? 0, RELAY[call.action], call.view ?? 0, call.input ?? new Uint8Array(0)) }
  const first = call.op === 'start' ? call.view : 'offset' in call ? call.offset : 0
  const second = call.op === 'start' ? call.chunkBytes : 'limit' in call ? call.limit : 0
  const bytes = raw.transformControl(handle, call.id, CONTROL[call.op], first, second)
  switch (call.op) {
    case 'next': return bytes.length === 0 ? { op: 'next' } : { op: 'next', chunk: bytes }
    case 'finish': return { op: 'finish', report: JSON.parse(decoder.decode(bytes)) as ResultWire }
    case 'expansions':
    case 'omissions':
    case 'mappings':
    case 'guidChanges':
      return { op: call.op, items: JSON.parse(decoder.decode(bytes)) }
    default: return { op: call.op }
  }
}

function encode(request: Exclude<IfcTransformRequest, { kind: 'merge' }>, expected: IfcViewStamp | undefined, budget: number): { input: Uint8Array; policy: IfcTransformPolicy } {
  const operations = { extract: 1, strip: 2 } as const
  if (request?.kind !== 'extract' && request?.kind !== 'strip') throw new IfcInvalidArgumentError('invalid transform request')
  const products = request.kind === 'extract' ? request.products ?? [] : []
  const branches = request.kind === 'extract' ? request.spatialBranches ?? [] : []
  if (!Array.isArray(products) || !Array.isArray(branches)) throw new IfcInvalidArgumentError('transform selections must be arrays')
  // Keep the original request layout for modules that predate configurable limits.
  const header = budget === defaultMemoryLimit ? 48 : 52
  const selectionBytes = 8 * (products.length + branches.length)
  if (selectionBytes + header > 0xffffffff) throw new IfcInvalidArgumentError('transform selection exceeds the wasm32 transfer size')
  if (selectionBytes > budget) throw memoryLimitError(budget, false)
  const input = new Uint8Array(header + selectionBytes)
  const data = new DataView(input.buffer)
  const operation = operations[request.kind]
  let policy: IfcTransformPolicy
  if (request.kind === 'strip') {
    if (!Array.isArray(request.profiles)) throw new IfcInvalidArgumentError('strip profiles must be an array')
    let flags = 0
    for (const profile of request.profiles) {
      if (profile === 'geometry') flags |= 1
      else if (profile === 'properties') flags |= 2
      else throw new IfcInvalidArgumentError('invalid strip profile')
    }
    if (flags === 0) throw new IfcInvalidArgumentError('select at least one strip profile')
    const profiles: ('geometry' | 'properties')[] = []
    if (flags & 1) profiles.push('geometry')
    if (flags & 2) profiles.push('properties')
    data.setUint32(8, flags, true)
    policy = Object.freeze({ kind: 'strip', profiles: Object.freeze(profiles) })
  } else {
    policy = Object.freeze({ kind: 'extract' })
    data.setUint32(12, products.length, true)
    data.setUint32(16, branches.length, true)
    let offset = header
    for (const ids of [products, branches]) for (const id of ids) {
      const word = typeof id === 'bigint' ? id : Number.isSafeInteger(id) ? BigInt(id) : 0n
      if (word <= 0n || word >= (1n << 64n)) throw new IfcInvalidArgumentError('transform selection requires positive u64 Express IDs')
      data.setBigUint64(offset, word, true)
      offset += 8
    }
  }
  data.setUint32(0, budget === defaultMemoryLimit ? 1 : 2, true)
  if (budget !== defaultMemoryLimit) data.setUint32(48, budget, true)
  data.setUint32(4, operation, true)
  if (expected !== undefined) {
    data.setUint32(20, 1, true)
    writeStamp(data, 24, expected)
  }
  return { input, policy }
}

export interface IfcTransformMethods {
  planTransform(request: IfcTransformRequest, options?: IfcTransformPlanOptions): Promise<IfcTransformPlan>
  writeTransform(plan: IfcTransformPlan, sink: IfcTransformSink, options?: IfcTransformWriteOptions): Promise<IfcTransformResult>
}

type Invoke = (call: TransformCall) => Promise<TransformReply>
type ViewResolver = (view: IfcSessionReadView) => number
type Endpoint = { invoke: Invoke; resolveView: ViewResolver | undefined }
type DonorEndpoint = { endpoint: Endpoint; view: IfcSessionReadView | undefined; expected: IfcViewStamp | undefined }
type DonorLease = { endpoint: Endpoint; id: number; descriptor: DonorWire }
type MergeRequest = Extract<IfcTransformRequest, { kind: 'merge' }>
const endpoints = new WeakMap<IfcTransformMethods['planTransform'], Endpoint>()
const decoder = new TextDecoder()

function stamp(wire: StampWire): IfcViewStamp {
  return Object.freeze({ owner: BigInt(wire.owner), revision: BigInt(wire.revision), storage: BigInt(wire.storage) })
}

function writeStamp(data: DataView, offset: number, value: IfcViewStamp) {
  for (const [index, word] of [value.owner, value.revision, value.storage].entries()) {
    if (typeof word !== 'bigint' || word < 0n || word >= (1n << 64n)) throw new IfcInvalidArgumentError('transform expected stamp requires u64 bigint fields')
    data.setBigUint64(offset + 8 * index, word, true)
  }
}

function viewID(endpoint: Endpoint, view: IfcSessionReadView | undefined, expected?: IfcViewStamp) {
  if (view === undefined) return 0
  if (endpoint.resolveView === undefined || expected !== undefined)
    throw new IfcInvalidArgumentError('a retained input requires a view from this session')
  return endpoint.resolveView(view)
}

function mergeDonor(request: MergeRequest, target: Endpoint): DonorEndpoint {
  const donor = request.donor && endpoints.get(request.donor.planTransform)
  if (!donor || donor === target) throw new IfcInvalidArgumentError('merge requires a distinct donor owner')
  if ((request.joinSpacesAndZones !== undefined && typeof request.joinSpacesAndZones !== 'boolean') ||
    (request.regenerateDonorConflicts !== undefined && typeof request.regenerateDonorConflicts !== 'boolean'))
    throw new IfcInvalidArgumentError('merge policy flags must be boolean')
  if (request.entropy !== undefined && (!request.regenerateDonorConflicts || !(request.entropy instanceof Uint8Array) || request.entropy.length !== 16))
    throw new IfcInvalidArgumentError('merge entropy requires regeneration and exactly 16 bytes')
  return { endpoint: donor, view: request.donorView, expected: request.donorExpected }
}

async function relay(invoke: Invoke, call: Omit<Extract<TransformCall, { op: 'relay' }>, 'op'>) {
  const reply = await invoke({ op: 'relay', ...call })
  if (reply.op !== 'relay') throw new IfcInvalidStateError('unexpected transform relay response')
  return reply
}

function mergeDescriptor(size: number, budget: number) {
  if (budget === defaultMemoryLimit) return new Uint8Array(size)
  const input = new Uint8Array(size + 4)
  new DataView(input.buffer).setUint32(size, budget, true)
  return input
}

async function openDonor(donor: DonorEndpoint, budget: number, replay?: IfcViewStamp): Promise<DonorLease> {
  const id = viewID(donor.endpoint, donor.view, donor.expected)
  const expected = replay ?? donor.expected
  const input = mergeDescriptor(expected === undefined ? 0 : 24, budget)
  if (expected !== undefined) writeStamp(new DataView(input.buffer), 0, expected)
  const reply = await relay(donor.endpoint.invoke, { action: 'donor_open', view: id, input })
  try {
    return { endpoint: donor.endpoint, id: reply.id, descriptor: JSON.parse(decoder.decode(reply.bytes)) as DonorWire }
  } catch (error) {
    await cleanup(donor.endpoint.invoke, { op: 'relay', action: 'donor_close', id: reply.id })
    throw error
  }
}

function targetDescriptor(donor: DonorWire, budget: number, expected?: IfcViewStamp, request?: MergeRequest) {
  const input = mergeDescriptor(80, budget)
  const data = new DataView(input.buffer)
  if (expected !== undefined) {
    writeStamp(data, 0, expected)
    input[51] = 1
  }
  writeStamp(data, 24, stamp(donor.stamp))
  input[48] = donor.schema
  input[49] = Number(donor.bom)
  input[50] = (request?.regenerateDonorConflicts ? 1 : 0) | (request?.entropy === undefined ? 0 : 2) |
    (request?.joinSpacesAndZones ? 4 : 0)
  data.setUint32(52, donor.rows, true)
  if (request?.entropy !== undefined) input.set(request.entropy, 56)
  data.setBigUint64(72, BigInt(donor.pin_bytes), true)
  return input
}

async function donorPages(invoke: Invoke, id: number, donor: DonorLease, options: IfcTransformPlanOptions | IfcTransformWriteOptions) {
  for (let index = 0; ; index++) {
    checkAborted(options.signal)
    const { bytes } = await relay(donor.endpoint.invoke, { action: 'donor_next', id: donor.id })
    if (bytes.length === 0) break
    checkAborted(options.signal)
    const size = bytes.length
    await relay(invoke, { action: 'target_add', id, input: bytes })
    await options.onDonorPage?.({ index, bytes: size })
  }
}

async function finishPlanning(invoke: Invoke, id: number, action: 'single_step' | 'target_plan', options: IfcTransformPlanOptions) {
  let yielded = performance.now()
  let batch = false
  for (;;) {
    checkAborted(options.signal)
    const reply = await relay(invoke, { action, id, batch })
    checkAborted(options.signal)
    if (reply.bytes.length !== 0) return { id: reply.id, report: JSON.parse(decoder.decode(reply.bytes)) as PlanWire }
    batch = true
    await options.onPlanningCheckpoint?.()
    if (performance.now() - yielded >= 25) {
      await new Promise(resolve => setTimeout(resolve, 0))
      yielded = performance.now()
    }
  }
}

async function planSingle(invoke: Invoke, view: number, input: Uint8Array, options: IfcTransformPlanOptions) {
  const { id, bytes } = await relay(invoke, { action: 'single_open', view, input })
  try {
    if (bytes.length !== 0) return { id, report: JSON.parse(decoder.decode(bytes)) as PlanWire }
    return await finishPlanning(invoke, id, 'single_step', options)
  } catch (error) {
    if (id !== 0) await cleanup(invoke, { op: 'release', id })
    throw error
  }
}

async function planPair(target: Endpoint, targetView: number, donor: DonorEndpoint, request: MergeRequest, options: IfcTransformPlanOptions, budget: number) {
  const held = await openDonor(donor, budget)
  let id = 0
  try {
    checkAborted(options.signal)
    const opened = await relay(target.invoke, { action: 'target_open', view: targetView, input: targetDescriptor(held.descriptor, budget, options.expected, request) })
    id = opened.id
    await donorPages(target.invoke, id, held, options)
    const reply = await finishPlanning(target.invoke, id, 'target_plan', options)
    await relay(held.endpoint.invoke, {
      action: 'donor_check', id: held.id,
      ...(reply.report.conflict === null ? {} : { input: Uint8Array.of(1) }),
    })
    return reply
  } catch (error) {
    if (id !== 0) await cleanup(target.invoke, { op: 'release', id })
    throw error
  } finally {
    await cleanup(held.endpoint.invoke, { op: 'relay', action: 'donor_close', id: held.id })
  }
}

async function cleanup(invoke: Invoke, call: TransformCall): Promise<void> {
  try { await invoke(call) } catch { /* The model/worker may already have closed. */ }
}

function memoryLimitError(budget: number, incomplete: boolean, cause?: unknown) {
  const error = new IfcTransformError('MemoryLimit', incomplete, { cause })
  error.message += `. Raise memoryLimitBytes (currently ${budget} bytes) when planning or reduce the input size.`
  return error
}

function failure(error: unknown, incomplete: boolean, budget: number): IfcTransformError {
  if (error instanceof IfcTransformError && error.incomplete === incomplete) return error
  const reason = error instanceof Error ? /transform: ([A-Za-z]+)/.exec(error.message)?.[1] : undefined
  if (reason === 'MemoryLimit') return memoryLimitError(budget, incomplete, error)
  if (reason === 'OutOfMemory' || (!reason && error instanceof IfcOutOfMemoryError)) {
    const failure = new IfcTransformError('OutOfMemory', incomplete, { cause: error })
    failure.message += '. Check available WASM memory and maximumMemoryPages or reduce the input size.'
    return failure
  }
  return new IfcTransformError(reason ?? (incomplete ? 'TransformIncomplete' : 'TransformFailed'), incomplete, { cause: error })
}

function expansionPage(items: ExpansionWire[]): readonly IfcTransformExpansion[] {
  return Object.freeze(items.map(item => Object.freeze({ ...item, entity: BigInt(item.entity), holder: BigInt(item.holder) })))
}

function omissionPage(items: OmissionWire[]): readonly IfcTransformOmission[] {
  return Object.freeze(items.map(item => Object.freeze({
    entity: BigInt(item.entity), keptEntity: BigInt(item.kept_entity), typeName: item.type_name, reason: item.reason,
  })))
}

export function transformMethods(invoke: Invoke, resolveView?: ViewResolver): IfcTransformMethods {
  const endpoint = { invoke, resolveView }
  let plans: WeakMap<IfcTransformPlan, { id: number; view: IfcSessionReadView | undefined; donor: DonorEndpoint | undefined; active: boolean }> | undefined
  const methods: IfcTransformMethods = {
    async planTransform(request, options = {}) {
      const { signal, view, expected, memoryLimitBytes = defaultMemoryLimit } = options
      checkAborted(signal)
      if (!Number.isSafeInteger(memoryLimitBytes) || memoryLimitBytes < 1 || memoryLimitBytes > 0xffffffff)
        throw new IfcInvalidArgumentError('transform memoryLimitBytes must be an integer between 1 and 4294967295')
      const selectedView = viewID(endpoint, view, expected)
      const donor = request?.kind === 'merge' ? mergeDonor(request, endpoint) : undefined
      let policy: IfcTransformPolicy
      let reply: { id: number; report: PlanWire }
      if (request?.kind === 'merge') {
        policy = Object.freeze({
          kind: 'merge', regenerateDonorConflicts: request.regenerateDonorConflicts ?? false,
          joinSpacesAndZones: request.joinSpacesAndZones ?? false,
        })
        // Snapshot policy and entropy before awaiting the donor worker.
        const copied = request.entropy === undefined ? { ...request } : { ...request, entropy: new Uint8Array(request.entropy) }
        reply = await planPair(endpoint, selectedView, donor!, copied, options, memoryLimitBytes).catch(error => { throw failure(error, false, memoryLimitBytes) })
      } else {
        const encoded = encode(request, expected, memoryLimitBytes)
        policy = encoded.policy
        reply = await planSingle(invoke, selectedView, encoded.input, options).catch(error => { throw failure(error, false, memoryLimitBytes) })
      }
      const { id, report } = reply
      try {
        checkAborted(signal)
      } catch (error) {
        if (id !== 0) await cleanup(invoke, { op: 'release', id })
        throw error
      }
      const conflict = report.conflict
      const expansions = expansionPage(id === 0 ? report.expansions.slice(0, 64) : report.expansions)
      const omissionsWire = report.omissions ?? []
      const omissions = omissionPage(id === 0 ? omissionsWire.slice(0, 64) : omissionsWire)
      const omittedRelationships = report.summary.omitted_relationships ?? omissions.length
      const plan: IfcTransformPlan = Object.freeze({
        input: stamp(report.stamp), policy,
        ...(report.donor_stamp === undefined ? {} : { donor: stamp(report.donor_stamp) }),
        inputRows: report.summary.input_rows, outputRows: report.summary.output_rows,
        rewrittenRows: report.summary.rewritten_rows, outputBytes: report.summary.output_bytes,
        expandedProducts: report.summary.expanded_products,
        omittedRelationships,
        ignoredIDs: report.summary.ignored_ids,
        memoryLimitBytes, scratchPeakBytes: report.scratch_peak,
        pinnedBytes: report.pin_bytes ?? 0,
        conflict: conflict === null ? null : Object.freeze({
          kind: conflict.kind, role: conflict.role, min: conflict.min, max: conflict.max,
          entity: BigInt(conflict.entity), holder: conflict.holder === null ? null : BigInt(conflict.holder),
          blockingHolder: conflict.blocking_holder === null ? null : BigInt(conflict.blocking_holder),
          ...(report.conflict_side == null ? {} : { side: report.conflict_side }),
          ...(report.conflict_holder_side == null ? {} : { holderSide: report.conflict_holder_side }),
        }),
        expansions,
        expansionsTruncated: report.expansions_truncated ?? (id === 0 && report.summary.expanded_products > expansions.length),
        omissions,
        omissionsTruncated: report.omissions_truncated ?? (id === 0 && omittedRelationships > omissions.length),
        mappingCount: report.mapping_count ?? 0,
        guidChangeCount: report.guid_change_count ?? 0,
        async readExpansions(offset = 0, limit = 64) {
          checkPage(offset, limit)
          if (id === 0) return Object.freeze(expansions.slice(offset, offset + limit))
          const reply = await invoke({ op: 'expansions', id, offset, limit }).catch(error => { throw failure(error, false, memoryLimitBytes) })
          if (reply.op !== 'expansions') throw new IfcInvalidStateError('unexpected transform expansion page')
          return expansionPage(reply.items)
        },
        async readOmissions(offset = 0, limit = 64) {
          checkPage(offset, limit)
          if (id === 0) return Object.freeze(omissions.slice(offset, offset + limit))
          const reply = await invoke({ op: 'omissions', id, offset, limit }).catch(error => { throw failure(error, false, memoryLimitBytes) })
          if (reply.op !== 'omissions') throw new IfcInvalidStateError('unexpected transform omission page')
          return omissionPage(reply.items)
        },
        async readMappings(offset = 0, limit = 64) {
          checkPage(offset, limit)
          if (plan.mappingCount === 0) return Object.freeze([])
          const reply = await invoke({ op: 'mappings', id, offset, limit }).catch(error => { throw failure(error, false, memoryLimitBytes) })
          if (reply.op !== 'mappings') throw new IfcInvalidStateError('unexpected transform mapping page')
          return Object.freeze(reply.items.map(item => Object.freeze({
            donor: BigInt(item.donor), target: BigInt(item.target), kind: item.kind, metadataDiffers: item.metadata_differs,
            ...(item.metadata_fields?.length ? { metadataFields: Object.freeze(item.metadata_fields) } : {}),
            ...(item.metadata_fields_truncated ? { metadataFieldsTruncated: true } : {}),
          })))
        },
        async readGuidChanges(offset = 0, limit = 64) {
          checkPage(offset, limit)
          if (plan.guidChangeCount === 0) return Object.freeze([])
          const reply = await invoke({ op: 'guidChanges', id, offset, limit }).catch(error => { throw failure(error, false, memoryLimitBytes) })
          if (reply.op !== 'guidChanges') throw new IfcInvalidStateError('unexpected transform GlobalId page')
          return Object.freeze(reply.items.map(item => Object.freeze({ ...item, donor: BigInt(item.donor) })))
        },
        async release() {
          const state = plans?.get(plan)
          if (state === undefined) return
          if (state.active) throw new IfcTransformError('TransformActive', false)
          plans?.delete(plan)
          if (id !== 0) await cleanup(invoke, { op: 'release', id })
        },
        async [Symbol.asyncDispose]() { await plan.release() },
      })
      function checkPage(offset: number, limit: number) {
        if (!plans?.has(plan)) throw new IfcTransformError('UnknownTransform', false)
        if (!Number.isInteger(offset) || offset < 0 || offset > 0xffffffff ||
            !Number.isInteger(limit) || limit < 1 || limit > 256)
          throw new IfcInvalidArgumentError('transform pages require a u32 offset and a limit of 1 to 256')
      }
      plans ??= new WeakMap()
      plans.set(plan, { id, view, donor, active: false })
      return plan
    },
    async writeTransform(plan, sink, options = {}) {
      const { signal, chunkBytes = 256 * 1024 } = options
      const state = plans?.get(plan)
      if (state === undefined) throw new IfcTransformError('UnknownTransform', false)
      if (state.active) throw new IfcTransformError('TransformActive', false)
      if (plan.conflict !== null) throw new IfcTransformError('TransformConflict', false)
      if (typeof sink !== 'function') throw new IfcInvalidArgumentError('transform sink must be a function')
      if (!Number.isInteger(chunkBytes) || chunkBytes < 1 || chunkBytes > 1 << 20)
        throw new IfcInvalidArgumentError('transform chunkBytes must be between 1 and 1048576')
      checkAborted(signal)
      const { id, view, donor } = state
      let started = false
      let held: DonorLease | undefined
      let incomplete = false
      state.active = true
      try {
        const selectedView = viewID(endpoint, view)
        if (donor !== undefined) {
          held = await openDonor(donor, plan.memoryLimitBytes, plan.donor)
          await relay(invoke, { action: 'target_open', id, view: selectedView, input: targetDescriptor(held.descriptor, plan.memoryLimitBytes) })
          started = true
          await donorPages(invoke, id, held, options)
        }
        await invoke({ op: 'start', view: selectedView, id, chunkBytes })
        started = true
        for (;;) {
          checkAborted(signal)
          const reply = await invoke({ op: 'next', id })
          if (reply.op !== 'next') throw new IfcInvalidStateError('unexpected transform chunk')
          checkAborted(signal)
          if (reply.chunk === undefined) break
          incomplete = true
          await sink(reply.chunk)
          checkAborted(signal)
          if (held !== undefined) await relay(held.endpoint.invoke, { action: 'donor_check', id: held.id })
          await invoke({ op: 'accept', id })
        }
        const reply = await invoke({ op: 'finish', id })
        if (reply.op !== 'finish') throw new IfcInvalidStateError('unexpected transform result')
        started = false
        return Object.freeze({
          input: plan.input, ...(plan.donor === undefined ? {} : { donor: plan.donor }), policy: plan.policy, emittedBytes: reply.report.emitted_bytes,
          digest: reply.report.digest, digestAlgorithm: reply.report.digest_algorithm, scratchPeakBytes: reply.report.scratch_peak,
          pinnedBytes: reply.report.pin_bytes ?? 0,
        })
      } catch (error) {
        throw failure(error, incomplete, plan.memoryLimitBytes)
      } finally {
        if (started) await cleanup(invoke, { op: 'cancel', id })
        if (held !== undefined) await cleanup(held.endpoint.invoke, { op: 'relay', action: 'donor_close', id: held.id })
        state.active = false
      }
    },
  }
  endpoints.set(methods.planTransform, endpoint)
  return methods
}
