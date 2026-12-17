import { Box3, Matrix4, Mesh, Vector3 } from 'three'
import { describe, expect, it, vi } from 'vitest'
import { applyMaterialOverrides, canReplaceCategory, createByogPreview, importWarnings, prepareImport, readGeometryFiles } from './byog-preview'
import { placementBasisMatrix } from './byog-placement'

const obj = new File(['usemtl Red\nv 0 0 0\nv 1000 0 0\nv 0 2000 0\nf 1 2 3'], 'panel.OBJ')
const mtl = new File(['newmtl Red\nKd 1 0 0\nd 0.5'], 'panel.MTL')
const settings = { units: 'mm', up: 'Y', pivot: 'bottom-center', scale: 1 } as const

describe('BYOG preview', () => {
  it('pairs one OBJ and MTL in either order and rejects ambiguous batches', async () => {
    const asset = await readGeometryFiles([mtl, obj])
    expect(asset.name).toBe('panel')
    expect(asset.materials?.[0].rgba).toEqual([1, 0, 0, 0.5])
    for (const files of [[mtl], [obj, obj], [obj, mtl, mtl], [mtl, new File([], 'x.glb')]]) {
      await expect(readGeometryFiles(files)).rejects.toThrow()
    }
    await expect(readGeometryFiles([new File(['invalid'], 'bad.glb')])).rejects.toThrow()
  })

  it('updates units, pivot and colors independently of the source', async () => {
    const raw = await readGeometryFiles([obj, mtl])
    const prepared = prepareImport(raw, settings, new Map([[0, '#00ff00']]))
    const preview = createByogPreview(prepared)
    try {
      const box = new Box3().setFromObject(preview.group)
      expect(box.getSize(new Vector3()).toArray()).toEqual([1, 0, 2])
      expect(box.min.toArray()).toEqual([-0.5, 0, 0])
      expect(Array.from(prepared.materialsRgba)).toEqual([0, 1, 0, 0.5])
      expect(raw.materials?.[0].rgba).toEqual([1, 0, 0, 0.5])
      expect(() => prepareImport(raw, { ...settings, scale: NaN }, new Map())).toThrow()
      expect(prepareImport(raw, { ...settings, scale: 2 }, new Map()).positions[3]).toBe(2)
    } finally { preview.dispose() }
  })

  it('shares GPU resources across nodes and disposes each once', async () => {
    const raw = await readGeometryFiles([obj])
    const asset = prepareImport({ ...raw, nodes: [{ partIndices: [0] }, { partIndices: [0] }] }, settings, new Map())
    const preview = createByogPreview(asset)
    const [a, b] = preview.group.children.map(node => node.children[0] as Mesh)
    expect(a.geometry).toBe(b.geometry)
    expect(a.material).toBe(b.material)
    const geometry = vi.spyOn(a.geometry, 'dispose'), material = vi.spyOn(a.material as import('three').Material, 'dispose')
    preview.dispose()
    expect(geometry).toHaveBeenCalledTimes(1)
    expect(material).toHaveBeenCalledTimes(1)
    expect(preview.group.children).toHaveLength(0)
  })

  it('shows parser losses together with warnings from normalization', async () => {
    const raw = await readGeometryFiles([new File(['v 0 0 0\nv 1 0 0\nv 0 1 0\nvn 0 0 1\nf 1//1 2//1 3//1'], 'test.obj')])
    const part = { ...raw.parts[0], indices: new Uint32Array([0, 1, 2, 0, 0, 1]) }
    const prepared = prepareImport({ ...raw, parts: [part] }, settings, new Map())
    expect(importWarnings(prepared.lossReport)).toEqual(expect.arrayContaining(['Vertex normals stripped · 1', 'Degenerate triangles removed · 1']))
  })

  it('rejects non-IfcElement categories and resolves Axis=(±1,0,0) placements safely', () => {
    expect(canReplaceCategory('IfcWall')).toBe(true)
    expect(canReplaceCategory('IfcBuildingElementProxy')).toBe(true)
    for (const denied of [
      'IfcOpeningElement', 'IfcSpace', 'IfcBuildingStorey', 'IfcStructuralCurveMember',
      'IfcStructuralSurfaceMember', 'IfcPort', 'IfcDistributionPort', 'IfcProxy',
      'IfcExternalSpatialElement', 'IfcFacility', 'IfcBridge', 'IfcRoad', 'IfcAlignment', 'IfcReferent',
    ]) {
      expect(canReplaceCategory(denied)).toBe(false)
    }

    // Axis = (+1, 0, 0) with omitted RefDirection defaults RefDirection to (0, 1, 0) instead of failing.
    const posX = placementBasisMatrix(new Vector3(1000, 0, 0), 0.001, new Vector3(1, 0, 0))
    expect(posX.determinant()).toBeCloseTo(1, 6)
    expect(new Vector3(0, 0, 1).applyMatrix4(posX).toArray().map(v => Number(v.toFixed(6)))).toEqual([2, 0, 0])
    const negX = placementBasisMatrix(new Vector3(0, 0, 0), 1, new Vector3(-1, 0, 0))
    expect(negX.determinant()).toBeCloseTo(1, 6)
    // Near-collinear z and ref must throw rather than blowing up floating-point noise.
    expect(() => placementBasisMatrix(new Vector3(), 1, new Vector3(0, 0, 1), new Vector3(1e-16, 0, 1))).toThrow()
    expect(() => placementBasisMatrix(new Vector3(), 1, new Vector3(0, 0, 0))).toThrow()
    expect(posX).toBeInstanceOf(Matrix4)
  })

  it('updates material colors in place and bakes mirrored glTF nodes accurately', async () => {
    const raw = await readGeometryFiles([obj, mtl])
    const base = prepareImport({ ...raw, nodes: [{ partIndices: [0], matrix: [-1, 0, 0, 0, 0, 2, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1] }] }, settings)
    const preview = createByogPreview(base)
    try {
      const overridden = applyMaterialOverrides(base, new Map([[0, '#0000ff']]))
      expect(Array.from(overridden.materialsRgba)).toEqual([0, 0, 1, 0.5])
      expect(Array.from(base.materialsRgba)).toEqual([1, 0, 0, 0.5])
      preview.updateColors(overridden.materialsRgba)
      const mesh = preview.group.children[0].children[0] as Mesh
      expect((mesh.material as import('three').MeshStandardMaterial).color.getHexString()).toBe('0000ff')
      const box = new Box3().setFromObject(preview.group)
      expect(box.getSize(new Vector3()).toArray().map(v => Number(v.toFixed(4)))).toEqual([1, 0, 4])
    } finally { preview.dispose() }
  })
})
