import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { createSlopIfc, type IfcMoveElementsInput, type IfcModel } from '../src/index.js'

const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })

it('translates a joined pair once, retaining both cuts at the removed boundary', async () => {
  const rt = await runtime
  const model = await rt.open(seed)
  const e = model.edit
  try {
    const wall = (start: [number, number], end: [number, number]) =>
      e.createWall({ storeyId: 17, start, end, baseZ: 0, thickness: 200, height: 3000, name: 'Wall' }).wallId
    const a = wall([0, 0], [6000, 0])
    const b = wall([6000, 0], [6000, 4000])
    const c = wall([6000, 4000], [1000, 4000])
    const inside = e.joinWalls({ wallAId: a, wallBId: b, mode: 'l_miter' }).connectionId
    const relationId = e.joinWalls({ wallAId: b, wallBId: c, mode: 'l_miter' }).connectionId
    const cuts = (m: IfcModel) => [m.edit.recognizeWallDetails(b).endSkew, m.edit.recognizeWallDetails(c).startSkew]
    const original = cuts(model)
    expect(original.every(skew => skew !== 0)).toBe(true)
    const before = e.save()
    const expectedRevision = e.getRevision()
    const input: IfcMoveElementsInput = { ids: [b, Number(a)], by: [100, -200, 50] }
    for (const ids of [[], [a, a], [a, 999999]]) {
      expect(() => e.moveElements({ ids, by: [0, 0, 0] })).toThrow()
    }
    expect(e.moveElements({ ids: [b], by: [0, 0, 0] })).toEqual({ ids: [b], revision: expectedRevision, parted: [] })
    expect(e.save()).toEqual(before)
    expect(e.moveElements(input, { expectedRevision })).toEqual({
      ids: [b, a], revision: expectedRevision + 1n, parted: [{ relationId, movedId: b, outsideId: c }],
    })
    const after = e.save()
    e.undo()
    expect(e.save()).toEqual(before)
    e.redo()
    expect(e.save()).toEqual(after)
    const saved = await rt.open(after)
    try {
      expect(saved.edit.recognizeWall(a)).toMatchObject({ localOrigin: [100, -200, 50], storeyId: 17n })
      expect(saved.edit.recognizeWall(b).localOrigin).toEqual([6100, -200, 50])
      expect(saved.edit.recognizeWall(c).localOrigin).toEqual([6000, 4000, 0])
      expect(cuts(saved)).toEqual(original)
      expect(saved.getEntities().get(inside)).toBeDefined()
      expect(saved.getEntities().get(relationId)).toBeUndefined()
      expect(saved.edit.recognizeWallDetails(b).connectedWallIds).toEqual([a])
      expect(saved.edit.recognizeWallDetails(c).connectedWallIds).toEqual([])
    } finally {
      saved.close()
    }
  } finally {
    model.close()
  }
})

it('preserves a 64-bit wall ID through the model and boundary report', async () => {
  const rt = await runtime
  const source = await rt.open(seed)
  const large = 9007199254740993n
  try {
    const wall = { storeyId: 17, start: [0, 0], baseZ: 0, thickness: 200, height: 3000, name: 'Wall' } as const
    const a = source.edit.createWall({ ...wall, end: [5000, 0] }).wallId
    const b = source.edit.createWall({ ...wall, end: [0, 4000] }).wallId
    const { connectionId } = source.edit.joinWalls({ wallAId: a, wallBId: b })
    const text = new TextDecoder().decode(source.edit.save()).replace(new RegExp(`#${a}\\b`, 'g'), `#${large}`)
    const model = await rt.open(new TextEncoder().encode(text))
    try {
      expect(model.edit.moveElements({ ids: [large], by: [0, 0, 1] })).toMatchObject({
        ids: [large], parted: [{ relationId: connectionId, movedId: large, outsideId: b }],
      })
    } finally {
      model.close()
    }
  } finally {
    source.close()
  }
})

it.each(['local', 'worker'])('moves a group in a packaged %s session', mode => {
  execFileSync('bun', [fileURLToPath(new URL('fixtures/bim-move-elements.mjs', import.meta.url)), mode], {
    timeout: 60000,
  })
}, 65000)
