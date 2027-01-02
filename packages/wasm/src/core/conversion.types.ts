import type { IfcRenderScope, RenderOptions } from './prepare-options.types.js'
import type { GeometryReport } from './geometry-report.js'

export type IfcConversionFormat = 'ifc' | 'json' | 'obj' | 'step' | 'dxf' | 'glb'
export type IfcConversionScope = IfcRenderScope

export interface IfcConversionGeometryOptions extends Pick<RenderOptions, 'expressIDs' | 'entityTypes' | 'includeSubtypes'> {
  /** Defaults to `['building']`. */
  scopes?: readonly IfcConversionScope[]
  /** Defaults to `true`. */
  subtractOpenings?: boolean
  /** Off by default. Best effort permits incomplete output; strict rejects it. */
  diagnostics?: 'off' | 'best_effort' | 'strict'
  /** Maximum issue records; zero retains coverage counters only. */
  diagnosticCapacity?: number
}

export interface IfcConvertOptions {
  format: IfcConversionFormat
  /** Suggested download name. Defaults to the source stem plus the format extension. */
  outputName?: string
  /** Accepted by OBJ, STEP, DXF and GLB geometry conversions. */
  geometry?: IfcConversionGeometryOptions
  /** DXF R12 output only. Coordinate scaling does not add a units header. */
  dxf?: {
    layers?: 'class' | 'single' | 'product'
    colors?: 'item' | 'layer' | 'none'
    units?: 'model' | 'm' | 'mm'
    geometry?: 'polyface' | 'faces'
  }
  /** Geometry STEP output only. The default tries B-Rep before tessellation. */
  stepMode?: 'auto' | 'brep' | 'tessellated'
}

export interface IfcConversionResult {
  /** Owned coverage when diagnostics are enabled, also attached to conversion errors. */
  readonly report?: GeometryReport
  readonly output: {
    readonly name: string
    readonly blob: Blob
    readonly byteLength: number
  }
  /** Wavefront material file, present only for OBJ conversion. */
  readonly sidecar?: {
    readonly name: string
    readonly blob: Blob
    readonly byteLength: number
  }
  readonly stats?: {
    readonly attempted: number
    readonly exported: number
    readonly skipped: number
  }
  readonly stepMode?: 'faceted-brep' | 'tessellated'
}
