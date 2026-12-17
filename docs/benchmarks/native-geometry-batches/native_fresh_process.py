"""Raw mapped control with one DLL per process, avoiding shared-DLL placement."""
import ctypes
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time


def child(library, fixture):
    lib = ctypes.CDLL(library)
    lib.slopifc_open_bytes.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    lib.slopifc_open_bytes.restype = ctypes.c_void_p
    lib.slopifc_close.argtypes = [ctypes.c_void_p]
    lib.slopifc_close.restype = None
    lib.slopifc_geometry_prepare.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_void_p)]
    lib.slopifc_geometry_prepare.restype = ctypes.c_uint32
    lib.slopifc_geometry_close.argtypes = [ctypes.c_void_p]
    lib.slopifc_geometry_close.restype = None
    source = Path(fixture).read_bytes()
    buffer = ctypes.create_string_buffer(source)
    handle = lib.slopifc_open_bytes(buffer, len(source))
    assert handle
    rows = []
    try:
        for index in range(106):
            result = ctypes.c_void_p()
            start = time.perf_counter_ns()
            status = lib.slopifc_geometry_prepare(handle, 0x188, ctypes.byref(result))
            prepared = time.perf_counter_ns()
            assert status == 0, status
            lib.slopifc_geometry_close(result)
            closed = time.perf_counter_ns()
            if index >= 5:
                rows.append({'prepare_ms': (prepared-start)/1e6, 'close_ms': (closed-prepared)/1e6})
    finally:
        lib.slopifc_close(handle)
    return {'runs': rows, 'medians': {key: statistics.median(row[key] for row in rows) for key in rows[0]}}


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--child':
        print(json.dumps(child(sys.argv[2], sys.argv[3])))
    else:
        paths = {name: Path(os.environ[var]).resolve() / 'zig-out/lib/_slopifc_core.dll'
                 for name, var in [('base', 'SLOPIFC_BASE'), ('candidate', 'SLOPIFC_CAND')]}
        fixture = Path(os.environ['SLOPIFC_MAPPED']).resolve()
        output = Path(os.environ['SLOPIFC_OUTPUT']).resolve()
        output.mkdir(parents=True, exist_ok=True)
        runs = {name: [] for name in paths}
        for pair in range(9):
            for name in (list(paths) if pair % 2 == 0 else list(reversed(paths))):
                result = subprocess.run([sys.executable, __file__, '--child', str(paths[name]), str(fixture)],
                                        capture_output=True, text=True, check=True)
                runs[name].append(json.loads(result.stdout))
        medians = {name: statistics.median(row['medians']['prepare_ms'] for row in rows) for name, rows in runs.items()}
        report = {
            'flags': '0x188',
            'method': '9 alternating fresh process pairs; one DLL and parsed handle per child; 5 warmups and 101 samples; medians of process medians; parse and output copy excluded',
            'binaries': {name: {'bytes': path.stat().st_size, 'sha256': hashlib.sha256(path.read_bytes()).hexdigest()} for name, path in paths.items()},
            'fixture': str(fixture), 'fixture_sha256': hashlib.sha256(fixture.read_bytes()).hexdigest(),
            'prepare_medians_ms': medians,
            'prepare_delta_percent': (medians['candidate']/medians['base']-1)*100,
            'runs': runs,
        }
        (output / 'adapters-raw-fresh-process.json').write_text(json.dumps(report, indent=2) + '\n')
        print(json.dumps({key: value for key, value in report.items() if key != 'runs'}, indent=2))
