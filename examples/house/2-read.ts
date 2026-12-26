// 2. Read: what is in the file? Lists the parts, a window schedule and what fills each wall.
import { readFileSync } from 'node:fs'
import { createSlopIfc } from '@aectooling/slopifc-wasm'

const model = await (await createSlopIfc()).open(readFileSync('house.ifc'))
const all = model.getEntities()

const kinds = Map.groupBy(all.byType('IfcElement', { includeSubtypes: true }), e => e.getTypeName())
for (const [kind, parts] of [...kinds].sort(([a], [b]) => a < b ? -1 : 1)) console.log(`${String(parts.length).padStart(3)} ${kind}`)

console.log('\nOpenings')
for (const e of [...all.byType('IfcDoor'), ...all.byType('IfcWindow')])
  console.log(`  ${e.getString('Name')!.padEnd(15)} ${e.getNumber('OverallWidth')!.toFixed(2)} x ${e.getNumber('OverallHeight')!.toFixed(2)} m`)

// Relations are entities too: wall, opening, window are joined by two of them.
console.log('\nWalls')
const fills = new Map([...all.byType('IfcRelFillsElement')].map(r => [r.getRef('RelatingOpeningElement')!.getExpressID(), r.getRef('RelatedBuildingElement')!.getString('Name')]))
const voids = Map.groupBy(all.byType('IfcRelVoidsElement'), r => r.getRef('RelatingBuildingElement')!.getExpressID())
for (const wall of all.byType('IfcWall'))
  console.log(`  ${wall.getString('Name')!.padEnd(15)} ${voids.get(wall.getExpressID())?.map(r => fills.get(r.getRef('RelatedOpeningElement')!.getExpressID())).join(', ') ?? '-'}`)
model.close()
