#!/usr/bin/env bun
// Compare decoder wrappers on exactly one target runtime adapter and WASM artifact.
import assert from 'node:assert/strict'
import { dirname, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { options, setup, sourceInfo, fixture, row, report } from './access-common.mjs'

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '../..')
const args = options(repo, 'wasm-aggregate-small', { baselineRoot: null, operations: 8192 })
const { runtime, environment } = await setup(args, 'packages/wasm/src/core/decode-value.ts')
const variants = []
for (const [name, root] of args.baselineRoot ? [['baseline', args.baselineRoot], ['candidate', args.packageRoot]] : [['candidate', args.packageRoot]]) {
  const { createEntityStore } = await import(pathToFileURL(resolve(root, 'packages/wasm/src/core/entities.ts')).href)
  variants.push({ name, createEntityStore })
  environment.variants ??= {}
  environment.variants[name] = { package_root: root,
    ...await sourceInfo(root, ['packages/wasm/src/core/entities.ts', 'packages/wasm/src/core/decode-value.ts']) }
}
const real = (value) => ({ kind: 'real', value })
const list = (values) => ({ kind: 'list', values })
const cases = []
for (const length of [0, 1, 2, 3, 4, 8, 16]) {
  cases.push({ id: length === 0 ? 'scalar' : `flat-${length}`, length, shape: 'flat',
    literal: length === 0 ? '1.' : '(' + Array.from({ length }, (_, i) => `${i + 1}.`).join(',') + ')',
    expected: length === 0 ? real(1) : list(Array.from({ length }, (_, i) => real(i + 1))),
    last: length || 1, operations: args.operations, entityRows: 256 })
}
// A small immediate child count must not send a large subtree through repeated rescans.
for (const width of [256, 512, 1024, 2048]) {
  let literal = '(' + Array.from({ length: width }, (_, i) => `${i + 1}.`).join(',') + ')'
  let expected = list(Array.from({ length: width }, (_, i) => real(i + 1)))
  for (let depth = 0; depth < 4; depth++) { literal = '(' + literal + ')'; expected = list([expected]) }
  cases.push({ id: `nested-wide-${width}`, shape: 'nested-wide', width, depth: 5, literal, expected,
    last: width, operations: Math.min(args.operations, 8), entityRows: 1 })
}
for (const depth of [4, 8, 16, 31, 32, 128, 256]) {
  let literal = '1.'
  let expected = real(1)
  for (let i = 0; i < depth; i++) { literal = '(' + literal + ')'; expected = list([expected]) }
  cases.push({ id: `nested-deep-${depth}`, shape: 'nested-deep', depth, literal, expected,
    last: 1, operations: Math.min(args.operations, 64), entityRows: 1 })
}
const rows = []
for (const testCase of cases) {
  const { literal, expected, entityRows, operations, last, ...dimensions } = testCase
  const source = fixture(Array.from({ length: entityRows }, (_, i) => `#${i + 1}=IFCCARTESIANPOINT(${literal});`).join(''))
  const contexts = []
  try {
    for (const variant of variants) {
      const model = await runtime.open(source)
      const context = { name: variant.name, model, samples: [] }
      contexts.push(context)
      const store = variant.createEntityStore(model)
      const entities = Array.from({ length: entityRows }, (_, i) => store.at(i))
      try {
        for (const entity of entities) assert.deepStrictEqual(entity.get(0), expected)
      } catch (error) {
        // Older stores cannot represent paths beyond 32 indices. Verify that
        // exact limitation without presenting it as a successful timed decode.
        if (variant.name !== 'baseline' || testCase.shape !== 'nested-deep' || testCase.depth < 32 ||
          error.name !== 'IfcInvalidArgumentError' || !error.message.includes('between 1 and 32 indices')) throw error
        context.unsupported = 'baseline lazy-value path exceeds 32 indices'
        continue
      }
      context.run = (count) => {
        let sum = 0
        for (let i = 0; i < count; i++) {
          let value = entities[i % entityRows].get(0)
          while (value.kind === 'list') value = value.values[value.values.length - 1]
          sum += value.value
        }
        return sum
      }
      if (args.warmup) assert.equal(context.run(operations * 2), operations * 2 * last)
    }
    for (let round = 0; round < args.repeat; round++) {
      const supported = contexts.filter((context) => !context.unsupported)
      const ordered = round % 2 === 0 ? supported : [...supported].reverse()
      for (const context of ordered) {
        Bun.gc(true)
        const started = performance.now()
        const sum = context.run(operations)
        const elapsed = performance.now() - started
        assert.equal(sum, operations * last)
        context.samples.push(elapsed)
      }
    }
    for (const context of contexts) {
      const result = row({ ...dimensions, variant: context.name, metric: 'decode',
        operations, entity_rows: entityRows }, source, context.samples)
      if (context.unsupported) Object.assign(result, { ok: null, unsupported: context.unsupported })
      rows.push(result)
    }
  } finally { for (const context of contexts) context.model.close() }
}
await report(args, 'access.wasm-aggregate-small', environment, {
  comparison: 'both entity stores use the target package runtime adapter and identical WASM binary',
  order: 'alternate baseline/candidate by measured round', gc: 'full Bun GC before each timed block',
  warmup_scope: 'two blocks of operations per fixture and variant when --warmup is supplied',
  correctness_preflight: 'all fixture values decoded and compared before warmup or timing; this primes decoder code even without --warmup',
  timer_boundary: 'get(0) through cached entity wrapper plus last numeric leaf traversal/checksum; open/store creation/GC/value assertions excluded',
}, rows)
