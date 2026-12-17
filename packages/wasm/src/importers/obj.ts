import { IfcInvalidArgumentError } from '../errors.js'
import {
  importLoss,
  type IfcGeometryAsset,
  type IfcSurfaceMaterial,
  type StrippedPbrChannel,
} from '../core/byog.js'
import type { GeometryImportOptions } from './stl.js'

type Point = [number, number, number]
function invalid(message: string): never {
  throw new IfcInvalidArgumentError(message)
}
function triangulate(ids: number[], points: Point[], output: number[]) {
  if (ids.length === 3) {
    output.push(ids[0]!, ids[1]!, ids[2]!)
    return
  }
  const normal: Point = [0, 0, 0]
  for (let i = 0; i < ids.length; i++) {
    const a = points[ids[i]!]!,
      b = points[ids[(i + 1) % ids.length]!]!
    normal[0] += (a[1] - b[1]) * (a[2] + b[2])
    normal[1] += (a[2] - b[2]) * (a[0] + b[0])
    normal[2] += (a[0] - b[0]) * (a[1] + b[1])
  }
  const axis = normal.map(Math.abs).indexOf(Math.max(...normal.map(Math.abs)))
  const x = (axis + 1) % 3,
    y = (axis + 2) % 3,
    sign = Math.sign(normal[axis]!)
  const orient = (a: number, b: number, c: number) => {
    const p = points[a]!,
      q = points[b]!,
      r = points[c]!
    return sign * ((q[x]! - p[x]!) * (r[y]! - p[y]!) - (q[y]! - p[y]!) * (r[x]! - p[x]!))
  }
  const ring = [...ids]
  while (ring.length > 3) {
    let found = false
    for (let i = 0; i < ring.length; i++) {
      const a = ring[(i + ring.length - 1) % ring.length]!,
        b = ring[i]!,
        c = ring[(i + 1) % ring.length]!
      if (
        orient(a, b, c) <= 0 ||
        ring.some(
          (p) =>
            p !== a &&
            p !== b &&
            p !== c &&
            orient(a, b, p) >= 0 &&
            orient(b, c, p) >= 0 &&
            orient(c, a, p) >= 0,
        )
      )
        continue
      output.push(a, b, c)
      ring.splice(i, 1)
      found = true
      break
    }
    if (!found) invalid('Cannot triangulate OBJ face')
  }
  output.push(...ring)
}

export function parseObj(
  objText: string,
  options: GeometryImportOptions & { mtlText?: string; colorSpace?: 'srgb' | 'linear' } = {},
): IfcGeometryAsset {
  const loss = { ...importLoss('obj') },
    warnings = new Set<string>(),
    channels = new Set<StrippedPbrChannel>()
  const materials: IfcSurfaceMaterial[] = [],
    names = new Map<string, number>()
  const lines = (text: string) =>
    text
      .replace(/\\\r?\n/g, ' ')
      .split(/\r?\n/)
      .map((s) => s.split('#')[0]!.trim().split(/\s+/))
  let colour: [number, number, number, number] | undefined
  for (const [op, ...args] of lines(options.mtlText ?? '')) {
    if (op === 'newmtl') {
      const name = args.join(' ')
      colour = [0.8, 0.8, 0.8, 1]
      names.set(name, materials.push({ name, rgba: colour }) - 1)
    } else if (colour && op === 'Kd') {
      if (args.length !== 3) invalid('Invalid MTL Kd colour')
      args.forEach((s, i) => {
        const n = Number(s)
        if (!(n >= 0 && n <= 1)) invalid('MTL colour outside [0,1]')
        colour![i] =
          options.colorSpace === 'linear' ? n : n <= 0.04045 ? n / 12.92 : ((n + 0.055) / 1.055) ** 2.4
      })
    } else if (colour && (op === 'Tr' || op === 'd')) {
      const n = Number(args.at(-1))
      if (!(n >= 0 && n <= 1)) invalid('Invalid MTL opacity')
      colour[3] = op === 'Tr' ? 1 - n : n
    } else if (op?.startsWith('map_') || op === 'bump') loss.strippedTextures++
    else if (op === 'Ks' || op === 'Ke' || op === 'Ns')
      channels.add(op === 'Ks' ? 'specular' : op === 'Ke' ? 'emissive' : 'roughness')
  }
  const positions: Point[] = [],
    batches = new Map<string, { name: string; material: string; indices: number[] }>()
  let group = '',
    material = ''
  for (const [op, ...args] of lines(objText)) {
    if (op === 'v') {
      const p = args.slice(0, 3).map(Number)
      if (p.length !== 3 || !p.every(Number.isFinite)) invalid('Invalid OBJ vertex')
      positions.push(p as Point)
      if (args.length >= 6) loss.strippedVertexColors++
    } else if (op === 'g' || op === 'o') group = args.join(' ')
    else if (op === 'usemtl') material = args.join(' ')
    else if (op === 'vn') loss.strippedVertexNormals++
    else if (op === 'vt') loss.strippedUvSets++
    else if (op === 'l' || op === 'p') loss.droppedNonTrianglePrimitives++
    else if (op === 'mtllib' && !options.mtlText) warnings.add('Referenced MTL library was not supplied.')
    else if (op === 'f') {
      const ids = args.map((token) => {
        const field = token.split('/')[0]!
        if (!/^-?\d+$/.test(field)) invalid('Invalid OBJ index')
        const n = Number(field),
          index = n < 0 ? positions.length + n : n - 1
        if (index < 0 || index >= positions.length) invalid('OBJ vertex index out of range')
        return index
      })
      if (ids.length < 3) invalid('OBJ face requires three vertices')
      const key = JSON.stringify([group, material])
      let batch = batches.get(key)
      if (!batch) batches.set(key, (batch = { name: group, material, indices: [] }))
      triangulate(ids, positions, batch.indices)
    }
  }
  if (!batches.size) invalid('OBJ contains no faces')
  const parts = [...batches.values()].map((batch) => {
    const used = [...new Set(batch.indices)],
      remap = new Map(used.map((v, i) => [v, i]))
    const materialIndex = names.get(batch.material)
    if (batch.material && materialIndex === undefined)
      warnings.add('Unresolved OBJ material ' + batch.material)
    return {
      name: batch.name,
      positions: Float64Array.from(used.flatMap((i) => positions[i]!)),
      indices: Uint32Array.from(batch.indices, (i) => remap.get(i)!),
      ...(materialIndex === undefined ? {} : { materialIndex }),
    }
  })
  const { mtlText: _mtl, colorSpace: _space, ...settings } = options
  return {
    sourceUnits: 'm',
    upAxis: 'Y',
    ...settings,
    parts,
    materials,
    lossReport: { ...loss, strippedPbrChannels: [...channels], warnings: [...warnings] },
  }
}
