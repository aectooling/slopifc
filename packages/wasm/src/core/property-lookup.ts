import { IfcInvalidArgumentError } from '../errors.js'
import { editEntityId } from '../abi/edit-values.js'
import type { IfcEntity, IfcEntityStore } from './entities.types.js'
import type { IfcValue } from './values.types.js'

/** Infer the scalar wrapper. Zig checks the actual member against the staged definition. */
export function propertyWrapper(property: IfcEntity | undefined): string | undefined {
  let value: IfcValue | undefined
  switch (property?.getTypeName().toUpperCase()) {
    case 'IFCPROPERTYSINGLEVALUE':
      value = property.get('NominalValue')
      break
    case 'IFCPROPERTYENUMERATEDVALUE': {
      const definition = property.getRef('EnumerationReference')
      const choices = (definition ?? property).get('EnumerationValues')
      if (choices.kind === 'list') value = choices.values[0]
      break
    }
  }
  return value?.kind === 'typed' ? value.typeName.toUpperCase() : undefined
}

/** Owned IDs from a read-only name lookup; reacquire after mutations. */
export interface IfcNamedProperty {
  propertySet: bigint
  property: bigint
  inherited: boolean
}
function refs(value: IfcValue): bigint[] {
  if (value.kind === 'ref') return [value.expressID]
  return value.kind === 'list' || value.kind === 'typed' ? value.values.flatMap(refs) : []
}
/** A call-owned relationship index. Without `owners` it takes one graph pass for the entire selection;
 * an edit passes the reference index, which it needs anyway, and reads only the selection's own relationships. */
export function createPropertyNameLookup(entities: IfcEntityStore, products: readonly (number | bigint)[],
  owners?: (id: bigint, kind: 'product' | 'assigned-type') => bigint[]) {
  const requested = new Set(products.map(editEntityId))
  const direct = new Map<bigint, bigint[]>(), inherited = new Map<bigint, bigint[]>()
  const append = (map: Map<bigint, bigint[]>, id: bigint, sets: readonly bigint[]) => {
    if (!sets.length) return
    const existing = map.get(id)
    if (existing) existing.push(...sets)
    else map.set(id, [...sets])
  }
  for (const id of requested) if (!entities.get(id)) throw new IfcInvalidArgumentError(`edit: UnknownEntity; entity #${id}`)
  const types = new Map<bigint, bigint[]>()
  const typeSets = (id: bigint) => {
    if (!types.has(id)) { const type = entities.get(id); types.set(id, type && type.getAttributeCount() >= 6 ? refs(type.get('HasPropertySets')) : []) }
    return types.get(id)!
  }
  const typeObjects = entities.byType('IfcTypeObject', { includeSubtypes: true })
  for (const id of requested) if (typeObjects.has(id)) append(direct, id, typeSets(id))
  const relationSets = new Map<bigint, bigint[]>()
  const setsOfRelation = (relationId: bigint) => {
    let sets = relationSets.get(relationId)
    if (sets === undefined) {
      const relation = entities.get(relationId)
      // Product owners are already filtered by schema, including relationship subtypes.
      sets = relation && relation.getAttributeCount() >= 6 ? refs(relation.get('RelatingPropertyDefinition')) : []
      relationSets.set(relationId, sets)
    }
    return sets
  }
  const propRels = entities.byType('IfcRelDefinesByProperties', { includeSubtypes: true })
  const typeRels = entities.byType('IfcRelDefinesByType', { includeSubtypes: true })
  const useScan = !owners || (requested.size > 1 && requested.size >= propRels.getCount() + typeRels.getCount())
  if (!useScan && owners) {
    for (const id of requested) for (const relationId of owners(id, 'product')) append(direct, id, setsOfRelation(relationId))
    for (const id of requested) for (const type of owners(id, 'assigned-type')) append(inherited, id, typeSets(type))
  }
  else {
    for (const relation of propRels) {
      if (relation.getAttributeCount() < 6) continue
      const selected = refs(relation.get('RelatedObjects')).filter(id => requested.has(id))
      if (selected.length) { const sets = refs(relation.get('RelatingPropertyDefinition')); for (const id of selected) append(direct, id, sets) }
    }
    for (const relation of typeRels) {
      if (relation.getAttributeCount() < 6) continue
      const selected = refs(relation.get('RelatedObjects')).filter(id => requested.has(id))
      if (!selected.length) continue
      const sets = refs(relation.get('RelatingType')).flatMap(typeSets)
      for (const id of selected) append(inherited, id, sets)
    }
  }
  const cached = new Map<bigint, { name: string | undefined; properties: Map<string, bigint[]> }>()
  function definition(id: bigint) {
    if (!cached.has(id)) {
      const set = entities.get(id)
      if (!set) return undefined
      const quantity = set.getTypeName().toUpperCase() === 'IFCELEMENTQUANTITY'
      if ((!quantity && set.getTypeName().toUpperCase() !== 'IFCPROPERTYSET') || set.getAttributeCount() < (quantity ? 6 : 5)) return undefined
      const properties = new Map<string, bigint[]>()
      for (const propertyId of refs(set.get(quantity ? 'Quantities' : 'HasProperties'))) {
        const property = entities.get(propertyId), name = property && property.getAttributeCount() > 0 ? property.getString('Name') : undefined
        if (name !== undefined) properties.set(name, [...(properties.get(name) ?? []), propertyId])
      }
      cached.set(id, { name: set.getString('Name'), properties })
    }
    return cached.get(id)
  }
  return (id: bigint, setName: string, propertyName: string): { propertySet?: bigint; property?: bigint; inherited: boolean } => {
    let missing: { propertySet: bigint; inherited: boolean } | undefined
    for (const [sets, fromType] of [[direct.get(id) ?? [], false], [inherited.get(id) ?? [], true]] as const) {
      let match: IfcNamedProperty | undefined
      const matchingSets: bigint[] = []
      for (const setId of new Set(sets)) {
        const set = definition(setId)
        if (set?.name !== setName) continue
        matchingSets.push(setId)
        const props = set.properties.get(propertyName) ?? []
        if (props.length > 1) throw new IfcInvalidArgumentError(`edit: DuplicateProperty; entity #${id}`)
        if (props.length === 1) {
          if (match) throw new IfcInvalidArgumentError(`edit: AmbiguousOccurrenceSet; entity #${id}`)
          match = { propertySet: setId, property: props[0]!, inherited: fromType }
        }
      }
      if (match) return match
      if (!missing && matchingSets.length > 1) throw new IfcInvalidArgumentError(`edit: AmbiguousOccurrenceSet; entity #${id}`)
      if (!missing && matchingSets.length) missing = { propertySet: matchingSets[0]!, inherited: fromType }
    }
    return missing ?? { inherited: false }
  }
}
/** Occurrence properties take precedence over type-inherited values; undefined supports optional discovery. */
export function findNamedProperty(entities: IfcEntityStore, elementId: number | bigint, setName: string, propertyName: string): IfcNamedProperty | undefined {
  const found = createPropertyNameLookup(entities, [elementId])(editEntityId(elementId), setName, propertyName)
  return found.property === undefined ? undefined : found as IfcNamedProperty
}
/** Batched lookup, in input order, with one relationship pass and shared-definition decoding. */
export function findNamedProperties(entities: IfcEntityStore, ids: readonly (number | bigint)[], setName: string, propertyName: string): (IfcNamedProperty | undefined)[] {
  const lookup = createPropertyNameLookup(entities, ids)
  return ids.map(id => { const found = lookup(editEntityId(id), setName, propertyName); return found.property === undefined ? undefined : found as IfcNamedProperty })
}
