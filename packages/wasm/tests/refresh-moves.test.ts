import { execFile } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
import { expect, it } from 'vitest'
import { createSlopIfc, type EditValue, type IfcGeometryRefresh, type IfcRenderData } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const xyz = (expressID: bigint, ...v: number[]) => ({
  expressID, attribute: 0, value: { kind: 'list', values: v.map(value => ({ kind: 'real64', value })) } as EditValue,
})

function document(rows: string, schema = 'IFC4') {
  return new TextEncoder().encode(`ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('refresh'),'2;1');
FILE_NAME('moves.ifc','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('${schema}'));
ENDSEC;
DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCDIRECTION((0.,0.,1.));
#3=IFCAXIS2PLACEMENT3D(#1,$,$);
#4=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#5=IFCUNITASSIGNMENT((#4));
#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#3,$);
#7=IFCPROJECT('0YvctVUKr0kugbFTf53O9L',$,'Moves',$,$,$,$,(#6),#5);
${rows}
ENDSEC;
END-ISO-10303-21;`)
}

// Two different, offset solids per product and a shared, nested placement.
// One sibling stays still. The scene is far from the engineering origin.
function source(count = 2, extra = '', schema = 'IFC4') {
  const products = Array.from({ length: count }, (_, i) =>
    `#${100 + i}=IFCPLATE('${String(i + 1).padStart(22, '0')}',$,'Plate',$,$,#25,#16,$,$);`).join('\n')
  return document(`
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.6);
#11=IFCEXTRUDEDAREASOLID(#10,#3,#2,0.1);
#12=IFCCARTESIANPOINT((1.25,0.5,0.));
#13=IFCAXIS2PLACEMENT3D(#12,$,$);
#14=IFCEXTRUDEDAREASOLID(#10,#13,#2,0.2);
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11,#14));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
#17=IFCCARTESIANPOINT((432100.,876500.,3.));
#18=IFCDIRECTION((1.,0.,0.));
#19=IFCAXIS2PLACEMENT3D(#17,#2,#18);
#20=IFCLOCALPLACEMENT($,#19);
#21=IFCCARTESIANPOINT((3.,5.,-1.));
#22=IFCAXIS2PLACEMENT3D(#21,$,$);
#23=IFCLOCALPLACEMENT(#20,#22);
#24=IFCAXIS2PLACEMENT3D(#12,$,$);
#25=IFCLOCALPLACEMENT(#23,#24);
#26=IFCCARTESIANPOINT((432108.,876502.,3.));
#27=IFCAXIS2PLACEMENT3D(#26,$,$);
#28=IFCLOCALPLACEMENT($,#27);
#29=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Static',$,$,#28,#16,$,$);
${products}
${extra}`, schema)
}

function moves(result: IfcGeometryRefresh) {
  expect(result.kind).toBe('moves')
  if (result.kind !== 'moves') throw new Error(result.kind)
  expect(result.rows).toBeInstanceOf(Uint32Array)
  expect(result.matrices).toBeInstanceOf(Float32Array)
  expect(new Set(result.rows).size).toBe(result.rows.length)
  expect(result.matrices.length).toBe(16 * result.rows.length)
  expect(result.counts.retainedBytes).toBe(result.rows.length * 68)
  expect(result).not.toHaveProperty('renderData')
  return result
}

function apply(data: IfcRenderData, result: ReturnType<typeof moves>) {
  for (const [i, row] of result.rows.entries()) {
    expect(data.entities.expressIDs[data.instances.entityIndices[row]!]).not.toBe(29n)
    data.instances.matrices.set(result.matrices.subarray(i * 16, i * 16 + 16), row * 16)
  }
}

it('bypasses both product ceilings for a rigid subtree, keeping traversal and output bounded', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(source(300))
  try {
    const data = model.prepareEditedGeometry().renderData
    const scene = model.openGeometryRefreshScene({ modelOrigin: data.modelOrigin, sceneProducts: data.entities.expressIDs.length })
    model.edit.commit([xyz(18n, 0, 1, 0)])
    const short = model.refreshGeometry(scene, { maxVisits: 2 })
    expect(short).toMatchObject({ kind: 'full_refresh_required', reason: 'routing_budget' })
    model.discardGeometryRefresh(short)
    expect(() => model.refreshGeometry(scene, { maxRequestBytes: 1 })).toThrow()
    const result = moves(model.refreshGeometry(scene, { maxProducts: 1, scenePercent: 1, maxRequestBytes: 600 * 68 }))
    expect(result.rows).toHaveLength(600)
    expect(result.counts.affected).toBe(300)
    expect(model.getEditedGeometryStats().projectedRows).toBe(0)
    model.publishGeometryRefresh(scene, result)
    apply(data, result)
    const oracle = model.prepareEditedGeometry({ modelOrigin: data.modelOrigin }).renderData
    expect(data.instances.matrices).toEqual(oracle.instances.matrices)
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

it('uses the original basis across commits, discard, publication, undo and redo', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(source())
  try {
    const data = model.prepareEditedGeometry().renderData
    const options = { modelOrigin: data.modelOrigin, sceneProducts: 3 }
    let scene = model.openGeometryRefreshScene(options)
    const other = model.openGeometryRefreshScene(options)
    const frame = scene.frame
    const original = data.instances.matrices.slice()
    model.edit.commit([xyz(21n, 2, 7, 0)])
    const dropped = moves(model.refreshGeometry(scene))
    expect(() => model.publishGeometryRefresh(other, dropped)).toThrow()
    model.discardGeometryRefresh(dropped)
    expect(() => model.publishGeometryRefresh(scene, dropped)).toThrow()
    model.closeGeometryRefreshScene(other)
    const stale = moves(model.refreshGeometry(scene))
    for (let i = 1; i <= 24; i++) {
      model.edit.commit([xyz(18n, Math.cos(i / 7), Math.sin(i / 7), 0)])
      const patch = moves(model.refreshGeometry(scene))
      expect(patch.rows).toHaveLength(4)
      expect(patch.fromRenderedRevision).toBe(scene.revision)
      scene = model.publishGeometryRefresh(scene, patch)
      expect(scene.frame).toEqual(frame)
      expect(scene.sceneProducts).toBe(3)
      apply(data, patch)
      if (i === 1) {
        expect(patch.counts.changedRows).toBe(2)
        expect(() => model.publishGeometryRefresh(scene, stale)).toThrow()
      }
      const oracle = model.prepareEditedGeometry({ modelOrigin: data.modelOrigin }).renderData
      for (const [k, value] of oracle.instances.matrices.entries()) expect(data.instances.matrices[k]).toBeCloseTo(value, 5)
    }
    const previous = data.instances.matrices.slice()
    model.edit.commit([xyz(18n, 1, 0, 0), xyz(21n, 3, 5, -1)])
    for (const [step, expected] of [original, previous, original].entries()) {
      if (step === 1) model.edit.undo()
      if (step === 2) model.edit.redo()
      const patch = moves(model.refreshGeometry(scene))
      scene = model.publishGeometryRefresh(scene, patch)
      apply(data, patch)
      expect(data.instances.matrices).toEqual(expected)
    }
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

it('keeps the layout over metadata edits and replaces it only with a known full table', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(source())
  try {
    const data = model.prepareEditedGeometry().renderData
    const options = { modelOrigin: data.modelOrigin }
    let scene = model.openGeometryRefreshScene(options)
    model.edit.commit([{ expressID: 100n, attribute: 2, value: { kind: 'string', value: 'Changed' } }])
    const label = model.refreshGeometry(scene)
    expect(label).toMatchObject({ kind: 'patch', metadataOnly: true })
    scene = model.publishGeometryRefresh(scene, label)
    // Reparent the inner placement, then replace the outer basis location.
    model.edit.commit([{ expressID: 23n, attribute: 0, value: { kind: 'ref', expressID: 28n } }])
    model.edit.commit([{ expressID: 27n, attribute: 0, value: { kind: 'ref', expressID: 17n } }])
    const moved = moves(model.refreshGeometry(scene))
    scene = model.publishGeometryRefresh(scene, moved)
    expect(moved.rows).toHaveLength(data.instances.count)
    for (const [i, row] of moved.rows.entries()) data.instances.matrices.set(moved.matrices.subarray(16 * i, 16 * i + 16), 16 * row)
    expect(data.instances.matrices).toEqual(model.prepareEditedGeometry(options).renderData.instances.matrices)
    model.edit.commit([{ expressID: 10n, attribute: 3, value: { kind: 'real64', value: 0.4 } }])
    const shape = model.refreshGeometry(scene)
    expect(shape.kind).toBe('patch')
    scene = model.publishGeometryRefresh(scene, shape)
    model.edit.commit([xyz(21n, 5, 6, 7)])
    const unbound = model.refreshGeometry(scene)
    expect(unbound.kind).toBe('patch')
    model.discardGeometryRefresh(unbound)
    model.closeGeometryRefreshScene(scene)
    const fresh = model.prepareEditedGeometry(options)
    // The discarded patch also exposed rows at this revision.
    const ambiguous = model.openGeometryRefreshScene(options)
    scene = model.openGeometryRefreshScene({ modelOrigin: fresh.renderData.modelOrigin })
    model.edit.commit([xyz(21n, 2, 3, 4)])
    const fallback = model.refreshGeometry(ambiguous)
    expect(fallback).toMatchObject({ kind: 'full_refresh_required', reason: 'frame' })
    model.discardGeometryRefresh(fallback)
    model.closeGeometryRefreshScene(ambiguous)
    model.discardGeometryRefresh(moves(model.refreshGeometry(scene)))
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

it('keeps mixed edits, shared shape points, openings, invalid axes and alignment paths on ordinary routing', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const voids = `#30=IFCOPENINGELEMENT('0YvctVUKr0kugbFTf53O9N',$,'Opening',$,$,#28,#16,$,$);
#31=IFCRELVOIDSELEMENT('0YvctVUKr0kugbFTf53O9O',$,$,$,#100,#30);`
  for (const { extra, edits, schema } of [
    { extra: '', edits: [xyz(21n, 1, 2, 3), { expressID: 100n, attribute: 2, value: { kind: 'string', value: 'Label' } as const }] },
    { extra: '', edits: [xyz(12n, 1, 2, 3)] },
    { extra: voids, edits: [xyz(21n, 1, 2, 3)] },
    { extra: '', edits: [xyz(18n, 0, 0, 0)] },
    { extra: "#30=IFCALIGNMENT('0YvctVUKr0kugbFTf53O9N',$,'Alignment',$,$,#23,$,$);", edits: [xyz(21n, 2, 3, 4)], schema: 'IFC4X3_ADD2' },
    { extra: '', edits: [{ expressID: 23n, attribute: 0, value: { kind: 'ref', expressID: 25n } as const }] },
  ]) {
    const model = await runtime.open(source(2, extra, schema))
    try {
      const data = model.prepareEditedGeometry().renderData
      const scene = model.openGeometryRefreshScene({ modelOrigin: data.modelOrigin, sceneProducts: 3 })
      model.edit.commit(edits)
      const routed = model.refreshGeometry(scene)
      expect(routed).toMatchObject({ kind: 'full_refresh_required', reason: 'product_ceiling' })
      model.discardGeometryRefresh(routed)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('round-trips snapshot moves in local and packaged worker sessions', async () => {
  const slot = (source: Uint8Array, expressID: number, coordinates: number[], rows: number[], stationary?: 'plate' | 'block' | 'georef') =>
    JSON.stringify({ input: Buffer.from(source).toString('base64'), expressID, coordinates, rows, stationary })
  await promisify(execFile)('bun', [fileURLToPath(new URL('fixtures/refresh-moves.mjs', import.meta.url)),
    slot(slottedPlate(false, false, false, true), 17, [0, 511.99998, 0], [100]),
    slot(slottedPlate(true, true, false, true), 18, [1, 0, 0], [100]),
    slot(twinPlate({}), 17, [0, 511.99998, 0], [100, 100]),
    slot(twinPlate({ mapped: true }), 17, [0, 511.950007, 0], [100, 100]),
    slot(twinPlate({ assembly: true }), 17, [0, 511.950007, 0], [100, 101]),
    slot(twinPlate({ assembly: true, mapped: true, turn: true }), 18, [1, 0, 0], [100, 101]),
    slot(twinPlate({ assembly: true, mapped: true, stationary: true }), 17, [0, 511.950007, 0], [100, 101], 'plate'),
    slot(facetedBlock('triangles'), 17, [0, 0, 0], [100, 101], 'block'),
    slot(georeferenced(), 17, [6000512000.091553, 0, 0], [100, 101], 'georef'),
  ], { timeout: 30_000 })
}, 35_000)

function georeferenced(axis = 0, groundFirst = false) {
  const xy = (x: number, y: number) => axis ? `${y},${x}` : `${x},${y}`
  const ground = `#90=IFCPLATE('0YvctVUKr0kugbFTf53O9N',$,'Ground',$,$,#46,#43,$,$);`
  const source = document(`
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1000.,1000.);
#11=IFCEXTRUDEDAREASOLID(#10,#3,#2,1000.);
#30=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));
#17=IFCCARTESIANPOINT((${xy(6000512000.153553, 0)},0.));
#19=IFCAXIS2PLACEMENT3D(#17,$,$);
#20=IFCLOCALPLACEMENT($,#19);
#21=IFCCARTESIANPOINT((${xy(6000511000.081553, 0)},0.));
#22=IFCAXIS2PLACEMENT3D(#21,$,$);
#23=IFCLOCALPLACEMENT($,#22);
#40=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,${xy(1400000, 400000)});
#41=IFCEXTRUDEDAREASOLID(#40,#3,#2,1000.);
#42=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#41));
#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));
#44=IFCCARTESIANPOINT((${xy(6000000000, 0)},-2000.));
#45=IFCAXIS2PLACEMENT3D(#44,$,$);
#46=IFCLOCALPLACEMENT($,#45);
${groundFirst ? ground : ''}
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Moving',$,$,#20,#16,$,$);
#101=IFCPLATE('0YvctVUKr0kugbFTf53O9P',$,'Stationary',$,$,#23,#16,$,$);
${groundFirst ? '' : ground}`)
  return new TextEncoder().encode(new TextDecoder().decode(source).replace('.LENGTHUNIT.,$,.METRE.', '.LENGTHUNIT.,.MILLI.,.METRE.'))
}

it('keeps georeferenced clearance when a move changes the first uploaded reference', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const axis of [0, 1]) for (const stationary of [false, true]) {
    const model = await runtime.open(georeferenced(axis, stationary))
    try {
      const previous = model.prepareEditedGeometry().renderData
      const { renderData: data, stats } = model.prepareEditedGeometry()
      const scene = (modelOrigin: Float64Array) => model.openGeometryRefreshScene({
        modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      const indexed = scene(data.modelOrigin), ordinary = scene(previous.modelOrigin)
      const unknown = scene(data.modelOrigin.slice())
      const position = (table: IfcRenderData, id: bigint) => {
        const row = Array.from(table.instances.entityIndices, i => table.entities.expressIDs[i]).indexOf(id)
        expect(row).toBeGreaterThanOrEqual(0)
        return table.instances.matrices[16 * row + 12 + axis]!
      }
      const target = 6000512000.091553
      model.edit.commit([xyz(17n, axis ? 0 : target, axis ? target : 0, 0)])
      const fresh = model.prepareEditedGeometry().renderData
      expect(fresh.modelOrigin).toEqual(data.modelOrigin)
      const expected = position(fresh, 100n)
      for (const active of [indexed, ordinary, unknown]) {
        const result = model.refreshGeometry(active, { fullRefresh: 'capped' })
        if (stationary && active !== unknown) {
          expect(result.kind).toBe(active === indexed ? 'moves' : 'patch')
          if (result.kind === 'moves') apply(data, result)
          expect(position(result.kind === 'patch' ? result.renderData! : data, 100n)).toBe(expected)
          model.discardGeometryRefresh(result)
        } else {
          if (result.kind !== 'full') throw new Error(result.kind)
          expect(result.reason).toBe('frame')
          expect(position(result.geometry.renderData, 100n)).toBe(expected)
          expect(Math.fround(expected - 0.5) - Math.fround(position(fresh, 101n) + 0.5)).toBe(2 ** -15)
        }
        model.closeGeometryRefreshScene(active)
      }
    } finally { model.close() }
  }
})

it('checks stationary and child rows when the reference moves or disappears', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const edit of ['stationary', 'child', 'delete', 'mixed', 'empty']) {
    const child = edit === 'child'
    const remove = ['delete', 'mixed', 'empty'].includes(edit)
    const target = child ? [6000512000, 2000, 0] : [6000511000.0764, 0, 0]
    const source = new TextDecoder().decode(georeferenced())
      .replace('6000512000.153553,0', child ? '6000513000.001,2000' : remove ? '6000511000.0764,0' : '6000510000.001,0')
      .replace('6000511000.081553', child ? '6000511000.081553' : '6000512000.091553')
      .replace('#100=IFCPLATE', (remove ? `
#51=IFCCARTESIANPOINT((6000510000.001,2000.,0.));
#52=IFCAXIS2PLACEMENT3D(#51,$,$);
#53=IFCLOCALPLACEMENT($,#52);
#99=IFCPLATE('0YvctVUKr0kugbFTf53O9Q',$,'First',$,$,#53,#16,$,$);
` : '') + '#100=IFCPLATE')
      .replace('ENDSEC;\nEND-ISO', (child ? `
#24=IFCCARTESIANPOINT((0.091553,-2000.,0.));
#25=IFCAXIS2PLACEMENT3D(#24,$,$);
#26=IFCLOCALPLACEMENT(#20,#25);
#103=IFCPLATE('0YvctVUKr0kugbFTf53O9Q',$,'Child',$,$,#26,#16,$,$);
` : '') + 'ENDSEC;\nEND-ISO')
    const model = await runtime.open(new TextEncoder().encode(source))
    try {
      const { renderData, stats } = model.prepareEditedGeometry()
      const scene = (modelOrigin: Float64Array) => model.openGeometryRefreshScene({
        modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      const indexed = scene(renderData.modelOrigin), ordinary = scene(renderData.modelOrigin.slice())
      expect(indexed.frame!.referenceProduct).toBe(remove ? 99n : 100n)
      if (remove) model.edit.removeProducts(edit === 'empty' ? [99n, 100n, 101n, 90n] : [99n])
      else model.edit.commit([xyz(17n, ...target)])
      if (edit === 'mixed') model.edit.commit([xyz(17n, target[0]!, 1, 0)])
      const fresh = model.prepareEditedGeometry({ modelOrigin: renderData.modelOrigin }).renderData
      for (const active of [indexed, ordinary]) {
        const result = model.refreshGeometry(active, { fullRefresh: 'capped' })
        if (edit === 'empty') {
          if (result.kind !== 'patch') throw new Error(result.kind)
          expect(result.removed).toEqual([90n, 99n, 100n, 101n])
          const next = model.publishGeometryRefresh(active, result)
          expect(next.frame!.referenceProduct).toBe(0n)
          expect(next.frame!.origin).toEqual(active.frame!.origin)
          model.closeGeometryRefreshScene(next)
          continue
        }
        if (result.kind !== 'full') throw new Error(edit + ': ' + result.kind)
        expect(result.reason).toBe('frame')
        const data = result.geometry.renderData
        expect(data.modelOrigin).toEqual(renderData.modelOrigin)
        expect(data.instances.matrices).toEqual(fresh.instances.matrices)
        const x = (id: bigint) => {
          const row = Array.from(data.instances.entityIndices, i => data.entities.expressIDs[i]).indexOf(id)
          expect(row).toBeGreaterThanOrEqual(0)
          return data.instances.matrices[16 * row + 12]!
        }
        const left = x(child ? 101n : 100n), right = x(child ? 103n : 101n)
        expect(Math.fround(right - 0.5) - Math.fround(left + 0.5)).toBe(2 ** -15)
        const reopened = scene(data.modelOrigin)
        expect(reopened.frame!.referenceProduct).toBe(0n)
        expect(reopened.frame!.reference).toEqual([0, 0, 0])
        model.closeGeometryRefreshScene(reopened)
        model.closeGeometryRefreshScene(active)
      }
    } finally { model.close() }
  }
})

// When the map cancels the large source offset, the remaining 20 µm
// disappears in the registered matrix and becomes visible at the target.
function facetedBlock(type: 'triangles' | 'polygons' | 'brep', mapped = true, distant = true, scale = 1) {
  const origin = distant ? 32768.00002 : 0
  const offset = !mapped && distant ? 32768 : 0
  const corners = [[0, 0], [1, 0], [1, 1], [0, 1]] as const
  const points = [0, 1].flatMap(z => corners.map(([x, y]) => `(${(origin + x).toFixed(5)},${y}.,${z}.)`))
  const faces = [[1, 4, 3, 2], [5, 6, 7, 8], [1, 2, 6, 5], [2, 3, 7, 6], [3, 4, 8, 7], [4, 1, 5, 8]]
  const refs = faces.map((_, i) => '#' + (60 + i)).join(',')
  const solid = type === 'brep' ? `
${points.map((pt, i) => `#${201 + i}=IFCCARTESIANPOINT(${pt});`).join('\n')}
${faces.map((face, i) => `#${220 + i}=IFCPOLYLOOP((${face.map(n => '#' + (200 + n)).join(',')}));
#${230 + i}=IFCFACEOUTERBOUND(#${220 + i},.T.);
#${60 + i}=IFCFACE((#${230 + i}));`).join('\n')}
#10=IFCCLOSEDSHELL((${refs}));
#11=IFCFACETEDBREP(#10);` : `
#10=IFCCARTESIANPOINTLIST3D((${points.join(',')}));
${type === 'polygons' ? `${faces.map((face, i) => `#${60 + i}=IFCINDEXEDPOLYGONALFACE((${face.join(',')}));`).join('\n')}
#11=IFCPOLYGONALFACESET(#10,.T.,(${refs}),$);` :
    '#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((1,3,2),(1,4,3),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$);'}`
  return document(`
${solid}
#30=IFCSHAPEREPRESENTATION(#6,'Body','${type === 'brep' ? 'Brep' : 'Tessellation'}',(#11));
${mapped ? `#32=IFCREPRESENTATIONMAP(#3,#30);
#33=IFCCARTESIANPOINT((${distant ? -32768 * scale : 0}.,0.,0.));
#34=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#33,${scale}.,$);
#36=IFCMAPPEDITEM(#32,#34);
#15=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#36));` : ''}
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#${mapped ? 15 : 30}));
#17=IFCCARTESIANPOINT((512.125,0.,0.));
#18=IFCDIRECTION((1.,0.,0.));
#19=IFCAXIS2PLACEMENT3D(#17,#2,#18);
#20=IFCLOCALPLACEMENT($,#19);
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Moving block',$,$,#20,#16,$,$);
#40=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
#41=IFCEXTRUDEDAREASOLID(#40,#3,#2,1.);
#42=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#41));
#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));
#44=IFCCARTESIANPOINT((${offset - 0.49999},0.5,0.));
#45=IFCAXIS2PLACEMENT3D(#44,$,$);
#46=IFCLOCALPLACEMENT($,#45);
#101=IFCPLATE('0YvctVUKr0kugbFTf53O9P',$,'Stationary block',$,$,#46,#43,$,$);
#80=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1400.,400.);
#81=IFCEXTRUDEDAREASOLID(#80,#3,#2,1.);
#82=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#81));
#83=IFCPRODUCTDEFINITIONSHAPE($,$,(#82));
#84=IFCCARTESIANPOINT((${offset}.,0.,-2.));
#85=IFCAXIS2PLACEMENT3D(#84,$,$);
#86=IFCLOCALPLACEMENT($,#85);
#90=IFCPLATE('0YvctVUKr0kugbFTf53O9N',$,'Ground',$,$,#86,#83,$,$);`)
}

it.each(['triangles', 'polygons', 'brep'] as const)('preserves local anchors for %s beside a stationary block', async type => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const [mapped, distant, scale] of [
    [false, false, 1], [true, false, 1], [false, true, 1], [true, true, 1], [true, true, 2],
  ] as const) {
    const model = await runtime.open(facetedBlock(type, mapped, distant, scale))
    try {
      const options = { modelOrigin: [!mapped && distant ? 32768 : 0, 0, 0] }
      const { renderData, stats } = model.prepareEditedGeometry(options)
      const scene = model.openGeometryRefreshScene({
        ...options, modelOrigin: renderData.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      const x = (data: IfcRenderData, id: bigint) => {
        const row = Array.from(data.instances.entityIndices, i => data.entities.expressIDs[i]).indexOf(id)
        expect(row).toBeGreaterThanOrEqual(0)
        return data.instances.matrices[16 * row + 12]!
      }
      expect(x(renderData, 100n)).toBe(Math.fround(512.125 + (distant ? scale * 0.00002 : 0)))
      model.edit.commit(distant ? [xyz(17n, 0, 0, 0)] : [xyz(18n, 0, 1, 0)])
      const result = model.refreshGeometry(scene)
      const fresh = model.prepareEditedGeometry(options).renderData
      if (distant) {
        if (result.kind !== 'patch') throw new Error(result.kind)
        const tx = x(result.renderData!, 100n)
        expect(tx).toBe(x(fresh, 100n))
        expect(tx).toBe(Math.fround(scale * 0.00002))
        expect(tx - Math.fround(x(fresh, 101n) + 0.5)).toBeGreaterThan(0)
      } else {
        apply(renderData, moves(result))
        expect(renderData.instances.matrices).toEqual(fresh.instances.matrices)
      }
      model.discardGeometryRefresh(result)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('rejects a mapped master whose retry midpoint rounds to the product placement', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(document(`
#8=IFCCARTESIANPOINT((10.00002,0.,0.));
#9=IFCAXIS2PLACEMENT3D(#8,$,$);
#10=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.012);
#11=IFCEXTRUDEDAREASOLID(#10,#9,#2,0.125);
#30=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
#32=IFCREPRESENTATIONMAP(#3,#30);
#33=IFCCARTESIANPOINT((-10.,0.,-0.0625));
#34=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#33,1.,$);
#36=IFCMAPPEDITEM(#32,#34);
#15=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#36));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
#17=IFCCARTESIANPOINT((512.125,0.,1.));
#19=IFCAXIS2PLACEMENT3D(#17,$,$);
#20=IFCLOCALPLACEMENT($,#19);
#100=IFCCOLUMN('0YvctVUKr0kugbFTf53O9M',$,'Bolt',$,$,#20,#16,$,$);`))
  try {
    const options = { modelOrigin: [0, 0, 0], curveQuality: { chordErrorMetres: 0.0005, maxAngleRadians: 0.1, maxSegments: 4096 } }
    const { renderData, stats } = model.prepareEditedGeometry(options)
    expect([...renderData.instances.matrices.slice(12, 15)]).toEqual([512.125, 0, 1])
    expect(renderData.geometries.bounds![2]).toBeLessThan(0)
    expect(renderData.geometries.bounds![5]).toBeGreaterThan(0)
    const scene = model.openGeometryRefreshScene({
      ...options, modelOrigin: renderData.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
    })
    model.edit.commit([xyz(17n, 0, 0, 0)])
    const result = model.refreshGeometry(scene)
    if (result.kind !== 'patch') throw new Error(result.kind)
    const fresh = model.prepareEditedGeometry(options).renderData
    expect(fresh.instances.matrices[12]).toBeGreaterThan(0)
    expect(result.renderData!.instances.matrices).toEqual(fresh.instances.matrices)
    model.discardGeometryRefresh(result)
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

// Each map doubles the radius. The final circle needs exactly 32 chords
// before rotation and 33 after the composed stretch rounds upwards.
function column(radius: number, depth = 0) {
  const maps = Array.from({ length: depth }, (_, i) => {
    const id = 30 + i * 3
    return `#${id}=IFCREPRESENTATIONMAP(#3,#${i ? id - 1 : 15});
#${id + 1}=IFCMAPPEDITEM(#${id},#29);
#${id + 2}=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#${id + 1}));`
  })
  return document(`
#10=IFCCIRCLEPROFILEDEF(.AREA.,$,$,${radius / 2 ** depth});
#11=IFCEXTRUDEDAREASOLID(#10,#3,#2,3.);
#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.1,0.1);
#13=IFCEXTRUDEDAREASOLID(#12,#3,#2,1.);
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(${depth ? '#13,' : ''}#11));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#${depth ? 29 + depth * 3 : 15}));
#17=IFCDIRECTION((0.,0.,1.));
#18=IFCDIRECTION((1.,0.,0.));
#19=IFCAXIS2PLACEMENT3D(#21,#17,#18);
#20=IFCLOCALPLACEMENT($,#19);
#21=IFCCARTESIANPOINT((0.,0.,0.));
#29=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,2.,$);
${maps.join('\n')}
#100=IFCCOLUMN('0YvctVUKr0kugbFTf53O9M',$,'Column',$,$,#20,#16,$,$);`)
}

it('can prepare an owned mesh larger than scratch while sealed and register again after entering editing', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(column(0.10383626555797539))
  try {
    await model.prepare({ render: {}, semanticIndex: true })
    const options = { modelOrigin: [0, 0, 0] }
    const sealed = model.prepareEditedGeometry(options).renderData
    expect(sealed.vertexChunks[0]!.byteLength).toBeGreaterThan(1024)
    await model.enterEditing()
    const before = model.openGeometryRefreshScene({ modelOrigin: sealed.modelOrigin })
    const current = model.prepareEditedGeometry(options).renderData
    const after = model.openGeometryRefreshScene({ modelOrigin: current.modelOrigin })
    model.edit.commit([xyz(21n, 1, 2, 3)])
    const ordinary = model.refreshGeometry(before)
    if (ordinary.kind !== 'patch') throw new Error(ordinary.kind)
    const moved = moves(model.refreshGeometry(after))
    expect(moved.matrices).toEqual(ordinary.renderData!.instances.matrices)
    model.discardGeometryRefresh(moved)
    model.discardGeometryRefresh(ordinary)
    model.closeGeometryRefreshScene(before)
    model.closeGeometryRefreshScene(after)
  } finally { model.close() }
})

it('resamples a rotating column at the default chord boundary but can translate it', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(column(0.10383626555797539))
  try {
    const options = { modelOrigin: [0, 0, 0] }
    const data = model.prepareEditedGeometry(options).renderData
    expect([...data.geometries.vertexCounts]).toEqual([64])
    let scene = model.openGeometryRefreshScene({ ...options, modelOrigin: data.modelOrigin })
    model.edit.commit([xyz(21n, 1, 2, 3)])
    const translation = moves(model.refreshGeometry(scene))
    expect([...translation.matrices.slice(12, 15)]).toEqual([1, 2, 3])
    scene = model.publishGeometryRefresh(scene, translation)
    model.edit.commit([xyz(17n, 1, 1, 3)])
    const patch = model.refreshGeometry(scene)
    if (patch.kind !== 'patch') throw new Error(patch.kind)
    const oracle = model.prepareEditedGeometry(options).renderData
    expect([...oracle.geometries.vertexCounts]).toEqual([66])
    expect(patch.renderData!.vertexChunks).toEqual(oracle.vertexChunks)
    expect(patch.renderData!.indexChunks).toEqual(oracle.indexChunks)
    scene = model.publishGeometryRefresh(scene, patch)
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

it('rechecks the segment cap for direct, mapped and nested items after rotation', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const curveQuality = { chordErrorMetres: 0.0009630546655606228, maxAngleRadians: 0.35, maxSegments: 32 }
  for (const depth of [0, 1, 2]) {
    const model = await runtime.open(column(0.2, depth))
    try {
      const options = { curveQuality, modelOrigin: [0, 0, 0] }
      const { renderData: data, stats } = model.prepareEditedGeometry(options)
      expect([...data.geometries.vertexCounts]).toEqual(depth ? [8, 64] : [64])
      const scene = model.openGeometryRefreshScene({
        ...options, modelOrigin: data.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      model.edit.commit([xyz(17n, 1, 1, 3)])
      const result = model.refreshGeometry(scene)
      expect(model.prepareEditedGeometry(options).renderData.instances.count).toBe(0)
      if (depth === 2) {
        expect(result).toMatchObject({ kind: 'full_refresh_required', reason: 'unsupported' })
        model.discardGeometryRefresh(result)
      } else {
        expect(result).toMatchObject({ kind: 'patch', removed: [100n], renderData: { instances: { count: 0 } } })
        model.publishGeometryRefresh(scene, result)
      }
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

function plate({ direction = '1.,0.,0.', second, scale }: { direction?: string; second?: string; scale?: string }) {
  return document(`
#8=IFCCARTESIANPOINT((0.125,0.,0.));
#9=IFCAXIS2PLACEMENT3D(#8,$,$);
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.125,2.);
#11=IFCEXTRUDEDAREASOLID(#10,${second ? '#9' : '#3'},#2,3.);
${second ? `#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,${second});
#13=IFCEXTRUDEDAREASOLID(#12,#3,#2,3.);` : ''}
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(${second ? '#11,#13' : '#11'}));
${scale ? `#36=IFCREPRESENTATIONMAP(#3,#15);
#37=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,${scale},$);
#38=IFCMAPPEDITEM(#36,#37);
#39=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#38));` : ''}
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(${scale ? '#39' : '#15'}));
#17=IFCCARTESIANPOINT((6.,4.,1.));
#18=IFCDIRECTION((${direction}));
#19=IFCAXIS2PLACEMENT3D(#17,#2,#18);
#20=IFCLOCALPLACEMENT($,#19);
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Plate',$,$,#20,#16,$,$);`)
}

it('checks projected RefDirection in both revisions against the rendered basis', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const repair of [false, true]) {
    const model = await runtime.open(plate({ direction: repair ? '0.,1.E-11,1.' : '1.,0.,0.' }))
    try {
      const data = model.prepareEditedGeometry().renderData
      expect(data.instances.count).toBe(1)
      const options = { modelOrigin: data.modelOrigin }
      const scene = model.openGeometryRefreshScene(options)
      model.edit.commit([repair ? xyz(18n, 1, 0, 0) : xyz(18n, 0, 1e-11, 1)])
      const patch = model.refreshGeometry(scene)
      if (patch.kind !== 'patch') throw new Error(patch.kind)
      const oracle = model.prepareEditedGeometry(options).renderData
      expect(oracle.instances.count).toBe(1)
      expect(patch.renderData!.instances.matrices).toEqual(oracle.instances.matrices)
      model.discardGeometryRefresh(patch)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('rounds an explicit 2D local rotation from the STEP ratios', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(document(`
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.125,2.);
#11=IFCEXTRUDEDAREASOLID(#10,#3,#2,3.);
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
#17=IFCCARTESIANPOINT((0.,0.));
#18=IFCDIRECTION((1.,0.));
#19=IFCAXIS2PLACEMENT2D(#17,#18);
#20=IFCLOCALPLACEMENT($,#19);
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Plate',$,$,#20,#16,$,$);`))
  try {
    const data = model.prepareEditedGeometry().renderData
    const options = { modelOrigin: data.modelOrigin }
    const scene = model.openGeometryRefreshScene(options)
    model.edit.commit([xyz(18n, 0.8660253865780591, 0.5000000298023224)])
    const result = moves(model.refreshGeometry(scene))
    const fresh = model.prepareEditedGeometry(options).renderData
    expect(result.matrices).toEqual(fresh.instances.matrices)
    model.discardGeometryRefresh(result)
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

it('preserves STEP direction ratios when the edited axis nearly parallels the reference', async () => {
  // Rounding the reference X to 60 before projection loses 1.09 mm at y = 50 m.
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(document(`
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.125,100.);
#11=IFCEXTRUDEDAREASOLID(#10,#3,#2,3.);
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
#17=IFCDIRECTION((0.,0.,1.));
#18=IFCDIRECTION((60.000000000000003,80.,1.1E-10));
#19=IFCAXIS2PLACEMENT3D(#1,#17,#18);
#20=IFCLOCALPLACEMENT($,#19);
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Plate',$,$,#20,#16,$,$);`))
  try {
    const options = { modelOrigin: [0, 0, 0] }
    const data = model.prepareEditedGeometry(options).renderData
    const scene = model.openGeometryRefreshScene({ modelOrigin: data.modelOrigin })
    model.edit.commit([xyz(17n, 0.6, 0.8, 0)])
    const result = moves(model.refreshGeometry(scene))
    const fresh = model.prepareEditedGeometry(options).renderData
    // Local Y is the normalized cross product (8.8e-11, -6.6e-11, -2.4e-15).
    expect(fresh.instances.matrices[6]).toBeCloseTo(-2.4e-15 / 1.1e-10, 9)
    expect(result.matrices).toEqual(fresh.instances.matrices)
    model.discardGeometryRefresh(result)
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

// The sine of the angle is ~1e-13, below the STEP direction cutoff.
// The renderer falls back to projecting (1e6, 0, -9.49e-5) against
// Z = (1, 0, -9.5e-11). In f64 the projection is (0, 0, 1e-7),
// so X = (0, 0, 1). In the XZ plane the basis is [[0,1],[1,-e]]
// for e = 9.5e-11. Its nth power has X/Z dot -n*e + O(e^3),
// inside 1e-9 at ten placements and outside at eleven.
function nestedPlate(depth: number, extra: 'none' | 'map' | 'solid' = 'none', reverse = false, axis = '1.,0.,-9.5E-11') {
  const chain = Array.from({ length: depth }, (_, i) =>
    `#${20 + i}=IFCLOCALPLACEMENT(${i ? '#' + (19 + i) : '$'},#19);`).join('\n')
  return document(`
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,2.);
#11=IFCEXTRUDEDAREASOLID(#10,${extra === 'solid' ? '#41' : '#3'},#2,3.);
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#${extra === 'map' ? 45 : 15}));
#17=IFCDIRECTION((${axis}));
#18=IFCDIRECTION((${reverse ? '1000000.,0.,-0.0000949' : '0.,1.,0.'}));
#19=IFCAXIS2PLACEMENT3D(#1,#17,#18);
${chain}
#40=IFCDIRECTION((1000000.,0.,-0.0000949));
#41=IFCAXIS2PLACEMENT3D(#1,#17,#40);
${extra === 'map' ? `#42=IFCREPRESENTATIONMAP(#41,#15);
#43=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
#44=IFCMAPPEDITEM(#42,#43);
#45=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#44));` : ''}
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Plate',$,$,#${19 + depth},#16,$,$);`)
}

it('checks renderer rigidity after the entire placement chain and each local transform', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const [depth, extra, reverse] of [
    [10, 'none', false], [11, 'none', false], [10, 'solid', false], [10, 'solid', true], [10, 'map', false],
  ] as const) {
    const model = await runtime.open(nestedPlate(depth, extra, reverse))
    try {
      const options = { modelOrigin: [0, 0, 0] }
      const { renderData: data, stats } = model.prepareEditedGeometry(options)
      expect(data.instances.count).toBe(1)
      const scene = model.openGeometryRefreshScene({
        ...options, modelOrigin: data.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      model.edit.commit([reverse ? xyz(18n, 0, 1, 0) : xyz(18n, 1000000, 0, -0.0000949)])
      const patch = model.refreshGeometry(scene)
      const fresh = model.prepareEditedGeometry(options).renderData
      if (depth === 10 && extra === 'none') {
        apply(data, moves(patch))
        expect(fresh.instances.count).toBe(1)
        for (const [i, value] of fresh.instances.matrices.entries()) expect(data.instances.matrices[i]).toBeCloseTo(value, 6)
      } else {
        if (patch.kind !== 'patch') throw new Error(`${depth}/${extra}: ${patch.kind}`)
        expect(patch.renderData!.instances.matrices).toEqual(fresh.instances.matrices)
        expect(patch.removed).toEqual(depth === 11 ? [100n] : [])
        expect(fresh.instances.count).toBe(depth === 11 ? 0 : 1)
      }
      model.publishGeometryRefresh(scene, patch)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('retains the orthogonal STEP basis across eleven local placements', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(nestedPlate(11, 'none', false, '1.,0.,0.1'))
  try {
    const options = { modelOrigin: [0, 0, 0] }
    const data = model.prepareEditedGeometry(options).renderData
    const scene = model.openGeometryRefreshScene({ modelOrigin: data.modelOrigin })
    model.edit.commit([xyz(18n, 1, 0, 0.1000022)])
    const patch = moves(model.refreshGeometry(scene))
    apply(data, patch)
    model.discardGeometryRefresh(patch)
    model.closeGeometryRefreshScene(scene)
    const fresh = model.prepareEditedGeometry(options).renderData
    expect(fresh.instances.count).toBe(1)
    // The XZ reflection squares to identity, leaving one copy at odd depth.
    const k = 1 / Math.sqrt(1.01)
    expect(fresh.instances.matrices[0]).toBe(Math.fround(-0.1 * k))
    expect(fresh.instances.matrices[2]).toBe(Math.fround(k))
    expect(data.instances.matrices).toEqual(fresh.instances.matrices)
  } finally { model.close() }
})

it('uses the STEP direction when projection loses precision', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(nestedPlate(1, 'none', false, '1.,1.,0.'))
  try {
    const options = { modelOrigin: [0, 0, 0] }
    const data = model.prepareEditedGeometry(options).renderData
    const scene = model.openGeometryRefreshScene({ modelOrigin: data.modelOrigin })
    model.edit.commit([xyz(18n, 800.000000002, 799.999999998, 2e-9)])
    const patch = moves(model.refreshGeometry(scene))
    const fresh = model.prepareEditedGeometry(options).renderData
    // Subtracting the component along (1,1,0) leaves 2e-9 * (1,-1,1).
    const x = Math.fround(1 / Math.sqrt(3))
    expect(Array.from(fresh.instances.matrices.slice(0, 3))).toEqual([x, -x, x])
    expect(patch.matrices).toEqual(fresh.instances.matrices)
    model.discardGeometryRefresh(patch)
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

it('accounts for the distance from the placement to a rebased solid or mapped item', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const mapped of [false, true]) for (const projected of [false, true]) {
    // Only the below-cutoff pair falls back to projection. Its residual
    // along the placement axis moves this 1 mm plate by more than its
    // thickness if the transposed basis is used as an exact inverse.
    const model = await runtime.open(document(`
#8=IFCCARTESIANPOINT((0.,0.,16000000.));
#9=IFCAXIS2PLACEMENT3D(#8,$,$);
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.001,2.);
#11=IFCEXTRUDEDAREASOLID(#10,${mapped ? '#3' : '#9'},#2,3.);
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
${mapped ? `#36=IFCREPRESENTATIONMAP(#3,#15);
#37=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#8,1.,$);
#38=IFCMAPPEDITEM(#36,#37);
#39=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#38));` : ''}
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(${mapped ? '#39' : '#15'}));
#17=IFCDIRECTION((${projected ? '1.,0.,-9.5E-11' : '1.,1.,0.'}));
#18=IFCDIRECTION((${projected ? '1000000.,0.,-0.0000949' : '1.,1.,0.0000032'}));
#19=IFCAXIS2PLACEMENT3D(#1,#17,#18);
#20=IFCLOCALPLACEMENT($,#19);
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Plate',$,$,#20,#16,$,$);`))
    try {
      const { renderData: data, stats } = model.prepareEditedGeometry()
      expect(data.instances.count).toBe(1)
      const scene = model.openGeometryRefreshScene({
        modelOrigin: data.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      model.edit.commit([xyz(18n, 0, 0, 1)])
      const result = model.refreshGeometry(scene)
      const oracle = model.prepareEditedGeometry({ modelOrigin: data.modelOrigin }).renderData
      expect(oracle.instances.count).toBe(1)
      if (projected) {
        if (result.kind !== 'patch') throw new Error(result.kind)
        expect(result.renderData!.instances.matrices).toEqual(oracle.instances.matrices)
      } else {
        expect(moves(result).matrices).toEqual(oracle.instances.matrices)
      }
      model.publishGeometryRefresh(scene, result)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('declines the entire move when one solid loses thickness after translation or rotation', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const rotate of [false, true]) {
    const model = await runtime.open(plate({ second: rotate ? '2.,0.00005' : '0.00005,2.' }))
    try {
      const options = { modelOrigin: [rotate ? 6 - 512.125 : 6, 4, 1], includeBounds: false, includeNormals: false }
      const data = model.prepareEditedGeometry(options).renderData
      expect(data.instances.count).toBe(2)
      const scene = model.openGeometryRefreshScene({ ...options, modelOrigin: data.modelOrigin })
      model.edit.commit([rotate ? xyz(18n, 0, 1, 0) : xyz(17n, 806, 4, 1)])
      const patch = model.refreshGeometry(scene)
      expect(patch).toMatchObject({ kind: 'patch', removed: [100n] })
      expect(model.prepareEditedGeometry(options).renderData.instances.count).toBe(0)
      model.discardGeometryRefresh(patch)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('distinguishes a full-size mapped plate from a scaled foil at the same scene position', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const scale of ['1.', '0.0004']) {
    const model = await runtime.open(plate({ scale }))
    try {
      const options = { modelOrigin: [6, 4, 1] }
      const { renderData: data, stats } = model.prepareEditedGeometry(options)
      expect(data.instances.count).toBe(1)
      const scene = model.openGeometryRefreshScene({
        ...options, modelOrigin: data.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      model.edit.commit([xyz(17n, 518.125, 4, 1)])
      const result = model.refreshGeometry(scene)
      const oracle = model.prepareEditedGeometry(options).renderData
      if (scale === '1.') {
        expect(moves(result).matrices).toEqual(oracle.instances.matrices)
      } else {
        expect(result).toMatchObject({ kind: 'patch', removed: [100n] })
        expect(oracle.instances.count).toBe(0)
      }
      model.discardGeometryRefresh(result)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('requires a complete representation walk even when only the placement point changes', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const source = new TextDecoder().decode(plate({})).replace(
    '#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));',
    `#40=IFCSHAPEREPRESENTATION(#6,'Axis','SweptSolid',(#11));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15,#40));`,
  )
  const model = await runtime.open(new TextEncoder().encode(source))
  try {
    const { renderData } = model.prepareEditedGeometry()
    expect(renderData.instances.count).toBe(1)
    const scene = model.openGeometryRefreshScene({ modelOrigin: renderData.modelOrigin })
    model.edit.commit([xyz(17n, 7, 4, 1)])
    const result = model.refreshGeometry(scene)
    expect(result).toMatchObject({ kind: 'patch', products: [100n] })
    model.discardGeometryRefresh(result)
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

// At Y=512.125 the 25 μm gap between two nonadjacent edges rounds to
// zero. No distinct vertices merge and no triangle loses its altitude.
function slottedPlate(mapped: boolean, turn: boolean, mixed: boolean, perpendicular = false) {
  // The old X translation rounds down by 6 μm. Turning the plate from
  // +Y to +X rotates that error into Y without changing its placement point.
  const point = perpendicular ? (turn ? '-131.124994,511.99998' : '0.,511.87499')
    : (turn ? '0.,512.125' : '0.,511.875')
  return document(`
#8=IFCDIRECTION((${perpendicular ? '0.' : '2.'},0.,1.));
#9=IFCPOLYLINE((#30,#31,#32,#33,#34,#35,#36,#37,#30));
#10=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#9);
#11=IFCEXTRUDEDAREASOLID(#10,#3,#8,1.);
#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
#13=IFCEXTRUDEDAREASOLID(#12,#3,#2,2.);
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(${mixed ? '#13,' : ''}#11));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#${mapped ? 43 : 15}));
#17=IFCCARTESIANPOINT((${point},0.));
#18=IFCDIRECTION((${turn ? '0.,1.' : '1.,0.'},0.));
#19=IFCAXIS2PLACEMENT3D(#17,#2,#18);
#20=IFCLOCALPLACEMENT($,#19);
#30=IFCCARTESIANPOINT((-1.,-1.));
#31=IFCCARTESIANPOINT((1.,-1.));
#32=IFCCARTESIANPOINT((1.,0.));
#33=IFCCARTESIANPOINT((-0.5,0.));
#34=IFCCARTESIANPOINT((-0.5,0.5));
#35=IFCCARTESIANPOINT((0.25,0.000025));
#36=IFCCARTESIANPOINT((1.25,0.000025));
#37=IFCCARTESIANPOINT((-1.,1.));
${mapped ? `#40=IFCREPRESENTATIONMAP(#3,#15);
#41=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
#42=IFCMAPPEDITEM(#40,#41);
#43=IFCSHAPEREPRESENTATION(#6,'Body','MappedRepresentation',(#42));` : ''}
#80=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,${perpendicular ? '400.' : '8.'},1400.);
#81=IFCEXTRUDEDAREASOLID(#80,#3,#2,1.);
#82=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#81));
#83=IFCPRODUCTDEFINITIONSHAPE($,$,(#82));
#84=IFCLOCALPLACEMENT($,#3);
#90=IFCPLATE('0YvctVUKr0kugbFTf53O9N',$,'Stationary',$,$,#84,#83,$,$);
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Slotted',$,$,#20,#16,$,$);`)
}

it('preserves clearance between nonincident slot walls under translation and rotation', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const mapped of [false, true]) for (const turn of [false, true]) {
    const model = await runtime.open(slottedPlate(mapped, turn, false, true))
    try {
      const options = { modelOrigin: [0, 0, 0], includeNormals: !mapped }
      const { renderData, stats } = model.prepareEditedGeometry(options)
      const scene = model.openGeometryRefreshScene({
        ...options, modelOrigin: renderData.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      const near = { ...options, modelOrigin: [0, 511, 0] }
      const local = !turn && model.prepareEditedGeometry(near).renderData
      const safe = local && model.openGeometryRefreshScene({ ...near, modelOrigin: local.modelOrigin })
      model.edit.commit([turn ? xyz(18n, 1, 0, 0) : xyz(17n, 0, 511.99998, 0)])
      const patch = model.refreshGeometry(scene)
      if (patch.kind !== 'patch') throw new Error(patch.kind)
      const data = patch.renderData!
      const fresh = model.prepareEditedGeometry(options).renderData
      const row = Array.from(fresh.instances.entityIndices, i => fresh.entities.expressIDs[i]).indexOf(100n)
      expect(row).toBeGreaterThanOrEqual(0)
      expect(data.instances.matrices).toEqual(fresh.instances.matrices.slice(16 * row, 16 * row + 16))
      const y = data.instances.matrices[13]!
      expect(y).toBe(Math.fround(511.99998))
      expect(Math.fround(y + Math.fround(0.000025)) - y).toBe(2 ** -15)
      model.publishGeometryRefresh(scene, patch)
      model.closeGeometryRefreshScene(scene)
      if (safe) {
        // The same narrow mesh still qualifies in a more precise frame.
        const result = moves(model.refreshGeometry(safe))
        expect(result.rows).toHaveLength(1)
        model.discardGeometryRefresh(result)
        model.closeGeometryRefreshScene(safe)
      }
    } finally { model.close() }
  }
})

// Independently safe solids. The gap comes from the mapping targets,
// child placements or coordinates baked into separate polylines.
function twinPlate({ mapped = false, turn = false, wide = false, assembly = false, stationary = false, offset = 0.050025 }) {
  const point = stationary ? '0.,511.950060' : turn ? (assembly ? '-131.125,511.950006' : '-131.124994,511.99998')
    : mapped || assembly ? '0.,511.999001' : '0.,511.87499'
  const rectangles = `#8=IFCCARTESIANPOINT((0.,${wide ? 0.15 : offset},0.));
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.02);
#11=IFCEXTRUDEDAREASOLID(#10,#3,#2,0.5);
#12=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.08);
#13=IFCEXTRUDEDAREASOLID(#12,#3,#2,0.5);`
  const maps = `#30=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
#31=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#13));
#32=IFCREPRESENTATIONMAP(#3,#30);
#33=IFCREPRESENTATIONMAP(#3,#31);
#34=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
#35=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#8,1.,$);
#36=IFCMAPPEDITEM(#32,#34);
#37=IFCMAPPEDITEM(#33,#35);`
  const polylines = `#30=IFCCARTESIANPOINT((-1.,-1.));
#31=IFCCARTESIANPOINT((1.,-1.));
#32=IFCCARTESIANPOINT((1.,0.));
#33=IFCCARTESIANPOINT((-1.,0.));
#34=IFCCARTESIANPOINT((-1.,${wide ? '0.1' : '0.000025'}));
#35=IFCCARTESIANPOINT((1.,${wide ? '0.1' : '0.000025'}));
#36=IFCCARTESIANPOINT((1.,1.));
#37=IFCCARTESIANPOINT((-1.,1.));
#8=IFCPOLYLINE((#30,#31,#32,#33,#30));
#9=IFCPOLYLINE((#34,#35,#36,#37,#34));
#10=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#8);
#11=IFCEXTRUDEDAREASOLID(#10,#3,#2,1.);
#12=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#9);
#13=IFCEXTRUDEDAREASOLID(#12,#3,#2,1.);`
  const type = mapped ? 'MappedRepresentation' : 'SweptSolid'
  const [one, two] = mapped ? ['#36', '#37'] : ['#11', '#13']
  return document(`
${mapped || assembly ? rectangles : polylines}
${mapped ? maps : assembly ? '#48=IFCAXIS2PLACEMENT3D(#8,$,$);' : ''}
#15=IFCSHAPEREPRESENTATION(#6,'Body','${type}',(${assembly ? one : [one, two].join(',')}));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
#17=IFCCARTESIANPOINT((${point},0.));
#18=IFCDIRECTION((${turn ? '0.,1.' : '1.,0.'},0.));
#19=IFCAXIS2PLACEMENT3D(#17,#2,#18);
#20=IFCLOCALPLACEMENT(${stationary ? '#51' : '$'},#19);
#80=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,400.,1400.);
#81=IFCEXTRUDEDAREASOLID(#80,#3,#2,1.);
#82=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#81));
#83=IFCPRODUCTDEFINITIONSHAPE($,$,(#82));
#84=IFCLOCALPLACEMENT($,#3);
#90=IFCPLATE('0YvctVUKr0kugbFTf53O9N',$,'Stationary',$,$,#84,#83,$,$);
${stationary ? `#49=IFCCARTESIANPOINT((0.,511.950007,0.));
#50=IFCAXIS2PLACEMENT3D(#49,$,$);
#51=IFCLOCALPLACEMENT($,#3);` : ''}
${assembly ? `#21=IFCLOCALPLACEMENT(${stationary ? '#51,#50' : '#20,#3'});
#22=IFCLOCALPLACEMENT(#20,#${mapped ? 3 : 48});
#45=IFCSHAPEREPRESENTATION(#6,'Body','${type}',(${two}));
#46=IFCPRODUCTDEFINITIONSHAPE($,$,(#45));
#101=IFCPLATE('0YvctVUKr0kugbFTf53O9P',$,'Plate two',$,$,#22,#46,$,$);
#120=IFCELEMENTASSEMBLY('0YvctVUKr0kugbFTf53O9Q',$,'Panel',$,$,#${stationary ? 51 : 20},$,$,$,.NOTDEFINED.);
#121=IFCRELAGGREGATES('0YvctVUKr0kugbFTf53O9R',$,$,$,#120,(#100,#101));` : ''}
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Twin plate',$,$,#${assembly ? 21 : 20},#16,$,$);`)
}

it.each([false, true])('rounds each placement once beside a stationary or previously moved plate (mapped %s)', async mapped => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(twinPlate({ mapped, assembly: true, stationary: true }))
  try {
    const options = { modelOrigin: [0, 0, 0] }
    const { renderData, stats } = model.prepareEditedGeometry(options)
    let scene = model.openGeometryRefreshScene({
      ...options, modelOrigin: renderData.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
    })
    const ids = Array.from(renderData.instances.entityIndices, i => renderData.entities.expressIDs[i])
    const move = (point: bigint, y: number) => {
      model.edit.commit([xyz(point, 0, y, 0)])
      const result = moves(model.refreshGeometry(scene))
      expect(Array.from(result.rows, row => ids[row])).toEqual([point === 17n ? 101n : 100n])
      apply(renderData, result)
      scene = model.publishGeometryRefresh(scene, result)
      const fresh = model.prepareEditedGeometry(options).renderData
      expect(renderData.instances.matrices).toEqual(fresh.instances.matrices)
    }
    // Carrying the old translation's rounding across this 53 µm edit
    // would put the second plate at 512 and reverse the sign of the gap.
    move(17n, 511.950007)
    const gap = () => {
      const y = (id: bigint) => renderData.instances.matrices[16 * ids.indexOf(id) + 13]!
      expect(y(101n)).toBe(Math.fround(511.950007 + 0.050025))
      expect(Math.fround(y(101n) - Math.fround(0.04)) - Math.fround(y(100n) + Math.fround(0.01))).toBe(2 ** -15)
    }
    gap()
    move(49n, 511.9499)
    move(17n, 511.950060)
    move(49n, 511.950007)
    move(17n, 511.950007)
    gap()
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

it('declines source frames that round alike at registration but diverge at the target', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const offset = 0.000001
  expect(Math.fround(511.950060 + offset)).toBe(Math.fround(511.950060))
  const model = await runtime.open(twinPlate({ mapped: true, assembly: true, stationary: true, offset }))
  try {
    const options = { modelOrigin: [0, 0, 0] }
    const { renderData, stats } = model.prepareEditedGeometry(options)
    const scene = model.openGeometryRefreshScene({
      ...options, modelOrigin: renderData.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
    })
    model.edit.commit([xyz(17n, 0, 0, 0)])
    const result = model.refreshGeometry(scene)
    expect(result.kind).toBe('patch')
    model.discardGeometryRefresh(result)
    model.closeGeometryRefreshScene(scene)
  } finally { model.close() }
})

it.each([false, true])('checks clearance between rows under translation and rotation (assembly %s)', async assembly => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const mapped of [false, true]) for (const turn of [false, true]) for (const wide of [false, true]) {
    const model = await runtime.open(twinPlate({ mapped, turn, wide, assembly }))
    try {
      const options = { modelOrigin: [0, 0, 0], includeBounds: false }
      const { renderData, stats } = model.prepareEditedGeometry(options)
      expect(renderData.instances.count).toBe(3)
      const scene = model.openGeometryRefreshScene({
        ...options, modelOrigin: renderData.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
      })
      model.edit.commit([turn ? xyz(18n, 1, 0, 0) : xyz(17n, 0, mapped || assembly ? 511.950007 : 511.99998, 0)])
      const result = model.refreshGeometry(scene)
      if (wide) {
        expect(moves(result).rows).toHaveLength(2)
      } else {
        if (result.kind !== 'patch') throw new Error(result.kind)
        const data = result.renderData!
        const fresh = model.prepareEditedGeometry(options).renderData
        expect(data.instances.matrices).toEqual(fresh.instances.matrices.slice(16))
        const walls = Array.from(data.instances.geometryIndices, (g, row) => {
          const table = data.geometries
          const vertices = data.vertexChunks[table.vertexChunkIndices[g]!]!
          const start = table.indexOffsets[g]!
          const indices = data.indexChunks[table.indexChunkIndices[g]!]!.subarray(start, start + table.indexCounts[g]!)
          const y = data.instances.matrices[16 * row + 13]!
          const values = Array.from(indices, i => Math.fround(y + vertices[i * data.vertexStride + 1]!))
          return { low: Math.min(...values), high: Math.max(...values) }
        }).sort((a, b) => a.low - b.low)
        expect(walls[1]!.low - walls[0]!.high).toBeGreaterThan(0)
      }
      model.discardGeometryRefresh(result)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('does not infer duplicate occurrences from equal boxes and matrices', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const references of ['#125,#16', '#25,#116']) {
    const model = await runtime.open(source(1, `
#125=IFCLOCALPLACEMENT(#23,#24);
#116=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
#101=IFCPLATE('0YvctVUKr0kugbFTf53O9P',$,'Other',$,$,${references},$,$);`))
    try {
      const { renderData } = model.prepareEditedGeometry()
      const scene = model.openGeometryRefreshScene({ modelOrigin: renderData.modelOrigin })
      model.edit.commit([xyz(18n, 0, 1, 0)])
      const result = model.refreshGeometry(scene)
      expect(result.kind).toBe('patch')
      model.discardGeometryRefresh(result)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('limits the number of active intervals across co-moving products', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const count of [128, 129]) {
    // All intervals overlap on X, the widest spread of interval starts.
    // The plates are separated on Y and have distinct local placements.
    const products = Array.from({ length: count }, (_, i) => {
      const id = 200 + 4 * i
      return `#${id}=IFCCARTESIANPOINT((${i}.,${(i * 0.75).toFixed(2)},0.));
#${id + 1}=IFCAXIS2PLACEMENT3D(#${id},$,$);
#${id + 2}=IFCLOCALPLACEMENT(#20,#${id + 1});
#${id + 3}=IFCPLATE('${String(i + 1).padStart(22, '0')}',$,'Plate',$,$,#${id + 2},#16,$,$);`
    }).join('\n')
    const model = await runtime.open(document(`
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,150.,0.5);
#11=IFCEXTRUDEDAREASOLID(#10,#3,#2,1.);
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
#17=IFCCARTESIANPOINT((0.,0.,0.));
#19=IFCAXIS2PLACEMENT3D(#17,$,$);
#20=IFCLOCALPLACEMENT($,#19);
${products}`))
    try {
      const { renderData } = model.prepareEditedGeometry()
      const scene = model.openGeometryRefreshScene({ modelOrigin: renderData.modelOrigin })
      model.edit.commit([xyz(17n, 0, 4, 0)])
      const result = model.refreshGeometry(scene)
      if (count === 128) {
        const move = moves(result)
        expect(move.rows).toHaveLength(count)
        apply(renderData, move)
        const fresh = model.prepareEditedGeometry({ modelOrigin: renderData.modelOrigin }).renderData
        expect(renderData.instances.matrices).toEqual(fresh.instances.matrices)
      } else {
        expect(result.kind).toBe('patch')
      }
      model.discardGeometryRefresh(result)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('bounds sibling comparisons per product and charges them to maxVisits', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const count of [64, 65]) {
    const solids = Array.from({ length: count }, (_, i) => 200 + 3 * i)
    const model = await runtime.open(document(`
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.5);
${solids.map((id, i) => `#${id}=IFCEXTRUDEDAREASOLID(#10,#${id + 1},#2,0.5);
#${id + 1}=IFCAXIS2PLACEMENT3D(#${id + 2},$,$);
#${id + 2}=IFCCARTESIANPOINT((${i}.,0.,0.));`).join('\n')}
#15=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#${solids.join(',#')}));
#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
#17=IFCCARTESIANPOINT((0.,0.,0.));
#19=IFCAXIS2PLACEMENT3D(#17,$,$);
#20=IFCLOCALPLACEMENT($,#19);
#100=IFCPLATE('0YvctVUKr0kugbFTf53O9M',$,'Separated',$,$,#20,#16,$,$);`))
    try {
      const { renderData } = model.prepareEditedGeometry()
      expect(renderData.instances.count).toBe(count)
      const scene = model.openGeometryRefreshScene({ modelOrigin: renderData.modelOrigin })
      model.edit.commit([xyz(17n, 0, 4, 0)])
      const result = model.refreshGeometry(scene)
      if (count === 64) {
        const move = moves(result)
        expect(move.rows).toHaveLength(count)
        expect(move.counts.visits).toBeGreaterThan(count * (count - 1) / 2)
        const short = model.refreshGeometry(scene, { maxVisits: move.counts.visits - 1 })
        expect(short).toMatchObject({ kind: 'full_refresh_required', reason: 'routing_budget' })
        model.discardGeometryRefresh(short)
      } else {
        expect(result.kind).toBe('patch')
      }
      model.discardGeometryRefresh(result)
      model.closeGeometryRefreshScene(scene)
    } finally { model.close() }
  }
})

it('rechecks placed prism topology for translations and rotations in both directions', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const ids = (data: IfcRenderData) => Array.from(data.instances.entityIndices, i => data.entities.expressIDs[i])
  for (const mapped of [false, true]) for (const turn of [false, true]) for (const mixed of [false, true]) {
    const model = await runtime.open(slottedPlate(mapped, turn, mixed))
    try {
      const visible = mixed ? [90n, 100n, 100n] : [90n, 100n]
      for (const reverse of [false, true]) {
        const { renderData, stats } = model.prepareEditedGeometry()
        expect(ids(renderData)).toEqual(reverse ? [90n] : visible)
        const scene = model.openGeometryRefreshScene({
          modelOrigin: renderData.modelOrigin, cacheState: stats.cacheEnabled ? 'enabled' : 'disabled', cacheBailedOut: stats.cacheBailedOut,
        })
        if (reverse) model.edit.undo()
        else model.edit.commit([turn ? xyz(18n, 1, 0, 0) : xyz(17n, 0, 512.125, 0)])
        const patch = model.refreshGeometry(scene)
        if (patch.kind !== 'patch') throw new Error(patch.kind)
        expect(patch.removed).toEqual(reverse ? [] : [100n])
        const shown = [90n, ...ids(patch.renderData!)]
        expect(shown).toEqual(reverse ? visible : [90n])
        expect(shown).toEqual(ids(model.prepareEditedGeometry().renderData))
        model.publishGeometryRefresh(scene, patch)
        model.closeGeometryRefreshScene(scene)
      }
    } finally { model.close() }
  }
})
