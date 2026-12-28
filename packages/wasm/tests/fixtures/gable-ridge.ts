import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { buffer } from 'node:stream/consumers'

const dist = new URL('../../dist/index.js', import.meta.url)
const { createSlopIfc }: typeof import('../../src/index.js') = await import(dist.href)

const runtime = await createSlopIfc()
const source = await readFile(new URL('../../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const worker = process.argv[2] === 'worker'
const session = await runtime.openSession(source, { worker })
try {
  const storeyId = (await session.createStorey({ buildingId: 15, name: 'Attic', elevation: 5600 })).id
  const { roofId, slab1Id, slab2Id } = await session.createGableRoof({
    storeyId, name: 'Roof', ridgeStart: [-350, 3500], ridgeEnd: [8750, 3500],
    span: 7800, eaveZ: 500, thickness: 220, pitchRadians: 40 * Math.PI / 180,
  })
  const check = async (mm: number) => {
    const revision = await session.getRevision()
    for (const id of [roofId, slab1Id, slab2Id]) {
      const roof = await session.recognizeGableRoof(id, { expectedRevision: revision })
      assert.equal(roof.roofId, roofId)
      assert.equal(roof.revision, revision)
      assert.ok(roof.ridgeZ !== undefined && Math.abs(roof.ridgeZ - mm) < 1e-6)
    }
    assert.equal(await session.getRevision(), revision)
  }
  await check(9659.678165)
  await session.updateStorey({ storeyId, elevation: 6600 })
  await check(10659.678165)
  await session.undo()
  await check(9659.678165)
} finally { session.dispose() }

const tilted = await runtime.openSession(await buffer(process.stdin), { worker })
try {
  const { roofId, slab1Id, slab2Id } = await tilted.createGableRoof({
    storeyId: 17, name: 'Roof', ridgeStart: [6, 2], ridgeEnd: [1, 2],
    span: 8, eaveZ: 0.5, thickness: 0.2, pitchRadians: Math.atan(0.75),
  })
  for (const id of [roofId, slab1Id, slab2Id]) {
    const { ridgeZ } = await tilted.recognizeGableRoof(id)
    assert.ok(ridgeZ !== undefined && Math.abs(ridgeZ - 12.6) < 1e-10)
  }
} finally { tilted.dispose() }
