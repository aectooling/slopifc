import {
  BufferAttribute, BufferGeometry, Mesh, MeshBasicMaterial, PerspectiveCamera, Raycaster, Vector2, Vector3,
  type Scene, type WebGLRenderer,
} from 'three'
import { describe, expect, it } from 'vitest'
import { buildChunkLod, installChunkLod, onFirstRender } from './static-chunk-lod'

/** Two slots side by side, each a flat grid of 1 m quads. */
function makeChunk(side = 60) {
  const positions: number[] = [], slots: number[] = [], indices: number[] = []
  for (let slot = 0; slot < 2; slot++) {
    const base = slots.length
    for (let y = 0; y <= side; y++) {
      for (let x = 0; x <= side; x++) {
        positions.push(x + slot * side, y, 0)
        slots.push(7 + slot)
      }
    }
    for (let y = 0; y < side; y++) {
      for (let x = 0; x < side; x++) {
        const a = base + y * (side + 1) + x
        indices.push(a, a + 1, a + side + 2, a, a + side + 2, a + side + 1)
      }
    }
  }
  const geometry = new BufferGeometry()
  const chunk = {
    positions: Float32Array.from(positions),
    slots: Float32Array.from(slots),
    indices: Uint16Array.from(indices),
  }
  geometry.setAttribute('position', new BufferAttribute(chunk.positions, 3))
  geometry.computeBoundingBox()
  geometry.computeBoundingSphere()
  const built = buildChunkLod(chunk.positions, chunk.slots, chunk.indices, 0, 0, 0)
  geometry.setIndex(new BufferAttribute(built.indices, 1))
  return { ...chunk, geometry, built }
}

const renderer = {
  getRenderTarget: () => null,
  getDrawingBufferSize: (target: Vector2) => target.set(1920, 1080),
} as unknown as WebGLRenderer

function draw(mesh: Mesh, distance: number) {
  const camera = new PerspectiveCamera(42, 16 / 9, 0.1, 1e6)
  camera.position.set(0, 0, distance)
  camera.updateMatrixWorld()
  const args = [renderer, null as unknown as Scene, camera, mesh.geometry, mesh.material as MeshBasicMaterial, null!] as const
  mesh.onBeforeRender(...args)
  const drawn = { ...mesh.geometry.drawRange }
  mesh.onAfterRender(...args)
  return drawn
}

describe('static chunk LOD', () => {
  it('appends a coarse range and leaves the full-detail indices in place', () => {
    const { slots, indices, built } = makeChunk()
    const lod = built.lod!
    expect(lod.start).toBe(indices.length)
    expect(lod.count).toBeGreaterThan(0)
    expect(lod.count).toBeLessThan(indices.length / 4)
    expect(built.indices).toHaveLength(lod.start + lod.count)
    expect(built.indices.subarray(0, indices.length)).toEqual(indices)
    for (let i = lod.start; i < built.indices.length; i += 3) {
      const [a, b, c] = built.indices.subarray(i, i + 3)
      expect(new Set([a, b, c]).size).toBe(3)
      // A triangle never mixes slots, so colours and visibility stay per element.
      expect(new Set([slots[a!], slots[b!], slots[c!]]).size).toBe(1)
    }
  })

  it('leaves small chunks alone', () => {
    const { indices, built } = makeChunk(8)
    expect(built.indices).toBe(indices)
    expect(built.lod).toBeNull()
  })

  it('draws the coarse level with distance and keeps the CPU view at full detail', () => {
    const { indices, geometry, built } = makeChunk()
    const mesh = new Mesh(geometry, new MeshBasicMaterial())
    installChunkLod(mesh, built.lod)
    const full = { start: 0, count: indices.length }
    expect(draw(mesh, 50)).toEqual(full)
    expect(draw(mesh, 5_000)).toEqual(full)
    expect(draw(mesh, 7_000)).toEqual(built.lod)
    expect(geometry.drawRange).toEqual(full)
  })

  it('still raycasts full detail after a first-render hook has fired', () => {
    const { indices, geometry, built } = makeChunk()
    const mesh = new Mesh(geometry, new MeshBasicMaterial())
    installChunkLod(mesh, built.lod)
    let fired = 0
    onFirstRender([mesh], () => { fired++ })
    draw(mesh, 50_000)
    draw(mesh, 50_000)
    expect(fired).toBe(1)
    const hits = new Raycaster(new Vector3(10.6, 10.3, 5), new Vector3(0, 0, -1)).intersectObject(mesh)
    expect(hits).toHaveLength(1)
    expect(hits[0]!.faceIndex! * 3).toBeLessThan(indices.length)
  })
})
