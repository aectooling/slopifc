import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { createSlopIfc, type IfcMoveToStoreyInput, type IfcMoveToStoreyResult } from '../src/index.js'

const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const outline = [[0, 0], [2000, 0], [2000, 2000], [0, 2000]] as const
const slab = { storeyId: 17, outline, baseZ: 900, thickness: 200, name: 'Cover' }

it.each([undefined, 'place', 'height'] as const)('moves a cover with keep=%s through undo, redo and save', async keep => {
  const rt = await runtime
  const model = await rt.open(seed)
  const e = model.edit
  try {
    const storeyId = e.createStorey({ buildingId: 15, elevation: 3000, name: 'Upper' }).id
    const cover = e.createSlab(slab).id
    const other = e.createSlab({ ...slab, storeyId, name: 'Other' }).id
    // Merge the slabs into one containment so moving the cover splits it.
    e.moveToStorey({ ids: [other], storeyId: 17, keep: 'height' })
    const guid = model.getEntities().get(cover)!.getString('GlobalId')!
    const randomBytes = new Uint8Array(16).fill(42)
    const relationGuid = e.generateGlobalId(randomBytes)
    const expectedRevision = e.getRevision()
    const input: IfcMoveToStoreyInput = { ids: [Number(cover)], storeyId, randomBytes }
    if (keep !== undefined) input.keep = keep
    const result: IfcMoveToStoreyResult = e.moveToStorey(input, { expectedRevision })
    expect(result).toEqual({ revision: expectedRevision + 1n, ids: [cover] })
    expect(model.getEntities().byGuid(relationGuid)!.getRef(5)!.getExpressID()).toBe(storeyId)
    expect(e.recognizeSlab(other).storeyId).toBe(17n)
    const baseZ = keep === 'height' ? 900 : -2100
    expect(e.recognizeSlab(cover)).toMatchObject({ storeyId, baseZ })
    e.undo()
    expect(e.recognizeSlab(cover)).toMatchObject({ storeyId: 17n, baseZ: 900 })
    expect(model.getEntities().byGuid(relationGuid)).toBeUndefined()
    e.redo()
    e.moveToStorey({ ids: [other], storeyId })
    const saved = await rt.open(e.save())
    try {
      const entities = saved.getEntities()
      const product = entities.byGuid(guid)!
      expect(product.getExpressID()).toBe(cover)
      expect(product.getRef(5)!.getRef(0)!.getExpressID()).toBe(entities.get(storeyId)!.getRef(5)!.getExpressID())
      expect(saved.edit.recognizeSlab(cover)).toMatchObject({ storeyId, baseZ })
      const relations = [...entities.byType('IfcRelContainedInSpatialStructure')]
      expect(relations).toHaveLength(1)
      expect(relations[0]!.getRef(5)!.getExpressID()).toBe(storeyId)
      expect(relations[0]!.get(4)).toMatchObject({
        kind: 'list', values: [{ expressID: cover }, { expressID: other }],
      })
      saved.edit.updateSlab({ slabId: cover, baseZ: 1000 })
      expect(saved.edit.recognizeSlab(cover)).toMatchObject({ storeyId, baseZ: 1000 })
    } finally {
      saved.close()
    }
  } finally {
    model.close()
  }
})

it('moves joined walls and a hosted door together and returns just the selected roots in order', async () => {
  const model = await (await runtime).open(seed)
  const e = model.edit
  try {
    const storeyId = e.createStorey({ buildingId: 15, elevation: 3000, name: 'Upper' }).id
    const wall = { storeyId: 17, start: [0, 0], thickness: 200, height: 3000, baseZ: 0, name: 'Wall' } as const
    const a = e.createWall({ ...wall, end: [5000, 0] }).wallId
    const b = e.createWall({ ...wall, end: [0, 4000] }).wallId
    e.joinWalls({ wallAId: a, wallBId: b })
    const { doorId, openingId } = e.placeHostedDoor({
      wallId: a, offsetAlongWall: 900, width: 900, height: 2100, frameDepth: 80, frameWidth: 50, name: 'Door',
    })
    const revision = e.getRevision()
    expect(() => e.moveToStorey({ ids: [doorId], storeyId })).toThrowError(expect.objectContaining({ code: 'ambiguous_parent' }))
    expect(() => e.moveToStorey({ ids: [a], storeyId })).toThrowError(expect.objectContaining({ code: 'cross_storey_join' }))
    expect(e.getRevision()).toBe(revision)
    expect(e.moveToStorey({ ids: [b, a], storeyId, keep: 'height' })).toEqual({ ids: [b, a], revision: revision + 1n })
    expect(e.recognizeWall(a)).toMatchObject({ storeyId, openingIds: [openingId] })
    expect(e.recognizeWallDetails(b).connectedWallIds).toEqual([a])
    expect(e.recognizeHostedDoor(doorId)).toMatchObject({ wallId: a, openingId })
    e.undo()
    expect(e.recognizeWall(a)).toMatchObject({ storeyId: 17n, openingIds: [openingId] })
    expect(e.recognizeWall(b).storeyId).toBe(17n)
  } finally {
    model.close()
  }
})

it('rejects invalid requests without changing the revision or saved model', async () => {
  const model = await (await runtime).open(seed)
  const e = model.edit
  try {
    const storeyId = e.createStorey({ buildingId: 15, elevation: 3000, name: 'Upper' }).id
    const cover = e.createSlab(slab).id
    const space = e.createSpace({ storeyId: 17, outline, height: 2600, name: 'Office' }).id
    const before = e.save()
    const revision = e.getRevision()
    const move = (patch: Record<string, unknown>) => () => e.moveToStorey({ ids: [cover], storeyId, ...patch })
    for (const keep of ['floor', '', null, false]) {
      expect(move({ keep })).toThrowError(expect.objectContaining({
        code: 'invalid_value', message: expect.stringMatching(/moveToStorey\.keep.*place, height/),
      }))
    }
    for (const id of [0, -1n, 1.2, Number.MAX_SAFE_INTEGER + 1, '17']) {
      expect(move({ ids: [id] })).toThrowError(expect.objectContaining({ code: 'invalid_entity_id' }))
    }
    expect(move({ ids: [] })).toThrowError(expect.objectContaining({ code: 'invalid_columns' }))
    expect(move({ ids: [cover, cover] })).toThrowError(expect.objectContaining({ code: 'invalid_columns' }))
    expect(move({ ids: [cover, space] })).toThrowError(expect.objectContaining({ code: 'wrong_entity_type' }))
    expect(move({ storeyId: 15 })).toThrowError(expect.objectContaining({ code: 'not_a_storey' }))
    expect(move({ randomBytes: new Uint8Array(15) })).toThrowError(expect.objectContaining({
      code: 'insufficient_entropy', requiredRandomBytes: 16,
    }))
    expect(move({ randomBytes: new Uint8Array(17) })).toThrow(/16 random bytes/)
    expect(() => e.moveToStorey({ ids: [cover], storeyId }, { expectedRevision: 0 }))
      .toThrowError(expect.objectContaining({ code: 'stale_revision' }))
    expect(e.getRevision()).toBe(revision)
    expect(e.save()).toEqual(before)
  } finally {
    model.close()
  }
})

it.each(['local', 'worker'])('copies moveToStorey input in a packaged %s session', mode => {
  execFileSync('bun', [fileURLToPath(new URL('fixtures/bim-move-to-storey.mjs', import.meta.url)), mode], {
    timeout: 60000,
  })
}, 65000)
