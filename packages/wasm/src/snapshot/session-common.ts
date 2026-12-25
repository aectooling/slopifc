/** Shared by the worker session and the in-thread session. */
import { editEntityId, copyArray, copyEditValue, type EditValueInput } from '../abi/edit-values.js'
import { toSafeNumber } from '../core/values.js'
import { IfcInvalidArgumentError, IfcError, markWasmInstanceFault, IfcAbiError } from '../errors.js'
import type { IfcAttributeEdit, IfcDeleteTarget } from './editing.types.js'
import type { IfcElementDataResolverCacheMetrics } from './element-data.js'
import type { IfcModelSessionCacheMetrics } from './session.types.js'

/** Pull-save chunk size when the caller gives none (M5 bounded delivery). */
export const DEFAULT_SAVE_CHUNK = 1 << 20
export const EMPTY_RESOLVER_METRICS: IfcElementDataResolverCacheMetrics = {
  definitionEntries: 0,
  definitionHits: 0,
  definitionMisses: 0,
  materialEntries: 0,
  materialHits: 0,
  materialMisses: 0,
  projectUnitsResolved: false,
}
export function assertExpressID(expressID: number): void {
  if (!Number.isSafeInteger(expressID) || expressID < 0) {
    throw new IfcInvalidArgumentError(
      'element Express ID must be a non-negative safe integer',
    )
  }
}
export function elementDataID(input: number | bigint): number {
  const id = editEntityId(input)
  try { return toSafeNumber(id, 'element Express ID') }
  catch (error) {
    if (error instanceof IfcError) {
      error.code = 'invalid_entity_id'
      error.expectedKind = 'positive ID within the snapshot safe-integer range'
      error.receivedKind = typeof input
    }
    throw error
  }
}
/** Every call after a trap reports it instead of a generic disposal error. */
export function sessionFaultError(fault: Error) {
  return markWasmInstanceFault(new IfcAbiError(
    `the model session was disposed because its WASM instance trapped (${fault.message})`,
    { cause: fault },
  ))
}
export function sessionMetrics(
  elementCache: ReadonlyMap<number | string, unknown>,
  elementHits: number,
  elementMisses: number,
  resolverMetrics: IfcElementDataResolverCacheMetrics,
): IfcModelSessionCacheMetrics {
  return {
    elementEntries: elementCache.size,
    elementHits,
    elementMisses,
    ...resolverMetrics,
  }
}
export function copyAttributeEdits(edits: readonly IfcAttributeEdit<EditValueInput>[]): IfcAttributeEdit[] {
  return copyArray(edits, ({ expressID, attribute, value }) => ({ expressID, attribute, value: copyEditValue(value) }))
}
export function copyDeleteTarget(target: IfcDeleteTarget): IfcDeleteTarget {
  return Array.isArray(target) ? copyArray(target) : target
}
export function cacheLimit(value: number | undefined): number {
  if (value === undefined) return Infinity
  if (!Number.isSafeInteger(value) || value < 0) {
    throw new IfcInvalidArgumentError('maxCacheEntries must be a non-negative safe integer')
  }
  return value
}
/** Optional insertion-order cap; the default keeps existing cache behavior. */
export function putCached<K, T>(cache: Map<K, T>, key: K, value: T, limit: number): void {
  if (limit === 0) return
  cache.set(key, value)
  if (cache.size > limit) cache.delete(cache.keys().next().value!)
}
