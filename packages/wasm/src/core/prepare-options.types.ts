/** Which representation scopes are tessellated. */
export type IfcRenderScope = 'building' | 'analytical' | 'void'

/** Physical curve sampling; existing cleanup and float32 output limits still apply. */
export interface CurveQualityOptions {
  chordErrorMetres: number
  /** Maximum angular step, in (0, pi]. Defaults to 0.1 radians. */
  maxAngleRadians?: number
  /** Per-arc segment cap, at least three. Defaults to 4096; exceeding it fails. */
  maxSegments?: number
}

/** All supplied constraints must match the same product representation. */
export interface RepresentationOptions {
  /** Whole root RepresentationIdentifier, ASCII case insensitive. */
  representation?: string
  /** Positive EXPRESS ID of the direct representation context. */
  contextId?: number | bigint
  /** Exact positive TargetScale of a geometric subcontext. */
  targetScale?: number
}

export interface RenderOptions extends RepresentationOptions {
  scopes?: readonly IfcRenderScope[]
  subtractOpenings?: boolean
  coordinateToOrigin?: boolean
  includeBounds?: boolean
  /** Include per-vertex normals. Disable for derivative-based flat shading. */
  includeNormals?: boolean
  /** Split vertices at creases over 30 degrees when normals are included. Defaults to false. */
  creaseNormals?: boolean
  /** Omit to select all IDs; an empty list selects no products. */
  expressIDs?: readonly (bigint | number)[]
  /** Union these types, then intersect with expressIDs and scopes. */
  entityTypes?: readonly string[]
  /** Includes descendants of entityTypes. Defaults to true. */
  includeSubtypes?: boolean
  /** Off by default. Strict rejects incomplete geometry and fallback output. */
  diagnostics?: 'off' | 'best_effort' | 'strict'
  /** Maximum detail records; zero retains counters only. */
  diagnosticCapacity?: number
  /** Adaptive curve sampling by default (0.5 mm chord error, 0.35 rad, 4096 segments). Pass `null` for legacy fixed-angle sampling. First choice is fixed per model; omit or repeat it to retain sampling. */
  curveQuality?: CurveQualityOptions | null
}

export interface MetadataProjection {
  entityTypes?: readonly string[]
  /** Includes descendants of `entityTypes`; with no type filter, all entities are selected. */
  includeSubtypes?: boolean
  attributes?: readonly string[]
}

export interface PrepareOptions {
  render?: false | RenderOptions
  metadata?: false | MetadataProjection
  /**
   * Build the sparse semantic relationship index. `tolerant` skips and counts
   * relationships whose required subject aggregate is omitted. Disabled by default.
   */
  semanticIndex?: boolean | 'tolerant'
}
