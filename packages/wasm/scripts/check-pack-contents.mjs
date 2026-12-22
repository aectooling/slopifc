#!/usr/bin/env node
/**
 * Verify an existing tarball, or pack one into a temporary directory when no
 * tarball is supplied. Check everything a consumer needs: JS, types and WASM.
 *
 * This never publishes. It is the guard that stops "works in the repo, missing
 * in the tarball" regressions.
 */
import { spawnSync } from 'node:child_process'
import { mkdtemp, readdir, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const packageDir = dirname(dirname(fileURLToPath(import.meta.url)))

const REQUIRED = [
  'package/package.json',
  'package/LICENSE',
  'package/THIRD_PARTY_NOTICES.md',
  'package/dist/index.js',
  'package/dist/importers/index.js',
  'package/dist/importers/index.d.ts',
  'package/dist/index.d.ts',
  'package/dist/ids/index.js',
  'package/dist/ids/index.d.ts',
  'package/dist/bcf/index.js',
  'package/dist/bcf/index.d.ts',
  'package/dist/plan/index.js',
  'package/dist/plan/index.d.ts',
  'package/dist/schema/index.js',
  'package/dist/schema/index.d.ts',
  'package/dist/three/index.js',
  'package/dist/three/index.d.ts',
  'package/dist/parser.worker.js',
  'package/dist/parser.worker.d.ts',
  'package/dist/slopifc.wasm',
]

const ALLOWED_TOP_LEVEL = new Set([
  'package/package.json',
  'package/LICENSE',
  'package/README.md',
  'package/THIRD_PARTY_NOTICES.md',
])

function run(command, args, options = {}) {
  const result = spawnSync(command, args, {
    cwd: packageDir,
    encoding: 'utf8',
    ...options,
  })
  if (result.error !== undefined) {
    throw new Error(`failed to run ${command}: ${result.error.message}`)
  }
  if (result.status !== 0) {
    throw new Error(
      `${command} ${args.join(' ')} exited with ${result.status}\n${result.stderr ?? ''}`,
    )
  }
  return result.stdout
}

const args = process.argv.slice(2)
if (args.length !== 0 && (args.length !== 2 || args[0] !== '--tarball' || !args[1])) {
  throw new Error('usage: check-pack-contents.mjs [--tarball PATH]')
}

// Keep the no-argument command for local callers, but allow release CI to
// inspect the exact npm archive it will upload.
const destination = args.length === 0 ? await mkdtemp(join(tmpdir(), 'slopifc-pack-')) : undefined
try {
  let tarball = args.length === 2 ? resolve(args[1]) : undefined
  if (destination !== undefined) {
    run('bun', ['pm', 'pack', '--destination', destination])
    const tarballs = (await readdir(destination)).filter((name) => name.endsWith('.tgz'))
    if (tarballs.length !== 1) {
      throw new Error(`expected exactly one tarball, found ${tarballs.length}`)
    }
    tarball = join(destination, tarballs[0])
  }

  const entries = run('tar', ['-tf', tarball])
    .split('\n')
    .map((line) => line.trim().replace(/^\.\//, ''))
    .filter(Boolean)

  const missing = REQUIRED.filter((entry) => !entries.includes(entry))
  if (missing.length > 0) {
    console.error(
      `packed tarball ${basename(tarball)} is missing:\n  ${missing.join('\n  ')}`,
    )
    console.error(`\nit contains:\n  ${entries.join('\n  ')}`)
    throw new Error('tarball is missing required files')
  }

  // Every emitted JS/declaration/map must still have a source module. Merely
  // allowing all of dist/ lets deleted modules survive incremental builds.
  const allowed = new Set([...ALLOWED_TOP_LEVEL, 'package/dist/slopifc.wasm'])
  for (const source of await readdir(join(packageDir, 'src'), { recursive: true })) {
    if (!source.endsWith('.ts')) continue
    const stem = source.replaceAll('\\', '/').slice(0, -3)
    for (const suffix of ['.js', '.js.map', '.d.ts', '.d.ts.map']) {
      allowed.add(`package/dist/${stem}${suffix}`)
    }
  }
  const unexpected = entries.filter((entry) => !allowed.has(entry))
  if (unexpected.length > 0) {
    console.error(
      `packed tarball ${basename(tarball)} contains unexpected files:\n  ${unexpected.join('\n  ')}`,
    )
    throw new Error('tarball contains unexpected files')
  }

  console.log(
    `${basename(tarball)}: ${entries.length} entries, all required files present`,
  )
} finally {
  if (destination !== undefined) await rm(destination, { recursive: true, force: true })
}
