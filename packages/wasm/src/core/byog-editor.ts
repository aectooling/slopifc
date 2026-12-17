import type { EditValue } from '../abi/edit-values.js'
import { IfcInvalidArgumentError } from '../errors.js'
import type {
  IfcByogOptions,
  IfcByogResult,
  IfcGeometryOccurrence,
  IfcOccurrencePlacement,
  IfcReplaceGeometryRequest,
  PreparedGeometryAsset,
} from './byog.js'
import { normalizeGeometryAsset } from './byog-normalize.js'

export interface IfcByogEditor {
  placeGeometry(
    input: IfcGeometryOccurrence | readonly IfcGeometryOccurrence[],
    options?: IfcByogOptions,
  ): IfcByogResult
  replaceProductGeometry(input: IfcReplaceGeometryRequest, options?: IfcByogOptions): IfcByogResult
}
type Upload = (
  asset: PreparedGeometryAsset,
  meta: EditValue,
  rows: number,
  mode: number,
  flags: number,
  options?: IfcByogOptions,
) => IfcByogResult
const omitted: EditValue = { kind: 'omitted' }
const text = (value?: string): EditValue => (value === undefined ? omitted : { kind: 'string', value })
const ref = (expressID?: number | bigint): EditValue =>
  expressID === undefined ? omitted : { kind: 'ref', expressID }
const list = (values: readonly EditValue[]): EditValue => ({ kind: 'list', values })
const vector = (v?: readonly number[]) =>
  v === undefined ? omitted : list(v.map((value) => ({ kind: 'real64', value })))
function frame(f?: IfcOccurrencePlacement) {
  return f ? list([vector(f.position), vector(f.axis), vector(f.refDirection)]) : omitted
}
export function prepared(a: IfcGeometryOccurrence['asset']) {
  return 'kind' in a ? a : normalizeGeometryAsset(a)
}
export function byogEditor(
  upload: Upload,
  random: (n: number, supplied?: Uint8Array) => EditValue,
): IfcByogEditor {
  return {
    placeGeometry(input, options) {
      const rows: readonly IfcGeometryOccurrence[] = Array.isArray(input)
        ? input
        : [input as IfcGeometryOccurrence]
      const asset = rows[0]?.asset
      if (!asset || rows.some((r) => r.asset !== asset))
        throw new IfcInvalidArgumentError('Place occurrences of one shared asset per call')
      const meta = rows.map((r) =>
        list([
          ref(r.storeyId),
          frame(r.placement),
          text(r.ifcClass ?? 'IfcBuildingElementProxy'),
          text(r.name),
          text(r.description),
          text(r.objectType),
          text(r.tag),
          ref(r.ownerHistory),
          random(32 + 32 * (r.propertySets?.length ?? 0), r.randomBytes),
          list(
            (r.propertySets ?? []).map((s) =>
              list([text(s.name), list(s.properties.map((p) => list([text(p.name), p.value])))]),
            ),
          ),
        ]),
      )
      return upload(prepared(asset), list(meta), rows.length, 0, 0, options)
    },
    replaceProductGeometry(r, options) {
      return upload(
        prepared(r.asset),
        list([ref(r.productId), frame(r.localPlacement), ref(r.ownerHistory)]),
        1,
        1,
        (r.preserveNonBodyRepresentations === false ? 0 : 8) | (r.allowVoidedProduct ? 16 : 0),
        options,
      )
    },
  }
}
