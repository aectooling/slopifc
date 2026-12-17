import type { IfcOwnedSnapshot, IfcProductStructureSnapshot, IfcRoomSnapshot } from '@aectooling/slopifc-wasm'
import { Matrix4, Vector3, type BufferGeometry } from 'three'
import type { IfcRoom, LoadedIfc, PropertySection, ViewerInstance } from '../types'
import { CATEGORICAL_COLORS } from './palettes'
import { normalizePaletteSeed } from './viewer-semantics'

function textColumn(snapshot: IfcOwnedSnapshot, name: string, row: number): string | undefined {
  const column = snapshot.metadata?.column(name)
  if (column?.kind !== 'utf8' || column.present[row] !== 1) return undefined
  const value = column.get(row)?.trim()
  return value ? value : undefined
}

/** Build the lightweight space index used by the model panel. */
export function extractRooms(
  snapshot: IfcOwnedSnapshot,
  instances: readonly ViewerInstance[],
): IfcRoom[] {
  const metadata = snapshot.metadata
  if (metadata === undefined) return []

  const rows: IfcRoomSnapshot[] = []
  for (let row = 0; row < metadata.count; row++) {
    const typeName = snapshot.typeNames.get(metadata.typeIDs[row] ?? 0)?.toUpperCase()
    if (typeName !== 'IFCSPACE') continue
    const expressID = Number(metadata.expressIDs[row] ?? 0n)
    rows.push({ expressID, name: textColumn(snapshot, 'Name', row) ?? null,
      longName: textColumn(snapshot, 'LongName', row) ?? null, levelExpressID: null })
  }
  return buildRoomsFromSnapshots(rows, snapshot.productStructure ?? [], instances)
}

export function roomLabel(id: number, short?: string | null, long?: string | null) {
  const name = short?.trim(), longName = long?.trim()
  return name && longName && name !== longName ? `${name} · ${longName}` : longName || name || `Space #${id}`
}

export function buildRoomsFromSnapshots(
  rows: readonly IfcRoomSnapshot[],
  structure: readonly IfcProductStructureSnapshot[],
  instances: readonly ViewerInstance[],
): IfcRoom[] {
  if (!rows.length) return []
  const structureByID = new Map(structure.map(item => [item.expressID, item]))
  const instanceByID = new Map(instances.map(item => [item.expressID, item]))
  const rooms = rows.map(row => {
    const { expressID } = row
    return {
      expressID,
      name: roomLabel(expressID, row.name, row.longName),
      levelExpressID: row.levelExpressID ?? structureByID.get(expressID)?.levelExpressID
        ?? instanceByID.get(expressID)?.levelExpressID
        ?? null,
      focusable: instanceByID.has(expressID),
    }
  })

  return rooms.sort((left, right) => left.name.localeCompare(right.name, undefined, { numeric: true }))
}

const AREA_NAME_ORDER = ['NetFloorArea', 'GrossFloorArea', 'NetArea', 'GrossArea', 'Area']

function formatArea(value: string): string {
  const match = value.match(/^\s*([-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[-+]?\d+)?)(.*)$/i)
  if (match === null) return value
  const amount = Number(match[1])
  return Number.isFinite(amount) ? `${amount.toFixed(1)}${match[2]}` : value
}

/** Plan area covered by one triangulated geometry after its instance transform. */
export function horizontalFootprintArea(geometry: BufferGeometry, matrix: Matrix4): number {
  const position = geometry.getAttribute('position')
  const index = geometry.getIndex()
  if (position === undefined || index === null) return 0

  const a = new Vector3()
  const b = new Vector3()
  const c = new Vector3()
  let upward = 0
  let downward = 0
  for (let offset = 0; offset + 2 < index.count; offset += 3) {
    a.fromBufferAttribute(position, index.getX(offset)).applyMatrix4(matrix)
    b.fromBufferAttribute(position, index.getX(offset + 1)).applyMatrix4(matrix)
    c.fromBufferAttribute(position, index.getX(offset + 2)).applyMatrix4(matrix)
    const crossY = (b.z - a.z) * (c.x - a.x) - (b.x - a.x) * (c.z - a.z)
    if (crossY > 0) upward += crossY * 0.5
    else downward -= crossY * 0.5
  }
  return Math.max(upward, downward)
}

/** Derive a room's plan area when its IFC quantity sets omit one. */
export function roomAreaFromGeometry(model: LoadedIfc, expressID: number): string | undefined {
  let area = 0
  const matrix = new Matrix4()
  for (const instance of model.instances) {
    if (instance.expressID !== expressID || instance.category !== 'IFCSPACE') continue
    const geometry = model.renderResources.createOverlayGeometry(instance.geometryIndex)
    if (geometry === undefined) continue
    matrix.fromArray(model.renderResources.worldMatrices, instance.instanceIndex * 16)
    area += horizontalFootprintArea(geometry, matrix)
    geometry.dispose()
  }
  return area > 0.0001 ? `${area.toFixed(1)} m²` : undefined
}

/** Pick the most useful room area from IFC quantities or area-valued properties. */
export function roomAreaFromSections(sections: readonly PropertySection[]): string | undefined {
  const rows = sections.flatMap((section) => section.rows.map((row) => ({ section, row })))
  for (const wanted of AREA_NAME_ORDER) {
    const match = rows.find(({ row }) => (
      row.name.replaceAll(/[^a-z0-9]/gi, '').toLowerCase() === wanted.toLowerCase()
      && (row.detail?.toUpperCase().includes('AREA') || /(?:m²|ft²|yd²|square)/i.test(row.value))
    ))
    if (match !== undefined) return formatArea(match.row.value)
  }
  const fallback = rows.find(({ row }) => row.detail?.toUpperCase().includes('AREA'))?.row.value
  return fallback === undefined ? undefined : formatArea(fallback)
}

/**
 * Colour rooms storey by storey in name order, cycling through the categorical
 * set: rooms numbered next to each other differ until a storey has more rooms
 * than colours. Each storey starts further along, so stacked rooms differ too.
 */
export function roomColorMap(rooms: readonly IfcRoom[], seed: number): Map<number, string> {
  const storeys = new Map<number | null, IfcRoom[]>()
  for (const room of rooms) {
    const storey = storeys.get(room.levelExpressID)
    if (storey) storey.push(room)
    else storeys.set(room.levelExpressID, [room])
  }
  const colors = new Map<number, string>()
  const levels = [...storeys.keys()].sort((left, right) => (left ?? -1) - (right ?? -1))
  levels.forEach((level, rank) => {
    const sorted = storeys.get(level)!.sort((left, right) => (
      left.name.localeCompare(right.name, undefined, { numeric: true }) || left.expressID - right.expressID
    ))
    const start = normalizePaletteSeed(seed) - 1 + rank * 5
    sorted.forEach((room, index) => colors.set(room.expressID, CATEGORICAL_COLORS[(start + index) % CATEGORICAL_COLORS.length]!))
  })
  return colors
}
