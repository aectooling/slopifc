import { IfcInvalidArgumentError } from '../errors.js'
import {
  importLoss,
  type IfcGeometryAsset,
  type IfcGeometryPart,
  type IfcGeometryNode,
  type StrippedPbrChannel,
} from '../core/byog.js'
import type { GeometryImportOptions } from './stl.js'

interface Accessor {
  bufferView: number
  byteOffset?: number
  componentType: number
  type: string
  count: number
  sparse?: unknown
  normalized?: boolean
}
interface Primitive {
  attributes: Record<string, number>
  indices?: number
  material?: number
  mode?: number
  targets?: unknown[]
  extensions?: Record<string, unknown>
}
interface Node {
  children?: number[]
  mesh?: number
  name?: string
  matrix?: number[]
  translation?: number[]
  rotation?: number[]
  scale?: number[]
}
interface Gltf {
  asset: { version: string }
  extensionsRequired?: string[]
  buffers: { byteLength: number; uri?: string }[]
  bufferViews: {
    buffer: number
    byteOffset?: number
    byteLength: number
    byteStride?: number
    extensions?: Record<string, unknown>
  }[]
  accessors: Accessor[]
  meshes: { primitives: Primitive[]; name?: string }[]
  nodes: Node[]
  scenes: { nodes?: number[] }[]
  scene?: number
  materials?: {
    name?: string
    alphaMode?: string
    doubleSided?: boolean
    emissiveFactor?: number[]
    extensions?: Record<string, unknown>
    pbrMetallicRoughness?: { baseColorFactor?: number[]; metallicFactor?: number; roughnessFactor?: number }
  }[]
  textures?: unknown[]
  animations?: unknown[]
  skins?: unknown[]
  images?: { uri?: string }[]
}
function check(test: unknown, reason: string): asserts test {
  if (!test) throw new IfcInvalidArgumentError('Invalid GLB: ' + reason)
}
function integer(v: number, min = 0) {
  return Number.isSafeInteger(v) && v >= min
}
function transform(n: Node) {
  if (n.matrix) {
    check(
      !n.scale && !n.translation && !n.rotation && n.matrix.length === 16 && n.matrix.every(Number.isFinite),
      'node matrix',
    )
    return n.matrix
  }
  const t = n.translation ?? [0, 0, 0],
    s = n.scale ?? [1, 1, 1],
    q = n.rotation ?? [0, 0, 0, 1]
  check(
    t.length === 3 &&
      s.length === 3 &&
      q.length === 4 &&
      [...t, ...s, ...q].every(Number.isFinite) &&
      Math.abs(Math.hypot(...q) - 1) < 1e-5,
    'node TRS',
  )
  const inv = 1 / Math.hypot(...q)
  const [x, y, z, w] = [q[0]! * inv, q[1]! * inv, q[2]! * inv, q[3]! * inv]
  return [
    (1 - 2 * (y * y + z * z)) * s[0]!,
    2 * (x * y + w * z) * s[0]!,
    2 * (x * z - w * y) * s[0]!,
    0,
    2 * (x * y - w * z) * s[1]!,
    (1 - 2 * (x * x + z * z)) * s[1]!,
    2 * (y * z + w * x) * s[1]!,
    0,
    2 * (x * z + w * y) * s[2]!,
    2 * (y * z - w * x) * s[2]!,
    (1 - 2 * (x * x + y * y)) * s[2]!,
    0,
    ...t,
    1,
  ]
}

export function parseGlb(
  input: ArrayBuffer | Uint8Array,
  options: GeometryImportOptions = {},
): IfcGeometryAsset {
  try {
    return parse(input instanceof Uint8Array ? input : new Uint8Array(input), options)
  } catch (e) {
    if (e instanceof IfcInvalidArgumentError) throw e
    throw new IfcInvalidArgumentError('Invalid GLB structure: ' + String(e))
  }
}
function parse(bytes: Uint8Array, options: GeometryImportOptions): IfcGeometryAsset {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const u32 = (i: number) => view.getUint32(i, true)
  check(bytes.length >= 20 && u32(0) === 0x46546c67 && u32(4) === 2 && u32(8) === bytes.length, 'header')
  let json: Gltf | undefined,
    bin = -1,
    length = 0
  for (let i = 12; i < bytes.length; ) {
    check(i + 8 <= bytes.length, 'chunk header')
    const n = u32(i),
      type = u32(i + 4)
    check(n % 4 === 0 && n <= bytes.length - i - 8, 'chunk length')
    if (i === 12 || type === 0x4e4f534a) {
      check(i === 12 && type === 0x4e4f534a, 'first JSON chunk')
      json = JSON.parse(
        new TextDecoder('utf-8', { fatal: true }).decode(bytes.subarray(i + 8, i + 8 + n)),
      ) as Gltf
    } else if (type === 0x004e4942) {
      check(bin < 0, 'duplicate BIN chunk')
      bin = i + 8
      length = n
    }
    i += 8 + n
  }
  check(
    json && json.asset.version === '2.0' && !json.extensionsRequired?.length,
    'version or required extension',
  )
  const g = json
  check(
    bin >= 0 &&
      g.buffers.length === 1 &&
      g.buffers[0]!.uri === undefined &&
      !g.images?.some((image) => image.uri !== undefined),
    'external resource or missing BIN',
  )
  const payload = g.buffers[0]!.byteLength
  check(integer(payload) && payload <= length && length - payload <= 3, 'BIN size')
  for (const b of g.bufferViews) {
    check(
      b.buffer === 0 &&
        integer(b.byteOffset ?? 0) &&
        integer(b.byteLength) &&
        (b.byteOffset ?? 0) + b.byteLength <= payload,
      'buffer view',
    )
    check(!b.extensions?.EXT_meshopt_compression, 'meshopt compression')
  }
  function accessor(id: number, position: true): Float32Array
  function accessor(id: number, position: false): Uint32Array
  function accessor(id: number, position: boolean) {
    const a = g.accessors[id]
    check(integer(id) && a && !a.sparse && !a.normalized && integer(a.count, 1), 'accessor')
    const v = g.bufferViews[a.bufferView]
    check(v && integer(a.bufferView), 'accessor view')
    const size = a.componentType === 5121 ? 1 : a.componentType === 5123 ? 2 : 4
    const components = position ? 3 : 1,
      width = size * components,
      stride = v.byteStride ?? width
    check(
      position
        ? a.type === 'VEC3' && a.componentType === 5126
        : a.type === 'SCALAR' && [5121, 5123, 5125].includes(a.componentType),
      'accessor type',
    )
    const off = a.byteOffset ?? 0,
      start = bin + (v.byteOffset ?? 0) + off,
      absolute = bytes.byteOffset + start
    check(
      integer(stride, width) &&
        stride % size === 0 &&
        integer(off) &&
        off + (a.count - 1) * stride + width <= v.byteLength,
      'accessor bounds',
    )
    const count = a.count * components
    if (stride === width && absolute % 4 === 0 && size === 4)
      return position
        ? new Float32Array(bytes.buffer, absolute, count)
        : new Uint32Array(bytes.buffer, absolute, count)
    const out = position ? new Float32Array(count) : new Uint32Array(count)
    for (let i = 0; i < a.count; i++)
      for (let k = 0; k < components; k++) {
        const at = start + i * stride + k * size
        out[i * components + k] = position
          ? view.getFloat32(at, true)
          : size === 1
            ? view.getUint8(at)
            : size === 2
              ? view.getUint16(at, true)
              : u32(at)
      }
    return out
  }
  const loss = {
    ...importLoss('glb'),
    strippedTextures: g.textures?.length ?? 0,
    strippedSkins: g.skins?.length ?? 0,
    strippedAnimations: g.animations?.length ?? 0,
  }
  const channels = new Set<StrippedPbrChannel>(),
    warnings = new Set<string>()
  const materials = (g.materials ?? []).map((m) => {
    const p = m.pbrMetallicRoughness,
      c = p?.baseColorFactor ?? [1, 1, 1, 1]
    check(c.length === 4 && c.every((v) => v >= 0 && v <= 1), 'baseColorFactor')
    if (p?.metallicFactor !== undefined && p.metallicFactor !== 1) channels.add('metallic')
    if (p?.roughnessFactor !== undefined && p.roughnessFactor !== 1) channels.add('roughness')
    if (m.emissiveFactor?.some((v) => v !== 0)) channels.add('emissive')
    for (const channel of ['transmission', 'clearcoat', 'ior', 'specular'] as const)
      if (m.extensions?.['KHR_materials_' + channel]) channels.add(channel)
    const alpha = m.alphaMode ?? 'OPAQUE'
    check(['OPAQUE', 'BLEND', 'MASK'].includes(alpha), 'alphaMode')
    if (alpha === 'MASK') warnings.add('Alpha masking was converted to an opaque surface.')
    return {
      ...(m.name === undefined ? {} : { name: m.name }),
      doubleSided: m.doubleSided ?? false,
      rgba: [c[0]!, c[1]!, c[2]!, alpha === 'BLEND' ? c[3]! : 1] as const,
    }
  })
  const parts: IfcGeometryPart[] = [],
    nodes: IfcGeometryNode[] = [],
    meshes = new Map<number, number[]>()
  function primitives(id: number) {
    const cached = meshes.get(id)
    if (cached) return cached
    const mesh = g.meshes[id]
    check(integer(id) && mesh, 'mesh index')
    const members: number[] = []
    for (const p of mesh.primitives) {
      check(!p.extensions?.KHR_draco_mesh_compression, 'Draco compression')
      const mode = p.mode ?? 4
      if (mode < 4) {
        loss.droppedNonTrianglePrimitives++
        continue
      }
      check([4, 5, 6].includes(mode), 'primitive mode')
      const positions = accessor(p.attributes.POSITION!, true)
      let indices: Uint32Array
      if (p.indices === undefined) {
        loss.unindexedPrimitivesSynthesized++
        indices = Uint32Array.from({ length: positions.length / 3 }, (_, i) => i)
      } else indices = accessor(p.indices, false)
      check(indices.length >= 3 && indices.every((i) => i < positions.length / 3), 'triangle indices')
      if (mode === 4) check(indices.length % 3 === 0, 'triangle count')
      else {
        const triangles = new Uint32Array(3 * (indices.length - 2))
        for (let i = 0; i < indices.length - 2; i++) {
          const odd = mode === 5 && i % 2 === 1
          triangles.set(
            [indices[mode === 6 ? 0 : odd ? i + 1 : i]!, indices[odd ? i : i + 1]!, indices[i + 2]!],
            i * 3,
          )
        }
        indices = triangles
      }
      check(
        p.material === undefined || (integer(p.material) && p.material < materials.length),
        'material index',
      )
      for (const attr of Object.keys(p.attributes)) {
        if (attr.startsWith('TEXCOORD_')) loss.strippedUvSets++
        else if (attr.startsWith('COLOR_')) loss.strippedVertexColors++
        else if (attr === 'NORMAL') loss.strippedVertexNormals++
        else if (attr.startsWith('JOINTS_') || attr.startsWith('WEIGHTS_'))
          warnings.add('Skinning attribute ' + attr + ' was stripped.')
      }
      loss.strippedMorphTargets += p.targets?.length ?? 0
      members.push(
        parts.push({
          positions,
          indices,
          ...(p.material === undefined ? {} : { materialIndex: p.material }),
        }) - 1,
      )
    }
    meshes.set(id, members)
    return members
  }
  const seen = new Set<number>()
  function visit(id: number, depth: number, parent?: number) {
    const n = g.nodes[id]
    check(integer(id) && n && !seen.has(id) && depth <= 64, 'node hierarchy')
    seen.add(id)
    const index =
      nodes.push({
        matrix: transform(n),
        ...(parent === undefined ? {} : { parent }),
        ...(n.name === undefined ? {} : { name: n.name }),
        ...(n.mesh === undefined ? {} : { groupKey: n.mesh, partIndices: primitives(n.mesh) }),
      }) - 1
    for (const child of n.children ?? []) visit(child, depth + 1, index)
  }
  const scene = g.scenes[g.scene ?? 0]
  check(scene, 'scene')
  for (const root of scene.nodes ?? []) visit(root, 0)
  check(parts.length, 'scene contains no triangles')
  return {
    sourceUnits: 'm',
    upAxis: 'Y',
    ...options,
    parts,
    nodes,
    materials,
    lossReport: { ...loss, strippedPbrChannels: [...channels], warnings: [...warnings] },
  }
}
