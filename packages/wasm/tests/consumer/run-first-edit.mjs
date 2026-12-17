import assert from 'node:assert/strict'
import { readFileSync, realpathSync, writeFileSync } from 'node:fs'
import { resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import ts from 'typescript'
import { createSlopIfc } from '@aectooling/slopifc-wasm'

// This directory is a disposable consumer with the tarball installed by npm.
// Keep the example's package import unchanged and prove it resolves there.
const installed = realpathSync('node_modules/@aectooling/slopifc-wasm')
assert.ok(realpathSync(fileURLToPath(import.meta.resolve('@aectooling/slopifc-wasm'))).startsWith(installed + sep))
const source = readFileSync('first-edit.ts', 'utf8')
const compiled = ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.ESNext, target: ts.ScriptTarget.ES2022 },
}).outputText
writeFileSync('first-edit-example.mjs', compiled)
const { firstEdit } = await import('./first-edit-example.mjs')
await firstEdit(resolve('editing-sample.ifc'), resolve('edited.ifc'))
const runtime = await createSlopIfc()
const model = await runtime.open(new Uint8Array(readFileSync('edited.ifc')))
try {
  assert.equal(model.getEntities().get(67)?.getString('Name'), 'South wall (renamed)')
  assert.deepEqual(model.getEntities().get(122)?.get('NominalValue'), {
    kind: 'typed', typeName: 'IFCLABEL', values: [{ kind: 'string', value: '90 min' }],
  })
  assert.equal(model.getEntities().get(77)?.getString('Name'), 'West wall')
  for (const set of model.getEntities().byType('IfcPropertySet')) assert.notEqual(set.getString('Name'), 'Review')
} finally { model.close() }
console.log('first-edit: executed and strictly reopened using the installed packed tarball')
