import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'

const runtime = await createSlopIfc()
const seed = await readFile(new URL('../../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const session = await runtime.openSession(seed, { worker: process.argv[2] === 'worker' })
try {
  const wall = async (start, end) => (await session.createWall({
    storeyId: 17, start, end, baseZ: 0, thickness: 200, height: 3000, name: 'Wall',
  })).wallId
  const a = await wall([0, 0], [6000, 0])
  const b = await wall([0, 4000], [6000, 4000])
  const p = await wall([3000, 0], [3000, 4000])
  const q = await wall([1000, 5000], [3000, 5000])
  const join = async wallAId => (await session.joinWalls({ wallAId, wallBId: p, mode: 't_butt' })).connectionId
  const first = await join(b)
  const second = await join(a)
  const expectedRevision = await session.getRevision()
  const input = { ids: [q, p], by: [500, 0, 0] }
  const options = { expectedRevision }
  // Sliding along both walls leaves both contacts geometrically possible.
  const pending = session.moveElements(input, options)
  input.ids[0] = a
  input.by.fill(0)
  options.expectedRevision = 0n
  assert.deepEqual(await pending, {
    ids: [q, p], revision: expectedRevision + 1n,
    parted: [
      { relationId: first, movedId: p, outsideId: b },
      { relationId: second, movedId: p, outsideId: a },
    ],
  })
  assert.equal((await session.recognizeWall(p)).startLocal[0], 3500)
  assert.equal((await session.recognizeWall(q)).startLocal[0], 1500)
  assert.deepEqual((await session.recognizeWallDetails(p)).connectedWallIds, [])
  await assert.rejects(session.moveElements(input, { expectedRevision }), { code: 'stale_revision' })
  assert.deepEqual(await session.moveElements(input), { ids: [a, p], revision: expectedRevision + 1n, parted: [] })
  await session.undo()
  assert.equal((await session.recognizeWall(p)).startLocal[0], 3000)
  assert.deepEqual((await session.recognizeWallDetails(p)).connectedWallIds, [a, b])
} finally {
  session.dispose()
}
