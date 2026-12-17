import { sceneTheme as theme } from '../lib/scene-theme'
import { omitGhostVertices } from '../lib/batched-mesh-groups'
import { useFrame, useThree } from '@react-three/fiber'
import { useLayoutEffect, useMemo, useRef } from 'react'
import {
  Color,
  DepthFormat,
  DepthTexture,
  DoubleSide,
  LinearFilter,
  MeshNormalMaterial,
  NearestFilter,
  NoBlending,
  Object3D,
  OrthographicCamera,
  Plane,
  UnsignedByteType,
  UnsignedIntType,
  Vector2,
  WebGLRenderTarget,
  type Camera,
  type Mesh,
  type Scene,
  type WebGLRenderer,
} from 'three'
import { EffectComposer } from 'three/examples/jsm/postprocessing/EffectComposer.js'
import { FXAAPass } from 'three/examples/jsm/postprocessing/FXAAPass.js'
import { OutputPass } from 'three/examples/jsm/postprocessing/OutputPass.js'
import { RenderPass } from 'three/examples/jsm/postprocessing/RenderPass.js'
import { ShaderPass } from 'three/examples/jsm/postprocessing/ShaderPass.js'
// The edge pass runs at the canvas pixel ratio, which R3F caps at 2, so edges
// stay one device pixel wide on HiDPI screens instead of an upscaled CSS pixel.
const MAX_EFFECT_PIXEL_RATIO = 2
const NORMAL_CLEAR_COLOR = new Color(0x7777ff)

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
      float centerRawDepth,
      float centerViewDepth,
      vec3 centerNormal
    ) {
      float sampleRawDepth = texture2D(tDepth, sampleUv).x;
      float centerBackground = step(0.999999, centerRawDepth);
      float sampleBackground = step(0.999999, sampleRawDepth);
      float silhouette = abs(centerBackground - sampleBackground);

      float sampleViewDepth = viewDepth(sampleRawDepth);
      float relativeDepth = abs(sampleViewDepth - centerViewDepth)
        / max(min(sampleViewDepth, centerViewDepth), 0.01);
      float depthEdge = smoothstep(0.006, 0.022, relativeDepth);

      vec3 sampleNormal = normalize(texture2D(tNormal, sampleUv).xyz * 2.0 - 1.0);
      float normalDelta = 1.0 - clamp(dot(centerNormal, sampleNormal), -1.0, 1.0);
      float normalEdge = smoothstep(0.08, 0.24, normalDelta)
        * (1.0 - centerBackground) * (1.0 - sampleBackground);

      return max(silhouette, max(depthEdge, normalEdge));
    }

    void main() {
      vec4 base = texture2D(tDiffuse, vUv);
      float centerRawDepth = texture2D(tDepth, vUv).x;
      float centerViewDepth = viewDepth(centerRawDepth);
      vec3 centerNormal = normalize(texture2D(tNormal, vUv).xyz * 2.0 - 1.0);
      vec2 texel = 1.0 / resolution;

      float tl = edgeSignal(clamp(vUv + vec2(-texel.x,  texel.y), 0.0, 1.0), centerRawDepth, centerViewDepth, centerNormal);
      float tc = edgeSignal(clamp(vUv + vec2(       0.0,  texel.y), 0.0, 1.0), centerRawDepth, centerViewDepth, centerNormal);
      float tr = edgeSignal(clamp(vUv + vec2( texel.x,  texel.y), 0.0, 1.0), centerRawDepth, centerViewDepth, centerNormal);
      float ml = edgeSignal(clamp(vUv + vec2(-texel.x,        0.0), 0.0, 1.0), centerRawDepth, centerViewDepth, centerNormal);
      float mr = edgeSignal(clamp(vUv + vec2( texel.x,        0.0), 0.0, 1.0), centerRawDepth, centerViewDepth, centerNormal);
      float bl = edgeSignal(clamp(vUv + vec2(-texel.x, -texel.y), 0.0, 1.0), centerRawDepth, centerViewDepth, centerNormal);
      float bc = edgeSignal(clamp(vUv + vec2(       0.0, -texel.y), 0.0, 1.0), centerRawDepth, centerViewDepth, centerNormal);
      float br = edgeSignal(clamp(vUv + vec2( texel.x, -texel.y), 0.0, 1.0), centerRawDepth, centerViewDepth, centerNormal);

      float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
      float gy =  tl + 2.0 * tc + tr - bl - 2.0 * bc - br;
      float edge = smoothstep(0.16, 0.72, length(vec2(gx, gy)));
      gl_FragColor = vec4(mix(base.rgb, edgeColor, edge * edgeOpacity), base.a);
    }
  `,
}

type EffectResources = {
  composer: EffectComposer
  normalTarget: WebGLRenderTarget
  normalMaterial: MeshNormalMaterial
  compositePass: ShaderPass
  fxaaPass: FXAAPass
  outputPass: OutputPass
  dispose: () => void
}

function createNormalTarget(width: number, height: number): WebGLRenderTarget {
  const depthTexture = new DepthTexture(width, height, UnsignedIntType)
  depthTexture.format = DepthFormat
  depthTexture.name = 'viewer-effects-depth'
  const target = new WebGLRenderTarget(width, height, {
    depthTexture,
    depthBuffer: true,
    stencilBuffer: false,
    minFilter: NearestFilter,
    magFilter: NearestFilter,
    type: UnsignedByteType,
  })
  target.texture.name = 'viewer-effects-normals'
  target.texture.generateMipmaps = false
  return target
}

function createEffectResources(
  renderer: WebGLRenderer,
  scene: Scene,
  camera: Camera,
  width: number,
  height: number,
): EffectResources {
  const normalTarget = createNormalTarget(width, height)
  const normalMaterial = new MeshNormalMaterial({ flatShading: true, side: DoubleSide })
  normalMaterial.onBeforeCompile = shader => { shader.vertexShader = omitGhostVertices(shader.vertexShader) }
  normalMaterial.blending = NoBlending

  const composerTarget = new WebGLRenderTarget(width, height, {
    depthBuffer: true,
    minFilter: LinearFilter,
    magFilter: LinearFilter,
    type: UnsignedByteType,
  })
  composerTarget.texture.name = 'viewer-effects-color'
  composerTarget.texture.generateMipmaps = false
  const composer = new EffectComposer(renderer, composerTarget)
  // Sizes passed to the composer are already in device pixels.
  composer.setPixelRatio(1)

  const renderPass = new RenderPass(scene, camera)
  composer.addPass(renderPass)

  const compositePass = new ShaderPass(DisplayCompositeShader)
  compositePass.uniforms.orthographic.value = camera instanceof OrthographicCamera
  compositePass.uniforms.tNormal.value = normalTarget.texture
  compositePass.uniforms.tDepth.value = normalTarget.depthTexture
  compositePass.uniforms.resolution.value.set(width, height)
  composer.addPass(compositePass)

  const outputPass = new OutputPass()
  composer.addPass(outputPass)

  const fxaaPass = new FXAAPass()
  composer.addPass(fxaaPass)

  return {
    composer,
    normalTarget,
    normalMaterial,
    compositePass,
    fxaaPass,
    outputPass,
    dispose: () => {
      compositePass.dispose()
      fxaaPass.dispose()
      outputPass.dispose()
      normalMaterial.dispose()
      normalTarget.dispose()
      composer.dispose()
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

function renderModelGBuffer(
  renderer: WebGLRenderer,
  scene: Scene,
  camera: Camera,
  modelObjects: ReadonlySet<Object3D>,
  resources: EffectResources,
) {
  const visibility: [Object3D, boolean][] = []
  scene.traverse((object) => {
    if (!isDrawObject(object)) return
    visibility.push([object, object.visible])
    const material = (object as Mesh).material
    if (!modelObjects.has(object) || (!Array.isArray(material) && material?.visible === false)) object.visible = false
  })

  const previousTarget = renderer.getRenderTarget()
  const previousOverride = scene.overrideMaterial
  const previousAutoClear = renderer.autoClear
  const previousClearColor = renderer.getClearColor(new Color())
  const previousClearAlpha = renderer.getClearAlpha()

  renderer.setRenderTarget(resources.normalTarget)
  renderer.setClearColor(NORMAL_CLEAR_COLOR, 1)
  renderer.autoClear = false
  renderer.clear(true, true, true)
  scene.overrideMaterial = resources.normalMaterial
  try {
    renderer.render(scene, camera)
  } finally {
    scene.overrideMaterial = previousOverride
    renderer.autoClear = previousAutoClear
    renderer.setClearColor(previousClearColor, previousClearAlpha)
    renderer.setRenderTarget(previousTarget)
    for (const [object, visible] of visibility) object.visible = visible
  }
}

export default function DisplayEffects({
  modelGroups,
  edgeOpacity,
  clippingPlanes,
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
  const effectStateRef = useRef({ width, height, clippingPlanes })
  effectStateRef.current = { width, height, clippingPlanes }
  const modelObjects = useMemo(() => {
    const objects = new Set<Object3D>()
    for (const group of modelGroups) group.traverse((object) => objects.add(object))
    return objects
  }, [modelGroups])

  useLayoutEffect(() => {
    const current = effectStateRef.current
    const resources = createEffectResources(
      renderer,
      scene,
      camera,
      current.width,
      current.height,
    )
    resources.normalMaterial.clippingPlanes = current.clippingPlanes
    if (current.clippingPlanes.length > 0) resources.normalMaterial.needsUpdate = true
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
    resources.normalTarget.setSize(width, height)
    resources.composer.setSize(width, height)
    resources.compositePass.uniforms.resolution.value.set(width, height)
    invalidate()
  }, [height, invalidate, width])

  useLayoutEffect(() => {
    const resources = resourcesRef.current
    if (resources === null) return
    const shapeChanged = (resources.normalMaterial.clippingPlanes?.length ?? 0) !== clippingPlanes.length
    resources.normalMaterial.clippingPlanes = clippingPlanes
    if (shapeChanged) resources.normalMaterial.needsUpdate = true
    invalidate()
  }, [clippingPlanes, invalidate])

  useFrame((_, delta) => {
    const resources = resourcesRef.current
    if (resources === null) return
    resources.compositePass.uniforms.edgeOpacity.value = edgeOpacity
    renderModelGBuffer(renderer, scene, camera, modelObjects, resources)
    resources.compositePass.uniforms.cameraNear.value = camera.near
    resources.compositePass.uniforms.cameraFar.value = camera.far
    resources.composer.render(delta)
  }, 1)

  return null
}
