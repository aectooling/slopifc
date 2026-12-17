import ctypes
import dataclasses
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time

ROOT = Path(os.environ.get('SLOPIFC_PROFILE_WORKDIR', Path.cwd() / '.work')).resolve()
REPO = Path(os.environ.get('SLOPIFC_PROFILE_REPO', Path.cwd())).resolve()
NAMES = ['clone_calls', 'clone_bytes', 'clone_ticks', 'identity_clone_calls', 'transform_ticks',
         'bounds_vertices', 'bounds_ticks', 'shared_hits', 'packed_meshes', 'unshareable_meshes',
         'packing_ticks', 'cache_retained_bytes', 'cache_hits', 'cache_misses', 'cache_evictions',
         'cache_disabled', 'mapped_items', 'representation_maps']


def child(library, fixture, flags):
    sys.path.insert(0, str(REPO / 'packages/python/src'))
    from slopifc.geometry import _Descriptor, _copy_geometry
    import numpy as np
    lib = ctypes.CDLL(library)
    lib.slopifc_open_bytes.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    lib.slopifc_open_bytes.restype = ctypes.c_void_p
    lib.slopifc_close.argtypes = [ctypes.c_void_p]
    lib.slopifc_close.restype = None
    lib.slopifc_geometry_prepare.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_void_p)]
    lib.slopifc_geometry_prepare.restype = ctypes.c_uint32
    lib.slopifc_geometry_close.argtypes = [ctypes.c_void_p]
    lib.slopifc_geometry_close.restype = None
    lib.slopifc_geometry_descriptor.argtypes = [ctypes.c_void_p]
    lib.slopifc_geometry_descriptor.restype = ctypes.POINTER(_Descriptor)
    profiled = hasattr(lib, 'slopifc_profile_reset')
    if profiled:
        lib.slopifc_profile_reset.argtypes = []
        lib.slopifc_profile_reset.restype = None
        lib.slopifc_profile_value.argtypes = [ctypes.c_uint32]
        lib.slopifc_profile_value.restype = ctypes.c_uint64
        frequency = lib.slopifc_profile_value(31)
    source = Path(fixture).read_bytes()
    buffer = ctypes.create_string_buffer(source)
    handle = lib.slopifc_open_bytes(buffer, len(source))
    assert handle
    rows = []
    signature = None
    try:
        for repeat in range(12):
            result = ctypes.c_void_p()
            if profiled:
                lib.slopifc_profile_reset()
            started = time.perf_counter_ns()
            status = lib.slopifc_geometry_prepare(handle, flags, ctypes.byref(result))
            completed = time.perf_counter_ns()
            assert status == 0, (fixture, status)
            try:
                stats = {name: lib.slopifc_profile_value(i) for i, name in enumerate(NAMES)} if profiled else {}
                if profiled:
                    for name in NAMES:
                        if name.endswith('_ticks'):
                            stats[name.replace('_ticks', '_ms')] = stats[name] / frequency * 1000
                data = _copy_geometry(lib.slopifc_geometry_descriptor(result).contents)
                digest = hashlib.sha256()
                def visit(value):
                    if dataclasses.is_dataclass(value):
                        for field in dataclasses.fields(value):
                            visit(getattr(value, field.name))
                    elif isinstance(value, np.ndarray):
                        digest.update(str((value.dtype.str, value.shape)).encode())
                        digest.update(value.tobytes())
                    elif isinstance(value, tuple):
                        for element in value:
                            visit(element)
                    else:
                        digest.update(str(value).encode())
                visit(data)
                current = digest.hexdigest()
                assert signature in (None, current), 'unstable output'
                signature = current
                if repeat >= 3:
                    rows.append({'prepare_ms': (completed - started) / 1e6, **stats})
                summary = {'geometries': len(data.geometries), 'instances': len(data.instances),
                           'vertices': int(data.geometries.vertex_counts.sum()),
                           'indices': int(data.geometries.index_counts.sum()),
                           'vertex_bytes': sum(a.nbytes for a in data.vertex_chunks),
                           'index_bytes': sum(a.nbytes for a in data.index_chunks)}
            finally:
                lib.slopifc_geometry_close(result)
    finally:
        lib.slopifc_close(handle)
    return {'signature': signature, 'output': summary, 'samples': rows,
            'medians': {key: statistics.median(row[key] for row in rows) for key in rows[0]}}


if len(sys.argv) > 1 and sys.argv[1] == '--child':
    print(json.dumps(child(sys.argv[2], sys.argv[3], int(sys.argv[4]))))
    raise SystemExit

libraries = {'baseline': ROOT / 'baseline-ede5a30.dll', 'instrumented': ROOT / 'instrumented-ede5a30.dll'}
samples = Path(os.environ.get('SLOPIFC_SAMPLES', REPO / 'samples/2025_BIMfundamentals'))
cases = [(samples / f'model_{n}.ifc', 0x1a8) for n in (190, 109, 93)]
cases += [(ROOT / 'repeated-layer-materials.ifc', 0x188)]
cases += [(Path(item['path']), 0x188) for item in json.loads((ROOT / 'synthetic-fixtures.json').read_text())]
report = {'base': 'ede5a30480f87daef279b497182186a9ce5afdc0', 'compiler': 'Zig 0.16.0', 'optimization': 'ReleaseFast',
          'method': 'one explicitly measured DLL and parsed file per fresh child; shared snapshot helper import also loads an unused default package DLL; three warmups, nine measured preparations; parse, snapshot copy and hashes excluded; instrumentation timings are attribution with overhead, not isolated single-library controls',
          'binaries': {name: {'sha256': hashlib.sha256(path.read_bytes()).hexdigest(), 'bytes': path.stat().st_size} for name, path in libraries.items()}, 'rows': []}
for fixture, flags in cases:
    outputs = {}
    for name, library in libraries.items():
        outputs[name] = json.loads(subprocess.check_output([sys.executable, __file__, '--child', str(library), str(fixture), str(flags)], text=True))
    assert outputs['baseline']['signature'] == outputs['instrumented']['signature'], fixture
    report['rows'].append({'fixture': str(fixture), 'sha256': hashlib.sha256(fixture.read_bytes()).hexdigest(), 'flags': hex(flags), 'results': outputs})
    (ROOT / 'mapped-clone-profile.json').write_text(json.dumps(report, indent=2))
    print(fixture.name, {name: result['medians'] for name, result in outputs.items()}, flush=True)
