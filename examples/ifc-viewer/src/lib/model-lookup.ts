import type { LoadedIfc, ViewerInstance } from '../types'

type ProductStructureSnapshot = NonNullable<LoadedIfc['snapshot']['productStructure']>[number]

type InstanceIndex = {
  source: readonly ViewerInstance[]
  byExpressID: Map<number, ViewerInstance[]>
  categoryByExpressID: Map<number, string>
}

type MetadataIndex = {
  source: LoadedIfc['snapshot']['metadata']
  rowByExpressID: Map<number, number>
}

type StructureIndex = {
  source: readonly ProductStructureSnapshot[] | undefined
  byExpressID: Map<number, ProductStructureSnapshot>
}

type LevelIndex = {
  source: LoadedIfc['levels']
  datumRevision: number | undefined
  byExpressID: Map<number, LoadedIfc['levels'][number]>
}

type ModelLookupCache = {
  instances?: InstanceIndex
  metadata?: MetadataIndex
  structure?: StructureIndex
  levels?: LevelIndex
}

const lookupCaches = new WeakMap<LoadedIfc, ModelLookupCache>()
const EMPTY_INSTANCES: readonly ViewerInstance[] = []

function cacheOf(model: LoadedIfc): ModelLookupCache {
  let cache = lookupCaches.get(model)
  if (!cache) {
    cache = {}
    lookupCaches.set(model, cache)
  }
  return cache
}

function instanceIndex(model: LoadedIfc): InstanceIndex {
  const cache = cacheOf(model)
  if (cache.instances && cache.instances.source === model.instances) return cache.instances
  const byExpressID = new Map<number, ViewerInstance[]>()
  const categoryByExpressID = new Map<number, string>()
  const instances = model.instances
  for (let i = 0; i < instances.length; i++) {
    const item = instances[i]!
    const id = item.expressID
    const list = byExpressID.get(id)
    if (list !== undefined) list.push(item)
    else {
      byExpressID.set(id, [item])
      categoryByExpressID.set(id, item.category)
    }
  }
  cache.instances = { source: instances, byExpressID, categoryByExpressID }
  return cache.instances
}

function metadataIndex(model: LoadedIfc): MetadataIndex {
  const cache = cacheOf(model)
  const metadata = model.snapshot?.metadata
  if (cache.metadata && cache.metadata.source === metadata) return cache.metadata
  const rowByExpressID = new Map<number, number>()
  if (metadata) {
    const ids = metadata.expressIDs
    for (let row = 0; row < metadata.count; row++) {
      rowByExpressID.set(Number(ids[row]), row)
    }
  }
  cache.metadata = { source: metadata, rowByExpressID }
  return cache.metadata
}

function structureIndex(model: LoadedIfc): StructureIndex {
  const cache = cacheOf(model)
  const rows = model.liveStructure?.productStructure ?? model.snapshot?.productStructure
  if (cache.structure && cache.structure.source === rows) return cache.structure
  const byExpressID = new Map<number, ProductStructureSnapshot>()
  if (rows) {
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]!
      byExpressID.set(row.expressID, row)
    }
  }
  cache.structure = { source: rows, byExpressID }
  return cache.structure
}

function levelIndex(model: LoadedIfc): LevelIndex {
  const cache = cacheOf(model)
  if (cache.levels && cache.levels.source === model.levels && cache.levels.datumRevision === model.datumRevision) {
    return cache.levels
  }
  const byExpressID = new Map<number, LoadedIfc['levels'][number]>()
  for (let i = 0; i < model.levels.length; i++) {
    const level = model.levels[i]!
    byExpressID.set(level.expressID, level)
  }
  cache.levels = { source: model.levels, datumRevision: model.datumRevision, byExpressID }
  return cache.levels
}

export function instancesForExpressID(model: LoadedIfc, id: number): readonly ViewerInstance[] {
  return instanceIndex(model).byExpressID.get(id) ?? EMPTY_INSTANCES
}

export function firstInstanceForExpressID(model: LoadedIfc, id: number): ViewerInstance | undefined {
  return instanceIndex(model).byExpressID.get(id)?.[0]
}

export function hasRenderedInstance(model: LoadedIfc, id: number): boolean {
  return instanceIndex(model).byExpressID.has(id)
}

export function categoryForExpressID(model: LoadedIfc, id: number): string | undefined {
  const live = model.liveIdentity?.get(id)?.['IFC class']
  if (live) return live
  const fromInstance = instanceIndex(model).categoryByExpressID.get(id)
  if (fromInstance) return fromInstance
  const metadata = model.snapshot?.metadata
  if (!metadata) return undefined
  const row = metadataIndex(model).rowByExpressID.get(id)
  return row !== undefined ? model.snapshot.typeNames.get(metadata.typeIDs[row]!) : undefined
}

export function metadataRowForExpressID(model: LoadedIfc, id: number): number {
  return metadataIndex(model).rowByExpressID.get(id) ?? -1
}

export function metadataTextForExpressID(model: LoadedIfc, id: number, column: string): string | undefined {
  const metadata = model.snapshot?.metadata
  if (!metadata) return undefined
  const row = metadataIndex(model).rowByExpressID.get(id)
  if (row === undefined) return undefined
  const values = metadata.column(column)
  return values?.kind === 'utf8' ? values.get(row) ?? undefined : undefined
}

export function structureForExpressID(model: LoadedIfc, id: number): ProductStructureSnapshot | undefined {
  return structureIndex(model).byExpressID.get(id)
}

export function levelNameForExpressID(model: LoadedIfc, levelId: number | null | undefined): string | undefined {
  if (levelId == null) return undefined
  return levelIndex(model).byExpressID.get(levelId)?.name
}

export function clearModelLookup(model: LoadedIfc): void {
  lookupCaches.delete(model)
}
