import ctypes, dataclasses, hashlib, json, os, statistics, time
from pathlib import Path
import numpy as np
import slopifc
from slopifc import _lib
from slopifc.geometry import _configure, _copy_geometry

_configure(_lib)
cases=[]
for name in ['model_190.ifc','model_109.ifc','model_93.ifc']:
    source=Path(os.environ['SLOPIFC_SAMPLES'])/name
    with slopifc.open(source) as model:
        owned=ctypes.c_void_p()
        assert _lib.slopifc_geometry_prepare(model._handle,0x188,ctypes.byref(owned))==0
        try:
            descriptor=_lib.slopifc_geometry_descriptor(owned).contents
            for _ in range(5): _copy_geometry(descriptor)
            rows=[]
            for _ in range(101):
                start=time.perf_counter_ns(); geometry=_copy_geometry(descriptor); stop=time.perf_counter_ns()
                rows.append((stop-start)/1e6)
                del geometry
            geometry=_copy_geometry(descriptor)
            arrays=[]
            def collect(value):
                if isinstance(value,np.ndarray):arrays.append(value)
                elif dataclasses.is_dataclass(value):
                    for field in dataclasses.fields(value):collect(getattr(value,field.name))
                elif isinstance(value,(tuple,list)):
                    for child in value:collect(child)
            collect(geometry)
            cases.append({'fixture':str(source),'fixture_sha256':hashlib.sha256(source.read_bytes()).hexdigest(),
                          'copy_median_ms':statistics.median(rows),'copy_samples_ms':rows,
                          'copied_array_bytes':sum(array.nbytes for array in arrays),'arrays':len(arrays),
                          'geometries':len(geometry.geometries),'instances':len(geometry.instances)})
        finally:_lib.slopifc_geometry_close(owned)
Path(os.environ['SLOPIFC_OUTPUT']).write_text(json.dumps({'method':'existing _copy_geometry on a persistent native descriptor;5warmups101samples; excludes native preparation/close, includes descriptor validation, NumPy copies, names decode and Python object construction; warm cached source buffers','cases':cases},indent=2)+'\n')
for case in cases:print({key:value for key,value in case.items() if key!='copy_samples_ms'})
