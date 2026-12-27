import { readFileSync } from 'node:fs'
import { createSlopIfc, type IfcGeometryMoves, type IfcModelSession, type IfcRenderData } from '@aectooling/slopifc-wasm'
import { Matrix4 } from 'three'
import { afterEach, expect, it, vi } from 'vitest'
import type { LoadedIfc } from '../types'
import { createViewerRenderResources, rootTransformFromRenderData } from './batched-mesh-groups'
import { buildInstances, VIEWER_SNAPSHOT_OPTIONS } from './load-ifc'
import { moveRenderData, streamRenderData } from './patch-render-data'
import { SectionOutlineController } from './section-outline-controller'
import { createViewerSceneRefresh } from './viewer-scene-refresh'

afterEach(() => vi.unstubAllGlobals())

it.each([100.1, -100.1, 1.1, -1.1])('encloses both float32 shader extrema after a turn at X = %s', translation => {
  const base = {
    geometries: { bounds: Float32Array.of(-1, -0.5, 0, 1, 0.5, 0.5) },
    instances: { count: 1, geometryIndices: Uint32Array.of(0), matrices: new Float32Array(16) },
  } as unknown as IfcRenderData
  const matrices = Float32Array.of(0.8, 0.6, 0, 0, -0.6, 0.8, 0, 0, 0, 0, 1, 0, translation, 0, 0, 1)
  const { modelBounds } = moveRenderData(base, { rows: Uint32Array.of(0), matrices } as IfcGeometryMoves)
  const f = Math.fround, t = matrices[12]
  for (const x of [-1, 1]) for (const y of [-0.5, 0.5]) {
    const a = matrices[0] * x, b = matrices[4] * y
    for (const value of [t + a + b, f(f(t + f(a)) + f(b)), f(f(t + f(b)) + f(a)), f(t + f(a + b))]) {
      expect(modelBounds[0]).toBeLessThanOrEqual(value)
      expect(modelBounds[3]).toBeGreaterThanOrEqual(value)
    }
  }
  expect(modelBounds[0]).toBeCloseTo(t - 1.1, 4)
  expect(modelBounds[3]).toBeCloseTo(t + 1.1, 4)
  expect([modelBounds[2], modelBounds[5]]).toEqual([0, 0.5])
})

it('stages moves without touching the displayed rows, then updates bounds and clash IDs on publication', async () => {
  const runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../../../../packages/wasm/dist/slopifc.wasm', import.meta.url)) })
  const sample = readFileSync(new URL('../../tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
  const session = await runtime.openSession(sample, { worker: false })
  const snapshot = await session.prepareSnapshot(VIEWER_SNAPSHOT_OPTIONS)
  const base = snapshot.renderData!
  const initial = base.instances.matrices.slice()
  const root = rootTransformFromRenderData(base)
  await session.enterEditing()
  const kinds: string[] = []
  let refuse = true
  const wrapper: IfcModelSession = {
    ...session,
    async publishGeometryRefresh(scene, patch) {
      kinds.push(patch.kind)
      if (refuse) throw new Error('publish refused')
      return session.publishGeometryRefresh(scene, patch)
    },
  }
  const model = {
    session: wrapper, sceneRenderData: base, snapshot, revision: 0, levels: [], grids: [],
    instances: buildInstances(base, snapshot.typeNames, root).instances,
    renderResources: createViewerRenderResources(base, root), sectionOutlines: new SectionOutlineController(base, root),
  } as unknown as LoadedIfc
  const controller = createViewerSceneRefresh(model, () => true, () => {})!
  try {
    await controller.indexReady
    const change = async (x: number) => {
      const result = await session.commit([{ expressID: 60n, attribute: 0, value: {
        kind: 'list', values: [x, -2.9, 0.25].map(value => ({ kind: 'real64', value })),
      } }])
      model.revision = Number(result.contentRevision)
      await controller.refresh(result.contentRevision)
    }
    const original = model.renderResources
    await change(12)
    expect(model.sceneStatus).toMatchObject({ kind: 'stale', message: 'publish refused' })
    expect(model.sceneRenderData).toBe(base)
    expect(model.renderResources).toBe(original)
    expect(base.instances.matrices).toEqual(initial)
    expect(model.sceneChanges).toBeUndefined()
    refuse = false
    await controller.refresh(BigInt(model.revision!))
    expect(model.sceneStatus?.kind).toBe('current')
    expect(model.bounds.maxX).toBeCloseTo(16)
    expect(model.instances.find(row => row.expressID === 67)?.maxX).toBeCloseTo(16)
    expect(model.sceneRenderData!.vertexChunks).toBe(base.vertexChunks)
    expect(model.sceneRenderData!.indexChunks).toBe(base.indexChunks)
    expect(model.sceneRenderData!.instances.entityIndices).toBe(base.instances.entityIndices)
    expect([...model.sceneChanges!.products]).toEqual([67])
    expect(base.instances.matrices).toEqual(initial)
    await change(1)
    expect(model.instances.find(row => row.expressID === 67)?.maxX).toBeCloseTo(5)
    expect(model.bounds.maxX).toBeCloseTo(Math.max(...model.instances.map(row => row.maxX)))
    expect(kinds).toEqual(['moves', 'moves', 'moves'])
  } finally { model.disposeScene!(); session.dispose() }
})

it('defers replaced meshes and outlines across a frame and flushes pending scenes on disposal', async () => {
  const frames: FrameRequestCallback[] = []
  vi.stubGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => frames.push(cb))
  const nextFrame = () => frames.splice(0).forEach(cb => cb(0))
  const matrix = new Matrix4()
  const data = streamRenderData([], { vertexStride:3, worldFromModel:Float64Array.from(matrix.elements),
    modelOrigin:new Float64Array(3) } as IfcRenderData)
  let revision = 0n
  const session = {
    openGeometryRefreshScene: async () => ({ revision }),
    prepareDeleteIndex: async () => {},
    getElementIdentity: async () => null,
    refreshGeometry: async () => ({ kind:'patch', contentRevision:revision, metadataOnly:true, products:[revision], removed:[10n+revision] }),
    publishGeometryRefresh: async () => ({ revision }),
    closeGeometryRefreshScene: async () => {},
    readSceneStructure: async () => ({ typeNames:new Map(), levels:[], grids:[], rooms:[], productStructure:[], roomIDs:new Set() }),
  }
  const model = { session, sceneRenderData:data, instances:[], levels:[], grids:[], snapshot:{ typeNames:new Map() },
    renderResources:createViewerRenderResources(data), sectionOutlines:new SectionOutlineController(data,matrix) } as unknown as LoadedIfc
  const controller = createViewerSceneRefresh(model, () => true, () => {})!
  const watch = () => [vi.spyOn(model.renderResources,'dispose'), vi.spyOn(model.sectionOutlines,'dispose')]
  const replace = async () => {
    model.revision = Number(++revision)
    await controller.refresh(revision)
    expect(model.sceneStatus).toEqual({ kind:'current', revision })
  }

  const original = watch()
  await replace()
  nextFrame()
  for (const release of original) expect(release).not.toHaveBeenCalled()
  nextFrame()
  for (const release of original) expect(release).toHaveBeenCalledTimes(1)

  const retired = watch()
  await replace()
  // Coalesced installs accumulate the changed products until the clash store takes them.
  expect([...model.sceneChanges!.products]).toEqual([1, 11, 2, 12])
  const current = watch()
  for (const release of [...retired,...current]) expect(release).not.toHaveBeenCalled()
  model.disposeScene!()
  for (const release of [...retired,...current]) expect(release).toHaveBeenCalledTimes(1)
  nextFrame(); nextFrame()
  model.disposeScene!()
  for (const release of [...original,...retired,...current]) expect(release).toHaveBeenCalledTimes(1)
})
