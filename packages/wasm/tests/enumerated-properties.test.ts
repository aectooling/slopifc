import { execFile } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
import { expect, it } from 'vitest'
import { createSlopIfc, type EditValue } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const text = (value: string) => ({ kind: 'string', value }) as const
const ref = (expressID: bigint) => ({ kind: 'ref', expressID }) as const
const list = (values: EditValue[]) => ({ kind: 'list', values }) as const
const label = (value: string) => ({ kind: 'typed', name: 'IFCLABEL', value: text(value) }) as const
const set = 'Pset_WallCommon'

it('selects a Status on a newly authored shared wall set (#242)', async () => {
  const slop = await createSlopIfc({ wasmBinary })
  const model = await slop.createModel({ schema: 'IFC4' })
  const edit = model.edit
  try {
    const storeyId = edit.bootstrap({ projectName: 'P', spatial: { site: 'S', building: 'B', storey: 'G' } }).spatial!.storey
    const wall = (y: number) => edit.createWall({ storeyId, start: [0, y], end: [5, y], baseZ: 0, thickness: 0.2, height: 3, name: `Wall ${y}` }).wallId
    const one = wall(0), two = wall(2)
    edit.transaction(tx => {
      const names = tx.createTyped('IfcPropertyEnumeration', {
        Name: text('PEnum_ElementStatus'), EnumerationValues: list(['NEW', 'EXISTING', 'DEMOLISH', 'TEMPORARY'].map(label)),
      })
      const status = tx.createTyped('IfcPropertyEnumeratedValue', {
        Name: text('Status'), Description: text('phase'), EnumerationValues: list([label('EXISTING')]), EnumerationReference: ref(names),
      })
      const pset = tx.createTyped('IfcPropertySet', { GlobalId: text(edit.generateGlobalId()), Name: text(set), HasProperties: list([ref(status)]) })
      tx.createTyped('IfcRelDefinesByProperties', {
        GlobalId: text(edit.generateGlobalId()), RelatedObjects: list([ref(one), ref(two)]), RelatingPropertyDefinition: ref(pset),
      })
    })
    const original = model.findPropertyByName(two, set, 'Status')!
    const selected = () => model.findPropertyByName(one, set, 'Status')!
    const revision = edit.getRevision()
    expect(() => edit.setProperty(one, set, 'Status', 'demolish')).toThrow(/Enumeration|invalid_value/i)
    expect(() => edit.setProperty(one, set, 'Status', 'NEW', { convert: true, valueType: 'IFCTEXT' })).toThrow()
    expect(edit.getRevision()).toBe(revision)
    expect(selected()).toEqual(original)
    const result = edit.setProperty(one, set, 'Status', 'DEMOLISH')
    expect(result.products[0]).toMatchObject({ expressID: one, propertySet: selected().propertySet, property: selected().property })
    expect(selected().propertySet).not.toBe(original.propertySet)
    expect(selected().property).not.toBe(original.property)
    expect(model.findPropertyByName(two, set, 'Status')).toEqual(original)
    edit.undo()
    expect(selected()).toEqual(original)
    edit.redo()
    edit.setProperty(one, set, 'Status', 'DEMOLISH', { convert: true, valueType: 'IFCLABEL' })
    const reopened = await slop.open(edit.save())
    try {
      const status = (id: bigint) => reopened.getEntities().get(reopened.findPropertyByName(id, set, 'Status')!.property)!
      expect(status(one).getTypeName()).toBe('IFCPROPERTYENUMERATEDVALUE')
      expect(status(one).getString('Description')).toBe('phase')
      expect(status(one).get('EnumerationReference')).toEqual(status(two).get('EnumerationReference'))
      expect(status(one).get('EnumerationValues')).toEqual({ kind: 'list', values: [{ kind: 'typed', typeName: 'IFCLABEL', values: [text('DEMOLISH')] }] })
      expect(status(two).get('EnumerationValues')).toMatchObject({ values: [{ values: [text('EXISTING')] }] })
    } finally { reopened.close() }
  } finally { model.close() }
})

it('keeps local and worker sessions atomic through save, undo and redo', async () => {
  const fixture = fileURLToPath(new URL('./fixtures/enumerated-properties.mjs', import.meta.url))
  await promisify(execFile)('bun', [fixture], { timeout: 30_000 })
}, 35_000)
