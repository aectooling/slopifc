import type { IfcSemanticStatus } from './semantic.types.js'

export type IfcAnalyticKind = 'axis' | 'outline' | 'prism' | 'placement' | 'box' | 'grid_axis'
export type IfcAnalyticPoint = readonly [number, number, number]
/** Exact source segment. Positive sweep follows the right-hand rule. */
export interface IfcAnalyticSegment {
  readonly type: 'line' | 'arc' | 'circle' | 'ellipse' | 'polyline'
  readonly a: IfcAnalyticPoint | null
  readonly b: IfcAnalyticPoint | null
  readonly points: readonly IfcAnalyticPoint[]
  readonly centre: IfcAnalyticPoint | null
  readonly normal: IfcAnalyticPoint | null
  readonly x_axis: IfcAnalyticPoint | null
  readonly radius: number | null
  readonly radius_y: number | null
  readonly start: number
  readonly sweep: number
}
export interface IfcAnalyticCurve {
  readonly segments: readonly IfcAnalyticSegment[]
  readonly closed: boolean
}
export interface IfcAnalyticOutline {
  readonly outer: IfcAnalyticCurve
  readonly inner: readonly IfcAnalyticCurve[]
}
export interface IfcAnalyticRecord {
  readonly kind: IfcAnalyticKind
  readonly source: 'authored' | 'derived'
  readonly source_item_id: string | null
  readonly representation_identifier: string | null
  readonly representation_type: string | null
  readonly reference: string | null
  readonly uncut: boolean
  readonly status: IfcSemanticStatus
  readonly reason: string | null
  readonly curve: IfcAnalyticCurve | null
  readonly outline: IfcAnalyticOutline | null
  readonly frame: {
    readonly origin: IfcAnalyticPoint
    readonly x_axis: IfcAnalyticPoint
    readonly y_axis: IfcAnalyticPoint
    readonly z_axis: IfcAnalyticPoint
  } | null
  readonly dimensions: IfcAnalyticPoint | null
  readonly base_elevation: number | null
  readonly height: number | null
  /** Net plan area for extrusion; surface area for polyhedron. Square metres. */
  readonly area: number | null
  readonly volume: number | null
  readonly tag: string | null
  readonly role: 'U' | 'V' | 'W' | null
  readonly same_sense: boolean | null
  /** Plane of a newly supported nonvertical/tilted extrusion profile, in world metres.
   * The profile plane can be horizontal even when the sweep is oblique. */
  readonly outline_plane?: IfcAnalyticRecord['frame']
  /** Oriented polygon faces, outer bound first with oppositely oriented holes.
   * Present only after closed-shell verification and within payload limits. */
  readonly faces?: readonly IfcAnalyticOutline[]
  /** Only true with verified, bounded faces. False means measurement-only. */
  readonly solid?: boolean
}
export interface IfcAnalyticBatch {
  readonly format_version: 1
  readonly products: readonly {
    readonly express_id: string
    readonly status: IfcSemanticStatus
    readonly records: readonly IfcAnalyticRecord[]
  }[]
}
export interface IfcAnalyticQueryOptions {
  /** Omit for all; [] selects none. */
  readonly kinds?: readonly IfcAnalyticKind[]
}
