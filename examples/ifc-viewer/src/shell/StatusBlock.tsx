import { useState } from 'react'
import { LedgerStatus } from '../changes/Ledger'
import { EditFeedbackStatus } from '../components/EditNotices'
import LoadingCard from '../components/LoadingCard'
import { coverageNotice } from '../lib/check-health'
import { useEditFeedback } from '../lib/edit-feedback'
import { formatNumber } from '../lib/format'
import { useClashStore } from '../stores/clash-store'
import { editStore } from '../stores/edit-store'
import { openCheck, useUiStore } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'

/** Scene facts the specs and screen readers read; the block itself shows one message at a time. */
function SceneFacts() {
  const models = useViewerStore(state => state.models)
  const scene = useViewerStore(state => state.model?.sceneStatus)
  // While a clash is focused: whether its run is live, so its colours and markers show (spec 3.8).
  const clash = useClashStore(state => state.focus ? String(state.live) : undefined)
  if (!models.length) return null
  return <span data-mesh-status data-clash-live={clash} className="sr-only">
    {formatNumber(models.reduce((sum, entry) => sum + entry.model.stats.meshCount, 0))} meshes · {models.length} model{models.length === 1 ? '' : 's'} · local WASM
    {scene && <span role="status"> {scene.kind === 'updating' ? 'Updating 3D' : scene.kind === 'current' ? 'Current' : `3D shows revision ${scene.revision}`}</span>}
  </span>
}

/**
 * A quick check's result (spec 6.5, 3.8): `Re-checked · 1 new clash ▸` opens
 * the test on that row; resolved rows and a skipped check offer Review and
 * Re-run. A message, never an alert.
 */
function Recheck() {
  const chip = useClashStore(state => state.chip)
  if (!chip) return null
  const review = () => { openCheck('clash'); useClashStore.getState().review() }
  const dismiss = () => useClashStore.setState({ chip: undefined })
  const plural = chip.count === 1 ? '' : 'es'
  return <div className="status-block" data-recheck={chip.kind}>
    <span className="msg" role="status"><span className="ell">{chip.kind === 'skipped' ? 'Check skipped'
      : chip.kind === 'resolved' ? `Re-checked · ✓ ${chip.count} resolved` : 'Re-checked · '}</span>
      {chip.kind === 'new' && <button type="button" className="link" onClick={review}>{chip.count} new clash{plural} ▸</button>}</span>
    {chip.kind !== 'new' && <button type="button" className="act" onClick={review}>{chip.kind === 'skipped' ? 'Re-run' : 'Review'}</button>}
    <button type="button" className="act" aria-label="Dismiss re-check" onClick={dismiss}>×</button>
  </div>
}

/**
 * The status block (spec 6.5), in the bottom edge's right cell. The newest
 * message wins; errors stay until dismissed. Errors and warnings wrap, so the
 * reason is read in full; other messages truncate and keep their action.
 */
export default function StatusBlock() {
  const loading = useViewerStore(state => state.loading)
  const queued = useViewerStore(state => state.queuedLoads)
  const hasModels = useViewerStore(state => state.models.length > 0)
  const error = useViewerStore(state => state.error)
  const warning = useViewerStore(state => state.warning)
  const dismissError = useViewerStore(state => state.dismissError)
  const dismissWarning = useViewerStore(state => state.dismissWarning)
  const activeModelId = useViewerStore(state => state.activeModelId)
  const scene = useViewerStore(state => state.model?.sceneStatus)
  const chip = useClashStore(state => !!state.chip)
  const outlineFallback = useViewerStore(state => state.outlineFallback)
  const setDisplayMode = useViewerStore(state => state.setDisplayMode)
  const dismissOutlineFallback = useViewerStore(state => state.dismissOutlineFallback)
  const applied = useEditFeedback(state => state.applied)
  const models = useViewerStore(state => state.models)
  const reviewingGeometry = useUiStore(state => state.navTab === 'check' && state.checkRoute === 'geometry')
  const [dismissedCoverage, setDismissedCoverage] = useState<ReadonlySet<string>>(new Set())
  const coverage = coverageNotice(models, dismissedCoverage)
  const dismissCoverage = () => { if (coverage) setDismissedCoverage(current => new Set(current).add(coverage.key)) }
  const block = (() => {
    if (loading) return <LoadingCard loading={loading} centred={!hasModels} queued={queued} />
    if (error) return <div className="status-block wrap">
      <span className="msg" role="alert"><span className="err">Error</span><span className="txt">{error}</span></span>
      <button type="button" className="act" aria-label="Dismiss error" onClick={dismissError}>Dismiss</button>
    </div>
    if (warning) return <div className="status-block wrap">
      <span className="msg" role="status"><span className="txt">{warning}</span></span>
      <button type="button" className="act" aria-label="Dismiss notice" onClick={dismissWarning}>Dismiss</button>
    </div>
    // Ahead of everything but what must be dismissed: the user sees why the display changed.
    if (outlineFallback) return <div className="status-block" data-outline-fallback>
      <span className="msg" role="status"><span className="ell">Shaded: Outline missed the frame budget</span></span>
      <button type="button" className="act" onClick={() => setDisplayMode('outline')}>Use Outline</button>
      <button type="button" className="act" aria-label="Dismiss display notice" onClick={dismissOutlineFallback}>×</button>
    </div>
    if (scene?.kind === 'stale' && activeModelId) return <div className="status-block">
      <span className="msg"><span className="ell" title={scene.message ?? scene.reason.replaceAll('_', ' ')}>3D shows revision {scene.revision} · {scene.message ?? scene.reason.replaceAll('_', ' ')}</span></span>
      <button type="button" className="act" onClick={() => void editStore.getState().refreshScene(activeModelId)}>Refresh 3D</button>
    </div>
    if (chip) return <Recheck />
    // The live region below announces it; this is the visible copy.
    if (applied) return <div className="status-block" aria-hidden="true"><span className="msg"><span className="ell" title={applied}>{applied}</span></span><span className="end" /></div>
    if (coverage && !reviewingGeometry) return <div className="status-block" data-coverage>
      <span className="msg" role="status"><span className="ell">{coverage.count.toLocaleString()} element{coverage.count === 1 ? ' needs' : 's need'} checking</span></span>
      <button type="button" className="act" onClick={() => { dismissCoverage(); openCheck('geometry') }}>Review</button>
      <button type="button" className="act" aria-label="Dismiss geometry notice" onClick={dismissCoverage}>×</button>
    </div>
    return null
  })()
  return <>
    {block}
    <div className="sr-only"><SceneFacts /><LedgerStatus /><EditFeedbackStatus /></div>
  </>
}
