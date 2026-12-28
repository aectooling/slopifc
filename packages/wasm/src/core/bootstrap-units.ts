import { IfcInvalidArgumentError } from '../errors.js'

// Bit order matches authoring.BootstrapUnits in Zig.
const symbols = {
  mass: 'kg', time: 's', power: 'W', pressure: 'kPa', temperature: 'C', force: 'kN',
  massDensity: 'kg/m3', speed: 'm/s', thermalTransmittance: 'W/m2K', flow: 'm3/h',
} as const

export type IfcBootstrapUnits = Partial<typeof symbols>

export function bootstrapUnitMask(units?: IfcBootstrapUnits): number {
  if (units === undefined) return 0
  if (!units || typeof units !== 'object' || (Object.getPrototypeOf(units) !== Object.prototype && Object.getPrototypeOf(units) !== null)) {
    throw new IfcInvalidArgumentError('units must map unit kinds to symbols.')
  }
  const keys = Object.keys(symbols)
  let mask = 0
  for (const [key, symbol] of Object.entries(units)) {
    const index = keys.indexOf(key)
    if (index < 0) throw new IfcInvalidArgumentError(`Unknown bootstrap unit kind: ${key}`)
    const expected = symbols[key as keyof typeof symbols]
    if (symbol !== expected) throw new IfcInvalidArgumentError(`Expected ${expected} for bootstrap unit ${key}.`)
    mask |= 1 << index
  }
  return mask
}
