import type { IfcRecognizedDoor, IfcRecognizedWall, IfcRecognizedWindow } from '@aectooling/slopifc-wasm'
import { useStore } from 'zustand'
import { createStore } from 'zustand/vanilla'
import type { LoadedIfc } from '../types'
import { openingRects, storeyFrame, workplaneLayout, type XY } from '../lib/authoring-math'
import { describeEditError } from '../lib/edit-errors'
import { pointInPolygon, type GablePlan, type Rect } from '../lib/m2b-geometry'
import { editStore } from './edit-store'
import { editorQueue } from '../lib/edit-queue'
import { viewerStore } from './viewer-store'
import { compareStore } from './compare-store'

export type PolygonTool = 'slab' | 'void' | 'room' | 'roof'
/** Pick tools act on the selected wall: click a target wall or roof in the viewport. */
export type PickTool = 'join-wall' | 'clip-roof'
export type Tool = 'select' | 'draw-wall' | 'wall-chain' | 'curtain-wall' | 'place-window' | 'place-door' | 'gable-roof' | PolygonTool | PickTool
export const isHosted = (tool: Tool) => tool === 'place-window' || tool === 'place-door'
export const isWall = (tool: Tool) => tool === 'draw-wall' || tool === 'wall-chain'
export const isPick = (tool: Tool): tool is PickTool => tool === 'join-wall' || tool === 'clip-roof'
export function isPolygon(tool: Tool): tool is PolygonTool {
  return tool === 'slab' || tool === 'void' || tool === 'room' || tool === 'roof'
}
/** Tools whose first phase is sketching a closed outline. */
export const isOutline = (tool: Tool): tool is PolygonTool | 'gable-roof' => isPolygon(tool) || tool === 'gable-roof'
export type Dimension = 'length' | 'height' | 'thickness' | 'width' | 'offset' | 'sill'
type Plane = Awaited<ReturnType<typeof readPlane>>
export type Recognition = { id: number; wallId: number; wall: IfcRecognizedWall; window?: IfcRecognizedWindow | IfcRecognizedDoor; plane: Plane; openings: ReturnType<typeof openingRects> }
function memo<T>(map: Map<number, Promise<T>>, id: number, load: () => Promise<T>) {
  let result = map.get(id)
  if (!result) { result = load(); map.set(id, result) }
  return result
}
async function readPlane(model: LoadedIfc, id: number, revision: number) {
  const [context, unit] = await Promise.all([model.session.resolveAuthoringContext(id, { expectedRevision: revision }), model.session.getLengthUnit()])
  const frame = storeyFrame(context, model.workspaceOffset)
  return { revision, frame, unit: unit.symbol, layout: workplaneLayout(frame, model) }
}
type Cache = { revision: number; instances: LoadedIfc['instances']; categories: Map<number, string>; planes: Map<number, Promise<Plane>>; walls: Map<number, Promise<IfcRecognizedWall>>; recognized: Map<number, Promise<Recognition>>; ready: Map<number, Recognition> }
const caches = new WeakMap<LoadedIfc, Cache>()
function cacheFor(model: LoadedIfc) {
  const revision = model.revision ?? 0
  let cache = caches.get(model)
  if (!cache || cache.revision !== revision || cache.instances !== model.instances) {
    const categories = cache?.instances === model.instances ? cache.categories : new Map(model.instances.map(i => [i.expressID, i.category]))
    cache = { revision, instances: model.instances, categories, planes: new Map(), walls: new Map(), recognized: new Map(), ready: new Map() }
    caches.set(model, cache)
  }
  return cache
}
export function planeFor(model: LoadedIfc, storey: number) {
  const cache = cacheFor(model)
  return memo(cache.planes, storey, () => readPlane(model, storey, cache.revision))
}
export function categoryOf(model: LoadedIfc, id: number) { return cacheFor(model).categories.get(id) ?? '' }
/** Whether the tools can try to recognise this element's geometry: walls, windows and doors. */
export function recognisable(model: LoadedIfc, id: number) {
  return /^IFC(WALL|WINDOW|DOOR)/.test(cacheFor(model).categories.get(id) ?? '') && !model.unavailableIDs?.has(id)
}
// The recogniser refusing a shape (not a failed read): the element simply has no parametric geometry.
const UNSUPPORTED = /^(unsupported_|not_a_|non_|mesh_host$|clipped_solid$|mapped_representation$|missing_body$|ambiguous_body$|ambiguous_host$|missing_opening$|invalid_(profile|sweep|placement)$)/
function unsupportedShape(error: unknown) {
  const code = error && typeof error === 'object' && 'code' in error ? error.code : undefined
  return typeof code === 'string' && UNSUPPORTED.test(code)
}
export function recognize(model: LoadedIfc, id: number): Promise<Recognition> | undefined {
  const c = cacheFor(model)
  if (!recognisable(model, id)) return
  const category = c.categories.get(id) ?? ''
  return memo(c.recognized, id, async () => {
    const options = { expectedRevision: c.revision }
    const window = category.startsWith('IFCWINDOW') ? await model.session.recognizeHostedWindow(id, options) : category.startsWith('IFCDOOR') ? await model.session.recognizeHostedDoor(id, options) : undefined
    const wallId = window ? Number(window.wallId) : id
    const wall = await memo(c.walls, wallId, () => model.session.recognizeWall(wallId, options))
    const plane = await planeFor(model, Number(wall.storeyId))
    const result = { id, wallId, wall, window, plane, openings: openingRects(model, wall, plane.frame, window?.openingId) }
    c.ready.set(id, result)
    return result
  })
}

export type ShellSettings = { thickness: number; height: number; eaveZ: number; pitch: number; direction: number; columns: number; rows: number;
    mullionWidth: number; mullionDepth: number; transomHeight: number; panelThickness: number; name: string; longName: string
    gablePitch: number; overhang: number }
/** A boundary found by detectRoomBoundary, tagged with the revision and storey it was read at. */
export type DetectedRoom = { revision: number; storey: number; outline: XY[]; area: number; wallIds: number[]; recommendedHeight: number }
/** The walls drawn so far in one wall chain, so each new segment joins the last and a closing segment joins the first. */
export type Chain = { firstId: number; firstStart: XY; lastId: number }

type State = {
  points: readonly XY[]; slabId: number | null
  shell: ShellSettings
  tool: Tool; model: LoadedIfc | null; storey: number | null; showWorkplane: boolean; snapWorkplane: boolean
  plane: Plane | null; error: string; start: XY | null
  field: Dimension; buffer: string; locked: number | null; defaults: { thickness: number; height: number; width: number; windowHeight: number; sill: number; doorWidth: number; doorHeight: number; doorSill: number }
  /** The selected wall, window or door, when the authoring tools recognise it. */
  selected: Recognition | null
  /** Why it is not: an unsupported shape (no message), or a failed read with its message. */
  unrecognised: { id: number; message?: string } | null
  host: Recognition | null; hoverId: number | null; hostError: string
  roomMode: 'detect' | 'sketch'; room: DetectedRoom | null; roomStatus: string
  chain: Chain | null; gableRect: Rect | null; gablePlan: GablePlan | null; pickSource: number | null
  /** Outcome of the last command that the HUD should keep showing, such as corners left unjoined. */
  notice: string
}
const idle = { start: null, points: [] as XY[], slabId: null, buffer: '', locked: null, host: null, hoverId: null, hostError: '',
  room: null, roomStatus: '', chain: null, gableRect: null, gablePlan: null, pickSource: null, notice: '' }
export const authoringStore = createStore<State>(() => ({
  ...idle, tool: 'select', model: null, storey: null, showWorkplane: true, snapWorkplane: true, plane: null, error: '',
  shell: { thickness: .2, height: 3, eaveZ: 3, pitch: 0, direction: 0, columns: 2, rows: 2, mullionWidth: .08,
    mullionDepth: .1, transomHeight: .08, panelThickness: .02, name: 'Room', longName: '', gablePitch: 35, overhang: .4 },
  roomMode: 'detect',
  field: 'length', defaults: { thickness: .2, height: 2.7, width: 1.2, windowHeight: 1.4, sill: .9, doorWidth: .9, doorHeight: 2.1, doorSill: 0 },
  selected: null, unrecognised: null,
}))
export const useAuthoring = <T,>(select: (s: State) => T) => useStore(authoringStore, select)
export const gesture: { cancel: (() => void) | null } = { cancel: null }
export const hud: { current: HTMLOutputElement | null } = { current: null }
export function readout(text: string) { if (hud.current && hud.current.textContent !== text) hud.current.textContent = text }

let hoverTimer: ReturnType<typeof setTimeout> | undefined
let reading = false
function fetchLatest() {
  clearTimeout(hoverTimer)
  if (reading) return
  const { model, hoverId, tool } = authoringStore.getState()
  if (!model || hoverId === null || !isHosted(tool)) return
  const request = recognize(model, hoverId)
  if (!request) return
  const revision = model.revision
  const current = () => {
    const s = authoringStore.getState()
    return s.tool === tool && s.model === model && model.revision === revision && s.hoverId === hoverId
  }
  reading = true
  void request.then(host => { if (current()) authoringStore.setState({ host }) },
    err => { if (current()) authoringStore.setState({ hostError: describeEditError(err) }) }).finally(() => {
    reading = false
    if (!current()) fetchLatest()
  })
}
export function hoverWall(id: number | null) {
  const s = authoringStore.getState()
  if (!s.model || !isHosted(s.tool)) return
  if (id !== null && (!categoryOf(s.model, id).startsWith('IFCWALL') || s.model.unavailableIDs?.has(id))) id = null
  if (s.hoverId === id) return
  const host = id === null ? null : cacheFor(s.model).ready.get(id) ?? null
  authoringStore.setState({ hoverId: id, host, hostError: '', locked: null })
  clearTimeout(hoverTimer)
  if (!host && id !== null) hoverTimer = setTimeout(fetchLatest, 32)
}
export function setTool(tool: Tool, pickSource: number | null = null) {
  const v = viewerStore.getState()
  if (tool !== 'select') {
    if (!v.activeModelId || editStore.getState().editingId !== v.activeModelId || v.model?.sceneStatus?.kind === 'stale') return
    if (compareStore.getState().active) compareStore.getState().leave()
    // A drawing tool is Build, wherever it was chosen from (a shell inspector too).
    v.setTool('build')
    if (v.geometryMode === 'rooms') v.setGeometryMode('building')
    if (v.explodeGap > 0) v.setExplodeGap(0)
  }
  gesture.cancel?.()
  clearTimeout(hoverTimer)
  resetRoomDetection()
  authoringStore.setState({ ...idle, tool, pickSource, snapWorkplane: tool !== 'draw-wall', field: isHosted(tool) ? 'offset' : 'length' })
  readout('')
}
/**
 * Enters the Build tool, optionally with an element. Entering is an edit
 * intent: it opens the active model's edit document if it has none (there is
 * no edit mode). Leaving Build is choosing another tool; the document stays open.
 */
export function enterBuild(element?: Tool) {
  const viewer = viewerStore.getState()
  const id = viewer.activeModelId
  if (!id) return
  viewer.setTool('build')
  void editorQueue.enqueue(async () => {
    await editStore.getState().enter(id)
    const ready = viewerStore.getState().activeModelId === id && editStore.getState().editingId === id
    // Busy or failed: Build does not stay pressed without a document.
    if (!ready) { if (viewerStore.getState().tool === 'build') viewerStore.getState().setTool('select'); return }
    if (element && viewerStore.getState().tool === 'build') setTool(element)
  })
}
/** The typed value of a dimension: Esc reverts it (ladder step 2). */
export const hasTypedValue = (s: Pick<State, 'buffer' | 'locked'> = authoringStore.getState()) => !!s.buffer || s.locked !== null
/** A gesture or a half-drawn element: Esc cancels it (ladder step 3). */
export const hasDraft = (s: State = authoringStore.getState()) => !!gesture.cancel || !!s.start || s.points.length > 0 || !!s.gableRect || !!s.room
export function revertTypedValue() { authoringStore.setState({ buffer: '', locked: null }) }
export function cancelDraft() {
  gesture.cancel?.()
  resetRoomDetection()
  authoringStore.setState({ start: null, points: [], buffer: '', locked: null, chain: null, gableRect: null, gablePlan: null, room: null, roomStatus: '' })
}

/** History moved: the chain's last wall may be gone, so the next segment starts a new chain. */
export function endChain() {
  const s = authoringStore.getState()
  if (s.tool === 'wall-chain' && (s.chain || s.start)) authoringStore.setState({ chain: null, start: null })
}

// Room detection runs on a pointer pause, one query at a time on the session
// queue. Moves only replace the pending point, a point inside the shown room
// is skipped, and a reset (tool change, Escape, mode switch) drops any result
// still in flight.
export const ROOM_PAUSE_MS = 80
let detecting = false, pendingRoom: XY | null = null, lastRoomKey = '', roomEpoch = 0, roomPointer: XY | null = null
let roomTimer: ReturnType<typeof setTimeout> | undefined
function cancelPendingRoom() {
  pendingRoom = null; lastRoomKey = ''
  clearTimeout(roomTimer); roomTimer = undefined
}
function resetRoomDetection() {
  roomEpoch++; roomPointer = null
  cancelPendingRoom()
}
export function detectRoom(point: XY, now = false) {
  const s = authoringStore.getState()
  if (!s.model || s.storey === null || s.tool !== 'room' || s.roomMode !== 'detect') return
  const revision = s.model.revision ?? 0
  roomPointer = point
  // Back over the shown room: a query queued for a point outside it is no longer wanted.
  if (s.room?.revision === revision && s.room.storey === s.storey && pointInPolygon(point, s.room.outline)) { cancelPendingRoom(); return }
  const key = [revision, s.storey, point[0], point[1]].join('/')
  if (key === lastRoomKey && !now) return
  lastRoomKey = key
  pendingRoom = point
  clearTimeout(roomTimer)
  roomTimer = now ? undefined : setTimeout(() => { roomTimer = undefined; if (!detecting) void nextRoom() }, ROOM_PAUSE_MS)
  if (now && !detecting) void nextRoom()
}
async function nextRoom() {
  const point = pendingRoom, { model, storey } = authoringStore.getState(), epoch = roomEpoch
  pendingRoom = null
  if (!point || !model || storey === null) return
  const revision = model.revision ?? 0
  const current = () => {
    const s = authoringStore.getState()
    return epoch === roomEpoch && s.model === model && s.storey === storey && s.tool === 'room' && s.roomMode === 'detect' && (model.revision ?? 0) === revision
  }
  detecting = true
  try {
    const found = await model.session.detectRoomBoundary({ storeyId: storey, point }, { expectedRevision: revision })
    const outline = found.outline.map(p => [p[0], p[1]] as const)
    // The pointer may have moved on while the worker answered; show only a room it is still inside.
    if (current() && roomPointer && pointInPolygon(roomPointer, outline)) authoringStore.setState({ roomStatus: '', room: { revision, storey, outline,
      area: found.area, wallIds: found.wallIds.map(Number), recommendedHeight: found.recommendedHeight } })
  } catch (error) {
    if (current() && roomPointer?.[0] === point[0] && roomPointer[1] === point[1]) authoringStore.setState({ room: null, roomStatus: describeEditError(error) })
  } finally {
    detecting = false
    if (pendingRoom && roomTimer === undefined) void nextRoom()
  }
}
export function setRoomMode(roomMode: 'detect' | 'sketch') {
  cancelDraft()
  authoringStore.setState({ roomMode })
}
let planeKey = '', selectionKey = '', lastModel: LoadedIfc | null = null
export function chooseStorey(storey: number) {
  if (authoringStore.getState().storey === storey) return
  if (authoringStore.getState().tool === 'void') setTool('select')
  cancelDraft()
  planeKey = ''
  authoringStore.setState({ storey, plane: null })
  sync()
}
function sync() {
  const v = viewerStore.getState(), edit = editStore.getState()
  const entry = v.models.find(e => e.id === edit.editingId && e.id === v.activeModelId && e.visible)
  const model = entry?.model ?? null
  if (model !== lastModel) {
    lastModel = model
    planeKey = ''; selectionKey = ''
    setTool('select')
    const selected = v.primarySelection
    const storey = entry?.selectedLevels.size === 1 ? [...entry.selectedLevels][0] : model?.instances.find(i => selected?.modelId === entry?.id && i.expressID === selected?.expressID)?.levelExpressID
    authoringStore.setState({ model, storey: storey ?? model?.levels[0]?.expressID ?? null, plane: null, selected: null, unrecognised: null, error: '' })
    // Build ends with its model (removed, or another model without a document became active).
    if (!model && v.tool === 'build') v.setTool('select')
  }
  // Another tool replaced Build: drop the drawing tool and its draft. A grip drag under Select is not Build's.
  if (v.tool !== 'build' && authoringStore.getState().tool !== 'select') setTool('select')
  if (!model || !entry) return
  const s = authoringStore.getState()
  const incompatible = compareStore.getState().active || v.geometryMode === 'rooms' || v.explodeGap > 0 || model.sceneStatus?.kind === 'stale'
  if (incompatible && (s.tool !== 'select' || gesture.cancel)) setTool('select')
  const primary = v.primarySelection
  const id = primary?.modelId === entry.id && entry.selected.size === 1 && !v.models.some(e => e !== entry && e.selected.size)
    && !model.unavailableIDs?.has(primary.expressID) ? primary.expressID : null
  // The worker may already be on the next revision before a write is
  // acknowledged. Invalidate pending reads and retain the same form until
  // both the write and its scene refresh have settled.
  const refreshing = model.sceneStatus?.kind === 'updating' || (edit.documents[entry.id]?.geometryStale &&
    model.sceneStatus && model.sceneStatus.revision !== BigInt(model.revision ?? 0))
  if (edit.committing || refreshing || entry.sceneUnavailable) {
    const keep = (edit.committing || model.sceneStatus?.kind !== 'stale') && s.selected?.id === id
    if (s.host || s.hoverId !== null || (s.selected && !keep)) {
      authoringStore.setState({ host: null, hoverId: null, selected: keep ? s.selected : null })
    }
    planeKey = ''; selectionKey = ''
    return
  }
  if (s.storey !== null && !model.levels.some(level => level.expressID === s.storey)) {
    setTool('select')
    authoringStore.setState({ storey: model.levels[0]?.expressID ?? null, plane: null })
    planeKey = ''
    sync()
    return
  }
  if (s.tool === 'void' && s.slabId !== null && model.unavailableIDs?.has(s.slabId)) setTool('select')
  if (s.chain && (model.unavailableIDs?.has(s.chain.firstId) || model.unavailableIDs?.has(s.chain.lastId))) authoringStore.setState({ chain: null, start: null })
  if (s.pickSource !== null && model.unavailableIDs?.has(s.pickSource)) setTool('select')
  const key = [entry.id, model.revision ?? 0, entry.sceneVersion, s.storey].join('/')
  if (key !== planeKey) {
    planeKey = key
    authoringStore.setState({ error: '', hoverId: null, host: null, hostError: '' })
    if (s.storey !== null) void planeFor(model, s.storey).then(plane => {
      if (key === planeKey && model === lastModel) authoringStore.setState({ plane })
    }, error => { if (key === planeKey && model === lastModel) authoringStore.setState({ error: describeEditError(error) }) })
  }
  const sel = [entry.id, model.revision, entry.sceneVersion, id].join('/')
  if (sel !== selectionKey) {
    selectionKey = sel
    const request = id === null ? undefined : recognize(model, id)
    authoringStore.setState({ selected: request && s.selected?.id === id ? s.selected : null, unrecognised: null })
    // A shape the recogniser refuses has no parametric geometry: no error, since
    // no geometry edit was asked for (a rename opens the document and runs this
    // read). A failed read is an error, with Retry.
    void request?.then(selected => {
      if (selectionKey === sel && lastModel === model) authoringStore.setState({ selected })
    }, error => {
      if (selectionKey === sel && lastModel === model && id !== null)
        authoringStore.setState({ selected: null, unrecognised: { id, message: unsupportedShape(error) ? undefined : describeEditError(error) } })
    })
  }
}
/** Reads the selection's geometry again after a failed read. */
export function retryRecognition() {
  if (lastModel) { const c = cacheFor(lastModel); c.recognized.clear(); c.walls.clear() }
  selectionKey = ''
  sync()
}
viewerStore.subscribe(sync)
editStore.subscribe(sync)
compareStore.subscribe(sync)
