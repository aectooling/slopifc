import { readFile, writeFile } from 'node:fs/promises'
import { createHash } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { createSlopIfc } from '../src/index.ts'

const [outputPath, baselinePath, candidatePath, ...flags] = process.argv.slice(2)
if (!outputPath || !baselinePath || !candidatePath || flags.length % 2 !== 0) {
  throw new Error('Usage: bun scripts/bench-utf8-projection.ts output.json baseline.wasm candidate.wasm [--rows N] [--samples N] [--warmups N] [--compiler-label TEXT]')
}
const options = new Map<string, string>()
for (let i = 0; i < flags.length; i += 2) {
  const key = flags[i]!
  if (!['--rows', '--samples', '--warmups', '--compiler-label'].includes(key) || options.has(key)) {
    throw new Error(`Unknown or repeated option: ${key}`)
  }
  const value = flags[i + 1]!
  if (value.startsWith('--')) throw new Error(`Missing value for ${key}`)
  options.set(key, value)
}
function integerOption(key: string, fallback: number, minimum: number): number {
  const value = Number(options.get(key) ?? fallback)
  if (!Number.isSafeInteger(value) || value < minimum) throw new Error(`Invalid ${key}`)
  return value
}
const rows = integerOption('--rows', 10000, 3)
const samples = integerOption('--samples', 7, 1)
const warmups = integerOption('--warmups', 3, 0)
if (!Number.isSafeInteger(samples + warmups)) throw new Error('Too many repetitions')
const root = fileURLToPath(new URL('../../../', import.meta.url))
const artifacts = await Promise.all([baselinePath, candidatePath].map(async path => ({
  path, bytes: await readFile(path),
})))
const revision = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root }).toString().trim()
const dirty = execFileSync('git', ['status', '--porcelain'], { cwd: root }).toString()
const results = []

for (const workload of ['narrow', 'wide', 'long', 'empty'] as const) {
  const width = workload === 'wide' ? 4 : 1
  const attributes = ['Name', 'Description', 'ObjectType', 'Tag'].slice(0, width)
  const suffix = 'abcdef'.repeat(workload === 'long' ? 512 : 12)
  const encoded = "It''s \\X2\\4E2D6587\\X0\\ " + suffix
  const decoded = "It's 中文 " + suffix
  const expectedName = (row: number) => workload === 'empty'
    ? (row % 2 ? undefined : '')
    : row % 5 === 0 ? undefined : row % 5 === 1 ? '' : decoded
  const entities = Array.from({ length: rows }, (_, row) => {
    const name = expectedName(row)
    const nameToken = name === undefined ? '$' : name === '' ? "''" : `'${encoded}'`
    return `#${row + 1}=${row % 2 ? 'IFCSLAB' : 'IFCWALL'}('id${row}',$,${nameToken},'${encoded}','${encoded}',$,$,'${encoded}');`
  })
  const source = new TextEncoder().encode(
    "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;" + entities.join('') + 'ENDSEC;END-ISO-10303-21;',
  )
  for (let repetition = 0; repetition < samples + warmups; repetition++) {
    for (const artifact of repetition % 2 ? [1, 0] : [0, 1]) {
      const runtime = await createSlopIfc({ wasmBinary: artifacts[artifact]!.bytes })
      using model = await runtime.open(source)
      const before = model.getMemoryStats()
      const start = performance.now()
      using prepared = await model.prepare({
        render: false,
        metadata: { entityTypes: ['IFCPRODUCT'], includeSubtypes: true, attributes },
      })
      const ms = performance.now() - start
      const after = model.getMemoryStats()
      const table = prepared.getMetadata()!
      if (table.count !== rows) throw new Error('Wrong row count')
      // All correctness reads are outside the timed preparation interval.
      for (const attribute of attributes) {
        const column = table.column(attribute)!
        if (column.kind !== 'utf8') throw new Error(`Wrong kind: ${attribute}`)
        for (let row = 0; row < rows; row++) {
          const expected = attribute === 'Name' ? expectedName(row) : decoded
          const actual = column.get(row)
          if (expected === undefined ? actual != null : actual !== expected) {
            throw new Error(`Wrong ${attribute} at row ${row}`)
          }
          if (table.expressIDs[row] !== BigInt(row + 1)) throw new Error('Wrong source order')
        }
      }
      results.push({ artifact, workload, warmup: repetition < warmups, width, repetition, ms, sourceBytes: source.length, before, after })
    }
  }
}
const output = {
  revision, dirty,
  // This is a caller-supplied build declaration, not inferred from the binary.
  compilerLabel: options.get('--compiler-label') ?? 'unspecified',
  runtime: process.versions,
  artifacts: artifacts.map(({ path, bytes }) => ({ path, sha256: createHash('sha256').update(bytes).digest('hex') })),
  rows, repetitions: samples + warmups, warmups, samples, results,
}
await writeFile(outputPath, JSON.stringify(output, null, 2) + '\n')
console.log(`Wrote ${results.length} samples, including warmups, to ${outputPath}`)
