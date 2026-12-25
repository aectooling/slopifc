import { editIdentityCache as identities, editIdentityInvalidations, type EditLedgerIdentity } from '../core/edit-identity-cache.js'
import type { IfcModel } from '../core/model.types.js'
import type { IfcEditDiff, IfcDiffBaseline } from '../core/edit-diff.js'
import type { EditValue } from '../core/property-editor.js'

export const ABSENT_EDIT_FIELD = '\u0000new property'
export type IfcLedgerElement = EditLedgerIdentity
export type IfcLedgerRow = {
  key: string; kind: 'value' | 'structure'; field: string; setName?: string
  before: string; after: string; productIDs: number[]; element: IfcLedgerElement | null
  set?: number; property?: number; attribute?: number; source?: 'occurrence' | 'type'
  scope: 'only this' | 'all' | 'type override' | 'added set'; count: number
  revert: 'attribute' | 'definition' | 'products' | 'none'; recordIDs: number[]; explanation?: string
}
export type IfcEditLedger = IfcEditDiff & { rows: IfcLedgerRow[]; affectedIDs: number[]; computeMs?: number }
export type IfcEditLedgers = { saved: IfcEditLedger; original: IfcEditLedger }
export type IfcLedgerElements = { total: number; groups: { label: string; count: number }[]; elements: IfcLedgerElement[] }

/** Lexical boundaries for an already-validated core record; opaque literals and
 * comments cannot introduce false attributes or references. Core owns parsing. */
export function editRecordArguments(raw: string): string[] {
  let quote = '', comment = false, depth = 0, start = -1
  const result: string[] = []
  for (let i = 0; i < raw.length; i++) {
    const char = raw[i]!, next = raw[i + 1]
    if (comment) { if (char === '*' && next === '/') { comment = false; i++ }; continue }
    if (quote) {
      if (char === quote) {
        if (quote === "'") {
          let peek = i + 1
          while (raw[peek] === '\r' || raw[peek] === '\n') peek++
          if (raw[peek] === "'") { i = peek; continue }
          quote = ''
        } else if (next === quote) i++
        else quote = ''
      }
      continue
    }
    if (char === '/' && next === '*') { comment = true; i++; continue }
    if (char === "'" || char === '"') { quote = char; continue }
    if (char === '(') { if (depth++ === 0) start = i + 1 }
    else if (char === ')') { if (--depth === 0) { if (start !== i) result.push(raw.slice(start, i).trim()); return result } }
    else if (char === ',' && depth === 1) { result.push(raw.slice(start, i).trim()); start = i + 1 }
  }
  return result
}
const recordType = (raw: string | null) => raw?.replace(/\/\*[\s\S]*?\*\//g, '').match(/=\s*([\w]+)/)?.[1]?.toUpperCase() ?? ''
function parseRefs(raw: string): number[] {
  const tokens = /'(?:'[\r\n]*'|[^'])*'|"[^"]*"|\/\*[\s\S]*?\*\/|#(\d+)/g
  const ids: number[] = []
  let match: RegExpExecArray | null
  // Consume opaque text and references in one pass. On large relationship
  // lists, retaining the match array for each ID raises the worker's GC cost.
  while ((match = tokens.exec(raw)) !== null) if (match[1] !== undefined) ids.push(Number(match[1]))
  return ids
}
function stepString(raw: string): string {
  let page = 'iso-8859-1'
  const decodeByte = (byte: number) => byte < 160 || page === 'iso-8859-1' ? String.fromCharCode(byte) : new TextDecoder(page).decode(new Uint8Array([byte]))
  // ISO 10303-21 §5.2/§5.6: raw CR/LF inside a string literal are ignored before escape decoding.
  const body = raw.slice(1, -1).replace(/[\r\n]+/g, '')
  return body.replace(/''|\\[NF]\\|\\X2\\(?:[\dA-Fa-f]{4})*\\X0\\|\\X4\\(?:[\dA-Fa-f]{8})*\\X0\\|\\P[A-I]\\|\\S\\[\s\S]|\\X\\[\dA-Fa-f]{2}|\\\\/g, token => {
    if (token === "''") return "'"
    if (token === '\\N\\' || token === '\\F\\') return ''
    if (token === '\\\\') return '\\'
    if (token.startsWith('\\P')) { page = `iso-8859-${token.charCodeAt(2) - 64}`; return '' }
    if (token.startsWith('\\S\\')) return decodeByte(token.charCodeAt(3) + 128)
    // ISO 10303-21: \X\xx always decodes as ISO 8859-1 (U+0000..U+00FF), ignoring \PA\..\PI\.
    if (token.startsWith('\\X\\')) return String.fromCharCode(parseInt(token.slice(3), 16))
    const width = token[2] === '2' ? 4 : 8, hex = token.slice(4, -4), codes: number[] = []
    for (let i = 0; i < hex.length; i += width) codes.push(parseInt(hex.slice(i, i + width), 16))
    return width === 4 ? String.fromCharCode(...codes) : String.fromCodePoint(...codes)
  })
}
export function editTokenValue(token: string): EditValue {
  const raw = token.replace(/'(?:'[\r\n]*'|[^'])*'|"[^"]*"|\/\*[\s\S]*?\*\//g, value => value.startsWith('/*') ? '' : value).trim()
  if (raw === '$') return { kind: 'omitted' }
  if (raw === '*') return { kind: 'derived' }
  if (raw.startsWith("'")) return { kind: 'string', value: stepString(raw) }
  const typed = /^([\w]+)\s*\(/.exec(raw)
  if (typed) {
    let value = editTokenValue(raw.slice(typed[0].length, -1))
    const name = typed[1]!.toUpperCase()
    if (name === 'IFCBOOLEAN' && value.kind === 'enumeration') value = { kind: 'boolean', value: value.value.toUpperCase() === 'T' }
    if (name === 'IFCLOGICAL' && value.kind === 'enumeration') value = { kind: 'logical', value: value.value.toUpperCase() === 'U' ? 'unknown' : value.value.toUpperCase() === 'T' }
    return { kind: 'typed', name, value }
  }
  if (/^\.[\w]+\.$/.test(raw)) return { kind: 'enumeration', value: raw.slice(1, -1) }
  if (/^[+-]?\d+$/.test(raw)) return { kind: 'integer', value: BigInt(raw) }
  if (Number.isFinite(Number(raw))) return { kind: 'real64', value: Number(raw) }
  throw new Error('The changed value is not a scalar editor value.')
}
export function editTokenKey(raw: string | undefined): string {
  if (raw === undefined) return ABSENT_EDIT_FIELD
  try {
    const key = (v: EditValue): string => v.kind === 'typed' ? `${v.name.toUpperCase()}(${key(v.value)})` : v.kind === 'omitted' ? '$' : JSON.stringify(v, (_, item) => typeof item === 'bigint' ? String(item) : item)
    return key(editTokenValue(raw))
  } catch { return raw }
}
type RecordView = { id: number; type: string; args: string[] }
type RefKind = 'property' | 'set' | 'type' | 'product' | 'assigned-type'
const isType = (type: string) => type.endsWith('TYPE') || type.endsWith('STYLE')
function refreshIdentityLabels(model: IfcModel) {
  const pending = editIdentityInvalidations.get(model), labels = identities.get(model)
  if (!pending || !labels) return
  editIdentityInvalidations.delete(model)
  if (pending.all) { labels.clear(); return }
  for (const id of pending.ids) {
    labels.delete(Number(id))
    const kind = model.getEntities().get(id)?.getTypeName().toUpperCase()
    // Type names/assignments affect product labels. A removed record might
    // have been an assignment, so invalidate conservatively in that case.
    if (!kind || kind.endsWith('TYPE') || kind.endsWith('STYLE')) { labels.clear(); return }
  }
}
export function ledgerElement(model: IfcModel, id: number, assignedTypeName?: string): IfcLedgerElement {
  const cache = identities.get(model) ?? new Map<number, IfcLedgerElement>()
  identities.set(model, cache)
  const cached = cache.get(id)
  if (cached) return cached
  const entity = model.getEntities().get(id)
  let typeName = assignedTypeName ?? ''
  if (assignedTypeName === undefined) for (const type of model.edit.referenceOwners(BigInt(id), 'assigned-type')) { typeName = model.getEntities().get(type)?.getString(2) ?? ''; break }
  const result = { expressID: id, name: entity?.getString(2) || 'Unnamed element', ifcClass: entity?.getTypeName() || 'Removed element', globalId: entity?.getString(0) || '', typeName }
  cache.set(id, result); return result
}

/** Presentation is a pure projection of the core's record diff and its current
 * reference index. Baseline references are current edges reversed by the same
 * authoritative diff. No inspector cache or user navigation participates. */
/** Prepare schema membership queries used by identity rows. The selections
 * are discarded; no product/set ownership is retained in JavaScript. */
export function prepareEditLedger(model: IfcModel): void {
  for (const type of ['IfcProduct', 'IfcObject', 'IfcElement']) model.getEntities().byType(type, { includeSubtypes: true }).getCount()
}

function ledgerReads() {
  return {
    references: new Map<string, number[]>(),
    referenceSets: new Map<string, ReadonlySet<number>>(),
    current: new Map<number, RecordView | null>(),
    owners: new Map<string, number[]>(),
    visibleUsers: new Map<string, number[]>(),
  }
}

export function buildEditLedgers(model: IfcModel): IfcEditLedgers {
  const reads = ledgerReads()
  const saved = buildEditLedger(model, 'saved', reads)
  const original = saved.baselineRevision === 0
    ? { ...saved, baseline: 'original' as const, computeMs: 0 }
    : buildEditLedger(model, 'original', reads)
  return { saved, original }
}

export function buildEditLedger(model: IfcModel, baseline: IfcDiffBaseline, reads = ledgerReads()): IfcEditLedger {
  const started = performance.now()
  // A split can touch a relationship with thousands of references. Its token
  // lists are immutable within this core-diff projection; parse each list once.
  // This cache dies with the query and never retains element/set ownership.
  const { references, current } = reads
  const refs = (raw: string | undefined): number[] => {
    if (raw === undefined) return []
    let result = references.get(raw)
    if (!result) { result = parseRefs(raw); references.set(raw, result) }
    return result
  }
  const refSet = (raw = ''): ReadonlySet<number> => {
    let result = reads.referenceSets.get(raw)
    if (!result) { result = new Set(refs(raw)); reads.referenceSets.set(raw, result) }
    return result
  }
  const diff = model.edit.diff(baseline)
  refreshIdentityLabels(model)
  const changes = new Map(diff.records.map(record => [Number(record.expressID), record]))
  const prior = new Map<number, RecordView | null>(), referenceCache = new Map<string, number[]>()
  const read = (id: number, before = false): RecordView | null => {
    const cache = before ? prior : current
    if (cache.has(id)) return cache.get(id)!
    const change = changes.get(id)
    if (before && !change) return read(id)
    const raw = change ? before ? change.before : change.after : model.getEntities().get(id)?.rawLine()
    const text = raw instanceof Uint8Array ? new TextDecoder().decode(raw) : raw
    const value = text ? { id, type: recordType(text), args: editRecordArguments(text) } : null
    cache.set(id, value); return value
  }
  const inverseEdges = (record: RecordView | null, kind: RefKind): [number, number][] => {
    if (!record) return []
    if (kind === 'property' && record.type === 'IFCPROPERTYSET') return refs(record.args[4]).map(id => [id, record.id])
    if (kind === 'set' && (record.type === 'IFCRELDEFINESBYPROPERTIES' || isType(record.type))) return refs(record.args[5]).map(id => [id, record.id])
    if (kind === 'product' && record.type === 'IFCRELDEFINESBYPROPERTIES') return refs(record.args[4]).map(id => [id, record.id])
    if (record.type === 'IFCRELDEFINESBYTYPE') {
      if (kind === 'type') return refs(record.args[5]).flatMap(type => refs(record.args[4]).map(id => [type, id] as [number, number]))
      if (kind === 'assigned-type') return refs(record.args[4]).flatMap(id => refs(record.args[5]).map(type => [id, type] as [number, number]))
    }
    return []
  }
  type EdgeDelta = { remove: number[]; add: number[] }
  const edgeDeltas = new Map<RefKind, Map<number, EdgeDelta>>()
  const deltas = (kind: RefKind) => {
    let result = edgeDeltas.get(kind)
    if (result) return result
    result = new Map(); edgeDeltas.set(kind, result)
    const add = (target: number, owner: number, direction: 'remove' | 'add') => {
      let delta = result!.get(target)
      if (!delta) { delta = { remove: [], add: [] }; result!.set(target, delta) }
      delta[direction].push(owner)
    }
    for (const record of diff.records) {
      const previous = read(Number(record.expressID), true), current = read(Number(record.expressID))
      if (kind === 'product' && (previous?.type === 'IFCRELDEFINESBYPROPERTIES' || current?.type === 'IFCRELDEFINESBYPROPERTIES')) {
        // Every product edge in this relationship has the same owner. A split
        // of a 17k-user set must not allocate 34k tuples and stringify each pair
        // twice just to find the one membership that changed.
        const oldIDs = refSet(previous?.type === 'IFCRELDEFINESBYPROPERTIES' ? previous.args[4] : undefined)
        const currentIDs = refSet(current?.type === 'IFCRELDEFINESBYPROPERTIES' ? current.args[4] : undefined)
        const owner = Number(record.expressID)
        for (const id of currentIDs) if (!oldIDs.has(id)) add(id, owner, 'remove')
        for (const id of oldIDs) if (!currentIDs.has(id)) add(id, owner, 'add')
        continue
      }
      const old = inverseEdges(previous, kind), now = inverseEdges(current, kind)
      const oldKeys = new Set(old.map(([target, owner]) => `${target}:${owner}`)), nowKeys = new Set(now.map(([target, owner]) => `${target}:${owner}`))
      for (const [target, owner] of now) if (!oldKeys.has(`${target}:${owner}`)) add(target, owner, 'remove')
      for (const [target, owner] of old) if (!nowKeys.has(`${target}:${owner}`)) add(target, owner, 'add')
    }
    return result
  }
  const owners = (id: number, kind: RefKind, before = false): number[] => {
    const key = `${kind}:${id}`
    const cache = before ? referenceCache : reads.owners
    if (cache.has(key)) return cache.get(key)!
    if (before) {
      const current = owners(id, kind), delta = deltas(kind).get(id)
      if (!delta) { referenceCache.set(key, current); return current }
      const values = new Set(current)
      for (const owner of delta.remove) values.delete(owner)
      for (const owner of delta.add) values.add(owner)
      const result = [...values]; referenceCache.set(key, result); return result
    }
    const result = model.edit.referenceOwners(BigInt(id), kind).map(Number)
    cache.set(key, result); return result
  }
  const routing = new Set<number>()
  for (const record of diff.records) for (const side of [false, true]) {
    const item = read(Number(record.expressID), side)
    if (item?.type === 'IFCRELDEFINESBYPROPERTIES' || item?.type === 'IFCRELDEFINESBYTYPE') for (const id of refs(item.args[4])) routing.add(id)
  }
  const sets = new Set<number>(), keys = new Set<string>()
  const text = (raw: string | undefined) => raw?.startsWith("'") ? stepString(raw) : raw ?? ''
  for (const record of diff.records) for (const before of [false, true]) {
    const item = read(Number(record.expressID), before)
    if (item?.type === 'IFCPROPERTYSINGLEVALUE') for (const set of owners(item.id, 'property', before)) {
      sets.add(set); keys.add(`${text(read(set, before)?.args[2])}\u0001${text(item.args[0])}`)
    }
    if (item?.type === 'IFCPROPERTYSET') sets.add(item.id)
    if (item?.type === 'IFCRELDEFINESBYPROPERTIES') for (const id of refs(item.args[5])) sets.add(id)
  }
  // Pure membership edits can change existing values without editing a scalar.
  if (!keys.size) for (const set of sets) for (const before of [false, true]) for (const property of refs(read(set, before)?.args[4])) {
    const p = read(property, before)
    if (p?.type === 'IFCPROPERTYSINGLEVALUE') keys.add(`${text(read(set, before)?.args[2])}\u0001${text(p.args[0])}`)
  }
  type Binding = { set: number; property: number; source: 'occurrence' | 'type'; value: string }
  const productField = (product: number, key: string, before: boolean, typeOnly = false): Binding | undefined => {
    const definitions: { set: number; source: 'occurrence' | 'type' }[] = []
    if (!typeOnly) for (const rel of owners(product, 'product', before)) for (const set of refs(read(rel, before)?.args[5])) definitions.push({ set, source: 'occurrence' })
    for (const type of owners(product, 'assigned-type', before)) for (const set of refs(read(type, before)?.args[5])) definitions.push({ set, source: 'type' })
    for (const definition of definitions) {
      const set = read(definition.set, before)
      for (const id of refs(set?.args[4])) {
        const property = read(id, before)
        if (property?.type === 'IFCPROPERTYSINGLEVALUE' && `${text(set?.args[2])}\u0001${text(property.args[0])}` === key) return { ...definition, property: id, value: editTokenKey(property.args[2]) }
      }
    }
    return undefined
  }
  // Scalar-only revisions cannot change ownership. Project each changed
  // definition to its current native visibility cohort once, without creating
  // one before/after binding object for every product in a 17k shared edit.
  const scalarOnly = diff.records.every(change => {
    const item = read(Number(change.expressID))
    return change.kind === 'modified' && (item?.type === 'IFCPROPERTYSINGLEVALUE'
      ? change.attributes.every(attribute => attribute.attribute === 2)
      : !item?.type.startsWith('IFCPROPERTY') && !item?.type.startsWith('IFCREL') && change.attributes.every(attribute => [2, 3, 4, 7].includes(attribute.attribute)))
  })
  const visibleCache = reads.visibleUsers
  const visibleUsers = (set: number, property: number) => {
    const key = `${set}:${property}`
    let ids = visibleCache.get(key)
    if (!ids) { ids = model.edit.visiblePropertyUsers(BigInt(set), BigInt(property)).map(Number); visibleCache.set(key, ids) }
    return ids
  }
  const bindings = new Map<string, Binding>()
  const binding = (value: Binding | undefined, before: boolean): Binding | undefined => {
    if (!value) return value
    const key = `${before}:${value.set}:${value.property}:${value.source}`
    const existing = bindings.get(key)
    if (existing) return existing
    bindings.set(key, value); return value
  }
  const setUsers = (set: number, before: boolean): { ids: number[]; source: 'occurrence' | 'type' }[] => owners(set, 'set', before).flatMap(owner => {
    const item = read(owner, before)
    return !item ? [] : [{ ids: item.type === 'IFCRELDEFINESBYPROPERTIES' ? refs(item.args[4]) : owners(owner, 'type', before), source: item.type === 'IFCRELDEFINESBYPROPERTIES' ? 'occurrence' as const : 'type' as const }]
  })
  const routed = new Set<number>()
  let cohortProjection = !scalarOnly && diff.records.every(change => {
    const record = read(Number(change.expressID)) ?? read(Number(change.expressID), true)
    if (!record) return false
    if (record.type === 'IFCPROPERTYSINGLEVALUE') return change.kind !== 'modified' || change.attributes.every(attribute => attribute.attribute === 2)
    if (record.type === 'IFCPROPERTYSET') return change.kind !== 'modified' || change.attributes.every(attribute => attribute.attribute === 4)
    if (record.type === 'IFCRELDEFINESBYPROPERTIES') return change.kind !== 'modified' || change.attributes.every(attribute => [4, 5].includes(attribute.attribute))
    return change.kind === 'modified' && !record.type.startsWith('IFCREL') && !isType(record.type) && change.attributes.every(attribute => [2, 3, 4, 7].includes(attribute.attribute))
  })
  const route = (ids: Iterable<number>, unchanged?: ReadonlySet<number>) => {
    for (const id of ids) {
      if (unchanged?.has(id)) continue
      routed.add(id)
      if (routed.size > 100) { cohortProjection = false; break }
    }
  }
  const setKeys = (id: number, before: boolean) => {
    const set = read(id, before)
    for (const property of refs(set?.args[4])) {
      const field = read(property, before)
      if (field?.type === 'IFCPROPERTYSINGLEVALUE') keys.add(`${text(set?.args[2])}\u0001${text(field.args[0])}`)
    }
  }
  // Include fields affected only by topology, even when another scalar field
  // changed in the same history. This candidate list comes from record deltas.
  for (const change of diff.records) {
    const old = read(Number(change.expressID), true), now = read(Number(change.expressID))
    if ((now ?? old)?.type === 'IFCRELDEFINESBYPROPERTIES') {
      for (const id of refs(old?.args[5])) setKeys(id, true)
      for (const id of refs(now?.args[5])) setKeys(id, false)
    }
    if ((now ?? old)?.type === 'IFCPROPERTYSET') {
      if (!old || !now || old.args[2] !== now.args[2]) { setKeys(Number(change.expressID), true); setKeys(Number(change.expressID), false) }
      else {
        const oldIDs = refSet(old.args[4]), ids = refSet(now.args[4])
        for (const id of oldIDs) if (!ids.has(id)) keys.add(`${text(old.args[2])}\u0001${text(read(id, true)?.args[0])}`)
        for (const id of ids) if (!oldIDs.has(id)) keys.add(`${text(now.args[2])}\u0001${text(read(id)?.args[0])}`)
      }
    }
  }
  if (cohortProjection) for (const change of diff.records) {
    const old = read(Number(change.expressID), true), now = read(Number(change.expressID))
    if ((now ?? old)?.type === 'IFCRELDEFINESBYPROPERTIES') {
      const a = refSet(old?.args[4]), b = refSet(now?.args[4])
      const changedSet = old?.args[5] !== now?.args[5]
      route(a, changedSet ? undefined : b)
      if (cohortProjection) route(b, changedSet ? undefined : a)
    }
    if ((now ?? old)?.type === 'IFCPROPERTYSET') {
      const oldNames = new Set(refs(old?.args[4]).map(id => text(read(id, true)?.args[0]))), names = new Set(refs(now?.args[4]).map(id => text(read(id)?.args[0])))
      const differentNames = oldNames.size !== names.size || [...oldNames].some(name => !names.has(name))
      if (differentNames || !old || !now) {
        for (const group of [...setUsers(Number(change.expressID), true), ...setUsers(Number(change.expressID), false)]) route(group.ids)
      }
      const oldIDs = refSet(old?.args[4]), ids = refSet(now?.args[4])
      for (const id of oldIDs) if (!ids.has(id)) keys.add(`${text(old?.args[2])}\u0001${text(read(id, true)?.args[0])}`)
      for (const id of ids) if (!oldIDs.has(id)) keys.add(`${text(now?.args[2])}\u0001${text(read(id)?.args[0])}`)
    }
    if (!cohortProjection) break
  }
  const maps = [new Map<string, Map<number, Binding>>(), new Map<string, Map<number, Binding>>()] as const
  if (!scalarOnly && !cohortProjection) for (const before of [true, false]) for (const id of sets) {
    const set = read(id, before)
    if (!set) continue
    for (const propertyID of refs(set.args[4])) {
      const property = read(propertyID, before)
      if (property?.type !== 'IFCPROPERTYSINGLEVALUE') continue
      const key = `${text(set.args[2])}\u0001${text(property.args[0])}`
      if (!keys.has(key)) continue
      const fields = maps[before ? 0 : 1].get(key) ?? new Map<number, Binding>()
      maps[before ? 0 : 1].set(key, fields)
      const visible = read(id) && read(propertyID) ? new Set(visibleUsers(id, propertyID)) : null
      const value = editTokenKey(property.args[2])
      for (const users of setUsers(id, before)) {
        const cohort = binding({ set: id, property: propertyID, source: users.source, value }, before)!
        for (const product of users.ids) {
        if (!before && visible && !visible.has(product)) continue
        if (before && users.source === 'type') {
          if (routing.has(product)) { if (productField(product, key, true)?.property !== propertyID) continue }
          else if (visible && !visible.has(product)) continue
        }
        const existing = fields.get(product)
        if (!existing || users.source === 'occurrence') fields.set(product, cohort)
        }
      }
    }
  }
  const rows: IfcLedgerRow[] = [], affected = new Set<number>(), valueRecords = new Set<number>()
  let sharedAffected: number[] | undefined
  if (scalarOnly) for (const change of diff.records) {
    const item = read(Number(change.expressID))
    if (item?.type !== 'IFCPROPERTYSINGLEVALUE') continue
    const previous = read(item.id, true)!, before = editTokenKey(previous.args[2]), after = editTokenKey(item.args[2])
    if (before === after) continue
    for (const set of owners(item.id, 'property')) {
      const ids = model.edit.visiblePropertyUsers(BigInt(set), BigInt(item.id)).map(Number).sort((a, b) => a - b)
      if (!ids.length) continue
      const setName = text(read(set)?.args[2]), field = text(item.args[0]), id = ids[0]!
      const source = owners(set, 'set').some(owner => isType(read(owner)?.type ?? '')) ? 'type' as const : 'occurrence' as const
      rows.push({ key: `value:${setName}\u0001${field}:${id}`, kind: 'value', field, setName, before, after, productIDs: ids,
        element: ledgerElement(model, id), set, property: item.id, source, scope: ids.length > 1 ? 'all' : 'only this', count: ids.length,
        revert: 'definition', recordIDs: [item.id] })
      valueRecords.add(item.id)
      if (!sharedAffected && !affected.size) sharedAffected = ids
      else {
        if (sharedAffected) { for (const product of sharedAffected) affected.add(product); sharedAffected = undefined }
        for (const product of ids) affected.add(product)
      }
    }
  }
  if (cohortProjection) for (const key of keys) {
    const [setName = '', field = ''] = key.split('\u0001')
    type Cohort = { old: Binding | undefined; current: Binding | undefined; ids: number[] }
    const cohorts = new Map<string, Cohort>()
    const add = (old: Binding | undefined, current: Binding | undefined, ids: number[]) => {
      if ((old?.value ?? ABSENT_EDIT_FIELD) === (current?.value ?? ABSENT_EDIT_FIELD) || !ids.length) return
      const signature = JSON.stringify([old?.value, old?.source, current?.value, current?.set, current?.property, current?.source])
      const existing = cohorts.get(signature)
      if (existing) existing.ids.push(...ids)
      else cohorts.set(signature, { old, current, ids })
    }
    for (const id of sets) {
      const set = read(id), oldSet = read(id, true)
      if (!set || !oldSet || text(set.args[2]) !== setName) continue
      const previous = refs(oldSet.args[4]).map(id => read(id, true)).find(property => property?.type === 'IFCPROPERTYSINGLEVALUE' && text(property.args[0]) === field)
      if (!previous) continue // New fields' current users are routed individually.
      for (const propertyID of refs(set.args[4])) {
        const property = read(propertyID)
        if (property?.type !== 'IFCPROPERTYSINGLEVALUE' || text(property.args[0]) !== field) continue
        const before = editTokenKey(previous.args[2]), after = editTokenKey(property.args[2])
        if (before === after) continue
        const source = owners(id, 'set').some(owner => isType(read(owner)?.type ?? '')) ? 'type' as const : 'occurrence' as const
        const ids = visibleUsers(id, propertyID).filter(product => !routed.has(product))
        add({ set: id, property: previous.id, source, value: before }, { set: id, property: propertyID, source, value: after }, ids)
      }
    }
    for (const id of routed) add(productField(id, key, true), productField(id, key, false), [id])
    for (const cohort of cohorts.values()) {
      const binding = cohort.current ?? cohort.old!, ids = cohort.ids.sort((a, b) => a - b), id = ids[0]!
      const complete = cohort.current && visibleUsers(binding.set, binding.property).length === ids.length
      rows.push({ key: `value:${key}:${id}`, kind: 'value', field, setName, before: cohort.old?.value ?? ABSENT_EDIT_FIELD, after: cohort.current?.value ?? ABSENT_EDIT_FIELD,
        productIDs: ids, element: ledgerElement(model, id), set: binding.set, property: binding.property, source: binding.source,
        scope: !cohort.old ? 'added set' : cohort.old.source === 'type' && cohort.current?.source === 'occurrence' ? 'type override' : complete && ids.length > 1 ? 'all' : 'only this', count: ids.length,
        revert: !cohort.old || !cohort.current ? 'none' : complete ? 'definition' : 'products', recordIDs: [binding.property] })
      valueRecords.add(binding.property); for (const product of ids) affected.add(product)
    }
  }
  if (!scalarOnly && !cohortProjection) for (const key of keys) {
    const a = maps[0].get(key) ?? new Map<number, Binding>(), b = maps[1].get(key) ?? new Map<number, Binding>()
    type Group = { old: Binding | undefined; current: Binding | undefined; ids: number[] }
    const groups = new Map<Binding | undefined, Map<Binding | undefined, Group>>()
    for (const product of new Set([...a.keys(), ...b.keys()])) {
      const old = a.get(product) ?? binding(productField(product, key, true), true), now = b.get(product) ?? binding(productField(product, key, false), false)
      if ((old?.value ?? ABSENT_EDIT_FIELD) === (now?.value ?? ABSENT_EDIT_FIELD)) continue
      let currentGroups = groups.get(old)
      if (!currentGroups) { currentGroups = new Map(); groups.set(old, currentGroups) }
      let group = currentGroups.get(now)
      if (!group) { group = { old, current: now, ids: [] }; currentGroups.set(now, group) }
      group.ids.push(product)
    }
    for (const currentGroups of groups.values()) for (const group of currentGroups.values()) {
      const binding = group.current ?? group.old!, [setName = '', field = ''] = key.split('\u0001')
      const ids = group.ids.sort((a, b) => a - b), id = ids[0]!
      const complete = group.current && visibleUsers(binding.set, binding.property).length === ids.length
      const all = ids.length > 1 && complete
      const row: IfcLedgerRow = { key: `value:${key}:${id}`, kind: 'value', field, setName, before: group.old?.value ?? ABSENT_EDIT_FIELD, after: group.current?.value ?? ABSENT_EDIT_FIELD,
        productIDs: ids, element: ledgerElement(model, id), set: binding.set, property: binding.property, source: binding.source,
        scope: !group.old ? 'added set' : group.old.source === 'type' && group.current?.source === 'occurrence' ? 'type override' : all ? 'all' : 'only this', count: ids.length,
        revert: !group.old || !group.current ? 'none' : complete ? 'definition' : 'products', recordIDs: [binding.property] }
      rows.push(row); valueRecords.add(binding.property); for (const product of ids) affected.add(product)
    }
  }
  for (const record of diff.records) {
    const id = Number(record.expressID), item = read(id) ?? read(id, true)!, structural = item.type === 'IFCPROPERTYSET' || item.type.startsWith('IFCREL') || record.kind !== 'modified'
    const entity = model.getEntities().get(id)
    const isProduct = entity && !item.type.startsWith('IFCPROPERTY') && !item.type.startsWith('IFCREL') && model.getEntities().byType('IfcProduct', { includeSubtypes: true }).has(id)
    const identity = new Map([[2, 'Name'], [3, 'Description']])
    if (isProduct && model.getEntities().byType('IfcObject', { includeSubtypes: true }).has(id)) identity.set(4, 'Object type')
    if (isProduct && model.getEntities().byType('IfcElement', { includeSubtypes: true }).has(id)) identity.set(7, 'Tag')
    if (isProduct && record.kind === 'modified') for (const attribute of record.attributes) if (identity.has(attribute.attribute)) {
      if (editTokenKey(attribute.before ?? undefined) === editTokenKey(attribute.after ?? undefined)) continue
      const field = identity.get(attribute.attribute)!, element = ledgerElement(model, id)
      rows.push({ key: `identity:${id}:${attribute.attribute}`, kind: 'value', field, before: editTokenKey(attribute.before ?? undefined), after: editTokenKey(attribute.after ?? undefined), productIDs: [id], element, attribute: attribute.attribute, scope: 'only this', count: 1, revert: 'attribute', recordIDs: [id] }); affected.add(id); valueRecords.add(id)
    }
    if (structural || !valueRecords.has(id)) {
      let products: number[] = []
      if (item.type === 'IFCPROPERTYSET') products = [...new Set([...setUsers(id, false), ...setUsers(id, true)].flatMap(group => group.ids))]
      else if (item.type.startsWith('IFCRELDEFINES')) {
        const live = refSet(read(id)?.args[4])
        products = [...live]
        for (const previous of refSet(read(id, true)?.args[4])) if (!live.has(previous)) products.push(previous)
      }
      else if (item.type === 'IFCPROPERTYSINGLEVALUE') products = [...new Set(rows.filter(row => row.kind === 'value' && row.recordIDs.includes(id)).flatMap(row => row.productIDs))]
      else if (isType(item.type)) products = [...new Set([...owners(id, 'type'), ...owners(id, 'type', true)])]
      else if (isProduct) products = [id]
      for (const product of products) affected.add(product)
      const setName = item.type === 'IFCPROPERTYSET' ? text(item.args[2]) : undefined
      const sameAsType = setName && products.length === 1 && refs(item.args[4]).every(property => {
        const value = read(property), key = `${setName}\u0001${text(value?.args[0])}`, inherited = productField(products[0]!, key, false, true)
        return inherited?.source === 'type' && inherited.value === editTokenKey(value?.args[2])
      })
      const setOwners = setName ? owners(id, 'set').length ? owners(id, 'set') : owners(id, 'set', true) : []
      const typeSet = setOwners.some(owner => isType((read(owner) ?? read(owner, true))?.type ?? ''))
      const label = setName ? `${typeSet ? 'Type' : 'Occurrence'} ${setName}` : item.type === 'IFCPROPERTYSINGLEVALUE' ? `Property ${text(item.args[0])}` : item.type === 'IFCRELDEFINESBYPROPERTIES' ? 'Property set links' : `${item.type} record`
      rows.push({ key: `structure:${id}`, kind: 'structure', field: label, ...(setName ? { setName } : {}), before: record.before ?? ABSENT_EDIT_FIELD, after: record.after ?? ABSENT_EDIT_FIELD,
        productIDs: products, element: products.length ? ledgerElement(model, products[0]!) : null, scope: record.kind === 'added' && item.type === 'IFCPROPERTYSET' ? 'added set' : products.length > 1 ? 'all' : 'only this', count: products.length, revert: 'none', recordIDs: [id],
        explanation: `${record.kind === 'added' ? 'Added' : record.kind === 'removed' ? 'Removed' : 'Changed'} structure. ${sameAsType ? 'Occurrence set has the same value as its type. ' : ''}The IFC records differ even if field values are equal. Use Undo / Redo for this structural change. After clearing history, reopen your last download or original file to discard structural edits.` })
    }
  }
  return { ...diff, rows, affectedIDs: sharedAffected ? affected.size ? [...new Set([...sharedAffected, ...affected])].sort((a, b) => a - b) : sharedAffected : [...affected].sort((a, b) => a - b), computeMs: performance.now() - started }
}

export function editLedgerElements(model: IfcModel, ids: number[], filter = '', offset = 0, limit = 50): IfcLedgerElements {
  // Synchronize publications made through the raw adapter before using labels.
  model.edit.getRevision()
  refreshIdentityLabels(model)
  const query = foldFilter(filter), groups = new Map<string, number>(), elements: IfcLedgerElement[] = []
  let total = 0
  // Resolve type labels once per current type cohort within this request. This
  // is a presentation cache, never a retained element/set ownership graph.
  const typeNames = new Map<number, string>()
  for (const id of ids) {
    if (!identities.get(model)?.has(id) && !typeNames.has(id)) {
      const type = model.edit.referenceOwners(BigInt(id), 'assigned-type')[0]
      if (type === undefined) typeNames.set(id, '')
      else {
        const label = model.getEntities().get(type)?.getString(2) ?? ''
        for (const product of model.edit.referenceOwners(type, 'type')) typeNames.set(Number(product), label)
      }
    }
    const element = ledgerElement(model, id, typeNames.get(id))
    if (query && !foldFilter(`${element.name} ${element.ifcClass} ${element.globalId} ${element.typeName} #${id}`).includes(query)) continue
    const group = `${element.ifcClass}${element.typeName ? ` · ${element.typeName}` : ''}`
    groups.set(group, (groups.get(group) ?? 0) + 1)
    if (total >= offset && elements.length < (limit === 0 ? Infinity : Math.min(100, limit))) elements.push(element)
    total++
  }
  return { total, groups: [...groups].map(([label, count]) => ({ label, count })), elements }
}

/** Lower-case for the element filter. Final sigma folds to sigma so `ΟΣ`
 * matches `ος` and `οσ` alike, as in the native ledger. */
function foldFilter(text: string): string {
  return text.toLocaleLowerCase().replace(/ς/g, 'σ')
}
