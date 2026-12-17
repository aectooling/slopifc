/** Mounted field flushers and in-flight blur commits share one action barrier. */
const fields = new Map<string, () => Promise<boolean>>()
const pending = new Set<Promise<boolean>>()
export function registerEditDraft(key: string, flush: () => Promise<boolean>) {
  fields.set(key, flush)
  return () => { if (fields.get(key) === flush) fields.delete(key) }
}
export function trackDraft(work: Promise<boolean>): Promise<boolean> {
  pending.add(work)
  void work.finally(() => pending.delete(work)).catch(() => {})
  return work
}
export async function flushEditDrafts(): Promise<boolean> {
  // Invoke every flusher before yielding: an action barrier is enqueued AFTER
  // these commits, and never enqueues work from inside the queue it drains.
  const flushing = [...fields.values()].map(flush => flush())
  return (await Promise.all([...flushing, ...pending])).every(Boolean)
}
