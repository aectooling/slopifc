import { Box3, HalfFloatType, LinearSRGBColorSpace, NoToneMapping, OrthographicCamera, PerspectiveCamera, SRGBColorSpace, Vector3, Vector4, WebGLRenderTarget, type Scene, type WebGLRenderer } from 'three'
import { OutputPass } from 'three/examples/jsm/postprocessing/OutputPass.js'

/** Reuse the small render buffers across a bounded export. No IFC bytes retained. */
export function createIssueSnapshotCapture(gl: WebGLRenderer, scene: Scene, size = 512, requestedSamples = 0) {
  let target: WebGLRenderTarget | undefined
  let linear: WebGLRenderTarget | undefined
  let output: OutputPass | undefined
  const samples = Math.min(requestedSamples, gl.capabilities.maxSamples)
  const canvas = document.createElement('canvas')
  let pixels = new Uint8Array(0)
  const captureCameraSnapshot = async (active: PerspectiveCamera | OrthographicCamera, width = 1024, height = 576) => {
    const camera = active.clone()
    // The live view's safe-frame shift is not part of the viewpoint.
    camera.clearViewOffset()
    if (camera instanceof PerspectiveCamera) camera.aspect = width / height
    else {
      const halfWidth = (camera.top - camera.bottom) * width / height / 2
      const center = (camera.left + camera.right) / 2
      camera.left = center - halfWidth
      camera.right = center + halfWidth
    }
    camera.updateProjectionMatrix()
    if (canvas.width !== width || canvas.height !== height) { canvas.width = width; canvas.height = height }
    if (pixels.length !== width * height * 4) pixels = new Uint8Array(width * height * 4)
    target ??= new WebGLRenderTarget(width, height)
    target.setSize(width, height)
    target.texture.colorSpace = SRGBColorSpace
    const previousTarget = gl.getRenderTarget()
    const viewport = gl.getViewport(new Vector4())
    const scissor = gl.getScissor(new Vector4())
    const scissorTest = gl.getScissorTest()
    const colorSpace = gl.outputColorSpace
    try {
      // r178 skips tone mapping for ordinary render targets. Apply the same
      // renderer tone mapping/exposure with OutputPass, then let the sRGB
      // framebuffer encode once (no second shader sRGB conversion).
      if (gl.toneMapping !== NoToneMapping) {
        linear ??= new WebGLRenderTarget(width, height, { type: HalfFloatType, samples })
        linear.setSize(width, height)
        output ??= new OutputPass()
        gl.setRenderTarget(linear)
      } else {
        target.samples = samples
        gl.setRenderTarget(target)
      }
      gl.setScissorTest(false)
      gl.render(scene, camera)
      if (gl.toneMapping !== NoToneMapping) {
        gl.outputColorSpace = LinearSRGBColorSpace
        output!.render(gl, target, linear!, 0, false)
      }
      gl.readRenderTargetPixels(target, 0, 0, width, height, pixels)
      const context = canvas.getContext('2d')
      if (!context) return undefined
      const data = context.createImageData(width, height)
      for (let y = 0; y < height; y++) data.data.set(pixels.subarray((height - y - 1) * width * 4, (height - y) * width * 4), y * width * 4)
      context.putImageData(data, 0, 0)
    } finally {
      gl.outputColorSpace = colorSpace
      gl.setRenderTarget(previousTarget); gl.setViewport(viewport); gl.setScissor(scissor); gl.setScissorTest(scissorTest)
    }
    const blob = await new Promise<Blob | null>(resolve => canvas.toBlob(resolve, 'image/png'))
    return blob ? new Uint8Array(await blob.arrayBuffer()) : undefined
  }
  const capture = async (box: Box3) => {
    if (box.isEmpty()) return undefined
    const center = box.getCenter(new Vector3())
    const radius = Math.max(1, box.getSize(new Vector3()).length() / 2)
    const camera = new PerspectiveCamera(45, 1, Math.max(0.01, radius / 1000), radius * 100 + 1000)
    camera.position.copy(center).addScaledVector(new Vector3(1, 0.7, 1).normalize(), radius / Math.sin(Math.PI / 8) * 1.25)
    camera.lookAt(center); camera.updateMatrixWorld()
    return captureCameraSnapshot(camera, size, size)
  }
  return { captureCameraSnapshot, capture, dispose: () => { target?.dispose(); linear?.dispose(); output?.dispose() } }
}
