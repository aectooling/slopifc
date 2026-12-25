import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { IfcParseError, createSlopIfc } from '../src/index.js'
import { buildEditLedger, editRecordArguments, editTokenValue } from '../src/snapshot/edit-ledger.js'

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
      ['split doubled apostrophe LF', "O'\n'Brien", "O'Brien"],
      ['split doubled apostrophe CRLF', "O'\r\n'Brien", "O'Brien"],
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

    // Malformed bare FILE_SCHEMA(IFC4) and duplicate FILE_SCHEMA declarations rejected
    await expect(runtime.open(makeDoc('IFC4'))).rejects.toThrow(IfcParseError)
    const dupDoc = encode(
      'ISO-10303-21;\nHEADER;\n' +
        "FILE_DESCRIPTION((''),'2;1');\n" +
        "FILE_NAME('','',(''),(''),'','','');\n" +
        "FILE_SCHEMA(());\nFILE_SCHEMA(('IFC4'));\n" +
        'ENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n',
    )
    await expect(runtime.open(dupDoc)).rejects.toThrow(/duplicate FILE_SCHEMA/i)

    // Oversized (>64 KiB) schema name and embedded NUL byte (\X\00) handled cleanly
    const longName = 'X'.repeat(70_000)
    const longModel = await runtime.open(makeDoc(`('${longName}')`))
    try {
      expect(longModel.getSchema()).toBe(longName)
      await expect(longModel.prepare({ render: {} })).rejects.toThrow(/unsupported IFC schema "X{64}\.\.\."; known: IFC2X3, IFC4, IFC4X3_ADD2/)
    } finally {
      longModel.close()
    }

    const nulModel = await runtime.open(makeDoc("('ABC\\X\\00XYZ')"))
    try {
      await expect(nulModel.prepare({ render: {} })).rejects.toThrow(
        /unsupported IFC schema "ABC\\x00XYZ"; known: IFC2X3, IFC4, IFC4X3_ADD2/,
      )
    } finally {
      nulModel.close()
    }
  })

  it('decodes wrapped GlobalIds in compare and wrapped context strings in resolveAuthoringContext', async () => {
    const runtime = await createSlopIfc({ wasmBinary })

    // Wrapped GlobalId matches unwrapped peer in runtime.compare
    const baseWall =
      HEAD +
      "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);\n" +
      "#2=IFCWALL('0000000000000000000002',$,'Wall',$,$,$,$,$,$);\n" +
      END
    for (const wrapped of [
      '0000000000\n000000000002',
      '0000000000\r\n000000000002',
      '0000000000\\N\\000000000002',
      '0000000000\\F\\000000000002',
    ]) {
      const result = await runtime.compare({
        from: encode(baseWall),
        to: encode(baseWall.replace('0000000000000000000002', wrapped)),
      })
      try {
        const counts = (result.summary.counts as { products: Record<string, number> }).products
        expect(counts.added).toBe(0)
        expect(counts.removed).toBe(0)
        expect(counts.changed).toBe(0)
        expect(counts.unresolved).toBe(0)
      } finally {
        await result.release()
      }
    }

    // Wrapped Model / Body context strings resolve in resolveAuthoringContext
    const ctxDoc = encode(
      HEAD +
        '#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n' +
        '#2=IFCUNITASSIGNMENT((#1));\n' +
        '#3=IFCCARTESIANPOINT((0.,0.,0.));\n' +
        '#4=IFCAXIS2PLACEMENT3D(#3,$,$);\n' +
        "#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Mo\ndel',3,0.001,#4,$);\n" +
        "#6=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Bo\\N\\dy','Mo\r\ndel',*,*,*,*,#5,$,.MODEL_VIEW.,$);\n" +
        "#7=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#5),#2);\n" +
        '#8=IFCLOCALPLACEMENT($,#4);\n' +
        "#9=IFCBUILDINGSTOREY('0000000000000000000002',$,'G',$,$,#8,$,$,.ELEMENT.,$);\n" +
        "#10=IFCRELAGGREGATES('0000000000000000000003',$,$,$,#7,(#9));\n" +
        END,
    )
    const model = await runtime.open(ctxDoc)
    try {
      expect(model.edit.resolveAuthoringContext(9)).toMatchObject({
        project: 7n,
        modelContext: 5n,
        bodyContext: 6n,
        metresPerUnit: 1,
      })
    } finally {
      model.close()
    }
  })

  it('WASM compare second input enforces strict admission and surfaces FILE_SCHEMA diagnostics', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const good = encode(GOOD)

    // Stray JUNK right after DATA; in `to` must be refused
    const junkAfterData = encode(HEAD + 'JUNK\n' + RECORDS + END)
    await expect(runtime.compare({ from: good, to: junkAfterData })).rejects.toThrow(/MalformedToken/i)

    // Missing semicolon in `to` must be refused
    const missingSemi = encode(GOOD.replace('$);\n#2', '$)\n#2'))
    await expect(runtime.compare({ from: good, to: missingSemi })).rejects.toThrow(/MalformedToken/i)

    // Empty and unsupported FILE_SCHEMA in `to` surface detailed diagnostics
    const emptySchema = encode(GOOD.replace("('IFC4')", '()'))
    await expect(runtime.compare({ from: good, to: emptySchema })).rejects.toThrow(
      /FILE_SCHEMA must name exactly one schema, found 0/,
    )

    const unsupportedSchema = encode(GOOD.replace("('IFC4')", "('IFC4X3')"))
    await expect(runtime.compare({ from: good, to: unsupportedSchema })).rejects.toThrow(
      /unknown schema 'IFC4X3'; known: IFC2X3, IFC4, IFC4X3_ADD2/,
    )

    // Malformed escape past known-schema length fails with MalformedToken (not UnknownSchema) on both open and compare
    const badSuffix = encode(GOOD.replace("('IFC4')", "('ABCDEFGHIJKL\\Q\\ZZ')"))
    await expect(runtime.open(badSuffix)).rejects.toThrow(/MalformedToken/i)
    await expect(runtime.compare({ from: good, to: badSuffix })).rejects.toThrow(/MalformedToken/i)

    // Oversized schema with leading \X\00 escape reports decoded sanitized prefix (not raw \X\00) on both prepare and compare
    const longNul = encode(GOOD.replace("('IFC4')", `('ABC\\X\\00XYZ${'A'.repeat(70_000)}')`))
    await expect(runtime.compare({ from: good, to: longNul })).rejects.toThrow(
      /unknown schema 'ABC\\x00XYZAAA.*\.\.\.'; known: IFC2X3, IFC4, IFC4X3_ADD2/,
    )
    const longNulModel = await runtime.open(longNul)
    try {
      await expect(longNulModel.prepare({ render: {} })).rejects.toThrow(
        /unsupported IFC schema "ABC\\x00XYZAAA.*\.\.\."; known: IFC2X3, IFC4, IFC4X3_ADD2/,
      )
    } finally {
      longNulModel.close()
    }
  })

  it('WASM edit ledger decodes wrapped strings, split apostrophes, and \\N\\/\\F\\ without false value diffs', async () => {
    // Direct unit checks on lexical helpers
    expect(editTokenValue("'O'\r\n'Brien'")).toEqual({ kind: 'string', value: "O'Brien" })
    expect(editTokenValue("'AB\\N\\CD'")).toEqual({ kind: 'string', value: 'ABCD' })
    expect(editTokenValue("'AB\\F\\CD'")).toEqual({ kind: 'string', value: 'ABCD' })
    expect(editTokenValue("'\\PB\\\\X\\A1'")).toEqual({ kind: 'string', value: '\u00a1' })
    expect(editTokenValue("'\\P\nB\\\\X\r\n\\A1'")).toEqual({ kind: 'string', value: '\u00a1' })
    expect(editRecordArguments("#1=IFCWALL('g',$,'O'\r\n'Brien, Jr.',$);")[2]).toBe("'O'\r\n'Brien, Jr.'")

    const runtime = await createSlopIfc({ wasmBinary })
    for (const [rawLiteral, expectedName] of [
      ["'O'\r\n'Brien'", "O'Brien"],
      ["'O'\n'Brien, Jr.'", "O'Brien, Jr."],
      ["'AB\\N\\CD'", 'ABCD'],
      ["'Boden\nplatte'", 'Bodenplatte'],
      ["'\\PB\\\\X\\A1'", '\u00a1'],
      ["'\\P\nB\\\\X\r\n\\A1'", '\u00a1'],
    ] as const) {
      const doc = encode(
        HEAD + `#1=IFCWALL('0000000000000000000001',$,${rawLiteral},$,$,$,$,$,$);\n` + END,
      )
      const model = await runtime.open(doc)
      try {
        expect(model.getEntities().get(1n)?.getString(2)).toBe(expectedName)
        model.edit.setAttribute(1n, 'Name', { kind: 'string', value: expectedName })
        const roundTripLedger = buildEditLedger(model, 'saved')
        expect(roundTripLedger.rows.filter(r => r.kind === 'value')).toEqual([])

        model.edit.setAttribute(1n, 'Name', { kind: 'string', value: 'Updated' })
        const changedLedger = buildEditLedger(model, 'saved')
        const valueRows = changedLedger.rows.filter(r => r.kind === 'value')
        expect(valueRows).toHaveLength(1)
        expect(valueRows[0]!.field).toBe('Name')
        expect(valueRows[0]!.before).toContain(expectedName)
        expect(valueRows[0]!.before).not.toContain('\\N\\')
        expect(valueRows[0]!.before).not.toContain('\\r\\n')
      } finally {
        model.close()
      }
    }
  })
})
