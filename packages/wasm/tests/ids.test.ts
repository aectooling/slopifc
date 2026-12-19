import { readFileSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { createSlopIfc } from '../src/index.js'
import { compileIds } from '../src/ids/index.js'

const directory = fileURLToPath(new URL('../../../testdata/ids/', import.meta.url))
const data = (name: string) => readFileSync(directory + name)
const xml = data('walls.ids').toString()
const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
it.each(['IFC2X3', 'IFC4', 'IFC4X3_ADD2'])('evaluates all six facets on %s', async (schema) => {
  const runtime = await createSlopIfc({ wasmBinary })
  const session = await runtime.openSession(data(schema + '.ifc.txt'), { worker: false })
  try {
    const report = await session.runIds(xml)
    expect(report.verdict).toEqual('pass')
    expect(await session.runIds(compileIds(xml))).toEqual(report)
    const alternate = xml
      .replace('IFC2X3 IFC4 IFC4X3_ADD2', schema === 'IFC4' ? 'IFC2X3' : 'IFC4')
      .replace('<xs:pattern', '<xs:pattern value="Door.*"/><xs:pattern')
    expect((await session.runIds(alternate)).specifications[0]?.status).toBe('pass')
    for (const [actual, expected] of [['A12', 'B12'], ['Test', 'Other']] as const) {
      const result = await session.runIds(xml.replace(actual, expected))
      expect(result.failures).toMatchObject([{ facetKind: 'classification', expected, actual }])
    }
    const fail = await session.runIds(xml.replace('Concrete', 'Steel').replace('3.2', '4.2'), { maxFailures: 1 })
    expect(fail).toMatchObject({
      totalFailures: 2,
      truncated: true,
      failures: [{ expressId: '1', facetKind: 'property' }],
    })
    for (const [options, stop] of [
      [{ workBudget: 0 }, 'work_budget'],
      [{ memoryLimit: 100 }, 'memory_limit'],
      [{ signal: AbortSignal.abort() }, 'cancelled'],
    ] as const)
      expect((await session.runIds(xml, options)).stop).toBe(stop)
    expect((await session.runIds(xml.replace('Wall [0-9]{2}', '\\p{IsGreek}+'))).specifications[0]?.status).toBe(
      'unsupported_pattern'
    )
    expect((await session.runIds(xml.replace('Wall [0-9]{2}', '[^\\s\\S]'))).specifications[0]?.status).toBe(
      'unsupported_pattern'
    )
    expect((await session.runIds(xml.replace('IFCWALL', 'IfcWall'))).verdict).toBe('fail')
    expect(
      (
        await session.runIds(
          xml.replace(
            '<name><simpleValue>IFCWALL</simpleValue></name>',
            '<name><simpleValue>IFCWALL</simpleValue></name><predefinedType><simpleValue>STANDARD</simpleValue></predefinedType>'
          )
        )
      ).verdict
    ).toBe('pass')
    expect(
      (
        await session.runIds(
          xml.replace(
            '<name><simpleValue>IFCWALL</simpleValue></name>',
            '<name><simpleValue>IFCWALL</simpleValue></name><predefinedType><simpleValue>standard</simpleValue></predefinedType>'
          )
        )
      ).verdict
    ).toBe('fail')
    for (const constraint of [
      '<xs:enumeration value="Wall 01"/>',
      '<xs:length value="7"/>',
      '<xs:pattern value="\\p{IsBasicLatin}+"/>',
      '<xs:pattern value="\\S+ \\d+"/>',
      '<xs:pattern value="Wall.*"/>',
    ])
      expect((await session.runIds(xml.replace('<xs:pattern value="Wall [0-9]{2}"/>', constraint))).verdict).toBe(
        'pass'
      )
    const bounds = xml.replace(
      '<simpleValue>3.2</simpleValue>',
      '<xs:restriction base="xs:double"><xs:minExclusive value="3"/><xs:maxInclusive value="3.5"/></xs:restriction>'
    )
    expect((await session.runIds(bounds)).verdict).toBe('pass')
    expect((await session.runIds(xml.replace('<material>', '<material cardinality="prohibited">'))).verdict).toBe(
      'fail'
    )
    expect(
      (
        await session.runIds(
          xml.replace('<attribute>', '<attribute cardinality="optional">').replace('>Name<', '>Description<')
        )
      ).verdict
    ).toBe('pass')
    await expect(session.runIds(compileIds(xml).subarray(1))).rejects.toThrow()
  } finally {
    session.dispose()
  }
})
it('rejects DTDs before evaluation', () => expect(() => compileIds('<!DOCTYPE ids>' + xml)).toThrow())
it('rejects decimal literals on integer properties before evaluating cardinality', () => {
  const integer = xml.replace('IFCLENGTHMEASURE', 'IFCINTEGER').replace('<property ', '<property cardinality="prohibited" ')
  expect(() => compileIds(integer.replace('3.2', '42.0'))).toThrow()
  expect(() => compileIds(integer.replace('3.2', '+42'))).not.toThrow()
})
it('evaluates IDS through the packaged worker', () => {
  execFileSync('bun', [fileURLToPath(new URL('./fixtures/ids-worker.mjs', import.meta.url))])
})
