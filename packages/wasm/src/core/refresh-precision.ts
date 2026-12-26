import type { WasmRawApi } from '../abi/raw-api.js'
import type { IfcRenderData } from '../tables/render-data.types.js'

/** Inspect each shared mesh once, before worker transfer or snapshot release.
 * Only absolute coordinate maxima and a local perturbation radius survive.
 * A zero radius means the whole update needs ordinary refresh. */
export function captureRefreshPrecision(raw: WasmRawApi, data: IfcRenderData, sealed: boolean): Float32Array {
  const { geometries: table, vertexStride: stride } = data
  const meshes = new Float32Array(4 * table.count)
  for (let g = 0; g < table.count; g++) {
    const first = table.vertexOffsets[g]!, count = table.vertexCounts[g]!
    const start = table.indexOffsets[g]!, length = table.indexCounts[g]!
    // MeshPrecision's fixed scratch limits. Bound any transfer of owned data
    // before allocating space for it.
    if (!count || !length || count > 4096 || length > 6144) continue
    const vertices = data.vertexChunks[table.vertexChunkIndices[g]!]!
    const indices = data.indexChunks[table.indexChunkIndices[g]!]!
    raw.refreshPrecision(vertices.subarray(first * stride, (first + count) * stride),
      indices.subarray(start, start + length), stride, first, meshes, 4 * g, sealed)
  }
  const precision = new Float32Array(4 * data.instances.count)
  for (let i = 0; i < data.instances.count; i++) {
    const base = 4 * data.instances.geometryIndices[i]!
    for (let j = 0; j < 4; j++) precision[4 * i + j] = meshes[base + j]!
  }
  return precision
}
