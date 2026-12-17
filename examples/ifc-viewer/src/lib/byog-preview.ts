import { normalizeGeometryAsset, type IfcGeometryAsset, type ImportLossReport, type PreparedGeometryAsset } from '@aectooling/slopifc-wasm'
import { isOpeningCategory } from './instance-visibility'
import type { LoadedIfc } from '../types'
import { sceneTheme as theme } from './scene-theme'
import { BufferAttribute, BufferGeometry, Color, DoubleSide, FrontSide, Group, Mesh, MeshStandardMaterial, Vector3 } from 'three'

export function productCategory(model: LoadedIfc, id: number) {
  const rendered = model.liveIdentity?.get(id)?.['IFC class'] ?? model.instances.find(row => row.expressID === id)?.category
  if (rendered) return rendered
  const metadata = model.snapshot.metadata, index = metadata?.expressIDs.indexOf(BigInt(id)) ?? -1
  return index >= 0 && metadata ? model.snapshot.typeNames.get(metadata.typeIDs[index]) : undefined
}

export function canReplaceCategory(category: string | undefined) {
  return !!category && !isOpeningCategory(category.toUpperCase()) &&
    !/^(IFCOPENING|IFCEARTHWORKSCUT$|IFCSPACE$|IFCANNOTATION$|IFCGRID$|IFCSPATIAL|IFCBUILDING$|IFCBUILDINGSTOREY$|IFCSITE$|IFCPROJECT$|IFCSTRUCTURAL|IFCPORT$|IFCDISTRIBUTIONPORT$|IFCPROXY$|IFCEXTERNALSPATIAL|IFCFACILITY|IFCBRIDGE|IFCROAD|IFCRAILWAY|IFCMARINE|IFCALIGNMENT|IFCREFERENT$|IFCPOSITIONINGELEMENT$|IFCLINEARPOSITIONINGELEMENT$)/i.test(category)
}

export const unitScales = { m: 1, mm: 0.001, cm: 0.01, dm: 0.1, ft: 0.3048, in: 0.0254 }
export type SourceUnit = keyof typeof unitScales
export type ImportSettings = { units: SourceUnit; up: 'Y' | 'Z'; pivot: 'origin' | 'center' | 'bottom-center'; scale: number }

export async function readGeometryFiles(files: readonly File[]) {
  const assets = files.filter(file => /\.(glb|obj|stl)$/i.test(file.name))
  const materials = files.filter(file => /\.mtl$/i.test(file.name))
  if (assets.length !== 1 || materials.length > 1 || assets.length + materials.length !== files.length)
    throw new Error('Choose one GLB, STL or OBJ file. An OBJ can include one MTL file.')
  const { parseGlb, parseObj, parseStl } = await import('@aectooling/slopifc-wasm/importers')
  const file = assets[0], name = file.name.replace(/\.[^.]+$/, '')
  if (/\.obj$/i.test(file.name)) {
    const [obj, mtlText] = await Promise.all([file.text(), materials[0]?.text()])
    return parseObj(obj, { name, mtlText })
  }
  if (materials.length) throw new Error('Choose an MTL file together with its OBJ.')
  const bytes = await file.arrayBuffer()
  return /\.glb$/i.test(file.name) ? parseGlb(bytes, { name }) : parseStl(bytes, { name })
}

export function prepareImport(asset: IfcGeometryAsset, settings: ImportSettings, colors: ReadonlyMap<number, string> = new Map()) {
  return normalizeGeometryAsset({
    ...asset, upAxis: settings.up, pivot: settings.pivot,
    sourceUnits: { metresPerUnit: unitScales[settings.units] * settings.scale },
    materials: asset.materials?.map((material, index) => {
      const override = colors.get(index)
      if (!override) return material
      const { r, g, b } = new Color(override)
      return { ...material, rgba: [r, g, b, material.rgba[3]] as const }
    }),
  })
}

export function applyMaterialOverrides(asset: PreparedGeometryAsset, colors: ReadonlyMap<number, string>): PreparedGeometryAsset {
  if (!colors.size) return asset
  const materialsRgba = new Float64Array(asset.materialsRgba)
  for (const [index, hex] of colors) {
    const offset = index * 4
    if (offset + 3 >= materialsRgba.length) continue
    const { r, g, b } = new Color(hex)
    materialsRgba[offset] = r
    materialsRgba[offset + 1] = g
    materialsRgba[offset + 2] = b
  }
  return { ...asset, materialsRgba }
}

const lossCounts = {
  strippedTextures: 'Textures stripped', strippedUvSets: 'UV sets stripped',
  strippedVertexNormals: 'Vertex normals stripped', strippedVertexColors: 'Vertex colors stripped',
  nonUniformOrShearedNodesBaked: 'Non-uniform or sheared nodes baked', degenerateTrianglesRemoved: 'Degenerate triangles removed',
  strippedSkins: 'Skins stripped', strippedAnimations: 'Animations stripped', strippedMorphTargets: 'Morph targets stripped',
  droppedNonTrianglePrimitives: 'Non-triangle primitives dropped', unindexedPrimitivesSynthesized: 'Index buffers generated',
} as const

export function importWarnings(loss: ImportLossReport) {
  const rows = (Object.keys(lossCounts) as (keyof typeof lossCounts)[])
    .filter(key => loss[key] > 0).map(key => `${lossCounts[key]} · ${loss[key]}`)
  if (loss.strippedPbrChannels.length) rows.push(`PBR channels stripped · ${loss.strippedPbrChannels.join(', ')}`)
  return [...rows, ...loss.warnings]
}

/** Keep one geometry per part and one material per style across all glTF instances. */
export function createByogPreview(asset: PreparedGeometryAsset) {
  const group = new Group()
  const materials = new Map<number, MeshStandardMaterial>()
  const parts = Array.from(asset.partMaterials, (style, part) => {
    let material = materials.get(style)
    if (!material) {
      const rgba = asset.materialsRgba.subarray(style * 4, style * 4 + 4)
      const opacity = style < 0 ? 1 : rgba[3]
      material = new MeshStandardMaterial({
        color: style < 0 ? theme.importFallback : new Color(rgba[0], rgba[1], rgba[2]),
        opacity, transparent: opacity < 1, depthWrite: opacity >= 1,
        side: style < 0 || asset.materialFlags[style] ? DoubleSide : FrontSide,
      })
      materials.set(style, material)
    }
    const start = 2 * part
    const xyz = asset.positions.subarray(asset.partOffsets[start] * 3, (asset.partOffsets[start + 2] ?? asset.positions.length / 3) * 3)
    const indices = asset.indices.subarray(asset.partOffsets[start + 1] * 3, (asset.partOffsets[start + 3] ?? asset.indices.length / 3) * 3)
    const geometry = new BufferGeometry()
    geometry.setAttribute('position', new BufferAttribute(Float32Array.from(xyz), 3))
    geometry.setIndex(new BufferAttribute(indices, 1))
    geometry.computeVertexNormals()
    return new Mesh(geometry, material)
  })
  asset.nodeGroupIndices.forEach((groupIndex, node) => {
    const instance = new Group(), offset = 3 * node
    const x = new Vector3().fromArray(asset.nodeRefDirections, offset)
    const z = new Vector3().fromArray(asset.nodeAxes, offset)
    instance.matrixAutoUpdate = false
    instance.matrix.makeBasis(x, new Vector3().crossVectors(z, x), z)
      .scale(new Vector3().fromArray(asset.nodeScales, offset))
      .setPosition(new Vector3().fromArray(asset.nodePositions, offset))
    for (const part of asset.groupPartIndices.subarray(Number(asset.groupPartOffsets[groupIndex]), Number(asset.groupPartOffsets[groupIndex + 1]))) {
      instance.add(parts[part].clone())
    }
    group.add(instance)
  })
  return {
    group,
    updateColors(rgba: Float64Array) {
      for (const [style, material] of materials) {
        if (style < 0) continue
        const offset = style * 4
        if (offset + 3 >= rgba.length) continue
        material.color.setRGB(rgba[offset], rgba[offset + 1], rgba[offset + 2])
      }
    },
    dispose() {
      group.clear()
      for (const part of parts) part.geometry.dispose()
      for (const material of materials.values()) material.dispose()
    },
  }
}
