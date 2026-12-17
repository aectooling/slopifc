import { describe, expect, it } from 'vitest'
import type { XY } from './authoring-math'
import { axisLabel, centroid, classifyJoin, gableFromRect, orientedRect, overhangOf, pointInPolygon, rectCorners, ridgeAxisToward, roofCorners, roomLabel, rotateGable, wallsUnder, withOverhang, type WallLine } from './m2b-geometry'

const wall = (start: XY, end: XY, thickness = .2): WallLine => {
  const length = Math.hypot(end[0] - start[0], end[1] - start[1])
  return { startLocal: start, xDir: [(end[0] - start[0]) / length, (end[1] - start[1]) / length, 0], length, thickness }
}

describe('classifyJoin', () => {
  it('reports L corners at the matching ends of both walls', () => {
    const a = wall([0, 0], [6, 0]), b = wall([6, 0], [6, 4]), d = wall([0, 4], [0, 0])
    expect(classifyJoin(a, b)).toEqual({ at: 'end', kind: 'L' })
    expect(classifyJoin(b, a)).toEqual({ at: 'start', kind: 'L' })
    expect(classifyJoin(a, d)).toEqual({ at: 'start', kind: 'L' })
  })
  it('tolerates butt trims and recognises T junctions from both sides', () => {
    // An l_butt join trims b's start to the face of a.
    expect(classifyJoin(wall([0, .1], [0, 5]), wall([-.1, 0], [6, 0]))).toEqual({ at: 'start', kind: 'L' })
    const through = wall([0, 0], [6, 0]), stem = wall([3, .1], [3, 4])
    expect(classifyJoin(stem, through)).toEqual({ at: 'start', kind: 'T' })
    expect(classifyJoin(through, stem)).toEqual({ at: 'path', kind: 'T' })
  })
  it('ignores parallel walls', () => {
    expect(classifyJoin(wall([0, 0], [6, 0]), wall([0, 1], [6, 1]))).toBeUndefined()
  })
})

describe('gable roof plan', () => {
  const outline: XY[] = [[-4, -3], [4, -3], [4, 3], [-4, 3]]
  const rect = orientedRect(outline)!
  it('bounds a sketched outline along its first edge', () => {
    expect(rect).toMatchObject({ origin: [-4, -3], u: [1, 0], length: 8, width: 6 })
    expect(rect.v[0]).toBeCloseTo(0); expect(rect.v[1]).toBe(1)
    expect(rectCorners(rect).map(p => p.map(n => n + 0))).toEqual(outline)
    expect(orientedRect([[0, 0], [1, 0], [2, 0]])).toBeUndefined()
  })
  it('picks the ridge axis toward the cursor and adds the overhang', () => {
    expect(ridgeAxisToward(rect, [3.9, .5])).toBe('u')
    expect(ridgeAxisToward(rect, [.5, 2.9])).toBe('v')
    expect(gableFromRect(rect, 'u', .4)).toEqual({ ridgeStart: [-4.4, 0], ridgeEnd: [4.4, 0], span: 6.8 })
    const across = gableFromRect(rect, 'v', 0)
    expect(across.span).toBe(8)
    expect(across.ridgeStart.map(n => n + 0)).toEqual([0, -3])
    expect(across.ridgeEnd[1]).toBeCloseTo(3)
  })
  it('rotates the ridge about the centre and labels storey axes', () => {
    const g = { ridgeStart: [-4, 0] as XY, ridgeEnd: [4, 0] as XY, span: 6 }
    const r = rotateGable(g)
    expect(r.span).toBe(8)
    expect(r.ridgeStart.map(n => n + 0)).toEqual([0, -3])
    expect(r.ridgeEnd.map(n => n + 0)).toEqual([0, 3])
    expect(axisLabel(g)).toBe('X'); expect(axisLabel(r)).toBe('Y')
    expect(axisLabel({ ...g, ridgeEnd: [0, 4] })).toBe('45°')
  })
  it('finds the walls under a roof and refits a uniform overhang around them', () => {
    const walls = [wall([-4, -3], [4, -3]), wall([4, -3], [4, 3]), wall([4, 3], [-4, 3]), wall([-4, 3], [-4, -3])]
    const outside = wall([6, 0], [9, 0])
    const g = gableFromRect(rect, 'u', .4)
    expect(wallsUnder(g, [...walls, outside])).toEqual(walls)
    // Measured from centrelines, like the sketch: drawn with .4, reads back .4.
    expect(overhangOf(g, walls)).toBeCloseTo(.4)
    const refit = withOverhang(g, walls, .5)!
    expect(refit.span).toBeCloseTo(7)
    expect(refit.ridgeStart[0]).toBeCloseTo(-4.5); expect(refit.ridgeEnd[0]).toBeCloseTo(4.5)
    expect(roofCorners(refit).map(p => p.map(n => Number(n.toFixed(9)) + 0))).toEqual([[-4.5, -3.5], [4.5, -3.5], [4.5, 3.5], [-4.5, 3.5]])
    expect(overhangOf(refit, walls)).toBeCloseTo(.5)
    expect(overhangOf(g, [])).toBeUndefined()
  })
})

describe('room preview', () => {
  const ring: XY[] = [[0, 0], [4, 0], [4, 3], [0, 3]]
  it('tests containment and places the label at the centroid', () => {
    expect(pointInPolygon([1, 1], ring)).toBe(true)
    expect(pointInPolygon([5, 1], ring)).toBe(false)
    expect(centroid(ring)).toEqual([2, 1.5])
  })
  it('formats the area and height in metres', () => {
    expect(roomLabel(24.6e6, 4, 2700, .001)).toEqual({ title: 'ROOM · 24.6 m²', detail: '4 walls · h 2.70' })
    expect(roomLabel(12, 1, 3, 1).detail).toBe('1 wall · h 3.00')
  })
})
