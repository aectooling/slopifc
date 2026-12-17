/**
 * Worker-side harness. Every adapter supplies its engine-specific work while
 * this wrapper keeps timing, phase reporting, write-failure isolation and
 * result construction uniform.
 */

import type {
  BenchRequest,
  BenchSuccess,
  EngineId,
  Phase,
  QueryTotals,
  Timings,
  Totals,
  WriteOutcome,
  WriteTimings,
  WriteTotals,
} from './protocol'
import {
  EditCollector,
  ProductCollector,
  QueryCollector,
  SAMPLE_ROWS,
} from './workload'

export interface EngineRun {
  engineVersion: string
  schema: string
  totals: Totals
  queryTotals: QueryTotals
  /**
   * Isolated edit + save + round-trip verification step. Any exception thrown
   * inside `runWrite` is captured as `write: { ok: false, message }` without
   * discarding the completed startup and query measurements.
   */
  runWrite: () => Promise<WriteTotals>
  notes: string[]
}

export interface EngineContext {
  bytes: ArrayBuffer
  fileName: string
  /** Absolute URL of this engine's `.wasm` asset, when applicable. */
  wasmUrl?: string
  collector: ProductCollector
  queries: QueryCollector
  editProof: EditCollector
  /** Runs `body` as the named timed phase and records its wall time. */
  phase<T>(phase: Phase, body: () => T | Promise<T>): Promise<T>
  /** Signals untimed post-save verification so the live save clock stops. */
  markVerify(): void
}

export function runEngine(
  engine: EngineId,
  run: (context: EngineContext) => Promise<EngineRun>,
): void {
  self.onmessage = async (event: MessageEvent<BenchRequest>) => {
    const request = event.data
    // Read up front: an engine is free to detach the buffer while it runs.
    const byteLength = request.bytes.byteLength
    const rawTimings: Record<Phase, number> = {
      init: 0,
      parse: 0,
      extract: 0,
      point: 0,
      typeQuery: 0,
      editPrepare: 0,
      editRename: 0,
      editPset: 0,
      save: 0,
    }
    const collector = new ProductCollector(request.sampleRows || SAMPLE_ROWS)
    const queries = new QueryCollector()
    const editProof = new EditCollector()

    const context: EngineContext = {
      bytes: request.bytes,
      fileName: request.fileName,
      wasmUrl: request.wasmUrl,
      collector,
      queries,
      editProof,
      async phase(phase, body) {
        self.postMessage({ ok: 'phase', engine, phase })
        const started = performance.now()
        try {
          return await body()
        } finally {
          rawTimings[phase] = performance.now() - started
        }
      },
      markVerify() {
        self.postMessage({ ok: 'phase', engine, phase: 'verify' })
      },
    }

    try {
      const outcome = await run(context)
      const timings: Timings = {
        init: rawTimings.init,
        parse: rawTimings.parse,
        extract: rawTimings.extract,
        point: rawTimings.point,
        typeQuery: rawTimings.typeQuery,
        total: rawTimings.init + rawTimings.parse + rawTimings.extract,
      }
      const recordDigest = await collector.recordDigest()
      const queryDigest = await queries.digest()

      let write: WriteOutcome
      try {
        const writeTotals = await outcome.runWrite()
        const writeTotal =
          rawTimings.editRename + rawTimings.editPset + rawTimings.save
        const writeTimings: WriteTimings = {
          editPrepare: rawTimings.editPrepare,
          editRename: rawTimings.editRename,
          editPset: rawTimings.editPset,
          save: rawTimings.save,
          writeTotal,
          editWorkflowTotal: rawTimings.editPrepare + writeTotal,
        }
        write = {
          ok: true,
          timings: writeTimings,
          totals: writeTotals,
          editDigest: await editProof.digest(),
        }
      } catch (error) {
        write = {
          ok: false,
          message: error instanceof Error ? error.message : String(error),
        }
      }

      const result: BenchSuccess = {
        ok: true,
        engine,
        engineVersion: outcome.engineVersion,
        schema: outcome.schema,
        byteLength,
        timings,
        totals: outcome.totals,
        histogram: collector.histogram(),
        samples: collector.samples,
        recordDigest,
        queryDigest,
        queryTotals: outcome.queryTotals,
        write,
        notes: outcome.notes,
      }
      self.postMessage(result)
    } catch (error) {
      self.postMessage({
        ok: false,
        engine,
        message: error instanceof Error ? error.message : String(error),
      })
    }
  }
}
