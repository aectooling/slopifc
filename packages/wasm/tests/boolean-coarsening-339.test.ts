import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { createSlopIfc, type GeometryDiagnosticRecord } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

const MIXED_SPHERES_IFC = `ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPROJECT('00000000000000000001',$,'P',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCLOCALPLACEMENT($,#4);
#8=IFCCARTESIANPOINT((4.,0.,0.));
#9=IFCAXIS2PLACEMENT3D(#8,$,$);
#10=IFCSPHERE(#4,0.02);
#11=IFCSPHERE(#9,4.);
#13=IFCBOOLEANRESULT(.DIFFERENCE.,#10,#11);
#20=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#13));
#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));
#22=IFCBUILDINGELEMENTPROXY('00000000000000000002',$,'Mixed',$,$,#7,#21,$,$);
ENDSEC;
END-ISO-10303-21;`

const DISJOINT_OPENING_IFC = `ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPROJECT('00000000000000000001',$,'P',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCLOCALPLACEMENT($,#4);
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);
#11=IFCDIRECTION((0.,0.,1.));
#12=IFCEXTRUDEDAREASOLID(#10,#4,#11,2.);
#20=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#12));
#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));
#22=IFCWALL('00000000000000000002',$,'W',$,$,#7,#21,$,.STANDARD.);
#30=IFCCARTESIANPOINT((50.,0.,0.));
#31=IFCAXIS2PLACEMENT3D(#30,$,$);
#32=IFCEXTRUDEDAREASOLID(#10,#31,#11,2.);
#33=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#32));
#34=IFCPRODUCTDEFINITIONSHAPE($,$,(#33));
#35=IFCOPENINGELEMENT('00000000000000000003',$,'O',$,$,#7,#34,$,.OPENING.);
#36=IFCRELVOIDSELEMENT('00000000000000000004',$,$,$,#22,#35);
ENDSEC;
END-ISO-10303-21;`

describe('boolean adaptive coarsening chord_error_metres (#339)', () => {
  it('exposes chord_error_metres on coarsened reports and omits it on unrelated records', async () => {
    const runtime = await createSlopIfc({ wasmBinary })

    const mixedModel = await runtime.open(new TextEncoder().encode(MIXED_SPHERES_IFC))
    try {
      const prepared = await mixedModel.prepare({
        render: {
          diagnostics: 'best_effort',
          diagnosticCapacity: 4,
          curveQuality: { chordErrorMetres: 0.0005, maxAngleRadians: 0.35, maxSegments: 64 },
        },
      })
      expect(prepared.renderData).toBeDefined()
      let totalTris = 0
      for (const count of prepared.renderData!.geometries.indexCounts) totalTris += count / 3
      expect(totalTris).toBeGreaterThan(0)
      expect(prepared.report).toBeDefined()
      expect(prepared.report!.records).toHaveLength(1)
      const rec: GeometryDiagnosticRecord = prepared.report!.records[0]!
      expect(rec.reason).toBe('resource_limit')
      expect(rec.detail).toBe('resource_limit')
      expect(typeof rec.chord_error_metres).toBe('number')
      expect(Number.isFinite(rec.chord_error_metres)).toBe(true)
      expect(rec.chord_error_metres!).toBeGreaterThan(0.0005)
      prepared.dispose()
    } finally {
      mixedModel.close()
    }

    const disjointModel = await runtime.open(new TextEncoder().encode(DISJOINT_OPENING_IFC))
    try {
      const prepared = await disjointModel.prepare({
        render: { diagnostics: 'best_effort', diagnosticCapacity: 4 },
      })
      expect(prepared.report!.records).toHaveLength(1)
      const rec: GeometryDiagnosticRecord = prepared.report!.records[0]!
      expect(rec.reason).toBe('opening_fallback')
      expect(rec.detail).toBe('opening_no_intersection')
      expect(rec.chord_error_metres).toBeUndefined()
      expect('chord_error_metres' in rec).toBe(false)
      prepared.dispose()
    } finally {
      disjointModel.close()
    }
  })
})
