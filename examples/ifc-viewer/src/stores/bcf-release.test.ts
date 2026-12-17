import { describe, expect, it } from 'vitest'
import { Vector3 } from 'three'
import { writeBcfArchive, type BcfViewpoint } from '@aectooling/slopifc-wasm/bcf'
import { activePlanes, exportPlanes } from '../lib/bcf-viewer'
import { previewScope, scopeView } from '../lib/scope-preview'
import { storeyCutBounds } from '../lib/viewer-spatial'
import type { LoadedIfc } from '../types'
import { clipDrag, clipShown, clipSnapshot, cutShown, hasCut, shownStoreyCut } from './viewer-store'
import '../shell/shell-actions'
import { captureViewpoint, closeTopic, colorSelection, createTopic, openArchive, openTopic, registerReviewScene, restoreViewpoint, useBcfStore } from './bcf-store'
import { uiStore } from './ui-store'
import { viewerStore } from './viewer-store'

const offset = [0, 0, 0] as const
const box = { centerX: 2, centerY: 1, centerZ: -3, sizeX: 4, sizeY: 2, sizeZ: 6, rotationY: 0 }
/** A viewpoint with a six-plane box, restored as `cropBounds`, or one plane, restored as its own. */
const boxView = (): BcfViewpoint => ({ guid: 'box', visualization: { guid: 'box', clippingPlanes: exportPlanes(activePlanes(box, []), offset) } })
const planeView = (): BcfViewpoint => ({ guid: 'plane', visualization: { guid: 'plane', clippingPlanes: [{ location: [0, 1, 0], direction: [0, 1, 0] }] } })
const cut = () => { const { clipping, cropBounds, customClippingPlanes } = viewerStore.getState(); return { clipping, box: !!cropBounds, planes: customClippingPlanes.length } }

/** A viewpoint whose six planes restore as this box. */
const viewOf = (bounds: typeof box): BcfViewpoint => ({ guid: 'storey', visualization: { guid: 'storey', clippingPlanes: exportPlanes(activePlanes(bounds, []), offset) } })

/**
 * One model, `m`, with a storey (#5 at 0 m) and a wall (#10), which lies wholly behind the
 * viewpoint's plane (`planeView`), so the plane hides it. Its storey's plan cut is `storeyBox`.
 */
function workspace() {
  const wall = { key: '10:0', expressID: 10, instanceIndex: 0, geometryIndex: 0, levelExpressID: 5, category: 'IFCWALL', minElevation: 2, maxElevation: 3, minX: -1, maxX: 1, minZ: -4, maxZ: -3 }
  const model = { name: 'm.ifc', dispose() {}, snapshot: {}, rooms: [], grids: [], categories: new Map(), instances: [wall],
    levels: [{ expressID: 5, name: 'Ground', ifcElevation: 0, elevation: 0 }],
    bounds: { minX: -5, maxX: 5, minZ: -5, maxZ: 5, minElevation: 0, maxElevation: 6 } } as unknown as LoadedIfc
  const entry = { id: 'm', model, visible: true, selected: new Set(), hidden: new Set(), isolated: null, selectedLevels: new Set(), selectedGridAxes: new Set() }
  viewerStore.setState({ models: [entry], activeModelId: 'm', model } as never)
  return { level: { modelId: 'm', expressID: 5 }, storeyBox: storeyCutBounds(model, 5)! }
}

function topics(empty = true) {
  if (empty) viewerStore.setState({ models: [], model: null, activeModelId: null } as never)
  viewerStore.setState({ workspaceOffset: [0, 0, 0], clipping: false, cropBounds: null, customClippingPlanes: [], storeyCut: null, tool: 'select' } as never)
  viewerStore.setState({ topicsClipVersion: null })
  useBcfStore.setState({ open: true, topicOpen: false, bcfColoring: new Map() })
  uiStore.setState({ navTab: 'check', checkRoute: 'topics' })
  createTopic('Fire rating')
}

describe('a restored viewpoint is released on every exit from its topic and from Topics', () => {
  for (const [name, view] of [['a box cut', boxView], ['custom planes', planeView]] as const) {
    it(`${name}: Back to the list releases it, and so does leaving Topics`, () => {
      topics()
      restoreViewpoint(view())
      expect(cut()).toEqual(name === 'a box cut' ? { clipping: true, box: true, planes: 0 } : { clipping: true, box: false, planes: 1 })
      // ‹ Topics: the topic's detail closes, and its cut goes.
      closeTopic()
      expect([cut(), hasCut(viewerStore.getState()), useBcfStore.getState().topicOpen]).toEqual([{ clipping: false, box: false, planes: 0 }, false, false])
      // A topic again, its viewpoint, then ‹ Checks: leaving Topics releases it too (rule C).
      createTopic('Second look')
      restoreViewpoint(view())
      expect(cut().clipping).toBe(true)
      uiStore.setState({ checkRoute: null })
      expect([cut(), useBcfStore.getState().topicOpen]).toEqual([{ clipping: false, box: false, planes: 0 }, false])
    })
  }

  for (const [name, view] of [['a box cut', boxView], ['custom planes', planeView]] as const) {
    it(`${name}: removing a model keeps the record, so leaving Topics still releases it`, async () => {
      topics()
      const entry = (id: string) => ({ id, model: { dispose() {}, snapshot: {}, instances: [], levels: [], grids: [], categories: new Map() },
        visible: true, selected: new Set(), hidden: new Set(), isolated: null, selectedLevels: new Set() })
      viewerStore.setState({ models: [entry('a'), entry('b')], activeModelId: 'a' } as never)
      restoreViewpoint(view())
      expect(cut().clipping).toBe(true)
      // A removed model bumps the review reset, and keeps the cut on screen.
      await viewerStore.getState().removeModel('b')
      expect([viewerStore.getState().models.length, cut().clipping, viewerStore.getState().topicsClipVersion !== null]).toEqual([1, true, true])
      uiStore.setState({ checkRoute: null })
      expect(cut()).toEqual({ clipping: false, box: false, planes: 0 })
      viewerStore.setState({ models: [], activeModelId: null })
    })
  }

  /** A Section drag's write: the box grows, or the planes move. */
  const move = () => {
    const { cropBounds, customClippingPlanes } = viewerStore.getState()
    if (cropBounds) viewerStore.getState().setCropBounds({ ...cropBounds, sizeX: cropBounds.sizeX + 1 })
    else viewerStore.setState({ customClippingPlanes: customClippingPlanes.map(plane => plane.clone().translate(new Vector3(0, 1, 0))) })
  }
  for (const [name, view] of [['a box cut', boxView], ['custom planes', planeView]] as const) {
    it(`${name}: a Section drag that Esc puts back is still the restored cut, so leaving Topics releases it`, () => {
      topics()
      restoreViewpoint(view())
      // As the Section drag does: hold the cut at its start, write, then Esc.
      const drag = clipDrag()
      move()
      drag.wrote()
      drag.cancel()
      expect([cut().clipping, viewerStore.getState().topicsClipVersion]).toEqual([true, viewerStore.getState().clipVersion])
      uiStore.setState({ checkRoute: null })
      expect([cut(), viewerStore.getState().storeyCut]).toEqual([{ clipping: false, box: false, planes: 0 }, null])
    })

    it(`${name}: Esc on a drag after Topics released the cut mid-drag puts nothing back`, () => {
      topics()
      restoreViewpoint(view())
      // The handle held, not moved yet: the cut is still Topics'. Ctrl+K to another check releases it.
      const drag = clipDrag()
      uiStore.setState({ checkRoute: null })
      drag.cancel()
      expect(cut()).toEqual({ clipping: false, box: false, planes: 0 })
    })
  }

  it('a cut the user makes again, even equal to the restored one, is theirs: Topics leaves it', () => {
    const { level, storeyBox } = workspace()
    // Cut plan on the storey the viewpoint's box was cut at: an equal box, made by the user.
    topics(false)
    restoreViewpoint(viewOf(storeyBox))
    const same = (bounds: typeof box | null) => !!bounds && (Object.keys(box) as (keyof typeof box)[]).every(key => Math.abs(bounds[key] - storeyBox[key]) < 1e-9)
    expect(same(viewerStore.getState().cropBounds)).toBe(true)
    viewerStore.getState().cutPlan(level)
    expect(same(viewerStore.getState().cropBounds)).toBe(true)
    uiStore.setState({ checkRoute: null })
    expect([cut(), viewerStore.getState().storeyCut]).toEqual([{ clipping: true, box: true, planes: 0 }, level])
    // The box turned off, then Section entered again: the same box object, turned on by the user.
    topics(false)
    restoreViewpoint(boxView())
    viewerStore.getState().clearSection()
    viewerStore.getState().setTool('section')
    expect([viewerStore.getState().tool, cut()]).toEqual(['section', { clipping: true, box: true, planes: 0 }])
    uiStore.setState({ checkRoute: null })
    expect(cut()).toEqual({ clipping: true, box: true, planes: 0 })
    // Reset view clears the cut; one made after it is the user's too.
    topics(false)
    restoreViewpoint(boxView())
    viewerStore.getState().resetView()
    viewerStore.getState().setTool('section')
    uiStore.setState({ checkRoute: null })
    expect(cut()).toEqual({ clipping: true, box: true, planes: 0 })
    // The user's own cut, turned off: it stays for Section to bring back.
    topics(false)
    restoreViewpoint(boxView())
    viewerStore.getState().cutPlan(level)
    viewerStore.getState().clearSection()
    uiStore.setState({ checkRoute: null })
    expect([cut(), same(viewerStore.getState().cropBounds)]).toEqual([{ clipping: false, box: true, planes: 0 }, true])
    // Remove cut on the restored box makes it the user's: Section brings it back, and Remove cut
    // again leaves it for the next Section, after Topics too.
    topics(false)
    restoreViewpoint(boxView())
    const restored = viewerStore.getState().cropBounds
    viewerStore.getState().clearSection()
    viewerStore.getState().setTool('section')
    viewerStore.getState().clearSection()
    uiStore.setState({ checkRoute: null })
    viewerStore.getState().setTool('section')
    expect([cut(), viewerStore.getState().cropBounds === restored]).toEqual([{ clipping: true, box: true, planes: 0 }, true])
    viewerStore.setState({ models: [], model: null, activeModelId: null, tool: 'select', clipping: false, cropBounds: null, storeyCut: null })
  })

  it('a scope preview writes nothing to the cut: it only stops drawing it, and leaving Topics after the undo releases it', () => {
    workspace()
    for (const view of [boxView, planeView]) {
      topics(false)
      restoreViewpoint(view())
      const before = clipSnapshot(viewerStore.getState())
      // As both scope previews (one property, several) do: no cut drawn while showing, then the undo.
      const undo = previewScope('m', { isolated: new Set([10]), hidden: new Set(), selectedLevels: new Set() })
      expect([clipSnapshot(viewerStore.getState()), clipShown(viewerStore.getState())]).toEqual([before, false])
      undo()
      expect([clipSnapshot(viewerStore.getState()), clipShown(viewerStore.getState())]).toEqual([before, true])
      uiStore.setState({ checkRoute: null })
      expect(cut()).toEqual({ clipping: false, box: false, planes: 0 })
    }
    viewerStore.setState({ models: [], model: null, activeModelId: null })
  })

  it('a reveal during a preview really turns the cut off: after the undo the element stays in view, and the cut is still Topics\'', () => {
    workspace()
    topics(false)
    restoreViewpoint(planeView())
    const undo = previewScope('m', { isolated: new Set([10]), hidden: new Set(), selectedLevels: new Set() })
    // Ctrl+K to the wall the plane hides, while the preview shows.
    viewerStore.getState().revealIssue({ modelId: 'm', expressID: 10 })
    undo()
    const state = viewerStore.getState()
    expect([state.clipping, clipShown(state), state.topicsClipVersion]).toEqual([false, false, state.clipVersion])
    uiStore.setState({ checkRoute: null })
    expect(cut()).toEqual({ clipping: false, box: false, planes: 0 })
    viewerStore.setState({ models: [], model: null, activeModelId: null })
  })

  it('a preview undone after its model\'s storey cut went with that model leaves no cut', async () => {
    const { level } = workspace()
    const other = { ...viewerStore.getState().models[0]!, id: 'n', model: { ...viewerStore.getState().models[0]!.model, dispose() {} } }
    viewerStore.setState(state => ({ models: [...state.models, other] }))
    viewerStore.getState().cutPlan(level)
    const undo = previewScope('n', { isolated: new Set([10]), hidden: new Set(), selectedLevels: new Set() })
    await viewerStore.getState().removeModel('m')
    undo()
    expect([cut().clipping, viewerStore.getState().storeyCut, clipShown(viewerStore.getState())]).toEqual([false, null, false])
    viewerStore.setState({ models: [], model: null, activeModelId: null, cropBounds: null })
  })

  it('a cut made during a preview draws at once: Section, Cut plan, a restored viewpoint', () => {
    const { level } = workspace()
    const preview = () => previewScope('m', { isolated: new Set([10]), hidden: new Set(), selectedLevels: new Set() })
    // Section over no cut: a new box, drawn.
    topics(false)
    let undo = preview()
    viewerStore.getState().setTool('section')
    expect([viewerStore.getState().tool, hasCut(viewerStore.getState()), clipShown(viewerStore.getState())]).toEqual(['section', true, true])
    undo()
    viewerStore.getState().setTool('select')
    // Cut plan, and a viewpoint's planes, over the cut the preview hides.
    for (const make of [() => viewerStore.getState().cutPlan(level), () => restoreViewpoint(planeView())]) {
      topics(false)
      restoreViewpoint(boxView())
      undo = preview()
      expect(clipShown(viewerStore.getState())).toBe(false)
      make()
      expect(clipShown(viewerStore.getState())).toBe(true)
      undo()
    }
    expect([shownStoreyCut(viewerStore.getState()), cut()]).toEqual([null, { clipping: true, box: false, planes: 1 }])
    uiStore.setState({ checkRoute: null })
    viewerStore.setState({ models: [], model: null, activeModelId: null, tool: 'select', clipping: false, cropBounds: null, storeyCut: null, customClippingPlanes: [] })
  })

  it('a cut a preview hides is out of reach: Section shows no cut to remove, Remove cut keeps it, a capture leaves it out', async () => {
    const { level } = workspace()
    topics(false)
    restoreViewpoint(boxView())
    const hidden = clipSnapshot(viewerStore.getState())
    const undo = previewScope('m', { isolated: new Set([10]), hidden: new Set(), selectedLevels: new Set() })
    // X: Section starts over the hidden cut with nothing drawn; Remove cut leaves the cut as it is.
    viewerStore.getState().setTool('section')
    expect([viewerStore.getState().tool, clipShown(viewerStore.getState()), cutShown(viewerStore.getState())]).toEqual(['section', false, false])
    viewerStore.getState().clearSection()
    expect(clipSnapshot(viewerStore.getState())).toEqual(hidden)
    viewerStore.getState().setTool('select')
    // Capture viewpoint: the view as drawn, so no planes.
    const stop = registerReviewScene({ pose: () => ({ kind: 'perspective', position: [0, 0, 10], direction: [0, 0, -1], up: [0, 1, 0], fieldOfView: 60 }),
      distance: () => 10, snapshot: async () => new Uint8Array([137, 80, 78, 71]) })
    const topicId = useBcfStore.getState().topicId!
    await captureViewpoint(topicId)
    const captured = useBcfStore.getState().archive.topics.find(topic => topic.guid === topicId)!.viewpoints!.at(-1)!
    expect(captured.visualization!.clippingPlanes).toEqual([])
    stop()
    undo()
    expect(clipSnapshot(viewerStore.getState())).toEqual(hidden)
    // A storey's Cut plan, toggled off from the tree during a preview that hides it: it stays.
    viewerStore.getState().cutPlan(level)
    const storey = clipSnapshot(viewerStore.getState())
    const again = previewScope('m', { isolated: new Set([10]), hidden: new Set(), selectedLevels: new Set() })
    viewerStore.getState().cutPlan(null)
    expect(clipSnapshot(viewerStore.getState())).toEqual(storey)
    again()
    uiStore.setState({ checkRoute: null })
    viewerStore.setState({ models: [], model: null, activeModelId: null, clipping: false, cropBounds: null, storeyCut: null })
  })

  it('a preview shows the scope\'s members the user hid, and keeps the user\'s other hides under its isolation', () => {
    workspace()
    const [entry] = viewerStore.getState().models
    const view = scopeView({ ...entry!, hidden: new Set([10, 12]), selectedLevels: new Set([5]) }, [10, 11])
    expect([[...view.isolated], [...view.hidden], [...view.selectedLevels]]).toEqual([[10, 11], [12], []])
    viewerStore.setState({ models: [], model: null, activeModelId: null })
  })

  it('a 3D refresh during a preview that removes nothing leaves the undo whole: isolation, hides and levels come back', () => {
    const { level } = workspace()
    const [entry] = viewerStore.getState().models
    const hidden = new Set([10, 12]), selectedLevels = new Set([level.expressID])
    viewerStore.setState({ models: [{ ...entry!, hidden, selectedLevels }], hidden, selectedLevels } as never)
    const undo = previewScope('m', scopeView(viewerStore.getState().models[0]!, [10, 11]))
    // A geometry edit's refresh lands during the preview, with nothing removed.
    viewerStore.getState().publishScene('m', entry!.model, new Set())
    undo()
    const after = viewerStore.getState().models[0]!
    expect([after.isolated, [...after.hidden], [...after.selectedLevels]]).toEqual([null, [10, 12], [level.expressID]])
    viewerStore.setState({ models: [], model: null, activeModelId: null })
  })

  it('a preview\'s undo leaves what changed since: a wall found through the palette stays shown', () => {
    workspace()
    const [entry] = viewerStore.getState().models
    viewerStore.setState({ models: [{ ...entry!, hidden: new Set([10]) }], hidden: new Set([10]) } as never)
    viewerStore.setState({ ghost: true })
    // As Show in model does for a scope without the wall: the wall's hide stays, under the isolation.
    const undo = previewScope('m', scopeView(viewerStore.getState().models[0]!, [11]))
    viewerStore.getState().revealIssue({ modelId: 'm', expressID: 10 })
    undo()
    const after = viewerStore.getState().models[0]!
    expect([after.hidden.has(10), after.isolated, after.visible, viewerStore.getState().hidden.has(10), viewerStore.getState().ghost]).toEqual([false, null, true, false, true])
    // Ghost turned on during a preview over no Ghost stays on.
    viewerStore.setState({ ghost: false })
    const again = previewScope('m', scopeView(viewerStore.getState().models[0]!, [11]))
    viewerStore.setState({ ghost: true })
    again()
    expect(viewerStore.getState().ghost).toBe(true)
    viewerStore.setState({ models: [], model: null, activeModelId: null, ghost: false })
  })

  it('a preview undone after the cut changed hands leaves it: Topics left, or a cut the user made', () => {
    const { level } = workspace()
    const preview = () => previewScope('m', { isolated: new Set([10]), hidden: new Set(), selectedLevels: new Set() })
    for (const view of [boxView, planeView]) {
      // Topics left during the preview (the palette to another check): its cut goes, and the undo does not bring it back.
      topics(false)
      restoreViewpoint(view())
      let undo = preview()
      uiStore.setState({ checkRoute: null })
      undo()
      expect(cut()).toEqual({ clipping: false, box: false, planes: 0 })
      // A cut the user makes during the preview stays after the undo.
      topics(false)
      restoreViewpoint(view())
      undo = preview()
      viewerStore.getState().cutPlan(level)
      const theirs = viewerStore.getState().cropBounds
      undo()
      expect([cut().clipping, viewerStore.getState().cropBounds === theirs, viewerStore.getState().storeyCut]).toEqual([true, true, level])
    }
    uiStore.setState({ checkRoute: null })
    viewerStore.setState({ models: [], model: null, activeModelId: null, clipping: false, cropBounds: null, storeyCut: null })
  })

  it('a reveal that turns the restored plane off leaves nothing of it: Section entered after Topics shows no old plane', () => {
    workspace()
    topics(false)
    restoreViewpoint(planeView())
    const [plane] = viewerStore.getState().customClippingPlanes
    // The palette finds the wall the plane hides: the reveal turns the cut off, the plane stays dormant.
    viewerStore.getState().revealIssue({ modelId: 'm', expressID: 10 })
    expect([cut().clipping, viewerStore.getState().customClippingPlanes]).toEqual([false, [plane]])
    uiStore.setState({ checkRoute: null })
    viewerStore.getState().setTool('section')
    expect([viewerStore.getState().tool, viewerStore.getState().customClippingPlanes]).toEqual(['section', []])
    // A reveal of a cut the user made since is not Topics': their box stays, turned off.
    viewerStore.getState().setTool('select')
    topics(false)
    restoreViewpoint(boxView())
    viewerStore.getState().setCropBounds({ ...box, centerX: 50 })
    viewerStore.getState().revealIssue({ modelId: 'm', expressID: 10 })
    uiStore.setState({ checkRoute: null })
    expect(cut()).toEqual({ clipping: false, box: true, planes: 0 })
    viewerStore.setState({ models: [], model: null, activeModelId: null, tool: 'select', clipping: false, cropBounds: null })
  })

  it('a replaced workspace leaves Topics nothing: no recorded version, no preview', () => {
    workspace()
    topics(false)
    restoreViewpoint(planeView())
    previewScope('m', { isolated: new Set([10]), hidden: new Set(), selectedLevels: new Set() })
    viewerStore.getState().revealIssue({ modelId: 'm', expressID: 10 })
    viewerStore.getState().disposeSession()
    expect([viewerStore.getState().topicsClipVersion, viewerStore.getState().scopePreview]).toEqual([null, null])
    uiStore.setState({ checkRoute: null })
  })

  it('a replaced workspace never takes a version back: a cut from an earlier one is never the current one', () => {
    const versions: number[] = []
    for (let round = 0; round < 2; round++) {
      workspace()
      viewerStore.getState().disposeSession()
      versions.push(viewerStore.getState().clipVersion)
      viewerStore.getState().cutPlan(workspace().level)
      versions.push(viewerStore.getState().clipVersion)
    }
    expect(new Set(versions).size).toBe(versions.length)
    viewerStore.setState({ models: [], model: null, activeModelId: null, clipping: false, cropBounds: null, storeyCut: null })
  })

  it('opening another topic or importing an archive releases the cut a viewpoint applied', async () => {
    for (const leave of [() => openTopic(useBcfStore.getState().archive.topics[0]!.guid),
      async () => openArchive(new File([(await writeBcfArchive({ version: '2.1', project: { projectId: 'p', extensionSchema: '' }, topics: [], extraEntries: new Map() })).bytes], 'other.bcfzip'))]) {
      topics()
      createTopic('Second')
      restoreViewpoint(boxView())
      expect(cut().box).toBe(true)
      await leave()
      expect(cut()).toEqual({ clipping: false, box: false, planes: 0 })
    }
    expect(useBcfStore.getState().fileName).toBe('other.bcfzip')
    uiStore.setState({ checkRoute: null })
  })

  it('releases only what the restore applied: a cut made since in Section stays, and colours go', () => {
    topics()
    restoreViewpoint(boxView())
    viewerStore.setState({ models: [{ id: 'm', model: {}, selected: new Set([7]) } as never] })
    colorSelection('#8C8C87')
    expect(useBcfStore.getState().bcfColoring.get('m')?.get(7)).toBe('8C8C87')
    // Section moves the box: it is the user's cut now.
    viewerStore.getState().setCropBounds({ ...box, sizeX: 5 })
    uiStore.setState({ checkRoute: null })
    expect([cut(), useBcfStore.getState().bcfColoring.size]).toEqual([{ clipping: true, box: true, planes: 0 }, 0])
    viewerStore.setState({ models: [], clipping: false, cropBounds: null })
  })
})
