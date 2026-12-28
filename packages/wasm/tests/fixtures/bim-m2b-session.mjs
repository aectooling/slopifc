import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'

const runtime = await createSlopIfc()
const source = await readFile(new URL('../../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const session = await runtime.openSession(source, { worker: process.argv[2] === 'worker' })
const storeyId = 17
const wall = async (start, end, thickness = 200) =>
  (await session.createWall({ storeyId, start, end, thickness, height: 4500, baseZ: 0, name: 'Wall' })).wallId
async function refused(command, code) {
  const before = await session.save()
  await assert.rejects(command, (error) => {
    assert.equal(error.code, code, error.message)
    return true
  })
  assert.deepEqual(await session.save(), before)
}
try {
  const a = await wall([0, 0], [6000, 0]),
    b = await wall([6000, 0], [6000, 4000], 300)
  const c = await wall([6000, 4000], [0, 4000]),
    d = await wall([0, 4000], [0, 0], 300)
  await refused(() => session.joinWalls({ wallAId: a, wallBId: a }), 'same_wall_join')
  await refused(() => session.joinWalls({ wallAId: a, wallBId: c }), 'parallel_or_collinear_walls')
  for (const [wallAId, wallBId] of [
    [a, b],
    [b, c],
    [c, d],
    [d, a],
  ]) {
    const joined = await session.joinWalls({ wallAId, wallBId })
    assert.equal((await session.joinWalls({ wallAId, wallBId })).connectionId, joined.connectionId)
  }
  const details = await session.recognizeWallDetails(a)
  assert.equal(details.safeStartX, 150)
  assert.equal(details.safeEndX, 5850)
  assert.deepEqual(details.connectedWallIds, [b, d])
  assert.equal((await session.recognizeWall(a)).length, 6000)
  const stem = await wall([3000, 0], [3000, 4000])
  for (const wallAId of [a, c]) await session.joinWalls({ wallAId, wallBId: stem, mode: 't_butt' })
  const island = await wall([1800, 1500], [1800, 2000])
  for (const point of [
    [1000, 1750],
    [5000, 2000],
  ]) {
    const boundary = await session.detectRoomBoundary({ storeyId, point })
    assert.equal(boundary.area, 2750 * 3800)
    assert.equal(boundary.outline.length, 4)
    assert(!boundary.wallIds.includes(island))
    const room = await session.createSpace({
      storeyId,
      outline: boundary.outline,
      height: boundary.recommendedHeight,
      name: 'Room',
    })
    assert.equal((await session.recognizeSpace(room.id)).height, 4500)
  }
  for (const [point, code] of [
    [[0, 0], 'point_inside_wall'],
    [[-1500, 1750], 'open_room_boundary'],
  ])
    await refused(() => session.detectRoomBoundary({ storeyId, point }), code)
  const gable = await session.createGableRoof({
    storeyId,
    ridgeStart: [-500, 2000],
    ridgeEnd: [6500, 2000],
    span: 5000,
    eaveZ: 2400,
    thickness: 220,
    pitchRadians: 0.5,
    name: 'Gable',
  })
  const updated = await session.updateGableRoof({ roofId: gable.roofId, thickness: 250 })
  assert.equal(updated.slab1Id, gable.slab1Id)
  for (const id of [gable.roofId, gable.slab1Id, gable.slab2Id]) {
    const recognized = await session.recognizeGableRoof(id)
    assert.equal(recognized.roofId, gable.roofId)
    assert(Math.abs(recognized.thickness - 250) < 1e-8)
  }
  for (const [id, count] of [
    [a, 1],
    [d, 2],
  ]) {
    await session.clipWallToRoof({ wallId: id, roofId: gable.slab2Id })
    assert.equal((await session.recognizeWallDetails(id)).clipCount, count)
    await session.updateWall({ wallId: id, baseZ: 20 })
    assert.equal((await session.recognizeWallDetails(id)).clipCount, count)
    await session.unclipWall(id)
    assert.equal((await session.recognizeWallDetails(id)).clipCount, 0)
  }
  await session.unjoinWall(a)
  assert.deepEqual((await session.recognizeWallDetails(a)).connectedWallIds, [])
  assert.equal((await session.recognizeWallDetails(a)).endSkew, 0)

  const corridor = await wall([0, 6000], [9000, 6000])
  const free = await wall([2000, 6000], [2000, 11000])
  const blocked = await wall([4000, 6000], [4000, 11000])
  for (const wallBId of [free, blocked]) await session.joinWalls({ wallAId: corridor, wallBId, mode: 't_butt' })
  const { doorId } = await session.placeHostedDoor({
    wallId: blocked, offsetAlongWall: 100, width: 800, height: 2000, frameWidth: 50, frameDepth: 80, name: 'Door',
  })
  const move = { wallId: corridor, start: [0, 6600], end: [9000, 6600], joints: 'keep' }
  await refused(() => session.updateWall({ ...move, joints: 'cut' }), 'invalid_value')
  const revision = await session.getRevision()
  const pending = session.updateWall(move, { expectedRevision: revision })
  move.joints = 'part'
  assert.deepEqual(await pending, {
    revision: revision + 1n, wallId: corridor, changed: [free], leftBehind: [blocked], partedFrom: [blocked],
  })
  assert.equal((await session.recognizeWall(free)).startLocal[1], 6700)
  assert.equal((await session.recognizeWall(blocked)).startLocal[1], 6100)
  assert.equal((await session.recognizeHostedDoor(doorId)).offsetAlongWall, 100)
  assert.deepEqual((await session.recognizeWallDetails(blocked)).connectedWallIds, [])
  await session.undo()
  assert.equal((await session.recognizeWall(free)).startLocal[1], 6100)
  assert.deepEqual((await session.recognizeWallDetails(blocked)).connectedWallIds, [corridor])
  assert.deepEqual((await session.updateWall(move)).partedFrom, [free, blocked])
} finally {
  session.dispose()
}
