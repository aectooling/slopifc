import { copyEditValue, encodeEditValue, editEntityId, type EditValue, type EditValueInput } from '../abi/edit-values.js'
import { editErrorContext, IfcError, namedEditError, type IfcEditErrorDetails } from '../errors.js'
import type { EditSchema } from './edit-schema.js'
import type { IfcEntityStore } from './entities.types.js'

/** `table` is the open model's schema, read from the WASM module on first use; undefined for an unknown schema. */
export type EditValidationContext = { readonly entities: IfcEntityStore; readonly schema: string; readonly table: EditSchema | undefined }
type EditSchemaTable = EditSchema | undefined
type AttributeSlotDescriptor = { name: string; kind: string; typeName: string }

const slotDescriptorCache = new WeakMap<object, Map<string, Map<number, AttributeSlotDescriptor | undefined>>>()

export function isSchemaSubtype(table: EditSchemaTable, actualUpper: string, expectedType: string): boolean {
  let type = actualUpper
  while (type) {
    if (type === expectedType) return true
    type = table?.entities[type]?.[0] ?? ''
  }
  return false
}

export function requireEditableType(table: EditSchemaTable, actual: string, id: bigint): void {
  if (table && !table.entities[actual.toUpperCase()]) namedEditError('entity_not_editable',
    `Cannot edit opaque entity ${actual} #${id}.`, { entityId: id, entityType: actual }, 'Choose an entity defined by the file schema.')
}

/** Validate schema target ancestry without building a model-wide selection. */
export function requireEditTarget(context: EditValidationContext | undefined, value: number | bigint, expectedType: string | null = 'IFCOBJECTDEFINITION', usage: 'target' | 'reference' = 'target'): bigint {
  const id = editEntityId(value)
  if (!context) return id
  const entity = context.entities.get(id)
  if (!entity) namedEditError('unknown_entity', `Cannot edit entity #${id}: entity does not exist.`, { entityId: id }, 'Look up a live element ID and retry.')
  const actual = entity.getTypeName(), { table } = context
  if (usage === 'target') requireEditableType(table, actual, id)
  if (expectedType === null || isSchemaSubtype(table, actual.toUpperCase(), expectedType)) return id
  namedEditError('wrong_entity_type', `Expected ${expectedType} target, received ${actual} #${id}.`, { entityId: id, entityType: actual, expectedType }, expectedType === 'IFCOBJECTDEFINITION' ? 'Select an IfcObjectDefinition ID: an occurrence, type or context; this operation requires an object definition.' : expectedType === 'IFCPRODUCT' ? 'Select an IfcProduct occurrence ID. These property helpers operate on occurrences, including their inherited type property sets.' : `Look up a live ${expectedType} ID for this argument and retry.`)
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
  const { table } = context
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

function domain(value: EditValue, table: EditSchemaTable, typeName?: string): void {
  if (value.kind === 'typed') { domain(value.value, table, value.name); return }
  if (value.kind === 'list') { for (const child of value.values) domain(child, table, typeName); return }
  if ((value.kind === 'real32' || value.kind === 'real64') && (!Number.isFinite(value.value) || (value.kind === 'real32' && !Number.isFinite(Math.fround(value.value))))) {
    namedEditError('invalid_value', `Non-finite ${value.kind} value: ${value.value}.`, { expectedType: typeName, expectedKind: value.kind, receivedKind: value.kind }, 'Enter a finite number; NaN and Infinity are not allowed.')
  }
  if (!typeName || value.kind === 'omitted' || value.kind === 'derived') return
  if (value.kind === 'enumeration') {
    const literals = table?.enums[typeName.toUpperCase()]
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
export function validateEditInput(value: EditValueInput, context: EditValidationContext | undefined, details: IfcEditErrorDetails | (() => IfcEditErrorDetails), expected?: { kind: string; typeName: string }): Uint8Array {
  try {
    const normalized = copyEditValue(value)
    domain(normalized, context?.table, expected?.typeName)
    return encodeEditValue(normalized)
  } catch (error) {
    if (error instanceof IfcError && error.code === 'invalid_value' && expected) {
      // The schema target takes precedence over the malformed payload's encoder kind.
      error.expectedKind = expected.kind
      error.expectedType = expected.typeName
    }
    return editErrorContext(error, typeof details === 'function' ? details() : details)
  }
}

export function validateAttributeInput(value: EditValueInput, context: EditValidationContext | undefined, id: number | bigint, index: number, requestIndex: number): Uint8Array {
  // Only lists, enumerations and numbers read the slot's declared type. Other
  // kinds look the entity up only to describe a failure, on the path below.
  const kind = value?.kind
  const slotTyped = kind === 'list' || kind === 'enum' || kind === 'enumeration' || kind === 'integer' || kind === 'real' || kind === 'real32' || kind === 'real64'
  if (!slotTyped) {
    try {
      const normalized = copyEditValue(value)
      domain(normalized, context?.table)
      return encodeEditValue(normalized)
    } catch { /* Repeat with the slot descriptor to report the failure. */ }
  }
  let entityType: string | undefined
  let descriptor: AttributeSlotDescriptor | undefined
  if (context && typeof index === 'number') {
    const { table } = context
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
