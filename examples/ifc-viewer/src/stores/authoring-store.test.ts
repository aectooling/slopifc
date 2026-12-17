import { afterEach, expect, it, vi } from 'vitest'
import type { IfcAuthoringContext, IfcRecognizedWall } from '@aectooling/slopifc-wasm'
import { IfcInvalidArgumentError } from '@aectooling/slopifc-wasm'
import { escStep, sectionDrag } from '../lib/commands'
import { authoringStore as store, detectRoom, ROOM_PAUSE_MS, gesture, hoverWall, recognize, setRoomMode, setTool } from './authoring-store'
import { CLIP_REFUSALS, commitChainWall, eachCommand, JOIN_REFUSALS } from './shell-commands'
import { editStore } from './edit-store'
import { hasCut, viewerStore } from './viewer-store'
import { compareStore } from './compare-store'
import type { LoadedIfc, ViewerModel } from '../types'

const context: IfcAuthoringContext = { revision:0n, containerId:17n, project:1n, modelContext:2n, bodyContext:3n, metresPerUnit:.001,
  world:{origin:[120000,-45000,3500],axes:[[1,0,0],[0,1,0],[0,0,1]]} }
const recognized: IfcRecognizedWall = { revision:0n, storeyId:17n, baseZ:0, startLocal:[0,0], endLocal:[4000,0], length:4000, height:2700,
  thickness:200, xDir:[1,0,0], localOrigin:[0,0,0], openingIds:[], sharedPlacement:false, sharedRepresentation:false }
async function fixture() {
  let revision = 0
  const change = () => ({ revision, touchedIDs:[], geometryChanged:false })
  const mutation = () => { revision++; return Promise.resolve({revision:BigInt(revision), wallId:2n}) }
  const session = {
    enterEditing: async () => ({revision}), inspectEdit:async () => ({revision}), resolveAuthoringContext:vi.fn(async () => context), getLengthUnit: async () => ({symbol:'mm',metresPerUnit:.001}),
    recognizeWall:vi.fn(async () => ({ ...recognized, revision:BigInt(revision) })), recognizeHostedWindow:vi.fn(), createWall:mutation, updateWall:mutation, updateHostedWindow:mutation,
    placeHostedWindow:async () => ({...await mutation(), windowId:4n, openingId:5n}),
    undo:async () => { revision++; return {change:change()} }, redo:async () => { revision++; return {change:change()} },
    getChangeSummary:async () => change(), getEditLedger:async () => ({revision,baselineRevision:0, records:[],rows:[],affectedIDs:[]}),
  }
  const model = {session,dispose:() => {},levels:[{expressID:17,name:'Upper'}],grids:[],instances:[{expressID:2,category:'IFCWALL'}, {expressID:3,category:'IFCCOLUMN'}],
    bounds:{minX:-4,minZ:-4,minElevation:0,maxX:4,maxZ:4,maxElevation:2},sceneStatus:{kind:'current',revision:0n}} as unknown as LoadedIfc
  const entry: ViewerModel = {id:'a',model,visible:true,selected:new Set(),hidden:new Set(),isolated:null,
    selectedGridAxes:new Set(), selectedLevels:new Set()}
  viewerStore.setState({activeModelId:'a',model,models:[entry]})
  await editStore.getState().enter('a')
  return { model, session }
}
afterEach(() => {
  editStore.setState({ editingId:null, documents:{}, busy:'', committing:false })
  viewerStore.setState(viewerStore.getInitialState())
  compareStore.setState({active:false})
  vi.useRealTimers()
})
const esc = () => escStep()?.run()
it('owns tool exclusivity, edit lifetime, and layered Escape', async () => {
  const { model } = await fixture()
  viewerStore.setState({tool:'walk',geometryMode:'rooms',explodeGap:3})
  compareStore.setState({active:true})
  setTool('draw-wall')
  expect(viewerStore.getState()).toMatchObject({tool:'build',geometryMode:'building',explodeGap:0})
  expect(compareStore.getState().active).toBe(false)
  for (const change of [{ tool:'walk' },{ tool:'measure' },{geometryMode:'rooms'},{explodeGap:3}] as const) {
    viewerStore.setState(change)
    expect(store.getState().tool).toBe('select')
    setTool('draw-wall')
  }
  compareStore.setState({active:true}); expect(store.getState().tool).toBe('select')
  setTool('draw-wall')
  model.sceneStatus = {kind:'updating',revision:0n}; viewerStore.getState().publishScene('a',model)
  expect(store.getState().tool).toBe('draw-wall')
  model.sceneStatus = {kind:'stale',revision:0n,reason:'error'}; viewerStore.getState().publishScene('a',model)
  expect(store.getState().tool).toBe('select')
  model.sceneStatus = {kind:'current',revision:0n}; viewerStore.getState().publishScene('a',model)
  setTool('draw-wall'); store.setState({start:[2,3],buffer:'4000'})
  gesture.cancel = () => { gesture.cancel = null }
  // The Esc ladder (spec 3.6): the typed value, then the gesture and the draft, then the tool.
  esc(); expect(store.getState()).toMatchObject({buffer:'',start:[2,3]})
  store.setState({locked:4000})
  esc(); expect(store.getState()).toMatchObject({locked:null,start:[2,3]})
  esc(); expect(store.getState()).toMatchObject({start:null,tool:'draw-wall'}); expect(gesture.cancel).toBeNull()
  esc(); expect(store.getState().tool).toBe('select'); expect(viewerStore.getState().tool).toBe('select')
  // No edit mode: authoring lasts as long as the model's edit document, which closes with the model.
  setTool('place-window'); await viewerStore.getState().removeModel('a')
  expect(store.getState()).toMatchObject({tool:'select',model:null})
  expect(viewerStore.getState().tool).toBe('select')
})
it('keeps a grip drag through unrelated updates, cancels a Section drag in place, and cuts without changing storeys', async () => {
  await fixture()
  // A grip drag under Select is not Build's draft: other store changes leave it running.
  const cancel = vi.fn(() => { gesture.cancel = null })
  gesture.cancel = cancel
  viewerStore.setState({ showGridAxes: false })
  expect(cancel).not.toHaveBeenCalled()
  gesture.cancel = null
  // Section from an exploded view keeps the storeys exploded.
  viewerStore.setState({ explodeGap: 3 })
  viewerStore.getState().setTool('section')
  expect(viewerStore.getState()).toMatchObject({ tool: 'section', clipping: true, explodeGap: 3 })
  // Esc during a box drag puts the box back and stays in Section.
  const restore = vi.fn(() => sectionDrag.set(null))
  const notified = vi.fn()
  const stop = sectionDrag.subscribe(notified)
  sectionDrag.set(restore)
  expect(escStep()?.hint).toBe('Esc cancel')
  esc()
  expect(restore).toHaveBeenCalledOnce()
  // Starting and ending the drag both tell the Esc hint.
  expect(notified).toHaveBeenCalledTimes(2)
  expect(escStep()?.hint).toBe('Esc exit Section')
  stop()
  expect(viewerStore.getState().tool).toBe('section')
  // A viewpoint's planes are a cut too, and Remove cut clears them.
  viewerStore.getState().setTool('select')
  viewerStore.setState({ clipping: true, cropBounds: null, customClippingPlanes: [{ normal: [1, 0, 0], constant: 0 }] as never })
  expect(hasCut(viewerStore.getState())).toBe(true)
  viewerStore.getState().clearSection()
  expect(viewerStore.getState()).toMatchObject({ clipping: false, customClippingPlanes: [] })
  expect(hasCut(viewerStore.getState())).toBe(false)
})
it('leaves Section whenever the cut it shows goes: its storey chip, a viewpoint, Reset view, the last model', async () => {
  await fixture()
  const box = { centerX: 0, centerY: 1, centerZ: 0, sizeX: 2, sizeY: 2, sizeZ: 2, rotationY: 0 }
  const enterOnStoreyCut = () => {
    viewerStore.setState({ clipping: true, cropBounds: box, customClippingPlanes: [], storeyCut: { modelId: 'a', expressID: 17 } })
    viewerStore.getState().setTool('section')
    expect(viewerStore.getState().tool).toBe('section')
  }
  // The Storey chip's ×.
  enterOnStoreyCut()
  viewerStore.getState().cutPlan(null)
  expect(viewerStore.getState()).toMatchObject({ tool: 'select', clipping: false })
  // A write from outside the store (a BCF viewpoint without planes).
  enterOnStoreyCut()
  viewerStore.setState({ clipping: false, storeyCut: null })
  expect(viewerStore.getState().tool).toBe('select')
  // Reset view.
  enterOnStoreyCut()
  viewerStore.getState().resetView()
  expect(viewerStore.getState().tool).toBe('select')
  // Closing the last model.
  enterOnStoreyCut()
  await viewerStore.getState().removeModel('a')
  expect(viewerStore.getState()).toMatchObject({ tool: 'select', model: null })
})

it('deduplicates host queries and skips non-wall hover across revision changes', async () => {
  vi.useFakeTimers()
  const { model,session } = await fixture()
  setTool('place-window')
  hoverWall(3); await vi.advanceTimersByTimeAsync(50)
  expect(session.recognizeWall).toHaveBeenCalledTimes(0)
  for (let i=0;i<50;i++) hoverWall(2)
  await vi.advanceTimersByTimeAsync(50)
  expect(store.getState().host?.wallId).toBe(2)
  await recognize(model,2)
  expect(session.recognizeWall).toHaveBeenCalledTimes(1)
  model.revision = 1
  await recognize(model,2)
  expect(session.recognizeWall).toHaveBeenCalledTimes(2)
})
it('keeps only the latest hover while recognition is in flight', async () => {
  vi.useFakeTimers()
  const { model, session } = await fixture()
  model.instances = [...model.instances, ...Array.from({ length:20 }, (_, i) => ({ ...model.instances[0], expressID:i+10 }))]
  let release!: (wall: IfcRecognizedWall) => void
  session.recognizeWall.mockImplementationOnce(() => new Promise(resolve => { release = resolve }))
  setTool('place-window')
  hoverWall(2); await vi.advanceTimersByTimeAsync(40)
  for (let id=10;id<30;id++) {
    hoverWall(id); await vi.advanceTimersByTimeAsync(40)
  }
  expect(session.recognizeWall).toHaveBeenCalledTimes(1)
  release(recognized); await vi.advanceTimersByTimeAsync(0)
  expect(session.recognizeWall).toHaveBeenCalledTimes(2)
  expect(store.getState().host?.id).toBe(29)
})
it('reveals newly authored products under an isolate', async () => {
  await fixture()
  const v = viewerStore.getState()
  viewerStore.setState({ models:[{ ...v.models[0], isolated:new Set([2]), visible:false }] })
  v.revealAuthored('a',4)
  expect(viewerStore.getState()).toMatchObject({ isolated:new Set([2,4]) })
  expect(viewerStore.getState().models[0].visible).toBe(true)
})
it('publishes one geometry step per operation and toggles both window entities in history', async () => {
  const {model} = await fixture()
  const edit = editStore.getState(), op = () => edit.captureOperation()!
  const doc = () => editStore.getState().documents.a
  const resetStale = () => editStore.setState({documents:{a:{...doc(),geometryStale:false}}})
  const actions = [
    () => edit.createWall({storeyId:17,start:[0,0],end:[4000,0],baseZ:0,height:2700,thickness:200,name:'Wall'},op()),
    () => edit.placeHostedWindow({wallId:2,offsetAlongWall:1200,sillHeight:900,width:1200,height:1400,frameWidth:50,frameDepth:100,name:'Window'},17,op()),
    () => edit.updateWall({wallId:2,height:3000},op()), () => edit.updateHostedWindow({windowId:4,width:1500},op()),
  ]
  for (const [i,action] of actions.entries()) {
    resetStale(); expect(await action()).toBe(true)
    expect(doc()).toMatchObject({cursor:i+1,revision:i+1,geometryStale:true})
  }
  for (let i=3;i>=0;i--) {
    resetStale(); expect(await edit.undo()).toBe(true)
    expect(doc()).toMatchObject({cursor:i,geometryStale:true})
    if (i===1) expect(model.unavailableIDs).toEqual(new Set([4,5]))
  }
  for (let i=1;i<=4;i++) {
    resetStale(); expect(await edit.redo()).toBe(true)
    expect(doc()).toMatchObject({cursor:i,geometryStale:true})
  }
  expect(model.unavailableIDs?.size).toBe(0)
})

it('skips both recognition calls when selecting a column', async () => {
  const { session } = await fixture()
  viewerStore.getState().select(3)
  expect(viewerStore.getState().primarySelection?.expressID).toBe(3)
  expect(store.getState().selected).toBeNull()
  expect(session.recognizeWall).not.toHaveBeenCalled()
  expect(session.recognizeHostedWindow).not.toHaveBeenCalled()
})

it('retains the selected inspector and active workplane while refreshing the same storey', async () => {
  const { model,session } = await fixture()
  const viewer = viewerStore.getState()
  viewer.select(2)
  const initial = await recognize(model,2)
  expect(initial).toBeDefined()
  expect(store.getState().selected).toBe(initial)
  const plane = store.getState().plane
  expect(plane).toBe(initial?.plane)
  model.revision = 1
  model.sceneStatus = {kind:'updating',revision:0n}
  viewer.publishScene('a',model)
  expect(store.getState().selected).toBe(initial)
  expect(store.getState().plane).toBe(plane)
  let release!: (c: IfcAuthoringContext) => void
  session.resolveAuthoringContext.mockImplementationOnce(() => new Promise(resolve => { release = resolve }))
  session.recognizeWall.mockResolvedValueOnce({ ...recognized, revision:1n })
  model.sceneStatus = {kind:'current',revision:1n}
  viewer.publishScene('a',model)
  expect(store.getState().selected).toBe(initial)
  expect(store.getState().plane).toBe(plane)
  release({ ...context, revision:1n })
  const refreshed = await recognize(model,2)
  expect(store.getState().selected).toBe(refreshed)
  expect(store.getState().selected?.wall.revision).toBe(1n)
  expect(store.getState().plane).toBe(refreshed?.plane)
  model.sceneStatus = {kind:'updating',revision:1n}
  viewer.publishScene('a',model)
  viewer.select(null)
  expect(store.getState().selected).toBeNull()
})

it('ignores a superseded recognition while the next inspector write awaits acknowledgment', async () => {
  const { model,session } = await fixture()
  const viewer = viewerStore.getState()
  viewer.select(2)
  const selected = await recognize(model,2)
  let reject!: (error: Error) => void
  session.recognizeWall.mockImplementationOnce(() => new Promise((_, fail) => { reject = fail }))
  model.revision = 1
  model.sceneStatus = {kind:'current', revision:1n}
  viewer.publishScene('a',model)
  const oldRead = recognize(model,2)
  editStore.setState({committing:true})
  reject(new Error('stale worker response revision'))
  await expect(oldRead).rejects.toThrow('stale')
  expect(store.getState().selected).toBe(selected)
  model.revision = 2
  model.sceneStatus = {kind:'current', revision:2n}
  session.recognizeWall.mockResolvedValueOnce({ ...recognized, revision:2n })
  editStore.setState({committing:false})
  await recognize(model,2)
  expect(store.getState().selected?.wall.revision).toBe(2n)
})

it('records a wall and its chain joins as one undo step and replays every session step', async () => {
  const { model, session } = await fixture()
  const s = session as typeof session & { joinWalls: ReturnType<typeof vi.fn>; undo: ReturnType<typeof vi.fn>; redo: ReturnType<typeof vi.fn> }
  let refuse = false
  s.joinWalls = vi.fn(async () => {
    if (refuse) throw Object.assign(new IfcInvalidArgumentError('acute'), { code: 'acute_wall_join' })
    return { ...await session.createWall(), connectionId: 9n }
  })
  s.undo = vi.fn(session.undo); s.redo = vi.fn(session.redo)
  const edit = editStore.getState(), doc = () => editStore.getState().documents.a
  const wall = { storeyId:17, start:[0,0] as const, end:[4000,0] as const, baseZ:0, height:2700, thickness:200, name:'Wall' }
  const created: Parameters<typeof commitChainWall>[3] = { id: 0, refused: [] }
  expect(await commitChainWall(edit.captureOperation()!, wall, [7, 8], created)).toBe(true)
  expect(created.id).toBe(2)
  expect(s.joinWalls).toHaveBeenCalledTimes(2)
  expect(s.joinWalls.mock.calls[1][1]).toEqual({ expectedRevision: 2n })
  expect(doc()).toMatchObject({ cursor:1, revision:3 })
  expect(doc().fieldHistory[0].steps).toBe(3)
  expect(await edit.undo()).toBe(true)
  expect(s.undo).toHaveBeenCalledTimes(3)
  expect(doc()).toMatchObject({ cursor:0, revision:6 })
  expect(model.unavailableIDs).toEqual(new Set([2]))
  expect(await edit.redo()).toBe(true)
  expect(s.redo).toHaveBeenCalledTimes(3)
  refuse = true
  expect(await commitChainWall(edit.captureOperation()!, wall, [7], created)).toBe(true)
  expect(doc().fieldHistory[1].steps).toBeUndefined()
  expect(created.refused).toEqual([{ id: 7, reason: expect.any(String) }])
})

async function chainStep() {
  const { model, session } = await fixture()
  const s = session as typeof session & { joinWalls: ReturnType<typeof vi.fn>; undo: ReturnType<typeof vi.fn>; redo: ReturnType<typeof vi.fn> }
  s.joinWalls = vi.fn(async () => ({ ...await session.createWall(), connectionId: 9n }))
  const undo = session.undo, redo = session.redo
  s.undo = vi.fn(undo); s.redo = vi.fn(redo)
  const wall = { storeyId:17, start:[0,0] as const, end:[4000,0] as const, baseZ:0, height:2700, thickness:200, name:'Wall' }
  expect(await commitChainWall(editStore.getState().captureOperation()!, wall, [7, 8], { id: 0, refused: [] })).toBe(true)
  const failSecond = (fn: ReturnType<typeof vi.fn>, real: typeof undo) => {
    let calls = 0
    fn.mockImplementation(async () => { if (++calls === 2) throw new Error('worker lost'); return real() })
  }
  return { model, s, undo, redo, failSecond, doc: () => editStore.getState().documents.a }
}

it('rolls back a multi-command undo when a later session undo fails', async () => {
  const { s, undo, failSecond, doc } = await chainStep()
  expect(doc()).toMatchObject({ cursor:1, revision:3 })
  failSecond(s.undo, undo); s.redo.mockClear()
  expect(await editStore.getState().undo()).toBe(false)
  expect(s.undo).toHaveBeenCalledTimes(2)
  expect(s.redo).toHaveBeenCalledTimes(1)
  // Session revisions only advance: one undo and one compensating redo landed.
  expect(doc()).toMatchObject({ cursor:1, revision:5 })
  expect(doc().fieldHistory).toHaveLength(1)
  expect(doc().fieldHistory[0].steps).toBe(3)
  expect(editStore.getState().error).toContain('rolled back')
})

it('rolls back a multi-command redo when a later session redo fails', async () => {
  const { s, redo, failSecond, doc } = await chainStep()
  expect(await editStore.getState().undo()).toBe(true)
  expect(doc()).toMatchObject({ cursor:0, revision:6 })
  failSecond(s.redo, redo); s.undo.mockClear()
  expect(await editStore.getState().redo()).toBe(false)
  expect(s.redo).toHaveBeenCalledTimes(2)
  expect(s.undo).toHaveBeenCalledTimes(1)
  expect(doc()).toMatchObject({ cursor:0, revision:8 })
  expect(doc().fieldHistory[0].steps).toBe(3)
  expect(editStore.getState().error).toContain('rolled back')
})

it('splits the history step when a failed undo cannot be rolled back', async () => {
  const { s, undo, redo, failSecond, doc } = await chainStep()
  failSecond(s.undo, undo)
  s.redo.mockImplementation(async () => { throw new Error('worker lost') })
  expect(await editStore.getState().undo()).toBe(false)
  // One of three commands stays undone: the history shows it as its own step.
  expect(doc().revision).toBe(4)
  expect(doc().fieldHistory.map(entry => entry.steps ?? 1)).toEqual([2, 1])
  expect(doc().cursor).toBe(1)
  expect(editStore.getState().error).toContain('two steps')
  s.undo.mockImplementation(undo); s.redo.mockImplementation(redo); s.undo.mockClear()
  expect(await editStore.getState().undo()).toBe(true)
  expect(s.undo).toHaveBeenCalledTimes(2)
  expect(doc()).toMatchObject({ cursor:0, revision:6 })
})

it('skips only listed per-wall refusals and stops each-wall runs on anything else', async () => {
  const refusal = Object.assign(new IfcInvalidArgumentError('below'), { code: 'wall_below_roof' })
  const fatal = (code: string) => Object.assign(new IfcInvalidArgumentError(code), { code })
  const run = (errors: Record<number, unknown>) => eachCommand(10n, [1, 2, 3], CLIP_REFUSALS, async (id, revision) => {
    if (errors[id]) throw errors[id]
    return { revision: BigInt(revision) + 1n }
  })
  expect(await run({ 1: refusal })).toMatchObject({ steps: 2, last: { revision: 12n, id: 3n }, refused: [{ id: 1 }], stopped: undefined })
  for (const code of CLIP_REFUSALS) expect(await run({ 2: fatal(code) })).toMatchObject({ steps: 2, refused: [{ id: 2 }], stopped: undefined })
  for (const code of JOIN_REFUSALS) expect(await eachCommand(10n, [1, 2], JOIN_REFUSALS, async (id, revision) => {
    if (id === 1) throw fatal(code)
    return { revision: BigInt(revision) + 1n }
  })).toMatchObject({ steps: 1, refused: [{ id: 1 }] })
  for (const code of ['out_of_memory', 'closed_model', 'internal_error', 'invalid_state', 'stale_revision', 'resource_limit', 'invalid_argument', 'acute_wall_join']) {
    await expect(run({ 1: fatal(code) })).rejects.toMatchObject({ code })
    expect(await run({ 2: fatal(code) })).toMatchObject({ steps: 1, last: { revision: 11n }, refused: [], stopped: expect.any(String) })
  }
  // Anything that is not a library refusal is a failure, not a skip.
  await expect(run({ 1: new Error('worker lost') })).rejects.toThrow('worker lost')
  expect(await run({ 1: refusal, 2: refusal, 3: refusal })).toMatchObject({ steps: 0, last: undefined, firstRefusal: refusal })
})

it('detects one room at a time, keeps the latest point and reports refusals in the HUD', async () => {
  const { model, session } = await fixture()
  const s = session as typeof session & { detectRoomBoundary: ReturnType<typeof vi.fn> }
  const outline = [[0,0],[4000,0],[4000,3000],[0,3000]]
  let release!: () => void
  s.detectRoomBoundary = vi.fn(async ({ point }: { point: readonly [number, number] }) => {
    if (point[0] < 0) throw Object.assign(new IfcInvalidArgumentError('open'), { code: 'open_room_boundary' })
    await new Promise<void>(resolve => { release = resolve })
    return { revision:0n, storeyId:17n, outline, area:12e6, wallIds:[2n], recommendedHeight:2700 }
  })
  setTool('room')
  expect(store.getState().roomMode).toBe('detect')
  detectRoom([100,100], true); detectRoom([200,200], true); detectRoom([300,300], true)
  expect(s.detectRoomBoundary).toHaveBeenCalledTimes(1)
  release(); await vi.waitFor(() => expect(s.detectRoomBoundary).toHaveBeenCalledTimes(2))
  expect(s.detectRoomBoundary.mock.calls[1][0].point).toEqual([300,300])
  release(); await vi.waitFor(() => expect(store.getState().room?.area).toBe(12e6))
  detectRoom([1000,1000])
  expect(s.detectRoomBoundary).toHaveBeenCalledTimes(2)
  detectRoom([-5,5], true)
  await vi.waitFor(() => expect(store.getState().roomStatus).toBe('Close the room perimeter before selecting its interior.'))
  expect(store.getState().room).toBeNull()
  setRoomMode('sketch'); detectRoom([10,10], true)
  expect(s.detectRoomBoundary).toHaveBeenCalledTimes(3)
  expect(model.revision ?? 0).toBe(0)
})

it('waits for the pointer to pause and drops detections that finish after a reset', async () => {
  const { session } = await fixture()
  const s = session as typeof session & { detectRoomBoundary: ReturnType<typeof vi.fn> }
  let release!: () => void
  s.detectRoomBoundary = vi.fn(async () => {
    await new Promise<void>(resolve => { release = resolve })
    return { revision:0n, storeyId:17n, outline:[[0,0],[4000,0],[4000,3000],[0,3000]], area:12e6, wallIds:[2n], recommendedHeight:2700 }
  })
  setTool('room'); setRoomMode('detect')
  await vi.waitFor(() => expect(store.getState().storey).toBe(17))
  vi.useFakeTimers()
  try {
    detectRoom([100,100]); detectRoom([200,200])
    vi.advanceTimersByTime(ROOM_PAUSE_MS - 1)
    expect(s.detectRoomBoundary).not.toHaveBeenCalled()
    vi.advanceTimersByTime(1)
    expect(s.detectRoomBoundary).toHaveBeenCalledTimes(1)
    expect(s.detectRoomBoundary.mock.calls[0][0].point).toEqual([200,200])
    // Leaving and re-entering the tool while the worker is busy: its answer is stale.
    detectRoom([300,300])
    esc(); setTool('room')
    vi.advanceTimersByTime(ROOM_PAUSE_MS)
    release()
  } finally { vi.useRealTimers() }
  await vi.waitFor(() => expect(s.detectRoomBoundary).toHaveBeenCalledTimes(1))
  await new Promise(resolve => setTimeout(resolve, 0))
  expect(store.getState().room).toBeNull()
  expect(s.detectRoomBoundary).toHaveBeenCalledTimes(1)
})

it('cancels a queued room query when the pointer returns to the preview and ignores rooms the pointer has left', async () => {
  const { session } = await fixture()
  const s = session as typeof session & { detectRoomBoundary: ReturnType<typeof vi.fn> }
  const outline = [[0,0],[4000,0],[4000,3000],[0,3000]]
  let release!: () => void
  s.detectRoomBoundary = vi.fn(async () => {
    await new Promise<void>(resolve => { release = resolve })
    return { revision:0n, storeyId:17n, outline, area:12e6, wallIds:[2n], recommendedHeight:2700 }
  })
  setTool('room'); setRoomMode('detect')
  await vi.waitFor(() => expect(store.getState().storey).toBe(17))
  // The pointer leaves the room before the worker answers: nothing is shown.
  detectRoom([100,100], true)
  vi.useFakeTimers()
  try {
    detectRoom([9000,9000])
    release()
    await vi.waitFor(() => expect(s.detectRoomBoundary).toHaveBeenCalledTimes(1))
    await Promise.resolve(); await Promise.resolve()
    expect(store.getState().room).toBeNull()
    // Back inside: this answer is shown, and the query queued for the outside point is cancelled.
    detectRoom([200,200], true)
    expect(s.detectRoomBoundary).toHaveBeenCalledTimes(2)
    release()
    await vi.waitFor(() => expect(store.getState().room?.area).toBe(12e6))
    detectRoom([9000,9000]); detectRoom([300,300])
    vi.advanceTimersByTime(ROOM_PAUSE_MS * 2)
    expect(s.detectRoomBoundary).toHaveBeenCalledTimes(2)
  } finally { vi.useRealTimers() }
})

it('clears a gable outline and wall chain on Escape and arms pick tools for the selected wall', async () => {
  await fixture()
  setTool('gable-roof')
  store.setState({ points:[[0,0],[1,0],[1,1],[0,1],[0,0]], gableRect:{ origin:[0,0], u:[1,0], v:[0,1], length:1, width:1 } })
  esc()
  expect(store.getState()).toMatchObject({ tool:'gable-roof', points:[], gableRect:null })
  setTool('wall-chain'); store.setState({ start:[1,1], chain:{ firstId:2, firstStart:[0,0], lastId:2 } })
  esc()
  expect(store.getState()).toMatchObject({ start:null, chain:null })
  setTool('join-wall', 2)
  expect(store.getState()).toMatchObject({ tool:'join-wall', pickSource:2 })
  esc()
  expect(store.getState()).toMatchObject({ tool:'select', pickSource:null })
})
