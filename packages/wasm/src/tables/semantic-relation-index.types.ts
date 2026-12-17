export type IfcSemanticEdgeKind =
  | 'property-definition'
  | 'quantity-definition'
  | 'material-assignment'
  | 'type-assignment'
  | 'spatial-container'
  | 'aggregate-parent'

/** A zero-copy slice of one subject's sorted semantic edges. */
export interface IfcSemanticEdgeRange {
  readonly count: number
  readonly targetEntityIndices: Uint32Array
  /** ABI edge-kind codes. Use {@link kindAt} to read the public string kind. */
  readonly edgeKindCodes: Uint8Array
  kindAt(index: number): IfcSemanticEdgeKind | undefined
  /** Return the contiguous subrange for `kind` without copying edge data. */
  edgesOfKind(kind: IfcSemanticEdgeKind): IfcSemanticEdgeRange | undefined
  /** Visit matching targets without creating a filtered range or array. */
  forEachTargetOfKind(
    kind: IfcSemanticEdgeKind,
    visit: (targetEntityIndex: number) => void,
  ): void
}

/**
 * Sparse semantic relationships keyed by dense model entity index.
 *
 * Every column and returned edge range borrows sealed WASM memory. Disposing
 * the prepared model detaches the arrays and makes query methods throw.
 */
export interface IfcSemanticRelationIndex {
  readonly featureFlags: number
  readonly subjectCount: number
  readonly edgeCount: number
  /** Relationships skipped in tolerant mode because their required subject aggregate was `$`. */
  readonly skippedOmittedSubjectCount: number
  readonly subjectEntityIndices: Uint32Array
  /** `subjectCount + 1` offsets into the parallel edge columns. */
  readonly edgeOffsets: Uint32Array
  readonly targetEntityIndices: Uint32Array
  readonly edgeKindCodes: Uint8Array
  edgesForEntityIndex(entityIndex: number): IfcSemanticEdgeRange | undefined
}
