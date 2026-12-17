import { readFileSync } from 'node:fs'

// Playwright-free so the SDK tests (packages/wasm) can import it without the
// viewer's dependencies installed.
export const editFixture = readFileSync(new URL('../../../src/slopifc/testing/geometry.ifc.txt', import.meta.url), 'utf8').replace('ENDSEC;\nEND-ISO', `
#200=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('REI 90'),$);
#201=IFCPROPERTYSINGLEVALUE('IsExternal',$,IFCBOOLEAN(.T.),$);
#202=IFCPROPERTYSET('0000000000000000000202',$,'Pset_ColumnCommon',$,(#200,#201));
#203=IFCRELDEFINESBYPROPERTIES('0000000000000000000203',$,$,$,(#100,#4294967396),#202);
#210=IFCPROPERTYSINGLEVALUE('Reference',$,IFCLABEL('C-01'),$);
#211=IFCPROPERTYSET('0000000000000000000211',$,'Pset_Project',$,(#210));
#212=IFCRELDEFINESBYPROPERTIES('0000000000000000000212',$,$,$,(#100),#211);
#220=IFCPROPERTYSINGLEVALUE('Finish',$,IFCTEXT('Paint'),$);
#221=IFCPROPERTYSET('0000000000000000000221',$,'Pset_Type',$,(#220));
#222=IFCCOLUMNTYPE('0000000000000000000222',$,'Basic Column',$,$,(#221),$,$,$,.COLUMN.);
#223=IFCRELDEFINESBYTYPE('0000000000000000000223',$,$,$,(#100,#4294967396),#222);
ENDSEC;\nEND-ISO`)
