import { expect, it, vi } from 'vitest'
import { Matrix4, Vector3 } from 'three'
import { IfcInvalidArgumentError, IfcStaleRevisionError, type IfcRecognizedGableRoof } from '@aectooling/slopifc-wasm'
import type { Frame } from '../lib/authoring-math'
import type { LoadedIfc } from '../types'
import { clipReport, clipToRoof, readWallsUnder } from './roof-walls'
import type { EditOperation } from './edit-store'

// Storey frame = project metres, viewer Y up, like the e2e scene.
const frame = { m: 1, matrix: new Matrix4(), toViewer: (p: readonly number[]) => new Vector3(p[0], p[2], -p[1]), toLocal: (v: Vector3) => [v.x, -v.z, v.y] } as unknown as Frame
const frameFor = async () => frame
const roof = (eaveZ: number): IfcRecognizedGableRoof => ({ revision: 0n, roofId: 50n, storeyId: 17n, ridgeStart: [-4.4, 0], ridgeEnd: [4.4, 0], span: 6.8, eaveZ, thickness: .2, pitchRadians: Math.PI / 6 }) as unknown as IfcRecognizedGableRoof
const walls: Record<number, [number, number, number, number]> = { 1: [-4, -3, 4, -3], 2: [4, -3, 4, 3], 3: [4, 3, -4, 3], 4: [-4, 3, -4, -3], 5: [20, 0, 24, 0] }

function fixture() {
  const top: Record<number, number> = { 1: 3, 2: 3, 3: 3, 4: 3, 5: 3 }
  const instances = () => Object.entries(walls).map(([id, [x0, y0, x1, y1]]) => ({
    expressID: Number(id), category: 'IFCWALL', minX: Math.min(x0, x1) - .1, maxX: Math.max(x0, x1) + .1, minZ: -Math.max(y0, y1) - .1, maxZ: -Math.min(y0, y1) + .1,
    minElevation: 0, maxElevation: top[Number(id)],
  }))
  const session = {
    recognizeWall: vi.fn(async (id: number) => {
      const [x0, y0, x1, y1] = walls[id], length = Math.hypot(x1 - x0, y1 - y0)
      return { revision: 0n, storeyId: 17n, startLocal: [x0, y0], endLocal: [x1, y1], xDir: [(x1 - x0) / length, (y1 - y0) / length], length, baseZ: 0, height: 3, thickness: .2 }
    }),
    recognizeWallDetails: vi.fn<(id: number) => Promise<{ clipCount: number }>>(async () => ({ clipCount: 0 })),
  }
  const model = { session, instances: instances(), unavailableIDs: new Set<number>() } as unknown as LoadedIfc
  return { model, session, top, refresh: () => { model.instances = instances() as unknown as LoadedIfc['instances'] } }
}

const ids = async (p: Promise<{ walls: { id: number }[] }>) => (await p).walls.map(w => w.id)

it('shares one read per roof and revision across inspector remounts', async () => {
  const { model, session } = fixture()
  const first = readWallsUnder(model, roof(2.2), 1, frameFor)
  expect(readWallsUnder(model, roof(2.2), 1, frameFor)).toBe(first)
  expect(await ids(first)).toEqual([1, 2, 3, 4])
  // Wall 5 is outside the roof's plan bounds and is never recognized.
  expect(session.recognizeWall).toHaveBeenCalledTimes(4)
  expect(session.recognizeWallDetails).toHaveBeenCalledTimes(4)
  // Any new revision reads again.
  expect(await ids(readWallsUnder(model, roof(2.2), 2, frameFor))).toEqual([1, 2, 3, 4])
  expect(session.recognizeWall).toHaveBeenCalledTimes(8)
})

it('keeps clipped walls under the roof when the eave rises above their trimmed mesh', async () => {
  const { model, top, refresh } = fixture()
  // Clipped to a low roof: the meshes now stop at 2.4, but the walls are still 3 tall.
  for (const id of [1, 2, 3, 4]) top[id] = 2.4
  refresh()
  expect(await ids(readWallsUnder(model, roof(2.9), 1, frameFor))).toEqual([1, 2, 3, 4])
  // Above every untrimmed top (plus the wall-plate tolerance) they no longer carry the roof.
  expect(await ids(readWallsUnder(model, roof(3.5), 2, frameFor))).toEqual([])
})

it('skips walls the library cannot edit and fails the read on session errors', async () => {
  const { model, session } = fixture()
  session.recognizeWall.mockRejectedValueOnce(Object.assign(new IfcInvalidArgumentError('body'), { code: 'unsupported_body' }))
  expect(await readWallsUnder(model, roof(2.2), 1, frameFor)).toMatchObject({ walls: [{ id: 2 }, { id: 3 }, { id: 4 }], skipped: 1 })
  session.recognizeWall.mockRejectedValueOnce(new IfcStaleRevisionError('stale'))
  await expect(readWallsUnder(model, roof(2.2), 2, frameFor)).rejects.toThrow('stale')
  // The failed read is forgotten, so the same revision can be read again.
  await Promise.resolve()
  expect(await readWallsUnder(model, roof(2.2), 2, frameFor)).toMatchObject({ skipped: 0 })
})

it('reads again when the scene catches up at the same revision', async () => {
  const { model, session, refresh } = fixture()
  const first = readWallsUnder(model, roof(2.2), 1, frameFor)
  expect(readWallsUnder(model, roof(2.2), 1, frameFor)).toBe(first)
  await first
  // An undo restores a wall after the inspector read the lagging scene.
  refresh()
  expect(readWallsUnder(model, roof(2.2), 1, frameFor)).not.toBe(first)
  await readWallsUnder(model, roof(2.2), 1, frameFor)
  expect(session.recognizeWall).toHaveBeenCalledTimes(8)
})

it('drops reads of an older scene', async () => {
  const { model, session, refresh } = fixture()
  const other = { ...roof(2.2), roofId: 51n } as IfcRecognizedGableRoof
  const first = readWallsUnder(model, other, 1, frameFor)
  await first
  refresh()
  await readWallsUnder(model, roof(2.2), 1, frameFor)
  // Roof 51's read was for the old scene: it is not kept, so revisiting reads again.
  const calls = session.recognizeWall.mock.calls.length
  expect(readWallsUnder(model, other, 1, frameFor)).not.toBe(first)
  await readWallsUnder(model, other, 1, frameFor)
  expect(session.recognizeWall.mock.calls.length).toBeGreaterThan(calls)
})

it('skips a wall whose details cannot be read', async () => {
  const { model, session } = fixture()
  session.recognizeWallDetails.mockImplementation(async (id: number) => {
    if (id === 3) throw Object.assign(new IfcInvalidArgumentError('connection'), { code: 'invalid_value' })
    return { clipCount: 0 }
  })
  expect(await readWallsUnder(model, roof(2.2), 1, frameFor)).toMatchObject({ walls: [{ id: 1 }, { id: 2 }, { id: 4 }], skipped: 1 })
})

it('keeps the Clip all report for the revision the clip produced', async () => {
  const { model, session } = fixture()
  let revision = 1
  const s = session as typeof session & { clipWallToRoof: ReturnType<typeof vi.fn> }
  s.clipWallToRoof = vi.fn(async ({ wallId }: { wallId: number }) => {
    if (wallId === 4) throw Object.assign(new IfcInvalidArgumentError('low'), { code: 'wall_below_roof' })
    return { revision: BigInt(++revision), id: BigInt(wallId) }
  })
  const op = { model, revision: 1 } as unknown as EditOperation
  expect(await clipToRoof(op, 50n, [1, 2, 3, 4])).toMatchObject({ steps: 3, revision: 4n })
  expect(clipReport(model, 50n, 4)).toMatch(/^Skipped #4: /)
  expect(clipReport(model, 50n, 5)).toBe('')
})
