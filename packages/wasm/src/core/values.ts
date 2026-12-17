import { IfcIntegerRangeError } from '../errors.js'

export type { IfcValue } from './values.types.js'

/** The `entityIndex` sentinel for a present but unresolvable reference. */
export const UNRESOLVED_ENTITY_INDEX = 0xffffffff

const MAX_SAFE = BigInt(Number.MAX_SAFE_INTEGER)
const MIN_SAFE = BigInt(Number.MIN_SAFE_INTEGER)
const MAX_U64 = 0xffff_ffff_ffff_ffffn

/**
 * Convert a 64-bit IFC integer to a JavaScript `number`.
 *
 * Throws {@link IfcIntegerRangeError} rather than losing precision, which is
 * why the lossless getter returns `bigint`.
 */
export function toSafeNumber(value: bigint, what = 'integer'): number {
  if (value > MAX_SAFE || value < MIN_SAFE) {
    throw new IfcIntegerRangeError(
      `${what} ${value} is outside JavaScript's safe integer range`,
    )
  }
  return Number(value)
}

/**
 * Normalise a user-supplied Express ID.
 *
 * Numeric input is accepted only when it is a non-negative safe integer; every
 * other numeric input throws instead of silently rounding.
 */
export function toExpressID(id: bigint | number): bigint {
  if (typeof id === 'bigint') {
    if (id < 0n || id > MAX_U64) {
      throw new IfcIntegerRangeError(
        `express ID ${id} must be in the unsigned 64-bit range`,
      )
    }
    return id
  }
  if (!Number.isSafeInteger(id) || id < 0) {
    throw new IfcIntegerRangeError(
      `express ID ${id} must be a non-negative safe integer; pass a bigint instead`,
    )
  }
  return BigInt(id)
}
