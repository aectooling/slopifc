import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createSlopIfc } from '../../dist/index.js'

const wasmBinary = readFileSync(new URL('../../dist/slopifc.wasm', import.meta.url))
const runtime = await createSlopIfc({ wasmBinary })
const head = "\uFEFFISO-10303-21;\r\nHEADER;\r\nFILE_SCHEMA(('IFC4'));\r\nENDSEC;\r\nDATA;\r\n"
const before = head + "#1=IFCORGANIZATION($,'Office',$,$,$);\r\n#73=IFCDIRECTION(("
const end = '\r\nENDSEC;\r\nEND-ISO-10303-21;'
for (const [prefix, rest] of [
  ['', 'nan\r\n,0.));'],
  ['1. ', "'wrong\r\nextra',0.));"],
  ['1.,0.)', ';#74=IFCWALL();'],
  ['', '1E999,0.));'],
]) {
  const bytes = Buffer.from(before + prefix + rest + end)
  const location = 'line 7, byte offset ' + Buffer.byteLength(before + prefix) + ', #73'
  const model = await runtime.open(bytes)
  try {
    await assert.rejects(model.validate(), (e) => e.message.includes(location))
  } finally {
    model.close()
  }
  for (const worker of [false, true]) {
    const session = await runtime.openSession(bytes, { worker })
    try {
      const stopped = await session.validate({ workBudget: 0 })
      assert.equal(stopped.stop.reason, 'work_budget_exhausted')
      await assert.rejects(session.validate(), (e) => {
        assert.match(e.message, /ERR_INVALID_STATE.*view:/)
        assert.ok(e.message.includes(location), e.message)
        return true
      })
    } finally {
      session.dispose()
    }
  }
}
