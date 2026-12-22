import { Box3, OrthographicCamera, PerspectiveCamera, Vector3 } from 'three'

export type CameraClippingBounds = {
  center: Vector3
  halfSize: Vector3
  margin: number
}

type ClippingCamera = PerspectiveCamera | OrthographicCamera

const MIN_NEAR = 0.001
const MIN_FAR = 40
// Keep perspective far/near <= 10,000 so a 24-bit depth buffer retains
// sub-centimetre precision even across 20+ km city models (e.g. near >= 1.5 m
// at far = 15 km instead of dropping to 1 mm and shredding close-up facades).
const MAX_PERSPECTIVE_DEPTH_RATIO = 10_000
const MAX_NEAR_MARGIN = 1

const scratchPosition = new Vector3()
const scratchDirection = new Vector3()

export function cameraClippingBounds(box: Box3): CameraClippingBounds {
  const center = box.getCenter(new Vector3())
  const size = box.getSize(new Vector3())
  const margin = Math.max(size.length() * 0.05, MIN_NEAR)
  return {
    center,
    halfSize: size.multiplyScalar(0.5),
    margin,
  }
}

/**
 * Keeps the model inside the view volume without wasting depth precision on
 * the fixed, very large range that causes distant coplanar faces to flicker.
 */
export function applyCameraClipping(camera: ClippingCamera, bounds: CameraClippingBounds): void {
  camera.getWorldPosition(scratchPosition)
  camera.getWorldDirection(scratchDirection)
  const centerDepth = scratchPosition
    .subVectors(bounds.center, scratchPosition)
    .dot(scratchDirection)
  const projectedRadius =
    bounds.halfSize.x * Math.abs(scratchDirection.x) +
    bounds.halfSize.y * Math.abs(scratchDirection.y) +
    bounds.halfSize.z * Math.abs(scratchDirection.z)
  const far = Math.max(centerDepth + projectedRadius + bounds.margin, MIN_FAR)
  const nearMargin = Math.min(bounds.margin, MAX_NEAR_MARGIN)
  const near = camera instanceof PerspectiveCamera
    ? Math.max(centerDepth - projectedRadius - nearMargin, Math.max(MIN_NEAR, far / MAX_PERSPECTIVE_DEPTH_RATIO))
    : Math.min(centerDepth - projectedRadius - bounds.margin, far - MIN_NEAR)

  // Exact comparison on purpose: it only skips the projection update while the
  // camera is stationary, so no epsilon is needed.
  if (camera.near === near && camera.far === far) return
  camera.near = near
  camera.far = far
  camera.updateProjectionMatrix()
}
