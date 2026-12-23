/**
 * M6 A1b live validation and diagnostic-delta preflight over internal revision
 * pins (`src/slopifc/wasm/validate_exports.zig`). The worker and the native C
 * ABI share the validator, the 72-byte request and the JSON formats, so a
 * report or delta is byte-identical across transports for the same revisions
 * and options, apart from the owner identity in stamps.
 *
 * `validate` returns an owned report of one committed revision (format 2 for
 * budget version 2, the legacy format 1 for version 1). `validatePreflight`
 * returns the candidate's report and the complete multiset delta of
 * error-severity findings against a baseline (the opened revision by
 * default), independent of `maxDiagnostics`: `new_errors`, `no_new_errors`,
 * or `unknown` when a stop, the key limit, a new coverage gap or an
 * incompatible accounting leaves it incomplete. An `unknown` delta needs an
 * explicit export override; its counts are what it proves.
 *
 * Views. `view` and `baseline` must come from this session. View ids are
 * per model, so two sessions can both hold view 1; each call carries the
 * view's owner identity (its stamp's `owner`, drawn from session entropy)
 * and the owning queue refuses another session's view with
 * `IfcReadViewError` reason `wrong_owner` before it runs.
 *
 * Cancellation. A WASM run cannot be interrupted once it starts. `signal`
 * refuses a call aborted before it is queued, and the returned promise
 * rejects as soon as the signal aborts, whatever the transport. What the
 * abort prevents differs:
 * - a local session refuses the call if it is still queued when it reaches
 *   the front, so it never runs;
 * - a worker session has already posted the call, so an abort after posting
 *   does not stop it: the worker runs it to completion and the result is
 *   discarded.
 * Use `workBudget` to bound a run.
 */
import { checkOptionKeys, preflightKeys, validateKeys } from './option-keys.js'
import { IfcInvalidArgumentError, IfcInvalidStateError } from '../errors.js'
import { checkExpectedRevision } from './named-editor.js'
import { modelReadViewAccess } from './model-access.js'
import { readViewError, IfcReadViewError, type IfcViewStamp, type IfcSessionReadView } from './read-view.js'
import type { IfcValidationDiagnostic, IfcValidationReport } from './validation.types.js'

export type { IfcValidationReport }

export const VALIDATE_REQUEST_BYTES = 72
const FLAG_WORK_BUDGET = 1
const FLAG_MEMORY_LIMIT = 2
const FLAG_EXPECTED_STAMP = 4

export interface IfcLiveValidationOptions {
  /** The current content revision must equal this, or the call refuses with `stale_revision`. */
  readonly expectedRevision?: bigint | number
  /** The current pin stamp must equal this, or the call refuses with `endpoint_expired`. */
  readonly expected?: IfcViewStamp
  /** Validate this view's exact revision instead of the current one. */
  readonly view?: IfcSessionReadView
  readonly profile?: 'ifc-instance-v1'
  /** 2 (default): v2 accounting and report format 2. 1: the legacy v1 report. */
  readonly budgetVersion?: 1 | 2
  /** Work units (`BudgetVersion` in validator.zig); not a time limit. */
  readonly workBudget?: bigint | number
  /** Copied diagnostics (and preflight preview rows). Defaults to 1000; 0 keeps counts only. */
  readonly maxDiagnostics?: number
  /** Working-memory limit in requested bytes. Reaching it stops the run (`memory_limit_exceeded`). */
  readonly memoryLimit?: number
  readonly signal?: AbortSignal
}

export interface IfcPreflightOptions extends IfcLiveValidationOptions {
  /** The baseline revision; defaults to the opened revision. */
  readonly baseline?: IfcSessionReadView
  /** Distinct finding/coverage keys kept per side; defaults to 262,144. Past it the delta is unknown. */
  readonly keyLimit?: number
}

export type IfcValidationKind = 'finding' | 'coverage' | 'run_control'
export type IfcValidationPass = 'header' | 'id_pass' | 'rule_pass'
export type IfcValidationStopReason = 'work_budget_exhausted' | 'cancelled' | 'memory_limit_exceeded'

/** Decimal u64 strings. */
export interface IfcValidationStamp { readonly owner: string; readonly revision: string; readonly storage: string }

export interface IfcValidationDiagnosticV2 extends IfcValidationDiagnostic {
  readonly kind: IfcValidationKind
}

/** Owned JSON-format-2 report (budget version 2), safe to retain after close. */
export interface IfcValidationReportV2 {
  readonly format_version: 2
  readonly phase: 'bind' | 'validate'
  readonly profile: 'ifc-instance-v1'
  /** 2, or 1 for the candidate report of a budget-version-1 preflight (format 2, v1 accounting). */
  readonly budget_version: 1 | 2
  readonly verdict: 'valid' | 'invalid' | 'indeterminate' | null
  readonly schema_release: string | null
  readonly input: IfcValidationStamp | null
  readonly consumed_work: number
  readonly limits: { readonly work_budget: number | null; readonly memory_limit: number | null }
  readonly stop: { readonly pass: IfcValidationPass; readonly reason: IfcValidationStopReason } | null
  readonly counts: { readonly error_findings: number; readonly warning_findings: number; readonly coverage: number; readonly run_control: number }
  readonly coverage: { readonly entities: number; readonly covered_entities: number; readonly complete: boolean } | null
  /** Rule families of the schema outside `ifc-instance-v1`, with their section counts. */
  readonly omissions: readonly { readonly rule: string; readonly sections: number }[]
  readonly stored_count: number
  readonly observed_count: number
  readonly truncated: boolean
  readonly diagnostics: readonly IfcValidationDiagnosticV2[]
}

export type IfcValidationDeltaStatus = 'new_errors' | 'no_new_errors' | 'unknown'
export type IfcValidationDeltaReason = 'incompatible' | 'baseline_stopped' | 'candidate_stopped' | 'baseline_key_limit' | 'candidate_key_limit' | 'coverage_changed'

export interface IfcValidationDeltaSide {
  readonly input: IfcValidationStamp | null
  readonly schema_release: string
  readonly verdict: 'valid' | 'invalid' | 'indeterminate'
  readonly consumed_work: number
  readonly limits: { readonly work_budget: number | null; readonly memory_limit: number | null; readonly key_limit: number }
  readonly stop: IfcValidationReportV2['stop']
  readonly counts: IfcValidationReportV2['counts']
  readonly coverage_complete: boolean
  readonly keys: number
  readonly key_limit_reached: boolean
  readonly complete: boolean
}

export interface IfcValidationDeltaRow {
  readonly kind: IfcValidationKind
  readonly code: number
  readonly name: string
  readonly severity: 'error' | 'warning'
  /** Decimal u64 string. */
  readonly instance_id: string | null
  readonly attribute_path: string | null
  readonly rule_id: string | null
  readonly message: string
  /** Occurrences beyond the other side. */
  readonly count: number
}

export interface IfcValidationDelta {
  readonly format_version: 1
  readonly status: IfcValidationDeltaStatus
  readonly reasons: readonly IfcValidationDeltaReason[]
  readonly profile: 'ifc-instance-v1'
  readonly budget_version: 1 | 2
  readonly schema_release: string
  readonly baseline: IfcValidationDeltaSide
  readonly candidate: IfcValidationDeltaSide
  /** Error-severity finding occurrences new in the candidate (proven when the baseline is complete). */
  readonly new_errors: number
  /** ... resolved since the baseline (proven when the candidate is complete). */
  readonly resolved_errors: number
  readonly new_coverage: number
  readonly resolved_coverage: number
  readonly max_rows: number
  readonly new: readonly IfcValidationDeltaRow[]
  readonly new_truncated: boolean
  readonly resolved: readonly IfcValidationDeltaRow[]
  readonly resolved_truncated: boolean
}

export interface IfcPreflightResult {
  /** The candidate's own report, always in format 2 (whatever the budget version). */
  readonly report: IfcValidationReportV2
  readonly delta: IfcValidationDelta
  /** The cached baseline served: the same stamp, accounting, `keyLimit`,
   * `workBudget` and `memoryLimit`, and complete. The answer is the same
   * either way. */
  readonly baselineCached: boolean
}

/** Owner identity of each nonzero view id in one call. */
export type ViewOwners = readonly (readonly [id: number, owner: bigint])[]

/** Plain data that crosses the session queue. Each nonzero view id travels
 * with its owner identity, which the owning queue checks before WASM sees it. */
export type ValidateCall =
  | { op: 'validate'; view: number; owners: ViewOwners; request: Uint8Array; expectedRevision?: bigint }
  | { op: 'preflight'; baseline: number; candidate: number; owners: ViewOwners; request: Uint8Array; expectedRevision?: bigint }
export type ValidateCallResult =
  | { op: 'validate'; json: string }
  | { op: 'preflight'; json: string; cached: boolean }

function u32(value: number | undefined, fallback: number, what: string): number {
  const result = value ?? fallback
  if (!Number.isInteger(result) || result < 0 || result > 0xffffffff) throw new IfcInvalidArgumentError(`${what} must be an unsigned 32-bit integer`)
  return result
}
function u64(value: bigint | number | undefined, what: string): bigint | undefined {
  if (value === undefined) return undefined
  const result = typeof value === 'bigint' ? value : Number.isSafeInteger(value) ? BigInt(value) : -1n
  if (result < 0n || result >= 1n << 64n) throw new IfcInvalidArgumentError(`${what} must be a non-negative u64`)
  return result
}
function stampWord(value: unknown, what: string): bigint {
  if (typeof value !== 'bigint' || value < 0n || value >= 1n << 64n) throw new IfcInvalidArgumentError(`expected.${what} must be a u64 bigint`)
  return value
}

/** The 72-byte `validation_preflight.WireRequest`. Reads each option once. */
export function encodeValidateRequest(options: IfcPreflightOptions): Uint8Array {
  if (options === null || typeof options !== 'object') throw new IfcInvalidArgumentError('validation options must be an object')
  const profile: unknown = options.profile
  if (profile !== undefined && profile !== 'ifc-instance-v1') throw new IfcInvalidArgumentError('profile must be ifc-instance-v1')
  const version: unknown = options.budgetVersion ?? 2
  if (version !== 1 && version !== 2) throw new IfcInvalidArgumentError('budgetVersion must be 1 or 2')
  const maxDiagnostics = u32(options.maxDiagnostics, 1000, 'maxDiagnostics')
  const keyLimit = u32(options.keyLimit, 0, 'keyLimit')
  const workBudget = u64(options.workBudget, 'workBudget')
  const memoryLimit = options.memoryLimit === undefined ? undefined : u64(options.memoryLimit, 'memoryLimit')
  const expected = options.expected
  let flags = 0
  if (workBudget !== undefined) flags |= FLAG_WORK_BUDGET
  if (memoryLimit !== undefined) flags |= FLAG_MEMORY_LIMIT
  const stamp = expected === undefined ? undefined : { owner: stampWord(expected?.owner, 'owner'), revision: stampWord(expected?.revision, 'revision'), storage: stampWord(expected?.storage, 'storage') }
  if (stamp !== undefined) flags |= FLAG_EXPECTED_STAMP
  const bytes = new Uint8Array(VALIDATE_REQUEST_BYTES)
  const view = new DataView(bytes.buffer)
  view.setUint32(0, 1, true)
  view.setUint32(4, VALIDATE_REQUEST_BYTES, true)
  view.setUint32(8, 1, true)
  view.setUint32(12, version, true)
  view.setUint32(16, flags, true)
  view.setUint32(20, keyLimit, true)
  view.setBigUint64(24, BigInt(maxDiagnostics), true)
  view.setBigUint64(32, workBudget ?? 0n, true)
  view.setBigUint64(40, memoryLimit ?? 0n, true)
  view.setBigUint64(48, stamp?.owner ?? 0n, true)
  view.setBigUint64(56, stamp?.revision ?? 0n, true)
  view.setBigUint64(64, stamp?.storage ?? 0n, true)
  return bytes
}

/** A view's id and owner identity; id 0 for an absent view. */
function viewRef(view: unknown, what: string): { id: number; owner?: bigint } {
  if (view === undefined) return { id: 0 }
  const source = view as { id?: unknown; stamp?: { owner?: unknown } } | null
  const id = source?.id
  const owner = source?.stamp?.owner
  if (typeof id !== 'number' || !Number.isInteger(id) || id <= 0 || id > 0xffffffff || typeof owner !== 'bigint') {
    throw new IfcInvalidArgumentError(`${what} must be a read view from this session`)
  }
  return { id, owner }
}
function viewOwners(...views: { id: number; owner?: bigint }[]): ViewOwners {
  return views.flatMap(view => view.owner === undefined ? [] : [[view.id, view.owner] as const])
}

function expectedRevision(options: IfcLiveValidationOptions): bigint | undefined {
  const value: unknown = options.expectedRevision
  if (value === undefined) return undefined
  if (options.view !== undefined || options.expected !== undefined) throw new IfcInvalidArgumentError('expectedRevision applies to the current revision; do not combine it with view or expected')
  if ((typeof value !== 'bigint' && (typeof value !== 'number' || !Number.isSafeInteger(value))) || (value as number | bigint) < 0) {
    throw new IfcInvalidArgumentError('expectedRevision must be a non-negative bigint or safe integer. Read the current revision and retry.')
  }
  return BigInt(value as number | bigint)
}

/** Copy caller options into a queued call; a bad option is an IfcInvalidArgumentError. */
export function validateCall(options: IfcLiveValidationOptions = {}): ValidateCall {
  checkOptionKeys(options, validateKeys, 'validate()')
  if (options === null || typeof options !== 'object') throw new IfcInvalidArgumentError('validation options must be an object')
  const revision = expectedRevision(options)
  const view = viewRef(options.view, 'view')
  return { op: 'validate', view: view.id, owners: viewOwners(view), request: encodeValidateRequest(options), ...(revision === undefined ? {} : { expectedRevision: revision }) }
}
export function preflightCall(options: IfcPreflightOptions = {}): ValidateCall {
  checkOptionKeys(options, preflightKeys, 'validatePreflight()')
  if (options === null || typeof options !== 'object') throw new IfcInvalidArgumentError('validation options must be an object')
  const revision = expectedRevision(options)
  const baseline = viewRef(options.baseline, 'baseline')
  const candidate = viewRef(options.view, 'view')
  return {
    op: 'preflight', baseline: baseline.id, candidate: candidate.id, owners: viewOwners(baseline, candidate),
    request: encodeValidateRequest(options), ...(revision === undefined ? {} : { expectedRevision: revision }),
  }
}

export function copyValidateCall(call: ValidateCall): ValidateCall {
  return { ...call, owners: call.owners.map(([id, owner]) => [id, owner] as const), request: new Uint8Array(call.request) }
}

/** Refuse a view id whose pin belongs to another session's model. */
function checkOwners(raw: ReturnType<typeof modelReadViewAccess>['raw'], handle: number, owners: ViewOwners): void {
  for (const [id, owner] of owners) {
    const actual = new DataView(raw.viewInfo(handle, id).buffer).getBigUint64(8, true)
    if (actual !== owner) throw new IfcReadViewError('wrong_owner', `view: WrongOwner (view ${id} belongs to another session)`)
  }
}

/** Run one call against an open model, in its owning queue. */
export function dispatchValidate(model: object, call: ValidateCall): ValidateCallResult {
  const { raw, handle } = modelReadViewAccess(model)
  if (!raw.validationSupported()) throw new IfcReadViewError('unsupported', 'view: this WASM binary has no live-validation exports')
  try {
    checkOwners(raw, handle, call.owners)
    // An expected revision pins the current revision once and checks it;
    // the worker thread is the owner lock, so nothing publishes between.
    let pinned = 0
    const target = call.op === 'validate' ? call.view : call.candidate
    if (call.expectedRevision !== undefined && target === 0) {
      pinned = raw.viewAcquire(handle)
      const revision = new DataView(raw.viewInfo(handle, pinned).buffer).getBigUint64(16, true)
      try { checkExpectedRevision(revision, { expectedRevision: call.expectedRevision }) } catch (error) {
        raw.viewRelease(handle, pinned)
        throw error
      }
    }
    try {
      if (call.op === 'validate') return { op: 'validate', json: raw.viewValidate(handle, pinned || call.view, call.request) }
      const result = raw.viewPreflight(handle, call.baseline, pinned || call.candidate, call.request)
      return { op: 'preflight', json: result.json, cached: result.cached }
    } finally {
      if (pinned !== 0) raw.viewRelease(handle, pinned)
    }
  } catch (error) {
    throw readViewError(error)
  }
}

function abortReason(signal: AbortSignal): unknown {
  return signal.reason ?? new DOMException('validation aborted', 'AbortError')
}
function aborted(signal: AbortSignal | undefined): void {
  if (signal?.aborted) throw abortReason(signal)
}

/** Settle with `promise`, or reject as soon as `signal` aborts. A result or
 * failure that arrives after the abort is discarded. */
function untilAborted<T>(promise: Promise<T>, signal: AbortSignal | undefined): Promise<T> {
  if (signal === undefined) return promise
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(abortReason(signal))
    if (signal.aborted) onAbort()
    else signal.addEventListener('abort', onAbort, { once: true })
    promise.then(
      value => { signal.removeEventListener('abort', onAbort); resolve(value) },
      (error: unknown) => { signal.removeEventListener('abort', onAbort); reject(error) },
    )
  })
}

/** Runs one call in the owning queue. A local queue checks `signal` again
 * when the call reaches the front; a worker checks it before posting and
 * then runs the call whatever happens to `signal`. */
export type ValidateInvoke = (call: ValidateCall, signal?: AbortSignal) => Promise<ValidateCallResult>

export function checkAborted(signal: AbortSignal | undefined): void {
  aborted(signal)
}

/** Shared by the local and worker sessions. */
export async function sessionValidate(invoke: ValidateInvoke, options: IfcLiveValidationOptions = {}): Promise<IfcValidationReportV2 | IfcValidationReport> {
  const signal = options?.signal
  const call = validateCall(options)
  aborted(signal)
  let result: ValidateCallResult
  try { result = await untilAborted(invoke(call, signal), signal) } catch (error) { throw readViewError(error) }
  aborted(signal)
  if (result.op !== 'validate') throw new IfcInvalidStateError('unexpected validation response')
  return JSON.parse(result.json) as IfcValidationReportV2 | IfcValidationReport
}

export async function sessionPreflight(invoke: ValidateInvoke, options: IfcPreflightOptions = {}): Promise<IfcPreflightResult> {
  const signal = options?.signal
  const call = preflightCall(options)
  aborted(signal)
  let result: ValidateCallResult
  try { result = await untilAborted(invoke(call, signal), signal) } catch (error) { throw readViewError(error) }
  aborted(signal)
  if (result.op !== 'preflight') throw new IfcInvalidStateError('unexpected preflight response')
  const parsed = JSON.parse(result.json) as { report: IfcValidationReportV2; delta: IfcValidationDelta }
  return { report: parsed.report, delta: parsed.delta, baselineCached: result.cached }
}
