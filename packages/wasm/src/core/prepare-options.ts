import { IfcInvalidArgumentError } from '../errors.js'
import { toExpressID } from './values.js'
import type {
  IfcRenderScope,
  MetadataProjection,
  PrepareOptions,
  RenderOptions,
} from './prepare-options.types.js'

export type {
  CurveQualityOptions,
  IfcRenderScope,
  MetadataProjection,
  PrepareOptions,
  RenderOptions,
} from './prepare-options.types.js'

/** Fully defaulted render options, as documented in spec section 4. */
export const DEFAULT_RENDER_OPTIONS = {
  scopes: ['building'] as readonly IfcRenderScope[],
  subtractOpenings: true,
  coordinateToOrigin: true,
  includeBounds: true,
  includeNormals: true,
  creaseNormals: false,
  includeSubtypes: true,
  diagnostics: 'off' as const,
  diagnosticCapacity: 0,
  curveQuality: {
    chordErrorMetres: 0.0005,
    maxAngleRadians: 0.35,
    maxSegments: 4096,
  } as const,
}

const VALID_SCOPES: readonly IfcRenderScope[] = ['building', 'analytical', 'void']

export function resolveRepresentation(representation?: string, contextId?: number | bigint, targetScale?: number) {
  if (representation === undefined && contextId === undefined && targetScale === undefined) return undefined
  if (representation !== undefined && (typeof representation !== 'string' || !representation.trim() || /[\0\ud800-\udfff]/u.test(representation))) {
    throw new IfcInvalidArgumentError('representation must be a nonempty Unicode identifier without NUL')
  }
  if (contextId !== undefined && (typeof contextId !== 'bigint' && !Number.isSafeInteger(contextId) || contextId <= 0 || contextId > 0xffffffffffffffffn)) {
    throw new IfcInvalidArgumentError('contextId must be a positive uint64 EXPRESS ID')
  }
  if (targetScale !== undefined && (!Number.isFinite(targetScale) || targetScale <= 0)) {
    throw new IfcInvalidArgumentError('targetScale must be positive and finite')
  }
  return {
    ...(representation === undefined ? {} : { representation }),
    ...(contextId === undefined ? {} : { contextId: BigInt(contextId) }),
    ...(targetScale === undefined ? {} : { targetScale }),
  }
}

export type ResolvedRepresentation = NonNullable<ReturnType<typeof resolveRepresentation>>

function resolveRenderOptions(options: RenderOptions) {
  if (options.creaseNormals !== undefined && typeof options.creaseNormals !== 'boolean') {
    throw new IfcInvalidArgumentError('render.creaseNormals must be boolean')
  }
  let curveQuality: { chordErrorMetres: number; maxAngleRadians: number; maxSegments: number } | null
  if (options.curveQuality === undefined) {
    curveQuality = { ...DEFAULT_RENDER_OPTIONS.curveQuality }
  } else if (options.curveQuality === null) {
    curveQuality = null
  } else {
    if (typeof options.curveQuality !== 'object') {
      throw new IfcInvalidArgumentError('curveQuality must be an options object or null')
    }
    const { chordErrorMetres, maxAngleRadians = 0.1, maxSegments = 4096 } = options.curveQuality
    if (!Number.isFinite(chordErrorMetres) || chordErrorMetres <= 0 ||
        !Number.isFinite(maxAngleRadians) || maxAngleRadians <= 0 || maxAngleRadians > Math.PI ||
        !Number.isInteger(maxSegments) || maxSegments < 3 || maxSegments > 0xffffffff) {
      throw new IfcInvalidArgumentError('invalid curve sampling error, angle or segment cap')
    }
    curveQuality = { chordErrorMetres, maxAngleRadians, maxSegments }
  }
  const diagnostics = options.diagnostics ?? DEFAULT_RENDER_OPTIONS.diagnostics
  const diagnosticCapacity = options.diagnosticCapacity ?? DEFAULT_RENDER_OPTIONS.diagnosticCapacity
  if (!['off', 'best_effort', 'strict'].includes(diagnostics) ||
      !Number.isInteger(diagnosticCapacity) || diagnosticCapacity < 0 || diagnosticCapacity > 0xffffffff ||
      (diagnostics === 'off' && diagnosticCapacity !== 0)) {
    throw new IfcInvalidArgumentError('invalid render diagnostic mode or capacity')
  }
  const scopes = options.scopes ?? DEFAULT_RENDER_OPTIONS.scopes
  if (scopes.length === 0) {
    throw new IfcInvalidArgumentError('render.scopes must not be empty')
  }
  for (const scope of scopes) {
    if (!VALID_SCOPES.includes(scope)) {
      throw new IfcInvalidArgumentError(`unknown render scope "${scope}"`)
    }
  }
  return {
    curveQuality,
    diagnostics,
    diagnosticCapacity,
    scopes: [...scopes],
    subtractOpenings:
      options.subtractOpenings ?? DEFAULT_RENDER_OPTIONS.subtractOpenings,
    coordinateToOrigin:
      options.coordinateToOrigin ?? DEFAULT_RENDER_OPTIONS.coordinateToOrigin,
    includeBounds: options.includeBounds ?? DEFAULT_RENDER_OPTIONS.includeBounds,
    includeNormals:
      options.includeNormals ?? DEFAULT_RENDER_OPTIONS.includeNormals,
    creaseNormals: options.creaseNormals ?? DEFAULT_RENDER_OPTIONS.creaseNormals,
    selector: resolveRepresentation(options.representation, options.contextId, options.targetScale),
    ...resolveGeometrySelection(options),
  }
}

export function resolveGeometrySelection(options: Pick<RenderOptions, 'expressIDs' | 'entityTypes' | 'includeSubtypes'>) {
  if (options.entityTypes !== undefined && !Array.isArray(options.entityTypes)) {
    throw new IfcInvalidArgumentError('render.entityTypes must be a list of type names')
  }
  const entityTypes = options.entityTypes === undefined ? undefined : [...options.entityTypes]
  if (entityTypes !== undefined) {
    for (const name of entityTypes) {
      if (typeof name !== 'string' || name.length === 0 || name.includes('\0')) {
        throw new IfcInvalidArgumentError('render.entityTypes must contain non-empty names without NUL')
      }
    }
  }
  const includeSubtypes = options.includeSubtypes ?? DEFAULT_RENDER_OPTIONS.includeSubtypes
  if (typeof includeSubtypes !== 'boolean') {
    throw new IfcInvalidArgumentError('render.includeSubtypes must be boolean')
  }
  return {
    expressIDs: options.expressIDs?.map(toExpressID),
    entityTypes,
    includeSubtypes,
  }
}

function resolveMetadataProjection(projection: MetadataProjection) {
  const entityTypes = [...(projection.entityTypes ?? [])]
  const attributes = [...(projection.attributes ?? [])]
  validateNames(entityTypes, 'metadata.entityTypes')
  validateNames(attributes, 'metadata.attributes')
  return {
    entityTypes,
    includeSubtypes: projection.includeSubtypes ?? false,
    attributes,
  }
}

/**
 * Apply the documented `prepare()` defaults.
 *
 * No argument prepares render data only. `metadata: {}` adds identity columns
 * for all entities. The semantic index is disabled by default. Disabling every
 * output is an error.
 */
export function resolvePrepareOptions(options: PrepareOptions = {}) {
  const render =
    options.render === false
      ? undefined
      : resolveRenderOptions(options.render ?? {})
  const metadata =
    options.metadata === undefined || options.metadata === false
      ? undefined
      : resolveMetadataProjection(options.metadata)
  const semanticIndex = options.semanticIndex ?? false
  if (
    semanticIndex !== false &&
    semanticIndex !== true &&
    semanticIndex !== 'tolerant'
  ) {
    throw new IfcInvalidArgumentError(
      'semanticIndex must be true, false, or "tolerant"',
    )
  }

  if (render === undefined && metadata === undefined && !semanticIndex) {
    throw new IfcInvalidArgumentError(
      'prepare() requires render, metadata, or the semantic index to be enabled',
    )
  }
  return { render, metadata, semanticIndex }
}

export type ResolvedPrepareOptions = ReturnType<typeof resolvePrepareOptions>

function validateNames(names: readonly string[], what: string) {
  const seen = new Set<string>()
  for (const name of names) {
    if (name.length === 0) {
      throw new IfcInvalidArgumentError(`${what} must not contain an empty name`)
    }
    // Match Zig's ASCII-only identifier comparison without locale-sensitive
    // Unicode case conversion.
    const key = name.replace(/[a-z]/g, (char) => char.toUpperCase())
    if (seen.has(key)) {
      throw new IfcInvalidArgumentError(`${what} contains duplicate "${name}"`)
    }
    seen.add(key)
  }
}
