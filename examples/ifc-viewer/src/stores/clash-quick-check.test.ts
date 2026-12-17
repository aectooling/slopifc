import type { IfcClashFinding, IfcClashReportSummaryAndRows, IfcModelSession } from '@aectooling/slopifc-wasm'
import { afterEach, expect, it, vi } from 'vitest'
import type { LoadedIfc, ViewerModel } from '../types'
import { clashFocus } from '../lib/clash-viewer'
import { useClashStore } from './clash-store'
import { editStore, type EditDocument } from './edit-store'
import { viewerStore } from './viewer-store'

const element = { model_id: 0, ifc_class: 'IFCWALL', name: 'Wall', guid: '', storey: 'L1' }
function finding(id: string, a: number, b: number): IfcClashFinding {
  return { a: { ...element, express_id: a }, b: { ...element, express_id: b }, clash_id: id, kind: 'hard',
    clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.01,
    clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [1, 0, 0] }
}
const report = (rows: IfcClashFinding[], partial = false): IfcClashReportSummaryAndRows =>
  ({ rows, summary: { version: 1, hard: rows.length, clearance: 0, partial, peak_bytes: 0, by_storey: [], by_element: [], by_discipline: [] } })
const wall = (expressID: number, minX: number) => ({ expressID, category: 'IFCWALL', levelExpressID: null, minX, maxX: minX + 1, minZ: 0, maxZ: 0.2, minElevation: 0, maxElevation: 3 })

const before = viewerStore.getState(), edits = editStore.getState().documents
afterEach(() => {
  useClashStore.getState().close()
  editStore.setState({ documents: edits })
  viewerStore.setState(before)
})

/** A same-model test, run once: 1×2 touch, 3×4 sit 50 m away. */
async function fixture() {
  editStore.setState({ documents: edits })
  const detectClashes = vi.fn<IfcModelSession['detectClashes']>().mockResolvedValue(report([finding('k12', 1, 2), finding('k34', 3, 4)]))
  const model = { session: { detectClashes }, dispose: vi.fn(), revision: 0, sceneStatus: { kind: 'current', revision: 0n },
    instances: [wall(1, 0), wall(2, 0.5), wall(3, 50), wall(4, 50.5)] } as unknown as LoadedIfc
  viewerStore.setState({ models: [{ id: 'Q', model } as unknown as ViewerModel], activeModelId: 'Q' })
  const store = useClashStore.getState()
  store.open()
  store.configure({ b: { model: 'Q', filters: [] } })
  await store.run()
  const testId = useClashStore.getState().testId
  const status = () => Object.fromEntries([...useClashStore.getState().statuses[testId].entries.values()].map(e => [e.finding.clash_id, e.status]))
  let revision = 0
  const edit = () => {
    model.revision = ++revision
    editStore.setState({ documents: { Q: { model, revision } as EditDocument } })
  }
  const scene = (kind: 'updating' | 'current' | 'stale', products?: number[], full = false) => {
    model.sceneStatus = kind === 'stale' ? { kind, revision: 0n, reason: 'error' } : { kind, revision: BigInt(kind === 'current' ? revision : 0) }
    if (products) model.sceneChanges = { products: new Set(products), full }
    viewerStore.getState().publishScene('Q', model)
  }
  detectClashes.mockClear()
  return { detectClashes, model, status, edit, scene }
}

it('accumulates changed products across coalesced installs, waits for a current scene, drains them and leaves unrelated rows alone', async () => {
  const { detectClashes, model, status, edit, scene } = await fixture()
  expect(status()).toEqual({ k12: 'new', k34: 'new' })
  edit()
  scene('updating', [1])
  edit()
  scene('updating', [9])
  // Not current at the edit's revision yet: no check.
  expect(detectClashes).not.toHaveBeenCalled()
  expect(model.sceneChanges).toBeUndefined()
  detectClashes.mockResolvedValueOnce(report([]))
  scene('current')
  expect(detectClashes).toHaveBeenCalledTimes(1)
  const { setA, setB, workBudget, maxFindings, memoryLimitBytes, strictComplete } = detectClashes.mock.calls[0][0]!
  expect({ workBudget, maxFindings, memoryLimitBytes, strictComplete }).toEqual({ workBudget: 10_000_000, maxFindings: 100, memoryLimitBytes: 64 * 1024 * 1024, strictComplete: false })
  expect(setA).toEqual([{ expressIds: [1, 9] }])
  // Wall 2 lies within clearance + 0.5 m of wall 1; walls 3 and 4 do not.
  expect(setB).toEqual([{ expressIds: [1, 9, 2] }])
  await vi.waitFor(() => expect(useClashStore.getState().chip).toEqual({ kind: 'resolved', count: 1 }))
  expect(status()).toEqual({ k12: 'resolved', k34: 'new' })
  // Drained: another publish runs nothing.
  scene('current')
  expect(detectClashes).toHaveBeenCalledTimes(1)
  // A new clash after the next edit shows the new chip; that edit first dismisses the old one.
  edit()
  expect(useClashStore.getState().chip).toBeUndefined()
  detectClashes.mockResolvedValueOnce(report([finding('k34', 3, 4), finding('k23', 3, 2)]))
  scene('current', [3])
  await vi.waitFor(() => expect(useClashStore.getState().chip).toMatchObject({ kind: 'new', count: 1 }))
  expect(status()).toEqual({ k12: 'resolved', k34: 'new', k23: 'new' })
  expect(useClashStore.getState()).toMatchObject({ stale: false })
})

it('marks the test stale instead when its quick check is off', async () => {
  const { detectClashes, edit, scene } = await fixture()
  useClashStore.getState().configure({ quickCheck: false })
  expect(useClashStore.getState()).toMatchObject({ stale: false, phase: 'ready' })
  edit()
  scene('current', [1])
  expect(detectClashes).not.toHaveBeenCalled()
  expect(useClashStore.getState()).toMatchObject({ stale: true, chip: undefined })
})

it('skips without running when the scene goes stale or is rebuilt in full', async () => {
  for (const outcome of ['stale', 'full'] as const) {
    const { detectClashes, status, edit, scene } = await fixture()
    edit()
    if (outcome === 'stale') scene('stale')
    else scene('current', [], true)
    expect(detectClashes).not.toHaveBeenCalled()
    expect(useClashStore.getState()).toMatchObject({ stale: true, chip: { kind: 'skipped' } })
    expect(status()).toEqual({ k12: 'new', k34: 'new' })
  }
})

it('shows the skipped chip and leaves statuses alone on a budget refusal or a partial result', async () => {
  for (const reply of [() => Promise.reject(new Error('Work budget exceeded')), () => Promise.resolve(report([finding('k15', 1, 5)], true))]) {
    const { detectClashes, status, edit, scene } = await fixture()
    const statuses = useClashStore.getState().statuses
    detectClashes.mockImplementationOnce(reply)
    edit()
    scene('current', [1])
    await vi.waitFor(() => expect(useClashStore.getState().chip).toEqual({ kind: 'skipped', count: 0 }))
    expect(useClashStore.getState().statuses).toBe(statuses)
    expect(status()).toEqual({ k12: 'new', k34: 'new' })
    expect(useClashStore.getState().stale).toBe(true)
  }
})

it('waits for the edit\'s scene before a full run compiles its sets', async () => {
  const { detectClashes, edit, scene } = await fixture()
  edit()
  scene('updating', [1])
  const task = useClashStore.getState().run()
  await Promise.resolve()
  expect(detectClashes).not.toHaveBeenCalled()
  scene('current')
  await task
  expect(detectClashes).toHaveBeenCalledTimes(1)
  expect(useClashStore.getState()).toMatchObject({ phase: 'ready', stale: false })
})

it('marks the test stale when its quick check is switched off between an edit and its check', async () => {
  const { detectClashes, edit, scene } = await fixture()
  edit()
  scene('updating', [1])
  useClashStore.getState().configure({ quickCheck: false })
  expect(useClashStore.getState().stale).toBe(true)
  scene('current')
  expect(detectClashes).not.toHaveBeenCalled()
})

it('re-checks only after a complete full run, and a manual run clears the skipped chip', async () => {
  const { detectClashes, edit, scene } = await fixture()
  detectClashes.mockResolvedValueOnce(report([], true))
  await useClashStore.getState().run()
  detectClashes.mockClear()
  edit()
  scene('current', [1])
  expect(detectClashes).not.toHaveBeenCalled()
  expect(useClashStore.getState().stale).toBe(true)
  useClashStore.setState({ chip: { kind: 'skipped', count: 0 } })
  const task = useClashStore.getState().run()
  expect(useClashStore.getState().chip).toBeUndefined()
  await task
})

it('holds exports while a quick check is pending and rebuilds the focused row from its new finding', async () => {
  const { detectClashes, edit, scene } = await fixture()
  const { testId } = useClashStore.getState()
  const focused = [...useClashStore.getState().statuses[testId].entries.values()].find(e => e.finding.clash_id === 'k12')!
  useClashStore.setState({ focus: clashFocus(focused, [0, 0, 0]) })
  edit()
  scene('updating', [1])
  expect(useClashStore.getState().checking).toBe(true)
  const lower = { ...finding('k12', 1, 2), clash_aabb: [[0, 0, 0], [1, 1, 0.5]] as const }
  let finish!: (value: IfcClashReportSummaryAndRows) => void
  detectClashes.mockImplementationOnce(() => new Promise(resolve => { finish = resolve }))
  scene('current')
  expect(useClashStore.getState().checking).toBe(true)
  finish(report([lower]))
  await vi.waitFor(() => expect(useClashStore.getState().checking).toBe(false))
  const { focus } = useClashStore.getState()
  expect(focus!.entry.finding).toBe(lower)
  expect(focus!.box.max.toArray()).toEqual(clashFocus(focus!.entry, [0, 0, 0]).box.max.toArray())
  expect(focus!.box.max.toArray()).not.toEqual(clashFocus(focused, [0, 0, 0]).box.max.toArray())
})
