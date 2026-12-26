import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'

const wasmBinary = await readFile(new URL('../../dist/slopifc.wasm', import.meta.url))
const runtime = await createSlopIfc({ wasmBinary })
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
}
