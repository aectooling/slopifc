"""Compare full and preview exports before and after early upload reuse."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
from statistics import median
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'corpus'))
import corpus
import mesh_preview


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('base', type=Path)
    p.add_argument('new', type=Path)
    p.add_argument('--only')
    p.add_argument('--jobs', type=int, default=1)
    p.add_argument('--runs', type=int, default=1)
    p.add_argument('--gni', type=Path, default=os.environ.get('IFC_GNI'))
    p.add_argument('--corpora', type=Path, default=os.environ.get('IFC_CORPORA'))
    args = p.parse_args()
    if min(args.runs, args.jobs) < 1 or (args.jobs > 1 and args.runs > 1):
        p.error('choose positive counts and run timings with one job')

    def check(entry):
        model, source = entry
        label = model['id']
        if corpus.sha256(source) != model['sha256']:
            raise ValueError(label)
        specs = [(args.base, False), (args.new, False), (args.base, True), (args.new, True)]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paths = [root / f'{i}.glb' for i in range(4)]
            stats = [[] for _ in specs]
            digests = [None] * 4
            for run in range(args.runs):
                for i in ([0, 1, 3, 2] if run % 2 == 0 else [2, 3, 1, 0]):
                    exe, preview = specs[i]
                    report = root / 'report.json'
                    report.unlink(missing_ok=True)
                    paths[i].unlink(missing_ok=True)
                    cmd = [exe.resolve(), 'convert', source.resolve(), '-o', paths[i],
                           '--geometry-report', report, '--diagnostic-capacity', '1000000']
                    if preview:
                        cmd.append('--mesh-preview')
                    result = corpus.launch(cmd, root)
                    stats[i].append(result)
                    if result['exit'] == 0:
                        pair = (corpus.sha256(paths[i]), corpus.sha256(report))
                        if run and pair != digests[i]:
                            raise ValueError((label, i, 'nondeterministic'))
                        digests[i] = pair
            codes = {s['exit'] for group in stats for s in group}
            if codes != {0}:
                if codes == {5} and label == 'web-kit-simple-road-test-web-ifc4x3-rc2':
                    return dict(id=label, exit=5)
                raise ValueError((label, codes, (root / 'stderr').read_text(errors='replace')[-500:]))
            if digests[0] != digests[1] or len({d[1] for d in digests}) != 1:
                raise ValueError((label, 'full GLB or report changed', digests))
            row = dict(id=label, preview_equal=digests[2] == digests[3])
            if not row['preview_equal']:
                try:
                    row.update(mesh_preview.inspect([paths[1], paths[3]]))
                except ValueError as exc:
                    raise ValueError(f'{label}: {exc}') from exc
            row['bytes'] = [path.stat().st_size for path in paths]
            if args.runs > 1:
                for key in ('ms', 'cpu_ms', 'peak_rss'):
                    row[key] = [median(run[key] for run in group) for group in stats]
            return row

    with ThreadPoolExecutor(args.jobs) as pool:
        for row in pool.map(check, corpus.resolve(corpus.load_manifest(args.only), args)):
            print(json.dumps(row), flush=True)


if __name__ == '__main__':
    main()
