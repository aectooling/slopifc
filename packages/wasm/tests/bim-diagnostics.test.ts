import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc, type IfcWallInput } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))

it('reports the public BIM input path and constraint without publishing a revision', async () => {
  const model = await (await createSlopIfc({ wasmBinary })).open(seed)
  const e = model.edit
  function refused(call: () => unknown, code: string, message: RegExp) {
    const before = e.getRevision()
    expect(call).toThrowError(expect.objectContaining({ code, message: expect.stringMatching(message) }))
    expect(e.getRevision()).toBe(before)
  }
  try {
    const wall = { storeyId: 17, start: [0, 0], end: [6000, 0], baseZ: 0, height: 3600, thickness: 200, name: 'Wall' } as const
    const invalid = (patch: Record<string, unknown>) => () => e.createWall({ ...wall, ...patch } as IfcWallInput)
    refused(invalid({ thickness: undefined }), 'invalid_value', /createWall\.thickness.*number/)
    refused(invalid({ storeyId: null }), 'invalid_entity_id', /createWall\.storeyId.*positive entity ID/)
    refused(invalid({ height: '3600' }), 'invalid_value', /createWall\.height.*number/)
    refused(invalid({ start: [1, 2, 3] }), 'invalid_value', /createWall\.start.*2D point/)
    refused(invalid({ justification: 'middle' }), 'invalid_value', /createWall\.justification.*center, left, right/)
    refused(invalid({ height: -1 }), 'invalid_dimensions', /createWall\.height.*positive/)
    const front = {
      storeyId: 17, start: [0, 0], end: [6000, 0], baseZ: 0, height: 3600, columns: 4, rows: 2,
      mullionWidth: 80, mullionDepth: 150, transomHeight: 60, panelThickness: 400, name: 'Front',
    } as const
    for (const columns of [0, 65, -1, 1.5])
      refused(() => e.createCurtainWall({ ...front, columns }), 'invalid_dimensions', /createCurtainWall\.columns.*1 to 64/)
    for (const rows of [0, 33])
      refused(() => e.createCurtainWall({ ...front, rows }), 'invalid_dimensions', /createCurtainWall\.rows.*1 to 32/)
    refused(() => e.createCurtainWall({ ...front, mullionWidth: 1200 }), 'invalid_dimensions', /mullionWidth.*bay widths/)
    refused(() => e.createCurtainWall({ ...front, transomHeight: 1200 }), 'invalid_dimensions', /transomHeight.*bay heights/)
    refused(() => e.createCurtainWall({ ...front, randomBytes: new Uint8Array() }),
      'insufficient_entropy', /createCurtainWall\.randomBytes.*at least 448 random bytes/)
    const { curtainWallId, plateIds } = e.createCurtainWall(front)
    expect(plateIds).toHaveLength(8)
    refused(() => e.updateCurtainWall({ curtainWallId, mullionWidth: 1400 }),
      'invalid_dimensions', /updateCurtainWall\.mullionWidth.*bay widths/)
    refused(() => e.recognizeWall(curtainWallId), 'not_a_wall', /not a wall/)
    refused(() => e.recognizeSlab(curtainWallId), 'not_a_slab', /not a slab/)
    expect(e.recognizeCurtainWall(curtainWallId).mullionWidth).toBe(80)
    // The largest supported grid gets as far as the exact entropy check.
    refused(() => e.createCurtainWall({ ...front, columns: 64, rows: 32, randomBytes: new Uint8Array() }),
      'insufficient_entropy', /at least 67648 random bytes/)
  } finally {
    model.close()
  }
})
