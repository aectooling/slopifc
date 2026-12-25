import { readFileSync } from 'node:fs'
import { describe, expect, it, vi } from 'vitest'

import { IfcClosedModelError, IfcInvalidArgumentError, IfcStaleRevisionError, createSlopIfc } from '../src/index.js'
import type { IfcEntitySelection } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const label = (value: string) => ({ kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value } }) as const

// File order differs from Express ID order (#5 is last) to exercise id_order.
const ifc = (records: readonly string[]) => new TextEncoder().encode([
  'ISO-10303-21;', 'HEADER;', "FILE_DESCRIPTION((''),'2;1');",
  "FILE_NAME('q.ifc','2026-01-01T00:00:00',(''),(''),'','','');", "FILE_SCHEMA(('IFC4'));", 'ENDSEC;', 'DATA;',
  ...records, 'ENDSEC;', 'END-ISO-10303-21;', '',
].join('\n'))
it('resolves project measures and explicit units across IFC property forms', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const temperature = 'IFCTHERMODYNAMICTEMPERATUREMEASURE(18.)'
  const session = await runtime.openSession(ifc([
    '#1=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,$,.DEGREE_CELSIUS.);',
    '#2=IFCUNITASSIGNMENT((#1,#11));',
    "#3=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,#2);",
    "#4=IFCSPACE('0000000000000000000002',$,'Room',$,$,$,$,$,.ELEMENT.,.INTERNAL.,$);",
    `#5=IFCPROPERTYSINGLEVALUE('Single',$,${temperature},$);`,
    `#6=IFCPROPERTYBOUNDEDVALUE('Bounded',$,IFCTHERMODYNAMICTEMPERATUREMEASURE(25.),${temperature},$,${temperature});`,
    `#7=IFCPROPERTYLISTVALUE('List',$,(${temperature},IFCTHERMODYNAMICTEMPERATUREMEASURE(25.)),$);`,
    "#8=IFCPROPERTYSET('0000000000000000000003',$,'Set',$,(#5,#6,#7,#12,#13,#15,#16));",
    "#9=IFCRELDEFINESBYPROPERTIES('0000000000000000000004',$,$,$,(#4),#8);",
    '#10=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);',
    '#11=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);',
    `#12=IFCPROPERTYTABLEVALUE('Table',$,(IFCLENGTHMEASURE(1.)),(${temperature}),$,#10,$,$);`,
    `#13=IFCPROPERTYENUMERATEDVALUE('Enum',$,(${temperature}),$);`,
    "#14=IFCPROPERTYENUMERATION('Lengths',(IFCLENGTHMEASURE(1.)),#10);",
    "#15=IFCPROPERTYENUMERATEDVALUE('Explicit',$,(IFCLENGTHMEASURE(1.)),#14);",
    `#16=IFCPROPERTYLISTVALUE('Mixed',$,(${temperature},IFCLENGTHMEASURE(1.)),$);`,
  ]), { worker: false })
  try {
    await session.prepareSnapshot({ render: false, semanticIndex: true, includeElementData: true })
    const data = await session.getElementData(4, { includeContext: true })
    const values = data!.propertySets[0]!.values
    expect(Object.fromEntries(values.map(v => [v.name, v.unit]))).toEqual({
      Single: '°C', 'Bounded lower bound': '°C', 'Bounded upper bound': '°C',
      'Bounded set point': '°C', List: '°C', Table: 'mm → °C', Enum: '°C', Explicit: 'mm', Mixed: null,
    })
    expect((await session.getElementData(4))!.propertySets[0]!.values.every(v => v.unit === null)).toBe(true)
  } finally { session.dispose() }
})

const source = ifc([
  "#1=IFCPROJECT('0Yj$4Ad$L9QuMOSyGoOAgE',$,'Proj',$,$,$,$,$,$);",
  "#10=IFCWALL('2Ab$4Ad$L9QuMOSyGoOAgE',$,'It''s a wall',$,'Caf\\X\\E9',#5,$,'\\X2\\00E9\\X0\\',.SOLIDWALL.);",
  "#11=IFCSLAB('3Ab$4Ad$L9QuMOSyGoOAgE',$,'Slab \\S\\i',$,$,$,$,$,$);",
  "#12=IFCWALL('4Ab$4Ad$L9QuMOSyGoOAgE',$,$,'plain description',$,$,$,$,$);",
  "#20=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('t'),$);",
  '#5=IFCCARTESIANPOINT((1.,2.,3.));',
])
const withSchema = (schema: string) => new TextEncoder().encode(new TextDecoder().decode(source).replace("'IFC4'", `'${schema}'`))

it('isolates writes to type property sets and shared quantities', async () => {
  const model = await (await createSlopIfc({ wasmBinary })).open(ifc([
    "#1=IFCPROJECT('0Yj$4Ad$L9QuMOSyGoOAgE',$,'Proj',$,$,$,$,$,$);",
    "#2=IFCGROUP('2Ab$4Ad$L9QuMOSyGoOAgE',$,'Group',$,$);",
    "#3=IFCWALLTYPE('3Ab$4Ad$L9QuMOSyGoOAgE',$,'Type',$,$,$,$,$,$,.STANDARD.);",
  ]))
  try {
    const products = [1, 2, 3]
    model.edit.addPropertySet({ products, name: 'Pset', properties: [{ name: 'Status', value: label('Old') }] })
    model.edit.setProperty(3, 'Pset', 'Status', 'New')
    const direct = model.findPropertyByName(3, 'Pset', 'Status')!
    expect(direct.inherited).toBe(false)
    expect(direct.propertySet).not.toBe(model.findPropertyByName(2, 'Pset', 'Status')!.propertySet)
    model.edit.addQuantitySet({ products, name: 'Qto', properties: [
      { name: 'Area', value: { kind: 'typed', name: 'IFCAREAMEASURE', value: { kind: 'real64', value: 120 } } },
    ] })
    model.edit.setProperty(1, 'Qto', 'Area', 125)
    for (const id of products) {
      const found = model.findPropertyByName(id, 'Qto', 'Area')!
      expect(model.getEntities().get(found.property)?.getNumber('AreaValue')).toBe(id === 1 ? 125 : 120)
    }
  } finally { model.close() }
})

it('finds and edits a set that only IfcRelOverridesProperties assigns', async () => {
  const model = await (await createSlopIfc({ wasmBinary })).open(new TextEncoder().encode(new TextDecoder().decode(ifc([
    "#1=IFCPROJECT('0Yj$4Ad$L9QuMOSyGoOAgE',$,'Proj',$,$,$,$,$,$);",
    "#10=IFCWALL('2Ab$4Ad$L9QuMOSyGoOAgE',$,'Wall',$,$,$,$,$);",
    "#20=IFCPROPERTYSINGLEVALUE('Status',$,IFCLABEL('Old'),$);",
    "#21=IFCPROPERTYSET('3Ab$4Ad$L9QuMOSyGoOAgE',$,'Pset',$,(#20));",
    "#22=IFCRELOVERRIDESPROPERTIES('4Ab$4Ad$L9QuMOSyGoOAgE',$,$,$,(#10),#21,(#20));",
  ])).replace("'IFC4'", "'IFC2X3'")))
  try {
    expect(model.findPropertyByName(10n, 'Pset', 'Status')).toEqual({ propertySet: 21n, property: 20n, inherited: false })
    model.edit.setProperty(10n, 'Pset', 'Status', 'New')
    const edited = model.findPropertyByName(10n, 'Pset', 'Status')!
    expect(model.getEntities().get(edited.property)?.get('NominalValue')).toMatchObject({ values: [{ value: 'New' }] })
  } finally { model.close() }
})

/** Every access path of a selection must agree on membership and order. */
function idsOf(selection: IfcEntitySelection) {
  const ids = Array.from(selection.expressIDs(), BigInt)
  expect([...selection].map(entity => entity.getExpressID())).toEqual(ids)
  expect(Array.from({ length: selection.getCount() }, (_, i) => selection.at(i).getExpressID())).toEqual(ids)
  return ids
}

/**
 * A runtime whose models' WASM exports count `base_rows` calls and, while
 * `inflate` is set, report one more type-selection row than exist (a
 * truncated scan). Models instantiate on open: call `restore` afterwards.
 */
async function instrumentedRuntime() {
  const probe = { baseRows: 0, inflate: false }
  const instantiate = WebAssembly.instantiate.bind(WebAssembly) as (module: WebAssembly.Module, imports: WebAssembly.Imports) => Promise<WebAssembly.Instance>
  const spy = vi.spyOn(WebAssembly, 'instantiate').mockImplementation((async (module: WebAssembly.Module, imports: WebAssembly.Imports) => {
    const instance = await instantiate(module, imports)
    const memory = (imports.env as { memory: WebAssembly.Memory }).memory
    const exports = { ...instance.exports } as Record<string, (...args: number[]) => number>
    const baseRows = exports.slopifc_wasm_base_rows!
    const count = exports.slopifc_wasm_type_selection_count!
    exports.slopifc_wasm_base_rows = (...args) => { probe.baseRows++; return baseRows(...args) }
    exports.slopifc_wasm_type_selection_count = (...args) => {
      const status = count(...args)
      if (probe.inflate && status === 0) {
        const view = new DataView(memory.buffer)
        view.setUint32(args[3]!, view.getUint32(args[3]!, true) + 1, true)
      }
      return status
    }
    return { exports } as unknown as WebAssembly.Instance
  }) as unknown as typeof WebAssembly.instantiate)
  return { runtime: await createSlopIfc({ wasmBinary }), probe, restore: () => spy.mockRestore() }
}

describe('entity queries', () => {
  it.each([['IFC4', 10n], ['IFC4X3', undefined]] as const)('keeps %s session GlobalId lookups consistent', async (schema, expected) => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(withSchema(schema), { worker: false })
    try {
      for (let i = 0; i < 3; i++) expect(await session.findElementByGuid('2Ab$4Ad$L9QuMOSyGoOAgE')).toBe(expected)
    } finally {
      session.dispose()
    }
  })

  it.each(['IFC4X3', 'IFC4X3_ADD1', 'IFC4X3_RC2', 'IFC4X2'])('reads %s without guessing a schema', async schema => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(withSchema(schema))
    try {
      expect(model.getSchema()).toBe(schema)
      expect(model.getOpenDiagnostics().opaqueCount).toBe(6)
      const entities = model.getEntities()
      const wall = entities.get(10)!
      expect(wall.getTypeName()).toBe('IFCWALL')
      expect(wall.getString(2)).toBe("It's a wall")
      const guid = '2Ab$4Ad$L9QuMOSyGoOAgE'
      expect(wall.getString(0)).toBe(guid)
      // Exercise the first native scan, the index build and a cached miss.
      for (let i = 0; i < 3; i++) expect(entities.byGuid(guid)).toBeUndefined()
      expect(wall.getRef(5)?.getExpressID()).toBe(5n)
      expect(() => wall.getString('Name')).toThrow(/unknown attribute/)
      expect(idsOf(entities.byType('IfcWall'))).toEqual([10n, 12n])
      expect(entities.byType('IfcRoot').getCount()).toBe(0)
      expect(() => entities.byType('IfcWall', { includeSubtypes: true })).toThrow(/unsupported IFC schema/)
      expect(() => entities.byType('IfcRoot', { includeSubtypes: true })).toThrow(/unsupported IFC schema/)
      expect(await model.validate()).toMatchObject({ phase: 'bind', verdict: null })
      await expect(model.prepare({ render: {} })).rejects.toThrow(/unsupported IFC schema/)
    } finally {
      model.close()
    }
  })

  it('answers type selections from a lazy JS index, then from WASM once editing', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(source)
    try {
      const entities = model.getEntities()
      const cases = [
        ['IfcWall', false, [10n, 12n]],
        ['IfcBuildingElement', true, [10n, 11n, 12n]],
        ['IfcRoot', true, [1n, 10n, 11n, 12n]],
        ['IfcColumn', false, []],
        ['IfcNotAType', true, []],
      ] as const
      for (const [type, includeSubtypes, expected] of cases) {
        const selection = entities.byType(type, { includeSubtypes })
        expect(selection.expressIDs()).toBeInstanceOf(Uint32Array)
        expect(idsOf(selection)).toEqual(expected)
      }
      // Each call returns a fresh caller-owned array.
      const walls = entities.byType('IfcWall')
      ;(walls.expressIDs() as Uint32Array).fill(0)
      expect(Array.from(walls.expressIDs() as Uint32Array)).toEqual([10, 12])
      expect(walls.has(12)).toBe(true)
      expect(walls.has(11)).toBe(false)

      // Building the index allocates no WASM memory: sealed views stay attached.
      const prepared = await model.prepare({ render: false, metadata: { entityTypes: ['IfcWall'], attributes: ['Name'] } })
      const names = prepared.getMetadata()!.column('Name')!
      expect(idsOf(entities.byType('IfcSlab'))).toEqual([11n])
      expect(names.kind === 'utf8' && names.get(0)).toBe("It's a wall")

      model.enterEditing()
      expect(() => walls.expressIDs()).toThrow(IfcStaleRevisionError)
      const editedWalls = entities.byType('IfcWall')
      expect(editedWalls.expressIDs()).toBeInstanceOf(Uint32Array)
      expect(idsOf(editedWalls)).toEqual([10n, 12n])
      expect(idsOf(entities.byType('IfcPropertySet'))).toEqual([])
      model.edit.addPropertySet({ products: [10], name: 'Added', properties: [{ name: 'Status', value: label('Checked') }] })
      expect(() => editedWalls.getCount()).toThrow(IfcStaleRevisionError)
      expect(idsOf(entities.byType('IfcPropertySet'))).toHaveLength(1)
      expect(idsOf(entities.byType('IfcRoot', { includeSubtypes: true }))).toHaveLength(6)
    } finally { model.close() }
  })

  it('drops the index after an edit while open', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(source)
    try {
      const entities = model.getEntities()
      const walls = entities.byType('IfcWall')
      expect(walls.at(1).getExpressID()).toBe(12n)
      expect(idsOf(entities.byType('IfcPropertySet'))).toEqual([])
      // A failed commit leaves the model readable, with u32 IDs as Uint32Array.
      expect(() => model.edit.commit([{ expressID: 999, attribute: 2, value: { kind: 'string', value: 'x' } }])).toThrow()
      const afterFailure = entities.byType('IfcWall')
      expect(afterFailure.expressIDs()).toBeInstanceOf(Uint32Array)
      expect(idsOf(afterFailure)).toEqual([10n, 12n])
      model.edit.addPropertySet({ products: [12], name: 'Added', properties: [{ name: 'Status', value: label('Checked') }] })
      expect(() => walls.at(0)).toThrow(IfcStaleRevisionError)
      const added = entities.byType('IfcPropertySet')
      expect(added.expressIDs()).toBeInstanceOf(Uint32Array)
      expect(idsOf(added)).toHaveLength(1)
      const editedRoots = entities.byType('IfcRoot', { includeSubtypes: true })
      expect(editedRoots.expressIDs()).toBeInstanceOf(Uint32Array)
      expect(idsOf(editedRoots)).toHaveLength(6)
      expect(idsOf(entities.byType('IfcWall'))).toEqual([10n, 12n])
    } finally { model.close() }
  })

  it('returns an empty Uint32Array for an empty model', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(ifc([]))
    try {
      const entities = model.getEntities()
      for (const [type, includeSubtypes] of [['IfcWall', false], ['IfcRoot', true], ['IfcNotAType', false]] as const) {
        const selection = entities.byType(type, { includeSubtypes })
        const ids = selection.expressIDs()
        expect(ids).toBeInstanceOf(Uint32Array)
        expect(ids).toHaveLength(0)
        expect(idsOf(selection)).toEqual([])
      }
    } finally { model.close() }
  })

  it('returns u64 Express IDs and finds sparse IDs exactly', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(ifc([
      "#3=IFCWALL('2Ab$4Ad$L9QuMOSyGoOAgE',$,'low',$,$,$,$,$,$);",
      "#18446744073709551615=IFCWALL('3Ab$4Ad$L9QuMOSyGoOAgE',$,'max',$,$,$,$,$,$);",
      "#5000000000=IFCSLAB('4Ab$4Ad$L9QuMOSyGoOAgE',$,'wide',$,$,$,$,$,$);",
      "#7=IFCCOLUMN('5Ab$4Ad$L9QuMOSyGoOAgE',$,'narrow',$,$,$,$,$,$);",
    ]))
    try {
      const entities = model.getEntities()
      const walls = entities.byType('IfcWall')
      expect(walls.expressIDs()).toBeInstanceOf(BigUint64Array)
      expect(idsOf(walls)).toEqual([3n, 18446744073709551615n])
      // Only IDs above u32 need a BigUint64Array, even in a u64-ID file.
      const columns = entities.byType('IfcColumn')
      expect(columns.expressIDs()).toBeInstanceOf(Uint32Array)
      expect(idsOf(columns)).toEqual([7n])
      expect(idsOf(entities.byType('IfcBuildingElement', { includeSubtypes: true }))).toEqual([3n, 18446744073709551615n, 5000000000n, 7n])
      expect(entities.get(5000000000n)?.getString('Name')).toBe('wide')
      expect(entities.get(18446744073709551615n)?.getString('Name')).toBe('max')
      for (const missing of [0n, 2n, 4n, 4999999999n, 5000000001n, 18446744073709551614n]) {
        expect(entities.get(missing)).toBeUndefined()
      }
    } finally { model.close() }
  })

  it('reads strings without a value object, matching get()', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(source)
    try {
      const entities = model.getEntities()
      const wall = entities.get(10)!
      expect(wall.getString('GlobalId')).toBe('2Ab$4Ad$L9QuMOSyGoOAgE')
      expect(wall.getString('Name')).toBe("It's a wall")
      expect(wall.getString('ObjectType')).toBe('Café')
      expect(wall.getString('Tag')).toBe('é')
      expect(wall.getString('PredefinedType')).toBe('SOLIDWALL')
      expect(wall.getString('Description')).toBeUndefined()
      expect(wall.getString('ObjectPlacement')).toBeUndefined()
      expect(entities.get(11)!.getString(2)).toBe('Slab é')
      expect(entities.get(20)!.getString('NominalValue')).toBeUndefined()
      expect(entities.get(5)!.getString(0)).toBeUndefined()
      expect(() => wall.getString(9)).toThrow()
      expect(() => wall.getString('NoSuchAttribute')).toThrow()
      // Wrappers use no hard-private fields, so proxies (Vue, MobX) work.
      const proxied = new Proxy(wall, {})
      expect(proxied.getString('Name')).toBe("It's a wall")
      expect(proxied.getNumber(0)).toBeUndefined()
      expect(proxied.getTypeName()).toBe('IFCWALL')
      const sameAsGet = () => {
        for (const id of [1, 5, 10, 11, 12, 20]) {
          const entity = entities.get(id)!
          for (let index = 0; index < entity.getAttributeCount(); index++) {
            const value = entity.get(index)
            expect(entity.getString(index)).toBe(value.kind === 'string' || value.kind === 'enum' ? value.value : undefined)
          }
        }
      }
      sameAsGet()
      model.edit.commit([{ expressID: 12, attribute: 2, value: { kind: 'string', value: "Edited 'wall' \\ é" } }])
      expect(entities.get(12)!.getString('Name')).toBe("Edited 'wall' \\ é")
      sameAsGet()
    } finally { model.close() }
  })

  it('projects several UTF-8 columns in order, with absent and non-ASCII values', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.open(source)
    const prepared = await model.prepare({
      render: false,
      metadata: { entityTypes: ['IfcRoot'], includeSubtypes: true, attributes: ['Name', 'GlobalId', 'Description'] },
    })
    const table = prepared.getMetadata()!
    expect(table.columnNames).toEqual(['Name', 'GlobalId', 'Description'])
    const entities = model.getEntities()
    for (const column of table.columnNames) {
      const values = table.column(column)!
      if (values.kind !== 'utf8') throw new Error(`${column} is not UTF-8`)
      for (let row = 0; row < table.count; row++) {
        const entity = entities.get(table.expressIDs[row]!)!
        expect(values.get(row)).toBe(entity.getString(column))
        expect(values.present[row]).toBe(entity.getString(column) === undefined ? 0 : 1)
      }
    }
    const names = table.column('Name')!
    expect(names.kind === 'utf8' && Array.from({ length: table.count }, (_, row) => names.get(row)))
      .toEqual(['Proj', "It's a wall", 'Slab é', undefined])
    prepared.dispose()
    expect(() => names.kind === 'utf8' && names.get(0)).toThrow(IfcClosedModelError)
  })

  it('counts type selections without building the type index', async () => {
    const { runtime, probe, restore } = await instrumentedRuntime()
    const model = await runtime.open(source).finally(restore)
    try {
      const entities = model.getEntities()
      expect(entities.byType('IfcWall').getCount()).toBe(2)
      expect(entities.byType('IfcRoot', { includeSubtypes: true }).getCount()).toBe(4)
      expect(entities.byType('IfcNotAType').getCount()).toBe(0)
      expect(probe.baseRows).toBe(0)
      expect(idsOf(entities.byType('IfcWall'))).toEqual([10n, 12n])
      expect(probe.baseRows).toBeGreaterThan(0)
    } finally { model.close() }
  })

  it('keeps failing a truncated type selection on retry', async () => {
    const { runtime, probe, restore } = await instrumentedRuntime()
    const model = await runtime.open(source).finally(restore)
    try {
      const entities = model.getEntities()
      probe.inflate = true
      // Indexed rows: fewer than the declared count.
      const indexed = entities.byType('IfcColumn')
      // Membership-only selections do not request a count. Inject the
      // truncated count on first use, then verify it survives retries.
      expect(indexed.getCount()).toBe(1)
      probe.inflate = false
      expect(() => indexed.at(0)).toThrow(IfcInvalidArgumentError)
      expect(() => indexed.expressIDs()).toThrow(IfcInvalidArgumentError)
      expect(() => indexed.at(0)).toThrow(IfcInvalidArgumentError)

      // Scanned rows once editing: a retry must not expose row 0.
      await model.prepare({ render: false, metadata: { entityTypes: ['IfcWall'], attributes: ['Name'] } })
      model.enterEditing()
      probe.inflate = true
      const scanned = entities.byType('IfcColumn')
      const walls = entities.byType('IfcWall')
      expect(scanned.getCount()).toBe(1)
      expect(walls.getCount()).toBe(3)
      probe.inflate = false
      expect(() => scanned.at(0)).toThrow(IfcInvalidArgumentError)
      expect(() => scanned.at(0)).toThrow(IfcInvalidArgumentError)
      expect(walls.at(1).getExpressID()).toBe(12n)
      expect(() => walls.at(2)).toThrow(IfcInvalidArgumentError)
      expect(() => walls.at(2)).toThrow(IfcInvalidArgumentError)
      expect(walls.at(0).getExpressID()).toBe(10n)
    } finally { model.close() }
  })

  it('reads sparse and dense UTF-8 metadata cells alike', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const walls = Array.from({ length: 80 }, (_, i) =>
      `#${100 + i}=IFCWALL('${String(i).padStart(22, '0')}',$,${i === 70 ? "'Caf\\X\\E9'" : i % 9 === 0 ? '$' : `'Wall ${i}'`},$,$,$,$,$,$);`)
    for (const variant of [walls, walls.map(line => line.replace("'Caf\\X\\E9'", "'Cafe'"))]) {
      const model = await runtime.open(ifc(variant))
      try {
        const prepared = await model.prepare({ render: false, metadata: { entityTypes: ['IfcWall'], attributes: ['Name'] } })
        const table = prepared.getMetadata()!
        const names = table.column('Name')!
        if (names.kind !== 'utf8') throw new Error('Name is not UTF-8')
        const expected = Array.from({ length: table.count }, (_, row) => model.getEntities().get(table.expressIDs[row]!)!.getString('Name'))
        // Past 64 reads the whole pool decodes once; every cell still matches.
        for (let pass = 0; pass < 2; pass++) {
          expect(Array.from({ length: table.count }, (_, row) => names.get(row))).toEqual(expected)
        }
        expect(expected).toContain(variant === walls ? 'Café' : 'Cafe')
      } finally { model.close() }
    }
  })

  it('keeps entities.at(k) fast for deleted slots and supports live iteration (#318)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
    try {
      model.edit.bootstrap({ projectName: 'P' })
      const ids: bigint[] = []
      model.edit.transaction(tx => {
        for (let k = 0; k < 6_000; k++) {
          ids.push(tx.createTyped('IfcCartesianPoint', [{ kind: 'list', values: [{ kind: 'real64', value: k }, { kind: 'real64', value: 0 }] }]))
        }
      })
      const toDelete = ids.filter((_, k) => k % 3 !== 0)
      model.edit.deleteEntities(toDelete)
      const entities = model.getEntities()
      const slotCount = model.getEntitySlotCount()
      let liveCount = 0
      let emptyCount = 0
      const t0 = performance.now()
      for (let k = 0; k < slotCount; k++) {
        if (entities.at(k) !== undefined) liveCount++
        else emptyCount++
      }
      const totalMs = performance.now() - t0
      expect(liveCount).toBe(model.getEntityCount())
      expect(emptyCount).toBe(toDelete.length)
      // Previously 4,000 deleted slots took ~72 ms (18 us/slot); without throwing Errors it is < ~10 ms even in CI.
      expect(totalMs).toBeLessThan(25)

      // Direct iteration and expressIDs() skip deleted slots cleanly.
      const iterated = Array.from(entities, e => e.getExpressID())
      expect(iterated).toHaveLength(liveCount)
      const allIds = entities.expressIDs()
      expect(Array.from(allIds, BigInt)).toEqual(iterated)
    } finally { model.close() }
  })

  it('setProperty scales linearly when many products share one property set (#184)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const { edit, close, getEntities } = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
    try {
      edit.bootstrap({ projectName: 'P' })
      const text = (value: string) => ({ kind: 'string' as const, value })
      const refs = (ids: bigint[]) => ({ kind: 'list' as const, values: ids.map(expressID => ({ kind: 'ref' as const, expressID })) })
      const id = () => text(edit.generateGlobalId())
      const n = 2_000
      const { walls, rating } = edit.transaction(tx => {
        const walls = Array.from({ length: n }, () => tx.createTyped('IfcWall', { GlobalId: id() }))
        const rating = tx.createTyped('IfcPropertySingleValue', { Name: text('FireRating'), NominalValue: { kind: 'typed', name: 'IfcLabel', value: text('EI 30') } })
        const set = tx.createTyped('IfcPropertySet', { GlobalId: id(), Name: text('Pset_WallCommon'), HasProperties: refs([rating]) })
        tx.createTyped('IfcRelDefinesByProperties', { GlobalId: id(), RelatedObjects: refs(walls), RelatingPropertyDefinition: { kind: 'ref', expressID: set } })
        return { walls, rating }
      })
      const t0 = performance.now()
      const res = edit.setProperty({ products: walls }, 'Pset_WallCommon', 'FireRating', 'EI 60')
      const elapsedMs = performance.now() - t0
      expect(res.products).toHaveLength(n)
      expect(getEntities().get(rating)!.get('NominalValue')).toMatchObject({ kind: 'typed', typeName: 'IFCLABEL', values: [{ kind: 'string', value: 'EI 60' }] })
      // Previously 2,000 shared walls took ~260 ms (and 8,000 took ~3,960 ms); O(N) should finish well under 150 ms.
      expect(elapsedMs).toBeLessThan(150)
    } finally { close() }
  })

  it('setProperty stays O(N) on indexed path with trailing STEP comments and IFCPROPERTYSETDEFINITIONSET (#184)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const n = 2_000
    for (const variant of ['trailing-comment', 'definition-set'] as const) {
      const lines: string[] = [
        'ISO-10303-21;',
        'HEADER;',
        "FILE_DESCRIPTION((''),'2;1');",
        "FILE_NAME('t','2026-01-01T00:00:00Z',('a'),('a'),'a','a','');",
        "FILE_SCHEMA(('IFC4'));",
        'ENDSEC;',
        'DATA;',
        "#1=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('EI 30'),$);",
        "#2=IFCPROPERTYSET('0000000000000000000002',$,'Pset_WallCommon',$,(#1));",
        "#3=IFCPROPERTYSINGLEVALUE('Other',$,IFCLABEL('X'),$);",
        "#4=IFCPROPERTYSET('0000000000000000000004',$,'Pset_Other',$,(#3));",
      ]
      const walls: bigint[] = []
      for (let i = 0; i < n; i++) {
        const wallId = 100 + i
        walls.push(BigInt(wallId))
        lines.push(`#${wallId}=IFCWALL('${String(wallId).padStart(22, '0')}',$,'W${i}',$,$,$,$,$);`)
      }
      const wallRefs = walls.map(id => `#${id}`).join(',')
      if (variant === 'trailing-comment') {
        lines.push(`#10=IFCRELDEFINESBYPROPERTIES('0000000000000000000010',$,$,$,(${wallRefs}),#2)/* trailing comment */;`)
      } else {
        lines.push(`#10=IFCRELDEFINESBYPROPERTIES('0000000000000000000010',$,$,$,(${wallRefs}),IFCPROPERTYSETDEFINITIONSET((#2)));`)
      }
      // Add N + 50 unrelated relationships so property-lookup takes the indexed `owners` path.
      for (let i = 0; i < n + 50; i++) {
        const dummyId = 10_000 + i
        const relId = 20_000 + i
        lines.push(`#${dummyId}=IFCWALL('${String(dummyId).padStart(22, '0')}',$,'U${i}',$,$,$,$,$);`)
        lines.push(`#${relId}=IFCRELDEFINESBYPROPERTIES('${String(relId).padStart(22, '0')}',$,$,$,(#${dummyId}),#4);`)
      }
      lines.push('ENDSEC;', 'END-ISO-10303-21;', '')
      const model = await runtime.open(new TextEncoder().encode(lines.join('\n')))
      try {
        const t0 = performance.now()
        const res = model.edit.setProperty({ products: walls }, 'Pset_WallCommon', 'FireRating', 'EI 90')
        const elapsedMs = performance.now() - t0
        expect(res.products).toHaveLength(n)
        expect(model.getEntities().get(1n)!.get('NominalValue')).toMatchObject({ kind: 'typed', typeName: 'IFCLABEL', values: [{ kind: 'string', value: 'EI 90' }] })
        // Previously O(N^2) took ~150-600 ms at 2k-4k walls; O(N) should finish well under 250 ms.
        expect(elapsedMs).toBeLessThan(250)
      } finally { model.close() }
    }
  })

  it('setProperty avoids rel6_cache thrashing when shared property and type relations are 32 or 64 rows apart (#184)', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const n = 4_000
    for (const stride of [32, 64] as const) {
      const lines: string[] = [
        'ISO-10303-21;',
        'HEADER;',
        "FILE_DESCRIPTION((''),'2;1');",
        "FILE_NAME('t','2026-01-01T00:00:00Z',('a'),('a'),'a','a','');",
        "FILE_SCHEMA(('IFC4'));",
        'ENDSEC;',
        'DATA;',
        "#1=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('EI 30'),$);",
        "#2=IFCPROPERTYSET('0000000000000000000002',$,'Pset_WallCommon',$,(#1));",
        "#3=IFCPROPERTYSINGLEVALUE('TypeCode',$,IFCLABEL('T1'),$);",
        "#4=IFCPROPERTYSET('0000000000000000000004',$,'Pset_Type',$,(#3));",
        "#5=IFCWALLTYPE('0000000000000000000005',$,'WType',$,$,(#4),$,$,$,.NOTDEFINED.);",
        "#6=IFCPROPERTYSET('0000000000000000000006',$,'Pset_Other',$,(#3));",
      ]
      const walls: bigint[] = []
      for (let i = 0; i < n; i++) walls.push(BigInt(100 + i))
      const wallRefs = walls.map(id => `#${id}`).join(',')
      // Place shared property relation and shared type relation exactly `stride` rows apart.
      lines.push(`#10=IFCRELDEFINESBYPROPERTIES('0000000000000000000010',$,$,$,(${wallRefs}),#2);`)
      for (let i = 0; i < stride - 1; i++) {
        const wallId = 100 + i
        lines.push(`#${wallId}=IFCWALL('${String(wallId).padStart(22, '0')}',$,'W${i}',$,$,$,$,$);`)
      }
      lines.push(`#11=IFCRELDEFINESBYTYPE('0000000000000000000011',$,$,$,(${wallRefs}),#5);`)
      for (let i = stride - 1; i < n; i++) {
        const wallId = 100 + i
        lines.push(`#${wallId}=IFCWALL('${String(wallId).padStart(22, '0')}',$,'W${i}',$,$,$,$,$);`)
      }
      // Add N + 50 unrelated relationships so property-lookup takes the indexed `owners` path.
      for (let i = 0; i < n + 50; i++) {
        const dummyId = 10_000 + i
        const relId = 20_000 + i
        lines.push(`#${dummyId}=IFCWALL('${String(dummyId).padStart(22, '0')}',$,'U${i}',$,$,$,$,$);`)
        lines.push(`#${relId}=IFCRELDEFINESBYPROPERTIES('${String(relId).padStart(22, '0')}',$,$,$,(#${dummyId}),#6);`)
      }
      lines.push('ENDSEC;', 'END-ISO-10303-21;', '')
      const model = await runtime.open(new TextEncoder().encode(lines.join('\n')))
      try {
        const t0 = performance.now()
        const res = model.edit.setProperty({ products: walls }, 'Pset_WallCommon', 'FireRating', 'EI 90')
        const elapsedMs = performance.now() - t0
        expect(res.products).toHaveLength(n)
        expect(model.getEntities().get(1n)!.get('NominalValue')).toMatchObject({ kind: 'typed', typeName: 'IFCLABEL', values: [{ kind: 'string', value: 'EI 90' }] })
        // Previously direct-mapped stride-32 thrashing took ~840 ms; 4-way associative + split passes stay O(N) (< 300 ms).
        expect(elapsedMs).toBeLessThan(300)
      } finally { model.close() }
    }
  })
})
