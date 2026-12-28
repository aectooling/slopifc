import assert from 'node:assert/strict'
import { createSlopIfc } from '../../dist/index.js'

class Stamp {
  get timestamp() { return '2026-01-01T00:00:00Z' }
  get authors() { return ['Anne'] }
  get originatingSystem() { return 'CAD' }
}

class NamedStamp extends Stamp {
  #name
  #organizations = ['Office']
  constructor(name) { super(); this.#name = name }
  get name() { return this.#name }
  get organizations() { return this.#organizations }
  get description() { return ['View'] }
  get preprocessorVersion() { return 'v2' }
}

const runtime = await createSlopIfc()
for (const worker of [false, true]) {
  const initial = new NamedStamp('Station.ifc')
  const opening = runtime.createSession({ projectName: 'Station', headerStamp: initial }, { worker })
  initial.organizations[0] = 'changed'
  const { session } = await opening
  try {
    const saved = async () => new TextDecoder().decode(await session.save())
    const original = await saved()
    assert.ok(original.includes("FILE_DESCRIPTION(('View'),"))
    assert.ok(original.includes("FILE_NAME('Station.ifc','2026-01-01T00:00:00Z',('Anne'),('Office'),'v2','CAD'"))
    const update = new NamedStamp('New.ifc')
    const pending = session.stampHeader(update)
    update.organizations[0] = 'changed'
    await pending
    await session.stampHeader(new Stamp())
    assert.equal(await saved(), original.replace('Station.ifc', 'New.ifc'))
    await assert.rejects(session.stampHeader(Object.assign(new Stamp(), { naem: 'typo' })), /naem/)
    await assert.rejects(session.stampHeader(new NamedStamp('\ud800')))
    assert.equal(await saved(), original.replace('Station.ifc', 'New.ifc'))
  } finally {
    await session.dispose()
  }
}
