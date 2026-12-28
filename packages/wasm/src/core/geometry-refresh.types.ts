import type { IfcRenderData } from '../tables/render-data.types.js'
import type { IfcEditedGeometry, IfcEditedGeometryOptions, IfcEditedGeometryStats } from './edited-geometry.types.js'

/**
 * A displayed full scene that product refresh (M6 B1) patches. Pass the
 * render options the scene was prepared with, its `modelOrigin` when it is
 * rebased (the default), and how many products it renders.
 */
export interface IfcGeometryRefreshSceneOptions extends Omit<IfcEditedGeometryOptions, keyof import('./prepare-options.types.js').RepresentationOptions | 'expressIDs' | 'entityTypes' | 'includeSubtypes' | 'maxRequestBytes'> {
  /**
   * The displayed scene's `renderData.modelOrigin` (rebase origin, metres).
   * Moves require the original array from this session's full edited
   * preparation or owned snapshot, even when the scene is unrebased.
   */
  modelOrigin?: ArrayLike<number>
  /** Rendered products of the displayed scene; enables the 5% ceiling. */
  sceneProducts?: number
  /**
   * The displayed full preparation's mapped-mesh cache run: `enabled` when
   * it ran enabled to the end, `disabled` when it ran without the cache.
   * `snapshot` registers the run the model's immutable preparation recorded
   * (its bailout included) for a scene that displays that snapshot; a full
   * edited preparation reports its run as `stats.cacheEnabled`. With
   * `unknown` a mapped change routes `admission`, unless the cache
   * preflight admits the cache and `cacheBailedOut` is `false`.
   */
  cacheState?: 'unknown' | 'enabled' | 'disabled' | 'snapshot'
  /**
   * Whether that preparation's cache bailed out (`stats.cacheBailedOut`;
   * `cacheState: 'snapshot'` takes it from the snapshot instead). The
   * bailout is a hit-rate decision taken while the scene prepared, so the
   * preflight cannot predict it. Omitted means unknown: a mapped change then
   * routes `admission` even when the preflight admits the cache, and also
   * for `cacheState: 'disabled'`, since a cache the preflight declined can
   * re-enable for shared representations and then bail.
   */
  cacheBailedOut?: boolean
  /** Cap on each frame-capture preparation's requested bytes. */
  maxRequestBytes?: number | bigint
}

export interface IfcGeometryRefreshFrame {
  /** Bounds reference in source units, zero for a fixed model origin. */
  readonly reference: readonly [number, number, number]
  /** Rebase origin in metres, equal to the scene's `modelOrigin`. */
  readonly origin: readonly [number, number, number]
  /** The product whose geometry fixed `reference`, or 0n for a fixed model origin. */
  readonly referenceProduct: bigint
  /** Only the redraw origin is known. The displayed reference was lost on copy. */
  readonly unverified?: boolean
}

/** A displayed scene record. Its revision pin is held natively until close. */
export interface IfcGeometryRefreshScene {
  readonly id: number
  /**
   * The model's owner identity. Scene and patch IDs count from 1 in every
   * model, so calls check it: another model's scene or patch is refused.
   */
  readonly owner: bigint
  /** Revision the scene shows; advanced by each published patch. */
  readonly revision: bigint
  readonly storage: bigint
  readonly flags: number
  /** Frame, options and normal mode: patches only apply to an equal key. */
  readonly preparationKey: string
  readonly frame?: IfcGeometryRefreshFrame | undefined
  readonly preflightEnabled: boolean
  readonly cacheState: 'unknown' | 'enabled' | 'disabled'
  /** The registered bailout; undefined when unknown. */
  readonly cacheBailedOut: boolean | undefined
  /** Rendered products behind the 5% ceiling, kept current by publication (0: off). */
  readonly sceneProducts: number
}

export type IfcGeometryRefreshReason =
  | 'scene_wide'
  | 'routing_budget'
  | 'product_ceiling'
  | 'admission'
  | 'index_unavailable'
  | 'unsupported'
  | 'frame'
  | 'capacity'

export interface IfcGeometryRefreshOptions {
  /** Cap on the patch preparation's requested bytes, result included. */
  maxRequestBytes?: number | bigint
  /** Rows the impact walks may visit. Default 65,536. */
  maxVisits?: number
  /** Products to re-prepare, companions included. Does not limit moves. Default 256. */
  maxProducts?: number
  /** Percent of the scene's products to re-prepare. Does not limit moves. Default 5. */
  scenePercent?: number
  /** Build the owner's reverse reference index when none is ready. Default true. */
  buildIndex?: boolean
  /**
   * `off` (default) reports `full_refresh_required`. `capped` tries a full
   * edited preparation under `fullMaxRequestBytes` (default 128 MiB) and
   * reports `stale` with reason `capacity` when that refuses, leaving the
   * displayed scene readable. `stream` begins a full patch instead
   * (`full_stream`): the whole target scene as a stream of product windows
   * in the scene's frame, every byte it holds under `fullMaxRequestBytes`.
   * Drain its `stream`, then publish the refresh to swap the scene in one
   * step, or discard it to keep the old scene.
   */
  fullRefresh?: 'off' | 'capped' | 'stream'
  fullMaxRequestBytes?: number | bigint
  /** `fullRefresh: 'stream'` only: the window cut (default 2 MiB). */
  windowBytes?: number
}

export interface IfcGeometryRefreshCounts {
  readonly changedRows: number
  readonly geometryRows: number
  readonly metadataRows: number
  readonly overlayRows: number
  readonly visits: number
  readonly affected: number
  readonly maps: number
  readonly deleted: number
  /** The reverse index was built by this call (cold). */
  readonly indexBuilt: boolean
  readonly indexBytes: number
  readonly peakBytes: number
  readonly retainedBytes: number
  readonly pagesBefore: number
  readonly pagesAfter: number
}

interface IfcGeometryRefreshBase {
  /** Owner identity of the model that refreshed it (`IfcGeometryRefreshScene.owner`). */
  readonly owner: bigint
  /** Revision the scene showed when the refresh started. */
  readonly fromRenderedRevision: bigint
  /** Revision the result describes. */
  readonly contentRevision: bigint
}

/** Absolute transforms of existing scene instances. Publish before applying. */
export interface IfcGeometryMoves extends IfcGeometryRefreshBase {
  readonly kind: 'moves'
  readonly token: number
  readonly scene: number
  readonly preparationKey: string
  /** Zero-based indices into the displayed renderData.instances table. */
  readonly rows: Uint32Array
  /** 16 column-major floats per row, in the displayed scene's frame. */
  readonly matrices: Float32Array
  readonly counts: IfcGeometryRefreshCounts
}

/** Owned geometry of the affected products in the scene's frame. */
export interface IfcGeometryPatch extends IfcGeometryRefreshBase {
  readonly kind: 'patch'
  /** Pass to publish or discard; the native patch holds the target pin. */
  readonly token: number
  /** The scene that refreshed it (`IfcGeometryRefreshScene.id`): only that scene can publish it. */
  readonly scene: number
  readonly preparationKey: string
  /** Absent when no product needs geometry (a metadata-only change). */
  readonly renderData?: IfcRenderData | undefined
  /**
   * Products the patch replaces, ascending: their old instances go. Includes
   * the companions, whose new geometry equals what the scene shows.
   */
  readonly products: readonly bigint[]
  /**
   * Map first occurrences prepared so shared meshes match the full scene,
   * closed over their own maps.
   */
  readonly companions: readonly bigint[]
  /**
   * Products whose own attributes changed outside geometry (a Name edit),
   * ascending: refresh their labels. Set on a metadata-only patch too.
   */
  readonly relabeled: readonly bigint[]
  /** Products with no geometry in the target: drop their instances and picks. */
  readonly removed: readonly bigint[]
  readonly metadataOnly: boolean
  readonly counts: IfcGeometryRefreshCounts
  readonly stats: IfcEditedGeometryStats
}

export interface IfcGeometryFullRefreshRequired extends IfcGeometryRefreshBase {
  readonly kind: 'full_refresh_required'
  readonly token: number
  readonly reason: IfcGeometryRefreshReason
  /** The row that decided a scene-wide or unsupported reason, else 0n. */
  readonly reasonID: bigint
  readonly counts: IfcGeometryRefreshCounts
}

/** `fullRefresh: 'capped'` only: a new full scene in its own frame. */
export interface IfcGeometryFullRefresh extends IfcGeometryRefreshBase {
  readonly kind: 'full'
  readonly reason: IfcGeometryRefreshReason
  readonly geometry: IfcEditedGeometry
}

/** `fullRefresh: 'capped'` only: the full preparation refused; keep the old scene, stale. */
export interface IfcGeometryRefreshStale extends IfcGeometryRefreshBase {
  readonly kind: 'stale'
  readonly reason: IfcGeometryRefreshReason
  /** The routed reason that asked for the full refresh. */
  readonly cause: IfcGeometryRefreshReason
  readonly message: string
}

/**
 * `fullRefresh: 'stream'` only: a full patch. Pull `stream` to its end,
 * then `publishGeometryRefresh` swaps the scene to the target in one step
 * (refused with `resource_limit` when a product was excluded for capacity:
 * keep the old scene, stale). `discardGeometryRefresh` cancels it at any
 * point; the old scene stays readable throughout.
 */
export interface IfcGeometryFullStream extends IfcGeometryRefreshBase {
  readonly kind: 'full_stream'
  /** Pass to publish or discard; the native patch holds the target pin. */
  readonly token: number
  readonly scene: number
  readonly preparationKey: string
  /** The routed reason that asked for the full refresh. */
  readonly reason: IfcGeometryRefreshReason
  readonly stream: import('./geometry-stream.types.js').IfcEditedGeometryStream
}

export type IfcGeometryRefresh = IfcGeometryMoves | IfcGeometryPatch | IfcGeometryFullRefreshRequired | IfcGeometryFullRefresh | IfcGeometryRefreshStale | IfcGeometryFullStream

/** A worker session's full patch: its stream is pulled one request per window. */
export interface IfcAsyncGeometryFullStream extends Omit<IfcGeometryFullStream, 'stream'> {
  readonly stream: import('./geometry-stream.types.js').IfcAsyncEditedGeometryStream
}

/** `IfcGeometryRefresh` as a session returns it. */
export type IfcAsyncGeometryRefresh = Exclude<IfcGeometryRefresh, IfcGeometryFullStream> | IfcAsyncGeometryFullStream
