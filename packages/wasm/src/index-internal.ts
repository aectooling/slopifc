/**
 * Internal entry point.
 *
 * Not listed in the package `exports` map: it exists so tests and future
 * package-internal modules can reach the ABI adapter without widening the
 * public API.
 */
export * from './errors.js'
export * from './core/conversion.js'
export * from './abi/memory-views.js'
export * from './abi/constants.js'
export * from './abi/raw-api.js'
export * from './tables/render-data.js'
export * from './tables/metadata-table.js'
export * from './tables/semantic-relation-index.js'
export * from './core/prepare-options.js'
export * from './core/decode-value.js'
export * from './core/entities.js'
export * from './core/model.js'
export * from './core/model-access.js'
export * from './core/wasm-module.js'
export * from './core/engine.js'
export * from './core/runtime.js'
export * from './core/values.js'
export * from './snapshot/element-data.js'
export * from './snapshot/session.js'
