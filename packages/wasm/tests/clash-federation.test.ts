import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { createSlopIfc, type IfcModelSession } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const placement = readFileSync(new URL('../../../src/slopifc/testing/clash-placement.ifc.txt', import.meta.url), 'utf8')
const encode = (text: string) => new TextEncoder().encode(text)
const map = (east: number, crs = 'EPSG:28992', datum = '$') => `
#61=IFCPROJECTEDCRS('${crs}',$,${datum},$,$,$,#5);
#62=IFCMAPCONVERSION(#2,#61,${east}.,385400.,17.,1.,0.,1.);
`
const file = (extra = '') => encode(placement.replace('#37=IFCFURNITURE', extra + '#37=IFCFURNITURE'))
const cross = { betweenModelsOnly: true, setA: [{ modelId: 0, expressIDs: [18] }], setB: [{ modelId: 1, expressIDs: [37] }] }

describe('session federations', () => {
  it('aligns origins without rounding the 1.1 mm overlap, preserves identities, and leaves uploads alone', async () => {
    const rt = await createSlopIfc({ wasmBinary })
    const a = await rt.openSession(file(map(161250)), { worker: false })
    const b = await rt.openSession(file(map(161350)), { worker: false })
    try {
      const { renderData } = await a.prepareSnapshot()
      expect((await rt.detectClashes([a, b], cross)).rows).toHaveLength(0)
      const local = await rt.detectClashes([a, b], { ...cross, alignment: 'local' })
      expect(local.rows[0]?.penetration_depth_m).toBeCloseTo(0.0011, 7)
      expect(local.rows[0]).toMatchObject({
        a: { model_id: 0, express_id: 18, name: 'Cupboard', ifc_class: 'IFCFURNITURE', guid: '0000000000000000000018' },
        b: { model_id: 1, express_id: 37, name: 'Bin', ifc_class: 'IFCFURNITURE', guid: '0000000000000000000037' },
      })
      expect(local.summary.model_digests?.map(m => m.model_id)).toEqual([0, 1])
      const uploads = [{ modelId: 7, renderData: renderData! }]
      expect((await rt.detectClashes(uploads, { hardToleranceM: 1e-6 })).rows[0]?.penetration_depth_m).toBeCloseTo(0.00078125, 7)
      expect((await rt.detectClashes(uploads, { betweenModelsOnly: true })).rows).toHaveLength(0)
      await expect(rt.detectClashes([a, b], { setA: [{ modelId: 2 }] })).rejects.toThrow(/not in the scene/)
      await expect(rt.detectClashes([a, b], { ...cross, memoryLimitBytes: 32 })).rejects.toThrow(/memoryLimitBytes/)
      expect((await rt.detectClashes([a, b], { ...cross, alignment: 'local', representationA: 'Body' })).rows).toHaveLength(1)
    } finally {
      a.dispose()
      b.dispose()
    }
  })

  it('rotates placements and converts millimetre map output to metres before applying tolerances', async () => {
    const rt = await createSlopIfc({ wasmBinary })
    const a = await rt.openSession(file(map(161250)), { worker: false })
    try {
      // The bin centre starts at (0.6989, 0). A quarter turn moves it north.
      // Offsetting the northing by 698.9 mm puts it back on the cupboard axis.
      for (const [x, expected] of [[698.9, 1], [699.1, 0], [700.9, 1], [701.1, 0]] as const) {
        const b = await rt.openSession(file(`
#60=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#61=IFCPROJECTEDCRS('EPSG:28992',$,$,$,$,$,#60);
#62=IFCMAPCONVERSION(#2,#61,${161250000 + x},385399301.1,17000.,0.,1.,1000.);
`), { worker: false })
        try {
          const options = x < 700 ? cross : { ...cross, mode: 'clearance' as const, clearanceM: 0.001 }
          const { rows } = await rt.detectClashes([a, b], options)
          expect(rows).toHaveLength(expected)
          if (rows[0]) expect(x < 700 ? rows[0].penetration_depth_m : rows[0].clearance_distance_m).toBeCloseTo(Math.abs(x - 700) / 1000, 7)
        } finally { b.dispose() }
      }
    } finally { a.dispose() }
  })

  it('uses committed edits and avoids both false positives and false negatives on the map', async () => {
    const rt = await createSlopIfc({ wasmBinary })
    const a = await rt.openSession(file(map(161250)), { worker: false })
    const b = await rt.openSession(encode(placement.replace('0.6989', '100.6989').replace('#37=IFCFURNITURE', map(161150) + '#37=IFCFURNITURE')), { worker: false })
    try {
      await b.prepareSnapshot()
      await b.enterEditing()
      await b.setAttribute(37, 'Name', 'Edited bin')
      const { rows } = await rt.detectClashes([a, b], cross)
      expect(rows[0]?.b.name).toBe('Edited bin')
      expect(rows[0]?.penetration_depth_m).toBeCloseTo(0.0011, 7)
      expect((await rt.detectClashes([a, b], { ...cross, alignment: 'local' })).rows).toHaveLength(0)
    } finally {
      a.dispose()
      b.dispose()
    }
  })

  it('requires a resolved sole 3D map root and allows a separate 2D plan', async () => {
    const rt = await createSlopIfc({ wasmBinary })
    const a = await rt.openSession(file(map(20)), { worker: false })
    const plan = "#63=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Plan',2,1.E-5,#64,$);#64=IFCAXIS2PLACEMENT2D(#65,$);#65=IFCCARTESIANPOINT((0.,0.));"
    const sub = "#66=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#2,$,.MODEL_VIEW.,$);"
    try {
      for (const extra of [
        map(20) + "#63=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);",
        map(20).replace('CONVERSION(#2,', 'CONVERSION(#63,') + plan,
        map(20) + sub.replace('#2,', '#999,'),
      ]) {
        const b = await rt.openSession(file(extra), { worker: false })
        try {
          await expect(rt.detectClashes([a, b], cross)).rejects.toThrow(/context|operation/)
          expect((await rt.detectClashes([a, b], { ...cross, alignment: 'local' })).rows).toHaveLength(1)
        } finally { b.dispose() }
      }
      const b = await rt.openSession(file(map(20) + plan + sub), { worker: false })
      try {
        await b.prepareSnapshot()
        expect((await rt.detectClashes([a, b], cross)).rows).toHaveLength(1)
        await b.enterEditing()
        await b.commit([{ expressID: 63n, attribute: 2, value: { kind: 'integer', value: 3n } }])
        await expect(rt.detectClashes([a, b], cross)).rejects.toThrow(/context/)
        expect((await rt.detectClashes([a, b], { ...cross, alignment: 'local' })).rows).toHaveLength(1)
      } finally { b.dispose() }
    } finally { a.dispose() }
  })

  it('rejects mixed, ambiguous and incompatible operations unless local is explicit', async () => {
    const rt = await createSlopIfc({ wasmBinary })
    const a = await rt.openSession(file(map(20, 'EPSG:28992', "'Datum A'")), { worker: false })
    try {
      for (const op of ['', map(20, '  '), map(20, 'EPSG:1234'), map(20, 'EPSG:28992', "'Datum B'"),
        map(20) + '#63=IFCMAPCONVERSION(#2,#61,20.,0.,0.,1.,0.,1.);']) {
        const b = await rt.openSession(file(op), { worker: false })
        try {
          await expect(rt.detectClashes([a, b], cross)).rejects.toThrow(/CRS|operation/)
          expect((await rt.detectClashes([a, b], { ...cross, alignment: 'local' })).rows).toHaveLength(1)
        } finally { b.dispose() }
      }
    } finally { a.dispose() }
  })

  it('keeps host, assembly, path and non-physical exclusions scoped to the originating file', async () => {
    const rt = await createSlopIfc({ wasmBinary })
    const sessions: IfcModelSession[] = []
    try {
      for (const extra of [
        "#70=IFCELEMENTASSEMBLY('A',$,'Assembly',$,$,$,$,$,$,$);#71=IFCRELAGGREGATES('G',$,$,$,#70,(#18,#37));",
        "#71=IFCRELCONNECTSPATHELEMENTS('P',$,$,$,$,#18,#37,(),(),.ATSTART.,.ATEND.);",
        "#72=IFCBUILDINGELEMENTPROXY('S',$,'Void',$,$,#7,#17,$,.PROVISIONFORVOID.);",
        "#73=IFCOPENINGELEMENT('O',$,'Opening',$,$,#7,$,$,$);#74=IFCRELVOIDSELEMENT('V',$,$,$,#18,#73);#75=IFCRELFILLSELEMENT('F',$,$,$,#73,#37);",
      ]) sessions.push(await rt.openSession(file(extra), { worker: false }))
      const all = await rt.detectClashes(sessions)
      const between = await rt.detectClashes(sessions, { betweenModelsOnly: true })
      expect(all.rows.filter(r => r.a.model_id === r.b.model_id).map(r => r.a.model_id)).toEqual([2])
      expect(between.rows).toEqual(all.rows.filter(r => r.a.model_id !== r.b.model_id))
      const limited = await rt.detectClashes(sessions, {
        betweenModelsOnly: true, strictComplete: true, maxFindings: between.rows.length,
      })
      expect(limited.rows).toEqual(between.rows)
      expect(between.rows.some(r => r.a.express_id === r.b.express_id)).toBe(true)
      expect(all.rows.some(r => r.a.express_id === 72 || r.b.express_id === 72)).toBe(false)
      const hosted = await rt.detectClashes(sessions, { ignoreHosted: false, setA: [{ modelId: 3 }], setB: [{ modelId: 3 }] })
      expect(hosted.rows).toHaveLength(1)
      const unfiltered = await rt.detectClashes(sessions, { exclusionFlags: 0 })
      expect(unfiltered.rows.some(r => r.a.express_id === 72 || r.b.express_id === 72)).toBe(true)
      expect(unfiltered.rows.length).toBeGreaterThan(all.rows.length + 2)
    } finally { sessions.forEach(session => session.dispose()) }
  })

  it('retains IFC2X3 map properties after snapshot preparation', async () => {
    const legacy = placement.replace('IFC4', 'IFC2X3').replace('#37=IFCFURNITURE', `
#70=IFCPROPERTYSINGLEVALUE('Name',$,IFCLABEL('EPSG:28992'),$);
#71=IFCPROPERTYSET('C',$,'ePSet_ProjectedCRS',$,(#70));
#72=IFCRELDEFINESBYPROPERTIES('R',$,$,$,(#1),#71);
#73=IFCPROPERTYSINGLEVALUE('Eastings',$,IFCLENGTHMEASURE(161250.),$);
#74=IFCPROPERTYSINGLEVALUE('Northings',$,IFCLENGTHMEASURE(385400.),$);
#75=IFCPROPERTYSINGLEVALUE('OrthogonalHeight',$,IFCLENGTHMEASURE(17.),$);
#76=IFCPROPERTYSET('M',$,'ePSet_MapConversion',$,(#73,#74,#75));
#77=IFCRELDEFINESBYPROPERTIES('S',$,$,$,(#1),#76);
#37=IFCFURNITURE`)
    const rt = await createSlopIfc({ wasmBinary })
    const a = await rt.openSession(file(map(161250)), { worker: false })
    const b = await rt.openSession(encode(legacy.replaceAll('IFCFURNITURE', 'IFCWALL')), { worker: false })
    try {
      const before = await rt.detectClashes([a, b], cross)
      expect(before.rows).toHaveLength(1)
      await b.prepareSnapshot()
      expect((await rt.detectClashes([a, b], cross)).rows).toEqual(before.rows)
    } finally {
      a.dispose()
      b.dispose()
    }
  })

  it('matches ASCII case and padding without collapsing distinct Unicode names or datums', async () => {
    const rt = await createSlopIfc({ wasmBinary })
    const a = await rt.openSession(file(map(20, 'SS', "'SS'")), { worker: false })
    try {
      for (const [name, datum] of [['\u00df', 'SS'], ['SS\u00a0', 'SS'], ['SS', '\u00df'], ['SS', '\u00a0SS'], [' ss ', ' sS ']] as const) {
        const b = await rt.openSession(file(map(20, name, `'${datum}'`)), { worker: false })
        try {
          const report = rt.detectClashes([a, b], cross)
          if (name === ' ss ') expect((await report).rows).toHaveLength(1)
          else await expect(report).rejects.toThrow(/conflicting CRS/)
        } finally { b.dispose() }
      }
    } finally { a.dispose() }
  })

  it('charges metadata in all sessions and scene execution to one work budget', async () => {
    const rt = await createSlopIfc({ wasmBinary })
    const padding = Array.from({ length: 500 }, (_, i) => `#${100 + i}=IFCCARTESIANPOINT((0.,0.,0.));`).join('\n')
    const a = await rt.openSession(file(padding), { worker: false })
    const b = await rt.openSession(file(padding), { worker: false })
    try {
      const options = { betweenModelsOnly: true, workBudget: 800, setA: [], setB: [] }
      expect((await rt.detectClashes([a], options)).rows).toHaveLength(0)
      await expect(rt.detectClashes([a, b], options)).rejects.toThrow(/WorkBudget.*800/)
      // Both packets fit in 1,200 ticks. Loading 500 set members must consume
      // the remaining allowance, even though set B selects no products.
      const setA = Array.from({ length: 500 }, () => ({ modelId: 0, expressIDs: [18] }))
      await expect(rt.detectClashes([a, b], { ...options, setA, workBudget: 1200 })).rejects.toThrow(/WorkBudget.*1200/)
      await expect(rt.detectClashes([a, b], { ...options, workBudget: 0, cancelAtWork: 800 })).rejects.toThrow(/Cancelled/)
      expect((await rt.detectClashes([a, b], { ...cross, workBudget: 0 })).rows).toHaveLength(1)
    } finally {
      a.dispose()
      b.dispose()
    }
  })
})
