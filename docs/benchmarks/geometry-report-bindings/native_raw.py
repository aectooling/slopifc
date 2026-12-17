import os, ctypes, hashlib, json, statistics, time
from pathlib import Path

BASE=Path(os.environ['SLOPIFC_BASE']).resolve()
CAND=Path(os.environ['SLOPIFC_CAND']).resolve()
OUTPUT=Path(os.environ.get('SLOPIFC_OUTPUT','.')).resolve(); OUTPUT.mkdir(parents=True,exist_ok=True)
PATHS = {'base': BASE/'zig-out/lib/_slopifc_core.dll',
         'candidate': CAND/'zig-out/lib/_slopifc_core.dll'}
LIBS = {}
for name,path in PATHS.items():
    lib = ctypes.CDLL(str(path))
    lib.slopifc_open_bytes.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    lib.slopifc_open_bytes.restype = ctypes.c_void_p
    lib.slopifc_close.argtypes = [ctypes.c_void_p]
    lib.slopifc_close.restype = None
    lib.slopifc_geometry_prepare.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_void_p)]
    lib.slopifc_geometry_prepare.restype = ctypes.c_uint32
    lib.slopifc_geometry_close.argtypes = [ctypes.c_void_p]
    lib.slopifc_geometry_close.restype = None
    LIBS[name] = lib

def sample(name, handle):
    result = ctypes.c_void_p()
    start = time.perf_counter_ns()
    status = LIBS[name].slopifc_geometry_prepare(handle, 0x188, ctypes.byref(result))
    prepared = time.perf_counter_ns()
    assert status == 0, (name,status)
    LIBS[name].slopifc_geometry_close(result)
    closed = time.perf_counter_ns()
    return {'prepare_ms': (prepared-start)/1e6, 'close_ms':(closed-prepared)/1e6}

output = {'flags':'0x188','method':'same-process raw C ABI, persistent DLLs/input handles, 5 warmups, 51 alternating pairs; excludes parse/Python validation/snapshot copy',
          'binaries':{k:{'bytes':p.stat().st_size,'sha256':hashlib.sha256(p.read_bytes()).hexdigest()} for k,p in PATHS.items()}, 'cases':[]}
fixtures = [Path(os.environ['SLOPIFC_SAMPLES'])/f'model_{n}.ifc' for n in [190,109,93]]
fixtures += [Path(os.environ['SLOPIFC_MAPPED'])]
for path in fixtures:
    source = path.read_bytes()
    buffer = ctypes.create_string_buffer(source)
    handles = {name:lib.slopifc_open_bytes(buffer,len(source)) for name,lib in LIBS.items()}
    assert all(handles.values())
    try:
        for _ in range(5):
            for name in LIBS: sample(name,handles[name])
        runs = {name:[] for name in LIBS}
        for i in range(51):
            for name in (list(LIBS) if i%2 == 0 else list(reversed(LIBS))):
                runs[name].append(sample(name,handles[name]))
        medians = {name:{k:statistics.median(row[k] for row in rows) for k in ['prepare_ms','close_ms']} for name,rows in runs.items()}
        delta = (medians['candidate']['prepare_ms']/medians['base']['prepare_ms']-1)*100
        row = {'fixture':str(path),'sha256':hashlib.sha256(source).hexdigest(),'medians':medians,'prepare_delta_percent':delta,'runs':runs}
        output['cases'].append(row)
        print(path.name,medians,delta,flush=True)
    finally:
        for name,handle in handles.items(): LIBS[name].slopifc_close(handle)
(OUTPUT/'adapters-raw-native.json').write_text(json.dumps(output,indent=2)+'\n')
