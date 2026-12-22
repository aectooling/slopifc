import { compileSlopIfcModule, engineFromModule, validateCreateOptions } from './engine.js'
import { prepareSnapshot } from '../snapshot/snapshot.js'
import { createModelSession, openModelSession } from '../snapshot/session.js'
import { compareFiles } from './compare.js'
import { SLOPIFC_WASM_ABI_VERSION } from '../abi/raw-api.js'
import { SLOPIFC_VERSION } from './version.js'
import type { CreateSlopIfcOptions, SlopIfcRuntime } from './runtime.types.js'

export type {
  CreateSlopIfcOptions,
  IfcSource,
  SlopIfcRuntime,
} from './runtime.types.js'

/** Create a runtime by compiling the module exactly once. */
export async function createSlopIfc(
  options: CreateSlopIfcOptions = {},
): Promise<SlopIfcRuntime> {
  validateCreateOptions(options)
  const module = await compileSlopIfcModule(options)
  const engine = engineFromModule(module, options)
  const createOptions = { ...options, wasmModule: module }
  const runtime: SlopIfcRuntime = {
    version: SLOPIFC_VERSION,
    abiVersion: SLOPIFC_WASM_ABI_VERSION,
    ...engine,
    prepareSnapshot(input, options = {}) {
      return prepareSnapshot(engine, input, options, createOptions)
    },
    openSession(input, options = {}) {
      return openModelSession(engine, input, options, createOptions)
    },
    createSession(bootstrap, options = {}) {
      return createModelSession(engine, bootstrap, options, createOptions)
    },
    compare(request) {
      return compareFiles((input, options) => runtime.openSession(input, options), request)
    },
  }
  return runtime
}
