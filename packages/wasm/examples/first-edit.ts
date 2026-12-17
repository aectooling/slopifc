import { readFileSync, writeFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
import { createSlopIfc } from '@aectooling/slopifc-wasm'
export async function firstEdit(input: string | URL = new URL('../../../examples/ifc-viewer/tests/fixtures/viewer-simple.ifc.txt', import.meta.url), output = 'edited.ifc') {
  const runtime = await createSlopIfc()
  const model = await runtime.open(new Uint8Array(readFileSync(input)))
  try {
    const wall = model.getEntities().byGuid('3t0PFb5fT24xHq4hB8b0C1')
    if (!wall) throw new Error('This example needs the viewer-simple fixture (South wall).')
    const id = wall.getExpressID()
    const label = (value: string) => ({ kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value } }) as const
    model.edit.setAttribute(id, 'Name', 'South wall (renamed)')
    model.edit.setProperty(id, 'Pset_WallCommon', 'FireRating', '90 min')
    model.edit.addPropertySet({ products: [id], name: 'Review', properties: [{ name: 'Status', value: label('Checked') }] })
    model.edit.undo() // Remove the new set; keep the rename and isolated FireRating edit.
    const saved = model.edit.saveBuffered()
    try {
      writeFileSync(output, saved.bytes)
      model.edit.markSaved(saved.token)
    } finally { model.edit.releaseSave(saved.token) }
  } finally { model.close() }
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) await firstEdit(process.argv[2], process.argv[3])
