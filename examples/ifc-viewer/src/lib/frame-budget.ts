// Outline renders the scene twice plus a composite. When a moving camera
// cannot hold the budget, the viewer falls back to Shaded once per session.
//
// The budget is 40 ms rather than 33: on a 60 Hz display frame intervals are
// quantised to 16.7, 33.3 and 50 ms, so 40 ms means "below 30 fps".
export const OUTLINE_FRAME_BUDGET_MS = 40
export const OUTLINE_FRAME_WINDOW = 20
// A very slow machine is judged on fewer frames once this much time is measured.
export const OUTLINE_FRAME_WINDOW_MS = 2_000
export const OUTLINE_MIN_FRAMES = 3
// A longer gap is a stall or a hidden tab, not a frame: it starts a new window.
export const OUTLINE_MAX_FRAME_MS = 1_000

export type FrameBudgetOptions = {
  budgetMs?: number
  frames?: number
  windowMs?: number
  minFrames?: number
  maxFrameMs?: number
}

export function median(values: readonly number[]): number {
  const sorted = [...values].sort((a, b) => a - b)
  const middle = sorted.length >> 1
  return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
}

/**
 * Judges frame intervals while the camera moves. The viewer renders on
 * demand, so an interval is a frame time only when the frame before asked for
 * this one (the render loop kept running: `requested`) and the camera moved in
 * both. A frame woken by an event or a timer follows idle time, never counts,
 * and neither does a gap over `maxFrameMs`.
 *
 * Intervals are judged in windows of `frames`, or sooner once `windowMs` is
 * measured. `frame` returns true once, when a window's median exceeds the
 * budget; after that the monitor stays tripped.
 */
export function createFrameBudget({
  budgetMs = OUTLINE_FRAME_BUDGET_MS,
  frames = OUTLINE_FRAME_WINDOW,
  windowMs = OUTLINE_FRAME_WINDOW_MS,
  minFrames = OUTLINE_MIN_FRAMES,
  maxFrameMs = OUTLINE_MAX_FRAME_MS,
}: FrameBudgetOptions = {}) {
  let previous: number | null = null
  let tripped = false
  let measured = 0
  const intervals: number[] = []
  const reset = () => {
    previous = null
    intervals.length = 0
    measured = 0
  }
  return {
    /** Starts over, e.g. when the tab was hidden. */
    reset,
    /** Records a frame drawn at `now` (ms); true when the budget is missed. */
    frame(now: number, moved: boolean, requested: boolean): boolean {
      if (tripped) return false
      // A frame without camera motion ends the move: the next move is judged on its own.
      if (!moved) {
        reset()
        return false
      }
      const interval = previous === null || !requested ? null : now - previous
      previous = now
      if (interval === null || interval <= 0) return false
      if (interval > maxFrameMs) {
        reset()
        previous = now
        return false
      }
      intervals.push(interval)
      measured += interval
      if (intervals.length < frames && (intervals.length < minFrames || measured < windowMs)) return false
      const over = median(intervals) > budgetMs
      intervals.length = 0
      measured = 0
      tripped = over
      return over
    },
  }
}
