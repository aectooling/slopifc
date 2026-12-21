import { useEffect, useState } from 'react'
import { LoaderCircle } from 'lucide-react'
import { formatBytes, formatNumber } from '../lib/format'
import type { IfcLoadingState } from '../types'

const PHASE: Record<IfcLoadingState['phase'], { label: string; step: string }> = {
  fetching: { label: 'Fetching the sample', step: 'Sample download' },
  initializing: { label: 'Starting the IFC engine', step: 'Step 1 of 7' },
  opening: { label: 'Indexing IFC records', step: 'Step 2 of 7' },
  structure: { label: 'Reading model structure', step: 'Step 3 of 7' },
  preparing: { label: 'Building display geometry', step: 'Step 4 of 7' },
  copying: { label: 'Packing render data', step: 'Step 5 of 7' },
  transferring: { label: 'Moving geometry to the viewer', step: 'Step 6 of 7' },
  scene: { label: 'Creating the 3D scene', step: 'Step 7 of 7' },
}

function phaseDetail(loading: IfcLoadingState) {
  switch (loading.phase) {
    case 'fetching':
      return 'Downloading the bundled IFC model'
    case 'initializing':
      return 'Preparing the WebAssembly worker'
    case 'opening':
      return loading.fileSize > 0
        ? `${formatBytes(loading.fileSize)} · parsing locally in this tab`
        : 'Parsing locally in this tab'
    case 'structure':
      return loading.entityCount === undefined
        ? 'Finding levels and grid axes'
        : `${formatNumber(loading.entityCount)} entities indexed${loading.schema ? ` · ${loading.schema}` : ''}`
    case 'preparing':
      return loading.instanceCount === undefined
        ? 'Tessellating products and subtracting openings'
        : `Streaming geometry · ${formatNumber(loading.instanceCount)} meshes`
    case 'copying':
      return 'Copying geometry and metadata out of parser memory'
    case 'transferring':
      return 'Passing owned buffers back from the worker'
    case 'scene':
      return loading.geometryCount === undefined
        ? 'Creating GPU resources'
        : `${formatNumber(loading.geometryCount)} geometries · ${formatNumber(loading.instanceCount ?? 0)} instances`
  }
}

function elapsedLabel(milliseconds: number) {
  const seconds = milliseconds / 1000
  return seconds < 10 ? `${seconds.toFixed(1)} s` : `${Math.round(seconds)} s`
}

/** The loading message of the status block (spec 6.6): centred on an empty canvas, bottom-right otherwise. */
export default function LoadingCard({
  loading,
  centred = false,
  queued = 0,
}: {
  loading: IfcLoadingState
  centred?: boolean
  queued?: number
}) {
  const [now, setNow] = useState(() => performance.now())

  useEffect(() => {
    setNow(performance.now())
    const timer = window.setInterval(() => setNow(performance.now()), 250)
    return () => window.clearInterval(timer)
  }, [loading.startedAt])

  const phase = PHASE[loading.phase]
  const progressPercent = Math.round(Math.min(Math.max(loading.progress, 0), 1) * 100)
  const elapsed = elapsedLabel(Math.max(0, now - loading.startedAt))
  const statusLabel = loading.streaming
    ? loading.phase === 'preparing' && loading.instanceCount !== undefined
      ? `Streaming · ${formatNumber(loading.instanceCount)} meshes`
      : 'Indexing metadata…'
    : phase.label

  return (
    <div className={`status-block loading${centred ? ' centred' : ''}`} title={`${loading.name} · ${phaseDetail(loading)}`}>
      <span
        className="prog"
        role="progressbar"
        aria-label="IFC loading progress"
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={progressPercent}
        aria-valuetext={`${phase.label}, ${phase.step}`}
        style={{ width: `calc(${progressPercent}% + 1px)` }}
      />
      <span className="msg" role="status">
        <LoaderCircle className="animate-spin" size={12} aria-hidden="true" />
        <span className="ell">{loading.name}</span>
        <span className="mute">{statusLabel}{queued > 0 ? ` · ${queued} queued` : ''}</span>
      </span>
      <span className="act mute" aria-label={`${phase.step}, ${elapsed}`}>{phase.step.replace('Step ', '').replace(' of ', '/')} · {elapsed}</span>
    </div>
  )
}
