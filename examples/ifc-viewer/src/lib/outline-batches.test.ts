import { describe, expect, it, vi } from 'vitest'
import { BoxGeometry, Matrix4 } from 'three'
import type { LoadedIfc, ViewerInstance } from '../types'
import { outlineBatches } from './outline-batches'
import { levelVerticalOffsets, productVerticalOffsets } from './viewer-spatial'

const instance = (expressID: number, instanceIndex: number, levelExpressID: number | null) =>
  ({ expressID, instanceIndex, geometryIndex: 0, levelExpressID }) as ViewerInstance

/**
 * Two storeys, 3 m apart. Product 10 has an instance on each: it explodes as
 * one, with its last instance's storey (L2), as its meshes do. Product 20 sits
 * on L1. All three instances share one geometry, a 1 m cube, placed at x = 0, 5, 10.
 */
function scene() {
  const instances = [instance(10, 0, 1), instance(10, 1, 2), instance(20, 2, 1)]
  const worldMatrices = new Float32Array(48)
  instances.forEach((item, i) => new Matrix4().makeTranslation(i * 5, 0, 0).toArray(worldMatrices, item.instanceIndex * 16))
  const createOverlayGeometry = vi.fn(() => new BoxGeometry(1, 1, 1))
  const model = {
    instances,
    levels: [{ expressID: 1, name: 'L1', ifcElevation: 0, elevation: 0 }, { expressID: 2, name: 'L2', ifcElevation: 3, elevation: 3 }],
    snapshot: { productStructure: [] },
    renderResources: { geometries: [new BoxGeometry(1, 1, 1)], worldMatrices, createOverlayGeometry },
  } as unknown as Pick<LoadedIfc, 'instances' | 'levels' | 'snapshot'> & { renderResources: never }
  return { model, instances, createOverlayGeometry }
}

/** Each instance's outline centre (x picks the instance), with its batch's exploded offset applied. */
function outlineCentres(batches: ReturnType<typeof outlineBatches>, levelOffsets: ReadonlyMap<number, number>) {
  const centres = new Map<number, number>()
  for (const { storey, positions } of batches) {
    const offset = storey === null ? 0 : levelOffsets.get(storey) ?? 0
    const ys = new Map<number, number[]>()
    for (let i = 0; i < positions.length; i += 3) {
      const at = Math.round(positions[i]! / 5)
      ys.set(at, [...ys.get(at) ?? [], positions[i + 1]! + offset])
    }
    for (const [at, values] of ys) centres.set(at, (Math.min(...values) + Math.max(...values)) / 2)
  }
  return centres
}

describe('outline batches', () => {
  it('explode each outline with its product\'s meshes, and edges are computed once per geometry', () => {
    const { model, instances, createOverlayGeometry } = scene()
    const levelOffsets = levelVerticalOffsets(model.levels, 3)
    const meshOffsets = productVerticalOffsets(model, levelOffsets)
    const batches = outlineBatches(model, instances)
    // One batch per storey a product explodes with: product 10's L1 instance goes with L2.
    expect(batches.map(batch => batch.storey).sort()).toEqual([1, 2])
    const centres = outlineCentres(batches, levelOffsets)
    // Each outline sits where its mesh does: world position plus its product's offset.
    instances.forEach((item, i) => expect(centres.get(i)).toBe(meshOffsets.get(item.expressID) ?? 0))
    expect([...centres.values()]).toEqual([3, 3, 0])
    // The shared geometry's edges were computed once; the next build reads the cache.
    outlineBatches(model, instances.slice(1))
    expect(createOverlayGeometry).toHaveBeenCalledTimes(1)
  })
})
