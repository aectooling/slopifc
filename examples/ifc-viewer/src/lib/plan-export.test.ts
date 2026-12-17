import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc } from '@aectooling/slopifc-wasm'
import type { ViewerModel } from '../types'
import { editFixture } from '../../e2e/edit-fixture-data'
import { planScene, preparePlanExport } from './plan-export'

it('exports the visible column within a rotated workspace crop in engineering or paper units', async () => {
  const wasmUrl = new URL('../../../../packages/wasm/dist/slopifc.wasm', import.meta.url)
  const runtime = await createSlopIfc({ wasmBinary: readFileSync(wasmUrl) })
  const source = new Blob([editFixture.replace('DATA;', `DATA;
#400=IFCDIRECTION((3.,4.));
#401=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,#400);`)])
  const snapshot = await runtime.prepareSnapshot(source, {
    worker: false, render: { coordinateToOrigin: true }, metadata: { entityTypes: ['IfcColumn'], attributes: ['GlobalId'] },
  })
  try {
    const entry = { visible: true, hidden: new Set([100]),
      model: { snapshot, grids: [], workspaceOffset: [-1000, -2, 2000], instances: [100, 4294967396].map(expressID => ({
        expressID, category: 'IFCCOLUMN', levelExpressID: null,
      })) },
    } as unknown as ViewerModel
    const scene = planScene(entry, 'building', false, {
      centerX: 2, centerZ: 0, centerY: 0, sizeX: 0.1, sizeZ: 0.2, sizeY: 4, rotationY: Math.PI / 4,
    })
    expect([...scene.visibleExpressIDs]).toEqual([4294967396])
    const draw = await preparePlanExport(structuredClone(scene), { wasmUrl: wasmUrl.href, blob: source })
    const cut = { absoluteElevationMetres: 1.2 }
    const a = draw({ cut, scale: 50, dxf: { units: 'engineering_m', includeHatches: true } })
    expect(a.trueNorth).toEqual([0.6, 0.8])
    expect([a.elements, a.contours, a.elevation]).toEqual([1, 1, 1.2])
    const svg = await a.svg.text()
    expect(svg).toContain('data-global-id="column-two"')
    expect(svg).not.toContain('column-one')
    const dxf = await a.dxf.text()
    expect(dxf).toContain('$INSUNITS\n70\n6\n')
    expect(dxf).toContain('\nHATCH\n')
    // All four local rectangle corners land at engineering X,Y after clipping.
    const vertices = dxf.split('\nLWPOLYLINE\n')[1].split('\n0\n')[0]
    for (const x of [-0.05, 0.05]) for (const y of [-0.1, 0.1]) {
      expect(vertices).toContain(`10\n${(1002 + (x - y) * Math.SQRT1_2).toFixed(6)}\n20\n${(2000 + (x + y) * Math.SQRT1_2).toFixed(6)}`)
    }
    const b = draw({ cut, scale: 200, dxf: { units: 'paper_mm', includeHatches: false } })
    expect(await b.svg.text()).toContain('data-scale="200"')
    expect(await b.dxf.text()).toContain('$INSUNITS\n70\n4\n')
    expect(await b.dxf.text()).not.toContain('\nHATCH\n')
    expect(draw({ cut: { absoluteElevationMetres: 10 }, scale: 100, dxf: {} }).elements).toBe(0)
    expect(() => draw({ cut, scale: 0, dxf: {} })).toThrow()
    expect(() => draw({ cut, scale: NaN, dxf: {} })).toThrow()

    // P0/P1 regressions: openings & grids remain eligible in building mode for dialog toggles,
    // and sourceNorth falls back cleanly when TrueNorth blob reading fails.
    const withOpeningAndGrid = {
      visible: true,
      hidden: new Set<number>(),
      isolated: null,
      selectedLevels: new Set<number>(),
      model: {
        snapshot: { ...snapshot, grids: [{ expressID: 555, axes: [] }] },
        grids: [],
        instances: [
          { expressID: 4294967396, category: 'IFCCOLUMN', levelExpressID: null },
          { expressID: 777, category: 'IFCOPENINGELEMENT', levelExpressID: null },
        ],
      },
    } as unknown as ViewerModel
    const openScene = planScene(withOpeningAndGrid, 'building', false, null)
    expect(openScene.visibleExpressIDs.has(777)).toBe(true)
    expect(openScene.visibleExpressIDs.has(555)).toBe(true)

    const fallbackDraw = await preparePlanExport(structuredClone(scene), { wasmUrl: 'http://127.0.0.1:1/missing.wasm', blob: source })
    const fb = fallbackDraw({ cut, scale: 100, dxf: {} })
    expect(fb.trueNorth).toEqual([0, 1])
    expect(fb.trueNorthResolved).toBe(false)
  } finally { snapshot.dispose() }
})
