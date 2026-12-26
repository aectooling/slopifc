import { readFileSync } from 'node:fs'
import { describe, expect, test } from 'vitest'
import { createSlopIfc, IfcError, IfcProfileKind, IfcSweepKind } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

function plateColumns(holes: number) {
  const width = Math.max(100, holes * 0.4 + 1)
  const totalPts = 4 + holes * 8
  const ringPoints = new Float64Array(totalPts * 2)
  const ringOffsets = new BigUint64Array(holes + 2)
  ringPoints.set([0, 0, width, 0, width, 2, 0, 2], 0)
  ringOffsets[0] = 0n
  ringOffsets[1] = 4n
  for (let k = 0; k < holes; k++) {
    const cx = 0.2 + 0.4 * k
    const base = 4 + k * 8
    for (let i = 0; i < 8; i++) {
      const a = (-Math.PI / 4) * i
      ringPoints[(base + i) * 2] = cx + 0.1 * Math.cos(a)
      ringPoints[(base + i) * 2 + 1] = 1 + 0.1 * Math.sin(a)
    }
    ringOffsets[k + 2] = BigInt(base + 8)
  }
  return {
    profileKinds: Uint8Array.of(IfcProfileKind.polyline),
    profileParameters: new Float64Array(4),
    placements: {
      positions: new Float64Array(3),
      axes: Float64Array.of(0, 0, 1),
      refDirections: Float64Array.of(1, 0, 0),
    },
    kinds: Uint8Array.of(IfcSweepKind.extrusion),
    directions: Float64Array.of(0, 0, 1),
    depthsOrAngles: Float64Array.of(0.1),
    ringPoints,
    ringOffsets,
    profileRingOffsets: BigUint64Array.of(0n, BigInt(holes + 1)),
  }
}

describe('wave 8 authoring diagnostics and voided outline limits (#279, #257)', () => {
  test('addSweptSolids accepts 500 holes and reports exact corner count and limit when over 16,384 (#279)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
    try {
      model.edit.bootstrap({ projectName: 'PerfPlate' })
      const ok177 = model.edit.addSweptSolids(plateColumns(177))
      expect(ok177.solidIDs).toHaveLength(1)
      const ok500 = model.edit.addSweptSolids(plateColumns(500))
      expect(ok500.solidIDs).toHaveLength(1)

      let caught: unknown
      try {
        model.edit.addSweptSolids(plateColumns(2048)) // 4 + 2048 * 8 = 16388 corners
      } catch (err) {
        caught = err
      }
      expect(caught).toBeInstanceOf(IfcError)
      const err = caught as IfcError
      expect(err.code).toBe('invalid_profile')
      expect(err.column).toBe('ringPoints')
      expect(err.requestIndex).toBe(0)
      expect(err.message).toContain('16388 corners, at most 16384 in an outline with holes')
    } finally {
      model.close()
    }
  })

  test('addProducts reports exact columns and offending enum values in IFC4 (#257)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
    try {
      const { bodyContext, spatial } = model.edit.bootstrap({
        projectName: 'P',
        spatial: { site: 'S', building: 'B', storey: 'G' },
      })
      const { solidIDs: [solid] } = model.edit.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.rectangle),
        profileParameters: Float64Array.of(0.9, 0.1, 0, 0),
        placements: { positions: new Float64Array(3) },
        kinds: Uint8Array.of(IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1),
        depthsOrAngles: Float64Array.of(2.0),
      })
      const base = {
        typeNames: ['IfcDoor'],
        containers: BigUint64Array.of(spatial!.storey),
        bodyContext,
        placements: { positions: new Float64Array(3) },
        items: BigUint64Array.of(solid!),
        itemOffsets: BigUint64Array.of(0n, 1n),
      }

      // Overlong tag names column `tags`, not `attributes`.
      let tagErr: IfcError | undefined
      try {
        model.edit.addProducts({ ...base, tags: ['x'.repeat(300)] })
      } catch (e) { tagErr = e as IfcError }
      expect(tagErr?.code).toBe('string_too_long')
      expect(tagErr?.column).toBe('tags')
      expect(tagErr?.requestIndex).toBe(0)
      expect(tagErr?.message).toContain('tags')
      expect(tagErr?.message).not.toContain('attributes')

      // Invalid enum value names `predefinedTypes`, `IFCDOOR`, and `DOR`.
      let enumErr: IfcError | undefined
      try {
        model.edit.addProducts({ ...base, predefinedTypes: ['DOR'] })
      } catch (e) { enumErr = e as IfcError }
      expect(enumErr?.code).toBe('invalid_columns')
      expect(enumErr?.column).toBe('predefinedTypes')
      expect(enumErr?.requestIndex).toBe(0)
      expect(enumErr?.entityType).toBe('IFCDOOR')
      expect(enumErr?.receivedKind).toBe('DOR')
      expect(enumErr?.message).toContain('predefinedTypes')
      expect(enumErr?.message).toContain('IFCDOOR has no DOR')

      // Unsupported attribute column on class names the exact column.
      let attrErr: IfcError | undefined
      try {
        model.edit.addProducts({ ...base, typeNames: ['IfcWall'], overallWidths: [0.9] })
      } catch (e) { attrErr = e as IfcError }
      expect(attrErr?.column).toBe('overallWidths')
      expect(attrErr?.message).toContain('IFCWALL has no OverallWidth')
    } finally {
      model.close()
    }
  })

  test('addProducts supports IFC2X3 OperationType on IfcTransportElement and reports missing required attrs (#257)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.createModel({ schema: 'IFC2X3', timestamp: '2026-01-01T00:00:00Z' })
    try {
      const { bodyContext, spatial, ownerHistory } = model.edit.bootstrap({
        projectName: 'P23',
        spatial: { site: 'S', building: 'B', storey: 'G' },
        owner: {
          person: 'Ada',
          organization: 'Org',
          application: 'App',
          applicationIdentifier: 'app',
          applicationVersion: '1.0',
          timestamp: 1700000000n,
        },
      })
      const { solidIDs: [solid] } = model.edit.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.rectangle),
        profileParameters: Float64Array.of(1.2, 2.0, 0, 0),
        placements: { positions: new Float64Array(3) },
        kinds: Uint8Array.of(IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1),
        depthsOrAngles: Float64Array.of(3.0),
      })
      const base = {
        containers: BigUint64Array.of(spatial!.storey),
        bodyContext,
        ownerHistory: ownerHistory!,
        placements: { positions: new Float64Array(3) },
        items: BigUint64Array.of(solid!),
        itemOffsets: BigUint64Array.of(0n, 1n),
      }

      // IfcTendon and IfcReinforcingBar report missing IFC2X3 required attributes under `typeNames`, not `attributes`.
      for (const typeName of ['IfcTendon', 'IfcReinforcingBar']) {
        let reqErr: IfcError | undefined
        try {
          model.edit.addProducts({ ...base, typeNames: [typeName] })
        } catch (e) { reqErr = e as IfcError }
        expect(reqErr?.code).toBe('wrong_entity_type')
        expect(reqErr?.column).toBe('typeNames')
        expect(reqErr?.message).toContain('NominalDiameter')
        expect(reqErr?.message).toContain('CrossSectionArea')
        expect(reqErr?.message).not.toContain('(row 0, attributes)')
      }

      // Invalid OperationType on IfcTransportElement reports predefinedTypes + offending value.
      let badOp: IfcError | undefined
      try {
        model.edit.addProducts({ ...base, typeNames: ['IfcTransportElement'], predefinedTypes: ['TELEPORTER'] })
      } catch (e) { badOp = e as IfcError }
      expect(badOp?.column).toBe('predefinedTypes')
      expect(badOp?.message).toContain('IFCTRANSPORTELEMENT has no TELEPORTER')

      // Valid IfcTransportElement writes OperationType = .ESCALATOR. / .ELEVATOR.
      const res = model.edit.addProducts({
        typeNames: ['IfcTransportElement', 'IfcTransportElement'],
        predefinedTypes: ['ESCALATOR', 'ELEVATOR'],
        containers: BigUint64Array.of(spatial!.storey, spatial!.storey),
        bodyContext,
        ownerHistory: ownerHistory!,
        placements: { positions: Float64Array.of(0, 0, 0, 3, 0, 0) },
        items: BigUint64Array.of(solid!, solid!),
        itemOffsets: BigUint64Array.of(0n, 1n, 2n),
      })
      expect(res.productIDs).toHaveLength(2)
      const entities = model.getEntities()
      expect(entities.get(res.productIDs[0]!)?.get('OperationType')).toEqual({ kind: 'enum', value: 'ESCALATOR' })
      expect(entities.get(res.productIDs[1]!)?.get('OperationType')).toEqual({ kind: 'enum', value: 'ELEVATOR' })
    } finally {
      model.close()
    }
  })
})
