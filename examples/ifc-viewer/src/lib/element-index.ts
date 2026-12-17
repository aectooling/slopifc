import { ifcClassName } from '@aectooling/slopifc-wasm'
import type { EditDocument } from '../stores/edit-store'
import type { ElementRef, IfcRoom, LoadedIfc, ViewerModel } from '../types'
import { displayEditKey } from './edit-values'

/**
 * Find over a model's elements, rooms and grids: the Model tree's find field
 * and the command palette share it.
 *
 * Each model has one table of its products with geometry, minus deleted
 * ones, in flat arrays: the name in the file as lower-case search text,
 * class, and metadata row. The table is keyed on what a scene refresh
 * replaces, so an authored wall or a deleted door shows up in the next
 * search. What changes while editing is small and read at search time over
 * the table: room names, live identities an edit published, and unsaved
 * names. GlobalIds are not copied per element: the palette searches the
 * metadata's GlobalId column, decoded into a few long strings. Both are
 * built in short slices (#357): a keystroke does at most one slice of the
 * work and searches what is ready.
 */
type FindTable = {
  key: readonly unknown[]
  ids: number[]
  category: string[]
  position: Map<number, number>
  /** The distinct categories, for matching a class once per query. */
  categories: Set<string>
  /** `name #id` from the file, lower case; unset until its row is filled. */
  text: string[]
  /** The element's metadata row, or -1. */
  meta: Int32Array
  /** `rows` reads the instances, `names` the metadata's Name column, `rest` fills rows the metadata has no name for. */
  phase: 'rows' | 'names' | 'rest' | 'done'
  cursor: number
}

/** How long one slice of index work may take, in ms. */
const SLICE = 8
/** Rows between clock checks: small enough that a slice ends close to its budget. */
const STEP = 256

type Utf8 = Extract<ReturnType<NonNullable<LoadedIfc['snapshot']['metadata']>['column']>, { kind: 'utf8' }>
function utf8(model: LoadedIfc, name: 'Name' | 'GlobalId'): Utf8 | undefined {
  const values = model.snapshot.metadata?.column(name)
  return values?.kind === 'utf8' ? values : undefined
}

function datumName(model: LoadedIfc, id: number) {
  return model.levels.find(level => level.expressID === id)?.name ?? model.grids.find(grid => grid.expressID === id)?.name
}
/** The name in the file. */
function storedName(model: LoadedIfc, id: number, meta: number) {
  return (meta >= 0 ? utf8(model, 'Name')?.get(meta) : undefined) ?? datumName(model, id)
}
const lower = (name: string, id: number) => `${name} #${id}`.toLowerCase()

const tables = new WeakMap<LoadedIfc, FindTable>()
function tableOf(model: LoadedIfc): FindTable {
  const cached = tables.get(model)
  if (cached && cached.key[0] === model.instances && cached.key[1] === model.unavailableIDs && cached.key[2] === model.snapshot.metadata) return cached
  const table: FindTable = {
    key: [model.instances, model.unavailableIDs, model.snapshot.metadata],
    ids: [], category: [], position: new Map(), categories: new Set(), text: [], meta: new Int32Array(0), phase: 'rows', cursor: 0,
  }
  tables.set(model, table)
  return table
}

/** Builds the table until it is done or `deadline` passes; true when done. Each step checks the clock. */
function advance(model: LoadedIfc, table: FindTable, deadline: number) {
  while (table.phase !== 'done') {
    if (performance.now() >= deadline) return false
    if (table.phase === 'rows') {
      const instances = model.instances
      const stop = Math.min(instances.length, table.cursor + STEP)
      for (; table.cursor < stop; table.cursor++) {
        const { expressID: id, category } = instances[table.cursor]!
        if (table.position.has(id) || model.unavailableIDs?.has(id)) continue
        table.position.set(id, table.ids.length)
        table.ids.push(id)
        table.category.push(category)
        table.categories.add(category)
      }
      if (table.cursor < instances.length) continue
      table.text = new Array<string>(table.ids.length)
      table.meta = new Int32Array(table.ids.length).fill(-1)
      table.phase = 'names'
      table.cursor = 0
    } else if (table.phase === 'names') {
      const metadata = model.snapshot.metadata
      const names = utf8(model, 'Name')
      const count = names ? metadata?.count ?? 0 : 0
      const stop = Math.min(count, table.cursor + STEP)
      for (; table.cursor < stop; table.cursor++) {
        const id = Number(metadata!.expressIDs[table.cursor])
        const row = table.position.get(id)
        if (row === undefined || table.meta[row] !== -1) continue
        table.meta[row] = table.cursor
        const name = names!.get(table.cursor)
        if (name !== undefined) table.text[row] = lower(name, id)
      }
      if (table.cursor < count) continue
      table.phase = 'rest'
      table.cursor = 0
    } else {
      const stop = Math.min(table.ids.length, table.cursor + STEP)
      for (; table.cursor < stop; table.cursor++) {
        const row = table.cursor
        if (table.text[row] !== undefined) continue
        const id = table.ids[row]!
        table.text[row] = lower(storedName(model, id, table.meta[row]!) ?? `Element #${id}`, id)
      }
      if (table.cursor === table.ids.length) table.phase = 'done'
    }
  }
  return true
}

/** The whole table, now: the Model tree filters every element at once. */
function complete(model: LoadedIfc) {
  const table = tableOf(model)
  advance(model, table, Infinity)
  return table
}

/** Rooms that are not among the products with geometry, and still available: found after them. */
function extraRooms(model: LoadedIfc, table: FindTable) {
  return (model.rooms ?? []).filter(room => !table.position.has(room.expressID) && !model.unavailableIDs?.has(room.expressID))
}

/**
 * Search text that overrides the file's, as lower-case `name #id`: names an
 * edit or a refresh published, then rooms (their scene names), then unsaved
 * names. Small, so it is read per search instead of rebuilding the table.
 */
function overlay(model: LoadedIfc, doc: EditDocument | undefined) {
  const names = new Map<number, string>()
  for (const [id, identity] of model.liveIdentity ?? []) if (identity.Name !== undefined) names.set(id, lower(identity.Name, id))
  const rooms = roomMap(model)
  for (const [id, room] of rooms) names.set(id, lower(room.name || `Room #${id}`, id))
  for (const [key, value] of Object.entries(doc?.values ?? {})) {
    if (!key.endsWith(':Name')) continue
    const id = Number(key.slice(0, -5))
    if (Number.isInteger(id) && !rooms.has(id)) names.set(id, lower(displayEditKey(value, ''), id))
  }
  return names
}

/** An element's name as the tree and the palette show it: live names overlay the immutable render metadata. */
export function elementName(model: LoadedIfc, doc: EditDocument | undefined, id: number, rooms: ReadonlyMap<number, IfcRoom>) {
  // A room reads as its name and long name, kept current by the scene.
  const room = rooms.get(id)
  if (room) return room.name || `Room #${id}`
  // A row with its text has its metadata row too; anything else waits for the whole table.
  let table = tableOf(model), row = table.position.get(id)
  if (row === undefined || table.text[row] === undefined) { table = complete(model); row = table.position.get(id) }
  const original = model.liveIdentity?.get(id)?.Name ?? storedName(model, id, row === undefined ? -1 : table.meta[row]!) ?? `Element #${id}`
  const value = doc?.values[`${id}:Name`]
  return (value === undefined ? original : displayEditKey(value, original)) || `Element #${id}`
}

/** The element's IFC class as people write it: `IfcWall`. Read from the current scene, so authored products have one. */
export function elementClass(model: LoadedIfc, id: number) {
  const table = tableOf(model)
  // The palette shows only rows a built table found; an unbuilt one is read directly.
  const row = table.phase === 'rows' ? undefined : table.position.get(id)
  // A meshless room or a grid is known without scanning the instances.
  const category = row !== undefined ? table.category[row]
    : roomMap(model).has(id) ? 'IFCSPACE'
    : model.grids.some(grid => grid.expressID === id) ? 'IFCGRID'
    : model.instances.find(item => item.expressID === id)?.category
  return category ? ifcClassName(category) : ''
}

/** The tree's match: name and `#id` against a lower-case query. GlobalIds are the palette's. */
export function elementMatches(model: LoadedIfc, doc: EditDocument | undefined, rooms: ReadonlyMap<number, IfcRoom>, id: number, query: string) {
  const room = rooms.get(id)
  if (room) return lower(room.name || `Room #${id}`, id).includes(query)
  const unsaved = doc?.values[`${id}:Name`]
  if (unsaved !== undefined) return lower(displayEditKey(unsaved, ''), id).includes(query)
  const live = model.liveIdentity?.get(id)?.Name
  if (live !== undefined) return lower(live, id).includes(query)
  const table = complete(model)
  const row = table.position.get(id)
  return (row === undefined ? lower(storedName(model, id, -1) ?? `Element #${id}`, id) : table.text[row]!).includes(query)
}

/** Rooms by id, per model. */
const roomMaps = new WeakMap<readonly IfcRoom[], ReadonlyMap<number, IfcRoom>>()
const NO_ROOMS: readonly IfcRoom[] = []
export function roomMap(model: LoadedIfc): ReadonlyMap<number, IfcRoom> {
  const rooms = model.rooms ?? NO_ROOMS
  let map = roomMaps.get(rooms)
  if (!map) roomMaps.set(rooms, map = new Map(rooms.map(room => [room.expressID, room])))
  return map
}

/**
 * The metadata's GlobalId column, lower case, as one string per chunk of
 * rows. GlobalIds are ASCII, so a single-byte decode keeps character and byte
 * offsets equal and the column's offsets find the row of a hit.
 */
type GuidIndex = { chunks: { text: string; first: number }[]; cursor: number; done: boolean }
const GUID_ROWS = 2048
const guidIndexes = new WeakMap<object, GuidIndex>()
function guidIndexOf(model: LoadedIfc): GuidIndex {
  const owner = model.snapshot.metadata ?? model
  let index = guidIndexes.get(owner)
  if (!index) guidIndexes.set(owner, index = { chunks: [], cursor: 0, done: !utf8(model, 'GlobalId') })
  return index
}
const latin1 = new TextDecoder('latin1')
function advanceGuids(model: LoadedIfc, index: GuidIndex, deadline: number) {
  const column = utf8(model, 'GlobalId')
  while (!index.done) {
    if (performance.now() >= deadline) return false
    const rows = column!.offsets.length - 1
    const end = Math.min(rows, index.cursor + GUID_ROWS)
    index.chunks.push({ text: latin1.decode(column!.data.subarray(column!.offsets[index.cursor], column!.offsets[end])).toLowerCase(), first: index.cursor })
    index.cursor = end
    index.done = end >= rows
  }
  return true
}

/** Metadata rows whose GlobalId holds `query` (lower case), or equals it when `whole`. */
function guidRows(model: LoadedIfc, index: GuidIndex, query: string, whole: boolean, visit: (row: number) => void) {
  const column = utf8(model, 'GlobalId')
  if (!column) return
  const { offsets, present } = column
  for (const { text, first } of index.chunks) {
    const base = offsets[first]!
    let last = first
    for (let at = text.indexOf(query); at >= 0; at = text.indexOf(query, at + 1)) {
      const byte = base + at
      // The row holding this byte: the last whose start is at or before it.
      let low = last, high = offsets.length - 2
      while (low < high) { const mid = (low + high + 1) >> 1; if (offsets[mid]! <= byte) low = mid; else high = mid - 1 }
      last = low
      const end = offsets[low + 1]!
      if (present[low] !== 1 || byte + query.length > end || (whole && (byte !== offsets[low] || byte + query.length !== end))) continue
      visit(low)
      at = end - base - 1
    }
  }
}

/**
 * The rows a palette search shows, how many matched in all, and whether the
 * index is still being built. `all` returns exactly the matches this search
 * counted (Select all acts on what its row says, never on a later state).
 */
export type ElementSearch = { total: number; shown: readonly ElementRef[]; all: () => ElementRef[]; indexing: boolean }
const EMPTY: ElementSearch = { total: 0, shown: [], all: () => [], indexing: false }

/**
 * Builds every model's index in slices while the palette is open, so the
 * first keystroke on a heavy model does not pay for it. Calls `ready` when a
 * model's index is done, for a search made earlier to run again. Returns a
 * function that stops the warm-up.
 */
export function warmElementIndex(models: readonly ViewerModel[], ready?: () => void) {
  let timer: ReturnType<typeof setTimeout> | undefined
  const slice = () => {
    const deadline = performance.now() + SLICE
    let pending = false, finished = false
    for (const entry of models) {
      const table = tableOf(entry.model), index = guidIndexOf(entry.model)
      if (table.phase === 'done' && index.done) continue
      const done = advance(entry.model, table, deadline) && advanceGuids(entry.model, index, deadline)
      if (done) finished = true
      else { pending = true; break }
    }
    if (finished) ready?.()
    if (pending) timer = setTimeout(slice, 0)
  }
  timer = setTimeout(slice, 0)
  return () => clearTimeout(timer)
}

const classNames = new Map<string, string>()
const lowerClass = (category: string) => {
  let name = classNames.get(category)
  if (name === undefined) classNames.set(category, name = ifcClassName(category).toLowerCase())
  return name
}
/** An IFC GlobalId: 22 characters of its base-64 alphabet. */
const GLOBAL_ID = /^[0-9A-Za-z_$]{22}$/
/** Part of a GlobalId worth looking for: four or more characters of its alphabet. */
const GUID_PART = /^[0-9a-z_$]{4,}$/

/**
 * The palette's element search across every open model: name, class, `#id`
 * and GlobalId. It first does at most one slice of index work, then searches
 * what is built; `indexing` says some of it is not. `#id` and a whole
 * GlobalId are looked up, not ranked. A scan keeps only the first `limit`
 * rows: an exact id first, then names that start with the query, then the
 * rest, in model order; it counts the others.
 */
export function findElements(models: readonly ViewerModel[], documents: Readonly<Record<string, EditDocument | undefined>>, query: string, limit = 50): ElementSearch {
  const raw = query.trim()
  const trimmed = raw.toLowerCase()
  if (!trimmed) return EMPTY
  const deadline = performance.now() + SLICE
  let indexing = false
  for (const entry of models) {
    const table = tableOf(entry.model)
    if (!advance(entry.model, table, deadline) || !advanceGuids(entry.model, guidIndexOf(entry.model), deadline)) indexing = true
  }
  const hash = /^#(\d+)$/.exec(trimmed)
  if (hash) return lookup(models, indexing, () => [Number(hash[1])])
  if (GLOBAL_ID.test(raw)) {
    const found = lookup(models, indexing, model => {
      const ids: number[] = []
      const column = utf8(model, 'GlobalId')
      guidRows(model, guidIndexOf(model), trimmed, true, meta => {
        const id = Number(model.snapshot.metadata!.expressIDs[meta])
        if (column?.get(meta) === raw && model.liveIdentity?.get(id)?.GlobalId === undefined) ids.push(id)
      })
      for (const [id, identity] of model.liveIdentity ?? []) if (identity.GlobalId === raw) ids.push(id)
      return ids
    })
    if (found.total) return found
  }
  return scan(models, documents, trimmed, limit, indexing)
}

/** A product whose row is built, or an available room. */
function findable(model: LoadedIfc, table: FindTable, id: number) {
  const row = table.position.get(id)
  if (row !== undefined) return table.text[row] !== undefined
  return table.phase !== 'rows' && roomMap(model).has(id) && !model.unavailableIDs?.has(id)
}

function lookup(models: readonly ViewerModel[], indexing: boolean, ids: (model: LoadedIfc) => number[]): ElementSearch {
  const shown: ElementRef[] = []
  for (const entry of models) {
    const table = tableOf(entry.model)
    for (const id of new Set(ids(entry.model))) if (findable(entry.model, table, id)) shown.push({ modelId: entry.id, expressID: id })
  }
  return { total: shown.length, shown, all: () => [...shown], indexing }
}

/** Ids whose GlobalId, from the file or a live identity, holds the query. */
function guidMatches(model: LoadedIfc, query: string) {
  const ids = new Set<number>()
  if (!GUID_PART.test(query)) return ids
  const live = model.liveIdentity
  guidRows(model, guidIndexOf(model), query, false, meta => {
    const id = Number(model.snapshot.metadata!.expressIDs[meta])
    if (live?.get(id)?.GlobalId === undefined) ids.add(id)
  })
  for (const [id, identity] of live ?? []) if (identity.GlobalId?.toLowerCase().includes(query)) ids.add(id)
  return ids
}

function scan(models: readonly ViewerModel[], documents: Readonly<Record<string, EditDocument | undefined>>, query: string, limit: number, indexing: boolean): ElementSearch {
  const exactId = /^\d+$/.test(query) ? Number(query) : null
  const exact: ElementRef[] = [], prefix: ElementRef[] = [], rest: ElementRef[] = []
  // Every match, by model, so Select all acts on exactly this result.
  const matched: [string, number[]][] = []
  let found: number[] = []
  const visit = (entry: ViewerModel, id: number, name: string) => {
    found.push(id)
    if (id === exactId) exact.push({ modelId: entry.id, expressID: id })
    else if (name.startsWith(query)) { if (prefix.length < limit) prefix.push({ modelId: entry.id, expressID: id }) }
    else if (rest.length < limit) rest.push({ modelId: entry.id, expressID: id })
  }
  for (const entry of models) {
    matched.push([entry.id, found = []])
    const model = entry.model, table = tableOf(model)
    const names = overlay(model, documents[entry.id])
    const guids = guidMatches(model, query)
    const classes = new Set<string>()
    for (const category of table.categories) if (lowerClass(category).includes(query)) classes.add(category)
    const { ids, text, category } = table
    for (let row = 0; row < text.length; row++) {
      const filled = text[row]
      if (filled === undefined) continue
      const id = ids[row]!
      const name = names.size ? names.get(id) ?? filled : filled
      if (name.includes(query) || classes.has(category[row]!) || guids.has(id)) visit(entry, id, name)
    }
    if (table.phase === 'rows') continue
    const spaces = lowerClass('IFCSPACE').includes(query)
    for (const room of extraRooms(model, table)) {
      const name = names.get(room.expressID)!
      if (spaces || name.includes(query) || guids.has(room.expressID)) visit(entry, room.expressID, name)
    }
  }
  const shown = [...exact, ...prefix, ...rest].slice(0, limit)
  const total = matched.reduce((sum, [, ids]) => sum + ids.length, 0)
  return { total, shown, indexing, all: () => matched.flatMap(([modelId, ids]) => ids.map(expressID => ({ modelId, expressID }))) }
}
