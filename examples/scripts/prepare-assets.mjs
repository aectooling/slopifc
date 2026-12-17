import { copyFile, mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { withoutDwarf } from '../../packages/wasm/scripts/strip-dwarf.mjs'

const repo = fileURLToPath(new URL('../../', import.meta.url))

/**
 * Stage the shared WASM artifact and any app-specific assets.
 *
 * The SPAs ship the same DWARF-stripped module as the npm package
 * (packages/wasm/scripts/copy-wasm.mjs), about 2.9 MB instead of 11 MB. Set
 * SLOPIFC_WASM_KEEP_DEBUG=1 to keep debug sections for local profiling.
 */
export async function prepareAssets(exampleUrl, extraAssets = [], options = {}) {
  const { stagePublicWasm = true } = options
  const example = fileURLToPath(exampleUrl)
  const source = resolve(repo, 'zig-out/wasm/slopifc.wasm')
  let bytes
  try {
    bytes = await readFile(source)
  } catch (error) {
    throw new Error(`Could not read ${source}. Run "zig build wasm" first.`, { cause: error })
  }
  const wasm = process.env.SLOPIFC_WASM_KEEP_DEBUG === '1' ? bytes : withoutDwarf(bytes)
  // Keep the package copy in step with zig-out for Node tests and Vite asset
  // imports that read packages/wasm/dist/slopifc.wasm; it is the same stripped
  // artifact.
  const targets = [
    ...(stagePublicWasm ? [resolve(example, 'public/slopifc.wasm')] : []),
    resolve(repo, 'packages/wasm/dist/slopifc.wasm'),
  ]
  for (const target of targets) {
    await mkdir(dirname(target), { recursive: true })
    await writeFile(target, wasm)
  }
  for (const { source, target, hint } of extraAssets) {
    try {
      await mkdir(dirname(target), { recursive: true })
      await copyFile(source, target)
    } catch (error) {
      throw new Error(`Could not copy ${source} to ${target}. ${hint}`, { cause: error })
    }
  }
  const destination = stagePublicWasm ? resolve(example, 'public') : resolve(repo, 'packages/wasm/dist')
  console.log(`staged slopifc.wasm (${wasm.length.toLocaleString()} bytes) in ${destination}`)
}
