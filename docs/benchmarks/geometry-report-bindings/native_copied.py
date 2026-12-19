import dataclasses, hashlib, json, os, statistics, subprocess, sys
from pathlib import Path
BASE=Path(os.environ['SLOPIFC_BASE']).resolve()
CAND=Path(os.environ['SLOPIFC_CAND']).resolve()
WORK=Path(os.environ.get('SLOPIFC_OUTPUT','.')).resolve(); WORK.mkdir(parents=True,exist_ok=True)
REPEATS=int(os.environ.get('SLOPIFC_REPEATS','9'))
if len(sys.argv)>1:
    import time, ctypes
    from ctypes import wintypes
    import numpy as np
    import slopifc
    from slopifc.geometry import GeometryOptions
    path=Path(sys.argv[1]); mode=sys.argv[2]
    with slopifc.open(path) as file:
        opts=GeometryOptions(subtract_openings=False, coordinate_to_origin=False)
        if mode!='full':
            all_ids=[entity.id for entity in file.by_type('IfcColumn')]
            opts=GeometryOptions(coordinate_to_origin=False, express_ids=all_ids if mode=='all' else all_ids[:10])
        warm=file.prepare_geometry(opts); del warm
        started=time.perf_counter_ns(); result=file.prepare_geometry(opts); elapsed=(time.perf_counter_ns()-started)/1e6
    digest=hashlib.sha256()
    def sign(value):
        if dataclasses.is_dataclass(value):
            for field in dataclasses.fields(value):
                if field.name != 'report':sign(getattr(value,field.name))
        elif isinstance(value,np.ndarray):
            digest.update(str((value.dtype.str,value.shape)).encode());digest.update(value.tobytes())
        elif isinstance(value,tuple):
            for item in value:sign(item)
        else:digest.update(str(value).encode())
    sign(result)
    class Memory(ctypes.Structure):
        _fields_=[('cb',wintypes.DWORD),('PageFaultCount',wintypes.DWORD)]+[(k,ctypes.c_size_t) for k in ['PeakWorkingSetSize','WorkingSetSize','QuotaPeakPagedPoolUsage','QuotaPagedPoolUsage','QuotaPeakNonPagedPoolUsage','QuotaNonPagedPoolUsage','PagefileUsage','PeakPagefileUsage']]
    fn=ctypes.WinDLL('psapi').GetProcessMemoryInfo;fn.argtypes=[wintypes.HANDLE,ctypes.POINTER(Memory),wintypes.DWORD];fn.restype=wintypes.BOOL
    m=Memory();m.cb=ctypes.sizeof(m);assert fn(wintypes.HANDLE(-1),ctypes.byref(m),m.cb)
    print(json.dumps({'wall_ms':elapsed,'peak_working_set_bytes':m.PeakWorkingSetSize,'signature':digest.hexdigest(),'entities':len(result.entities),'geometries':len(result.geometries),'instances':len(result.instances)}));sys.exit()
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
result={'compiler':'Zig0.16.0','mode':'ReleaseFast','repeats':REPEATS,'warmups':'one preparation per child before timed preparation','timing':'Python prepare_geometry including native preparation and copied snapshot; excludes parsing, import, output hashing','memory':'whole subprocess peak working set, includes imports/input and warmup','sources':{n:subprocess.check_output(['git','rev-parse','HEAD'],cwd=p,text=True).strip() for n,p in [('base',BASE),('candidate',CAND)]},'libraries':{n:sha(p/'zig-out/lib/_slopifc_core.dll') for n,p in [('base',BASE),('candidate',CAND)]},'rows':[]}
fixtures=[Path(os.environ['SLOPIFC_SAMPLES'])/f'model_{num}.ifc' for num in [190,109,93]]+[Path(os.environ['SLOPIFC_MAPPED'])]
if os.environ.get('SLOPIFC_MAPPED_ONLY'): fixtures=fixtures[-1:]
def run(name,fixture,mode='full'):
    root=BASE if name=='base' else CAND
    env=dict(os.environ,PYTHONPATH=str(root/'packages/python/src'))
    output=subprocess.check_output([sys.executable,__file__,str(fixture),mode],env=env,text=True,timeout=120)
    return json.loads(output)
for fixture in fixtures:
    samples={n:[] for n in ['base','candidate']}
    signature=None
    for i in range(REPEATS):
        for name in (['base','candidate'] if i%2==0 else ['candidate','base']):
            value=run(name,fixture)
            if signature is None:signature=value['signature']
            assert value['signature']==signature,(fixture,name,value)
            samples[name].append(value)
    median={name:statistics.median(v['wall_ms'] for v in values) for name,values in samples.items()}
    row={'fixture':str(fixture),'fixture_sha256':sha(fixture),'samples':samples,'medians_ms':median,'delta_percent':(median['candidate']/median['base']-1)*100}
    result['rows'].append(row)
    (WORK/'adapters-native-perf.json').write_text(json.dumps(result,indent=2))
    print(fixture.name,median,row['delta_percent'],flush=True)
