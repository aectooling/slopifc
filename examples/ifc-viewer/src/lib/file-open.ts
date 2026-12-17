import type { IfcOpenMode } from '../types'

export function isIfcFile(file: Pick<File, 'name'>): boolean {
  return file.name.toLowerCase().endsWith('.ifc')
}

export function isGeometryImportFile(file: Pick<File, 'name'>): boolean {
  return /\.(glb|stl|obj|mtl)$/i.test(file.name)
}

export function dropModeAt(
  clientX: number,
  clientY: number,
  bounds: Pick<DOMRect, 'left' | 'top' | 'width' | 'height'>,
  hasModels: boolean,
  stacked: boolean,
): IfcOpenMode {
  if (!hasModels) return 'replace'
  if (stacked) return clientY < bounds.top + bounds.height / 2 ? 'append' : 'replace'
  return clientX < bounds.left + bounds.width / 2 ? 'append' : 'replace'
}
