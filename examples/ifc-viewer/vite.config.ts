import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, '../..')
const wasmPkg = resolve(repoRoot, 'packages/wasm')
const wasmSrc = resolve(wasmPkg, 'src')

export default defineConfig({
  plugins: [react(), tailwindcss()],
  // Absolute on the hosted Worker (`/viewer/`); relative for local `vite preview`.
  base: process.env.SLOPIFC_SITE_BASE || './',
  resolve: {
    alias: {
      // Production profiling is opt-in for the ledger's model_1 timing gate.
      ...(process.env.SLOPIFC_REACT_PROFILE === '1' ? { 'react-dom/client': resolve(here, 'node_modules/react-dom/profiling.js') } : {}),
      '@aectooling/slopifc-wasm/importers': resolve(wasmSrc, 'importers/index.ts'),
      '@aectooling/slopifc-wasm/bcf': resolve(wasmSrc, 'bcf/index.ts'),
      '@aectooling/slopifc-wasm/plan': resolve(wasmSrc, 'plan/index.ts'),
      '@aectooling/slopifc-wasm/schema': resolve(wasmSrc, 'schema/index.ts'),
      '@aectooling/slopifc-wasm/three': resolve(wasmSrc, 'three/index.ts'),
      '@aectooling/slopifc-wasm': resolve(wasmSrc, 'index.ts'),
    },
  },
  server: {
    // Aliased @aectooling/slopifc-wasm lives outside the example root; allow the parser
    // worker module and WASM package sources to be served in dev.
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
