import type { IfcEditingState } from './editing.types.js'

// Internal native-publication/rebuild seam. Never accepts caller revision IDs
// or row counts, and is not exported from the package's public entry point.
const refreshers = new WeakMap<object, (rebuild: boolean) => Promise<IfcEditingState>>()
export function registerSessionRefresh(session: object, refresh: (rebuild: boolean) => Promise<IfcEditingState>): void {
  refreshers.set(session, refresh)
}
export function rebuildSessionSemantics(session: object): Promise<IfcEditingState> {
  const refresh = refreshers.get(session)
  if (!refresh) return Promise.reject(new Error('unknown session'))
  return refresh(true)
}
/** Current editing state without a rebuild: an unchanged revision publishes nothing. */
export function readSessionEditingState(session: object): Promise<IfcEditingState> {
  const refresh = refreshers.get(session)
  if (!refresh) return Promise.reject(new Error('unknown session'))
  return refresh(false)
}
