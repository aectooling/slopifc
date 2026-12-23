import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'

import { instantiateSlopIfc } from '../src/core/engine.js'
import { createSlopIfc } from '../src/index.js'
import { compileSlopIfcModule, planMemoryLayout, readModuleMemoryInfo } from '../src/core/wasm-module.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const wall = readFileSync(new URL('../../../testdata/wall_with_opening.ifc', import.meta.url))
const MB = 1 << 20

/** The bare module, with `maximumPages` of linear memory. */
async function instantiate(maximumPages: number) {
  const module = await compileSlopIfcModule({ wasmBinary })
  const layout = planMemoryLayout(readModuleMemoryInfo(module), undefined, maximumPages)
  const memory = new WebAssembly.Memory({ initial: layout.initialPages, maximum: layout.maximumPages })
  const instance = await WebAssembly.instantiate(module, { env: {
    memory,
    __indirect_function_table: new WebAssembly.Table({ initial: layout.tableEntries, element: 'anyfunc' }),
    __stack_pointer: new WebAssembly.Global({ value: 'i32', mutable: true }, layout.stackPointer),
    __memory_base: new WebAssembly.Global({ value: 'i32', mutable: false }, layout.memoryBase),
    __table_base: new WebAssembly.Global({ value: 'i32', mutable: false }, 1),
    slopifc_wasm_emit: () => 1,
  } })
  const call = instance.exports as Record<string, (...args: number[]) => number>
  call.__wasm_apply_data_relocs?.()
  const out = call.slopifc_wasm_scratch_ptr!()
  const alloc = (name: string, bytes: number) => {
    const status = call[name]!(bytes, out)
    return { status, ptr: new DataView(memory.buffer).getUint32(out, true) }
  }
  return { memory, call, alloc, initialPages: layout.initialPages }
}

it('serves the model and Compare from one heap', async () => {
  const { memory, call, alloc } = await instantiate(4096)
  const first = alloc('slopifc_wasm_edit_compare_source_alloc', 8 * MB)
  expect(first.status).toBe(0)
  expect(call.slopifc_wasm_edit_compare_source_free!(first.ptr, 8 * MB)).toBe(0)
  const size = memory.buffer.byteLength
  // Memory that Compare returned holds the next model source, and back again.
  const source = alloc('slopifc_wasm_alloc', 8 * MB)
  expect(source).toEqual({ status: 0, ptr: first.ptr })
  expect(call.slopifc_wasm_free!(source.ptr, 8 * MB)).toBe(0)
  expect(alloc('slopifc_wasm_edit_compare_source_alloc', 8 * MB)).toEqual(first)
  expect(memory.buffer.byteLength).toBe(size)
})

it('uses all memory below the limit when a growth step does not fit', async () => {
  const probe = await instantiate(4096)
  // One page less than the smallest growth step on top of the initial size.
  const { memory, alloc } = await instantiate(probe.initialPages + 15)
  for (let page = 0; page < 15; page++) expect(alloc('slopifc_wasm_alloc', 65536).status).toBe(0)
  expect(memory.buffer.byteLength).toBe((probe.initialPages + 15) * 65536)
  expect(alloc('slopifc_wasm_alloc', 65536).status).toBe(-4)
})

it('gets the pages of an edited model back when it closes', async () => {
  const module = await compileSlopIfcModule({ wasmBinary })
  const raw = await instantiateSlopIfc(module, planMemoryLayout(readModuleMemoryInfo(module), undefined, undefined))
  const wallID = Number(/#(\d+)\s*=\s*IFCWALL/.exec(wall.toString('latin1'))![1])
  let settled = 0
  for (let cycle = 0; cycle < 60; cycle++) {
    const { handle } = raw.open(wall)
    raw.editBegin(handle)
    // Description is IfcText. Name is an IfcLabel limited to 255 characters.
    raw.editSetTyped(handle, wallID, 3, { kind: 'string', value: 'x'.repeat(20_000) })
    raw.editCommit(handle)
    raw.close(handle)
    if (cycle === 4) settled = raw.memory.buffer.byteLength
  }
  expect(raw.memory.buffer.byteLength).toBe(settled)
})

it('keeps the memory of a small model small', async () => {
  const model = await (await createSlopIfc({ wasmBinary })).open(wall)
  try { expect(model.getMemoryStats().wasmPagesCurrent).toBeLessThanOrEqual(48) } finally { model.close() }
})
