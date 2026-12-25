import { execFile } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { promisify } from 'node:util'
import { describe, expect, it } from 'vitest'

import {
  createSlopIfc,
  IfcError,
  IfcInvalidArgumentError,
  IfcUnsupportedSchemaError,
  toEditValue,
  type EditValue,
  type EditValueInput,
  type IfcValue,
} from '../src/index.js'
import { restoreWorkerError, serializeWorkerError } from '../src/errors.js'

const runExecFile = promisify(execFile)
const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const encoder = new TextEncoder()

function buildIfcBytes(schema: string, records: readonly (string | Uint8Array)[]): Uint8Array {
  const parts: Uint8Array[] = [
    encoder.encode(
      `ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('${schema}'));\nENDSEC;\nDATA;\n`,
    ),
  ]
  for (const record of records) {
    parts.push(typeof record === 'string' ? encoder.encode(record) : record)
    parts.push(encoder.encode('\n'))
  }
  parts.push(encoder.encode('ENDSEC;\nEND-ISO-10303-21;\n'))
  const total = parts.reduce((sum, part) => sum + part.byteLength, 0)
  const out = new Uint8Array(total)
  let offset = 0
  for (const part of parts) {
    out.set(part, offset)
    offset += part.byteLength
  }
  return out
}

function concatBytes(...chunks: (string | Uint8Array | number[])[]): Uint8Array {
  const encoded = chunks.map(c => (typeof c === 'string' ? encoder.encode(c) : c instanceof Uint8Array ? c : Uint8Array.from(c)))
  const out = new Uint8Array(encoded.reduce((sum, c) => sum + c.byteLength, 0))
  let offset = 0
  for (const c of encoded) {
    out.set(c, offset)
    offset += c.byteLength
  }
  return out
}

describe('#175: byType with includeSubtypes on unknown schemas', () => {
  const records = [
    "#1=IFCSITE('0000000000000000000001',$,'Garden',$,$,$,$,$,.ELEMENT.,$,$,$,$,$);",
    "#2=IFCWALLSTANDARDCASE('0000000000000000000002',$,'Wall',$,$,$,$,$,$);",
  ]

  it('throws an unsupported-schema error on IFC4X3 for subtype queries while exact queries keep working', async () => {
    const runtime = await createSlopIfc({ wasmBinary })

    // Supported schema control (IFC4): exact and subtype queries both succeed.
    const ifc4 = await runtime.open(buildIfcBytes('IFC4', records))
    try {
      const entities = ifc4.getEntities()
      expect(entities.byType('IfcProduct', { includeSubtypes: true }).getCount()).toBe(2)
      expect(entities.byType('IfcProduct').getCount()).toBe(0)
      expect(entities.byType('IfcSite', { includeSubtypes: true }).getCount()).toBe(1)
      expect(entities.byType('IfcSite').getCount()).toBe(1)
      expect(entities.byType('IfcWall', { includeSubtypes: true }).getCount()).toBe(1)
      expect(entities.byType('IfcWall').getCount()).toBe(0)
      expect(entities.byType('IfcWallStandardCase', { includeSubtypes: true }).getCount()).toBe(1)
      expect(entities.byType('IfcWallStandardCase').getCount()).toBe(1)
      expect(entities.byType('IfcNotAType', { includeSubtypes: true }).getCount()).toBe(0)
    } finally {
      ifc4.close()
    }

    // Unknown schema (IFC4X3): every subtype query throws, exact queries succeed.
    const ifc4x3 = await runtime.open(buildIfcBytes('IFC4X3', records))
    try {
      const entities = ifc4x3.getEntities()
      for (const type of ['IfcProduct', 'IfcSite', 'IfcWall', 'IfcWallStandardCase', 'IfcNotAType']) {
        let caught: unknown
        try {
          entities.byType(type, { includeSubtypes: true })
        } catch (error) {
          caught = error
        }
        expect(caught).toBeInstanceOf(IfcUnsupportedSchemaError)
        expect(caught).toBeInstanceOf(IfcInvalidArgumentError)
        expect(caught).toBeInstanceOf(IfcError)
        expect((caught as IfcUnsupportedSchemaError).schema).toBe('IFC4X3')
        expect((caught as Error).message).toMatch(/unsupported IFC schema "IFC4X3".*subtype/i)
      }

      // Exact-type lookups (omitted or includeSubtypes: false) continue to work.
      expect(entities.byType('IfcProduct').getCount()).toBe(0)
      expect(entities.byType('IfcProduct', { includeSubtypes: false }).getCount()).toBe(0)
      expect(entities.byType('IfcSite').getCount()).toBe(1)
      expect(entities.byType('IfcSite', { includeSubtypes: false }).expressIDs()).toEqual(Uint32Array.of(1))
      expect(entities.byType('IfcWall').getCount()).toBe(0)
      expect(entities.byType('IfcWallStandardCase').getCount()).toBe(1)
      expect(entities.byType('IfcWallStandardCase', { includeSubtypes: false }).expressIDs()).toEqual(Uint32Array.of(2))
    } finally {
      ifc4x3.close()
    }
  })

  it('rejects subtype queries on empty unknown-schema files and sanitizes unusual schema names', async () => {
    const runtime = await createSlopIfc({ wasmBinary })

    const empty = await runtime.open(buildIfcBytes('IFC4X2', []))
    try {
      expect(() => empty.getEntities().byType('IfcProduct', { includeSubtypes: true })).toThrow(
        /unsupported IFC schema "IFC4X2"/,
      )
      expect(empty.getEntities().byType('IfcProduct').getCount()).toBe(0)
    } finally {
      empty.close()
    }

    const longSchema = 'X'.repeat(80)
    const longModel = await runtime.open(buildIfcBytes(longSchema, records))
    try {
      expect(() => longModel.getEntities().byType('IfcSite', { includeSubtypes: true })).toThrow(
        /unsupported IFC schema "X{64}\.\.\."/,
      )
    } finally {
      longModel.close()
    }
  })

  it('allows subtype queries on known schemas that contain opaque extension entities', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(
      buildIfcBytes('IFC4', [
        "#1=IFCWALLSTANDARDCASE('0000000000000000000001',$,'W',$,$,$,$,$,$);",
        "#2=IFCCUSTOMEXTENSION('abc');",
      ]),
    )
    try {
      const entities = model.getEntities()
      expect(entities.byType('IfcWall', { includeSubtypes: true }).getCount()).toBe(1)
      expect(entities.byType('IfcCustomExtension', { includeSubtypes: true }).getCount()).toBe(1)
      expect(entities.byType('IfcCustomExtension').getCount()).toBe(1)
    } finally {
      model.close()
    }
  })

  it('throws IfcUnsupportedSchemaError consistently across prepare, prepareEditedGeometry, and iterGeometry for present and absent types on IFC4X3', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const ifc4x3Bytes = buildIfcBytes('IFC4X3', records)

    for (const entityTypes of [['IfcSite'], ['IfcWallStandardCase'], ['IfcProduct'], ['IfcWall']] as const) {
      // prepare()
      const m1 = await runtime.open(ifc4x3Bytes)
      try {
        let caught: unknown
        try {
          await m1.prepare({ render: { entityTypes: [...entityTypes], includeSubtypes: true } })
        } catch (error) {
          caught = error
        }
        expect(caught).toBeInstanceOf(IfcUnsupportedSchemaError)
        expect((caught as IfcUnsupportedSchemaError).schema).toBe('IFC4X3')
      } finally {
        m1.close()
      }

      // prepareEditedGeometry()
      const m2 = await runtime.open(ifc4x3Bytes)
      try {
        let caught: unknown
        try {
          m2.prepareEditedGeometry({ entityTypes: [...entityTypes], includeSubtypes: true })
        } catch (error) {
          caught = error
        }
        expect(caught).toBeInstanceOf(IfcUnsupportedSchemaError)
        expect((caught as IfcUnsupportedSchemaError).schema).toBe('IFC4X3')
      } finally {
        m2.close()
      }

      // iterGeometry()
      const m3 = await runtime.open(ifc4x3Bytes)
      try {
        let caught: unknown
        try {
          m3.iterGeometry({ entityTypes: [...entityTypes], includeSubtypes: true })
        } catch (error) {
          caught = error
        }
        expect(caught).toBeInstanceOf(IfcUnsupportedSchemaError)
        expect((caught as IfcUnsupportedSchemaError).schema).toBe('IFC4X3')
      } finally {
        m3.close()
      }
    }
  })

  it('preserves IfcUnsupportedSchemaError class and schema across worker error serialization and packaged worker sessions', async () => {
    const original = new IfcUnsupportedSchemaError('IFC4X3', 'unsupported IFC schema "IFC4X3": subtype queries need a supported schema')
    const wire = serializeWorkerError(original)
    const restored = restoreWorkerError({ type: 'error', ...wire })
    expect(restored).toBeInstanceOf(IfcUnsupportedSchemaError)
    expect((restored as IfcUnsupportedSchemaError).schema).toBe('IFC4X3')
    expect(restored.message).toBe(original.message)

    // Verify local session and real packaged Bun worker session both throw IfcUnsupportedSchemaError with schema === 'IFC4X3'.
    const runtime = await createSlopIfc({ wasmBinary })
    const ifc4x3Bytes = buildIfcBytes('IFC4X3', records)
    const localSession = await runtime.openSession(ifc4x3Bytes, { worker: false })
    try {
      let caught: unknown
      try {
        await localSession.findPropertyByName(1n, 'Pset_SiteCommon', 'Reference')
      } catch (error) {
        caught = error
      }
      expect(caught).toBeInstanceOf(IfcUnsupportedSchemaError)
      expect((caught as IfcUnsupportedSchemaError).schema).toBe('IFC4X3')
    } finally {
      localSession.dispose()
    }

    const distUrl = new URL('../dist/index.js', import.meta.url).href
    const workerScript = `
      import { createSlopIfc, IfcUnsupportedSchemaError } from ${JSON.stringify(distUrl)}
      const src = new TextEncoder().encode(${JSON.stringify(new TextDecoder().decode(ifc4x3Bytes))})
      const runtime = await createSlopIfc()
      const session = await runtime.openSession(src, { worker: true })
      try {
        let caught
        try {
          await session.findPropertyByName(1n, 'Pset_SiteCommon', 'Reference')
        } catch (error) {
          caught = error
        }
        if (!(caught instanceof IfcUnsupportedSchemaError)) {
          throw new Error('Expected IfcUnsupportedSchemaError, got ' + caught?.constructor?.name + ': ' + caught?.message)
        }
        if (caught.schema !== 'IFC4X3') {
          throw new Error('Expected schema IFC4X3, got ' + String(caught.schema))
        }
      } finally {
        session.dispose()
      }
    `
    await runExecFile('bun', ['-e', workerScript], { timeout: 30_000 })
  }, 35_000)
})

describe('#149: round-tripping read IfcValue shapes into EditValue APIs', () => {
  it('reproduces and fixes the issue #149 round-trip snippet without casting', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
    try {
      const word = (value: string): EditValue => ({ kind: 'enumeration', value })
      const number = (value: number): EditValue => ({ kind: 'real64', value })
      const int = (value: number): EditValue => ({ kind: 'integer', value: BigInt(value) })
      const pixel = (...rgb: number[]): EditValue => ({ kind: 'binary', bytes: Uint8Array.from(rgb), bitLength: 24n })
      const list = (...values: EditValue[]): EditValue => ({ kind: 'list', values })
      const yes: EditValue = { kind: 'boolean', value: true }
      const make = (type: string, attributes: Record<string, EditValue>) => model.edit.createTyped(type, attributes)

      const profile = make('IfcCircleProfileDef', {
        ProfileType: word('AREA'),
        ProfileName: { kind: 'string', value: 'rod' },
        Radius: number(0.5),
      })
      const texture = make('IfcPixelTexture', {
        RepeatS: yes,
        RepeatT: yes,
        Width: int(1),
        Height: int(2),
        ColourComponents: int(3),
        Pixel: list(pixel(200, 160, 110), pixel(190, 150, 100)),
      })
      const index = { ProfileType: 0, ProfileName: 1, Radius: 3, RepeatS: 0, Width: 5, Pixel: 8 } as const

      for (const [id, attribute] of [
        [profile, 'ProfileName'],
        [texture, 'Width'],
        [profile, 'ProfileType'],
        [profile, 'Radius'],
        [texture, 'RepeatS'],
        [texture, 'Pixel'],
      ] as const) {
        const value: IfcValue = model.getEntities().get(id)!.get(attribute)
        model.edit.transaction(tx => {
          tx.stageAttributes([{ expressID: id, attribute: index[attribute], value }])
        })
        expect(model.getEntities().get(id)!.get(attribute)).toEqual(value)
      }
    } finally {
      model.close()
    }
  })

  it('round-trips every IfcValue kind through stageAttributes, commit, createTyped, setAttribute, setProperty, and addPropertySet', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
    try {
      const { spatial } = model.edit.bootstrap({
        projectName: 'P',
        spatial: { site: 'Site', building: 'B', storey: 'L1' },
      })

      const origin = model.edit.createTyped('IfcCartesianPoint', {
        Coordinates: { kind: 'list', values: [1.25, -2.5, 3.75].map(value => ({ kind: 'real', value })) },
      })
      const siUnit = model.edit.createTyped('IfcSIUnit', {
        UnitType: { kind: 'enum', value: 'LENGTHUNIT' },
        Name: { kind: 'enum', value: 'METRE' },
      })
      const wall = model.edit.createTyped('IfcWall', {
        GlobalId: { kind: 'string', value: '0000000000000000000099' },
        Name: { kind: 'string', value: 'Wall A' },
        PredefinedType: { kind: 'enum', value: 'SOLIDWALL' },
      })
      const texture = model.edit.createTyped('IfcPixelTexture', {
        RepeatS: { kind: 'boolean', value: true },
        RepeatT: { kind: 'boolean', value: false },
        Width: { kind: 'integer', value: 1n },
        Height: { kind: 'integer', value: 1n },
        ColourComponents: { kind: 'integer', value: 3n },
        Pixel: { kind: 'list', values: [{ kind: 'binary', value: Uint8Array.of(0x10, 0x20, 0x30), bitLength: 24 }] },
      })
      const shapeAspect = model.edit.createTyped('IfcShapeAspect', {
        ShapeRepresentations: { kind: 'list', values: [] },
        Name: { kind: 'string', value: 'Aspect' },
        ProductDefinitional: { kind: 'logical', value: 'unknown' },
      })

      // Add a property set with every scalar wrapper kind (string, integer, real, boolean, logical).
      model.edit.addPropertySet({
        products: [wall],
        name: 'Pset_RoundTrip',
        properties: [
          { name: 'Label', value: { kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value: 'A' } } },
          { name: 'Count', value: { kind: 'typed', name: 'IFCINTEGER', value: { kind: 'integer', value: 7n } } },
          { name: 'Measure', value: { kind: 'typed', name: 'IFCLENGTHMEASURE', value: { kind: 'real64', value: 2.5 } } },
          { name: 'Flag', value: { kind: 'typed', name: 'IFCBOOLEAN', value: { kind: 'boolean', value: true } } },
          { name: 'Tri', value: { kind: 'typed', name: 'IFCLOGICAL', value: { kind: 'logical', value: 'unknown' } } },
        ],
      })

      // Copy an IfcSIUnit using positional read tuple (derived, enum, omitted, enum).
      const unitEntity = model.getEntities().get(siUnit)!
      const unitAttrs = Array.from({ length: unitEntity.getAttributeCount() }, (_, i) => unitEntity.get(i))
      expect(unitAttrs.map(v => v.kind)).toEqual(['derived', 'enum', 'omitted', 'enum'])
      const unitCopy = model.edit.createTyped('IfcSIUnit', unitAttrs)
      expect(model.getEntities().get(unitCopy)!.get('Name')).toEqual({ kind: 'enum', value: 'METRE' })

      // Copy an IfcAxis2Placement3D referencing origin (read `ref` includes `entityIndex`).
      const axis = model.edit.createTyped('IfcAxis2Placement3D', {
        Location: { kind: 'ref', expressID: origin },
      })
      const readRef = model.getEntities().get(axis)!.get('Location')
      expect(readRef.kind).toBe('ref')
      const axisCopy = model.edit.createTyped('IfcAxis2Placement3D', { Location: readRef })
      expect(model.getEntities().get(axisCopy)!.getRef('Location')?.getExpressID()).toBe(origin)

      // Copy IfcCartesianPoint coordinates (list of `real`).
      const coords = model.getEntities().get(origin)!.get('Coordinates')
      const pointCopy = model.edit.createTyped('IfcCartesianPoint', { Coordinates: coords })
      expect(model.getEntities().get(pointCopy)!.get('Coordinates')).toEqual(coords)

      // Copy IfcPixelTexture via positional read attributes (boolean as enum T/F, integer, list of binary).
      const texEntity = model.getEntities().get(texture)!
      const expectedPixel = texEntity.get('Pixel')
      const texAttrs = Array.from({ length: texEntity.getAttributeCount() }, (_, i) => texEntity.get(i))
      const texCopy = model.edit.createTyped('IfcPixelTexture', texAttrs)
      expect(model.getEntities().get(texCopy)!.get('Pixel')).toEqual(expectedPixel)
      expect(model.getEntities().get(texCopy)!.get('RepeatS')).toEqual({ kind: 'enum', value: 'T' })
      expect(model.getEntities().get(texCopy)!.get('RepeatT')).toEqual({ kind: 'enum', value: 'F' })

      // Copy IfcShapeAspect logical (.U. read as enum 'U') via createTyped & commit.
      const logicalRead = model.getEntities().get(shapeAspect)!.get('ProductDefinitional')
      expect(logicalRead).toEqual({ kind: 'enum', value: 'U' })
      model.edit.commit([{ expressID: shapeAspect, attribute: 3, value: logicalRead }])
      expect(model.getEntities().get(shapeAspect)!.get('ProductDefinitional')).toEqual({ kind: 'enum', value: 'U' })

      // Named `setAttribute` with read `enum` (PredefinedType), `real` (Elevation), `string` (Name).
      const wallPredefined = model.getEntities().get(wall)!.get('PredefinedType')
      model.edit.setAttribute(wall, 'PredefinedType', wallPredefined)
      const storeyElev = model.getEntities().get(spatial!.storey)!.get('Elevation')
      expect(storeyElev.kind).toBe('real')
      model.edit.setAttribute(spatial!.storey, 'Elevation', storeyElev)

      // Named `setProperty`, `setPropertyValue`, and `addPropertySet` with read `typed` `IfcValue`s.
      const propsToCopy: { name: string; value: IfcValue }[] = []
      for (const propName of ['Label', 'Count', 'Measure', 'Flag', 'Tri'] as const) {
        const route = model.findPropertyByName(wall, 'Pset_RoundTrip', propName)!
        const readNominal = model.getEntities().get(route.property)!.get('NominalValue')
        expect(readNominal.kind).toBe('typed')
        model.edit.setProperty(wall, 'Pset_RoundTrip', propName, readNominal)
        // Also pass unwrapped read child (e.g. `real`, `enum: 'T'`, `enum: 'U'`) to `setProperty`.
        if (readNominal.kind === 'typed') {
          model.edit.setProperty(wall, 'Pset_RoundTrip', propName, readNominal.values[0]!)
        }
        model.edit.setPropertyValue({
          products: [wall],
          propertySet: route.propertySet,
          property: route.property,
          value: readNominal,
        })
        propsToCopy.push({ name: propName, value: readNominal })
      }
      model.edit.addPropertySet({
        products: [wall],
        name: 'Pset_Copied',
        properties: propsToCopy,
      })
      for (const { name, value } of propsToCopy) {
        const copied = model.findPropertyByName(wall, 'Pset_Copied', name)!
        expect(model.getEntities().get(copied.property)!.get('NominalValue')).toEqual(value)
      }
    } finally {
      model.close()
    }
  })

  it('normalizes via toEditValue and still rejects invalid inputs', () => {
    const srcBytes = Uint8Array.of(0xa0)
    const canonicalBinary = toEditValue({ kind: 'binary', value: srcBytes, bitLength: 4 })
    srcBytes[0] = 0
    expect(canonicalBinary).toEqual({ kind: 'binary', bytes: Uint8Array.of(0xa0), bitLength: 4n })
    expect(toEditValue({ kind: 'real', value: 1.5 })).toEqual({ kind: 'real64', value: 1.5 })
    expect(toEditValue({ kind: 'enum', value: 'AREA' })).toEqual({ kind: 'enumeration', value: 'AREA' })
    expect(toEditValue({ kind: 'typed', typeName: 'IFCBOOLEAN', values: [{ kind: 'enum', value: 'T' }] })).toEqual({
      kind: 'typed',
      name: 'IFCBOOLEAN',
      value: { kind: 'boolean', value: true },
    })
    expect(toEditValue({ kind: 'typed', typeName: 'IFCLOGICAL', values: [{ kind: 'enum', value: 'U' }] })).toEqual({
      kind: 'typed',
      name: 'IFCLOGICAL',
      value: { kind: 'logical', value: 'unknown' },
    })
    expect(toEditValue({ kind: 'typed', typeName: 'IFCLENGTHMEASURE', values: [{ kind: 'real', value: 3.25 }] })).toEqual({
      kind: 'typed',
      name: 'IFCLENGTHMEASURE',
      value: { kind: 'real64', value: 3.25 },
    })
    expect(() => toEditValue({ kind: 'typed', typeName: 'IFCLABEL', values: [] })).toThrow(IfcInvalidArgumentError)
    expect(() => toEditValue({ kind: 'binary', value: Uint8Array.of(1), bitLength: -1 })).toThrow(IfcInvalidArgumentError)
    expect(() => toEditValue({ kind: 'binary', value: Uint8Array.of(1), bitLength: 1.5 })).toThrow(IfcInvalidArgumentError)

    // Hybrid or malformed typed shapes must never crash with a native TypeError.
    const hybrid = {
      kind: 'typed',
      name: 'IFCLABEL',
      typeName: 'IFCLABEL',
      values: [{ kind: 'string', value: 'A' }],
    } as unknown as EditValueInput
    expect(toEditValue(hybrid)).toEqual({
      kind: 'typed',
      name: 'IFCLABEL',
      value: { kind: 'string', value: 'A' },
    })
    expect(() => toEditValue({ kind: 'typed', name: 'IFCLABEL' } as unknown as EditValueInput)).toThrow(IfcInvalidArgumentError)
    expect(() => toEditValue({ kind: 'typed', name: 'IFCLABEL', value: null } as unknown as EditValueInput)).toThrow(IfcInvalidArgumentError)
    expect(() => toEditValue({ kind: 'typed', typeName: 'IFCLABEL', values: [null] } as unknown as EditValueInput)).toThrow(IfcInvalidArgumentError)
  })

  it('accepts read IfcValue shapes through IfcModelSession setAttribute, setAttributes, setProperty, and commit', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
    let bytes: Uint8Array
    try {
      const { spatial } = model.edit.bootstrap({
        projectName: 'P',
        spatial: { site: 'Site', building: 'B', storey: 'L1' },
      })
      const wall = model.edit.createTyped('IfcWall', {
        GlobalId: { kind: 'string', value: '0000000000000000000088' },
        Name: { kind: 'string', value: 'Wall S' },
        PredefinedType: { kind: 'enumeration', value: 'SOLIDWALL' },
      })
      model.edit.addPropertySet({
        products: [wall],
        name: 'Pset_Session',
        properties: [
          { name: 'LoadBearing', value: { kind: 'typed', name: 'IFCBOOLEAN', value: { kind: 'boolean', value: true } } },
          { name: 'Height', value: { kind: 'typed', name: 'IFCLENGTHMEASURE', value: { kind: 'real64', value: 3.1 } } },
        ],
      })
      bytes = model.edit.save()
      expect(spatial).toBeDefined()
    } finally {
      model.close()
    }

    const reader = await runtime.open(bytes)
    let wallId: bigint
    let storeyId: bigint
    let predefined: IfcValue
    let elev: IfcValue
    let loadBearing: IfcValue
    let height: IfcValue
    try {
      const wall = reader.getEntities().byType('IfcWall').at(0)
      const storey = reader.getEntities().byType('IfcBuildingStorey').at(0)
      wallId = wall.getExpressID()
      storeyId = storey.getExpressID()
      predefined = wall.get('PredefinedType')
      elev = storey.get('Elevation')
      loadBearing = reader.getEntities().get(reader.findPropertyByName(wallId, 'Pset_Session', 'LoadBearing')!.property)!.get('NominalValue')
      height = reader.getEntities().get(reader.findPropertyByName(wallId, 'Pset_Session', 'Height')!.property)!.get('NominalValue')
    } finally {
      reader.close()
    }

    const session = await runtime.openSession(bytes, { worker: false })
    try {
      await session.setAttribute(wallId, 'PredefinedType', predefined)
      await session.setAttributes([{ expressID: storeyId, name: 'Elevation', value: elev }])
      await session.setProperty(wallId, 'Pset_Session', 'LoadBearing', loadBearing)
      await session.setProperty(wallId, 'Pset_Session', 'Height', height)
      await session.commit([{ expressID: storeyId, attribute: 9, value: elev }])
    } finally {
      session.dispose()
    }
  })
})

describe('#176: non-UTF-8 raw bytes detection, access, lossy round-trip guard, and untouched byte preservation', () => {
  const latin1WallRecord = concatBytes(
    "#1=IFCWALL('0000000000000000000001',$,'S",
    [0xfc],
    "dwand',$,$,$,$,$,$);",
  )
  const normalWallRecord = "#2=IFCWALL('0000000000000000000002',$,'Nordwand',$,$,$,$,$,$);"
  const latin1PropRecord = concatBytes(
    "#3=IFCPROPERTYSINGLEVALUE('Zone',$,IFCLABEL('S",
    [0xfc],
    "d'),$);",
  )
  const latin1PsetRecord = "#4=IFCPROPERTYSET('0000000000000000000004',$,'Pset_Test',$,(#3));"
  const latin1RelRecord = "#5=IFCRELDEFINESBYPROPERTIES('0000000000000000000005',$,$,$,(#1),#4);"
  const escapedLatin1Wall = concatBytes(
    "#6=IFCWALL('0000000000000000000006',$,'S",
    [0xfc],
    "dwand''s',$,$,$,$,$,$);",
  )
  const truncatedUtf8Wall = concatBytes(
    "#7=IFCWALL('0000000000000000000007',$,'Bad",
    [0xe2, 0x82],
    "',$,$,$,$,$,$);",
  )
  const intentionalStepFffdWall = "#8=IFCWALL('0000000000000000000008',$,'S\\X2\\FFFD\\X0\\dwand',$,$,$,$,$,$);"
  const intentionalUtf8FffdWall = concatBytes(
    "#9=IFCWALL('0000000000000000000009',$,'S",
    [0xef, 0xbf, 0xbd],
    "dwand',$,$,$,$,$,$);",
  )
  const validUtf8Wall = concatBytes(
    "#10=IFCWALL('0000000000000000000010',$,'S",
    [0xc3, 0xbc],
    "dwand',$,$,$,$,$,$);",
  )
  // >16 children forces the streaming `entityValueTokens` path.
  const longListProp = concatBytes(
    "#11=IFCPROPERTYLISTVALUE('Many',$,(",
    Array.from({ length: 18 }, (_, i) => `IFCLABEL('Item${i}')`).join(','),
    ",IFCLABEL('S",
    [0xfc],
    "d')),$);",
  )

  const fixture = buildIfcBytes('IFC4', [
    latin1WallRecord,
    normalWallRecord,
    latin1PropRecord,
    latin1PsetRecord,
    latin1RelRecord,
    escapedLatin1Wall,
    truncatedUtf8Wall,
    intentionalStepFffdWall,
    intentionalUtf8FffdWall,
    validUtf8Wall,
    longListProp,
  ])

  it('flags non-UTF-8 strings with invalidUtf8 and rawBytes while leaving valid UTF-8 and intentional U+FFFD clean', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(fixture)
    try {
      const entities = model.getEntities()

      // Latin-1 0xFC ('Südwand'): detected and recoverable via rawBytes.
      const name1 = entities.get(1n)!.get('Name')
      expect(name1).toEqual({
        kind: 'string',
        value: 'S\uFFFDdwand',
        invalidUtf8: true,
        rawBytes: Uint8Array.of(0x53, 0xfc, 0x64, 0x77, 0x61, 0x6e, 0x64),
      })
      if (name1.kind !== 'string' || !name1.invalidUtf8 || !name1.rawBytes) throw new Error('expected invalidUtf8')
      expect(new TextDecoder('windows-1252').decode(name1.rawBytes)).toBe('Südwand')

      // Nested inside a typed wrapper (IFCLABEL('S<0xFC>d')).
      const prop3 = entities.get(3n)!.get('NominalValue')
      expect(prop3).toEqual({
        kind: 'typed',
        typeName: 'IFCLABEL',
        values: [
          {
            kind: 'string',
            value: 'S\uFFFDd',
            invalidUtf8: true,
            rawBytes: Uint8Array.of(0x53, 0xfc, 0x64),
          },
        ],
      })

      // Escaped STEP string (doubled apostrophe) combined with raw Latin-1 0xFC.
      const name6 = entities.get(6n)!.get('Name')
      expect(name6).toEqual({
        kind: 'string',
        value: "S\uFFFDdwand's",
        invalidUtf8: true,
        rawBytes: Uint8Array.of(0x53, 0xfc, 0x64, 0x77, 0x61, 0x6e, 0x64, 0x27, 0x73),
      })

      // Truncated UTF-8 sequence.
      const name7 = entities.get(7n)!.get('Name')
      expect(name7).toEqual({
        kind: 'string',
        value: 'Bad\uFFFD',
        invalidUtf8: true,
        rawBytes: Uint8Array.of(0x42, 0x61, 0x64, 0xe2, 0x82),
      })

      // Valid ASCII control: no invalidUtf8 or rawBytes properties.
      const name2 = entities.get(2n)!.get('Name')
      expect(name2).toEqual({ kind: 'string', value: 'Nordwand' })
      expect('invalidUtf8' in name2).toBe(false)
      expect('rawBytes' in name2).toBe(false)

      // Valid UTF-8 control ('Südwand' with UTF-8 0xC3 0xBC).
      const name10 = entities.get(10n)!.get('Name')
      expect(name10).toEqual({ kind: 'string', value: 'Südwand' })
      expect('invalidUtf8' in name10).toBe(false)
      expect('rawBytes' in name10).toBe(false)

      // Intentional U+FFFD controls (\X2\FFFD\X0\ and valid UTF-8 0xEF 0xBF 0xBD): NOT invalid UTF-8!
      for (const id of [8n, 9n]) {
        const val = entities.get(id)!.get('Name')
        expect(val).toEqual({ kind: 'string', value: 'S\uFFFDdwand' })
        expect('invalidUtf8' in val).toBe(false)
        expect('rawBytes' in val).toBe(false)
      }

      // Streaming aggregate path (>16 items): flags the non-UTF-8 item and leaves valid items clean.
      const listVal = entities.get(11n)!.get('ListValues')
      expect(listVal.kind).toBe('list')
      if (listVal.kind !== 'list') throw new Error('expected list')
      expect(listVal.values).toHaveLength(19)
      expect(listVal.values[0]).toEqual({ kind: 'typed', typeName: 'IFCLABEL', values: [{ kind: 'string', value: 'Item0' }] })
      expect(listVal.values[18]).toEqual({
        kind: 'typed',
        typeName: 'IFCLABEL',
        values: [{ kind: 'string', value: 'S\uFFFDd', invalidUtf8: true, rawBytes: Uint8Array.of(0x53, 0xfc, 0x64) }],
      })
      expect(() => toEditValue(listVal)).toThrow(/not valid UTF-8/i)
    } finally {
      model.close()
    }
  })

  it('refuses direct lossy round-trip of invalidUtf8 values while allowing decoded text and intentional U+FFFD', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(fixture)
    try {
      const entities = model.getEntities()
      const lossyName = entities.get(1n)!.get('Name')
      const lossyProp = entities.get(3n)!.get('NominalValue')

      // Refused across every edit surface when written back directly.
      expect(() => toEditValue(lossyName)).toThrow(/not valid UTF-8/i)
      expect(() => model.edit.setAttribute(1n, 'Name', lossyName)).toThrow(/not valid UTF-8/i)
      expect(() => model.edit.commit([{ expressID: 1n, attribute: 2, value: lossyName }])).toThrow(/not valid UTF-8/i)
      expect(() =>
        model.edit.transaction(tx => {
          tx.stageAttributes([{ expressID: 1n, attribute: 2, value: lossyName }])
        }),
      ).toThrow(/not valid UTF-8/i)
      expect(() =>
        model.edit.createTyped('IfcMaterial', { Name: lossyName }),
      ).toThrow(/not valid UTF-8/i)
      expect(() => model.edit.setProperty(1n, 'Pset_Test', 'Zone', lossyProp)).toThrow(/not valid UTF-8/i)
      expect(model.edit.getRevision()).toBe(0n)

      // Intentional U+FFFD values from valid UTF-8 / \X2\FFFD\X0\ round-trip cleanly.
      const validFffd = entities.get(8n)!.get('Name')
      model.edit.setAttribute(8n, 'Name', validFffd)
      expect(model.getEntities().get(8n)!.get('Name')).toEqual({ kind: 'string', value: 'S\uFFFDdwand' })

      // Decoding rawBytes with windows-1252 and writing back preserves ü cleanly.
      if (lossyName.kind !== 'string' || !lossyName.rawBytes) throw new Error('expected rawBytes')
      const decoded = new TextDecoder('windows-1252').decode(lossyName.rawBytes)
      model.edit.setAttribute(1n, 'Name', `${decoded}, neu`)
      const savedText = new TextDecoder('latin1').decode(model.edit.save())
      const line1 = savedText.split('\n').find(line => line.startsWith('#1='))
      expect(line1).toContain("'S\\X2\\00FC\\X0\\dwand, neu'")
      expect(line1).not.toContain('FFFD')
    } finally {
      model.close()
    }
  })

  it('preserves untouched non-UTF-8 records byte-for-byte on save', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(fixture)
    try {
      // Edit only wall #2; wall #1 with raw 0xFC is untouched.
      model.edit.setAttribute(2n, 'Name', 'Nordwand, neu')
      const saved = model.edit.save()
      const savedLatin1 = new TextDecoder('latin1').decode(saved)
      const line1 = savedLatin1.split('\n').find(line => line.startsWith('#1='))
      const line2 = savedLatin1.split('\n').find(line => line.startsWith('#2='))
      expect(line2).toContain("'Nordwand, neu'")
      // #1 must keep raw byte 0xFC verbatim (not converted to \X2\FFFD\X0\).
      expect(line1).toBe("#1=IFCWALL('0000000000000000000001',$,'S\u00fcdwand',$,$,$,$,$,$);")
    } finally {
      model.close()
    }
  })

  it('preserves invalidUtf8 and rawBytes through local and worker session inspectEdit and refuses lossy write-back', async () => {
    const runtime = await createSlopIfc({ wasmBinary })

    // Local session (`worker: false`)
    const localSession = await runtime.openSession(fixture, { worker: false })
    try {
      await localSession.prepareSnapshot({ render: false })
      await localSession.enterEditing()
      const inspected = await localSession.inspectEdit(1)
      const zone = inspected.properties.find(p => p.name === 'Zone')
      expect(zone?.value).toEqual({
        kind: 'typed',
        name: 'IFCLABEL',
        value: {
          kind: 'string',
          value: 'S\uFFFDd',
          invalidUtf8: true,
          rawBytes: Uint8Array.of(0x53, 0xfc, 0x64),
        },
      })
      const nameIdentity = inspected.identity.find(field => field.name === 'Name')
      expect(nameIdentity).toMatchObject({
        name: 'Name',
        value: 'S\uFFFDdwand',
        invalidUtf8: true,
        rawBytes: Uint8Array.of(0x53, 0xfc, 0x64, 0x77, 0x61, 0x6e, 0x64),
      })
      await expect(localSession.setProperty(1, 'Pset_Test', 'Zone', zone!.value)).rejects.toThrow(/not valid UTF-8/i)
      expect(await localSession.getRevision()).toBe(0n)
    } finally {
      localSession.dispose()
    }

    // Real packaged worker session (`worker: true`) under Bun
    const distUrl = new URL('../dist/index.js', import.meta.url).href
    const fixtureArray = Array.from(fixture)
    const workerScript = `
      import { createSlopIfc } from ${JSON.stringify(distUrl)}
      const src = Uint8Array.from(${JSON.stringify(fixtureArray)})
      const runtime = await createSlopIfc()
      const session = await runtime.openSession(src, { worker: true })
      try {
        await session.prepareSnapshot({ render: false })
        await session.enterEditing()
        const inspected = await session.inspectEdit(1)
        const zone = inspected.properties.find(p => p.name === 'Zone')
        const inner = zone?.value?.kind === 'typed' ? zone.value.value : undefined
        if (inner?.kind !== 'string' || inner.invalidUtf8 !== true) {
          throw new Error('Expected invalidUtf8: true on worker inspectEdit property value')
        }
        if (!(inner.rawBytes instanceof Uint8Array) || inner.rawBytes.length !== 3 || inner.rawBytes[1] !== 0xfc) {
          throw new Error('Expected rawBytes [0x53, 0xfc, 0x64] on worker inspectEdit property value')
        }
        let refused = false
        try {
          await session.setProperty(1, 'Pset_Test', 'Zone', zone.value)
        } catch (error) {
          refused = /not valid UTF-8/i.test(error?.message ?? '')
        }
        if (!refused) throw new Error('Expected worker session.setProperty to refuse invalidUtf8 value')
        if ((await session.getRevision()) !== 0n) throw new Error('Expected revision to remain 0n')
      } finally {
        session.dispose()
      }
    `
    await runExecFile('bun', ['-e', workerScript], { timeout: 30_000 })
  }, 35_000)
})
