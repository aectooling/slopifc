import { IfcAbiError, IfcParseError } from '../errors.js'
import {
  VALUE_KIND_DERIVED,
  VALUE_KIND_ENUM,
  VALUE_KIND_INTEGER,
  VALUE_KIND_LIST,
  VALUE_KIND_OMITTED,
  VALUE_KIND_REAL,
  VALUE_KIND_REF,
  VALUE_KIND_STRING,
  VALUE_KIND_TYPED,
  VALUE_KIND_BINARY,
  type RawValueDescriptor,
} from '../abi/raw-api.js'
import type { IfcValue } from './values.types.js'

/** Decode an attribute using one forward token stream, including nested values. */
export function decodeValue(
  model: {
    valueAt(entityIndex: number, path: readonly number[]): RawValueDescriptor
    valueTokensAt(entityIndex: number, attributeIndex: number): Iterable<RawValueDescriptor>
  },
  entityIndex: number,
  attributeIndex: number,
): IfcValue {
  // Keep scalar reads on the existing single-call path. Only aggregates need
  // a stream; the one initial aggregate scan remains linear in source size.
  const initial = model.valueAt(entityIndex, [attributeIndex])
  if (initial.kind !== VALUE_KIND_LIST && initial.kind !== VALUE_KIND_TYPED) {
    return decodeToken(initial)
  }
  // Coordinates and short scalar wrappers need only the original n+1 calls.
  // Native validation bounds the whole flat value, not just its child count;
  // nested/long values always keep the forward-only path below.
  if (initial.smallFlatAggregate) {
    const values: IfcValue[] = []
    for (let i = 0; i < initial.childCount; i++) {
      values.push(decodeToken(model.valueAt(entityIndex, [attributeIndex, i])))
    }
    return initial.kind === VALUE_KIND_LIST
      ? { kind: 'list', values }
      : { kind: 'typed', typeName: initial.text, values }
  }
  // The native token stream forwards source tokens without checking their
  // structure, so a malformed sequence here is malformed IFC input.
  const stack: { values: IfcValue[]; expectValue: boolean }[] = []
  let root: IfcValue | undefined
  for (const raw of model.valueTokensAt(entityIndex, attributeIndex)) {
    const parent = stack.at(-1)
    if (raw.kind === 10) {
      if (parent === undefined || (parent.expectValue && parent.values.length !== 0)) {
        throw new IfcParseError('malformed aggregate: unexpected closing parenthesis')
      }
      stack.pop()
      continue
    }
    if (raw.kind === 11) {
      if (parent === undefined || parent.expectValue) {
        throw new IfcParseError('malformed aggregate: unexpected comma')
      }
      parent.expectValue = true
      continue
    }
    if (parent !== undefined ? !parent.expectValue : root !== undefined) {
      throw new IfcParseError('malformed aggregate: missing comma between values')
    }
    const value = decodeToken(raw)
    if (parent === undefined) root = value
    else {
      parent.values.push(value)
      parent.expectValue = false
    }
    if (value.kind === 'list' || value.kind === 'typed') {
      stack.push({ values: value.values as IfcValue[], expectValue: true })
    }
  }
  if (root === undefined || stack.length !== 0) {
    throw new IfcParseError('malformed aggregate: value ends before its closing parenthesis')
  }
  return root
}

function decodeToken(raw: RawValueDescriptor): IfcValue {
  switch (raw.kind) {
    case VALUE_KIND_OMITTED:
      return { kind: 'omitted' }
    case VALUE_KIND_DERIVED:
      return { kind: 'derived' }
    case VALUE_KIND_INTEGER:
      return { kind: 'integer', value: raw.integer }
    case VALUE_KIND_REAL:
      return { kind: 'real', value: raw.real }
    case VALUE_KIND_STRING:
      return raw.invalidUtf8
        ? { kind: 'string', value: raw.text, invalidUtf8: true, rawBytes: raw.rawBytes! }
        : { kind: 'string', value: raw.text }
    case VALUE_KIND_ENUM:
      return { kind: 'enum', value: raw.text }
    case VALUE_KIND_REF:
      return {
        kind: 'ref',
        expressID: raw.expressID,
        ...(raw.entityIndex === undefined
          ? {}
          : { entityIndex: raw.entityIndex }),
      }
    case VALUE_KIND_LIST:
      return {
        kind: 'list',
        values: [],
      }
    case VALUE_KIND_TYPED:
      return {
        kind: 'typed',
        typeName: raw.text,
        values: [],
      }
    case VALUE_KIND_BINARY:
      return { kind: 'binary', value: raw.binary, bitLength: raw.bitLength }
    default:
      throw new IfcAbiError(`unknown lazy value kind ${raw.kind}`)
  }
}
