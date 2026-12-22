import { sceneTheme as theme } from './lib/scene-theme'
import AuthoringOverlay from './components/AuthoringOverlay'
import { authoringStore, useAuthoring } from './stores/authoring-store'
import { Bounds, Edges, GizmoHelper, GizmoViewcube, Grid, Html, Line, OrbitControls, OrthographicCamera, PerspectiveCamera, PivotControls, ScreenSizer, useBounds } from '@react-three/drei'
import { addAfterEffect, Canvas, type ThreeEvent, useFrame, useThree } from '@react-three/fiber'
import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type RefObject } from 'react'
import { shallow } from 'zustand/shallow'
import ByogOverlay from './components/ByogOverlay'
import { useImportPreview } from './stores/import-preview-store'
import { lensResult, useIdsStore } from './stores/ids-store'
import { createRenderModelsSelector } from './lib/render-models'
import { activePlanes, cameraPose, restoreCamera } from './lib/bcf-viewer'
import { registerReviewScene, useBcfStore } from './stores/bcf-store'
import { PRODUCT_FIT, PRODUCT_MIN_DISTANCE, productView, raisedView, registerScopeFramer } from './lib/scope-camera'
import { PHONE_CUBE_SCALE, viewCubeMargin, viewCubeRect } from './lib/view-cube-layout'
import {
  Box3,
  Box3Helper,
  Color,
  BufferGeometry,
  DirectionalLight,
  DoubleSide,
  EdgesGeometry,
  Euler,
  Float32BufferAttribute,
  Group,
  Matrix4,
  Mesh,
  MeshBasicMaterial,
  MOUSE,
  Plane,
  Quaternion,
  Raycaster,
  Sphere,
  Spherical,
  Vector2,
  Vector3,
  OrthographicCamera as ThreeOrthographicCamera,
  PerspectiveCamera as ThreePerspectiveCamera,
} from 'three'
import type { OrbitControls as OrbitControlsImpl } from 'three-stdlib'
import { LineSegments2 } from 'three/examples/jsm/lines/LineSegments2.js'
import { LineSegmentsGeometry } from 'three/examples/jsm/lines/LineSegmentsGeometry.js'
import { LineMaterial } from 'three/examples/jsm/lines/LineMaterial.js'
import { mergeGeometries } from 'three/examples/jsm/utils/BufferGeometryUtils.js'
import { MeasurementOverlay } from './components/MeasurementOverlay'
import DisplayEffects from './components/DisplayEffects'
import TranslucentInstances from './components/TranslucentInstances'
import { roomColorMap } from './lib/room-data'
import { OccludedHtml } from './components/OccludedHtml'
import { isOpaque, type ViewerRenderMesh, type ViewerRenderResources } from './lib/batched-mesh-groups'
import { instancesForExpressID } from './lib/model-lookup'
import { BVH_INSTANCE_THRESHOLD, pickStaticChunksWithBvh } from './lib/raycast-bvh'
import {
  cameraSnapAngles,
  MAX_POLAR_ANGLE,
  MIN_POLAR_ANGLE,
  shortestAngleDelta,
} from './lib/cad-navigation'
import { applyCameraClipping, cameraClippingBounds } from './lib/camera-clipping'
import { displayModeUsesEffects, displayModeUsesToon, type ViewerDisplayMode } from './lib/display-modes'
import { createFrameBudget } from './lib/frame-budget'
import { outlineBatches } from './lib/outline-batches'
import { extendIssueMarkerBounds, issueAppearance, issueFailures, hasIssueMesh, issueMarkerInstance, ORIGIN_COLORS } from './lib/geometry-issues'
import { createIssueSnapshotCapture } from './lib/issue-snapshot'
import {
  cappedDatumLabelKeys,
  MAX_VISIBLE_DATUM_LABELS,
} from './lib/label-occlusion'
import type { SectionOutlineController, SectionOutlineResult } from './lib/section-outline-controller'
import {
  CROP_EDGE_RENDER_ORDER,
  CROP_FACE_RENDER_ORDER,
  CROP_HANDLE_RENDER_ORDER,
  createSectionFillMaterial,
  createSectionOutlineMaterial,
  SECTION_FILL_RENDER_ORDER,
  SECTION_OUTLINE_RENDER_ORDER,
  sectionOutlineClippingPlanes,
} from './lib/section-outline-rendering'
import {
  clipGridPointsToCrop,
  cropBoundsToBox,
  cropContainsElevation,
  cropContainsPoint,
  cropFacePose,
  datumFootprint,
  datumFootprintPoints,
  extendGridPoints,
  gridAxisKey,
  gridDatumRange,
  productVerticalOffsets,
  levelVerticalOffsets,
  modelBoundsBoxWithOffsets,
  selectionBox,
  setCropFace,
  translateCropBounds,
  type CropFace,
} from './lib/viewer-spatial'
import { semanticColorMap, type ViewerColorMode } from './lib/viewer-semantics'
import { instanceIntersectsClippingPlanes } from './lib/material-legend'
import { instanceIsVisible, openingIsVisible } from './lib/instance-visibility'
import {
  boxMatchesWindowSelection,
  screenRect,
  windowSelectionMode,
  type ScreenPoint,
} from './lib/window-selection'
import { publishMiniMapCameraPose, subscribeMiniMapJump } from './lib/minimap'
import {
  blocksWalkMovement,
  clearestWalkHeading,
  clampWalkPitch,
  closestLandingElevation,
  supportedFloorElevation,
  WALK_EYE_HEIGHT,
  WALK_MOUSE_SENSITIVITY,
  WALK_SPEED,
  WALK_VERTICAL_SPEED,
  WALK_WALL_CLEARANCE,
  walkDirection,
  walkInput,
} from './lib/walk-navigation'
import { clipDrag, clipShown, useViewerStore, viewerStore } from './stores/viewer-store'
import { makeRoomToFrame, uiStore, useUiStore } from './stores/ui-store'
import { safeFrame, shellLayout, uncovered } from './lib/safe-frame'
import type { CropBounds, ElementRef, LoadedIfc, ViewerGeometryMode, ViewerInstance, ViewerLens, ViewerModel, ViewerNavigationMode } from './types'
import { modalDialogOpen } from './lib/modal'
import { sectionDrag, walkLock } from './lib/commands'
import { buildGhostOverlay, loadGhostSource, outlinedBeforeModel } from './lib/compare-ghost'
import { viewerRuntime } from './lib/load-ifc'
import { compareStore, useCompareStore } from './stores/compare-store'
import { useClashStore } from './stores/clash-store'
import { clashPoint, markerLabel, STATUS_LABEL } from './lib/clash-viewer'
import type { IfcCompareProductStatus } from '@aectooling/slopifc-wasm'

type ViewerStateProps = {
  model: LoadedIfc | null
  selected: Set<number>
  hidden: Set<number>
  isolated: Set<number> | null
  clipping: boolean
  cropBounds: CropBounds | null
  fitToken: number
  focusToken: number
  onSelect: (id: number | null, extend?: boolean) => void
}

const NO_COMPARE_STATUSES: ReadonlyMap<number, IfcCompareProductStatus> = new Map()
const NO_COMPARE_OUTLINES: ReadonlySet<number> = new Set()
const NO_PLANES: Plane[] = []
const NO_IDS = new Set<number>()
const NO_INSTANCES: ViewerInstance[] = []
const NO_COLORS = new Map<number, string>()
const NO_OFFSETS = new Map<number, number>()
const NO_OFFSET = [0, 0, 0] as const
const CAMERA_SNAP_SECONDS = 0.32
const NO_MOUSE_ACTION = -1 as MOUSE
const DATUM_LABEL_RANK_INTERVAL_SECONDS = 0.2
const NAVIGATION_KEY_CODES = new Set(['KeyW', 'KeyA', 'KeyS', 'KeyD', 'KeyQ', 'KeyE'])
const MAX_ORBIT_KEY_SPEED = 40

type FrameModel = Pick<ViewerModel, 'id' | 'model' | 'visible' | 'sceneVersion' | 'sceneUnavailable'>

function gridLabelKey(axisKey: string, endpoint: number): string {
  return `grid:${axisKey}:${endpoint}`
}

function levelLabelKey(expressID: number): string {
  return `level:${expressID}`
}

function useSectionOutline(
  controller: SectionOutlineController,
  visibleIds: ReadonlySet<number>,
  clippingPlanes: Plane[],
) {
  const [result, setResult] = useState<SectionOutlineResult | null>(null)

  const invalidate = useThree(state => state.invalidate)
  useEffect(() => {
    if (controller.isDisposed) return
    return controller.subscribe(value => { setResult(value); invalidate() })
  }, [controller, invalidate])
  useEffect(() => () => controller.release(), [controller])
  useEffect(() => { setResult(null) }, [clippingPlanes])
  useEffect(() => {
    if (controller.isDisposed) return
    controller.request(clippingPlanes, visibleIds)
  }, [clippingPlanes, controller, visibleIds])

  return result
}

function SectionOutline({
  points,
  fillPoints,
  plane,
  clippingPlanes,
}: {
  points: Float32Array
  fillPoints: Float32Array
  plane: Plane
  clippingPlanes: Plane[]
}) {
  const line = useRef<Group>(null)
  const cameraPosition = useRef(new Vector3())
  const size = useThree((state) => state.size)
  const object = useMemo(() => {
    const geometry = new LineSegmentsGeometry()
    geometry.setPositions(points)
    const material = createSectionOutlineMaterial()
    return new LineSegments2(geometry, material)
  }, [points])
  const fill = useMemo(() => {
    const geometry = new BufferGeometry()
    geometry.setAttribute('position', new Float32BufferAttribute(fillPoints, 3))
    const material = createSectionFillMaterial()
    return new Mesh(geometry, material)
  }, [fillPoints])

  useEffect(() => {
    object.material.resolution.set(size.width, size.height)
  }, [object, size])

  useLayoutEffect(() => {
    object.material.clippingPlanes = clippingPlanes
    object.material.needsUpdate = true
    fill.material.clippingPlanes = clippingPlanes
    fill.material.needsUpdate = true
  }, [clippingPlanes, fill, object])

  useEffect(() => () => {
    object.geometry.dispose()
    object.material.dispose()
    fill.geometry.dispose()
    fill.material.dispose()
  }, [fill, object])

  useFrame(({ camera }) => {
    if (!line.current) return
    camera.getWorldPosition(cameraPosition.current)
    line.current.visible = plane.distanceToPoint(cameraPosition.current) < 0
  })
  return <group ref={line}>
    {fillPoints.length > 0 && <primitive
      object={fill}
      raycast={() => {}}
      renderOrder={SECTION_FILL_RENDER_ORDER}
    />}
    <primitive object={object} raycast={() => {}} renderOrder={SECTION_OUTLINE_RENDER_ORDER} />
  </group>
}

function SectionCut({
  controller,
  visibleIds,
  clippingPlanes,
}: {
  controller: SectionOutlineController
  visibleIds: ReadonlySet<number>
  clippingPlanes: Plane[]
}) {
  const outline = useSectionOutline(controller, visibleIds, clippingPlanes)
  if (outline?.status !== 'ready') return null
  return <group>{outline.sections.map((section) => {
    const plane = clippingPlanes[section.planeIndex]
    return plane && section.positions.length > 0
      ? <SectionOutline
        key={section.planeIndex}
        points={section.positions}
        fillPoints={section.fillPositions}
        plane={plane}
        clippingPlanes={sectionOutlineClippingPlanes(clippingPlanes, section.planeIndex)}
      />
      : null
  })}</group>
}

const ModelMeshes = memo(function ModelMeshes({
  renderResources,
  visibleIds,
  allItemsVisible,
  clipping,
  clippingPlanes,
  verticalOffsets,
  appearanceColors,
  dimmedIds,
  ghostedIds,
  materialColors,
  forceOpaque,
  selectedIds,
  compared,
  displayMode,
  colorMode,
}: Pick<ViewerStateProps, 'clipping'> & {
  renderResources: ViewerRenderResources
  visibleIds: ReadonlySet<number>
  allItemsVisible: boolean
  clippingPlanes: Plane[]
  verticalOffsets: ReadonlyMap<number, number>
  appearanceColors: ReadonlyMap<number, string>
  dimmedIds: ReadonlySet<number>
  ghostedIds: ReadonlySet<number>
  materialColors: ReadonlyMap<string, string>
  forceOpaque: boolean
  selectedIds: ReadonlySet<number>
  compared?: ReadonlyMap<number, IfcCompareProductStatus>
  displayMode: ViewerDisplayMode
  colorMode: ViewerColorMode
}) {
  const renderer = useThree(state => state.gl)
  const invalidate = useThree((state) => state.invalidate)
  useLayoutEffect(() => {
    if (renderResources.disposed) return
    renderResources.setVisibleExpressIDs(visibleIds, allItemsVisible)
    invalidate()
  }, [allItemsVisible, invalidate, renderResources, visibleIds])
  useLayoutEffect(() => {
    if (renderResources.disposed) return
    renderResources.setClipping(clipping, clippingPlanes)
    invalidate()
  }, [renderResources, clipping, clippingPlanes, invalidate])
  useLayoutEffect(() => {
    if (renderResources.disposed) return
    renderResources.setVerticalOffsets(verticalOffsets)
    invalidate()
  }, [renderResources, verticalOffsets, invalidate])
  useLayoutEffect(() => {
    if (renderResources.disposed) return
    renderResources.setMaterialDiagramColors(
      colorMode === 'material' ? materialColors : null,
    )
    invalidate()
  }, [colorMode, invalidate, materialColors, renderResources])
  const prevShadowAppearance = useRef<{
    ghostedIds: ReadonlySet<number>
    forceOpaque: boolean
    compared?: ReadonlyMap<number, IfcCompareProductStatus>
  } | null>(null)
  useLayoutEffect(() => {
    if (renderResources.disposed) return
    renderResources.setAppearance(
      appearanceColors,
      dimmedIds,
      ghostedIds,
      forceOpaque,
      selectedIds,
      compared,
    )
    const prev = prevShadowAppearance.current
    const shadowRelevantChanged = prev === null
      || prev.ghostedIds !== ghostedIds
      || prev.forceOpaque !== forceOpaque
      || prev.compared !== compared
    prevShadowAppearance.current = { ghostedIds, forceOpaque, compared }
    if (renderResources.shadowsEnabled && shadowRelevantChanged) {
      renderer.shadowMap.needsUpdate = true
    }
    invalidate()
  }, [appearanceColors, compared, dimmedIds, forceOpaque, ghostedIds, invalidate, renderer, renderResources, selectedIds])
  useLayoutEffect(() => {
    if (renderResources.disposed) return
    renderResources.setToonShading(displayModeUsesToon(displayMode))
    invalidate()
  }, [displayMode, invalidate, renderResources])
  useEffect(() => {
    if (renderResources.disposed) return
    return renderResources.subscribeStream(() => {
      if (!renderResources.disposed) invalidate()
    })
  }, [invalidate, renderResources])

  return <primitive object={renderResources.group} dispose={null} />
})

const materialSelectionOutline = new LineMaterial({
  color: theme.selected,
  linewidth: theme.selectionWidth,
  worldUnits: false,
  depthTest: true,
  depthWrite: false,
})

// Pulled toward the camera so the 1 px line does not flicker against the faces it borders.
const hoverOutline = new LineMaterial({
  color: theme.ink, linewidth: theme.stroke, depthWrite: false,
  polygonOffset: true, polygonOffsetFactor: -1, polygonOffsetUnits: -1,
})

// The quiet clash style (spec 5.1): the pair stays grey; A carries a 2 px fail line, B a dashed tint, a resolved pair dashed ink.
const clashOutline = {
  a: new LineMaterial({ color: theme.fail, linewidth: 2, worldUnits: false, depthTest: true, depthWrite: false }),
  b: new LineMaterial({ color: theme.failTint, linewidth: 2, worldUnits: false, depthTest: true, depthWrite: false, dashed: true, dashSize: 0.12, gapSize: 0.08 }),
  resolved: new LineMaterial({ color: theme.ink, linewidth: theme.stroke, worldUnits: false, depthTest: true, depthWrite: false, dashed: true, dashSize: 0.1, gapSize: 0.08 }),
} as const
type OutlineMode = 'material' | 'room' | 'hover' | 'clash-a' | 'clash-b' | 'clash-resolved' | 'fail'

const roomOutlineMaterial = new LineMaterial({
  color: theme.ink,
  linewidth: theme.roomOutlineWidth,
  worldUnits: false,
  depthTest: true,
  depthWrite: false,
})

const openingMaterial = new MeshBasicMaterial({
  color: theme.paper,
  opacity: theme.openingOpacity,
  transparent: true,
  depthWrite: false,
  side: DoubleSide,
  toneMapped: false,
})

const selectedOpeningMaterial = new MeshBasicMaterial({
  color: theme.selected,
  opacity: theme.selectedOpeningOpacity,
  transparent: true,
  depthWrite: false,
  side: DoubleSide,
  toneMapped: false,
  polygonOffset: true,
  polygonOffsetFactor: -1,
  polygonOffsetUnits: -1,
})

const openingEdgeMaterial = new LineMaterial({
  color: theme.midGrey,
  linewidth: theme.stroke,
  worldUnits: false,
  depthTest: true,
  depthWrite: false,
  transparent: true,
  opacity: theme.openingEdgeOpacity,
})

const openingPickerMaterial = new MeshBasicMaterial({ side: DoubleSide })

/**
 * Outlines draw after the scene. Where a selection or hover line and a lens's
 * line (IDS, Geometry, a clash pair) trace the same edge, the selection's
 * draws last, so its yellow shows and no red runs through it.
 */
const OUTLINE_ORDER = { lens: 0.2, selection: 0.3 } as const
const LENS_OUTLINES: ReadonlySet<OutlineMode> = new Set(['fail', 'clash-a', 'clash-b', 'clash-resolved'])

type SelectionOverlay = {
  object: Mesh | LineSegments2
  ownedGeometry: LineSegmentsGeometry | null
  /** The storey whose exploded offset moves this batch. */
  storey: number | null
}

/**
 * Outlines for a set of elements: selection, hover, a clash pair, or every
 * failure under a lens. They draw as a few merged batches, one per storey,
 * from cached edges (`outlineBatches`); exploding moves a batch, it does not
 * rebuild it.
 */
function SelectedOverlays({
  model,
  selectedInstances,
  clipping,
  clippingPlanes,
  levelOffsets,
  outlineMode,
}: {
  model: LoadedIfc
  selectedInstances: ViewerInstance[]
  clipping: boolean
  clippingPlanes: Plane[]
  /** The model's exploded offset per storey. */
  levelOffsets: ReadonlyMap<number, number>
  outlineMode: OutlineMode
}) {
  const size = useThree((state) => state.size)
  const overlays = useMemo(() => {
    const lineMaterial = outlineMode === 'material'
      ? materialSelectionOutline
      : outlineMode === 'hover' ? hoverOutline
      : outlineMode === 'clash-a' || outlineMode === 'fail' ? clashOutline.a
      : outlineMode === 'clash-b' ? clashOutline.b
      : outlineMode === 'clash-resolved' ? clashOutline.resolved : roomOutlineMaterial
    return outlineBatches(model, selectedInstances).map<SelectionOverlay>(({ storey, positions }) => {
      const lineGeometry = new LineSegmentsGeometry()
      lineGeometry.setPositions(positions)
      const line = new LineSegments2(lineGeometry, lineMaterial)
      if (lineMaterial.dashed) line.computeLineDistances()
      line.matrixAutoUpdate = false
      line.renderOrder = LENS_OUTLINES.has(outlineMode) ? OUTLINE_ORDER.lens : OUTLINE_ORDER.selection
      line.raycast = () => {}
      return { object: line, ownedGeometry: lineGeometry, storey }
    })
  }, [model, outlineMode, selectedInstances])

  // A storey's exploded offset is a translation of its batch.
  useLayoutEffect(() => {
    for (const { object, storey } of overlays) {
      object.matrix.makeTranslation(0, storey === null ? 0 : levelOffsets.get(storey) ?? 0, 0)
      object.matrixWorldNeedsUpdate = true
    }
  }, [overlays, levelOffsets])

  useEffect(() => () => {
    for (const overlay of overlays) overlay.ownedGeometry?.dispose()
  }, [overlays])

  useLayoutEffect(() => {
    materialSelectionOutline.clippingPlanes = clipping ? clippingPlanes : []
    materialSelectionOutline.needsUpdate = true
    roomOutlineMaterial.clippingPlanes = clipping ? clippingPlanes : []
    roomOutlineMaterial.needsUpdate = true
    hoverOutline.clippingPlanes = clipping ? clippingPlanes : []
    hoverOutline.needsUpdate = true
    for (const material of Object.values(clashOutline)) {
      material.clippingPlanes = clipping ? clippingPlanes : []
      material.needsUpdate = true
    }
  }, [clipping, clippingPlanes])

  useEffect(() => {
    materialSelectionOutline.resolution.set(size.width, size.height)
    hoverOutline.resolution.set(size.width, size.height)
    roomOutlineMaterial.resolution.set(size.width, size.height)
    for (const material of Object.values(clashOutline)) material.resolution.set(size.width, size.height)
  }, [size])

  return (
    <group>
      {overlays.map((overlay, index) => (
        <primitive key={index} object={overlay.object} dispose={null} />
      ))}
    </group>
  )
}

function CompareGhostOverlay({ planes }: { planes: Plane[] }) {
  const { scene, size, invalidate } = useThree()
  // Before geometry belongs to the Changes lens: without its chip nothing could end it.
  const lensOn = useViewerStore(s => s.lens === 'changes')
  const ready = useCompareStore(s => s.phase === 'ready' && !s.stale ? s.ghostSelection : undefined)
  const selection = lensOn ? ready : undefined
  const from = useCompareStore(s => s.from), to = useCompareStore(s => s.to)
  const revision = useCompareStore(s => s.summary?.endpoints.from.revision)
  const before = useViewerStore(s => from?.kind === 'model' ? s.models.find(e => e.id === from.modelId)?.model : undefined)
  const after = useViewerStore(s => to?.kind === 'model' ? s.models.find(e => e.id === to.modelId)?.model : undefined)
  const offset = useViewerStore(s => s.workspaceOffset)
  const exploded = useViewerStore(s => s.explodeGap > 0)
  const focusedBox = useCompareStore(s => s.focusedGhost === undefined ? undefined : s.ghostBounds.get(s.focusedGhost))
  const [overlay, setOverlay] = useState<ReturnType<typeof buildGhostOverlay>>()
  const beforeData = before?.renderResources, afterData = after?.renderResources
  const beforeSceneKind = before?.sceneStatus?.kind
  const beforeSceneRevision = before?.sceneStatus?.revision
  const styleRef = useRef({ planes, width: size.width, height: size.height })
  styleRef.current = { planes, width: size.width, height: size.height }
  useLayoutEffect(() => {
    if (!from || !selection?.ids.size || exploded) {
      compareStore.setState({ ghostCapped: Boolean(from && !exploded && selection?.capped) })
      return
    }
    const controller = new AbortController()
    const signal = controller.signal
    let owned: ReturnType<typeof buildGhostOverlay> | undefined
    void loadGhostSource({ from, before, after, secondModel: !!before && !!after && before !== after,
      revision, offset: offset ?? [0, 0, 0], selection, signal,
      openFile: async (file, signal) => (await viewerRuntime()).openSession(file, { worker: true, signal }),
    }).then(source => {
      if (signal.aborted) return
      owned = buildGhostOverlay(source, selection)
      const s = styleRef.current
      owned.style(s.planes, s.width, s.height)
      scene.add(owned.group)
      setOverlay(owned)
      compareStore.setState({ ghostBounds: owned.bounds, ghostCapped: owned.capped, ghostError: '' })
      invalidate()
    }).catch(error => { if (!signal.aborted) compareStore.setState({ ghostError: error instanceof Error ? error.message : String(error) }) })
    return () => {
      controller.abort()
      if (owned) { scene.remove(owned.group); owned.dispose() }
      setOverlay(undefined)
      compareStore.setState({ ghostBounds: new Map(), focusedGhost: undefined, ghostCapped: false, ghostError: '' })
      invalidate()
    }
  }, [scene, from, before, after, beforeData, afterData, beforeSceneKind, beforeSceneRevision, revision, offset, selection, exploded, invalidate])
  useLayoutEffect(() => {
    overlay?.style(planes, size.width, size.height)
    if (overlay) invalidate()
  }, [overlay, planes, size.width, size.height, invalidate])
  useLayoutEffect(() => {
    if (!focusedBox || !overlay) return
    const outline = new Box3Helper(focusedBox, new Color(theme.ink))
    if (!Array.isArray(outline.material)) outline.material.clippingPlanes = planes
    outline.renderOrder = 0.2
    outline.raycast = () => {}
    scene.add(outline)
    invalidate()
    return () => { scene.remove(outline); outline.dispose(); invalidate() }
  }, [focusedBox, overlay, planes, scene, invalidate])
  return null
}

function CompareEdges({ model, statuses, outlined, visibleIds, clipping, clippingPlanes, verticalOffsets }: {
  model: LoadedIfc
  statuses: ReadonlyMap<number, IfcCompareProductStatus>
  outlined: ReadonlySet<number>
  visibleIds: ReadonlySet<number>
  clipping: boolean
  clippingPlanes: Plane[]
  verticalOffsets: ReadonlyMap<number, number>
}) {
  const size = useThree((state) => state.size)
  // A geometry refresh replaces `model.instances` on the same model object.
  const instances = model.instances
  const lines = useMemo(() => {
    const positions = new Map<IfcCompareProductStatus, number[]>()
    const matrix = new Matrix4(), point = new Vector3()
    for (const item of instances) {
      const status = statuses.get(item.expressID)
      // A Removed product's one outline is its Before geometry, under the Removed checkbox.
      if (status === undefined || status === 'removed' || !outlined.has(item.expressID) || !visibleIds.has(item.expressID)) continue
      const geometry = model.renderResources.createOverlayGeometry(item.geometryIndex)
      if (geometry === undefined) continue
      const edges = new EdgesGeometry(geometry, 20)
      const source = edges.getAttribute('position')
      matrix.fromArray(model.renderResources.worldMatrices, item.instanceIndex * 16)
      matrix.elements[13] += verticalOffsets.get(item.expressID) ?? 0
      let target = positions.get(status)
      if (target === undefined) positions.set(status, target = [])
      for (let index = 0; index < source.count; index++) {
        point.fromBufferAttribute(source, index).applyMatrix4(matrix)
        target.push(point.x, point.y, point.z)
      }
      edges.dispose()
      geometry.dispose()
    }
    return [...positions].map(([status, values]) => {
      const dashed = status === 'unresolved'
      const geometry = new LineSegmentsGeometry()
      geometry.setPositions(values)
      const material = new LineMaterial({
        color: theme.ink, linewidth: theme.stroke, dashed, dashSize: theme.compare.dash, gapSize: theme.compare.gap,
        transparent: true, depthTest: !dashed, depthWrite: false, toneMapped: false,
        polygonOffset: !dashed, polygonOffsetFactor: -1, polygonOffsetUnits: -1,
      })
      const line = new LineSegments2(geometry, material)
      if (dashed) line.computeLineDistances()
      line.renderOrder = dashed ? 100 : 1
      line.raycast = () => {}
      return { line, geometry, material }
    })
  }, [instances, model, outlined, statuses, verticalOffsets, visibleIds])

  useEffect(() => () => {
    for (const { geometry, material } of lines) { geometry.dispose(); material.dispose() }
  }, [lines])
  useLayoutEffect(() => {
    for (const { material } of lines) {
      material.clippingPlanes = clipping ? clippingPlanes : []
      material.resolution.set(size.width, size.height)
      material.needsUpdate = true
    }
  }, [clipping, clippingPlanes, lines, size])

  return <group>{lines.map(({ line }, index) => <primitive key={index} object={line} dispose={null} />)}</group>
}

function OpeningOverlays({
  model,
  instances,
  selected,
  clipping,
  clippingPlanes,
  verticalOffsets,
}: {
  model: LoadedIfc
  instances: ViewerInstance[]
  selected: ReadonlySet<number>
  clipping: boolean
  clippingPlanes: Plane[]
  verticalOffsets: ReadonlyMap<number, number>
}) {
  const size = useThree((state) => state.size)
  const overlay = useMemo(() => {
    const matrix = new Matrix4()
    const geometries = instances.flatMap((item) => {
      const geometry = model.renderResources.createOverlayGeometry(item.geometryIndex)
      if (geometry === undefined) return []
      matrix.fromArray(model.renderResources.worldMatrices, item.instanceIndex * 16)
      matrix.elements[13] += verticalOffsets.get(item.expressID) ?? 0
      geometry.applyMatrix4(matrix)
      return [geometry]
    })
    const geometry = mergeGeometries(geometries, false)
    for (const source of geometries) source.dispose()
    if (geometry === null) return null
    const mesh = new Mesh(geometry, openingMaterial)
    mesh.renderOrder = 0.15
    mesh.raycast = () => {}
    const sourceEdges = new EdgesGeometry(geometry, 20)
    const positions = sourceEdges.getAttribute('position').array as Float32Array
    const edgeGeometry = new LineSegmentsGeometry()
    edgeGeometry.setPositions(positions)
    sourceEdges.dispose()
    const edges = new LineSegments2(edgeGeometry, openingEdgeMaterial)
    edges.renderOrder = 0.16
    edges.raycast = () => {}
    return { geometry, mesh, edgeGeometry, edges }
  }, [instances, model, verticalOffsets])
  const selection = useMemo(() => {
    const matrix = new Matrix4()
    const geometries = instances.flatMap((item) => {
      if (!selected.has(item.expressID)) return []
      const geometry = model.renderResources.createOverlayGeometry(item.geometryIndex)
      if (geometry === undefined) return []
      matrix.fromArray(model.renderResources.worldMatrices, item.instanceIndex * 16)
      matrix.elements[13] += verticalOffsets.get(item.expressID) ?? 0
      geometry.applyMatrix4(matrix)
      return [geometry]
    })
    if (geometries.length === 0) return null
    const geometry = mergeGeometries(geometries, false)
    for (const source of geometries) source.dispose()
    if (geometry === null) return null
    const mesh = new Mesh(geometry, selectedOpeningMaterial)
    mesh.renderOrder = 0.155
    mesh.raycast = () => {}
    return { geometry, mesh }
  }, [instances, model, selected, verticalOffsets])

  useEffect(() => () => {
    overlay?.geometry.dispose()
    overlay?.edgeGeometry.dispose()
  }, [overlay])
  useEffect(() => () => selection?.geometry.dispose(), [selection])

  useLayoutEffect(() => {
    openingMaterial.clippingPlanes = clipping ? clippingPlanes : []
    openingMaterial.clipShadows = clipping
    openingMaterial.needsUpdate = true
    selectedOpeningMaterial.clippingPlanes = clipping ? clippingPlanes : []
    selectedOpeningMaterial.needsUpdate = true
    openingEdgeMaterial.clippingPlanes = clipping ? clippingPlanes : []
    openingEdgeMaterial.needsUpdate = true
  }, [clipping, clippingPlanes])

  useEffect(() => {
    openingEdgeMaterial.resolution.set(size.width, size.height)
  }, [size])

  return overlay === null ? null : (
    <group>
      <primitive object={overlay.mesh} dispose={null} />
      {selection && <primitive object={selection.mesh} dispose={null} />}
      <primitive object={overlay.edges} dispose={null} />
    </group>
  )
}

function WorkspacePicker({
  models,
  pickerModels,
  geometryMode,
  showOpenings,
  verticalOffsets,
  levelOffsets,
  clipping,
  clippingPlanes,
  onSelect,
  onSelectMany,
  onFocus,
  onViewportClick,
  controlsRef,
  overlayInteraction,
}: {
  models: readonly ViewerModel[]
  pickerModels: readonly ViewerModel[]
  geometryMode: ViewerGeometryMode
  showOpenings: boolean
  verticalOffsets: ReadonlyMap<string, ReadonlyMap<number, number>>
  levelOffsets: ReadonlyMap<string, ReadonlyMap<number, number>>
  clipping: boolean
  clippingPlanes: Plane[]
  onSelect: (ref: ElementRef | null, extend?: boolean) => void
  onSelectMany: (refs: readonly ElementRef[], extend?: boolean) => void
  onFocus: (ref: ElementRef) => void
  onViewportClick: () => void
  controlsRef: RefObject<OrbitControlsImpl | null>
  overlayInteraction: RefObject<boolean>
}) {
  const camera = useThree((state) => state.camera)
  const renderer = useThree((state) => state.gl)
  const [hovered, setHovered] = useState<ElementRef | null>(null)
  const suppressClick = useRef(false)
  const selectionModelsRef = useRef(models)
  selectionModelsRef.current = models
  const pickerData = useMemo(() => {
    type PickerOwner = {
      modelId: string
      resources?: ViewerRenderResources
      expressID?: number
    }
    const owners = new Map<object, PickerOwner>()
    const pickers: Mesh[] = []
    const staticBvhModels: { modelId: string; model: LoadedIfc }[] = []
    const resources: ViewerRenderResources[] = []
    const ownedGeometries: BufferGeometry[] = []
    const matrix = new Matrix4()
    for (const entry of pickerModels) {
      if (!entry.visible || entry.sceneUnavailable || entry.model.streaming || entry.model.renderResources.disposed) continue
      resources.push(entry.model.renderResources)
      const useStaticBvh = entry.model.instances.length >= BVH_INSTANCE_THRESHOLD
        && entry.model.renderResources.groups.some(g => g.kind === 'static')
        && (verticalOffsets.get(entry.id)?.size ?? 0) === 0
      if (useStaticBvh) {
        staticBvhModels.push({ modelId: entry.id, model: entry.model })
      }
      for (const group of entry.model.renderResources.groups) {
        if (useStaticBvh && group.kind === 'static') continue
        owners.set(group.mesh, { modelId: entry.id, resources: entry.model.renderResources })
        pickers.push(group.mesh)
      }
      if (geometryMode !== 'rooms' || !showOpenings) continue
      const offsets = verticalOffsets.get(entry.id)
      const view = { ...entry, geometryMode, showOpenings }
      for (const item of entry.model.instances) {
        if (!openingIsVisible(item, view)) continue
        const geometry = entry.model.renderResources.createOverlayGeometry(item.geometryIndex)
        if (geometry === undefined) continue
        matrix.fromArray(entry.model.renderResources.worldMatrices, item.instanceIndex * 16)
        matrix.elements[13] += offsets?.get(item.expressID) ?? 0
        geometry.applyMatrix4(matrix)
        const picker = new Mesh(geometry, openingPickerMaterial)
        owners.set(picker, { modelId: entry.id, expressID: item.expressID })
        pickers.push(picker)
        ownedGeometries.push(geometry)
      }
    }
    return { owners, pickers, staticBvhModels, ownedGeometries, resources }
  }, [geometryMode, pickerModels, showOpenings, verticalOffsets])

  const hoverRaycastingEnabled = useMemo(() => (
    pickerModels.reduce((sum, entry) => (
      entry.visible && !entry.model.streaming ? sum + entry.model.stats.triangleCount : sum
    ), 0) <= 500_000 && pickerModels.reduce((sum, entry) => (
      entry.visible && !entry.model.streaming ? sum + entry.model.instances.length : sum
    ), 0) <= 20_000
  ), [pickerModels])

  useEffect(() => () => {
    for (const geometry of pickerData.ownedGeometries) geometry.dispose()
  }, [pickerData])

  useEffect(() => {
    const canvas = renderer.domElement
    const pointerDown = new Vector2()
    const pointer = new Vector2()
    const raycaster = new Raycaster()
    const downCameraPosition = new Vector3()
    const downCameraQuaternion = new Quaternion()
    const downTarget = new Vector3()
    let activePointer: number | null = null
    let dragStart: ScreenPoint | null = null
    let marquee: HTMLDivElement | null = null
    let extendSelection = false

    const removeMarquee = () => {
      marquee?.remove()
      marquee = null
      canvas.classList.remove('window-selecting')
    }

    const cancelSelection = () => {
      const pointerId = activePointer
      activePointer = null
      dragStart = null
      removeMarquee()
      if (pointerId !== null && canvas.hasPointerCapture(pointerId)) {
        canvas.releasePointerCapture(pointerId)
      }
    }

    const localPoint = (event: PointerEvent): ScreenPoint => {
      const bounds = canvas.getBoundingClientRect()
      return { x: event.clientX - bounds.left, y: event.clientY - bounds.top }
    }

    const updateMarquee = (event: PointerEvent) => {
      if (dragStart === null) return
      const current = localPoint(event)
      const mode = windowSelectionMode(dragStart.x, current.x)
      marquee ??= document.body.appendChild(document.createElement('div'))
      marquee.className = `window-selection-marquee ${mode}`
      marquee.style.left = `${Math.min(pointerDown.x, event.clientX)}px`
      marquee.style.top = `${Math.min(pointerDown.y, event.clientY)}px`
      marquee.style.width = `${Math.abs(event.clientX - pointerDown.x)}px`
      marquee.style.height = `${Math.abs(event.clientY - pointerDown.y)}px`
      canvas.classList.add('window-selecting')
    }

    const refsInMarquee = (end: ScreenPoint): ElementRef[] => {
      if (dragStart === null) return []
      const mode = windowSelectionMode(dragStart.x, end.x)
      const rect = screenRect(dragStart, end)
      const bounds = canvas.getBoundingClientRect()
      const refs: ElementRef[] = []
      const box = new Box3()
      const min = new Vector3()
      const max = new Vector3()
      const worldTransform = new Matrix4()
      camera.updateMatrixWorld(true)
      for (const entry of selectionModelsRef.current) {
        if (!entry.visible) continue
        const matches = new Map<number, boolean>()
        const offsets = verticalOffsets.get(entry.id)
        const view = { ...entry, geometryMode, showOpenings }
        const candidates = entry.model.instances.filter((item) => instanceIsVisible(item, view))
        for (const item of candidates) {
          const offset = offsets?.get(item.expressID) ?? 0
          box.set(
            min.set(item.minX, item.minElevation + offset, item.minZ),
            max.set(item.maxX, item.maxElevation + offset, item.maxZ),
          )
          // Crop is a broad-phase visibility check. Selection still targets
          // the complete element, not a temporary clipped fragment.
          if (clipping && clippingPlanes.some((plane) => !box.intersectsPlane(plane))) continue
          const localBox = entry.model.renderResources.geometries[item.geometryIndex]?.boundingBox
          if (localBox !== undefined && localBox !== null) {
            worldTransform.fromArray(
              entry.model.renderResources.worldMatrices,
              item.instanceIndex * 16,
            )
            worldTransform.elements[13] += offset
          }
          const itemMatches = boxMatchesWindowSelection(
            localBox ?? box,
            camera,
            { width: bounds.width, height: bounds.height },
            rect,
            mode,
            localBox == null ? undefined : worldTransform,
          )
          const previous = matches.get(item.expressID)
          matches.set(
            item.expressID,
            mode === 'window' ? (previous ?? true) && itemMatches : (previous ?? false) || itemMatches,
          )
        }
        for (const [expressID, matchesWindow] of matches) {
          if (matchesWindow) refs.push({ modelId: entry.id, expressID })
        }
      }
      return refs
    }

    const handlePointerDown = (event: PointerEvent) => {
      if (authoringStore.getState().tool !== 'select' || overlayInteraction.current) return
      if (event.button !== 0) return
      pointerDown.set(event.clientX, event.clientY)
      downCameraPosition.copy(camera.position)
      downCameraQuaternion.copy(camera.quaternion)
      if (controlsRef.current) downTarget.copy(controlsRef.current.target)
      if (event.pointerType === 'touch' || (event.metaKey && event.shiftKey) || overlayInteraction.current) {
        return
      }
      activePointer = event.pointerId
      dragStart = localPoint(event)
      extendSelection = event.metaKey || event.ctrlKey || event.shiftKey
      try {
        canvas.setPointerCapture(event.pointerId)
      } catch {
        // Synthetic and cancelled pointers may not support capture.
      }
    }

    let hoverFrame = 0
    const clearHover = () => { cancelAnimationFrame(hoverFrame); setHovered(null) }
    const handlePointerMove = (event: PointerEvent) => {
      cancelAnimationFrame(hoverFrame)
      if (hoverRaycastingEnabled && !event.buttons && event.pointerType !== 'touch' && authoringStore.getState().tool === 'select'
        && viewerStore.getState().tool !== 'measure' && !overlayInteraction.current) {
        hoverFrame = requestAnimationFrame(() => {
          const hit = pick(event)
          setHovered(previous => previous?.expressID === hit?.expressID && previous?.modelId === hit?.modelId ? previous : hit)
        })
      } else setHovered(null)
      if (event.pointerId !== activePointer || dragStart === null) return
      if (overlayInteraction.current) {
        cancelSelection()
        return
      }
      pointer.set(event.clientX, event.clientY)
      if (pointerDown.distanceToSquared(pointer) <= 16) return
      updateMarquee(event)
    }

    const handlePointerUp = (event: PointerEvent) => {
      if (event.pointerId !== activePointer) return
      pointer.set(event.clientX, event.clientY)
      const dragged = marquee !== null && pointerDown.distanceToSquared(pointer) > 16
      if (dragged) {
        event.preventDefault()
        suppressClick.current = true
        window.setTimeout(() => { suppressClick.current = false }, 0)
        onViewportClick()
        onSelectMany(refsInMarquee(localPoint(event)), extendSelection)
      }
      removeMarquee()
      if (canvas.hasPointerCapture(event.pointerId)) canvas.releasePointerCapture(event.pointerId)
      activePointer = null
      dragStart = null
    }

    const handlePointerCancel = (event: PointerEvent) => {
      if (event.pointerId !== activePointer) return
      cancelSelection()
    }
    const handleLostPointerCapture = (event: PointerEvent) => {
      if (event.pointerId === activePointer) cancelSelection()
    }
    let lastClickPick: { x: number; y: number; time: number; hit: ElementRef | null; extend: boolean } | null = null

    const pick = (event: MouseEvent) => {
      if (pickerData.resources.some(resource => resource.disposed)) return null
      const bounds = canvas.getBoundingClientRect()
      pointer.set(
        ((event.clientX - bounds.left) / bounds.width) * 2 - 1,
        -((event.clientY - bounds.top) / bounds.height) * 2 + 1,
      )
      raycaster.setFromCamera(pointer, camera)
      const camNear = 'near' in camera && typeof camera.near === 'number' ? camera.near : 0
      const camFar = 'far' in camera && typeof camera.far === 'number' ? camera.far : Infinity
      // Convert view-axis near/far planes to ray distance along off-axis perspective rays.
      let rayNear = camNear
      let rayFar = camFar
      if ('isPerspectiveCamera' in camera && camera.isPerspectiveCamera) {
        const camForward = new Vector3(0, 0, -1).applyQuaternion(camera.quaternion)
        const cosTheta = Math.max(1e-4, raycaster.ray.direction.dot(camForward))
        rayNear = camNear / cosTheta
        rayFar = camFar / cosTheta
      }
      raycaster.near = rayNear
      raycaster.far = rayFar
      // A ghost or compare glass is a veil: pick the solid element behind it,
      // and the veiled element only when nothing solid lies behind.
      let bestSolidDist = rayFar
      let bestSolid: ElementRef | null = null
      let bestSolidResources: ViewerRenderResources | undefined
      let bestVeiledDist = rayFar
      let bestVeiled: ElementRef | null = null

      for (const { modelId, model } of pickerData.staticBvhModels) {
        const result = pickStaticChunksWithBvh(
          model,
          raycaster.ray,
          clipping,
          clippingPlanes,
          (verticalOffsets.get(modelId)?.size ?? 0) > 0,
          rayNear,
          rayFar,
        )
        if (!result) continue
        if (result.veiled && result.veiled.distance < bestVeiledDist) {
          bestVeiledDist = result.veiled.distance
          bestVeiled = { modelId, expressID: result.veiled.expressID }
        }
        if (result.solid && result.solid.distance < bestSolidDist) {
          bestSolidDist = result.solid.distance
          bestSolid = { modelId, expressID: result.solid.expressID }
          bestSolidResources = model.renderResources
        }
      }

      if (pickerData.pickers.length > 0) {
        for (const hit of raycaster.intersectObjects(pickerData.pickers, false)) {
          if (hit.distance < rayNear) continue
          if (hit.distance >= bestSolidDist) break
          if (clipping && !clippingPlanes.every((plane) => plane.distanceToPoint(hit.point) >= 0)) continue
          const owner = pickerData.owners.get(hit.object)
          if (owner === undefined || owner.resources?.disposed) break
          const expressID = owner.expressID ?? owner.resources?.getExpressIDForIntersection(hit)
          if (expressID === undefined) continue
          const id = { modelId: owner.modelId, expressID }
          if (!owner.resources?.isSeeThrough(expressID, hit.object)) {
            bestSolidDist = hit.distance
            bestSolid = id
            bestSolidResources = owner.resources
            break
          }
          if (hit.distance < bestVeiledDist) {
            bestVeiledDist = hit.distance
            bestVeiled = id
          }
        }
      }

      if (bestSolid !== null) {
        // A selected solid gives way to a veil in front of it, so Ghost others
        // (where only the selection is solid) can still pick or Shift-add a ghost.
        if (bestVeiled !== null && bestVeiledDist < bestSolidDist && bestSolidResources?.isSelected(bestSolid.expressID)) {
          return bestVeiled
        }
        return bestSolid
      }
      return bestVeiled
    }
    const handleClick = (event: MouseEvent) => {
      if (suppressClick.current) {
        suppressClick.current = false
        return
      }
      if (event.button !== 0) return
      if (authoringStore.getState().tool !== 'select' || overlayInteraction.current) return
      if (!selectionModelsRef.current.some(entry => entry.visible && !entry.sceneUnavailable)) return
      pointer.set(event.clientX, event.clientY)
      if (pointerDown.distanceToSquared(pointer) > 16) return
      onViewportClick()
      if (controlsRef.current) {
        const damping = controlsRef.current.enableDamping
        controlsRef.current.enableDamping = false
        controlsRef.current.update()
        controlsRef.current.target.copy(downTarget)
        camera.position.copy(downCameraPosition)
        camera.quaternion.copy(downCameraQuaternion)
        controlsRef.current.update()
        controlsRef.current.enableDamping = damping
      } else {
        camera.position.copy(downCameraPosition)
        camera.quaternion.copy(downCameraQuaternion)
      }
      const now = performance.now()
      const extend = event.metaKey || event.ctrlKey || event.shiftKey
      // Dedupe the 2nd click of a plain double-click (never skip a plain click right after a Shift/Ctrl-click).
      if (event.detail >= 2 && !extend && lastClickPick !== null && !lastClickPick.extend
        && now - lastClickPick.time <= 450
        && Math.hypot(event.clientX - lastClickPick.x, event.clientY - lastClickPick.y) <= 4) {
        return
      }
      const hit = pick(event)
      lastClickPick = { x: event.clientX, y: event.clientY, time: now, hit, extend }
      onSelect(hit, extend)
    }
    const handleDoubleClick = (event: MouseEvent) => {
      if (authoringStore.getState().tool !== 'select' || overlayInteraction.current) return
      const now = performance.now()
      const id = lastClickPick !== null
        && now - lastClickPick.time <= 450
        && Math.hypot(event.clientX - lastClickPick.x, event.clientY - lastClickPick.y) <= 4
        ? lastClickPick.hit
        : pick(event)
      if (id == null) return
      onFocus(id)
    }

    const unsubscribeTool = authoringStore.subscribe((next, previous) => {
      if (next.tool !== previous.tool && activePointer !== null) cancelSelection()
    })
    canvas.addEventListener('pointerdown', handlePointerDown, { passive: true })
    canvas.addEventListener('pointerleave', clearHover)
    canvas.addEventListener('pointermove', handlePointerMove, { passive: true })
    canvas.addEventListener('pointerup', handlePointerUp)
    canvas.addEventListener('pointercancel', handlePointerCancel)
    canvas.addEventListener('lostpointercapture', handleLostPointerCapture)
    canvas.addEventListener('click', handleClick, { passive: true })
    canvas.addEventListener('dblclick', handleDoubleClick)
    window.addEventListener('blur', cancelSelection)
    return () => {
      unsubscribeTool()
      canvas.removeEventListener('pointerdown', handlePointerDown)
      clearHover()
      canvas.removeEventListener('pointerleave', clearHover)
      canvas.removeEventListener('pointermove', handlePointerMove)
      canvas.removeEventListener('pointerup', handlePointerUp)
      canvas.removeEventListener('pointercancel', handlePointerCancel)
      canvas.removeEventListener('lostpointercapture', handleLostPointerCapture)
      canvas.removeEventListener('click', handleClick)
      canvas.removeEventListener('dblclick', handleDoubleClick)
      window.removeEventListener('blur', cancelSelection)
      cancelSelection()
    }
  }, [camera, clipping, clippingPlanes, controlsRef, geometryMode, hoverRaycastingEnabled, onFocus, onSelect, onSelectMany, onViewportClick, overlayInteraction, pickerData, renderer, showOpenings, verticalOffsets])

  const hoveredModel = hovered && models.find(entry => entry.visible && entry.id === hovered.modelId)
  const hoveredInstances = useMemo(() => hovered && hoveredModel && !hoveredModel.selected.has(hovered.expressID)
    && !hoveredModel.model.renderResources.disposed && !hoveredModel.model.renderResources.isGhosted(hovered.expressID)
    ? hoveredModel.model.instances.filter(item => item.expressID === hovered.expressID) : [], [hovered, hoveredModel])
  return hoveredModel && hoveredInstances.length > 0 ? <SelectedOverlays model={hoveredModel.model} selectedInstances={hoveredInstances}
    clipping={clipping} clippingPlanes={clippingPlanes} levelOffsets={levelOffsets.get(hoveredModel.id) ?? NO_OFFSETS} outlineMode="hover" /> : null
}

function Model({
  modelId,
  clashColors,
  clashParticipants,
  clashResolved,
  clashLive,
  isolateClash,
  model,
  selected,
  hidden,
  isolated,
  clipping,
  cropBounds,
  verticalOffsets,
  levelOffsets,
  lens,
  displayMode,
  materialColors,
  paletteSeed,
  geometryMode,
  showOpenings,
}: Omit<ViewerStateProps, 'focusToken' | 'fitToken' | 'onSelect'> & {
  modelId: string
  /** The focused pair, by its side's accent: A `fail`, B `failTint`. */
  clashColors?: ReadonlyMap<number, string>
  clashParticipants?: ReadonlySet<number>
  clashResolved?: boolean
  /** The focused run is current: the pair's outlines show. */
  clashLive?: boolean
  isolateClash: boolean
  verticalOffsets: ReadonlyMap<number, number>
  levelOffsets: ReadonlyMap<number, number>
  lens: ViewerLens
  displayMode: ViewerDisplayMode
  materialColors: ReadonlyMap<string, string>
  paletteSeed: number
  geometryMode: ViewerGeometryMode
  showOpenings: boolean
}) {
  // One lens colours the scene (spec 3.7).
  const colorMode: ViewerColorMode = lens === 'class' || lens === 'material' ? lens : 'original'
  const highlightIssues = lens === 'geometry'
  const ghost = useViewerStore(state => state.ghost)
  useViewerStore(state => state.issueMarkerToken)
  const hiddenTarget = useImportPreview(state => state.ghost?.modelId === modelId ? state.ghost.hiddenTarget : undefined)
  // M7 C4a: a ready comparison tones every visible model; its products by status.
  const compared = useCompareStore(state => lens === 'changes' && state.active && state.phase === 'ready' ? state.highlight.get(modelId) ?? NO_COMPARE_STATUSES : undefined)
  const outlined = useCompareStore(state => state.outlined.get(modelId) ?? NO_COMPARE_OUTLINES)
  const idsResult = useIdsStore(s => lens === 'ids' ? lensResult(s) : undefined)
  const idsModel = useIdsStore(s => s.modelId)
  const ids = idsModel === modelId ? idsResult : undefined
  const otherIdsModel = !!idsResult?.applicable && idsModel !== modelId
  const instances = model?.instances, categories = model?.categories, rooms = model?.rooms
  const customPlanes = useViewerStore(state => state.customClippingPlanes)
  const clippingPlanes = useMemo(
    () => activePlanes(cropBounds, customPlanes),
    [cropBounds, customPlanes],
  )
  const clippingEnabled = clipping && clippingPlanes.length > 0
  const visibleInstances = useMemo(() => {
    const view = { hidden, isolated, geometryMode, showOpenings: !!ids && showOpenings }
    return instances?.filter((item) => item.expressID !== hiddenTarget && instanceIsVisible(item, view)) ?? []
  }, [geometryMode, hidden, hiddenTarget, ids, isolated, instances, showOpenings])
  const openingInstances = useMemo(() => {
    if (ids || geometryMode !== 'rooms' || !showOpenings) return []
    const view = { hidden, isolated, geometryMode, showOpenings }
    return instances?.filter((item) => openingIsVisible(item, view)) ?? []
  }, [geometryMode, hidden, ids, isolated, instances, showOpenings])
  const ghostedIds = useMemo(() => {
    if (clashColors) {
      return new Set(visibleInstances.filter(item => !clashColors.has(item.expressID) && (isolateClash || !clashParticipants?.has(item.expressID))).map(item => item.expressID))
    }
    if (!((ghost && selected.size > 0) || ids?.applicable || otherIdsModel)) return NO_IDS
    return new Set(
      visibleInstances
        .filter(item => otherIdsModel || (ids?.applicable && !ids.applicable.has(item.expressID)) ||
          (ghost && selected.size > 0 && !selected.has(item.expressID)))
        .map((item) => item.expressID),
    )
  }, [clashColors, clashParticipants, ghost, ids, isolateClash, otherIdsModel, selected, visibleInstances])
  const categoryColors = useMemo(
    () => semanticColorMap(categories?.keys() ?? [], paletteSeed),
    [categories, paletteSeed],
  )
  const bcfColors = useBcfStore(state => state.bcfColoring.get(modelId))
  const baseColors = useMemo(() => {
    if (clashColors) {
      const colors = new Map<number, string>()
      // Quiet: the pair is as grey as the other participants; its outlines and the overlap carry the colour.
      for (const id of clashParticipants ?? []) colors.set(id, theme.context)
      for (const id of clashColors.keys()) colors.set(id, theme.context)
      return colors
    }
    if (compared) return NO_COLORS
    if (ids) {
      const colors = new Map<number, string>()
      // Quiet (spec 5.1): failing and passing elements alike stay grey; a failure's outline carries the red.
      for (const id of ids.applicable ?? []) colors.set(id, theme.context)
      for (const id of ids.failing) colors.set(id, theme.context)
      return colors
    }
    if (highlightIssues) return issueAppearance(model)
    if (colorMode === 'material') return new Map<number, string>()
    if (geometryMode === 'rooms') return roomColorMap(rooms ?? [], paletteSeed)
    const colors = new Map<number, string>()
    if (colorMode === 'original') return colors
    for (const item of instances ?? []) {
      const color = categoryColors.get(item.category)
      if (color !== undefined) colors.set(item.expressID, color)
    }
    return colors
  }, [categoryColors, clashColors, clashParticipants, colorMode, compared, ids, geometryMode, highlightIssues, instances, model, paletteSeed, rooms])
  const appearanceColors = useMemo(() => {
    if (!bcfColors?.size || compared || clashColors || ids) return baseColors
    const colors = new Map(baseColors)
    for (const [id, color] of bcfColors) colors.set(id, '#' + color.slice(-6))
    return colors
  }, [baseColors, bcfColors, clashColors, compared, ids])
  const visibleIds = useMemo(
    () => new Set(visibleInstances.map((item) => item.expressID)),
    [visibleInstances],
  )
  const filledIds = useMemo(() => {
    if (!compared) return visibleIds
    const filled = new Set(visibleIds)
    for (const [id, status] of compared) {
      if ((status === 'removed' || status === 'unresolved') && !selected.has(id)) filled.delete(id)
    }
    return filled
  }, [compared, selected, visibleIds])
  // A selected room keeps its colour under its outline: no yellow fill in Room mode.
  const filledSelection = geometryMode === 'rooms' ? NO_IDS : selected
  const ghosts = useMemo(() => ghostedIds.size
    ? visibleInstances.filter(item => filledIds.has(item.expressID) && ghostedIds.has(item.expressID) && !filledSelection.has(item.expressID))
    : [], [filledIds, filledSelection, ghostedIds, visibleInstances])
  const contextGlass = useMemo(() => compared && !clashColors
    ? visibleInstances.filter(item => !isOpaque(item.opacity) && !compared.has(item.expressID) && !filledSelection.has(item.expressID) && !ghostedIds.has(item.expressID))
    : [], [clashColors, compared, filledSelection, ghostedIds, visibleInstances])
  const sectionIds = useMemo(() => ghostedIds.size
    ? new Set([...filledIds].filter(id => !ghostedIds.has(id) || selected.has(id)))
    : filledIds, [filledIds, ghostedIds, selected])
  const allItemsVisible = filledIds.size === visibleIds.size && visibleInstances.length === (model?.instances.length ?? 0)
  const renderResources = model?.renderResources ?? null
  // Room mode keeps its own outline under the default Outline display.
  const outlineMode = colorMode === 'material' ? 'material' as const
    : geometryMode === 'rooms' ? 'room' as const
    : displayMode === 'outline' ? 'material' as const : null
  const clashSides = useMemo(() => {
    if (!clashColors?.size || !clashLive) return undefined
    const side = (accent: string) => visibleInstances.filter(item => clashColors.get(item.expressID) === accent)
    return { a: side(theme.fail), b: side(theme.failTint) }
  }, [clashColors, clashLive, visibleInstances])
  // IDS failures and geometry issues in the model, under their lens: a 2 px fail line, as a clash's A.
  const coverage = model?.coverage
  const failOutlined = useMemo(() => {
    const failing = ids ? ids.failing : highlightIssues && model ? issueFailures(model) : undefined
    return failing?.size ? visibleInstances.filter(item => failing.has(item.expressID)) : NO_INSTANCES
    // eslint-disable-next-line react-hooks/exhaustive-deps -- issue failures follow the model's coverage
  }, [ids, highlightIssues, model, coverage, visibleInstances])
  // Cap synchronous EdgesGeometry selection overlays for huge bulk selections
  // (e.g. clicking a storey or class with thousands of buildings) — yellow fill
  // still highlights every selected element instantaneously.
  const selectedInstances = useMemo(() => {
    if (outlineMode === null || !model || selected.size === 0 || selected.size > 500) return NO_INSTANCES
    const view = { hidden, isolated, geometryMode, showOpenings: !!ids && showOpenings }
    const out: ViewerInstance[] = []
    for (const id of selected) {
      if (id === hiddenTarget) continue
      const items = instancesForExpressID(model, id)
      for (let i = 0; i < items.length; i++) {
        const item = items[i]!
        if (instanceIsVisible(item, view)) out.push(item)
      }
      if (out.length > 500) return NO_INSTANCES
    }
    return out
  }, [geometryMode, hidden, hiddenTarget, ids, isolated, model, outlineMode, selected, showOpenings])
  // The R3F root can receive a review-store update before its parent removes
  // a replaced model. Its meshes already belong to the disposed session.
  if (!model || !renderResources || renderResources.disposed) return null
  return (
    <group>
      {[...new Set([...selected, ...(highlightIssues ? model.issueAnchors?.keys() ?? [] : [])])].map(id => {
        const anchor = model.issueAnchors?.get(id)
        if (!anchor || hasIssueMesh(model, id)) return null
        const marker = issueMarkerInstance(model, id, anchor)
        if (!instanceIsVisible(marker, { hidden, isolated, geometryMode, showOpenings })) return null
        const offset = verticalOffsets.get(id) ?? 0
        if (clippingEnabled && !instanceIntersectsClippingPlanes(marker, clippingPlanes, offset)) return null
        return <mesh key={`issue-marker-${id}`} position={[anchor[0], anchor[1] + offset, anchor[2]]} renderOrder={100}>
          <octahedronGeometry args={[0.4, 0]} />
          <meshBasicMaterial color={selected.has(id) ? theme.selected : issueFailures(model).has(id) ? theme.fail : appearanceColors.get(id) ?? ORIGIN_COLORS.unknown} wireframe depthTest={false} clippingPlanes={clippingEnabled ? clippingPlanes : []} />
        </mesh>
      })}
      <ModelMeshes
        renderResources={renderResources}
        visibleIds={filledIds}
        allItemsVisible={allItemsVisible}
        clipping={clippingEnabled}
        clippingPlanes={clippingPlanes}
        verticalOffsets={verticalOffsets}
        appearanceColors={appearanceColors}
        dimmedIds={NO_IDS}
        ghostedIds={ghostedIds}
        materialColors={materialColors}
        forceOpaque={!!clashColors || !!compared || !!ids || highlightIssues || (geometryMode === 'rooms' && colorMode !== 'material')}
        selectedIds={filledSelection}
        compared={clashColors ? undefined : compared}
        displayMode={displayMode}
        colorMode={colorMode}
      />
      {ghosts.length > 0 && <TranslucentInstances model={model} instances={ghosts}
        offsets={verticalOffsets} planes={clippingEnabled ? clippingPlanes : NO_PLANES} />}
      {contextGlass.length > 0 && <TranslucentInstances model={model} instances={contextGlass} glass
        offsets={verticalOffsets} planes={clippingEnabled ? clippingPlanes : NO_PLANES} />}
      {compared && compared.size > 0 && <CompareEdges
        model={model}
        statuses={compared}
        outlined={outlined}
        visibleIds={visibleIds}
        clipping={clippingEnabled}
        clippingPlanes={clippingPlanes}
        verticalOffsets={verticalOffsets}
      />}
      {clashSides && <group name="clash-outlines">{clashResolved
        ? <SelectedOverlays model={model} selectedInstances={[...clashSides.a, ...clashSides.b]} clipping={clippingEnabled} clippingPlanes={clippingPlanes} levelOffsets={levelOffsets} outlineMode="clash-resolved" />
        : <>
          <SelectedOverlays model={model} selectedInstances={clashSides.b} clipping={clippingEnabled} clippingPlanes={clippingPlanes} levelOffsets={levelOffsets} outlineMode="clash-b" />
          <SelectedOverlays model={model} selectedInstances={clashSides.a} clipping={clippingEnabled} clippingPlanes={clippingPlanes} levelOffsets={levelOffsets} outlineMode="clash-a" />
        </>}</group>}
      {failOutlined.length > 0 && <group name="fail-outlines"><SelectedOverlays model={model} selectedInstances={failOutlined} clipping={clippingEnabled} clippingPlanes={clippingPlanes} levelOffsets={levelOffsets} outlineMode="fail" /></group>}
      {outlineMode !== null && <SelectedOverlays
        model={model}
        selectedInstances={selectedInstances}
        clipping={clippingEnabled}
        clippingPlanes={clippingPlanes}
        levelOffsets={levelOffsets}
        outlineMode={outlineMode}
      />}
      {openingInstances.length > 0 && <OpeningOverlays
        model={model}
        instances={openingInstances}
        selected={selected}
        clipping={clippingEnabled}
        clippingPlanes={clippingPlanes}
        verticalOffsets={verticalOffsets}
      />}
      {clippingEnabled && <SectionCut
        controller={model.sectionOutlines}
        visibleIds={sectionIds}
        clippingPlanes={clippingPlanes}
      />}
    </group>
  )
}

type DisplayGridAxis = {
  key: string
  axisKey: string
  grid: LoadedIfc['grids'][number]
  tag: string
  points: [number, number, number][]
  top: number
}

function verticalGridGeometry(axis: DisplayGridAxis): BufferGeometry {
  const positions: number[] = []
  const indices: number[] = []
  for (const point of axis.points) {
    positions.push(point[0], point[1], point[2], point[0], axis.top, point[2])
  }
  for (let index = 0; index < axis.points.length - 1; index++) {
    const bottom = index * 2
    const top = bottom + 1
    const nextBottom = bottom + 2
    const nextTop = bottom + 3
    indices.push(bottom, nextBottom, nextTop, bottom, nextTop, top)
  }
  const geometry = new BufferGeometry()
  geometry.setAttribute('position', new Float32BufferAttribute(positions, 3))
  geometry.setIndex(indices)
  geometry.computeBoundingBox()
  return geometry
}

/** Datum tags stack nearest first, above the layer of grid-bubble pads (OccludedHtml `under`, 10 to 0). */
const DATUM_TAG_Z: [number, number] = [30, 11]

function GridAxisDatum({
  axis,
  active,
  visibleLabelKeys,
  occlusionKey,
  onToggle,
  overlayInteraction,
}: {
  axis: DisplayGridAxis
  active: boolean
  visibleLabelKeys: ReadonlySet<string>
  occlusionKey: unknown
  onToggle: () => void
  overlayInteraction: RefObject<boolean>
}) {
  const geometry = useMemo(() => active ? verticalGridGeometry(axis) : null, [active, axis])
  useEffect(() => () => geometry?.dispose(), [geometry])
  const topPoints = useMemo(
    () => axis.points.map((point) => [point[0], axis.top, point[2]] as [number, number, number]),
    [axis],
  )
  const verticalEdges = useMemo(() => {
    const first = axis.points[0]
    const last = axis.points[axis.points.length - 1]
    return [first, last].flatMap((point) => point == null ? [] : [
      [point[0], point[1], point[2]] as [number, number, number],
      [point[0], axis.top, point[2]] as [number, number, number],
    ])
  }, [axis])
  const phone = useThree((state) => shellLayout(state.size.width) === 'phone')
  const beginInteraction = () => {
    overlayInteraction.current = true
  }
  const finishInteraction = () => {
    onToggle()
    window.setTimeout(() => { overlayInteraction.current = false }, 0)
  }
  // A touch the platform cancels (a scroll, a gesture) ends without a click: the canvas takes taps again.
  const cancelInteraction = () => { overlayInteraction.current = false }

  return <group>
    <Line
      points={axis.points}
      color={theme.ink}
      lineWidth={theme.stroke}
      dashed={!active}
      dashSize={0.12}
      gapSize={0.08}
      transparent
      opacity={active ? 1 : theme.datumOpacity}
      raycast={() => {}}
    />
    {active && geometry && <>
      <mesh
        geometry={geometry}
        renderOrder={1}
        raycast={() => {}}
      >
        <meshBasicMaterial
          color={theme.ink}
          transparent
          opacity={theme.datumFillOpacity}
          depthWrite={false}
          side={DoubleSide}
        />
      </mesh>
      <Line points={topPoints} color={theme.ink} lineWidth={theme.stroke} raycast={() => {}} />
      <Line points={verticalEdges} segments color={theme.ink} lineWidth={theme.stroke} raycast={() => {}} />
    </>}
    {[axis.points[0], axis.points[axis.points.length - 1]].map((position, endpoint) => position
      && visibleLabelKeys.has(gridLabelKey(axis.key, endpoint)) && <OccludedHtml
      key={gridLabelKey(axis.key, endpoint)}
      position={position}
      occlusionKey={occlusionKey}
      center
      zIndexRange={DATUM_TAG_Z}
      style={{ pointerEvents: 'auto' }}
      // A phone's 44 px pad: in its own layer under every tag, so it takes only taps no tag takes.
      under={phone && <span className="datum-hit" aria-hidden="true" data-grid-id={axis.grid.expressID}
        onPointerDown={(event) => { event.stopPropagation(); beginInteraction() }}
        onPointerCancel={cancelInteraction}
        onClick={(event) => { event.stopPropagation(); finishInteraction() }} />}
    ><button
      type="button"
      className="datum-tag datum-bubble"
      aria-label={`${axis.grid.name} · Axis ${axis.tag}`}
      data-grid-id={axis.grid.expressID}
      title={`${axis.grid.name} · Axis ${axis.tag}`}
      aria-pressed={active}
      onPointerDown={(event) => { event.stopPropagation(); beginInteraction() }}
      onClick={(event) => { event.stopPropagation(); finishInteraction() }}
    >{axis.tag}</button></OccludedHtml>)}
  </group>
}

function SectionBoxEdges({ bounds }: { bounds: CropBounds }) {
  return <mesh
    position={[bounds.centerX, bounds.centerY, bounds.centerZ]}
    rotation={[0, bounds.rotationY, 0]}
    scale={[bounds.sizeX, bounds.sizeY, bounds.sizeZ]}
    raycast={() => {}}
  >
    <boxGeometry />
    <meshBasicMaterial visible={false} />
    <Edges color={theme.ink} lineWidth={theme.stroke} depthWrite={false} renderOrder={CROP_EDGE_RENDER_ORDER} raycast={() => {}} />
  </mesh>
}

function CropBoxOverlay({
  bounds,
  renderResources,
  selectedFace,
  onSelectFace,
  onChange,
  overlayInteraction,
}: {
  bounds: CropBounds
  renderResources: readonly ViewerRenderResources[]
  selectedFace: CropFace | null
  onSelectFace: (face: CropFace | null) => void
  onChange: (bounds: CropBounds) => void
  overlayInteraction: RefObject<boolean>
}) {
  const authoring = useAuthoring(s => s.tool !== 'select')
  useEffect(() => { if (authoring && selectedFace) onSelectFace(null) }, [authoring, selectedFace, onSelectFace])
  const [hoveredFace, setHoveredFace] = useState<CropFace | null>(null)
  const facePointerId = useRef<number | null>(null)
  const pickers = useMemo(
    () => renderResources.flatMap((resources) => resources.groups.map((group) => group.mesh)),
    [renderResources],
  )
  const faceRaycaster = useMemo(() => new Raycaster(), [])
  const faces = useMemo(() => {
    const size = new Vector3(bounds.sizeX, bounds.sizeY, bounds.sizeZ)
    const definitions: {
      key: CropFace
      size: [number, number]
    }[] = [
      { key: 'minX', size: [size.z, size.y] },
      { key: 'maxX', size: [size.z, size.y] },
      { key: 'minY', size: [size.x, size.z] },
      { key: 'maxY', size: [size.x, size.z] },
      { key: 'minZ', size: [size.x, size.y] },
      { key: 'maxZ', size: [size.x, size.y] },
    ]
    return definitions.map((face) => {
      const pose = cropFacePose(bounds, face.key)
      return {
        ...face,
        normal: pose.normal,
        position: pose.position,
        planeQuaternion: pose.quaternion,
        handleMatrix: new Matrix4().compose(
          pose.position,
          new Quaternion().setFromUnitVectors(new Vector3(1, 0, 0), pose.normal),
          new Vector3(1, 1, 1),
        ),
      }
    })
  }, [bounds])
  const activeFace = faces.find((face) => face.key === selectedFace) ?? null
  const boxCenter = useMemo(() => [
    bounds.centerX,
    bounds.centerY,
    bounds.centerZ,
  ] as [number, number, number], [bounds])
  const boxHandleMatrix = useMemo(
    () => new Matrix4().makeTranslation(...boxCenter),
    [boxCenter],
  )
  const finishPointerInteraction = () => {
    window.setTimeout(() => { overlayInteraction.current = false }, 0)
  }
  const beginPointerInteraction = () => {
    overlayInteraction.current = true
  }
  // Esc during a handle drag puts the box back and stays in Section; the rest of that drag is ignored.
  const dragCancelled = useRef(false)
  const drag = useRef<ReturnType<typeof clipDrag> | null>(null)
  useEffect(() => () => sectionDrag.set(null), [])
  const beginDrag = () => {
    beginPointerInteraction()
    const cut = drag.current = clipDrag()
    dragCancelled.current = false
    sectionDrag.set(() => { dragCancelled.current = true; sectionDrag.set(null); cut.cancel() })
  }
  const dragTo = (next: CropBounds) => {
    if (dragCancelled.current) return
    onChange(next)
    drag.current?.wrote()
  }
  const endDrag = () => {
    sectionDrag.set(null)
    finishPointerInteraction()
  }
  const modelIsUnderPointer = (
    ray: ThreeEvent<PointerEvent>['ray'],
    forceCropFace: boolean,
  ) => {
    if (renderResources.some(resource => resource.disposed)) return false
    faceRaycaster.ray.copy(ray)
    return !forceCropFace && faceRaycaster.intersectObjects(pickers, false).some((hit) => (
      renderResources.some(resource => resource.isMeshDisplayed(hit.object)) && cropContainsPoint(bounds, hit.point)
    ))
  }
  const finishCapturedInteraction = (event: ThreeEvent<PointerEvent>) => {
    if (facePointerId.current !== event.pointerId) return
    facePointerId.current = null
    event.stopPropagation()
    const target = event.target as HTMLElement
    if (target.hasPointerCapture(event.pointerId)) target.releasePointerCapture(event.pointerId)
    finishPointerInteraction()
  }

  return <group>
    <SectionBoxEdges bounds={bounds} />
    {faces.map((face) => <mesh
      key={face.key}
      position={face.position}
      quaternion={face.planeQuaternion}
      renderOrder={CROP_FACE_RENDER_ORDER}
      raycast={authoring || activeFace ? () => {} : Mesh.prototype.raycast}
      onPointerMove={event => {
        if (event.intersections[0]?.object === event.object) {
          setHoveredFace(modelIsUnderPointer(event.ray, event.altKey) ? null : face.key)
        }
      }}
      onPointerOut={() => setHoveredFace(current => current === face.key ? null : current)}
      onPointerDown={(event) => {
        if (modelIsUnderPointer(event.ray, event.altKey)) return
        event.stopPropagation()
        beginPointerInteraction()
        facePointerId.current = event.pointerId
        const target = event.target as HTMLElement
        try {
          target.setPointerCapture(event.pointerId)
        } catch {
          // Pointer capture can be unavailable for synthetic or cancelled events.
        }
      }}
      onPointerUp={finishCapturedInteraction}
      onPointerCancel={finishCapturedInteraction}
      onClick={(event) => {
        if (modelIsUnderPointer(event.ray, event.altKey)) return
        event.stopPropagation()
        overlayInteraction.current = true
        onSelectFace(face.key)
        finishPointerInteraction()
      }}
    >
      <planeGeometry args={face.size} />
      <meshBasicMaterial
        color={selectedFace === face.key ? theme.selected : theme.ink}
        transparent
        opacity={selectedFace === face.key ? theme.selectedFaceOpacity : !activeFace && hoveredFace === face.key ? theme.hoverOpacity : 0}
        depthWrite={false}
        side={DoubleSide}
      />
    </mesh>)}
    {activeFace && <ScreenSizer position={activeFace.position} scale={1}>
      <SolidArrow
        direction={activeFace.normal}
        color={theme.selected}
      />
    </ScreenSizer>}
    {activeFace && <PivotControls
      key={activeFace.key}
      matrix={activeFace.handleMatrix}
      autoTransform={false}
      activeAxes={[true, false, false]}
      disableSliders
      disableRotations
      disableScaling
      fixed
      scale={46}
      lineWidth={5}
      depthTest={false}
      opacity={0}
      axisColors={[theme.selected, theme.selected, theme.selected]}
      hoveredColor={theme.paper}
      onDragStart={beginDrag}
      onDrag={(local) => {
        const position = new Vector3().setFromMatrixPosition(local)
        dragTo(setCropFace(bounds, activeFace.key, position))
      }}
      onDragEnd={endDrag}
    ><group /></PivotControls>}
    {activeFace && <PivotControls
      matrix={boxHandleMatrix}
      autoTransform={false}
      disableRotations
      disableScaling
      fixed
      scale={54}
      lineWidth={5}
      depthTest={false}
      opacity={0}
      onDragStart={beginDrag}
      onDrag={(local) => {
        const nextCenter = new Vector3().setFromMatrixPosition(local)
        const offset = nextCenter.sub(new Vector3(...boxCenter))
        dragTo(translateCropBounds(bounds, offset))
      }}
      onDragEnd={endDrag}
    >
      <SolidTranslationAxes />
    </PivotControls>}
  </group>
}

function SolidArrow({ direction, color }: { direction: Vector3; color: string }) {
  const quaternion = useMemo(
    () => new Quaternion().setFromUnitVectors(new Vector3(0, 1, 0), direction),
    [direction],
  )
  return <group quaternion={quaternion}>
    <mesh position={[0, 16, 0]} renderOrder={CROP_HANDLE_RENDER_ORDER} raycast={() => {}}>
      <cylinderGeometry args={[2.5, 2.5, 32, 12]} />
      <meshBasicMaterial color={color} depthTest={false} depthWrite={false} toneMapped={false} />
    </mesh>
    <mesh position={[0, 39, 0]} renderOrder={CROP_HANDLE_RENDER_ORDER} raycast={() => {}}>
      <coneGeometry args={[6, 14, 16]} />
      <meshBasicMaterial color={color} depthTest={false} depthWrite={false} toneMapped={false} />
    </mesh>
  </group>
}

function SolidTranslationAxes() {
  return <ScreenSizer scale={1}>
    <SolidArrow direction={new Vector3(1, 0, 0)} color={theme.ink} />
    <SolidArrow direction={new Vector3(0, 1, 0)} color={theme.ink} />
    <SolidArrow direction={new Vector3(0, 0, 1)} color={theme.ink} />
  </ScreenSizer>
}

function LevelDatumPlane({
  expressID,
  name,
  elevation,
  points,
  active,
  showLabel,
  occlusionKey,
  onToggle,
  overlayInteraction,
}: {
  expressID: number
  name: string
  elevation: number
  points: [number, number, number][]
  active: boolean
  showLabel: boolean
  occlusionKey: unknown
  onToggle: () => void
  overlayInteraction: RefObject<boolean>
}) {
  const geometry = useMemo(() => {
    if (!active) return null
    const result = new BufferGeometry()
    result.setAttribute('position', new Float32BufferAttribute(points.flat(), 3))
    result.setIndex([0, 1, 2, 0, 2, 3])
    result.computeBoundingBox()
    return result
  }, [active, points])
  useEffect(() => () => geometry?.dispose(), [geometry])
  const outline = useMemo(
    () => points.length === 0 ? [] : [...points, points[0]!],
    [points],
  )
  const beginInteraction = () => { overlayInteraction.current = true }
  const finishInteraction = () => {
    onToggle()
    window.setTimeout(() => { overlayInteraction.current = false }, 0)
  }

  return <group>
    {geometry && <mesh
      name={`Level datum #${expressID}`}
      geometry={geometry}
      renderOrder={1}
      raycast={() => {}}
    >
      <meshBasicMaterial
        color={theme.ink}
        transparent
        opacity={theme.datumFillOpacity}
        depthWrite={false}
        side={DoubleSide}
      />
    </mesh>}
    <Line
      points={outline}
      color={theme.ink}
      lineWidth={theme.stroke}
      transparent
      opacity={active ? 1 : theme.datumOpacity}
      raycast={() => {}}
    />
    {showLabel && points[0] && <OccludedHtml
      position={points[0]}
      occlusionKey={occlusionKey}
      center
      zIndexRange={DATUM_TAG_Z}
      style={{ pointerEvents: 'auto' }}
    ><button
      type="button"
      className="datum-tag"
      title={`Level ${name} · ${elevation.toFixed(2)} m`}
      data-storey-id={expressID}
      aria-pressed={active}
      onPointerDown={(event) => { event.stopPropagation(); beginInteraction() }}
      onClick={(event) => { event.stopPropagation(); finishInteraction() }}
    >{name} · {elevation.toFixed(2)} m</button></OccludedHtml>}
  </group>
}

type DatumLabelCandidate = {
  key: string
  position: readonly [number, number, number]
  active: boolean
}

function sameLabelKeys(left: ReadonlySet<string>, right: ReadonlySet<string>): boolean {
  return left.size === right.size && [...left].every((key) => right.has(key))
}

function useVisibleDatumLabelKeys(candidates: readonly DatumLabelCandidate[]): ReadonlySet<string> {
  const camera = useThree((state) => state.camera)
  const size = useThree((state) => state.size)
  const cameraPosition = useRef(new Vector3())
  const point = useRef(new Vector3())
  const lastRankedAt = useRef(Number.NEGATIVE_INFINITY)
  const [visibleKeys, setVisibleKeys] = useState<ReadonlySet<string>>(new Set())
  // A tag under a sheet would show cut off at its edge: only the uncovered canvas shows tags.
  const hasModels = useViewerStore((state) => state.models.length > 0)
  const nav = useUiStore((state) => state.navTab !== null) && hasModels
  const inspector = useUiStore((state) => state.inspectorOpen) && hasModels
  const full = useUiStore((state) => state.sheetFull)

  const rank = useCallback(() => {
    camera.updateMatrixWorld()
    camera.getWorldPosition(cameraPosition.current)
    const open = uncovered(size.width, size.height, { nav, inspector, full: shellLayout(size.width) === 'phone' && full })
    // Half a tag clear of each covered edge.
    const inset = 12
    const scores = candidates.map((candidate) => {
      point.current.set(...candidate.position)
      const distanceSquared = point.current.distanceToSquared(cameraPosition.current)
      point.current.project(camera)
      const x = (point.current.x + 1) / 2 * size.width, y = (1 - point.current.y) / 2 * size.height
      return {
        key: candidate.key,
        active: candidate.active,
        inViewport: point.current.z >= -1 && point.current.z <= 1
          && Math.abs(point.current.x) <= 1
          && Math.abs(point.current.y) <= 1
          && x >= open.left + (open.left > 0 ? inset : 0) && x <= open.right - (open.right < size.width ? inset : 0)
          && y >= open.top + (open.top > 0 ? inset : 0) && y <= open.bottom - (open.bottom < size.height ? inset : 0),
        distanceSquared,
      }
    })
    const next = cappedDatumLabelKeys(scores, MAX_VISIBLE_DATUM_LABELS)
    setVisibleKeys((current) => sameLabelKeys(current, next) ? current : next)
  }, [camera, candidates, full, inspector, nav, size.height, size.width])

  useLayoutEffect(rank, [rank])
  useFrame(({ clock }) => {
    if (clock.elapsedTime - lastRankedAt.current < DATUM_LABEL_RANK_INTERVAL_SECONDS) return
    lastRankedAt.current = clock.elapsedTime
    rank()
  })
  return visibleKeys
}

function GridOverlay({
  model,
  selectedGridAxes,
  selectedLevels,
  clipping,
  cropBounds,
  showGridAxes,
  showLevelDatums,
  levelOffsets,
  occlusionKey,
  onToggleGridAxis,
  onToggleLevel,
  onDatumInteraction,
  overlayInteraction,
}: {
  model: LoadedIfc | null
  selectedGridAxes: ReadonlySet<string>
  selectedLevels: ReadonlySet<number>
  clipping: boolean
  cropBounds: CropBounds | null
  showGridAxes: boolean
  showLevelDatums: boolean
  levelOffsets: ReadonlyMap<number, number>
  occlusionKey: unknown
  onToggleGridAxis: (axisKey: string) => void
  onToggleLevel: (expressID: number) => void
  onDatumInteraction: () => void
  overlayInteraction: RefObject<boolean>
}) {
  useViewerStore(() => model?.datumRevision ?? 0)
  const activeCrop = clipping ? cropBounds : null
  const hasInstances = !!model?.instances.length || !!model?.streaming
  const bounds = model?.bounds, grids = model?.grids, levels = model?.levels
  const axes = useMemo(() => {
    if (!bounds || !grids) return []
    const topOffset = Math.max(0, ...levelOffsets.values())
    const { bottom, top } = gridDatumRange(bounds, topOffset, levels, hasInstances)
    const cropBottom = activeCrop ? activeCrop.centerY - activeCrop.sizeY / 2 : bottom
    const cropTop = activeCrop ? activeCrop.centerY + activeCrop.sizeY / 2 : top
    const visibleBottom = Math.max(bottom, cropBottom)
    const visibleTop = Math.min(top, cropTop)
    if (visibleTop <= visibleBottom) return []
    return grids.flatMap((grid) => grid.axes.flatMap((axis) => {
      const points: [number, number, number][] = []
      for (let offset = 0; offset < axis.points.length; offset += 3) {
        points.push([
          axis.points[offset] ?? 0,
          visibleBottom,
          axis.points[offset + 2] ?? 0,
        ])
      }
      if (points.length < 2) return []
      const axisKey = gridAxisKey(grid.expressID, axis.expressID)
      const extended = hasInstances ? extendGridPoints(points, bounds) : points
      const runs = activeCrop ? clipGridPointsToCrop(extended, activeCrop) : [extended]
      return runs.map((run, runIndex) => ({
        key: `${axisKey}-${runIndex}`,
        axisKey,
        grid,
        tag: axis.tag,
        points: run,
        top: visibleTop,
      }))
    }))
  }, [activeCrop, bounds, grids, levels, hasInstances, levelOffsets])

  const levelDatums = useMemo(() => {
    if (!model || !levels) return []
    const footprint = datumFootprint(model, activeCrop)
    const all = levels.flatMap((level) => {
      const elevation = level.elevation
      if (elevation == null || level.ifcElevation == null) return []
      const y = elevation + (levelOffsets.get(level.expressID) ?? 0) + 0.02
      if (activeCrop && !cropContainsElevation(activeCrop, y)) return []
      return [{ level, elevation: level.ifcElevation, points: datumFootprintPoints(footprint, y) }]
    })
    // Cap unselected level planes on multi-building city models (e.g. 1,201 storeys)
    // so enabling Levels never spawns 1,200+ draw calls or a solid black border wall.
    const MAX_UNSELECTED_LEVEL_PLANES = 32
    if (all.length <= MAX_UNSELECTED_LEVEL_PLANES) return all
    const step = Math.ceil(all.length / MAX_UNSELECTED_LEVEL_PLANES)
    return all.filter((item, index) => selectedLevels.has(item.level.expressID) || index % step === 0)
  }, [activeCrop, levelOffsets, levels, model, selectedLevels])
  const drawing = useAuthoring(s => s.tool !== 'select')
  const labelCandidates = useMemo<DatumLabelCandidate[]>(() => drawing ? [] : [
    ...(showGridAxes ? axes.flatMap((axis) => (
      [axis.points[0], axis.points[axis.points.length - 1]].flatMap((position, endpoint) => (
        position === undefined ? [] : [{
          key: gridLabelKey(axis.key, endpoint),
          position,
          active: selectedGridAxes.has(axis.axisKey),
        }]
      ))
    )) : []),
    ...(showLevelDatums ? levelDatums.flatMap((level) => level.points[0] === undefined ? [] : [{
      key: levelLabelKey(level.level.expressID),
      position: level.points[0],
      active: selectedLevels.has(level.level.expressID),
    }]) : []),
  ], [drawing, axes, levelDatums, selectedGridAxes, selectedLevels, showGridAxes, showLevelDatums])
  const visibleLabelKeys = useVisibleDatumLabelKeys(labelCandidates)

  return <group>
    {showGridAxes && axes.map((axis) => <GridAxisDatum
      key={axis.key}
      axis={axis}
      active={selectedGridAxes.has(axis.axisKey)}
      visibleLabelKeys={visibleLabelKeys}
      occlusionKey={occlusionKey}
      onToggle={() => {
        onDatumInteraction()
        onToggleGridAxis(axis.axisKey)
      }}
      overlayInteraction={overlayInteraction}
    />)}
    {showLevelDatums && levelDatums.map((level) => <LevelDatumPlane
      key={level.level.expressID}
      expressID={level.level.expressID}
      name={level.level.name}
      elevation={level.elevation}
      points={level.points}
      active={selectedLevels.has(level.level.expressID)}
      showLabel={visibleLabelKeys.has(levelLabelKey(level.level.expressID))}
      occlusionKey={occlusionKey}
      onToggle={() => {
        onDatumInteraction()
        onToggleLevel(level.level.expressID)
      }}
      overlayInteraction={overlayInteraction}
    />)}
  </group>
}

function OnDemandShadows({
  workspaceKey,
  model,
  hidden,
  isolated,
  clipping,
  cropBounds,
  verticalOffsets,
}: Pick<ViewerStateProps, 'model' | 'hidden' | 'isolated' | 'clipping' | 'cropBounds'> & {
  workspaceKey: unknown
  verticalOffsets: ReadonlyMap<number, number>
}) {
  const renderer = useThree((state) => state.gl)
  const invalidate = useThree((state) => state.invalidate)

  useLayoutEffect(() => {
    const shadows = renderer.shadowMap
    const previousAutoUpdate = shadows.autoUpdate
    shadows.autoUpdate = false
    shadows.needsUpdate = true
    invalidate()
    return () => {
      shadows.autoUpdate = previousAutoUpdate
      shadows.needsUpdate = true
    }
  }, [invalidate, renderer])

  useLayoutEffect(() => {
    renderer.shadowMap.needsUpdate = true
    invalidate()
  }, [clipping, cropBounds, hidden, invalidate, isolated, model, renderer, verticalOffsets, workspaceKey])

  return null
}

function CameraRig({
  models,
  sceneBounds,
  clipping,
  cropBounds,
  fitToken,
  focusToken,
  roomViewToken,
  geometryMode,
  offsetsByModel,
  controlsRef,
  preserveRollRef,
}: {
  models: readonly ViewerModel[]
  sceneBounds: Box3 | null
  clipping: boolean
  cropBounds: CropBounds | null
  fitToken: number
  focusToken: number
  roomViewToken: number
  geometryMode: ViewerGeometryMode
  offsetsByModel: ReadonlyMap<string, ReadonlyMap<number, number>>
  controlsRef: RefObject<OrbitControlsImpl | null>
  preserveRollRef: RefObject<boolean>
}) {
  const highlightIssues = useViewerStore(state => state.lens === 'geometry')
  const issueMarkerToken = useViewerStore(state => state.issueMarkerToken)
  const showOpenings = useViewerStore(state => state.showOpenings)
  const camera = useThree((state) => state.camera)
  const controls = useThree(state => state.controls)
  const size = useThree(state => state.size)
  const previousSize = useRef([size.width, size.height])
  const applyingPoseRef = useRef(false)
  const userMovedCameraRef = useRef(false)
  const lastAutoFitSphereRef = useRef<Sphere | null>(null)
  const lastAutoFitAtRef = useRef(0)
  const issueRevealToken = useViewerStore(state => state.issueRevealToken)
  const resizeRefitUntil = useRef(0)
  useLayoutEffect(() => {
    if (issueRevealToken) resizeRefitUntil.current = performance.now() + 600
  }, [issueRevealToken])
  useEffect(() => {
    const orbit = controlsRef.current
    const onControlStart = () => {
      resizeRefitUntil.current = 0
      if (!applyingPoseRef.current) {
        preserveRollRef.current = false
        userMovedCameraRef.current = true
      }
    }
    orbit?.addEventListener('start', onControlStart)
    return () => orbit?.removeEventListener('start', onControlStart)
  }, [controls, controlsRef, preserveRollRef])
  const invalidate = useThree(state => state.invalidate)
  const bounds = useBounds()
  const handledFocusToken = useRef(focusToken)
  const handledRoomViewToken = useRef(roomViewToken)
  const selectedBox = useMemo(() => {
    const box = new Box3()
    for (const entry of models) {
      if (!entry.visible || entry.selected.size === 0) continue
      box.union(selectionBox(
        entry.model,
        entry.selected,
        offsetsByModel.get(entry.id),
      ))
    }
    return box
  }, [models, offsetsByModel])
  const ghostBounds = useCompareStore(state => state.ghostBounds)
  const clippingBox = useMemo(() => {
    // Inspected anchors mutate lazily; their revision invalidates this cache.
    void issueMarkerToken
    if (clipping && cropBounds) return cropBoundsToBox(cropBounds)
    if (!sceneBounds && ghostBounds.size === 0) return null
    const box = sceneBounds ? sceneBounds.clone() : new Box3()
    for (const ghostBox of ghostBounds.values()) box.union(ghostBox)
    for (const entry of models) {
      if (!entry.visible) continue
      const ids = highlightIssues ? entry.model.issueAnchors?.keys() ?? [] : entry.selected
      extendIssueMarkerBounds(box, entry.model, ids, { ...entry, geometryMode, showOpenings }, offsetsByModel.get(entry.id))
    }
    return box.isEmpty() ? null : box
  }, [clipping, cropBounds, sceneBounds, ghostBounds, models, highlightIssues, issueMarkerToken, geometryMode, showOpenings, offsetsByModel])
  const clipCache = useRef<{ scene: Box3 | null; plane?: Box3; bounds: ReturnType<typeof cameraClippingBounds> | null } | null>(null)
  const sceneBoundsRef = useRef(sceneBounds)
  sceneBoundsRef.current = sceneBounds

  const pendingFrame = useRef<{ box: Box3; position: Vector3 } | null>(null)
  // Fit and focus aim at the safe frame, the part of the window no sheet or bar
  // covers. The camera keeps looking at the target; a view offset moves the
  // image so the target sits at the safe frame's centre. Opening a sheet later
  // moves nothing; the next fit aims at the new frame.
  const viewShift = useRef<[number, number]>([0, 0])
  const sizeRef = useRef(size)
  sizeRef.current = size
  const applyViewShift = useCallback(() => {
    const [x, y] = viewShift.current
    const { width, height } = sizeRef.current
    if ((!x && !y) || width <= 0 || height <= 0) camera.clearViewOffset()
    else camera.setViewOffset(width, height, -x, -y, width, height)
    invalidate()
  }, [camera, invalidate])
  useLayoutEffect(applyViewShift, [applyViewShift, size.width, size.height])
  // Walk looks through the canvas centre, where its crosshair is: no shift.
  const walking = useViewerStore(state => state.tool === 'walk')
  useLayoutEffect(() => {
    if (!walking) return
    viewShift.current = [0, 0]
    applyViewShift()
  }, [applyViewShift, walking])
  const frame = useCallback((box: Box3, distanceScale = 1, elevationDeg?: number, back?: Vector3, margin?: number, minDistance?: number) => {
    preserveRollRef.current = false
    camera.up.set(0, 1, 0)
    const { width: W, height: H } = sizeRef.current
    makeRoomToFrame(W, H)
    const ui = uiStore.getState()
    const phone = shellLayout(W) === 'phone'
    const nav = ui.navTab !== null && viewerStore.getState().models.length > 0
    const safe = safeFrame(W, H, { nav, inspector: ui.inspectorOpen, full: phone && ui.sheetFull })
    const w = Math.max(1, safe.right - safe.left), h = Math.max(1, safe.bottom - safe.top)
    viewShift.current = W > 0 && H > 0 ? [(safe.left + safe.right - W) / 2, (safe.top + safe.bottom - H) / 2] : [0, 0]
    applyViewShift()
    bounds.refresh(box)
    const { center, distance } = bounds.getSize()
    const direction = back ?? camera.getWorldDirection(new Vector3()).negate()
    const perspective = camera instanceof ThreePerspectiveCamera
    // Bounds fits the whole canvas; scale its distance to fit the safe frame.
    const fitScale = H > 0 ? Math.max(H / h, H / w) / Math.max(1, H / W) : 1
    const safeFov = perspective && H > 0 ? 2 * Math.atan(Math.tan(camera.fov * Math.PI / 360) * h / H) * 180 / Math.PI : 0
    const raised = elevationDeg === undefined ? undefined : perspective
      ? raisedView(box, direction, safeFov, w / h, elevationDeg, margin, minDistance)
      : raisedView(box, direction, 42, 1, elevationDeg, margin, minDistance)
    const position = raised?.position ?? center.clone().addScaledVector(direction, Math.max(distance * distanceScale * (perspective ? fitScale : 1), 0.1))
    const framingDistance = position.distanceTo(center)
    bounds.moveTo(position).lookAt({ target: center, up: [0, 1, 0] })
    if (camera instanceof ThreeOrthographicCamera) {
      // Orthographic fits by zoom, to the safe frame. Bounds' own fit would
      // size to the whole canvas; its 1.25 margin applies as there.
      let halfWidth = raised?.halfWidth ?? 0, halfHeight = raised?.halfHeight ?? 0
      if (!raised) {
        const view = new Matrix4().lookAt(position, center, camera.up).setPosition(position).invert()
        for (let corner = 0; corner < 8; corner++) {
          const point = new Vector3(corner & 1 ? box.max.x : box.min.x, corner & 2 ? box.max.y : box.min.y, corner & 4 ? box.max.z : box.min.z).applyMatrix4(view)
          halfWidth = Math.max(halfWidth, Math.abs(point.x) * 1.25)
          halfHeight = Math.max(halfHeight, Math.abs(point.y) * 1.25)
        }
      }
      camera.zoom = Math.min((camera.right - camera.left) / 2 / Math.max(halfWidth, 1e-6) * w / Math.max(1, W), (camera.top - camera.bottom) / 2 / Math.max(halfHeight, 1e-6) * h / Math.max(1, H))
      camera.updateProjectionMatrix()
    }
    // Re-centering the orbit pivot is just as important as moving the camera.
    // Flush OrbitControls damping so the camera doesn't drift after Bounds finishes.
    const controls = controlsRef.current
    if (controls) {
      const damping = controls.enableDamping
      controls.enableDamping = false
      controls.target.copy(center)
      controls.update()
      controls.enableDamping = damping
    }
    pendingFrame.current = { box: box.clone(), position: position.clone() }
    performance.clearMarks('ifc-camera-frame-ready')
    performance.clearMarks('ifc-camera-frame')
    performance.mark('ifc-camera-frame', { detail: { center: center.toArray(), distance: framingDistance, aspect: camera instanceof ThreePerspectiveCamera ? camera.aspect : null, projectedCenter: center.clone().project(camera).toArray() } })
    invalidate()
  }, [applyViewShift, bounds, camera, controlsRef, invalidate, preserveRollRef])

  useEffect(() => registerScopeFramer((box, elevationDeg, product) => {
    const position = camera.position.clone(), target = controlsRef.current?.target.clone() ?? box.getCenter(new Vector3()), up = camera.up.clone()
    if (product) frame(box, 1, elevationDeg, productView(box, camera.getWorldDirection(new Vector3()), sceneBoundsRef.current), PRODUCT_FIT, PRODUCT_MIN_DISTANCE)
    else frame(box, 1, elevationDeg)
    return () => {
      pendingFrame.current = null
      bounds.moveTo(position).lookAt({ target, up })
      controlsRef.current?.target.copy(target)
      controlsRef.current?.update()
      performance.mark('ifc-scope-camera-restore', { detail: { position: position.toArray(), target: target.toArray() } })
      invalidate()
    }
  }), [bounds, camera, controlsRef, frame, invalidate])

  const liveStreamBoxRef = useRef<Box3 | null>(null)
  const pose = useViewerStore(state => state.cameraPose)
  const handledFitToken = useRef(0)
  useEffect(() => {
    // Installing another default camera also replaces Bounds and OrbitControls.
    // Fit only when fitToken advances.
    if (fitToken === handledFitToken.current) return
    const box = liveStreamBoxRef.current ?? sceneBoundsRef.current
    if (!box || box.isEmpty()) return
    // Wait until the orbit controls drive this camera, or the fit is lost.
    const orbit = controlsRef.current
    if (!orbit || controls !== orbit || orbit.object !== camera) return
    handledFitToken.current = fitToken
    userMovedCameraRef.current = false
    lastAutoFitSphereRef.current = box.getBoundingSphere(new Sphere())
    lastAutoFitAtRef.current = performance.now()
    frame(box)
  }, [camera, controls, controlsRef, fitToken, frame])

  const anyStreaming = models.some(entry => entry.visible && entry.model.streaming)
  const wasStreamingRef = useRef(false)
  useEffect(() => {
    const streamingModels = models.filter(entry => entry.visible && entry.model.streaming)
    if (streamingModels.length === 0) {
      liveStreamBoxRef.current = null
      if (wasStreamingRef.current && !userMovedCameraRef.current && sceneBounds && !sceneBounds.isEmpty()) {
        const nextSphere = sceneBounds.getBoundingSphere(new Sphere())
        const prev = lastAutoFitSphereRef.current
        if (!prev
          || Math.abs(nextSphere.radius - prev.radius) > prev.radius * 0.05
          || nextSphere.center.distanceTo(prev.center) > Math.max(prev.radius * 0.05, 0.5)) {
          lastAutoFitSphereRef.current = nextSphere
          lastAutoFitAtRef.current = performance.now()
          frame(sceneBounds)
        }
      }
      wasStreamingRef.current = false
      return
    }
    wasStreamingRef.current = true
    const unsubscribes = streamingModels.map(entry => entry.model.renderResources.subscribeStream(() => {
      const liveBox = new Box3()
      for (const m of models) {
        if (!m.visible) continue
        liveBox.union(modelBoundsBoxWithOffsets(m.model, offsetsByModel.get(m.id) ?? NO_OFFSETS))
      }
      if (liveBox.isEmpty()) return
      liveStreamBoxRef.current = liveBox
      // Always refresh camera far/near bounds as new chunks arrive, even if the user orbited.
      clipCache.current = null
      if (userMovedCameraRef.current) return
      const now = performance.now()
      if (now - lastAutoFitAtRef.current < 400) return
      const nextSphere = liveBox.getBoundingSphere(new Sphere())
      const prev = lastAutoFitSphereRef.current
      if (!prev
        || nextSphere.radius > prev.radius * 1.15
        || nextSphere.center.distanceTo(prev.center) > Math.max(prev.radius * 0.15, 0.5)) {
        lastAutoFitSphereRef.current = nextSphere
        lastAutoFitAtRef.current = now
        frame(liveBox)
      }
    }))
    return () => { for (const unsub of unsubscribes) unsub() }
  }, [frame, models, offsetsByModel, sceneBounds, anyStreaming])

  useEffect(() => {
    const orbit = controlsRef.current
    if (!pose || !orbit || controls !== orbit || orbit.object !== camera ||
      (pose.kind === 'perspective') !== (camera instanceof ThreePerspectiveCamera)) return
    pendingFrame.current = null
    applyingPoseRef.current = true
    try {
      orbit.dispatchEvent({ type: 'start', target: orbit })
      const distance = viewerStore.getState().reviewOrbitDistance ?? Math.max(0.1, camera.position.distanceTo(orbit.target))
      // Flush any residual orbit damping before installing the absolute pose.
      const damping = orbit.enableDamping
      orbit.enableDamping = false
      orbit.update()
      orbit.enableDamping = damping
      orbit.target.copy(restoreCamera(camera, pose, distance))
      preserveRollRef.current = Math.abs(camera.up.y - 1) > 1e-5
      orbit.update()
      viewerStore.getState().clearCameraPose()
    } finally {
      applyingPoseRef.current = false
    }
    invalidate()
  }, [camera, controls, controlsRef, invalidate, pose, preserveRollRef])

  const selectedBoxRef = useRef(selectedBox)
  selectedBoxRef.current = selectedBox
  useEffect(() => {
    const prevHeight = previousSize.current[1]!
    const changed = previousSize.current[0] !== size.width || prevHeight !== size.height
    previousSize.current = [size.width, size.height]
    if (camera instanceof ThreeOrthographicCamera && prevHeight > 0 && size.height > 0 && size.height !== prevHeight) {
      camera.zoom *= size.height / prevHeight
      camera.updateProjectionMatrix()
      invalidate()
    }
    if (!changed || performance.now() > resizeRefitUntil.current) return
    // Only follow the panel/notice transition caused by an issue-row reveal.
    // User navigation ends that short window immediately.
    const request = requestAnimationFrame(() => {
      if (performance.now() > resizeRefitUntil.current) return
      const box = selectedBoxRef.current
      if (!box.isEmpty()) frame(box, geometryMode === 'rooms' ? 3.5 : 1)
    })
    return () => cancelAnimationFrame(request)
  }, [camera, frame, geometryMode, invalidate, size.width, size.height])

  useFrame((state) => {
    const authoring = authoringStore.getState()
    const plane = authoring.tool !== 'select' ? authoring.plane?.layout.bounds : undefined
    const effectiveClipBox = clipping ? clippingBox : (liveStreamBoxRef.current ?? clippingBox)
    if (!clipCache.current || clipCache.current.scene !== effectiveClipBox || clipCache.current.plane !== plane) {
      const box = plane ? plane.clone().union(effectiveClipBox ?? new Box3()) : effectiveClipBox
      clipCache.current = { scene: effectiveClipBox, plane, bounds: box && cameraClippingBounds(box) }
    }
    if (clipCache.current.bounds) applyCameraClipping(camera, clipCache.current.bounds)
    const viewportHeightCss = sizeRef.current.height
    if (viewportHeightCss > 0) {
      let anyShadowLodChanged = false
      const activeModels = viewerStore.getState().models
      for (let i = 0; i < activeModels.length; i++) {
        const entry = activeModels[i]!
        if (entry.visible && !entry.model.renderResources.disposed) {
          if (entry.model.renderResources.updateChunkLod(camera, viewportHeightCss) && entry.model.renderResources.shadowsEnabled) {
            anyShadowLodChanged = true
          }
        }
      }
      if (anyShadowLodChanged) state.gl.shadowMap.needsUpdate = true
    }
    const pending = pendingFrame.current
    if (pending && camera.position.distanceToSquared(pending.position) < 0.000001) {
      const box = pending.box
      const corners: number[][] = []
      for (const x of [box.min.x, box.max.x]) for (const y of [box.min.y, box.max.y]) for (const z of [box.min.z, box.max.z]) corners.push(new Vector3(x, y, z).project(camera).toArray())
      performance.clearMarks('ifc-camera-frame-ready')
      performance.mark('ifc-camera-frame-ready', { detail: { projectedCenter: box.getCenter(new Vector3()).project(camera).toArray(), corners, position: camera.position.toArray(), target: controlsRef.current?.target.toArray(), aspect: camera instanceof ThreePerspectiveCamera ? camera.aspect : null } })
      pendingFrame.current = null
    }
  })

  useEffect(() => {
    if (handledFocusToken.current === focusToken) return
    handledFocusToken.current = focusToken
    if (selectedBox.isEmpty()) return
    if (geometryMode !== 'rooms') {
      frame(selectedBox)
      return
    }
    frame(selectedBox, 3.5)
  }, [focusToken, frame, geometryMode, selectedBox])

  useEffect(() => {
    if (handledRoomViewToken.current === roomViewToken) return
    handledRoomViewToken.current = roomViewToken
    if (selectedBox.isEmpty()) return

    const center = selectedBox.getCenter(new Vector3())
    const size = selectedBox.getSize(new Vector3())
    const roomHeight = Math.max(size.y, 0.5)
    center.y = Math.min(
      selectedBox.max.y - Math.min(0.15, roomHeight * 0.1),
      selectedBox.min.y + Math.min(WALK_EYE_HEIGHT, roomHeight * 0.55),
    )

    const heading = camera.getWorldDirection(new Vector3())
    heading.y = 0
    if (heading.lengthSq() < 0.0001) heading.set(0, 0, -1)
    else heading.normalize()
    const lookDistance = Math.max(1, Math.min(3, Math.max(size.x, size.z) * 0.35))
    const target = center.clone().addScaledVector(heading, lookDistance)
    camera.position.copy(center)
    camera.up.set(0, 1, 0)
    camera.lookAt(target)
    const controls = controlsRef.current
    if (controls) {
      controls.target.copy(target)
      controls.update()
    }
  }, [camera, controlsRef, roomViewToken, selectedBox])

  return null
}

type CameraSnap = {
  startAzimuth: number
  azimuthDelta: number
  startPolar: number
  endPolar: number
  radius: number
  elapsed: number
}

// Outline costs a second scene pass. Time back-to-back frames while the
// camera moves (orbit, walk, keys or a camera move); when a window of them
// misses the budget, fall back to Shaded once and say so.
function OutlineFrameBudget() {
  const get = useThree(state => state.get)
  const fallBackToShaded = useViewerStore(state => state.fallBackToShaded)
  useEffect(() => {
    const budget = createFrameBudget()
    const last = { position: new Vector3(), quaternion: new Quaternion(), zoom: 0 }
    // The render loop runs on while a frame asks for the next one; a frame
    // woken by an event or a timer follows idle time instead.
    let requested = false
    const stop = addAfterEffect(now => {
      const { camera, internal } = get()
      const moved = !last.position.equals(camera.position) || !last.quaternion.equals(camera.quaternion) || last.zoom !== camera.zoom
      last.position.copy(camera.position)
      last.quaternion.copy(camera.quaternion)
      last.zoom = camera.zoom
      if (budget.frame(now, moved, requested)) fallBackToShaded()
      requested = internal.frames > 0
    })
    const reset = () => budget.reset()
    document.addEventListener('visibilitychange', reset)
    return () => {
      stop()
      document.removeEventListener('visibilitychange', reset)
    }
  }, [fallBackToShaded, get])
  return null
}

function NavigationCube({
  controlsRef,
  postProcessingActive,
  preserveRollRef,
}: {
  controlsRef: RefObject<OrbitControlsImpl | null>
  postProcessingActive: boolean
  preserveRollRef: RefObject<boolean>
}) {
  const { camera, invalidate, size } = useThree()
  const canvas = useThree(state => state.gl.domElement)
  const snap = useRef<CameraSnap | null>(null)
  const spherical = useRef(new Spherical())
  const inspectorOpen = useUiStore(state => state.inspectorOpen)
  const layout = shellLayout(size.width)
  const margin = useMemo(
    () => layout === 'phone' ? viewCubeMargin(0, 44) : viewCubeMargin(inspectorOpen ? 320 : 0),
    [inspectorOpen, layout],
  )
  const scale = layout === 'phone' ? PHONE_CUBE_SCALE : 1
  const hasModels = useViewerStore(state => state.models.length > 0)
  const comparing = useCompareStore(state => state.active)
  const scene = hasModels || comparing
  useEffect(() => {
    const cube = viewCubeRect(size.width, margin, scale)
    canvas.dataset.viewCube = [cube.left, cube.top, cube.right, cube.bottom].join(' ')
    invalidate()
  }, [canvas, invalidate, margin, scale, size.width])

  const startSnap = useCallback((direction: Vector3) => {
    const controls = controlsRef.current
    if (!controls) return
    preserveRollRef.current = false
    camera.up.set(0, 1, 0)

    spherical.current.setFromVector3(new Vector3().subVectors(camera.position, controls.target))
    const { radius, phi: startPolar, theta: startAzimuth } = spherical.current
    const end = cameraSnapAngles(direction, startAzimuth)
    controls.enabled = false
    snap.current = {
      startAzimuth,
      azimuthDelta: shortestAngleDelta(startAzimuth, end.azimuth),
      startPolar,
      endPolar: end.polar,
      radius,
      elapsed: 0,
    }
    invalidate()
  }, [camera, controlsRef, invalidate, preserveRollRef])

  const handleCubeClick = useCallback((event: ThreeEvent<MouseEvent>) => {
    event.stopPropagation()
    const direction = event.object.position.lengthSq() > 0
      ? event.object.position
      : event.face?.normal
    if (direction) startSnap(direction)
    return null
  }, [startSnap])

  useFrame((_, delta) => {
    const animation = snap.current
    const controls = controlsRef.current
    if (!animation || !controls) return

    animation.elapsed = Math.min(animation.elapsed + delta, CAMERA_SNAP_SECONDS)
    if (animation.elapsed < CAMERA_SNAP_SECONDS) invalidate()
    const progress = animation.elapsed / CAMERA_SNAP_SECONDS
    const eased = 1 - Math.pow(1 - progress, 3)
    spherical.current.set(
      animation.radius,
      animation.startPolar + (animation.endPolar - animation.startPolar) * eased,
      animation.startAzimuth + animation.azimuthDelta * eased,
    )
    camera.position.setFromSpherical(spherical.current).add(controls.target)
    camera.lookAt(controls.target)

    if (progress === 1) {
      controls.enabled = true
      controls.update()
      snap.current = null
    }
  })

  // Keep GizmoHelper/GizmoViewcube mounted and toggle visibility so drei's 6
  // internal CanvasTextures are not leaked on every model close/reopen.
  return (
    <GizmoHelper alignment="top-right" margin={margin} renderPriority={postProcessingActive ? 2 : 1}>
      <group scale={scale} visible={scene}>
      <mesh scale={60} raycast={() => {}}>
        <boxGeometry />
        <meshBasicMaterial visible={false} />
        <Edges color={theme.ink} lineWidth={theme.stroke} raycast={() => {}} />
      </mesh>
      <GizmoViewcube
        color={theme.paper}
        font={'22px "Fragment Mono", monospace'}
        hoverColor={theme.rule}
        textColor={theme.ink}
        strokeColor={theme.ink}
        onClick={handleCubeClick}
      />
      </group>
    </GizmoHelper>
  )
}

function ViewportMouseBindings({ controlsRef }: { controlsRef: RefObject<OrbitControlsImpl | null> }) {
  const renderer = useThree((state) => state.gl)
  useEffect(() => {
    const canvas = renderer.domElement
    const setMouseAction = (event: PointerEvent) => {
      const controls = controlsRef.current
      if (!controls) return
      const hasModifier = event.ctrlKey || event.metaKey || event.shiftKey
      if (event.button === 0) {
        controls.mouseButtons.LEFT = event.metaKey && event.shiftKey
          ? MOUSE.ROTATE
          : NO_MOUSE_ACTION
      } else if (event.button === 1) {
        controls.mouseButtons.MIDDLE = hasModifier ? MOUSE.ROTATE : MOUSE.PAN
      } else if (event.button === 2) {
        controls.mouseButtons.RIGHT = hasModifier ? MOUSE.PAN : MOUSE.ROTATE
      }
    }
    canvas.addEventListener('pointerdown', setMouseAction, { capture: true })
    return () => canvas.removeEventListener('pointerdown', setMouseAction, { capture: true })
  }, [controlsRef, renderer])
  return null
}

function isInteractiveKeyboardTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false
  return target.isContentEditable || target.closest('input, textarea, select, button, a') !== null
}

function WalkModeController({
  models,
  clipping,
  clippingPlanes,
  sceneBounds,
  controlsRef,
}: {
  models: readonly FrameModel[]
  clipping: boolean
  clippingPlanes: Plane[]
  sceneBounds: Box3 | null
  controlsRef: RefObject<OrbitControlsImpl | null>
}) {
  const navigationMode: ViewerNavigationMode = useViewerStore((state) => state.tool === 'walk' ? 'walk' : 'orbit')
  const setWalkMode = useCallback((enabled: boolean) => viewerStore.getState().setTool(enabled ? 'walk' : 'select'), [])
  const setWalkPointerLocked = useViewerStore((state) => state.setWalkPointerLocked)
  const { camera, gl: renderer, invalidate } = useThree()
  const modeRef = useRef(navigationMode)
  modeRef.current = navigationMode
  const keys = useRef(new Set<string>())
  const pointerLocked = useRef(false)
  const grounded = useRef(true)
  const yaw = useRef(0)
  const pitch = useRef(0)
  const previousMode = useRef(navigationMode)
  const raycaster = useMemo(() => new Raycaster(), [])
  const scratchDirection = useRef(new Vector3())
  const scratchTarget = useRef(new Vector3())
  const keyboardForward = useRef(new Vector3())
  const keyboardRight = useRef(new Vector3())
  const keyboardTranslation = useRef(new Vector3())
  const collisionData = useMemo(() => {
    const pickers: ViewerRenderMesh[] = []
    const owners = new WeakMap<object, {
      resources: ViewerRenderResources
      doorEntityIndices: ReadonlySet<number>
    }>()
    for (const entry of models) {
      if (!entry.visible) continue
      const resources = entry.model.renderResources
      const doorEntityIndices = new Set<number>()
      for (const item of entry.model.instances) {
        if (!blocksWalkMovement(item.category)) doorEntityIndices.add(item.entityIndex)
      }
      for (const group of resources.groups) {
        pickers.push(group.mesh)
        owners.set(group.mesh, { resources, doorEntityIndices })
      }
    }
    return { pickers, owners }
  }, [models])
  const { pickers } = collisionData
  const canWalkRef = useRef(false)
  canWalkRef.current = pickers.length > 0 && sceneBounds !== null

  const hitIsInsideCrop = useCallback((point: Vector3) => (
    !clipping || clippingPlanes.every((plane) => plane.distanceToPoint(point) >= 0)
  ), [clipping, clippingPlanes])

  const floorElevationsAt = useCallback((x: number, z: number) => {
    if (pickers.length === 0 || sceneBounds === null) return []
    const margin = Math.max(2, WALK_EYE_HEIGHT)
    raycaster.set(
      scratchTarget.current.set(x, sceneBounds.max.y + margin, z),
      scratchDirection.current.set(0, -1, 0),
    )
    raycaster.near = 0
    raycaster.far = Math.max(1, sceneBounds.max.y - sceneBounds.min.y + margin * 2)
    const elevations: number[] = []
    for (const hit of raycaster.intersectObjects(pickers, false)) {
      if (hitIsInsideCrop(hit.point)) elevations.push(hit.point.y)
    }
    return elevations
  }, [hitIsInsideCrop, pickers, raycaster, sceneBounds])

  const findInitialLanding = useCallback(() => {
    if (sceneBounds === null) return null
    const footElevation = camera.position.y - WALK_EYE_HEIGHT
    const center = sceneBounds.getCenter(new Vector3())
    const controlsTarget = controlsRef.current?.target
    const bases = [
      { x: camera.position.x, z: camera.position.z },
      ...(controlsTarget === undefined ? [] : [{ x: controlsTarget.x, z: controlsTarget.z }]),
      { x: center.x, z: center.z },
    ]
    const rings = [
      [[0, 0]],
      [[0.75, 0], [-0.75, 0], [0, 0.75], [0, -0.75]],
      [[1.5, 0], [-1.5, 0], [0, 1.5], [0, -1.5], [1.06, 1.06], [1.06, -1.06], [-1.06, 1.06], [-1.06, -1.06]],
    ] as const
    for (const base of bases) {
      for (const ring of rings) {
        let landing: { x: number; y: number; z: number; distance: number } | null = null
        for (const [offsetX, offsetZ] of ring) {
          const x = base.x + offsetX
          const z = base.z + offsetZ
          const y = closestLandingElevation(floorElevationsAt(x, z), footElevation)
          if (y === null) continue
          const distance = Math.hypot(x - camera.position.x, y - footElevation, z - camera.position.z)
          if (landing === null || distance < landing.distance) landing = { x, y, z, distance }
        }
        if (landing !== null) return landing
      }
    }
    return null
  }, [camera, controlsRef, floorElevationsAt, sceneBounds])

  const headingClearancesAt = useCallback((x: number, floor: number, z: number) => {
    if (sceneBounds === null) return []
    const maxClearance = Math.max(
      4,
      Math.hypot(
        sceneBounds.max.x - sceneBounds.min.x,
        sceneBounds.max.z - sceneBounds.min.z,
      ),
    )
    return Array.from({ length: 16 }, (_, index) => {
      const heading = yaw.current + index * Math.PI / 8
      const origin = scratchTarget.current.set(x, floor + WALK_EYE_HEIGHT * 0.56, z)
      const direction = scratchDirection.current.set(-Math.sin(heading), 0, -Math.cos(heading))
      raycaster.set(
        origin,
        direction,
      )
      raycaster.near = 0.05
      raycaster.far = maxClearance
      let clearance = maxClearance
      if (clipping) {
        for (const plane of clippingPlanes) {
          const denominator = plane.normal.dot(direction)
          if (denominator >= -1e-6) continue
          clearance = Math.min(clearance, Math.max(0, plane.distanceToPoint(origin) / -denominator))
        }
      }
      for (const hit of raycaster.intersectObjects(pickers, false)) {
        if (hit.distance >= clearance) break
        if (!hitIsInsideCrop(hit.point)) continue
        const owner = collisionData.owners.get(hit.object)
        const entityIndex = owner?.resources.entityIndexForIntersection(hit)
        if (owner !== undefined && entityIndex !== undefined && owner.doorEntityIndices.has(entityIndex)) continue
        clearance = hit.distance
        break
      }
      return { heading, clearance }
    })
  }, [clipping, clippingPlanes, collisionData, hitIsInsideCrop, pickers, raycaster, sceneBounds])

  useEffect(() => subscribeMiniMapJump((request) => {
    if (!canWalkRef.current) return
    const rings = [
      [[0, 0]],
      [[0.5, 0], [-0.5, 0], [0, 0.5], [0, -0.5]],
      [[1, 0], [-1, 0], [0, 1], [0, -1], [0.7, 0.7], [0.7, -0.7], [-0.7, 0.7], [-0.7, -0.7]],
    ] as const
    for (const ring of rings) {
      for (const [offsetX, offsetZ] of ring) {
        const x = request.x + offsetX
        const z = request.z + offsetZ
        const floor = closestLandingElevation(floorElevationsAt(x, z), request.floorElevation)
        if (floor === null || Math.abs(floor - request.floorElevation) > 1) continue
        const clearances = headingClearancesAt(x, floor, z)
        if (!clearances.some((sample) => sample.clearance >= WALK_WALL_CLEARANCE * 2)) continue
        const heading = clearestWalkHeading(clearances, yaw.current)
        camera.position.set(x, floor + WALK_EYE_HEIGHT, z)
        camera.rotation.set(0, heading, 0, 'YXZ')
        yaw.current = heading
        pitch.current = 0
        grounded.current = true
        camera.updateMatrixWorld()
        camera.getWorldDirection(scratchDirection.current)
        publishMiniMapCameraPose({
          x,
          z,
          directionX: scratchDirection.current.x,
          directionZ: scratchDirection.current.z,
          floorElevation: floor,
        })
        modeRef.current = 'walk'
        setWalkMode(true)
        try {
          const pointerLock = renderer.domElement.requestPointerLock()
          if (pointerLock !== undefined) void pointerLock.catch(() => {})
        } catch {
          // The walk overlay prompts for a viewport click if pointer lock is unavailable.
        }
        invalidate()
        return
      }
    }
  }), [camera, floorElevationsAt, headingClearancesAt, invalidate, renderer, setWalkMode])

  const wallBlocks = useCallback((x: number, z: number) => {
    const distance = Math.hypot(x, z)
    if (distance === 0) return false
    const footElevation = camera.position.y - WALK_EYE_HEIGHT
    raycaster.set(
      scratchTarget.current.set(camera.position.x, footElevation + WALK_EYE_HEIGHT * 0.56, camera.position.z),
      scratchDirection.current.set(x / distance, 0, z / distance),
    )
    raycaster.near = 0
    raycaster.far = distance + WALK_WALL_CLEARANCE
    return raycaster.intersectObjects(pickers, false).some((hit) => {
      if (!hitIsInsideCrop(hit.point)) return false
      const owner = collisionData.owners.get(hit.object)
      if (owner === undefined) return true
      const entityIndex = owner.resources.entityIndexForIntersection(hit)
      return entityIndex === undefined || !owner.doorEntityIndices.has(entityIndex)
    })
  }, [camera, collisionData, hitIsInsideCrop, pickers, raycaster])

  const moveHorizontally = useCallback((x: number, z: number) => {
    if (wallBlocks(x, z)) return
    const nextX = camera.position.x + x
    const nextZ = camera.position.z + z
    if (grounded.current) {
      const footElevation = camera.position.y - WALK_EYE_HEIGHT
      const floor = supportedFloorElevation(
        floorElevationsAt(nextX, nextZ),
        footElevation,
      )
      if (floor === null) return
      camera.position.y = floor + WALK_EYE_HEIGHT
    }
    camera.position.x = nextX
    camera.position.z = nextZ
  }, [camera, floorElevationsAt, wallBlocks])

  const settleToFloor = useCallback(() => {
    const floor = supportedFloorElevation(
      floorElevationsAt(camera.position.x, camera.position.z),
      camera.position.y - WALK_EYE_HEIGHT,
    )
    if (floor === null) return false
    camera.position.y = floor + WALK_EYE_HEIGHT
    grounded.current = true
    return true
  }, [camera, floorElevationsAt])

  useEffect(() => {
    const canvas = renderer.domElement
    const requestPointerLock = () => {
      try {
        const request = canvas.requestPointerLock()
        if (request !== undefined) void request.catch(() => {})
      } catch {
        // The paused overlay keeps walk mode usable when a browser blocks pointer lock.
      }
    }
    const updatePointerLock = () => {
      const locked = document.pointerLockElement === canvas
      pointerLocked.current = locked
      setWalkPointerLocked(locked)
      if (!locked) keys.current.clear()
      invalidate()
    }
    const capturePointer = () => {
      if (modeRef.current !== 'walk' || document.pointerLockElement === canvas) return
      requestPointerLock()
    }
    const handleMouseMove = (event: MouseEvent) => {
      if (modeRef.current !== 'walk' || !pointerLocked.current) return
      yaw.current -= event.movementX * WALK_MOUSE_SENSITIVITY
      pitch.current = clampWalkPitch(pitch.current - event.movementY * WALK_MOUSE_SENSITIVITY)
      camera.rotation.set(pitch.current, yaw.current, 0, 'YXZ')
      invalidate()
    }
    // Space enters Walk through the key dispatcher (use-keys), which asks here for pointer lock.
    walkLock.request = requestPointerLock
    const handleKeyDown = (event: KeyboardEvent) => {
      if (isInteractiveKeyboardTarget(event.target) || modalDialogOpen()) return
      if (!NAVIGATION_KEY_CODES.has(event.code) || !canWalkRef.current) return
      event.preventDefault()
      keys.current.add(event.code)
      invalidate()
    }
    const handleKeyUp = (event: KeyboardEvent) => {
      if (!NAVIGATION_KEY_CODES.has(event.code)) return
      keys.current.delete(event.code)
      invalidate()
    }
    const clearKeys = () => keys.current.clear()

    canvas.addEventListener('click', capturePointer)
    document.addEventListener('pointerlockchange', updatePointerLock)
    document.addEventListener('mousemove', handleMouseMove)
    window.addEventListener('keydown', handleKeyDown)
    window.addEventListener('keyup', handleKeyUp)
    window.addEventListener('blur', clearKeys)
    updatePointerLock()
    return () => {
      if (walkLock.request === requestPointerLock) walkLock.request = null
      canvas.removeEventListener('click', capturePointer)
      document.removeEventListener('pointerlockchange', updatePointerLock)
      document.removeEventListener('mousemove', handleMouseMove)
      window.removeEventListener('keydown', handleKeyDown)
      window.removeEventListener('keyup', handleKeyUp)
      window.removeEventListener('blur', clearKeys)
    }
  }, [camera, invalidate, renderer, setWalkMode, setWalkPointerLocked])

  useEffect(() => {
    const entering = navigationMode === 'walk' && previousMode.current !== 'walk'
    const leaving = navigationMode === 'orbit' && previousMode.current !== 'orbit'
    previousMode.current = navigationMode
    const controls = controlsRef.current
    if (entering) {
      if (controls) controls.enabled = false
      const rotation = new Euler().setFromQuaternion(camera.quaternion, 'YXZ')
      yaw.current = rotation.y
      pitch.current = clampWalkPitch(rotation.x)
      camera.rotation.set(pitch.current, yaw.current, 0, 'YXZ')
      const landing = findInitialLanding()
      if (landing === null) {
        setWalkMode(false)
        return
      }
      camera.position.set(landing.x, landing.y + WALK_EYE_HEIGHT, landing.z)
      grounded.current = true
      invalidate()
      return
    }
    if (!leaving) return
    keys.current.clear()
    grounded.current = true
    if (document.pointerLockElement === renderer.domElement) document.exitPointerLock()
    if (controls) {
      camera.getWorldDirection(scratchDirection.current)
      controls.target.copy(camera.position).addScaledVector(scratchDirection.current, 5)
      controls.enabled = true
      controls.update()
    }
    invalidate()
  }, [camera, controlsRef, findInitialLanding, invalidate, navigationMode, renderer, setWalkMode])

  useFrame((_, frameDelta) => {
    const input = walkInput(keys.current)
    const movingHorizontally = input.forward !== 0 || input.right !== 0
    const movingVertically = input.vertical !== 0
    const moving = movingHorizontally || movingVertically
    if (navigationMode === 'orbit') {
      const controls = controlsRef.current
      if (!controls || !moving) return
      camera.getWorldDirection(keyboardForward.current)
      keyboardForward.current.y = 0
      if (keyboardForward.current.lengthSq() < 1e-8) keyboardForward.current.set(0, 0, -1)
      else keyboardForward.current.normalize()
      keyboardRight.current.crossVectors(keyboardForward.current, camera.up).normalize()
      const maxSpeed = sceneBounds
        ? Math.max(MAX_ORBIT_KEY_SPEED, sceneBounds.getSize(new Vector3()).length() * 0.15)
        : MAX_ORBIT_KEY_SPEED
      const speed = Math.min(
        maxSpeed,
        Math.max(WALK_SPEED, camera.position.distanceTo(controls.target) * 0.75),
      )
      const distance = speed * Math.min(frameDelta, 0.05)
      keyboardTranslation.current.set(0, input.vertical * distance, 0)
        .addScaledVector(keyboardForward.current, input.forward * distance)
        .addScaledVector(keyboardRight.current, input.right * distance)
      camera.position.add(keyboardTranslation.current)
      controls.target.add(keyboardTranslation.current)
      controls.update()
      invalidate()
      return
    }
    if (!pointerLocked.current || sceneBounds === null) return
    if (!moving) {
      if (!grounded.current && settleToFloor()) camera.updateMatrixWorld()
      return
    }
    const direction = walkDirection(yaw.current, input)
    const delta = Math.min(frameDelta, 0.05)
    if (movingHorizontally) {
      const distance = WALK_SPEED * delta
      moveHorizontally(direction.x * distance, direction.z * distance)
    }
    if (movingVertically) {
      camera.position.y = Math.max(
        sceneBounds.min.y + WALK_EYE_HEIGHT,
        camera.position.y + input.vertical * WALK_VERTICAL_SPEED * delta,
      )
      grounded.current = false
    } else if (!grounded.current) {
      settleToFloor()
    }
    camera.updateMatrixWorld()
    invalidate()
  })

  return null
}

function MiniMapPosePublisher({
  navigationMode,
  controlsRef,
}: {
  navigationMode: ViewerNavigationMode
  controlsRef: RefObject<OrbitControlsImpl | null>
}) {
  const camera = useThree((state) => state.camera)
  const direction = useRef(new Vector3())
  useFrame(() => {
    const floorElevation = navigationMode === 'walk'
      ? camera.position.y - WALK_EYE_HEIGHT
      : controlsRef.current?.target.y ?? camera.position.y - WALK_EYE_HEIGHT
    camera.getWorldDirection(direction.current)
    publishMiniMapCameraPose({
      x: camera.position.x,
      z: camera.position.z,
      directionX: direction.current.x,
      directionZ: direction.current.z,
      floorElevation,
    })
  })
  return null
}

function IssueSnapshotCapture({ models, controlsRef }: { models: readonly FrameModel[]; controlsRef: RefObject<OrbitControlsImpl | null> }) {
  const { gl, scene, get } = useThree()
  useEffect(() => {
    // MSAA is cheap for small scenes; avoid multiplying large-model readbacks.
    const samples = models.reduce((sum, entry) => sum + entry.model.stats.triangleCount, 0) < 50_000 ? 4 : 0
    const snapshotCapture = createIssueSnapshotCapture(gl, scene, 512, samples)
    const unregister = registerReviewScene({
      pose: () => cameraPose(get().camera),
      distance: () => controlsRef.current?.getDistance() ?? 1,
      snapshot: () => snapshotCapture.captureCameraSnapshot(get().camera),
    })
    const capture = snapshotCapture.capture
    const captures = new Map<LoadedIfc, NonNullable<LoadedIfc['captureIssueSnapshot']>>()
    for (const entry of models) {
      const captureVisible = (box: Box3, id: string) => {
        const state = viewerStore.getState()
        const current = state.models.find(item => item.id === entry.id)
        if (!current?.visible) return Promise.resolve(undefined)
        const items = instancesForExpressID(entry.model, Number(id))
        const view = { ...current, geometryMode: state.geometryMode, showOpenings: state.showOpenings }
        const eligible = items.filter(item => instanceIsVisible(item, view))
        if (!eligible.length) return Promise.resolve(undefined)
        // Omit unavailable/filtered shapes rather than attaching a blank or misleading image.
        if (clipShown(state) && !eligible.some(item => instanceIntersectsClippingPlanes(item, activePlanes(state.cropBounds, state.customClippingPlanes)))) return Promise.resolve(undefined)
        if (state.explodeGap > 0) return Promise.resolve(undefined)
        return capture(box)
      }
      captures.set(entry.model, captureVisible)
      entry.model.captureIssueSnapshot = captureVisible
    }
    return () => { unregister(); snapshotCapture.dispose(); for (const [model, captureVisible] of captures) if (model.captureIssueSnapshot === captureVisible) delete model.captureIssueSnapshot }
  }, [controlsRef, get, gl, models, scene])
  return null
}

function ClashOverlay({ focus, live }: { focus: ReturnType<typeof useClashStore.getState>['focus']; live: boolean }) {
  const pairSelected = useViewerStore(s => !!focus && [focus.entry.finding.a, focus.entry.finding.b].some((element, side) =>
    !!s.models.find(item => item.id === focus.entry.models[side])?.selected.has(Number(element.express_id))))
  const edges = useMemo(() => {
    if (!focus) return []
    const { min, max } = focus.box
    const corners = Array.from({ length: 8 }, (_, i) => new Vector3(i & 1 ? max.x : min.x, i & 2 ? max.y : min.y, i & 4 ? max.z : min.z))
    return corners.flatMap((point, i) => [1, 2, 4].flatMap(bit => i & bit ? [] : [point, corners[i | bit]]))
  }, [focus])
  if (!focus) return null
  const { box, witness } = focus
  // Hard findings give an overlap box. Mark its longest span through the contact point.
  const span = box.getSize(new Vector3())
  const axis = span.x >= span.y && span.x >= span.z ? 'x' : span.y >= span.z ? 'y' : 'z'
  const start = box.getCenter(new Vector3()), end = start.clone()
  start[axis] = box.min[axis]
  end[axis] = box.max[axis]
  // Only the overlap of a live hard clash is filled; a clearance has none, and a resolved pair is quiet.
  // A pending re-check keeps the box (the focus's place) but drops the fill and the ink span, which mark the old contact.
  // A selected member keeps its yellow pure: the fill (drawn over everything) waits until it is deselected.
  const fill = live && !witness && focus.entry.status !== 'resolved' && !pairSelected
  const size = box.getSize(new Vector3()), center = box.getCenter(new Vector3())
  return <group name="clash-overlay">
    {fill && <mesh name="clash-overlap-fill" position={center} renderOrder={100} raycast={() => {}}>
      <boxGeometry args={[Math.max(size.x, 0.005), Math.max(size.y, 0.005), Math.max(size.z, 0.005)]} />
      <meshBasicMaterial color={theme.fail} transparent opacity={0.3} depthTest={false} depthWrite={false} toneMapped={false} />
    </mesh>}
    <Line name="clash-bounds" points={edges} segments dashed dashSize={0.08} gapSize={0.04} color={theme.ink} lineWidth={theme.clashBoundsWidth} renderOrder={101} depthTest={false} depthWrite={false} />
    {live && <Line name={witness ? "clash-witness" : "clash-overlap"} points={witness ?? [start, end]} color={theme.ink} lineWidth={theme.clashWitnessWidth} renderOrder={102} depthTest={false} depthWrite={false} />}
  </group>
}

/** Numbered markers at each shown row's contact point, for the active test only. */
function ClashMarkers({ crop }: { crop: CropBounds | null }) {
  const active = useClashStore(s => s.active)
  const shown = useClashStore(s => s.shown)
  const statuses = useClashStore(s => s.statuses[s.testId])
  const focused = useClashStore(s => s.focus?.entry.key)
  const stale = useClashStore(s => s.stale)
  // Markers belong to a current run only (they colour the scene too).
  const live = useClashStore(s => s.live)
  const offset = useViewerStore(s => s.workspaceOffset) ?? NO_OFFSET
  const size = useThree(s => s.size)
  const buttons = useRef(new Map<string, HTMLButtonElement>())
  const markers = useMemo(() => !active || !live || !statuses ? [] : shown.flatMap(key => {
    const entry = statuses.entries.get(key)
    if (!entry) return []
    const position = clashPoint(entry.finding.contact_point, offset)
    return !crop || cropContainsPoint(crop, position) ? [{ key, entry, position }] : []
  }), [active, live, crop, statuses, shown, offset])
  const invalidate = useThree(s => s.invalidate)
  useEffect(() => invalidate(), [markers, invalidate])
  // Markers that would overlap stack downward by their full height plus a gap for the
  // focus outline and shadow, so no marker covers another's hit area.
  useFrame(({ camera }) => {
    const placed: { x: number; y: number; w: number; h: number }[] = [], p = new Vector3()
    for (const { key, position } of markers) {
      const button = buttons.current.get(key)
      if (!button) continue
      button.style.translate = ''
      p.copy(position).project(camera)
      // Outside the clip range: behind a perspective camera (z > 1) or an orthographic one (z < -1).
      if (p.z > 1 || p.z < -1) continue
      const w = button.offsetWidth + 6, h = button.offsetHeight + 6
      const x = (p.x + 1) * size.width / 2, y0 = (1 - p.y) * size.height / 2
      let y = y0
      while (placed.some(other => Math.abs(other.x - x) < (other.w + w) / 2 && Math.abs(other.y - y) < (other.h + h) / 2)) y += h
      placed.push({ x, y, w, h })
      if (y !== y0) button.style.translate = '0 ' + (y - y0) + 'px'
    }
  })
  if (!markers.length) return null
  return <group name="clash-markers">{markers.map(({ key, entry, position }) => {
    const label = markerLabel(entry.marker)
    // Only the button takes clicks: a stacked marker's wrapper stays at the contact point and must not cover its neighbour.
    return <Html key={key} position={position} center zIndexRange={[25, 21]} pointerEvents="none" style={{ pointerEvents: 'none' }}>
      <button type="button" className="clash-marker" data-status={entry.status} disabled={stale} aria-current={focused === key || undefined}
        ref={button => { if (button) buttons.current.set(key, button); else buttons.current.delete(key) }}
        aria-label={'Clash marker ' + label + ', ' + STATUS_LABEL[entry.status]} onClick={() => useClashStore.getState().select(entry)}>{label}</button>
    </Html>
  })}</group>
}

function Viewer({
  materialColors,
}: {
  materialColors: ReadonlyMap<string, string>
}) {
  const selectRenderModels = useMemo(createRenderModelsSelector, [])
  const workspaceModels = useViewerStore(selectRenderModels)
  // The focus holds the view (crop, ghost, overrides) through an edit's re-check (spec 3.8);
  // only the result's own marks (outlines, overlap fill, markers) wait for a live run.
  const focus = useClashStore(s => s.focus)
  const clashLive = useClashStore(s => s.live)
  const section = useClashStore(s => s.section)
  // Ghost others under a focused clash keeps only the pair solid (spec 3.8).
  const isolateClash = useViewerStore(s => !!focus && s.ghost)
  const clashParticipants = useClashStore(s => s.participants)
  // Removed products reach the scene through CompareGhostOverlay instead.
  const exploded = useViewerStore(s => s.explodeGap > 0)
  // Every scene effect of a comparison belongs to the Changes lens: with it off, the scene is as without one.
  const changesLens = useViewerStore(s => s.lens === 'changes')
  const beforeModel = useCompareStore(s => changesLens ? outlinedBeforeModel(s, workspaceModels, exploded) : undefined)
  // Review geometry in its engineering position, including previously hidden participants.
  // Derive a temporary view so leaving the clash restores the user's filters and selection.
  const models = useMemo(() => {
    if (!focus) return beforeModel ? workspaceModels.filter(entry => entry.id !== beforeModel) : workspaceModels
    return workspaceModels.map(entry => ({
      // The selection stays: Edit A's yellow shows over the clash lens.
      ...entry, visible: entry.visible || focus.colors.has(entry.id),
      hidden: NO_IDS, isolated: null, selectedLevels: NO_IDS,
    }))
  }, [workspaceModels, focus, beforeModel])
  const activeModelId = useViewerStore((state) => state.activeModelId)
  const model = useViewerStore((state) => state.model)
  const hidden = useViewerStore((state) => state.hidden)
  const isolated = useViewerStore((state) => state.isolated)
  const workspaceClipping = useViewerStore(clipShown)
  const workspaceCrop = useViewerStore((state) => state.cropBounds)
  const clipping = focus ? section : workspaceClipping
  const cropBounds = focus ? (section ? focus.crop : null) : workspaceCrop
  const fitToken = useViewerStore((state) => state.fitToken)
  const focusToken = useViewerStore((state) => state.focusToken)
  const roomViewToken = useViewerStore((state) => state.roomViewToken)
  const selectedGridAxes = useViewerStore((state) => state.selectedGridAxes)
  const selectedLevels = useViewerStore((state) => state.selectedLevels)
  const showGridAxes = useViewerStore((state) => state.showGridAxes)
  const showLevelDatums = useViewerStore((state) => state.showLevelDatums)
  const explodeGap = useViewerStore((state) => state.explodeGap)
  const lens = useViewerStore((state) => state.lens)
  const workspaceDisplayMode = useViewerStore((state) => state.displayMode)
  const displayMode = focus ? 'shaded' : workspaceDisplayMode
  const outlineBudgetArmed = useViewerStore((state) => state.outlineBudgetArmed)
  const paletteSeed = useViewerStore((state) => state.paletteSeed)
  const tool = useViewerStore((state) => state.tool)
  const navigationMode: ViewerNavigationMode = tool === 'walk' ? 'walk' : 'orbit'
  const measureKind = useViewerStore((state) => state.measureKind)
  const measuring = tool === 'measure'
  const workspaceGeometryMode = useViewerStore((state) => state.geometryMode)
  const geometryMode = focus ? 'building' : workspaceGeometryMode
  const showOpenings = useViewerStore((state) => state.showOpenings)
  const select = useViewerStore((state) => state.select)
  const selectMany = useViewerStore((state) => state.selectMany)
  const selectAndFocus = useViewerStore((state) => state.selectAndFocus)
  const setCropBounds = useViewerStore((state) => state.setCropBounds)
  const toggleGridAxis = useViewerStore((state) => state.toggleGridAxis)
  const toggleLevel = useViewerStore((state) => state.toggleLevel)
  const clearDatumSelection = useViewerStore((state) => state.clearDatumSelection)
  const [selectedCropFace, setSelectedCropFace] = useState<CropFace | null>(null)
  const controlsRef = useRef<OrbitControlsImpl>(null)
  const overlayInteraction = useRef(false)
  type OffsetCacheValue = {
    model: LoadedIfc
    sceneVersion?: number
    gap: number
    levels: ReadonlyMap<number, number>
    instances: ReadonlyMap<number, number>
  }
  const offsetsCache = useRef(new Map<string, OffsetCacheValue>())
  const offsetMapsRef = useRef<{
    levels: ReadonlyMap<string, ReadonlyMap<number, number>>
    instances: ReadonlyMap<string, ReadonlyMap<number, number>>
  }>({ levels: new Map(), instances: new Map() })
  const offsetMaps = useMemo(() => {
    const previousCache = offsetsCache.current
    const nextCache = new Map<string, OffsetCacheValue>()
    const levels = new Map<string, ReadonlyMap<number, number>>()
    const instances = new Map<string, ReadonlyMap<number, number>>()
    for (const entry of models) {
      const cached = previousCache.get(entry.id)
      const gap = explodeGap
      if (cached?.model === entry.model && cached.sceneVersion === entry.sceneVersion && cached.gap === gap) {
        levels.set(entry.id, cached.levels)
        instances.set(entry.id, cached.instances)
        nextCache.set(entry.id, cached)
        continue
      }
      const levelOffsets = gap > 0
        ? levelVerticalOffsets(entry.model.levels, gap)
        : new Map<number, number>()
      const verticalOffsets = productVerticalOffsets(entry.model, levelOffsets)
      const value = { model: entry.model, sceneVersion: entry.sceneVersion, gap, levels: levelOffsets, instances: verticalOffsets }
      levels.set(entry.id, levelOffsets)
      instances.set(entry.id, verticalOffsets)
      nextCache.set(entry.id, value)
    }
    offsetsCache.current = nextCache
    const unchanged = previousCache.size === nextCache.size
      && [...nextCache].every(([id, value]) => previousCache.get(id) === value)
    if (unchanged) return offsetMapsRef.current
    offsetMapsRef.current = { levels, instances }
    return offsetMapsRef.current
  }, [explodeGap, models])
  const levelOffsetsByModel = offsetMaps.levels
  const offsetsByModel = offsetMaps.instances
  const frameModelsRef = useRef<readonly FrameModel[]>([])
  const nextFrameModels = models.map(({ id, model: loaded, visible, sceneVersion, sceneUnavailable }) => ({ id, model: loaded, visible, sceneVersion, sceneUnavailable }))
  const frameModels = frameModelsRef.current.length === nextFrameModels.length
    && nextFrameModels.every((entry, index) => {
      const previous = frameModelsRef.current[index]
      return previous?.id === entry.id && previous.model === entry.model && previous.visible === entry.visible && previous.sceneVersion === entry.sceneVersion && previous.sceneUnavailable === entry.sceneUnavailable
    })
    ? frameModelsRef.current
    : nextFrameModels
  frameModelsRef.current = frameModels
  const sceneBounds = useMemo(() => {
    const box = new Box3()
    for (const entry of frameModels) {
      if (!entry.visible) continue
      const offsets = offsetsByModel.get(entry.id) ?? new Map<number, number>()
      box.union(modelBoundsBoxWithOffsets(entry.model, offsets))
    }
    return box.isEmpty() ? null : box
  }, [frameModels, offsetsByModel])
  const shadowKeyRef = useRef<readonly unknown[]>([])
  const nextShadowKey: unknown[] = models.flatMap((entry) => [
    geometryMode,
    entry.id,
    entry.sceneVersion,
    entry.visible,
    entry.hidden,
    entry.isolated,
  ])
  const customPlanes = useViewerStore(state => state.customClippingPlanes)
  nextShadowKey.push(customPlanes)
  const shadowKey = shadowKeyRef.current.length === nextShadowKey.length
    && nextShadowKey.every((value, index) => shadowKeyRef.current[index] === value)
    ? shadowKeyRef.current
    : nextShadowKey
  shadowKeyRef.current = shadowKey
  const levelOffsets = useMemo(
    () => activeModelId == null
      ? new Map<number, number>()
      : levelOffsetsByModel.get(activeModelId) ?? new Map<number, number>(),
    [activeModelId, levelOffsetsByModel],
  )
  const verticalOffsets = useMemo(
    () => activeModelId == null
      ? new Map<number, number>()
      : offsetsByModel.get(activeModelId) ?? new Map<number, number>(),
    [activeModelId, offsetsByModel],
  )
  const clippingPlanes = useMemo(() => activePlanes(cropBounds, customPlanes), [cropBounds, customPlanes])
  const visibleResources = useMemo(
    () => models.filter((entry) => entry.visible).map((entry) => entry.model.renderResources),
    [models],
  )
  const effectModelGroups = useMemo(
    () => visibleResources.map((resources) => resources.group),
    [visibleResources],
  )
  const effectClippingPlanes = useMemo(
    () => clipping ? clippingPlanes : [],
    [clipping, clippingPlanes],
  )
  const comparing = useCompareStore(s => s.active && s.phase === 'ready') && !focus && lens === 'changes'
  const idsResult = useIdsStore(s => lens === 'ids' ? lensResult(s) : undefined)
  const idsLens = !!idsResult
  const issueLens = lens === 'geometry'
  // Room mode owns its selection outline. The global edge pass would outline
  // every visible space and obscure which IFCSPACE is actually selected.
  const pickerModelsRef = useRef<readonly ViewerModel[]>([])
  const pickerModels = pickerModelsRef.current.length === models.length
    && models.every((entry, index) => {
      const prev = pickerModelsRef.current[index]
      return prev !== undefined
        && prev.id === entry.id
        && prev.model === entry.model
        && prev.visible === entry.visible
        && prev.sceneVersion === entry.sceneVersion
        && prev.sceneUnavailable === entry.sceneUnavailable
        && prev.hidden === entry.hidden
        && prev.isolated === entry.isolated
    })
    ? pickerModelsRef.current
    : models
  pickerModelsRef.current = pickerModels

  const postProcessing = comparing || (geometryMode === 'building' && displayModeUsesEffects(displayMode))
  const postProcessingActive = postProcessing && effectModelGroups.length > 0
  const anyStreaming = models.some(entry => entry.visible && entry.model.streaming)
  const anyShadows = !anyStreaming && visibleResources.some(resources => resources.shadowsEnabled)
  const dirLightRef = useRef<DirectionalLight>(null)
  useEffect(() => {
    if (!anyShadows) dirLightRef.current?.shadow.dispose()
  }, [anyShadows])
  const showGroundGrid = useMemo(() => {
    if (!sceneBounds || sceneBounds.isEmpty()) return true
    const size = sceneBounds.getSize(new Vector3())
    return Math.hypot(size.x, size.z) <= 2_000
  }, [sceneBounds])
  const groundElevation = useMemo(() => {
    const elevations = frameModels
      .filter((entry) => entry.visible)
      .map((entry) => entry.model.bounds.minElevation)
    return elevations.length === 0 ? 0 : Math.min(...elevations)
  }, [frameModels])
  // Lenses and ghosts change which geometry writes depth, so they re-probe the tags too.
  const ghost = useViewerStore(s => s.ghost)
  const compareHighlight = useCompareStore(s => s.highlight)
  const labelOcclusionKey = useMemo(() => ({
    clipping,
    cropBounds,
    pickerModels,
    selectedGridAxes,
    selectedLevels,
    verticalOffsets,
    lens: [comparing, compareHighlight, idsResult, issueLens, focus, isolateClash, clashParticipants],
    ghost,
  }), [clashParticipants, clipping, compareHighlight, comparing, cropBounds, focus, ghost, idsResult, isolateClash, issueLens, pickerModels, selectedGridAxes, selectedLevels, verticalOffsets])
  const importing = useImportPreview(state => !!state.request)
  const clearCropFace = useCallback(() => setSelectedCropFace(null), [])
  const clearViewportDatumSelection = useCallback(() => {
    clearCropFace()
    clearDatumSelection()
  }, [clearCropFace, clearDatumSelection])
  // Leaving the Section tool keeps the cut and hides its handles.
  useEffect(() => {
    if (!clipping || tool !== 'section') clearCropFace()
  }, [clearCropFace, clipping, models, tool])
  const projection = useViewerStore(state => state.cameraProjection)
  const preserveRollRef = useRef(false)
  const lockCameraUp = useCallback(() => {
    const controls = controlsRef.current
    if (!controls || preserveRollRef.current || Math.abs(controls.object.getWorldDirection(new Vector3()).y) > 0.999) return
    controls.object.up.set(0, 1, 0)
    controls.object.lookAt(controls.target)
  }, [])

  return (
    <Canvas flat
      resize={{ scroll: false }}
      frameloop="demand"
      dpr={[1, 2]}
      shadows
      style={{ cursor: measuring ? 'none' : undefined }}
      gl={{ antialias: true, localClippingEnabled: true, powerPreference: 'high-performance' }}
      // The first fit can run on this built-in camera before the one below takes
      // over; start it at the same pose so the fit keeps the corner view.
      camera={{ position: [10, 8, 10], fov: 42 }}
    >
      <ClashOverlay focus={focus} live={clashLive} />
      {focus && section && <SectionBoxEdges bounds={focus.crop} />}
      <ClashMarkers crop={clipping ? cropBounds : null} />
      <IssueSnapshotCapture models={frameModels} controlsRef={controlsRef} />
      <ByogOverlay overlayInteraction={overlayInteraction} />
      <CompareGhostOverlay planes={effectClippingPlanes} />
      <color attach="background" args={[theme.canvas]} />
      {projection === 'orthographic'
        ? <OrthographicCamera makeDefault position={[10, 8, 10]} up={[0, 1, 0]} />
        : <PerspectiveCamera makeDefault position={[10, 8, 10]} up={[0, 1, 0]} fov={42} />}
      <hemisphereLight args={[theme.paper, theme.groundLight, 1.6]} />
      <directionalLight
        ref={dirLightRef}
        position={[8, 16, 10]}
        intensity={2.2}
        castShadow={anyShadows}
        shadow-mapSize={[2048, 2048]}
        shadow-bias={-0.00015}
        shadow-normalBias={0.035}
      />
      {outlineBudgetArmed && !anyStreaming && displayMode === 'outline' && postProcessingActive && !comparing && <OutlineFrameBudget />}
      {postProcessingActive && <DisplayEffects
        edgeOpacity={comparing ? theme.compare.edgeOpacity : theme.edgeOpacity}
        modelGroups={effectModelGroups}
        clippingPlanes={effectClippingPlanes}
      />}
      {anyShadows && <OnDemandShadows
        workspaceKey={shadowKey}
        model={model}
        hidden={hidden}
        isolated={isolated}
        clipping={clipping}
        cropBounds={cropBounds}
        verticalOffsets={verticalOffsets}
      />}
      <Bounds margin={1.25} maxDuration={0.45}>
        {models.map((entry) => entry.visible && <Model
          key={entry.id}
          modelId={entry.id}
          clashColors={focus && (focus.colors.get(entry.id) ?? NO_COLORS)}
          clashParticipants={focus && clashParticipants?.get(entry.id)}
          clashResolved={focus?.entry.status === 'resolved'}
          clashLive={clashLive}
          isolateClash={isolateClash}
          model={entry.model}
          selected={entry.selected}
          hidden={entry.hidden}
          isolated={entry.isolated}
          clipping={clipping}
          cropBounds={cropBounds}
          verticalOffsets={offsetsByModel.get(entry.id) ?? NO_OFFSETS}
          levelOffsets={levelOffsetsByModel.get(entry.id) ?? NO_OFFSETS}
          lens={focus ? 'clash' : lens}
          displayMode={displayMode}
          materialColors={materialColors}
          paletteSeed={paletteSeed}
          geometryMode={geometryMode}
          showOpenings={showOpenings}
        />)}
        {!importing && navigationMode === 'orbit' && <WorkspacePicker
          models={models}
          pickerModels={pickerModels}
          geometryMode={geometryMode}
          showOpenings={showOpenings}
          verticalOffsets={offsetsByModel}
          levelOffsets={levelOffsetsByModel}
          clipping={clipping && clippingPlanes.length > 0}
          clippingPlanes={clippingPlanes}
          onSelect={select}
          onSelectMany={selectMany}
          onFocus={selectAndFocus}
          onViewportClick={clearViewportDatumSelection}
          controlsRef={controlsRef}
          overlayInteraction={overlayInteraction}
        />}
        {navigationMode === 'orbit' && measuring && !models.some(entry => entry.visible && entry.sceneUnavailable) && <MeasurementOverlay
          models={frameModels}
          mode={measureKind}
          clipping={clipping && clippingPlanes.length > 0}
          clippingPlanes={clippingPlanes}
        />}
        {model && models.some((entry) => entry.id === activeModelId && entry.visible) && <GridOverlay
          model={model}
          selectedGridAxes={selectedGridAxes}
          selectedLevels={selectedLevels}
          clipping={clipping}
          cropBounds={cropBounds}
          showGridAxes={showGridAxes}
          showLevelDatums={showLevelDatums}
          levelOffsets={levelOffsets}
          occlusionKey={labelOcclusionKey}
          onToggleGridAxis={toggleGridAxis}
          onToggleLevel={toggleLevel}
          onDatumInteraction={clearCropFace}
          overlayInteraction={overlayInteraction}
        />}
        {!focus && clipping && cropBounds && tool === 'section' && <CropBoxOverlay
          bounds={cropBounds}
          renderResources={visibleResources}
          selectedFace={selectedCropFace}
          onSelectFace={setSelectedCropFace}
          onChange={setCropBounds}
          overlayInteraction={overlayInteraction}
        />}
        <AuthoringOverlay clippingPlanes={effectClippingPlanes} controlsRef={controlsRef} overlayInteraction={overlayInteraction} />
        <CameraRig
          models={models}
          sceneBounds={sceneBounds}
          clipping={clipping}
          cropBounds={cropBounds}
          fitToken={fitToken}
          focusToken={focusToken}
          roomViewToken={roomViewToken}
          geometryMode={geometryMode}
          offsetsByModel={offsetsByModel}
          controlsRef={controlsRef}
          preserveRollRef={preserveRollRef}
        />
      </Bounds>
      {showGroundGrid && !comparing && !focus && !idsLens && !issueLens && <Grid
        position={[0, groundElevation - 0.01, 0]}
        args={[30, 30]}
        cellSize={1}
        cellThickness={theme.gridCellWidth}
        cellColor={theme.gridCell}
        sectionSize={5}
        sectionThickness={theme.stroke}
        sectionColor={theme.line}
        fadeDistance={40}
        infiniteGrid
      />}
      <OrbitControls
        ref={controlsRef}
        makeDefault
        enabled={navigationMode === 'orbit'}
        enableDamping
        dampingFactor={0.1}
        mouseButtons={{ LEFT: NO_MOUSE_ACTION, MIDDLE: MOUSE.PAN, RIGHT: MOUSE.ROTATE }}
        screenSpacePanning
        zoomToCursor
        zoomSpeed={1.1}
        panSpeed={0.8}
        rotateSpeed={0.65}
        minDistance={showGroundGrid ? 0.001 : 0.25}
        minPolarAngle={MIN_POLAR_ANGLE}
        maxPolarAngle={MAX_POLAR_ANGLE}
        onChange={lockCameraUp}
      />
      <WalkModeController
        models={frameModels}
        clipping={clipping && clippingPlanes.length > 0}
        clippingPlanes={clippingPlanes}
        sceneBounds={sceneBounds}
        controlsRef={controlsRef}
      />
      {navigationMode === 'orbit' && <ViewportMouseBindings controlsRef={controlsRef} />}
      {navigationMode === 'orbit' && <NavigationCube
        controlsRef={controlsRef}
        postProcessingActive={postProcessingActive}
        preserveRollRef={preserveRollRef}
      />}
      <MiniMapPosePublisher navigationMode={navigationMode} controlsRef={controlsRef} />
    </Canvas>
  )
}

// Parent metadata panels also subscribe to workspace entries. Equivalent
// material colors must not invalidate an otherwise unchanged WebGL scene.
export default memo(Viewer, (previous, next) => shallow(previous.materialColors, next.materialColors))
