"""A small IFC whose independent products would upload over 512 MiB of grids."""
import argparse
import json
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "corpus"))
import corpus


def write_grid(source, products):
    with source.open("w", encoding="ascii", newline="\n") as f:
        f.write("""ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');
FILE_NAME('grid','2027',('a'),('a'),'a','a','');FILE_SCHEMA(('IFC4'));
ENDSEC;DATA;
#1=IFCPROJECT('0000000000000000000001',$,'Grid',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#4,$);
#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCCARTESIANPOINTLIST3D((""")
        f.write(",".join(f"({x}.E-3,{y}.E-3,0.)" for y in range(17) for x in range(257)))
        f.write("));\n#8=IFCTRIANGULATEDFACESET(#7,$,.F.,(")
        for y in range(16):
            for x in range(256):
                i = y * 257 + x + 1
                if i > 1:
                    f.write(",")
                f.write(f"({i},{i+1},{i+257}),({i+257},{i+1},{i+258})")
        f.write("),$);\n")
        for n in range(products):
            i = 100 + n * 6
            f.write(f"""#{i}=IFCCARTESIANPOINT(({n % 64}.,{n // 64}.,0.));
#{i+1}=IFCAXIS2PLACEMENT3D(#{i},$,$);
#{i+2}=IFCLOCALPLACEMENT($,#{i+1});
#{i+3}=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#8));
#{i+4}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{i+3}));
#{i+5}=IFCBUILDINGELEMENTPROXY('{i+5:022d}',$,'Grid',$,$,#{i+2},#{i+4},$,$);
""")
        f.write("ENDSEC;END-ISO-10303-21;\n")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('exe', type=Path)
    p.add_argument('--products', type=int, default=4096)
    p.add_argument('--require-complete', action='store_true',
                   help='fail on a resource limit or unsuccessful export')
    args = p.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        source = root / 'grid.ifc'
        write_grid(source, args.products)
        for preview in (False, True):
            glb, report = root / 'm.glb', root / 'report.json'
            glb.unlink(missing_ok=True)
            report.unlink(missing_ok=True)
            cmd = [args.exe.resolve(), 'convert', source, '-o', glb, '--geometry-report', report]
            if preview:
                cmd.append('--mesh-preview')
            result = corpus.launch(cmd, root)
            result.update(preview=preview, products=args.products, source_bytes=source.stat().st_size)
            if report.exists():
                data = json.loads(report.read_bytes())
                result.update(failure=data['failure'], exported=data['counts']['exported_products'],
                              outcomes=data['counts']['products'])
            if glb.exists():
                doc, _ = corpus.read_glb(glb)
                nodes = [n for n in doc['nodes'] if 'mesh' in n]
                counts = [doc['accessors'][m['primitives'][0]['indices']]['count'] // 3 for m in doc['meshes']]
                result.update(nodes=len(nodes), triangles=sum(counts[n['mesh']] for n in nodes),
                              bytes=glb.stat().st_size, unique_ids=len({n['extras']['ifcExpressId'] for n in nodes}))
                ids = {int(n['extras']['ifcExpressId']) for n in nodes}
                expected = {105 + 6 * i for i in range(args.products)}
                if ids != expected or len(nodes) != len(expected) or result['outcomes']['complete'] != args.products:
                    raise ValueError('missing grid or incomplete product')
                if not preview and set(counts) != {8192}:
                    raise ValueError('full grid changed')
                if preview and not all(0 < count < 8192 for count in counts):
                    raise ValueError('grid was not simplified')
            elif result.get('failure') != 'resource_limit':
                raise ValueError(result)
            print(json.dumps(result), flush=True)
            if args.require_complete and (result['exit'] or result.get('failure') or not glb.exists()):
                raise ValueError(result)


if __name__ == '__main__':
    main()
