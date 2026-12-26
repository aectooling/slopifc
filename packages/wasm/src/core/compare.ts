/**
 * M7 C1b browser Compare coordinator over the C1a engine and its v1 DTOs
 * (`docs/plans/ifc-write-edit-m7/compare-v1.md`).
 *
 * Routing. Both endpoints of a comparison live in one WASM owner: a view of
 * the owner's model (`original`, `current` or a retained `IfcSessionReadView`)
 * or a compare store, a second IFC file streamed into the same owner and
 * opened read-only. The engine therefore reads both stores directly; only
 * the summary, bounded pages and value chunks cross to the caller. Two files
 * open as a dedicated session on the first plus a store for the second
 * (`runtime.compare`); a workspace session compares its own views, or a view
 * against a file, with no second parse (`session.compare`).
 *
 * Ingestion streams a `Blob`/`File` in slices of at most 8 MiB with one
 * slice in flight, straight into the store's WASM allocation, so the host
 * never holds a full copy. Pages and value chunks are requested one at a
 * time per report (one page credit), each at most 500 rows or 64 KiB.
 *
 * Cancellation. Before and between owner calls an abort releases the job's
 * stores and leases. During the engine run, a worker session stops it only
 * through a shared cancel flag, which needs `crossOriginIsolated`; otherwise
 * the run completes and its result is released unread. `runtime.compare`
 * owns its session and terminates it on abort.
 *
 * Dispose. `session.dispose()` rejects pending calls at once. With a shared
 * flag (cross-origin isolated), a worker session also raises its dispose
 * flag synchronously, before it posts the `dispose` message. The worker
 * checks the flag right before every progress operation (a slice write, the
 * store open, the engine call, a reply) and the engine polls it (its first
 * check, every 1,024 checks after it, and a last poll before it reports).
 * A worker thread cannot make a check and the operation after it
 * atomic against a flag raised on another thread, so the contract is:
 * - once the worker observes the flag it makes no Compare progress: no new
 *   engine call, slice write or store open, and no success reply;
 * - cleanup still runs and is expected: reading the error, releasing views,
 *   returning a store's region, closing a store or releasing a job that
 *   finished. It is invisible to the caller, whose request already rejected;
 * - an operation that passed its check before the flag was raised may
 *   finish; its reply is discarded by the SDK.
 * Without a shared flag the worker learns of the dispose only when the
 * message arrives: work already in flight may finish until then (a running
 * engine job to completion), its replies are discarded by the SDK, and once
 * the message has arrived the same contract holds.
 */
import { checkCompareRequest } from './option-keys.js'
import { IfcError, IfcInvalidArgumentError, IfcInvalidStateError } from '../errors.js'
import { modelReadViewAccess } from './model-access.js'
import type { IfcCompareAdmission, IfcCompareReservation } from './compare-admission.js'
import { acquireSelectedView, copyViewSelection, decodeReadViewInfo, IfcReadViewError, type IfcSessionReadView, type IfcViewSelector, type IfcViewStamp, type ViewSelection } from './read-view.js'

export const COMPARE_CONTRACT_VERSION = 1
/** The large-pair ingestion slice (viewer plan: at most 8 MiB, one in flight). */
export const COMPARE_INGEST_CHUNK_BYTES = 8 * 1024 * 1024
export const COMPARE_MAX_PAGE_ROWS = 500
export const COMPARE_MAX_VALUE_BYTES = 64 * 1024

export type IfcCompareMode = 'semantic' | 'guid_only'
export type IfcCompareGroupMode = 'same_change'
export type IfcComparePageKind = 'entries' | 'products' | 'groups'
export type IfcCompareCategory = 'attributes' | 'relationships' | 'properties' | 'representation' | 'placement' | 'provenance'
const CATEGORIES: readonly IfcCompareCategory[] = ['attributes', 'relationships', 'properties', 'representation', 'placement', 'provenance']
const SECTIONS = ['entity', 'relationship', 'property', 'representation', 'placement', 'provenance', 'unresolved'] as const
export type IfcCompareSection = typeof SECTIONS[number]
const KINDS = ['added', 'removed', 'type_changed', 'attribute_changed', 'identity_changed', 'membership_changed', 'property_changed', 'property_added', 'property_removed', 'source_changed', 'representation_changed', 'placement_changed', 'header_changed', 'owner_history_changed', 'duplicate_guid', 'invalid_guid', 'unmatched_key', 'unit_mismatch', 'tolerance_unresolved', 'topology_unresolved', 'cycle_unresolved', 'ambiguous', 'over_budget', 'unsupported'] as const
export type IfcCompareKind = typeof KINDS[number]
const STATUSES = ['added', 'removed', 'changed', 'unresolved'] as const
export type IfcCompareProductStatus = typeof STATUSES[number]

/** C1a `types.Limits`; omitted or 0 fields keep the engine default. */
export interface IfcCompareLimits {
  /** Node, edge and leaf visits across evidence hashing and descent. Default: 0 (unbounded). */
  readonly work?: number
  /** Owner-local shared subgraph digest memo entries per side. Default: 1,048,576. */
  readonly memoEntries?: number
  /** Maximum retained unresolved entries; further issues are counted only. Default: 10,000. */
  readonly issues?: number
  /** Paired node, edge or leaf visits for tolerance and mismatch descent. Default: 4,194,304 (scales at 32 per paired root). */
  readonly toleranceVisits?: number
  /** Typed tolerance-path payload bytes charged during descent. Default: 128 MiB (scales at 512 bytes per paired root). */
  readonly tolerancePayloadBytes?: number
  /** Recursion depth bound for anonymous subgraphs; deeper scopes are over_budget. Default: 192. */
  readonly depth?: number
  /** Default rows per page (up to 500). Default: 50. */
  readonly pageRows?: number
  /** Maximum bytes retained in each STEP value preview. Default: 4,096. */
  readonly previewBytes?: number
  /** Root descriptors per side before `capacity_exceeded`. Default: 0 (unbounded). */
  readonly roots?: number
  /** Same-base fast path: marked rows before overflowing to the full comparison. Default: 1,048,576. */
  readonly walkRows?: number
  /** Same-base fast path: upward walk passes before overflowing to the full comparison. Default: 16. */
  readonly walkPasses?: number
}

export interface IfcCompareOptions {
  readonly version?: 1
  readonly mode?: IfcCompareMode
  /** Absent selects the mode default (semantic: every category but provenance). */
  readonly categories?: readonly IfcCompareCategory[]
  /** Override in [0, 0.001] metres. */
  readonly geometryToleranceMetres?: number
  readonly limits?: IfcCompareLimits
  /** `off` forces the full two-owner path. */
  readonly fastPath?: 'auto' | 'off'
  /** Request a first-page report for a large same-base comparison. */
  readonly head?: boolean
  /** Collapse identical changes in core memory (`'same_change'`). */
  readonly group?: IfcCompareGroupMode
  /**
   * Cap on every byte the WASM job requests, the result included. Over it
   * the run refuses with `capacity_exceeded` (phase `compare`). An
   * `admission` derives a tighter cap from the pair allowance.
   */
  readonly maxScratchBytes?: number
  readonly signal?: AbortSignal
  readonly admission?: IfcCompareAdmission
  /** The admission's resident key of this session's model, charged once. */
  readonly residentKey?: string
  /** Fault injection: cancel once this much engine work is charged. */
  readonly cancelAtWork?: number
}

/** A file streamed into the owner as a compare store. */
export interface IfcCompareFile {
  readonly file: Blob | ArrayBuffer | Uint8Array
  readonly name?: string
  /** Cap on the bytes its index requests (0 or absent: none). */
  readonly maxIndexBytes?: number
}

/** A second file kept open in a session's owner (`session.openCompareStore`). */
export interface IfcCompareStore extends AsyncDisposable {
  readonly id: number
  readonly info: IfcCompareStoreInfo
  readonly ingest: IfcCompareIngest
  readonly name: string
  /** Close the store; reports that hold it keep it until they are released. */
  close(): Promise<void>
}

export type IfcCompareEndpoint =
  | IfcViewSelector
  | { readonly at: IfcViewSelector; readonly expected?: IfcViewStamp; readonly name?: string }
  /** A read view of this session (`session.acquireReadView`); another session's view is `wrong_owner`. */
  | { readonly view: IfcSessionReadView; readonly name?: string }
  | IfcCompareFile
  | { readonly store: IfcCompareStore }

export interface IfcSessionCompareRequest extends IfcCompareOptions {
  readonly from: IfcCompareEndpoint
  readonly to: IfcCompareEndpoint
}

export type IfcCompareErrorReason =
  | 'capacity_exceeded' | 'cancelled' | 'closed_model' | 'endpoint_expired' | 'invalid_cursor'
  | 'unsupported_version' | 'invalid_argument' | 'unknown_handle' | 'unknown_entity' | 'parse' | 'unsupported' | 'wrong_owner'
export type IfcComparePhase = 'admission' | 'first_open' | 'second_open' | 'root_join' | 'compare'

/** A Compare refusal. `reason` names the native condition, `phase` where it stopped. */
export class IfcCompareError extends IfcInvalidStateError {
  readonly reason: IfcCompareErrorReason
  phase?: IfcComparePhase
  constructor(reason: IfcCompareErrorReason, message: string, options?: ErrorOptions & { phase?: IfcComparePhase }) {
    super(message, options)
    this.reason = reason
    if (options?.phase !== undefined) this.phase = options.phase
  }
}

const REASONS: Record<string, IfcCompareErrorReason> = {
  CapacityExceeded: 'capacity_exceeded', OutOfMemory: 'capacity_exceeded', PinCapacity: 'capacity_exceeded', ResourceLimit: 'capacity_exceeded',
  Cancelled: 'cancelled', ClosedModel: 'closed_model', EndpointExpired: 'endpoint_expired', InvalidCursor: 'invalid_cursor',
  UnsupportedVersion: 'unsupported_version', InvalidArgument: 'invalid_argument', MissingEntropy: 'invalid_argument',
  UnknownView: 'unknown_handle', UnknownStore: 'unknown_handle', UnknownJob: 'unknown_handle',
  UnknownEntity: 'unknown_entity', MissingAttribute: 'unknown_entity',
  UnknownSchema: 'parse', UnknownEntityType: 'parse', DuplicateId: 'parse', WrongOwner: 'wrong_owner',
}

/** Map a native `compare: <Name>` failure, local or restored from the worker. */
export function compareError(error: unknown, phase?: IfcComparePhase): unknown {
  if (error instanceof IfcCompareError) {
    if (phase !== undefined && error.phase === undefined) error.phase = phase
    return error
  }
  if (!(error instanceof IfcError)) return error
  const name = /(?:compare|view): ([A-Za-z]+)/.exec(error.message)?.[1]
  const reason = name === undefined ? undefined : REASONS[name]
  if (reason === undefined) return error
  return new IfcCompareError(reason, error.message, { cause: error, ...(phase === undefined ? {} : { phase }) })
}

function aborted(signal: AbortSignal | undefined): void {
  if (signal?.aborted) throw signal.reason ?? new DOMException('compare aborted', 'AbortError')
}

// ---------------------------------------------------------------------------
// Request codec

/** The wire form of a run request: plain numbers only, copied across the worker. */
export interface CompareRunWire {
  readonly mode: 0 | 1
  readonly categories: number
  readonly flags: number
  readonly tolerance: number
  readonly work: number
  readonly toleranceVisits: number
  readonly tolerancePayloadBytes: number
  readonly roots: number
  readonly walkRows: number
  readonly cancelAtWork: number
  readonly scratchLimitBytes: number
  readonly memoEntries: number
  readonly issues: number
  readonly depth: number
  readonly pageRows: number
  readonly previewBytes: number
  readonly walkPasses: number
}

const FLAG_TOLERANCE = 1, FLAG_FAST_PATH_OFF = 2, FLAG_HOST_POLL = 4, FLAG_HEAD = 8, FLAG_GROUP_SAME_CHANGE = 16
const DEFAULT_CATEGORIES = 0xffffffff

function count(value: unknown, what: string, max = Number.MAX_SAFE_INTEGER): number {
  if (value === undefined) return 0
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 0 || value > max) {
    throw new IfcInvalidArgumentError(max < Number.MAX_SAFE_INTEGER ? `${what} must be an integer from 0 to ${max}` : `${what} must be a non-negative integer`)
  }
  return value
}

function pageRowsOption(value: unknown): number {
  if (value === undefined) return 0
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 1 || value > COMPARE_MAX_PAGE_ROWS) {
    throw new IfcInvalidArgumentError(`rows must be 1 to ${COMPARE_MAX_PAGE_ROWS}`)
  }
  return value
}

/** Validate and copy options into the wire form. Throws before any I/O. */
export function encodeCompareOptions(options: IfcSessionCompareRequest | IfcFileCompareRequest): CompareRunWire {
  checkCompareRequest(options)
  const version: unknown = options.version
  if (version !== undefined && version !== 1) throw new IfcCompareError('unsupported_version', `compare: UnsupportedVersion (${String(version)})`)
  const mode: unknown = options.mode ?? 'semantic'
  if (mode !== 'semantic' && mode !== 'guid_only') throw new IfcInvalidArgumentError('mode must be semantic or guid_only')
  let categories = DEFAULT_CATEGORIES
  if (options.categories !== undefined) {
    if (!Array.isArray(options.categories)) throw new IfcInvalidArgumentError('categories must be an array')
    categories = 0
    for (const category of options.categories as unknown[]) {
      const index = CATEGORIES.indexOf(category as IfcCompareCategory)
      if (index < 0) throw new IfcInvalidArgumentError(`unknown compare category ${String(category)}`)
      categories |= 1 << index
    }
  }
  let flags = 0, tolerance = 0
  if (options.geometryToleranceMetres !== undefined) {
    const value: unknown = options.geometryToleranceMetres
    if (typeof value !== 'number' || !Number.isFinite(value) || value < 0 || value > 0.001) throw new IfcInvalidArgumentError('geometryToleranceMetres must be in [0, 0.001]')
    flags |= FLAG_TOLERANCE
    tolerance = value
  }
  const fastPath: unknown = options.fastPath ?? 'auto'
  if (fastPath !== 'auto' && fastPath !== 'off') throw new IfcInvalidArgumentError('fastPath must be auto or off')
  if (fastPath === 'off') flags |= FLAG_FAST_PATH_OFF
  if (options.head !== undefined && typeof options.head !== 'boolean') throw new IfcInvalidArgumentError('head must be a boolean')
  if (options.head) flags |= FLAG_HEAD
  if (options.group !== undefined) {
    if (options.group !== 'same_change') throw new IfcInvalidArgumentError('group must be same_change')
    flags |= FLAG_GROUP_SAME_CHANGE
  }
  const limits = options.limits ?? {}
  if (typeof limits !== 'object' || limits === null) throw new IfcInvalidArgumentError('limits must be an object')
  const u32 = 0xffffffff
  const pageRows = count(limits.pageRows, 'limits.pageRows', COMPARE_MAX_PAGE_ROWS)
  return {
    mode: mode === 'guid_only' ? 1 : 0, categories, flags, tolerance,
    work: count(limits.work, 'limits.work'),
    toleranceVisits: count(limits.toleranceVisits, 'limits.toleranceVisits'),
    tolerancePayloadBytes: count(limits.tolerancePayloadBytes, 'limits.tolerancePayloadBytes'),
    roots: count(limits.roots, 'limits.roots'),
    walkRows: count(limits.walkRows, 'limits.walkRows'),
    cancelAtWork: count(options.cancelAtWork, 'cancelAtWork'),
    scratchLimitBytes: count(options.maxScratchBytes, 'maxScratchBytes'),
    memoEntries: count(limits.memoEntries, 'limits.memoEntries', u32),
    issues: count(limits.issues, 'limits.issues', u32),
    depth: count(limits.depth, 'limits.depth', u32),
    pageRows,
    previewBytes: count(limits.previewBytes, 'limits.previewBytes', u32),
    walkPasses: count(limits.walkPasses, 'limits.walkPasses', u32),
  }
}

/**
 * One endpoint on the worker wire. A numeric handle never travels alone:
 * view IDs and store IDs restart at 1 in every owner, so each carries the
 * stamp (or owner identity) the owner checks before binding (`wrong_owner`).
 */
export type CompareEndpointWire =
  | ViewSelection
  | { readonly kind: 'view'; readonly view: number; readonly stamp: IfcViewStamp }
  | { readonly kind: 'store'; readonly store: number; readonly owner: bigint }

/** The 144-byte `RequestV1` (names are staged by the raw adapter). */
export function encodeRunRequest(wire: CompareRunWire, endpoints: readonly [{ kind: 1 | 2; id: number }, { kind: 1 | 2; id: number }], poll: boolean): Uint8Array {
  const bytes = new Uint8Array(144)
  const view = new DataView(bytes.buffer)
  const big = (offset: number, value: number) => view.setBigUint64(offset, BigInt(value), true)
  view.setUint32(0, 1, true)
  view.setUint32(4, 144, true)
  view.setUint32(8, wire.mode, true)
  view.setUint32(12, wire.categories >>> 0, true)
  view.setUint32(16, wire.flags | (poll ? FLAG_HOST_POLL : 0), true)
  view.setFloat64(24, wire.tolerance, true)
  big(32, wire.work); big(40, wire.toleranceVisits); big(48, wire.tolerancePayloadBytes); big(56, wire.roots)
  big(64, wire.walkRows); big(72, wire.cancelAtWork); big(80, wire.scratchLimitBytes)
  view.setUint32(88, wire.memoEntries, true)
  view.setUint32(92, wire.issues, true)
  view.setUint32(96, wire.depth, true)
  view.setUint32(100, wire.pageRows, true)
  view.setUint32(104, wire.previewBytes, true)
  view.setUint32(108, wire.walkPasses, true)
  endpoints.forEach((endpoint, index) => {
    view.setUint32(112 + index * 16, endpoint.kind, true)
    view.setUint32(116 + index * 16, endpoint.id, true)
  })
  return bytes
}

export interface IfcComparePageFilter {
  /** Entry pages. */
  readonly section?: IfcCompareSection
  readonly kind?: IfcCompareKind
  /** Report-scoped product key: only that product's entries. */
  readonly product?: number
  /** Side-local key: rows whose locator on `side` has Express ID `id`. */
  readonly side?: 'from' | 'to'
  readonly id?: bigint | number
  /** Product pages. */
  readonly status?: IfcCompareProductStatus
  readonly category?: IfcCompareCategory
}

export interface ComparePageWire {
  readonly kind: 1 | 2 | 3
  readonly rows: number
  readonly section: number
  readonly entryKind: number
  readonly product: number
  readonly side: number
  readonly status: number
  readonly category: number
  readonly id: bigint
}

export function encodePageOptions(kind: IfcComparePageKind, filter: IfcComparePageFilter = {}, rows?: number): ComparePageWire {
  if (kind !== 'entries' && kind !== 'products' && kind !== 'groups') throw new IfcInvalidArgumentError('page kind must be entries, products or groups')
  const index = <T extends string>(values: readonly T[], value: T | undefined, what: string) => {
    if (value === undefined) return -1
    const at = values.indexOf(value)
    if (at < 0) throw new IfcInvalidArgumentError(`unknown ${what} ${String(value)}`)
    return at
  }
  const product = filter.product === undefined ? -1 : count(filter.product, 'filter.product', 0xffffffff)
  if (filter.side === undefined && filter.id !== undefined) throw new IfcInvalidArgumentError('filter.id requires filter.side')
  let id = 0n
  if (filter.side !== undefined) {
    const raw = filter.id
    id = typeof raw === 'bigint' ? raw : typeof raw === 'number' && Number.isSafeInteger(raw) ? BigInt(raw) : -1n
    if (id <= 0n || id >= 1n << 64n) throw new IfcInvalidArgumentError('filter.id must be a positive Express ID with filter.side')
  }
  return {
    kind: kind === 'entries' ? 1 : kind === 'products' ? 2 : 3,
    rows: pageRowsOption(rows),
    section: index(SECTIONS, filter.section, 'section'),
    entryKind: index(KINDS, filter.kind, 'entry kind'),
    product,
    side: filter.side === undefined ? -1 : index(['from', 'to'] as const, filter.side, 'side'),
    status: index(STATUSES, filter.status, 'status'),
    category: index(CATEGORIES, filter.category, 'category'),
    id,
  }
}

function encodePageRequest(wire: ComparePageWire): Uint8Array {
  const bytes = new Uint8Array(56)
  const view = new DataView(bytes.buffer)
  view.setUint32(0, 1, true)
  view.setUint32(4, 56, true)
  view.setUint32(8, wire.kind, true)
  view.setUint32(12, wire.rows, true)
  view.setInt32(16, wire.section, true)
  view.setInt32(20, wire.entryKind, true)
  view.setBigInt64(24, BigInt(wire.product), true)
  view.setInt32(32, wire.side, true)
  view.setInt32(36, wire.status, true)
  view.setInt32(40, wire.category, true)
  view.setBigUint64(48, wire.id, true)
  return bytes
}

// ---------------------------------------------------------------------------
// Owner-side dispatch (in-process or in the parser worker)

export interface IfcCompareStoreInfo {
  readonly id: number
  readonly owner: bigint
  readonly schema: string
  readonly utf8Bom: boolean
  readonly liveRows: number
  readonly sourceBytes: number
  readonly regionBytes: number
  readonly indexBytes: number
  readonly indexPeakBytes: number
  readonly openMs: number
  /** SHA-256 of the source bytes, lowercase hex. */
  readonly digest: string
}

export interface IfcCompareIngest {
  readonly bytes: number
  readonly chunks: number
  readonly maxChunkBytes: number
  /** Host time reading and copying the slices into WASM. */
  readonly streamMs: number
  /** Native open (index, ID order, digest). */
  readonly openMs: number
  /** Owner linear memory before and after, in bytes. */
  readonly memoryBefore: number
  readonly memoryAfter: number
}

const JOB_STATUS = ['complete', 'partial', 'schema_mismatch', 'head'] as const

export interface IfcCompareJobInfo {
  readonly job: number
  readonly status: typeof JOB_STATUS[number]
  readonly entries: number | null
  readonly products: number | null
  /** Requested high water of the job (scratch and result). */
  readonly peakBytes: number
  readonly retainedBytes: number
  /** Engine run on the owner's clock, and the model source digest within it. */
  readonly runMs: number
  readonly digestMs: number
  readonly memoryBefore: number
  readonly memoryAfter: number
}

export interface IfcCompareOwnerStats {
  readonly stores: number
  readonly jobs: number
  readonly regionBytes: number
  readonly indexBytes: number
  readonly jobBytes: number
  /** Owner linear memory, in bytes. */
  readonly memoryBytes: number
  readonly storesOpened: number
  readonly jobsRun: number
  readonly jobsCancelled: number
  readonly refusedCapacity: number
}

export type CompareCall = (
  | { op: 'openStore'; source: Blob | ArrayBuffer | Uint8Array; limitBytes: number; chunkBytes: number; cancel?: SharedArrayBuffer }
  | { op: 'closeStore'; store: number }
  | { op: 'run'; request: CompareRunWire; from: CompareEndpointWire; to: CompareEndpointWire; names: [string, string]; cancel?: SharedArrayBuffer }
  | { op: 'summary'; job: number; contentOnly: boolean }
  | { op: 'page'; job: number; request: ComparePageWire; cursor?: string }
  | { op: 'value'; job: number; side: 0 | 1; id: bigint; attribute: number; offset: number; length: number }
  | { op: 'release'; job: number }
  | { op: 'stats' }
) & {
  /** A worker session's dispose flag (shared; raised by `dispose()` before its message). */
  closing?: SharedArrayBuffer
}
export type CompareCallResult =
  | { op: 'openStore'; info: IfcCompareStoreInfo; ingest: IfcCompareIngest }
  | { op: 'closeStore' | 'release' }
  | { op: 'run'; info: IfcCompareJobInfo }
  | { op: 'summary' | 'page'; json: string }
  | { op: 'value'; bytes: Uint8Array }
  | { op: 'stats'; stats: IfcCompareOwnerStats }

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('')
}

function decodeStoreInfo(bytes: Uint8Array): IfcCompareStoreInfo {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const word = (offset: number) => Number(view.getBigUint64(offset, true))
  const schema = bytes.subarray(104, 120)
  const end = schema.indexOf(0)
  return {
    id: view.getUint32(8, true), utf8Bom: view.getUint32(12, true) === 1, owner: view.getBigUint64(16, true),
    liveRows: word(24), sourceBytes: word(32), regionBytes: word(40), indexBytes: word(48), indexPeakBytes: word(56),
    openMs: word(64) / 1e6, digest: hex(bytes.subarray(72, 104)),
    schema: new TextDecoder().decode(end < 0 ? schema : schema.subarray(0, end)),
  }
}

function decodeJobInfo(bytes: Uint8Array): Omit<IfcCompareJobInfo, 'memoryBefore' | 'memoryAfter'> & { pagesBefore: number; pagesAfter: number } {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const word = (offset: number) => Number(view.getBigUint64(offset, true))
  const status = JOB_STATUS[view.getUint32(12, true)] ?? 'partial'
  return {
    job: view.getUint32(8, true), status,
    entries: status === 'head' ? null : word(16), products: status === 'head' ? null : word(24),
    peakBytes: word(32), retainedBytes: word(40),
    runMs: word(48) / 1e6, digestMs: word(56) / 1e6,
    pagesBefore: view.getUint32(64, true), pagesAfter: view.getUint32(68, true),
  }
}

function decodeOwnerStats(bytes: Uint8Array, memoryBytes: number): IfcCompareOwnerStats {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const word = (offset: number) => Number(view.getBigUint64(offset, true))
  return {
    stores: view.getUint32(8, true), jobs: view.getUint32(12, true),
    regionBytes: word(16), indexBytes: word(24), jobBytes: word(32),
    memoryBytes, storesOpened: word(48), jobsRun: word(56), jobsCancelled: word(64), refusedCapacity: word(72),
  }
}

function sourceLength(source: Blob | ArrayBuffer | Uint8Array): number {
  if (source instanceof Uint8Array) return source.byteLength
  if (source instanceof ArrayBuffer) return source.byteLength
  if (typeof Blob !== 'undefined' && source instanceof Blob) return source.size
  throw new IfcInvalidArgumentError('a compare file must be a Blob, File, ArrayBuffer or Uint8Array')
}

function flagSet(cancel: SharedArrayBuffer | undefined): boolean {
  return cancel !== undefined && Atomics.load(new Int32Array(cancel), 0) !== 0
}

/** True once the session that sent `call` has raised its dispose flag. */
export function compareCallDisposed(call: CompareCall): boolean {
  return flagSet(call.closing)
}

/** A one-word shared flag, when the page may share memory with a worker. */
export function createSharedFlag(): SharedArrayBuffer | undefined {
  if (typeof SharedArrayBuffer === 'undefined') return undefined
  if (typeof crossOriginIsolated !== 'undefined' && !crossOriginIsolated) return undefined
  try { return new SharedArrayBuffer(4) } catch { return undefined }
}

export function raiseSharedFlag(flag: SharedArrayBuffer | undefined): void {
  if (flag !== undefined) Atomics.store(new Int32Array(flag), 0, 1)
}

/**
 * Run one Compare call against an open model's owner. Queued by the session
 * (in-process or in the worker), so a pin snapshots committed state.
 */
export async function dispatchCompare(model: object, call: CompareCall, received: () => boolean = notClosing): Promise<CompareCallResult> {
  // A dispose that has arrived (worker), or whose shared flag is raised,
  // preempts queued Compare work: no WASM call is made for it.
  const closing = () => received() || flagSet(call.closing)
  if (closing()) throw closedDuringCompare()
  const { raw, handle } = modelReadViewAccess(model)
  if (!raw.compareSupported()) throw new IfcCompareError('unsupported', 'compare: this WASM binary has no Compare exports')
  try {
    switch (call.op) {
      case 'openStore': return await openStore(model, raw, call, closing)
      case 'closeStore': raw.compareStoreClose(call.store); return { op: 'closeStore' }
      case 'run': {
        if (flagSet(call.cancel)) throw new IfcCompareError('cancelled', 'compare: Cancelled (before the run)')
        const temporary: number[] = []
        try {
          const bind = (endpoint: CompareEndpointWire): { kind: 1 | 2; id: number } => {
            switch (endpoint.kind) {
              case 'store': {
                const info = decodeStoreInfo(raw.compareStoreInfo(endpoint.store))
                if (info.owner !== endpoint.owner) throw new IfcCompareError('wrong_owner', 'compare: WrongOwner (a compare store of another owner)')
                return { kind: 2, id: endpoint.store }
              }
              case 'view': {
                // The worker is the owner lock: the stamp read here is the one the run binds.
                let stamp: IfcViewStamp
                try { stamp = decodeReadViewInfo(raw.viewInfo(handle, endpoint.view)).stamp } catch (error) {
                  throw new IfcCompareError('unknown_handle', 'compare: UnknownView (a released view handle)', { cause: error })
                }
                if (stamp.owner !== endpoint.stamp.owner || stamp.revision !== endpoint.stamp.revision || stamp.storage !== endpoint.stamp.storage) {
                  throw new IfcCompareError('wrong_owner', 'compare: WrongOwner (the view handle names another pin in this owner)')
                }
                return { kind: 1, id: endpoint.view }
              }
              case 'alias': case 'revision': case 'named': {
                let view: number
                try { view = acquireSelectedView(raw, handle, endpoint) } catch (error) {
                  if (error instanceof IfcReadViewError && error.reason === 'unsupported') {
                    throw new IfcCompareError('unsupported', error.message, { cause: error })
                  }
                  throw error
                }
                temporary.push(view)
                return { kind: 1, id: view }
              }
            }
          }
          const endpoints = [bind(call.from), bind(call.to)] as const
          // The engine polls both flags: an abort's and the session's dispose.
          const poll = call.cancel === undefined && call.closing === undefined ? undefined : () => {
            ingestProbe?.poll?.()
            return flagSet(call.cancel) || closing()
          }
          const memoryBefore = raw.memoryBytes()
          const encoded = encodeRunRequest(call.request, endpoints, poll !== undefined)
          // The last check before the engine call; the temporary views are
          // released below either way (cleanup).
          if (closing()) throw closedDuringCompare()
          let job: number
          try {
            job = raw.compareRun(handle, encoded, call.names, poll)
          } catch (error) {
            if (closing()) throw closedDuringCompare(error)
            throw error
          }
          // The run passed its check before the flag went up and finished:
          // release the job (cleanup) and report nothing.
          if (closing()) {
            try { raw.compareRelease(job) } catch { /* closed with the model */ }
            throw closedDuringCompare()
          }
          const decoded = decodeJobInfo(raw.compareJobInfo(job))
          const { pagesBefore: _before, pagesAfter: _after, ...info } = decoded
          return { op: 'run', info: { ...info, memoryBefore, memoryAfter: raw.memoryBytes() } }
        } finally {
          // The job holds its own view leases.
          for (const view of temporary) { try { raw.viewRelease(handle, view) } catch { /* closed with the model */ } }
        }
      }
      case 'summary': return { op: 'summary', json: raw.compareSummary(call.job, call.contentOnly) }
      case 'page': return { op: 'page', json: raw.comparePage(call.job, encodePageRequest(call.request), call.cursor) }
      case 'value': return { op: 'value', bytes: raw.compareValue(call.job, call.side, call.id, call.attribute, BigInt(call.offset), call.length) }
      case 'release': raw.compareRelease(call.job); return { op: 'release' }
      case 'stats': return { op: 'stats', stats: decodeOwnerStats(raw.compareStats(), raw.memoryBytes()) }
    }
  } catch (error) {
    throw compareError(error)
  }
}

type Raw = ReturnType<typeof modelReadViewAccess>['raw']

const notClosing = () => false

function closedDuringCompare(cause?: unknown): IfcCompareError {
  return new IfcCompareError('closed_model', 'compare: ClosedModel (the session closed during ingestion)', cause === undefined ? undefined : { cause })
}

/**
 * The owner's raw adapter, or `closed_model` once its model has closed or a
 * dispose has arrived (`closing`, set by the worker on receipt, before the
 * queued dispose runs).
 */
function liveOwner(model: object, closing: () => boolean): Raw {
  if (closing()) throw closedDuringCompare()
  try { return modelReadViewAccess(model).raw } catch (error) { throw closedDuringCompare(error) }
}

/** Test probe of ingestion (`setCompareIngestProbe`): counts WASM writes and store opens. */
let ingestProbe: CompareIngestProbe | undefined
/** @internal Test-only probe: slice writes, store opens and engine polls. */
export interface CompareIngestProbe { write?(): void; open?(): void; poll?(): void }
/** @internal Test-only: observe slice writes, store opens and engine polls in this module instance. */
export function setCompareIngestProbe(probe: CompareIngestProbe | undefined): void { ingestProbe = probe }

/**
 * Stream a store into the owner. Each slice is awaited, so the session may
 * close or the caller abort meanwhile: both are checked after every slice
 * and before the open, and the reservation is returned on either.
 */
async function openStore(model: object, raw: Raw, call: Extract<CompareCall, { op: 'openStore' }>, closing: () => boolean): Promise<CompareCallResult> {
  // Return the reservation through a live owner (cleanup, also once a
  // dispose is observed); a closed model's instance goes with it.
  const free = (ptr: number, length: number) => {
    try { modelReadViewAccess(model).raw.compareSourceFree(ptr, length) } catch { /* the owner is gone */ }
  }
  const length = sourceLength(call.source)
  if (length === 0) throw new IfcInvalidArgumentError('a compare file is empty')
  const chunk = Math.max(64 * 1024, Math.min(call.chunkBytes, COMPARE_INGEST_CHUNK_BYTES))
  const memoryBefore = raw.memoryBytes()
  const ptr = raw.compareSourceAlloc(length)
  let chunks = 0, maxChunk = 0
  const started = performance.now()
  try {
    for (let offset = 0; offset < length; offset += chunk) {
      if (flagSet(call.cancel)) throw new IfcCompareError('cancelled', 'compare: Cancelled (during ingestion)')
      const end = Math.min(length, offset + chunk)
      const source = call.source
      const bytes = source instanceof Uint8Array ? source.subarray(offset, end)
        : source instanceof ArrayBuffer ? new Uint8Array(source, offset, end - offset)
        : new Uint8Array(await source.slice(offset, end).arrayBuffer())
      if (bytes.byteLength !== end - offset) throw new IfcCompareError('parse', `compare: a file slice returned ${bytes.byteLength} bytes, expected ${end - offset}`)
      if (flagSet(call.cancel)) throw new IfcCompareError('cancelled', 'compare: Cancelled (during ingestion)')
      // Memory may have grown between slices; the raw adapter rebinds.
      liveOwner(model, closing).compareSourceWrite(ptr, offset, bytes)
      ingestProbe?.write?.()
      chunks += 1
      maxChunk = Math.max(maxChunk, bytes.byteLength)
    }
  } catch (error) {
    free(ptr, length)
    throw error
  }
  const streamMs = performance.now() - started
  // The last check before the open: an abort or dispose returns the region.
  let owner: Raw
  try {
    if (flagSet(call.cancel)) throw new IfcCompareError('cancelled', 'compare: Cancelled (before the store open)')
    owner = liveOwner(model, closing)
  } catch (error) {
    free(ptr, length)
    throw error
  }
  // The open adopts the region on success and releases it on failure.
  ingestProbe?.open?.()
  const info = decodeStoreInfo(owner.compareStoreOpen(ptr, length, BigInt(call.limitBytes)))
  // The open passed its check before the flag went up: close the store
  // (cleanup) and report nothing.
  if (closing()) {
    try { owner.compareStoreClose(info.id) } catch { /* closed with the model */ }
    throw closedDuringCompare()
  }
  return {
    op: 'openStore', info,
    ingest: { bytes: length, chunks, maxChunkBytes: maxChunk, streamMs, openMs: info.openMs, memoryBefore, memoryAfter: raw.memoryBytes() },
  }
}

/** Copy a call before it crosses the worker boundary (Blobs are references, not copies). */
/**
 * Release every Compare job and store of a model's owner (session close).
 * Stores hold their whole source; they must not outlive the session.
 */
export function releaseCompareOwner(model: object): void {
  try {
    const { raw } = modelReadViewAccess(model)
    if (raw.compareSupported()) raw.compareReset()
  } catch { /* already closed: the instance goes with it */ }
}

export function copyCompareCall(call: CompareCall): CompareCall {
  if (call.op === 'openStore') return { ...call }
  if (call.op === 'run') return { ...call, request: { ...call.request }, from: { ...call.from }, to: { ...call.to }, names: [...call.names] as [string, string] }
  // The dispose flag is shared, never copied.
  const { closing, ...rest } = call
  const copy = structuredClone(rest) as CompareCall
  return closing === undefined ? copy : { ...copy, closing }
}

export function compareTransferables(result: CompareCallResult): ArrayBuffer[] {
  return result.op === 'value' && result.bytes.buffer instanceof ArrayBuffer ? [result.bytes.buffer] : []
}

// ---------------------------------------------------------------------------
// Caller side: the report

export interface IfcCompareGroupDeltaItem {
  readonly item: string
  readonly count: number
}

export interface IfcCompareGroupDelta {
  readonly removed: readonly IfcCompareGroupDeltaItem[]
  readonly added: readonly IfcCompareGroupDeltaItem[]
}

export interface IfcCompareGroup {
  readonly index: number
  readonly count: number
  readonly type: string | null
  readonly category: IfcCompareSection
  readonly kind: IfcCompareKind
  readonly attribute?: { readonly index: number; readonly name: string }
  readonly field?: {
    readonly key: string
    readonly kind: string
    readonly set: string
    readonly path: readonly string[]
    readonly editable: boolean
    readonly source: { readonly from: string | null; readonly to: string | null }
  }
  readonly role?: string
  readonly routes?: readonly string[]
  readonly before: Record<string, unknown> | null
  readonly after: Record<string, unknown> | null
  readonly delta?: IfcCompareGroupDelta
  readonly reason?: string
  readonly detail?: string
  readonly products: readonly string[]
}

export interface IfcComparePage {
  readonly kind: IfcComparePageKind
  readonly rows: readonly Record<string, unknown>[]
  /** The number of matching rows, or null on a head report. */
  readonly total: number | null
  /** The continuation cursor, or null on the last page or a head report. */
  readonly next: string | null
  /** The raw v1 page JSON. */
  readonly json: string
}

export interface IfcCompareTimings {
  /** Streamed ingestion of each compare store, by side. */
  readonly ingest: { readonly from?: IfcCompareIngest; readonly to?: IfcCompareIngest }
  /** `runtime.compare`: opening the dedicated session on the From file (worker start and stream included). */
  readonly firstOpenMs?: number
  /** Owner-side engine run (graph traversal and evidence), excluding ingestion. */
  readonly runMs: number
  /** Caller round trip of the run call. */
  readonly roundTripMs: number
  /** Summary fetch. */
  readonly summaryMs: number
}

export interface IfcCompareReport extends AsyncDisposable {
  /** The v1 summary (`Result.writeSummary`), parsed. */
  readonly summary: Record<string, unknown> & { readonly status: IfcCompareJobInfo['status'] }
  readonly summaryJson: string
  /** Grouped changes when `group: 'same_change'` was requested; omitted otherwise. */
  readonly groups?: readonly IfcCompareGroup[]
  readonly job: IfcCompareJobInfo
  readonly stores: { readonly from?: IfcCompareStoreInfo; readonly to?: IfcCompareStoreInfo }
  readonly timings: IfcCompareTimings
  /** The summary without endpoint identity and execution (golden form). */
  contentSummary(): Promise<string>
  /** One page; pass the previous page's `next` to continue. One page request is in flight per report. */
  page(kind: IfcComparePageKind, options?: {
    filter?: IfcComparePageFilter
    /** Rows per page (1 to 500); omitted uses the report default. Head reports additionally cap `rows` at `limits.pageRows`. */
    rows?: number
    cursor?: string
  }): Promise<IfcComparePage>
  /** Iterate through pages of entries, products or groups until complete. */
  pages(kind: IfcComparePageKind, options?: {
    filter?: IfcComparePageFilter
    /** Rows per page (1 to 500); omitted uses the report default. Head reports additionally cap `rows` at `limits.pageRows`. */
    rows?: number
    signal?: AbortSignal
  }): AsyncGenerator<IfcComparePage, void, undefined>
  /** Raw STEP bytes of one attribute, at most 64 KiB per call. */
  value(side: 'from' | 'to', id: bigint | number, attribute: number, options?: { offset?: number; length?: number }): Promise<Uint8Array>
  /** Content summary and pages. Defaults to the report's page size for a head, or two rows otherwise (1 to 500 when given; head reports additionally cap `rows` at `limits.pageRows`). */
  content(rows?: number): Promise<string>
  /** Owner Compare counters and committed memory. */
  ownerStats(): Promise<IfcCompareOwnerStats>
  /** Release the job, both leases and the report's stores (and owned session). */
  release(): Promise<void>
}

export type CompareInvoke = (call: CompareCall) => Promise<CompareCallResult>

interface SessionCompareContext {
  readonly invoke: CompareInvoke
  /** This session's ID of a read view; throws for a released view or another session's. */
  readonly viewId: (view: IfcSessionReadView) => number
  /** True when the run can be stopped mid-call (a shared flag reaches the owner). */
  readonly sharedCancel: boolean
  /** Owner committed memory now, for admission rechecks. */
  readonly ownerMemory: () => Promise<number>
  /** Called on release (an owned session disposes itself). */
  readonly onRelease?: () => Promise<void> | void
  /** Abort handling for an owned session: terminate the owner. */
  readonly onAbort?: () => void
}

/** The session (its invoke) each compare store belongs to. */
const storeOwners = new WeakMap<IfcCompareStore, CompareInvoke>()

function endpointName(endpoint: IfcCompareEndpoint, fallback: string): string {
  if (isStore(endpoint)) return endpoint.store.name
  if (typeof endpoint === 'object' && endpoint !== null && 'name' in endpoint && typeof endpoint.name === 'string') return endpoint.name
  if (isFile(endpoint) && typeof File !== 'undefined' && endpoint.file instanceof File) return endpoint.file.name
  return fallback
}

function isFile(endpoint: IfcCompareEndpoint): endpoint is IfcCompareFile {
  return typeof endpoint === 'object' && endpoint !== null && 'file' in endpoint
}

function isStore(endpoint: IfcCompareEndpoint): endpoint is { readonly store: IfcCompareStore } {
  return typeof endpoint === 'object' && endpoint !== null && 'store' in endpoint && typeof (endpoint as { store?: { id?: unknown } }).store?.id === 'number'
}

/** Stream a file into the session's owner as a store that later comparisons reuse. */
export async function openSessionCompareStore(invoke: CompareInvoke, input: IfcCompareFileInput, options: { signal?: AbortSignal } = {}): Promise<IfcCompareStore> {
  const file = typeof input === 'object' && input !== null && 'file' in input ? input : { file: input as Blob | ArrayBuffer | Uint8Array }
  sourceLength(file.file)
  const signal = options.signal
  aborted(signal)
  // The owner checks the shared flag between slices and before the open.
  const flag = createSharedFlag()
  const onAbort = () => raiseSharedFlag(flag)
  signal?.addEventListener('abort', onAbort, { once: true })
  let result: CompareCallResult
  try {
    result = await invoke({ op: 'openStore', source: file.file, limitBytes: count(file.maxIndexBytes, 'maxIndexBytes'), chunkBytes: COMPARE_INGEST_CHUNK_BYTES, ...(flag === undefined ? {} : { cancel: flag }) })
  } catch (error) {
    if (signal?.aborted) throw signal.reason ?? new DOMException('compare aborted', 'AbortError')
    throw compareError(error, 'second_open')
  } finally { signal?.removeEventListener('abort', onAbort) }
  if (result.op !== 'openStore') throw new IfcInvalidStateError('unexpected compare response')
  // An abort that landed after the open (or without a shared flag) closes it.
  if (signal?.aborted) {
    try { await invoke({ op: 'closeStore', store: result.info.id }) } catch { /* closed with the session */ }
    throw signal.reason ?? new DOMException('compare aborted', 'AbortError')
  }
  let closed = false
  const store: IfcCompareStore = {
    id: result.info.id, info: result.info, ingest: result.ingest, name: endpointName(file, ''),
    async close() {
      if (closed) return
      closed = true
      try { await invoke({ op: 'closeStore', store: result.info.id }) } catch { /* closed with the session */ }
    },
    async [Symbol.asyncDispose]() { await store.close() },
  }
  storeOwners.set(store, invoke)
  return store
}


/** `runtime.compare` hands a session comparison its admitted reservations and owned session. */
interface CompareInternal {
  /** Set once the run state owns cleanup; before that the caller releases. */
  settled: boolean
  readonly reservations: IfcCompareReservation[]
  readonly admitted: boolean
  readonly firstOpenMs: number
  readonly onRelease: () => Promise<void> | void
  readonly onAbort: () => void
}
const internals = new WeakMap<object, CompareInternal>()

/** Run `request` in a session's owner and return its report. */
export async function compareInSession(base: SessionCompareContext, request: IfcSessionCompareRequest): Promise<IfcCompareReport> {
  if (typeof request !== 'object' || request === null) throw new IfcInvalidArgumentError('compare expects a request object')
  const internal = internals.get(request)
  try {
    return await compareGuarded(base, request, internal)
  } catch (error) {
    // `compareGuarded` cleans up once its run state exists; a refusal before
    // that (validation, an abort) still owes an owned session and its
    // admission reservation (`runtime.compare`).
    if (internal !== undefined && !internal.settled) {
      for (const reservation of internal.reservations) reservation.release()
      await internal.onRelease()
    }
    throw error
  }
}

async function compareGuarded(base: SessionCompareContext, request: IfcSessionCompareRequest, internal: CompareInternal | undefined): Promise<IfcCompareReport> {
  const context: SessionCompareContext = internal === undefined ? base : { ...base, onRelease: internal.onRelease, onAbort: internal.onAbort }
  const wire = encodeCompareOptions(request)
  const signal = request.signal
  const admission = request.admission
  const names: [string, string] = [endpointName(request.from, ''), endpointName(request.to, '')]
  // Check view and store ownership before opening either file. Selectors
  // travel by value and resolve together inside the owning dispatch.
  const resolveEndpoint = (endpoint: IfcCompareEndpoint): CompareEndpointWire | undefined => {
    if (isFile(endpoint)) return undefined
    if (isStore(endpoint)) {
      if (storeOwners.get(endpoint.store) !== base.invoke) throw new IfcCompareError('wrong_owner', 'compare: WrongOwner (a compare store of another session)')
      return { kind: 'store', store: endpoint.store.id, owner: endpoint.store.info.owner }
    }
    if (typeof endpoint === 'object' && endpoint !== null) {
      if ('view' in endpoint) {
        if (typeof endpoint.view !== 'object' || endpoint.view === null) throw new IfcInvalidArgumentError('invalid compare view')
        let view: number
        try { view = context.viewId(endpoint.view) } catch (error) {
          throw new IfcCompareError('wrong_owner', 'compare: WrongOwner (a released view or a view of another session)', { cause: error })
        }
        return { kind: 'view', view, stamp: { ...endpoint.view.stamp } }
      }
      if ('at' in endpoint) return copyViewSelection(endpoint.at, endpoint.expected)
    }
    return copyViewSelection(endpoint)
  }
  const from = resolveEndpoint(request.from), to = resolveEndpoint(request.to)
  const flag = context.sharedCancel ? createSharedFlag() : undefined
  const reservations: IfcCompareReservation[] = internal?.reservations ?? []
  const stores: { from?: IfcCompareStoreInfo; to?: IfcCompareStoreInfo } = {}
  const ingest: { from?: IfcCompareIngest; to?: IfcCompareIngest } = {}
  let job: number | undefined
  let phase: IfcComparePhase = 'admission'
  const onAbort = () => {
    if (flag !== undefined) Atomics.store(new Int32Array(flag), 0, 1)
    context.onAbort?.()
  }
  const cleanup = async () => {
    if (job !== undefined) { try { await context.invoke({ op: 'release', job }) } catch { /* owner gone */ } }
    for (const info of [stores.from, stores.to]) if (info !== undefined) { try { await context.invoke({ op: 'closeStore', store: info.id }) } catch { /* owner gone */ } }
    for (const reservation of reservations) reservation.release()
    await context.onRelease?.()
  }
  // From here the run state owns cleanup.
  if (internal !== undefined) internal.settled = true
  try {
    signal?.addEventListener('abort', onAbort, { once: true })
    aborted(signal)
    // Reserve every new store's open peak before opening the first.
    const files = ([['from', request.from], ['to', request.to]] as const).filter((entry): entry is readonly ['from' | 'to', IfcCompareFile] => isFile(entry[1]))
    if (admission !== undefined && internal?.admitted !== true) {
      const sizes = files.map(([, endpoint]) => sourceLength(endpoint.file))
      reservations.push(admission.reserveOpen(sizes))
    }
    for (const [side, endpoint] of files) {
      phase = side === 'from' && files.length === 2 ? 'first_open' : 'second_open'
      aborted(signal)
      const result = await context.invoke({
        op: 'openStore', source: endpoint.file, limitBytes: count(endpoint.maxIndexBytes, 'maxIndexBytes'),
        chunkBytes: COMPARE_INGEST_CHUNK_BYTES, ...(flag === undefined ? {} : { cancel: flag }),
      })
      if (result.op !== 'openStore') throw new IfcInvalidStateError('unexpected compare response')
      stores[side] = result.info
      ingest[side] = result.ingest
    }
    phase = 'root_join'
    aborted(signal)
    let run = wire
    if (admission !== undefined) {
      const committed = await context.ownerMemory()
      const scratch = admission.scratchAllowance(committed, request.residentKey)
      if (scratch <= 0) throw new IfcCompareError('capacity_exceeded', 'compare: CapacityExceeded (no pair allowance left for the comparison)', { phase })
      run = { ...wire, scratchLimitBytes: wire.scratchLimitBytes === 0 ? scratch : Math.min(wire.scratchLimitBytes, scratch) }
      reservations.push(admission.reserveScratch(run.scratchLimitBytes))
    }
    const fileWire = (info: IfcCompareStoreInfo): CompareEndpointWire => ({ kind: 'store', store: info.id, owner: info.owner })
    phase = 'compare'
    const started = performance.now()
    const result = await context.invoke({ op: 'run', request: run, from: from ?? fileWire(stores.from!), to: to ?? fileWire(stores.to!), names, ...(flag === undefined ? {} : { cancel: flag }) })
    const roundTripMs = performance.now() - started
    if (result.op !== 'run') throw new IfcInvalidStateError('unexpected compare response')
    job = result.info.job
    // A run that finished after an abort is released unread.
    aborted(signal)
    const summaryStarted = performance.now()
    const summary = await context.invoke({ op: 'summary', job, contentOnly: false })
    if (summary.op !== 'summary') throw new IfcInvalidStateError('unexpected compare response')
    const summaryMs = performance.now() - summaryStarted
    // An abort while the summary reply was in flight releases the job too.
    aborted(signal)
    let groups: IfcCompareGroup[] | undefined
    if ((run.flags & FLAG_GROUP_SAME_CHANGE) !== 0) {
      groups = []
      let cursor: string | undefined
      const pageRequest = encodePageOptions('groups', {}, run.pageRows === 0 ? 50 : run.pageRows)
      for (;;) {
        aborted(signal)
        const pageResult = await context.invoke({ op: 'page', job, request: pageRequest, ...(cursor === undefined ? {} : { cursor }) })
        if (pageResult.op !== 'page') throw new IfcInvalidStateError('unexpected compare response')
        const parsed = JSON.parse(pageResult.json) as { rows: IfcCompareGroup[]; next: string | null }
        groups.push(...parsed.rows)
        if (parsed.next === null) break
        cursor = parsed.next
      }
      aborted(signal)
    }
    signal?.removeEventListener('abort', onAbort)
    return createReport(context, job, result.info, summary.json, groups, stores, { ingest, runMs: result.info.runMs, roundTripMs, summaryMs, ...(internal === undefined ? {} : { firstOpenMs: internal.firstOpenMs }) }, cleanup)
  } catch (error) {
    signal?.removeEventListener('abort', onAbort)
    try { await cleanup() } catch { /* keep the operation error */ }
    if (signal?.aborted && !(error instanceof IfcCompareError && error.reason !== 'cancelled' && error.reason !== 'closed_model')) {
      throw signal.reason ?? new DOMException('compare aborted', 'AbortError')
    }
    throw compareError(error, phase)
  }
}

function createReport(
  context: SessionCompareContext, job: number, info: IfcCompareJobInfo, summaryJson: string,
  groups: readonly IfcCompareGroup[] | undefined,
  stores: { from?: IfcCompareStoreInfo; to?: IfcCompareStoreInfo }, timings: IfcCompareTimings, cleanup: () => Promise<void>,
): IfcCompareReport {
  let released = false
  // One page credit: requests on a report run one at a time.
  let credit: Promise<unknown> = Promise.resolve()
  const call = <T>(operation: () => Promise<T>): Promise<T> => {
    if (released) return Promise.reject(new IfcCompareError('unknown_handle', 'compare: UnknownJob (released)'))
    const next = credit.then(operation, operation)
    credit = next.then(() => {}, () => {})
    return next.then(value => value, error => { throw compareError(error) })
  }
  const summary = JSON.parse(summaryJson) as IfcCompareReport['summary']
  const report: IfcCompareReport = {
    summary, summaryJson, ...(groups === undefined ? {} : { groups }), job: info, stores, timings,
    contentSummary() {
      return call(async () => {
        const result = await context.invoke({ op: 'summary', job, contentOnly: true })
        if (result.op !== 'summary') throw new IfcInvalidStateError('unexpected compare response')
        return result.json
      })
    },
    async page(kind, options = {}) {
      const request = encodePageOptions(kind, options.filter, options.rows)
      const cursor = options.cursor
      if (cursor !== undefined && (typeof cursor !== 'string' || !/^[0-9a-f]{1,256}$/.test(cursor))) throw new IfcInvalidArgumentError('cursor must be a page cursor')
      return call(async () => {
        const result = await context.invoke({ op: 'page', job, request, ...(cursor === undefined ? {} : { cursor }) })
        if (result.op !== 'page') throw new IfcInvalidStateError('unexpected compare response')
        const parsed = JSON.parse(result.json) as { rows: Record<string, unknown>[]; total: number | null; next: string | null }
        return { kind, rows: parsed.rows, total: parsed.total, next: parsed.next, json: result.json }
      })
    },
    async *pages(kind, options = {}) {
      let cursor: string | undefined
      for (;;) {
        aborted(options.signal)
        const page = await report.page(kind, { ...(options.filter === undefined ? {} : { filter: options.filter }), ...(options.rows === undefined ? {} : { rows: options.rows }), ...(cursor === undefined ? {} : { cursor }) })
        yield page
        if (page.next === null) return
        cursor = page.next
      }
    },
    async value(side, id, attribute, options = {}) {
      if (side !== 'from' && side !== 'to') throw new IfcInvalidArgumentError('side must be from or to')
      const row = typeof id === 'bigint' ? id : Number.isSafeInteger(id) ? BigInt(id) : -1n
      if (row <= 0n || row >= 1n << 64n) throw new IfcInvalidArgumentError('id must be a positive Express ID')
      const length = count(options.length ?? COMPARE_MAX_VALUE_BYTES, 'length', COMPARE_MAX_VALUE_BYTES)
      const offset = count(options.offset, 'offset')
      const index = count(attribute, 'attribute', 0xffff)
      return call(async () => {
        const result = await context.invoke({ op: 'value', job, side: side === 'from' ? 0 : 1, id: row, attribute: index, offset, length })
        if (result.op !== 'value') throw new IfcInvalidStateError('unexpected compare response')
        return result.bytes
      })
    },
    async content(rows?: number) {
      const pageRows = rows !== undefined ? rows : (info.status === 'head' ? undefined : 2)
      let out = await report.contentSummary()
      const kinds: readonly IfcComparePageKind[] = groups === undefined ? ['entries', 'products'] : ['entries', 'products', 'groups']
      for (const kind of kinds) {
        for await (const page of report.pages(kind, pageRows === undefined ? {} : { rows: pageRows })) {
          out += '\n' + page.json.slice(0, page.json.lastIndexOf(',"next":'))
        }
      }
      return out
    },
    ownerStats() {
      return call(async () => {
        const result = await context.invoke({ op: 'stats' })
        if (result.op !== 'stats') throw new IfcInvalidStateError('unexpected compare response')
        return result.stats
      })
    },
    async release() {
      if (released) return
      released = true
      await credit
      await cleanup()
    },
    async [Symbol.asyncDispose]() { await report.release() },
  }
  return report
}

// ---------------------------------------------------------------------------
// Two independent files

export type IfcCompareFileInput = Blob | ArrayBuffer | Uint8Array | IfcCompareFile

export interface IfcFileCompareRequest extends IfcCompareOptions {
  /** Opened as a dedicated session (the Before owner). */
  readonly from: IfcCompareFileInput
  /** Streamed into the same owner as a compare store. */
  readonly to: IfcCompareFileInput
  /** Run in a dedicated parser worker (default: when available in a window). */
  readonly worker?: boolean
  readonly workerUrl?: URL | string
}

interface FileSession {
  compare(request: IfcSessionCompareRequest): Promise<IfcCompareReport>
  dispose(): void
}
type OpenFileSession = (input: Blob | ArrayBuffer | Uint8Array, options: { worker?: boolean; workerUrl?: URL | string; signal?: AbortSignal; sourceName?: string }) => Promise<FileSession>

function asFile(input: IfcCompareFileInput, what: string): IfcCompareFile {
  if (typeof input === 'object' && input !== null && 'file' in input) return input
  sourceLength(input as Blob | ArrayBuffer | Uint8Array)
  if (input === undefined) throw new IfcInvalidArgumentError(`${what} is required`)
  return { file: input as Blob | ArrayBuffer | Uint8Array }
}

/**
 * Compare two independent files: reserve both open peaks, open a dedicated
 * session on `from`, stream `to` into its owner, run, and return a report
 * that owns the session (released with the report; an abort disposes it,
 * which terminates a worker mid-run).
 */
export async function compareFiles(openSession: OpenFileSession, request: IfcFileCompareRequest): Promise<IfcCompareReport> {
  if (typeof request !== 'object' || request === null) throw new IfcInvalidArgumentError('compare expects a request object')
  encodeCompareOptions(request)
  const from = asFile(request.from, 'from'), to = asFile(request.to, 'to')
  const signal = request.signal
  aborted(signal)
  const reservations: IfcCompareReservation[] = []
  if (request.admission !== undefined) reservations.push(request.admission.reserveOpen([sourceLength(from.file), sourceLength(to.file)]))
  let session: FileSession | undefined
  const started = performance.now()
  try {
    const name = endpointName(from, '')
    session = await openSession(from.file, {
      ...(request.worker === undefined ? {} : { worker: request.worker }),
      ...(request.workerUrl === undefined ? {} : { workerUrl: request.workerUrl }),
      ...(signal === undefined ? {} : { signal }),
      ...(name === '' ? {} : { sourceName: name }),
    })
  } catch (error) {
    for (const reservation of reservations) reservation.release()
    throw compareError(error, 'first_open')
  }
  const owned = session
  let disposed = false
  const dispose = () => { if (!disposed) { disposed = true; owned.dispose() } }
  const { from: _from, to: _to, worker: _worker, workerUrl: _url, ...options } = request
  // `from` is the dedicated session's opened revision.
  const inner: IfcSessionCompareRequest = { ...options, from: { at: 'original', ...(from.name === undefined ? {} : { name: from.name }) }, to }
  internals.set(inner, { settled: false, reservations, admitted: true, firstOpenMs: performance.now() - started, onRelease: dispose, onAbort: dispose })
  return owned.compare(inner)
}
