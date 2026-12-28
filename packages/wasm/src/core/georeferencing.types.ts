/** Owned map metadata. All Express IDs are lossless decimal strings. */
export interface IfcGeoreferencing {
  readonly schema: string | null
  readonly schema_supported: boolean
  readonly matrix_layout: 'column_major'
  readonly contexts: readonly {
    readonly id: string
    readonly root_context_id: string | null
    readonly true_north: readonly [number, number] | null
  }[]
  readonly operations: readonly IfcMapOperation[]
}

export interface IfcProjectedCRS {
  readonly name: string | null
  readonly description: string | null
  readonly geodetic_datum: string | null
  readonly vertical_datum: string | null
  readonly map_projection: string | null
  readonly map_zone: string | null
  /** Null for inherited units or IFC2X3 labels. See target_metres_per_unit. */
  readonly map_unit_id: string | null
}

export interface IfcMapOperation {
  readonly id: string
  readonly operation_type: string
  readonly raw_arguments: string
  readonly source_context_id: string | null
  readonly target_crs_id: string | null
  readonly project_id: string | null
  readonly status: 'supported' | 'unsupported' | 'invalid' | 'ambiguous'
  readonly reason: string | null
  readonly crs: IfcProjectedCRS | null
  readonly parameters: {
    /** Rigid-operation fields; absent with older WASM modules, null when unused. */
    readonly first_coordinate?: number | null
    readonly second_coordinate?: number | null
    readonly height?: number | null
    readonly eastings: number | null
    readonly northings: number | null
    readonly orthogonal_height: number | null
    readonly x_axis_abscissa: number | null
    readonly x_axis_ordinate: number | null
    readonly scale: number | null
    readonly factor_x: number | null
    readonly factor_y: number | null
    readonly factor_z: number | null
  }
  readonly project_metres_per_unit: number | null
  readonly target_metres_per_unit: number | null
  /** Informational only: never apply this again after the map conversion. */
  readonly true_north: readonly [number, number] | null
  /** f64 column-major 4x4 matrix, outputs target MapUnit coordinates. */
  readonly map_from_model_units: readonly number[] | null
  /** Same output units, for absolute engineering coordinates expressed in metres. */
  readonly map_from_model_metres: readonly number[] | null
}
