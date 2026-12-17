#!/usr/bin/env bun
/**
 * WASM prepareSnapshot geometry benchmark.
 *
 * Defaults to bench/corpora/geometry-default.txt; --all uses the full corpus.
 */
import { readFile, stat, mkdir, writeFile } from 'node:fs/promises'
import { createHash } from 'node:crypto'
import { dirname, resolve, relative, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { performance } from 'node:perf_hooks'
import { createSlopIfc } from '../../packages/wasm/dist/index.js'
import { spawnSync } from 'node:child_process'
import { readdirSync, existsSync, readFileSync } from 'node:fs'

const SCHEMA_VERSION = 1
const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, '../..')
const defaultCorpus = resolve(repoRoot, 'samples')
const defaultResults = resolve(repoRoot, 'bench/results')
const defaultWasm = resolve(repoRoot, 'packages/wasm/dist/slopifc.wasm')
const defaultManifest = resolve(repoRoot, 'bench/corpora/geometry-default.txt')

const SNAPSHOT_OPTIONS = {
  worker: false,
  render: {
    coordinateToOrigin: true,
    subtractOpenings: true,
    includeBounds: true,
  },
  metadata: {
    entityTypes: ['IFCPRODUCT'],
    includeSubtypes: true,
    attributes: [
      'Name',
      'GlobalId',
      'Description',
      'ObjectType',
      'PredefinedType',
      'Tag',
    ],
  },
}

function usage() {
  return `Usage: bun --expose-gc bench/wasm/geometry.mjs [options]

Options:
  --corpus <dir>       Corpus root (default: samples/)
  --all                Use full discovered corpus instead of geometry-default.txt
  --limit <n>          Limit after selection
  --repeat <n>         Measured runs per file (default: 1)
  --warmup             One untimed run on the first selected file
  --results-dir <dir>  Output root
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
    all: false,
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
    } else if (a === '--warmup') args.warmup = true
    else if (a === '--all') args.all = true
    else if (a === '--corpus') args.corpus = resolve(argv[++i] ?? die('--corpus requires a path'))
    else if (a === '--results-dir') args.resultsDir = resolve(argv[++i] ?? die('--results-dir requires a path'))
    else if (a === '--wasm') args.wasm = resolve(argv[++i] ?? die('--wasm requires a path'))
    else if (a === '--out') args.out = resolve(argv[++i] ?? die('--out requires a path'))
    else if (a === '--limit') {
      const value = argv[++i]
      if (value === undefined) die('--limit requires a value')
      const n = Number(value)
      if (!Number.isSafeInteger(n) || n < 0) die('--limit must be >= 0')
      args.limit = n
    } else if (a === '--repeat') args.repeat = parsePositiveInteger(argv[++i], '--repeat')
    else die(`unknown option: ${a}`)
  }
  return args
}

function median(values) {
  if (values.length === 0) return null
  const ordered = [...values].sort((a, b) => a - b)
  const mid = Math.floor(ordered.length / 2)
  return ordered.length % 2 === 0 ? (ordered[mid - 1] + ordered[mid]) / 2 : ordered[mid]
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

function discoverIfcFiles(root) {
  const files = []
  function walk(dir) {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const full = resolve(dir, entry.name)
      if (entry.isSymbolicLink()) continue
      if (entry.isDirectory()) walk(full)
      else if (entry.isFile() && entry.name.toLowerCase().endsWith('.ifc')) files.push(full)
    }
  }
  walk(root)
  files.sort((a, b) =>
    relative(root, a).split(sep).join('/').localeCompare(relative(root, b).split(sep).join('/')),
  )
  return files
}

function loadManifest(manifestPath) {
  if (!existsSync(manifestPath)) die(`geometry manifest not found: ${manifestPath}`)
  return readFileSync(manifestPath, 'utf8')
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line && !line.startsWith('#'))
    .map((line) => {
      const [path, expectedInstances = '', expectedGeometries = '', coverage = 'body'] = line
        .split('|')
        .map((part) => part.trim())
      const full = resolve(repoRoot, path)
      if (!existsSync(full)) die(`manifest entry missing: ${path}`)
      const parseExpected = (value, label) => {
        if (value === '') return null
        const parsed = Number(value)
        if (!Number.isSafeInteger(parsed) || parsed < 0) die(`${path}: invalid ${label}`)
        return parsed
      }
      if (coverage !== 'body' && coverage !== 'snapshot') {
        die(`${path}: coverage must be body or snapshot`)
      }
      return {
        file: full,
        expectedInstances: parseExpected(expectedInstances, 'instance count'),
        expectedGeometries: parseExpected(expectedGeometries, 'geometry count'),
        expectsSupportedBody: coverage === 'body',
      }
    })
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
  if (typeof Bun !== 'undefined' && typeof Bun.gc === 'function') Bun.gc(true)
}

function renderFingerprint(render) {
  if (render === undefined) return undefined
  const hash = createHash('sha256')
  const add = (label, view) => {
    if (view === undefined) return
    hash.update(label)
    hash.update(new Uint8Array(view.buffer, view.byteOffset, view.byteLength))
  }
  render.vertexChunks.forEach((chunk, index) => add(`vertexChunks:${index}`, chunk))
  render.indexChunks.forEach((chunk, index) => add(`indexChunks:${index}`, chunk))
  add('geometries.vertexOffsets', render.geometries.vertexOffsets)
  add('geometries.vertexCounts', render.geometries.vertexCounts)
  add('geometries.vertexChunkIndices', render.geometries.vertexChunkIndices)
  add('geometries.indexOffsets', render.geometries.indexOffsets)
  add('geometries.indexCounts', render.geometries.indexCounts)
  add('geometries.indexChunkIndices', render.geometries.indexChunkIndices)
  add('geometries.bounds', render.geometries.bounds)
  add('geometries.representationItemIDs', render.geometries.representationItemIDs)
  add('instances.geometryIndices', render.instances.geometryIndices)
  add('instances.materialIndices', render.instances.materialIndices)
  add('instances.entityIndices', render.instances.entityIndices)
  add('instances.matrices', render.instances.matrices)
  add('instances.flags', render.instances.flags)
  add('batches.geometryIndices', render.batches.geometryIndices)
  add('batches.materialIndices', render.batches.materialIndices)
  add('batches.instanceOffsets', render.batches.instanceOffsets)
  add('batches.instanceCounts', render.batches.instanceCounts)
  add('batches.flags', render.batches.flags)
  add('materials.rgba', render.materials.rgba)
  add('materials.nameData', render.materials.nameData)
  add('materials.nameOffsets', render.materials.nameOffsets)
  add('entities.expressIDs', render.entities.expressIDs)
  add('entities.typeIDs', render.entities.typeIDs)
  add('modelOrigin', render.modelOrigin)
  add('worldFromModel', render.worldFromModel)
  add('modelBounds', render.modelBounds)
  return hash.digest('hex')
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

  let selection = args.all
    ? discoverIfcFiles(args.corpus).map((file) => ({
        file,
        expectedInstances: null,
        expectedGeometries: null,
        expectsSupportedBody: false,
      }))
    : loadManifest(defaultManifest)
  if (args.limit != null) selection = selection.slice(0, args.limit)
  if (selection.length === 0) die('no files selected')
  const files = selection.map((entry) => entry.file)

  const totalBytes = (await Promise.all(files.map((f) => stat(f)))).reduce((n, s) => n + s.size, 0)
  console.log('== geometry.wasm-geometry ==')
  console.log(`corpus:    ${args.corpus}  (${files.length} files, ${(totalBytes / 1024 / 1024).toFixed(2)} MiB)`)
  console.log(`selection: ${args.all ? 'full corpus' : 'geometry-default.txt'}`)
  console.log(`repeat:    ${args.repeat}   warmup: ${args.warmup}`)
  console.log(`results:   ${args.resultsDir}`)
  if (files.length > 10) {
    console.log('warning: large geometry selection may take hours')
  }
  console.log('')

  const runtime = await createSlopIfc({ wasmBinary })

  async function measure(bytes) {
    const started = performance.now()
    const snapshot = await runtime.prepareSnapshot(bytes, SNAPSHOT_OPTIONS)
    const elapsedMs = performance.now() - started
    const render = snapshot.renderData
    const result = {
      elapsedMs,
      schema: snapshot.schema,
      entityCount: snapshot.entityCount,
      instanceCount: render?.instances.count ?? 0,
      geometryCount: render?.geometries.count ?? 0,
      batchCount: render?.batches.count ?? 0,
      renderDataBytes: snapshot.retainedByteLength(),
      renderFingerprint: renderFingerprint(render),
    }
    snapshot.dispose()
    collectGc()
    return result
  }

  if (args.warmup) {
    const bytes = await readFile(files[0])
    await measure(bytes)
  }

  let firstRunMs = null
  const rows = []
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]
    const expectation = selection[i]
    const rel = relative(args.corpus, file).split(sep).join('/')
    const info = await stat(file)
    const bytes = await readFile(file)

    let firstMs = null
    let expected = null
    let error = null
    const samples = []
    try {
      const first = await measure(bytes)
      firstMs = first.elapsedMs
      expected = first
      if (i === 0) firstRunMs = firstMs
      for (let r = 0; r < args.repeat; r += 1) {
        const result = await measure(bytes)
        samples.push(result.elapsedMs)
        if (
          result.schema !== expected.schema ||
          result.entityCount !== expected.entityCount ||
          result.instanceCount !== expected.instanceCount ||
          result.geometryCount !== expected.geometryCount ||
          result.batchCount !== expected.batchCount ||
          result.renderDataBytes !== expected.renderDataBytes ||
          result.renderFingerprint !== expected.renderFingerprint
        ) {
          error = 'inconsistent geometry fingerprint/counts across repeats'
          break
        }
      }
    } catch (e) {
      error = e instanceof Error ? e.message : String(e)
    }

    const snapshotOk = error == null && samples.length === args.repeat && expected != null
    const countsMatch =
      (expectation.expectedInstances == null ||
        expected?.instanceCount === expectation.expectedInstances) &&
      (expectation.expectedGeometries == null ||
        expected?.geometryCount === expectation.expectedGeometries)
    const hasExpectedBody =
      !expectation.expectsSupportedBody ||
      ((expected?.instanceCount ?? 0) > 0 && (expected?.geometryCount ?? 0) > 0)
    const viewerLoadOk =
      snapshotOk &&
      countsMatch &&
      hasExpectedBody
    if (snapshotOk && !countsMatch) {
      error =
        `expected instances/geometries ${expectation.expectedInstances ?? '*'}/` +
        `${expectation.expectedGeometries ?? '*'}, got ${expected.instanceCount}/${expected.geometryCount}`
    } else if (snapshotOk && !hasExpectedBody) {
      error = 'expected supported Body geometry, got an empty render result'
    }
    const row = {
      path: rel,
      size_bytes: info.size,
      ok: viewerLoadOk,
      snapshot_ok: snapshotOk,
      viewer_load_ok: viewerLoadOk,
      expected_instance_count: expectation.expectedInstances,
      expected_geometry_count: expectation.expectedGeometries,
      expected_representation_coverage: expectation.expectsSupportedBody ? 'body' : 'snapshot',
      samples_ms: samples,
      median_ms: median(samples),
      first_ms: firstMs,
      entity_count: expected?.entityCount ?? null,
      schema: expected?.schema ?? null,
      instance_count: expected?.instanceCount ?? null,
      geometry_count: expected?.geometryCount ?? null,
      batch_count: expected?.batchCount ?? null,
      retained_bytes: expected?.renderDataBytes ?? null,
      render_fingerprint: expected?.renderFingerprint ?? null,
      error,
    }
    rows.push(row)
    if (i < 5 || i + 1 === files.length) {
      const tag = viewerLoadOk ? `${row.median_ms.toFixed(3)} ms` : `failed (${error})`
      console.log(`[${String(i + 1).padStart(3)}/${files.length}] ${(info.size / 1024 / 1024).toFixed(2).padStart(10)} MiB  ${tag.padStart(14)}  ${rel}`)
    }
  }

  const succeeded = rows.filter((r) => r.snapshot_ok && r.median_ms != null)
  const viewerLoaded = rows.filter((r) => r.viewer_load_ok).length
  const medians = succeeded.map((r) => r.median_ms)
  const bytesSucceeded = succeeded.reduce((n, r) => n + r.size_bytes, 0)
  const totalMedianMs = medians.reduce((a, b) => a + b, 0)
  const throughput = totalMedianMs > 0 ? bytesSucceeded / (totalMedianMs / 1000) / (1024 * 1024) : 0
  const git = gitInfo()
  const payload = {
    schema_version: SCHEMA_VERSION,
    benchmark: 'geometry.wasm-geometry',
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
      selection: args.all ? 'all' : 'geometry-default',
      timer_boundary: 'await runtime.prepareSnapshot(bytes, options)',
      worker: false,
      snapshot_options: SNAPSHOT_OPTIONS,
      first_run_policy: 'untimed first prepareSnapshot recorded as first_ms before measured repeats',
    },
    aggregate: {
      attempted: rows.length,
      succeeded: succeeded.length,
      failed: rows.length - succeeded.length,
      viewer_loaded: viewerLoaded,
      viewer_failed: rows.length - viewerLoaded,
      bytes_succeeded: bytesSucceeded,
      geomean_ms: geomean(medians),
      p50_ms: percentile(medians, 50),
      p95_ms: percentile(medians, 95),
      total_median_ms: totalMedianMs,
      throughput_mib_s: throughput,
      first_file_first_ms: firstRunMs,
    },
    rows,
  }

  const outPath = args.out ?? resolve(args.resultsDir, 'geometry/wasm-geometry.json')
  await mkdir(dirname(outPath), { recursive: true })
  await writeFile(outPath, `${JSON.stringify(payload, null, 2)}\n`)
  console.log(`wrote ${outPath}`)
  console.log(
    `snapshot_ok=${payload.aggregate.succeeded}/${payload.aggregate.attempted} ` +
      `viewer_load_ok=${payload.aggregate.viewer_loaded}/${payload.aggregate.attempted}`,
  )
  process.exit(rows.every((r) => r.snapshot_ok && r.viewer_load_ok) ? 0 : 1)
}

main().catch((error) => {
  console.error(error instanceof Error ? error.message : error)
  process.exit(1)
})
