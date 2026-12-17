import type { EditValue } from '../abi/edit-values.js'
import type { IfcMutationOptions } from './named-editor.js'

export type IfcSourceLengthUnit = 'm' | 'mm' | 'cm' | 'dm' | 'ft' | 'in' | { readonly metresPerUnit: number }

export type IfcUpAxis = 'Y' | 'Z'

export type IfcAssetPivot = 'origin' | 'bottom-center' | 'center' | readonly [number, number, number] // in source local units, before unit scale

export interface IfcSurfaceMaterial {
  readonly name?: string
  /** Normalized [r, g, b, a] in [0, 1]. Linear RGB matches glTF 2.0 and Three.js Color(r,g,b) in create-scene.ts. */
  readonly rgba: readonly [number, number, number, number]
  /** Defaults to true -> IfcSurfaceStyle.Side = .BOTH. */
  readonly doubleSided?: boolean
}

export interface IfcGeometryPart {
  readonly name?: string
  /** Packed XYZ triples (length >= 9, length % 3 === 0). */
  readonly positions: Float32Array | Float64Array
  /** Zero-based, part-local triangle indices (length >= 3, length % 3 === 0). */
  readonly indices: Uint32Array
  /** Advisory watertight solid flag; verified by half-edge check before IFC2X3 Brep / IFC4 Closed=.T. */
  readonly closed?: boolean
  /** Optional index into asset.materials. */
  readonly materialIndex?: number
}

/** Optional scene graph node; omit nodes for single identity-placed parts. */
export interface IfcGeometryNode {
  readonly name?: string
  /** Parent index in asset.nodes, or undefined for root nodes. Flat index avoids deep recursion. */
  readonly parent?: number
  /** Indices into asset.parts emitted by this node (e.g. primitives of one glTF mesh). */
  readonly partIndices?: readonly number[]
  /** Stable instancing key (e.g. glTF mesh index). Nodes sharing a groupKey share one IfcRepresentationMap. */
  readonly groupKey?: string | number
  /** Column-major 4x4 transform in source frame (16 finite numbers). Defaults to identity. */
  readonly matrix?: Float64Array | readonly number[]
}

export type StrippedPbrChannel =
  | 'metallic'
  | 'roughness'
  | 'emissive'
  | 'transmission'
  | 'clearcoat'
  | 'ior'
  | 'specular'

export interface ImportLossReport {
  readonly sourceFormat: 'glb' | 'obj' | 'stl' | 'manifold' | 'trimesh' | 'custom'
  readonly strippedTextures: number
  readonly strippedUvSets: number
  readonly strippedVertexNormals: number
  readonly strippedVertexColors: number
  readonly strippedMorphTargets: number
  readonly strippedSkins: number
  readonly strippedAnimations: number
  readonly strippedPbrChannels: readonly StrippedPbrChannel[]
  readonly droppedNonTrianglePrimitives: number
  readonly unindexedPrimitivesSynthesized: number
  readonly degenerateTrianglesRemoved: number
  readonly nonUniformOrShearedNodesBaked: number
  readonly warnings: readonly string[]
}

/** Reusable, project-independent geometry asset in its declared local frame. */
export interface IfcGeometryAsset {
  readonly name?: string
  readonly sourceUnits: IfcSourceLengthUnit
  readonly upAxis: IfcUpAxis
  readonly pivot?: IfcAssetPivot // default: 'origin'
  readonly parts: readonly IfcGeometryPart[]
  readonly materials?: readonly IfcSurfaceMaterial[]
  readonly nodes?: readonly IfcGeometryNode[]
  readonly lossReport?: ImportLossReport
}

export interface IfcOccurrencePlacement {
  /** Storey-local translation in project length units (binary64). */
  readonly position: readonly [number, number, number]
  /** Optional rigid orientation; omit both for identity. Must be orthogonal unit vectors. */
  readonly axis?: readonly [number, number, number] // local Z
  readonly refDirection?: readonly [number, number, number] // local X
}

export interface IfcOccurrencePropertySet {
  readonly name: string
  readonly properties: readonly {
    readonly name: string
    readonly value: EditValue
  }[]
}

/** Supports any concrete IfcElement subtype (excl. IfcFeatureElementSubtraction), with IFC2X3 aliases. */
export type IfcByogClass =
  | 'IfcBuildingElementProxy'
  | 'IfcFurniture'
  | 'IfcFurnishingElement'
  | 'IfcWall'
  | 'IfcSlab'
  | 'IfcBeam'
  | 'IfcColumn'
  | 'IfcRoof'
  | 'IfcStair'
  | 'IfcRamp'
  | 'IfcRailing'
  | 'IfcCovering'
  | 'IfcMember'
  | 'IfcPlate'
  | 'IfcFooting'
  | 'IfcCurtainWall'
  | 'IfcDoor'
  | 'IfcWindow'
  | 'IfcFlowTerminal'
  | 'IfcSanitaryTerminal'
  | 'IfcLightFixture'
  | 'IfcDistributionElement'
  | 'IfcDiscreteAccessory'
  | 'IfcMechanicalFastener'
  | 'IfcTransportElement'
  | 'IfcBuildingElementPart'
  | (string & {}) // validated against live schema in Zig

export interface IfcGeometryOccurrence {
  readonly asset: IfcGeometryAsset | PreparedGeometryAsset
  readonly ifcClass?: IfcByogClass // default: 'IfcBuildingElementProxy'
  readonly storeyId: bigint | number
  readonly placement: IfcOccurrencePlacement
  readonly name: string
  readonly description?: string
  readonly objectType?: string
  readonly tag?: string
  readonly propertySets?: readonly IfcOccurrencePropertySet[]
  readonly ownerHistory?: bigint | number
  readonly randomBytes?: Uint8Array
}

export interface IfcReplaceGeometryRequest {
  readonly productId: bigint | number
  readonly asset: IfcGeometryAsset | PreparedGeometryAsset
  /** Optional local transform in product-local project units (e.g. pivot alignment to old AABB). */
  readonly localPlacement?: IfcOccurrencePlacement
  /** Preserve sibling Axis/Box/FootPrint reps (default: true). */
  readonly preserveNonBodyRepresentations?: boolean
  /** Refuse voided hosts (IfcRelVoidsElement) by default to avoid broken booleans on meshes. */
  readonly allowVoidedProduct?: boolean
  readonly ownerHistory?: bigint | number
}

export interface IfcByogOptions extends IfcMutationOptions {
  /** Detach & transfer owned ArrayBuffers across the worker boundary without structured-clone copies. */
  readonly transferBuffers?: boolean
  readonly signal?: AbortSignal
}

export interface IfcByogResult {
  readonly revision: bigint
  readonly productIds: BigUint64Array
  readonly representationMapIds: BigUint64Array
  readonly lossReport: ImportLossReport
}

export interface PreparedGeometryAsset {
  readonly kind: 'prepared-geometry'
  readonly positions: Float64Array | Float32Array
  readonly indices: Uint32Array
  readonly partOffsets: Uint32Array
  readonly partClosed: Uint8Array
  readonly partMaterials: Int32Array
  readonly materialsRgba: Float64Array
  readonly materialFlags: Uint8Array
  readonly materialNames: Uint8Array
  readonly materialNameOffsets: BigUint64Array
  readonly groupPartIndices: Uint32Array
  readonly groupPartOffsets: BigUint64Array
  readonly nodeGroupIndices: Uint32Array
  readonly nodePositions: Float64Array
  readonly nodeAxes: Float64Array
  readonly nodeRefDirections: Float64Array
  readonly nodeScales: Float64Array
  readonly nodeMirrored: Uint8Array
  readonly lossReport: ImportLossReport
}

export function importLoss(sourceFormat: ImportLossReport['sourceFormat']): ImportLossReport {
  return {
    sourceFormat,
    strippedTextures: 0,
    strippedUvSets: 0,
    strippedVertexNormals: 0,
    strippedVertexColors: 0,
    strippedMorphTargets: 0,
    strippedSkins: 0,
    strippedAnimations: 0,
    strippedPbrChannels: [],
    droppedNonTrianglePrimitives: 0,
    unindexedPrimitivesSynthesized: 0,
    degenerateTrianglesRemoved: 0,
    nonUniformOrShearedNodesBaked: 0,
    warnings: [],
  }
}
