import { spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { basename, dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest'

import { readRenderDescriptor } from '../src/abi/raw-api.js'
import { IfcAbiError } from '../src/errors.js'

// ZIG may point to an executable outside PATH. The probe needs Zig even when
// SLOPIFC_SKIP_ZIG_BUILD reuses the package WASM. Only that local combination
// skips without Zig; CI always has Zig, so a missing compiler still fails there.
const zig = process.env.ZIG || 'zig'
const skipLayout = process.env.SLOPIFC_SKIP_ZIG_BUILD === '1' && !process.env.CI &&
  spawnSync(zig, ['version'], { encoding: 'utf8' }).error !== undefined
if (skipLayout) {
  console.warn(`Skipping wasm32 ABI layout tests: cannot run "${zig}". Set ZIG to a Zig 0.17.1 executable to run them.`)
}

// This is an independent copy of the specified ABI v10 layout, not derived from
// the Zig probe. Every field, including headers, reserved fields and fields not
// exposed by the adapter, is checked. The render decoder test below also reads
// named Zig fields through the TypeScript adapter.
// s = Span, i = i64, f = f64, q = u64; unmarked fields are u32.
const layouts = [
  ['Span', 8, 'ptr:0 len:4'],
  ['ModelInfo', 32, `
    abi_version:0 descriptor_size:4 state:8 entity_count:12
    source_byte_length:16 schema:20:s slot_high_water:28
  `],
  ['MemoryStats', 76, `
    abi_version:0 descriptor_size:4 wasm_pages_current:8 wasm_pages_high_water:12
    source_bytes:16 owned_source_bytes:20 record_index_bytes:24 express_id_width:28
    entity_count:32 prepare_scratch_high_water_bytes:36 shared_cache_retained_bytes:40
    shared_cache_hits:44 shared_cache_misses:48 shared_cache_evictions:52
    render_data_bytes:56 render_capacity_bytes:60 semantic_index_retained_bytes:64
    semantic_edge_count:68 reserved0:72
  `],
  ['MetadataDescriptor', 48, `
    abi_version:0 descriptor_size:4 row_count:8 column_count:12
    entity_indices:16:s express_ids:24:s type_ids:32:s columns:40 reserved0:44
  `],
  ['SemanticIndexDescriptor', 56, `
    abi_version:0 descriptor_size:4 feature_flags:8 subject_count:12 edge_count:16
    skipped_omitted_subject_count:20 subject_entity_indices:24:s edge_offsets:32:s
    target_entity_indices:40:s edge_kinds:48:s
  `],
  ['RenderDescriptor', 280, `
    abi_version:0 descriptor_size:4 feature_flags:8 vertex_stride:12 vertex_data:16:s
    indices:24:s geometry_count:32 instance_count:36 batch_count:40 material_count:44
    entity_count:48 reserved0:52 geometry_vertex_offsets:56:s geometry_vertex_counts:64:s
    geometry_index_offsets:72:s geometry_index_counts:80:s geometry_bounds:88:s
    geometry_representation_item_ids:96:s instance_geometry_indices:104:s
    instance_material_indices:112:s instance_entity_indices:120:s instance_matrices:128:s
    instance_flags:136:s batch_geometry_indices:144:s batch_material_indices:152:s
    batch_instance_offsets:160:s batch_instance_counts:168:s batch_flags:176:s
    material_rgba:184:s material_name_data:192:s material_name_offsets:200:s
    entity_express_ids:208:s entity_type_ids:216:s model_origin:224:s world_from_model:232:s
    model_bounds:240:s vertex_chunks:248:s index_chunks:256:s
    geometry_vertex_chunk_indices:264:s geometry_index_chunk_indices:272:s
  `],
  ['ColumnDescriptor', 56, `
    kind:0 flags:4 name:8:s present:16:s values:24:s aux0:32:s aux1:40:s
    reserved0:48 reserved1:52
  `],
  ['ValueDescriptor', 56, `
    kind:0 child_count:4 integer:8:i real:16:f text:24:s express_id:32:q
    entity_index:40 flags:44 bit_length:48:q
  `],
  ['ConversionInfo', 48, `
    abi_version:0 descriptor_size:4 format:8 step_mode:12 main_bytes_low:16
    main_bytes_high:20 sidecar_bytes_low:24 sidecar_bytes_high:28 attempted:32
    exported:36 skipped:40 reserved0:44
  `],
  ['ValueCursor', 24, 'offset:0 end:4 region:8 generation:12 revision:16:q'],
  ['EditSummary', 16, 'revision:0:q touched_count:8 flags:12'],
  ['ClashRequest',96,'version:0 size:4 flags:8 exclusion_flags:12 members_ptr:16 members_len:20 hard_tolerance_m:24:f clearance_m:32:f work_budget:40:q memory_limit_bytes:48:q cancel_at_work:56:q max_findings:64 max_tri_bvh_leaf:68 reserved:72:r'],
  ['ClashMetadata',56,'guid:0:s ifc_class:8:s name:16:s storey:24:s storey_guid:32:s physical:40 has_elevation:44 elevation_m:48:f'],
  ['ClashBufferModel',48,'version:0 size:4 model:8 reserved:12 render:16 block:20 meta:24:s edges:32:s digest:40:s'],
  ['ClashSealedIngest',16,'version:0 size:4 model:8 reserved:12'],
  ['ClashPage',48,'offset:0 count:4 kind:8 model:12 element:16:q storey:24:s discipline_a:32:s discipline_b:40:s'],
  ['ClashJobInfo',56,'version:0 size:4 count:8 status:12 work:16:q peak_bytes:24:q retained_bytes:32:q ingest_ns:40:q detect_ns:48:q'],
  ['ClashSetMember',16,'id:0:q model:8 sets:12'],
] as const

type LayoutName = (typeof layouts)[number][0]
type Probe = WebAssembly.Exports & {
  memory: WebAssembly.Memory
  probe_count(): number
  probe_size(id: number): number
  probe_field_count(id: number): number
  probe_field_name(id: number, field: number): number
  probe_field_name_length(id: number, field: number): number
  probe_field_offset(id: number, field: number): number
  probe_field_type(id: number, field: number): number
  probe_reset(id: number): void
  probe_pointer(id: number): number
  probe_buffer(): number
  probe_copy(id: number, destination: number): void
  probe_cursor_next(cursor: number, out: number): number
  probe_set_u32(id: number, field: number, value: number): void
  probe_set_span(id: number, field: number, ptr: number, len: number): void
  probe_set_i64(id: number, field: number, value: bigint): void
  probe_set_u64(id: number, field: number, value: bigint): void
  probe_set_f64(id: number, field: number, value: number): void
}

let probe: Probe
let tempDir: string | undefined
let tempRoot: string | undefined

function id(name: LayoutName): number {
  const index = layouts.findIndex((layout) => layout[0] === name)
  if (index < 0) throw new Error(`unknown descriptor ${name}`)
  return index
}

function fieldName(layout: number, field: number): string {
  const ptr = probe.probe_field_name(layout, field)
  const len = probe.probe_field_name_length(layout, field)
  return new TextDecoder().decode(new Uint8Array(probe.memory.buffer, ptr, len))
}

function fieldIndex(name: LayoutName, field: string): number {
  const layout = id(name)
  for (let index = 0; index < probe.probe_field_count(layout); index += 1) {
    if (fieldName(layout, index) === field) return index
  }
  throw new Error(`unknown Zig field ${name}.${field}`)
}

function u32(name: LayoutName, field: string, value: number) {
  probe.probe_set_u32(id(name), fieldIndex(name, field), value)
}

function span(name: LayoutName, field: string, ptr: number, len: number) {
  probe.probe_set_span(id(name), fieldIndex(name, field), ptr, len)
  return { ptr, len }
}

beforeAll(async () => {
  if (skipLayout) return
  // The probe is a small, separate wasm32 build with private temporary caches.
  // It does not touch zig-out.
  tempRoot = realpathSync(tmpdir())
  tempDir = mkdtempSync(join(tempRoot, 'slopifc-abi-layout-'))
  const output = join(tempDir, 'layout.wasm')
  const root = fileURLToPath(new URL('../../../', import.meta.url))
  const fixture = fileURLToPath(new URL('./fixtures/abi-layout.zig', import.meta.url))
  const abi = fileURLToPath(new URL('../../../src/slopifc/wasm_abi.zig', import.meta.url))
  const exports = [
    'count', 'size', 'field_count', 'field_name', 'field_name_length', 'field_offset', 'field_type',
    'reset', 'pointer', 'buffer', 'copy', 'cursor_next', 'set_u32', 'set_span', 'set_i64', 'set_u64', 'set_f64',
  ]
  const result = spawnSync(zig, [
    'build-exe', '-target', 'wasm32-freestanding', '-O', 'Debug',
    '-fno-entry', '-fstrip', '--export-memory', ...exports.map((name) => `--export=probe_${name}`), '--cache-dir', join(tempDir, 'cache'),
    '--global-cache-dir', join(tempDir, 'global-cache'), '--dep', 'abi', '--dep', 'clash',
    `-Mroot=${fixture}`, `-Mabi=${abi}`, `-Mclash=${join(root,"src/slopifc/clash/types.zig")}`, `-femit-bin=${output}`,
  ], { cwd: root, encoding: 'utf8', timeout: 180_000 })
  if (result.error !== undefined || result.status !== 0) {
    throw new Error(`failed to build wasm32 ABI layout probe with Zig: ${result.error?.message ?? result.stderr}`)
  }
  const module = await WebAssembly.instantiate(readFileSync(output), {})
  probe = module.instance.exports as Probe
}, 180_000)

beforeEach(() => {
  for (let i = 0; i < layouts.length; i += 1) probe.probe_reset(i)
})

afterAll(() => {
  if (tempDir !== undefined && tempRoot !== undefined) {
    const actual = realpathSync(tempDir)
    if (dirname(actual) !== tempRoot || !basename(actual).startsWith('slopifc-abi-layout-')) {
      throw new Error(`refusing to remove unexpected ABI probe directory: ${actual}`)
    }
    rmSync(actual, { recursive: true, force: true })
  }
})

describe.skipIf(skipLayout)('wasm32 ABI layout', () => {
  it('matches every specified Zig field, including its name, type, and offset', () => {
    expect(probe.probe_count()).toBe(layouts.length)
    const typeCodes: Record<string, number> = { u: 1, s: 2, i: 3, f: 4, q: 5, r: 6 }
    for (const [index, [name, size, fields]] of layouts.entries()) {
      expect(probe.probe_size(index), `${name} size`).toBe(size)
      const expected = fields.trim().split(/\s+/)
      expect(probe.probe_field_count(index), `${name} field count`).toBe(expected.length)
      for (const [field, entry] of expected.entries()) {
        const [expectedName, offset, type = 'u'] = entry.split(':')
        expect(fieldName(index, field), `${name} field ${field} name`).toBe(expectedName)
        expect(probe.probe_field_offset(index, field), `${name}.${expectedName} offset`).toBe(Number(offset))
        expect(probe.probe_field_type(index, field), `${name}.${expectedName} type`).toBe(typeCodes[type])
      }
    }
  })

  it('decodes each Zig render field through the TypeScript adapter', () => {
    const name = 'RenderDescriptor'
    const scalars = [
      ['feature_flags', 'featureFlags', 23], ['vertex_stride', 'vertexStride', 6],
      ['geometry_count', 'geometryCount', 31], ['instance_count', 'instanceCount', 32],
      ['batch_count', 'batchCount', 33], ['material_count', 'materialCount', 34],
      ['entity_count', 'entityCount', 35],
    ] as const
    const spans = [
      ['vertex_data', 'vertexData'], ['indices', 'indices'],
      ['geometry_vertex_offsets', 'geometryVertexOffsets'], ['geometry_vertex_counts', 'geometryVertexCounts'],
      ['geometry_index_offsets', 'geometryIndexOffsets'], ['geometry_index_counts', 'geometryIndexCounts'],
      ['geometry_bounds', 'geometryBounds'], ['geometry_representation_item_ids', 'geometryRepresentationItemIDs'],
      ['instance_geometry_indices', 'instanceGeometryIndices'], ['instance_material_indices', 'instanceMaterialIndices'],
      ['instance_entity_indices', 'instanceEntityIndices'], ['instance_matrices', 'instanceMatrices'],
      ['instance_flags', 'instanceFlags'], ['batch_geometry_indices', 'batchGeometryIndices'],
      ['batch_material_indices', 'batchMaterialIndices'], ['batch_instance_offsets', 'batchInstanceOffsets'],
      ['batch_instance_counts', 'batchInstanceCounts'], ['batch_flags', 'batchFlags'],
      ['material_rgba', 'materialRgba'], ['material_name_data', 'materialNameData'],
      ['material_name_offsets', 'materialNameOffsets'], ['entity_express_ids', 'entityExpressIDs'],
      ['entity_type_ids', 'entityTypeIDs'], ['model_origin', 'modelOrigin'],
      ['world_from_model', 'worldFromModel'], ['model_bounds', 'modelBounds'],
      ['vertex_chunks', 'vertexChunks'], ['index_chunks', 'indexChunks'],
      ['geometry_vertex_chunk_indices', 'geometryVertexChunkIndices'], ['geometry_index_chunk_indices', 'geometryIndexChunkIndices'],
    ] as const
    const expected: Record<string, unknown> = {}
    for (const [zig, ts, value] of scalars) {
      u32(name, zig, value)
      expected[ts] = value
    }
    spans.forEach(([zig, ts], i) => { expected[ts] = span(name, zig, 1000 + i * 17, 201 + i) })
    expect(readRenderDescriptor(probe.memory.buffer, probe.probe_pointer(id(name)))).toEqual(expected)
    u32(name, 'reserved0', 1)
    expect(() => readRenderDescriptor(probe.memory.buffer, probe.probe_pointer(id(name)))).toThrow(IfcAbiError)
  })
})
