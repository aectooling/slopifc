import { describe, expect, it, vi } from 'vitest'
import type { IfcClashFinding } from '@aectooling/slopifc-wasm'
import type { IdsFailure, IdsReportV1 } from '@aectooling/slopifc-wasm/ids'
import { focusResult, liveGeometrySets, noticeFor, resultOrder, shownElements, useResultStore } from '../check/element-results'
import { clashFigure, clashNotice, clashReason } from '../check/clash-text'
import type { ClashEntry } from '../lib/clash-viewer'
import { COMMANDS, escStep, runCommand } from '../lib/commands'
import { leaveCheck } from '../shell/shell-actions'
import type { LoadedIfc } from '../types'
import { useClashStore } from './clash-store'
import { editStore } from './edit-store'
import { useIdsStore } from './ids-store'
import { uiStore } from './ui-store'
import { viewerStore } from './viewer-store'

const run = (id: string) => runCommand(COMMANDS.find(item => item.id === id)!)
const focused = () => useResultStore.getState().focus?.key
const primary = () => viewerStore.getState().primarySelection
const failure = (id: number, spec: number, facet = 0, expected = 'C-02'): IdsFailure => ({ expressId: String(id), globalId: null, entityType: 'IFCCOLUMN', specIndex: spec, specId: '', facetIndex: facet,
  facetKind: 'property', cardinality: 'required', status: 'fail', expected, actual: null })
const spec = (name: string) => ({ specId: '', name, status: 'fail' as const, applicableCount: 2, passedCount: 0, failedCount: 2, unsupportedCount: 0, minOccurs: 0, maxOccurs: 1 })
const report: IdsReportV1 = { version: 1, stamp: { owner: '', revision: '0', storage: '' }, schema: 'IFC4', verdict: 'fail', stop: null, elapsed_ms: 0, consumed_work: 0,
  specifications: [spec('Column reference'), spec('Column name')], failures: [failure(100, 0), failure(100, 0, 1, 'Concrete'), failure(101, 0), failure(102, 1)], totalFailures: 4, truncated: false }
const notice = () => uiStore.getState().resultNotice
const edit = (revision: number, values = {}) => editStore.setState({ documents: { m: { model: viewerStore.getState().model, revision, values } } } as never)
/** The stepper's words for the focus, as ElementStepper shows them. */
const stepper = () => { const focus = useResultStore.getState().focus!; return `${focus.label} · ${noticeFor(focus).short}` }
const applicable = [new Set([100, 101]), new Set([102])]
const issue = (id: number, origin: string) => ({ product_id: String(id), origin, reason: 'unsupported_representation', detail: 'unspecified', source_id: '0', sub_id: '0', occurrences: 1 })

/** One model with three columns, each with geometry, and three geometry issues: one in the model, one clean-up, one a viewer limit. */
function workspace() {
  const instances = [100, 101, 102].map(expressID => ({ expressID, category: 'IFCCOLUMN', levelExpressID: null }))
  const coverage = { issues: [issue(100, 'model'), issue(101, 'tolerance'), issue(102, 'engine')], products: { partial: 3, failed: 0, unsupported: 0 }, truncated: false, detailOverflow: 0 }
  const model = { name: 'm.ifc', dispose() {}, levels: [], grids: [], instances, categories: new Map([['IFCCOLUMN', 3]]), snapshot: {}, coverage,
    session: { runIds: () => new Promise(() => {}) } } as unknown as LoadedIfc
  viewerStore.setState({ models: [{ id: 'm', model, visible: true, selected: new Set(), hidden: new Set(), isolated: null } as never], activeModelId: 'm', model, lens: 'authored', ghost: false, primarySelection: null })
  editStore.setState({ busy: false, documents: { m: { model, revision: 0, values: {} } } } as never)
  return model
}
function reset() {
  useIdsStore.getState().close()
  useResultStore.setState({ focus: null, grouping: 'type', filter: 'check' })
  uiStore.setState({ navTab: null, checkRoute: null, inspectorOpen: false, inspectorShown: false, resultNotice: null })
  viewerStore.setState({ models: [], activeModelId: null, model: null, primarySelection: null, ghost: false, lens: 'authored' })
}

describe('one-element results share the stepper, N and the result rules', () => {
  it('N and Shift+N step the open IDS check while its report is current, in the list\'s order, and only there', () => {
    workspace()
    useIdsStore.setState({ modelId: 'm', source: { name: 'c.ids', xml: '<ids/>' }, result: { report, failing: new Set([100, 101, 102]) }, stale: false, busy: '', error: '' })
    uiStore.setState({ navTab: 'check', checkRoute: null })
    // On the list, N does nothing.
    expect(run('result.next')).toBe(false)
    uiStore.setState({ checkRoute: 'ids' })
    // One result per failing element: #100's two failed facets are one row and one step.
    expect(resultOrder('ids').map(item => item.key)).toEqual(['ids:0:100', 'ids:0:101', 'ids:1:102'])
    run('result.next')
    // A step selects and frames its element; it does not open Properties.
    expect([focused(), primary(), uiStore.getState().inspectorOpen]).toEqual(['ids:0:100', { modelId: 'm', expressID: 100 }, false])
    run('result.previous')
    expect([focused(), primary()?.expressID]).toEqual(['ids:1:102', 102])
    run('result.next')
    expect(focused()).toBe('ids:0:100')
    // An edit makes the report stale: the focus stays on screen, but nothing steps (rule A).
    editStore.setState({ documents: { m: { model: viewerStore.getState().model, revision: 1, values: {} } } } as never)
    expect(useIdsStore.getState().stale).toBe(true)
    expect(run('result.next')).toBe(false)
    expect(focused()).toBe('ids:0:100')
    editStore.setState({ documents: { m: { model: viewerStore.getState().model, revision: 0, values: {} } } } as never)
    // A run in progress has no results to step.
    useIdsStore.setState({ busy: 'Evaluating specifications…' })
    expect(run('result.next')).toBe(false)
    useIdsStore.setState({ busy: '' })
    // Clash is not the open check: its results do not step from IDS.
    expect(run('result.next')).not.toBe(false)
    expect(useClashStore.getState().focus).toBeUndefined()
    // Esc clears the focus first; the element stays selected.
    expect(escStep()?.hint).toBe('Esc clear focus')
    escStep()!.run()
    expect([focused(), primary()?.expressID]).toEqual([undefined, 101])
    reset()
  })

  it('activation opens Properties with the reason, and the notice follows the report: stale, re-running, resolved', () => {
    workspace()
    useIdsStore.setState({ modelId: 'm', source: { name: 'c.ids', xml: '<ids/>' }, result: { report, failing: new Set([100, 101, 102]) }, stale: false, busy: '', error: '' })
    uiStore.setState({ navTab: 'check', checkRoute: 'ids' })
    // Opening Properties reads where focus was, to return it there.
    vi.stubGlobal('document', { activeElement: null })
    vi.stubGlobal('HTMLElement', class {})
    const [first] = resultOrder('ids')
    expect(focusResult(first!.build(), true)).toBe(true)
    expect(uiStore.getState().inspectorOpen).toBe(true)
    // The element's failed facets, joined: a failure, with the red bar.
    expect(notice()).toEqual({ modelId: 'm', expressID: 100, tone: 'fail',
      text: 'Fails "Column reference". Property 1: expected C-02, found nothing; property 2: expected Concrete, found nothing.' })
    // The stepper says the same from the same function: the reason while it fails.
    expect(stepper()).toBe('#100 IfcColumn · Element #100 · property 1: expected C-02, found nothing; property 2: expected Concrete, found nothing')
    // An edit makes the report stale: the focus stays, and the notice makes no failure claim.
    // The edit renames #100: the stepper's name follows it.
    edit(1, { '100:Name': JSON.stringify({ kind: 'string', value: 'Column A' }) })
    expect([focused(), notice()]).toEqual(['ids:0:100', { modelId: 'm', expressID: 100, tone: 'stale',
      text: 'Stale · edited since revision 0. Re-run IDS to check "Column reference" again.' }])
    expect(stepper()).toBe('#100 IfcColumn · Column A · stale')
    // A re-run keeps the focus while it checks again.
    useIdsStore.setState({ result: undefined, stale: false, busy: 'Evaluating specifications…' })
    expect([focused(), notice()?.tone, notice()?.text]).toEqual(['ids:0:100', 'stale', 'Checking "Column reference" again…'])
    // Its report: #100 passes now. Resolved, in ink; the focus stays, and N moves on from it.
    const passed = { ...report, stamp: { ...report.stamp, revision: '1' }, failures: report.failures.filter(item => item.expressId !== '100') }
    useIdsStore.setState({ result: { report: passed, failing: new Set([101, 102]), applicableBySpec: applicable }, busy: '' })
    expect([focused(), notice()]).toEqual(['ids:0:100', { modelId: 'm', expressID: 100, tone: 'note', text: 'Resolved · passes "Column reference" now.' }])
    expect(stepper()).toBe('#100 IfcColumn · Column A · resolved')
    // A truncated report cannot show it passes: no pass is claimed.
    useIdsStore.setState({ result: { report: { ...passed, truncated: true }, failing: new Set([101, 102]), applicableBySpec: applicable } })
    expect([notice()?.tone, notice()?.text, stepper()]).toEqual(['note', 'Not in this report: "Column reference" has no result for this element.', '#100 IfcColumn · Column A · not in this report'])
    // A complete report where the specification no longer applies to it: not a pass either.
    useIdsStore.setState({ result: { report: passed, failing: new Set([101, 102]), applicableBySpec: [new Set([101]), new Set([102])] } })
    expect([notice()?.text, stepper()]).toEqual(['No longer applies: "Column reference" does not check this element now.', '#100 IfcColumn · Column A · no longer applies'])
    useIdsStore.setState({ result: { report: passed, failing: new Set([101, 102]), applicableBySpec: applicable } })
    // Another result's step drops the first one's notice.
    run('result.next')
    expect([focused(), notice()]).toEqual(['ids:0:101', null])
    focusResult(resultOrder('ids')[1]!.build(), true)
    leaveCheck()
    expect([focused(), notice(), primary()?.expressID]).toEqual([undefined, null, 102])
    // A run that ends without a report (cancelled, failed) takes its focus with it.
    uiStore.setState({ checkRoute: 'ids' })
    run('result.next')
    useIdsStore.setState({ result: undefined, busy: 'Evaluating specifications…' })
    expect(focused()).toBe('ids:0:101')
    useIdsStore.setState({ busy: '' })
    expect(focused()).toBeUndefined()
    vi.unstubAllGlobals()
    reset()
  })

  it('focusResult refuses a result that is not current and live, whichever way it is asked', () => {
    workspace()
    useIdsStore.setState({ modelId: 'm', source: { name: 'c.ids', xml: '<ids/>' }, result: { report, failing: new Set([100, 101, 102]) }, stale: false, busy: '', error: '' })
    uiStore.setState({ navTab: 'check', checkRoute: 'ids' })
    const [first, second] = resultOrder('ids').map(ref => ref.build())
    expect(focusResult(first!)).toBe(true)
    // Stale: a row's click, ↑ ↓ (a disabled row's step event) or a direct call all come here and are refused.
    edit(1)
    expect([focusResult(second!), focusResult(second!, true)]).toEqual([false, false])
    expect([focused(), primary()?.expressID, notice()]).toEqual(['ids:0:100', 100, null])
    // Busy, or another check open: refused too.
    edit(0)
    useIdsStore.setState({ busy: 'Evaluating specifications…' })
    expect(focusResult(second!)).toBe(false)
    useIdsStore.setState({ busy: '' })
    uiStore.setState({ checkRoute: 'geometry' })
    expect(focusResult(second!)).toBe(false)
    uiStore.setState({ checkRoute: 'ids' })
    expect([focusResult(second!), focused()]).toEqual([true, 'ids:0:101'])
    reset()
  })

  it('a step keeps Ghost others on, though the selection moves', () => {
    workspace()
    useIdsStore.setState({ modelId: 'm', source: { name: 'c.ids', xml: '<ids/>' }, result: { report, failing: new Set([100, 101, 102]) }, stale: false, busy: '', error: '' })
    uiStore.setState({ navTab: 'check', checkRoute: 'ids' })
    run('result.next')
    viewerStore.getState().setGhost(true)
    run('result.next')
    expect([primary()?.expressID, viewerStore.getState().ghost]).toEqual([101, true])
    // Without a focus, a new selection still ends Ghost under this lens, as before.
    escStep()!.run()
    viewerStore.getState().select({ modelId: 'm', expressID: 102 })
    expect(viewerStore.getState().ghost).toBe(false)
    reset()
  })

  it('geometry issues step in the list\'s grouping and filter: clean-up only is not "to check"', () => {
    workspace()
    uiStore.setState({ navTab: 'check', checkRoute: 'geometry' })
    expect(resultOrder('geometry').map(item => item.expressID)).toEqual([100, 102])
    useResultStore.setState({ filter: 'tolerance' })
    expect(resultOrder('geometry').map(item => item.expressID)).toEqual([101])
    useResultStore.setState({ filter: 'all' })
    run('result.next')
    run('result.next')
    expect([focused(), primary()?.expressID]).toEqual(['geometry:m:101', 101])
    // A hidden model has no results to step.
    viewerStore.setState(state => ({ models: state.models.map(entry => ({ ...entry, visible: false })) }))
    expect(run('result.next')).toBe(false)
    // A focus on a model that is closed goes with it.
    viewerStore.setState({ models: [] })
    expect(focused()).toBeUndefined()
    reset()
  })

  it('a meshless issue whose lookup returns after the list changed is not revealed', async () => {
    const model = workspace()
    // #200 has no mesh: focusing it waits for its identity, held here until the filter has moved on.
    let answer!: (sections: never[]) => void
    Object.assign(model, { coverage: { ...model.coverage!, issues: [...model.coverage!.issues, issue(200, 'model')] },
      properties: () => new Promise<never[]>(resolve => { answer = resolve }) })
    viewerStore.setState(state => ({ models: state.models.map(entry => ({ ...entry })) }))
    const revealIssue = vi.fn(), original = viewerStore.getState().revealIssue
    viewerStore.setState({ revealIssue })
    uiStore.setState({ navTab: 'check', checkRoute: 'geometry' })
    const meshless = resultOrder('geometry').find(item => item.expressID === 200)!
    expect(focusResult(meshless.build())).toBe(true)
    expect(focused()).toBe('geometry:m:200')
    // Clean-up only: #200 is no longer a result of the list, though still the focus.
    useResultStore.setState({ filter: 'tolerance' })
    answer([])
    await new Promise(resolve => setTimeout(resolve, 0))
    expect(revealIssue).not.toHaveBeenCalled()
    // With the filter back, the same lookup reveals it.
    useResultStore.setState({ filter: 'check' })
    expect(focusResult(meshless.build())).toBe(true)
    answer([])
    await new Promise(resolve => setTimeout(resolve, 0))
    expect(revealIssue).toHaveBeenCalledWith({ modelId: 'm', expressID: 200 }, 'IFC element')
    viewerStore.setState({ revealIssue: original })
    reset()
  })

  it('only the latest focus request reveals: a meshless lookup that returns after a step away and back stays quiet', async () => {
    const model = workspace()
    let answers: ((sections: never[]) => void)[] = []
    Object.assign(model, { coverage: { ...model.coverage!, issues: [...model.coverage!.issues, issue(200, 'model')] },
      properties: () => new Promise<never[]>(resolve => { answers.push(resolve) }) })
    viewerStore.setState(state => ({ models: state.models.map(entry => ({ ...entry })) }))
    const revealIssue = vi.fn(), original = viewerStore.getState().revealIssue
    viewerStore.setState({ revealIssue })
    vi.stubGlobal('document', { activeElement: null })
    vi.stubGlobal('HTMLElement', class {})
    uiStore.setState({ navTab: 'check', checkRoute: 'geometry' })
    const order = resultOrder('geometry'), meshless = order.find(item => item.expressID === 200)!, other = order.find(item => item.expressID === 100)!
    // Activated (Properties asked for), then a step away and back, quietly, before the lookup returns.
    focusResult(meshless.build(), true)
    focusResult(other.build())
    focusResult(meshless.build())
    for (const answer of answers) answer([])
    answers = []
    await new Promise(resolve => setTimeout(resolve, 0))
    // #100 revealed at once; #200 once, for the latest request, and quietly: Properties stays closed.
    expect(revealIssue.mock.calls.map(([target]) => target.expressID)).toEqual([100, 200])
    expect(uiStore.getState().inspectorOpen).toBe(false)
    // Activated again, then Esc while its lookup is out: nothing reveals, Properties stays closed.
    revealIssue.mockClear()
    escStep()!.run()
    focusResult(meshless.build(), true)
    expect(escStep()?.hint).toBe('Esc clear focus')
    escStep()!.run()
    expect(focused()).toBeUndefined()
    for (const answer of answers) answer([])
    await new Promise(resolve => setTimeout(resolve, 0))
    expect([revealIssue.mock.calls.length, uiStore.getState().inspectorOpen]).toEqual([0, false])
    vi.unstubAllGlobals()
    viewerStore.setState({ revealIssue: original })
    reset()
  })

  it('a selection does not rebuild an order: only reports, edits, models and the list\'s filter do', () => {
    workspace()
    useIdsStore.setState({ modelId: 'm', source: { name: 'c.ids', xml: '<ids/>' }, result: { report, failing: new Set([100, 101, 102]) }, stale: false, busy: '', error: '' })
    const ids = resultOrder('ids'), geometry = resultOrder('geometry'), sets = liveGeometrySets()
    viewerStore.getState().select({ modelId: 'm', expressID: 101 })
    expect([resultOrder('ids'), resultOrder('geometry'), liveGeometrySets()]).toEqual([ids, geometry, sets])
    expect(resultOrder('ids') === ids && resultOrder('geometry') === geometry && liveGeometrySets() === sets).toBe(true)
    useResultStore.setState({ filter: 'all' })
    expect(resultOrder('geometry') === geometry).toBe(false)
    reset()
  })

  it('a focus past a group\'s first 50 rows still has its row', () => {
    workspace()
    const ids = Array.from({ length: 55 }, (_, i) => 1000 + i)
    const model = viewerStore.getState().model!
    Object.assign(model, { instances: ids.map(expressID => ({ expressID, category: 'IFCCOLUMN', levelExpressID: null })),
      coverage: { ...model.coverage!, issues: ids.map(id => issue(id, 'model')) } })
    viewerStore.setState(state => ({ models: state.models.map(entry => ({ ...entry })) }))
    uiStore.setState({ navTab: 'check', checkRoute: 'geometry' })
    const elements = () => liveGeometrySets()[0]!.groups[0]!.elements
    expect(elements()).toHaveLength(55)
    expect(shownElements('m', elements())).toHaveLength(50)
    for (let i = 0; i < 51; i++) run('result.next')
    expect(focused()).toBe('geometry:m:1050')
    const rows = shownElements('m', elements(), focused())
    expect([rows.length, rows.at(-1)?.id]).toEqual([51, '1050'])
    reset()
  })

  it('the clash notice in Properties follows its clash: a re-check that resolves it rewrites the figure (#540)', () => {
    const element = { model_id: 0, express_id: 3, ifc_class: 'IFCBEAM', name: 'Beam', guid: '', storey: 'L1' }
    const finding: IfcClashFinding = { a: element, b: { ...element, express_id: 4 }, clash_id: 'one', kind: 'hard',
      clash_aabb: [[0, 0, 0], [1, 1, 1]], contact_point: [0, 0, 0], containment: false, penetration_depth_m: 0.2,
      clearance_distance_m: 0, witness_a: [0, 0, 0], witness_b: [0, 0, 0] }
    const entry: ClashEntry = { key: 'one', status: 'new', finding, models: ['m', 'm'], marker: 1 }
    // A current run: the clash is live.
    useClashStore.setState({ focus: { entry } as never, testId: 't', runs: { t: { current: true, revisions: {} } } as never, stale: false })
    expect(useClashStore.getState().live).toBe(true)
    uiStore.setState({ resultNotice: { modelId: 'm', expressID: 3, text: clashReason(entry), tone: 'fail' } })
    expect(uiStore.getState().resultNotice?.text).toMatch(/hard 200 mm/)
    // An edit starts the quick check: the run is not live, so the notice is dashed and claims no failure.
    useClashStore.setState({ stale: true })
    expect(uiStore.getState().resultNotice).toMatchObject({ tone: 'stale', text: 'Clash 01 · stale: the model changed since this run. Run the test again to check it.' })
    expect(clashFigure(entry)).toMatch(/200 mm/)
    // The stepper reads the same: a muted word, not the figure; and no row, step or marker focuses a clash.
    expect([clashNotice(entry, 'a', useClashStore.getState().live).short, useClashStore.getState().select(entry)]).toEqual(['stale', false])
    useClashStore.setState({ statuses: { t: { entries: new Map([[entry.key, entry]]) } } as never, order: [entry.key] })
    useClashStore.getState().step(1)
    expect(useClashStore.getState().focus?.entry).toBe(entry)
    // The quick check's reply: the same clash, now resolved, in a live run.
    const resolved: ClashEntry = { ...entry, status: 'resolved' }
    useClashStore.setState({ focus: { entry: resolved } as never, statuses: { t: { entries: new Map([[entry.key, resolved]]) } } as never, stale: false })
    expect(uiStore.getState().resultNotice?.text).toBe(clashReason(resolved))
    expect(uiStore.getState().resultNotice?.text).toMatch(/· resolved: was 200 mm/)
    // Resolved is not a failure: the notice loses its red bar.
    expect(uiStore.getState().resultNotice?.tone).toBe('note')
    useClashStore.setState({ focus: undefined, testId: '', runs: {}, statuses: {}, order: [] })
    expect(uiStore.getState().resultNotice).toBeNull()
    viewerStore.setState({ lens: 'authored' })
  })
})
