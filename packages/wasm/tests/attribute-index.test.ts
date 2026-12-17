import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { createSlopIfc, ifcAttributeIndex } from '../src/index.js'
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
