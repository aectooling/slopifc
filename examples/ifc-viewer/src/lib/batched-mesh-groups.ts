import { sceneTheme as theme } from './scene-theme'
import {
  BatchedMesh,
  Box3,
  BufferAttribute,
  BufferGeometry,
  Color,
  DataTexture,
  DoubleSide,
  FloatType,
  Group,
  InstancedMesh,
  InstancedBufferAttribute,
  InterleavedBuffer,
  InterleavedBufferAttribute,
  Matrix4,
  Mesh,
  MeshBasicMaterial,
  MeshDepthMaterial,
  RGBADepthPacking,
  MeshStandardMaterial,
  MeshToonMaterial,
  NearestFilter,
  OrthographicCamera,
  PerspectiveCamera,
  Plane,
  RedFormat,
  RGBAFormat,
  SRGBColorSpace,
  Sphere,
  StaticDrawUsage,
  Vector2,
  Vector3,
} from 'three'
import type { Camera, Intersection, Object3D, WebGLRenderer } from 'three'
import {
  INSTANCE_FLAG_HIDDEN,
  INSTANCE_FLAG_MIRRORED,
  INSTANCE_FLAG_NO_INSTANCING,
  type IfcRenderData,
  type IfcCompareProductStatus,
} from '@aectooling/slopifc-wasm'
import { viewerMaterial, type ViewerMaterial } from './material-colors'

export const OPAQUE_OPACITY_THRESHOLD = 0.999
const selectedColor = new Color(theme.selected)
const canvasColor = new Color(theme.canvas)

export function isOpaque(opacity: number) {
  return opacity >= OPAQUE_OPACITY_THRESHOLD
}

// Repeated geometry stays zero-copy in InstancedMesh. Low-reuse geometry is
// repacked into BatchedMesh to collapse thousands of draw calls.
export const INSTANCE_REUSE_THRESHOLD = 16
export const MAX_BATCH_REPACK_BYTES = 128 * 1024 * 1024
// Staying within 65,535 vertices per BatchedMesh lets Three.js allocate
// Uint16Array indices instead of Uint32Array, halving index CPU/GPU memory and
// giving each spatial chunk its own frustum-cullable bounding volume.
export const MAX_BATCHED_VERTICES_16BIT = 65_535
export const COLOR_BATCH_MATERIAL_THRESHOLD = 32
export const LARGE_SCENE_INSTANCE_THRESHOLD = 10_000
export const LARGE_SCENE_SHADOW_TRIANGLE_THRESHOLD = 2_000_000
export const STATIC_SLOT_TEX_WIDTH = 1024
const STATIC_SLOT_MAX_DIRTY_ROWS = 32
const EMPTY_U8 = new Uint8Array(0)
const EMPTY_U16 = new Uint16Array(0)
const EMPTY_U32 = new Uint32Array(0)
const EMPTY_F32 = new Float32Array(0)
const EMPTY_F64 = new Float64Array(0)
const EMPTY_U64 = new BigUint64Array(0)

const EMPTY_RENDER_DATA: IfcRenderData = {
  vertexStride: 3,
  vertexChunks: [],
  indexChunks: [],
  modelOrigin: EMPTY_F64,
  worldFromModel: EMPTY_F64,
  modelBounds: EMPTY_F32,
  geometries: {
    count: 0,
    vertexOffsets: EMPTY_U32,
    vertexCounts: EMPTY_U32,
    vertexChunkIndices: EMPTY_U32,
    indexOffsets: EMPTY_U32,
    indexCounts: EMPTY_U32,
    indexChunkIndices: EMPTY_U32,
    representationItemIDs: EMPTY_U64,
    bounds: EMPTY_F32,
  },
  instances: {
    count: 0,
    geometryIndices: EMPTY_U32,
    materialIndices: EMPTY_U32,
    entityIndices: EMPTY_U32,
    matrices: EMPTY_F32,
    flags: EMPTY_U8,
  },
  batches: {
    count: 0,
    geometryIndices: EMPTY_U32,
    materialIndices: EMPTY_U32,
    instanceOffsets: EMPTY_U32,
    instanceCounts: EMPTY_U32,
    flags: EMPTY_U8,
  },
  materials: {
    count: 0,
    rgba: EMPTY_F32,
    nameData: EMPTY_U8,
    nameOffsets: EMPTY_U32,
    name: () => undefined,
  },
  entities: {
    expressIDs: EMPTY_U64,
    typeIDs: EMPTY_U16,
  },
}

const EMPTY_COLOR_MAP: ReadonlyMap<number, string> = new Map()
const EMPTY_ID_SET: ReadonlySet<number> = new Set()

const FALLBACK_BATCH_FLAGS =
  INSTANCE_FLAG_MIRRORED | INSTANCE_FLAG_NO_INSTANCING

export type ViewerRenderMesh = BatchedMesh | InstancedMesh | Mesh

export type BatchedGeometryRef = {
  mesh: BatchedMesh
  batchedGeometryId: number
}

export type StaticGeometryRef = {
  group: ViewerStaticChunkGroup
  slot: number
  instanceIndex: number
}

/**
 * Global growable RGBA32F slot atlas shared by all static opaque chunks in a
 * model. Collapses N per-chunk materials & DataTextures into 1 shared material,
 * 1 shared ghost veil material, and 1 GPU texture with sub-row texSubImage2D
 * dirty flushing on selection/visibility updates.
 *
 * Channel layout per slot:
 * - r: linear R, or < 0 when ghosted (culled in opaque pass, kept in ghost pass)
 * - g: linear G, or < 0 when selected
 * - b: linear B, or < 0 when compare-receded (-1 - mix)
 * - a: 1 when visible, 0 when hidden (culled in vertex shader of both passes)
 */
export class StaticSlotAtlas {
  readonly width = STATIC_SLOT_TEX_WIDTH
  height: number
  data: Float32Array
  texture: DataTexture
  readonly textureUniform: { value: DataTexture }
  usedSlots = 0
  private fullUploadNeeded = true
  private readonly dirtyRows = new Set<number>()
  private readonly scratchRowData = new Float32Array(STATIC_SLOT_TEX_WIDTH * 4)
  private readonly scratchRowTexture: DataTexture
  private readonly scratchRowPos = new Vector2(0, 0)
  private disposed = false

  constructor(initialRows = 4) {
    this.height = Math.max(1, initialRows)
    this.data = new Float32Array(this.width * this.height * 4)
    this.fillDefault(0, this.width * this.height)
    this.texture = this.createDataTexture(this.data, this.height)
    this.textureUniform = { value: this.texture }
    this.scratchRowTexture = new DataTexture(
      this.scratchRowData,
      this.width,
      1,
      RGBAFormat,
      FloatType,
    )
    this.scratchRowTexture.minFilter = NearestFilter
    this.scratchRowTexture.magFilter = NearestFilter
    this.scratchRowTexture.generateMipmaps = false
  }

  private createDataTexture(data: Float32Array, height: number): DataTexture {
    const tex = new DataTexture(data, this.width, height, RGBAFormat, FloatType)
    tex.minFilter = NearestFilter
    tex.magFilter = NearestFilter
    tex.generateMipmaps = false
    tex.needsUpdate = true
    tex.name = 'viewer-static-slot-atlas'
    return tex
  }

  private fillDefault(startSlot: number, endSlot: number) {
    for (let i = startSlot; i < endSlot; i++) {
      const o = i * 4
      this.data[o] = 1
      this.data[o + 1] = 1
      this.data[o + 2] = 1
      this.data[o + 3] = 1
    }
  }

  allocate(count: number): number {
    const base = this.usedSlots
    const nextUsed = base + count
    const capacity = this.width * this.height
    if (nextUsed > capacity) {
      let nextHeight = this.height * 2
      while (this.width * nextHeight < nextUsed) nextHeight *= 2
      const nextData = new Float32Array(this.width * nextHeight * 4)
      nextData.set(this.data)
      this.data = nextData
      this.fillDefault(capacity, this.width * nextHeight)
      this.height = nextHeight
      this.texture.dispose()
      this.texture = this.createDataTexture(this.data, this.height)
      this.textureUniform.value = this.texture
      this.fullUploadNeeded = true
      this.dirtyRows.clear()
    } else if (count > 0) {
      const firstRow = base >>> 10
      const lastRow = (nextUsed - 1) >>> 10
      for (let r = firstRow; r <= lastRow; r++) this.markRowDirty(r)
    }
    this.usedSlots = nextUsed
    return base
  }

  private markRowDirty(row: number) {
    if (this.fullUploadNeeded) return
    this.dirtyRows.add(row)
    if (this.dirtyRows.size > STATIC_SLOT_MAX_DIRTY_ROWS) {
      this.fullUploadNeeded = true
      this.dirtyRows.clear()
    }
  }

  writeSlot(globalSlot: number, r: number, g: number, b: number, a: number) {
    const fr = Math.fround(r)
    const fg = Math.fround(g)
    const fb = Math.fround(b)
    const fa = Math.fround(a)
    const o = globalSlot * 4
    if (
      this.data[o] === fr
      && this.data[o + 1] === fg
      && this.data[o + 2] === fb
      && this.data[o + 3] === fa
    ) return
    this.data[o] = fr
    this.data[o + 1] = fg
    this.data[o + 2] = fb
    this.data[o + 3] = fa
    this.markRowDirty(globalSlot >>> 10)
  }

  writeSlotAlpha(globalSlot: number, a: number) {
    const fa = Math.fround(a)
    const o = globalSlot * 4 + 3
    if (this.data[o] === fa) return
    this.data[o] = fa
    this.markRowDirty(globalSlot >>> 10)
  }

  flush(renderer: WebGLRenderer) {
    if (this.disposed) return
    if (this.fullUploadNeeded) {
      this.texture.needsUpdate = true
      this.fullUploadNeeded = false
      this.dirtyRows.clear()
      return
    }
    if (this.dirtyRows.size === 0) return
    const rowStride = this.width * 4
    for (const row of this.dirtyRows) {
      const start = row * rowStride
      this.scratchRowData.set(this.data.subarray(start, start + rowStride))
      this.scratchRowPos.set(0, row)
      renderer.copyTextureToTexture(this.scratchRowTexture, this.texture, null, this.scratchRowPos)
    }
    this.dirtyRows.clear()
  }

  dispose() {
    if (this.disposed) return
    this.disposed = true
    this.dirtyRows.clear()
    this.texture.dispose()
    this.scratchRowTexture.dispose()
    this.data = EMPTY_F32
  }
}

export type ViewerStaticChunkGroup = {
  kind: 'static'
  mesh: Mesh
  /** Optional compact 12-tri/building proxy mesh sharing material & StaticSlotAtlas for distant LOD. */
  lodMesh?: Mesh
  /** True when distant screen-space proxy LOD is currently displayed instead of full mesh. */
  lodActive: boolean
  /** Representative building span (metres) used to evaluate screen-space LOD error. */
  lodRepresentativeSize: number
  /** Lazily cached world-space bounding sphere center/radius for O(1) per-frame LOD checks. */
  lodWorldCenter?: Vector3
  lodWorldRadius?: number
  /** Optional zero-copy sibling mesh sharing geometry with mesh for ghosted static slots. */
  ghostMesh?: Mesh
  material: MeshStandardMaterial
  /** Shared global slot atlas owning the RGBA32F GPU texture. */
  slotAtlas: StaticSlotAtlas
  /** Starting global slot index in slotAtlas for this chunk's local slot 0. */
  slotBase: number
  /** Slot id -> source instance index. */
  sourceInstanceIndices: number[]
  /** Per-slot vertex range in mesh.geometry.attributes.position. */
  slotVertexStarts: Uint32Array
  slotVertexCounts: Uint32Array
  /** Per-slot index range in mesh.geometry.index. */
  slotIndexStarts: Uint32Array
  slotIndexCounts: Uint32Array
  /** Per-slot currently applied vertical explode offset. */
  slotAppliedOffsets: Float32Array
  /** Optional RTC translation (dx, dy, dz) applied on mesh.matrix in Float64. */
  batchOffset?: readonly [number, number, number]
  /** When set, `position` is normalized Uint16 [0..1] mapped to tile-local `quantOrigin + u * quantScale`. */
  quantOrigin?: readonly [number, number, number]
  quantScale?: readonly [number, number, number]
  /** Persistent tile-local half-step quantization error (metres), preserved even after Float32 promotion for BVH bounds padding. */
  quantHalfStep?: readonly [number, number, number]
  colorBatched: true
  visibility: Uint8Array
  /** Per-slot ghost state (1 = ghosted, 0 = normal) for O(1) chunk mesh visibility updates. */
  ghosted: Uint8Array
  /** Count of slots currently visible (visibility[s] === 1). */
  visibleCount: number
  /** Count of slots currently drawn in opaque pass (visible && !ghosted). */
  opaqueVisibleCount: number
  /** Count of slots currently drawn in ghost veil pass (visible && ghosted). */
  ghostVisibleCount: number
  geometryCount: number
}

export type ViewerBatchedGroup = {
  kind: 'batched'
  mesh: BatchedMesh
  material: MeshStandardMaterial
  /** BatchedMesh draw id -> source instance index. */
  sourceInstanceIndices: number[]
  /** Optional RTC translation (dx, dy, dz) applied on mesh.matrix in Float64. */
  batchOffset?: readonly [number, number, number]
  /** When true, material.color stays white and per-draw colors carry authored/diagram RGB. */
  colorBatched?: boolean
  visibility: Uint8Array
  geometryCount: number
}

export type ViewerInstancedGroup = {
  kind: 'instanced'
  mesh: InstancedMesh
  material: MeshStandardMaterial
  /** Source instance indices into {@link IfcRenderData.instances}. */
  sourceInstanceIndices: number[]
  /** Compacted instance indices currently drawn (same order as GPU slots). */
  drawnInstanceIndices: number[]
  visibility: Uint8Array
  geometryCount: 1
}

export type ViewerFallbackGroup = {
  kind: 'fallback'
  mesh: Mesh
  material: MeshStandardMaterial
  instanceIndex: number
  expressID: number
  visible: boolean
  geometryCount: 1
  appearanceMaterial?: MeshStandardMaterial
}

export type ViewerRenderGroup = ViewerStaticChunkGroup | ViewerBatchedGroup | ViewerInstancedGroup | ViewerFallbackGroup

export type StreamedBatchDelta = {
  groups: ViewerRenderGroup[]
  fallbackItems: ViewerFallbackGroup[]
  newMaterials: MeshStandardMaterial[]
  newColorBatchedMaterials: MeshStandardMaterial[]
  newMaterialIndices: Map<MeshStandardMaterial, number>
  newBatchedGeometryLookup: Map<number, BatchedGeometryRef>
  newStaticGeometryLookup?: Map<number, StaticGeometryRef>
  newFallbackGeometries: Map<number, BufferGeometry>
  instanceStart: number
  instanceCount: number
  triangleCount: number
  repackedByteLength: number
  repackMs: number
}

export type StreamedRenderResourcesInit = {
  renderData: IfcRenderData
  rootMatrix?: Matrix4
  streaming?: boolean
  groups: ViewerRenderGroup[]
  fallbackItems: ViewerFallbackGroup[]
  geometries: BufferGeometry[]
  materials: Set<MeshStandardMaterial>
  colorBatchedMaterials: Set<MeshStandardMaterial>
  materialIndexByMaterial: Map<MeshStandardMaterial, number>
  batchedGeometryLookup: Map<number, BatchedGeometryRef>
  staticGeometryLookup?: Map<number, StaticGeometryRef>
  staticSlotAtlas?: StaticSlotAtlas
  repackedByteLength: number
  repackMs: number
}

type RenderBatch = {
  flags: number
  geometryIndex: number
  materialIndex: number
  instanceOffset: number
  instanceCount: number
}

export function rootTransformFromRenderData(renderData: IfcRenderData): Matrix4 {
  const worldFromModel = new Matrix4().fromArray(renderData.worldFromModel)
  const zUpToYUp = new Matrix4().makeRotationX(-Math.PI / 2)
  return zUpToYUp.multiply(worldFromModel)
}

/**
 * Combine `worldFromModel` (Float64) and `workspaceOffset` (viewer Y-up) in
 * Float64 before building the Three.js root matrix so large georeferenced
 * coordinates cancel cleanly without Float32 truncation.
 */
export function rootTransformWithOffset(
  renderData: IfcRenderData,
  workspaceOffset: readonly [number, number, number],
): Matrix4 {
  const m = renderData.worldFromModel
  // RotateX(-pi/2) maps (x, y, z) -> (x, z, -y).
  const elements: [
    number, number, number, number,
    number, number, number, number,
    number, number, number, number,
    number, number, number, number,
  ] = [
    m[0] ?? 1, m[2] ?? 0, -(m[1] ?? 0), m[3] ?? 0,
    m[4] ?? 0, m[6] ?? 0, -(m[5] ?? 0), m[7] ?? 0,
    m[8] ?? 0, m[10] ?? 0, -(m[9] ?? 0), m[11] ?? 0,
    (m[12] ?? 0) + workspaceOffset[0],
    (m[14] ?? 0) + workspaceOffset[1],
    -(m[13] ?? 0) + workspaceOffset[2],
    m[15] ?? 1,
  ]
  return new Matrix4().fromArray(elements)
}

/** World matrices used by overlays and section bounds outside the root group. */
function buildInstanceWorldMatrices(
  renderData: IfcRenderData,
  root: Matrix4,
): Float32Array {
  const baked = new Float32Array(renderData.instances.count * 16)
  const local = new Matrix4()
  const world = new Matrix4()
  for (let i = 0; i < renderData.instances.count; i++) {
    local.fromArray(renderData.instances.matrices, i * 16)
    world.multiplyMatrices(root, local)
    world.toArray(baked, i * 16)
  }
  return baked
}

// Batches share one material. Signed instance channels carry the appearance
// through visibility compaction without another attribute or texture lookup.
const instanceStyle = `
  vec3 viewerStyle = vec3(1.0);
  #ifdef USE_INSTANCING_COLOR
    viewerStyle = instanceColor.xyz;
  #endif
  #ifdef USE_BATCHING_COLOR
    viewerStyle = getBatchingColor(getIndirectIndex(gl_DrawID));
  #endif
`

/** The transparency pass owns ghost fragments, including their silhouettes. */
export function omitGhostVertices(vertexShader: string) {
  return vertexShader.replace('#include <project_vertex>', `#include <project_vertex>
    {
      ${instanceStyle}
      if (viewerStyle.r < 0.0) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
    }`)
}

function applyViewerAppearanceShader(material: MeshStandardMaterial | MeshToonMaterial) {
  material.onBeforeCompile = shader => {
    shader.uniforms.viewerCompare = material.userData.viewerCompare ??= { value: -1 }
    shader.uniforms.viewerSelected = material.userData.viewerSelected ??= { value: 0 }
    shader.uniforms.viewerCanvas = { value: canvasColor }
    shader.uniforms.viewerYellow = { value: selectedColor }
    shader.vertexShader = omitGhostVertices(shader.vertexShader)
      .replace('#include <color_pars_vertex>', `#include <color_pars_vertex>
        uniform float viewerCompare, viewerSelected;
        varying float vCompare, vSelected;`)
      .replace('#include <color_vertex>', `#include <color_vertex>
        ${instanceStyle}
        vCompare = viewerCompare;
        vSelected = viewerSelected;
        #if defined(USE_INSTANCING_COLOR) || defined(USE_BATCHING_COLOR)
          if (viewerStyle.g < 0.0) vSelected = 1.0;
          if (viewerStyle.b < 0.0) {
            vCompare = -viewerStyle.b - 1.0;
            vColor.xyz = vec3(1.0);
          }
        #endif`)
    shader.fragmentShader = shader.fragmentShader
      .replace('#include <color_pars_fragment>', `#include <color_pars_fragment>
        layout(location = 1) out highp vec4 viewerNormal;
        uniform vec3 viewerCanvas, viewerYellow;
        varying float vCompare, vSelected;`)
      .replace('#include <opaque_fragment>', `#include <opaque_fragment>
        if (vCompare >= 0.0) {
          float grey = dot(gl_FragColor.rgb, vec3(0.2126, 0.7152, 0.0722));
          if (vCompare == 0.0) grey *= ${theme.compare.darken};
          gl_FragColor.rgb = mix(vec3(grey), viewerCanvas, vCompare);
        }
        if (vSelected > 0.5) gl_FragColor = vec4(viewerYellow, 1.0);
        viewerNormal = vec4(normalize(normal) * 0.5 + 0.5, 1.0);`)
  }
  material.customProgramCacheKey = () => 'viewer-appearance-mrt'
}

/**
 * Single-draw static chunk shader: reads per-slot RGB, signed appearance
 * channels, and alpha visibility from the shared global RGBA32F slot atlas
 * indexed by per-vertex `aSlot`, collapsing thousands of chunks into 1 shared
 * material and 1 GPU texture.
 */
function applyStaticChunkShader(material: MeshStandardMaterial | MeshToonMaterial) {
  material.onBeforeCompile = shader => {
    shader.uniforms.viewerSlotTex = material.userData.viewerSlotTex
    shader.uniforms.viewerCompare = material.userData.viewerCompare ??= { value: -1 }
    shader.uniforms.viewerSelected = material.userData.viewerSelected ??= { value: 0 }
    shader.uniforms.viewerCanvas = { value: canvasColor }
    shader.uniforms.viewerYellow = { value: selectedColor }
    shader.vertexShader = shader.vertexShader
      .replace('#include <color_pars_vertex>', `#include <color_pars_vertex>
        attribute float aSlot;
        uniform highp sampler2D viewerSlotTex;
        uniform float viewerCompare, viewerSelected;
        varying float vCompare, vSelected;
        varying vec3 vStaticColor;`)
      .replace('#include <color_vertex>', `#include <color_vertex>
        int viewerSlotIdx = int(aSlot + 0.5);
        int viewerSlotW = textureSize(viewerSlotTex, 0).x;
        vec4 viewerSlot = texelFetch(viewerSlotTex, ivec2(viewerSlotIdx % viewerSlotW, viewerSlotIdx / viewerSlotW), 0);
        vStaticColor = viewerSlot.rgb;
        vCompare = viewerCompare;
        vSelected = viewerSelected;
        if (viewerSlot.g < 0.0) vSelected = 1.0;
        if (viewerSlot.b < 0.0) {
          vCompare = -viewerSlot.b - 1.0;
          vStaticColor = vec3(1.0);
        }`)
      .replace('#include <project_vertex>', `#include <project_vertex>
        if (viewerSlot.r < 0.0 || viewerSlot.a < 0.5) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);`)
    shader.fragmentShader = shader.fragmentShader
      .replace('#include <color_pars_fragment>', `#include <color_pars_fragment>
        layout(location = 1) out highp vec4 viewerNormal;
        uniform vec3 viewerCanvas, viewerYellow;
        varying float vCompare, vSelected;
        varying vec3 vStaticColor;`)
      .replace('#include <color_fragment>', `#include <color_fragment>
        diffuseColor.rgb *= vStaticColor;`)
      .replace('#include <opaque_fragment>', `#include <opaque_fragment>
        if (vCompare >= 0.0) {
          float grey = dot(gl_FragColor.rgb, vec3(0.2126, 0.7152, 0.0722));
          if (vCompare == 0.0) grey *= ${theme.compare.darken};
          gl_FragColor.rgb = mix(vec3(grey), viewerCanvas, vCompare);
        }
        if (vSelected > 0.5) gl_FragColor = vec4(viewerYellow, 1.0);
        viewerNormal = vec4(normalize(normal) * 0.5 + 0.5, 1.0);`)
  }
  material.customProgramCacheKey = () => 'viewer-static-chunk-mrt-v2'
}

/**
 * Zero-copy ghost veil shader for static chunks: keeps ONLY visible ghosted
 * slots (`viewerSlot.r < 0.0 && viewerSlot.a >= 0.5`), eliminating 880 MB of
 * duplicated BatchedMesh geometry when ghosting large city-scale models.
 */
function createStaticChunkGhostMaterial(atlas: StaticSlotAtlas): MeshBasicMaterial {
  const material = new MeshBasicMaterial({
    color: new Color(theme.ghost),
    opacity: theme.ghostOpacity,
    transparent: true,
    side: DoubleSide,
    depthWrite: false,
    toneMapped: false,
    forceSinglePass: true,
  })
  material.userData.viewerSlotTex = atlas.textureUniform
  material.userData.viewerSlotAtlas = atlas
  material.userData.isStaticGhost = true
  material.onBeforeRender = (renderer) => { atlas.flush(renderer) }
  material.onBeforeCompile = shader => {
    shader.uniforms.viewerSlotTex = atlas.textureUniform
    shader.vertexShader = shader.vertexShader
      .replace('#include <common>', `#include <common>
        attribute float aSlot;
        uniform highp sampler2D viewerSlotTex;`)
      .replace('#include <project_vertex>', `#include <project_vertex>
        {
          int viewerSlotIdx = int(aSlot + 0.5);
          int viewerSlotW = textureSize(viewerSlotTex, 0).x;
          vec4 viewerSlot = texelFetch(viewerSlotTex, ivec2(viewerSlotIdx % viewerSlotW, viewerSlotIdx / viewerSlotW), 0);
          if (viewerSlot.r >= 0.0 || viewerSlot.a < 0.5) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
        }`)
  }
  material.customProgramCacheKey = () => 'viewer-static-chunk-ghost'
  material.name = 'Static Chunk Ghost'
  return material
}

export function createSharedStaticChunkMaterial(atlas: StaticSlotAtlas): MeshStandardMaterial {
  const material = new MeshStandardMaterial({
    color: new Color(1, 1, 1),
    opacity: 1,
    transparent: false,
    depthWrite: true,
    side: DoubleSide,
    flatShading: true,
    roughness: 0.72,
    metalness: 0.04,
  })
  material.forceSinglePass = false
  material.userData.viewerSlotTex = atlas.textureUniform
  material.userData.viewerSlotAtlas = atlas
  material.onBeforeRender = (renderer) => { atlas.flush(renderer) }
  applyStaticChunkShader(material)
  material.name = 'Static Chunk Opaque'
  return material
}

function createToonGradient(): DataTexture {
  const gradient = new DataTexture(
    new Uint8Array([45, 105, 175, 235]),
    4,
    1,
    RedFormat,
  )
  gradient.minFilter = NearestFilter
  gradient.magFilter = NearestFilter
  gradient.needsUpdate = true
  gradient.name = 'viewer-toon-gradient'
  return gradient
}

function syncToonMaterial(material: MeshToonMaterial, source: MeshStandardMaterial) {
  material.userData.viewerCompare = source.userData.viewerCompare ??= { value: -1 }
  material.userData.viewerSelected = source.userData.viewerSelected ??= { value: 0 }
  if (source.userData.viewerSlotTex) material.userData.viewerSlotTex = source.userData.viewerSlotTex
  if (source.userData.viewerSlotAtlas) {
    const atlas = source.userData.viewerSlotAtlas as StaticSlotAtlas
    material.userData.viewerSlotAtlas = atlas
    material.onBeforeRender = (renderer) => { atlas.flush(renderer) }
  }
  material.visible = source.visible
  material.name = source.name
  material.color.copy(source.color)
  material.opacity = source.opacity
  material.transparent = source.transparent
  material.depthWrite = source.depthWrite
  material.side = source.side
  const toonWithFlatShading = material as MeshToonMaterial & { flatShading: boolean }
  toonWithFlatShading.flatShading = source.flatShading
  material.forceSinglePass = source.forceSinglePass
  material.alphaHash = source.alphaHash
  material.clippingPlanes = source.clippingPlanes
  material.clipShadows = source.clipShadows
  material.needsUpdate = true
}

function createToonMaterial(
  source: MeshStandardMaterial,
  gradientMap: DataTexture,
): MeshToonMaterial {
  const material = new MeshToonMaterial({ gradientMap })
  if (source.userData.viewerSlotTex) {
    material.userData.viewerSlotTex = source.userData.viewerSlotTex
    applyStaticChunkShader(material)
  } else {
    applyViewerAppearanceShader(material)
  }
  syncToonMaterial(material, source)
  return material
}

export function createOpaqueBatchMaterial(): MeshStandardMaterial {
  const material = new MeshStandardMaterial({
    color: new Color(1, 1, 1),
    opacity: 1,
    transparent: false,
    depthWrite: true,
    side: DoubleSide,
    flatShading: true,
    roughness: 0.72,
    metalness: 0.04,
  })
  material.forceSinglePass = false
  applyViewerAppearanceShader(material)
  material.name = 'Batched Opaque'
  return material
}

export function createMaterial(renderData: IfcRenderData, materialIndex: number) {
  const offset = materialIndex * 4
  const alpha = renderData.materials.rgba[offset + 3] ?? 1
  const material = new MeshStandardMaterial({
    color: new Color().setRGB(
      renderData.materials.rgba[offset] ?? 1,
      renderData.materials.rgba[offset + 1] ?? 1,
      renderData.materials.rgba[offset + 2] ?? 1,
      SRGBColorSpace,
    ),
    opacity: isOpaque(alpha) ? 1 : alpha,
    transparent: !isOpaque(alpha),
    depthWrite: isOpaque(alpha),
    side: DoubleSide,
    // IFC tessellation stores crease-averaged normals; smooth shading makes
    // planar walls look mottled. Flat shading matches typical BIM viewers.
    flatShading: true,
    roughness: 0.72,
    metalness: 0.04,
  })
  material.forceSinglePass = !isOpaque(alpha)
  applyViewerAppearanceShader(material)
  const name = renderData.materials.name(materialIndex)
  if (name !== undefined) material.name = name
  return material
}

function createGeometryWrapper(
  renderData: IfcRenderData,
  vertexBuffers: readonly InterleavedBuffer[],
  indexBuffers: readonly BufferAttribute[],
  geometryIndex: number,
): BufferGeometry {
  const geometry = new BufferGeometry()
  const vertexChunk = renderData.geometries.vertexChunkIndices[geometryIndex] ?? 0
  const indexChunk = renderData.geometries.indexChunkIndices[geometryIndex] ?? 0
  const vertices = vertexBuffers[vertexChunk]
  const index = indexBuffers[indexChunk]
  if (vertices === undefined || index === undefined) return geometry
  const position = new InterleavedBufferAttribute(vertices, 3, 0)
  geometry.setAttribute('position', position)
  if (renderData.vertexStride === 6) {
    geometry.setAttribute('normal', new InterleavedBufferAttribute(vertices, 3, 3))
  }
  geometry.setIndex(index)
  geometry.setDrawRange(
    renderData.geometries.indexOffsets[geometryIndex] ?? 0,
    renderData.geometries.indexCounts[geometryIndex] ?? 0,
  )

  const bounds = renderData.geometries.bounds
  if (bounds !== undefined) {
    const offset = geometryIndex * 6
    geometry.boundingBox = new Box3(
      new Vector3(bounds[offset] ?? 0, bounds[offset + 1] ?? 0, bounds[offset + 2] ?? 0),
      new Vector3(bounds[offset + 3] ?? 0, bounds[offset + 4] ?? 0, bounds[offset + 5] ?? 0),
    )
    geometry.boundingSphere = geometry.boundingBox.getBoundingSphere(new Sphere())
  }
  return geometry
}

/** Extract a standalone BufferGeometry for one geometry packed in a BatchedMesh. */
export function createTightGeometryFromBatchedMesh(
  mesh: BatchedMesh,
  batchedGeometryId: number,
  bounds?: Float32Array,
  geometryIndex?: number,
): BufferGeometry | undefined {
  const range = mesh.getGeometryRangeAt(batchedGeometryId)
  const positionAttr = mesh.geometry.getAttribute('position')
  const indexAttr = mesh.geometry.getIndex()
  if (range === null || positionAttr === undefined || indexAttr === null) return undefined
  const { vertexStart, vertexCount, indexStart, indexCount } = range
  const geometry = new BufferGeometry()
  const positions = new Float32Array(vertexCount * 3)
  const srcPos = positionAttr.array
  positions.set(srcPos.subarray(vertexStart * 3, (vertexStart + vertexCount) * 3))
  geometry.setAttribute('position', new BufferAttribute(positions, 3))

  const indices = new Uint32Array(indexCount)
  const srcIdx = indexAttr.array
  for (let i = 0; i < indexCount; i++) {
    indices[i] = (srcIdx[indexStart + i] ?? vertexStart) - vertexStart
  }
  geometry.setIndex(new BufferAttribute(indices, 1))

  if (bounds !== undefined && geometryIndex !== undefined) {
    const offset = geometryIndex * 6
    geometry.boundingBox = new Box3(
      new Vector3(bounds[offset] ?? 0, bounds[offset + 1] ?? 0, bounds[offset + 2] ?? 0),
      new Vector3(bounds[offset + 3] ?? 0, bounds[offset + 4] ?? 0, bounds[offset + 5] ?? 0),
    )
    geometry.boundingSphere = geometry.boundingBox.getBoundingSphere(new Sphere())
  }
  return geometry
}

function batchRepackByteLength(renderData: IfcRenderData, batches: readonly RenderBatch[]) {
  const geometries = new Set(batches.map((batch) => batch.geometryIndex))
  let bytes = 0
  for (const geometryIndex of geometries) {
    const vertices = renderData.geometries.vertexCounts[geometryIndex] ?? 0
    const indices = renderData.geometries.indexCounts[geometryIndex] ?? 0
    bytes += vertices * renderData.vertexStride * Float32Array.BYTES_PER_ELEMENT
    bytes += indices * Uint32Array.BYTES_PER_ELEMENT
  }
  return bytes
}

/**
 * Make a geometry-local view for BatchedMesh.addGeometry(). The snapshot
 * indices are chunk-relative, while BatchedMesh expects indices relative to
 * this geometry. Passing the shared chunk wrapper directly would copy the
 * complete chunk once per geometry.
 */
export function createTightGeometry(renderData: IfcRenderData, geometryIndex: number, borrowPositions = false) {
  const geometry = new BufferGeometry()
  const vertexOffset = renderData.geometries.vertexOffsets[geometryIndex] ?? 0
  const vertexCount = renderData.geometries.vertexCounts[geometryIndex] ?? 0
  const vertexChunkIndex = renderData.geometries.vertexChunkIndices[geometryIndex] ?? 0
  const vertexChunk = renderData.vertexChunks[vertexChunkIndex]
  const indexOffset = renderData.geometries.indexOffsets[geometryIndex] ?? 0
  const indexCount = renderData.geometries.indexCounts[geometryIndex] ?? 0
  const indexChunkIndex = renderData.geometries.indexChunkIndices[geometryIndex] ?? 0
  const indexChunk = renderData.indexChunks[indexChunkIndex]
  if (vertexChunk === undefined || indexChunk === undefined) return geometry

  // BatchedMesh.addGeometry copies synchronously into its own buffer. With the
  // viewer's position-only payload the tight range can borrow the snapshot,
  // avoiding a second position allocation/copy before that upload.
  const packedPositions = borrowPositions && renderData.vertexStride === 3
    && vertexOffset >= 0 && (vertexOffset + vertexCount) * 3 <= vertexChunk.length
  const positions = packedPositions
    ? vertexChunk.subarray(vertexOffset * 3, (vertexOffset + vertexCount) * 3)
    : new Float32Array(vertexCount * 3)
  const normals = renderData.vertexStride === 6
    ? new Float32Array(vertexCount * 3)
    : undefined
  for (let vertex = 0; !packedPositions && vertex < vertexCount; vertex++) {
    const source = (vertexOffset + vertex) * renderData.vertexStride
    const target = vertex * 3
    positions[target] = vertexChunk[source] ?? 0
    positions[target + 1] = vertexChunk[source + 1] ?? 0
    positions[target + 2] = vertexChunk[source + 2] ?? 0
    if (normals !== undefined) {
      normals[target] = vertexChunk[source + 3] ?? 0
      normals[target + 1] = vertexChunk[source + 4] ?? 0
      normals[target + 2] = vertexChunk[source + 5] ?? 0
    }
  }
  geometry.setAttribute('position', new BufferAttribute(positions, 3))
  if (normals !== undefined) geometry.setAttribute('normal', new BufferAttribute(normals, 3))

  const indices = new Uint32Array(indexCount)
  for (let index = 0; index < indexCount; index++) {
    const sourceIndex = indexChunk[indexOffset + index] ?? vertexOffset
    if (sourceIndex < vertexOffset || sourceIndex >= vertexOffset + vertexCount) {
      throw new Error(`geometry ${geometryIndex} has an index outside its vertex range`)
    }
    indices[index] = sourceIndex - vertexOffset
  }
  geometry.setIndex(new BufferAttribute(indices, 1))
  geometry.setDrawRange(0, indexCount)

  const bounds = renderData.geometries.bounds
  if (bounds !== undefined) {
    const offset = geometryIndex * 6
    geometry.boundingBox = new Box3(
      new Vector3(bounds[offset] ?? 0, bounds[offset + 1] ?? 0, bounds[offset + 2] ?? 0),
      new Vector3(bounds[offset + 3] ?? 0, bounds[offset + 4] ?? 0, bounds[offset + 5] ?? 0),
    )
    geometry.boundingSphere = geometry.boundingBox.getBoundingSphere(new Sphere())
  }
  return geometry
}

function createInstancedGroup(
  renderData: IfcRenderData,
  geometry: BufferGeometry,
  material: MeshStandardMaterial,
  batch: RenderBatch,
  allowShadows = true,
): ViewerInstancedGroup {
  const mesh = new InstancedMesh(geometry, material, batch.instanceCount)
  mesh.matrixAutoUpdate = false
  mesh.matrixWorldNeedsUpdate = true
  mesh.castShadow = allowShadows && isOpaque(material.opacity)
  mesh.receiveShadow = mesh.castShadow
  mesh.instanceMatrix.setUsage(StaticDrawUsage)
  // Keep the instance-color shader variant ready from the first frame. Lazily
  // adding this attribute on first selection can synchronously compile shaders
  // while an unrelated edit is committing.
  const colors = new Float32Array(batch.instanceCount * 3)
  colors.fill(1)
  mesh.instanceColor = new InstancedBufferAttribute(colors, 3)
  const sourceInstanceIndices: number[] = []
  const matrices = mesh.instanceMatrix.array
  for (let local = 0; local < batch.instanceCount; local++) {
    const instanceIndex = batch.instanceOffset + local
    sourceInstanceIndices.push(instanceIndex)
    matrices.set(
      renderData.instances.matrices.subarray(instanceIndex * 16, instanceIndex * 16 + 16),
      local * 16,
    )
  }
  mesh.instanceMatrix.needsUpdate = true

  const visibility = new Uint8Array(batch.instanceCount)
  visibility.fill(1)
  return {
    kind: 'instanced',
    mesh,
    material,
    sourceInstanceIndices,
    drawnInstanceIndices: [...sourceInstanceIndices],
    visibility,
    geometryCount: 1,
  }
}

function createBatchedGroup(
  renderData: IfcRenderData,
  material: MeshStandardMaterial,
  batches: readonly RenderBatch[],
  options: {
    colorBatched?: boolean
    allowShadows?: boolean
    perObjectFrustumCulled?: boolean
    geometryLookup?: Map<number, BatchedGeometryRef>
  } = {},
): ViewerBatchedGroup {
  const {
    colorBatched = false,
    allowShadows = true,
    perObjectFrustumCulled = true,
    geometryLookup,
  } = options
  const geometryIndices = [...new Set(batches.map((batch) => batch.geometryIndex))]
  const instanceCount = batches.reduce((sum, batch) => sum + batch.instanceCount, 0)
  const vertexCount = geometryIndices.reduce(
    (sum, geometryIndex) => sum + (renderData.geometries.vertexCounts[geometryIndex] ?? 0),
    0,
  )
  const indexCount = geometryIndices.reduce(
    (sum, geometryIndex) => sum + (renderData.geometries.indexCounts[geometryIndex] ?? 0),
    0,
  )
  const mesh = new BatchedMesh(instanceCount, vertexCount, indexCount, material)
  try {
    mesh.matrixAutoUpdate = false
    mesh.matrixWorldNeedsUpdate = true
    mesh.castShadow = allowShadows && isOpaque(material.opacity)
    mesh.receiveShadow = mesh.castShadow
    mesh.perObjectFrustumCulled = perObjectFrustumCulled
    mesh.sortObjects = !isOpaque(material.opacity)

    const batchedGeometryIds = new Map<number, number>()
    for (const geometryIndex of geometryIndices) {
      const geometry = createTightGeometry(renderData, geometryIndex, true)
      try {
        const batchedGeometryId = mesh.addGeometry(geometry)
        batchedGeometryIds.set(geometryIndex, batchedGeometryId)
        geometryLookup?.set(geometryIndex, { mesh, batchedGeometryId })
      } finally {
        geometry.dispose()
      }
    }

    const sourceInstanceIndices: number[] = []
    const matrix = new Matrix4()
    const color = new Color(1, 1, 1)
    for (const batch of batches) {
      const geometryId = batchedGeometryIds.get(batch.geometryIndex)
      if (geometryId === undefined) continue
      if (colorBatched) {
        const offset = batch.materialIndex * 4
        color.setRGB(
          renderData.materials.rgba[offset] ?? 1,
          renderData.materials.rgba[offset + 1] ?? 1,
          renderData.materials.rgba[offset + 2] ?? 1,
          SRGBColorSpace,
        )
      }
      for (let local = 0; local < batch.instanceCount; local++) {
        const instanceIndex = batch.instanceOffset + local
        const drawId = mesh.addInstance(geometryId)
        matrix.fromArray(renderData.instances.matrices, instanceIndex * 16)
        mesh.setMatrixAt(drawId, matrix)
        mesh.setColorAt(drawId, color)
        sourceInstanceIndices[drawId] = instanceIndex
      }
    }
    mesh.computeBoundingBox()
    mesh.computeBoundingSphere()
    const visibility = new Uint8Array(sourceInstanceIndices.length)
    visibility.fill(1)
    return {
      kind: 'batched',
      mesh,
      material,
      sourceInstanceIndices,
      ...(colorBatched ? { colorBatched: true } : {}),
      visibility,
      geometryCount: geometryIndices.length,
    }
  } catch (error) {
    mesh.dispose()
    throw error
  }
}

/**
 * Partition opaque low-reuse batches across materials into Uint16-friendly
 * color-batched BatchedMesh chunks sharing one neutral white material.
 */
function createColorBatchedGroups(
  renderData: IfcRenderData,
  material: MeshStandardMaterial,
  batches: readonly RenderBatch[],
  options: {
    allowShadows: boolean
    perObjectFrustumCulled: boolean
    geometryLookup: Map<number, BatchedGeometryRef>
  },
): ViewerBatchedGroup[] {
  const groups: ViewerBatchedGroup[] = []
  let chunkBatches: RenderBatch[] = []
  let chunkGeometries = new Set<number>()
  let chunkVertices = 0

  const flush = () => {
    if (chunkBatches.length === 0) return
    groups.push(createBatchedGroup(renderData, material, chunkBatches, {
      colorBatched: true,
      allowShadows: options.allowShadows,
      perObjectFrustumCulled: options.perObjectFrustumCulled,
      geometryLookup: options.geometryLookup,
    }))
    chunkBatches = []
    chunkGeometries = new Set<number>()
    chunkVertices = 0
  }

  for (const batch of batches) {
    const addedVerts = chunkGeometries.has(batch.geometryIndex)
      ? 0
      : (renderData.geometries.vertexCounts[batch.geometryIndex] ?? 0)
    if (chunkBatches.length > 0 && chunkVertices + addedVerts > MAX_BATCHED_VERTICES_16BIT) {
      flush()
    }
    chunkBatches.push(batch)
    if (!chunkGeometries.has(batch.geometryIndex)) {
      chunkGeometries.add(batch.geometryIndex)
      chunkVertices += renderData.geometries.vertexCounts[batch.geometryIndex] ?? 0
    }
    if (chunkVertices >= MAX_BATCHED_VERTICES_16BIT) {
      flush()
    }
  }
  flush()
  return groups
}

/**
 * Final viewer GPU objects built once from sealed/owned render buckets.
 *
 * Repeated geometries stay zero-copy in InstancedMesh. Low-reuse geometry is
 * tightly repacked by material into BatchedMesh within a fixed memory budget.
 */
export class ViewerRenderResources {
  readonly group: Group
  private readonly mutableGroups: ViewerRenderGroup[] = []
  private readonly mutableFallbackItems: ViewerFallbackGroup[] = []
  private readonly mutableGeometries: BufferGeometry[] = []
  /** Base instance matrices in Three.js Y-up world space, before explode offsets. */
  private worldMatricesData: Float32Array
  private worldMatrixCount: number
  readonly rootMatrix: Matrix4
  /** Extra CPU/GPU geometry bytes allocated to collapse low-reuse draw calls. */
  private mutableRepackedByteLength = 0
  private mutableRepackMs = 0
  private renderData: IfcRenderData
  private readonly groupByMesh = new WeakMap<Object3D, ViewerRenderGroup>()
  private readonly materials = new Set<MeshStandardMaterial>()
  private readonly colorBatchedMaterials = new Set<MeshStandardMaterial>()
  private readonly batchedGeometryLookup = new Map<number, BatchedGeometryRef>()
  private readonly staticGeometryLookup = new Map<number, StaticGeometryRef>()
  private staticSlotAtlas: StaticSlotAtlas | null = null
  private staticGhostMaterial: MeshBasicMaterial | null = null
  private staticShadowDepth: MeshDepthMaterial | null = null
  private readonly staticInstanceIndices = new Set<number>()
  private readonly shadowDepth = new MeshDepthMaterial({ depthPacking: RGBADepthPacking })
  private allowShadows: boolean
  private totalTriangles = 0
  private perObjectCulling = true
  private streamingActive = false
  private clippingEnabled = false
  private clippingPlanes: Plane[] = []
  private visibleExpressIDs: ReadonlySet<number> | null = null
  private readonly streamListeners = new Set<() => void>()
  private toonGradient: DataTexture | null = null
  private readonly toonMaterials = new Map<MeshStandardMaterial, MeshToonMaterial>()
  private readonly baseMaterialColors = new Map<MeshStandardMaterial, Color>()
  private readonly baseMaterialRenderStates = new Map<MeshStandardMaterial, {
    opacity: number
    transparent: boolean
    depthWrite: boolean
    forceSinglePass: boolean
  }>()
  private readonly materialInfoByMaterial = new Map<MeshStandardMaterial, ViewerMaterial>()
  private materialDiagramColors: Map<string, string> | null = null
  private materialDiagramRevision = 0
  private appliedMaterialDiagramRevision = 0
  private readonly localElevationAxis: Vector3
  private verticalOffsets = new Map<number, number>()
  private appearanceColors: ReadonlyMap<number, string> = EMPTY_COLOR_MAP
  private dimmedExpressIDs: ReadonlySet<number> = EMPTY_ID_SET
  private ghostedExpressIDs: ReadonlySet<number> = EMPTY_ID_SET
  private compared?: ReadonlyMap<number, IfcCompareProductStatus>
  private forceOpaque = false
  private selectedExpressIDs: ReadonlySet<number> = EMPTY_ID_SET
  private hasCustomAppearance = false
  private toonShading = false
  private isDisposed = false
  private allItemsVisible = true
  private hasStaticLodChunks = false
  private mutableStaticMatrixRevision = 0
  private readonly lodCameraPos = new Vector3()
  private readonly lodSelectedGroups = new Set<ViewerStaticChunkGroup>()
  /** Lazy reverse index: expressID -> flat pairs [groupIndex, slot, ...] for O(1) incremental selection. */
  private expressIdToSlots: Map<number, number[]> | null = null
  /** Precomputed linear RGB per materialIndex (eliminates 757k Math.pow SRGBToLinear calls per full pass). */
  private linearMaterialRgb: Float32Array | null = null
  private linearMaterialCount = 0
  /** Cached parsed hex colors (eliminates 252k Color.setStyle regex parses in class/material lenses). */
  private readonly hexColorCache = new Map<string, Color>()

  get groups(): readonly ViewerRenderGroup[] { return this.mutableGroups }
  get fallbackItems(): readonly ViewerFallbackGroup[] { return this.mutableFallbackItems }
  get geometries(): readonly BufferGeometry[] { return this.mutableGeometries }
  get worldMatrices(): Float32Array { return this.worldMatricesData.subarray(0, this.worldMatrixCount * 16) }
  get repackedByteLength(): number { return this.mutableRepackedByteLength }
  get repackMs(): number { return this.mutableRepackMs }
  get shadowsEnabled(): boolean { return this.allowShadows }
  /** Incremented whenever a static chunk's matrix changes (e.g. lazy Float32 promotion on Explode). */
  get staticMatrixRevision(): number { return this.mutableStaticMatrixRevision }

  /** True when `object` represents currently displayed opaque geometry (including static chunks in proxy LOD). */
  isMeshDisplayed(object: Object3D): boolean {
    const group = this.groupByMesh.get(object)
    if (group?.kind === 'static') return group.opaqueVisibleCount > 0
    return object.visible
  }

  subscribeStream(listener: () => void): () => void {
    this.streamListeners.add(listener)
    return () => { this.streamListeners.delete(listener) }
  }

  private notifyStreamListeners() {
    for (const listener of this.streamListeners) listener()
  }

  static fromStreamed(init: StreamedRenderResourcesInit): ViewerRenderResources {
    return new ViewerRenderResources(init.renderData, init.rootMatrix, init)
  }

  constructor(renderData: IfcRenderData, rootMatrix?: Matrix4, streamed?: StreamedRenderResourcesInit) {
    this.renderData = renderData
    this.group = new Group()
    this.group.matrixAutoUpdate = false
    this.rootMatrix = rootMatrix?.clone() ?? rootTransformFromRenderData(renderData)
    this.localElevationAxis = new Vector3(0, 1, 0)
      .transformDirection(this.rootMatrix.clone().invert())
    this.group.matrix.copy(this.rootMatrix)
    this.group.matrixWorldNeedsUpdate = true
    this.worldMatricesData = buildInstanceWorldMatrices(renderData, this.rootMatrix)
    this.worldMatrixCount = renderData.instances.count
    this.shadowDepth.onBeforeCompile = shader => { shader.vertexShader = omitGhostVertices(shader.vertexShader) }

    let totalTriangles = 0
    for (let i = 0; i < renderData.instances.count; i++) {
      const geomIndex = renderData.instances.geometryIndices[i] ?? 0
      totalTriangles += Math.floor((renderData.geometries.indexCounts[geomIndex] ?? 0) / 3)
    }
    this.totalTriangles = totalTriangles
    this.streamingActive = streamed?.streaming === true
    this.allowShadows = !this.streamingActive && totalTriangles <= LARGE_SCENE_SHADOW_TRIANGLE_THRESHOLD
    this.perObjectCulling = !this.streamingActive && renderData.instances.count <= LARGE_SCENE_INSTANCE_THRESHOLD

    if (streamed !== undefined) {
      for (let i = 0; i < streamed.geometries.length; i++) {
        const g = streamed.geometries[i]
        if (g !== undefined) this.mutableGeometries[i] = g
      }
      for (const material of streamed.materials) {
        this.registerMaterial(material, streamed.materialIndexByMaterial.get(material))
      }
      for (const material of streamed.colorBatchedMaterials) {
        this.colorBatchedMaterials.add(material)
      }
      for (const [geomIndex, ref] of streamed.batchedGeometryLookup) {
        this.batchedGeometryLookup.set(geomIndex, ref)
      }
      if (streamed.staticSlotAtlas !== undefined) {
        this.staticSlotAtlas = streamed.staticSlotAtlas
      }
      if (streamed.staticGeometryLookup !== undefined) {
        for (const [geomIndex, ref] of streamed.staticGeometryLookup) {
          this.staticGeometryLookup.set(geomIndex, ref)
        }
      }
      for (const group of streamed.groups) {
        if (group.kind === 'static') {
          this.staticSlotAtlas ??= group.slotAtlas
          const shadowDepth = this.ensureStaticShadowDepth(group.slotAtlas)
          const flushAtlas = (renderer: WebGLRenderer) => { group.slotAtlas.flush(renderer) }
          group.mesh.customDepthMaterial = shadowDepth
          group.mesh.onBeforeShadow = flushAtlas
          if (group.lodMesh !== undefined) {
            this.hasStaticLodChunks = true
            group.lodMesh.customDepthMaterial = shadowDepth
            group.lodMesh.onBeforeShadow = flushAtlas
            group.lodMesh.castShadow = this.allowShadows && isOpaque(group.material.opacity)
            group.lodMesh.receiveShadow = group.lodMesh.castShadow
            group.lodMesh.raycast = () => {}
            group.lodMesh.visible = false
            this.group.add(group.lodMesh)
          }
          this.installStaticChunkRaycast(group)
          for (let s = 0; s < group.sourceInstanceIndices.length; s++) {
            this.staticInstanceIndices.add(group.sourceInstanceIndices[s]!)
          }
        } else if (group.kind !== 'fallback') {
          group.mesh.customDepthMaterial = this.shadowDepth
        }
        if (group.kind === 'batched') group.mesh.perObjectFrustumCulled = this.perObjectCulling
        group.mesh.castShadow = this.allowShadows && isOpaque(group.material.opacity)
        group.mesh.receiveShadow = group.mesh.castShadow
        this.mutableGroups.push(group)
        if (group.kind === 'fallback') this.mutableFallbackItems.push(group)
        this.groupByMesh.set(group.mesh, group)
        this.group.add(group.mesh)
      }
      this.group.updateMatrixWorld(true)
      this.group.matrixWorldAutoUpdate = false
      for (const group of this.mutableGroups) {
        group.mesh.matrixWorldAutoUpdate = false
        if (group.kind === 'static' && group.lodMesh !== undefined) {
          group.lodMesh.matrixWorldAutoUpdate = false
        }
      }
      this.mutableRepackedByteLength = streamed.repackedByteLength
      this.mutableRepackMs = streamed.repackMs
      return
    }

    const perObjectCulling = this.perObjectCulling
    const vertexBuffers = renderData.vertexChunks.map(
      (chunk) => new InterleavedBuffer(chunk, renderData.vertexStride),
    )
    const indexBuffers = renderData.indexChunks.map(
      (chunk) => new BufferAttribute(chunk, 1),
    )
    const geometryWrapperFor = (geometryIndex: number): BufferGeometry | undefined => {
      if (geometryIndex < 0 || geometryIndex >= renderData.geometries.count) return undefined
      let geometry = this.mutableGeometries[geometryIndex]
      if (geometry === undefined) {
        geometry = createGeometryWrapper(renderData, vertexBuffers, indexBuffers, geometryIndex)
        this.mutableGeometries[geometryIndex] = geometry
      }
      return geometry
    }

    const materialByIndex = new Map<number, MeshStandardMaterial>()
    const lowReuseOpaqueBatches: RenderBatch[] = []
    const lowReuseOpaqueMaterials = new Set<number>()
    const lowReuseByMaterial = new Map<number, RenderBatch[]>()
    let repackedByteLength = 0
    let repackMs = 0

    const materialFor = (materialIndex: number) => {
      let material = materialByIndex.get(materialIndex)
      if (material === undefined) {
        material = createMaterial(renderData, materialIndex)
        materialByIndex.set(materialIndex, material)
        this.registerMaterial(material, materialIndex)
      }
      return material
    }

    const addGroup = (group: ViewerRenderGroup) => {
      if (group.kind !== 'fallback') group.mesh.customDepthMaterial = this.shadowDepth
      this.mutableGroups.push(group)
      if (group.kind === 'fallback') this.mutableFallbackItems.push(group)
      this.groupByMesh.set(group.mesh, group)
      this.group.add(group.mesh)
    }

    try {
      for (let batchIndex = 0; batchIndex < renderData.batches.count; batchIndex++) {
        const flags = renderData.batches.flags[batchIndex] ?? 0
        if ((flags & INSTANCE_FLAG_HIDDEN) !== 0) continue

        const geometryIndex = renderData.batches.geometryIndices[batchIndex] ?? 0
        const materialIndex = renderData.batches.materialIndices[batchIndex] ?? 0
        const instanceOffset = renderData.batches.instanceOffsets[batchIndex] ?? 0
        const instanceCount = renderData.batches.instanceCounts[batchIndex] ?? 0
        if (geometryIndex < 0 || geometryIndex >= renderData.geometries.count || instanceCount <= 0) continue
        const batch: RenderBatch = {
          flags,
          geometryIndex,
          materialIndex,
          instanceOffset,
          instanceCount,
        }

        if ((flags & FALLBACK_BATCH_FLAGS) !== 0) {
          const geometry = geometryWrapperFor(geometryIndex)
          if (geometry === undefined) continue
          const material = materialFor(materialIndex)
          for (let local = 0; local < instanceCount; local++) {
            const instanceIndex = instanceOffset + local
            const mesh = new Mesh(geometry, material)
            mesh.matrix.fromArray(renderData.instances.matrices, instanceIndex * 16)
            mesh.matrixAutoUpdate = false
            mesh.matrixWorldNeedsUpdate = true
            mesh.castShadow = this.allowShadows && isOpaque(material.opacity)
            mesh.receiveShadow = mesh.castShadow
            const entityIndex = renderData.instances.entityIndices[instanceIndex] ?? 0
            const expressID = Number(renderData.entities.expressIDs[entityIndex] ?? 0n)
            const group: ViewerFallbackGroup = {
              kind: 'fallback',
              mesh,
              material,
              instanceIndex,
              expressID,
              visible: true,
              geometryCount: 1,
            }
            addGroup(group)
          }
          continue
        }

        if (instanceCount >= INSTANCE_REUSE_THRESHOLD) {
          const geometry = geometryWrapperFor(geometryIndex)
          if (geometry === undefined) continue
          const material = materialFor(materialIndex)
          addGroup(createInstancedGroup(renderData, geometry, material, batch, this.allowShadows))
        } else {
          const alpha = renderData.materials.rgba[materialIndex * 4 + 3] ?? 1
          if (isOpaque(alpha)) {
            lowReuseOpaqueBatches.push(batch)
            lowReuseOpaqueMaterials.add(materialIndex)
          } else {
            const candidates = lowReuseByMaterial.get(materialIndex)
            if (candidates === undefined) lowReuseByMaterial.set(materialIndex, [batch])
            else candidates.push(batch)
          }
        }
      }

      const opaqueBytes = batchRepackByteLength(renderData, lowReuseOpaqueBatches)
      const useColorBatching = lowReuseOpaqueBatches.length > 1
        && (opaqueBytes > MAX_BATCH_REPACK_BYTES || lowReuseOpaqueMaterials.size > COLOR_BATCH_MATERIAL_THRESHOLD)

      if (useColorBatching) {
        const sharedOpaque = createOpaqueBatchMaterial()
        this.registerMaterial(sharedOpaque)
        this.colorBatchedMaterials.add(sharedOpaque)
        const repackStarted = performance.now()
        const chunked = createColorBatchedGroups(renderData, sharedOpaque, lowReuseOpaqueBatches, {
          allowShadows: this.allowShadows,
          perObjectFrustumCulled: perObjectCulling,
          geometryLookup: this.batchedGeometryLookup,
        })
        repackMs += performance.now() - repackStarted
        repackedByteLength += opaqueBytes
        for (const group of chunked) addGroup(group)
      } else {
        for (const batch of lowReuseOpaqueBatches) {
          const candidates = lowReuseByMaterial.get(batch.materialIndex)
          if (candidates === undefined) lowReuseByMaterial.set(batch.materialIndex, [batch])
          else candidates.push(batch)
        }
      }

      for (const [materialIndex, batches] of lowReuseByMaterial) {
        const material = materialFor(materialIndex)
        const bytes = batchRepackByteLength(renderData, batches)
        const canBatch = batches.length > 1
          && bytes <= MAX_BATCH_REPACK_BYTES - repackedByteLength
        if (canBatch) {
          try {
            const repackStarted = performance.now()
            addGroup(createBatchedGroup(renderData, material, batches, {
              allowShadows: this.allowShadows,
              perObjectFrustumCulled: perObjectCulling,
              geometryLookup: this.batchedGeometryLookup,
            }))
            repackMs += performance.now() - repackStarted
            repackedByteLength += bytes
            continue
          } catch {
            // Invalid geometry or a BatchedMesh allocation failure should not
            // make the model unloadable. Preserve the zero-copy render path.
          }
        }
        for (const batch of batches) {
          const geometry = geometryWrapperFor(batch.geometryIndex)
          if (geometry !== undefined) {
            addGroup(createInstancedGroup(renderData, geometry, material, batch, this.allowShadows))
          }
        }
      }
    } catch (error) {
      for (const group of this.mutableGroups) {
        if (group.kind === 'static') {
          group.mesh.geometry.dispose()
        } else if (group.kind !== 'fallback') {
          group.mesh.dispose()
        }
      }
      this.staticSlotAtlas?.dispose()
      this.staticSlotAtlas = null
      this.staticGhostMaterial?.dispose()
      this.staticGhostMaterial = null
      for (const material of this.materials) material.dispose()
      this.shadowDepth.dispose()
      this.toonGradient?.dispose()
      for (const geometry of this.mutableGeometries) geometry?.dispose()
      throw error
    }

    this.group.updateMatrixWorld(true)
    this.group.matrixWorldAutoUpdate = false
    for (const group of this.mutableGroups) group.mesh.matrixWorldAutoUpdate = false
    this.mutableRepackedByteLength = repackedByteLength
    this.mutableRepackMs = repackMs
  }

  private registerMaterial(material: MeshStandardMaterial, materialIndex?: number) {
    this.materials.add(material)
    this.baseMaterialColors.set(material, material.color.clone())
    if (materialIndex !== undefined) {
      this.materialInfoByMaterial.set(material, viewerMaterial(this.renderData, materialIndex))
    }
    this.baseMaterialRenderStates.set(material, {
      opacity: material.opacity,
      transparent: material.transparent,
      depthWrite: material.depthWrite,
      forceSinglePass: material.forceSinglePass,
    })
  }

  /**
   * Append newly arrived GPU groups from an active streaming load directly
   * into the live scene graph without rebuilding existing meshes or triggering
   * React re-renders.
   */
  appendStreamedBatch(delta: StreamedBatchDelta, liveRenderData: IfcRenderData): void {
    this.assertActive()
    this.renderData = liveRenderData
    if (delta.groups.length === 0 && delta.instanceCount === 0) return

    // Grow worldMatrices in O(delta).
    const neededCount = delta.instanceStart + delta.instanceCount
    const neededFloats = neededCount * 16
    if (neededFloats > this.worldMatricesData.length) {
      let nextCapacity = Math.max(4096 * 16, this.worldMatricesData.length * 2)
      while (nextCapacity < neededFloats) nextCapacity *= 2
      const grown = new Float32Array(nextCapacity)
      grown.set(this.worldMatricesData.subarray(0, this.worldMatrixCount * 16))
      this.worldMatricesData = grown
    }
    const local = new Matrix4()
    const world = new Matrix4()
    for (let i = delta.instanceStart; i < neededCount; i++) {
      local.fromArray(liveRenderData.instances.matrices, i * 16)
      world.multiplyMatrices(this.rootMatrix, local)
      world.toArray(this.worldMatricesData, i * 16)
    }
    this.worldMatrixCount = Math.max(this.worldMatrixCount, neededCount)

    // Register any new materials and mirror current clipping/diagram/appearance state.
    for (const material of delta.newColorBatchedMaterials) {
      this.colorBatchedMaterials.add(material)
    }
    for (const material of delta.newMaterials) {
      if (this.materials.has(material)) continue
      this.registerMaterial(material, delta.newMaterialIndices.get(material))
      if (this.clippingEnabled && this.clippingPlanes.length > 0) {
        material.clippingPlanes = this.clippingPlanes
        material.clipShadows = true
        material.needsUpdate = true
      }
      if (!this.colorBatchedMaterials.has(material)) {
        const semanticMode = this.appearanceColors.size > 0
        const info = this.materialInfoByMaterial.get(material)
        const diagramColor = info === undefined || this.materialDiagramColors == null
          ? undefined
          : this.materialDiagramColors.get(info.key) ?? info.suggestedColor
        if (semanticMode) {
          material.color.set('#ffffff')
        } else if (!this.compared && diagramColor !== undefined) {
          material.color.set(diagramColor)
        }
        const baseState = this.activeBaseRenderState(material)
        const opacity = this.forceOpaque ? 1 : baseState.opacity
        const transparent = !this.forceOpaque && baseState.transparent
        const depthWrite = this.forceOpaque ? true : baseState.depthWrite
        material.opacity = opacity
        material.transparent = transparent
        material.depthWrite = depthWrite
        material.forceSinglePass = transparent || (!this.forceOpaque && baseState.forceSinglePass)
      }
    }

    for (const [geomIndex, ref] of delta.newBatchedGeometryLookup) {
      this.batchedGeometryLookup.set(geomIndex, ref)
    }
    if (delta.newStaticGeometryLookup !== undefined) {
      for (const [geomIndex, ref] of delta.newStaticGeometryLookup) {
        this.staticGeometryLookup.set(geomIndex, ref)
      }
    }
    for (const [geomIndex, geometry] of delta.newFallbackGeometries) {
      this.mutableGeometries[geomIndex] = geometry
    }
    this.expressIdToSlots = null

    const color = new Color()
    const instanceFallback = new Color()
    for (const group of delta.groups) {
      if (group.kind === 'static') {
        this.staticSlotAtlas ??= group.slotAtlas
        const shadowDepth = this.ensureStaticShadowDepth(group.slotAtlas)
        const flushAtlas = (renderer: WebGLRenderer) => { group.slotAtlas.flush(renderer) }
        group.mesh.customDepthMaterial = shadowDepth
        group.mesh.onBeforeShadow = flushAtlas
        if (group.lodMesh !== undefined) {
          this.hasStaticLodChunks = true
          group.lodMesh.customDepthMaterial = shadowDepth
          group.lodMesh.onBeforeShadow = flushAtlas
          group.lodMesh.castShadow = this.allowShadows && isOpaque(group.material.opacity)
          group.lodMesh.receiveShadow = group.lodMesh.castShadow
          group.lodMesh.matrixAutoUpdate = false
          group.lodMesh.matrixWorldAutoUpdate = false
          group.lodMesh.matrixWorld.multiplyMatrices(this.group.matrixWorld, group.lodMesh.matrix)
          group.lodMesh.raycast = () => {}
          group.lodMesh.visible = false
          this.group.add(group.lodMesh)
        }
        this.installStaticChunkRaycast(group)
        for (let s = 0; s < group.sourceInstanceIndices.length; s++) {
          this.staticInstanceIndices.add(group.sourceInstanceIndices[s]!)
        }
        if (group.visibleCount < group.sourceInstanceIndices.length) this.allItemsVisible = false
      } else if (group.kind === 'fallback') {
        if (!group.visible) this.allItemsVisible = false
      } else {
        group.mesh.customDepthMaterial = this.shadowDepth
        if (group.kind === 'batched') {
          for (let s = 0; s < group.visibility.length; s++) {
            if (group.visibility[s] === 0) { this.allItemsVisible = false; break }
          }
        } else if (group.drawnInstanceIndices.length < group.sourceInstanceIndices.length) {
          this.allItemsVisible = false
        }
      }
      if (group.kind === 'batched') group.mesh.perObjectFrustumCulled = this.perObjectCulling
      group.mesh.castShadow = this.allowShadows && isOpaque(group.material.opacity)
      group.mesh.receiveShadow = group.mesh.castShadow
      group.mesh.matrixAutoUpdate = false
      group.mesh.matrixWorldAutoUpdate = false
      // Compute world matrix explicitly because matrixWorldAutoUpdate is false.
      group.mesh.matrixWorld.multiplyMatrices(this.group.matrixWorld, group.mesh.matrix)

      this.mutableGroups.push(group)
      if (group.kind === 'fallback') this.mutableFallbackItems.push(group)
      this.groupByMesh.set(group.mesh, group)
      this.group.add(group.mesh)

      if (this.verticalOffsets.size > 0) {
        this.applyGroupVerticalOffsets(group, local)
      }
      if (!this.allItemsVisible && this.visibleExpressIDs !== null) {
        this.applyGroupVisibility(group, this.visibleExpressIDs)
      }
      if (this.hasCustomAppearance) {
        this.applyGroupAppearance(group, color, instanceFallback)
      } else if (group.kind === 'static' && this.materialDiagramColors != null) {
        for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
          this.writeStaticSlotColor(group, slot, this.instanceBaseColor(group.sourceInstanceIndices[slot]!, color))
        }
      } else if (group.kind === 'batched' && group.colorBatched && this.materialDiagramColors != null) {
        for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
          group.mesh.setColorAt(slot, this.instanceBaseColor(group.sourceInstanceIndices[slot]!, color))
        }
      }
      if (this.toonShading) {
        const source = group.kind === 'fallback'
          ? group.appearanceMaterial ?? group.material
          : group.material
        const displayMat = this.toonMaterialFor(source)
        group.mesh.material = displayMat
        if (group.kind === 'static' && group.lodMesh !== undefined) {
          group.lodMesh.material = displayMat
        }
      }
    }

    this.mutableRepackedByteLength += delta.repackedByteLength
    this.mutableRepackMs += delta.repackMs
    this.totalTriangles += delta.triangleCount
    this.notifyStreamListeners()
  }

  /** Lock in trimmed render tables and final shadow/culling policy once streaming finishes. */
  finalizeStream(finalRenderData: IfcRenderData): void {
    this.assertActive()
    this.renderData = finalRenderData
    this.streamingActive = false
    this.allowShadows = this.totalTriangles <= LARGE_SCENE_SHADOW_TRIANGLE_THRESHOLD
    this.perObjectCulling = finalRenderData.instances.count <= LARGE_SCENE_INSTANCE_THRESHOLD
    for (const group of this.mutableGroups) {
      if (group.kind === 'batched') {
        group.mesh.perObjectFrustumCulled = this.perObjectCulling
      }
      group.mesh.castShadow = this.allowShadows && isOpaque(group.material.opacity)
      group.mesh.receiveShadow = group.mesh.castShadow
      if (group.kind === 'static' && group.lodMesh !== undefined) {
        group.lodMesh.castShadow = group.mesh.castShadow
        group.lodMesh.receiveShadow = group.mesh.receiveShadow
      }
    }
    this.notifyStreamListeners()
  }

  /** Buffer storage estimate, deduplicating shared attributes; excludes textures/driver overhead. */
  estimatedGpuBufferBytes() {
    const arrays = new Set<ArrayBufferView>()
    const addGeometry = (geometry: BufferGeometry) => {
      if (geometry.index) arrays.add(geometry.index.array)
      for (const attribute of Object.values(geometry.attributes)) {
        arrays.add(attribute instanceof InterleavedBufferAttribute ? attribute.data.array : attribute.array)
      }
    }
    for (const group of this.groups) {
      const { mesh } = group
      addGeometry(mesh.geometry)
      if (group.kind === 'static' && group.lodMesh !== undefined) {
        addGeometry(group.lodMesh.geometry)
      }
      if (mesh instanceof InstancedMesh) {
        arrays.add(mesh.instanceMatrix.array)
        if (mesh.instanceColor) arrays.add(mesh.instanceColor.array)
      }
    }
    return [...arrays].reduce((bytes, array) => bytes + array.byteLength, 0)
  }

  get disposed() {
    return this.isDisposed
  }

  /** Copy one logical geometry out of its shared chunk, static chunk, or BatchedMesh for CPU-side overlays. */
  createOverlayGeometry(geometryIndex: number): BufferGeometry | undefined {
    this.assertActive()
    if (geometryIndex < 0 || geometryIndex >= this.renderData.geometries.count) return undefined
    if (this.renderData.vertexChunks.length > 0 && this.renderData.indexChunks.length > 0) {
      return createTightGeometry(this.renderData, geometryIndex)
    }
    const staticRef = this.staticGeometryLookup.get(geometryIndex)
    if (staticRef !== undefined) {
      return this.createTightGeometryFromStaticChunk(staticRef, geometryIndex)
    }
    const ref = this.batchedGeometryLookup.get(geometryIndex)
    if (ref !== undefined) {
      return createTightGeometryFromBatchedMesh(
        ref.mesh,
        ref.batchedGeometryId,
        this.renderData.geometries.bounds,
        geometryIndex,
      )
    }
    const fallback = this.geometries[geometryIndex]
    return fallback ? fallback.clone() : undefined
  }

  private createTightGeometryFromStaticChunk(
    ref: StaticGeometryRef,
    geometryIndex: number,
  ): BufferGeometry | undefined {
    const { group, slot, instanceIndex } = ref
    const posAttr = group.mesh.geometry.getAttribute('position')
    const idxAttr = group.mesh.geometry.getIndex()
    if (!posAttr || !idxAttr) return undefined
    const vStart = group.slotVertexStarts[slot] ?? 0
    const vCount = group.slotVertexCounts[slot] ?? 0
    const iStart = group.slotIndexStarts[slot] ?? 0
    const iCount = group.slotIndexCounts[slot] ?? 0
    if (vCount === 0 || iCount === 0) return undefined

    const positions = new Float32Array(vCount * 3)
    if (group.quantOrigin !== undefined && group.quantScale !== undefined) {
      const srcU16 = posAttr.array as Uint16Array
      const ox = group.quantOrigin[0], oy = group.quantOrigin[1], oz = group.quantOrigin[2]
      const sx = group.quantScale[0] / 65535
      const sy = group.quantScale[1] / 65535
      const sz = group.quantScale[2] / 65535
      let src = vStart * 3
      for (let i = 0; i < positions.length; i += 3, src += 3) {
        positions[i] = ox + srcU16[src]! * sx
        positions[i + 1] = oy + srcU16[src + 1]! * sy
        positions[i + 2] = oz + srcU16[src + 2]! * sz
      }
    } else {
      const srcPos = posAttr.array as Float32Array
      positions.set(srcPos.subarray(vStart * 3, (vStart + vCount) * 3))
    }

    const appliedOff = group.slotAppliedOffsets[slot] ?? 0
    if (appliedOff !== 0) {
      const ox = this.localElevationAxis.x * appliedOff
      const oy = this.localElevationAxis.y * appliedOff
      const oz = this.localElevationAxis.z * appliedOff
      for (let i = 0; i < positions.length; i += 3) {
        positions[i]! -= ox
        positions[i + 1]! -= oy
        positions[i + 2]! -= oz
      }
    }

    // Invert the baked chunk-local instance transform back to geometry-local space.
    const local = new Matrix4().fromArray(this.renderData.instances.matrices, instanceIndex * 16)
    if (group.batchOffset !== undefined) {
      local.elements[12] -= group.batchOffset[0]
      local.elements[13] -= group.batchOffset[1]
      local.elements[14] -= group.batchOffset[2]
    }
    const det = local.determinant()
    if (Math.abs(det) > 1e-12) {
      const inv = local.invert()
      const e = inv.elements
      for (let i = 0; i < positions.length; i += 3) {
        const x = positions[i]!, y = positions[i + 1]!, z = positions[i + 2]!
        positions[i] = e[0]! * x + e[4]! * y + e[8]! * z + e[12]!
        positions[i + 1] = e[1]! * x + e[5]! * y + e[9]! * z + e[13]!
        positions[i + 2] = e[2]! * x + e[6]! * y + e[10]! * z + e[14]!
      }
    }

    const srcIdx = idxAttr.array as Uint16Array | Uint32Array
    const indices = vCount <= 65_535 ? new Uint16Array(iCount) : new Uint32Array(iCount)
    for (let i = 0; i < iCount; i++) {
      indices[i] = (srcIdx[iStart + i] ?? vStart) - vStart
    }

    const geometry = new BufferGeometry()
    geometry.setAttribute('position', new BufferAttribute(positions, 3))
    geometry.setIndex(new BufferAttribute(indices, 1))
    const boundsOffset = geometryIndex * 6
    const bounds = this.renderData.geometries.bounds
    if (bounds !== undefined && boundsOffset + 5 < bounds.length) {
      geometry.boundingBox = new Box3(
        new Vector3(bounds[boundsOffset], bounds[boundsOffset + 1], bounds[boundsOffset + 2]),
        new Vector3(bounds[boundsOffset + 3], bounds[boundsOffset + 4], bounds[boundsOffset + 5]),
      )
      geometry.boundingSphere = geometry.boundingBox.getBoundingSphere(new Sphere())
    } else {
      geometry.computeBoundingBox()
      geometry.computeBoundingSphere()
    }
    return geometry
  }

  private toonMaterialFor(source: MeshStandardMaterial): MeshToonMaterial {
    let material = this.toonMaterials.get(source)
    if (material === undefined) {
      this.toonGradient ??= createToonGradient()
      material = createToonMaterial(source, this.toonGradient)
      this.toonMaterials.set(source, material)
    } else {
      syncToonMaterial(material, source)
    }
    return material
  }

  private forgetToonMaterial(source: MeshStandardMaterial) {
    const material = this.toonMaterials.get(source)
    material?.dispose()
    this.toonMaterials.delete(source)
  }

  private refreshDisplayMaterials() {
    for (const group of this.groups) {
      const source = group.kind === 'fallback'
        ? group.appearanceMaterial ?? group.material
        : group.material
      const displayMat = this.toonShading
        ? this.toonMaterialFor(source)
        : source
      group.mesh.material = displayMat
      if (group.kind === 'static' && group.lodMesh !== undefined) {
        group.lodMesh.material = displayMat
      }
    }
  }

  setToonShading(enabled: boolean) {
    this.assertActive()
    if (this.toonShading === enabled) return
    this.toonShading = enabled
    this.refreshDisplayMaterials()
  }

  private activeBaseRenderState(material: MeshStandardMaterial) {
    const original = this.baseMaterialRenderStates.get(material)!
    const info = this.materialInfoByMaterial.get(material)
    if (this.materialDiagramColors == null || info === undefined) return original
    const transparent = !isOpaque(info.diagramOpacity)
    return {
      opacity: info.diagramOpacity,
      transparent,
      depthWrite: !transparent,
      forceSinglePass: transparent,
    }
  }

  setMaterialDiagramColors(colors: ReadonlyMap<string, string> | null) {
    this.assertActive()
    const previous = this.materialDiagramColors
    let unchanged = colors == null ? previous == null : previous != null && colors.size === previous.size
    if (unchanged && colors != null && previous != null) for (const [key, color] of colors) {
      if (previous.get(key) !== color) { unchanged = false; break }
    }
    // A metadata notification can recreate an equivalent map. Re-dirtying every
    // material here forces synchronous WebGL program checks on the next frame.
    if (unchanged) return
    this.materialDiagramColors = colors == null ? null : new Map(colors)
    this.materialDiagramRevision++
    const semanticMode = this.appearanceColors.size > 0
    for (const [material, originalColor] of this.baseMaterialColors) {
      if (this.colorBatchedMaterials.has(material)) {
        material.color.setRGB(1, 1, 1)
        continue
      }
      const info = this.materialInfoByMaterial.get(material)
      const diagramColor = info === undefined || this.materialDiagramColors == null
        ? undefined
        : this.materialDiagramColors.get(info.key) ?? info.suggestedColor
      material.color.copy(semanticMode
        ? new Color('#ffffff')
        : diagramColor === undefined ? originalColor : new Color(diagramColor))
      const baseState = this.activeBaseRenderState(material)
      material.opacity = baseState.opacity
      material.transparent = baseState.transparent
      material.depthWrite = baseState.depthWrite
      material.forceSinglePass = baseState.forceSinglePass
      material.needsUpdate = true
    }
    if (this.hasCustomAppearance) {
      this.applyFullAppearance(
        this.appearanceColors,
        this.dimmedExpressIDs,
        this.ghostedExpressIDs,
        this.forceOpaque,
        this.selectedExpressIDs,
        this.compared,
      )
    } else {
      const color = new Color()
      for (const group of this.groups) {
        group.mesh.castShadow = this.allowShadows && isOpaque(group.material.opacity)
        group.mesh.receiveShadow = group.mesh.castShadow
        if (group.kind === 'static') {
          if (group.lodMesh !== undefined) {
            group.lodMesh.castShadow = group.mesh.castShadow
            group.lodMesh.receiveShadow = group.mesh.receiveShadow
          }
          for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
            this.writeStaticSlotColor(
              group,
              slot,
              this.instanceBaseColor(group.sourceInstanceIndices[slot]!, color),
            )
          }
        } else if (group.kind === 'batched') {
          group.mesh.sortObjects = group.material.transparent
          if (group.colorBatched) {
            for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
              group.mesh.setColorAt(
                slot,
                this.instanceBaseColor(group.sourceInstanceIndices[slot]!, color),
              )
            }
          }
        }
      }
      this.appliedMaterialDiagramRevision = this.materialDiagramRevision
      this.refreshDisplayMaterials()
    }
  }

  /** Whether this instance is backed by a static chunk that renders its own zero-copy ghost veil. */
  hasStaticGhostSupport(instanceIndex: number): boolean {
    return this.staticInstanceIndices.has(instanceIndex)
  }

  private ensureStaticShadowDepth(atlas: StaticSlotAtlas): MeshDepthMaterial {
    if (this.staticShadowDepth !== null) return this.staticShadowDepth
    const depth = new MeshDepthMaterial({ depthPacking: RGBADepthPacking })
    depth.userData.viewerSlotTex = atlas.textureUniform
    depth.onBeforeRender = (renderer) => { atlas.flush(renderer) }
    depth.onBeforeCompile = shader => {
      shader.uniforms.viewerSlotTex = atlas.textureUniform
      shader.vertexShader = shader.vertexShader
        .replace('#include <common>', `#include <common>
          attribute float aSlot;
          uniform highp sampler2D viewerSlotTex;`)
        .replace('#include <project_vertex>', `#include <project_vertex>
          {
            int viewerSlotIdx = int(aSlot + 0.5);
            int viewerSlotW = textureSize(viewerSlotTex, 0).x;
            vec4 viewerSlot = texelFetch(viewerSlotTex, ivec2(viewerSlotIdx % viewerSlotW, viewerSlotIdx / viewerSlotW), 0);
            if (viewerSlot.r < 0.0 || viewerSlot.a < 0.5) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
          }`)
    }
    depth.customProgramCacheKey = () => 'viewer-static-shadow-depth'
    this.staticShadowDepth = depth
    return depth
  }

  private ensureStaticGhostMesh(group: ViewerStaticChunkGroup): Mesh {
    if (group.ghostMesh !== undefined) return group.ghostMesh
    const atlas = this.staticSlotAtlas ?? group.slotAtlas
    if (this.staticGhostMaterial === null) {
      this.staticGhostMaterial = createStaticChunkGhostMaterial(atlas)
      if (this.clippingEnabled && this.clippingPlanes.length > 0) {
        this.staticGhostMaterial.clippingPlanes = this.clippingPlanes
        this.staticGhostMaterial.needsUpdate = true
      }
    }
    const sourceMesh = group.lodActive && group.lodMesh !== undefined ? group.lodMesh : group.mesh
    const ghostMesh = new Mesh(sourceMesh.geometry, this.staticGhostMaterial)
    ghostMesh.matrix.copy(sourceMesh.matrix)
    ghostMesh.matrixAutoUpdate = false
    ghostMesh.matrixWorldAutoUpdate = false
    ghostMesh.matrixWorld.copy(sourceMesh.matrixWorld)
    ghostMesh.frustumCulled = group.mesh.frustumCulled
    ghostMesh.castShadow = false
    ghostMesh.receiveShadow = false
    ghostMesh.raycast = () => {}
    group.ghostMesh = ghostMesh
    this.group.add(ghostMesh)
    return ghostMesh
  }

  private syncStaticChunkVisibility(group: ViewerStaticChunkGroup) {
    const showOpaque = group.opaqueVisibleCount > 0
    const useLod = group.lodActive && group.lodMesh !== undefined
    group.mesh.visible = showOpaque && !useLod
    if (group.lodMesh !== undefined) {
      group.lodMesh.visible = showOpaque && useLod
    }
    if (group.ghostVisibleCount > 0) {
      const ghostMesh = this.ensureStaticGhostMesh(group)
      const sourceMesh = useLod ? group.lodMesh! : group.mesh
      if (ghostMesh.geometry !== sourceMesh.geometry) {
        ghostMesh.geometry = sourceMesh.geometry
        ghostMesh.matrix.copy(sourceMesh.matrix)
        ghostMesh.matrixWorld.copy(sourceMesh.matrixWorld)
      }
      ghostMesh.visible = true
    } else if (group.ghostMesh !== undefined) {
      group.ghostMesh.visible = false
    }
  }

  /**
   * Switch distant static chunks between full detail and compact 12-tri/building proxy boxes
   * based on projected screen-space pixel size (with hysteresis to avoid popping).
   */
  updateChunkLod(camera: Camera, viewportHeightPx: number): boolean {
    if (this.isDisposed || !this.hasStaticLodChunks || viewportHeightPx <= 0) return false

    const isPerspective = camera instanceof PerspectiveCamera
    const isOrtho = camera instanceof OrthographicCamera
    if (!isPerspective && !isOrtho) return false

    let perspFactor = 0
    let orthoPxPerMeter = 0
    if (isPerspective) {
      const halfTan = Math.tan((camera.fov * Math.PI) / 360)
      if (halfTan <= 1e-6) return false
      perspFactor = viewportHeightPx / (2 * halfTan)
      camera.getWorldPosition(this.lodCameraPos)
    } else {
      const span = Math.abs(camera.top - camera.bottom) / Math.max(camera.zoom, 1e-6)
      if (span <= 1e-6) return false
      orthoPxPerMeter = viewportHeightPx / span
    }

    // Keep chunks containing selected elements at full detail so selection overlays match crisply.
    // For massive bulk selections (>2,048 items), disable LOD cleanly rather than risking unpinned selected chunks.
    this.lodSelectedGroups.clear()
    const disableAllLod = this.verticalOffsets.size > 0 || this.selectedExpressIDs.size > 2048
    if (!disableAllLod && this.selectedExpressIDs.size > 0) {
      const slotIndex = this.ensureExpressIdSlotIndex()
      for (const id of this.selectedExpressIDs) {
        const pairs = slotIndex.get(id)
        if (pairs === undefined) continue
        for (let p = 0; p < pairs.length; p += 2) {
          const g = this.mutableGroups[pairs[p]!]
          if (g?.kind === 'static') this.lodSelectedGroups.add(g)
        }
      }
    }

    // Conservative sub-5 px threshold: only distant city blocks simplify to 12-tri boxes
    // while midground/foreground towers stay 100% full detail.
    const LOD_ENTER_PX = 5
    const LOD_EXIT_PX = 7
    let changed = false

    for (let i = 0; i < this.mutableGroups.length; i++) {
      const group = this.mutableGroups[i]!
      if (group.kind !== 'static' || group.lodMesh === undefined) continue

      let nextLod = false
      if (!disableAllLod && group.visibleCount > 0 && !this.lodSelectedGroups.has(group)) {
        let pxPerMeter: number
        if (isPerspective) {
          if (group.lodWorldCenter === undefined || group.lodWorldRadius === undefined) {
            const localSphere = group.mesh.geometry.boundingSphere
            if (localSphere !== null) {
              const worldSphere = localSphere.clone().applyMatrix4(group.mesh.matrixWorld)
              group.lodWorldCenter = worldSphere.center
              group.lodWorldRadius = worldSphere.radius
            } else {
              group.lodWorldCenter = new Vector3().setFromMatrixPosition(group.mesh.matrixWorld)
              group.lodWorldRadius = 0
            }
          }
          const dist = Math.max(0.01, this.lodCameraPos.distanceTo(group.lodWorldCenter) - group.lodWorldRadius)
          pxPerMeter = perspFactor / dist
        } else {
          pxPerMeter = orthoPxPerMeter
        }
        const projectedPx = group.lodRepresentativeSize * pxPerMeter
        nextLod = group.lodActive ? projectedPx < LOD_EXIT_PX : projectedPx < LOD_ENTER_PX
      }

      if (nextLod !== group.lodActive) {
        group.lodActive = nextLod
        this.syncStaticChunkVisibility(group)
        changed = true
      }
    }

    this.lodSelectedGroups.clear()
    return changed
  }

  /** Lazily dequantize a Uint16 static chunk to Float32 before mutating vertex elevations for Explode. */
  private promoteQuantizedStaticChunk(group: ViewerStaticChunkGroup) {
    if (group.quantOrigin === undefined || group.quantScale === undefined) return
    const oldGeometry = group.mesh.geometry
    const posAttr = oldGeometry.getAttribute('position')
    if (!posAttr) return
    const srcU16 = posAttr.array as Uint16Array
    const f32 = new Float32Array(srcU16.length)
    const ox = group.quantOrigin[0], oy = group.quantOrigin[1], oz = group.quantOrigin[2]
    const sx = group.quantScale[0] / 65535
    const sy = group.quantScale[1] / 65535
    const sz = group.quantScale[2] / 65535
    for (let i = 0; i < srcU16.length; i += 3) {
      f32[i] = ox + srcU16[i]! * sx
      f32[i + 1] = oy + srcU16[i + 1]! * sy
      f32[i + 2] = oz + srcU16[i + 2]! * sz
    }
    // Build a fresh BufferGeometry sharing existing aSlot/index buffers and dispose the old
    // geometry (with only its Uint16 position attribute still attached) so Three.js frees the
    // old GPU position VBO immediately and invalidates any BufferGeometry-keyed caches.
    const slotAttr = oldGeometry.getAttribute('aSlot')
    const indexAttr = oldGeometry.getIndex()
    const newGeometry = new BufferGeometry()
    newGeometry.setAttribute('position', new BufferAttribute(f32, 3))
    if (slotAttr !== undefined) {
      newGeometry.setAttribute('aSlot', slotAttr)
      oldGeometry.deleteAttribute('aSlot')
    }
    if (indexAttr !== null) {
      newGeometry.setIndex(indexAttr)
      oldGeometry.setIndex(null)
    }
    newGeometry.computeBoundingBox()
    newGeometry.computeBoundingSphere()
    group.mesh.geometry = newGeometry
    oldGeometry.dispose()

    group.mesh.matrix.identity()
    if (group.batchOffset !== undefined) {
      group.mesh.matrix.makeTranslation(group.batchOffset[0], group.batchOffset[1], group.batchOffset[2])
    }
    group.mesh.matrixWorld.multiplyMatrices(this.group.matrixWorld, group.mesh.matrix)
    group.quantOrigin = undefined
    group.quantScale = undefined
    group.lodActive = false
    group.lodWorldCenter = undefined
    group.lodWorldRadius = undefined
    this.mutableStaticMatrixRevision++
    if (group.lodMesh !== undefined) group.lodMesh.visible = false
    if (group.ghostMesh !== undefined) {
      group.ghostMesh.geometry = newGeometry
      group.ghostMesh.matrix.copy(group.mesh.matrix)
      group.ghostMesh.matrixWorld.copy(group.mesh.matrixWorld)
    }
    this.syncStaticChunkVisibility(group)
  }

  private installStaticChunkRaycast(group: ViewerStaticChunkGroup) {
    const baseRaycast = Mesh.prototype.raycast
    group.mesh.raycast = function (raycaster, intersects) {
      if (group.visibleCount === 0) return
      const start = intersects.length
      baseRaycast.call(this, raycaster, intersects)
      if (intersects.length === start || group.visibleCount === group.sourceInstanceIndices.length) return
      const slotAttr = this.geometry.getAttribute('aSlot')
      if (!slotAttr) return
      let write = start
      for (let i = start; i < intersects.length; i++) {
        const hit = intersects[i]!
        const fv = hit.face?.a
        const localSlot = fv === undefined ? -1 : Math.round(slotAttr.getX(fv)) - group.slotBase
        if (localSlot >= 0 && group.visibility[localSlot] !== 0) {
          intersects[write++] = hit
        }
      }
      intersects.length = write
    }
  }

  getExpressIDForIntersection(intersection: Intersection): number | undefined {
    const entityIndex = this.entityIndexForIntersection(intersection)
    if (entityIndex === undefined) return undefined
    const expressID = this.renderData.entities.expressIDs[entityIndex]
    return expressID === undefined ? undefined : Number(expressID)
  }

  getExpressID(mesh: Object3D, slotId: number): number | undefined {
    this.assertActive()
    const group = this.groupByMesh.get(mesh)
    if (group === undefined) return undefined
    if (group.kind === 'fallback') return group.expressID
    const instanceIndex = group.kind === 'batched' || group.kind === 'static'
      ? group.sourceInstanceIndices[slotId]
      : group.drawnInstanceIndices[slotId]
    if (instanceIndex === undefined) return undefined
    const entityIndex = this.renderData.instances.entityIndices[instanceIndex]
    if (entityIndex === undefined) return undefined
    return Number(this.renderData.entities.expressIDs[entityIndex] ?? 0n)
  }

  isGhosted(expressID: number) {
    return this.ghostedExpressIDs.has(expressID) && !this.selectedExpressIDs.has(expressID)
  }

  /** A standalone copy of one geometry, sized for BatchedMesh.addGeometry(). */
  tightGeometry(geometryIndex: number) {
    if (this.renderData.vertexChunks.length > 0 && this.renderData.indexChunks.length > 0) {
      return createTightGeometry(this.renderData, geometryIndex, true)
    }
    return this.createOverlayGeometry(geometryIndex) ?? new BufferGeometry()
  }

  isSelected(expressID: number) {
    return this.selectedExpressIDs.has(expressID)
  }

  /** A ghost or receding compare glass: drawn as a veil, so picking looks through it. */
  isSeeThrough(expressID: number, mesh: Object3D) {
    if (this.isSelected(expressID)) return false
    const group = this.groupByMesh.get(mesh)
    return this.ghostedExpressIDs.has(expressID) || (!!group && this.contextGlass(expressID, group.material))
  }

  private expressIDForInstance(instanceIndex: number): number {
    const entityIndex = this.renderData.instances.entityIndices[instanceIndex] ?? 0
    return Number(this.renderData.entities.expressIDs[entityIndex] ?? 0n)
  }

  private localMatrixForInstance(
    instanceIndex: number,
    target: Matrix4,
    batchOffset?: readonly [number, number, number],
  ): Matrix4 {
    target.fromArray(this.renderData.instances.matrices, instanceIndex * 16)
    if (batchOffset !== undefined) {
      target.elements[12] -= batchOffset[0]
      target.elements[13] -= batchOffset[1]
      target.elements[14] -= batchOffset[2]
    }
    const offset = this.verticalOffsets.get(this.expressIDForInstance(instanceIndex)) ?? 0
    if (offset !== 0) {
      target.elements[12] += this.localElevationAxis.x * offset
      target.elements[13] += this.localElevationAxis.y * offset
      target.elements[14] += this.localElevationAxis.z * offset
    }
    return target
  }

  private getLinearMaterialRgb(): Float32Array {
    const count = this.renderData.materials.count
    if (this.linearMaterialRgb !== null && this.linearMaterialCount === count) {
      return this.linearMaterialRgb
    }
    const rgb = new Float32Array(count * 3)
    const rgba = this.renderData.materials.rgba
    const tmp = new Color()
    for (let i = 0; i < count; i++) {
      const o = i * 4
      tmp.setRGB(rgba[o] ?? 1, rgba[o + 1] ?? 1, rgba[o + 2] ?? 1, SRGBColorSpace)
      const d = i * 3
      rgb[d] = tmp.r
      rgb[d + 1] = tmp.g
      rgb[d + 2] = tmp.b
    }
    this.linearMaterialRgb = rgb
    this.linearMaterialCount = count
    return rgb
  }

  private parseHexColor(hex: string): Color {
    let cached = this.hexColorCache.get(hex)
    if (cached === undefined) {
      cached = new Color(hex)
      this.hexColorCache.set(hex, cached)
    }
    return cached
  }

  private instanceBaseColor(instanceIndex: number, target: Color): Color {
    const materialIndex = this.renderData.instances.materialIndices[instanceIndex] ?? 0
    if (this.materialDiagramColors != null && !this.compared) {
      const info = viewerMaterial(this.renderData, materialIndex)
      return target.copy(this.parseHexColor(this.materialDiagramColors.get(info.key) ?? info.suggestedColor))
    }
    const rgb = this.getLinearMaterialRgb()
    const offset = materialIndex * 3
    return target.setRGB(rgb[offset] ?? 1, rgb[offset + 1] ?? 1, rgb[offset + 2] ?? 1)
  }

  private writeStaticSlotColor(group: ViewerStaticChunkGroup, slot: number, color: Color) {
    const visible = group.visibility[slot] === 1
    const wasGhosted = group.ghosted[slot] === 1
    const isGhosted = color.r < 0
    if (wasGhosted !== isGhosted) {
      group.ghosted[slot] = isGhosted ? 1 : 0
      if (visible) {
        group.opaqueVisibleCount += isGhosted ? -1 : 1
        group.ghostVisibleCount += isGhosted ? 1 : -1
        this.syncStaticChunkVisibility(group)
      }
    }
    group.slotAtlas.writeSlot(
      group.slotBase + slot,
      color.r,
      color.g,
      color.b,
      visible ? 1 : 0,
    )
  }

  private ensureExpressIdSlotIndex(): Map<number, number[]> {
    if (this.expressIdToSlots !== null) return this.expressIdToSlots
    const index = new Map<number, number[]>()
    for (let g = 0; g < this.mutableGroups.length; g++) {
      const group = this.mutableGroups[g]!
      if (group.kind === 'fallback') {
        const list = index.get(group.expressID)
        if (list !== undefined) list.push(g, -1)
        else index.set(group.expressID, [g, -1])
      } else {
        const instances = group.sourceInstanceIndices
        for (let slot = 0; slot < instances.length; slot++) {
          const id = this.expressIDForInstance(instances[slot]!)
          const list = index.get(id)
          if (list !== undefined) list.push(g, slot)
          else index.set(id, [g, slot])
        }
      }
    }
    this.expressIdToSlots = index
    return index
  }

  private uncoloredInstanceColor(material: MeshStandardMaterial): Color {
    if (!this.appearanceColors.size) return new Color(0xffffff)
    // Semantic colors whiten the shared material. Restore its underlying IFC
    // or diagram color on slots that a sparse BCF coloring does not mention.
    const info = this.materialInfoByMaterial.get(material)
    if (this.materialDiagramColors && info) return new Color(this.materialDiagramColors.get(info.key) ?? info.suggestedColor)
    return this.baseMaterialColors.get(material)!
  }

  private contextGlass(expressID: number, material: MeshStandardMaterial) {
    return !!this.compared && !this.compared.has(expressID) && !isOpaque(this.baseMaterialRenderStates.get(material)!.opacity)
  }

  private compareMix(expressID: number, materialName: string) {
    if (!this.compared) return -1
    if (this.compared.has(expressID)) return 0
    return /frame|mullion/i.test(materialName) ? theme.compare.frameRecede : theme.compare.recede
  }

  private appearanceColorForInstance(
    instanceIndex: number,
    target: Color,
    fallback: Color,
    material: MeshStandardMaterial,
    colorBatched = false,
  ): Color {
    const expressID = this.expressIDForInstance(instanceIndex)
    const semantic = this.appearanceColors.get(expressID)
    if (semantic === undefined) target.copy(fallback)
    else target.copy(this.parseHexColor(semantic))
    const selected = this.selectedExpressIDs.has(expressID)
    if (this.dimmedExpressIDs.has(expressID)) target.multiplyScalar(0.28)
    if (selected) target.g = -1
    const materialName = colorBatched
      ? (this.renderData.materials.name(this.renderData.instances.materialIndices[instanceIndex] ?? 0) ?? '')
      : material.name
    const mix = this.compareMix(expressID, materialName)
    if (mix >= 0) target.b = -1 - mix
    if (!selected && (this.ghostedExpressIDs.has(expressID) || this.contextGlass(expressID, material))) target.r = -1
    return target
  }

  private writeInstancedAppearance(group: ViewerInstancedGroup) {
    if (group.mesh.instanceColor === null) {
      group.mesh.instanceColor = new InstancedBufferAttribute(
        new Float32Array(group.sourceInstanceIndices.length * 3),
        3,
      )
    }
    const color = new Color()
    const fallback = this.uncoloredInstanceColor(group.material)
    for (let slot = 0; slot < group.drawnInstanceIndices.length; slot++) {
      group.mesh.setColorAt(
        slot,
        this.appearanceColorForInstance(group.drawnInstanceIndices[slot]!, color, fallback, group.material),
      )
    }
    group.mesh.instanceColor.needsUpdate = true
  }

  entityIndexForIntersection(intersection: Intersection): number | undefined {
    this.assertActive()
    const group = this.groupByMesh.get(intersection.object)
    if (group === undefined) return undefined
    if (group.kind === 'fallback') {
      return this.renderData.instances.entityIndices[group.instanceIndex]
    }
    if (group.kind === 'static') {
      const faceVertex = intersection.face?.a
      if (faceVertex === undefined) return undefined
      const slotAttr = group.mesh.geometry.getAttribute('aSlot')
      if (!slotAttr) return undefined
      const slotId = Math.round(slotAttr.getX(faceVertex)) - group.slotBase
      if (slotId < 0 || group.visibility[slotId] === 0) return undefined
      const instanceIndex = group.sourceInstanceIndices[slotId]
      return instanceIndex === undefined ? undefined : this.renderData.instances.entityIndices[instanceIndex]
    }
    const slotId = group.kind === 'batched'
      ? intersection.batchId
      : intersection.instanceId
    if (slotId === undefined) return undefined
    const instanceIndex = group.kind === 'batched'
      ? group.sourceInstanceIndices[slotId]
      : group.drawnInstanceIndices[slotId]
    if (instanceIndex === undefined) return undefined
    return this.renderData.instances.entityIndices[instanceIndex]
  }

  private applyGroupVisibility(group: ViewerRenderGroup, visibleIds: ReadonlySet<number>): number {
    let changes = 0
    if (group.kind === 'fallback') {
      const visible = visibleIds.has(group.expressID)
      if (group.visible === visible) return 0
      group.visible = visible
      group.mesh.visible = visible
      return 1
    }

    if (group.kind === 'static') {
      for (let sourceId = 0; sourceId < group.sourceInstanceIndices.length; sourceId++) {
        const instanceIndex = group.sourceInstanceIndices[sourceId]!
        const entityIndex = this.renderData.instances.entityIndices[instanceIndex] ?? 0
        const expressID = Number(this.renderData.entities.expressIDs[entityIndex] ?? 0n)
        const visible = visibleIds.has(expressID) ? 1 : 0
        if (group.visibility[sourceId] === visible) continue
        group.visibility[sourceId] = visible
        const delta = visible === 1 ? 1 : -1
        group.visibleCount += delta
        if (group.ghosted[sourceId] === 1) group.ghostVisibleCount += delta
        else group.opaqueVisibleCount += delta
        group.slotAtlas.writeSlotAlpha(group.slotBase + sourceId, visible)
        changes++
      }
      if (changes > 0) this.syncStaticChunkVisibility(group)
      return changes
    }

    if (group.kind === 'batched') {
      for (let sourceId = 0; sourceId < group.sourceInstanceIndices.length; sourceId++) {
        const instanceIndex = group.sourceInstanceIndices[sourceId]!
        const entityIndex = this.renderData.instances.entityIndices[instanceIndex] ?? 0
        const expressID = Number(this.renderData.entities.expressIDs[entityIndex] ?? 0n)
        const visible = visibleIds.has(expressID) ? 1 : 0
        if (group.visibility[sourceId] === visible) continue
        group.visibility[sourceId] = visible
        group.mesh.setVisibleAt(sourceId, visible === 1)
        changes++
      }
      return changes
    }

    let changed = false
    for (let sourceId = 0; sourceId < group.sourceInstanceIndices.length; sourceId++) {
      const instanceIndex = group.sourceInstanceIndices[sourceId]!
      const expressID = this.expressIDForInstance(instanceIndex)
      const visible = visibleIds.has(expressID) ? 1 : 0
      if (group.visibility[sourceId] !== visible) {
        group.visibility[sourceId] = visible
        changed = true
        changes++
      }
    }
    if (!changed) return 0

    const matrices = group.mesh.instanceMatrix.array
    const matrix = new Matrix4()
    let targetId = 0
    group.drawnInstanceIndices.length = 0
    for (let sourceId = 0; sourceId < group.sourceInstanceIndices.length; sourceId++) {
      if (group.visibility[sourceId] === 0) continue
      const instanceIndex = group.sourceInstanceIndices[sourceId]!
      this.localMatrixForInstance(instanceIndex, matrix).toArray(matrices, targetId * 16)
      group.drawnInstanceIndices.push(instanceIndex)
      targetId++
    }
    group.mesh.count = targetId
    group.mesh.instanceMatrix.needsUpdate = true
    group.mesh.computeBoundingBox()
    group.mesh.computeBoundingSphere()
    this.writeInstancedAppearance(group)
    return changes
  }

  setVisibleExpressIDs(visibleIds: ReadonlySet<number>, allItemsVisible = false) {
    this.assertActive()
    this.visibleExpressIDs = allItemsVisible ? null : visibleIds
    if (allItemsVisible && this.allItemsVisible) return 0
    let changes = 0
    for (const group of this.mutableGroups) {
      changes += this.applyGroupVisibility(group, visibleIds)
    }
    this.allItemsVisible = allItemsVisible
    return changes
  }

  private applyGroupVerticalOffsets(group: ViewerRenderGroup, local: Matrix4) {
    if (group.kind === 'fallback') {
      group.mesh.matrix.copy(this.localMatrixForInstance(group.instanceIndex, local))
      group.mesh.matrixWorld.multiplyMatrices(this.group.matrixWorld, group.mesh.matrix)
      return
    }
    if (group.kind === 'static') {
      const ax = this.localElevationAxis.x
      const ay = this.localElevationAxis.y
      const az = this.localElevationAxis.z
      let changed = false
      let posAttr = group.mesh.geometry.getAttribute('position')
      if (!posAttr) return
      let positions = posAttr.array as Float32Array
      for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
        const nextOff = this.verticalOffsets.get(this.expressIDForInstance(group.sourceInstanceIndices[slot]!)) ?? 0
        const prevOff = group.slotAppliedOffsets[slot] ?? 0
        const delta = nextOff - prevOff
        if (delta === 0) continue
        if (group.quantOrigin !== undefined) {
          this.promoteQuantizedStaticChunk(group)
          posAttr = group.mesh.geometry.getAttribute('position')!
          positions = posAttr.array as Float32Array
        }
        group.slotAppliedOffsets[slot] = nextOff
        const dx = ax * delta, dy = ay * delta, dz = az * delta
        const vStart = (group.slotVertexStarts[slot] ?? 0) * 3
        const vEnd = vStart + (group.slotVertexCounts[slot] ?? 0) * 3
        for (let i = vStart; i < vEnd; i += 3) {
          positions[i]! += dx
          positions[i + 1]! += dy
          positions[i + 2]! += dz
        }
        changed = true
      }
      if (changed) {
        posAttr.needsUpdate = true
        group.mesh.geometry.computeBoundingBox()
        group.mesh.geometry.computeBoundingSphere()
        group.lodWorldCenter = undefined
        group.lodWorldRadius = undefined
      }
      return
    }
    if (group.kind === 'batched') {
      for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
        group.mesh.setMatrixAt(
          slot,
          this.localMatrixForInstance(group.sourceInstanceIndices[slot]!, local, group.batchOffset),
        )
      }
      group.mesh.computeBoundingBox()
      group.mesh.computeBoundingSphere()
      return
    }
    const matrices = group.mesh.instanceMatrix.array
    for (let slot = 0; slot < group.drawnInstanceIndices.length; slot++) {
      this.localMatrixForInstance(group.drawnInstanceIndices[slot]!, local)
        .toArray(matrices, slot * 16)
    }
    group.mesh.instanceMatrix.needsUpdate = true
    group.mesh.computeBoundingBox()
    group.mesh.computeBoundingSphere()
  }

  /** Move products along the viewer's Y-up elevation axis without rebuilding batches. */
  setVerticalOffsets(offsets: ReadonlyMap<number, number>) {
    this.assertActive()
    if (offsets.size === 0 && this.verticalOffsets.size === 0) return
    this.verticalOffsets = new Map(offsets)
    const local = new Matrix4()

    for (const group of this.mutableGroups) {
      this.applyGroupVerticalOffsets(group, local)
    }
    this.group.updateMatrixWorld(true)
  }

  private applyGroupAppearance(group: ViewerRenderGroup, color: Color, instanceFallback: Color) {
    const semanticMode = this.appearanceColors.size > 0
    if (group.kind === 'fallback') {
      const expressID = group.expressID
      const hasInstanceAppearance = !!this.compared || semanticMode
        || this.dimmedExpressIDs.has(expressID)
        || this.ghostedExpressIDs.has(expressID)
        || this.selectedExpressIDs.has(expressID)
      if (!hasInstanceAppearance) {
        const material = group.appearanceMaterial
        if (material !== undefined) {
          group.mesh.material = group.material
          this.materials.delete(material)
          this.forgetToonMaterial(material)
          material.dispose()
          delete group.appearanceMaterial
        }
        group.mesh.castShadow = this.allowShadows && isOpaque(group.material.opacity)
        group.mesh.receiveShadow = group.mesh.castShadow
        return
      }
      let material = group.appearanceMaterial
      if (material === undefined) {
        material = group.material.clone()
        applyViewerAppearanceShader(material)
        group.appearanceMaterial = material
        group.mesh.material = material
        this.materials.add(material)
      }
      const semantic = this.appearanceColors.get(expressID)
      const selected = this.selectedExpressIDs.has(expressID)
      const ghosted = this.ghostedExpressIDs.has(expressID) && !selected
      const baseState = this.activeBaseRenderState(group.material)
      material.color.copy(semantic === undefined
        ? semanticMode ? this.uncoloredInstanceColor(group.material) : group.material.color
        : color.set(semantic))
      const mix = this.compareMix(expressID, group.material.name)
      const compareUniform = material.userData.viewerCompare ??= { value: -1 }
      const selectionUniform = material.userData.viewerSelected ??= { value: 0 }
      compareUniform.value = mix
      selectionUniform.value = selected ? 1 : 0
      material.visible = !ghosted && (selected || !this.contextGlass(expressID, group.material))
      if (this.dimmedExpressIDs.has(expressID)) material.color.multiplyScalar(0.28)
      const baseOpacity = this.forceOpaque ? 1 : baseState.opacity
      material.opacity = selected ? 1 : baseOpacity
      material.transparent = (!this.forceOpaque && baseState.transparent) || ghosted
      material.depthWrite = (this.forceOpaque || baseState.depthWrite) && !ghosted
      material.alphaHash = false
      material.forceSinglePass = material.transparent || (!this.forceOpaque && baseState.forceSinglePass)
      material.needsUpdate = true
      group.mesh.castShadow = this.allowShadows && !ghosted && (this.forceOpaque || isOpaque(baseState.opacity))
      group.mesh.receiveShadow = group.mesh.castShadow
      return
    }
    if (group.kind === 'static') {
      for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
        const instanceIndex = group.sourceInstanceIndices[slot]!
        const fallback = this.instanceBaseColor(instanceIndex, instanceFallback)
        this.writeStaticSlotColor(
          group,
          slot,
          this.appearanceColorForInstance(instanceIndex, color, fallback, group.material, true),
        )
      }
      return
    }
    if (group.kind === 'batched') {
      group.mesh.sortObjects = group.material.transparent
      if (group.colorBatched) {
        for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
          const instanceIndex = group.sourceInstanceIndices[slot]!
          const fallback = this.instanceBaseColor(instanceIndex, instanceFallback)
          group.mesh.setColorAt(
            slot,
            this.appearanceColorForInstance(instanceIndex, color, fallback, group.material, true),
          )
        }
      } else {
        const fallback = this.uncoloredInstanceColor(group.material)
        for (let slot = 0; slot < group.sourceInstanceIndices.length; slot++) {
          group.mesh.setColorAt(
            slot,
            this.appearanceColorForInstance(group.sourceInstanceIndices[slot]!, color, fallback, group.material),
          )
        }
      }
      return
    }
    this.writeInstancedAppearance(group)
  }

  private applySingleSlotAppearance(
    group: ViewerRenderGroup,
    slot: number,
    color: Color,
    instanceFallback: Color,
  ) {
    if (group.kind === 'fallback') {
      this.applyGroupAppearance(group, color, instanceFallback)
      if (this.toonShading) {
        const source = group.appearanceMaterial ?? group.material
        group.mesh.material = this.toonMaterialFor(source)
      }
      return
    }
    if (group.kind === 'static') {
      const instanceIndex = group.sourceInstanceIndices[slot]
      if (instanceIndex === undefined) return
      const fallback = this.instanceBaseColor(instanceIndex, instanceFallback)
      this.writeStaticSlotColor(
        group,
        slot,
        this.appearanceColorForInstance(instanceIndex, color, fallback, group.material, true),
      )
      return
    }
    if (group.kind === 'batched') {
      const instanceIndex = group.sourceInstanceIndices[slot]
      if (instanceIndex === undefined) return
      const fallback = group.colorBatched
        ? this.instanceBaseColor(instanceIndex, instanceFallback)
        : this.uncoloredInstanceColor(group.material)
      group.mesh.setColorAt(
        slot,
        this.appearanceColorForInstance(instanceIndex, color, fallback, group.material, !!group.colorBatched),
      )
      return
    }
    // Instanced group: find drawn slot (only when visible) and update single color.
    const instanceIndex = group.sourceInstanceIndices[slot]
    if (instanceIndex === undefined) return
    const drawnSlot = group.drawnInstanceIndices.indexOf(instanceIndex)
    if (drawnSlot < 0) return
    if (group.mesh.instanceColor === null) {
      this.writeInstancedAppearance(group)
      return
    }
    const fallback = this.uncoloredInstanceColor(group.material)
    group.mesh.setColorAt(
      drawnSlot,
      this.appearanceColorForInstance(instanceIndex, color, fallback, group.material),
    )
    group.mesh.instanceColor.needsUpdate = true
  }

  /** Apply per-instance semantic, visibility-focus, and selection appearance. */
  setAppearance(
    colors: ReadonlyMap<number, string>,
    dimmedExpressIDs: ReadonlySet<number>,
    ghostedExpressIDs: ReadonlySet<number> = EMPTY_ID_SET,
    forceOpaque = false,
    selectedExpressIDs: ReadonlySet<number> = EMPTY_ID_SET,
    compared?: ReadonlyMap<number, IfcCompareProductStatus>,
  ) {
    this.assertActive()
    const hasCustomAppearance = colors.size > 0
      || dimmedExpressIDs.size > 0
      || ghostedExpressIDs.size > 0
      || forceOpaque
      || selectedExpressIDs.size > 0
      || compared !== undefined
    if (!hasCustomAppearance && !this.hasCustomAppearance) return

    const sameMap = <V,>(next: ReadonlyMap<number, V> | undefined, prev: ReadonlyMap<number, V> | undefined): boolean => {
      if (next === undefined || prev === undefined) return next === prev
      if (next.size === 0 && prev.size === 0) return true
      if (next.size !== prev.size) return false
      if (next === prev) return true
      for (const [k, v] of next) if (prev.get(k) !== v) return false
      return true
    }
    const sameSet = (next: ReadonlySet<number>, prev: ReadonlySet<number>): boolean => {
      if (next.size === 0 && prev.size === 0) return true
      if (next.size !== prev.size) return false
      if (next === prev) return true
      for (const id of next) if (!prev.has(id)) return false
      return true
    }

    const sameColors = sameMap(colors, this.appearanceColors)
    const sameDimmed = sameSet(dimmedExpressIDs, this.dimmedExpressIDs)
    const sameGhosted = sameSet(ghostedExpressIDs, this.ghostedExpressIDs)
    const sameCompared = sameMap(compared, this.compared)
    const sameForceOpaque = forceOpaque === this.forceOpaque
    const sameDiagram = this.appliedMaterialDiagramRevision === this.materialDiagramRevision

    // Incremental fast-path when ONLY selectedExpressIDs changed: touch only the ~1-2
    // symmetric-difference slots instead of rewriting all 250k instances & full atlas.
    if (sameColors && sameDimmed && sameGhosted && sameCompared && sameForceOpaque && sameDiagram) {
      const changedIds: number[] = []
      for (const id of this.selectedExpressIDs) {
        if (!selectedExpressIDs.has(id)) changedIds.push(id)
      }
      for (const id of selectedExpressIDs) {
        if (!this.selectedExpressIDs.has(id)) changedIds.push(id)
      }
      this.selectedExpressIDs = selectedExpressIDs.size > 0 ? new Set(selectedExpressIDs) : EMPTY_ID_SET
      this.hasCustomAppearance = hasCustomAppearance
      if (changedIds.length === 0) return
      if (changedIds.length <= 2048) {
        const slotIndex = this.ensureExpressIdSlotIndex()
        const color = new Color()
        const instanceFallback = new Color()
        for (let i = 0; i < changedIds.length; i++) {
          const pairs = slotIndex.get(changedIds[i]!)
          if (pairs === undefined) continue
          for (let p = 0; p < pairs.length; p += 2) {
            const group = this.mutableGroups[pairs[p]!]
            if (group !== undefined) {
              this.applySingleSlotAppearance(group, pairs[p + 1]!, color, instanceFallback)
            }
          }
        }
        return
      }
    }

    this.applyFullAppearance(
      colors,
      dimmedExpressIDs,
      ghostedExpressIDs,
      forceOpaque,
      selectedExpressIDs,
      compared,
    )
  }

  private applyFullAppearance(
    colors: ReadonlyMap<number, string>,
    dimmedExpressIDs: ReadonlySet<number>,
    ghostedExpressIDs: ReadonlySet<number>,
    forceOpaque: boolean,
    selectedExpressIDs: ReadonlySet<number>,
    compared?: ReadonlyMap<number, IfcCompareProductStatus>,
  ) {
    const hasCustomAppearance = colors.size > 0
      || dimmedExpressIDs.size > 0
      || ghostedExpressIDs.size > 0
      || forceOpaque
      || selectedExpressIDs.size > 0
      || compared !== undefined

    // Snapshot appearance collections into owned copies so caller in-place mutations
    // of any size never silently bypass subsequent repaints.
    this.appearanceColors = colors.size === 0 ? EMPTY_COLOR_MAP : new Map(colors)
    this.dimmedExpressIDs = dimmedExpressIDs.size === 0 ? EMPTY_ID_SET : new Set(dimmedExpressIDs)
    this.ghostedExpressIDs = ghostedExpressIDs.size === 0 ? EMPTY_ID_SET : new Set(ghostedExpressIDs)
    this.compared = compared === undefined ? undefined : new Map(compared)
    this.forceOpaque = forceOpaque
    this.selectedExpressIDs = selectedExpressIDs.size > 0 ? new Set(selectedExpressIDs) : EMPTY_ID_SET
    this.appliedMaterialDiagramRevision = this.materialDiagramRevision
    const semanticMode = colors.size > 0
    for (const [material, original] of this.baseMaterialColors) {
      if (this.colorBatchedMaterials.has(material)) {
        material.color.setRGB(1, 1, 1)
        continue
      }
      const info = this.materialInfoByMaterial.get(material)
      const diagramColor = info === undefined || this.materialDiagramColors == null
        ? undefined
        : this.materialDiagramColors.get(info.key) ?? info.suggestedColor
      material.color.copy(semanticMode
        ? this.parseHexColor('#ffffff')
        : compared || diagramColor === undefined ? original : this.parseHexColor(diagramColor))
      const baseState = this.activeBaseRenderState(material)
      material.opacity = forceOpaque ? 1 : baseState.opacity
      const transparent = !forceOpaque && baseState.transparent
      const depthWrite = forceOpaque ? true : baseState.depthWrite
      if (material.transparent !== transparent
        || material.depthWrite !== depthWrite
        || material.alphaHash) {
        material.transparent = transparent
        material.depthWrite = depthWrite
        material.alphaHash = false
        material.needsUpdate = true
      }
      material.forceSinglePass = transparent || (!forceOpaque && baseState.forceSinglePass)
    }

    const color = new Color()
    const instanceFallback = new Color()
    for (const group of this.mutableGroups) {
      this.applyGroupAppearance(group, color, instanceFallback)
    }
    this.hasCustomAppearance = hasCustomAppearance
    this.refreshDisplayMaterials()
  }

  setClipping(enabled: boolean, planes: Plane[]) {
    this.assertActive()
    this.clippingEnabled = enabled
    this.clippingPlanes = enabled ? planes : []
    for (const material of this.materials) {
      const nextPlanes = enabled ? planes : []
      const shaderShapeChanged = (material.clippingPlanes?.length ?? 0) !== nextPlanes.length
        || material.clipShadows !== enabled
      material.clippingPlanes = nextPlanes
      material.clipShadows = enabled
      if (shaderShapeChanged) material.needsUpdate = true
    }
    if (this.staticGhostMaterial !== null) {
      const nextPlanes = enabled ? planes : []
      const shaderShapeChanged = (this.staticGhostMaterial.clippingPlanes?.length ?? 0) !== nextPlanes.length
      this.staticGhostMaterial.clippingPlanes = nextPlanes
      if (shaderShapeChanged) this.staticGhostMaterial.needsUpdate = true
    }
    this.refreshDisplayMaterials()
  }

  dispose() {
    if (this.isDisposed) return
    this.isDisposed = true
    this.streamListeners.clear()
    this.group.clear()
    for (const group of this.mutableGroups) {
      if (group.kind === 'static') {
        group.mesh.geometry.dispose()
        group.lodMesh?.geometry.dispose()
        group.lodMesh = undefined
        group.ghostMesh = undefined
      } else if (group.kind !== 'fallback') {
        group.mesh.dispose()
      }
    }
    this.hasStaticLodChunks = false
    this.lodSelectedGroups.clear()
    this.staticSlotAtlas?.dispose()
    this.staticSlotAtlas = null
    this.staticGhostMaterial?.dispose()
    this.staticGhostMaterial = null
    this.staticShadowDepth?.dispose()
    this.staticShadowDepth = null
    this.staticInstanceIndices.clear()
    for (const material of this.materials) material.dispose()
    this.materials.clear()
    this.colorBatchedMaterials.clear()
    for (const material of this.toonMaterials.values()) material.dispose()
    this.toonMaterials.clear()
    this.shadowDepth.dispose()
    this.toonGradient?.dispose()
    this.toonGradient = null
    for (const geometry of this.mutableGeometries) geometry?.dispose()
    // Release CPU references so an idle React alternate fiber cannot pin ~200 MB post-removal.
    this.renderData = EMPTY_RENDER_DATA
    this.mutableGroups.length = 0
    this.mutableFallbackItems.length = 0
    this.mutableGeometries.length = 0
    this.batchedGeometryLookup.clear()
    this.staticGeometryLookup.clear()
    this.baseMaterialColors.clear()
    this.baseMaterialRenderStates.clear()
    this.materialInfoByMaterial.clear()
    this.expressIdToSlots = null
    this.linearMaterialRgb = null
    this.linearMaterialCount = 0
    this.hexColorCache.clear()
    this.verticalOffsets.clear()
    this.appearanceColors = EMPTY_COLOR_MAP
    this.dimmedExpressIDs = EMPTY_ID_SET
    this.ghostedExpressIDs = EMPTY_ID_SET
    this.compared = undefined
    this.selectedExpressIDs = EMPTY_ID_SET
    this.visibleExpressIDs = null
    this.worldMatricesData = new Float32Array(0)
    this.worldMatrixCount = 0
  }

  private assertActive() {
    if (this.isDisposed) throw new Error('ViewerRenderResources has been disposed')
  }
}

export function createViewerRenderResources(renderData: IfcRenderData, rootMatrix?: Matrix4) {
  return new ViewerRenderResources(renderData, rootMatrix)
}
