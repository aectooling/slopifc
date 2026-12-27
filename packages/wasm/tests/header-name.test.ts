import { execFile } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
import { expect, it } from 'vitest'
import { createSlopIfc } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))
const stamp = { timestamp: '2026-01-01T00:00:00Z', authors: ['Anne'], originatingSystem: 'CAD' }
const named = "FILE_NAME('O''Brien-\\X2\\99C5\\X0\\.ifc',"

it('snapshots inherited stamp getters in local and packaged worker sessions', async () => {
  await promisify(execFile)('bun', [fileURLToPath(new URL('fixtures/header-name.mjs', import.meta.url))])
}, 30_000)

it('reads each optional header field once per direct bootstrap or stamp', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel({ timestamp: stamp.timestamp })
  const saved = () => new TextDecoder().decode(model.edit.save())
  try {
    let names = 0, descriptions = 0, organizations = 0, versions = 0
    const headerStamp = { ...stamp, get name() { return `station-${++names}.ifc` } }
    model.edit.bootstrap({ projectName: 'Station', headerStamp })
    expect(saved()).toContain("FILE_NAME('station-1.ifc',")
    expect(names).toBe(1)

    model.edit.stampHeader({
      ...stamp,
      get name() { return `station-${++names}.ifc` },
      get description() { return [`View ${++descriptions}`] },
      get organizations() { return [`Office ${++organizations}`] },
      get preprocessorVersion() { return `v${++versions}` },
    })
    const result = saved()
    expect(result).toContain("FILE_DESCRIPTION(('View 1'),")
    expect(result).toContain("FILE_NAME('station-2.ifc','2026-01-01T00:00:00Z',('Anne'),('Office 1'),'v1','CAD'")
    expect([names, descriptions, organizations, versions]).toEqual([2, 1, 1, 1])
  } finally {
    model.close()
  }
})

it('updates the FILE_NAME name during bootstrap and as an undoable stamp', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel({ timestamp: stamp.timestamp })
  const saved = () => new TextDecoder().decode(model.edit.save())
  try {
    expect(saved()).toContain("FILE_NAME('model.ifc',")
    model.edit.bootstrap({ projectName: 'Station', headerStamp: { ...stamp, name: 'station.ifc' } })
    const original = saved()
    expect(original).toContain("FILE_NAME('station.ifc',")
    model.edit.stampHeader({ ...stamp, name: "O'Brien-駅.ifc" })
    expect(saved()).toContain(named)
    model.edit.undo()
    expect(saved()).toBe(original)
    model.edit.redo()
    model.edit.stampHeader({ ...stamp, authors: ['Bob'] })
    expect(saved()).toContain(named + "'2026-01-01T00:00:00Z',('Bob')")
    expect(() => model.edit.stampHeader({ ...stamp, name: '駅'.repeat(257) })).toThrow()
    expect(saved()).toContain(named)
  } finally {
    model.close()
  }
})

it('copies optional header fields into session edits and preserves them on reopen', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const model = await runtime.createModel({ timestamp: stamp.timestamp })
  const original = model.edit.save()
  model.close()
  const session = await runtime.openSession(original, { worker: false })
  try {
    const update = { ...stamp, name: "O'Brien-駅.ifc", description: ['View'], organizations: ['Office'], preprocessorVersion: '1' }
    const pending = session.stampHeader(update)
    update.name = 'later.ifc'
    update.organizations[0] = 'later'
    await pending
    const reopened = await runtime.open(await session.save())
    try {
      reopened.edit.stampHeader({ ...stamp, originatingSystem: 'CAD2' })
      const saved = new TextDecoder().decode(reopened.edit.save())
      expect(saved).toContain("FILE_DESCRIPTION(('View'),")
      expect(saved).toContain(named + "'2026-01-01T00:00:00Z',('Anne'),('Office'),'1','CAD2'")
    } finally {
      reopened.close()
    }
  } finally {
    await session.dispose()
  }
})
