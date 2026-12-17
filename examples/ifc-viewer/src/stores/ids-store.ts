import { create } from 'zustand'
import type { IdsReportV1 } from '@aectooling/slopifc-wasm/ids'
import type { LoadedIfc } from '../types'
import { downloadBlob } from '../lib/geometry-export'
import { idsToBcf } from '../lib/ids-to-bcf'
import { editStore } from './edit-store'
import { uiStore } from './ui-store'
import { viewerStore } from './viewer-store'

type Result = {
  report: IdsReportV1
  failing: ReadonlySet<number>
  /** Undefined when the evaluator could not establish complete element membership. */
  applicable?: ReadonlySet<number>
  /** The same, per specification: what a pass can be verified against. */
  applicableBySpec?: readonly ReadonlySet<number>[]
}

type IdsState = {
  modelId: string | null
  source?: { name: string; xml: string }
  result?: Result
  stale: boolean
  busy: string
  error: string
  open: (id: string) => void
  close: () => void
  run: (file?: File) => Promise<void>
  cancel: () => void
  exportFailures: () => Promise<void>
}

function waitForEditReady(signal: AbortSignal) {
  if (!editStore.getState().busy) return Promise.resolve()
  return new Promise<void>((resolve, reject) => {
    const finish = (err?: unknown) => {
      unsub()
      signal.removeEventListener('abort', onAbort)
      if (err !== undefined) reject(err)
      else resolve()
    }
    const onAbort = () => finish(signal.reason ?? new DOMException('Aborted', 'AbortError'))
    const unsub = editStore.subscribe(state => { if (!state.busy) finish() })
    signal.addEventListener('abort', onAbort, { once: true })
    if (signal.aborted) onAbort()
    else if (!editStore.getState().busy) finish()
  })
}

// Report v1 identifies only failures. Prohibiting the same applicability with
// no requirements enumerates matches using the evaluator's actual facet semantics.
async function applicableIds(model: LoadedIfc, xml: string, report: IdsReportV1, signal: AbortSignal) {
  if (report.stop || report.truncated || report.specifications.some(s =>
    s.status === 'unsupported_pattern' || s.status === 'indeterminate' ||
    (s.status === 'fail' && s.applicableCount > 0 && s.maxOccurs !== 0 &&
      (s.applicableCount < s.minOccurs || (s.maxOccurs != null && s.applicableCount > s.maxOccurs))))) return
  const bySpec = (failures: IdsReportV1['failures']) => report.specifications.map((_, i) => new Set(failures.flatMap(f => f.specIndex === i ? [Number(f.expressId)] : [])))
  if (report.specifications.every(s => !s.passedCount)) return bySpec(report.failures)
  const doc = new DOMParser().parseFromString(xml, 'application/xml')
  const specs = Array.from(doc.documentElement.children).find(e => e.localName === 'specifications')!
  for (const s of Array.from(specs.children).filter(e => e.localName === 'specification')) {
    const app = Array.from(s.children).find(e => e.localName === 'applicability')!
    app.setAttribute('minOccurs', '0')
    app.setAttribute('maxOccurs', '0')
    Array.from(s.children).find(e => e.localName === 'requirements')?.remove()
  }
  const members = await model.session.runIds(new XMLSerializer().serializeToString(doc), { signal })
  if (members.stop || members.truncated || members.stamp.revision !== report.stamp.revision ||
      members.specifications.some((s, i) => s.applicableCount !== report.specifications[i].applicableCount)) return
  return bySpec(members.failures)
}

const empty = { source: undefined, result: undefined, stale: false, busy: '', error: '' }

/** The report the IDS lens may paint, in 3D and in the tree: never a stale one. */
export const lensResult = (state: Pick<IdsState, 'result' | 'stale'>) => state.stale ? undefined : state.result
let operation: AbortController | undefined
/** A run finished out of sight: the next entry to the drill-in shows its lens, once. */
let reveal = false
/** Counts the user's view changes (a lens chosen, Reset view): a run's lens waits on none since it began. */
let viewChanges = 0
const inDrill = (ui: { navTab: unknown; checkRoute: unknown }) => ui.navTab === 'check' && ui.checkRoute === 'ids'

export const useIdsStore = create<IdsState>((set, get) => ({
  ...empty, modelId: null,
  open(modelId) { operation?.abort(); set({ ...empty, modelId }) },
  close() {
    operation?.abort()
    set({ ...empty, modelId: null })
    if (viewerStore.getState().lens === 'ids') viewerStore.getState().setLens('authored')
  },
  cancel() { operation?.abort(); set({ busy: '' }) },
  async run(file) {
    const { modelId } = get()
    const model = viewerStore.getState().models.find(e => e.id === modelId)?.model
    if (!model || !modelId) return
    operation?.abort()
    const { signal } = operation = new AbortController()
    // Every run starts from nothing: the old report and the IDS lens go together, whichever way the
    // run began (Add, the drill-in's file input, Re-run, Run all). Completion brings the lens back.
    set({ result: undefined, stale: false, busy: 'Preparing IDS…', error: '', ...(file ? { source: undefined } : {}) })
    if (viewerStore.getState().lens === 'ids') viewerStore.getState().setLens('authored')
    const view = viewChanges
    try {
      if (file && file.size > 8 * 1024 * 1024) throw new Error('IDS file exceeds the 8 MiB limit.')
      const source = file ? { name: file.name, xml: await file.text() } : get().source
      signal.throwIfAborted()
      if (!source) return
      set({ source })
      await editStore.getState().waitForIdle()
      await waitForEditReady(signal)
      signal.throwIfAborted()
      if (editStore.getState().documents[modelId]?.model !== model) await editStore.getState().enter(modelId, false)
      signal.throwIfAborted()
      if (editStore.getState().documents[modelId]?.model !== model) throw new Error(editStore.getState().error || 'Could not prepare this model.')
      set({ busy: 'Evaluating specifications…' })
      const report = await model.session.runIds(source.xml, { signal })
      signal.throwIfAborted()
      const failing = new Set(report.failures.map(f => Number(f.expressId)))
      set({ busy: 'Mapping applicable elements…' })
      // An optional coverage query can hit a compiler or memory limit even
      // after the primary evaluation succeeds. Keep its authoritative report.
      const applicableBySpec = await applicableIds(model, source.xml, report, signal).catch(() => undefined)
      const applicable = applicableBySpec && new Set(applicableBySpec.flatMap(ids => [...ids]))
      signal.throwIfAborted()
      const currentRev = editStore.getState().documents[modelId]?.revision ?? model.revision
      const stale = String(currentRev) !== report.stamp.revision
      set({ result: { report, failing, applicable, applicableBySpec }, stale })
      // Current results turn on the IDS lens only in its drill-in, in view (spec 3.4). Out of sight they
      // wait for the next entry to the drill-in. Stale, or after a lens chosen or Reset view during the
      // run, they leave the scene as it is: the user's view wins.
      if (!stale && viewChanges === view) {
        if (inDrill(uiStore.getState())) viewerStore.getState().setLens('ids')
        else reveal = true
      }
    } catch (error) {
      if (!signal.aborted) set({ error: error instanceof Error ? error.message : String(error) })
    } finally {
      if (!signal.aborted) set({ busy: '' })
    }
  },
  async exportFailures() {
    const { modelId, result, stale, busy } = get()
    const model = viewerStore.getState().models.find(e => e.id === modelId)?.model
    if (!model || !result || stale || busy) return
    const { signal } = operation = new AbortController()
    set({ busy: 'Exporting BCF…', error: '' })
    try {
      const { bytes } = await idsToBcf(result.report, model, signal)
      if (!signal.aborted && !get().stale) downloadBlob(model.name.replace(/\.ifc$/i, '') + '-ids.bcfzip', new Blob([bytes], { type: 'application/zip' }))
    } catch (error) {
      if (!signal.aborted) set({ error: error instanceof Error ? error.message : String(error) })
    } finally {
      if (!signal.aborted) set({ busy: '' })
    }
  },
}))

viewerStore.subscribe((v, prev) => {
  const s = useIdsStore.getState()
  if (!s.modelId) return
  if (v.activeModelId !== s.modelId || v.model !== prev.model) s.close()
})

// The IDS lens follows the drill-in only on the way in (spec 3.4): from the list, or once after a run
// that finished out of sight. Showing the sheet again (a tab, C, the inspector) keeps the user's lens.
uiStore.subscribe((ui, previous) => {
  if (!inDrill(ui) || inDrill(previous)) return
  const fromList = previous.checkRoute !== 'ids'
  if (!fromList && !reveal) return
  // Spent on entry, whatever the results: a stale report at entry does not come back after an undo.
  reveal = false
  if (lensResult(useIdsStore.getState())) viewerStore.getState().setLens('ids')
})
// A lens chosen, or Reset view, during a run or while a reveal waits: the user's view wins.
viewerStore.subscribe((view, previous) => {
  if (view.lens === previous.lens && view.viewEpoch === previous.viewEpoch) return
  viewChanges++
  reveal = false
})

editStore.subscribe(edits => {
  const { modelId, result, stale } = useIdsStore.getState()
  if (!modelId || !result) return
  const next = String(edits.documents[modelId]?.revision) !== result.report.stamp.revision
  if (next !== stale) useIdsStore.setState({ stale: next })
})
