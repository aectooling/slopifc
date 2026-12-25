import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc, IfcProductKind, IfcProfileKind, IfcSweepKind, type IfcEditTransaction } from '../src/index.js'
import { encodeEditAttributes, encodeEditValue } from '../src/abi/edit-values.js'
import { instantiateSlopIfc } from '../src/core/engine.js'
import { compileSlopIfcModule, planMemoryLayout, readModuleMemoryInfo } from '../src/core/wasm-module.js'

it('preserves byte lengths and little-endian fields across UTF-8 and numeric buffer growth', () => {
  const text = '日'.repeat(40) + '🌍'
  const bytes = encodeEditAttributes([
    { kind: 'string', value: text },
    { kind: 'integer', value: -2n },
    { kind: 'binary', bitLength: 3n, bytes: Uint8Array.of(0xa0) },
  ])
  expect(bytes).toEqual(Uint8Array.of(
    3, 0, 0, 0, 7, 124, 0, 0, 0, ...new TextEncoder().encode(text),
    2, 254, 255, 255, 255, 255, 255, 255, 255,
    8, 3, 0, 0, 0, 0, 0, 0, 0, 160,
  ))
  const list = encodeEditValue({ kind: 'list', values: Array(10000).fill({ kind: 'real64', value: 1 }) })
  expect(list.length).toBe(90005)
  expect(list.slice(-9)).toEqual(Uint8Array.of(4, 0, 0, 0, 0, 0, 0, 240, 63))
})

it('creates a typed entity atomically and leaves the editor usable after a refused tuple', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url)))
  try {
    expect(() => model.edit.createTyped('IfcMaterial', [])).toThrow()
    expect(() => model.edit.createTyped('IfcMissing', [])).toThrow()
    expect(model.edit.getRevision()).toBe(0n)
    const id = model.edit.createTyped('IfcMaterial', [
      { kind: 'string', value: 'Oak' }, { kind: 'omitted' }, { kind: 'omitted' },
    ], { expectedRevision: 0 })
    expect(model.edit.getRevision()).toBe(1n)
    expect(model.getEntities().get(id)?.getString('Name')).toBe('Oak')
    expect(() => model.edit.createTyped('IfcMaterial', [], { expectedRevision: 0 })).toThrow(/revision/i)
    model.edit.undo()
    expect(model.getEntities().get(id)).toBeFalsy()
  } finally {
    model.close()
  }
})

it('stages forward references and indexed changes in one undoable revision', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url)))
  try {
    const name = () => model.getEntities().get(17)?.getString('Name')
    let escaped!: IfcEditTransaction
    const axis = model.edit.transaction(tx => {
      escaped = tx
      const point = tx.reserveIds(1)
      const id = tx.createTyped('IfcAxis2Placement3D', { Location: { kind: 'ref', expressID: point } })
      tx.createTypedAt(point, 'IfcCartesianPoint', {
        Coordinates: { kind: 'list', values: [1, 2, 3].map(value => ({ kind: 'real64', value })) },
      })
      tx.stageAttributes([{ expressID: 17, attribute: 2, value: { kind: 'string', value: 'Updated' } }])
      return id
    }, { expectedRevision: 0 })
    expect(model.edit.getRevision()).toBe(1n)
    expect(model.getEntities().get(axis)?.getRef('Location')?.getTypeName().toUpperCase()).toBe('IFCCARTESIANPOINT')
    expect(name()).toBe('Updated')
    expect(() => escaped.reserveIds(1)).toThrow(/closed/)
    model.edit.undo()
    expect(model.getEntities().get(axis)).toBeFalsy()
    expect(name()).toBe('Ground')
  } finally {
    model.close()
  }
})

it('fills derived slots in named creation without replacing explicit input', async () => {
  const runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
  for (const schema of ['IFC2X3', 'IFC4', 'IFC4X3_ADD2'] as const) {
    const model = await runtime.createModel({ schema })
    try {
      const metre = {
        UnitType: { kind: 'enumeration', value: 'LENGTHUNIT' },
        Name: { kind: 'enumeration', value: 'METRE' },
      } as const
      const id = model.edit.createTyped('IfcSIUnit', metre)
      expect(new TextDecoder().decode(model.edit.save())).toContain(`#${id}=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);`)
      expect(() => model.edit.createTyped('IfcSIUnit', { ...metre, Dimensions: { kind: 'omitted' } })).toThrow(/Dimensions.*derived/)
    } finally {
      model.close()
    }
  }
})

it('aborts the entire transaction on failed staging, exceptions and asynchronous callbacks', async () => {
  const runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
  const model = await runtime.createModel()
  const oak = { Name: { kind: 'string', value: 'Oak' } } as const
  try {
    expect(() => model.edit.transaction(tx => {
      tx.createTyped('IfcMaterial', oak)
      throw new Error('cancelled')
    })).toThrow('cancelled')
    expect(() => model.edit.transaction(tx => {
      tx.createTyped('IfcMaterial', oak)
      expect(() => tx.createTyped('IfcMaterial', { BadName: oak.Name })).toThrow('BadName')
    })).toThrow(/staging failed/)
    expect(() => model.edit.transaction(async tx => {
      tx.createTyped('IfcMaterial', oak)
      await Promise.resolve()
      tx.reserveIds(1)
    })).toThrow(/synchronous/)
    expect(() => model.edit.transaction(() => model.edit.createTyped('IfcMaterial', oak))).toThrow(/in progress/)
    expect(model.edit.getRevision()).toBe(0n)
    expect(model.getEntityCount()).toBe(0)
    expect(model.edit.createTyped('IfcMaterial', oak)).toBeGreaterThan(0n)
  } finally {
    model.close()
  }
})

it('shares staged geometry between bulk builders and typed writes with atomic rollback', async () => {
  const runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
  const model = await runtime.createModel()
  try {
    const globalIds = ['1', '2', '3', '4'].map(digit => digit.padStart(22, '0'))
    expect(() => model.edit.bootstrap({ projectName: 'P', globalIds })).toThrow(/GlobalId/)
    const { project, bodyContext, spatial } = model.edit.bootstrap({ projectName: 'P', spatial: { site: 'S', building: 'B', storey: 'G' }, globalIds })
    expect([project, spatial!.site, spatial!.building, spatial!.storey].map(id => model.getEntities().get(id)!.getString('GlobalId'))).toEqual(globalIds)
    const storeyGuid = '0123456789ABCDEFGHIJKL'
    const wallGuid = '3ZP0icylv9m7gHuBcnOLpr'
    const storeys = [{ name: 'Second', elevation: 3000 }]
    const { storeyIDs, placementIDs } = model.edit.addStoreysWithPlacements(spatial!.building, storeys, { globalIds: [storeyGuid] })
    const storey = model.getEntities().get(storeyIDs[0]!)!
    expect(storey.getString('GlobalId')).toBe(storeyGuid)
    expect(storey.getRef('ObjectPlacement')?.getExpressID()).toBe(placementIDs[0])
    const base = model.edit.getRevision()
    expect(() => model.edit.addStoreys(spatial!.building, storeys, { globalIds: ['bad'] })).toThrow(/GlobalId/)
    const placements = { positions: Float64Array.of(0, 0, 0) }
    expect(() => model.edit.transaction(tx => {
      tx.addStoreys(spatial!.building, [{ name: 'Third', elevation: 6000 }])
      try { tx.addStoreys(spatial!.building, storeys, { globalIds: [storeyGuid] }) } catch { /* staging still fails */ }
    })).toThrow(/staging failed/)
    expect(model.edit.getRevision()).toBe(base)
    expect(model.getEntities().byType('IfcBuildingStorey').getCount()).toBe(2)
    const build = (tx: IfcEditTransaction) => {
      const floor = tx.addStoreysWithPlacements(spatial!.building, [{ name: 'Third', elevation: 6000 }])
      const { solidIDs } = tx.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.rectangle),
        profileParameters: Float64Array.of(4, 0.2, 0, 0), placements,
        kinds: Uint8Array.of(IfcSweepKind.extrusion), directions: Float64Array.of(0, 0, 1),
        depthsOrAngles: Float64Array.of(3),
      })
      const { productIDs, placementIDs } = tx.addProducts({
        kinds: Uint8Array.of(IfcProductKind.wall), placements, bodyContext,
        containers: floor.storeyIDs, items: solidIDs, globalIds: [wallGuid],
        itemOffsets: BigUint64Array.of(0n, 1n),
      })
      tx.stageAttributes([{ expressID: productIDs[0]!, attribute: 2, value: { kind: 'string', value: 'North' } }])
      return { id: productIDs[0]!, placement: placementIDs[0]!, floor }
    }
    expect(() => model.edit.transaction(tx => { build(tx); throw new Error('cancel') })).toThrow('cancel')
    expect(model.edit.getRevision()).toBe(base)
    const { id, placement, floor } = model.edit.transaction(build)
    expect(model.getEntities().get(floor.storeyIDs[0]!)!.getRef('ObjectPlacement')?.getExpressID()).toBe(floor.placementIDs[0])
    expect(model.edit.getRevision()).toBe(base + 1n)
    const wall = model.getEntities().get(id)!
    expect(wall.getString('Name')).toBe('North')
    expect(wall.getString('GlobalId')).toBe(wallGuid)
    expect(wall.getRef('ObjectPlacement')?.getExpressID()).toBe(placement)
    model.edit.undo()
    expect(model.getEntities().get(id)).toBeFalsy()
    expect(model.getEntities().get(floor.storeyIDs[0]!)).toBeFalsy()
  } finally {
    model.close()
  }
})

it('authors named product classes and row attributes while reusing an existing representation map', async () => {
  const runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
  const model = await runtime.createModel()
  try {
    const { bodyContext, spatial } = model.edit.bootstrap({ projectName: 'P', spatial: { site: 'S', building: 'B', storey: 'G' } })
    const placements = { positions: Float64Array.of(0, 0, 0) }
    const { solidIDs } = model.edit.addSweptSolids({
      profileKinds: Uint8Array.of(IfcProfileKind.rectangle),
      profileParameters: Float64Array.of(1, 0.2, 0, 0), placements,
      kinds: Uint8Array.of(IfcSweepKind.extrusion), directions: Float64Array.of(0, 0, 1),
      depthsOrAngles: Float64Array.of(2),
    })
    const first = model.edit.addMappedItems({ bodyContext, items: solidIDs, transforms: placements })
    const second = model.edit.addMappedItems({ bodyContext, representationMap: first.representationMap, transforms: placements })
    expect(second.representationMap).toBe(first.representationMap)
    const columns = {
      typeNames: ['IfcDoor'], tags: ['D01'], objectTypes: ['Shop door'], predefinedTypes: ['DOOR'],
      overallHeights: Float64Array.of(2), overallWidths: [1], placements, bodyContext,
      containers: BigUint64Array.of(spatial!.storey), items: second.mappedItemIDs,
      itemOffsets: BigUint64Array.of(0n, 1n),
    }
    const { productIDs } = model.edit.addProducts(columns)
    const door = model.getEntities().get(productIDs[0]!)!
    expect(door.getTypeName().toUpperCase()).toBe('IFCDOOR')
    expect(door.getString('Tag')).toBe('D01')
    expect(door.getString('ObjectType')).toBe('Shop door')
    expect(door.getNumber('OverallWidth')).toBe(1)
    expect(door.getNumber('OverallHeight')).toBe(2)
    const openings = model.edit.addProducts({
      typeNames: ['IfcOpeningElement', 'IfcOpeningElement'], bodyContext,
      containers: BigUint64Array.of(productIDs[0]!, productIDs[0]!),
      placements: { positions: Float64Array.of(0, 0, 0, 1, 0, 0) },
      items: BigUint64Array.of(first.mappedItemIDs[0]!, second.mappedItemIDs[0]!),
      itemOffsets: BigUint64Array.of(0n, 1n, 2n),
    })
    const voids = [...model.getEntities().byType('IfcRelVoidsElement')]
    expect(voids.map(rel => rel.getRef('RelatedOpeningElement')?.getExpressID())).toEqual([...openings.productIDs])
    const revision = model.edit.getRevision()
    expect(() => model.edit.addProducts({ ...columns, tags: [] })).toThrow()
    expect(() => model.edit.addProducts({ ...columns, typeNames: ['IfcMaterial'] })).toThrow()
    expect(() => model.edit.addProducts({ ...columns, extraRepresentations: [[first.representationMap]] })).toThrow()
    expect(model.edit.getRevision()).toBe(revision)
  } finally {
    model.close()
  }
})

it('stamps description and organization in one undoable header update', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel()
  try {
    const original = model.edit.save()
    const stamp = { timestamp: '2008-04-10T14:00:00', authors: ['Anne'], originatingSystem: 'CAD' }
    model.edit.stampHeader({ ...stamp, description: ['ViewDefinition [ReferenceView_V1.2]'],
      organizations: ['Partners'], preprocessorVersion: '1.2' })
    const result = new TextDecoder().decode(model.edit.save())
    expect(result).toContain("FILE_DESCRIPTION(('ViewDefinition [ReferenceView_V1.2]'),'2;1');")
    expect(result).toContain("('Anne'),('Partners'),'1.2','CAD'")
    const typo = { ...stamp, descripton: ['bad'] }
    expect(() => model.edit.stampHeader(typo)).toThrow(/descripton/)
    model.edit.undo()
    expect(model.edit.save()).toEqual(original)
  } finally {
    model.close()
  }
})

it('reports actionable transaction and bulk-builder error messages and accepts new builder items (#107, #62)', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })

  // #107: bad enum, wrong ref, abstract type, bad arity
  const m23 = await runtime.createModel({ schema: 'IFC2X3', timestamp: '2026-01-01T00:00:00' })
  try {
    expect(() => m23.edit.transaction(tx => tx.createTyped('IfcSIUnit', { UnitType: { kind: 'enumeration', value: 'LENGTHUNIT' }, Name: { kind: 'enumeration', value: 'METER' } }))).toThrow(/IfcSIUnitName has no value METER/)
    expect(() => m23.edit.transaction(tx => {
      const steel = tx.createTyped('IfcMaterial', { Name: { kind: 'string', value: 'Steel' } })
      tx.createTyped('IfcFacetedBrep', { Outer: { kind: 'ref', expressID: steel } })
    })).toThrow(/expected IfcClosedShell, received IFCMATERIAL #\d+/)
    expect(() => m23.edit.transaction(tx => tx.createTyped('IfcProduct', []))).toThrow(/abstract entity type cannot be instantiated/)
    expect(() => m23.edit.transaction(tx => tx.createTyped('IfcCartesianPoint', []))).toThrow(/expected 1 attributes, received 0/)
  } finally {
    m23.close()
  }

  // #107 predefinedTypes + #62 hollow profiles, PolygonalFaceSet, CSG, SurfaceFeature, empty assembly, bad item class
  const m43 = await runtime.createModel({ schema: 'IFC4X3_ADD2', timestamp: '2026-01-01T00:00:00' })
  try {
    const { bodyContext, spatial } = m43.edit.bootstrap({ projectName: 'P', spatial: { site: 'S', building: 'B', storey: 'L' } })
    expect(() => m43.edit.transaction(tx => tx.addProducts({
      typeNames: ['IfcSlab'], predefinedTypes: ['FLOR'], placements: { positions: new Float64Array(3) },
      containers: BigUint64Array.of(spatial!.storey), bodyContext, items: new BigUint64Array(0), itemOffsets: BigUint64Array.of(0n, 0n),
    }))).toThrow(/predefinedTypes.*FLOR/)
    expect(() => m43.edit.transaction(tx => {
      const pt = tx.createTyped('IfcCartesianPoint', { Coordinates: { kind: 'list', values: [0, 0, 0].map(value => ({ kind: 'real64' as const, value })) } })
      tx.addProducts({
        typeNames: ['IfcSlab'], placements: { positions: new Float64Array(3) },
        containers: BigUint64Array.of(spatial!.storey), bodyContext, items: BigUint64Array.of(pt), itemOffsets: BigUint64Array.of(0n, 1n),
      })
    })).toThrow(/IFCCARTESIANPOINT #\d+/)

    const { solidIDs } = m43.edit.addSweptSolids({
      profileKinds: Uint8Array.of(IfcProfileKind.circleHollow, IfcProfileKind.rectangleHollow),
      profileParameters: Float64Array.of(0.2, 0.02, 0, 0, 0.4, 0.3, 0.02, 0),
      placements: { positions: Float64Array.of(0, 0, 0, 1, 0, 0) },
      kinds: Uint8Array.of(IfcSweepKind.extrusion, IfcSweepKind.extrusion),
      directions: Float64Array.of(0, 0, 1, 0, 0, 1),
      depthsOrAngles: Float64Array.of(2, 2),
    })
    expect(solidIDs).toHaveLength(2)
    m43.edit.transaction(tx => {
      const real = (value: number) => ({ kind: 'real64' as const, value })
      const int = (n: number) => ({ kind: 'integer' as const, value: BigInt(n) })
      const ref = (expressID: bigint) => ({ kind: 'ref' as const, expressID })
      const list = (values: any[]) => ({ kind: 'list' as const, values })
      const corners = [[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 0, 1]]
      const faces = [[1, 3, 2], [1, 2, 4], [2, 3, 4], [3, 1, 4]]
      const pts = ref(tx.createTyped('IfcCartesianPointList3D', { CoordList: list(corners.map(p => list(p.map(real)))) }))
      const pfs = tx.createTyped('IfcPolygonalFaceSet', { Coordinates: pts, Faces: list(faces.map(f => ref(tx.createTyped('IfcIndexedPolygonalFace', { CoordIndex: list(f.map(int)) })))) })
      const at = tx.createTyped('IfcCartesianPoint', { Coordinates: list([0, 0, 0].map(real)) })
      const cone = tx.createTyped('IfcRightCircularCone', { Position: ref(tx.createTyped('IfcAxis2Placement3D', { Location: ref(at) })), Height: real(1), BottomRadius: real(1) })
      const base = tx.addProducts({
        typeNames: ['IfcSlab', 'IfcSlab', 'IfcElementAssembly'],
        placements: { positions: new Float64Array(9) },
        containers: BigUint64Array.of(spatial!.storey, spatial!.storey, spatial!.storey),
        bodyContext,
        items: BigUint64Array.of(pfs, cone),
        itemOffsets: BigUint64Array.of(0n, 1n, 2n, 2n),
      })
      // Empty assembly also works with omitted or 0n bodyContext.
      const emptyAsm = tx.addProducts({
        typeNames: ['IfcElementAssembly'],
        placements: { positions: new Float64Array(3) },
        containers: BigUint64Array.of(spatial!.storey),
        bodyContext: 0n,
        items: new BigUint64Array(0),
        itemOffsets: BigUint64Array.of(0n, 0n),
      })
      // Mixed IFC4X3 batch on one element host: IfcPlate (IfcRelAggregates) + IfcSurfaceFeature (IfcRelAdheresToElement),
      // both with auto-generated entropy and explicit 64-byte randomBytes.
      tx.addProducts({
        typeNames: ['IfcPlate', 'IfcSurfaceFeature'],
        placements: { positions: new Float64Array(6) },
        containers: BigUint64Array.of(base.productIDs[2]!, base.productIDs[2]!),
        bodyContext,
        items: BigUint64Array.of(pfs, pfs),
        itemOffsets: BigUint64Array.of(0n, 1n, 2n),
      })
      tx.addProducts({
        typeNames: ['IfcPlate', 'IfcSurfaceFeature'],
        placements: { positions: new Float64Array(6) },
        containers: BigUint64Array.of(emptyAsm.productIDs[0]!, emptyAsm.productIDs[0]!),
        bodyContext,
        items: BigUint64Array.of(pfs, pfs),
        itemOffsets: BigUint64Array.of(0n, 1n, 2n),
        randomBytes: Uint8Array.from({ length: 64 }, (_, i) => i + 1),
      })
    })
    const savedText = new TextDecoder().decode(m43.edit.save())
    expect(savedText).toContain('IFCRELADHERESTOELEMENT(')
    // IFC4X3 forbids spatial containment of IfcSurfaceFeature (IfcFeatureElement.NotContained / AdheresToElement).
    expect(() => m43.edit.transaction(tx => tx.addProducts({
      typeNames: ['IfcSurfaceFeature'],
      placements: { positions: new Float64Array(3) },
      containers: BigUint64Array.of(spatial!.storey),
      items: new BigUint64Array(0),
      itemOffsets: BigUint64Array.of(0n, 0n),
    }))).toThrow(/container/i)
  } finally {
    m43.close()
  }
})

const tightFixture = new TextEncoder().encode([
  'ISO-10303-21;',
  'HEADER;',
  "FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');",
  "FILE_NAME('tight.ifc','2026-01-01T00:00:00',('A'),('O'),'S','S','');",
  "FILE_SCHEMA(('IFC4'));",
  'ENDSEC;',
  'DATA;',
  "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
  "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
  "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
  "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
  'ENDSEC;',
  'END-ISO-10303-21;',
  '',
].join('\n'))

it('reclaims prepared and released reference indexes so affordable WASM edits succeed at 58 pages', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const randomBytes = Uint8Array.from({ length: 32 }, (_, i) => i + 1)
  for (const mode of ['fresh', 'prepared', 'prepared-and-released'] as const) {
    const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages: 58 })
    const model = await runtime.open(tightFixture)
    try {
      if (mode === 'prepared' || mode === 'prepared-and-released') model.edit.prepareReferenceIndex()
      if (mode === 'prepared-and-released') model.edit.releaseReferenceIndex()
      const setId = model.edit.addPropertySet({
        products: [10n],
        name: 'Added',
        properties: [{ name: 'P', value: { kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value: 'v' } } }],
        randomBytes,
      })
      expect(setId).toBe(32n)
      expect(model.edit.getRevision()).toBe(1n)
    } finally {
      model.close()
    }
  }
})

it('preserves explicit scanMode across tight-memory edits, undo, redo, and clearHistory at 60 pages', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages: 60 })
  const model = await runtime.open(tightFixture)
  try {
    model.edit.prepareReferenceIndex()
    model.edit.releaseReferenceIndex()
    expect(model.edit.getReferenceIndexInfo().scanMode).toBe(true)
    expect(model.edit.getReferenceIndexInfo().lazyBuildDeferred).toBe(false)

    const properties = Array.from({ length: 500 }, (_, i) => ({
      name: `P${i}`,
      value: { kind: 'typed' as const, name: 'IFCLABEL', value: { kind: 'string' as const, value: `v${i}` } },
    }))
    const setId = model.edit.addPropertySet({
      products: [10n],
      name: 'Bulk500',
      properties,
      randomBytes: Uint8Array.from({ length: 32 }, (_, i) => i + 17),
    })
    expect(setId).toBeGreaterThan(30n)

    model.edit.undo()
    model.edit.redo()
    model.edit.clearHistory()

    const info = model.edit.getReferenceIndexInfo()
    expect(info.present).toBe(false)
    expect(info.scanMode).toBe(true)
    expect(info.lazyBuildDeferred).toBe(false)
  } finally {
    model.close()
  }
})

it('reclaims prepared reference index during affordable WASM typed commit at 60 and 61 pages', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  for (const maximumMemoryPages of [60, 61]) {
    const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages })
    const model = await runtime.open(tightFixture)
    try {
      model.edit.prepareReferenceIndex()
      expect(model.edit.getReferenceIndexInfo().present).toBe(true)
      const value = 'A'.repeat(50_000)
      model.edit.commit([{ expressID: 10n, attribute: 3, value: { kind: 'string', value } }])
      expect(model.edit.getRevision()).toBe(1n)
      expect(model.getEntities().get(10n)?.getString('Description')).toBe(value)
    } finally {
      model.close()
    }
  }
})

it('reclaims unpublished index pages when eager prepareReferenceIndex fails under cap', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages: 96 })
  const model = await runtime.open(tightFixture)
  try {
    // Cap too small for the 131 KiB index forces prepareReferenceIndex to fail;
    // it must leave zero unpublished index pages or pre-funded pages trapped.
    expect(() => model.edit.prepareReferenceIndex(100_000n)).toThrow(/memory/i)
    expect(model.edit.getReferenceIndexInfo().present).toBe(false)

    // Repeat with an uncapped prepare that fails mid-build under a tight 50-page limit.
    const tightRuntime = await createSlopIfc({ wasmBinary, maximumMemoryPages: 50 })
    const tightModel = await tightRuntime.open(tightFixture)
    try {
      const before = tightModel.getMemoryStats().wasmPagesCurrent
      expect(() => tightModel.edit.prepareReferenceIndex()).toThrow(/memory/i)
      expect(tightModel.edit.getReferenceIndexInfo().present).toBe(false)
      // An affordable edit must still succeed after the failed eager prepare.
      tightModel.edit.commit([{ expressID: 10n, attribute: 2, value: { kind: 'string', value: 'AfterFailedPrepare' } }])
      expect(tightModel.edit.getRevision()).toBe(1n)
      expect(tightModel.getEntities().get(10n)?.getString('Name')).toBe('AfterFailedPrepare')
      expect(tightModel.getMemoryStats().wasmPagesCurrent).toBeGreaterThanOrEqual(before)
    } finally {
      tightModel.close()
    }
  } finally {
    model.close()
  }
})

it('reclaims prepared reference index during multi-attribute typed commits across tight WASM caps', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const longDesc = 'A'.repeat(120_000)
  for (const maximumMemoryPages of [60, 61, 66, 67, 68, 69]) {
    for (const mode of ['fresh', 'prepared', 'prepared-and-released'] as const) {
      const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages })
      const model = await runtime.open(tightFixture)
      try {
        if (mode === 'prepared' || mode === 'prepared-and-released') model.edit.prepareReferenceIndex()
        if (mode === 'prepared-and-released') model.edit.releaseReferenceIndex()
        model.edit.commit([
          { expressID: 10n, attribute: 2, value: { kind: 'string', value: 'A' } },
          { expressID: 10n, attribute: 3, value: { kind: 'string', value: longDesc } },
        ])
        expect(model.edit.getRevision()).toBe(1n)
        expect(model.getEntities().get(10n)?.getString('Name')).toBe('A')
        expect(model.getEntities().get(10n)?.getString('Description')).toBe(longDesc)
      } finally {
        model.close()
      }
    }
  }
})

it('reclaims prepared reference index in slopifc_wasm_edit_bim_exec without leaking Express IDs at tight page cap', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const minPages = planMemoryLayout(readModuleMemoryInfo(await compileSlopIfcModule({ wasmBinary })), undefined, undefined).minimumPages
  const tightCap = minPages + 25
  const bootstrap = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))
  for (const mode of ['fresh', 'prepared', 'prepared-and-released'] as const) {
    const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages: tightCap })
    const model = await runtime.open(bootstrap)
    try {
      if (mode === 'prepared' || mode === 'prepared-and-released') model.edit.prepareReferenceIndex()
      if (mode === 'prepared-and-released') model.edit.releaseReferenceIndex()
      for (let i = 0; i < 36; i += 1) {
        const result = model.edit.createWall({
          storeyId: 17,
          start: [0, 0] as const,
          end: [4000, 0] as const,
          baseZ: 0,
          height: 3000,
          thickness: 200,
          name: `Wall${i}`,
          randomBytes: Uint8Array.from({ length: 64 }, (_, k) => (k % 16 === 0 ? i + 1 : k + 1)),
        })
        expect(result.wallId).toBe(39n + 20n * BigInt(i))
        expect(result.revision).toBe(BigInt(i + 1))
        expect(model.edit.getRevision()).toBe(BigInt(i + 1))
      }
      if (mode === 'prepared') {
        expect(model.edit.getReferenceIndexInfo().present).toBe(false)
      }
    } finally {
      model.close()
    }
  }
})

it('reclaims prepared reference index for composed builders inside edit.transaction at tight page cap', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const minPages = planMemoryLayout(readModuleMemoryInfo(await compileSlopIfcModule({ wasmBinary })), undefined, undefined).minimumPages
  const tightCap = minPages + 25
  const bootstrap = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url))

  const makeStoreys = (count: number) =>
    Array.from({ length: count }, (_, i) => ({ name: `L${i}`, elevation: (i + 1) * 3000 }))

  const makeTriangleMeshes = (count: number) => {
    const positions = new Float64Array(count * 9)
    const indices = new Uint32Array(count * 3)
    const offsets = new Uint32Array(count * 2)
    const closed = new Uint8Array(count)
    for (let i = 0; i < count; i += 1) {
      positions[i * 9 + 0] = i
      positions[i * 9 + 3] = i + 1
      positions[i * 9 + 7] = 1
      indices[i * 3 + 0] = 0
      indices[i * 3 + 1] = 1
      indices[i * 3 + 2] = 2
      offsets[i * 2 + 0] = i * 3
      offsets[i * 2 + 1] = i
    }
    return { positions, indices, offsets, closed }
  }

  const makeSweptSolids = (count: number) => {
    const profileKinds = new Uint8Array(count).fill(IfcProfileKind.rectangle)
    const profileParameters = new Float64Array(count * 4)
    const positions = new Float64Array(count * 3)
    const kinds = new Uint8Array(count).fill(IfcSweepKind.extrusion)
    const directions = new Float64Array(count * 3)
    const depthsOrAngles = new Float64Array(count).fill(3)
    for (let i = 0; i < count; i += 1) {
      profileParameters[i * 4 + 0] = 4
      profileParameters[i * 4 + 1] = 0.2
      directions[i * 3 + 2] = 1
    }
    return { profileKinds, profileParameters, placements: { positions }, kinds, directions, depthsOrAngles }
  }

  const cases: readonly [string, (tx: IfcEditTransaction) => number][] = [
    ['150 storeys', tx => tx.addStoreys(15n, makeStoreys(150)).length],
    ['500 triangle meshes', tx => tx.addTriangleMeshes(makeTriangleMeshes(500)).meshIDs.length],
    ['750 swept solids', tx => tx.addSweptSolids(makeSweptSolids(750)).solidIDs.length],
  ]

  for (const [, run] of cases) {
    for (const mode of ['fresh', 'prepared', 'prepared-and-released'] as const) {
      const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages: tightCap })
      const model = await runtime.open(bootstrap)
      try {
        if (mode === 'prepared' || mode === 'prepared-and-released') model.edit.prepareReferenceIndex()
        if (mode === 'prepared-and-released') model.edit.releaseReferenceIndex()
        const count = model.edit.transaction(tx => run(tx))
        expect(count).toBeGreaterThan(0)
        expect(model.edit.getRevision()).toBe(1n)
        if (mode === 'prepared') {
          expect(model.edit.getReferenceIndexInfo().present).toBe(false)
        }
      } finally {
        model.close()
      }
    }
  }

  // Prior staged edits in the same transaction must be preserved when a
  // subsequent composed builder triggers OOM eviction of the prepared index.
  const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages: tightCap })
  const model = await runtime.open(bootstrap)
  try {
    model.edit.prepareReferenceIndex()
    expect(model.edit.getReferenceIndexInfo().present).toBe(true)
    const ids = model.edit.transaction(tx => {
      tx.stageAttributes([{ expressID: 17n, attribute: 2, value: { kind: 'string', value: 'GroundRenamed' } }])
      return tx.addStoreys(15n, makeStoreys(100))
    })
    expect(ids).toHaveLength(100)
    expect(model.edit.getRevision()).toBe(1n)
    expect(model.getEntities().get(17n)?.getString('Name')).toBe('GroundRenamed')
    expect(model.edit.getReferenceIndexInfo().present).toBe(false)
  } finally {
    model.close()
  }
})

it('keeps checkOccurrenceNames sound across multi-product allocation pressure and model close/reopen', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const productCount = 200
  const lines = [
    'ISO-10303-21;',
    'HEADER;',
    "FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');",
    "FILE_NAME('pset-loop.ifc','2026-01-01T00:00:00',('A'),('O'),'S','S','');",
    "FILE_SCHEMA(('IFC4'));",
    'ENDSEC;',
    'DATA;',
    "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
  ]
  const products: bigint[] = []
  for (let i = 0; i < productCount; i += 1) {
    const wallId = 100 + i
    const psetId = 1000 + i
    const relId = 2000 + i
    const g = (prefix: string) => `${prefix}${String(i).padStart(20, '0')}`
    products.push(BigInt(wallId))
    lines.push(`#${wallId}=IFCWALL('${g('1W')}',$,'W${i}',$,$,$,$,$,$);`)
    lines.push(`#${psetId}=IFCPROPERTYSET('${g('2P')}',$,'Existing_${i}',$,());`)
    lines.push(`#${relId}=IFCRELDEFINESBYPROPERTIES('${g('3R')}',$,$,$,(#${wallId}),#${psetId});`)
  }
  lines.push('ENDSEC;', 'END-ISO-10303-21;', '')
  const doc = new TextEncoder().encode(lines.join('\n'))
  const randomBytes = Uint8Array.from({ length: 32 }, (_, i) => i + 5)

  // Sweep tight page limits relative to static minimumPages where the reference
  // index fits on prepare and addPropertySet hits allocation pressure,
  // evicting cleanly and falling back to the exact scan without trapping.
  const minPages = planMemoryLayout(readModuleMemoryInfo(await compileSlopIfcModule({ wasmBinary })), undefined, undefined).minimumPages
  const dupPayload = 'v'.repeat(240_000)
  const payload = 'v'.repeat(50_000)
  let evictedOnDup = false
  for (const offset of [28, 29, 30, 31, 32]) {
    const maximumMemoryPages = minPages + offset
    const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages })
    const model = await runtime.open(doc)
    try {
      model.edit.prepareReferenceIndex()
      expect(model.edit.getReferenceIndexInfo().present).toBe(true)
      // Duplicate occurrence name on the last product must still be detected
      // accurately even when the index is evicted mid-loop under tight memory.
      expect(() =>
        model.edit.addPropertySet({
          products,
          name: `Existing_${productCount - 1}`,
          properties: [{ name: 'P', value: { kind: 'typed', name: 'IFCTEXT', value: { kind: 'string', value: dupPayload } } }],
          randomBytes,
        }),
      ).toThrow(/a set with this name already exists/i)
      expect(model.edit.getRevision()).toBe(0n)
      const afterDup = model.edit.getReferenceIndexInfo()
      if (!afterDup.present && afterDup.lazyBuildDeferred) {
        evictedOnDup = true
      }

      // Distinct property set across all 200 products must succeed cleanly.
      const setId = model.edit.addPropertySet({
        products,
        name: 'SharedNew',
        properties: [{ name: 'P', value: { kind: 'typed', name: 'IFCTEXT', value: { kind: 'string', value: payload } } }],
        randomBytes,
      })
      expect(setId).toBe(2201n)
      expect(model.edit.getRevision()).toBe(1n)
    } finally {
      model.close()
    }
  }
  expect(evictedOnDup).toBe(true)
})

it('retains prepared reference index across consecutive large description resizes when memory headroom exists', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages: 1024 })
  const model = await runtime.open(tightFixture)
  try {
    model.edit.prepareReferenceIndex()
    expect(model.edit.getReferenceIndexInfo().present).toBe(true)

    const desc50k = 'A'.repeat(50_000)
    model.edit.commit([{ expressID: 10n, attribute: 3, value: { kind: 'string', value: desc50k } }])
    expect(model.edit.getRevision()).toBe(1n)
    expect(model.getEntities().get(10n)?.getString('Description')).toBe(desc50k)
    expect(model.edit.getReferenceIndexInfo()).toMatchObject({
      present: true,
      lazyBuildDeferred: false,
      lazyBuildFallbacks: 0,
    })

    const desc120k = 'B'.repeat(120_000)
    model.edit.commit([{ expressID: 10n, attribute: 3, value: { kind: 'string', value: desc120k } }])
    expect(model.edit.getRevision()).toBe(2n)
    expect(model.getEntities().get(10n)?.getString('Description')).toBe(desc120k)
    expect(model.edit.getReferenceIndexInfo()).toMatchObject({
      present: true,
      lazyBuildDeferred: false,
      lazyBuildFallbacks: 0,
    })
  } finally {
    model.close()
  }
})

it('reclaims and coalesces aborted staging pages for 150k/180k/200k multi-attribute commits under tight caps', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const minPages = planMemoryLayout(readModuleMemoryInfo(await compileSlopIfcModule({ wasmBinary })), undefined, undefined).minimumPages
  const cases: readonly [number, readonly number[], readonly number[]][] = [
    [150_000, [28, 29, 33, 34, 35, 36], [28, 29]],
    [180_000, [28, 29, 34, 35, 36, 37, 38, 39, 40], [28, 29]],
    [200_000, [31, 32, 35, 36, 37, 38, 39, 40, 41], [31, 32]],
  ]
  for (const [len, offsets, evictionOffsets] of cases) {
    const pagesList = offsets.map(o => minPages + o)
    const evictionPages = evictionOffsets.map(o => minPages + o)
    const longDesc = 'A'.repeat(len)
    for (const maximumMemoryPages of pagesList) {
      for (const mode of ['prepared', 'prepared-and-released'] as const) {
        const runtime = await createSlopIfc({ wasmBinary, maximumMemoryPages })
        const model = await runtime.open(tightFixture)
        try {
          model.edit.prepareReferenceIndex()
          if (mode === 'prepared-and-released') model.edit.releaseReferenceIndex()
          model.edit.commit([
            { expressID: 10n, attribute: 2, value: { kind: 'string', value: 'A' } },
            { expressID: 10n, attribute: 3, value: { kind: 'string', value: longDesc } },
          ])
          expect(model.edit.getRevision()).toBe(1n)
          expect(model.getEntities().get(10n)?.getString('Name')).toBe('A')
          expect(model.getEntities().get(10n)?.getString('Description')).toBe(longDesc)
          if (mode === 'prepared') {
            const info = model.edit.getReferenceIndexInfo()
            if (evictionPages.includes(maximumMemoryPages)) {
              expect(info.present).toBe(false)
              expect(info.lazyBuildDeferred).toBe(true)
            } else if (info.present) {
              expect(info.lazyBuildDeferred).toBe(false)
            }
          }
        } finally {
          model.close()
        }
      }
    }
  }
})

it('uninstalls oom_reclaim on slopifc_wasm_close and handles OOM pressure and reopen on the same WASM instance', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const module = await compileSlopIfcModule({ wasmBinary })
  const raw = await instantiateSlopIfc(module, planMemoryLayout(readModuleMemoryInfo(module), undefined, 59))

  // Open first model, prepare index (installs oom_reclaim), then close it.
  const first = raw.open(tightFixture)
  raw.editPrepare(first.handle)
  expect(raw.editIndexInfo(first.handle).present).toBe(true)
  raw.close(first.handle)

  // Trigger OOM allocation pressure on the SAME WASM instance with no active
  // model; uninstalled oom_reclaim must not dereference the closed model.
  expect(() => raw.open(new Uint8Array(64 * 1024 * 64))).toThrow(/out of memory/i)

  // Reopen a second model on the SAME WASM instance, prepare index, and run an
  // edit that triggers OOM eviction of the reopened model's index.
  const second = raw.open(tightFixture)
  try {
    raw.editPrepare(second.handle)
    expect(raw.editIndexInfo(second.handle).present).toBe(true)
    const desc = 'B'.repeat(360_000)
    raw.editBegin(second.handle)
    raw.editSetTyped(second.handle, 10n, 3, { kind: 'string', value: desc })
    const rev = raw.editCommit(second.handle)
    expect(rev).toBe(1n)
    expect(raw.editIndexInfo(second.handle).present).toBe(false)
    const row = raw.entityIndexForExpressID(second.handle, 10n)!
    expect(raw.entityValue(second.handle, row, [3]).text).toBe(desc)
  } finally {
    raw.close(second.handle)
  }
})

it('honors typed scalar wrapper on empty properties in setProperty and accepts plain values in setPropertyValues (#139)', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })
  const source = new TextEncoder().encode([
    'ISO-10303-21;',
    'HEADER;',
    "FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');",
    "FILE_NAME('p139.ifc','2026-01-01T00:00:00',(''),(''),'','','');",
    "FILE_SCHEMA(('IFC4'));",
    'ENDSEC;',
    'DATA;',
    "#10=IFCPUMP('0000000000000000000010',$,'Pump',$,$,$,$,$,$);",
    "#20=IFCPROPERTYSINGLEVALUE('Full',$,IFCIDENTIFIER('A'),$);",
    "#21=IFCPROPERTYSINGLEVALUE('Empty',$,$,$);",
    "#30=IFCPROPERTYSET('0000000000000000000030',$,'Set',$,(#20,#21));",
    "#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',$,$,$,(#10),#30);",
    'ENDSEC;',
    'END-ISO-10303-21;',
    '',
  ].join('\n'))
  const model = await runtime.open(source)
  try {
    // Plain value on empty property still requires explicit valueType.
    expect(() => model.edit.setProperty(10n, 'Set', 'Empty', 'B')).toThrow(/property_type_change|explicit valueType/i)
    // Typed scalar on empty property honors its explicit wrapper type.
    model.edit.setProperty(10n, 'Set', 'Empty', {
      kind: 'typed',
      name: 'IfcIdentifier',
      value: { kind: 'string', value: 'B' },
    })
    const emptyNominal = model.getEntities().get(21n)!.get('NominalValue')
    expect(emptyNominal).toMatchObject({ kind: 'typed', typeName: 'IFCIDENTIFIER' })
    expect(emptyNominal.kind === 'typed' && emptyNominal.values[0]).toMatchObject({ kind: 'string', value: 'B' })

    // Wrong typed wrapper on populated property is still refused without convert: true.
    expect(() => model.edit.setProperty(10n, 'Set', 'Full', {
      kind: 'typed',
      name: 'IfcLabel',
      value: { kind: 'string', value: 'D' },
    })).toThrow(/IFCIDENTIFIER/i)

    // Plain value in setPropertyValues preserves existing wrapper.
    model.edit.setPropertyValues([{
      products: [10n],
      propertySet: 30n,
      property: 20n,
      value: { kind: 'string', value: 'E' },
    }])
    const fullNominal = model.getEntities().get(20n)!.get('NominalValue')
    expect(fullNominal).toMatchObject({ kind: 'typed', typeName: 'IFCIDENTIFIER' })
    expect(fullNominal.kind === 'typed' && fullNominal.values[0]).toMatchObject({ kind: 'string', value: 'E' })
  } finally {
    model.close()
  }
})
