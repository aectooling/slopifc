import type {
  IfcModelSession,
  IfcOwnedSnapshot,
  IfcRenderData,
  PrepareSnapshotPhase,
} from '@aectooling/slopifc-wasm'
import type { ViewerRenderResources } from './lib/batched-mesh-groups'
import type { SectionOutlineController } from './lib/section-outline-controller'

/** Lightweight instance identity for visibility, selection and framing. */
export type ViewerInstance = {
  key: string
  expressID: number
  entityIndex: number
  category: string
  levelExpressID: number | null
  geometryIndex: number
  instanceIndex: number
  minElevation: number
  maxElevation: number
  minX: number
  maxX: number
  minZ: number
  maxZ: number
  opacity: number
}

export type ViewerNavigationMode = 'orbit' | 'walk'
/** The five tools (spec 3.6). One is always active; Select is the rest state. */
export type ViewerTool = 'select' | 'measure' | 'section' | 'walk' | 'build'
/** Measure's option: clear spans in open space, or from a face or edge. */
export type MeasureKind = 'floating' | 'face'
export type ViewerGeometryMode = 'building' | 'rooms'

/**
 * The one rule that colours the scene (spec 3.7). Class and Material are set
 * from View or the tree's grouping; the others by the check or comparison
 * whose results are open.
 */
export type ViewerLens = 'authored' | 'class' | 'material' | 'ids' | 'clash' | 'geometry' | 'changes'

export type IfcOpenMode = 'append' | 'replace'
export type ViewerWorldOffset = readonly [number, number, number]

export type ElementRef = {
  modelId: string
  expressID: number
}

export type CropBounds = {
  centerX: number
  centerY: number
  centerZ: number
  sizeX: number
  sizeY: number
  sizeZ: number
  /** Rotation around the viewer's vertical Y axis, in radians. */
  rotationY: number
}

export type IfcStats = {
  schema: string
  entityCount: number
  meshCount: number
  triangleCount: number
  fileSize: number
  parseMs: number
  slopifcVersion: string
  retainedCpuBytes: number
}

export type ModelBounds = {
  minElevation: number
  maxElevation: number
  minX: number
  maxX: number
  minZ: number
  maxZ: number
}

export type IfcLevel = {
  expressID: number
  name: string
  /** Absolute IFC-world Z in metres, for labels and properties. */
  ifcElevation: number | null
  /** Elevation in viewer metres; null when the IFC omits it. */
  elevation: number | null
}

export type IfcRoom = {
  expressID: number
  name: string
  levelExpressID: number | null
  /** False when the IFC has a space record but no geometry the camera can frame. */
  focusable: boolean
}

export type IfcGrid = {
  expressID: number
  name: string
  axes: IfcGridAxis[]
}

export type IfcGridAxis = {
  expressID: number
  tag: string
  /** Flattened XYZ polyline points in viewer coordinates. */
  points: Float64Array
}

export type LoadedIfc = {
  name: string
  /** True while geometry batches are still streaming into the live 3D scene. */
  streaming?: boolean
  /** IFC4 session bootstrapped in the browser. */
  authored?: boolean
  sceneRenderData?: IfcRenderData
  sceneStatus?: import('./lib/geometry-refresh').GeometryRefreshStatus
  /** Products the scene installs replaced or removed since the clash store last took them; `full` when one had no product list. */
  sceneChanges?: { products: Set<number>; full: boolean }
  disposeScene?: () => void
  liveStructure?: Awaited<ReturnType<IfcModelSession['readSceneStructure']>>
  unavailableIDs?: ReadonlySet<number>
  /** Immutable source opened by this session; registered after successful load for receipt verification. */
  receiptSource?: Blob
  /** Live UI identity overrides; the render snapshot remains revision zero. */
  revision?: number
  /** Advances when a visible storey or grid name changes. */
  datumRevision?: number
  liveIdentity?: Map<number, Readonly<Record<string, string>>>
  clearPropertyCache?: () => void
  exportIdentity?: () => Promise<string>
  captureIssueSnapshot?: (box: import('three').Box3, id: string) => Promise<Uint8Array | undefined>
  performance?: import('./lib/load-performance').LoadPerformance
  /** Present when some products were partial, failed, unsupported or used a fallback. */
  coverage?: import('./lib/geometry-coverage').GeometryCoverage
  warnings?: readonly string[]
  session: IfcModelSession
  snapshot: IfcOwnedSnapshot
  instances: ViewerInstance[]
  renderResources: ViewerRenderResources
  sectionOutlines: SectionOutlineController
  categories: Map<string, number>
  rooms?: IfcRoom[]
  levels: IfcLevel[]
  grids: IfcGrid[]
  stats: IfcStats
  bounds: ModelBounds
  /** Shared translation from authored IFC world coordinates into viewer space. */
  workspaceOffset?: ViewerWorldOffset
  /** Lazy markers only for inspected diagnostics whose product has no mesh. */
  issueAnchors?: Map<number, readonly [number, number, number]>
  properties: (expressID: number) => Promise<readonly PropertySection[]>
  dispose: () => void
}

/** One independently owned IFC plus its model-scoped viewport state. */
export type ViewerModel = {
  id: string
  model: LoadedIfc
  visible: boolean
  selected: Set<number>
  hidden: Set<number>
  isolated: Set<number> | null
  sceneVersion?: number
  sceneUnavailable?: boolean
  selectedGridAxes: Set<string>
  /** Level datums picked in 3D, with grid axes, for a datum crop. */
  selectedLevels: Set<number>
}

export type PropertyRow = { name: string; value: string; detail?: string; fullValue?: string; unit?: string | null; numericContext?: { schema: string; precision: number; projectLengthUnit: string } }

export type PropertySection = {
  key: string
  title: string
  badge?: string
  rows: PropertyRow[]
}

/** Sources accepted by {@link loadIfc}; prefer File/Blob for zero main-thread copy. */
export type IfcLoadSource = File | Blob | ArrayBuffer | Uint8Array

export type IfcLoadPhase = 'fetching' | PrepareSnapshotPhase | 'scene'

/** Phase update emitted while an IFC becomes a viewer-ready scene. */
export type IfcLoadProgress = {
  performance?: import('./lib/load-performance').LoadPerformanceReport
  phase: IfcLoadPhase
  /** True once batch 1 is mounted in the viewport and remaining batches stream live. */
  streaming?: boolean
  /** Approximate position of this phase in the complete viewer pipeline. */
  progress: number
  schema?: string
  entityCount?: number
  geometryCount?: number
  instanceCount?: number
}

export type IfcLoadingState = IfcLoadProgress & {
  name: string
  fileSize: number
  startedAt: number
}
