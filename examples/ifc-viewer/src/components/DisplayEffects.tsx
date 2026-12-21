import { sceneTheme as theme } from '../lib/scene-theme'
import { useFrame, useThree } from '@react-three/fiber'
import { useLayoutEffect, useMemo, useRef } from 'react'
import {
  AlwaysDepth,
  Color,
  DepthFormat,
  DepthTexture,
  FloatType,
  LinearFilter,
  NearestFilter,
  Object3D,
  OrthographicCamera,
  Plane,
  UnsignedByteType,
  Vector2,
  WebGLRenderTarget,
  type Camera,
  type Mesh,
  type Scene,
  type WebGLRenderer,
} from 'three'
import { FXAAPass } from 'three/examples/jsm/postprocessing/FXAAPass.js'
import { OutputPass } from 'three/examples/jsm/postprocessing/OutputPass.js'
import { ShaderPass } from 'three/examples/jsm/postprocessing/ShaderPass.js'

// The edge pass runs at the canvas pixel ratio, which R3F caps at 2, so edges
// stay one device pixel wide on HiDPI screens instead of an upscaled CSS pixel.
const MAX_EFFECT_PIXEL_RATIO = 2
// Alpha 0 in attachment 1 marks background pixels reliably at any far-plane distance.
const NORMAL_CLEAR_RGBA = new Float32Array([0x77 / 255, 0x77 / 255, 1.0, 0.0])
const DEFAULT_CANVAS_COLOR = new Color(theme.canvas)

const DisplayCompositeShader = {
  name: 'IfcDisplayCompositeShader',
  uniforms: {
    tDiffuse: { value: null },
    tNormal: { value: null },
    tDepth: { value: null },
    resolution: { value: new Vector2(1, 1) },
    orthographic: { value: false },
    cameraNear: { value: 0.1 },
    cameraFar: { value: 1_000 },
    edgeColor: { value: new Color(theme.ink) },
    edgeOpacity: { value: theme.edgeOpacity },
  },
  vertexShader: /* glsl */`
    varying vec2 vUv;

    void main() {
      vUv = uv;
      gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0);
    }
  `,
  fragmentShader: /* glsl */`
    #include <packing>

    varying vec2 vUv;
    uniform sampler2D tDiffuse;
    uniform sampler2D tNormal;
    uniform highp sampler2D tDepth;
    uniform vec2 resolution;
    uniform bool orthographic;
    uniform float cameraNear;
    uniform float cameraFar;
    uniform vec3 edgeColor;
    uniform float edgeOpacity;

    float viewDepth(float depth) {
      if (orthographic) return -orthographicDepthToViewZ(depth, cameraNear, cameraFar);
      return -perspectiveDepthToViewZ(depth, cameraNear, cameraFar);
    }

    float edgeSignal(
      vec2 sampleUv,
      float centerBackground,
      float centerViewDepth,
      vec3 centerNormal
    ) {
      vec4 sampleNormalTex = texture2D(tNormal, sampleUv);
      float sampleBackground = step(sampleNormalTex.a, 0.5);
      float silhouette = abs(centerBackground - sampleBackground);

      float sampleRawDepth = texture2D(tDepth, sampleUv).x;
      float sampleViewDepth = viewDepth(sampleRawDepth);
      float relativeDepth = abs(sampleViewDepth - centerViewDepth)
        / max(min(sampleViewDepth, centerViewDepth), 0.01);
      float depthEdge = smoothstep(0.008, 0.025, relativeDepth)
        * (1.0 - centerBackground) * (1.0 - sampleBackground);

      vec3 sampleNormal = normalize(sampleNormalTex.xyz * 2.0 - 1.0);
      float normalDelta = 1.0 - clamp(dot(centerNormal, sampleNormal), -1.0, 1.0);
      float normalEdge = smoothstep(0.08, 0.24, normalDelta)
        * (1.0 - centerBackground) * (1.0 - sampleBackground);

      return max(silhouette, max(depthEdge, normalEdge));
    }

    void main() {
      vec4 base = texture2D(tDiffuse, vUv);
      vec4 centerNormalTex = texture2D(tNormal, vUv);
      float centerBackground = step(centerNormalTex.a, 0.5);
      float centerRawDepth = texture2D(tDepth, vUv).x;
      float centerViewDepth = viewDepth(centerRawDepth);
      vec3 centerNormal = normalize(centerNormalTex.xyz * 2.0 - 1.0);
      vec2 texel = 1.0 / resolution;

      float tl = edgeSignal(clamp(vUv + vec2(-texel.x,  texel.y), 0.0, 1.0), centerBackground, centerViewDepth, centerNormal);
      float tc = edgeSignal(clamp(vUv + vec2(       0.0,  texel.y), 0.0, 1.0), centerBackground, centerViewDepth, centerNormal);
      float tr = edgeSignal(clamp(vUv + vec2( texel.x,  texel.y), 0.0, 1.0), centerBackground, centerViewDepth, centerNormal);
      float ml = edgeSignal(clamp(vUv + vec2(-texel.x,        0.0), 0.0, 1.0), centerBackground, centerViewDepth, centerNormal);
      float mr = edgeSignal(clamp(vUv + vec2( texel.x,        0.0), 0.0, 1.0), centerBackground, centerViewDepth, centerNormal);
      float bl = edgeSignal(clamp(vUv + vec2(-texel.x, -texel.y), 0.0, 1.0), centerBackground, centerViewDepth, centerNormal);
      float bc = edgeSignal(clamp(vUv + vec2(       0.0, -texel.y), 0.0, 1.0), centerBackground, centerViewDepth, centerNormal);
      float br = edgeSignal(clamp(vUv + vec2( texel.x, -texel.y), 0.0, 1.0), centerBackground, centerViewDepth, centerNormal);

      float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
      float gy =  tl + 2.0 * tc + tr - bl - 2.0 * bc - br;
      float edge = smoothstep(0.16, 0.72, length(vec2(gx, gy)));
      gl_FragColor = vec4(mix(base.rgb, edgeColor, edge * edgeOpacity), base.a);
      // Forward the exact 32-bit float depth so subsequent overlays & translucent
      // meshes depth-test directly against the single-pass model depth buffer.
      gl_FragDepth = centerRawDepth;
    }
  `,
}

type EffectResources = {
  /** Single-pass WebGL2 MRT target: textures[0] = lit linear color, textures[1] = view normal + alpha mask, depthTexture = DEPTH32F. */
  modelTarget: WebGLRenderTarget
  /** Outlined linear color + DEPTH32F target where overlays and translucent meshes composite on top. */
  overlayTarget: WebGLRenderTarget
  /** sRGB encoded color target fed into FXAAPass. */
  srgbTarget: WebGLRenderTarget
  compositePass: ShaderPass
  outputPass: OutputPass
  fxaaPass: FXAAPass
  dispose: () => void
}

function createModelMrtTarget(width: number, height: number): WebGLRenderTarget {
  // 32-bit float depth (WebGL2 DEPTH_COMPONENT32F) prevents depth-quantization
  // contour artifacts on large city-scale models.
  const depthTexture = new DepthTexture(width, height, FloatType)
  depthTexture.format = DepthFormat
  depthTexture.name = 'viewer-effects-depth'
  const target = new WebGLRenderTarget(width, height, {
    count: 2,
    depthTexture,
    depthBuffer: true,
    stencilBuffer: false,
    minFilter: NearestFilter,
    magFilter: NearestFilter,
    type: UnsignedByteType,
  })
  target.textures[0]!.name = 'viewer-effects-model-color'
  target.textures[0]!.minFilter = LinearFilter
  target.textures[0]!.magFilter = LinearFilter
  target.textures[0]!.generateMipmaps = false
  target.textures[1]!.name = 'viewer-effects-model-normals'
  target.textures[1]!.minFilter = NearestFilter
  target.textures[1]!.magFilter = NearestFilter
  target.textures[1]!.generateMipmaps = false
  return target
}

function createOverlayTarget(width: number, height: number): WebGLRenderTarget {
  const depthTexture = new DepthTexture(width, height, FloatType)
  depthTexture.format = DepthFormat
  depthTexture.name = 'viewer-effects-overlay-depth'
  const target = new WebGLRenderTarget(width, height, {
    depthTexture,
    depthBuffer: true,
    stencilBuffer: false,
    minFilter: LinearFilter,
    magFilter: LinearFilter,
    type: UnsignedByteType,
  })
  target.texture.name = 'viewer-effects-overlay-color'
  target.texture.generateMipmaps = false
  return target
}

function createSrgbTarget(width: number, height: number): WebGLRenderTarget {
  const target = new WebGLRenderTarget(width, height, {
    depthBuffer: false,
    stencilBuffer: false,
    minFilter: LinearFilter,
    magFilter: LinearFilter,
    type: UnsignedByteType,
  })
  target.texture.name = 'viewer-effects-srgb'
  target.texture.generateMipmaps = false
  return target
}

function createEffectResources(
  camera: Camera,
  width: number,
  height: number,
): EffectResources {
  const modelTarget = createModelMrtTarget(width, height)
  const overlayTarget = createOverlayTarget(width, height)
  const srgbTarget = createSrgbTarget(width, height)

  const compositePass = new ShaderPass(DisplayCompositeShader)
  compositePass.uniforms.orthographic.value = camera instanceof OrthographicCamera
  compositePass.uniforms.tNormal.value = modelTarget.textures[1]
  compositePass.uniforms.tDepth.value = modelTarget.depthTexture
  compositePass.uniforms.resolution.value.set(width, height)
  compositePass.material.depthTest = true
  compositePass.material.depthFunc = AlwaysDepth
  compositePass.material.depthWrite = true
  compositePass.renderToScreen = false
  compositePass.needsSwap = false

  const outputPass = new OutputPass()
  outputPass.renderToScreen = false
  outputPass.setSize(width, height)

  const fxaaPass = new FXAAPass()
  fxaaPass.renderToScreen = true
  fxaaPass.setSize(width, height)

  return {
    modelTarget,
    overlayTarget,
    srgbTarget,
    compositePass,
    outputPass,
    fxaaPass,
    dispose: () => {
      compositePass.dispose()
      outputPass.dispose()
      fxaaPass.dispose()
      modelTarget.dispose()
      overlayTarget.dispose()
      srgbTarget.dispose()
    },
  }
}

function isDrawObject(object: Object3D): boolean {
  const candidate = object as Object3D & {
    isLine?: boolean
    isMesh?: boolean
    isPoints?: boolean
    isSprite?: boolean
  }
  return candidate.isLine === true
    || candidate.isMesh === true
    || candidate.isPoints === true
    || candidate.isSprite === true
}

function isInModelGroups(object: Object3D, roots: ReadonlySet<Object3D>): boolean {
  for (let current: Object3D | null = object; current !== null; current = current.parent) {
    if (roots.has(current)) return true
  }
  return false
}

const scratchClearColor = new Color()

function renderSinglePassOutline(
  renderer: WebGLRenderer,
  scene: Scene,
  camera: Camera,
  modelRootGroups: ReadonlySet<Object3D>,
  resources: EffectResources,
  delta: number,
) {
  const opaqueModelObjects: Object3D[] = []
  const overlayAndTransparentObjects: Object3D[] = []
  scene.traverseVisible((object) => {
    if (!isDrawObject(object)) return
    const material = (object as Mesh).material
    const isHiddenMat = !Array.isArray(material) && material?.visible === false
    if (isHiddenMat) return
    const isTransparent = !Array.isArray(material) && material?.transparent === true
    if (isInModelGroups(object, modelRootGroups) && !isTransparent) {
      opaqueModelObjects.push(object)
    } else {
      overlayAndTransparentObjects.push(object)
    }
  })

  const previousTarget = renderer.getRenderTarget()
  const previousAutoClear = renderer.autoClear
  const previousClearColor = renderer.getClearColor(scratchClearColor)
  const previousClearAlpha = renderer.getClearAlpha()
  const previousBackground = scene.background
  const bgColor = previousBackground instanceof Color ? previousBackground : DEFAULT_CANVAS_COLOR

  try {
    // Pass 1: Render opaque models ONCE into WebGL2 MRT (lit color + view normal + DEPTH32F).
    for (let i = 0; i < overlayAndTransparentObjects.length; i++) {
      overlayAndTransparentObjects[i]!.visible = false
    }
    renderer.setRenderTarget(resources.modelTarget)
    renderer.autoClear = false
    renderer.setClearColor(bgColor, 1)
    renderer.clear(true, true, false)
    // Clear attachment 1 (normal + background mask) to alpha 0 independently of attachment 0.
    // Null scene.background during the pass so Three.js does not overwrite attachment 1 alpha to 1.
    const gl = renderer.getContext() as WebGL2RenderingContext
    gl.clearBufferfv(gl.COLOR, 1, NORMAL_CLEAR_RGBA)
    scene.background = null
    renderer.render(scene, camera)

    // Pass 2: Composite 1px silhouette/depth/crease outlines AND forward DEPTH32F into overlayTarget.
    const projCamera = camera as Camera & { near?: number; far?: number }
    resources.compositePass.uniforms.orthographic.value = camera instanceof OrthographicCamera
    resources.compositePass.uniforms.cameraNear.value = projCamera.near ?? 0.1
    resources.compositePass.uniforms.cameraFar.value = projCamera.far ?? 1_000
    resources.compositePass.render(renderer, resources.overlayTarget, resources.modelTarget, delta, false)

    // Pass 3: Render overlays & transparent meshes (ghosts, glass, Grid, SelectedOverlays, etc.)
    // on top of the outlined image, depth-tested against the forwarded DEPTH32F buffer.
    if (overlayAndTransparentObjects.length > 0) {
      for (let i = 0; i < opaqueModelObjects.length; i++) opaqueModelObjects[i]!.visible = false
      for (let i = 0; i < overlayAndTransparentObjects.length; i++) overlayAndTransparentObjects[i]!.visible = true
      renderer.setRenderTarget(resources.overlayTarget)
      renderer.autoClear = false
      scene.background = null
      renderer.render(scene, camera)
    }

    // Pass 4 & 5: Tone-map / sRGB encode into srgbTarget, then FXAA to screen.
    resources.outputPass.render(renderer, resources.srgbTarget, resources.overlayTarget, delta, false)
    resources.fxaaPass.render(renderer, resources.overlayTarget, resources.srgbTarget, delta, false)
  } finally {
    scene.background = previousBackground
    renderer.autoClear = previousAutoClear
    renderer.setClearColor(previousClearColor, previousClearAlpha)
    renderer.setRenderTarget(previousTarget)
    for (let i = 0; i < opaqueModelObjects.length; i++) opaqueModelObjects[i]!.visible = true
    for (let i = 0; i < overlayAndTransparentObjects.length; i++) overlayAndTransparentObjects[i]!.visible = true
  }
}

export default function DisplayEffects({
  modelGroups,
  edgeOpacity,
}: {
  edgeOpacity: number
  modelGroups: readonly Object3D[]
  clippingPlanes: Plane[]
}) {
  const renderer = useThree((state) => state.gl)
  const scene = useThree((state) => state.scene)
  const camera = useThree((state) => state.camera)
  const size = useThree((state) => state.size)
  const invalidate = useThree((state) => state.invalidate)
  const pixelRatio = Math.min(useThree((state) => state.viewport.dpr), MAX_EFFECT_PIXEL_RATIO)
  const width = Math.max(1, Math.round(size.width * pixelRatio))
  const height = Math.max(1, Math.round(size.height * pixelRatio))
  const resourcesRef = useRef<EffectResources | null>(null)
  const sizeRef = useRef({ width, height })
  sizeRef.current = { width, height }
  const modelRootGroups = useMemo(() => new Set(modelGroups), [modelGroups])

  useLayoutEffect(() => {
    const current = sizeRef.current
    const resources = createEffectResources(camera, current.width, current.height)
    resourcesRef.current = resources
    invalidate()
    return () => {
      resourcesRef.current = null
      resources.dispose()
    }
  }, [camera, invalidate, renderer, scene])

  useLayoutEffect(() => {
    const resources = resourcesRef.current
    if (resources === null) return
    resources.modelTarget.setSize(width, height)
    resources.overlayTarget.setSize(width, height)
    resources.srgbTarget.setSize(width, height)
    resources.compositePass.uniforms.resolution.value.set(width, height)
    resources.outputPass.setSize(width, height)
    resources.fxaaPass.setSize(width, height)
    invalidate()
  }, [height, invalidate, width])

  useFrame((_, delta) => {
    const resources = resourcesRef.current
    if (resources === null) return
    resources.compositePass.uniforms.edgeOpacity.value = edgeOpacity
    renderSinglePassOutline(renderer, scene, camera, modelRootGroups, resources, delta)
  }, 1)

  return null
}
