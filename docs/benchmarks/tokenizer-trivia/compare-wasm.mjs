import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { performance } from 'node:perf_hooks';
import { pathToFileURL } from 'node:url';
import { resolve, join } from 'node:path';

const roots = {
  main: resolve(process.env.SLOPIFC_BASE),
  integration: resolve(process.env.SLOPIFC_INTEGRATION),
  inline: resolve(process.env.SLOPIFC_CAND),
};
const output = resolve(process.env.SLOPIFC_OUTPUT);
const repeats = Number(process.env.SLOPIFC_REPEATS ?? 25);
const warmups = Number(process.env.SLOPIFC_WARMUPS ?? 5);
const expected = {
  main: '5e64492feedea73eec2815d550a6f68f245855160ac8c7975ea034ee16c35e53',
  integration: '1fc2bbdfbecd311ce6710fe4691fca65421a6e1c192755147f84f72662a6d43a',
  inline: '5eb58f1a678587bd2742727d93f6427d2f704bba61748f3acfae5725889a7c58',
};
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const binaries = {};
for (const [key, root] of Object.entries(roots)) {
  binaries[key] = await readFile(join(root, 'zig-out/wasm/slopifc.wasm'));
  if (sha(binaries[key]) !== expected[key]) throw new Error(`Unrecorded artifact ${key}`);
}
const { createSlopIfc } = await import(pathToFileURL(join(roots.main, 'packages/wasm/dist/index.js')).href);
const runtimes = {};
for (const [key, wasmBinary] of Object.entries(binaries)) runtimes[key] = await createSlopIfc({ wasmBinary });
const paths = Object.fromEntries([190, 109, 93].map(number => [`model_${number}`, join(process.env.SLOPIFC_SAMPLES, `model_${number}.ifc`)]));
paths.mapped5000 = process.env.SLOPIFC_MAPPED;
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
async function sample(runtime, source, hashOutput) {
  global.gc?.();
  const start = performance.now();
  const model = await runtime.open(source);
  const opened = performance.now();
  try {
    const prepared = await model.prepare({ render: { subtractOpenings: false } });
    const finished = performance.now();
    return { open_ms: opened - start, prepare_ms: finished - opened,
      ...(hashOutput ? { hash: digest(prepared.renderData), memory: model.getMemoryStats() } : {}) };
  } finally { model.close(); }
}
const median = values => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)];
const orders = [['main', 'integration', 'inline'], ['inline', 'integration', 'main'], ['integration', 'main', 'inline'], ['inline', 'main', 'integration'], ['main', 'inline', 'integration'], ['integration', 'inline', 'main']];
const result = {
  sources: { main: 'c78e547', integration: 'b2fdccd', inline: 'b2fdccd plus pub inline fn skipTrivia; uncommitted isolated variant' },
  flags: process.execArgv, node: process.version, repeats, warmups, wrapper: roots.main,
  compiler: 'Zig0.16.0', mode: 'ReleaseFast',
  method: 'One runtime/module per exact artifact; fresh model/instance per sample; explicit GC before open; six rotating triplet orders; parse/import/hash/stats/close excluded from prepare; opening subtraction disabled in all versions; no profiler.',
  binaries: Object.fromEntries(Object.entries(binaries).map(([key, bytes]) => [key, { bytes: bytes.length, sha256: sha(bytes) }])), cases: [],
};
await mkdir(output, { recursive: true });
for (const [name, path] of Object.entries(paths)) {
  if (process.env.SLOPIFC_CASE && process.env.SLOPIFC_CASE !== name) continue;
  const source = await readFile(path);
  for (let i = 0; i < warmups; i++) for (const key of orders[i % orders.length]) await sample(runtimes[key], source, false);
  const runs = { main: [], integration: [], inline: [] };
  const measuredOrders = [];
  for (let i = 0; i < repeats; i++) {
    const order = orders[i % orders.length]; measuredOrders.push(order);
    for (const key of order) runs[key].push(await sample(runtimes[key], source, true));
  }
  const hashes = new Set(Object.values(runs).flat().map(row => row.hash));
  if (hashes.size !== 1) throw new Error(`Geometry mismatch ${name}`);
  const summaries = Object.fromEntries(Object.entries(runs).map(([key, rows]) => [key, {
    open_ms: median(rows.map(row => row.open_ms)), prepare_ms: median(rows.map(row => row.prepare_ms)), memory: rows[0].memory,
  }]));
  const comparison = {};
  for (const [left, right] of [['integration', 'inline'], ['main', 'inline'], ['main', 'integration']]) {
    comparison[`${right}_vs_${left}`] = {
      ratio_of_medians_percent: (summaries[right].prepare_ms / summaries[left].prepare_ms - 1) * 100,
      median_paired_percent: median(runs[left].map((row, i) => (runs[right][i].prepare_ms / row.prepare_ms - 1) * 100)),
    };
  }
  result.cases.push({ name, source_bytes: source.length, source_sha256: sha(source), hash: [...hashes][0], summaries, comparison, orders: measuredOrders, runs });
  await writeFile(join(output, 'comparison.json'), JSON.stringify(result, null, 2));
  console.log(JSON.stringify({ name, ms: Object.fromEntries(Object.entries(summaries).map(([key, value]) => [key, value.prepare_ms])), comparison }));
}
