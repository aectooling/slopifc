import type { IfcRenderData } from '@aectooling/slopifc-wasm'
import { Matrix4 } from 'three'
import { afterEach, expect, it, vi } from 'vitest'
import type { LoadedIfc } from '../types'
import { createViewerRenderResources } from './batched-mesh-groups'
import { streamRenderData } from './patch-render-data'
import { SectionOutlineController } from './section-outline-controller'
import { createViewerSceneRefresh } from './viewer-scene-refresh'

afterEach(() => vi.unstubAllGlobals())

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
