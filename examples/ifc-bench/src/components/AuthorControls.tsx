import {
  AUTHOR_MESH_TRIANGLES,
  AUTHOR_PRESETS,
  type AuthorWorkloadKind,
} from '../bench/author'
import * as fmt from '../lib/format'

interface Props {
  kind: AuthorWorkloadKind
  count: number
  running: boolean
  onKind: (kind: AuthorWorkloadKind) => void
  onCount: (count: number) => void
  onRun: () => void
  onCancel: () => void
}

const KINDS: readonly AuthorWorkloadKind[] = ['extrusion', 'mesh']

export function AuthorControls({
  kind,
  count,
  running,
  onKind,
  onCount,
  onRun,
  onCancel,
}: Props) {
  const preset = AUTHOR_PRESETS[kind]
  const summary =
    kind === 'extrusion'
      ? `${fmt.count(count)} extruded IFC4 products + spatial tree`
      : `${fmt.count(count)} closed meshes (${fmt.count(count * AUTHOR_MESH_TRIANGLES)} triangles) + spatial tree`

  return (
    <section className="panel relative overflow-hidden">
      <div className="flex flex-col gap-5 px-5 py-4 lg:flex-row lg:items-center lg:justify-between lg:gap-6 sm:px-6">
        <div className="flex min-w-0 items-start gap-4">
          <div
            className="mt-0.5 flex size-11 shrink-0 items-center justify-center border-2 border-ink bg-ink font-mono text-[11px] font-bold tracking-wide text-surface"
            aria-hidden
          >
            NEW
          </div>

          <div className="min-w-0">
            <p className="text-base font-medium text-bright">{preset.label}</p>
            <p className="mt-1 text-sm leading-relaxed text-mute">
              {preset.description}
            </p>
            <p className="mt-1.5 font-mono text-xs text-mute">
              {summary}
              {running ? (
                <span className="ml-2 text-ink">· running…</span>
              ) : (
                <span className="ml-2 text-mute/70">· IFC4 STEP output</span>
              )}
            </p>
          </div>
        </div>

        <div className="flex shrink-0 flex-wrap items-center gap-3">
          <div className="flex border-2 border-ink bg-paper">
            {KINDS.map((option) => (
              <button
                key={option}
                type="button"
                disabled={running}
                onClick={() => onKind(option)}
                className={`px-3 py-1.5 font-mono text-xs transition-colors ${
                  option === kind
                    ? 'bg-ink font-bold text-surface'
                    : 'text-mute hover:text-ink disabled:opacity-50'
                }`}
              >
                {AUTHOR_PRESETS[option].label}
              </button>
            ))}
          </div>

          <div className="flex border-2 border-ink bg-paper">
            {preset.counts.map((option) => (
              <button
                key={option}
                type="button"
                disabled={running}
                onClick={() => onCount(option)}
                className={`px-2.5 py-1.5 font-mono text-xs transition-colors ${
                  option === count
                    ? 'bg-ink font-bold text-surface'
                    : 'text-mute hover:text-ink disabled:opacity-50'
                }`}
              >
                {fmt.count(option)}
              </button>
            ))}
          </div>

          {running ? (
            <button type="button" onClick={onCancel} className="btn-danger">
              Cancel
            </button>
          ) : (
            <button type="button" onClick={onRun} className="btn-primary">
              Run benchmark
            </button>
          )}
        </div>
      </div>
    </section>
  )
}
