import { describe, expect, it } from 'vitest'
import type { LoadedIfc, ViewerInstance } from '../types'
import { buildModelTree, formatElevation } from './model-tree'

const instance = (expressID: number, category: string, levelExpressID: number | null, instanceIndex = expressID): ViewerInstance => ({
  key: `${expressID}:${instanceIndex}`, expressID, entityIndex: 0, category, levelExpressID, geometryIndex: 0, instanceIndex,
  minElevation: 0, maxElevation: 1, minX: 0, maxX: 1, minZ: 0, maxZ: 1, opacity: 1,
})

const model = {
  instances: [
    instance(10, 'IFCWALL', 1), instance(10, 'IFCWALL', 1, 99), instance(11, 'IFCWALL', 2),
    instance(12, 'IFCCOLUMN', 1), instance(13, 'IFCSLAB', null), instance(14, 'IFCSPACE', 1), instance(15, 'IFCWALL', 1),
  ],
  levels: [{ expressID: 1, name: 'Ground', ifcElevation: 0 }, { expressID: 2, name: 'First', ifcElevation: 4.2 }],
  grids: [{ expressID: 30, name: 'Grid' }],
  rooms: [{ expressID: 14, name: 'G01 · Shop', levelExpressID: 1, focusable: true }],
  unavailableIDs: new Set([15]),
  snapshot: {},
} as unknown as LoadedIfc

describe('buildModelTree', () => {
  it('groups by storey: Grids, each storey with its classes and Rooms, then Not in a storey', () => {
    const tree = buildModelTree(model, 'storey', 'm')
    expect(tree.ids).toEqual([10, 11, 12, 13, 14])
    expect(tree.groups.map(group => [group.name, group.ids])).toEqual([
      ['Grids', [30]], ['Ground', [12, 10, 14]], ['First', [11]], ['Not in a storey', [13]],
    ])
    const ground = tree.groups[1]
    expect(ground.groups!.map(group => [group.kind, group.name, group.leaves])).toEqual([
      ['class', 'IfcColumn', [12]], ['class', 'IfcWall', [10]], ['rooms', 'Rooms', [14]],
    ])
    expect(tree.paths.get(14)).toEqual(['m', 'm/s:1', 'm/s:1/rooms'])
    expect(tree.paths.get(30)).toEqual(['m', 'm/grids'])
  })

  it('groups by class across storeys, without deleted products', () => {
    const tree = buildModelTree(model, 'class', 'm')
    expect(tree.groups.map(group => [group.name, group.ids])).toEqual([
      ['Grids', [30]], ['IfcColumn', [12]], ['IfcSlab', [13]], ['IfcSpace', [14]], ['IfcWall', [10, 11]],
    ])
    expect(buildModelTree(model, 'material', 'm').groups[0]!.leaves).toEqual([30])
  })

  it('writes elevations with a sign', () => {
    expect(formatElevation(4.2)).toBe('+4.20')
    expect(formatElevation(-1.5)).toBe('−1.50')
    expect(formatElevation(null)).toBe('')
  })
})
