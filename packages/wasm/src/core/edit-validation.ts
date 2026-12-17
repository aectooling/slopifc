import { encodeEditValue, editEntityId, type EditValue } from '../abi/edit-values.js'
import { editErrorContext, IfcError, namedEditError, type IfcEditErrorDetails } from '../errors.js'
import { EDIT_SCHEMAS } from './edit-schema.js'
import type { IfcEntityStore } from './entities.types.js'

export type EditValidationContext = { entities: IfcEntityStore; schema: string }
type EditSchemaTable = (typeof EDIT_SCHEMAS)[string] | undefined
type AttributeSlotDescriptor = { name: string; kind: string; typeName: string }

const schemaKeyCache = new Map<string, EditSchemaTable>()
const slotDescriptorCache = new WeakMap<object, Map<string, Map<number, AttributeSlotDescriptor | undefined>>>()

export function editSchema(schema: string): EditSchemaTable {
  const cached = schemaKeyCache.get(schema)
  if (cached !== undefined) return cached
  const key = schema.toUpperCase().replace('IFC2X3TC1', 'IFC2X3').replace(/^IFC4ADD2(?:TC1)?$/, 'IFC4')
  const table = EDIT_SCHEMAS[key]
  if (table !== undefined && schemaKeyCache.size < 64) {
    schemaKeyCache.set(schema, table)
  }
  return table
}

export function isSchemaSubtype(table: EditSchemaTable, actualUpper: string, expectedType: string): boolean {
  let type = actualUpper
  while (type) {
    if (type === expectedType) return true
    type = table?.entities[type]?.[0] ?? ''
  }
  return false
}

export function requireEditableType(table: ReturnType<typeof editSchema>, actual: string, id: bigint): void {
  if (table && !table.entities[actual.toUpperCase()]) namedEditError('entity_not_editable',
    `Cannot edit opaque entity ${actual} #${id}.`, { entityId: id, entityType: actual }, 'Choose an entity defined by the file schema.')
}

/** Validate schema target ancestry without building a model-wide selection. */
export function requireEditTarget(context: EditValidationContext | undefined, value: number | bigint, expectedType = 'IFCOBJECTDEFINITION', usage: 'target' | 'reference' = 'target'): bigint {
  const id = editEntityId(value)
  if (!context) return id
  const entity = context.entities.get(id)
  if (!entity) namedEditError('unknown_entity', `Cannot edit entity #${id}: entity does not exist.`, { entityId: id }, 'Look up a live element ID and retry.')
  const actual = entity.getTypeName(), table = editSchema(context.schema)
  if (usage === 'target') requireEditableType(table, actual, id)
  if (isSchemaSubtype(table, actual.toUpperCase(), expectedType)) return id
  namedEditError('wrong_entity_type', `Expected ${expectedType} target, received ${actual} #${id}.`, { entityId: id, entityType: actual, expectedType }, expectedType === 'IFCOBJECTDEFINITION' ? 'Select an IfcObjectDefinition ID: an occurrence, type or context; property definitions and relationships are not attribute targets.' : expectedType === 'IFCPRODUCT' ? 'Select an IfcProduct occurrence ID. These property helpers operate on occurrences, including their inherited type property sets.' : `Look up a live ${expectedType} ID for this argument and retry.`)
}

/** Schema-declared literals; a fresh array prevents callers mutating shared metadata. */
export function ifcEnumerationValues(typeName: string, schema = 'IFC4'): readonly string[] | undefined {
  return editSchema(schema)?.enums[typeName.toUpperCase()]?.slice()
}

/**
 * The 0-based position of a named attribute in an entity of this IFC class, from
 * the schema (the class's own attributes, then its supertypes'); undefined when
 * the class has no such attribute or the schema does not know the class. A
 * static lookup: it reads no model.
 */
export function ifcAttributeIndex(ifcClass: string, attribute: string, schema = 'IFC4'): number | undefined {
  const table = editSchema(/^IFC4X3/i.test(schema) ? 'IFC4X3_ADD2' : schema)
  for (let type = ifcClass.toUpperCase(), depth = 0; type && depth < 64; depth++) {
    const entity = table?.entities[type]
    if (entity === undefined) return undefined
    const slot = entity[1][attribute]
    if (slot !== undefined) return slot[0]
    type = entity[0]
  }
  return undefined
}

function lookupAttributeDescriptor(table: EditSchemaTable, typeUpper: string, index: number): AttributeSlotDescriptor | undefined {
  if (!table) return undefined
  let byType = slotDescriptorCache.get(table)
  if (byType === undefined) {
    byType = new Map()
    slotDescriptorCache.set(table, byType)
  }
  let slots = byType.get(typeUpper)
  if (slots === undefined) {
    slots = new Map()
    let cursor = typeUpper
    while (cursor) {
      const entity = table.entities[cursor]
      if (!entity) break
      const attrs = entity[1]
      for (const name in attrs) {
        const entry = attrs[name]!
        const slot = entry[0]
        if (!slots.has(slot)) {
          slots.set(slot, { name, kind: entry[1], typeName: entry[2] })
        }
      }
      cursor = entity[0]
    }
    byType.set(typeUpper, slots)
  }
  return slots.get(index)
}

export function attributeDescriptor(context: EditValidationContext | undefined, id: number | bigint, index: number) {
  if (!context) return undefined
  const table = editSchema(context.schema)
  const type = context.entities.get(id)?.getTypeName().toUpperCase()
  if (!table || !type) return undefined
  return lookupAttributeDescriptor(table, type, index)
}

export function targetContext(context: EditValidationContext | undefined, id: number | bigint | undefined): IfcEditErrorDetails {
  if (id === undefined) return {}
  try {
    const entityId = editEntityId(id)
    return { entityId, entityType: context?.entities.get(entityId)?.getTypeName() }
  } catch { return {} } // Enrichment must never hide the original invalid-ID error.
}

function domain(value: EditValue, schema: string, typeName?: string): void {
  if (value.kind === 'typed') { domain(value.value, schema, value.name); return }
  if (value.kind === 'list') { for (const child of value.values) domain(child, schema, typeName); return }
  if ((value.kind === 'real32' || value.kind === 'real64') && (!Number.isFinite(value.value) || (value.kind === 'real32' && !Number.isFinite(Math.fround(value.value))))) {
    namedEditError('invalid_value', `Non-finite ${value.kind} value: ${value.value}.`, { expectedType: typeName, expectedKind: value.kind, receivedKind: value.kind }, 'Enter a finite number; NaN and Infinity are not allowed.')
  }
  if (!typeName || value.kind === 'omitted' || value.kind === 'derived') return
  if (value.kind === 'enumeration') {
    const literals = editSchema(schema)?.enums[typeName.toUpperCase()]
    if (literals && !literals.includes(value.value.toUpperCase())) {
      namedEditError('invalid_value', `${value.value} is not a member of ${typeName}.`, { expectedType: typeName, expectedKind: 'enumeration', receivedKind: value.kind }, `Choose one of: ${literals.join(', ')}.`)
    }
    return
  }
  if (value.kind !== 'integer' && value.kind !== 'real32' && value.kind !== 'real64') return
  const positive = /^IFCPOSITIVE(?:.*MEASURE|INTEGER)$/i.test(typeName)
  const nonnegative = /^IFCNONNEGATIVE.*MEASURE$/i.test(typeName)
  const encoded = value.kind === 'real32' ? Math.fround(value.value) : value.value
  if ((positive && encoded <= 0) || (nonnegative && encoded < 0)) {
    namedEditError('invalid_value', `${typeName} value ${value.value} is outside its allowed range.`, { expectedType: typeName, expectedKind: value.kind, receivedKind: value.kind }, positive ? 'Enter a value greater than zero.' : 'Enter a value greater than or equal to zero.')
  }
}

/** Validate before joining values into an anonymous native request tuple. */
export function validateEditInput(value: EditValue, context: EditValidationContext | undefined, details: IfcEditErrorDetails | (() => IfcEditErrorDetails), expected?: { kind: string; typeName: string }): Uint8Array {
  try {
    domain(value, context?.schema ?? 'IFC4', expected?.typeName)
    return encodeEditValue(value)
  } catch (error) {
    if (error instanceof IfcError && error.code === 'invalid_value' && expected) {
      // The schema target takes precedence over the malformed payload's encoder kind.
      error.expectedKind = expected.kind
      error.expectedType = expected.typeName
    }
    return editErrorContext(error, typeof details === 'function' ? details() : details)
  }
}

export function validateAttributeInput(value: EditValue, context: EditValidationContext | undefined, id: number | bigint, index: number, requestIndex: number): Uint8Array {
  // Only lists, enumerations and numbers read the slot's declared type. Other
  // kinds look the entity up only to describe a failure, on the path below.
  const slotTyped = value.kind === 'list' || value.kind === 'enumeration' || value.kind === 'integer' || value.kind === 'real32' || value.kind === 'real64'
  if (!slotTyped) {
    try { domain(value, context?.schema ?? 'IFC4'); return encodeEditValue(value) }
    catch { /* Repeat with the slot descriptor to report the failure. */ }
  }
  let entityType: string | undefined
  let descriptor: AttributeSlotDescriptor | undefined
  if (context && typeof index === 'number') {
    const table = editSchema(context.schema)
    const entity = table ? context.entities.get(id) : undefined
    if (entity) {
      entityType = entity.getTypeName()
      descriptor = lookupAttributeDescriptor(table, entityType.toUpperCase(), index)
    }
  }
  return validateEditInput(value, context, () => ({
    ...(entityType !== undefined ? { entityId: editEntityId(id), entityType } : targetContext(context, id)),
    requestIndex,
    attributeIndex: typeof index === 'number' ? index : undefined,
    attributeName: descriptor?.name,
  }), descriptor)
}
