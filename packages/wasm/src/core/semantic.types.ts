/** Owned authored data; IDs and signed integers are decimal strings. */
export type IfcSemanticStatus = 'complete' | 'partial' | 'missing' | 'wrong_type' |
  'unsupported' | 'malformed' | 'cycle' | 'depth_limit' | 'ambiguous'

export type IfcSemanticValue =
  | { readonly kind: 'omitted' | 'derived' }
  | { readonly kind: 'integer' | 'reference' | 'enumeration'; readonly value: string }
  | { readonly kind: 'real'; readonly value: number | 'Infinity' | '-Infinity' | 'NaN' }
  | ({ readonly kind: 'string' } & ({ readonly value: string } | { readonly bytes_hex: string }))
  | { readonly kind: 'binary'; readonly bytes_hex: string; readonly bit_length: string }
  | { readonly kind: 'list'; readonly values: readonly IfcSemanticValue[] }
  | { readonly kind: 'typed'; readonly name: string; readonly values: readonly IfcSemanticValue[] }

export interface IfcSemanticNode {
  readonly express_id: string
  readonly type_name: string
  readonly status: IfcSemanticStatus
  readonly attributes: readonly { readonly name: string; readonly value: IfcSemanticValue | null }[]
  readonly children: readonly { readonly attribute: string; readonly node: IfcSemanticNode }[]
}

export interface IfcSemanticAssignment {
  readonly kind: 'property_set' | 'quantity_set' | 'material'
  readonly origin: 'occurrence' | 'type'
  readonly owner_id: string
  readonly relationship_id: string | null
  readonly type_relationship_id: string | null
  readonly definition: IfcSemanticNode
}

export interface IfcSemanticBatch {
  readonly format_version: 1
  readonly products: readonly {
    readonly express_id: string
    readonly status: IfcSemanticStatus
    readonly project: { readonly status: IfcSemanticStatus; readonly express_id: string | null }
    readonly assignments: readonly IfcSemanticAssignment[]
  }[]
  readonly project_units: readonly { readonly project_id: string; readonly assignment: IfcSemanticNode }[]
}

export interface IfcSemanticQueryOptions {
  /** Include type assignments separately with provenance; defaults to true. */
  readonly includeType?: boolean
}
