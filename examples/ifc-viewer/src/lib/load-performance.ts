import type { ViewerRenderResources } from './batched-mesh-groups'

export type LoadPerformanceReport = {
  name: string
  snapshotReadyMs?: number
  sceneBuiltMs?: number
  firstFrameMs?: number
  interactiveMs?: number
  repackMs?: number
  longTaskCount: number
  longTaskMs: number
  peakJsHeapBytes?: number
  wasmPages?: number
  snapshotBytes?: number
  gpuBufferBytes?: number
}

let sequence = 0

/** Per-load measurements. A frame is recorded only after a model mesh was drawn. */
export class LoadPerformance {
  readonly report: LoadPerformanceReport
  private readonly started = performance.now()
  private readonly prefix = `ifc-load-${++sequence}`
  private readonly marks: string[] = []
  private observer?: PerformanceObserver
  private frame?: number
  private stopped = false
  private readonly listeners = new Set<() => void>()
  private revision = 0

  constructor(name: string) {
    this.report = { name, longTaskCount: 0, longTaskMs: 0 }
    this.mark('open')
    this.sampleHeap()
    if (typeof PerformanceObserver !== 'undefined' && PerformanceObserver.supportedEntryTypes.includes('longtask')) {
      this.observer = new PerformanceObserver((list) => this.addLongTasks(list.getEntries()))
      this.observer.observe({ type: 'longtask' })
    }
  }

  subscribe = (listener: () => void) => {
    this.listeners.add(listener)
    return () => { this.listeners.delete(listener) }
  }
  getRevision = () => this.revision

  private publish() {
    this.revision++
    for (const listener of this.listeners) listener()
  }

  private mark(stage: string) {
    const name = `${this.prefix}:${stage}`
    performance.mark(name)
    this.marks.push(name)
  }

  private addLongTasks(entries: readonly PerformanceEntry[]) {
    for (const entry of entries) {
      if (entry.startTime < this.started || entry.duration <= 50) continue
      this.report.longTaskCount++
      this.report.longTaskMs += entry.duration
    }
  }

  sampleHeap() {
    const memory = (performance as Performance & { memory?: { usedJSHeapSize: number } }).memory
    if (memory) this.report.peakJsHeapBytes = Math.max(this.report.peakJsHeapBytes ?? 0, memory.usedJSHeapSize)
  }

  snapshotReady(bytes: number) {
    this.report.snapshotReadyMs = performance.now() - this.started
    this.report.snapshotBytes = bytes
    this.mark('snapshot-ready')
    this.sampleHeap()
  }

  sceneBuilt(resources: ViewerRenderResources) {
    this.report.sceneBuiltMs = performance.now() - this.started
    this.report.repackMs = resources.repackMs
    this.report.gpuBufferBytes = resources.estimatedGpuBufferBytes()
    this.mark('scene-built')
    this.sampleHeap()
  }

  setWasmPages(pages: number) {
    if (this.stopped) return
    this.report.wasmPages = pages
    this.publish()
  }

  /** Called by Three's onAfterRender, then waits for the next real browser frame. */
  rendered = (interactive = true) => {
    if (this.stopped || this.frame !== undefined || this.report.firstFrameMs !== undefined) return
    this.frame = requestAnimationFrame(() => {
      this.frame = undefined
      if (this.stopped) return
      this.report.firstFrameMs = performance.now() - this.started
      this.mark('first-frame')
      this.sampleHeap()
      if (interactive) {
        this.finishInteractive(this.report.firstFrameMs)
      } else {
        this.publish()
      }
    })
  }

  /** Record full interactivity (picking, properties, tree, levels) once progressive streaming completes. */
  markInteractive = () => {
    if (this.stopped || this.report.interactiveMs !== undefined) return
    requestAnimationFrame(() => {
      if (this.stopped || this.report.interactiveMs !== undefined) return
      const elapsed = performance.now() - this.started
      this.report.firstFrameMs ??= elapsed
      this.finishInteractive(elapsed)
    })
  }

  private finishInteractive(elapsedMs: number) {
    this.report.interactiveMs = elapsedMs
    this.mark('interactive')
    this.sampleHeap()
    this.addLongTasks(this.observer?.takeRecords() ?? [])
    this.observer?.disconnect()
    this.observer = undefined
    // Bounded, serializable diagnostics, with no retained model or buffer references.
    const previous = performance.getEntriesByName('ifc-load').slice(-15)
    performance.clearMeasures('ifc-load')
    for (const entry of previous) {
      performance.measure('ifc-load', { start: entry.startTime, duration: entry.duration, detail: (entry as PerformanceMeasure).detail })
    }
    performance.measure('ifc-load', {
      start: this.started,
      duration: this.report.firstFrameMs ?? elapsedMs,
      detail: { ...this.report },
    })
    this.publish()
  }

  dispose() {
    this.stopped = true
    if (this.frame !== undefined) cancelAnimationFrame(this.frame)
    this.observer?.disconnect()
    for (const mark of this.marks) performance.clearMarks(mark)
    this.listeners.clear()
  }
}
