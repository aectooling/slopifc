import { encodeProductStructure, decodeProductStructure, productStructureWireBytes, type ProductStructureWire } from './product-structure-wire.js'
import { readPooledString } from '../abi/memory-views.js'
import type {
  IfcMetadataColumn,
  IfcMetadataTable,
  IfcIntegerColumn,
  IfcNumberColumn,
  IfcRefColumn,
  IfcUtf8Column,
} from '../tables/metadata-table.js'
import type {
  IfcBatchTable,
  IfcGeometryTable,
  IfcInstanceTable,
  IfcMaterialTable,
  IfcRenderData,
  IfcRenderEntityTable,
} from '../tables/render-data.js'
import type { AnyTypedArray, TypedArrayConstructor } from '../abi/typed-arrays.js'
import type { SnapshotWire } from './snapshot.types.js'
import type { IfcSemanticWarningSummary } from './snapshot.types.js'
import type {
  IfcGridSnapshot,
  IfcLevelSnapshot,
  IfcProductStructureSnapshot,
} from './grid-axes.js'
import type {
  IfcElementDataSnapshot,
  IfcElementMaterialSnapshot,
  IfcElementPropertySetSnapshot,
} from './element-data.js'

export type { SnapshotWire } from './snapshot.types.js'

function copyTypedArray<T extends AnyTypedArray>(view: T): T {
  const Ctor = view.constructor as TypedArrayConstructor
  const copy = new Ctor(view.length) as T
  copy.set(view as never)
  return copy
}

function arrayByteLength(view: ArrayBufferView | undefined): number {
  return view?.byteLength ?? 0
}

function cloneGeometryTable(table: IfcGeometryTable): IfcGeometryTable {
  return {
    count: table.count,
    vertexOffsets: copyTypedArray(table.vertexOffsets),
    vertexCounts: copyTypedArray(table.vertexCounts),
    vertexChunkIndices: copyTypedArray(table.vertexChunkIndices),
    indexOffsets: copyTypedArray(table.indexOffsets),
    indexCounts: copyTypedArray(table.indexCounts),
    indexChunkIndices: copyTypedArray(table.indexChunkIndices),
    representationItemIDs: copyTypedArray(table.representationItemIDs),
    ...(table.bounds === undefined
      ? {}
      : { bounds: copyTypedArray(table.bounds) }),
  }
}

function cloneInstanceTable(table: IfcInstanceTable): IfcInstanceTable {
  return {
    count: table.count,
    geometryIndices: copyTypedArray(table.geometryIndices),
    materialIndices: copyTypedArray(table.materialIndices),
    entityIndices: copyTypedArray(table.entityIndices),
    matrices: copyTypedArray(table.matrices),
    flags: copyTypedArray(table.flags),
  }
}

function cloneBatchTable(table: IfcBatchTable): IfcBatchTable {
  return {
    count: table.count,
    geometryIndices: copyTypedArray(table.geometryIndices),
    materialIndices: copyTypedArray(table.materialIndices),
    instanceOffsets: copyTypedArray(table.instanceOffsets),
    instanceCounts: copyTypedArray(table.instanceCounts),
    flags: copyTypedArray(table.flags),
  }
}

function cloneMaterialTable(table: IfcMaterialTable): IfcMaterialTable {
  const nameData = copyTypedArray(table.nameData)
  const nameOffsets = copyTypedArray(table.nameOffsets)
  const count = table.count
  return {
    count,
    rgba: copyTypedArray(table.rgba),
    nameData,
    nameOffsets,
    name(index) {
      if (index < 0 || index >= count) return undefined
      return readPooledString(nameData, nameOffsets, index)
    },
  }
}

function cloneEntityTable(table: IfcRenderEntityTable): IfcRenderEntityTable {
  return {
    expressIDs: copyTypedArray(table.expressIDs),
    typeIDs: copyTypedArray(table.typeIDs),
  }
}

/** Deep-copy render views into standalone ArrayBuffers. */
export function cloneOwnedRenderData(data: IfcRenderData): IfcRenderData {
  return {
    vertexStride: data.vertexStride,
    vertexChunks: data.vertexChunks.map((chunk) => copyTypedArray(chunk)),
    indexChunks: data.indexChunks.map((chunk) => copyTypedArray(chunk)),
    geometries: cloneGeometryTable(data.geometries),
    instances: cloneInstanceTable(data.instances),
    batches: cloneBatchTable(data.batches),
    materials: cloneMaterialTable(data.materials),
    entities: cloneEntityTable(data.entities),
    modelOrigin: copyTypedArray(data.modelOrigin),
    worldFromModel: copyTypedArray(data.worldFromModel),
    modelBounds: copyTypedArray(data.modelBounds),
  }
}

function cloneColumn(column: IfcMetadataColumn): IfcMetadataColumn {
  const present = copyTypedArray(column.present)
  switch (column.kind) {
    case 'number':
      return {
        kind: 'number',
        present,
        values: copyTypedArray(column.values),
      } satisfies IfcNumberColumn
    case 'integer':
      return {
        kind: 'integer',
        present,
        values: copyTypedArray(column.values),
      } satisfies IfcIntegerColumn
    case 'ref':
      return {
        kind: 'ref',
        present,
        expressIDs: copyTypedArray(column.expressIDs),
        entityIndices: copyTypedArray(column.entityIndices),
      } satisfies IfcRefColumn
    case 'utf8': {
      const data = copyTypedArray(column.data)
      const offsets = copyTypedArray(column.offsets)
      const rows = present.length
      return {
        kind: 'utf8',
        present,
        data,
        offsets,
        get(index) {
          if (index < 0 || index >= rows || present[index] !== 1) return undefined
          return readPooledString(data, offsets, index)
        },
      } satisfies IfcUtf8Column
    }
  }
}

/** Deep-copy metadata views into standalone ArrayBuffers. */
export function cloneOwnedMetadataTable(
  table: IfcMetadataTable,
): IfcMetadataTable {
  const columns = new Map<string, IfcMetadataColumn>()
  for (const name of table.columnNames) {
    const column = table.column(name)
    if (column !== undefined) columns.set(name, cloneColumn(column))
  }
  return {
    count: table.count,
    entityIndices: copyTypedArray(table.entityIndices),
    expressIDs: copyTypedArray(table.expressIDs),
    typeIDs: copyTypedArray(table.typeIDs),
    columnNames: [...table.columnNames],
    column(name) {
      return columns.get(name)
    },
  }
}

function renderRetainedBytes(data: IfcRenderData): number {
  return (
    data.vertexChunks.reduce((sum, chunk) => sum + chunk.byteLength, 0) +
    data.indexChunks.reduce((sum, chunk) => sum + chunk.byteLength, 0) +
    arrayByteLength(data.geometries.vertexOffsets) +
    arrayByteLength(data.geometries.vertexCounts) +
    arrayByteLength(data.geometries.vertexChunkIndices) +
    arrayByteLength(data.geometries.indexOffsets) +
    arrayByteLength(data.geometries.indexCounts) +
    arrayByteLength(data.geometries.indexChunkIndices) +
    arrayByteLength(data.geometries.representationItemIDs) +
    arrayByteLength(data.geometries.bounds) +
    arrayByteLength(data.instances.geometryIndices) +
    arrayByteLength(data.instances.materialIndices) +
    arrayByteLength(data.instances.entityIndices) +
    arrayByteLength(data.instances.matrices) +
    arrayByteLength(data.instances.flags) +
    arrayByteLength(data.batches.geometryIndices) +
    arrayByteLength(data.batches.materialIndices) +
    arrayByteLength(data.batches.instanceOffsets) +
    arrayByteLength(data.batches.instanceCounts) +
    arrayByteLength(data.batches.flags) +
    arrayByteLength(data.materials.rgba) +
    arrayByteLength(data.materials.nameData) +
    arrayByteLength(data.materials.nameOffsets) +
    arrayByteLength(data.entities.expressIDs) +
    arrayByteLength(data.entities.typeIDs) +
    arrayByteLength(data.modelOrigin) +
    arrayByteLength(data.worldFromModel) +
    arrayByteLength(data.modelBounds)
  )
}

function metadataRetainedBytes(table: IfcMetadataTable): number {
  let total =
    arrayByteLength(table.entityIndices) +
    arrayByteLength(table.expressIDs) +
    arrayByteLength(table.typeIDs)
  for (const name of table.columnNames) {
    const column = table.column(name)
    if (column === undefined) continue
    total += arrayByteLength(column.present)
    switch (column.kind) {
      case 'number':
        total += arrayByteLength(column.values)
        break
      case 'integer':
        total += arrayByteLength(column.values)
        break
      case 'ref':
        total +=
          arrayByteLength(column.expressIDs) +
          arrayByteLength(column.entityIndices)
        break
      case 'utf8':
        total += arrayByteLength(column.data) + arrayByteLength(column.offsets)
        break
    }
  }
  return total
}

const JS_NUMBER_BYTES = 8
const JS_REFERENCE_BYTES = 8

function stringPayloadBytes(value: string | null | undefined): number {
  return value === undefined || value === null ? 0 : value.length * 2
}

/**
 * Estimate retained JS payload outside ArrayBuffers. Strings use their UTF-16
 * width and arrays use one pointer per entry. Engine-specific object headers
 * are intentionally excluded so the result stays deterministic.
 */
function semanticRetainedBytes(
  levels: readonly IfcLevelSnapshot[] | undefined,
  productStructure: readonly IfcProductStructureSnapshot[] | undefined,
  elementData: readonly IfcElementDataSnapshot[] | undefined,
): number {
  let total = 0
  for (const level of levels ?? []) {
    total += JS_REFERENCE_BYTES + JS_NUMBER_BYTES * 2 + stringPayloadBytes(level.name)
  }
  for (const item of productStructure ?? []) {
    total += JS_REFERENCE_BYTES + JS_NUMBER_BYTES * 2
    total += stringPayloadBytes(item.typeEntity)
      + stringPayloadBytes(item.predefinedType)
      + stringPayloadBytes(item.typeName)
  }

  const seenPropertySets = new Set<IfcElementPropertySetSnapshot>()
  const seenMaterials = new Set<IfcElementMaterialSnapshot>()
  for (const item of elementData ?? []) {
    total += JS_REFERENCE_BYTES + JS_NUMBER_BYTES
    total += (item.propertySets.length + item.materials.length) * JS_REFERENCE_BYTES
    for (const set of item.propertySets) {
      if (seenPropertySets.has(set)) continue
      seenPropertySets.add(set)
      total += JS_REFERENCE_BYTES + JS_NUMBER_BYTES + stringPayloadBytes(set.name)
      total += set.values.length * JS_REFERENCE_BYTES
      for (const value of set.values) {
        total += JS_REFERENCE_BYTES
          + stringPayloadBytes(value.name)
          + stringPayloadBytes(value.value)
          + stringPayloadBytes(value.valueType)
          + stringPayloadBytes(value.unit)
      }
    }
    for (const material of item.materials) {
      if (seenMaterials.has(material)) continue
      seenMaterials.add(material)
      total += JS_REFERENCE_BYTES
        + stringPayloadBytes(material.name)
        + stringPayloadBytes(material.kind)
      total += material.details.length * JS_REFERENCE_BYTES
      for (const detail of material.details) {
        total += JS_REFERENCE_BYTES
          + stringPayloadBytes(detail.name)
          + stringPayloadBytes(detail.value)
          + stringPayloadBytes(detail.valueType)
          + stringPayloadBytes(detail.unit)
      }
    }
  }
  return total
}

/**
 * Collect every ArrayBuffer backing an owned snapshot for `postMessage`
 * transfer lists.
 */
export function collectSnapshotTransferables(
  snapshot: Pick<IfcOwnedSnapshot, 'renderData' | 'metadata' | 'grids'>,
  productStructure?: ProductStructureWire,
): ArrayBuffer[] {
  const buffers: ArrayBuffer[] = []
  const seen = new Set<ArrayBuffer>()
  const push = (view: ArrayBufferView | undefined) => {
    if (view === undefined) return
    const buffer = view.buffer
    if (buffer instanceof ArrayBuffer && !seen.has(buffer)) {
      seen.add(buffer)
      buffers.push(buffer)
    }
  }

  const render = snapshot.renderData
  if (render !== undefined) {
    for (const chunk of render.vertexChunks) push(chunk)
    for (const chunk of render.indexChunks) push(chunk)
    push(render.geometries.vertexOffsets)
    push(render.geometries.vertexCounts)
    push(render.geometries.vertexChunkIndices)
    push(render.geometries.indexOffsets)
    push(render.geometries.indexCounts)
    push(render.geometries.indexChunkIndices)
    push(render.geometries.representationItemIDs)
    push(render.geometries.bounds)
    push(render.instances.geometryIndices)
    push(render.instances.materialIndices)
    push(render.instances.entityIndices)
    push(render.instances.matrices)
    push(render.instances.flags)
    push(render.batches.geometryIndices)
    push(render.batches.materialIndices)
    push(render.batches.instanceOffsets)
    push(render.batches.instanceCounts)
    push(render.batches.flags)
    push(render.materials.rgba)
    push(render.materials.nameData)
    push(render.materials.nameOffsets)
    push(render.entities.expressIDs)
    push(render.entities.typeIDs)
    push(render.modelOrigin)
    push(render.worldFromModel)
    push(render.modelBounds)
  }

  const metadata = snapshot.metadata
  if (metadata !== undefined) {
    push(metadata.entityIndices)
    push(metadata.expressIDs)
    push(metadata.typeIDs)
    for (const name of metadata.columnNames) {
      const column = metadata.column(name)
      if (column === undefined) continue
      push(column.present)
      switch (column.kind) {
        case 'number':
        case 'integer':
          push(column.values)
          break
        case 'ref':
          push(column.expressIDs)
          push(column.entityIndices)
          break
        case 'utf8':
          push(column.data)
          push(column.offsets)
          break
      }
    }
  }

  for (const grid of snapshot.grids ?? []) {
    for (const axis of grid.axes) push(axis.points)
  }

  if (productStructure) {
    push(productStructure.expressIDs)
    push(productStructure.levelExpressIDs)
    push(productStructure.stringIndices)
  }
  return buffers
}

function finishOwnedSnapshot(input: {
  schema: string
  entityCount: number
  sourceByteLength: number
  typeNames: ReadonlyMap<number, string>
  report?: import('../core/geometry-report.js').GeometryReport
  semanticWarnings?: IfcSemanticWarningSummary
  grids?: readonly IfcGridSnapshot[]
  levels?: readonly IfcLevelSnapshot[]
  productStructure?: readonly IfcProductStructureSnapshot[]
  productStructureWire?: ProductStructureWire
  elementData?: readonly IfcElementDataSnapshot[]
  renderData?: IfcRenderData
  metadata?: IfcMetadataTable
}) {
  let renderData = input.renderData
  let metadata = input.metadata
  let grids = input.grids
  let levels = input.levels
  let productStructure = input.productStructure
  let productStructureWire = input.productStructureWire
  let elementData = input.elementData
  let disposed = false
  const snapshot = {
    schema: input.schema,
    entityCount: input.entityCount,
    sourceByteLength: input.sourceByteLength,
    typeNames: input.typeNames,
    semanticWarnings: input.semanticWarnings,
    report: input.report,
    get levels() {
      return disposed ? undefined : levels
    },
    get grids() {
      return disposed ? undefined : grids
    },
    get productStructure() {
      if (disposed) return undefined
      if (productStructureWire) {
        productStructure = decodeProductStructure(productStructureWire)
        productStructureWire = undefined
      }
      return productStructure
    },
    get elementData() {
      return disposed ? undefined : elementData
    },
    get renderData() {
      return disposed ? undefined : renderData
    },
    get metadata() {
      return disposed ? undefined : metadata
    },
    retainedByteLength() {
      if (disposed) return 0
      return (
        (renderData === undefined ? 0 : renderRetainedBytes(renderData)) +
        (metadata === undefined ? 0 : metadataRetainedBytes(metadata)) +
        (grids?.reduce((sum, grid) => sum + grid.axes.reduce((axisSum, axis) => axisSum + axis.points.byteLength, 0), 0) ?? 0) +
        semanticRetainedBytes(levels, productStructure, elementData) +
        (productStructureWire ? productStructureWireBytes(productStructureWire) : 0)
      )
    },
    isDisposed() {
      return disposed
    },
    dispose() {
      if (disposed) return
      disposed = true
      renderData = undefined
      metadata = undefined
      grids = undefined
      levels = undefined
      productStructure = undefined
      productStructureWire = undefined
      elementData = undefined
    },
    [Symbol.dispose]() {
      snapshot.dispose()
    },
  }
  return snapshot
}

/**
 * A prepared IFC model whose render/metadata buffers are owned by the
 * JavaScript heap — not WASM linear memory.
 */
export type IfcOwnedSnapshot = ReturnType<typeof finishOwnedSnapshot>

function cloneElementDataSnapshots(
  input: readonly IfcElementDataSnapshot[],
): IfcElementDataSnapshot[] {
  const propertySets = new Map<IfcElementPropertySetSnapshot, IfcElementPropertySetSnapshot>()
  const materials = new Map<IfcElementMaterialSnapshot, IfcElementMaterialSnapshot>()

  const clonePropertySet = (set: IfcElementPropertySetSnapshot) => {
    let clone = propertySets.get(set)
    if (clone === undefined) {
      clone = {
        ...set,
        values: set.values.map((value) => ({ ...value })),
      }
      propertySets.set(set, clone)
    }
    return clone
  }
  const cloneMaterial = (material: IfcElementMaterialSnapshot) => {
    let clone = materials.get(material)
    if (clone === undefined) {
      clone = {
        ...material,
        details: material.details.map((detail) => ({ ...detail })),
      }
      materials.set(material, clone)
    }
    return clone
  }

  return input.map((item) => ({
    ...item,
    propertySets: item.propertySets.map(clonePropertySet),
    materials: item.materials.map(cloneMaterial),
  }))
}

/** Clone WASM/sealed views into owned ArrayBuffers and wrap them. */
export function createOwnedSnapshot(input: {
  schema: string
  entityCount: number
  sourceByteLength: number
  typeNames?: ReadonlyMap<number, string>
  report?: import('../core/geometry-report.js').GeometryReport
  semanticWarnings?: IfcSemanticWarningSummary
  grids?: readonly IfcGridSnapshot[]
  levels?: readonly IfcLevelSnapshot[]
  productStructure?: readonly IfcProductStructureSnapshot[]
  elementData?: readonly IfcElementDataSnapshot[]
  renderData?: IfcRenderData
  metadata?: IfcMetadataTable
}) {
  return finishOwnedSnapshot({
    schema: input.schema,
    entityCount: input.entityCount,
    sourceByteLength: input.sourceByteLength,
    typeNames: input.typeNames ?? new Map(),
    ...(input.report === undefined ? {} : { report: structuredClone(input.report) }),
    ...(input.semanticWarnings === undefined
      ? {}
      : { semanticWarnings: { ...input.semanticWarnings } }),
    ...(input.levels === undefined
      ? {}
      : { levels: input.levels.map((level) => ({ ...level })) }),
    ...(input.productStructure === undefined
      ? {}
      : { productStructure: input.productStructure.map((item) => ({ ...item })) }),
    ...(input.elementData === undefined
      ? {}
      : { elementData: cloneElementDataSnapshots(input.elementData) }),
    ...(input.grids === undefined
      ? {}
      : { grids: input.grids.map((grid) => ({
          ...grid,
          axes: grid.axes.map((axis) => ({ ...axis, points: copyTypedArray(axis.points) })),
        })) }),
    ...(input.renderData === undefined
      ? {}
      : { renderData: cloneOwnedRenderData(input.renderData) }),
    ...(input.metadata === undefined
      ? {}
      : { metadata: cloneOwnedMetadataTable(input.metadata) }),
  })
}

export function rebindRenderData(
  data: NonNullable<SnapshotWire['renderData']>,
): IfcRenderData {
  const { nameData, nameOffsets, count } = data.materials
  return {
    ...data,
    materials: {
      ...data.materials,
      name(index) {
        if (index < 0 || index >= count) return undefined
        return readPooledString(nameData, nameOffsets, index)
      },
    },
  }
}

function rebindMetadataFromWire(
  wire: NonNullable<SnapshotWire['metadata']>,
): IfcMetadataTable {
  const columns = new Map<string, IfcMetadataColumn>()
  for (const raw of wire.columns) {
    const present = raw.present
    switch (raw.kind) {
      case 'number':
        columns.set(raw.name, {
          kind: 'number',
          present,
          values: raw.values as Float64Array,
        })
        break
      case 'integer':
        columns.set(raw.name, {
          kind: 'integer',
          present,
          values: raw.values as BigInt64Array,
        })
        break
      case 'ref':
        columns.set(raw.name, {
          kind: 'ref',
          present,
          expressIDs: raw.values as BigUint64Array,
          entityIndices: raw.entityIndices!,
        })
        break
      case 'utf8': {
        const data = raw.data!
        const offsets = raw.offsets!
        const rows = present.length
        columns.set(raw.name, {
          kind: 'utf8',
          present,
          data,
          offsets,
          get(index) {
            if (index < 0 || index >= rows || present[index] !== 1) {
              return undefined
            }
            return readPooledString(data, offsets, index)
          },
        })
        break
      }
    }
  }
  return {
    count: wire.count,
    entityIndices: wire.entityIndices,
    expressIDs: wire.expressIDs,
    typeIDs: wire.typeIDs,
    columnNames: [...wire.columnNames],
    column(name) {
      return columns.get(name)
    },
  }
}

/** Serialize an owned snapshot for worker `postMessage` transfer. */
export function toSnapshotWire(snapshot: IfcOwnedSnapshot) {
  const metadata =
    snapshot.metadata === undefined
      ? undefined
      : {
          count: snapshot.metadata.count,
          entityIndices: snapshot.metadata.entityIndices,
          expressIDs: snapshot.metadata.expressIDs,
          typeIDs: snapshot.metadata.typeIDs,
          columnNames: [...snapshot.metadata.columnNames],
          columns: snapshot.metadata.columnNames.map((name) => {
            const column = snapshot.metadata!.column(name)!
            switch (column.kind) {
              case 'number':
                return {
                  name,
                  kind: 'number' as const,
                  present: column.present,
                  values: column.values,
                }
              case 'integer':
                return {
                  name,
                  kind: 'integer' as const,
                  present: column.present,
                  values: column.values,
                }
              case 'ref':
                return {
                  name,
                  kind: 'ref' as const,
                  present: column.present,
                  values: column.expressIDs,
                  entityIndices: column.entityIndices,
                }
              case 'utf8':
                return {
                  name,
                  kind: 'utf8' as const,
                  present: column.present,
                  data: column.data,
                  offsets: column.offsets,
                }
            }
          }),
        }
  return {
    schema: snapshot.schema,
    entityCount: snapshot.entityCount,
    sourceByteLength: snapshot.sourceByteLength,
    typeNames: [...snapshot.typeNames.entries()],
    ...(snapshot.report === undefined ? {} : { report: snapshot.report }),
    ...(snapshot.semanticWarnings === undefined
      ? {}
      : { semanticWarnings: snapshot.semanticWarnings }),
    ...(snapshot.grids === undefined ? {} : { grids: snapshot.grids }),
    ...(snapshot.levels === undefined ? {} : { levels: snapshot.levels }),
    ...(snapshot.productStructure === undefined
      ? {}
      : { productStructure: encodeProductStructure(snapshot.productStructure) }),
    ...(snapshot.elementData === undefined
      ? {}
      : { elementData: snapshot.elementData }),
    ...(snapshot.renderData === undefined
      ? {}
      : {
          renderData: {
            vertexStride: snapshot.renderData.vertexStride,
            vertexChunks: snapshot.renderData.vertexChunks,
            indexChunks: snapshot.renderData.indexChunks,
            geometries: snapshot.renderData.geometries,
            instances: snapshot.renderData.instances,
            batches: snapshot.renderData.batches,
            materials: {
              count: snapshot.renderData.materials.count,
              rgba: snapshot.renderData.materials.rgba,
              nameData: snapshot.renderData.materials.nameData,
              nameOffsets: snapshot.renderData.materials.nameOffsets,
            },
            entities: snapshot.renderData.entities,
            modelOrigin: snapshot.renderData.modelOrigin,
            worldFromModel: snapshot.renderData.worldFromModel,
            modelBounds: snapshot.renderData.modelBounds,
          },
        }),
    ...(metadata === undefined ? {} : { metadata }),
  }
}

/** Rebuild methods after a structured-clone / transferable worker hop. */
export function fromSnapshotWire(wire: SnapshotWire) {
  return finishOwnedSnapshot({
    schema: wire.schema,
    entityCount: wire.entityCount,
    sourceByteLength: wire.sourceByteLength,
    typeNames: new Map(wire.typeNames),
    ...(wire.report === undefined ? {} : { report: wire.report }),
    ...(wire.semanticWarnings === undefined
      ? {}
      : { semanticWarnings: wire.semanticWarnings }),
    ...(wire.grids === undefined ? {} : { grids: wire.grids }),
    ...(wire.levels === undefined ? {} : { levels: wire.levels }),
    ...(wire.productStructure === undefined
      ? {}
      : { productStructureWire: wire.productStructure }),
    ...(wire.elementData === undefined
      ? {}
      : { elementData: wire.elementData }),
    ...(wire.renderData === undefined
      ? {}
      : { renderData: rebindRenderData(wire.renderData) }),
    ...(wire.metadata === undefined
      ? {}
      : { metadata: rebindMetadataFromWire(wire.metadata) }),
  })
}

