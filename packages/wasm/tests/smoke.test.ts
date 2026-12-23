import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { IfcClosedModelError, IfcError, IfcInvalidStateError, IfcParseError, IfcProductKind, IfcProfileKind, IfcSweepKind, createSlopIfc } from '../src/index.js'
import { createThreeScene } from '../src/three/index.js'

// End-to-end smoke paths through the public API. Core behaviour is tested in Zig.
const wall = readFileSync(new URL('../../../testdata/wall_with_opening.ifc', import.meta.url))
const walls = readFileSync(new URL('../../../src/slopifc/testing/unreadable-values.ifc.txt', import.meta.url), 'latin1')
const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const label = (value: string) => ({ kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value } }) as const

describe('WASM package smoke', () => {
  it('opens a real IFC, reads entities and prepares geometry', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(wall)
    try {
      expect(model.getSchema()).toBe('IFC4')
      const entities = model.getEntities()
      expect(entities.get(20)?.getString('Name')).toBe('Wall')
      expect([...entities.byType('IfcOpeningElement')].map(entity => entity.getExpressID())).toEqual([50n])

      const prepared = await model.prepare()
      const render = prepared.renderData!
      expect(render.instances.count).toBe(1)
      expect(render.entities.expressIDs[render.instances.entityIndices[0]!]).toBe(20n)
      const [minX, minY, minZ, maxX, maxY, maxZ] = render.geometries.bounds!
      expect([maxX! - minX!, maxY! - minY!, maxZ! - minZ!].map(size => Number(size.toFixed(3)))).toEqual([4, 0.2, 3])
      expect(createThreeScene(render).objects).toHaveLength(1)
      prepared.dispose()
    } finally { model.close() }
  })

  it('converts to GLB and round-trips IFC output', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const glb = await runtime.convert(wall, { format: 'glb' })
    expect(glb.output.blob.type).toBe('model/gltf-binary')
    expect(glb.stats?.exported).toBe(1)
    const ifc = await runtime.convert(wall, { format: 'ifc' })
    const reopened = await runtime.open(await ifc.output.blob.arrayBuffer())
    try { expect(reopened.getEntities().get(20)?.getString('Name')).toBe('Wall') } finally { reopened.close() }
  })

  it('edits, saves and reopens a model', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(wall)
    let saved: Uint8Array
    try {
      model.edit.setAttribute(20, 'Name', 'Renamed wall')
      model.edit.addPropertySet({ products: [20], name: 'Smoke', properties: [{ name: 'Status', value: label('Checked') }] })
      saved = model.edit.save()
    } finally { model.close() }
    const reopened = await runtime.open(saved)
    try {
      expect(reopened.getEntities().get(20)?.getString('Name')).toBe('Renamed wall')
      const route = reopened.findPropertyByName(20n, 'Smoke', 'Status')!
      expect(reopened.getEntities().get(route.property)?.get('NominalValue')).toMatchObject({ values: [{ value: 'Checked' }] })
    } finally { reopened.close() }
  })

  it('enters editing in place after a metadata-only prepare', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(wall)
    let saved: Uint8Array
    try {
      const prepared = await model.prepare({ render: false, metadata: { entityTypes: ['IfcWall'], attributes: ['Name'] } })
      const table = prepared.getMetadata()!
      expect(table.column('Name')?.kind).toBe('utf8')
      model.enterEditing()
      expect(model.getState()).toBe('editing')
      // Retained prepared views fail cleanly, as after prepared.dispose().
      expect(() => table.column('Name')).toThrow(IfcClosedModelError)
      expect(table.entityIndices.length).toBe(0)
      expect(() => prepared.getMetadata()).toThrow(IfcClosedModelError)
      expect(() => model.enterEditing()).toThrow()
      model.edit.commit([{ expressID: 20, attribute: 2, value: { kind: 'string', value: 'Edited wall' } }])
      model.edit.addPropertySet({ products: [20], name: 'Smoke', properties: [{ name: 'Status', value: label('Checked') }] })
      expect(model.getEntities().get(20)?.getString('Name')).toBe('Edited wall')
      saved = model.edit.save()
    } finally { model.close() }
    const reopened = await runtime.open(saved)
    try {
      expect(reopened.getEntities().get(20)?.getString('Name')).toBe('Edited wall')
      expect(reopened.findPropertyByName(20n, 'Smoke', 'Status')).toBeDefined()
    } finally { reopened.close() }
  })

  it('fails a re-entrant enterEditing() without closing the session it opened', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(wall)
    try {
      // Calling enterEditing() on an open model rejects before reading options.
      let readOnOpen = false
      expect(() => model.enterEditing({ get anchors() { readOnOpen = true; return 'none' as const } })).toThrow(IfcInvalidStateError)
      expect(readOnOpen).toBe(false)
      await model.prepare({ render: false, metadata: { entityTypes: ['IfcWall'], attributes: ['Name'] } })
      const options = { get anchors() { model.enterEditing(); return 'none' as const } }
      expect(() => model.enterEditing(options)).toThrow(IfcInvalidStateError)
      expect(model.getState()).toBe('editing')
      model.edit.commit([{ expressID: 20, attribute: 2, value: { kind: 'string', value: 'Still editing' } }])
      expect(model.getEntities().get(20)?.getString('Name')).toBe('Still editing')
    } finally { model.close() }
  })

  it('names the property set without copying product 0 details when addPropertySet rejects a later product', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(wall)
    try {
      let missing: unknown
      try {
        model.edit.addPropertySet({ products: [20, 999999], name: 'Checked', properties: [{ name: 'Status', value: label('Checked') }] })
      } catch (error) { missing = error }
      expect(missing).toBeInstanceOf(IfcError)
      expect(missing).toMatchObject({ setName: 'Checked', productIndex: 1, entityId: 999999n })
      expect((missing as IfcError).entityType).toBeUndefined()

      let zero: unknown
      try {
        model.edit.addPropertySet({ products: [20, 0], name: 'Checked', properties: [{ name: 'Status', value: label('Checked') }] })
      } catch (error) { zero = error }
      expect(zero).toBeInstanceOf(IfcError)
      expect(zero).toMatchObject({ setName: 'Checked', productIndex: 1 })
      expect((zero as IfcError).entityId).toBeUndefined()
    } finally { model.close() }
  })

  it('enters editing through a prepared session', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(wall, { worker: false })
    let bytes: Uint8Array
    try {
      await session.prepareSnapshot()
      const editing = await session.enterEditing()
      expect(editing.state).toBe('editing')
      expect(editing.semanticBytes).toBeGreaterThan(0)
      await session.setAttribute(20, 'Name', 'Prepared session wall')
      bytes = (await session.saveBuffered()).bytes.slice()
    } finally { session.dispose() }
    const reopened = await runtime.open(bytes)
    try { expect(reopened.getEntities().get(20)?.getString('Name')).toBe('Prepared session wall') } finally { reopened.close() }
  })

  it('edits through a session and saves', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(wall, { worker: false })
    let bytes: Uint8Array
    try {
      await session.setAttribute(20, 'Name', 'Session wall')
      const saved = await session.saveBuffered()
      bytes = saved.bytes.slice()
    } finally { session.dispose() }
    const reopened = await runtime.open(bytes)
    try { expect(reopened.getEntities().get(20)?.getString('Name')).toBe('Session wall') } finally { reopened.close() }
  })

  it('reports malformed input as IfcParseError', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    await expect(runtime.open(new TextEncoder().encode('not IFC'))).rejects.toBeInstanceOf(IfcParseError)
  })

  // Each value reads as an absent one, which would draw a wall in the wrong place or without a side.
  it.each([
    ['a placement that two walls share', '(30.,0.,0.)', '(nan,0.,0.)', 20n, [90, 91, 92, 95]],
    ['the coordinate of a face', '(2.,2.,0.)', '(2.,2.x,0.)', 102n, [91, 92, 93, 94, 95]],
    ['a coordinate list', '(2.,2.,2.),(0.', '(2.,1.2.3,2.),(0.', 60n, [90, 95]],
    ['an index list', '(1,2,6,5)', '(1,2,-1.#IND,5)', 72n, [90, 91, 95]],
    ['the length unit', '.LENGTHUNIT.', '.LENGTHUNIT', 5n, []],
  ])('leaves out what needs %s and names the damaged record', async (_, from, to, record, kept) => {
    const runtime = await createSlopIfc({ wasmBinary })
    const text = walls.replace(from, to)
    expect(text).not.toBe(walls)
    const bytes = new TextEncoder().encode(text)
    const drawn = kept.map(BigInt)
    const all = [90n, 91n, 92n, 93n, 94n, 95n]
    const named = { message: expect.stringContaining(`#${record}: malformed`) }
    for (const diagnostics of ['off', 'strict'] as const) {
      const model = await runtime.open(bytes)
      try {
        const error = await model.prepare({ render: { diagnostics } }).catch(reason => reason)
        expect(error).toBeInstanceOf(IfcParseError)
        expect(error).toMatchObject(named)
      } finally { model.close() }
    }
    await expect(runtime.convert(bytes, { format: 'obj' })).rejects.toMatchObject(named)
    const model = await runtime.open(bytes)
    const whole = await runtime.open(new TextEncoder().encode(walls))
    try {
      expect(() => model.iterGeometry({ diagnostics: 'strict' })).toThrow(expect.objectContaining(named))
      const ids = [...model.iterGeometry()].flatMap(batch => [...batch.entities.expressIDs])
      expect(ids).toEqual(drawn)
      const prepared = await model.prepare({ render: { diagnostics: 'best_effort', diagnosticCapacity: 8 } })
      const render = prepared.renderData!
      expect([...render.entities.expressIDs]).toEqual(drawn)
      expect(prepared.report!.records.map(({ product_id, reason, sub_id }) => ({ product_id, reason, sub_id }))).toEqual(
        all.filter(id => !drawn.includes(id)).map(id => ({ product_id: `${id}`, reason: 'invalid_geometry', sub_id: `${record}` })))
      if (drawn.length !== 0) {
        const expected = (await whole.prepare({ render: { expressIDs: drawn } })).renderData!
        expect([...render.instances.matrices]).toEqual([...expected.instances.matrices])
        expect([...render.geometries.bounds!]).toEqual([...expected.geometries.bounds!])
      }
    } finally { model.close(); whole.close() }
  })

  it('draws an edited model without what is still damaged', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(new TextEncoder().encode(walls.replace('(30.,0.,0.)', '(nan,0.,0.)')))
    const drawn = () => [...model.prepareEditedGeometry().renderData.entities.expressIDs]
    try {
      model.edit.setAttribute(90, 'Name', 'Edited')
      expect(drawn()).toEqual([90n, 91n, 92n, 95n])
      expect([...model.iterEditedGeometry({ targetBytes: 1 })].flatMap(batch => [...batch.entities.expressIDs])).toEqual([90n, 91n, 92n, 95n])
      expect(() => model.iterEditedGeometry({ diagnostics: 'strict' })).toThrow(/malformed token \(#20\)/)
      model.edit.commit([{ expressID: 21, attribute: 0, value: { kind: 'ref', expressID: 1n } }])
      expect(drawn()).toEqual([90n, 91n, 92n, 93n, 94n, 95n])
    } finally { model.close() }
  })

  it('authors a second storey with a space and a wall through a session', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const { session, source } = await runtime.createSession({ projectName: 'Rooms', spatial: { site: 'Site', building: 'Building', storey: 'Ground' } }, { worker: false })
    const upperName = 'étage supérieur '.repeat(9).trimEnd()
    let saved: Uint8Array, upper: bigint, room: bigint, wall: bigint
    try {
      const initial = await runtime.open(source)
      let building: bigint, bodyContext: bigint
      try {
        const entities = initial.getEntities()
        building = entities.byType('IfcBuilding').at(0).getExpressID()
        bodyContext = [...entities.byType('IfcGeometricRepresentationSubContext')].find(entity => entity.getString('ContextIdentifier') === 'Body')!.getExpressID()
      } finally { initial.close() }
      upper = (await session.addStoreys(building, [{ name: upperName, elevation: 3.5 }]))[0]!
      const { levels } = await session.readSceneStructure([])
      expect(levels.find(level => BigInt(level.expressID) === upper)?.name).toBe(upperName)
      const { solidIDs } = await session.addSweptSolids({
        profileKinds: Uint8Array.of(IfcProfileKind.polyline), profileParameters: new Float64Array(4),
        placements: { positions: new Float64Array(3) }, kinds: Uint8Array.of(IfcSweepKind.extrusion),
        directions: Float64Array.of(0, 0, 1), depthsOrAngles: Float64Array.of(2.8),
        ringPoints: Float64Array.of(0, 0, 4, 0, 4, 3, 0, 3),
        ringOffsets: BigUint64Array.of(0n, 4n), profileRingOffsets: BigUint64Array.of(0n, 1n),
      })
      const { productIDs } = await session.addProducts({
        kinds: Uint8Array.of(IfcProductKind.space, IfcProductKind.wall), placements: { positions: new Float64Array(6) },
        bodyContext, containers: BigUint64Array.of(upper, upper), items: BigUint64Array.of(solidIDs[0]!, solidIDs[0]!),
        itemOffsets: BigUint64Array.of(0n, 1n, 2n), names: ['Room', 'Wall'],
      })
      room = productIDs[0]!
      wall = productIDs[1]!
      await session.setAttribute(room, 'LongName', 'Meeting room')
      saved = await session.save()
    } finally { session.dispose() }
    const reopened = await runtime.open(saved)
    try {
      const entities = reopened.getEntities()
      expect(entities.byType('IfcBuildingStorey').getCount()).toBe(2)
      expect(entities.get(upper)?.getString('Name')).toBe(upperName)
      expect(entities.get(upper)?.getNumber('Elevation')).toBe(3.5)
      expect(entities.byType('IfcSpace').at(0).getExpressID()).toBe(room)
      expect(entities.get(room)?.getString('Name')).toBe('Room')
      expect(entities.get(room)?.getString('LongName')).toBe('Meeting room')
      const aggregate = [...entities.byType('IfcRelAggregates')].find(rel => rel.getRef('RelatingObject')?.getExpressID() === upper)
      expect(aggregate?.get('RelatedObjects')).toMatchObject({ values: [{ kind: 'ref', expressID: room }] })
      const containment = entities.byType('IfcRelContainedInSpatialStructure').at(0)
      expect(containment.getRef('RelatingStructure')?.getExpressID()).toBe(upper)
      expect(containment.get('RelatedElements')).toMatchObject({ values: [{ kind: 'ref', expressID: wall }] })
    } finally { reopened.close() }
  })
})
