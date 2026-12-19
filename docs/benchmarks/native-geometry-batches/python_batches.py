import ctypes, hashlib, json, os, statistics, subprocess, sys, time
from pathlib import Path

if len(sys.argv) == 3:
    from ctypes import wintypes
    import numpy as np
    import slopifc
    path, mode = Path(sys.argv[1]), sys.argv[2]
    options = slopifc.GeometryOptions(subtract_openings=False, coordinate_to_origin=False)
    limits = slopifc.GeometryBatchOptions(
        target_bytes=(512 if mode == 'single' else 1) * 1024 * 1024,
        output_limit_bytes=(512 if mode == 'single' else 64) * 1024 * 1024)

    def run(model, verify):
        start = time.perf_counter_ns()
        stream = model.iter_geometry(options, batches=limits)
        elapsed = time.perf_counter_ns() - start
        first = None
        signatures, retained = [], []
        count, copied_bytes = 0, 0
        try:
            while True:
                start = time.perf_counter_ns()
                try:
                    geometry = next(stream)
                except StopIteration:
                    elapsed += time.perf_counter_ns() - start
                    break
                elapsed += time.perf_counter_ns() - start
                if first is None:
                    first = elapsed
                count += 1
                if verify:
                    for index in range(len(geometry.instances)):
                        mesh_id = int(geometry.instances.geometry_indices[index])
                        material_id = int(geometry.instances.material_indices[index])
                        entity_id = int(geometry.entities.express_ids[int(geometry.instances.entity_indices[index])])
                        mesh = geometry.mesh(mesh_id)
                        digest = hashlib.sha256()
                        digest.update(f'{entity_id}:{int(geometry.geometries.representation_item_ids[mesh_id])}'.encode())
                        for array in (mesh.vertices, mesh.triangles, geometry.instances.matrices[index],
                                      geometry.world_from_model, geometry.materials.rgba[material_id]):
                            digest.update(array.tobytes())
                        if mesh.normals is not None:
                            digest.update(mesh.normals.tobytes())
                        digest.update(geometry.materials.names[material_id].encode())
                        signatures.append(digest.hexdigest())
                if mode == 'retained':
                    retained.append(geometry)
                else:
                    del geometry
            memory = stream.memory
            report = stream.report
        finally:
            start = time.perf_counter_ns()
            stream.close()
            elapsed += time.perf_counter_ns() - start
        return {'total_ms':elapsed/1e6, 'first_ms':(first or elapsed)/1e6,
                'batches':count, 'memory':memory, 'coverage':report['counts'],
                'signature':hashlib.sha256(''.join(sorted(signatures)).encode()).hexdigest()}

    with slopifc.open(path) as model:
        run(model, False)
        result = run(model, True)
    class Memory(ctypes.Structure):
        _fields_=[('cb',wintypes.DWORD),('PageFaultCount',wintypes.DWORD)]+[(name,ctypes.c_size_t) for name in (
            'PeakWorkingSetSize','WorkingSetSize','QuotaPeakPagedPoolUsage','QuotaPagedPoolUsage',
            'QuotaPeakNonPagedPoolUsage','QuotaNonPagedPoolUsage','PagefileUsage','PeakPagefileUsage')]
    getter=ctypes.WinDLL('psapi').GetProcessMemoryInfo
    getter.argtypes=[wintypes.HANDLE,ctypes.POINTER(Memory),wintypes.DWORD]
    getter.restype=wintypes.BOOL
    memory=Memory(); memory.cb=ctypes.sizeof(memory)
    assert getter(wintypes.HANDLE(-1),ctypes.byref(memory),memory.cb)
    result['process_peak_bytes']=memory.PeakWorkingSetSize
    print(json.dumps(result))
    sys.exit()

root=Path(os.environ['SLOPIFC_CAND']).resolve()
output=Path(os.environ['SLOPIFC_OUTPUT']).resolve()
fixtures=[Path(os.environ['SLOPIFC_SAMPLES'])/f'model_{n}.ifc' for n in (109,93)]
fixtures.append(Path(os.environ['SLOPIFC_MAPPED']))
result={'method':'Windows Zig0.16 ReleaseFast; copied Python batches, create+pull/copy+close timing excludes hashing, parse and report/memory snapshots. One warmup and nine rotating mode orders. Whole-process RSS includes parsing/imports/warmup/hash temporaries; retained mode holds all NumPy batches. All flags0x188. Single512MiB output versus1MiB target64MiB output, other budgets identical.',
        'head':subprocess.check_output(['git','rev-parse','HEAD'],cwd=root,text=True).strip(),
        'library_sha256':hashlib.sha256((root/'zig-out/lib/_slopifc_core.dll').read_bytes()).hexdigest(), 'rows':[]}
for fixture in fixtures:
    modes=['single','released','retained']
    samples={mode:[] for mode in modes}
    signature=None
    for repeat in range(9):
        for mode in modes[repeat%3:]+modes[:repeat%3]:
            value=json.loads(subprocess.check_output([sys.executable,__file__,str(fixture),mode],
                env=dict(os.environ,PYTHONPATH=str(root/'packages/python/src')),text=True))
            key=(value['signature'],value['coverage'])
            if signature is None: signature=key
            assert key==signature,(fixture,mode,'output mismatch')
            samples[mode].append(value)
    summary={mode:{field:statistics.median(row[field] for row in rows) for field in ('total_ms','first_ms','process_peak_bytes','batches')} for mode,rows in samples.items()}
    result['rows'].append({'fixture':str(fixture),'fixture_sha256':hashlib.sha256(fixture.read_bytes()).hexdigest(),'summary':summary,'samples':samples})
    (output/'python-batches.json').write_text(json.dumps(result,indent=2)+'\n')
    print(fixture.name,summary,flush=True)
