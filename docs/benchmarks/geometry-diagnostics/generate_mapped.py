import os
from pathlib import Path
BASE = Path(os.environ['SLOPIFC_BENCH_BASE'])
WORK = Path(os.environ['SLOPIFC_BENCH_OUTPUT'])
source = (BASE / 'src/slopifc/testing/geometry.ifc.txt').read_text()
source = '\n'.join(line for line in source.splitlines()
                   if not line.startswith(('#100=', '#4294967396=', '#44=')))
extra = ["#50=IFCMATERIAL('Green glass',$,$);",
         '#51=IFCMATERIALLAYER(#50,10.,$,$,$,$,$);',
         "#52=IFCMATERIALLAYERSET((#51),'Green glass',$);",
         '#53=IFCSTYLEDITEM($,(#43),$);',
         '#54=IFCSTYLEDREPRESENTATION($,$,$,(#53));',
         '#55=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#54),#50);']
for index in range(5000):
    first = 1000 + index * 5
    extra += [f'#{first}=IFCMAPPEDITEM(#13,#14);',
              f"#{first+1}=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#{first}));",
              f'#{first+2}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{first+1}));',
              f"#{first+3}=IFCCOLUMN('c{index}',$,$,$,$,#22,#{first+2},$,.COLUMN.);",
              f"#{first+4}=IFCRELASSOCIATESMATERIAL('r{index}',$,$,$,(#{first+3}),#52);"]
synthetic = WORK / 'repeated-layer-materials.ifc'
synthetic.write_text(source.replace('ENDSEC;\nEND-ISO', '\n'.join(extra) + '\nENDSEC;\nEND-ISO'))
