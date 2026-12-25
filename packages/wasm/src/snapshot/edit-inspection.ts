import { profileSync, profileSample } from '../diagnostics/edit-profile.js'
import { modelEditingControl, modelReadViewAccess } from '../core/model-access.js'
import { SEMANTIC_EDGE_PROPERTY_DEFINITION, SEMANTIC_EDGE_TYPE_ASSIGNMENT } from '../abi/constants.js'
import type { IfcSemanticRelationIndex } from '../tables/semantic-relation-index.types.js'
import type { IfcModel } from '../core/model.types.js'
import type { IfcEntity } from '../core/entities.types.js'
import type { IfcValue } from '../core/values.types.js'
import type { EditValue } from '../abi/edit-values.js'
import { IfcInvalidArgumentError } from '../errors.js'
import { editEntityId } from '../abi/edit-values.js'

export type IfcEditableProperty = {
  set: number
  property: number
  setName: string
  name: string
  source: 'occurrence' | 'type'
  value: EditValue
  template?: EditValue | undefined
  /** Every property-set definition sharing this single-value record. */
  sharedTargets: { set: number; products: number[] }[]
  sharedCount: number
  /** Core-resolved current users, prepared for large cohorts without copying IDs. */
  visibleCount?: number | undefined
}
export type IfcEditInspection = {
  revision: number
  index: { buildMs: number; setCount: number; mostShared: { set: number; product: number; users: number } | null }
  identity: { name: string; attribute: number; value: string; omitted: boolean; invalidUtf8?: true; rawBytes?: Uint8Array }[]
  occurrenceSetNames: string[]
  globalId: string
  ownerHistory?: bigint | undefined
  properties: IfcEditableProperty[]
}

const get = (entity: IfcEntity, name: string): IfcValue | undefined => {
  try { return entity.get(name) } catch { return undefined }
}
function refs(value: IfcValue | undefined): bigint[] {
  if (value?.kind === 'ref') return [value.expressID]
  if (value?.kind === 'list') return value.values.flatMap(refs)
  if (value?.kind === 'typed') return value.values.flatMap(refs)
  return []
}
function scalar(value: IfcValue | undefined): EditValue | undefined {
  switch (value?.kind) {
    case 'omitted': return value
    case 'string':
      return value.invalidUtf8
        ? { kind: 'string', value: value.value, invalidUtf8: true, rawBytes: value.rawBytes! }
        : { kind: 'string', value: value.value }
    case 'integer': return value
    case 'real': return { kind: 'real64', value: value.value }
    case 'enum': return { kind: 'enumeration', value: value.value }
    case 'typed': {
      if (value.values.length !== 1) return undefined
      let inner = scalar(value.values[0])
      if (/^IFCBOOLEAN$/i.test(value.typeName) && value.values[0]?.kind === 'enum') inner = { kind: 'boolean', value: value.values[0].value === 'T' }
      if (/^IFCLOGICAL$/i.test(value.typeName) && value.values[0]?.kind === 'enum') inner = { kind: 'logical', value: value.values[0].value === 'U' ? 'unknown' : value.values[0].value === 'T' }
      return inner === undefined ? undefined : { kind: 'typed', name: value.typeName, value: inner }
    }
    default: return undefined
  }
}

/** Counts are indexed once per content revision from the already-owned semantic
 * columns. Property-record reuse is deliberately not a user-visible scope. */
const ownershipCache = new WeakMap<IfcModel, { revision: number; counts: Map<number, number>; metrics: IfcEditInspection['index'] }>()
const valueTemplates = new WeakMap<IfcModel, Map<number, EditValue>>()
function template(value: EditValue): EditValue {
  if (value.kind === 'typed') return { ...value, value: template(value.value) }
  if (value.kind === 'string') return { kind: 'string', value: '' }
  return value
}
function ownership(model: IfcModel, index: IfcSemanticRelationIndex, revision: number): { counts: Map<number, number>; metrics: IfcEditInspection['index'] } {
  const cached = ownershipCache.get(model)
  if (cached?.revision === revision) return cached
  const started = performance.now()
  const typeRows = new Set<number>()
  for (const type of model.getEntities().byType('IfcTypeObject', { includeSubtypes: true })) typeRows.add(type.getEntityIndex())
  const occurrences = new Map<number, number[]>()
  const { subjectEntityIndices: subjects, edgeOffsets: offsets, targetEntityIndices: targets, edgeKindCodes: kinds } = index
  for (let i = 0; i < subjects.length; i++) for (let e = offsets[i]!; e < offsets[i + 1]!; e++) {
    if (kinds[e] !== SEMANTIC_EDGE_TYPE_ASSIGNMENT) continue
    const target = targets[e]!, members = occurrences.get(target)
    if (members) members.push(subjects[i]!)
    else occurrences.set(target, [subjects[i]!])
  }
  const owners = new Map<number, Set<number>>()
  for (let i = 0; i < subjects.length; i++) for (let e = offsets[i]!; e < offsets[i + 1]!; e++) {
    if (kinds[e] !== SEMANTIC_EDGE_PROPERTY_DEFINITION) continue
    const set = targets[e]!, members = owners.get(set) ?? new Set<number>()
    const inherited = occurrences.get(subjects[i]!)
    if (inherited) for (const product of inherited) members.add(product)
    else if (!typeRows.has(subjects[i]!)) members.add(subjects[i]!)
    owners.set(set, members)
  }
  const counts = new Map([...owners].map(([set, members]) => [set, members.size]))
  let mostShared: IfcEditInspection['index']['mostShared'] = null
  for (const [row, members] of owners) if (members.size > (mostShared?.users ?? 0)) mostShared = { set: Number(model.getEntities().at(row)!.getExpressID()), product: Number(model.getEntities().at(members.values().next().value!)!.getExpressID()), users: members.size }
  profileSample('inspection.ownershipBuild', performance.now() - started)
  const metrics = { buildMs: performance.now() - started, setCount: counts.size, mostShared }
  const built = { revision, counts, metrics }; ownershipCache.set(model, built)
  return built
}

/** Owned editor values; no model-wide entity scans or product arrays on the wire. */
export function inspectEditing(model: IfcModel, data: { expressID: number | bigint }, revision: number): IfcEditInspection {
  return profileSync('inspection.total', () => inspectEditingInner(model, data, revision))
}
function inspectEditingInner(model: IfcModel, data: { expressID: number | bigint }, revision: number): IfcEditInspection {
  const entities = model.getEntities(), product = entities.get(data.expressID)!
  if (!product) {
    const error = new IfcInvalidArgumentError(`Entity #${data.expressID} no longer exists; refresh the selection.`)
    error.code = 'unknown_entity'; error.entityId = editEntityId(data.expressID); throw error
  }
  const index = modelEditingControl(model).index()
  const { counts, metrics } = ownership(model, index, modelEditingControl(model).topologyGeneration())
  const identity = [{ name: 'Name', attribute: 2 }, { name: 'Description', attribute: 3 }]
  if (entities.byType('IfcObject', { includeSubtypes: true }).has(data.expressID)) identity.push({ name: 'Object type', attribute: 4 })
  const { raw, handle } = modelReadViewAccess(model)
  const tag = get(product, 'Tag') && raw.attributeIndex(handle, raw.entityTypeID(handle, product.getEntityIndex()), 'Tag')
  if (tag !== undefined) identity.push({ name: 'Tag', attribute: tag })
  const definitions: { row: number; source: 'occurrence' | 'type' }[] = []
  const collect = (row: number, source: 'occurrence' | 'type') => index.edgesForEntityIndex(row)?.forEachTargetOfKind('property-definition', target => {
    if (!definitions.some(item => item.row === target && item.source === source)) definitions.push({ row: target, source })
  })
  collect(product.getEntityIndex(), 'occurrence')
  index.edgesForEntityIndex(product.getEntityIndex())?.forEachTargetOfKind('type-assignment', row => collect(row, 'type'))
  const properties: IfcEditableProperty[] = [], occurrenceSetNames: string[] = []
  const overrides = new Map<string, Set<string>>()
  for (const entry of definitions) {
    const definition = entities.at(entry.row)
    if (!definition || definition.getTypeName().toUpperCase() !== 'IFCPROPERTYSET') continue
    const set = Number(definition.getExpressID()), setName = definition.getString('Name') ?? ''
    if (entry.source === 'occurrence') occurrenceSetNames.push(setName)
    const names = overrides.get(setName) ?? new Set<string>()
    for (const id of refs(get(definition, 'HasProperties'))) {
      const property = entities.get(id)
      if (!property) continue
      const name = property.getString('Name') ?? ''
      if (entry.source === 'occurrence') names.add(name)
      else if (names.has(name)) continue
      if (property.getTypeName().toUpperCase() !== 'IFCPROPERTYSINGLEVALUE') continue
      const value = scalar(get(property, 'NominalValue'))
      if (value !== undefined) {
        const templates = valueTemplates.get(model) ?? new Map<number, EditValue>()
        valueTemplates.set(model, templates)
        if (value.kind !== 'omitted') templates.set(Number(id), template(value))
        const sharedCount = counts.get(entry.row) ?? 1
        const visibleCount = sharedCount >= 100 ? model.edit.visiblePropertyUserCount(set, id) : undefined
        properties.push({ set, visibleCount, property: Number(id), setName, name, source: entry.source, value, template: templates.get(Number(id)), sharedTargets: [{ set, products: [] }], sharedCount })
      }
    }
    if (entry.source === 'occurrence') overrides.set(setName, names)
  }
  return {
    revision,
    index: metrics,
    occurrenceSetNames,
    identity: identity.map(field => {
      const attr = product.get(field.attribute)
      return {
        ...field,
        value: attr.kind === 'string' || attr.kind === 'enum' ? attr.value : '',
        omitted: attr.kind === 'omitted',
        ...(attr.kind === 'string' && attr.invalidUtf8 ? { invalidUtf8: true as const, rawBytes: attr.rawBytes! } : {}),
      }
    }),
    globalId: product.getString('GlobalId') ?? '',
    ...(get(product, 'OwnerHistory')?.kind === 'ref' ? { ownerHistory: product.getRef('OwnerHistory')?.getExpressID() } : {}),
    properties,
  }
}
