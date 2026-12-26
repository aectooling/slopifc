import assert from 'node:assert/strict'
import { createSlopIfc } from '../../dist/index.js'

const runtime = await createSlopIfc()
const source = `ISO-10303-21;
HEADER;
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCWALL('0000000000000000000001',$,'A',$,$,$,$,$,$);
#2=IFCWALL('0000000000000000000002',$,'B',$,$,$,$,$,$);
#3=IFCPROPERTYENUMERATION('Status',(IFCLABEL('EXISTING'),IFCLABEL('DEMOLISH')),$);
#4=IFCPROPERTYENUMERATEDVALUE('Status',$,$,#3);
#5=IFCPROPERTYENUMERATEDVALUE('Status',$,(IFCLABEL('OLD')),$);
#6=IFCPROPERTYSET('0000000000000000000006',$,'Set',$,(#4));
#7=IFCPROPERTYSET('0000000000000000000007',$,'Set',$,(#5));
#8=IFCRELDEFINESBYPROPERTIES('0000000000000000000008',$,$,$,(#1),#6);
#9=IFCRELDEFINESBYPROPERTIES('0000000000000000000009',$,$,$,(#2),#7);
ENDSEC;
END-ISO-10303-21;
`
for (const worker of [false, true]) {
  const session = await runtime.openSession(new TextEncoder().encode(source), { worker })
  try {
    const revision = await session.getRevision()
    const target = { products: [2, 1] }
    await assert.rejects(session.setProperty(target, 'Set', 'Status', 'NEW'), /Enumeration|invalid_value/i)
    assert.equal(await session.getRevision(), revision)
    assert.match(new TextDecoder().decode(await session.save()), /IFCLABEL\('OLD'\)/)
    await session.setProperty(target, 'Set', 'Status', 'DEMOLISH')
    await session.undo()
    assert.match(new TextDecoder().decode(await session.save()), /IFCLABEL\('OLD'\)/)
    await session.redo()
    await session.setProperty(1, 'Set', 'Status', 'EXISTING', { valueType: 'IFCLABEL', convert: true })
    const reopened = await runtime.open(await session.save())
    try {
      const values = id => reopened.getEntities().get(id).get('EnumerationValues').values
      assert.equal(values(4n)[0].values[0].value, 'EXISTING')
      assert.equal(values(5n)[0].values[0].value, 'DEMOLISH')
      assert.equal(values(3n).length, 2)
    } finally { reopened.close() }
  } finally { session.dispose() }
}
