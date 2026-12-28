import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc, type IfcWallInput, type IfcWallUpdateResult } from '../src/index.js'

const source = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })

it('shortens and extends four partitions in one corridor edit, retaining the façade joins', async () => {
  const model = await (await runtime).open(source)
  const edit = model.edit
  const wall = (start: IfcWallInput['start'], end: IfcWallInput['end'], thickness = 150) =>
    edit.createWall({ storeyId: 17, start, end, thickness, height: 3000, baseZ: 0, name: 'Wall' }).wallId
  try {
    const facade = wall([0, 5150], [9000, 5150], 300)
    const corridor = wall([0, -75], [9000, -75])
    const partitions = [2000, 4000, 6000, 8000].map(x => {
      const wallBId = wall([x, -75], [x, 5150])
      for (const wallAId of [corridor, facade]) edit.joinWalls({ wallAId, wallBId, mode: 't_butt' })
      return wallBId
    })
    const guids = () => partitions.map(id => model.getEntities().get(id)!.getString('GlobalId'))
    const original = guids()
    const check = (startY: number, connected = [facade, corridor]) => {
      expect(guids()).toEqual(original)
      for (const id of partitions) {
        const { startLocal, endLocal } = edit.recognizeWall(id)
        expect(startLocal[1]).toBeCloseTo(startY)
        expect(endLocal[1]).toBeCloseTo(5000)
        expect(edit.recognizeWallDetails(id).connectedWallIds).toEqual(connected)
      }
    }
    check(0)
    const before = edit.getRevision()
    const result: IfcWallUpdateResult = edit.updateWall(
      { wallId: corridor, start: [0, 525], end: [9000, 525], joints: 'keep' },
      { expectedRevision: before },
    )
    expect(result).toEqual({ revision: before + 1n, wallId: corridor, changed: partitions, leftBehind: [], partedFrom: [] })
    check(600)
    edit.undo()
    expect(edit.recognizeWall(corridor).startLocal).toEqual([0, -75])
    check(0)
    edit.redo()
    check(600)

    // The default can rejoin a nearby wall, but cannot extend these partitions by 600 mm.
    expect(edit.updateWall({ wallId: corridor, start: [0, 425], end: [9000, 425] })).toMatchObject({
      changed: partitions, leftBehind: [], partedFrom: [],
    })
    check(500)
    edit.undo()
    const back = { wallId: corridor, start: [0, -75], end: [9000, -75] } as const
    expect(edit.updateWall(back)).toMatchObject({ changed: [], leftBehind: [], partedFrom: partitions })
    check(600, [facade])
    edit.undo()
    expect(edit.updateWall({ ...back, joints: 'keep' })).toMatchObject({
      changed: partitions, leftBehind: [], partedFrom: [],
    })
    check(0)
    expect(edit.updateWall({ wallId: corridor, joints: 'part' })).toMatchObject({
      changed: [], leftBehind: [], partedFrom: partitions,
    })
    check(0, [facade])
  } finally {
    model.close()
  }
})

it('rejects invalid joint policies without changing the wall or publishing a revision', async () => {
  const model = await (await runtime).open(source)
  const edit = model.edit
  try {
    const { wallId } = edit.createWall({
      storeyId: 17, start: [0, 0], end: [9000, 0], thickness: 150, height: 3000, baseZ: 0, name: 'Wall',
    })
    const before = edit.recognizeWall(wallId)
    for (const joints of ['cut', 'keep!', null, true]) {
      expect(() => edit.updateWall({ wallId, height: 4000, joints: joints as never })).toThrowError(
        expect.objectContaining({ code: 'invalid_value', message: expect.stringMatching(/updateWall\.joints.*keep, part/) }),
      )
      expect(edit.recognizeWall(wallId)).toEqual(before)
    }
  } finally {
    model.close()
  }
})
