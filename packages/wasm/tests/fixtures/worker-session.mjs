// Worker sessions through a real worker: the same answers as in-thread, and
// every failure settles the pending call.
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc, IfcClosedModelError, IfcEnvironmentError } from '../../dist/index.js'

const source = await readFile(new URL('../../../../examples/ifc-viewer/tests/fixtures/viewer-simple.ifc.txt', import.meta.url))
const runtime = await createSlopIfc({ wasmBinary: await readFile(new URL('../../dist/slopifc.wasm', import.meta.url)) })
/** The packaged parser worker, except for how it answers one request type. */
const faulty = (type, fault) => URL.createObjectURL(new Blob([`
  await import(${JSON.stringify(new URL('../../dist/parser.worker.js', import.meta.url).href)})
  const answer = self.onmessage
  self.onmessage = (event) => { if (event.data.type === '${type}') { ${fault} } else answer(event) }
`], { type: 'text/javascript' }))
const settles = async (promise) => {
  let timer
  const late = new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('the call did not settle')), 5000) })
  try { return await Promise.race([promise, late]) } finally { clearTimeout(timer) }
}
const environment = (pattern) => (error) => {
  assert.ok(error instanceof IfcEnvironmentError, String(error?.stack ?? error))
  assert.match(error.message, pattern)
  return true
}

const cases = {
  async 'streams geometry and reads elements as an in-thread session does'() {
    const read = async (worker) => {
      const session = await runtime.openSession(source, { worker })
      try {
        const batches = []
        const iterator = await session.iterGeometry({ targetBytes: 1 })
        for await (const batch of iterator) batches.push({ ids: [...batch.entities.expressIDs], indices: batch.indexChunks.map((c) => [...c]), vertices: batch.vertexChunks.map((c) => [...new Uint8Array(c.buffer, c.byteOffset, c.byteLength)]) })
        const { metadata } = await session.prepareSnapshot({ metadata: { entityTypes: ['IFCPRODUCT'], includeSubtypes: true, attributes: ['Name'] } })
        const elements = []
        for (const id of metadata.expressIDs) elements.push(await session.getElementData(id, { includeContext: true }))
        return { batches, elements }
      } finally { session.dispose() }
    }
    const local = await read(false)
    assert.ok(local.batches.length > 0 && local.elements.some((element) => element?.propertySets.length))
    assert.deepEqual(await read(true), local)
  },
  async 'names a worker file that does not load'() {
    const options = { worker: true, workerUrl: new URL('no-such-worker.mjs', import.meta.url) }
    await assert.rejects(settles(runtime.openSession(source, options)), environment(/parser worker.*no-such-worker\.mjs.*workerUrl.*README/s))
    await assert.rejects(settles(runtime.prepareSnapshot(source, options)), environment(/parser worker.*no-such-worker\.mjs/s))
  },
  async 'rejects pending calls and the iterator when the worker crashes'() {
    const session = await runtime.openSession(source, { worker: true, workerUrl: faulty('nextGeometryBatch', 'throw new Error("simulated crash")') })
    const iterator = await session.iterGeometry()
    await assert.rejects(settles(iterator.next()), environment(/parser worker crashed.*simulated crash/s))
    assert.equal(session.isDisposed(), true)
    await assert.rejects(settles(iterator.next()), environment(/crashed/))
  },
  async 'aborts an open that is starting or running'() {
    for (const workerUrl of [undefined, faulty('open', '')]) {
      const controller = new AbortController()
      const opening = runtime.openSession(source, { worker: true, signal: controller.signal, ...(workerUrl && { workerUrl }) })
      if (workerUrl) await new Promise((resolve) => setTimeout(resolve, 500))
      controller.abort(new Error('user left'))
      await assert.rejects(settles(opening), /user left/)
    }
  },
  async 'rejects calls in flight when the session is disposed'() {
    const session = await runtime.openSession(source, { worker: true, workerUrl: faulty('nextGeometryBatch', '') })
    const iterator = await session.iterGeometry()
    const calls = [iterator.next(), session.getSourceDigest()]
    session.dispose()
    for (const call of [...calls, iterator.next()]) await assert.rejects(settles(call), IfcClosedModelError)
    await settles(iterator.close())
    assert.throws(() => session.getElementData(1), IfcClosedModelError)
  },
}

await cases[process.argv[2]]()
// A session must not leave a timer or worker that keeps the process alive.
