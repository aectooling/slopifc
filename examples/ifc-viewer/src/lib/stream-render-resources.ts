import {
  BatchedMesh,
  Box3,
  BufferAttribute,
  BufferGeometry,
  Color,
  InstancedBufferAttribute,
  InstancedMesh,
  Matrix4,
  Mesh,
  MeshStandardMaterial,
  Sphere,
  SRGBColorSpace,
  StaticDrawUsage,
  Vector3,
} from 'three'
import {
  INSTANCE_FLAG_HIDDEN,
  INSTANCE_FLAG_MIRRORED,
  INSTANCE_FLAG_NO_INSTANCING,
  type IfcRenderData,
} from '@aectooling/slopifc-wasm'
import {
  createMaterial,
  createSharedStaticChunkMaterial,
  createTightGeometry,
  INSTANCE_REUSE_THRESHOLD,
  isOpaque,
  LARGE_SCENE_INSTANCE_THRESHOLD,
  MAX_BATCHED_VERTICES_16BIT,
  StaticSlotAtlas,
  ViewerRenderResources,
  type BatchedGeometryRef,
  type StaticGeometryRef,
  type StreamedBatchDelta,
  type ViewerBatchedGroup,
  type ViewerFallbackGroup,
  type ViewerInstancedGroup,
  type ViewerRenderGroup,
  type ViewerStaticChunkGroup,
} from './batched-mesh-groups'

const FALLBACK_BATCH_FLAGS = INSTANCE_FLAG_MIRRORED | INSTANCE_FLAG_NO_INSTANCING
const SPATIAL_TILE_SIZE = 750
const STATIC_TILE_TARGET_VERTICES = 60_000
const MAX_PENDING_TILE_VERTICES = 3_000_000
const MAX_PENDING_TILES = 1024
/** Quantize static chunk positions to normalized Uint16 whenever chunk span <= 2 km (<= 3 cm worst case, <= 11 mm on 750 m tiles). */
const MAX_QUANTIZED_CHUNK_SPAN = 2_000
/** Pool flushed tile accumulator backing arrays to cut temporary streaming heap churn. */
const MAX_POOLED_TILES = 16
const MAX_POOLED_TILE_FLOATS = 262_144 * 3
/** Build a proxy LOD mesh when selective building-box simplification cuts chunk indices by >= 50%. */
const LOD_MIN_CHUNK_INDICES = 3_000
const LOD_MIN_INDICES_PER_BOX_SLOT = 54
const LOD_MIN_BOX_AXIS_METERS = 1.0
const LOD_MAX_BOX_FOOTPRINT_METERS = 100
const LOD_MAX_BOX_HEIGHT_METERS = 180
/** Require actual mesh volume >= 50% of its AABB so rotated thin walls, railings, stairs, and courtyards stay exact. */
const LOD_MIN_VOLUME_FILL_RATIO = 0.50
const LOD_MAX_INDEX_RATIO = 0.50
/** Never quantize a chunk if any non-planar axis-aligned slot dimension is thinner than 4 quantization steps. */
const MIN_QUANTIZED_FEATURE_STEPS = 4
const PLANAR_AXIS_EPSILON = 1e-4
// 12 outward-CCW triangles (36 indices) for an 8-corner AABB box.
const BOX_LOD_INDICES = [
  0, 3, 2, 0, 2, 1, // -Z
  4, 5, 6, 4, 6, 7, // +Z
  0, 4, 7, 0, 7, 3, // -X
  1, 2, 6, 1, 6, 5, // +X
  0, 1, 5, 0, 5, 4, // -Y
  3, 7, 6, 3, 6, 2, // +Y
] as const

type TypedElement<A> = A extends BigUint64Array ? bigint : number

interface TypedArrayLike<T> {
  readonly length: number
  [index: number]: T
  set(array: ArrayLike<T>, offset?: number): void
  subarray(begin?: number, end?: number): this
}

interface TypedArrayCtor<A extends TypedArrayLike<TypedElement<A>>> {
  new (length: number): A
}

class GrowableTyped<A extends TypedArrayLike<TypedElement<A>>> {
  private buffer: A
  private used = 0
  private readonly Ctor: TypedArrayCtor<A>

  constructor(Ctor: TypedArrayCtor<A>, initialCapacity = 4096) {
    this.Ctor = Ctor
    this.buffer = new Ctor(initialCapacity)
  }

  get length() { return this.used }
  get capacity() { return this.buffer.length }

  /** Reuse backing array without reallocating. */
  reset() {
    this.used = 0
  }

  protected ensure(extra: number) {
    const needed = this.used + extra
    if (needed <= this.buffer.length) return
    let next = Math.max(16, this.buffer.length * 2)
    while (next < needed) next *= 2
    const grown = new this.Ctor(next)
    grown.set(this.buffer.subarray(0, this.used))
    this.buffer = grown
  }

  push(value: TypedElement<A>) {
    this.ensure(1)
    this.buffer[this.used++] = value
  }

  push4(a: TypedElement<A>, b: TypedElement<A>, c: TypedElement<A>, d: TypedElement<A>) {
    this.ensure(4)
    const i = this.used
    this.buffer[i] = a
    this.buffer[i + 1] = b
    this.buffer[i + 2] = c
    this.buffer[i + 3] = d
    this.used = i + 4
  }

  push6(a: TypedElement<A>, b: TypedElement<A>, c: TypedElement<A>, d: TypedElement<A>, e: TypedElement<A>, f: TypedElement<A>) {
    this.ensure(6)
    const i = this.used
    this.buffer[i] = a
    this.buffer[i + 1] = b
    this.buffer[i + 2] = c
    this.buffer[i + 3] = d
    this.buffer[i + 4] = e
    this.buffer[i + 5] = f
    this.used = i + 6
  }

  /** Reserve `count` contiguous elements and return the starting offset for direct typed-array writes. */
  reserveOffset(count: number): number {
    this.ensure(count)
    const start = this.used
    this.used = start + count
    return start
  }

  /** Direct access to the backing typed array (valid until the next ensure/reserve call). */
  rawBuffer(): A {
    return this.buffer
  }

  /** Detach the backing buffer without mutating previously returned trimmed arrays. */
  clear() {
    this.buffer = new this.Ctor(0)
    this.used = 0
  }

  at(index: number): TypedElement<A> | undefined {
    return index >= 0 && index < this.used ? this.buffer[index] : undefined
  }

  view(): A {
    return this.buffer.subarray(0, this.used)
  }

  subarray(start: number, end: number): A {
    return this.buffer.subarray(start, end)
  }

  toTrimmed(): A {
    if (this.used === this.buffer.length) return this.buffer
    const out = new this.Ctor(this.used)
    out.set(this.buffer.subarray(0, this.used))
    this.buffer = out
    return out
  }
}

class GrowableFloat32 extends GrowableTyped<Float32Array> {
  constructor(initialCapacity = 4096) {
    super(Float32Array, initialCapacity)
  }
}

// Keep GrowableMatrixFloat32 explicit so `used` updates cleanly without touching private fields.
class GrowableMatrixFloat32 {
  private buffer: Float32Array
  private used = 0

  constructor(initialCapacity = 4096 * 16) {
    this.buffer = new Float32Array(initialCapacity)
  }

  private ensure(extra: number) {
    const needed = this.used + extra
    if (needed <= this.buffer.length) return
    let next = this.buffer.length * 2
    while (next < needed) next *= 2
    const grown = new Float32Array(next)
    grown.set(this.buffer.subarray(0, this.used))
    this.buffer = grown
  }

  pushMatrix16(source: Float32Array, offset: number, dx: number, dy: number, dz: number): number {
    this.ensure(16)
    const i = this.used
    this.buffer.set(source.subarray(offset, offset + 16), i)
    this.buffer[i + 12] = (source[offset + 12] ?? 0) + dx
    this.buffer[i + 13] = (source[offset + 13] ?? 0) + dy
    this.buffer[i + 14] = (source[offset + 14] ?? 0) + dz
    this.used = i + 16
    return i
  }

  view(): Float32Array {
    return this.buffer.subarray(0, this.used)
  }

  subarray(start: number, end: number): Float32Array {
    return this.buffer.subarray(start, end)
  }

  toTrimmed(): Float32Array {
    if (this.used === this.buffer.length) return this.buffer
    const out = new Float32Array(this.used)
    out.set(this.buffer.subarray(0, this.used))
    this.buffer = out
    return out
  }

  clear() {
    this.buffer = new Float32Array(0)
    this.used = 0
  }
}

type PackedInstancedBatch = {
  localGeometryIndex: number
  globalGeometryIndex: number
  globalMaterialIndex: number
  globalInstanceStart: number
  instanceCount: number
}

type PackedInstanceItem = {
  localGeometryIndex: number
  globalGeometryIndex: number
  globalInstanceIndex: number
  globalMaterialIndex: number
  srcInstanceOffset: number
  spatialKey: number
  tileX: number
  tileY: number
}

type TileAccumulator = {
  key: number
  originX: number
  originY: number
  originZ: number
  positions: GrowableFloat32
  indices: GrowableTyped<Uint32Array>
  slots: GrowableFloat32
  slotInstanceIndices: number[]
  slotGeometryIndices: number[]
  slotMaterialIndices: number[]
  slotVertexStarts: number[]
  slotVertexCounts: number[]
  slotIndexStarts: number[]
  slotIndexCounts: number[]
  vertexCount: number
}

const EMPTY_U8 = new Uint8Array(0)
const EMPTY_U32 = new Uint32Array(0)
const IDENTITY_F64 = Float64Array.from([
  1, 0, 0, 0,
  0, 1, 0, 0,
  0, 0, 1, 0,
  0, 0, 0, 1,
])

/** Dispose GPU objects from a delta that could not be attached (e.g. aborted mid-stream). */
export function disposeStreamedDelta(delta: StreamedBatchDelta): void {
  const disposedAtlases = new Set<StaticSlotAtlas>()
  const ownedNewMaterials = new Set(delta.newMaterials)
  for (const group of delta.groups) {
    if (group.kind === 'static') {
      group.mesh.geometry.dispose()
      group.lodMesh?.geometry.dispose()
      if (ownedNewMaterials.has(group.material) && !disposedAtlases.has(group.slotAtlas)) {
        group.slotAtlas.dispose()
        disposedAtlases.add(group.slotAtlas)
      }
    } else if (group.kind !== 'fallback') {
      group.mesh.dispose()
    }
  }
  for (const material of delta.newMaterials) material.dispose()
  for (const geometry of delta.newFallbackGeometries.values()) geometry.dispose()
}

/**
 * Incrementally ingests streamed `IfcRenderData` batches from
 * `session.iterGeometry()`, spatially sorts items, packs them directly into
 * Uint16-friendly RTC color-batched `BatchedMesh` chunks, and releases raw
 * vertex/index chunks immediately after each batch.
 *
 * Supports both standalone mode (`addBatch` + `buildRenderData` + `finish`) and
 * live progressive streaming (`addBatch` -> `attachToNewResources` on batch 1,
 * then `addBatch` -> `resources.appendStreamedBatch(delta, builder.liveRenderDataView())`).
 */
export class StreamedRenderBuilder {
  private vertexStride: 3 | 6 = 3
  private commonOrigin: Float64Array | null = null
  private commonWorldFromModel: Float64Array | null = null
  private readonly modelBoundsBox = new Box3()

  // Deduplicated materials
  private readonly materialKeyToIndex = new Map<string, number>()
  private readonly materialRgba = new GrowableTyped(Float32Array, 256 * 4)
  private readonly materialNames: (string | undefined)[] = []

  // Deduplicated entities
  private readonly expressIdToEntityIndex = new Map<bigint, number>()
  private readonly entityExpressIDs = new GrowableTyped(BigUint64Array, 4096)
  private readonly entityTypeIDs = new GrowableTyped(Uint16Array, 4096)

  // Lightweight geometry metadata (no raw vertex/index chunks retained)
  private readonly geomVertexCounts = new GrowableTyped(Uint32Array, 4096)
  private readonly geomIndexCounts = new GrowableTyped(Uint32Array, 4096)
  private readonly geomRepresentationItemIDs = new GrowableTyped(BigUint64Array, 4096)
  private readonly geomBounds = new GrowableFloat32(4096 * 6)

  // Instance tables
  private readonly instGeometryIndices = new GrowableTyped(Uint32Array, 4096)
  private readonly instMaterialIndices = new GrowableTyped(Uint32Array, 4096)
  private readonly instEntityIndices = new GrowableTyped(Uint32Array, 4096)
  private readonly instFlags = new GrowableTyped(Uint8Array, 4096)
  private readonly instMatrices = new GrowableMatrixFloat32(4096 * 16)

  // Batch table
  private readonly batchGeometryIndices = new GrowableTyped(Uint32Array, 4096)
  private readonly batchMaterialIndices = new GrowableTyped(Uint32Array, 4096)
  private readonly batchInstanceOffsets = new GrowableTyped(Uint32Array, 4096)
  private readonly batchInstanceCounts = new GrowableTyped(Uint32Array, 4096)
  private readonly batchFlags = new GrowableTyped(Uint8Array, 4096)

  // Standalone ownership buffers (emptied once attached to live ViewerRenderResources)
  private readonly groups: ViewerRenderGroup[] = []
  private readonly fallbackItems: ViewerFallbackGroup[] = []
  private readonly fallbackGeometries: BufferGeometry[] = []
  private readonly materials = new Set<MeshStandardMaterial>()
  private readonly colorBatchedMaterials = new Set<MeshStandardMaterial>()
  private readonly materialIndexByMaterial = new Map<MeshStandardMaterial, number>()
  private readonly batchedGeometryLookup = new Map<number, BatchedGeometryRef>()
  private readonly staticGeometryLookup = new Map<number, StaticGeometryRef>()

  // 750 m spatial tile accumulators for opaque single-draw static chunks
  private readonly pendingTiles = new Map<number, TileAccumulator>()
  private readonly tilePool: TileAccumulator[] = []
  private pendingTileVertices = 0
  private readonly scratchColor = new Color()
  private staticSlotAtlas: StaticSlotAtlas | null = null
  private sharedStaticMaterial: MeshStandardMaterial | null = null

  // Material dedup maps shared across batches (remain valid even after transfer)
  private readonly transparentMaterialByIndex = new Map<number, MeshStandardMaterial>()
  private readonly fallbackMaterialByIndex = new Map<number, MeshStandardMaterial>()
  private readonly instancedOpaqueMaterialByIndex = new Map<number, MeshStandardMaterial>()

  // Reusable scratch objects for fast BatchedMesh.addGeometry() without per-geometry GC churn
  private readonly scratchGeometry = new BufferGeometry()
  private scratchIndices16 = new Uint16Array(4096)
  private scratchIndices32 = new Uint32Array(4096)
  private readonly scratchBox = new Box3()
  private readonly scratchSphere = new Sphere()
  private readonly scratchVmin = new Vector3()
  private readonly scratchVmax = new Vector3()

  private repackedByteLength = 0
  private repackMs = 0
  private totalTriangles = 0
  private batchCount = 0
  private transferredToResources = false
  private disposed = false

  get geometryCount() { return this.geomVertexCounts.length }
  get instanceCount() { return this.instGeometryIndices.length }
  get triangleCount() { return this.totalTriangles }
  get streamedBatchCount() { return this.batchCount }

  private resolveMaterialIndex(batch: IfcRenderData, localIndex: number): number {
    const offset = localIndex * 4
    const r = batch.materials.rgba[offset] ?? 1
    const g = batch.materials.rgba[offset + 1] ?? 1
    const b = batch.materials.rgba[offset + 2] ?? 1
    const a = batch.materials.rgba[offset + 3] ?? 1
    const name = batch.materials.name(localIndex)
    const key = `${r.toFixed(5)},${g.toFixed(5)},${b.toFixed(5)},${a.toFixed(5)}\u0000${name ?? ''}`
    const existing = this.materialKeyToIndex.get(key)
    if (existing !== undefined) return existing
    const globalIndex = this.materialNames.length
    this.materialKeyToIndex.set(key, globalIndex)
    this.materialNames.push(name)
    this.materialRgba.push4(r, g, b, a)
    return globalIndex
  }

  private resolveEntityIndex(batch: IfcRenderData, localEntityIndex: number): number {
    const expressID = batch.entities.expressIDs[localEntityIndex] ?? 0n
    const existing = this.expressIdToEntityIndex.get(expressID)
    if (existing !== undefined) return existing
    const globalIndex = this.entityExpressIDs.length
    this.expressIdToEntityIndex.set(expressID, globalIndex)
    this.entityExpressIDs.push(expressID)
    this.entityTypeIDs.push(batch.entities.typeIDs[localEntityIndex] ?? 0)
    return globalIndex
  }

  private materialForNonColorBatched(
    map: Map<number, MeshStandardMaterial>,
    globalMaterialIndex: number,
    newMaterials: MeshStandardMaterial[],
    newMaterialIndices: Map<MeshStandardMaterial, number>,
  ): MeshStandardMaterial {
    let material = map.get(globalMaterialIndex)
    if (material !== undefined) return material
    const offset = globalMaterialIndex * 4
    const fakeRenderData = {
      materials: {
        count: this.materialNames.length,
        rgba: Float32Array.from([
          this.materialRgba.at(offset) ?? 1,
          this.materialRgba.at(offset + 1) ?? 1,
          this.materialRgba.at(offset + 2) ?? 1,
          this.materialRgba.at(offset + 3) ?? 1,
        ]),
        name: () => this.materialNames[globalMaterialIndex],
      },
    } as unknown as IfcRenderData
    material = createMaterial(fakeRenderData, 0)
    map.set(globalMaterialIndex, material)
    newMaterials.push(material)
    newMaterialIndices.set(material, globalMaterialIndex)
    if (!this.transferredToResources) {
      this.materials.add(material)
      this.materialIndexByMaterial.set(material, globalMaterialIndex)
    }
    return material
  }

  /** Populate reusable scratch BufferGeometry for BatchedMesh.addGeometry() without per-geometry allocations. */
  private fillScratchGeometry(batch: IfcRenderData, localGeomIndex: number, useUint16: boolean): BufferGeometry {
    const vertexOffset = batch.geometries.vertexOffsets[localGeomIndex] ?? 0
    const vertexCount = batch.geometries.vertexCounts[localGeomIndex] ?? 0
    const vertexChunkIndex = batch.geometries.vertexChunkIndices[localGeomIndex] ?? 0
    const vertexChunk = batch.vertexChunks[vertexChunkIndex]
    const indexOffset = batch.geometries.indexOffsets[localGeomIndex] ?? 0
    const indexCount = batch.geometries.indexCounts[localGeomIndex] ?? 0
    const indexChunkIndex = batch.geometries.indexChunkIndices[localGeomIndex] ?? 0
    const indexChunk = batch.indexChunks[indexChunkIndex]

    const geometry = this.scratchGeometry
    if (vertexChunk === undefined || indexChunk === undefined || vertexCount === 0 || indexCount === 0) {
      geometry.setAttribute('position', new BufferAttribute(new Float32Array(0), 3))
      geometry.setIndex(new BufferAttribute(new Uint16Array(0), 1))
      geometry.boundingBox = null
      geometry.boundingSphere = null
      return geometry
    }

    const packedPositions = batch.vertexStride === 3
      && vertexOffset >= 0 && (vertexOffset + vertexCount) * 3 <= vertexChunk.length
    const positions = packedPositions
      ? vertexChunk.subarray(vertexOffset * 3, (vertexOffset + vertexCount) * 3)
      : new Float32Array(vertexCount * 3)
    if (!packedPositions) {
      for (let v = 0; v < vertexCount; v++) {
        const src = (vertexOffset + v) * batch.vertexStride
        const dst = v * 3
        positions[dst] = vertexChunk[src] ?? 0
        positions[dst + 1] = vertexChunk[src + 1] ?? 0
        positions[dst + 2] = vertexChunk[src + 2] ?? 0
      }
    }
    geometry.setAttribute('position', new BufferAttribute(positions, 3))

    if (useUint16) {
      if (this.scratchIndices16.length < indexCount) {
        let cap = this.scratchIndices16.length * 2
        while (cap < indexCount) cap *= 2
        this.scratchIndices16 = new Uint16Array(cap)
      }
      const indices = this.scratchIndices16.subarray(0, indexCount)
      for (let i = 0; i < indexCount; i++) {
        const srcIndex = indexChunk[indexOffset + i] ?? vertexOffset
        indices[i] = srcIndex - vertexOffset
      }
      geometry.setIndex(new BufferAttribute(indices, 1))
    } else {
      if (this.scratchIndices32.length < indexCount) {
        let cap = this.scratchIndices32.length * 2
        while (cap < indexCount) cap *= 2
        this.scratchIndices32 = new Uint32Array(cap)
      }
      const indices = this.scratchIndices32.subarray(0, indexCount)
      for (let i = 0; i < indexCount; i++) {
        const srcIndex = indexChunk[indexOffset + i] ?? vertexOffset
        indices[i] = srcIndex - vertexOffset
      }
      geometry.setIndex(new BufferAttribute(indices, 1))
    }

    const bounds = batch.geometries.bounds
    if (bounds !== undefined) {
      const bo = localGeomIndex * 6
      this.scratchBox.set(
        this.scratchVmin.set(bounds[bo] ?? 0, bounds[bo + 1] ?? 0, bounds[bo + 2] ?? 0),
        this.scratchVmax.set(bounds[bo + 3] ?? 0, bounds[bo + 4] ?? 0, bounds[bo + 5] ?? 0),
      )
      geometry.boundingBox = this.scratchBox
      geometry.boundingSphere = this.scratchBox.getBoundingSphere(this.scratchSphere)
    } else {
      geometry.boundingBox = null
      geometry.boundingSphere = null
    }
    return geometry
  }

  /**
   * Ingest one streamed batch, pack its vertices/indices into spatially
   * clustered RTC BatchedMesh chunks, and leave no retained references to the
   * batch's raw vertex/index chunks.
   */
  addBatch(batch: IfcRenderData): StreamedBatchDelta {
    if (this.disposed) throw new Error('StreamedRenderBuilder has been disposed')
    const instanceStart = this.instGeometryIndices.length
    const deltaGroups: ViewerRenderGroup[] = []
    const deltaFallbackItems: ViewerFallbackGroup[] = []
    const newMaterials: MeshStandardMaterial[] = []
    const newColorBatchedMaterials: MeshStandardMaterial[] = []
    const newMaterialIndices = new Map<MeshStandardMaterial, number>()
    const newBatchedGeometryLookup = new Map<number, BatchedGeometryRef>()
    const newStaticGeometryLookup = new Map<number, StaticGeometryRef>()
    const newFallbackGeometries = new Map<number, BufferGeometry>()

    if (batch.instances.count === 0) {
      return {
        groups: deltaGroups,
        fallbackItems: deltaFallbackItems,
        newMaterials,
        newColorBatchedMaterials,
        newMaterialIndices,
        newBatchedGeometryLookup,
        newStaticGeometryLookup,
        newFallbackGeometries,
        instanceStart,
        instanceCount: 0,
        triangleCount: 0,
        repackedByteLength: 0,
        repackMs: 0,
      }
    }
    this.batchCount++

    if (this.commonOrigin === null) {
      this.vertexStride = batch.vertexStride
      this.commonOrigin = Float64Array.from(batch.modelOrigin)
      this.commonWorldFromModel = Float64Array.from(batch.worldFromModel)
    }

    // Float64 RTC shift from commonOrigin to this batch's local origin.
    const dx = (batch.modelOrigin[0] ?? 0) - (this.commonOrigin[0] ?? 0)
    const dy = (batch.modelOrigin[1] ?? 0) - (this.commonOrigin[1] ?? 0)
    const dz = (batch.modelOrigin[2] ?? 0) - (this.commonOrigin[2] ?? 0)
    const hasBatchOffset = dx !== 0 || dy !== 0 || dz !== 0
    const batchOffset: readonly [number, number, number] | undefined = hasBatchOffset ? [dx, dy, dz] : undefined

    const localToGlobalMaterial = new Uint32Array(batch.materials.count)
    for (let m = 0; m < batch.materials.count; m++) {
      localToGlobalMaterial[m] = this.resolveMaterialIndex(batch, m)
    }

    const localToGlobalGeometry = new Map<number, number>()
    const resolveGeometry = (localGeomIndex: number): number => {
      const existing = localToGlobalGeometry.get(localGeomIndex)
      if (existing !== undefined) return existing
      const globalGeomIndex = this.geomVertexCounts.length
      localToGlobalGeometry.set(localGeomIndex, globalGeomIndex)
      this.geomVertexCounts.push(batch.geometries.vertexCounts[localGeomIndex] ?? 0)
      this.geomIndexCounts.push(batch.geometries.indexCounts[localGeomIndex] ?? 0)
      this.geomRepresentationItemIDs.push(batch.geometries.representationItemIDs[localGeomIndex] ?? 0n)
      const bounds = batch.geometries.bounds
      if (bounds !== undefined) {
        const bo = localGeomIndex * 6
        this.geomBounds.push6(
          bounds[bo] ?? 0,
          bounds[bo + 1] ?? 0,
          bounds[bo + 2] ?? 0,
          bounds[bo + 3] ?? 0,
          bounds[bo + 4] ?? 0,
          bounds[bo + 5] ?? 0,
        )
      } else {
        this.geomBounds.push6(0, 0, 0, 0, 0, 0)
      }
      return globalGeomIndex
    }

    const opaqueItems: PackedInstanceItem[] = []
    const instancedOpaqueBatches: PackedInstancedBatch[] = []
    const transparentByMaterial = new Map<number, PackedInstanceItem[]>()
    const fallbackItems: PackedInstanceItem[] = []
    const scratchBox = new Box3()
    const scratchMatrix = new Matrix4()
    const scratchCenter = new Vector3()
    const vmin = new Vector3()
    const vmax = new Vector3()
    let deltaTriangles = 0

    for (let b = 0; b < batch.batches.count; b++) {
      const flags = batch.batches.flags[b] ?? 0
      if ((flags & INSTANCE_FLAG_HIDDEN) !== 0) continue
      const localGeomIndex = batch.batches.geometryIndices[b] ?? 0
      const localMatIndex = batch.batches.materialIndices[b] ?? 0
      const instOffset = batch.batches.instanceOffsets[b] ?? 0
      const instCount = batch.batches.instanceCounts[b] ?? 0
      if (instCount <= 0) continue

      const globalGeomIndex = resolveGeometry(localGeomIndex)
      const globalMatIndex = localToGlobalMaterial[localMatIndex] ?? 0
      const globalInstStart = this.instGeometryIndices.length
      const triCount = Math.floor((batch.geometries.indexCounts[localGeomIndex] ?? 0) / 3)
      const isFallback = (flags & FALLBACK_BATCH_FLAGS) !== 0
      const alpha = this.materialRgba.at(globalMatIndex * 4 + 3) ?? 1
      const opaque = isOpaque(alpha)
      const keepInstanced = !isFallback && opaque && instCount >= INSTANCE_REUSE_THRESHOLD

      for (let local = 0; local < instCount; local++) {
        const srcInst = instOffset + local
        const srcMatOffset = srcInst * 16
        const localEntityIndex = batch.instances.entityIndices[srcInst] ?? 0
        const globalEntityIndex = this.resolveEntityIndex(batch, localEntityIndex)
        const globalInstIndex = this.instGeometryIndices.length
        const matrixOffset = this.instMatrices.pushMatrix16(batch.instances.matrices, srcMatOffset, dx, dy, dz)

        this.instGeometryIndices.push(globalGeomIndex)
        this.instMaterialIndices.push(globalMatIndex)
        this.instEntityIndices.push(globalEntityIndex)
        this.instFlags.push(batch.instances.flags[srcInst] ?? 0)
        deltaTriangles += triCount

        let cx = (batch.instances.matrices[srcMatOffset + 12] ?? 0) + dx
        let cy = (batch.instances.matrices[srcMatOffset + 13] ?? 0) + dy
        if (batch.geometries.bounds !== undefined) {
          const bo = localGeomIndex * 6
          const minX = batch.geometries.bounds[bo] ?? 0
          const minY = batch.geometries.bounds[bo + 1] ?? 0
          const minZ = batch.geometries.bounds[bo + 2] ?? 0
          const maxX = batch.geometries.bounds[bo + 3] ?? 0
          const maxY = batch.geometries.bounds[bo + 4] ?? 0
          const maxZ = batch.geometries.bounds[bo + 5] ?? 0
          scratchBox.set(vmin.set(minX, minY, minZ), vmax.set(maxX, maxY, maxZ))
          scratchMatrix.fromArray(this.instMatrices.subarray(matrixOffset, matrixOffset + 16))
          scratchBox.applyMatrix4(scratchMatrix)
          this.modelBoundsBox.union(scratchBox)
          scratchBox.getCenter(scratchCenter)
          cx = scratchCenter.x
          cy = scratchCenter.y
        }
        if (keepInstanced) continue

        const tileX = Math.floor(cx / SPATIAL_TILE_SIZE)
        const tileY = Math.floor(cy / SPATIAL_TILE_SIZE)
        const spatialKey = ((tileX + 32768) * 65536) + ((tileY + 32768) & 0xffff)

        const item: PackedInstanceItem = {
          localGeometryIndex: localGeomIndex,
          globalGeometryIndex: globalGeomIndex,
          globalInstanceIndex: globalInstIndex,
          globalMaterialIndex: globalMatIndex,
          srcInstanceOffset: srcMatOffset,
          spatialKey,
          tileX,
          tileY,
        }
        if (isFallback) {
          fallbackItems.push(item)
        } else if (opaque) {
          opaqueItems.push(item)
        } else {
          let list = transparentByMaterial.get(globalMatIndex)
          if (list === undefined) {
            list = []
            transparentByMaterial.set(globalMatIndex, list)
          }
          list.push(item)
        }
      }

      if (keepInstanced) {
        instancedOpaqueBatches.push({
          localGeometryIndex: localGeomIndex,
          globalGeometryIndex: globalGeomIndex,
          globalMaterialIndex: globalMatIndex,
          globalInstanceStart: globalInstStart,
          instanceCount: instCount,
        })
      }

      this.batchGeometryIndices.push(globalGeomIndex)
      this.batchMaterialIndices.push(globalMatIndex)
      this.batchInstanceOffsets.push(globalInstStart)
      this.batchInstanceCounts.push(instCount)
      this.batchFlags.push(flags)
    }

    this.totalTriangles += deltaTriangles
    const repackStarted = performance.now()
    let deltaRepackedBytes = 0
    try {
      if (opaqueItems.length > 0) {
        // Bucket opaque items into 750 m spatial tiles and pack each tile into a
        // single-draw StaticChunk Mesh sharing one material & global slot atlas.
        deltaRepackedBytes += this.accumulateOpaqueStaticTiles(
          batch,
          opaqueItems,
          dx,
          dy,
          dz,
          this.batchCount === 1,
          deltaGroups,
          newMaterials,
          newColorBatchedMaterials,
          newStaticGeometryLookup,
        )
      }
      if (instancedOpaqueBatches.length > 0) {
        this.packInstancedOpaqueBatches(
          batch,
          instancedOpaqueBatches,
          deltaGroups,
          newMaterials,
          newMaterialIndices,
          newFallbackGeometries,
        )
      }
      for (const [globalMatIndex, items] of transparentByMaterial) {
        items.sort((a, b) => a.spatialKey - b.spatialKey)
        const material = this.materialForNonColorBatched(
          this.transparentMaterialByIndex,
          globalMatIndex,
          newMaterials,
          newMaterialIndices,
        )
        deltaRepackedBytes += this.packItemsIntoBatchedMeshes(
          batch,
          items,
          material,
          false,
          batchOffset,
          deltaGroups,
          newBatchedGeometryLookup,
        )
      }
      if (fallbackItems.length > 0) {
        this.packFallbackItems(
          batch,
          fallbackItems,
          dx,
          dy,
          dz,
          deltaGroups,
          deltaFallbackItems,
          newMaterials,
          newMaterialIndices,
          newFallbackGeometries,
        )
      }
    } catch (error) {
      disposeStreamedDelta({
        groups: deltaGroups,
        fallbackItems: deltaFallbackItems,
        newMaterials,
        newColorBatchedMaterials,
        newMaterialIndices,
        newBatchedGeometryLookup,
        newStaticGeometryLookup,
        newFallbackGeometries,
        instanceStart,
        instanceCount: 0,
        triangleCount: 0,
        repackedByteLength: 0,
        repackMs: 0,
      })
      throw error
    }

    const deltaRepackMs = performance.now() - repackStarted
    this.repackedByteLength += deltaRepackedBytes
    this.repackMs += deltaRepackMs

    if (!this.transferredToResources) {
      for (const g of deltaGroups) this.groups.push(g)
      for (const f of deltaFallbackItems) this.fallbackItems.push(f)
      for (const [gi, ref] of newBatchedGeometryLookup) this.batchedGeometryLookup.set(gi, ref)
      for (const [gi, ref] of newStaticGeometryLookup) this.staticGeometryLookup.set(gi, ref)
      for (const [gi, geom] of newFallbackGeometries) this.fallbackGeometries[gi] = geom
    }

    return {
      groups: deltaGroups,
      fallbackItems: deltaFallbackItems,
      newMaterials,
      newColorBatchedMaterials,
      newMaterialIndices,
      newBatchedGeometryLookup,
      newStaticGeometryLookup,
      newFallbackGeometries,
      instanceStart,
      instanceCount: this.instGeometryIndices.length - instanceStart,
      triangleCount: deltaTriangles,
      repackedByteLength: deltaRepackedBytes,
      repackMs: deltaRepackMs,
    }
  }

  private getOrCreateTile(tileKey: number, tileX: number, tileY: number): TileAccumulator {
    let acc = this.pendingTiles.get(tileKey)
    if (acc === undefined) {
      const recycled = this.tilePool.pop()
      if (recycled !== undefined) {
        recycled.key = tileKey
        recycled.originX = tileX * SPATIAL_TILE_SIZE
        recycled.originY = tileY * SPATIAL_TILE_SIZE
        recycled.originZ = 0
        recycled.vertexCount = 0
        acc = recycled
      } else {
        acc = {
          key: tileKey,
          originX: tileX * SPATIAL_TILE_SIZE,
          originY: tileY * SPATIAL_TILE_SIZE,
          originZ: 0,
          // Start sparse tiles small (~5 KiB) so wide geographic coordinates never balloon pending RAM.
          positions: new GrowableFloat32(128 * 3),
          indices: new GrowableTyped(Uint32Array, 256 * 3),
          slots: new GrowableFloat32(128),
          slotInstanceIndices: [],
          slotGeometryIndices: [],
          slotMaterialIndices: [],
          slotVertexStarts: [],
          slotVertexCounts: [],
          slotIndexStarts: [],
          slotIndexCounts: [],
          vertexCount: 0,
        }
      }
      this.pendingTiles.set(tileKey, acc)
    }
    return acc
  }

  private ensureSharedStaticMaterial(
    newMaterials: MeshStandardMaterial[],
    newColorBatchedMaterials: MeshStandardMaterial[],
  ): { material: MeshStandardMaterial; atlas: StaticSlotAtlas } {
    if (this.staticSlotAtlas === null || this.sharedStaticMaterial === null) {
      this.staticSlotAtlas = new StaticSlotAtlas()
      this.sharedStaticMaterial = createSharedStaticChunkMaterial(this.staticSlotAtlas)
      newMaterials.push(this.sharedStaticMaterial)
      newColorBatchedMaterials.push(this.sharedStaticMaterial)
      if (!this.transferredToResources) {
        this.materials.add(this.sharedStaticMaterial)
        this.colorBatchedMaterials.add(this.sharedStaticMaterial)
      }
    }
    return { material: this.sharedStaticMaterial, atlas: this.staticSlotAtlas }
  }

  private flushTileAccumulator(
    acc: TileAccumulator,
    outGroups: ViewerRenderGroup[],
    newMaterials: MeshStandardMaterial[],
    newColorBatchedMaterials: MeshStandardMaterial[],
    newStaticGeometryLookup: Map<number, StaticGeometryRef>,
  ): number {
    this.pendingTiles.delete(acc.key)
    this.pendingTileVertices = Math.max(0, this.pendingTileVertices - acc.vertexCount)
    if (acc.vertexCount === 0 || acc.slotInstanceIndices.length === 0) return 0

    const { material, atlas } = this.ensureSharedStaticMaterial(newMaterials, newColorBatchedMaterials)
    const slotCount = acc.slotInstanceIndices.length
    const slotBase = atlas.allocate(slotCount)
    const vCount = acc.vertexCount
    const rawPositions = acc.positions.view()
    const rawIndices = acc.indices.view()
    const rawSlots = acc.slots.view()
    const indexCount = rawIndices.length

    // Single pass: compute chunk tight AABB and per-slot tight AABBs (used for thin-feature quantization guard & selective proxy LOD).
    const candidateLod = slotCount > 0 && indexCount >= LOD_MIN_CHUNK_INDICES
    const slotBounds = slotCount > 0 ? new Float32Array(slotCount * 6) : null
    const slotBoxify = candidateLod ? new Uint8Array(slotCount) : null
    let minX = Infinity, minY = Infinity, minZ = Infinity
    let maxX = -Infinity, maxY = -Infinity, maxZ = -Infinity
    let lodVertCount = 0
    let lodIndexCount = 0
    let boxifiedCount = 0
    let maxBoxifiedSpan = 0

    if (slotBounds !== null) {
      for (let s = 0; s < slotCount; s++) {
        let sMinX = Infinity, sMinY = Infinity, sMinZ = Infinity
        let sMaxX = -Infinity, sMaxY = -Infinity, sMaxZ = -Infinity
        const sVertCount = acc.slotVertexCounts[s]!
        const sIdxCount = acc.slotIndexCounts[s]!
        const vStart = acc.slotVertexStarts[s]! * 3
        const vEnd = vStart + sVertCount * 3
        for (let i = vStart; i < vEnd; i += 3) {
          const x = rawPositions[i]!
          const y = rawPositions[i + 1]!
          const z = rawPositions[i + 2]!
          if (x < sMinX) sMinX = x
          if (x > sMaxX) sMaxX = x
          if (y < sMinY) sMinY = y
          if (y > sMaxY) sMaxY = y
          if (z < sMinZ) sMinZ = z
          if (z > sMaxZ) sMaxZ = z
        }
        const bo = s * 6
        slotBounds[bo] = sMinX
        slotBounds[bo + 1] = sMinY
        slotBounds[bo + 2] = sMinZ
        slotBounds[bo + 3] = sMaxX
        slotBounds[bo + 4] = sMaxY
        slotBounds[bo + 5] = sMaxZ
        if (sMinX < minX) minX = sMinX
        if (sMaxX > maxX) maxX = sMaxX
        if (sMinY < minY) minY = sMinY
        if (sMaxY > maxY) maxY = sMaxY
        if (sMinZ < minZ) minZ = sMinZ
        if (sMaxZ > maxZ) maxZ = sMaxZ

        if (slotBoxify !== null) {
          const dx = sMaxX - sMinX
          const dy = sMaxY - sMinY
          const dz = sMaxZ - sMinZ
          // Only boxify compact volumetric buildings (never flat roads/parks/shorelines, bridges,
          // >180 m supertalls, or thin rotated walls / stairs / courtyards with <50% AABB volume fill).
          // Tile-local coordinates are Z-up (dx/dy = footprint, dz = height).
          let canBoxify = sVertCount > 8
            && sIdxCount > LOD_MIN_INDICES_PER_BOX_SLOT
            && dx >= LOD_MIN_BOX_AXIS_METERS && dy >= LOD_MIN_BOX_AXIS_METERS && dz >= LOD_MIN_BOX_AXIS_METERS
            && dx <= LOD_MAX_BOX_FOOTPRINT_METERS && dy <= LOD_MAX_BOX_FOOTPRINT_METERS && dz <= LOD_MAX_BOX_HEIGHT_METERS
          if (canBoxify) {
            const boxVol = dx * dy * dz
            const iStart = acc.slotIndexStarts[s]!
            const iEnd = iStart + sIdxCount
            let signedVol6 = 0
            // Compute signed volume relative to (sMinX, sMinY, sMinZ) so open-bottom buildings on z=sMinZ are exact.
            for (let i = iStart; i < iEnd; i += 3) {
              const ia = rawIndices[i]! * 3
              const ib = rawIndices[i + 1]! * 3
              const ic = rawIndices[i + 2]! * 3
              const ax = rawPositions[ia]! - sMinX, ay = rawPositions[ia + 1]! - sMinY, az = rawPositions[ia + 2]! - sMinZ
              const bx = rawPositions[ib]! - sMinX, by = rawPositions[ib + 1]! - sMinY, bz = rawPositions[ib + 2]! - sMinZ
              const cx = rawPositions[ic]! - sMinX, cy = rawPositions[ic + 1]! - sMinY, cz = rawPositions[ic + 2]! - sMinZ
              signedVol6 += ax * (by * cz - bz * cy) + ay * (bz * cx - bx * cz) + az * (bx * cy - by * cx)
            }
            if (Math.abs(signedVol6) < boxVol * 6 * LOD_MIN_VOLUME_FILL_RATIO) {
              canBoxify = false
            }
          }
          if (canBoxify) {
            slotBoxify[s] = 1
            lodVertCount += 8
            lodIndexCount += 36
            boxifiedCount++
            const span = Math.max(dx, dy, dz)
            if (span > maxBoxifiedSpan) maxBoxifiedSpan = span
          } else {
            lodVertCount += sVertCount
            lodIndexCount += sIdxCount
          }
        }
      }
    }

    const buildLod = slotBounds !== null
      && slotBoxify !== null
      && boxifiedCount > 0
      && lodVertCount <= MAX_BATCHED_VERTICES_16BIT
      && lodIndexCount <= indexCount * LOD_MAX_INDEX_RATIO

    const spanX = maxX - minX
    const spanY = maxY - minY
    const spanZ = maxZ - minZ
    const maxSpan = Math.max(spanX, spanY, spanZ)
    let useQuantized = Number.isFinite(minX + maxX + minY + maxY + minZ + maxZ)
      && maxSpan <= MAX_QUANTIZED_CHUNK_SPAN
    if (useQuantized && slotBounds !== null) {
      const minThickX = (spanX / 65535) * MIN_QUANTIZED_FEATURE_STEPS
      const minThickY = (spanY / 65535) * MIN_QUANTIZED_FEATURE_STEPS
      const minThickZ = (spanZ / 65535) * MIN_QUANTIZED_FEATURE_STEPS
      for (let s = 0; s < slotCount; s++) {
        const bo = s * 6
        const dx = slotBounds[bo + 3]! - slotBounds[bo]!
        const dy = slotBounds[bo + 4]! - slotBounds[bo + 1]!
        const dz = slotBounds[bo + 5]! - slotBounds[bo + 2]!
        if (
          (dx > PLANAR_AXIS_EPSILON && dx < minThickX)
          || (dy > PLANAR_AXIS_EPSILON && dy < minThickY)
          || (dz > PLANAR_AXIS_EPSILON && dz < minThickZ)
        ) {
          useQuantized = false
          break
        }
      }
    }

    const sx = spanX > 1e-6 ? spanX : 1
    const sy = spanY > 1e-6 ? spanY : 1
    const sz = spanZ > 1e-6 ? spanZ : 1
    const invX = spanX > 1e-6 ? 65535 / spanX : 0
    const invY = spanY > 1e-6 ? 65535 / spanY : 0
    const invZ = spanZ > 1e-6 ? 65535 / spanZ : 0

    let positionBytes: number
    const geometry = new BufferGeometry()
    let quantOrigin: readonly [number, number, number] | undefined
    let quantScale: readonly [number, number, number] | undefined
    let quantHalfStep: readonly [number, number, number] | undefined
    if (useQuantized) {
      const qPositions = new Uint16Array(vCount * 3)
      for (let i = 0; i < rawPositions.length; i += 3) {
        const qx = ((rawPositions[i]! - minX) * invX + 0.5) | 0
        const qy = ((rawPositions[i + 1]! - minY) * invY + 0.5) | 0
        const qz = ((rawPositions[i + 2]! - minZ) * invZ + 0.5) | 0
        qPositions[i] = qx < 0 ? 0 : qx > 65535 ? 65535 : qx
        qPositions[i + 1] = qy < 0 ? 0 : qy > 65535 ? 65535 : qy
        qPositions[i + 2] = qz < 0 ? 0 : qz > 65535 ? 65535 : qz
      }
      geometry.setAttribute('position', new BufferAttribute(qPositions, 3, true))
      geometry.boundingBox = new Box3(
        new Vector3(0, 0, 0),
        new Vector3(spanX > 1e-6 ? 1 : 0, spanY > 1e-6 ? 1 : 0, spanZ > 1e-6 ? 1 : 0),
      )
      geometry.boundingSphere = geometry.boundingBox.getBoundingSphere(new Sphere())
      quantOrigin = [minX, minY, minZ]
      quantScale = [sx, sy, sz]
      quantHalfStep = [
        spanX > 1e-6 ? (sx * 0.5) / 65535 : 0,
        spanY > 1e-6 ? (sy * 0.5) / 65535 : 0,
        spanZ > 1e-6 ? (sz * 0.5) / 65535 : 0,
      ]
      positionBytes = qPositions.byteLength
    } else {
      const fPositions = new Float32Array(rawPositions.length)
      fPositions.set(rawPositions)
      geometry.setAttribute('position', new BufferAttribute(fPositions, 3))
      geometry.boundingBox = new Box3(new Vector3(minX, minY, minZ), new Vector3(maxX, maxY, maxZ))
      geometry.boundingSphere = geometry.boundingBox.getBoundingSphere(new Sphere())
      positionBytes = fPositions.byteLength
    }

    const useUint16 = vCount <= MAX_BATCHED_VERTICES_16BIT
    const indices = useUint16 ? Uint16Array.from(rawIndices) : Uint32Array.from(rawIndices)
    const slots = new Float32Array(vCount)
    if (slotBase === 0) {
      slots.set(rawSlots)
    } else {
      for (let i = 0; i < vCount; i++) slots[i] = rawSlots[i]! + slotBase
    }

    geometry.setAttribute('aSlot', new BufferAttribute(slots, 1, false))
    geometry.setIndex(new BufferAttribute(indices, 1))

    // Optional selective proxy LOD geometry: compact volumetric buildings (1..100 m footprint, <=180 m height,
    // >18 tris, >=50% volume fill) become 12-tri AABB boxes while terrain/roads/shorelines/parks/rotated walls/supertalls keep exact triangles.
    let lodMesh: Mesh | undefined
    let lodBytes = 0
    // Use the MAXIMUM boxified span so no simplified building in the chunk ever exceeds the 5 px threshold.
    const lodRepresentativeSize = buildLod && boxifiedCount > 0
      ? Math.max(1, maxBoxifiedSpan)
      : 0
    if (buildLod && slotBounds !== null && slotBoxify !== null) {
      const lodIndices = new Uint16Array(lodIndexCount)
      const lodSlots = new Float32Array(lodVertCount)
      const lodGeometry = new BufferGeometry()
      const srcQPos = useQuantized ? (geometry.getAttribute('position').array as Uint16Array) : null
      let vCursor = 0
      let iCursor = 0
      if (useQuantized && srcQPos !== null) {
        const lodPos = new Uint16Array(lodVertCount * 3)
        for (let s = 0; s < slotCount; s++) {
          const globalSlot = slotBase + s
          if (slotBoxify[s] === 1) {
            const bo = s * 6
            const qx0 = Math.max(0, Math.min(65535, ((slotBounds[bo]! - minX) * invX + 0.5) | 0))
            const qy0 = Math.max(0, Math.min(65535, ((slotBounds[bo + 1]! - minY) * invY + 0.5) | 0))
            const qz0 = Math.max(0, Math.min(65535, ((slotBounds[bo + 2]! - minZ) * invZ + 0.5) | 0))
            const qx1 = Math.max(0, Math.min(65535, ((slotBounds[bo + 3]! - minX) * invX + 0.5) | 0))
            const qy1 = Math.max(0, Math.min(65535, ((slotBounds[bo + 4]! - minY) * invY + 0.5) | 0))
            const qz1 = Math.max(0, Math.min(65535, ((slotBounds[bo + 5]! - minZ) * invZ + 0.5) | 0))
            const p = vCursor * 3
            lodPos[p] = qx0; lodPos[p + 1] = qy0; lodPos[p + 2] = qz0
            lodPos[p + 3] = qx1; lodPos[p + 4] = qy0; lodPos[p + 5] = qz0
            lodPos[p + 6] = qx1; lodPos[p + 7] = qy1; lodPos[p + 8] = qz0
            lodPos[p + 9] = qx0; lodPos[p + 10] = qy1; lodPos[p + 11] = qz0
            lodPos[p + 12] = qx0; lodPos[p + 13] = qy0; lodPos[p + 14] = qz1
            lodPos[p + 15] = qx1; lodPos[p + 16] = qy0; lodPos[p + 17] = qz1
            lodPos[p + 18] = qx1; lodPos[p + 19] = qy1; lodPos[p + 20] = qz1
            lodPos[p + 21] = qx0; lodPos[p + 22] = qy1; lodPos[p + 23] = qz1
            lodSlots.fill(globalSlot, vCursor, vCursor + 8)
            for (let k = 0; k < 36; k++) lodIndices[iCursor + k] = vCursor + BOX_LOD_INDICES[k]!
            vCursor += 8
            iCursor += 36
          } else {
            const sVStart = acc.slotVertexStarts[s]!
            const sVCount = acc.slotVertexCounts[s]!
            const sIStart = acc.slotIndexStarts[s]!
            const sICount = acc.slotIndexCounts[s]!
            lodPos.set(srcQPos.subarray(sVStart * 3, (sVStart + sVCount) * 3), vCursor * 3)
            lodSlots.fill(globalSlot, vCursor, vCursor + sVCount)
            const vDelta = vCursor - sVStart
            for (let k = 0; k < sICount; k++) lodIndices[iCursor + k] = rawIndices[sIStart + k]! + vDelta
            vCursor += sVCount
            iCursor += sICount
          }
        }
        lodGeometry.setAttribute('position', new BufferAttribute(lodPos, 3, true))
        lodBytes += lodPos.byteLength
      } else {
        const lodPos = new Float32Array(lodVertCount * 3)
        for (let s = 0; s < slotCount; s++) {
          const globalSlot = slotBase + s
          if (slotBoxify[s] === 1) {
            const bo = s * 6
            const x0 = slotBounds[bo]!, y0 = slotBounds[bo + 1]!, z0 = slotBounds[bo + 2]!
            const x1 = slotBounds[bo + 3]!, y1 = slotBounds[bo + 4]!, z1 = slotBounds[bo + 5]!
            const p = vCursor * 3
            lodPos[p] = x0; lodPos[p + 1] = y0; lodPos[p + 2] = z0
            lodPos[p + 3] = x1; lodPos[p + 4] = y0; lodPos[p + 5] = z0
            lodPos[p + 6] = x1; lodPos[p + 7] = y1; lodPos[p + 8] = z0
            lodPos[p + 9] = x0; lodPos[p + 10] = y1; lodPos[p + 11] = z0
            lodPos[p + 12] = x0; lodPos[p + 13] = y0; lodPos[p + 14] = z1
            lodPos[p + 15] = x1; lodPos[p + 16] = y0; lodPos[p + 17] = z1
            lodPos[p + 18] = x1; lodPos[p + 19] = y1; lodPos[p + 20] = z1
            lodPos[p + 21] = x0; lodPos[p + 22] = y1; lodPos[p + 23] = z1
            lodSlots.fill(globalSlot, vCursor, vCursor + 8)
            for (let k = 0; k < 36; k++) lodIndices[iCursor + k] = vCursor + BOX_LOD_INDICES[k]!
            vCursor += 8
            iCursor += 36
          } else {
            const sVStart = acc.slotVertexStarts[s]!
            const sVCount = acc.slotVertexCounts[s]!
            const sIStart = acc.slotIndexStarts[s]!
            const sICount = acc.slotIndexCounts[s]!
            lodPos.set(rawPositions.subarray(sVStart * 3, (sVStart + sVCount) * 3), vCursor * 3)
            lodSlots.fill(globalSlot, vCursor, vCursor + sVCount)
            const vDelta = vCursor - sVStart
            for (let k = 0; k < sICount; k++) lodIndices[iCursor + k] = rawIndices[sIStart + k]! + vDelta
            vCursor += sVCount
            iCursor += sICount
          }
        }
        lodGeometry.setAttribute('position', new BufferAttribute(lodPos, 3))
        lodBytes += lodPos.byteLength
      }
      lodGeometry.setAttribute('aSlot', new BufferAttribute(lodSlots, 1, false))
      lodGeometry.setIndex(new BufferAttribute(lodIndices, 1))
      lodGeometry.boundingBox = geometry.boundingBox.clone()
      lodGeometry.boundingSphere = geometry.boundingSphere.clone()
      lodBytes += lodSlots.byteLength + lodIndices.byteLength
      lodMesh = new Mesh(lodGeometry, material)
      lodMesh.matrixAutoUpdate = false
      lodMesh.frustumCulled = true
      lodMesh.visible = false
      lodMesh.raycast = () => {}
    }

    const color = this.scratchColor
    for (let s = 0; s < slotCount; s++) {
      const mo = acc.slotMaterialIndices[s]! * 4
      color.setRGB(
        this.materialRgba.at(mo) ?? 1,
        this.materialRgba.at(mo + 1) ?? 1,
        this.materialRgba.at(mo + 2) ?? 1,
        SRGBColorSpace,
      )
      atlas.writeSlot(slotBase + s, color.r, color.g, color.b, 1)
    }

    const mesh = new Mesh(geometry, material)
    const batchOffset: readonly [number, number, number] | undefined =
      acc.originX !== 0 || acc.originY !== 0 || acc.originZ !== 0
        ? [acc.originX, acc.originY, acc.originZ]
        : undefined
    if (useQuantized) {
      mesh.matrix.makeScale(sx, sy, sz)
      mesh.matrix.setPosition(acc.originX + minX, acc.originY + minY, acc.originZ + minZ)
    } else if (batchOffset !== undefined) {
      mesh.matrix.makeTranslation(batchOffset[0], batchOffset[1], batchOffset[2])
    }
    mesh.matrixAutoUpdate = false
    mesh.matrixWorldNeedsUpdate = true
    mesh.frustumCulled = true
    if (lodMesh !== undefined) {
      lodMesh.matrix.copy(mesh.matrix)
      lodMesh.matrixWorldNeedsUpdate = true
    }

    const slotInstanceIndices = acc.slotInstanceIndices
    const slotGeometryIndices = acc.slotGeometryIndices
    const slotVertexStarts = Uint32Array.from(acc.slotVertexStarts)
    const slotVertexCounts = Uint32Array.from(acc.slotVertexCounts)
    const slotIndexStarts = Uint32Array.from(acc.slotIndexStarts)
    const slotIndexCounts = Uint32Array.from(acc.slotIndexCounts)

    // Return accumulator typed scratch buffers to the pool for reuse on subsequent tiles.
    if (this.tilePool.length < MAX_POOLED_TILES && acc.positions.capacity <= MAX_POOLED_TILE_FLOATS) {
      acc.positions.reset()
      acc.indices.reset()
      acc.slots.reset()
      acc.slotInstanceIndices = []
      acc.slotGeometryIndices = []
      acc.slotMaterialIndices = []
      acc.slotVertexStarts = []
      acc.slotVertexCounts = []
      acc.slotIndexStarts = []
      acc.slotIndexCounts = []
      acc.vertexCount = 0
      this.tilePool.push(acc)
    }

    const visibility = new Uint8Array(slotCount)
    visibility.fill(1)
    const ghosted = new Uint8Array(slotCount)
    const group: ViewerStaticChunkGroup = {
      kind: 'static',
      mesh,
      ...(lodMesh === undefined ? {} : { lodMesh }),
      lodActive: false,
      lodRepresentativeSize,
      material,
      slotAtlas: atlas,
      slotBase,
      sourceInstanceIndices: slotInstanceIndices,
      slotVertexStarts,
      slotVertexCounts,
      slotIndexStarts,
      slotIndexCounts,
      slotAppliedOffsets: new Float32Array(slotCount),
      ...(batchOffset === undefined ? {} : { batchOffset }),
      ...(quantOrigin === undefined ? {} : { quantOrigin }),
      ...(quantScale === undefined ? {} : { quantScale }),
      ...(quantHalfStep === undefined ? {} : { quantHalfStep }),
      colorBatched: true,
      visibility,
      ghosted,
      visibleCount: slotCount,
      opaqueVisibleCount: slotCount,
      ghostVisibleCount: 0,
      geometryCount: slotCount,
    }
    outGroups.push(group)

    for (let s = 0; s < slotCount; s++) {
      const gi = slotGeometryIndices[s]!
      if (!newStaticGeometryLookup.has(gi) && !this.staticGeometryLookup.has(gi)) {
        newStaticGeometryLookup.set(gi, {
          group,
          slot: s,
          instanceIndex: slotInstanceIndices[s]!,
        })
      }
    }

    return positionBytes + indices.byteLength + slots.byteLength + lodBytes + slotCount * 16
  }

  private accumulateOpaqueStaticTiles(
    batch: IfcRenderData,
    items: readonly PackedInstanceItem[],
    dx: number,
    dy: number,
    dz: number,
    flushAllImmediately: boolean,
    outGroups: ViewerRenderGroup[],
    newMaterials: MeshStandardMaterial[],
    newColorBatchedMaterials: MeshStandardMaterial[],
    newStaticGeometryLookup: Map<number, StaticGeometryRef>,
  ): number {
    let repackedBytes = 0
    const stride = batch.vertexStride
    const matrices = batch.instances.matrices

    for (let idx = 0; idx < items.length; idx++) {
      const item = items[idx]!
      const g = item.localGeometryIndex
      const vCount = batch.geometries.vertexCounts[g] ?? 0
      const iCount = batch.geometries.indexCounts[g] ?? 0
      if (vCount === 0 || iCount === 0) continue

      const vChunk = batch.vertexChunks[batch.geometries.vertexChunkIndices[g] ?? 0]
      const iChunk = batch.indexChunks[batch.geometries.indexChunkIndices[g] ?? 0]
      if (vChunk === undefined || iChunk === undefined) continue

      let acc = this.getOrCreateTile(item.spatialKey, item.tileX, item.tileY)
      if (acc.vertexCount > 0 && (acc.vertexCount + vCount > MAX_BATCHED_VERTICES_16BIT || acc.slotInstanceIndices.length >= 65_535)) {
        repackedBytes += this.flushTileAccumulator(
          acc,
          outGroups,
          newMaterials,
          newColorBatchedMaterials,
          newStaticGeometryLookup,
        )
        acc = this.getOrCreateTile(item.spatialKey, item.tileX, item.tileY)
      }

      const vOffset = batch.geometries.vertexOffsets[g] ?? 0
      const iOffset = batch.geometries.indexOffsets[g] ?? 0
      const baseVertex = acc.vertexCount
      const slotId = acc.slotInstanceIndices.length
      const indexStart = acc.indices.length

      // Bake local instance matrix + Float64 RTC shift into tile-local vertex positions
      // using direct typed-array writes (avoids per-scalar grow/bounds checks).
      const mo = item.srcInstanceOffset
      const m0 = matrices[mo] ?? 1, m1 = matrices[mo + 1] ?? 0, m2 = matrices[mo + 2] ?? 0
      const m4 = matrices[mo + 4] ?? 0, m5 = matrices[mo + 5] ?? 1, m6 = matrices[mo + 6] ?? 0
      const m8 = matrices[mo + 8] ?? 0, m9 = matrices[mo + 9] ?? 0, m10 = matrices[mo + 10] ?? 1
      const tx = (matrices[mo + 12] ?? 0) + (dx - acc.originX)
      const ty = (matrices[mo + 13] ?? 0) + (dy - acc.originY)
      const tz = (matrices[mo + 14] ?? 0) + (dz - acc.originZ)

      const posStart = acc.positions.reserveOffset(vCount * 3)
      const posBuf = acc.positions.rawBuffer()
      if (stride === 3) {
        let src = vOffset * 3
        let dst = posStart
        const srcEnd = src + vCount * 3
        for (; src < srcEnd; src += 3, dst += 3) {
          const x = vChunk[src]!
          const y = vChunk[src + 1]!
          const z = vChunk[src + 2]!
          posBuf[dst] = m0 * x + m4 * y + m8 * z + tx
          posBuf[dst + 1] = m1 * x + m5 * y + m9 * z + ty
          posBuf[dst + 2] = m2 * x + m6 * y + m10 * z + tz
        }
      } else {
        let src = vOffset * stride
        let dst = posStart
        for (let v = 0; v < vCount; v++, src += stride, dst += 3) {
          const x = vChunk[src]!
          const y = vChunk[src + 1]!
          const z = vChunk[src + 2]!
          posBuf[dst] = m0 * x + m4 * y + m8 * z + tx
          posBuf[dst + 1] = m1 * x + m5 * y + m9 * z + ty
          posBuf[dst + 2] = m2 * x + m6 * y + m10 * z + tz
        }
      }

      const slotStart = acc.slots.reserveOffset(vCount)
      acc.slots.rawBuffer().fill(slotId, slotStart, slotStart + vCount)

      const idxStart = acc.indices.reserveOffset(iCount)
      const idxBuf = acc.indices.rawBuffer()
      const deltaV = baseVertex - vOffset
      for (let i = 0; i < iCount; i++) {
        idxBuf[idxStart + i] = (iChunk[iOffset + i] ?? vOffset) + deltaV
      }

      acc.slotInstanceIndices.push(item.globalInstanceIndex)
      acc.slotGeometryIndices.push(item.globalGeometryIndex)
      acc.slotMaterialIndices.push(item.globalMaterialIndex)
      acc.slotVertexStarts.push(baseVertex)
      acc.slotVertexCounts.push(vCount)
      acc.slotIndexStarts.push(indexStart)
      acc.slotIndexCounts.push(iCount)
      acc.vertexCount += vCount
      this.pendingTileVertices += vCount

      if (acc.vertexCount >= STATIC_TILE_TARGET_VERTICES) {
        repackedBytes += this.flushTileAccumulator(
          acc,
          outGroups,
          newMaterials,
          newColorBatchedMaterials,
          newStaticGeometryLookup,
        )
      }
    }

    if (flushAllImmediately) {
      for (const acc of [...this.pendingTiles.values()]) {
        repackedBytes += this.flushTileAccumulator(
          acc,
          outGroups,
          newMaterials,
          newColorBatchedMaterials,
          newStaticGeometryLookup,
        )
      }
    } else if (this.pendingTileVertices >= MAX_PENDING_TILE_VERTICES || this.pendingTiles.size > MAX_PENDING_TILES) {
      // Flush fullest pending tiles until both pending vertex and tile count budgets are satisfied.
      const sorted = [...this.pendingTiles.values()].sort((a, b) => b.vertexCount - a.vertexCount)
      const targetVerts = MAX_PENDING_TILE_VERTICES * 0.75
      const targetTiles = Math.floor(MAX_PENDING_TILES * 0.75)
      for (let i = 0; i < sorted.length; i++) {
        if (this.pendingTileVertices < targetVerts && this.pendingTiles.size <= targetTiles) break
        repackedBytes += this.flushTileAccumulator(
          sorted[i]!,
          outGroups,
          newMaterials,
          newColorBatchedMaterials,
          newStaticGeometryLookup,
        )
      }
    }

    return repackedBytes
  }

  /** Keep heavily reused opaque batches instanced instead of baking duplicate vertices. */
  private packInstancedOpaqueBatches(
    batch: IfcRenderData,
    batches: readonly PackedInstancedBatch[],
    outGroups: ViewerRenderGroup[],
    newMaterials: MeshStandardMaterial[],
    newMaterialIndices: Map<MeshStandardMaterial, number>,
    outOwnedGeometries: Map<number, BufferGeometry>,
  ) {
    const geomByLocal = new Map<number, BufferGeometry>()
    for (const item of batches) {
      let geometry = geomByLocal.get(item.localGeometryIndex)
      if (geometry === undefined) {
        geometry = createTightGeometry(batch, item.localGeometryIndex, false)
        geomByLocal.set(item.localGeometryIndex, geometry)
        outOwnedGeometries.set(item.globalGeometryIndex, geometry)
      }
      const material = this.materialForNonColorBatched(
        this.instancedOpaqueMaterialByIndex,
        item.globalMaterialIndex,
        newMaterials,
        newMaterialIndices,
      )
      const mesh = new InstancedMesh(geometry, material, item.instanceCount)
      mesh.matrixAutoUpdate = false
      mesh.matrixWorldNeedsUpdate = true
      mesh.instanceMatrix.setUsage(StaticDrawUsage)
      const colors = new Float32Array(item.instanceCount * 3)
      colors.fill(1)
      mesh.instanceColor = new InstancedBufferAttribute(colors, 3)

      const sourceInstanceIndices: number[] = []
      const matrices = mesh.instanceMatrix.array
      for (let local = 0; local < item.instanceCount; local++) {
        const globalInst = item.globalInstanceStart + local
        sourceInstanceIndices.push(globalInst)
        matrices.set(this.instMatrices.subarray(globalInst * 16, globalInst * 16 + 16), local * 16)
      }
      mesh.instanceMatrix.needsUpdate = true
      mesh.computeBoundingBox()
      mesh.computeBoundingSphere()

      const visibility = new Uint8Array(item.instanceCount)
      visibility.fill(1)
      const group: ViewerInstancedGroup = {
        kind: 'instanced',
        mesh,
        material,
        sourceInstanceIndices,
        drawnInstanceIndices: [...sourceInstanceIndices],
        visibility,
        geometryCount: 1,
      }
      outGroups.push(group)
    }
  }

  /** Flush all remaining buffered spatial tiles into static chunks (call at end of stream). */
  flushPendingTiles(): StreamedBatchDelta | null {
    if (this.disposed || this.pendingTiles.size === 0) return null
    const started = performance.now()
    const deltaGroups: ViewerRenderGroup[] = []
    const newMaterials: MeshStandardMaterial[] = []
    const newColorBatchedMaterials: MeshStandardMaterial[] = []
    const newStaticGeometryLookup = new Map<number, StaticGeometryRef>()
    let repackedBytes = 0
    for (const acc of [...this.pendingTiles.values()]) {
      repackedBytes += this.flushTileAccumulator(
        acc,
        deltaGroups,
        newMaterials,
        newColorBatchedMaterials,
        newStaticGeometryLookup,
      )
    }
    const repackMs = performance.now() - started
    this.repackedByteLength += repackedBytes
    this.repackMs += repackMs
    if (!this.transferredToResources) {
      for (const g of deltaGroups) this.groups.push(g)
      for (const [gi, ref] of newStaticGeometryLookup) this.staticGeometryLookup.set(gi, ref)
    }
    return {
      groups: deltaGroups,
      fallbackItems: [],
      newMaterials,
      newColorBatchedMaterials,
      newMaterialIndices: new Map(),
      newBatchedGeometryLookup: new Map(),
      newStaticGeometryLookup,
      newFallbackGeometries: new Map(),
      instanceStart: this.instGeometryIndices.length,
      instanceCount: 0,
      triangleCount: 0,
      repackedByteLength: repackedBytes,
      repackMs,
    }
  }

  private packItemsIntoBatchedMeshes(
    batch: IfcRenderData,
    items: readonly PackedInstanceItem[],
    material: MeshStandardMaterial,
    colorBatched: boolean,
    batchOffset: readonly [number, number, number] | undefined,
    outGroups: ViewerRenderGroup[],
    outGeometryLookup: Map<number, BatchedGeometryRef>,
  ): number {
    let repackedBytes = 0
    let chunkItems: PackedInstanceItem[] = []
    let chunkLocalGeoms = new Set<number>()
    let chunkVertices = 0
    let chunkIndices = 0

    const flush = () => {
      if (chunkItems.length === 0) return
      const useUint16 = chunkVertices <= MAX_BATCHED_VERTICES_16BIT
      const mesh = new BatchedMesh(chunkItems.length, Math.max(1, chunkVertices), Math.max(1, chunkIndices), material)
      try {
        mesh.matrixAutoUpdate = false
        if (batchOffset !== undefined) {
          // Keep batch-to-commonOrigin offset in Float64 on mesh.matrix (RTC)
          // while batchingMatrix stays near this batch's local origin.
          mesh.matrix.makeTranslation(batchOffset[0], batchOffset[1], batchOffset[2])
        }
        mesh.matrixWorldNeedsUpdate = true
        mesh.sortObjects = !isOpaque(material.opacity)

        const localToBatchedGeomId = new Map<number, number>()
        for (const item of chunkItems) {
          if (localToBatchedGeomId.has(item.localGeometryIndex)) continue
          const tight = this.fillScratchGeometry(batch, item.localGeometryIndex, useUint16)
          const batchedGeometryId = mesh.addGeometry(tight)
          localToBatchedGeomId.set(item.localGeometryIndex, batchedGeometryId)
          outGeometryLookup.set(item.globalGeometryIndex, { mesh, batchedGeometryId })
        }

        // Collapse hundreds of per-geometry update ranges into 1 full GPU buffer upload.
        const posAttr = mesh.geometry.getAttribute('position')
        if (posAttr instanceof BufferAttribute) {
          posAttr.clearUpdateRanges()
          posAttr.needsUpdate = true
        }
        const idxAttr = mesh.geometry.getIndex()
        if (idxAttr instanceof BufferAttribute) {
          idxAttr.clearUpdateRanges()
          idxAttr.needsUpdate = true
        }

        const sourceInstanceIndices: number[] = []
        const matrix = new Matrix4()
        const color = new Color(1, 1, 1)
        for (const item of chunkItems) {
          const batchedGeometryId = localToBatchedGeomId.get(item.localGeometryIndex)
          if (batchedGeometryId === undefined) continue
          const drawId = mesh.addInstance(batchedGeometryId)
          // Use batch-local matrix directly (mesh.matrix holds the Float64 RTC shift).
          matrix.fromArray(batch.instances.matrices, item.srcInstanceOffset)
          mesh.setMatrixAt(drawId, matrix)
          if (colorBatched) {
            const mo = item.globalMaterialIndex * 4
            color.setRGB(
              this.materialRgba.at(mo) ?? 1,
              this.materialRgba.at(mo + 1) ?? 1,
              this.materialRgba.at(mo + 2) ?? 1,
              SRGBColorSpace,
            )
          }
          mesh.setColorAt(drawId, color)
          sourceInstanceIndices[drawId] = item.globalInstanceIndex
        }
        mesh.computeBoundingBox()
        mesh.computeBoundingSphere()

        const visibility = new Uint8Array(sourceInstanceIndices.length)
        visibility.fill(1)
        const group: ViewerBatchedGroup = {
          kind: 'batched',
          mesh,
          material,
          sourceInstanceIndices,
          ...(batchOffset === undefined ? {} : { batchOffset }),
          ...(colorBatched ? { colorBatched: true } : {}),
          visibility,
          geometryCount: localToBatchedGeomId.size,
        }
        outGroups.push(group)
        const indexBytesPerEl = useUint16 ? 2 : 4
        repackedBytes += chunkVertices * 3 * 4 + chunkIndices * indexBytesPerEl
      } catch (error) {
        mesh.dispose()
        throw error
      }
      chunkItems = []
      chunkLocalGeoms = new Set<number>()
      chunkVertices = 0
      chunkIndices = 0
    }

    for (const item of items) {
      const addedVerts = chunkLocalGeoms.has(item.localGeometryIndex)
        ? 0
        : (batch.geometries.vertexCounts[item.localGeometryIndex] ?? 0)
      if (chunkItems.length > 0 && chunkVertices + addedVerts > MAX_BATCHED_VERTICES_16BIT) {
        flush()
      }
      chunkItems.push(item)
      if (!chunkLocalGeoms.has(item.localGeometryIndex)) {
        chunkLocalGeoms.add(item.localGeometryIndex)
        chunkVertices += batch.geometries.vertexCounts[item.localGeometryIndex] ?? 0
        chunkIndices += batch.geometries.indexCounts[item.localGeometryIndex] ?? 0
      }
      if (chunkVertices >= MAX_BATCHED_VERTICES_16BIT) {
        flush()
      }
    }
    flush()
    return repackedBytes
  }

  private packFallbackItems(
    batch: IfcRenderData,
    items: readonly PackedInstanceItem[],
    dx: number,
    dy: number,
    dz: number,
    outGroups: ViewerRenderGroup[],
    outFallbackItems: ViewerFallbackGroup[],
    newMaterials: MeshStandardMaterial[],
    newMaterialIndices: Map<MeshStandardMaterial, number>,
    outFallbackGeometries: Map<number, BufferGeometry>,
  ) {
    const geomByLocal = new Map<number, BufferGeometry>()
    for (const item of items) {
      let geometry = geomByLocal.get(item.localGeometryIndex)
      if (geometry === undefined) {
        geometry = createTightGeometry(batch, item.localGeometryIndex, false)
        geomByLocal.set(item.localGeometryIndex, geometry)
        outFallbackGeometries.set(item.globalGeometryIndex, geometry)
      }
      const material = this.materialForNonColorBatched(
        this.fallbackMaterialByIndex,
        item.globalMaterialIndex,
        newMaterials,
        newMaterialIndices,
      )
      const mesh = new Mesh(geometry, material)
      mesh.matrix.fromArray(batch.instances.matrices, item.srcInstanceOffset)
      mesh.matrix.elements[12] += dx
      mesh.matrix.elements[13] += dy
      mesh.matrix.elements[14] += dz
      mesh.matrixAutoUpdate = false
      mesh.matrixWorldNeedsUpdate = true
      const entityIndex = this.instEntityIndices.at(item.globalInstanceIndex) ?? 0
      const expressID = Number(this.entityExpressIDs.at(entityIndex) ?? 0n)
      const group: ViewerFallbackGroup = {
        kind: 'fallback',
        mesh,
        material,
        instanceIndex: item.globalInstanceIndex,
        expressID,
        visible: true,
        geometryCount: 1,
      }
      outFallbackItems.push(group)
      outGroups.push(group)
    }
  }

  /** Current 6-float model AABB in commonOrigin space. */
  currentModelBounds(): Float32Array {
    return this.modelBoundsBox.isEmpty()
      ? new Float32Array(6)
      : Float32Array.from([
          this.modelBoundsBox.min.x,
          this.modelBoundsBox.min.y,
          this.modelBoundsBox.min.z,
          this.modelBoundsBox.max.x,
          this.modelBoundsBox.max.y,
          this.modelBoundsBox.max.z,
        ])
  }

  /**
   * Zero-copy live view over the growing typed tables for active progressive
   * streaming. Reuses subarray views without copying or encoding strings.
   */
  liveRenderDataView(): IfcRenderData {
    if (this.disposed) throw new Error('StreamedRenderBuilder has been disposed')
    const materialNames = this.materialNames
    const geomCount = this.geomVertexCounts.length
    const instCount = this.instGeometryIndices.length
    return {
      vertexStride: this.vertexStride,
      vertexChunks: [],
      indexChunks: [],
      modelOrigin: this.commonOrigin ?? new Float64Array(3),
      worldFromModel: this.commonWorldFromModel ?? IDENTITY_F64,
      modelBounds: this.currentModelBounds(),
      geometries: {
        count: geomCount,
        vertexOffsets: EMPTY_U32,
        vertexCounts: this.geomVertexCounts.view(),
        vertexChunkIndices: EMPTY_U32,
        indexOffsets: EMPTY_U32,
        indexCounts: this.geomIndexCounts.view(),
        indexChunkIndices: EMPTY_U32,
        representationItemIDs: this.geomRepresentationItemIDs.view(),
        bounds: this.geomBounds.view(),
      },
      instances: {
        count: instCount,
        geometryIndices: this.instGeometryIndices.view(),
        materialIndices: this.instMaterialIndices.view(),
        entityIndices: this.instEntityIndices.view(),
        matrices: this.instMatrices.view(),
        flags: this.instFlags.view(),
      },
      batches: {
        count: this.batchFlags.length,
        geometryIndices: this.batchGeometryIndices.view(),
        materialIndices: this.batchMaterialIndices.view(),
        instanceOffsets: this.batchInstanceOffsets.view(),
        instanceCounts: this.batchInstanceCounts.view(),
        flags: this.batchFlags.view(),
      },
      materials: {
        count: materialNames.length,
        rgba: this.materialRgba.view(),
        nameData: EMPTY_U8,
        nameOffsets: EMPTY_U32,
        name: (index: number) => materialNames[index],
      },
      entities: {
        expressIDs: this.entityExpressIDs.view(),
        typeIDs: this.entityTypeIDs.view(),
      },
    }
  }

  /**
   * Transfer batch 1's GPU objects into a live `ViewerRenderResources` so the
   * scene can mount and render immediately while batches 2..N stream in.
   */
  attachToNewResources(rootMatrix: Matrix4): ViewerRenderResources {
    if (this.disposed) throw new Error('StreamedRenderBuilder has been disposed')
    if (this.transferredToResources) throw new Error('StreamedRenderBuilder already attached to resources')
    const renderData = this.liveRenderDataView()
    const resources = ViewerRenderResources.fromStreamed({
      renderData,
      rootMatrix,
      streaming: true,
      groups: [...this.groups],
      fallbackItems: [...this.fallbackItems],
      geometries: [...this.fallbackGeometries],
      materials: new Set(this.materials),
      colorBatchedMaterials: new Set(this.colorBatchedMaterials),
      materialIndexByMaterial: new Map(this.materialIndexByMaterial),
      batchedGeometryLookup: new Map(this.batchedGeometryLookup),
      staticGeometryLookup: new Map(this.staticGeometryLookup),
      ...(this.staticSlotAtlas === null ? {} : { staticSlotAtlas: this.staticSlotAtlas }),
      repackedByteLength: this.repackedByteLength,
      repackMs: this.repackMs,
    })
    // Ownership moved to ViewerRenderResources; clear builder-side arrays so
    // builder.dispose() never double-disposes live GPU objects.
    this.groups.length = 0
    this.fallbackItems.length = 0
    this.fallbackGeometries.length = 0
    this.materials.clear()
    this.colorBatchedMaterials.clear()
    this.materialIndexByMaterial.clear()
    this.batchedGeometryLookup.clear()
    this.staticGeometryLookup.clear()
    this.transferredToResources = true
    return resources
  }

  /** Finalize trimmed lightweight render tables (with encoded material name buffers). */
  buildRenderData(): IfcRenderData {
    if (this.disposed) throw new Error('StreamedRenderBuilder has been disposed')
    const encoder = new TextEncoder()
    const nameOffsets = new Uint32Array(this.materialNames.length + 1)
    const encodedNames = this.materialNames.map((name, index) => {
      const bytes = encoder.encode(name ?? '')
      nameOffsets[index + 1] = nameOffsets[index]! + bytes.length
      return bytes
    })
    const nameData = new Uint8Array(nameOffsets[nameOffsets.length - 1] ?? 0)
    encodedNames.forEach((bytes, index) => nameData.set(bytes, nameOffsets[index]!))
    const materialNames = this.materialNames
    const count = this.instGeometryIndices.length
    const geomCount = this.geomVertexCounts.length
    const modelOrigin = this.commonOrigin ?? new Float64Array(3)
    const worldFromModel = this.commonWorldFromModel ?? Float64Array.from(IDENTITY_F64)
    const modelBounds = this.currentModelBounds()

    return {
      vertexStride: this.vertexStride,
      vertexChunks: [],
      indexChunks: [],
      modelOrigin,
      worldFromModel,
      modelBounds,
      geometries: {
        count: geomCount,
        vertexOffsets: new Uint32Array(geomCount),
        vertexCounts: this.geomVertexCounts.toTrimmed(),
        vertexChunkIndices: new Uint32Array(geomCount),
        indexOffsets: new Uint32Array(geomCount),
        indexCounts: this.geomIndexCounts.toTrimmed(),
        indexChunkIndices: new Uint32Array(geomCount),
        representationItemIDs: this.geomRepresentationItemIDs.toTrimmed(),
        bounds: this.geomBounds.toTrimmed(),
      },
      instances: {
        count,
        geometryIndices: this.instGeometryIndices.toTrimmed(),
        materialIndices: this.instMaterialIndices.toTrimmed(),
        entityIndices: this.instEntityIndices.toTrimmed(),
        matrices: this.instMatrices.toTrimmed(),
        flags: this.instFlags.toTrimmed(),
      },
      batches: {
        count: this.batchFlags.length,
        geometryIndices: this.batchGeometryIndices.toTrimmed(),
        materialIndices: this.batchMaterialIndices.toTrimmed(),
        instanceOffsets: this.batchInstanceOffsets.toTrimmed(),
        instanceCounts: this.batchInstanceCounts.toTrimmed(),
        flags: this.batchFlags.toTrimmed(),
      },
      materials: {
        count: materialNames.length,
        rgba: this.materialRgba.toTrimmed(),
        nameData,
        nameOffsets,
        name: (index: number) => materialNames[index],
      },
      entities: {
        expressIDs: this.entityExpressIDs.toTrimmed(),
        typeIDs: this.entityTypeIDs.toTrimmed(),
      },
    }
  }

  /** Standalone mode: transfer all built GPU groups into a ViewerRenderResources instance. */
  finish(renderData: IfcRenderData, rootMatrix: Matrix4): ViewerRenderResources {
    if (this.disposed) throw new Error('StreamedRenderBuilder has been disposed')
    this.flushPendingTiles()
    const perObjectCulling = renderData.instances.count <= LARGE_SCENE_INSTANCE_THRESHOLD
    for (const group of this.groups) {
      if (group.kind === 'batched') {
        group.mesh.perObjectFrustumCulled = perObjectCulling
      }
    }
    this.disposed = true
    this.scratchGeometry.deleteAttribute('position')
    this.scratchGeometry.setIndex(null)
    this.scratchGeometry.dispose()
    const resources = ViewerRenderResources.fromStreamed({
      renderData,
      rootMatrix,
      groups: [...this.groups],
      fallbackItems: [...this.fallbackItems],
      geometries: [...this.fallbackGeometries],
      materials: new Set(this.materials),
      colorBatchedMaterials: new Set(this.colorBatchedMaterials),
      materialIndexByMaterial: new Map(this.materialIndexByMaterial),
      batchedGeometryLookup: new Map(this.batchedGeometryLookup),
      staticGeometryLookup: new Map(this.staticGeometryLookup),
      ...(this.staticSlotAtlas === null ? {} : { staticSlotAtlas: this.staticSlotAtlas }),
      repackedByteLength: this.repackedByteLength,
      repackMs: this.repackMs,
    })
    this.releaseInternalTables()
    return resources
  }

  private releaseInternalTables() {
    this.groups.length = 0
    this.fallbackItems.length = 0
    this.fallbackGeometries.length = 0
    this.materials.clear()
    this.colorBatchedMaterials.clear()
    this.materialIndexByMaterial.clear()
    this.batchedGeometryLookup.clear()
    this.staticGeometryLookup.clear()
    this.materialKeyToIndex.clear()
    this.expressIdToEntityIndex.clear()
    this.transparentMaterialByIndex.clear()
    this.fallbackMaterialByIndex.clear()
    this.instancedOpaqueMaterialByIndex.clear()
    this.materialRgba.clear()
    this.entityExpressIDs.clear()
    this.entityTypeIDs.clear()
    this.geomVertexCounts.clear()
    this.geomIndexCounts.clear()
    this.geomRepresentationItemIDs.clear()
    this.geomBounds.clear()
    this.instGeometryIndices.clear()
    this.instMaterialIndices.clear()
    this.instEntityIndices.clear()
    this.instFlags.clear()
    this.instMatrices.clear()
    this.batchGeometryIndices.clear()
    this.batchMaterialIndices.clear()
    this.batchInstanceOffsets.clear()
    this.batchInstanceCounts.clear()
    this.batchFlags.clear()
    this.scratchIndices16 = new Uint16Array(0)
    this.scratchIndices32 = new Uint32Array(0)
    this.tilePool.length = 0
    this.staticSlotAtlas = null
    this.sharedStaticMaterial = null
  }

  /** Release scratch resources (and any un-transferred GPU objects on abort/error). */
  dispose(): void {
    if (this.disposed) return
    this.disposed = true
    this.scratchGeometry.deleteAttribute('position')
    this.scratchGeometry.setIndex(null)
    this.scratchGeometry.dispose()
    this.pendingTiles.clear()
    this.tilePool.length = 0
    this.pendingTileVertices = 0
    if (!this.transferredToResources) {
      for (const group of this.groups) {
        if (group.kind === 'static') {
          group.mesh.geometry.dispose()
          group.lodMesh?.geometry.dispose()
        } else if (group.kind !== 'fallback') {
          group.mesh.dispose()
        }
      }
      this.staticSlotAtlas?.dispose()
      for (const material of this.materials) material.dispose()
      for (const geometry of this.fallbackGeometries) geometry?.dispose()
    }
    this.releaseInternalTables()
  }
}
