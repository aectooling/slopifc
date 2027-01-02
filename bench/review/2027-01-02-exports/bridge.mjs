// Exercise the real host callback without including parsing or geometry.
// Use a fresh process per mode to keep process high-water marks separate.
import assert from 'node:assert/strict'
import { createWasmConversionBridge } from '../../../packages/wasm/dist/abi/raw-api.js'

const mode = process.argv[2]
assert.ok(mode === 'arrays' || mode === 'parts')
const memory = new WebAssembly.Memory({ initial: 1 })
const page = new Uint8Array(memory.buffer)
const bridge = createWasmConversionBridge(memory)
const chunks = 2048
const parts = mode === 'parts' ? [[], []] : undefined
const captured = bridge.capture(() => {
  for (let i = 0; i < chunks; ++i) {
    page.fill(i & 255)
    assert.equal(bridge.emit(0, 0, page.length), 0)
  }
}, parts)
const blob = new Blob(parts ? parts[0] : captured.mainChunks)
const peakKiB = process.resourceUsage().maxRSS
assert.equal(blob.size, page.length * chunks)
for (const i of [0, 1, 512, 1538, chunks - 1]) {
  const sample = new Uint8Array(await blob.slice(i * page.length, (i + 1) * page.length).arrayBuffer())
  assert.ok(sample.every(byte => byte === (i & 255)))
}
console.log(JSON.stringify({ node: process.version, mode, bytes: blob.size, peakKiB }))
