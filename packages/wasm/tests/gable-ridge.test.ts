import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { bimEditor } from '../src/core/bim-authoring.js'
import { createSlopIfc, IfcStaleRevisionError, type IfcRecognizedGableRoof } from '../src/index.js'

const source = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
const bytes = (text: string) => new TextEncoder().encode(text)
const metres = source.replace('.MILLI.', '$')
const input = {
  storeyId: 17, name: 'Roof', ridgeStart: [1, 2], ridgeEnd: [6, 2],
  span: 8, eaveZ: 0.5, thickness: 0.2, pitchRadians: Math.atan(0.75),
} as const

it.each([1, 1000])('reports the horizontal upper ridge at %i units per metre', async units => {
  const model = await (await runtime).open(bytes(units === 1 ? metres : source))
  const edit = model.edit
  try {
    const storeyId = edit.createStorey({ buildingId: 15, name: 'Attic', elevation: 5.6 * units }).id
    const { roofId, slab1Id, slab2Id } = edit.createGableRoof({
      storeyId, name: 'Roof', ridgeStart: [-0.35 * units, 3.5 * units], ridgeEnd: [8.75 * units, 3.5 * units],
      span: 7.8 * units, eaveZ: 0.5 * units, thickness: 0.22 * units, pitchRadians: 40 * Math.PI / 180,
    })
    const check = (mm: number) => {
      const revision = edit.getRevision()
      const [hit] = edit.roofAt({ roofId, points: [[3 * units, 3.5 * units]] })
      for (const id of [roofId, slab1Id, slab2Id]) {
        const roof = edit.recognizeGableRoof(id, { expectedRevision: revision })
        expect(roof).toMatchObject({ roofId, storeyId, revision, slabIds: [slab1Id, slab2Id] })
        expect(roof.ridgeZ! * 1000 / units).toBeCloseTo(mm, 5)
        expect(roof.ridgeZ! / units).toBeCloseTo(hit!.top / units, 5)
      }
      expect(edit.getRevision()).toBe(revision)
    }
    check(9659.678165)
    const expectedRevision = edit.getRevision()
    edit.updateGableRoof({ roofId, pitchRadians: 50 * Math.PI / 180 })
    expect(() => edit.recognizeGableRoof(roofId, { expectedRevision })).toThrow(IfcStaleRevisionError)
    check(11090.098253)
    edit.updateStorey({ storeyId, elevation: 6.6 * units })
    check(12090.098253)
    edit.undo()
    check(11090.098253)
    edit.undo()
    check(9659.678165)
  } finally { model.close() }
  expect(() => edit.recognizeGableRoof(17)).toThrow(/closed/i)
})

const tilted = metres.replace('#12=IFCLOCALPLACEMENT($,#7);', `#12=IFCLOCALPLACEMENT($,#22);
#21=IFCCARTESIANPOINT((0.,0.,1.));
#22=IFCAXIS2PLACEMENT3D(#21,$,$);
#23=IFCCARTESIANPOINT((0.,0.,2.));
#24=IFCAXIS2PLACEMENT3D(#23,$,$);
#25=IFCCARTESIANPOINT((0.,0.,3.));
#26=IFCAXIS2PLACEMENT3D(#25,#27,#28);
#27=IFCDIRECTION((-0.6,0.,0.8));
#28=IFCDIRECTION((0.8,0.,0.6));`)
  .replace('#14=IFCLOCALPLACEMENT(#12,#7)', '#14=IFCLOCALPLACEMENT(#12,#24)')
  .replace('#16=IFCLOCALPLACEMENT(#14,#7)', '#16=IFCLOCALPLACEMENT(#14,#26)')

it.each([false, true])('uses the higher endpoint through all three placements (reversed %s)', async reversed => {
  const model = await (await runtime).open(bytes(tilted))
  try {
    const { roofId, slab1Id, slab2Id } = model.edit.createGableRoof(reversed
      ? { ...input, ridgeStart: input.ridgeEnd, ridgeEnd: input.ridgeStart } : input)
    // Local top 3.75, origin Z 1 + 2 + 3, endpoint Z values 9.6 and 12.6.
    for (const id of [roofId, slab1Id, slab2Id]) {
      expect(model.edit.recognizeGableRoof(id).ridgeZ).toBeCloseTo(12.6, 10)
    }
  } finally { model.close() }
})

it('keeps the original recognition fields when the storey has no aggregation parent', async () => {
  const seed = await (await runtime).open(bytes(metres))
  let saved: string
  let oldShape: IfcRecognizedGableRoof
  try {
    const { roofId } = seed.edit.createGableRoof(input)
    const { ridgeZ, ...fields } = seed.edit.recognizeGableRoof(roofId)
    expect(ridgeZ).toBeCloseTo(3.75)
    oldShape = fields
    saved = new TextDecoder().decode(seed.edit.save()).replace(/^#20=IFCRELAGGREGATES.*$/m, '')
  } finally { seed.close() }
  const model = await (await runtime).open(bytes(saved))
  try {
    expect(() => model.edit.resolveAuthoringContext(17)).toThrowError(expect.objectContaining({ code: 'missing_parent' }))
    expect(model.edit.recognizeGableRoof(oldShape.roofId)).toStrictEqual({ ...oldShape, revision: model.edit.getRevision() })
  } finally { model.close() }
})

it('keeps query 12 unchanged and pins query 1 to its revision without masking unexpected failures', () => {
  for (const failure of [new Error('unexpected'), new IfcStaleRevisionError('stale')]) {
    let calls = 0
    const edit = bimEditor((command, payload, options) => {
      const first = calls++ === 0
      expect(command).toBe(false)
      expect(payload()).toEqual({ kind: 'list', values: [
        { kind: 'integer', value: first ? 12n : 1n }, { kind: 'ref', expressID: first ? 31n : 17n },
      ] })
      if (first) return { revision: 8n, fields: [30n, 17n, [1, 2], [6, 2], 8, 0.5, 0.2, 0.64, [31n, 32n], false] }
      expect(options).toEqual({ expectedRevision: 8n })
      throw failure
    }, () => { throw new Error('unexpected entropy') })
    expect(() => edit.recognizeGableRoof(31)).toThrow(failure)
    expect(calls).toBe(2)
  }
})

it.each(['local', 'worker'])('tracks ridge height in a %s session', mode => {
  execFileSync('bun', [fileURLToPath(new URL('fixtures/gable-ridge.ts', import.meta.url)), mode], { input: tilted, timeout: 30000 })
}, 35000)
