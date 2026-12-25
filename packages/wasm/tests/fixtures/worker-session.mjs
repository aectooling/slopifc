// Worker sessions through a real worker: the same answers as in-thread, and
// every failure settles the pending call.
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { createSlopIfc, IfcClosedModelError, IfcEnvironmentError, IfcInvalidArgumentError } from '../../dist/index.js'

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

const refuses = async (call, message) => {
  await assert.rejects(settles((async () => call())()), (error) => {
    assert.ok(error instanceof IfcInvalidArgumentError, String(error?.stack ?? error))
    assert.match(error.message, message)
    return true
  })
}

const cases = {
  async 'refuses option keys it does not know'() {
    const typo = { expressIds: [1] }, meant = /no option "expressIds"\. Did you mean "expressIDs"\?/
    await refuses(() => createSlopIfc({ wasmURL: 'x' }), /createSlopIfc\(\) has no option "wasmURL"\. Did you mean "wasmUrl"\?/)
    await refuses(() => runtime.openSession(source, { workers: true }), /openSession\(\) has no option "workers"\. Its options are .*workerUrl/)
    await refuses(() => runtime.createSession(undefined, { workers: true }), /createSession\(\) has no option "workers"/)
    await refuses(() => runtime.createModel({ schemas: 'IFC4' }), /createModel\(\) has no option "schemas"/)
    await refuses(() => runtime.convert(source, { format: 'obj', geometry: typo }), meant)
    await refuses(() => runtime.compare({ from: source, to: source, limits: { rows: 1 } }), /compare\(\) limits has no option "rows"/)
    const model = await runtime.open(source)
    try {
      await refuses(() => model.prepare({ render: typo }), meant)
      await refuses(() => model.iterGeometry(typo), meant)
    } finally { model.close() }
    for (const worker of [false, true]) {
      await refuses(() => runtime.prepareSnapshot(source, { worker, render: typo }), meant)
      const session = await runtime.openSession(source, { worker, sourceName: undefined })
      try {
        await refuses(() => session.iterGeometry(typo), meant)
        await refuses(() => session.prepareSnapshot({ render: typo }), meant)
        await refuses(() => session.prepareSnapshot({ render: { curveQuality: { segments: 8 } } }), /curveQuality has no option "segments"/)
        // The refused calls have not used up the session's one snapshot.
        const { renderData } = await session.prepareSnapshot({ render: { expressIDs: undefined } })
        const [id] = renderData.entities.expressIDs
        await session.enterEditing()
        await refuses(() => session.setAttribute(id, 'Name', 'a', { expectedRevison: 999n }), /no option "expectedRevison"\. Did you mean "expectedRevision"\?/)
        await refuses(() => session.prepareEditedGeometry(typo), meant)
        await refuses(() => session.iterEditedGeometry(typo), meant)
        await refuses(() => session.streamEditedGeometry(typo), /streamEditedGeometry\(\) has no option "expressIds"/)
        await refuses(() => session.prepareViewGeometry('original', typo), meant)
        await refuses(() => session.openGeometryRefreshScene({ sceneProduct: 1 }), /openGeometryRefreshScene\(\) has no option "sceneProduct"/)
        const scene = await session.openGeometryRefreshScene({ coordinateToOrigin: false })
        await refuses(() => session.refreshGeometry(scene, { maxVisit: 1 }), /refreshGeometry\(\) has no option "maxVisit"/)
        await refuses(() => session.detectClashes(typo), /detectClashes\(\) has no option "expressIds"/)
        await refuses(() => session.detectClashes({ setA: [typo] }), meant)
        await refuses(() => session.validate({ keyLimit: 1 }), /validate\(\) has no option "keyLimit"/)
        await refuses(() => session.validatePreflight({ keyLimits: 1 }), /validatePreflight\(\) has no option "keyLimits"/)
        await refuses(() => session.getElementData(id, { includeContexts: true }), /getElementData\(\) has no option/)
        await refuses(() => session.getElementIdentity(id, { description: true }), /getElementIdentity\(\) has no option/)
      } finally { session.dispose() }
    }
  },
  async 'accepts every option prepareSnapshot documents'() {
    const wasmBinary = await readFile(new URL('../../dist/slopifc.wasm', import.meta.url))
    const phases = new Set()
    const workerUrl = new URL('../../dist/parser.worker.js', import.meta.url)
    const inSession = {
      render: {}, metadata: { entityTypes: ['IFCWALL'] }, semanticIndex: true, includeGridAxes: true, includeLevels: true,
      includeProductStructure: true, includeElementData: true, workerUrl, onProgress: ({ phase }) => phases.add(phase),
    }
    const options = { ...inSession, transferInput: false, initialMemoryPages: 512, maximumMemoryPages: 65536 }
    const sources = [{ wasmBinary }, { wasmModule: await WebAssembly.compile(wasmBinary) }, { wasmUrl: new URL('../../dist/slopifc.wasm', import.meta.url) }]
    for (const worker of [false, true]) for (const from of sources) {
      const snapshot = await runtime.prepareSnapshot(source, { ...options, ...from, worker })
      assert.ok(snapshot.renderData && snapshot.metadata && snapshot.productStructure && snapshot.elementData)
    }
    for (const worker of [false, true]) {
      const session = await runtime.openSession(source, { worker })
      try {
        await refuses(() => session.prepareSnapshot(options), /session\.prepareSnapshot\(\) has no option/)
        assert.ok((await session.prepareSnapshot({ ...inSession, worker })).renderData)
      } finally { session.dispose() }
    }
    assert.ok(phases.has('preparing'))
  },
  async 'reads the runtime options once and names a broken WASM file'() {
    const options = { wasmBinary: await readFile(new URL('../../dist/slopifc.wasm', import.meta.url)) }
    const own = await createSlopIfc(options)
    options.maximumMemoryPages = 1
    ;(await own.open(source)).close()
    for (const type of ['application/wasm', 'application/octet-stream']) {
      const fetch = async () => new Response('not wasm', { headers: { 'content-type': type } })
      await assert.rejects(createSlopIfc({ wasmUrl: 'https://app.example/slopifc.wasm', fetch }), environment(/cannot load slopifc\.wasm from https:\/\/app\.example\/slopifc\.wasm: /))
    }
  },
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
  async 'allows metadata-only prepareSnapshot() after iterGeometry().close()'() {
    for (const worker of [false, true]) {
      const session = await runtime.openSession(source, { worker })
      try {
        const iterator = await session.iterGeometry()
        await iterator.close()
        const snapshot = await session.prepareSnapshot({
          render: false,
          metadata: { entityTypes: ['IFCPRODUCT'], includeSubtypes: true, attributes: ['Name'] },
        })
        assert.equal(snapshot.renderData, undefined)
        assert.ok(snapshot.metadata && snapshot.metadata.expressIDs.length > 0)
        assert.ok(await session.getSourceDigest())
      } finally { session.dispose() }
    }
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
