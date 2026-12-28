//! Additive edit ABI shared by the Python and .NET library roots.
const std = @import("std");
const session = @import("native_edit_session.zig");
const path = @import("native_edit_path.zig");
const file_error = @import("file_error.zig");
const records = @import("parser/record_store.zig");
const checks = @import("edit/checks.zig");
const overlay = @import("edit/overlay.zig");
const reads = @import("native_edit_read.zig");
const c = @import("c_abi.zig");
const create = @import("native_edit_create.zig");
const helpers = @import("native_edit_helpers.zig");
comptime {
    _ = create;
    _ = helpers;
    _ = @import("native_edit_list.zig");
}
const a = session.a;
const Owner = session.Owner;
const Save = session.Save;
const Result = session.Result;
const Bytes = session.Bytes;
const Cancellation = session.Cancellation;

pub const Status = enum(u32) {
    ok = 0,
    invalid_argument = 1,
    out_of_memory = 2,
    closed_model = 3,
    stale_revision = 4,
    cancelled = 5,
    invalid_state = 6,
    unknown_entity = 7,
    wrong_value_kind = 8,
    required_attribute = 9,
    derived_attribute = 10,
    arity = 11,
    attribute_index = 12,
    missing_reference = 13,
    property_not_in_set = 14,
    duplicate_set_name = 15,
    unnamed_inherited_set = 16,
    property_type_change = 17,
    product_not_owner = 18,
    wrong_entity_type = 19,
    owner_history_required = 20,
    duplicate_property = 21,
    ambiguous_occurrence_set = 22,
    entity_not_editable = 23,
    invalid_value = 24,
    invalid_property_request = 25,
    invalid_property_graph = 26,
    invalid_owner_history = 27,
    empty_products = 28,
    duplicate_product = 29,
    empty_properties = 30,
    duplicate_global_id = 31,
    insufficient_entropy = 32,
    resource_limit = 33,
    invalid_entity_id = 34,
    attribute_not_found = 35,
    identity_attribute = 36,
    structural_attribute = 37,
    duplicate_attribute = 38,
    ambiguous_selection = 39,
    property_not_found = 40,
    internal_error = 41,
    unsupported_operation = 42,
    referrers_blocked = 43,
    parse_error = 44,
    io_error = 45,
    transaction_active = 46,
    save_chunk_pending = 47,
    save_chunk_mismatch = 48,
    save_delivery_incomplete = 49,
    wrong_owner = 50,
    save_released = 51,
    save_failed = 52,
    invalid_destination_path = 54,
    destination_changed = 55,
    destination_identity_unavailable = 56,
    destination_exists = 57,
    destination_in_use = 58,
    replacement_failed = 59,
    external_outcome_unknown = 63,
    destination_content_changed = 64,
    inherited_property_set = 65,
    type_not_owner = 66,
    required_inverse = 67,
    empty_types = 68,
    duplicate_type = 69,
    string_too_long = 70,
    missing_entropy = 71,
    // Columnar builder refusals (M5 PR 3), matching the TS builder codes.
    invalid_columns = 72,
    invalid_direction = 73,
    invalid_placement = 74,
    invalid_profile = 75,
    invalid_sweep = 76,
    revolution_axis_clearance = 77,
    invalid_units = 78,
    invalid_body_context = 79,
    invalid_representation = 80,
    invalid_container = 81,
    invalid_mapping_scale = 82,
    // 72-82 belong to M5-3 (#391); M6 A1a pinned views take 90-91 (92 is
    // used by M7 C3 Compare).
    endpoint_expired = 90,
    invalid_cursor = 91,
    capacity_exceeded = 92,
    /// E2 (GH): a mutator on a frozen base or applied overlay.
    frozen = 93,
    /// E2 (GH): apply_edit_list in fail mode refused one or more edits.
    edit_list_refused = 94,
    transform_conflict = 95,
    transform_incomplete = 96,
    unsupported_version = 97,
    invalid_topology = 98,
    invalid_brep_geometry = 99,
    brep_encoding_unavailable = 100,
};

pub const ErrorView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(ErrorView),
    reserved: u64 = 0,
    code: Status,
    reserved_status: u32 = 0,
    reason: Bytes,
    // UINT64_MAX means absent for indices and revisions. Zero means absent for IDs.
    request_index: u64 = absent,
    product_index: u64 = absent,
    expected_revision: u64 = absent,
    current_revision: u64 = absent,
    entity_id: u64 = 0,
    referenced_id: u64 = 0,
    attribute_index: u64 = absent,
    requested_attribute_index: u64 = absent,
    record_arity: u64 = absent,
    schema_arity: u64 = absent,
    required_random_bytes: u64 = absent,
    property_id: u64 = 0,
    property_set_id: u64 = 0,
    entity_type: Bytes = .{},
    expected_type: Bytes = .{},
    attribute_name: Bytes = .{},
    requested_attribute_name: Bytes = .{},
    expected_kind: Bytes = .{},
    received_kind: Bytes = .{},
    property_name: Bytes = .{},
    set_name: Bytes = .{},
    /// Builder refusals: the input column, such as `placements.axes`.
    /// `request_index` is then the zero-based input row.
    column: Bytes = .{},
    /// Builder refusals for polyline profiles: the zero-based ring within the row.
    ring_index: u64 = absent,
    /// Analytic B-rep refusals: zero-based row in the named table.
    table_row: u64 = absent,
};
comptime {
    std.debug.assert(@sizeOf(ErrorView) == 304);
}
pub const absent = std.math.maxInt(u64);

pub const Error = struct {
    view: ErrorView,
    strings: [1024]u8 = undefined,
    message: [file_error.max_bytes]u8 = undefined,
    /// Complete delete refusal, grouped by blocked target. Owned by this error.
    referrers: ?*helpers.ReferrerList = null,
    /// Pairs in the refusal, reported even when `referrers` could not be allocated.
    referrer_total: u64 = 0,
    /// apply_commands: the failing command, or `absent`.
    command_index: u64 = absent,
};

threadlocal var last_reason: ?[*:0]const u8 = null;

pub const Options = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Options),
    reserved: u64 = 0,
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    expected_revision: u64 = 0,
    memory_cap_bytes: u64 = 0,
    cancellation: ?*Cancellation = null,
};
pub const expected_flag = 1;
const no_replace_flag = 2;

pub const Attribute = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Attribute),
    reserved: u64 = 0,
    entity_id: u64,
    attribute_index: u32,
    value_wire_version: u32 = 1,
    value: Bytes,
};

/// Zig reason names to native codes. Entries that also appear in the TS
/// `EDIT_REASONS` table keep its code, except for the documented native
/// refinements (save protocol, cancellation, transactions and exact referrer
/// refusal) that the parity test lists explicitly.
const base_reason_entries = .{
    .{ "InvalidArgument", .invalid_argument },
    .{ "UnknownAttribute", .invalid_argument },
    .{ "InvalidProgram", .invalid_argument },
    .{ "InvalidChunkSize", .invalid_argument },
    .{ "EmptyPath", .invalid_argument },
    .{ "OutOfMemory", .out_of_memory },
    .{ "WriteFailed", .out_of_memory },
    .{ "ClosedModel", .closed_model },
    .{ "RevisionChanged", .stale_revision },
    .{ "StorageChanged", .stale_revision },
    // M6 B1 product refresh: a patch from a revision the scene left, and a
    // publish of a routed result.
    .{ "StaleResult", .stale_revision },
    .{ "FullRefreshRequired", .invalid_state },
    // M6 stream PR 1: a windowed refresh published before every window is
    // prepared, or rebased with no fixed coordinate frame.
    .{ "StreamIncomplete", .invalid_state },
    .{ "FrameUnavailable", .invalid_state },
    // A patch published onto a scene other than the one that refreshed it.
    .{ "SceneMismatch", .invalid_state },
    // A live pin ID of another model.
    .{ "PinMismatch", .invalid_state },
    .{ "Cancelled", .cancelled },
    .{ "TransactionActive", .transaction_active },
    .{ "NoUndo", .invalid_state },
    .{ "NoRedo", .invalid_state },
    .{ "NoTransaction", .invalid_state },
    .{ "BaseMismatch", .invalid_state },
    .{ "BulkTransaction", .invalid_state },
    .{ "TransactionMismatch", .invalid_state },
    .{ "SchemaRequired", .invalid_state },
    .{ "BootstrapRequiresEmptyModel", .invalid_state },
    .{ "InvalidState", .invalid_state },
    .{ "IdNotReserved", .invalid_state },
    .{ "IdAlreadyUsed", .invalid_state },
    .{ "InvalidSaveToken", .invalid_state },
    .{ "Disposed", .invalid_state },
    .{ "InvalidEntityId", .invalid_entity_id },
    .{ "ComplexEntityNotEditable", .entity_not_editable },
    .{ "OpaqueEntityNotEditable", .entity_not_editable },
    .{ "abstract_type", .entity_not_editable },
    .{ "entity_not_editable", .entity_not_editable },
    .{ "UnknownType", .wrong_entity_type },
    .{ "UnknownEntityType", .wrong_entity_type },
    .{ "unknown_type", .wrong_entity_type },
    .{ "wrong_entity_type", .wrong_entity_type },
    .{ "WrongEntityType", .wrong_entity_type },
    .{ "NotPropertySet", .wrong_entity_type },
    .{ "NotSingleValue", .wrong_entity_type },
    .{ "NotProduct", .wrong_entity_type },
    .{ "NotTypeObject", .wrong_entity_type },
    .{ "NotPropertyRelationship", .wrong_entity_type },
    .{ "NotRelationship", .wrong_entity_type },
    .{ "UnknownEntity", .unknown_entity },
    .{ "MissingEntity", .unknown_entity },
    .{ "UnsupportedVersion", .unsupported_version },
    .{ "InactiveEntity", .unknown_entity },
    .{ "missing_entity", .unknown_entity },
    .{ "MissingAttribute", .attribute_index },
    .{ "MissingValue", .attribute_index },
    .{ "MissingChild", .attribute_index },
    .{ "attribute_index", .attribute_index },
    .{ "value_kind", .wrong_value_kind },
    .{ "WrongValueKind", .wrong_value_kind },
    .{ "ExpectedTypedPropertyValue", .wrong_value_kind },
    .{ "required_attribute", .required_attribute },
    .{ "derived_required", .derived_attribute },
    .{ "derived_forbidden", .derived_attribute },
    .{ "argument_count", .arity },
    .{ "missing_reference", .missing_reference },
    .{ "EntityReferenced", .referrers_blocked },
    .{ "PropertyNotInSet", .property_not_in_set },
    .{ "DuplicateOccurrenceSetName", .duplicate_set_name },
    .{ "UnnamedInheritedPropertySet", .unnamed_inherited_set },
    .{ "PropertyNotFound", .property_not_found },
    .{ "property_type_change", .property_type_change },
    .{ "PropertyTypeChange", .property_type_change },
    .{ "ProductDoesNotOwnSet", .product_not_owner },
    .{ "product_not_owner", .product_not_owner },
    .{ "InheritedPropertySet", .inherited_property_set },
    .{ "inherited_property_set", .inherited_property_set },
    .{ "TypeDoesNotOwnSet", .type_not_owner },
    .{ "type_not_owner", .type_not_owner },
    .{ "RequiredInverse", .required_inverse },
    .{ "required_inverse", .required_inverse },
    .{ "NotRelationshipMember", .invalid_value },
    .{ "OwnerHistoryRequired", .owner_history_required },
    .{ "owner_history_required", .owner_history_required },
    .{ "DuplicateProperty", .duplicate_property },
    .{ "duplicate_property", .duplicate_property },
    .{ "AmbiguousOccurrenceSet", .ambiguous_occurrence_set },
    .{ "ambiguous_occurrence_set", .ambiguous_occurrence_set },
    .{ "InvalidPropertyRequest", .invalid_property_request },
    .{ "InvalidPropertyGraph", .invalid_property_graph },
    .{ "InvalidOwnerHistory", .invalid_owner_history },
    .{ "EmptyProducts", .empty_products },
    .{ "DuplicateProduct", .duplicate_product },
    .{ "EmptyTypes", .empty_types },
    .{ "DuplicateType", .duplicate_type },
    .{ "EmptyProperties", .empty_properties },
    .{ "DuplicateGlobalId", .duplicate_global_id },
    .{ "InsufficientEntropy", .insufficient_entropy },
    .{ "MissingEntropy", .missing_entropy },
    .{ "Frozen", .frozen },
    .{ "EditListRefused", .edit_list_refused },
    .{ "NotFrozen", .invalid_state },
    .{ "ModelEdited", .invalid_state },
    .{ "StringTooLong", .string_too_long },
    .{ "AttributeNotFound", .attribute_not_found },
    .{ "IdentityAttribute", .identity_attribute },
    .{ "StructuralAttribute", .structural_attribute },
    .{ "DuplicateAttribute", .duplicate_attribute },
    .{ "AmbiguousSelection", .ambiguous_selection },
    .{ "UnsupportedSchema", .invalid_value },
    .{ "InvalidBootstrap", .invalid_value },
    .{ "InvalidHeaderStamp", .invalid_value },
    .{ "MissingFileName", .invalid_value },
    .{ "InvalidMeshColumns", .invalid_value },
    .{ "InvalidMeshOffsets", .invalid_value },
    .{ "InvalidMeshIndex", .invalid_value },
    .{ "AuthoringRequiresSchema", .invalid_state },
    .{ "UnsupportedAuthoringType", .wrong_entity_type },
    .{ "MeshRequiresSchema", .invalid_value },
    // Columnar builder refusals (M5 PR 3), matching the TS builder codes.
    .{ "InvalidColumns", .invalid_columns },
    .{ "BrepIndexOutOfRange", .invalid_topology },
    .{ "BrepEmptyChildren", .invalid_topology },
    .{ "BrepOpenSolid", .invalid_topology },
    .{ "BrepMultipleOuterBounds", .invalid_topology },
    .{ "BrepMissingOuterBound", .invalid_topology },
    .{ "BrepDisconnectedShell", .invalid_topology },
    .{ "BrepUnusedRow", .invalid_topology },
    .{ "BrepUnpairedEdge", .invalid_topology },
    .{ "BrepLoopDiscontinuous", .invalid_topology },
    .{ "BrepSharedShellEdge", .invalid_topology },
    .{ "BrepEdgeOrientation", .invalid_topology },
    .{ "BrepTooFewPolyLoopPoints", .invalid_topology },
    .{ "BrepRepeatedPolyLoopVertex", .invalid_topology },
    .{ "BrepRepeatedPolyLoopPoint", .invalid_topology },
    .{ "BrepCoincidentPolyLoopEndpoints", .invalid_topology },
    .{ "InvalidBrepGeometry", .invalid_brep_geometry },
    .{ "BrepEncodingUnavailable", .brep_encoding_unavailable },
    .{ "InvalidSweptSolidColumns", .invalid_columns },
    .{ "InvalidProductColumns", .invalid_columns },
    .{ "InvalidProductNameColumns", .invalid_columns },
    .{ "InvalidMappedItemColumns", .invalid_columns },
    .{ "InvalidPlacementColumns", .invalid_columns },
    .{ "InvalidEntropyColumns", .invalid_columns },
    .{ "InvalidProfileRingColumns", .invalid_columns },
    .{ "InvalidDirection", .invalid_direction },
    .{ "InvalidPlacementAxes", .invalid_placement },
    .{ "InvalidProfileParameters", .invalid_profile },
    .{ "DegenerateProfileRing", .invalid_profile },
    .{ "SelfIntersectingProfileRing", .invalid_profile },
    .{ "ProfileVoidIntersectsOuter", .invalid_profile },
    .{ "ProfileVoidOutsideOuter", .invalid_profile },
    .{ "ProfileVoidsIntersect", .invalid_profile },
    .{ "ProfileTooComplex", .invalid_profile },
    .{ "ProfileCoordinateOutOfRange", .invalid_profile },
    .{ "InvalidExtrusionDirection", .invalid_sweep },
    .{ "InvalidExtrusionDepth", .invalid_sweep },
    .{ "InvalidRevolutionAxis", .invalid_sweep },
    .{ "InvalidRevolutionAngle", .invalid_sweep },
    .{ "RevolvedProfileVoidsUnsupported", .invalid_sweep },
    .{ "RevolutionAxisIntersectsProfile", .revolution_axis_clearance },
    .{ "RevolutionAxisTooCloseToProfile", .revolution_axis_clearance },
    .{ "InvalidRevolutionAngleUnit", .invalid_units },
    .{ "InvalidRevolutionLengthUnit", .invalid_units },
    .{ "InvalidProfileLengthUnit", .invalid_units },
    .{ "InvalidBodyContext", .invalid_body_context },
    .{ "EmptyRepresentation", .invalid_representation },
    .{ "InvalidRepresentationItems", .invalid_representation },
    .{ "DuplicateRepresentationItem", .invalid_representation },
    .{ "InvalidRepresentationItem", .invalid_representation },
    .{ "MixedRepresentationTypes", .invalid_representation },
    .{ "InvalidContainer", .invalid_container },
    .{ "InvalidContainerPlacement", .invalid_container },
    .{ "InvalidMappingScale", .invalid_mapping_scale },
    .{ "invalid_value", .invalid_value },
    .{ "invalid_statement", .invalid_value },
    .{ "InvalidValue", .invalid_value },
    .{ "MalformedValue", .invalid_value },
    .{ "InvalidUtf8", .invalid_value },
    .{ "InvalidIdentifier", .invalid_value },
    .{ "InvalidReference", .invalid_value },
    .{ "InvalidBinary", .invalid_value },
    .{ "NonFiniteReal", .invalid_value },
    .{ "ValueOutOfRange", .invalid_value },
    .{ "InvalidStatement", .invalid_value },
    .{ "InvalidCharacter", .invalid_value },
    .{ "MalformedToken", .invalid_value },
    .{ "UnexpectedEof", .invalid_value },
    .{ "InvalidNumber", .invalid_value },
    .{ "InvalidFloat", .invalid_value },
    .{ "Overflow", .invalid_value },
    .{ "InvalidRange", .invalid_value },
    .{ "IdMismatch", .invalid_value },
    .{ "WriteCheckFailed", .invalid_value },
    .{ "OffsetOutOfRange", .resource_limit },
    .{ "ResourceLimit", .resource_limit },
    .{ "OutputTooLarge", .resource_limit },
    .{ "ClearHistoryHeadroom", .resource_limit },
    .{ "ValueTooLarge", .resource_limit },
    .{ "IdOverflow", .resource_limit },
    .{ "SlotOverflow", .resource_limit },
    .{ "RevisionOverflow", .resource_limit },
    .{ "NestingLimit", .resource_limit },
    .{ "SaveIdOverflow", .resource_limit },
    .{ "RecordTooLarge", .resource_limit },
    .{ "NotStep", .parse_error },
    .{ "MissingSection", .parse_error },
    .{ "UnknownSchema", .parse_error },
    // M5 PR 5 element data: TS IfcParseError for a cyclic or deep complex graph.
    .{ "ComplexPropertyCycle", .parse_error },
    .{ "ComplexPropertyDepth", .parse_error },
    .{ "ComplexQuantityCycle", .parse_error },
    .{ "ComplexQuantityDepth", .parse_error },
    .{ "DuplicateId", .parse_error },
    .{ "ChunkPending", .save_chunk_pending },
    .{ "ChunkMismatch", .save_chunk_mismatch },
    .{ "NoPendingChunk", .save_chunk_mismatch },
    .{ "DeliveryIncomplete", .save_delivery_incomplete },
    .{ "WrongOwner", .wrong_owner },
    // M4-B live geometry reasons, shared with the WASM SDK's code table.
    .{ "IteratorActive", .invalid_state },
    .{ "IteratorClosed", .invalid_state },
    .{ "IteratorFailed", .invalid_state },
    .{ "GeometryTooLarge", .resource_limit },
    .{ "AddressWindow", .resource_limit },
    .{ "InvalidOptions", .invalid_value },
    .{ "CoverageIncomplete", .internal_error },
    .{ "SaveReleased", .save_released },
    .{ "SaveFailed", .save_failed },
    .{ "UnsupportedOperation", .unsupported_operation },
    .{ "NotAWall", .unsupported_operation },
    .{ "MeshHost", .unsupported_operation },
    .{ "ClippedSolid", .unsupported_operation },
    .{ "MappedRepresentation", .unsupported_operation },
    .{ "NonRectangularProfile", .unsupported_operation },
    .{ "NonVerticalExtrusion", .unsupported_operation },
    .{ "UnsupportedPlacement", .unsupported_operation },
    .{ "UnsupportedWindowFrame", .unsupported_operation },
    .{ "NotAWindow", .unsupported_operation },
    .{ "NotAStorey", .unsupported_operation },
    .{ "NotAGrid", .unsupported_operation },
    .{ "NotASlab", .unsupported_operation },
    .{ "NotADoor", .unsupported_operation },
    .{ "NotASpace", .unsupported_operation },
    .{ "NotARoof", .unsupported_operation },
    .{ "SameWallJoin", .unsupported_operation },
    .{ "CrossStoreyJoin", .unsupported_operation },
    .{ "DisjointWallElevation", .unsupported_operation },
    .{ "ParallelOrCollinearWalls", .unsupported_operation },
    .{ "AcuteWallJoin", .unsupported_operation },
    .{ "WallsDoNotMeet", .unsupported_operation },
    .{ "AmbiguousWallJunction", .unsupported_operation },
    .{ "InvalidJoinGeometry", .unsupported_operation },
    .{ "JoinClipsOpening", .unsupported_operation },
    .{ "JoinCollapsesWall", .unsupported_operation },
    .{ "NotAGableRoof", .unsupported_operation },
    .{ "WallOutsideRoofFootprint", .unsupported_operation },
    .{ "WallBelowRoof", .unsupported_operation },
    .{ "ClipErasesWall", .unsupported_operation },
    .{ "OpeningIntersectsRoofClip", .unsupported_operation },
    .{ "PointInsideWall", .unsupported_operation },
    .{ "OpenRoomBoundary", .unsupported_operation },
    .{ "DegenerateRoomBoundary", .unsupported_operation },
    .{ "RoomBoundaryTooComplex", .unsupported_operation },
    .{ "NotACurtainWall", .unsupported_operation },
    .{ "EmptyGridAxes", .unsupported_operation },
    .{ "DuplicateGridAxisTag", .unsupported_operation },
    .{ "UnsupportedGridAxis", .unsupported_operation },
    .{ "UnsupportedDoorFrame", .unsupported_operation },
    .{ "InvalidRoofPitch", .unsupported_operation },
    .{ "MaterialLayerSetThicknessLocked", .unsupported_operation },
    .{ "MissingOpening", .unsupported_operation },
    .{ "OpeningOutOfBounds", .invalid_argument },
    .{ "OverlappingOpening", .invalid_argument },
    .{ "AmbiguousParent", .unsupported_operation },
    .{ "MissingParent", .unsupported_operation },
    .{ "MissingModelContext", .unsupported_operation },
    .{ "AmbiguousModelContext", .unsupported_operation },
    .{ "MissingBodyContext", .unsupported_operation },
    .{ "AmbiguousBodyContext", .unsupported_operation },
    .{ "AmbiguousAxisContext", .unsupported_operation },
    .{ "UnresolvedLengthUnit", .unsupported_operation },
    .{ "AmbiguousLengthUnit", .unsupported_operation },
    .{ "CyclicAggregation", .unsupported_operation },
    .{ "InvalidDimensions", .invalid_argument },
    .{ "InvalidColour", .invalid_argument },
    .{ "MissingBody", .unsupported_operation },
    .{ "UnsupportedBody", .unsupported_operation },
    .{ "AmbiguousBody", .unsupported_operation },
    .{ "AmbiguousHost", .unsupported_operation },
    .{ "ProductHasOpenings", .invalid_argument },
    .{ "UnsupportedByogClass", .invalid_argument },
    .{ "UnsupportedBimOperation", .unsupported_operation },

    .{ "InvalidDestinationPath", .invalid_destination_path },
    .{ "DestinationChanged", .destination_changed },
    .{ "DestinationContentChanged", .destination_content_changed },
    .{ "DestinationIdentityUnavailable", .destination_identity_unavailable },
    .{ "IdentityUnsupported", .destination_identity_unavailable },
    .{ "DestinationExists", .destination_exists },
    .{ "DestinationInUse", .destination_in_use },
    .{ "ReplacementFailed", .replacement_failed },
    .{ "DestinationReadOnly", .replacement_failed },
    .{ "DestinationIsFolder", .replacement_failed },
    .{ "FileNotFound", .io_error },
    .{ "NameTooLong", .io_error },
    .{ "BadPathName", .io_error },
    .{ "AccessDenied", .io_error },
    .{ "PermissionDenied", .io_error },
    .{ "NotDir", .io_error },
    .{ "IsDir", .io_error },
    .{ "SystemResources", .io_error },
    .{ "Unexpected", .io_error },
    .{ "InputOutput", .io_error },
    .{ "SourceChanged", .io_error },
    .{ "ReadFailed", .io_error },
    .{ "WriteZero", .io_error },
    .{ "NoSpaceLeft", .io_error },
    .{ "ReadOnlyFileSystem", .io_error },
};
/// Pinned-view reasons (`native_edit_view.reason_entries`) share no key with
/// the base table.
pub const reasons = std.StaticStringMap(Status).initComptime(base_reason_entries ++ views.reason_entries ++ compare.reason_entries ++ points.reason_entries ++ transforms.reason_entries);
pub fn mapName(name: []const u8) Status {
    return reasons.get(name) orelse .internal_error;
}
fn map(err: anyerror) Status {
    return mapName(@errorName(err));
}
fn checkStatus(reason: checks.Reason) Status {
    return mapName(@tagName(reason));
}

pub const Context = struct {
    request_index: ?usize = null,
    column: []const u8 = "",
    required_bytes: ?u64 = null,
    ring: ?u64 = null,
    table_row: ?u64 = null,
    expected: ?u64 = null,
    current: ?u64 = null,
    detail: ?checks.Failure = null,
    entity: u64 = 0,
    attribute: ?u32 = null,
    guid: ?[]const u8 = null,
    /// The path of a file call. The reason then says what is wrong with it.
    file: ?struct { action: file_error.Action, path: []const u8 } = null,
    /// Optional human-readable error message (copied into `owned.message`).
    detail_message: ?[]const u8 = null,
    /// Optional explicit status override (e.g. open-time STEP parse errors map to `.parse_error`).
    code_override: ?Status = null,
    // Helper context. Text is copied into the owned error.
    product_index: ?usize = null,
    property_id: u64 = 0,
    property_set_id: u64 = 0,
    referenced_id: ?u64 = null,
    required_random_bytes: ?u64 = null,
    entity_type: ?[]const u8 = null,
    expected_type: ?[]const u8 = null,
    attribute_name: ?[]const u8 = null,
    expected_kind: ?[]const u8 = null,
    received_kind: ?[]const u8 = null,
    property_name: ?[]const u8 = null,
    set_name: ?[]const u8 = null,
    /// Complete refusal from the overlay, copied into the owned error.
    refusal: ?*const @import("edit/delete_check.zig").Refusal = null,
};
/// Copy the context's borrowed text into `scratch`, which outlives the call's
/// decoded values. Register with `errdefer` after the decoded values' cleanup
/// so it runs first. A field that cannot be copied is dropped.
pub fn ownText(context: *Context, scratch: std.mem.Allocator) void {
    inline for (.{ "entity_type", "expected_type", "attribute_name", "expected_kind", "received_kind", "property_name", "set_name", "guid" }) |field| {
        if (@field(context, field)) |text| @field(context, field) = scratch.dupe(u8, text) catch null;
    }
}

pub fn openParseCode(err: anyerror) ?Status {
    return switch (err) {
        error.MalformedToken,
        error.UnexpectedEof,
        error.NotStep,
        error.MissingSection,
        error.UnknownSchema,
        error.UnsupportedFeature,
        error.InvalidEncoding,
        error.DuplicateId,
        => .parse_error,
        else => null,
    };
}

pub fn fail(out: ?*?*Error, err: anyerror, context: Context) Status {
    last_reason = @errorName(err);
    const code = context.code_override orelse if (err == error.WriteCheckFailed and context.detail != null) checkStatus(context.detail.?.reason) else map(err);
    const target = out orelse return code;
    const owned = a.create(Error) catch return code;
    owned.* = .{ .view = .{
        .code = code,
        .reason = .from(if (context.detail) |d| @tagName(d.reason) else @errorName(err)),
        .request_index = context.request_index orelse absent,
        .current_revision = context.current orelse absent,
        .expected_revision = context.expected orelse absent,
        .entity_id = context.entity,
        .attribute_index = if (context.attribute) |index| index else absent,
        .required_random_bytes = context.required_bytes orelse absent,
        .ring_index = context.ring orelse absent,
        .table_row = context.table_row orelse absent,
    } };
    // Builder columns are static names; the view borrows them.
    if (context.column.len != 0) {
        owned.view.column = .from(context.column);
        var extra_buf: [320]u8 = undefined;
        const extra: []const u8 = if (context.detail_message) |msg|
            msg
        else if (context.received_kind) |val| blk: {
            if (std.mem.eql(u8, context.column, "predefinedTypes")) {
                if (context.entity_type) |et|
                    break :blk std.fmt.bufPrint(&extra_buf, "{s} has no {s}", .{ et, val }) catch val;
            }
            if (std.mem.eql(u8, context.column, "objectTypes") and std.ascii.eqlIgnoreCase(val, "USERDEFINED")) {
                break :blk "USERDEFINED requires objectTypes";
            }
            break :blk val;
        } else "";
        owned.view.reason = .from(if (context.request_index) |row|
            if (extra.len != 0)
                std.fmt.bufPrint(&owned.message, "{s}: column \"{s}\", row {d}: {s}", .{ @errorName(err), context.column, row, extra }) catch unreachable
            else
                std.fmt.bufPrint(&owned.message, "{s}: column \"{s}\", row {d}", .{ @errorName(err), context.column, row }) catch unreachable
        else if (extra.len != 0)
            std.fmt.bufPrint(&owned.message, "{s}: column \"{s}\": {s}", .{ @errorName(err), context.column, extra }) catch unreachable
        else
            std.fmt.bufPrint(&owned.message, "{s}: column \"{s}\"", .{ @errorName(err), context.column }) catch unreachable);
    }
    if (context.file) |file| if (file_error.describe(&owned.message, err, file.action, file.path)) |reason| {
        owned.view.reason = .from(reason);
    };
    if (context.column.len == 0) if (context.detail_message) |msg| {
        const n = @min(msg.len, owned.message.len);
        @memcpy(owned.message[0..n], msg[0..n]);
        owned.view.reason = .from(owned.message[0..n]);
    };
    const unknown: ?struct { []const u8, []const u8 } = switch (err) {
        error.UnknownEntity => if (context.guid) |guid| .{ "GlobalId ", guid } else null,
        error.UnknownAttribute => if (context.attribute_name) |name| .{ "", name } else null,
        else => null,
    };
    if (unknown) |found| {
        const kind, const name = found;
        const shown = name[0..@min(name.len, 64)];
        const reason = std.fmt.bufPrint(&owned.message, "{s}: {s}\"{f}\"{s}", .{
            @errorName(err), kind, std.zig.fmtString(shown), if (shown.len == name.len) "" else "...",
        }) catch unreachable;
        owned.view.reason = .from(reason);
    }
    if (context.detail) |*detail| {
        const v = &owned.view;
        v.entity_id = detail.entity;
        if (detail.attribute) |index| v.attribute_index = index;
        if (detail.requested_attribute) |index| v.requested_attribute_index = index;
        v.referenced_id = detail.referenced_id orelse 0;
        if (detail.record_arity) |n| v.record_arity = n;
        if (detail.schema_arity) |n| v.schema_arity = n;
        var spare: []u8 = &owned.strings;
        v.entity_type = copyText(&spare, detail.entity_type);
        v.expected_type = copyText(&spare, detail.expected_type);
        v.attribute_name = copyText(&spare, detail.attribute_name);
        v.requested_attribute_name = copyText(&spare, detail.requested_attribute_name);
        v.expected_kind = copyText(&spare, detail.expected_kind);
        v.received_kind = copyText(&spare, detail.receivedKindText());
    }
    helperContext(owned, context);
    target.* = owned;
    return code;
}
fn helperContext(owned: *Error, context: Context) void {
    const v = &owned.view;
    if (context.product_index) |index| v.product_index = index;
    if (context.property_id != 0) v.property_id = context.property_id;
    if (context.property_set_id != 0) v.property_set_id = context.property_set_id;
    if (context.referenced_id) |id| v.referenced_id = id;
    if (context.required_random_bytes) |n| v.required_random_bytes = n;
    if (v.entity_id == 0) v.entity_id = context.entity;
    // Copy behind any detail text already placed in the buffer.
    var used: usize = 0;
    inline for (.{ "entity_type", "expected_type", "attribute_name", "requested_attribute_name", "expected_kind", "received_kind", "property_name", "set_name" }) |field| {
        const bytes = @field(v, field);
        if (bytes.ptr) |ptr| {
            const start = @intFromPtr(ptr) - @intFromPtr(&owned.strings);
            if (start < owned.strings.len) used = @max(used, start + @as(usize, @intCast(bytes.len)));
        }
    }
    var spare: []u8 = owned.strings[used..];
    inline for (.{ "entity_type", "expected_type", "attribute_name", "expected_kind", "received_kind", "property_name", "set_name" }) |field| {
        if (@field(v, field).len == 0) @field(v, field) = copyText(&spare, @field(context, field));
    }
    // The complete list is diagnostic: without memory for it the status and
    // the rest of the error stand, and error_referrers reports count 0 of total.
    if (context.refusal) |refusal| {
        owned.referrer_total = refusal.total;
        owned.referrers = helpers.ReferrerList.create(refusal) catch null;
    }
}
fn copyText(spare: *[]u8, text: ?[]const u8) Bytes {
    const source = text orelse return .{};
    if (source.len > spare.len) return .{};
    const dest = spare.*[0..source.len];
    @memcpy(dest, source);
    spare.* = spare.*[source.len..];
    return .from(dest);
}
pub fn reset(out: ?*?*Error) void {
    if (out) |target| target.* = null;
    last_reason = null;
}
pub fn readOptions(input: ?*const Options, allowed_flags: u32, opening: bool) !Options {
    const options = input orelse return .{};
    if (options.abi_version != 1 or options.descriptor_size < @sizeOf(Options) or options.reserved != 0 or options.reserved_flags != 0) return error.InvalidArgument;
    if (options.flags & ~allowed_flags != 0 or (!opening and options.memory_cap_bytes != 0)) return error.InvalidArgument;
    return options.*;
}
pub fn expected(options: Options) ?u64 {
    return if (options.flags & expected_flag != 0) options.expected_revision else null;
}

pub export fn slopifc_native_edit_abi_version() u32 {
    return 3;
}
/// Session ABI, committed reads and guarded path publication (bits 0-6).
/// #386 (M5-2) owns bits 7-13 and #391 (M5-3) bits 14-20; M6 A1a pinned
/// views take bit 21, Grasshopper E2 (#394) bits 22-23, the M5-2b edit
/// ledger bit 24, M6 A1b live validation bit 25, M7 C3a Compare bit 26
/// and the M5-2c enumeration registry bit 27. M5 PR 5 adds element data (28) and
/// eager attach (29).
pub const session_features: u64 = 0x7f;
pub export fn slopifc_native_edit_features() u64 {
    // Session ABI, committed reads and guarded path publication (bits 0-6),
    // M5 PR 2 helpers and staged commands (7-13), M5 PR 3 creation,
    // bootstrap, transactions and builders (14-20), M6 A1a pinned views (21),
    // GH E2 frozen base, overlays and edit lists (22-23), M5 PR 2b edit ledger
    // (24), M6 A1b live validation (25), M7 C3a Compare (26), M5 PR 2c enumeration values (27) and
    // M5 PR 5 element data (28) and eager attach (29), and M6 A3 transforms (31).
    return session_features | helpers.features | @import("native_edit_commands.zig").feature_staged_commands | create.features | views.feature_bit | @import("native_edit_list.zig").features | ledger.feature_edit_ledger | live_validation.feature_bit | compare.feature_bit | compare.head_feature_bit | enumerations.feature_bit | enumerations.type_attributes_bit | enumerations.schema_inspection_bit | element_data.feature_element_data | attach.feature_attach | transforms.feature_bit;
}
pub export fn slopifc_native_edit_value_wire_version() u32 {
    return 1;
}
pub export fn slopifc_native_edit_last_error() ?[*:0]const u8 {
    return last_reason;
}
pub export fn slopifc_native_edit_error_view(handle: ?*const Error, out: ?*ErrorView, capacity: u32) Status {
    const err = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    // 272 bytes, the layout before `column` and `ring_index`, is the minimum.
    return copyView(ErrorView, err.view, target, capacity, @offsetOf(ErrorView, "column"));
}
/// Copy the first min(capacity, size) bytes of a view, so a larger view stays
/// readable by callers built against a smaller one. `descriptor_size`
/// reports the bytes written. Capacities below `minimum` are refused.
pub fn copyView(comptime T: type, view: T, target: *T, capacity: u32, minimum: usize) Status {
    if (capacity < minimum) return .invalid_argument;
    const n: usize = @min(capacity, @sizeOf(T));
    var copy = view;
    copy.descriptor_size = @intCast(n);
    @memcpy(@as([*]u8, @ptrCast(target))[0..n], std.mem.asBytes(&copy)[0..n]);
    return .ok;
}
pub export fn slopifc_native_edit_error_release(handle: ?*Error) void {
    if (handle) |err| {
        if (err.referrers) |list| list.destroy();
        a.destroy(err);
    }
}
pub export fn slopifc_native_edit_result_view(handle: ?*const Result, out: ?*session.ResultView, capacity: u32) Status {
    const result = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    if (capacity < @sizeOf(session.ResultView)) return .invalid_argument;
    target.* = result.view;
    return .ok;
}
pub export fn slopifc_native_edit_result_release(handle: ?*Result) void {
    if (handle) |result| result.release();
}
pub export fn slopifc_native_edit_cancel_create(out: ?*?*Cancellation) Status {
    const target = out orelse return .invalid_argument;
    target.* = null;
    const token = a.create(Cancellation) catch return .out_of_memory;
    token.* = .{};
    target.* = token;
    return .ok;
}
pub export fn slopifc_native_edit_cancel_request(token: ?*Cancellation) void {
    if (token) |t| t.requested.store(1, .release);
}
pub export fn slopifc_native_edit_cancel_release(token: ?*Cancellation) void {
    Cancellation.release(token);
}

fn open(data: Bytes, input: ?*const Options, from_path: bool, detail: *records.OpenErrorDetail) !*Owner {
    const options = try readOptions(input, 0, true);
    const bytes = try data.slice();
    try Cancellation.check(options.cancellation);
    if (from_path and (bytes.len == 0 or std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes))) return error.InvalidArgument;
    const owner = try Owner.create(options.memory_cap_bytes);
    errdefer a.destroy(owner);
    const source = if (from_path) try session.readSource(owner, bytes, options.cancellation) else try session.copySource(owner, bytes, options.cancellation);
    try owner.loadWithDetail(source, options.cancellation, detail);
    return owner;
}
fn openAbi(data: Bytes, options: ?*const Options, from_path: bool, out: ?*?*Owner, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    var detail: records.OpenErrorDetail = .{};
    target.* = open(data, options, from_path, &detail) catch |err|
        return fail(err_out, err, .{
            .file = if (from_path) .{ .action = .open, .path = data.slice() catch "" } else null,
            .detail_message = detail.slice(),
            .code_override = openParseCode(err),
        });
    return .ok;
}
pub export fn slopifc_native_edit_open_bytes(data: ?[*]const u8, len: u64, options: ?*const Options, out: ?*?*Owner, err_out: ?*?*Error) Status {
    return openAbi(.{ .ptr = data, .len = len }, options, false, out, err_out);
}
pub export fn slopifc_native_edit_open_path(name: ?[*]const u8, len: u64, options: ?*const Options, out: ?*?*Owner, err_out: ?*?*Error) Status {
    return openAbi(.{ .ptr = name, .len = len }, options, true, out, err_out);
}
pub export fn slopifc_native_edit_close(owner: ?*Owner) void {
    _ = slopifc_native_edit_close_checked(owner, null);
}

pub export fn slopifc_native_edit_close_checked(owner: ?*Owner, err_out: ?*?*Error) Status {
    reset(err_out);
    if (compare.inAdmissionCallback()) return fail(err_out, error.InvalidState, .{});
    if (owner) |model| model.close();
    return .ok;
}
pub export fn slopifc_native_edit_retain(owner: ?*Owner) void {
    if (owner) |model| model.retain();
}
pub export fn slopifc_native_edit_release(owner: ?*Owner) void {
    if (owner) |model| model.release();
}
pub export fn slopifc_native_edit_is_closed(owner: ?*const Owner) u32 {
    return if (owner) |model| @intFromBool(model.isClosed()) else 1;
}
pub export fn slopifc_native_edit_get_revision(owner: ?*Owner, out: ?*u64, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkOpen() catch |err| return fail(err_out, err, .{});
    target.* = model.overlay.revision;
    return .ok;
}

const Query = enum { state, summary, preflight };
fn inspect(model: *Owner, query: Query) !*Result {
    if (query != .state) try model.checkOpen();
    if (query == .summary) return model.changeSummary();
    // A head snapshot that only the cache holds must not hide reclaimable
    // bodies. One that other pins hold stays, so they keep sharing it.
    if (query == .preflight) model.pins.invalidateUnshared();
    const preflight: overlay.EditOverlay.ClearPreflight = if (query == .preflight) preflight: {
        const first = try model.overlay.nativeClearPreflight(model.budget.headroom());
        if (first.fits == 0 and model.budget.cap != 0 and model.reclaimCachesForRetry()) {
            break :preflight try model.overlay.nativeClearPreflight(model.budget.headroom());
        }
        break :preflight first;
    } else .{};
    const result = try Result.create(if (query == .state) 1 else 4, 0);
    result.view.state = model.state();
    if (query == .state) result.view.history_bytes = model.overlay.nativeHistoryBytes();
    result.view.preflight = preflight;
    return result;
}
fn inspectAbi(owner: ?*Owner, query: Query, out: ?*?*Result, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    target.* = inspect(model, query) catch |err| return fail(err_out, err, .{});
    return .ok;
}
pub export fn slopifc_native_edit_get_state(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    return inspectAbi(owner, .state, out, err_out);
}
/// O(1) counter read without allocating a result or walking live entries for
/// `history_bytes`. Safe on open, frozen, and closed models.
pub export fn slopifc_native_edit_read_state(owner: ?*Owner, out: ?*session.State, capacity: u32, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    if (capacity < @sizeOf(session.State)) return fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    target.* = model.state();
    return .ok;
}
pub export fn slopifc_native_edit_get_change_summary(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    return inspectAbi(owner, .summary, out, err_out);
}
pub export fn slopifc_native_edit_can_clear_history(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    return inspectAbi(owner, .preflight, out, err_out);
}

pub export fn slopifc_native_edit_result_read_view(handle: ?*const Result, out: ?*session.ReadView, capacity: u32) Status {
    const result = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    if (capacity < @sizeOf(session.ReadView)) return .invalid_argument;
    const read = result.read orelse return .invalid_argument;
    target.* = read.view;
    return .ok;
}

pub export fn slopifc_native_edit_cursor_begin(owner: ?*Owner, out: ?*session.Cursor, capacity: u32, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    if (capacity < @sizeOf(session.Cursor)) return fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkOpen() catch |err| return fail(err_out, err, .{});
    target.* = model.cursor();
    return .ok;
}

fn readAbi(owner: ?*Owner, input: anyerror!reads.Query, out: ?*?*Result, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    const query = input catch |err| return fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkOpen() catch |err| return fail(err_out, err, .{});
    var context: Context = switch (query) {
        .entities => |page| .{ .expected = page.cursor.revision, .current = model.overlay.revision },
        .find => |id| .{ .entity = id },
        .find_guid => |guid| .{ .guid = guid },
        .attribute_name => |attribute| .{ .entity = attribute.id, .attribute = attribute.index },
        .value => |attribute| .{ .entity = attribute.id, .attribute = if (attribute.path.len > 0) attribute.path[0] else null },
        else => .{},
    };
    var failed_metadata: ?reads.MetadataRequest = null;
    target.* = reads.execute(model, query, &failed_metadata) catch |err| {
        if (failed_metadata) |request| {
            context.entity = request.id;
            context.request_index = request.index;
        }
        return fail(err_out, err, context);
    };
    return .ok;
}

pub fn readSlice(comptime T: type, ptr: ?[*]const T, count: u64) ![]const T {
    if (count == 0) return &.{};
    if (count > std.math.maxInt(usize) / @sizeOf(T)) return error.InvalidArgument;
    return (ptr orelse return error.InvalidArgument)[0..@intCast(count)];
}

fn entityPage(cursor: ?*const session.Cursor, limit: u32) !reads.Query {
    return .{ .entities = .{ .cursor = (cursor orelse return error.InvalidArgument).*, .limit = limit } };
}

pub export fn slopifc_native_edit_read_entities(owner: ?*Owner, cursor: ?*const session.Cursor, limit: u32, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, entityPage(cursor, limit), out, err_out);
}
pub export fn slopifc_native_edit_find_entity(owner: ?*Owner, id: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, .{ .find = id }, out, err_out);
}
fn byGuid(ptr: ?[*]const u8, len: u64) !reads.Query {
    return .{ .find_guid = try readSlice(u8, ptr, len) };
}
pub export fn slopifc_native_edit_find_element_by_guid(owner: ?*Owner, guid: ?[*]const u8, len: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, byGuid(guid, len), out, err_out);
}
fn metadata(ids: ?[*]const u64, count: u64, cancellation: ?*Cancellation) !reads.Query {
    return .{ .metadata = .{ .ids = try readSlice(u64, ids, count), .cancellation = cancellation } };
}
pub export fn slopifc_native_edit_project_metadata(owner: ?*Owner, ids: ?[*]const u64, count: u64, cancellation: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, metadata(ids, count, cancellation), out, err_out);
}
pub export fn slopifc_native_edit_get_type_counts(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, .type_counts, out, err_out);
}
fn byType(ptr: ?[*]const u8, len: u64, include_subtypes: u32) !reads.Query {
    if (include_subtypes > 1) return error.InvalidArgument;
    const name = try readSlice(u8, ptr, len);
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidArgument;
    return .{ .by_type = .{ .name = name, .include_subtypes = include_subtypes == 1 } };
}
pub export fn slopifc_native_edit_query_type(owner: ?*Owner, name: ?[*]const u8, len: u64, include_subtypes: u32, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, byType(name, len, include_subtypes), out, err_out);
}
pub export fn slopifc_native_edit_get_schema(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, .schema, out, err_out);
}
/// Opening record count and distinct opaque type names as JSON.
pub export fn slopifc_native_edit_get_open_diagnostics(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, .open_diagnostics, out, err_out);
}
pub export fn slopifc_native_edit_get_attribute_name(owner: ?*Owner, id: u64, index: u32, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, .{ .attribute_name = .{ .id = id, .index = index } }, out, err_out);
}
fn valueAt(id: u64, path_indices: ?[*]const u32, count: u64) !reads.Query {
    return .{ .value = .{ .id = id, .path = try readSlice(u32, path_indices, count) } };
}
pub export fn slopifc_native_edit_read_value(owner: ?*Owner, id: u64, path_indices: ?[*]const u32, count: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, valueAt(id, path_indices, count), out, err_out);
}
/// Retains and locks an open owner for one call. Pair with leave.
fn enter(owner: ?*Owner) !*Owner {
    const model = owner orelse return error.InvalidArgument;
    model.retain();
    model.lock();
    errdefer leave(model);
    try model.checkOpen();
    return model;
}
fn leave(model: *Owner) void {
    model.unlock();
    model.release();
}
/// The value as the descriptor that slopifc_native_value fills. `storage`
/// receives the owner of its text or bytes, or null when it has none.
pub export fn slopifc_native_edit_value(owner: ?*Owner, id: u64, path_indices: ?[*]const u32, count: u64, value: ?*c.Value, storage: ?*?*Result, err_out: ?*?*Error) Status {
    reset(err_out);
    const output = value orelse return fail(err_out, error.InvalidArgument, .{});
    const owned = storage orelse return fail(err_out, error.InvalidArgument, .{});
    output.* = .{};
    owned.* = null;
    const indices = readSlice(u32, path_indices, count) catch |err| return fail(err_out, err, .{});
    const model = enter(owner) catch |err| return fail(err_out, err, .{});
    defer leave(model);
    owned.* = reads.describeValue(model, id, indices, &output.value) catch |err| {
        output.* = .{};
        return fail(err_out, err, .{ .entity = id, .attribute = if (indices.len > 0) indices[0] else null });
    };
    return .ok;
}
/// Writes 1 when the entity has the named type or a subtype of it.
pub export fn slopifc_native_edit_is_a(owner: ?*Owner, id: u64, name: ?[*]const u8, len: u64, out: ?*u32, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = 0;
    const type_name = readSlice(u8, name, len) catch |err| return fail(err_out, err, .{});
    const model = enter(owner) catch |err| return fail(err_out, err, .{});
    defer leave(model);
    target.* = @intFromBool(reads.isA(model, id, type_name) catch |err| return fail(err_out, err, .{ .entity = id }));
    return .ok;
}
fn semantics(ids: ?[*]const u64, count: u64, include_type: u32, cancellation: ?*Cancellation, binary: bool) !reads.Query {
    if (include_type > 1) return error.InvalidArgument;
    return .{ .semantics = .{ .ids = try readSlice(u64, ids, count), .include_type = include_type == 1, .cancellation = cancellation, .binary = binary } };
}
pub export fn slopifc_native_edit_query_semantics(owner: ?*Owner, ids: ?[*]const u64, count: u64, include_type: u32, cancellation: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, semantics(ids, count, include_type, cancellation, false), out, err_out);
}
/// The same selection as query_semantics, as semantic binary format 1 bytes.
pub export fn slopifc_native_edit_query_semantics_binary(owner: ?*Owner, ids: ?[*]const u64, count: u64, include_type: u32, cancellation: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, semantics(ids, count, include_type, cancellation, true), out, err_out);
}
pub export fn slopifc_native_edit_get_source_digest(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, .source_digest, out, err_out);
}
fn diffQuery(baseline: u32) !reads.Query {
    return .{ .diff = std.enums.fromInt(@import("edit/diff.zig").Baseline, baseline) orelse return error.InvalidArgument };
}
pub export fn slopifc_native_edit_diff(owner: ?*Owner, baseline: u32, out: ?*?*Result, err_out: ?*?*Error) Status {
    return readAbi(owner, diffQuery(baseline), out, err_out);
}

pub fn stage(model: *Owner, attr: Attribute) !void {
    if (attr.abi_version != 1 or attr.descriptor_size != @sizeOf(Attribute) or attr.reserved != 0 or attr.value_wire_version != 1) return error.InvalidArgument;
    if (attr.entity_id == 0) return error.InvalidEntityId;
    var decoded = try overlay.values.decode(model.budget.allocator(), try attr.value.slice());
    defer decoded.deinit();
    try checks.set(&model.overlay, model.base(), attr.entity_id, attr.attribute_index, decoded.value);
}

fn commit(model: *Owner, attrs: []const Attribute, options: Options, context: *Context) !*Result {
    try model.checkMutable();
    try model.checkRevision(expected(options));
    try Cancellation.check(options.cancellation);
    const result = try Result.create(2, attrs.len);
    errdefer result.release();
    const old = model.cursor();
    const retry_mark = model.retryMark();
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        commitAttempt(model, attrs, options, result, old, context) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                context.* = saved_context;
                continue;
            }
            return err;
        };
        break;
    }
    return result;
}

fn commitAttempt(model: *Owner, attrs: []const Attribute, options: Options, result: *Result, old: session.Cursor, context: *Context) !void {
    try model.overlay.begin();
    errdefer model.overlay.abort();
    for (attrs, 0..) |attr, i| {
        try Cancellation.check(options.cancellation);
        stage(model, attr) catch |err| {
            context.request_index = i;
            context.entity = attr.entity_id;
            context.attribute = attr.attribute_index;
            context.detail = model.overlay.last_write_failure;
            return err;
        };
    }
    try Cancellation.check(options.cancellation);
    try model.checkOpen();
    const summary = model.overlay.commit(model.base()) catch |err| {
        if (model.overlay.last_write_failure) |detail| {
            context.detail = detail;
            var i = attrs.len;
            while (i != 0) {
                i -= 1;
                if (attrs[i].entity_id == detail.entity and attrs[i].attribute_index == detail.attribute) {
                    context.request_index = i;
                    break;
                }
            }
        }
        return err;
    };
    model.mutation(result, summary, old);
}
pub export fn slopifc_native_edit_commit(owner: ?*Owner, attrs: ?[*]const Attribute, count: u64, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    const options = readOptions(input, expected_flag, false) catch |err| return fail(err_out, err, .{});
    if (count > std.math.maxInt(usize) / @sizeOf(Attribute)) return fail(err_out, error.ResourceLimit, .{});
    const rows = if (count == 0) &.{} else (attrs orelse return fail(err_out, error.InvalidArgument, .{}))[0..@intCast(count)];
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = expected(options), .current = model.overlay.revision };
    target.* = commit(model, rows, options, &context) catch |err| return fail(err_out, err, context);
    return .ok;
}

const History = enum { undo, redo, clear };
fn history(model: *Owner, operation: History, options: Options) !*Result {
    try model.checkMutable();
    try model.checkRevision(expected(options));
    try Cancellation.check(options.cancellation);
    const o = &model.overlay;
    if (o.pending != null) return error.TransactionActive;
    const count = switch (operation) {
        .undo => if (o.cursor > 0) o.history.items[o.timeline.items[o.cursor - 1]].ids.items.len else return error.NoUndo,
        .redo => if (o.cursor < o.timeline.items.len) o.history.items[o.timeline.items[o.cursor]].ids.items.len else return error.NoRedo,
        .clear => 0,
    };
    const result = try Result.create(2, count);
    errdefer result.release();
    const old = model.cursor();
    // As for the preflight. A failed clear keeps a shared head, and a
    // successful one advances the stamp, so `mutation` drops the head.
    if (operation == .clear) model.pins.invalidateUnshared();
    const retry_mark = model.retryMark();
    var attempt: u8 = 0;
    const summary = while (true) : (attempt += 1) {
        break (switch (operation) {
            .undo => o.undo(),
            .redo => o.redo(),
            .clear => o.nativeClearHistory(model.budget.headroom()),
        }) catch |err| {
            if (attempt == 0 and (err == error.OutOfMemory or (operation == .clear and err == error.ClearHistoryHeadroom))) {
                if (model.recoverFromOom(retry_mark)) continue;
            }
            return err;
        };
    };
    model.mutation(result, summary, old);
    return result;
}
fn historyAbi(owner: ?*Owner, input: ?*const Options, operation: History, out: ?*?*Result, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    const options = readOptions(input, expected_flag, false) catch |err| return fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    target.* = history(model, operation, options) catch |err| return fail(err_out, err, .{ .expected = expected(options), .current = model.overlay.revision });
    return .ok;
}
pub export fn slopifc_native_edit_undo(owner: ?*Owner, options: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return historyAbi(owner, options, .undo, out, err_out);
}
pub export fn slopifc_native_edit_redo(owner: ?*Owner, options: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return historyAbi(owner, options, .redo, out, err_out);
}
pub export fn slopifc_native_edit_clear_history(owner: ?*Owner, options: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    return historyAbi(owner, options, .clear, out, err_out);
}

fn begin(model: *Owner, options: Options, chunk_size: usize) !*Save {
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    return Save.begin(model, expected(options), options.cancellation, chunk_size);
}
pub export fn slopifc_native_edit_save_begin(owner: ?*Owner, chunk_size: u32, input: ?*const Options, out: ?*?*Save, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    const options = readOptions(input, expected_flag, false) catch |err| return fail(err_out, err, .{});
    target.* = begin(model, options, if (chunk_size == 0) session.default_chunk else chunk_size) catch |err| return fail(err_out, err, .{});
    return .ok;
}
pub export fn slopifc_native_edit_save_next(handle: ?*Save, out: ?*?*Result, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const save = handle orelse return fail(err_out, error.InvalidArgument, .{});
    save.retain();
    defer save.release();
    target.* = save.next() catch |err| return fail(err_out, err, .{});
    return .ok;
}
pub export fn slopifc_native_edit_save_accept(handle: ?*Save, ordinal: u64, err_out: ?*?*Error) Status {
    reset(err_out);
    const save = handle orelse return fail(err_out, error.InvalidArgument, .{});
    save.retain();
    defer save.release();
    save.accept(ordinal) catch |err| return fail(err_out, err, .{});
    return .ok;
}
pub export fn slopifc_native_edit_mark_saved(owner: ?*Owner, handle: ?*Save, input: ?*const Options, err_out: ?*?*Error) Status {
    reset(err_out);
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    const save = handle orelse return fail(err_out, error.InvalidArgument, .{});
    save.retain();
    defer save.release();
    if (model != save.owner) return fail(err_out, error.WrongOwner, .{});
    const options = readOptions(input, expected_flag, false) catch |err| return fail(err_out, err, .{});
    model.lock();
    defer model.unlock();
    Cancellation.check(options.cancellation) catch |err| return fail(err_out, err, .{});
    save.mark(expected(options)) catch |err| return fail(err_out, err, .{ .expected = expected(options), .current = model.overlay.revision });
    return .ok;
}
pub export fn slopifc_native_edit_release_save(handle: ?*Save) void {
    if (handle) |save| {
        save.revoked.store(true, .release);
        save.release();
    }
}
fn buffered(model: *Owner, options: Options, out: *?*Result) !*Save {
    const save = try begin(model, options, session.default_chunk);
    errdefer save.release();
    const result = try Result.create(6, 0);
    errdefer result.release();
    result.bytes = try a.alloc(u8, @intCast(save.length));
    var offset: usize = 0;
    while (try save.next()) |chunk| {
        defer chunk.release();
        @memcpy(result.bytes[offset..][0..chunk.bytes.len], chunk.bytes);
        try save.accept(chunk.view.ordinal);
        offset += chunk.bytes.len;
    }
    result.view.bytes = .from(result.bytes);
    out.* = result;
    return save;
}
pub export fn slopifc_native_edit_save_buffered(owner: ?*Owner, input: ?*const Options, bytes_out: ?*?*Result, save_out: ?*?*Save, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = bytes_out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const receipt = save_out orelse return fail(err_out, error.InvalidArgument, .{});
    receipt.* = null;
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    const options = readOptions(input, expected_flag, false) catch |err| return fail(err_out, err, .{});
    receipt.* = buffered(model, options, target) catch |err| return fail(err_out, err, .{});
    return .ok;
}

/// The outcome describes the installed file. A failed save has none: nothing
/// was installed and the model is as unsaved as before.
pub export fn slopifc_native_edit_save_publish_path(owner: ?*Owner, name: ?[*]const u8, len: u64, input: ?*const Options, outcome: ?*?*path.Outcome, err_out: ?*?*Error) Status {
    return slopifc_native_edit_save_publish_path_ex(owner, name, len, input, null, null, 0, outcome, err_out);
}
pub export fn slopifc_native_edit_save_publish_path_ex(owner: ?*Owner, name: ?[*]const u8, len: u64, input: ?*const Options, identity: ?*const path.PathIdentity, digest: ?*const [32]u8, flags: u32, outcome: ?*?*path.Outcome, err_out: ?*?*Error) Status {
    reset(err_out);
    const result_out = outcome orelse return fail(err_out, error.InvalidArgument, .{});
    result_out.* = null;
    if (flags & ~@as(u32, 1) != 0) return fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return fail(err_out, error.InvalidArgument, .{});
    const settings = readOptions(input, expected_flag | no_replace_flag, false) catch |err| return fail(err_out, err, .{});
    const options: path.Options = .{
        .expected = expected(settings),
        .cancellation = settings.cancellation,
        .replace = settings.flags & no_replace_flag == 0,
        .acknowledge = flags == 0,
        .destination = identity,
        .current_digest = if (digest) |sha256| sha256.* else null,
    };
    // An acknowledged publication would move a frozen model's saved revision.
    if (options.acknowledge and @atomicLoad(bool, &model.frozen, .acquire)) return fail(err_out, error.Frozen, .{});
    const destination = (Bytes{ .ptr = name, .len = len }).slice() catch |err| return fail(err_out, err, .{});
    model.retain();
    defer model.release();
    result_out.* = path.publish(model, destination, options) catch |err|
        return fail(err_out, err, .{ .expected = options.expected, .file = .{ .action = .save, .path = destination } });
    return .ok;
}
pub export fn slopifc_native_edit_path_identity(name: ?[*]const u8, len: u64, out: ?*?*path.PathIdentity, err_out: ?*?*Error) Status {
    reset(err_out);
    const target = out orelse return fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const destination = (Bytes{ .ptr = name, .len = len }).slice() catch |err| return fail(err_out, err, .{});
    target.* = path.PathIdentity.capture(destination) catch |err| return fail(err_out, err, .{ .file = .{ .action = .save, .path = destination } });
    return .ok;
}
pub export fn slopifc_native_edit_path_identity_view(identity: ?*const path.PathIdentity, out: ?*path.IdentityView, capacity: u32) Status {
    const handle = identity orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    if (capacity < @sizeOf(path.IdentityView)) return .invalid_argument;
    target.* = handle.view();
    return .ok;
}
pub export fn slopifc_native_edit_path_identity_release(identity: ?*path.PathIdentity) void {
    if (identity) |handle| handle.release();
}
pub export fn slopifc_native_edit_path_outcome_view(handle: ?*const path.Outcome, out: ?*path.View, capacity: u32) Status {
    const result = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    if (capacity < @sizeOf(path.View)) return .invalid_argument;
    target.* = result.view;
    return .ok;
}
pub export fn slopifc_native_edit_path_outcome_release(handle: ?*path.Outcome) void {
    if (handle) |outcome| outcome.release();
}

const views = @import("native_edit_view.zig");
const compare = @import("native_edit_compare.zig");
const points = @import("native_edit_points.zig");
const ledger = @import("native_edit_ledger.zig");
const live_validation = @import("native_edit_validate.zig");
const enumerations = @import("native_edit_enumerations.zig");
const element_data = @import("native_edit_element_data.zig");
const attach = @import("native_edit_attach.zig");
const transforms = @import("native_edit_transform.zig");
comptime {
    _ = transforms;
    _ = element_data;
    _ = attach;
    _ = views;
    _ = compare;
    _ = points;
    _ = ledger;
    _ = live_validation;
    _ = @import("native_edit_ids.zig");
    _ = @import("native_edit_bim.zig");
    _ = @import("native_edit_tables.zig");
    _ = enumerations;
}

test {
    _ = @import("native_edit_list.zig");
    _ = @import("native_edit_tests.zig");
    _ = @import("native_edit_compare_tests.zig");
    _ = @import("native_edit_validate_tests.zig");
    _ = ledger;
}
pub const testing = if (@import("builtin").is_test) struct {
    pub const AttributeEdit = Attribute;
    pub const EditOptions = Options;
    pub const EditStatus = Status;
    pub const EditError = Error;
    pub const EditErrorView = ErrorView;
} else struct {};

pub const feature_byog: u64 = 1 << 35;
