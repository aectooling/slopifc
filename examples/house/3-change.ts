// 3. Change: a wider window and a fire rating for the outer walls, in a new file. Then compare the two.
import { readFileSync, writeFileSync } from 'node:fs'
import { createSlopIfc } from '@aectooling/slopifc-wasm'

const slopifc = await createSlopIfc(), from = readFileSync('house.ifc')
const model = await slopifc.open(from), { edit } = model, all = model.getEntities()

// An edit makes everything read before it out of date, so take the ids first.
const garden = [...all.byType('IfcWindow')].find(w => w.getString('Name') === 'Garden window')!.getExpressID()
const outer = [...all.byType('IfcWall')].filter(w => w.getString('Name') !== 'Partition').map(w => w.getExpressID())
edit.updateHostedWindow({ windowId: garden, offsetAlongWall: 3.9, width: 3.2 })
edit.addPropertySet({
  products: outer, name: 'Pset_WallCommon', properties: [
    { name: 'FireRating', value: { kind: 'typed', name: 'IFCLABEL', value: { kind: 'string', value: 'REI 60' } } },
    { name: 'IsExternal', value: { kind: 'typed', name: 'IFCBOOLEAN', value: { kind: 'boolean', value: true } } },
  ],
})
const to = edit.saveBuffered().bytes
writeFileSync('house-2.ifc', to)

const report = await slopifc.compare({ from, to })
for await (const page of report.pages('products'))
  for (const row of page.rows as unknown as { status: string; categories: string[]; from?: { guid: string }; to?: { guid: string } }[])
    console.log(`${row.status.padEnd(10)} ${(all.byGuid((row.to ?? row.from)!.guid)?.getString('Name') ?? '').padEnd(15)} ${row.categories.join(', ')}`)
await report.release()
model.close()
