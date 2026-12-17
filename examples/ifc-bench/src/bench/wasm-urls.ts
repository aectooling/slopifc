import slopifcWasmAsset from '~bench-wasm/slopifc.wasm?url'
import webIfcWasmAsset from '~bench-wasm/web-ifc.wasm?url'
import type { EngineId } from './protocol'

/**
 * Resolve each WASM engine's content-hashed asset URL against the page base
 * URI so dedicated workers fetch the immutable `/assets/` binary directly.
 */
export function resolveEngineWasmUrl(
  engine: EngineId,
  baseUri = document.baseURI,
): string | undefined {
  switch (engine) {
    case 'slopifc':
      return new URL(slopifcWasmAsset, baseUri).href
    case 'web-ifc':
      return new URL(webIfcWasmAsset, baseUri).href
    case 'ifc-lite':
      return undefined
  }
}
