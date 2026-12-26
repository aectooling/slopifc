import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'

const wasmBinary = await readFile(new URL('../../dist/slopifc.wasm', import.meta.url))
const runtime = await createSlopIfc({ wasmBinary })
const ids = data => Array.from(data.instances.entityIndices, i => data.entities.expressIDs[i])
const point = x => ({ expressID: 60n, attribute: 0, value: {
  kind: 'list', values: [x, -2.9, 0.25].map(value => ({ kind: 'real64', value })),
} })
for (const worker of [false, true]) {
  const source = await readFile(new URL('../../../../examples/ifc-viewer/tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
  const session = await runtime.openSession(source, { worker })
  try {
    const { renderData: data } = await session.prepareSnapshot()
    await session.enterEditing()
    let scene = await session.openGeometryRefreshScene({
      modelOrigin: data.modelOrigin, sceneProducts: data.entities.expressIDs.length, cacheState: 'snapshot',
    })
    const original = data.instances.matrices.slice()
    await session.commit([{ expressID: 60n, attribute: 0, value: {
      kind: 'list', values: [1, -2, 3].map(value => ({ kind: 'real64', value })),
    } }])
    const first = await session.refreshGeometry(scene)
    assert.equal(first.kind, 'moves')
    await session.discardGeometryRefresh(first)
    await assert.rejects(session.publishGeometryRefresh(scene, first))
    for (let step = 0; step < 2; step++) {
      if (step) await session.undo()
      const result = await session.refreshGeometry(scene)
      assert.equal(result.kind, 'moves')
      assert.ok(result.rows instanceof Uint32Array && result.matrices instanceof Float32Array)
      assert.equal(result.rows.length, 1)
      assert.equal(result.matrices.length, 16)
      assert.equal('renderData' in result, false)
      const [row] = result.rows
      assert.equal(data.entities.expressIDs[data.instances.entityIndices[row]], 67n)
      scene = await session.publishGeometryRefresh(scene, result)
      data.instances.matrices.set(result.matrices, 16 * row)
      const oracle = await session.prepareEditedGeometry({ modelOrigin: data.modelOrigin })
      for (const [i, value] of oracle.renderData.instances.matrices.entries()) {
        assert.ok(Math.abs(data.instances.matrices[i] - value) < 1e-6)
      }
    }
    assert.deepEqual(data.instances.matrices, original)
    await session.closeGeometryRefreshScene(scene)
  } finally { session.dispose() }

  // Tilt two walls together. Only the circular section crosses the 32-chord
  // cap. Re-register without that wall and check it returns on undo.
  const round = source.toString('utf8')
    .replace('#61=IFCAXIS2PLACEMENT3D(#60,#21,#22);', '#59=IFCDIRECTION((0.,0.,1.));\n#61=IFCAXIS2PLACEMENT3D(#60,#59,#22);')
    .replace('(#70,#21,#22)', '(#70,#59,#22)')
    .replace(/^#63=.*$/m, '#63=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.2);')
  const curveQuality = { chordErrorMetres: 0.0009630546655606228, maxAngleRadians: 0.35, maxSegments: 32 }
  const curves = await runtime.openSession(new TextEncoder().encode(round), { worker })
  try {
    const { renderData: data } = await curves.prepareSnapshot({ render: { curveQuality } })
    assert.ok(ids(data).includes(67n))
    await curves.enterEditing()
    const options = { curveQuality, modelOrigin: data.modelOrigin }
    let scene = await curves.openGeometryRefreshScene({ ...options, cacheState: 'snapshot', sceneProducts: 4 })
    await curves.commit([{ expressID: 59n, attribute: 0, value: {
      kind: 'list', values: [1, 1, 1].map(value => ({ kind: 'real64', value })),
    } }])
    const patch = await curves.refreshGeometry(scene, { scenePercent: 100 })
    assert.equal(patch.kind, 'patch')
    assert.deepEqual(patch.removed, [67n])
    assert.deepEqual(ids(patch.renderData), [77n])
    scene = await curves.publishGeometryRefresh(scene, patch)
    await curves.closeGeometryRefreshScene(scene)
    const fresh = (await curves.prepareEditedGeometry(options)).renderData
    assert.deepEqual(ids(fresh), ids(data).filter(id => id !== 67n))
    scene = await curves.openGeometryRefreshScene({ ...options, sceneProducts: ids(fresh).length })
    await curves.undo()
    const restored = await curves.refreshGeometry(scene, { scenePercent: 100 })
    assert.equal(restored.kind, 'patch')
    assert.deepEqual(ids(restored.renderData), [67n, 77n])
    scene = await curves.publishGeometryRefresh(scene, restored)
    await curves.closeGeometryRefreshScene(scene)
  } finally { curves.dispose() }

  // The floor fixes the frame. Either side of 512 m the same 50 μm
  // plate has two distinct rendered X positions or only one.
  const foil = source.toString('utf8')
    .replace('8.,6.);', '1100.,6.);')
    .replace('#67=IFCWALL(', '#67=IFCPLATE(').replace('#62,#66,$);', '#62,#66,$,.SHEET.);')
    .replace("'Wall profile',$,8.,0.2", "'Wall profile',$,0.00005,0.2")
    .replace('#60=IFCCARTESIANPOINT((0.,', '#60=IFCCARTESIANPOINT((511.875,')
    .replace(/^#11[0-4]=.*$/gm, '')
  const plates = await runtime.openSession(new TextEncoder().encode(foil), { worker })
  try {
    const { renderData: data } = await plates.prepareSnapshot()
    assert.ok(ids(data).includes(67n))
    await plates.enterEditing()
    const options = { modelOrigin: data.modelOrigin }
    let scene = await plates.openGeometryRefreshScene({ ...options, cacheState: 'snapshot', sceneProducts: 4 })
    for (const x of [512.125, 511.875]) {
      await plates.commit([point(x)])
      const patch = await plates.refreshGeometry(scene)
      assert.equal(patch.kind, 'patch')
      const present = x < 512
      assert.deepEqual(patch.removed, present ? [] : [67n])
      assert.deepEqual(ids(patch.renderData), present ? [67n] : [])
      scene = await plates.publishGeometryRefresh(scene, patch)
      await plates.closeGeometryRefreshScene(scene)
      const fresh = (await plates.prepareEditedGeometry()).renderData
      const fixed = (await plates.prepareEditedGeometry(options)).renderData
      assert.equal(ids(fixed).includes(67n), present)
      assert.deepEqual(ids(fixed), ids(fresh))
      // Re-register even when the product has no rows. Moving back must
      // retry its representation rather than ignoring a missing product.
      scene = await plates.openGeometryRefreshScene({ ...options, sceneProducts: ids(fixed).length })
    }
    await plates.closeGeometryRefreshScene(scene)
  } finally { plates.dispose() }
}
