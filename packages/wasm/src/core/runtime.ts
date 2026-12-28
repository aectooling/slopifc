import { compileSlopIfcModule, planMemoryLayout, readModuleMemoryInfo, validateCreateOptions } from './wasm-module.js'
import { prepareSnapshot } from '../snapshot/snapshot.js'
import { createModelSession, openModelSession } from '../snapshot/session.js'
import type { IfcClashModel } from './clash.types.js'
import type { IfcModelSession } from '../snapshot/session.types.js'
import { withClashCancellation } from './clash-options.js'
import { compareFiles } from './compare.js'
import { generateGlobalId } from './global-id.js'
import { SLOPIFC_WASM_ABI_VERSION } from '../abi/constants.js'
import { SLOPIFC_VERSION } from './version.js'
import type { CreateSlopIfcOptions, SlopIfcEngine, SlopIfcRuntime } from './runtime.types.js'

export type {
  CreateSlopIfcOptions,
  IfcSource,
  SlopIfcRuntime,
} from './runtime.types.js'

function isSessionList(models: readonly IfcClashModel[] | readonly IfcModelSession[]): models is readonly IfcModelSession[] {
  const sessions = models.length > 0 && !('renderData' in models[0]!)
  if (models.some(model => ('renderData' in model) === sessions)) throw new TypeError('clash: cannot mix sessions and render uploads')
  return sessions
}

/** Create a runtime by compiling the module exactly once. */
export async function createSlopIfc(
  callerOptions: CreateSlopIfcOptions = {},
): Promise<SlopIfcRuntime> {
  // Read once: later changes to the caller's object do not reach a later open.
  const options = { ...callerOptions }
  validateCreateOptions(options)
  const module = await compileSlopIfcModule(options)
  // Memory limits that cannot work fail here, not at the first open.
  const layout = planMemoryLayout(readModuleMemoryInfo(module), options.initialMemoryPages, options.maximumMemoryPages)
  // The engine is most of the package, and a page whose sessions run in a
  // worker never needs it on this thread: load it on first use.
  // Only direct models expose the synchronous roof query. Keep its triangle
  // walk out of the parser worker, which sends prepared geometry to the page.
  const load = async () => {
    const [{ engineFromModule }, { roofAt }] = await Promise.all([import('./engine.js'), import('./roof-at.js')])
    return engineFromModule(module, options, undefined, roofAt)
  }
  const engine: SlopIfcEngine = {
    open: async (input, options) => (await load()).open(input, options),
    createModel: async options => (await load()).createModel(options),
    convert: async (input, options) => (await load()).convert(input, options),
  }
  const createOptions = { ...options, wasmModule: module }
  const runtime: SlopIfcRuntime = {
    version: SLOPIFC_VERSION,
    abiVersion: SLOPIFC_WASM_ABI_VERSION,
    generateGlobalId,
    ...engine,
    async detectClashes(models, { alignment = 'auto', ...options } = {}) {
      const sessions = isSessionList(models)
      if (alignment !== 'auto' && (alignment !== 'local' || !sessions)) throw new RangeError('clash: invalid alignment')

      return withClashCancellation(options, async settings => {
        const { instantiateSlopIfc, runClash } = await import('./engine.js')
        const raw = await instantiateSlopIfc(module, layout)
        if (sessions) {
          const { federatedClash } = await import('./clash.js')
          return federatedClash(raw, models, settings, alignment)
        }
        return runClash(raw, models, settings)
      }, sessions)
    },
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
