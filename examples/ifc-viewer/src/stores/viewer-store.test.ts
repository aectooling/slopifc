import { describe, expect, it } from 'vitest'
import type { LoadedIfc } from '../types'
import { activeProjection, canWalk, createViewerStore, type IfcLoader } from './viewer-store'

const fakeModel = (name: string) => ({
  name, dispose() {}, levels: [], grids: [], instances: [], categories: new Map(), rooms: [{ expressID: 5 }, { expressID: 6 }],
}) as unknown as LoadedIfc
const loader: IfcLoader = async name => fakeModel(name)

async function workspace(count: number) {
  const store = createViewerStore(loader)
  await store.getState().openFiles(Array.from({ length: count }, (_, i) => new File([], `m${i}.ifc`)), 'append')
  return store
}
const ids = (store: ReturnType<typeof createViewerStore>) => store.getState().models.map(entry => entry.id)
const isolation = (store: ReturnType<typeof createViewerStore>) => store.getState().models.map(entry => entry.isolated && [...entry.isolated])

describe('viewer store view state', () => {
  it('uses perspective only for the duration of Walk', async () => {
    const store = await workspace(1)
    store.setState({ cameraProjection: 'orthographic' })
    store.getState().setTool('walk')
    expect(activeProjection(store.getState())).toBe('perspective')
    store.getState().setTool('select')
    expect(activeProjection(store.getState())).toBe('orthographic')
  })

  it('waits for visible streamed models before allowing Walk', async () => {
    const store = await workspace(2)
    const [first] = ids(store)
    store.setState(state => ({ models: state.models.map(entry => entry.id === first
      ? { ...entry, model: { ...entry.model, streaming: true } } : entry) }))
    expect(canWalk(store.getState())).toBe(false)
    store.getState().setTool('walk')
    expect(store.getState().tool).toBe('select')
    store.getState().toggleModelVisibility(first!)
    store.getState().setTool('walk')
    expect(store.getState().tool).toBe('walk')
    store.getState().toggleModelVisibility(first!)
    expect(store.getState().tool).toBe('select')
  })

  it('clears isolation everywhere when the isolated model goes', async () => {
    const store = await workspace(2)
    const [first, second] = ids(store)
    store.getState().isolate([{ modelId: first!, expressID: 7 }])
    expect(isolation(store)).toEqual([[7], []])
    await store.getState().removeModel(first!)
    expect(isolation(store)).toEqual([null])
    expect(store.getState().isolated).toBeNull()
    expect(store.getState().models[0]!.id).toBe(second)
  })

  it('keeps an excluded model excluded when its scene is rebuilt', async () => {
    const store = await workspace(2)
    const [first, second] = ids(store)
    store.getState().isolate([{ modelId: first!, expressID: 7 }])
    const rebuilt = store.getState().models[1]!
    store.getState().publishScene(second!, rebuilt.model, new Set([99]))
    expect(isolation(store)).toEqual([[7], []])
    // Deleting the last isolated element ends isolation instead of hiding everything.
    store.getState().publishScene(first!, store.getState().models[0]!.model, new Set([7]))
    expect(isolation(store)).toEqual([null, null])
  })

  it('shows a model opened during isolation', async () => {
    const store = await workspace(1)
    const [first] = ids(store)
    store.getState().isolate([{ modelId: first!, expressID: 7 }])
    await store.getState().openFiles([new File([], 'late.ifc')], 'append')
    expect(isolation(store)).toEqual([[7], null])
  })

  it.each([
    ['finishes', 55], ['fails', 10], ['is cancelled', 10],
  ])('keeps a selection that spans a loading model valid when that load %s', async (outcome, primary) => {
    let end!: () => void
    let started!: () => void
    const streaming = new Promise<void>(resolve => { started = resolve })
    const store = createViewerStore(async (name, _source, _progress, _signal, _offset, onStreamStart) => {
      if (name === 'loaded.ifc') return fakeModel(name)
      onStreamStart?.({ ...fakeModel(name), streaming: true })
      return new Promise((resolve, reject) => {
        end = () => outcome === 'finishes' ? resolve(fakeModel(name))
          : reject(outcome === 'fails' ? new Error('Parser failed') : new DOMException('Cancelled', 'AbortError'))
        started()
      })
    })
    await store.getState().openFiles([new File([], 'loaded.ifc')], 'append')
    const opening = store.getState().openFiles([new File([], 'large.ifc')], 'append')
    await streaming
    const [loaded, large] = ids(store)
    // A double-click on an element still loading selects it; there are no bounds to frame yet.
    const { focusToken } = store.getState()
    store.getState().selectAndFocus({ modelId: large!, expressID: 55 })
    expect(store.getState().focusToken).toBe(focusToken)
    store.getState().select({ modelId: loaded!, expressID: 10 })
    store.getState().select({ modelId: large!, expressID: 55 }, true)
    end()
    await opening
    expect(store.getState().primarySelection).toEqual({ modelId: primary === 55 ? large : loaded, expressID: primary })
    expect(store.getState().models[0]!.selected).toEqual(new Set([10]))
  })

  it('resets the view when the workspace empties', async () => {
    const store = await workspace(1)
    const [first] = ids(store)
    store.getState().setLens('class')
    store.getState().setExplodeGap(2)
    store.getState().setGeometryMode('rooms')
    store.setState({ showGridAxes: false })
    await store.getState().removeModel(first!)
    await store.getState().openFiles([new File([], 'next.ifc')], 'append')
    const state = store.getState()
    expect([state.lens, state.explodeGap, state.geometryMode, state.showOpenings, state.showGridAxes]).toEqual(['authored', 0, 'building', false, true])
  })

  it('isolating only rooms shows them in Rooms', async () => {
    const store = await workspace(1)
    const [first] = ids(store)
    store.getState().isolate([{ modelId: first!, expressID: 10 }, { modelId: first!, expressID: 5 }])
    expect(store.getState().geometryMode).toBe('building')
    store.getState().isolate([{ modelId: first!, expressID: 5 }, { modelId: first!, expressID: 6 }])
    expect([store.getState().geometryMode, store.getState().showOpenings, isolation(store)]).toEqual(['rooms', true, [[5, 6]]])
    // That isolation entered Rooms, so leaving Rooms ends it rather than blanking the view.
    store.getState().setGeometryMode('building')
    expect([store.getState().geometryMode, isolation(store)]).toEqual(['building', [null]])
  })

  it('leaving Rooms keeps a mixed isolation, selection and ghost', async () => {
    const store = await workspace(1)
    const [first] = ids(store)
    const room = { modelId: first!, expressID: 5 }
    store.getState().setGeometryMode('rooms')
    store.getState().select(room)
    store.getState().isolate([room, { modelId: first!, expressID: 10 }])
    store.getState().setGhost(true)
    store.getState().setGeometryMode('building')
    const state = store.getState()
    expect([state.geometryMode, state.showOpenings, state.ghost, [...state.selected], isolation(store)]).toEqual(['building', false, true, [5], [[5, 10]]])
  })
})

describe('revealing found elements', () => {
  const walled = async () => {
    const model = { ...fakeModel('walls.ifc'), instances: [{ expressID: 10, category: 'IFCWALL' }, { expressID: 11, category: 'IFCOPENINGELEMENT' }] } as unknown as LoadedIfc
    const store = createViewerStore(async () => model)
    await store.getState().openFiles([new File([], 'walls.ifc')], 'append')
    const [modelId] = ids(store)
    return { store, ref: (expressID: number) => ({ modelId: modelId!, expressID }) }
  }

  it('keeps a wall found with its opening in Building, and leaves openings as they were', async () => {
    const { store, ref } = await walled()
    store.getState().revealMany([ref(10), ref(11)])
    const state = store.getState()
    expect([state.geometryMode, state.showOpenings]).toEqual(['building', false])
    expect(state.warning ?? '').not.toMatch(/opening/)
    expect(state.models[0]!.selected).toEqual(new Set([10, 11]))
  })

  it('shows openings in Rooms when only openings are found', async () => {
    const { store, ref } = await walled()
    store.getState().revealMany([ref(11)])
    const state = store.getState()
    expect([state.geometryMode, state.showOpenings]).toEqual(['rooms', true])
    expect(state.warning).toMatch(/opening visibility/)
  })
})

describe('storey cut', () => {
  it('ends when a viewpoint replaces the clipping', async () => {
    const { restoreViewpoint } = await import('./bcf-store')
    const { viewerStore } = await import('./viewer-store')
    viewerStore.setState({ clipping: true, storeyCut: { modelId: 'model-1', expressID: 3 } })
    restoreViewpoint({ guid: 'v', visualization: { clippingPlanes: [] } } as never)
    expect(viewerStore.getState().storeyCut).toBeNull()
  })

  it('reveal tests a cut where the meshes are: a product split across storeys explodes with its own storey', () => {
    const store = createViewerStore(loader)
    // Product 10 has an instance on L1 (0.5 to 1 m) and one on L2 (3.5 to 4 m): it explodes with L2, 3 m up.
    const instance = (instanceIndex: number, levelExpressID: number, minElevation: number) => ({ key: `10:${instanceIndex}`, expressID: 10, instanceIndex, geometryIndex: 0, levelExpressID,
      category: 'IFCWALL', minElevation, maxElevation: minElevation + 0.5, minX: -0.5, maxX: 0.5, minZ: -0.5, maxZ: 0.5 })
    const model = { ...fakeModel('split.ifc'), rooms: [], snapshot: {}, instances: [instance(0, 1, 0.5), instance(1, 2, 3.5)],
      levels: [{ expressID: 1, name: 'L1', ifcElevation: 0, elevation: 0 }, { expressID: 2, name: 'L2', ifcElevation: 3, elevation: 3 }] } as unknown as LoadedIfc
    // An L1 plan cut (0 to 3 m), exploded at 3 m: both instances draw above it, fully clipped.
    store.setState({ models: [{ id: 'm', model, visible: true, selected: new Set(), hidden: new Set(), isolated: null, selectedLevels: new Set(), selectedGridAxes: new Set() } as never],
      activeModelId: 'm', model, explodeGap: 3, clipping: true, storeyCut: { modelId: 'm', expressID: 1 },
      cropBounds: { centerX: 0, centerY: 1.5, centerZ: 0, sizeX: 10, sizeY: 3, sizeZ: 10, rotationY: 0 }, customClippingPlanes: [] })
    store.getState().revealIssue({ modelId: 'm', expressID: 10 })
    // The reveal turns the cut off, as the meshes it would hide need.
    expect([store.getState().clipping, store.getState().storeyCut, store.getState().warning]).toEqual([false, null, 'Revealed element #10: changed plan cut.'])
  })
})
