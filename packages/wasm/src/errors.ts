import type { ParserWorkerResponse } from './snapshot/parser-worker-protocol.js'

const sentence = (text: string): string => /[.!?]$/.test(text.trim()) ? text.trim() : `${text.trim()}.`
const invalidReasons = new WeakMap<IfcError, { reason: string; recovery?: string }>()

/** Stable edit failure codes. Branch on these values, never on message text. */
export type IfcEditErrorCode =
  | 'unknown_entity' | 'wrong_value_kind' | 'required_attribute' | 'derived_attribute'
  | 'arity' | 'attribute_index' | 'missing_reference' | 'entity_referenced' | 'property_not_in_set' | 'duplicate_set_name'
  | 'unnamed_inherited_set' | 'property_type_change' | 'out_of_memory'
  | 'product_not_owner' | 'inherited_property_set' | 'type_not_owner' | 'required_inverse'
  | 'wrong_entity_type' | 'owner_history_required'
  | 'duplicate_property' | 'ambiguous_occurrence_set' | 'entity_not_editable'
  | 'invalid_value' | 'invalid_property_request' | 'invalid_property_graph'
  | 'invalid_owner_history' | 'empty_products' | 'duplicate_product' | 'empty_properties'
  | 'empty_types' | 'duplicate_type'
  | 'duplicate_global_id' | 'insufficient_entropy' | 'missing_entropy' | 'string_too_long' | 'resource_limit'
  | 'invalid_state' | 'closed_model' | 'stale_revision' | 'invalid_entity_id'
  | 'attribute_not_found' | 'identity_attribute' | 'structural_attribute' | 'duplicate_attribute' | 'ambiguous_selection'
  | 'property_not_found' | 'invalid_argument' | 'internal_error'
  | 'invalid_columns' | 'invalid_direction' | 'invalid_placement' | 'invalid_profile' | 'invalid_sweep'
  | 'revolution_axis_clearance' | 'invalid_units' | 'invalid_body_context' | 'invalid_representation'
  | 'invalid_container' | 'invalid_mapping_scale'
  | 'not_a_wall' | 'mesh_host' | 'clipped_solid' | 'mapped_representation'
  | 'non_rectangular_profile' | 'non_vertical_extrusion' | 'unsupported_placement' | 'unsupported_window_frame'
  | 'not_a_storey' | 'not_a_grid' | 'not_a_slab' | 'not_a_door' | 'not_a_space' | 'not_a_roof' | 'not_a_curtain_wall' | 'empty_grid_axes' | 'duplicate_grid_axis_tag' | 'unsupported_grid_axis' | 'unsupported_door_frame' | 'invalid_roof_pitch' | 'material_layer_set_thickness_locked'
  | 'same_wall_join'
  | 'cross_storey_join'
  | 'disjoint_wall_elevation'
  | 'parallel_or_collinear_walls'
  | 'acute_wall_join'
  | 'walls_do_not_meet'
  | 'ambiguous_wall_junction'
  | 'invalid_join_geometry'
  | 'join_clips_opening'
  | 'join_collapses_wall'
  | 'not_a_gable_roof'
  | 'wall_outside_roof_footprint'
  | 'wall_below_roof'
  | 'clip_erases_wall'
  | 'opening_intersects_roof_clip'
  | 'point_inside_wall'
  | 'open_room_boundary'
  | 'degenerate_room_boundary'
  | 'room_boundary_too_complex'
  | 'not_a_window' | 'missing_opening' | 'opening_out_of_bounds' | 'overlapping_opening'
  | 'ambiguous_parent' | 'missing_parent' | 'missing_model_context' | 'ambiguous_model_context'
  | 'missing_body_context' | 'ambiguous_body_context' | 'ambiguous_axis_context' | 'unresolved_length_unit'
  | 'ambiguous_length_unit' | 'cyclic_aggregation' | 'invalid_dimensions' | 'invalid_colour'
  | 'product_has_openings' | 'unsupported_byog_class' | 'missing_body' | 'unsupported_body' | 'ambiguous_body' | 'ambiguous_host'
  | 'invalid_topology' | 'invalid_brep_geometry' | 'brep_encoding_unavailable'

/** One live entity blocking a delete. The first matching reference supplies the target and slot. */
export interface IfcDeleteReferrer {
  entityId: bigint
  /** Entity type, or the first component's name for a complex entity. */
  entityType: string
  referencedId: bigint
  /** Zero-based top-level STEP attribute containing the reference, when available. */
  attributeIndex?: number
}

/** Context is owned and survives worker transport and model disposal. */
export interface IfcEditErrorDetails {
  /** Zero-based failing attribute/property/relationship request; for addPropertySet, the properties index. Absent for batch-wide failures. */
  requestIndex?: number | undefined
  productIndex?: number | undefined
  expectedRevision?: bigint | undefined
  currentRevision?: bigint | undefined
  entityId?: bigint | undefined
  entityType?: string | undefined
  /** Required IFC entity type (wrong_entity_type), or scalar wrapper (invalid_value).
   * entityType remains the actual target entity type. */
  expectedType?: string | undefined
  attributeName?: string | undefined
  attributeIndex?: number | undefined
  requestedAttributeName?: string | undefined
  requestedAttributeIndex?: number | undefined
  requiredRandomBytes?: number | undefined
  expectedKind?: string | undefined
  receivedKind?: string | undefined
  referencedId?: bigint | undefined
  /** Up to 64 (live referrer, blocked target) pairs, in model slot order. A referrer
   * naming several targets appears once per target, in the order of its first tokens. */
  referrers?: readonly IfcDeleteReferrer[] | undefined
  /** Total (live referrer, blocked target) pairs blocking the delete. */
  referrerCount?: number | undefined
  recordArity?: number | undefined
  schemaArity?: number | undefined
  propertyId?: bigint | undefined
  propertySetId?: bigint | undefined
  propertyName?: string | undefined
  setName?: string | undefined
  /** Builder refusals: the input column, such as `placements.axes`. requestIndex is the row. */
  column?: string | undefined
  /** Polyline ring refusals: the ring's index into `ringOffsets` across the whole batch.
   * The row's outline is ring `profileRingOffsets[requestIndex]`; later rings are its voids. */
  ringIndex?: number | undefined
  /** Zero-based row of the analytic B-rep table named by column. */
  tableRow?: number | undefined
}

/** Host edit validation with a specific recovery and owned diagnostics. */
export function namedEditError(code: IfcEditErrorCode, message: string, details: IfcEditErrorDetails, recovery: string): never {
  const error = code === 'stale_revision' ? new IfcStaleRevisionError(message) : new IfcInvalidArgumentError(`${sentence(message)} Recovery: ${recovery}`)
  Object.assign(error, details, { code })
  throw error
}

/** Attach host request context without replacing the core's more precise fields. */
export function editErrorContext(error: unknown, details: IfcEditErrorDetails): never {
  if (error instanceof IfcError) {
    for (const [key, value] of Object.entries(details)) {
      if (value !== undefined && error[key as keyof IfcEditErrorDetails] === undefined) Object.assign(error, { [key]: value })
    }
    formatEditMessage(error)
    if (error.code === 'invalid_value' && !builderErrors.has(error)) {
      let diagnostic = invalidReasons.get(error)
      if (!diagnostic) {
        const [reason, recovery] = error.message.split(/\s+Recovery:\s*/)
        diagnostic = { reason: reason!.replace(/^Cannot edit [^:]+:\s*/, ''), ...(recovery ? { recovery } : {}) }
        invalidReasons.set(error, diagnostic)
      }
      const target = [error.entityType, error.entityId === undefined ? undefined : `#${error.entityId}`, error.propertyName ?? error.attributeName].filter(Boolean).join(' ')
      const kind = error.expectedKind?.toLowerCase() ?? ''
      const reason = /integer values must be bigint/i.test(diagnostic.reason) && ['string', 'real', 'enum'].includes(kind) ? 'value has the wrong kind for this field' : diagnostic.reason
      const fix = kind === 'string' ? 'Enter text.'
        : /integer|bigint/.test(kind) ? 'Pass a whole-number bigint, for example 2n.'
        : /real|number|measure/.test(kind) || /non.?finite/i.test(reason) ? 'Enter a finite number; NaN and Infinity are not allowed.'
        : /enum/.test(kind) ? `Choose a declared ${error.expectedType ?? 'IFC'} enumeration value.`
        : 'Correct the invalid encoding using the documented IFC value type.'
      error.message = `Cannot edit ${target || 'value'}${error.expectedType ?? error.expectedKind ? ` (expected ${error.expectedType ?? error.expectedKind})` : ''}: ${sentence(reason)} Recovery: ${diagnostic.recovery ?? fix}`
    }
    if (!error.message.includes('Recovery:') && !/\b(?:Use |Supply |Re-read |Read .*retry|Choose |save again|Open a )/.test(error.message)) error.message = `${sentence(error.message)} ${editRecovery(error.code)}`
    error.message = error.message.replace(/([^.?!\s])\s+Recovery:/, '$1. Recovery:')
  }
  throw error
}

/** Deferred checks identify an edited entity/attribute. Its final staged write
 * is the request that supplied the committed value; batch-wide errors stay unassigned. */
export function attributeBatchFailure(error: unknown, edits: readonly { expressID: number | bigint; attribute: number }[]): never {
  if (error instanceof IfcError && error.requestIndex === undefined && error.entityId !== undefined && error.attributeIndex !== undefined) {
    for (let i = edits.length - 1; i >= 0; i--) {
      const edit = edits[i]!
      if (BigInt(edit.expressID) === error.entityId && edit.attribute === error.attributeIndex) return editErrorContext(error, { requestIndex: i })
    }
  }
  throw error
}

// Exported internally so the cross-language contract test enumerates every
// Zig reason, rather than merely exercising the reasons it already knows.
export const EDIT_REASONS: Readonly<Record<string, IfcEditErrorCode>> = {
  InvalidMeshColumns: 'invalid_value',
  InvalidMeshOffsets: 'invalid_value',
  InvalidMeshIndex: 'invalid_value',
  MeshRequiresSchema: 'invalid_value',
  BulkTransaction: 'invalid_state',
  // Columnar builders (swept solids, products, mapped items).
  InvalidSweptSolidColumns: 'invalid_columns', InvalidProductColumns: 'invalid_columns', InvalidProductNameColumns: 'invalid_columns',
  InvalidMappedItemColumns: 'invalid_columns', InvalidPlacementColumns: 'invalid_columns', InvalidEntropyColumns: 'invalid_columns',
  InvalidColumns: 'invalid_columns',
  ...Object.fromEntries([
    'BrepIndexOutOfRange', 'BrepEmptyChildren', 'BrepOpenSolid', 'BrepMultipleOuterBounds',
    'BrepDisconnectedShell', 'BrepUnusedRow', 'BrepUnpairedEdge', 'BrepLoopDiscontinuous',
    'BrepSharedShellEdge', 'BrepEdgeOrientation', 'BrepTooFewPolyLoopPoints',
    'BrepMissingOuterBound', 'BrepRepeatedPolyLoopVertex', 'BrepRepeatedPolyLoopPoint',
    'BrepCoincidentPolyLoopEndpoints',
  ].map(reason => [reason, 'invalid_topology' as const])),
  InvalidBrepGeometry: 'invalid_brep_geometry', BrepEncodingUnavailable: 'brep_encoding_unavailable',
  InvalidDirection: 'invalid_direction', InvalidPlacementAxes: 'invalid_placement', InvalidProfileParameters: 'invalid_profile',
  // Polyline profiles with voids.
  InvalidProfileRingColumns: 'invalid_columns',
  DegenerateProfileRing: 'invalid_profile', SelfIntersectingProfileRing: 'invalid_profile', ProfileVoidIntersectsOuter: 'invalid_profile',
  ProfileVoidOutsideOuter: 'invalid_profile', ProfileVoidsIntersect: 'invalid_profile', ProfileTooComplex: 'invalid_profile',
  ProfileCoordinateOutOfRange: 'invalid_profile', RevolvedProfileVoidsUnsupported: 'invalid_sweep', InvalidProfileLengthUnit: 'invalid_units',
  InvalidExtrusionDirection: 'invalid_sweep', InvalidExtrusionDepth: 'invalid_sweep', InvalidRevolutionAxis: 'invalid_sweep', InvalidRevolutionAngle: 'invalid_sweep',
  RevolutionAxisIntersectsProfile: 'revolution_axis_clearance', RevolutionAxisTooCloseToProfile: 'revolution_axis_clearance',
  InvalidRevolutionAngleUnit: 'invalid_units', InvalidRevolutionLengthUnit: 'invalid_units',
  InvalidBodyContext: 'invalid_body_context',
  ProductHasOpenings: 'product_has_openings', UnsupportedByogClass: 'unsupported_byog_class',
  MissingEntity: 'unknown_entity', MissingAttribute: 'attribute_index', UnsupportedBimOperation: 'invalid_argument',
  NotAWall: 'not_a_wall', MeshHost: 'mesh_host', ClippedSolid: 'clipped_solid',
  MappedRepresentation: 'mapped_representation', NonRectangularProfile: 'non_rectangular_profile', NonVerticalExtrusion: 'non_vertical_extrusion',
  NotAStorey: 'not_a_storey',
  NotAGrid: 'not_a_grid',
  NotASlab: 'not_a_slab',
  NotADoor: 'not_a_door',
  NotASpace: 'not_a_space',
  NotARoof: 'not_a_roof',
  SameWallJoin: 'same_wall_join',
  CrossStoreyJoin: 'cross_storey_join',
  DisjointWallElevation: 'disjoint_wall_elevation',
  ParallelOrCollinearWalls: 'parallel_or_collinear_walls',
  AcuteWallJoin: 'acute_wall_join',
  WallsDoNotMeet: 'walls_do_not_meet',
  AmbiguousWallJunction: 'ambiguous_wall_junction',
  InvalidJoinGeometry: 'invalid_join_geometry',
  JoinClipsOpening: 'join_clips_opening',
  JoinCollapsesWall: 'join_collapses_wall',
  NotAGableRoof: 'not_a_gable_roof',
  WallOutsideRoofFootprint: 'wall_outside_roof_footprint',
  WallBelowRoof: 'wall_below_roof',
  ClipErasesWall: 'clip_erases_wall',
  OpeningIntersectsRoofClip: 'opening_intersects_roof_clip',
  PointInsideWall: 'point_inside_wall',
  OpenRoomBoundary: 'open_room_boundary',
  DegenerateRoomBoundary: 'degenerate_room_boundary',
  RoomBoundaryTooComplex: 'room_boundary_too_complex',
  NotACurtainWall: 'not_a_curtain_wall',
  EmptyGridAxes: 'empty_grid_axes',
  DuplicateGridAxisTag: 'duplicate_grid_axis_tag',
  UnsupportedGridAxis: 'unsupported_grid_axis',
  UnsupportedDoorFrame: 'unsupported_door_frame',
  InvalidRoofPitch: 'invalid_roof_pitch',
  MaterialLayerSetThicknessLocked: 'material_layer_set_thickness_locked',
  UnsupportedPlacement: 'unsupported_placement', UnsupportedWindowFrame: 'unsupported_window_frame', NotAWindow: 'not_a_window',
  MissingOpening: 'missing_opening', OpeningOutOfBounds: 'opening_out_of_bounds', OverlappingOpening: 'overlapping_opening',
  AmbiguousParent: 'ambiguous_parent', MissingParent: 'missing_parent', MissingModelContext: 'missing_model_context',
  AmbiguousModelContext: 'ambiguous_model_context', MissingBodyContext: 'missing_body_context', AmbiguousBodyContext: 'ambiguous_body_context',
  AmbiguousAxisContext: 'ambiguous_axis_context', UnresolvedLengthUnit: 'unresolved_length_unit', AmbiguousLengthUnit: 'ambiguous_length_unit',
  CyclicAggregation: 'cyclic_aggregation', InvalidDimensions: 'invalid_dimensions', InvalidColour: 'invalid_colour',
  MissingBody: 'missing_body', UnsupportedBody: 'unsupported_body', AmbiguousBody: 'ambiguous_body',
  AmbiguousHost: 'ambiguous_host',
  EmptyRepresentation: 'invalid_representation', InvalidRepresentationItems: 'invalid_representation', DuplicateRepresentationItem: 'invalid_representation',
  InvalidRepresentationItem: 'invalid_representation', MixedRepresentationTypes: 'invalid_representation',
  InvalidContainer: 'invalid_container', InvalidContainerPlacement: 'invalid_container',
  InvalidMappingScale: 'invalid_mapping_scale', AuthoringRequiresSchema: 'invalid_state', UnsupportedAuthoringType: 'wrong_entity_type',
  missing_entity: 'unknown_entity', UnknownEntity: 'unknown_entity', InactiveEntity: 'unknown_entity',
  value_kind: 'wrong_value_kind', ExpectedTypedPropertyValue: 'wrong_value_kind',
  required_attribute: 'required_attribute', derived_required: 'derived_attribute', derived_forbidden: 'derived_attribute',
  argument_count: 'arity', attribute_index: 'attribute_index', missing_reference: 'missing_reference',
  EntityReferenced: 'entity_referenced',
  PropertyNotInSet: 'property_not_in_set',
  DuplicateOccurrenceSetName: 'duplicate_set_name', UnnamedInheritedPropertySet: 'unnamed_inherited_set',
  PropertyNotFound: 'property_not_found', property_type_change: 'property_type_change', RevisionChanged: 'stale_revision',
  TransactionActive: 'invalid_state', NoTransaction: 'invalid_state', OutOfMemory: 'out_of_memory',
  SchemaRequired: 'invalid_state',
  ProductDoesNotOwnSet: 'product_not_owner', product_not_owner: 'product_not_owner',
  InheritedPropertySet: 'inherited_property_set', inherited_property_set: 'inherited_property_set',
  TypeDoesNotOwnSet: 'type_not_owner', type_not_owner: 'type_not_owner',
  RequiredInverse: 'required_inverse', required_inverse: 'required_inverse',
  NotRelationshipMember: 'invalid_value',
  NotPropertySet: 'wrong_entity_type', NotSingleValue: 'wrong_entity_type', NotProduct: 'wrong_entity_type', NotTypeObject: 'wrong_entity_type',
  NotPropertyRelationship: 'wrong_entity_type', NotRelationship: 'wrong_entity_type', WrongEntityType: 'wrong_entity_type', wrong_entity_type: 'wrong_entity_type', unknown_type: 'wrong_entity_type', UnknownType: 'wrong_entity_type',
  OwnerHistoryRequired: 'owner_history_required', owner_history_required: 'owner_history_required',
  DuplicateProperty: 'duplicate_property', duplicate_property: 'duplicate_property',
  AmbiguousOccurrenceSet: 'ambiguous_occurrence_set', ambiguous_occurrence_set: 'ambiguous_occurrence_set',
  ComplexEntityNotEditable: 'entity_not_editable', OpaqueEntityNotEditable: 'entity_not_editable', abstract_type: 'entity_not_editable', entity_not_editable: 'entity_not_editable',
  InvalidPropertyRequest: 'invalid_property_request', InvalidPropertyGraph: 'invalid_property_graph',
  InvalidOwnerHistory: 'invalid_owner_history', EmptyProducts: 'empty_products', DuplicateProduct: 'duplicate_product',
  EmptyTypes: 'empty_types', DuplicateType: 'duplicate_type',
  EmptyProperties: 'empty_properties', DuplicateGlobalId: 'duplicate_global_id', InsufficientEntropy: 'insufficient_entropy',
  UnsupportedSchema: 'invalid_value', BootstrapRequiresEmptyModel: 'invalid_state', InvalidBootstrap: 'invalid_value',
  InvalidHeaderStamp: 'invalid_value', MissingFileName: 'invalid_value', StringTooLong: 'string_too_long',
  ...Object.fromEntries(['InvalidState', 'NoUndo', 'NoRedo', 'IdNotReserved', 'IdAlreadyUsed', 'InvalidSaveToken', 'BaseMismatch', 'Cancelled', 'ChunkPending', 'Disposed', 'NoPendingChunk', 'SaveFailed'].map(reason => [reason, 'invalid_state' as const])),
  StorageChanged: 'stale_revision',
  // Live geometry of edited revisions (M4-B): pins, role index and scoped prepare.
  ClosedModel: 'closed_model',
  ...Object.fromEntries(['IteratorActive', 'IteratorClosed', 'IteratorFailed'].map(reason => [reason, 'invalid_state' as const])),
  ...Object.fromEntries(['GeometryTooLarge', 'PinCapacity', 'AddressWindow'].map(reason => [reason, 'resource_limit' as const])),
  InvalidOptions: 'invalid_value',
  CoverageIncomplete: 'internal_error',
  // Product refresh (M6 B1): scene publication. A patch publishes only onto
  // the scene that refreshed it. `Routed`, `OverBudget` and `Unsupported`
  // are internal to the analysis and the probe helper.
  StaleResult: 'stale_revision', FullRefreshRequired: 'invalid_state', SceneMismatch: 'invalid_state', PinMismatch: 'invalid_state', Routed: 'internal_error', OverBudget: 'internal_error', Unsupported: 'internal_error',
  // Windowed edited geometry (M6 stream PR 1): a streamed patch publishes only
  // after every window is prepared.
  StreamIncomplete: 'invalid_state', FrameUnavailable: 'invalid_state',
  ...Object.fromEntries(['IdOverflow', 'SlotOverflow', 'RevisionOverflow', 'SaveIdOverflow', 'OutputTooLarge', 'ValueTooLarge', 'NestingLimit', 'ClearHistoryHeadroom', 'RecordTooLarge', 'ResourceLimit'].map(reason => [reason, 'resource_limit' as const])),
  WriteFailed: 'out_of_memory',
  ...Object.fromEntries(['invalid_value', 'invalid_statement', 'WriteCheckFailed', 'InvalidStatement', 'IdMismatch', 'InvalidCharacter', 'UnexpectedEof', 'InvalidNumber', 'InvalidFloat', 'Overflow', 'InvalidRange', 'InvalidChunkSize', 'MalformedValue', 'MalformedToken', 'InvalidUtf8', 'InvalidIdentifier', 'InvalidReference', 'InvalidBinary', 'NonFiniteReal', 'ValueOutOfRange'].map(reason => [reason, 'invalid_value' as const])),
}

/** Recovery text is part of every edit error, including worker transport. */
export function editRecovery(code: IfcEditErrorCode): string {
  const hints: Partial<Record<IfcEditErrorCode, string>> = {
    unknown_entity: 'Look up a live entity ID and retry.', attribute_index: 'Use setAttribute(id, name, value) with a schema attribute name.',
    wrong_value_kind: 'Use the schema-matching EditValue kind; strings are shorthand only for string attributes.',
    required_attribute: 'Supply the missing required attribute before retrying.', derived_attribute: 'Use the schema-required derived marker.',
    arity: 'Use a schema slot on an existing simple record; creates require exact arity.',
    missing_reference: 'Create or select a live reference target before committing.',
    entity_referenced: 'Remove the incoming references or include the referring entities in the same delete, then retry.',
    property_type_change: 'Pass the scalar kind required by the existing IFC wrapper.',
    property_not_found: 'Check whether the named set or property exists. Use create: true with valueType to add a missing property to an existing set.',
    stale_revision: 'Re-read the current revision and retry the mutation.',
    out_of_memory: 'Keep the draft; check canClearHistory().fits before clearing history and retrying.',
    owner_history_required: 'Supply an ownerHistory ID or user/application/timestamp descriptor.',
    invalid_state: 'Finish the active operation and use an open model or enterEditing() after preparation; retry.',
    closed_model: 'Open a new model and reacquire entity IDs.',
    product_not_owner: 'Look up the property set on each selected product and retry.',
    inherited_property_set: 'Use type scope if the set should be removed from the type and all its occurrences.',
    type_not_owner: 'Select a type that directly owns the property set.',
    required_inverse: 'Keep the required relationship or include the dependent entity in the deletion.',
    duplicate_product: 'Remove repeated product IDs and retry the selection.',
    empty_products: 'Supply at least one product ID in the selection.',
    empty_types: 'Supply at least one type object ID in the selection.',
    duplicate_type: 'Remove repeated type object IDs and retry the selection.',
    duplicate_property: 'Choose a unique property name.', duplicate_set_name: 'Choose a unique occurrence set name.',
    ambiguous_occurrence_set: 'Resolve duplicate occurrence set names, or use explicit set/property IDs.',
    unnamed_inherited_set: 'Name the inherited set or explicitly choose shared scope.',
    insufficient_entropy: 'Supply the requested number of random bytes or omit randomBytes for automatic entropy.',
    missing_entropy: 'Supply randomBytes explicitly or run in a host with crypto.getRandomValues.',
    string_too_long: 'Shorten the string to the limit for this IFC or STEP field.',
    resource_limit: 'Reduce the batch/record size or use a native surface for larger edits.',
    invalid_columns: 'Give every column one entry per row (packed vectors use three numbers per row) and use the documented typed array and enum values.',
    invalid_direction: 'Use a finite, nonzero direction vector.',
    invalid_placement: 'Supply nonparallel Z and X directions, or omit both for the identity orientation.',
    invalid_profile: 'Use positive dimensions and zero unused lanes. Hollow walls must leave an opening. For I-shapes, use a web narrower than the width and flanges thinner than half the depth. For polylines, zero the parameters and give a simple outline of at least three distinct vertices within the point and coordinate limits. Keep extrusion voids strictly inside the outline and apart from each other.',
    invalid_sweep: 'Extrude by a positive depth along a direction with nonzero Z. Revolve about an axis in the profile plane through 0.001 rad to one full turn. Use one ring for a revolved polyline, or use circleHollow or rectangleHollow for a hollow section.',
    revolution_axis_clearance: 'Keep the profile on one side of the axis. An edge or a point may touch it. Choose an axis origin near the profile to reduce rounding error.',
    invalid_units: 'Give the project an IfcUnitAssignment with resolvable length and plane-angle units.',
    invalid_body_context: 'Pass the 3D Body subcontext, for example bootstrap().bodyContext.',
    invalid_representation: 'Supply distinct live geometry items (swept solids, meshes or mapped items) of one representation type per product or map.',
    invalid_container: 'Contain products in a live spatial element whose ObjectPlacement is an IfcLocalPlacement with an IfcAxis2Placement3D.',
    invalid_mapping_scale: 'Use a finite, positive scale or omit scales.',
    invalid_topology: 'Check item-local indices, loop continuity and shell closure.',
    invalid_brep_geometry: 'Check radii, spline degrees, knots, multiplicities and weights.',
    brep_encoding_unavailable: 'Use faceted or auto for polyhedral IFC2X3 items. Curved items require IFC4 or later.',
  }
  return `Recovery: ${hints[code] ?? 'Check the documented request types, IDs and model state, correct the request, and retry.'}`
}

const nativeEditMessages = new WeakMap<IfcError, string>()
const nativeEditPrefix = /^(?:ERR_[A-Z_]+:\s*)?(?:edit: |property helper: )([A-Za-z0-9_]+)/
const builderReasons: Record<string, string> = {
  InvalidSweptSolidColumns: 'a column does not match the batch', InvalidProductColumns: 'a column does not match the batch',
  InvalidMappedItemColumns: 'a column does not match the batch', InvalidPlacementColumns: 'a frame column does not match the batch',
  InvalidProductNameColumns: 'the name columns do not match the batch', InvalidEntropyColumns: 'randomBytes is not a whole number of 16-byte blocks',
  InvalidColumns: 'a column is misaligned, empty or holds an out-of-range value',
  InvalidDirection: 'a direction is zero', InvalidPlacementAxes: 'the axis and reference direction are parallel or nearly parallel',
  InvalidProfileParameters: 'the profile parameters are invalid',
  InvalidProfileRingColumns: 'the ring columns do not match the batch', DegenerateProfileRing: 'a ring has too few distinct vertices or no area',
  SelfIntersectingProfileRing: 'a ring crosses or touches itself', ProfileVoidIntersectsOuter: 'a void crosses or touches the outline',
  ProfileVoidOutsideOuter: 'a void lies outside the outline', ProfileVoidsIntersect: 'two voids cross, touch or nest',
  ProfileTooComplex: 'the profile exceeds complexity limits', ProfileCoordinateOutOfRange: 'a ring coordinate is out of range',
  RevolvedProfileVoidsUnsupported: 'a revolved polyline has extra rings', InvalidProfileLengthUnit: 'the project length unit cannot be resolved',
  InvalidExtrusionDirection: 'the extrusion direction is parallel to the profile plane',
  InvalidExtrusionDepth: 'the extrusion depth is not positive', InvalidRevolutionAxis: 'the revolution axis is outside the profile plane',
  InvalidRevolutionAngle: 'the revolution angle is outside 0.001 rad to one full turn',
  RevolutionAxisIntersectsProfile: 'the revolution axis crosses the profile interior',
  RevolutionAxisTooCloseToProfile: 'rounding makes the position of the revolution axis relative to the profile uncertain',
  InvalidRevolutionAngleUnit: 'the project plane-angle unit cannot be resolved', InvalidRevolutionLengthUnit: 'the project length unit cannot be resolved',
  InvalidBodyContext: 'the entity is not a 3D Body subcontext', EmptyRepresentation: 'the representation has no items',
  InvalidRepresentationItems: 'the representation has too many items', DuplicateRepresentationItem: 'a representation item repeats',
  InvalidRepresentationItem: 'the entity is not a supported geometry item', MixedRepresentationTypes: 'the items mix representation types',
  InvalidContainer: 'the entity is not a spatial structure element', InvalidContainerPlacement: 'the container has no 3D local placement',
  InvalidMappingScale: 'the scale is not positive', InvalidOwnerHistory: 'the entity is not an IfcOwnerHistory',
  OwnerHistoryRequired: 'IFC2X3 requires an OwnerHistory', DuplicateGlobalId: 'randomBytes repeats a GlobalId or collides with the model',
  InsufficientEntropy: 'randomBytes is too short', NonFiniteReal: 'a number is not finite',
}
// Builder messages already name the row and column; keep them as formatted.
const builderErrors = new WeakSet<IfcError>()
const builderLabels: Record<string, string> = { swept_solids: 'swept solids', products: 'products', mapped_items: 'mapped items', analytic_breps: 'analytic Breps' }

// Live geometry refusals (`edit: <Reason>; geometry`) of edited revisions.
const geometryReasons: Record<string, string> = {
  ResourceLimit: 'the request exceeds its byte caps (maxRequestBytes, or a batch output, scratch or context limit)',
  GeometryTooLarge: 'the request exceeds its byte caps (maxRequestBytes, or a batch output, scratch or context limit)',
  AddressWindow: 'the pinned record bodies cannot be laid out in one window',
  StaleResult: 'the scene no longer shows the revision this refresh started from',
  FullRefreshRequired: 'this refresh requires a full re-prepare',
  SceneMismatch: 'another refresh scene refreshed this patch',
  PinMismatch: 'the live pin belongs to another model',
  PinCapacity: 'too many revisions are pinned',
  IteratorActive: 'an edited geometry iterator is already active',
  IteratorClosed: 'the edited geometry iterator is closed',
  IteratorFailed: 'the edited geometry iterator failed earlier',
  CoverageIncomplete: 'the scoped projection missed a record the renderer read',
  StreamIncomplete: 'the streamed refresh has windows left to prepare',
  FrameUnavailable: 'the streamed refresh has no fixed coordinate frame for a scene rebased to the origin',
  InvalidOptions: 'the geometry options are invalid',
  ClosedModel: 'the model is closed',
}
const geometryRecoveries: Partial<Record<IfcEditErrorCode, string>> = {
  resource_limit: 'Raise maxRequestBytes or the batch limits, select fewer products, or prepare on a native surface.',
  invalid_state: 'Close the active edited geometry iterator, or begin a new one, and retry.',
  stale_revision: 'Read the current revision and retry.',
  internal_error: 'Refresh the scene in full and report the model and selection.',
}

function formatEditMessage(error: IfcError): void {
  const native = nativeEditMessages.get(error)
  if (native === undefined) return
  if (/; geometry(?:;|$)/.test(native)) {
    const reason = nativeEditPrefix.exec(native)?.[1] ?? ''
    const text = geometryReasons[reason] ?? reason.replace(/([a-z0-9])([A-Z])/g, '$1 $2').toLowerCase()
    const recovery = geometryRecoveries[error.code]
    error.message = `Cannot prepare edited geometry: ${text}${error.entityId === undefined ? '' : ` (#${error.entityId})`}. ${recovery === undefined ? editRecovery(error.code) : `Recovery: ${recovery}`}`
    return
  }
  const bim = /; bim ([^;]+)/.exec(native)?.[1]
  if (bim !== undefined) {
    // The tuple decoder reports wire names. Show the public method and input
    // names, preserving enum literals such as l_miter verbatim.
    const camel = (s: string) => s.replace(/_([a-z])/g, (_, letter: string) => letter.toUpperCase())
    const [path, description] = bim.split(': ')
    const method = camel(path!.replace(/^create_straight_wall\./, 'createWall.'))
    const detail = description?.replace(/mullion_width|transom_height/g, camel)
    error.message = `${method}: ${detail}. ${editRecovery(error.code)}`
    return
  }
  const builder = /; builder ([a-z_]+)/.exec(native)?.[1]
  if (builder !== undefined) {
    const reason = nativeEditPrefix.exec(native)?.[1] ?? ''
    const detail = /; detail ([^;]+)/.exec(native)?.[1]
    const text = builderReasons[reason] ?? reason.replace(/([a-z0-9])([A-Z])/g, '$1 $2').toLowerCase()
    const valueNote = detail !== undefined
      ? detail
      : error.receivedKind === undefined
        ? undefined
        : error.column === 'predefinedTypes' && error.entityType !== undefined
          ? `${error.entityType} has no ${error.receivedKind}`
          : error.column === 'objectTypes' && error.receivedKind.toUpperCase() === 'USERDEFINED'
            ? 'USERDEFINED requires objectTypes'
            : `value ${error.receivedKind}`
    const where = [
      error.requestIndex === undefined ? undefined : `row ${error.requestIndex}`,
      error.column,
      error.tableRow === undefined ? undefined : `table row ${error.tableRow}`,
      error.ringIndex === undefined ? undefined : `ring ${error.ringIndex}`,
      error.entityId === undefined ? undefined : error.entityType === undefined ? `#${error.entityId}` : `${error.entityType} #${error.entityId}`,
      valueNote,
      error.requiredRandomBytes === undefined ? undefined : `need ${error.requiredRandomBytes} bytes`,
    ].filter(Boolean).join(', ')
    error.message = `Cannot add ${builderLabels[builder] ?? builder}: ${text}${where === '' ? '' : ` (${where})`}. ${editRecovery(error.code)}`
    builderErrors.add(error)
    return
  }
  if (error.code === 'entity_referenced') {
    const count = /(\d+) live entities/.exec(native)?.[1]
    error.message = `Cannot delete entities while ${count === '1' ? 'one live entity references them' : `${count ?? 'other'} live entities reference them`}. ${editRecovery(error.code)}`
    return
  }
  const attribute = error.attributeName ?? (error.attributeIndex === undefined ? undefined : `attribute ${error.attributeIndex}`)
  const target = error.entityId === undefined ? 'request' : `${error.entityType ?? 'entity'} #${error.entityId}${attribute === undefined ? '' : `.${attribute}`}`
  const reasons: Partial<Record<IfcEditErrorCode, string>> = {
    unknown_entity: 'entity does not exist', wrong_value_kind: 'value has the wrong kind',
    required_attribute: 'a required attribute is absent', derived_attribute: 'attribute requires its schema-defined derived status',
    arity: error.schemaArity !== undefined && error.recordArity !== undefined
      ? `expected ${error.schemaArity} attributes, received ${error.recordArity}`
      : 'record layout does not match the requested schema slot',
    attribute_index: 'attribute index is outside the schema',
    missing_reference: `referenced entity #${error.referencedId} does not exist`,
    product_not_owner: `product does not own property set #${error.propertySetId}`,
    inherited_property_set: `product inherits the property set from type #${error.referencedId}`,
    type_not_owner: `type does not own property set #${error.propertySetId}`,
    required_inverse: 'the edit would leave a required inverse empty',
    wrong_entity_type: `expected ${error.expectedType ?? 'a supported IFC type'}, received ${error.receivedKind ?? error.entityType ?? 'an unknown type'}${error.referencedId === undefined ? '' : ` #${error.referencedId}`}`,
    property_not_in_set: `property is not a member of property set #${error.propertySetId}`,
    property_type_change: 'value does not match the existing IFC wrapper',
    property_not_found: 'named property was not found',
    stale_revision: /expected revision (\d+), current revision (\d+)/.test(native) ? native.split('; ')[1]!.replace(/\. Read[\s\S]*/, '') : 'the save token is stale, save again for the current revision',
    owner_history_required: 'IFC2X3 requires an OwnerHistory', duplicate_property: 'duplicate property name',
    ambiguous_occurrence_set: 'multiple occurrence sets match the inherited set name',
    duplicate_set_name: 'a set with this name already exists', unnamed_inherited_set: 'inherited set needs a name for product-scoped editing',
    entity_not_editable: /WriteCheckFailed: abstract_type\b/.test(native) ? 'abstract entity type cannot be instantiated' : 'entity has no editable simple attribute representation',
    insufficient_entropy: `need at least ${error.requiredRandomBytes} random bytes`,
    string_too_long: 'string exceeds the schema length limit',
    out_of_memory: `out of memory (requested bytes: ${/requested bytes: (\d+)/.exec(native)?.[1] ?? 0})`,
  }
  const kinds = error.expectedKind === undefined
    ? ''
    : error.expectedKind === 'enumeration' && error.expectedType !== undefined && error.receivedKind?.startsWith('.') && error.receivedKind.endsWith('.')
      ? ` ${error.expectedType} has no value ${error.receivedKind.slice(1, -1)}.`
      : ` Expected ${error.expectedKind === 'enumeration' && error.expectedType !== undefined ? `${error.expectedType} (enumeration)` : error.expectedKind}${error.receivedKind === undefined ? '' : `, received ${error.receivedKind}`}.`
  const gap = error.requestedAttributeName === undefined ? '' : ` Requested ${error.requestedAttributeName} (index ${error.requestedAttributeIndex}); required gap ${attribute} (index ${error.attributeIndex}).`
  const context = [error.propertyName === undefined ? undefined : `property '${error.propertyName}'`, error.setName === undefined ? undefined : `set '${error.setName}'`].filter(Boolean)
  const nativeReason = nativeEditPrefix.exec(native)?.[1]
  const readableReason = nativeReason === undefined ? undefined : nativeReason.replace(/^NotA(?=[A-Z])/, 'Not A ').replace(/([a-z0-9])([A-Z])/g, '$1 $2').replaceAll('_', ' ').toLowerCase()
  error.message = `Cannot edit ${target}: ${reasons[error.code] ?? readableReason ?? error.code.replaceAll('_', ' ')}.${kinds}${gap}${context.length === 0 ? '' : ` (${context.join(', ')})`} ${error.code === 'stale_revision' && !/expected revision/.test(native) ? 'Recovery: Save again and persist the current bytes before marking saved.' : editRecovery(error.code)}`
}

function nativeEditDetails(message: string): IfcEditErrorDetails {
  const text = (key: string) => new RegExp(`(?:^|; )${key} ([^;]+)`).exec(message)?.[1]
  const entity = /entity #(\d+)/.exec(message)?.[1]
  const attribute = /; attribute (\d+)/.exec(message)?.[1]
  const reference = /; reference (\d+)/.exec(message)?.[1]
  const arity = /; arity (\d+)\/(\d+)/.exec(message)
  const request = /; request_index (\d+)/.exec(message)?.[1]
  const property = /; property_id (\d+)/.exec(message)?.[1]
  const propertySet = /; property_set_id (\d+)/.exec(message)?.[1]
  const requestedAttribute = text('requested_attribute')
  const random = /need at least (\d+) random bytes/.exec(message)?.[1]
  const column = /; column ([^;]+)/.exec(message)?.[1]
  const ring = /; ring (\d+)(?:;|$)/.exec(message)?.[1]
  const tableRow = /; table_row (\d+)(?:;|$)/.exec(message)?.[1]
  const revisions = /; expected revision (\d+), current revision (\d+)/.exec(message)
  return {
    ...(requestedAttribute === undefined || requestedAttribute === 'null' ? {} : { requestedAttributeIndex: Number(requestedAttribute) }),
    ...(random === undefined ? {} : { requiredRandomBytes: Number(random) }),
    ...(column === undefined ? {} : { column }),
    ...(ring === undefined ? {} : { ringIndex: Number(ring) }),
    ...(tableRow === undefined ? {} : { tableRow: Number(tableRow) }),
    ...(revisions === null ? {} : { expectedRevision: BigInt(revisions[1]!), currentRevision: BigInt(revisions[2]!) }),
    ...(request === undefined ? {} : { requestIndex: Number(request) }),
    ...(property === undefined ? {} : { propertyId: BigInt(property) }),
    ...(propertySet === undefined ? {} : { propertySetId: BigInt(propertySet) }),
    ...(entity === undefined ? {} : { entityId: BigInt(entity) }),
    ...(attribute === undefined ? {} : { attributeIndex: Number(attribute) }),
    ...(reference === undefined ? {} : { referencedId: BigInt(reference) }),
    ...(arity === null ? {} : { recordArity: Number(arity[1]), schemaArity: Number(arity[2]) }),
    ...Object.fromEntries([['entityType', 'entity_type'], ['expectedType', 'expected_type'], ['attributeName', 'attribute_name'], ['requestedAttributeName', 'requested_attribute_name'], ['expectedKind', 'expected_kind'], ['receivedKind', 'received_kind']].flatMap(([key, wire]) => {
      const value = text(wire!)
      return value === undefined || value === 'unknown' ? [] : [[key, value]]
    })),
  }
}

function nativeEditCode(message: string, fallback: IfcEditErrorCode): IfcEditErrorCode {
  const reason = nativeEditPrefix.test(message) ? /WriteCheckFailed: ([A-Za-z0-9_]+)/.exec(message)?.[1] ?? nativeEditPrefix.exec(message)?.[1] : undefined
  if (reason !== undefined && EDIT_REASONS[reason] !== undefined) return EDIT_REASONS[reason]
  if (/stale|older revision|revision and row counts/.test(message)) return 'stale_revision'
  return fallback
}

/**
 * Error hierarchy for `@aectooling/slopifc-wasm`.
 *
 * Every error thrown by the package derives from {@link IfcError} so consumers
 * can distinguish package failures from host failures (`fetch`, `File` reads).
 * The mapping from ABI status codes to these classes is normative and lives in
 * `docs/spec-wasm-package-abi.md` section 7.
 */
export class IfcError extends Error {
  code: IfcEditErrorCode
  requestIndex?: number
  productIndex?: number
  expectedRevision?: bigint
  currentRevision?: bigint
  entityId?: bigint
  entityType?: string
  expectedType?: string
  attributeName?: string
  attributeIndex?: number
  requestedAttributeName?: string
  requestedAttributeIndex?: number
  requiredRandomBytes?: number
  expectedKind?: string
  receivedKind?: string
  referencedId?: bigint
  referrers?: readonly IfcDeleteReferrer[]
  referrerCount?: number
  recordArity?: number
  schemaArity?: number
  propertyId?: bigint
  propertySetId?: bigint
  propertyName?: string
  setName?: string
  column?: string
  ringIndex?: number
  tableRow?: number
  /** Owned coverage, retained even when strict preparation closes the model. */
  report?: import('./core/geometry-report.js').GeometryReport
  constructor(message: string, options?: ErrorOptions) {
    super(message, options)
    this.name = new.target.name
    const fallback: IfcEditErrorCode = this instanceof IfcClosedModelError ? 'closed_model'
      : this instanceof IfcInvalidStateError ? 'invalid_state'
      : this instanceof IfcOutOfMemoryError ? 'out_of_memory'
      : this instanceof IfcAbiError ? 'internal_error' : 'invalid_argument'
    this.code = nativeEditCode(message, fallback)
    // Native save tokens and host revision guards share the public stale class.
    if (this.code === 'stale_revision') { Object.setPrototypeOf(this, IfcStaleRevisionError.prototype); this.name = 'IfcStaleRevisionError' }
    Object.assign(this, nativeEditDetails(message))
    if (nativeEditPrefix.test(message)) { nativeEditMessages.set(this, message); formatEditMessage(this) }
  }
}

/** A model, prepared model or derived view was used after it was closed. */
export class IfcClosedModelError extends IfcError {
  constructor(message = 'the model is closed; its views are detached') {
    super(message)
  }
}

/** A retained entity or selection belongs to an earlier content revision. */
export class IfcStaleRevisionError extends IfcError {
  constructor(message = 'The entity belongs to an earlier revision.') {
    super(message.includes('Recovery:') ? message : `${sentence(message)} Recovery: Re-read the entity or selection from model.getEntities() and the current revision; review the affected scope and retry.`)
    this.code = 'stale_revision'
  }
}

/** An operation is not legal in the model's current state. */
export class IfcInvalidStateError extends IfcError {}

/** An argument was missing, malformed or out of the documented domain. */
export class IfcInvalidArgumentError extends IfcError {}

/** The requested schema is not supported for authoring or subtype queries. */
export class IfcUnsupportedSchemaError extends IfcInvalidArgumentError {
  constructor(readonly schema: string, message?: string) {
    super(message ?? `Unsupported IFC authoring schema "${schema}". Choose IFC4, IFC2X3 or IFC4X3_ADD2.`)
    this.code = 'invalid_value'
  }
}

/** WASM linear memory could not be grown or allocated from. */
export class IfcOutOfMemoryError extends IfcError {
  /** The failing allocation request; zero when the allocator cannot report its size. */
  get requestedBytes(): number {
    const match = /requested bytes: (\d+)/.exec(this.message)
    return match === null ? 0 : Number(match[1])
  }
}

/** The IFC source could not be parsed. */
export class IfcParseError extends IfcError {}

/** A serializer could not produce the requested converted output. */
export class IfcConversionError extends IfcError {}

/** Geometry preparation encountered an unsupported or invalid operation. */
export class IfcGeometryError extends IfcError {}

/** A requested metadata projection is not representable as a scalar column. */
export class IfcUnsupportedProjectionError extends IfcError {}

/** An integer could not be represented losslessly in the requested type. */
export class IfcIntegerRangeError extends IfcError {}

/** The loaded WASM module implements a different ABI version. */
export class IfcAbiVersionError extends IfcError {
  constructor(
    readonly expected: number,
    readonly actual?: number,
    detail?: string,
  ) {
    super(
      actual === undefined
        ? `slopifc WASM rejected ABI version ${expected}${detail === undefined ? '' : `: ${detail}`}`
        : `unsupported slopifc WASM ${detail ?? 'ABI'} version ${actual}; this package requires ${expected}`,
    )
  }
}

/**
 * The ABI returned a structurally invalid descriptor or an internal failure.
 *
 * A WebAssembly trap is also reported as `IfcAbiError`. A trap leaves the
 * instance in an undefined state, so the model that owns it is closed and
 * every later call on it throws `IfcAbiError` too.
 */
export class IfcAbiError extends IfcError {}

/**
 * The JavaScript environment could not load or run the parser: the WASM
 * module could not be fetched, or the parser worker failed to start, crashed
 * or sent a message that could not be deserialized.
 */
export class IfcEnvironmentError extends IfcError {}

const wasmInstanceFaults = new WeakSet<object>()

/** Mark an error as proof that its WASM instance trapped and must not be reused. */
export function markWasmInstanceFault<T extends Error>(error: T): T {
  wasmInstanceFaults.add(error)
  return error
}

/** True for errors raised because a WASM instance trapped, now or earlier. */
export function isWasmInstanceFault(error: unknown): boolean {
  return typeof error === 'object' && error !== null && wasmInstanceFaults.has(error)
}

/** Explicit labels survive worker minification. */
const WORKER_ERROR_TYPES = [
  ['IfcClosedModelError', IfcClosedModelError],
  ['IfcStaleRevisionError', IfcStaleRevisionError],
  ['IfcInvalidStateError', IfcInvalidStateError],
  ['IfcInvalidArgumentError', IfcInvalidArgumentError],
  ['IfcOutOfMemoryError', IfcOutOfMemoryError],
  ['IfcParseError', IfcParseError],
  ['IfcConversionError', IfcConversionError],
  ['IfcGeometryError', IfcGeometryError],
  ['IfcUnsupportedProjectionError', IfcUnsupportedProjectionError],
  ['IfcIntegerRangeError', IfcIntegerRangeError],
  ['IfcAbiError', IfcAbiError],
  ['IfcEnvironmentError', IfcEnvironmentError],
  ['IfcError', IfcError],
  ['RangeError', RangeError],
] as const

export function workerErrorName(error: unknown) {
  if (error instanceof IfcAbiVersionError) return 'IfcAbiVersionError'
  if (error instanceof IfcUnsupportedSchemaError) return 'IfcUnsupportedSchemaError'
  return WORKER_ERROR_TYPES.find(([, ErrorType]) => error instanceof ErrorType)?.[0] ?? 'Error'
}

export function serializeWorkerError(error: unknown) {
  return {
    name: workerErrorName(error),
    message: error instanceof Error ? error.message : String(error),
    ...(error instanceof IfcError && (error.code !== 'invalid_argument' || error.requestIndex !== undefined || error.entityId !== undefined || error.propertyId !== undefined || error.propertySetId !== undefined || error.propertyName !== undefined || error.setName !== undefined) ? { editError: {
      code: error.code, requestIndex: error.requestIndex, productIndex: error.productIndex, expectedRevision: error.expectedRevision, currentRevision: error.currentRevision, entityId: error.entityId, entityType: error.entityType,
      expectedType: error.expectedType, requestedAttributeName: error.requestedAttributeName, requestedAttributeIndex: error.requestedAttributeIndex, requiredRandomBytes: error.requiredRandomBytes,
      attributeName: error.attributeName, attributeIndex: error.attributeIndex,
      expectedKind: error.expectedKind, receivedKind: error.receivedKind,
      referencedId: error.referencedId, recordArity: error.recordArity, schemaArity: error.schemaArity,
      referrers: error.referrers, referrerCount: error.referrerCount,
      propertyId: error.propertyId, propertySetId: error.propertySetId, propertyName: error.propertyName, setName: error.setName,
      column: error.column, ringIndex: error.ringIndex, tableRow: error.tableRow,
    } } : {}),
    ...(error instanceof IfcError && error.report !== undefined ? { report: error.report } : {}),
    ...(isWasmInstanceFault(error) ? { instanceFault: true } : {}),
    ...(error instanceof IfcAbiVersionError
      ? {
          expectedAbiVersion: error.expected,
          ...(error.actual === undefined ? {} : { actualAbiVersion: error.actual }),
        }
      : {}),
    ...(error instanceof IfcUnsupportedSchemaError ? { schema: error.schema } : {}),
  }
}

export function restoreWorkerError(message: Extract<ParserWorkerResponse, { type: 'error' }>) {
  const ErrorType = WORKER_ERROR_TYPES.find(([name]) => name === message.name)?.[1]
  const error = message.name === 'IfcAbiVersionError' && message.expectedAbiVersion !== undefined
    ? new IfcAbiVersionError(message.expectedAbiVersion, message.actualAbiVersion)
    : message.name === 'IfcUnsupportedSchemaError' && message.schema !== undefined
      ? new IfcUnsupportedSchemaError(message.schema, message.message)
      : ErrorType === undefined ? new Error(message.message) : new ErrorType(message.message)
  error.message = message.message
  if (message.editError !== undefined && error instanceof IfcError) Object.assign(error, message.editError)
  if (message.report !== undefined && error instanceof IfcError) error.report = message.report
  if (message.instanceFault === true) markWasmInstanceFault(error)
  return error
}

/** Rewrite public stale recovery for async sessions without changing its class or context. */
export function sessionEditError<T>(error: T): T {
  if (error instanceof IfcError && error.code === 'stale_revision' && error.message !== 'stale worker response revision') {
    const reason = error.message.split(/\s+Recovery:/)[0]
    const recovery = /save token|save again/i.test(error.message)
      ? 'Call session.saveBuffered() again, persist the current bytes, then session.markSaved(token).'
      : 'Re-read await session.getRevision(), reacquire IDs with session.findElementByGuid() or session.findPropertyByName(), review the scope and retry.'
    error.message = `${reason} Recovery: ${recovery}`
  }
  return error
}
