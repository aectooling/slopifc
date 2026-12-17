import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'

const source = await readFile(new URL('../../../../testdata/wall_with_opening.ifc', import.meta.url), 'utf8')
const data = source.replace(
  "#60=IFCRELVOIDSELEMENT('GV',$,$,$,#20,#50);",
  "#21=IFCWALL('duplicate',$,'Other wall',$,$,#5,#13,$);",
)
const wasmBinary = await readFile(new URL('../../dist/slopifc.wasm', import.meta.url))
const runtime = await createSlopIfc({ wasmBinary })
const session = await runtime.openSession(new TextEncoder().encode(data), { worker: true })
try {
  await session.prepareSnapshot()
  const report = await session.detectClashes()
  assert.equal(report.rows[0]?.b.name, 'Other wall')
  assert.equal(report.summary.hard, 1)
  // Element sets cross the worker boundary, sealed and live.
  for (const live of [false, true]) {
    if (live) {
      await session.enterEditing()
      await session.setAttribute(20, 'Name', 'Renamed wall')
    }
    const rows = async (options) => (await session.detectClashes(options)).rows.map((r) => [r.a.express_id, r.b.express_id])
    assert.deepEqual(await rows({ setA: [{ expressIds: [20] }] }), [[20, 21]])
    assert.deepEqual(await rows({ setA: [{ expressIds: new Uint32Array([20]) }], setB: [{ expressIds: [21n] }] }), [[20, 21]])
    assert.deepEqual(await rows({ setA: [] }), [])
    assert.deepEqual(await rows({ setA: [{ expressIds: [999] }], setB: [{ expressIds: [20, 21] }] }), [])
    await assert.rejects(session.detectClashes({ setA: [{ modelId: 3 }] }), (error) => {
      assert.ok(error instanceof RangeError, `${live ? 'editing' : 'sealed'}: ${error?.name}`)
      assert.match(error.message, /not in the scene/)
      return true
    })
  }
} finally {
  session.dispose()
}
