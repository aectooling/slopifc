import { sceneTheme as theme } from '../lib/scene-theme'
import { Html, Line } from '@react-three/drei'
import { useThree } from '@react-three/fiber'
import { useEffect, useMemo, useState } from 'react'
import {
  BatchedMesh,
  BufferGeometry,
  InstancedMesh,
  Matrix4,
  Mesh,
  Plane,
  Raycaster,
  Vector2,
  Vector3,
  type Intersection,
} from 'three'
import {
  extractFeatureEdges,
  formatDistance,
  nearestFeatureEdge,
  rayFeatureEdgePoint,
  type MeasurementEdge,
} from '../lib/measurement'
import type { ViewerModel } from '../types'

type MeasurementModel = Pick<ViewerModel, 'model' | 'visible'>
type MeasurementAxis = 'x' | 'y' | 'z' | 'edge'

type MeasurementLine = {
  key: string
  start: Vector3
  end: Vector3
  axis: MeasurementAxis
  tag: string
  value: string
}

const MEASUREMENT_EPSILON = 0.006
const MEASUREMENT_FACE_OFFSET = MEASUREMENT_EPSILON * 2
const MEASUREMENT_SELF_HIT_TOLERANCE = 0.0001
const MEASUREMENT_LABEL_OFFSETS: Record<MeasurementAxis, string> = {
  x: 'translate(-50%, calc(-50% - 14px))',
  y: 'translate(calc(-50% + 14px), -50%)',
  z: 'translate(calc(-50% - 14px), -50%)',
  edge: 'translate(-50%, calc(-50% - 14px))',
}

function measurementPickers(models: readonly MeasurementModel[]) {
  const resources = models.filter(entry => entry.visible).map(entry => entry.model.renderResources)
  return { resources, meshes: resources.flatMap(resource => resource.groups.map(group => group.mesh)) }
}

function visibleIntersection(
  intersections: Intersection[],
  clipping: boolean,
  clippingPlanes: readonly Plane[],
) {
  return intersections.find((hit) => (
    hit.distance > MEASUREMENT_EPSILON
    && (!clipping || clippingPlanes.every((plane) => plane.distanceToPoint(hit.point) >= 0))
  ))
}

/** World transform of the hit element: mesh world matrix times instance matrix. */
function hitWorldMatrix(hit: Intersection): Matrix4 {
  const matrix = new Matrix4()
  if (hit.object instanceof BatchedMesh && hit.batchId != null) {
    hit.object.getMatrixAt(hit.batchId, matrix)
  } else if (hit.object instanceof InstancedMesh && hit.instanceId != null) {
    hit.object.getMatrixAt(hit.instanceId, matrix)
  }
  return matrix.premultiply(hit.object.matrixWorld)
}

function hitWorldNormal(hit: Intersection, matrix: Matrix4): Vector3 | null {
  if (hit.face == null) return null
  const position = (hit.object as Mesh).geometry?.getAttribute('position')
  if (position == null) return null
  const a = new Vector3().fromBufferAttribute(position, hit.face.a).applyMatrix4(matrix)
  const b = new Vector3().fromBufferAttribute(position, hit.face.b).applyMatrix4(matrix)
  const c = new Vector3().fromBufferAttribute(position, hit.face.c).applyMatrix4(matrix)
  const normal = b.sub(a).cross(c.sub(a))
  return normal.lengthSq() > 0 ? normal.normalize() : null
}

// Feature edges are extracted per element geometry and reused across hovers.
const featureEdgeCache = new WeakMap<BufferGeometry, Map<number, MeasurementEdge[]>>()

function hitFeatureEdges(hit: Intersection): MeasurementEdge[] | null {
  const geometry = (hit.object as Mesh).geometry
  const index = geometry?.getIndex()
  const position = geometry?.getAttribute('position')
  if (geometry == null || index == null || position == null) return null
  let start = geometry.drawRange.start
  let count = Math.min(geometry.drawRange.count, index.count - start)
  if (hit.object instanceof BatchedMesh) {
    if (hit.batchId == null) return null
    const range = hit.object.getGeometryRangeAt(hit.object.getGeometryIdAt(hit.batchId))
    if (range == null) return null
    start = range.start
    count = range.count
  }
  let byRange = featureEdgeCache.get(geometry)
  if (byRange === undefined) {
    byRange = new Map()
    featureEdgeCache.set(geometry, byRange)
  }
  let edges = byRange.get(start)
  if (edges === undefined) {
    const meshScale = new Vector3().setFromMatrixScale(hit.object.matrix)
    edges = extractFeatureEdges(
      position,
      index.array as ArrayLike<number>,
      start,
      count,
      [meshScale.x, meshScale.y, meshScale.z],
    )
    byRange.set(start, edges)
  }
  return edges
}

export function MeasurementOverlay({
  models,
  mode,
  clipping,
  clippingPlanes,
}: {
  models: readonly MeasurementModel[]
  mode: 'floating' | 'face'
  clipping: boolean
  clippingPlanes: Plane[]
}) {
  const camera = useThree((state) => state.camera)
  const renderer = useThree((state) => state.gl)
  const [lines, setLines] = useState<MeasurementLine[]>([])
  const [anchor, setAnchor] = useState<Vector3 | null>(null)
  const pickers = useMemo(() => measurementPickers(models), [models])

  useEffect(() => {
    const canvas = renderer.domElement
    const pointer = new Vector2()
    const pointerRay = new Raycaster()
    const probeRay = new Raycaster()
    let animationFrame = 0
    let clientX = 0
    let clientY = 0
    const clear = () => {
      cancelAnimationFrame(animationFrame)
      animationFrame = 0
      setLines([])
      setAnchor(null)
    }

    const cast = (origin: Vector3, direction: Vector3) => {
      probeRay.set(origin, direction)
      return visibleIntersection(
        probeRay.intersectObjects(pickers.meshes, false),
        clipping,
        clippingPlanes,
      )
    }
    // Cast both ways for the full clear span. Ignore the probe's 12 mm return
    // to the hovered face, then let either direction terminate at an outer edge.
    const addSpan = (
      output: MeasurementLine[],
      key: string,
      origin: Vector3,
      direction: Vector3,
      axis: MeasurementAxis,
      tag: string,
      fallbackEdges: readonly MeasurementEdge[],
      edgeTolerance: number,
    ) => {
      const positiveHit = cast(origin, direction)
      const negativeHit = cast(origin, direction.clone().negate())
      const positive = positiveHit && positiveHit.distance > MEASUREMENT_FACE_OFFSET + MEASUREMENT_SELF_HIT_TOLERANCE
        ? positiveHit
        : undefined
      const negative = negativeHit && negativeHit.distance > MEASUREMENT_FACE_OFFSET + MEASUREMENT_SELF_HIT_TOLERANCE
        ? negativeHit
        : undefined
      const positiveEdge = positive ? null : rayFeatureEdgePoint(origin, direction, fallbackEdges, edgeTolerance)
      const negativeEdge = negative ? null : rayFeatureEdgePoint(
        origin,
        direction.clone().negate(),
        fallbackEdges,
        edgeTolerance,
      )
      if (!positive && !negative && !positiveEdge && !negativeEdge) return
      const start = negative?.point.clone() ?? negativeEdge ?? origin.clone()
      const end = positive?.point.clone() ?? positiveEdge ?? origin.clone()
      const distance = start.distanceTo(end)
      if (distance <= MEASUREMENT_FACE_OFFSET + MEASUREMENT_SELF_HIT_TOLERANCE) return
      output.push({ key, start, end, axis, tag, value: formatDistance(distance) })
    }
    const updateMeasurement = () => {
      animationFrame = 0
      if (pickers.resources.some(resource => resource.disposed)) { clear(); return }
      const bounds = canvas.getBoundingClientRect()
      pointer.set(
        ((clientX - bounds.left) / bounds.width) * 2 - 1,
        -((clientY - bounds.top) / bounds.height) * 2 + 1,
      )
      pointerRay.setFromCamera(pointer, camera)
      const hit = visibleIntersection(
        pointerRay.intersectObjects(pickers.meshes, false),
        clipping,
        clippingPlanes,
      )
      if (!hit) { clear(); return }

      const matrix = hitWorldMatrix(hit)
      const normal = hitWorldNormal(hit, matrix)
      if (normal && normal.dot(camera.position.clone().sub(hit.point)) < 0) normal.negate()

      const output: MeasurementLine[] = []
      const probeOrigin = hit.point.clone().addScaledVector(
        normal ?? pointerRay.ray.direction.clone().negate(),
        MEASUREMENT_FACE_OFFSET,
      )
      const localEdges = hitFeatureEdges(hit) ?? []
      const worldEdges = localEdges.map((edge) => ({
        start: edge.start.clone().applyMatrix4(matrix),
        end: edge.end.clone().applyMatrix4(matrix),
      }))
      const edgeTolerance = Math.max(
        MEASUREMENT_EPSILON * 3,
        camera.position.distanceTo(hit.point) * 0.0008,
      )
      if (mode === 'floating') {
        // Labelled in IFC convention: X/Y span the grid plane, Z is height.
        addSpan(output, 'x', probeOrigin, new Vector3(1, 0, 0), 'x', 'X', worldEdges, edgeTolerance)
        addSpan(output, 'y', probeOrigin, new Vector3(0, 0, 1), 'y', 'Y', worldEdges, edgeTolerance)
        addSpan(output, 'z', probeOrigin, new Vector3(0, 1, 0), 'z', 'Z', worldEdges, edgeTolerance)
      } else {
        if (!normal) { clear(); return }
        // Face-aligned frame: on a wall the tangent runs level along the face
        // and the bitangent runs up it; on a floor both are horizontal.
        const tangent = Math.abs(normal.y) < 0.9
          ? new Vector3(0, 1, 0).cross(normal).normalize()
          : new Vector3(1, 0, 0).addScaledVector(normal, -normal.x).normalize()
        const bitangent = normal.clone().cross(tangent).normalize()
        const frame = [tangent, bitangent, normal]
        const verticalIndex = frame.reduce((best, direction, index) => (
          Math.abs(direction.y) > Math.abs(frame[best]!.y) ? index : best
        ), 0)
        const planTags = ['X', 'Y']
        frame.forEach((direction, index) => {
          const tag = index === verticalIndex ? 'Z' : planTags.shift()!
          const axis: MeasurementAxis = tag === 'Z' ? 'z' : tag === 'X' ? 'x' : 'y'
          addSpan(output, tag, probeOrigin, direction, axis, tag, worldEdges, edgeTolerance)
        })
        if (localEdges.length > 0) {
          const localPoint = hit.point.clone().applyMatrix4(matrix.clone().invert())
          const worldScale = Math.max(matrix.getMaxScaleOnAxis(), 1e-6)
          const snapDistance = Math.max(0.015, camera.position.distanceTo(hit.point) * 0.006)
          const edge = nearestFeatureEdge(localPoint, localEdges, snapDistance / worldScale)
          if (edge) {
            const start = edge.start.clone().applyMatrix4(matrix)
            const end = edge.end.clone().applyMatrix4(matrix)
            output.push({
              key: 'edge', start, end, axis: 'edge', tag: 'L',
              value: formatDistance(start.distanceTo(end)),
            })
          }
        }
      }
      setAnchor(mode === 'floating' ? probeOrigin : hit.point.clone())
      setLines(output)
    }
    const handlePointerMove = (event: PointerEvent) => {
      clientX = event.clientX
      clientY = event.clientY
      if (animationFrame === 0) animationFrame = requestAnimationFrame(updateMeasurement)
    }
    canvas.addEventListener('pointermove', handlePointerMove, { passive: true })
    canvas.addEventListener('pointerleave', clear)
    return () => {
      cancelAnimationFrame(animationFrame)
      canvas.removeEventListener('pointermove', handlePointerMove)
      canvas.removeEventListener('pointerleave', clear)
    }
  }, [camera, clipping, clippingPlanes, mode, pickers, renderer])

  return <group renderOrder={20}>
    {anchor && <Html position={anchor} center zIndexRange={[31, 31]} style={{ pointerEvents: 'none' }}>
      <span className="block size-1.5 border border-paper bg-ink" />
    </Html>}
    {lines.map((line) => {
      const midpoint = line.start.clone().lerp(line.end, 0.5)
      return <group key={line.key}>
        <Line
          points={[line.start, line.end]}
          color={theme.ink}
          lineWidth={theme.stroke}
          depthTest={false}
          raycast={() => {}}
        />
        {[line.start, line.end].map((point, i) => <Html key={i} position={point} center style={{ pointerEvents: 'none' }}>
          <span className="block h-2 w-px rotate-45 bg-ink" />
        </Html>)}
        <Html position={midpoint} zIndexRange={[30, 20]} style={{ pointerEvents: 'none' }}>
          <span
            className="block whitespace-nowrap bg-paper border border-ink px-1.5 py-0.5 type-tag text-ink"
            style={{ transform: MEASUREMENT_LABEL_OFFSETS[line.axis] }}
          >
            <span className="text-mute">{line.tag}</span>
            {' '}{line.value}
          </span>
        </Html>
      </group>
    })}
  </group>
}
