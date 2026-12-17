/** IFC engineering and placement coordinates are Z-up. Axes are the columns
 * of a rigid f64 transform, and its translation is expressed in project units. */
export type IfcPoint3 = readonly [number, number, number]
export interface IfcPlacementFrame {
  origin: IfcPoint3
  axes: readonly [IfcPoint3, IfcPoint3, IfcPoint3]
}
export function engineeringToViewer([x, y, z]: IfcPoint3, offset: IfcPoint3): IfcPoint3 {
  return [x + offset[0], z + offset[1], -y + offset[2]]
}
export function viewerToEngineering([x, y, z]: IfcPoint3, offset: IfcPoint3): IfcPoint3 {
  return [x - offset[0], offset[2] - z, y - offset[1]]
}
export function engineeringDirectionToViewer([dx, dy, dz]: IfcPoint3): IfcPoint3 {
  return [dx, dz, -dy]
}
export function viewerDirectionToEngineering([dx, dy, dz]: IfcPoint3): IfcPoint3 {
  return [dx, -dz, dy]
}
function scale(value: number) {
  if (!Number.isFinite(value) || value <= 0) throw new RangeError('Expected a positive finite project length scale')
  return value
}
export function engineeringToProject([x, y, z]: IfcPoint3, metresPerUnit: number): IfcPoint3 {
  const m = scale(metresPerUnit)
  return [x / m, y / m, z / m]
}
export function projectToEngineering([x, y, z]: IfcPoint3, metresPerUnit: number): IfcPoint3 {
  const m = scale(metresPerUnit)
  return [x * m, y * m, z * m]
}
export function parentLocalToProject([x, y, z]: IfcPoint3, { origin, axes: [a, b, c] }: IfcPlacementFrame): IfcPoint3 {
  return [
    origin[0] + x * a[0] + y * b[0] + z * c[0],
    origin[1] + x * a[1] + y * b[1] + z * c[1],
    origin[2] + x * a[2] + y * b[2] + z * c[2],
  ]
}
/** Inverse of the complete rigid IfcLocalPlacement chain. */
export function projectToParentLocal(p: IfcPoint3, { origin, axes }: IfcPlacementFrame): IfcPoint3 {
  const x = p[0] - origin[0],
    y = p[1] - origin[1],
    z = p[2] - origin[2]
  const [a, b, c] = axes
  const cross = (u: IfcPoint3, v: IfcPoint3): IfcPoint3 => [
    u[1] * v[2] - u[2] * v[1],
    u[2] * v[0] - u[0] * v[2],
    u[0] * v[1] - u[1] * v[0],
  ]
  const dot = (u: IfcPoint3, v: IfcPoint3) => u[0] * v[0] + u[1] * v[1] + u[2] * v[2]
  const bc = cross(b, c)
  const determinant = dot(a, bc)
  if (!Number.isFinite(determinant) || determinant === 0) throw new RangeError('Singular or non-finite placement frame')
  const local = [bc, cross(c, a), cross(a, b)].map((row) => dot(row, [x, y, z]) / determinant)
  if (!local.every(Number.isFinite)) throw new RangeError('Non-finite parent-local position')
  return [local[0]!, local[1]!, local[2]!]
}
