import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { useShallow } from 'zustand/react/shallow'
import type { PlanPoint } from '@aectooling/slopifc-wasm/plan'
import { downloadBlob } from '../lib/geometry-export'
import { planScene, preparePlanExport, type PlanOptions, type PlanOutput, type PlanReply, type PlanRequest } from '../lib/plan-export'
import { clipShown, useViewerStore } from '../stores/viewer-store'
import type { ViewerModel } from '../types'
import './plan-cut.css'

const sourceDirections = new WeakMap<Blob, PlanPoint>()

function usePlanPreview(scene: ReturnType<typeof planScene> | null, blob: Blob | undefined, options: PlanOptions | null) {
  const worker = useRef<Worker | null>(null)
  const local = useRef<ReturnType<typeof preparePlanExport> | null>(null)
  const serial = useRef(0)
  const [failure, setFailure] = useState('')
  const [preview, setPreview] = useState<{ scene: typeof scene; options: PlanOptions; url: string; result: PlanOutput } | null>(null)
  useEffect(() => {
    setFailure('')
    if (!scene) return
    const source = { blob, wasmUrl: new URL(import.meta.env.BASE_URL + 'slopifc.wasm', window.location.href).href,
      trueNorth: blob && sourceDirections.get(blob) }
    let active: Worker | null = null
    try {
      if (typeof Worker === 'undefined') {
        local.current = preparePlanExport(scene, source)
        void local.current.catch(() => {})
      } else {
        active = new Worker(new URL('../lib/plan-export.worker.ts', import.meta.url), { type: 'module' })
        worker.current = active
        active.onerror = event => setFailure(event.message || 'The plan worker stopped.')
        active.onmessageerror = () => setFailure('Could not read the plan worker response.')
        active.postMessage({ scene, source } satisfies PlanRequest)
      }
    } catch (error) {
      setFailure(String(error))
    }
    return () => { active?.terminate(); worker.current = null; local.current = null }
  }, [scene, blob])
  useEffect(() => {
    setPreview(null)
    if (!scene || !options) return
    const id = ++serial.current
    const active = worker.current
    let cancelled = false
    let url: string | undefined
    const receive = (reply: PlanReply) => {
      if (cancelled || reply.id !== id) return
      if ('error' in reply) { setFailure(reply.error); return }
      if (blob && reply.result.trueNorthResolved) sourceDirections.set(blob, reply.result.trueNorth)
      url = URL.createObjectURL(reply.result.svg)
      setFailure('')
      setPreview({ scene, options, url, result: reply.result })
    }
    if (active) active.onmessage = ({ data }: MessageEvent<PlanReply>) => receive(data)
    const timer = window.setTimeout(async () => {
      try {
        if (active) active.postMessage({ id, options } satisfies PlanRequest)
        else if (local.current) receive({ id, result: (await local.current)(options) })
      } catch (error) { receive({ id, error: String(error) }) }
    }, 100)
    return () => {
      cancelled = true
      clearTimeout(timer)
      if (active) active.onmessage = null
      if (url) URL.revokeObjectURL(url)
    }
  }, [scene, options, blob])
  return { failure, preview: preview?.scene === scene && preview.options === options ? preview : null }
}

export default function PlanCutDialog({ entry, onClose }: { entry: ViewerModel; onClose: () => void }) {
  const ref = useRef<HTMLDialogElement>(null)
  useLayoutEffect(() => {
    const dialog = ref.current!
    dialog.showModal()
    return () => dialog.close()
  }, [])
  const { geometryMode, showOpenings, showGridAxes, crop } = useViewerStore(useShallow(s => ({
    geometryMode: s.geometryMode, showOpenings: s.showOpenings, showGridAxes: s.showGridAxes,
    crop: clipShown(s) ? s.cropBounds : null,
  })))
  const { scene, sceneError } = useMemo(() => {
    try {
      return { scene: planScene(entry, geometryMode, showOpenings, crop), sceneError: null as string | null }
    } catch (error) {
      return { scene: null, sceneError: error instanceof Error ? error.message : String(error) }
    }
  }, [entry, geometryMode, showOpenings, crop])
  const levels = (scene?.levels ?? []).filter(level => level.elevation != null)
  const [storey, setStorey] = useState(String(levels[0]?.expressID ?? 'absolute'))
  const [offset, setOffset] = useState('1.2')
  const [elevation, setElevation] = useState(String((levels[0]?.elevation ?? 0) + 1.2))
  const [scale, setScale] = useState(100)
  const [units, setUnits] = useState<'engineering_m' | 'paper_mm'>('engineering_m')
  const [includeGrids, setGrids] = useState(showGridAxes)
  const [includeOpenings, setOpenings] = useState(true)
  const [includeBelowCut, setBelow] = useState(false)
  const [includeHatches, setHatches] = useState(true)
  const absolute = !levels.some(level => String(level.expressID) === storey)
  const value = absolute ? elevation : offset
  const options = useMemo<PlanOptions | null>(() => {
    if (!scene || !value.trim() || !Number.isFinite(Number(value)) || !Number.isFinite(scale) || scale <= 0) return null
    // Below-cut context extends down to the nearest storey at/below an absolute cut.
    const lower = scene.levels.reduce<(typeof scene.levels)[number] | undefined>((best, level) =>
      level.elevation != null && level.elevation <= Number(value) && level.elevation > (best?.elevation ?? -Infinity) ? level : best, undefined)
    const plane = absolute ? { absoluteElevationMetres: Number(value), storeyId: lower?.expressID }
      : { storeyId: Number(storey), cutOffsetMetres: Number(value) }
    return { cut: { ...plane, includeGrids, includeOpenings, includeBelowCut }, scale, dxf: { units, includeHatches } }
  }, [absolute, scene, storey, value, includeGrids, includeOpenings, includeBelowCut, scale, units, includeHatches])
  const { preview, failure } = usePlanPreview(scene, entry.model.receiptSource, options)
  const save = (extension: 'svg' | 'dxf') => {
    if (preview) downloadBlob(`${entry.model.name.replace(/\.ifc$/i, '')}-plan.${extension}`, preview.result[extension])
  }
  const statusMessage = sceneError
    ?? (!options ? 'Enter a finite elevation or offset.' : failure || (preview
      ? `${preview.result.elements} elements · ${preview.result.contours} contours · Elevation ${preview.result.elevation} m` : 'Preparing plan…'))
  return createPortal(<dialog ref={ref} aria-label="2D plan cut" aria-modal="true" className="plan-cut"
    onKeyDown={e => e.stopPropagation()} onCancel={e => { e.preventDefault(); onClose() }}>
    <header><h2>2D plan cut</h2><button onClick={onClose} aria-label="Close 2D plan cut">Close</button></header>
    <div className="plan-cut-body">
      <div className="plan-cut-settings">
        <div><label htmlFor="plan-storey">Storey</label><select id="plan-storey" value={absolute ? 'absolute' : storey} onChange={e => setStorey(e.target.value)}>
          {levels.map(level => <option key={level.expressID} value={level.expressID}>{level.name} ({level.elevation} m)</option>)}
          <option value="absolute">Absolute elevation</option>
        </select></div>
        <label>{absolute ? 'Absolute elevation (m)' : 'Cut offset (m)'}
          <input type="number" step="any" value={value} onChange={e => (absolute ? setElevation : setOffset)(e.target.value)} />
        </label>
        <div><label htmlFor="plan-scale">Drawing scale</label><select id="plan-scale" value={scale} onChange={e => setScale(Number(e.target.value))}>
          {[50, 100, 200, 500].map(n => <option key={n} value={n}>1:{n}</option>)}
        </select></div>
        <div><label htmlFor="plan-units">DXF units</label><select id="plan-units" value={units} onChange={e => setUnits(e.target.value === 'paper_mm' ? 'paper_mm' : 'engineering_m')}>
          <option value="engineering_m">Engineering metres</option><option value="paper_mm">Paper millimetres</option>
        </select></div>
        <fieldset><legend>Include</legend>
          <label><input type="checkbox" checked={includeGrids} onChange={e => setGrids(e.target.checked)} />Grids</label>
          <label><input type="checkbox" checked={includeOpenings} onChange={e => setOpenings(e.target.checked)} />Openings</label>
          <label><input type="checkbox" checked={includeBelowCut} onChange={e => setBelow(e.target.checked)} />Below-cut geometry</label>
          <label><input type="checkbox" checked={includeHatches} onChange={e => setHatches(e.target.checked)} />DXF hatches</label>
        </fieldset>
      </div>
      <div className="plan-cut-sheet">{preview && <img src={preview.url} alt="Scaled 2D plan preview" />}</div>
    </div>
    <footer>
      <p role="status">{statusMessage}</p>
      <button disabled={!preview} onClick={() => save('svg')}>Download .svg</button>
      <button disabled={!preview} onClick={() => save('dxf')}>Download .dxf</button>
    </footer>
  </dialog>, document.body)
}
