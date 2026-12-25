import { decodeValue } from './decode-value.js'
import { IfcStaleRevisionError, IfcInvalidArgumentError } from '../errors.js'
import type { IfcModelAccess } from './model.js'
import type {
  IfcEntity,
  IfcEntitySelection,
  IfcEntityStore,
} from './entities.types.js'
import type { IfcValue } from './values.types.js'
import { toExpressID, toSafeNumber } from './values.js'

export type {
  IfcEntity,
  IfcEntitySelection,
  IfcEntityStore,
} from './entities.types.js'

export function createEntityStore(model: IfcModelAccess): IfcEntityStore {
  return {
    get(expressID) {
      model.assertReadable('entities.get()')
      return entityAt(
        model,
        model.entityIndexForExpressID(toExpressID(expressID)),
      )
    },
    at(entityIndex) {
      model.assertReadable('entities.at()')
      if (
        !Number.isSafeInteger(entityIndex) ||
        entityIndex < 0 ||
        entityIndex >= (model.getSlotHighWater?.() ?? model.getEntityCount())
      ) {
        return undefined
      }
      if (model.isLiveAt?.(entityIndex) === false) return undefined
      return new EntityView(model, entityIndex)
    },
    byGuid(guid) {
      model.assertReadable('entities.byGuid()')
      if (guid.length === 0) {
        throw new IfcInvalidArgumentError('guid must not be empty')
      }
      return entityAt(model, model.entityIndexForGuid(guid))
    },
    byType(type, options = {}) {
      model.assertReadable('entities.byType()')
      if (type.length === 0) {
        throw new IfcInvalidArgumentError('type must not be empty')
      }
      const includeSubtypes = options.includeSubtypes ?? false
      const typeID = model.typeIDForName(type)
      if (includeSubtypes) {
        model.assertSubtypeQueriesSupported(typeID)
      }
      return createEntitySelection(
        model,
        typeID,
        includeSubtypes,
      )
    },
    expressIDs() {
      model.assertReadable('entities.expressIDs()')
      const liveCount = model.getEntityCount()
      const limit = model.getSlotHighWater?.() ?? liveCount
      let ids: Uint32Array | BigUint64Array = new Uint32Array(liveCount)
      let i = 0
      for (let slot = 0; slot < limit; slot++) {
        if (model.isLiveAt?.(slot) === false) continue
        const id = model.expressIDAt(slot)
        if (id > 0xffffffffn && ids instanceof Uint32Array) ids = BigUint64Array.from(ids, BigInt)
        if (ids instanceof Uint32Array) ids[i++] = Number(id)
        else ids[i++] = id
      }
      return i === ids.length ? ids : ids.subarray(0, i)
    },
    *[Symbol.iterator]() {
      model.assertReadable('entities iteration')
      const generation = model.getReadGeneration?.() ?? 0
      const check = () => {
        model.assertReadable('entities iteration')
        if ((model.getReadGeneration?.() ?? 0) !== generation) {
          throw new IfcStaleRevisionError('entity iteration belongs to an older revision.')
        }
      }
      const limit = model.getSlotHighWater?.() ?? model.getEntityCount()
      for (let slot = 0; slot < limit; slot++) {
        check()
        if (model.isLiveAt?.(slot) === false) continue
        yield new EntityView(model, slot)
      }
      check()
    },
  }
}

function entityAt(model: IfcModelAccess, entityIndex: number | undefined) {
  return entityIndex === undefined ? undefined : new EntityView(model, entityIndex)
}

function selectionEnded(): never {
  throw new IfcInvalidArgumentError(
    'WASM type selection ended before its declared count',
  )
}

function createEntitySelection(
  model: IfcModelAccess,
  typeID: number | undefined,
  includeSubtypes: boolean,
): IfcEntitySelection {
  const generation = model.getReadGeneration?.() ?? 0
  const check = (operation: string) => {
    model.assertReadable(operation)
    if ((model.getReadGeneration?.() ?? 0) !== generation) throw new IfcStaleRevisionError('entity selection belongs to an older revision.')
  }
  // The count always comes from WASM, so getCount() never builds the lazy
  // JS-owned type index. Unedited models take rows from that index on first
  // row access; edited models (and modules without borrowed base rows) scan
  // in WASM.
  // Membership tests only need a type check. Counting an edited selection
  // can visit every appended row, so defer it until the size is needed.
  let size: number | undefined
  const getCount = () => size ??= typeID === undefined ? 0 : model.typeSelectionCount(typeID, includeSubtypes)

  // Present base types this selection matches: `null` until first row access,
  // `undefined` once resolved to the WASM scan.
  let types: readonly number[] | undefined | null = typeID === undefined ? undefined : null
  // Indexed rows retained for random access, copied out of the model's index
  // so a stale selection never pins it.
  let rows: Uint32Array | undefined
  // WASM scan results, cached only on random access. Streaming iteration keeps
  // its constant-memory behavior.
  let scannedRows: Uint32Array | undefined
  let scanned = 0
  let scan: Iterator<number> | undefined

  /** Indexed rows, borrowed from the model unless `retain` copies them. */
  const indexedRows = (retain: boolean) => {
    if (rows !== undefined) return rows
    if (types === null) types = model.baseSelectionTypes(typeID!, includeSubtypes)
    if (types === undefined) return undefined
    const found = model.baseRows(types)
    if (found === undefined) return undefined
    if (found.length !== getCount()) selectionEnded()
    if (!retain) return found
    // One type borrows a bucket of the index; several are already fresh.
    return rows = types.length === 1 ? found.slice() : found
  }

  /** WASM-scanned rows in order, failing if the scan ends before `count`. */
  function* scanRows(operation: string): Generator<number> {
    const count = getCount()
    let from = 0
    for (let i = 0; i < count; i++) {
      check(operation)
      const row = model.nextEntityMatchingType(typeID!, includeSubtypes, from)
      if (row === undefined) selectionEnded()
      yield row
      from = row + 1
    }
  }

  return {
    getCount() {
      check('entity selection getCount()')
      return getCount()
    },
    has(expressID) {
      check('entity selection has()')
      const normalized = toExpressID(expressID)
      if (typeID === undefined) return false
      const index = model.entityIndexForExpressID(normalized)
      if (index === undefined) return false
      const instanceTypeID = model.typeIDAt(index)
      return includeSubtypes
        ? model.typeIsA(instanceTypeID, typeID)
        : instanceTypeID === typeID
    },
    at(index) {
      check('entity selection at()')
      const count = getCount()
      if (!Number.isSafeInteger(index) || index < 0 || index >= count) {
        throw new IfcInvalidArgumentError(
          `selection index ${index} is outside 0..${count - 1}`,
        )
      }
      const indexed = indexedRows(true)
      if (indexed !== undefined) return new EntityView(model, indexed[index]!)
      scannedRows ??= new Uint32Array(count)
      scan ??= scanRows('entity selection at()')
      while (scanned <= index) {
        // A failed scan must keep failing on retry, never expose row 0.
        const next = scan.next()
        if (next.done === true) selectionEnded()
        scannedRows[scanned] = next.value
        scanned++
      }
      return new EntityView(model, scannedRows[index]!)
    },
    expressIDs() {
      check('entity selection expressIDs()')
      const indexed = indexedRows(false)
      if (indexed === undefined) return collectExpressIDs(model, getCount(), scanRows('entity selection expressIDs()'))
      return model.baseExpressIDs(indexed) ?? collectExpressIDs(model, indexed.length, indexed)
    },
    *[Symbol.iterator]() {
      check('entity selection iteration')
      const indexed = indexedRows(false)
      if (indexed === undefined) {
        for (const row of scanRows('entity selection iteration')) yield new EntityView(model, row)
      } else {
        for (let i = 0; i < indexed.length; i++) {
          check('entity selection iteration')
          yield new EntityView(model, indexed[i]!)
        }
      }
      check('entity selection iteration')
    },
  }
}

/**
 * Express IDs of `rows` as a `Uint32Array`, upgraded to a `BigUint64Array`
 * only when an ID exceeds u32.
 */
function collectExpressIDs(model: IfcModelAccess, count: number, rows: Iterable<number>) {
  let ids: Uint32Array | BigUint64Array = new Uint32Array(count)
  let i = 0
  for (const row of rows) {
    const id = model.expressIDAt(row)
    if (id > 0xffffffffn && ids instanceof Uint32Array) ids = BigUint64Array.from(ids, BigInt)
    if (ids instanceof Uint32Array) ids[i++] = Number(id)
    else ids[i++] = id
  }
  return ids
}

/**
 * A lazy entity wrapper. Prototype methods keep per-entity cost to one small
 * object. Schema facts are cached only within this read generation: retained
 * wrappers fail after a transition or revision, before consulting their row.
 * TypeScript-private (not `#`) fields keep proxied wrappers (Vue, MobX) working.
 */
class EntityView implements IfcEntity {
  private readonly model: IfcModelAccess
  private readonly entityIndex: number
  private readonly generation: number
  private typeID: number | undefined
  private attributeCount: number | undefined

  constructor(model: IfcModelAccess, entityIndex: number) {
    this.model = model
    this.entityIndex = entityIndex
    this.generation = model.getReadGeneration?.() ?? 0
  }

  private check(operation: string) {
    this.model.assertReadable(operation)
    if ((this.model.getReadGeneration?.() ?? 0) !== this.generation) throw new IfcStaleRevisionError('entity belongs to an older revision.')
  }

  private type() {
    return this.typeID ??= this.model.typeIDAt(this.entityIndex)
  }

  /** Validated attribute position, after the stale-read check. */
  private attributeAt(indexOrName: number | string): number {
    this.check('entity.get()')
    const model = this.model
    if (typeof indexOrName === 'number') {
      const attributeCount = this.attributeCount ??= model.attributeCountAt(this.entityIndex)
      if (!Number.isSafeInteger(indexOrName) || indexOrName < 0 || indexOrName >= attributeCount) {
        throw new IfcInvalidArgumentError(`attribute index ${indexOrName} is out of range`)
      }
      return indexOrName
    }
    const typeID = this.type()
    const resolved = model.attributeIndex(typeID, indexOrName)
    if (resolved === undefined) {
      throw new IfcInvalidArgumentError(
        `unknown attribute "${indexOrName}" for ${model.typeName(typeID)}`,
      )
    }
    return resolved
  }

  private read(indexOrName: number | string): IfcValue {
    return decodeValue(this.model, this.entityIndex, this.attributeAt(indexOrName))
  }

  getEntityIndex() {
    this.check('entity.getEntityIndex()')
    return this.entityIndex
  }

  getExpressID() {
    this.check('entity.getExpressID()')
    return this.model.expressIDAt(this.entityIndex)
  }

  getTypeID() {
    this.check('entity.getTypeID()')
    return this.type()
  }

  getTypeName() {
    this.check('entity.getTypeName()')
    return this.model.typeName(this.type())
  }

  getAttributeCount() {
    this.check('entity.getAttributeCount()')
    return this.attributeCount ??= this.model.attributeCountAt(this.entityIndex)
  }

  get(indexOrName: number | string) {
    return this.read(indexOrName)
  }

  getString(indexOrName: number | string) {
    const index = this.attributeAt(indexOrName)
    // Scalars skip building a value object; aggregates decode fully so
    // malformed values still fail exactly as get() does.
    const text = this.model.stringAt(this.entityIndex, index)
    if (text !== undefined) return text ?? undefined
    const value = decodeValue(this.model, this.entityIndex, index)
    return value.kind === 'string' || value.kind === 'enum'
      ? value.value
      : undefined
  }

  getInteger(indexOrName: number | string) {
    const value = this.read(indexOrName)
    return value.kind === 'integer' ? value.value : undefined
  }

  getNumber(indexOrName: number | string) {
    const value = this.read(indexOrName)
    if (value.kind === 'real') return value.value
    if (value.kind === 'integer') {
      return toSafeNumber(
        value.value,
        `${this.model.typeName(this.type())}.${String(indexOrName)}`,
      )
    }
    return undefined
  }

  getRef(indexOrName: number | string) {
    const value = this.read(indexOrName)
    if (value.kind !== 'ref') return undefined
    const index =
      value.entityIndex ?? this.model.entityIndexForExpressID(value.expressID)
    return entityAt(this.model, index)
  }

  rawLine() {
    this.check('entity.rawLine()')
    return this.model.rawLineAt(this.entityIndex)
  }
}
