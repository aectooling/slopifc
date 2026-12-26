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

// Two different, offset solids per product and a shared, nested placement.
// One sibling stays still. The scene is far from the engineering origin.
function source(count = 2, extra = '', schema = 'IFC4') {
  const products = Array.from({ length: count }, (_, i) =>
    `#${100 + i}=IFCPLATE('${String(i + 1).padStart(22, '0')}',$,'Plate',$,$,#25,#16,$,$);`).join('\n')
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
${extra}
ENDSEC;
END-ISO-10303-21;`)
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
    model.prepareEditedGeometry(options)
    scene = model.openGeometryRefreshScene(options)
    model.edit.commit([xyz(21n, 2, 3, 4)])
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
  await promisify(execFile)('bun', [fileURLToPath(new URL('fixtures/refresh-moves.mjs', import.meta.url))], { timeout: 30_000 })
}, 35_000)
