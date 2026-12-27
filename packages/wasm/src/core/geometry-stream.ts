import type { WasmRawApi } from '../abi/raw-api.js'
import type { RawLiveStreamInfo, RawStreamStep } from '../abi/raw-api.types.js'
import { withCleanup } from '../cleanup.js'
import { isWasmInstanceFault } from '../errors.js'
import { createOwnedBatchRenderData } from '../tables/render-data.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import { refreshSources } from './geometry-options.js'
import { liveBatchReader } from './edited-geometry.js'
import type {
  IfcEditedGeometryStream,
  IfcEditedGeometryStreamStep,
  IfcEditedGeometryStreamSummary,
} from './geometry-stream.types.js'

export function freezeFrame<T extends import('./geometry-stream.types.js').IfcGeometryStreamFrame>(frame: T, verified = true): T {
  Object.freeze(frame.origin)
  Object.freeze(frame.reference)
  if (verified) refreshSources.set(frame.origin, frame)
  return Object.freeze(frame)
}

export function summaryOf(info: RawLiveStreamInfo): IfcEditedGeometryStreamSummary {
  const frame = info.hasFrame ? freezeFrame({ reference: info.reference, origin: info.origin }) : undefined
  return Object.freeze({
    revision: info.revision,
    mode: info.mode,
    topology: info.topology,
    finished: info.finished,
    products: info.products,
    windows: info.windows,
    batches: info.batches,
    renderedProducts: info.renderedProducts,
    resourceExclusions: info.resourceExclusions,
    facesAreLeaves: info.facesAreLeaves,
    closureRows: info.closureRows,
    projectedRows: info.projectedRows,
    peakBytes: info.peakBytes,
    tableBytes: info.tableBytes,
    fullWindowBytes: info.fullWindowBytes,
    deltaBytes: info.deltaBytes,
    maxWindowBytes: info.maxWindowBytes,
    cache: Object.freeze({
      preflightEnabled: info.preflightEnabled, preEnabled: info.preEnabled, enabled: info.cacheEnabled, bailedOut: info.cacheBailedOut,
      hits: info.cacheHits, misses: info.cacheMisses, evictions: info.cacheEvictions,
    }),
    frame,
  })
}

/** The native side of a stream: a scene-less live stream or a full refresh patch. */
export interface StreamSource {
  next(raw: WasmRawApi): RawStreamStep
  info(raw: WasmRawApi): RawLiveStreamInfo
  /** Release native state the stream alone holds (a full patch keeps its patch). */
  close(raw: WasmRawApi): void
}

/**
 * A synchronous stream over `source`. `detach` ends it without entering
 * WASM, for a closed or trapped instance: it keeps its last summary.
 */
export function createEditedGeometryStream(
  initialRaw: WasmRawApi,
  initialMemory: WebAssembly.Memory,
  revision: bigint,
  source: StreamSource,
  onClose: () => void,
): { stream: IfcEditedGeometryStream; detach: () => void } {
  let raw: WasmRawApi | undefined = initialRaw
  let memory: WebAssembly.Memory | undefined = initialMemory
  let notify: (() => void) | undefined = onClose
  let summary: IfcEditedGeometryStreamSummary | undefined
  try { summary = summaryOf(source.info(initialRaw)) }
  catch (error) {
    // The open fails with this error, a trap included, and returns no
    // stream. Release what the caller began, unless the instance trapped.
    if (!isWasmInstanceFault(error)) { try { source.close(initialRaw) } catch { /* Preserve the primary error. */ } }
    throw error
  }
  const detach = () => {
    raw = undefined
    memory = undefined
    const done = notify
    notify = undefined
    done?.()
  }
  const stream: IfcEditedGeometryStream = {
    revision,
    getSummary() { return summary },
    getFrame() { return summary?.frame },
    close() {
      if (!raw) return
      const active = raw
      try { summary = summaryOf(source.info(active)) } catch { /* keep the last summary */ }
      try { source.close(active) }
      finally { detach() }
    },
    pull(): IfcEditedGeometryStreamStep {
      if (!raw || !memory) return { kind: 'done' }
      const activeRaw = raw
      const activeMemory = memory
      try {
        const step = source.next(activeRaw)
        summary = summaryOf(source.info(activeRaw))
        if (step.state === 'batch') {
          const renderData = withCleanup(() => createOwnedBatchRenderData(liveBatchReader(activeRaw), activeMemory, step.batch), () => activeRaw.liveCloseBatch(step.batch))
          if (summary.frame) refreshSources.set(renderData.modelOrigin, summary.frame)
          return { kind: 'batch', renderData }
        }
        if (step.state === 'pending') return { kind: 'pending' }
        stream.close()
        return { kind: 'done' }
      } catch (error) {
        try { stream.close() } catch { /* the native close still ran */ }
        throw error
      }
    },
    next(): IteratorResult<IfcRenderData> {
      for (;;) {
        const step = stream.pull()
        if (step.kind === 'batch') return { done: false, value: step.renderData }
        if (step.kind === 'done') return { done: true, value: undefined }
      }
    },
    return() { stream.close(); return { done: true, value: undefined } },
    [Symbol.iterator]() { return stream },
    [Symbol.dispose]() { stream.close() },
  }
  return { stream, detach }
}
