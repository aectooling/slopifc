import hashlib
import json
import os
from pathlib import Path

repo = Path(os.environ.get('SLOPIFC_PROFILE_REPO', Path.cwd())).resolve()
root = Path(os.environ.get('SLOPIFC_PROFILE_WORKDIR', repo / '.work')).resolve()
root.mkdir(parents=True, exist_ok=True)


def grid(name, size, instances, scale=1):
    points = ','.join(f'({x}.,{y}.,0.)' for y in range(size + 1) for x in range(size + 1))
    triangles = []
    for y in range(size):
        for x in range(size):
            a = y * (size + 1) + x + 1
            b, c, d = a + 1, a + size + 1, a + size + 2
            triangles.extend((f'({a},{b},{d})', f'({a},{d},{c})'))
    rows = [
        '#1=IFCCARTESIANPOINT((0.,0.,0.));',
        '#2=IFCDIRECTION((0.,0.,1.));', '#3=IFCDIRECTION((1.,0.,0.));',
        '#4=IFCAXIS2PLACEMENT3D(#1,#2,#3);',
        '#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);', '#6=IFCUNITASSIGNMENT((#5));',
        "#7=IFCPROJECT('project',$,$,$,$,$,$,$,#6);",
        f'#10=IFCCARTESIANPOINTLIST3D(({points}));',
        f"#11=IFCTRIANGULATEDFACESET(#10,$,.F.,({','.join(triangles)}),$);",
        "#12=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#11));",
        '#13=IFCREPRESENTATIONMAP(#4,#12);',
        f'#14=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,{scale}.,$);',
        '#15=IFCMAPPEDITEM(#13,#14);', '#16=IFCMAPPEDITEM(#13,#14);',
        "#17=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#15));",
        "#18=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#16));",
        '#19=IFCPRODUCTDEFINITIONSHAPE($,$,(#17));', '#20=IFCPRODUCTDEFINITIONSHAPE($,$,(#18));',
    ]
    for index in range(instances):
        entity = 100 + 4 * index
        rows += [
            f'#{entity}=IFCCARTESIANPOINT(({index * (size + 1)}.,0.,0.));',
            f'#{entity+1}=IFCAXIS2PLACEMENT3D(#{entity},#2,#3);',
            f'#{entity+2}=IFCLOCALPLACEMENT($,#{entity+1});',
            f"#{entity+3}=IFCBUILDINGELEMENTPROXY('{index}',$,$,$,$,#{entity+2},#{19 + index % 2},$,.NOTDEFINED.);",
        ]
    source = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n" + '\n'.join(rows) + '\nENDSEC;END-ISO-10303-21;\n'
    path = root / f'{name}.ifc'
    path.write_text(source, encoding='ascii')
    return {'path': str(path), 'sha256': hashlib.sha256(path.read_bytes()).hexdigest(),
            'grid': size, 'instances': instances, 'scale': scale}


fixtures = [grid('mapped-grid64-500', 64, 500), grid('mapped-grid128-500', 128, 500),
            grid('mapped-grid32-scale2-100', 32, 100, 2)]
(root / 'synthetic-fixtures.json').write_text(json.dumps(fixtures, indent=2))
print(json.dumps(fixtures, indent=2))

# Reproduce the earlier 5,000-instance material control without storing its 1.3 MB text.
source = (repo / 'src/slopifc/testing/geometry.ifc.txt').read_text()
source = '\n'.join(line for line in source.splitlines()
                   if not line.startswith(('#100=', '#4294967396=', '#44=')))
extra = ["#50=IFCMATERIAL('Green glass',$,$);", '#51=IFCMATERIALLAYER(#50,10.,$,$,$,$,$);',
         "#52=IFCMATERIALLAYERSET((#51),'Green glass',$);", '#53=IFCSTYLEDITEM($,(#43),$);',
         '#54=IFCSTYLEDREPRESENTATION($,$,$,(#53));', '#55=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#54),#50);']
for index in range(5000):
    first = 1000 + index * 5
    extra += [f'#{first}=IFCMAPPEDITEM(#13,#14);',
              f"#{first+1}=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#{first}));",
              f'#{first+2}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{first+1}));',
              f"#{first+3}=IFCCOLUMN('c{index}',$,$,$,$,#22,#{first+2},$,.COLUMN.);",
              f"#{first+4}=IFCRELASSOCIATESMATERIAL('r{index}',$,$,$,(#{first+3}),#52);"]
(root / 'repeated-layer-materials.ifc').write_text(source.replace('ENDSEC;\nEND-ISO', '\n'.join(extra) + '\nENDSEC;\nEND-ISO'))
