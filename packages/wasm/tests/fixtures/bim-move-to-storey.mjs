import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'

const runtime = await createSlopIfc()
const seed = await readFile(new URL('../../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const session = await runtime.openSession(seed, { worker: process.argv[2] === 'worker' })
try {
  const { id: storeyId } = await session.createStorey({ buildingId: 15, name: 'Upper', elevation: 3000 })
  const slab = {
    storeyId: 17, outline: [[0, 0], [2000, 0], [2000, 2000], [0, 2000]], baseZ: 900, thickness: 200, name: 'Cover',
  }
  const { id: cover } = await session.createSlab(slab)
  const { id: other } = await session.createSlab({ ...slab, storeyId, name: 'Other' })
  await session.moveToStorey({ ids: [other], storeyId: 17, keep: 'height' })
  const expectedRevision = await session.getRevision()
  const options = { expectedRevision }
  const input = { ids: [cover], storeyId, keep: 'height', randomBytes: new Uint8Array(16).fill(42) }
  const pending = session.moveToStorey(input, options)
  input.ids[0] = other
  input.keep = 'place'
  input.randomBytes.fill(0)
  options.expectedRevision = 0n
  assert.deepEqual(await pending, { ids: [cover], revision: expectedRevision + 1n })
  assert.equal((await session.recognizeSlab(cover)).storeyId, storeyId)
  assert.equal((await session.recognizeSlab(cover)).baseZ, 900)
  assert.equal((await session.recognizeSlab(other)).storeyId, 17n)
  await assert.rejects(session.moveToStorey(input, { expectedRevision }), { code: 'stale_revision' })
  await assert.rejects(session.moveToStorey({ ...input, keep: 'floor' }), {
    code: 'invalid_value', message: /moveToStorey\.keep/,
  })
  assert.equal(await session.getRevision(), expectedRevision + 1n)
  await session.undo()
  assert.equal((await session.recognizeSlab(cover)).storeyId, 17n)
  await session.redo()
  await session.moveToStorey({ ids: [other], storeyId })
  const saved = await runtime.open(await session.save())
  try {
    const relation = saved.getEntities().byType('IfcRelContainedInSpatialStructure').at(0)
    assert.equal(relation.getString(0), saved.edit.generateGlobalId(new Uint8Array(16).fill(42)))
    assert.equal(saved.edit.recognizeSlab(other).baseZ, -2100)
  } finally {
    saved.close()
  }
} finally {
  session.dispose()
}
