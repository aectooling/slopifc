import React from 'react'
import { renderToStaticMarkup } from 'react-dom/server'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { defaultClashTest } from '../lib/clash-viewer'
import { useClashStore } from '../stores/clash-store'
import ClashPanel from './ClashPanel'

const initial = useClashStore.getState(), sync = React.useSyncExternalStore
afterEach(() => { useClashStore.setState(initial, true); vi.restoreAllMocks() })

/** A server render reads each store's initial state; this one reads the seeded state instead. */
function render(element: React.ReactElement) {
  vi.spyOn(React, 'useSyncExternalStore').mockImplementation((subscribe, snapshot) => sync(subscribe, snapshot, snapshot))
  return renderToStaticMarkup(element)
}

describe('ClashPanel', () => {
  it('reads a partial run with nothing found as unfinished, never as a pass', () => {
    const test = defaultClashTest([], null)
    const report = { summary: { partial: true, total: 0 }, rows: [] }
    useClashStore.setState({ tests: [test], testId: test.id, phase: 'ready', stale: false, report: report as never,
      runs: { [test.id]: { report, current: true, revisions: {} } as never } })
    const html = render(<ClashPanel onBack={() => {}} onEnd={() => {}} />)
    expect(html).toContain('No clashes found before the budget ran out.')
    expect(html).not.toContain('PASS')
    // The dashed Partial notice, a status: it never reads as complete.
    expect(html).toMatch(/class="notice dash[^"]*"[^>]*role="status"[^>]*>(?:(?!<\/div>).)*<span class="lbl">Partial<\/span>/)
    expect(html).toContain('The check stopped at its budget, so it may miss clashes.')
  })
})
