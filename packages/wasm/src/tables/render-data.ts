import { IfcAbiError } from '../errors.js'
import type { WasmRawApi, RawRenderDescriptor } from '../abi/raw-api.js'
import { SealedMemory } from '../abi/memory-views.js'
import { readPooledString } from '../abi/memory-views.js'
import { readRenderDescriptor } from '../abi/raw-api.js'
import type {
  IfcBatchTable,
  IfcGeometryTable,
  IfcInstanceTable,
  IfcMaterialTable,
  IfcRenderData,
  IfcRenderEntityTable,
} from './render-data.types.js'

export type {
  IfcBatchTable,
  IfcGeometryTable,
  IfcInstanceTable,
  IfcMaterialTable,
  IfcRenderData,
  IfcRenderEntityTable,
} from './render-data.types.js'

/**
 * Decode a render descriptor into borrowed public views.
 *
 * Split out from the runtime so descriptor decoding can be exercised against
 * hand-built buffers without instantiating WASM.
 */
export function createRenderData(
  memory: SealedMemory,
  descriptorPtr: number,
): IfcRenderData {
  return readRenderData(memory, readRenderDescriptor(memory.buffer, descriptorPtr))
}

function readRenderData(
  memory: Pick<SealedMemory, 'view' | 'optionalView' | 'assertUsable'>,
  d: RawRenderDescriptor,
  chunks?: (kind: 0 | 1, count: number) => Float32Array[] | Uint32Array[],
  assertMaterialUsable: (() => void) | undefined = memory.assertUsable.bind(memory),
): IfcRenderData {
  const {
    geometryCount,
    instanceCount,
    batchCount,
    materialCount,
    entityCount,
  } = d

  const bounds = memory.optionalView(
    'f32',
    d.geometryBounds,
    'geometries.bounds',
    geometryCount * 6,
  )

  const chunkViews = <K extends 'f32' | 'u32'>(
    kind: K,
    table: { readonly ptr: number; readonly len: number },
    what: string,
  ) => {
    const words = memory.view('u32', { ptr: table.ptr, len: table.len * 2 }, what)
    return Array.from({ length: table.len }, (_, index) =>
      memory.view(
        kind,
        { ptr: words[index * 2] ?? 0, len: words[index * 2 + 1] ?? 0 },
        `${what}[${index}]`,
      ),
    )
  }

  const vertexChunks = (chunks?.(0, d.vertexChunks.len) ?? chunkViews('f32', d.vertexChunks, 'vertexChunks')) as Float32Array[]
  const indexChunks = (chunks?.(1, d.indexChunks.len) ?? chunkViews('u32', d.indexChunks, 'indexChunks')) as Uint32Array[]

  const geometries: IfcGeometryTable = {
    count: geometryCount,
    vertexOffsets: memory.view(
      'u32',
      d.geometryVertexOffsets,
      'geometries.vertexOffsets',
      geometryCount,
    ),
    vertexCounts: memory.view(
      'u32',
      d.geometryVertexCounts,
      'geometries.vertexCounts',
      geometryCount,
    ),
    vertexChunkIndices: memory.view(
      'u32',
      d.geometryVertexChunkIndices,
      'geometries.vertexChunkIndices',
      geometryCount,
    ),
    indexOffsets: memory.view(
      'u32',
      d.geometryIndexOffsets,
      'geometries.indexOffsets',
      geometryCount,
    ),
    indexCounts: memory.view(
      'u32',
      d.geometryIndexCounts,
      'geometries.indexCounts',
      geometryCount,
    ),
    indexChunkIndices: memory.view(
      'u32',
      d.geometryIndexChunkIndices,
      'geometries.indexChunkIndices',
      geometryCount,
    ),
    representationItemIDs: memory.view(
      'u64',
      d.geometryRepresentationItemIDs,
      'geometries.representationItemIDs',
      geometryCount,
    ),
    ...(bounds === undefined ? {} : { bounds }),
  }

  const instances: IfcInstanceTable = {
    count: instanceCount,
    geometryIndices: memory.view(
      'u32',
      d.instanceGeometryIndices,
      'instances.geometryIndices',
      instanceCount,
    ),
    materialIndices: memory.view(
      'u32',
      d.instanceMaterialIndices,
      'instances.materialIndices',
      instanceCount,
    ),
    entityIndices: memory.view(
      'u32',
      d.instanceEntityIndices,
      'instances.entityIndices',
      instanceCount,
    ),
    matrices: memory.view(
      'f32',
      d.instanceMatrices,
      'instances.matrices',
      instanceCount * 16,
    ),
    flags: memory.view('u8', d.instanceFlags, 'instances.flags', instanceCount),
  }

  const batches: IfcBatchTable = {
    count: batchCount,
    geometryIndices: memory.view(
      'u32',
      d.batchGeometryIndices,
      'batches.geometryIndices',
      batchCount,
    ),
    materialIndices: memory.view(
      'u32',
      d.batchMaterialIndices,
      'batches.materialIndices',
      batchCount,
    ),
    instanceOffsets: memory.view(
      'u32',
      d.batchInstanceOffsets,
      'batches.instanceOffsets',
      batchCount,
    ),
    instanceCounts: memory.view(
      'u32',
      d.batchInstanceCounts,
      'batches.instanceCounts',
      batchCount,
    ),
    flags: memory.view('u8', d.batchFlags, 'batches.flags', batchCount),
  }

  const nameData = memory.view(
    'u8',
    d.materialNameData,
    'materials.nameData',
  )
  const nameOffsets = memory.view(
    'u32',
    d.materialNameOffsets,
    'materials.nameOffsets',
    materialCount + 1,
  )
  const materials: IfcMaterialTable = {
    count: materialCount,
    rgba: memory.view('f32', d.materialRgba, 'materials.rgba', materialCount * 4),
    nameData,
    nameOffsets,
    name: materialNameReader(nameData, nameOffsets, materialCount, assertMaterialUsable),
  }

  const entities: IfcRenderEntityTable = {
    expressIDs: memory.view(
      'u64',
      d.entityExpressIDs,
      'entities.expressIDs',
      entityCount,
    ),
    typeIDs: memory.view('u16', d.entityTypeIDs, 'entities.typeIDs', entityCount),
  }

  return {
    vertexStride: d.vertexStride as 3 | 6,
    vertexChunks,
    indexChunks,
    geometries,
    instances,
    batches,
    materials,
    entities,
    modelOrigin: memory.view('f64', d.modelOrigin, 'modelOrigin', 3),
    worldFromModel: memory.view('f64', d.worldFromModel, 'worldFromModel', 16),
    modelBounds: memory.view('f32', d.modelBounds, 'modelBounds', 6),
  }
}

// Keep owned name readers independent of the decoder and its WASM memory.
function materialNameReader(
  data: Uint8Array,
  offsets: Uint32Array,
  count: number,
  assertUsable?: () => void,
): IfcMaterialTable['name'] {
  return (index) => {
    assertUsable?.()
    if (index < 0 || index >= count) return undefined
    return readPooledString(data, offsets, index)
  }
}

const assertOwnedMaterialUsable = () => {}

/** Decode a batch into independent JavaScript allocations. The caller owns cleanup. */
export function createOwnedBatchRenderData(
  raw: Pick<WasmRawApi, 'batchDescriptor' | 'batchChunk'>,
  memory: WebAssembly.Memory,
  batchHandle: number,
): IfcRenderData {
  const d = raw.batchDescriptor(batchHandle)
  if ((d.featureFlags & 0x02) === 0) throw new IfcAbiError('batch descriptor requires feature flag 0x02')
  if (d.vertexChunks.ptr !== 0 || d.indexChunks.ptr !== 0) throw new IfcAbiError('batch chunk tables require null pointers')
  const reader: Pick<SealedMemory, 'view' | 'optionalView' | 'assertUsable'> = {
    assertUsable() {},
    view(kind, span, what, expectedLength) {
      return new SealedMemory(memory.buffer).view(kind, span, what, expectedLength).slice() as ReturnType<SealedMemory['view']> as never
    },
    optionalView(kind, span, what, expectedLength) {
      if (span.ptr === 0 && span.len === 0) return undefined
      return this.view(kind, span, what, expectedLength)
    },
  }
  return readRenderData(reader, d, (kind, count) => Array.from({ length: count }, (_, index) => {
    const span = raw.batchChunk(batchHandle, kind, index)
    return kind === 0 ? reader.view('f32', span, `vertexChunks[${index}]`) : reader.view('u32', span, `indexChunks[${index}]`)
  }) as Float32Array[] | Uint32Array[], assertOwnedMaterialUsable)
}
