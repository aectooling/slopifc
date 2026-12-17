import type { IfcEntity } from '../core/entities.types.js'
import type { IfcValue } from '../core/values.types.js'

export type Vec3 = [number, number, number]
export type Mat4 = [
  number, number, number, number,
  number, number, number, number,
  number, number, number, number,
  number, number, number, number,
]

const IDENTITY: Mat4 = [
  1, 0, 0, 0,
  0, 1, 0, 0,
  0, 0, 1, 0,
  0, 0, 0, 1,
]

function numbers(value: IfcValue): number[] {
  if (value.kind === 'real') return [value.value]
  if (value.kind === 'integer') return [Number(value.value)]
  if (value.kind === 'typed' || value.kind === 'list') return value.values.flatMap(numbers)
  return []
}

function point(entity: IfcEntity | undefined): Vec3 | undefined {
  if (entity?.getTypeName().toUpperCase() !== 'IFCCARTESIANPOINT') return undefined
  const values = numbers(entity.get('Coordinates'))
  if (values.length < 2) return undefined
  return [values[0] ?? 0, values[1] ?? 0, values[2] ?? 0]
}

function normalize(value: Vec3, fallback: Vec3): Vec3 {
  const length = Math.hypot(...value)
  return length > 1e-12
    ? [value[0] / length, value[1] / length, value[2] / length]
    : fallback
}

function direction(entity: IfcEntity | undefined, fallback: Vec3): Vec3 {
  if (entity?.getTypeName().toUpperCase() !== 'IFCDIRECTION') return fallback
  const values = numbers(entity.get('DirectionRatios'))
  return normalize([values[0] ?? 0, values[1] ?? 0, values[2] ?? 0], fallback)
}

function cross(a: Vec3, b: Vec3): Vec3 {
  return [
    a[1] * b[2] - a[2] * b[1],
    a[2] * b[0] - a[0] * b[2],
    a[0] * b[1] - a[1] * b[0],
  ]
}

function placementMatrix(entity: IfcEntity | undefined): Mat4 | undefined {
  if (entity === undefined) return undefined
  const type = entity.getTypeName().toUpperCase()
  if (type !== 'IFCAXIS2PLACEMENT2D' && type !== 'IFCAXIS2PLACEMENT3D') return undefined
  const origin = point(entity.getRef('Location'))
  if (origin === undefined) return undefined
  const z = type === 'IFCAXIS2PLACEMENT3D'
    ? direction(entity.getRef('Axis'), [0, 0, 1])
    : [0, 0, 1] as Vec3
  const xCandidate = direction(entity.getRef('RefDirection'), [1, 0, 0])
  const y = normalize(cross(z, xCandidate), [0, 1, 0])
  const x = normalize(cross(y, z), [1, 0, 0])
  return [
    x[0], x[1], x[2], 0,
    y[0], y[1], y[2], 0,
    z[0], z[1], z[2], 0,
    origin[0], origin[1], origin[2], 1,
  ]
}

function multiply(a: Mat4, b: Mat4): Mat4 {
  const result = new Array<number>(16).fill(0)
  for (let column = 0; column < 4; column++) {
    for (let row = 0; row < 4; row++) {
      for (let i = 0; i < 4; i++) result[column * 4 + row]! += a[i * 4 + row]! * b[column * 4 + i]!
    }
  }
  return result as Mat4
}

/** Resolve an IfcLocalPlacement chain into an absolute IFC-world transform. */
export function resolveLocalPlacement(entity: IfcEntity | undefined): Mat4 | undefined {
  if (entity === undefined) return undefined
  const visited = new Set<bigint>()
  let current: IfcEntity | undefined = entity
  let placement = IDENTITY
  while (current !== undefined) {
    if (current.getTypeName().toUpperCase() !== 'IFCLOCALPLACEMENT') return undefined
    const expressID = current.getExpressID()
    if (visited.has(expressID)) return undefined
    visited.add(expressID)

    const relative = placementMatrix(current.getRef('RelativePlacement'))
    if (relative === undefined) return undefined
    placement = multiply(relative, placement)
    current = current.getRef('PlacementRelTo')
  }
  return placement
}

export function transformPoint(matrix: Mat4, value: Vec3, scale = 1): Vec3 {
  return [
    (matrix[0] * value[0] + matrix[4] * value[1] + matrix[8] * value[2] + matrix[12]) * scale,
    (matrix[1] * value[0] + matrix[5] * value[1] + matrix[9] * value[2] + matrix[13]) * scale,
    (matrix[2] * value[0] + matrix[6] * value[1] + matrix[10] * value[2] + matrix[14]) * scale,
  ]
}
