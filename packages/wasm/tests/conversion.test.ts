import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'

import { createSlopIfc, IfcInvalidArgumentError } from '../src/index.js'
import { createWasmConversionBridge } from '../src/abi/raw-api.js'

const fixture = readFileSync(new URL('../../../src/slopifc/testing/geometry.ifc.txt', import.meta.url))
const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

it('keeps the two output streams independent across buffer reuse, growth and callback errors', async () => {
  const memory = new WebAssembly.Memory({ initial: 1, maximum: 2 })
  const bridge = createWasmConversionBridge(memory)
  const parts: [Blob[], Blob[]] = [[], []]
  const result = bridge.capture(() => {
    const input = new Uint8Array(memory.buffer)
    input.fill(1)
    expect(bridge.emit(0, 0, input.length)).toBe(0)
    input.fill(2)
    expect(bridge.emit(1, 0, 1)).toBe(0)
    memory.grow(1)
    new Uint8Array(memory.buffer)[0] = 3
    expect(bridge.emit(0, 0, 1)).toBe(0)
  }, parts)
  expect(result.mainChunks).toHaveLength(0)
  expect(result.sidecarChunks).toHaveLength(0)
  const main = new Uint8Array(await new Blob(parts[0]).arrayBuffer())
  expect(main.length).toBe(65537)
  expect(main.slice(0, -1).every(x => x === 1)).toBe(true)
  expect(main.at(-1)).toBe(3)
  expect(new Uint8Array(await new Blob(parts[1]).arrayBuffer())).toEqual(Uint8Array.of(2))
  expect(() => bridge.capture(() => bridge.emit(0, -1, 4), [[], []])).toThrow(/outside WASM memory/)
  expect(bridge.capture(() => bridge.emit(0, 0, 1)).mainChunks[0]).toEqual(Uint8Array.of(3))
})

it('exports the six formats and validates DXF and STEP modes before conversion', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.open(fixture)
  try {
    for (const format of ['ifc', 'json', 'glb', 'obj', 'step', 'dxf'] as const) {
      const result = await model.convert({ format })
      expect(result.output.byteLength).toBeGreaterThan(0)
      expect(result.output.blob.size).toBe(result.output.byteLength)
      expect(Boolean(result.sidecar)).toBe(format === 'obj')
      if (format === 'obj') {
        expect(await result.sidecar!.blob.text()).toContain('newmtl')
        expect(await result.output.blob.text()).toContain('# instances: 28\n')
      }
      if (format === 'glb') expect(await result.output.blob.slice(0, 4).text()).toBe('glTF')
      if (format === 'dxf') expect(await result.output.blob.text()).toContain('POLYLINE\n8\nIFCCOLUMN\n62\n')
    }
    const converted = await model.convert({
      format: 'dxf',
      dxf: { layers: 'product', colors: 'none', geometry: 'faces', units: 'm' },
      geometry: { diagnostics: 'best_effort', expressIDs: [4294967396n] },
    })
    expect(converted.stats?.exported).toBe(1)
    const dxf = await converted.output.blob.text()
    expect(dxf).toContain('3DFACE\n8\nP4294967396\n10\n1002.2\n')
    expect(dxf).not.toContain('P100\n')
    expect(dxf).not.toContain('POLYLINE')
    const single = await model.convert({ format: 'dxf', dxf: { layers: 'single', colors: 'layer', units: 'mm' } })
    expect(await single.output.blob.text()).toContain('POLYLINE\n8\n0\n66\n')
    expect((await model.convert({ format: 'step', stepMode: 'tessellated' })).stepMode).toBe('tessellated')
    expect((await model.convert({ format: 'step', stepMode: 'brep' })).stepMode).toBe('faceted-brep')
    for (const options of [
      { format: 'obj', dxf: {} }, { format: 'json', stepMode: 'auto' },
      { format: 'step', stepMode: 'unknown' }, { format: 'dxf', dxf: { colour: 'none' } },
      { format: 'dxf', dxf: { units: 'feet' } }, { format: 'dxf', dxf: null },
    ]) await expect(model.convert(options as never)).rejects.toThrow(IfcInvalidArgumentError)
  } finally { model.close() }
})
