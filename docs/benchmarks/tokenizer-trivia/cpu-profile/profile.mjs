import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { performance } from 'node:perf_hooks';
import { Session } from 'node:inspector';
import { pathToFileURL } from 'node:url';
import { resolve, join } from 'node:path';

const [key, round = '1'] = process.argv.slice(2);
if (!['base', 'candidate'].includes(key)) throw new Error('Expected base or candidate');
const base = resolve(process.env.SLOPIFC_BASE);
const candidate = resolve(process.env.SLOPIFC_CAND);
const output = resolve(process.env.SLOPIFC_OUTPUT);
const warmups = Number(process.env.SLOPIFC_WARMUPS ?? 30);
const repeats = Number(process.env.SLOPIFC_REPEATS ?? 600);
const source = await readFile(process.env.SLOPIFC_MODEL);
const binary = await readFile(join(key === 'base' ? base : candidate, 'zig-out/wasm/slopifc.wasm'));
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const expected = { base: '5e64492feedea73eec2815d550a6f68f245855160ac8c7975ea034ee16c35e53', candidate: '1fc2bbdfbecd311ce6710fe4691fca65421a6e1c192755147f84f72662a6d43a' };
if (sha(binary) !== expected[key]) throw new Error('WASM artifact differs from the reviewed timing source');
// The same baseline JS wrapper is deliberately used with both compatible modules.
const { createSlopIfc } = await import(pathToFileURL(join(base, 'packages/wasm/dist/index.js')).href);
const runtime = await createSlopIfc({ wasmBinary: binary });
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
async function sample(hashOutput) {
  global.gc?.();
  const model = await runtime.open(source);
  try {
    const start = performance.now();
    const prepared = await model.prepare({ render: { subtractOpenings: false } });
    const ms = performance.now() - start;
    return { ms, hash: hashOutput ? digest(prepared.renderData) : undefined };
  } finally { model.close(); }
}
for (let i = 0; i < warmups; i++) await sample(false);
const session = new Session(); session.connect();
const post = (method, params = {}) => new Promise((accept, reject) => session.post(method, params, (error, result) => error ? reject(error) : accept(result)));
await post('Profiler.enable');
await post('Profiler.setSamplingInterval', { interval: 200 });
await post('Profiler.start');
const samples = [];
for (let i = 0; i < repeats; i++) samples.push(await sample(i === 0 || i === repeats - 1));
const { profile } = await post('Profiler.stop');
session.disconnect();
const hashes = [...new Set(samples.map(row => row.hash).filter(Boolean))];
if (hashes.length !== 1) throw new Error('Profile output changed');
await mkdir(output, { recursive: true });
await writeFile(join(output, `${key}-${round}.cpuprofile`), JSON.stringify(profile));
const sorted = samples.map(row => row.ms).sort((a, b) => a - b);
const result = {
  key, round, source_sha256: sha(source), binary_sha256: sha(binary), binary_bytes: binary.length,
  wrapper: base, node: process.version, flags: process.execArgv, warmups, repeats, sampling_interval_us: 200,
  method: 'Fresh process per profile; baseline JS wrapper for both; one shared module but fresh instance/model per iteration; explicit GC before open; profile includes open/close/GC, attribution must filter prepare descendants; timings include profiler overhead and are not the regression control.',
  output_hash: hashes[0], prepare_median_ms: sorted[Math.floor(sorted.length / 2)], samples,
};
await writeFile(join(output, `${key}-${round}.json`), JSON.stringify(result, null, 2));
console.log(JSON.stringify({ key, round, samples: repeats, prepare_median_ms: result.prepare_median_ms, hash: hashes[0], profile_nodes: profile.nodes.length, profile_samples: profile.samples.length }));
