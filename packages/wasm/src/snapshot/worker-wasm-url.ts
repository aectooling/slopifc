/** Serialize a WASM URL using the host's browser fetch base before transport. */
export function workerWasmUrl(value: URL | string | undefined): string | undefined {
  if (value === undefined) return undefined
  if (typeof value !== 'string') return value.href

  // A window's fetch base includes any <base href>. A browser worker's fetch
  // base is its own location; in Node and other non-browser hosts leave the
  // value alone, as there is no browser base to apply.
  const workerScope = (globalThis as { WorkerGlobalScope?: typeof EventTarget }).WorkerGlobalScope
  const base = typeof document !== 'undefined'
    ? document.baseURI
    : workerScope !== undefined && globalThis instanceof workerScope && typeof location !== 'undefined'
      ? location.href
      : undefined
  if (base === undefined) return value

  const resolved = new URL(value, base).href
  try {
    // Preserve absolute strings as supplied, unless a same-scheme URL such as
    // "https:parser.wasm" resolves differently against the browser base.
    if (new URL(value).href === resolved) return value
  } catch {
    // Relative URLs need the host base before they cross into the worker.
  }
  return resolved
}
