import { Box3, OrthographicCamera, PerspectiveCamera, Vector3 } from 'three'

export type CameraClippingBounds = {
  center: Vector3
  halfSize: Vector3
  margin: number
}

type ClippingCamera = PerspectiveCamera | OrthographicCamera

const MIN_NEAR = 0.001
const MIN_FAR = 40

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
  const near = Math.max(centerDepth - projectedRadius - bounds.margin, MIN_NEAR)
  const far = Math.max(centerDepth + projectedRadius + bounds.margin, MIN_FAR)

  // Exact comparison on purpose: it only skips the projection update while the
  // camera is stationary, so no epsilon is needed.
  if (camera.near === near && camera.far === far) return
  camera.near = near
  camera.far = far
  camera.updateProjectionMatrix()
}
