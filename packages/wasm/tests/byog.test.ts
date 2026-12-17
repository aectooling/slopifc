import { Worker as NodeWorker } from 'node:worker_threads'
import { readFileSync } from 'node:fs'
import { describe, expect, it, vi } from 'vitest'
import { createSlopIfc, normalizeGeometryAsset, type IfcGeometryAsset } from '../src/index.js'
import { parseObj, parseStl, parseGlb } from '../src/importers/index.js'

const geometry = (): IfcGeometryAsset => ({
  sourceUnits: 'm',
  upAxis: 'Y',
  parts: [
    {
      positions: new Float32Array([0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]),
      indices: new Uint32Array([0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3]),
    },
  ],
})
const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

// Exercise the shipped worker entry point in a separate Node JS realm.
class WorkerBridge extends EventTarget {
  private readonly thread: NodeWorker
  constructor() {
    super()
    const entry = new URL('../dist/parser.worker.js', import.meta.url).href
    const source = `import {parentPort} from 'node:worker_threads'
      globalThis.self=globalThis
      globalThis.postMessage=(m,o)=>parentPort.postMessage(m,o?.transfer)
      await import(${JSON.stringify(entry)})
      parentPort.on('message',data=>globalThis.onmessage({data}))`
    this.thread = new NodeWorker(new URL('data:text/javascript,' + encodeURIComponent(source)))
    this.thread.on('message', (data) => this.dispatchEvent(new MessageEvent('message', { data })))
    this.thread.on('error', (error) =>
      this.dispatchEvent(Object.assign(new Event('error'), { message: error.message })),
    )
  }
  postMessage(message: unknown, transfer: ArrayBuffer[]) {
    this.thread.postMessage(message, transfer)
  }
  terminate() {
    void this.thread.terminate()
  }
}

describe('BYOG', () => {
  it.each([false, true])('publishes and rolls back atomically, worker=%s', async (worker) => {
    if (worker) vi.stubGlobal('Worker', WorkerBridge)
    const runtime = await createSlopIfc({ wasmBinary })
    const seed = await runtime.createModel()
    const { spatial } = seed.edit.bootstrap({
      projectName: 'Test',
      spatial: { site: 'Site', building: 'Building', storey: 'Level' },
    })
    const bytes = seed.edit.save()
    seed.close()
    const session = await runtime.openSession(bytes, { worker })
    try {
      const asset = normalizeGeometryAsset(geometry())
      const r = {
        asset,
        name: 'Chair',
        storeyId: spatial!.storey,
        placement: { position: [0, 0, 0] as const },
      }
      const original = await session.save()
      const before = await session.getRevision()
      await expect(session.placeGeometry([r, { ...r, ifcClass: 'IfcElement' }])).rejects.toThrow()
      expect(await session.getRevision()).toBe(before)
      expect(await session.save()).toEqual(original)
      const result = await session.placeGeometry([r, { ...r, name: 'Chair 2' }], {
        expectedRevision: before,
        transferBuffers: true,
      })
      expect(asset.positions.byteLength).toBe(0)
      expect(result.productIds.length).toBe(2)
      expect(result.representationMapIds.length).toBe(1)
      expect(result.revision).toBe(before + 1n)
      const replaced = await session.replaceProductGeometry({
        productId: result.productIds[0]!,
        asset: geometry(),
      })
      expect(replaced.revision).toBe(before + 2n)
      expect(replaced.productIds[0]).toBe(result.productIds[0])
    } finally {
      session.dispose()
      vi.unstubAllGlobals()
    }
  })
  it('rotates axes, shifts the pivot and retains only outward watertight solids', () => {
    const a = geometry()
    const p = normalizeGeometryAsset({ ...a, sourceUnits: 'mm', pivot: 'center' })
    expect(p.partClosed[0]).toBe(1)
    expect(p.nodePositions[2]).toBeCloseTo(-0.0005)
    expect(p.positions[8]).toBeCloseTo(0.001)
    for (const bad of [NaN, Infinity]) {
      const invalid = geometry()
      invalid.parts[0]!.positions[0] = bad
      expect(() => normalizeGeometryAsset(invalid)).toThrow()
    }
    for (const indices of [
      [1, 1, 2],
      [1, 2, 5],
    ])
      expect(() =>
        normalizeGeometryAsset({ ...a, parts: [{ ...a.parts[0]!, indices: Uint32Array.from(indices) }] }),
      ).toThrow()
    expect(() => normalizeGeometryAsset({ ...a, nodes: [{ parent: 0, partIndices: [0] }] })).toThrow()
    const open = normalizeGeometryAsset({
      ...a,
      parts: [{ ...a.parts[0]!, indices: new Uint32Array([0, 1, 2, 0, 2, 1, 0, 1, 2]) }],
    })
    expect(open.partClosed[0]).toBe(0)
  })
  it('bakes a reflected group once and bakes shears into their own parts', () => {
    const mirror = [1, 0, 0, 0, 0, -1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    const shear = [...mirror]
    shear[4] = 0.2
    const p = normalizeGeometryAsset({
      ...geometry(),
      nodes: [{}, { matrix: mirror }, { matrix: mirror }, { matrix: shear }].map((n) => ({
        ...n,
        partIndices: [0],
      })),
    })
    expect([...p.nodeGroupIndices]).toEqual([0, 1, 1, 2])
    expect([...p.nodeMirrored]).toEqual([0, 0, 0, 0])
    expect(p.lossReport.nonUniformOrShearedNodesBaked).toBe(1)
  })
  it('triangulates a concave OBJ and reports missing or discarded attributes', () => {
    const a = parseObj(
      'mtllib a.mtl\nv 0 0 0\nv 3 0 0\nv 3 3 0\nv 2 1 0\nv 0 3 0\nvt 1 0\nvn 0 0 1\nusemtl Red\nf -5 -4 -3 -2 -1',
      { mtlText: 'newmtl Red\nKd .5 0 0\nTr .25\nmap_Kd t.png' },
    )
    expect(a.parts[0]!.indices.length).toBe(9)
    expect(a.materials![0]!.rgba[0]).toBeCloseTo(0.21404114)
    expect(a.materials![0]!.rgba[3]).toBe(0.75)
    expect(a.lossReport).toMatchObject({ strippedTextures: 1, strippedUvSets: 1, strippedVertexNormals: 1 })
    expect(() => parseStl(new Uint8Array(84))).toThrow()
    expect(() => parseGlb(new Uint8Array(20))).toThrow()
  })
  it('orthogonalizes f32 rotations, welds signed-zero STL vertices, and rejects direct duplicate parts', async () => {
    const f32Rot = [1, 0, 5e-7, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    const norm = normalizeGeometryAsset({ ...geometry(), nodes: [{ partIndices: [0], matrix: f32Rot }] })
    const dotXZ =
      norm.nodeRefDirections[0]! * norm.nodeAxes[0]! +
      norm.nodeRefDirections[1]! * norm.nodeAxes[1]! +
      norm.nodeRefDirections[2]! * norm.nodeAxes[2]!
    expect(Math.abs(dotXZ)).toBeLessThan(1e-12)
    const asciiStl = [
      'solid tet',
      'facet normal 0 0 -1\nouter loop\nvertex -0.0 0 0\nvertex 0 1 0\nvertex 1 0 0\nendloop\nendfacet',
      'facet normal 0 -1 0\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 0 1\nendloop\nendfacet',
      'facet normal -1 0 0\nouter loop\nvertex 0 -0.0 0\nvertex 0 0 1\nvertex 0 1 0\nendloop\nendfacet',
      'facet normal 1 1 1\nouter loop\nvertex 1 0 0\nvertex 0 1 0\nvertex 0 0 1\nendloop\nendfacet',
      'endsolid tet',
    ].join('\n')
    const stlNorm = normalizeGeometryAsset(parseStl(new TextEncoder().encode(asciiStl)))
    expect(stlNorm.partClosed[0]).toBe(1)
    const runtime = await createSlopIfc({ wasmBinary })
    const m = await runtime.createModel()
    try {
      const { spatial } = m.edit.bootstrap({
        projectName: 'Test',
        spatial: { site: 'Site', building: 'Building', storey: 'Level' },
      })
      const placed = m.edit.placeGeometry({
        asset: norm,
        storeyId: spatial!.storey,
        name: 'Rot',
        placement: { position: [0, 0, 0] },
      })
      expect(placed.productIds.length).toBe(1)
      expect(() =>
        m.edit.placeGeometry({
          asset: { ...geometry(), nodes: [{ partIndices: [0, 0] }] },
          storeyId: spatial!.storey,
          name: 'Dup',
          placement: { position: [0, 0, 0] },
        }),
      ).toThrow()
    } finally {
      m.close()
    }
  })
})
