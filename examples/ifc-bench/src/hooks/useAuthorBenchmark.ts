import { useCallback, useEffect, useRef, useState } from 'react'
import {
  AUTHOR_PRESETS,
  aggregateAuthorRuns,
  type AuthorResult,
  type AuthorSuccess,
  type AuthorSummary,
  type AuthorWorkerPhase,
  type AuthorWorkloadKind,
} from '../bench/author'
import { ENGINE_IDS, type EngineId } from '../bench/protocol'
import { runAuthorOne } from '../bench/runner'
import { MEASURED_RUNS, SCHEDULE } from '../bench/stats'
import { resolveEngineWasmUrl } from '../bench/wasm-urls'
import type { RunStage } from './useBenchmark'

export type AuthorEngineState =
  | { status: 'idle' }
  | { status: 'queued'; stage: RunStage; completed: number; total: number }
  | {
      status: 'running'
      phase: AuthorWorkerPhase
      stage: RunStage
      runNumber: number
      total: number
    }
  | { status: 'done'; result: AuthorSummary }
  | { status: 'error'; message: string }

export type AuthorEngineStates = Record<EngineId, AuthorEngineState>

export interface AuthorLiveProgress {
  cursor: number
  phase: AuthorWorkerPhase | null
  phaseStartedAt: number | null
  samples: Record<EngineId, AuthorSuccess[]>
  warmed: Record<EngineId, boolean>
  errors: Partial<Record<EngineId, string>>
}

function idleStates(): AuthorEngineStates {
  return {
    slopifc: { status: 'idle' },
    'ifc-lite': { status: 'idle' },
    'web-ifc': { status: 'idle' },
  }
}

function queuedStates(stage: RunStage): AuthorEngineStates {
  return Object.fromEntries(
    ENGINE_IDS.map((engine) => [
      engine,
      { status: 'queued', stage, completed: 0, total: MEASURED_RUNS },
    ]),
  ) as AuthorEngineStates
}

function emptySamples(): Record<EngineId, AuthorSuccess[]> {
  return { slopifc: [], 'ifc-lite': [], 'web-ifc': [] }
}

function emptyWarmed(): Record<EngineId, boolean> {
  return { slopifc: false, 'ifc-lite': false, 'web-ifc': false }
}

function blankProgress(): AuthorLiveProgress {
  return {
    cursor: -1,
    phase: null,
    phaseStartedAt: null,
    samples: emptySamples(),
    warmed: emptyWarmed(),
    errors: {},
  }
}

export function useAuthorBenchmark() {
  const [kind, setKindState] = useState<AuthorWorkloadKind>('extrusion')
  const [count, setCountState] = useState<number>(
    AUTHOR_PRESETS.extrusion.defaultCount,
  )
  const [states, setStates] = useState<AuthorEngineStates>(idleStates)
  const [progress, setProgress] = useState<AuthorLiveProgress>(blankProgress)
  const [running, setRunning] = useState(false)
  const abort = useRef<AbortController | null>(null)

  useEffect(() => () => {
    abort.current?.abort()
    abort.current = null
  }, [])

  const reset = useCallback(() => {
    const previous = abort.current
    abort.current = null
    previous?.abort()
    setRunning(false)
    setStates(idleStates())
    setProgress(blankProgress())
  }, [])

  const setKind = useCallback(
    (next: AuthorWorkloadKind) => {
      reset()
      setKindState(next)
      setCountState(AUTHOR_PRESETS[next].defaultCount)
    },
    [reset],
  )

  const setCount = useCallback(
    (next: number) => {
      reset()
      setCountState(next)
    },
    [reset],
  )

  const cancel = useCallback(() => {
    abort.current?.abort()
  }, [])

  const run = useCallback(async () => {
    if (abort.current !== null) return
    const controller = new AbortController()
    abort.current = controller
    const ownsRun = () =>
      abort.current === controller && !controller.signal.aborted
    let activeEngine: EngineId = ENGINE_IDS[0]

    try {
      setRunning(true)
      setStates(queuedStates('warmup'))
      setProgress({ ...blankProgress(), cursor: 0 })

      const samples = emptySamples()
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

        let result: AuthorResult
        try {
          result = await runAuthorOne({
            engine,
            kind,
            count,
            wasmUrl: resolveEngineWasmUrl(engine),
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
          result = {
            ok: false,
            engine,
            message: error instanceof Error ? error.message : String(error),
          }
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
            const result = aggregateAuthorRuns(samples[engine])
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
        setStates((prev) =>
          Object.fromEntries(
            ENGINE_IDS.map((engine) => [
              engine,
              engine === activeEngine
                ? { status: 'error', message }
                : prev[engine].status === 'queued' ||
                    prev[engine].status === 'running'
                  ? { status: 'idle' }
                  : prev[engine],
            ]),
          ) as AuthorEngineStates,
        )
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
                prev[engine].status === 'error'
                  ? prev[engine]
                  : { status: 'idle' },
              ]),
            ) as AuthorEngineStates,
          )
          setProgress(blankProgress())
        }
      }
    }
  }, [count, kind])

  return {
    kind,
    count,
    states,
    progress,
    running,
    setKind,
    setCount,
    run,
    cancel,
  }
}
