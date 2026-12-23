import { sceneTheme as theme } from '../lib/scene-theme'
import { Check, ChevronDown, ChevronUp, Expand, Maximize2, X } from 'lucide-react'
import * as Select from '@radix-ui/react-select'
import { walkStore } from '../stores/walk-store'
import { useCallback, useEffect, useRef, useState } from 'react'
import type { CropBounds, ViewerModel } from '../types'
import {
  buildMiniMapView,
  miniMapCropPoints,
  miniMapLevelOptions,
  miniMapMarkerIsOnFloor,
  MINIMAP_PADDING,
  MINIMAP_PIXELS,
  miniMapTransform,
  miniMapViewNeedsRecenter,
  miniMapZoomBounds,
  projectMiniMapPoint,
  requestMiniMapJump,
  selectMiniMapFloors,
  subscribeMiniMapCameraPose,
  unprojectMiniMapPoint,
  type MiniMapCameraPose,
  type MiniMapBounds,
  type MiniMapItem,
  type MiniMapTransform,
  type MiniMapView,
} from '../lib/minimap'

type MiniMapProps = {
  models: readonly ViewerModel[]
  activeModelId: string | null
  explodeGap: number
  cropBounds: CropBounds | null
  /** In Walk a click goes to that spot; elsewhere a double-click starts Walk there. */
  walking: boolean
  /** The large map: the whole model, over the view. */
  large: boolean
}

/** The large map's canvas; the small one is MINIMAP_PIXELS. */
const LARGE_PIXELS = 1024
const WHOLE: MiniMapBounds = { minX: -Infinity, maxX: Infinity, minZ: -Infinity, maxZ: Infinity }
/** A press that moves less than this is a click, not a zoom. */
const CLICK_SLOP = 4

type MiniMapDrag = {
  pointerId: number
  startX: number
  startY: number
  currentX: number
  currentY: number
}

function MiniMapLevelItem({ value, label }: { value: string; label: string }) {
  return <Select.Item
    value={value}
    className="relative flex h-6 phone:h-11 cursor-default items-center pr-6 pl-2 type-data select-none select-option"
  >
    <Select.ItemText>{label}</Select.ItemText>
    <Select.ItemIndicator className="absolute right-1.5 grid place-items-center">
      <Check size={10} />
    </Select.ItemIndicator>
  </Select.Item>
}

// A selected room is an outline only, as in the scene.
const isRoom = (item: MiniMapItem) => item.category.includes('SPACE')

function itemColor(item: MiniMapItem): string {
  if (item.selected && !isRoom(item)) return theme.selected
  if (/SLAB|ROOF|SPACE/.test(item.category)) return theme.rule
  if (/WALL|COLUMN|STAIR|RAMP/.test(item.category)) return theme.minimapWall
  return theme.minimapDetail
}

function isBaseItem(item: MiniMapItem): boolean {
  return /SLAB|ROOF|SPACE/.test(item.category)
}

function itemRect(transform: MiniMapTransform, item: MiniMapItem) {
  const first = projectMiniMapPoint(transform, item.minX, item.minZ)
  const second = projectMiniMapPoint(transform, item.maxX, item.maxZ)
  return [
    Math.min(first.x, second.x),
    Math.min(first.y, second.y),
    Math.max(1, Math.abs(second.x - first.x)),
    Math.max(1, Math.abs(second.y - first.y)),
  ] as const
}

function drawItems(
  context: CanvasRenderingContext2D,
  items: readonly MiniMapItem[],
  transform: MiniMapTransform,
  baseItems: boolean,
) {
  for (const item of items) {
    if (isBaseItem(item) !== baseItems) continue
    const rect = itemRect(transform, item)
    context.fillStyle = itemColor(item)
    context.fillRect(...rect)
    if (item.selected && !isRoom(item)) {
      context.globalAlpha = 1
      context.strokeStyle = theme.ink
      context.lineWidth = 1.5
      context.strokeRect(...rect)
    }
  }
}

function drawBackground(canvas: HTMLCanvasElement, view: MiniMapView): MiniMapTransform {
  const context = canvas.getContext('2d')!
  const pixels = canvas.width
  const transform = miniMapTransform(view.bounds, pixels, pixels)
  context.clearRect(0, 0, pixels, pixels)
  context.fillStyle = theme.paper
  context.fillRect(0, 0, pixels, pixels)
  context.strokeStyle = theme.line
  context.lineWidth = theme.stroke
  context.strokeRect(
    MINIMAP_PADDING,
    MINIMAP_PADDING,
    pixels - MINIMAP_PADDING * 2,
    pixels - MINIMAP_PADDING * 2,
  )
  drawItems(context, view.items, transform, true)
  drawItems(context, view.items, transform, false)
  // Selected rooms last, so their outline stays above the walls around them.
  context.globalAlpha = 1
  context.strokeStyle = theme.selected
  context.lineWidth = 2
  for (const item of view.items) if (item.selected && isRoom(item)) context.strokeRect(...itemRect(transform, item))
  return transform
}

function drawMarker(
  canvas: HTMLCanvasElement,
  transform: MiniMapTransform,
  pose: MiniMapCameraPose,
  cropBounds: CropBounds | null,
  showCamera: boolean,
) {
  const context = canvas.getContext('2d')!
  const pixels = canvas.width
  context.clearRect(0, 0, pixels, pixels)
  const cropPoints = miniMapCropPoints(cropBounds)
  if (cropPoints.length > 0) {
    context.beginPath()
    cropPoints.forEach((point, index) => {
      const cropPoint = projectMiniMapPoint(transform, point.x, point.z)
      if (index === 0) context.moveTo(cropPoint.x, cropPoint.y)
      else context.lineTo(cropPoint.x, cropPoint.y)
    })
    context.closePath()
    context.strokeStyle = theme.ink
    context.lineWidth = 3
    context.setLineDash([6, 4])
    context.stroke()
    context.setLineDash([])
  }
  if (!showCamera) return
  const projected = projectMiniMapPoint(transform, pose.x, pose.z)
  const x = Math.max(8, Math.min(pixels - 8, projected.x))
  const y = Math.max(8, Math.min(pixels - 8, projected.y))
  const directionLength = Math.hypot(pose.directionX, pose.directionZ)
  const directionX = directionLength < 1e-6 ? 0 : pose.directionX / directionLength
  const directionY = directionLength < 1e-6 ? -1 : -pose.directionZ / directionLength
  const sideX = -directionY
  const sideY = directionX

  context.beginPath()
  context.moveTo(x, y)
  context.lineTo(x + directionX * 38 + sideX * 22, y + directionY * 38 + sideY * 22)
  context.lineTo(x + directionX * 38 - sideX * 22, y + directionY * 38 - sideY * 22)
  context.closePath()
  context.fillStyle = theme.selected
  context.globalAlpha = 0.22
  context.fill()
  context.globalAlpha = 1

  context.beginPath()
  context.moveTo(x + directionX * 12, y + directionY * 12)
  context.lineTo(x - directionX * 7 + sideX * 6, y - directionY * 7 + sideY * 6)
  context.lineTo(x - directionX * 7 - sideX * 6, y - directionY * 7 - sideY * 6)
  context.closePath()
  context.fillStyle = theme.selected
  context.fill()
  context.strokeStyle = theme.ink
  context.lineWidth = 2
  context.stroke()
}

export default function MiniMap(props: MiniMapProps) {
  const { large, walking } = props
  const [folded, setCollapsed] = useState(false)
  const collapsed = folded && !large
  const pixels = large ? LARGE_PIXELS : MINIMAP_PIXELS
  const [selectedLevelKey, setSelectedLevelKey] = useState<string | null>(null)
  const [displayedLevelKey, setDisplayedLevelKey] = useState<string | null>(null)
  const [floorLabel, setFloorLabel] = useState('Floor')
  const [manualBounds, setManualBounds] = useState<MiniMapBounds | null>(null)
  const [drag, setDrag] = useState<MiniMapDrag | null>(null)
  const backgroundRef = useRef<HTMLCanvasElement>(null)
  const markerRef = useRef<HTMLCanvasElement>(null)
  const propsRef = useRef(props)
  propsRef.current = props
  const latestPose = useRef<MiniMapCameraPose | null>(null)
  const currentView = useRef<{ view: MiniMapView; transform: MiniMapTransform } | null>(null)
  const dirty = useRef(true)
  const scheduled = useRef<number | null>(null)
  const levelOptions = miniMapLevelOptions(props.models, props.activeModelId, props.explodeGap)
  const selectedLevel = levelOptions.find((option) => option.key === selectedLevelKey) ?? null
  const selectedElevationRef = useRef<number | null>(null)
  selectedElevationRef.current = selectedLevel?.elevation ?? null
  const manualBoundsRef = useRef<MiniMapBounds | null>(null)
  manualBoundsRef.current = manualBounds

  const rebuild = useCallback(() => {
    scheduled.current = null
    const pose = latestPose.current
    const background = backgroundRef.current
    const marker = markerRef.current
    if (pose == null || background == null || marker == null) return
    const next = buildMiniMapView({
      models: propsRef.current.models,
      activeModelId: propsRef.current.activeModelId,
      explodeGap: propsRef.current.explodeGap,
      floorElevation: selectedElevationRef.current ?? pose.floorElevation,
      focusX: pose.x,
      focusZ: pose.z,
      extent: manualBoundsRef.current ?? (propsRef.current.large ? WHOLE : null),
    })
    if (next == null) return
    const transform = drawBackground(background, next)
    currentView.current = { view: next, transform }
    dirty.current = false
    setFloorLabel(next.floorLabel)
    setDisplayedLevelKey(next.selectedLevelKey)
    drawMarker(
      marker,
      transform,
      pose,
      propsRef.current.cropBounds,
      miniMapMarkerIsOnFloor(pose.floorElevation, selectedElevationRef.current),
    )
  }, [])

  const scheduleRebuild = useCallback(() => {
    if (scheduled.current != null) return
    scheduled.current = window.setTimeout(rebuild, 0)
  }, [rebuild])

  const updatePose = useCallback((pose: MiniMapCameraPose) => {
    latestPose.current = pose
    const current = currentView.current
    const values = propsRef.current
    const floorKey = selectMiniMapFloors(
      values.models,
      selectedElevationRef.current ?? pose.floorElevation,
      values.activeModelId,
      values.explodeGap,
    ).key
    if (
      dirty.current
      || current == null
      || current.view.floorKey !== floorKey
      || miniMapViewNeedsRecenter(current.view, pose.x, pose.z)
    ) {
      scheduleRebuild()
    } else if (markerRef.current != null) {
      drawMarker(
        markerRef.current,
        current.transform,
        pose,
        values.cropBounds,
        miniMapMarkerIsOnFloor(pose.floorElevation, selectedElevationRef.current),
      )
    }
  }, [scheduleRebuild])

  useEffect(() => subscribeMiniMapCameraPose(updatePose), [updatePose])

  useEffect(() => {
    dirty.current = true
    scheduleRebuild()
  }, [large, manualBounds, props.activeModelId, props.explodeGap, props.models, scheduleRebuild, selectedLevelKey])

  // Each size starts from its own extent.
  useEffect(() => setManualBounds(null), [large])

  // However the large map closes, the keys go back to the view.
  useEffect(() => large ? () => document.querySelector<HTMLElement>('.frame-canvas')?.focus({ preventScroll: true }) : undefined, [large])

  useEffect(() => {
    const current = currentView.current
    const pose = latestPose.current
    if (current != null && pose != null && markerRef.current != null) {
      drawMarker(
        markerRef.current,
        current.transform,
        pose,
        props.cropBounds,
        miniMapMarkerIsOnFloor(pose.floorElevation, selectedElevationRef.current),
      )
    }
  }, [props.cropBounds])

  useEffect(() => () => {
    if (scheduled.current != null) window.clearTimeout(scheduled.current)
    scheduled.current = null
  }, [])

  // The storey drawn is the one a click goes to, however high the camera flies above it.
  const shownElevation = (selectedLevel ?? levelOptions.find(option => option.key === displayedLevelKey))?.elevation
  const jumpToPoint = useCallback((clientX: number, clientY: number) => {
    const marker = markerRef.current
    const current = currentView.current
    const pose = latestPose.current
    if (marker == null || current == null || pose == null) return
    const rect = marker.getBoundingClientRect()
    if (rect.width === 0 || rect.height === 0) return
    const point = unprojectMiniMapPoint(
      current.transform,
      (clientX - rect.left) * (marker.width / rect.width),
      (clientY - rect.top) * (marker.height / rect.height),
    )
    requestMiniMapJump({
      ...point,
      floorElevation: shownElevation ?? pose.floorElevation,
    })
  }, [shownElevation])

  const pointerPosition = useCallback((element: HTMLElement, clientX: number, clientY: number) => {
    const rect = element.getBoundingClientRect()
    return {
      x: Math.max(0, Math.min(rect.width, clientX - rect.left)),
      y: Math.max(0, Math.min(rect.height, clientY - rect.top)),
    }
  }, [])

  const finishZoom = useCallback((element: HTMLElement, clientX: number, clientY: number) => {
    const current = currentView.current
    if (drag == null || current == null) {
      setDrag(null)
      return
    }
    const rect = element.getBoundingClientRect()
    const end = pointerPosition(element, clientX, clientY)
    const scaleX = pixels / rect.width
    const scaleY = pixels / rect.height
    const bounds = miniMapZoomBounds(
      current.transform,
      { x: drag.startX * scaleX, y: drag.startY * scaleY },
      { x: end.x * scaleX, y: end.y * scaleY },
    )
    setDrag(null)
    if (bounds != null) setManualBounds(bounds)
  }, [drag, pixels, pointerPosition])

  return (
    <aside
      className={`${large ? 'minimap-large ' : ''}pointer-events-none absolute top-[13px] left-[13px] z-4 border border-ink bg-paper phone:top-2 phone:left-2 ${large ? '' : collapsed ? 'w-[58px] phone:w-[62px]' : 'w-[156px]'}`}
      aria-label="Floor minimap"
    >
      <div className={`pointer-events-auto flex h-6 phone:h-11 items-center justify-between px-2 type-data text-ink ${collapsed ? '' : 'border-b border-ink'}`}>
        {(large || collapsed || !walking) && <strong className="type-label phone:hidden">Map</strong>}
        {large && <span className="mr-auto ml-3 type-data text-mute phone:ml-0">Pick where to go</span>}
        <div className={`flex min-w-0 items-center gap-1 ${walking && !large && !collapsed ? 'flex-1 [&>:nth-child(2)]:ml-auto' : ''}`}>
          {levelOptions.length > 0
            ? <Select.Root
                value={selectedLevel?.key ?? displayedLevelKey ?? ''}
                onValueChange={setSelectedLevelKey}
              >
                <Select.Trigger
                  className={`${collapsed ? 'hidden' : 'flex min-w-0'} h-5 phone:h-11 phone:min-w-11 phone:shrink-0 cursor-pointer items-center gap-0.5 border-0 bg-transparent p-0 type-body whitespace-nowrap text-soft outline-none [&>span]:truncate hover:text-ink focus-visible:outline focus-visible:outline-ink`}
                  aria-label="Minimap level"
                  title="Choose the level shown on the minimap"
                >
                  <Select.Value placeholder={floorLabel} />
                  <Select.Icon asChild><ChevronDown className="shrink-0" size={10} /></Select.Icon>
                </Select.Trigger>
                <Select.Portal>
                  <Select.Content
                    position="popper"
                    sideOffset={4}
                    align="end"
                    className="z-50 max-h-[var(--radix-select-content-available-height)] min-w-[var(--radix-select-trigger-width)] overflow-hidden border border-ink bg-paper"
                  >
                    <Select.ScrollUpButton className="grid h-5 place-items-center bg-paper text-ink"><ChevronUp size={10} /></Select.ScrollUpButton>
                    <Select.Viewport className="p-1">
                      {levelOptions.map((option) => <MiniMapLevelItem key={option.key} value={option.key} label={option.label} />)}
                    </Select.Viewport>
                    <Select.ScrollDownButton className="grid h-5 place-items-center bg-paper text-ink"><ChevronDown size={10} /></Select.ScrollDownButton>
                  </Select.Content>
                </Select.Portal>
              </Select.Root>
            : <span className={`${collapsed ? 'hidden' : 'max-w-[76px]'} overflow-hidden text-ellipsis whitespace-nowrap text-soft`}>{floorLabel}</span>}
          {manualBounds != null && !collapsed && <button
            type="button"
            className="pointer-events-auto grid size-4 phone:size-11 shrink-0 cursor-pointer place-items-center border-0 bg-transparent p-0 text-ink hover:bg-wash hover:text-ink"
            aria-label="Reset minimap extent"
            title="Reset minimap extent"
            onClick={() => setManualBounds(null)}
          ><Maximize2 size={11} /></button>}
          {walking && !collapsed && <button
            type="button"
            className="pointer-events-auto grid size-4 phone:size-11 shrink-0 cursor-pointer place-items-center border-0 bg-transparent p-0 text-ink hover:bg-wash hover:text-ink"
            aria-label={large ? 'Close large map' : 'Large map'}
            title={large ? 'Close  M' : 'Large map  M'}
            onClick={() => walkStore.setState({ map: !large })}
          >{large ? <X size={12} /> : <Expand size={11} />}</button>}
          {!large && <button
            type="button"
            className={`pointer-events-auto grid size-4 phone:size-11 shrink-0 cursor-pointer place-items-center border-0 bg-transparent p-0 text-ink hover:bg-wash hover:text-ink ${walking && !collapsed ? 'phone:hidden' : ''}`}
            aria-controls="floor-minimap-content"
            aria-expanded={!collapsed}
            aria-label={collapsed ? 'Expand minimap' : 'Collapse minimap'}
            title={collapsed ? 'Expand minimap' : 'Collapse minimap'}
            onClick={() => setCollapsed((value) => !value)}
          >
            {collapsed ? <ChevronDown size={12} /> : <ChevronUp size={12} />}
          </button>}
        </div>
      </div>
      <div
        id="floor-minimap-content"
        className={collapsed ? 'hidden' : 'pointer-events-auto relative aspect-square w-full touch-none cursor-crosshair bg-canvas'}
        role="button"
        tabIndex={0}
        aria-label={`Floor minimap. Drag down and right to zoom. ${walking ? 'Click' : 'Double-click'} a location to walk there.`}
        title={large ? undefined : `${walking ? 'Click to go there' : 'Double-click to walk there'}. Drag down and right to zoom.`}
        onPointerDown={(event) => {
          if (event.button !== 0) return
          const point = pointerPosition(event.currentTarget, event.clientX, event.clientY)
          event.currentTarget.setPointerCapture(event.pointerId)
          setDrag({
            pointerId: event.pointerId,
            startX: point.x,
            startY: point.y,
            currentX: point.x,
            currentY: point.y,
          })
        }}
        onPointerMove={(event) => {
          if (drag == null || drag.pointerId !== event.pointerId) return
          const point = pointerPosition(event.currentTarget, event.clientX, event.clientY)
          setDrag({ ...drag, currentX: point.x, currentY: point.y })
        }}
        onPointerUp={(event) => {
          if (drag == null || drag.pointerId !== event.pointerId) return
          event.currentTarget.releasePointerCapture(event.pointerId)
          const end = pointerPosition(event.currentTarget, event.clientX, event.clientY)
          if (walking && Math.hypot(end.x - drag.startX, end.y - drag.startY) < CLICK_SLOP) {
            setDrag(null)
            jumpToPoint(event.clientX, event.clientY)
            return
          }
          finishZoom(event.currentTarget, event.clientX, event.clientY)
        }}
        onPointerCancel={() => setDrag(null)}
        onDoubleClick={(event) => { if (!walking) jumpToPoint(event.clientX, event.clientY) }}
        onKeyDown={(event) => {
          if (event.key !== 'Enter' && event.key !== ' ') return
          event.preventDefault()
          const rect = event.currentTarget.getBoundingClientRect()
          jumpToPoint(rect.left + rect.width / 2, rect.top + rect.height / 2)
        }}
      >
        <canvas ref={backgroundRef} width={pixels} height={pixels} className="absolute inset-0 size-full" />
        <canvas ref={markerRef} width={pixels} height={pixels} className="absolute inset-0 size-full" />
        {drag != null && <span
          className="pointer-events-none absolute border border-ink bg-ink/10"
          style={{
            left: Math.min(drag.startX, drag.currentX),
            top: Math.min(drag.startY, drag.currentY),
            width: Math.abs(drag.currentX - drag.startX),
            height: Math.abs(drag.currentY - drag.startY),
          }}
          aria-hidden="true"
        />}
      </div>
    </aside>
  )
}
