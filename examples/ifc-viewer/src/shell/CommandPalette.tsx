import { Search } from 'lucide-react'
import { useEffect, useId, useMemo, useRef, useState, type KeyboardEvent, type MouseEvent, type PointerEvent } from 'react'
import { COMMANDS, keyLabel, paletteAllows, type Command } from '../lib/commands'
import { elementClass, elementName, findElements, roomMap, warmElementIndex, type ElementSearch } from '../lib/element-index'
import { useEditStore } from '../stores/edit-store'
import { closePopover } from '../stores/ui-store'
import { useViewerStore, viewerStore } from '../stores/viewer-store'
import type { ElementRef } from '../types'
import { ICON } from './icons'

/** Element rows rendered; the list scrolls through them, and Select all covers the rest. */
const ELEMENT_ROWS = 50
const NO_SEARCH: ElementSearch = { total: 0, shown: [], all: () => [], indexing: false }

type Item =
  | { kind: 'element'; ref: ElementRef }
  | { kind: 'command'; command: Command }
  | { kind: 'all'; total: number; refs: () => ElementRef[] }

/** Commands the palette allows now whose label or keywords hold every word of the query. */
function matchCommands(query: string, view: boolean): Item[] {
  const words = query.trim().toLowerCase().split(/\s+/).filter(Boolean)
  return COMMANDS.filter(item => item.palette !== false && !!item.view === view && paletteAllows(item)
    && words.every(word => `${item.label} ${item.keywords ?? ''}`.toLowerCase().includes(word)))
    .map(command => ({ kind: 'command', command }))
}

/**
 * The command palette (spec 3.9, 6.11): elements by name, class, `#id` and
 * GlobalId; the command registry; and the View popover's options. Enter runs
 * the highlighted row, or selects and frames an element; Shift+Enter selects
 * every element result. Esc is the ladder's first step (use-keys). While a
 * draft is live it offers only what leaves the draft alone (`paletteAllows`).
 */
export default function CommandPalette({ left, width, top }: { left: number; width: number; top: number }) {
  // Commands read the selection and the models; Undo, Redo and Export follow the edit document Build opens.
  const models = useViewerStore(state => state.models)
  const documents = useEditStore(state => state.documents)
  useEditStore(state => state.editingId)
  const [query, setQuery] = useState('')
  const [highlight, setHighlight] = useState(0)
  // Advances when a model's index finishes building, so a search made while it was building runs again.
  const [indexed, setIndexed] = useState(0)
  const input = useRef<HTMLInputElement>(null)
  const list = useRef<HTMLDivElement>(null)
  const id = useId()
  useEffect(() => { input.current?.focus() }, [])
  // A heavy model's index builds in the background before the first keystroke needs it.
  useEffect(() => warmElementIndex(models, () => setIndexed(count => count + 1)), [models])

  const findsElements = paletteAllows()
  const search = useMemo(() => findsElements ? findElements(models, documents, query, ELEMENT_ROWS) : NO_SEARCH,
    // eslint-disable-next-line react-hooks/exhaustive-deps -- `indexed` reruns a search made while the index was building.
    [documents, findsElements, models, query, indexed])
  const elements: Item[] = search.shown.map(ref => ({ kind: 'element', ref }))
  const commands = matchCommands(query, false)
  const views = matchCommands(query, true)
  // Select all acts on exactly the result its row counts; while the index is still building that count would move, so it waits.
  const all: Item[] = search.total > 1 && !search.indexing ? [{ kind: 'all', total: search.total, refs: search.all }] : []
  const items: Item[] = [...elements, ...commands, ...views, ...all]
  const at = Math.min(highlight, Math.max(0, items.length - 1))
  useEffect(() => {
    list.current?.querySelector<HTMLElement>(`[data-index="${at}"]`)?.scrollIntoView({ block: 'nearest' })
  }, [at, query])

  const run = (item: Item | undefined) => {
    // The one draft rule: results, and every command not marked to keep a draft, wait for it.
    if (!item || !paletteAllows(item.kind === 'command' ? item.command : undefined)) return
    // Close first: the palette returns focus, then the command moves it if it opens something.
    closePopover()
    if (item.kind === 'element') viewerStore.getState().revealIssue(item.ref)
    else if (item.kind === 'all') viewerStore.getState().revealMany(item.refs())
    else item.command.run()
  }
  const keys = (event: KeyboardEvent) => {
    // An IME composing text owns Enter and the arrows.
    if (event.nativeEvent.isComposing || event.keyCode === 229) return
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      event.preventDefault()
      if (items.length) setHighlight((at + (event.key === 'ArrowDown' ? 1 : items.length - 1)) % items.length)
    } else if (event.key === 'Enter') {
      event.preventDefault()
      run(event.shiftKey ? all[0] : items[at])
    } else if (event.key === 'Tab') {
      // Focus stays in the palette; the rows are reached with the arrows.
      event.preventDefault()
    }
  }

  const option = (item: Item, index: number) => {
    const key = item.kind === 'element' ? `e:${item.ref.modelId}:${item.ref.expressID}` : item.kind === 'command' ? `c:${item.command.id}` : 'all'
    const props = {
      id: `${id}-${index}`, role: 'option', 'aria-selected': index === at, 'data-index': index,
      className: `pr${index === at ? ' hl' : ''}`,
      onMouseMove: () => { if (index !== at) setHighlight(index) },
      onMouseDown: (event: MouseEvent) => event.preventDefault(),
      onClick: () => run(item),
    }
    if (item.kind === 'element') {
      const entry = models.find(model => model.id === item.ref.modelId)!
      const name = elementName(entry.model, documents[entry.id], item.ref.expressID, roomMap(entry.model))
      return <div key={key} {...props}>
        <span className="ell">{name}</span>
        <span className="mute">{elementClass(entry.model, item.ref.expressID)}</span>
        {models.length > 1 && <span className="mute ell">{entry.model.name}</span>}
        <span className="k data">#{item.ref.expressID}</span>
      </div>
    }
    if (item.kind === 'all') return <div key={key} {...props}><span className="strong">Select all {item.total.toLocaleString()} results</span><span className="k">Shift Enter</span></div>
    const { command } = item
    const checked = command.checked?.()
    return <div key={key} {...props} aria-checked={command.checked ? checked : undefined}>
      <span className="ell">{command.label}</span>
      {command.view ? checked && <span className="k">on</span> : command.key && <span className="k">{keyLabel(command.key)}</span>}
    </div>
  }

  let index = 0
  const group = (label: string, rows: Item[], className?: string) => rows.length > 0 && <div role="group" aria-label={label}>
    <div className="grp lbl" aria-hidden="true">{label}</div>
    <div className={className}>{rows.map(item => option(item, index++))}</div>
  </div>
  const typed = query.trim()
  const status = !typed ? null
    : !findsElements ? 'Finish or cancel the drawing first.'
    : search.indexing ? 'Indexing elements…'
    : !items.length ? `No matches for "${typed}".` : null
  // The press on the scrim must not move focus to the page; Esc and the scrim both return it to the invoker.
  const dismiss = (event: PointerEvent) => { event.preventDefault(); closePopover() }
  return <>
    <div className="pal-scrim" aria-hidden="true" onPointerDown={dismiss} />
    <div className="pop pal" role="dialog" aria-label="Command palette" style={{ left, width, top }}>
      <div className="q">
        <Search {...ICON} />
        <input ref={input} role="combobox" aria-label="Find an element, a command or a view option" placeholder="Find an element, a command, a view option"
          aria-expanded="true" aria-controls={`${id}-list`} aria-activedescendant={items.length ? `${id}-${at}` : undefined} aria-autocomplete="list"
          autoComplete="off" spellCheck={false} value={query} onChange={event => { setQuery(event.target.value); setHighlight(0) }} onKeyDown={keys} />
        <span className="data mute">Esc</span>
      </div>
      <div ref={list} id={`${id}-list`} role="listbox" aria-label="Results" className="list">
        {group(search.total > elements.length ? `Elements · ${elements.length} of ${search.total.toLocaleString()}` : 'Elements', elements)}
        {group('Commands', commands)}
        {group('View', views)}
        {all.length > 0 && <div className="all">{option(all[0]!, index++)}</div>}
        {status && <p className="none mute" role="status">{status}</p>}
      </div>
    </div>
  </>
}
