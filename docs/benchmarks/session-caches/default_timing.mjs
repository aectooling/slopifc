import { readFile, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';
const paths={base:process.env.SLOPIFC_BASE,candidate:process.env.SLOPIFC_CAND};
const wasm=await readFile(paths.base+'/zig-out/wasm/slopifc.wasm');
const runtimes={};
for(const [key,root] of Object.entries(paths)){
  const {createSlopIfc}=await import(pathToFileURL(root+'/packages/wasm/dist/index.js'));
  runtimes[key]=await createSlopIfc({wasmBinary:wasm});
}
const rows=[],ids=[];
for(let i=0;i<5000;i++){
  const id=100+i*4;ids.push(id);
  rows.push(`#${id}=IFCWALL('wall-${i}',$,'Wall ${i}',$,$,$,$,$,.STANDARD.);`,
    `#${id+1}=IFCPROPERTYSET('pset-${i}',$,'Properties',$,(#${id+2}));`,
    `#${id+2}=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('${'x'.repeat(512)}-${i}'),$);`,
    `#${id+3}=IFCRELDEFINESBYPROPERTIES('rel-${i}',$,$,$,(#${id}),#${id+1});`);
}
const source=new TextEncoder().encode("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;"+rows.join('')+'ENDSEC;END-ISO-10303-21;');
async function sample(runtime){
  global.gc();
  const session=await runtime.openSession(source,{worker:false});
  const snapshot=await session.prepareSnapshot({render:false});
  try{
    const start=performance.now();
    for(const id of ids)await session.getElementData(id);
    const cold=performance.now();
    for(let pass=0;pass<3;pass++)for(const id of ids)await session.getElementData(id);
    const hot=performance.now();
    const hash=createHash('sha256');
    for(const id of ids)hash.update(JSON.stringify(await session.getElementData(id)));
    return {cold_ms:cold-start,hot15000_ms:hot-cold,hash:hash.digest('hex'),metrics:session.getCacheMetrics(),native:await session.getMemoryStats()};
  }finally{snapshot.dispose();session.dispose();}
}
for(let i=0;i<3;i++)for(const runtime of Object.values(runtimes))await sample(runtime);
const runs={base:[],candidate:[]};
for(let i=0;i<25;i++)for(const key of(i%2?['candidate','base']:['base','candidate']))runs[key].push(await sample(runtimes[key]));
const median=values=>[...values].sort((a,b)=>a-b)[Math.floor(values.length/2)];
const summary=Object.fromEntries(Object.entries(runs).map(([key,values])=>[key,{cold_ms:median(values.map(x=>x.cold_ms)),hot15000_ms:median(values.map(x=>x.hot15000_ms))}]));
if(new Set([...runs.base,...runs.candidate].map(x=>x.hash)).size!==1)throw Error('output mismatch');
const sha=data=>createHash('sha256').update(data).digest('hex');
await writeFile(process.env.SLOPIFC_OUTPUT,JSON.stringify({method:'identical WASM binary; one runtime per JS package;3warmups25alternating pairs;5000unique definitions cold followed by15000hot selections; excludes open/preparation/GC/outputhash; native state and decoded output compared',node:process.version,paths,wasm_sha256:sha(wasm),source_sha256:sha(source),summary,runs},null,2)+'\n');
console.log(JSON.stringify(summary));
