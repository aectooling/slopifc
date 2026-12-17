import os
import json,os,statistics,subprocess,sys
from pathlib import Path
root=Path(os.environ['SLOPIFC_BENCH_CANDIDATE']);work=Path(os.environ['SLOPIFC_BENCH_OUTPUT']);fixture=Path(os.environ['SLOPIFC_BENCH_MAPPED'])
samples={name:[] for name in ['base','candidate']}
for i in range(25):
    for name in (['base','candidate'] if i%2==0 else ['candidate','base']):
        folder=Path(os.environ['SLOPIFC_BENCH_BASE']) if name=='base' else root
        env=dict(os.environ,PYTHONPATH=str(folder/'packages/python/src'))
        value=json.loads(subprocess.check_output([sys.executable,str(Path(__file__).with_name('review_native_perf.py')),str(fixture),'full'],env=env,text=True,timeout=120))
        samples[name].append(value)
assert len({v['signature'] for rows in samples.values() for v in rows})==1
medians={name:statistics.median(v['wall_ms'] for v in rows) for name,rows in samples.items()}
result={'fixture':str(fixture),'method':'targeted 25-pair alternating-order confirmation of mapped disabled-path result; each child one untimed warmup then timed prepare/copy','samples':samples,'median_ms':medians,'delta_percent':(medians['candidate']/medians['base']-1)*100}
(work/'diagnostics-mapped-confirmation.json').write_text(json.dumps(result,indent=2))
print(json.dumps({k:v for k,v in result.items() if k!='samples'}))
for name,rows in samples.items():
    values=sorted(v['wall_ms'] for v in rows)
    print(name,'range',values[0],values[-1],'quartiles',statistics.quantiles(values,n=4))
