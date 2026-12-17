import { useEffect, useId, useLayoutEffect, useRef, useState, type RefObject } from 'react'
import EditDialog from './EditDialog'
import { useEditStore } from '../stores/edit-store'
import { exportStore, useExportStore, type ExportDestination } from '../stores/export-store'
import { viewerStore } from '../stores/viewer-store'
import { openInspector } from '../stores/ui-store'
import { formatBytes } from '../lib/format'
import { choiceLabel, deliveryLabel, editedName, exportChoice, exportGate, ifcName, receiptJson, receiptText, savePicker, stampProblem, summarizeDelta, validationLine, type ExportCheck, type ExportGate, type ExportReceipt, type PreviewList } from '../lib/export-flow'
import './export-dialog.css'

const now = () => new Date().toISOString().replace(/\.\d+Z$/, 'Z')

export default function ExportDialog() {
  const modelId = useExportStore(state => state.modelId)
  const doc = useEditStore(state => modelId ? state.documents[modelId] : undefined)
  if (!modelId || !doc) return null
  return <ExportDialogBody key={modelId} modelId={modelId} />
}

function ExportDialogBody({ modelId }: { modelId: string }) {
  const doc = useEditStore(state => state.documents[modelId])
  const busy = useEditStore(state => state.busy)
  const { phase, check, progress, step, stampApplied, error, receipts, held } = useExportStore(state => state)
  const receipt = receipts[modelId], heldDelivery = held[modelId]
  const original = doc.model.name.replace(/\.ifc$/i, '') + '.ifc'
  const [name, setName] = useState(editedName(doc.model.name))
  const canPick = !!savePicker()
  const [destination, setDestination] = useState<ExportDestination>(canPick ? 'file' : 'download')
  const [stamp, setStamp] = useState(() => ({ timestamp: now(), authors: '', originatingSystem: 'slopifc viewer' }))
  // Until edited, the timestamp is taken at confirm, not when the dialog opened (N3).
  const [timestampEdited, setTimestampEdited] = useState(false)
  const [stampOnExport, setStampOnExport] = useState(false)
  const anchor = useRef<HTMLParagraphElement>(null)
  const [acknowledged, setAcknowledged] = useState(false)
  const status = useRef<HTMLHeadingElement>(null)
  const ids = useId()
  const revision = doc.revision
  const gate = exportGate(check, revision)
  const choice = exportChoice(gate)
  useEffect(() => { void exportStore.getState().runCheck() }, [])
  useEffect(() => { setAcknowledged(false) }, [check, revision])
  useEffect(() => { if (phase === 'receipt') status.current?.focus({ preventScroll: true }) }, [phase])
  // Controls unmount as the export moves on (Cancel export, the held-download
  // and check buttons). Never let focus fall to <body>: keep it in the dialog.
  useLayoutEffect(() => {
    const active = document.activeElement
    if (!active || active === document.body || !active.closest('dialog')) anchor.current?.focus({ preventScroll: true })
  })
  const close = () => { if (phase === 'saving') exportStore.getState().cancel(); else void exportStore.getState().close() }
  const jump = (id: number) => {
    void exportStore.getState().close()
    openInspector()
    viewerStore.getState().selectAndFocus({ modelId, expressID: id })
  }
  const exportReport = () => {
    if (check?.state !== 'ready') return
    download(JSON.stringify({ format: 'slopifc-export-preflight-v1', revision: check.revision, checkedAt: check.checkedAt, ...check.result }, (_, value) => typeof value === 'bigint' ? String(value) : value, 2), `${name}.preflight.json`)
  }
  const authors = stamp.authors.split(/[;,]/).map(author => author.trim()).filter(Boolean)
  const staged = { timestamp: timestampEdited ? stamp.timestamp.trim() : now(), authors, originatingSystem: stamp.originatingSystem.trim() }
  // Checked before the picker opens (N6), with the core's own rules.
  const stampIssue = stampOnExport && !stampApplied ? stampProblem(staged) : undefined
  // Staged only: Export applies it once confirmed, as its own undo entry.
  const start = () => { if (choice) void exportStore.getState().start({ name: ifcName(name), destination, choice, ...(stampOnExport && !stampApplied ? { headerStamp: { ...staged, timestamp: timestampEdited ? staged.timestamp : now() } } : {}) }) }
  const blocked = !choice || !ifcName(name).replace(/\.ifc$/i, '') || (gate.kind === 'incomplete' || gate.kind === 'failed') && !acknowledged || !!busy || !!heldDelivery || !!stampIssue
  const stepText = step === 'stamping' ? 'Stamping the file header…' : step === 'checking' ? 'Checking the stamped revision…' : step === 'verifying' ? 'Checking the written file…' : step === 'acknowledging' ? 'Marking as saved…' : progress ? <>Writing {formatBytes(progress.delivered)}{progress.total ? ` of ${formatBytes(progress.total)}` : ''}</> : 'Opening the destination…'
  return <EditDialog title="Export IFC" onClose={close} cancelWhileBusy>
    <div className="export-dialog" data-phase={phase}>
      <p className="export-meta" ref={anchor} tabIndex={-1}><strong>{doc.model.name}</strong><span>Revision {revision}</span></p>
      {phase === 'receipt' && receipt ? <ReceiptView receipt={receipt} check={check} heldState={heldDelivery?.state} statusRef={status} onClose={() => void exportStore.getState().close()} /> : phase === 'saving' ? <section className="export-progress" aria-label="Writing IFC">
        <strong role="status" aria-live="polite">{stepText}</strong>
        <progress max={progress?.total || 1} value={progress?.delivered ?? 0} aria-label="Export progress" />
        <p className="edit-note">Saved only once the file closes and reads back the same bytes. If it cannot be read back, it stays unsaved until you mark it as saved.</p>
        {/* Offered until the acknowledgement, which cannot be withdrawn (N1). */}
        {step !== 'acknowledging' && <div className="edit-actions"><button className="edit-button" autoFocus onClick={() => exportStore.getState().cancel()}>Cancel export</button></div>}
      </section> : <>
        {receipt && heldDelivery && <HeldNotice receipt={receipt} modelId={modelId} />}
        {receipt && !heldDelivery && <p className="export-last" role="status">Last export: {deliveryLabel[receipt.state]} · {receipt.name} · revision {receipt.revision}</p>}
        <fieldset className="export-fieldset">
          <legend>File</legend>
          <div className="export-choices" role="radiogroup" aria-label="File name">
            <label><input type="radio" name={`${ids}-name`} checked={name === editedName(doc.model.name)} onChange={() => setName(editedName(doc.model.name))} />Edited copy</label>
            <label><input type="radio" name={`${ids}-name`} checked={name === original} onChange={() => setName(original)} />Original name</label>
          </div>
          <label className="export-field"><span>Name</span><input value={name} onChange={event => setName(event.target.value)} spellCheck={false} /></label>
          <div className="export-choices" role="radiogroup" aria-label="Destination">
            <label><input type="radio" name={`${ids}-dest`} checked={destination === 'file'} disabled={!canPick} onChange={() => setDestination('file')} />Save to file…</label>
            <label><input type="radio" name={`${ids}-dest`} checked={destination === 'download'} onChange={() => setDestination('download')} />Browser download</label>
          </div>
          <p className="edit-note">{destination === 'file' ? 'Writes through the save picker. Saved once the file closes and reads back the same bytes; if it cannot be read back, you decide.' : canPick ? 'The browser receives the file. Mark it as saved once you have it.' : 'This browser has no save picker. The browser receives the file; mark it as saved once you have it.'}</p>
        </fieldset>
        <details className="export-fieldset export-header">
          <summary>Header (FILE_NAME), optional</summary>
          <label className="export-field"><span>Timestamp</span><input value={stamp.timestamp} onChange={event => { setTimestampEdited(true); setStamp({ ...stamp, timestamp: event.target.value }) }} spellCheck={false} /></label>
          <label className="export-field"><span>Authors</span><input value={stamp.authors} placeholder="Separate with commas" onChange={event => setStamp({ ...stamp, authors: event.target.value })} /></label>
          <label className="export-field"><span>Originating system</span><input value={stamp.originatingSystem} onChange={event => setStamp({ ...stamp, originatingSystem: event.target.value })} /></label>
          <p className="edit-note">Applied when you confirm export, as its own undo entry. Cancel or Close leaves the model unchanged. Once applied, it stays even if that export is cancelled; Undo removes it.</p>
          {stampApplied ? <p className="edit-note">Already applied to this model as an undo entry. The next export uses it as it is.</p>
            : <label className="export-confirm"><input type="checkbox" checked={stampOnExport} onChange={event => setStampOnExport(event.target.checked)} /><span>Stamp FILE_NAME on export</span></label>}
          {stampIssue && <p className="edit-note export-stamp-issue" role="alert">{stampIssue}</p>}
        </details>
        <CheckView check={check} gate={gate} revision={revision} onJump={jump} onReport={exportReport} />
        {(gate.kind === 'incomplete' || gate.kind === 'failed') && <label className="export-confirm">
          <input type="checkbox" checked={acknowledged} onChange={event => setAcknowledged(event.target.checked)} />
          <span>Export without a complete check.{gate.kind === 'incomplete' && gate.provenNewErrors > 0 ? ` ${gate.provenNewErrors} new error${gate.provenNewErrors === 1 ? ' is' : 's are'} already proven.` : ''} The receipt records this choice.</span>
        </label>}
        {error && <p className="export-message" role="alert" tabIndex={-1}>{error}</p>}
        <div className="edit-actions export-actions">
          <button className="edit-button" onClick={close}>Cancel</button>
          <button className="edit-button solid" data-export-action="export" disabled={blocked} onClick={start}>{choice ? choiceLabel[choice] : 'Export IFC'}</button>
        </div>
      </>}
    </div>
  </EditDialog>
}

function counts(label: string, value: number, proven: boolean) { return <div><dt>{label}</dt><dd title={proven ? undefined : 'Not proven: that side of the check did not finish.'}>{proven ? value.toLocaleString() : '—'}</dd></div> }

function Previews({ title, list, onJump, open }: { title: string; list: PreviewList; onJump: (id: number) => void; open?: boolean }) {
  if (!list.occurrences && !list.rows.length) return null
  const body = <>
    <ul className="export-rows">{list.rows.map(row => <li key={row.key}>
      {row.id !== undefined ? <button className="receipt-jump" onClick={() => onJump(row.id!)}>{row.target}</button> : <span className="export-target">{row.target}</span>}
      <span className={row.truncated ? 'export-text truncated' : 'export-text'} title={row.truncated ? 'Truncated. Export the report for the full message.' : undefined}>{row.kind === 'coverage' ? 'Unchecked: ' : ''}{row.text}</span>
      {row.count > 1 && <small>×{row.count}</small>}
    </li>)}</ul>
    {list.truncated && <p className="edit-note">Showing {list.shown.toLocaleString()} {list.shown === 1 ? 'row' : 'rows'} of {list.occurrences.toLocaleString()}. Export the report for every row.</p>}
  </>
  return open ? <section className="export-preview" aria-label={title}><h5>{title} ({list.occurrences.toLocaleString()})</h5>{body}</section>
    : <details className="export-preview"><summary>{title} ({list.occurrences.toLocaleString()})</summary>{body}</details>
}

function CheckView({ check, gate, revision, onJump, onReport }: { check?: ExportCheck; gate: ExportGate; revision: number; onJump: (id: number) => void; onReport: () => void }) {
  const store = exportStore.getState()
  const ready = check?.state === 'ready' && check.revision === revision ? check : undefined
  const summary = ready ? summarizeDelta(ready.result) : undefined
  const heading = gate.kind === 'pending' ? `Checking revision ${revision}…`
    : gate.kind === 'stale' ? `Check is for revision ${gate.checked}; the model is at revision ${gate.current}`
    : gate.kind === 'failed' ? 'Check did not finish'
    : gate.kind === 'skipped' ? `Check skipped for revision ${revision}`
    : gate.kind === 'clear' ? 'No new errors'
    : gate.kind === 'issues' ? `${gate.newErrors.toLocaleString()} new error${gate.newErrors === 1 ? '' : 's'}`
    : 'Incomplete check'
  return <section className={`export-check ${gate.kind}`} aria-label="Validation before export">
    <h5>Validation · revision {check?.revision ?? revision}</h5>
    <strong className="export-status" role="status" aria-live="polite" aria-atomic="true">{heading}</strong>
    {gate.kind === 'pending' && <div className="edit-actions"><button className="edit-button" onClick={() => store.skipCheck()}>Skip check</button></div>}
    {gate.kind === 'stale' && <div className="edit-actions"><button className="edit-button solid" onClick={() => void store.runCheck()}>Check again</button><button className="edit-button" onClick={() => store.skipCheck()}>Skip check for revision {gate.current}</button></div>}
    {gate.kind === 'failed' && <><p className="export-reason">{gate.reason}</p><div className="edit-actions"><button className="edit-button" onClick={() => void store.runCheck()}>Check again</button></div></>}
    {gate.kind === 'skipped' && <div className="edit-actions"><button className="edit-button" onClick={() => void store.runCheck()}>Check now</button></div>}
    {summary && <>
      <dl className="export-counts">{counts('New errors', summary.newErrors, summary.newProven)}{counts('Resolved', summary.resolvedErrors, summary.resolvedProven)}{counts('New unchecked', summary.newCoverage, summary.newProven)}{counts('Now checked', summary.resolvedCoverage, summary.resolvedProven)}</dl>
      {summary.reasons.length > 0 && <ul className="export-reasons">{summary.reasons.map(reason => <li key={reason}>{reason}</li>)}</ul>}
      <Previews title={gate.kind === 'incomplete' ? 'Proven new findings' : 'New findings'} list={summary.newRows} onJump={onJump} open />
      <Previews title="Resolved findings" list={summary.resolvedRows} onJump={onJump} />
      <p className="edit-note">{summary.baselineErrors ? `The opened file already had ${summary.baselineErrors.toLocaleString()} error${summary.baselineErrors === 1 ? '' : 's'}; they do not block export. ` : ''}{summary.coverageComplete ? '' : 'Some rules are not covered for this schema. '}{summary.omissions.length ? `Rules not run: ${summary.omissions.join(', ')}.` : ''} Not IFC certification.</p>
      <div className="edit-actions"><button className="edit-button" onClick={onReport}>Export report JSON</button><button className="edit-button" onClick={() => void store.runCheck()}>Check again</button></div>
    </>}
  </section>
}

function HeldNotice({ receipt, modelId }: { receipt: ExportReceipt; modelId: string }) {
  return <section className="export-held" aria-label="Previous export">
    <strong>{deliveryLabel[receipt.state]}: {receipt.name}</strong>
    <p>Revision {receipt.revision}. {receipt.state === 'uncertain' ? 'It is not yet known whether this export was marked as saved. Check again before exporting.' : receipt.state === 'unverified' ? 'It could not be read back to check it. Mark it as saved if you trust the file, or leave this revision unsaved.' : 'Mark it as saved once you have the file, or leave this revision unsaved.'}</p>
    {/* Never a final choice while the outcome is unknown: it may already be saved. */}
    <div className="edit-actions">{receipt.state === 'uncertain'
      ? <button className="edit-button solid" onClick={() => void exportStore.getState().markSaved(modelId, { checkOnly: true })}>Check again</button>
      : <><button className="edit-button solid" onClick={() => void exportStore.getState().markSaved(modelId)}>{receipt.state === 'unacknowledged' ? 'Retry acknowledgement' : 'Mark as saved'}</button><button className="edit-button" onClick={() => void exportStore.getState().releaseHeld(modelId)}>Leave unsaved</button></>}</div>
  </section>
}

function ReceiptView({ receipt, check, heldState, statusRef, onClose }: { receipt: ExportReceipt; check?: ExportCheck; heldState?: string; statusRef: RefObject<HTMLHeadingElement | null>; onClose: () => void }) {
  const [message, setMessage] = useState('')
  const modelId = exportStore.getState().modelId!
  return <section className={`export-receipt ${receipt.state}`} aria-label="Export receipt">
    <h4 ref={statusRef} tabIndex={-1} role="status" aria-live="polite">{deliveryLabel[receipt.state]}</h4>
    <dl className="export-facts">
      <div><dt>File</dt><dd className="receipt-name">{receipt.name}</dd></div>
      <div><dt>Destination</dt><dd>{receipt.destination === 'file' ? 'Chosen file' : 'Browser download'}</dd></div>
      <div><dt>Revision</dt><dd>{receipt.revision}</dd></div>
      <div><dt>Bytes</dt><dd>{receipt.delivered.toLocaleString()}{receipt.delivered !== receipt.byteLength ? ` of ${receipt.byteLength.toLocaleString()}` : ''} ({formatBytes(receipt.byteLength)})</dd></div>
      <div><dt>SHA-256</dt><dd className="receipt-digest"><span>{receipt.sha256 ?? 'Not computed'}</span></dd></div>
      <div><dt>Validation</dt><dd>{validationLine(receipt.validation)}</dd></div>
      {receipt.headerStamp && <div><dt>Header</dt><dd>{receipt.headerStamp.timestamp} · {receipt.headerStamp.authors.join(', ') || 'no authors'} · {receipt.headerStamp.originatingSystem}</dd></div>}
      {receipt.readBack && <div><dt>Read-back</dt><dd>{receipt.readBack.detail}</dd></div>}
      <div><dt>Time</dt><dd><time dateTime={receipt.time}>{new Date(receipt.time).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' })}</time></dd></div>
    </dl>
    {receipt.reason && <p className="export-reason">{receipt.reason}</p>}
    {receipt.state === 'saved' && <p className="edit-note">{receipt.confirmedByUser ? receipt.destination === 'download' ? 'Marked as saved after you confirmed the download.' : 'Marked as saved after you confirmed the written file.' : receipt.readBack?.state === 'matched' ? 'The file closed and read back the same bytes, then the save was acknowledged.' : 'The file closed, then the save was acknowledged.'} Later edits start a new unsaved revision.</p>}
    {receipt.state === 'download-requested' && <p className="edit-note">The browser received the file. This revision stays unsaved until you mark it as saved.</p>}
    {receipt.state === 'superseded' && <p className="edit-note">The model changed during export. The newer revision stays unsaved.</p>}
    {receipt.state === 'cancelled' && <p className="edit-note">Nothing was marked as saved.</p>}
    {receipt.state === 'left-unsaved' && <p className="edit-note">{receipt.destination === 'download' ? 'The browser has the file' : 'The file was written'}, but this revision stays unsaved.</p>}
    <div className="edit-actions export-actions">
      {(heldState === 'download-requested' || heldState === 'unverified') && <><button className="edit-button solid" onClick={() => void exportStore.getState().markSaved(modelId)}>Mark as saved</button><button className="edit-button" onClick={() => void exportStore.getState().releaseHeld(modelId)}>Leave unsaved</button></>}
      {heldState === 'unacknowledged' && <><button className="edit-button solid" onClick={() => void exportStore.getState().markSaved(modelId)}>Retry acknowledgement</button><button className="edit-button" onClick={() => void exportStore.getState().releaseHeld(modelId)}>Leave unsaved</button></>}
      {heldState === 'uncertain' && <button className="edit-button solid" onClick={() => void exportStore.getState().markSaved(modelId, { checkOnly: true })}>Check again</button>}
      <button className="edit-button" onClick={() => { void navigator.clipboard.writeText(receiptText(receipt)).then(() => setMessage('Receipt copied.'), () => setMessage('Clipboard unavailable. Export JSON to keep the receipt.')) }}>Copy summary</button>
      <button className="edit-button" onClick={() => download(receiptJson(receipt, check), `${receipt.name}.export-receipt.json`)}>Export JSON</button>
      <button className="edit-button" onClick={onClose}>Close</button>
    </div>
    <p className="export-copied" role="status">{message}</p>
  </section>
}

function download(text: string, name: string) {
  const url = URL.createObjectURL(new Blob([text], { type: 'application/json' })), link = document.createElement('a')
  link.href = url; link.download = name; link.click()
  setTimeout(() => URL.revokeObjectURL(url), 30_000)
}
