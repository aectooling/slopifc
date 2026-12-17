import { expect, it } from 'vitest'
import { createFrameBudget, median, OUTLINE_FRAME_BUDGET_MS, OUTLINE_FRAME_WINDOW } from './frame-budget'

// A frame is its interval since the previous frame, and whether the camera
// moved and the frame before asked for it (the loop kept running). A bare
// number is a moving frame the loop asked for.
type Frame = number | { gap: number; moved?: boolean; requested?: boolean }

function drive(budget: ReturnType<typeof createFrameBudget>, frames: readonly Frame[]) {
  let now = 0
  const trips: number[] = []
  budget.frame(now, true, false)
  frames.forEach((frame, index) => {
    const { gap, moved = true, requested = true } = typeof frame === 'number' ? { gap: frame } : frame
    now += gap
    if (budget.frame(now, moved, requested)) trips.push(index)
  })
  return trips
}

const repeat = (count: number, value: Frame) => Array.from({ length: count }, () => value)

it('takes the median of a window', () => {
  expect(median([3, 1, 2])).toBe(2)
  expect(median([4, 1, 3, 2])).toBe(2.5)
})

it('holds Outline while a moving camera keeps the budget, including 30 fps on a 60 Hz display', () => {
  const smooth = Array.from({ length: OUTLINE_FRAME_WINDOW * 5 }, (_, index) => index % 2 ? 16.7 : 33.3)
  expect(drive(createFrameBudget(), smooth)).toEqual([])
  expect(OUTLINE_FRAME_BUDGET_MS).toBeGreaterThan(1000 / 30)
})

it('trips once, on the frame that completes a slow window', () => {
  expect(drive(createFrameBudget(), repeat(OUTLINE_FRAME_WINDOW * 3, 50))).toEqual([OUTLINE_FRAME_WINDOW - 1])
})

it('judges the median, so a few hitches do not trip it', () => {
  const hitches = Array.from({ length: OUTLINE_FRAME_WINDOW }, (_, index) => index < 8 ? 200 : 16.7)
  expect(drive(createFrameBudget(), hitches)).toEqual([])
})

it('trips within a few frames when each frame takes most of a second', () => {
  expect(drive(createFrameBudget(), repeat(10, 600))).toEqual([3])
})

it('does not trip on a held drag: damping nudges and label-settle wakes are idle time', () => {
  // A short orbit, damping settling at 60 Hz, then the button held still for
  // 2.5 s. Damping still nudges the pose a little on each update, so every
  // frame reads as moved; the settle timer wakes the canvas every 70-90 ms,
  // and nothing asked for those frames.
  const orbit = repeat(12, 16.7)
  const wakes = Array.from({ length: 30 }, (_, index): Frame => ({ gap: 70 + (index % 3) * 10, requested: false }))
  expect(drive(createFrameBudget(), [...orbit, ...wakes, ...orbit, ...wakes])).toEqual([])
})

it('counts only frames where the camera moved in both', () => {
  const still: Frame[] = [16, 16, { gap: 16, moved: false }, { gap: 1_000 }, 16, 16]
  expect(drive(createFrameBudget({ frames: 4 }), still)).toEqual([])
})

it('starts a new window after a long gap or a reset', () => {
  // Two slow frames, then a stall: the stall is not a frame and the window starts over.
  expect(drive(createFrameBudget({ frames: 4, minFrames: 3, windowMs: 100 }), [50, 50, 2_000, 16, 16])).toEqual([])
  const budget = createFrameBudget({ frames: 3 })
  budget.frame(0, true, false)
  budget.frame(50, true, true)
  budget.frame(100, true, true)
  // Without the reset (a hidden tab), the next slow frame would complete the window.
  budget.reset()
  expect(budget.frame(150, true, true)).toBe(false)
  expect(budget.frame(200, true, true)).toBe(false)
})

it('judges each camera move on its own', () => {
  // A slow short move, a still frame, then a fast move: the slow intervals do not carry over.
  const moves: Frame[] = [...repeat(11, 60), { gap: 16, moved: false }, { gap: 500, requested: false }, ...repeat(9, 16)]
  expect(drive(createFrameBudget(), moves)).toEqual([])
})
