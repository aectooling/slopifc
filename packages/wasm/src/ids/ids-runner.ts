import { compileIds } from './ids-xml.js'
import type { IdsOptions, IdsReportV1 } from './ids.types.js'
import { modelReadViewAccess } from '../core/model-access.js'
import { checkOptionKeys, idsKeys } from '../core/option-keys.js'
import { createSharedFlag, raiseSharedFlag } from '../core/compare.js'

export interface IdsCall {
  program: Uint8Array
  maxFailures: number
  workBudget: bigint
  memoryLimit: number
  cancelled: boolean
  flag?: SharedArrayBuffer
}
function uint(value: number, name: string) {
  if (!Number.isInteger(value) || value < 0 || value > 0xffffffff) throw new RangeError(name)
  return value
}
export async function runIds(
  invoke: (call: IdsCall) => Promise<IdsReportV1>,
  input: string | Uint8Array,
  options: IdsOptions = {}
) {
  checkOptionKeys(options, idsKeys, 'runIds()')
  const program = typeof input === 'string' ? compileIds(input) : new Uint8Array(input)
  const work = options.workBudget ?? 0xffffffffffffffffn
  if ((typeof work === 'number' && !Number.isSafeInteger(work)) || work < 0 || work > 0xffffffffffffffffn)
    throw new RangeError('workBudget')
  const flag = options.signal && createSharedFlag()
  const call = {
    program,
    maxFailures: uint(options.maxFailures ?? 10000, 'maxFailures'),
    workBudget: BigInt(work),
    memoryLimit: uint(options.memoryLimit ?? 64 * 1024 * 1024, 'memoryLimit'),
    cancelled: options.signal?.aborted ?? false,
    ...(flag && { flag }),
  }
  const abort = () => {
    call.cancelled = true
    raiseSharedFlag(flag)
  }
  options.signal?.addEventListener('abort', abort)
  try {
    return await invoke(call)
  } finally {
    options.signal?.removeEventListener('abort', abort)
  }
}
export function dispatchIds(model: object, call: IdsCall): IdsReportV1 {
  const { raw, handle } = modelReadViewAccess(model)
  const view = raw.viewAcquire(handle)
  const flag = call.flag && new Int32Array(call.flag)
  try {
    return JSON.parse(
      raw.idsEvaluate(handle, view, call, () => call.cancelled || (!!flag && Atomics.load(flag, 0) !== 0))
    )
  } finally {
    raw.viewRelease(handle, view)
  }
}
