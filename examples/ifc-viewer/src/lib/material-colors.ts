import { Color } from 'three'
import type { IfcRenderData } from '@aectooling/slopifc-wasm'
import { CATEGORICAL_COLORS, GLAZING_COLOR, MATERIAL_COLORS } from './palettes'

export type ViewerMaterial = {
  key: string
  name: string
  normalizedName?: string
  ifcColor: string
  ifcOpacity: number
  diagramOpacity: number
  suggestedColor: string
}

const materialCache = new WeakMap<IfcRenderData, Map<number, ViewerMaterial>>()

function normalize(value: string): string {
  return value.normalize('NFKC').trim().replace(/\s+/g, ' ').toUpperCase()
}

function hashKey(key: string): number {
  let hash = 2166136261
  for (let index = 0; index < key.length; index++) {
    hash = Math.imul(hash ^ key.charCodeAt(index), 16777619)
  }
  return hash >>> 0
}

function materialName(renderData: IfcRenderData, materialIndex: number): string {
  const name = renderData.materials.name(materialIndex)?.trim()
  if (name == null || name === '' || name.toLowerCase() === 'default') return 'Unassigned'
  if (name.toLowerCase() === 'material') return 'Unnamed material'
  return name
}

function curatedColor(normalizedName: string): string | undefined {
  return MATERIAL_COLORS.find((entry) => (
    entry.words.some((word) => normalizedName.includes(word))
  ))?.color
}

function unknownColor(normalizedName: string): string {
  return CATEGORICAL_COLORS[hashKey(normalizedName) % CATEGORICAL_COLORS.length]!
}

export function viewerMaterial(
  renderData: IfcRenderData,
  materialIndex: number,
): ViewerMaterial {
  let materials = materialCache.get(renderData)
  if (materials === undefined) {
    materials = new Map()
    materialCache.set(renderData, materials)
  }
  const cached = materials.get(materialIndex)
  if (cached !== undefined) return cached

  const offset = materialIndex * 4
  const red = renderData.materials.rgba[offset] ?? 0.8
  const green = renderData.materials.rgba[offset + 1] ?? 0.8
  const blue = renderData.materials.rgba[offset + 2] ?? 0.8
  const ifcOpacity = renderData.materials.rgba[offset + 3] ?? 1
  const name = materialName(renderData, materialIndex)
  const normalizedName = normalize(name)
  const key = `${normalizedName}\u0000${red.toFixed(5)},${green.toFixed(5)},${blue.toFixed(5)},${ifcOpacity.toFixed(5)}`
  const glass = curatedColor(normalizedName) === GLAZING_COLOR
  const material = {
    key,
    name,
    normalizedName,
    ifcColor: `#${new Color(red, green, blue).getHexString()}`,
    ifcOpacity,
    diagramOpacity: glass
      ? Math.max(0.5, Math.min(0.68, ifcOpacity))
      : Math.max(0.82, ifcOpacity),
    suggestedColor: curatedColor(normalizedName) ?? unknownColor(normalizedName),
  }
  materials.set(materialIndex, material)
  return material
}

export function diagramColorMap(materials: Iterable<ViewerMaterial>): Map<string, string> {
  const unique = new Map<string, ViewerMaterial>()
  for (const material of materials) unique.set(material.key, material)
  const entries = [...unique.values()].map(material => ({
    material,
    normalizedName: material.normalizedName ?? normalize(material.name),
  }))
  entries.sort((left, right) => (
    left.normalizedName.localeCompare(right.normalizedName) || left.material.key.localeCompare(right.material.key)
  ))
  const colors = new Map<string, string>()
  const usedUnknownColors = new Set<string>()
  for (const { material, normalizedName } of entries) {
    const curated = curatedColor(normalizedName)
    if (curated !== undefined) {
      colors.set(material.key, curated)
      continue
    }
    let colorIndex = CATEGORICAL_COLORS.indexOf(
      material.suggestedColor as typeof CATEGORICAL_COLORS[number],
    )
    if (colorIndex < 0) colorIndex = 0
    while (usedUnknownColors.has(CATEGORICAL_COLORS[colorIndex]!)) {
      colorIndex = (colorIndex + 1) % CATEGORICAL_COLORS.length
      if (usedUnknownColors.size >= CATEGORICAL_COLORS.length) break
    }
    const color = CATEGORICAL_COLORS[colorIndex]!
    usedUnknownColors.add(color)
    colors.set(material.key, color)
  }
  return colors
}
