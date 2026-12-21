import {
  BatchedMesh,
  Box3,
  BufferAttribute,
  BufferGeometry,
  Color,
  Matrix4,
  Mesh,
  MeshStandardMaterial,
  Sphere,
  SRGBColorSpace,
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
  createOpaqueBatchMaterial,
  createTightGeometry,
  isOpaque,
  LARGE_SCENE_INSTANCE_THRESHOLD,
  MAX_BATCHED_VERTICES_16BIT,
  ViewerRenderResources,
  type BatchedGeometryRef,
  type StreamedBatchDelta,
  type ViewerBatchedGroup,
  type ViewerFallbackGroup,
  type ViewerRenderGroup,
} from './batched-mesh-groups'

const FALLBACK_BATCH_FLAGS = INSTANCE_FLAG_MIRRORED | INSTANCE_FLAG_NO_INSTANCING
const SPATIAL_TILE_SIZE = 250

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
}

type PackedInstanceItem = {
  localGeometryIndex: number
  globalGeometryIndex: number
  globalInstanceIndex: number
  globalMaterialIndex: number
  srcInstanceOffset: number
  spatialKey: number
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
  for (const group of delta.groups) {
    if (group.kind !== 'fallback') group.mesh.dispose()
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

  // Material dedup maps shared across batches (remain valid even after transfer)
  private readonly transparentMaterialByIndex = new Map<number, MeshStandardMaterial>()
  private readonly fallbackMaterialByIndex = new Map<number, MeshStandardMaterial>()
  private sharedOpaqueMaterial: MeshStandardMaterial | null = null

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

  private ensureOpaqueMaterial(newMaterials: MeshStandardMaterial[], newColorBatched: MeshStandardMaterial[]): MeshStandardMaterial {
    if (this.sharedOpaqueMaterial === null) {
      this.sharedOpaqueMaterial = createOpaqueBatchMaterial()
      newMaterials.push(this.sharedOpaqueMaterial)
      newColorBatched.push(this.sharedOpaqueMaterial)
      if (!this.transferredToResources) {
        this.materials.add(this.sharedOpaqueMaterial)
        this.colorBatchedMaterials.add(this.sharedOpaqueMaterial)
      }
    }
    return this.sharedOpaqueMaterial
  }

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
    const newFallbackGeometries = new Map<number, BufferGeometry>()

    if (batch.instances.count === 0) {
      return {
        groups: deltaGroups,
        fallbackItems: deltaFallbackItems,
        newMaterials,
        newColorBatchedMaterials,
        newMaterialIndices,
        newBatchedGeometryLookup,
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
    const transparentByMaterial = new Map<number, PackedInstanceItem[]>()
    const fallbackItems: PackedInstanceItem[] = []
    const scratchBox = new Box3()
    const scratchMatrix = new Matrix4()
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

        let cx = (batch.instances.matrices[srcMatOffset + 12] ?? 0)
        let cy = (batch.instances.matrices[srcMatOffset + 13] ?? 0)
        if (batch.geometries.bounds !== undefined) {
          const bo = localGeomIndex * 6
          const minX = batch.geometries.bounds[bo] ?? 0
          const minY = batch.geometries.bounds[bo + 1] ?? 0
          const minZ = batch.geometries.bounds[bo + 2] ?? 0
          const maxX = batch.geometries.bounds[bo + 3] ?? 0
          const maxY = batch.geometries.bounds[bo + 4] ?? 0
          const maxZ = batch.geometries.bounds[bo + 5] ?? 0
          cx += (minX + maxX) * 0.5
          cy += (minY + maxY) * 0.5
          scratchBox.set(vmin.set(minX, minY, minZ), vmax.set(maxX, maxY, maxZ))
          scratchMatrix.fromArray(this.instMatrices.subarray(matrixOffset, matrixOffset + 16))
          this.modelBoundsBox.union(scratchBox.applyMatrix4(scratchMatrix))
        }
        const tileX = Math.floor(cx / SPATIAL_TILE_SIZE) + 32768
        const tileY = Math.floor(cy / SPATIAL_TILE_SIZE) + 32768
        const spatialKey = (tileX * 65536) + (tileY & 0xffff)

        const item: PackedInstanceItem = {
          localGeometryIndex: localGeomIndex,
          globalGeometryIndex: globalGeomIndex,
          globalInstanceIndex: globalInstIndex,
          globalMaterialIndex: globalMatIndex,
          srcInstanceOffset: srcMatOffset,
          spatialKey,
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
        // Spatially cluster items into 250 m tiles before chunking so each
        // 65,535-vertex BatchedMesh gets a tight frustum-cullable bounding sphere.
        opaqueItems.sort((a, b) => a.spatialKey - b.spatialKey)
        const opaqueMaterial = this.ensureOpaqueMaterial(newMaterials, newColorBatchedMaterials)
        deltaRepackedBytes += this.packItemsIntoBatchedMeshes(
          batch,
          opaqueItems,
          opaqueMaterial,
          true,
          batchOffset,
          deltaGroups,
          newBatchedGeometryLookup,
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
      for (const [gi, geom] of newFallbackGeometries) this.fallbackGeometries[gi] = geom
    }

    return {
      groups: deltaGroups,
      fallbackItems: deltaFallbackItems,
      newMaterials,
      newColorBatchedMaterials,
      newMaterialIndices,
      newBatchedGeometryLookup,
      newFallbackGeometries,
      instanceStart,
      instanceCount: this.instGeometryIndices.length - instanceStart,
      triangleCount: deltaTriangles,
      repackedByteLength: deltaRepackedBytes,
      repackMs: deltaRepackMs,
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
    const perObjectCulling = renderData.instances.count <= LARGE_SCENE_INSTANCE_THRESHOLD
    for (const group of this.groups) {
      if (group.kind === 'batched') {
        group.mesh.perObjectFrustumCulled = perObjectCulling
      }
    }
    this.disposed = true
    this.scratchGeometry.dispose()
    return ViewerRenderResources.fromStreamed({
      renderData,
      rootMatrix,
      groups: this.groups,
      fallbackItems: this.fallbackItems,
      geometries: this.fallbackGeometries,
      materials: this.materials,
      colorBatchedMaterials: this.colorBatchedMaterials,
      materialIndexByMaterial: this.materialIndexByMaterial,
      batchedGeometryLookup: this.batchedGeometryLookup,
      repackedByteLength: this.repackedByteLength,
      repackMs: this.repackMs,
    })
  }

  /** Release scratch resources (and any un-transferred GPU objects on abort/error). */
  dispose(): void {
    if (this.disposed) return
    this.disposed = true
    this.scratchGeometry.dispose()
    if (!this.transferredToResources) {
      for (const group of this.groups) {
        if (group.kind !== 'fallback') group.mesh.dispose()
      }
      for (const material of this.materials) material.dispose()
      for (const geometry of this.fallbackGeometries) geometry?.dispose()
    }
    this.groups.length = 0
    this.fallbackItems.length = 0
    this.fallbackGeometries.length = 0
    this.materials.clear()
    this.colorBatchedMaterials.clear()
    this.materialIndexByMaterial.clear()
    this.batchedGeometryLookup.clear()
  }
}
