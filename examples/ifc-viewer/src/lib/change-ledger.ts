import type { EditValue, IfcEditInspection, IfcEditLedger, IfcLedgerRow } from '@aectooling/slopifc-wasm'
import { displayEditValue } from './edit-values'

export const ABSENT_FIELD = '\u0000new property'
export type LedgerField = {
  expressID: number
  elementName: string
  field: string
  setName?: string
  set?: number
  attribute?: number
  source?: 'occurrence' | 'type'
  sharedCount?: number
}
export type LedgerRow = LedgerField & {
  key: string
  fieldKey: string
  scope: 'only this' | 'all' | 'type override' | 'added set'
  count: number
}
export type BulkLedgerGroup = { key: string; ids: number[]; field: string; setName?: string; scope?: LedgerRow['scope']; structureRecordIDs?: number[] }
export type LedgerEntry = LedgerRow & { members?: LedgerEntry[]; structureMembers?: LedgerEntry[]; before: string; after: string; kind?: 'value' | 'structure'; productIDs?: number[]; native?: IfcLedgerRow; addedSet?: LedgerEntry[] }
export type LedgerDocument = {
  values: Record<string, string>
  savedValues: Record<string, string>
  scopes: Record<string, string>
  valueVersions: Record<string, number>
  ledgerRows?: Record<string, LedgerRow>
  ledger?: IfcEditLedger
  originalLedger?: IfcEditLedger
  originalValues?: Record<string, string>
}

export function inspectionDescriptors(expressID: number, data: IfcEditInspection): Record<string, LedgerField> {
  const elementName = data.identity.find(field => field.name === 'Name')?.value || 'Element'
  const result: Record<string, LedgerField> = {}
  for (const item of data.identity) result[`${expressID}:${item.name}`] = { expressID, elementName, field: item.name, attribute: item.attribute }
  for (const item of data.properties) result[`${expressID}:${item.setName}:${item.name}`] = {
    expressID, elementName, field: item.name, setName: item.setName, set: item.set, source: item.source, sharedCount: item.visibleCount ?? item.sharedCount,
  }
  return result
}

/** Values and aliases are cached by inspection and mutation summaries, never read here. */
export function effectiveValue(doc: LedgerDocument, key: string): string | undefined {
  const scope = doc.scopes[key]
  return scope && (doc.valueVersions[scope] ?? -1) > (doc.valueVersions[key] ?? -1) ? doc.values[scope] : doc.values[key]
}

export function netChanges(doc?: LedgerDocument): LedgerEntry[] {
  if (!doc) return []
  return ledgerEntries(doc.savedValues === doc.originalValues ? doc.originalLedger : doc.ledger)
}

export function ledgerEntries(ledger?: IfcEditLedger): LedgerEntry[] {
  return (ledger?.rows ?? []).map(row => ({ ...row, native: row, expressID: row.element?.expressID ?? row.productIDs[0] ?? 0, elementName: row.element?.name ?? 'Record structure', fieldKey: `${row.productIDs[0] ?? 0}:${row.setName ? `${row.setName}:` : ''}${row.field}` }))
}

/** Decode the lossless scalar key already retained by the editor. */
export function valueFromKey(key: string): EditValue {
  if (key === '$') return { kind: 'omitted' }
  const wrapper = /^([A-Z][A-Z0-9_]*)\(([\s\S]*)\)$/.exec(key)
  if (wrapper) return { kind: 'typed', name: wrapper[1], value: valueFromKey(wrapper[2]) }
  const value = JSON.parse(key) as EditValue
  if (value.kind === 'integer') return { ...value, value: BigInt(value.value) }
  return value
}
export function ledgerValue(key: string): string {
  if (key === ABSENT_FIELD) return '(absent)'
  if (key === '$') return '(not set)'
  try { return displayEditValue(valueFromKey(key)) || '(empty)' } catch { return key }
}
export function scopeLabel(row: LedgerRow): string {
  return row.scope === 'all' ? `All ${row.count.toLocaleString()} elements` : row.scope === 'only this' ? row.count > 1 ? `Only these ${row.count.toLocaleString()} elements` : 'Only this element' : row.scope === 'type override' ? row.count > 1 ? `Type override · ${row.count} elements` : 'Type override · only this element' : `Added ${row.setName ?? 'set'} to ${row.count} ${row.count === 1 ? 'element' : 'elements'}`
}
export function historyLabel(entries: LedgerEntry[]): string {
  if (!entries.length) return 'Edit'
  const row = entries[0]
  const ids = new Set(entries.map(entry => entry.expressID))
  if (row.scope === 'added set') {
    const removing = entries.every(entry => entry.after === ABSENT_FIELD)
    const target = ids.size === 1 ? `${row.elementName} #${row.expressID}` : `${ids.size.toLocaleString()} elements`
    const properties = new Set(entries.map(entry => entry.field)).size
    return `${removing ? 'Remove' : 'Add'} ${row.setName} ${removing ? 'from' : 'to'} ${target} (${properties} ${properties === 1 ? 'property' : 'properties'})`
  }
  if (ids.size > 1) return `${row.field} on ${ids.size.toLocaleString()} elements`
  const target = row.scope === 'all' ? `on ${row.count.toLocaleString()} element${row.count === 1 ? '' : 's'}` : `of ${row.elementName} #${row.expressID}`
  return entries.length > 1 ? `${row.field} ${target} (${entries.length} fields)` : `${row.field} ${target} '${ledgerValue(row.before)}' → '${ledgerValue(row.after)}'`
}

/** A retained private set is intentional structure after its value edit is undone. */
export function structureExplanation(entry: LedgerEntry, entries: readonly LedgerEntry[]): string | undefined {
  const row = entry.native
  if (row?.kind === 'structure' && entry.setName && row.scope === 'added set' && /IFCPROPERTYSET\s*\(/i.test(row.after) && !entries.some(other => other.kind === 'value' && other.setName === entry.setName && other.productIDs?.some(id => row.productIDs.includes(id)))) {
    return `Private copy of ${entry.setName} — no value changes remain, but the copy is still separate. Use Undo / Redo to return to before the copy was made; after clearing history, reopen your last download or original file.`
  }
  return row?.explanation
}

/** UI grouping only: export/receipt/oracle projections retain the canonical rows. */
export function groupBulkChanges(entries: LedgerEntry[], groups: BulkLedgerGroup[] = []): LedgerEntry[] {
  const remaining = new Set(groupAddedSets(entries)), result: LedgerEntry[] = []
  for (const group of [...groups].reverse()) {
    if (group.field === '__addSet__') continue // Set-ID grouping also owns its structural records and atomic inverse.
    const ids = new Set(group.ids)
    const related = groups.filter(other => other.field === group.field && other.setName === group.setName && other.ids.some(id => ids.has(id)))
    const structureIDs = new Set(related.flatMap(other => other.structureRecordIDs ?? []))
    const members = [...remaining].filter(row => !row.addedSet && row.kind === 'value' && row.field === group.field && row.setName === group.setName && row.productIDs?.some(id => ids.has(id)))
    const structureMembers = [...remaining].filter(row => !row.addedSet && row.kind === 'structure' && row.native!.recordIDs.some(id => structureIDs.has(id)))
    if (!members.length && !structureMembers.length) continue
    const products = members.length ? [...new Set(members.flatMap(row => row.productIDs ?? []))] : group.ids
    if (products.length < 2) continue
    const children = [...members, ...structureMembers]
    for (const row of children) remaining.delete(row)
    const first = members[0] ?? structureMembers[0]
    const mixed = (side: 'before' | 'after') => {
      const values = new Set(members.map(row => row[side]))
      return values.size === 1 ? first[side] : JSON.stringify({ kind: 'string', value: `Mixed (${values.size} values)` })
    }
    result.push({ ...first, field: group.field, setName: group.setName, scope: group.scope ?? first.scope, key: group.key, members, structureMembers, before: mixed('before'), after: mixed('after'), count: products.length, productIDs: products, elementName: `${products.length} elements`, native: { ...first.native!, count: products.length, productIDs: products, recordIDs: [...new Set(children.flatMap(row => row.native!.recordIDs))], revert: !members.length || members.some(row => row.native?.revert === 'none') ? 'none' : first.native!.revert } })
  }
  return [...result.reverse(), ...remaining]
}

/** Group only presentation rows. Match set IDs, since names may repeat. */
export function groupAddedSets(entries: LedgerEntry[]): LedgerEntry[] {
  const consumed = new Set<LedgerEntry>(), groups = new Map<LedgerEntry, LedgerEntry>()
  const refs = (raw: string) => [...raw.replace(/'(?:''|[^'])*'|"[^"]*"|\/\*[\s\S]*?\*\//g, '').matchAll(/#(\d+)/g)].map(match => Number(match[1]))
  for (const set of entries) {
    if (set.kind !== 'structure' || set.scope !== 'added set' || !set.setName || set.before !== ABSENT_FIELD) continue
    const id = set.native!.recordIDs[0]
    const values = entries.filter(row => row.kind === 'value' && row.set === id)
    if (!values.length || values.some(row => row.before !== ABSENT_FIELD)) continue
    const propertyIDs = new Set(values.flatMap(row => row.native!.recordIDs))
    const children = entries.filter(row => row === set || values.includes(row) || row.kind === 'structure' && (
      row.native!.recordIDs.some(record => propertyIDs.has(record)) || row.before === ABSENT_FIELD && /IFCRELDEFINESBYPROPERTIES\s*\(/i.test(row.after) && refs(row.after).slice(1).includes(id)
    ))
    if (children.some(row => consumed.has(row))) continue
    const native = { ...set.native!, recordIDs: [...new Set(children.flatMap(row => row.native!.recordIDs))], set: id }
    const grouped = { ...set, key: `added-set:${id}`, field: `Added ${set.setName}${set.count > 1 ? ` to ${set.count} elements` : ''}`, elementName: set.count > 1 ? `${set.count} elements` : set.elementName, native, set: id, addedSet: children }
    groups.set(set, grouped); children.forEach(row => consumed.add(row))
  }
  return entries.flatMap(row => groups.has(row) ? [groups.get(row)!] : consumed.has(row) ? [] : [row])
}

export function addedSetProperties(entry: LedgerEntry): LedgerEntry[] {
  const unique = new Map<number, LedgerEntry>()
  for (const row of entry.addedSet ?? []) if (row.kind === 'value') unique.set(row.native!.property ?? row.native!.recordIDs[0], row)
  return [...unique.values()]
}

export function bulkStructureDescription(entry: LedgerEntry): string {
  const rows = entry.structureMembers ?? []
  const created = new Set(rows.filter(row => row.before === ABSENT_FIELD).flatMap(row => row.native!.recordIDs)).size
  const changed = new Set(rows.flatMap(row => row.native!.recordIDs)).size - created
  return [created ? `${created} new IFC record${created === 1 ? '' : 's'}` : '', changed ? `${changed} changed IFC record${changed === 1 ? '' : 's'}` : ''].filter(Boolean).join(' · ')
}
