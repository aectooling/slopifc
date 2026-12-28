import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { readFileSync } from 'node:fs'
import { createSlopIfc, IfcAbiError } from '../src/index.js'
import { createWasmConversionBridge, createWasmRawApi } from '../src/abi/raw-api.js'
import { SLOPIFC_WASM_ABI_VERSION } from '../src/abi/constants.js'
import { BulkOp } from '../src/core/bulk.js'

it.each(['local', 'worker'])('reads and cleans up an imported model in a %s session', mode => {
  execFileSync('bun', [fileURLToPath(new URL('fixtures/bulk-session.mjs', import.meta.url)), mode], { timeout: 60000 })
}, 65000)

it('rejects bulk calls on older binaries before any mutation', () => {
  const memory = new WebAssembly.Memory({ initial: 4 })
  const instance = { exports: {
    memory, slopifc_wasm_abi_version: () => SLOPIFC_WASM_ABI_VERSION,
    slopifc_wasm_scratch_ptr: () => 64, slopifc_wasm_scratch_len: () => 1024,
    slopifc_wasm_edit_bulk_v1: () => { throw new Error('must resolve release first') },
  } } as unknown as WebAssembly.Instance
  const raw = createWasmRawApi(instance, memory, createWasmConversionBridge(memory))
  expect(() => raw.editBulk(1, BulkOp.Purge, false, [], output => output.cleanup())).toThrow(IfcAbiError)
})

it('previews an IFC4 split, rolls back failed plans and undoes the entire change', async () => {
  const runtime = await createSlopIfc({ wasmBinary: readFileSync(new URL('../dist/slopifc.wasm', import.meta.url)) })
  const seed = readFileSync(new URL('../../../src/slopifc/testing/bootstrap-ifc4.ifc.txt', import.meta.url), 'utf8')
  const rows = `#21=IFCWALL('0U0oF1wNT4JAc2nDVNnrpA',$,'A',$,$,$,$,$,$);
#22=IFCWALL('1U0oF1wNT4JAc2nDVNnrpA',$,'B',$,$,$,$,$,$);
#23=IFCPROPERTYSINGLEVALUE('Count',$,IFCINTEGER(9007199254740993),$);
#24=IFCPROPERTYSET('2U0oF1wNT4JAc2nDVNnrpA',$,'Stock',$,(#23));
#25=IFCPROPERTYSET('3U0oF1wNT4JAc2nDVNnrpA',$,'Other',$,(#23));
#26=IFCRELDEFINESBYPROPERTIES('0U0oF1wNT4JAc2nDVNnrpB',$,$,$,(#21,#22),IFCPROPERTYSETDEFINITIONSET((#24,#25)));`
  const model = await runtime.open(new TextEncoder().encode(seed.replace(/ENDSEC;\s*END-ISO/, rows + '\nENDSEC;\nEND-ISO')))
  const edit = model.edit
  try {
    const expectedRevision = edit.getRevision()
    const before = model.readProperties([21, 22])
    expect(before.properties[0]?.values[0]).toEqual({ kind: 'integer', value: 9007199254740993n, measure: 'IFCINTEGER' })
    expect(() => edit.dropPropertySet(24, { products: [21] }, { randomBytes: new Uint8Array() })).toThrow()
    const plan = edit.dropPropertySet(24, { products: [21] }, { dryRun: true, expectedRevision })
    expect(plan.created.map(row => row.id)).toEqual([27n])
    expect(model.readProperties([21, 22])).toEqual(before)
    const applied = edit.dropPropertySet(24, { products: [21] }, { expectedRevision })
    expect(applied.created[0]?.id).toBe(27n)
    expect(model.getEntities().byGuid(applied.created[0]!.globalId)?.getExpressID()).toBe(27n)
    expect(model.readProperties([21]).sets.map(set => set.id)).toEqual([25n])
    expect(model.readProperties([22]).sets).toHaveLength(2)
    edit.undo()
    expect(model.readProperties([21, 22])).toEqual(before)
  } finally { model.close() }
})
