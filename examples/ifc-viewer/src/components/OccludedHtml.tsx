import { Html, ScreenSizer } from '@react-three/drei'
import { useFrame, useThree } from '@react-three/fiber'
import {
  DoubleSide,
  Matrix4,
  MeshBasicMaterial,
  PlaneGeometry,
  type Mesh,
  type Object3D,
  type WebGLRenderer,
} from 'three'
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ComponentProps,
  type ReactNode,
} from 'react'
import {
  claimLabelProbeBudget,
  INITIAL_LABEL_OCCLUSION_STATE,
  labelProbeSamplesVisible,
  nextLabelOcclusionState,
  type LabelOcclusionState,
  type LabelProbeBudget,
} from '../lib/label-occlusion'

const QUERY_RENDER_ORDER = 900
const DEFAULT_PROBE_SIZE: [number, number] = [24, 24]
const MATRIX_EPSILON = 1e-9
const PROBE_PIXEL_SIZE = 4
const CAMERA_SETTLE_MS = 80
const MAX_QUERY_POLL_ATTEMPTS = 30
const PROBE_OFFSETS = [
  [0, 0],
  [-0.4, -0.4],
  [0.4, -0.4],
  [-0.4, 0.4],
  [0.4, 0.4],
] as const
const PROBE_GEOMETRY = new PlaneGeometry(1, 1)
const PROBE_MATERIAL = new MeshBasicMaterial({
  colorWrite: false,
  depthTest: true,
  depthWrite: false,
  polygonOffset: true,
  polygonOffsetFactor: -1,
  polygonOffsetUnits: -1,
  side: DoubleSide,
  toneMapped: false,
})
const PROBE_BUDGETS = new WeakMap<WebGLRenderer, LabelProbeBudget>()

function claimProbeDraws(renderer: WebGLRenderer, count: number): boolean {
  let budget = PROBE_BUDGETS.get(renderer)
  if (budget === undefined) {
    budget = { frame: -1, remaining: 0 }
    PROBE_BUDGETS.set(renderer, budget)
  }
  return claimLabelProbeBudget(budget, renderer.info.render.frame, count)
}

type OccludedHtmlProps = Omit<HtmlProps, 'children' | 'position'> & {
  children: ReactNode
  occlusionKey: unknown
  position: NonNullable<HtmlProps['position']>
  probeInset?: number
  /** Drawn in a layer under every tag (z-index 10 to 0), shown and hidden with the label. */
  under?: ReactNode
}

type HtmlProps = ComponentProps<typeof Html>

function webgl2Context(renderer: WebGLRenderer): WebGL2RenderingContext | null {
  const context = renderer.getContext()
  return 'createQuery' in context ? context as WebGL2RenderingContext : null
}

function matrixChanged(current: Matrix4, previous: Matrix4): boolean {
  for (let index = 0; index < 16; index++) {
    if (Math.abs((current.elements[index] ?? 0) - (previous.elements[index] ?? 0)) > MATRIX_EPSILON) {
      previous.copy(current)
      return true
    }
  }
  return false
}

export function OccludedHtml({
  children,
  occlusionKey,
  position,
  probeInset = 0.75,
  style,
  under,
  ...htmlProps
}: OccludedHtmlProps) {
  const invalidate = useThree((state) => state.invalidate)
  const size = useThree((state) => state.size)
  const contentRef = useRef<HTMLDivElement>(null)
  const probeGroupRef = useRef<Object3D>(null)
  const probeRefs = useRef<(Mesh | null)[]>(PROBE_OFFSETS.map(() => null))
  const queryRefs = useRef<(WebGLQuery | null)[]>(PROBE_OFFSETS.map(() => null))
  const queryContextRef = useRef<WebGL2RenderingContext | null>(null)
  const queryOpenRefs = useRef(PROBE_OFFSETS.map(() => false))
  const queryArmedRefs = useRef(PROBE_OFFSETS.map(() => false))
  const queryResultRefs = useRef<(boolean | null)[]>(PROBE_OFFSETS.map(() => null))
  const querySupportedRef = useRef<boolean | null>(null)
  const pollRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined)
  const settleRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined)
  const dirtyRef = useRef(true)
  const cameraWorldRef = useRef(new Matrix4().makeScale(0, 0, 0))
  const cameraProjectionRef = useRef(new Matrix4().makeScale(0, 0, 0))
  const lastCameraChangeAtRef = useRef(Number.NEGATIVE_INFINITY)
  const stateRef = useRef<LabelOcclusionState>(INITIAL_LABEL_OCCLUSION_STATE)
  const [probeSize, setProbeSize] = useState(DEFAULT_PROBE_SIZE)
  const labelVisibility = style?.visibility
  const labelPointerEvents = style?.pointerEvents

  const underRef = useRef<HTMLDivElement>(null)
  const syncVisibility = useCallback(() => {
    const { hidden } = stateRef.current
    for (const element of [contentRef.current, underRef.current]) {
      if (!element) continue
      element.style.visibility = hidden ? 'hidden' : labelVisibility ?? ''
      element.style.pointerEvents = hidden ? 'none' : labelPointerEvents ?? ''
    }
  }, [labelPointerEvents, labelVisibility])
  const bindUnder = useCallback((element: HTMLDivElement | null) => {
    underRef.current = element
    syncVisibility()
  }, [syncVisibility])
  const bindContent = useCallback((element: HTMLDivElement | null) => {
    contentRef.current = element
    syncVisibility()
  }, [syncVisibility])

  const setProbeVisible = useCallback((index: number, visible: boolean) => {
    const probe = probeRefs.current[index]
    if (probe !== null) probe.visible = visible
  }, [])

  const applySample = useCallback((sampleVisible: boolean) => {
    const next = nextLabelOcclusionState(stateRef.current, sampleVisible)
    if (next === stateRef.current) return
    const visibilityChanged = next.hidden !== stateRef.current.hidden
    stateRef.current = next
    // Visibility affects the HTML overlay. Publishing it through React Three
    // Fiber would also invalidate the mesh render after every completed probe.
    if (visibilityChanged) syncVisibility()
    if (!sampleVisible && !next.hidden) {
      dirtyRef.current = true
      invalidate()
    }
  }, [invalidate, syncVisibility])

  const abandonQuery = useCallback(() => {
    clearTimeout(pollRef.current); pollRef.current = undefined
    const context = queryContextRef.current
    for (let index = 0; index < PROBE_OFFSETS.length; index++) {
      const query = queryRefs.current[index]
      if (context && query && !queryOpenRefs.current[index]) {
        try {
          context.deleteQuery(query)
        } catch {
          // Context loss makes outstanding query objects unusable.
        }
      }
      queryRefs.current[index] = null
      queryOpenRefs.current[index] = false
      queryArmedRefs.current[index] = false
      queryResultRefs.current[index] = null
      setProbeVisible(index, false)
    }
    queryContextRef.current = null
  }, [setProbeVisible])

  useLayoutEffect(() => {
    const element = contentRef.current
    if (!element) return

    const measure = () => {
      const bounds = element.getBoundingClientRect()
      if (bounds.width <= 0 || bounds.height <= 0) return
      setProbeSize((current) => (
        Math.abs(current[0] - bounds.width) < 0.5
        && Math.abs(current[1] - bounds.height) < 0.5
      ) ? current : [bounds.width, bounds.height])
    }
    measure()
    if (typeof ResizeObserver === 'undefined') return
    const observer = new ResizeObserver(measure)
    observer.observe(element)
    return () => observer.disconnect()
  }, [children])

  useLayoutEffect(() => {
    dirtyRef.current = true
    invalidate()
  }, [invalidate, occlusionKey, position, probeSize, size.height, size.width])

  useEffect(() => () => {
    clearTimeout(settleRef.current)
    abandonQuery()
  }, [abandonQuery])

  // Query availability is a CPU poll. Re-rendering the whole model just to
  // poll it keeps slow GPUs busy and lets unrelated DOM edits inherit that work.
  const pollAttemptsRef = useRef(0)
  const schedulePoll = useCallback(() => {
    if (pollRef.current !== undefined) return
    pollAttemptsRef.current = 0
    const poll = () => {
      pollRef.current = undefined
      const context = queryContextRef.current
      if (!context) return
      try {
        for (let index = 0; index < PROBE_OFFSETS.length; index++) {
          const query = queryRefs.current[index]
          if (!query || queryOpenRefs.current[index]) continue
          if (!context.getQueryParameter(query, context.QUERY_RESULT_AVAILABLE)) continue
          queryResultRefs.current[index] = Boolean(context.getQueryParameter(query, context.QUERY_RESULT))
          context.deleteQuery(query); queryRefs.current[index] = null
        }
        if (queryRefs.current.some(query => query !== null)) {
          pollAttemptsRef.current++
          if (pollAttemptsRef.current >= MAX_QUERY_POLL_ATTEMPTS) {
            // Abandon unresolved idle queries rather than leaking WebGLQuery objects and polling forever,
            // and re-arm so the next interaction / invalidation retries cleanly.
            abandonQuery()
            dirtyRef.current = true
            return
          }
          if (pollAttemptsRef.current === 1) context.flush()
          pollRef.current = setTimeout(poll, 16)
          return
        }
        if (queryResultRefs.current.every(result => result !== null)) {
          const visible = labelProbeSamplesVisible(queryResultRefs.current as boolean[])
          queryResultRefs.current = PROBE_OFFSETS.map(() => null)
          queryContextRef.current = null
          if (dirtyRef.current) invalidate()
          else applySample(visible)
        }
      } catch { querySupportedRef.current = false; abandonQuery(); applySample(true) }
    }
    pollRef.current = setTimeout(poll, 16)
  }, [abandonQuery, applySample, invalidate])


  useFrame(({ camera, gl }) => {
    camera.updateMatrixWorld()
    probeGroupRef.current?.quaternion.copy(camera.quaternion)
    const worldChanged = matrixChanged(camera.matrixWorld, cameraWorldRef.current)
    const projectionChanged = matrixChanged(camera.projectionMatrix, cameraProjectionRef.current)
    if (worldChanged || projectionChanged) {
      dirtyRef.current = true
      lastCameraChangeAtRef.current = performance.now()
      clearTimeout(settleRef.current)
      settleRef.current = undefined
    }

    const context = webgl2Context(gl)
    if (context === null) {
      if (querySupportedRef.current !== false) {
        querySupportedRef.current = false
        abandonQuery()
        applySample(true)
      }
      return
    }
    querySupportedRef.current ??= true

    const queryPending = queryRefs.current.some((query) => query !== null)
    const partialResult = queryResultRefs.current.some((result) => result !== null)
    if (dirtyRef.current && !queryPending && !partialResult && querySupportedRef.current) {
      const remaining = CAMERA_SETTLE_MS - (performance.now() - lastCameraChangeAtRef.current)
      if (remaining > 0) {
        // A sleeping canvas needs one wake at the end of the settle period.
        // Orbit and other interactive changes still invalidate independently.
        settleRef.current ??= setTimeout(() => {
          settleRef.current = undefined
          invalidate()
        }, remaining)
        return
      }
      clearTimeout(settleRef.current)
      settleRef.current = undefined
      if (!claimProbeDraws(gl, PROBE_OFFSETS.length)) {
        invalidate()
        return
      }
      dirtyRef.current = false
      queryArmedRefs.current.fill(true)
      for (let index = 0; index < PROBE_OFFSETS.length; index++) {
        setProbeVisible(index, true)
      }
    }
  })

  const beginQuery = useCallback((index: number, renderer: WebGLRenderer) => {
    if (!queryArmedRefs.current[index] || queryRefs.current[index] !== null) return
    queryArmedRefs.current[index] = false
    const context = webgl2Context(renderer)
    if (context === null) {
      querySupportedRef.current = false
      setProbeVisible(index, false)
      applySample(true)
      return
    }
    try {
      const query = context.createQuery()
      if (query === null) {
        querySupportedRef.current = false
        setProbeVisible(index, false)
        applySample(true)
        return
      }
      context.beginQuery(context.ANY_SAMPLES_PASSED_CONSERVATIVE, query)
      queryRefs.current[index] = query
      queryContextRef.current = context
      queryOpenRefs.current[index] = true
    } catch {
      querySupportedRef.current = false
      abandonQuery()
      applySample(true)
    }
  }, [abandonQuery, applySample, setProbeVisible])

  const endQuery = useCallback((index: number, renderer: WebGLRenderer) => {
    if (!queryOpenRefs.current[index]) return
    const context = webgl2Context(renderer)
    try {
      context?.endQuery(context.ANY_SAMPLES_PASSED_CONSERVATIVE)
      queryOpenRefs.current[index] = false
      setProbeVisible(index, false)
      // Under frameloop="demand", flush once after the last probe so ANGLE retires the queries.
      if (context && index === PROBE_OFFSETS.length - 1) context.flush()
      schedulePoll()
    } catch {
      querySupportedRef.current = false
      abandonQuery()
      applySample(true)
    }
  }, [abandonQuery, applySample, schedulePoll, setProbeVisible])

  const safeInset = Math.min(1, Math.max(0.2, probeInset))

  return <group position={position}>
    <ScreenSizer ref={probeGroupRef} scale={1}>
      {PROBE_OFFSETS.map(([offsetX, offsetY], index) => <mesh
        key={index}
        ref={(probe) => { probeRefs.current[index] = probe }}
        geometry={PROBE_GEOMETRY}
        material={PROBE_MATERIAL}
        dispose={null}
        visible={false}
        position={[
          probeSize[0] * safeInset * offsetX,
          probeSize[1] * safeInset * offsetY,
          0,
        ]}
        scale={[PROBE_PIXEL_SIZE, PROBE_PIXEL_SIZE, 1]}
        renderOrder={QUERY_RENDER_ORDER}
        frustumCulled={false}
        raycast={() => {}}
        onBeforeRender={(renderer) => beginQuery(index, renderer)}
        onAfterRender={(renderer) => endQuery(index, renderer)}
      />)}
    </ScreenSizer>
    <Html
      {...htmlProps}
      ref={bindContent}
      position={[0, 0, 0]}
      style={style}
    >{children}</Html>
    {under && <Html
      {...htmlProps}
      ref={bindUnder}
      position={[0, 0, 0]}
      zIndexRange={[10, 0]}
      style={style}
    >{under}</Html>}
  </group>
}
