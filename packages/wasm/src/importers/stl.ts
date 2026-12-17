import { IfcInvalidArgumentError } from '../errors.js'
import { importLoss, type IfcGeometryAsset } from '../core/byog.js'
export type GeometryImportOptions = Partial<
  Pick<IfcGeometryAsset, 'sourceUnits' | 'upAxis' | 'pivot' | 'name'>
>

export function parseStl(
  input: ArrayBuffer | Uint8Array,
  options: GeometryImportOptions = {},
): IfcGeometryAsset {
  const bytes = input instanceof Uint8Array ? input : new Uint8Array(input)
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const binary = bytes.length >= 84 && 84 + view.getUint32(80, true) * 50 === bytes.length
  const positions: number[] = [],
    indices: number[] = []
  // Slots contain vertex ID + 1. Compare exact f32 words on collisions.
  let slots = new Uint32Array(32),
    words = new Uint32Array(48)
  function slot(x: number, y: number, z: number) {
    let i = (Math.imul(x, 73856093) ^ Math.imul(y, 19349663) ^ Math.imul(z, 83492791)) >>> 0
    i = (i ^ (i >>> 16)) & (slots.length - 1)
    while (slots[i]) {
      const start = (slots[i]! - 1) * 3
      if (words[start] === x && words[start + 1] === y && words[start + 2] === z) break
      i = (i + 1) & (slots.length - 1)
    }
    return i
  }
  const point = new Float32Array(3),
    bits = new Uint32Array(point.buffer)
  function vertex(x: number, y: number, z: number) {
    point.set([x, y, z])
    if (!point.every(Number.isFinite)) throw new IfcInvalidArgumentError('Non-finite STL coordinate')
    for (let k = 0; k < 3; k++) if (point[k] === 0) point[k] = 0
    let i = slot(bits[0]!, bits[1]!, bits[2]!)
    if (!slots[i]) {
      if (positions.length === words.length) {
        const old = words
        words = new Uint32Array(old.length * 2)
        words.set(old)
        slots = new Uint32Array(slots.length * 2)
        for (let j = 0; j < old.length; j += 3) slots[slot(old[j]!, old[j + 1]!, old[j + 2]!)] = j / 3 + 1
        i = slot(bits[0]!, bits[1]!, bits[2]!)
      }
      slots[i] = positions.length / 3 + 1
      words.set(bits, positions.length)
      positions.push(...point)
    }
    indices.push(slots[i]! - 1)
  }
  if (binary) {
    for (let facet = 84; facet < bytes.length; facet += 50)
      for (let offset = facet + 12; offset < facet + 48; offset += 12)
        vertex(
          view.getFloat32(offset, true),
          view.getFloat32(offset + 4, true),
          view.getFloat32(offset + 8, true),
        )
  } else {
    const lines = new TextDecoder()
      .decode(bytes)
      .split(/\r?\n/)
      .map((s) => s.trim())
      .filter(Boolean)
    let i = 0
    const expect = (pattern: RegExp) => {
      const line = lines[i++]
      if (line === undefined || !pattern.test(line))
        throw new IfcInvalidArgumentError('Invalid ASCII STL facet')
      return line
    }
    while (i < lines.length) {
      expect(/^solid(?:\s|$)/i)
      while (i < lines.length && !/^endsolid(?:\s|$)/i.test(lines[i]!)) {
        expect(/^facet\s+normal\s+\S+\s+\S+\s+\S+$/i)
        expect(/^outer\s+loop$/i)
        for (let k = 0; k < 3; k++) {
          const fields = expect(/^vertex\s+\S+\s+\S+\s+\S+$/i).split(/\s+/)
          vertex(Number(fields[1]), Number(fields[2]), Number(fields[3]))
        }
        expect(/^endloop$/i)
        expect(/^endfacet$/i)
      }
      expect(/^endsolid(?:\s|$)/i)
    }
  }
  if (!indices.length) throw new IfcInvalidArgumentError('Empty STL')
  return {
    sourceUnits: 'mm',
    upAxis: 'Z',
    ...options,
    parts: [{ positions: Float32Array.from(positions), indices: Uint32Array.from(indices) }],
    lossReport: {
      ...importLoss('stl'),
      strippedVertexNormals: indices.length / 3,
      warnings: ['STL supplies no length unit or material metadata.'],
    },
  }
}
