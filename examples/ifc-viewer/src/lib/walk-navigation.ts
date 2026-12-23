export const WALK_EYE_HEIGHT = 1.65
export const WALK_STEP_HEIGHT = 0.35
export const WALK_GROUND_SNAP = 0.45
export const WALK_WALL_CLEARANCE = 0.2
export const WALK_MOUSE_SENSITIVITY = 0.002
/** A drag moves the view about as far as the finger or the cursor travels. */
export const WALK_DRAG_SENSITIVITY = 0.0035
export const WALK_MAX_PITCH = Math.PI / 2 - 0.02

/** On foot, or in the air: flying passes through walls and follows the view up and down. */
export type WalkGait = 'walk' | 'fly'

/** The speeds the wheel steps through, in metres per second. */
export const WALK_SPEEDS = [1.5, 3, 6, 12, 24, 48, 96] as const
/** The fastest rung on foot; above it only flying makes sense. */
const TOP_WALK_RUNG = 3
/** Shift, while held. */
export const WALK_BOOST = 3

export const topRung = (gait: WalkGait) => gait === 'walk' ? TOP_WALK_RUNG : WALK_SPEEDS.length - 1
export const clampRung = (gait: WalkGait, rung: number) => Math.max(0, Math.min(topRung(gait), rung))

/** The flying speed a scene starts with: the rung that crosses it in about twelve seconds, never slower than a run. */
export function flyRungFor(sceneDiagonal: number): number {
  const speed = sceneDiagonal / 12
  let rung = 2
  while (rung < WALK_SPEEDS.length - 1 && WALK_SPEEDS[rung + 1]! <= speed * 1.25) rung++
  return rung
}

/** How long a move to a chosen spot takes: long enough to follow, short enough not to wait for. */
export function glideSeconds(distance: number): number {
  return Math.min(0.65, 0.22 + distance * 0.006)
}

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

/** Flight follows the view: forward climbs when looking up. E and Q lift at half speed, so a tap stays small. */
export function flyDirection(yaw: number, pitch: number, input: WalkInput): { x: number; y: number; z: number } {
  const level = Math.cos(pitch)
  return {
    x: -Math.sin(yaw) * level * input.forward + Math.cos(yaw) * input.right,
    y: Math.sin(pitch) * input.forward + input.vertical * 0.5,
    z: -Math.cos(yaw) * level * input.forward - Math.sin(yaw) * input.right,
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

/** The part of a step that runs along a wall, given two points on it; null when the wall is met head on. */
export function slideAlong(
  step: WalkDirection,
  first: WalkDirection,
  second: WalkDirection,
): WalkDirection | null {
  const x = second.x - first.x
  const z = second.z - first.z
  const length = Math.hypot(x, z)
  if (length < 1e-6) return null
  const along = (step.x * x + step.z * z) / length
  if (Math.abs(along) < Math.hypot(step.x, step.z) * 0.15) return null
  return { x: x / length * along, z: z / length * along }
}

/** The storey a walker stands on: the highest one not above their feet, with room for a floor finish. */
export function storeyAt<Storey extends { elevation: number }>(storeys: readonly Storey[], footElevation: number): Storey | null {
  let found: Storey | null = null
  for (const storey of storeys) {
    if (storey.elevation > footElevation + 0.5) continue
    if (!found || storey.elevation >= found.elevation) found = storey
  }
  return found ?? storeys[0] ?? null
}
