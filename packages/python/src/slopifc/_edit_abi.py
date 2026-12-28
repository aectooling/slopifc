"""ctypes mirror of the native edit ABI v1 in ``include/slopifc_native.h``.

Layouts are pinned by ``tests/test_smoke.py`` against the C header sizes.
Everything here is private; ``slopifc.edit`` is the public surface.
"""

from __future__ import annotations

import ctypes
import threading

_u8 = ctypes.c_uint8
_u32 = ctypes.c_uint32
_u64 = ctypes.c_uint64
_i32 = ctypes.c_int32
_i64 = ctypes.c_int64
_ptr = ctypes.c_void_p

ABI_VERSION = 3
# Every descriptor carries its own version.
DESCRIPTOR_VERSION = 1
VALUE_WIRE_VERSION = 1
ABSENT = 2**64 - 1

# SlopIfcEditStatus. Names are the stable lower-case codes; REFERRERS_BLOCKED
# surfaces as the TS code ``entity_referenced``.
STATUS_NAMES = {
    0: "ok", 1: "invalid_argument", 2: "out_of_memory", 3: "closed_model", 4: "stale_revision",
    5: "cancelled", 6: "invalid_state", 7: "unknown_entity", 8: "wrong_value_kind",
    9: "required_attribute", 10: "derived_attribute", 11: "arity", 12: "attribute_index",
    13: "missing_reference", 14: "property_not_in_set", 15: "duplicate_set_name",
    16: "unnamed_inherited_set", 17: "property_type_change", 18: "product_not_owner",
    19: "wrong_entity_type", 20: "owner_history_required", 21: "duplicate_property",
    22: "ambiguous_occurrence_set", 23: "entity_not_editable", 24: "invalid_value",
    25: "invalid_property_request", 26: "invalid_property_graph", 27: "invalid_owner_history",
    28: "empty_products", 29: "duplicate_product", 30: "empty_properties",
    31: "duplicate_global_id", 32: "insufficient_entropy", 33: "resource_limit",
    34: "invalid_entity_id", 35: "attribute_not_found", 36: "identity_attribute",
    37: "structural_attribute", 38: "duplicate_attribute", 39: "ambiguous_selection",
    40: "property_not_found", 41: "internal_error", 42: "unsupported_operation",
    43: "entity_referenced", 44: "parse_error", 45: "io_error", 46: "transaction_active",
    47: "save_chunk_pending", 48: "save_chunk_mismatch", 49: "save_delivery_incomplete",
    50: "wrong_owner", 51: "save_released", 52: "save_failed",
    54: "invalid_destination_path", 55: "destination_changed",
    56: "destination_identity_unavailable", 57: "destination_exists", 58: "destination_in_use",
    59: "replacement_failed", 63: "external_outcome_unknown",
    64: "destination_content_changed", 65: "inherited_property_set", 66: "type_not_owner",
    67: "required_inverse", 68: "empty_types", 69: "duplicate_type", 70: "string_too_long",
    71: "missing_entropy", 72: "invalid_columns", 73: "invalid_direction",
    74: "invalid_placement", 75: "invalid_profile", 76: "invalid_sweep",
    77: "revolution_axis_clearance", 78: "invalid_units", 79: "invalid_body_context",
    80: "invalid_representation", 81: "invalid_container", 82: "invalid_mapping_scale",
    90: "endpoint_expired", 91: "invalid_cursor", 92: "capacity_exceeded",
    93: "frozen", 94: "edit_list_refused",
    95: "transform_conflict", 96: "transform_incomplete", 97: "unsupported_version",
    98: "invalid_topology", 99: "invalid_brep_geometry", 100: "brep_encoding_unavailable",
}
OK = 0
CLOSED_MODEL = 3
UNKNOWN_ENTITY = 7
INVALID_ARGUMENT = 1

# Feature bits used by the Python adapter.
FEATURE_SESSION = 1 << 0
FEATURE_INDEXED_COMMIT = 1 << 1
FEATURE_HISTORY = 1 << 2
FEATURE_PULL_SAVE = 1 << 3
FEATURE_PATH_PUBLICATION = 1 << 4
FEATURE_COMMITTED_READS = 1 << 5
FEATURE_GUARDED_PATH_PUBLICATION = 1 << 6
FEATURE_PROPERTY_HELPERS = 1 << 7
FEATURE_REFERENCE_QUERIES = 1 << 8
FEATURE_NAMED_EDITS = 1 << 9
FEATURE_INSPECTION = 1 << 10
FEATURE_GUARDED_DELETE = 1 << 11
FEATURE_SAFE_DELETE = 1 << 12
FEATURE_STAGED_COMMANDS = 1 << 13
FEATURE_CREATE = 1 << 14
FEATURE_BOOTSTRAP = 1 << 15
FEATURE_TRANSACTIONS = 1 << 16
FEATURE_TRIANGLE_MESHES = 1 << 17
FEATURE_SWEPT_SOLIDS = 1 << 18
FEATURE_PRODUCTS = 1 << 19
FEATURE_MAPPED_ITEMS = 1 << 20
FEATURE_EDIT_LEDGER = 1 << 24
FEATURE_LIVE_VALIDATION = 1 << 25
FEATURE_COMPARE_V1 = 1 << 26
FEATURE_COMPARE_HEAD_V1 = 1 << 32
FEATURE_ENUMERATION_VALUES = 1 << 27
FEATURE_ANALYTIC_BREPS = 1 << 30
FEATURE_BYOG = 1 << 35
FEATURE_STOREYS = 1 << 33
FEATURE_BIM = 1 << 34
FEATURE_TYPE_ATTRIBUTES = 1 << 36
FEATURE_SCHEMA_INSPECTION = 1 << 45
FEATURE_BUILDER_IDS = 1 << 38
FEATURE_PRODUCT_ATTRIBUTES = 1 << 39
FEATURE_REMOVE_PRODUCTS = 1 << 40
FEATURE_PRODUCT_SHAPES = 1 << 41
FEATURE_SURVIVING_PART_IDS = 1 << 42
FEATURE_CASCADE_PARTS = 1 << 43
FEATURE_STAGED_BUILDERS = 1 << 37
STAGE_BUILDER = 1 << 2
PRODUCT_SHAPES = 1 << 7

EXPECTED_REVISION = 1 << 0
NO_REPLACE = 1 << 1
CREATE = 1 << 1
RANDOM_BYTES = 1 << 2
QUANTITY_SET = 1 << 7
PRODUCTS = 1 << 3
CONVERT = 1 << 4
VALUE_TYPE = 1 << 5
DRY_RUN = 1 << 6

RESULT_STATE = 1
RESULT_MUTATION = 2
RESULT_CHANGE = 3
RESULT_CLEAR_PREFLIGHT = 4
RESULT_CHUNK = 5
RESULT_BUFFER = 6
RESULT_READ = 7
RESULT_VALIDATION = 10
RESULT_COMPARE = 11

SCHEMAS = {"IFC4": 0, "IFC2X3": 1, "IFC4X3_ADD2": 2}


class Bytes(ctypes.Structure):
    _fields_ = [("ptr", _ptr), ("len", _u64)]


class Options(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("reserved_flags", _u32),
                ("expected_revision", _u64), ("memory_cap_bytes", _u64), ("cancellation", _ptr)]


class BuilderOptions(Options):
    _fields_ = [("token", _u64)]


class AttributeEdit(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("entity_id", _u64), ("attribute_index", _u32), ("value_wire_version", _u32),
                ("value", Bytes)]


class State(ctypes.Structure):
    _fields_ = [("lifecycle", _u32), ("dirty", _u32)] + [(name, _u64) for name in (
        "revision", "saved_revision", "storage_generation", "entity_count", "slot_high_water",
        "undo_count", "redo_count", "requested_bytes", "peak_requested_bytes",
        "owner_generation")]


class Change(ctypes.Structure):
    _fields_ = [("revision", _u64), ("semantics_changed", _u32), ("geometry_changed", _u32),
                ("touched_ids", _ptr), ("touched_count", _u64), ("entity_count", _u64),
                ("slot_high_water", _u64)]


class ClearPreflight(ctypes.Structure):
    _fields_ = [("needed_bytes", _u64), ("available_bytes", _u64), ("live_bytes", _u64),
                ("reclaimable_bytes", _u64), ("fits", _u32), ("reserved", _u32)]


class ResultView(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("kind", _u32), ("final", _u32), ("ordinal", _u64), ("state", State),
                ("change", Change), ("preflight", ClearPreflight), ("bytes", Bytes),
                ("history_bytes", _u64)]


class Cursor(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("owner_generation", _u64), ("revision", _u64), ("storage_generation", _u64),
                ("next_slot", _u64)]


class ReadRow(ctypes.Structure):
    _fields_ = [("id", _u64), ("slot", _u64), ("type_id", _u32), ("attribute_count", _u32),
                ("type_name", Bytes), ("guid", Bytes)]


class ReadView(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("cursor", Cursor), ("count", _u64), ("rows", _ptr), ("integers", _ptr),
                ("bytes", Bytes)]


ERROR_U64_FIELDS = ("request_index", "product_index", "expected_revision", "current_revision",
                    "entity_id", "referenced_id", "attribute_index", "requested_attribute_index",
                    "record_arity", "schema_arity", "required_random_bytes", "property_id",
                    "property_set_id")
ERROR_TEXT_FIELDS = ("entity_type", "expected_type", "attribute_name", "requested_attribute_name",
                     "expected_kind", "received_kind", "property_name", "set_name", "column")


class ErrorView(ctypes.Structure):
    _fields_ = ([("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                 ("code", _u32), ("reserved_status", _u32), ("reason", Bytes)]
                + [(name, _u64) for name in ERROR_U64_FIELDS]
                + [(name, Bytes) for name in ERROR_TEXT_FIELDS]
                + [("ring_index", _u64), ("table_row", _u64)])


class FileIdentity(ctypes.Structure):
    _fields_ = [("volume", _u64), ("file", _u8 * 16)]


class PathIdentityView(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("identity_strength", _u32), ("exists", _u32), ("parent_identity", FileIdentity),
                ("file_identity", FileIdentity), ("canonical_parent", Bytes),
                ("canonical_leaf", Bytes), ("resolved_path", Bytes)]


TIMING_FIELDS = ("produce_ns", "flush_ns", "queue_ns", "replace_ns")


class PathTimings(ctypes.Structure):
    _fields_ = [(name, _u64) for name in TIMING_FIELDS]


class PathOutcomeView(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("identity_strength", _u32), ("revision", _u64), ("byte_count", _u64),
                ("installed_identity", FileIdentity), ("resolved_path", Bytes),
                ("sha256", _u8 * 32), ("timings", PathTimings)]


class HelperOptions(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("reserved_flags", _u32), ("expected_revision", _u64),
                ("random_bytes", Bytes), ("cancellation", _ptr)]


class OwnerHistory(ctypes.Structure):
    _fields_ = [("kind", _u32), ("reserved", _u32), ("id", _u64), ("user", _u64),
                ("application", _u64), ("timestamp", _i64)]


class PropertyEdit(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("scope", _u32), ("expected_revision", _u64),
                ("products", _ptr), ("product_count", _u64), ("property_set", _u64),
                ("property", _u64), ("create_name", Bytes), ("value_type", Bytes),
                ("value_wire_version", _u32), ("reserved_value", _u32), ("value", Bytes),
                ("owner_history", OwnerHistory)]


class SingleValue(ctypes.Structure):
    _fields_ = [("name", Bytes), ("value_wire_version", _u32), ("reserved", _u32), ("value", Bytes)]


class AddPropertySet(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("reserved_flags", _u32), ("expected_revision", _u64),
                ("products", _ptr), ("product_count", _u64), ("name", Bytes),
                ("properties", _ptr), ("property_count", _u64), ("owner_history", OwnerHistory),
                ("random_bytes", Bytes)]


class MembershipEdit(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("relationship", _u64), ("add", _ptr), ("add_count", _u64),
                ("remove", _ptr), ("remove_count", _u64)]


class Route(ctypes.Structure):
    _fields_ = [("product", _u64), ("property_set", _u64), ("property", _u64)]


class Created(ctypes.Structure):
    _fields_ = [("id", _u64), ("global_id", _u8 * 22), ("reserved", _u8 * 2)]


class HelperView(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("property_set_id", _u64), ("applied", _u32), ("reserved_applied", _u32),
                ("routes", _ptr), ("route_count", _u64), ("removed_ids", _ptr),
                ("removed_count", _u64), ("updated_ids", _ptr), ("updated_count", _u64),
                ("created", _ptr), ("created_count", _u64)]


class Referrer(ctypes.Structure):
    _fields_ = [("entity", _u64), ("target", _u64), ("attribute_index", _u32),
                ("reserved", _u32), ("entity_type", Bytes)]


class ReferrerView(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("total", _u64), ("count", _u64), ("referrers", _ptr)]


class ReferenceIndexInfo(ctypes.Structure):
    _fields_ = [(name, _u64) for name in (
        "segment_bytes", "delta_bytes", "filter_bytes", "covered_targets", "edges",
        "build_peak", "fallback_scans", "scanned_bodies", "link_operations")] + [
        ("present", _u32), ("flags", _u32)]


class NamedOptions(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("reserved_flags", _u32), ("expected_revision", _u64),
                ("products", _ptr), ("product_count", _u64), ("cancellation", _ptr)]


class NamedAttributeEdit(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("reserved_flags", _u32), ("expected_revision", _u64),
                ("express_id", _u64), ("name", Bytes), ("products", _ptr),
                ("product_count", _u64), ("value_wire_version", _u32),
                ("reserved_value", _u32), ("value", Bytes)]


class NamedPropertyOptions(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("scope", _u32), ("expected_revision", _u64),
                ("products", _ptr), ("product_count", _u64), ("value_type", Bytes),
                ("owner_history", OwnerHistory), ("random_bytes", Bytes), ("cancellation", _ptr)]


class DeleteIndexBudget(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("retained", _u64), ("requested_peak", _u64), ("committed", _u64),
                ("rows_per_step", _u32), ("reserved_rows", _u32)]


class DeleteIndexInfo(ctypes.Structure):
    _fields_ = [(name, _u32) for name in (
        "phase", "rows_done", "rows_total", "automatic_due", "automatic", "reserved")] + [
        (name, _u64) for name in (
            "fallback_scans", "retained_bytes", "requested_peak_bytes", "committed_bytes",
            "delta_bytes")]


class Command(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("kind", _u32), ("reserved_kind", _u32), ("property_edits", _ptr),
                ("property_edit_count", _u64), ("helper_options", _ptr),
                ("add_property_set", _ptr), ("express_id", _u64), ("set_name", Bytes),
                ("property_name", Bytes), ("value_wire_version", _u32), ("reserved_value", _u32),
                ("value", Bytes), ("property_options", _ptr), ("attribute_edits", _ptr),
                ("attribute_edit_count", _u64), ("attribute_options", _ptr)]


class HeaderStamp(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("timestamp", Bytes), ("authors", _ptr), ("author_count", _u64),
                ("originating_system", Bytes)]


BOOTSTRAP_TEXT = ("project_name", "length_prefix", "site", "building", "storey", "person",
                  "organization", "application", "application_identifier", "application_version")


class Bootstrap(ctypes.Structure):
    _fields_ = ([("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                 ("flags", _u32), ("reserved_flags", _u32)]
                + [(name, Bytes) for name in BOOTSTRAP_TEXT]
                + [("owner_timestamp", _i64), ("header_stamp", HeaderStamp), ("random_bytes", Bytes)])


BOOTSTRAP_IDS = ("project", "units", "model_context", "body_context", "axis_context", "site",
                 "building", "storey", "owner_history")


class BootstrapIds(ctypes.Structure):
    _fields_ = [(name, _u64) for name in BOOTSTRAP_IDS]


class CreatedView(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("first_id", _u64), ("record_count", _u64), ("map_id", _u64), ("row_ids", _ptr),
                ("row_count", _u64), ("bootstrap", BootstrapIds), ("upper_bound", _u64),
                ("body_bytes", _u64)]


class TypedCreate(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("id", _u64), ("type_name", Bytes), ("value_wire_version", _u32),
                ("reserved_value", _u32), ("attributes", Bytes)]


class Span(ctypes.Structure):
    _fields_ = [("ptr", _ptr), ("count", _u64)]


class HeaderFields(ctypes.Structure):
    _fields_ = [("flags", _u64), ("description", Span), ("organizations", Span),
                ("preprocessor_version", Bytes), ("name", Bytes)]


class ExtendedStamp(HeaderStamp):
    _fields_ = [("fields", HeaderFields)]


class ExtendedBootstrap(Bootstrap):
    _fields_ = [("fields", HeaderFields)]


class ByogRequest(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("mode", _u32), ("flags", _u32), ("products_count", _u32), ("maps_count", _u32)] + [
        (name, Span) for name in (
            "positions", "indices", "offsets", "closed", "materials", "rgba", "material_flags", "names",
            "name_offsets", "parts", "groups", "nodes", "positions_xyz", "axes", "refs", "scales", "mirrored", "wire",
        )
    ]


class StoreyRow(ctypes.Structure):
    _fields_ = [("name", Bytes), ("elevation", ctypes.c_double)]


class StoreyRequest(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("reserved_flags", _u32), ("building", _u64), ("owner_history", _u64),
                ("rows", Span), ("random_bytes", Bytes)]


class Frames(ctypes.Structure):
    _fields_ = [("positions", Span), ("axes", Span), ("ref_directions", Span)]


class MeshColumns(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("position_width", _u32), ("reserved_width", _u32), ("positions", _ptr),
                ("vertex_count", _u64), ("indices", Span), ("vertex_offsets", Span),
                ("triangle_offsets", Span), ("closed", Span)]


class SweptSolidColumns(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("profile_kinds", Span), ("profile_parameters", Span), ("placements", Frames),
                ("sweep_kinds", Span), ("directions", Span), ("axis_origins", Span),
                ("depths_or_angles", Span), ("ring_points", Span), ("ring_offsets", Span),
                ("profile_ring_offsets", Span)]


class ProductColumns(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("flags", _u32), ("reserved_flags", _u32), ("body_context", _u64),
                ("owner_history", _u64), ("kinds", Span), ("placements", Frames),
                ("containers", Span), ("items", Span), ("item_offsets", Span), ("names", Span),
                ("name_offsets", Span), ("name_present", Span), ("random_bytes", Span)]


class ProductColumnsV2(ctypes.Structure):
    _fields_ = [("base", ProductColumns), ("attributes", Span)]


class MappedItemColumns(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("body_context", _u64), ("items", Span), ("transforms", Frames),
                ("scales", Span), ("mirrored", Span)]


BREP_COLUMNS = (
    ("item_kinds", "u1", 1, True),
    ("item_encodings", "u1", 1, False),
    ("surface_offsets", "u8", 1, True),
    ("curve_offsets", "u8", 1, True),
    ("vertex_offsets", "u8", 1, True),
    ("edge_offsets", "u8", 1, True),
    ("shell_offsets", "u8", 1, True),
    ("surface_kinds", "u1", 1, True),
    ("surface_real_offsets", "u8", 1, True),
    ("surface_reals", "f8", 1, True),
    ("surface_int_offsets", "u8", 1, False),
    ("surface_ints", "u4", 1, False),
    ("curve_kinds", "u1", 1, True),
    ("curve_real_offsets", "u8", 1, True),
    ("curve_reals", "f8", 1, True),
    ("curve_int_offsets", "u8", 1, False),
    ("curve_ints", "u4", 1, False),
    ("vertex_positions", "f8", 3, True),
    ("edge_vertices", "u4", 2, True),
    ("edge_curves", "u4", 1, True),
    ("edge_same_sense", "u1", 1, True),
    ("shell_closed", "u1", 1, True),
    ("shell_face_offsets", "u8", 1, True),
    ("face_surfaces", "u4", 1, True),
    ("face_same_sense", "u1", 1, True),
    ("face_loop_offsets", "u8", 1, True),
    ("loop_orientations", "u1", 1, True),
    ("loop_outer", "u1", 1, True),
    ("loop_edge_offsets", "u8", 1, True),
    ("loop_vertices", "u4", 1, False),
    ("use_edges", "u4", 1, True),
    ("use_orientations", "u1", 1, True),
)


class BrepColumns(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("table_version", _u32), ("encoding", _u32), ("flags", _u32), ("real_width", _u32)] + [
                    (name, Span) for name, _, _, _ in BREP_COLUMNS
                ]


class ValidateRequest(ctypes.Structure):
    _fields_ = [(name, _u32) for name in (
        "abi_version", "descriptor_size", "profile", "budget_version", "flags", "key_limit")] + [
        (name, _u64) for name in (
            "max_diagnostics", "work_budget", "memory_limit", "owner_generation", "revision",
            "storage_generation")]


class ViewStamp(ctypes.Structure):
    _fields_ = [(name, _u64) for name in ("owner_generation", "revision", "storage_generation")]


class ViewSelectorV2(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("reserved", _u64),
                ("kind", _u32), ("flags", _u32), ("stamp", ViewStamp), ("view", _ptr), ("point", Bytes)]


class ViewInfo(ctypes.Structure):
    _fields_ = [("abi_version", _u32), ("descriptor_size", _u32), ("stamp", ViewStamp)] + [
        (name, _u64) for name in ("live_count", "slot_bound", "base_rows", "header_bytes")
    ] + [("utf8_bom", _u32), ("schema_len", _u32), ("schema", _u8 * 32)]


class CompareRequest(ctypes.Structure):
    _fields_ = [(name, _u32) for name in (
        "contract_version", "descriptor_size", "mode", "categories", "flags", "reserved"
    )] + [("tolerance_metres", ctypes.c_double)] + [(name, _u64) for name in (
        "work", "tolerance_visits", "tolerance_payload_bytes", "roots", "walk_rows", "cancel_at_work", "scratch_limit_bytes"
    )] + [(name, _u32) for name in (
        "memo_entries", "issues", "depth", "page_rows", "preview_bytes", "walk_passes"
    )] + [("from_name", Bytes), ("to_name", Bytes)]


class CompareCursor(ctypes.Structure):
    _fields_ = [("bytes", _u8 * 64)]


class ComparePage(ctypes.Structure):
    _fields_ = [(name, _u32) for name in ("version", "descriptor_size", "kind", "rows")] + [
        ("section", _i32), ("entry_kind", _i32), ("product", _i64), ("side", _i32),
        ("status", _i32), ("category", _i32), ("reserved", _u32), ("id", _u64),
    ]


class CompareView(ctypes.Structure):
    _fields_ = [(name, _u32) for name in (
        "abi_version", "descriptor_size", "contract_version", "evidence_version",
        "status", "flags", "fast_path_fallback", "page_rows"
    )] + [(name, _u64) for name in (
        "hashed_base_rows", "hashed_edited_rows", "entries", "products", "scratch_peak_bytes", "result_bytes"
    )] + [("from_stamp", ViewStamp), ("to_stamp", ViewStamp),
          ("summary", Bytes), ("content_summary", Bytes)]


def init(structure):
    """Return ``structure`` with its version header filled."""
    structure.abi_version = DESCRIPTOR_VERSION
    structure.descriptor_size = ctypes.sizeof(type(structure))
    return structure


P = ctypes.POINTER
PP = P(_ptr)
_S = _u32  # status

# (name, restype, argtypes)
SIGNATURES = (
    ("slopifc_native_edit_abi_version", _u32, []),
    ("slopifc_native_edit_features", _u64, []),
    ("slopifc_native_edit_value_wire_version", _u32, []),
    ("slopifc_native_edit_last_error", ctypes.c_char_p, []),
    ("slopifc_native_edit_error_view", _S, [_ptr, P(ErrorView), _u32]),
    ("slopifc_native_edit_error_release", None, [_ptr]),
    ("slopifc_native_edit_error_referrers", _S, [_ptr, P(ReferrerView), _u32]),
    ("slopifc_native_edit_error_command_index", _S, [_ptr, P(_u64)]),
    ("slopifc_native_edit_result_view", _S, [_ptr, P(ResultView), _u32]),
    ("slopifc_native_edit_result_read_view", _S, [_ptr, P(ReadView), _u32]),
    ("slopifc_native_edit_result_helper_view", _S, [_ptr, P(HelperView), _u32]),
    ("slopifc_native_edit_result_created_view", _S, [_ptr, P(CreatedView), _u32]),
    ("slopifc_native_edit_result_release", None, [_ptr]),
    ("slopifc_native_edit_cancel_create", _S, [PP]),
    ("slopifc_native_edit_cancel_request", None, [_ptr]),
    ("slopifc_native_edit_cancel_release", None, [_ptr]),
    ("slopifc_native_edit_open_bytes", _S, [_ptr, _u64, P(Options), PP, PP]),
    ("slopifc_native_edit_open_path", _S, [_ptr, _u64, P(Options), PP, PP]),
    ("slopifc_native_edit_create", _S, [_u32, _ptr, _u64, P(Options), PP, PP]),
    ("slopifc_native_edit_close", None, [_ptr]),
    ("slopifc_native_edit_retain", None, [_ptr]),
    ("slopifc_native_edit_release", None, [_ptr]),
    ("slopifc_native_edit_is_closed", _u32, [_ptr]),
    ("slopifc_native_edit_get_revision", _S, [_ptr, P(_u64), PP]),
    ("slopifc_native_edit_get_state", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_read_state", _S, [_ptr, P(State), _u32, PP]),
    ("slopifc_native_edit_get_change_summary", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_commit", _S, [_ptr, P(AttributeEdit), _u64, P(Options), PP, PP]),
    ("slopifc_native_edit_undo", _S, [_ptr, P(Options), PP, PP]),
    ("slopifc_native_edit_redo", _S, [_ptr, P(Options), PP, PP]),
    ("slopifc_native_edit_can_clear_history", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_clear_history", _S, [_ptr, P(Options), PP, PP]),
    ("slopifc_native_edit_cursor_begin", _S, [_ptr, P(Cursor), _u32, PP]),
    ("slopifc_native_edit_read_entities", _S, [_ptr, P(Cursor), _u32, PP, PP]),
    ("slopifc_native_edit_find_entity", _S, [_ptr, _u64, PP, PP]),
    ("slopifc_native_edit_find_element_by_guid", _S, [_ptr, _ptr, _u64, PP, PP]),
    ("slopifc_native_edit_project_metadata", _S, [_ptr, _ptr, _u64, _ptr, PP, PP]),
    ("slopifc_native_edit_get_type_counts", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_query_type", _S, [_ptr, _ptr, _u64, _u32, PP, PP]),
    ("slopifc_native_edit_get_schema", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_get_attribute_name", _S, [_ptr, _u64, _u32, PP, PP]),
    ("slopifc_native_edit_read_value", _S, [_ptr, _u64, _ptr, _u64, PP, PP]),
    ("slopifc_native_edit_query_semantics", _S, [_ptr, _ptr, _u64, _u32, _ptr, PP, PP]),
    ("slopifc_native_edit_get_source_digest", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_diff", _S, [_ptr, _u32, PP, PP]),
    ("slopifc_native_edit_save_begin", _S, [_ptr, _u32, P(Options), PP, PP]),
    ("slopifc_native_edit_save_next", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_save_accept", _S, [_ptr, _u64, PP]),
    ("slopifc_native_edit_save_buffered", _S, [_ptr, P(Options), PP, PP, PP]),
    ("slopifc_native_edit_mark_saved", _S, [_ptr, _ptr, P(Options), PP]),
    ("slopifc_native_edit_release_save", None, [_ptr]),
    ("slopifc_native_edit_save_publish_path", _S, [_ptr, _ptr, _u64, P(Options), PP, PP]),
    ("slopifc_native_edit_path_outcome_view", _S, [_ptr, P(PathOutcomeView), _u32]),
    ("slopifc_native_edit_path_outcome_release", None, [_ptr]),
    ("slopifc_native_edit_set_property_value", _S, [_ptr, P(PropertyEdit), P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_set_property_values", _S, [_ptr, _ptr, _u64, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_add_property_set", _S, [_ptr, P(AddPropertySet), P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_update_relationship_members", _S, [_ptr, _ptr, _u64, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_remove_added_property_set", _S, [_ptr, _u64, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_generate_global_id", _S, [_ptr, _u64, _u32, _ptr, PP]),
    ("slopifc_native_edit_reference_owners", _S, [_ptr, _u64, _u32, _ptr, PP, PP]),
    ("slopifc_native_edit_visible_property_users", _S, [_ptr, _u64, _u64, _ptr, PP, PP]),
    ("slopifc_native_edit_visible_property_user_count", _S, [_ptr, _u64, _u64, _ptr, PP, PP]),
    ("slopifc_native_edit_get_owner_history", _S, [_ptr, _u64, PP, PP]),
    ("slopifc_native_edit_find_property_by_name", _S, [_ptr, _u64, _ptr, _u64, _ptr, _u64, PP, PP]),
    ("slopifc_native_edit_find_properties_by_name", _S, [_ptr, _ptr, _u64, _ptr, _u64, _ptr, _u64, PP, PP]),
    ("slopifc_native_edit_prepare_reference_index", _S, [_ptr, _u64, _ptr, PP, PP]),
    ("slopifc_native_edit_get_reference_index_info", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_release_reference_index", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_set_attribute", _S, [_ptr, _u64, _ptr, _u64, _u32, _ptr, _u64, P(NamedOptions), PP, PP]),
    ("slopifc_native_edit_set_attributes", _S, [_ptr, _ptr, _u64, P(NamedOptions), PP, PP]),
    ("slopifc_native_edit_set_property", _S, [_ptr, _u64, _ptr, _u64, _ptr, _u64, _u32, _ptr, _u64, P(NamedPropertyOptions), PP, PP]),
    ("slopifc_native_edit_inspect_edit", _S, [_ptr, _u64, _ptr, PP, PP]),
    ("slopifc_native_edit_inspect_edits", _S, [_ptr, _ptr, _u64, _ptr, PP, PP]),
    ("slopifc_native_edit_get_property_scope", _S, [_ptr, _u64, _u64, _u64, _u32, _ptr, PP, PP]),
    ("slopifc_native_edit_get_edit_ledger", _S, [_ptr, _u32, _ptr, PP, PP]),
    ("slopifc_native_edit_get_ledger_elements", _S, [_ptr, _ptr, _u64, _ptr, _u64, _u64, _u64, _ptr, PP, PP]),
    ("slopifc_native_edit_enumeration_values", _S, [_u32, _ptr, _u64, PP, PP]),
    ("slopifc_native_edit_delete", _S, [_ptr, _ptr, _u64, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_delete_index", _S, [_ptr, _u32, P(DeleteIndexBudget), _ptr, PP, PP]),
    ("slopifc_native_edit_remove_product", _S, [_ptr, _u64, _u32, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_remove_relationship_member", _S, [_ptr, _u64, _u64, _u32, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_drop_property_set", _S, [_ptr, _u64, _u32, _ptr, _u64, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_purge_unreferenced", _S, [_ptr, _ptr, _u64, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_apply_commands", _S, [_ptr, _ptr, _u64, P(HelperOptions), PP, PP]),
    ("slopifc_native_edit_bootstrap", _S, [_ptr, P(Bootstrap), P(Options), PP, PP]),
    ("slopifc_native_edit_stamp_header", _S, [_ptr, P(HeaderStamp), P(Options), PP, PP]),
    ("slopifc_native_edit_begin_transaction", _S, [_ptr, P(Options), P(_u64), PP]),
    ("slopifc_native_edit_publish_transaction", _S, [_ptr, _u64, P(Options), PP, PP]),
    ("slopifc_native_edit_abort_transaction", _S, [_ptr, _u64, PP]),
    ("slopifc_native_edit_reserve_ids", _S, [_ptr, _u64, _u64, P(_u64), PP]),
    ("slopifc_native_edit_create_typed", _S, [_ptr, _u64, _ptr, _u64, _ptr, PP]),
    ("slopifc_native_edit_create_typed_at", _S, [_ptr, _u64, _ptr, _u64, PP]),
    ("slopifc_native_edit_stage_attributes", _S, [_ptr, _u64, _ptr, _u64, PP]),
    ("slopifc_native_edit_triangle_meshes", _S, [_ptr, P(MeshColumns), P(Options), PP, PP]),
    ("slopifc_native_edit_swept_solids", _S, [_ptr, P(SweptSolidColumns), P(Options), PP, PP]),
    ("slopifc_native_edit_products", _S, [_ptr, P(ProductColumns), P(Options), PP, PP]),
    ("slopifc_native_edit_mapped_items", _S, [_ptr, P(MappedItemColumns), P(Options), PP, PP]),
    ("slopifc_native_edit_validate", _S, [_ptr, _ptr, P(ValidateRequest), _ptr, PP, PP]),
)

BREP_SIGNATURES = (
    ("slopifc_native_edit_analytic_breps", _S, [_ptr, P(BrepColumns), P(Options), PP, PP]),
)

STOREY_SIGNATURES = (
    ("slopifc_native_edit_storeys", _S, [_ptr, P(StoreyRequest), P(Options), PP, PP]),
)

COMPARE_SIGNATURES = (
    ("slopifc_native_edit_view_acquire", _S, [_ptr, P(ViewSelectorV2), PP, PP]),
    ("slopifc_native_edit_view_acquire_pair", _S, [_ptr, P(ViewSelectorV2), _ptr, P(ViewSelectorV2), PP, PP, PP]),
    ("slopifc_native_edit_view_release", None, [_ptr]),
    ("slopifc_native_edit_view_info", _S, [_ptr, P(ViewInfo), _u32, PP]),
    ("slopifc_native_edit_point_retain", _S, [_ptr, _ptr, _u64, P(Options), P(ViewStamp), PP]),
    ("slopifc_native_edit_point_release", _S, [_ptr, P(ViewStamp), _ptr, _u64, PP]),
    ("slopifc_native_edit_point_list", _S, [_ptr, PP, PP]),
    ("slopifc_native_edit_compare_views", _S, [_ptr, _ptr, P(CompareRequest), _ptr, PP, PP]),
    ("slopifc_native_edit_result_compare_view", _S, [_ptr, P(CompareView), _u32]),
    ("slopifc_native_edit_compare_page", _S, [_ptr, P(ComparePage), P(CompareCursor), P(CompareCursor), PP, PP]),
    ("slopifc_native_edit_compare_value", _S, [_ptr, _u32, _u64, _u32, _u64, _u32, PP, PP]),
)


_configured = None
_configure_lock = threading.Lock()


def configure(lib):
    """Bind the edit signatures once; returns the advertised feature mask."""
    global _configured
    if _configured is not None:
        return _configured
    with _configure_lock:
        if _configured is not None:
            return _configured
        missing = [name for name, _, _ in SIGNATURES if not hasattr(lib, name)]
        if missing or lib.slopifc_native_edit_abi_version() != ABI_VERSION:
            _configured = 0
            return 0
        for name, restype, argtypes in SIGNATURES:
            function = getattr(lib, name)
            function.restype = restype
            function.argtypes = argtypes
        removal = getattr(lib, "slopifc_python_edit_stage_removal", None)
        if removal is not None:
            removal.restype = _S
            removal.argtypes = [_ptr, _u64, _u64, _u32, PP]
        ids = getattr(lib, "slopifc_native_ids_evaluate", None)
        if ids is not None:
            ids.restype = _S
            ids.argtypes = [_ptr, _ptr, _u32, _u32, _u64, _u32, _ptr, PP, PP]
        diagnostics = getattr(lib, "slopifc_native_edit_get_open_diagnostics", None)
        if diagnostics is not None:
            diagnostics.restype = _S
            diagnostics.argtypes = [_ptr, PP, PP]
        if lib.slopifc_native_edit_value_wire_version() != VALUE_WIRE_VERSION:
            _configured = 0
            return 0
        features = int(lib.slopifc_native_edit_features())
        for feature, signatures in ((FEATURE_COMPARE_V1, COMPARE_SIGNATURES),
                                    (FEATURE_TYPE_ATTRIBUTES, (("slopifc_native_edit_type_attributes", _S, [_u32, _ptr, _u64, PP, PP]),)),
                                    (FEATURE_SCHEMA_INSPECTION, (("slopifc_native_edit_entity_info", _S, [_u32, _ptr, _u64, PP, PP]),)),
                                    (FEATURE_BIM, (("slopifc_native_edit_bim_execute", _S, [_ptr, _ptr, _u64, P(Options), PP, PP]),)),
                                    (FEATURE_ANALYTIC_BREPS, BREP_SIGNATURES),
                                    (FEATURE_BYOG, (("slopifc_native_edit_byog", _S, [_ptr, P(ByogRequest), P(Options), PP, PP]),)),
                                    (FEATURE_BUILDER_IDS, (("slopifc_native_edit_result_placement_ids", P(_u64), [_ptr]),)),
                                    (FEATURE_PRODUCT_ATTRIBUTES, (("slopifc_native_edit_products_v2", _S, [_ptr, P(ProductColumnsV2), P(Options), PP, PP]),)),
                                    (FEATURE_REMOVE_PRODUCTS, (("slopifc_native_edit_remove_products", _S, [_ptr, _ptr, _u64, _u32, P(HelperOptions), PP, PP]),)),
                                    (FEATURE_SURVIVING_PART_IDS, (("slopifc_native_edit_result_surviving_part_ids", _S, [_ptr, PP, P(_u64)]),)),
                                    (FEATURE_STOREYS, STOREY_SIGNATURES)):
            if features & feature:
                if all(hasattr(lib, name) for name, _, _ in signatures):
                    for name, restype, argtypes in signatures:
                        function = getattr(lib, name)
                        function.restype = restype
                        function.argtypes = argtypes
                else:
                    features &= ~feature
        _configured = features
        return _configured
