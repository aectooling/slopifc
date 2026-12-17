#!/usr/bin/env bun
/** Measure render-first session startup and selected-element cache latency. */
import { readFile, mkdir, stat, writeFile } from 'node:fs/promises'
import { dirname, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { execFileSync } from 'node:child_process'
import { cpus } from 'node:os'
import { performance } from 'node:perf_hooks'

import { selectProducts } from './seeded-sample.mjs'
import { hash, median, phaseDuration } from './access-common.mjs'

import { createSlopIfc } from '../../packages/wasm/dist/index.js'

const SCHEMA_VERSION = 2
const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, '../..')
const defaultFile = resolve(repoRoot, 'examples/ifc-viewer/tests/fixtures/viewer-simple.ifc.txt')
const defaultWasm = resolve(repoRoot, 'packages/wasm/dist/slopifc.wasm')
const defaultOut = resolve(
  repoRoot,
  'bench/results/interaction/wasm-lazy-element.json',
)

const SNAPSHOT_OPTIONS = {
  includeGridAxes: true,
  includeLevels: true,
  includeProductStructure: true,
  includeElementData: false,
  render: {
    coordinateToOrigin: true,
    subtractOpenings: true,
    includeBounds: true,
    includeNormals: false,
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
  return `Usage: bun --expose-gc bench/wasm/lazy-element.mjs [options]

Options:
  --file <path>        IFC file (default: examples/ifc-viewer/tests/fixtures/viewer-simple.ifc.txt)
  --express-id <id>    Query one fixed product instead of the seeded sample
  --sample-size <n>    Uniform product sample without replacement (default: 128)
  --seed <n>           Reproducible selection seed (default: 20260921)
  --repeat <n>         Fresh-session samples (default: 3)
  --cache-repeat <n>   Cached requests per fresh session (default: 10)
  --wasm <path>        WASM artifact path
  --out <path>         JSON output path
  --eager              Also time full eager compatibility extraction
  --no-out             Do not write JSON`
}

function die(message, code = 2) {
  console.error(`error: ${message}`)
  process.exit(code)
}

function positiveInteger(value, option) {
  const parsed = Number(value)
  if (!Number.isSafeInteger(parsed) || parsed <= 0) {
    throw new Error(`${option} must be a positive integer`)
  }
  return parsed
}

function parseArgs(argv) {
  const args = {
    eager: false,
    file: defaultFile,
    expressID: null,
    sampleSize: 128,
    seed: 20260921,
    repeat: 3,
    cacheRepeat: 10,
    wasm: defaultWasm,
    out: defaultOut,
  }
  for (let index = 0; index < argv.length; index += 1) {
    const option = argv[index]
    if (option === '--help' || option === '-h') {
      console.log(usage())
      process.exit(0)
    } else if (option === '--eager') {
      args.eager = true
    } else if (option === '--no-out') {
      args.out = null
    } else if (option === '--file') {
      args.file = resolve(argv[++index] ?? die('--file requires a path'))
    } else if (option === '--wasm') {
      args.wasm = resolve(argv[++index] ?? die('--wasm requires a path'))
    } else if (option === '--out') {
      args.out = resolve(argv[++index] ?? die('--out requires a path'))
    } else if (option === '--express-id') {
      args.expressID = positiveInteger(argv[++index], '--express-id')
    } else if (option === '--sample-size') {
      args.sampleSize = positiveInteger(argv[++index], '--sample-size')
    } else if (option === '--seed') {
      args.seed = positiveInteger(argv[++index], '--seed')
    } else if (option === '--repeat') {
      args.repeat = positiveInteger(argv[++index], '--repeat')
    } else if (option === '--cache-repeat') {
      args.cacheRepeat = positiveInteger(argv[++index], '--cache-repeat')
    } else {
      throw new Error(`unknown option: ${option}`)
    }
  }
  return args
}

function percentile(values, percentage) {
  const ordered = [...values].sort((left, right) => left - right)
  const index = Math.ceil((percentage / 100) * ordered.length) - 1
  return ordered[Math.max(0, index)]
}

function collectGc() {
  if (typeof globalThis.gc !== 'function' && typeof globalThis.Bun?.gc !== 'function') {
    throw new Error('memory checkpoints require GC; run Node with --expose-gc or use Bun')
  }
  globalThis.gc?.()
  if (typeof Bun !== 'undefined' && typeof Bun.gc === 'function') Bun.gc(true)
}

function hasDetails(elementData) {
  return (
    elementData !== undefined &&
    (elementData.propertySets.length > 0 || elementData.materials.length > 0)
  )
}

function candidateExpressIDs(snapshot) {
  return [
    ...(snapshot.productStructure ?? []).map((product) => product.expressID),
    ...(snapshot.metadata?.expressIDs ?? []),
    ...(snapshot.renderData?.entities.expressIDs ?? []),
  ].map(Number).filter((id) => Number.isSafeInteger(id) && id > 0)
}

async function openPreparedSession(runtime, bytes, sourceName) {
  const openStarted = performance.now()
  const session = await runtime.openSession(bytes, { sourceName, worker: false })
  const openMs = performance.now() - openStarted
  try {
    const prepareStarted = performance.now()
    const phases = []
    const snapshot = await session.prepareSnapshot({ ...SNAPSHOT_OPTIONS,
      onProgress: (progress) => phases.push(progress) })
    const prepareMs = performance.now() - prepareStarted
    if (snapshot.elementData !== undefined) {
      throw new Error('render-first snapshot unexpectedly contains eager element data')
    }
    if (snapshot.renderData === undefined) {
      throw new Error('render-first snapshot contains no render data')
    }
    return { session, snapshot, openMs, prepareMs, phases }
  } catch (error) {
    session.dispose()
    throw error
  }
}

function memoryCheckpoint() {
  collectGc()
  return process.memoryUsage()
}

async function main() {
  let args
  try {
    args = parseArgs(process.argv.slice(2))
  } catch (error) {
    die(error instanceof Error ? error.message : String(error))
  }

  let bytes
  let wasmBinary
  try {
    ;[bytes, wasmBinary] = await Promise.all([
      readFile(args.file),
      readFile(args.wasm),
    ])
  } catch (error) {
    die(error instanceof Error ? error.message : String(error))
  }
  const sourceName = args.file.split(sep).at(-1) ?? 'model.ifc'
  const fileStat = await stat(args.file)
  const runtime = await createSlopIfc({ wasmBinary })
  console.log('== interaction.wasm-lazy-element ==')
  console.log(`file:          ${args.file}`)
  console.log(`size:          ${(fileStat.size / 1024 / 1024).toFixed(2)} MiB`)
  console.log(`products:      ${args.expressID ?? args.sampleSize}, seed ${args.seed}`)
  console.log(`repeat:        ${args.repeat}`)
  console.log(`cached/repeat: ${args.cacheRepeat}`)
  console.log('')

  const samples = []
  for (let run = 0; run < args.repeat; run += 1) {
    const beforeOpen = memoryCheckpoint()
    const { session, snapshot, openMs, prepareMs, phases } = await openPreparedSession(
      runtime,
      bytes,
      sourceName,
    )
    try {
      const expressIDs = selectProducts(
        candidateExpressIDs(snapshot), args.sampleSize, args.seed, args.expressID,
      )
      const nativeMemory = await session.getMemoryStats()
      const afterPrepare = memoryCheckpoint()
      const coldElementSamplesMs = []
      const cachedElementSamplesMs = []
      const productSamples = []
      const cacheCheckpoints = []
      for (const expressID of expressIDs) {
        const coldStarted = performance.now()
        const first = await session.getElementData(expressID)
        const coldMs = performance.now() - coldStarted
        if (first === undefined) throw new Error(`selected product #${expressID} could not be resolved`)
        coldElementSamplesMs.push(coldMs)
        productSamples.push({ express_id: expressID, cold_ms: coldMs,
          has_details: hasDetails(first), property_set_count: first.propertySets.length,
          material_count: first.materials.length })
        for (let cached = 0; cached < args.cacheRepeat; cached += 1) {
          const cachedStarted = performance.now()
          const next = await session.getElementData(expressID)
          cachedElementSamplesMs.push(performance.now() - cachedStarted)
          if (next !== first) throw new Error('repeated query did not return cached result')
        }
        if (productSamples.length === 1 || productSamples.length % 32 === 0
          || productSamples.length === expressIDs.length) {
          cacheCheckpoints.push({ selected_products: productSamples.length,
            cache: session.getCacheMetrics(), process_memory_bytes: memoryCheckpoint() })
        }
      }

      const sample = {
        open_ms: openMs,
        phases,
        structure_ms: phaseDuration(phases, 'structure', 'copying'),
        prepare_render_ms: prepareMs,
        initial_ready_ms: openMs + prepareMs,
        cold_element_samples_ms: coldElementSamplesMs,
        cold_element_p95_ms: percentile(coldElementSamplesMs, 95),
        products: productSamples,
        native_memory: nativeMemory,
        wasm_capacity_bytes: nativeMemory.wasmPagesCurrent * 65536,
        process_before_open_bytes: beforeOpen,
        process_after_prepare_bytes: afterPrepare,
        cache_checkpoints: cacheCheckpoints,
        cached_element_samples_ms: cachedElementSamplesMs,
        cached_element_median_ms: median(cachedElementSamplesMs),
        retained_snapshot_bytes: snapshot.retainedByteLength(),
        entity_count: snapshot.entityCount,
        instance_count: snapshot.renderData.instances.count,
      }
      samples.push(sample)
      console.log(
        `[${run + 1}/${args.repeat}] ready ${sample.initial_ready_ms.toFixed(1)} ms, ` +
          `cold p95 ${sample.cold_element_p95_ms.toFixed(3)} ms, ` +
          `cached ${sample.cached_element_median_ms.toFixed(3)} ms`,
      )
    } finally {
      snapshot.dispose()
      session.dispose()
      if (samples[run]) samples[run].process_after_dispose_bytes = memoryCheckpoint()
    }
  }

  const semanticSamples = []
  for (let run = 0; run < args.repeat; run += 1) {
    collectGc()
    const started = performance.now()
    const model = await runtime.open(bytes)
    const opened = performance.now()
    try {
      await model.prepare({ render: false, metadata: false, semanticIndex: true })
      const prepared = performance.now()
      const memory = model.getMemoryStats()
      semanticSamples.push({ open_ms: opened - started, build_ms: prepared - opened,
        retained_index_bytes: memory.semanticIndexRetainedBytes,
        edge_count: memory.semanticEdgeCount })
    } finally { model.close() }
  }
  const eagerSamples = []
  if (args.eager) {
    for (let run = 0; run < args.repeat; run += 1) {
      collectGc()
      const phases = []
      const start = performance.now()
      const snapshot = await runtime.prepareSnapshot(bytes, { ...SNAPSHOT_OPTIONS,
        worker: false, includeElementData: true,
        onProgress: (progress) => phases.push(progress) })
      try {
        eagerSamples.push({ total_ms: performance.now() - start,
          structure_ms: phaseDuration(phases, 'structure', 'copying'),
          element_count: snapshot.elementData?.length ?? 0 })
      } finally { snapshot.dispose() }
    }
  }
  const initial = samples.map((sample) => sample.initial_ready_ms)
  const cold = samples.flatMap((sample) => sample.cold_element_samples_ms)
  const cached = samples.flatMap((sample) => sample.cached_element_samples_ms)
  const payload = {
    memory_method: 'Post-GC process RSS/heap checkpoints include caller source, WASM, snapshot, caches and runtime overhead. Native allocation counters are components of WASM capacity, not additional bytes. RSS is observed resident memory, not exact live allocation size. Cache entry counts track growth; JS cache byte size is not attributed separately. In-process execution excludes a browser worker isolate and structured-cloned result copies.',

    schema_version: SCHEMA_VERSION,
    environment: { runtime: process.version, bun: globalThis.Bun?.version,
      platform: process.platform, arch: process.arch, cpu: cpus()[0]?.model,
      revision: execFileSync('git', ['rev-parse', 'HEAD'], { cwd: repoRoot, encoding: 'utf8' }).trim(),
      wasm_sha256: hash(wasmBinary),
      fixture_sha256: hash(bytes),
      harness_sha256: hash(await readFile(fileURLToPath(import.meta.url))),
      metrics_sha256: hash(await readFile(resolve(here, 'access-common.mjs'))),
      sampling_sha256: hash(await readFile(resolve(here, 'seeded-sample.mjs'))) },
    semantic_samples: semanticSamples,
    eager_samples: eagerSamples,
    benchmark: 'interaction.wasm-lazy-element',
    generated_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
    config: {
      file: relative(repoRoot, args.file).split(sep).join('/'),
      size_bytes: fileStat.size,
      express_id: args.expressID,
      sample_size: args.sampleSize,
      seed: args.seed,
      execution: "in-process; first query per product with shared definition caches",
      repeat: args.repeat,
      cache_repeat: args.cacheRepeat,
    },
    aggregate: {
      initial_ready_median_ms: median(initial),
      initial_ready_p95_ms: percentile(initial, 95),
      cold_element_median_ms: median(cold),
      cold_element_p95_ms: percentile(cold, 95),
      cached_element_median_ms: median(cached),
      cached_element_p95_ms: percentile(cached, 95),
    },
    samples,
  }

  console.log('')
  console.log(`initial ready median: ${payload.aggregate.initial_ready_median_ms.toFixed(1)} ms`)
  console.log(`cold click median:    ${payload.aggregate.cold_element_median_ms.toFixed(3)} ms`)
  console.log(`cached click median:  ${payload.aggregate.cached_element_median_ms.toFixed(3)} ms`)
  if (args.out !== null) {
    await mkdir(dirname(args.out), { recursive: true })
    await writeFile(args.out, `${JSON.stringify(payload, null, 2)}\n`)
    console.log(`result: ${args.out}`)
  }
}

main().catch((error) => {
  console.error(error instanceof Error ? error.stack : String(error))
  process.exit(1)
})
