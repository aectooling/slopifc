import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { createSlopIfc, type EditValue } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

type V = string | number | bigint | null | V[] | EditValue
const encode = (v: V): EditValue =>
  v === null
    ? { kind: 'omitted' }
    : typeof v === 'string'
      ? { kind: 'string', value: v }
      : typeof v === 'number'
        ? { kind: 'real64', value: v }
        : typeof v === 'bigint'
          ? { kind: 'ref', expressID: v }
          : Array.isArray(v)
            ? { kind: 'list', values: v.map(encode) }
            : v
const word = (value: string): EditValue => ({ kind: 'enumeration', value })

const countEntities = (file: Uint8Array, types: readonly string[]) => {
  const text = new TextDecoder().decode(file)
  return Object.fromEntries(types.map(type => [type, text.split(`=IFC${type}(`).length - 1]))
}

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

const ISSUE_276_TYPES = [
  'LIGHTFIXTURE',
  'DISTRIBUTIONPORT',
  'RELCONNECTSPORTS',
  'DISTRIBUTIONCIRCUIT',
  'RELASSIGNSTOGROUP',
  'CLASSIFICATIONREFERENCE',
  'MAPCONVERSION',
  'PROJECTEDCRS',
] as const

describe('transform extract completeness (#276)', () => {
  it('retains circuits, ports, port links, classification, and map conversion for products, spatialBranches, partial, and circuit selections', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const model = await runtime.createModel({ schema: 'IFC4X3_ADD2', timestamp: '2026-01-01T00:00:00Z' })
    const ids = model.edit.bootstrap({ projectName: 'P', spatial: { site: 'S', building: 'B', storey: 'G' } })
    const id = () => model.edit.generateGlobalId()
    const { lamps, ports, circuit, site, relConnectsPorts } = model.edit.transaction(tx => {
      const make = (type: string, ...values: V[]) => tx.createTyped(type, values.map(encode))
      const lamps = [1, 2].map(n => make('IfcLightFixture', id(), null, `Lamp ${n}`, null, null, null, null, null, word('POINTSOURCE')))
      make('IfcRelContainedInSpatialStructure', id(), null, null, null, lamps, ids.spatial!.storey)
      const ports = lamps.map((lamp, i) => {
        const port = make('IfcDistributionPort', id(), null, `Port ${i + 1}`, null, null, null, null, word('SOURCEANDSINK'), word('CABLE'), word('LIGHTING'))
        make('IfcRelNests', id(), null, null, null, lamp, [port])
        return port
      })
      const relConnectsPorts = make('IfcRelConnectsPorts', id(), null, null, null, ports[0]!, ports[1]!, null)
      const circuit = make('IfcDistributionCircuit', id(), null, 'R1', null, null, null, word('LIGHTING'))
      make('IfcRelAssignsToGroup', id(), null, null, null, lamps, null, circuit)
      make('IfcRelAssociatesClassification', id(), null, null, null, lamps, make('IfcClassificationReference', null, '63.41', 'Lamps', null, null, null))
      make('IfcMapConversion', ids.modelContext, make('IfcProjectedCRS', 'EPSG:25832', null, null, null, null, null, null), 585400, 5548200, 412, 1, 0, 1)
      return { lamps, ports, circuit, site: ids.spatial!.site, relConnectsPorts }
    })

    const bytes = model.edit.save()
    model.close()

    const session = await runtime.openSession(bytes, { worker: false })
    try {
      const expectedFull = {
        LIGHTFIXTURE: 2,
        DISTRIBUTIONPORT: 2,
        RELCONNECTSPORTS: 1,
        DISTRIBUTIONCIRCUIT: 1,
        RELASSIGNSTOGROUP: 1,
        CLASSIFICATIONREFERENCE: 1,
        MAPCONVERSION: 1,
        PROJECTEDCRS: 1,
      }
      expect(countEntities(bytes, ISSUE_276_TYPES)).toEqual(expectedFull)

      // 1. Both lamps by product IDs, 2. Whole site by spatial branch, 3. Direct circuit selection.
      for (const request of [
        { kind: 'extract' as const, products: lamps },
        { kind: 'extract' as const, spatialBranches: [site] },
        { kind: 'extract' as const, products: [circuit] },
      ]) {
        const plan = await session.planTransform(request)
        try {
          expect(plan.conflict).toBeNull()
          expect(plan.ignoredIDs).toBe(0)
          expect(plan.omittedRelationships).toBe(0)
          expect(plan.omissions).toEqual([])
          const chunks: Uint8Array[] = []
          await session.writeTransform(plan, chunk => { chunks.push(chunk.slice()) })
          const out = concatChunks(chunks)
          expect(countEntities(out, ISSUE_276_TYPES)).toEqual(expectedFull)

          // Round-trip reopen & validate zero schema errors.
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
        } finally {
          await plan.release()
        }
      }

      // 4. Partial extraction (1 of 2 lamps): port link cleanly dropped & reported, circuit trimmed, map conversion kept.
      const partial = await session.planTransform({ kind: 'extract', products: [lamps[0]!] })
      try {
        expect(partial.conflict).toBeNull()
        expect(partial.omittedRelationships).toBe(1)
        expect(partial.omissions).toEqual([{
          entity: relConnectsPorts,
          keptEntity: ports[0]!,
          typeName: 'IFCRELCONNECTSPORTS',
          reason: 'excluded_endpoint',
        }])
        expect(await partial.readOmissions(0, 10)).toEqual(partial.omissions)
        const chunks: Uint8Array[] = []
        await session.writeTransform(partial, chunk => { chunks.push(chunk.slice()) })
        const out = concatChunks(chunks)
        expect(countEntities(out, ISSUE_276_TYPES)).toEqual({
          LIGHTFIXTURE: 1,
          DISTRIBUTIONPORT: 1,
          RELCONNECTSPORTS: 0,
          DISTRIBUTIONCIRCUIT: 1,
          RELASSIGNSTOGROUP: 1,
          CLASSIFICATIONREFERENCE: 1,
          MAPCONVERSION: 1,
          PROJECTEDCRS: 1,
        })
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
      } finally {
        await partial.release()
      }
    } finally {
      await session.dispose()
    }
  })

  it('retains documents, IFC2X3 port-to-element links, and reports unsupported omitted relationships', async () => {
    const ifc2x3 = new TextEncoder().encode([
      'ISO-10303-21;',
      'HEADER;',
      "FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');",
      "FILE_NAME('ifc2x3_extract.ifc','2026-01-01T00:00:00',(''),(''),'','','');",
      "FILE_SCHEMA(('IFC2X3'));",
      'ENDSEC;',
      'DATA;',
      "#1=IFCPERSON($,'U',$,$,$,$,$,$);",
      "#2=IFCORGANIZATION($,'O',$,$,$);",
      '#3=IFCPERSONANDORGANIZATION(#1,#2,$);',
      "#4=IFCAPPLICATION(#2,'1','T','T');",
      '#5=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,1700000000);',
      '#6=IFCCARTESIANPOINT((0.,0.,0.));',
      '#7=IFCAXIS2PLACEMENT3D(#6,$,$);',
      '#8=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);',
      '#9=IFCUNITASSIGNMENT((#8));',
      "#10=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#7,$);",
      "#11=IFCPROJECT('0000000000000000000011',#5,'P',$,$,$,$,(#10),#9);",
      '#12=IFCLOCALPLACEMENT($,#7);',
      "#13=IFCSITE('0000000000000000000013',#5,'S',$,$,#12,$,$,.ELEMENT.,$,$,$,$,$);",
      '#14=IFCLOCALPLACEMENT(#12,#7);',
      "#15=IFCBUILDINGSTOREY('0000000000000000000015',#5,'L1',$,$,#14,$,$,.ELEMENT.,0.);",
      "#18=IFCRELAGGREGATES('0000000000000000000018',#5,$,$,#11,(#13));",
      "#19=IFCRELAGGREGATES('0000000000000000000019',#5,$,$,#13,(#15));",
      "#21=IFCFLOWTERMINAL('0000000000000000000021',#5,'Unit 1',$,$,$,$,$);",
      "#22=IFCFLOWTERMINAL('0000000000000000000022',#5,'Unit 2',$,$,$,$,$);",
      "#23=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000023',#5,$,$,(#21,#22),#15);",
      "#24=IFCDISTRIBUTIONPORT('0000000000000000000024',#5,'P1',$,$,$,$,.SOURCE.);",
      "#25=IFCDISTRIBUTIONPORT('0000000000000000000025',#5,'P2',$,$,$,$,.SINK.);",
      "#26=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000026',#5,$,$,#24,#21);",
      "#27=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000027',#5,$,$,#25,#22);",
      "#28=IFCRELCONNECTSPORTS('0000000000000000000028',#5,$,$,#24,#25,$);",
      "#31=IFCDOCUMENTREFERENCE('manual.pdf','M-1','Manual');",
      "#32=IFCRELASSOCIATESDOCUMENT('0000000000000000000032',#5,$,$,(#21,#22),#31);",
      "#37=IFCACTOR('0000000000000000000037',#5,'Owner',$,$,#1);",
      "#38=IFCRELASSIGNSTOACTOR('0000000000000000000038',#5,$,$,(#21),$,#37,$);",
      'ENDSEC;',
      'END-ISO-10303-21;',
    ].join('\n') + '\n')

    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(ifc2x3, { worker: false })
    try {
      const plan = await session.planTransform({ kind: 'extract', products: [21, 22] })
      try {
        expect(plan.conflict).toBeNull()
        expect(plan.omittedRelationships).toBe(1)
        expect(plan.omissions).toEqual([{
          entity: 38n,
          keptEntity: 21n,
          typeName: 'IFCRELASSIGNSTOACTOR',
          reason: 'unsupported_relationship',
        }])
        const chunks: Uint8Array[] = []
        await session.writeTransform(plan, chunk => { chunks.push(chunk.slice()) })
        const out = concatChunks(chunks)
        expect(countEntities(out, ['FLOWTERMINAL', 'DISTRIBUTIONPORT', 'RELCONNECTSPORTTOELEMENT', 'RELCONNECTSPORTS', 'DOCUMENTREFERENCE', 'RELASSOCIATESDOCUMENT', 'RELASSIGNSTOACTOR'])).toEqual({
          FLOWTERMINAL: 2,
          DISTRIBUTIONPORT: 2,
          RELCONNECTSPORTTOELEMENT: 2,
          RELCONNECTSPORTS: 1,
          DOCUMENTREFERENCE: 1,
          RELASSOCIATESDOCUMENT: 1,
          RELASSIGNSTOACTOR: 0,
        })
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
      } finally {
        await plan.release()
      }
    } finally {
      await session.dispose()
    }
  })
})
