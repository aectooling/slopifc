import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type FormEvent } from 'react'
import { Box3, Color, Matrix4, Vector3 } from 'three'
import type { IfcGeometryAsset, IfcOccurrencePlacement } from '@aectooling/slopifc-wasm'
import { applyMaterialOverrides, importWarnings, prepareImport, readGeometryFiles, unitScales, type ImportSettings, type SourceUnit } from '../lib/byog-preview'
import { byogFrame } from '../lib/byog-placement'
import { describeEditError } from '../lib/edit-errors'
import { modalDialogOpen } from '../lib/modal'
import { editorQueue } from '../lib/edit-queue'
import { editStore, useEditStore } from '../stores/edit-store'
import { closeImport, useImportPreview, type ImportRequest } from '../stores/import-preview-store'
import './import-geometry.css'

type Frame = Awaited<ReturnType<typeof byogFrame>>
const defaults: Omit<ImportSettings, 'scale'> = { units: 'm', up: 'Z', pivot: 'origin' }
const IFC_CLASSES = [
  'IfcBuildingElementProxy', 'IfcFurniture', 'IfcSanitaryTerminal', 'IfcLightFixture',
  'IfcRoof', 'IfcStair', 'IfcFooting', 'IfcWall', 'IfcSlab', 'IfcBeam', 'IfcColumn',
  'IfcDoor', 'IfcWindow', 'IfcRailing', 'IfcRamp', 'IfcCovering', 'IfcFlowTerminal', 'IfcDistributionElement',
] as const

/** Import geometry: the inspector's content while an import is active (spec 3.5). The preview ghost is drawn by ByogOverlay. */
function ImportForm({ request }: { request: ImportRequest }) {
  const { id, model, revision, target } = request
  const [replace, setReplace] = useState(request.replace)
  const [storeyId, setStorey] = useState(model.instances.find(row => row.expressID === target)?.levelExpressID ?? model.levels[0]?.expressID)
  const [files, setFiles] = useState(request.files)
  const [source, setSource] = useState<{ files: readonly File[]; asset?: IfcGeometryAsset; error?: string }>()
  const [settings, setSettings] = useState(defaults)
  const [scaleText, setScaleText] = useState('1')
  const [colors, setColors] = useState(new Map<number, string>())
  const [frame, setFrame] = useState<{ key: object; value?: Frame; error?: string }>()
  const [name, setName] = useState('')
  const [ifcClass, setClass] = useState('IfcBuildingElementProxy')
  const [xyz, setXYZ] = useState(['0', '0', '0'])
  const [yaw, setYaw] = useState('0')
  const [allowVoided, setAllowVoided] = useState(false)
  const [pending, setPending] = useState(false), [error, setError] = useState('')
  const busy = useEditStore(state => !!state.busy)
  const currentRevision = useEditStore(state => state.documents[id]?.revision)
  const stale = currentRevision !== revision
  const input = useRef<HTMLInputElement>(null)
  const locked = useRef(false)
  useEffect(() => {
    if (request.files.length > 0) setFiles(request.files)
  }, [request.files])
  useLayoutEffect(() => {
    const previous = document.activeElement
    input.current?.focus()
    const escape = (event: KeyboardEvent) => {
      if (event.key !== 'Escape' || modalDialogOpen()) return
      event.preventDefault(); event.stopImmediatePropagation()
      if (!locked.current) closeImport()
    }
    window.addEventListener('keydown', escape, true)
    return () => {
      window.removeEventListener('keydown', escape, true)
      if (previous instanceof HTMLElement && previous.isConnected) previous.focus({ preventScroll: true })
    }
  }, [])

  useEffect(() => {
    if (!files.length) return
    let live = true
    void readGeometryFiles(files).then(asset => {
      if (!live) return
      setSettings({ ...defaults, up: asset.upAxis, units: typeof asset.sourceUnits === 'string' ? asset.sourceUnits : 'm' })
      setScaleText('1')
      setColors(new Map()); setName(asset.name || 'Imported element'); setError('')
      setSource({ files, asset })
    }, reason => { if (live) setSource({ files, error: reason instanceof Error ? reason.message : String(reason) }) })
    return () => { live = false }
  }, [files])
  const asset = source?.files === files ? source.asset : undefined
  const scale = useMemo(() => {
    const parsed = scaleText.trim() ? Number(scaleText) : NaN
    return Number.isFinite(parsed) && parsed > 0 ? parsed : undefined
  }, [scaleText])
  const basePrepared = useMemo(() => {
    if (!asset) return {}
    if (scale === undefined) return { error: 'Uniform scale must be greater than 0.' }
    try { return { asset: prepareImport(asset, { ...settings, scale }) } }
    catch (reason) { return { error: reason instanceof Error ? reason.message : String(reason) } }
  }, [asset, settings, scale])
  const prepared = useMemo((): { asset?: ReturnType<typeof prepareImport>; error?: string } => {
    if (!basePrepared.asset) return basePrepared
    return { asset: applyMaterialOverrides(basePrepared.asset, colors) }
  }, [basePrepared, colors])

  const parent = useMemo(() => replace && target !== undefined ? { productId: target } : storeyId ? { storeyId } : null, [replace, target, storeyId])
  useEffect(() => {
    if (!parent || stale) return
    const controller = new AbortController()
    void byogFrame(model, revision, parent, controller.signal).then(value => {
      if (!controller.signal.aborted) setFrame({ key: parent, value })
    }, reason => { if (!controller.signal.aborted) setFrame({ key: parent, error: describeEditError(reason) }) })
    return () => controller.abort()
  }, [parent, model, revision, stale])
  const activeFrame = frame?.key === parent ? frame?.value : undefined
  const placement = useMemo((): IfcOccurrencePlacement | undefined => {
    const values = [...xyz, yaw].map(v => v.trim() ? Number(v) : NaN)
    if (!values.every(Number.isFinite)) return
    const [x, y, z, degrees] = values, angle = degrees * Math.PI / 180
    return { position: [x, y, z], axis: [0, 0, 1], refDirection: [Math.cos(angle), Math.sin(angle), 0] }
  }, [xyz, yaw])
  const pick = useCallback((x: number, y: number) => setXYZ(values => [String(Number(x.toFixed(6))), String(Number(y.toFixed(6))), values[2]]), [])
  const workplane = useMemo(
    () => replace || !activeFrame ? undefined : { matrix: activeFrame.base, metres: activeFrame.unit.metresPerUnit, pick },
    [replace, activeFrame, pick],
  )
  useLayoutEffect(() => {
    if (!basePrepared.asset || !prepared.asset || !activeFrame || !placement || stale) return
    const { base, unit } = activeFrame
    const local = new Matrix4().makeRotationZ(Number(yaw) * Math.PI / 180)
      .setPosition(new Vector3(...placement.position).multiplyScalar(unit.metresPerUnit))
    useImportPreview.setState({ ghost: { modelId: id, asset: basePrepared.asset, colors: prepared.asset.materialsRgba, matrix: base.clone().multiply(local),
      hiddenTarget: replace ? target : undefined, workplane } })
    return () => useImportPreview.setState({ ghost: null })
  }, [id, basePrepared.asset, prepared.asset, activeFrame, placement, replace, target, yaw, stale, workplane])

  function alignCenters() {
    const candidate = useImportPreview.getState().bounds?.()
    if (!candidate || !activeFrame || !placement) return
    const old = new Box3()
    for (const row of model.instances) if (row.expressID === target) {
      old.expandByPoint(new Vector3(row.minX, row.minElevation, row.minZ))
      old.expandByPoint(new Vector3(row.maxX, row.maxElevation, row.maxZ))
    }
    if (old.isEmpty() || candidate.isEmpty()) return
    const inverse = activeFrame.base.clone().invert()
    const delta = old.getCenter(new Vector3()).applyMatrix4(inverse)
      .sub(candidate.getCenter(new Vector3()).applyMatrix4(inverse)).divideScalar(activeFrame.unit.metresPerUnit)
    setXYZ(delta.toArray().map((v, i) => String(Number((placement.position[i] + v).toFixed(6)))))
  }

  async function submit(event: FormEvent) {
    event.preventDefault()
    if (locked.current || busy || !prepared.asset || !placement || !activeFrame || stale || (!replace && (!storeyId || !name.trim())) || activeFrame.hasOpenings && !allowVoided) return
    const body = prepared.asset
    const mutation = replace && target !== undefined
      ? { productId: target, asset: body, localPlacement: placement, allowVoidedProduct: allowVoided }
      : { asset: body, placement, storeyId: storeyId!, ifcClass, name: name.trim() }
    locked.current = true; setPending(true); setError('')
    try {
      const ok = await editorQueue.enqueue(async () => {
        if (useImportPreview.getState().request !== request) return false
        // Only now, with the queue to itself, is a revision change this apply's own:
        // an Undo queued just before Place still ends the form.
        useImportPreview.setState({ pending: true })
        return editStore.getState().importGeometry(id, revision, mutation)
      })
      if (ok) {
        if (useImportPreview.getState().request === request) closeImport()
      } else setError(editStore.getState().error || 'The geometry could not be applied. Review the preview and try again.')
    } catch (reason) { setError(describeEditError(reason)) }
    finally {
      locked.current = false; setPending(false)
      if (useImportPreview.getState().request === request) useImportPreview.setState({ pending: false })
    }
  }
  const warnings = prepared.asset ? importWarnings(prepared.asset.lossReport) : []
  const issue = stale && !pending ? 'The model changed. Close and reopen this preview.' : error || (source?.files === files && source.error) || prepared.error || (frame?.key === parent && frame?.error)
  return <section aria-label="Import geometry" className="import-geometry">
    <div className="ihead"><div className="l1"><span className="lbl">Import geometry</span></div>
      <div className="l2">{replace ? `Replace #${target}` : 'Place a new element'}</div></div>
    <form onSubmit={submit}><fieldset className="authoring-form byog-fields" disabled={pending}>
      <label>Geometry file<input ref={input} className="edit-field" type="file" multiple accept=".glb,.stl,.obj,.mtl" onChange={e => { editStore.getState().dismissError(); setError(''); setFiles(Array.from(e.target.files ?? [])) }} /></label>
      <small className="edit-note">Choose GLB, STL, or OBJ with its optional MTL.</small>
      {files.length > 0 && files !== source?.files && <p className="edit-note" role="status">Reading geometry…</p>}
      <label>Action<select className="edit-field" value={replace ? 'replace' : 'place'} onChange={e => { setReplace(e.target.value === 'replace'); setAllowVoided(false); setError('') }}>
        <option value="place">Place as new element</option><option value="replace" disabled={target === undefined}>Replace selected occurrence geometry{target !== undefined && ` · #${target}`}</option>
      </select></label>
      {!replace && <>
        <label>Name<input className="edit-field" required value={name} maxLength={255} onChange={e => setName(e.target.value)} /></label>
        <div className="authoring-pair"><label>IFC class<select className="edit-field" value={ifcClass} onChange={e => setClass(e.target.value)}>
          {IFC_CLASSES.map(c => <option key={c}>{c}</option>)}
        </select></label>
        <label>Storey<select className="edit-field" required value={storeyId ?? ''} onChange={e => setStorey(Number(e.target.value))}>
          {model.levels.map(level => <option value={level.expressID} key={level.expressID}>{level.name} · #{level.expressID}</option>)}
        </select></label></div>
        {!storeyId && <p role="alert">This model needs a storey to place an element.</p>}
      </>}
      <fieldset className="byog-grid" disabled={!asset} aria-label="Source coordinates">
        <label>Source units<select className="edit-field" value={settings.units} onChange={e => setSettings({ ...settings, units: e.target.value as SourceUnit })}>{Object.keys(unitScales).map(unit => <option key={unit}>{unit}</option>)}</select></label>
        <label>Up axis<select className="edit-field" value={settings.up} onChange={e => setSettings({ ...settings, up: e.target.value as 'Y' | 'Z' })}><option>Y</option><option>Z</option></select></label>
        <label>Pivot<select className="edit-field" value={settings.pivot} onChange={e => setSettings({ ...settings, pivot: e.target.value as ImportSettings['pivot'] })}><option value="origin">Origin</option><option value="bottom-center">Bottom-center</option><option value="center">Center</option></select></label>
        <label>Uniform scale<input className="edit-field" type="number" step="any" required value={scaleText} onChange={e => setScaleText(e.target.value)} /></label>
      </fieldset>
      <fieldset className="authoring-fields"><legend>{replace ? 'Occurrence' : 'Storey'}-local position {activeFrame && `(${activeFrame.unit.symbol})`}</legend>
        {['X', 'Y', 'Z'].map((axis, i) => <label key={axis}>{axis}<input className="edit-field" type="number" step="any" required value={xyz[i]} onChange={e => setXYZ(xyz.map((v, j) => i === j ? e.target.value : v))} /></label>)}
        <label>Yaw (°)<input className="edit-field" type="number" step="any" required value={yaw} onChange={e => setYaw(e.target.value)} /></label>
      </fieldset>
      {!replace && prepared.asset && <small className="edit-note">Click the storey plane to set X and Y.</small>}
      {replace && activeFrame && prepared.asset && <button className="edit-button" type="button" onClick={alignCenters}>Align to old bounds center</button>}
      {asset?.materials?.map((m, i) => <label key={i} className="byog-swatch">
        <input type="color" value={colors.get(i) ?? '#' + new Color(m.rgba[0], m.rgba[1], m.rgba[2]).getHexString()} onChange={e => setColors(new Map(colors).set(i, e.target.value))} />{m.name || `Material ${i + 1}`}
      </label>)}
      {prepared.asset && <section aria-label="Import report" className="byog-report">
        <strong>{prepared.asset.partClosed.length} {prepared.asset.partClosed.length === 1 ? 'part' : 'parts'} · {prepared.asset.nodeGroupIndices.length} {prepared.asset.nodeGroupIndices.length === 1 ? 'instance' : 'instances'}</strong>
        <p>{prepared.asset.positions.length / 3} vertices · {prepared.asset.indices.length / 3} triangles</p>
        {warnings.length ? <><strong>Import warnings</strong><ul>{warnings.map((warning, i) => <li key={i}>{warning}</li>)}</ul></> : <span>No import losses reported</span>}
      </section>}
      {activeFrame?.hasOpenings && <label className="byog-guard"><input type="checkbox" checked={allowVoided} onChange={e => setAllowVoided(e.target.checked)} />This occurrence hosts openings. Allow replacement of its body and keep its opening relationships.</label>}
      {issue && <p className="edit-note" role="alert">{issue}</p>}
      <div className="edit-actions"><button className="edit-button" type="button" onClick={closeImport}>Cancel</button>
        <button className="edit-button solid" disabled={busy || stale || !prepared.asset || !activeFrame || !placement || (!replace && !name.trim()) || (activeFrame.hasOpenings && !allowVoided)}>{pending ? 'Applying…' : replace ? 'Replace geometry' : 'Place element'}</button>
      </div>
    </fieldset></form>
  </section>
}

/** The import form for the open import request (the store ends stale ones). */
export default function ImportGeometry() {
  const request = useImportPreview(s => s.request)
  return request ? <ImportForm request={request} /> : null
}

