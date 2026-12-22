import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { createSlopIfc } from '../src/index.js'
import { EDIT_SCHEMAS } from '../src/core/schema-tables.js'
import { modelReadViewAccess } from '../src/core/model-access.js'
import { ifcAttributeIndex } from '../src/schema/index.js'
import { inspectEditing } from '../src/snapshot/edit-inspection.js'

describe('ifcAttributeIndex', () => {
  it('finds an attribute on the class or a supertype, by schema position', () => {
    expect(ifcAttributeIndex('IfcWall', 'Tag')).toBe(7)
    expect(ifcAttributeIndex('IFCBUILDINGELEMENTPROXY', 'Tag', 'IFC4X3_ADD2')).toBe(7)
    expect(ifcAttributeIndex('IfcFurnishingElement', 'Tag', 'IFC2X3')).toBe(7)
    expect(ifcAttributeIndex('IfcWall', 'Name')).toBe(2)
  })

  it('places IfcProxy Tag after ProxyType, and IFC4X3 has no IfcProxy', () => {
    expect(ifcAttributeIndex('IfcProxy', 'Tag', 'IFC4')).toBe(8)
    expect(ifcAttributeIndex('IfcProxy', 'Tag', 'IFC2X3')).toBe(8)
    expect(ifcAttributeIndex('IfcProxy', 'Tag', 'IFC4X3_ADD2')).toBeUndefined()
  })

  it('has no Tag on spatial elements, in any IFC4X3 spelling', () => {
    expect(ifcAttributeIndex('IfcBuildingStorey', 'Tag')).toBeUndefined()
    expect(ifcAttributeIndex('IfcSpace', 'Tag', 'IFC2X3')).toBeUndefined()
    expect(ifcAttributeIndex('IfcFacilityPartCommon', 'Tag', 'IFC4X3')).toBeUndefined()
    expect(ifcAttributeIndex('IfcFacilityPartCommon', 'Name', 'IFC4X3')).toBe(2)
  })

  it('knows nothing of an unknown class or schema', () => {
    expect(ifcAttributeIndex('IfcNotAClass', 'Tag')).toBeUndefined()
    expect(ifcAttributeIndex('IfcWall', 'Tag', 'IFC1')).toBeUndefined()
  })
})

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')

it('edit inspection lists Tag where the schema puts it, and only there', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(new TextEncoder().encode(seed.replace('ENDSEC;\nEND-ISO', `#21=IFCPROXY('0U0oF1wNT4JAc2nDVNnrpA',$,'Proxy',$,$,$,$,.PRODUCT.,'P-7');
#22=IFCWALL('1U0oF1wNT4JAc2nDVNnrpA',$,'Wall',$,$,$,$,'W-1',$);
ENDSEC;
END-ISO`)))
  try {
    await model.prepare({ render: false, metadata: { entityTypes: ['IfcWall'], attributes: ['Name'] } })
    model.enterEditing()
    const tag = (id: number) => inspectEditing(model, { expressID: id }, 0).identity.find(field => field.name === 'Tag')
    expect(tag(21)).toMatchObject({ attribute: 8, value: 'P-7' })
    expect(tag(22)).toMatchObject({ attribute: 7, value: 'W-1' })
    expect(tag(17)).toBeUndefined()
  } finally {
    model.close()
  }
})

it.each(Object.keys(EDIT_SCHEMAS))('the WASM module and the ./schema entry agree on %s', async (schema) => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel({ schema: schema as 'IFC4' })
  try {
    const { raw, handle } = modelReadViewAccess(model)
    const { entities, enums, wrappers } = raw.editSchema(handle)!
    const generated = EDIT_SCHEMAS[schema]!
    expect(entities).toEqual(generated.entities)
    expect(enums).toEqual(generated.enums)
    // The module lists the defined types a SELECT admits, so all of IfcValue.
    expect(generated.wrappers).toMatchObject(wrappers)
    expect(wrappers).toMatchObject({ IFCLABEL: 'string', IFCBOOLEAN: 'boolean', IFCLOGICAL: 'logical', IFCREAL: 'real', IFCINTEGER: 'integer' })
  } finally {
    model.close()
  }
})
