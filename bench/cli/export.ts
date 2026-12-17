#!/usr/bin/env bun
/** OBJ + DXF export benchmark with corpus-relative mirrored outputs. */
import { mkdirSync, existsSync, statSync } from 'node:fs'
import { resolve, dirname, join } from 'node:path'
import {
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

const ALLOWED_FORMATS = ['obj', 'dxf'] as const
type Format = (typeof ALLOWED_FORMATS)[number]
const PARSE_TIMEOUT = 300
const CONVERT_TIMEOUT = 1800

type Args = {
  corpus: string | null
  limit: number | null
  repeat: number
  warmup: boolean
  resultsDir: string | null
  formats: string
  binary: string | null
  buildMode: BuildMode
}

function usage(): string {
  return `Usage: bun export.ts [options]

Options:
  --corpus <dir>       Corpus root (default: samples/)
  --limit <n>          Limit after deterministic sort
  --repeat <n>         Measured runs per file (default: 1)
  --warmup             One untimed run on the first file
  --results-dir <dir>  Output root (default: bench/results)
  --formats <list>     Comma-separated: obj,dxf (default: obj,dxf)
  --build-mode <mode>  Caller-supplied Zig mode (default: unknown)
  --binary <path>      zigcconvert path`
}

function parseFormats(raw: string): Format[] {
  const items: Format[] = []
  for (const part of raw.split(',')) {
    const item = part.trim().toLowerCase()
    if (!item) continue
    if (!(ALLOWED_FORMATS as readonly string[]).includes(item)) {
      throw new Error(
        `unknown --formats value ${JSON.stringify(item)}; allowed: ${ALLOWED_FORMATS.join(', ')}`,
      )
    }
    if (!items.includes(item as Format)) items.push(item as Format)
  }
  if (items.length === 0) throw new Error('--formats resolved to an empty list')
  return items
}

function parseArgs(argv: string[]): Args {
  const args: Args = {
    corpus: null,
    limit: null,
    repeat: 1,
    warmup: false,
    resultsDir: null,
    formats: 'obj,dxf',
    binary: null,
    buildMode: 'unknown',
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
    } else if (a === '--formats') {
      args.formats = argv[++i] ?? die('--formats requires a value')
    } else if (a === '--build-mode') {
      args.buildMode = parseBuildMode(argv[++i] ?? die('--build-mode requires a value'))
    } else if (a === '--binary') {
      args.binary = argv[++i] ?? die('--binary requires a path')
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

function withSuffix(relPath: string, suffix: string): string {
  const idx = relPath.lastIndexOf('.')
  const base = idx === -1 ? relPath : relPath.slice(0, idx)
  return `${base}.${suffix}`
}

export function main(argv: string[] = process.argv.slice(2)): number {
  let args: Args
  try {
    args = parseArgs(argv)
  } catch (error) {
    die(error instanceof Error ? error.message : String(error))
  }

  let repeat: number
  let formats: Format[]
  let binary: string
  let corpusRoot: string
  let files: string[]
  let resultsDir: string
  try {
    repeat = parsePositiveInt(args.repeat, '--repeat')
    formats = parseFormats(args.formats)
    binary = resolveZigcconvert(args.binary)
    corpusRoot = resolveCorpus(args.corpus)
    files = discoverIfcFiles(corpusRoot, args.limit)
    if (files.length === 0) throw new Error(`no .ifc files under ${corpusRoot}`)
    resultsDir = resolveResultsDir(args.resultsDir)
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : error}`)
    return 2
  }

  const exportRoot = resolve(resultsDir, 'export')
  for (const fmt of formats) {
    mkdirSync(resolve(exportRoot, fmt), { recursive: true })
  }

  printRunBanner({
    title: 'export.convert',
    corpusRoot,
    files,
    surfaces: formats.map((f) => `zigcconvert convert → ${f}`),
    repeat,
    warmup: args.warmup,
    resultsDir,
    warnFull: true,
  })

  if (args.warmup) {
    const warm = files[0]!
    timeCli(binary, ['parse', warm], PARSE_TIMEOUT)
    const out = resolve(exportRoot, formats[0]!, `_warmup.${formats[0]}`)
    mkdirSync(dirname(out), { recursive: true })
    timeCli(binary, ['convert', warm, '--output', out], CONVERT_TIMEOUT)
  }

  const rows: Row[] = []
  for (let i = 0; i < files.length; i += 1) {
    const path = files[i]!
    const rel = relativePosix(path, corpusRoot)
    const size = statSync(path).size
    const formatInfo: Record<string, Record<string, unknown>> = {}
    let err: string | null = null
    let stage: string | null = null

    const parseSamples: number[] = []
    for (let r = 0; r < repeat; r += 1) {
      const result = timeCli(binary, ['parse', path], PARSE_TIMEOUT)
      if (!result.ok) {
        err = result.error
        stage = 'parse'
        break
      }
      parseSamples.push(result.ms)
    }
    const parseMs = parseSamples.length ? median(parseSamples) : null

    if (err == null) {
      for (const fmt of formats) {
        const outRel = withSuffix(rel, fmt)
        const outPath = join(exportRoot, fmt, outRel)
        mkdirSync(dirname(outPath), { recursive: true })
        const convertSamples: number[] = []
        let convertErr: string | null = null
        for (let r = 0; r < repeat; r += 1) {
          const result = timeCli(binary, ['convert', path, '--output', outPath], CONVERT_TIMEOUT)
          if (!result.ok) {
            convertErr = result.error
            break
          }
          convertSamples.push(result.ms)
        }
        if (convertErr != null) {
          err = convertErr
          stage = `convert.${fmt}`
          break
        }
        if (!existsSync(outPath) || !statSync(outPath).isFile()) {
          err = `expected output missing: ${outPath}`
          stage = `artifact.${fmt}`
          break
        }
        const primarySize = statSync(outPath).size
        let mtlSize: number | null = null
        if (fmt === 'obj') {
          const mtlPath = withSuffix(outPath, 'mtl')
          // withSuffix on absolute path: replaces .obj with .mtl — but withSuffix uses last '.'
          // outPath ends with .obj, withSuffix(outPath, 'mtl') → .../file.mtl. Good.
          if (!existsSync(mtlPath) || !statSync(mtlPath).isFile()) {
            err = `expected OBJ sidecar missing: ${mtlPath}`
            stage = 'artifact.obj.mtl'
            break
          }
          mtlSize = statSync(mtlPath).size
        }
        const convertMs = median(convertSamples)
        formatInfo[fmt] = {
          output_path: relativePosix(outPath, resultsDir),
          output_bytes: primarySize,
          mtl_bytes: mtlSize,
          samples_ms: convertSamples,
          median_ms: convertMs,
          convert_minus_parse_ms: parseMs == null ? null : convertMs - parseMs,
        }
      }
    }

    const ok = err == null
    const primaryMs = ok && formats.length ? (formatInfo[formats[0]!]!.median_ms as number) : null
    const row: Row = {
      path: rel,
      size_bytes: size,
      ok,
      samples_ms: [],
      median_ms: primaryMs,
      error: err,
      extra: {
        // Hash after measured runs to avoid warming the fixture before its first run.
        sha256: sha256File(path),
        stage,
        parse_ms: parseMs,
        parse_samples_ms: parseSamples,
        formats: formatInfo,
      },
    }
    rows.push(row)
    if (i < 5 || (i + 1) % 25 === 0 || i + 1 === files.length) {
      if (ok) {
        const bits = formats.map((fmt) => `${fmt}=${fmtMs(formatInfo[fmt]!.median_ms as number)}`)
        console.log(
          `[${String(i + 1).padStart(3)}/${files.length}] ${fmtBytes(size).padStart(10)}  parse=${fmtMs(parseMs ?? 0).padStart(10)}  ${bits.join('  ')}  ${rel}`,
        )
      } else {
        console.log(
          `[${String(i + 1).padStart(3)}/${files.length}] ${fmtBytes(size).padStart(10)}  ✗(${err})  ${rel}`,
        )
      }
    }
  }

  const result = buildResult({
    benchmark: 'export.convert',
    config: {
      corpus_root: corpusRoot,
      repeat,
      warmup: args.warmup,
      limit: args.limit,
      formats,
      timer_boundary: 'subprocess wall time of zigcconvert parse/convert',
      derived_field: 'convert_minus_parse_ms (estimate from separate processes; may be negative)',
      binary,
      build_mode: args.buildMode,
      export_root: exportRoot,
    },
    rows,
    environmentExtra: {
      binary,
      binary_sha256: sha256File(binary),
      build_mode: args.buildMode,
      build_mode_source: args.buildMode === 'unknown' ? 'unknown' : 'caller-supplied',
    },
  })
  const outPath = resolve(exportRoot, 'convert.json')
  writeJson(outPath, result)
  console.log(`wrote ${outPath}`)
  const agg = result.aggregate as Record<string, number>
  console.log(`ok=${agg.succeeded}/${agg.attempted}`)
  return exitCodeForRows(rows)
}

if (import.meta.main) {
  process.exit(main())
}
