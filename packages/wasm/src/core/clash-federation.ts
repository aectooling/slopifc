import type { ClashCallOptions } from './clash-options.js'
import type { IfcMapOperation } from './georeferencing.types.js'
import type { IfcRenderData } from '../tables/render-data.types.js'
import type { RenderDataWire } from '../snapshot/render-data-wire.js'
import type { IfcModelSession } from '../snapshot/session.types.js'

/** Private transfer between a session owner and the runtime scene. */
export interface ClashSource<Render = IfcRenderData> {
  renderData: Render
  second: Render | undefined
  digest: string
  translations: Float64Array[]
  packet: Uint8Array
  operations: readonly IfcMapOperation[]
  transform?: Float64Array
}
export type ClashWire = ClashSource<RenderDataWire>
export const clashSources = new WeakMap<IfcModelSession, (options: ClashCallOptions, alignment: 'auto' | 'local') => Promise<ClashSource>>()

// Match Zig's ASCII-only comparison. Unicode whitespace and case expansions
// can distinguish two otherwise similar CRS identifiers.
function crsKey(text: string | null | undefined) {
  return text?.replace(/^[ \t\r\n]+|[ \t\r\n]+$/g, '').replace(/[a-z]/g, c => c.toUpperCase())
}

export function alignSources(sources: ClashSource[]) {
  if (sources.every(source => !source.operations.length)) return
  const known = new Map<string, string>()
  for (const [id, source] of sources.entries()) {
    const op = source.operations[0]
    const matrix = op?.map_from_model_metres
    const unit = op?.target_metres_per_unit
    if (source.operations.length !== 1 || op?.status !== 'supported' || !op.crs || !crsKey(op.crs.name) ||
        !matrix || matrix.length !== 16 || !unit || unit <= 0 || !Number.isFinite(unit)) {
      throw new RangeError('clash: model ' + id + ' requires one supported map operation with a named CRS. Use alignment "local" for shared engineering coordinates.')
    }
    for (const field of ['name', 'geodetic_datum', 'vertical_datum', 'map_projection', 'map_zone'] as const) {
      const value = crsKey(op.crs[field])
      if (!value) continue
      if (known.has(field) && known.get(field) !== value) throw new RangeError('clash: conflicting CRS ' + field + ' in model ' + id)
      known.set(field, value)
    }
    source.transform = Float64Array.from(matrix, (value, i) => i % 4 === 3 ? value : value * unit)
    if (!source.transform.every(Number.isFinite)) throw new RangeError('clash: invalid map transform')
  }
}
