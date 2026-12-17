import type { LoadedIfc } from '../types'
import { useEditFeedback } from './edit-feedback'

export type FieldDraft = { generation: number; text: string; phase: 'draft' | 'queued' | 'failed'; error: string; oom: boolean; paused?: boolean; scope?: { all: boolean }; products?: readonly number[]; label?: string; reviewRequested?: boolean
  /** Enter was pressed before the field existed (the first edit intent): apply when it mounts. */
  apply?: boolean }
let generation = 0
export const newFieldDraft = (text: string): FieldDraft => ({ generation: ++generation, text, phase: 'draft', error: '', oom: false })
const drafts = new WeakMap<LoadedIfc, ReadonlyMap<string, FieldDraft>>()
const empty: ReadonlyMap<string, FieldDraft> = new Map()
const listeners = new Set<() => void>()
export const subscribeDrafts = (listener: () => void) => { listeners.add(listener); return () => { listeners.delete(listener) } }
export const getFieldDrafts = (model?: LoadedIfc) => model ? drafts.get(model) ?? empty : empty
export function keepFieldDraft(model: LoadedIfc, key: string, draft?: FieldDraft) {
  const next = new Map(getFieldDrafts(model))
  if (draft) next.set(key, draft)
  else next.delete(key)
  drafts.set(model, next)
  if (!next.size) useEditFeedback.setState({ blocked: false })
  for (const listener of listeners) listener()
}
/** A completion only owns the generation it submitted, across unmount/remount. */
export function finishFieldDraft(model: LoadedIfc, key: string, owner: number, result?: FieldDraft) {
  if (getFieldDrafts(model).get(key)?.generation !== owner) return false
  keepFieldDraft(model, key, result)
  return true
}
export function clearDraftScopes(model: LoadedIfc) {
  for (const [key, draft] of getFieldDrafts(model)) if (draft.scope) keepFieldDraft(model, key, { ...draft, scope: undefined })
}
/** The first-edit-intent hand-off still capturing keys for a field not yet
 * mounted. The field ends it when it mounts and takes the draft. */
let handoff: { model: LoadedIfc; key: string; stop: () => void } | undefined
export function beginHandoff(model: LoadedIfc, key: string, stop: () => void) {
  handoff?.stop()
  handoff = { model, key, stop }
}
export function endHandoff(model?: LoadedIfc, key?: string) {
  if (!handoff || model && (handoff.model !== model || handoff.key !== key)) return
  const { stop } = handoff
  handoff = undefined
  stop()
}
const jobs = new WeakMap<LoadedIfc, Map<number, Promise<boolean>>>()
export function getDraftJob(model: LoadedIfc, owner: number) { return jobs.get(model)?.get(owner) }
export function trackDraftJob(model: LoadedIfc, owner: number, job: Promise<boolean>) {
  const pending = jobs.get(model) ?? new Map<number, Promise<boolean>>()
  jobs.set(model, pending); pending.set(owner, job)
  void job.finally(() => pending.delete(owner)).catch(() => {})
  return job
}
