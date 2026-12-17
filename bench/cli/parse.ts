#!/usr/bin/env bun
/** CLI parse benchmark — wall time of `zigcconvert parse FILE`. */
import { resolve } from 'node:path'
import { statSync } from 'node:fs'
import {
  boundError,
  buildResult,
  die,
  exitCodeForRows,
  fmtBytes,
  fmtMs,
  median,
  parsePositiveInt,
  parseBuildMode,
  sha256File,
  type BuildMode,
  printRunBanner,
  resolveCorpus,
  resolveResultsDir,
  resolveZigcconvert,
  timeCli,
  writeJson,
  type Row,
} from './lib/common.ts'
import { discoverIfcFiles, relativePosix } from './lib/corpus.ts'

type Args = {
  corpus: string | null
  limit: number | null
  repeat: number
  warmup: boolean
  resultsDir: string | null
  binary: string | null
  buildMode: BuildMode
  out: string | null
}

function usage(): string {
  return `Usage: bun parse.ts [options]

Options:
  --corpus <dir>       Corpus root (default: samples/)
  --limit <n>          Limit after deterministic sort
  --repeat <n>         Measured runs per file (default: 1)
  --warmup             One untimed run on the first file
  --results-dir <dir>  Output root (default: bench/results)
  --build-mode <mode>  Caller-supplied Zig mode (default: unknown)
  --binary <path>      zigcconvert path
  --out <path>         Explicit JSON output path`
}

function parseArgs(argv: string[]): Args {
  const args: Args = {
    corpus: null,
    limit: null,
    repeat: 1,
    warmup: false,
    resultsDir: null,
    binary: null,
    buildMode: 'unknown',
    out: null,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i]!
    if (a === '--help' || a === '-h') {
      console.log(usage())
      process.exit(0)
    } else if (a === '--warmup') {
      args.warmup = true
    } else if (a === '--corpus') {
      args.corpus = argv[++i] ?? die('--corpus requires a path')
    } else if (a === '--results-dir') {
      args.resultsDir = argv[++i] ?? die('--results-dir requires a path')
    } else if (a === '--build-mode') {
      args.buildMode = parseBuildMode(argv[++i] ?? die('--build-mode requires a value'))
    } else if (a === '--binary') {
      args.binary = argv[++i] ?? die('--binary requires a path')
    } else if (a === '--out') {
      args.out = argv[++i] ?? die('--out requires a path')
    } else if (a === '--limit') {
      const value = argv[++i]
      if (value === undefined) die('--limit requires a value')
      const n = Number(value)
      if (!Number.isSafeInteger(n) || n < 0) die('--limit must be >= 0')
      args.limit = n
    } else if (a === '--repeat') {
      const value = argv[++i]
      if (value === undefined) die('--repeat requires a value')
      args.repeat = parsePositiveInt(Number(value), '--repeat')
    } else {
      die(`unknown option: ${a}`)
    }
  }
  return args
}

export function main(argv: string[] = process.argv.slice(2)): number {
  let args: Args
  try {
    args = parseArgs(argv)
  } catch (error) {
    die(error instanceof Error ? error.message : String(error))
  }

  let binary: string
  let corpusRoot: string
  let files: string[]
  let resultsDir: string
  let outPath: string
  let repeat: number
  try {
    repeat = parsePositiveInt(args.repeat, '--repeat')
    binary = resolveZigcconvert(args.binary)
    corpusRoot = resolveCorpus(args.corpus)
    files = discoverIfcFiles(corpusRoot, args.limit)
    if (files.length === 0) throw new Error(`no .ifc files under ${corpusRoot}`)
    resultsDir = resolveResultsDir(args.resultsDir)
    outPath = args.out ? resolve(args.out) : resolve(resultsDir, 'parse/cli.json')
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : error}`)
    return 2
  }

  printRunBanner({
    title: 'parse.cli',
    corpusRoot,
    files,
    surfaces: ['zigcconvert parse'],
    repeat,
    warmup: args.warmup,
    resultsDir,
  })

  if (args.warmup) {
    timeCli(binary, ['parse', files[0]!], 300)
  }

  const rows: Row[] = []
  for (let i = 0; i < files.length; i += 1) {
    const path = files[i]!
    const rel = relativePosix(path, corpusRoot)
    const size = statSync(path).size
    const samples: number[] = []
    let err: string | null = null
    let exitCode: number | null = null
    for (let r = 0; r < repeat; r += 1) {
      const result = timeCli(binary, ['parse', path], 300)
      if (!result.ok) {
        exitCode = result.exitCode
        err = result.error ?? boundError(`exit ${result.exitCode}`)
        break
      }
      samples.push(result.ms)
    }
    const ok = err == null && samples.length === repeat
    const row: Row = {
      path: rel,
      size_bytes: size,
      ok,
      samples_ms: samples,
      median_ms: samples.length ? median(samples) : null,
      error: err,
      // Hash after measured runs to avoid warming the fixture before its first run.
      extra: { sha256: sha256File(path), exit_code: exitCode, stage: ok ? null : 'parse' },
    }
    rows.push(row)
    const tag = row.ok ? fmtMs(row.median_ms ?? 0) : `✗(${row.error})`
    if (i < 5 || (i + 1) % 25 === 0 || i + 1 === files.length) {
      console.log(
        `[${String(i + 1).padStart(3)}/${files.length}] ${fmtBytes(size).padStart(10)}  ${tag.padStart(14)}  ${rel}`,
      )
    }
  }

  const result = buildResult({
    benchmark: 'parse.cli',
    config: {
      corpus_root: corpusRoot,
      repeat,
      warmup: args.warmup,
      limit: args.limit,
      timer_boundary: 'subprocess wall time of zigcconvert parse FILE',
      binary,
      build_mode: args.buildMode,
    },
    rows,
    environmentExtra: {
      binary,
      binary_sha256: sha256File(binary),
      build_mode: args.buildMode,
      build_mode_source: args.buildMode === 'unknown' ? 'unknown' : 'caller-supplied',
    },
  })
  writeJson(outPath, result)
  console.log(`wrote ${outPath}`)
  const agg = result.aggregate as Record<string, number>
  console.log(
    `ok=${agg.succeeded}/${agg.attempted}  geomean=${fmtMs(agg.geomean_ms)}  throughput=${agg.throughput_mib_s.toFixed(1)} MiB/s`,
  )
  return exitCodeForRows(rows)
}

if (import.meta.main) {
  process.exit(main())
}
