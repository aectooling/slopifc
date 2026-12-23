import { describe, expect, it } from 'vitest'
import { clampRung, flyDirection, flyRungFor, glideSeconds, slideAlong, storeyAt, topRung, WALK_SPEEDS } from './walk-navigation'

describe('walk speeds', () => {
  it('flies faster in larger scenes, never slower than a run', () => {
    const speeds = [5, 40, 200, 1_000, 50_000].map(size => WALK_SPEEDS[flyRungFor(size)])
    expect(speeds).toEqual([6, 6, 12, 96, 96])
  })
  it('keeps each gait on its own ladder', () => {
    expect(clampRung('walk', 9)).toBe(topRung('walk'))
    expect(clampRung('fly', 9)).toBe(WALK_SPEEDS.length - 1)
    expect(clampRung('walk', -1)).toBe(0)
  })
  it('never makes a click wait', () => {
    expect(glideSeconds(1)).toBeLessThan(0.25)
    expect(glideSeconds(5_000)).toBe(0.65)
  })
})

describe('walk movement', () => {
  it('climbs when flying forward while looking up', () => {
    const { x, y, z } = flyDirection(0, Math.PI / 6, { forward: 1, right: 0, vertical: 0 })
    expect(x).toBeCloseTo(0)
    expect(y).toBeCloseTo(0.5)
    expect(z).toBeCloseTo(-Math.cos(Math.PI / 6))
  })
  it('keeps the part of a step along a wall, and stops head on', () => {
    const wall = [{ x: 0, z: 2 }, { x: 1, z: 2 }] as const
    expect(slideAlong({ x: 1, z: 1 }, ...wall)).toEqual({ x: 1, z: 0 })
    expect(slideAlong({ x: 0, z: 1 }, ...wall)).toBeNull()
  })
  it('names the storey underfoot, with room for a floor finish', () => {
    const storeys = [{ elevation: 0 }, { elevation: 4 }, { elevation: 8 }]
    expect(storeyAt(storeys, 3.7)?.elevation).toBe(4)
    expect(storeyAt(storeys, 3)?.elevation).toBe(0)
    expect(storeyAt(storeys, -5)?.elevation).toBe(0)
    expect(storeyAt([], 0)).toBeNull()
  })
})
