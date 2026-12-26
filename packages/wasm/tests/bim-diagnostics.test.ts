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
    for (const height of ['3600', null, true])
      refused(invalid({ height }), 'invalid_value', /createWall\.height.*finite number/)
    for (const start of [null, '12', { 0: 1, 1: 2, length: 2 }, [1], [1, 2, 3]])
      refused(invalid({ start }), 'invalid_value', /createWall\.start.*2D point/)
    for (const x of [null, false, '1', [1], {}, 1n, undefined, NaN, Infinity])
      refused(invalid({ start: [x, 0] }), 'invalid_value', /createWall\.start\[0\].*finite number/)
    for (const justification of ['middle', 'left-aligned', '', null, ['left']])
      refused(invalid({ justification }), 'invalid_value', /createWall\.justification.*center, left, right/)
    refused(invalid({ height: -1 }), 'invalid_dimensions', /createWall\.height.*positive/)
    const { wallId } = e.createWall({ ...wall, justification: 'center' })
    refused(() => e.updateWall({ wallId, end: null as never }), 'invalid_value', /updateWall\.end.*2D point/)
    refused(() => e.updateWall({ wallId, end: [6000, false as never] }),
      'invalid_value', /updateWall\.end\[1\].*finite number/)
    expect(e.recognizeWall(wallId).endLocal).toEqual(wall.end)
    refused(() => e.joinWalls({ wallAId: wallId, wallBId: wallId, mode: 'l-butt' as never }),
      'invalid_value', /joinWalls\.mode.*auto, l_miter, l_butt, t_butt/)
    const slab = { storeyId: 17, outline: [[0, 0], [1000, 0], [0, 1000]], thickness: 100, baseZ: 0, name: 'Slab' } as const
    refused(() => e.createSlab({ ...slab, predefinedType: 'BASE-SLAB' as never }),
      'invalid_value', /createSlab\.predefinedType.*FLOOR, ROOF, LANDING, BASESLAB, NOTDEFINED/)
    refused(() => e.createSlab({ ...slab, voids: [[wall.start, null as never]] }),
      'invalid_value', /createSlab\.voids\[0\]\[1\].*2D point/)
    refused(() => e.createSlab({ ...slab, voids: [null as never] }),
      'invalid_value', /createSlab\.voids\[0\].*array/)
    refused(() => e.createGrid({ containerId: 17, name: 'Grid', uAxes: [null as never], vAxes: [] }),
      'invalid_value', /createGrid\.uAxes\[0\].*object/)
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
