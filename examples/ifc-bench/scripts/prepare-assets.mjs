import { rm } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { prepareAssets } from '../../scripts/prepare-assets.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const example = resolve(here, '..')
const repo = resolve(example, '../..')
const publicDir = resolve(example, 'public')

// Remove stale unhashed WASM copies from earlier builds. Vite emits
// content-hashed copies into dist/assets/ so fresh workers reuse the browser
// cache without paying a conditional revalidation round-trip inside init.
for (const stale of ['slopifc.wasm', 'web-ifc.wasm', 'web-ifc-mt.wasm']) {
  await rm(resolve(publicDir, stale), { force: true })
}

const assets = [
  {
    // A 16-entity smoke-test file so the page is usable before you have a
    // real model to hand. Far too small to benchmark anything.
    source: resolve(repo, 'testdata/rich.ifc'),
    target: resolve(publicDir, 'demo.ifc'),
    hint: 'Expected testdata/rich.ifc in the repo.',
  },
]

await prepareAssets(new URL('../', import.meta.url), assets, {
  stagePublicWasm: false,
})
