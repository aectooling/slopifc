import { Box3, Color, Matrix4, PerspectiveCamera, Plane, SRGBColorSpace, Vector3 } from 'three'
import { describe, expect, it } from 'vitest'
import type { IfcRenderData } from '@aectooling/slopifc-wasm'
import {
  COLOR_BATCH_MATERIAL_THRESHOLD,
  createViewerRenderResources,
  MAX_BATCHED_VERTICES_16BIT,
  rootTransformFromRenderData,
} from './batched-mesh-groups'
import { applyCameraClipping, cameraClippingBounds } from './camera-clipping'
import { StreamedRenderBuilder } from './stream-render-resources'

function makeBoxRenderData(options: {
  origin: [number, number, number]
  items: { expressID: bigint; tx: number; ty: number; tz: number; rgba: [number, number, number, number]; materialName?: string; vertexCount?: number }[]
}): IfcRenderData {
  const { origin, items } = options
  const positions: number[] = []
  const indices: number[] = []
  const vertexOffsets: number[] = []
  const vertexCounts: number[] = []
  const vertexChunkIndices: number[] = []
  const indexOffsets: number[] = []
  const indexCounts: number[] = []
  const indexChunkIndices: number[] = []
  const representationItemIDs: bigint[] = []
  const bounds: number[] = []

  const instGeom: number[] = []
  const instMat: number[] = []
  const instEnt: number[] = []
  const instMatrices: number[] = []
  const instFlags: number[] = []

  const batchGeom: number[] = []
  const batchMat: number[] = []
  const batchOff: number[] = []
  const batchCnt: number[] = []
  const batchFlags: number[] = []

  const matRgba: number[] = []
  const matNames: (string | undefined)[] = []
  const expressIDs: bigint[] = []
  const typeIDs: number[] = []

  let vCursor = 0
  let iCursor = 0
  for (let i = 0; i < items.length; i++) {
    const item = items[i]!
    const vc = item.vertexCount ?? 3
    vertexOffsets.push(vCursor)
    vertexCounts.push(vc)
    vertexChunkIndices.push(0)
    indexOffsets.push(iCursor)
    indexCounts.push(3)
    indexChunkIndices.push(0)
    representationItemIDs.push(item.expressID + 1000n)
    bounds.push(0, 0, 0, 1, 1, 1)

    for (let v = 0; v < vc; v++) {
      positions.push(v === 1 ? 1 : 0, v === 2 ? 1 : 0, 0)
    }
    indices.push(vCursor, vCursor + 1, vCursor + 2)
    vCursor += vc
    iCursor += 3

    matRgba.push(...item.rgba)
    matNames.push(item.materialName)
    expressIDs.push(item.expressID)
    typeIDs.push(1)

    instGeom.push(i)
    instMat.push(i)
    instEnt.push(i)
    instFlags.push(0)
    instMatrices.push(
      1, 0, 0, 0,
      0, 1, 0, 0,
      0, 0, 1, 0,
      item.tx, item.ty, item.tz, 1,
    )

    batchGeom.push(i)
    batchMat.push(i)
    batchOff.push(i)
    batchCnt.push(1)
    batchFlags.push(0)
  }

  const encoder = new TextEncoder()
  const nameOffsets = new Uint32Array(matNames.length + 1)
  const encoded = matNames.map((n, idx) => {
    const b = encoder.encode(n ?? '')
    nameOffsets[idx + 1] = nameOffsets[idx]! + b.length
    return b
  })
  const nameData = new Uint8Array(nameOffsets[nameOffsets.length - 1] ?? 0)
  encoded.forEach((b, idx) => nameData.set(b, nameOffsets[idx]!))

  return {
    vertexStride: 3,
    vertexChunks: [Float32Array.from(positions)],
    indexChunks: [Uint32Array.from(indices)],
    modelOrigin: Float64Array.from(origin),
    worldFromModel: Float64Array.from([
      1, 0, 0, 0,
      0, 1, 0, 0,
      0, 0, 1, 0,
      origin[0], origin[1], origin[2], 1,
    ]),
    modelBounds: Float32Array.from([0, 0, 0, 10, 10, 10]),
    geometries: {
      count: items.length,
      vertexOffsets: Uint32Array.from(vertexOffsets),
      vertexCounts: Uint32Array.from(vertexCounts),
      vertexChunkIndices: Uint32Array.from(vertexChunkIndices),
      indexOffsets: Uint32Array.from(indexOffsets),
      indexCounts: Uint32Array.from(indexCounts),
      indexChunkIndices: Uint32Array.from(indexChunkIndices),
      representationItemIDs: BigUint64Array.from(representationItemIDs),
      bounds: Float32Array.from(bounds),
    },
    instances: {
      count: items.length,
      geometryIndices: Uint32Array.from(instGeom),
      materialIndices: Uint32Array.from(instMat),
      entityIndices: Uint32Array.from(instEnt),
      matrices: Float32Array.from(instMatrices),
      flags: Uint8Array.from(instFlags),
    },
    batches: {
      count: items.length,
      geometryIndices: Uint32Array.from(batchGeom),
      materialIndices: Uint32Array.from(batchMat),
      instanceOffsets: Uint32Array.from(batchOff),
      instanceCounts: Uint32Array.from(batchCnt),
      flags: Uint8Array.from(batchFlags),
    },
    materials: {
      count: matNames.length,
      rgba: Float32Array.from(matRgba),
      nameData,
      nameOffsets,
      name: (i: number) => matNames[i],
    },
    entities: {
      expressIDs: BigUint64Array.from(expressIDs),
      typeIDs: Uint16Array.from(typeIDs),
    },
  }
}

describe('StreamedRenderBuilder and color-batched Uint16 BatchedMesh', () => {
  it('rebases distinct batch origins, deduplicates materials, releases raw chunks, and supports overlay extraction and appearance updates', () => {
    const batchA = makeBoxRenderData({
      origin: [100, 200, 0],
      items: [
        { expressID: 10n, tx: 1, ty: 2, tz: 3, rgba: [0.8, 0.2, 0.1, 1], materialName: 'Brick' },
        { expressID: 11n, tx: 4, ty: 5, tz: 6, rgba: [0.1, 0.4, 0.9, 0.5], materialName: 'Glass' },
      ],
    })
    const batchB = makeBoxRenderData({
      origin: [150, 250, 10],
      items: [
        // Same material as Brick in batchA; different origin (+50, +50, +10)
        { expressID: 20n, tx: 2, ty: 3, tz: 4, rgba: [0.8, 0.2, 0.1, 1], materialName: 'Brick' },
      ],
    })

    const builder = new StreamedRenderBuilder()
    builder.addBatch(batchA)
    builder.addBatch(batchB)
    const renderData = builder.buildRenderData()
    const root = rootTransformFromRenderData(renderData)
    const resources = builder.finish(renderData, root)

    try {
      // Raw chunks released; only lightweight metadata tables remain.
      expect(renderData.vertexChunks).toHaveLength(0)
      expect(renderData.indexChunks).toHaveLength(0)
      expect(renderData.materials.count).toBe(2)
      expect(renderData.instances.count).toBe(3)

      // Batch B instance matrix translation is rebased to Batch A's origin (+50, +50, +10).
      expect(renderData.instances.matrices[2 * 16 + 12]).toBeCloseTo(52)
      expect(renderData.instances.matrices[2 * 16 + 13]).toBeCloseTo(53)
      expect(renderData.instances.matrices[2 * 16 + 14]).toBeCloseTo(14)

      // Overlay geometry still extracts cleanly straight from BatchedMesh!
      const overlay = resources.createOverlayGeometry(2)
      expect(overlay).toBeDefined()
      expect(overlay!.getAttribute('position').count).toBe(3)
      expect(overlay!.getIndex()!.count).toBe(3)
      overlay!.dispose()

      // Picking, visibility, diagram colors, and selection work on single-draw static chunks.
      const opaqueGroup = resources.groups.find(g => g.kind === 'static' && g.colorBatched)
      expect(opaqueGroup).toBeDefined()
      const expectedBrick = new Color().setRGB(0.8, 0.2, 0.1, SRGBColorSpace)
      if (opaqueGroup?.kind === 'static') {
        expect(opaqueGroup.mesh.geometry.index?.array).toBeInstanceOf(Uint16Array)
        expect(opaqueGroup.mesh.geometry.getAttribute('aSlot')).toBeDefined()
        expect(opaqueGroup.slotData[0]).toBeCloseTo(expectedBrick.r)
        expect(opaqueGroup.slotData[1]).toBeCloseTo(expectedBrick.g)
        expect(opaqueGroup.slotData[2]).toBeCloseTo(expectedBrick.b)

        // Incremental selection marks green channel negative; clearing restores authored RGB.
        resources.setAppearance(new Map(), new Set(), new Set(), false, new Set([10]))
        expect(opaqueGroup.slotData[1]).toBe(-1)
        resources.setAppearance(new Map(), new Set(), new Set(), false, new Set())
        expect(opaqueGroup.slotData[0]).toBeCloseTo(expectedBrick.r)
        expect(opaqueGroup.slotData[1]).toBeCloseTo(expectedBrick.g)
        expect(opaqueGroup.slotData[2]).toBeCloseTo(expectedBrick.b)
      }

      // Visibility toggling succeeds and masks/restores triangle indices without throwing.
      expect(resources.setVisibleExpressIDs(new Set([10, 20]), false)).toBe(1)
    } finally {
      resources.dispose()
      expect(resources.groups).toHaveLength(0)
      expect(resources.worldMatrices.length).toBe(0)
    }
  })

  it('splits streamed batches past 65,535 vertices into Uint16 static chunks', () => {
    const batch = makeBoxRenderData({
      origin: [0, 0, 0],
      items: [
        { expressID: 1n, tx: 0, ty: 0, tz: 0, rgba: [0.5, 0.5, 0.5, 1], vertexCount: 40_000 },
        { expressID: 2n, tx: 5, ty: 0, tz: 0, rgba: [0.6, 0.4, 0.3, 1], vertexCount: 40_000 },
      ],
    })
    const builder = new StreamedRenderBuilder()
    builder.addBatch(batch)
    const renderData = builder.buildRenderData()
    const resources = builder.finish(renderData, new Matrix4())
    try {
      expect(MAX_BATCHED_VERTICES_16BIT).toBe(65_535)
      expect(resources.groups).toHaveLength(2)
      for (const group of resources.groups) {
        expect(group.kind).toBe('static')
        if (group.kind === 'static') {
          expect(group.mesh.geometry.index?.array).toBeInstanceOf(Uint16Array)
        }
      }
    } finally {
      resources.dispose()
    }
  })

  it('collapses many opaque materials into shared color-batched BatchedMesh in monolithic ViewerRenderResources', () => {
    const items = Array.from({ length: COLOR_BATCH_MATERIAL_THRESHOLD + 8 }, (_, idx) => ({
      expressID: BigInt(idx + 1),
      tx: idx * 2,
      ty: 0,
      tz: 0,
      rgba: [(idx % 10) / 10, 0.5, 0.5, 1] as [number, number, number, number],
      materialName: `Mat_${idx}`,
    }))
    const data = makeBoxRenderData({ origin: [0, 0, 0], items })
    const resources = createViewerRenderResources(data)
    try {
      // Instead of 40 separate BatchedMeshes/InstancedMeshes, collapsed into 1 color-batched BatchedMesh.
      expect(resources.groups).toHaveLength(1)
      const group = resources.groups[0]!
      expect(group.kind).toBe('batched')
      if (group.kind === 'batched') {
        expect(group.colorBatched).toBe(true)
        expect(group.sourceInstanceIndices).toHaveLength(items.length)
      }
    } finally {
      resources.dispose()
    }
  })

  it('supports live progressive attachToNewResources, appendStreamedBatch, and finalizeStream', () => {
    const batchA = makeBoxRenderData({
      origin: [100, 200, 0],
      items: [
        { expressID: 10n, tx: 1, ty: 2, tz: 3, rgba: [0.8, 0.2, 0.1, 1], materialName: 'Brick' },
      ],
    })
    const batchB = makeBoxRenderData({
      origin: [500, 600, 10],
      items: [
        { expressID: 20n, tx: 2, ty: 3, tz: 4, rgba: [0.1, 0.5, 0.9, 0.5], materialName: 'Glass' },
      ],
    })

    const builder = new StreamedRenderBuilder()
    builder.addBatch(batchA)
    const root = rootTransformFromRenderData(builder.liveRenderDataView())
    const resources = builder.attachToNewResources(root)
    let notifications = 0
    const unsub = resources.subscribeStream(() => { notifications++ })
    try {
      // Enable clipping before batch 2 arrives; batch 2's new material must inherit it.
      const plane = new Plane(new Vector3(0, -1, 0), 50)
      resources.setClipping(true, [plane])
      expect(resources.groups).toHaveLength(1)

      const delta = builder.addBatch(batchB)
      resources.appendStreamedBatch(delta, builder.liveRenderDataView())
      expect(notifications).toBe(1)
      expect(resources.groups).toHaveLength(2)
      expect(resources.worldMatrices.length).toBe(2 * 16)
      // Batch 2's mesh has its RTC matrixWorld updated immediately and inherits clipping.
      const secondGroup = resources.groups[1]!
      expect(secondGroup.material.clippingPlanes).toEqual([plane])
      expect(secondGroup.mesh.matrixWorld.elements[12]).not.toBe(0)

      const finalData = builder.buildRenderData()
      resources.finalizeStream(finalData)
      expect(notifications).toBe(2)
      expect(resources.shadowsEnabled).toBe(true)
    } finally {
      unsub()
      builder.dispose()
      resources.dispose()
    }
  })

  it('bounds perspective near/far depth ratio on city-scale scenes', () => {
    const camera = new PerspectiveCamera(42, 16 / 9, 0.1, 1000)
    // Camera hovering 200 m above a 15 km x 24 km city center (inside bounding box).
    camera.position.set(0, 200, 0)
    camera.lookAt(0, 0, -500)
    camera.updateMatrixWorld(true)
    const cityBounds = cameraClippingBounds(new Box3(new Vector3(-7500, 0, -12000), new Vector3(7500, 500, 12000)))
    applyCameraClipping(camera, cityBounds)
    expect(camera.far).toBeGreaterThan(10_000)
    // Depth ratio must stay <= 10,000 so 24-bit/32-bit depth buffers never z-fight at street level.
    expect(camera.far / camera.near).toBeLessThanOrEqual(10_000.01)
    expect(camera.near).toBeGreaterThanOrEqual(1)
  })
})
