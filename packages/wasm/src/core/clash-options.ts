// Shared by the calling page and the engine. A worker-only page never needs
// the scene uploader, source access or the detection loop.
import type { IfcClashOptions } from './clash.types.js'
import { IfcInvalidArgumentError } from '../errors.js'
import { resolveRepresentation } from './prepare-options.js'
import { checkClashOptions } from './option-keys.js'

export type ClashCallOptions = Omit<IfcClashOptions, 'signal'> & { cancel?: Int32Array; priorWork?: number }

export function selectors(options: IfcClashOptions) {
  const a = resolveRepresentation(options.representationA, options.contextIdA, options.targetScaleA)
  const b = resolveRepresentation(options.representationB, options.contextIdB, options.targetScaleB)
  if (!a && !b) return undefined
  const key = (name?: string) => name?.replace(/[a-z]/g, c => c.toUpperCase())
  const shared = key(a?.representation) === key(b?.representation) && a?.contextId === b?.contextId && a?.targetScale === b?.targetScale
  return { a, b, shared }
}

export async function withClashCancellation<T>(
  options: IfcClashOptions,
  run: (options: ClashCallOptions) => Promise<T>,
  sourceSession = true,
): Promise<T> {
  const { signal, ...rest } = options
  checkClashOptions(rest)
  if (selectors(rest) && !sourceSession) throw new IfcInvalidArgumentError('representation selection requires a source session')
  const hasNamedExclusions =
    rest.ignoreHosted !== undefined ||
    rest.ignorePathConnected !== undefined ||
    rest.ignoreSameAssembly !== undefined ||
    rest.ignoreConnected !== undefined ||
    rest.ignoreNonPhysical !== undefined
  if (rest.exclusionFlags !== undefined && hasNamedExclusions) {
    throw new IfcInvalidArgumentError('Cannot combine exclusionFlags with ignoreHosted, ignorePathConnected, ignoreSameAssembly, ignoreConnected, or ignoreNonPhysical.')
  }
  signal?.throwIfAborted()
  const cancel =
    signal && typeof SharedArrayBuffer !== 'undefined' && globalThis.crossOriginIsolated !== false
      ? new Int32Array(new SharedArrayBuffer(4))
      : undefined
  const abort = () => {
    if (cancel) Atomics.store(cancel, 0, 1)
  }
  signal?.addEventListener('abort', abort, { once: true })
  try {
    const result = await run(cancel ? { ...rest, cancel } : rest)
    signal?.throwIfAborted()
    return result
  } finally {
    signal?.removeEventListener('abort', abort)
  }
}
