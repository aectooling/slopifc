import { describe, expect, it } from 'vitest'
import { OrthographicCamera, PerspectiveCamera, Vector3 } from 'three'
import { bcfCameraToViewer, viewerCameraToBcf, type BcfClippingPlane } from '@aectooling/slopifc-wasm/bcf'
import type { ViewerModel } from '../types'
import { activePlanes, cameraPose, captureComponents, exportPlanes, globalIdIndex, importPlanes, resolveComponents, restoreCamera, validateCameraPose } from './bcf-viewer'

const offset = [-1000, -20, 2000] as const

describe('BCF scene bridge', () => {
  for (const projection of ['perspective', 'orthogonal']) {
    for (const nadir of [false, true]) {
      it(`round-trips a rolled ${projection} camera, nadir=${nadir}`, () => {
        const camera = projection === 'perspective' ? new PerspectiveCamera(49) : new OrthographicCamera(-8, 8, 4, -4)
        camera.zoom = 1.5
        camera.position.set(31000.7, 32, -5500.6)
        camera.up.set(0.6, 0, 0.8)
        camera.lookAt(camera.position.clone().add(new Vector3(nadir ? 0 : 1, -1, 0)))
        const pose = cameraPose(camera)
        const imported = bcfCameraToViewer(viewerCameraToBcf(pose, offset), offset)
        const copy = camera.clone()
        copy.position.set(0, 0, 0)
        copy.up.set(0, 1, 0)
        copy.zoom = 1
        restoreCamera(copy, imported, 12)
        const actual = cameraPose(copy)
        for (const key of ['position', 'direction', 'up'] as const) {
          expect(new Vector3(...pose[key]).distanceTo(new Vector3(...actual[key]))).toBeLessThan(1e-5)
        }
        if (actual.kind === 'orthogonal') expect(actual.viewToWorldScale).toBeCloseTo(8 / 1.5, 10)
        if (actual.kind === 'perspective' && pose.kind === 'perspective') expect(actual.fieldOfView).toBeCloseTo(pose.fieldOfView, 10)
      })
    }
  }

  it('rebuilds the six faces of a rotated, elevated crop even after reordering', () => {
    const bounds = { centerX: 8321.2, centerY: 83.5, centerZ: 22.8, sizeX: 31, sizeY: 4.1, sizeZ: 9, rotationY: 0.65 }
    const planes = activePlanes(bounds, [])
    const restored = importPlanes(exportPlanes(planes, offset).reverse(), offset)
    expect(restored.customClippingPlanes).toEqual([])
    const actual = activePlanes(restored.cropBounds, [])
    for (const face of planes) {
      const match = actual.find(p => p.normal.distanceTo(face.normal) < 1e-5)!
      expect(Math.abs(match.constant - face.constant)).toBeLessThan(1e-5)
    }
  })

  it.each([1, 4, 6, 8])('preserves all %i arbitrary coplanar points and direction magnitudes', n => {
    const original: BcfClippingPlane[] = Array.from({ length: n }, (_, i) => ({ location: [5, i, -20], direction: [1, i, 3] }))
    const result = importPlanes(original, offset)
    expect(result.cropBounds).toBeNull()
    expect(exportPlanes(result.customClippingPlanes, offset)).toEqual(original)
  })

  it('resolves duplicate identities across models, rename overlays, authored and deleted products', () => {
    const model = { categories: new Map(), instances: [], snapshot: { metadata: { count: 3, expressIDs: [1, 2, 3],
      column: () => ({ kind: 'utf8', get: (i: number) => ['shared', 'old', 'removed'][i] }) } },
      liveIdentity: new Map([[2, { GlobalId: 'edited' }], [4, { GlobalId: 'authored' }]]), unavailableIDs: new Set([3]) }
    const models = ['a', 'b'].map(id => ({ id, model, visible: true })) as unknown as ViewerModel[]
    const byGuid = globalIdIndex(models)
    expect([...byGuid.keys()]).toEqual(['shared', 'edited', 'authored'])
    expect(byGuid.get('shared')).toHaveLength(2)
    for (const defaultVisibility of [true, false]) {
      const components = { selection: [{ ifcGuid: 'authored' }], visibility: { defaultVisibility, exceptions: [{ ifcGuid: 'edited' }] },
        coloring: [{ color: '80443322', components: [{ ifcGuid: 'shared' }] }] }
      const result = resolveComponents(components, models)
      for (const entry of result.models) {
        expect(entry.selected).toEqual(new Set([4]))
        expect(defaultVisibility ? entry.hidden : entry.isolated).toEqual(new Set([2]))
        expect(result.colors.get(entry.id)?.get(1)).toBe('80443322')
      }
      expect(captureComponents(result.models, result.colors)).toEqual(components)
    }
  })

  it('keeps upright camera.up for unrolled pitched viewpoints and rejects invalid camera poses', () => {
    const cam = new PerspectiveCamera(45)
    cam.position.set(10, 8, 10)
    cam.up.set(0, 1, 0)
    cam.lookAt(0, 0, 0)
    const pose = cameraPose(cam)
    const copy = new PerspectiveCamera(45)
    restoreCamera(copy, pose, 12)
    expect(copy.up.distanceTo(new Vector3(0, 1, 0))).toBeLessThan(1e-6)
    expect(new Vector3(...cameraPose(copy).up).distanceTo(new Vector3(...pose.up))).toBeLessThan(1e-6)

    expect(() => validateCameraPose({ kind: 'perspective', position: [0, 0, 0], direction: [1e200, 0, 0], up: [1e200, 0, 0], fieldOfView: 45 })).toThrow()
    expect(() => validateCameraPose({ kind: 'perspective', position: [0, 0, 0], direction: [0, 0, -1], up: [0, 1, 0], fieldOfView: 0 })).toThrow()
    expect(() => validateCameraPose({ kind: 'perspective', position: [0, 0, 0], direction: [0, 0, -1], up: [0, 1, 0], fieldOfView: 180 })).toThrow()
    expect(() => validateCameraPose({ kind: 'orthogonal', position: [0, 0, 0], direction: [0, 0, -1], up: [0, 1, 0], viewToWorldScale: Infinity })).toThrow()
  })

  it('does not mark non-geometric spatial metadata rows as hidden exceptions when a category filter is active', () => {
    const model = {
      categories: new Map([['IfcWall', 1], ['IfcSlab', 1]]),
      instances: [
        { expressID: 10, category: 'IfcWall', levelID: null, isOpening: false, isSpace: false },
        { expressID: 11, category: 'IfcSlab', levelID: null, isOpening: false, isSpace: false },
      ],
      snapshot: {
        metadata: {
          count: 3,
          expressIDs: [1, 10, 11],
          column: () => ({ kind: 'utf8', get: (i: number) => ['project-guid', 'wall-guid', 'slab-guid'][i] }),
        },
      },
    }
    const entry = {
      id: 'm1',
      model,
      visible: true,
      selected: new Set<number>(),
      hidden: new Set([11]),
      isolated: null,
      selectedLevels: new Set<number>(),
    } as unknown as ViewerModel
    const captured = captureComponents([entry], new Map())
    expect(captured.visibility.defaultVisibility).toBe(true)
    expect(captured.visibility.exceptions).toEqual([{ ifcGuid: 'slab-guid' }])
  })
})
