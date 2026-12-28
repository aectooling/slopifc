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
const cupboard = await readFile(new URL('../../../../src/slopifc/testing/clearance.ifc.txt', import.meta.url))
const sourceSession = await runtime.openSession(cupboard, { worker: true })
try {
  const selected = { representationA: 'Clearance', setA: [{ expressIDs: [18n] }] }
  const snapshot = await sourceSession.prepareSnapshot({ render: { representation: 'Body', contextId: 2n } })
  assert.equal(snapshot.renderData.instances.count, 2)
  assert.equal((await sourceSession.detectClashes()).rows.length, 0)
  assert.ok(Math.abs((await sourceSession.detectClashes(selected)).rows[0].penetration_depth_m - 0.4) < 1e-5)
  await sourceSession.enterEditing()
  await sourceSession.setAttribute(27, 'Name', 'New bin')
  assert.equal((await sourceSession.detectClashes(selected)).rows[0].b.name, 'New bin')
  const clearance = await sourceSession.prepareEditedGeometry({ representation: 'Clearance' })
  assert.deepEqual([...clearance.renderData.entities.expressIDs], [18n])
} finally {
  sourceSession.dispose()
}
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
    assert.deepEqual(await rows({ setA: [{ expressIDs: [20] }] }), [[20, 21]])
    assert.deepEqual(await rows({ setA: [{ expressIDs: new Uint32Array([20]) }], setB: [{ expressIDs: [21n] }] }), [[20, 21]])
    assert.deepEqual(await rows({ setA: [] }), [])
    assert.deepEqual(await rows({ setA: [{ expressIDs: [999] }], setB: [{ expressIDs: [20, 21] }] }), [])
    await assert.rejects(session.detectClashes({ setA: [{ modelId: 3 }] }), (error) => {
      assert.ok(error instanceof RangeError, `${live ? 'editing' : 'sealed'}: ${error?.name}`)
      assert.match(error.message, /not in the scene/)
      return true
    })
  }
} finally {
  session.dispose()
}

const placement = await readFile(new URL('../../../../src/slopifc/testing/clash-placement.ifc.txt', import.meta.url), 'utf8')
// The cupboard ends at x = 0.5 m and the bin extends 0.2 m either side of its
// placement. A second bin 20 km away must not change the local clash or gap.
for (const worker of [false, true]) {
  for (const [near, far, tolerance, expected] of [
    ['0.6989', '20000.001', 0.001, 0.0011],
    ['0.6999', '20000.001', 0.000001, 0.0001],
    ['0.6991', '20000.', 0.001, 0],
    ['0.7011', '20000.001', 0.000001, 0],
    ['0.7009', '20000.', 0.000001, 0.0009],
  ]) {
    const scene = placement.replace('0.6989', near).replace('20000.001', far)
    const s = await runtime.openSession(new TextEncoder().encode(scene), { worker })
    try {
      const { renderData } = await s.prepareSnapshot()
      assert.equal(renderData.instances.count, 3)
      const options = {
        setA: [{ expressIDs: [18] }], setB: [{ expressIDs: [27, 37] }], hardToleranceM: tolerance,
        ...(Number(near) > 0.7 ? { mode: 'clearance', clearanceM: 0.001 } : {}),
      }
      // The public upload path must continue to use the supplied f32 matrices.
      if (near === '0.6989') {
        const uploaded = await runtime.detectClashes([{ modelId: 0, renderData }], { ...options, hardToleranceM: 1e-6 })
        assert.ok(Math.abs(uploaded.rows[0].penetration_depth_m - 0.00078125) < 1e-7)
      }
      for (const edited of [false, true]) {
        if (edited) {
          await s.enterEditing()
          await s.setAttribute(37, 'Name', 'Near')
        }
        for (const selector of [{}, { representationA: 'Body' }, { representationB: 'Body' }, { representationA: 'Body', representationB: 'Body' }]) {
          const { rows } = await s.detectClashes({ ...options, ...selector })
          const label = JSON.stringify({ worker, near, edited, selector })
          assert.equal(rows.length, expected ? 1 : 0, label)
          if (!expected) continue
          const [row] = rows
          assert.deepEqual([row.a.express_id, row.b.express_id], [18, 37], label)
          const distance = options.mode ? row.clearance_distance_m : row.penetration_depth_m
          assert.ok(Math.abs(distance - expected) < 1e-7, label)
        }
      }
      if (near === '0.6989') {
        // Refuse a selected preparation, then move the bin across the threshold.
        // Neither the failed batch nor the old revision can supply offsets.
        const selected = { ...options, representationA: 'Body' }
        await assert.rejects(s.detectClashes({ ...selected, memoryLimitBytes: 32 }), /memoryLimitBytes/)
        await s.commit([{ expressID: 30n, attribute: 0, value: {
          kind: 'list', values: [0.6991, 0, 0].map(value => ({ kind: 'real64', value })),
        } }])
        for (const request of [options, selected]) {
          assert.equal((await s.detectClashes(request)).rows.length, 0)
          const { rows } = await s.detectClashes({ ...request, hardToleranceM: 1e-6 })
          assert.ok(Math.abs(rows[0].penetration_depth_m - 0.0009) < 1e-7)
        }
      }
    } finally {
      s.dispose()
    }
  }
}

// Worker geometry, including a second representation pass, must arrive owned
// and keep the f64 placement offsets after the worker releases the read view.
const left = await runtime.openSession(new TextEncoder().encode(placement), { worker: true })
const right = await runtime.openSession(new TextEncoder().encode(placement), { worker: false })
try {
  await left.prepareSnapshot()
  for (const edited of [false, true]) {
    if (edited) {
      await left.enterEditing()
      await left.setAttribute(18, 'Name', 'Edited cupboard')
    }
    const { rows } = await runtime.detectClashes([left, right], {
      betweenModelsOnly: true, representationA: 'Body',
      setA: [{ modelId: 0, expressIDs: [18] }], setB: [{ modelId: 1, expressIDs: [37] }],
    })
    assert.equal(rows.length, 1)
    assert.equal(rows[0].a.name, edited ? 'Edited cupboard' : 'Cupboard')
    assert.ok(Math.abs(rows[0].penetration_depth_m - 0.0011) < 1e-7)
  }
} finally {
  left.dispose()
  right.dispose()
}
