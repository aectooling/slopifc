import { clashSources, alignSources, type ClashSource } from './clash-federation.js'
import type { IfcModelSession } from '../snapshot/session.types.js'
import { VALUE_KIND_INTEGER, VALUE_KIND_REAL, type WasmRawApi } from '../abi/raw-api.js'
import type { IfcClashFinding, IfcClashModel, IfcClashReportSummaryAndRows, IfcClashSetEntry } from './clash.types.js'
import type { IfcModel } from './model.types.js'
import { modelReadViewAccess } from './model-access.js'
import { selectors, type ClashCallOptions } from './clash-options.js'
export type { ClashCallOptions } from './clash-options.js'

import { IfcError } from '../errors.js'

const defaultMemoryLimit = 128 * 1024 * 1024
const defaultWorkBudget = 50_000_000
const encoder = new TextEncoder()
function unsigned(n: number, max = 0xffffffff) {
  if (!Number.isSafeInteger(n) || n < 0 || n > max) throw new RangeError('clash: invalid unsigned integer')
  return n
}
type Call = (name: string, ...args: (number | bigint)[]) => number
function expressId(id: number | bigint) {
  const n = typeof id === 'bigint' ? id : Number.isSafeInteger(id) ? BigInt(id) : -1n
  if (n <= 0n || n > 0xffffffffffffffffn) throw new RangeError('clash: invalid express ID')
  return n
}

/**
 * Set members as u32 words: id low, id high (0 = whole model), model, set bits
 * (1 = A, 2 = B). An omitted side covers every scene model. Undefined when
 * neither side is given, which leaves cross-set filtering off.
 */
function setMembers(options: ClashCallOptions, models: readonly number[]) {
  if (!options.setA && !options.setB) return undefined
  const words: number[] = []
  for (const [bit, side] of [[1, options.setA], [2, options.setB]] as const) {
    const entries: readonly IfcClashSetEntry[] = side ?? models.map(modelId => ({ modelId }))
    for (const entry of entries) {
      const model = entry.modelId ?? 0
      if (!models.includes(model)) throw new RangeError('clash: set entry model ' + model + ' is not in the scene')
      if (entry.expressIDs === undefined) words.push(0, 0, model, bit)
      else for (const id of Array.from(entry.expressIDs)) {
        const n = expressId(id)
        words.push(Number(n & 0xffffffffn), Number(n >> 32n), model, bit)
      }
    }
  }
  return Uint32Array.from(words)
}

/** One relocatable block per input. Every column uses the existing RenderDescriptor layout. */
function upload(raw: WasmRawApi, scene: number, model: IfcClashModel, call: Call, live: number, selected: boolean, second?: IfcClashModel['renderData'], translations?: Float64Array[], source?: ClashSource) {
  const renders = second ? [model.renderData, second] : [model.renderData]
  const meta = model.metadata,
    edges = model.exclusions ?? []
  if (meta && meta.length !== model.renderData.entities.expressIDs.length) throw new RangeError('clash: metadata length')
  let length = 48 + renders.length * 280
  const spans: { at: number; start: number; count: number }[] = []
  const copies: { start: number; bytes: Uint8Array }[] = []
  function reserve(bytes: number) {
    const start = Math.ceil(length / 8) * 8
    length = unsigned(start + bytes)
    return start
  }
  function span(at: number, count: number, size: number) {
    const start = reserve(size)
    spans.push({ at, start, count })
    return start
  }
  function column(at: number, arr: ArrayBufferView & { length: number }) {
    const start = span(at, arr.length, arr.byteLength)
    copies.push({ start, bytes: new Uint8Array(arr.buffer, arr.byteOffset, arr.byteLength) })
  }
  function chunks(at: number, arrays: readonly (Uint32Array | Float32Array)[]) {
    const table = span(at, arrays.length, arrays.length * 8)
    arrays.forEach((array, i) => column(table + i * 8, array))
  }
  const offsets = translations && reserve(16)
  translations?.forEach((values, i) => column(offsets! + 8 * i, values))
  renders.forEach((data, i) => {
    const r = 48 + i * 280
    const g = data.geometries, inst = data.instances
    chunks(r + 248, data.vertexChunks)
    chunks(r + 256, data.indexChunks)
    column(r + 56, g.vertexOffsets)
    column(r + 64, g.vertexCounts)
    column(r + 72, g.indexOffsets)
    column(r + 80, g.indexCounts)
    if (g.bounds) column(r + 88, g.bounds)
    column(r + 264, g.vertexChunkIndices)
    column(r + 272, g.indexChunkIndices)
    column(r + 104, inst.geometryIndices)
    column(r + 120, inst.entityIndices)
    column(r + 128, inst.matrices)
    column(r + 136, inst.flags)
    column(r + 208, data.entities.expressIDs)
    column(r + 224, data.modelOrigin)
  })
  column(40, encoder.encode(model.digest ?? ''))
  if (source) {
    column(24, source.packet)
    if (source.transform) column(32, source.transform)
  }
  const metadata = source ? 0 : span(24, meta?.length ?? 0, (meta?.length ?? 0) * 56)
  meta?.forEach((m, i) => {
    for (const [field, text] of [m.guid, m.ifc_class, m.name, m.storey, m.storey_guid].entries())
      column(metadata + 56 * i + 8 * field, encoder.encode(text ?? ''))
  })
  const exclusions = source ? 0 : span(32, edges.length, edges.length * 24)
  call('scene_alloc', scene, length, raw.scratchPtr)
  const view = new DataView(raw.memory.buffer)
  const base = view.getUint32(raw.scratchPtr, true)
  const u32 = (at: number, n: number) => view.setUint32(base + at, unsigned(n), true)
  try {
    new Uint8Array(raw.memory.buffer, base, length).fill(0)
    u32(0, source ? 3 : selected ? 2 : 1)
    u32(4, 48)
    u32(8, model.modelId)
    if (second) u32(12, base + 328)
    u32(16, base + 48)
    u32(20, base)
    renders.forEach((data, i) => {
      const r = 48 + i * 280
      u32(r, 10)
      u32(r + 4, 280)
      u32(r + 12, data.vertexStride)
      u32(r + 32, data.geometries.count)
      u32(r + 36, data.instances.count)
      u32(r + 48, data.entities.expressIDs.length)
    })
    for (const { at, start, count } of spans) {
      u32(at, count ? base + start : 0)
      u32(at + 4, count)
    }
    for (const { start, bytes } of copies) new Uint8Array(raw.memory.buffer, base + start, bytes.length).set(bytes)
    meta?.forEach((m, i) => {
      const at = metadata + 56 * i
      u32(at + 40, Number(m.physical !== false))
      if (m.elevation_m != null) {
        if (!Number.isFinite(m.elevation_m)) throw new RangeError('clash: invalid storey elevation')
        u32(at + 44, 1)
        view.setFloat64(base + at + 48, m.elevation_m, true)
      }
    })
    edges.forEach((edge, i) => {
      const at = exclusions + 24 * i
      view.setBigUint64(base + at, expressId(edge.a), true)
      view.setBigUint64(base + at + 8, expressId(edge.b), true)
      u32(at + 16, edge.flags)
    })
    if (offsets) call('scene_add_prepared', scene, base, live, base + offsets)
    else call('scene_add_buffers', scene, base, live)
  } catch (e) {
    call('scene_free', scene, base)
    throw e
  }
}

function clashApi(raw: WasmRawApi, options: ClashCallOptions) {
  const s = raw.scratchPtr
  const view = () => new DataView(raw.memory.buffer)
  const read = () => view().getUint32(s, true)
  const bytes = () => new TextDecoder().decode(new Uint8Array(raw.memory.buffer, read(), view().getUint32(s + 4, true)))
  function invoke(name: string, ...args: (bigint | number)[]) {
    const exp = raw.exports['slopifc_wasm_edit_clash_' + name]
    if (typeof exp !== 'function') throw new Error('clash: missing ' + name)
    return exp(...args) as number
  }
  const workBudget = unsigned(options.workBudget ?? defaultWorkBudget, Number.MAX_SAFE_INTEGER)
  const maxFindings = unsigned(options.maxFindings ?? 10_000)
  const call: Call = (name, ...args) => {
    const status = invoke(name, ...args)
    if (status !== 0) {
      invoke('last_error', s)
      const message = bytes()
      if (message === 'clash: WorkBudget') throw new Error(`${message}. Raise workBudget (currently ${workBudget}) or select fewer elements.`)
      if (message === 'clash: FindingsLimit') throw new Error(`${message}. Raise maxFindings (currently ${maxFindings}) or select fewer elements.`)
      if (message === 'clash: MemoryLimit') throw new Error(`${message}. Raise memoryLimitBytes (currently ${memory}) or select fewer elements.`)
      if (message === 'clash: OutOfMemory') throw new Error(`${message}. Check memoryLimitBytes (currently ${memory}) and available WASM memory, or select fewer elements.`)
      throw new Error(message)
    }
    return status
  }
  if (invoke('abi_version') !== 2) throw new Error('clash: unsupported ABI')
  const memory = unsigned(options.memoryLimitBytes ?? defaultMemoryLimit, Number.MAX_SAFE_INTEGER)
  return { call, read, bytes, view, s, memory, workBudget, maxFindings }
}

export function runClash(
  raw: WasmRawApi,
  models: readonly IfcClashModel[],
  options: ClashCallOptions,
  input: {
    handle?: number
    live?: number
    selected?: boolean
    second?: IfcClashModel['renderData'] | undefined
    translations?: Float64Array[] | undefined
    sources?: ClashSource[]
  } = {},
): IfcClashReportSummaryAndRows {
  const { handle, live = 0, selected = false, second, translations, sources } = input
  return withScene(raw, options, (scene, { call, read, bytes, view, s, memory, workBudget, maxFindings }) => {
    if (handle !== undefined) {
      new Uint32Array(raw.memory.buffer, s + 64, 4).set([1, 16, 0, 0])
      call('scene_add_sealed', scene, handle, s + 64)
    }
    for (const [i, model] of models.entries()) {
      const source = sources?.[i]
      upload(raw, scene, model, call, live, selected, source?.second ?? second, source?.translations ?? translations, source)
    }
    const members = setMembers(options, [...(handle !== undefined ? [0] : []), ...models.map(model => model.modelId)])
    let membersPtr = 0
    if (members?.length) {
      call('scene_alloc', scene, members.byteLength, s)
      membersPtr = read()
      new Uint32Array(raw.memory.buffer, membersPtr, members.length).set(members)
    }
    const req = s + 64,
      v = view()
    new Uint8Array(raw.memory.buffer, req, 96).fill(0)
    const mode = options.mode ?? ((options.clearanceM ?? 0) > 0 ? 'both' : 'hard')
    const flags =
      (mode === 'clearance' ? 2 : mode === 'hard' ? 1 : 3) |
      (members ? 4 : 0) |
      (options.cancel ? 8 : 0) |
      (options.strictComplete ? 16 : 0) |
      (options.checkContainment !== false ? 32 : 0) |
      (options.betweenModelsOnly ? 64 : 0)
    const exclusionFlags =
      options.exclusionFlags ??
      ((options.ignoreHosted !== false ? 1 : 0) |
        (options.ignorePathConnected !== false ? 2 : 0) |
        (options.ignoreSameAssembly !== false ? 4 : 0) |
        (options.ignoreConnected === true ? 8 : 0) |
        (options.ignoreNonPhysical !== false ? 16 : 0))
    const words = [
      2,
      96,
      flags,
      exclusionFlags,
      membersPtr,
      (members?.length ?? 0) / 4,
    ]
    words.forEach((n, i) => v.setUint32(req + 4 * i, unsigned(n), true))
    v.setFloat64(req + 24, options.hardToleranceM ?? 0.001, true)
    v.setFloat64(req + 32, options.clearanceM ?? 0, true)
    for (const [i, n] of [workBudget, memory, options.cancelAtWork ?? 0].entries())
      v.setBigUint64(req + 40 + i * 8, BigInt(unsigned(n, Number.MAX_SAFE_INTEGER)), true)
    v.setUint32(req + 64, maxFindings, true)
    v.setUint32(req + 68, 4, true)
    raw.clashPolling(
      () => Boolean(options.cancel && Atomics.load(options.cancel, 0)),
      () => call('run', scene, req, s),
    )
    const job = read()
    call('summary', job, s)
    const summary = JSON.parse(bytes()) as IfcClashReportSummaryAndRows['summary']
    const rows: IfcClashFinding[] = []
    const count = summary.hard + summary.clearance
    for (let i = 0; i < count; i += 500) {
      new Uint8Array(raw.memory.buffer, req, 48).fill(0)
      new Uint32Array(raw.memory.buffer, req, 2).set([i, Math.min(500, count - i)])
      call('page', job, req, s)
      rows.push(...(JSON.parse(bytes()) as IfcClashFinding[]))
    }
    call('job_info', job, s)
    summary.peak_bytes = Number(view().getBigUint64(s + 24, true))
    summary.linear_memory_bytes = raw.memory.buffer.byteLength
    return { summary, rows }
  })
}

function withScene<T>(raw: WasmRawApi, options: ClashCallOptions, run: (scene: number, api: ReturnType<typeof clashApi>) => T): T {
  const api = clashApi(raw, options)
  const { call, read, s, memory } = api
  call('scene_create', BigInt(memory), s)
  const scene = read()
  try {
    return run(scene, api)
  } finally {
    try {
      call('scene_close', scene)
    } catch {
      // Preserve primary error if the WASM instance trapped or the scene was already closed.
    }
  }
}

/** A shared preparation needs the union. An unrestricted side needs every product. */
function scope(...sides: (readonly IfcClashSetEntry[] | undefined)[]) {
  const ids = new Set<bigint>()
  let all = false
  for (const side of sides) {
    if (!side) all = true
    for (const { modelId = 0, expressIDs } of side ?? []) {
      if (modelId !== 0) throw new RangeError('clash: set entry model ' + modelId + ' is not in the scene')
      if (expressIDs === undefined) all = true
      else for (const id of Array.from(expressIDs)) ids.add(expressId(id))
    }
  }
  return all ? {} : { expressIDs: [...ids] }
}

// A single scene transform must cover every 3D root. The public report
// resolves subcontexts, but dimensions live on the committed root records.
function sessionOperations(raw: WasmRawApi, handle: number) {
  const { operations, contexts } = raw.getGeoreferencing(handle)
  const op = operations[0]
  if (operations.length !== 1 || op?.status !== 'supported') return operations
  const roots = new Set(contexts.filter(c => c.id === c.root_context_id).map(c => c.id))
  if (!op.source_context_id || !roots.has(op.source_context_id) ||
      contexts.some(c => !c.root_context_id || !roots.has(c.root_context_id))) {
    throw new RangeError('clash: unresolved map context root')
  }
  for (const id of roots) {
    const index = raw.entityIndexForExpressID(handle, BigInt(id))
    if (index === undefined) throw new RangeError('clash: missing map context #' + id)
    const value = raw.entityValue(handle, index, [2])
    const dimension = value.kind === VALUE_KIND_INTEGER ? Number(value.integer) : value.kind === VALUE_KIND_REAL ? value.real : undefined
    if (dimension !== (id === op.source_context_id ? 3 : 2)) {
      throw new RangeError('clash: map operation must cover the sole 3D context. Check context #' + id)
    }
  }
  return operations
}

export function sessionClash(model: IfcModel, options: ClashCallOptions): IfcClashReportSummaryAndRows
export function sessionClash(model: IfcModel, options: ClashCallOptions, alignment: 'auto' | 'local'): ClashSource
export function sessionClash(model: IfcModel, options: ClashCallOptions, alignment?: 'auto' | 'local') {
  const { raw, handle, prepareClashGeometry } = modelReadViewAccess(model)
  const plan = selectors(options)
  const sealed = model.getState() === 'sealed'
  if (!alignment && sealed && !plan) return runClash(raw, [], options, { handle })
  const limit = options.memoryLimitBytes ?? defaultMemoryLimit
  const separate = plan && !plan.shared
  const a = separate ? scope(options.setA) : scope(options.setA, options.setB)
  const b = separate ? scope(options.setB) : undefined
  // Keep geometry and relationship reads on one committed revision. A sealed
  // session retains its immutable source but has no editable read views.
  const operations = alignment === 'auto' ? sessionOperations(raw, handle) : []
  const source = sealed ? raw.livePin(handle) : raw.viewAcquire(handle)
  try {
    // Older ABI v2 binaries expose only the render matrices.
    const precise = raw.exports.slopifc_wasm_edit_clash_scene_add_prepared && raw.exports.slopifc_wasm_edit_clash_translations
    const translations: Float64Array[] | undefined = precise ? [] : undefined
    const capture = translations && ((values: Float64Array) => translations.push(values))
    const renderData = prepareClashGeometry(source, { maxRequestBytes: limit, ...a, ...plan?.a }, capture)
    const second = b && prepareClashGeometry(source, { maxRequestBytes: limit, ...b, ...plan?.b }, capture)
    if (alignment) {
      if (!translations) throw new Error('clash: federation requires precise geometry support')
      const packet = withScene(raw, options, (scene, { call, read, s, view, workBudget }) => {
        const ids = renderData.entities.expressIDs
        const other = second?.entities.expressIDs
        const count = ids.length + (other?.length ?? 0)
        let ptr = 0
        if (count) {
          call('scene_alloc', scene, unsigned(count * 8), s)
          ptr = read()
          const input = new BigUint64Array(raw.memory.buffer, ptr, count)
          input.set(ids)
          if (other) input.set(other, ids.length)
        }
        raw.clashPolling(
          () => Boolean(options.cancel && Atomics.load(options.cancel, 0)),
          () => call('pack', scene, typeof source === 'number' ? source : 0, ptr, BigInt(workBudget),
            BigInt(options.priorWork ?? 0), BigInt(unsigned(options.cancelAtWork ?? 0, Number.MAX_SAFE_INTEGER)), s),
        )
        return new Uint8Array(raw.memory.buffer, read(), view().getUint32(s + 4, true)).slice()
      })
      return { renderData, second, digest: model.getSourceDigest(), translations, operations, packet }
    }
    return runClash(raw, [{ modelId: 0, renderData, digest: model.getSourceDigest() }], options, {
      live: typeof source === 'number' ? source : 0, selected: !!plan, second, translations,
    })
  } catch (error) {
    if (error instanceof IfcError && error.code === 'resource_limit') {
      error.message = `Clash geometry exceeded its preparation budget. Raise memoryLimitBytes (currently ${limit}) or restrict both setA and setB.`
    }
    throw error
  } finally {
    if (typeof source === 'number') raw.viewRelease(handle, source)
    else raw.livePinRelease(handle, source.id, source.owner)
  }
}

export async function federatedClash(raw: WasmRawApi, sessions: readonly IfcModelSession[], options: ClashCallOptions, alignment: 'auto' | 'local') {
  setMembers(options, sessions.map((_, id) => id))
  const sources: ClashSource[] = []
  let priorWork = 0
  for (const [id, session] of sessions.entries()) {
    const prepare = clashSources.get(session)
    if (!prepare) throw new TypeError('clash: unknown session')
    const local = { ...options, priorWork }
    for (const key of ['setA', 'setB'] as const) {
      const side = options[key]
      if (side) local[key] = side.filter(entry => (entry.modelId ?? 0) === id).map(entry => ({ ...entry, modelId: 0 }))
    }
    const source = await prepare(local, alignment)
    // The v3 packet records only this session's metadata work after the two counts.
    priorWork += Number(new DataView(source.packet.buffer, source.packet.byteOffset).getBigUint64(8, true))
    sources.push(source)
  }
  alignSources(sources)
  const models = sources.map(({ renderData, digest }, modelId) => ({ renderData, digest, modelId }))
  return runClash(raw, models, options, { sources })
}
