import { sceneTheme as theme } from './scene-theme'
import { readFile } from 'node:fs/promises'
import { createSlopIfc, type IfcClashFinding, type IfcClashReportSummaryAndRows, type IfcModelSession } from '@aectooling/slopifc-wasm'
import { readBcfArchive } from '@aectooling/slopifc-wasm/bcf'
import { describe, expect, it, vi } from 'vitest'
import { activeTest, testEntries, useClashStore } from '../stores/clash-store'
import { clashHealth, clashTestState } from './check-health'
import { viewerStore } from '../stores/viewer-store'
import { editStore, type EditDocument } from '../stores/edit-store'
import type { ViewerModel } from '../types'
import { clashArchive, clashFocus, clashJson, clashOptions, compile, defaultClashTest, federatedModel, groupRows, NO_STATUSES, clashSides, reduceStatuses, type ClashEntry, type ClashRun } from './clash-viewer'
import { coordinationIfc } from '../../tests/clash-fixture'
import { validateClashBcf } from '../../tests/validate-clash-bcf'
import { OrthographicCamera, PerspectiveCamera, Vector3 } from 'three'
import { raisedView } from './scope-camera'

const config = defaultClashTest([], null)
const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
function finding(id: string, a: number, b: number, modelB = 0): IfcClashFinding {
  return { a: { ...element, express_id: a }, b: { ...element, model_id: modelB, express_id: b }, clash_id: id, kind: 'hard',
    clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.01,
    clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [1, 0, 0] }
}
const summary: IfcClashReportSummaryAndRows['summary'] = { version: 1, hard: 0, clearance: 0, partial: false, peak_bytes: 0, by_storey: [], by_element: [], by_discipline: [] }
const instance = (expressID: number, category: string, levelExpressID: number | null) => ({ expressID, category, levelExpressID })

describe('clash review', () => {
  it('passes tolerances in metres and rejects invalid distances', () => {
    expect(clashOptions(config)).toMatchObject({ hardToleranceM: 0.001, clearanceM: 0.025, mode: 'both', exclusionFlags: 0x17 })
    expect(clashOptions({ ...config, mode: 'hard', clearanceMm: '' }).clearanceM).toBe(0)
    for (const toleranceMm of ['', 'NaN', 'Infinity', '-1']) expect(() => clashOptions({ ...config, toleranceMm })).toThrow()
    expect(() => clashOptions({ ...config, clearanceMm: '0' })).toThrow()
  })

  it('compiles class, storey and selection filters that AND together and OR within', () => {
    const entry = { model: { instances: [instance(1, 'IFCWALL', 10), instance(1, 'IFCWALL', 10), instance(2, 'IFCWALL', 11), instance(3, 'IFCSLAB', 10), instance(4, 'IFCBEAM', null)] } } as unknown as ViewerModel
    expect(compile({ filters: [] }, entry, 2)).toEqual({ modelId: 2 })
    const ids = (filters: Parameters<typeof compile>[0]['filters']) => Array.from(compile({ filters }, entry).expressIDs!)
    expect(ids([{ by: 'class', names: ['IFCWALL'] }])).toEqual([1, 2])
    expect(ids([{ by: 'class', names: ['IFCWALL', 'IFCBEAM'] }])).toEqual([1, 2, 4])
    expect(ids([{ by: 'class', names: ['IFCWALL'] }, { by: 'storey', ids: [10] }])).toEqual([1])
    expect(ids([{ by: 'selection', ids: [3, 4, 99] }])).toEqual([3, 4])
    expect(ids([{ by: 'class', names: ['IFCDOOR'] }])).toEqual([])
    expect(compile({ filters: [{ by: 'storey', ids: [10] }] }, entry, 1).modelId).toBe(1)
    const large = { model: { instances: [instance(4294967397, 'IFCWALL', null)] } } as unknown as ViewerModel
    expect(compile({ filters: [{ by: 'class', names: ['IFCWALL'] }] }, large).expressIDs).toEqual([4294967397])
  })

  it('orients each row from the test\'s own A/B membership', () => {
    const row = finding('x', 5, 7)
    const orient = (setA: Parameters<typeof clashSides>[0], setB: Parameters<typeof clashSides>[1], r = row) => clashSides(setA, setB).orient(r)
    expect(orient([{ expressIDs: [5] }], [{ expressIDs: [7] }])).toBe(row)
    const swapped = orient([{ expressIDs: [7] }], [{ expressIDs: [5] }])!
    expect([swapped.a.express_id, swapped.b.express_id, swapped.witness_a, swapped.witness_b]).toEqual([7, 5, [1, 0, 0], [0, 0, 0]])
    // Both orientations fit: canonical order stays.
    expect(orient([{ expressIDs: [5, 7] }], [{ expressIDs: [5, 7] }])).toBe(row)
    // Overlapping sets: whole-model A, B = beams. Beam #101 goes to side B against Pipe #102.
    const beamPipe = finding('bp', 101, 102)
    const beamSide = orient([{ modelId: 0 }], [{ modelId: 0, expressIDs: [101] }], beamPipe)!
    expect([beamSide.a.express_id, beamSide.b.express_id]).toEqual([102, 101])
    // A pair the test does not make is left out, for the scoped check's filter.
    expect(orient([{ expressIDs: [5] }], [{ expressIDs: [5] }])).toBeUndefined()
    const federated = finding('y', 5, 5, 1)
    expect(orient([{ modelId: 1 }], [{ modelId: 0 }], federated)!.a.model_id).toBe(1)
    expect(orient([{ modelId: 0 }], [{ modelId: 1 }], federated)).toBe(federated)
  })

  it('tracks New, Active and Resolved across full, scoped and partial runs with markers that are never reused', () => {
    const found = (...ids: string[]) => ids.map(id => ({ finding: finding(id, Number(id.slice(1)), 100), models: ['M', 'M'] as const }))
    const statusOf = (state: typeof NO_STATUSES) => Object.fromEntries([...state.entries.values()].map(entry => [entry.finding.clash_id, entry.status + entry.marker]))
    const entryFor = (state: typeof NO_STATUSES, id: string) => [...state.entries.values()].find(entry => entry.finding.clash_id === id)!
    const full: ClashRun = { kind: 'full' }, partial: ClashRun = { kind: 'partial' }
    let state = reduceStatuses(NO_STATUSES, found('k1', 'k2', 'k2'), full)
    expect(statusOf(state)).toEqual({ k1: 'new1', k2: 'new2' })
    // Full and complete: found known -> Active, found unknown -> New, missing -> Resolved.
    state = reduceStatuses(state, found('k2', 'k3'), full)
    expect(statusOf(state)).toEqual({ k1: 'resolved1', k2: 'active2', k3: 'new3' })
    expect(entryFor(state, 'k1').marker).toBe(1)
    // Partial or refused: found Resolved -> New with its old marker, missing rows unchanged.
    state = reduceStatuses(state, found('k1'), partial)
    expect(statusOf(state)).toEqual({ k1: 'new1', k2: 'active2', k3: 'new3' })
    expect(reduceStatuses(state, [], partial)).toEqual(state)
    // Scoped: known rows keep their status with refreshed metrics; missing rows resolve only if an end changed.
    const refreshed = found('k3')
    refreshed[0].finding.penetration_depth_m = 0.5
    state = reduceStatuses(state, [...refreshed, ...found('k4')], { kind: 'scoped', changed: new Map([['M', new Set([2])]]) })
    expect(statusOf(state)).toEqual({ k1: 'new1', k2: 'resolved2', k3: 'new3', k4: 'new4' })
    expect(entryFor(state, 'k3').finding.penetration_depth_m).toBe(0.5)
    state = reduceStatuses(state, found('k1'), full)
    expect(statusOf(state)).toEqual({ k1: 'active1', k2: 'resolved2', k3: 'resolved3', k4: 'resolved4' })
    expect(entryFor(reduceStatuses(state, found('k9'), full), 'k9').marker).toBe(5)
  })

  it('exports the open rows as JSON with marker and status, counted in the summary', () => {
    const state = reduceStatuses(reduceStatuses(NO_STATUSES, [finding('k1', 1, 2), finding('k2', 3, 4)].map(f => ({ finding: f, models: ['M', 'M'] as const })), { kind: 'full' }),
      [], { kind: 'scoped', changed: new Map([['M', new Set([3])]]) })
    const json = clashJson({ ...summary, hard: 2, partial: true }, [...state.entries.values()])
    expect(json.summary).toEqual({ version: 1, partial: true, hard: 1, clearance: 0 })
    expect(json.rows).toEqual([expect.objectContaining({ clash_id: 'k1', marker: 1, status: 'new' })])
    expect(JSON.stringify(json)).not.toContain('k2')
  })

  it('keeps clashes from models that share GUIDs apart, with unique BCF topic GUIDs', async () => {
    const id = '3f2504e0-4f89-11d3-9a0c-0305e82c3301'
    const shared = (model: number) => ({ finding: { ...finding(id, 101, 102), a: { ...element, model_id: model, express_id: 101 }, b: { ...element, model_id: model + 1, express_id: 102 } } })
    const statuses = reduceStatuses(NO_STATUSES, [{ ...shared(0), models: ['M1', 'M2'] }, { ...shared(0), models: ['M1', 'M3'] }], { kind: 'full' })
    expect([...statuses.entries.values()].map(e => e.models)).toEqual([['M1', 'M2'], ['M1', 'M3']])
    const next = reduceStatuses(statuses, [{ ...shared(0), models: ['M1', 'M3'] }], { kind: 'full' })
    const { bytes } = await clashArchive(summary, [...next.entries.values()], false)
    const topics = (await readBcfArchive(bytes)).topics.sort((x, y) => Number(x.index) - Number(y.index))
    expect(topics.map(t => [t.topicStatus, t.labels, t.index])).toEqual([['Closed', ['Resolved'], 1], ['Open', ['Active'], 2]])
    expect(topics[0].guid).toBe(id)
    expect(topics[1].guid).not.toBe(id)
    expect(new Set(topics.map(t => t.guid)).size).toBe(2)
    // Exporting the repeated-id row alone gives it the same GUID as the full export.
    const second = [...next.entries.values()][1]
    const single = (await readBcfArchive((await clashArchive(summary, [second], false, [...next.entries.values()])).bytes)).topics
    expect(single.map(t => [t.guid, t.index])).toEqual([[topics[1].guid, 2]])
  })

  it('preserves both cross-model pairings of shared GUIDs through reruns and exports', async () => {
    const rows = [20, 21].flatMap(a => [20, 21].map(b => ({
      finding: finding('3f2504e0-4f89-51d3-9a0c-0305e82c33' + (a + b), a, b, 1),
      models: ['left', 'right'] as const,
    })))
    const first = reduceStatuses(NO_STATUSES, rows, { kind: 'full' })
    const reversed = rows.map(({ finding: f }) => ({
      finding: { ...f, a: f.b, b: f.a }, models: ['right', 'left'] as const,
    }))
    const again = reduceStatuses(first, reversed, { kind: 'full' })
    const entries = [...again.entries.values()]
    expect(entries.map(e => e.marker)).toEqual([1, 2, 3, 4])
    expect(entries.every(e => e.status === 'active')).toBe(true)
    expect(clashJson(summary, entries).rows).toHaveLength(4)
    const { bytes } = await clashArchive(summary, entries, false)
    expect(new Set((await readBcfArchive(bytes)).topics.map(t => t.guid)).size).toBe(4)
    const next = reduceStatuses(again, rows.filter((_, i) => i !== 1), { kind: 'full' })
    expect([...next.entries.values()].map(e => e.status)).toEqual(['active', 'resolved', 'active', 'active'])
  })

  it('groups both endpoints once per bucket and focuses identically numbered products from different models', () => {
    const a = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const row: IfcClashFinding = { a, b: { ...a, model_id: 1, ifc_class: 'IFCPIPESEGMENT' }, clash_id: 'id', kind: 'clearance',
      clash_aabb: [[500000, 1000, 2], [500001, 1002, 3]], contact_point: [500000, 1000, 2], containment: false, penetration_depth_m: 0,
      clearance_distance_m: 0.02, witness_a: [500000, 1000, 2], witness_b: [500000, 1000.02, 2] }
    const entry: ClashEntry = { key: 'id', status: 'new', finding: row, models: ['A', 'B'], marker: 1 }
    const rows = [entry]
    expect(groupRows(rows, 'storey', 'all').get('L1')).toEqual(rows)
    expect(groupRows(rows, 'discipline', 'clearance').get('MEP × STR')).toEqual(rows)
    expect(groupRows(rows, 'element', 'all').size).toBe(2)
    expect(groupRows(rows, 'class', 'hard').size).toBe(0)
    const focus = clashFocus(entry, [-500000, -2, 1000])
    expect(focus.colors.get('A')?.get(3)).toBe(theme.fail)
    expect(focus.colors.get('B')?.get(3)).toBe(theme.failTint)
    expect(focus.box.min.toArray()).toEqual([0, 0, -2])
    expect(focus.box.max.toArray()).toEqual([1, 1, 0])
    expect(focus.witness![1].z).toBeCloseTo(-0.02)
    // The focus frame is at least 4 m across and every corner fits the frustum from 35° above.
    expect(focus.frame.getSize(new Vector3()).x).toBeGreaterThanOrEqual(4)
    for (const aspect of [0.6, 1.1, 1.6]) {
      const { center, position } = raisedView(focus.frame, new Vector3(1, 0.2, 1), 42, aspect, 35)
      const camera = new PerspectiveCamera(42, aspect, 0.01, 1000)
      camera.position.copy(position)
      camera.lookAt(center)
      camera.updateMatrixWorld()
      expect(Math.asin((position.y - center.y) / position.distanceTo(center)) * 180 / Math.PI).toBeCloseTo(35)
      const { min, max } = focus.frame
      for (const x of [min.x, max.x]) for (const y of [min.y, max.y]) for (const z of [min.z, max.z]) {
        const p = new Vector3(x, y, z).project(camera)
        expect(Math.max(Math.abs(p.x), Math.abs(p.y))).toBeLessThanOrEqual(0.851)
      }
      // Orthographic: the same view fitted by zoom.
      const { halfWidth, halfHeight } = raisedView(focus.frame, new Vector3(1, 0.2, 1), 42, aspect, 35)
      const ortho = new OrthographicCamera(-aspect * 300, aspect * 300, 300, -300, 0.01, 1000)
      ortho.zoom = Math.min(aspect * 300 / halfWidth, 300 / halfHeight)
      ortho.position.copy(position)
      ortho.lookAt(center)
      ortho.updateProjectionMatrix()
      ortho.updateMatrixWorld()
      const extents = [min.x, max.x].flatMap(x => [min.y, max.y].flatMap(y => [min.z, max.z].map(z => new Vector3(x, y, z).project(ortho))))
      expect(Math.max(...extents.flatMap(q => [Math.abs(q.x), Math.abs(q.y)]))).toBeCloseTo(0.85, 2)
    }
  })

  it('discards late replies on cancellation, edits to a different model, removal and replacement', async () => {
    const before = viewerStore.getState(), edits = editStore.getState().documents
    const report: IfcClashReportSummaryAndRows = {
      rows: [], summary: { version: 1, hard: 0, clearance: 0, partial: false, peak_bytes: 0, by_storey: [], by_element: [], by_discipline: [] },
    }
    const detectClashes = vi.fn<IfcModelSession['detectClashes']>().mockResolvedValue(report)
    const entry = (id: string) => ({ id, model: { session: { detectClashes }, dispose: vi.fn() } }) as unknown as ViewerModel
    const a = entry('A'), b = entry('B')
    const actions = useClashStore.getState()
    function pending() {
      let finish!: (result: IfcClashReportSummaryAndRows) => void
      detectClashes.mockImplementationOnce(() => new Promise(resolve => { finish = resolve }))
      const task = actions.run()
      const signal = detectClashes.mock.calls.at(-1)![0]!.signal!
      return { signal, settle: () => { finish(report); return task } }
    }
    try {
      viewerStore.setState({ models: [a, b], activeModelId: a.id })
      actions.open()
      actions.configure({ b: { model: 'A', filters: [] } })
      const first = pending()
      actions.cancel()
      expect(first.signal.aborted).toBe(true)
      await actions.run()
      await first.settle()
      expect(useClashStore.getState()).toMatchObject({ phase: 'ready', stale: false })
      // An edit to a model outside the test leaves it current; an edit to its own model invalidates a running check.
      editStore.setState({ documents: { B: { model: b.model, revision: 1 } as EditDocument } })
      expect(useClashStore.getState()).toMatchObject({ stale: false })
      const edited = pending()
      editStore.setState({ documents: { A: { model: a.model, revision: 1 } as EditDocument } })
      expect(useClashStore.getState()).toMatchObject({ stale: true, focus: undefined, section: false })
      expect(edited.signal.aborted).toBe(true)
      await edited.settle()
      expect(useClashStore.getState().report).toBeUndefined()
      await actions.run()
      expect(useClashStore.getState().stale).toBe(false)
      // Renaming keeps a test's statuses; editing its definition clears them.
      const { testId } = useClashStore.getState()
      const kept = reduceStatuses(NO_STATUSES, [{ finding: finding('k', 1, 2), models: ['B', 'B'] }], { kind: 'full' })
      useClashStore.setState({ statuses: { [testId]: kept } })
      actions.configure({ name: 'Walls × Walls' })
      expect(useClashStore.getState()).toMatchObject({ phase: 'ready', report, stale: false })
      expect(useClashStore.getState().statuses[testId]).toBe(kept)
      actions.configure({ toleranceMm: '2' })
      expect(useClashStore.getState().statuses[testId]).toMatchObject({ entries: new Map(), next: 2 })

      const removal = pending()
      await viewerStore.getState().removeModel(a.id)
      expect(removal.signal.aborted).toBe(true)
      await removal.settle()
      expect(activeTest(useClashStore.getState()).a.model).toBe('B')
      const replacement = pending()
      viewerStore.setState({ models: [] })
      await replacement.settle()
      expect(useClashStore.getState()).toMatchObject({ active: false, report: undefined, focus: undefined })
    } finally {
      actions.close()
      editStore.setState({ documents: edits })
      viewerStore.setState(before)
    }
  })

  it('switches away from an "All other models" test once no other model is loaded', async () => {
    const before = viewerStore.getState()
    const entry = (id: string) => ({ id, model: { session: {}, dispose: vi.fn() } }) as unknown as ViewerModel
    const actions = useClashStore.getState()
    try {
      viewerStore.setState({ models: [entry('C'), entry('D')], activeModelId: 'C' })
      actions.open()
      const others = activeTest(useClashStore.getState())
      expect(others.b.model).toBe('others')
      await viewerStore.getState().removeModel('D')
      const state = useClashStore.getState()
      expect(activeTest(state)).toMatchObject({ a: { model: 'C' }, b: { model: 'C' } })
      expect(state.tests).toContain(others)
      // It can't be chosen again until another model loads, but it can be deleted.
      actions.chooseTest(others.id)
      expect(useClashStore.getState().testId).toBe(state.testId)
      actions.removeTest(others.id)
      expect(useClashStore.getState().tests).not.toContain(others)
      expect(useClashStore.getState().testId).toBe(state.testId)
    } finally {
      actions.close()
      viewerStore.setState(before)
    }
  })

  it('keeps a current run across test switches, and earlier rows stale across model changes, re-runs and failures', async () => {
    const before = viewerStore.getState()
    const report: IfcClashReportSummaryAndRows = { rows: [finding('k', 1, 2)], summary }
    const detectClashes = vi.fn<IfcModelSession['detectClashes']>().mockResolvedValue(report)
    const entry = (id: string) => ({ id, model: { session: { detectClashes }, dispose: vi.fn() } }) as unknown as ViewerModel
    const actions = useClashStore.getState()
    const stale = () => useClashStore.getState().stale
    try {
      viewerStore.setState({ models: [entry('E'), entry('F')], activeModelId: 'E' })
      actions.open()
      actions.configure({ b: { model: 'E', filters: [] } })
      await actions.run()
      const first = useClashStore.getState().testId
      expect(useClashStore.getState().statuses[first].entries.size).toBe(1)
      expect(stale()).toBe(false)
      actions.addTest()
      actions.configure({ b: { model: 'E', filters: [] } })
      const second = useClashStore.getState().testId
      // A switch back shows the last run as it was: still current, its report restored.
      actions.chooseTest(first)
      expect(useClashStore.getState()).toMatchObject({ stale: false, phase: 'ready', report })
      expect(useClashStore.getState().runs[first]).toMatchObject({ current: true, report })
      actions.chooseTest(second)
      expect(useClashStore.getState()).toMatchObject({ stale: false, phase: 'idle', report: undefined })
      // A workspace change outdates every test's run, including the one not open.
      viewerStore.setState({ models: [...viewerStore.getState().models, entry('G')] })
      expect(useClashStore.getState().runs[first].current).toBe(false)
      actions.chooseTest(first)
      expect(useClashStore.getState()).toMatchObject({ stale: true, report: undefined })
      let fail!: (error: Error) => void
      detectClashes.mockImplementationOnce(() => new Promise((_, reject) => { fail = reject }))
      const task = actions.run()
      expect(stale()).toBe(true)
      fail(new Error('Work budget exceeded'))
      await task
      expect(useClashStore.getState()).toMatchObject({ phase: 'failed', stale: true })
      await actions.run()
      expect(stale()).toBe(false)
      expect(useClashStore.getState().runs[first]).toMatchObject({ current: true, revisions: { E: 0 } })
      // Run all runs each runnable test in turn and returns to the open one.
      await actions.runAll()
      expect(useClashStore.getState()).toMatchObject({ testId: first, stale: false, phase: 'ready' })
      expect(useClashStore.getState().runs[second].current).toBe(true)
    } finally {
      actions.close()
      viewerStore.setState(before)
    }
  })

  it('Run all runs past a failing test, and each test keeps its own error', async () => {
    const before = viewerStore.getState()
    const report: IfcClashReportSummaryAndRows = { rows: [finding('k', 1, 2)], summary }
    const detectClashes = vi.fn<IfcModelSession['detectClashes']>().mockResolvedValue(report)
    const entry = (id: string) => ({ id, model: { session: { detectClashes }, dispose: vi.fn() } }) as unknown as ViewerModel
    const actions = useClashStore.getState()
    const health = (id: string) => clashHealth(useClashStore.getState().tests.find(test => test.id === id)!, useClashStore.getState(), true, () => 0)
    try {
      viewerStore.setState({ models: [entry('E'), entry('F')], activeModelId: 'E' })
      actions.open()
      // Test 1 cannot run: a negative hard tolerance. Tests 2 and 3 can.
      actions.configure({ b: { model: 'E', filters: [] }, toleranceMm: '-1' })
      const first = useClashStore.getState().testId
      actions.addTest()
      actions.configure({ b: { model: 'E', filters: [] } })
      const second = useClashStore.getState().testId
      actions.addTest()
      actions.configure({ b: { model: 'E', filters: [] } })
      const third = useClashStore.getState().testId
      actions.chooseTest(first)
      await actions.runAll()
      expect(detectClashes).toHaveBeenCalledTimes(2)
      const state = useClashStore.getState()
      expect(state.runs[second]).toMatchObject({ current: true, report })
      expect(state.runs[third]).toMatchObject({ current: true, report })
      // Back on Test 1, its own error; the others report their runs.
      expect(state).toMatchObject({ testId: first, phase: 'failed', message: 'Enter a non-negative hard tolerance.' })
      expect(health(first).detail).toBe('ERROR · Enter a non-negative hard tolerance.')
      expect(health(second).detail).not.toMatch(/^ERROR/)
      expect(health(third).detail).not.toMatch(/^ERROR/)
      // Away from it, the failure stays Test 1's own; opening it again shows it.
      actions.chooseTest(second)
      expect(useClashStore.getState()).toMatchObject({ phase: 'ready', message: '' })
      expect(health(first).detail).toBe('ERROR · Enter a non-negative hard tolerance.')
      actions.chooseTest(first)
      expect(useClashStore.getState()).toMatchObject({ phase: 'failed', message: 'Enter a non-negative hard tolerance.' })
      // A rename keeps it; correcting the settings clears it, here and in the list, and after a switch away and back.
      actions.configure({ name: 'Renamed' })
      expect(health(first).detail).toBe('ERROR · Enter a non-negative hard tolerance.')
      actions.configure({ toleranceMm: '1' })
      expect(useClashStore.getState()).toMatchObject({ phase: 'idle', message: '' })
      expect(health(first).detail).toBe('Not run')
      actions.chooseTest(second)
      expect(health(first).detail).toBe('Not run')
      actions.chooseTest(first)
      expect(useClashStore.getState()).toMatchObject({ phase: 'idle', message: '' })
      // A run that fails again records it again; one that succeeds clears it.
      actions.configure({ toleranceMm: '-2' })
      await actions.run()
      expect(health(first).detail).toBe('ERROR · Enter a non-negative hard tolerance.')
      actions.configure({ toleranceMm: '1' })
      await actions.run()
      expect(health(first).detail).not.toMatch(/^ERROR/)
      expect(useClashStore.getState().errors).toEqual({})
    } finally {
      actions.close()
      viewerStore.setState(before)
    }
  })

  it('a re-check cut short by a test switch leaves the run stale, never current at a revision it did not read', async () => {
    const before = viewerStore.getState(), edits = editStore.getState().documents
    const report: IfcClashReportSummaryAndRows = { rows: [finding('k', 1, 2)], summary }
    const detectClashes = vi.fn<IfcModelSession['detectClashes']>().mockResolvedValue(report)
    const model = { session: { detectClashes }, dispose: vi.fn(), revision: 0, sceneStatus: { kind: 'current', revision: 0n } as { kind: string; revision?: bigint } }
    const actions = useClashStore.getState()
    const revision = (id: string) => editStore.getState().documents[id]?.revision ?? 0
    try {
      viewerStore.setState({ models: [{ id: 'H', model } as unknown as ViewerModel], activeModelId: 'H' })
      actions.open()
      actions.configure({ b: { model: 'H', filters: [] } })
      await actions.run()
      const first = useClashStore.getState().testId
      expect(clashTestState(useClashStore.getState(), first, revision)).toBe('current')
      expect(useClashStore.getState().live).toBe(true)
      const [row] = testEntries(useClashStore.getState())
      expect(actions.select(row)).toBe(true)
      // The edit's scene is still rebuilding, so its re-check waits; switching tests drops it.
      model.sceneStatus = { kind: 'updating' }
      editStore.setState({ documents: { H: { model, revision: 1 } as unknown as EditDocument } })
      expect(useClashStore.getState().checking).toBe(true)
      // Mid-rebuild the focus holds its view (the Clash lens), but its run is not live: the viewer draws
      // neither its outlines, its fill nor its markers, and nothing focuses a row until the reply.
      expect(useClashStore.getState().live).toBe(false)
      expect(actions.select(row)).toBe(false)
      expect(useClashStore.getState().focus?.entry.key).toBe(row.key)
      expect(viewerStore.getState().lens).toBe('clash')
      actions.addTest()
      expect(useClashStore.getState().checking).toBe(false)
      actions.chooseTest(first)
      const state = useClashStore.getState()
      expect(state).toMatchObject({ testId: first, stale: true, phase: 'idle', report: undefined })
      expect(clashTestState(state, first, revision)).toBe('stale')
      // Stale rows can't be focused, so they never colour the scene.
      actions.select(testEntries(state)[0])
      expect(useClashStore.getState().focus).toBeUndefined()
    } finally {
      actions.close()
      editStore.setState({ documents: edits })
      viewerStore.setState(before)
    }
  })

  it('a view change during a pending re-check wins: completion brings back neither the focus, its section nor the Clash lens', async () => {
    const before = viewerStore.getState(), edits = editStore.getState().documents
    const report: IfcClashReportSummaryAndRows = { rows: [finding('k', 1, 2)], summary }
    const detectClashes = vi.fn<IfcModelSession['detectClashes']>().mockResolvedValue(report)
    const bounds = { minX: 0, maxX: 1, minZ: 0, maxZ: 1, minElevation: 0, maxElevation: 1, levelExpressID: null, category: 'IFCBEAM' }
    const model = { session: { detectClashes }, dispose: vi.fn(), revision: 0, sceneStatus: { kind: 'current', revision: 0n } as { kind: string; revision?: bigint },
      instances: [{ expressID: 1, ...bounds }, { expressID: 2, ...bounds }], sceneChanges: undefined as undefined | { products: Set<number>; full: boolean } }
    const actions = useClashStore.getState(), viewer = () => viewerStore.getState(), clash = () => useClashStore.getState()
    const edit = (revision: number) => {
      model.sceneStatus = { kind: 'updating' }
      editStore.setState({ documents: { J: { model, revision } as unknown as EditDocument } })
      expect(clash()).toMatchObject({ checking: true, live: false })
    }
    // The edit's scene arrives: the scoped re-check runs and the run is current again.
    const complete = async (revision: number) => {
      Object.assign(model, { revision, sceneChanges: { products: new Set([1]), full: false }, sceneStatus: { kind: 'current', revision: BigInt(revision) } })
      viewerStore.setState({ models: [...viewer().models] })
      await vi.waitFor(() => expect(clash()).toMatchObject({ checking: false, live: true }))
    }
    try {
      viewerStore.setState({ models: [{ id: 'J', model } as unknown as ViewerModel], activeModelId: 'J' })
      actions.open()
      actions.configure({ b: { model: 'J', filters: [] } })
      await actions.run()
      const [row] = testEntries(clash())
      // Reset view while the re-check is pending ends the focus for good.
      actions.select(row)
      edit(1)
      expect([clash().focus?.entry.key, clash().section, viewer().lens]).toEqual([row.key, true, 'clash'])
      viewer().resetView()
      expect(clash().focus).toBeUndefined()
      await complete(1)
      expect([clash().focus, clash().section, viewer().lens]).toEqual([undefined, false, 'authored'])
      // So does another lens: Class sticks once the re-check completes.
      actions.select(row)
      expect(viewer().lens).toBe('clash')
      edit(2)
      viewer().setLens('class')
      expect(clash().focus).toBeUndefined()
      await complete(2)
      expect([clash().focus, clash().section, viewer().lens]).toEqual([undefined, false, 'class'])
      expect(detectClashes).toHaveBeenCalledTimes(3)
    } finally {
      actions.close()
      editStore.setState({ documents: edits })
      viewerStore.setState(before)
    }
  })

  it('allows federated checks after metadata edits, rejects geometryStale, and sanitizes non-finite storey elevations', () => {
    const edits = editStore.getState().documents
    const renderData = {
      entities: { expressIDs: BigUint64Array.of(101n), typeIDs: Uint32Array.of(1) },
      materials: { count: 0, rgba: new Float32Array(), nameData: new Uint8Array(), nameOffsets: Uint32Array.of(0) },
    }
    const makeEntry = (overrides: Record<string, unknown> = {}) => ({
      id: 'M1',
      model: {
        name: 'arch.ifc',
        revision: 2,
        sceneStatus: { kind: 'current', revision: 1n },
        sceneRenderData: renderData,
        snapshot: { renderData, metadata: undefined, typeNames: new Map([[1, 'IFCBEAM']]) },
        levels: [{ expressID: 10, name: 'L1', elevation: Number.NaN }],
        instances: [{ expressID: 101, levelExpressID: 10 }],
        workspaceOffset: [0, 0, 0],
        ...overrides,
      },
    }) as unknown as ViewerModel
    try {
      editStore.setState({ documents: { M1: { revision: 2, geometryStale: false } as EditDocument } })
      const ok = federatedModel(makeEntry(), 0, 'abc')
      expect(ok.metadata[0]).toMatchObject({ ifc_class: 'IFCBEAM', storey: 'L1', elevation_m: null })

      editStore.setState({ documents: { M1: { revision: 2, geometryStale: true } as EditDocument } })
      expect(() => federatedModel(makeEntry({ sceneStatus: undefined }), 0, 'abc')).toThrow(/Refresh the 3D scene/)

      editStore.setState({ documents: { M1: { revision: 2, geometryStale: false } as EditDocument } })
      expect(() => federatedModel(makeEntry({ sceneStatus: { kind: 'updating', revision: 1n } }), 0, 'abc')).toThrow(/Refresh the 3D scene/)
    } finally {
      editStore.setState({ documents: edits })
    }
  })

  it('exports real hard and clearance findings as four-schema-valid BCF 2.1 with engineering-space viewpoints', async () => {
    const wasmBinary = await readFile(new URL('../../../../packages/wasm/dist/slopifc.wasm', import.meta.url))
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(new TextEncoder().encode(coordinationIfc()), { worker: false })
    try {
      await session.prepareSnapshot({ render: { coordinateToOrigin: true } })
      const report = await session.detectClashes(clashOptions(config))
      expect(report.summary).toMatchObject({ hard: 1, clearance: 2, partial: false })
      expect(report.rows.some(row => [row.a, row.b].some(e => e.name === 'Window'))).toBe(false)
      const includeHosts = await session.detectClashes({ ...clashOptions(config), exclusionFlags: config.exclusionFlags & ~1 })
      expect(includeHosts.rows.some(row => row.a.express_id === 104 && row.b.express_id === 106)).toBe(true)
      const entries = reduceStatuses(reduceStatuses(NO_STATUSES, report.rows.map(finding => ({ finding, models: ['M', 'M'] as const })), { kind: 'full' }),
        report.rows.slice(1).map(finding => ({ finding, models: ['M', 'M'] as const })), { kind: 'full' }).entries
      const { bytes, warnings } = await clashArchive(report.summary, [...entries.values()], true)
      expect(warnings).toEqual([])
      await validateClashBcf(bytes)
      const archive = await readBcfArchive(bytes)
      expect(archive.topics).toHaveLength(3)
      expect(archive.topics.map(t => [t.topicStatus, t.labels, t.index]).sort((x, y) => Number(x[2]) - Number(y[2]))).toEqual([['Closed', ['Resolved'], 1], ['Open', ['Active'], 2], ['Open', ['Active'], 3]])
      for (const row of report.rows) {
        const vp = archive.topics.find(t => t.guid === row.clash_id)?.viewpoints?.[0]?.visualization
        expect(vp?.components?.selection?.map(e => e.ifcGuid)).toEqual([row.a.guid, row.b.guid])
        expect(vp?.components?.coloring?.map(e => e.color)).toEqual(['E53935', 'FB8C00'])
        expect(vp?.components?.visibility?.defaultVisibility).toBe(false)
        expect(vp?.clippingPlanes).toHaveLength(6)
        expect(vp?.perspectiveCamera?.position[0]).toBeGreaterThan(499990)
        if (row.kind === 'clearance') expect(vp?.lines).toEqual([{ startPoint: row.witness_a, endPoint: row.witness_b }])
      }
    } finally { session.dispose() }
  })
})
