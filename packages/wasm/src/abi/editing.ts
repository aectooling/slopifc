import { profileSync } from '../diagnostics/edit-profile.js'
import type { WasmRawApi } from './raw-api.js'
import { errorForStatus } from './raw-api.js'
import { IfcAbiError } from '../errors.js'

/** Additive lifecycle seam; mutation ABI and row-bound handling belong to M1-5. */
export function editingCall(raw: WasmRawApi, name: string, handle: number, flags = 0): void {
  const call = (raw.exports as unknown as Record<string, unknown>)[name]
  if (typeof call !== 'function') throw new IfcAbiError(`WASM module is missing export "${name}"`)
  const status = profileSync(`abi.${name}`, () => (call as (handle: number, flags: number) => number)(handle, flags))
  if (status !== 0) {
    let detail = `${name} failed with status ${status}`
    if (raw.exports.slopifc_wasm_last_error(raw.scratchPtr) === 0) {
      const view = new DataView(raw.memory.buffer)
      const ptr = view.getUint32(raw.scratchPtr, true)
      const len = view.getUint32(raw.scratchPtr + 4, true)
      if (ptr + len <= view.byteLength) detail = new TextDecoder().decode(new Uint8Array(raw.memory.buffer, ptr, len))
    }
    throw errorForStatus(status, detail)
  }
}
