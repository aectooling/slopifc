/**
 * M6 A1a read views: internal M4-A revision pins over an open model, read in
 * bounded pages. The worker and the native C ABI share one page encoder
 * (`src/slopifc/edit/read_view.zig`), so a page sequence is byte-identical
 * across transports for the same pinned revision and request.
 *
 * A view keeps its exact revision while the model commits, undoes, redoes or
 * clears history. An older revision can be reacquired by retaining an existing
 * view or by selecting a retained point.
 * A page cursor belongs to the pinned revision, not to the handle: any view
 * at the same stamp continues it, replay returns the same items in the same
 * order (page boundaries and budget stops may differ when the incoming route
 * changes between index and scan; the continuation stays exact), another
 * revision is `invalid_cursor` and another session `wrong_owner` (the cursor
 * contract table in docs/spec-wasm-package-abi.md).
 */
import { IfcInvalidArgumentError, IfcInvalidStateError, IfcError } from '../errors.js'
import { copyBytes, copyText } from '../abi/edit-values.js'
import { modelReadViewAccess } from './model-access.js'

export const READ_VIEW_WIRE_VERSION = 1
export const READ_VIEW_PAGE_MAGIC = 0x31505653
/** The M6 transferable page bound. */
export const READ_VIEW_MAX_PAGE_BYTES = 1 << 20
export const READ_VIEW_PAGE_HEADER_BYTES = 168
export const READ_VIEW_CURSOR_BYTES = 128
/** Header plus one row entry and 64 payload bytes. */
export const READ_VIEW_MIN_PAGE_BYTES = READ_VIEW_PAGE_HEADER_BYTES + 32 + 64
export const READ_VIEW_DEFAULT_PAGE_BYTES = 256 * 1024
const REQUEST_BYTES = 56
const NONE = 0xffffffff
const KINDS = { rows: 1, incoming: 2, outgoing: 3, header: 4 } as const
const MODES = { auto: 0, scan: 1, index: 2 } as const

/** Owner identity, content revision and storage generation of a pin. */
export interface IfcViewStamp {
  readonly owner: bigint
  readonly revision: bigint
  readonly storage: bigint
}

export type IfcViewAlias = 'original' | 'saved' | 'current'
export type IfcViewSelector = IfcViewAlias | { readonly revision: IfcViewStamp } | { readonly point: string }

export interface IfcAcquireReadViewOptions {
  readonly at?: IfcViewSelector
  readonly expected?: IfcViewStamp
}

export interface IfcRetainPointOptions {
  readonly name?: string
  readonly expectedRevision?: bigint | number
}

export type IfcRetainedPoint =
  | { readonly kind: 'original' | 'revision'; readonly stamp: IfcViewStamp }
  | { readonly kind: 'named'; readonly stamp: IfcViewStamp; readonly name: string }
  | { readonly kind: 'saved'; readonly stamp: IfcViewStamp; readonly saveGeneration: bigint; readonly retained: boolean }

export interface IfcPointList {
  readonly owner: bigint
  readonly current: IfcViewStamp
  readonly points: readonly IfcRetainedPoint[]
  readonly capacity: {
    readonly points: number
    readonly maxPoints: number
    readonly pointSnapshots: number
    readonly maxPointSnapshots: number
    readonly metadataBytes: bigint
  }
}

export interface IfcReadViewInfo {
  readonly stamp: IfcViewStamp
  readonly schema: string
  readonly utf8Bom: boolean
  readonly liveCount: number
  /** Live and inactive slots; distinct from the live count. */
  readonly slotBound: number
  readonly baseRows: number
  readonly headerBytes: number
}

export interface IfcReadViewStats {
  readonly liveViews: number
  readonly liveSnapshots: number
  readonly maxSnapshots: number
  /** Charged snapshot metadata, excluding shared bodies. */
  readonly metadataBytes: number
  readonly built: number
  readonly shared: number
  readonly refusedCapacity: number
  readonly refusedBytes: number
  /** Bodies only pins keep out of reuse after a clear. */
  readonly retainedBodyBytes: number
}

export type IfcReadViewMode = keyof typeof MODES

interface PageBounds {
  /** At most 1 MiB; default 256 KiB. */
  readonly pageBytes?: number
  /** Entries per page; 0 or absent is unbounded. */
  readonly maxItems?: number
}
interface ScanBounds extends PageBounds {
  /** Slots one call may visit; 0 or absent is unbounded. */
  readonly scanBudget?: number
}

/** Saved DATA order rows, optionally scoped to a schema type. */
export interface IfcReadViewRowsRequest extends ScanBounds {
  readonly kind: 'rows'
  readonly type?: string
  readonly includeSubtypes?: boolean
}
/** Live holders of `target` in saved order, optionally role-scoped. */
export interface IfcReadViewIncomingRequest extends ScanBounds {
  readonly kind: 'incoming'
  readonly target: bigint | number
  readonly holderType?: string
  readonly includeSubtypes?: boolean
  /** Zero-based holder attribute position. */
  readonly attribute?: number
  /** `auto` uses the M2-B index when it can answer for the pinned stamp. */
  readonly mode?: IfcReadViewMode
}
/** Forward references of one row in attribute and member order. */
export interface IfcReadViewOutgoingRequest extends PageBounds {
  readonly kind: 'outgoing'
  readonly holder: bigint | number
}
/** The committed or authored header bytes before DATA. */
export interface IfcReadViewHeaderRequest {
  readonly kind: 'header'
  readonly pageBytes?: number
}
export type IfcReadViewRequest = IfcReadViewRowsRequest | IfcReadViewIncomingRequest | IfcReadViewOutgoingRequest | IfcReadViewHeaderRequest

/** A row or header fragment. Rows larger than an empty page arrive split. */
export interface IfcViewFragment {
  readonly id: bigint
  readonly slot: number
  readonly typeId: number
  readonly first: boolean
  readonly last: boolean
  readonly totalLength: number
  readonly offset: number
  readonly bytes: Uint8Array
}
export interface IfcViewHolder {
  readonly id: bigint
  readonly slot: number
  readonly typeId: number
  readonly attribute: number
  readonly member: number
}
export interface IfcViewEdge {
  readonly attribute: number
  readonly member: number
  readonly target: bigint
}
/** A reassembled statement through its semicolon, without trivia. */
export interface IfcViewRow {
  readonly id: bigint
  readonly typeId: number
  readonly statement: Uint8Array
}

export interface IfcReadViewPage {
  readonly kind: IfcReadViewRequest['kind']
  readonly done: boolean
  /** The call stopped at `scanBudget`; the cursor resumes losslessly. */
  readonly budgetStopped: boolean
  /** Holders came from the reference index. */
  readonly indexed: boolean
  /** Slots this call visited. */
  readonly scanned: number
  /** Pass to the next read of the same request on the same view. */
  readonly cursor: Uint8Array
  readonly fragments: readonly IfcViewFragment[]
  readonly holders: readonly IfcViewHolder[]
  readonly edges: readonly IfcViewEdge[]
  /** The raw wire page, for relaying without re-encoding. */
  readonly bytes: Uint8Array
}

export type IfcReadViewErrorReason =
  | 'endpoint_expired' | 'wrong_owner' | 'invalid_cursor' | 'pin_capacity' | 'capacity'
  | 'index_unavailable' | 'unknown_view' | 'unknown_entity' | 'unknown_type' | 'closed_model' | 'unsupported'
  | 'duplicate_point_name'

const REASONS: Record<string, IfcReadViewErrorReason> = {
  EndpointExpired: 'endpoint_expired', WrongOwner: 'wrong_owner', InvalidCursor: 'invalid_cursor',
  PinCapacity: 'pin_capacity', ResourceLimit: 'capacity', OutOfMemory: 'capacity', IndexUnavailable: 'index_unavailable',
  UnknownView: 'unknown_view', UnknownEntity: 'unknown_entity', UnknownType: 'unknown_type', ClosedModel: 'closed_model',
  DuplicatePointName: 'duplicate_point_name',
}

/** A read-view refusal. `reason` names the native condition. */
export class IfcReadViewError extends IfcInvalidStateError {
  readonly reason: IfcReadViewErrorReason
  constructor(reason: IfcReadViewErrorReason, message: string, options?: ErrorOptions) {
    super(message, options)
    this.reason = reason
  }
}

/** Map a native `view: <Name>` failure, local or restored from the worker. */
export function readViewError(error: unknown): unknown {
  if (error instanceof IfcReadViewError || !(error instanceof IfcError)) return error
  const name = /view: ([A-Za-z]+)/.exec(error.message)?.[1]
  const reason = name === undefined ? undefined : REASONS[name]
  return reason === undefined ? error : new IfcReadViewError(reason, error.message, { cause: error })
}

function u32(value: number | undefined, fallback: number, what: string): number {
  const result = value ?? fallback
  if (!Number.isInteger(result) || result < 0 || result > NONE) throw new IfcInvalidArgumentError(`${what} must be a u32`)
  return result
}
function u64(value: bigint | number, what: string): bigint {
  const result = typeof value === 'bigint' ? value : Number.isSafeInteger(value) ? BigInt(value) : -1n
  if (result <= 0n || result >= 1n << 64n) throw new IfcInvalidArgumentError(`${what} must be a positive Express ID`)
  return result
}

/** An own key of a lookup table: prototype keys such as 'constructor' are not names. */
function ownKey<T extends object>(table: T, key: unknown): key is keyof T & string {
  return typeof key === 'string' && Object.hasOwn(table, key)
}
function optionalNumber(value: unknown, what: string): number | undefined {
  if (value === undefined || typeof value === 'number') return value
  throw new IfcInvalidArgumentError(`${what} must be a number`)
}
function optionalBoolean(value: unknown, what: string): boolean | undefined {
  if (value === undefined || typeof value === 'boolean') return value
  throw new IfcInvalidArgumentError(`${what} must be a boolean`)
}
function optionalName(value: unknown, what: string): string | undefined {
  if (value === undefined) return undefined
  // As `copyText`: objects with toString are read once; symbols and null are refused.
  const text = typeof value === 'symbol' ? value : copyText(value)
  if (typeof text !== 'string') throw new IfcInvalidArgumentError(`${what} must be a string`)
  return text
}
function entityRef(value: unknown, what: string): bigint | number {
  if (typeof value === 'bigint' || typeof value === 'number') return value
  throw new IfcInvalidArgumentError(`${what} must be an Express ID`)
}
/** Drop absent optional fields so the copy carries exactly what was given. */
function present(value: Record<string, unknown>): IfcReadViewRequest {
  for (const key of Object.keys(value)) if (value[key] === undefined) delete value[key]
  return value as unknown as IfcReadViewRequest
}

/**
 * Copy a caller request into plain data before it crosses a queue: each
 * known field is read once and type-checked, unknown fields are dropped, and
 * a bad field is an `IfcInvalidArgumentError` (as `copyArray`/`copyBytes`/
 * `copyText` inputs elsewhere), never a `DataCloneError`.
 */
export function copyReadViewRequest(request: IfcReadViewRequest): IfcReadViewRequest {
  if (request === null || typeof request !== 'object') throw new IfcInvalidArgumentError('read view request must be an object')
  const kind: unknown = request.kind
  if (!ownKey(KINDS, kind)) throw new IfcInvalidArgumentError('read view request kind must be rows, incoming, outgoing or header')
  const source = request as unknown as Record<string, unknown>
  const pageBytes = optionalNumber(source.pageBytes, 'pageBytes')
  switch (kind) {
    case 'rows':
      return present({
        kind, pageBytes, maxItems: optionalNumber(source.maxItems, 'maxItems'), scanBudget: optionalNumber(source.scanBudget, 'scanBudget'),
        type: optionalName(source.type, 'type'), includeSubtypes: optionalBoolean(source.includeSubtypes, 'includeSubtypes'),
      })
    case 'incoming': {
      const target = entityRef(source.target, 'target')
      const mode: unknown = source.mode
      if (mode !== undefined && !ownKey(MODES, mode)) throw new IfcInvalidArgumentError('mode must be auto, scan or index')
      return present({
        kind, target, pageBytes, maxItems: optionalNumber(source.maxItems, 'maxItems'), scanBudget: optionalNumber(source.scanBudget, 'scanBudget'),
        holderType: optionalName(source.holderType, 'holderType'), includeSubtypes: optionalBoolean(source.includeSubtypes, 'includeSubtypes'),
        attribute: optionalNumber(source.attribute, 'attribute'), mode,
      })
    }
    case 'outgoing':
      return present({ kind, holder: entityRef(source.holder, 'holder'), pageBytes, maxItems: optionalNumber(source.maxItems, 'maxItems') })
    case 'header':
      return present({ kind, pageBytes })
  }
}

/** The 56-byte `read_view.Request`. `typeID` resolves schema names. */
export function encodeReadViewRequest(request: IfcReadViewRequest, typeID: (name: string) => number): Uint8Array {
  if (!ownKey(KINDS, request.kind)) throw new IfcInvalidArgumentError('read view request kind must be rows, incoming, outgoing or header')
  const bytes = new Uint8Array(REQUEST_BYTES)
  const view = new DataView(bytes.buffer)
  const pageBytes = u32(request.pageBytes, READ_VIEW_DEFAULT_PAGE_BYTES, 'pageBytes')
  if (pageBytes < READ_VIEW_MIN_PAGE_BYTES || pageBytes > READ_VIEW_MAX_PAGE_BYTES) throw new IfcInvalidArgumentError(`pageBytes must be between ${READ_VIEW_MIN_PAGE_BYTES} and ${READ_VIEW_MAX_PAGE_BYTES}`)
  let flags = 0, type = NONE, attribute = NONE, target = 0n, budget = 0, mode = 0, maxItems = 0
  const resolve = (name: string) => {
    const id = typeID(name)
    if (id < 0) throw new IfcReadViewError('unknown_type', `view: UnknownType ${name}`)
    return id
  }
  switch (request.kind) {
    case 'rows':
      if (request.type !== undefined) {
        type = resolve(request.type)
        if (request.includeSubtypes ?? true) flags = 1
      }
      budget = u32(request.scanBudget, 0, 'scanBudget')
      maxItems = u32(request.maxItems, 0, 'maxItems')
      break
    case 'incoming':
      target = u64(request.target, 'target')
      if (request.holderType !== undefined) {
        type = resolve(request.holderType)
        if (request.includeSubtypes ?? true) flags = 1
      }
      if (request.attribute !== undefined) attribute = u32(request.attribute, 0, 'attribute')
      if (request.mode !== undefined && !ownKey(MODES, request.mode)) throw new IfcInvalidArgumentError('mode must be auto, scan or index')
      mode = MODES[request.mode ?? 'auto']
      budget = u32(request.scanBudget, 0, 'scanBudget')
      maxItems = u32(request.maxItems, 0, 'maxItems')
      break
    case 'outgoing':
      target = u64(request.holder, 'holder')
      maxItems = u32(request.maxItems, 0, 'maxItems')
      break
    case 'header':
      break
  }
  view.setUint32(0, 1, true)
  view.setUint32(4, REQUEST_BYTES, true)
  view.setUint32(8, KINDS[request.kind], true)
  view.setUint32(12, flags, true)
  view.setUint32(16, pageBytes, true)
  view.setUint32(20, maxItems, true)
  view.setUint32(24, type, true)
  view.setUint32(28, attribute, true)
  view.setBigUint64(32, target, true)
  view.setBigUint64(40, BigInt(budget), true)
  view.setUint32(48, mode, true)
  return bytes
}

const KIND_NAMES = ['', 'rows', 'incoming', 'outgoing', 'header'] as const

/** Decode one wire page. The page owns `bytes`; fragments view into it. */
export function decodeReadViewPage(bytes: Uint8Array): IfcReadViewPage {
  if (bytes.length < READ_VIEW_PAGE_HEADER_BYTES) throw new IfcInvalidStateError('read view page is truncated')
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  if (view.getUint32(0, true) !== READ_VIEW_PAGE_MAGIC || view.getUint32(4, true) !== READ_VIEW_WIRE_VERSION || view.getUint32(20, true) !== bytes.length) throw new IfcInvalidStateError('invalid read view page')
  const kind = KIND_NAMES[view.getUint32(8, true)]
  if (kind === undefined || kind === '') throw new IfcInvalidStateError('invalid read view page kind')
  const flags = view.getUint32(12, true), count = view.getUint32(16, true)
  const fragments: IfcViewFragment[] = [], holders: IfcViewHolder[] = [], edges: IfcViewEdge[] = []
  let offset = READ_VIEW_PAGE_HEADER_BYTES
  for (let i = 0; i < count; i++) {
    if (kind === 'rows' || kind === 'header') {
      const length = view.getUint32(offset + 24, true), entryFlags = view.getUint16(offset + 14, true)
      fragments.push({
        id: view.getBigUint64(offset, true), slot: view.getUint32(offset + 8, true), typeId: view.getUint16(offset + 12, true),
        first: (entryFlags & 1) !== 0, last: (entryFlags & 2) !== 0,
        totalLength: view.getUint32(offset + 16, true), offset: view.getUint32(offset + 20, true),
        bytes: bytes.subarray(offset + 32, offset + 32 + length),
      })
      offset += 32 + Math.ceil(length / 8) * 8
    } else if (kind === 'incoming') {
      holders.push({ id: view.getBigUint64(offset, true), slot: view.getUint32(offset + 8, true), typeId: view.getUint16(offset + 12, true), attribute: view.getUint32(offset + 16, true), member: view.getUint32(offset + 20, true) })
      offset += 24
    } else {
      edges.push({ attribute: view.getUint32(offset, true), member: view.getUint32(offset + 4, true), target: view.getBigUint64(offset + 8, true) })
      offset += 16
    }
  }
  if (offset !== bytes.length) throw new IfcInvalidStateError('read view page length mismatch')
  return {
    kind, done: (flags & 1) !== 0, budgetStopped: (flags & 2) !== 0, indexed: (flags & 4) !== 0,
    scanned: Number(view.getBigUint64(32, true)),
    cursor: bytes.slice(40, 40 + READ_VIEW_CURSOR_BYTES),
    fragments, holders, edges, bytes,
  }
}

export function decodeReadViewInfo(bytes: Uint8Array): IfcReadViewInfo {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const length = view.getUint32(68, true)
  return {
    stamp: { owner: view.getBigUint64(8, true), revision: view.getBigUint64(16, true), storage: view.getBigUint64(24, true) },
    liveCount: Number(view.getBigUint64(32, true)),
    slotBound: Number(view.getBigUint64(40, true)),
    baseRows: Number(view.getBigUint64(48, true)),
    headerBytes: Number(view.getBigUint64(56, true)),
    utf8Bom: view.getUint32(64, true) === 1,
    schema: new TextDecoder().decode(bytes.subarray(72, 72 + Math.min(length, 32))),
  }
}

export function decodeReadViewStats(bytes: Uint8Array): IfcReadViewStats {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const word = (offset: number) => Number(view.getBigUint64(offset, true))
  return {
    liveViews: view.getUint32(0, true), liveSnapshots: view.getUint32(4, true), maxSnapshots: view.getUint32(8, true),
    metadataBytes: word(16), built: word(24), shared: word(32), refusedCapacity: word(40), refusedBytes: word(48), retainedBodyBytes: word(56),
  }
}

/**
 * One queued operation on a model's views. The session dispatches it in the
 * owning queue (in-process or in the worker); pages cross as raw bytes.
 */
export type ViewSelection =
  | { kind: 'alias'; alias: IfcViewAlias; expected?: IfcViewStamp }
  | { kind: 'revision'; stamp: IfcViewStamp }
  | { kind: 'named'; point: string; expected?: IfcViewStamp }

export type ReadViewCall =
  | { op: 'acquire'; selection?: ViewSelection }
  | { op: 'retain'; view: number }
  | { op: 'release'; view: number }
  | { op: 'info'; view: number }
  | { op: 'read'; view: number; request: IfcReadViewRequest; cursor?: Uint8Array }
  | { op: 'stats' }
  | { op: 'retainPoint'; name?: string; expectedRevision?: bigint }
  | { op: 'releasePoint'; point: string | IfcViewStamp }
  | { op: 'getPoints' }
export type ReadViewCallResult =
  | { op: 'acquire' | 'retain'; view: number; info: Uint8Array }
  | { op: 'release' }
  | { op: 'info'; info: Uint8Array }
  | { op: 'read'; page: Uint8Array }
  | { op: 'stats'; stats: Uint8Array }
  | { op: 'retainPoint'; stamp: IfcViewStamp }
  | { op: 'releasePoint' }
  | { op: 'getPoints'; points: IfcPointList }

type ViewRaw = ReturnType<typeof modelReadViewAccess>['raw']

function requirePoints(raw: ViewRaw): void {
  if (!raw.pointsSupported()) throw new IfcReadViewError('unsupported', 'view: this WASM binary has no point exports')
}

export function acquireSelectedView(raw: ViewRaw, handle: number, selection: ViewSelection): number {
  switch (selection.kind) {
    case 'alias':
      switch (selection.alias) {
        case 'original':
          if (!raw.validationSupported()) throw new IfcReadViewError('unsupported', 'view: this WASM binary cannot pin the opened revision')
          return raw.viewAcquireOpened(handle)
        case 'current': return raw.viewAcquire(handle, selection.expected)
        case 'saved':
          requirePoints(raw)
          return raw.viewAcquirePoint(handle, 'saved', selection.expected)
      }
    case 'revision':
      requirePoints(raw)
      return raw.viewAcquirePoint(handle, 'revision', selection.stamp)
    case 'named':
      requirePoints(raw)
      return raw.viewAcquirePoint(handle, 'named', selection.expected, selection.point)
  }
}

function decodePointList(json: string): IfcPointList {
  type StampFields = { revision: string; storage: string }
  type Point = StampFields & (
    { kind: 'original' | 'revision' } | { kind: 'named'; name: string } |
    { kind: 'saved'; save_generation: string; retained: boolean }
  )
  const list = JSON.parse(json) as {
    owner: string; current: StampFields; points: Point[]
    capacity: { points: number; max_points: number; point_snapshots: number; max_point_snapshots: number; metadata_bytes: string }
  }
  const owner = BigInt(list.owner)
  const stamp = (fields: StampFields): IfcViewStamp => ({ owner, revision: BigInt(fields.revision), storage: BigInt(fields.storage) })
  return {
    owner, current: stamp(list.current),
    points: list.points.map((point): IfcRetainedPoint => {
      const base = { stamp: stamp(point) }
      switch (point.kind) {
        case 'saved': return { ...base, kind: point.kind, saveGeneration: BigInt(point.save_generation), retained: point.retained }
        case 'named': return { ...base, kind: point.kind, name: point.name }
        default: return { ...base, kind: point.kind }
      }
    }),
    capacity: {
      points: list.capacity.points, maxPoints: list.capacity.max_points, pointSnapshots: list.capacity.point_snapshots,
      maxPointSnapshots: list.capacity.max_point_snapshots, metadataBytes: BigInt(list.capacity.metadata_bytes),
    },
  }
}

/** Run one view call against an open model. Throws `IfcReadViewError`. */
export function dispatchReadView(model: object, call: ReadViewCall): ReadViewCallResult {
  const { raw, handle } = modelReadViewAccess(model)
  if (!raw.viewSupported()) throw new IfcReadViewError('unsupported', 'view: this WASM binary has no read-view exports')
  try {
    switch (call.op) {
      case 'acquire': {
        const view = acquireSelectedView(raw, handle, call.selection ?? { kind: 'alias', alias: 'current' })
        return { op: call.op, view, info: raw.viewInfo(handle, view) }
      }
      case 'retain': {
        const view = raw.viewRetain(handle, call.view)
        return { op: call.op, view, info: raw.viewInfo(handle, view) }
      }
      case 'release': raw.viewRelease(handle, call.view); return { op: call.op }
      case 'info': return { op: call.op, info: raw.viewInfo(handle, call.view) }
      case 'read': {
        const request = encodeReadViewRequest(call.request, name => raw.typeIDForName(handle, name) ?? -1)
        return { op: call.op, page: raw.viewRead(handle, call.view, request, call.cursor) }
      }
      case 'stats': return { op: call.op, stats: raw.viewStats(handle) }
      case 'retainPoint':
        requirePoints(raw)
        return { op: call.op, stamp: raw.pointRetain(handle, call.name, call.expectedRevision) }
      case 'releasePoint':
        requirePoints(raw)
        raw.pointRelease(handle, call.point)
        return { op: call.op }
      case 'getPoints':
        requirePoints(raw)
        return { op: call.op, points: decodePointList(raw.pointList(handle)) }
    }
  } catch (error) {
    throw readViewError(error)
  }
}

/** Caller-side view over a queued `invoke`; shared by local and worker sessions. */
export interface IfcSessionReadView extends AsyncDisposable {
  readonly id: number
  readonly info: IfcReadViewInfo
  readonly stamp: IfcViewStamp
  /** One bounded page. Pass the previous page's cursor to continue. */
  readPage(request: IfcReadViewRequest, cursor?: Uint8Array): Promise<IfcReadViewPage>
  /** Every page of `request`. Abort stops between pages; the view stays usable. */
  pages(request: IfcReadViewRequest, options?: { signal?: AbortSignal }): AsyncGenerator<IfcReadViewPage, void, undefined>
  /** Reassembled rows in saved DATA order, including rows split across pages. */
  rows(request?: Omit<IfcReadViewRowsRequest, 'kind'>, options?: { signal?: AbortSignal }): AsyncGenerator<IfcViewRow, void, undefined>
  incoming(target: bigint | number, request?: Omit<IfcReadViewIncomingRequest, 'kind' | 'target'>, options?: { signal?: AbortSignal }): Promise<IfcViewHolder[]>
  outgoing(holder: bigint | number, request?: Omit<IfcReadViewOutgoingRequest, 'kind' | 'holder'>, options?: { signal?: AbortSignal }): Promise<IfcViewEdge[]>
  header(options?: { signal?: AbortSignal }): Promise<Uint8Array>
  /** Reacquire this view's exact revision as a new handle. */
  retain(): Promise<IfcSessionReadView>
  release(): Promise<void>
}

function aborted(signal: AbortSignal | undefined): void {
  if (signal?.aborted) throw signal.reason ?? new DOMException('read view aborted', 'AbortError')
}

const viewOwners = new WeakMap<IfcSessionReadView, { invoke: (call: ReadViewCall) => Promise<ReadViewCallResult>; id: number; open: () => boolean }>()

export function sessionReadViewID(view: IfcSessionReadView, invoke: (call: ReadViewCall) => Promise<ReadViewCallResult>): number {
  const owner = viewOwners.get(view)
  if (owner?.invoke !== invoke || !owner.open()) throw new IfcReadViewError('unknown_view', 'view: UnknownView (released or from another session)')
  return owner.id
}

/** Build a caller-side view. `invoke` runs one call in the owning queue. */
export function sessionReadView(invoke: (call: ReadViewCall) => Promise<ReadViewCallResult>, id: number, info: IfcReadViewInfo): IfcSessionReadView {
  let released = false
  const call = async (operation: ReadViewCall) => {
    if (released) throw new IfcReadViewError('unknown_view', 'view: UnknownView (released)')
    try { return await invoke(operation) } catch (error) { throw readViewError(error) }
  }
  const self: IfcSessionReadView = {
    id, info, stamp: info.stamp,
    async readPage(request, cursor) {
      const copied = copyReadViewRequest(request)
      const resume = cursor === undefined ? undefined : copyBytes(cursor, 'cursor')
      if (resume !== undefined && resume.length !== READ_VIEW_CURSOR_BYTES) throw new IfcInvalidArgumentError('cursor must be a page cursor')
      const result = await call({ op: 'read', view: id, request: copied, ...(resume === undefined ? {} : { cursor: resume }) })
      if (result.op !== 'read') throw new IfcInvalidStateError('unexpected read view response')
      return decodeReadViewPage(result.page)
    },
    async *pages(request, options = {}) {
      let cursor: Uint8Array | undefined
      for (;;) {
        aborted(options.signal)
        const page = await self.readPage(request, cursor)
        yield page
        if (page.done) return
        cursor = page.cursor
      }
    },
    async *rows(request = {}, options = {}) {
      let parts: Uint8Array[] = [], length = 0
      for await (const page of self.pages({ ...request, kind: 'rows' }, options)) {
        for (const fragment of page.fragments) {
          if (fragment.first) { parts = []; length = 0 }
          parts.push(fragment.bytes); length += fragment.bytes.length
          if (!fragment.last) continue
          const statement = parts.length === 1 ? parts[0]! : new Uint8Array(length)
          if (parts.length !== 1) { let at = 0; for (const part of parts) { statement.set(part, at); at += part.length } }
          if (statement.length !== fragment.totalLength) throw new IfcInvalidStateError('read view row reassembly mismatch')
          parts = []; length = 0
          yield { id: fragment.id, typeId: fragment.typeId, statement }
        }
      }
    },
    async incoming(target, request = {}, options = {}) {
      const holders: IfcViewHolder[] = []
      for await (const page of self.pages({ ...request, kind: 'incoming', target }, options)) holders.push(...page.holders)
      return holders
    },
    async outgoing(holder, request = {}, options = {}) {
      const edges: IfcViewEdge[] = []
      for await (const page of self.pages({ ...request, kind: 'outgoing', holder }, options)) edges.push(...page.edges)
      return edges
    },
    async header(options = {}) {
      const out = new Uint8Array(info.headerBytes)
      for await (const page of self.pages({ kind: 'header', pageBytes: READ_VIEW_DEFAULT_PAGE_BYTES }, options)) {
        for (const fragment of page.fragments) out.set(fragment.bytes, fragment.offset)
      }
      return out
    },
    async retain() {
      const result = await call({ op: 'retain', view: id })
      if (result.op !== 'retain') throw new IfcInvalidStateError('unexpected read view response')
      return sessionReadView(invoke, result.view, decodeReadViewInfo(result.info))
    },
    async release() {
      if (released) return
      released = true
      try { await invoke({ op: 'release', view: id }) } catch (error) {
        // A closed session already released every pin with its model.
        const mapped = readViewError(error)
        if (mapped instanceof IfcReadViewError && mapped.reason === 'unknown_view') return
        if (mapped instanceof IfcError && mapped.code === 'closed_model') return
        throw mapped
      }
    },
    async [Symbol.asyncDispose]() { await self.release() },
  }
  viewOwners.set(self, { invoke, id, open: () => !released })
  return self
}

/** Acquire through `invoke`; shared by the session implementations. */
export async function acquireSessionReadView(invoke: (call: ReadViewCall) => Promise<ReadViewCallResult>, options: IfcAcquireReadViewOptions = {}): Promise<IfcSessionReadView> {
  const selection = copyViewSelection(options.at ?? 'current', options.expected)
  let result: ReadViewCallResult
  try { result = await invoke({ op: 'acquire', selection }) } catch (error) { throw readViewError(error) }
  if (result.op !== 'acquire') throw new IfcInvalidStateError('unexpected read view response')
  return sessionReadView(invoke, result.view, decodeReadViewInfo(result.info))
}

export async function sessionReadViewStats(invoke: (call: ReadViewCall) => Promise<ReadViewCallResult>): Promise<IfcReadViewStats> {
  let result: ReadViewCallResult
  try { result = await invoke({ op: 'stats' }) } catch (error) { throw readViewError(error) }
  if (result.op !== 'stats') throw new IfcInvalidStateError('unexpected read view response')
  return decodeReadViewStats(result.stats)
}

function stampWord(value: unknown, what: string): bigint {
  if (typeof value !== 'bigint' || value < 0n || value >= 1n << 64n) throw new IfcInvalidArgumentError(`${what} must be a u64 bigint`)
  return value
}

function copyStamp(stamp: IfcViewStamp): IfcViewStamp {
  return { owner: stampWord(stamp?.owner, 'owner'), revision: stampWord(stamp?.revision, 'revision'), storage: stampWord(stamp?.storage, 'storage') }
}

function pointName(name: string): string {
  if (typeof name !== 'string' || name.length === 0 || name.length > 128) throw new IfcInvalidArgumentError('point names must be strings of 1 to 128 UTF-16 code units')
  return name
}

export function copyViewSelection(at: IfcViewSelector, expected?: IfcViewStamp): ViewSelection {
  const stamp = expected === undefined ? {} : { expected: copyStamp(expected) }
  switch (at) {
    case 'original':
      if (expected !== undefined) throw new IfcInvalidArgumentError('the original revision takes no expected stamp')
      return { kind: 'alias', alias: at }
    case 'current': case 'saved': return { kind: 'alias', alias: at, ...stamp }
  }
  if (typeof at === 'object' && at !== null) {
    if ('revision' in at) {
      if (expected !== undefined) throw new IfcInvalidArgumentError('a revision selector already supplies a stamp')
      return { kind: 'revision', stamp: copyStamp(at.revision) }
    }
    if ('point' in at) return { kind: 'named', point: pointName(at.point), ...stamp }
  }
  throw new IfcInvalidArgumentError('invalid view endpoint selector')
}

export function sessionPointMethods(invoke: (call: ReadViewCall) => Promise<ReadViewCallResult>) {
  const call = async (operation: ReadViewCall) => {
    try { return await invoke(operation) } catch (error) { throw readViewError(error) }
  }
  return {
    async retainPoint(options: IfcRetainPointOptions = {}): Promise<IfcViewStamp> {
      const name = options.name
      const expected = options.expectedRevision
      const result = await call({
        op: 'retainPoint',
        ...(name === undefined ? {} : { name: pointName(name) }),
        ...(expected === undefined ? {} : { expectedRevision: stampWord(typeof expected === 'number' && Number.isSafeInteger(expected) ? BigInt(expected) : expected, 'expectedRevision') }),
      })
      if (result.op !== 'retainPoint') throw new IfcInvalidStateError('unexpected retain point response')
      return result.stamp
    },
    async releasePoint(point: string | IfcViewStamp): Promise<void> {
      await call({ op: 'releasePoint', point: typeof point === 'string' ? pointName(point) : copyStamp(point) })
    },
    async getPoints(): Promise<IfcPointList> {
      const result = await call({ op: 'getPoints' })
      if (result.op !== 'getPoints') throw new IfcInvalidStateError('unexpected point list response')
      return result.points
    },
  }
}

/** Copy a call before it crosses the worker boundary. */
export function copyReadViewCall(call: ReadViewCall): ReadViewCall {
  return call.op === 'read' ? { ...call, request: copyReadViewRequest(call.request), ...(call.cursor === undefined ? {} : { cursor: copyBytes(call.cursor, 'cursor') }) } : structuredClone(call)
}

/** Transferables of a result: page and descriptor bytes move, not copy. */
export function readViewTransferables(result: ReadViewCallResult): ArrayBuffer[] {
  const bytes = result.op === 'read' ? result.page : result.op === 'stats' ? result.stats : 'info' in result ? result.info : undefined
  return bytes === undefined || !(bytes.buffer instanceof ArrayBuffer) ? [] : [bytes.buffer]
}
