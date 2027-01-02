"""Exercise a shared upload whose first owner is split into material subsets."""
import argparse
from collections import Counter
import json
from pathlib import Path
import tempfile

from grid import corpus, write_grid
import mesh_preview


def generate(source):
    write_grid(source, 3)
    text = source.read_text()
    item = next(line for line in text.splitlines() if line.startswith('#8='))
    # Keep the middle product plain. Split the first and last products with
    # opposite palette assignments, using the same positions and indices.
    text = text.replace("#109=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#8))",
                        "#109=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#9))")
    text = text.replace("#115=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#8))",
                        "#115=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#10))")
    red = ','.join(['1'] * 4096)
    blue = ','.join(['2'] * 4096)
    data = [item.replace('#8=', '#9='), item.replace('#8=', '#10='),
            '#11=IFCCOLOURRGBLIST(((1.,0.,0.),(0.,0.,1.)));',
            f'#12=IFCINDEXEDCOLOURMAP(#8,$,#11,({red},{blue}));',
            f'#13=IFCINDEXEDCOLOURMAP(#10,$,#11,({blue},{red}));']
    source.write_text(text.replace(item, '\n'.join([item, *data])), encoding='ascii')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('base', type=Path)
    p.add_argument('new', type=Path)
    args = p.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        source = root / 'colors.ifc'
        generate(source)
        paths = []
        reports = set()
        for i, exe in enumerate([args.base, args.new, args.new]):
            glb = root / f'{i}.glb'
            report = root / f'{i}.json'
            cmd = [exe.resolve(), 'convert', source, '-o', glb, '--geometry-report', report]
            if i == 2:
                cmd.append('--mesh-preview')
            result = corpus.launch(cmd, root)
            if result['exit']:
                raise ValueError(result)
            paths.append(glb)
            reports.add(corpus.sha256(report))
        if len(reports) != 1 or corpus.sha256(paths[0]) != corpus.sha256(paths[1]):
            raise ValueError('full geometry or coverage changed')
        doc, _ = corpus.read_glb(paths[1])
        items = Counter(n['extras']['ifcRepresentationItemId'] for n in doc['nodes'] if 'mesh' in n)
        if items != {'8': 2, '9': 1, '10': 2} or len(doc['materials']) < 3:
            raise ValueError((items, doc['materials']))
        for node in doc['nodes']:
            if 'mesh' not in node or node['extras']['ifcRepresentationItemId'] == '9':
                continue
            primitive, = doc['meshes'][node['mesh']]['primitives']
            pos = doc['accessors'][primitive['attributes']['POSITION']]
            lower = pos['min'][1] == 0
            red = lower == (node['extras']['ifcRepresentationItemId'] == '8')
            material = doc['materials'][primitive['material']]
            expected = [1, 0, 0, 1] if red else [0, 0, 1, 1]
            if material['pbrMetallicRoughness']['baseColorFactor'] != expected:
                raise ValueError((node, material))
        row = mesh_preview.inspect(paths[1:])
        if row['meshes'] != 1 or row['placed_before'] != 3 * 8192:
            raise ValueError(row)
        print(json.dumps(row))


if __name__ == '__main__':
    main()
