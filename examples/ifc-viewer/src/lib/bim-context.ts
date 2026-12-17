import { ifcScalarKind, type EditValue, type IfcEditContext } from '@aectooling/slopifc-wasm'

export function withBimUnit(value: string, unit?: string | null): string {
  return unit ? `${value}${/^[°′″]/.test(unit) ? '' : ' '}${unit}` : value
}

export function compactType(value: EditValue | string | undefined, schema = 'IFC4'): string {
  const name = typeof value === 'object' ? value.kind === 'typed' ? value.name : value.kind : value ?? ''
  const type = name.toUpperCase().replace(/^IFC/, '')
  const familiar: Record<string, string> = { LABEL: 'LABEL', TEXT: 'TEXT', IDENTIFIER: 'IDENT', BOOLEAN: 'BOOL', LOGICAL: 'LOGICAL', INTEGER: 'INT', REAL32: 'REAL', REAL64: 'REAL', STRING: 'LABEL', ENUMERATION: 'ENUM', ENUM: 'ENUM' }
  if (familiar[type]) return familiar[type]
  const kind = ifcScalarKind(name, schema) ?? (typeof value === 'object' && value.kind === 'typed' ? value.value.kind : type.toLowerCase())
  return ({ string: 'TEXT', real: 'REAL', real32: 'REAL', real64: 'REAL', integer: 'INT', boolean: 'BOOL', logical: 'LOGICAL' } as Record<string, string>)[kind] ?? (type || '—')
}
export function unusualType(name: string, kind: string, unit?: string): string {
  if (/MEASURE$/i.test(name) && !unit) return name.replace(/^IFC/i, '').replace(/MEASURE$/i, '').toUpperCase()
  return ['REAL', 'IDENT', 'BOOL', 'INT', 'LABEL', 'TEXT'].includes(kind) ? '' : kind
}
export function unitFor(value: EditValue, context: IfcEditContext | null): string {
  if (!context || value.kind !== 'typed') return ''
  const measure = value.name.toUpperCase().replace(/^IFC(POSITIVE|NONNEGATIVE)?/, '').replace(/MEASURE$/, '')
  return context.units[`${measure}UNIT`] ?? ''
}
/** Keep every integer place and at least four significant figures. Round the
 * decimal digits directly: binary conversion must not erase a boundary, a
 * large integer, a subnormal, or overflow a finite value during display. */
export function formatBimNumber(text: string, precision?: number, valueType = '', unit = '', projectLengthUnit = ''): string {
  if (/^[+-]?\d+$/.test(text)) return text
  const match = /^([+-]?)(\d*)(?:\.(\d*))?(?:e([+-]?\d+))?$/i.exec(text.trim())
  if (!match || !(match[2] || match[3])) return text
  const all = match[2] + (match[3] ?? ''), first = all.search(/[1-9]/)
  if (first < 0) return text
  let exponent = match[2].length + Number(match[4] ?? 0) - first - 1
  if (!Number.isSafeInteger(exponent)) return text
  let significant = Math.max(4, exponent + 1)
  if (/^IFC(POSITIVE|NONNEGATIVE)?LENGTHMEASURE$/i.test(valueType) && unit === projectLengthUnit && precision && precision > 0 && Number.isFinite(precision)) {
    significant = Math.max(significant, Math.min(15, exponent - Number(precision.toExponential().split('e')[1]) + 1))
  }
  const digits = all.slice(first)
  let rounded = digits.slice(0, significant)
  if (digits.length > significant && digits[significant] >= '5') {
    rounded = (BigInt(rounded) + 1n).toString()
    if (rounded.length > significant) { exponent++; rounded = rounded.slice(0, significant) }
  }
  rounded = rounded.replace(/0+$/, '')
  const sign = match[1] === '-' ? '-' : ''
  if (exponent >= 21 || exponent <= -7) return `${sign}${rounded[0]}${rounded.length > 1 ? `.${rounded.slice(1)}` : ''}e${exponent < 0 ? '' : '+'}${exponent}`
  const point = exponent + 1
  return sign + (point <= 0 ? `0.${'0'.repeat(-point)}${rounded}` : point >= rounded.length ? rounded + '0'.repeat(point - rounded.length) : `${rounded.slice(0, point)}.${rounded.slice(point)}`)
}
