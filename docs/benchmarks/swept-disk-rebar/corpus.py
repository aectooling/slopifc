"""Run with PYTHONPATH=packages/python/src after `zig build python -Doptimize=fast`."""
import collections
import ctypes
import hashlib
import json
import re
import sys
import time
from pathlib import Path
import slopifc

def memory():
    class Counters(ctypes.Structure):
        _fields_ = [('cb',ctypes.c_ulong),('faults',ctypes.c_ulong)]+[(n,ctypes.c_size_t) for n in ['peak_working_set','working_set','peak_paged','paged','peak_nonpaged','nonpaged','pagefile','peak_pagefile']]
    c=Counters();c.cb=ctypes.sizeof(c)
    fn=ctypes.windll.psapi.GetProcessMemoryInfo
    fn.argtypes=[ctypes.c_void_p,ctypes.c_void_p,ctypes.c_ulong]
    fn.restype=ctypes.c_int
    if not fn(ctypes.c_void_p(-1),ctypes.byref(c),c.cb):raise ctypes.WinError()
    return c.working_set,c.peak_working_set

for name in sys.argv[1:]:
    path=Path(name) if '/' in name or '\\' in name else Path('samples/2026_BIMprojects')/(name+'.ifc')
    source=path.read_text(encoding='utf-8'); types={int(m[1]):m[2] for m in re.finditer(r'#(\d+)\s*=\s*(\w+)\(',source)}
    sweep_ids={i for i,t in types.items() if t=='IFCSWEPTDISKSOLID'}
    del source
    with slopifc.open(path) as f:
        runs=[]
        for i in range(4):
            t=time.perf_counter()
            g=f.prepare_geometry(slopifc.GeometryOptions(coordinate_to_origin=True,diagnostics='best_effort',diagnostic_capacity=20000))
            runs.append((time.perf_counter()-t)*1000)
            if i<3:del g
        assert g.report is not None and not g.report['truncated']
        ids=list(map(int,g.geometries.representation_item_ids)); emitted=set(ids)&sweep_ids
        reasons=collections.Counter()
        for r in g.report['records']:
            if int(r['item_id']) in sweep_ids or int(r['source_id']) in sweep_ids:
                reasons[(r['reason'],r['detail'])]+=r['occurrences']
        hash=hashlib.sha256()
        for a in [*g.vertex_chunks,*g.index_chunks,g.geometries.representation_item_ids,g.instances.geometry_indices,g.instances.entity_indices,g.instances.matrices]:hash.update(a.tobytes())
        payload=sum(a.nbytes for a in [*g.vertex_chunks,*g.index_chunks,g.instances.matrices])
        rss,peak=memory()
        print(json.dumps(dict(model=name,instances=len(g.instances),products=len(set(map(int,g.instances.entity_indices))),meshes=len(ids),swept_definitions=len(sweep_ids),swept_emitted=len(emitted),swept_omitted=len(sweep_ids-emitted),swept_diagnostics={':'.join(k):v for k,v in reasons.items()},triangles=int(g.geometries.index_counts.sum())//3,instance_triangles=int(g.geometries.index_counts[g.instances.geometry_indices].sum())//3,prepare_ms=runs[1:],payload_bytes=payload,working_set=rss,peak_working_set=peak,hash=hash.hexdigest(),coverage=g.report['counts'])),flush=True)
