import { shellFields, type ShellField } from '../lib/shell-fields'
import { useFind } from '../inspector/inspector-state'

export default function ShellFields({ fields, values, scale = 1, onChange }: {
  fields: ShellField[]; values: Partial<Record<ShellField, number | string>>; scale?: number
  onChange?: (key: ShellField, value: number | string) => void
}) {
  // In the inspector, Find hides a field whose label does not match (all show for "Geometry").
  const matches = useFind(), all = matches('Geometry')
  return <>{fields.map(key => {
    const [label, kind] = shellFields[key]
    const value = values[key] ?? '', factor = kind === 'length' ? scale : 1
    const min = kind === 'count' ? 1 : key === 'pitch' || key === 'overhang' ? 0 : key === 'gablePitch' || (kind === 'length' && key !== 'eaveZ') ? Number.MIN_VALUE : undefined
    return <label key={key} hidden={!all && !matches(label)}>{label} <input className={kind === 'text' ? 'edit-field' : 'w-20'} name={key}
      type={kind === 'text' ? 'text' : 'number'} required={key !== 'longName'} min={min} max={key === 'pitch' || key === 'gablePitch' ? 75 : key === 'rows' ? 32 : key === 'columns' ? 64 : undefined}
      step={kind === 'count' ? 1 : 'any'} defaultValue={typeof value === 'number' ? Number((value/factor).toPrecision(12)) : value}
      onBlur={event => {
        if (!onChange) return
        const input = event.currentTarget
        if (!input.reportValidity()) { input.value = String(typeof value === 'number' ? value/factor : value); return }
        onChange(key, kind === 'text' ? input.value : input.valueAsNumber * factor)
      }} /></label>
  })}</>
}
