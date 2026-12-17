/**
 * Author-from-scratch benchmark protocol, deterministic geometry generators,
 * round-trip verifier, harness and aggregation.
 *
 * Measures pure IFC creation and STEP writing speed from zero:
 * 1. **init**   — construct engine API / instantiate WASM.
 * 2. **author** — create an IFC4 model, spatial hierarchy, and N placed
 *                 `IfcBuildingElementProxy` products (extruded solids or closed
 *                 triangle meshes) with spatial containment.
 * 3. **save**   — serialize the authored model to ISO-10303-21 STEP bytes.
 *
 * Because `ifc-lite` defers STEP formatting from `author` into `save` while
 * `slopifc` and `web-ifc` write records eagerly during `author`, the headline
 * comparable metric is **author + save** (`writeTotal`).
 */

import type { ComparisonStatus } from './comparison'
import { ENGINE_IDS, type EngineId, type TimingStats } from './protocol'
import { MEASURED_RUNS, SCHEDULE, summarize } from './stats'
import { extractStepFileSchema, normalizeType, sha256Hex } from './workload'

export type AuthorWorkloadKind = 'extrusion' | 'mesh'

export type AuthorPhase = 'init' | 'author' | 'save'

/** Live author worker status phases, including untimed post-save verification. */
export type AuthorWorkerPhase = AuthorPhase | 'verify'

export const AUTHOR_PHASES: readonly AuthorPhase[] = ['init', 'author', 'save']

export interface AuthorPreset {
  kind: AuthorWorkloadKind
  label: string
  description: string
  counts: readonly number[]
  defaultCount: number
  unitLabel: string
}

export const AUTHOR_PRESETS: Record<AuthorWorkloadKind, AuthorPreset> = {
  extrusion: {
    kind: 'extrusion',
    label: 'Extruded solids',
    description:
      'Spatial tree + N placed products, each with an IfcRectangleProfileDef and IfcExtrudedAreaSolid.',
    counts: [500, 2_000, 5_000],
    defaultCount: 2_000,
    unitLabel: 'products',
  },
  mesh: {
    kind: 'mesh',
    label: 'Triangle meshes',
    description:
      'Spatial tree + N closed 502-vertex / 1,000-triangle IfcTriangulatedFaceSet products.',
    counts: [50, 200, 500],
    defaultCount: 200,
    unitLabel: 'meshes',
  },
}

/** Fixed closed bipyramid topology per authored mesh (matches write-input.mjs). */
export const AUTHOR_MESH_VERTICES = 502
export const AUTHOR_MESH_TRIANGLES = 1_000

export interface AuthorRequest {
  kind: AuthorWorkloadKind
  count: number
  wasmUrl?: string
}

export interface AuthorTimings {
  init: number
  author: number
  save: number
  /** Comparable author + write total (excludes one-time WASM init). */
  writeTotal: number
  /** Full worker workflow including init. */
  total: number
}

export interface AuthorTotals {
  products: number
  /** Total solids (extrusion) or total triangles (mesh). */
  geometryItems: number
  /** Total entities parsed back from the saved STEP file. */
  entities: number
  /** Byte length of the serialized STEP file. */
  savedByteLength: number
}

export interface AuthorSuccess {
  ok: true
  engine: EngineId
  engineVersion: string
  schema: string
  kind: AuthorWorkloadKind
  count: number
  timings: AuthorTimings
  totals: AuthorTotals
  /**
   * SHA-256 over verified IFC4 scaffold, spatial containment graph, placements,
   * finite extrusion dimensions or full closed mesh topology.
   */
  authorDigest: string
  notes: string[]
}

export interface AuthorFailure {
  ok: false
  engine: EngineId
  message: string
}

export type AuthorResult = AuthorSuccess | AuthorFailure

export interface AuthorSummary extends Omit<AuthorSuccess, 'timings'> {
  timings: Record<keyof AuthorTimings, TimingStats>
  /** Products/sec over writeTotal (author + save). */
  productsPerSec: TimingStats
  /** Output bytes/sec over writeTotal (author + save). */
  bytesPerSec: TimingStats
  sampleCount: number
}

export interface AuthorPhaseMessage {
  ok: 'phase'
  engine: EngineId
  phase: AuthorWorkerPhase
}

export type AuthorWorkerMessage = AuthorPhaseMessage | AuthorResult

export function authorProductName(index: number): string {
  return `Product ${index}`
}

export function authorPosition(index: number): [number, number, number] {
  return [index % 400, Math.floor(index / 400), 0]
}

export function authorExtrusion(index: number): [number, number, number] {
  return [2 + (index % 16) / 8, 1, 3 + (index % 8) / 4]
}

export interface AuthorMeshData {
  /** Flat XYZ coordinates (`AUTHOR_MESH_VERTICES * 3` f32-rounded values). */
  positions: Float32Array
  /** Flat 0-based triangle vertex indices (`AUTHOR_MESH_TRIANGLES * 3`). */
  indices: Uint32Array
}

/** Deterministic closed 502-vertex / 1,000-triangle bipyramid for row `index`. */
export function authorMeshData(index: number): AuthorMeshData {
  const positions = new Float32Array(AUTHOR_MESH_VERTICES * 3)
  const indices = new Uint32Array(AUTHOR_MESH_TRIANGLES * 3)
  const origin = index / 16
  const edge = 125
  const fraction = 1 / 12345
  for (let i = 0; i < 4 * edge; i += 1) {
    const step = i % edge
    const side = Math.floor(i / edge)
    const x =
      side === 0 ? step : side === 1 ? edge : side === 2 ? edge - step : 0
    const y =
      side === 0 ? 0 : side === 1 ? step : side === 2 ? edge : edge - step
    positions[i * 3] = Math.fround(origin + x * fraction)
    positions[i * 3 + 1] = Math.fround(y * fraction)
    positions[i * 3 + 2] = 0
    const next = (i + 1) % (4 * edge)
    const triBase = i * 6
    indices[triBase] = 500
    indices[triBase + 1] = i
    indices[triBase + 2] = next
    indices[triBase + 3] = 501
    indices[triBase + 4] = next
    indices[triBase + 5] = i
  }
  const cx = Math.fround(origin + (edge * fraction) / 2)
  const cy = Math.fround((edge * fraction) / 2)
  positions[500 * 3] = cx
  positions[500 * 3 + 1] = cy
  positions[500 * 3 + 2] = 1
  positions[501 * 3] = cx
  positions[501 * 3 + 1] = cy
  positions[501 * 3 + 2] = -1
  return { positions, indices }
}

function roundCoord(value: number): number {
  // Round to 1e-6 so minor STEP float formatting differences don't break digests
  // while still catching any real coordinate discrepancy.
  return Math.round(value * 1e6) / 1e6
}

function parseProductIndex(name: string): number {
  const match = /^Product (\d+)$/.exec(name)
  if (match === null) {
    throw new Error(`saved IFC has unexpected authored product name "${name}"`)
  }
  return Number(match[1])
}

function assertFinitePair(
  label: string,
  pair: readonly [number, number],
): void {
  for (const value of pair) {
    if (!Number.isFinite(value)) {
      throw new Error(`saved IFC has non-finite coordinate in ${label}: ${String(value)}`)
    }
  }
}

function assertFiniteTriple(
  label: string,
  triple: readonly [number, number, number],
): void {
  for (const value of triple) {
    if (!Number.isFinite(value)) {
      throw new Error(`saved IFC has non-finite coordinate in ${label}: ${String(value)}`)
    }
  }
}

function assertClose(
  label: string,
  actual: number,
  expected: number,
  tolerance: number,
): void {
  if (!Number.isFinite(actual) || Math.abs(actual - expected) > tolerance) {
    throw new Error(
      `saved IFC ${label} mismatch: expected ${expected}, got ${actual}`,
    )
  }
}

/**
 * Engine-independent structural STEP check for authored files. Catches
 * malformed derived attributes (such as `.*.`), missing IFC4 schema headers,
 * or broken SI unit / Body subcontext records before trusting parsed output.
 */
export function verifySavedAuthorStep(savedBytes: Uint8Array): void {
  if (extractStepFileSchema(savedBytes) !== 'IFC4') {
    throw new Error("saved authored STEP is missing FILE_SCHEMA(('IFC4'))")
  }
  const text = new TextDecoder().decode(savedBytes)
  if (/\.\*\./.test(text)) {
    throw new Error(
      'saved authored STEP contains malformed derived-attribute enum ".*." instead of "*"',
    )
  }
  const siUnitMatches = text.match(/IFCSIUNIT\s*\(\s*\*\s*,/gi) ?? []
  if (siUnitMatches.length < 4) {
    throw new Error(
      `saved authored STEP expected at least 4 IFCSIUNIT(*, ...) records, found ${siUnitMatches.length}`,
    )
  }
  if (
    !/IFCGEOMETRICREPRESENTATIONSUBCONTEXT\s*\(\s*'Body'\s*,\s*'Model'\s*,\s*\*\s*,\s*\*\s*,\s*\*\s*,\s*\*\s*,/i.test(
      text,
    )
  ) {
    throw new Error(
      'saved authored STEP is missing valid IFCGEOMETRICREPRESENTATIONSUBCONTEXT with derived "*" slots',
    )
  }
}

export interface VerifiedContainment {
  /** Express ID of this `IfcRelContainedInSpatialStructure` entity. */
  relId: number
  /** `RelatingStructure` of this relationship, or `null` if missing/malformed. */
  structureId: number | null
  /** `RelatedElements` Express IDs in this relationship, or `null` if missing/malformed. */
  productIds: readonly number[] | null
}

export interface VerifiedAuthorScaffold {
  schema: string
  projectId: number | null
  siteId: number | null
  buildingId: number | null
  storeyId: number | null
  /** Express ID of the storey's `IfcLocalPlacement` (expected parent of every product placement). */
  storeyPlacementId: number | null
  /** Whether the `Site -> Building -> Storey` placement chain has zero translation and identity orientation. */
  spatialOriginOk: boolean
  /** Every `(RelatingObject, RelatedObject)` edge from `IfcRelAggregates`. */
  aggregates: readonly (readonly [number, number])[]
  /** Whether any `IfcRelAggregates` record was malformed (missing parent or non-ref child list). */
  malformedAggregates?: boolean
  /** Per-relationship spatial containment records (`IfcRelContainedInSpatialStructure`). */
  containments: readonly VerifiedContainment[]
  /** Number of `IfcSIUnit` entities parsed back. */
  siUnitCount: number
  /** Whether a `Body` `IfcGeometricRepresentationSubContext` was parsed back. */
  hasBodySubcontext: boolean
}

/** Verify an optional Axis2Placement3D Axis/RefDirection pair is omitted or standard identity. */
export function assertIdentityAxes(
  label: string,
  axis: readonly [number, number, number] | null,
  refDirection: readonly [number, number, number] | null,
): void {
  if (axis !== null) {
    assertFiniteTriple(`${label} axis`, axis)
    const len = Math.hypot(axis[0], axis[1], axis[2])
    if (!Number.isFinite(len) || len <= 1e-9) {
      throw new Error(`saved IFC ${label} axis has zero length`)
    }
    assertClose(`${label} axis.x`, axis[0] / len, 0, 1e-5)
    assertClose(`${label} axis.y`, axis[1] / len, 0, 1e-5)
    assertClose(`${label} axis.z`, axis[2] / len, 1, 1e-5)
  }
  if (refDirection !== null) {
    assertFiniteTriple(`${label} refDirection`, refDirection)
    const len = Math.hypot(refDirection[0], refDirection[1], refDirection[2])
    if (!Number.isFinite(len) || len <= 1e-9) {
      throw new Error(`saved IFC ${label} refDirection has zero length`)
    }
    assertClose(`${label} refDirection.x`, refDirection[0] / len, 1, 1e-5)
    assertClose(`${label} refDirection.y`, refDirection[1] / len, 0, 1e-5)
    assertClose(`${label} refDirection.z`, refDirection[2] / len, 0, 1e-5)
  }
}

/** Verify an Axis2Placement2D has finite zero origin and optional identity +X RefDirection. */
export function assertIdentityAxis2d(
  label: string,
  location: readonly [number, number],
  refDirection: readonly [number, number] | null,
): void {
  assertFinitePair(`${label} location`, location)
  assertClose(`${label} location.x`, location[0], 0, 1e-5)
  assertClose(`${label} location.y`, location[1], 0, 1e-5)
  if (refDirection !== null) {
    assertFinitePair(`${label} refDirection`, refDirection)
    const len = Math.hypot(refDirection[0], refDirection[1])
    if (!Number.isFinite(len) || len <= 1e-9) {
      throw new Error(`saved IFC ${label} refDirection has zero length`)
    }
    assertClose(`${label} refDirection.x`, refDirection[0] / len, 1, 1e-5)
    assertClose(`${label} refDirection.y`, refDirection[1] / len, 0, 1e-5)
  }
}

const f32Scratch = new ArrayBuffer(4)
const f32View = new Float32Array(f32Scratch)
const u32View = new Uint32Array(f32Scratch)

/** Canonical IEEE-754 float32 bit pattern (normalizing -0 to +0). */
function f32Bits(value: number): number {
  const rounded = Math.fround(value)
  f32View[0] = rounded === 0 ? 0 : rounded
  return u32View[0]
}

function hashInt(h1: number, h2: number, value: number): [number, number] {
  const v = value | 0
  let a = Math.imul((h1 ^ v) >>> 0, 0x01000193) >>> 0
  let b = Math.imul((h2 ^ ((v + 0x9e3779b9) | 0)) >>> 0, 0x85ebca6b) >>> 0
  a = (a ^ (b >>> 13)) >>> 0
  b = (b ^ (a >>> 11)) >>> 0
  return [a, b]
}

/**
 * Collects re-parsed authored products, full geometry and spatial hierarchy
 * outside timers, validates every item against the deterministic generator,
 * and computes a canonical cross-engine SHA-256 digest.
 */
export class AuthorCollector {
  private readonly rows = new Map<string, string>()
  private readonly productIds = new Set<number>()
  private readonly productParentPlacements = new Map<number, number | null>()
  private readonly expectedIndices = new Set<number>()
  private scaffold: VerifiedAuthorScaffold | null = null
  private stepChecked = false
  private geometryItems = 0

  checkSavedStep(savedBytes: Uint8Array): void {
    verifySavedAuthorStep(savedBytes)
    this.stepChecked = true
  }

  setScaffold(scaffold: VerifiedAuthorScaffold): void {
    this.scaffold = scaffold
  }

  addExtrusion(
    expressId: number,
    name: string,
    placement: readonly [number, number, number],
    parentPlacementId: number | null,
    extrusionDirection: readonly [number, number, number],
    solidOrigin: readonly [number, number, number],
    profileOrigin: readonly [number, number],
    xDim: number,
    yDim: number,
    depth: number,
  ): void {
    const index = parseProductIndex(name)
    assertFiniteTriple(`${name} placement`, placement)
    assertFiniteTriple(`${name} extrusionDirection`, extrusionDirection)
    assertFiniteTriple(`${name} solidOrigin`, solidOrigin)
    assertFinitePair(`${name} profileOrigin`, profileOrigin)
    if (
      !Number.isFinite(xDim) ||
      !Number.isFinite(yDim) ||
      !Number.isFinite(depth) ||
      xDim <= 0 ||
      yDim <= 0 ||
      depth <= 0
    ) {
      throw new Error(
        `saved IFC extrusion ${name} has invalid dimensions (${xDim}, ${yDim}, ${depth})`,
      )
    }

    const dirLen = Math.hypot(
      extrusionDirection[0],
      extrusionDirection[1],
      extrusionDirection[2],
    )
    if (!Number.isFinite(dirLen) || dirLen <= 1e-9) {
      throw new Error(`saved IFC ${name} extrusionDirection has zero length`)
    }
    const unitDir: [number, number, number] = [
      extrusionDirection[0] / dirLen,
      extrusionDirection[1] / dirLen,
      extrusionDirection[2] / dirLen,
    ]

    const expectedPos = authorPosition(index)
    const [expectedW, expectedH, expectedD] = authorExtrusion(index)
    assertClose(`${name} placement.x`, placement[0], expectedPos[0], 1e-5)
    assertClose(`${name} placement.y`, placement[1], expectedPos[1], 1e-5)
    assertClose(`${name} placement.z`, placement[2], expectedPos[2], 1e-5)
    assertClose(`${name} extrusionDirection.x`, unitDir[0], 0, 1e-5)
    assertClose(`${name} extrusionDirection.y`, unitDir[1], 0, 1e-5)
    assertClose(`${name} extrusionDirection.z`, unitDir[2], 1, 1e-5)
    assertClose(`${name} solidOrigin.x`, solidOrigin[0], 0, 1e-5)
    assertClose(`${name} solidOrigin.y`, solidOrigin[1], 0, 1e-5)
    assertClose(`${name} solidOrigin.z`, solidOrigin[2], 0, 1e-5)
    assertClose(`${name} profileOrigin.x`, profileOrigin[0], 0, 1e-5)
    assertClose(`${name} profileOrigin.y`, profileOrigin[1], 0, 1e-5)
    assertClose(`${name} width`, xDim, expectedW, 1e-5)
    assertClose(`${name} height`, yDim, expectedH, 1e-5)
    assertClose(`${name} depth`, depth, expectedD, 1e-5)

    this.productIds.add(expressId)
    this.productParentPlacements.set(expressId, parentPlacementId)
    this.expectedIndices.add(index)
    this.geometryItems += 1
    this.rows.set(
      name,
      JSON.stringify([
        'x',
        name,
        placement.map(roundCoord),
        unitDir.map(roundCoord),
        solidOrigin.map(roundCoord),
        profileOrigin.map(roundCoord),
        [roundCoord(xDim), roundCoord(yDim), roundCoord(depth)],
      ]),
    )
  }

  addMesh(
    expressId: number,
    name: string,
    placement: readonly [number, number, number],
    parentPlacementId: number | null,
    closed: boolean | null,
    vertices: readonly (readonly [number, number, number])[],
    triangles: readonly (readonly [number, number, number])[],
    pnIndex: readonly number[] | null,
  ): void {
    const index = parseProductIndex(name)
    assertFiniteTriple(`${name} placement`, placement)
    const expectedPos = authorPosition(index)
    assertClose(`${name} placement.x`, placement[0], expectedPos[0], 1e-5)
    assertClose(`${name} placement.y`, placement[1], expectedPos[1], 1e-5)
    assertClose(`${name} placement.z`, placement[2], expectedPos[2], 1e-5)

    if (closed !== true) {
      throw new Error(
        `saved IFC mesh ${name} expected Closed=.T., got ${String(closed)}`,
      )
    }
    if (vertices.length !== AUTHOR_MESH_VERTICES) {
      throw new Error(
        `saved IFC mesh ${name} vertex count mismatch: expected ${AUTHOR_MESH_VERTICES}, got ${vertices.length}`,
      )
    }
    if (triangles.length !== AUTHOR_MESH_TRIANGLES) {
      throw new Error(
        `saved IFC mesh ${name} triangle count mismatch: expected ${AUTHOR_MESH_TRIANGLES}, got ${triangles.length}`,
      )
    }
    if (pnIndex !== null) {
      if (pnIndex.length === 0) {
        throw new Error(`saved IFC mesh ${name} has empty PnIndex`)
      }
      for (let p = 0; p < pnIndex.length; p += 1) {
        const mapped = pnIndex[p]
        if (
          !Number.isInteger(mapped) ||
          mapped < 1 ||
          mapped > vertices.length
        ) {
          throw new Error(
            `saved IFC mesh ${name} PnIndex[${p}] out of range: ${String(mapped)}`,
          )
        }
      }
    }

    const resolveVertexIndex = (raw: number, triIndex: number): number => {
      if (!Number.isInteger(raw) || raw < 1) {
        throw new Error(
          `saved IFC mesh ${name} triangle[${triIndex}] has invalid index ${String(raw)}`,
        )
      }
      if (pnIndex === null) {
        if (raw > vertices.length) {
          throw new Error(
            `saved IFC mesh ${name} triangle[${triIndex}] index ${raw} exceeds vertex count ${vertices.length}`,
          )
        }
        return raw
      }
      if (raw > pnIndex.length) {
        throw new Error(
          `saved IFC mesh ${name} triangle[${triIndex}] index ${raw} exceeds PnIndex length ${pnIndex.length}`,
        )
      }
      return pnIndex[raw - 1]
    }

    const expected = authorMeshData(index)
    let h1 = 0x811c9dc5
    let h2 = 0x243f6a88

    for (let v = 0; v < AUTHOR_MESH_VERTICES; v += 1) {
      const pt = vertices[v]
      assertFiniteTriple(`${name} vertex[${v}]`, pt)
      const ex = expected.positions[v * 3]
      const ey = expected.positions[v * 3 + 1]
      const ez = expected.positions[v * 3 + 2]
      assertClose(`${name} vertex[${v}].x`, pt[0], ex, 1e-4)
      assertClose(`${name} vertex[${v}].y`, pt[1], ey, 1e-4)
      assertClose(`${name} vertex[${v}].z`, pt[2], ez, 1e-4)
      ;[h1, h2] = hashInt(h1, h2, f32Bits(pt[0]))
      ;[h1, h2] = hashInt(h1, h2, f32Bits(pt[1]))
      ;[h1, h2] = hashInt(h1, h2, f32Bits(pt[2]))
    }

    for (let t = 0; t < AUTHOR_MESH_TRIANGLES; t += 1) {
      const rawTri = triangles[t]
      const a = resolveVertexIndex(rawTri[0], t)
      const b = resolveVertexIndex(rawTri[1], t)
      const c = resolveVertexIndex(rawTri[2], t)
      const ea = expected.indices[t * 3] + 1
      const eb = expected.indices[t * 3 + 1] + 1
      const ec = expected.indices[t * 3 + 2] + 1
      if (a !== ea || b !== eb || c !== ec) {
        throw new Error(
          `saved IFC mesh ${name} triangle[${t}] mismatch: expected (${ea},${eb},${ec}), got (${a},${b},${c})`,
        )
      }
      ;[h1, h2] = hashInt(h1, h2, a)
      ;[h1, h2] = hashInt(h1, h2, b)
      ;[h1, h2] = hashInt(h1, h2, c)
    }

    const meshSig =
      h1.toString(16).padStart(8, '0') + h2.toString(16).padStart(8, '0')

    this.productIds.add(expressId)
    this.productParentPlacements.set(expressId, parentPlacementId)
    this.expectedIndices.add(index)
    this.geometryItems += triangles.length
    this.rows.set(
      name,
      JSON.stringify([
        'm',
        name,
        placement.map(roundCoord),
        true,
        vertices.length,
        triangles.length,
        meshSig,
      ]),
    )
  }

  get productCount(): number {
    return this.rows.size
  }

  get totalGeometryItems(): number {
    return this.geometryItems
  }

  verify(kind: AuthorWorkloadKind, count: number): void {
    if (!this.stepChecked) {
      throw new Error('authored STEP scaffold check was not run')
    }
    if (this.scaffold === null) {
      throw new Error('authored verification is missing spatial scaffold proof')
    }
    const {
      schema,
      projectId,
      siteId,
      buildingId,
      storeyId,
      storeyPlacementId,
      spatialOriginOk,
      aggregates,
      malformedAggregates,
      containments,
      siUnitCount,
      hasBodySubcontext,
    } = this.scaffold

    if (normalizeType(schema) !== 'IFC4') {
      throw new Error(`saved authored IFC schema mismatch: expected IFC4, got ${schema}`)
    }
    if (
      projectId === null ||
      siteId === null ||
      buildingId === null ||
      storeyId === null
    ) {
      throw new Error(
        'saved authored IFC is missing spatial hierarchy entities (IfcProject/IfcSite/IfcBuilding/IfcBuildingStorey)',
      )
    }
    if (storeyPlacementId === null || !spatialOriginOk) {
      throw new Error(
        'saved authored IFC spatial placement chain (Site -> Building -> Storey) is missing or non-identity',
      )
    }
    if (malformedAggregates === true) {
      throw new Error('saved authored IFC has malformed IfcRelAggregates relationship')
    }
    const hasEdge = (parent: number, child: number) =>
      aggregates.some(([from, to]) => from === parent && to === child)
    if (
      aggregates.length !== 3 ||
      !hasEdge(projectId, siteId) ||
      !hasEdge(siteId, buildingId) ||
      !hasEdge(buildingId, storeyId)
    ) {
      throw new Error(
        `saved authored IFC expected exact Project -> Site -> Building -> Storey IfcRelAggregates links (3 edges), got ${aggregates.length}`,
      )
    }
    if (siUnitCount < 4) {
      throw new Error(
        `saved authored IFC expected at least 4 IfcSIUnit entities, got ${siUnitCount}`,
      )
    }
    if (!hasBodySubcontext) {
      throw new Error('saved authored IFC is missing Body IfcGeometricRepresentationSubContext')
    }

    if (this.rows.size !== count) {
      throw new Error(
        `saved IFC product count mismatch: expected ${count}, got ${this.rows.size}`,
      )
    }
    const expectedItems =
      kind === 'mesh' ? count * AUTHOR_MESH_TRIANGLES : count
    if (this.geometryItems !== expectedItems) {
      throw new Error(
        `saved IFC geometry count mismatch: expected ${expectedItems}, got ${this.geometryItems}`,
      )
    }
    for (let index = 0; index < count; index += 1) {
      const name = authorProductName(index)
      if (!this.rows.has(name) || !this.expectedIndices.has(index)) {
        throw new Error(`saved IFC is missing authored product "${name}"`)
      }
    }

    for (const [productId, parentPlacementId] of this.productParentPlacements) {
      if (parentPlacementId !== storeyPlacementId) {
        throw new Error(
          `saved authored IFC product #${productId} PlacementRelTo mismatch: expected storey placement #${storeyPlacementId}, got #${parentPlacementId ?? 'null'}`,
        )
      }
    }

    const containedSet = new Set<number>()
    for (const rel of containments) {
      if (rel.structureId === null || rel.productIds === null) {
        throw new Error(
          `saved authored IFC has malformed IfcRelContainedInSpatialStructure #${rel.relId}`,
        )
      }
      if (rel.structureId !== storeyId) {
        throw new Error(
          `saved authored IFC placed ${rel.productIds.length} product(s) in container #${rel.structureId} instead of storey #${storeyId}`,
        )
      }
      if (rel.productIds.length === 0) {
        throw new Error(
          `saved authored IFC has empty IfcRelContainedInSpatialStructure #${rel.relId}`,
        )
      }
      for (const productId of rel.productIds) {
        if (!this.productIds.has(productId)) {
          throw new Error(
            `saved authored IFC containment #${rel.relId} references unexpected entity #${productId}`,
          )
        }
        if (containedSet.has(productId)) {
          throw new Error(
            `saved authored IFC contains product #${productId} in multiple containment relationships`,
          )
        }
        containedSet.add(productId)
      }
    }
    if (
      containedSet.size !== this.productIds.size ||
      [...this.productIds].some((id) => !containedSet.has(id))
    ) {
      throw new Error(
        `saved authored IFC containment mismatch: expected all ${this.productIds.size} products in storey #${storeyId}, got ${containedSet.size}`,
      )
    }
  }

  async digest(): Promise<string> {
    const containedTotal =
      this.scaffold?.containments.reduce(
        (sum, rel) => sum + (rel.productIds?.length ?? 0),
        0,
      ) ?? 0
    const scaffoldRow = JSON.stringify([
      'scaffold',
      normalizeType(this.scaffold?.schema ?? ''),
      this.scaffold !== null &&
        this.scaffold.projectId !== null &&
        this.scaffold.siteId !== null &&
        this.scaffold.buildingId !== null &&
        this.scaffold.storeyId !== null &&
        this.scaffold.spatialOriginOk,
      this.scaffold?.hasBodySubcontext ?? false,
      containedTotal,
    ])
    const ordered = [...this.rows.entries()]
      .sort(([left], [right]) => left.localeCompare(right))
      .map(([, row]) => row)
    return sha256Hex([scaffoldRow, ...ordered].join('\n'))
  }
}

export interface AuthorEngineContext {
  kind: AuthorWorkloadKind
  count: number
  wasmUrl?: string
  collector: AuthorCollector
  phase<T>(phase: AuthorPhase, body: () => T | Promise<T>): Promise<T>
  /** Signals untimed post-save verification so the live save clock stops. */
  markVerify(): void
}

export interface AuthorEngineOutcome {
  engineVersion: string
  schema: string
  entities: number
  savedByteLength: number
  notes: string[]
}

export function runAuthorEngine(
  engine: EngineId,
  run: (context: AuthorEngineContext) => Promise<AuthorEngineOutcome>,
): void {
  self.onmessage = async (event: MessageEvent<AuthorRequest>) => {
    const request = event.data
    const timings: AuthorTimings = {
      init: 0,
      author: 0,
      save: 0,
      writeTotal: 0,
      total: 0,
    }
    const collector = new AuthorCollector()
    const context: AuthorEngineContext = {
      kind: request.kind,
      count: request.count,
      wasmUrl: request.wasmUrl,
      collector,
      async phase(phase, body) {
        self.postMessage({ ok: 'phase', engine, phase })
        const started = performance.now()
        try {
          return await body()
        } finally {
          timings[phase] = performance.now() - started
        }
      },
      markVerify() {
        self.postMessage({ ok: 'phase', engine, phase: 'verify' })
      },
    }
    try {
      const outcome = await run(context)
      collector.verify(request.kind, request.count)
      timings.writeTotal = timings.author + timings.save
      timings.total = timings.init + timings.writeTotal
      const result: AuthorSuccess = {
        ok: true,
        engine,
        engineVersion: outcome.engineVersion,
        schema: outcome.schema,
        kind: request.kind,
        count: request.count,
        timings,
        totals: {
          products: collector.productCount,
          geometryItems: collector.totalGeometryItems,
          entities: outcome.entities,
          savedByteLength: outcome.savedByteLength,
        },
        authorDigest: await collector.digest(),
        notes: outcome.notes,
      }
      self.postMessage(result)
    } catch (error) {
      self.postMessage({
        ok: false,
        engine,
        message: error instanceof Error ? error.message : String(error),
      })
    }
  }
}

const AUTHOR_TIMING_KEYS: readonly (keyof AuthorTimings)[] = [
  'init',
  'author',
  'save',
  'writeTotal',
  'total',
]

export function sameAuthorProof(
  left: Pick<AuthorSuccess, 'authorDigest' | 'totals' | 'schema' | 'kind' | 'count'>,
  right: Pick<AuthorSuccess, 'authorDigest' | 'totals' | 'schema' | 'kind' | 'count'>,
): boolean {
  return (
    left.authorDigest === right.authorDigest &&
    left.totals.products === right.totals.products &&
    left.totals.geometryItems === right.totals.geometryItems &&
    left.schema === right.schema &&
    left.kind === right.kind &&
    left.count === right.count
  )
}

export function aggregateAuthorRuns(runs: AuthorSuccess[]): AuthorSummary {
  const first = runs[0]
  if (first === undefined) throw new Error('no measured runs completed')
  if (runs.some((run) => !sameAuthorProof(first, run))) {
    throw new Error('authored output changed between measured runs')
  }

  const timings = Object.fromEntries(
    AUTHOR_TIMING_KEYS.map((key) => [
      key,
      summarize(runs.map((run) => run.timings[key])),
    ]),
  ) as Record<keyof AuthorTimings, TimingStats>

  const rate = (value: number, ms: number) => (ms > 0 ? value / (ms / 1000) : 0)

  return {
    ...first,
    timings,
    productsPerSec: summarize(
      runs.map((run) => rate(run.totals.products, run.timings.writeTotal)),
    ),
    bytesPerSec: summarize(
      runs.map((run) => rate(run.totals.savedByteLength, run.timings.writeTotal)),
    ),
    sampleCount: runs.length,
  }
}

export function assessAuthorComparison(
  progress: {
    cursor: number
    samples: Record<EngineId, readonly AuthorSuccess[]>
    warmed: Record<EngineId, boolean>
    errors: Partial<Record<EngineId, string>>
  },
  results: readonly AuthorSummary[],
): ComparisonStatus {
  if (
    progress.cursor !== SCHEDULE.length ||
    results.length !== ENGINE_IDS.length ||
    ENGINE_IDS.some(
      (engine) =>
        progress.errors[engine] !== undefined ||
        !progress.warmed[engine] ||
        progress.samples[engine].length !== MEASURED_RUNS,
    )
  ) {
    return 'incomplete'
  }

  const byEngine = ENGINE_IDS.map((engine) => ({
    engine,
    runs: progress.samples[engine],
    summaries: results.filter((result) => result.engine === engine),
  }))
  if (byEngine.some(({ summaries }) => summaries.length !== 1)) return 'incomplete'

  if (
    byEngine.some(({ engine, runs, summaries }) => {
      const summary = summaries[0]
      const writeTotals = runs.map((run) => run.timings.writeTotal)
      return (
        summary.sampleCount !== MEASURED_RUNS ||
        summary.timings.writeTotal.samples.length !== MEASURED_RUNS ||
        runs.some((run, index) => {
          const { init, author, save, writeTotal, total } = run.timings
          return (
            run.engine !== engine ||
            run.engineVersion !== summary.engineVersion ||
            !sameAuthorProof(summary, run) ||
            [init, author, save, writeTotal, total].some(
              (time) => !Number.isFinite(time) || time < 0,
            ) ||
            writeTotal !== author + save ||
            total !== init + writeTotal ||
            summary.timings.writeTotal.samples[index] !== writeTotal
          )
        }) ||
        summary.timings.writeTotal.median !== summarize(writeTotals).median
      )
    })
  ) {
    return 'inconsistent'
  }

  const summaries = byEngine.map(({ summaries }) => summaries[0])
  const digestsMatch =
    new Set(summaries.map((result) => result.authorDigest)).size === 1
  const countsMatch =
    new Set(summaries.map((result) => result.totals.products)).size === 1 &&
    new Set(summaries.map((result) => result.totals.geometryItems)).size === 1
  return digestsMatch && countsMatch ? 'matched' : 'mismatch'
}
