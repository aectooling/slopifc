import { useCallback, useEffect, useRef, useState } from 'react'
import {
  ENGINE_IDS,
  type BenchResult,
  type BenchSuccess,
  type BenchSummary,
  type EngineId,
  type WorkerPhase,
} from '../bench/protocol'
import { runOne } from '../bench/runner'
import { aggregateRuns, MEASURED_RUNS, SCHEDULE } from '../bench/stats'
import { resolveEngineWasmUrl } from '../bench/wasm-urls'
import { SAMPLE_ROWS } from '../bench/workload'

export type RunStage = 'warmup' | 'measure'

export type EngineState =
  | { status: 'idle' }
  | { status: 'queued'; stage: RunStage; completed: number; total: number }
  | {
      status: 'running'
      phase: WorkerPhase
      stage: RunStage
      runNumber: number
      total: number
    }
  | { status: 'done'; result: BenchSummary }
  | { status: 'error'; message: string }

export type EngineStates = Record<EngineId, EngineState>

/**
 * The live "what is happening right now" slice that powers the run matrix and
 * the converging leaderboard. The flat schedule index `cursor` advances one
 * cell at a time, so exactly one cell is ever active.
 */
export interface LiveProgress {
  /** Flat index into `SCHEDULE` currently running. -1 before a run starts. */
  cursor: number
  /** Phase of the active cell, or null between cells / when idle. */
  phase: WorkerPhase | null
  /** `performance.now()` captured when a timed phase began (null during untimed verify). */
  phaseStartedAt: number | null
  /** Measured results as they land. Index 0 is round 1, etc. */
  samples: Record<EngineId, BenchSuccess[]>
  /** Per-engine warm-up completion. */
  warmed: Record<EngineId, boolean>
  /** Per-engine failure messages (a cell is failed once its engine errors). */
  errors: Partial<Record<EngineId, string>>
}

function idleStates(): EngineStates {
  return {
    slopifc: { status: 'idle' },
    'ifc-lite': { status: 'idle' },
    'web-ifc': { status: 'idle' },
  }
}

function queuedStates(stage: RunStage): EngineStates {
  return Object.fromEntries(
    ENGINE_IDS.map((engine) => [
      engine,
      { status: 'queued', stage, completed: 0, total: MEASURED_RUNS },
    ]),
  ) as EngineStates
}

function emptySamples(): Record<EngineId, BenchSuccess[]> {
  return { slopifc: [], 'ifc-lite': [], 'web-ifc': [] }
}

function emptyWarmed(): Record<EngineId, boolean> {
  return { slopifc: false, 'ifc-lite': false, 'web-ifc': false }
}

function blankProgress(): LiveProgress {
  return {
    cursor: -1,
    phase: null,
    phaseStartedAt: null,
    samples: emptySamples(),
    warmed: emptyWarmed(),
    errors: {},
  }
}

export interface LoadedFile {
  name: string
  bytes: ArrayBuffer
}

export function useBenchmark() {
  const [file, setFile] = useState<LoadedFile | null>(null)
  const [states, setStates] = useState<EngineStates>(idleStates)
  const [progress, setProgress] = useState<LiveProgress>(blankProgress)
  const [running, setRunning] = useState(false)
  const [loading, setLoading] = useState(false)
  const abort = useRef<AbortController | null>(null)
  const fileLoad = useRef<AbortController | null>(null)
  const selectedFile = useRef<LoadedFile | null>(null)

  useEffect(() => () => {
    abort.current?.abort()
    abort.current = null
    fileLoad.current?.abort()
    fileLoad.current = null
    selectedFile.current = null
  }, [])

  const loadFile = useCallback(async (
    name: string,
    read: (signal: AbortSignal) => Promise<ArrayBuffer>,
  ) => {
    const previousRun = abort.current
    const previousLoad = fileLoad.current
    const controller = new AbortController()
    // Relinquish run ownership before aborting it: its continuation must not
    // reset the state belonging to this selection or a subsequent run.
    abort.current = null
    fileLoad.current = controller
    selectedFile.current = null
    previousRun?.abort()
    previousLoad?.abort()
    setRunning(false)
    setLoading(true)
    setFile(null)
    setStates(idleStates())
    setProgress(blankProgress())
    try {
      const bytes = await read(controller.signal)
      if (fileLoad.current === controller && !controller.signal.aborted) {
        const loaded = { name, bytes }
        selectedFile.current = loaded
        setFile(loaded)
      }
    } catch (error) {
      if (!controller.signal.aborted) throw error
    } finally {
      if (fileLoad.current === controller) {
        fileLoad.current = null
        setLoading(false)
      }
    }
  }, [])

  const load = useCallback((picked: File) => (
    loadFile(picked.name, () => picked.arrayBuffer())
  ), [loadFile])

  const loadFromUrl = useCallback((url: string, name: string) => (
    loadFile(name, async (signal) => {
      const response = await fetch(url, { signal })
      if (!response.ok) throw new Error(`could not fetch ${name}`)
      return response.arrayBuffer()
    })
  ), [loadFile])

  const loadBuffer = useCallback(
    (name: string, bytes: ArrayBuffer) =>
      loadFile(name, () => Promise.resolve(bytes)),
    [loadFile],
  )

  const cancel = useCallback(() => {
    abort.current?.abort()
  }, [])

  const run = useCallback(async () => {
    if (file === null || file !== selectedFile.current || fileLoad.current !== null || abort.current !== null) return
    const controller = new AbortController()
    abort.current = controller
    const ownsRun = () => abort.current === controller && !controller.signal.aborted
    let activeEngine: EngineId = ENGINE_IDS[0]

    try {
      setRunning(true)
      setStates(queuedStates('warmup'))
      setProgress({ ...blankProgress(), cursor: 0 })

      const samples: Record<EngineId, BenchSuccess[]> = emptySamples()
      const failed = new Set<EngineId>()

      const execute = async (
        engine: EngineId,
        stage: RunStage,
        runNumber: number,
        stepIndex: number,
      ): Promise<boolean> => {
        setProgress((prev) => ({
          ...prev,
          cursor: stepIndex,
          phase: null,
          phaseStartedAt: null,
        }))

        let result: BenchResult
        try {
          result = await runOne({
            engine,
            bytes: file.bytes.slice(0),
            fileName: file.name,
            wasmUrl: resolveEngineWasmUrl(engine),
            sampleRows: SAMPLE_ROWS,
            onPhase: (phase) => {
              if (!ownsRun()) return
              setStates((prev) => ({
                ...prev,
                [engine]: {
                  status: 'running',
                  phase,
                  stage,
                  runNumber,
                  total: stage === 'warmup' ? 1 : MEASURED_RUNS,
                },
              }))
              setProgress((prev) => ({
                ...prev,
                phase,
                phaseStartedAt: phase === 'verify' ? null : performance.now(),
              }))
            },
            signal: controller.signal,
          })
        } catch (error) {
          result = { ok: false, engine, message: error instanceof Error ? error.message : String(error) }
        }

        if (!ownsRun()) return false
        if (!result.ok) {
          failed.add(engine)
          setStates((prev) => ({
            ...prev,
            [engine]: { status: 'error', message: result.message },
          }))
          setProgress((prev) => ({
            ...prev,
            errors: { ...prev.errors, [engine]: result.message },
          }))
          return false
        }

        if (stage === 'measure') {
          samples[engine].push(result)
        }
        setProgress((prev) => ({
          ...prev,
          samples:
            stage === 'measure'
              ? { ...prev.samples, [engine]: [...samples[engine]] }
              : prev.samples,
          warmed:
            stage === 'warmup' ? { ...prev.warmed, [engine]: true } : prev.warmed,
        }))
        setStates((prev) => ({
          ...prev,
          [engine]: {
            status: 'queued',
            stage: 'measure',
            completed: samples[engine].length,
            total: MEASURED_RUNS,
          },
        }))
        return true
      }

      // Single sequential pass over the flat schedule: warm-up row, then the
      // counterbalanced measured rounds. Same order as before, now visible.
      for (let index = 0; index < SCHEDULE.length; index += 1) {
        if (!ownsRun()) break
        const step = SCHEDULE[index]
        activeEngine = step.engine
        if (failed.has(step.engine)) {
          setProgress((prev) =>
            prev.cursor < index ? { ...prev, cursor: index } : prev,
          )
          continue
        }
        await execute(
          step.engine,
          step.stage,
          samples[step.engine].length + 1,
          index,
        )
      }

      if (ownsRun()) {
        for (const engine of ENGINE_IDS) {
          if (failed.has(engine)) continue
          try {
            const result = aggregateRuns(samples[engine])
            setStates((prev) => ({
              ...prev,
              [engine]: { status: 'done', result },
            }))
          } catch (error) {
            const message = error instanceof Error ? error.message : String(error)
            setStates((prev) => ({
              ...prev,
              [engine]: { status: 'error', message },
            }))
            setProgress((prev) => ({
              ...prev,
              errors: { ...prev.errors, [engine]: message },
            }))
          }
        }
        setProgress((prev) => ({
          ...prev,
          cursor: SCHEDULE.length,
          phase: null,
          phaseStartedAt: null,
        }))
      }
    } catch (error) {
      if (ownsRun()) {
        const message = error instanceof Error ? error.message : String(error)
        setStates((prev) => Object.fromEntries(
          ENGINE_IDS.map((engine) => [
            engine,
            engine === activeEngine
              ? { status: 'error', message }
              : prev[engine].status === 'queued' || prev[engine].status === 'running'
                ? { status: 'idle' }
                : prev[engine],
          ]),
        ) as EngineStates)
        setProgress((prev) => ({
          ...prev,
          phase: null,
          phaseStartedAt: null,
          errors: { ...prev.errors, [activeEngine]: message },
        }))
      }
    } finally {
      if (abort.current === controller) {
        abort.current = null
        setRunning(false)
        if (controller.signal.aborted) {
          setStates((prev) =>
            Object.fromEntries(
              ENGINE_IDS.map((engine) => [
                engine,
                prev[engine].status === 'error' ? prev[engine] : { status: 'idle' },
              ]),
            ) as EngineStates,
          )
          setProgress(blankProgress())
        }
      }
    }
  }, [file])

  return {
    file,
    states,
    progress,
    running,
    loading,
    load,
    loadFromUrl,
    loadBuffer,
    run,
    cancel,
  }
}
