/** Unique tessellated geometry, stored once and referenced by instances. */
export interface IfcGeometryTable {
  readonly count: number
  /** First vertex in the selected vertex chunk (vertices, not bytes). */
  readonly vertexOffsets: Uint32Array
  readonly vertexCounts: Uint32Array
  readonly vertexChunkIndices: Uint32Array
  /** First index in the selected index chunk (indices, not bytes). */
  readonly indexOffsets: Uint32Array
  readonly indexCounts: Uint32Array
  readonly indexChunkIndices: Uint32Array
  /** Six values per geometry: `minX,minY,minZ,maxX,maxY,maxZ`. */
  readonly bounds?: Float32Array
  readonly representationItemIDs: BigUint64Array
}

/** One placement of a unique geometry. */
export interface IfcInstanceTable {
  readonly count: number
  readonly geometryIndices: Uint32Array
  readonly materialIndices: Uint32Array
  /** Index into this result's entities table; batch indices are local to that batch. */
  readonly entityIndices: Uint32Array
  /** 16 column-major floats per instance. */
  readonly matrices: Float32Array
  readonly flags: Uint8Array
}

/** Contiguous runs of instances sharing geometry, material and render state. */
export interface IfcBatchTable {
  readonly count: number
  readonly geometryIndices: Uint32Array
  readonly materialIndices: Uint32Array
  readonly instanceOffsets: Uint32Array
  readonly instanceCounts: Uint32Array
  readonly flags: Uint8Array
}

export interface IfcMaterialTable {
  readonly count: number
  /** Four values per material: `r,g,b,a` in 0..1. */
  readonly rgba: Float32Array
  readonly nameData: Uint8Array
  /** `count + 1` entries into {@link nameData}. */
  readonly nameOffsets: Uint32Array
  name(index: number): string | undefined
}

/** Identity of every entity that render instances can point at. */
export interface IfcRenderEntityTable {
  readonly expressIDs: BigUint64Array
  readonly typeIDs: Uint16Array
}

/**
 * Renderer-neutral columnar render data.
 *
 * Every array is a borrowed view into the sealed model's linear memory. The
 * data is read-only by contract and becomes detached when the prepared model is
 * disposed.
 */
export interface IfcRenderData {
  /** 3 for positions only, 6 for interleaved position and normal data. */
  readonly vertexStride: 3 | 6
  /** `px,py,pz`, optionally followed by `nx,ny,nz`; offsets are chunk-local. */
  readonly vertexChunks: readonly Float32Array[]
  /** Indices rebased to their corresponding chunk-local vertex pool. */
  readonly indexChunks: readonly Uint32Array[]

  readonly geometries: IfcGeometryTable
  readonly instances: IfcInstanceTable
  readonly batches: IfcBatchTable
  readonly materials: IfcMaterialTable
  readonly entities: IfcRenderEntityTable

  /** Three `f64` values: the rebasing origin in the model's own CRS. */
  readonly modelOrigin: Float64Array
  /** 16 column-major `f64` values. */
  readonly worldFromModel: Float64Array
  /** Six `f32` values: `minX,minY,minZ,maxX,maxY,maxZ`. */
  readonly modelBounds: Float32Array
}
