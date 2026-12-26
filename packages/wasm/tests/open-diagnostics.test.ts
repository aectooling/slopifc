import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'
import { createSlopIfc, IfcParseError } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const encode = (text: string) => new TextEncoder().encode(text)
const head = "ISO-10303-21;\r\nHEADER;\r\nFILE_SCHEMA(('IFC4'));\r\nENDSEC;\r\nDATA;\r\n"
const end = '\r\nENDSEC;\r\nEND-ISO-10303-21;'

it('reports the scanner position without quoting the input (#164)', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const [prefix, suffix, reason] of [
    ["#73=IFCWALL('D:", "\\Office');", '\\O is not a STEP escape'],
    ['#73 /* #9 */ ', 'IFCWALL();', "expected '='"],
    ['#73=IFCWALL(); ', '#73=IFCWALL();', 'duplicate STEP record id'],
    ["#73=IFCWALL('", "\\X2\\00E\\X0\\');", 'hexadecimal STEP escape'],
    ["#1=VENDOR('ok'); #73=IFCWALL('", "\\Office');", '\\O is not a STEP escape'],
    ["#73=IFCWALL('" + 'private'.repeat(10000), '', 'closing apostrophe'],
  ] as const) {
    const before = head + prefix
    const opened = runtime.open(encode(before + (suffix && suffix + end)))
    await expect(opened).rejects.toBeInstanceOf(IfcParseError)
    await expect(opened).rejects.toThrow('line 6, byte offset ' + encode(before).length + ', #73')
    await expect(opened).rejects.toThrow(reason)
    await expect(opened).rejects.not.toThrow('private')
  }
})

it('distinguishes non-STEP data, truncation, header syntax and schema count', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  for (const [text, reason] of [
    ['PK\x03\x04', 'not a STEP file'],
    ['<xml/>', 'not a STEP file'],
    ['ISO-10303-21;\nHEADER;\nUNKNOWN;', "expected '(' after header entry"],
    ["ISO-10303-21;\nHEADER;\nFILE_NAME('", 'unexpected end of file'],
    [head.replace("('IFC4')", 'IFC4'), 'malformed FILE_SCHEMA'],
    [head.replace("('IFC4')", "('IFC4','IFC2X3')"), 'found 2'],
    [head, 'expected ENDSEC;'],
  ] as const) {
    const opened = runtime.open(encode(text))
    await expect(opened).rejects.toThrow(/line \d+, byte offset \d+/)
    await expect(opened).rejects.toThrow(reason)
  }
})

it('identifies the bad value when validation decodes the full file', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const text = head + '#1=IFCDIRECTION((1.,0.));\n#73=IFCDIRECTION((nan,0.));' + end
  const model = await runtime.open(encode(text))
  try {
    await expect(model.validate()).rejects.toThrow('line 7, byte offset ' + text.indexOf('nan') + ', #73')
  } finally {
    model.close()
  }
})

it('preserves token starts through strict extension admission', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const start = "\uFEFF" + head + "#1=VENDOR('ok');\r\n#73=IFCDIRECTION("
  for (const [prefix, rest, reason] of [
    ['(', 'nan\r\n,0.))', 'MalformedToken'],
    ['(', '1E999,0.))', 'ValueOutOfRange'],
    ['('.repeat(64), '(1.)' + ')'.repeat(65), 'NestingLimit'],
    ["'prefix", "\\Office\r\nextra')", 'MalformedToken'],
  ] as const) {
    const before = start + prefix
    await expect(runtime.open(encode(before + rest + ';' + end))).rejects.toThrow(
      reason + ' at line 7, byte offset ' + encode(before).length + ', #73',
    )
  }
  await expect(runtime.open(encode(head + '#73=IFCWALL()' + end))).rejects.toThrow(
    "line 7, byte offset " + (head.length + '#73=IFCWALL()\r\n'.length) + ", #73: expected ';'",
  )
})

it('locates validation failures in the model, local session and packaged worker', () => {
  execFileSync('bun', [fileURLToPath(new URL('fixtures/validation-location.mjs', import.meta.url))], { timeout: 30000 })
}, 35000)
