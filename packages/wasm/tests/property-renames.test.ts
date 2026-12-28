import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc } from '../src/index.js'

it.each(['IFC4', 'IFC4X3_ADD2'] as const)('checks final shared property and set names in %s', async schema => {
  const rt = await createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
  const model = await rt.createModel({ schema, timestamp: '2026-01-01T00:00:00Z' })
  const e = model.edit
  try {
    const ref = (expressID: bigint) => ({ kind: 'ref' as const, expressID })
    const list = (...ids: bigint[]) => ({ kind: 'list' as const, values: ids.map(ref) })
    const str = (value: string) => ({ kind: 'string' as const, value })
    const guid = (i: number) => str(e.generateGlobalId(new Uint8Array(16).fill(i)))
    const wall = e.createTyped('IfcWall', { GlobalId: guid(1) })
    const prop = (name: string) => e.createTyped('IfcPropertySingleValue', { Name: str(name) })
    const a = prop('A'), b = prop('B'), c = prop('C')
    const first = e.createTyped('IfcPropertySet', { GlobalId: guid(2), Name: str('One'), HasProperties: list(a, b) })
    const second = e.createTyped('IfcPropertySet', { GlobalId: guid(3), Name: str('Two'), HasProperties: list(a, c) })
    const rel = e.createTyped('IfcRelDefinesByProperties', {
      GlobalId: guid(4), RelatedObjects: list(wall), RelatingPropertyDefinition: ref(first),
    })
    e.updateRelationshipMembers([{ relationship: rel, add: [second] }])
    const rename = (expressID: bigint, value: string) => ({ expressID, name: 'Name' as const, value })
    const revision = e.getRevision()
    expect(() => e.setAttribute<'IfcPropertySingleValue'>(a, 'Name', 'C')).toThrowError(expect.objectContaining({ code: 'duplicate_property' }))
    expect(() => e.setAttribute<'IfcPropertySet'>(first, 'Name', 'Two')).toThrowError(expect.objectContaining({ code: 'duplicate_set_name' }))
    expect(e.getRevision()).toBe(revision)
    const names = () => [a, b, first, second].map(id => model.getEntities().get(id)!.getString('Name'))
    e.setAttributes([rename(a, 'B'), rename(b, 'A'), rename(first, 'Two'), rename(second, 'One')])
    expect(names()).toEqual(['B', 'A', 'Two', 'One'])
    expect(() => e.setAttributes([rename(wall, 'Other'), rename(a, 'C')])).toThrowError(expect.objectContaining({ requestIndex: 1 }))
    expect(e.getRevision()).toBe(revision + 1n)
    expect(model.getEntities().get(wall)!.getString('Name')).toBeUndefined()
    e.undo()
    expect(names()).toEqual(['A', 'B', 'One', 'Two'])
  } finally { model.close() }
})
