import { readFileSync } from 'node:fs'
import { expect, test } from 'vitest'
import { createSlopIfc, IfcProfileKind, IfcSweepKind } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

test('addSweptSolids turns a disc and a hollow DN40 elbow in one batch (#229)', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel({ schema: 'IFC4' })
  try {
    model.edit.bootstrap({ projectName: 'Revolutions' })
    const columns = {
      profileKinds: Uint8Array.of(IfcProfileKind.polyline, IfcProfileKind.circleHollow),
      profileParameters: Float64Array.of(0, 0, 0, 0, 0.02415, 0.002, 0, 0),
      placements: { positions: new Float64Array(6) },
      kinds: Uint8Array.of(IfcSweepKind.revolution, IfcSweepKind.revolution),
      directions: Float64Array.of(0, 1, 0, 0, 1, 0),
      axisOrigins: Float64Array.of(0, 0, 0, -0.07245, 0, 0),
      depthsOrAngles: Float64Array.of(2 * Math.PI, Math.PI / 2),
      ringPoints: Float64Array.of(0, 0, 0.02, 0, 0.02, 0.02, 0, 0.02),
      ringOffsets: BigUint64Array.of(0n, 4n),
      profileRingOffsets: BigUint64Array.of(0n, 1n, 1n),
    }
    const { solidIDs } = model.edit.addSweptSolids(columns)
    expect(solidIDs).toHaveLength(2)
    const entities = model.getEntities()
    for (const [i, id] of solidIDs.entries()) {
      const solid = entities.get(id)!
      expect(solid.getTypeName().toUpperCase()).toBe('IFCREVOLVEDAREASOLID')
      expect(solid.getNumber('Angle')).toBeCloseTo(columns.depthsOrAngles[i]!, 12)
    }
    const saved = model.edit.save()
    expect(new TextDecoder().decode(saved)).toContain('IFCCIRCLEHOLLOWPROFILEDEF(')

    // Move the second axis just inside the pipe wall. Neither row should be published.
    columns.axisOrigins[3] = -0.02414
    expect(() => model.edit.addSweptSolids(columns)).toThrowError(expect.objectContaining({
      code: 'revolution_axis_clearance', column: 'axisOrigins', requestIndex: 1,
      message: expect.stringMatching(/crosses the profile interior.*may touch/),
    }))
    expect(() => model.edit.addSweptSolids({
      ...columns,
      directions: Float64Array.of(0, 1, 0, 1, 1, 0),
      axisOrigins: Float64Array.of(0, 0, 0, 1e18, 1e18, 0),
    })).toThrowError(expect.objectContaining({
      code: 'revolution_axis_clearance', column: 'axisOrigins', requestIndex: 1,
      message: expect.stringMatching(/rounding.*uncertain.*axis origin near the profile/),
    }))
    expect(model.edit.save()).toEqual(saved)
  } finally {
    model.close()
  }
})

test('only revolved polylines reject void rings, with advice for hollow sections', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel({ schema: 'IFC4' })
  try {
    model.edit.bootstrap({ projectName: 'Void rings' })
    expect(() => model.edit.addSweptSolids({
      profileKinds: Uint8Array.of(IfcProfileKind.polyline),
      profileParameters: new Float64Array(4),
      placements: { positions: new Float64Array(3) },
      kinds: Uint8Array.of(IfcSweepKind.revolution),
      directions: Float64Array.of(0, 1, 0),
      axisOrigins: new Float64Array(3),
      depthsOrAngles: Float64Array.of(Math.PI),
      ringPoints: Float64Array.of(0, 0, 3, 0, 3, 3, 0, 3, 1, 1, 2, 1, 2, 2, 1, 2),
      ringOffsets: BigUint64Array.of(0n, 4n, 8n),
      profileRingOffsets: BigUint64Array.of(0n, 2n),
    })).toThrowError(expect.objectContaining({
      code: 'invalid_sweep', column: 'profileRingOffsets', ringIndex: 1,
      message: expect.stringMatching(/revolved polyline has extra rings.*circleHollow or rectangleHollow/),
    }))
  } finally {
    model.close()
  }
})
