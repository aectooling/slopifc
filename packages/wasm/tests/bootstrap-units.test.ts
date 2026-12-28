import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc, IfcInvalidArgumentError, type IfcBootstrapUnits } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

it('rejects invalid unit choices before publishing, then bootstraps a millimetre project', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel({ schema: 'IFC4' })
  try {
    for (const units of [{ time: 'h' }, { mass: 'kg', length: 'm' }, [], null, new Map()]) {
      expect(() => model.edit.bootstrap({ projectName: 'Bad', units: units as IfcBootstrapUnits }))
        .toThrow(IfcInvalidArgumentError)
    }
    model.edit.bootstrap({
      projectName: 'Plant', lengthPrefix: 'MILLI',
      units: { mass: 'kg', force: 'kN', pressure: 'kPa', temperature: 'C', flow: 'm3/h' },
    })
    const step = new TextDecoder().decode(model.edit.save())
    for (const fragment of ['.MASSUNIT.,.KILO.,.GRAM.', '.FORCEUNIT.,.KILO.,.NEWTON.',
      '.PRESSUREUNIT.,.KILO.,.PASCAL.', '.DEGREE_CELSIUS.', '.VOLUMETRICFLOWRATEUNIT.',
      '.LENGTHUNIT.,.MILLI.,.METRE.', '.LENGTHUNIT.,$,.METRE.', 'IFCTIMEMEASURE(3600.)']) {
      expect(step).toContain(fragment)
    }
    expect(step.match(/IFCUNITASSIGNMENT\(\(([^)]+)\)/)?.[1]?.split(',')).toHaveLength(9)
  } finally {
    model.close()
  }
})

it('combines stable IDs with derived units and keeps auxiliary factors out of the assignment', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel({ schema: 'IFC4X3_ADD2' })
  try {
    model.edit.bootstrap({
      projectName: 'Plant', globalIds: ['0123456789abcdefghijkl'],
      units: { massDensity: 'kg/m3', speed: 'm/s', thermalTransmittance: 'W/m2K' },
    })
    const step = new TextDecoder().decode(model.edit.save())
    expect(step).toContain('0123456789abcdefghijkl')
    for (const type of ['MASSDENSITYUNIT', 'LINEARVELOCITYUNIT', 'THERMALTRANSMITTANCEUNIT']) {
      expect(step).toContain(`.${type}.,$,$)`)
    }
    expect(step.match(/IFCUNITASSIGNMENT\(\(([^)]+)\)/)?.[1]?.split(',')).toHaveLength(7)
  } finally {
    model.close()
  }
})

it('assigns each supported unit independently', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const cases: [IfcBootstrapUnits, string][] = [
    [{ mass: 'kg' }, 'MASSUNIT'], [{ time: 's' }, 'TIMEUNIT'], [{ power: 'W' }, 'POWERUNIT'],
    [{ pressure: 'kPa' }, 'PRESSUREUNIT'], [{ temperature: 'C' }, 'THERMODYNAMICTEMPERATUREUNIT'],
    [{ force: 'kN' }, 'FORCEUNIT'], [{ massDensity: 'kg/m3' }, 'MASSDENSITYUNIT'],
    [{ speed: 'm/s' }, 'LINEARVELOCITYUNIT'], [{ thermalTransmittance: 'W/m2K' }, 'THERMALTRANSMITTANCEUNIT'],
    [{ flow: 'm3/h' }, 'VOLUMETRICFLOWRATEUNIT'],
  ]
  for (const [units, type] of cases) {
    const model = await runtime.createModel({ schema: 'IFC4' })
    try {
      model.edit.bootstrap({ projectName: 'Single', units })
      const step = new TextDecoder().decode(model.edit.save())
      expect(step).toContain(`.${type}.`)
      expect(step.match(/IFCUNITASSIGNMENT\(\(([^)]+)\)/)?.[1]?.split(',')).toHaveLength(5)
    } finally {
      model.close()
    }
  }
})
