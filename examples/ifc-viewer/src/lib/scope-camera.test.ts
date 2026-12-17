import { Box3, Vector3 } from 'three'
import { describe, expect, it } from 'vitest'
import { PRODUCT_MIN_DISTANCE, productView, raisedView } from './scope-camera'

const box = (min: [number, number, number], max: [number, number, number]) => new Box3(new Vector3(...min), new Vector3(...max))
const scene = box([0, 0, 0], [20, 12, 10])
const look = new Vector3(-1, -0.5, -1).normalize()

describe('productView', () => {
  it('sees a facade wall square to its face, from outside the building', () => {
    // West wall: thin along x at the scene's west edge; the camera looks from the east.
    expect(productView(box([0, 0, 1], [0.3, 3, 9]), look, scene)?.toArray()).toEqual([-1, 0, 0])
    // East wall: the outer side is +x.
    expect(productView(box([19.7, 0, 1], [20, 3, 9]), look, scene)?.toArray()).toEqual([1, 0, 0])
    // North wall along x: stand off along z, outside.
    expect(productView(box([2, 0, 9.7], [18, 3, 10]), look, scene)?.toArray()).toEqual([0, 0, 1])
  })

  it('keeps the camera side for a wall near the middle', () => {
    expect(productView(box([9.9, 0, 1], [10.2, 3, 9]), look, scene)?.toArray()).toEqual([1, 0, 0])
  })

  it('keeps the azimuth for slabs, beams, columns and diagonal walls', () => {
    expect(productView(box([0, 3, 0], [20, 3.25, 6]), look, scene)).toBeUndefined()
    expect(productView(box([0, 3, 4], [8, 3.5, 4.3]), look, scene)).toBeUndefined()
    expect(productView(box([4, 0, 4], [4.4, 3, 4.4]), look, scene)).toBeUndefined()
    // A wall at 45° fills a square in plan.
    expect(productView(box([2, 0, 2], [8, 3, 8]), look, scene)).toBeUndefined()
  })
})

describe('raisedView', () => {
  it('stands at least the minimum distance from a tiny product', () => {
    const tiny = box([1, 1, 1], [1.05, 1.05, 1.05])
    const view = raisedView(tiny, new Vector3(1, 0, 1), 45, 1.5, 35, 0.7, PRODUCT_MIN_DISTANCE)
    expect(view.position.distanceTo(view.center)).toBeCloseTo(PRODUCT_MIN_DISTANCE, 6)
    expect(view.halfHeight).toBeGreaterThan(1)
  })

  it('fits a large product to the margin, beyond the minimum', () => {
    const wall = box([0, 0, 0], [0.3, 3, 9])
    const loose = raisedView(wall, new Vector3(-1, 0, 0), 45, 1.5, 35, 0.7, PRODUCT_MIN_DISTANCE)
    const tight = raisedView(wall, new Vector3(-1, 0, 0), 45, 1.5, 35, 0.85, PRODUCT_MIN_DISTANCE)
    expect(loose.position.distanceTo(loose.center)).toBeGreaterThan(tight.position.distanceTo(tight.center))
  })
})
