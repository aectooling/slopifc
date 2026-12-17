/**
 * M7 C1b shared admission for browser Compare
 * (`docs/plans/ifc-write-edit-m7/viewer.md`, "Two-file execution and capacity").
 *
 * One admission object is shared by a tab's workspace and its comparisons.
 * The viewer charges each resident model once (`setResident`, its committed
 * bytes including retained edit history and scenes). A comparison reserves
 * every new store's open peak before opening the first, then, before the
 * root join, rechecks against the owner's measured committed memory and
 * hands the engine the remaining pair allowance as its scratch cap. One
 * pair is admitted at a time per admission object. A
 * refusal throws `IfcCompareError` with reason `capacity_exceeded` and the
 * phase, and leaves residents and other reservations untouched.
 *
 * Caps (desktop / mobile): whole viewer 3.0 GiB / 512 MiB, comparison pair
 * 2.5 GiB / 512 MiB, comparison scene 256 / 64 MiB, and on mobile inputs of
 * at most 20 MiB each. A host can pass tighter caps.
 */
import { IfcInvalidArgumentError } from '../errors.js'
import { IfcCompareError, type IfcComparePhase } from './compare.js'

const MiB = 1024 * 1024
const GiB = 1024 * MiB

export interface IfcCompareCaps {
  readonly platform?: 'desktop' | 'mobile'
  /** Whole-viewer cap across workspace, owners, coordinator and scenes. */
  readonly viewerBytes?: number
  /** Combined cap of one comparison pair (both owners and the job). */
  readonly pairBytes?: number
  /** Largest accepted input file. */
  readonly inputBytes?: number
  /** Comparison-scene allowance inside the totals (selected geometry, C4). */
  readonly sceneBytes?: number
  /** Browser overhead reserved on admission (JS, workers, transient copies). */
  readonly overheadBytes?: number
}

export interface IfcCompareReservation {
  readonly phase: IfcComparePhase
  readonly bytes: number
  release(): void
}

export interface IfcCompareAdmissionState {
  readonly caps: Required<IfcCompareCaps>
  readonly residentBytes: number
  readonly reservedBytes: number
  readonly reservations: number
}

/**
 * Requested peak of opening `bytes` of IFC as a WASM store, source included:
 * the native single-open peak is 1.43× the source on model_1 and model_6
 * (M5 native open measurements). Measured in the worker lane.
 */
export const COMPARE_OPEN_PEAK_FACTOR = 1.45

/** Comparison scratch above the stores: the plan's ≤128 MiB (model_1) and ≤320 MiB (model_6 or mixed) targets. */
export function compareScratchEstimate(largestInputBytes: number): number {
  return largestInputBytes <= 256 * MiB ? 128 * MiB : 320 * MiB
}

export class IfcCompareAdmission {
  readonly caps: Required<IfcCompareCaps>
  readonly #resident = new Map<string, number>()
  readonly #reserved = new Set<{ phase: IfcComparePhase; bytes: number }>()
  /** Bytes of the pair being admitted (open reservations), for its scratch allowance. */
  #pairBytes = 0
  #largestInput = 0

  constructor(caps: IfcCompareCaps = {}) {
    const platform = caps.platform ?? 'desktop'
    if (platform !== 'desktop' && platform !== 'mobile') throw new IfcInvalidArgumentError('platform must be desktop or mobile')
    const mobile = platform === 'mobile'
    const pick = (value: number | undefined, fallback: number, what: string) => {
      if (value === undefined) return fallback
      if (!Number.isSafeInteger(value) || value < 0) throw new IfcInvalidArgumentError(`${what} must be a non-negative byte count`)
      return value
    }
    this.caps = {
      platform,
      viewerBytes: pick(caps.viewerBytes, mobile ? 512 * MiB : 3 * GiB, 'viewerBytes'),
      pairBytes: pick(caps.pairBytes, mobile ? 512 * MiB : 2.5 * GiB, 'pairBytes'),
      inputBytes: pick(caps.inputBytes, mobile ? 20 * MiB : Number.MAX_SAFE_INTEGER, 'inputBytes'),
      sceneBytes: pick(caps.sceneBytes, mobile ? 64 * MiB : 256 * MiB, 'sceneBytes'),
      overheadBytes: pick(caps.overheadBytes, mobile ? 32 * MiB : 128 * MiB, 'overheadBytes'),
    }
  }

  /** Charge a resident workspace model (or edit session) once, by key. */
  setResident(key: string, bytes: number): void {
    if (!Number.isSafeInteger(bytes) || bytes < 0) throw new IfcInvalidArgumentError('resident bytes must be a non-negative byte count')
    this.#resident.set(key, bytes)
  }
  clearResident(key: string): void { this.#resident.delete(key) }

  get state(): IfcCompareAdmissionState {
    return { caps: this.caps, residentBytes: this.#residentBytes(), reservedBytes: this.#reservedBytes(), reservations: this.#reserved.size }
  }

  #residentBytes(): number { let total = 0; for (const bytes of this.#resident.values()) total += bytes; return total }
  #reservedBytes(): number { let total = 0; for (const r of this.#reserved) total += r.bytes; return total }

  #reserve(phase: IfcComparePhase, bytes: number, pair: boolean, detail: string): IfcCompareReservation {
    const viewer = this.#residentBytes() + this.#reservedBytes() + this.caps.overheadBytes + bytes
    if (viewer > this.caps.viewerBytes) {
      throw new IfcCompareError('capacity_exceeded', `compare: CapacityExceeded (${detail}: whole viewer ${mib(viewer)} of ${mib(this.caps.viewerBytes)} MiB)`, { phase })
    }
    if (pair && this.#pairBytes + bytes > this.caps.pairBytes) {
      throw new IfcCompareError('capacity_exceeded', `compare: CapacityExceeded (${detail}: pair ${mib(this.#pairBytes + bytes)} of ${mib(this.caps.pairBytes)} MiB)`, { phase })
    }
    const entry = { phase, bytes }
    this.#reserved.add(entry)
    if (pair) this.#pairBytes += bytes
    let released = false
    return {
      phase, bytes,
      release: () => {
        if (released) return
        released = true
        this.#reserved.delete(entry)
        if (pair) this.#pairBytes -= bytes
      },
    }
  }

  /**
   * Reserve the open peaks of every new store before opening the first
   * (phase `admission`). Mobile refuses any input over its input cap here.
   */
  reserveOpen(inputBytes: readonly number[]): IfcCompareReservation {
    // A new pair starts its own scratch estimate.
    if (this.#reserved.size === 0) this.#largestInput = 0
    for (const bytes of inputBytes) {
      if (bytes > this.caps.inputBytes) {
        throw new IfcCompareError('capacity_exceeded', `compare: CapacityExceeded (input ${mib(bytes)} MiB over the ${this.caps.platform} ${mib(this.caps.inputBytes)} MiB input cap)`, { phase: 'admission' })
      }
      this.#largestInput = Math.max(this.#largestInput, bytes)
    }
    const bytes = inputBytes.reduce((sum, size) => sum + Math.ceil(size * COMPARE_OPEN_PEAK_FACTOR), 0)
    return this.#reserve('admission', bytes, true, 'second owner peak reserved before the first open')
  }

  /**
   * The engine's scratch cap before the root join: what the pair and the
   * whole viewer still allow, given the owner's measured `committedBytes`.
   * The pair's open reservations stay held until the comparison is released;
   * this arithmetic leaves them out of `others`, because the measurement
   * already contains the opened stores.
   */
  scratchAllowance(committedBytes: number, residentKey?: string): number {
    const others = this.#reservedBytes() - this.#pairBytes
    // A workspace owner's resident charge is inside its committed bytes.
    const owner = residentKey === undefined ? 0 : this.#resident.get(residentKey) ?? 0
    const viewer = this.caps.viewerBytes - (this.#residentBytes() - owner) - others - this.caps.overheadBytes - committedBytes
    const pair = this.caps.pairBytes - committedBytes
    return Math.max(0, Math.min(viewer, pair, compareScratchEstimate(this.#largestInput) * 2))
  }

  /** Charge the job's scratch cap (phase `root_join`). */
  reserveScratch(bytes: number): IfcCompareReservation {
    return this.#reserve('root_join', bytes, false, 'comparison scratch')
  }
}

function mib(bytes: number): string { return (bytes / MiB).toFixed(0) }

export function createCompareAdmission(caps?: IfcCompareCaps): IfcCompareAdmission {
  return new IfcCompareAdmission(caps)
}
