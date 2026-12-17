import { Box3 } from 'three'
import type { IdsFailure, IdsReportV1, IdsSpecification } from '@aectooling/slopifc-wasm/ids'
import { writeBcfArchive, type BcfTopic } from '@aectooling/slopifc-wasm/bcf'
import type { LoadedIfc, ModelBounds } from '../types'
import { issueCamera } from './geometry-export'
import { modelBoundsBox } from './viewer-spatial'

/** One failed facet in words: `property 1: expected C-02, found C-01`. The list, Properties and BCF share it. */
export function failureReason(f: IdsFailure) {
  return `${f.facetKind} ${f.facetIndex + 1}: expected ${f.expected || 'a matching value'}, found ${f.actual ?? 'nothing'}`
}

export function occurrenceFailure(s: IdsSpecification) {
  if (s.applicableCount >= s.minOccurs && s.applicableCount <= s.maxOccurs) return ''
  return `Expected ${s.minOccurs}–${s.maxOccurs === 0xffffffff ? 'unbounded' : s.maxOccurs} applicable elements, found ${s.applicableCount}.`
}

export function groupFailures(report: IdsReportV1) {
  const groups = report.specifications.map((): IdsFailure[] => [])
  for (const failure of report.failures) groups[failure.specIndex].push(failure)
  return groups
}

/** One topic per failed specification. Multiple failed facets can refer to the same IFC product. */
export async function idsToBcf(report: IdsReportV1, model: Pick<LoadedIfc, 'name' | 'workspaceOffset' | 'captureIssueSnapshot'> & {
  instances: readonly (ModelBounds & { expressID: number })[]
}, signal?: AbortSignal) {
  const groups = groupFailures(report)
  const boxes = new Map<number, Box3>()
  for (const f of report.failures) {
    const id = Number(f.expressId)
    if (!boxes.has(id)) boxes.set(id, new Box3())
  }
  for (const item of model.instances) boxes.get(item.expressID)?.union(modelBoundsBox(item))
  const topics: BcfTopic[] = []
  const creationDate = new Date().toISOString()
  let snapshotCount = 0
  for (const [index, spec] of report.specifications.entries()) {
    signal?.throwIfAborted()
    const failures = groups[index]
    if (spec.status !== 'fail' && !failures.length) continue
    const bounds = new Box3()
    const guids = new Set<string>()
    for (const f of failures) {
      bounds.union(boxes.get(Number(f.expressId))!)
      if (f.globalId && /^[0-3][0-9A-Za-z_$]{21}$/.test(f.globalId)) guids.add(f.globalId)
    }
    const selection = [...guids].map(ifcGuid => ({ ifcGuid }))
    const guid = crypto.randomUUID()
    let snapshot: Uint8Array | undefined
    if (snapshotCount < 8 && model.captureIssueSnapshot && !bounds.isEmpty()) {
      const seen = new Set<string>()
      for (const f of failures) {
        if (seen.has(f.expressId) || boxes.get(Number(f.expressId))!.isEmpty()) continue
        seen.add(f.expressId)
        try { snapshot = await model.captureIssueSnapshot(bounds, f.expressId) } catch { signal?.throwIfAborted() }
        if (snapshot) { snapshotCount++; break }
      }
    }
    topics.push({
      guid: crypto.randomUUID(), topicType: 'Issue', topicStatus: 'Open', title: spec.name,
      headerFiles: [{ filename: model.name, isExternal: true }],
      creationAuthor: 'slopifc viewer', creationDate,
      description: [
        `IDS ${spec.specId} · revision ${report.stamp.revision} · ${spec.failedCount} failing elements.`,
        occurrenceFailure(spec),
        ...failures.map(f => `#${f.expressId} ${f.entityType} — ${failureReason(f)}`),
        report.truncated && 'Failure details are truncated.',
        report.stop && `Evaluation stopped: ${report.stop}.`,
      ].filter(Boolean).join('\n'),
      viewpoints: [{ guid, snapshot, visualization: {
        guid, components: { selection, visibility: { defaultVisibility: true },
          coloring: selection.length ? [{ color: 'FFFF3B30', components: selection }] : undefined },
        perspectiveCamera: bounds.isEmpty() ? undefined : { kind: 'perspective', ...issueCamera(bounds, model.workspaceOffset) },
      } }],
    })
  }
  signal?.throwIfAborted()
  return writeBcfArchive({ version: '2.1', project: { projectId: crypto.randomUUID(), name: model.name, extensionSchema: '' }, topics, extraEntries: new Map() })
}
