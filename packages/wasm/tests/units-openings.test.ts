import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { createSlopIfc } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

const ifc = (records: readonly string[]) => new TextEncoder().encode([
  'ISO-10303-21;',
  'HEADER;',
  "FILE_DESCRIPTION((''),'2;1');",
  "FILE_NAME('units.ifc','2026-01-01T00:00:00',(''),(''),'','','');",
  "FILE_SCHEMA(('IFC4'));",
  'ENDSEC;',
  'DATA;',
  ...records,
  'ENDSEC;',
  'END-ISO-10303-21;',
  '',
].join('\n'))

const MODEL_RECORDS = [
  "#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);",
  '#5=IFCAXIS2PLACEMENT3D(#6,$,$);',
  '#6=IFCCARTESIANPOINT((0.,0.,0.));',
  '#7=IFCDIRECTION((0.,0.,1.));',
  '#8=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,6000.,4000.);',
  '#9=IFCEXTRUDEDAREASOLID(#8,#5,#7,200.);',
  "#10=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#9));",
  '#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));',
  '#12=IFCLOCALPLACEMENT($,#5);',
  "#13=IFCSLAB('0000000000000000000013',$,'Slab',$,$,#12,#11,$,$);",
  '#30=IFCCARTESIANPOINT((0.,0.,3000.));',
  '#31=IFCAXIS2PLACEMENT3D(#30,$,$);',
  '#32=IFCLOCALPLACEMENT($,#31);',
  "#33=IFCBUILDINGSTOREY('0000000000000000000033',$,'L1',$,$,#32,$,$,.ELEMENT.,3000.);",
  '#40=IFCCARTESIANPOINT((6000.,0.,0.));',
  '#41=IFCPOLYLINE((#6,#40));',
  "#42=IFCGRIDAXIS('A',#41,.T.);",
  "#43=IFCGRID('0000000000000000000043',$,'Grid',$,$,#12,$,(#42),(),$,$);",
]

const UNITS_MM = [
  '#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);',
  '#2=IFCUNITASSIGNMENT((#1));',
]

const LIBRARY_MM = [
  '#21=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);',
  '#22=IFCUNITASSIGNMENT((#21));',
  "#23=IFCPROJECTLIBRARY('0000000000000000000023',$,'Library',$,$,$,$,$,#22);",
]

const LIBRARY_M = [
  '#21=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);',
  '#22=IFCUNITASSIGNMENT((#21));',
  "#23=IFCPROJECTLIBRARY('0000000000000000000023',$,'Library',$,$,$,$,$,#22);",
]

describe('Wave 6 unit resolution alignment across Zig render and TS snapshot (#162)', () => {
  const cases: readonly {
    name: string
    records: readonly string[]
    expectedScale: number
  }[] = [
    {
      name: 'project with UnitsInContext = $ and mm library before project',
      records: [
        ...LIBRARY_MM,
        "#3=IFCPROJECT('0000000000000000000003',$,'House',$,$,$,$,(#4),$);",
        ...MODEL_RECORDS,
      ],
      expectedScale: 1,
    },
    {
      name: 'project with UnitsInContext = $ and mm library after project',
      records: [
        "#3=IFCPROJECT('0000000000000000000003',$,'House',$,$,$,$,(#4),$);",
        ...MODEL_RECORDS,
        ...LIBRARY_MM,
      ],
      expectedScale: 1,
    },
    {
      name: 'project with mm UnitsInContext and metre library before project',
      records: [
        ...LIBRARY_M,
        ...UNITS_MM,
        "#3=IFCPROJECT('0000000000000000000003',$,'House',$,$,$,$,(#4),#2);",
        ...MODEL_RECORDS,
      ],
      expectedScale: 0.001,
    },
    {
      name: 'project-less file with area-only assignment followed by mm assignment',
      records: [
        '#50=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);',
        '#51=IFCUNITASSIGNMENT((#50));',
        ...UNITS_MM,
        ...MODEL_RECORDS,
      ],
      expectedScale: 1,
    },
    {
      name: 'project-less file with lone mm assignment',
      records: [
        ...UNITS_MM,
        ...MODEL_RECORDS,
      ],
      expectedScale: 0.001,
    },
  ]

  for (const tc of cases) {
    it(tc.name, async () => {
      const runtime = await createSlopIfc({ wasmBinary })
      const session = await runtime.openSession(ifc(tc.records), { worker: false })
      try {
        const snapshot = await session.prepareSnapshot({
          render: { diagnostics: 'strict', diagnosticCapacity: 16 },
          includeGridAxes: true,
          includeLevels: true,
        })
        const bounds = snapshot.renderData!.modelBounds
        const slabWidthM = bounds[3]! - bounds[0]!
        const axisPoints = snapshot.grids![0]!.axes[0]!.points
        const axisLengthM = Math.hypot(
          axisPoints[3]! - axisPoints[0]!,
          axisPoints[4]! - axisPoints[1]!,
          axisPoints[5]! - axisPoints[2]!,
        )
        const levelElevationM = snapshot.levels![0]!.elevation!
        const lengthUnit = await session.getLengthUnit()

        expect(snapshot.report?.records ?? []).toEqual([])
        expect(lengthUnit.metresPerUnit).toBeCloseTo(tc.expectedScale, 9)
        expect(slabWidthM).toBeCloseTo(6000 * tc.expectedScale, 3)
        expect(axisLengthM).toBeCloseTo(6000 * tc.expectedScale, 3)
        expect(levelElevationM).toBeCloseTo(3000 * tc.expectedScale, 3)
      } finally {
        session.dispose()
      }
    })
  }
})
