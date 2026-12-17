import { createHash } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { readFile, mkdir, writeFile } from 'node:fs/promises'
import { cpus } from 'node:os'
import { dirname, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

export const hash = (bytes) => createHash('sha256').update(bytes).digest('hex')
export function median(values) {
  if (values.length === 0) return null
  const sorted = [...values].sort((a, b) => a - b)
  const middle = Math.floor(sorted.length / 2)
  return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
}
export function phaseDuration(phases, start, end) {
  const started = phases.find((entry) => entry.phase === start)?.elapsedMs
  const ended = phases.find((entry) => entry.phase === end)?.elapsedMs
  if (!Number.isFinite(started) || !Number.isFinite(ended) || ended < started) {
    throw new Error(`missing or invalid phase interval: ${start} to ${end}`)
  }
  return ended - started
}
export function options(repo, name, extra = {}) {
  const args = { packageRoot: repo, repeat: 7, warmup: false, build: false,
    optimize: null, zig: 'zig', out: resolve(repo, `bench/results/access/${name}.json`), ...extra }
  for (let i = 2; i < process.argv.length; i++) {
    const flag = process.argv[i]
    if (flag === '--warmup') { args.warmup = true; continue }
    if (flag === '--build') { args.build = true; continue }
    const value = process.argv[++i]
    if (!value) throw new Error(`${flag} requires a value`)
    if (flag === '--package-root') args.packageRoot = resolve(value)
    else if (flag === '--out') args.out = resolve(value)
    else if (flag === '--repeat') args.repeat = Number(value)
    else if (flag === '--optimize') args.optimize = value
    else if (flag === '--zig') args.zig = value
    else if (flag === '--baseline-root' && 'baselineRoot' in args) args.baselineRoot = resolve(value)
    else if (flag === '--operations' && 'operations' in args) args.operations = Number(value)
    else throw new Error(`unknown option ${flag}`)
  }
  for (const key of ['repeat', 'operations']) {
    if (key in args && (!Number.isSafeInteger(args[key]) || args[key] < 1)) throw new Error(`${key} must be positive`)
  }
  args.optimize = normalizeOptimize(args.optimize)
  return args
}
export function normalizeOptimize(value) {
  const mode = ({ Debug: 'debug', ReleaseSafe: 'safe', ReleaseFast: 'fast', ReleaseSmall: 'small' })[value] ?? value
  if (!['debug', 'safe', 'fast', 'small'].includes(mode)) {
    throw new Error('--optimize must declare debug, safe, fast, small, Debug, ReleaseSafe, ReleaseFast or ReleaseSmall; use --build to verify the build invocation')
  }
  return mode
}
export function buildArguments(args) {
  return ['build', 'wasm', `-Dwasm-optimize=${normalizeOptimize(args.optimize)}`]
}
export async function sourceInfo(root, filenames) {
  const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' }).trim()
  return { source_revision: git('rev-parse', 'HEAD'), source_dirty: git('status', '--porcelain').length > 0,
    source_sha256: Object.fromEntries(await Promise.all(filenames.map(async (file) => [file, hash(await readFile(resolve(root, file)))]))) }
}
export async function setup(args, wrapperFile) {
  const zigVersion = execFileSync(args.zig, ['version'], { encoding: 'utf8' }).trim()
  const buildArgs = buildArguments(args)
  if (args.build) execFileSync(args.zig, buildArgs, { cwd: args.packageRoot, stdio: 'inherit' })
  const wasmPath = resolve(args.packageRoot, 'zig-out/wasm/slopifc.wasm')
  const wasmBinary = await readFile(wasmPath)
  const { createSlopIfc } = await import(pathToFileURL(resolve(args.packageRoot, 'packages/wasm/src/core/runtime.ts')).href)
  return { runtime: await createSlopIfc({ wasmBinary }), environment: {
    platform: `${process.platform}-${process.arch}`, cpu: cpus()[0]?.model,
    runtimes: { bun: process.versions.bun, node: process.versions.node },
    compiler: { executable: args.zig, version: zigVersion },
    build: { optimize: args.optimize, provenance: args.build ? 'executed by harness' : 'caller-declared, artifact build not verified',
      invocation: args.build ? [args.zig, ...buildArgs] : null },
    wasm: wasmPath, wasm_sha256: hash(wasmBinary),
    ...await sourceInfo(args.packageRoot, [wrapperFile, 'packages/wasm/src/core/model.ts', 'packages/wasm/src/abi/raw-api.ts', 'packages/wasm/src/core/runtime.ts']),
  } }
}
export function fixture(records) {
  return new TextEncoder().encode("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;" + records + 'ENDSEC;END-ISO-10303-21;')
}
export function row(fields, source, samples_ms) {
  return { path: `synthetic/${fields.id}/${fields.variant ?? fields.metric}`, ...fields,
    ok: true, entity_count: fields.entity_count ?? fields.entity_rows ?? null, schema: 'IFC4', error: null,
    source_sha256: hash(source), size_bytes: source.length, samples_ms, median_ms: median(samples_ms) }
}
export async function report(args, benchmark, environment, config, rows) {
  const payload = { schema_version: 1, benchmark, generated_at: new Date().toISOString(), environment,
    config: { repeat: args.repeat, warmup: args.warmup, ...config },
    aggregate: { attempted: rows.length, succeeded: rows.filter((row) => row.ok === true).length,
      failed: rows.filter((row) => row.ok === false).length, skipped: rows.filter((row) => row.ok === null).length }, rows }
  await mkdir(dirname(args.out), { recursive: true })
  await writeFile(args.out, JSON.stringify(payload, null, 2) + '\n')
  console.log(JSON.stringify(rows.map(({ id, metric, variant, median_ms }) => ({ id, metric, variant, median_ms })), null, 2))
  console.log(args.out)
}
