import { Box3, Color, Matrix4, PerspectiveCamera, Plane, Ray, Raycaster, SRGBColorSpace, Vector3 } from 'three'
import { describe, expect, it } from 'vitest'
import { INSTANCE_FLAG_NO_INSTANCING, type IfcRenderData } from '@aectooling/slopifc-wasm'
import {
  COLOR_BATCH_MATERIAL_THRESHOLD,
  createViewerRenderResources,
  INSTANCE_REUSE_THRESHOLD,
  MAX_BATCHED_VERTICES_16BIT,
  rootTransformFromRenderData,
} from './batched-mesh-groups'
import { applyCameraClipping, cameraClippingBounds } from './camera-clipping'
import { federatedModel } from './clash-viewer'
import { viewerMaterial } from './material-colors'
import { hitFeatureEdges, snapHitFeatureEdge, toWorldFeatureEdges } from './measurement'
import { outlineBatches } from './outline-batches'
import { levelNameForExpressID } from './model-lookup'
import { isPlanExportSupported, planScene } from './plan-export'
import { BVH_INSTANCE_THRESHOLD, pickStaticChunksWithBvh, pickStreamingModel } from './raycast-bvh'
import { SectionOutlineController } from './section-outline-controller'
import { StreamedRenderBuilder } from './stream-render-resources'
import { createViewerSceneRefresh } from './viewer-scene-refresh'
import type { LoadedIfc, ViewerInstance, ViewerModel } from '../types'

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
  it.each([false, true])('classifies shared outlines after scale in both orders (streamed %s)', (streamed) => {
    const data = makeBoxRenderData({
      origin: [0, 0, 0],
      items: [
        { expressID: 100n, tx: 0, ty: 0, tz: 0, rgba: [1, 0, 0, 1] },
        { expressID: 200n, tx: 6, ty: 0, tz: 0, rgba: [0, 1, 0, 1] },
      ],
    })
    const fold = {
      ...data,
      vertexChunks: [Float32Array.of(0, 0, 0, 2, 0, 0, 0, 1, 0, 2, -1, 0.1)],
      indexChunks: [Uint32Array.of(0, 1, 2, 1, 0, 3)],
      geometries: {
        count: 1, vertexOffsets: Uint32Array.of(0), vertexCounts: Uint32Array.of(4), vertexChunkIndices: Uint32Array.of(0),
        indexOffsets: Uint32Array.of(0), indexCounts: Uint32Array.of(6), indexChunkIndices: Uint32Array.of(0),
        representationItemIDs: BigUint64Array.of(21n), bounds: Float32Array.of(0, -1, 0, 2, 1, 0.1),
      },
    }
    fold.instances.geometryIndices.fill(0)
    fold.batches.geometryIndices.fill(0)
    fold.instances.flags.fill(INSTANCE_FLAG_NO_INSTANCING)
    fold.batches.flags.fill(INSTANCE_FLAG_NO_INSTANCING)
    fold.instances.matrices[10] = 1.5
    fold.instances.matrices[26] = 5
    const builder = new StreamedRenderBuilder()
    if (streamed) builder.addBatch(fold)
    const resources = streamed ? builder.attachToNewResources(new Matrix4()) : createViewerRenderResources(fold, new Matrix4())
    try {
      const instances = [0, 1].map(instanceIndex => ({
        instanceIndex, geometryIndex: 0, expressID: 100 * (instanceIndex + 1), levelExpressID: null,
      }) as ViewerInstance)
      const model = { instances, levels: [], snapshot: { productStructure: [] }, renderResources: resources } as unknown as LoadedIfc
      const matrices = resources.worldMatrices.slice()
      for (const order of [instances, [...instances].reverse()]) {
        for (const item of order) {
          const positions = outlineBatches(model, [item])[0]!.positions
          const x = item.instanceIndex * 6
          const height = x === 0 ? Math.fround(0.15) : 0.5
          const a = [x, 0, 0], b = [x + 2, 0, 0], c = [x, 1, 0], d = [x + 2, -1, height]
          const segment = (u: number[], v: number[]) => [u.join(','), v.join(',')].sort().join('|')
          const expected = [segment(a, c), segment(b, c), segment(a, d), segment(b, d)]
          // Only the 5x occurrence crosses the 20 degree threshold.
          if (x === 6) expected.push(segment(a, b))
          const actual = []
          for (let i = 0; i < positions.length; i += 6) {
            actual.push(segment([...positions.slice(i, i + 3)], [...positions.slice(i + 3, i + 6)]))
          }
          expect(actual.sort()).toEqual(expected.sort())
        }
      }
      expect(resources.worldMatrices).toEqual(matrices)
    } finally {
      resources.dispose()
    }
  })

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

      // Picking, visibility, diagram colors, and selection work on single-draw static chunks
      // sharing one global StaticSlotAtlas & one shared static material.
      const opaqueGroup = resources.groups.find(g => g.kind === 'static' && g.colorBatched)
      expect(opaqueGroup).toBeDefined()
      const expectedBrick = new Color().setRGB(0.8, 0.2, 0.1, SRGBColorSpace)
      if (opaqueGroup?.kind === 'static') {
        expect(opaqueGroup.mesh.geometry.index?.array).toBeInstanceOf(Uint16Array)
        expect(opaqueGroup.mesh.geometry.getAttribute('aSlot')).toBeDefined()
        const o = opaqueGroup.slotBase * 4
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedBrick.r)
        expect(opaqueGroup.slotAtlas.data[o + 1]).toBeCloseTo(expectedBrick.g)
        expect(opaqueGroup.slotAtlas.data[o + 2]).toBeCloseTo(expectedBrick.b)
        expect(opaqueGroup.slotAtlas.data[o + 3]).toBe(1)

        // Incremental selection marks green channel negative; clearing restores authored RGB.
        resources.setAppearance(new Map(), new Set(), new Set(), false, new Set([10]))
        expect(opaqueGroup.slotAtlas.data[o + 1]).toBe(-1)

        // Changing Material lens diagram colors WHILE an element is selected must repaint
        // unselected slots instead of hitting the selection-only fast path (Opus H1 / Astra M2).
        const brickInfo = viewerMaterial(renderData, 0)
        const diagramHex = '#11aa44'
        const expectedDiagram = new Color(diagramHex)
        resources.setMaterialDiagramColors(new Map([[brickInfo.key, diagramHex]]))
        // Selected slot #10 keeps green=-1 but gets updated diagram R/B; slot #20 gets diagram RGB.
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedDiagram.r)
        expect(opaqueGroup.slotAtlas.data[o + 1]).toBe(-1)
        expect(opaqueGroup.slotAtlas.data[o + 2]).toBeCloseTo(expectedDiagram.b)
        const o2 = (opaqueGroup.slotBase + 1) * 4
        expect(opaqueGroup.slotAtlas.data[o2]).toBeCloseTo(expectedDiagram.r)
        expect(opaqueGroup.slotAtlas.data[o2 + 1]).toBeCloseTo(expectedDiagram.g)
        expect(opaqueGroup.slotAtlas.data[o2 + 2]).toBeCloseTo(expectedDiagram.b)

        // Restore original colors & clear selection.
        resources.setMaterialDiagramColors(null)
        resources.setAppearance(new Map(), new Set(), new Set(), false, new Set())
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedBrick.r)
        expect(opaqueGroup.slotAtlas.data[o + 1]).toBeCloseTo(expectedBrick.g)
        expect(opaqueGroup.slotAtlas.data[o + 2]).toBeCloseTo(expectedBrick.b)

        // Ghosting creates a zero-copy ghostMesh sharing geometry, hides opaque mesh when all
        // slots are ghosted, and keeps slots pickable via raycast (Opus H3/M1/M3, Astra M1/H5).
        // Static chunks also get an atlas-aware customDepthMaterial + onBeforeShadow flush (Opus S1/R3, Astra N6),
        // and ONLY the ghost veil material (never the opaque static material) is tagged isStaticGhost (Opus R1/Astra N3).
        expect(opaqueGroup.material.userData.isStaticGhost).toBeUndefined()
        expect(opaqueGroup.mesh.customDepthMaterial).toBeDefined()
        // Verify onBeforeShadow actually flushes dirty atlas rows (not just Object3D's no-op prototype).
        let flushedRows = 0
        const stubRenderer = {
          copyTextureToTexture: () => { flushedRows++ },
        } as unknown as import('three').WebGLRenderer
        opaqueGroup.mesh.onBeforeShadow(stubRenderer, null as never, null as never, null as never, opaqueGroup.mesh.geometry, opaqueGroup.mesh.customDepthMaterial!, null as never)
        opaqueGroup.slotAtlas.writeSlotAlpha(opaqueGroup.slotBase, 0.5)
        opaqueGroup.mesh.onBeforeShadow(stubRenderer, null as never, null as never, null as never, opaqueGroup.mesh.geometry, opaqueGroup.mesh.customDepthMaterial!, null as never)
        expect(flushedRows).toBe(1)
        opaqueGroup.slotAtlas.writeSlotAlpha(opaqueGroup.slotBase, 1)
        // Static chunk positions are quantized to normalized Uint16Array (-50% VRAM) and promote cleanly on Explode.
        const posAttr = opaqueGroup.mesh.geometry.getAttribute('position')
        expect(posAttr.array).toBeInstanceOf(Uint16Array)
        expect(posAttr.normalized).toBe(true)
        resources.setVerticalOffsets(new Map([[10, 5]]))
        const promotedAttr = opaqueGroup.mesh.geometry.getAttribute('position')
        expect(promotedAttr.array).toBeInstanceOf(Float32Array)
        expect(promotedAttr.normalized).toBe(false)
        resources.setVerticalOffsets(new Map())
        const mutableGhosted = new Set([10, 20])
        resources.setAppearance(new Map(), new Set(), mutableGhosted, false, new Set())
        expect(opaqueGroup.mesh.visible).toBe(false)
        expect(opaqueGroup.ghostMesh).toBeDefined()
        expect(opaqueGroup.ghostMesh?.visible).toBe(true)
        expect((opaqueGroup.ghostMesh?.material as { userData?: Record<string, unknown> })?.userData?.isStaticGhost).toBe(true)
        expect(opaqueGroup.ghostMesh?.geometry).toBe(opaqueGroup.mesh.geometry)
        expect(resources.hasStaticGhostSupport(0)).toBe(true)
        // Mutating the caller's Set in place (clear or replace) must still repaint (Astra M2).
        mutableGhosted.clear()
        resources.setAppearance(new Map(), new Set(), mutableGhosted, false, new Set())
        expect(opaqueGroup.mesh.visible).toBe(true)
        expect(opaqueGroup.ghostMesh?.visible).toBe(false)
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedBrick.r)
        mutableGhosted.add(10)
        resources.setAppearance(new Map(), new Set(), mutableGhosted, false, new Set())
        expect(opaqueGroup.slotAtlas.data[o]).toBe(-1)
        mutableGhosted.delete(10)
        mutableGhosted.add(20)
        resources.setAppearance(new Map(), new Set(), mutableGhosted, false, new Set())
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedBrick.r)
        expect(opaqueGroup.slotAtlas.data[o2]).toBe(-1)
        // Same-size mutation on a >2,048-entry Set must also trigger repaint (Astra M2).
        const largeGhosted = new Set<number>([10])
        for (let k = 0; k < 2048; k++) largeGhosted.add(50000 + k)
        resources.setAppearance(new Map(), new Set(), largeGhosted, false, new Set())
        expect(opaqueGroup.slotAtlas.data[o]).toBe(-1)
        expect(opaqueGroup.slotAtlas.data[o2]).toBeCloseTo(expectedBrick.r)
        largeGhosted.delete(10)
        largeGhosted.add(20)
        resources.setAppearance(new Map(), new Set(), largeGhosted, false, new Set())
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedBrick.r)
        expect(opaqueGroup.slotAtlas.data[o2]).toBe(-1)
        // Entering/exiting an active empty compare Map must not be conflated with undefined (Astra M2).
        resources.setMaterialDiagramColors(new Map([[brickInfo.key, diagramHex]]))
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedDiagram.r)
        resources.setAppearance(new Map(), new Set(), new Set(), false, new Set(), new Map())
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedBrick.r)
        resources.setAppearance(new Map(), new Set(), new Set(), false, new Set(), undefined)
        expect(opaqueGroup.slotAtlas.data[o]).toBeCloseTo(expectedDiagram.r)
        resources.setMaterialDiagramColors(null)
        resources.setAppearance(new Map(), new Set(), new Set(), false, new Set())
        expect(opaqueGroup.mesh.visible).toBe(true)
        expect(opaqueGroup.ghostMesh?.visible).toBe(false)
      }

      // Visibility toggling updates slot alpha + mesh.visible cleanly without mutating index buffers.
      expect(resources.setVisibleExpressIDs(new Set([10, 20]), false)).toBe(1)
      if (opaqueGroup?.kind === 'static') {
        expect(resources.setVisibleExpressIDs(new Set(), false)).toBe(2)
        expect(opaqueGroup.mesh.visible).toBe(false)
        expect(opaqueGroup.slotAtlas.data[opaqueGroup.slotBase * 4 + 3]).toBe(0)
        expect(resources.setVisibleExpressIDs(new Set([10, 20]), false)).toBe(2)
        expect(opaqueGroup.mesh.visible).toBe(true)
        expect(opaqueGroup.slotAtlas.data[opaqueGroup.slotBase * 4 + 3]).toBe(1)
      }
    } finally {
      resources.dispose()
      expect(resources.groups).toHaveLength(0)
      expect(resources.worldMatrices.length).toBe(0)
    }
  })

  it('splits streamed batches past 65,535 vertices into Uint16 static chunks sharing one material and atlas', () => {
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
      const [first, second] = resources.groups
      expect(first?.kind).toBe('static')
      expect(second?.kind).toBe('static')
      if (first?.kind === 'static' && second?.kind === 'static') {
        expect(first.mesh.geometry.index?.array).toBeInstanceOf(Uint16Array)
        expect(second.mesh.geometry.index?.array).toBeInstanceOf(Uint16Array)
        // Both chunks share the exact same MeshStandardMaterial and StaticSlotAtlas.
        expect(first.material).toBe(second.material)
        expect(first.slotAtlas).toBe(second.slotAtlas)
        expect(first.slotBase).toBe(0)
        expect(second.slotBase).toBe(1)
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

  it('picks and highlights any mesh kind while batches still stream, and only what is drawn', () => {
    const row = (y: number, count: number, rgba: [number, number, number, number], first: bigint) => makeBoxRenderData({
      origin: [100, 200, 0],
      items: Array.from({ length: count }, (_, i) => ({ expressID: first + BigInt(i), tx: i * 1.5, ty: y, tz: i % 3, rgba, materialName: `m${y}` })),
    })
    const reused = row(4, INSTANCE_REUSE_THRESHOLD, [0.5, 0.5, 0.5, 1], 400n)
    const instanced = { ...reused, batches: { ...reused.batches, count: 1 } }
    instanced.batches.instanceCounts[0] = INSTANCE_REUSE_THRESHOLD
    instanced.instances.geometryIndices.fill(0)
    instanced.instances.materialIndices.fill(0)
    const fallback = row(6, 3, [0.5, 0.5, 0.5, 1], 600n)
    fallback.batches.flags.fill(INSTANCE_FLAG_NO_INSTANCING)

    const builder = new StreamedRenderBuilder()
    builder.addBatch(row(0, 4, [0.8, 0.2, 0.1, 1], 100n))
    const resources = builder.attachToNewResources(rootTransformFromRenderData(builder.liveRenderDataView()))
    const model = { streaming: true, renderResources: resources, instances: [], sceneRenderData: builder.liveRenderDataView() } as unknown as LoadedIfc
    const append = (delta: ReturnType<StreamedRenderBuilder['addBatch']>) => {
      model.sceneRenderData = builder.liveRenderDataView()
      resources.appendStreamedBatch(delta, model.sceneRenderData)
    }
    try {
      for (const batch of [row(2, 4, [0.1, 0.5, 0.9, 0.5], 200n), instanced, fallback]) append(builder.addBatch(batch))
      expect(new Set(resources.groups.map(group => group.kind))).toEqual(new Set(['static', 'batched', 'instanced', 'fallback']))

      // Slanted rays over the whole scene agree with Three's exact raycast of every mesh.
      const box = new Box3().setFromObject(resources.group)
      const direction = new Vector3(0.2, -1, 0.1).normalize()
      const raycaster = new Raycaster()
      const picked = new Set<number>()
      for (let x = box.min.x - 1; x < box.max.x + 1; x += 0.21) for (let z = box.min.z - 1; z < box.max.z + 1; z += 0.21) {
        raycaster.set(new Vector3(x, box.max.y + 5, z), direction)
        const exact = raycaster.intersectObjects(resources.groups.map(group => group.mesh), false)[0]
        const result = pickStreamingModel(model, raycaster.ray, false, [])
        expect(result?.solid?.expressID).toBe(exact && resources.getExpressIDForIntersection(exact))
        if (result?.solid) { picked.add(result.solid.expressID); expect(result.solid.distance).toBe(exact!.distance) }
      }
      for (const id of [100, 200, 400, 600]) expect(picked).toContain(id)

      // An element waiting in a tile that is not drawn yet is not picked; it is once its tile arrives.
      append(builder.addBatch(row(8, 1, [0.8, 0.2, 0.1, 1], 800n)))
      const over = new Ray(new Vector3(100.2, 50, -208.2), new Vector3(0, -1, 0))
      expect(pickStreamingModel(model, over, false, [])?.solid).toBeNull()
      append(builder.flushPendingTiles()!)
      expect(pickStreamingModel(model, over, false, [])?.solid?.expressID).toBe(800)
      expect(pickStreamingModel(model, over, true, [new Plane(new Vector3(0, -1, 0), -10)])?.solid).toBeNull()

      // Highlighting without the slot index writes what a full repaint writes, for elements already drawn and later ones.
      const colors = () => resources.groups.flatMap(group => group.kind === 'static' ? [...group.slotAtlas.data]
        : group.kind === 'instanced' ? [...group.mesh.instanceColor?.array ?? []] : [])
      const select = (dimmed: number[], ...ids: number[]) => resources.setAppearance(new Map(), new Set(dimmed), new Set(), false, new Set(ids))
      select([], 101)
      select([], 101, 401, 800)
      const incremental = colors()
      select([102], 101, 401, 800)
      select([], 101, 401, 800)
      expect(incremental).toEqual(colors())
      select([])
      expect(colors()).not.toEqual(incremental)
    } finally {
      builder.dispose()
      resources.dispose()
    }
  })

  it.each(['static', 'batched', 'instanced', 'fallback'] as const)('picks a %s mesh by its drawn edges, not by the source geometry it was rounded from', kind => {
    const batch = (origin: number) => {
      const data = makeBoxRenderData({
        origin: [origin, 0, 0],
        items: Array.from({ length: INSTANCE_REUSE_THRESHOLD }, (_, i) => ({
          expressID: 10n + BigInt(i), tx: 0.02 + i * 1.50007, ty: 0, tz: 0, rgba: [0.5, 0.5, 0.5, kind === 'batched' ? 0.5 : 1] as [number, number, number, number], materialName: 'm',
        })),
      })
      // The box of the triangle that is drawn: flat, with no slack for a rounded vertex.
      data.geometries.bounds!.forEach((_, i, all) => { if (i % 6 === 5) all[i] = 0 })
      if (kind === 'instanced') {
        data.batches.instanceCounts[0] = data.instances.count
        data.instances.geometryIndices.fill(0)
        data.instances.materialIndices.fill(0)
      }
      if (kind === 'fallback') data.batches.flags.fill(INSTANCE_FLAG_NO_INSTANCING)
      return kind === 'instanced' ? { ...data, batches: { ...data.batches, count: 1 } } : data
    }
    // Near the first batch; 1000 km away, where a Float32 world matrix is centimetres off; and 10 km away but moved back by the root.
    for (const [origin, root] of [[0, 0], [1_000_000, 0], [10_000, -10_000]] as const) {
      const builder = new StreamedRenderBuilder()
      builder.addBatch(makeBoxRenderData({ origin: [0, 0, 0], items: [{ expressID: 1n, tx: -50, ty: 0, tz: 0, rgba: [0.8, 0.2, 0.1, 1], materialName: 'first' }] }))
      const resources = builder.attachToNewResources(new Matrix4().makeTranslation(root, 0, 0))
      const model = { streaming: true, renderResources: resources, instances: [], sceneRenderData: builder.liveRenderDataView() } as unknown as LoadedIfc
      try {
        for (const delta of [builder.addBatch(batch(origin)), builder.flushPendingTiles()]) {
          if (!delta) continue
          model.sceneRenderData = builder.liveRenderDataView()
          resources.appendStreamedBatch(delta, model.sceneRenderData)
        }
        expect(resources.groups.some(group => group.kind === kind)).toBe(true)
        const raycaster = new Raycaster()
        const seen = { hit: 0, miss: 0 }
        for (let i = 0; i < 8; i++) for (const step of [0.05, 0.01, 1e-4, 1e-5, 1e-6, 0]) for (const side of [-1, 1]) {
          raycaster.set(new Vector3(origin + root + 0.02 + i * 1.50007 + side * step, 0.5, -1), new Vector3(0, 0, 1))
          const exact = raycaster.intersectObjects(resources.groups.map(group => group.mesh), false)[0]
          const solid = pickStreamingModel(model, raycaster.ray, false, [])?.solid
          expect(solid?.expressID).toBe(exact && resources.getExpressIDForIntersection(exact))
          expect(solid?.distance).toBe(exact?.distance)
          seen[exact ? 'hit' : 'miss']++
        }
        expect(Math.min(seen.hit, seen.miss)).toBeGreaterThan(0)
      } finally {
        builder.dispose()
        resources.dispose()
      }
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

  it('preserves InstancedMesh for heavily reused opaque batches in StreamedRenderBuilder (Astra H6)', () => {
    const count = INSTANCE_REUSE_THRESHOLD
    const matrices = new Float32Array(count * 16)
    const entIndices = new Uint32Array(count)
    const expressIDs = new BigUint64Array(count)
    const typeIDs = new Uint16Array(count)
    for (let i = 0; i < count; i++) {
      matrices.set([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, i * 2, 0, 0, 1], i * 16)
      entIndices[i] = i
      expressIDs[i] = BigInt(100 + i)
      typeIDs[i] = 1
    }
    const batch: IfcRenderData = {
      vertexStride: 3,
      vertexChunks: [Float32Array.from([0, 0, 0, 1, 0, 0, 0, 1, 0])],
      indexChunks: [Uint32Array.from([0, 1, 2])],
      modelOrigin: Float64Array.from([0, 0, 0]),
      worldFromModel: Float64Array.from([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]),
      modelBounds: Float32Array.from([0, 0, 0, 40, 2, 2]),
      geometries: {
        count: 1,
        vertexOffsets: Uint32Array.from([0]),
        vertexCounts: Uint32Array.from([3]),
        vertexChunkIndices: Uint32Array.from([0]),
        indexOffsets: Uint32Array.from([0]),
        indexCounts: Uint32Array.from([3]),
        indexChunkIndices: Uint32Array.from([0]),
        representationItemIDs: BigUint64Array.from([500n]),
        bounds: Float32Array.from([0, 0, 0, 1, 1, 1]),
      },
      instances: {
        count,
        geometryIndices: new Uint32Array(count),
        materialIndices: new Uint32Array(count),
        entityIndices: entIndices,
        matrices,
        flags: new Uint8Array(count),
      },
      batches: {
        count: 1,
        geometryIndices: Uint32Array.from([0]),
        materialIndices: Uint32Array.from([0]),
        instanceOffsets: Uint32Array.from([0]),
        instanceCounts: Uint32Array.from([count]),
        flags: Uint8Array.from([0]),
      },
      materials: {
        count: 1,
        rgba: Float32Array.from([0.7, 0.7, 0.7, 1]),
        nameData: new Uint8Array(0),
        nameOffsets: Uint32Array.from([0, 0]),
        name: () => 'Concrete',
      },
      entities: { expressIDs, typeIDs },
    }
    const builder = new StreamedRenderBuilder()
    builder.addBatch(batch)
    const renderData = builder.buildRenderData()
    const resources = builder.finish(renderData, new Matrix4())
    try {
      expect(resources.groups).toHaveLength(1)
      const group = resources.groups[0]!
      expect(group.kind).toBe('instanced')
      if (group.kind === 'instanced') {
        // N4: finite drawRange.count so compare-ghost triangle counting works.
        expect(group.mesh.geometry.drawRange.count).toBe(3)
        // N1: isolate -> vertical offset -> restore must refresh boundingSphere so restored distant instances stay pickable.
        resources.setVisibleExpressIDs(new Set([100]), false)
        resources.setVerticalOffsets(new Map([[100, 5]]))
        resources.setVisibleExpressIDs(new Set(Array.from({ length: count }, (_, i) => 100 + i)), true)
        const raycaster = new Raycaster(new Vector3((count - 1) * 2 + 0.2, 0.2, 5), new Vector3(0, 0, -1))
        const hits = raycaster.intersectObject(group.mesh, false)
        expect(hits.length).toBeGreaterThan(0)
        expect(resources.getExpressIDForIntersection(hits[0]!)).toBe(100 + count - 1)
      }
    } finally {
      resources.dispose()
    }
  })

  it('buckets rotated placements using transformed AABB center and picks ghosted/large-ID slots in BVH and Three.js', () => {
    const largeId = 3_000_000_005 // > 2^31 - 1 (would overflow Int32Array)
    const items = Array.from({ length: BVH_INSTANCE_THRESHOLD }, (_, i) => ({
      expressID: BigInt(i === 0 ? largeId : 1000 + i),
      tx: i === 0 ? 10 : i === 2 ? 200 : 500 + (i % 50) * 5,
      ty: 0,
      tz: 0,
      rgba: [0.5, 0.5, 0.5, 1] as [number, number, number, number],
      materialName: 'Concrete',
    }))
    const batch = makeBoxRenderData({ origin: [0, 0, 0], items })
    // Rotate item 1 (at tx=505) by 180 deg around Z with bounds [0..1000], shifting its transformed center negative.
    batch.geometries.bounds![1 * 6 + 3] = 1000
    batch.instances.matrices[1 * 16 + 0] = -1
    batch.instances.matrices[1 * 16 + 5] = -1

    const builder = new StreamedRenderBuilder()
    builder.addBatch(batch)
    const renderData = builder.buildRenderData()
    const resources = builder.finish(renderData, new Matrix4())
    try {
      // Rotated item 1's center is at x = 505 - 500 = 5 (tileX = 0), NOT x = 505 + 500 = 1005 (tileX = 1).
      const staticGroups = resources.groups.filter((g) => g.kind === 'static')
      expect(staticGroups.every((g) => (g.batchOffset?.[0] ?? 0) === 0)).toBe(true)

      const instances: ViewerInstance[] = items.map((item, i) => ({
        key: `${item.expressID}-${i}`,
        expressID: Number(item.expressID),
        entityIndex: i,
        category: 'IFCWALL',
        levelExpressID: null,
        geometryIndex: i,
        instanceIndex: i,
        minX: item.tx,
        maxX: item.tx + 1,
        minElevation: item.ty,
        maxElevation: item.ty + 1,
        minZ: item.tz - 0.1,
        maxZ: item.tz + 0.1,
        opacity: 1,
      }))
      const fakeModel = { streaming: false, renderResources: resources, instances } as unknown as LoadedIfc

      // Ray hitting item 0 (expressID > 2^31) at z=0 from z=5 (distance = 5).
      const ray = new Ray(new Vector3(10.2, 0.2, 5), new Vector3(0, 0, -1))
      const solidHit = pickStaticChunksWithBvh(fakeModel, ray, false, [], false, 0.1, 100)
      expect(solidHit?.solid?.expressID).toBe(largeId)

      // Also pick an item AWAY from the chunk's quantization origin (tx=200 inside [10..745])
      // so removing posScale or dequantization breaks picking and overlay extraction (Astra #1/Opus #1/#6).
      const midIndex = 2 // unique tx = 200
      const midRay = new Ray(new Vector3(200.2, 0.2, 5), new Vector3(0, 0, -1))
      const midHit = pickStaticChunksWithBvh(fakeModel, midRay, false, [], false, 0.1, 100)
      expect(midHit?.solid?.expressID).toBe(1000 + midIndex)
      const overlayGeom = resources.createOverlayGeometry(midIndex)
      expect(overlayGeom).toBeDefined()
      const ovPos = overlayGeom!.getAttribute('position')
      expect(ovPos.getX(1)).toBeCloseTo(1, 1)
      overlayGeom?.dispose()

      // Pick -> Explode -> Collapse -> Pick must keep BVH picking working after lazy Float32 promotion (Astra #1 / Opus #1).
      resources.setVerticalOffsets(new Map([[1000 + midIndex, 4]]))
      resources.setVerticalOffsets(new Map())
      const postExplodeHit = pickStaticChunksWithBvh(fakeModel, midRay, false, [], false, 0.1, 100)
      expect(postExplodeHit?.solid?.expressID).toBe(1000 + midIndex)

      // Camera near/far bounds reject hits outside [near, far].
      const clippedNear = pickStaticChunksWithBvh(fakeModel, ray, false, [], false, 10, 100)
      expect(clippedNear?.solid).toBeNull()
      const clippedFar = pickStaticChunksWithBvh(fakeModel, ray, false, [], false, 0.1, 2)
      expect(clippedFar?.solid).toBeNull()

      // Ghosting item 0 keeps it pickable as a veiled hit in BVH AND via Three.js Raycaster + getExpressIDForIntersection.
      resources.setAppearance(new Map(), new Set(), new Set([largeId]), false, new Set())
      const ghostHit = pickStaticChunksWithBvh(fakeModel, ray, false, [], false, 0.1, 100)
      expect(ghostHit?.solid).toBeNull()
      expect(ghostHit?.veiled?.expressID).toBe(largeId)
      expect(ghostHit?.veiled?.seeThrough).toBe(true)

      const raycaster = new Raycaster(ray.origin.clone(), ray.direction.clone(), 0.1, 100)
      const meshHits = raycaster.intersectObjects(staticGroups.map(g => g.mesh), false)
      expect(meshHits.length).toBeGreaterThan(0)
      expect(resources.getExpressIDForIntersection(meshHits[0]!)).toBe(largeId)

      // Hiding item 0 suppresses hits from BOTH BVH and Three.js Raycaster.
      const allExceptFirst = new Set(instances.slice(1).map(i => i.expressID))
      resources.setVisibleExpressIDs(allExceptFirst, false)
      expect(pickStaticChunksWithBvh(fakeModel, ray, false, [], false, 0.1, 100)?.veiled).toBeNull()
      const hiddenMeshHits = raycaster.intersectObjects(staticGroups.map(g => g.mesh), false)
      expect(hiddenMeshHits.some(h => resources.getExpressIDForIntersection(h) === largeId)).toBe(false)
    } finally {
      resources.dispose()
    }
  })

  it('guards chunk-less streamed renderData in scene refresh, plan export, clash viewer, section outlines, and updates renamed storey lookup', () => {
    const batch = makeBoxRenderData({
      origin: [0, 0, 0],
      items: [{ expressID: 10n, tx: 0, ty: 0, tz: 0, rgba: [0.5, 0.5, 0.5, 1], materialName: 'Brick' }],
    })
    const builder = new StreamedRenderBuilder()
    builder.addBatch(batch)
    const renderData = builder.buildRenderData()
    const resources = builder.finish(renderData, new Matrix4())
    const sections = new SectionOutlineController(renderData, new Matrix4())
    try {
      const level = { expressID: 42, name: 'Level 1', elevation: 0 }
      const model = {
        name: 'MegaCity.ifc',
        sceneRenderData: renderData,
        renderResources: resources,
        sectionOutlines: sections,
        snapshot: { renderData: undefined, levels: [], grids: [], typeNames: new Map() },
        instances: [],
        levels: [level],
        grids: [],
        datumRevision: 0,
      } as unknown as LoadedIfc
      const entry = {
        id: 'm1',
        model,
        visible: true,
        hidden: new Set<number>(),
        isolated: null,
        sceneVersion: 0,
      } as unknown as ViewerModel

      // C1/H1: scene refresh refuses chunk-less streamed models.
      expect(createViewerSceneRefresh(model, () => true, () => {})).toBeUndefined()
      // H2: plan export helper reports unsupported and planScene/federatedModel throw clear errors.
      expect(isPlanExportSupported(model)).toBe(false)
      expect(() => planScene(entry, 'building', false, null)).toThrow(/large streamed models/i)
      expect(() => federatedModel(entry, 0, 'digest')).toThrow(/large streamed model/i)
      // M7/M4: section outline controller emits an explicit error status instead of silent ready/[].
      let outlineStatus: string | undefined
      sections.subscribe((res) => { outlineStatus = res.status })
      sections.request([new Plane(new Vector3(0, -1, 0), 1)], new Set([10]))
      expect(outlineStatus).toBe('error')

      // M6: storey rename updates levelNameForExpressID immediately.
      expect(levelNameForExpressID(model, 42)).toBe('Level 1')
      level.name = 'Ground Floor'
      model.datumRevision = 1
      expect(levelNameForExpressID(model, 42)).toBe('Ground Floor')
    } finally {
      sections.dispose()
      resources.dispose()
    }
  })

  it('restores deferred hidden groups when setVisibleExpressIDs is called with allVisible=true (Opus R2/Astra N2)', () => {
    const primary = makeBoxRenderData({
      origin: [0, 0, 0],
      items: [{ expressID: 10n, tx: 0, ty: 0, tz: 0, rgba: [0.5, 0.5, 0.5, 1], materialName: 'Wall' }],
    })
    const deferred = makeBoxRenderData({
      origin: [0, 0, 0],
      items: [{ expressID: 20n, tx: 10, ty: 0, tz: 0, rgba: [0.4, 0.6, 0.8, 1], materialName: 'Zone' }],
    })
    const builder = new StreamedRenderBuilder()
    builder.addBatch(primary)
    const root = rootTransformFromRenderData(builder.liveRenderDataView())
    const resources = builder.attachToNewResources(root)
    try {
      const deltas = [builder.addBatch(deferred)]
      const tail = builder.flushPendingTiles()
      if (tail !== null) deltas.push(tail)
      // Simulate deferred analytical/void batch appended pre-hidden.
      for (const delta of deltas) {
        for (const group of delta.groups) {
          if (group.kind === 'static') {
            group.visibility.fill(0)
            group.visibleCount = 0
            group.mesh.visible = false
            for (let s = 0; s < group.sourceInstanceIndices.length; s++) {
              group.slotAtlas.writeSlot(group.slotBase + s, 0, 0, 0, 0)
            }
          }
        }
        resources.appendStreamedBatch(delta, builder.liveRenderDataView())
      }
      const deferredGroup = deltas.flatMap((d) => d.groups).find((g) => g.kind === 'static')
      expect(deferredGroup).toBeDefined()
      expect(deferredGroup?.mesh.visible).toBe(false)
      // Even when every product is eligible (allVisible = true), the deferred group must unhide!
      expect(resources.setVisibleExpressIDs(new Set([10, 20]), true)).toBeGreaterThan(0)
      expect(deferredGroup?.mesh.visible).toBe(true)
    } finally {
      builder.dispose()
      resources.dispose()
    }
  })

  it('draws distant quantized chunks from the coarse index range, for ghosts and after Explode too', () => {
    // Helper: emit a closed 3D solid box subdivided 8x8 per face (768 outward CCW triangles).
    const emitSubdividedBox = (
      x0: number, y0: number, z0: number,
      x1: number, y1: number, z1: number,
      posOut: number[], idxOut: number[],
    ) => {
      const addQuadFace = (
        ax: number, ay: number, az: number,
        ux: number, uy: number, uz: number,
        vx: number, vy: number, vz: number,
      ) => {
        const base = posOut.length / 3
        for (let j = 0; j <= 8; j++) {
          const fv = j / 8
          for (let i = 0; i <= 8; i++) {
            const fu = i / 8
            posOut.push(ax + ux * fu + vx * fv, ay + uy * fu + vy * fv, az + uz * fu + vz * fv)
          }
        }
        for (let j = 0; j < 8; j++) {
          for (let i = 0; i < 8; i++) {
            const a = base + j * 9 + i
            const b = a + 1
            const c = a + 10
            const d = a + 9
            idxOut.push(a, b, c, a, c, d)
          }
        }
      }
      const dx = x1 - x0, dy = y1 - y0, dz = z1 - z0
      addQuadFace(x0, y0, z1, dx, 0, 0, 0, dy, 0) // +Z
      addQuadFace(x0, y1, z0, dx, 0, 0, 0, -dy, 0) // -Z
      addQuadFace(x1, y0, z0, 0, dy, 0, 0, 0, dz) // +X
      addQuadFace(x0, y1, z0, 0, -dy, 0, 0, 0, dz) // -X
      addQuadFace(x0, y1, z0, 0, 0, dz, dx, 0, 0) // +Y
      addQuadFace(x0, y0, z0, dx, 0, 0, 0, 0, dz) // -Y
    }

    // 40 compact solid buildings (20x20x30 m) + 1 larger solid building (60x60x90 m)
    // + 1 rotated 45-degree thin wall (30 x 0.2 x 3 m).
    const compactCount = 40
    const totalCount = compactCount + 2
    const posList: number[] = []
    const idxList: number[] = []
    const vOffsets = new Uint32Array(totalCount)
    const vCounts = new Uint32Array(totalCount)
    const iOffsets = new Uint32Array(totalCount)
    const iCounts = new Uint32Array(totalCount)
    const bounds = new Float32Array(totalCount * 6)
    const geomIndices = new Uint32Array(totalCount)
    const matIndices = new Uint32Array(totalCount)
    const entityIndices = new Uint32Array(totalCount)
    const matrices = new Float32Array(totalCount * 16)
    const expressIDs = new BigUint64Array(totalCount)
    const typeIDs = new Uint16Array(totalCount)

    for (let b = 0; b < totalCount; b++) {
      const vStart = posList.length / 3
      const iStart = idxList.length
      let bx = 20, by = 20, bz = 30
      if (b < compactCount) {
        emitSubdividedBox(0, 0, 0, 20, 20, 30, posList, idxList)
      } else if (b === compactCount) {
        bx = 60; by = 60; bz = 90
        emitSubdividedBox(0, 0, 0, 60, 60, 90, posList, idxList)
      } else {
        // 45-degree rotated 30 x 0.2 x 3 m wall: subdivided box rotated in local coordinates.
        const rawPos: number[] = []
        const rawIdx: number[] = []
        emitSubdividedBox(0, 0, 0, 30, 0.2, 3, rawPos, rawIdx)
        const c45 = Math.SQRT1_2
        let maxX = -Infinity, maxY = -Infinity, minX = Infinity, minY = Infinity
        for (let i = 0; i < rawPos.length; i += 3) {
          const rx = rawPos[i]! * c45 - rawPos[i + 1]! * c45
          const ry = rawPos[i]! * c45 + rawPos[i + 1]! * c45
          const rz = rawPos[i + 2]!
          if (rx < minX) minX = rx; if (rx > maxX) maxX = rx
          if (ry < minY) minY = ry; if (ry > maxY) maxY = ry
          posList.push(rx, ry, rz)
        }
        for (let i = 0; i < rawIdx.length; i++) idxList.push(vStart + rawIdx[i]!)
        bx = maxX - minX; by = maxY - minY; bz = 3
      }
      vOffsets[b] = vStart
      vCounts[b] = posList.length / 3 - vStart
      iOffsets[b] = iStart
      iCounts[b] = idxList.length - iStart
      bounds[b * 6 + 3] = bx
      bounds[b * 6 + 4] = by
      bounds[b * 6 + 5] = bz
      geomIndices[b] = b
      matIndices[b] = 0
      entityIndices[b] = b
      expressIDs[b] = BigInt(1000 + b)
      typeIDs[b] = 1
      matrices[b * 16 + 0] = 1
      matrices[b * 16 + 5] = 1
      matrices[b * 16 + 10] = 1
      matrices[b * 16 + 15] = 1
      matrices[b * 16 + 12] = (b % 10) * 35
      matrices[b * 16 + 13] = Math.floor(b / 10) * 35
    }

    const batch: IfcRenderData = {
      vertexStride: 3,
      vertexChunks: [Float32Array.from(posList)],
      indexChunks: [Uint32Array.from(idxList)],
      modelOrigin: Float64Array.from([0, 0, 0]),
      worldFromModel: Float64Array.from([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]),
      modelBounds: Float32Array.from([0, 0, 0, 400, 250, 90]),
      geometries: {
        count: totalCount,
        vertexOffsets: vOffsets,
        vertexCounts: vCounts,
        vertexChunkIndices: new Uint32Array(totalCount),
        indexOffsets: iOffsets,
        indexCounts: iCounts,
        indexChunkIndices: new Uint32Array(totalCount),
        representationItemIDs: new BigUint64Array(totalCount),
        bounds,
      },
      instances: {
        count: totalCount,
        geometryIndices: geomIndices,
        materialIndices: matIndices,
        entityIndices,
        matrices,
        flags: new Uint8Array(totalCount),
      },
      batches: {
        count: totalCount,
        geometryIndices: geomIndices,
        materialIndices: matIndices,
        instanceOffsets: Uint32Array.from(Array.from({ length: totalCount }, (_, i) => i)),
        instanceCounts: new Uint32Array(totalCount).fill(1),
        flags: new Uint8Array(totalCount),
      },
      materials: {
        count: 1,
        rgba: Float32Array.from([0.6, 0.5, 0.4, 1]),
        nameData: new Uint8Array(0),
        nameOffsets: Uint32Array.from([0, 0]),
        name: () => 'Masonry',
      },
      entities: { expressIDs, typeIDs },
    }

    const builder = new StreamedRenderBuilder()
    builder.addBatch(batch)
    const renderData = builder.buildRenderData()
    const resources = builder.finish(renderData, new Matrix4())
    try {
      const staticGroup = resources.groups.find((g) => g.kind === 'static')
      expect(staticGroup).toBeDefined()
      if (staticGroup?.kind === 'static') {
        const { mesh, lod } = staticGroup
        expect(mesh.geometry.getAttribute('position').normalized).toBe(true)
        const full = { start: 0, count: idxList.length }
        expect(lod?.start).toBe(full.count)
        expect(lod!.count).toBeLessThan(full.count)
        // Every element is still there, the thin wall included.
        const slots = mesh.geometry.getAttribute('aSlot').array
        const coarse = mesh.geometry.index!.array.slice(lod!.start, lod!.start + lod!.count)
        expect(new Set(Array.from(coarse, (vertex) => slots[vertex])).size).toBe(totalCount)

        const renderer = {
          getRenderTarget: () => ({ height: 1080 }),
        } as unknown as import('three').WebGLRenderer
        const camera = new PerspectiveCamera(42, 16 / 9, 1, 80_000)
        const drawnAt = (target: import('three').Mesh, distance: number) => {
          camera.position.set(150, 70, distance)
          camera.updateMatrixWorld(true)
          const args = [renderer, null as never, camera, target.geometry, null as never, null as never] as const
          target.onBeforeRender(...args)
          const range = { ...target.geometry.drawRange }
          target.onAfterRender(...args)
          // Outside the draw every CPU reader sees full detail.
          expect(target.geometry.drawRange).toEqual(full)
          return range
        }
        // 3 m covers 0.7 px at about 6 km, measured in metres although the mesh matrix is scaled.
        expect(drawnAt(mesh, 5_500)).toEqual(full)
        expect(drawnAt(mesh, 7_000)).toEqual(lod)

        resources.setAppearance(new Map(), new Set(), new Set([1000]), false, new Set())
        expect(drawnAt(staticGroup.ghostMesh!, 5_500)).toEqual(full)
        expect(drawnAt(staticGroup.ghostMesh!, 7_000)).toEqual(lod)

        // Explode swaps in Float32 positions; both levels and full-detail CPU reads survive it.
        resources.setVerticalOffsets(new Map([[1000, 5]]))
        expect(mesh.geometry.getAttribute('position').normalized).toBe(false)
        expect(mesh.geometry.drawRange).toEqual(full)
        for (const target of [mesh, staticGroup.ghostMesh!]) {
          expect(drawnAt(target, 5_500)).toEqual(full)
          expect(drawnAt(target, 7_000)).toEqual(lod)
        }
      }
    } finally {
      resources.dispose()
    }
  })

  it('guards thin panels from quantization collapse, picks 50 mm triangles in wide chunks via BVH, and extracts scaled measurement edges', () => {
    // Part A: A 5 mm panel inside a 700 m chunk must stay Float32 (not collapse to 0 mm in Uint16) (Opus #4).
    const thinBatch: IfcRenderData = {
      vertexStride: 3,
      vertexChunks: [Float32Array.from([
        0, 0, 0, 0.005, 0, 0, 0.005, 2, 0, // 5 mm wide panel
        700, 0, 0, 701, 0, 0, 701, 2, 0,   // far corner spanning 700 m
      ])],
      indexChunks: [Uint32Array.from([0, 1, 2, 3, 4, 5])],
      modelOrigin: Float64Array.from([0, 0, 0]),
      worldFromModel: Float64Array.from([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]),
      modelBounds: Float32Array.from([0, 0, 0, 701, 2, 0]),
      geometries: {
        count: 2,
        vertexOffsets: Uint32Array.from([0, 3]),
        vertexCounts: Uint32Array.from([3, 3]),
        vertexChunkIndices: Uint32Array.from([0, 0]),
        indexOffsets: Uint32Array.from([0, 3]),
        indexCounts: Uint32Array.from([3, 3]),
        indexChunkIndices: Uint32Array.from([0, 0]),
        representationItemIDs: BigUint64Array.from([1n, 2n]),
        bounds: Float32Array.from([0, 0, 0, 0.005, 2, 0, 700, 0, 0, 701, 2, 0]),
      },
      instances: {
        count: 2,
        geometryIndices: Uint32Array.from([0, 1]),
        materialIndices: Uint32Array.from([0, 0]),
        entityIndices: Uint32Array.from([0, 1]),
        matrices: Float32Array.from([
          1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1,
          1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1,
        ]),
        flags: Uint8Array.from([0, 0]),
      },
      batches: {
        count: 2,
        geometryIndices: Uint32Array.from([0, 1]),
        materialIndices: Uint32Array.from([0, 0]),
        instanceOffsets: Uint32Array.from([0, 1]),
        instanceCounts: Uint32Array.from([1, 1]),
        flags: Uint8Array.from([0, 0]),
      },
      materials: {
        count: 1,
        rgba: Float32Array.from([0.8, 0.8, 0.8, 1]),
        nameData: new Uint8Array(0),
        nameOffsets: Uint32Array.from([0, 0]),
        name: () => 'GlassFrame',
      },
      entities: { expressIDs: BigUint64Array.from([1n, 2n]), typeIDs: Uint16Array.from([1, 1]) },
    }
    const thinBuilder = new StreamedRenderBuilder()
    thinBuilder.addBatch(thinBatch)
    const thinRes = thinBuilder.finish(thinBuilder.buildRenderData(), new Matrix4())
    try {
      const g = thinRes.groups[0]!
      expect(g.kind).toBe('static')
      if (g.kind === 'static') {
        expect(g.mesh.geometry.getAttribute('position').array).toBeInstanceOf(Float32Array)
      }
    } finally {
      thinRes.dispose()
    }

    // Part B: 50 mm triangle in a wide ~690x670 m quantized chunk with tiny 3 µm Z extent
    // (fails without physical-space ray renormalization & metre-space Möller-Trumbore: Astra #3 / Opus #4),
    // post-promotion BVH bounds padding (Astra #4), scaled measurement extraction & versioned cache (Astra #5 / Opus #1/#2).
    const count = BVH_INSTANCE_THRESHOLD
    const pos = new Float32Array(count * 9)
    const idx = new Uint32Array(count * 3)
    const vOff = new Uint32Array(count), vCnt = new Uint32Array(count)
    const iOff = new Uint32Array(count), iCnt = new Uint32Array(count)
    const bnds = new Float32Array(count * 6)
    const gIdx = new Uint32Array(count), mIdx = new Uint32Array(count), eIdx = new Uint32Array(count)
    const mats = new Float32Array(count * 16)
    const expIds = new BigUint64Array(count)
    for (let i = 0; i < count; i++) {
      const sz = i === 0 ? 0.05 : i === 1 ? 0.08 : 0.5 // 50 mm & 80 mm triangles (> 4 * 10.6 mm = 42.4 mm -> quantized!)
      const tx = i === 0 ? 10 : i === 1 ? 49.998 : (i % 29) * 24 // spans ~0..672 m in X
      const ty = i === 0 ? 0 : i === 1 ? 0 : Math.floor(i / 29) * 10 // spans ~0..680 m in Y
      const tz = i === count - 1 ? 3e-6 : 0 // tiny 3 µm Z extent tests anisotropic ray renormalization (Astra #3)
      pos[i * 9 + 0] = 0; pos[i * 9 + 1] = 0; pos[i * 9 + 2] = 0
      pos[i * 9 + 3] = sz; pos[i * 9 + 4] = 0; pos[i * 9 + 5] = 0
      pos[i * 9 + 6] = 0; pos[i * 9 + 7] = sz; pos[i * 9 + 8] = 0
      idx[i * 3 + 0] = i * 3; idx[i * 3 + 1] = i * 3 + 1; idx[i * 3 + 2] = i * 3 + 2
      vOff[i] = i * 3; vCnt[i] = 3; iOff[i] = i * 3; iCnt[i] = 3
      bnds[i * 6 + 3] = sz; bnds[i * 6 + 4] = sz
      gIdx[i] = i; mIdx[i] = 0; eIdx[i] = i; expIds[i] = BigInt(5000 + i)
      mats[i * 16 + 0] = 1; mats[i * 16 + 5] = 1; mats[i * 16 + 10] = 1; mats[i * 16 + 15] = 1
      mats[i * 16 + 12] = tx; mats[i * 16 + 13] = ty; mats[i * 16 + 14] = tz
    }
    const wideBatch: IfcRenderData = {
      vertexStride: 3,
      vertexChunks: [pos],
      indexChunks: [idx],
      modelOrigin: Float64Array.from([0, 0, 0]),
      worldFromModel: Float64Array.from([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]),
      modelBounds: Float32Array.from([0, 0, 0, 680, 690, 3e-6]),
      geometries: {
        count, vertexOffsets: vOff, vertexCounts: vCnt, vertexChunkIndices: new Uint32Array(count),
        indexOffsets: iOff, indexCounts: iCnt, indexChunkIndices: new Uint32Array(count),
        representationItemIDs: new BigUint64Array(count), bounds: bnds,
      },
      instances: { count, geometryIndices: gIdx, materialIndices: mIdx, entityIndices: eIdx, matrices: mats, flags: new Uint8Array(count) },
      batches: {
        count, geometryIndices: gIdx, materialIndices: mIdx,
        instanceOffsets: Uint32Array.from(Array.from({ length: count }, (_, i) => i)),
        instanceCounts: new Uint32Array(count).fill(1), flags: new Uint8Array(count),
      },
      materials: { count: 1, rgba: Float32Array.from([0.5, 0.5, 0.5, 1]), nameData: new Uint8Array(0), nameOffsets: Uint32Array.from([0, 0]), name: () => 'Metal' },
      entities: { expressIDs: expIds, typeIDs: new Uint16Array(count).fill(1) },
    }
    const wideBuilder = new StreamedRenderBuilder()
    wideBuilder.addBatch(wideBatch)
    const wideRes = wideBuilder.finish(wideBuilder.buildRenderData(), new Matrix4())
    try {
      const staticGroup = wideRes.groups.find((g) => g.kind === 'static')!
      expect(staticGroup.kind).toBe('static')
      if (staticGroup.kind === 'static') {
        expect(staticGroup.mesh.geometry.getAttribute('position').array).toBeInstanceOf(Uint16Array)
        const instances: ViewerInstance[] = Array.from({ length: count }, (_, i) => {
          const sz = i === 0 ? 0.05 : i === 1 ? 0.08 : 0.5
          const tx = i === 0 ? 10 : i === 1 ? 49.998 : (i % 29) * 24
          const ty = i === 0 ? 0 : i === 1 ? 0 : Math.floor(i / 29) * 10
          return {
            key: `${5000 + i}-${i}`, expressID: 5000 + i, entityIndex: i, category: 'IFCWALL',
            levelExpressID: null, geometryIndex: i, instanceIndex: i,
            minX: tx, maxX: tx + sz, minElevation: ty, maxElevation: ty + sz, minZ: -0.01, maxZ: 0.01, opacity: 1,
          }
        })
        const fakeModel = { streaming: false, renderResources: wideRes, instances } as unknown as LoadedIfc
        // 50 mm triangle at (10..10.05, 0..0.05) inside a 672x680 m x 3 µm quantized chunk must be picked by BVH.
        const smallRay = new Ray(new Vector3(10.012, 0.012, 5), new Vector3(0, 0, -1))
        const smallHit = pickStaticChunksWithBvh(fakeModel, smallRay, false, [], false, 0.1, 100)
        expect(smallHit?.solid?.expressID).toBe(5000)

        // Call hitFeatureEdges BEFORE Explode promotion while mesh is still quantized Uint16 (~680x680 m)
        // so removing scale propagation in hitFeatureEdges fails this test (Astra & Opus nit).
        const fakeHit = { object: staticGroup.mesh } as unknown as import('three').Intersection
        const prePromoEdges = hitFeatureEdges(fakeHit)!
        const item1PreWorld = toWorldFeatureEdges(prePromoEdges, staticGroup.mesh.matrixWorld)
          .filter((e) => Math.abs(e.start.x - 49.998) < 0.2 && Math.abs(e.end.x - 49.998) < 0.2 && e.start.y < 1 && e.end.y < 1)
        expect(item1PreWorld).toHaveLength(3)
        const worldLens = item1PreWorld
          .map((e) => e.start.distanceTo(e.end))
          .sort((a, b) => a - b)
        expect(worldLens[0]).toBeCloseTo(0.08, 2)

        // Exercise the production world-space face-snap path (toWorldFeatureEdges + snapHitFeatureEdge)
        // on a normalized anisotropic 60x40x3 m wall hovering 60 mm below the top edge (Opus #1).
        const anisoMatrix = new Matrix4().makeScale(60, 3, 40)
        const localTop = { start: new Vector3(0, 1, 0), end: new Vector3(10 / 60, 1, 0) }
        const localSide = { start: new Vector3(0, 0, 0), end: new Vector3(0, 1, 0) }
        const worldAnisoEdges = toWorldFeatureEdges([localTop, localSide], anisoMatrix)
        const snapped = snapHitFeatureEdge(new Vector3(0.1, 2.94, 0), worldAnisoEdges, 0.12)
        expect(snapped).toBe(worldAnisoEdges[0])

        // Post-Explode/Collapse first BVH build retains quantization padding (Astra #4) and hitFeatureEdges
        // invalidates cached edges when position.version bumps during Explode -> Collapse (Astra #5).
        wideRes.setVerticalOffsets(new Map([[5001, 4]]))
        const explodedItem1 = hitFeatureEdges(fakeHit)!.filter((e) => Math.abs(e.start.x - 49.998) < 0.2 && Math.abs(e.end.x - 49.998) < 0.2)
        expect(explodedItem1.length).toBeGreaterThanOrEqual(3)
        expect(explodedItem1.every((e) => e.start.y > 3.5 && e.end.y > 3.5)).toBe(true)
        wideRes.setVerticalOffsets(new Map())
        const collapsedItem1 = hitFeatureEdges(fakeHit)!.filter((e) => Math.abs(e.start.x - 49.998) < 0.2 && Math.abs(e.end.x - 49.998) < 0.2)
        expect(collapsedItem1.length).toBeGreaterThanOrEqual(3)
        expect(collapsedItem1.every((e) => e.start.y < 0.5 && e.end.y < 0.5)).toBe(true)
        // First BVH pick on item 1 near its quantized left edge (49.998) succeeds even after promotion cleared quantScale.
        const freshWideBuilder = new StreamedRenderBuilder()
        freshWideBuilder.addBatch(wideBatch)
        const freshWideRes = freshWideBuilder.finish(freshWideBuilder.buildRenderData(), new Matrix4())
        try {
          freshWideRes.setVerticalOffsets(new Map([[5001, 4]]))
          freshWideRes.setVerticalOffsets(new Map())
          const freshModel = { streaming: false, renderResources: freshWideRes, instances } as unknown as LoadedIfc
          // x = 49.996 sits outside unpadded minX = 49.998 but inside the quantized triangle (~49.9948..50.075).
          const edgeRay = new Ray(new Vector3(49.996, 0.005, 5), new Vector3(0, 0, -1))
          const postPromoHit = pickStaticChunksWithBvh(freshModel, edgeRay, false, [], false, 0.1, 100)
          expect(postPromoHit?.solid?.expressID).toBe(5001)
        } finally {
          freshWideRes.dispose()
        }
      }
    } finally {
      wideRes.dispose()
    }
  })
})
