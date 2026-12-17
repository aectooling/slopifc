"""Run sequentially, with other builds/tests idle. Build Perf.csproj beforehand.

Required env: SLOPIFC_BENCH_BASE_DLL, SLOPIFC_BENCH_CANDIDATE_DLL,
SLOPIFC_BENCH_HARNESS (dedicated Perf.dll directory), SLOPIFC_BENCH_FIXTURES
(repo containing materialized samples/testdata), SLOPIFC_BENCH_OUTPUT (JSON).
Optional env: SLOPIFC_BENCH_BASE_COMMIT, SLOPIFC_BENCH_CANDIDATE_COMMIT.
SLOPIFC_BENCH_CASES optionally selects comma-separated case names.
This overwrites only the harness directory's slopifc_native.dll between child
processes; never point HARNESS at an installed plugin or shared test output.
"""
import hashlib
import json
import os
import platform
from pathlib import Path
import shutil
import statistics
import subprocess

harness = Path(os.environ['SLOPIFC_BENCH_HARNESS'])
fixtures = Path(os.environ['SLOPIFC_BENCH_FIXTURES'])
output = Path(os.environ['SLOPIFC_BENCH_OUTPUT'])
libraries = {name: Path(os.environ[f'SLOPIFC_BENCH_{name.upper()}_DLL'])
             for name in ('base', 'candidate')}
env = dict(os.environ, DOTNET_TieredCompilation='0')
cases = [
    ('large_full', 'samples/2026_BIMprojects/model_6_arc.ifc', 'best', 3),
    ('large_supported_off', 'samples/2026_BIMprojects/model_6_arc.ifc', 'supported-off', 3),
    ('large_supported_best', 'samples/2026_BIMprojects/model_6_arc.ifc', 'supported-best', 3),
    ('arc_0', 'samples/2026_BIMprojects/model_0_arc.ifc', 'best', 5),
    ('structure_0', 'samples/2026_BIMprojects/model_0_structure.ifc', 'best', 5),
    ('column', 'testdata/column.ifc', 'off', 100),
    ('wall_opening', 'testdata/wall_with_opening.ifc', 'off', 100),
]
if os.environ.get('SLOPIFC_BENCH_CASES'):
    selected = os.environ['SLOPIFC_BENCH_CASES'].split(',')
    cases = [case for case in cases if case[0] in selected]
result = {
    'compiler': 'Zig 0.16.0 ReleaseSafe native; .NET 8 Release tiered compilation disabled',
    'sources': {name: os.environ.get(f'SLOPIFC_BENCH_{name.upper()}_COMMIT', 'unspecified')
                for name in libraries},
    'warmups_per_process': 2,
    'host': {'os': platform.platform(), 'machine': platform.machine(),
             'processor': platform.processor(), 'logical_processors': os.cpu_count(),
             'dotnet_sdk': subprocess.check_output(['dotnet', '--version'], text=True).strip()},
    'aggregation': 'Median of the five per-process medians. CPU/managed allocations include all timed-loop preparations, copies and disposal; prepare wall time excludes copying and disposal. Peak RSS covers process lifetime, including parse and warmup.',
    'order': '5 alternating base/candidate fresh process pairs per case; 3/5/100 repeated preparations after warmup; parse excluded',
    'library_sha256': {name: hashlib.sha256(path.read_bytes()).hexdigest()
                       for name, path in libraries.items()},
    'cases': [],
}
for name, path, mode, iterations in cases:
    row = {'name': name, 'file': path, 'mode': mode, 'iterations': iterations,
           'fixture_bytes': (fixtures / path).stat().st_size,
           'fixture_sha256': hashlib.sha256((fixtures / path).read_bytes()).hexdigest(),
           'samples': {name: [] for name in libraries}}
    for repeat in range(5):
        for variant in (('base', 'candidate') if repeat % 2 == 0 else ('candidate', 'base')):
            shutil.copy2(libraries[variant], harness / 'slopifc_native.dll')
            raw = subprocess.check_output(
                ['dotnet', str(harness / 'Perf.dll'), str(fixtures / path), mode, str(iterations)],
                env=env, text=True, timeout=150)
            row['samples'][variant].append(json.loads(raw))
    row['medians_ms'] = {variant: statistics.median(statistics.median(sample['prepare_ms'])
                         for sample in samples) for variant, samples in row['samples'].items()}
    row['delta_percent'] = (row['medians_ms']['candidate'] / row['medians_ms']['base'] - 1) * 100
    result['cases'].append(row)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(result, indent=2))
    print(name, row['medians_ms'], round(row['delta_percent'], 2), flush=True)
