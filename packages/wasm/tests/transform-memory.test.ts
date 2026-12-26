import { readFileSync } from 'node:fs'
import { Worker as NodeWorker } from 'node:worker_threads'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { createSlopIfc, IfcInvalidArgumentError, IfcTransformError } from '../src/index.js'
import { compileSlopIfcModule, planMemoryLayout, readModuleMemoryInfo } from '../src/core/wasm-module.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const MiB = 1024 * 1024

// #145, scaled down for routine checks.
function doors(n: number, tag: string) {
  const guid = (id: number) => tag + String(id).padStart(21, '0')
  const rows = Array.from({ length: n }, (_, i) =>
    `#${100 + i}=IFCDOOR('${guid(100 + i)}',$,'Door ${i} of a file that is filled with doors',$,$,#7,$,'${tag}${i}',2100.,900.,.DOOR.,.SINGLE_SWING_LEFT.,$);`)
  return new TextEncoder().encode(`ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);
#10=IFCBUILDING('0000000000000000000010',$,'Hospital',$,$,#7,$,$,.ELEMENT.,$,$,$);#11=IFCBUILDINGSTOREY('0000000000000000000011',$,'First floor',$,$,#7,$,$,.ELEMENT.,0.);
#13=IFCRELAGGREGATES('${guid(13)}',$,$,$,#1,(#10));#14=IFCRELAGGREGATES('${guid(14)}',$,$,$,#10,(#11));
#20=IFCRELCONTAINEDINSPATIALSTRUCTURE('${guid(20)}',$,$,$,(${rows.map((_, i) => `#${100 + i}`).join()}),#11);
${rows.join('\n')}
ENDSEC;END-ISO-10303-21;`)
}

// Exercise the shipped worker entry point in a separate Node JS realm.
class WorkerBridge extends EventTarget {
  private readonly thread: NodeWorker
  constructor() {
    super()
    const entry = new URL('../dist/parser.worker.js', import.meta.url).href
    const source = `import {parentPort} from 'node:worker_threads'
      globalThis.self=globalThis
      globalThis.postMessage=(m,o)=>parentPort.postMessage(m,o?.transfer)
      await import(${JSON.stringify(entry)})
      parentPort.on('message',data=>globalThis.onmessage({data}))`
    this.thread = new NodeWorker(new URL('data:text/javascript,' + encodeURIComponent(source)))
    this.thread.on('message', (data) => this.dispatchEvent(new MessageEvent('message', { data })))
    this.thread.on('error', (error) =>
      this.dispatchEvent(Object.assign(new Event('error'), { message: error.message })),
    )
  }
  postMessage(message: unknown, transfer: ArrayBuffer[]) {
    this.thread.postMessage(message, transfer)
  }
  terminate() {
    void this.thread.terminate()
  }
}

afterEach(() => vi.unstubAllGlobals())

describe('transform memory limits (#145)', () => {
  it.each([false, true])('isolates each budget and releases both sides after failures, worker=%s', async worker => {
    if (worker) vi.stubGlobal('Worker', WorkerBridge)
    const runtime = await createSlopIfc({ wasmBinary })
    const target = await runtime.openSession(doors(1000, '1'), { worker })
    const donor = await runtime.openSession(doors(1000, '2'), { worker })
    const request = { kind: 'merge', donor } as const
    try {
      const plan = await target.planTransform(request)
      try {
        expect(plan.memoryLimitBytes).toBe(96 * MiB)
        expect(plan.outputRows).toBe(2012)
        expect(plan.scratchPeakBytes).toBeGreaterThan(3 * MiB)
        const peak = plan.scratchPeakBytes + plan.pinnedBytes
        const abort = new AbortController()
        await expect(target.planTransform(request, {
          memoryLimitBytes: 8 * MiB, signal: abort.signal, onPlanningCheckpoint: () => abort.abort(),
        })).rejects.toBeInstanceOf(IfcTransformError)
        expect(abort.signal.aborted).toBe(true)
        // Fail before donor allocation, mid-relay and during planning.
        // Repeat past the registry capacity to catch leaked plans or donor leases.
        for (const memoryLimitBytes of [1, 3 * MiB + plan.pinnedBytes + 128, ...Array<number>(9).fill(peak - 1)]) {
          await expect(target.planTransform(request, { memoryLimitBytes })).rejects.toMatchObject({
            reason: 'MemoryLimit', incomplete: false,
            message: expect.stringContaining(`Raise memoryLimitBytes (currently ${memoryLimitBytes} bytes)`),
          })
        }

        const options = { memoryLimitBytes: 256 * MiB }
        const pending = target.planTransform(request, options)
        options.memoryLimitBytes = 1
        const raised = await pending
        try {
          expect(raised.memoryLimitBytes).toBe(256 * MiB)
          expect(raised.conflict).toBeNull()
          expect(raised.outputRows).toBe(plan.outputRows)
          expect(raised.scratchPeakBytes + raised.pinnedBytes).toBeLessThanOrEqual(raised.memoryLimitBytes)
          const controller = new AbortController()
          await expect(target.writeTransform(raised, () => {}, {
            signal: controller.signal, onDonorPage: () => controller.abort(),
          })).rejects.toBeInstanceOf(IfcTransformError)
          let bytes = 0
          const result = await target.writeTransform(raised, chunk => { bytes += chunk.length })
          expect(bytes).toBe(raised.outputBytes)
          expect(result.emittedBytes).toBe(bytes)
          expect(result.scratchPeakBytes + result.pinnedBytes).toBeLessThanOrEqual(raised.memoryLimitBytes)
          expect((await target.writeTransform(plan, () => {})).digest).toBe(result.digest)
        } finally {
          await raised.release()
        }
      } finally {
        await plan.release()
      }
      await expect(target.writeTransform(plan, () => {})).rejects.toMatchObject({ reason: 'UnknownTransform' })
    } finally {
      target.dispose()
      donor.dispose()
    }
  })

  it('keeps a tight plan usable when the requested output chunk does not fit', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const large = new TextDecoder().decode(doors(1, '1')).replace('Door 0', 'D'.repeat(MiB))
    const target = await runtime.openSession(new TextEncoder().encode(large), { worker: false })
    const donor = await runtime.openSession(doors(1, '2'), { worker: false })
    try {
      const memoryLimitBytes = 3 * MiB + MiB / 2
      const plan = await target.planTransform({ kind: 'merge', donor }, { memoryLimitBytes })
      try {
        const sink = vi.fn()
        await expect(target.writeTransform(plan, sink, { chunkBytes: MiB })).rejects.toMatchObject({
          reason: 'MemoryLimit', incomplete: false, message: expect.stringContaining(String(memoryLimitBytes)),
        })
        expect(sink).not.toHaveBeenCalled()
        const receipt = await target.writeTransform(plan, sink, { chunkBytes: 65536 })
        expect(receipt.emittedBytes).toBe(plan.outputBytes)
        expect(receipt.scratchPeakBytes + receipt.pinnedBytes).toBeLessThanOrEqual(memoryLimitBytes)
      } finally {
        await plan.release()
      }
    } finally {
      target.dispose()
      donor.dispose()
    }
  })

  it('distinguishes WASM allocation failure from budget refusal', async () => {
    const wasmModule = await compileSlopIfcModule({ wasmBinary })
    const { minimumPages } = planMemoryLayout(readModuleMemoryInfo(wasmModule), undefined, undefined)
    // The model fits, but another 16 pages for the donor page cannot fit.
    const runtime = await createSlopIfc({ wasmModule, maximumMemoryPages: minimumPages + 16 })
    const target = await runtime.openSession(doors(1, '1'), { worker: false })
    const donor = await runtime.openSession(doors(1, '2'), { worker: false })
    try {
      await expect(target.planTransform({ kind: 'merge', donor })).rejects.toMatchObject({
        reason: 'OutOfMemory', message: expect.stringContaining('maximumMemoryPages'),
      })
    } finally {
      target.dispose()
      donor.dispose()
    }
  })

  it('rejects malformed limits before transfer and uses the same bounds for single-input plans', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(doors(1, '1'), { worker: false })
    const request = { kind: 'strip', profiles: ['properties'] } as const
    try {
      for (const value of [0, -1, NaN, Infinity, 1.5, 2 ** 32, Number.MAX_SAFE_INTEGER, '100', null]) {
        await expect(session.planTransform(request, { memoryLimitBytes: value as number })).rejects.toBeInstanceOf(IfcInvalidArgumentError)
      }
      await expect(session.planTransform(request, { memoryLimitBytes: 1 })).rejects.toMatchObject({ reason: 'MemoryLimit' })
      const extract = await session.planTransform({ kind: 'extract', products: [100] }, { memoryLimitBytes: MiB })
      try {
        expect(extract.conflict).toBeNull()
        expect(extract.outputRows).toBeGreaterThan(0)
      } finally {
        await extract.release()
      }
      const plan = await session.planTransform(request, { memoryLimitBytes: 0xffffffff })
      try {
        expect(plan.memoryLimitBytes).toBe(0xffffffff)
        expect((await session.writeTransform(plan, () => {})).emittedBytes).toBe(plan.outputBytes)
      } finally {
        await plan.release()
      }
    } finally {
      session.dispose()
    }
  })
})
