import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc } from '../src/index.js'

it('reports a placement cycle on both the opened model and live session', async () => {
  const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
  const runtime = await createSlopIfc({ wasmBinary })
  const source = new TextEncoder().encode(`ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCLOCALPLACEMENT(#4,#2);
#4=IFCLOCALPLACEMENT(#3,#2);
ENDSEC;
END-ISO-10303-21;
`)
  const expected = {
    verdict: 'invalid',
    diagnostics: [
      { name: 'reference_cycle', instance_id: '4', attribute_path: 'PlacementRelTo' },
      { name: 'unsupported_validation_feature' },
    ],
  }
  const model = await runtime.open(source)
  try {
    expect(await model.validate()).toMatchObject(expected)
  } finally { model.close() }
  const session = await runtime.openSession(source, { worker: false })
  try {
    expect(await session.validate()).toMatchObject(expected)
  } finally { session.dispose() }
})
