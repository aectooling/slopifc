import { create } from 'zustand'
import type { IfcClashReportSummaryAndRows } from '@aectooling/slopifc-wasm'
import { clashArchive, clashFocus, clashOptions, clashParticipants, clashSides, compile, defaultClashTest, detectWorkspaceClashes, NO_STATUSES, QUICK_CHECK_LIMITS, quickCheckSets, reduceStatuses, type ClashEntry, type ClashStatuses, type ClashTest } from '../lib/clash-viewer'
import { runCurrent } from '../lib/check-health'
import { downloadBlob } from '../lib/geometry-export'
import { frameScope } from '../lib/scope-camera'
import type { ViewerModel } from '../types'
import { compareStore } from './compare-store'
import { editStore } from './edit-store'
import { viewerStore } from './viewer-store'

type Focus = ReturnType<typeof clashFocus>
type Report = IfcClashReportSummaryAndRows
/** A test's last complete run: current until an edit, a workspace change or a new definition outdates it. */
export interface ClashRun { report: Report; current: boolean; revisions: Readonly<Record<string, number>> }
interface ClashState {
  active: boolean
  /** Session-only: workspace model ids don't survive a reload. */
  tests: ClashTest[]
  testId: string
  statuses: Record<string, ClashStatuses>
  /** Each test's last run, so the checks list and a switch back show it as it was. */
  runs: Record<string, ClashRun>
  /** Each test's last run error, until it runs again or its definition changes: Run all reports every test's own. */
  errors: Record<string, string>
  phase: 'idle' | 'running' | 'ready' | 'cancelled' | 'failed'
  report?: IfcClashReportSummaryAndRows
  participants?: Map<string, Set<number>>
  stale: boolean
  focus?: Focus
  /** The focused clash crops the view to its section box; Ghost others is the viewer's (spec 3.7). */
  section: boolean
  message: string
  exporting: boolean
  /** Keys of the rows the list shows on its page; the 3D markers follow them. */
  shown: readonly string[]
  /** Keys of every row the list's filter keeps, in order: what N and Shift+N step through. */
  order: readonly string[]
  /** A quick check is pending or running: exports would carry pre-edit statuses. */
  checking: boolean
  /**
   * The open test's run is current at the documents' revisions, so its results
   * may mark the scene. While an edit's re-check is pending the focus and its
   * view hold, but the pair's outlines, the overlap fill and the markers wait.
   */
  live: boolean
  /** The status block's re-check message after a quick check; `key` is the first new row. The next edit dismisses it. */
  chip?: { kind: 'new' | 'resolved' | 'skipped'; count: number; key?: string }
  open(): void
  /** Opens the test from the re-check message: focuses its first new row, or re-runs a skipped check. */
  review(): void
  close(): void
  addTest(): void
  removeTest(id?: string): void
  chooseTest(id: string): void
  configure(patch: Partial<Omit<ClashTest, 'id'>>): void
  run(): Promise<void>
  /** Runs every runnable test in turn, then returns to the test that was open. */
  runAll(): Promise<void>
  cancel(): void
  /** Focuses a row of a live run (any path: a row, ↑ ↓, N, a marker, the chip); true once it is the focus. */
  select(entry: ClashEntry): boolean
  /** Focuses the next (1) or previous (-1) row of the list's order, wrapping; with no focus, the first or last. */
  step(delta: 1 | -1): void
  clearFocus(): void
  /** Exports the test's rows, or only `only`, as BCF 2.1. */
  exportBcf(only?: ClashEntry): Promise<void>
}

const clearedFocus = { focus: undefined, section: false }
const empty = { ...clearedFocus, phase: 'idle' as const, report: undefined, stale: false, message: '', exporting: false }
const describe = (error: unknown) => error instanceof Error ? error.message : String(error)
const without = (errors: Record<string, string>, id: string) =>
  id in errors ? Object.fromEntries(Object.entries(errors).filter(([key]) => key !== id)) : errors
const has = (models: ViewerModel[], id: string) => models.some(entry => entry.id === id)
/** Workspace ids never come back, so a test whose named model is gone is dropped. */
const kept = (models: ViewerModel[], test: ClashTest) => has(models, test.a.model) && (test.b.model === 'others' || has(models, test.b.model))
export const runnable = (models: ViewerModel[], test: ClashTest) => has(models, test.a.model)
  && (test.b.model === 'others' ? models.some(entry => entry.id !== test.a.model) : has(models, test.b.model))

export function activeTest(state: Pick<ClashState, 'tests' | 'testId'>) {
  return state.tests.find(test => test.id === state.testId) ?? state.tests[0]
}
export function testEntries(state: Pick<ClashState, 'statuses' | 'testId'>) {
  return [...(state.statuses[state.testId] ?? NO_STATUSES).entries.values()]
}

/** Undefined when every listed model's installed scene matches its revision; otherwise resolves once it does. */
function sceneCurrent(ids: readonly string[], signal: AbortSignal) {
  const settled = () => {
    const models = viewerStore.getState().models.filter(entry => ids.includes(entry.id)).map(entry => entry.model)
    if (models.some(model => model.sceneStatus?.kind === 'stale')) return new Error('The 3D scene could not refresh after an edit. Make another edit or reload the model, then run the test.')
    return models.every(({ sceneStatus: scene, revision }) => !scene || (scene.kind === 'current' && scene.revision === BigInt(revision ?? 0)))
  }
  const first = settled()
  if (first === true) return undefined
  if (first instanceof Error) return Promise.reject(first)
  return new Promise<void>((resolve, reject) => {
    const finish = () => {
      const state = signal.aborted ? signal.reason : settled()
      if (state === false) return
      stop()
      signal.removeEventListener('abort', finish)
      if (state === true) resolve()
      else reject(state)
    }
    const stop = viewerStore.subscribe(finish)
    signal.addEventListener('abort', finish, { once: true })
  })
}

export const useClashStore = create<ClashState>((set, get) => {
  let controller: AbortController | undefined
  /** Changed products C per workspace model, from an edit until its scene is current. */
  const pending = new Map<string, { products: Set<number>; full: boolean }>()
  let quick: { job: AbortController; id: string; products: Set<number> } | undefined
  function interrupt() {
    controller?.abort()
    controller = undefined
    quick?.job.abort()
    quick = undefined
    pending.clear()
    sync()
  }
  /** Marks tests' last runs as outdated: those that read model `id` (or all), except `keep`. */
  function outdate(id?: string, keep?: string) {
    const runs = get().runs
    let changed = false
    const next = { ...runs }
    for (const test of get().tests) {
      const run = runs[test.id]
      if (!run?.current || test.id === keep || (id && test.a.model !== id && test.b.model !== id && test.b.model !== 'others')) continue
      next[test.id] = { ...run, current: false }
      changed = true
    }
    if (changed) set({ runs: next })
  }
  const revision = (id: string) => editStore.getState().documents[id]?.revision ?? 0
  const revisionsOf = (ids: readonly string[]) => Object.fromEntries(ids.map(id => [id, revision(id)]))
  const sync = () => { if (get().checking !== (pending.size > 0 || !!quick)) set({ checking: !get().checking }) }
  /** Rows are shown but only a successful run of the current definitions makes them current. */
  const held = () => (get().statuses[get().testId]?.entries.size ?? 0) > 0
  function invalidate(message: string) {
    const { phase, report, testId, runs } = get()
    interrupt()
    if (runs[testId]?.current) set({ runs: { ...runs, [testId]: { ...runs[testId], current: false } } })
    set({ ...clearedFocus, phase: report ? 'ready' : 'idle', stale: !!report || held() || phase === 'running', message, exporting: false })
  }
  /** Drops tests whose models are gone and keeps a runnable test active. */
  function prune(force = false, state: Pick<ClashState, 'tests' | 'testId' | 'statuses'> = get()) {
    const { models, activeModelId } = viewerStore.getState()
    const tests = state.tests.filter(test => kept(models, test))
    const current = tests.find(test => test.id === state.testId)
    let testId = (current && runnable(models, current) ? current : tests.find(test => runnable(models, test)))?.id
    if (!testId) {
      const test = defaultClashTest(models, activeModelId)
      tests.push(test)
      testId = test.id
    }
    if (!force && tests.length === state.tests.length && testId === state.testId) return
    const statuses = Object.fromEntries(tests.flatMap(test => state.statuses[test.id] ? [[test.id, state.statuses[test.id]]] : []))
    const runs = get().runs
    choose(testId, { tests, statuses, runs: Object.fromEntries(tests.flatMap(test => runs[test.id] ? [[test.id, runs[test.id]]] : [])) })
  }
  function choose(testId: string, patch: Partial<ClashState> = {}) {
    const statuses = patch.statuses ?? get().statuses
    const entries = statuses[testId]?.entries
    const run = (patch.runs ?? get().runs)[testId]
    // A run comes back as it was only at the revisions it read; rows from an outdated run stay visible but need a re-run before review.
    const current = runCurrent(run, revision)
    const stale = !!entries?.size && !current
    const error = (patch.errors ?? get().errors)[testId]
    set({ ...empty, ...patch, testId, report: current ? run.report : undefined, phase: current ? 'ready' : error ? 'failed' : 'idle', stale,
      participants: entries && clashParticipants(entries.values()), order: [], shown: [],
      chip: undefined, message: error ?? (stale ? 'Showing the last run of this test. Run it again to review.' : '') })
  }

  /** A same-model test whose last full run is current re-checks its own model's edits. */
  function quickTest(id: string) {
    const state = get(), test = activeTest(state)
    return test?.quickCheck && test.a.model === id && test.b.model === id && state.phase === 'ready' && state.report && !state.report.summary.partial && !state.stale ? test : undefined
  }
  function skip(message: string) {
    invalidate(message)
    set({ chip: { kind: 'skipped', count: 0 } })
  }
  /** Runs the scoped check for each model whose scene is current at its edit's revision. */
  function check() {
    for (const [id, changes] of pending) {
      const test = quickTest(id), entry = viewerStore.getState().models.find(item => item.id === id)
      if (!test || !entry) { pending.delete(id); continue }
      const scene = entry.model.sceneStatus
      if (quick || scene?.kind === 'updating' || (scene?.kind === 'current' && scene.revision !== BigInt(entry.model.revision ?? 0))) continue
      pending.delete(id)
      if (scene?.kind !== 'current' || changes.full) skip('The 3D scene was rebuilt or could not refresh after an edit, so the quick check was skipped. Run the test again.')
      else if (changes.products.size) void quickRun(test, entry, changes.products)
    }
    sync()
  }
  async function quickRun(test: ClashTest, entry: ViewerModel, products: Set<number>) {
    const started = performance.now(), job = new AbortController()
    quick = { job, id: entry.id, products }
    try {
      const sets = quickCheckSets(test, entry, products)
      const report = sets && await entry.model.session.detectClashes({ ...clashOptions(test), ...sets, ...QUICK_CHECK_LIMITS, signal: job.signal })
      if (job.signal.aborted) return
      // A partial result can miss a clash, so its statuses are not applied.
      if (report?.summary.partial) return skip('The quick check ran out of budget, so it was skipped. Run the test again.')
      // Orient against the test's own sets: the engine's Set A is only C∩T.
      const sides = clashSides([compile(test.a, entry)], [compile(test.b, entry)])
      const found = (report?.rows ?? []).flatMap(row => sides.orient(row) ?? []).map(finding => ({ finding, models: [entry.id, entry.id] as const }))
      const before = get().statuses[test.id] ?? NO_STATUSES
      const next = reduceStatuses(before, found, { kind: 'scoped', changed: new Map([[entry.id, products]]) })
      const flipped = (status: ClashEntry['status']) => [...next.entries.values()].filter(item => item.status === status && before.entries.get(item.key)?.status !== status)
      const fresh = flipped('new').sort((x, y) => x.marker - y.marker), resolved = flipped('resolved')
      const focus = get().focus
      const run = get().runs[test.id]
      set({ statuses: { ...get().statuses, [test.id]: next }, participants: clashParticipants(next.entries.values()),
        runs: run ? { ...get().runs, [test.id]: { ...run, revisions: { ...run.revisions, ...revisionsOf([entry.id]) } } } : get().runs,
        // The focused row's outline, crop and witness follow its new finding; the camera stays put.
        focus: focus && clashFocus(next.entries.get(focus.entry.key) ?? focus.entry, viewerStore.getState().workspaceOffset ?? [0, 0, 0]),
        chip: fresh.length ? { kind: 'new', count: fresh.length, key: fresh[0].key } : resolved.length ? { kind: 'resolved', count: resolved.length } : undefined })
      performance.mark('ifc-clash-quick-check', { detail: { ms: performance.now() - started, changed: products.size, found: found.length } })
    } catch {
      if (!job.signal.aborted) skip('The quick check could not finish, so it was skipped. Run the test again.')
    } finally {
      if (quick?.job === job) quick = undefined
      sync()
    }
  }
  function edited(id: string) {
    if (get().chip) set({ chip: undefined })
    // Other tests that read this model are outdated; the active test may re-check itself below.
    outdate(id, get().testId)
    const test = activeTest(get())
    if (!test || (test.a.model !== id && test.b.model !== id && test.b.model !== 'others')) return
    if (!quickTest(id)) return invalidate('A loaded model was edited. Run it again.')
    // A newer edit supersedes a running check; its products are checked with the edit's.
    const changes = pending.get(id) ?? { products: new Set<number>(), full: false }
    if (quick?.id === id) {
      quick.job.abort()
      for (const product of quick.products) changes.products.add(product)
      quick = undefined
    }
    pending.set(id, changes)
    check()
  }

  // One subscription set for the workspace, so the quick check and chip work while the panel is closed.
  viewerStore.subscribe((state, previous) => {
    if (!state.models.length) {
      if (!get().tests.length) return
      interrupt()
      return set({ ...empty, active: false, shown: [], order: [], tests: [], testId: '', statuses: {}, runs: {}, errors: {}, chip: undefined })
    }
    for (const { id, model } of state.models) {
      const changes = model.sceneChanges, into = pending.get(id)
      if (!changes) continue
      model.sceneChanges = undefined
      if (into) {
        for (const product of changes.products) into.products.add(product)
        into.full ||= changes.full
      }
    }
    if (state.models.length !== previous.models.length || state.models.some((entry, i) => entry.model !== previous.models[i]?.model || entry.id !== previous.models[i]?.id)) {
      outdate()
      invalidate('The loaded models changed. Run it again.')
      if (get().tests.length) prune()
    } else if (previous.lens === 'clash' && state.lens !== 'clash' && get().focus) {
      // Another lens, the chip's × or Reset view ends the clash focus (spec 3.7).
      set(clearedFocus)
    }
    check()
  })
  editStore.subscribe((state, previous) => {
    if (state.documents === previous.documents) return
    for (const { id } of viewerStore.getState().models) {
      if ((state.documents[id]?.revision ?? 0) !== (previous.documents[id]?.revision ?? 0)) edited(id)
    }
  })
  compareStore.subscribe(state => { if (state.active && get().active) get().close() })

  return {
    ...empty, active: false, tests: [], testId: '', statuses: {}, runs: {}, errors: {}, shown: [], order: [], checking: false, live: false,
    open() {
      if (get().active) return
      if (compareStore.getState().active) compareStore.getState().leave()
      set({ active: true })
      prune()
    },
    review() {
      const { chip, testId } = get()
      set({ chip: undefined })
      get().open()
      if (chip?.kind === 'skipped') return void get().run()
      const entry = chip?.key ? get().statuses[testId]?.entries.get(chip.key) : undefined
      if (entry) get().select(entry)
    },
    close() {
      // The last run stays current so edits keep re-checking it; only a running full run stops.
      if (get().phase === 'running') get().cancel()
      set({ ...clearedFocus, active: false, shown: [], order: [] })
    },
    addTest() {
      interrupt()
      const { models, activeModelId } = viewerStore.getState()
      const test = defaultClashTest(models, activeModelId)
      choose(test.id, { tests: [...get().tests, test] })
    },
    removeTest(id = get().testId) {
      const { tests, testId, statuses } = get()
      const runs = Object.fromEntries(Object.entries(get().runs).filter(([key]) => key !== id))
      const rest = { tests: tests.filter(test => test.id !== id), testId, runs, errors: without(get().errors, id), statuses: Object.fromEntries(Object.entries(statuses).filter(([key]) => key !== id)) }
      if (id !== testId) return set(rest)
      interrupt()
      prune(true, rest)
    },
    chooseTest(id) {
      const test = get().tests.find(item => item.id === id)
      if (id === get().testId || !test || !runnable(viewerStore.getState().models, test)) return
      interrupt()
      choose(id)
    },
    configure(patch) {
      const state = get(), test = activeTest(state)
      const tests = state.tests.map(item => item === test ? { ...test, ...patch } : item)
      // Renaming or the quick-check switch keeps the run (and a failed run's error); editing the definition
      // clears the statuses but never reuses a marker number, and the error: the settings that failed are gone.
      if (Object.keys(patch).every(key => key === 'name' || key === 'quickCheck')) {
        set({ tests })
        // Switched off between an edit and its check: that edit is never checked.
        if (patch.quickCheck === false && (pending.size || quick)) invalidate('A loaded model was edited. Run it again.')
        return
      }
      interrupt()
      const next = { entries: new Map(), next: (state.statuses[test.id] ?? NO_STATUSES).next }
      const runs = Object.fromEntries(Object.entries(state.runs).filter(([key]) => key !== test.id))
      set({ ...empty, tests, runs, errors: without(state.errors, test.id), statuses: { ...state.statuses, [test.id]: next }, participants: undefined, order: [], shown: [] })
    },
    cancel() {
      if (get().phase !== 'running') return
      interrupt()
      const test = activeTest(get())
      const background = test.b.model === test.a.model && globalThis.crossOriginIsolated === false
      set({ ...empty, phase: 'cancelled', stale: held(), message: background
        ? 'Cancelled. The parser will finish its current check in the background.'
        : 'Clash detection cancelled.' })
    },
    async run() {
      interrupt()
      const job = new AbortController()
      controller = job
      const test = activeTest(get())
      const previous = get().runs[test.id]
      set({ ...empty, phase: 'running', stale: held(), chip: undefined, errors: without(get().errors, test.id),
        runs: previous?.current ? { ...get().runs, [test.id]: { ...previous, current: false } } : get().runs })
      const ids = test.b.model === 'others' ? viewerStore.getState().models.map(entry => entry.id) : [test.a.model, test.b.model]
      try {
        // Sets compile from the scene's instances, so they wait for the scene of the latest edit.
        const waiting = sceneCurrent(ids, job.signal)
        if (waiting) await waiting
        const { report, modelIds, sides } = await detectWorkspaceClashes(viewerStore.getState().models, test, job.signal)
        if (job.signal.aborted) return
        const found = report.rows.flatMap(row => sides.orient(row) ?? []).map(finding =>
          ({ finding, models: [modelIds[finding.a.model_id], modelIds[finding.b.model_id]] as const }))
        const next = reduceStatuses(get().statuses[test.id] ?? NO_STATUSES, found, { kind: report.summary.partial ? 'partial' : 'full' })
        set({ report, statuses: { ...get().statuses, [test.id]: next }, participants: clashParticipants(next.entries.values()), phase: 'ready', stale: false,
          runs: { ...get().runs, [test.id]: { report, current: true, revisions: revisionsOf(modelIds) } } })
      } catch (error) {
        // A failed or refused run leaves the statuses as they were.
        if (!job.signal.aborted) set({ phase: 'failed', message: describe(error), errors: { ...get().errors, [test.id]: describe(error) } })
      } finally {
        if (controller === job) controller = undefined
      }
    },
    async runAll() {
      const start = get().testId
      for (const test of get().tests) {
        if (!runnable(viewerStore.getState().models, test) || !get().tests.includes(test)) continue
        if (get().testId !== test.id) { interrupt(); choose(test.id) }
        await get().run()
        // A failing test keeps its own error and the rest still run; a cancel ends Run all.
        if (get().phase !== 'ready' && get().phase !== 'failed') return
      }
      if (get().testId !== start && get().tests.some(test => test.id === start)) { interrupt(); choose(start) }
    },
    select(entry) {
      // A run that is not live (stale, or its quick check still out) has nothing to focus.
      if (!get().live) return false
      const viewer = viewerStore.getState()
      try {
        const focus = clashFocus(entry, viewer.workspaceOffset ?? [0, 0, 0])
        if (viewer.tool === 'walk') viewer.setTool('select')
        // Each focus frames and sections the clash where it is built, so it ends any explode.
        viewer.setExplodeGap(0)
        // The section box starts on: from any raised view, the storey above would hide the contact.
        set({ focus, section: get().focus ? get().section : true })
        frameScope(focus.frame, 35)
        return true
      } catch (error) {
        set({ ...clearedFocus, message: describe(error) })
        return false
      }
    },
    step(delta) {
      const { order, focus, statuses, testId } = get()
      if (!order.length) return
      const at = focus ? order.indexOf(focus.entry.key) : -1
      const index = at < 0 ? (delta > 0 ? 0 : order.length - 1) : (at + delta + order.length) % order.length
      const entry = statuses[testId]?.entries.get(order[index])
      if (entry) get().select(entry)
    },
    clearFocus() {
      if (get().focus) set(clearedFocus)
    },
    async exportBcf(only) {
      const state = get(), { report, stale, exporting } = state
      const entries = only ? [state.statuses[state.testId]?.entries.get(only.key) ?? only] : testEntries(state)
      if (!report || !entries.length || stale || exporting || state.checking) return
      const current = () => get().report === report && !get().stale
      set({ exporting: true, message: '' })
      try {
        // Ghost others, while a clash is focused, exports viewpoints that show only the pair.
        const result = await clashArchive(report.summary, entries, !!state.focus && viewerStore.getState().ghost, testEntries(state))
        if (!current()) return
        const name = (only ? 'clash' : 'clashes') + (report.summary.partial ? '-partial' : '') + '.bcfzip'
        downloadBlob(name, new Blob([new Uint8Array(result.bytes)], { type: 'application/zip' }))
        set({ message: result.warnings.length ? 'Exported with warnings: ' + result.warnings[0] : 'Exported ' + name })
      } catch (error) {
        if (current()) set({ message: describe(error) })
      } finally {
        if (current()) set({ exporting: false })
      }
    },
  }
})

// Results colour the scene only from a run that is current at every revision it read.
function syncLive() {
  const state = useClashStore.getState()
  const live = !state.stale && runCurrent(state.runs[state.testId], id => editStore.getState().documents[id]?.revision ?? 0)
  if (state.live !== live) useClashStore.setState({ live })
}
editStore.subscribe(syncLive)

// The clash lens follows the focus (spec 3.7): focusing a clash turns it on, ending the focus turns it off.
// It holds through an edit's re-check, so Ghost others does too; another lens or Reset view ends the focus for good.
useClashStore.subscribe((state, previous) => {
  syncLive()
  if (!state.focus === !previous.focus) return
  const viewer = viewerStore.getState()
  if (state.focus) viewer.setLens('clash')
  else if (viewer.lens === 'clash') viewer.setLens('authored')
})
