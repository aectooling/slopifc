import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc, type EditValue, type IfcEntity } from '../src/index.js'

const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
type Arg = number | string | bigint | null | EditValue | Arg[]
const encode = (a: Arg): EditValue => {
  if (a === null) return { kind: 'omitted' }
  if (typeof a === 'number') return { kind: 'real64', value: a }
  if (typeof a === 'string') return { kind: 'string', value: a }
  if (typeof a === 'bigint') return { kind: 'ref', expressID: a }
  if (Array.isArray(a)) return { kind: 'list', values: a.map(encode) }
  return a
}
const word = (value: string): EditValue => ({ kind: 'enumeration', value })
const radians = (angle: number) => angle * Math.PI / 180

it.each(['gable', 'slab-relative gable', 'shed'])('preserves a hand-authored chimney through a saved %s roof edit (#227)', async kind => {
  const api = await runtime
  let model = await api.createModel({ schema: 'IFC4' })
  try {
    const edit = model.edit
    const { spatial, bodyContext } = edit.bootstrap({
      projectName: 'P', lengthPrefix: 'milli', spatial: { site: 'S', building: 'B', storey: 'Ground' },
    })
    const storeyId = edit.createStorey({ buildingId: spatial!.building, name: 'Attic', elevation: 5600 }).id
    const common = { storeyId, name: 'Roof', eaveZ: 500, thickness: 220 }
    const gable = kind !== 'shed'
    const relative = kind === 'slab-relative gable'
    const roofId = gable ? edit.createGableRoof({
      ...common, ridgeStart: [-350, 3500], ridgeEnd: [8750, 3500], span: 7800, pitchRadians: radians(40),
    }).roofId : edit.createRoof({
      ...common, outline: [[0, 0], [8000, 0], [8000, 7000], [0, 7000]],
    }).id
    if (gable) edit.updateGableRoof({ roofId, pitchRadians: radians(50) })
    const host = gable ? edit.recognizeGableRoof(roofId).slabIds[0]! : roofId
    const placement = (id: bigint) => model.getEntities().get(id)!.getRef('ObjectPlacement')!.getExpressID()
    const parent = placement(relative ? host : gable ? storeyId : roofId)
    let opening = 0n
    let first = 0n
    let last = 0n
    edit.transaction(tx => {
      const make = (type: string, ...args: Arg[]) => tx.createTyped(type, args.map(encode))
      const at = (x: number, y: number, z = 0) => make('IfcAxis2Placement3D', make('IfcCartesianPoint', [x, y, z]), null, null)
      first = make('IfcRectangleProfileDef', word('AREA'), null, null, 600, 600)
      // The shed starts flat, with its placement at the outline centre.
      // Slab axes are project Y, Z, X. Orient its cutter vertically.
      const axis = relative ? make('IfcAxis2Placement3D', make('IfcCartesianPoint', [-850, -500, 6300]),
        make('IfcDirection', [0, 1, 0]), make('IfcDirection', [0, 0, 1]))
        : gable ? at(5950, 2650) : at(1950, -850, -500)
      const solid = make('IfcExtrudedAreaSolid', first, axis,
        make('IfcDirection', [0, 0, 1]), 9000)
      const shape = make('IfcProductDefinitionShape', null, null, [
        make('IfcShapeRepresentation', bodyContext, 'Body', 'SweptSolid', [solid]),
      ])
      const local = make('IfcLocalPlacement', parent, at(0, 0))
      opening = make('IfcOpeningElement', edit.generateGlobalId(), null, 'Chimney', null, null,
        local, shape, null, word('OPENING'))
      make('IfcRelVoidsElement', edit.generateGlobalId(), null, null, null, host, opening)
      const fill = make('IfcBuildingElementProxy', edit.generateGlobalId(), null, 'Flue', null, null,
        make('IfcLocalPlacement', local, at(0, 0)), null, null, word('NOTDEFINED'))
      last = make('IfcRelFillsElement', edit.generateGlobalId(), null, null, null, opening, fill)
    })
    const reopen = async () => {
      const bytes = model.edit.save()
      model.close()
      model = await api.open(bytes)
    }
    await reopen()
    const fixed = new Set<bigint>()
    // Capture the old placement chain as well as the opening and filling.
    // A vertical shift of a long cutter can be invisible to roofAt.
    for (let at: bigint | undefined = parent; at !== undefined;) {
      fixed.add(at)
      const local: IfcEntity = model.getEntities().get(at)!
      fixed.add(local.getRef('RelativePlacement')!.getExpressID())
      at = local.getRef('PlacementRelTo')?.getExpressID()
    }
    const records = () => new TextDecoder().decode(model.edit.save()).split(/\r?\n/).filter(line => {
      const match = /^#(\d+)=/.exec(line)
      if (!match) return false
      const id = BigInt(match[1]!)
      return fixed.has(id) || (id >= first && id <= last)
    })
    const original = records()
    expect(original.length).toBeGreaterThan(10)
    const check = (angle: number) => {
      const e = model.edit
      const roof = gable ? e.recognizeGableRoof(host) : e.recognizeRoof(roofId)
      expect(roof.pitchRadians).toBeCloseTo(radians(angle), 8)
      const [hole, side] = e.roofAt({ roofId, points: [[5950, 2650], [5300, 2650]] })
      expect(hole).toBeNull()
      expect(side?.slabId).toBe(host)
      const z = 6100 + (relative && angle === 45 ? 400 : 0) + (gable ? 3050 : 2650) * Math.tan(radians(angle))
      expect(side!.underside).toBeCloseTo(z, 2)
      expect(side!.top).toBeCloseTo(z + 220 / Math.cos(radians(angle)), 2)
      expect(records()).toEqual(original)
    }
    const update = (eaveZ: number) => {
      const args = { roofId, pitchRadians: radians(45), eaveZ }
      if (gable) model.edit.updateGableRoof(args)
      else model.edit.updateRoof({ ...args, slopeDirection: [0, 1] })
    }
    check(gable ? 50 : 0)
    const before = model.edit.save()
    expect(() => update(10000)).toThrow()
    expect(model.edit.save()).toEqual(before)
    update(relative ? 900 : 500)
    check(45)
    model.edit.undo()
    check(gable ? 50 : 0)
    model.edit.redo()
    await reopen()
    check(45)
    const count = model.getEntityCount()
    for (let i = 0; i < 3; i++) update(relative ? 900 : 500)
    await reopen()
    expect(model.getEntityCount()).toBe(count)
    check(45)
    model.edit.transaction(tx => {
      tx.createTyped('IfcRelVoidsElement', [model.edit.generateGlobalId(), null, null, null, host, opening].map(encode))
    })
    const ambiguous = model.edit.save()
    expect(() => update(500)).toThrow()
    expect(model.edit.save()).toEqual(ambiguous)
  } finally { model.close() }
})
