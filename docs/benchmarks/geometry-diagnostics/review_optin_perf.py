import os
import hashlib,json,statistics,subprocess
from pathlib import Path
root=Path(os.environ['SLOPIFC_BENCH_CANDIDATE']); work=Path(os.environ['SLOPIFC_BENCH_OUTPUT'])
fixtures=[Path(os.environ['SLOPIFC_BENCH_SAMPLES'])/f'model_{i}.ifc' for i in [190,109,93]]+[Path(os.environ['SLOPIFC_BENCH_MAPPED'])]
result={'method':'Zig0.16 ReleaseFast; same parsed file; 2 warmup rounds; 21 alternating rounds for off/summary/detail128; build timing excludes parse/hash/disposal; flags0x188; no concurrent builds or benchmarks','driver_sha256':hashlib.sha256((work/'diagnostics_benchmark.exe').read_bytes()).hexdigest(),'rows':[]}
for fixture in fixtures:
    proc=subprocess.run([str(work/'diagnostics_benchmark.exe'),str(fixture),'21','0x188'],cwd=root,text=True,capture_output=True,timeout=240)
    (work/f'{fixture.stem}-diagnostics-raw.jsonl').write_text(proc.stdout)
    if proc.returncode:
        raise RuntimeError((str(fixture),proc.returncode,proc.stderr))
    rows=[json.loads(line) for line in proc.stdout.splitlines()]
    modes={m:[row for row in rows if row['mode']==m] for m in ['off','summary','detail128']}
    for m,values in modes.items():
        assert len({(v['hash'],v['instances'],v['geometries']) for v in values})==1,(fixture,m)
    medians={m:statistics.median(v['ns']/1e6 for v in values) for m,values in modes.items()}
    result['rows'].append({'fixture':str(fixture),'sha256':hashlib.sha256(fixture.read_bytes()).hexdigest(),'median_ms':medians,'all_modes_hash_equal':len({v['hash'] for v in rows})==1,'samples':rows})
    (work/'diagnostics-optin-perf.json').write_text(json.dumps(result,indent=2))
    print(fixture.name,medians,'hashes_equal',result['rows'][-1]['all_modes_hash_equal'],'coverage',modes['detail128'][0]['coverage'],flush=True)
