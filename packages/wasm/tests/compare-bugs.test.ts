import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { createSlopIfc, IfcInvalidArgumentError } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

/** One duct fitting whose body has boxes with the given extrusion lengths (#143). */
function buildBoxesIfc(...lengths: number[]): Uint8Array {
  const solids = lengths
    .map((l, i) => `#${20 + i}=IFCEXTRUDEDAREASOLID(#9,$,#8,${l.toFixed(6)});`)
    .join('\n')
  const refs = lengths.map((_, i) => `#${20 + i}`).join(',')
  const text = `ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCLOCALPLACEMENT($,#4);
#8=IFCDIRECTION((0.,0.,1.));
#9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.3);
${solids}
#11=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(${refs}));
#12=IFCPRODUCTDEFINITIONSHAPE($,$,(#11));
#13=IFCDUCTFITTING('0000000000000000000002',$,'Tee',$,$,#7,#12,$,$);
ENDSEC;
END-ISO-10303-21;
`
  return new TextEncoder().encode(text)
}

/** One door referencing a two-box RepresentationMap (frame + leaf, #143). */
function buildMappedDoorIfc(mapRef: 30 | 40): Uint8Array {
  const text = `ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCLOCALPLACEMENT($,#4);
#8=IFCDIRECTION((0.,0.,1.));
#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,900.,60.);
#21=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,800.,60.);
#22=IFCEXTRUDEDAREASOLID(#20,#4,#8,2100.);
#23=IFCEXTRUDEDAREASOLID(#21,#4,#8,2000.);
#24=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#22,#23));
#30=IFCREPRESENTATIONMAP(#4,#24);
#31=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1100.,60.);
#32=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1000.,60.);
#33=IFCEXTRUDEDAREASOLID(#31,#4,#8,2100.);
#34=IFCEXTRUDEDAREASOLID(#32,#4,#8,2000.);
#35=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#33,#34));
#40=IFCREPRESENTATIONMAP(#4,#35);
#50=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#6,$,$);
#51=IFCMAPPEDITEM(#${mapRef},#50);
#52=IFCSHAPEREPRESENTATION(#2,'Body','MappedRepresentation',(#51));
#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));
#54=IFCDOOR('0000000000000000000002',$,'Door',$,$,#7,#53,$,2100.,900.,$,$,$);
ENDSEC;
END-ISO-10303-21;
`
  return new TextEncoder().encode(text)
}

const minimalProjectIfc = new TextEncoder().encode(
  `ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);ENDSEC;END-ISO-10303-21;\n`,
)

describe('compare multi-item shape changes (#143)', () => {
  it('reports changed with representation when 2 or 3 boxes of one shape change', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const cases: Array<{ name: string; from: number[]; to: number[] }> = [
      { name: 'one box of three is longer', from: [1, 2, 3], to: [1, 2, 4] },
      { name: 'two boxes of three are longer', from: [1, 2, 3], to: [1, 5, 4] },
      { name: 'all three boxes are longer', from: [1, 2, 3], to: [4, 5, 6] },
      { name: 'a box more', from: [1, 2], to: [1, 2, 3] },
      { name: 'one longer, one more', from: [1, 2], to: [1, 3, 4] },
      { name: 'reordered two within tolerance plus one changed', from: [1, 2, 3], to: [2.000001, 1.000001, 5] },
      { name: 'multiplicity mismatch within tolerance', from: [1, 1, 2], to: [1.000001, 2.000001, 2.000002] },
    ]

    for (const tc of cases) {
      const report = await runtime.compare({ from: buildBoxesIfc(...tc.from), to: buildBoxesIfc(...tc.to) })
      try {
        const counts = (report.summary.counts as Record<string, unknown>).products as Record<string, number>
        expect(counts, tc.name).toEqual({ added: 0, removed: 0, changed: 1, unresolved: 0 })
        const rows: Record<string, unknown>[] = []
        for await (const page of report.pages('products')) rows.push(...page.rows)
        expect(rows, tc.name).toHaveLength(1)
        expect(rows[0]?.status, tc.name).toBe('changed')
        expect(rows[0]?.categories, tc.name).toEqual(['representation'])
        expect(rows[0]?.unresolved, tc.name).toEqual([])
      } finally {
        await report.release()
      }
    }
  })

  it('treats reordered identical and within-tolerance multi-item shapes as unchanged', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const unchangedCases: Array<{ name: string; from: number[]; to: number[] }> = [
      { name: 'reordered identical boxes', from: [1, 2, 3], to: [3, 1, 2] },
      { name: 'reordered within-tolerance boxes', from: [1, 2, 3], to: [3.000001, 1.000001, 2.000001] },
      { name: 'tolerance chain across exact-matched box', from: [1.0, 1.000008, 2.0], to: [1.000008, 1.000016, 2.000001] },
      { name: 'two-item tolerance chain across exact-matched box', from: [1.0, 1.000008], to: [1.000008, 1.000016] },
    ]

    for (const tc of unchangedCases) {
      const report = await runtime.compare({ from: buildBoxesIfc(...tc.from), to: buildBoxesIfc(...tc.to) })
      try {
        const counts = (report.summary.counts as Record<string, unknown>).products as Record<string, number>
        expect(counts, tc.name).toEqual({ added: 0, removed: 0, changed: 0, unresolved: 0 })
        expect(report.summary.status, tc.name).toBe('complete')
      } finally {
        await report.release()
      }
    }
  })

  it('reports changed with representation when a mapped door switches to another two-box RepresentationMap', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const report = await runtime.compare({
      from: buildMappedDoorIfc(30),
      to: buildMappedDoorIfc(40),
      categories: ['representation'],
    })
    try {
      const counts = (report.summary.counts as Record<string, unknown>).products as Record<string, number>
      expect(counts).toEqual({ added: 0, removed: 0, changed: 1, unresolved: 0 })
      const page = await report.page('products', { rows: 10 })
      expect(page.rows).toHaveLength(1)
      expect(page.rows[0]?.status).toBe('changed')
      expect(page.rows[0]?.categories).toEqual(['representation'])
      expect(page.rows[0]?.unresolved).toEqual([])
    } finally {
      await report.release()
    }
  })
})

describe('compare report.pages() / report.page() rows validation (#342)', () => {
  it('accepts rows in 1..500 and rejects out-of-range or non-integer values with "rows must be 1 to 500"', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const report = await runtime.compare({ from: minimalProjectIfc, to: minimalProjectIfc })
    try {
      // Valid: omitted, 1, and 500 work across both page kinds and both page()/pages().
      for (const kind of ['products', 'entries'] as const) {
        for (const rows of [undefined, 1, 500]) {
          const opts = rows === undefined ? {} : { rows }
          await report.page(kind, opts)
          for await (const page of report.pages(kind, opts)) {
            expect(page.kind).toBe(kind)
          }
        }
      }

      // Invalid rows values all report "rows must be 1 to 500".
      const invalidRows = [501, 1000, 0, -1, 1.5, Number.NaN, Number.POSITIVE_INFINITY]
      for (const kind of ['products', 'entries'] as const) {
        for (const rows of invalidRows) {
          await expect(report.page(kind, { rows })).rejects.toThrow(IfcInvalidArgumentError)
          await expect(report.page(kind, { rows })).rejects.toThrow('rows must be 1 to 500')

          await expect(async () => {
            for await (const page of report.pages(kind, { rows })) void page
          }).rejects.toThrow('rows must be 1 to 500')
        }
      }

      await expect(report.content(501)).rejects.toThrow('rows must be 1 to 500')
      await expect(report.content(0)).rejects.toThrow('rows must be 1 to 500')
      await expect(report.content(null as unknown as number)).rejects.toThrow(IfcInvalidArgumentError)
      await expect(report.content(null as unknown as number)).rejects.toThrow('rows must be 1 to 500')
      await expect(report.page('products', { rows: null as unknown as number })).rejects.toThrow('rows must be 1 to 500')
      await expect(async () => {
        for await (const page of report.pages('products', { rows: null as unknown as number })) void page
      }).rejects.toThrow('rows must be 1 to 500')
      expect(typeof (await report.content())).toBe('string')
    } finally {
      await report.release()
    }

    // limits.pageRows > 500 also reports the 0..500 bound instead of "non-negative integer".
    await expect(
      runtime.compare({ from: minimalProjectIfc, to: minimalProjectIfc, limits: { pageRows: 501 } }),
    ).rejects.toThrow('limits.pageRows must be an integer from 0 to 500')
  })
})
