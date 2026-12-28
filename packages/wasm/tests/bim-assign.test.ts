import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc } from '../src/index.js'

const runtime = createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
const seed = Buffer.from(readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
  .replace(/ENDSEC;\s*END-ISO/, `#21=IFCWALL('0000000000000000000021',$,'W',$,$,$,$,$,$);
#22=IFCWALLTYPE('0000000000000000000022',$,'T',$,$,$,$,$,$,.STANDARD.);
#23=IFCMATERIAL('M',$,$);
ENDSEC;
END-ISO`))

it('assigns a new wall through model and session editors', async () => {
  const rt = await runtime
  const model = await rt.open(seed)
  const session = await rt.openSession(seed, { worker: false })
  try {
    for (const editor of [model.edit, session]) {
      const revision = await editor.getRevision()
      expect(await editor.setContainer({ ids: [21], containerId: 17 })).toEqual({ revision: revision + 1n, ids: [21n] })
      expect(await editor.setType({ ids: [21n], typeId: 22 })).toEqual({ revision: revision + 2n, ids: [21n] })
      expect(await editor.setMaterial({ ids: [21], materialId: 23 })).toEqual({ revision: revision + 3n, ids: [21n] })
      const saved = await rt.open(await editor.save())
      try {
        for (const [name, id] of [
          ['IfcRelContainedInSpatialStructure', 17n], ['IfcRelDefinesByType', 22n], ['IfcRelAssociatesMaterial', 23n],
        ] as const) {
          const relations = [...saved.getEntities().byType(name)]
          expect(relations).toHaveLength(1)
          expect(relations[0]!.getRef(5)!.getExpressID()).toBe(id)
        }
      } finally {
        saved.close()
      }
    }
  } finally {
    model.close()
    session.dispose()
  }
})
