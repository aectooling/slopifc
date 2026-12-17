import { describe, expect, it } from 'vitest'
import type { IdsReportV1 } from '@aectooling/slopifc-wasm/ids'
import { clashHealth, clashTestState, coverageNotice, failingElements, geometryHealth, idsHealth, topicsHealth } from './check-health'
import type { ClashEntry, ClashStatuses, ClashTest } from './clash-viewer'
import type { GeometryCoverage } from './geometry-coverage'

const test = (patch: Partial<ClashTest> = {}): ClashTest => ({ id: 't', name: 'Structure × Services', a: { model: 'A', filters: [] }, b: { model: 'B', filters: [] },
  mode: 'hard', toleranceMm: '0', clearanceMm: '25', exclusionFlags: 0, quickCheck: true, ...patch })
const statuses = (...list: ClashEntry['status'][]): ClashStatuses => ({ next: list.length + 1,
  entries: new Map(list.map((status, i) => [`k${i}`, { key: `k${i}`, status, marker: i + 1, models: ['A', 'B'], finding: {} as ClashEntry['finding'] }])) })
const facts = (patch: Partial<Parameters<typeof clashTestState>[0]> = {}) => ({ testId: 't', phase: 'ready', stale: false, statuses: {}, runs: {}, ...patch })
const revision = (id: string) => ({ A: 5, B: 0 } as Record<string, number>)[id] ?? 0

describe('check health (spec 6.6)', () => {
  it('reads a clash test as not run, running, current with its open count, or stale since a revision', () => {
    expect(clashHealth(test(), facts({ phase: 'idle' }), true, revision)).toMatchObject({ title: 'Clash · Structure × Services', detail: 'Not run', count: 0, glyph: 'out', stale: false })
    expect(clashHealth(test(), facts({ phase: 'running' }), true, revision).detail).toBe('Running…')
    const ran = facts({ statuses: { t: statuses('new', 'new', 'new', 'active', 'resolved') }, runs: { t: { current: true, revisions: { A: 5, B: 0 } } } })
    expect(clashHealth(test(), ran, true, revision)).toMatchObject({ detail: 'hard 0 mm · 3 new', count: 4, glyph: 'fail', stale: false })
    const within = test({ b: { model: 'A', filters: [] } })
    expect(clashHealth(within, facts({ statuses: { t: statuses('resolved') }, runs: { t: { current: true, revisions: {} } } }), true, revision))
      .toMatchObject({ detail: 're-checks after edits · PASS', count: 0, glyph: 'pass' })
    const outdated = facts({ testId: 'other', statuses: { t: statuses('active') }, runs: { t: { current: false, revisions: { A: 4, B: 0 } } } })
    expect(clashHealth(test(), outdated, true, revision)).toMatchObject({ detail: 'STALE · edited since revision 4', count: 1, glyph: 'stale', stale: true })
    expect(clashHealth(test(), facts({ phase: 'failed', message: 'Work budget exceeded' }), true, revision)).toMatchObject({ detail: 'ERROR · Work budget exceeded', glyph: 'fail' })
    expect(clashHealth(test(), facts(), false, revision)).toMatchObject({ detail: 'Needs another model', glyph: 'out' })
    // A run is current only at the revisions it read, whatever its flag says; a pending re-check reads as running.
    const unseen = facts({ testId: 'other', statuses: { t: statuses('new') }, runs: { t: { current: true, revisions: { A: 4, B: 0 } } } })
    expect(clashTestState(unseen, 't', revision)).toBe('stale')
    expect(clashTestState({ ...ran, checking: true }, 't', revision)).toBe('running')
    // A partial run never reads as a pass.
    const partial = (list: ClashEntry['status'][]) => facts({ statuses: { t: statuses(...list) }, runs: { t: { current: true, revisions: {}, report: { summary: { partial: true } } } } })
    expect(clashHealth(test(), partial([]), true, revision)).toMatchObject({ detail: 'PARTIAL · none found', glyph: 'out', stale: true })
    expect(clashHealth(test(), partial(['new', 'active']), true, revision)).toMatchObject({ detail: 'PARTIAL · 1 new', count: 2, glyph: 'fail' })
  })

  it('reads IDS by verdict, coverage by products to check, and topics by open count', () => {
    // Six failed facets on four elements; #3 fails both specifications and counts once.
    const failure = (expressId: number) => ({ expressId })
    const report = { stamp: { revision: '4' }, verdict: 'fail', totalFailures: 6,
      failures: [failure(1), failure(1), failure(2), failure(3), failure(3), failure(4)],
      specifications: [{ status: 'fail', failedCount: 3 }, { status: 'fail', failedCount: 2 }, { status: 'pass', failedCount: 0 }, { status: 'pass', failedCount: 0 }, { status: 'pass', failedCount: 0 }] } as unknown as IdsReportV1
    expect(failingElements(report)).toBe(4)
    // Truncated to two listed failures: no fewer than the largest specification's count.
    expect(failingElements({ ...report, failures: report.failures.slice(0, 2) })).toBe(3)
    const ids = { source: { name: 'mill-fire.ids' }, result: { report }, stale: false, busy: '', error: '' }
    expect(idsHealth({ stale: false, busy: '', error: '' })).toMatchObject({ title: 'IDS', detail: 'No IDS file' })
    expect(idsHealth(ids)).toMatchObject({ title: 'IDS · mill-fire.ids', detail: 'FAIL · 2 of 5 specifications', count: 4, glyph: 'fail' })
    expect(idsHealth({ ...ids, stale: true })).toMatchObject({ detail: 'STALE · edited since revision 4', stale: true })
    const coverage = { products: { complete: 10, partial: 2, failed: 0, unsupported: 0, attempted: 12, exported: 12 }, issues: [], truncated: false, detailOverflow: 0 } as unknown as GeometryCoverage
    expect(geometryHealth([coverage])).toMatchObject({ detail: '2 to check · 0 not shown in 3D', count: 2 })
    expect(geometryHealth([])).toMatchObject({ detail: 'All products shown in 3D', glyph: 'pass' })
    expect(topicsHealth([{ topicStatus: 'Open' }, { topicStatus: 'Closed' }, {}])).toMatchObject({ detail: '3 topics · 2 open', count: 2 })
  })

  it('shows the coverage notice once per set of models: A, then A+B, then A again stays dismissed', () => {
    const coverage = { products: { partial: 2, failed: 0, unsupported: 0 }, issues: [], truncated: false, detailOverflow: 0 } as unknown as GeometryCoverage
    const a = { id: 'a', visible: true, model: { coverage } }, b = { id: 'b', visible: true, model: { coverage } }
    const dismissed = new Set<string>()
    const notice = (...models: (typeof a)[]) => coverageNotice(models, dismissed)
    expect(notice(a)).toEqual({ key: 'a', count: 2 })
    dismissed.add(notice(a)!.key)
    expect(notice(a)).toBeUndefined()
    // Adding B is a new set: the notice comes back with both models' count.
    expect(notice(a, b)).toEqual({ key: 'a\nb', count: 4 })
    dismissed.add(notice(a, b)!.key)
    // Removing B returns to a set already dismissed: it stays away.
    expect([notice(a, b), notice(a)]).toEqual([undefined, undefined])
    // A hidden model is not part of the set.
    expect(notice(a, { ...b, visible: false })).toBeUndefined()
  })
})
