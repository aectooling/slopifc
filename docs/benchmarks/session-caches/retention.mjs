import { readFile, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';
const root=process.env.SLOPIFC_LIBRARY;
const { createSlopIfc }=await import(pathToFileURL(root+'/packages/wasm/dist/index.js'));
const wasm=await readFile(root+'/zig-out/wasm/slopifc.wasm');
const runtime=await createSlopIfc({wasmBinary:wasm});
const cap=process.env.SLOPIFC_CACHE_LIMIT === undefined ? undefined : Number(process.env.SLOPIFC_CACHE_LIMIT);
const heap=()=>{global.gc(); return process.memoryUsage().heapUsed};
const cases=[];
for(const shared of [true,false]){
  const rows=[],ids=[];
  for(let i=0;i<5000;i++){
    const id=100+i*4,definition=shared?101:id+1;
    ids.push(id);
    rows.push(`#${id}=IFCWALL('wall-${i}',$,'Wall ${i}',$,$,$,$,$,.STANDARD.);`);
    if(!shared||i===0) rows.push(`#${id+1}=IFCPROPERTYSET('pset-${i}',$,'Properties',$,(#${id+2}));`,
      `#${id+2}=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('${'x'.repeat(512)}-${i}'),$);`);
    rows.push(`#${id+3}=IFCRELDEFINESBYPROPERTIES('rel-${i}',$,$,$,(#${id}),#${definition});`);
  }
  const source=new TextEncoder().encode("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;"+rows.join('')+'ENDSEC;END-ISO-10303-21;');
  const cycles=[];
  for(let cycle=0;cycle<3;cycle++){
    const before=heap();
    let session=await runtime.openSession(source,{worker:false,maxCacheEntries:cap});
    let snapshot=await session.prepareSnapshot({render:false,includeElementData:false});
    const prepared=heap(),passes=[];
    for(let pass=0;pass<3;pass++){
      for(const id of ids) await session.getElementData(id);
      passes.push({heap_used_bytes:heap(),metrics:session.getCacheMetrics()});
    }
    const native=await session.getMemoryStats();
    let cleared;
    if(session.clearCache){
      await session.clearCache();
      cleared={heap_used_bytes:heap(),metrics:session.getCacheMetrics()};
    }
    session.dispose();snapshot.dispose();session=null;snapshot=null;
    cycles.push({before_heap_bytes:before,prepared_heap_bytes:prepared,passes,cleared,native,disposed_heap_bytes:heap()});
  }
  cases.push({shared,products:ids.length,source_bytes:source.length,source_sha256:createHash('sha256').update(source).digest('hex'),cycles});
}
const report={method:'Node --expose-gc, local sessions; sequential5000 selections repeated3times,3load/unloadcycles; process heap after explicit GC is an estimate, not exact cache payload size; no returned snapshots retained',cap:cap??'unlimited',node:process.version,library:root,wasm_sha256:createHash('sha256').update(wasm).digest('hex'),cases};
await writeFile(process.env.SLOPIFC_OUTPUT,JSON.stringify(report,null,2)+'\n');
for(const item of cases)console.log(JSON.stringify({shared:item.shared,cycles:item.cycles.map(c=>({prepared:c.prepared_heap_bytes,passes:c.passes.map(p=>p.heap_used_bytes),disposed:c.disposed_heap_bytes,metrics:c.passes[2].metrics}))}));
