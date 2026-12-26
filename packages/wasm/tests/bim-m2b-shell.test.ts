import { readFileSync } from 'node:fs'
import { createSlopIfc } from '../src/index.js'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'

it.each(['local', 'worker'])(
  'joins, clips and discovers rooms in a %s session',
  (mode) => {
    execFileSync('bun', [fileURLToPath(new URL('fixtures/bim-m2b-session.mjs', import.meta.url)), mode], {
      timeout: 60000,
    })
  },
  65000,
)

const source = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })

it('validates junction geometry, shifts openings with a butt trim and preserves the opposite miter', async () => {
  const m = await (await runtime).open(source)
  const e = m.edit
  const make = (start: readonly [number, number], end: readonly [number, number], baseZ = 0, storeyId = 17n) =>
    e.createWall({ storeyId, start, end, baseZ, thickness: 200, height: 3000, name: 'Wall' }).wallId
  const refuse = (f: () => unknown, code: string) => {
    const revision = e.getRevision()
    expect(f).toThrowError(expect.objectContaining({ code }))
    expect(e.getRevision()).toBe(revision)
  }
  try {
    const a = make([0, 0], [6000, 0]),
      b = make([0, 0], [0, 5000])
    const win = e.placeHostedWindow({
      wallId: b,
      offsetAlongWall: 800,
      width: 750,
      sillHeight: 800,
      height: 1200,
      frameDepth: 100,
      frameWidth: 50,
      name: 'Window',
    }).windowId!
    e.joinWalls({ wallAId: a, wallBId: b, mode: 'l_butt' })
    expect(e.recognizeWall(b).startLocal).toEqual([0, 100])
    expect(e.recognizeHostedWindow(win).offsetAlongWall).toBe(700)
    expect(e.recognizeWallDetails(b).startSkew).toBeCloseTo(0)
    const third = make([0, 0], [5000, 5000])
    refuse(() => e.joinWalls({ wallAId: b, wallBId: third }), 'ambiguous_wall_junction')
    const upper = e.createStorey({ buildingId: 15, name: 'Upper', elevation: 3000 }).id
    const across = make([0, 1000], [0, 2000], 0, upper)
    refuse(() => e.joinWalls({ wallAId: a, wallBId: across }), 'cross_storey_join')
    const high = make([500, 0], [500, 2000], 4000)
    refuse(() => e.joinWalls({ wallAId: a, wallBId: high }), 'disjoint_wall_elevation')
    const far = make([9000, 0], [9000, 2000])
    refuse(() => e.joinWalls({ wallAId: a, wallBId: far }), 'walls_do_not_meet')
    const cross = make([2000, -1000], [2000, 2000])
    refuse(() => e.joinWalls({ wallAId: a, wallBId: cross }), 'ambiguous_wall_junction')
    const short = make([5500, 0], [5500, 50])
    refuse(() => e.joinWalls({ wallAId: a, wallBId: short }), 'join_collapses_wall')
    const q = make([6000, 0], [2000, 200])
    refuse(() => e.joinWalls({ wallAId: a, wallBId: q }), 'acute_wall_join')
    const end = make([6000, 0], [6000, 3000])
    refuse(() => e.joinWalls({ wallAId: a, wallBId: end, mode: 't_butt' }), 'invalid_join_geometry')
    e.joinWalls({ wallAId: a, wallBId: end })
    expect(e.recognizeWallDetails(a).safeEndX).toBeCloseTo(e.recognizeWall(a).length - 100)
    e.updateWall({ wallId: a, height: 3400 })
    expect(e.recognizeWallDetails(a).connectedWallIds).toHaveLength(2)
    e.updateWall({ wallId: a, thickness: 240 })
    expect(e.recognizeWallDetails(a)).toMatchObject({ endSkew: -100, connectedWallIds: [b, end] })
    expect(e.recognizeWallDetails(end).startSkew).toBeCloseTo(120)
    expect(e.recognizeWall(b).startLocal).toEqual([0, 120])
    expect(e.recognizeHostedWindow(win).offsetAlongWall).toBe(680)
  } finally {
    m.close()
  }
})

it('clips across storeys and rejects erased walls, missed footprints and high openings', async () => {
  const m = await (await runtime).open(source)
  try {
    const e = m.edit
    const upper = e.createStorey({ buildingId: 15, name: 'Upper', elevation: 2600 }).id
    const { wallId } = e.createWall({
      storeyId: 17,
      start: [0, 0],
      end: [4000, 0],
      baseZ: 0,
      thickness: 200,
      height: 4000,
      name: 'Wall',
    })
    const roof = e.createRoof({
      storeyId: upper,
      outline: [
        [-200, -500],
        [4200, -500],
        [4200, 500],
        [-200, 500],
      ],
      eaveZ: 0,
      thickness: 200,
      name: 'Roof',
    }).id
    const clip = () => e.clipWallToRoof({ wallId, roofId: roof })
    const win = e.placeHostedWindow({
      wallId,
      offsetAlongWall: 800,
      width: 750,
      sillHeight: 1800,
      height: 1000,
      frameWidth: 50,
      frameDepth: 100,
      name: 'Window',
    }).windowId!
    expect(clip).toThrowError(expect.objectContaining({ code: 'opening_intersects_roof_clip' }))
    e.updateHostedWindow({ windowId: win, sillHeight: 1000 })
    clip()
    expect(e.recognizeWallDetails(wallId).clipCount).toBe(1)
    expect(() => e.updateHostedWindow({ windowId: win, sillHeight: 1800 })).toThrowError(
      expect.objectContaining({ code: 'opening_intersects_roof_clip' }),
    )
    expect(() => e.updateWall({ wallId, baseZ: 2600 })).toThrowError(
      expect.objectContaining({ code: 'clip_erases_wall' }),
    )
    e.updateWall({ wallId, height: 2400 })
    expect(e.recognizeWallDetails(wallId).clipCount).toBe(0)
    expect(clip).toThrowError(expect.objectContaining({ code: 'wall_below_roof' }))
    e.updateRoof({
      roofId: roof,
      outline: [
        [5000, 0],
        [6000, 0],
        [6000, 1000],
        [5000, 1000],
      ],
    })
    expect(clip).toThrowError(expect.objectContaining({ code: 'wall_outside_roof_footprint' }))
    expect(() => e.recognizeGableRoof(roof)).toThrowError(expect.objectContaining({ code: 'not_a_gable_roof' }))
  } finally {
    m.close()
  }
})

it('splits crossing and collinear lines, prunes stubs, and limits the arrangement', async () => {
  const m = await (await runtime).open(source)
  try {
    const detect = (lines: readonly (readonly [readonly [number, number], readonly [number, number]])[]) =>
      m.edit.detectRoomBoundary({ storeyId: 17, point: [150, 150], extraLines: lines })
    const edges = [
      [
        [0, 0],
        [1000, 0],
      ],
      [
        [1000, 0],
        [1000, 500],
      ],
      [
        [1000, 500],
        [0, 500],
      ],
      [
        [0, 500],
        [0, 0],
      ],
    ] as const
    const result = detect([
      ...edges,
      [
        [500, -100],
        [500, 600],
      ],
      [
        [250, 0],
        [750, 0],
      ],
      [
        [300, 0],
        [300, 200],
      ],
    ])
    expect(result.area).toBe(500 * 500)
    expect(result.outline).toHaveLength(4)
    expect(() => detect(Array.from({ length: 2049 }, () => edges[0]))).toThrowError(
      expect.objectContaining({ code: 'room_boundary_too_complex' }),
    )
    expect(() =>
      detect([
        [
          [0, 0],
          [1000, 0],
        ],
        [
          [1000, 0],
          [1000, 0.5],
        ],
        [
          [1000, 0.5],
          [2000, 500],
        ],
        [
          [2000, 500],
          [0, 500],
        ],
        [
          [0, 500],
          [0, 0],
        ],
      ]),
    ).toThrowError(expect.objectContaining({ code: 'degenerate_room_boundary' }))
  } finally {
    m.close()
  }
})

it('snaps a small wall-end gap and optionally includes curtain-wall boundaries', async () => {
  const m = await (await runtime).open(source)
  try {
    const e = m.edit,
      storeyId = 17
    const wall = (start: readonly [number, number], end: readonly [number, number]) =>
      e.createWall({ storeyId, start, end, thickness: 200, height: 3000, baseZ: 0, name: 'Wall' })
    wall([0, 0], [6300, 0])
    wall([6000, 104], [6000, 4000])
    wall([6000, 4000], [0, 4000])
    const { curtainWallId } = e.createCurtainWall({
      storeyId,
      start: [0, 4000],
      end: [0, 0],
      height: 3000,
      baseZ: 0,
      columns: 1,
      rows: 1,
      mullionWidth: 80,
      mullionDepth: 200,
      transomHeight: 60,
      panelThickness: 20,
      name: 'Curtain',
    })
    const input = { storeyId, point: [3000, 2000] as const }
    expect(() => e.detectRoomBoundary({ ...input, snapTolerance: 0 })).toThrowError(
      expect.objectContaining({ code: 'open_room_boundary' }),
    )
    expect(() => e.detectRoomBoundary({ ...input, includeCurtainWalls: false })).toThrowError(
      expect.objectContaining({ code: 'open_room_boundary' }),
    )
    const room = e.detectRoomBoundary(input)
    expect(room.wallIds).toContain(curtainWallId)
    expect(room.area).toBeCloseTo(5800 * 3800)
    expect(() => e.detectRoomBoundary({ ...input, snapTolerance: 51 })).toThrowError(
      expect.objectContaining({ code: 'invalid_dimensions' }),
    )
  } finally {
    m.close()
  }
})

it('refuses infinite maxExtension and a third wall at an l_butt corner, and tie-breaks shared ray vertices', async () => {
  const m = await (await runtime).open(source)
  try {
    const e = m.edit, storeyId = 17
    const w = (start: readonly [number, number], end: readonly [number, number]) =>
      e.createWall({ storeyId, start, end, thickness: 200, height: 3000, baseZ: 0, name: 'Wall' }).wallId
    const a = w([0, 0], [4000, 0])
    const b = w([0, 0], [0, 3000])
    const c = w([0, 0], [0, -2500])
    expect(() => e.joinWalls({ wallAId: a, wallBId: b, maxExtension: Number.POSITIVE_INFINITY })).toThrowError(
      expect.objectContaining({ code: 'invalid_value' }),
    )
    expect(() => e.joinWalls({ wallAId: a, wallBId: b, maxExtension: -1 })).toThrowError(
      expect.objectContaining({ code: 'invalid_join_geometry' }),
    )
    e.joinWalls({ wallAId: a, wallBId: b, mode: 'l_butt' })
    expect(() => e.joinWalls({ wallAId: a, wallBId: c, mode: 'auto' })).toThrowError(
      expect.objectContaining({ code: 'ambiguous_wall_junction' }),
    )
  } finally {
    m.close()
  }
  const m2 = await (await runtime).open(source)
  try {
    const box = [
      [[-6000, 0], [6000, 0]],
      [[6000, 0], [6000, 3000]],
      [[6000, 3000], [-6000, 3000]],
      [[-6000, 3000], [-6000, 0]],
      [[-5000.3, 1500.47], [0.7, 1000.1]],
      [[0.7, 1000.1], [5000.3, 1500.47]],
      [[5000.3, 1500.47], [5000.3, 2500.47]],
      [[5000.3, 2500.47], [-5000.3, 2500.47]],
      [[-5000.3, 2500.47], [-5000.3, 1500.47]],
    ] as const
    const r = m2.edit.detectRoomBoundary({ storeyId: 17, point: [-2000, 1000.1], extraLines: box, includeCurtainWalls: false })
    expect(r.area).toBeCloseTo(12000 * 3000, 0)
  } finally {
    m2.close()
  }
})
