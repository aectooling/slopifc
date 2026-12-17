/**
 * M7 C2 export: revision-bound preflight, the explicit choice it requires,
 * bounded pull-save delivery to a sink, and the receipt.
 *
 * The flow is plain logic over an `IfcModelSession` and an `ExportSink`, so
 * unit tests drive it with a controlled sink and the real WASM session.
 * `ExportDialog` renders it; `export-store` owns its state.
 */
import type { IfcHeaderStamp, IfcModelSession, IfcPreflightResult, IfcValidationDelta, IfcValidationDeltaReason, IfcValidationDeltaRow, IfcValidationDeltaSide } from '@aectooling/slopifc-wasm'
import { Sha256 } from './sha256'

/** Preview rows requested from preflight. The delta's counts are never capped. */
export const PREVIEW_ROWS = 50
/** Characters of a finding message shown before it is truncated. */
export const PREVIEW_TEXT = 160
/** Pull-save chunk size: the most bytes in flight between worker and sink. */
export const EXPORT_CHUNK = 1 << 20

export type ExportCheck =
  | { state: 'checking'; revision: number }
  | { state: 'ready'; revision: number; result: IfcPreflightResult; checkedAt: string; ms: number }
  | { state: 'failed'; revision: number; reason: string }
  /** The user explicitly skipped preflight for this revision. */
  | { state: 'skipped'; revision: number }

/** What the current check allows, and the confirmation it requires. */
export type ExportGate =
  | { kind: 'pending' }
  | { kind: 'clear' }
  | { kind: 'issues'; newErrors: number }
  | { kind: 'incomplete'; provenNewErrors: number }
  | { kind: 'stale'; checked: number; current: number }
  | { kind: 'failed'; reason: string }
  | { kind: 'skipped' }

/** The explicit choice stored in the receipt. */
export type ExportChoice = 'no-new-errors' | 'export-with-issues' | 'export-without-complete-check' | 'skipped-check'

export function exportGate(check: ExportCheck | undefined, revision: number): ExportGate {
  if (!check || check.state === 'checking') return { kind: 'pending' }
  if (check.revision !== revision) return { kind: 'stale', checked: check.revision, current: revision }
  if (check.state === 'failed') return { kind: 'failed', reason: check.reason }
  if (check.state === 'skipped') return { kind: 'skipped' }
  const delta = check.result.delta
  if (delta.status === 'unknown') return { kind: 'incomplete', provenNewErrors: delta.new_errors }
  if (delta.status === 'new_errors') return { kind: 'issues', newErrors: delta.new_errors }
  return { kind: 'clear' }
}

/** The choice a gate needs, or undefined while it cannot export. */
export function exportChoice(gate: ExportGate): ExportChoice | undefined {
  switch (gate.kind) {
    case 'clear': return 'no-new-errors'
    case 'issues': return 'export-with-issues'
    case 'incomplete': case 'failed': return 'export-without-complete-check'
    case 'skipped': return 'skipped-check'
    default: return undefined
  }
}

export const choiceLabel: Record<ExportChoice, string> = {
  'no-new-errors': 'Export IFC',
  'export-with-issues': 'Export with issues',
  'export-without-complete-check': 'Export without a complete check',
  'skipped-check': 'Export without checking',
}

const reasonText: Record<IfcValidationDeltaReason, string> = {
  incompatible: 'The opened file and this revision use different schema or rule accounting.',
  baseline_stopped: 'The check of the opened file stopped before it finished.',
  candidate_stopped: 'The check of this revision stopped before it finished.',
  baseline_key_limit: 'The opened file has too many distinct findings to compare.',
  candidate_key_limit: 'This revision has too many distinct findings to compare.',
  coverage_changed: 'This revision has values the validator cannot check that the opened file did not, including edits inside values it already could not check.',
}
export const deltaReasonText = (reason: IfcValidationDeltaReason) => reasonText[reason]

export type PreviewRow = { key: string; target: string; text: string; truncated: boolean; count: number; kind: IfcValidationDeltaRow['kind']; id?: number }
export type PreviewList = { rows: PreviewRow[]; occurrences: number; shown: number; truncated: boolean }
export type DeltaSummary = {
  status: IfcValidationDelta['status']
  newErrors: number
  resolvedErrors: number
  newCoverage: number
  resolvedCoverage: number
  reasons: string[]
  newRows: PreviewList
  resolvedRows: PreviewList
  /** Findings the opened file already had: shown, never blocking. */
  baselineErrors: number
  omissions: string[]
  coverageComplete: boolean
  /** New counts are proven when the baseline side completed, resolved ones when the candidate did. */
  newProven: boolean
  resolvedProven: boolean
}

function previewRow(row: IfcValidationDeltaRow, index: number): PreviewRow {
  const id = row.instance_id === null ? undefined : Number(row.instance_id)
  const target = [id === undefined ? 'File' : `#${row.instance_id}`, row.attribute_path, row.rule_id && row.rule_id !== row.name ? row.rule_id : undefined].filter(Boolean).join(' · ')
  const message = row.message || (row.kind === 'coverage' ? 'This value cannot be checked.' : row.name)
  const truncated = message.length > PREVIEW_TEXT
  return { key: `${index}:${row.kind}:${row.instance_id}:${row.attribute_path}:${row.rule_id}`, target, text: truncated ? `${message.slice(0, PREVIEW_TEXT - 1)}…` : message, truncated, count: row.count, kind: row.kind, ...(id !== undefined && Number.isSafeInteger(id) ? { id } : {}) }
}

function previews(rows: readonly IfcValidationDeltaRow[], occurrences: number, truncated: boolean, limit: number): PreviewList {
  const shown = Math.min(rows.length, limit)
  return { rows: rows.slice(0, shown).map(previewRow), occurrences, shown, truncated: truncated || rows.length > shown || rows.reduce((sum, row) => sum + row.count, 0) < occurrences }
}

/** Counts are exact; the row previews are bounded by `limit` and by the delta's own cap. */
export function summarizeDelta(result: IfcPreflightResult, limit = PREVIEW_ROWS): DeltaSummary {
  const delta = result.delta
  return {
    status: delta.status,
    newErrors: delta.new_errors,
    resolvedErrors: delta.resolved_errors,
    newCoverage: delta.new_coverage,
    resolvedCoverage: delta.resolved_coverage,
    reasons: delta.reasons.map(deltaReasonText),
    newRows: previews(delta.new, delta.new_errors + delta.new_coverage, delta.new_truncated, limit),
    resolvedRows: previews(delta.resolved, delta.resolved_errors + delta.resolved_coverage, delta.resolved_truncated, limit),
    baselineErrors: delta.baseline.counts.error_findings,
    omissions: result.report.omissions.filter(omission => omission.sections > 0).map(omission => `${omission.rule} (${omission.sections.toLocaleString()})`),
    coverageComplete: delta.candidate.coverage_complete,
    newProven: delta.baseline.complete && !delta.reasons.includes('incompatible'),
    resolvedProven: delta.candidate.complete && !delta.reasons.includes('incompatible'),
  }
}

/** Run preflight for the current revision, bound to it. */
export async function runExportCheck(session: IfcModelSession, revision: number, options: { maxDiagnostics?: number; signal?: AbortSignal; workBudget?: number } = {}): Promise<ExportCheck> {
  const started = performance.now()
  try {
    const result = await session.validatePreflight({ expectedRevision: revision, maxDiagnostics: options.maxDiagnostics ?? PREVIEW_ROWS, ...(options.signal ? { signal: options.signal } : {}), ...(options.workBudget === undefined ? {} : { workBudget: options.workBudget }) })
    return { state: 'ready', revision, result, checkedAt: new Date().toISOString(), ms: performance.now() - started }
  } catch (error) {
    return { state: 'failed', revision, reason: error instanceof Error ? error.message : String(error) }
  }
}

// -- delivery ---------------------------------------------------------------

/** A destination that applies backpressure: each write resolves when the
 * chunk is accepted, `close` when the destination has committed it. */
export interface ExportSink {
  readonly kind: 'file' | 'download'
  /** Verified sinks acknowledge after close; a download only hands off. */
  readonly verifiesDestination: boolean
  write(chunk: Uint8Array): Promise<void>
  close(): Promise<void>
  abort(reason: string): Promise<void>
  /** The committed bytes, when the destination can be read back. */
  readBack?(): Promise<Blob | undefined>
}

export type DeliveryState =
  /** The destination closed and the session acknowledged the save. */
  | 'saved'
  /** Handed to the browser; the revision stays unsaved until Mark as saved. */
  | 'download-requested'
  /** The destination closed and the core shows this acknowledgement did not
   * land; retry, or leave it unsaved. */
  | 'unacknowledged'
  /** It is not known whether this acknowledgement landed (no answer from the
   * core): held and blocking until Check again gets an answer. */
  | 'uncertain'
  /** Written and closed, but it could not be read back (no read API, or over
   * the read-back limit): unsaved until the user marks it saved (owner). */
  | 'unverified'
  /** A newer revision exists; the saved point did not move. */
  | 'superseded'
  | 'cancelled'
  | 'failed'
  /** A requested download the user chose to leave unsaved (receipts only). */
  | 'left-unsaved'

export type Delivery = {
  state: DeliveryState
  /** True once `beginSave` succeeded: only then can a file exist and a receipt be made. */
  begun: boolean
  byteLength: number
  delivered: number
  sha256?: string
  revision: number
  token?: number
  reason?: string
  /** The destination read back before anything was acknowledged. */
  readBack?: { state: 'matched' | 'mismatch' | 'unavailable'; detail: string }
  /** The receipt a held delivery belongs to (export store). */
  receiptId?: string
  /** The user chose Mark as saved; kept across retries of that acknowledgement. */
  confirmedByUser?: boolean
}

/** Where an export is: shown while it runs. Cancel export is offered in every step but the acknowledgement. */
export type ExportStep = 'destination' | 'stamping' | 'checking' | 'writing' | 'verifying' | 'acknowledging'

export type DeliverOptions = {
  revision: number
  chunkSize?: number
  signal?: AbortSignal
  onProgress?: (delivered: number, total: number) => void
  onStep?: (step: ExportStep) => void
}

/** The session calls a pull save makes; a test harness can wrap them. */
export type SaveSession = Pick<IfcModelSession, 'beginSave' | 'nextSaveChunk' | 'acceptSaveChunk' | 'cancelSave' | 'releaseSave' | 'saveState'>

/**
 * Did *this* pull's final acceptance land? Asked of the core by its own token
 * (`saveState`, which changes nothing), never inferred from the saved
 * revision (another save can share it). `complete`: it landed (`true`).
 * `pending`: it did not, and can still be retried (`false`). `failed`: a newer
 * revision or storage change refused the pull for good (`'stale'`: newer
 * edits, Not saved). Reading another chunk cannot tell these apart: a pending
 * and a failed pull refuse it with the same `invalid_state` code (round 11).
 * Anything else, or no answer, is `undefined`: Not confirmed.
 */
export async function acknowledgementLanded(session: SaveSession, token: number): Promise<boolean | 'stale' | undefined> {
  try {
    const state = await withDeadline(session.saveState(token), 'the check')
    if (state === 'complete') return true
    if (state === 'pending') return false
    if (state === 'failed') return 'stale'
    // ready, cancelled, disposed, released, or foreign (another session
    // issued this token number, round 12): a held token is never in these,
    // and none of them says whether the acceptance landed: Not confirmed.
    return undefined
  } catch (error) {
    return stale(error) ? 'stale' : undefined
  }
}

/**
 * Release a save token, fire-and-forget (round 11): no outcome, guard, queue
 * slot or label waits on it, and neither a rejection nor a synchronous throw
 * escapes. A release never acknowledges, so a failed one changes nothing.
 */
export function releaseToken(session: Pick<SaveSession, 'releaseSave'>, token: number): void {
  try { void session.releaseSave(token).catch(() => false) } catch { /* Release never acknowledges. */ }
}

/** How long an acknowledgement, or a question about one, may go unanswered
 * before it counts as no answer (Not confirmed). */
export const ACK_DEADLINE_MS = 10_000
/** A worker reply that never came: the request may or may not have landed. */
export class NoAnswerError extends Error { constructor(what: string, ms: number) { super(`no answer to ${what} within ${ms >= 1000 ? `${Math.round(ms / 1000)} s` : `${ms} ms`}`) } }
/** Reject with NoAnswerError once the deadline passes; the late reply is ignored. */
export function withDeadline<T>(request: Promise<T>, what: string, ms = ACK_DEADLINE_MS): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined
  const deadline = new Promise<never>((_, reject) => { timer = setTimeout(() => reject(new NoAnswerError(what, ms)), ms) })
  void request.catch(() => {})
  return Promise.race([request, deadline]).finally(() => clearTimeout(timer))
}

/** The reason for an acknowledgement whose outcome the core has not answered. */
export const ACK_UNCERTAIN = 'It is not known whether this save was acknowledged. Check again; until then this revision is not treated as saved.'
/** Check again found the earlier acceptance never reached the model. */
export const NOT_LANDED = 'The file was written, but Mark as saved did not reach the model. Retry acknowledgement, or leave this revision unsaved.'

/** The receipt reason for a cancel that arrived after the destination closed. */
export const CLOSE_CANCELLED = 'Cancelled while the file was closing. The file may exist at the destination, but this revision was not marked as saved.'
/** The receipt reason when the destination does not read back what was written (S10). */
export const READBACK_MISMATCH = 'The file read back from the destination does not match what was written. This revision was not marked as saved; export again.'
/** The receipt reason when reading the destination back failed (owner: a failure). */
export const READBACK_FAILED = 'The file was written, but it could not be read back to check it. This revision was not marked as saved; export again.'
/** The receipt note when the destination cannot be read back at all (owner: you decide). */
export const READBACK_UNAVAILABLE = 'The file was written and closed, but this destination cannot be read back to check it. This revision stays unsaved until you mark it as saved.'

const stale = (error: unknown) => error instanceof Error && ((error as { code?: string }).code === 'stale_revision' || /RevisionChanged|StorageChanged|stale|older content revision|model changed/i.test(error.message))
const message = (error: unknown) => error instanceof Error ? error.message : String(error)

/**
 * Pull the pinned revision through `sink`. The final chunk is accepted (which
 * acknowledges the save) only after a verified sink has closed. A download
 * sink cannot verify its destination, so its final chunk stays pending and
 * the delivery keeps its token for an explicit `acknowledgeDelivery`.
 * Every other path releases the token.
 */
export async function deliver(session: SaveSession, sink: ExportSink, options: DeliverOptions): Promise<Delivery> {
  const { revision } = options
  let token: number | undefined, byteLength = 0, delivered = 0, keep = false
  const hash = new Sha256()
  const result = (state: DeliveryState, extra: Partial<Delivery> = {}): Delivery => ({ state, begun: token !== undefined, byteLength, delivered, revision, ...extra })
  try {
    // The destination may already exist (a picked file's swap file): discard it.
    if (options.signal?.aborted) { await sink.abort('cancelled'); return result('cancelled', { reason: 'Cancelled before writing. The file was not saved.' }) }
    let begun
    try { begun = await session.beginSave({ chunkSize: options.chunkSize ?? EXPORT_CHUNK, expectedRevision: revision }) }
    catch (error) { await sink.abort('not started'); return result(stale(error) ? 'superseded' : 'failed', { reason: message(error) }) }
    token = begun.token; byteLength = begun.byteLength
    options.onProgress?.(0, byteLength)
    for (;;) {
      if (options.signal?.aborted) {
        await session.cancelSave(token).catch(() => {})
        await sink.abort('cancelled')
        return result('cancelled', { reason: 'Cancelled while writing. The file was not saved.' })
      }
      let chunk: Uint8Array | undefined
      try { chunk = await session.nextSaveChunk(token) }
      catch (error) { await sink.abort('read failed'); return result(stale(error) ? 'superseded' : 'failed', { reason: message(error) }) }
      // Checked after every await: a cancel seen while the chunk was read
      // never reaches sink.write.
      if (options.signal?.aborted) {
        await session.cancelSave(token).catch(() => {})
        await sink.abort('cancelled')
        return result('cancelled', { reason: 'Cancelled while writing. The file was not saved.' })
      }
      if (!chunk) break
      // Hash before the sink sees the chunk: the digest names the bytes sent,
      // even if a destination reuses or transfers the buffer it was given.
      hash.update(chunk)
      try { await sink.write(chunk) }
      catch (error) {
        await session.cancelSave(token).catch(() => {})
        await sink.abort('write failed')
        return result(options.signal?.aborted ? 'cancelled' : 'failed', { reason: `Could not write the file: ${message(error)}` })
      }
      delivered += chunk.byteLength
      options.onProgress?.(delivered, byteLength)
      if (delivered >= byteLength) break
      try { await session.acceptSaveChunk(token) }
      catch (error) { await sink.abort('accept failed'); return result(stale(error) ? 'superseded' : 'failed', { reason: message(error) }) }
    }
    const sha256 = hash.hex()
    // A cancel during the final write still stops before the file commits.
    if (options.signal?.aborted) {
      await session.cancelSave(token).catch(() => {})
      await sink.abort('cancelled')
      return result('cancelled', { reason: 'Cancelled while writing. The file was not saved.' })
    }
    if (delivered !== byteLength) { await sink.abort('short'); return result('failed', { sha256, reason: `Delivered ${delivered} of ${byteLength} bytes.` }) }
    try { await sink.close() }
    catch (error) {
      await session.cancelSave(token).catch(() => {})
      return result('failed', { sha256, reason: `The destination did not close: ${message(error)}` })
    }
    // A cancel while the destination closed: the file may now exist, but the
    // user withdrew the save, so it is never acknowledged.
    if (options.signal?.aborted) {
      await session.cancelSave(token).catch(() => {})
      return result('cancelled', { sha256, reason: CLOSE_CANCELLED })
    }
    // Read the destination back before anything is acknowledged (owner, S10):
    // - matched: acknowledge;
    // - mismatch, or a read that throws: Not saved;
    // - unavailable (no read API, or over the limit): "Written, not verified",
    //   held for Mark as saved / Leave unsaved like a requested download.
    options.onStep?.('verifying')
    let readBack: NonNullable<Delivery['readBack']>
    try { readBack = await verifyReadBack(await sink.readBack?.(), { byteLength, sha256 }, undefined, sink.kind) }
    catch (error) {
      await session.cancelSave(token).catch(() => {})
      return result('failed', { sha256, readBack: { state: 'unavailable', detail: `Reading the file back failed: ${message(error)}` }, reason: READBACK_FAILED })
    }
    if (readBack.state === 'mismatch') {
      await session.cancelSave(token).catch(() => {})
      return result('failed', { sha256, readBack, reason: READBACK_MISMATCH })
    }
    if (options.signal?.aborted) {
      await session.cancelSave(token).catch(() => {})
      return result('cancelled', { sha256, readBack, reason: CLOSE_CANCELLED })
    }
    if (!sink.verifiesDestination) { keep = true; return result('download-requested', { sha256, token, readBack }) }
    if (readBack.state === 'unavailable') { keep = true; return result('unverified', { sha256, token, readBack, reason: READBACK_UNAVAILABLE }) }
    options.onStep?.('acknowledging')
    const acknowledged = await acknowledgeDelivery(session, result('unacknowledged', { sha256, token, readBack }), { first: true })
    keep = acknowledged.state === 'unacknowledged' || acknowledged.state === 'uncertain'
    return acknowledged
  } finally {
    if (token !== undefined && !keep) releaseToken(session, token)
  }
}

/**
 * Accept the held final chunk: the M5 acknowledgement. A newer revision
 * refuses it (`superseded`). When the reply is lost, the core is asked about
 * this pull's own token: landed is `saved`, not landed is `unacknowledged`
 * (retry or leave unsaved), and no answer is `uncertain` (held; Check again).
 * A held `unacknowledged` or `uncertain` delivery asks first, then accepts
 * only if the earlier attempt did not land. A terminal outcome releases the token.
 */
export async function acknowledgeDelivery(session: SaveSession, delivery: Delivery, options: { confirmedByUser?: boolean; /** deliver()'s own first acceptance: nothing was sent before. */ first?: boolean; /** Check again: ask about the earlier acceptance, never send a new one. */ checkOnly?: boolean } = {}): Promise<Delivery> {
  if (delivery.token === undefined || !['download-requested', 'unacknowledged', 'unverified', 'uncertain'].includes(delivery.state)) return delivery
  const token = delivery.token
  const held: Delivery = { ...delivery, ...(delivery.confirmedByUser || options.confirmedByUser ? { confirmedByUser: true } : {}) }
  const superseded: Delivery = { ...held, state: 'superseded', reason: 'The model changed after this export. Newer edits stay unsaved.' }
  const unknown = (detail: string): Delivery => ({ ...held, state: 'uncertain', reason: `${ACK_UNCERTAIN} (${detail})` })
  let next: Delivery
  try {
    if (!options.first && (delivery.state === 'unacknowledged' || delivery.state === 'uncertain')) {
      const landed = await acknowledgementLanded(session, token)
      if (landed === undefined) return unknown('the core did not answer')
      if (landed === true) next = { ...held, state: 'saved', reason: undefined }
      else if (landed === 'stale') next = superseded
      // The earlier acceptance did not land. Checking never sends another:
      // the user decides again (Retry, or Leave unsaved).
      else if (options.checkOnly) return { ...held, state: 'unacknowledged', reason: NOT_LANDED }
      else next = await accept()
    } else next = await accept()
  } catch (error) {
    if (stale(error)) next = superseded
    else {
      // The reply may be lost after the core accepted: ask about this pull.
      const landed = await acknowledgementLanded(session, token)
      if (landed === true) next = { ...held, state: 'saved', reason: undefined }
      else if (landed === 'stale') next = superseded
      else if (landed === false) return { ...held, state: 'unacknowledged', reason: `The file was written, but it was not marked as saved: ${message(error)}` }
      else return unknown(message(error))
    }
  }
  // Publish the outcome first; the release is fire-and-forget and never delays
  // or changes it (rounds 10 and 11).
  releaseToken(session, token)
  const { token: _released, ...rest } = next
  void _released
  return rest

  async function accept(): Promise<Delivery> {
    const complete = await withDeadline(session.acceptSaveChunk(token), 'Mark as saved')
    return complete ? { ...held, state: 'saved', reason: undefined } : { ...held, state: 'failed', reason: 'The save did not complete.' }
  }
}

/** Abandon a held delivery without acknowledging it. Returns at once: the
 * cancel and release run in the background and nothing waits on them (round 11). */
export function releaseDelivery(session: SaveSession, delivery: Delivery): Delivery {
  if (delivery.token === undefined) return delivery
  const token = delivery.token
  void (async () => { try { await session.cancelSave(token) } catch { /* Cancel never acknowledges. */ } })().then(() => releaseToken(session, token))
  const { token: _released, ...rest } = delivery
  void _released
  return rest
}

// -- sinks ------------------------------------------------------------------

/** Browser Download: collect chunks, hand one Blob to the browser on close. */
export function downloadSink(name: string, handoff: (blob: Blob, name: string) => void = triggerDownload): ExportSink & { blob?: Blob } {
  const parts: Uint8Array[] = []
  const sink: ExportSink & { blob?: Blob } = {
    kind: 'download',
    verifiesDestination: false,
    async write(chunk) { parts.push(chunk) },
    async close() {
      sink.blob = new Blob(parts.map(part => part.buffer instanceof ArrayBuffer && part.byteOffset === 0 && part.byteLength === part.buffer.byteLength ? part.buffer : part.slice().buffer), { type: 'application/x-step' })
      parts.length = 0
      handoff(sink.blob, name)
    },
    async abort() { parts.length = 0 },
    async readBack() { return sink.blob },
  }
  return sink
}

function triggerDownload(blob: Blob, name: string) {
  const url = URL.createObjectURL(blob)
  try {
    const link = document.createElement('a')
    link.href = url; link.download = name; link.click()
  } finally { setTimeout(() => URL.revokeObjectURL(url), 30_000) }
}

type WritableFile = { write(data: Uint8Array): Promise<void>; close(): Promise<void>; abort(reason?: unknown): Promise<void> }
export type SaveFileHandle = { name: string; createWritable(): Promise<WritableFile>; getFile?(): Promise<Blob> }
type SavePicker = (options: { suggestedName: string; types: { description: string; accept: Record<string, string[]> }[] }) => Promise<SaveFileHandle>

/** The File System Access save picker, where the browser offers one. */
export function savePicker(): SavePicker | undefined {
  const picker = (globalThis as { showSaveFilePicker?: SavePicker }).showSaveFilePicker
  return typeof picker === 'function' ? picker.bind(globalThis) : undefined
}

/** A picked file: each write awaits the stream, and close commits it. */
export async function fileSink(handle: SaveFileHandle): Promise<ExportSink> {
  const writable = await handle.createWritable()
  return {
    kind: 'file',
    verifiesDestination: true,
    write: chunk => writable.write(chunk),
    close: () => writable.close(),
    abort: async reason => { await writable.abort(reason).catch(() => {}) },
    readBack: async () => handle.getFile?.(),
  }
}

export const editedName = (name: string) => `${name.replace(/\.ifc$/i, '')}-edited.ifc`
export const ifcName = (name: string) => /\.ifc$/i.test(name.trim()) ? name.trim() : `${name.trim()}.ifc`

// -- receipt ----------------------------------------------------------------

export type ExportValidation = {
  choice: ExportChoice
  status: IfcValidationDelta['status'] | 'skipped' | 'failed'
  revision: number
  newErrors?: number
  resolvedErrors?: number
  newCoverage?: number
  resolvedCoverage?: number
  reasons?: IfcValidationDeltaReason[]
  /** New-error counts are proven only when the baseline side completed. */
  newProven?: boolean
  checkedAt?: string
  failure?: string
  /** `checkDigest` of the check bound to the written revision (absent when skipped). */
  digest?: string
}

/** Named saved points (C3) attach here once public retention lands. */
export type SavedPointHook = (receipt: ExportReceipt) => void

export type ExportReceipt = {
  id: string
  name: string
  destination: 'file' | 'download'
  time: string
  revision: number
  byteLength: number
  delivered: number
  sha256?: string
  state: DeliveryState
  reason?: string
  validation: ExportValidation
  headerStamp?: { timestamp: string; authors: string[]; originatingSystem: string }
  /** Set when the user confirmed a download with Mark as saved. */
  confirmedByUser?: boolean
  /** Fresh-output check of the committed bytes, when they can be read back. */
  readBack?: { state: 'matched' | 'mismatch' | 'unavailable'; detail: string }
}

export function exportValidation(check: ExportCheck | undefined, choice: ExportChoice): ExportValidation {
  if (!check || check.state === 'checking' || check.state === 'skipped') return { choice, status: 'skipped', revision: check?.revision ?? -1 }
  if (check.state === 'failed') return { choice, status: 'failed', revision: check.revision, failure: check.reason }
  const delta = check.result.delta
  return { choice, status: delta.status, revision: check.revision, newErrors: delta.new_errors, resolvedErrors: delta.resolved_errors, newCoverage: delta.new_coverage, resolvedCoverage: delta.resolved_coverage, reasons: [...delta.reasons], newProven: delta.baseline.complete && !delta.reasons.includes('incompatible'), checkedAt: check.checkedAt }
}

export const deliveryLabel: Record<DeliveryState, string> = {
  saved: 'Saved',
  'download-requested': 'Download requested',
  unacknowledged: 'Written, not marked as saved',
  superseded: 'Not marked as saved: newer edits',
  cancelled: 'Cancelled',
  failed: 'Not saved',
  'left-unsaved': 'Left unsaved',
  unverified: 'Written, not verified',
  uncertain: 'Not confirmed',
}

export function validationLine(validation: ExportValidation): string {
  const counts = `${validation.newErrors ?? 0} new, ${validation.resolvedErrors ?? 0} resolved`
  switch (validation.status) {
    case 'no_new_errors': return `No new errors (${counts})`
    case 'new_errors': return `${validation.newErrors} new error${validation.newErrors === 1 ? '' : 's'} (${counts}); exported with issues`
    case 'unknown': return `Incomplete check${validation.newProven ? ` (${validation.newErrors ?? 0} new error${validation.newErrors === 1 ? '' : 's'} proven)` : ''}; exported without a complete check`
    case 'failed': return `Check failed; exported without a complete check`
    default: return 'Not checked; exported without checking'
  }
}

export function receiptText(receipt: ExportReceipt): string {
  return [
    `${deliveryLabel[receipt.state]}: ${receipt.name}`,
    `Revision ${receipt.revision}`,
    `${receipt.delivered.toLocaleString()} of ${receipt.byteLength.toLocaleString()} bytes`,
    `SHA-256: ${receipt.sha256 ?? 'not computed'}`,
    `Validation: ${validationLine(receipt.validation)}`,
    ...(receipt.headerStamp ? [`FILE_NAME stamped: ${receipt.headerStamp.timestamp}, ${receipt.headerStamp.authors.join('; ') || 'no authors'}, ${receipt.headerStamp.originatingSystem}`] : []),
    ...(receipt.readBack ? [`Read-back: ${receipt.readBack.detail}`] : []),
    ...(receipt.reason ? [receipt.reason] : []),
  ].join('\n')
}

export function receiptJson(receipt: ExportReceipt, check?: ExportCheck): string {
  return JSON.stringify({ format: 'slopifc-export-receipt-v1', ...receipt, preflight: check?.state === 'ready' && check.revision === receipt.revision ? check.result : null }, (_, value) => typeof value === 'bigint' ? String(value) : value, 2)
}

/** Compare read-back bytes with the streamed digest. A download can only be
 * checked as the Blob handed to the browser, never as the browser's saved copy. */
export async function verifyReadBack(blob: Blob | undefined, receipt: Pick<ExportReceipt, 'byteLength' | 'sha256'>, limit = 512 << 20, source: 'file' | 'download' = 'file'): Promise<NonNullable<ExportReceipt['readBack']>> {
  if (!blob) return { state: 'unavailable', detail: 'The destination cannot be read back.' }
  if (blob.size > limit) return { state: 'unavailable', detail: `Not checked: ${blob.size.toLocaleString()} bytes exceeds the ${limit.toLocaleString()}-byte read-back limit.` }
  const hash = new Sha256()
  const reader = blob.stream().getReader()
  for (;;) { const { done, value } = await reader.read(); if (done) break; hash.update(value) }
  const digest = hash.hex()
  return blob.size === receipt.byteLength && digest === receipt.sha256
    ? { state: 'matched', detail: source === 'download' ? `Checked the ${blob.size.toLocaleString()} bytes handed to the browser; SHA-256 matches. The browser's saved copy cannot be read back.` : `Read back ${blob.size.toLocaleString()} bytes; SHA-256 matches.` }
    : { state: 'mismatch', detail: `${source === 'download' ? 'The bytes handed to the browser are' : 'Read back'} ${blob.size.toLocaleString()} bytes with SHA-256 ${digest}; it does not match the export.` }
}


// -- one export, start to finish ---------------------------------------------

/** What the user reviewed and confirmed: frozen at confirm, never re-read. */
export type Reviewed = { modelId: string; revision: number; choice: ExportChoice; check: ExportCheck; digest: string | null }
export type Intent = { attemptId: number; name: string; destination: 'file' | 'download'; stamp?: IfcHeaderStamp; reviewed: Reviewed; time: string }

/** Everything `runExport` touches outside its inputs. */
export type ExportPorts = {
  session: SaveSession
  signal: AbortSignal
  /** The model's current revision, or undefined once it is gone. */
  revision(): number | undefined
  /** The destination; undefined when the picker was dismissed. */
  openSink(destination: Intent['destination'], name: string): Promise<ExportSink | undefined>
  /** Apply the stamp pinned to `expectedRevision` as one undo entry; resolves the stamped revision. */
  stamp(stamp: IfcHeaderStamp, expectedRevision: number): Promise<number>
  check(revision: number): Promise<ExportCheck>
  /** Move the viewer's saved point once the core acknowledged `revision`. */
  saved(revision: number): Promise<void>
  step?(step: ExportStep): void
  progress?(delivered: number, total: number): void
}

/** Nothing was written (`review`), or a pull began and has a receipt. */
export type ExportOutcome =
  | { kind: 'review'; message: string; stampedRevision?: number; check?: ExportCheck }
  | { kind: 'receipt'; receipt: ExportReceipt; delivery: Delivery; stampedRevision?: number; /** The check bound to the written revision (the re-check when stamped). */ check: ExportCheck }

/** Thrown by a stamp port that saw the cancel before it ran. */
export class ExportCancelled extends Error { constructor() { super('Export cancelled.') } }

export const EXPORT_CANCELLED = 'Export cancelled. Nothing was written.'
export const STAMP_STAYS = ' The FILE_NAME stamp was applied when you confirmed this export and stays; Undo removes it.'
export const RECHECK_DIFFERS = 'The check of the stamped revision differs from the one you reviewed. Nothing was written; review it and export again.'
export const TRUNCATED_STAMP = 'The check lists more rows than it shows, so a stamped revision cannot be proven to check the same. Nothing was written; export without the FILE_NAME stamp.'

const truncated = (check: ExportCheck) => check.state === 'ready' && (check.result.delta.new_truncated || check.result.delta.resolved_truncated)

function canonical(value: unknown): string {
  if (value === null || value === undefined) return 'null'
  if (typeof value === 'bigint') return JSON.stringify(String(value))
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`
  if (typeof value === 'object') return `{${Object.keys(value as object).sort().map(key => `${JSON.stringify(key)}:${canonical((value as Record<string, unknown>)[key])}`).join(',')}}`
  return JSON.stringify(value)
}
const side = (value: IfcValidationDeltaSide) => ({ verdict: value.verdict, stop: value.stop, counts: value.counts, coverage_complete: value.coverage_complete, keys: value.keys, key_limit_reached: value.key_limit_reached, complete: value.complete, limits: value.limits, schema_release: value.schema_release })
const rows = (list: readonly IfcValidationDeltaRow[]) => list.map(row => [row.kind, row.code, row.severity, row.instance_id, row.attribute_path, row.rule_id, row.message, row.count])

/**
 * The part of a check that must be identical for a stamped revision to count
 * as the one reviewed. Revision, input stamps, consumed work, timings,
 * `baselineCached` and the report's diagnostics are left out; rows are in key
 * order already. A failed check digests as "failed", so failed equals failed.
 */
export function checkProjection(check: ExportCheck): unknown {
  if (check.state === 'failed') return { state: 'failed' }
  if (check.state !== 'ready') return { state: check.state }
  const { delta, report } = check.result
  return {
    state: 'ready',
    delta: {
      status: delta.status, reasons: [...delta.reasons].sort(), profile: delta.profile, budget_version: delta.budget_version, schema_release: delta.schema_release,
      baseline: side(delta.baseline), candidate: side(delta.candidate),
      new_errors: delta.new_errors, resolved_errors: delta.resolved_errors, new_coverage: delta.new_coverage, resolved_coverage: delta.resolved_coverage,
      new: rows(delta.new), new_truncated: delta.new_truncated, resolved: rows(delta.resolved), resolved_truncated: delta.resolved_truncated,
    },
    report: { verdict: report.verdict, counts: report.counts, coverage: report.coverage, omissions: report.omissions, stop: report.stop, observed_count: report.observed_count },
  }
}
/** D = sha256(canonicalJSON(projection(check))). Null for a skipped check. */
export function checkDigest(check: ExportCheck): string | null {
  if (check.state === 'skipped' || check.state === 'checking') return null
  const hash = new Sha256()
  hash.update(new TextEncoder().encode(canonical(checkProjection(check))))
  return hash.hex()
}

/** Why a FILE_NAME stamp would be refused, checked before the picker opens. Mirrors the core's rules. */
export function stampProblem(stamp: IfcHeaderStamp): string | undefined {
  const texts = [...stamp.authors, stamp.originatingSystem]
  if (!stamp.authors.length) return 'FILE_NAME needs at least one author.'
  if (!stamp.originatingSystem) return 'FILE_NAME needs an originating system.'
  if (texts.some(text => [...text].length > 256)) return 'Each FILE_NAME text is at most 256 characters.'
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:[.,]\d+)?(?:Z|[+-]\d{2}(?::\d{2})?)?$/.exec(stamp.timestamp)
  if (!match) return 'The timestamp must look like 2026-11-24T09:30:00Z.'
  const [year, month, day, hour, minute, second] = match.slice(1).map(Number)
  const last = new Date(Date.UTC(year, month, 0)).getUTCDate()
  if (month < 1 || month > 12 || day < 1 || day > last || hour > 24 || minute > 59 || second > 60 || hour === 24 && (minute || second)) return 'The timestamp is not a valid date and time.'
  return undefined
}

function receiptFor(intent: Intent, delivery: Delivery, check: ExportCheck, written: number, stamped: boolean, note = ''): ExportReceipt {
  // I3: the check must already be bound to the written revision; never relabel it.
  if (check.revision !== written) throw new Error(`The check is for revision ${check.revision}, not the written revision ${written}`)
  const validation = { ...exportValidation(check, intent.reviewed.choice), ...(checkDigest(check) ? { digest: checkDigest(check)! } : {}) }
  const carries = delivery.state === 'saved' || delivery.state === 'download-requested' || delivery.state === 'unacknowledged' || delivery.state === 'unverified' || delivery.state === 'uncertain'
  return {
    id: `${intent.reviewed.modelId}:${intent.attemptId}`, name: intent.name, destination: intent.destination, time: intent.time, revision: written,
    byteLength: delivery.byteLength, delivered: delivery.delivered, state: delivery.state, validation,
    ...(delivery.sha256 ? { sha256: delivery.sha256 } : {}),
    ...(delivery.readBack ? { readBack: delivery.readBack } : {}),
    ...(stamped && intent.stamp ? { headerStamp: { ...intent.stamp, authors: [...intent.stamp.authors] } } : {}),
    ...(delivery.reason || note || stamped && !carries ? { reason: `${delivery.reason ?? ''}${stamped && !carries ? STAMP_STAYS : ''}${note}`.trim() } : {}),
  }
}

/**
 * One export (I1–I4). Every step takes its inputs from the frozen intent or
 * from the step before it, never from a store:
 * - I1: bytes are written only through `beginSave(expectedRevision: W)`, with
 *   W = R, or W = Rs once the re-check at Rs has the reviewed digest.
 * - I2: the only history change is the stamp, pinned to R on the intent's
 *   model, after confirm, with the sink ready and no cancel seen.
 * - I3: the receipt comes only from the intent, the delivery and the check
 *   bound to W, and exists only once `beginSave` succeeded.
 * - I4: the core acknowledges only after `close()` and a matching read-back,
 *   with no cancel; the viewer's saved point moves right after it.
 * It never throws: any failure aborts the sink and returns to review.
 */
export async function runExport(ports: ExportPorts, intent: Intent): Promise<ExportOutcome> {
  const { reviewed } = intent, reviewedRevision = reviewed.revision
  let sink: ExportSink | undefined, stamped: number | undefined, closed = false
  const stays = () => stamped === undefined ? '' : STAMP_STAYS
  // Steps after close mean a file may exist: the catch-all must say so (N3).
  const step = (value: ExportStep) => { if (value === 'verifying' || value === 'acknowledging') closed = true; ports.step?.(value) }
  const stop = async (text: string, extra: { check?: ExportCheck } = {}): Promise<ExportOutcome> => {
    await sink?.abort('stopped').catch(() => {})
    return { kind: 'review', message: `${text}${stays()}`, ...(stamped === undefined ? {} : { stampedRevision: stamped }), ...extra }
  }
  try {
    // Equality with the reviewed check cannot be proven over truncated lists.
    if (intent.stamp && reviewed.check.state !== 'skipped' && truncated(reviewed.check)) return await stop(TRUNCATED_STAMP)
    step('destination')
    sink = await ports.openSink(intent.destination, intent.name)
    if (!sink) return { kind: 'review', message: '' } // Dismissed: nothing changed.
    if (ports.signal.aborted) return await stop(EXPORT_CANCELLED)
    const now = ports.revision()
    if (now === undefined) return await stop('The model was closed. Nothing was written.')
    if (now !== reviewedRevision) return await stop('The model changed after you reviewed it. Nothing was written; check again.')
    let written = reviewedRevision, check: ExportCheck = reviewed.check
    if (intent.stamp) {
      step('stamping')
      stamped = await ports.stamp(intent.stamp, reviewedRevision)
      written = stamped
      if (ports.signal.aborted) return await stop(EXPORT_CANCELLED)
      if (reviewed.check.state === 'skipped') check = { state: 'skipped', revision: written }
      else {
        step('checking')
        const recheck = await ports.check(written)
        // A cancel discards the aborted check: it is never shown as a result.
        if (ports.signal.aborted) return await stop(EXPORT_CANCELLED)
        const same = recheck.revision === written && ports.revision() === written && !truncated(recheck) && checkDigest(recheck) === reviewed.digest
        if (!same) return await stop(truncated(recheck) ? TRUNCATED_STAMP : RECHECK_DIFFERS, { check: recheck })
        check = recheck
      }
    }
    step('writing')
    const delivery = await deliver(ports.session, sink, { revision: written, signal: ports.signal, onStep: step, ...(ports.progress ? { onProgress: ports.progress } : {}) })
    if (!delivery.begun) {
      sink = undefined // deliver() already discarded it.
      return await stop(delivery.state === 'cancelled' ? EXPORT_CANCELLED : `Nothing was written: ${delivery.reason ?? 'the export did not begin.'}`)
    }
    // The core acknowledged: move the viewer's saved point. If that fails the
    // two disagree, so say so instead of swallowing it (N4).
    let note = ''
    if (delivery.state === 'saved') await ports.saved(written).catch(error => {
      console.warn('Export saved, but the viewer could not update its saved state', error)
      note = ` Saved, but the viewer could not update its change list (${message(error)}). Refresh changes.`
    })
    return { kind: 'receipt', receipt: receiptFor(intent, delivery, check, written, stamped !== undefined, note), delivery, check, ...(stamped === undefined ? {} : { stampedRevision: stamped }) }
  } catch (error) {
    if (error instanceof ExportCancelled) return await stop(EXPORT_CANCELLED)
    return await stop(`Export stopped: ${message(error).replace(/\.$/, '')}. ${closed ? 'The file may exist at the destination, but this revision was not marked as saved.' : 'Nothing was written.'}`)
  }
}
