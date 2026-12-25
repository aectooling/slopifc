/**
 * A decoded IFC attribute value.
 *
 * STEP-formatted strings are deliberately not the primary representation: the
 * package returns typed values so consumers never re-parse the exchange syntax.
 */
export type IfcValue =
  | { kind: 'omitted' }
  | { kind: 'derived' }
  | { kind: 'integer'; value: bigint }
  | { kind: 'real'; value: number }
  | {
      kind: 'string'
      value: string
      /** Present and `true` when the decoded STEP string bytes were not valid UTF-8 and `value` contains lossy `U+FFFD` replacements. */
      invalidUtf8?: true
      /** Caller-owned decoded STEP bytes when `invalidUtf8` is `true`, so callers can decode with the file's legacy encoding. */
      rawBytes?: Uint8Array
    }
  | { kind: 'enum'; value: string }
  | { kind: 'ref'; expressID: bigint; entityIndex?: number }
  | { kind: 'list'; values: readonly IfcValue[] }
  | { kind: 'typed'; typeName: string; values: readonly IfcValue[] }
  | { kind: 'binary'; value: Uint8Array; bitLength: number }
