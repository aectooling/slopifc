import { useLayoutEffect, useRef, type RefObject } from 'react'
import { useThree } from '@react-three/fiber'
import { Box3, Group, Plane, Raycaster, Vector2, Vector3 } from 'three'
import { createByogPreview } from '../lib/byog-preview'
import { useImportPreview } from '../stores/import-preview-store'
import { viewerStore } from '../stores/viewer-store'

export default function ByogOverlay({ overlayInteraction }: { overlayInteraction: RefObject<boolean> }) {
  const ghost = useImportPreview(state => state.ghost)
  const root = useRef<Group>(null)
  const previewRef = useRef<ReturnType<typeof createByogPreview> | null>(null)
  const { invalidate, camera, gl } = useThree()
  const asset = ghost?.asset
  const colors = ghost?.colors
  useLayoutEffect(() => {
    if (!asset || !root.current) return
    const preview = createByogPreview(asset), parent = root.current
    previewRef.current = preview
    const latestColors = useImportPreview.getState().ghost?.colors
    if (latestColors) preview.updateColors(latestColors)
    parent.add(preview.group)
    useImportPreview.setState({ bounds: () => new Box3().setFromObject(parent, true) })
    invalidate()
    return () => {
      previewRef.current = null
      useImportPreview.setState({ bounds: undefined })
      parent.remove(preview.group); preview.dispose(); invalidate()
    }
  }, [asset, invalidate])
  useLayoutEffect(() => {
    if (!colors || !previewRef.current) return
    previewRef.current.updateColors(colors)
    invalidate()
  }, [colors, invalidate])
  const workplane = ghost?.workplane
  useLayoutEffect(() => {
    if (!workplane) return
    const canvas = gl.domElement, plane = new Plane(new Vector3(0, 0, 1), 0).applyMatrix4(workplane.matrix)
    const inverse = workplane.matrix.clone().invert()
    let start: { x: number; y: number } | undefined
    const blocked = () => {
      const { tool } = viewerStore.getState()
      return tool === 'walk' || tool === 'measure' || overlayInteraction.current
    }
    const down = (e: PointerEvent) => {
      start = e.button === 0 && !blocked() ? { x: e.clientX, y: e.clientY } : undefined
    }
    const cancel = () => { start = undefined }
    const up = (e: PointerEvent) => {
      const origin = start
      start = undefined
      if (!origin || e.button !== 0 || blocked() || Math.hypot(e.clientX - origin.x, e.clientY - origin.y) > 4) return
      const rect = canvas.getBoundingClientRect()
      if (rect.width <= 0 || rect.height <= 0) return
      const ray = new Raycaster()
      ray.setFromCamera(new Vector2(2 * (e.clientX - rect.left) / rect.width - 1, 1 - 2 * (e.clientY - rect.top) / rect.height), camera)
      const point = ray.ray.intersectPlane(plane, new Vector3())
      if (point) {
        point.applyMatrix4(inverse).divideScalar(workplane.metres)
        workplane.pick(point.x, point.y)
      }
    }
    canvas.addEventListener('pointerdown', down)
    canvas.addEventListener('pointerup', up)
    canvas.addEventListener('pointercancel', cancel)
    return () => {
      canvas.removeEventListener('pointerdown', down)
      canvas.removeEventListener('pointerup', up)
      canvas.removeEventListener('pointercancel', cancel)
    }
  }, [camera, gl, overlayInteraction, workplane])
  return ghost ? <group ref={root} name="Imported geometry preview" matrixAutoUpdate={false} matrix={ghost.matrix} /> : null
}
