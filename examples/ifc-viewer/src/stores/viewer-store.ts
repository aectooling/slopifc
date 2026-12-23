import type { BcfCamera } from '@aectooling/slopifc-wasm/bcf'
import { Box3, type Plane } from 'three'
import { useStore } from 'zustand'
import { createStore } from 'zustand/vanilla'
import { loadIfc, loadNewIfc, sourceByteLength } from '../lib/load-ifc'
import type { IfcBootstrapOptions } from '@aectooling/slopifc-wasm'
import { describeLoadFailure } from '../lib/geometry-coverage'
import { activePlanes } from '../lib/bcf-viewer'
import { isIfcFile } from '../lib/file-open'
import { isOpeningCategory } from '../lib/instance-visibility'
import { issueMarkerInstance } from '../lib/geometry-issues'
import { instancesForExpressID } from '../lib/model-lookup'
import { instanceIntersectsClippingPlanes } from '../lib/material-legend'
import {
  DEFAULT_DISPLAY_MODE,
  saveDisplayMode,
  storedDisplayMode,
  type ViewerDisplayMode,
} from '../lib/display-modes'
import {
  levelVerticalOffsets,
  productVerticalOffsets,
  cropBoundsFromBox,
  cropBoundsFromDatums,
  modelBoundsBox,
  selectionBox,
  storeyCutBounds,
} from '../lib/viewer-spatial'
import {
  DEFAULT_PALETTE_SEED,
  nextPaletteSeed,
  normalizePaletteSeed,
} from '../lib/viewer-semantics'
import type {
  CropBounds,
  ElementRef,
  IfcLoadingState,
  IfcLoadProgress,
  IfcLoadSource,
  IfcOpenMode,
  LoadedIfc,
  ViewerGeometryMode,
  ViewerLens,
  MeasureKind,
  ViewerModel,
  ViewerTool,
  ViewerWorldOffset,
} from '../types'

export const MAX_EXPLODE_GAP = 100
const SAMPLE_FILENAME = 'Mill Studio.ifc'
const PALETTE_STORAGE_KEY = 'slopifc.viewer.paletteSeed'

function storedPaletteSeed(): number {
  if (typeof window === 'undefined') return DEFAULT_PALETTE_SEED
  try {
    const storage = window.localStorage
    if (storage == null) return DEFAULT_PALETTE_SEED
    return normalizePaletteSeed(Number(storage.getItem(PALETTE_STORAGE_KEY)))
  } catch {
    return DEFAULT_PALETTE_SEED
  }
}

function savePaletteSeed(seed: number) {
  if (typeof window === 'undefined') return
  try {
    window.localStorage?.setItem(PALETTE_STORAGE_KEY, String(seed))
  } catch {
    // Viewer preferences are optional when storage is blocked.
  }
}

export type IfcLoader = (
  name: string,
  source: IfcLoadSource,
  onProgress?: (progress: IfcLoadProgress) => void,
  signal?: AbortSignal,
  workspaceOffset?: ViewerWorldOffset,
  onStreamStart?: (model: LoadedIfc) => void,
) => Promise<LoadedIfc>

/** Hide level datum planes by default on city-scale models with dozens of storeys. */
const AUTO_HIDE_LEVEL_DATUMS_THRESHOLD = 32

type QueuedSource = {
  name: string
  source: IfcLoadSource
}

type ActiveViewState = Pick<
  ViewerModel,
  | 'selected'
  | 'hidden'
  | 'isolated'
  | 'selectedGridAxes'
  | 'selectedLevels'
>

export type ViewerStore = ActiveViewState & {
  createIfc: (name: string, request: IfcBootstrapOptions) => Promise<string | undefined>
  publishScene: (id: string, model: LoadedIfc, removed?: ReadonlySet<number>) => void
  /** A new product shows even under an isolate. */
  revealAuthored: (id: string, product: number | number[]) => void
  publishAvailability: (id: string, model: LoadedIfc, ids: readonly number[], available: boolean) => void
  models: ViewerModel[]
  activeModelId: string | null
  /** Compatibility alias for the active model. */
  model: LoadedIfc | null
  primarySelection: ElementRef | null
  loading: IfcLoadingState | null
  queuedLoads: number
  workspaceOffset: ViewerWorldOffset | null
  /** Load failures, one line per file. */
  error: string
  /** Non-fatal notes from loads that succeeded, one line per note. */
  warning: string
  cameraProjection: 'perspective' | 'orthographic'
  cameraPose: BcfCamera | null
  reviewOrbitDistance?: number
  reviewResetToken: number
  /** Moves when the whole view resets: Reset view, a replaced or emptied workspace. A check's lens waits on a result only from the epoch it started in. */
  viewEpoch: number
  applyCameraPose: (pose: BcfCamera, orbitDistance?: number) => void
  clearCameraPose: () => void
  restoreReviewModels: (models: ViewerModel[]) => void
  customClippingPlanes: Plane[]
  clipping: boolean
  cropBounds: CropBounds | null
  showGridAxes: boolean
  showLevelDatums: boolean
  /** The storey gap of the exploded view; 0 is off. */
  explodeGap: number
  /** The one lens colouring the scene (spec 3.7). */
  lens: ViewerLens
  /** Cut plan: the storey whose plan cut is the section, or none. */
  storeyCut: ElementRef | null
  /** Moves with every change to the cut (`CLIP_KEYS`), so Topics can tell its own restored cut from one made since. */
  clipVersion: number
  /**
   * The cut version Topics last wrote: a viewpoint restore, or a reveal that
   * turned off a cut Topics owned. Leaving Topics takes the cut off while the
   * scene is still at it (`releaseViewpoint`); any other write makes the cut
   * the user's.
   */
  topicsClipVersion: number | null
  /**
   * Show in model is showing a scope: the version of the cut it started
   * over, which stays as it is but does not draw (`clipShown`). Any write to
   * the cut since moves the version, so a cut made during the preview draws.
   */
  scopePreview: number | null
  /** Puts back a cut as it was, version included: Esc during a Section drag. */
  restoreClip: (clip: ClipSnapshot) => void
  displayMode: ViewerDisplayMode
  /** Outline may still fall back to Shaded this session: only until the user chooses a display. */
  outlineBudgetArmed: boolean
  /** Outline missed the frame budget and the session fell back to Shaded. */
  outlineFallback: boolean
  /** Ghost others: everything but the selection, or under the Clash lens the focused pair, renders as a veil. */
  ghost: boolean
  issueMarkerToken: number
  refreshIssueMarkers: () => void
  setGhost: (enabled: boolean) => void
  paletteSeed: number
  /** The active tool. Walk replaces orbit navigation; Section shows the box's handles. */
  tool: ViewerTool
  measureKind: MeasureKind
  geometryMode: ViewerGeometryMode
  showOpenings: boolean
  walkPointerLocked: boolean
  fitToken: number
  focusToken: number
  issueRevealToken: number
  roomViewToken: number
  openFile: (file: File) => Promise<void>
  openFiles: (files: readonly File[], mode: IfcOpenMode) => Promise<void>
  openSample: (mode?: IfcOpenMode) => Promise<void>
  openBytes: (name: string, bytes: Uint8Array) => Promise<void>
  openSource: (name: string, source: IfcLoadSource) => Promise<void>
  setActiveModel: (modelId: string) => void
  toggleModelVisibility: (modelId: string) => void
  removeModel: (modelId: string) => Promise<void>
  setDiscardGuard: (guard: (ids: string[]) => Promise<boolean>) => void
  dismissError: () => void
  dismissWarning: () => void
  select: (target: number | ElementRef | null, extend?: boolean) => void
  selectMany: (targets: readonly ElementRef[], extend?: boolean) => void
  selectAndFocus: (target: number | ElementRef) => void
  /** Reveal an issue even if the element was hidden, isolated away or cropped. */
  revealIssue: (target: ElementRef, category?: string) => void
  /** Reveals the targets as `revealIssue` does, then selects and frames them all. */
  revealMany: (targets: readonly ElementRef[]) => void
  selectAndEnterRoom: (target: number | ElementRef) => void
  /** Hides the targets, adding to what is hidden. */
  hide: (targets: readonly ElementRef[]) => void
  show: (targets: readonly ElementRef[]) => void
  /** Shows every hidden element and model. */
  clearHidden: () => void
  /** Shows only the targets; a new isolate replaces the previous one, `null` ends it. */
  isolate: (targets: readonly ElementRef[] | null) => void
  /** Cuts the plan 1.1 m above a storey's level, or removes the cut. */
  cutPlan: (level: ElementRef | null) => void
  setLens: (lens: ViewerLens) => void
  resetView: () => void
  /** Fits the cut to the selected datums, else to the selection (spec A6). */
  fitSection: () => void
  /** The cut back to everything visible. */
  resetSection: () => void
  /** Removes the cut, and leaves the Section tool. */
  clearSection: () => void
  setCropBounds: (bounds: CropBounds) => void
  toggleGridAxis: (axisKey: string) => void
  toggleLevel: (expressID: number) => void
  clearDatumSelection: () => void
  toggleGridAxes: () => void
  toggleLevelDatums: () => void
  setExplodeGap: (gap: number) => void
  setDisplayMode: (mode: ViewerDisplayMode) => void
  fallBackToShaded: () => void
  /** Hides the fallback notice; Shaded stays for this session only. */
  dismissOutlineFallback: () => void
  shufflePalette: () => void
  /** Switches tools. Build is entered through authoring-store's enterBuild, which opens the edit document. */
  setTool: (tool: ViewerTool) => void
  setMeasureKind: (kind: MeasureKind) => void
  setGeometryMode: (mode: ViewerGeometryMode) => void
  toggleOpenings: () => void
  setWalkPointerLocked: (locked: boolean) => void
  requestFit: () => void
  requestFocusSelected: () => void
  disposeSession: () => void
}

const emptyActiveView = (): ActiveViewState => ({
  selected: new Set<number>(),
  hidden: new Set<number>(),
  isolated: null,
  selectedGridAxes: new Set<string>(),
  selectedLevels: new Set<number>(),
})

// Keep the orbit projection as a preference. Walking always uses a perspective lens.
export const activeProjection = (state: ViewerStore) => state.tool === 'walk' ? 'perspective' : state.cameraProjection

// Door classifications and final bounds are available only after streaming ends.
export const canWalk = (state: ViewerStore) => state.models.some(entry => entry.visible)
  && !state.models.some(entry => entry.visible && entry.model.streaming)

const SELECT_TOOL = { tool: 'select' as ViewerTool, walkPointerLocked: false }
/** Camera moves (fit, focus, a viewpoint) leave Walk. */
const leaveWalk = (state: { tool: ViewerTool }) => state.tool === 'walk' ? SELECT_TOOL : {}
/** With nothing visible, there is nothing to walk through or measure. */
const leaveViewTools = (state: { tool: ViewerTool }) => state.tool === 'walk' || state.tool === 'measure' ? SELECT_TOOL : {}

const initialWorkspaceView = () => ({
  clipping: false,
  cropBounds: null,
  customClippingPlanes: [] as Plane[],
  storeyCut: null as ElementRef | null,
  ghost: false,
  showGridAxes: true,
  showLevelDatums: true,
  explodeGap: 0,
  lens: 'authored' as ViewerLens,
  geometryMode: 'building' as ViewerGeometryMode,
  showOpenings: false,
})

// Only the shipped default may fall back; a stored choice, Outline included, is kept.
function initialDisplay() {
  const stored = storedDisplayMode()
  return { displayMode: stored ?? DEFAULT_DISPLAY_MODE, outlineBudgetArmed: stored === null }
}

const initialSessionState = () => ({
  models: [] as ViewerModel[],
  activeModelId: null as string | null,
  model: null as LoadedIfc | null,
  primarySelection: null as ElementRef | null,
  loading: null as IfcLoadingState | null,
  queuedLoads: 0,
  workspaceOffset: null as ViewerWorldOffset | null,
  error: '',
  warning: '',
  ...emptyActiveView(),
  ...initialWorkspaceView(),
  ...initialDisplay(),
  outlineFallback: false,
  ...SELECT_TOOL,
  measureKind: 'floating' as MeasureKind,
  issueMarkerToken: 0,
  paletteSeed: storedPaletteSeed(),
  cameraProjection: 'perspective' as const,
  cameraPose: null,
  reviewResetToken: 0,
  viewEpoch: 0,
  fitToken: 0,
  focusToken: 0,
  issueRevealToken: 0,
  roomViewToken: 0,
  topicsClipVersion: null as number | null,
  scopePreview: null as number | null,
})

const errorMessage = (reason: unknown) => reason instanceof Error ? reason.message : String(reason)
const isAbortError = (reason: unknown) => (
  reason instanceof DOMException && reason.name === 'AbortError'
)

function createViewerModel(id: string, model: LoadedIfc): ViewerModel {
  return {
    id,
    model,
    visible: true,
    ...emptyActiveView(),
  }
}

function activePatch(entry: ViewerModel | undefined): ActiveViewState & {
  activeModelId: string | null
  model: LoadedIfc | null
} {
  if (entry === undefined) {
    return { activeModelId: null, model: null, ...emptyActiveView() }
  }
  return {
    activeModelId: entry.id,
    model: entry.model,
    selected: entry.selected,
    hidden: entry.hidden,
    isolated: entry.isolated,
    selectedGridAxes: entry.selectedGridAxes,
    selectedLevels: entry.selectedLevels,
  }
}

// Project every mirrored field from the same entry whenever models change.
// Some actions also work without an active model, where their legacy root-only
// updates must not reset unrelated fields.
function modelsPatch(
  models: ViewerModel[],
  activeModelId: string | null,
  noActivePatch?: Partial<ActiveViewState>,
) {
  // Isolation needs a target: once no model keeps one, every model shows again.
  if (models.some(entry => entry.isolated) && !models.some(entry => entry.isolated?.size)) {
    models = models.map(entry => entry.isolated ? { ...entry, isolated: null } : entry)
  }
  const active = models.find((entry) => entry.id === activeModelId)
  return {
    models,
    ...(active === undefined && noActivePatch !== undefined ? noActivePatch : activePatch(active)),
  }
}

/**
 * The values that pass, as the same set when all of them do. A refresh that
 * removes nothing keeps each set's identity, which a scope preview's undo
 * compares by.
 */
function kept<T>(values: Set<T>, keep: (value: T) => boolean): Set<T> {
  return [...values].every(keep) ? values : new Set([...values].filter(keep))
}

function sameSet(left: ReadonlySet<number> | null, right: ReadonlySet<number>): boolean {
  return left?.size === right.size && [...right].every((value) => left.has(value))
}

function selectedCount(models: readonly ViewerModel[]): number {
  return models.reduce((sum, entry) => sum + entry.selected.size, 0)
}

function firstSelection(models: readonly ViewerModel[]): ElementRef | null {
  for (let index = models.length - 1; index >= 0; index--) {
    const entry = models[index]
    const expressID = entry?.selected.values().next().value
    if (entry !== undefined && expressID !== undefined) return { modelId: entry.id, expressID }
  }
  return null
}

/** Under the Clash lens Ghost others belongs to the lens, not to the selection (spec 3.7): selection changes keep it. */
const lensGhost = (state: Pick<ViewerStore, 'lens' | 'ghost'>) => state.lens === 'clash' && state.ghost

function clearElementSelectionPatch(state: ViewerStore) {
  const models = state.models.map((entry) => entry.selected.size === 0
    ? entry
    : { ...entry, selected: new Set<number>() })
  return {
    ...modelsPatch(models, state.activeModelId, { selected: new Set<number>() }),
    primarySelection: null,
    ghost: lensGhost(state),
  }
}

/** Element IDs by model. */
function refsByModel(targets: readonly ElementRef[]) {
  const ids = new Map<string, Set<number>>()
  for (const { modelId, expressID } of targets) {
    const set = ids.get(modelId)
    if (set) set.add(expressID)
    else ids.set(modelId, new Set([expressID]))
  }
  return ids
}

/**
 * Makes the targets showable: shows their models, unhides them, ends an
 * isolation that leaves one out, switches geometry to Rooms (with openings
 * shown) when every target is a space or an opening, Building otherwise, and turns
 * off a crop or plan cut that clips a target away. The notice names what
 * changed.
 */
function revealPatch(state: ViewerStore, targets: readonly ElementRef[], category?: string) {
  const byModel = refsByModel(targets)
  const changed = new Set<string>()
  let openings = false, others = 0, clipped = false
  const cropPlanes = state.clipping ? activePlanes(state.cropBounds, state.customClippingPlanes) : []
  const models = state.models.map(item => {
    const ids = byModel.get(item.id)
    if (!ids) return item
    let entry = item
    const model = entry.model
    if (!entry.visible) { entry = { ...entry, visible: true }; changed.add('model visibility') }
    if ([...ids].some(id => entry.hidden.has(id))) { entry = { ...entry, hidden: new Set([...entry.hidden].filter(id => !ids.has(id))) }; changed.add(ids.size > 1 ? 'hidden elements' : 'hidden element') }
    if (entry.isolated && [...ids].some(id => !entry.isolated!.has(id))) { entry = { ...entry, isolated: null }; changed.add('element isolation') }
    // Exploded, a product moves with its storey (`productStoreys`), as its meshes do.
    const offsets = cropPlanes.length && state.explodeGap > 0 ? productVerticalOffsets(model, levelVerticalOffsets(model.levels, state.explodeGap)) : null
    for (const id of ids) {
      const matched = instancesForExpressID(model, id)
      const found = matched.length > 0 ? matched : [issueMarkerInstance(model, id, model.issueAnchors?.get(id) ?? [0, 0, 0], category)]
      const kind = found[0]!.category
      if (isOpeningCategory(kind)) openings = true
      else if (kind !== 'IFCSPACE') others++
      if (cropPlanes.length && !clipped && !found.some(instance => instanceIntersectsClippingPlanes(instance, cropPlanes, offsets?.get(instance.expressID) ?? 0))) clipped = true
    }
    return entry
  })
  // Openings and spaces draw only in Rooms: switch to it when they are all the targets, and back to
  // Building when any other element is one, so a wall found with its opening stays in view. Openings
  // are turned on only in Rooms, where they draw.
  let geometryMode = state.geometryMode, showOpenings = state.showOpenings
  const mode = others ? 'building' : 'rooms'
  if (mode !== geometryMode) { geometryMode = mode; changed.add('geometry mode') }
  if (mode === 'rooms' && openings && !showOpenings) { showOpenings = true; changed.add('opening visibility') }
  const clipping = state.clipping && !clipped
  if (state.clipping && clipped) changed.add(state.storeyCut ? 'plan cut' : 'crop box')
  const what = targets.length === 1 ? `element #${targets[0]!.expressID}` : `${targets.length.toLocaleString()} elements`
  return {
    // Selecting makes the last target's model active, as `selectMany` does.
    ...modelsPatch(models, targets.at(-1)!.modelId),
    clipping, storeyCut: clipping ? state.storeyCut : null, geometryMode, showOpenings,
    warning: changed.size ? `Revealed ${what}: changed ${[...changed].join(', ')}.` : state.warning,
  }
}

/** A cut around the selected datums, else the selection, else `fallback`: the existing cut or everything visible. */
function sectionBounds(state: ViewerStore, fallback: 'keep' | 'all' | 'none', ignoreSelection = false): CropBounds | null {
  if (!state.model) return null
  if (!ignoreSelection) {
    const datums = cropBoundsFromDatums(state.model, state.selectedGridAxes, state.selectedLevels)
    if (datums) return datums
    const selected = new Box3()
    for (const entry of state.models) {
      if (entry.visible && entry.selected.size > 0) selected.union(selectionBox(entry.model, entry.selected))
    }
    if (!selected.isEmpty()) return cropBoundsFromBox(selected)
  }
  if (fallback === 'none') return null
  if (fallback === 'keep' && state.cropBounds) return state.cropBounds
  const all = new Box3()
  for (const entry of state.models) {
    if (entry.visible) all.union(modelBoundsBox(entry.model.bounds))
  }
  return all.isEmpty() ? null : cropBoundsFromBox(all)
}

/** A box cut; it replaces a storey plan cut and viewpoint planes, and leaves the storeys as they are. */
function cutPatch(cropBounds: CropBounds) {
  return { clipping: true, cropBounds, customClippingPlanes: [] as Plane[], storeyCut: null }
}

/** A cut is on: a box, a storey plan cut, or the planes of a BCF viewpoint (drawn or not: `clipShown`). */
export const hasCut = (state: Pick<ViewerStore, 'clipping' | 'cropBounds' | 'customClippingPlanes'>) =>
  state.clipping && (!!state.cropBounds || state.customClippingPlanes.length > 0)

/**
 * The Section tool shows a cut, so it lasts only while there is one: whatever
 * removes the cut (its chip, Reset view, a viewpoint, closing the model) leaves it.
 */
function sectionNeedsCut(state: ViewerStore, patch: Partial<ViewerStore>) {
  const next = { ...state, ...patch }
  return next.tool === 'section' && (!next.model || !hasCut(next)) ? { ...patch, ...SELECT_TOOL } : patch
}

const CLIP_KEYS = ['clipping', 'cropBounds', 'customClippingPlanes', 'storeyCut'] as const
export type ClipSnapshot = Pick<ViewerStore, typeof CLIP_KEYS[number] | 'clipVersion'>
export const clipSnapshot = (state: ViewerStore): ClipSnapshot =>
  ({ clipping: state.clipping, cropBounds: state.cropBounds, customClippingPlanes: state.customClippingPlanes, storeyCut: state.storeyCut, clipVersion: state.clipVersion })
/** Versions come from one counter that never resets, so no two cuts ever share one. */
let clipCounter = 0
/**
 * A Section drag's hold on the cut. Esc (`cancel`) puts back the cut the drag
 * started from, version included, so Topics still knows a restored cut as
 * its own; but only while the scene is still at the drag's last write
 * (`wrote`). A write the drag did not make, such as Topics released through
 * the palette mid-drag, stays.
 */
export function clipDrag() {
  const start = clipSnapshot(viewerStore.getState())
  let version = start.clipVersion
  return {
    wrote: () => { version = viewerStore.getState().clipVersion },
    cancel: () => { if (viewerStore.getState().clipVersion === version) viewerStore.getState().restoreClip(start) },
  }
}
/**
 * Whether the cut draws: clipping is on, and it is not the cut a scope
 * preview started over. Every reader that draws the cut, and every action
 * the user aims at it, reads this; a reveal reads the raw cut, which it turns
 * off even while a preview hides it.
 */
export function clipShown(state: Pick<ViewerStore, 'clipping' | 'clipVersion' | 'scopePreview'>) {
  return state.clipping && state.clipVersion !== state.scopePreview
}
/** A cut is on and draws: the one the Section bar offers to remove. */
export const cutShown = (state: ViewerStore) => hasCut(state) && clipShown(state)
/** The storey plan cut, while it draws. */
export const shownStoreyCut = (state: Pick<ViewerStore, 'clipping' | 'clipVersion' | 'scopePreview' | 'storeyCut'>) => clipShown(state) ? state.storeyCut : null
/** A write that changes the cut gets a new version, unless it sets one (`restoreClip`). Two empty plane lists are the same cut. */
function clipVersioned(state: ViewerStore, patch: Partial<ViewerStore>) {
  if ('clipVersion' in patch) return patch
  const moved = CLIP_KEYS.some(key => key in patch && patch[key] !== state[key]
    && !(key === 'customClippingPlanes' && !patch.customClippingPlanes!.length && !state.customClippingPlanes.length))
  return moved ? { ...patch, clipVersion: ++clipCounter } : patch
}

export function createViewerStore(loader: IfcLoader = loadIfc) {
  let discardGuard: ((ids: string[]) => Promise<boolean>) | undefined
  let requestGeneration = 0
  let nextModelID = 1
  let loadChain = Promise.resolve()
  let activeLoad: { controller: AbortController; modelId: string | null } | null = null

  return createStore<ViewerStore>()((rawSet, get, api) => {
    // Every write, from an action or from `setState` outside, keeps the Section rule and versions the cut.
    const set = ((partial: Partial<ViewerStore> | ((state: ViewerStore) => Partial<ViewerStore>)) =>
      rawSet(state => clipVersioned(state, sectionNeedsCut(state, typeof partial === 'function' ? partial(state) : partial)))) as typeof rawSet
    api.setState = set
    const replaceWorkspace = () => {
      requestGeneration++
      activeLoad?.controller.abort()
      activeLoad = null
      const current = get()
      for (const entry of current.models) entry.model.dispose()
      if (current.models.length === 0) current.model?.dispose()
      set({
        ...initialSessionState(),
        paletteSeed: current.paletteSeed,
        displayMode: current.displayMode,
        outlineBudgetArmed: current.outlineBudgetArmed,
        outlineFallback: current.outlineFallback,
        reviewResetToken: current.reviewResetToken + 1,
        viewEpoch: current.viewEpoch + 1,
        fitToken: current.fitToken,
        focusToken: current.focusToken,
        roomViewToken: current.roomViewToken,
      })
    }

    const syncActiveEntry = (
      state: ViewerStore,
      patch: Partial<ActiveViewState>,
    ) => {
      const models = state.models.map((entry) => entry.id === state.activeModelId
        ? { ...entry, ...patch }
        : entry)
      return modelsPatch(models, state.activeModelId, patch)
    }

    const enqueueSources = (
      sources: readonly QueuedSource[],
      mode: IfcOpenMode,
      preflightFailures: readonly string[] = [],
      approved = false,
    ): Promise<void> => {
      if (mode === 'replace' && !approved && discardGuard) return discardGuard(get().models.map(entry => entry.id)).then(allow => allow ? enqueueSources(sources, mode, preflightFailures, true) : undefined)
      if (mode === 'replace') replaceWorkspace()
      if (sources.length === 0) return Promise.resolve()

      const generation = requestGeneration
      set((state) => ({ queuedLoads: state.queuedLoads + sources.length, error: '', warning: '' }))

      const run = async () => {
        const failures = [...preflightFailures]
        const warnings: string[] = []
        let committed = 0
        for (const item of sources) {
          if (generation !== requestGeneration) return
          const controller = new AbortController()
          const loadHandle: { controller: AbortController; modelId: string | null } = { controller, modelId: null }
          activeLoad = loadHandle
          let streamedId: string | null = null
          const fileSize = sourceByteLength(item.source)
          const startedAt = performance.now()
          set((state) => ({
            queuedLoads: Math.max(0, state.queuedLoads - 1),
            loading: {
              name: item.name,
              fileSize,
              startedAt,
              phase: 'initializing',
              progress: 0.02,
            },
          }))

          try {
            const reportProgress = (progress: IfcLoadProgress) => {
              if (generation !== requestGeneration || controller.signal.aborted) return
              set({ loading: { name: item.name, fileSize, startedAt, ...progress } })
            }
            const onStreamStart = (partial: LoadedIfc) => {
              if (generation !== requestGeneration || controller.signal.aborted) {
                partial.dispose()
                return
              }
              const id = `model-${nextModelID++}`
              streamedId = id
              loadHandle.modelId = id
              const entry = createViewerModel(id, partial)
              set((state) => ({
                ...modelsPatch([...state.models, entry], entry.id),
                ...leaveWalk(state),
                workspaceOffset: state.workspaceOffset ?? partial.workspaceOffset ?? [0, 0, 0],
                fitToken: state.fitToken + 1,
              }))
            }
            const workspaceOffset = get().workspaceOffset
            const next = workspaceOffset == null
              ? await loader(item.name, item.source, reportProgress, controller.signal, undefined, onStreamStart)
              : await loader(item.name, item.source, reportProgress, controller.signal, workspaceOffset, onStreamStart)
            if (generation !== requestGeneration || controller.signal.aborted) {
              next.dispose()
              return
            }

            for (const warning of next.warnings ?? []) {
              warnings.push(`${item.name}: ${warning}`)
            }
            const hideDatums = next.levels.length > AUTO_HIDE_LEVEL_DATUMS_THRESHOLD
            if (streamedId !== null) {
              const id = streamedId
              const existing = get().models.find((entry) => entry.id === id)
              if (existing === undefined) {
                next.dispose()
                return
              }
              set((state) => {
                const models = state.models.map((entry) => entry.id === id
                  ? { ...entry, model: next, sceneVersion: (entry.sceneVersion ?? 0) + 1 }
                  : entry)
                return {
                  ...modelsPatch(models, state.activeModelId ?? id),
                  workspaceOffset: state.workspaceOffset ?? next.workspaceOffset ?? [0, 0, 0],
                  ...(hideDatums ? { showLevelDatums: false } : {}),
                  loading: null,
                }
              })
            } else {
              const entry = createViewerModel(`model-${nextModelID++}`, next)
              set((state) => ({
                ...modelsPatch([...state.models, entry], entry.id),
                workspaceOffset: state.workspaceOffset ?? next.workspaceOffset ?? [0, 0, 0],
                ...(hideDatums ? { showLevelDatums: false } : {}),
                loading: null,
              }))
              committed++
            }
          } catch (reason) {
            if (streamedId !== null) {
              const id = streamedId
              const stale = get().models.find((entry) => entry.id === id)
              stale?.model.dispose()
              set((state) => {
                const models = state.models.filter((entry) => entry.id !== id)
                const active = state.activeModelId === id
                  ? models.at(-1)
                  : models.find((entry) => entry.id === state.activeModelId)
                return {
                  ...modelsPatch(models, active?.id ?? null),
                  ...(state.primarySelection?.modelId === id ? { primarySelection: firstSelection(models) } : {}),
                  ...(models.length === 0 ? { workspaceOffset: null } : {}),
                  ...(models.some(entry => entry.visible) ? {} : leaveViewTools(state)),
                  loading: null,
                }
              })
            }
            if (generation === requestGeneration && !isAbortError(reason)) {
              failures.push(`${item.name}: ${describeLoadFailure(reason)}`)
              set({ loading: null })
            }
          } finally {
            if (activeLoad === loadHandle) activeLoad = null
          }
        }
        if (generation === requestGeneration) {
          set((state) => ({
            loading: null,
            // Append: an earlier batch may have finished after this one was
            // queued (which cleared old messages); keep its lines too.
            error: [state.error, ...failures].filter(Boolean).join('\n'),
            warning: [state.warning, ...warnings].filter(Boolean).join('\n'),
            fitToken: committed === 0 ? state.fitToken : state.fitToken + 1,
          }))
        }
      }

      const scheduled = loadChain.then(run, run)
      loadChain = scheduled
      return scheduled
    }

    const activeTarget = (state: ViewerStore, target: number | ElementRef): ElementRef | null => {
      if (typeof target !== 'number') return target
      return state.activeModelId == null
        ? null
        : { modelId: state.activeModelId, expressID: target }
    }
    /**
     * A reveal writes its cut, the version and its token at once. Turning off a
     * cut Topics owned is Topics' write, so leaving Topics still takes it off.
     */
    const reveal = (state: ViewerStore, patch: Partial<ViewerStore>) => {
      const versioned = clipVersioned(state, { ...patch, issueRevealToken: state.issueRevealToken + 1 })
      const moved = versioned.clipVersion !== undefined && versioned.clipVersion !== state.clipVersion
      return moved && state.topicsClipVersion === state.clipVersion ? { ...versioned, topicsClipVersion: versioned.clipVersion } : versioned
    }
    const targetAvailable = (state: ViewerStore, target: ElementRef) => !state.models.find(entry => entry.id === target.modelId)?.model.unavailableIDs?.has(target.expressID)

    return {
      ...initialSessionState(),
      // Outside the session state: a replaced workspace moves the version on, never back to a used one.
      clipVersion: 0,
      createIfc(name, request) {
        const generation = requestGeneration
        const run = async () => {
          if (generation !== requestGeneration) return undefined
          const controller = new AbortController()
          activeLoad = { controller, modelId: null }
          try {
            const next = await loadNewIfc(name, request, controller.signal, get().workspaceOffset ?? undefined)
            if (generation !== requestGeneration || controller.signal.aborted) { next.dispose(); return undefined }
            const entry = createViewerModel(`model-${nextModelID++}`, next)
            set(state => ({ ...modelsPatch([...state.models, entry], entry.id), workspaceOffset: state.workspaceOffset ?? next.workspaceOffset ?? [0, 0, 0] }))
            return entry.id
          } finally { if (activeLoad?.controller === controller) activeLoad = null }
        }
        const task = loadChain.then(run, run)
        loadChain = task.then(() => {}, () => {})
        return task
      },
      publishScene(id, model, removed) {
        set(state => {
          const entry = state.models.find(entry => entry.id === id && entry.model === model)
          if (!entry) return state
          if (!removed) return { models: state.models.map(item => item === entry ? { ...entry, sceneUnavailable: model.sceneStatus?.kind !== 'current' } : item),
            ...(model.sceneStatus?.kind === 'current' || state.tool !== 'measure' ? {} : SELECT_TOOL) }
          const surviving = (value: number) => !removed.has(value)
          const selected = kept(entry.selected, surviving), hidden = kept(entry.hidden, surviving)
          const isolated = entry.isolated && kept(entry.isolated, surviving)
          const levelIDs = new Set(model.levels.map(level => level.expressID))
          const axisIDs = new Set(model.grids.flatMap(grid => grid.axes.map(axis => `${grid.expressID}-${axis.expressID}`)))
          const models = state.models.map(item => item === entry ? { ...entry, selected, hidden, isolated, sceneVersion: (entry.sceneVersion ?? 0) + 1,
            selectedLevels: kept(entry.selectedLevels, id => levelIDs.has(id)),
            selectedGridAxes: kept(entry.selectedGridAxes, id => axisIDs.has(id)),
          } : item)
          const primary = state.primarySelection
          const primarySelection = primary?.modelId === id && removed.has(primary.expressID) ? firstSelection(models) : primary
          const removedLevel = state.storeyCut?.modelId === id && removed.has(state.storeyCut.expressID)
          return { ...modelsPatch(models, state.activeModelId), primarySelection, ghost: lensGhost(state) || (primarySelection !== null && state.ghost),
            ...(removedLevel ? { storeyCut: null, clipping: false } : {}) }
        })
      },
      revealAuthored(id, product) {
        set(state => modelsPatch(state.models.map(entry => entry.id !== id ? entry : {
          ...entry, visible: true,
          isolated: entry.isolated && new Set([...entry.isolated, ...(typeof product === 'number' ? [product] : product)]),
        }), state.activeModelId))
      },
      publishAvailability(id, model, ids, available) {
        set(state => {
          const entry = state.models.find(item => item.id === id && item.model === model)
          if (!entry) return state
          const unavailable = new Set(model.unavailableIDs)
          for (const target of ids) {
            if (available) unavailable.delete(target)
            else unavailable.add(target)
          }
          model.unavailableIDs = unavailable
          const selected = new Set([...entry.selected].filter(target => !unavailable.has(target)))
          const models = state.models.map(item => item === entry ? { ...entry, selected } : item)
          const primary = state.primarySelection
          const primarySelection = primary?.modelId === id && unavailable.has(primary.expressID) ? firstSelection(models) : primary
          return { ...modelsPatch(models, state.activeModelId), primarySelection, ghost: lensGhost(state) || (primarySelection !== null && state.ghost) }
        })
      },
      openFile: async (file) => {
        await get().openFiles([file], 'replace')
      },
      openFiles: async (files, mode) => {
        const valid = files.filter(isIfcFile)
        const invalid = files.filter((file) => !isIfcFile(file))
        if (valid.length === 0) {
          set({ error: invalid.length === 0
            ? 'Choose one or more Industry Foundation Classes (.ifc) files.'
            : `Skipped unsupported file${invalid.length === 1 ? '' : 's'}: ${invalid.map((file) => file.name).join(', ')}` })
          return
        }
        await enqueueSources(
          valid.map((file) => ({ name: file.name, source: file })),
          mode,
          invalid.map((file) => `Skipped unsupported file: ${file.name}`),
        )
      },
      openSample: async (mode = 'replace') => {
        if (mode === 'replace' && discardGuard && !await discardGuard(get().models.map(entry => entry.id))) return
        if (mode === 'replace') replaceWorkspace()
        const generation = requestGeneration
        set({
          loading: {
            name: SAMPLE_FILENAME,
            fileSize: 0,
            startedAt: performance.now(),
            phase: 'fetching',
            progress: 0.01,
          },
          error: '',
          warning: '',
        })
        try {
          const response = await fetch(`${import.meta.env.BASE_URL}sample.ifc`)
          if (!response.ok) throw new Error(`Could not load the sample (${response.status})`)
          if (generation !== requestGeneration) return
          const source = await response.blob()
          if (generation !== requestGeneration) return
          await enqueueSources([{
            name: SAMPLE_FILENAME,
            source,
          }], 'append')
        } catch (reason) {
          if (generation === requestGeneration) set({ loading: null, error: errorMessage(reason) })
        }
      },
      openBytes: async (name, bytes) => {
        await enqueueSources([{ name, source: bytes }], 'replace')
      },
      openSource: async (name, source) => {
        await enqueueSources([{ name, source }], 'replace')
      },
      setActiveModel: (modelId) => set((state) => {
        const entry = state.models.find((item) => item.id === modelId)
        return entry === undefined ? state : activePatch(entry)
      }),
      toggleModelVisibility: (modelId) => set((state) => {
        const models = state.models.map((entry) => entry.id === modelId
          ? { ...entry, visible: !entry.visible }
          : entry)
        const changed = models.find((entry) => entry.id === modelId)
        const active = state.activeModelId === modelId && changed?.visible === false
          ? models.find((entry) => entry.visible)
          : state.activeModelId == null && changed?.visible
            ? changed
            : models.find((entry) => entry.id === state.activeModelId)
        const hasVisibleModel = models.some((entry) => entry.visible)
        return {
          ...modelsPatch(models, active?.id ?? null),
          fitToken: state.fitToken + 1,
          ...(!hasVisibleModel ? leaveViewTools(state) : changed?.visible && changed.model.streaming ? leaveWalk(state) : {}),
        }
      }),
      setDiscardGuard: guard => { discardGuard = guard },
      removeModel: async (modelId) => {
        if (discardGuard && !await discardGuard([modelId])) return
        const state = get()
        const removed = state.models.find((entry) => entry.id === modelId)
        if (removed === undefined) return
        const abortingActive = activeLoad?.modelId === modelId
        if (abortingActive) {
          activeLoad?.controller.abort()
          activeLoad = null
        }
        removed.model.dispose()
        set((current) => {
          const models = current.models.filter((entry) => entry.id !== modelId)
          const active = current.activeModelId === modelId
            ? models.at(-1)
            : models.find((entry) => entry.id === current.activeModelId)
          if (models.length === 0) {
            return { ...modelsPatch(models, null), ...initialWorkspaceView(), workspaceOffset: null, primarySelection: null,
              ...(abortingActive ? { loading: null } : {}), ...leaveViewTools(current),
              reviewResetToken: current.reviewResetToken + 1, viewEpoch: current.viewEpoch + 1, fitToken: current.fitToken + 1 }
          }
          return {
            ...modelsPatch(models, active?.id ?? null),
            workspaceOffset: current.workspaceOffset,
            ...(abortingActive ? { loading: null } : {}),
            ghost: current.primarySelection?.modelId === modelId ? false : current.ghost,
            storeyCut: current.storeyCut?.modelId === modelId ? null : current.storeyCut,
            primarySelection: current.primarySelection?.modelId === modelId
              ? firstSelection(models)
              : current.primarySelection,
            clipping: current.storeyCut?.modelId === modelId ? false : current.clipping,
            reviewResetToken: current.reviewResetToken + 1,
            ...(models.length === 0 ? SELECT_TOOL : models.some((entry) => entry.visible) ? {} : leaveViewTools(current)),
            fitToken: current.fitToken + 1,
          }
        })
      },
      applyCameraPose: (pose, reviewOrbitDistance) => set(state => ({ ...leaveWalk(state), cameraPose: { ...pose }, reviewOrbitDistance,
        cameraProjection: pose.kind === 'orthogonal' ? 'orthographic' : 'perspective' })),
      clearCameraPose: () => set({ cameraPose: null, reviewOrbitDistance: undefined }),
      restoreReviewModels: models => set(state => {
        const primarySelection = firstSelection(models)
        return { ...modelsPatch(models, primarySelection?.modelId ?? state.activeModelId), primarySelection, ghost: false }
      }),
      dismissError: () => set({ error: '' }),
      dismissWarning: () => set({ warning: '' }),
      select: (target, extend = false) => set((state) => {
        if (target == null) return clearElementSelectionPatch(state)
        const ref = activeTarget(state, target)
        if (ref == null || !targetAvailable(state, ref)) return state
        let targetEntry: ViewerModel | undefined
        const models = state.models.map((entry) => {
          const selected = extend ? new Set(entry.selected) : new Set<number>()
          if (entry.id === ref.modelId) {
            if (extend && selected.has(ref.expressID)) selected.delete(ref.expressID)
            else selected.add(ref.expressID)
            targetEntry = { ...entry, selected }
            return targetEntry
          }
          return selected.size === entry.selected.size ? entry : { ...entry, selected }
        })
        if (targetEntry === undefined) return state
        return {
          ...modelsPatch(models, ref.modelId),
          primarySelection: targetEntry.selected.has(ref.expressID) ? ref : firstSelection(models),
          ghost: lensGhost(state) || (state.ghost && state.primarySelection?.modelId === ref.modelId && state.primarySelection.expressID === ref.expressID && targetEntry.selected.has(ref.expressID)),
        }
      }),
      selectMany: (targets, extend = false) => set((state) => {
        targets = targets.filter(target => targetAvailable(state, target))
        if (targets.length === 0 && extend) return state
        const idsByModel = new Map<string, Set<number>>()
        for (const target of targets) {
          const ids = idsByModel.get(target.modelId)
          if (ids === undefined) idsByModel.set(target.modelId, new Set([target.expressID]))
          else ids.add(target.expressID)
        }
        const models = state.models.map((entry) => {
          const selected = extend ? new Set(entry.selected) : new Set<number>()
          for (const expressID of idsByModel.get(entry.id) ?? []) selected.add(expressID)
          return sameSet(entry.selected, selected) ? entry : { ...entry, selected }
        })
        const primarySelection = targets.at(-1) ?? (extend ? state.primarySelection : null)
        return {
          ...modelsPatch(models, primarySelection?.modelId ?? state.activeModelId),
          primarySelection,
          ghost: lensGhost(state),
        }
      }),
      revealIssue: (target, category) => {
        set(state => reveal(state, state.models.some(entry => entry.id === target.modelId) ? revealPatch(state, [target], category) : {}))
        get().selectAndFocus(target)
      },
      revealMany: (targets) => {
        if (!targets.length) return
        set(state => reveal(state, revealPatch(state, targets)))
        get().selectMany(targets)
        get().requestFocusSelected()
      },
      selectAndFocus: (target) => set((state) => {
        const ref = activeTarget(state, target)
        if (ref == null || !targetAvailable(state, ref) || state.models.find(entry => entry.id === ref.modelId)?.sceneUnavailable) return state
        const models = state.models.map((entry) => ({
          ...entry,
          selected: entry.id === ref.modelId
            ? new Set([ref.expressID])
            : new Set<number>(),
        }))
        const active = models.find((entry) => entry.id === ref.modelId)
        if (active === undefined) return state
        return {
          ...modelsPatch(models, ref.modelId),
          primarySelection: ref,
          ghost: lensGhost(state) || (state.ghost && state.primarySelection?.modelId === ref.modelId && state.primarySelection.expressID === ref.expressID),
          // A model still loading has no element bounds to frame yet.
          ...(active.model.streaming ? {} : { ...leaveWalk(state), focusToken: state.focusToken + 1 }),
        }
      }),
      selectAndEnterRoom: (target) => set((state) => {
        const ref = activeTarget(state, target)
        if (ref == null) return state
        const models = state.models.map((entry) => ({
          ...entry,
          selected: entry.id === ref.modelId
            ? new Set([ref.expressID])
            : new Set<number>(),
        }))
        const active = models.find((entry) => entry.id === ref.modelId)
        if (active === undefined) return state
        return {
          ...modelsPatch(models, ref.modelId),
          primarySelection: ref,
          ghost: lensGhost(state) || (state.ghost && state.primarySelection?.modelId === ref.modelId && state.primarySelection.expressID === ref.expressID),
          ...leaveWalk(state),
          roomViewToken: state.roomViewToken + 1,
        }
      }),
      hide: (targets) => set((state) => {
        const ids = refsByModel(targets)
        if (ids.size === 0) return state
        const models = state.models.map((entry) => {
          const add = ids.get(entry.id)
          if (!add) return entry
          const hidden = new Set(entry.hidden)
          for (const id of add) hidden.add(id)
          const selected = new Set([...entry.selected].filter(id => !add.has(id)))
          return { ...entry, hidden, selected }
        })
        const primary = state.primarySelection
        const primarySelection = primary && ids.get(primary.modelId)?.has(primary.expressID) ? firstSelection(models) : primary
        return { ...modelsPatch(models, state.activeModelId), primarySelection, ghost: lensGhost(state) || (primarySelection !== null && state.ghost) }
      }),
      show: (targets) => set((state) => {
        const ids = refsByModel(targets)
        const models = state.models.map((entry) => {
          const remove = ids.get(entry.id)
          if (!remove || ![...remove].some(id => entry.hidden.has(id))) return entry
          return { ...entry, visible: true, hidden: new Set([...entry.hidden].filter(id => !remove.has(id))) }
        })
        return modelsPatch(models, state.activeModelId)
      }),
      clearHidden: () => set((state) => modelsPatch(state.models.map((entry) => entry.visible && entry.hidden.size === 0
        ? entry
        : { ...entry, visible: true, hidden: new Set<number>() }), state.activeModelId)),
      isolate: (targets) => set((state) => {
        const ids = targets && refsByModel(targets)
        const models = state.models.map((entry) => ({ ...entry, isolated: ids ? new Set(ids.get(entry.id)) : null }))
        // Building geometry hides rooms: isolating only rooms shows them in Rooms.
        const rooms = !!targets?.length && targets.every(({ modelId, expressID }) => state.models.find(entry => entry.id === modelId)?.model.rooms?.some(room => room.expressID === expressID))
        return { ...modelsPatch(models, state.activeModelId), ...(rooms && state.geometryMode !== 'rooms' ? { geometryMode: 'rooms' as const, showOpenings: true } : {}) }
      }),
      cutPlan: (level) => set((state) => {
        if (!level) return shownStoreyCut(state) ? { storeyCut: null, clipping: false } : state
        const entry = state.models.find(item => item.id === level.modelId)
        const cropBounds = entry && storeyCutBounds(entry.model, level.expressID)
        if (!cropBounds) return state
        return { storeyCut: level, clipping: true, cropBounds, customClippingPlanes: [] }
      }),
      // Under the Clash lens Ghost belongs to the lens, not the selection: entering or leaving it ends Ghost.
      setLens: (lens) => set(state => ({ lens, ghost: state.ghost && (lens === state.lens || (lens !== 'clash' && state.lens !== 'clash' && !!state.primarySelection)) })),
      resetView: () => set((state) => {
        const models = state.models.map((entry) => ({
          ...entry,
          visible: true,
          hidden: new Set<number>(),
          isolated: null,
          selectedGridAxes: new Set<string>(),
          selectedLevels: new Set<number>(),
        }))
        return { ...modelsPatch(models, state.activeModelId), ...initialWorkspaceView(), ...(state.tool === 'section' ? SELECT_TOOL : leaveViewTools(state)), reviewResetToken: state.reviewResetToken + 1, viewEpoch: state.viewEpoch + 1 }
      }),
      fitSection: () => set((state) => {
        const bounds = sectionBounds(state, 'none')
        return bounds ? cutPatch(bounds) : state
      }),
      resetSection: () => set((state) => {
        const bounds = sectionBounds(state, 'all', true)
        return bounds ? cutPatch(bounds) : state
      }),
      // A cut a scope preview hides is not the user's to remove there.
      clearSection: () => set((state) => state.clipping && !clipShown(state) ? state : ({ clipping: false, storeyCut: null, customClippingPlanes: [], ...(state.tool === 'section' ? SELECT_TOOL : {}) })),
      setCropBounds: (cropBounds) => set({ cropBounds, customClippingPlanes: [], storeyCut: null }),
      restoreClip: (clip) => set(clip),
      toggleGridAxis: (axisKey) => set((state) => {
        if (!state.model) return state
        const selectedGridAxes = new Set(state.selectedGridAxes)
        if (selectedGridAxes.has(axisKey)) selectedGridAxes.delete(axisKey)
        else selectedGridAxes.add(axisKey)
        return syncActiveEntry(state, { selectedGridAxes })
      }),
      toggleLevel: (expressID) => set((state) => {
        if (!state.model) return state
        const level = state.model.levels.find((item) => item.expressID === expressID)
        if (level?.elevation == null) return state
        const selectedLevels = new Set(state.selectedLevels)
        if (selectedLevels.has(expressID)) selectedLevels.delete(expressID)
        else selectedLevels.add(expressID)
        return syncActiveEntry(state, { selectedLevels })
      }),
      clearDatumSelection: () => set((state) => syncActiveEntry(state, {
        selectedGridAxes: new Set<string>(),
        selectedLevels: new Set<number>(),
      })),
      toggleGridAxes: () => set((state) => ({ showGridAxes: !state.showGridAxes })),
      toggleLevelDatums: () => set((state) => ({ showLevelDatums: !state.showLevelDatums })),
      setExplodeGap: (gap) => set((state) => (
        // The floors move apart from under a walker, so Walk ends.
        Number.isFinite(gap) ? { ...leaveWalk(state), explodeGap: Math.max(0, Math.min(MAX_EXPLODE_GAP, gap)) } : state
      )),
      refreshIssueMarkers: () => set(state => ({ issueMarkerToken: state.issueMarkerToken + 1 })),
      setGhost: enabled => set(state => ({ ghost: enabled && (!!state.primarySelection || state.lens === 'clash') })),
      // An explicit choice is kept, and the frame budget no longer overrides it.
      setDisplayMode: (displayMode) => {
        saveDisplayMode(displayMode)
        set({ displayMode, outlineBudgetArmed: false, outlineFallback: false })
      },
      fallBackToShaded: () => set((state) => state.outlineBudgetArmed && state.displayMode === 'outline'
        ? { displayMode: 'shaded', outlineBudgetArmed: false, outlineFallback: true }
        : state),
      dismissOutlineFallback: () => set({ outlineFallback: false }),
      shufflePalette: () => set((state) => {
        const paletteSeed = nextPaletteSeed(state.paletteSeed)
        savePaletteSeed(paletteSeed)
        return {
          paletteSeed,
          lens: state.lens === 'authored' ? 'class' as const : state.lens,
        }
      }),
      setTool: (tool) => set((state) => {
        if (tool === state.tool) return state
        const visible = state.models.some((entry) => entry.visible)
        if (tool === 'walk' && !canWalk(state)) return state
        if (tool === 'measure' && !visible) return state
        if ((tool === 'section' || tool === 'build') && !state.model) return state
        // Over a cut a scope preview hides, Section starts with nothing drawn: its bar offers no
        // cut to remove, and Fit or Reset make a new one, which draws.
        if (tool !== 'section' || state.clipping) return { ...SELECT_TOOL, tool }
        // Entering Section shows a box: the existing cut, or a new one.
        if (state.customClippingPlanes.length) return { ...SELECT_TOOL, tool, clipping: true }
        const bounds = sectionBounds(state, 'keep')
        return bounds ? { ...cutPatch(bounds), ...SELECT_TOOL, tool } : state
      }),
      setMeasureKind: (measureKind) => set({ measureKind }),
      // Rooms shows openings with it. Leaving Rooms ends an isolation of rooms only (it entered
      // Rooms, and Building hides rooms); anything else stays.
      setGeometryMode: (geometryMode) => set((state) => {
        if (state.geometryMode === geometryMode) return state
        const roomsOnly = geometryMode === 'building' && state.models.some(entry => entry.isolated?.size)
          && state.models.every(entry => !entry.isolated || [...entry.isolated].every(id => entry.model.rooms?.some(room => room.expressID === id)))
        return { geometryMode, showOpenings: geometryMode === 'rooms',
          ...(roomsOnly ? modelsPatch(state.models.map(entry => ({ ...entry, isolated: null })), state.activeModelId) : {}) }
      }),
      toggleOpenings: () => set((state) => ({ showOpenings: !state.showOpenings })),
      setWalkPointerLocked: (walkPointerLocked) => set((state) => ({
        walkPointerLocked: state.tool === 'walk' && walkPointerLocked,
      })),
      requestFit: () => set((state) => ({
        ...leaveWalk(state),
        fitToken: state.fitToken + 1,
      })),
      requestFocusSelected: () => set((state) => (
        selectedCount(state.models) === 0
          ? state
          : {
              ...leaveWalk(state),
              focusToken: state.focusToken + 1,
            }
      )),
      disposeSession: () => replaceWorkspace(),
    }
  })
}

export const viewerStore = createViewerStore()

export const viewEpoch = () => viewerStore.getState().viewEpoch

export function useViewerStore<T>(selector: (state: ViewerStore) => T): T {
  return useStore(viewerStore, selector)
}
