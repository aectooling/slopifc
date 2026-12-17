import { Vector3, type Box3 } from 'three'

type ScopeFramer = (box: Box3, elevationDeg?: number, product?: boolean) => (() => void)
let framer: ScopeFramer | undefined

/** Camera-only bridge. Scope preview never changes selection or render inputs. */
export function registerScopeFramer(value: ScopeFramer): () => void {
  framer = value
  return () => { if (framer === value) framer = undefined }
}
/**
 * With `elevationDeg`, a perspective camera looks down at the box from that
 * angle, keeping its azimuth. A `product` frame fits the box to
 * `PRODUCT_FIT` of the safe frame, stands at least `PRODUCT_MIN_DISTANCE`
 * away, and sees a wall square to its face (see `productView`).
 */
export function frameScope(box: Box3, elevationDeg?: number, product = false): (() => void) | undefined {
  return box.isEmpty() ? undefined : framer?.(box, elevationDeg, product)
}

/** A product frame's share of the safe frame: room around it for context. */
export const PRODUCT_FIT = 0.7
/** A tiny product (a fixing, a valve) is still seen in its surroundings. */
export const PRODUCT_MIN_DISTANCE = 4

/** One product, as a result row frames it (spec 6.7): from 35° above, square to a wall. */
export function frameProduct(box: Box3) {
  return frameScope(box, 35, true)
}

/**
 * Where to stand to see one product (spec 6.7): above it at 35°, square to its
 * broad face when it is clearly a vertical wall along x or z (long and thin in
 * plan, and taller than twice its thickness; a wall seen edge-on shows
 * nothing). Slabs, beams, columns and diagonal walls keep the camera's
 * azimuth (undefined). A wall is seen
 * from its outer side: away from the middle of `scene`, so a facade is seen from
 * outside, not from within the building. Off-centre by less than a tenth of
 * the scene, the camera keeps its side. `look` is the camera's view direction;
 * the result points from the box toward the camera.
 */
export function productView(box: Box3, look: Vector3, scene?: Box3 | null): Vector3 | undefined {
  const sx = box.max.x - box.min.x, sy = box.max.y - box.min.y, sz = box.max.z - box.min.z
  const thickness = Math.min(sx, sz)
  if (Math.max(sx, sz) < 3 * thickness || sy < 2 * thickness) return undefined
  const axis = sx < sz ? 'x' : 'z'
  const middle = scene && !scene.isEmpty() ? scene.getCenter(new Vector3())[axis] : undefined
  const offset = middle === undefined ? 0 : box.getCenter(new Vector3())[axis] - middle
  const span = scene ? scene.max[axis] - scene.min[axis] : 0
  const side = Math.abs(offset) > span / 10 ? Math.sign(offset) : look[axis] > 0 ? -1 : 1
  return axis === 'x' ? new Vector3(side, 0, 0) : new Vector3(0, 0, side)
}

/**
 * The closest camera position, `elevationDeg` above the horizon on the azimuth of
 * `back` (pointing from the target toward the camera), that keeps every corner of
 * `box` inside `margin` of a perspective frustum with this vertical fov and aspect.
 * `halfWidth`/`halfHeight` are the box's view-plane extents divided by `margin`,
 * for fitting an orthographic camera by zoom.
 */
export function raisedView(box: Box3, back: Vector3, fovDeg: number, aspect: number, elevationDeg: number, margin = 0.85, minDistance = 0.1) {
  const center = box.getCenter(new Vector3())
  const flat = new Vector3(back.x, 0, back.z)
  if (flat.lengthSq() < 1e-6) flat.set(1, 0, 1)
  const elevation = elevationDeg * Math.PI / 180
  const toward = flat.normalize().multiplyScalar(Math.cos(elevation)).setY(Math.sin(elevation))
  const right = new Vector3(0, 1, 0).cross(toward).normalize()
  const up = toward.clone().cross(right)
  const tanV = Math.tan(fovDeg * Math.PI / 360) * margin, tanH = tanV * aspect
  let distance = 0, halfWidth = 0, halfHeight = 0
  const p = new Vector3()
  for (const x of [box.min.x, box.max.x]) for (const y of [box.min.y, box.max.y]) for (const z of [box.min.z, box.max.z]) {
    p.set(x, y, z).sub(center)
    const depth = p.dot(toward)
    const across = Math.abs(p.dot(right)), along = Math.abs(p.dot(up))
    distance = Math.max(distance, depth + across / tanH, depth + along / tanV)
    halfWidth = Math.max(halfWidth, across / margin)
    halfHeight = Math.max(halfHeight, along / margin)
  }
  // The same floor for an orthographic camera: at least the view a perspective one would have there.
  const near = Math.tan(fovDeg * Math.PI / 360) * minDistance
  return { center, position: center.clone().addScaledVector(toward, Math.max(distance, minDistance)), halfWidth: Math.max(halfWidth, near * aspect), halfHeight: Math.max(halfHeight, near) }
}
