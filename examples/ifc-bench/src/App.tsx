import { useCallback, useMemo, useState } from 'react'
import { AgreementPanel } from './components/AgreementPanel'
import { AuthorControls } from './components/AuthorControls'
import {
  AuthorAgreementPanel,
  AuthorEngineCard,
  AuthorLeaderboard,
} from './components/AuthorResults'
import { EngineCard } from './components/EngineCard'
import { FilePicker } from './components/FilePicker'
import { HistogramTable } from './components/HistogramTable'
import { Leaderboard } from './components/Leaderboard'
import { Methodology } from './components/Methodology'
import { QueryLeaderboard } from './components/QueryLeaderboard'
import { RunMatrix, type MatrixProgress } from './components/RunMatrix'
import { SampleTable } from './components/SampleTable'
import { WriteLeaderboard } from './components/WriteLeaderboard'
import {
  AUTHOR_PHASES,
  assessAuthorComparison,
  type AuthorSummary,
  type AuthorWorkerPhase,
} from './bench/author'
import { assessComparisons } from './bench/comparison'
import { buildSyntheticIfc } from './bench/fixtures'
import {
  ENGINE_IDS,
  type BenchMode,
  type BenchSummary,
} from './bench/protocol'
import { useAuthorBenchmark } from './hooks/useAuthorBenchmark'
import { useBenchmark } from './hooks/useBenchmark'
import * as fmt from './lib/format'

const AUTHOR_PHASE_LABELS: Record<AuthorWorkerPhase, string> = {
  init: 'init',
  author: 'author',
  save: 'save step',
  verify: 'verify (untimed)',
}

export default function App() {
  const [mode, setMode] = useState<BenchMode>('file')
  const fileBench = useBenchmark()
  const authorBench = useAuthorBenchmark()
  const [loadError, setLoadError] = useState<string | null>(null)

  const switchMode = useCallback(
    (next: BenchMode) => {
      if (next === mode) return
      fileBench.cancel()
      authorBench.cancel()
      setMode(next)
    },
    [authorBench, fileBench, mode],
  )

  const fileEngaged = fileBench.progress.cursor >= 0
  const authorEngaged = authorBench.progress.cursor >= 0

  const results = useMemo(
    () =>
      ENGINE_IDS.map((engine) => fileBench.states[engine])
        .filter((state) => state.status === 'done')
        .map((state) => state.result) as BenchSummary[],
    [fileBench.states],
  )

  const comparisons = useMemo(
    () => assessComparisons(fileBench.progress, results),
    [fileBench.progress, results],
  )
  const startupResultsAgree = comparisons.startup === 'matched'
  const queryResultsAgree = comparisons.query === 'matched'
  const writeResultsAgree = comparisons.write === 'matched'

  const scaleMs = results.reduce(
    (max, result) => Math.max(max, result.timings.total.median),
    0,
  )
  const bestMs = results.reduce(
    (min, result) => Math.min(min, result.timings.total.median),
    Number.POSITIVE_INFINITY,
  )
  const writeScaleMs = results.reduce(
    (max, result) =>
      result.write.ok
        ? Math.max(max, result.write.timings.editWorkflowTotal.median)
        : max,
    0,
  )
  const bestWriteMs = results.reduce(
    (min, result) =>
      result.write.ok
        ? Math.min(min, result.write.timings.writeTotal.median)
        : min,
    Number.POSITIVE_INFINITY,
  )

  const authorResults = useMemo(
    () =>
      ENGINE_IDS.map((engine) => authorBench.states[engine])
        .filter((state) => state.status === 'done')
        .map((state) => state.result) as AuthorSummary[],
    [authorBench.states],
  )
  const authorComparison = useMemo(
    () => assessAuthorComparison(authorBench.progress, authorResults),
    [authorBench.progress, authorResults],
  )
  const authorAgreed = authorComparison === 'matched'
  const authorScaleMs = authorResults.reduce(
    (max, result) => Math.max(max, result.timings.writeTotal.median),
    0,
  )
  const authorBestMs = authorResults.reduce(
    (min, result) => Math.min(min, result.timings.writeTotal.median),
    Number.POSITIVE_INFINITY,
  )

  const fileMatrixProgress = useMemo<MatrixProgress>(
    () => ({
      cursor: fileBench.progress.cursor,
      phase: fileBench.progress.phase,
      phaseStartedAt: fileBench.progress.phaseStartedAt,
      warmed: fileBench.progress.warmed,
      errors: fileBench.progress.errors,
      cellMs: (engine, roundIndex) =>
        fileBench.progress.samples[engine][roundIndex]?.timings.total,
    }),
    [fileBench.progress],
  )

  const authorMatrixProgress = useMemo<MatrixProgress<AuthorWorkerPhase>>(
    () => ({
      cursor: authorBench.progress.cursor,
      phase: authorBench.progress.phase,
      phaseStartedAt: authorBench.progress.phaseStartedAt,
      warmed: authorBench.progress.warmed,
      errors: authorBench.progress.errors,
      cellMs: (engine, roundIndex) =>
        authorBench.progress.samples[engine][roundIndex]?.timings.writeTotal,
    }),
    [authorBench.progress],
  )

  const pick = useCallback(
    (picked: File) => {
      setLoadError(null)
      fileBench.load(picked).catch((error: unknown) =>
        setLoadError(error instanceof Error ? error.message : String(error)),
      )
    },
    [fileBench],
  )

  const demo = useCallback(() => {
    setLoadError(null)
    fileBench
      .loadFromUrl(`${import.meta.env.BASE_URL}demo.ifc`, 'demo.ifc')
      .catch((error: unknown) =>
        setLoadError(error instanceof Error ? error.message : String(error)),
      )
  }, [fileBench])

  const synthetic = useCallback(() => {
    setLoadError(null)
    const generated = buildSyntheticIfc()
    fileBench.loadBuffer(generated.name, generated.bytes).catch((error: unknown) =>
      setLoadError(error instanceof Error ? error.message : String(error)),
    )
  }, [fileBench])

  return (
    <main className="relative mx-auto flex min-h-screen max-w-[100rem] flex-col gap-6 px-5 py-6 sm:px-8 sm:py-10">
      <header className="fade-up max-w-3xl">
        <div className="mb-4 flex flex-wrap items-center gap-2.5">
          <a
            href="https://github.com/aectooling/slopifc-public"
            target="_blank"
            rel="noreferrer"
            className="inline-flex items-center gap-2 border-2 border-ink bg-ink px-2.5 py-1 font-mono text-[11px] font-bold text-surface transition-colors hover:bg-transparent hover:text-ink"
          >
            slopifc
          </a>
          <span className="font-mono text-[11px] font-bold tracking-[0.18em] text-mute uppercase">
            examples / engine bench
          </span>
        </div>

        <h1 className="text-4xl font-bold tracking-tight text-bright sm:text-5xl">
          IFC Engine Bench
        </h1>
        <p className="section-copy mt-3 text-base">
          Three IFC APIs load, scan, query, edit, author, and write STEP files
          in the same browser, one at a time. No 3D: the product, query, and
          round-trip write digests below are the proof of work.
        </p>

        <div className="mt-6 flex flex-wrap items-center gap-4">
          <div className="inline-flex border-2 border-ink bg-surface">
            {(
              [
                ['file', 'File workflow (read · query · edit · save)'],
                ['author', 'Author from scratch (create · write)'],
              ] as const
            ).map(([id, label]) => (
              <button
                key={id}
                type="button"
                onClick={() => switchMode(id)}
                className={`px-3.5 py-2 font-mono text-xs transition-colors ${
                  mode === id
                    ? 'bg-ink font-bold text-surface'
                    : 'text-mute hover:text-ink'
                }`}
              >
                {label}
              </button>
            ))}
          </div>
        </div>
      </header>

      {mode === 'file' ? (
        <>
          <FilePicker
            file={fileBench.file}
            running={fileBench.running}
            loading={fileBench.loading}
            onPick={pick}
            onDemo={demo}
            onSynthetic={synthetic}
            onRun={() => void fileBench.run()}
            onCancel={fileBench.cancel}
          />

          {loadError !== null && (
            <p className="fade-up border-2 border-ink bg-ink px-4 py-3 font-mono text-xs text-surface">
              {loadError}
            </p>
          )}

          <section className="space-y-4">
            <div className="flex flex-wrap items-end justify-between gap-3">
              <div>
                <h2 className="section-label">Engines</h2>
                <p className="section-copy">
                  Warmed once, then three position-balanced runs in fresh workers.
                </p>
              </div>
              {!fileBench.running && (
                <div className="flex flex-wrap gap-4 font-mono text-[11px] text-mute">
                  {startupResultsAgree && Number.isFinite(bestMs) && (
                    <p>
                      best startup{' '}
                      <span className="font-bold text-ink">
                        {fmt.ms(bestMs)}
                      </span>
                    </p>
                  )}
                  {writeResultsAgree && Number.isFinite(bestWriteMs) && (
                    <p>
                      best edit + save{' '}
                      <span className="font-bold text-ink">
                        {fmt.ms(bestWriteMs)}
                      </span>
                    </p>
                  )}
                </div>
              )}
            </div>

            {fileEngaged && (
              <div className="grid gap-4">
                <RunMatrix
                  progress={fileMatrixProgress}
                  running={fileBench.running}
                />
                <Leaderboard
                  progress={fileBench.progress}
                  running={fileBench.running}
                  byteLength={fileBench.file?.bytes.byteLength ?? 0}
                  startupComparison={comparisons.startup}
                />
              </div>
            )}

            {!fileBench.running && (
              <div className="space-y-6">
                {writeResultsAgree && <WriteLeaderboard results={results} />}
                {results.length > 0 && !writeResultsAgree && (
                  <section className="fade-up panel p-4 sm:p-5">
                    <h2 className="section-label">
                      Edit &amp; write comparison withheld
                    </h2>
                    <p className="section-copy mt-1">
                      {comparisons.write === 'failed'
                        ? 'At least one engine failed edit, STEP save, or round-trip verification. Completed startup and query rankings remain valid above; see the failure details below.'
                        : 'Edit and STEP save timings are compared only after all three engines produce matching round-trip edit digests. See the agreement details below.'}
                    </p>
                  </section>
                )}

                {queryResultsAgree && <QueryLeaderboard results={results} />}
                {results.length > 0 && !queryResultsAgree && (
                  <section className="fade-up panel p-4 sm:p-5">
                    <h2 className="section-label">Query comparison withheld</h2>
                    <p className="section-copy mt-1">
                      Query rates are compared only after all three engines
                      return matching product records and query results. See the
                      agreement details below.
                    </p>
                  </section>
                )}

                <div className="grid gap-6 lg:grid-cols-3">
                  {ENGINE_IDS.map((engine, index) => (
                    <div
                      key={engine}
                      className="fade-up"
                      style={{ animationDelay: `${index * 60}ms` }}
                    >
                      <EngineCard
                        engine={engine}
                        state={fileBench.states[engine]}
                        scaleMs={scaleMs}
                        bestMs={startupResultsAgree ? bestMs : null}
                        writeScaleMs={writeScaleMs}
                        bestWriteMs={writeResultsAgree ? bestWriteMs : null}
                      />
                    </div>
                  ))}
                </div>
              </div>
            )}
          </section>

          {results.length > 0 && (
            <section className="space-y-4">
              <div>
                <h2 className="section-label">Proof of work</h2>
                <p className="section-copy">
                  Same product records, query digests, and re-parsed post-edit
                  digests confirm all three engines produced matching data.
                </p>
              </div>
              <AgreementPanel results={results} comparisons={comparisons} />
              <HistogramTable results={results} />
              <SampleTable results={results} />
            </section>
          )}
        </>
      ) : (
        <>
          <AuthorControls
            kind={authorBench.kind}
            count={authorBench.count}
            running={authorBench.running}
            onKind={authorBench.setKind}
            onCount={authorBench.setCount}
            onRun={() => void authorBench.run()}
            onCancel={authorBench.cancel}
          />

          <section className="space-y-4">
            <div className="flex flex-wrap items-end justify-between gap-3">
              <div>
                <h2 className="section-label">Engines</h2>
                <p className="section-copy">
                  Warmed once, then three position-balanced author + save runs in
                  fresh workers.
                </p>
              </div>
              {!authorBench.running &&
                authorAgreed &&
                Number.isFinite(authorBestMs) && (
                  <p className="font-mono text-[11px] text-mute">
                    best author + save{' '}
                    <span className="font-bold text-ink">
                      {fmt.ms(authorBestMs)}
                    </span>
                  </p>
                )}
            </div>

            {authorEngaged && (
              <div className="grid gap-4">
                <RunMatrix
                  progress={authorMatrixProgress}
                  running={authorBench.running}
                  phases={AUTHOR_PHASES}
                  phaseLabels={AUTHOR_PHASE_LABELS}
                />
                <AuthorLeaderboard
                  progress={authorBench.progress}
                  running={authorBench.running}
                  comparison={authorComparison}
                />
              </div>
            )}

            {!authorBench.running && (
              <div className="grid gap-6 lg:grid-cols-3">
                {ENGINE_IDS.map((engine, index) => (
                  <div
                    key={engine}
                    className="fade-up"
                    style={{ animationDelay: `${index * 60}ms` }}
                  >
                    <AuthorEngineCard
                      engine={engine}
                      state={authorBench.states[engine]}
                      scaleMs={authorScaleMs}
                      bestMs={authorAgreed ? authorBestMs : null}
                    />
                  </div>
                ))}
              </div>
            )}
          </section>

          {authorResults.length > 0 && (
            <section className="space-y-4">
              <div>
                <h2 className="section-label">Proof of work</h2>
                <p className="section-copy">
                  Every saved IFC4 file is reopened outside the timers to verify
                  product names, placements and geometry before comparing speeds.
                </p>
              </div>
              <AuthorAgreementPanel
                results={authorResults}
                comparison={authorComparison}
              />
            </section>
          )}
        </>
      )}

      <Methodology />

      <footer className="flex flex-wrap items-center justify-between gap-3 border-t-2 border-ink pt-6 pb-4 text-xs text-mute">
        <p>
          Part of the{' '}
          <a
            href="https://github.com/aectooling/slopifc-public"
            target="_blank"
            rel="noreferrer"
            className="text-ink font-bold underline-offset-2 transition-colors hover:underline"
          >
            slopifc
          </a>{' '}
          examples.
        </p>
        <p className="font-mono text-[11px]">Files never leave this tab.</p>
      </footer>
    </main>
  )
}
