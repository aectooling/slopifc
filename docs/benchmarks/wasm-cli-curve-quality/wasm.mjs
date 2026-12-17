import { readFile, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { performance } from 'node:perf_hooks';
import { pathToFileURL } from 'node:url';
import { resolve, join } from 'node:path';
import { execFileSync } from 'node:child_process';
const base=resolve(process.env.SLOPIFC_BASE);
const candidate=resolve(process.env.SLOPIFC_CAND);
const factories = Object.fromEntries(await Promise.all(Object.entries({base,candidate}).map(async ([key,root]) => [key,(await import(pathToFileURL(join(process.env.SLOPIFC_WRAPPER || root,'packages/wasm/dist/index.js')).href)).createSlopIfc])));

const binaries = {
  base: await readFile(join(base,'zig-out/wasm/slopifc.wasm')),
  candidate: await readFile(join(candidate,'zig-out/wasm/slopifc.wasm')),
};
const sha = value => createHash('sha256').update(value).digest('hex');
const sources = Object.fromEntries(await Promise.all([190,109,93].map(async n=>['model_'+n, await readFile(join(process.env.SLOPIFC_SAMPLES,'model_'+n+'.ifc'))])));
sources.mapped5000=await readFile(process.env.SLOPIFC_MAPPED);
function digest(value) {
  const hash = createHash('sha256');
  function visit(item) {
    if (ArrayBuffer.isView(item)) { hash.update(Buffer.from(item.buffer, item.byteOffset, item.byteLength)); return; }
    if (item !== null && typeof item === 'object') {
      for (const key of Object.keys(item).sort()) { if (typeof item[key] === 'function') continue; hash.update(key); visit(item[key]); }
    } else hash.update(String(item));
  }
  visit(value); return hash.digest('hex');
}
async function sample(runtime, source, mode) {
  global.gc?.();
  const start = performance.now();
  const model = await runtime.open(source);
  const opened = performance.now();
  try {
    const prepared = await model.prepare(mode === 'semantic_only' ? { render: false, semanticIndex: true } : {render:{subtractOpenings:false}});
    const finished = performance.now();
    const data = mode === 'semantic_only' ? prepared.getSemanticIndex() : prepared.renderData;
    const memory = model.getMemoryStats();
    return { open_ms: opened-start, prepare_ms: finished-opened, hash: digest(data), memory };
  } finally { model.close(); }
}
const warmups = Number(process.env.SLOPIFC_WARMUPS || 2);
const repeats = process.argv.includes('--probe') ? 1 : process.argv.includes('--repeat25') ? 25 : 9;
const runtimes = Object.fromEntries(await Promise.all(Object.entries(binaries).map(async ([key, binary]) => [key, await factories[key]({ wasmBinary: binary })])));
const output = { sources: Object.fromEntries([['base',base],['candidate',candidate]].map(([key,cwd])=>[key,execFileSync('git',['rev-parse','HEAD'],{cwd,encoding:'utf8'}).trim()])), wrapper_override: process.env.SLOPIFC_WRAPPER || null, scope: 'unfiltered geometry with opening subtraction disabled in both versions to exclude intentional empty-opening corrections; wrapper_override selects one shared JS wrapper when set; otherwise each revision uses its own wrapper', mode: 'ReleaseFast', node: process.version, execArgv: process.execArgv, warmups, method: 'one runtime per binary, explicit warmup count, GC outside timing, alternating paired order', binaries: Object.fromEntries(Object.entries(binaries).map(([k,v])=>[k,{bytes:v.length,sha256:sha(v)}])), cases: [] };
for (const [name,source] of Object.entries(sources)) for (const mode of ['default_render']) {
  if (process.env.SLOPIFC_CASE && process.env.SLOPIFC_CASE !== name) continue;
  if (repeats > 1) for (let i=0;i<warmups;i++) for (const runtime of Object.values(runtimes)) await sample(runtime,source,mode);
  const runs = { base:[],candidate:[] };
  for (let i=0;i<repeats;i++) for (const key of (i%2 === 0 ? ['base','candidate'] : ['candidate','base'])) runs[key].push(await sample(runtimes[key],source,mode));
  const all = [...runs.base,...runs.candidate];
  if (new Set(all.map(v=>v.hash)).size !== 1) throw new Error(`${name}/${mode}: output hash changed`);
  const median = xs=>[...xs].sort((a,b)=>a-b)[Math.floor(xs.length/2)];
  const summary = Object.fromEntries(Object.entries(runs).map(([key,values])=>[key,{open_ms:median(values.map(v=>v.open_ms)),prepare_ms:median(values.map(v=>v.prepare_ms)),memory:values[0].memory}]));
  const change = (summary.candidate.prepare_ms/summary.base.prepare_ms-1)*100;
  output.cases.push({name,mode,source_bytes:source.length,source_sha256:sha(source),hash:all[0].hash,prepare_change_percent:change,summary,runs});
  console.log(JSON.stringify({name,mode,prepare_change_percent:change,base_ms:summary.base.prepare_ms,candidate_ms:summary.candidate.prepare_ms,hash:all[0].hash}));
}
await writeFile(join(process.env.SLOPIFC_OUTPUT || '.', 'adapters-wasm-perf' + (repeats === 1 ? '-probe' : '') + '.json'), JSON.stringify(output,null,2)+'\n');
