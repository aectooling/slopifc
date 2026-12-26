import type { IfcGeometryMoves, IfcGeometryPatch, IfcRenderData } from '@aectooling/slopifc-wasm'
import { Box3, Matrix4, Vector3 } from 'three'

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
  const model = new Box3(), box = new Box3(), matrix = new Matrix4()
  for (let row = 0; row < base.instances.count; row++) {
    const offset = base.instances.geometryIndices[row] * 6
    box.min.fromArray(bounds, offset)
    box.max.fromArray(bounds, offset + 3)
    model.union(box.applyMatrix4(matrix.fromArray(matrices, row * 16)))
  }
  const modelBounds = model.isEmpty() ? new Float32Array(6) : Float32Array.from([...model.min, ...model.max])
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
  const model = new Box3(), box = new Box3(), matrix = new Matrix4()
  const vmin = new Vector3(), vmax = new Vector3()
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
        box.set(vmin.fromArray(geometries.bounds, geometry * 6), vmax.fromArray(geometries.bounds, geometry * 6 + 3))
        model.union(box.applyMatrix4(matrix.fromArray(data.instances.matrices, i * 16)))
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
    modelBounds: model.isEmpty() ? new Float32Array(6) : Float32Array.from([...model.min, ...model.max]),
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
