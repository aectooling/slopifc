import { describe, expect, it } from 'vitest'
import { ifcAttributeIndex, ifcAttributes, ifcEntityInfo, ifcEnumerationValues } from '../src/schema/index.js'
import { EDIT_SCHEMAS } from '../src/core/schema-tables.js'

describe.each(['IFC2X3', 'IFC4', 'IFC4X3_ADD2'])('schema inspection in %s', schema => {
  const old = schema === 'IFC2X3'
  const latest = schema === 'IFC4X3_ADD2'

  it('answers schema migration questions without a model', () => {
    expect(ifcAttributes('ifcmaterial', schema)?.map(a => a.name))
      .toEqual(old ? ['Name'] : ['Name', 'Description', 'Category'])
    const stairs = ifcEntityInfo('IfcStairFlight', schema)
    expect(stairs?.supertype).toBe(latest ? 'IFCBUILTELEMENT' : 'IFCBUILDINGELEMENT')
    expect(stairs?.attributes[1]).toMatchObject({ name: 'OwnerHistory', optional: !old, kind: 'entity' })
    expect(stairs?.attributes[8]?.name).toBe(old ? 'NumberOfRiser' : 'NumberOfRisers')
    expect(ifcAttributes('IfcRoad', schema)?.[2]?.name).toBe(latest ? 'Name' : undefined)
    expect(ifcAttributes('IfcWindowStyle', schema)?.[11]?.name).toBe(latest ? undefined : 'Sizeable')
  })

  it('distinguishes empty, abstract, and unknown declarations', () => {
    expect(ifcEntityInfo('IfcRoot', schema)).toMatchObject({ abstract: true, supertype: null })
    expect(ifcAttributes('IfcRepresentationItem', schema)).toEqual([])
    expect(ifcAttributes('IfcNotAnEntity', schema)).toBeUndefined()
    expect(ifcAttributes('IfcRoot', 'IFC1')).toBeUndefined()
  })

  it('resolves inherited derived slots, enumeration names, and aggregate elements', () => {
    const unit = ifcAttributes('IfcSIUnit', schema)
    expect(unit?.[0]).toMatchObject({ name: 'Dimensions', derived: true, optional: false })
    expect(unit?.[2]).toMatchObject({ typeName: 'IfcSIPrefix', kind: 'enumeration', optional: true })
    expect(ifcEnumerationValues(unit![2]!.typeName, schema)).toContain('MILLI')
    expect(ifcAttributes('IfcSite', schema)?.[9]).toMatchObject({
      typeName: 'IfcCompoundPlaneAngleMeasure', kind: 'integer',
      aggregates: [{ kind: 'list', lower: 3, upper: 4, unique: false }],
    })
    expect(ifcAttributes('IfcGrid', schema)?.[7]).toMatchObject({
      typeName: 'IfcGridAxis', kind: 'entity', aggregates: [{ kind: 'list', lower: 1, upper: null, unique: true }],
    })
    if (!old) expect(ifcAttributes('IfcCartesianPointList3D', schema)?.[0]).toMatchObject({
      typeName: 'IfcLengthMeasure', kind: 'number',
      aggregates: [{ kind: 'list', lower: 1, upper: null }, { kind: 'list', lower: 3, upper: 3 }],
    })
  })

  it('agrees with every generated edit slot and resolves each aggregate', () => {
    const entities = EDIT_SCHEMAS[schema]!.entities
    for (const name of Object.keys(entities)) {
      const info = ifcEntityInfo(name, schema)!
      for (const [slot, field] of info.attributes.entries()) {
        if (ifcAttributeIndex(name, field.name, schema) !== slot) throw new Error(`${name}.${field.name} is out of order`)
        if (field.kind === 'aggregate') throw new Error(`${name}.${field.name} has no element type`)
      }
    }
  })
})

it.each([['IFC2X3TC1', 'IFC2X3'], ['ifc4add2', 'IFC4'], ['IFC4ADD2TC1', 'IFC4']])(
  'resolves the %s schema alias', (alias, release) => {
    expect(ifcEntityInfo('ifcroot', alias)).toEqual(ifcEntityInfo('IfcRoot', release))
  },
)

it.each([['ıfcwall', 'IfcWall'], ['IFCſITE', 'IfcSite']])(
  'rejects %s before Unicode uppercase conversion', (lookalike, valid) => {
    expect(ifcEntityInfo(valid)?.name).toBe(valid.toUpperCase())
    expect(ifcEntityInfo(lookalike)).toBeUndefined()
    expect(ifcAttributes(lookalike)).toBeUndefined()
  },
)

it('uses exact releases for inspection while preserving legacy IFC4X3 prefix matching', () => {
  expect(ifcEntityInfo('IfcWall', 'ıfc4')).toBeUndefined()
  expect(ifcAttributeIndex('IfcRoad', 'Name', 'IFC4X3_DEV')).toBe(2)
  expect(ifcEntityInfo('IfcRoad', 'IFC4X3_DEV')).toBeUndefined()
  expect(ifcAttributes('IfcRoad', 'IFC4X3_DEV')).toBeUndefined()
  expect(ifcAttributes('IfcRoad', 'IFC4X3_ADD2')?.[2]?.name).toBe('Name')
})
