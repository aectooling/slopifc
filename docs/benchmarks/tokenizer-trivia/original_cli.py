"""Temporary Windows CLI comparison; no changes to the repository harness."""
import ctypes
from ctypes import wintypes
import hashlib
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import time

BASE = Path(os.environ['SLOPIFC_BASE']).resolve()
CANDIDATE = Path(os.environ['SLOPIFC_CAND']).resolve()
WORK = Path(os.environ['SLOPIFC_OUTPUT']).resolve()
WORK.mkdir(parents=True, exist_ok=True)
REPEATS = int(os.environ.get('SLOPIFC_REVIEW_REPEATS', '9'))
BINARIES = {name: root / 'zig-out/bin/zigcconvert.exe'
            for name, root in [('base', BASE), ('candidate', CANDIDATE)]}


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


class MemoryCounters(ctypes.Structure):
    _fields_ = [('cb', wintypes.DWORD), ('PageFaultCount', wintypes.DWORD)] + [
        (name, ctypes.c_size_t) for name in (
            'PeakWorkingSetSize', 'WorkingSetSize', 'QuotaPeakPagedPoolUsage',
            'QuotaPagedPoolUsage', 'QuotaPeakNonPagedPoolUsage',
            'QuotaNonPagedPoolUsage', 'PagefileUsage', 'PeakPagefileUsage')]


get_memory = ctypes.WinDLL('psapi', use_last_error=True).GetProcessMemoryInfo
get_memory.argtypes = [wintypes.HANDLE, ctypes.POINTER(MemoryCounters), wintypes.DWORD]
get_memory.restype = wintypes.BOOL


def run(name, mode, fixture):
    output = WORK / 'perf-output.obj'
    command = [str(BINARIES[name]), 'parse' if mode == 'parse' else 'convert', str(fixture)]
    if mode != 'parse':
        command += ['--output', str(output)]
    env = dict(os.environ, SLOPIFC_OBJ_THREADS='4')
    begin = time.perf_counter_ns()
    with subprocess.Popen(command, cwd=CANDIDATE, env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        stdout, stderr = proc.communicate(timeout=180)
        elapsed = (time.perf_counter_ns() - begin) / 1e6
        if proc.returncode:
            raise RuntimeError((command, proc.returncode, stderr.decode(errors='replace')))
        counters = MemoryCounters()
        counters.cb = ctypes.sizeof(counters)
        if not get_memory(int(proc._handle), ctypes.byref(counters), counters.cb):
            raise ctypes.WinError(ctypes.get_last_error())
    if mode == 'parse':
        signature = stdout.decode()
    else:
        digest = hashlib.sha256()
        counts = {'objects': 0, 'vertices': 0, 'faces': 0}
        prefixes = {b'o ': 'objects', b'v ': 'vertices', b'f ': 'faces'}
        for line in output.read_bytes().splitlines():
            if line[:2] in prefixes:
                counts[prefixes[line[:2]]] += 1
                digest.update(line + b'\n')
            elif line.startswith(b'vn '):
                digest.update(line + b'\n')
        assert counts['objects'] and counts['vertices'] and counts['faces']
        signature = dict(counts, geometry_sha256=digest.hexdigest(),
                         material_sha256=sha(output.with_suffix('.mtl')))
    return {'wall_ms': elapsed, 'peak_working_set_bytes': counters.PeakWorkingSetSize,
            'signature': signature}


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
fixtures = [Path(os.environ['SLOPIFC_SAMPLES']) / f'model_{number}.ifc'
            for number in [190, 109, 93]] + [synthetic]
results = {'platform': platform.platform(), 'machine': platform.machine(),
           'compiler': 'Zig 0.16.0', 'build_mode': 'ReleaseFast',
           'workers': 4, 'warmup_per_binary_case': 1, 'repeat': REPEATS,
           'timing': 'whole CLI subprocess, includes reads/writes/cleanup; verification excluded',
           'memory': 'Windows GetProcessMemoryInfo PeakWorkingSetSize, captured after process exit',
           'binaries': {name: {'path': str(path), 'sha256': sha(path)}
                        for name, path in BINARIES.items()},
           'source_base': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=BASE, text=True).strip(),
           'source_candidate': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=CANDIDATE, text=True).strip(), 'candidate_diff_sha256': hashlib.sha256(subprocess.check_output(['git', 'diff', 'HEAD'], cwd=CANDIDATE)).hexdigest(),
           'rows': []}
for fixture in fixtures:
    for mode in (['parse', 'obj'] if fixture == fixtures[0] else ['parse']):
        controls = {name: run(name, mode, fixture) for name in BINARIES}
        assert controls['base']['signature'] == controls['candidate']['signature'], (mode, fixture, controls)
        samples = {name: [] for name in BINARIES}
        for iteration in range(REPEATS):
            order = ['base', 'candidate'] if iteration % 2 == 0 else ['candidate', 'base']
            for name in order:
                sample = run(name, mode, fixture)
                assert sample['signature'] == controls[name]['signature'], (name, mode, fixture, sample)
                samples[name].append({key: value for key, value in sample.items() if key != 'signature'})
        medians = {name: statistics.median(s['wall_ms'] for s in rows) for name, rows in samples.items()}
        delta = 100 * (medians['candidate'] / medians['base'] - 1)
        row = {'fixture': str(fixture), 'fixture_sha256': sha(fixture), 'mode': mode,
               'signature': controls['base']['signature'], 'samples': samples,
               'median_wall_ms': medians, 'delta_percent': delta}
        results['rows'].append(row)
        (WORK / 'empty-trivia-perf.json').write_text(json.dumps(results, indent=2))
        print(f'{mode:5} {fixture.name:30} base={medians["base"]:.3f}ms candidate={medians["candidate"]:.3f}ms delta={delta:+.2f}%', flush=True)


