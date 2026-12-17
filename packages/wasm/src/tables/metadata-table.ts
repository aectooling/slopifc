import { IfcAbiError } from '../errors.js'
import type { SealedMemory } from '../abi/memory-views.js'
import { isAbsent, readPooledString } from '../abi/memory-views.js'
import {
  COLUMN_KIND_INTEGER,
  COLUMN_KIND_NUMBER,
  COLUMN_KIND_REF,
  COLUMN_KIND_UTF8,
  readMetadataDescriptor,
} from '../abi/raw-api.js'
import type { IfcMetadataColumn, IfcMetadataTable } from './metadata-table.types.js'

export type {
  IfcIntegerColumn,
  IfcMetadataColumn,
  IfcMetadataTable,
  IfcNumberColumn,
  IfcRefColumn,
  IfcUtf8Column,
} from './metadata-table.types.js'

const poolDecoder = new TextDecoder()
// Whole-pool decoding stays far below V8's maximum string length.
const POOL_DECODE_MAX = 64 * 1024 * 1024
// Single-cell reads stay proportional to the cell; scans switch to the pool.
const POOL_DECODE_AFTER_READS = 64

/** Decode a metadata descriptor into borrowed public views. */
export function createMetadataTable(
  memory: SealedMemory,
  descriptorPtr: number,
): IfcMetadataTable {
  const d = readMetadataDescriptor(memory.buffer, descriptorPtr)
  const rows = d.rowCount

  const columns = new Map<string, IfcMetadataColumn>()
  const columnNames: string[] = []

  d.columns.forEach((raw, i) => {
    const what = `metadata column ${i}`
    const nameBytes = memory.view('u8', raw.name, `${what}.name`)
    const name = new TextDecoder().decode(nameBytes)
    if (name === '') {
      throw new IfcAbiError(`${what}: empty column name`)
    }
    if (columns.has(name)) {
      throw new IfcAbiError(`duplicate metadata column "${name}"`)
    }
    const present = memory.view('u8', raw.present, `${what}.present`, rows)
    if (present.some((value) => value !== 0 && value !== 1)) {
      throw new IfcAbiError(`${what}.present contains a value other than 0 or 1`)
    }

    let column: IfcMetadataColumn
    switch (raw.kind) {
      case COLUMN_KIND_NUMBER:
        if (!isAbsent(raw.aux0)) {
          throw new IfcAbiError(`${what}.aux0 must be absent for number columns`)
        }
        column = {
          kind: 'number',
          present,
          values: memory.view('f64', raw.values, `${what}.values`, rows),
        }
        break
      case COLUMN_KIND_INTEGER:
        if (!isAbsent(raw.aux0)) {
          throw new IfcAbiError(`${what}.aux0 must be absent for integer columns`)
        }
        column = {
          kind: 'integer',
          present,
          values: memory.view('i64', raw.values, `${what}.values`, rows),
        }
        break
      case COLUMN_KIND_REF:
        column = {
          kind: 'ref',
          present,
          expressIDs: memory.view('u64', raw.values, `${what}.expressIDs`, rows),
          entityIndices: memory.view(
            'u32',
            raw.aux0,
            `${what}.entityIndices`,
            rows,
          ),
        }
        break
      case COLUMN_KIND_UTF8: {
        const data = memory.view('u8', raw.values, `${what}.data`)
        const offsets = memory.view('u32', raw.aux0, `${what}.offsets`, rows + 1)
        for (let offsetIndex = 0; offsetIndex < rows; offsetIndex += 1) {
          if (offsets[offsetIndex]! > offsets[offsetIndex + 1]!) {
            throw new IfcAbiError(`${what}.offsets must be non-decreasing`)
          }
        }
        if (offsets[rows] !== data.length) {
          throw new IfcAbiError(
            `${what}.offsets must end at the UTF-8 pool length`,
          )
        }
        // After a few reads, decode the pool once. A decoded length equal to
        // the byte length means every byte became one UTF-16 unit (ASCII, or
        // a lone invalid byte as U+FFFD), so byte offsets are string offsets
        // and no sequence spans a row boundary. Sparse callers, other pools
        // (and huge ones) decode per row, as invalid UTF-8 must not merge
        // across row boundaries.
        let pool: string | undefined
        let poolChecked = false
        let reads = 0
        column = {
          kind: 'utf8',
          present,
          data,
          offsets,
          get(index) {
            memory.assertUsable()
            if (index < 0 || index >= rows || present[index] !== 1) {
              return undefined
            }
            if (!poolChecked && ++reads > POOL_DECODE_AFTER_READS) {
              poolChecked = true
              if (data.byteLength <= POOL_DECODE_MAX) {
                const decoded = poolDecoder.decode(data)
                if (decoded.length === data.byteLength) pool = decoded
              }
            }
            return pool === undefined
              ? readPooledString(data, offsets, index)
              : pool.substring(offsets[index]!, offsets[index + 1]!)
          },
        }
        break
      }
      /* c8 ignore next 2 -- readMetadataDescriptor already rejects other kinds */
      default:
        throw new IfcAbiError(`${what}: unknown column kind ${raw.kind}`)
    }

    columns.set(name, column)
    columnNames.push(name)
  })

  return {
    count: rows,
    entityIndices: memory.view('u32', d.entityIndices, 'entityIndices', rows),
    expressIDs: memory.view('u64', d.expressIDs, 'expressIDs', rows),
    typeIDs: memory.view('u16', d.typeIDs, 'typeIDs', rows),
    columnNames,
    column(name) {
      memory.assertUsable()
      return columns.get(name)
    },
  }
}
