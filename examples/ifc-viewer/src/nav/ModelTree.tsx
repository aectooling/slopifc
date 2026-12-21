import { ChevronDown, ChevronRight, Eye, EyeOff, Focus, Search, Trash2 } from 'lucide-react'
import { useCallback, useDeferredValue, useEffect, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent, type MouseEvent } from 'react'
import { create } from 'zustand'
import { fulfillEditFocus, requestEditFocus, takeEditFocus } from '../lib/edit-focus'
import { elementMatches, elementName } from '../lib/element-index'
import { materialDiagramColors } from '../lib/material-legend'
import { buildModelTree, formatElevation, type ModelTree, type TreeGroup, type TreeGrouping } from '../lib/model-tree'
import { rangeAnchorAfterSelection } from '../lib/range-anchor'
import { roomAreaFromGeometry, roomAreaFromSections, roomColorMap } from '../lib/room-data'
import { semanticColorMap } from '../lib/viewer-semantics'
import { editStore, useEditStore } from '../stores/edit-store'
import { lensResult, useIdsStore } from '../stores/ids-store'
import { openInspector, PHONE_MAX, useUiStore } from '../stores/ui-store'
import { shownStoreyCut, useViewerStore, viewerStore } from '../stores/viewer-store'
import type { ElementRef, LoadedIfc, ViewerModel } from '../types'
import { SMALL_ICON } from '../shell/icons'

/** Row height: 28, or a 44 px touch target on a phone (spec 4.4). */
const ROW = 28
const PHONE_ROW = 44
const PHONE_QUERY = `(max-width: ${PHONE_MAX}px)`

function useRowHeight() {
  const [phone, setPhone] = useState(() => window.matchMedia(PHONE_QUERY).matches)
  useEffect(() => {
    const media = window.matchMedia(PHONE_QUERY)
    const update = () => setPhone(media.matches)
    media.addEventListener('change', update)
    return () => media.removeEventListener('change', update)
  }, [])
  return phone ? PHONE_ROW : ROW
}
const LEAF_PAGE = 100
const OVERSCAN = 8
const ROW_ICON = { ...SMALL_ICON, size: 14 } as const

/** The Model tab's view state; it outlives the tab, as the sheet remembers its place (spec 3.4). */
type TreeState = {
  grouping: TreeGrouping
  query: string
  expanded: ReadonlySet<string>
  /** Leaves shown per group, past the first 100. */
  limits: ReadonlyMap<string, number>
}
const treeStore = create<TreeState>(() => ({ grouping: 'storey', query: '', expanded: new Set(), limits: new Map() }))

/**
 * Grouping by Class or Material turns on that lens; back to Storey turns it off (spec 3.7).
 * Grouping is navigation: a check's lens (a comparison, a clash, IDS) is left alone.
 */
function setGrouping(grouping: TreeGrouping) {
  treeStore.setState({ grouping })
  const viewer = viewerStore.getState()
  if (viewer.lens !== 'authored' && viewer.lens !== 'class' && viewer.lens !== 'material') return
  viewer.setLens(grouping === 'storey' ? 'authored' : grouping)
}

type Leaf = 'element' | 'room' | 'grid'
type Row =
  | { type: 'root'; key: string; depth: 0; entry: ViewerModel; index: number; tree: ModelTree; open: boolean }
  | { type: 'group'; key: string; depth: number; entry: ViewerModel; group: TreeGroup; open: boolean; count: number }
  | { type: 'leaf'; key: string; depth: number; entry: ViewerModel; id: number; leaf: Leaf }
  | { type: 'more'; key: string; depth: number; group: string; shown: number; total: number; next: string }

/**
 * Virtual segment table: represents 250k+ leaves in a handful of lightweight
 * slices instead of allocating 250k Row objects on every selection change.
 */
type Segment =
  | { kind: 'root'; rowStart: number; count: 1; key: string; modelId: string; index: number; tree: ModelTree; open: boolean }
  | { kind: 'group'; rowStart: number; count: 1; key: string; depth: number; modelId: string; group: TreeGroup; open: boolean; itemCount: number }
  | { kind: 'leaves'; rowStart: number; count: number; depth: number; modelId: string; groupKey: string; leaf: Leaf; ids: readonly number[] }
  | { kind: 'more'; rowStart: number; count: 1; depth: number; key: string; groupKey: string; shown: number; total: number; next: string }

type SegmentList = { segments: Segment[]; totalRows: number; hasLeaves: boolean }

/** Module-level ModelTree cache so switching Navigator tabs or groupings is instant. */
const cachedTreesByModel = new WeakMap<LoadedIfc, Map<TreeGrouping, { key: unknown[]; tree: ModelTree }>>()
const cachedGroupByKey = new WeakMap<ModelTree, Map<string, TreeGroup>>()
const cachedLeafPositions = new WeakMap<readonly number[], Map<number, number>>()

function groupLookup(tree: ModelTree): Map<string, TreeGroup> {
  let map = cachedGroupByKey.get(tree)
  if (!map) {
    map = new Map()
    const visit = (group: TreeGroup) => {
      map!.set(group.key, group)
      for (const child of group.groups ?? []) visit(child)
    }
    for (const group of tree.groups) visit(group)
    cachedGroupByKey.set(tree, map)
  }
  return map
}

function leafPosition(ids: readonly number[], id: number): number {
  if (ids.length <= 64) return ids.indexOf(id)
  let map = cachedLeafPositions.get(ids)
  if (!map) {
    map = new Map()
    for (let i = 0; i < ids.length; i++) map.set(ids[i]!, i)
    cachedLeafPositions.set(ids, map)
  }
  return map.get(id) ?? -1
}

/** A key that changes when any model's rooms change, and not on every selection. */
const roomListIds = new WeakMap<object, number>()
let nextRoomList = 0
function roomsKey(models: readonly ViewerModel[]) {
  return models.map(entry => {
    const rooms = entry.model.rooms
    if (!rooms) return `${entry.id}:`
    let id = roomListIds.get(rooms)
    if (id === undefined) roomListIds.set(rooms, id = ++nextRoomList)
    return `${entry.id}:${id}`
  }).join()
}

function useRoomAreas(models: readonly ViewerModel[]) {
  const [areas, setAreas] = useState<ReadonlyMap<string, ReadonlyMap<number, string>>>(new Map())
  const key = roomsKey(models)
  const current = useRef(models)
  current.current = models
  useEffect(() => {
    const models = current.current
    let cancelled = false
    const queue = models.flatMap(entry => (entry.model.rooms ?? []).map(room => ({ entry, room })))
    setAreas(new Map())
    const worker = async () => {
      while (!cancelled) {
        const next = queue.shift()
        if (!next) return
        try {
          const area = roomAreaFromSections(await next.entry.model.properties(next.room.expressID)) ?? roomAreaFromGeometry(next.entry.model, next.room.expressID)
          if (!cancelled && area !== undefined) setAreas(current => new Map(current).set(next.entry.id, new Map(current.get(next.entry.id)).set(next.room.expressID, area)))
        } catch {
          // A bad property set leaves the room without a figure.
        }
      }
    }
    void Promise.all(Array.from({ length: Math.min(4, queue.length) }, worker))
    return () => { cancelled = true }
  }, [key])
  return areas
}

const refs = (entry: ViewerModel, ids: readonly number[]): ElementRef[] => ids.map(expressID => ({ modelId: entry.id, expressID }))
function every(set: ReadonlySet<number> | null, ids: readonly number[]) {
  if (!set || set.size < ids.length || ids.length === 0) return false
  for (const id of ids) if (!set.has(id)) return false
  return true
}
function some(set: ReadonlySet<number>, ids: readonly number[]) {
  if (set.size === 0) return false
  for (const id of ids) if (set.has(id)) return true
  return false
}

type RowProps = {
  row: Row
  top: number
  focused: boolean
  multi: boolean
  active: boolean
  swatch?: string
  name: string
  figure: string
  marker: 'ink' | 'fail' | null
  cut: boolean
  onRow: (row: Row, event: MouseEvent) => void
  onDouble: (row: Row) => void
  onKey: (row: Row, event: KeyboardEvent<HTMLDivElement>) => void
  onTwist: (key: string) => void
  onPrefetch: (row: Row) => void
}

function TreeRow({ row, top, focused, multi, active, swatch, name, figure, marker, cut, onRow, onDouble, onKey, onTwist, onPrefetch }: RowProps) {
  // The base indent is 16 on a phone (shell.css), so the root's twist target starts on screen.
  const style = { top, paddingLeft: `calc(var(--tree-indent, 12px) + ${row.depth * 12}px)` }
  if (row.type === 'more') return <div role="treeitem" aria-level={row.depth + 1} data-key={row.key} tabIndex={focused ? 0 : -1} className="row more" style={style}
    onClick={event => onRow(row, event)} onKeyDown={event => onKey(row, event)}>
    <span className="chev" /><span className="mk" />
    <span className="nm">Show {Math.min(LEAF_PAGE, row.total - row.shown)} more of {row.total}</span>
  </div>
  const entry = row.entry
  const ids = row.type === 'root' ? row.tree.ids : row.type === 'group' ? row.group.ids : [row.id]
  const selectedAll = row.type === 'root' ? false : every(entry.selected, ids) || (row.type === 'leaf' && entry.selected.has(row.id))
  const partly = !selectedAll && row.type !== 'root' && some(entry.selected, ids)
  const hidden = row.type === 'root' ? !entry.visible : every(entry.hidden, ids)
  const isolated = every(entry.isolated, ids) && entry.isolated?.size === ids.length
  const expandable = row.type === 'root' || row.type === 'group'
  const open = expandable && row.open
  const storey = row.type === 'group' && row.group.kind === 'storey' ? row.group : undefined
  // An empty storey still has a plan to cut.
  const actionable = row.type === 'root' || ids.length > 0 || !!storey
  const viewer = viewerStore.getState()
  const label = row.type === 'leaf' ? `${name} #${row.id}` : name
  const hideLabel = row.type === 'root' ? `${entry.visible ? 'Hide' : 'Show'} model ${row.index + 1}, ${name}` : `${hidden ? 'Show' : 'Hide'} ${name}`
  const stop = (event: MouseEvent, run: () => void) => { event.stopPropagation(); run() }
  const kind = row.type === 'root' ? 'root' : row.type === 'group' ? row.group.kind : row.leaf
  // Grids are datums, not geometry: they show and hide together (View › Grids).
  const datum = kind === 'grids' || kind === 'grid'
  // Only the focused row's actions are tab stops, so Tab leaves the tree after one row.
  const tab = focused ? 0 : -1
  return <div role="treeitem" aria-level={row.depth + 1} aria-expanded={expandable ? open : undefined} aria-selected={row.type === 'root' ? undefined : selectedAll}
    aria-current={row.type === 'root' && active && multi ? 'true' : undefined} aria-label={label} data-key={row.key} tabIndex={focused ? 0 : -1}
    aria-description={marker === 'ink' ? 'Changed since last save' : marker === 'fail' ? 'Fails the IDS check' : undefined}
    className={`row ${kind}${row.type === 'root' && active ? ' on' : ''}${selectedAll ? ' sel' : partly ? ' part' : ''}${hidden ? ' hid' : ''}`} style={style}
    onClick={event => onRow(row, event)} onDoubleClick={() => onDouble(row)} onKeyDown={event => onKey(row, event)}
    onPointerEnter={() => onPrefetch(row)} onFocus={() => onPrefetch(row)}>
    <span className="chev" onClick={expandable ? event => { event.stopPropagation(); onTwist(row.key) } : undefined}>
      {expandable && (open ? <ChevronDown {...SMALL_ICON} /> : <ChevronRight {...SMALL_ICON} />)}
    </span>
    {row.type === 'root' && active ? <span className="dot" aria-hidden="true" /> : <span className={`mk${marker ? ` sq ${marker}` : ''}`} aria-hidden="true" />}
    {swatch && <span className="swatch" style={{ background: swatch }} aria-hidden="true" />}
    <span className="nm" title={name}>{name}{storey && <span className="el">{formatElevation(storey.elevation)}</span>}</span>
    <span className={`fig${actionable ? ' hideonhover' : ''}`}>{figure}</span>
    {actionable && <span className={`acts${isolated || hidden || cut ? ' keep' : ''}`}>
      {storey && <button type="button" tabIndex={tab} className={`cut${cut ? ' on' : ''}`} aria-pressed={cut} title={`Cut plan ${name}`}
        onClick={event => stop(event, () => viewer.cutPlan(cut ? null : { modelId: entry.id, expressID: storey.level! }))}>Cut plan</button>}
      {ids.length > 0 && <button type="button" tabIndex={tab} className={`ib${isolated ? ' on' : ''}`} aria-pressed={isolated} disabled={datum}
        aria-label={`Isolate ${name}`} title={datum ? 'Grids cannot be isolated' : `Isolate ${name}`}
        onClick={event => stop(event, () => viewer.isolate(isolated ? null : refs(entry, ids)))}><Focus {...ROW_ICON} /></button>}
      {(row.type === 'root' || ids.length > 0) && <button type="button" tabIndex={tab} className="ib" aria-pressed={hidden} disabled={datum}
        aria-label={hideLabel} title={datum ? 'Grids show and hide together: View › Grids' : hideLabel}
        onClick={event => stop(event, () => row.type === 'root' ? viewer.toggleModelVisibility(entry.id) : hidden ? viewer.show(refs(entry, ids)) : viewer.hide(refs(entry, ids)))}>
        {hidden ? <EyeOff {...ROW_ICON} /> : <Eye {...ROW_ICON} />}</button>}
      {row.type === 'root' && <button type="button" tabIndex={tab} className="ib" aria-label={`Remove model ${row.index + 1}, ${name}`} title="Remove model"
        onClick={event => stop(event, () => void viewer.removeModel(entry.id))}><Trash2 {...ROW_ICON} /></button>}
    </span>}
  </div>
}

/** Builds compact virtual segments for the expanded tree without materializing 250k leaf Row objects. */
function buildSegments(
  modelIds: readonly string[],
  trees: ReadonlyMap<string, ModelTree>,
  state: Pick<TreeState, 'expanded' | 'limits'>,
  matches: ReadonlyMap<string, ReadonlySet<number>> | null,
): SegmentList {
  const segments: Segment[] = []
  let rowStart = 0
  let hasLeaves = false
  modelIds.forEach((modelId, index) => {
    const tree = trees.get(modelId)
    if (!tree) return
    const rootOpen = matches !== null || !state.expanded.has(`!${modelId}`)
    segments.push({ kind: 'root', rowStart, count: 1, key: modelId, modelId, index, tree, open: rootOpen })
    rowStart += 1
    if (!rootOpen) return
    const found = matches?.get(modelId)
    const visit = (group: TreeGroup, depth: number) => {
      const leaves = found ? (group.leaves ?? []).filter(id => found.has(id)) : group.leaves ?? []
      const startSeg = segments.length
      const startRow = rowStart
      const open = found !== undefined || state.expanded.has(group.key)
      segments.push({
        kind: 'group',
        rowStart,
        count: 1,
        key: group.key,
        depth,
        modelId,
        group,
        open,
        itemCount: group.ids.length || (group.leaves?.length ?? 0),
      })
      rowStart += 1
      if (!open) return
      for (const child of group.groups ?? []) visit(child, depth + 1)
      const limit = state.limits.get(group.key) ?? LEAF_PAGE
      const shownCount = Math.min(leaves.length, limit)
      const leaf: Leaf = group.kind === 'rooms' ? 'room' : group.kind === 'grids' ? 'grid' : 'element'
      if (shownCount > 0) {
        segments.push({ kind: 'leaves', rowStart, count: shownCount, depth: depth + 1, modelId, groupKey: group.key, leaf, ids: leaves })
        rowStart += shownCount
        hasLeaves = true
      }
      if (leaves.length > limit) {
        segments.push({
          kind: 'more',
          rowStart,
          count: 1,
          depth: depth + 1,
          key: `${group.key}/more`,
          groupKey: group.key,
          shown: limit,
          total: leaves.length,
          next: `${group.key}#${leaves[limit]!}`,
        })
        rowStart += 1
      }
      // A search drops groups with no match.
      if (found && segments.length === startSeg + 1) {
        segments.pop()
        rowStart = startRow
      }
    }
    for (const group of tree.groups) visit(group, 1)
  })
  return { segments, totalRows: rowStart, hasLeaves }
}

function rowAt(list: SegmentList, modelsById: ReadonlyMap<string, ViewerModel>, rowIndex: number): Row | undefined {
  if (rowIndex < 0 || rowIndex >= list.totalRows || list.segments.length === 0) return undefined
  let low = 0, high = list.segments.length - 1
  while (low <= high) {
    const mid = (low + high) >> 1
    const seg = list.segments[mid]!
    if (rowIndex < seg.rowStart) high = mid - 1
    else if (rowIndex >= seg.rowStart + seg.count) low = mid + 1
    else {
      if (seg.kind === 'more') {
        return { type: 'more', key: seg.key, depth: seg.depth, group: seg.groupKey, shown: seg.shown, total: seg.total, next: seg.next }
      }
      const entry = modelsById.get(seg.modelId)
      if (!entry) return undefined
      if (seg.kind === 'root') {
        return { type: 'root', key: seg.key, depth: 0, entry, index: seg.index, tree: seg.tree, open: seg.open }
      }
      if (seg.kind === 'group') {
        return { type: 'group', key: seg.key, depth: seg.depth, entry, group: seg.group, open: seg.open, count: seg.itemCount }
      }
      const offset = rowIndex - seg.rowStart
      const id = seg.ids[offset]!
      return { type: 'leaf', key: `${seg.groupKey}#${id}`, depth: seg.depth, entry, id, leaf: seg.leaf }
    }
  }
  return undefined
}

function findRowIndexByKey(list: SegmentList, key: string | null): number {
  if (!key) return -1
  const hash = key.lastIndexOf('#')
  const leafGroupKey = hash > 0 ? key.slice(0, hash) : null
  const leafId = hash > 0 ? Number(key.slice(hash + 1)) : Number.NaN
  for (let i = 0; i < list.segments.length; i++) {
    const seg = list.segments[i]!
    if (seg.kind === 'leaves') {
      if (leafGroupKey !== null && seg.groupKey === leafGroupKey && Number.isFinite(leafId)) {
        const pos = leafPosition(seg.ids, leafId)
        if (pos >= 0 && pos < seg.count) return seg.rowStart + pos
      }
    } else if (seg.key === key) {
      return seg.rowStart
    }
  }
  return -1
}

function findLeafRowIndex(list: SegmentList, modelId: string, id: number): number {
  for (let i = 0; i < list.segments.length; i++) {
    const seg = list.segments[i]!
    if (seg.kind !== 'leaves' || seg.modelId !== modelId) continue
    const pos = leafPosition(seg.ids, id)
    if (pos >= 0 && pos < seg.count) return seg.rowStart + pos
  }
  return -1
}

function findFirstLeafRow(list: SegmentList, modelsById: ReadonlyMap<string, ViewerModel>, excludeGrid = false): Extract<Row, { type: 'leaf' }> | undefined {
  for (let i = 0; i < list.segments.length; i++) {
    const seg = list.segments[i]!
    if (seg.kind !== 'leaves' || seg.count <= 0) continue
    if (excludeGrid && seg.leaf === 'grid') continue
    const entry = modelsById.get(seg.modelId)
    if (!entry) continue
    const id = seg.ids[0]!
    return { type: 'leaf', key: `${seg.groupKey}#${id}`, depth: seg.depth, entry, id, leaf: seg.leaf }
  }
  return undefined
}

/** The Model tab (spec 3.4, 6.6): Storey | Class | Material, a find field, one virtualised tree. */
export default function ModelTab() {
  const models = useViewerStore(state => state.models)
  const activeModelId = useViewerStore(state => state.activeModelId)
  const primary = useViewerStore(state => state.primarySelection)
  const lens = useViewerStore(state => state.lens)
  const paletteSeed = useViewerStore(state => state.paletteSeed)
  const geometryMode = useViewerStore(state => state.geometryMode)
  const storeyCut = useViewerStore(shownStoreyCut)
  const modelTabOpen = useUiStore(state => state.navTab === 'model')
  const documents = useEditStore(state => state.documents)
  const editing = useEditStore(state => !!activeModelId && (state.editingId === activeModelId || !!state.documents[activeModelId]))
  const idsResult = useIdsStore(lensResult)
  const idsModel = useIdsStore(state => state.modelId)
  const failing = lens === 'ids' && idsResult ? { modelId: idsModel, ids: idsResult.failing } : undefined
  const { grouping, query, expanded, limits } = treeStore()
  const deferredQuery = useDeferredValue(query)
  // Keep a selection-invariant list of model identities so clicking in 3D never
  // rebuilds tree segments or material palettes, while still noticing in-place
  // rooms/unavailableIDs/datumRevision mutations on the same LoadedIfc object.
  const structuralModelsRef = useRef<readonly ViewerModel[]>([])
  const structuralMetaRef = useRef<readonly {
    unavailableIDs: ViewerModel['model']['unavailableIDs']
    rooms: ViewerModel['model']['rooms']
    datumRevision: number | undefined
  }[]>([])
  const structuralModels = structuralModelsRef.current.length === models.length
    && models.every((entry, i) => {
      const prev = structuralModelsRef.current[i]
      const prevMeta = structuralMetaRef.current[i]
      return prev !== undefined
        && prevMeta !== undefined
        && prev.id === entry.id
        && prev.model === entry.model
        && prev.sceneVersion === entry.sceneVersion
        && prevMeta.unavailableIDs === entry.model.unavailableIDs
        && prevMeta.rooms === entry.model.rooms
        && prevMeta.datumRevision === entry.model.datumRevision
    })
    ? structuralModelsRef.current
    : models
  structuralModelsRef.current = structuralModels
  structuralMetaRef.current = structuralModels.map(entry => ({
    unavailableIDs: entry.model.unavailableIDs,
    rooms: entry.model.rooms,
    datumRevision: entry.model.datumRevision,
  }))
  const modelsById = useMemo(() => new Map(models.map(entry => [entry.id, entry])), [models])
  const modelIds = useMemo(() => structuralModels.map(entry => entry.id), [structuralModels])
  // Entity counts and room names change with each edit, without a new scene.
  const revisions = structuralModels.map(entry => `${documents[entry.id]?.revision ?? 0}:${entry.model.datumRevision ?? 0}`).join()
  const trees = useMemo(() => {
    const next = new Map<string, ModelTree>()
    for (const entry of structuralModels) {
      const key = [entry.model, entry.sceneVersion, entry.model.unavailableIDs, entry.model.rooms, entry.model.datumRevision, grouping, revisions]
      let byGrouping = cachedTreesByModel.get(entry.model)
      if (!byGrouping) cachedTreesByModel.set(entry.model, byGrouping = new Map())
      const cached = byGrouping.get(grouping)
      const tree = cached && cached.key.every((value, index) => value === key[index])
        ? cached.tree
        : buildModelTree(entry.model, grouping, entry.id)
      byGrouping.set(grouping, { key, tree })
      next.set(entry.id, tree)
    }
    return next
  }, [grouping, structuralModels, revisions])
  const roomsByModel = useMemo(() => new Map(structuralModels.map(entry => [entry.id, new Map((entry.model.rooms ?? []).map(room => [room.expressID, room]))])), [structuralModels])
  const roomAreas = useRoomAreas(structuralModels)
  const trimmed = deferredQuery.trim().toLowerCase()
  const matches = useMemo(() => {
    if (!trimmed) return null
    const result = new Map<string, Set<number>>()
    for (const entry of structuralModels) {
      const tree = trees.get(entry.id)
      const doc = documents[entry.id]
      const rooms = roomsByModel.get(entry.id)!
      const found = new Set<number>()
      const test = (id: number) => { if (elementMatches(entry.model, doc, rooms, id, trimmed)) found.add(id) }
      for (const id of tree?.ids ?? []) test(id)
      for (const room of rooms.keys()) test(room)
      for (const grid of entry.model.grids) test(grid.expressID)
      result.set(entry.id, found)
    }
    return result
  }, [documents, structuralModels, roomsByModel, trees, trimmed])
  const segmentList = useMemo(
    () => buildSegments(modelIds, trees, { expanded, limits }, matches),
    [expanded, limits, matches, modelIds, trees],
  )
  const totalRows = segmentList.totalRows
  const classColors = useMemo(() => lens === 'class' ? new Map(structuralModels.map(entry => [entry.id, semanticColorMap(entry.model.categories.keys(), paletteSeed)])) : null, [lens, structuralModels, paletteSeed])
  const materialColors = useMemo(() => lens === 'material' ? materialDiagramColors(structuralModels) : null, [lens, structuralModels])
  const roomColors = useMemo(() => geometryMode === 'rooms' ? new Map(structuralModels.map(entry => [entry.id, roomColorMap(entry.model.rooms ?? [], paletteSeed)])) : null, [geometryMode, structuralModels, paletteSeed])

  // Virtualised: only the rows in view, plus a margin, are in the DOM.
  const scrollRef = useRef<HTMLDivElement>(null)
  const findRef = useRef<HTMLInputElement>(null)
  const [view, setView] = useState({ top: 0, height: 800 })
  const rowHeight = useRowHeight()
  useLayoutEffect(() => {
    const element = scrollRef.current
    if (!element) return
    const measure = () => setView({ top: element.scrollTop, height: element.clientHeight || 800 })
    measure()
    const observer = new ResizeObserver(measure)
    observer.observe(element)
    return () => observer.disconnect()
  }, [])
  const [focusKey, setFocusKey] = useState<string | null>(null)
  const focusPending = useRef(false)
  const scrollToIndex = useCallback((index: number) => {
    const element = scrollRef.current
    if (!element || index < 0) return
    const top = index * rowHeight, bottom = top + rowHeight
    let next = element.scrollTop
    if (top < next) next = top
    else if (bottom > next + element.clientHeight) next = bottom - element.clientHeight
    if (next !== element.scrollTop) { element.scrollTop = next; setView({ top: next, height: element.clientHeight || 800 }) }
  }, [rowHeight])
  useLayoutEffect(() => {
    if (!focusPending.current || !focusKey) return
    focusPending.current = false
    scrollRef.current?.querySelector<HTMLElement>(`[data-key="${CSS.escape(focusKey)}"]`)?.focus({ preventScroll: true })
  })
  const moveFocus = (index: number) => {
    const clamped = Math.max(0, Math.min(totalRows - 1, index))
    const row = rowAt(segmentList, modelsById, clamped)
    if (!row) return
    focusPending.current = true
    setFocusKey(row.key)
    scrollToIndex(clamped)
  }

  // A selection made elsewhere (3D, a result, the inspector) opens its groups and scrolls to it,
  // as does one made in Find results once the query clears. Skip work while Navigator is closed.
  const treeSelection = useRef<ElementRef | null>(null)
  const searching = trimmed !== ''
  const setQuery = (value: string) => {
    if (!value.trim()) treeSelection.current = null
    treeStore.setState({ query: value })
  }
  const rangeAnchor = useRef<ElementRef | null>(null)
  useEffect(() => {
    rangeAnchor.current = rangeAnchorAfterSelection(rangeAnchor.current, primary, treeSelection.current, primary?.modelId ?? '')
    if (!modelTabOpen || !primary || primary === treeSelection.current) return
    const tree = trees.get(primary.modelId)
    const path = tree?.paths.get(primary.expressID)
    if (!path) return
    const current = treeStore.getState()
    const missing = path.filter(key => !current.expanded.has(key))
    const groupKey = path.at(-1)!
    const group = groupLookup(tree!).get(groupKey)
    const position = group?.leaves ? leafPosition(group.leaves, primary.expressID) : -1
    const limit = current.limits.get(groupKey) ?? LEAF_PAGE
    const rootClosed = current.expanded.has(`!${primary.modelId}`)
    if (missing.length || position >= limit || rootClosed) {
      const next = new Set(current.expanded)
      for (const key of missing) if (key !== primary.modelId) next.add(key)
      next.delete(`!${primary.modelId}`)
      const nextLimits = position >= limit ? new Map(current.limits).set(groupKey, Math.ceil((position + 1) / LEAF_PAGE) * LEAF_PAGE) : current.limits
      treeStore.setState({ expanded: next, limits: nextLimits })
    }
  }, [modelTabOpen, primary, trees, searching])
  useEffect(() => {
    if (!modelTabOpen || !primary || primary === treeSelection.current) return
    const index = findLeafRowIndex(segmentList, primary.modelId, primary.expressID)
    if (index >= 0) scrollToIndex(index)
  }, [modelTabOpen, primary, segmentList, scrollToIndex])
  // A keyboard request to edit with nothing selected lands in the find field.
  useEffect(() => { if (editing && takeEditFocus('filter')) findRef.current?.focus() }, [editing])

  const leafIdsForModel = (modelId: string) => {
    const ids: number[] = []
    for (const seg of segmentList.segments) {
      if (seg.kind !== 'leaves' || seg.leaf === 'grid' || seg.modelId !== modelId) continue
      for (let i = 0; i < seg.count; i++) ids.push(seg.ids[i]!)
    }
    return ids
  }
  const choose = (entry: ViewerModel, id: number, keyboard: boolean, additive = false, range = false, fallbackAnchor?: number) => {
    const viewer = viewerStore.getState()
    if (range) {
      const anchor = rangeAnchor.current?.modelId === entry.id ? rangeAnchor.current.expressID : fallbackAnchor ?? (primary?.modelId === entry.id ? primary.expressID : undefined)
      const leaves = leafIdsForModel(entry.id)
      const start = anchor === undefined ? -1 : leaves.indexOf(anchor), end = leaves.indexOf(id)
      if (start >= 0 && end >= 0) {
        rangeAnchor.current = { modelId: entry.id, expressID: leaves[start] }
        const ordered = start <= end ? leaves.slice(start, end + 1) : leaves.slice(end, start + 1).reverse()
        viewer.selectMany(refs(entry, ordered), additive)
        treeSelection.current = viewerStore.getState().primarySelection
        return
      }
    }
    rangeAnchor.current = { modelId: entry.id, expressID: id }
    const inspect = keyboard && !additive && !range
    if (inspect) openInspector()
    requestEditFocus(inspect ? 'field' : null)
    viewer.select({ modelId: entry.id, expressID: id }, additive || range)
    treeSelection.current = viewerStore.getState().primarySelection
    if (inspect && primary?.modelId === entry.id && primary.expressID === id) requestAnimationFrame(fulfillEditFocus)
  }
  const twist = useCallback((key: string) => {
    const current = treeStore.getState()
    const next = new Set(current.expanded)
    if (next.has(key)) next.delete(key)
    else next.add(key)
    treeStore.setState({ expanded: next })
  }, [])
  // Roots are open by default; their key is stored when closed.
  const twistRow = (row: Row) => row.type === 'root' ? twist(`!${row.key}`) : twist(row.key)
  const onRow = (row: Row, event: MouseEvent) => {
    setFocusKey(row.key)
    const viewer = viewerStore.getState()
    const extend = event.shiftKey || event.ctrlKey || event.metaKey
    if (row.type === 'more') {
      // The row goes; focus moves to the first row it revealed, in the same place.
      treeStore.setState(current => ({ limits: new Map(current.limits).set(row.group, row.shown + LEAF_PAGE) }))
      focusPending.current = true
      setFocusKey(row.next)
      return
    }
    if (row.type === 'root') { viewer.setActiveModel(row.entry.id); return }
    if (row.type === 'group') {
      if (!row.group.ids.length) { twistRow(row); return }
      viewer.selectMany(refs(row.entry, row.group.ids), extend)
      treeSelection.current = viewerStore.getState().primarySelection
      return
    }
    choose(row.entry, row.id, event.detail === 0, event.ctrlKey || event.metaKey, event.shiftKey)
  }
  const onDouble = (row: Row) => {
    const viewer = viewerStore.getState()
    if (row.type === 'leaf' && row.leaf === 'room') {
      // Today's enter-room: in Rooms geometry the room is framed instead.
      const ref = { modelId: row.entry.id, expressID: row.id }
      if (viewer.geometryMode === 'rooms') viewer.selectAndFocus(ref)
      else viewer.selectAndEnterRoom(ref)
      treeSelection.current = viewerStore.getState().primarySelection
      return
    }
    if (row.type === 'leaf' || row.type === 'group') viewer.requestFocusSelected()
  }
  const onKey = (row: Row, event: KeyboardEvent<HTMLDivElement>) => {
    if (event.target !== event.currentTarget) return
    const index = findRowIndexByKey(segmentList, row.key)
    const expandable = row.type === 'root' || row.type === 'group'
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp' || event.key === 'Home' || event.key === 'End') {
      event.preventDefault()
      const next = event.key === 'Home' ? 0 : event.key === 'End' ? totalRows - 1 : index + (event.key === 'ArrowDown' ? 1 : -1)
      if (next < 0) { findRef.current?.focus(); return }
      const target = rowAt(segmentList, modelsById, next)
      if (event.shiftKey && row.type === 'leaf' && target?.type === 'leaf' && target.entry === row.entry) choose(row.entry, target.id, true, event.ctrlKey || event.metaKey, true, row.id)
      moveFocus(next)
    } else if (event.key === 'ArrowRight' && expandable) {
      event.preventDefault()
      if (!row.open) twistRow(row)
      else moveFocus(index + 1)
    } else if (event.key === 'ArrowLeft') {
      event.preventDefault()
      if (expandable && row.open) { twistRow(row); return }
      for (let parent = index - 1; parent >= 0; parent--) {
        const candidate = rowAt(segmentList, modelsById, parent)
        if (candidate && candidate.depth < row.depth) { moveFocus(parent); return }
      }
    } else if (event.key === 'Enter' || event.key === ' ') {
      event.preventDefault()
      onRow(row, { detail: 0, shiftKey: false, ctrlKey: event.ctrlKey, metaKey: event.metaKey } as MouseEvent)
    }
  }
  const prefetch = (row: Row) => {
    if (row.type !== 'leaf' || row.leaf !== 'element') return
    const edit = editStore.getState()
    if (edit.editingId === row.entry.id && !edit.busy) void edit.inspect(row.entry.id, row.id).catch(() => {})
  }
  const firstMatch = useMemo(() => trimmed ? findFirstLeafRow(segmentList, modelsById) : undefined, [modelsById, segmentList, trimmed])
  useEffect(() => {
    const edit = editStore.getState()
    if (trimmed && firstMatch && edit.editingId === firstMatch.entry.id && !edit.busy) void edit.inspect(firstMatch.entry.id, firstMatch.id).catch(() => {})
  }, [firstMatch, trimmed])

  const first = Math.max(0, Math.floor(view.top / rowHeight) - OVERSCAN)
  const last = Math.min(totalRows, Math.ceil((view.top + view.height) / rowHeight) + OVERSCAN)
  const focusIndex = useMemo(() => findRowIndexByKey(segmentList, focusKey), [focusKey, segmentList])
  const stopIndex = focusIndex >= 0 ? focusIndex : totalRows > 0 ? 0 : -1
  const tabStop = stopIndex >= 0 ? rowAt(segmentList, modelsById, stopIndex)?.key : undefined
  // The tab stop stays in the DOM when it scrolls out of the window, so Tab and focus never land elsewhere.
  const shown = stopIndex >= 0 && (stopIndex < first || stopIndex >= last)
    ? (stopIndex < first ? [stopIndex] : []).concat(range(first, last), stopIndex >= last ? [stopIndex] : [])
    : range(first, last)
  const active = models.find(entry => entry.id === activeModelId)
  const describe = (row: Row) => {
    if (row.type === 'more') return { name: '', figure: '', marker: null, swatch: undefined }
    const entry = row.entry
    if (row.type === 'root') return { name: entry.model.name, figure: entry.model.streaming ? 'Streaming…' : row.tree.ids.length.toLocaleString(), marker: null, swatch: undefined }
    if (row.type === 'group') {
      const group = row.group
      const swatch = group.kind === 'class' ? classColors?.get(entry.id)?.get(group.category!) : group.kind === 'material' ? materialColors?.get(group.material ?? '') : undefined
      return { name: group.name, figure: row.count.toLocaleString(), marker: null, swatch }
    }
    const doc = documents[entry.id]
    const name = elementName(entry.model, doc, row.id, roomsByModel.get(entry.id)!)
    if (row.leaf === 'room') return { name, figure: roomAreas.get(entry.id)?.get(row.id) ?? '', marker: null, swatch: roomColors?.get(entry.id)?.get(row.id) }
    const changed = doc?.ledger?.affectedIDs
    const marker = changed && binaryHas(changed, row.id) ? 'ink' as const : failing?.modelId === entry.id && failing.ids.has(row.id) ? 'fail' as const : null
    return { name, figure: `#${row.id}`, marker, swatch: undefined }
  }
  return <>
    <div className="sheet-ctl tree-ctl">
      <span className="seg sm" role="group" aria-label="Group by">
        {(['storey', 'class', 'material'] as const).map(value => <button key={value} type="button" aria-pressed={grouping === value} onClick={() => setGrouping(value)}>{value[0]!.toUpperCase() + value.slice(1)}</button>)}
      </span>
      <label className="find"><Search {...SMALL_ICON} />
        <input ref={findRef} aria-label="Find element" placeholder="Find" value={query} onChange={event => setQuery(event.target.value)} onKeyDown={event => {
          if (event.key === 'Enter' && query === deferredQuery) {
            const leaf = findFirstLeafRow(segmentList, modelsById, true)
            if (leaf) { event.preventDefault(); choose(leaf.entry, leaf.id, true) }
          }
          if (event.key === 'ArrowDown' && totalRows) { event.preventDefault(); moveFocus(0) }
          if (event.key === 'Escape' && query) { event.preventDefault(); event.stopPropagation(); setQuery('') }
        }} />
      </label>
    </div>
    <div ref={scrollRef} className="sheet-scroll tree-scroll" onScroll={event => setView({ top: event.currentTarget.scrollTop, height: event.currentTarget.clientHeight || 800 })}>
      <div role="tree" aria-label="Model elements" aria-multiselectable="true" className="tree" style={{ height: totalRows * rowHeight }}>
        {shown.map(index => {
          const row = rowAt(segmentList, modelsById, index)
          if (!row) return null
          const { name, figure, marker, swatch } = describe(row)
          const cut = row.type === 'group' && row.group.kind === 'storey' && storeyCut?.modelId === row.entry.id && storeyCut.expressID === row.group.level
          return <TreeRow key={row.key} row={row} top={index * rowHeight} focused={row.key === tabStop} multi={models.length > 1} active={row.type === 'root' && row.entry === active}
            swatch={swatch} name={name} figure={figure} marker={marker} cut={cut} onRow={onRow} onDouble={onDouble} onKey={onKey} onTwist={() => twistRow(row)} onPrefetch={prefetch} />
        })}
      </div>
      {trimmed && !segmentList.hasLeaves && <p className="tree-empty">No elements match “{query.trim()}”.</p>}
    </div>
  </>
}

function range(start: number, end: number) {
  return Array.from({ length: Math.max(0, end - start) }, (_, index) => start + index)
}

function binaryHas(ids: readonly number[], id: number) {
  let low = 0, high = ids.length
  while (low < high) { const middle = (low + high) >> 1; if (ids[middle]! < id) low = middle + 1; else high = middle }
  return ids[low] === id
}
