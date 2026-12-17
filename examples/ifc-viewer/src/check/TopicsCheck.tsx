import type { BcfTopic, BcfViewpoint } from '@aectooling/slopifc-wasm/bcf'
import { ChevronLeft, Ellipsis, X } from 'lucide-react'
import { useRef, useState } from 'react'
import { downloadBlob } from '../lib/geometry-export'
import { captureViewpoint, closeTopic, colorSelection, commentOnTopic, createTopic, editTopic, exportArchive, openArchive, openTopic, restoreViewpoint, useBcfStore } from '../stores/bcf-store'
import { closeNav } from '../stores/ui-store'
import { useViewerStore } from '../stores/viewer-store'
import Menu from './Menu'
import ResultRow from './ResultRow'
import { resultListKeys } from './result-keys'

const closed = (topic: BcfTopic) => /^closed$/i.test(topic.topicStatus ?? '')
const day = (iso?: string) => iso ? iso.slice(0, 10) : ''
/** Colour selection's first colour: a neutral grey, not a status colour. */
const NEUTRAL = '#8C8C87'

function viewDetail(view: BcfViewpoint) {
  const vis = view.visualization
  if (!vis) return 'No camera'
  const parts = [vis.orthogonalCamera ? 'orthographic' : 'perspective']
  const selected = vis.components?.selection?.length ?? 0
  if (selected) parts.push(`${selected} selected`)
  if (vis.clippingPlanes?.length) parts.push(`${vis.clippingPlanes.length} plane${vis.clippingPlanes.length === 1 ? '' : 's'}`)
  return parts.join(' · ')
}

/** One topic (spec 3.4 Topics): its fields, viewpoints as result rows, and comments. */
function Topic({ topic, run, busy }: { topic: BcfTopic; run: (action: () => Promise<string | void> | string | void) => void; busy: boolean }) {
  const loaded = useViewerStore(s => !!s.model)
  const [comment, setComment] = useState('')
  return <div className="sheet-scroll topic">
    <fieldset className="topic-fields" disabled={busy}>
      <label><span className="lbl">Title</span><input className="inp" value={topic.title} onChange={e => editTopic(topic.guid, { title: e.target.value })} /></label>
      <label><span className="lbl">Status</span><input className="inp" list="bcf-statuses" value={topic.topicStatus ?? ''} onChange={e => editTopic(topic.guid, { topicStatus: e.target.value })} /></label>
      <datalist id="bcf-statuses"><option value="Open" /><option value="In progress" /><option value="Resolved" /><option value="Closed" /></datalist>
      <label><span className="lbl">Description</span><textarea className="inp" rows={3} value={topic.description ?? ''} onChange={e => editTopic(topic.guid, { description: e.target.value })} /></label>
    </fieldset>
    <div className="topic-head"><span className="lbl">Viewpoints</span><span className="grow" />
      <button type="button" className="btn-q" disabled={!loaded || busy} onClick={() => run(() => captureViewpoint(topic.guid))}>Capture viewpoint</button></div>
    {topic.viewpoints?.length ? <ul className="results" aria-label="Viewpoints" onKeyDown={resultListKeys}>
      {topic.viewpoints.map((view, i) => <ResultRow key={view.guid} label={`Restore viewpoint ${i + 1}`} disabled={!loaded || !view.visualization || busy}
        marker={<span className="tag">{String(i + 1).padStart(2, '0')}</span>} title={`Viewpoint ${i + 1}`} detail={viewDetail(view)}
        onActivate={() => run(() => restoreViewpoint(view))} />)}
    </ul> : <p className="results-empty">No viewpoints. Capture the view to add one.</p>}
    <div className="topic-head"><span className="lbl">Comments</span><span className="data mute">{topic.comments?.length ?? 0}</span></div>
    {topic.comments?.map(item => <div key={item.guid} className="topic-comment"><span className="data mute">{item.author} · {day(item.date)}</span><p>{item.comment}</p></div>)}
    <form className="topic-fields" onSubmit={e => { e.preventDefault(); if (comment.trim()) { commentOnTopic(topic.guid, comment.trim()); setComment('') } }}>
      <label><span className="lbl">Comment</span><textarea className="inp" rows={2} value={comment} onChange={e => setComment(e.target.value)} /></label>
      <button type="submit" className="btn-s sm" disabled={!comment.trim() || busy}>Add comment</button>
    </form>
  </div>
}

/** Check ▸ Topics (spec 3.4): the archive's topics as result rows, one topic drilled into, one Export BCF…. */
export default function TopicsCheck({ onBack, onEnd }: { onBack: () => void; onEnd: () => void }) {
  const archive = useBcfStore(s => s.archive), topicId = useBcfStore(s => s.topicId), fileName = useBcfStore(s => s.fileName)
  const topicOpen = useBcfStore(s => s.topicOpen)
  const selected = useViewerStore(s => !!s.primarySelection)
  const [title, setTitle] = useState('')
  // Colour selection… opens a line with a colour and Apply; a neutral grey to start.
  const [colouring, setColouring] = useState(false)
  const [color, setColor] = useState(NEUTRAL)
  const [busy, setBusy] = useState(false)
  const [status, setStatus] = useState('')
  const input = useRef<HTMLInputElement>(null)
  const topic = topicOpen ? archive.topics.find(item => item.guid === topicId) : undefined
  const run = (action: () => Promise<string | void> | string | void) => {
    setBusy(true); setStatus('')
    void (async () => action())().then(message => setStatus(message || ''), (error: unknown) => setStatus(error instanceof Error ? error.message : String(error))).finally(() => setBusy(false))
  }
  const menu = topic ? [
    { label: 'Colour selection…', disabled: !selected, run: () => setColouring(true) },
    'rule' as const,
    { label: 'End this check', run: onEnd },
  ] : [
    { label: 'Import BCF archive…', disabled: busy, run: () => input.current?.click() },
    'rule' as const,
    { label: 'End this check', run: onEnd },
  ]
  return <aside aria-label="BCF review" className="check-panel">
    <div className="sheet-ctl drill-ctl">
      {topic ? <button type="button" className="back" onClick={() => { setColouring(false); closeTopic() }}><ChevronLeft size={16} strokeWidth={1.5} />Topics</button>
        : <button type="button" className="back" onClick={onBack}><ChevronLeft size={16} strokeWidth={1.5} />Checks</button>}
      <span className="title" title={topic?.title ?? fileName}>{topic ? topic.title : fileName ? `Topics · ${fileName}` : 'Topics'}</span>
      <Menu label={topic ? 'Topic actions' : 'Topics actions'} className="ib" trigger={<Ellipsis size={16} strokeWidth={1.5} />} items={menu} />
      <button type="button" className="sheet-x" aria-label="Close" title="Close the sheet" onClick={closeNav}><X size={16} strokeWidth={1.5} /></button>
    </div>
    <input ref={input} type="file" accept=".bcfzip" hidden aria-label="Import BCF archive" onChange={e => {
      const file = e.target.files?.[0]
      e.target.value = ''
      if (file) run(async () => { await openArchive(file); return `Opened ${file.name}` })
    }} />
    {topic && colouring && <div className="notice check-note topic-colour">
      <label><span className="lbl">Colour</span><input type="color" aria-label="Selection colour" value={color} onChange={e => setColor(e.target.value)} /></label>
      <span className="grow" />
      <button type="button" className="btn-q" disabled={!selected} onClick={() => { colorSelection(color); setColouring(false) }}>Apply</button>
      <button type="button" className="btn-q" aria-label="Cancel colour" onClick={() => setColouring(false)}>×</button>
    </div>}
    {(busy || status) && <p className="notice check-note" role="status">{busy ? 'Working…' : status}</p>}
    {topic ? <Topic topic={topic} run={run} busy={busy} /> : <>
      <form className="topic-new" onSubmit={e => {
        e.preventDefault()
        if (!title.trim()) return
        createTopic(title.trim()); setTitle('')
      }}>
        <input className="inp" aria-label="New topic title" placeholder="New topic" value={title} onChange={e => setTitle(e.target.value)} />
        <button type="submit" className="btn-s sm" disabled={!title.trim()}>Create topic</button>
      </form>
      <div className="sheet-scroll">
        {archive.topics.length ? <ul className="results" aria-label="Topics" onKeyDown={resultListKeys}>
          {archive.topics.map(item => <ResultRow key={item.guid} status={closed(item) ? 'closed' : 'open'} label={`Open topic ${item.title}`}
            marker={closed(item) ? <span className="tick">✓</span> : <span className="sq out" />} title={item.title}
            figure={item.viewpoints?.length ? `${item.viewpoints.length} view${item.viewpoints.length === 1 ? '' : 's'}` : undefined}
            detail={<><b>{item.topicStatus || 'Open'}</b>{[item.creationAuthor, day(item.creationDate), item.comments?.length ? `${item.comments.length} comment${item.comments.length === 1 ? '' : 's'}` : ''].filter(Boolean).map(text => ` · ${text}`).join('')}</>}
            onActivate={() => openTopic(item.guid)} />)}
        </ul> : <p className="results-empty">No topics. Create one, or import a BCF archive from ⋯.</p>}
      </div>
    </>}
    <div className="sheet-foot">
      <button type="button" className="btn-q" disabled={busy} onClick={() => run(async () => {
        const { bytes, warnings } = await exportArchive()
        const name = fileName ?? 'review.bcfzip'
        downloadBlob(name, new Blob([bytes], { type: 'application/zip' }))
        return [`Exported ${name}`, ...warnings].join(' ')
      })}>Export BCF…</button>
    </div>
  </aside>
}
