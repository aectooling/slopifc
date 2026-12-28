import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc } from '../src/index.js'

it('edits schedule values and ordered membership, and reads current referrers', async () => {
  const rt = await createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
  const model = await rt.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
  const e = model.edit
  try {
    const ref = (expressID: bigint) => ({ kind: 'ref' as const, expressID })
    const guid = (i: number) => ({ kind: 'string' as const, value: e.generateGlobalId(new Uint8Array(16).fill(i)) })
    const time = e.createTyped('IfcTaskTime', { ScheduleDuration: { kind: 'string', value: 'PT8H' } })
    const task = (i: number) => e.createTyped('IfcTask', {
      GlobalId: guid(i), IsMilestone: { kind: 'boolean', value: false }, TaskTime: ref(time),
    })
    const parent = task(1), first = task(2), last = task(3)
    const nest = e.createTyped('IfcRelNests', {
      GlobalId: guid(4), RelatingObject: ref(parent), RelatedObjects: { kind: 'list', values: [ref(first)] },
    })
    e.setAttribute<'IfcTaskTime'>(time, 'ScheduleDuration', 'PT16H')
    expect(model.getEntities().get(time)!.getString('ScheduleDuration')).toBe('PT16H')
    const prop = e.createTyped('IfcPropertySingleValue', { Name: { kind: 'string', value: 'Code' } })
    e.setAttribute<'IfcPropertySingleValue'>(prop, 'NominalValue', {
      kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value: 'A' },
    })
    expect(model.getEntities().get(prop)!.get(2)).toMatchObject({ kind: 'typed', typeName: 'IFCLABEL' })
    const pset = (i: number) => e.createTyped('IfcPropertySet', {
      GlobalId: guid(i), Name: { kind: 'string', value: String(i) }, HasProperties: { kind: 'list', values: [ref(prop)] },
    })
    const a = pset(5), b = pset(6)
    const rel = e.createTyped('IfcRelDefinesByProperties', {
      GlobalId: guid(7), RelatedObjects: { kind: 'list', values: [ref(first)] }, RelatingPropertyDefinition: ref(a),
    })
    e.updateRelationshipMembers([{ relationship: rel, add: [b] }])
    expect(e.referrers(b)).toEqual([rel])
    expect(() => e.updateRelationshipMembers([{ relationship: rel, remove: [b, first] }])).toThrow()
    expect(e.referrers(b)).toEqual([rel])
    e.updateRelationshipMembers([{ relationship: rel, remove: [a] }])
    expect(model.getEntities().get(rel)!.get(5)).toMatchObject(ref(b))
    expect(e.referrers(time)).toEqual([parent, first, last])
    e.updateRelationshipMembers([{ relationship: nest, add: [last, last] }])
    expect(e.referrers(last)).toEqual([nest])
    expect(model.getEntities().get(nest)!.get(5)).toMatchObject({ values: [ref(first), ref(last), ref(last)] })
    e.undo()
    expect(e.referrers(last)).toEqual([])
  } finally { model.close() }
})
