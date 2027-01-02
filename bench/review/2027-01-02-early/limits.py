"""Generate individual face sets near the product and shading scratch limits.

Pass one or more executable paths, e.g. the main build followed by a candidate.
Sizes are deliberately large. The largest IFC is about 110 MB.
"""
import argparse
import json
import math
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "corpus"))
import corpus

HEAD = """ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('grid','2027',('a'),('a'),'a','a','');FILE_SCHEMA(('IFC4'));ENDSEC;
DATA;
#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#2=IFCUNITASSIGNMENT((#1));
#3=IFCCARTESIANPOINT((0.,0.,0.));
#4=IFCAXIS2PLACEMENT3D(#3,$,$);
#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#4,$);
#6=IFCPROJECT('0000000000000000000006',$,'Test',$,$,$,$,(#5),#2);
#7=IFCLOCALPLACEMENT($,#4);
"""
TAIL = """#20=IFCSHAPEREPRESENTATION(#5,'Body','Tessellation',(#9));
#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));
#22=IFCFURNISHINGELEMENT('0000000000000000000022',$,'Dense',$,$,#7,#21,$);
#90=IFCCARTESIANPOINTLIST3D(((5.,0.,0.),(6.,0.,0.),(5.,1.,0.),(5.,0.,1.)));
#91=IFCTRIANGULATEDFACESET(#90,$,.T.,((1,3,2),(1,2,4),(1,4,3),(2,3,4)),$);
#92=IFCSHAPEREPRESENTATION(#5,'Body','Tessellation',(#91));
#93=IFCPRODUCTDEFINITIONSHAPE($,$,(#92));
#94=IFCFURNISHINGELEMENT('0000000000000000000094',$,'Small',$,$,#7,#93,$);
ENDSEC;
END-ISO-10303-21;
"""
CASES = {'indexed': 707, 'dense': 850, 'polygonal': 894, 'repeated': 625, 'distinct': 240000}


def generate(path, kind):
    n = CASES[kind]
    count = n if kind == 'distinct' else 2 * n * n

    def triangles():
        if kind == 'distinct':
            for i in range(n):
                yield 3 * i, 3 * i + 1, 3 * i + 2
        else:
            for y in range(n):
                for x in range(n):
                    i = y * (n + 1) + x
                    yield i, i + 1, i + n + 1
                    yield i + n + 1, i + 1, i + n + 2

    def points():
        if kind == 'distinct':
            for i in range(n):
                y, x = divmod(i, 500)
                yield x, y, 0.
                yield x + .25, y, 0.
                yield x, y + .25, 0.
            return
        vertices = (v for t in triangles() for v in t) if kind == 'repeated' else range((n + 1) ** 2)
        for v in vertices:
            y, x = divmod(v, n + 1)
            u, w = 2 * x / n, 2 * y / n
            yield u, w, .2 * math.sin(3 * u) * math.cos(2 * w)

    with path.open('w', encoding='ascii', newline='\n') as f:
        f.write(HEAD + '#8=IFCCARTESIANPOINTLIST3D((')
        for j, (x, y, z) in enumerate(points()):
            if j:
                f.write(',')
            f.write(f'({x:.6f},{y:.6f},{z:.6f})')
        f.write('));\n')
        if kind == 'polygonal':
            for j, (a, b, c) in enumerate(triangles()):
                f.write(f'#{100+j}=IFCINDEXEDPOLYGONALFACE(({a+1},{b+1},{c+1}));\n')
            f.write('#9=IFCPOLYGONALFACESET(#8,.F.,(')
            for j in range(count):
                if j:
                    f.write(',')
                f.write(f'#{100+j}')
        else:
            f.write('#9=IFCTRIANGULATEDFACESET(#8,$,.F.,(')
            for j, (a, b, c) in enumerate(triangles()):
                if j:
                    f.write(',')
                if kind == 'repeated':
                    a, b, c = 3 * j, 3 * j + 1, 3 * j + 2
                f.write(f'({a+1},{b+1},{c+1})')
        f.write('),$);\n' + TAIL)
    return count


def check(exe, source, count, preview):
    root = source.parent
    glb, report = root / 'm.glb', root / 'report.json'
    report.unlink(missing_ok=True)
    glb.unlink(missing_ok=True)
    cmd = [exe.resolve(), 'convert', source, '-o', glb, '--geometry-report', report]
    if preview:
        cmd.append('--mesh-preview')
    result = corpus.launch(cmd, root)
    data = json.loads(report.read_bytes())
    row = dict(exit=result['exit'], preview=preview, failure=data['failure'],
               complete=data['counts']['products']['complete'])
    if glb.exists():
        doc, _ = corpus.read_glb(glb)
        sizes = [doc['accessors'][m['primitives'][0]['indices']]['count'] // 3 for m in doc['meshes']]
        by_id = {node['extras']['ifcExpressId']: sizes[node['mesh']] for node in doc['nodes'] if 'mesh' in node}
        if by_id.get('94') != 4 or ('22' in by_id and not (0 < by_id['22'] <= count)):
            raise ValueError(by_id)
        if not preview and '22' in by_id and by_id['22'] != count:
            raise ValueError(by_id)
        row.update(triangles=by_id, glb_sha256=corpus.sha256(glb))
    return row


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('executables', type=Path, nargs='+')
    p.add_argument('--only', choices=CASES)
    p.add_argument('--require-complete', action='store_true',
                   help='fail if the last executable drops a product or fails to write its GLB')
    args = p.parse_args()
    for kind in CASES:
        if args.only and args.only != kind:
            continue
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / 'grid.ifc'
            count = generate(source, kind)
            for index, exe in enumerate(args.executables):
                for preview in (False, True):
                    row = check(exe, source, count, preview)
                    print(json.dumps(dict(case=kind, count=count, build=index, **row)), flush=True)
                    if args.require_complete and index == len(args.executables) - 1:
                        if (row['exit'] or row['failure'] or row['complete'] != 2 or
                                set(row.get('triangles', {})) != {'22', '94'}):
                            raise ValueError((kind, preview, row))
