import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { IfcParseError, createSlopIfc } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const encode = (text: string) => new TextEncoder().encode(text)

const HEAD =
  "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" +
  "FILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n"
const END = 'ENDSEC;\nEND-ISO-10303-21;\n'
const RECORDS =
  "#1=IFCORGANIZATION($,'Office',$,$,$);\n#2=IFCORGANIZATION($,'Builder',$,$,$);\n"
const GOOD = HEAD + RECORDS + END

describe('Wave 6 STEP parser compliance (#163, #161, #159)', () => {
  it('#163: strips raw LF/CRLF/CR inside strings and escapes, and drops \\N\\ and \\F\\', async () => {
    const cases: Array<[string, string, string]> = [
      ['no line break', 'Bodenplatte', 'Bodenplatte'],
      ['LF inside', 'Boden\nplatte', 'Bodenplatte'],
      ['CRLF inside', 'Boden\r\nplatte', 'Bodenplatte'],
      ['CR inside', 'Boden\rplatte', 'Bodenplatte'],
      ['LF in \\X2\\ escape', '\\X2\\8E0F\n307F\\X0\\', '踏み'],
      ['LF after \\X2', '\\X2\n\\8E0F307F\\X0\\', '踏み'],
      ['CRLF across \\X2\\ and \\X0\\', '\\X\n2\\8E\r\n0F30\r7F\\X\r\n0\n\\', '踏み'],
      ['\\X4\\ wrapped', '\\X4\n\\0001\r\nF600\\X\n0\\', '😀'],
      ['\\N\\ inside', 'Boden\\N\\platte', 'Bodenplatte'],
      ['\\F\\ inside', 'Boden\\F\\platte', 'Bodenplatte'],
      ['wrapped \\N\\', 'Boden\\N\n\\platte', 'Bodenplatte'],
      ['explicit hex LF', 'a\\X\\0Ab', 'a\nb'],
    ]

    const runtime = await createSlopIfc({ wasmBinary })
    for (const [, encoded, expected] of cases) {
      const source = encode(
        HEAD +
          `#1=IFCACTOR('0000000000000000000001',$,'${encoded}',$,$,#2);\n` +
          "#2=IFCORGANIZATION($,'Office',$,$,$);\n" +
          END,
      )
      const model = await runtime.open(source)
      try {
        const actor = model.getEntities().get(1)
        expect(actor).toBeDefined()
        expect(actor!.getString(2)).toBe(expected)
        expect(actor!.getString('Name')).toBe(expected)
      } finally {
        model.close()
      }
    }
  })

  it('#161: opens trailing zero bytes and refuses trailing text, missing semicolon, and missing ENDSEC', async () => {
    const runtime = await createSlopIfc({ wasmBinary })

    // Good file
    const goodModel = await runtime.open(encode(GOOD))
    try {
      expect(goodModel.getEntities().byType('IfcOrganization').getCount()).toBe(2)
    } finally {
      goodModel.close()
    }

    // Trailing zero bytes after END-ISO-10303-21;
    const goodBytes = encode(GOOD)
    const padded = new Uint8Array(goodBytes.length + 512)
    padded.set(goodBytes)
    const paddedModel = await runtime.open(padded)
    try {
      expect(paddedModel.getEntities().byType('IfcOrganization').getCount()).toBe(2)
    } finally {
      paddedModel.close()
    }

    // Trailing text after END-ISO-10303-21;
    await expect(runtime.open(encode(GOOD + 'ISO-10303-21;\n'))).rejects.toThrow(IfcParseError)

    // Missing ';' after #1 (must refuse rather than silently dropping #2)
    await expect(runtime.open(encode(GOOD.replace('$);\n#2', '$)\n#2')))).rejects.toThrow(IfcParseError)

    // Missing ';' after #2 with 3 entities (must refuse rather than dropping #3)
    const three =
      HEAD +
      "#1=IFCORGANIZATION($,'One',$,$,$);\n" +
      "#2=IFCORGANIZATION($,'Two',$,$,$)\n" +
      "#3=IFCORGANIZATION($,'Three',$,$,$);\n" +
      END
    await expect(runtime.open(encode(three))).rejects.toThrow(IfcParseError)

    // Missing ENDSEC; after HEADER
    await expect(runtime.open(encode(GOOD.replace('ENDSEC;\nDATA', 'DATA')))).rejects.toThrow(IfcParseError)
  })

  it('#159: reports clear FILE_SCHEMA cardinality and unsupported schema errors', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const makeDoc = (schemaExpr: string) =>
      encode(
        'ISO-10303-21;\nHEADER;\n' +
          "FILE_DESCRIPTION((''),'2;1');\n" +
          "FILE_NAME('','',(''),(''),'','','');\n" +
          `FILE_SCHEMA(${schemaExpr});\n` +
          'ENDSEC;\nDATA;\n' +
          "#1=IFCSITE('0000000000000000000001',$,'Garden',$,$,$,$,$,$,$,$,$,$,$);\n" +
          'ENDSEC;\nEND-ISO-10303-21;\n',
      )

    await expect(runtime.open(makeDoc('()'))).rejects.toThrow(
      /FILE_SCHEMA must name exactly one schema, found 0/,
    )
    await expect(runtime.open(makeDoc("('IFC4','IFC2X3')"))).rejects.toThrow(
      /FILE_SCHEMA must name exactly one schema, found 2/,
    )
    await expect(runtime.open(makeDoc("('IFC4','IFC4')"))).rejects.toThrow(
      /FILE_SCHEMA must name exactly one schema, found 2/,
    )

    // Unknown single schema IFC4X3 opens schema-neutrally; schema-dependent ops name it and known schemas
    const model = await runtime.open(makeDoc("('IFC4X3')"))
    try {
      expect(model.getSchema()).toBe('IFC4X3')
      await expect(model.prepare({ render: {} })).rejects.toThrow(
        /unsupported IFC schema "IFC4X3"; known: IFC2X3, IFC4, IFC4X3_ADD2/,
      )
    } finally {
      model.close()
    }
  })
})
