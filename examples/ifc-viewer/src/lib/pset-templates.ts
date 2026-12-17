import { ifcScalarKind, type EditValue } from '@aectooling/slopifc-wasm'
import tables from './pset-templates.generated.json'
import { parseEditValue } from './edit-values'

export type TemplateProperty = { name: string; type: string | null; kind: string | null; supported: boolean }
export type PsetTemplate = { name: string; classes: string[]; properties: TemplateProperty[] }
export const schemaRelease = (schema: string) => schema.toUpperCase().replace('IFC2X3TC1', 'IFC2X3').replace(/^IFC4ADD2(?:TC1)?$/, 'IFC4')
export function templatesFor(schema: string, classes: string[]): PsetTemplate[] {
  const templates: PsetTemplate[] = (tables as Record<string, PsetTemplate[]>)[schemaRelease(schema)] ?? []
  return classes.length ? templates.filter(template => classes.every(name => template.classes.includes(name.toUpperCase()))) : []
}
export const CUSTOM_TYPES = ['IfcLabel', 'IfcIdentifier', 'IfcText', 'IfcBoolean', 'IfcLogical', 'IfcInteger', 'IfcReal']
export function templateValue(type: string, text: string, schema: string, label = 'Property'): EditValue {
  if (text === '') return { kind: 'omitted' }
  const kind = ifcScalarKind(type, schema)
  const template: EditValue = kind === 'boolean' ? { kind: 'boolean', value: false } : kind === 'logical' ? { kind: 'logical', value: false } : kind === 'integer' ? { kind: 'integer', value: 0n } : kind === 'real' ? { kind: 'real64', value: 0 } : { kind: 'string', value: '' }
  if (!['string', 'boolean', 'logical', 'integer', 'real'].includes(kind ?? '')) throw new Error(`${label} is ${type}: requires a value editor that is not available here.`)
  if ((kind === 'boolean' || kind === 'logical') && !['TRUE', 'FALSE', ...(kind === 'logical' ? ['UNKNOWN'] : [])].includes(text.toUpperCase())) throw new Error(`${label}: enter ${kind === 'logical' ? 'TRUE, FALSE or UNKNOWN' : 'TRUE or FALSE'}.`)
  const value = parseEditValue(template, kind === 'boolean' || kind === 'logical' ? text.toUpperCase() : text, undefined, { label, typeName: type, schema })
  if ('value' in value && typeof value.value === 'number') {
    if (/Positive/i.test(type) && value.value <= 0) throw new Error(`${label}: enter a number greater than zero.`)
    if (/NonNegative/i.test(type) && value.value < 0) throw new Error(`${label}: enter zero or a positive number.`)
    if (/NormalisedRatio/i.test(type) && (value.value < 0 || value.value > 1)) throw new Error(`${label}: enter a number between 0 and 1.`)
  }
  return { kind: 'typed', name: type, value }
}

/** TSV from a spreadsheet: never guess numbers, booleans, or IFC types. */
export function parsePropertyTable(text: string): { name: string; value: string }[] {
  const input = text.replace(/^\uFEFF/, '')
  const table: string[][] = []
  let row: string[] = [], cell = '', quoted = false, closed = false
  const endCell = () => { row.push(cell); cell = ''; closed = false }
  const endRow = () => { endCell(); if (row.some(value => value.trim())) table.push(row); row = [] }
  for (let i = 0; i < input.length; i++) {
    const char = input[i]
    if (quoted) {
      if (char === '"') {
        if (input[i + 1] === '"') { cell += '"'; i++ }
        else { quoted = false; closed = true }
      } else cell += char
    } else if (char === '\t') endCell()
    else if (char === '\n' || char === '\r') { if (char === '\r' && input[i + 1] === '\n') i++; endRow() }
    else if (char === '"' && cell === '' && !closed) quoted = true
    else { if (closed) throw new Error(`Row ${table.length + 1}: unexpected text after a quoted cell.`); cell += char }
  }
  if (quoted) throw new Error('The pasted table has an unfinished quoted cell.')
  if (cell || row.length || closed) endRow()
  if (!table.length) throw new Error('Paste two columns separated by a tab: property name and value.')
  const rows = table.map((cells, index) => {
    if (cells.length !== 2 || !cells[0].trim()) throw new Error(`Row ${index + 1}: use two tab-separated columns, name and value.`)
    return { name: cells[0].trim(), value: cells[1] }
  })
  if (/^(name|property)$/i.test(rows[0].name) && /^value$/i.test(rows[0].value)) rows.shift()
  if (!rows.length) throw new Error('Paste at least one property below the header.')
  if (rows.length > 100) throw new Error('Paste up to 100 property rows at a time.')
  if (new Set(rows.map(row => row.name)).size !== rows.length) throw new Error('Each pasted property name must appear once.')
  return rows
}
