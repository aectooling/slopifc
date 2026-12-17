import { useMemo } from 'react'
import { useShallow } from 'zustand/react/shallow'
import { clashHealth, geometryHealth, idsHealth, topicsHealth, type CheckHealth } from '../lib/check-health'
import { useBcfStore } from '../stores/bcf-store'
import { runnable, useClashStore } from '../stores/clash-store'
import { useEditStore } from '../stores/edit-store'
import { useIdsStore } from '../stores/ids-store'
import type { CheckRoute } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'

export type CheckEntry = { id: string; route: CheckRoute; health: CheckHealth; testId?: string; runnable: boolean }

const NO_CLASH: CheckHealth = { title: 'Clash', detail: 'Not run', count: 0, glyph: 'out', stale: false }

/** Every row of the Check list (spec 3.4) with its health; the title block's count is their sum. */
export function useChecks(): CheckEntry[] {
  const clash = useClashStore(useShallow(s => ({ tests: s.tests, testId: s.testId, phase: s.phase, message: s.message, stale: s.stale, checking: s.checking, statuses: s.statuses, runs: s.runs })))
  const models = useViewerStore(s => s.models)
  const documents = useEditStore(s => s.documents)
  const ids = useIdsStore(useShallow(s => ({ source: s.source, result: s.result, stale: s.stale, busy: s.busy, error: s.error })))
  const topics = useBcfStore(s => s.archive.topics), bcfFile = useBcfStore(s => s.fileName)
  return useMemo(() => {
    const revision = (id: string) => documents[id]?.revision ?? 0
    const coverages = models.flatMap(entry => entry.visible && entry.model.coverage ? [entry.model.coverage] : [])
    const tests: CheckEntry[] = clash.tests.length
      ? clash.tests.map(test => {
        const can = runnable(models, test)
        return { id: `clash:${test.id}`, route: 'clash', testId: test.id, runnable: can, health: clashHealth(test, clash, can, revision) }
      })
      : [{ id: 'clash', route: 'clash', runnable: true, health: NO_CLASH }]
    return [...tests,
      { id: 'ids', route: 'ids', runnable: true, health: idsHealth(ids) },
      { id: 'geometry', route: 'geometry', runnable: true, health: geometryHealth(coverages) },
      { id: 'topics', route: 'topics', runnable: true, health: topicsHealth(topics, bcfFile) }]
  }, [clash, models, documents, ids, topics, bcfFile])
}

/** The title block's Check count: the sum of the list's counts. */
export function useCheckCount() {
  return useChecks().reduce((sum, entry) => sum + entry.health.count, 0)
}
