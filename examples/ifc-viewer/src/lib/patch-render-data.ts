import type { IfcGeometryMoves, IfcGeometryPatch, IfcRenderData } from '@aectooling/slopifc-wasm'

/** Enclose float32 shader evaluation, including reassociation and contraction.
 * Use the absolute term sum so cancellation near zero cannot shrink the error
 * allowance. See render_rounding.rowEstimate in the geometry core. */
function instanceBounds(bounds: ArrayLike<number>, geometry: Uint32Array, matrices: Float32Array, count: number) {
  if (!count) return new Float32Array(6)
  const model = [Infinity, Infinity, Infinity, -Infinity, -Infinity, -Infinity]
  const normal = 2 ** -126, u = 2 ** -24
  // One multiply and at most three additions, plus the JS accumulation.
  const relative = 4 * u / (1 - 4 * u) + 8 * Number.EPSILON
  for (let row = 0; row < count; row++) {
    const start = geometry[row] * 6
    for (let axis = 0; axis < 3; axis++) {
      const offset = row * 16 + axis, t = matrices[offset + 12]
      let low = Math.abs(t) < normal ? Math.min(t, 0) : t
      let high = Math.abs(t) < normal ? Math.max(t, 0) : t
      let magnitude = Math.abs(t), terms = 0
      for (let c = 0; c < 3; c++) {
        const coefficient = matrices[offset + c * 4]
        if (coefficient === 0) continue
        terms += Math.abs(coefficient) === 1 ? 1 : 2
        const min = bounds[start + c], max = bounds[start + c + 3]
        const a = coefficient * min, b = coefficient * max
        // A subnormal input can be treated as zero by the GPU.
        const flush = Math.abs(coefficient) < normal || (min < normal && max > -normal)
        low += flush ? Math.min(0, a, b) : Math.min(a, b)
        high += flush ? Math.max(0, a, b) : Math.max(a, b)
        magnitude += Math.max(Math.abs(a), Math.abs(b))
      }
      // A signed unit axis has just one rounded sum. Outward endpoint
      // rounding covers it exactly, apart from flushing a tiny result.
      const error = terms <= 1 ? 0 : relative * magnitude + 8 * normal
      if (low < normal && high > -normal) {
        low = Math.min(low, 0)
        high = Math.max(high, 0)
      }
      model[axis] = Math.min(model[axis], low - error)
      model[axis + 3] = Math.max(model[axis + 3], high + error)
    }
  }
  // Round the six final endpoints outwards, once for the whole scene.
  const result = Float32Array.from(model), bits = new Uint32Array(result.buffer)
  for (let i = 0; i < 6; i++) {
    const upper = i >= 3
    if (upper ? result[i] < model[i] : result[i] > model[i]) {
      if (result[i] === 0) result[i] = upper ? 2 ** -149 : -(2 ** -149)
      else bits[i] += (result[i] > 0) === upper ? 1 : -1
    }
  }
  return result
}

/** Replace only affected instances. Reuse the vertex and index pools of surviving geometry. */
export function patchRenderData(base: IfcRenderData, patch: IfcGeometryPatch): IfcRenderData {
  const excluded = new Set([...patch.products, ...patch.removed])
  return mergeRenderData([{ data: base, excluded }, ...(patch.renderData ? [{ data: patch.renderData }] : [])])
}

/** Stage absolute matrices without changing the published scene or its row order. */
export function moveRenderData(base: IfcRenderData, moves: IfcGeometryMoves): IfcRenderData {
  const bounds = base.geometries.bounds
  if (!bounds || moves.rows.length * 16 !== moves.matrices.length) throw new Error('Invalid scene move data.')
  const matrices = base.instances.matrices.slice()
  for (const [i, row] of moves.rows.entries()) {
    if (row >= base.instances.count) throw new Error('Move row is outside the displayed scene.')
    matrices.set(moves.matrices.subarray(i * 16, i * 16 + 16), row * 16)
  }
  // Recompute bounds because an extreme instance can move back inside.
  const modelBounds = instanceBounds(bounds, base.instances.geometryIndices, matrices, base.instances.count)
  return { ...base, instances: { ...base.instances, matrices }, modelBounds }
}

/**
 * One scene from a full stream's batches, in stream order. Vertex and index
 * chunks are adopted, not copied; the small tables are appended with remaps.
 * Instance order within a product is the batches' and is not relied on.
 * `frame` (the displayed scene, whose frame the stream shares) frames an
 * empty result.
 */
export function streamRenderData(batches: readonly IfcRenderData[], frame: IfcRenderData): IfcRenderData {
  return mergeRenderData(batches.map(data => ({ data })), frame)
}

/**
 * Append `parts` in order into one render data: each part's instances (minus
 * its `excluded` products) with their geometry, material and entity rows
 * remapped, its chunk arrays adopted as they are. Every part shares one frame.
 */
function mergeRenderData(parts: readonly { data: IfcRenderData; excluded?: ReadonlySet<bigint> }[], empty: IfcRenderData = parts[0]!.data): IfcRenderData {
  const shown = parts.filter(part => part.data.instances.count > 0)
  const frame = shown[0]?.data ?? empty
  for (const { data } of shown) {
    if (data.vertexStride !== frame.vertexStride || !frame.modelOrigin.every((x, i) => x === data.modelOrigin[i]) ||
      !frame.worldFromModel.every((x, i) => x === data.worldFromModel[i])) throw new Error('Patch uses a different scene frame.')
  }
  const vertexChunks: Float32Array[] = [], indexChunks: Uint32Array[] = []
  const geometries = { vertexOffsets: [] as number[], vertexCounts: [] as number[], vertexChunkIndices: [] as number[], indexOffsets: [] as number[], indexCounts: [] as number[], indexChunkIndices: [] as number[], representationItemIDs: [] as bigint[], bounds: [] as number[] }
  const batches = { geometryIndices: [] as number[], materialIndices: [] as number[], instanceOffsets: [] as number[], instanceCounts: [] as number[], flags: [] as number[] }
  const expressIDs: bigint[] = [], typeIDs: number[] = [], materialNames: (string | undefined)[] = [], rgba: number[] = []
  const capacity = parts.reduce((sum, part) => sum + part.data.instances.count, 0)
  const geometryIndices = new Uint32Array(capacity), materialIndices = new Uint32Array(capacity), entityIndices = new Uint32Array(capacity)
  const matrices = new Float32Array(capacity * 16), flags = new Uint8Array(capacity)
  let count = 0

  const append = (data: IfcRenderData, excluded: ReadonlySet<bigint> | undefined) => {
    const geometryMap = new Map<number, number>(), materialMap = new Map<number, number>(), entityMap = new Map<number, number>()
    const vertexMap = new Map<number, number>(), indexMap = new Map<number, number>()
    const geometryRow = (id: number) => {
      const previous = geometryMap.get(id)
      if (previous !== undefined) return previous
      const result = geometries.vertexOffsets.length
      geometryMap.set(id, result)
      const table = data.geometries, vertex = table.vertexChunkIndices[id], index = table.indexChunkIndices[id]
      if (!vertexMap.has(vertex)) vertexMap.set(vertex, vertexChunks.push(data.vertexChunks[vertex]) - 1)
      if (!indexMap.has(index)) indexMap.set(index, indexChunks.push(data.indexChunks[index]) - 1)
      geometries.vertexChunkIndices.push(vertexMap.get(vertex)!)
      geometries.indexChunkIndices.push(indexMap.get(index)!)
      geometries.vertexOffsets.push(table.vertexOffsets[id]); geometries.vertexCounts.push(table.vertexCounts[id])
      geometries.indexOffsets.push(table.indexOffsets[id]); geometries.indexCounts.push(table.indexCounts[id])
      geometries.representationItemIDs.push(table.representationItemIDs[id])
      if (!table.bounds) throw new Error('Patch did not provide geometry bounds.')
      geometries.bounds.push(...table.bounds.subarray(id * 6, id * 6 + 6))
      return result
    }
    const materialRow = (id: number) => {
      const previous = materialMap.get(id)
      if (previous !== undefined) return previous
      const result = materialNames.push(data.materials.name(id)) - 1
      materialMap.set(id, result)
      rgba.push(...data.materials.rgba.subarray(id * 4, id * 4 + 4))
      return result
    }
    for (let b = 0; b < data.batches.count; b++) {
      const start = count, offset = data.batches.instanceOffsets[b], end = offset + data.batches.instanceCounts[b]
      const geometryId = data.batches.geometryIndices[b], materialId = data.batches.materialIndices[b]
      for (let i = offset; i < end; i++) {
        const entity = data.instances.entityIndices[i], expressID = data.entities.expressIDs[entity]
        if (excluded?.has(expressID)) continue
        if (!entityMap.has(entity)) {
          entityMap.set(entity, expressIDs.push(expressID) - 1)
          typeIDs.push(data.entities.typeIDs[entity])
        }
        const geometry = geometryRow(geometryId)
        geometryIndices[count] = geometry
        materialIndices[count] = materialRow(materialId)
        entityIndices[count] = entityMap.get(entity)!
        flags[count] = data.instances.flags[i]
        matrices.set(data.instances.matrices.subarray(i * 16, i * 16 + 16), count * 16)
        count++
      }
      if (count === start) continue
      batches.geometryIndices.push(geometryIndices[start]); batches.materialIndices.push(materialIndices[start])
      batches.instanceOffsets.push(start); batches.instanceCounts.push(count - start); batches.flags.push(data.batches.flags[b])
    }
  }
  for (const part of parts) append(part.data, part.excluded)
  const encoder = new TextEncoder(), nameOffsets = new Uint32Array(materialNames.length + 1)
  const names = materialNames.map((name, i) => {
    const bytes = encoder.encode(name ?? '')
    nameOffsets[i + 1] = nameOffsets[i] + bytes.length
    return bytes
  })
  const nameData = new Uint8Array(nameOffsets.at(-1)!)
  names.forEach((bytes, i) => nameData.set(bytes, nameOffsets[i]))
  return {
    vertexStride: frame.vertexStride, vertexChunks, indexChunks,
    worldFromModel: frame.worldFromModel, modelOrigin: frame.modelOrigin,
    modelBounds: instanceBounds(geometries.bounds, geometryIndices, matrices, count),
    entities: { expressIDs: BigUint64Array.from(expressIDs), typeIDs: Uint16Array.from(typeIDs) },
    materials: { count: materialNames.length, name: i => materialNames[i], rgba: Float32Array.from(rgba), nameData, nameOffsets },
    geometries: {
      count: geometries.vertexOffsets.length,
      vertexOffsets: Uint32Array.from(geometries.vertexOffsets), vertexCounts: Uint32Array.from(geometries.vertexCounts), vertexChunkIndices: Uint32Array.from(geometries.vertexChunkIndices),
      indexOffsets: Uint32Array.from(geometries.indexOffsets), indexCounts: Uint32Array.from(geometries.indexCounts), indexChunkIndices: Uint32Array.from(geometries.indexChunkIndices),
      representationItemIDs: BigUint64Array.from(geometries.representationItemIDs), bounds: Float32Array.from(geometries.bounds),
    },
    batches: {
      count: batches.flags.length, flags: Uint8Array.from(batches.flags),
      geometryIndices: Uint32Array.from(batches.geometryIndices), materialIndices: Uint32Array.from(batches.materialIndices),
      instanceOffsets: Uint32Array.from(batches.instanceOffsets), instanceCounts: Uint32Array.from(batches.instanceCounts),
    },
    instances: { count, geometryIndices: geometryIndices.subarray(0, count), materialIndices: materialIndices.subarray(0, count), entityIndices: entityIndices.subarray(0, count), matrices: matrices.subarray(0, count * 16), flags: flags.subarray(0, count) },
  }
}
