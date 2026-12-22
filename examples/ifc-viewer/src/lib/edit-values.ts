import type { EditValue } from '@aectooling/slopifc-wasm'
import { ifcEnumerationValues } from '@aectooling/slopifc-wasm/schema'

export function displayEditValue(value: EditValue): string {
  if (value.kind === 'typed') return displayEditValue(value.value)
  if (value.kind === 'boolean' || value.kind === 'logical') return String(value.value).toUpperCase()
  return 'value' in value ? String(value.value) : ''
}
/** Booleans and logicals read True, False and Unknown wherever they show. */
export function booleanText(text: string) {
  const upper = text.toUpperCase()
  if (upper === 'TRUE' || upper === 'T' || upper === 'YES') return 'True'
  if (upper === 'FALSE' || upper === 'F' || upper === 'NO') return 'False'
  return upper === 'UNKNOWN' || upper === 'U' ? 'Unknown' : text
}
const UNIT_WORDS: Record<string, string> = { m: 'metres', mm: 'millimetres', cm: 'centimetres', km: 'kilometres', ft: 'feet', in: 'inches', 'm²': 'square metres', 'm³': 'cubic metres' }
export function parseEditValue(value: EditValue, text: string, template?: EditValue, context: { label?: string; unit?: string; schema?: string; typeName?: string } = {}): EditValue {
  if (text === '') return { kind: 'omitted' }
  if (value.kind === 'omitted' && template && template.kind !== 'omitted') return parseEditValue(template, text, undefined, context)
  if (value.kind === 'typed') return { ...value, value: parseEditValue(value.value, text, undefined, { ...context, typeName: value.name }) }
  const field = context.label ?? 'Field'
  const typeName = context.typeName ?? value.kind
  // Plain words, no IFC type names: "Length: enter a number in metres, e.g. 4.2."
  const fail = (fix: string): never => { throw new Error(`${field}: ${fix}.`) }
  const numberValue = Number(text)
  const encoded = value.kind === 'real32' ? Math.fround(numberValue) : numberValue
  if ((value.kind === 'real32' || value.kind === 'real64' || value.kind === 'integer') && Number.isFinite(numberValue)) {
    if (/^IFCPOSITIVE(?:.*MEASURE|INTEGER)$/i.test(typeName) && encoded <= 0) fail('enter a number greater than zero')
    if (/^IFCNONNEGATIVE.*MEASURE$/i.test(typeName) && encoded < 0) fail('enter zero or more')
  }
  switch (value.kind) {
    case 'integer': {
      if (!/^[+-]?\d+$/.test(text.trim())) fail('enter a whole number, e.g. 3')
      const number = BigInt(text)
      if (number < -(1n << 63n) || number >= 1n << 63n) fail('enter a smaller whole number')
      return { ...value, value: number }
    }
    case 'real32': case 'real64': {
      if (!text.trim() || !Number.isFinite(numberValue) || (value.kind === 'real32' && !Number.isFinite(Math.fround(numberValue)))) fail(`enter a number${context.unit ? ` in ${UNIT_WORDS[context.unit] ?? context.unit}` : ''}, e.g. 4.2`)
      return { ...value, value: Number(text) }
    }
    case 'boolean': return { ...value, value: text === 'TRUE' }
    case 'logical': return { ...value, value: text === 'UNKNOWN' ? 'unknown' : text === 'TRUE' }
    case 'string': return { ...value, value: text }
    case 'enumeration': {
      const choices = ifcEnumerationValues(typeName, context.schema)
      if (choices && !choices.includes(text.toUpperCase())) fail(`choose one of ${choices.join(', ')}`)
      return { ...value, value: text }
    }
    case 'omitted': return { kind: 'typed', name: 'IfcLabel', value: { kind: 'string', value: text } }
    default: throw new Error('This value cannot be edited.')
  }
}
/** Canonical semantic equality, including lossless integers and scalar wrappers. */
export function editValueKey(value: EditValue): string {
  if (value.kind === 'typed') return `${value.name.toUpperCase()}(${editValueKey(value.value)})`
  if (value.kind === 'omitted') return '$'
  return JSON.stringify(value, (_, item) => typeof item === 'bigint' ? item.toString() : item)
}


/** Display the store's published scalar before inspection catches up. */
export function displayEditKey(key: string, fallback: string): string {
  if (key === '$') return ''
  const wrapper = /^[A-Z][A-Z0-9_]*\((.*)\)$/s.exec(key)
  if (wrapper) return displayEditKey(wrapper[1], fallback)
  try { return displayEditValue(JSON.parse(key) as EditValue) } catch { return fallback }
}
