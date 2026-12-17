/**
 * M7 C2 Export IFC state: one dialog at a time, the preflight bound to the
 * revision it checked, the last receipt per model, and a download's held
 * acknowledgement until the user marks it saved.
 *
 * The export itself is `runExport` (lib/export-flow): a pure function over a
 * frozen intent. This store only freezes that intent at confirm, wires the
 * ports, and records the outcome. Results are applied by attempt and dialog
 * epoch, never by "whatever model is open now".
 */
import { useStore } from 'zustand'
import { createStore } from 'zustand/vanilla'
import { acknowledgeDelivery, checkDigest, downloadSink, EXPORT_CANCELLED, ExportCancelled, exportChoice, exportGate, fileSink, releaseDelivery, runExport, runExportCheck, savePicker, stampProblem, type Delivery, type ExportCheck, type ExportChoice, type ExportOutcome, type ExportReceipt, type ExportSink, type ExportStep, type Intent, type SavedPointHook } from '../lib/export-flow'
import { editStore } from './edit-store'
import { editorQueue } from '../lib/edit-queue'
import type { IfcHeaderStamp } from '@aectooling/slopifc-wasm'

export type ExportPhase = 'review' | 'saving' | 'receipt'
export type ExportDestination = 'file' | 'download'
export type ExportRequest = { name: string; destination: ExportDestination; choice: ExportChoice; headerStamp?: IfcHeaderStamp }

type ExportState = {
  /** The model the open dialog exports. */
  modelId: string | null
  phase: ExportPhase
  check?: ExportCheck
  progress?: { delivered: number; total: number }
  /** Where a running export is. */
  step?: ExportStep
  /** This dialog already applied its FILE_NAME stamp (an export stopped after it): never stamp twice. */
  stampApplied: boolean
  error: string
  receipts: Record<string, ExportReceipt>
  /** Download deliveries whose final acknowledgement is held, each with its receipt id. */
  held: Record<string, Delivery>
  /** Named saved points (C3) subscribe here; called once per saved receipt. */
  savedPointHook?: SavedPointHook
  openFor: (modelId: string) => void
  close: () => void
  runCheck: () => Promise<void>
  skipCheck: () => void
  /** Confirm: freeze the reviewed check and the request, then run one export. */
  start: (request: ExportRequest) => Promise<void>
  cancel: () => void
  /** Mark as saved / Retry; `checkOnly` (Check again) only asks about the earlier acceptance. */
  markSaved: (modelId: string, options?: { checkOnly?: boolean }) => Promise<void>
  releaseHeld: (modelId: string) => Promise<void>
  supersedeHeld: (state: ReturnType<typeof editStore.getState>) => void
  /** Why a new export must wait for the last one, if it is still held. */
  pendingExport: (modelId: string) => string | undefined
}

async function defaultSink(destination: ExportDestination, name: string): Promise<ExportSink | undefined> {
  if (destination === 'download') return downloadSink(name)
  const picker = savePicker()
  if (!picker) throw new Error('This browser cannot save to a chosen file. Use Browser download instead.')
  try { return await fileSink(await picker({ suggestedName: name, types: [{ description: 'IFC file', accept: { 'application/x-step': ['.ifc'] } }] })) }
  catch (error) { if (error instanceof DOMException && error.name === 'AbortError') return undefined; throw error }
}

export const exportStore = createStore<ExportState>()((set, get) => {
  let checkAbort: AbortController | undefined
  // The running export. A cancelled one may still be settling (a native
  // picker cannot be withdrawn); a new confirm does not wait for it.
  let attempt: { epoch: number; modelId: string; abort: AbortController } | undefined
  let attempts = 0
  // The newest attempt per model: only it may write that model's receipt or
  // held delivery. A late result from an older one never does.
  const latest: Record<string, number> = {}
  // Bumped whenever a dialog opens or closes: late results from an earlier
  // dialog never reach the one open now.
  let epoch = 0
  // One acknowledgement or release per held delivery at a time.
  const acknowledging = new Set<string>()
  /** Patch a receipt only if it is still the one `id` names. */
  const patch = (modelId: string, id: string | undefined, update: Partial<ExportReceipt>) => set(state => id && state.receipts[modelId]?.id === id ? { receipts: { ...state.receipts, [modelId]: { ...state.receipts[modelId], ...update } } } : {})
  const unhold = (modelId: string) => set(state => { const held = { ...state.held }; delete held[modelId]; return { held } })
  const fresh = { phase: 'review' as const, check: undefined, progress: undefined, step: undefined, error: '', stampApplied: false }
  return {
    modelId: null,
    phase: 'review',
    error: '',
    stampApplied: false,
    receipts: {},
    held: {},
    openFor(modelId) {
      checkAbort?.abort()
      epoch++
      set({ modelId, ...fresh })
      // An acknowledgement nobody answered yet: ask again on reopen. It stays
      // held and blocking until the core answers (Sol, round 8).
      if (get().held[modelId]?.state === 'uncertain') void get().markSaved(modelId, { checkOnly: true })
    },
    // A staged FILE_NAME stamp is applied only once an export is confirmed,
    // so closing the dialog never changes the model or its undo/redo history.
    close() {
      checkAbort?.abort(); attempt?.abort.abort()
      epoch++
      set({ modelId: null, ...fresh })
    },
    async runCheck() {
      const modelId = get().modelId
      const doc = modelId ? editStore.getState().documents[modelId] : undefined
      if (!modelId || !doc) return
      const revision = doc.revision
      checkAbort?.abort()
      const abort = checkAbort = new AbortController()
      set({ check: { state: 'checking', revision }, error: '' })
      const check = await runExportCheck(doc.model.session, revision, { signal: abort.signal })
      if (abort.signal.aborted || get().modelId !== modelId) return
      set({ check })
    },
    skipCheck() {
      const modelId = get().modelId
      const doc = modelId ? editStore.getState().documents[modelId] : undefined
      if (!doc) return
      checkAbort?.abort()
      set({ check: { state: 'skipped', revision: doc.revision } })
    },
    pendingExport(modelId) {
      // Owner decision: resolve a held export (Mark as saved, or leave it
      // unsaved) before a new export can begin.
      const held = get().held[modelId]
      if (held?.state === 'uncertain') return 'It is not yet known whether the last export was marked as saved: check again before exporting.'
      if (held?.state === 'unverified') return 'The last export was written but not verified: mark it as saved or leave it unsaved before exporting again.'
      if (held) return 'The last export is waiting for you: mark it as saved or leave it unsaved before exporting again.'
      return undefined
    },
    async start(request) {
      const modelId = get().modelId
      if (!modelId || attempt && !attempt.abort.signal.aborted || acknowledging.has(modelId)) return
      const doc = editStore.getState().documents[modelId]
      if (!doc) return
      // Never while an edit is in progress (Opus nit).
      if (editStore.getState().busy) { set({ error: 'Wait for the current edit to finish, then export.' }); return }
      const pending = get().pendingExport(modelId)
      if (pending) { set({ error: pending }); return }
      // REVIEW → confirm: the check must be for the revision on screen.
      const check = get().check, revision = doc.revision
      if (!check || check.revision !== revision || exportChoice(exportGate(check, revision)) !== request.choice) { set({ error: 'The check no longer matches this revision. Check again before exporting.' }); return }
      const stamp = request.headerStamp && !get().stampApplied ? request.headerStamp : undefined
      const problem = stamp && stampProblem(stamp)
      if (problem) { set({ error: problem }); return }
      const intent: Intent = { attemptId: ++attempts, name: request.name, destination: request.destination, time: new Date().toISOString(), ...(stamp ? { stamp } : {}), reviewed: { modelId, revision, choice: request.choice, check, digest: checkDigest(check) } }
      latest[modelId] = intent.attemptId
      const current = attempt = { epoch, modelId, abort: new AbortController() }
      const mine = () => current.epoch === epoch && get().modelId === modelId
      const { model } = doc, signal = current.abort.signal
      checkAbort?.abort()
      set({ phase: 'saving', step: 'destination', progress: undefined, error: '' })
      let outcome: ExportOutcome
      try {
        outcome = await runExport({
          session: model.session,
          signal,
          revision: () => { const now = editStore.getState().documents[modelId]; return now?.model === model ? now.revision : undefined },
          openSink: defaultSink,
          // Queued with edits; a cancel seen when the job starts applies nothing.
          stamp: (value, expected) => editorQueue.enqueue(async () => { if (signal.aborted) throw new ExportCancelled(); return editStore.getState().stampHeader(modelId, value, expected) }),
          check: written => runExportCheck(model.session, written, { signal }),
          saved: written => editStore.getState().markExportSaved(model, written),
          step: step => { if (mine()) set({ step }) },
          progress: (delivered, total) => { if (mine()) set({ progress: { delivered, total } }) },
        }, intent)
      } finally { if (attempt === current) attempt = undefined }
      // A begun export is recorded whichever dialog is open now, but only if it
      // is still the newest attempt and its model is still open (Sol S).
      const live = latest[modelId] === intent.attemptId && editStore.getState().documents[modelId]?.model === model
      if (outcome.kind === 'receipt' && !live) {
        if (outcome.delivery.token !== undefined && editStore.getState().documents[modelId]?.model === model) releaseDelivery(model.session, outcome.delivery)
        return
      }
      if (outcome.kind === 'receipt') {
        const { receipt, delivery } = outcome
        set(state => {
          const held = { ...state.held }
          if (delivery.token !== undefined) held[modelId] = { ...delivery, receiptId: receipt.id }
          else delete held[modelId]
          return { receipts: { ...state.receipts, [modelId]: receipt }, held }
        })
        if (receipt.state === 'saved') get().savedPointHook?.(receipt)
      }
      if (!mine()) return
      const stamped = outcome.stampedRevision !== undefined ? { stampApplied: true } : {}
      // Keep the check bound to the written revision: Export JSON carries it.
      if (outcome.kind === 'receipt') set({ phase: 'receipt', step: undefined, progress: undefined, check: outcome.check, ...stamped })
      else set({ phase: 'review', step: undefined, progress: undefined, error: outcome.message, ...(outcome.check ? { check: outcome.check } : {}), ...stamped })
    },
    cancel() {
      const running = attempt
      if (!running) return
      running.abort.abort()
      // A pending picker or createWritable() cannot be withdrawn: return to
      // review now; that attempt discards its destination when it resolves.
      if (get().step === 'destination' && running.epoch === epoch) { epoch++; set({ phase: 'review', step: undefined, progress: undefined, error: EXPORT_CANCELLED }) }
    },
    // Both run on the edit queue, so no edit, undo or stamp can interleave
    // with an acknowledgement or release.
    markSaved(modelId, options = {}) {
      return editorQueue.enqueue(async () => {
        const delivery = get().held[modelId], doc = editStore.getState().documents[modelId]
        if (!delivery || !doc || acknowledging.has(modelId) || attempt) return
        acknowledging.add(modelId)
        try {
          // A user's Mark as saved stays on the delivery across retries, so a
          // file that was never read back is never reported as verified.
          const next = await acknowledgeDelivery(doc.model.session, delivery, { confirmedByUser: delivery.state === 'download-requested' || delivery.state === 'unverified', ...(options.checkOnly ? { checkOnly: true } : {}) })
          patch(modelId, delivery.receiptId, { state: next.state, reason: next.reason, ...(next.state === 'saved' && next.confirmedByUser ? { confirmedByUser: true } : {}) })
          if (next.token !== undefined) set(state => ({ held: { ...state.held, [modelId]: next } }))
          else unhold(modelId)
          // The session refuses a token whose revision changed; the viewer
          // moves its saved point only for that same revision.
          if (next.state === 'saved') {
            await editStore.getState().markExportSaved(doc.model, next.revision)
            const saved = get().receipts[modelId]
            if (saved?.id === delivery.receiptId) get().savedPointHook?.(saved)
          }
        } finally { acknowledging.delete(modelId) }
      })
    },
    releaseHeld(modelId) {
      return editorQueue.enqueue(async () => {
        const delivery = get().held[modelId], doc = editStore.getState().documents[modelId]
        // Never final while the outcome of an acknowledgement is unknown: it
        // may already be saved. Check again first (Sol, round 8).
        if (!delivery || delivery.state === 'uncertain' || acknowledging.has(modelId)) return
        acknowledging.add(modelId)
        try {
          // Publish Left unsaved first; the release is fire-and-forget (rounds 10 and 11).
          unhold(modelId)
          patch(modelId, delivery.receiptId, { state: 'left-unsaved', reason: undefined })
          if (doc) releaseDelivery(doc.model.session, delivery)
        } finally { acknowledging.delete(modelId) }
      })
    },
    supersedeHeld(state) {
      // A newer revision makes a requested download unacknowledgeable: release
      // its pull now. An uncertain acknowledgement stays, since its retry
      // first checks whether it landed.
      for (const [id, delivery] of Object.entries(get().held)) {
        const doc = state.documents[id]
        // A user-decided hold ("Download requested", "Written, not verified")
        // is superseded by a newer revision; an uncertain acknowledgement is not.
        if (!doc || delivery.state !== 'download-requested' && delivery.state !== 'unverified' || doc.revision === delivery.revision || acknowledging.has(id)) continue
        // Unheld before the release starts, so the next pass skips it; nothing
        // waits for the release (round 11).
        unhold(id)
        patch(id, delivery.receiptId, { state: 'superseded', reason: 'The model changed after this export. Newer edits stay unsaved.' })
        releaseDelivery(doc.model.session, delivery)
      }
      // A removed model stops its export (S5).
      if (attempt && !state.documents[attempt.modelId]) attempt.abort.abort()
    },
  }
})

// A closed model releases its receipts and held deliveries; a newer revision
// supersedes a requested download.
editStore.subscribe(state => {
  exportStore.getState().supersedeHeld(state)
  const current = exportStore.getState()
  const gone = [...new Set([...Object.keys(current.receipts), ...Object.keys(current.held)])].filter(id => !state.documents[id])
  if (!gone.length) return
  const receipts = { ...current.receipts }, held = { ...current.held }
  for (const id of gone) { delete receipts[id]; delete held[id] }
  exportStore.setState({ receipts, held, ...(current.modelId && gone.includes(current.modelId) ? { modelId: null } : {}) })
})

export const useExportStore = <T,>(selector: (state: ExportState) => T) => useStore(exportStore, selector)
