#!/usr/bin/env bun
/**
 * Corpus WASM open benchmark — times `await runtime.open(bytes)` only.
 *
 * Usage (via orchestrator): bun --expose-gc bench/wasm/open.mjs ...
 */
import { readFile, stat, mkdir, writeFile } from 'node:fs/promises'
import { dirname, resolve, relative, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { performance } from 'node:perf_hooks'
import { createSlopIfc } from '../../packages/wasm/dist/index.js'
import { spawnSync } from 'node:child_process'
import { readdirSync } from 'node:fs'

const SCHEMA_VERSION = 1
const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, '../..')
const defaultCorpus = resolve(repoRoot, 'samples')
const defaultResults = resolve(repoRoot, 'bench/results')
const defaultWasm = resolve(repoRoot, 'packages/wasm/dist/slopifc.wasm')

function usage() {
  return `Usage: bun --expose-gc bench/wasm/open.mjs [options]

Options:
  --corpus <dir>       Corpus root (default: samples/)
  --limit <n>          Limit after deterministic sort
  --repeat <n>         Measured runs per file (default: 1)
  --warmup             One untimed run on the first file
  --results-dir <dir>  Output root (default: bench/results)
  --wasm <path>        WASM artifact path
  --out <path>         Explicit JSON output path`
}

function die(message, code = 2) {
  console.error(`error: ${message}`)
  process.exit(code)
}

function parsePositiveInteger(value, option) {
  const parsed = Number(value)
  if (!Number.isSafeInteger(parsed) || parsed <= 0) {
    throw new Error(`${option} must be a positive integer`)
  }
  return parsed
}

function parseArgs(argv) {
  const args = {
    corpus: defaultCorpus,
    limit: null,
    repeat: 1,
    warmup: false,
    resultsDir: defaultResults,
    wasm: defaultWasm,
    out: null,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i]
    if (a === '--help' || a === '-h') {
      console.log(usage())
      process.exit(0)
    } else if (a === '--warmup') {
      args.warmup = true
    } else if (a === '--corpus') {
      args.corpus = resolve(argv[++i] ?? die('--corpus requires a path'))
    } else if (a === '--results-dir') {
      args.resultsDir = resolve(argv[++i] ?? die('--results-dir requires a path'))
    } else if (a === '--wasm') {
      args.wasm = resolve(argv[++i] ?? die('--wasm requires a path'))
    } else if (a === '--out') {
      args.out = resolve(argv[++i] ?? die('--out requires a path'))
    } else if (a === '--limit') {
      const value = argv[++i]
      if (value === undefined) die('--limit requires a value')
      const n = Number(value)
      if (!Number.isSafeInteger(n) || n < 0) die('--limit must be >= 0')
      args.limit = n
    } else if (a === '--repeat') {
      args.repeat = parsePositiveInteger(argv[++i], '--repeat')
    } else {
      die(`unknown option: ${a}`)
    }
  }
  return args
}

function median(values) {
  if (values.length === 0) return null
  const ordered = [...values].sort((a, b) => a - b)
  const mid = Math.floor(ordered.length / 2)
  return ordered.length % 2 === 0
    ? (ordered[mid - 1] + ordered[mid]) / 2
    : ordered[mid]
}

function percentile(values, p) {
  if (values.length === 0) return 0
  const ordered = [...values].sort((a, b) => a - b)
  if (ordered.length === 1) return ordered[0]
  const k = (ordered.length - 1) * (p / 100)
  const f = Math.floor(k)
  const c = Math.ceil(k)
  if (f === c) return ordered[k]
  return ordered[f] + (ordered[c] - ordered[f]) * (k - f)
}

function geomean(values) {
  const logs = values.filter((v) => v > 0).map((v) => Math.log(v))
  if (logs.length === 0) return 0
  return Math.exp(logs.reduce((a, b) => a + b, 0) / logs.length)
}

function discoverIfcFiles(root, limit) {
  const files = []
  function walk(dir) {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const full = resolve(dir, entry.name)
      if (entry.isSymbolicLink()) continue
      if (entry.isDirectory()) {
        walk(full)
      } else if (entry.isFile() && entry.name.toLowerCase().endsWith('.ifc')) {
        files.push(full)
      }
    }
  }
  walk(root)
  files.sort((a, b) => relative(root, a).split(sep).join('/').localeCompare(relative(root, b).split(sep).join('/')))
  return limit == null ? files : files.slice(0, limit)
}

function gitInfo() {
  try {
    const commit = spawnSync('git', ['rev-parse', 'HEAD'], { cwd: repoRoot, encoding: 'utf8' })
    const dirty = spawnSync('git', ['status', '--porcelain'], { cwd: repoRoot, encoding: 'utf8' })
    return {
      git_commit: commit.status === 0 ? commit.stdout.trim() : null,
      git_dirty: dirty.status === 0 ? dirty.stdout.trim().length > 0 : false,
    }
  } catch {
    return { git_commit: null, git_dirty: false }
  }
}

function toolVersion(cmd) {
  try {
    const result = spawnSync(cmd, ['--version'], { encoding: 'utf8' })
    if (result.status !== 0) return undefined
    return result.stdout.trim().split('\n')[0]
  } catch {
    return undefined
  }
}

function collectGc() {
  globalThis.gc?.()
  if (typeof Bun !== 'undefined' && typeof Bun.gc === 'function') {
    Bun.gc(true)
  }
}

async function main() {
  let args
  try {
    args = parseArgs(process.argv.slice(2))
  } catch (error) {
    die(error instanceof Error ? error.message : String(error))
  }

  let wasmBinary
  try {
    wasmBinary = await readFile(args.wasm)
  } catch {
    die(
      `WASM artifact not found: ${args.wasm}\n` +
        '  build with: zig build wasm -Dwasm-optimize=fast && (cd packages/wasm && bun run build)',
    )
  }

  const files = discoverIfcFiles(args.corpus, args.limit)
  if (files.length === 0) die(`no .ifc files under ${args.corpus}`)

  const totalBytes = (await Promise.all(files.map((f) => stat(f)))).reduce((n, s) => n + s.size, 0)
  console.log('== parse.wasm-open ==')
  console.log(`corpus:    ${args.corpus}  (${files.length} files, ${(totalBytes / 1024 / 1024).toFixed(2)} MiB)`)
  console.log(`surfaces:  runtime.open`)
  console.log(`repeat:    ${args.repeat}   warmup: ${args.warmup}`)
  console.log(`results:   ${args.resultsDir}`)
  console.log('')

  const runtime = await createSlopIfc({ wasmBinary })

  async function measure(bytes) {
    const started = performance.now()
    const model = await runtime.open(bytes)
    const elapsedMs = performance.now() - started
    const schema = model.getSchema()
    const entityCount = model.getEntityCount()
    model.close()
    collectGc()
    return { elapsedMs, schema, entityCount }
  }

  if (args.warmup) {
    const bytes = await readFile(files[0])
    await measure(bytes)
  }

  const rows = []
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]
    const rel = relative(args.corpus, file).split(sep).join('/')
    const info = await stat(file)
    const bytes = await readFile(file)
    const samples = []
    let schema = null
    let entityCount = null
    let error = null
    const fingerprints = new Set()
    try {
      for (let r = 0; r < args.repeat; r += 1) {
        const result = await measure(bytes)
        samples.push(result.elapsedMs)
        schema = result.schema
        entityCount = result.entityCount
        fingerprints.add(`${result.schema}:${result.entityCount}`)
      }
      if (fingerprints.size > 1) error = 'inconsistent schema/entity_count across repeats'
    } catch (e) {
      error = e instanceof Error ? e.message : String(e)
    }
    const ok = error == null && samples.length === args.repeat
    const row = {
      path: rel,
      size_bytes: info.size,
      ok,
      samples_ms: samples,
      median_ms: median(samples),
      entity_count: entityCount,
      schema,
      error,
    }
    rows.push(row)
    if (i < 5 || (i + 1) % 25 === 0 || i + 1 === files.length) {
      const tag = ok ? `${row.median_ms.toFixed(3)} ms` : `✗(${error})`
      console.log(`[${String(i + 1).padStart(3)}/${files.length}] ${(info.size / 1024 / 1024).toFixed(2).padStart(10)} MiB  ${tag.padStart(14)}  ${rel}`)
    }
  }

  const succeeded = rows.filter((r) => r.ok && r.median_ms != null)
  const medians = succeeded.map((r) => r.median_ms)
  const bytesSucceeded = succeeded.reduce((n, r) => n + r.size_bytes, 0)
  const totalMedianMs = medians.reduce((a, b) => a + b, 0)
  const throughput = totalMedianMs > 0 ? bytesSucceeded / (totalMedianMs / 1000) / (1024 * 1024) : 0
  const git = gitInfo()
  const payload = {
    schema_version: SCHEMA_VERSION,
    benchmark: 'parse.wasm-open',
    generated_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
    environment: {
      ...git,
      platform: `${process.platform}-${process.arch}`,
      runtimes: {
        bun: toolVersion('bun'),
        zig: toolVersion('zig'),
      },
      wasm: args.wasm,
    },
    config: {
      corpus_root: args.corpus,
      repeat: args.repeat,
      warmup: args.warmup,
      limit: args.limit,
      timer_boundary: 'await runtime.open(bytes)',
    },
    aggregate: {
      attempted: rows.length,
      succeeded: succeeded.length,
      failed: rows.length - succeeded.length,
      bytes_succeeded: bytesSucceeded,
      geomean_ms: geomean(medians),
      p50_ms: percentile(medians, 50),
      p95_ms: percentile(medians, 95),
      total_median_ms: totalMedianMs,
      throughput_mib_s: throughput,
    },
    rows,
  }

  const outPath = args.out ?? resolve(args.resultsDir, 'parse/wasm-open.json')
  await mkdir(dirname(outPath), { recursive: true })
  await writeFile(outPath, `${JSON.stringify(payload, null, 2)}\n`)
  console.log(`wrote ${outPath}`)
  console.log(`ok=${payload.aggregate.succeeded}/${payload.aggregate.attempted}  throughput=${throughput.toFixed(1)} MiB/s`)
  process.exit(rows.every((r) => r.ok) ? 0 : 1)
}

main().catch((error) => {
  console.error(error instanceof Error ? error.message : error)
  process.exit(1)
})
