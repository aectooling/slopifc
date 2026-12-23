import { useFrame, useThree } from '@react-three/fiber'
import { useEffect, useMemo, useRef, type RefObject } from 'react'
import { type Box3, Euler, type Group, type Plane, Raycaster, Vector2, Vector3 } from 'three'
import type { OrbitControls } from 'three-stdlib'
import { miniMapLevelOptions, subscribeMiniMapJump } from '../lib/minimap'
import { modalDialogOpen } from '../lib/modal'
import { sceneTheme as theme } from '../lib/scene-theme'
import {
  clampWalkPitch,
  clearestWalkHeading,
  flyDirection,
  flyRungFor,
  glideSeconds,
  WALK_DRAG_SENSITIVITY,
  WALK_EYE_HEIGHT,
  WALK_MOUSE_SENSITIVITY,
  WALK_STEP_HEIGHT,
  walkDirection,
  walkInput,
  type WalkGait,
} from '../lib/walk-navigation'
import { createWalkScene } from '../lib/walk-scene'
import { canWalk, useViewerStore, viewerStore } from '../stores/viewer-store'
import { changeSpeed, currentSpeed, walkActions, walkStore, walkTip } from '../stores/walk-store'
import type { ViewerModel } from '../types'

const MOVE_KEYS = new Set(['KeyW', 'KeyA', 'KeyS', 'KeyD', 'KeyQ', 'KeyE'])
const ORBIT_MIN_SPEED = 2.4
const ORBIT_MAX_SPEED = 40
/** Flying to a surface stops this far short of it. */
const STAND_OFF = 2
/** A press that travels less than this is a click. */
const CLICK_SLOP = 5
const CENTRE = new Vector2(0, 0)
const UP = new Vector3(0, 1, 0)

function isInteractiveKeyboardTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false
  return target.isContentEditable || target.closest('input, textarea, select, button, a, [role="listbox"], [role="combobox"], [role="menu"]') !== null
}

type Glide = { from: Vector3; to: Vector3; yaw?: [number, number]; pitch?: [number, number]; started: number | null; seconds: number }
type Press = { id: number; startX: number; startY: number; x: number; y: number; moved: boolean; touch: boolean }

/**
 * Walk and Fly: mouse or drag to look, WASD to move, a click to go to what
 * is under the crosshair. On foot, geometry blocks walls and edges; in the air nothing does.
 * In the other tools the same keys pan the orbit camera.
 */
export default function WalkController({ models, clippingPlanes, exploded, sceneBounds, controlsRef }: {
  models: readonly Pick<ViewerModel, 'model' | 'visible'>[]
  clippingPlanes: readonly Plane[]
  exploded: boolean
  sceneBounds: Box3 | null
  controlsRef: RefObject<OrbitControls | null>
}) {
  const walking = useViewerStore(state => state.tool === 'walk')
  const { camera, gl, invalidate } = useThree()
  const scene = useMemo(() => createWalkScene(models, clippingPlanes, exploded), [clippingPlanes, exploded, models])
  const live = useRef({ scene, sceneBounds, walking })
  live.current = { scene, sceneBounds, walking }
  const marker = useRef<Group>(null)
  const was = useRef(false)
  const state = useRef({
    yaw: 0,
    pitch: 0,
    keys: new Set<string>(),
    velocity: new Vector3(),
    glide: null as Glide | null,
    landing: null as { at: Vector3; yaw?: number } | null,
    locked: false,
    freedAt: -Infinity,
    cursor: new Vector2(),
    press: null as Press | null,
    aimedAt: 0,
    /** How long the last aim took: in a large model, aiming waits until the view rests. */
    aimCost: 0,
    turnedAt: 0,
    aimTimer: 0,
    /** Q was the last key to move: it lands, also while its speed runs out. */
    descending: false,
    aimStale: true,
    flashUntil: 0,
  })

  useEffect(() => {
    if (sceneBounds) walkStore.setState({ sceneFlyRung: flyRungFor(sceneBounds.max.distanceTo(sceneBounds.min)) })
  }, [sceneBounds])

  const actions = useMemo(() => {
    const s = state.current
    const raycaster = new Raycaster()
    const height = () => {
      const bounds = live.current.sceneBounds
      return bounds ? bounds.max.y - bounds.min.y + 4 : 0
    }
    const feet = () => camera.position.y - WALK_EYE_HEIGHT
    const ray = (point: Vector2) => {
      camera.updateMatrixWorld()
      raycaster.setFromCamera(point, camera)
      return raycaster.ray
    }
    const far = () => {
      const bounds = live.current.sceneBounds
      return bounds ? bounds.max.distanceTo(bounds.min) + bounds.distanceToPoint(camera.position) + 1 : 1
    }

    /** Eases the eye to a place. A turn of the head on the way wins over the glide's own. */
    const glideTo = (to: Vector3, options: { yaw?: number; pitch?: number; seconds?: number } = {}) => {
      const calm = window.matchMedia('(prefers-reduced-motion: reduce)').matches
      const turn = options.yaw === undefined ? undefined : s.yaw + Math.atan2(Math.sin(options.yaw - s.yaw), Math.cos(options.yaw - s.yaw))
      s.velocity.set(0, 0, 0)
      s.glide = {
        from: camera.position.clone(), to, started: null,
        yaw: turn === undefined ? undefined : [s.yaw, turn],
        pitch: options.pitch === undefined ? undefined : [s.pitch, options.pitch],
        seconds: calm ? 0 : options.seconds ?? glideSeconds(camera.position.distanceTo(to)),
      }
      s.aimStale = true
      invalidate()
    }
    const eye = (floor: Vector3) => floor.clone().addScaledVector(UP, WALK_EYE_HEIGHT)

    /** Where a click at this point goes: `floor` on foot, `eye` always. */
    const destination = (point: Vector2, gait: WalkGait) => {
      const { origin, direction } = ray(point)
      const hit = live.current.scene.look(origin, direction, far())
      if (!hit) return null
      if (gait === 'fly') {
        if (hit.distance < STAND_OFF + 0.5) return null
        return { distance: hit.distance, floor: null, eye: origin.clone().addScaledVector(direction, hit.distance - STAND_OFF) }
      }
      const floor = live.current.scene.standAt(hit, direction, height())
      return floor && { distance: hit.distance, floor, eye: eye(floor) }
    }
    const go = (point: Vector2) => {
      if (s.glide) return
      const to = destination(point, walkStore.getState().gait)
      if (to) glideTo(to.eye)
    }

    /** Where Walk starts without a place pointed at: the ground floor under the view, else what it looks at. */
    const landingInView = () => {
      const { scene, sceneBounds } = live.current
      const target = controlsRef.current?.target
      if (!sceneBounds || !target) return null
      if (!sceneBounds.containsPoint(camera.position)) {
        const { models, activeModelId, explodeGap } = viewerStore.getState()
        const ground = miniMapLevelOptions(models, activeModelId, explodeGap)
          .reduce<number | null>((best, level) => best === null || Math.abs(level.elevation) < Math.abs(best) ? level.elevation : best, null)
        const at = ground === null ? null : scene.standNear(target.x, ground + 0.5, target.z, 1, 8)
        if (at) return at
      }
      const direction = target.clone().sub(camera.position).normalize()
      const hit = scene.look(camera.position, direction, far())
      const centre = sceneBounds.getCenter(new Vector3())
      return (hit && scene.standAt(hit, direction, height()))
        ?? scene.standNear(camera.position.x, camera.position.y, camera.position.z, height(), 1.5)
        ?? scene.standNear(target.x, target.y + 0.5, target.z, height(), 1.5)
        ?? scene.standNear(centre.x, sceneBounds.max.y + 1, centre.z, height(), 8)
    }

    // Browsers refuse for a moment after Esc; that is not a no.
    const refused = () => { if (performance.now() - s.freedAt > 1500) { walkStore.setState({ dragLook: true }); s.aimStale = true; invalidate() } }
    const lock = () => {
      if (!window.matchMedia('(hover: hover) and (pointer: fine)').matches) { walkStore.setState({ dragLook: true }); return }
      // Older browsers return nothing and fire pointerlockerror instead.
      try { void gl.domElement.requestPointerLock()?.catch(refused) } catch { refused() }
    }
    const land = () => {
      const { x, y, z } = camera.position
      const at = live.current.scene.standNear(x, y - WALK_EYE_HEIGHT + WALK_STEP_HEIGHT, z, Math.max(height(), y), 8) ?? landingInView()
      if (!at) return
      walkStore.setState({ gait: 'walk' })
      glideTo(eye(at))
    }
    const setGait = (gait: WalkGait) => {
      if (gait === walkStore.getState().gait) return
      if (gait === 'walk') { land(); return }
      walkStore.setState({ gait: 'fly' })
      glideTo(camera.position.clone().addScaledVector(UP, 1.2))
    }
    const goToElevation = (elevation: number) => {
      const { scene, sceneBounds } = live.current
      const { x, z } = camera.position
      const centre = sceneBounds?.getCenter(new Vector3())
      const at = scene.standNear(x, elevation + 0.5, z, 1, 8) ?? (centre && scene.standNear(centre.x, elevation + 0.5, centre.z, 1, 14))
      // A storey with nothing to stand on is still a height to see it from.
      walkStore.setState({ gait: at ? 'walk' : 'fly' })
      glideTo(at ? eye(at) : new Vector3(x, elevation + WALK_EYE_HEIGHT, z))
    }
    const enter = (from: 'pointer' | 'view') => {
      if (!canWalk(viewerStore.getState()) || live.current.scene.empty) return
      const at = (from === 'pointer' ? destination(s.cursor, 'walk')?.floor : null) ?? landingInView()
      if (!at) return
      s.landing = { at }
      s.freedAt = -Infinity
      walkStore.setState({ dragLook: false })
      viewerStore.getState().setTool('walk')
      document.querySelector<HTMLElement>('.frame-canvas')?.focus({ preventScroll: true })
      lock()
    }
    const turn = (dx: number, dy: number, rate: number) => {
      s.yaw -= dx * rate
      s.pitch = clampWalkPitch(s.pitch - dy * rate)
      if (s.glide) { s.glide.yaw = undefined; s.glide.pitch = undefined }
      s.turnedAt = performance.now()
      s.aimStale = true
      invalidate()
    }
    return { destination, enter, eye, feet, glideTo, go, goToElevation, landingInView, lock, refused, setGait, turn }
  }, [camera, controlsRef, gl, invalidate])

  useEffect(() => {
    const own = { enter: actions.enter, lock: actions.lock, setGait: actions.setGait, goToElevation: actions.goToElevation }
    Object.assign(walkActions, own)
    return () => { if (walkActions.enter === own.enter) Object.assign(walkActions, { enter: null, lock: null, setGait: null, goToElevation: null }) }
  }, [actions])

  useEffect(() => subscribeMiniMapJump(request => {
    const s = state.current
    const { scene, walking } = live.current
    if (!canWalk(viewerStore.getState())) return
    const at = scene.standNear(request.x, request.floorElevation + 1, request.z, 2, 2)
    if (!at) return
    const headings = scene.headings(at, s.yaw, 8)
    // Keep looking the same way unless that is into a wall.
    const yaw = headings[0]!.clearance >= 2 ? s.yaw : clearestWalkHeading(headings, s.yaw)
    walkStore.setState({ map: false, gait: 'walk' })
    if (walking) actions.glideTo(actions.eye(at), { yaw, pitch: 0 })
    else { s.landing = { at, yaw }; s.freedAt = -Infinity; walkStore.setState({ dragLook: false }); viewerStore.getState().setTool('walk') }
    document.querySelector<HTMLElement>('.frame-canvas')?.focus({ preventScroll: true })
    actions.lock()
  }), [actions])

  // Entering and leaving.
  useEffect(() => {
    const s = state.current
    const controls = controlsRef.current
    if (walking === was.current) return
    was.current = walking
    if (walking) {
      const rotation = new Euler().setFromQuaternion(camera.quaternion, 'YXZ')
      s.yaw = rotation.y
      s.pitch = clampWalkPitch(rotation.x)
      const at = s.landing?.at ?? actions.landingInView()
      const yaw = s.landing?.yaw
      s.landing = null
      if (!at) { viewerStore.getState().setTool('select'); return }
      if (controls) controls.enabled = false
      walkStore.setState({ gait: 'walk', map: false, boost: false, coach: window.matchMedia('(pointer: coarse)').matches })
      actions.glideTo(actions.eye(at), { pitch: 0, yaw, seconds: 0.6 })
      return
    }
    s.keys.clear()
    s.glide = null
    s.press = null
    s.velocity.set(0, 0, 0)
    walkStore.setState({ gait: 'walk', map: false, boost: false, coach: false })
    if (marker.current) marker.current.visible = false
    if (walkTip.current) walkTip.current.hidden = true
    if (document.pointerLockElement === gl.domElement) document.exitPointerLock()
    if (controls) {
      controls.target.copy(camera.position).addScaledVector(camera.getWorldDirection(new Vector3()), 5)
      controls.enabled = true
      controls.update()
    }
    invalidate()
  }, [actions, camera, controlsRef, gl, invalidate, walking])

  useEffect(() => {
    const canvas = gl.domElement
    const s = state.current
    const toView = (event: { clientX: number; clientY: number }) => {
      const box = canvas.getBoundingClientRect()
      return new Vector2((event.clientX - box.left) / box.width * 2 - 1, 1 - (event.clientY - box.top) / box.height * 2)
    }
    const onLockChange = () => {
      s.locked = document.pointerLockElement === canvas
      if (s.locked) { walkStore.setState({ dragLook: false }); walkStore.setState({ map: false }) }
      else { s.freedAt = performance.now(); s.keys.clear(); walkStore.setState({ boost: false }) }
      viewerStore.getState().setWalkPointerLocked(s.locked)
      s.aimStale = true
      invalidate()
    }
    const onMouseMove = (event: MouseEvent) => {
      if (s.locked && live.current.walking) actions.turn(event.movementX, event.movementY, WALK_MOUSE_SENSITIVITY)
    }
    const onPointerDown = (event: PointerEvent) => {
      if (!live.current.walking || !event.isPrimary) return
      if (walkStore.getState().coach) walkStore.setState({ coach: false })
      s.press = { id: event.pointerId, startX: event.clientX, startY: event.clientY, x: event.clientX, y: event.clientY, moved: false, touch: event.pointerType === 'touch' }
      if (!s.locked) try { canvas.setPointerCapture(event.pointerId) } catch { /* Synthetic pointers have no capture. */ }
    }
    const onPointerMove = (event: PointerEvent) => {
      if (event.pointerType !== 'touch' && !s.locked) {
        s.cursor.copy(toView(event))
        if (walkStore.getState().dragLook && live.current.walking) { s.turnedAt = performance.now(); s.aimStale = true; invalidate() }
      }
      const press = s.press
      if (!press || press.id !== event.pointerId || s.locked) return
      if (Math.hypot(event.clientX - press.startX, event.clientY - press.startY) > CLICK_SLOP) press.moved = true
      if (press.moved) actions.turn(event.clientX - press.x, event.clientY - press.y, WALK_DRAG_SENSITIVITY)
      press.x = event.clientX
      press.y = event.clientY
    }
    const onPointerUp = (event: PointerEvent) => {
      const press = s.press
      if (!press || press.id !== event.pointerId) return
      s.press = null
      if (press.moved || event.type !== 'pointerup' || event.button !== 0 || !live.current.walking) return
      if (s.locked) actions.go(CENTRE)
      else if (press.touch || walkStore.getState().dragLook) actions.go(toView(event))
      else actions.lock()
    }
    let wheel = 0
    const onWheel = (event: WheelEvent) => {
      if (!live.current.walking) return
      event.preventDefault()
      wheel += event.deltaMode === 1 ? event.deltaY * 30 : event.deltaY
      if (Math.abs(wheel) < 60) return
      changeSpeed(wheel < 0 ? 1 : -1)
      wheel = 0
      flash()
    }
    let flashing = 0
    const flash = () => {
      s.flashUntil = performance.now() + 900
      window.clearTimeout(flashing)
      flashing = window.setTimeout(() => { s.aimStale = true; invalidate() }, 950)
      s.aimStale = true
      invalidate()
    }
    const onKey = (event: KeyboardEvent) => {
      const down = event.type === 'keydown'
      if (event.key === 'Shift') {
        if (walkStore.getState().boost !== down) walkStore.setState({ boost: down })
        return
      }
      if (!MOVE_KEYS.has(event.code)) return
      if (!down) { s.keys.delete(event.code); s.aimStale = true; invalidate(); return }
      if (event.defaultPrevented || event.ctrlKey || event.metaKey || event.altKey || isInteractiveKeyboardTarget(event.target) || modalDialogOpen() || live.current.scene.empty) return
      event.preventDefault()
      s.keys.add(event.code)
      // E lifts off; from here nothing blocks the way.
      if (event.code === 'KeyE' && live.current.walking && walkStore.getState().gait === 'walk') { s.glide = null; walkStore.setState({ gait: 'fly' }) }
      invalidate()
    }
    const clear = () => { s.keys.clear(); walkStore.setState({ boost: false }) }

    canvas.addEventListener('pointerdown', onPointerDown)
    canvas.addEventListener('pointermove', onPointerMove)
    canvas.addEventListener('pointerup', onPointerUp)
    canvas.addEventListener('pointercancel', onPointerUp)
    canvas.addEventListener('wheel', onWheel, { passive: false })
    document.addEventListener('pointerlockchange', onLockChange)
    document.addEventListener('pointerlockerror', actions.refused)
    document.addEventListener('mousemove', onMouseMove)
    window.addEventListener('keydown', onKey)
    window.addEventListener('keyup', onKey)
    window.addEventListener('blur', clear)
    return () => {
      window.clearTimeout(flashing)
      window.clearTimeout(s.aimTimer)
      canvas.removeEventListener('pointerdown', onPointerDown)
      canvas.removeEventListener('pointermove', onPointerMove)
      canvas.removeEventListener('pointerup', onPointerUp)
      canvas.removeEventListener('pointercancel', onPointerUp)
      canvas.removeEventListener('wheel', onWheel)
      document.removeEventListener('pointerlockchange', onLockChange)
      document.removeEventListener('pointerlockerror', actions.refused)
      document.removeEventListener('mousemove', onMouseMove)
      window.removeEventListener('keydown', onKey)
      window.removeEventListener('keyup', onKey)
      window.removeEventListener('blur', clear)
    }
  }, [actions, gl, invalidate])

  /** The landing mark and the figure at the crosshair, while standing still. */
  const aim = (still: boolean) => {
    const s = state.current
    const now = performance.now()
    const mark = marker.current, tip = walkTip.current
    if (!still) { s.aimStale = true; if (mark) mark.visible = false }
    else if (s.aimStale) {
      // Each aim is a dozen rays: 20 a second while turning, or one at rest where they are slow.
      const slow = s.aimCost > 6
      const wait = (slow ? s.turnedAt + 120 : s.aimedAt + 50) - now
      if (wait > 0) {
        if (slow && mark) mark.visible = false
        if (slow && tip) tip.hidden = true
        window.clearTimeout(s.aimTimer)
        s.aimTimer = window.setTimeout(invalidate, wait)
        return
      }
    }
    const aiming = still && (s.locked || walkStore.getState().dragLook) && !walkStore.getState().map
    if (still && !s.aimStale) return
    s.aimStale = !still
    s.aimedAt = now
    const to = aiming && window.matchMedia('(hover: hover)').matches ? actions.destination(s.locked ? CENTRE : s.cursor, walkStore.getState().gait) : null
    if (aiming) s.aimCost = performance.now() - now
    if (mark) {
      mark.visible = !!to?.floor
      if (to?.floor) {
        mark.position.copy(to.floor)
        mark.position.y += 0.02
        mark.scale.setScalar(Math.max(0.8, camera.position.distanceTo(to.floor) * 0.035))
      }
    }
    if (tip) {
      const flash = now < s.flashUntil
      const text = flash ? `${currentSpeed(walkStore.getState())} m/s` : to && to.distance > 2.5 ? `${to.distance.toFixed(1)} m` : ''
      tip.hidden = !text
      tip.textContent = text
      const x = walkStore.getState().dragLook ? s.cursor.x : 0, y = walkStore.getState().dragLook ? s.cursor.y : 0
      tip.style.left = `${(x + 1) * 50}%`
      tip.style.top = `${(1 - y) * 50}%`
    }
  }

  useFrame((_, frameDelta) => {
    const s = state.current
    const delta = Math.min(frameDelta, 0.05)
    const input = walkInput(s.keys)
    const pressing = input.forward !== 0 || input.right !== 0 || input.vertical !== 0
    const store = walkStore.getState()
    if (!walking) {
      const controls = controlsRef.current
      if (!controls || !pressing) return
      const heading = camera.getWorldDirection(new Vector3()).setY(0)
      if (heading.lengthSq() < 1e-8) heading.set(0, 0, -1)
      else heading.normalize()
      const maximum = Math.max(ORBIT_MAX_SPEED, sceneBounds ? sceneBounds.max.distanceTo(sceneBounds.min) * 0.15 : 0)
      const speed = Math.min(maximum, Math.max(ORBIT_MIN_SPEED, camera.position.distanceTo(controls.target) * 0.75)) * (store.boost ? 3 : 1)
      const move = new Vector3(0, input.vertical, 0)
        .addScaledVector(heading, input.forward)
        .addScaledVector(heading.clone().cross(camera.up).normalize(), input.right)
        .multiplyScalar(speed * delta)
      camera.position.add(move)
      controls.target.add(move)
      controls.update()
      invalidate()
      return
    }

    if (s.glide) {
      const glide = s.glide
      // By the clock: a slow frame rate must not stretch it, and an idle view's first delta must not skip it.
      const now = performance.now()
      glide.started ??= now
      const t = glide.seconds > 0 ? Math.min(1, (now - glide.started) / 1000 / glide.seconds) : 1
      const eased = 1 - (1 - t) ** 3
      camera.position.lerpVectors(glide.from, glide.to, eased)
      if (glide.yaw) s.yaw = glide.yaw[0] + (glide.yaw[1] - glide.yaw[0]) * eased
      if (glide.pitch) s.pitch = glide.pitch[0] + (glide.pitch[1] - glide.pitch[0]) * eased
      if (t === 1) s.glide = null
    } else {
      const speed = currentSpeed(store)
      const level = walkDirection(s.yaw, { ...input, vertical: 0 })
      const want = store.gait === 'fly' ? flyDirection(s.yaw, s.pitch, input) : { x: level.x, y: 0, z: level.z }
      // A short ease in and out, so high speeds start and stop without a jolt.
      s.velocity.lerp(new Vector3(want.x, want.y, want.z).multiplyScalar(speed), 1 - Math.exp(-delta / 0.07))
      if (!pressing && s.velocity.lengthSq() < 0.01) s.velocity.set(0, 0, 0)
      if (pressing) s.descending = input.vertical < 0
      if (s.velocity.lengthSq() > 0) {
        if (store.gait === 'fly') {
          const before = actions.feet()
          camera.position.addScaledVector(s.velocity, delta)
          if (sceneBounds) camera.position.y = Math.max(sceneBounds.min.y + 0.3, camera.position.y)
          // Q sets you down on the first floor it meets.
          if (s.descending) {
            const top = before + 0.02
            const floor = scene.floorBelow(camera.position.x, top, camera.position.z, Math.max(0.05, top - actions.feet()))
            if (floor !== null) {
              camera.position.y = floor + WALK_EYE_HEIGHT
              s.velocity.set(0, 0, 0)
              walkStore.setState({ gait: 'walk' })
            }
          }
        } else {
          const feet = camera.position.clone().setY(actions.feet())
          if (scene.walk(feet, { x: s.velocity.x * delta, z: s.velocity.z * delta })) camera.position.set(feet.x, feet.y + WALK_EYE_HEIGHT, feet.z)
          else s.velocity.set(0, 0, 0)
        }
      }
    }
    camera.rotation.set(s.pitch, s.yaw, 0, 'YXZ')
    camera.updateMatrixWorld()
    const still = !s.glide && !pressing && s.velocity.lengthSq() === 0
    if (!still) invalidate()
    aim(still)
  })

  return <group ref={marker} visible={false} rotation-x={-Math.PI / 2} raycast={() => {}}>
    <mesh rotation-z={Math.PI / 4} raycast={() => {}} renderOrder={90}>
      <circleGeometry args={[0.42, 4]} />
      <meshBasicMaterial color={theme.selected} transparent opacity={0.55} depthTest={false} toneMapped={false} />
    </mesh>
    <mesh rotation-z={Math.PI / 4} raycast={() => {}} renderOrder={91}>
      <ringGeometry args={[0.42, 0.5, 4]} />
      <meshBasicMaterial color={theme.ink} transparent depthTest={false} toneMapped={false} />
    </mesh>
  </group>
}
