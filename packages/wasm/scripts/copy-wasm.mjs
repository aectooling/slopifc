#!/usr/bin/env node
/**
 * Build the canonical WASM artifact with Zig and copy it into `dist`.
 *
 * `zig build wasm` stays a Zig-only step that writes to `zig-out`; assembling
 * the package directory is this script's job. Set `SLOPIFC_SKIP_ZIG_BUILD=1` to
 * reuse an existing `zig-out/wasm/slopifc.wasm` (CI stages that already ran the
 * Zig build).
 */
import { spawnSync } from 'node:child_process'
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { withoutDwarf } from './strip-dwarf.mjs'

const packageDir = dirname(dirname(fileURLToPath(import.meta.url)))
const repoRoot = dirname(dirname(packageDir))
const artifact = join(repoRoot, 'zig-out', 'wasm', 'slopifc.wasm')
const destination = join(packageDir, 'dist', 'slopifc.wasm')

if (process.env.SLOPIFC_SKIP_ZIG_BUILD !== '1') {
  const result = spawnSync(process.env.ZIG ?? 'zig', ['build', 'wasm'], {
    cwd: repoRoot,
    stdio: 'inherit',
  })
  if (result.error !== undefined) {
    console.error(
      `failed to run "zig build wasm": ${result.error.message}\n` +
        'Install Zig, or set SLOPIFC_SKIP_ZIG_BUILD=1 to reuse zig-out/wasm/slopifc.wasm.',
    )
    process.exit(1)
  }
  if (result.status !== 0) {
    process.exit(result.status ?? 1)
  }
}

let bytes
try {
  bytes = await readFile(artifact)
} catch {
  console.error(`missing WASM artifact: ${artifact}\nRun "zig build wasm" first.`)
  process.exit(1)
}

await mkdir(dirname(destination), { recursive: true })
const packaged = process.env.SLOPIFC_WASM_KEEP_DEBUG === '1'
  ? bytes
  : withoutDwarf(bytes)
// A function or address the module uses but does not define becomes an import, not a link error.
const provided = ['memory', '__indirect_function_table', '__stack_pointer', '__memory_base', '__table_base', 'slopifc_wasm_emit']
const missing = WebAssembly.Module.imports(new WebAssembly.Module(packaged))
  .filter(({ module, name }) => module !== 'env' || !provided.includes(name))
if (missing.length > 0) {
  console.error(`slopifc.wasm does not define ${missing.map(({ name }) => name).join(', ')}`)
  process.exit(1)
}
await writeFile(destination, packaged)
console.log(`copied slopifc.wasm (${packaged.length.toLocaleString()} bytes) to dist/`)
