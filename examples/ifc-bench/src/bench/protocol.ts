/**
 * The wire contract between the page and the three engine workers.
 *
 * Every adapter implements the same requested workflow (see `workload.ts`) in
 * its own dedicated worker and returns the same result shape. The engines may
 * perform different internal work to produce that output.
 */

export type EngineId = 'slopifc' | 'ifc-lite' | 'web-ifc'

export const ENGINE_IDS: readonly EngineId[] = ['slopifc', 'ifc-lite', 'web-ifc']

export type BenchMode = 'file' | 'author'

/** The nine timed phases of the file workflow, in the order every worker runs them. */
export type Phase =
  | 'init'
  | 'parse'
  | 'extract'
  | 'point'
  | 'typeQuery'
  | 'editPrepare'
  | 'editRename'
  | 'editPset'
  | 'save'

/** Live worker status phases, including untimed post-save verification. */
export type WorkerPhase = Phase | 'verify'

export const PHASES: readonly Phase[] = [
  'init',
  'parse',
  'extract',
  'point',
  'typeQuery',
  'editPrepare',
  'editRename',
  'editPset',
  'save',
]

export const STARTUP_PHASES: readonly Phase[] = ['init', 'parse', 'extract']
export const WRITE_PHASES: readonly Phase[] = [
  'editPrepare',
  'editRename',
  'editPset',
  'save',
]

export interface BenchRequest {
  /** Transferred; the worker owns it afterwards. */
  bytes: ArrayBuffer
  fileName: string
  /**
   * Absolute URL of this engine's content-hashed `.wasm` asset. Resolved on
   * the page (where the document base is known) so each WASM worker fetches
   * its immutable `/assets/` binary from the same origin.
   */
  wasmUrl?: string
  /** How many product rows to ship back for the proof-of-work table. */
  sampleRows: number
}

export interface TypeCount {
  /** Upper-cased IFC class name, e.g. `IFCWALLSTANDARDCASE`. */
  type: string
  count: number
}

export interface SampleRow {
  expressId: number
  type: string
  globalId: string
  name: string
}

/** Startup and steady-state query timings (always present on a successful read run). */
export interface Timings {
  init: number
  parse: number
  extract: number
  point: number
  typeQuery: number
  /** Comparable startup total: init + parse + extract. */
  total: number
}

/** Edit and save timings (present when the write workflow succeeds). */
export interface WriteTimings {
  /** Preparing an editable handle from the post-query state. */
  editPrepare: number
  editRename: number
  editPset: number
  save: number
  /** Already-open edit + save total: editRename + editPset + save. */
  writeTotal: number
  /** Full post-query edit workflow: editPrepare + editRename + editPset + save. */
  editWorkflowTotal: number
}

export interface TimingStats {
  samples: number[]
  median: number
  q1: number
  q3: number
  min: number
  max: number
}

export type TimingSummary = Record<keyof Timings, TimingStats>
export type WriteTimingSummary = Record<keyof WriteTimings, TimingStats>

export interface Totals {
  /** Every entity instance in the file, however the engine counts them. */
  entities: number
  /** `IfcProduct` instances, subtypes included. */
  products: number
  /** Products with a non-empty `Name`. */
  namedProducts: number
}

export interface QueryTotals {
  /** Successful Express-ID lookups completed during the measured window. */
  pointLookups: number
  /** Exact type selections completed during the measured window. */
  typeQueries: number
  /** Entity IDs consumed across the measured type selections. */
  typeMatches: number
}

export interface QueryRateSummary {
  pointLookups: TimingStats
  typeMatches: TimingStats
}

export interface WriteTotals {
  /** Number of `IfcProduct` instances whose `Name` was updated. */
  renamedProducts: number
  /** Number of `IfcProduct` instances attached to the new shared property set. */
  psetTargets: number
  /** Number of single-value properties inside the new shared property set. */
  psetProperties: number
  /** Serialized ISO-10303-21 STEP output byte length. */
  savedByteLength: number
}

export interface WriteRateSummary {
  /** Output bytes/sec across already-open edit + save (`writeTotal`). */
  writeBytesPerSec: TimingStats
  /** Output bytes/sec across full post-query edit workflow (`editWorkflowTotal`). */
  workflowBytesPerSec: TimingStats
  /** Output bytes/sec during STEP serialization alone (`save`). */
  saveBytesPerSec: TimingStats
}

export type WriteOutcome =
  | {
      ok: true
      timings: WriteTimings
      totals: WriteTotals
      /**
       * SHA-256 over verified post-edit schema, total entity count, every
       * product's `(Express ID, GlobalId, class, Name, Description)`, and the
       * newly authored property set's identity, OwnerHistory, typed values and
       * targets.
       */
      editDigest: string
    }
  | {
      ok: false
      message: string
    }

export type WriteSummaryOutcome =
  | {
      ok: true
      timings: WriteTimingSummary
      totals: WriteTotals
      rates: WriteRateSummary
      editDigest: string
    }
  | {
      ok: false
      message: string
    }

export interface BenchSuccess {
  ok: true
  engine: EngineId
  engineVersion: string
  /** Schema the engine reported, or `''` when it exposes none. */
  schema: string
  byteLength: number
  timings: Timings
  totals: Totals
  /** Descending by count. */
  histogram: TypeCount[]
  samples: SampleRow[]
  /** SHA-256 over sorted [GlobalId, IFC class, Name] records. */
  recordDigest: string
  /** SHA-256 over every deterministic point-lookup and type-query result. */
  queryDigest: string
  queryTotals: QueryTotals
  /** Isolated write/save outcome so write failures never discard startup or query results. */
  write: WriteOutcome
  /** Anything the engine could not do exactly as specified. */
  notes: string[]
}

export interface BenchFailure {
  ok: false
  engine: EngineId
  message: string
}

export type BenchResult = BenchSuccess | BenchFailure

/** Multiple measured worker runs aggregated for presentation. */
export interface BenchSummary extends Omit<BenchSuccess, 'timings' | 'write'> {
  timings: TimingSummary
  /** Per-second rates summarized independently across measured worker runs. */
  queryRates: QueryRateSummary
  /** Write aggregation, isolated from startup and query consistency checks. */
  write: WriteSummaryOutcome
  sampleCount: number
}

/** Sent as each phase begins (including untimed `verify`), so the UI can show live progress. */
export interface PhaseMessage {
  ok: 'phase'
  engine: EngineId
  phase: WorkerPhase
}

export type WorkerMessage = PhaseMessage | BenchResult
