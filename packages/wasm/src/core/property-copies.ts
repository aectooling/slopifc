/** The caller's half of property edits and saves: what runs before a call crosses to a worker. */
import { copyArray, copyEditValue, copyText, copyBytes, type EditValueInput } from '../abi/edit-values.js'
import { IfcInvalidArgumentError, IfcInvalidStateError } from '../errors.js'
import type { IfcOwnerHistory, IfcPropertyEdit, IfcAddPropertySet } from './property-editor.js'
import { copyMutationOptions } from './named-editor.js'

/** Save tokens (pull and buffered) are `owner * 2^32 + id`: the native id is
 * per WASM instance, so two sessions can both issue id 1; the issuer tells
 * them apart. The SDK never accepts a bare id. */
export const PULL_ID_SPAN = 2 ** 32
const PULL_OWNER_LIMIT = 2 ** 21
// One counter per JavaScript realm, shared by every copy of the SDK loaded in
// it (two installed versions, or two bundles): it lives on globalThis under a
// registered symbol, not in this module. A worker is its own realm, so the
// worker runs each save under the owner its caller drew (withCallerSaveOwner).
const SAVE_OWNER_KEY = Symbol.for('slopifc.saveOwner.v1')
const saveOwners = ((globalThis as Record<symbol, { next: number } | undefined>)[SAVE_OWNER_KEY] ??= { next: 1 })
/** Set only inside withCallerSaveOwner, for the one save it runs. */
let callerOwner: number | undefined
/**
 * Internal to the SDK (the package exports map does not expose this module):
 * run one saveBuffered or beginSave under an owner drawn in the calling
 * realm. The worker uses it for the owner its session sent; no public option
 * lets a caller choose an owner, so two models never share one.
 */
export function withCallerSaveOwner<T>(owner: number, run: () => T): T {
  if (!Number.isInteger(owner) || owner < 1 || owner >= PULL_OWNER_LIMIT) throw new IfcInvalidArgumentError('A save needs the owner its caller drew.')
  const previous = callerOwner
  callerOwner = owner
  try { return run() } finally { callerOwner = previous }
}
/** A new save issuer (pull or buffered), unique in this JavaScript realm,
 * across every SDK copy loaded in it. Sessions draw one per save on the
 * calling side, so worker and local tokens never collide. */
export function allocatePullOwner(): number {
  if (!Number.isSafeInteger(saveOwners.next) || saveOwners.next < 1 || saveOwners.next >= PULL_OWNER_LIMIT) throw new IfcInvalidStateError('Too many saves in this page. Reload it to save again.')
  return saveOwners.next++
}
/** The SDK's owner for a new save: the caller realm's (worker), else a new one here. */
export function drawSaveOwner(): number {
  const issuer = callerOwner ?? allocatePullOwner()
  callerOwner = undefined
  return issuer
}
function copyOwnerHistory(owner?: IfcOwnerHistory): IfcOwnerHistory | undefined {
  if (typeof owner !== 'object' || owner === null) return owner
  return { user: owner.user, application: owner.application, timestamp: owner.timestamp }
}

export function copyPropertyEdits(requests: readonly IfcPropertyEdit<EditValueInput>[]): IfcPropertyEdit[] {
  const batch = copyArray(requests, request => ({ request, options: copyMutationOptions(request) }))
  return batch.map(({ request, options }) => {
    const { propertySet, property, products, value, createName, valueType, scope, ownerHistory } = request
    return {
      ...options, propertySet, property, products: copyArray(products), value: copyEditValue(value),
      ...(createName === undefined ? {} : { createName }),
      ...(valueType === undefined ? {} : { valueType }),
      ...(scope === undefined ? {} : { scope }),
      ...(ownerHistory === undefined ? {} : { ownerHistory: copyOwnerHistory(ownerHistory)! }),
    }
  })
}

export function copyAddPropertySet(request: IfcAddPropertySet<EditValueInput>): IfcAddPropertySet {
  const options = copyMutationOptions(request)
  const { products, name, properties, ownerHistory, randomBytes } = request
  return {
    ...options, products: copyArray(products), name: copyText(name) as string,
    properties: copyArray(properties, property => ({ name: copyText(property.name) as string, value: copyEditValue(property.value) })),
    ...(ownerHistory === undefined ? {} : { ownerHistory: copyOwnerHistory(ownerHistory)! }),
    ...(randomBytes === undefined ? {} : { randomBytes: copyBytes(randomBytes, 'randomBytes') }),
  }
}
