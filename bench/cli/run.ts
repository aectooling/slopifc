#!/usr/bin/env bun
/** CLI binding benchmark orchestrator (Bun/TS). */
import { main as parseMain } from './parse.ts'
import { main as exportMain } from './export.ts'

function usage(): string {
  return `Usage: bun run run.ts <parse|export|all> [options]

CLI binding benches for zigcconvert.

examples:
  bun run parse -- --warmup --repeat 3 --limit 3
  bun run export -- --warmup --limit 3 --formats obj,dxf
  bun run all -- --warmup --limit 1`
}

function die(message: string, code = 2): never {
  console.error(`error: ${message}`)
  process.exit(code)
}

function stripExportOnly(args: string[]): string[] {
  const out: string[] = []
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i]!
    if (a === '--formats') {
      i += 1
      continue
    }
    out.push(a)
  }
  return out
}

function main(argv: string[]): number {
  const [command, ...rest] = argv
  if (!command || command === '-h' || command === '--help') {
    console.log(usage())
    return command ? 0 : 2
  }
  if (command !== 'parse' && command !== 'export' && command !== 'all') {
    die(`unknown command: ${command}\n\n${usage()}`)
  }

  const codes: number[] = []
  if (command === 'parse') {
    codes.push(parseMain(rest))
  } else if (command === 'export') {
    codes.push(exportMain(rest))
  } else {
    codes.push(parseMain(stripExportOnly(rest)))
    codes.push(exportMain(rest))
  }

  if (codes.some((c) => c === 2)) return 2
  return codes.some((c) => c !== 0) ? 1 : 0
}

process.exit(main(process.argv.slice(2)))
