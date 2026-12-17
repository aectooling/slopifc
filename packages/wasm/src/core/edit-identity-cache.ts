/** Presentation only: no ownership links, record bodies or baseline values.
 * Publications queue exact IDs even when changes cancel out of a net diff. */
export type EditLedgerIdentity = { expressID: number; name: string; ifcClass: string; globalId: string; typeName: string }
export const editIdentityCache = new WeakMap<object, Map<number, EditLedgerIdentity>>()
export const editIdentityInvalidations = new WeakMap<object, { all: boolean; ids: Set<bigint> }>()
export function queueEditIdentityInvalidation(model: object, ids: readonly (number | bigint)[], all: boolean) {
  if (!editIdentityCache.has(model)) return
  const pending = editIdentityInvalidations.get(model) ?? { all: false, ids: new Set<bigint>() }
  pending.all ||= all
  if (pending.all) pending.ids.clear()
  else for (const id of ids) pending.ids.add(BigInt(id))
  editIdentityInvalidations.set(model, pending)
}
