import { EDIT_SCHEMAS } from '../core/schema-tables.js'
import { AGGREGATES, ROW_IDS, ROWS, type InspectionRow } from './inspection-tables.js'
import { schemaRelease } from './release.js'

/** One aggregate dimension. An unbounded upper limit is null. */
export interface IfcAggregateInfo {
  readonly kind: string
  readonly lower: number | null
  readonly upper: number | null
  readonly unique: boolean
}

export interface IfcAttributeInfo {
  readonly name: string
  readonly optional: boolean
  readonly derived: boolean
  /** Declared IFC name, retaining aliases such as IfcLengthMeasure. */
  readonly typeName: string
  /** Resolved element kind, including for a named aggregate. */
  readonly kind: string
  /** Outermost first. Empty for non-aggregate values. */
  readonly aggregates: readonly IfcAggregateInfo[]
}

export interface IfcEntityInfo {
  readonly name: string
  readonly abstract: boolean
  readonly supertype: string | null
  readonly attributes: readonly IfcAttributeInfo[]
}

// The generator emits row IDs in EDIT_SCHEMAS entity order. Build the index
// only for releases actually inspected. Returned attributes never alias it.
const indexes: Record<string, Record<string, InspectionRow>> = {}

function inspectionIndex(release: string, entities: object): Record<string, InspectionRow> {
  if (indexes[release]) return indexes[release]
  const ids = ROW_IDS[release]!
  const index: Record<string, InspectionRow> = {}
  for (const [i, name] of Object.keys(entities).entries()) index[name] = ROWS[ids[i]!]!
  indexes[release] = index
  return index
}

/** Model-independent lookup. Entity and direct supertype names use STEP uppercase. */
export function ifcEntityInfo(typeName: string, schema = 'IFC4'): IfcEntityInfo | undefined {
  // Unicode uppercasing can turn non-ASCII characters into valid IFC identifiers.
  if (/[^\x00-\x7f]/.test(typeName) || /[^\x00-\x7f]/.test(schema)) return undefined
  const release = schemaRelease(schema)
  const table = EDIT_SCHEMAS[release]
  const name = typeName.toUpperCase()
  const entity = table?.entities[name]
  if (!table || !entity) return undefined
  const info = inspectionIndex(release, table.entities)

  const attributes: IfcAttributeInfo[] = []
  for (let owner = name; owner;) {
    const declaration = table.entities[owner]
    if (!declaration) return undefined
    const [, optional, aggregates] = info[owner]!
    for (const [field, [slot, category, base]] of Object.entries(declaration[1])) {
      const shapeId = aggregates?.[slot]
      const shape = shapeId === undefined ? undefined : AGGREGATES[shapeId]
      attributes[slot] = {
        name: field,
        optional: optional.includes(slot),
        // Redeclarations are relative to the requested entity, even for inherited slots.
        derived: entity[2]?.includes(slot) ?? false,
        typeName: base.slice(base.lastIndexOf(' ') + 1),
        kind: shape?.[0] ?? (category === 'enum' ? 'enumeration' : category === 'real' ? 'number' : category),
        aggregates: shape?.[1].map(([kind, lower, upper, unique]) => ({ kind, lower, upper, unique })) ?? [],
      }
    }
    owner = declaration[0]
  }
  return { name, abstract: info[name]![0], supertype: entity[0] || null, attributes }
}

/** Inherited STEP slots in order, including derived (*) positions, or undefined for an absent entity. */
export function ifcAttributes(typeName: string, schema = 'IFC4'): readonly IfcAttributeInfo[] | undefined {
  return ifcEntityInfo(typeName, schema)?.attributes
}
