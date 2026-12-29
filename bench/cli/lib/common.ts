/** Shared CLI bench helpers: timing, stats, result envelope, writers. */
import { mkdirSync, writeFileSync, existsSync, statSync, openSync, readSync, closeSync } from 'node:fs'
import { resolve, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { spawnSync } from 'node:child_process'
import { homedir, cpus, type as osType, release as osRelease } from 'node:os'
import { createHash } from 'node:crypto'

export const SCHEMA_VERSION = 1

export type BuildMode = 'unknown' | 'Debug' | 'ReleaseSafe' | 'ReleaseFast' | 'ReleaseSmall'

/** Caller-supplied provenance; the binary does not encode a verifiable build mode. */
export function parseBuildMode(value: string): BuildMode {
  value = ({ debug: 'Debug', safe: 'ReleaseSafe', fast: 'ReleaseFast', small: 'ReleaseSmall' } as Record<string, string>)[value] ?? value
  if (!['unknown', 'Debug', 'ReleaseSafe', 'ReleaseFast', 'ReleaseSmall'].includes(value)) {
    throw new Error('--build-mode must be debug, safe, fast, small, Debug, ReleaseSafe, ReleaseFast, ReleaseSmall, or unknown')
  }
  return value as BuildMode
}

/** Bounded-memory hashing, outside subprocess timing (IFC fixtures can be several GB). */
export function sha256File(path: string): string {
  const hash = createHash('sha256')
  const buffer = Buffer.allocUnsafe(1024 * 1024)
  const fd = openSync(path, 'r')
  try {
    let count: number
    while ((count = readSync(fd, buffer, 0, buffer.length, null)) > 0) {
      hash.update(buffer.subarray(0, count))
    }
    return hash.digest('hex')
  } finally {
    closeSync(fd)
  }
}

const here = dirname(fileURLToPath(import.meta.url))
export const REPO_ROOT = resolve(here, '../../..')
export const BENCH_ROOT = resolve(here, '../..')
export const DEFAULT_CORPUS = resolve(REPO_ROOT, 'samples')
export const DEFAULT_RESULTS = resolve(BENCH_ROOT, 'results')

export type Row = {
  path: string
  size_bytes: number
  ok: boolean
  samples_ms: number[]
  median_ms: number | null
  entity_count?: number | null
  schema?: string | null
  error: string | null
  extra?: Record<string, unknown>
}

export function rowToDict(row: Row): Record<string, unknown> {
  const out: Record<string, unknown> = {
    path: row.path,
    size_bytes: row.size_bytes,
    ok: row.ok,
    samples_ms: [...row.samples_ms],
    median_ms: row.median_ms,
    entity_count: row.entity_count ?? null,
    schema: row.schema ?? null,
    error: row.error,
  }
  if (row.extra) Object.assign(out, row.extra)
  return out
}

export function nowUtcIso(): string {
  return new Date().toISOString().replace(/\.\d{3}Z$/, 'Z')
}

export function median(values: number[]): number {
  if (values.length === 0) return 0
  const ordered = [...values].sort((a, b) => a - b)
  const mid = Math.floor(ordered.length / 2)
  return ordered.length % 2 === 0
    ? (ordered[mid - 1]! + ordered[mid]!) / 2
    : ordered[mid]!
}

export function percentile(values: number[], p: number): number {
  if (values.length === 0) return 0
  const ordered = [...values].sort((a, b) => a - b)
  if (ordered.length === 1) return ordered[0]!
  const k = (ordered.length - 1) * (p / 100)
  const f = Math.floor(k)
  const c = Math.ceil(k)
  if (f === c) return ordered[k]!
  return ordered[f]! + (ordered[c]! - ordered[f]!) * (k - f)
}

export function geomean(values: number[]): number {
  const logs = values.filter((v) => v > 0).map((v) => Math.log(v))
  if (logs.length === 0) return 0
  return Math.exp(logs.reduce((a, b) => a + b, 0) / logs.length)
}

export function fmtMs(ms: number): string {
  if (ms < 1) return `${(ms * 1000).toFixed(0)} µs`
  if (ms < 1000) return `${ms.toFixed(1)} ms`
  return `${(ms / 1000).toFixed(2)} s`
}

export function fmtBytes(n: number): string {
  return `${(n / (1024 * 1024)).toFixed(2)} MiB`
}

export function boundError(message: string, limit = 240): string {
  const text = String(message).split(/\s+/).join(' ')
  if (text.length <= limit) return text
  return `${text.slice(0, limit - 1)}…`
}

export function gitInfo(repoRoot = REPO_ROOT): { git_commit: string | null; git_dirty: boolean } {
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

function toolVersion(cmd: string, args: string[] = ['--version']): string | undefined {
  try {
    const result = spawnSync(cmd, args, { encoding: 'utf8' })
    if (result.status !== 0) return undefined
    const text = `${result.stdout}${result.stderr}`.trim()
    return text.split('\n')[0] || undefined
  } catch {
    return undefined
  }
}

export function runtimeVersions(): Record<string, string> {
  const versions: Record<string, string> = {
    platform: `${process.platform}-${process.arch}`,
  }
  const bun = toolVersion('bun')
  const zig = toolVersion('zig', ['version'])
  if (bun) versions.bun = bun
  if (zig) versions.zig = zig
  return versions
}

export function aggregateRows(rows: Row[]): Record<string, unknown> {
  const succeeded = rows.filter((r) => r.ok && r.median_ms != null)
  const medians = succeeded.map((r) => r.median_ms as number)
  const bytesSucceeded = succeeded.reduce((n, r) => n + r.size_bytes, 0)
  const totalMedianMs = medians.reduce((a, b) => a + b, 0)
  const throughput =
    totalMedianMs > 0 ? bytesSucceeded / (totalMedianMs / 1000) / (1024 * 1024) : 0
  return {
    attempted: rows.length,
    succeeded: succeeded.length,
    failed: rows.length - succeeded.length,
    bytes_succeeded: bytesSucceeded,
    geomean_ms: geomean(medians),
    p50_ms: percentile(medians, 50),
    p95_ms: percentile(medians, 95),
    total_median_ms: totalMedianMs,
    throughput_mib_s: throughput,
  }
}

export function buildResult(opts: {
  benchmark: string
  config: Record<string, unknown>
  rows: Row[]
  environmentExtra?: Record<string, unknown>
  aggregateExtra?: Record<string, unknown>
}): Record<string, unknown> {
  const git = gitInfo()
  const processors = cpus()
  const environment: Record<string, unknown> = {
    ...git,
    platform: `${process.platform}-${process.arch}`,
    runtimes: runtimeVersions(),
    cpu: processors[0]?.model ?? 'unknown',
    cpu_count: processors.length,
    os: `${osType()} ${osRelease()}`,
    ...(opts.environmentExtra ?? {}),
  }
  const aggregate = {
    ...aggregateRows(opts.rows),
    ...(opts.aggregateExtra ?? {}),
  }
  return {
    schema_version: SCHEMA_VERSION,
    benchmark: opts.benchmark,
    generated_at: nowUtcIso(),
    environment,
    config: { ...opts.config },
    aggregate,
    rows: opts.rows.map(rowToDict),
  }
}

export function writeJson(path: string, payload: unknown): void {
  mkdirSync(dirname(path), { recursive: true })
  writeFileSync(path, `${JSON.stringify(payload, null, 2)}\n`, 'utf8')
}

function expandUser(path: string): string {
  if (path.startsWith('~/')) return resolve(homedir(), path.slice(2))
  if (path === '~') return homedir()
  return path
}

export function resolveSlopifc(explicit: string | null = null): string {
  const path = explicit
    ? resolve(expandUser(explicit))
    : resolve(REPO_ROOT, 'zig-out/bin', process.platform === 'win32' ? 'slopifc.exe' : 'slopifc')
  if (!existsSync(path) || !statSync(path).isFile()) {
    throw new Error(
      `slopifc not found: ${path}\n  build with: zig build -Doptimize=fast`,
    )
  }
  return path
}

export function resolveResultsDir(explicit: string | null = null): string {
  if (explicit) return resolve(expandUser(explicit))
  return resolve(DEFAULT_RESULTS)
}

export function resolveCorpus(explicit: string | null = null): string {
  if (explicit) return resolve(expandUser(explicit))
  return resolve(DEFAULT_CORPUS)
}

export function parsePositiveInt(value: number, name: string): number {
  if (!Number.isSafeInteger(value) || value < 1) {
    throw new Error(`${name} must be >= 1`)
  }
  return value
}

export function printRunBanner(opts: {
  title: string
  corpusRoot: string
  files: string[]
  surfaces: string[]
  repeat: number
  warmup: boolean
  resultsDir: string
  warnFull?: boolean
}): void {
  const totalBytes = opts.files.reduce((n, f) => n + statSync(f).size, 0)
  console.log(`== ${opts.title} ==`)
  console.log(`corpus:    ${opts.corpusRoot}  (${opts.files.length} files, ${fmtBytes(totalBytes)})`)
  console.log(`surfaces:  ${opts.surfaces.join(', ')}`)
  console.log(`repeat:    ${opts.repeat}   warmup: ${opts.warmup}`)
  console.log(`results:   ${opts.resultsDir}`)
  if (opts.warnFull && opts.files.length > 10) {
    console.log(
      'warning: large selection — full export/geometry runs may take hours and consume substantial disk',
    )
  }
  console.log('')
}

export function exitCodeForRows(rows: Row[]): number {
  return rows.every((r) => r.ok) ? 0 : 1
}

export type CliRunResult = {
  ok: boolean
  ms: number
  error: string | null
  exitCode: number | null
}

/** Wall-time a slopifc subprocess (stdout/stderr captured). */
export function timeCli(binary: string, args: string[], timeoutSec: number): CliRunResult {
  const started = performance.now()
  const proc = spawnSync(binary, args, {
    encoding: 'utf8',
    timeout: timeoutSec * 1000,
    maxBuffer: 64 * 1024 * 1024,
  })
  const ms = performance.now() - started
  if (proc.error) {
    const timedOut =
      (proc.error as NodeJS.ErrnoException).code === 'ETIMEDOUT' ||
      proc.signal === 'SIGTERM'
    const message = timedOut
      ? `timeout after ${timeoutSec}s`
      : proc.error.message
    return { ok: false, ms, error: boundError(message), exitCode: proc.status }
  }
  if (proc.status !== 0) {
    return {
      ok: false,
      ms,
      error: boundError(proc.stderr || proc.stdout || `exit ${proc.status}`),
      exitCode: proc.status,
    }
  }
  return { ok: true, ms, error: null, exitCode: 0 }
}

export function die(message: string, code = 2): never {
  console.error(`error: ${message}`)
  process.exit(code)
}
