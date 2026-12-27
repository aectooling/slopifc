/**
 * Schema lookups that need no model or WASM module. They carry the schema
 * tables, so they are not part of the main entry.
 */
import { EDIT_SCHEMAS } from '../core/schema-tables.js'
import { schemaRelease } from './release.js'

export { ifcEntityInfo, ifcAttributes } from './inspection.js'
export type { IfcAggregateInfo, IfcAttributeInfo, IfcEntityInfo } from './inspection.js'

function schemaTable(schema: string) {
  return EDIT_SCHEMAS[schemaRelease(schema)]
}

/** Schema-declared literals; a fresh array prevents callers mutating shared metadata. */
export function ifcEnumerationValues(typeName: string, schema = 'IFC4'): readonly string[] | undefined {
  return schemaTable(schema)?.enums[typeName.toUpperCase()]?.slice()
}

/**
 * The 0-based position of a named attribute in an entity of this IFC class, from
 * the schema (the class's own attributes, then its supertypes'); undefined when
 * the class has no such attribute or the schema does not know the class. A
 * static lookup: it reads no model.
 */
export function ifcAttributeIndex(ifcClass: string, attribute: string, schema = 'IFC4'): number | undefined {
  const table = schemaTable(/^IFC4X3/i.test(schema) ? 'IFC4X3_ADD2' : schema)
  for (let type = ifcClass.toUpperCase(), depth = 0; type && depth < 64; depth++) {
    const entity = table?.entities[type]
    if (entity === undefined) return undefined
    const slot = entity[1][attribute]
    if (slot !== undefined) return slot[0]
    type = entity[0]
  }
  return undefined
}
