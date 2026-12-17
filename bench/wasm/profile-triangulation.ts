#!/usr/bin/env bun
/** Synthetic convex/concave profile preparation. Opening, hashing, and close are untimed. */
import { createHash } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { readFileSync, mkdirSync, writeFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { arch, platform, release } from 'node:os'

const scriptRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../..')
let sourceRoot = scriptRoot
let out = resolve(scriptRoot, 'bench/results/profile-triangulation.json')
let repeat = 101
for (let i = 2; i < process.argv.length; i++) {
  const arg = process.argv[i]
  if (arg === '--source-root') sourceRoot = resolve(process.argv[++i])
  else if (arg === '--out') out = resolve(process.argv[++i])
  else if (arg === '--repeat') repeat = Number(process.argv[++i])
  else throw new Error(`Unknown option: ${arg}`)
}
if (!Number.isSafeInteger(repeat) || repeat <= 0) throw new Error('--repeat must be positive')
const hash = (bytes: string | Uint8Array) => createHash('sha256').update(bytes).digest('hex')
const git = (...args: string[]) => execFileSync('git', args, { cwd: sourceRoot, encoding: 'utf8' }).trim()
const artifact = resolve(sourceRoot, 'zig-out/wasm/slopifc.wasm')
const wasm = readFileSync(artifact)
const { createSlopIfc } = await import(pathToFileURL(resolve(sourceRoot, 'packages/wasm/src/core/runtime.ts')).href)
const runtime = await createSlopIfc({ wasmBinary: wasm })
const options = { render: { subtractOpenings: false } }
const median = (samples: number[]) => {
  const sorted = [...samples].sort((a, b) => a - b)
  const mid = Math.floor(sorted.length / 2)
  return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
}

function fixture(n: number, concave: boolean) {
  const points = Array.from({ length: n }, (_, i) => {
    const r = concave && i % 2 ? 65 : 100
    return `#${i + 1}=IFCCARTESIANPOINT((${(r * Math.cos(i * 2 * Math.PI / n)).toFixed(9)},${(r * Math.sin(i * 2 * Math.PI / n)).toFixed(9)}));`
  }).join('')
  const refs = Array.from({ length: n }, (_, i) => `#${i + 1}`).join(',') + ',#1'
  const p = n + 1
  return new TextEncoder().encode(
    "ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('t','',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;" +
    points + `#${p}=IFCPOLYLINE((${refs}));#${p + 1}=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#${p});` +
    `#${p + 2}=IFCDIRECTION((0.,0.,1.));#${p + 3}=IFCEXTRUDEDAREASOLID(#${p + 1},$,#${p + 2},1.);` +
    `#${p + 4}=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#${p + 3}));` +
    `#${p + 5}=IFCPRODUCTDEFINITIONSHAPE($,$,(#${p + 4}));` +
    `#${p + 6}=IFCWALL('0000000000000000000000',$,'Wall',$,$,$,#${p + 5},$,$);ENDSEC;END-ISO-10303-21;`,
  )
}

// Include each numeric render column, excluding memory addresses and methods.
function fingerprint(value: unknown) {
  const h = createHash('sha256')
  function visit(item: any, label: string) {
    h.update(label)
    if (ArrayBuffer.isView(item)) h.update(new Uint8Array(item.buffer, item.byteOffset, item.byteLength))
    else if (Array.isArray(item)) item.forEach((v, i) => visit(v, String(i)))
    else if (item && typeof item === 'object') {
      for (const key of Object.keys(item).sort()) visit(item[key], key)
    } else if (typeof item === 'number') h.update(String(item))
  }
  visit(value, 'render')
  return h.digest('hex')
}

const rows = []
for (const concave of [false, true]) {
  for (const n of concave ? [32, 256, 1024] : [4, 256, 1024, 2048, 4096]) {
    const source = fixture(n, concave)
    const samples: number[] = []
    let expected: string | undefined
    let error: string | null = null
    try {
      for (let r = 0; r <= repeat; r++) {
        const model = await runtime.open(source)
        try {
          const start = performance.now()
          const prepared = await model.prepare(options)
          const elapsed = performance.now() - start
          const render = prepared.renderData
          if (render?.geometries.count !== 1 || render.instances.count !== 1) throw new Error('Expected one geometry and instance')
          if (render.geometries.vertexCounts[0] !== n * 2 || render.geometries.indexCounts[0] !== (4 * n - 4) * 3) {
            throw new Error('Unexpected extrusion topology')
          }
          const actual = fingerprint(render)
          if (expected !== undefined && actual !== expected) throw new Error('Geometry changed across repetitions')
          expected = actual
          if (r > 0) samples.push(elapsed)
        } finally { model.close() }
      }
    } catch (e) { error = String(e) }
    rows.push({
      path: `synthetic/${concave ? 'concave' : 'convex'}-${n}.ifc`, size_bytes: source.byteLength,
      ok: error === null, samples_ms: samples, median_ms: samples.length ? median(samples) : null,
      entity_count: n + 7, schema: 'IFC4', error, profile_vertices: n,
      source_sha256: hash(source), render_sha256: expected,
    })
  }
}
const result = {
  schema_version: 1, benchmark: 'wasm.profile-triangulation', generated_at: new Date().toISOString(),
  environment: {
    git_commit: git('rev-parse', 'HEAD'), git_dirty: git('status', '--porcelain').length > 0,
    tracked_diff_sha256: hash(git('diff', 'HEAD', '--', 'src', 'packages/wasm/src')),
    platform: `${platform()}-${arch()}-${release()}`, runtimes: { bun: Bun.version, zig: execFileSync('zig', ['version'], { encoding: 'utf8' }).trim() },
    artifact_path: artifact, artifact_sha256: hash(wasm), harness_sha256: hash(readFileSync(fileURLToPath(import.meta.url))),
  },
  config: { repeat, warmup_per_case: 1, options, timing: 'prepare only; excludes fixture/open/validation/close', build_command: 'zig build wasm -Dwasm-optimize=fast' },
  aggregate: { attempted: rows.length, succeeded: rows.filter(r => r.ok).length, failed: rows.filter(r => !r.ok).length }, rows,
}
mkdirSync(dirname(out), { recursive: true })
writeFileSync(out, JSON.stringify(result, null, 2) + '\n')
for (const row of rows) console.log(`${row.path}: ${row.ok ? row.median_ms?.toFixed(3) + ' ms' : row.error}`)
console.log(out)
if (rows.some(row => !row.ok)) process.exitCode = 1
