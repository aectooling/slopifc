import { readFileSync } from 'node:fs'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { Box3, Matrix4, Mesh, Plane, Vector3 } from 'three'
import { createSlopIfc, type IfcModelSession, type IfcRenderData } from '@aectooling/slopifc-wasm'
import { buildGhostOverlay, loadGhostSource, outlinedBeforeModel, selectGhosts } from './compare-ghost'
import { createViewerRenderResources, rootTransformFromRenderData } from './batched-mesh-groups'
import { buildInstances } from './load-ifc'
import type { LoadedIfc } from '../types'
import { compareStore } from '../stores/compare-store'
import type { CompareProductRow } from './compare-run'

const row = (id: number, status: CompareProductRow['status'], categories: string[] = []) => ({
  from: { id: String(id), type: 'IFCWALL', guid: null }, status, categories,
})

it('draws a removed product as a dashed outline by default, and hides Before only while the result is fresh', () => {
  expect(compareStore.getState().showRemovedGhost).toBe(true)
  const side = (modelId: string) => ({ kind: 'model' as const, modelId, at: 'original' as const })
  const fresh = { active: true, phase: 'ready', stale: '', showRemovedGhost: true, from: side('before'), to: side('after') }
  const model = (id: string) => ({ id, visible: true })
  const both = [model('before'), model('after')]
  expect(outlinedBeforeModel(fresh, both)).toBe('before')
  // A stale result, a closed After model, a running comparison or one model at two revisions keep Before in the scene.
  expect(outlinedBeforeModel({ ...fresh, stale: 'A compared workspace model was closed.' }, both)).toBeUndefined()
  expect(outlinedBeforeModel(fresh, [model('before')])).toBeUndefined()
  // So do an exploded view, where no outlines draw, and an unticked Removed ghost.
  expect(outlinedBeforeModel(fresh, both, true)).toBeUndefined()
  expect(outlinedBeforeModel({ ...fresh, showRemovedGhost: false }, both)).toBeUndefined()
  expect(outlinedBeforeModel({ ...fresh, phase: 'running' }, both)).toBeUndefined()
  expect(outlinedBeforeModel({ ...fresh, to: side('before') }, both)).toBeUndefined()
})

it('budgets distinct Before products across both enabled statuses', () => {
  const rows = [row(1, 'changed', ['entity']), row(2, 'changed', ['placement']), row(2, 'changed', ['placement']), row(3, 'removed'), row(4, 'changed', ['representation'])]
  expect(selectGhosts(rows, true, true, 2)).toEqual({ ids: new Map([[2, 'modifiedBefore'], [3, 'removed']]), capped: true })
  expect(selectGhosts(rows, true, false, 2)).toEqual({ ids: new Map([[3, 'removed']]), capped: false })
  expect(selectGhosts(rows, true, false, 10, true)).toEqual({ ids: new Map([[3, 'removed']]), capped: true })
  expect(selectGhosts([], true, false, 10, true)).toEqual({ ids: new Map(), capped: true })
})

const sample = new URL('../../tests/fixtures/viewer-simple.ifc.txt', import.meta.url)
describe('Before geometry in workspace coordinates', () => {
  let runtime: Awaited<ReturnType<typeof createSlopIfc>>
  let session: IfcModelSession, data: IfcRenderData, before: LoadedIfc
  const offset = [9, 3, -4] as const
  const signal = new AbortController().signal
  const selection = selectGhosts([row(67, 'removed'), row(77, 'changed', ['placement'])], true, true)
  let file: File
  const base = { selection, signal, offset, secondModel: false, revision: '0' }
  const fileSide = () => ({ kind: 'file', file } as const)
  const modelSide = { kind: 'model', modelId: 'before', at: 'original' } as const
  beforeAll(async () => {
    file = new File([new Uint8Array(readFileSync(sample))], 'sample.ifc')
    runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../../../../packages/wasm/dist/slopifc.wasm', import.meta.url)) })
    session = await runtime.openSession(file, { worker: false })
    data = (await session.prepareEditedGeometry()).renderData
    const root = new Matrix4().makeTranslation(...offset).multiply(rootTransformFromRenderData(data))
    before = { session, sceneRenderData: data, renderResources: createViewerRenderResources(data, root), instances: buildInstances(data, new Map(), root).instances } as LoadedIfc
  })
  afterAll(() => { before?.renderResources.dispose(); session?.dispose() })

  it('draws identical product bounds from a pinned revision, a temporary file session, and an existing scene', async () => {
    const temporary = await runtime.openSession(file, { worker: false })
    const dispose = vi.spyOn(temporary, 'dispose')
    const openFile = vi.fn(async () => temporary)
    const request = { ...base, openFile, before, after: before }
    // A coordinate offset distinct from the naturally chosen model origin.
    const options = { expressIDs: [67], modelOrigin: Float64Array.of(100, -50, 2) }
    const view = await session.acquireReadView({ at: 'original' })
    try {
      const historical = await session.prepareViewGeometry(view, options)
      expect(Array.from(historical.renderData.modelOrigin)).toEqual(Array.from(options.modelOrigin))
      expect(historical.renderData.instances.matrices).toEqual((await session.prepareEditedGeometry(options)).renderData.instances.matrices)
      await expect(session.prepareViewGeometry(view, { ...options, maxRequestBytes: 16 })).rejects.toThrow()
    } finally { await view.release() }
    await expect(session.prepareViewGeometry(view, options)).rejects.toThrow()
    const fileSource = await loadGhostSource({ ...request, from: fileSide() })
    const historicalSource = await loadGhostSource({ ...request, from: modelSide })
    const prepare = vi.spyOn(session, 'prepareViewGeometry')
    const sceneSource = await loadGhostSource({ ...request, secondModel: true, from: modelSide })
    expect(prepare).not.toHaveBeenCalled()
    prepare.mockRestore()
    expect(openFile).toHaveBeenCalledTimes(1)
    expect(dispose).toHaveBeenCalledOnce()
    const overlays = [fileSource, historicalSource, sceneSource].map(source => buildGhostOverlay(source, selection))
    try {
      for (const overlay of overlays) {
        expect(overlay.group.children).toHaveLength(2)
        for (const id of [67, 77]) {
          const expected = new Box3()
          for (const i of before.instances.filter(item => item.expressID === id)) {
            expected.expandByPoint(new Vector3(i.minX, i.minElevation, i.minZ))
            expected.expandByPoint(new Vector3(i.maxX, i.maxElevation, i.maxZ))
          }
          expect(overlay.bounds.get(id)!.min.distanceTo(expected.min)).toBeLessThan(1e-5)
          expect(overlay.bounds.get(id)!.max.distanceTo(expected.max)).toBeLessThan(1e-5)
        }
      }
      const limited = buildGhostOverlay(sceneSource, selection, 12)
      expect(limited.capped).toBe(true)
      expect(limited.bounds.size).toBe(1)
      limited.dispose()
    } finally { for (const overlay of overlays) overlay.dispose() }
  })

  it('clips both layers and disposes each owned geometry and material', async () => {
    const source = await loadGhostSource({ ...base, from: modelSide, before, secondModel: true, openFile: vi.fn() })
    const overlay = buildGhostOverlay(source, selection)
    const planes = [new Plane(new Vector3(1, 0, 0), 2)]
    overlay.style(planes, 800, 600)
    const objects = overlay.group.children as Mesh<import('three').BufferGeometry, import('three').Material>[]
    const disposals = objects.flatMap(obj => {
      expect(obj.material.clippingPlanes).toBe(planes)
      return [vi.spyOn(obj.geometry, 'dispose'), vi.spyOn(obj.material, 'dispose')]
    })
    overlay.dispose()
    expect(disposals).toHaveLength(4)
    for (const dispose of disposals) expect(dispose).toHaveBeenCalledOnce()
    expect(before.renderResources.disposed).toBe(false)
  })

  it('closes the external session when geometry preparation fails', async () => {
    const dispose = vi.fn()
    const openFile = async () => ({ prepareEditedGeometry: async () => { throw new Error('capacity') }, dispose })
    await expect(loadGhostSource({ ...base, from: fileSide(), openFile })).rejects.toThrow('capacity')
    expect(dispose).toHaveBeenCalledOnce()
  })
})
