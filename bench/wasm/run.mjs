#!/usr/bin/env bun
/**
 * WASM binding benchmark orchestrator.
 */
import { resolve, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { spawnSync } from 'node:child_process'

const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, '../..')

function usage() {
  return `Usage: bun run run.mjs <open|geometry|lazy-element|all> [options]

WASM binding benches. Options are forwarded to the harness.

examples:
  bun run open -- --warmup --repeat 2 --limit 3
  bun run geometry -- --warmup --limit 1
  bun run lazy-element -- --repeat 3
  bun run all -- --warmup --limit 1`
}

function die(message, code = 2) {
  console.error(`error: ${message}`)
  process.exit(code)
}

function runHarness(script, args) {
  const cmd = ['bun', '--expose-gc', resolve(here, script), ...args]
  console.log(`$ ${cmd.join(' ')}`)
  const proc = spawnSync(cmd[0], cmd.slice(1), {
    cwd: repoRoot,
    stdio: 'inherit',
  })
  if (proc.error) {
    console.error(proc.error.message)
    return 1
  }
  return proc.status ?? 1
}

function stripGeometryOnly(args) {
  const out = []
  for (const a of args) {
    if (a === '--all' || a === '--geometry-all') continue
    out.push(a)
  }
  return out
}

function main(argv) {
  const [command, ...rest] = argv
  if (!command || command === '-h' || command === '--help') {
    console.log(usage())
    return command ? 0 : 2
  }
  if (
    command !== 'open' &&
    command !== 'geometry' &&
    command !== 'lazy-element' &&
    command !== 'all'
  ) {
    die(`unknown command: ${command}\n\n${usage()}`)
  }

  const codes = []
  if (command === 'open') {
    codes.push(runHarness('open.mjs', rest))
  } else if (command === 'geometry') {
    codes.push(runHarness('geometry.mjs', rest))
  } else if (command === 'lazy-element') {
    codes.push(runHarness('lazy-element.mjs', rest))
  } else {
    codes.push(runHarness('open.mjs', stripGeometryOnly(rest)))
    codes.push(runHarness('geometry.mjs', rest))
  }

  if (codes.some((c) => c === 2)) return 2
  return codes.some((c) => c !== 0) ? 1 : 0
}

process.exit(main(process.argv.slice(2)))
