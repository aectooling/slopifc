import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, '../..')
const wasmPkg = resolve(repoRoot, 'packages/wasm')
const wasmSrc = resolve(wasmPkg, 'src')
const require = createRequire(import.meta.url)
const slopIfcWasm = resolve(wasmPkg, 'dist/slopifc.wasm')
const webIfcWasm = require.resolve('web-ifc/web-ifc.wasm')
/**
 * So the UI can credit each engine with the exact version it benchmarked.
 * Read off disk rather than resolved: neither package exports
 * `./package.json`.
 */
const versionOf = (pkg: string): string => {
  const manifest = resolve(here, 'node_modules', pkg, 'package.json')
  return (JSON.parse(readFileSync(manifest, 'utf8')) as { version: string })
    .version
}

export default defineConfig({
  define: {
    __IFC_LITE_VERSION__: JSON.stringify(versionOf('@ifc-lite/parser')),
    __WEB_IFC_VERSION__: JSON.stringify(versionOf('web-ifc')),
  },
  plugins: [react(), tailwindcss()],
  // Absolute on the hosted Worker (`/bench/`); relative for local `vite preview`.
  base: process.env.SLOPIFC_SITE_BASE || './',
  resolve: {
    alias: {
      // Same aliasing as examples/ifc-viewer: consume the package sources so
      // the demo tracks the working tree rather than a stale `dist/`.
      '@aectooling/slopifc-wasm': resolve(wasmSrc, 'index.ts'),
      // Only StepExporter is used; bypass the barrel export and stub the unused
      // normalizeMapGeometry dynamic import so Vite does not emit ~25 MB of
      // unused @ifc-lite/geometry / geoparquet / rhino WASM assets.
      '@ifc-lite/export': resolve(
        here,
        'node_modules/@ifc-lite/export/dist/step-exporter.js',
      ),
      '@ifc-lite/geometry': resolve(here, 'src/stubs/ifc-lite-geometry.ts'),
      // Emit both engines' WASM binaries as content-hashed assets under
      // `assets/` so fresh workers hit immutable browser caches instead of
      // revalidating unhashed `public/*.wasm` URLs inside timed `init`.
      '~bench-wasm/slopifc.wasm?url': `${slopIfcWasm}?url`,
      '~bench-wasm/web-ifc.wasm?url': `${webIfcWasm}?url`,
    },
  },
  server: {
    fs: {
      allow: [here, wasmPkg, repoRoot],
    },
  },
  worker: {
    format: 'es',
  },
  optimizeDeps: {
    exclude: ['@aectooling/slopifc-wasm'],
  },
})
