import type {
  IfcElementDataSnapshot,
  IfcMetadataTable,
  IfcOwnedSnapshot,
} from '@aectooling/slopifc-wasm'
import { withBimUnit } from './bim-context'
import type {
  IfcLevel,
  PropertyRow,
  PropertySection,
  ViewerInstance,
} from '../types'

const ATTRIBUTE_ORDER = [
  'Name',
  'GlobalId',
  'Description',
  'ObjectType',
  'PredefinedType',
  'Tag',
]

function columnDisplay(table: IfcMetadataTable, name: string, row: number): string | undefined {
  const column = table.column(name)
  if (column === undefined || column.present[row] !== 1) return undefined
  switch (column.kind) {
    case 'utf8':
      return column.get(row) ?? '—'
    case 'number':
      return String(column.values[row])
    case 'integer':
      return String(column.values[row])
    case 'ref':
      return `#${column.expressIDs[row]}`
  }
}

function directProperties(table: IfcMetadataTable | undefined, row: number | undefined): PropertyRow[] {
  if (table === undefined || row === undefined) return []
  const preferred = ATTRIBUTE_ORDER.filter((name) => table.columnNames.includes(name))
  const rest = table.columnNames.filter((name) => !preferred.includes(name))
  return [...preferred, ...rest].flatMap((name) => {
    const value = columnDisplay(table, name, row)
    return value === undefined ? [] : [{ name, value }]
  })
}

function withUnit(value: string, unit: string | null): string {
  return withBimUnit(value, unit)
}

/** Per-model cap shared with the session's element/definition/material caches. */
export const PROPERTY_CACHE_ENTRIES = 256

export type ElementPropertyResolver = {
  (expressID: number): Promise<readonly PropertySection[]>
  clearCache(): void
  dispose(): void
  readonly cacheSize: number
}

/** Build an indexed resolver for the grouped element information panel. */
export function createElementPropertyResolver(
  snapshot: IfcOwnedSnapshot,
  instances: readonly ViewerInstance[],
  levels: readonly IfcLevel[],
  loadElementData: (
    expressID: number,
  ) => Promise<IfcElementDataSnapshot | undefined> = async (expressID) => (
    snapshot.elementData?.find((item) => item.expressID === expressID)
  ),
  maxCacheEntries = PROPERTY_CACHE_ENTRIES,
  liveIdentity?: ReadonlyMap<number, Readonly<Record<string, string>>>,
): ElementPropertyResolver {
  if (!Number.isInteger(maxCacheEntries) || maxCacheEntries < 0) throw new RangeError('Invalid property cache bound')
  let disposed = false
  const metadataRows = new Map<number, number>()
  const instanceByExpressID = new Map<number, ViewerInstance>()
  const levelByExpressID = new Map<number, IfcLevel>()
  const structureByExpressID = new Map<number, NonNullable<IfcOwnedSnapshot['productStructure']>[number]>()
  let metadata: IfcMetadataTable | undefined
  let indexed = false
  // Inspection-only indices do not delay the first visible frame. The snapshot,
  // levels and public loading contract are still complete when loadIfc resolves.
  const ensureIndexed = () => {
    if (indexed) return
    indexed = true
    metadata = snapshot.metadata
    if (metadata !== undefined) {
      for (let row = 0; row < metadata.count; row++) {
        metadataRows.set(Number(metadata.expressIDs[row] ?? 0n), row)
      }
    }
    for (const instance of instances) {
      if (!instanceByExpressID.has(instance.expressID)) instanceByExpressID.set(instance.expressID, instance)
    }
    for (const level of levels) levelByExpressID.set(level.expressID, level)
    for (const item of snapshot.productStructure ?? []) structureByExpressID.set(item.expressID, item)
  }
  const cache = new Map<number, Promise<readonly PropertySection[]>>()

  const resolve = (
    expressID: number,
    elementData: IfcElementDataSnapshot | undefined,
  ): readonly PropertySection[] => {
    const sections: PropertySection[] = []
    const identity = directProperties(metadata, metadataRows.get(expressID))
    for (const [name, value] of Object.entries({ ...elementData?.identity, ...liveIdentity?.get(expressID) })) {
      const existing = identity.find(row => row.name === name)
      if (existing) existing.value = value || '—'
      else if (value) identity.push({ name, value })
    }
    if (identity.length > 0) sections.push({ key: 'identity', title: 'Identity', rows: identity })

    const instance = instanceByExpressID.get(expressID)
    const structure = structureByExpressID.get(expressID)
    const typeRows: PropertyRow[] = []
    if (instance !== undefined) typeRows.push({ name: 'IFC class', value: instance.category })
    if (structure?.typeName != null) typeRows.push({ name: 'Assigned type', value: structure.typeName })
    if (structure?.typeEntity != null) typeRows.push({ name: 'Type class', value: structure.typeEntity })
    if (structure?.predefinedType != null) typeRows.push({ name: 'Type predefined type', value: structure.predefinedType })
    if (typeRows.length > 0) sections.push({ key: 'type', title: 'Type', rows: typeRows })

    const assignedLevelID = structure?.levelExpressID ?? null
    const resolvedLevelID = instance?.levelExpressID ?? null
    if (assignedLevelID != null) {
      const level = levelByExpressID.get(assignedLevelID)
      sections.push({
        key: 'location',
        title: 'Location',
        badge: 'IFC assignment',
        rows: [{
          name: 'Assigned storey',
          value: level?.name ?? `#${assignedLevelID}`,
          detail: level?.ifcElevation == null ? undefined : `${level.ifcElevation.toFixed(2)} m elevation`,
        }],
      })
    } else if (resolvedLevelID != null) {
      const level = levelByExpressID.get(resolvedLevelID)
      sections.push({
        key: 'location',
        title: 'Location',
        badge: 'Geometry inference',
        rows: [{
          name: 'Inferred level',
          value: level?.name ?? `#${resolvedLevelID}`,
          detail: level?.ifcElevation == null ? undefined : `${level.ifcElevation.toFixed(2)} m elevation`,
        }],
      })
    }

    if (elementData !== undefined && elementData.materials.length > 0) {
      sections.push({
        key: 'materials',
        title: 'Materials',
        rows: elementData.materials.flatMap((material, index) => [
          {
            name: elementData.materials.length === 1 ? 'Material' : `Material ${index + 1}`,
            value: material.name,
            detail: `${material.source === 'type' ? 'Type assignment' : 'Element assignment'} · ${material.kind}`,
          },
          ...material.details.map((detail) => ({
            name: detail.name,
            value: withUnit(detail.value, detail.unit),
            fullValue: detail.fullValue ?? detail.value, unit: detail.unit, numericContext: elementData?.numericContext,
            detail: detail.valueType ?? undefined,
          })),
        ]),
      })
    }

    for (const set of elementData?.propertySets ?? []) {
      sections.push({
        key: `${set.kind}-${set.expressID}-${set.source}`,
        title: set.name,
        badge: set.kind === 'quantity-set'
          ? set.source === 'type' ? 'Type quantities' : 'Quantities'
          : set.source === 'type' ? 'Type property set' : 'Property set',
        rows: set.values.map((value) => ({
          name: value.name,
          value: withUnit(value.value, value.unit),
          fullValue: value.fullValue ?? value.value, unit: value.unit, numericContext: elementData?.numericContext,
          detail: value.valueType ?? undefined,
        })),
      })
    }

    return sections
  }

  const properties = (expressID: number) => {
    if (disposed) return Promise.reject(new Error('Element property resolver has been disposed'))
    ensureIndexed()
    const cached = cache.get(expressID)
    if (cached !== undefined) {
      cache.delete(expressID)
      cache.set(expressID, cached)
      return cached
    }

    const pending = Promise.resolve()
      .then(() => {
        if (disposed) throw new Error('Element property resolver has been disposed')
        return loadElementData(expressID)
      })
      .then((elementData) => {
        if (disposed) throw new Error('Element property resolver has been disposed')
        return resolve(expressID, elementData)
      })
    cache.set(expressID, pending)
    while (cache.size > maxCacheEntries) cache.delete(cache.keys().next().value!)
    void pending.catch(() => {
      if (cache.get(expressID) === pending) cache.delete(expressID)
    })
    return pending
  }
  return Object.defineProperty(Object.assign(properties, {
    clearCache: () => cache.clear(),
    dispose: () => {
      disposed = true
      cache.clear()
      metadataRows.clear()
      instanceByExpressID.clear()
      levelByExpressID.clear()
      structureByExpressID.clear()
      metadata = undefined
    },
  }), 'cacheSize', { get: () => cache.size }) as ElementPropertyResolver
}
