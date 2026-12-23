import { createRef } from 'react'
import { create } from 'zustand'
import { clampRung, WALK_BOOST, WALK_SPEEDS, type WalkGait } from '../lib/walk-navigation'

type WalkState = {
  gait: WalkGait
  /** The chosen rung of WALK_SPEEDS on foot, and in the air (`null`: the scene's own). */
  walkRung: number
  flyRung: number | null
  sceneFlyRung: number
  /** Shift is held. */
  boost: boolean
  /** The large map is open. */
  map: boolean
  /** A touch screen has no crosshair and no keys: say how to move until the first touch. */
  coach: boolean
  /** There is no mouse capture, by touch or because the browser declined: drags look, clicks go. */
  dragLook: boolean
}

/** How Walk moves: what its context bar shows and its controller reads. */
export const walkStore = create<WalkState>()(() => ({ gait: 'walk', walkRung: 1, flyRung: null, sceneFlyRung: 2, boost: false, map: false, coach: false, dragLook: false }))
export const useWalk = walkStore

export const currentRung = (state: WalkState) => state.gait === 'walk' ? state.walkRung : state.flyRung ?? state.sceneFlyRung
export const currentSpeed = (state: WalkState) => WALK_SPEEDS[currentRung(state)]! * (state.boost ? WALK_BOOST : 1)

/** Steps the speed of the current gait; walking and flying each keep their own. */
export function changeSpeed(delta: number) {
  walkStore.setState(state => {
    const rung = clampRung(state.gait, currentRung(state) + delta)
    return state.gait === 'walk' ? { walkRung: rung } : { flyRung: rung }
  })
}

/** What only the walk controller can do, filled in while it is mounted. */
export const walkActions: {
  /** Captures the mouse, where there is one. */
  lock: (() => void) | null
  /** Enters Walk where the cursor points (`pointer`) or where the view looks. */
  enter: ((from: 'pointer' | 'view') => void) | null
  setGait: ((gait: WalkGait) => void) | null
  goToElevation: ((elevation: number) => void) | null
} = { lock: null, enter: null, setGait: null, goToElevation: null }

/** The figure beside the crosshair (a distance, or the speed just chosen), written straight to the DOM. */
export const walkTip = createRef<HTMLDivElement>()
