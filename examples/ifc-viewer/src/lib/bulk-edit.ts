import type { EditValue, IfcEditInspection, IfcEditableProperty } from '@aectooling/slopifc-wasm'
import { editValueKey } from './edit-values'

export const bulkFieldKey = (ids: readonly number[], field: string) => `${ids[0]}:bulk[${ids.join(',')}]:${field}`

export const valueType = (value: EditValue): string => value.kind === 'typed' ? value.name.toUpperCase() : value.kind
export const mixedCount = (values: EditValue[]) => new Set(values.map(editValueKey)).size
const uniqueProperties = (inspection: IfcEditInspection) => {
  const groups = new Map<string, IfcEditableProperty[]>()
  for (const property of inspection.properties) {
    const key = `${property.setName}\0${property.name}`
    groups.set(key, [...groups.get(key) ?? [], property])
  }
  // A name-based write must be unambiguous on every target.
  return new Map([...groups].filter(([, properties]) => properties.length === 1).map(([key, properties]) => [key, properties[0]]))
}
export function commonFields(inspections: IfcEditInspection[]) {
  const first = inspections[0]
  if (!first) return { identity: [], properties: [] }
  const identity = first.identity.flatMap(field => {
    const fields = inspections.map(inspection => inspection.identity.find(other => other.name === field.name))
    if (fields.some(other => !other)) return []
    const values: EditValue[] = fields.map(other => other!.omitted ? { kind: 'omitted' } : { kind: 'string', value: other!.value })
    return [{ ...field, value: values[0], mixed: mixedCount(values) }]
  })
  const maps = inspections.map(uniqueProperties)
  const properties = [...maps[0]].flatMap(([key, property]) => {
    const properties = maps.map(map => map.get(key))
    const expected = valueType(property.template ?? property.value)
    if (properties.some(other => !other || valueType(other.template ?? other.value) !== expected)) return []
    return [{ ...property, mixed: mixedCount(properties.map(other => other!.value)), members: properties as IfcEditableProperty[] }]
  })
  return { identity, properties }
}

export function bulkFields(ids: readonly number[], field: string, value: EditValue) {
  return Object.fromEntries(ids.map(id => [`${id}:${field}`, editValueKey(value)]))
}
