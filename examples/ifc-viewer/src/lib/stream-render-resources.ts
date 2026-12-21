import {
  BatchedMesh,
  Box3,
  BufferGeometry,
  Color,
  Matrix4,
  Mesh,
  MeshStandardMaterial,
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
  type ViewerBatchedGroup,
  type ViewerFallbackGroup,
  type ViewerRenderGroup,
} from './batched-mesh-groups'

const FALLBACK_BATCH_FLAGS = INSTANCE_FLAG_MIRRORED | INSTANCE_FLAG_NO_INSTANCING

class GrowableFloat32 {
  private buffer: Float32Array
  private used = 0

  constructor(initialCapacity = 4096) {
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

  push6(a: number, b: number, c: number, d: number, e: number, f: number) {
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

  pushMatrix16(source: Float32Array, offset: number, dx: number, dy: number, dz: number) {
    this.ensure(16)
    const i = this.used
    this.buffer.set(source.subarray(offset, offset + 16), i)
    this.buffer[i + 12] = (source[offset + 12] ?? 0) + dx
    this.buffer[i + 13] = (source[offset + 13] ?? 0) + dy
    this.buffer[i + 14] = (source[offset + 14] ?? 0) + dz
    this.used = i + 16
    return i
  }

  subarray(start: number, end: number) {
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
  matrixOffset: number
}

/**
 * Incrementally ingests streamed `IfcRenderData` batches from
 * `session.iterGeometry()`, packs them directly into Uint16-friendly
 * color-batched `BatchedMesh` chunks, and releases raw vertex/index chunks
 * immediately after each batch so peak CPU RAM never duplicates giant meshes.
 */
export class StreamedRenderBuilder {
  private vertexStride: 3 | 6 = 3
  private commonOrigin: Float64Array | null = null
  private commonWorldFromModel: Float64Array | null = null
  private readonly modelBoundsBox = new Box3()

  // Deduplicated materials
  private readonly materialKeyToIndex = new Map<string, number>()
  private readonly materialRgba: number[] = []
  private readonly materialNames: (string | undefined)[] = []

  // Deduplicated entities
  private readonly expressIdToEntityIndex = new Map<bigint, number>()
  private readonly entityExpressIDs: bigint[] = []
  private readonly entityTypeIDs: number[] = []

  // Lightweight geometry metadata (no raw vertex/index chunks retained)
  private readonly geomVertexCounts: number[] = []
  private readonly geomIndexCounts: number[] = []
  private readonly geomRepresentationItemIDs: bigint[] = []
  private readonly geomBounds = new GrowableFloat32(4096 * 6)

  // Instance tables
  private readonly instGeometryIndices: number[] = []
  private readonly instMaterialIndices: number[] = []
  private readonly instEntityIndices: number[] = []
  private readonly instFlags: number[] = []
  private readonly instMatrices = new GrowableFloat32(4096 * 16)

  // Batch table (1:1 per instance/batch record)
  private readonly batchGeometryIndices: number[] = []
  private readonly batchMaterialIndices: number[] = []
  private readonly batchInstanceOffsets: number[] = []
  private readonly batchInstanceCounts: number[] = []
  private readonly batchFlags: number[] = []

  // GPU resources built incrementally per batch
  private readonly groups: ViewerRenderGroup[] = []
  private readonly fallbackItems: ViewerFallbackGroup[] = []
  private readonly fallbackGeometries: BufferGeometry[] = []
  private readonly materials = new Set<MeshStandardMaterial>()
  private readonly colorBatchedMaterials = new Set<MeshStandardMaterial>()
  private readonly materialIndexByMaterial = new Map<MeshStandardMaterial, number>()
  private readonly transparentMaterialByIndex = new Map<number, MeshStandardMaterial>()
  private readonly fallbackMaterialByIndex = new Map<number, MeshStandardMaterial>()
  private readonly batchedGeometryLookup = new Map<number, BatchedGeometryRef>()
  private sharedOpaqueMaterial: MeshStandardMaterial | null = null

  private repackedByteLength = 0
  private repackMs = 0
  private totalTriangles = 0
  private batchCount = 0
  private disposed = false

  get geometryCount() { return this.geomVertexCounts.length }
  get instanceCount() { return this.instGeometryIndices.length }
  get triangleCount() { return this.totalTriangles }
  get streamedBatchCount() { return this.batchCount }

  private ensureOpaqueMaterial(): MeshStandardMaterial {
    if (this.sharedOpaqueMaterial === null) {
      this.sharedOpaqueMaterial = createOpaqueBatchMaterial()
      this.materials.add(this.sharedOpaqueMaterial)
      this.colorBatchedMaterials.add(this.sharedOpaqueMaterial)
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
    this.materialRgba.push(r, g, b, a)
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
  ): MeshStandardMaterial {
    let material = map.get(globalMaterialIndex)
    if (material !== undefined) return material
    const offset = globalMaterialIndex * 4
    const fakeRenderData = {
      materials: {
        count: this.materialNames.length,
        rgba: Float32Array.from([
          this.materialRgba[offset] ?? 1,
          this.materialRgba[offset + 1] ?? 1,
          this.materialRgba[offset + 2] ?? 1,
          this.materialRgba[offset + 3] ?? 1,
        ]),
        name: () => this.materialNames[globalMaterialIndex],
      },
    } as unknown as IfcRenderData
    material = createMaterial(fakeRenderData, 0)
    map.set(globalMaterialIndex, material)
    this.materials.add(material)
    this.materialIndexByMaterial.set(material, globalMaterialIndex)
    return material
  }

  /**
   * Ingest one streamed batch, pack its vertices/indices into BatchedMesh chunks,
   * and leave no retained references to the batch's raw vertex/index chunks.
   */
  addBatch(batch: IfcRenderData): void {
    if (this.disposed) throw new Error('StreamedRenderBuilder has been disposed')
    if (batch.instances.count === 0) return
    this.batchCount++

    if (this.commonOrigin === null) {
      this.vertexStride = batch.vertexStride
      this.commonOrigin = Float64Array.from(batch.modelOrigin)
      this.commonWorldFromModel = Float64Array.from(batch.worldFromModel)
    }

    const dx = (batch.modelOrigin[0] ?? 0) - (this.commonOrigin[0] ?? 0)
    const dy = (batch.modelOrigin[1] ?? 0) - (this.commonOrigin[1] ?? 0)
    const dz = (batch.modelOrigin[2] ?? 0) - (this.commonOrigin[2] ?? 0)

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
      const alpha = this.materialRgba[globalMatIndex * 4 + 3] ?? 1
      const opaque = isOpaque(alpha)

      for (let local = 0; local < instCount; local++) {
        const srcInst = instOffset + local
        const localEntityIndex = batch.instances.entityIndices[srcInst] ?? 0
        const globalEntityIndex = this.resolveEntityIndex(batch, localEntityIndex)
        const globalInstIndex = this.instGeometryIndices.length
        const matrixOffset = this.instMatrices.pushMatrix16(batch.instances.matrices, srcInst * 16, dx, dy, dz)

        this.instGeometryIndices.push(globalGeomIndex)
        this.instMaterialIndices.push(globalMatIndex)
        this.instEntityIndices.push(globalEntityIndex)
        this.instFlags.push(batch.instances.flags[srcInst] ?? 0)
        this.totalTriangles += triCount

        if (batch.geometries.bounds !== undefined) {
          const bo = localGeomIndex * 6
          scratchBox.set(
            vmin.set(batch.geometries.bounds[bo] ?? 0, batch.geometries.bounds[bo + 1] ?? 0, batch.geometries.bounds[bo + 2] ?? 0),
            vmax.set(batch.geometries.bounds[bo + 3] ?? 0, batch.geometries.bounds[bo + 4] ?? 0, batch.geometries.bounds[bo + 5] ?? 0),
          )
          scratchMatrix.fromArray(this.instMatrices.subarray(matrixOffset, matrixOffset + 16))
          this.modelBoundsBox.union(scratchBox.applyMatrix4(scratchMatrix))
        }

        const item: PackedInstanceItem = {
          localGeometryIndex: localGeomIndex,
          globalGeometryIndex: globalGeomIndex,
          globalInstanceIndex: globalInstIndex,
          globalMaterialIndex: globalMatIndex,
          matrixOffset,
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

    const repackStarted = performance.now()
    if (opaqueItems.length > 0) {
      this.packItemsIntoBatchedMeshes(batch, opaqueItems, this.ensureOpaqueMaterial(), true)
    }
    for (const [globalMatIndex, items] of transparentByMaterial) {
      const material = this.materialForNonColorBatched(this.transparentMaterialByIndex, globalMatIndex)
      this.packItemsIntoBatchedMeshes(batch, items, material, false)
    }
    if (fallbackItems.length > 0) {
      this.packFallbackItems(batch, fallbackItems)
    }
    this.repackMs += performance.now() - repackStarted
  }

  private packItemsIntoBatchedMeshes(
    batch: IfcRenderData,
    items: readonly PackedInstanceItem[],
    material: MeshStandardMaterial,
    colorBatched: boolean,
  ) {
    let chunkItems: PackedInstanceItem[] = []
    let chunkLocalGeoms = new Set<number>()
    let chunkVertices = 0
    let chunkIndices = 0

    const flush = () => {
      if (chunkItems.length === 0) return
      const mesh = new BatchedMesh(chunkItems.length, Math.max(1, chunkVertices), Math.max(1, chunkIndices), material)
      try {
        mesh.matrixAutoUpdate = false
        mesh.matrixWorldNeedsUpdate = true
        mesh.sortObjects = !isOpaque(material.opacity)

        const localToBatchedGeomId = new Map<number, number>()
        for (const item of chunkItems) {
          if (localToBatchedGeomId.has(item.localGeometryIndex)) continue
          const tight = createTightGeometry(batch, item.localGeometryIndex, true)
          try {
            const batchedGeometryId = mesh.addGeometry(tight)
            localToBatchedGeomId.set(item.localGeometryIndex, batchedGeometryId)
            this.batchedGeometryLookup.set(item.globalGeometryIndex, { mesh, batchedGeometryId })
          } finally {
            tight.dispose()
          }
        }

        const sourceInstanceIndices: number[] = []
        const matrix = new Matrix4()
        const color = new Color(1, 1, 1)
        for (const item of chunkItems) {
          const batchedGeometryId = localToBatchedGeomId.get(item.localGeometryIndex)
          if (batchedGeometryId === undefined) continue
          const drawId = mesh.addInstance(batchedGeometryId)
          matrix.fromArray(this.instMatrices.subarray(item.matrixOffset, item.matrixOffset + 16))
          mesh.setMatrixAt(drawId, matrix)
          if (colorBatched) {
            const mo = item.globalMaterialIndex * 4
            color.setRGB(
              this.materialRgba[mo] ?? 1,
              this.materialRgba[mo + 1] ?? 1,
              this.materialRgba[mo + 2] ?? 1,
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
          ...(colorBatched ? { colorBatched: true } : {}),
          visibility,
          geometryCount: localToBatchedGeomId.size,
        }
        this.groups.push(group)
        const indexBytesPerEl = chunkVertices <= MAX_BATCHED_VERTICES_16BIT ? 2 : 4
        this.repackedByteLength += chunkVertices * 3 * 4 + chunkIndices * indexBytesPerEl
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
  }

  private packFallbackItems(batch: IfcRenderData, items: readonly PackedInstanceItem[]) {
    const geomByLocal = new Map<number, BufferGeometry>()
    for (const item of items) {
      let geometry = geomByLocal.get(item.localGeometryIndex)
      if (geometry === undefined) {
        geometry = createTightGeometry(batch, item.localGeometryIndex, false)
        geomByLocal.set(item.localGeometryIndex, geometry)
        this.fallbackGeometries[item.globalGeometryIndex] = geometry
      }
      const material = this.materialForNonColorBatched(this.fallbackMaterialByIndex, item.globalMaterialIndex)
      const mesh = new Mesh(geometry, material)
      mesh.matrix.fromArray(this.instMatrices.subarray(item.matrixOffset, item.matrixOffset + 16))
      mesh.matrixAutoUpdate = false
      mesh.matrixWorldNeedsUpdate = true
      const entityIndex = this.instEntityIndices[item.globalInstanceIndex] ?? 0
      const expressID = Number(this.entityExpressIDs[entityIndex] ?? 0n)
      const group: ViewerFallbackGroup = {
        kind: 'fallback',
        mesh,
        material,
        instanceIndex: item.globalInstanceIndex,
        expressID,
        visible: true,
        geometryCount: 1,
      }
      this.fallbackItems.push(group)
      this.groups.push(group)
    }
  }

  /** Finalize lightweight render tables before computing workspace offset / root. */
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
    const worldFromModel = this.commonWorldFromModel ?? Float64Array.from([
      1, 0, 0, 0,
      0, 1, 0, 0,
      0, 0, 1, 0,
      0, 0, 0, 1,
    ])
    const modelBounds = this.modelBoundsBox.isEmpty()
      ? new Float32Array(6)
      : Float32Array.from([
          this.modelBoundsBox.min.x,
          this.modelBoundsBox.min.y,
          this.modelBoundsBox.min.z,
          this.modelBoundsBox.max.x,
          this.modelBoundsBox.max.y,
          this.modelBoundsBox.max.z,
        ])

    return {
      vertexStride: this.vertexStride,
      // Raw chunks were packed directly into BatchedMesh GPU buffers and released.
      vertexChunks: [],
      indexChunks: [],
      modelOrigin,
      worldFromModel,
      modelBounds,
      geometries: {
        count: geomCount,
        vertexOffsets: new Uint32Array(geomCount),
        vertexCounts: Uint32Array.from(this.geomVertexCounts),
        vertexChunkIndices: new Uint32Array(geomCount),
        indexOffsets: new Uint32Array(geomCount),
        indexCounts: Uint32Array.from(this.geomIndexCounts),
        indexChunkIndices: new Uint32Array(geomCount),
        representationItemIDs: BigUint64Array.from(this.geomRepresentationItemIDs),
        bounds: this.geomBounds.toTrimmed(),
      },
      instances: {
        count,
        geometryIndices: Uint32Array.from(this.instGeometryIndices),
        materialIndices: Uint32Array.from(this.instMaterialIndices),
        entityIndices: Uint32Array.from(this.instEntityIndices),
        matrices: this.instMatrices.toTrimmed(),
        flags: Uint8Array.from(this.instFlags),
      },
      batches: {
        count: this.batchFlags.length,
        geometryIndices: Uint32Array.from(this.batchGeometryIndices),
        materialIndices: Uint32Array.from(this.batchMaterialIndices),
        instanceOffsets: Uint32Array.from(this.batchInstanceOffsets),
        instanceCounts: Uint32Array.from(this.batchInstanceCounts),
        flags: Uint8Array.from(this.batchFlags),
      },
      materials: {
        count: materialNames.length,
        rgba: Float32Array.from(this.materialRgba),
        nameData,
        nameOffsets,
        name: (index: number) => materialNames[index],
      },
      entities: {
        expressIDs: BigUint64Array.from(this.entityExpressIDs),
        typeIDs: Uint16Array.from(this.entityTypeIDs),
      },
    }
  }

  /** Transfer ownership of all built GPU groups into a ViewerRenderResources instance. */
  finish(renderData: IfcRenderData, rootMatrix: Matrix4): ViewerRenderResources {
    if (this.disposed) throw new Error('StreamedRenderBuilder has been disposed')
    const perObjectCulling = renderData.instances.count <= LARGE_SCENE_INSTANCE_THRESHOLD
    for (const group of this.groups) {
      if (group.kind === 'batched') {
        group.mesh.perObjectFrustumCulled = perObjectCulling
      }
    }
    this.disposed = true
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

  /** Clean up all partially constructed GPU resources if streaming fails or aborts. */
  dispose(): void {
    if (this.disposed) return
    this.disposed = true
    for (const group of this.groups) {
      if (group.kind !== 'fallback') group.mesh.dispose()
    }
    for (const material of this.materials) material.dispose()
    for (const geometry of this.fallbackGeometries) geometry?.dispose()
    this.groups.length = 0
    this.fallbackItems.length = 0
    this.fallbackGeometries.length = 0
    this.materials.clear()
    this.colorBatchedMaterials.clear()
    this.batchedGeometryLookup.clear()
  }
}
