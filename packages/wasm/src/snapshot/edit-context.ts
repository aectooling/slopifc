import type { IfcModel } from '../core/model.types.js'
import type { IfcEntity } from '../core/entities.types.js'
import type { IfcValue } from '../core/values.types.js'
import { modelEditingControl } from '../core/model-access.js'
import { createElementDataResolver, projectUnits, unitSymbol, modelPrecision, readElementIdentity, type IfcElementDataSnapshot } from './element-data.js'
import { ifcClassName } from './schema-presentation.js'

export type IfcEditContext = {
  revision: number; readOnlyVersion: number
  schema: string
  ifcClass: string; predefinedType: string; typeName: string; precision: number
  propertyUnits: Record<string, string>
  units: Record<string, string>; data: IfcElementDataSnapshot | undefined
  classifications: { name: string; value: string }[]
}
export type IfcPropertyScopePreview = {
  /** @deprecated Numeric presentation revision; use contentRevision. */
  revision: number;
  contentRevision: bigint; total: number;
  /** Canonical owned IDs; populated when includeIds is true. */
  productIds: bigint[];
  /** @deprecated Presentation-only safe numbers. Use productIds. */
  ids: number[]; groups: { label: string; count: number }[]
  elements: { id: bigint;
    /** @deprecated Presentation-only safe number. Use id. */
    expressID: number; ifcClass: string; name: string }[]
}
const get = (entity: IfcEntity | undefined, name: string): IfcValue | undefined => { try { return entity?.get(name) } catch { return undefined } }
const text = (entity: IfcEntity | undefined, name: string) => { const v = get(entity, name); return v?.kind === 'string' || v?.kind === 'enum' ? v.value : '' }
const refs = (value: IfcValue | undefined): bigint[] => value?.kind === 'ref' ? [value.expressID] : value?.kind === 'list' ? value.values.flatMap(refs) : []
const contexts = new WeakMap<IfcModel, Map<number, { revision: number; generation: number; value: IfcEditContext }>>()

/** Bounded presentation data, queried after the editable inspection is visible. */
export function readEditContext(model: IfcModel, id: number): IfcEditContext {
  const entities = model.getEntities(), product = entities.get(id), control = modelEditingControl(model), index = control.index()
  const revision = control.status().revision, generation = control.topologyGeneration()
  let type: IfcEntity | undefined
  if (product) index.edgesForEntityIndex(product.getEntityIndex())?.forEachTargetOfKind('type-assignment', row => { type ??= entities.at(row) })
  let predefinedType = text(product, 'PredefinedType')
  if (!predefinedType || predefinedType === 'NOTDEFINED') predefinedType = text(type, 'PredefinedType')
  if (predefinedType === 'USERDEFINED') predefinedType = text(product, 'ObjectType') || text(type, 'ElementType') || 'USERDEFINED'
  const header = { ifcClass: ifcClassName(product?.getTypeName() ?? 'IfcProduct'), predefinedType, typeName: text(type, 'Name') }
  const cache = contexts.get(model) ?? new Map()
  contexts.set(model, cache)
  const previous = cache.get(id), change = control.summary()
  // Identity-only publications cannot change units, quantities or assignments.
  // Consecutive-revision validation prevents missing an intervening unit edit.
  const identityOnly = previous?.revision === revision - 1 && !change.semanticsChanged && !change.geometryChanged
    && !!change.touchedIDs?.length && change.touchedIDs.every(target => entities.byType('IfcProduct', { includeSubtypes: true }).has(target))
  if (previous && previous.generation === generation && (previous.revision === revision || identityOnly)) {
    const value = { ...previous.value, ...header, revision, data: previous.value.data ? { ...previous.value.data, identity: readElementIdentity(model, id, true)?.identity } : undefined }
    cache.set(id, { revision, generation, value })
    return structuredClone(value)
  }
  const precision = modelPrecision(model)
  const classifications: IfcEditContext['classifications'] = []
  for (const relation of entities.byType('IfcRelAssociatesClassification')) {
    if (!refs(get(relation, 'RelatedObjects')).some(ref => ref === BigInt(id) || ref === type?.getExpressID())) continue
    const classification = entities.get(refs(get(relation, 'RelatingClassification'))[0] ?? 0n)
    const source = entities.get(refs(get(classification, 'ReferencedSource'))[0] ?? 0n)
    classifications.push({ name: text(source, 'Name') || 'Classification', value: [text(classification, 'Identification') || text(classification, 'ItemReference'), text(classification, 'Name')].filter(Boolean).join(' · ') })
  }
  const resolver = createElementDataResolver(model, index, 64, { includeContext: true })
  try {
    const data = resolver.resolve(id), propertyUnits: Record<string, string> = {}, units = Object.fromEntries(projectUnits(model))
    for (const set of data?.propertySets ?? []) {
      if (set.kind !== 'property-set') continue
      for (const propertyId of refs(get(entities.get(set.expressID), 'HasProperties'))) {
        const property = entities.get(propertyId), unit = entities.get(refs(get(property, 'Unit'))[0] ?? 0n)
        const symbol = unitSymbol(unit, model), nominal = get(property, 'NominalValue')
        const measure = nominal?.kind === 'typed' ? nominal.typeName.toUpperCase().replace(/^IFC(POSITIVE|NONNEGATIVE)?/, '').replace(/MEASURE$/, '') : ''
        propertyUnits[`${set.expressID}:${propertyId}`] = symbol ?? units[`${measure}UNIT`] ?? ''
      }
    }
    const value = { ...header, schema: model.getSchema(), revision, readOnlyVersion: revision, propertyUnits, precision, units, data, classifications }
    cache.set(id, { revision, generation, value })
    while (cache.size > 64) cache.delete(cache.keys().next().value!)
    return structuredClone(value)
  } finally { resolver.dispose() }
}

// Keep only core-resolved IDs and class counts for the current scope/revision.
// Never materialize a label per user: scrolling resolves at most 20 labels.
const scopes = new WeakMap<IfcModel, { key: string; ids: number[]; groups: IfcPropertyScopePreview['groups'] }>()
export function readPropertyScope(model: IfcModel, set: number, property: number, offset = 0, includeIds = false): IfcPropertyScopePreview {
  const revision = Number(model.edit.getRevision()), key = `${revision}:${set}:${property}`
  let cached = scopes.get(model)
  if (cached?.key !== key) {
    const ids = model.edit.visiblePropertyUsers(set, property).map(Number), groups = new Map<string, number>()
    for (const id of ids) {
      const label = ifcClassName(model.getEntities().get(id)?.getTypeName() ?? 'Removed element')
      groups.set(label, (groups.get(label) ?? 0) + 1)
    }
    cached = { key, ids, groups: [...groups].map(([label, count]) => ({ label, count })) }; scopes.set(model, cached)
  }
  const start = Number.isFinite(offset) ? Math.max(0, Math.floor(offset)) : 0
  return { revision, contentRevision: BigInt(revision), productIds: includeIds ? cached.ids.map(BigInt) : [], total: cached.ids.length, ids: includeIds ? cached.ids.slice() : [], groups: cached.groups.map(group => ({ ...group })), elements: cached.ids.slice(start, start + 20).map(expressID => {
    const entity = model.getEntities().get(expressID)
    return { id: BigInt(expressID), expressID, ifcClass: ifcClassName(entity?.getTypeName() ?? 'Removed element'), name: text(entity, 'Name') || 'Unnamed element' }
  }) }
}
