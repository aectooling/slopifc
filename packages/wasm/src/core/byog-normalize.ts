import { IfcInvalidArgumentError } from '../errors.js'
import { importLoss, type IfcGeometryAsset, type PreparedGeometryAsset } from './byog.js'

type Vec = [number, number, number]
type Matrix = ArrayLike<number>
const identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
const rotate = [1, 0, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1]
const inverse = [1, 0, 0, 0, 0, 0, -1, 0, 0, 1, 0, 0, 0, 0, 0, 1]
function requireGeometry(ok: unknown, reason: string): asserts ok {
  if (!ok) throw new IfcInvalidArgumentError(reason)
}
function multiply(a: Matrix, b: Matrix) {
  return identity.map((_, i) => {
    let v = 0
    for (let k = 0; k < 4; k++) v += a[(i % 4) + 4 * k]! * b[(i & ~3) + k]!
    return v
  })
}
function point(m: Matrix, x: number, y: number, z: number): Vec {
  return [0, 1, 2].map((i) => m[i]! * x + m[4 + i]! * y + m[8 + i]! * z + m[12 + i]!) as Vec
}
function dot(a: Vec, b: Vec) {
  return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
}
function cross(a: Vec, b: Vec): Vec {
  return [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
}
function difference(a: Vec, b: Vec): Vec {
  return [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
}
function triple(p: Matrix, i: number): Vec {
  return [p[i]!, p[i + 1]!, p[i + 2]!]
}

// Each undirected edge must occur twice, once in each direction.
function topology(p: Float64Array, triangles: Uint32Array) {
  let capacity = 16
  while (capacity < triangles.length * 1.5) capacity *= 2
  const low = new Uint32Array(capacity),
    high = new Uint32Array(capacity)
  // 0 empty, +/-1 single directed edge, 2 paired, 3 non-manifold.
  const edges = new Int8Array(capacity)
  function edge(a: number, b: number) {
    const lo = Math.min(a, b),
      hi = Math.max(a, b)
    let slot = (Math.imul(lo, 73856093) ^ Math.imul(hi, 19349663)) & (capacity - 1)
    while (edges[slot] && (low[slot] !== lo || high[slot] !== hi)) slot = (slot + 1) & (capacity - 1)
    const direction = a === lo ? 1 : -1
    const state = edges[slot]!
    low[slot] = lo
    high[slot] = hi
    edges[slot] = state === 0 ? direction : state === -direction ? 2 : 3
  }
  const indices = new Uint32Array(triangles.length)
  let count = 0,
    volume6 = 0
  const origin = triple(p, 0)
  for (let i = 0; i < triangles.length; i += 3) {
    const [a, b, c] = triple(triangles, i)
    requireGeometry(Math.max(a, b, c) < p.length / 3, 'Mesh index out of range')
    const v = triple(p, 3 * a),
      w = triple(p, 3 * b),
      u = triple(p, 3 * c)
    const vw = difference(w, v),
      vu = difference(u, v),
      wu = difference(u, w)
    const normal = cross(vw, vu)
    if (dot(normal, normal) <= 1e-24 * Math.max(dot(vw, vw), dot(vu, vu), dot(wu, wu))) continue
    indices.set([a, b, c], count)
    count += 3
    volume6 += dot(difference(v, origin), normal)
    edge(a, b)
    edge(b, c)
    edge(c, a)
  }
  requireGeometry(count > 0, 'Mesh contains no valid triangles')
  let closed = Math.abs(volume6) > 6e-18
  for (const state of edges) if (state !== 0 && state !== 2) closed = false
  return {
    indices: indices.subarray(0, count),
    closed,
    inverted: volume6 < 0,
    removed: (triangles.length - count) / 3,
  }
}

export function normalizeGeometryAsset(asset: IfcGeometryAsset): PreparedGeometryAsset {
  requireGeometry(
    asset.pivot === undefined ||
      (typeof asset.pivot === 'string'
        ? ['origin', 'bottom-center', 'center'].includes(asset.pivot)
        : asset.pivot.length === 3),
    'Invalid pivot',
  )
  const unit = asset.sourceUnits
  const scale =
    typeof unit === 'object'
      ? unit.metresPerUnit
      : { m: 1, mm: 0.001, cm: 0.01, dm: 0.1, ft: 0.3048, in: 0.0254 }[unit]
  requireGeometry(
    Number.isFinite(scale) && scale > 0 && ['Y', 'Z'].includes(asset.upAxis),
    'Invalid asset coordinate system',
  )
  const yUp = asset.upAxis === 'Y'
  const convert = (x: number, y: number, z: number): Vec =>
    yUp ? [scale * x, -scale * z, scale * y] : [scale * x, scale * y, scale * z]
  const loss = { ...(asset.lossReport ?? importLoss('custom')) }
  const warnings = [...loss.warnings]
  const materials = asset.materials ?? []
  const names = materials.map((m) => new TextEncoder().encode(m.name ?? ''))
  const materialNames = new Uint8Array(names.reduce((sum, n) => sum + n.length, 0))
  const materialNameOffsets = [0n]
  let cursor = 0
  for (const [i, name] of names.entries()) {
    const rgba = materials[i]!.rgba
    requireGeometry(rgba.length === 4 && rgba.every((v) => v >= 0 && v <= 1), 'Invalid surface colour')
    materialNames.set(name, cursor)
    cursor += name.length
    materialNameOffsets.push(BigInt(cursor))
  }
  const parts = asset.parts.map((part) => {
    const p = part.positions
    requireGeometry(
      (p instanceof Float32Array || p instanceof Float64Array) && p.length >= 9 && !(p.length % 3),
      'Invalid XYZ column',
    )
    requireGeometry(
      part.indices instanceof Uint32Array && part.indices.length >= 3 && !(part.indices.length % 3),
      'Invalid triangle column',
    )
    requireGeometry(
      part.materialIndex === undefined ||
        (Number.isInteger(part.materialIndex) &&
          part.materialIndex >= 0 &&
          part.materialIndex < materials.length),
      'Invalid material index',
    )
    const positions = new Float64Array(p.length)
    for (let i = 0; i < p.length; i += 3) positions.set(convert(...triple(p, i)), i)
    requireGeometry(positions.every(Number.isFinite), 'Non-finite vertex')
    const mesh = topology(positions, part.indices)
    loss.degenerateTrianglesRemoved += mesh.removed
    if (mesh.closed && mesh.inverted) warnings.push('Closed part has inward winding')
    return {
      positions,
      indices: mesh.indices,
      closed: part.closed !== false && mesh.closed,
      material: part.materialIndex ?? -1,
    }
  })
  const reflected = new Map<number, number>()
  const nodes = asset.nodes ?? [{ partIndices: parts.map((_, i) => i) }]
  const matrices = new Map<number, number[]>()
  const depths = new Map<number, number>()
  function world(id: number, depth: number): number[] {
    requireGeometry(
      Number.isInteger(id) && id >= 0 && id < nodes.length && depth <= 64,
      'Invalid or cyclic node hierarchy',
    )
    const cached = matrices.get(id)
    if (cached) {
      requireGeometry(depth + depths.get(id)! <= 64, 'Node hierarchy exceeds depth limit')
      return cached
    }
    const node = nodes[id]!,
      m = Array.from(node.matrix ?? identity)
    requireGeometry(
      m.length === 16 && m.every(Number.isFinite) && m[3] === 0 && m[7] === 0 && m[11] === 0 && m[15] === 1,
      'Invalid affine matrix',
    )
    const result = node.parent === undefined ? m : multiply(world(node.parent, depth + 1), m)
    depths.set(id, node.parent === undefined ? 0 : depths.get(node.parent)! + 1)
    matrices.set(id, result)
    return result
  }
  const groups: number[][] = [],
    keys = new Map<string, number>()
  const nodeGroups: number[] = [],
    translations: number[] = [],
    axes: number[] = [],
    refs: number[] = [],
    scales: number[] = [],
    mirrored: number[] = []
  const min = [Infinity, Infinity, Infinity],
    max = min.map((v) => -v)
  for (const [id, node] of nodes.entries()) {
    const source = world(id, 0)
    let m = yUp ? multiply(multiply(rotate, source), inverse) : [...source]
    for (let k = 12; k < 15; k++) m[k] = m[k]! * scale
    let members = [...(node.partIndices ?? [])]
    if (!members.length) continue
    const columns = [0, 4, 8].map((i) => triple(m, i))
    let lengths = columns.map((c) => Math.hypot(...c))
    requireGeometry(
      lengths.every((v) => Number.isFinite(v) && v > 1e-12),
      'Singular node transform',
    )
    let basis = columns.map((c, i) => c.map((v) => v / lengths[i]!) as Vec)
    const det = dot(cross(basis[0]!, basis[1]!), basis[2]!)
    requireGeometry(Math.abs(det) > 1e-12, 'Singular node transform')
    const bake =
      Math.max(
        Math.abs(dot(basis[0]!, basis[1]!)),
        Math.abs(dot(basis[0]!, basis[2]!)),
        Math.abs(dot(basis[1]!, basis[2]!)),
      ) > 1e-6
    members = members.map((index) => {
      requireGeometry(
        Number.isInteger(index) && index >= 0 && index < asset.parts.length,
        'Invalid node part',
      )
      const part = parts[index]!,
        p = part.positions
      const cached = !bake && det < 0 ? reflected.get(index) : undefined
      const baked = bake || (det < 0 && cached === undefined) ? new Float64Array(p.length) : undefined
      for (let i = 0; i < p.length; i += 3) {
        const q = point(m, ...triple(p, i))
        requireGeometry(q.every(Number.isFinite), 'Non-finite transformed point')
        for (let k = 0; k < 3; k++) {
          min[k] = Math.min(min[k]!, q[k]!)
          max[k] = Math.max(max[k]!, q[k]!)
        }
        if (baked) {
          // Keep translation, rotation and scale on the instance. Only the
          // reflection changes the shared source geometry and its winding.
          baked.set(bake ? q : [p[i]!, -p[i + 1]!, p[i + 2]!], i)
        }
      }
      if (!baked) return cached ?? index
      const indices = part.indices.slice()
      if (det < 0)
        for (let k = 0; k < indices.length; k += 3)
          [indices[k + 1], indices[k + 2]] = [indices[k + 2]!, indices[k + 1]!]
      const variant = parts.push({ ...part, positions: baked, indices }) - 1
      if (!bake) reflected.set(index, variant)
      return variant
    })
    if (bake) {
      loss.nonUniformOrShearedNodesBaked++
      m = identity
      basis = [
        [1, 0, 0],
        [0, 1, 0],
        [0, 0, 1],
      ]
      lengths = [1, 1, 1]
    } else {
      const zAxis = basis[2]!
      const proj = dot(basis[0]!, zAxis)
      const xRaw: Vec = [
        basis[0]![0] - proj * zAxis[0],
        basis[0]![1] - proj * zAxis[1],
        basis[0]![2] - proj * zAxis[2],
      ]
      const xLen = Math.hypot(...xRaw)
      basis[0] = [xRaw[0] / xLen, xRaw[1] / xLen, xRaw[2] / xLen]
    }
    const key = JSON.stringify([node.groupKey ?? null, members])
    let group = keys.get(key)
    if (group === undefined) {
      group = groups.push(members) - 1
      keys.set(key, group)
    }
    nodeGroups.push(group)
    translations.push(...triple(m, 12))
    refs.push(...basis[0]!)
    axes.push(...basis[2]!)
    scales.push(...lengths)
    mirrored.push(0)
  }
  requireGeometry(nodeGroups.length, 'Asset contains no geometry nodes')
  const pivot = asset.pivot ?? 'origin'
  const shift =
    typeof pivot !== 'string'
      ? convert(...pivot)
      : pivot === 'origin'
        ? [0, 0, 0]
        : min.map((v, i) => (pivot === 'bottom-center' && i === 2 ? v : v / 2 + max[i]! / 2))
  requireGeometry(shift.every(Number.isFinite), 'Invalid pivot')
  for (let i = 0; i < translations.length; i++) translations[i] = translations[i]! - shift[i % 3]!
  // Pack only reachable parts, including dedicated copies for baked nodes.
  const used = [...new Set(groups.flat())],
    remap = new Map(used.map((id, i) => [id, i]))
  const positions = new Float64Array(used.reduce((sum, id) => sum + parts[id]!.positions.length, 0))
  const indices = new Uint32Array(used.reduce((sum, id) => sum + parts[id]!.indices.length, 0))
  const offsets: number[] = []
  let v = 0,
    t = 0
  for (const id of used) {
    const part = parts[id]!
    offsets.push(v / 3, t / 3)
    positions.set(part.positions, v)
    indices.set(part.indices, t)
    v += part.positions.length
    t += part.indices.length
  }
  const groupOffsets = [0n]
  for (const group of groups) groupOffsets.push(groupOffsets.at(-1)! + BigInt(group.length))
  return Object.freeze({
    kind: 'prepared-geometry',
    positions,
    indices,
    partOffsets: Uint32Array.from(offsets),
    partClosed: Uint8Array.from(used, (id) => Number(parts[id]!.closed)),
    partMaterials: Int32Array.from(used, (id) => parts[id]!.material),
    materialsRgba: Float64Array.from(materials.flatMap((m) => [...m.rgba])),
    materialFlags: Uint8Array.from(materials, (m) => Number(m.doubleSided !== false)),
    materialNames,
    materialNameOffsets: BigUint64Array.from(materialNameOffsets),
    groupPartIndices: Uint32Array.from(groups.flat(), (id) => remap.get(id)!),
    groupPartOffsets: BigUint64Array.from(groupOffsets),
    nodeGroupIndices: Uint32Array.from(nodeGroups),
    nodePositions: Float64Array.from(translations),
    nodeAxes: Float64Array.from(axes),
    nodeRefDirections: Float64Array.from(refs),
    nodeScales: Float64Array.from(scales),
    nodeMirrored: Uint8Array.from(mirrored),
    lossReport: { ...loss, warnings },
  })
}
