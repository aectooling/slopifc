/**
 * M7 C4a Compare state: one comparison at a time, its first pages, the
 * expanded row's detail and the live-scene highlight.
 *
 * The report lives outside the reactive state. Every page request goes
 * through one queue because a report serves one page request at a time.
 * `epoch` discards results of a comparison that was replaced, cancelled or
 * left. Leaving Compare restores the workspace selection it found.
 */
import { useStore } from 'zustand'
import { createStore } from 'zustand/vanilla'
import { IfcCompareError, type IfcCompareMode, type IfcCompareProductStatus, type IfcCompareReport, type IfcCompareSection } from '@aectooling/slopifc-wasm'
import { exportLines, outlineBudget, ownerOf, parseSummary, runComparison, sceneTarget, sidesProblem, type CompareEntryRow, type CompareProductRow, type CompareSide, type CompareSummary, type SceneTarget } from '../lib/compare-run'
import type { Box3 } from 'three'
import { selectGhosts, type GhostSelection } from '../lib/compare-ghost'
import { viewerRuntime } from '../lib/load-ifc'
import { editStore } from './edit-store'
import { viewEpoch, viewerStore } from './viewer-store'
import type { ElementRef } from '../types'

export const COMPARE_PAGE_ROWS = 50
/** Products the scene highlight reads, 500 per page. */
export const HIGHLIGHT_ROW_CAP = 20_000

/** `total` is null on a head page (PR B), whose totals are not final. */
type List<T> = { rows: T[]; next: string | null; total: number | null; loading: boolean }
const emptyList = <T>(): List<T> => ({ rows: [], next: null, total: 0, loading: false })

export type ComparePhase = 'idle' | 'running' | 'ready' | 'failed' | 'cancelled'

/** What one run compares; a run captures its own copy. */
export type CompareRequest = { from?: CompareSide; to?: CompareSide; mode: IfcCompareMode; provenance: boolean }

export type CompareState = {
  /** The Changes tab shows this comparison instead of the change ledger while true. */
  active: boolean
  /** The chosen Before and After, and the options of the shown run. The tab, scene and export bind only to these. */
  from?: CompareSide
  to?: CompareSide
  mode: IfcCompareMode
  provenance: boolean
  phase: ComparePhase
  error: string
  summary?: CompareSummary
  /** Why the shown result no longer matches its endpoints, or ''. */
  stale: string
  /** `performance.now()` when the run started; the list stamps first visible rows against it. */
  startedAt: number
  view: 'products' | 'entries'
  status?: IfcCompareProductStatus
  section: IfcCompareSection
  products: List<CompareProductRow>
  entries: List<CompareEntryRow>
  /** Expanded product key (products view) or entry index (entries view). */
  expanded?: number
  detail?: List<CompareEntryRow> & { key: number }
  /** Per workspace model, the status of each compared product with a mesh in the scene. */
  highlight: ReadonlyMap<string, ReadonlyMap<number, IfcCompareProductStatus>>
  /** Per workspace model, the products drawn with an outline (one global budget). */
  outlined: ReadonlyMap<string, ReadonlySet<number>>
  /** Compared products found as meshes in the scene. */
  highlighted: number
  showRemovedGhost: boolean
  showModifiedBeforeGhost: boolean
  ghostSelection?: GhostSelection
  ghostBounds: ReadonlyMap<number, Box3>
  ghostCapped: boolean
  ghostError: string
  focusedGhost?: number
  setGhostVisibility: (removed: boolean, modified: boolean) => void
  highlightCapped: boolean
  exporting: boolean
  /**
   * The Before / After pickers: a complete pair that can run, runs; a pair
   * missing an end, or one that cannot run, is held and shows why.
   */
  choose: (pair: { from?: CompareSide; to?: CompareSide }) => void
  /** Run `request` over the shown run's endpoints and options (Refresh passes none). */
  run: (request?: Partial<CompareRequest>) => Promise<void>
  cancel: () => void
  leave: () => void
  setView: (view: 'products' | 'entries') => void
  setStatus: (status: IfcCompareProductStatus | undefined) => void
  setSection: (section: IfcCompareSection) => void
  loadMore: () => Promise<void>
  loadMoreDetail: () => Promise<void>
  expand: (key: number) => Promise<void>
  /** Select a product in the live scene; `focus` also frames it. */
  targetOf: (row: Pick<CompareProductRow, 'status' | 'from' | 'to'>) => SceneTarget | undefined
  productOf: (key: number) => CompareProductRow | undefined
  exportJson: () => Promise<void>
}

let report: IfcCompareReport | undefined
let controller: AbortController | undefined
let epoch = 0
/** The view epoch the running comparison started in: its result turns on Changes only if the view was not reset since. */
let lensEpoch = 0
let queue: Promise<unknown> = Promise.resolve()
let savedSelection: { targets: ElementRef[]; primary: ElementRef | null } | undefined
/** When each compared model was last saved as its run started (a `saved` endpoint goes stale when it moves). */
let savedAtStart: Record<string, string | undefined> = {}
/** Product rows the highlight has read, by report key (entries name products by key). */
function sameGhostSelection(a?: GhostSelection, b?: GhostSelection): boolean {
  if (!a || !b || a.capped !== b.capped || a.ids.size !== b.ids.size) return false
  for (const [id, kind] of a.ids) if (b.ids.get(id) !== kind) return false
  return true
}

// Removed products have no other scene representation, so their dashed outline is on by default.
const emptyGhosts = {
  showRemovedGhost: true, showModifiedBeforeGhost: false, ghostSelection: undefined,
  ghostBounds: new Map<number, Box3>(), ghostCapped: false, ghostError: '', focusedGhost: undefined,
}
const productsByKey = new Map<number, CompareProductRow>()

function serial<T>(task: () => Promise<T>): Promise<T> {
  const result = queue.then(task, task)
  queue = result.catch(() => undefined)
  return result
}

function release() {
  const old = report
  report = undefined
  productsByKey.clear()
  if (old) void serial(() => old.release()).catch(() => {})
}

function describe(error: unknown): string {
  if (error instanceof IfcCompareError) {
    if (error.reason === 'capacity_exceeded') return `Not enough memory in this tab to compare these files${error.phase ? ` (${error.phase.replace('_', ' ')})` : ''}. Your workspace is unchanged.`
    if (error.reason === 'parse') return `One of the files could not be read as IFC: ${error.message}`
    if (error.reason === 'endpoint_expired' || error.reason === 'closed_model') return 'A compared model or revision is no longer available. Run the comparison again.'
    return error.message
  }
  return error instanceof Error ? error.message : String(error)
}

/** Unseal the owner model, unless the run is cancelled or left while it waits. */
async function unseal(modelId: string, my: number) {
  const edits = editStore.getState()
  const model = viewerStore.getState().models.find(entry => entry.id === modelId)?.model
  if (!model || edits.documents[modelId]?.model === model) return
  await edits.waitForIdle()
  if (my !== epoch) return
  await editStore.getState().enter(modelId, false)
  if (editStore.getState().documents[modelId]?.model !== model) throw new Error(editStore.getState().error || `${model.name} could not be prepared for Compare.`)
}

function isAbort(error: unknown) {
  return (error instanceof DOMException && error.name === 'AbortError') || (error instanceof IfcCompareError && error.reason === 'cancelled')
}

function selectionNow() {
  const viewer = viewerStore.getState()
  return { targets: viewer.models.flatMap(entry => [...entry.selected].map(expressID => ({ modelId: entry.id, expressID }))), primary: viewer.primarySelection }
}

/** Restore the selection Compare found, for models still open; the primary stays primary. */
function restoreSelection(saved: NonNullable<typeof savedSelection>) {
  const viewer = viewerStore.getState()
  const open = new Set(viewer.models.map(entry => entry.id))
  const same = (a: ElementRef, b: ElementRef | null) => !!b && a.modelId === b.modelId && a.expressID === b.expressID
  const targets = saved.targets.filter(target => open.has(target.modelId) && !same(target, saved.primary))
  if (saved.primary && open.has(saved.primary.modelId) && saved.targets.some(target => same(target, saved.primary))) targets.push(saved.primary)
  if (targets.length) viewer.selectMany(targets)
  else viewer.select(null)
}

export const compareStore = createStore<CompareState>()((set, get) => {
  const fetchList = async (reset: boolean) => {
    const current = report, my = epoch, state = get()
    if (!current) return
    const view = state.view
    const list = view === 'products' ? state.products : state.entries
    if (!reset && list.next === null) return
    const cursor = reset ? undefined : list.next ?? undefined
    set(view === 'products' ? { products: { ...(reset ? emptyList<CompareProductRow>() : state.products), loading: true } } : { entries: { ...(reset ? emptyList<CompareEntryRow>() : state.entries), loading: true } })
    try {
      const page = await serial(() => current.page(view, {
        filter: view === 'products' ? (state.status ? { status: state.status } : {}) : { section: state.section },
        rows: COMPARE_PAGE_ROWS,
        ...(cursor ? { cursor } : {}),
      }))
      if (my !== epoch || get().view !== view) return
      const next = get()
      const total = page.total as number | null
      if (view === 'products') set({ products: { rows: [...(reset ? [] : next.products.rows), ...page.rows as unknown as CompareProductRow[]], next: page.next, total, loading: false } })
      else set({ entries: { rows: [...(reset ? [] : next.entries.rows), ...page.rows as unknown as CompareEntryRow[]], next: page.next, total, loading: false } })
    } catch (error) {
      if (my !== epoch) return
      set({ ...(view === 'products' ? { products: { ...get().products, loading: false } } : { entries: { ...get().entries, loading: false } }), error: describe(error) })
    }
  }

  /** Read up to HIGHLIGHT_ROW_CAP product rows, then publish the scene map and outline budget once. */
  const highlightAll = async (my: number) => {
    const current = report, { from, to } = get()
    if (!current || !from || !to) return
    const highlight = new Map<string, Map<number, IfcCompareProductStatus>>()
    let cursor: string | undefined, read = 0, found = 0
    do {
      const page = await serial(() => current.page('products', { rows: 500, ...(cursor ? { cursor } : {}) }))
      if (my !== epoch) return
      const models = viewerStore.getState().models
      for (const raw of page.rows) {
        const row = raw as unknown as CompareProductRow
        productsByKey.set(row.key, row)
        const target = sceneTarget(row, from, to, models)
        if (!target?.inScene) continue
        let statuses = highlight.get(target.modelId)
        if (!statuses) highlight.set(target.modelId, statuses = new Map())
        if (!statuses.has(target.expressID)) found++
        statuses.set(target.expressID, row.status)
      }
      read += page.rows.length
      cursor = page.next ?? undefined
    } while (cursor && read < HIGHLIGHT_ROW_CAP)
    const { showRemovedGhost, showModifiedBeforeGhost } = get()
    const truncated = !!cursor
    const ghostSelection = selectGhosts(productsByKey.values(), showRemovedGhost, showModifiedBeforeGhost, undefined, truncated)
    set({ ghostSelection, ghostCapped: ghostSelection.capped, highlight, outlined: outlineBudget(highlight), highlighted: found, highlightCapped: truncated })
  }

  /** Compares each `current` endpoint with the revision the result itself was stamped with. */
  const markStale = () => {
    const state = get()
    if (!state.active || state.phase !== 'ready' || state.stale || !state.from || !state.to || !state.summary) return
    const models = viewerStore.getState().models
    for (const [which, side] of [['from', state.from], ['to', state.to]] as const) {
      if (side.kind !== 'model') continue
      if (!models.some(entry => entry.id === side.modelId)) return set({ stale: 'A compared workspace model was closed.' })
      const doc = editStore.getState().documents[side.modelId]
      if (side.at === 'current' && doc && String(doc.revision) !== state.summary.endpoints[which].revision) return set({ stale: 'Current edits changed since this comparison ran.' })
      // Last saved moves on every acknowledged download or export; points and revisions never move.
      if (side.at === 'saved' && doc?.savedAt?.time !== savedAtStart[side.modelId]) return set({ stale: 'Last saved moved since this comparison ran.' })
    }
  }

  /**
   * Show a report: its summary, the first page of the current view and the
   * scene highlight, keeping view and filters. PR B adopts a head report
   * first, then the complete one, through this same call.
   */
  const adopt = async (next: IfcCompareReport, my: number) => {
    if (my !== epoch) { void next.release().catch(() => {}); return }
    if (report !== next) release()
    report = next
    set({ summary: parseSummary(next), phase: 'ready' })
    markStale()
    await fetchList(true)
    if (my === epoch) void highlightAll(my).catch(error => { if (my === epoch) set({ error: describe(error) }) })
  }
  editStore.subscribe(markStale)
  viewerStore.subscribe((state, previous) => {
    if (state.models !== previous.models) markStale()
    // Another lens, the chip's × or Reset view ends a shown comparison (spec 3.7, A8).
    if (previous.lens === 'changes' && state.lens !== 'changes' && get().active && get().phase === 'ready') get().leave()
    if (get().focusedGhost !== undefined && state.selected !== previous.selected && state.selected !== null) {
      set({ focusedGhost: undefined })
    }
  })

  return {
    ...emptyGhosts,
    setGhostVisibility(removed, modified) {
      const state = get()
      const next = selectGhosts(productsByKey.values(), removed, modified, undefined, state.highlightCapped)
      if (sameGhostSelection(state.ghostSelection, next)) {
        set({ showRemovedGhost: removed, showModifiedBeforeGhost: modified })
        return
      }
      set({ ...emptyGhosts, showRemovedGhost: removed, showModifiedBeforeGhost: modified, ghostSelection: next, ghostCapped: next.capped })
    },
    active: false,
    mode: 'semantic',
    provenance: false,
    phase: 'idle',
    error: '',
    stale: '',
    startedAt: 0,
    view: 'products',
    section: 'entity',
    products: emptyList(),
    entries: emptyList(),
    highlight: new Map(),
    outlined: new Map(),
    highlighted: 0,
    highlightCapped: false,
    exporting: false,
    choose: ({ from, to }) => {
      const problem = from && to ? sidesProblem(from, to, viewerStore.getState().models) : undefined
      if (from && to && !problem) return void get().run({ from, to })
      epoch++
      controller?.abort()
      release()
      if (!get().active) savedSelection = selectionNow()
      set({ ...emptyGhosts, from, to, active: true, phase: 'idle', error: problem ?? '', stale: '', summary: undefined, products: emptyList(), entries: emptyList(), expanded: undefined, detail: undefined, highlight: new Map(), outlined: new Map(), highlighted: 0, highlightCapped: false })
    },
    run: async (request = {}) => {
      const state = get()
      const { from, to, mode, provenance } = { from: state.from, to: state.to, mode: state.mode, provenance: state.provenance, ...request }
      const models = viewerStore.getState().models
      const problem = sidesProblem(from, to, models)
      if (problem || !from || !to) {
        if (state.active) set({ ...emptyGhosts, phase: 'failed', error: problem ?? '', stale: '' })
        return
      }
      const my = ++epoch
      controller?.abort()
      release()
      controller = new AbortController()
      const signal = controller.signal
      if (!state.active) savedSelection = selectionNow()
      savedAtStart = Object.fromEntries([from, to].flatMap(side => side.kind === 'model' ? [[side.modelId, editStore.getState().documents[side.modelId]?.savedAt?.time]] : []))
      const startedAt = performance.now()
      lensEpoch = viewEpoch()
      set({ ...emptyGhosts, from, to, mode, provenance, active: true, phase: 'running', error: '', stale: '', summary: undefined, startedAt, products: emptyList(), entries: emptyList(), expanded: undefined, detail: undefined, highlight: new Map(), outlined: new Map(), highlighted: 0, highlightCapped: false })
      try {
        // A prepared viewer model is sealed, and Compare allocates in the owner
        // that runs it. Only that model is unsealed; a second model streams as a file.
        const owner = ownerOf(from, to)
        if (owner !== undefined) await unseal(owner, my)
        if (my !== epoch) return
        await adopt(await runComparison(from, to, models, viewerRuntime, { mode, provenance, signal }), my)
      } catch (error) {
        if (my !== epoch) return
        set(isAbort(error) || signal.aborted ? { phase: 'cancelled' } : { phase: 'failed', error: describe(error) })
      }
    },
    cancel: () => {
      if (get().phase !== 'running') return
      epoch++
      controller?.abort()
      set({ phase: 'cancelled' })
    },
    leave: () => {
      epoch++
      controller?.abort()
      release()
      set({ ...emptyGhosts, active: false, from: undefined, to: undefined, view: 'products', phase: 'idle', error: '', stale: '', summary: undefined, products: emptyList(), entries: emptyList(), expanded: undefined, detail: undefined, highlight: new Map(), outlined: new Map(), highlighted: 0, highlightCapped: false })
      const saved = savedSelection
      savedSelection = undefined
      if (saved) restoreSelection(saved)
    },
    setView: (view) => { if (get().view !== view) { set({ view, expanded: undefined, detail: undefined, focusedGhost: undefined }); void fetchList(true) } },
    setStatus: (status) => { set({ status, expanded: undefined, detail: undefined, focusedGhost: undefined }); void fetchList(true) },
    setSection: (section) => { set({ section, expanded: undefined, focusedGhost: undefined }); void fetchList(true) },
    loadMore: () => fetchList(false),
    expand: async (key) => {
      const state = get()
      if (state.expanded === key) return set({ expanded: undefined, detail: undefined, focusedGhost: undefined })
      set({ expanded: key, detail: undefined, focusedGhost: undefined })
      if (state.view !== 'products') return
      const current = report, my = epoch
      if (!current) return
      set({ detail: { ...emptyList<CompareEntryRow>(), key, loading: true } })
      try {
        const page = await serial(() => current.page('entries', { filter: { product: key }, rows: COMPARE_PAGE_ROWS }))
        if (my !== epoch || get().expanded !== key) return
        set({ detail: { key, rows: page.rows as unknown as CompareEntryRow[], next: page.next, total: page.total, loading: false } })
      } catch (error) {
        if (my === epoch) set({ detail: undefined, error: describe(error) })
      }
    },
    loadMoreDetail: async () => {
      const current = report, my = epoch, detail = get().detail
      if (!current || !detail?.next) return
      const cursor = detail.next
      set({ detail: { ...detail, loading: true } })
      try {
        const page = await serial(() => current.page('entries', { filter: { product: detail.key }, rows: COMPARE_PAGE_ROWS, cursor }))
        if (my !== epoch || get().detail?.key !== detail.key) return
        set({ detail: { key: detail.key, rows: [...detail.rows, ...page.rows as unknown as CompareEntryRow[]], next: page.next, total: page.total, loading: false } })
      } catch (error) {
        if (my === epoch) set({ detail: { ...detail, loading: false }, error: describe(error) })
      }
    },
    targetOf: (row) => {
      const { from, to } = get()
      return from && to ? sceneTarget(row, from, to, viewerStore.getState().models) : undefined
    },
    productOf: (key) => productsByKey.get(key),
    exportJson: async () => {
      const current = report, { from, to } = get()
      if (!current || !from || !to || get().exporting) return
      set({ exporting: true })
      try {
        const lines = await serial(() => exportLines(current))
        const url = URL.createObjectURL(new Blob([lines.join('\n') + '\n'], { type: 'application/x-ndjson' }))
        const link = document.createElement('a')
        const stem = (side: CompareSide) => (side.kind === 'file' ? side.file.name : viewerStore.getState().models.find(entry => entry.id === side.modelId)?.model.name ?? 'model').replace(/\.ifc$/i, '')
        link.href = url
        link.download = `compare-${stem(from)}-to-${stem(to)}.jsonl`
        link.click()
        setTimeout(() => URL.revokeObjectURL(url), 0)
      } catch (error) {
        set({ error: describe(error) })
      } finally {
        set({ exporting: false })
      }
    },
  }
})

// The Changes lens is on exactly while a comparison's result is ready: a rerun,
// a cancel, a failure or leaving returns the lens to As authored.
compareStore.subscribe((state, previous) => {
  const ready = state.active && state.phase === 'ready', was = previous.active && previous.phase === 'ready'
  const viewer = viewerStore.getState()
  if (ready && !was && viewEpoch() === lensEpoch) viewer.setLens('changes')
  else if (!ready && was && viewer.lens === 'changes') viewer.setLens('authored')
})

export function useCompareStore<T>(selector: (state: CompareState) => T): T {
  return useStore(compareStore, selector)
}
