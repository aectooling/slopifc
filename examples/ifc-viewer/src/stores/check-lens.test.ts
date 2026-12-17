import { describe, expect, it, vi } from 'vitest'
import { Plane, Vector3 } from 'three'
import type { IfcClashFinding } from '@aectooling/slopifc-wasm'
import type { ClashEntry } from '../lib/clash-viewer'
import type { CompareSide } from '../lib/compare-run'
import type { LoadedIfc, ViewerLens } from '../types'

// The first comparison returns an empty report; later ones run until cancelled, or until `finish`.
const comparisons = vi.hoisted(() => ({ calls: 0, finish: undefined as undefined | (() => void) }))
const emptyReport = { page: async () => ({ rows: [], next: null, total: 0 }), release: async () => {} }
vi.mock('../lib/compare-run', async original => ({
  ...await original<typeof import('../lib/compare-run')>(),
  sidesProblem: () => undefined,
  ownerOf: () => undefined,
  parseSummary: () => ({}),
  runComparison: (_from: unknown, _to: unknown, _models: unknown, _runtime: unknown, { signal }: { signal: AbortSignal }) => comparisons.calls++
    ? new Promise((resolve, reject) => {
      comparisons.finish = () => resolve(emptyReport)
      signal.addEventListener('abort', () => reject(new DOMException('Aborted', 'AbortError')))
    })
    : Promise.resolve(emptyReport),
}))

const { useBcfStore } = await import('./bcf-store')
const { useClashStore } = await import('./clash-store')
const { compareStore } = await import('./compare-store')
const { editStore } = await import('./edit-store')
const { lensResult, useIdsStore } = await import('./ids-store')
const { viewerStore } = await import('./viewer-store')
const { openCheck, toggleNav, uiStore } = await import('./ui-store')
const { leaveCheck, removeViewChip } = await import('../shell/shell-actions')
const { COMMANDS, runCommand } = await import('../lib/commands')

/** A current run for test `id`, so its focus may colour the scene (`live`). */
const liveRun = (id: string) => ({ runs: { [id]: { report: { rows: [], summary: { partial: false } }, current: true, revisions: {} } as never } })

describe('check lenses follow current results only', () => {
  it('a cancelled compare rerun leaves the Changes lens', async () => {
    const side = { kind: 'file', file: new File([], 'a.ifc') } as unknown as CompareSide
    await compareStore.getState().run({ from: side, to: side })
    await vi.waitFor(() => expect(viewerStore.getState().lens).toBe('changes'))
    const rerun = compareStore.getState().run()
    compareStore.getState().cancel()
    await rerun
    expect(compareStore.getState().phase).toBe('cancelled')
    expect(viewerStore.getState().lens).toBe('authored')
    // The comparison itself stays open, so its panel can rerun.
    expect(compareStore.getState().active).toBe(true)
    compareStore.getState().leave()
  })

  it('a comparison that finishes after Reset view keeps the lens off', async () => {
    const side = { kind: 'file', file: new File([], 'a.ifc') } as unknown as CompareSide
    const run = compareStore.getState().run({ from: side, to: side })
    await vi.waitFor(() => expect(comparisons.finish).toBeDefined())
    viewerStore.getState().resetView()
    comparisons.finish!()
    await run
    await vi.waitFor(() => expect(compareStore.getState().phase).toBe('ready'))
    expect(viewerStore.getState().lens).toBe('authored')
    compareStore.getState().leave()
  })

  it('a comparison turns Changes on although an unrelated model closed while it ran', async () => {
    const entry = (id: string) => ({ id, visible: true, selected: new Set(), hidden: new Set(), isolated: null, selectedGridAxes: new Set(), selectedLevels: new Set(),
      model: { name: `${id}.ifc`, dispose() {}, levels: [], grids: [], instances: [], categories: new Map() } }) as never
    viewerStore.setState({ models: [entry('kept'), entry('other')], activeModelId: 'kept' })
    const side = { kind: 'file', file: new File([], 'a.ifc') } as unknown as CompareSide
    comparisons.finish = undefined
    const run = compareStore.getState().run({ from: side, to: side })
    await vi.waitFor(() => expect(comparisons.finish).toBeDefined())
    await viewerStore.getState().removeModel('other')
    expect(viewerStore.getState().models.map(model => model.id)).toEqual(['kept'])
    comparisons.finish!()
    await run
    await vi.waitFor(() => expect(viewerStore.getState().lens).toBe('changes'))
    compareStore.getState().leave()
    viewerStore.setState({ models: [], activeModelId: null })
  })

  it('an IDS run that finishes after Reset view keeps the lens off', async () => {
    let finish!: (report: unknown) => void
    const report = { failures: [], stop: false, truncated: false, specifications: [], stamp: { revision: '0' } }
    const model = { name: 'm.ifc', dispose() {}, levels: [], grids: [], instances: [], categories: new Map(),
      session: { runIds: () => new Promise(resolve => { finish = resolve }) } } as unknown as LoadedIfc
    viewerStore.setState({ models: [{ id: 'm', model, visible: true, selected: new Set() } as never], activeModelId: 'm', model })
    editStore.setState({ busy: false, documents: { m: { model, revision: 0 } } } as never)
    useIdsStore.getState().open('m')
    // In its drill-in, in view: only Reset view keeps the lens off.
    uiStore.setState({ navTab: 'check', checkRoute: 'ids' })
    const run = useIdsStore.getState().run(new File(['<ids/>'], 'check.ids'))
    await new Promise(resolve => setTimeout(resolve, 0))
    viewerStore.getState().resetView()
    finish(report)
    await run
    expect(useIdsStore.getState().result).toBeDefined()
    expect(viewerStore.getState().lens).toBe('authored')
    useIdsStore.getState().close()
    uiStore.setState({ navTab: null, checkRoute: null })
  })

  it('the IDS lens follows the drill-in only on the way in: from the list, or once after a run that finished out of sight', async () => {
    const report = { failures: [], stop: false, truncated: false, specifications: [], stamp: { revision: '0' }, totalFailures: 0 }
    const finishers: ((value: unknown) => void)[] = []
    const model = { name: 'm.ifc', dispose() {}, levels: [], grids: [], instances: [], categories: new Map(),
      session: { runIds: () => new Promise(resolve => finishers.push(resolve)) } } as unknown as LoadedIfc
    const settle = async (run: Promise<void>) => {
      for (let i = 0; i < 20 && !finishers.length; i++) await new Promise(resolve => setTimeout(resolve, 0))
      while (finishers.length) { finishers.shift()!(report); await new Promise(resolve => setTimeout(resolve, 0)) }
      await run
    }
    const lens = () => viewerStore.getState().lens, setLens = (next: ViewerLens) => viewerStore.getState().setLens(next)
    const ui = (patch: Partial<ReturnType<typeof uiStore.getState>>) => uiStore.setState(patch)
    /** A run from the drill-in that finishes while `away` hides it. */
    const finishAway = async (away: () => void) => {
      ui({ navTab: 'check', checkRoute: 'ids' })
      setLens('authored')
      const run = useIdsStore.getState().run()
      await new Promise(resolve => setTimeout(resolve, 0))
      away()
      await settle(run)
      expect(lens()).toBe('authored')
    }
    viewerStore.setState({ models: [{ id: 'm', model, visible: true, selected: new Set() } as never], activeModelId: 'm', model, lens: 'authored' })
    editStore.setState({ busy: false, documents: { m: { model, revision: 0 } } } as never)
    useIdsStore.getState().open('m')
    // Run from the list: the list stays neutral, and moving into the drill-in shows the results.
    ui({ navTab: 'check', checkRoute: null })
    await settle(useIdsStore.getState().run(new File(['<ids/>'], 'check.ids')))
    expect(lens()).toBe('authored')
    ui({ checkRoute: 'ids' })
    expect(lens()).toBe('ids')

    // Showing the sheet again keeps the user's lens.
    // The Lens IDS chip's ×, then C twice.
    removeViewChip('lens')
    expect(lens()).toBe('authored')
    toggleNav('check')
    toggleNav('check')
    expect(lens()).toBe('authored')
    // View ▸ Material, the Model tab, then back to Check.
    setLens('material')
    ui({ navTab: 'model' })
    ui({ navTab: 'check' })
    expect(lens()).toBe('material')
    // One sheet at a time: the chip's ×, Enter on a failure (the inspector takes the sheet), then C.
    setLens('ids')
    removeViewChip('lens')
    ui({ navTab: null, inspectorOpen: true })
    toggleNav('check')
    expect(lens()).toBe('authored')
    // A comparison on the Changes lens: Changes, Check, Changes keeps its colours.
    setLens('changes')
    ui({ navTab: 'changes' })
    ui({ navTab: 'check' })
    ui({ navTab: 'changes' })
    expect(lens()).toBe('changes')

    // Back mid-run: the list stays neutral.
    ui({ navTab: 'check', checkRoute: 'ids' })
    setLens('authored')
    const backed = useIdsStore.getState().run()
    await new Promise(resolve => setTimeout(resolve, 0))
    leaveCheck()
    await settle(backed)
    expect(lens()).toBe('authored')

    // A run that finished out of sight shows its lens on the way back, once: another tab, or the navigator closed.
    for (const away of [() => ui({ navTab: 'model' }), () => ui({ navTab: null })]) {
      await finishAway(away)
      ui({ navTab: 'check' })
      expect(lens()).toBe('ids')
      removeViewChip('lens')
      toggleNav('check')
      toggleNav('check')
      expect(lens()).toBe('authored')
    }
    // A lens chosen, or Reset view, while the reveal waits: the user's view wins.
    await finishAway(() => ui({ navTab: 'model' }))
    setLens('class')
    ui({ navTab: 'check' })
    expect(lens()).toBe('class')
    await finishAway(() => ui({ navTab: 'model' }))
    viewerStore.getState().resetView()
    ui({ navTab: 'check' })
    expect(lens()).toBe('authored')
    // Review elsewhere (the geometry notice) opens Check on that check: the waiting reveal is not spent on IDS.
    await finishAway(() => ui({ navTab: 'model' }))
    openCheck('geometry')
    expect([uiStore.getState().checkRoute, lens()]).toEqual(['geometry', 'authored'])
    // Stale results do not come back on the way in.
    leaveCheck()
    editStore.setState({ documents: { m: { model, revision: 1 } } } as never)
    expect(useIdsStore.getState().stale).toBe(true)
    ui({ checkRoute: 'ids' })
    expect(lens()).toBe('authored')
    leaveCheck()
    editStore.setState({ documents: { m: { model, revision: 0 } } } as never)
    // In the drill-in, in view, a run's results turn the lens on.
    ui({ checkRoute: 'ids' })
    setLens('authored')
    await settle(useIdsStore.getState().run())
    expect(lens()).toBe('ids')
    useIdsStore.getState().close()
    uiStore.setState({ navTab: null, checkRoute: null, inspectorOpen: false })
  })

  it('IDS results show their lens only when current; a starting or failing run never shows the last report\'s', async () => {
    const report = { failures: [], stop: false, truncated: false, specifications: [], stamp: { revision: '0' }, totalFailures: 0 }
    const finishers: ((value: unknown) => void)[] = []
    const failers: ((error: Error) => void)[] = []
    const model = { name: 'm.ifc', dispose() {}, levels: [], grids: [], instances: [], categories: new Map(),
      session: { runIds: () => new Promise((resolve, reject) => { finishers.push(resolve); failers.push(reject) }) } } as unknown as LoadedIfc
    const tick = () => new Promise(resolve => setTimeout(resolve, 0))
    const started = async () => { for (let i = 0; i < 20 && !finishers.length; i++) await tick() }
    const settle = async (run: Promise<void>) => {
      await started()
      while (finishers.length) { failers.shift(); finishers.shift()!(report); await tick() }
      await run
    }
    const lens = () => viewerStore.getState().lens
    const revision = (value: number) => editStore.setState({ documents: { m: { model, revision: value } } } as never)
    viewerStore.setState({ models: [{ id: 'm', model, visible: true, selected: new Set() } as never], activeModelId: 'm', model, lens: 'authored' })
    revision(0)
    useIdsStore.getState().open('m')
    uiStore.setState({ navTab: 'check', checkRoute: null })
    await settle(useIdsStore.getState().run(new File(['<ids/>'], 'check.ids')))

    // From the list alone: results that finished in view, Back, then IDS from the list again.
    uiStore.setState({ checkRoute: 'ids' })
    viewerStore.getState().setLens('authored')
    await settle(useIdsStore.getState().run())
    expect(lens()).toBe('ids')
    leaveCheck()
    expect(lens()).toBe('authored')
    uiStore.setState({ checkRoute: 'ids' })
    expect(lens()).toBe('ids')
    viewerStore.getState().setLens('authored')

    // An edit while the run is out at the engine: the results arrive stale, so no lens, in view or later.
    const edited = useIdsStore.getState().run()
    await started()
    revision(1)
    await settle(edited)
    expect(useIdsStore.getState().stale).toBe(true)
    expect(lens()).toBe('authored')
    revision(0)
    const hidden = useIdsStore.getState().run()
    await started()
    uiStore.setState({ navTab: 'model' })
    revision(1)
    await settle(hidden)
    revision(0)
    uiStore.setState({ navTab: 'check' })
    expect(lens()).toBe('authored')

    // Reset view during a run out of sight: no reveal waits for the return.
    const reset = useIdsStore.getState().run()
    await started()
    uiStore.setState({ navTab: 'model' })
    viewerStore.getState().resetView()
    await settle(reset)
    uiStore.setState({ navTab: 'check' })
    expect(lens()).toBe('authored')

    // The reveal is spent on entry: stale at entry, then current after an undo, it does not come back.
    const away = useIdsStore.getState().run()
    await started()
    uiStore.setState({ navTab: 'model' })
    await settle(away)
    revision(1)
    uiStore.setState({ navTab: 'check' })
    expect(lens()).toBe('authored')
    revision(0)
    expect(useIdsStore.getState().stale).toBe(false)
    uiStore.setState({ navTab: 'model' })
    uiStore.setState({ navTab: 'check' })
    expect(lens()).toBe('authored')

    // A current report on screen goes dark the moment an edit makes it stale, with the lens still on.
    expect(lens()).toBe('authored')
    leaveCheck()
    uiStore.setState({ checkRoute: 'ids' })
    expect(lens()).toBe('ids')
    expect(lensResult(useIdsStore.getState())).toBeDefined()
    revision(1)
    expect([lens(), lensResult(useIdsStore.getState())]).toEqual(['ids', undefined])
    revision(0)
    // The drill-in's own file input with the lens on: the run drops the report and the lens at once,
    // and an invalid file leaves both off.
    expect(lens()).toBe('ids')
    const replaced = useIdsStore.getState().run(new File(['not ids'], 'broken.ids'))
    expect([lens(), useIdsStore.getState().result]).toEqual(['authored', undefined])
    await started()
    failers.shift()!(new Error('The IDS file is not valid.'))
    finishers.shift()
    await replaced
    expect(useIdsStore.getState()).toMatchObject({ result: undefined, error: 'The IDS file is not valid.' })
    expect(lens()).toBe('authored')
    // Add ▸ IDS file… from the list over a current report (CheckList: the run, then the drill-in):
    // the drill-in never opens onto the old report.
    leaveCheck()
    await settle(useIdsStore.getState().run(new File(['<ids/>'], 'check.ids')))
    const added = useIdsStore.getState().run(new File(['not ids'], 'broken.ids'))
    openCheck('ids')
    expect([lens(), useIdsStore.getState().result]).toEqual(['authored', undefined])
    await started()
    failers.shift()!(new Error('The IDS file is not valid.'))
    finishers.shift()
    await added
    expect(lens()).toBe('authored')
    // An export in progress is not a run: entering with current results still shows them.
    leaveCheck()
    await settle(useIdsStore.getState().run(new File(['<ids/>'], 'check.ids')))
    useIdsStore.setState({ busy: 'Exporting…' })
    uiStore.setState({ checkRoute: 'ids' })
    expect(lens()).toBe('ids')
    useIdsStore.setState({ busy: '' })
    // Entering while a run is pending (Run all from the list) waits for it, too.
    leaveCheck()
    expect(lens()).toBe('authored')
    await settle(useIdsStore.getState().run(new File(['<ids/>'], 'check.ids')))
    expect(lens()).toBe('authored')
    const rerun = useIdsStore.getState().run()
    uiStore.setState({ checkRoute: 'ids' })
    expect(lens()).toBe('authored')
    await settle(rerun)
    expect(lens()).toBe('ids')
    // A lens chosen during a run, in view or out of sight: the run's completion keeps it.
    const chosen = useIdsStore.getState().run()
    await started()
    viewerStore.getState().setLens('class')
    await settle(chosen)
    expect(lens()).toBe('class')
    const chosenAway = useIdsStore.getState().run()
    await started()
    uiStore.setState({ navTab: 'model' })
    viewerStore.getState().setLens('material')
    await settle(chosenAway)
    uiStore.setState({ navTab: 'check' })
    expect(lens()).toBe('material')
    useIdsStore.getState().close()
    uiStore.setState({ navTab: null, checkRoute: null })
  })

  it('every clash focus ends the explode, so each clash frames where it is built', () => {
    const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const finding = (clash_id: string): IfcClashFinding => ({ a: element, b: { ...element, express_id: 4 }, clash_id, kind: 'hard',
      clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.1,
      clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [0, 0, 0] })
    const entry = (key: string): ClashEntry => ({ key, status: 'new', finding: finding(key), models: ['m', 'm'], marker: 1 })
    useClashStore.setState({ ...liveRun(useClashStore.getState().testId), stale: false })
    const clash = useClashStore.getState(), viewer = () => viewerStore.getState()
    viewer().setExplodeGap(2)
    clash.select(entry('one'))
    expect([viewer().lens, viewer().explodeGap]).toEqual(['clash', 0])
    viewer().setExplodeGap(2)
    useClashStore.getState().select(entry('two'))
    expect(viewer().explodeGap).toBe(0)
    useClashStore.getState().clearFocus()
    expect(viewer().lens).toBe('authored')
  })

  it('N steps through the list order, wrapping; Ghost others belongs to the clash lens and ends with it', () => {
    const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const finding = (clash_id: string): IfcClashFinding => ({ a: element, b: { ...element, express_id: 4 }, clash_id, kind: 'hard',
      clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.1,
      clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [0, 0, 0] })
    const entries = new Map(['one', 'two', 'three'].map((key, i): [string, ClashEntry] => [key, { key, status: 'new', finding: finding(key), models: ['m', 'm'], marker: i + 1 }]))
    const viewer = () => viewerStore.getState()
    useClashStore.setState({ testId: 't', statuses: { t: { entries, next: 4 } }, order: ['one', 'two', 'three'], stale: false, ...liveRun('t') })
    const focused = () => useClashStore.getState().focus?.entry.key
    useClashStore.getState().step(1)
    expect(focused()).toBe('one')
    useClashStore.getState().step(-1)
    expect(focused()).toBe('three')
    useClashStore.getState().step(1)
    expect(focused()).toBe('one')
    expect(viewer().primarySelection).toBeNull()
    // The result's notice in Properties belongs to its result: a step drops it, and so does Back,
    // though the element it describes (A, #3) stays selected.
    const notice = { modelId: 'm', expressID: 3, text: 'Clash 01: hard 100 mm with Beam #4.', tone: 'fail' as const }
    viewerStore.setState({ primarySelection: { modelId: 'm', expressID: 3 } })
    uiStore.setState({ resultNotice: notice })
    useClashStore.getState().step(1)
    expect([focused(), uiStore.getState().resultNotice, viewer().primarySelection]).toEqual(['two', null, { modelId: 'm', expressID: 3 }])
    uiStore.setState({ resultNotice: notice, checkRoute: 'clash' })
    leaveCheck()
    expect([focused(), uiStore.getState().resultNotice, viewer().primarySelection]).toEqual([undefined, null, { modelId: 'm', expressID: 3 }])
    viewerStore.setState({ primarySelection: null })
    useClashStore.setState({ order: ['one', 'two', 'three'] })
    useClashStore.getState().step(1)
    viewer().setGhost(true)
    expect(viewer().ghost).toBe(true)
    useClashStore.getState().clearFocus()
    expect([viewer().lens, viewer().ghost]).toEqual(['authored', false])
    useClashStore.setState({ stale: true })
    useClashStore.getState().step(1)
    expect(focused()).toBeUndefined()
    useClashStore.setState({ testId: '', statuses: {}, order: [], stale: false })
  })

  it('Back to the list drops the check\'s focus, markers, order and lens; closing the sheet keeps them', () => {
    const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const finding: IfcClashFinding = { a: element, b: { ...element, express_id: 4 }, clash_id: 'one', kind: 'hard',
      clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.1,
      clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [0, 0, 0] }
    const entry: ClashEntry = { key: 'one', status: 'new', finding, models: ['m', 'm'], marker: 1 }
    const viewer = () => viewerStore.getState(), clash = () => useClashStore.getState()
    viewerStore.setState({ models: [{ id: 'm', model: { dispose() {}, instances: [] }, visible: true, selected: new Set() } as never], activeModelId: 'm' })
    useClashStore.setState({ testId: 't', statuses: { t: { entries: new Map([['one', entry]]), next: 2 } }, order: ['one'], shown: ['one'], stale: false, ...liveRun('t') })
    uiStore.setState({ navTab: 'check', checkRoute: 'clash' })
    clash().select(entry)
    viewer().setGhost(true)
    // Closing the sheet is not Back: the focus and its lens stay.
    uiStore.setState({ navTab: null })
    expect([clash().focus?.entry.key, viewer().lens, viewer().ghost]).toEqual(['one', 'clash', true])
    uiStore.setState({ navTab: 'check' })
    leaveCheck()
    expect(uiStore.getState().checkRoute).toBeNull()
    expect([clash().focus, clash().shown, clash().order, viewer().lens, viewer().ghost]).toEqual([undefined, [], [], 'authored', false])
    // IDS and Geometry drop their own lens on Back, and only their own.
    viewer().setLens('ids')
    uiStore.setState({ checkRoute: 'geometry' })
    leaveCheck()
    expect(viewer().lens).toBe('ids')
    uiStore.setState({ checkRoute: 'ids' })
    leaveCheck()
    expect(viewer().lens).toBe('authored')
    useClashStore.setState({ testId: '', statuses: {}, order: [], shown: [] })
    uiStore.setState({ navTab: null, checkRoute: null })
  })

  it('leaving a check by any route cleans it up: a palette switch from a focused clash to IDS, N there, and Back', () => {
    const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const finding = (clash_id: string): IfcClashFinding => ({ a: element, b: { ...element, express_id: 4 }, clash_id, kind: 'hard',
      clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.1,
      clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [0, 0, 0] })
    const entries = new Map(['one', 'two'].map((key, i): [string, ClashEntry] => [key, { key, status: 'new', finding: finding(key), models: ['m', 'm'], marker: i + 1 }]))
    const viewer = () => viewerStore.getState(), clash = () => useClashStore.getState()
    const run = (id: string) => runCommand(COMMANDS.find(item => item.id === id)!)
    viewerStore.setState({ models: [{ id: 'm', model: { dispose() {}, instances: [] }, visible: true, selected: new Set() } as never], activeModelId: 'm' })
    useClashStore.setState({ active: true, testId: 't', statuses: { t: { entries, next: 3 } }, order: ['one', 'two'], shown: ['one', 'two'], stale: false, ...liveRun('t') })
    uiStore.setState({ navTab: 'check', checkRoute: 'clash' })
    run('result.next')
    expect([clash().focus?.entry.key, viewer().lens, clash().section]).toEqual(['one', 'clash', true])
    viewer().setGhost(true)
    // The palette's IDS check: the clash check is left, so its focus, section, Ghost, markers and lens go.
    run('check.ids')
    expect(uiStore.getState().checkRoute).toBe('ids')
    expect([clash().focus, clash().shown, clash().order, viewer().lens, viewer().ghost]).toEqual([undefined, [], [], 'authored', false])
    // N and Shift+N belong to the open check's results: IDS has none to step, so no hidden clash is focused.
    expect(run('result.next')).toBe(false)
    expect(run('result.previous')).toBe(false)
    expect([clash().focus, viewer().lens]).toEqual([undefined, 'authored'])
    // Back from IDS: a neutral list.
    leaveCheck()
    expect([uiStore.getState().checkRoute, clash().focus, viewer().lens, viewer().ghost]).toEqual([null, undefined, 'authored', false])
    // On the list N does nothing either, even with the clash results still loaded.
    useClashStore.setState({ order: ['one', 'two'] })
    expect(run('result.next')).toBe(false)
    expect(clash().focus).toBeUndefined()
    useIdsStore.getState().close()
    useClashStore.setState({ active: false, testId: '', statuses: {}, order: [], shown: [] })
    uiStore.setState({ navTab: null, checkRoute: null })
  })

  it('N and Shift+N wait while a quick re-check is out: the old order is not live, so no old clash comes back', () => {
    const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const finding = (clash_id: string): IfcClashFinding => ({ a: element, b: { ...element, express_id: 4 }, clash_id, kind: 'hard',
      clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.1,
      clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [0, 0, 0] })
    const entries = new Map(['one', 'two'].map((key, i): [string, ClashEntry] => [key, { key, status: 'new', finding: finding(key), models: ['m', 'm'], marker: i + 1 }]))
    const viewer = () => viewerStore.getState(), clash = () => useClashStore.getState()
    const run = (id: string) => runCommand(COMMANDS.find(item => item.id === id)!)
    const model = { dispose() {}, instances: [] }
    const revision = (value: number) => editStore.setState({ documents: { m: { model, revision: value } } } as never)
    viewerStore.setState({ models: [{ id: 'm', model, visible: true, selected: new Set() } as never], activeModelId: 'm', model: model as never })
    revision(0)
    useClashStore.setState({ active: true, testId: 't', statuses: { t: { entries, next: 3 } }, order: ['one', 'two'], shown: ['one', 'two'], stale: false,
      runs: { t: { report: { rows: [], summary: { partial: false } }, current: true, revisions: { m: 0 } } as never } })
    uiStore.setState({ navTab: 'check', checkRoute: 'clash' })
    run('result.next')
    expect([clash().focus?.entry.key, viewer().lens]).toEqual(['one', 'clash'])
    // An edit to the focused clash: its quick re-check is out, so the results are not live, though not stale.
    revision(1)
    expect([clash().live, clash().stale]).toEqual([false, false])
    // The Clash chip's ×, then N or Shift+N while the reply is held: neither brings a clash back.
    viewer().setLens('authored')
    expect(clash().focus).toBeUndefined()
    expect(run('result.next')).toBe(false)
    expect(run('result.previous')).toBe(false)
    expect([clash().focus, viewer().lens, clash().section]).toEqual([undefined, 'authored', false])
    // The reply lands current: N steps again.
    revision(0)
    expect(clash().live).toBe(true)
    run('result.next')
    expect(clash().focus?.entry.key).toBe('one')
    viewer().setLens('authored')
    useClashStore.setState({ active: false, testId: '', statuses: {}, order: [], shown: [], runs: {} })
    uiStore.setState({ navTab: null, checkRoute: null })
  })

  it('leaving Topics ends what a restored viewpoint applied: its section, its colours and its plane override', () => {
    viewerStore.setState({ models: [], activeModelId: null, customClippingPlanes: [new Plane(new Vector3(0, 0, 1), 0)], clipping: true, cropBounds: null })
    useBcfStore.setState({ open: true, bcfColoring: new Map([['m', new Map([[3, 'FF0000']])]]) })
    for (const leave of [() => leaveCheck(), () => openCheck(null), () => openCheck('clash')]) {
      uiStore.setState({ navTab: 'check', checkRoute: 'topics' })
      // As a viewpoint restore leaves it: its plane on the scene, recorded as Topics'.
      const planes = [new Plane(new Vector3(0, 0, 1), 0)]
      viewerStore.setState({ customClippingPlanes: planes, clipping: true })
      viewerStore.setState(state => ({ topicsClipVersion: state.clipVersion }))
      useBcfStore.setState({ bcfColoring: new Map([['m', new Map([[3, 'FF0000']])]]) })
      leave()
      const view = viewerStore.getState()
      expect([view.customClippingPlanes, view.clipping, useBcfStore.getState().bcfColoring.size]).toEqual([[], false, 0])
    }
    // Leaving keeps the review task itself: its archive stays open for the return.
    expect(useBcfStore.getState().open).toBe(true)
    useBcfStore.setState({ open: false })
    uiStore.setState({ navTab: null, checkRoute: null })
  })

  it('Ghost under a clash focus ends with the focus, even with element A selected by Edit A', () => {
    const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const finding: IfcClashFinding = { a: element, b: { ...element, express_id: 4 }, clash_id: 'one', kind: 'hard',
      clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.1,
      clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [0, 0, 0] }
    const entry: ClashEntry = { key: 'one', status: 'new', finding, models: ['m', 'm'], marker: 1 }
    const viewer = () => viewerStore.getState()
    viewerStore.setState({ models: [{ id: 'm', model: { dispose() {}, instances: [] }, visible: true, selected: new Set() } as never], activeModelId: 'm' })
    useClashStore.setState({ ...liveRun(useClashStore.getState().testId), stale: false })
    for (const end of [() => viewer().setLens('authored'), () => useClashStore.getState().clearFocus()]) {
      useClashStore.getState().select(entry)
      viewerStore.setState({ primarySelection: { modelId: 'm', expressID: 3 } })
      viewer().setGhost(true)
      expect([viewer().lens, viewer().ghost]).toEqual(['clash', true])
      // The Clash chip's ×, or Esc: the selection stays, Ghost does not.
      end()
      expect(useClashStore.getState().focus).toBeUndefined()
      expect([viewer().lens, viewer().ghost, viewer().primarySelection?.expressID]).toEqual(['authored', false, 3])
      viewerStore.setState({ primarySelection: null })
    }
  })

  it('a selection change keeps Ghost others under the Clash lens, which owns it, and ends it under any other', () => {
    const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const finding: IfcClashFinding = { a: element, b: { ...element, express_id: 4 }, clash_id: 'one', kind: 'hard',
      clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.1,
      clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [0, 0, 0] }
    const entry: ClashEntry = { key: 'one', status: 'new', finding, models: ['m', 'm'], marker: 1 }
    const viewer = () => viewerStore.getState()
    const model = { dispose() {}, instances: [], levels: [], grids: [] }
    viewerStore.setState({ models: [{ id: 'm', model, visible: true, selected: new Set([3]), hidden: new Set(), selectedLevels: new Set(), selectedGridAxes: new Set() } as never], activeModelId: 'm' })
    useClashStore.setState({ ...liveRun(useClashStore.getState().testId), stale: false })
    useClashStore.getState().select(entry)
    viewerStore.setState({ primarySelection: { modelId: 'm', expressID: 3 } })
    viewer().setGhost(true)
    const held = () => [viewer().lens, viewer().ghost, useClashStore.getState().focus?.entry.key]
    // From A selected: Ctrl-click A off, another element, a tree group, a reveal, entering a room,
    // Hide, Delete (the scene drops A), and clearing the selection.
    const changes: [string, () => void][] = [
      ['ctrl-click off', () => viewer().select({ modelId: 'm', expressID: 3 }, true)],
      ['another element', () => viewer().select({ modelId: 'm', expressID: 7 })],
      ['a group', () => viewer().selectMany([{ modelId: 'm', expressID: 8 }, { modelId: 'm', expressID: 9 }])],
      ['select and frame', () => viewer().selectAndFocus({ modelId: 'm', expressID: 4 })],
      ['enter a room', () => viewer().selectAndEnterRoom({ modelId: 'm', expressID: 5 })],
      ['hide', () => viewer().hide([{ modelId: 'm', expressID: 3 }])],
      ['delete', () => viewer().publishScene('m', model as never, new Set([3]))],
      ['clear', () => viewer().select(null)],
    ]
    for (const [name, change] of changes) {
      viewer().show([{ modelId: 'm', expressID: 3 }])
      viewer().select({ modelId: 'm', expressID: 3 })
      change()
      expect([name, ...held()]).toEqual([name, 'clash', true, 'one'])
    }
    expect(viewer().primarySelection).toBeNull()
    useClashStore.getState().clearFocus()
    expect([viewer().lens, viewer().ghost]).toEqual(['authored', false])
    // Any other lens: Ghost belongs to the selection, and these end it.
    for (const [name, change] of changes) {
      viewer().show([{ modelId: 'm', expressID: 3 }])
      viewer().select({ modelId: 'm', expressID: 3 })
      viewer().setGhost(true)
      expect(viewer().ghost).toBe(true)
      change()
      expect([name, viewer().lens, viewer().ghost]).toEqual([name, 'authored', false])
    }
  })
})
