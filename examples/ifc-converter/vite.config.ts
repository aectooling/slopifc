import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const repoRoot = resolve(here, '../..')
const wasmPkg = resolve(repoRoot, 'packages/wasm')
const wasmSrc = resolve(wasmPkg, 'src')

export default defineConfig({
  plugins: [react()],
  // Absolute on the hosted Worker (`/converter/`); relative for local `vite preview`.
  base: process.env.SLOPIFC_SITE_BASE || './',
  resolve: {
    alias: {
      '@aectooling/slopifc-wasm': resolve(wasmSrc, 'index.ts'),
    },
  },
  server: {
    fs: { allow: [here, wasmPkg, repoRoot] },
  },
  worker: { format: 'es' },
  optimizeDeps: { exclude: ['@aectooling/slopifc-wasm'] },
})
