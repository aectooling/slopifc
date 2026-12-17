import { ifcClassName } from '@aectooling/slopifc-wasm'
import type { LoadedIfc } from '../types'
import { materialForInstance } from './material-legend'

/** How the Model tab groups a model's elements (spec 3.4). */
export type TreeGrouping = 'storey' | 'class' | 'material'

export type TreeGroupKind = 'storey' | 'class' | 'material' | 'rooms' | 'grids' | 'unassigned'

/** A group under a model root: a storey, class, material, Rooms or Grids node. */
export type TreeGroup = {
  key: string
  kind: TreeGroupKind
  name: string
  /** Everything under the group, in leaf order: what Click selects and Hide and Isolate act on (grids cannot hide). */
  ids: readonly number[]
  /** Class groups inside a storey. */
  groups?: readonly TreeGroup[]
  /** Element rows; rooms and grid datums for their nodes. */
  leaves?: readonly number[]
  /** Storey: its level, for Cut plan, and its elevation. */
  level?: number
  elevation?: number | null
  /** Class: the IFC category; material: its key. Both pick the lens swatch. */
  category?: string
  material?: string
}

/** One model's tree, built once per grouping from the existing spatial and material indexes. */
export type ModelTree = {
  /** Every element in the model, for the root's count and verbs. */
  ids: readonly number[]
  groups: readonly TreeGroup[]
  /** Where each element sits: its group's key path from the root. */
  paths: ReadonlyMap<number, readonly string[]>
}

const SPACE = 'IFCSPACE'

/** The elements a model shows in the tree: one per product with geometry, minus deleted products. */
function elementsOf(model: LoadedIfc) {
  const seen = new Set<number>()
  const elements: { id: number; category: string; level: number | null; instance: LoadedIfc['instances'][number] }[] = []
  for (const instance of model.instances) {
    const id = instance.expressID
    if (seen.has(id) || model.unavailableIDs?.has(id)) continue
    seen.add(id)
    elements.push({ id, category: instance.category, level: instance.levelExpressID, instance })
  }
  return elements
}

function classGroups(prefix: string, elements: readonly { id: number; category: string }[], paths: Map<number, string[]>, parent: readonly string[]): TreeGroup[] {
  const byClass = new Map<string, number[]>()
  for (const { id, category } of elements) {
    const ids = byClass.get(category)
    if (ids) ids.push(id)
    else byClass.set(category, [id])
  }
  return [...byClass]
    .map(([category, ids]) => ({ key: `${prefix}c:${category}`, kind: 'class' as const, name: ifcClassName(category), ids, leaves: ids, category }))
    .sort((left, right) => left.name.localeCompare(right.name))
    .map(group => {
      for (const id of group.ids) paths.set(id, [...parent, group.key])
      return group
    })
}

/** Builds a model's tree in one pass over its instances. Every grouping starts with the Grids node. */
export function buildModelTree(model: LoadedIfc, grouping: TreeGrouping, rootKey: string): ModelTree {
  const elements = elementsOf(model)
  const paths = new Map<number, string[]>()
  const ids = elements.map(element => element.id)
  const groups: TreeGroup[] = []
  const grids = model.grids.map(grid => grid.expressID)
  if (grids.length) {
    const key = `${rootKey}/grids`
    for (const id of grids) paths.set(id, [rootKey, key])
    groups.push({ key, kind: 'grids', name: 'Grids', ids: grids, leaves: grids })
  }
  if (grouping === 'class') return { ids, groups: [...groups, ...classGroups(`${rootKey}/`, elements, paths, [rootKey])], paths }
  if (grouping === 'material') {
    // An element with parts in several materials sits under each of them.
    const byMaterial = new Map<string, { name: string; ids: Set<number> }>()
    for (const instance of model.instances) {
      if (model.unavailableIDs?.has(instance.expressID)) continue
      const material = materialForInstance(model, instance)
      const key = material?.key ?? ''
      const group = byMaterial.get(key)
      if (group) group.ids.add(instance.expressID)
      else byMaterial.set(key, { name: material?.name || 'No material', ids: new Set([instance.expressID]) })
    }
    const materials = [...byMaterial]
      .map(([material, group]) => ({ key: `${rootKey}/m:${material}`, kind: 'material' as const, name: group.name, ids: [...group.ids], leaves: [...group.ids], material: material || undefined }))
      .sort((left, right) => left.name.localeCompare(right.name))
    for (const group of materials) for (const id of group.ids) if (!paths.has(id)) paths.set(id, [rootKey, group.key])
    return { ids, groups: [...groups, ...materials], paths }
  }
  // Storey: Grids, each storey (classes, then Rooms), then Not in a storey.
  const levels = new Set(model.levels.map(level => level.expressID))
  const byLevel = new Map<number | null, typeof elements>()
  for (const element of elements) {
    if (element.category === SPACE) continue
    const level = element.level !== null && levels.has(element.level) ? element.level : null
    const list = byLevel.get(level)
    if (list) list.push(element)
    else byLevel.set(level, [element])
  }
  const rooms = model.rooms ?? []
  const roomsNode = (key: string, level: number | null): TreeGroup[] => {
    const leaves = rooms.filter(room => level === null ? room.levelExpressID === null || !levels.has(room.levelExpressID) : room.levelExpressID === level).map(room => room.expressID)
    if (!leaves.length) return []
    for (const id of leaves) paths.set(id, [rootKey, key, `${key}/rooms`])
    return [{ key: `${key}/rooms`, kind: 'rooms', name: 'Rooms', ids: leaves, leaves }]
  }
  for (const level of model.levels) {
    const key = `${rootKey}/s:${level.expressID}`
    const members = byLevel.get(level.expressID) ?? []
    const children = [...classGroups(`${key}/`, members, paths, [rootKey, key]), ...roomsNode(key, level.expressID)]
    groups.push({ key, kind: 'storey', name: level.name, ids: children.flatMap(group => group.ids), groups: children, level: level.expressID, elevation: level.ifcElevation })
  }
  const loose = byLevel.get(null) ?? []
  const looseKey = `${rootKey}/none`
  const looseChildren = [...classGroups(`${looseKey}/`, loose, paths, [rootKey, looseKey]), ...roomsNode(looseKey, null)]
  if (looseChildren.length) groups.push({ key: looseKey, kind: 'unassigned', name: 'Not in a storey', ids: looseChildren.flatMap(group => group.ids), groups: looseChildren })
  return { ids, groups, paths }
}

/** A storey's elevation as the tree writes it: `+4.20`. */
export function formatElevation(elevation: number | null | undefined) {
  if (elevation == null || !Number.isFinite(elevation)) return ''
  return `${elevation < 0 ? '−' : '+'}${Math.abs(elevation).toFixed(2)}`
}
