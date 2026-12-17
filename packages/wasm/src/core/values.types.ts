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
  | { kind: 'string'; value: string }
  | { kind: 'enum'; value: string }
  | { kind: 'ref'; expressID: bigint; entityIndex?: number }
  | { kind: 'list'; values: readonly IfcValue[] }
  | { kind: 'typed'; typeName: string; values: readonly IfcValue[] }
  | { kind: 'binary'; value: Uint8Array; bitLength: number }
