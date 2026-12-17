import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'

assert.equal(typeof Worker, 'function')
const wasmBinary = await readFile(new URL('../../dist/slopifc.wasm', import.meta.url))
const runtime = await createSlopIfc({ wasmBinary })
const source = await readFile(new URL('../../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const session = await runtime.openSession(source, { worker: true })
try {
  const { wallId } = await session.createWall(
    { storeyId: 17, start: [0, 0], end: [4000, 0], baseZ: 0, height: 3000, thickness: 200, name: 'Wall' },
    { expectedRevision: 0 },
  )
  const window = {
    wallId,
    offsetAlongWall: 500,
    sillHeight: 800,
    width: 1000,
    height: 1200,
    frameWidth: 50,
    frameDepth: 100,
    name: 'Window',
  }
  const { windowId } = await session.placeHostedWindow(window, { expectedRevision: 1 })
  await assert.rejects(session.placeHostedWindow(window), (e) => e.code === 'overlapping_opening')
  await assert.rejects(session.updateWall({ wallId, height: 1000 }), (e) => e.code === 'opening_out_of_bounds')
  await assert.rejects(
    session.updateHostedWindow({ windowId, width: 500 }, { expectedRevision: 1 }),
    (e) => e.code === 'stale_revision',
  )
  await session.updateHostedWindow({ windowId, width: 800, sillHeight: 950 })
  assert.equal((await session.recognizeWall(wallId)).openingIds.length, 1)
  const recognized = await session.recognizeHostedWindow(windowId)
  const saved = await runtime.open(await session.save())
  try {
    assert.deepEqual({ ...saved.edit.recognizeHostedWindow(windowId), revision: recognized.revision }, recognized)
  } finally {
    saved.close()
  }
} finally {
  session.dispose()
}
