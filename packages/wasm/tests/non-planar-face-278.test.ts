import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc } from '../src/index.js'

it('reports the largest deviation in metres on each source solid (#278)', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(new TextEncoder().encode(`ISO-10303-21;
HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.01,#2,$);
#4=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#5=IFCUNITASSIGNMENT((#4));
#6=IFCPROJECT('p',$,$,$,$,$,$,(#3),#5);
#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1500.,0.,0.),(1500.,1500.,10.),(0.,1500.,0.)));
#11=IFCINDEXEDPOLYGONALFACE((1,2,3,4));
#12=IFCPOLYGONALFACESET(#10,.F.,(#11),$);
#13=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#12));
#14=IFCPRODUCTDEFINITIONSHAPE($,$,(#13));
#15=IFCPLATE('pane',$,$,$,$,$,#14,$,$);
ENDSEC;END-ISO-10303-21;`))
  try {
    const prepared = await model.prepare({ render: { diagnostics: 'best_effort', diagnosticCapacity: 1 } })
    try {
      const record = prepared.report!.records[0]!
      expect(record.detail).toBe('non_planar_face')
      expect(record.sub_id).toBe('12')
      expect(record.max_deviation_metres).toBeCloseTo(0.01, 12)
      expect(record.chord_error_metres).toBeUndefined()
    } finally {
      prepared.dispose()
    }
  } finally {
    model.close()
  }
})
