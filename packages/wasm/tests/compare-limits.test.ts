import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { createSlopIfc } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

function buildWallsIfc(count: number, xdim = '4.'): Uint8Array {
  const lines: string[] = [
    'ISO-10303-21;',
    'HEADER;',
    "FILE_DESCRIPTION(('ViewDefinition [DesignTransferView]'),'2;1');",
    "FILE_NAME('cmp.ifc','2026-01-01T00:00:00',(''),(''),'','','');",
    "FILE_SCHEMA(('IFC4'));",
    'ENDSEC;',
    'DATA;',
    "#1=IFCPROJECT('0Cmp000000000000000001',#2,'P',$,$,$,$,(#20),#10);",
    '#2=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,1700000000);',
    "#3=IFCPERSONANDORGANIZATION(#5,#6,$);#4=IFCAPPLICATION(#6,'1','cmp','cmp');#5=IFCPERSON($,'U',$,$,$,$,$,$);#6=IFCORGANIZATION($,'O',$,$,$);",
    '#10=IFCUNITASSIGNMENT((#11,#12,#13));',
    '#11=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);',
    '#12=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);',
    '#13=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);',
    "#20=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#21,$);",
    '#21=IFCAXIS2PLACEMENT3D(#22,$,$);',
    '#22=IFCCARTESIANPOINT((0.,0.,0.));',
    '#23=IFCDIRECTION((0.,0.,1.));',
    "#30=IFCSITE('0Cmp000000000000000030',#2,'Site',$,$,#31,$,$,.ELEMENT.,$,$,$,$,$);",
    '#31=IFCLOCALPLACEMENT($,#21);',
    "#32=IFCRELAGGREGATES('0Cmp000000000000000032',#2,$,$,#1,(#30));",
    "#40=IFCBUILDINGSTOREY('0Cmp000000000000000040',#2,'L1',$,$,#41,$,$,.ELEMENT.,0.);",
    '#41=IFCLOCALPLACEMENT(#31,#21);',
    "#42=IFCRELAGGREGATES('0Cmp000000000000000042',#2,$,$,#30,(#40));",
  ]
  const wallIds: string[] = []
  for (let k = 1; k <= count; k++) {
    const b = 100 + 10 * k
    const guid = `0Cmp${String(b).padStart(18, '0')}`
    lines.push(`#${b + 4}=IFCCARTESIANPOINT((${k}.,0.,0.));`)
    lines.push(`#${b + 3}=IFCAXIS2PLACEMENT3D(#${b + 4},$,$);`)
    lines.push(`#${b + 1}=IFCLOCALPLACEMENT(#41,#${b + 3});`)
    lines.push(`#${b + 7}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,${xdim},0.3);`)
    lines.push(`#${b + 6}=IFCEXTRUDEDAREASOLID(#${b + 7},#21,#23,3.);`)
    lines.push(`#${b + 5}=IFCSHAPEREPRESENTATION(#20,'Body','SweptSolid',(#${b + 6}));`)
    lines.push(`#${b + 2}=IFCPRODUCTDEFINITIONSHAPE($,$,(#${b + 5}));`)
    lines.push(`#${b}=IFCWALL('${guid}',#2,'Wall ${k}',$,$,#${b + 1},#${b + 2},$,$);`)
    wallIds.push(`#${b}`)
  }
  lines.push(`#50=IFCRELCONTAINEDINSPATIALSTRUCTURE('0Cmp000000000000000050',#2,$,$,(${wallIds.join(',')}),#40);`)
  lines.push('ENDSEC;')
  lines.push('END-ISO-10303-21;')
  return new TextEncoder().encode(lines.join('\n') + '\n')
}

describe('compare incremental fast path (#296) and limit reporting (#239)', () => {
  it('reproduces full compare on the first fast-path call after 1 edit in 200 walls', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(buildWallsIfc(200))
    try {
      await session.setAttribute(110, 'Name', 'Renamed wall 1')
      const fast = await session.compare({ from: 'original', to: 'current' })
      const full = await session.compare({ from: 'original', to: 'current', fastPath: 'off' })
      try {
        const exec = fast.summary.execution as Record<string, unknown>
        expect(exec.fast_path).toBe(true)
        expect(Number(exec.hashed_base_rows)).toBeLessThanOrEqual(2)
        expect(await fast.contentSummary()).toBe(await full.contentSummary())
      } finally {
        await fast.release()
        await full.release()
      }
    } finally {
      await session.dispose()
    }
  })

  it('names tolerance_visits and tolerance_payload_bytes in coverage.representation.reason when exhausted', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const before = buildWallsIfc(20, '4.')
    const after = buildWallsIfc(20, '5.5')
    const byVisits = await runtime.compare({
      from: before,
      to: after,
      limits: { toleranceVisits: 20, tolerancePayloadBytes: 10_000_000 },
    })
    const byBytes = await runtime.compare({
      from: before,
      to: after,
      limits: { toleranceVisits: 10_000_000, tolerancePayloadBytes: 400 },
    })
    try {
      expect(byVisits.summary.status).toBe('partial')
      expect((byVisits.summary.execution as Record<string, unknown>).tolerance_exhausted).toBe(true)
      expect(((byVisits.summary.coverage as Record<string, unknown>).representation as Record<string, unknown>).reason).toBe('tolerance_visits')

      expect(byBytes.summary.status).toBe('partial')
      expect((byBytes.summary.execution as Record<string, unknown>).tolerance_exhausted).toBe(true)
      expect(((byBytes.summary.coverage as Record<string, unknown>).representation as Record<string, unknown>).reason).toBe('tolerance_payload_bytes')
    } finally {
      await byVisits.release()
      await byBytes.release()
    }
  })
})
