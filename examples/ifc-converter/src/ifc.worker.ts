/// <reference lib="webworker" />

import {
  createSlopIfc,
  type IfcConversionResult,
  type IfcConvertOptions,
} from '@aectooling/slopifc-wasm'
import { IfcError } from '@aectooling/slopifc-wasm'
import { coverageSummary } from './coverage'

export type WorkerRequest = {
  file: File
  wasmUrl: string
  options: IfcConvertOptions
}

export type WorkerResponse =
  | { type: 'result'; result: IfcConversionResult }
  | { type: 'error'; message: string }

const worker = self as unknown as DedicatedWorkerGlobalScope

worker.onmessage = async (event: MessageEvent<WorkerRequest>) => {
  try {
    const { file, wasmUrl, options } = event.data
    const runtime = await createSlopIfc({ wasmUrl })
    const result = await runtime.convert(file, options)
    worker.postMessage({ type: 'result', result } satisfies WorkerResponse)
  } catch (reason) {
    worker.postMessage({
      type: 'error',
      message: (reason instanceof Error ? reason.message : String(reason)) +
        (reason instanceof IfcError && reason.report ? ` ${coverageSummary(reason.report, true)}` : ''),
    } satisfies WorkerResponse)
  }
}
