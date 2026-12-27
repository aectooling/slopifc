import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc, roofAtGeometry } from '../../dist/index.js'

const runtime = await createSlopIfc()
const source = await readFile(new URL('../../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const session = await runtime.openSession(source, { worker: true })
try {
  const { id } = await session.createRoof({
    storeyId: 17, name: 'Flat', outline: [[0, 0], [6000, 0], [6000, 4000], [0, 4000]],
    eaveZ: 3000, thickness: 250,
  })
  const view = await session.acquireReadView()
  try {
    const { metresPerUnit } = await session.getLengthUnit()
    await session.removeProducts([id])
    const options = { expressIDs: [id], modelOrigin: [20, -4, 10] }
    const current = await session.prepareEditedGeometry(options)
    const pinned = await session.prepareViewGeometry(view, options)
    const query = ({ renderData }) => roofAtGeometry({ renderData, productIds: [id], points: [[2000, 1000]], metresPerUnit })
    assert.deepEqual(query(current), [null])
    assert.deepEqual(query(pinned), [{ slabId: id, top: 3250, underside: 3000 }])
  } finally { await view.release() }
} finally { session.dispose() }
