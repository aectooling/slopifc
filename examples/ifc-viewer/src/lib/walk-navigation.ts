export const WALK_EYE_HEIGHT = 1.65
export const WALK_SPEED = 2.4
export const WALK_VERTICAL_SPEED = 2.4
export const WALK_STEP_HEIGHT = 0.35
export const WALK_GROUND_SNAP = 0.45
export const WALK_WALL_CLEARANCE = 0.2
export const WALK_MOUSE_SENSITIVITY = 0.002
export const WALK_MAX_PITCH = Math.PI / 2 - 0.02

export type WalkInput = {
  forward: number
  right: number
  vertical: number
}

export type WalkDirection = {
  x: number
  z: number
}

export type WalkHeadingClearance = {
  heading: number
  clearance: number
}

/** Converts physical WASD and Q/E keys into a normalized movement input. */
export function walkInput(keys: ReadonlySet<string>): WalkInput {
  let forward = Number(keys.has('KeyW')) - Number(keys.has('KeyS'))
  let right = Number(keys.has('KeyD')) - Number(keys.has('KeyA'))
  let vertical = Number(keys.has('KeyE')) - Number(keys.has('KeyQ'))
  const length = Math.hypot(forward, right, vertical)
  if (length > 1) {
    forward /= length
    right /= length
    vertical /= length
  }
  return { forward, right, vertical }
}

/** Maps local movement onto the viewer's horizontal XZ plane. */
export function walkDirection(yaw: number, input: WalkInput): WalkDirection {
  return {
    x: -Math.sin(yaw) * input.forward + Math.cos(yaw) * input.right,
    z: -Math.cos(yaw) * input.forward - Math.sin(yaw) * input.right,
  }
}

export function clampWalkPitch(pitch: number): number {
  return Math.max(-WALK_MAX_PITCH, Math.min(WALK_MAX_PITCH, pitch))
}

/** Chooses the first heading with the most clearance. */
export function clearestWalkHeading(
  samples: readonly WalkHeadingClearance[],
  currentHeading: number,
): number {
  let selectedHeading = currentHeading
  let selectedClearance = -Infinity
  for (const sample of samples) {
    if (!Number.isFinite(sample.heading) || !Number.isFinite(sample.clearance)) continue
    if (sample.clearance > selectedClearance + 1e-6) {
      selectedHeading = sample.heading
      selectedClearance = sample.clearance
    }
  }
  return selectedHeading
}

export function blocksWalkMovement(category: string | undefined): boolean {
  return category?.startsWith('IFCDOOR') !== true
}

/** Chooses the vertical hit nearest the camera's current foot elevation. */
export function closestLandingElevation(
  elevations: readonly number[],
  footElevation: number,
): number | null {
  let closest: number | null = null
  let closestDistance = Infinity
  for (const elevation of elevations) {
    if (!Number.isFinite(elevation)) continue
    const distance = Math.abs(elevation - footElevation)
    if (distance < closestDistance || (distance === closestDistance && elevation > (closest ?? -Infinity))) {
      closest = elevation
      closestDistance = distance
    }
  }
  return closest
}

/** Returns the highest floor that the walker can reach without stepping upward too far. */
export function reachableFloorElevation(
  elevations: readonly number[],
  footElevation: number,
  stepHeight = WALK_STEP_HEIGHT,
): number | null {
  let floor: number | null = null
  const ceiling = footElevation + stepHeight
  for (const elevation of elevations) {
    if (!Number.isFinite(elevation) || elevation > ceiling) continue
    if (floor === null || elevation > floor) floor = elevation
  }
  return floor
}

/** Finds a floor within the walker's upward step and downward snap limits. */
export function supportedFloorElevation(
  elevations: readonly number[],
  footElevation: number,
  stepHeight = WALK_STEP_HEIGHT,
  groundSnap = WALK_GROUND_SNAP,
): number | null {
  const floor = reachableFloorElevation(elevations, footElevation, stepHeight)
  return floor !== null && footElevation - floor <= groundSnap ? floor : null
}
