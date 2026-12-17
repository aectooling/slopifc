import { sceneTheme as theme } from '../lib/scene-theme'
import { Billboard, Edges, Html, Line, ScreenSizer } from '@react-three/drei'
import { useThree } from '@react-three/fiber'
import { useEffect, useMemo, useRef, type RefObject } from 'react'
import { BoxGeometry, BufferGeometry, CanvasTexture, DoubleSide, Group, Mesh, MeshBasicMaterial, Plane, Raycaster, RepeatWrapping, Shape, Vector2, Vector3 } from 'three'
import type { LineSegments2 } from 'three/examples/jsm/lines/LineSegments2.js'
import type { OrbitControls } from 'three-stdlib'
import type { IfcHostedWindowInput, IfcPoint3, IfcWallInput } from '@aectooling/slopifc-wasm'
import { authoringStore as store, categoryOf, detectRoom, gesture, hoverWall, isHosted, isOutline, isPick, isWall, readout, setTool, useAuthoring, type Chain, type DetectedRoom, type Dimension, type Recognition } from '../stores/authoring-store'
import { editStore, useEditStore, type EditOperation } from '../stores/edit-store'
import { useViewerStore } from '../stores/viewer-store'
import { useCompareStore } from '../stores/compare-store'
import { editorQueue } from '../lib/edit-queue'
import { dragWall, dragWindow, intersectPlane, parseDimension, validWindow, wallEnd, wallOffset, wallPoint, type Frame, type Grip, type XY } from '../lib/authoring-math'
import { commitChainWall, commitCurtainWall, commitGableRoof, commitPolygon, commitRoom } from '../stores/shell-commands'
import { axisLabel, centroid, gableFromRect, orientedRect, pointInPolygon, rectCorners, ridgeAxisToward, roomLabel, type GablePlan, type Rect } from '../lib/m2b-geometry'
import { drawingTargets } from '../lib/authoring-targets'
import { snapPoint } from '../lib/authoring-snap'
import { modalDialogOpen } from '../lib/modal'
import { uiStore } from '../stores/ui-store'

type Props = { controlsRef: RefObject<OrbitControls | null>; overlayInteraction: RefObject<boolean>; clippingPlanes: Plane[] }
type Drag = { selected: Recognition; grip: Grip; pointer: number; origin: Vector3; normal: Vector3; start: IfcPoint3; controlsEnabled: boolean }
type Commit = (op: EditOperation) => Promise<boolean>
const ignore = () => {}
const degrees = 180 / Math.PI
const display = (n: number) => Number(n.toFixed(2))

export default function AuthoringOverlay(props: Props) {
  const model = useAuthoring(s => s.model)
  return model && <Interaction {...props} model={model} />
}
function Interaction({ model, controlsRef, overlayInteraction, clippingPlanes }: Props & { model: NonNullable<ReturnType<typeof store.getState>['model']> }) {
  const { camera, gl, invalidate } = useThree()
  const plane = useAuthoring(s => s.plane), selected = useAuthoring(s => s.selected)
  const tool = useAuthoring(s => s.tool), show = useAuthoring(s => s.showWorkplane)
  const drawing = tool !== 'select' && !isHosted(tool) && !isPick(tool)
  const points = useAuthoring(s => s.points), storey = useAuthoring(s => s.storey)
  const room = useAuthoring(s => s.tool === 'room' && s.roomMode === 'detect' ? s.room : null)
  const gable = useAuthoring(s => s.tool === 'gable-roof' && s.gableRect ? s.gablePlan : null), shell = useAuthoring(s => s.shell)
  const targets = useRef<ReturnType<typeof drawingTargets> | null>(null)
  const repaint = useRef<() => void>(() => {})
  useEffect(() => {
    if (!drawing || !plane || storey === null) return
    const current = drawingTargets(model, storey, plane.frame, () => repaint.current())
    targets.current = current
    return () => { current.dispose(); targets.current = null }
  }, [drawing, model, plane, storey])
  const busy = useEditStore(s => !!s.busy)
  const eligible = useViewerStore(s => s.tool !== 'walk' && s.tool !== 'measure' && s.geometryMode === 'building' && s.explodeGap === 0 && !s.models.find(e => e.model === model)?.sceneUnavailable)
  const compare = useCompareStore(s => s.active)
  const drag = useRef<Drag | null>(null)
  const ghost = useRef<Group>(null), fill = useRef<MeshBasicMaterial>(null)
  const axis = useRef<Mesh>(null)
  const previewEdges = useRef<LineSegments2>(null)
  const dimensionLabel = useRef<HTMLSpanElement>(null)
  const markers = useRef<Group>(null)
  const cursorRef = useRef({ x: 0, y: 0, known: false, shift: false })
  const candidate = useRef<Commit | null>(null)
  const handles = useRef(new Map<Grip, Mesh>())
  const resources = model.renderResources
  const meshes = useMemo(() => resources.groups.map(g => g.mesh), [resources])
  const box = useMemo(() => new BoxGeometry(), [])
  useEffect(() => () => box.dispose(), [box])
  useEffect(() => {
    const ghostObject = ghost.current, axisObject = axis.current, markerGroup = markers.current
    const canvas = gl.domElement, ray = new Raycaster(), ndc = new Vector2(), hit = new Vector3()
    const cursor = cursorRef.current
    const maxRange = Math.max(500, (plane?.layout.size ?? selected?.plane.layout.size ?? 100) * 10)
    let suppressGripClick = false
    let raf = 0, releaseTimer = 0
    let alive = true, clickVersion = 0
    let waiting: Promise<void> | null = null
    let nextPoint: XY | null = null
    let closeGable: Rect | null = null
    let chainAfter: () => Chain | null = () => null
    let noticeAfter: () => string = () => ''
    let roomPoint: XY | null = null
    let clickStart: XY | null = null
    let press: XY | null = null
    const inViewCube = (e: MouseEvent) => {
      if (!canvas.dataset.viewCube) return false
      const [left, top, right, bottom] = canvas.dataset.viewCube.split(' ').map(Number)
      const rect = canvas.getBoundingClientRect(), x = e.clientX - rect.left, y = e.clientY - rect.top
      return x >= left && x <= right && y >= top && y <= bottom
    }
    const setRay = (x: number, y: number) => {
      const rect = canvas.getBoundingClientRect()
      ndc.set((x - rect.left) / rect.width * 2 - 1, 1 - (y - rect.top) / rect.height * 2)
      ray.setFromCamera(ndc, camera)
    }
    const preview = (frame: Frame, start: XY, end: XY, base: number, width: number, height: number, valid: boolean) => {
      const g = ghost.current
      if (!g || !fill.current) return
      const dx = end[0] - start[0], dy = end[1] - start[1]
      g.visible = true
      frame.toViewer([(start[0] + end[0]) / 2, (start[1] + end[1]) / 2, base + height / 2], g.position)
      g.quaternion.setFromRotationMatrix(frame.matrix)
      g.rotateZ(Math.atan2(dy, dx))
      g.scale.set(Math.max(.001, Math.hypot(dx, dy) * frame.m), Math.max(.001, width * frame.m), Math.max(.001, height * frame.m))
      const color = valid ? theme.ink : theme.fail
      fill.current.color.set(color)
      previewEdges.current?.material.color.set(color)
    }
    const paint = () => {
      raf = 0; candidate.current = null; clickStart = null; nextPoint = null; waiting = null; closeGable = null; chainAfter = () => null; noticeAfter = () => ''; roomPoint = null
      if (dimensionLabel.current) dimensionLabel.current.hidden = true
      if (ghost.current) ghost.current.visible = false
      if (markerGroup) markerGroup.visible = false
      if (axis.current) axis.current.visible = false
      invalidate()
      const s = store.getState(), d = drag.current
      if (!cursor.known || busy || !eligible || compare || modalDialogOpen() || resources.disposed || model.sceneStatus?.kind !== 'current') return
      setRay(cursor.x, cursor.y)
      const edit = editStore.getState()
      if (d) {
        const { wall, window: win, wallId, openings, plane: { frame, unit } } = d.selected
        if (!intersectPlane(ray.ray, d.origin, d.normal, maxRange, hit)) return
        const p = frame.toLocal(hit), delta: IfcPoint3 = [p[0] - d.start[0], p[1] - d.start[1], p[2] - d.start[2]]
        if (win) {
          const w = dragWindow(wall, win, d.grip, delta[0] * wall.xDir[0] + delta[1] * wall.xDir[1], delta[2], cursor.shift)
          const valid = validWindow(wall, w, openings, 1e-5/frame.m)
          const a = wallPoint(wall, w.offsetAlongWall, 0), b = wallPoint(wall, w.offsetAlongWall + w.width, 0)
          preview(frame, [a[0], a[1]], [b[0], b[1]], wall.baseZ + w.sillHeight, wall.thickness + .02/frame.m, w.height, valid)
          readout(`Offset ${display(w.offsetAlongWall)} · Sill ${display(w.sillHeight)} · ${display(w.width)} × ${display(w.height)} ${unit}`)
          if (valid && Math.max(Math.abs(w.width-win.width), Math.abs(w.height-win.height), Math.abs(w.offsetAlongWall-win.offsetAlongWall), Math.abs(w.sillHeight-win.sillHeight)) * frame.m > 1e-4)
            candidate.current = op => 'doorId' in win
              ? edit.author('Update door', op, () => model.session.updateHostedDoor({ doorId: win.doorId, ...w }, { expectedRevision: op.revision }))
              : edit.updateHostedWindow({ windowId: win.windowId, ...w }, op)
        } else {
          const w = dragWall(wall, d.grip, delta, cursor.shift)
          const length = Math.hypot(w.end[0]-w.start[0], w.end[1]-w.start[1])
          const valid = w.height > 0 && length * frame.m > .0001 &&
            openings.every(o => o.offsetAlongWall + o.width <= length + .00001/frame.m && o.sillHeight + o.height <= w.height + .00001/frame.m)
          preview(frame, w.start, w.end, wall.baseZ, wall.thickness, w.height, valid)
          readout(`Length ${display(length)} · Height ${display(w.height)} ${unit}`)
          if (valid && Math.max(Math.abs(w.height-wall.height), Math.hypot(w.start[0]-wall.startLocal[0], w.start[1]-wall.startLocal[1]), Math.hypot(w.end[0]-wall.endLocal[0], w.end[1]-wall.endLocal[1])) * frame.m > 1e-4)
            candidate.current = op => edit.updateWall({ wallId, ...w }, op)
        }
        return
      }
      if (s.tool === 'select') return
      const dimension = (field: Dimension, fallback: number, m: number) => s.field === field && s.buffer ? parseDimension(s.buffer, m) : fallback
      if (isPick(s.tool)) {
        const source = s.pickSource, join = s.tool === 'join-wall'
        if (source === null) return
        const nearest = ray.intersectObjects(meshes, false).find(h => h.object.visible && clippingPlanes.every(p => p.distanceToPoint(h.point) >= 0))
        const id = nearest && resources.getExpressID(nearest.object, nearest.batchId ?? nearest.instanceId ?? 0)
        const category = id ? categoryOf(model, id) : ''
        if (!id || id === source || model.unavailableIDs?.has(id) || !(join ? category.startsWith('IFCWALL') : category === 'IFCROOF' || category === 'IFCSLAB')) {
          readout(join ? `Click the wall to join to #${source} · Esc cancel` : `Click the roof to clip #${source} to · Esc cancel`)
          return
        }
        readout(join ? `Join #${source} → wall #${id} · Click to join` : `Clip #${source} → roof #${id} · Click to clip`)
        candidate.current = op => join
          ? edit.author('Join walls', op, () => model.session.joinWalls({ wallAId: source, wallBId: id }, { expectedRevision: op.revision }))
          : edit.author('Clip wall to roof', op, () => model.session.clipWallToRoof({ wallId: source, roofId: id }, { expectedRevision: op.revision }))
        return
      }
      if (!isHosted(s.tool)) {
        if (!s.plane || s.error || s.plane.revision !== (model.revision ?? 0)) return
        const { frame, unit } = s.plane
        if (!intersectPlane(ray.ray, frame.origin, frame.n, maxRange, hit)) { readout('Aim at the storey plane'); return }
        const local = frame.toLocal(hit)
        if (s.tool === 'room' && s.roomMode === 'detect') {
          roomPoint = [local[0], local[1]]
          detectRoom(roomPoint)
          // Only the room under the pointer can be created, never a stale preview.
          const room = s.room?.revision === (model.revision ?? 0) && s.room.storey === s.storey && pointInPolygon(roomPoint, s.room.outline) ? s.room : null
          if (!room) { readout(s.roomStatus || 'Click inside walls · Click or Enter create'); return }
          const label = roomLabel(room.area, room.wallIds.length, room.recommendedHeight, frame.m), shell = s.shell
          readout(`${label.title} · ${label.detail} · Click or Enter create`)
          candidate.current = op => commitRoom(op, room, shell)
          return
        }
        if (s.tool === 'gable-roof' && s.gableRect) {
          const plan = gableFromRect(s.gableRect, ridgeAxisToward(s.gableRect, [local[0], local[1]]), s.shell.overhang / frame.m)
          const storeyId = s.storey!, shell = s.shell
          const shown = s.gablePlan
          if (!shown || shown.span !== plan.span || shown.ridgeStart.some((n, i) => n !== plan.ridgeStart[i]) || shown.ridgeEnd.some((n, i) => n !== plan.ridgeEnd[i])) store.setState({ gablePlan: plan })
          readout(`Ridge ${axisLabel(plan)} · ${display(Math.hypot(plan.ridgeEnd[0]-plan.ridgeStart[0], plan.ridgeEnd[1]-plan.ridgeStart[1]))} × span ${display(plan.span)} ${unit} · Click or Enter to create`)
          candidate.current = op => commitGableRoof(op, storeyId, plan, frame.m, shell)
          return
        }
        const anchor = s.points.at(-1) ?? s.start
        const tolerance = .15 / frame.m
        if (!targets.current) return
        const nearby = targets.current.at(hit)
        if (!nearby.geometry) { waiting = nearby.pending; readout('Checking snap targets…'); return }
        const snapped = snapPoint([local[0], local[1]], nearby.geometry, tolerance, anchor, cursor.shift,
          s.snapWorkplane ? s.plane.layout.spacing / frame.m : 0, s.points)
        clickStart = snapped.point
        const badge = snapped.badge ? snapped.badge + ' · ' : ''
        if (isOutline(s.tool)) {
          const outline = s.points
          const closes = outline.length >= 3 && (
            Math.hypot(local[0]-outline[0][0], local[1]-outline[0][1]) <= tolerance ||
            Math.hypot(clickStart[0]-outline[0][0], clickStart[1]-outline[0][1]) <= tolerance
          )
          if (markerGroup) {
            markerGroup.visible = true
            frame.toViewer([...(closes ? outline[0] : clickStart), 0], markerGroup.position)
            markerGroup.quaternion.setFromRotationMatrix(frame.matrix)
            markerGroup.children[1].visible = false
          }
          if (anchor) preview(frame, anchor, closes ? outline[0] : clickStart, 0, .025/frame.m, .025/frame.m, true)
          readout(badge + (closes ? (s.tool === 'gable-roof' ? 'Close outline · then pick the ridge' : 'Close polygon') : outline.length ? 'Click a vertex · Click the first vertex to close' : 'Click the first vertex'))
          if (!closes) return
          if (s.tool === 'gable-roof') {
            closeGable = orientedRect(outline) ?? null
            if (!closeGable) readout('Draw an outline with some area')
            return
          }
          const { shell, slabId } = s, tool = s.tool
          candidate.current = op => commitPolygon(op, tool, outline, s.storey!, frame.m, shell, slabId)
          return
        }
        if (markerGroup) {
          markerGroup.visible = true
          frame.toViewer([...(s.start ?? clickStart), 0], markerGroup.position)
          markerGroup.quaternion.setFromRotationMatrix(frame.matrix)
          markerGroup.children[1].visible = !!s.start
        }
        if (!s.start) { readout(badge + 'Click the start point'); return }
        const lockedLength = s.field === 'length' && s.buffer ? parseDimension(s.buffer, frame.m) : s.locked
        const end = wallEnd(s.start, clickStart, false, lockedLength ?? undefined)
        const length = lockedLength ?? Math.hypot(end[0] - s.start[0], end[1] - s.start[1])
        nextPoint = end
        if (dimensionLabel.current) {
          dimensionLabel.current.hidden = false
          dimensionLabel.current.textContent = `L ${display(length)} ${unit}`
        }
        if (markerGroup) markerGroup.children[1].position.set((end[0]-s.start[0])*frame.m, (end[1]-s.start[1])*frame.m, 0)
        if (s.tool === 'curtain-wall') {
          const start = s.start, storeyId = s.storey!, d = s.shell
          if (!length) return
          preview(frame, start, end, 0, d.mullionDepth/frame.m, d.height/frame.m, true)
          readout(badge + 'Bay length ' + display(length) + ' ' + unit)
          candidate.current = op => commitCurtainWall(op, storeyId, start, end, frame.m, d)
          return
        }
        const input: IfcWallInput = { start: s.start, end, baseZ: 0, storeyId: s.storey!, name: 'Wall',
          thickness: dimension('thickness', s.defaults.thickness/frame.m, frame.m), height: dimension('height', s.defaults.height/frame.m, frame.m) }
        if (![length, input.thickness, input.height].every(n => Number.isFinite(n) && n > 0)) { readout('Enter a positive dimension'); return }
        preview(frame, s.start, end, 0, input.thickness, input.height, true)
        if (axis.current && ghost.current) {
          axis.current.visible = true
          frame.toViewer([(s.start[0]+end[0])/2, (s.start[1]+end[1])/2, 0], axis.current.position)
          axis.current.quaternion.copy(ghost.current.quaternion)
          axis.current.scale.set(length*frame.m, .015, .015)
        }
        if (s.tool === 'wall-chain') {
          const chain = s.chain, first = s.start, created: Parameters<typeof commitChainWall>[3] = { id: 0, refused: [] }
          const closes = !!chain && Math.hypot(end[0]-chain.firstStart[0], end[1]-chain.firstStart[1]) <= 1e-6/frame.m
          const joinTo = [...new Set([chain?.lastId, closes ? chain?.firstId : undefined].filter((id): id is number => id !== undefined))]
          readout(badge + `Length ${display(length)} ${unit} · ${display(Math.atan2(end[1]-s.start[1], end[0]-s.start[0])*degrees)}°${closes ? ' · Closes the chain' : ''}`)
          candidate.current = op => commitChainWall(op, input, joinTo, created)
          chainAfter = () => !created.id || closes ? null : { firstId: chain?.firstId ?? created.id, firstStart: chain?.firstStart ?? first, lastId: created.id }
          noticeAfter = () => [...created.refused.map(r => `Corner with #${r.id} not joined: ${r.reason}`), ...(created.stopped ? [`Corner joins stopped: ${created.stopped}`] : [])].join(' ')
          return
        }
        readout(badge + `Length ${display(length)} ${unit} · ${display(Math.atan2(end[1]-s.start[1], end[0]-s.start[0])*degrees)}°`)
        candidate.current = op => edit.createWall(input, op)
      } else {
        const nearest = ray.intersectObjects(meshes, false).find(h => h.object.visible && clippingPlanes.every(p => p.distanceToPoint(h.point) >= 0))
        const id = nearest && resources.getExpressID(nearest.object, nearest.batchId ?? nearest.instanceId ?? 0)
        hoverWall(id ?? null)
        const { host, hostError, hoverId, locked } = store.getState()
        if (!nearest || !host || host.id !== id) { readout(hostError || (hoverId ? 'Checking wall…' : 'Hover a wall to place the opening')); return }
        const { wall, plane: hostPlane } = host, f = hostPlane.frame
        const door = s.tool === 'place-door'
        const width = dimension('width', (door ? s.defaults.doorWidth : s.defaults.width)/f.m, f.m)
        const pointerOffset = Math.max(0, Math.min(wall.length - width, wallOffset(wall, f.toLocal(nearest.point))))
        const x = dimension('offset', locked ?? pointerOffset, f.m)
        const input: IfcHostedWindowInput = { wallId: host.wallId, name: door ? 'Door' : 'Window', offsetAlongWall: x,
          width, height: dimension('height', (door ? s.defaults.doorHeight : s.defaults.windowHeight)/f.m, f.m), sillHeight: dimension('sill', (door ? s.defaults.doorSill : s.defaults.sill)/f.m, f.m),
          frameDepth: Math.min(wall.thickness, .1/f.m), frameWidth: .05/f.m }
        const valid = validWindow(wall, input, host.openings, 1e-5/f.m) && Math.min(input.width, input.height) > 2 * input.frameWidth
        if ([x, input.width, input.height, input.sillHeight].every(Number.isFinite)) {
          const a = wallPoint(wall, x, 0), b = wallPoint(wall, x + input.width, 0)
          preview(f, [a[0], a[1]], [b[0], b[1]], wall.baseZ + input.sillHeight, wall.thickness + .02/f.m, input.height, valid)
          if (axis.current && x > 0) {
            axis.current.visible = true
            f.toViewer(wallPoint(wall, x/2, input.sillHeight), axis.current.position)
            axis.current.quaternion.setFromRotationMatrix(f.matrix)
            axis.current.rotateZ(Math.atan2(wall.xDir[1], wall.xDir[0]))
            axis.current.scale.set(x*f.m,.015,.015)
          }
        }
        readout(`Wall #${id} · Offset ${display(x)} · Right ${display(wall.length-x-input.width)} · Sill ${display(input.sillHeight)} ${hostPlane.unit}${valid ? '' : ' · Invalid placement'}`)
        if (valid) candidate.current = op => door
          ? edit.author('Place door', op, () => model.session.placeHostedDoor(input, { expectedRevision: op.revision }), { category: 'IFCDOOR', storeyId: Number(wall.storeyId) })
          : edit.placeHostedWindow(input, Number(wall.storeyId), op)
      }
    }
    const schedule = () => { if (!raf) raf = requestAnimationFrame(paint) }
    const now = () => { cancelAnimationFrame(raf); paint() }
    const queue = (commit: Commit) => {
      const op = editStore.getState().captureOperation()
      if (op) void editorQueue.enqueue(() => commit(op))
    }
    const commitTool = (enter = false) => {
      now()
      const s = store.getState()
      // Click inside creates the room under the pointer once it is previewed;
      // elsewhere a click detects at once instead of waiting for a pause.
      if (s.tool === 'room' && s.roomMode === 'detect' && !candidate.current) {
        if (roomPoint && !enter) detectRoom(roomPoint, true)
        return
      }
      if (closeGable) {
        const corners = rectCorners(closeGable)
        store.setState({ gableRect: closeGable, points: [...corners, corners[0]] })
        return
      }
      const version = ++clickVersion
      if (waiting) {
        const { x, y } = cursor, revision = model.revision
        void waiting.then(() => {
          const current = store.getState()
          if (alive && version === clickVersion && cursor.known && Math.hypot(cursor.x - x, cursor.y - y) <= 4 &&
              current.tool === s.tool && current.points === s.points && current.start === s.start &&
              current.plane === s.plane && model.revision === revision) commitTool(enter)
        })
        return
      }
      if (!candidate.current && clickStart && isOutline(s.tool)) {
        const last = s.points.at(-1)
        if (!last || Math.hypot(last[0]-clickStart[0], last[1]-clickStart[1]) > 1e-8) store.setState({ points: [...s.points, clickStart] })
      } else if ((isWall(s.tool) || s.tool === 'curtain-wall') && !s.start && clickStart) {
        store.setState({ start: clickStart, field: 'length' })
      } else if (candidate.current) {
        const commit = candidate.current, end = nextPoint, chain = chainAfter, notice = noticeAfter
        candidate.current = null
        store.setState({ notice: '' })
        queue(async op => {
          const ok = await commit(op)
          const current = store.getState()
          if (ok && current.model === s.model) store.setState({ notice: notice() })
          if (ok && current.model === s.model && current.tool === s.tool && current.storey === s.storey && current.start === s.start && current.points === s.points) {
            if (isPick(s.tool)) { setTool('select'); return ok }
            const next = s.tool === 'wall-chain' ? chain() : null
            store.setState({ start: next ? end : null, chain: next, gableRect: null, gablePlan: null, room: null, points: [], buffer: '', locked: null, field: isHosted(s.tool) ? 'offset' : 'length' })
          }
          return ok
        })
      }
    }
    const finish = () => {
      const d = drag.current
      if (!d) return
      const handle = handles.current.get(d.grip)
      if (handle) (handle.material as MeshBasicMaterial).color.set(theme.paper)
      drag.current = null; gesture.cancel = null; candidate.current = null
      if (canvas.hasPointerCapture(d.pointer)) canvas.releasePointerCapture(d.pointer)
      if (controlsRef.current) controlsRef.current.enabled = d.controlsEnabled
      releaseTimer = window.setTimeout(() => { overlayInteraction.current = false; releaseTimer = 0 }, 0)
      readout(''); schedule()
    }
    const cancelPointer = (e: PointerEvent) => { press = null; if (drag.current?.pointer === e.pointerId) finish() }
    const lostCapture = (e: PointerEvent) => { if (drag.current?.pointer === e.pointerId) finish() }
    const blur = () => { press = null; cursor.shift = false; finish(); schedule() }
    const point = (e: MouseEvent) => { cursor.x=e.clientX; cursor.y=e.clientY; cursor.shift=e.shiftKey; cursor.known=true }
    // Capture grip presses ahead of crop faces and the workspace picker, even
    // when a transparent crop plane is closer to the camera than the grip.
    const down = (event: PointerEvent) => {
      suppressGripClick = false
      press = null
      if (event.button !== 0 || !event.isPrimary || (event.metaKey && event.shiftKey) || inViewCube(event)) return
      if (store.getState().tool !== 'select') { press = [event.clientX, event.clientY]; return }
      if (!selected || drag.current || !handles.current.size) return
      setRay(event.clientX, event.clientY)
      const first = ray.intersectObjects([...handles.current.values()], false)[0]
      if (!first) return
      const grip = first.object.userData.grip as Grip
      const at = first.object.getWorldPosition(new Vector3())
      const { frame } = selected.plane
      const floor = !selected.window && grip !== 'height'
      const normal = floor ? frame.n : frame.v.clone().multiplyScalar(selected.wall.xDir[0]).addScaledVector(frame.u, -selected.wall.xDir[1])
      if (grip === 'height' && Math.abs(ray.ray.direction.dot(normal)) < .15) {
        normal.copy(ray.ray.direction).addScaledVector(frame.n, -ray.ray.direction.dot(frame.n)).normalize()
      }
      if (!intersectPlane(ray.ray, at, normal, maxRange, hit)) return
      event.stopImmediatePropagation()
      suppressGripClick = true
      point(event)
      const handle = first.object as Mesh<BufferGeometry, MeshBasicMaterial>
      handle.material.color.set(theme.selected)
      drag.current = { grip, selected, origin: at, normal, start: frame.toLocal(hit), pointer: event.pointerId, controlsEnabled: controlsRef.current?.enabled ?? true }
      clearTimeout(releaseTimer); releaseTimer = 0
      overlayInteraction.current = true
      if (controlsRef.current) controlsRef.current.enabled = false
      gesture.cancel = finish
      try { canvas.setPointerCapture(event.pointerId) } catch { finish() }
    }
    const up = (e: PointerEvent) => {
      if (drag.current?.pointer !== e.pointerId) return
      point(e); now()
      const commit = candidate.current
      finish()
      if (commit) queue(commit)
    }
    const move = (e: PointerEvent) => {
      if ((!drag.current && store.getState().tool === 'select') || (drag.current && e.pointerId !== drag.current.pointer)) return
      if (press && Math.hypot(e.clientX - press[0], e.clientY - press[1]) > 4) press = null
      point(e); schedule()
    }
    const leave = () => { press = null; if (!drag.current) { cursor.known = false; hoverWall(null); readout(''); schedule() } }
    const click = (e: MouseEvent) => {
      if (suppressGripClick) { e.stopImmediatePropagation(); return }
      const start = press
      press = null
      if (!start || e.button || overlayInteraction.current || store.getState().tool === 'select' ||
          (e.metaKey && e.shiftKey) || inViewCube(e) || Math.hypot(e.clientX - start[0], e.clientY - start[1]) > 4) return
      point(e); commitTool()
    }
    const shift = (e: KeyboardEvent) => {
      if (e.key === 'Shift') { cursor.shift = e.shiftKey; schedule() }
    }
    const key = (e: KeyboardEvent) => {
      if (e.key === 'Shift') { shift(e); return }
      const s = store.getState()
      const activePlane = isHosted(s.tool) ? s.host?.plane : s.plane
      if (e.defaultPrevented || e.ctrlKey || e.metaKey || e.altKey || modalDialogOpen() || (e.target as HTMLElement)?.closest('input,textarea,select,[contenteditable]')) return
      // An open popover or menu owns the keys: no typing, Tab or Enter reaches the draft behind it.
      if (uiStore.getState().popover || (e.target as HTMLElement)?.closest?.('.pop,[role="menu"],[role="dialog"]')) return
      if (e.key === 'Enter' && ((s.tool === 'room' && s.roomMode === 'detect') || (s.tool === 'gable-roof' && s.gableRect))) {
        e.preventDefault(); cursor.shift = e.shiftKey; commitTool(true); return
      }
      if ((!isWall(s.tool) && !isHosted(s.tool)) || (!s.start && !s.host) || !activePlane) return
      if (e.key === 'Enter') { cursor.shift = e.shiftKey; commitTool() }
      else if (e.key === 'Backspace') store.setState({ buffer: s.buffer.slice(0,-1) })
      else if (/^[0-9.mMcC]$/.test(e.key)) store.setState({ buffer: s.buffer + e.key.toLowerCase() })
      else if (e.key === 'Tab') {
        const fields: Dimension[] = isWall(s.tool) ? ['length','thickness','height'] : ['offset','width','height','sill']
        if (s.buffer) {
          const value = parseDimension(s.buffer, activePlane.frame.m)
          const valid = s.field === 'sill' || s.field === 'offset' ? value >= 0 : value > 0
          if (!Number.isFinite(value) || !valid) { e.preventDefault(); return }
          if (s.field === 'length' || s.field === 'offset') store.setState({ locked: value })
          else store.setState({ defaults: { ...s.defaults, [s.tool === 'place-door' ? ({ height: 'doorHeight', width: 'doorWidth', sill: 'doorSill', thickness: 'thickness' } as const)[s.field] : s.field === 'height' && s.tool === 'place-window' ? 'windowHeight' : s.field]: value * activePlane.frame.m } })
        }
        store.setState({ field: fields[(fields.indexOf(s.field) + (e.shiftKey ? fields.length-1 : 1))%fields.length], buffer: '' })
      } else return
      e.preventDefault(); schedule()
    }
    repaint.current = schedule
    const unsub = store.subscribe(schedule)
    schedule()
    canvas.addEventListener('pointermove', move); canvas.addEventListener('pointerleave', leave)
    canvas.addEventListener('pointerdown', down, true); canvas.addEventListener('click', click, true); canvas.addEventListener('pointerup', up)
    canvas.addEventListener('pointercancel', cancelPointer); canvas.addEventListener('lostpointercapture', lostCapture)
    window.addEventListener('blur', blur); window.addEventListener('keydown', key); window.addEventListener('keyup', shift)
    return () => {
      finish()
      if (releaseTimer) { clearTimeout(releaseTimer); overlayInteraction.current = false }
      alive = false
      repaint.current = () => {}
      unsub(); cancelAnimationFrame(raf); if (ghostObject) ghostObject.visible = false
      if (axisObject) axisObject.visible = false
      if (markerGroup) markerGroup.visible = false
      invalidate()
      canvas.removeEventListener('pointermove', move); canvas.removeEventListener('pointerleave', leave)
      canvas.removeEventListener('pointerdown', down, true); canvas.removeEventListener('click', click, true); canvas.removeEventListener('pointerup', up)
      canvas.removeEventListener('pointercancel', cancelPointer); canvas.removeEventListener('lostpointercapture', lostCapture)
      window.removeEventListener('blur', blur); window.removeEventListener('keydown', key); window.removeEventListener('keyup', shift)
    }
  }, [busy, camera, clippingPlanes, compare, controlsRef, eligible, gl, invalidate, meshes, model, overlayInteraction, plane, resources, selected])

  const grips: [Grip, Vector3][] = []
  if (selected && selected.wall.revision === BigInt(model.revision ?? 0) && tool === 'select' && eligible && !compare && !busy && model.sceneStatus?.kind === 'current') {
    const { wall, window: w, plane: { frame } } = selected
    const grip = (name: Grip, x: number, z: number) => grips.push([name, frame.toViewer(wallPoint(wall,x,z))])
    if (w) {
      grip('move', w.offsetAlongWall+w.width/2, w.sillHeight+w.height/2)
      grip('width', w.offsetAlongWall+w.width, w.sillHeight+w.height/2)
      grip('height', w.offsetAlongWall+w.width/2, w.sillHeight+w.height)
    } else { grip('start',0,0); grip('end',wall.length,0); grip('height',wall.length/2,wall.height) }
  }
  return <>
    {plane && tool !== 'select' && !isPick(tool) && show && <group matrixAutoUpdate={false} matrix={plane.frame.matrix}>
      <group position={[plane.layout.x,plane.layout.y,0]}>
        <gridHelper args={[plane.layout.size, 400, theme.line, theme.line]} rotation={[Math.PI/2,0,0]} raycast={ignore} />
        <mesh raycast={ignore}><planeGeometry args={[plane.layout.size,plane.layout.size]} />
          <meshBasicMaterial color={theme.ink} transparent opacity={theme.workplaneOpacity} side={DoubleSide} depthWrite={false} /></mesh>
      </group>
    </group>}
    {plane && room && room.revision === (model.revision ?? 0) && room.storey === storey && <RoomPreview room={room} frame={plane.frame} />}
    {plane && gable && <GablePreview plan={gable} frame={plane.frame} eave={shell.eaveZ} pitch={shell.gablePitch} />}
    {plane && points.length > 1 && <Line points={points.map(p => plane.frame.toViewer([...p, 0]))} color={theme.ink} lineWidth={theme.stroke} dashed dashSize={.16} gapSize={.1} raycast={ignore} />}
    <group ref={ghost} visible={false}><mesh geometry={box} raycast={ignore} renderOrder={1000}>
      <meshBasicMaterial ref={fill} transparent opacity={theme.previewOpacity} depthWrite={false} />
      <Edges ref={previewEdges} color={theme.ink} lineWidth={theme.stroke} dashed dashSize={.08} gapSize={.05} raycast={ignore} />
    </mesh></group>
    <group ref={markers} visible={false}>
      {['start','end'].map(key => <group key={key}>
        <ScreenSizer><Billboard><mesh raycast={ignore} renderOrder={1001}>
          <planeGeometry args={[8, 8]} /><meshBasicMaterial color={theme.paper} depthTest={false} depthWrite={false} />
          <Edges color={theme.ink} depthTest={false} renderOrder={1002} />
        </mesh></Billboard></ScreenSizer>
        {key === 'end' && <Html style={{ pointerEvents: 'none' }}><span hidden ref={dimensionLabel}
          className="ml-2 whitespace-nowrap border border-ink bg-paper px-1 type-data text-ink" /></Html>}
      </group>)}
    </group>
    <mesh ref={axis} geometry={box} visible={false} raycast={ignore}><meshBasicMaterial color={theme.ink} depthWrite={false}/></mesh>
    {grips.map(([name, at]) => <ScreenSizer key={name} position={at} scale={1}>
      <Billboard><mesh name={`Authoring ${name} grip`} renderOrder={1002} userData={{ grip: name }} ref={mesh => { if (mesh) handles.current.set(name, mesh); else handles.current.delete(name) }}>
        <planeGeometry args={[8,8]}/><meshBasicMaterial color={theme.paper} depthTest={false} depthWrite={false}/>
        <Edges color={theme.ink} depthTest={false} renderOrder={1003} />
      </mesh></Billboard>
    </ScreenSizer>)}
  </>
}

function hatch(color: string) {
  const canvas = document.createElement('canvas')
  canvas.width = canvas.height = 32
  const context = canvas.getContext('2d')
  if (context) {
    context.strokeStyle = color; context.globalAlpha = .55; context.lineWidth = 3
    context.beginPath(); context.moveTo(0, 32); context.lineTo(32, 0); context.moveTo(-8, 8); context.lineTo(8, -8); context.moveTo(24, 40); context.lineTo(40, 24); context.stroke()
  }
  const texture = new CanvasTexture(canvas)
  texture.wrapS = texture.wrapT = RepeatWrapping
  texture.repeat.set(2.5, 2.5)
  texture.anisotropy = 8
  return texture
}
/** A detected room: hatched fill, dashed outline and an area label at its centroid. */
function RoomPreview({ room, frame }: { room: DetectedRoom; frame: Frame }) {
  const color = theme.ink
  const texture = useMemo(() => hatch(color), [color])
  useEffect(() => () => texture.dispose(), [texture])
  const shape = useMemo(() => new Shape(room.outline.map(p => new Vector2(p[0] * frame.m, p[1] * frame.m))), [room, frame])
  const outline = useMemo(() => [...room.outline, room.outline[0]].map(p => [p[0] * frame.m, p[1] * frame.m, .02] as [number, number, number]), [room, frame])
  const center = centroid(room.outline), label = roomLabel(room.area, room.wallIds.length, room.recommendedHeight, frame.m)
  return <group matrixAutoUpdate={false} matrix={frame.matrix}>
    <mesh raycast={ignore} position={[0, 0, .015]} renderOrder={999}>
      <shapeGeometry args={[shape]} />
      <meshBasicMaterial map={texture} transparent depthWrite={false} depthTest={false} side={DoubleSide} />
    </mesh>
    <Line points={outline} color={color} lineWidth={theme.stroke} dashed dashSize={.18} gapSize={.1} raycast={ignore} depthTest={false} renderOrder={1000} />
    <Html position={[center[0] * frame.m, center[1] * frame.m, .02]} center zIndexRange={[20, 0]} style={{ pointerEvents: 'none' }}>
      <div className="room-preview-label" data-room-preview><b>{label.title}</b><span>{label.detail}</span></div>
    </Html>
  </group>
}
/** The gable roof to be created, as an ink wireframe: eaves, ridge and the four rafters at the hips of each slope. */
function GablePreview({ plan, frame, eave, pitch }: { plan: GablePlan; frame: Frame; eave: number; pitch: number }) {
  const color = theme.ink
  const segments = useMemo(() => {
    const dx = plan.ridgeEnd[0] - plan.ridgeStart[0], dy = plan.ridgeEnd[1] - plan.ridgeStart[1], l = Math.hypot(dx, dy), half = plan.span / 2
    const n = [-dy / l * half, dx / l * half], z = eave, ridge = eave + half * frame.m * Math.tan(pitch * Math.PI / 180)
    const at = (p: XY, side: number, h: number): [number, number, number] => [(p[0] + n[0] * side) * frame.m, (p[1] + n[1] * side) * frame.m, h]
    const a = at(plan.ridgeStart, 1, z), b = at(plan.ridgeEnd, 1, z), c = at(plan.ridgeEnd, -1, z), d = at(plan.ridgeStart, -1, z)
    const r0 = at(plan.ridgeStart, 0, ridge), r1 = at(plan.ridgeEnd, 0, ridge)
    return [a, b, b, c, c, d, d, a, r0, r1, a, r0, d, r0, b, r1, c, r1]
  }, [plan, frame, eave, pitch])
  return <group matrixAutoUpdate={false} matrix={frame.matrix}>
    <Line points={segments} segments color={color} lineWidth={theme.stroke} dashed dashSize={.16} gapSize={.1} raycast={ignore} depthTest={false} renderOrder={1000} />
  </group>
}
