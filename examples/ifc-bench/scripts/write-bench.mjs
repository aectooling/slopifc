// Run one write scenario in a dedicated worker or Python process, then reopen
// its file in a separate IfcOpenShell process. Repeat with identical inputs.
import { createHash } from 'node:crypto'
import { appendFileSync, closeSync, existsSync, mkdirSync, openSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs'
import { cpus, freemem, loadavg, platform, release, totalmem } from 'node:os'
import { resolve } from 'node:path'
import { createInterface } from 'node:readline'
import { spawn } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { Worker } from 'node:worker_threads'
import { setTimeout as wait } from 'node:timers/promises'
import { fixture, spec } from './write-input.mjs'

const [engine, operation, schema, width = 'none', countArg, outputRoot = 'zig-out/m4e/demo'] = process.argv.slice(2)
const schemas = ['IFC4', 'IFC2X3']
const engines = ['slopifc', 'web-ifc', 'ifcopenshell']
const cases = ['rename', 'pset', 'mesh', 'extrusion', 'mapped', 'brep']
const count = Number(countArg ?? spec[operation])
if (!engines.includes(engine) || !cases.includes(operation) || !schemas.includes(schema) ||
    !Number.isInteger(count) || count <= 0 || count > spec[operation] ||
    !(operation === 'mesh' ? ['f32', 'f64'].includes(width) : width === 'none') ||
    (operation === 'brep' && schema !== 'IFC4')) {
  throw new Error('Usage: node write-bench.mjs slopifc|web-ifc|ifcopenshell rename|pset|mesh|extrusion|mapped|brep IFC4|IFC2X3 f32|f64|none [count] [outputRoot]')
}
const root = resolve(outputRoot)
mkdirSync(root, { recursive: true })
const label = [engine, operation, schema, width, count].join('-')
const results = resolve(root, label + '.jsonl')
const path = resolve(root, label + '.job.json')
const generated = operation === 'rename' || operation === 'pset' ? spec.editProducts : 0
const input = resolve(root, label + '.input.ifc')
const output = resolve(root, label + '.ifc')
const job = { engine, operation, schema, width, count, input, output }
const data = fixture(schema, generated)
const sha256 = value => createHash('sha256').update(value).digest('hex')
const emit = value => {
  const row = { engine, operation, schema, width, count, ...value }
  appendFileSync(results, JSON.stringify(row) + '\n')
  if (row.phase !== 'authored') console.log(JSON.stringify(row))
}
const python = fileURLToPath(new URL('./write-ifcopenshell.py', import.meta.url))

function runPython(mode) {
  const args = ['run', '--with', 'ifcopenshell==0.9.0.post1', 'python', python, mode, path]
  return new Promise(resolveExit => {
    const proc = spawn('uv', args, { stdio: ['ignore', 'pipe', 'pipe'] })
    const output = createInterface({ input: proc.stdout })
    output.on('line', line => {
      try { emit({ transport: 'python', ...JSON.parse(line) }) }
      catch { emit({ phase: 'python_stdout', line }) }
    })
    proc.stderr.on('data', chunk => emit({ phase: 'python_stderr', message: chunk.toString() }))
    proc.on('error', error => emit({ phase: 'error', message: error.message }))
    proc.on('close', (code, signal) => {
      emit({ phase: 'python_exit', step: mode, code, signal })
      resolveExit(code === 0)
    })
  })
}

function runWorker() {
  return new Promise(resolveExit => {
    const worker = new Worker(new URL('./write.worker.mjs', import.meta.url), { workerData: job })
    let saved = false
    worker.on('message', row => { saved ||= row.phase === 'saved'; emit(row) })
    worker.on('error', error => emit({ phase: 'error', message: error.message }))
    worker.on('exit', code => {
      emit({ phase: 'worker_exit', code })
      resolveExit(code === 0 && saved)
    })
  })
}

async function run() {
  const lock = resolve(root, label + '.lock')
  try {
    closeSync(openSync(lock, 'wx'))
  } catch (error) {
    if (error.code !== 'EEXIST') throw error
    // A concurrent matrix already owns this exact job and output directory.
    // Wait for it instead of opening or truncating any shared output.
    console.log('Waiting for ' + label + ' in the other matrix')
    while (existsSync(lock)) await wait(1000)
    const lines = readFileSync(results, 'utf8').trim().split('\n').map(line => JSON.parse(line))
    if (!lines.some(row => row.phase === 'verified' || row.phase === 'unavailable')) process.exitCode = 1
    return
  }
  try {
    writeFileSync(input, data)
    writeFileSync(path, JSON.stringify(job) + '\n')
    writeFileSync(results, '')
    emit({
      phase: 'setup', generator: spec.version, fixtureBytes: Buffer.byteLength(data), fixtureSha256: sha256(data),
      specSha256: sha256(readFileSync(new URL('./write-spec.json', import.meta.url))),
      output, node: process.version, os: platform() + ' ' + release(), cpu: cpus()[0]?.model,
      logicalCPUs: cpus().length, loadAverage: loadavg(), memoryBytes: totalmem(), availableMemoryBytes: freemem(),
      processFlags: process.execArgv, started: new Date().toISOString(),
    })
    if (engine === 'slopifc' && operation === 'brep') {
      emit({ phase: 'unavailable', owner: 'M5 PR 7', reason: 'No general topology writer in the SDK' })
    } else {
      const written = engine === 'ifcopenshell' ? await runPython('write') : await runWorker()
      if (!written || !existsSync(output) || !await runPython('verify')) process.exitCode = 1
    }
  } finally {
    unlinkSync(lock)
  }
}

await run()
