import { bulkOutput, BulkOp } from '../core/bulk.js'
import { editProfilingEnabled, profileSync } from '../diagnostics/edit-profile.js'
import { decodeEditDiff, type IfcDiffBaseline } from '../core/edit-diff.js'
import { brepColumns, builderAbortReason } from '../core/builders.js'
/**
 * Private ABI adapter.
 *
 * Nothing in this module is part of the public API. It encodes the byte-exact
 * descriptor layouts specified in `docs/spec-wasm-package-abi.md` section 8 and
 * the status-code mapping of section 7. Only the layout knowledge lives here;
 * turning descriptors into public tables is `tables/render-data.ts` /
 * `tables/metadata-table.ts`.
 * `tests/abi-layout.test.ts` checks every Zig field and exercises these readers
 * against a test-only wasm32 build; malformed fixtures remain independent.
 */
import {
  IfcAbiError,
  IfcAbiVersionError,
  IfcConversionError,
  IfcEnvironmentError,
  IfcError,
  IfcGeometryError,
  IfcIntegerRangeError,
  IfcInvalidArgumentError,
  IfcInvalidStateError,
  IfcOutOfMemoryError,
  IfcParseError,
  IfcUnsupportedProjectionError,
  type IfcDeleteReferrer,
  markWasmInstanceFault,
  editErrorContext,
} from '../errors.js'
import type { ResolvedRepresentation } from '../core/prepare-options.js'
import type { ResolvedConvertOptions } from '../core/conversion.js'
import type { IfcViewStamp } from '../core/read-view.js'
import { decodeUtf8Range, SealedMemory, type Span } from './memory-views.js'
import { withCleanup } from '../cleanup.js'

/**
 * 64 random bits (never zero) for a model's read-view owner identity. Every
 * WASM instance numbers its models alike, so the host supplies the entropy
 * that keeps cursors and stamps of different instances apart. A uniqueness
 * tag, not a secret.
 */
function viewNonce(): bigint {
  const crypto = globalThis.crypto
  if (typeof crypto?.getRandomValues !== 'function') {
    throw Object.assign(new IfcEnvironmentError('Host crypto.getRandomValues is unavailable; read views need 64 random bits per model.'), {
      code: 'missing_entropy' as const, requiredRandomBytes: 8,
    })
  }
  const word = crypto.getRandomValues(new BigUint64Array(1))[0]!
  return word === 0n ? 1n : word
}
import { productAttributes } from '../core/builders.js'
import { editEntityId, encodeEditAttributes, encodeEditValue, validateEditString, type EditValue, type EditValueInput } from './edit-values.js'
export { encodeEditAttributes, encodeEditValue, type EditValue, type EditValueInput } from './edit-values.js'
import type { EditSchema } from '../core/edit-schema.js'
import type {
  RawColumnDescriptor,
  RawEditSummary,
  RawEditBufferedSave,
  RawMetadataDescriptor,
  RawRenderDescriptor,
  RawSemanticIndexDescriptor,
  WasmAbiExports as BaseWasmAbiExports,
} from './raw-api.types.js'
import { SEMANTIC_FEATURE_TYPE, SEMANTIC_FEATURE_SPATIAL, SEMANTIC_FEATURE_MATERIAL, SEMANTIC_FEATURE_DEFINITIONS, SEMANTIC_FEATURE_ALL, SEMANTIC_FEATURE_AGGREGATE, SEMANTIC_EDGE_TYPE_ASSIGNMENT, SEMANTIC_EDGE_SPATIAL_CONTAINER, SEMANTIC_EDGE_QUANTITY_DEFINITION, SEMANTIC_EDGE_MATERIAL_ASSIGNMENT, SEMANTIC_EDGE_AGGREGATE_PARENT, SLOPIFC_WASM_ABI_VERSION } from './constants.js'

// Additive conversion entry point: existing exports and descriptor layouts stay intact.
type WasmAbiExports = BaseWasmAbiExports & {
  slopifc_wasm_convert_reported?(
    handle: number, format: number, flags: number,
    sourceNamePtr: number, sourceNameLen: number, sidecarNamePtr: number, sidecarNameLen: number,
    out: number, ids: number, count: number, mode: number, capacity: number, report: number,
  ): number
  slopifc_wasm_report_free?(ptr: number, len: number): number
  slopifc_wasm_entity_is_live?(handle: number, entityIndex: number, out: number): number
}

export type {
  RawEditSummary,
  RawEditBufferedSave,
  RawColumnDescriptor,
  RawMemoryStats,
  RawMetadataDescriptor,
  RawModelInfo,
  RawRenderDescriptor,
  RawSemanticIndexDescriptor,
  RawValueDescriptor,
} from './raw-api.types.js'

/**
 * The live geometry ABI (`slopifc_wasm_edit_live_version`) this package
 * speaks. Version 2 added the owner argument to every pin-taking export;
 * version 3 the geometry stream and full refresh patches (refresh ABI 2). A
 * module that advertises another version is refused on first live use,
 * before any of those exports can be called with the wrong arguments.
 */
export const SLOPIFC_LIVE_ABI_VERSION = 3
/** The refresh exports (`slopifc_wasm_edit_refresh_version`) this package speaks. */
export const SLOPIFC_REFRESH_ABI_VERSION = 6

export const RENDER_DESCRIPTOR_SIZE = 280
export const METADATA_DESCRIPTOR_SIZE = 48
export const COLUMN_DESCRIPTOR_SIZE = 56
export const SEMANTIC_INDEX_DESCRIPTOR_SIZE = 56

/** Render descriptor feature flags. */
export const RENDER_FEATURE_BOUNDS = 0x01

/** Column descriptor `kind` discriminants. */
export const COLUMN_KIND_NUMBER = 1
export const COLUMN_KIND_INTEGER = 2
export const COLUMN_KIND_REF = 3
export const COLUMN_KIND_UTF8 = 4

export const STATUS_OK = 0

const STATUS_ERRORS: Readonly<
  Record<number, { name: string; make: (message: string) => IfcError }>
> = {
  [-1]: {
    name: 'ERR_INVALID_HANDLE',
    make: (m) => new IfcInvalidStateError(m),
  },
  [-2]: { name: 'ERR_INVALID_STATE', make: (m) => new IfcInvalidStateError(m) },
  [-3]: {
    name: 'ERR_INVALID_ARGUMENT',
    make: (m) => new IfcInvalidArgumentError(m),
  },
  [-4]: { name: 'ERR_OUT_OF_MEMORY', make: (m) => new IfcOutOfMemoryError(m) },
  [-5]: { name: 'ERR_PARSE', make: (m) => new IfcParseError(m) },
  [-6]: {
    name: 'ERR_UNSUPPORTED_PROJECTION',
    make: (m) => new IfcUnsupportedProjectionError(m),
  },
  [-7]: { name: 'ERR_RANGE', make: (m) => new IfcIntegerRangeError(m) },
  [-8]: {
    name: 'ERR_ABI_VERSION',
    make: (m) => new IfcAbiVersionError(SLOPIFC_WASM_ABI_VERSION, undefined, m),
  },
  [-9]: { name: 'ERR_INTERNAL', make: (m) => new IfcAbiError(m) },
  [-10]: { name: 'ERR_CONVERSION', make: (m) => new IfcConversionError(m) },
  [-11]: { name: 'ERR_GEOMETRY', make: (m) => new IfcGeometryError(m) },
  [98]: { name: 'ERR_INVALID_TOPOLOGY', make: (m) => new IfcInvalidArgumentError(m) },
  [99]: { name: 'ERR_INVALID_BREP_GEOMETRY', make: (m) => new IfcInvalidArgumentError(m) },
  [100]: { name: 'ERR_BREP_ENCODING_UNAVAILABLE', make: (m) => new IfcInvalidArgumentError(m) },
}

/** Translate a non-zero ABI status into the specified error class. */
export function errorForStatus(status: number, detail?: string): IfcError {
  const entry = STATUS_ERRORS[status]
  const suffix = detail === undefined || detail === '' ? '' : `: ${detail}`
  if (entry === undefined) {
    return new IfcAbiError(`unknown ABI status ${status}${suffix}`)
  }
  return entry.make(`${entry.name}${suffix}`)
}

/** Create a cursor over a descriptor struct; all fields are little-endian `u32`. */
function createDescriptorReader(
  view: DataView,
  base: number,
  size: number,
  what: string,
) {
  if (base % 4 !== 0) {
    throw new IfcAbiError(
      `${what}: descriptor at ${base} is not 4-byte aligned`,
    )
  }
  if (base < 0 || base + size > view.byteLength) {
    throw new IfcAbiError(
      `${what}: descriptor at ${base} (${size} bytes) is outside linear memory`,
    )
  }
  const u32 = (offset: number) => view.getUint32(base + offset, true)
  return {
    u32,
    span(offset: number): Span {
      return { ptr: u32(offset), len: u32(offset + 4) }
    },
    reserved(offset: number) {
      const value = u32(offset)
      if (value !== 0) {
        throw new IfcAbiError(
          `${what}: reserved field at +${offset} must be 0, got ${value}`,
        )
      }
    },
  }
}

function checkHeader(
  reader: ReturnType<typeof createDescriptorReader>,
  expectedSize: number,
  what: string,
) {
  const version = reader.u32(0)
  if (version !== SLOPIFC_WASM_ABI_VERSION) {
    throw new IfcAbiVersionError(SLOPIFC_WASM_ABI_VERSION, version)
  }
  const size = reader.u32(4)
  if (size !== expectedSize) {
    throw new IfcAbiError(
      `${what}: descriptorSize ${size} does not match the specified ${expectedSize}`,
    )
  }
}

/** Decode the top-level render descriptor at `ptr`. */
export function readRenderDescriptor(memory: ArrayBuffer, ptr: number) {
  const what = 'render descriptor'
  const reader = createDescriptorReader(
    new DataView(memory),
    ptr,
    RENDER_DESCRIPTOR_SIZE,
    what,
  )
  checkHeader(reader, RENDER_DESCRIPTOR_SIZE, what)

  const vertexStride = reader.u32(12)
  if (vertexStride !== 3 && vertexStride !== 6) {
    throw new IfcAbiError(
      `${what}: vertexStride must be 3 or 6 in ABI version ${SLOPIFC_WASM_ABI_VERSION}, got ${vertexStride}`,
    )
  }
  reader.reserved(52)

  return {
    featureFlags: reader.u32(8),
    vertexStride,
    vertexData: reader.span(16),
    indices: reader.span(24),
    geometryCount: reader.u32(32),
    instanceCount: reader.u32(36),
    batchCount: reader.u32(40),
    materialCount: reader.u32(44),
    entityCount: reader.u32(48),
    geometryVertexOffsets: reader.span(56),
    geometryVertexCounts: reader.span(64),
    geometryIndexOffsets: reader.span(72),
    geometryIndexCounts: reader.span(80),
    geometryBounds: reader.span(88),
    geometryRepresentationItemIDs: reader.span(96),
    instanceGeometryIndices: reader.span(104),
    instanceMaterialIndices: reader.span(112),
    instanceEntityIndices: reader.span(120),
    instanceMatrices: reader.span(128),
    instanceFlags: reader.span(136),
    batchGeometryIndices: reader.span(144),
    batchMaterialIndices: reader.span(152),
    batchInstanceOffsets: reader.span(160),
    batchInstanceCounts: reader.span(168),
    batchFlags: reader.span(176),
    materialRgba: reader.span(184),
    materialNameData: reader.span(192),
    materialNameOffsets: reader.span(200),
    entityExpressIDs: reader.span(208),
    entityTypeIDs: reader.span(216),
    modelOrigin: reader.span(224),
    worldFromModel: reader.span(232),
    modelBounds: reader.span(240),
    vertexChunks: reader.span(248),
    indexChunks: reader.span(256),
    geometryVertexChunkIndices: reader.span(264),
    geometryIndexChunkIndices: reader.span(272),
  } satisfies RawRenderDescriptor
}

/** Decode the metadata table descriptor at `ptr`, including its columns. */
export function readMetadataDescriptor(memory: ArrayBuffer, ptr: number) {
  const what = 'metadata descriptor'
  const view = new DataView(memory)
  const reader = createDescriptorReader(
    view,
    ptr,
    METADATA_DESCRIPTOR_SIZE,
    what,
  )
  checkHeader(reader, METADATA_DESCRIPTOR_SIZE, what)
  reader.reserved(44)

  const rowCount = reader.u32(8)
  const columnCount = reader.u32(12)
  const columnsPtr = reader.u32(40)
  if (columnCount > 0 && columnsPtr === 0) {
    throw new IfcAbiError(
      `${what}: ${columnCount} columns with a null table pointer`,
    )
  }
  if (columnCount === 0 && columnsPtr !== 0) {
    throw new IfcAbiError(
      `${what}: empty column table must have a null pointer`,
    )
  }
  if (columnsPtr % 4 !== 0) {
    throw new IfcAbiError(`${what}: column table is not 4-byte aligned`)
  }

  const columns: RawColumnDescriptor[] = []
  for (let i = 0; i < columnCount; i += 1) {
    columns.push(
      readColumnDescriptor(view, columnsPtr + i * COLUMN_DESCRIPTOR_SIZE, i),
    )
  }

  return {
    rowCount,
    columnCount,
    entityIndices: reader.span(16),
    expressIDs: reader.span(24),
    typeIDs: reader.span(32),
    columns,
  } satisfies RawMetadataDescriptor
}

function readColumnDescriptor(view: DataView, ptr: number, index: number) {
  const what = `metadata column ${index}`
  const reader = createDescriptorReader(view, ptr, COLUMN_DESCRIPTOR_SIZE, what)

  const kind = reader.u32(0)
  if (
    kind !== COLUMN_KIND_NUMBER &&
    kind !== COLUMN_KIND_INTEGER &&
    kind !== COLUMN_KIND_REF &&
    kind !== COLUMN_KIND_UTF8
  ) {
    throw new IfcAbiError(`${what}: unknown column kind ${kind}`)
  }
  const flags = reader.u32(4)
  if (flags !== 0) {
    throw new IfcAbiError(
      `${what}: flags must be 0 in ABI version ${SLOPIFC_WASM_ABI_VERSION}, got ${flags}`,
    )
  }
  const aux1 = reader.span(40)
  if (aux1.ptr !== 0 || aux1.len !== 0) {
    throw new IfcAbiError(`${what}: aux1 is reserved and must be absent`)
  }
  reader.reserved(48)
  reader.reserved(52)

  return {
    kind,
    name: reader.span(8),
    present: reader.span(16),
    values: reader.span(24),
    aux0: reader.span(32),
  } satisfies RawColumnDescriptor
}

function validateSemanticSpan(
  view: DataView,
  span: Span,
  elementSize: number,
  expectedLength: number,
  what: string,
) {
  if (span.len !== expectedLength) {
    throw new IfcAbiError(
      `${what}: expected ${expectedLength} elements, descriptor declares ${span.len}`,
    )
  }
  if (span.ptr === 0 && span.len !== 0) {
    throw new IfcAbiError(`${what}: null pointer with ${span.len} elements`)
  }
  if (span.ptr !== 0 && span.len === 0) {
    throw new IfcAbiError(`${what}: non-null pointer for an empty span`)
  }
  if (span.ptr % elementSize !== 0) {
    throw new IfcAbiError(
      `${what}: pointer ${span.ptr} is not ${elementSize}-byte aligned`,
    )
  }
  const end = span.ptr + span.len * elementSize
  if (end > view.byteLength) {
    throw new IfcAbiError(
      `${what}: span [${span.ptr}, ${end}) is outside linear memory of ${view.byteLength} bytes`,
    )
  }
}

/** Decode and validate the sparse semantic relation index descriptor at `ptr`. */
export function readSemanticIndexDescriptor(
  memory: ArrayBuffer,
  ptr: number,
  slotHighWater: number,
) {
  const what = 'semantic index descriptor'
  if (
    !Number.isInteger(slotHighWater) ||
    slotHighWater < 0 ||
    slotHighWater > 0xffffffff
  ) {
    throw new IfcAbiError(`${what}: invalid model slot high-water ${slotHighWater}`)
  }

  const view = new DataView(memory)
  const reader = createDescriptorReader(
    view,
    ptr,
    SEMANTIC_INDEX_DESCRIPTOR_SIZE,
    what,
  )
  checkHeader(reader, SEMANTIC_INDEX_DESCRIPTOR_SIZE, what)

  const featureFlags = reader.u32(8)
  const unknownFeatureFlags = (featureFlags & ~SEMANTIC_FEATURE_ALL) >>> 0
  if (unknownFeatureFlags !== 0) {
    throw new IfcAbiError(
      `${what}: unknown feature flags 0x${unknownFeatureFlags.toString(16)}`,
    )
  }
  const subjectCount = reader.u32(12)
  const edgeCount = reader.u32(16)
  const skippedOmittedSubjectCount = reader.u32(20)
  if (subjectCount === 0xffffffff) {
    throw new IfcAbiError(
      `${what}: subjectCount cannot encode its terminal edge offset`,
    )
  }

  const subjectEntityIndices = reader.span(24)
  const edgeOffsets = reader.span(32)
  const targetEntityIndices = reader.span(40)
  const edgeKinds = reader.span(48)
  validateSemanticSpan(
    view,
    subjectEntityIndices,
    4,
    subjectCount,
    'semantic subject entity indices',
  )
  validateSemanticSpan(
    view,
    edgeOffsets,
    4,
    subjectCount + 1,
    'semantic edge offsets',
  )
  validateSemanticSpan(
    view,
    targetEntityIndices,
    4,
    edgeCount,
    'semantic target entity indices',
  )
  validateSemanticSpan(
    view,
    edgeKinds,
    1,
    edgeCount,
    'semantic edge kinds',
  )

  let previousSubject = -1
  for (let index = 0; index < subjectCount; index += 1) {
    const subject = view.getUint32(subjectEntityIndices.ptr + index * 4, true)
    if (subject >= slotHighWater) {
      throw new IfcAbiError(
        `semantic subject entity index ${subject} at ${index} is out of range for ${slotHighWater} slots`,
      )
    }
    if (subject <= previousSubject) {
      throw new IfcAbiError(
        `semantic subject entity indices must be strictly increasing at ${index}`,
      )
    }
    previousSubject = subject
  }

  let previousOffset = 0
  for (let index = 0; index <= subjectCount; index += 1) {
    const offset = view.getUint32(edgeOffsets.ptr + index * 4, true)
    if (index === 0 && offset !== 0) {
      throw new IfcAbiError('semantic edge offsets must start at 0')
    }
    if ((index > 0 && offset <= previousOffset) || offset > edgeCount) {
      throw new IfcAbiError(
        `semantic edge offset ${offset} at ${index} is not strictly increasing within ${edgeCount} edges`,
      )
    }
    previousOffset = offset
  }
  if (previousOffset !== edgeCount) {
    throw new IfcAbiError(
      `semantic edge-offset sentinel ${previousOffset} does not equal edgeCount ${edgeCount}`,
    )
  }

  for (let subjectIndex = 0; subjectIndex < subjectCount; subjectIndex += 1) {
    const start = view.getUint32(edgeOffsets.ptr + subjectIndex * 4, true)
    const end = view.getUint32(edgeOffsets.ptr + (subjectIndex + 1) * 4, true)
    let previousKind = -1
    let previousTarget = -1
    for (let index = start; index < end; index += 1) {
      const target = view.getUint32(targetEntityIndices.ptr + index * 4, true)
      if (target >= slotHighWater) {
        throw new IfcAbiError(
          `semantic target entity index ${target} at ${index} is out of range for ${slotHighWater} slots`,
        )
      }
      const kind = view.getUint8(edgeKinds.ptr + index)
      if (kind > SEMANTIC_EDGE_AGGREGATE_PARENT) {
        throw new IfcAbiError(`semantic edge kind ${kind} at ${index} is unknown`)
      }
      const feature =
        kind <= SEMANTIC_EDGE_QUANTITY_DEFINITION
          ? SEMANTIC_FEATURE_DEFINITIONS
          : kind === SEMANTIC_EDGE_MATERIAL_ASSIGNMENT
            ? SEMANTIC_FEATURE_MATERIAL
            : kind === SEMANTIC_EDGE_TYPE_ASSIGNMENT
              ? SEMANTIC_FEATURE_TYPE
              : kind === SEMANTIC_EDGE_SPATIAL_CONTAINER
                ? SEMANTIC_FEATURE_SPATIAL
                : SEMANTIC_FEATURE_AGGREGATE
      if ((featureFlags & feature) === 0) {
        throw new IfcAbiError(
          `semantic edge kind ${kind} at ${index} is absent from feature flags`,
        )
      }
      if (
        kind < previousKind ||
        (kind === previousKind && target <= previousTarget)
      ) {
        throw new IfcAbiError(
          `semantic edges for subject ${subjectIndex} are not sorted and unique at edge ${index}`,
        )
      }
      previousKind = kind
      previousTarget = target
    }
  }

  return {
    featureFlags,
    subjectCount,
    edgeCount,
    skippedOmittedSubjectCount,
    subjectEntityIndices,
    edgeOffsets,
    targetEntityIndices,
    edgeKinds,
  } satisfies RawSemanticIndexDescriptor
}

const UNRESOLVED = 0xffffffff
const MODEL_INFO_SIZE = 32

export const VALUE_KIND_OMITTED = 0
export const VALUE_KIND_DERIVED = 1
export const VALUE_KIND_INTEGER = 2
export const VALUE_KIND_REAL = 3
export const VALUE_KIND_STRING = 4
export const VALUE_KIND_ENUM = 5
export const VALUE_KIND_REF = 6
export const VALUE_KIND_LIST = 7
export const VALUE_KIND_TYPED = 8
export const VALUE_KIND_BINARY = 9

export const PREPARE_FLAG_RENDER = 0x01
export const PREPARE_FLAG_METADATA = 0x02
export const PREPARE_FLAG_INCLUDE_SUBTYPES = 0x04
export const PREPARE_FLAG_SCOPE_BUILDING = 0x08
export const PREPARE_FLAG_SCOPE_ANALYTICAL = 0x10
export const PREPARE_FLAG_SUBTRACT_OPENINGS = 0x20
export const PREPARE_FLAG_COORDINATE_TO_ORIGIN = 0x40
export const PREPARE_FLAG_INCLUDE_BOUNDS = 0x80
export const PREPARE_FLAG_INCLUDE_NORMALS = 0x100
export const PREPARE_FLAG_CREASE_NORMALS = 0x1000
export const PREPARE_FLAG_SEMANTIC_INDEX = 0x200
export const PREPARE_FLAG_SCOPE_VOID = 0x400
export const PREPARE_FLAG_SEMANTIC_TOLERANT = 0x800

/** Instance-local bridge used by the imported synchronous output callback. */
export function createWasmConversionBridge(memory: WebAssembly.Memory) {
  let active:
    | {
        parts: [Blob[], Blob[]] | undefined
        mainChunks: Uint8Array<ArrayBuffer>[]
        sidecarChunks: Uint8Array<ArrayBuffer>[]
        error?: unknown
      }
    | undefined
  let buildPoll: (() => boolean) | undefined
  return {
    emit(stream: number, rawPtr: number, rawLen: number) {
      // The mesh export uses the reserved callback stream for phase timing.
      if (stream === -1 && rawLen === 8) {
        const ptr = rawPtr >>> 0
        if (ptr > memory.buffer.byteLength - 8) return 1
        new DataView(memory.buffer).setFloat64(ptr, performance.now(), true)
        return 0
      }
      // Builders poll the next reserved stream between chunks: write 1 to cancel.
      if (stream === -2 && rawLen === 4) {
        const ptr = rawPtr >>> 0
        if (ptr > memory.buffer.byteLength - 4) return 1
        let cancelled = false
        try { cancelled = buildPoll?.() === true } catch { /* A throwing poll never cancels. */ }
        new DataView(memory.buffer).setUint32(ptr, cancelled ? 1 : 0, true)
        return 0
      }
      const capture = active
      if (capture === undefined || capture.error !== undefined) return 1
      // WASM passes the span as i32 values, which JS receives signed: an
      // address at or above 2 GiB arrives negative. Reinterpret both as u32.
      const ptr = rawPtr >>> 0
      const len = rawLen >>> 0
      try {
        if (stream !== 0 && stream !== 1) {
          throw new IfcAbiError(`conversion emitted unknown stream ${stream}`)
        }
        const end = ptr + len
        if (
          !Number.isSafeInteger(ptr) ||
          !Number.isSafeInteger(len) ||
          ptr < 0 ||
          len < 0 ||
          end > memory.buffer.byteLength
        ) {
          throw new IfcAbiError(
            `conversion output span [${ptr}, ${end}) is outside WASM memory`,
          )
        }
        const view = new Uint8Array(memory.buffer, ptr, len)
        if (capture.parts) {
          // Snapshot the borrowed span before the next write or memory.grow.
          // Immutable Blob parts can be composed without also retaining the
          // entire output as a second set of JS-owned byte arrays.
          capture.parts[stream].push(new Blob([view]))
        } else {
          const copy = view.slice()
          if (stream === 0) capture.mainChunks.push(copy)
          else capture.sidecarChunks.push(copy)
        }
        return 0
      } catch (error) {
        capture.error = error
        return 1
      }
    },
    /** Answer the builders' cancellation polls with `poll` while `run` runs. */
    polling<T>(poll: () => boolean, run: () => T): T {
      const previous = buildPoll
      buildPoll = poll
      try { return run() } finally { buildPoll = previous }
    },
    capture<T>(run: () => T, parts?: [Blob[], Blob[]]) {
      if (active !== undefined) {
        throw new IfcInvalidStateError('a conversion is already active')
      }
      const capture = {
        parts,
        mainChunks: [] as Uint8Array<ArrayBuffer>[],
        sidecarChunks: [] as Uint8Array<ArrayBuffer>[],
        error: undefined as unknown,
      }
      active = capture
      try {
        const value = run()
        if (capture.error !== undefined) throw capture.error
        return {
          value,
          mainChunks: capture.mainChunks,
          sidecarChunks: capture.sidecarChunks,
        }
      } catch (error) {
        if (capture.error !== undefined) throw capture.error
        throw error
      } finally {
        active = undefined
      }
    },
  }
}

export type WasmConversionBridge = ReturnType<typeof createWasmConversionBridge>

const CONVERSION_INFO_SIZE = 48
const CONVERSION_FORMATS = {
  ifc: 1,
  json: 2,
  obj: 3,
  step: 4,
  dxf: 5,
  glb: 6,
} as const

const CONVERT_FLAG_SCOPE_BUILDING = 0x01
const CONVERT_FLAG_SCOPE_ANALYTICAL = 0x02
const CONVERT_FLAG_SCOPE_VOID = 0x04
const CONVERT_FLAG_SUBTRACT_OPENINGS = 0x08

const MEMORY_STATS_SIZE = 76

const utf8Encoder = new TextEncoder()
function encodePointName(name: string): Uint8Array {
  // In Unicode mode this range matches only unpaired surrogates.
  if (/[\uD800-\uDFFF]/u.test(name)) throw new IfcInvalidArgumentError('point names must be well-formed Unicode')
  return utf8Encoder.encode(name)
}
const typedArrayTag = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Uint8Array.prototype), Symbol.toStringTag)!.get!
const utf8Decoder = new TextDecoder()
const utf8FatalDecoder = new TextDecoder('utf-8', { fatal: true })
// U+FEFF is content in a decoded STEP string, not a stream BOM. Keep the
// ordinary public value decoder unchanged; GUID matching must preserve bytes.
const guidDecoder = new TextDecoder('utf-8', { ignoreBOM: true, fatal: true })
const emptyBytes = new Uint8Array()

/**
 * True when an exception escaping an export means the instance is unusable.
 *
 * Compiled code unwinds only on a trap (`WebAssembly.RuntimeError`) or when
 * the engine's own stack overflows (`RangeError` in V8 and JavaScriptCore,
 * `InternalError` in SpiderMonkey). Unwinding skips Zig's epilogues, which
 * leaves `__stack_pointer`, allocator and model state undefined. Argument
 * conversion fails with `TypeError` or `SyntaxError` before any WASM code
 * runs, and the only import, `slopifc_wasm_emit`, never throws, so other
 * errors leave the instance intact.
 */
function isTrap(error: unknown) {
  return (
    error instanceof WebAssembly.RuntimeError ||
    error instanceof RangeError ||
    (error instanceof Error && error.name === 'InternalError')
  )
}

/**
 * Route every export through one guard. The first trap poisons the instance:
 * it is reported as `IfcAbiError` (with the trap as `cause`), fault listeners
 * run, and every later call throws `IfcAbiError` without entering WASM.
 */
function guardExports(rawExports: WasmAbiExports) {
  const state = {
    fault: undefined as IfcAbiError | undefined,
    listeners: new Set<(fault: IfcAbiError) => void>(),
  }
  const afterFault = (name: string) => {
    const fault = state.fault!
    return markWasmInstanceFault(new IfcAbiError(
      `${name}: the WASM instance trapped earlier and is no longer usable (${fault.message})`,
      { cause: fault },
    ))
  }
  const poison = (name: string, error: unknown) => {
    const detail = error instanceof Error ? error.message : String(error)
    const fault = markWasmInstanceFault(new IfcAbiError(
      `WASM trap in ${name}: ${detail}; the model's instance is no longer usable`,
      { cause: error },
    ))
    state.fault = fault
    for (const listener of state.listeners) {
      try { listener(fault) } catch { /* Report the trap, not listener failures. */ }
    }
    state.listeners.clear()
    // The closed model keeps `fault`. Until `stack` is read, V8 keeps the
    // captured frames, whose functions and WASM frames reference the instance
    // and therefore its whole linear memory. Formatting drops them. This runs
    // after the fault is recorded because an application stack formatter
    // (`Error.prepareStackTrace`) may throw; that must not undo poisoning.
    try { void (error instanceof Error ? error.stack : undefined) } catch { /* ignore */ }
    try { void fault.stack } catch { /* ignore */ }
    return fault
  }
  const guarded: Record<string, unknown> = {}
  for (const [name, value] of Object.entries(rawExports)) {
    if (typeof value !== 'function') {
      guarded[name] = value
      continue
    }
    const fn = value as (...args: unknown[]) => unknown
    const failed = (error: unknown): never => {
      if (!isTrap(error)) throw error
      throw poison(name, error)
    }
    // A fixed-arity wrapper keeps hot lazy-query calls as cheap as unguarded
    // ones (a rest array plus `apply` measured about 20 ns more per call).
    // WASM ignores the extra `undefined` arguments of shorter signatures.
    guarded[name] = fn.length <= 4
      ? (a?: unknown, b?: unknown, c?: unknown, d?: unknown) => {
          if (state.fault !== undefined) throw afterFault(name)
          try { return fn(a, b, c, d) } catch (error) { return failed(error) }
        }
      : fn.length <= 6
      ? (a?: unknown, b?: unknown, c?: unknown, d?: unknown, e?: unknown, f?: unknown) => {
          if (state.fault !== undefined) throw afterFault(name)
          try { return fn(a, b, c, d, e, f) } catch (error) { return failed(error) }
        }
      : (...args: unknown[]) => {
          if (state.fault !== undefined) throw afterFault(name)
          try { return fn(...args) } catch (error) { return failed(error) }
        }
  }
  if (editProfilingEnabled()) for (const [name, value] of Object.entries(guarded)) if (typeof value === 'function') {
    guarded[name] = (...args: unknown[]) => profileSync(`wasm.${name}`, () => Reflect.apply(value, undefined, args))
  }
  return { exports: guarded as unknown as WasmAbiExports, state }
}

/**
 * Private, checked adapter over one instantiated browser ABI module.
 *
 * The scratch block belongs to the module, so calls need no host-side WASM
 * allocation after a model is sealed.
 */
export function createWasmRawApi(
  instance: WebAssembly.Instance,
  memory: WebAssembly.Memory,
  conversionBridge: WasmConversionBridge,
) {
  const guard = guardExports(instance.exports as WasmAbiExports)
  const exports = guard.exports
  exports.__wasm_apply_data_relocs?.()

  let editMemoryLimit: number | undefined
  let editMemoryConfigured = false
  const requiredExport = <K extends keyof WasmAbiExports>(name: K) => {
    const value = exports[name]
    if (typeof value !== 'function') {
      throw new IfcAbiError(`WASM module is missing export "${String(name)}"`)
    }
    return value
  }
  // The live geometry ABI is checked on first live use, not at load: a
  // read-only session must make exactly the calls it always made (read
  // guard). A module without live exports reports edited geometry as
  // unsupported; one with another live version is refused before any live
  // or refresh export runs.
  let liveAbiChecked = false
  const hasLiveAbi = (): boolean => {
    const version = exports.slopifc_wasm_edit_live_version
    if (typeof version !== 'function') return false
    if (!liveAbiChecked) {
      const actual = version() >>> 0
      if (actual !== SLOPIFC_LIVE_ABI_VERSION) throw new IfcAbiVersionError(SLOPIFC_LIVE_ABI_VERSION, actual, 'live geometry ABI')
      liveAbiChecked = true
    }
    return true
  }
  const requiredLiveExport = <K extends keyof WasmAbiExports>(name: K) => {
    if (!hasLiveAbi()) throw new IfcAbiError('WASM module does not support edited geometry')
    return requiredEditExport(name)
  }
  const requiredEditExport = <K extends keyof WasmAbiExports>(name: K) => {
    const value = requiredExport(name)
    if (!editMemoryConfigured) {
      if (editMemoryLimit !== undefined && exports.slopifc_wasm_edit_memory_limit) {
        check(exports.slopifc_wasm_edit_memory_limit(editMemoryLimit))
      }
      editMemoryConfigured = true
    }
    return value
  }

  const abiVersion = requiredExport('slopifc_wasm_abi_version')() >>> 0
  if (abiVersion !== SLOPIFC_WASM_ABI_VERSION) {
    throw new IfcAbiVersionError(SLOPIFC_WASM_ABI_VERSION, abiVersion)
  }
  const scratchPtr = requiredExport('slopifc_wasm_scratch_ptr')() >>> 0
  const scratchLen = requiredExport('slopifc_wasm_scratch_len')() >>> 0

  // Opening/preparation may grow memory and detach its previous buffer. Reuse
  // the view between grows instead of allocating identical views for queries.
  let currentView = new DataView(memory.buffer)
  let currentBytes = new Uint8Array(memory.buffer)
  // Growing (or grow(0)) a non-shared memory detaches its previous buffer, so
  // an empty view is the only sign of replacement. This avoids the costly
  // `memory.buffer` getter on every scalar query.
  const refreshViews = () => {
    if (currentBytes.byteLength !== 0) return
    const buffer = memory.buffer
    currentView = new DataView(buffer)
    currentBytes = new Uint8Array(buffer)
  }
  const dataView = () => {
    refreshViews()
    return currentView
  }
  const byteView = () => {
    refreshViews()
    return currentBytes
  }
  const readUtf8 = (
    ptr: number,
    len: number,
    what: string,
    textDecoder = utf8Decoder,
  ): string => {
    const mem = byteView()
    const end = ptr + len
    if (ptr < 0 || len < 0 || end > mem.byteLength) {
      throw new IfcAbiError(`${what}: span [${ptr}, ${end}) is outside WASM memory`)
    }
    return decodeUtf8Range(mem, ptr, end, textDecoder)
  }
  const readValidatedUtf8 = (
    ptr: number,
    len: number,
    what: string,
  ): { text: string; invalidUtf8: boolean; rawBytes?: Uint8Array } => {
    const mem = byteView()
    const end = ptr + len
    if (ptr < 0 || len < 0 || end > mem.byteLength) {
      throw new IfcAbiError(`${what}: span [${ptr}, ${end}) is outside WASM memory`)
    }
    if (len === 0) return { text: '', invalidUtf8: false }
    if (len <= 32) {
      let out = ''
      let i = ptr
      let ascii = true
      const end4 = end - 3
      while (i < end4) {
        const b0 = mem[i]!
        const b1 = mem[i + 1]!
        const b2 = mem[i + 2]!
        const b3 = mem[i + 3]!
        if ((b0 | b1 | b2 | b3) >= 0x80) {
          ascii = false
          break
        }
        out += String.fromCharCode(b0, b1, b2, b3)
        i += 4
      }
      if (ascii) {
        while (i < end) {
          const b = mem[i]!
          if (b >= 0x80) {
            ascii = false
            break
          }
          out += String.fromCharCode(b)
          i += 1
        }
        if (ascii) return { text: out, invalidUtf8: false }
      }
    }
    const slice = mem.subarray(ptr, end)
    try {
      return { text: utf8FatalDecoder.decode(slice), invalidUtf8: false }
    } catch (error) {
      if (!(error instanceof TypeError)) throw error
      return {
        text: utf8Decoder.decode(slice),
        invalidUtf8: true,
        rawBytes: slice.slice(),
      }
    }
  }
  const bytes = (ptr: number, len: number, what: string) => {
    const end = ptr + len
    if (
      !Number.isSafeInteger(ptr) ||
      !Number.isSafeInteger(len) ||
      ptr < 0 ||
      len < 0 ||
      end > memory.buffer.byteLength
    ) {
      throw new IfcAbiError(
        `${what}: span [${ptr}, ${end}) is outside WASM memory`,
      )
    }
    return new Uint8Array(memory.buffer, ptr, len)
  }
  if (scratchLen < 256 || scratchPtr % 8 !== 0) {
    throw new IfcAbiError(
      `invalid WASM scratch block at ${scratchPtr} (${scratchLen} bytes)`,
    )
  }
  bytes(scratchPtr, scratchLen, 'WASM scratch block')

  const spanAt = (offset = 0) => {
    const view = dataView()
    return {
      ptr: view.getUint32(scratchPtr + offset, true),
      len: view.getUint32(scratchPtr + offset + 4, true),
    }
  }

  const readStringSpan = (offset = 0) => {
    const span = spanAt(offset)
    return utf8Decoder.decode(bytes(span.ptr, span.len, 'UTF-8 span'))
  }

  const check = (status: number) => {
    if (status === STATUS_OK) return
    // Never decode the scratch block unless the accessor filled it: a failed
    // accessor leaves stale bytes from an earlier call there.
    const errorStatus = exports.slopifc_wasm_last_error(scratchPtr)
    let detail: string
    if (errorStatus !== STATUS_OK) {
      detail = `error message unavailable (last_error status ${errorStatus})`
    } else {
      try {
        detail = readStringSpan()
      } catch (error) {
        detail = `error message unreadable (${error instanceof Error ? error.message : String(error)})`
      }
    }
    throw errorForStatus(status, detail)
  }

  // The Compare object keeps its own last error (compare_exports.zig).
  const checkCompare = (status: number) => {
    if (status === STATUS_OK) return
    const read = exports.slopifc_wasm_edit_compare_last_error
    let detail = 'compare: error message unavailable'
    if (typeof read === 'function' && read(scratchPtr) === STATUS_OK) {
      try { detail = readStringSpan() } catch { /* keep the fallback */ }
    }
    throw errorForStatus(status, detail)
  }

  const checkEditCommit = (status: number, handle: number) => {
    try {
      check(status)
    } catch (error) {
      if (error instanceof IfcError && (error.code === 'entity_referenced' || error.code === 'required_inverse')) {
        const readReferrer = requiredEditExport('slopifc_wasm_edit_delete_referrer')
        const referrers: IfcDeleteReferrer[] = []
        let count = 1
        let total = 0
        for (let index = 0; index < count; index++) {
          const referrerStatus = readReferrer(handle, index, scratchPtr)
          if (index === 0 && error.code === 'required_inverse' && referrerStatus !== STATUS_OK) throw error
          check(referrerStatus)
          const view = dataView()
          const attributeIndex = view.getUint32(scratchPtr + 16, true)
          count = view.getUint32(scratchPtr + 20, true)
          total = view.getUint32(scratchPtr + 24, true)
          if (count < 1 || count > 64 || total < count) throw new IfcAbiError('invalid delete referrer counts')
          referrers.push({
            entityId: view.getBigUint64(scratchPtr, true),
            referencedId: view.getBigUint64(scratchPtr + 8, true),
            entityType: readStringSpan(32),
            ...(attributeIndex === 0xffffffff ? {} : { attributeIndex }),
          })
        }
        error.referrers = referrers
        error.referrerCount = total
      }
      throw error
    }
  }

  // Older ABI 10 modules expose edit_delete but commit without the guard.
  const requireGuardedDelete = () => {
    const version = exports.slopifc_wasm_edit_guarded_delete_version
    if (typeof version !== 'function' || version() < 1) {
      throw new IfcAbiError('WASM binary too old for guarded delete. Recovery: Load the WASM binary distributed with this SDK.')
    }
  }

  /** Allocate a u64 ID transfer buffer, run `operation`, then free it. */
  const withIDs = <T>(count: number, operation: (ptr: number) => T): T => {
    if (count === 0) return operation(0)
    const ptr = allocateIDs(count)
    return withCleanup(
      () => operation(ptr),
      () => check(exports.slopifc_wasm_ids_free(ptr, count)),
    )
  }

  const writeInput = (text: string, offset = 128) => {
    const encoded = utf8Encoder.encode(text)
    if (offset + encoded.length > scratchLen) {
      throw new IfcInvalidArgumentError(
        `UTF-8 input is too large for the WASM query scratch (${encoded.length} bytes)`,
      )
    }
    const ptr = scratchPtr + offset
    bytes(ptr, encoded.length, 'query input').set(encoded)
    return { ptr, len: encoded.length }
  }

  const checkGeometryFlags = (flags: number) => {
    if (!Number.isInteger(flags) || flags < 0 || flags > 0xffffffff) throw new IfcInvalidArgumentError('geometry flags must be uint32')
  }
  const checkGeometryLimit = (limit: bigint) => {
    if (typeof limit !== 'bigint' || limit < 0n || limit > 0xffffffffffffffffn) throw new IfcInvalidArgumentError('live geometry byte cap must be a u64 bigint')
  }
  const checkBatchChunk = (kind: number, index: number) => {
    if ((kind !== 0 && kind !== 1) || !Number.isInteger(index) || index < 0 || index > 0xffffffff) throw new IfcInvalidArgumentError('invalid batch chunk kind or index')
  }
  const batchValues = (options: import('./raw-api.types.js').RawBatchOptions) =>
    [options.targetBytes, options.outputLimitBytes, options.scratchLimitBytes, options.contextLimitBytes, options.cacheLimitBytes, options.mode]

  // One temporary allocation holds IDs followed by UTF-8 bytes. Iterators
  // copy both. A non-null pointer with count zero selects no products.
  const withGeometryInputs = <T>(ids: readonly bigint[] | undefined, selector: ResolvedRepresentation | undefined,
    offset: number, live: boolean, call: (ptr: number, count: number) => T): T => {
    const count = ids?.length ?? 0
    if (ids?.some(id => typeof id !== 'bigint' || id < 0n || id > 0xffffffffffffffffn)) throw new IfcInvalidArgumentError('geometry IDs must be uint64')
    const name = selector?.representation === undefined ? undefined : utf8Encoder.encode(selector.representation)
    const words = count + Math.ceil((name?.length ?? 0) / 8)
    const block = words ? allocateIDs(words, live) : 0
    return withCleanup(() => {
      if (ids?.length) new BigUint64Array(memory.buffer, block, count).set(ids)
      if (selector) {
        const at = scratchPtr + offset
        const view = dataView()
        const start = name ? block + count * 8 : 0
        if (name) new Uint8Array(memory.buffer, start, name.length).set(name)
        const flags = (name ? 1 : 0) | (selector.contextId === undefined ? 0 : 2) | (selector.targetScale === undefined ? 0 : 4)
        view.setUint32(at, 32, true)
        view.setUint32(at + 4, flags, true)
        view.setUint32(at + 8, start, true)
        view.setUint32(at + 12, name?.length ?? 0, true)
        view.setBigUint64(at + 16, selector.contextId ?? 0n, true)
        view.setFloat64(at + 24, selector.targetScale ?? 0, true)
      }
      return call(ids === undefined ? 0 : block || scratchPtr + 64, count)
    }, () => {
      if (words) check(requiredExport('slopifc_wasm_ids_free')(block, words))
    })
  }

  // All live statistics, batch, stream and refresh results use byte
  // offsets in the same scratch block. Reacquire the view after growth.
  const word = (offset: number) => dataView().getUint32(scratchPtr + offset, true)
  const big = (offset: number) => dataView().getBigUint64(scratchPtr + offset, true)
  const size = (offset: number) => Number(big(offset))
  const triple = (offset: number): [number, number, number] => [0, 1, 2].map(i => dataView().getFloat64(scratchPtr + offset + i * 8, true)) as [number, number, number]
  const readBatchMemory = (): import('./raw-api.types.js').RawBatchMemory => ({
    outputPeak: word(0), scratchCurrent: word(4), scratchPeak: word(8),
    contextCurrent: word(12), contextPeak: word(16), cacheCurrent: word(20),
    consumerPinnedCurrent: word(24), consumerPinnedPeak: word(28), controlBytes: word(32),
  })

  /** LiveStatsV1 (`wasm/live_exports.zig`), 208 bytes at the scratch block. */
  const readLiveStats = (): import('./raw-api.types.js').RawLiveStats => {
    if (word(0) !== 1 || word(4) !== 208) throw new IfcAbiError('incompatible live geometry statistics layout')
    return {
      topology: word(8) === 1 ? 'window' : 'hook',
      scope: word(12) === 1 ? 'selected' : 'full',
      status: dataView().getInt32(scratchPtr + 16, true),
      normalMode: word(20) === 1 ? 'legacy_cached' : 'unknown',
      preflightEnabled: word(24) === 1,
      cacheEnabled: word(28) === 1,
      cacheBailedOut: word(32) === 1,
      instanceCount: word(36),
      revision: big(40),
      storage: big(48),
      closureRows: size(56), projectedRows: size(64), patchedRows: size(72),
      windowRows: size(80), windowBytes: size(88), unresolvedReferences: size(96),
      mappedItems: size(104), representationMaps: size(112),
      cacheHits: size(120), cacheMisses: size(128), cacheEvictions: size(136),
      peakBytes: size(144), retainedBytes: size(152), indexBytes: size(160), deltaBytes: size(168),
      pagesBefore: word(176), pagesAfter: word(180), livePins: word(184), pinBytes: size(192),
      projectionBytes: size(200),
    }
  }

  /** SceneInfoV1 (`wasm/refresh_exports.zig`), 120 bytes at the scratch block. */
  const readRefreshScene = (): import('./raw-api.types.js').RawRefreshSceneInfo => {
    if (word(0) !== 1 || word(4) !== 120) throw new IfcAbiError('incompatible refresh scene layout')
    return {
      scene: word(8), preflightEnabled: word(12) === 1, cache: word(16) as 0 | 1 | 2, hasFrame: word(20), bail: word(24) as 0 | 1 | 2,
      revision: big(32), storage: big(40),
      owner: big(48), referenceProduct: big(56),
      reference: triple(64), origin: triple(88), products: big(112),
    }
  }

  /** `LiveStreamOptionsV1` at scratch offset 512 (96 bytes). */
  const writeStreamOptions = (options: import('./raw-api.types.js').RawStreamOptions): number => {
    if (scratchLen < 512 + 96) throw new IfcAbiError('incompatible stream options scratch size')
    const values = [...batchValues(options), options.windowBytes]
    if (values.some(v => !Number.isInteger(v) || v < 0 || v > 0xffffffff) || options.windowBytes < 1) throw new IfcInvalidArgumentError('invalid live stream options')
    checkGeometryLimit(options.limitBytes)
    const frame = options.frame
    if (frame !== undefined && [...frame.reference, ...frame.origin].some(v => typeof v !== 'number' || !Number.isFinite(v))) throw new IfcInvalidArgumentError('stream frame must hold finite numbers')
    const base = scratchPtr + 512
    const view = dataView()
    ;[1, ...values].forEach((v, i) => view.setUint32(base + i * 4, v, true))
    view.setBigUint64(base + 32, options.limitBytes, true)
    view.setUint32(base + 40, frame === undefined ? 0 : 1, true)
    view.setUint32(base + 44, 0, true)
    for (let i = 0; i < 3; i++) {
      view.setFloat64(base + 48 + i * 8, frame?.reference[i] ?? 0, true)
      view.setFloat64(base + 72 + i * 8, frame?.origin[i] ?? 0, true)
    }
    return base
  }

  const readStreamStep = (): import('./raw-api.types.js').RawStreamStep => {
    const batch = word(0)
    const state = word(4)
    if (state === 1) return { state: 'batch', batch }
    if (state === 2) return { state: 'pending' }
    if (state === 0) return { state: 'done' }
    throw new IfcAbiError('incompatible stream state')
  }

  const streamModes = ['base', 'window', 'walk'] as const
  const readStreamInfo = (): import('./raw-api.types.js').RawLiveStreamInfo => {
    if (word(0) !== 1 || word(4) !== 232) throw new IfcAbiError('incompatible stream info layout')
    const mode = streamModes[word(8)]
    if (mode === undefined) throw new IfcAbiError('incompatible stream mode')
    return {
      mode, topology: word(12) === 0 ? 'hook' : 'window', finished: word(16) === 1, hasFrame: word(20) === 1,
      facesAreLeaves: word(24) === 1, preEnabled: word(28) === 1, preflightEnabled: word(32) === 1, cacheEnabled: word(36) === 1, cacheBailedOut: word(40) === 1,
      revision: big(48), storage: big(56), products: size(64), windows: size(72), batches: size(80), renderedProducts: size(88),
      resourceExclusions: size(96), closureRows: size(104), projectedRows: size(112), peakBytes: size(120), tableBytes: size(128),
      fullWindowBytes: size(136), deltaBytes: size(144), maxWindowBytes: size(152), cacheHits: size(160), cacheMisses: size(168), cacheEvictions: size(176),
      reference: triple(184), origin: triple(208),
    }
  }

  const allocateIDs = (count: number, live = false) => {
    if (!Number.isSafeInteger(count) || count < 1 || count > 0x1fffffff) {
      throw new IfcInvalidArgumentError('ID transfer exceeds the wasm32 address space')
    }
    check(requiredExport(live && typeof exports.slopifc_wasm_edit_live_ids_alloc === 'function' ? 'slopifc_wasm_edit_live_ids_alloc' : 'slopifc_wasm_ids_alloc')(count, scratchPtr))
    return dataView().getUint32(scratchPtr, true)
  }

  const writeConversionInputs = (
    sourceName: string,
    sidecarName: string | undefined,
  ) => {
    const source = utf8Encoder.encode(sourceName)
    const sidecar =
      sidecarName === undefined ? new Uint8Array(0) : utf8Encoder.encode(sidecarName)
    const offset = 128
    if (offset + source.length + sidecar.length > scratchLen) {
      throw new IfcInvalidArgumentError(
        'source and output names are too large for the WASM conversion scratch',
      )
    }
    const sourceNamePtr = scratchPtr + offset
    const sidecarNamePtr = sourceNamePtr + source.length
    bytes(sourceNamePtr, source.length, 'conversion source name').set(source)
    bytes(sidecarNamePtr, sidecar.length, 'conversion sidecar name').set(sidecar)
    return {
      sourceNamePtr,
      sourceNameLen: source.length,
      sidecarNamePtr: sidecar.length === 0 ? 0 : sidecarNamePtr,
      sidecarNameLen: sidecar.length,
    }
  }

  const u64Parts = (lowOffset: number, highOffset: number) => {
    const view = dataView()
    const value =
      BigInt(view.getUint32(scratchPtr + lowOffset, true)) |
      (BigInt(view.getUint32(scratchPtr + highOffset, true)) << 32n)
    if (value > BigInt(Number.MAX_SAFE_INTEGER)) {
      throw new IfcIntegerRangeError(
        `converted output length ${value} exceeds JavaScript's safe integer range`,
      )
    }
    return Number(value)
  }

  const optionalIndex = () => {
    const value = dataView().getUint32(scratchPtr, true)
    return value === UNRESOLVED ? undefined : value
  }

  function readValueDescriptor(maxKind = VALUE_KIND_BINARY, textDecoder = utf8Decoder) {
    const out = dataView()
    const kind = out.getUint32(scratchPtr, true)
    const childCount = out.getUint32(scratchPtr + 4, true)
    const flags = out.getUint32(scratchPtr + 44, true)
    if (
      kind > maxKind ||
      flags > 1 ||
      (flags === 1 && (kind !== VALUE_KIND_LIST && kind !== VALUE_KIND_TYPED)) ||
      (flags === 1 && childCount > 16)
    ) {
      throw new IfcAbiError('invalid lazy value kind or reserved field')
    }
    let integer = 0n
    let real = 0
    let text = ''
    let invalidUtf8 = false
    let rawBytes: Uint8Array | undefined
    let binary: Uint8Array = emptyBytes
    let bitLength = 0
    let expressID = 0n
    let entityIndex: number | undefined

    if (kind === VALUE_KIND_STRING) {
      const textPtr = out.getUint32(scratchPtr + 24, true)
      const textLen = out.getUint32(scratchPtr + 28, true)
      if (textLen !== 0) {
        if (textDecoder !== utf8Decoder) {
          text = readUtf8(textPtr, textLen, 'lazy value payload', textDecoder)
        } else {
          const decoded = readValidatedUtf8(textPtr, textLen, 'lazy value payload')
          text = decoded.text
          invalidUtf8 = decoded.invalidUtf8
          rawBytes = decoded.rawBytes
        }
      }
    } else if (kind === VALUE_KIND_ENUM || kind === VALUE_KIND_TYPED) {
      const textPtr = out.getUint32(scratchPtr + 24, true)
      const textLen = out.getUint32(scratchPtr + 28, true)
      text = textLen === 0 ? '' : readUtf8(textPtr, textLen, 'lazy value payload', textDecoder)
    } else if (kind === VALUE_KIND_INTEGER) {
      integer = out.getBigInt64(scratchPtr + 8, true)
    } else if (kind === VALUE_KIND_REAL) {
      real = out.getFloat64(scratchPtr + 16, true)
    } else if (kind === VALUE_KIND_REF) {
      expressID = out.getBigUint64(scratchPtr + 32, true)
      const denseIndex = out.getUint32(scratchPtr + 40, true)
      if (denseIndex !== UNRESOLVED) entityIndex = denseIndex
    } else if (kind === VALUE_KIND_BINARY) {
      const textPtr = out.getUint32(scratchPtr + 24, true)
      const textLen = out.getUint32(scratchPtr + 28, true)
      const bitLengthHigh = out.getUint32(scratchPtr + 52, true)
      if (bitLengthHigh > 0x1fffff) {
        throw new IfcAbiError('lazy binary bit length exceeds Number.MAX_SAFE_INTEGER')
      }
      bitLength = bitLengthHigh * 0x100000000 + out.getUint32(scratchPtr + 48, true)
      binary = new Uint8Array(bytes(textPtr, textLen, 'lazy value payload'))
    } else {
      // Preserve validation of reserved/span bounds on empty-payload kinds.
      const textPtr = out.getUint32(scratchPtr + 24, true)
      const textLen = out.getUint32(scratchPtr + 28, true)
      if (textLen !== 0) bytes(textPtr, textLen, 'lazy value payload')
      const bitLengthHigh = out.getUint32(scratchPtr + 52, true)
      if (bitLengthHigh > 0x1fffff) {
        throw new IfcAbiError('lazy binary bit length exceeds Number.MAX_SAFE_INTEGER')
      }
      bitLength = bitLengthHigh * 0x100000000 + out.getUint32(scratchPtr + 48, true)
      const denseIndex = out.getUint32(scratchPtr + 40, true)
      if (denseIndex !== UNRESOLVED) entityIndex = denseIndex
    }

    if (entityIndex === undefined) {
      return {
        kind,
        childCount,
        smallFlatAggregate: flags === 1,
        integer,
        real,
        text,
        ...(invalidUtf8 ? { invalidUtf8: true as const, rawBytes: rawBytes! } : {}),
        binary,
        bitLength,
        expressID,
      }
    }
    return {
      kind,
      childCount,
      smallFlatAggregate: flags === 1,
      integer,
      real,
      text,
      ...(invalidUtf8 ? { invalidUtf8: true as const, rawBytes: rawBytes! } : {}),
      binary,
      bitLength,
      expressID,
      entityIndex,
    }
  }

  // Host-owned: building this after seal must never grow linear memory. There
  // is at most one entry per distinct first-attribute string, not per query.
  // In particular arbitrary misses cannot grow the cache. No WASM views escape.
  let guidIndex: Map<string, number> | undefined
  let guidLookupSeen = false
  const ambiguousGuid = -1
  const resetGuidIndex = () => { guidIndex = undefined; guidLookupSeen = false }
  guard.state.listeners.add(resetGuidIndex)
  // Also invalidate when consumers call the checked exports directly. Existing
  // reads gain no extra WASM calls; only revision-changing wrappers do work.
  for (const name of ['slopifc_wasm_edit_commit', 'slopifc_wasm_edit_undo', 'slopifc_wasm_edit_redo'] as const) {
    const call = exports[name]
    if (call) exports[name] = (handle, out) => {
      const status = call(handle, out)
      if (status === STATUS_OK) resetGuidIndex()
      return status
    }
  }
  const propertyCall = exports.slopifc_wasm_edit_properties
  if (propertyCall) exports.slopifc_wasm_edit_properties = (...args) => {
    const status = propertyCall(...args)
    if (status === STATUS_OK) resetGuidIndex()
    return status
  }
  const editID = editEntityId
  const withRawText = <T>(text: string, operation: (ptr: number, len: number) => T): T => {
    validateEditString(text)
    const encoded = utf8Encoder.encode(text)
    return withEditBytes(encoded, operation)
  }
  const withEditAllocation = <T>(length: number, operation: (ptr: number, len: number) => T, meshHandle?: number): T => {
    const count = Math.ceil(length / 8)
    if (count === 0) return operation(0, 0)
    if (count > 0x1fffffff) throw new IfcInvalidArgumentError('edit input exceeds the wasm32 address space')
    if (meshHandle === undefined) check(requiredEditExport('slopifc_wasm_edit_input_alloc')(count, scratchPtr))
    else check(requiredEditExport('slopifc_wasm_edit_mesh_input_alloc')(meshHandle, count, scratchPtr))
    const ptr = dataView().getUint32(scratchPtr, true)
    return withCleanup(
      () => operation(ptr, length),
      () => check(meshHandle === undefined ? exports.slopifc_wasm_ids_free(ptr, count) : requiredEditExport('slopifc_wasm_edit_mesh_input_free')(ptr, count)),
    )
  }
  const withEditBytes = <T>(encoded: Uint8Array, operation: (ptr: number, len: number) => T): T =>
    withEditAllocation(encoded.length, (ptr, len) => {
      if (len !== 0) bytes(ptr, len, 'raw edit input').set(encoded)
      return operation(ptr, len)
    })

  // Builder requests: version, flags, then (ptr, count) spans at fixed offsets.
  // Columns are package-owned copies; each lands 8-aligned in one transfer
  // allocation followed by the ID output. The result is 128 bytes at scratch.
  type BuilderColumn = readonly [offset: number, data: Uint8Array | Int32Array | Uint32Array | Float32Array | Float64Array | BigUint64Array, count: number]
  const frameColumns = (offset: number, frames: import('../core/builders.js').OwnedFrames): BuilderColumn[] => [
    [offset, frames.positions, frames.positions.length / 3],
    [offset + 8, frames.axes, frames.axes.length / 3],
    [offset + 16, frames.refDirections, frames.refDirections.length / 3],
  ]
  // A builder with a signal polls it between chunks through the reserved
  // callback stream. A cancelled batch publishes nothing and throws the
  // signal's reason; an abort after the last poll leaves the batch published.
  const callBuilder = (call: () => number, signal: AbortSignal | undefined) => {
    if (signal === undefined) return check(call())
    try {
      conversionBridge.polling(() => signal.aborted, () => check(call()))
    } catch (error) {
      if (signal.aborted) throw builderAbortReason(signal)
      throw error
    }
  }
  const runBuilder = (
    handle: number,
    name: 'slopifc_wasm_edit_byog' | 'slopifc_wasm_edit_swept_solids' | 'slopifc_wasm_edit_products' | 'slopifc_wasm_edit_mapped_items' | 'slopifc_wasm_edit_analytic_breps',
    requestBytes: number, idsAt: number, rows: number, columns: readonly BuilderColumn[],
    header: (view: DataView, request: number) => void, measureTimings: boolean, signal?: AbortSignal, mapCount = 0, attributes?: EditValue,
  ) => {
    const start = measureTimings ? performance.now() : 0
    const call = requiredEditExport(name)
    const extra = attributes === undefined ? undefined : encodeEditValue(attributes)
    let length = 0
    const placed = columns.map(([offset, data, count]) => {
      const at = length
      length += Math.ceil(data.byteLength / 8) * 8
      return { offset, data, count, at }
    })
    const idsOffset = length
    const idCount = Math.max(rows, 0) + mapCount
    const ids = new BigUint64Array(idCount)
    return withEditAllocation(idsOffset + idCount * 8, ptr => {
      const request = scratchPtr + 128
      bytes(request, requestBytes, 'builder request').fill(0)
      const view = dataView()
      view.setUint32(request, 1, true)
      view.setUint32(request + 4, (measureTimings ? 1 : 0) | (signal === undefined ? 0 : 2), true)
      header(view, request)
      for (const { offset, data, count, at } of placed) {
        if (count === 0) continue
        view.setUint32(request + offset, ptr + at, true)
        view.setUint32(request + offset + 4, count, true)
        bytes(ptr + at, data.byteLength, 'builder input column').set(new Uint8Array(data.buffer, data.byteOffset, data.byteLength))
      }
      if (idCount !== 0) {
        view.setUint32(request + idsAt, ptr + idsOffset, true)
        view.setUint32(request + idsAt + 4, rows, true)
        if (mapCount > 0) {
          view.setUint32(request + idsAt + 8, ptr + idsOffset + rows * 8, true)
          view.setUint32(request + idsAt + 12, mapCount, true)
        }
      }
      const before = measureTimings ? performance.now() : 0
      if (extra === undefined) callBuilder(() => call(handle, request, scratchPtr), signal)
      else withEditBytes(extra, (input, size) => {
        const extended = requiredEditExport('slopifc_wasm_edit_products_v2')
        callBuilder(() => extended(handle, request, input, size, scratchPtr), signal)
      })
      const after = measureTimings ? performance.now() : 0
      const out = dataView()
      const integer = (offset: number) => Number(out.getBigUint64(scratchPtr + offset, true))
      const time = (offset: number) => out.getFloat64(scratchPtr + offset, true)
      ids.set(new BigUint64Array(memory.buffer, ptr + idsOffset, idCount))
      resetGuidIndex()
      return {
        ids,
        firstID: out.getBigUint64(scratchPtr, true),
        revision: out.getBigUint64(scratchPtr + 8, true),
        recordCount: out.getUint32(scratchPtr + 16, true),
        mapID: out.getBigUint64(scratchPtr + 24, true),
        metrics: {
          upperBoundBytes: integer(32), bodyBytes: integer(40), growCount: integer(48),
          committedBytes: integer(56), committedSlackBytes: integer(64), growMs: time(72),
          checksMs: time(80), internMs: time(88), formattingMs: time(96), assemblyMs: time(104),
          bookkeepingMs: time(112), commitMs: time(120),
          hostUploadMs: before - start, hostDeliveryMs: measureTimings ? performance.now() - after : 0,
        },
      }
    }, handle)
  }

  const api = {
    /** Loader-only configuration; immutable sessions make no extra WASM call. */
    setEditMemoryLimit(pages: number): void { editMemoryLimit = pages; editMemoryConfigured = false },
    clashPolling<T>(poll: () => boolean, run: () => T): T { return conversionBridge.polling(poll, run) },
    abiVersion,
    scratchPtr,
    scratchLen,
    instance,
    memory,
    exports,
    editCreateTyped(handle: number, typeID: number, attributes: readonly EditValueInput[] | Uint8Array, version = 1): bigint {
      if (!Number.isInteger(version) || version < 0 || version > 0xffffffff) throw new IfcInvalidArgumentError('edit value version must be u32')
      if (!Number.isInteger(typeID) || typeID < 0 || typeID > 0xffffffff) throw new IfcInvalidArgumentError('edit type ID must be u32')
      const encoded = attributes instanceof Uint8Array ? attributes : encodeEditAttributes(attributes)
      return withEditBytes(encoded, (ptr, len) => {
        check(requiredEditExport('slopifc_wasm_edit_create_typed')(handle, typeID, version, ptr, len, scratchPtr))
        return dataView().getBigUint64(scratchPtr, true)
      })
    },
    editCreateTypedAt(handle: number, id: bigint, typeID: number, encoded: Uint8Array): void {
      withEditBytes(encoded, (ptr, len) => {
        check(requiredEditExport('slopifc_wasm_edit_create_typed_at')(handle, id, typeID, 1, ptr, len))
      })
    },
    editSetTyped(handle: number, expressID: bigint | number, attribute: number, value: EditValueInput | Uint8Array, version = 1): void {
      if (!Number.isInteger(version) || version < 0 || version > 0xffffffff) throw new IfcInvalidArgumentError('edit value version must be u32')
      expressID = editID(expressID)
      if (!Number.isInteger(attribute) || attribute < 0 || attribute > 0xffffffff) throw new IfcInvalidArgumentError('edit attribute index must be u32')
      try {
        const encoded = value instanceof Uint8Array ? value : encodeEditValue(value)
        const setTyped = requiredEditExport('slopifc_wasm_edit_set_typed')
        // Small payloads (nearly all scalar attribute edits) fit in the tail of
        // the module's scratch block, avoiding two WASM alloc/free round-trips.
        if (encoded.length <= scratchLen - 128) {
          const ptr = scratchPtr + 128
          if (encoded.length !== 0) byteView().set(encoded, ptr)
          check(setTyped(handle, expressID, attribute, version, ptr, encoded.length))
        } else {
          withEditBytes(encoded, (ptr, len) => check(setTyped(handle, expressID, attribute, version, ptr, len)))
        }
      } catch (error) {
        return editErrorContext(error, { entityId: expressID, attributeIndex: attribute, receivedKind: value instanceof Uint8Array ? undefined : value.kind })
      }
    },
    editPrepare(handle: number, capBytes = 0n): void {
      if (typeof capBytes !== 'bigint' || capBytes < 0n || capBytes > 0xffffffffffffffffn) throw new IfcInvalidArgumentError('reference index cap must be a u64 bigint')
      check(requiredEditExport('slopifc_wasm_edit_prepare')(handle, capBytes))
    },
    editDeleteIndexSupported(): boolean {
      return typeof exports.slopifc_wasm_edit_delete_index_v1 === 'function'
    },
    /** 0 inspect, 1 explicit step, 2 cancel a build, 3 automatic step, 4 release. */
    editDeleteIndex(handle: number, command: 0 | 1 | 2 | 3 | 4, budget: import('../core/delete-index.js').IfcDeleteIndexBudget = {}, rows = 32768): import('../core/delete-index.js').IfcDeleteIndexInfo {
      const limit = (value: bigint | undefined) => {
        if (value === undefined) return 0xffffffffffffffffn
        if (typeof value !== 'bigint' || value < 0n || value > 0xffffffffffffffffn) throw new IfcInvalidArgumentError('delete index budget must be a u64 bigint')
        return value
      }
      if (!Number.isInteger(rows) || rows <= 0 || rows > 0xffffffff) throw new IfcInvalidArgumentError('delete index rows per step must be a positive u32')
      const call = requiredEditExport('slopifc_wasm_edit_delete_index_v1')
      check(call(handle, command, rows, limit(budget.maxRetainedBytes), limit(budget.maxRequestedPeakBytes), limit(budget.maxCommittedBytes), scratchPtr))
      const view = dataView()
      const word = (offset: number) => view.getUint32(scratchPtr + offset, true)
      const size = (offset: number) => Number(view.getBigUint64(scratchPtr + offset, true))
      const phase = (['idle', 'measure', 'count', 'fill', 'ready', 'deferred', 'released'] as const)[word(0)]
      if (phase === undefined) throw new IfcParseError('invalid delete index phase')
      return {
        phase, rowsProcessed: word(4), totalRows: word(8), automaticDue: word(12) === 1, automatic: word(16) === 1,
        fallbackScans: size(24), retainedBytes: size(32), requestedPeakBytes: size(40), committedBytes: size(48), deltaBytes: size(56),
      }
    },
    editIndexRelease(handle: number): void { check(requiredEditExport('slopifc_wasm_edit_index_release')(handle)) },
    editIndexInfo(handle: number): import('./raw-api.types.js').RawEditIndexInfo {
      check(requiredEditExport('slopifc_wasm_edit_index_info')(handle, scratchPtr))
      const view = dataView()
      const word = (offset: number) => Number(view.getBigUint64(scratchPtr + offset, true))
      return {
        segmentBytes: word(0), deltaBytes: word(8), filterBytes: word(16),
        coveredTargets: word(24), edges: word(32), buildPeak: word(40),
        fallbackScans: word(48), scannedBodies: word(56), linkOperations: word(64),
        present: view.getUint32(scratchPtr + 72, true) === 1,
        scanMode: (view.getUint32(scratchPtr + 76, true) & 1) !== 0,
        lazyBuildDeferred: (view.getUint32(scratchPtr + 76, true) & 2) !== 0,
        lazyBuildFallbacks: view.getUint32(scratchPtr + 76, true) >>> 2,
      }
    },
    editProperties(handle: number, operation: 0 | 1 | 2 | 4, input: EditValue | Uint8Array): bigint {
      // Value edits (1) can split shared sets and delete emptied relationships, and
      // membership edits (2) delete empty relationships: both need the guard.
      if (operation === 1 || operation === 2) requireGuardedDelete()
      return withEditBytes(input instanceof Uint8Array ? input : encodeEditValue(input), (ptr, len) => {
        checkEditCommit(requiredEditExport('slopifc_wasm_edit_properties')(handle, operation, 1, ptr, len, scratchPtr), handle)
        return dataView().getBigUint64(scratchPtr, true)
      })
    },
    editPropertyValues(handle: number, input: EditValue | Uint8Array, routes: import('./raw-api.types.js').RawEditPropertyRoute[]): bigint {
      requireGuardedDelete()
      // Allocate all JS slots and native output storage before publication. The
      // native helper validates cardinality/order and writes core-produced routes.
      const encoded = input instanceof Uint8Array ? input : encodeEditValue(input)
      const offset = Math.ceil(encoded.length / 8) * 8
      const length = offset + 16 + routes.length * 24
      if (length > 0xffffffff) throw new IfcInvalidArgumentError('property result exceeds wasm32 memory. Reduce the selection.')
      const storage = new Uint8Array(length)
      storage.set(encoded)
      return withEditBytes(storage, ptr => {
        const out = ptr + offset
        dataView().setBigUint64(out, BigInt(routes.length), true)
        checkEditCommit(requiredEditExport('slopifc_wasm_edit_properties')(handle, 3, 1, ptr, encoded.length, out), handle)
        const view = dataView()
        for (let i = 0; i < routes.length; i++) {
          const row = routes[i]!
          row.propertySet = view.getBigUint64(out + 16 + i * 24 + 8, true)
          row.property = view.getBigUint64(out + 16 + i * 24 + 16, true)
        }
        return view.getBigUint64(out + 8, true)
      })
    },
    editGlobalId(randomBytes: Uint8Array): string {
      if (randomBytes.length !== 16) throw new IfcInvalidArgumentError('GlobalId requires 16 random bytes')
      return withEditBytes(randomBytes, (ptr, len) => {
        check(requiredEditExport('slopifc_wasm_edit_global_id')(ptr, len, scratchPtr))
        return utf8Decoder.decode(bytes(scratchPtr, 22, 'GlobalId'))
      })
    },
    editBulk<T>(handle: number, op: BulkOp, flag: boolean, args: EditValue[], read: (output: ReturnType<typeof bulkOutput>) => T): T {
      const execute = requiredEditExport('slopifc_wasm_edit_bulk_v1')
      const release = requiredEditExport('slopifc_wasm_edit_bulk_release_v1')
      return withEditBytes(encodeEditValue({ kind: 'list', values: args }), (ptr, len) =>
        withEditAllocation(80, out => {
          checkEditCommit(execute(handle, op, Number(flag), ptr, len, out), handle)
          if (op < BulkOp.Properties && !flag) resetGuidIndex()
          return withCleanup(() => read(bulkOutput(dataView(), out)), release)
        }))
    },
    editRemoveProducts(handle: number, ids: readonly bigint[], preview: boolean, cascadeParts: boolean, detailed = false) {
      const v2 = cascadeParts || detailed || (preview && exports.slopifc_wasm_edit_remove_products_v2)
        ? requiredEditExport('slopifc_wasm_edit_remove_products_v2') : undefined
      const input: EditValue = { kind: 'list', values: ids.map(expressID => ({ kind: 'ref', expressID })) }
      return withEditBytes(encodeEditValue(input), (ptr, len) => {
        const limit = 64
        const size = 16 + 4 * limit * 8
        return withEditAllocation(v2 ? size + 8 : preview ? size : 0, out => {
          let survivingPartIds: bigint[] | undefined
          if (v2) {
            checkEditCommit(v2(handle, ptr, len, Number(preview), Number(cascadeParts), out), handle)
            const view = dataView()
            const start = view.getUint32(out + size, true)
            const count = view.getUint32(out + size + 4, true)
            survivingPartIds = withCleanup(
              () => Array.from({ length: count }, (_, i) => view.getBigUint64(start + i * 8, true)),
              () => check(exports.slopifc_wasm_ids_free(start, count)),
            )
          } else {
            const remove = requiredEditExport('slopifc_wasm_edit_remove_products')
            checkEditCommit(remove(handle, ptr, len, Number(preview), preview ? out : scratchPtr), handle)
          }
          const view = dataView()
          const groups = Array.from({ length: preview ? 4 : 0 }, (_, group) => {
            const count = view.getUint32(out + group * 4, true)
            const ids = Array.from({ length: Math.min(limit, count) }, (_, i) => view.getBigUint64(out + 16 + (group * limit + i) * 8, true))
            return { count, ids }
          })
          return { groups, survivingPartIds }
        })
      })
    },
    editBim(handle: number, command: boolean, input: EditValue): unknown[] {
      const decodeTuple = (out: number, size: number): unknown[] => {
        const view = dataView()
        if (out + size > view.byteLength) throw new IfcAbiError('BIM result outside memory')
        if (command) resetGuidIndex()
        let cursor = out
        function take(bytes: number): number {
          const start = cursor
          cursor += bytes
          if (cursor > out + size) throw new IfcAbiError('Truncated BIM result')
          return start
        }
        function read(depth = 0): unknown {
          if (depth > 16) throw new IfcAbiError('Invalid BIM result nesting')
          const tag = view.getUint8(take(1))
          switch (tag) {
            case 0: return undefined
            case 2: {
              const n = view.getBigInt64(take(8), true)
              if (n < 0n || n > 0xffffffffn) throw new IfcAbiError('Invalid BIM u32')
              return Number(n)
            }
            case 7: {
              const n = view.getUint32(take(4), true)
              return new TextDecoder('utf-8', { ignoreBOM: true }).decode(new Uint8Array(view.buffer, take(n), n))
            }
            case 4: return view.getFloat64(take(8), true)
            case 5: {
              const flag = view.getUint8(take(1))
              if (flag > 1) throw new IfcAbiError('Invalid BIM boolean')
              return flag === 1
            }
            case 10: return view.getBigUint64(take(8), true)
            case 12: {
              const n = view.getUint32(take(4), true)
              if (n > out + size - cursor) throw new IfcAbiError('Invalid BIM result length')
              return Array.from({ length: n }, () => read(depth + 1))
            }
            default: throw new IfcAbiError('Invalid BIM result tag')
          }
        }
        const tuple = read()
        if (!Array.isArray(tuple) || cursor !== out + size) throw new IfcAbiError('Invalid BIM result tuple')
        return tuple
      }
      return withEditBytes(encodeEditValue(input), (ptr, len) => {
        if (exports.slopifc_wasm_edit_bim_exec !== undefined) {
          const status = exports.slopifc_wasm_edit_bim_exec(handle, 1, ptr, len, command ? 1 : 0, scratchPtr)
          if (command) checkEditCommit(status, handle)
          else check(status)
          const span = spanAt()
          return decodeTuple(span.ptr, span.len)
        }
        const run = requiredEditExport(command ? 'slopifc_wasm_edit_bim_command' : 'slopifc_wasm_edit_bim_query')
        let capacity = 65536
        const maxAttempts = command ? 1 : 2
        for (let attempt = 0; attempt < maxAttempts; attempt++) {
          const result = withEditAllocation(capacity, out => {
            const status = run(handle, 1, ptr, len, out, capacity, scratchPtr)
            if (command) checkEditCommit(status, handle)
            else check(status)
            const view = dataView()
            const size = view.getUint32(scratchPtr, true)
            if (size > capacity) {
              if (command) {
                throw new IfcAbiError(
                  `BIM command result (${size} bytes) exceeded legacy buffer (${capacity} bytes); update slopifc.wasm to a build exporting slopifc_wasm_edit_bim_exec`,
                )
              }
              capacity = size
              return undefined
            }
            return decodeTuple(out, size)
          })
          if (result !== undefined) return result
        }
        throw new IfcAbiError('BIM result size changed during retry')
      })
    },
    editCreateProduct(handle: number, input: EditValue): bigint {
      return withEditBytes(encodeEditValue(input), (ptr, len) => {
        checkEditCommit(requiredEditExport('slopifc_wasm_edit_create_product')(handle, ptr, len, scratchPtr), handle)
        return dataView().getBigUint64(scratchPtr, true)
      })
    },
    editBootstrap(handle: number, input: EditValue): import('../core/authoring.js').IfcBootstrapResult {
      return withEditBytes(encodeEditValue(input), (ptr, len) => {
        check(requiredEditExport('slopifc_wasm_edit_bootstrap')(handle, 1, ptr, len, scratchPtr))
        resetGuidIndex()
        const view = dataView()
        const id = (offset: number) => view.getBigUint64(scratchPtr + offset, true)
        const site = id(40), building = id(48), storey = id(56), ownerHistory = id(64)
        return {
          project: id(0), units: id(8), modelContext: id(16), bodyContext: id(24), axisContext: id(32),
          ...(site === 0n ? {} : { spatial: { site, building, storey } }),
          ...(ownerHistory === 0n ? {} : { ownerHistory }),
        }
      })
    },
    editStoreys(handle: number, input: EditValue, count: number): BigUint64Array {
      const encoded = encodeEditValue(input)
      const idsOffset = Math.ceil(encoded.length / 8) * 8
      return withEditAllocation(idsOffset + count * 8, ptr => {
        bytes(ptr, encoded.length, 'storey input').set(encoded)
        const out = ptr + idsOffset
        check(requiredEditExport('slopifc_wasm_edit_storeys')(handle, 1, ptr, encoded.length, out, count))
        resetGuidIndex()
        const view = dataView()
        const ids = new BigUint64Array(count)
        for (let i = 0; i < count; i++) ids[i] = view.getBigUint64(out + i * 8, true)
        return ids
      })
    },
    editTriangleMeshes(handle: number, columns: import('../core/triangle-meshes.js').IfcTriangleMeshColumns, measureTimings = false, signal?: AbortSignal): import('../core/triangle-meshes.js').IfcTriangleMeshResult {
      const start = measureTimings ? performance.now() : 0
      const { positions, indices, offsets, closed } = columns
      const positionsType = typedArrayTag.call(positions)
      if ((positionsType !== 'Float32Array' && positionsType !== 'Float64Array') ||
          typedArrayTag.call(indices) !== 'Uint32Array' || typedArrayTag.call(offsets) !== 'Uint32Array' || typedArrayTag.call(closed) !== 'Uint8Array') {
        throw new IfcInvalidArgumentError('mesh positions must be Float32Array or Float64Array, indices and offsets Uint32Array, and closed Uint8Array')
      }
      if (closed.length === 0 || offsets.length !== closed.length * 2 || positions.length % 3 !== 0 || indices.length % 3 !== 0) {
        throw new IfcInvalidArgumentError('invalid mesh column lengths')
      }
      const inputs = [positions, indices, offsets, closed]
      const counts = inputs.map(source => source.length)
      const sources = inputs.map(source => {
        const span = new Uint8Array(source.buffer, source.byteOffset, source.byteLength)
        return source.buffer === memory.buffer ? span.slice() : span
      })
      const inputLength = sources.reduce((size, source) => size + source.length, 0)
      const idsOffset = Math.ceil(inputLength / 8) * 8
      const call = requiredEditExport('slopifc_wasm_edit_triangle_meshes')
      const meshIDs = new BigUint64Array(counts[3]!)
      return withEditAllocation(idsOffset + counts[3]! * 8, ptr => {
        const request = scratchPtr + 128
        const view = dataView()
        view.setUint32(request, 1, true)
        const width = positionsType === 'Float32Array' ? 4 : 8
        view.setUint32(request + 4, (measureTimings ? 0x80000000 : 0) + (signal === undefined ? 0 : 0x40000000) + width, true)
        let offset = ptr
        for (const [i, source] of sources.entries()) {
          view.setUint32(request + 8 + i * 8, offset, true)
          view.setUint32(request + 12 + i * 8, counts[i]!, true)
          bytes(offset, source.length, 'mesh input column').set(source)
          offset += source.length
        }
        const idPtr = ptr + idsOffset
        view.setUint32(request + 40, idPtr, true)
        view.setUint32(request + 44, counts[3]!, true)
        const before = measureTimings ? performance.now() : 0
        callBuilder(() => call(handle, request, scratchPtr), signal)
        const after = measureTimings ? performance.now() : 0
        const out = dataView()
        const integer = (offset: number) => Number(out.getBigUint64(scratchPtr + offset, true))
        const time = (offset: number) => out.getFloat64(scratchPtr + offset, true)
        meshIDs.set(new BigUint64Array(memory.buffer, idPtr, meshIDs.length))
        resetGuidIndex()
        return {
          meshIDs,
          firstID: out.getBigUint64(scratchPtr, true),
          revision: out.getBigUint64(scratchPtr + 8, true),
          recordCount: out.getUint32(scratchPtr + 16, true),
          metrics: {
            upperBoundBytes: integer(24), bodyBytes: integer(32), growCount: integer(40),
            committedBytes: integer(48), committedSlackBytes: integer(56), growMs: time(64),
            checksMs: time(72), formattingMs: time(80), assemblyMs: time(88),
            bookkeepingMs: time(96), commitMs: time(104),
            hostUploadMs: before - start, hostDeliveryMs: measureTimings ? performance.now() - after : 0,
          },
        }
      }, handle)
    },
    editSweptSolids(handle: number, columns: import('../core/builders.js').OwnedSweptSolids, measureTimings = false, signal?: AbortSignal): import('../core/builders.js').IfcSweptSolidResult {
      const { profileKinds, profileParameters, placements, kinds, directions, axisOrigins, depthsOrAngles, ringPoints, ringOffsets, profileRingOffsets } = columns
      const { ids, ...result } = runBuilder(handle, 'slopifc_wasm_edit_swept_solids', 112, 80, kinds.length, [
        [8, profileKinds, profileKinds.length], [16, profileParameters, profileParameters.length / 4],
        ...frameColumns(24, placements), [48, kinds, kinds.length], [56, directions, directions.length / 3],
        [64, axisOrigins, axisOrigins.length / 3], [72, depthsOrAngles, depthsOrAngles.length],
        [88, ringPoints, ringPoints.length / 2], [96, ringOffsets, ringOffsets.length], [104, profileRingOffsets, profileRingOffsets.length],
      ], () => {}, measureTimings, signal)
      return { ...result, solidIDs: ids }
    },
    editProducts(handle: number, columns: import('../core/builders.js').OwnedProducts & { randomBytes: Uint8Array }, names: { bytes: Uint8Array; offsets: BigUint64Array; present: Uint8Array }, measureTimings = false, signal?: AbortSignal): import('../core/builders.js').IfcProductResult {
      const { kinds, placements, containers, items, itemOffsets, randomBytes } = columns
      const { ids, ...result } = runBuilder(handle, 'slopifc_wasm_edit_products', 120, 112, 2 * kinds.length, [
        [24, kinds, kinds.length], ...frameColumns(32, placements), [56, containers, containers.length], [64, items, items.length],
        [72, itemOffsets, itemOffsets.length], [80, names.bytes, names.bytes.length], [88, names.offsets, names.offsets.length],
        [96, names.present, names.present.length], [104, randomBytes, randomBytes.length],
      ], (view, request) => {
        const flags = view.getUint32(request + 4, true)
        view.setUint32(request + 4, flags | 64 | (columns.globalIds === undefined ? 0 : 32), true)
        view.setBigUint64(request + 8, columns.bodyContext, true)
        view.setBigUint64(request + 16, columns.ownerHistory ?? 0n, true)
      }, measureTimings, signal, 0, productAttributes(columns))
      return { ...result, productIDs: ids.subarray(0, kinds.length), placementIDs: ids.subarray(kinds.length) }
    },
    editAnalyticBreps(handle: number, columns: import('../core/builders.js').OwnedAnalyticBreps, encoding: number, measureTimings = false, signal?: AbortSignal): import('../core/builders.js').IfcAnalyticBrepResult {
      const start = 16
      const idsAt = start + 8 * brepColumns.length
      const spans: BuilderColumn[] = brepColumns.map(([name, , width], index) =>
        [start + index * 8, columns[name], columns[name].length / width])
      const { ids, mapID: _, ...result } = runBuilder(handle, 'slopifc_wasm_edit_analytic_breps', idsAt + 8, idsAt, columns.itemKinds.length,
        spans, (view, request) => view.setUint32(request + 8, encoding, true), measureTimings, signal)
      return { ...result, itemIDs: ids }
    },
    editByog(handle: number, a: import('../core/byog.js').PreparedGeometryAsset, meta: EditValue, rows: number, mode: number, flags: number, signal?: AbortSignal) {
      const wire = encodeEditValue(meta)
      const groups = a.groupPartOffsets.length - 1
      const columns: BuilderColumn[] = [
        [16, a.positions, a.positions.length],
        [24, a.indices, a.indices.length],
        [32, a.partOffsets, a.partOffsets.length],
        [40, a.partClosed, a.partClosed.length],
        [48, a.partMaterials, a.partMaterials.length],
        [56, a.materialsRgba, a.materialsRgba.length / 4],
        [64, a.materialFlags, a.materialFlags.length],
        [72, a.materialNames, a.materialNames.length],
        [80, a.materialNameOffsets, a.materialNameOffsets.length],
        [88, a.groupPartIndices, a.groupPartIndices.length],
        [96, a.groupPartOffsets, a.groupPartOffsets.length],
        [104, a.nodeGroupIndices, a.nodeGroupIndices.length],
        [112, a.nodePositions, a.nodePositions.length / 3],
        [120, a.nodeAxes, a.nodeAxes.length / 3],
        [128, a.nodeRefDirections, a.nodeRefDirections.length / 3],
        [136, a.nodeScales, a.nodeScales.length / 3],
        [144, a.nodeMirrored, a.nodeMirrored.length],
        [152, wire, wire.length],
      ]
      const result = runBuilder(handle, 'slopifc_wasm_edit_byog', 176, 160, rows, columns, (view, request) => {
        view.setUint32(request+4, flags | (signal ? 2 : 0) | (a.positions instanceof Float32Array ? 4 : 0), true)
        view.setUint32(request+8, mode, true)
      }, false, signal, groups)
      return { productIds: result.ids.subarray(0,rows), representationMapIds: result.ids.subarray(rows).filter(id=>id!==0n),
        revision: result.revision, lossReport: a.lossReport }
    },
    editMappedItems(handle: number, columns: import('../core/builders.js').OwnedMappedItems, measureTimings = false, signal?: AbortSignal): import('../core/builders.js').IfcMappedItemResult {
      const { items, transforms, scales, mirrored } = columns
      const { ids, mapID, ...result } = runBuilder(handle, 'slopifc_wasm_edit_mapped_items', 72, 64, transforms.positions.length / 3, [
        [16, items, items.length], ...frameColumns(24, transforms), [48, scales, scales.length], [56, mirrored, mirrored.length],
      ], (view, request) => view.setBigUint64(request + 8, columns.bodyContext, true), measureTimings, signal)
      return { ...result, representationMap: mapID, mappedItemIDs: ids }
    },
    editStampHeader(handle: number, input: EditValue): void {
      withEditBytes(encodeEditValue(input), (ptr, len) =>
        check(requiredEditExport('slopifc_wasm_edit_stamp_header')(handle, 1, ptr, len)))
    },
    editEnsureOwnerHistory(handle: number, input: EditValue): bigint {
      return withEditBytes(encodeEditValue(input), (ptr, len) => {
        check(requiredEditExport('slopifc_wasm_edit_ensure_owner_history')(handle, 1, ptr, len, scratchPtr))
        return dataView().getBigUint64(scratchPtr, true)
      })
    },
    editBegin(handle: number, options?: { guardedDelete: boolean }): void {
      if (options?.guardedDelete) requireGuardedDelete()
      check(requiredEditExport('slopifc_wasm_edit_begin')(handle))
    },
    editComposeBuilders(handle: number): void { check(requiredEditExport('slopifc_wasm_edit_compose_builders')(handle)) },
    editAbort(handle: number): void { check(requiredEditExport('slopifc_wasm_edit_abort')(handle)) },
    editReplaceRaw(handle: number, expressID: bigint | number, statement: string): void {
      expressID = editID(expressID)
      withRawText(statement, (ptr, len) => check(requiredEditExport('slopifc_wasm_edit_replace_raw')(handle, expressID, ptr, len)))
    },
    editReserveIDs(handle: number, count: bigint): bigint {
      check(requiredEditExport('slopifc_wasm_edit_reserve_ids')(handle, editID(count), scratchPtr))
      return dataView().getBigUint64(scratchPtr, true)
    },
    editCreateRaw(handle: number, statement: string): number {
      return withRawText(statement, (ptr, len) => {
        check(requiredEditExport('slopifc_wasm_edit_create_raw')(handle, ptr, len, scratchPtr))
        return dataView().getUint32(scratchPtr, true)
      })
    },
    editDelete(handle: number, expressID: bigint | number): void {
      requireGuardedDelete()
      check(requiredEditExport('slopifc_wasm_edit_delete')(handle, editID(expressID)))
    },
    editCommit(handle: number): bigint {
      checkEditCommit(requiredEditExport('slopifc_wasm_edit_commit')(handle, scratchPtr), handle)
      return dataView().getBigUint64(scratchPtr, true)
    },
    editUndo(handle: number): bigint {
      check(requiredEditExport('slopifc_wasm_edit_undo')(handle, scratchPtr))
      return dataView().getBigUint64(scratchPtr, true)
    },
    editRedo(handle: number): bigint {
      check(requiredEditExport('slopifc_wasm_edit_redo')(handle, scratchPtr))
      return dataView().getBigUint64(scratchPtr, true)
    },
    editClearHistoryPreflight(handle: number): import('../snapshot/editing.types.js').IfcClearHistoryPreflight {
      check(requiredEditExport('slopifc_wasm_edit_clear_history_preflight')(handle, scratchPtr))
      const view = dataView()
      return {
        neededBytes: Number(view.getBigUint64(scratchPtr, true)),
        availableBytes: Number(view.getBigUint64(scratchPtr + 8, true)),
        liveBytes: Number(view.getBigUint64(scratchPtr + 16, true)),
        reclaimableBytes: Number(view.getBigUint64(scratchPtr + 24, true)),
        fits: view.getUint32(scratchPtr + 32, true) === 1,
      }
    },
    editClearHistory(handle: number): bigint {
      check(requiredEditExport('slopifc_wasm_edit_clear_history')(handle, scratchPtr))
      return dataView().getBigUint64(scratchPtr, true)
    },
    editRevision(handle: number): bigint {
      check(requiredEditExport('slopifc_wasm_edit_revision')(handle, scratchPtr))
      return dataView().getBigUint64(scratchPtr, true)
    },
    editDirty(handle: number): boolean {
      check(requiredEditExport('slopifc_wasm_edit_dirty')(handle, scratchPtr))
      return dataView().getUint32(scratchPtr, true) === 1
    },
    /** Saturating retained-history bytes, in the existing stats word at +72.
     * Keep memoryStats()'s enumerable shape unchanged for sealed sessions. */
    editHistoryBytes(handle: number): number {
      api.memoryStats(handle)
      return dataView().getUint32(scratchPtr + 72, true)
    },
    editSummary(handle: number): RawEditSummary {
      const call = requiredEditExport('slopifc_wasm_edit_summary')
      check(call(handle, 0, 0, scratchPtr))
      const count = dataView().getUint32(scratchPtr + 8, true)
      return withIDs(count, ptr => {
        check(call(handle, ptr, count, scratchPtr))
        const view = dataView()
        const flags = view.getUint32(scratchPtr + 12, true)
        const hasRange = (flags & 4) !== 0
        if (hasRange) check(requiredEditExport('slopifc_wasm_edit_summary_range')(handle, scratchPtr + 16, scratchPtr + 24))
        const recordCount = hasRange ? view.getUint32(scratchPtr + 24, true) : 0
        return {
          revision: view.getBigUint64(scratchPtr, true),
          touchedIDs: Array.from(new BigUint64Array(memory.buffer, ptr, count)),
          relationshipRecordsChanged: (flags & 1) !== 0,
          geometryAffectingChanged: (flags & 2) !== 0,
          ...(recordCount === 0 ? {} : { createdRange: { firstID: view.getBigUint64(scratchPtr + 16, true), recordCount } }),
        }
      })
    },
    editSaveBuffered(handle: number): RawEditBufferedSave {
      return profileSync('save.buffered-and-copy', () => {
        profileSync('save.native', () => check(requiredEditExport('slopifc_wasm_edit_save_buffered')(handle, scratchPtr, scratchPtr + 8)))
        const span = spanAt()
        return { bytes: new Uint8Array(bytes(span.ptr, span.len, 'buffered save')), token: dataView().getUint32(scratchPtr + 8, true) }
      })
    },
    /** Pull-stream directly into one JS Uint8Array, avoiding whole-file linear-memory allocation. */
    editSavePullFast(handle: number): Uint8Array {
      return profileSync('save.buffered-and-copy', () => {
        const begin = requiredEditExport('slopifc_wasm_edit_save_begin')
        const saveLength = requiredEditExport('slopifc_wasm_edit_save_length')
        const nextChunk = requiredEditExport('slopifc_wasm_edit_save_chunk')
        const acceptChunk = requiredEditExport('slopifc_wasm_edit_save_accept')
        const releaseSave = requiredEditExport('slopifc_wasm_edit_save_release')
        const chunkSize = 1024 * 1024
        check(begin(handle, chunkSize, scratchPtr))
        const token = dataView().getUint32(scratchPtr, true)
        try {
          check(saveLength(handle, token, 0n, scratchPtr))
          const totalBig = dataView().getBigUint64(scratchPtr, true)
          if (totalBig > BigInt(Number.MAX_SAFE_INTEGER)) {
            throw new IfcAbiError('save length exceeds the safe integer range')
          }
          const total = Number(totalBig)
          const out = new Uint8Array(total)
          if (total === 0) {
            check(nextChunk(handle, token, scratchPtr))
            return out
          }
          let offset = 0
          while (offset < total) {
            check(nextChunk(handle, token, scratchPtr))
            const span = spanAt()
            if (span.len === 0) break
            if (span.len > total - offset) {
              throw new IfcAbiError(`pull save chunk exceeded remaining output (${span.len} > ${total - offset})`)
            }
            out.set(bytes(span.ptr, span.len, 'pull save chunk'), offset)
            offset += span.len
            check(acceptChunk(handle, token))
          }
          if (offset !== total) {
            throw new IfcAbiError(`pull save ended after ${offset} of ${total} bytes`)
          }
          return out
        } finally {
          releaseSave(handle, token)
        }
      })
    },
    /** A buffered save bound to a nonzero host issuer; its token answers only that issuer. */
    editSaveBufferedOwned(handle: number, owner: bigint): RawEditBufferedSave {
      return profileSync('save.buffered-and-copy', () => {
        profileSync('save.native', () => check(requiredEditExport('slopifc_wasm_edit_save_buffered_owned')(handle, BigInt.asUintN(64, owner), scratchPtr, scratchPtr + 8)))
        const span = spanAt()
        return { bytes: new Uint8Array(bytes(span.ptr, span.len, 'buffered save')), token: dataView().getUint32(scratchPtr + 8, true) }
      })
    },
    editMarkSavedOwned(handle: number, token: number, owner: bigint): void { check(requiredEditExport('slopifc_wasm_edit_mark_saved_owned')(handle, token, BigInt.asUintN(64, owner))) },
    editDiff(handle: number, baseline: IfcDiffBaseline) {
      if (baseline !== 'original' && baseline !== 'saved') throw new IfcInvalidArgumentError('diff baseline must be original or saved')
      check(requiredEditExport('slopifc_wasm_edit_diff')(handle, baseline === 'saved' ? 1 : 0, scratchPtr))
      const span = spanAt()
      return decodeEditDiff(new Uint8Array(bytes(span.ptr, span.len, 'record diff')), baseline)
    },
    editReferences(handle: number, id: number | bigint, kind: number): bigint[] {
      check(requiredEditExport('slopifc_wasm_edit_references')(handle, id === 0 || id === 0n ? 0n : editID(id), kind, scratchPtr))
      const span = spanAt(), copied = new Uint8Array(bytes(span.ptr, span.len, 'current references'))
      const view = new DataView(copied.buffer)
      return Array.from({ length: copied.length / 8 }, (_, i) => view.getBigUint64(i * 8, true))
    },
    editVisibleUserCount(handle: number, set: number | bigint, property: number | bigint): number {
      check(requiredEditExport('slopifc_wasm_edit_visible_users')(handle, editID(set), editID(property), scratchPtr))
      const span = spanAt()
      if (span.len % 8) throw new IfcAbiError('Invalid visible-user span')
      return span.len / 8
    },
    editVisibleUsers(handle: number, set: number | bigint, property: number | bigint): bigint[] {
      check(requiredEditExport('slopifc_wasm_edit_visible_users')(handle, editID(set), editID(property), scratchPtr))
      const span = spanAt(), copied = new Uint8Array(bytes(span.ptr, span.len, 'visible property users')), view = new DataView(copied.buffer)
      return Array.from({ length: copied.length / 8 }, (_, i) => view.getBigUint64(i * 8, true))
    },
    editMarkSaved(handle: number, token: number): void { check(requiredEditExport('slopifc_wasm_edit_mark_saved')(handle, token)) },
    editSaveBegin(handle: number, chunkSize: number): number {
      if (!Number.isInteger(chunkSize) || chunkSize < 1 || chunkSize > 0xffffffff) throw new IfcInvalidArgumentError('save chunk size must be a nonzero u32')
      check(requiredEditExport('slopifc_wasm_edit_save_begin')(handle, chunkSize, scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    editSaveChunk(handle: number, token: number): Uint8Array | undefined {
      check(requiredEditExport('slopifc_wasm_edit_save_chunk')(handle, token, scratchPtr))
      const span = spanAt()
      return span.len === 0 ? undefined : new Uint8Array(bytes(span.ptr, span.len, 'save chunk'))
    },
    editSaveAccept(handle: number, token: number): void { check(requiredEditExport('slopifc_wasm_edit_save_accept')(handle, token)) },
    editSaveCancel(handle: number, token: number): void { check(requiredEditExport('slopifc_wasm_edit_save_cancel')(handle, token)) },
    editSaveRelease(handle: number, token: number): void { check(requiredEditExport('slopifc_wasm_edit_save_release')(handle, token)) },
    /** Pull calls that name the pull's issuer (0 for an unowned pull): the
     * core refuses another issuer's token even where its number matches. */
    editSaveChunkOwned(handle: number, token: number, owner: bigint): Uint8Array | undefined {
      check(requiredEditExport('slopifc_wasm_edit_save_chunk_owned')(handle, token, BigInt.asUintN(64, owner), scratchPtr))
      const span = spanAt()
      return span.len === 0 ? undefined : new Uint8Array(bytes(span.ptr, span.len, 'save chunk'))
    },
    editSaveAcceptOwned(handle: number, token: number, owner: bigint): void { check(requiredEditExport('slopifc_wasm_edit_save_accept_owned')(handle, token, BigInt.asUintN(64, owner))) },
    editSaveCancelOwned(handle: number, token: number, owner: bigint): void { check(requiredEditExport('slopifc_wasm_edit_save_cancel_owned')(handle, token, BigInt.asUintN(64, owner))) },
    /** Release an owned pull by its issuer; never a buffered save token. */
    editSaveReleaseOwned(handle: number, token: number, owner: bigint): void { check(requiredEditExport('slopifc_wasm_edit_save_release_owned')(handle, token, BigInt.asUintN(64, owner))) },
    /** Total bytes a pull save delivers, fixed when it began; `owner` is its issuer. */
    editSaveLength(handle: number, token: number, owner: bigint): number {
      check(requiredEditExport('slopifc_wasm_edit_save_length')(handle, token, BigInt.asUintN(64, owner), scratchPtr))
      const length = dataView().getBigUint64(scratchPtr, true)
      if (length > BigInt(Number.MAX_SAFE_INTEGER)) throw new IfcAbiError('save length exceeds the safe integer range')
      return Number(length)
    },
    /** A pull save's state code, read without changing it; 7 when `owner`
     * is not the issuer the pull began with (`edit_exports.zig`). */
    editSaveState(handle: number, token: number, owner: bigint): number {
      check(requiredEditExport('slopifc_wasm_edit_save_state')(handle, token, BigInt.asUintN(64, owner), scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    /** Begin a pull save bound to a nonzero host issuer. */
    editSaveBeginOwned(handle: number, chunkSize: number, owner: bigint): number {
      if (!Number.isInteger(chunkSize) || chunkSize < 1 || chunkSize > 0xffffffff) throw new IfcInvalidArgumentError('save chunk size must be a nonzero u32')
      check(requiredEditExport('slopifc_wasm_edit_save_begin_owned')(handle, chunkSize, BigInt.asUintN(64, owner), scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    transformPlan(handle: number, view: number, input: Uint8Array): { id: number; bytes: Uint8Array } {
      const call = requiredEditExport('slopifc_wasm_edit_transform_plan')
      return withEditBytes(input, (ptr, len) => {
        check(call(handle, view, viewNonce(), ptr, len, scratchPtr))
        const span = spanAt()
        return { id: dataView().getUint32(scratchPtr + 8, true), bytes: new Uint8Array(bytes(span.ptr, span.len, 'transform plan')) }
      })
    },
    transformControl(handle: number, id: number, op: number, view: number, size: number): Uint8Array {
      check(requiredEditExport('slopifc_wasm_edit_transform_control')(handle, id, op, view, size, scratchPtr))
      const span = spanAt()
      return span.len === 0 ? new Uint8Array(0) : new Uint8Array(bytes(span.ptr, span.len, 'transform output'))
    },
    transformRelay(handle: number, id: number, op: number, view: number, input: Uint8Array): { id: number; bytes: Uint8Array } {
      // Older ABI-v10 modules delivered single-input plans in one call.
      if (op === 8 && exports.slopifc_wasm_edit_transform_relay === undefined) return this.transformPlan(handle, view, input)
      const call = requiredEditExport('slopifc_wasm_edit_transform_relay')
      const transfer = (ptr: number, len: number) => {
        check(call(handle, id, op, view, viewNonce(), ptr, len, scratchPtr))
        const span = spanAt()
        return {
          id: dataView().getUint32(scratchPtr + 8, true),
          bytes: span.len === 0 ? new Uint8Array(0) : new Uint8Array(bytes(span.ptr, span.len, 'transform relay')),
        }
      }
      return input.length === 0 ? transfer(0, 0) : withEditBytes(input, transfer)
    },
    /** M6 A1a pinned views. Wire layouts: `src/slopifc/edit/read_view.zig`. */
    viewSupported(): boolean { return typeof exports.slopifc_wasm_edit_view_read === 'function' },
    /** `nonce` (nonzero, default 64 random bits) seeds the model's owner
     * identity on its first acquisition, so cursors and stamps from another
     * instance are WrongOwner. Never reuse a nonce across instances: their
     * first models would get the same identity and accept each other's
     * cursors. */
    viewAcquire(handle: number, expected?: { owner: bigint; revision: bigint; storage: bigint }, nonce: bigint = viewNonce()): number {
      const call = requiredEditExport('slopifc_wasm_edit_view_acquire')
      check(call(handle, expected === undefined ? 0 : 1, expected?.owner ?? 0n, expected?.revision ?? 0n, expected?.storage ?? 0n, BigInt.asUintN(64, nonce), scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    viewRetain(handle: number, view: number): number {
      check(requiredEditExport('slopifc_wasm_edit_view_retain')(handle, view, scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    viewRelease(handle: number, view: number): void { check(requiredEditExport('slopifc_wasm_edit_view_release')(handle, view)) },
    /** The 104-byte `read_view.Info`, copied. */
    viewInfo(handle: number, view: number): Uint8Array {
      check(requiredEditExport('slopifc_wasm_edit_view_info')(handle, view, scratchPtr))
      return new Uint8Array(bytes(scratchPtr, 104, 'view info'))
    },
    /** One page, copied out of the borrowed buffer. `request` is the 56-byte
     * request; `cursor` the 128-byte cursor from the previous page. */
    viewRead(handle: number, view: number, request: Uint8Array, cursor?: Uint8Array): Uint8Array {
      if (request.length !== 56 || (cursor !== undefined && cursor.length !== 128)) throw new IfcInvalidArgumentError('invalid view request or cursor')
      const call = requiredEditExport('slopifc_wasm_edit_view_read')
      bytes(scratchPtr + 256, 56, 'view request').set(request)
      if (cursor !== undefined) bytes(scratchPtr + 512, 128, 'view cursor').set(cursor)
      check(call(handle, view, scratchPtr + 256, cursor === undefined ? 0 : scratchPtr + 512, scratchPtr))
      const span = spanAt()
      return new Uint8Array(bytes(span.ptr, span.len, 'view page'))
    },
    /** The 64-byte view statistics block, copied. */
    viewStats(handle: number): Uint8Array {
      check(requiredEditExport('slopifc_wasm_edit_view_stats')(handle, scratchPtr))
      return new Uint8Array(bytes(scratchPtr, 64, 'view stats'))
    },
    pointsSupported(): boolean { return typeof exports.slopifc_wasm_edit_view_acquire_point === 'function' },
    viewAcquirePoint(handle: number, kind: 'saved' | 'revision' | 'named', stamp?: IfcViewStamp, name?: string): number {
      const call = requiredEditExport('slopifc_wasm_edit_view_acquire_point')
      const flags = { saved: 4, revision: 8, named: 16 }[kind] | (stamp === undefined ? 0 : 1)
      const acquire = (ptr: number, len: number) => {
        check(call(handle, flags, stamp?.owner ?? 0n, stamp?.revision ?? 0n, stamp?.storage ?? 0n, viewNonce(), ptr, len, scratchPtr))
        return dataView().getUint32(scratchPtr, true)
      }
      return name === undefined ? acquire(0, 0) : withEditBytes(encodePointName(name), acquire)
    },
    pointRetain(handle: number, name?: string, expectedRevision?: bigint): IfcViewStamp {
      const call = requiredEditExport('slopifc_wasm_edit_point_retain')
      const retain = (ptr: number, len: number) => {
        check(call(handle, viewNonce(), ptr, len, expectedRevision === undefined ? 0 : 1, expectedRevision ?? 0n, scratchPtr))
        const view = dataView()
        return { owner: view.getBigUint64(scratchPtr, true), revision: view.getBigUint64(scratchPtr + 8, true), storage: view.getBigUint64(scratchPtr + 16, true) }
      }
      return name === undefined ? retain(0, 0) : withEditBytes(encodePointName(name), retain)
    },
    pointRelease(handle: number, point: string | IfcViewStamp): void {
      const call = requiredEditExport('slopifc_wasm_edit_point_release')
      if (typeof point === 'string') {
        withEditBytes(encodePointName(point), (ptr, len) => check(call(handle, viewNonce(), ptr, len, 0n, 0n, 0n)))
      } else {
        check(call(handle, viewNonce(), 0, 0, point.owner, point.revision, point.storage))
      }
    },
    pointList(handle: number): string {
      check(requiredEditExport('slopifc_wasm_edit_point_list')(handle, viewNonce(), scratchPtr))
      const span = spanAt()
      return utf8FatalDecoder.decode(bytes(span.ptr, span.len, 'point list'))
    },
    /** M6 A1b live validation over views (`src/slopifc/wasm/validate_exports.zig`). */
    idsEvaluate(handle: number, view: number, input: import('../ids/ids-runner.js').IdsCall, poll: () => boolean): string {
      if (requiredEditExport('slopifc_wasm_edit_ids_abi_version')() !== 1) throw new IfcAbiError('unsupported IDS ABI')
      const evaluate = requiredEditExport('slopifc_wasm_edit_ids_evaluate_view')
      return withEditBytes(input.program, (ptr, len) => {
        const status = conversionBridge.polling(poll, () =>
          evaluate(handle, view, ptr, len, input.maxFailures, input.workBudget, input.memoryLimit, scratchPtr))
        if (status !== 0) {
          check(requiredEditExport('slopifc_wasm_edit_ids_last_error')(scratchPtr))
          const span = spanAt()
          throw new IfcInvalidArgumentError(utf8FatalDecoder.decode(bytes(span.ptr, span.len, 'IDS error')))
        }
        const span = spanAt()
        return utf8FatalDecoder.decode(bytes(span.ptr, span.len, 'IDS report'))
      })
    },
    validationSupported(): boolean { return typeof exports.slopifc_wasm_edit_view_preflight === 'function' },
    /** Pin the opened revision (the base as opened, before any commit). */
    viewAcquireOpened(handle: number, nonce: bigint = viewNonce()): number {
      check(requiredEditExport('slopifc_wasm_edit_view_acquire')(handle, 2, 0n, 0n, 0n, BigInt.asUintN(64, nonce), scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    /** The JSON report of `view` (0: the current revision), decoded out of the
     * borrowed buffer. `request` is the 72-byte validate request. */
    viewValidate(handle: number, view: number, request: Uint8Array, nonce: bigint = viewNonce()): string {
      if (request.length !== 72) throw new IfcInvalidArgumentError('invalid validate request')
      const call = requiredEditExport('slopifc_wasm_edit_view_validate')
      bytes(scratchPtr + 256, 72, 'validate request').set(request)
      check(call(handle, view, scratchPtr + 256, BigInt.asUintN(64, nonce), scratchPtr))
      const span = spanAt()
      return utf8FatalDecoder.decode(bytes(span.ptr, span.len, 'validation report'))
    },
    /** Preflight JSON of `candidate` (0: current) against `baseline` (0: opened). */
    viewPreflight(handle: number, baseline: number, candidate: number, request: Uint8Array, nonce: bigint = viewNonce()): { json: string; cached: boolean } {
      if (request.length !== 72) throw new IfcInvalidArgumentError('invalid validate request')
      const call = requiredEditExport('slopifc_wasm_edit_view_preflight')
      bytes(scratchPtr + 256, 72, 'validate request').set(request)
      check(call(handle, baseline, candidate, scratchPtr + 256, BigInt.asUintN(64, nonce), scratchPtr, scratchPtr + 16))
      const span = spanAt()
      const cached = (dataView().getUint32(scratchPtr + 16, true) & 1) !== 0
      return { json: utf8FatalDecoder.decode(bytes(span.ptr, span.len, 'preflight report')), cached }
    },
    /**
     * M7 C1b Compare (`src/slopifc/wasm/compare_exports.zig`). The Compare
     * object keeps its own error buffer, so its failures are read through
     * `slopifc_wasm_edit_compare_last_error`. Layouts: `RequestV1` 144 bytes,
     * `PageRequestV1` 56, `StoreInfoV1` 120, `JobInfoV1` 72, `StatsV1` 80.
     */
    compareSupported(): boolean { return typeof exports.slopifc_wasm_edit_compare_run === 'function' },
    compareSourceAlloc(byteLength: number): number {
      if (!Number.isInteger(byteLength) || byteLength < 1 || byteLength > 0xffffffff) throw new IfcInvalidArgumentError('compare source must be 1 byte to 4 GiB')
      checkCompare(requiredExport('slopifc_wasm_edit_compare_source_alloc')(byteLength, scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    compareSourceFree(ptr: number, byteLength: number): void {
      checkCompare(requiredExport('slopifc_wasm_edit_compare_source_free')(ptr, byteLength))
    },
    /** Write `chunk` at `offset` of the allocated source span. */
    compareSourceWrite(ptr: number, offset: number, chunk: Uint8Array): void {
      bytes(ptr + offset, chunk.byteLength, 'compare source chunk').set(chunk)
    },
    /** The 120-byte store info, copied. */
    compareStoreOpen(ptr: number, byteLength: number, limitBytes: bigint, nonce: bigint = viewNonce()): Uint8Array {
      checkCompare(requiredExport('slopifc_wasm_edit_compare_store_open')(ptr, byteLength, BigInt.asUintN(64, nonce), BigInt.asUintN(64, limitBytes), scratchPtr))
      return new Uint8Array(bytes(scratchPtr, 120, 'compare store info'))
    },
    compareStoreClose(store: number): void { checkCompare(requiredExport('slopifc_wasm_edit_compare_store_close')(store)) },
    /** The 120-byte store info of an open store, copied. */
    compareStoreInfo(store: number): Uint8Array {
      checkCompare(requiredExport('slopifc_wasm_edit_compare_store_info')(store, scratchPtr))
      return new Uint8Array(bytes(scratchPtr, 120, 'compare store info'))
    },
    /**
     * Run one comparison. `request` is the 144-byte `RequestV1` without its
     * endpoint name spans; `names` (each ≤ 120 UTF-8 bytes) are staged in
     * the scratch block. `poll` answers the engine's cancellation polls.
     */
    compareRun(handle: number, request: Uint8Array, names: readonly [string, string], poll?: () => boolean): number {
      if (request.length !== 144) throw new IfcInvalidArgumentError('invalid compare request')
      const call = requiredExport('slopifc_wasm_edit_compare_run')
      const staged = bytes(scratchPtr + 256, 144, 'compare request')
      staged.set(request)
      const view = dataView()
      names.forEach((name, index) => {
        const encoded = utf8Encoder.encode(name)
        if (encoded.length > 120) throw new IfcInvalidArgumentError('compare endpoint names are at most 120 UTF-8 bytes')
        const at = scratchPtr + 640 + index * 128
        bytes(at, encoded.length, 'compare endpoint name').set(encoded)
        // EndpointV1.name at offset 8 of each endpoint (from at 112, to at 128).
        view.setUint32(scratchPtr + 256 + 112 + index * 16 + 8, encoded.length === 0 ? 0 : at, true)
        view.setUint32(scratchPtr + 256 + 112 + index * 16 + 12, encoded.length, true)
      })
      const run = () => checkCompare(call(handle, scratchPtr + 256, scratchPtr))
      if (poll === undefined) run()
      else conversionBridge.polling(poll, run)
      return dataView().getUint32(scratchPtr, true)
    },
    /** The 72-byte job info, copied. */
    compareJobInfo(job: number): Uint8Array {
      checkCompare(requiredExport('slopifc_wasm_edit_compare_job_info')(job, scratchPtr))
      return new Uint8Array(bytes(scratchPtr, 72, 'compare job info'))
    },
    compareSummary(job: number, contentOnly: boolean): string {
      checkCompare(requiredExport('slopifc_wasm_edit_compare_summary')(job, contentOnly ? 1 : 0, scratchPtr))
      const span = spanAt()
      return utf8FatalDecoder.decode(bytes(span.ptr, span.len, 'compare summary'))
    },
    /** One page JSON. `request` is the 56-byte `PageRequestV1`. */
    comparePage(job: number, request: Uint8Array, cursor?: string): string {
      if (request.length !== 56) throw new IfcInvalidArgumentError('invalid compare page request')
      const encoded = cursor === undefined ? undefined : utf8Encoder.encode(cursor)
      if (encoded !== undefined && encoded.length > 256) throw new IfcInvalidArgumentError('invalid compare cursor')
      bytes(scratchPtr + 256, 56, 'compare page request').set(request)
      if (encoded !== undefined) bytes(scratchPtr + 512, encoded.length, 'compare cursor').set(encoded)
      checkCompare(requiredExport('slopifc_wasm_edit_compare_page')(job, scratchPtr + 256, encoded === undefined ? 0 : scratchPtr + 512, encoded?.length ?? 0, scratchPtr))
      const span = spanAt()
      return utf8FatalDecoder.decode(bytes(span.ptr, span.len, 'compare page'))
    },
    /** Up to `length` (≤ 64 KiB) raw STEP bytes of one attribute, copied. */
    compareValue(job: number, side: 0 | 1, id: bigint, attribute: number, offset: bigint, length: number): Uint8Array {
      checkCompare(requiredExport('slopifc_wasm_edit_compare_value')(job, side, BigInt.asUintN(64, id), attribute, BigInt.asUintN(64, offset), length, scratchPtr))
      const span = spanAt()
      return new Uint8Array(bytes(span.ptr, span.len, 'compare value'))
    },
    compareRelease(job: number): void { checkCompare(requiredExport('slopifc_wasm_edit_compare_release')(job)) },
    compareReset(): void { if (typeof exports.slopifc_wasm_edit_compare_reset === 'function') checkCompare(exports.slopifc_wasm_edit_compare_reset()) },
    /** The 88-byte Compare statistics block, copied. */
    compareStats(): Uint8Array {
      checkCompare(requiredExport('slopifc_wasm_edit_compare_stats')(scratchPtr))
      return new Uint8Array(bytes(scratchPtr, 88, 'compare stats'))
    },
    /** Committed linear memory of this instance, in bytes. */
    memoryBytes(): number { return memory.buffer.byteLength },
    /** The trap that poisoned this instance, if any. */
    get fault(): IfcAbiError | undefined {
      return guard.state.fault
    },
    /**
     * Run `listener` once, synchronously, when the instance first traps.
     * The fault is passed in so listeners need not capture this API object:
     * a captured API keeps the instance and its whole memory alive.
     */
    onFault(listener: (fault: IfcAbiError) => void) {
      if (guard.state.fault !== undefined) listener(guard.state.fault)
      else guard.state.listeners.add(listener)
    },
    open(source: Uint8Array) {
      if (source.byteLength === 0) {
        throw new IfcInvalidArgumentError('the IFC source is empty')
      }
      if (source.byteLength > 0xffffffff) {
        throw new IfcInvalidArgumentError(
          'the IFC source exceeds the wasm32 4 GiB address space',
        )
      }
      const ptr = api.allocSource(source.byteLength)
      try {
        bytes(ptr, source.byteLength, 'IFC source allocation').set(source)
      } catch (error) {
        try { check(exports.slopifc_wasm_free(ptr, source.byteLength)) } catch { /* Preserve the copy error. */ }
        throw error
      }
      return api.openAllocated(ptr, source.byteLength)
    },
    createModel(schema: number, timestamp: string) {
      const create = requiredExport('slopifc_wasm_edit_create_model')
      if (timestamp.length > 256) throw new IfcInvalidArgumentError('edit: StringTooLong')
      validateEditString(timestamp)
      const { ptr, len } = writeInput(timestamp, 4)
      check(create(schema, ptr, len, scratchPtr))
      resetGuidIndex()
      const handle = dataView().getUint32(scratchPtr, true)
      if (handle === 0) throw new IfcAbiError('WASM model creation succeeded with a null handle')
      return { handle, info: api.modelInfo(handle) }
    },
    /** The model's schema table; undefined when the file declares an unknown schema. */
    editSchema(handle: number): EditSchema | undefined {
      check(requiredExport('slopifc_wasm_edit_schema')(handle, scratchPtr))
      const view = dataView(), ptr = view.getUint32(scratchPtr, true), len = view.getUint32(scratchPtr + 4, true)
      if (len === 0) return undefined
      let table!: EditSchema
      withCleanup(() => { table = JSON.parse(utf8Decoder.decode(bytes(ptr, len, 'schema'))) as EditSchema },
        () => check(requiredExport('slopifc_wasm_report_free')(ptr, len)))
      return table
    },
    allocSource(byteLength: number) {
      if (byteLength === 0) {
        throw new IfcInvalidArgumentError('the IFC source is empty')
      }
      if (byteLength > 0xffffffff) {
        throw new IfcInvalidArgumentError(
          'the IFC source exceeds the wasm32 4 GiB address space',
        )
      }
      check(exports.slopifc_wasm_alloc(byteLength, scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    openAllocated(ptr: number, byteLength: number) {
      resetGuidIndex()
      check(exports.slopifc_wasm_open(ptr, byteLength, scratchPtr))
      const handle = dataView().getUint32(scratchPtr, true)
      if (handle === 0) {
        throw new IfcAbiError('WASM open succeeded with a null model handle')
      }
      return { handle, info: api.modelInfo(handle) }
    },
    modelInfo(handle: number) {
      check(exports.slopifc_wasm_model_info(handle, scratchPtr))
      const view = dataView()
      const version = view.getUint32(scratchPtr, true)
      const size = view.getUint32(scratchPtr + 4, true)
      if (version !== SLOPIFC_WASM_ABI_VERSION || size !== MODEL_INFO_SIZE) {
        throw new IfcAbiError(
          `invalid model info descriptor (version ${version}, size ${size})`,
        )
      }
      const state = view.getUint32(scratchPtr + 8, true)
      const slotHighWater = view.getUint32(scratchPtr + 28, true)
      if ((state > 2 && state !== 4) || view.getUint32(scratchPtr + 12, true) > slotHighWater) {
        throw new IfcAbiError('invalid model info state or slot high-water')
      }
      const schemaPtr = view.getUint32(scratchPtr + 20, true)
      const schemaLen = view.getUint32(scratchPtr + 24, true)
      return {
        state,
        entityCount: view.getUint32(scratchPtr + 12, true),
        slotHighWater,
        sourceByteLength: view.getUint32(scratchPtr + 16, true),
        schema: utf8Decoder.decode(bytes(schemaPtr, schemaLen, 'model schema')),
      }
    },
    memoryStats(handle: number) {
      check(exports.slopifc_wasm_memory_stats(handle, scratchPtr))
      const view = dataView()
      const version = view.getUint32(scratchPtr, true)
      const size = view.getUint32(scratchPtr + 4, true)
      if (version !== SLOPIFC_WASM_ABI_VERSION || size !== MEMORY_STATS_SIZE) {
        throw new IfcAbiError(
          `invalid memory stats descriptor (version ${version}, size ${size})`,
        )
      }
      return {
        wasmPagesCurrent: view.getUint32(scratchPtr + 8, true),
        wasmPagesHighWater: view.getUint32(scratchPtr + 12, true),
        sourceBytes: view.getUint32(scratchPtr + 16, true),
        ownedSourceBytes: view.getUint32(scratchPtr + 20, true),
        recordIndexBytes: view.getUint32(scratchPtr + 24, true),
        expressIdWidth: view.getUint32(scratchPtr + 28, true),
        entityCount: view.getUint32(scratchPtr + 32, true),
        prepareScratchHighWaterBytes: view.getUint32(scratchPtr + 36, true),
        sharedCacheRetainedBytes: view.getUint32(scratchPtr + 40, true),
        sharedCacheHits: view.getUint32(scratchPtr + 44, true),
        sharedCacheMisses: view.getUint32(scratchPtr + 48, true),
        sharedCacheEvictions: view.getUint32(scratchPtr + 52, true),
        renderDataBytes: view.getUint32(scratchPtr + 56, true),
        renderCapacityBytes: view.getUint32(scratchPtr + 60, true),
        semanticIndexRetainedBytes: view.getUint32(scratchPtr + 64, true),
        semanticEdgeCount: view.getUint32(scratchPtr + 68, true),
      }
    },
    getGeoreferencing(handle: number) {
      const georeferencing = exports.slopifc_wasm_georeferencing
      if (georeferencing === undefined) throw new IfcAbiError('WASM module does not support georeferencing reports')
      const captured = conversionBridge.capture(() => check(georeferencing(handle)))
      const decoder = new TextDecoder('utf-8', { fatal: true })
      let json = ''
      for (const chunk of captured.mainChunks) json += decoder.decode(chunk, { stream: true })
      return JSON.parse(json + decoder.decode()) as import('../core/georeferencing.types.js').IfcGeoreferencing
    },
    validate(handle: number, maxDiagnostics: number, workBudget: bigint | undefined) {
      const validate = exports.slopifc_wasm_validate
      if (validate === undefined) throw new IfcAbiError('WASM module does not support validation reports')
      const captured = conversionBridge.capture(() => {
        check(validate(handle, maxDiagnostics, workBudget ?? 0n, workBudget === undefined ? 0 : 1))
      })
      const decoder = new TextDecoder('utf-8', { fatal: true })
      let json = ''
      for (const chunk of captured.mainChunks) json += decoder.decode(chunk, { stream: true })
      return JSON.parse(json + decoder.decode()) as import('../core/validation.types.js').IfcValidationReport
    },
    querySemantics(handle: number, ids: readonly bigint[], includeType: boolean) {
      const call = exports.slopifc_wasm_query_semantics
      if (call === undefined) throw new IfcAbiError('WASM module does not support semantic queries')
      return withIDs(ids.length, (ptr) => {
        if (ids.length !== 0) new BigUint64Array(memory.buffer, ptr, ids.length).set(ids)
        const captured = conversionBridge.capture(() => {
          check(call(handle, ptr, ids.length, includeType ? 1 : 0))
        })
        const decoder = new TextDecoder('utf-8', { fatal: true })
        let json = ''
        for (const chunk of captured.mainChunks) json += decoder.decode(chunk, { stream: true })
        return JSON.parse(json + decoder.decode()) as import('../core/semantic.types.js').IfcSemanticBatch
      })
    },
    queryAnalytic(handle: number, ids: readonly bigint[], kinds: number) {
      const call = exports.slopifc_wasm_query_analytic
      if (call === undefined) throw new IfcAbiError('WASM module does not support analytic queries')
      return withIDs(ids.length, (ptr) => {
        if (ids.length !== 0) new BigUint64Array(memory.buffer, ptr, ids.length).set(ids)
        const captured = conversionBridge.capture(() => {
          check(call(handle, ptr, ids.length, kinds))
        })
        const decoder = new TextDecoder('utf-8', { fatal: true })
        let json = ''
        for (const chunk of captured.mainChunks) json += decoder.decode(chunk, { stream: true })
        return JSON.parse(json + decoder.decode()) as import('../core/analytic.types.js').IfcAnalyticBatch
      })
    },
    convert(handle: number, options: ResolvedConvertOptions, sourceName: string, ids?: readonly bigint[]) {
      const names = writeConversionInputs(sourceName, options.sidecarName)
      const parts: [Blob[], Blob[]] = [[], []]
      let flags = options.formatFlags
      if (options.scopes.includes('building')) flags |= CONVERT_FLAG_SCOPE_BUILDING
      if (options.scopes.includes('analytical')) {
        flags |= CONVERT_FLAG_SCOPE_ANALYTICAL
      }
      if (options.scopes.includes('void')) flags |= CONVERT_FLAG_SCOPE_VOID
      if (options.subtractOpenings) flags |= CONVERT_FLAG_SUBTRACT_OPENINGS

      const captured = conversionBridge.capture(() => {
        const args = [
            handle,
            CONVERSION_FORMATS[options.format],
            flags,
            names.sourceNamePtr,
            names.sourceNameLen,
            names.sidecarNamePtr,
            names.sidecarNameLen,
            scratchPtr,
        ] as const
        let report: import('../core/geometry-report.js').GeometryReport | undefined
        if (options.diagnostics !== 'off') {
          const call = requiredExport('slopifc_wasm_convert_reported')
          // Require the matching release path before allocating a report.
          const releaseReport = requiredExport('slopifc_wasm_report_free')
          withIDs(ids?.length ?? 0, (allocatedPtr) => {
            const ptr = ids === undefined ? 0 : ids.length === 0 ? scratchPtr + 80 : allocatedPtr
            if (ids !== undefined && ids.length !== 0) new BigUint64Array(memory.buffer, ptr, ids.length).set(ids)
            const status = call(...args, ptr, ids?.length ?? 0,
              options.diagnostics === 'strict' ? 2 : 1, options.diagnosticCapacity, scratchPtr + 64)
            const view = dataView()
            const reportPtr = view.getUint32(scratchPtr + 64, true)
            const reportLen = view.getUint32(scratchPtr + 68, true)
            withCleanup(() => {
              // Capture the primary error before cleanup exports can overwrite it.
              let failure: unknown
              try { check(status) } catch (error) { failure = error }
              try {
                if (reportLen !== 0) report = JSON.parse(utf8Decoder.decode(bytes(reportPtr, reportLen, 'conversion report')))
              } catch (error) {
                throw failure ?? error
              }
              if (failure !== undefined) {
                if (failure instanceof IfcError && report !== undefined) failure.report = report
                throw failure
              }
            }, () => {
              if (reportPtr !== 0) check(releaseReport(reportPtr, reportLen))
            })
          })
        } else if (ids === undefined) check(exports.slopifc_wasm_convert(...args))
        else {
          const call = requiredExport('slopifc_wasm_convert_selected')
          withIDs(ids.length, (ptr) => {
            if (ids.length !== 0) new BigUint64Array(memory.buffer, ptr, ids.length).set(ids)
            check(call(...args, ptr, ids.length))
          })
        }
        const view = dataView()
        const version = view.getUint32(scratchPtr, true)
        const size = view.getUint32(scratchPtr + 4, true)
        if (
          version !== SLOPIFC_WASM_ABI_VERSION ||
          size !== CONVERSION_INFO_SIZE ||
          view.getUint32(scratchPtr + 44, true) !== 0
        ) {
          throw new IfcAbiError(
            `invalid conversion descriptor (version ${version}, size ${size})`,
          )
        }
        const stepMode = view.getUint32(scratchPtr + 12, true)
        if (stepMode > 2) {
          throw new IfcAbiError(`invalid conversion STEP mode ${stepMode}`)
        }
        return {
          mainByteLength: u64Parts(16, 20),
          sidecarByteLength: u64Parts(24, 28),
          attempted: view.getUint32(scratchPtr + 32, true),
          exported: view.getUint32(scratchPtr + 36, true),
          skipped: view.getUint32(scratchPtr + 40, true),
          stepMode: stepMode as 0 | 1 | 2,
          report,
        }
      }, parts)
      const mainChunksLength = parts[0].reduce((total, part) => total + part.size, 0)
      const sidecarChunksLength = parts[1].reduce((total, part) => total + part.size, 0)
      if (
        mainChunksLength !== captured.value.mainByteLength ||
        sidecarChunksLength !== captured.value.sidecarByteLength
      ) {
        throw new IfcAbiError(
          'conversion byte counts do not match the chunks received from WASM',
        )
      }
      return {
        ...captured.value,
        mainChunks: parts[0],
        sidecarChunks: parts[1],
      }
    },
    projectMetadataType(handle: number, type: string) {
      const input = writeInput(type)
      check(
        exports.slopifc_wasm_metadata_project_type(
          handle,
          input.ptr,
          input.len,
        ),
      )
    },
    projectMetadataAttribute(handle: number, attribute: string) {
      const input = writeInput(attribute)
      check(
        exports.slopifc_wasm_metadata_project_attribute(
          handle,
          input.ptr,
          input.len,
        ),
      )
    },
    /** Probe the optional batch surface without changing legacy module loading. */
    supportsBatches() {
      const optional = exports as unknown as Record<string, unknown>
      return [
        'begin_batches', 'begin_batches_v1', 'next_batch',
        'close_batch_iterator', 'close_batch', 'batch_descriptor_version',
        'batch_descriptor_size', 'batch_descriptor', 'batch_chunk',
        'batch_memory_v1', 'cancel_batches', 'batch_report_copy',
        'batch_report_json', 'close_batch_report',
      ].every(name => typeof optional[`slopifc_wasm_${name}`] === 'function')
    },
    beginBatches(handle: number, flags: number, ids: readonly bigint[] | undefined, options: import('./raw-api.types.js').RawBatchOptions, selector?: ResolvedRepresentation) {
      if (!this.supportsBatches()) throw new IfcAbiError('WASM module does not support batches')
      checkGeometryFlags(flags)
      const values = batchValues(options)
      if (values.some(v => !Number.isInteger(v) || v < 0 || v > 0xffffffff) || options.targetBytes === 0 || options.targetBytes > options.outputLimitBytes || options.scratchLimitBytes === 0 || options.contextLimitBytes === 0 || options.cacheLimitBytes > options.contextLimitBytes || options.mode > 1) throw new IfcInvalidArgumentError('invalid batch options')
      let began = false
      try {
        withGeometryInputs(ids, selector, 160, false, (ptr, count) => {
          const view = dataView()
          ;[selector ? 2 : 1, ...values].forEach((v, i) => view.setUint32(scratchPtr + 128 + i * 4, v, true))
          check(requiredExport('slopifc_wasm_begin_batches_v1')(handle, flags, ptr, count, scratchPtr + 128))
          began = true
        })
      } catch (error) {
        if (began) {
          try { this.closeBatchIterator(handle) } catch { /* Preserve the cleanup failure. */ }
        }
        throw error
      }
    },
    nextBatch(handle: number): number {
      check(requiredExport('slopifc_wasm_next_batch')(handle, scratchPtr))
      return word(0)
    },
    batchDescriptor(handle: number): RawRenderDescriptor {
      if (scratchLen < RENDER_DESCRIPTOR_SIZE ||
        requiredExport('slopifc_wasm_batch_descriptor_version')() !== SLOPIFC_WASM_ABI_VERSION ||
        requiredExport('slopifc_wasm_batch_descriptor_size')() !== RENDER_DESCRIPTOR_SIZE) {
        throw new IfcAbiError('incompatible batch descriptor layout or scratch size')
      }
      check(requiredExport('slopifc_wasm_batch_descriptor')(handle, scratchPtr))
      return readRenderDescriptor(memory.buffer, scratchPtr)
    },
    batchChunk(handle: number, kind: 0 | 1, index: number): Span {
      checkBatchChunk(kind, index)
      check(requiredExport('slopifc_wasm_batch_chunk')(handle, kind, index, scratchPtr))
      return spanAt()
    },
    closeBatch(handle: number) { check(requiredExport('slopifc_wasm_close_batch')(handle)) },
    closeBatchIterator(handle: number) { check(requiredExport('slopifc_wasm_close_batch_iterator')(handle)) },
    cancelBatches(handle: number) { check(requiredExport('slopifc_wasm_cancel_batches')(handle)) },
    batchMemory(handle: number): import('./raw-api.types.js').RawBatchMemory {
      check(requiredExport('slopifc_wasm_batch_memory_v1')(handle, scratchPtr))
      return readBatchMemory()
    },
    batchReport(handle: number): unknown {
      check(requiredExport('slopifc_wasm_batch_report_copy')(handle, scratchPtr))
      const report = word(0)
      return withCleanup(() => {
        check(requiredExport('slopifc_wasm_batch_report_json')(report, scratchPtr))
        return JSON.parse(readStringSpan()) as unknown
      }, () => { check(requiredExport('slopifc_wasm_close_batch_report')(report)) })
    },
    /** Live geometry of edited revisions (M4-B): pinned selected/full preparation and batches. */
    liveGeometrySupported(): boolean {
      return hasLiveAbi() && this.supportsBatches()
    },
    /** `nonce` (nonzero, default 64 random bits) seeds the model's owner
     * identity on its first pin, as read views do; never reuse one across instances. */
    livePin(handle: number, nonce: bigint = viewNonce()): import('./raw-api.types.js').RawLivePin {
      check(requiredLiveExport('slopifc_wasm_edit_live_pin')(handle, BigInt.asUintN(64, nonce), scratchPtr))
      return { id: word(0), revision: big(8), storage: big(16), owner: big(24) }
    },
    /** Every pin call passes the `owner` the pin reported (`RawLivePin.owner`); another model's pin is refused. */
    livePinRelease(handle: number, pin: number, owner: bigint): void {
      check(requiredLiveExport('slopifc_wasm_edit_live_pin_release')(handle, pin, BigInt.asUintN(64, owner)))
    },
    /** One whole preparation as an owned batch handle; close it with closeBatch. */
    livePrepare(handle: number, pin: number, flags: number, ids: readonly bigint[] | undefined, limitBytes: bigint, owner: bigint | undefined, origin?: ArrayLike<number>, selector?: ResolvedRepresentation): number {
      checkGeometryFlags(flags)
      checkGeometryLimit(limitBytes)
      return withGeometryInputs(ids, selector, 168, true, (ptr, count) => {
        const view = dataView()
        view.setUint32(scratchPtr + 128, (origin ? 2 : 1) + (selector ? 2 : 0), true)
        view.setUint32(scratchPtr + 132, ids === undefined ? 0 : 1, true)
        view.setBigUint64(scratchPtr + 136, limitBytes, true)
        if (origin) for (let axis = 0; axis < 3; axis++) view.setFloat64(scratchPtr + 144 + axis * 8, origin[axis]!, true)
        if (owner === undefined) check(requiredLiveExport('slopifc_wasm_edit_live_prepare_view')(handle, pin, flags, ptr, count, scratchPtr + 128, scratchPtr))
        else check(requiredLiveExport('slopifc_wasm_edit_live_prepare')(handle, pin, BigInt.asUintN(64, owner), flags, ptr, count, scratchPtr + 128, scratchPtr))
        return word(0)
      })
    },
    /** `limitBytes` caps every byte the iteration holds requested at once; 0n is unbounded. */
    liveBeginBatches(handle: number, pin: number, flags: number, ids: readonly bigint[] | undefined, options: import('./raw-api.types.js').RawBatchOptions, limitBytes: bigint, owner: bigint, selector?: ResolvedRepresentation): void {
      checkGeometryFlags(flags)
      checkGeometryLimit(limitBytes)
      const values = batchValues(options)
      if (values.some(v => !Number.isInteger(v) || v < 0 || v > 0xffffffff)) throw new IfcInvalidArgumentError('invalid live batch options')
      withGeometryInputs(ids, selector, 168, true, (ptr, count) => {
        const view = dataView()
        ;[selector ? 2 : 1, ids === undefined ? 0 : 1, ...values].forEach((v, i) => view.setUint32(scratchPtr + 128 + i * 4, v, true))
        view.setBigUint64(scratchPtr + 160, limitBytes, true)
        check(requiredLiveExport('slopifc_wasm_edit_live_begin_batches')(handle, pin, BigInt.asUintN(64, owner), flags, ptr, count, scratchPtr + 128))
      })
    },
    liveNextBatch(handle: number): number {
      check(requiredLiveExport('slopifc_wasm_edit_live_next_batch')(handle, scratchPtr))
      return word(0)
    },
    liveCloseBatches(handle: number): void { check(requiredLiveExport('slopifc_wasm_edit_live_close_batches')(handle)) },
    liveBatchMemory(handle: number): import('./raw-api.types.js').RawBatchMemory {
      check(requiredLiveExport('slopifc_wasm_edit_live_batch_memory')(handle, scratchPtr))
      return readBatchMemory()
    },
    /** The active live iterator's own statistics; later operations never change them. */
    liveBatchStats(handle: number): import('./raw-api.types.js').RawLiveStats {
      check(requiredLiveExport('slopifc_wasm_edit_live_batch_stats')(handle, scratchPtr))
      return readLiveStats()
    },
    liveStats(handle: number): import('./raw-api.types.js').RawLiveStats {
      check(requiredLiveExport('slopifc_wasm_edit_live_stats')(handle, scratchPtr))
      return readLiveStats()
    },
    liveAdmission(handle: number, pin: number, owner: bigint): import('./raw-api.types.js').RawLiveStats {
      check(requiredLiveExport('slopifc_wasm_edit_live_admission')(handle, pin, BigInt.asUintN(64, owner), scratchPtr))
      return readLiveStats()
    },
    liveReset(handle: number): void { check(requiredLiveExport('slopifc_wasm_edit_live_reset')(handle)) },
    /** Live batches have their own registry; layouts equal batchDescriptor/batchChunk. */
    liveClashTranslations(handle: number, batch: number) {
      check(requiredLiveExport('slopifc_wasm_edit_clash_translations')(handle, batch, scratchPtr))
      const { ptr, len } = spanAt()
      return new Float64Array(memory.buffer, ptr, len).slice()
    },
    liveBatchDescriptor(batch: number): RawRenderDescriptor {
      if (scratchLen < RENDER_DESCRIPTOR_SIZE) throw new IfcAbiError('incompatible batch descriptor scratch size')
      check(requiredLiveExport('slopifc_wasm_edit_live_batch_descriptor')(batch, scratchPtr))
      return readRenderDescriptor(memory.buffer, scratchPtr)
    },
    liveBatchChunk(batch: number, kind: 0 | 1, index: number): Span {
      checkBatchChunk(kind, index)
      check(requiredLiveExport('slopifc_wasm_edit_live_batch_chunk')(batch, kind, index, scratchPtr))
      return spanAt()
    },
    liveCloseBatch(batch: number): void { check(requiredLiveExport('slopifc_wasm_edit_live_close_batch')(batch)) },
    /** Begin the model's geometry stream of the pinned revision's full scene (live ABI 3). */
    liveBeginStream(handle: number, pin: number, flags: number, options: import('./raw-api.types.js').RawStreamOptions, owner: bigint): void {
      checkGeometryFlags(flags)
      const base = writeStreamOptions(options)
      check(requiredLiveExport('slopifc_wasm_edit_live_begin_stream')(handle, pin, BigInt.asUintN(64, owner), flags, base))
    },
    /** One pull: at most one window is prepared. */
    liveStreamNext(handle: number): import('./raw-api.types.js').RawStreamStep {
      check(requiredLiveExport('slopifc_wasm_edit_live_stream_next')(handle, scratchPtr, scratchPtr + 4))
      return readStreamStep()
    },
    liveStreamInfo(handle: number): import('./raw-api.types.js').RawLiveStreamInfo {
      check(requiredLiveExport('slopifc_wasm_edit_live_stream_info')(handle, scratchPtr))
      return readStreamInfo()
    },
    liveCloseStream(handle: number): void { check(requiredLiveExport('slopifc_wasm_edit_live_close_stream')(handle)) },
    /** M6 B1 product refresh of a displayed scene (`wasm/refresh_exports.zig`). */
    refreshSupported(): boolean {
      // Live first: refresh builds on live pins, and a live ABI mismatch is refused.
      if (!this.liveGeometrySupported()) return false
      const version = exports.slopifc_wasm_edit_refresh_version
      return typeof version === 'function' && version() === SLOPIFC_REFRESH_ABI_VERSION
    },
    refreshPrecision(vertices: Float32Array, indices: Uint32Array, stride: number, first: number, out: Float32Array, offset: number, sealed: boolean) {
      const measure = exports.slopifc_wasm_edit_refresh_precision
      if (!measure || !this.refreshSupported()) return
      // Borrow a snapshot in place. An owned edited batch can also be
      // prepared while sealed, when only the existing scratch is writable.
      const borrowed = vertices.buffer === memory.buffer
      const bytes = vertices.byteLength + indices.byteLength
      const allocate = !borrowed && bytes > scratchLen - 28
      if (allocate && sealed) return
      try {
        withIDs(allocate ? Math.ceil(bytes / 8) : 0, transfer => {
          const ptr = transfer || scratchPtr + 28
          const indexPtr = borrowed ? indices.byteOffset : ptr + vertices.byteLength
          if (!borrowed) {
            new Float32Array(memory.buffer, ptr, vertices.length).set(vertices)
            new Uint32Array(memory.buffer, indexPtr, indices.length).set(indices)
          }
          check(measure(borrowed ? vertices.byteOffset : ptr, vertices.length, stride, indexPtr, indices.length, first, scratchPtr))
          out.set(new Float32Array(memory.buffer, scratchPtr, 7), offset)
        })
      } catch (error) {
        // Failure to allocate optional scratch must not lose a valid table.
        if (!(error instanceof IfcOutOfMemoryError)) throw error
      }
    },
    /** `owner` is the pin's (`RawLivePin.owner`); another model's pin is refused. */
    refreshSceneOpen(handle: number, pin: number, owner: bigint, options: import('./raw-api.types.js').RawRefreshSceneOptions): import('./raw-api.types.js').RawRefreshSceneInfo {
      if (!Number.isInteger(options.flags) || options.flags < 0 || options.flags > 0xffffffff) throw new IfcInvalidArgumentError('refresh scene flags must be uint32')
      if (options.origin !== undefined && (options.origin.length !== 3 || options.origin.some(v => typeof v !== 'number' || !Number.isFinite(v)))) throw new IfcInvalidArgumentError('refresh scene origin must be three finite numbers')
      const base = scratchPtr + 512
      const view = dataView()
      view.setUint32(base, 3, true)
      view.setUint32(base + 4, options.flags >>> 0, true)
      view.setUint32(base + 8, options.origin === undefined ? 0 : options.originKind ?? 1, true)
      if (options.originKind === 4) {
        view.setUint32(base + 68, base + 72, true)
        for (let i = 0; i < 3; i++) view.setFloat64(base + 72 + i * 8, options.reference![i]!, true)
      }
      view.setUint32(base + 12, options.cache, true)
      for (let i = 0; i < 3; i++) view.setFloat64(base + 16 + i * 8, options.origin?.[i] ?? 0, true)
      view.setBigUint64(base + 40, BigInt.asUintN(64, options.products), true)
      view.setBigUint64(base + 48, BigInt.asUintN(64, options.limitBytes), true)
      view.setUint32(base + 56, options.bail, true)
      const instances = options.instances
      const count = instances?.products.length ?? 0
      if (instances && (instances.matrices.length !== 16 * count || instances.precision.length !== 7 * count)) {
        throw new IfcInvalidArgumentError('refresh requires a matrix and precision summary per instance')
      }
      // 8-byte product ID, 64-byte matrix and 28-byte local bounds and radius.
      return withIDs(Math.ceil(100 * count / 8), ptr => {
        if (instances) {
          new BigUint64Array(memory.buffer, ptr, count).set(instances.products)
          new Float32Array(memory.buffer, ptr + 8 * count, 16 * count).set(instances.matrices)
          new Float32Array(memory.buffer, ptr + 72 * count, 7 * count).set(instances.precision)
        }
        dataView().setUint32(base + 60, ptr, true)
        dataView().setUint32(base + 64, count, true)
        check(requiredLiveExport('slopifc_wasm_edit_refresh_scene_open')(handle, pin, BigInt.asUintN(64, owner), base, scratchPtr))
        return readRefreshScene()
      })
    },
    /** `owner` is the identity the scene reported (`RawRefreshSceneInfo.owner`); another model's is refused. */
    refreshSceneInfo(handle: number, scene: number, owner: bigint): import('./raw-api.types.js').RawRefreshSceneInfo {
      check(requiredLiveExport('slopifc_wasm_edit_refresh_scene_info')(handle, scene, BigInt.asUintN(64, owner), scratchPtr))
      return readRefreshScene()
    },
    refreshSceneClose(handle: number, scene: number, owner: bigint): void {
      check(requiredLiveExport('slopifc_wasm_edit_refresh_scene_close')(handle, scene, BigInt.asUintN(64, owner)))
    },
    /** Refresh `scene` (of `owner`) to the committed head; publish or discard the returned patch. */
    refresh(handle: number, scene: number, owner: bigint, options: import('./raw-api.types.js').RawRefreshOptions, nonce: bigint = viewNonce()): import('./raw-api.types.js').RawRefreshInfo {
      const base = scratchPtr + 512
      const view = dataView()
      view.setUint32(base, 1, true)
      view.setUint32(base + 4, options.buildIndex ? 1 : 0, true)
      view.setBigUint64(base + 8, BigInt.asUintN(64, options.maxVisits), true)
      view.setUint32(base + 16, options.maxProducts >>> 0, true)
      view.setUint32(base + 20, options.scenePercent >>> 0, true)
      view.setBigUint64(base + 24, BigInt.asUintN(64, options.limitBytes), true)
      check(requiredLiveExport('slopifc_wasm_edit_refresh')(handle, scene, BigInt.asUintN(64, owner), BigInt.asUintN(64, nonce), base, scratchPtr))
      if (word(0) !== 2 || word(4) !== 192) throw new IfcAbiError('incompatible refresh result layout')
      return {
        patch: word(8), reason: word(12), batch: word(16), metadataOnly: word(20) === 1,
        fromRevision: big(40), toRevision: big(56), reasonID: big(72),
        counts: {
          changedRows: size(80), geometryRows: size(88), metadataRows: size(96), overlayRows: size(104),
          visits: size(112), affected: size(120), maps: size(128), deleted: size(136), indexBuilt: word(24) === 1,
          indexBytes: size(160), peakBytes: size(144), retainedBytes: size(152), pagesBefore: word(168), pagesAfter: word(172),
        },
        batchReference: word(188) ? triple(word(188) - scratchPtr) : undefined,
        moveCount: word(176), moveRows: word(180), moveMatrices: word(184),
      }
    },
    /** Copied patch product IDs: 0 prepared, 1 removed, 2 companions, 3 deleted, 4 relabeled. */
    refreshIds(handle: number, patch: number, kind: 0 | 1 | 2 | 3 | 4, owner: bigint): bigint[] {
      check(requiredLiveExport('slopifc_wasm_edit_refresh_ids')(handle, patch, kind, BigInt.asUintN(64, owner), scratchPtr))
      const span = spanAt()
      if (span.len === 0) return []
      const view = dataView()
      return Array.from({ length: span.len }, (_, i) => view.getBigUint64(span.ptr + i * 8, true))
    },
    refreshPublish(handle: number, scene: number, patch: number, owner: bigint): void {
      check(requiredLiveExport('slopifc_wasm_edit_refresh_publish')(handle, scene, patch, BigInt.asUintN(64, owner)))
    },
    refreshDiscard(handle: number, patch: number, owner: bigint): void {
      check(requiredLiveExport('slopifc_wasm_edit_refresh_discard')(handle, patch, BigInt.asUintN(64, owner)))
    },
    /** A full patch of `scene` to the committed head, as a geometry stream in the scene's frame (refresh ABI 2). */
    refreshFullBegin(handle: number, scene: number, owner: bigint, options: import('./raw-api.types.js').RawStreamOptions, nonce: bigint = viewNonce()): number {
      const base = writeStreamOptions(options)
      check(requiredLiveExport('slopifc_wasm_edit_refresh_full_begin')(handle, scene, BigInt.asUintN(64, owner), BigInt.asUintN(64, nonce), base, scratchPtr))
      return word(0)
    },
    refreshFullNext(handle: number, patch: number, owner: bigint): import('./raw-api.types.js').RawStreamStep {
      check(requiredLiveExport('slopifc_wasm_edit_refresh_full_next')(handle, patch, BigInt.asUintN(64, owner), scratchPtr, scratchPtr + 4))
      return readStreamStep()
    },
    refreshFullInfo(handle: number, patch: number, owner: bigint): import('./raw-api.types.js').RawLiveStreamInfo {
      check(requiredLiveExport('slopifc_wasm_edit_refresh_full_info')(handle, patch, BigInt.asUintN(64, owner), scratchPtr))
      return readStreamInfo()
    },
    prepare(handle: number, flags: number) {
      check(exports.slopifc_wasm_prepare(handle, flags))
    },
    checkPrepare(handle: number) {
      const requireBase = exports.slopifc_wasm_edit_require_base
      if (requireBase !== undefined) check(requireBase(handle))
      else if (exports.slopifc_wasm_edit_diff !== undefined && api.editDiff(handle, 'original').records.length > 0) {
        // Older editing modules have no allocation-free preparation preflight.
        throw new IfcInvalidStateError('operation requires the immutable base; an edit overlay exists')
      }
    },
    configureGeometryDiagnostics(handle: number, mode: number, capacity: number) {
      check(requiredExport('slopifc_wasm_geometry_diagnostics')(handle, mode, capacity))
    },
    configureCurveQuality(handle: number, chordErrorMetres: number, maxAngleRadians: number, maxSegments: number) {
      check(requiredExport('slopifc_wasm_curve_quality')(handle, chordErrorMetres, maxAngleRadians, maxSegments))
    },
    supportsLiveCurveQuality(): boolean {
      return typeof exports.slopifc_wasm_edit_live_curve_quality === 'function'
    },
    configureLiveCurveQuality(
      handle: number,
      quality: { chordErrorMetres: number; maxAngleRadians: number; maxSegments: number } | null | 'inherit',
    ) {
      const call = exports.slopifc_wasm_edit_live_curve_quality
      if (typeof call !== 'function') {
        throw new IfcAbiError('WASM module does not support live curve quality configuration')
      }
      if (quality === 'inherit') {
        check(call(handle, 2, 0, 0, 0))
      } else if (quality === null) {
        check(call(handle, 0, 0, 0, 0))
      } else {
        check(call(handle, 1, quality.chordErrorMetres, quality.maxAngleRadians, quality.maxSegments))
      }
    },
    geometryReport(handle: number): import('../core/geometry-report.js').GeometryReport | undefined {
      check(requiredExport('slopifc_wasm_geometry_report')(handle, scratchPtr))
      const json = readStringSpan()
      return json.length === 0 ? undefined : JSON.parse(json)
    },
    prepareRepresentation(handle: number, flags: number, ids: readonly bigint[] | undefined, selector: ResolvedRepresentation) {
      const call = requiredExport('slopifc_wasm_prepare_representation')
      withGeometryInputs(ids, selector, 128, false, (ptr, count) => check(call(handle, flags, ptr, count, scratchPtr + 128)))
    },
    prepareSelected(handle: number, flags: number, ids: readonly bigint[]) {
      const call = requiredExport('slopifc_wasm_prepare_selected')
      if (ids.length === 0) {
        check(call(handle, flags, 0, 0))
        return
      }
      withIDs(ids.length, (ptr) => {
        new BigUint64Array(memory.buffer, ptr, ids.length).set(ids)
        check(call(handle, flags, ptr, ids.length))
      })
    },
    renderDescriptor(handle: number) {
      check(exports.slopifc_wasm_render_descriptor(handle, scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    metadataDescriptor(handle: number) {
      check(exports.slopifc_wasm_metadata_descriptor(handle, scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    semanticIndexDescriptor(handle: number) {
      check(exports.slopifc_wasm_semantic_index_descriptor(handle, scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    close(handle: number) {
      resetGuidIndex()
      check(exports.slopifc_wasm_close(handle))
    },
    sourceDigest(handle: number): string {
      const call = exports.slopifc_wasm_source_digest
      if (call === undefined) throw new IfcAbiError('WASM module does not support source digests')
      check(call(handle, scratchPtr))
      return Array.from(bytes(scratchPtr, 32, 'source digest'), n => n.toString(16).padStart(2, '0')).join('')
    },
    productAnchor(handle: number, expressID: bigint): readonly [number, number, number] | undefined {
      const call = exports.slopifc_wasm_product_anchor
      if (call === undefined) return undefined
      check(call(handle, expressID, scratchPtr))
      const view = dataView()
      if (view.getFloat64(scratchPtr, true) !== 1) return undefined
      return [8, 16, 24].map(offset => view.getFloat64(scratchPtr + offset, true)) as [number, number, number]
    },
    entityIndexForExpressID(handle: number, expressID: bigint) {
      check(
        exports.slopifc_wasm_entity_index_for_express_id(
          handle,
          expressID,
          scratchPtr,
        ),
      )
      return optionalIndex()
    },
    entityIndexForGuid(handle: number, guid: string) {
      // Preserve native query encoding and scratch-size validation, including
      // TextEncoder's replacement of isolated UTF-16 surrogates.
      const input = writeInput(guid)
      const query = guidDecoder.decode(bytes(input.ptr, input.len, 'guid input'))
      // Validate the live handle even on cache hits.
      const { slotHighWater } = api.modelInfo(handle)
      if (guid.length === 0) throw new IfcInvalidArgumentError('guid must not be empty')
      // One-off queries retain the native scan's latency and allocate no index.
      // Only callers making a second lookup pay the one-time host index cost.
      if (!guidLookupSeen) {
        guidLookupSeen = true
        return api.entityIndexForGlobalId(handle, guid)
      }
      // The native rule matches only 22-byte GlobalIds.
      if (input.len !== 22) return undefined
      if (guidIndex === undefined) {
        // A duplicated GlobalId maps to `ambiguousGuid`: the native export
        // decides it, by STEP output order, which in an edited model can
        // differ from slot order.
        const index = new Map<string, number>()
        const carriesGlobalId = new Map<number, boolean>()
        const pathPtr = scratchPtr + 128
        for (let row = 0; row < slotHighWater; row++) {
          const typeStatus = exports.slopifc_wasm_entity_type_id(handle, row, scratchPtr)
          if (typeStatus === -7) continue // Stable tombstoned/inactive slot.
          check(typeStatus)
          const typeID = dataView().getUint32(scratchPtr, true)
          let carries = carriesGlobalId.get(typeID)
          if (carries === undefined) {
            carries = api.attributeIndex(handle, typeID, 'GlobalId') === 0
            carriesGlobalId.set(typeID, carries)
          }
          if (!carries) continue
          dataView().setUint32(pathPtr, 0, true)
          const status = exports.slopifc_wasm_entity_value(handle, row, pathPtr, 1, scratchPtr)
          // The native lookup skips absent or malformed first values.
          if (status === -7) continue
          check(status)
          let value: ReturnType<typeof readValueDescriptor>
          try {
            value = readValueDescriptor(VALUE_KIND_BINARY, guidDecoder)
          } catch (error) {
            // TextEncoder produces valid UTF-8 queries. Invalid source bytes
            // can never match the native byte-for-byte scan; don't index U+FFFD.
            if (error instanceof TypeError) continue
            throw error
          }
          if (value.kind === VALUE_KIND_STRING) index.set(value.text, index.has(value.text) ? ambiguousGuid : row)
        }
        guidIndex = index
      }
      const row = guidIndex.get(query)
      return row === ambiguousGuid ? api.entityIndexForGlobalId(handle, guid) : row
    },
    /**
     * Uncached GlobalId lookup by the native rule: GlobalId-carrying types
     * only, 22-byte GlobalIds, and the last record in STEP output order.
     * Valid for edited models, whose slot order can differ from output order.
     */
    entityIndexForGlobalId(handle: number, guid: string) {
      const input = writeInput(guid)
      if (guid.length === 0) throw new IfcInvalidArgumentError('guid must not be empty')
      check(requiredExport('slopifc_wasm_edit_entity_index_for_global_id')(handle, input.ptr, input.len, scratchPtr))
      return optionalIndex()
    },
    isLiveSlot(handle: number, entityIndex: number) {
      if (exports.slopifc_wasm_entity_is_live !== undefined) {
        const status = exports.slopifc_wasm_entity_is_live(handle, entityIndex, scratchPtr)
        if (status === STATUS_OK) return dataView().getUint32(scratchPtr, true) !== 0
        check(status)
      }
      const status = exports.slopifc_wasm_entity_express_id(handle, entityIndex, scratchPtr)
      if (status === STATUS_OK) return true
      if (status === -7) return false
      check(status)
      return false
    },
    entityExpressID(handle: number, entityIndex: number) {
      check(
        exports.slopifc_wasm_entity_express_id(handle, entityIndex, scratchPtr),
      )
      return dataView().getBigUint64(scratchPtr, true)
    },
    entityTypeID(handle: number, entityIndex: number) {
      check(exports.slopifc_wasm_entity_type_id(handle, entityIndex, scratchPtr))
      return dataView().getUint32(scratchPtr, true)
    },
    entityLine(handle: number, entityIndex: number) {
      check(exports.slopifc_wasm_entity_line(handle, entityIndex, scratchPtr))
      const span = spanAt()
      return new Uint8Array(bytes(span.ptr, span.len, 'entity line'))
    },
    entityAttributeCount(handle: number, entityIndex: number) {
      check(
        exports.slopifc_wasm_entity_attribute_count(
          handle,
          entityIndex,
          scratchPtr,
        ),
      )
      return dataView().getUint32(scratchPtr, true)
    },
    attributeIndex(handle: number, typeID: number, name: string) {
      const input = writeInput(name)
      check(
        exports.slopifc_wasm_attribute_index(
          handle,
          typeID,
          input.ptr,
          input.len,
          scratchPtr,
        ),
      )
      return optionalIndex()
    },
    entityValue(handle: number, entityIndex: number, path: readonly number[]) {
      if (path.length === 0 || path.length > 32) {
        throw new IfcInvalidArgumentError(
          'a lazy value path must contain between 1 and 32 indices',
        )
      }
      const pathPtr = scratchPtr + 128
      const view = dataView()
      for (let i = 0; i < path.length; i += 1) {
        const part = path[i]!
        if (!Number.isSafeInteger(part) || part < 0 || part > 0xffffffff) {
          throw new IfcInvalidArgumentError(
            `value path element ${part} is not a u32`,
          )
        }
        view.setUint32(pathPtr + i * 4, part, true)
      }
      check(
        exports.slopifc_wasm_entity_value(
          handle,
          entityIndex,
          pathPtr,
          path.length,
          scratchPtr,
        ),
      )
      return readValueDescriptor()
    },
    /**
     * Text of a string or enum attribute without building a value object.
     * `null` means another scalar kind. `undefined` means an aggregate, or a
     * module without the export; callers then decode the value fully.
     */
    entityString(handle: number, entityIndex: number, attributeIndex: number): string | null | undefined {
      const call = exports.slopifc_wasm_entity_string
      if (call === undefined) return undefined
      check(call(handle, entityIndex, attributeIndex, scratchPtr))
      const out = dataView()
      const kind = out.getUint32(scratchPtr, true)
      if (kind === VALUE_KIND_LIST || kind === VALUE_KIND_TYPED) return undefined
      if (kind > VALUE_KIND_BINARY) throw new IfcAbiError('invalid lazy value kind')
      if (kind !== VALUE_KIND_STRING && kind !== VALUE_KIND_ENUM) return null
      const textLen = out.getUint32(scratchPtr + 8, true)
      return textLen === 0 ? '' : readUtf8(out.getUint32(scratchPtr + 4, true), textLen, 'lazy value payload')
    },
    /**
     * Borrowed row columns of the unedited base model, or `undefined` when the
     * module lacks the export or an edit overlay exists. The views detach on
     * the next memory growth; callers copy what they keep.
     */
    baseRows(handle: number): { typeIDs: Uint16Array; expressIDs: Uint32Array | undefined } | undefined {
      const call = exports.slopifc_wasm_base_rows
      if (call === undefined) return undefined
      check(call(handle, scratchPtr))
      if (dataView().getUint32(scratchPtr, true) !== 1) return undefined
      const types = spanAt(4)
      const ids = spanAt(12)
      const sealed = new SealedMemory(byteView().buffer as ArrayBuffer)
      const typeIDs = sealed.view('u16', types, 'base row type IDs')
      const expressIDs = sealed.optionalView('u32', ids, 'base row Express IDs', typeIDs.length)
      return { typeIDs, expressIDs }
    },
    *entityValueTokens(handle: number, entityIndex: number, attributeIndex: number) {
      const cursorPtr = scratchPtr + 64
      check(exports.slopifc_wasm_value_cursor(handle, entityIndex, attributeIndex, cursorPtr))
      let offset = dataView().getUint32(cursorPtr, true)
      const end = dataView().getUint32(cursorPtr + 4, true)
      const region = dataView().getUint32(cursorPtr + 8, true)
      const generation = dataView().getUint32(cursorPtr + 12, true)
      const revision = dataView().getBigUint64(cursorPtr + 16, true)
      while (true) {
        // Restore the host-owned cursor because any intervening query may reuse scratch.
        dataView().setUint32(cursorPtr, offset, true)
        dataView().setUint32(cursorPtr + 4, end, true)
        dataView().setUint32(cursorPtr + 8, region, true)
        dataView().setUint32(cursorPtr + 12, generation, true)
        dataView().setBigUint64(cursorPtr + 16, revision, true)
        check(exports.slopifc_wasm_value_next(handle, cursorPtr, scratchPtr))
        offset = dataView().getUint32(cursorPtr, true)
        const token = readValueDescriptor(12)
        if (token.kind === 12) return
        yield token
      }
    },
    typeName(handle: number, typeID: number) {
      check(exports.slopifc_wasm_type_name(handle, typeID, scratchPtr))
      return readStringSpan()
    },
    openDiagnostics(handle: number) {
      check(requiredExport('slopifc_wasm_edit_open_diagnostics')(handle, scratchPtr))
      const view = dataView()
      const opaqueCount = view.getUint32(scratchPtr, true)
      const firstType = view.getUint32(scratchPtr + 4, true)
      const count = view.getUint32(scratchPtr + 8, true)
      return { opaqueCount, opaqueTypes: Array.from({ length: count }, (_, i) => api.typeName(handle, firstType + i)) }
    },
    typeIsA(handle: number, instanceTypeID: number, queryTypeID: number) {
      check(
        exports.slopifc_wasm_type_is_a(
          handle,
          instanceTypeID,
          queryTypeID,
          scratchPtr,
        ),
      )
      return dataView().getUint32(scratchPtr, true) === 1
    },
    typeSelectionCount(handle: number, typeID: number, includeSubtypes: boolean) {
      check(
        exports.slopifc_wasm_type_selection_count(
          handle,
          typeID,
          includeSubtypes ? 1 : 0,
          scratchPtr,
        ),
      )
      return dataView().getUint32(scratchPtr, true)
    },
    typeSelectionIDs(handle: number, typeID: number, includeSubtypes: boolean) {
      const count = api.typeSelectionCount(handle, typeID, includeSubtypes)
      if (count === 0) return new BigUint64Array(0)
      const call = requiredExport('slopifc_wasm_type_selection_ids')
      return withIDs(count, (ptr) => {
        check(call(handle, typeID, includeSubtypes ? 1 : 0, ptr, count))
        return new BigUint64Array(memory.buffer, ptr, count).slice()
      })
    },
    typeIDForName(handle: number, name: string) {
      const input = writeInput(name)
      check(
        exports.slopifc_wasm_type_id_for_name(
          handle,
          input.ptr,
          input.len,
          scratchPtr,
        ),
      )
      return optionalIndex()
    },
    nextEntityMatchingType(
      handle: number,
      typeID: number,
      includeSubtypes: boolean,
      fromIndex: number,
    ) {
      check(
        exports.slopifc_wasm_next_entity_matching_type(
          handle,
          typeID,
          includeSubtypes ? 1 : 0,
          fromIndex,
          scratchPtr,
        ),
      )
      return optionalIndex()
    },
  }
  return api
}

export type WasmRawApi = ReturnType<typeof createWasmRawApi>
