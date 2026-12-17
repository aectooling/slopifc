import {readFile, writeFile} from 'node:fs/promises';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {gzipSync} from 'node:zlib';
import {pathToFileURL, fileURLToPath} from 'node:url';
import {join} from 'node:path';
import {performance} from 'node:perf_hooks';

const roots={base:process.env.SLOPIFC_BASE,candidate:process.env.SLOPIFC_CAND};
const fixture=join(process.env.SLOPIFC_SAMPLES,'model_190.ifc');
if (process.argv[2]==='child') {
  const root=roots[process.argv[3]];
  const binary=await readFile(join(root,'packages/wasm/dist/slopifc.wasm'));
  const source=await readFile(fixture);
  const before=performance.now();
  const {createSlopIfc}=await import(pathToFileURL(join(root,'packages/wasm/dist/index.js')).href);
  const imported=performance.now();
  const runtime=await createSlopIfc({wasmBinary:binary});
  const compiled=performance.now();
  const model=await runtime.open(source);
  const opened=performance.now();
  try {
    const prepared=await model.prepare();
    const finished=performance.now();
    console.log(JSON.stringify({import_ms:imported-before,compile_ms:compiled-imported,open_ms:opened-compiled,
      first_prepare_ms:finished-opened,total_ms:finished-before,memory:model.getMemoryStats(),
      entities:prepared.renderData.entities.count,instances:prepared.renderData.instances.count}));
  } finally {model.close();}
} else {
  const sha=bytes=>createHash('sha256').update(bytes).digest('hex');
  const sources={};
  for (const [key,root] of Object.entries(roots)) {
    const binary=await readFile(join(root,'packages/wasm/dist/slopifc.wasm'));
    sources[key]={head:execFileSync('git',['rev-parse','HEAD'],{cwd:root,encoding:'utf8'}).trim(),bytes:binary.length,gzip_bytes:gzipSync(binary).length,sha256:sha(binary)};
  }
  const runs={base:[],candidate:[]};
  for (let i=0;i<25;i++) for (const key of (i%2===0?['base','candidate']:['candidate','base'])) {
    runs[key].push(JSON.parse(execFileSync(process.execPath,[fileURLToPath(import.meta.url),'child',key],{encoding:'utf8',timeout:120000})));
  }
  const median=values=>[...values].sort((a,b)=>a-b)[Math.floor(values.length/2)];
  const metrics=['import_ms','compile_ms','open_ms','first_prepare_ms','total_ms'];
  const summary=Object.fromEntries(Object.entries(runs).map(([key,values])=>[key,Object.fromEntries(metrics.map(metric=>[metric,median(values.map(v=>v[metric]))]))]));
  const result={node:process.version,method:'25 alternating fresh-process pairs, each revision uses own JS wrapper, file reading and process startup excluded; compile and first default render measured separately',sources,fixture_sha256:sha(await readFile(fixture)),summary,runs};
  await writeFile(join(process.env.SLOPIFC_OUTPUT,'startup.json'),JSON.stringify(result,null,2)+'\n');
  console.log(JSON.stringify({sources,summary}));
}

