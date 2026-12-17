"""Matched ReleaseFast CLI controls. Parsing, process startup and writing included."""
import argparse
import hashlib
import json
import pathlib
import statistics
import subprocess
import time

p = argparse.ArgumentParser()
p.add_argument('base', type=pathlib.Path)
p.add_argument('candidate', type=pathlib.Path)
p.add_argument('samples', type=pathlib.Path)
p.add_argument('output', type=pathlib.Path)
a = p.parse_args()
roots = {'base': a.base.resolve(), 'candidate': a.candidate.resolve()}
a.output.mkdir(parents=True, exist_ok=True)
destination = (a.output / 'control.obj').resolve()
sha = lambda data: hashlib.sha256(data).hexdigest()
result = {
    'method': 'ReleaseFast; 3 warmups; 25 alternating paired fresh processes; parse, startup, file and sidecar writing included; hash after timing; same output path',
    'sources': {key: subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root, text=True).strip() for key, root in roots.items()},
    'binaries': {key: {'bytes': (root / 'zig-out/bin/zigcconvert.exe').stat().st_size,
                       'sha256': sha((root / 'zig-out/bin/zigcconvert.exe').read_bytes())} for key, root in roots.items()},
    'cases': [],
}
for model in (190, 109):
    source = a.samples / f'model_{model}.ifc'
    runs = {'base': [], 'candidate': []}
    hashes = set()
    for pair in range(-3, 25):
        for key in (('base', 'candidate') if pair % 2 == 0 else ('candidate', 'base')):
            start = time.perf_counter()
            completed = subprocess.run([str(roots[key] / 'zig-out/bin/zigcconvert.exe'), 'convert', str(source), '--output', str(destination)], capture_output=True)
            elapsed = (time.perf_counter() - start) * 1000
            assert completed.returncode == 0, completed.stderr
            if pair >= 0:
                runs[key].append(elapsed)
                hashes.add(sha(destination.read_bytes() + destination.with_suffix('.mtl').read_bytes()))
    assert len(hashes) == 1, (model, hashes)
    medians = {key: statistics.median(values) for key, values in runs.items()}
    paired = [(cand / base - 1) * 100 for base, cand in zip(runs['base'], runs['candidate'])]
    case = {'model': model, 'source_sha256': sha(source.read_bytes()), 'output_sha256': hashes.pop(),
            'ms': medians, 'change_percent': (medians['candidate'] / medians['base'] - 1) * 100,
            'median_paired_change_percent': statistics.median(paired), 'runs_ms': runs}
    result['cases'].append(case)
    print(json.dumps({k: v for k, v in case.items() if k != 'runs_ms'}), flush=True)
(a.output / 'cli.json').write_text(json.dumps(result, indent=2) + '\n')
