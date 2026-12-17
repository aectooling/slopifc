import { MathUtils, Vector3 } from 'three'

export const MIN_POLAR_ANGLE = 0.01
export const MAX_POLAR_ANGLE = Math.PI - MIN_POLAR_ANGLE

const UP = new Vector3(0, 1, 0)

/** Returns the smallest signed rotation from one angle to another. */
export function shortestAngleDelta(from: number, to: number): number {
  return MathUtils.euclideanModulo(to - from + Math.PI, Math.PI * 2) - Math.PI
}

/**
 * Converts a ViewCube direction to OrbitControls angles. At the two poles the
 * azimuth is undefined, so retaining it prevents top/bottom snaps from rolling
 * to an arbitrary heading.
 */
export function cameraSnapAngles(direction: Vector3, currentAzimuth: number) {
  const isPole = direction.x * direction.x + direction.z * direction.z < 1e-10
  return {
    azimuth: isPole ? currentAzimuth : Math.atan2(direction.x, direction.z),
    polar: MathUtils.clamp(direction.angleTo(UP), MIN_POLAR_ANGLE, MAX_POLAR_ANGLE),
  }
}
