import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc } from '../../dist/index.js'

const runtime = await createSlopIfc()
const seed = await readFile(new URL('../../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
const rows = `#21=IFCWALL('0U0oF1wNT4JAc2nDVNnrpA',$,'A',$,$,$,$,$,$);
#22=IFCWALL('1U0oF1wNT4JAc2nDVNnrpA',$,'B',$,$,$,$,$,$);
#23=IFCPROPERTYSINGLEVALUE('Height',$,IFCLENGTHMEASURE(3.5),#1);
#24=IFCPROPERTYSET('2U0oF1wNT4JAc2nDVNnrpA',$,'Stock',$,(#23));
#25=IFCRELDEFINESBYPROPERTIES('3U0oF1wNT4JAc2nDVNnrpA',$,$,$,(#21,#22),#24);
#26=IFCPROPERTYSINGLEVALUE('Unused',$,$,$);
#27=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('Inherited'),$);
#28=IFCPROPERTYSET('0U0oF1wNT4JAc2nDVNnrpB',$,'TypeSet',$,(#27));
#29=IFCWALLTYPE('1U0oF1wNT4JAc2nDVNnrpB',$,'Type',$,$,(#28),$,$,$,.STANDARD.);
#30=IFCRELDEFINESBYTYPE('2U0oF1wNT4JAc2nDVNnrpB',$,$,$,(#21,#22),#29);`
const source = Buffer.from(seed.replace(/ENDSEC;\s*END-ISO/, rows + '\nENDSEC;\nEND-ISO'))
const session = await runtime.openSession(source, { worker: process.argv[2] === 'worker' })
try {
  const ids = [22, 21, 22]
  const pending = session.readProperties(ids)
  ids.length = 0
  const table = await pending
  assert.deepEqual(table.products.map(row => row.id), [22n, 21n, 22n])
  assert.deepEqual(table.products[0].assignments.map(row => row.typeId), [29n, 0n])
  assert.equal(table.sets.length, 2)
  const set = table.sets[table.products[0].assignments[1].set]
  assert.equal(set.name, 'Stock')
  const prop = table.properties[set.members[0]]
  assert.deepEqual(prop.values, [{ kind: 'real', value: 3.5, measure: 'IFCLENGTHMEASURE' }])
  assert.equal(table.units[prop.unit].id, 1n)
  assert.equal((await session.readProperties([21], { includeType: false })).sets.length, 1)
  assert.equal((await session.readProperties([])).products.length, 0)
  assert.ok((await session.readProperties()).products.some(p => p.id === 21n))
  const { columns } = await session.readColumns([25, 21], ['type', 'RelatedObjects', 2, 'Name'])
  assert.equal(columns[0][1].value, 'IFCWALL')
  assert.deepEqual(columns[1], [{ kind: 'list', values: [{ kind: 'ref', expressID: 21n }, { kind: 'ref', expressID: 22n }] }, { kind: 'missing' }])
  assert.deepEqual(columns[2], columns[3])
  await assert.rejects(session.readColumns([21], ['Typo']))
  await assert.rejects(session.readProperties([999]))
  const expectedRevision = await session.getRevision()
  const preview = await session.purgeUnreferenced(['IfcPropertySingleValue'], { dryRun: true, expectedRevision })
  assert.deepEqual(preview.removedIds, [26n])
  assert.equal(await session.getRevision(), expectedRevision)
  await assert.rejects(session.purgeUnreferenced(['BadType']))
  assert.equal((await session.purgeUnreferenced(['IfcPropertySingleValue'], { expectedRevision })).revision, expectedRevision + 1n)
  await assert.rejects(session.removeRelationshipMember(30, 21, { expectedRevision }), { code: 'stale_revision' })
  assert.deepEqual((await session.removeRelationshipMember(30, 21)).updatedIds, [30n])
  assert.deepEqual((await session.readProperties([21])).sets.map(s => s.id), [24n])
  const before = await session.save()
  await assert.rejects(session.dropPropertySet(24, { products: [21, 17] }))
  assert.deepEqual(await session.save(), before)
  assert.deepEqual((await session.dropPropertySet(24, { products: [21] })).updatedIds, [25n])
  assert.equal((await session.readProperties([21])).sets.length, 0)
  assert.equal((await session.readProperties([22])).sets.length, 2)
  await session.dropPropertySet(28, { types: [29] })
  assert.deepEqual((await session.dropPropertySet(24, 'sharedDefinition')).removedIds, [23n, 24n, 25n])
  const reopened = await runtime.open(await session.save())
  try { assert.equal(reopened.readProperties([21, 22]).sets.length, 0) }
  finally { reopened.close() }
} finally { session.dispose() }
