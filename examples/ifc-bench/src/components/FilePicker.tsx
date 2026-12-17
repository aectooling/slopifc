import { useCallback, useRef, useState } from 'react'
import { SYNTHETIC_FIXTURE_PRODUCTS } from '../bench/fixtures'
import type { LoadedFile } from '../hooks/useBenchmark'
import * as fmt from '../lib/format'

interface Props {
  file: LoadedFile | null
  running: boolean
  loading: boolean
  onPick: (file: File) => void
  onDemo: () => void
  onSynthetic: () => void
  onRun: () => void
  onCancel: () => void
}

export function FilePicker({
  file,
  running,
  loading,
  onPick,
  onDemo,
  onSynthetic,
  onRun,
  onCancel,
}: Props) {
  const input = useRef<HTMLInputElement>(null)
  const [dragging, setDragging] = useState(false)

  const drop = useCallback(
    (event: React.DragEvent) => {
      event.preventDefault()
      setDragging(false)
      const dropped = event.dataTransfer.files[0]
      if (dropped) onPick(dropped)
    },
    [onPick],
  )

  return (
    <section
      onDragOver={(event) => {
        event.preventDefault()
        setDragging(true)
      }}
      onDragLeave={() => setDragging(false)}
      onDrop={drop}
      className={`panel relative overflow-hidden transition-colors duration-200 ${
        dragging
          ? 'border-accent bg-accent/10'
          : file
            ? 'border-line'
            : 'border-dashed border-line'
      }`}
    >
      <div className="relative flex flex-col gap-5 px-5 py-4 sm:flex-row sm:items-center sm:justify-between sm:gap-6 sm:px-6">
        <div className="flex min-w-0 items-start gap-4">
          <div
            className={`mt-0.5 flex size-11 shrink-0 items-center justify-center border-2 font-mono text-[11px] font-bold tracking-wide transition-colors ${
              dragging
                ? 'border-accent bg-accent/10 text-ink'
                : file
                  ? 'border-ink bg-ink text-surface'
                  : 'border-ink/30 bg-paper text-mute'
            }`}
            aria-hidden
          >
            IFC
          </div>

          <div className="min-w-0">
            {file === null ? (
              <>
                <p className="text-base font-medium text-bright">
                  {loading
                    ? 'Loading IFC file…'
                    : dragging
                      ? 'Drop to load'
                      : 'Drop an .ifc file here'}
                </p>
                <p className="mt-1 text-sm leading-relaxed text-mute">
                  Or pick one from disk. Nothing leaves your machine — every
                  engine runs in a worker in this tab.
                </p>
              </>
            ) : (
              <>
                <p className="truncate font-mono text-sm text-bright sm:text-base">
                  {file.name}
                </p>
                <p className="mt-1 font-mono text-xs text-mute">
                  {fmt.bytes(file.bytes.byteLength)}
                  {running ? (
                    <span className="ml-2 text-ink">· running…</span>
                  ) : (
                    <span className="ml-2 text-mute/70">· ready to run</span>
                  )}
                </p>
              </>
            )}
          </div>
        </div>

        <div className="flex shrink-0 flex-wrap items-center gap-2">
          <input
            ref={input}
            type="file"
            accept=".ifc,.step,.stp"
            className="hidden"
            onChange={(event) => {
              const picked = event.target.files?.[0]
              if (picked) onPick(picked)
              event.target.value = ''
            }}
          />
          <button
            type="button"
            onClick={() => input.current?.click()}
            className="btn-ghost"
          >
            Choose file
          </button>
          <button
            type="button"
            onClick={onSynthetic}
            className="btn-quiet"
            title={`Generate an in-browser ~5 MB IFC4 fixture (${fmt.count(SYNTHETIC_FIXTURE_PRODUCTS)} products across 5 storeys with per-element geometry, property sets, types and materials) for realistic read, query, edit and save timing.`}
          >
            4k fixture
          </button>
          <button
            type="button"
            onClick={onDemo}
            className="btn-quiet"
            title="A 16-entity smoke-test file — good for checking the demo works, useless as a benchmark."
          >
            Tiny demo
          </button>
          {running ? (
            <button type="button" onClick={onCancel} className="btn-danger">
              Cancel
            </button>
          ) : (
            <button
              type="button"
              disabled={file === null || loading}
              onClick={onRun}
              className="btn-primary"
            >
              Run benchmark
            </button>
          )}
        </div>
      </div>
    </section>
  )
}
