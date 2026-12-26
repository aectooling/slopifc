import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { createSlopIfc } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

const concatChunks = (chunks: readonly Uint8Array[]) => {
  const total = chunks.reduce((sum, c) => sum + c.length, 0)
  const out = new Uint8Array(total)
  let offset = 0
  for (const chunk of chunks) {
    out.set(chunk, offset)
    offset += chunk.length
  }
  return out
}

const countType = (text: string, type: string) => text.split(`=${type}(`).length - 1

async function mergeAndValidate(targetBytes: Uint8Array, donorBytes: Uint8Array) {
  const runtime = await createSlopIfc({ wasmBinary })
  const [target, donor] = await Promise.all([
    runtime.openSession(targetBytes, { worker: false }),
    runtime.openSession(donorBytes, { worker: false }),
  ])
  try {
    const plan = await target.planTransform({ kind: 'merge', donor })
    try {
      if (plan.conflict !== null) {
        return { conflict: plan.conflict, outputRows: plan.outputRows, text: null as string | null }
      }
      const chunks: Uint8Array[] = []
      await target.writeTransform(plan, chunk => { chunks.push(chunk.slice()) })
      const out = concatChunks(chunks)
      const reopened = await runtime.openSession(out, { worker: false })
      try {
        const report = await reopened.validate()
        expect(report.verdict).not.toBe('invalid')
        if (report.format_version === 2) {
          expect(report.counts.error_findings).toBe(0)
        } else {
          expect(report.diagnostics.filter(d => d.code !== 110 && d.severity === 'error')).toEqual([])
        }
      } finally {
        await reopened.dispose()
      }
      return { conflict: null, outputRows: plan.outputRows, text: new TextDecoder().decode(out) }
    } finally {
      await plan.release()
    }
  } finally {
    await target.dispose()
    await donor.dispose()
  }
}

const makeUnitFile = (what: string, units: string, extra = '') => new TextEncoder().encode(
  `ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n` +
  `#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((${units}));\n` +
  `#4=IFCAXIS2PLACEMENT3D(#6,$,$);#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);\n` +
  `#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);#21=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);${units.includes('#22') ? '#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);' : ''}\n` +
  extra +
  `#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n` +
  `#13=IFCRELAGGREGATES('${what}000000000000000000013',$,$,$,#1,(#10));#14=IFCDOOR('${what}000000000000000000014',$,'Door',$,$,#7,$,$,2100.,900.,.DOOR.,.SINGLE_SWING_LEFT.,$);\n` +
  `#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('${what}000000000000000000015',$,$,$,(#14),#10);ENDSEC;END-ISO-10303-21;\n`,
)

describe('merge unit union and conflict diagnostics (#249)', () => {
  it('checks offset direction and cancellation before combining implicit temperatures', async () => {
    const reading = "#40=IFCPROPERTYSINGLEVALUE('T',$,IFCTHERMODYNAMICTEMPERATUREMEASURE(300.),$);\n"
    const model = (tag: string, base: string, ...shifts: string[]) => {
      let unit = 30
      let rows = `#30=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,$,.${base}.);\n`
      if (shifts.length) rows += '#29=IFCDIMENSIONALEXPONENTS(0,0,0,0,1,0,0);\n'
      for (const shift of shifts) {
        rows += `#${unit + 1}=IFCMEASUREWITHUNIT(IFCTHERMODYNAMICTEMPERATUREMEASURE(1.),#${unit});\n` +
          `#${unit + 2}=IFCCONVERSIONBASEDUNITWITHOFFSET(#29,.THERMODYNAMICTEMPERATUREUNIT.,'Shift ${unit + 2}',#${unit + 1},${shift});\n`
        unit += 2
      }
      return makeUnitFile(tag, `#20,#${unit}`, rows + reading)
    }
    const celsius = model('1', 'DEGREE_CELSIUS')
    const cancelled = model('2', 'DEGREE_CELSIUS', '2.E18', '-2.E18')
    for (const [left, right, compatible] of [
      [celsius, model('2', 'KELVIN', '-273.15'), true],
      [celsius, model('2', 'KELVIN', '273.15'), false],
      [celsius, model('2', 'KELVIN', '0.'), false],
      [celsius, cancelled, true],
      [model('1', 'KELVIN', '-256.'), cancelled, false],
      [model('1', 'KELVIN', '-273.150000000000001'), cancelled, false],
    ] as const) {
      for (const [a, b] of [[left, right], [right, left]] as const) {
        const result = await mergeAndValidate(a, b)
        if (compatible) {
          expect(result.conflict).toBeNull()
          expect(countType(result.text!, 'IFCPROPERTYSINGLEVALUE')).toBe(2)
          expect(result.text!.split('IFCTHERMODYNAMICTEMPERATUREMEASURE(300.),$')).toHaveLength(3)
        } else {
          expect(result.conflict).toMatchObject({ kind: 'incompatible_units', role: 'THERMODYNAMICTEMPERATUREUNIT' })
        }
      }
    }
  })

  it('merges files whose unit lists differ in length when no unit contradicts', async () => {
    for (const [a, b, expectedUnits] of [
      ['#20,#21', '#20,#21', 2],
      ['#20,#21', '#21,#20', 2],
      ['#20,#21,#22', '#20,#21', 3],
      ['#20,#21', '#20,#21,#22', 3],
    ] as const) {
      const res = await mergeAndValidate(makeUnitFile('1', a), makeUnitFile('2', b))
      expect(res.conflict).toBeNull()
      expect(res.text).not.toBeNull()
      expect(countType(res.text!, 'IFCUNITASSIGNMENT')).toBe(1)
      expect(countType(res.text!, 'IFCSIUNIT')).toBe(expectedUnits)
    }
  })

  it('reuses a density enumeration when a component is assigned last, first or only on one side', async () => {
    const extra =
      '#23=IFCDERIVEDUNITELEMENT(#22,1);\n' +
      '#24=IFCDERIVEDUNITELEMENT(#20,-3);\n' +
      '#25=IFCDERIVEDUNIT((#23,#24),.MASSDENSITYUNIT.,$);\n' +
      "#41=IFCPROPERTYENUMERATION('Density',(IFCMASSDENSITYMEASURE(700.)),#25);\n"
    const a = makeUnitFile('1', '#25,#20,#22', extra)
    const b = makeUnitFile('2', '#22,#20,#25', extra)
    const subset = makeUnitFile('2', '#20,#25', extra + '#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n')
    for (const [target, donor] of [[a, b], [b, a], [a, subset], [subset, a]] as const) {
      const res = await mergeAndValidate(target, donor)
      expect(res.conflict).toBeNull()
      expect(countType(res.text!, 'IFCSIUNIT')).toBe(3)
      expect(countType(res.text!, 'IFCDERIVEDUNIT')).toBe(1)
      expect(countType(res.text!, 'IFCPROPERTYENUMERATION')).toBe(1)
      expect(res.text).toContain("=IFCPROPERTYENUMERATION('Density',(IFCMASSDENSITYMEASURE(700.)),#25)")
    }
  })

  it('names the conflicting UnitType and catches omitted-unit measures and quantities', async () => {
    // 1. Contradicting LENGTHUNIT (mm vs m).
    const donorMetre = new TextEncoder().encode(
      `ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n` +
      `#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#20,#21));\n` +
      `#4=IFCAXIS2PLACEMENT3D(#6,$,$);#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);\n` +
      `#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#21=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);\n` +
      `#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n` +
      `#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));ENDSEC;END-ISO-10303-21;\n`,
    )
    const lengthConflict = await mergeAndValidate(makeUnitFile('1', '#20,#21,#22'), donorMetre)
    expect(lengthConflict.conflict).not.toBeNull()
    expect(lengthConflict.conflict!.kind).toBe('incompatible_units')
    expect(lengthConflict.conflict!.role).toBe('LENGTHUNIT')

    // 2. Donor omits MASSUNIT while using unitless IFCMASSMEASURE -> refused with role MASSUNIT.
    const donorUnitlessMass = makeUnitFile(
      '2', '#20,#21',
      "#30=IFCPROPERTYSINGLEVALUE('Weight',$,IFCMASSMEASURE(42.),$);\n" +
      "#31=IFCPROPERTYSET('2000000000000000000031',$,'Pset_Mass',$,(#30));\n" +
      "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);\n",
    )
    const massConflict = await mergeAndValidate(makeUnitFile('1', '#20,#21,#22'), donorUnitlessMass)
    expect(massConflict.conflict).not.toBeNull()
    expect(massConflict.conflict!.kind).toBe('incompatible_units')
    expect(massConflict.conflict!.role).toBe('MASSUNIT')
    expect(massConflict.conflict!.side).toBe('donor')

    // 3. Donor omits MASSUNIT while using unitless IfcQuantityWeight -> refused with role MASSUNIT.
    const donorUnitlessQty = makeUnitFile(
      '2', '#20,#21',
      "#30=IFCQUANTITYWEIGHT('NetWeight',$,$,42.,$);\n" +
      "#31=IFCELEMENTQUANTITY('2000000000000000000031',$,'Qto_Mass',$,$,(#30));\n" +
      "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);\n",
    )
    const qtyConflict = await mergeAndValidate(makeUnitFile('1', '#20,#21,#22'), donorUnitlessQty)
    expect(qtyConflict.conflict).not.toBeNull()
    expect(qtyConflict.conflict!.kind).toBe('incompatible_units')
    expect(qtyConflict.conflict!.role).toBe('MASSUNIT')

    // 4. Donor omits MASSUNIT but sets an explicit Unit on the property -> succeeds.
    const donorExplicitMass = makeUnitFile(
      '2', '#20,#21',
      "#29=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);\n" +
      "#30=IFCPROPERTYSINGLEVALUE('Weight',$,IFCMASSMEASURE(42000.),#29);\n" +
      "#31=IFCPROPERTYSET('2000000000000000000031',$,'Pset_Mass',$,(#30));\n" +
      "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);\n",
    )
    const explicitOk = await mergeAndValidate(makeUnitFile('1', '#20,#21,#22'), donorExplicitMass)
    expect(explicitOk.conflict).toBeNull()
  })
})

describe('merge material and surface style deduplication (#248)', () => {
  it('matches an existing usage through equal copies of its set and material', async () => {
    const model = (tag: string, offset: string, copies: string) => makeUnitFile(tag, '#20',
      copies +
      "#50=IFCMATERIAL('Oak',$,'wood');#51=IFCMATERIALLAYER(#50,0.1,$,$,$,$,$);#52=IFCMATERIALLAYERSET((#51),'Panel',$);\n" +
      `#53=IFCMATERIALLAYERSETUSAGE(#52,.AXIS2.,.POSITIVE.,${offset},$);\n` +
      `#55=IFCRELASSOCIATESMATERIAL('${tag}000000000000000000055',$,$,$,(#14),#53);\n`,
    )
    const target = model('1', '0.2',
      "#40=IFCMATERIAL('Oak',$,'wood');#41=IFCMATERIALLAYER(#40,0.1,$,$,$,$,$);#42=IFCMATERIALLAYERSET((#41),'Panel',$);\n" +
      '#43=IFCMATERIALLAYERSETUSAGE(#42,.AXIS2.,.POSITIVE.,0.1,$);\n' +
      "#44=IFCWALL('1000000000000000000044',$,'Wall A',$,$,#7,$,$,$);\n" +
      "#45=IFCRELASSOCIATESMATERIAL('1000000000000000000045',$,$,$,(#44),#43);\n")
    for (const [offset, usages] of [['0.2', 2], ['0.3', 3]] as const) {
      const res = await mergeAndValidate(target, model('2', offset, ''))
      expect(res.conflict).toBeNull()
      expect(countType(res.text!, 'IFCMATERIAL')).toBe(2)
      expect(countType(res.text!, 'IFCMATERIALLAYERSET')).toBe(2)
      expect(countType(res.text!, 'IFCMATERIALLAYERSETUSAGE')).toBe(usages)
      expect(res.text).toContain('#53=IFCMATERIALLAYERSETUSAGE(#52,.AXIS2.,.POSITIVE.,0.2,$);')
    }
  })

  it('matches Ash and Oak slabs independently when their RGBA values are identical', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const build = async (name: string, finishes: string[]) => {
      const model = await runtime.createModel({ schema: 'IFC4', timestamp: '2026-01-01T00:00:00Z' })
      try {
        const { spatial } = model.edit.bootstrap({ projectName: name, spatial: { site: 'S', building: 'B', storey: name } })
        for (const [i, finish] of finishes.entries()) {
          model.edit.createSlab({
            storeyId: spatial!.storey,
            outline: [[0, 0], [1, 0], [1, 1], [0, 1]],
            baseZ: i,
            thickness: 0.2,
            name: finish,
            bodyRgba: [0.8, 0.7, 0.6, 1],
            bodyStyleName: finish,
          })
        }
        return model.edit.save()
      } finally {
        model.close()
      }
    }
    const a = await build('House', ['Ash', 'Oak'])
    const b = await build('Stairs', ['Oak', 'Ash'])
    for (const [target, donor] of [[a, b], [b, a]] as const) {
      const res = await mergeAndValidate(target, donor)
      expect(res.conflict).toBeNull()
      expect(countType(res.text!, 'IFCSLAB')).toBe(4)
      expect(countType(res.text!, 'IFCSURFACESTYLE')).toBe(2)
      expect(res.text).toContain("=IFCSURFACESTYLE('Ash',")
      expect(res.text).toContain("=IFCSURFACESTYLE('Oak',")
    }
  })

  it('writes equal materials, surface styles, and colours once across merged models', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const stamp = '2026-01-01T00:00:00Z'
    const files = await Promise.all(['House', 'Stairs'].map(async name => {
      const model = await runtime.createModel({ schema: 'IFC4', timestamp: stamp })
      try {
        const { spatial } = model.edit.bootstrap({ projectName: name, spatial: { site: 'S', building: 'B', storey: name } })
        const slab = model.edit.createSlab({
          storeyId: spatial!.storey,
          outline: [[0, 0], [1, 0], [1, 1], [0, 1]],
          baseZ: 0,
          thickness: 0.2,
          name,
          bodyRgba: [0.8, 0.7, 0.6, 1],
          bodyStyleName: 'Oak',
        }).id
        model.edit.transaction(tx => {
          const oak = tx.createTyped('IfcMaterial', [{ kind: 'string', value: 'Oak' }, { kind: 'omitted' }, { kind: 'string', value: 'wood' }])
          tx.createTyped('IfcRelAssociatesMaterial', [
            { kind: 'string', value: model.edit.generateGlobalId() },
            { kind: 'omitted' }, { kind: 'omitted' }, { kind: 'omitted' },
            { kind: 'list', values: [{ kind: 'ref', expressID: slab }] },
            { kind: 'ref', expressID: oak },
          ])
        })
        return model.edit.save()
      } finally {
        model.close()
      }
    }))

    const res = await mergeAndValidate(files[0]!, files[1]!)
    expect(res.conflict).toBeNull()
    expect(res.text).not.toBeNull()
    expect(countType(res.text!, 'IFCBUILDINGSTOREY')).toBe(2)
    expect(countType(res.text!, 'IFCSIUNIT')).toBe(4)
    expect(countType(res.text!, 'IFCMATERIAL')).toBe(1)
    expect(countType(res.text!, 'IFCSURFACESTYLE')).toBe(1)
    expect(countType(res.text!, 'IFCCOLOURRGB')).toBe(1)
  })

  it('keeps materials separate when IfcMaterialProperties differ while still deduplicating equal styles', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const stamp = '2026-01-01T00:00:00Z'
    const build = async (name: string, density: number, rgba: [number, number, number, number]) => {
      const model = await runtime.createModel({ schema: 'IFC4', timestamp: stamp })
      try {
        const { spatial } = model.edit.bootstrap({ projectName: name, spatial: { site: 'S', building: 'B', storey: name } })
        const slab = model.edit.createSlab({
          storeyId: spatial!.storey,
          outline: [[0, 0], [1, 0], [1, 1], [0, 1]],
          baseZ: 0,
          thickness: 0.2,
          name,
          bodyRgba: rgba,
          bodyStyleName: 'Oak',
        }).id
        model.edit.transaction(tx => {
          const oak = tx.createTyped('IfcMaterial', [{ kind: 'string', value: 'Oak' }, { kind: 'omitted' }, { kind: 'string', value: 'wood' }])
          const prop = tx.createTyped('IfcPropertySingleValue', [
            { kind: 'string', value: 'MassDensity' },
            { kind: 'omitted' },
            { kind: 'typed', name: 'IfcRatioMeasure', value: { kind: 'real64', value: density } },
            { kind: 'omitted' },
          ])
          tx.createTyped('IfcMaterialProperties', [
            { kind: 'string', value: 'Pset_MaterialCommon' },
            { kind: 'omitted' },
            { kind: 'list', values: [{ kind: 'ref', expressID: prop }] },
            { kind: 'ref', expressID: oak },
          ])
          tx.createTyped('IfcRelAssociatesMaterial', [
            { kind: 'string', value: model.edit.generateGlobalId() },
            { kind: 'omitted' }, { kind: 'omitted' }, { kind: 'omitted' },
            { kind: 'list', values: [{ kind: 'ref', expressID: slab }] },
            { kind: 'ref', expressID: oak },
          ])
        })
        return model.edit.save()
      } finally {
        model.close()
      }
    }

    const a = await build('House', 700, [0.8, 0.7, 0.6, 1])
    const bSame = await build('Stairs', 700, [0.8, 0.7, 0.6, 1])
    const bDiffProp = await build('Stairs', 701, [0.8, 0.7, 0.6, 1])
    const bDiffColour = await build('Stairs', 700, [0.81, 0.7, 0.6, 1])

    const resSame = await mergeAndValidate(a, bSame)
    expect(resSame.conflict).toBeNull()
    expect(countType(resSame.text!, 'IFCMATERIAL')).toBe(1)
    expect(countType(resSame.text!, 'IFCMATERIALPROPERTIES')).toBe(1)
    expect(countType(resSame.text!, 'IFCSURFACESTYLE')).toBe(1)
    expect(countType(resSame.text!, 'IFCCOLOURRGB')).toBe(1)

    const resDiffProp = await mergeAndValidate(a, bDiffProp)
    expect(resDiffProp.conflict).toBeNull()
    expect(countType(resDiffProp.text!, 'IFCMATERIAL')).toBe(2)
    expect(countType(resDiffProp.text!, 'IFCMATERIALPROPERTIES')).toBe(2)
    expect(countType(resDiffProp.text!, 'IFCSURFACESTYLE')).toBe(1)
    expect(countType(resDiffProp.text!, 'IFCCOLOURRGB')).toBe(1)

    const resDiffColour = await mergeAndValidate(a, bDiffColour)
    expect(resDiffColour.conflict).toBeNull()
    expect(countType(resDiffColour.text!, 'IFCMATERIAL')).toBe(1)
    expect(countType(resDiffColour.text!, 'IFCMATERIALPROPERTIES')).toBe(1)
    expect(countType(resDiffColour.text!, 'IFCSURFACESTYLE')).toBe(2)
    expect(countType(resDiffColour.text!, 'IFCCOLOURRGB')).toBe(2)
  })
})
