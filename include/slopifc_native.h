/* Native parser ABI v2. All pointers require their owner to stay open. */
#ifndef SLOPIFC_NATIVE_H
#define SLOPIFC_NATIVE_H
#include "slopifc_geometry.h"
#ifdef __cplusplus
extern "C" {
#endif
enum SlopIfcStatus { SLOPIFC_OK=0, SLOPIFC_INVALID_ARGUMENT=1, SLOPIFC_NOT_FOUND=2,
 SLOPIFC_PARSE_ERROR=3, SLOPIFC_IO_ERROR=4, SLOPIFC_OUT_OF_MEMORY=5,
 SLOPIFC_BUFFER_TOO_SMALL=6, SLOPIFC_CANCELLED=7, SLOPIFC_GEOMETRY_ERROR=8,
 SLOPIFC_INCOMPLETE_GEOMETRY=9, SLOPIFC_LIMIT_EXCEEDED=10 };
typedef struct { uint32_t abi_version, descriptor_size; uint64_t reserved;
 const uint8_t *ptr; uint64_t len; } SlopIfcText;
typedef struct { uint32_t abi_version, descriptor_size; uint64_t reserved;
 uint8_t kind, reserved_kind[7]; uint64_t child_count; int64_t integer; double real;
 const uint8_t *text_ptr; uint64_t text_len, ref_id;
 const uint8_t *binary_ptr; uint64_t binary_len, bit_length; } SlopIfcValue;
typedef struct { uint32_t abi_version, descriptor_size; uint64_t reserved;
 uint64_t id; uint32_t type_id, attribute_count;
 const uint8_t *type_name_ptr; uint64_t type_name_len;
 const uint8_t *guid_ptr; uint64_t guid_len; } SlopIfcEntity;
typedef struct { uint32_t abi_version, descriptor_size; uint64_t reserved;
 uint64_t count; uint32_t type_id, reserved_type;
 const uint8_t *name_ptr; uint64_t name_len; } SlopIfcTypeCount;
typedef struct SlopIfcValidation SlopIfcValidation;
typedef struct SlopIfcGeoreferencing SlopIfcGeoreferencing;

/* Additive edit ABI v1. Read ABI versions are unchanged. */
typedef struct SlopIfcEditModel SlopIfcEditModel;
typedef struct SlopIfcEditSave SlopIfcEditSave;
typedef struct SlopIfcEditResult SlopIfcEditResult;
typedef struct SlopIfcEditError SlopIfcEditError;
typedef struct SlopIfcEditCancellation SlopIfcEditCancellation;
typedef struct SlopIfcEditPathIdentity SlopIfcEditPathIdentity;
typedef struct SlopIfcEditPathOutcome SlopIfcEditPathOutcome;
typedef struct SlopIfcEditView SlopIfcEditView;
typedef uint32_t SlopIfcEditStatus;
enum {
 SLOPIFC_EDIT_OK = 0,
 SLOPIFC_EDIT_INVALID_ARGUMENT = 1,
 SLOPIFC_EDIT_OUT_OF_MEMORY = 2,
 SLOPIFC_EDIT_CLOSED_MODEL = 3,
 SLOPIFC_EDIT_STALE_REVISION = 4,
 SLOPIFC_EDIT_CANCELLED = 5,
 SLOPIFC_EDIT_INVALID_STATE = 6,
 SLOPIFC_EDIT_UNKNOWN_ENTITY = 7,
 SLOPIFC_EDIT_WRONG_VALUE_KIND = 8,
 SLOPIFC_EDIT_REQUIRED_ATTRIBUTE = 9,
 SLOPIFC_EDIT_DERIVED_ATTRIBUTE = 10,
 SLOPIFC_EDIT_ARITY = 11,
 SLOPIFC_EDIT_ATTRIBUTE_INDEX = 12,
 SLOPIFC_EDIT_MISSING_REFERENCE = 13,
 SLOPIFC_EDIT_PROPERTY_NOT_IN_SET = 14,
 SLOPIFC_EDIT_DUPLICATE_SET_NAME = 15,
 SLOPIFC_EDIT_UNNAMED_INHERITED_SET = 16,
 SLOPIFC_EDIT_PROPERTY_TYPE_CHANGE = 17,
 SLOPIFC_EDIT_PRODUCT_NOT_OWNER = 18,
 SLOPIFC_EDIT_WRONG_ENTITY_TYPE = 19,
 SLOPIFC_EDIT_OWNER_HISTORY_REQUIRED = 20,
 SLOPIFC_EDIT_DUPLICATE_PROPERTY = 21,
 SLOPIFC_EDIT_AMBIGUOUS_OCCURRENCE_SET = 22,
 SLOPIFC_EDIT_ENTITY_NOT_EDITABLE = 23,
 SLOPIFC_EDIT_INVALID_VALUE = 24,
 SLOPIFC_EDIT_INVALID_PROPERTY_REQUEST = 25,
 SLOPIFC_EDIT_INVALID_PROPERTY_GRAPH = 26,
 SLOPIFC_EDIT_INVALID_OWNER_HISTORY = 27,
 SLOPIFC_EDIT_EMPTY_PRODUCTS = 28,
 SLOPIFC_EDIT_DUPLICATE_PRODUCT = 29,
 SLOPIFC_EDIT_EMPTY_PROPERTIES = 30,
 SLOPIFC_EDIT_DUPLICATE_GLOBAL_ID = 31,
 SLOPIFC_EDIT_INSUFFICIENT_ENTROPY = 32,
 SLOPIFC_EDIT_RESOURCE_LIMIT = 33,
 SLOPIFC_EDIT_INVALID_ENTITY_ID = 34,
 SLOPIFC_EDIT_ATTRIBUTE_NOT_FOUND = 35,
 SLOPIFC_EDIT_IDENTITY_ATTRIBUTE = 36,
 SLOPIFC_EDIT_STRUCTURAL_ATTRIBUTE = 37,
 SLOPIFC_EDIT_DUPLICATE_ATTRIBUTE = 38,
 SLOPIFC_EDIT_AMBIGUOUS_SELECTION = 39,
 SLOPIFC_EDIT_PROPERTY_NOT_FOUND = 40,
 SLOPIFC_EDIT_INTERNAL_ERROR = 41,
 SLOPIFC_EDIT_UNSUPPORTED_OPERATION = 42,
 SLOPIFC_EDIT_REFERRERS_BLOCKED = 43,
 SLOPIFC_EDIT_PARSE_ERROR = 44,
 SLOPIFC_EDIT_IO_ERROR = 45,
 SLOPIFC_EDIT_TRANSACTION_ACTIVE = 46,
 SLOPIFC_EDIT_SAVE_CHUNK_PENDING = 47,
 SLOPIFC_EDIT_SAVE_CHUNK_MISMATCH = 48,
 SLOPIFC_EDIT_SAVE_DELIVERY_INCOMPLETE = 49,
 SLOPIFC_EDIT_WRONG_OWNER = 50,
 SLOPIFC_EDIT_SAVE_RELEASED = 51,
 SLOPIFC_EDIT_SAVE_FAILED = 52,
 SLOPIFC_EDIT_INVALID_DESTINATION_PATH = 54,
 SLOPIFC_EDIT_DESTINATION_CHANGED = 55,
 SLOPIFC_EDIT_DESTINATION_IDENTITY_UNAVAILABLE = 56,
 SLOPIFC_EDIT_DESTINATION_EXISTS = 57,
 SLOPIFC_EDIT_DESTINATION_IN_USE = 58,
 SLOPIFC_EDIT_REPLACEMENT_FAILED = 59,
 SLOPIFC_EDIT_EXTERNAL_OUTCOME_UNKNOWN = 63,
 SLOPIFC_EDIT_DESTINATION_CONTENT_CHANGED = 64,
 SLOPIFC_EDIT_INHERITED_PROPERTY_SET = 65,
 SLOPIFC_EDIT_TYPE_NOT_OWNER = 66,
 SLOPIFC_EDIT_REQUIRED_INVERSE = 67,
 SLOPIFC_EDIT_EMPTY_TYPES = 68,
 SLOPIFC_EDIT_DUPLICATE_TYPE = 69,
 SLOPIFC_EDIT_STRING_TOO_LONG = 70,
 SLOPIFC_EDIT_MISSING_ENTROPY = 71,
 /* Columnar builder refusals, matching the TS builder codes. */
 SLOPIFC_EDIT_INVALID_COLUMNS = 72,
 SLOPIFC_EDIT_INVALID_DIRECTION = 73,
 SLOPIFC_EDIT_INVALID_PLACEMENT = 74,
 SLOPIFC_EDIT_INVALID_PROFILE = 75,
 SLOPIFC_EDIT_INVALID_SWEEP = 76,
 SLOPIFC_EDIT_REVOLUTION_AXIS_CLEARANCE = 77,
 SLOPIFC_EDIT_INVALID_UNITS = 78,
 SLOPIFC_EDIT_INVALID_BODY_CONTEXT = 79,
 SLOPIFC_EDIT_INVALID_REPRESENTATION = 80,
 SLOPIFC_EDIT_INVALID_CONTAINER = 81,
 SLOPIFC_EDIT_INVALID_MAPPING_SCALE = 82,
 /* 72-82 belong to M5-3; M6 A1a pinned views take 90-91. */
 SLOPIFC_EDIT_ENDPOINT_EXPIRED = 90,
 SLOPIFC_EDIT_INVALID_CURSOR = 91,
 SLOPIFC_EDIT_CAPACITY_EXCEEDED = 92,
 /* E2 (OVERLAY_BASE, EDIT_LIST_V1): a mutator on a frozen model, and an
    edit list that fail mode refused (the result still carries the report). */
 SLOPIFC_EDIT_FROZEN = 93,
 SLOPIFC_EDIT_EDIT_LIST_REFUSED = 94,
 SLOPIFC_EDIT_TRANSFORM_CONFLICT = 95,
 SLOPIFC_EDIT_TRANSFORM_INCOMPLETE = 96,
 SLOPIFC_EDIT_UNSUPPORTED_VERSION = 97,
 SLOPIFC_EDIT_INVALID_TOPOLOGY = 98,
 SLOPIFC_EDIT_INVALID_BREP_GEOMETRY = 99,
 SLOPIFC_EDIT_BREP_ENCODING_UNAVAILABLE = 100,
};
enum {
 SLOPIFC_EDIT_FEATURE_SESSION = 1u << 0,
 SLOPIFC_EDIT_FEATURE_INDEXED_COMMIT = 1u << 1,
 SLOPIFC_EDIT_FEATURE_HISTORY = 1u << 2,
 SLOPIFC_EDIT_FEATURE_PULL_SAVE = 1u << 3,
 SLOPIFC_EDIT_FEATURE_PATH_PUBLICATION = 1u << 4,
 SLOPIFC_EDIT_FEATURE_COMMITTED_READS = 1u << 5
};
enum { SLOPIFC_EDIT_FEATURE_GUARDED_PATH_PUBLICATION = 1u << 6 };
/* M6 A1a: SlopIfcEditView pins and paged pinned reads. Bits 7-13 belong
   to M5-2 and 14-20 to M5-3. */
enum { SLOPIFC_EDIT_FEATURE_PINNED_VIEWS = 1u << 21 };
/* M6 A1b: live validation reports and diagnostic-delta preflight, and the
   OPENED view selector. Bits 22-23 belong to GH E2, 24 to the M5-2b edit
   ledger. */
enum { SLOPIFC_EDIT_FEATURE_LIVE_VALIDATION = 1u << 25 };
enum { SLOPIFC_EDIT_FEATURE_COMPARE_V1 = 1u << 26 };
#define SLOPIFC_EDIT_FEATURE_TRANSFORMS (UINT64_C(1) << 31)
#define SLOPIFC_EDIT_FEATURE_COMPARE_HEAD_V1 (UINT64_C(1) << 32)
#define SLOPIFC_EDIT_FEATURE_STOREYS (UINT64_C(1) << 33)
#define SLOPIFC_EDIT_FEATURE_BYOG (UINT64_C(1) << 35)
#define SLOPIFC_EDIT_FEATURE_BIM (UINT64_C(1) << 34)
enum {
 SLOPIFC_EDIT_EXPECTED_REVISION = 1u << 0,
 SLOPIFC_EDIT_NO_REPLACE = 1u << 1
};
enum { SLOPIFC_EDIT_PATH_DELIVERY_ONLY = 1u << 0 };
enum {
 SLOPIFC_EDIT_RESULT_STATE = 1,
 SLOPIFC_EDIT_RESULT_MUTATION = 2,
 SLOPIFC_EDIT_RESULT_CHANGE = 3,
 SLOPIFC_EDIT_RESULT_CLEAR_PREFLIGHT = 4,
 SLOPIFC_EDIT_RESULT_CHUNK = 5,
 SLOPIFC_EDIT_RESULT_BUFFER = 6,
 SLOPIFC_EDIT_RESULT_READ = 7,
 SLOPIFC_EDIT_RESULT_VIEW_PAGE = 8,
 SLOPIFC_EDIT_RESULT_EDIT_LIST = 9,
 SLOPIFC_EDIT_RESULT_VALIDATION = 10,
 SLOPIFC_EDIT_RESULT_COMPARE = 11
};
enum { SLOPIFC_EDIT_LIFECYCLE_EDITING = 1, SLOPIFC_EDIT_LIFECYCLE_CLOSED = 2 };
/* OVERLAY_BASE: a frozen base (revision 0, dirty 0) or an applied overlay
   (its published revision; dirty 1 when it differs from the source). */
enum { SLOPIFC_EDIT_LIFECYCLE_FROZEN = 3 };
enum {
 SLOPIFC_EDIT_IDENTITY_FILE_ID = 1,
 SLOPIFC_EDIT_IDENTITY_PATH_AND_DIGEST = 2
};
typedef struct { const uint8_t *ptr; uint64_t len; } SlopIfcEditBytes;
/* Zero cap means uncapped. The cap covers the record store and editing
   allocations that the model owns. Independently owned results and errors
   use their own allocations. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 uint64_t expected_revision, memory_cap_bytes;
 SlopIfcEditCancellation *cancellation;
} SlopIfcEditOptions;
/* Meshes, sweeps, mapped items, products, storeys and analytic Breps may
   join a transaction. Pass &options.base with descriptor_size set to the
   extended size and flags = STAGE_BUILDER. Only the created view is valid
   until publish. A failed build aborts the transaction. */
#define SLOPIFC_EDIT_FEATURE_PRODUCT_SHAPES (UINT64_C(1) << 41)
#define SLOPIFC_EDIT_FEATURE_PRODUCT_ATTRIBUTES (UINT64_C(1) << 39)
#define SLOPIFC_EDIT_FEATURE_BUILDER_IDS (UINT64_C(1) << 38)
/* Products, storeys and bootstrap. Pass 16 big-endian bytes per row in random_bytes.
   For bootstrap supply project then, if spatial, site, building and storey.
   The builder derives relationship IDs. Mutually exclusive with random bytes. */
#define SLOPIFC_EDIT_STABLE_IDS (1u << 5)
#define SLOPIFC_EDIT_FEATURE_STAGED_BUILDERS (UINT64_C(1) << 37)
enum { SLOPIFC_EDIT_STAGE_BUILDER = 1u << 2 };
typedef struct { SlopIfcEditOptions base; uint64_t token; } SlopIfcEditBuilderOptions;
/* Each element of the contiguous edit array contains one value-wire v1 value. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, entity_id;
 uint32_t attribute_index, value_wire_version;
 SlopIfcEditBytes value;
} SlopIfcAttributeEdit;
typedef struct {
 uint32_t lifecycle, dirty;
 uint64_t revision, saved_revision, storage_generation, entity_count,
          slot_high_water, undo_count, redo_count,
          requested_bytes, peak_requested_bytes, owner_generation;
} SlopIfcEditState;
typedef struct {
 uint64_t revision;
 uint32_t semantics_changed, geometry_changed;
 const uint64_t *touched_ids;
 uint64_t touched_count, entity_count, slot_high_water;
} SlopIfcEditChange;
typedef struct {
 uint64_t needed_bytes, available_bytes, live_bytes, reclaimable_bytes;
 uint32_t fits, reserved;
} SlopIfcEditClearPreflight;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t kind, final;
 uint64_t ordinal;
 SlopIfcEditState state;
 SlopIfcEditChange change;
 SlopIfcEditClearPreflight preflight;
 SlopIfcEditBytes bytes;
 uint64_t history_bytes; /* get_state only: counting it walks the whole history */
} SlopIfcEditResultView;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, owner_generation, revision, storage_generation, next_slot;
} SlopIfcEditCursor;
typedef struct {
 uint64_t id, slot;
 uint32_t type_id, attribute_count;
 SlopIfcEditBytes type_name, guid;
} SlopIfcEditReadRow;
/* Borrowed until result_release. count applies to rows or integers. Cursor
   stamps describe the read; only read_entities advances next_slot. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 SlopIfcEditCursor cursor;
 uint64_t count;
 const SlopIfcEditReadRow *rows;
 const uint64_t *integers;
 SlopIfcEditBytes bytes;
} SlopIfcEditReadView;
enum { SLOPIFC_EDIT_DIFF_ORIGINAL = 0, SLOPIFC_EDIT_DIFF_SAVED = 1 };
/* Absent indices, arities, and revisions are UINT64_MAX. Absent IDs are zero.
   Builder refusals name the input column (static text) and use request_index
   for the zero-based input row when one applies. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 SlopIfcEditStatus code;
 uint32_t reserved_status;
 SlopIfcEditBytes reason;
 uint64_t request_index, product_index, expected_revision, current_revision,
          entity_id, referenced_id, attribute_index, requested_attribute_index,
          record_arity, schema_arity, required_random_bytes, property_id, property_set_id;
 SlopIfcEditBytes entity_type, expected_type, attribute_name, requested_attribute_name,
                  expected_kind, received_kind, property_name, set_name, column;
 uint64_t ring_index; /* polyline builder refusals: zero-based ring in the row */
 uint64_t table_row; /* analytic Brep refusals: zero-based row in column */
} SlopIfcEditErrorView;
typedef struct { uint64_t volume; uint8_t file[16]; } SlopIfcEditFileIdentity;
/* identity_strength describes the destination key. A provider with usable
   directory IDs can still leave an existing file_identity zero. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t identity_strength, exists;
 SlopIfcEditFileIdentity parent_identity, file_identity;
 SlopIfcEditBytes canonical_parent, canonical_leaf, resolved_path;
} SlopIfcEditPathIdentityView;
/* queue_ns is the wait for other saves of this process. */
typedef struct {
 uint64_t produce_ns, flush_ns, queue_ns, replace_ns;
} SlopIfcEditPathTimings;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t identity_strength;
 uint64_t revision, byte_count;
 SlopIfcEditFileIdentity installed_identity;
 SlopIfcEditBytes resolved_path;
 uint8_t sha256[32];
 SlopIfcEditPathTimings timings;
} SlopIfcEditPathOutcomeView;

uint32_t slopifc_native_edit_abi_version(void);
uint64_t slopifc_native_edit_features(void);
uint32_t slopifc_native_edit_value_wire_version(void);
/* Optional error handles and result contents are owned independently of the
   model. View spans last until the owning handle is released. Operations
   accepting an error output clear this thread's fallback on entry, then set
   it to the error name on failure, even if no error handle can be allocated.
   Other calls leave it untouched. */
const char *slopifc_native_edit_last_error(void);
/* Copies min(capacity, sizeof) bytes and sets descriptor_size to the bytes
   written. capacity must be at least 272, the layout before column. */
SlopIfcEditStatus slopifc_native_edit_error_view(const SlopIfcEditError *, SlopIfcEditErrorView *, uint32_t capacity);
void slopifc_native_edit_error_release(SlopIfcEditError *);
SlopIfcEditStatus slopifc_native_edit_result_view(const SlopIfcEditResult *, SlopIfcEditResultView *, uint32_t capacity);
void slopifc_native_edit_result_release(SlopIfcEditResult *);

/* Hold a live reference when initiating a call and serialize final release
   against call initiation. Cancellation can be requested from any thread.
   Keep the token alive through the call receiving it. Saves retain their token. */
SlopIfcEditStatus slopifc_native_edit_cancel_create(SlopIfcEditCancellation **);
void slopifc_native_edit_cancel_request(SlopIfcEditCancellation *);
void slopifc_native_edit_cancel_release(SlopIfcEditCancellation *);
SlopIfcEditStatus slopifc_native_edit_open_bytes(const uint8_t *, uint64_t, const SlopIfcEditOptions *, SlopIfcEditModel **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_open_path(const uint8_t *, uint64_t, const SlopIfcEditOptions *, SlopIfcEditModel **, SlopIfcEditError **);
/* Close signals cancellation and revokes the model. Before returning, it
   drains admitted comparisons and releases the pins they own on both
   endpoints. Callers still own any views they acquired. Release drops a
   caller's reference. Every successful open or retain requires one release. */
void slopifc_native_edit_close(SlopIfcEditModel *);
/* Checked close returns INVALID_STATE from any Compare admission callback
   on the calling thread. A null model checks admission without closing a model.
   A refused void close records InvalidState in last_error and leaves the
   model open. The caller must close it again after the callback returns. */
SlopIfcEditStatus slopifc_native_edit_close_checked(SlopIfcEditModel *, SlopIfcEditError **);
void slopifc_native_edit_retain(SlopIfcEditModel *);
void slopifc_native_edit_release(SlopIfcEditModel *);
uint32_t slopifc_native_edit_is_closed(const SlopIfcEditModel *);
SlopIfcEditStatus slopifc_native_edit_get_revision(SlopIfcEditModel *, uint64_t *, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_get_state(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);
/* O(1) state counters without computing history_bytes or allocating a result. */
SlopIfcEditStatus slopifc_native_edit_read_state(SlopIfcEditModel *, SlopIfcEditState *, uint32_t capacity, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_get_change_summary(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_commit(SlopIfcEditModel *, const SlopIfcAttributeEdit *, uint64_t, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_undo(SlopIfcEditModel *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_redo(SlopIfcEditModel *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_can_clear_history(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_clear_history(SlopIfcEditModel *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);

/* Committed reads serialize with publication on the same model. Read results
   are allocated outside memory_cap_bytes and can outlive the model. Input
   arrays are used only during the call. */
SlopIfcEditStatus slopifc_native_edit_result_read_view(const SlopIfcEditResult *, SlopIfcEditReadView *, uint32_t capacity);
/* Pass the result cursor into the next call. An empty page is EOF. Pages
   enumerate live physical slots in order with only id, slot and type_id set.
   A revision or storage generation change invalidates the cursor. */
SlopIfcEditStatus slopifc_native_edit_cursor_begin(SlopIfcEditModel *, SlopIfcEditCursor *, uint32_t capacity, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_read_entities(SlopIfcEditModel *, const SlopIfcEditCursor *, uint32_t limit, SlopIfcEditResult **, SlopIfcEditError **);
/* Find returns one metadata row. Project returns metadata in input order.
   Missing/deleted IDs and absent GUIDs return UNKNOWN_ENTITY. A projection
   error identifies the missing Express ID and zero-based request index.
   A nullable token is polled while it runs. */
SlopIfcEditStatus slopifc_native_edit_find_entity(SlopIfcEditModel *, uint64_t id, SlopIfcEditResult **, SlopIfcEditError **);
/* The GlobalId must be 22 decoded bytes. If several live records share it,
   the last in STEP output order wins. A lookup miss includes the requested
   GlobalId in the owned error reason, escaped and truncated for long input. */
SlopIfcEditStatus slopifc_native_edit_find_element_by_guid(SlopIfcEditModel *, const uint8_t *, uint64_t len, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_project_metadata(SlopIfcEditModel *, const uint64_t *, uint64_t count, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
/* Counts are dense by generated schema type ID. Type selection returns
   Express IDs in live slot order. Unknown types return an empty selection.
   include_subtypes must be zero or one. */
SlopIfcEditStatus slopifc_native_edit_get_type_counts(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_query_type(SlopIfcEditModel *, const uint8_t *, uint64_t len, uint32_t include_subtypes, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_get_schema(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);
/* JSON bytes with opaqueCount and opaqueTypes in first-seen order. */
SlopIfcEditStatus slopifc_native_edit_get_open_diagnostics(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);
/* Indices outside the live record's attribute count return ATTRIBUTE_INDEX. */
/* A valid positional attribute of an opaque extension has an empty name. */
SlopIfcEditStatus slopifc_native_edit_get_attribute_name(SlopIfcEditModel *, uint64_t id, uint32_t index, SlopIfcEditResult **, SlopIfcEditError **);
/* Writes 1 when the entity has the named type or a subtype of it, else 0. */
SlopIfcEditStatus slopifc_native_edit_is_a(SlopIfcEditModel *, uint64_t id, const uint8_t *name, uint64_t len, uint32_t *out, SlopIfcEditError **);
/* One value as the descriptor slopifc_native_value fills; children are only
   counted. The result owns the text or bytes that the descriptor points to.
   It is null when the value has none. */
SlopIfcEditStatus slopifc_native_edit_value(SlopIfcEditModel *, uint64_t id, const uint32_t *path, uint64_t count, SlopIfcValue *out, SlopIfcEditResult **, SlopIfcEditError **);
/* Value paths are zero-based indices (attribute, then children). An empty path
   reads all attributes of the entity as one list.
   Values use the tagged semantic JSON value shape. Query semantics uses the
   existing semantic JSON v1 batch shape with an explicit ID selection.
   All byte results are length-delimited. */
SlopIfcEditStatus slopifc_native_edit_read_value(SlopIfcEditModel *, uint64_t id, const uint32_t *path, uint64_t count, SlopIfcEditResult **, SlopIfcEditError **);
/* A nullable cancellation token is checked during lazy index preparation and
   before each product. A cancelled build leaves the index unpublished. */
SlopIfcEditStatus slopifc_native_edit_query_semantics(SlopIfcEditModel *, const uint64_t *, uint64_t count, uint32_t include_type, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
/* The same selection and cancellation as query_semantics. The result bytes are
   semantic binary format 1 (see slopifc_semantic_query_binary). */
SlopIfcEditStatus slopifc_native_edit_query_semantics_binary(SlopIfcEditModel *, const uint64_t *, uint64_t count, uint32_t include_type, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
/* SHA-256 of the opening bytes (32 raw bytes), including any BOM. Diff uses
   the same v1 statement-change wire as slopifc_wasm_edit_diff. */
SlopIfcEditStatus slopifc_native_edit_get_source_digest(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_diff(SlopIfcEditModel *, uint32_t baseline, SlopIfcEditResult **, SlopIfcEditError **);

/* A zero chunk size chooses 64 KiB. Sizes above 1 MiB are rejected.
   OK with a null result from save_next is EOF. Every offered chunk owns its
   bytes, including across save/model close. Accept its ordinal after full
   delivery. Call mark_saved only after successful sink completion. */
SlopIfcEditStatus slopifc_native_edit_save_begin(SlopIfcEditModel *, uint32_t chunk_size, const SlopIfcEditOptions *, SlopIfcEditSave **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_save_next(SlopIfcEditSave *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_save_accept(SlopIfcEditSave *, uint64_t ordinal, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_save_buffered(SlopIfcEditModel *, const SlopIfcEditOptions *, SlopIfcEditResult **bytes, SlopIfcEditSave **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_mark_saved(SlopIfcEditModel *, SlopIfcEditSave *, const SlopIfcEditOptions *, SlopIfcEditError **);
void slopifc_native_edit_release_save(SlopIfcEditSave *);

/* Writes and flushes a temporary beside the destination, then swaps it in
   atomically and marks the model saved. The outcome describes the installed
   file: the byte count and SHA-256 come from the write, and the file is not
   read again. On any error there is no outcome, the old file is in place and
   the model stays unsaved.
   Saves of one process take turns from the destination check to the swap,
   whatever their paths, because one mutex serves them all. A cancellation
   requested while a save waits takes effect when its turn comes.
   NO_REPLACE returns UNSUPPORTED_OPERATION without installing if the
   filesystem cannot atomically install only when the destination is absent. */
SlopIfcEditStatus slopifc_native_edit_save_publish_path(SlopIfcEditModel *, const uint8_t *, uint64_t, const SlopIfcEditOptions *, SlopIfcEditPathOutcome **, SlopIfcEditError **);
/* Identity and the 32-byte SHA-256 are independent, optional preconditions
   checked in the save's turn. Identity binds the resolved key and
   the current entry's existence and file ID (where available). A mismatch
   returns DESTINATION_CHANGED, or DESTINATION_CONTENT_CHANGED for a digest
   mismatch. Use both for an in-place write based on a previously read file.
   Filesystems generally provide no compare-and-replace rename against
   external writers. The last observation precedes the anchored rename.
   DELIVERY_ONLY leaves the saved baseline as it was. */
SlopIfcEditStatus slopifc_native_edit_save_publish_path_ex(SlopIfcEditModel *, const uint8_t *, uint64_t, const SlopIfcEditOptions *, const SlopIfcEditPathIdentity *expected_destination, const uint8_t expected_current_sha256[32], uint32_t flags, SlopIfcEditPathOutcome **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_path_identity(const uint8_t *, uint64_t, SlopIfcEditPathIdentity **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_path_identity_view(const SlopIfcEditPathIdentity *, SlopIfcEditPathIdentityView *, uint32_t capacity);
void slopifc_native_edit_path_identity_release(SlopIfcEditPathIdentity *);
SlopIfcEditStatus slopifc_native_edit_path_outcome_view(const SlopIfcEditPathOutcome *, SlopIfcEditPathOutcomeView *, uint32_t capacity);
void slopifc_native_edit_path_outcome_release(SlopIfcEditPathOutcome *);

/* M5 PR 2 helpers, inspection, delete and staged commands. Each group has
   its own feature bit. Mutations publish at most once and consume one undo entry when
   content changes; any failure, including cancellation, publishes nothing.
   Results and errors own their spans and can outlive the model. */
enum {
 SLOPIFC_EDIT_FEATURE_PROPERTY_HELPERS = 1u << 7,
 SLOPIFC_EDIT_FEATURE_REFERENCE_QUERIES = 1u << 8,
 SLOPIFC_EDIT_FEATURE_NAMED_EDITS = 1u << 9,
 SLOPIFC_EDIT_FEATURE_INSPECTION = 1u << 10,
 SLOPIFC_EDIT_FEATURE_GUARDED_DELETE = 1u << 11,
 SLOPIFC_EDIT_FEATURE_SAFE_DELETE = 1u << 12
};
/* Helper flags use one bit per concept in every helper option and request
   struct below: 0 EXPECTED_REVISION (shared with SlopIfcEditOptions),
   1 CREATE, 2 RANDOM_BYTES, 3 PRODUCTS, 4 CONVERT, 5 VALUE_TYPE, 6 DRY_RUN.
   Each struct accepts only the bits its comment lists. A present
   random_bytes span replaces OS entropy and never refills.
   descriptor_size: a struct passed alone (options, SlopIfcAddPropertySet)
   accepts descriptor_size >= sizeof for forward extension; an array element
   (SlopIfcPropertyEdit, SlopIfcNamedAttributeEdit, SlopIfcMembershipEdit,
   SlopIfcEditCommand) must equal sizeof, because it sets the stride. The
   single set_property_value form reads one array element. */
enum {
 SLOPIFC_EDIT_RANDOM_BYTES = 1u << 2,
 SLOPIFC_EDIT_QUANTITY_SET = 1u << 7,
 SLOPIFC_EDIT_DRY_RUN = 1u << 6
};
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 uint64_t expected_revision;
 SlopIfcEditBytes random_bytes;
 SlopIfcEditCancellation *cancellation;
} SlopIfcEditHelperOptions;
/* kind: 0 omitted, 1 existing id, 2 create or reuse for user/application. */
typedef struct {
 uint32_t kind, reserved;
 uint64_t id, user, application;
 int64_t timestamp;
} SlopIfcEditOwnerHistory;
/* flags: EXPECTED_REVISION, CREATE_NAME (create_name names a new property in
   property_set; property is ignored), VALUE_TYPE (explicit wrapper).
   scope: 0 only-this (default), 1 shared. */
enum { SLOPIFC_EDIT_PROPERTY_CREATE_NAME = 1u << 1, SLOPIFC_EDIT_PROPERTY_VALUE_TYPE = 1u << 5 };
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, scope;
 uint64_t expected_revision;
 const uint64_t *products;
 uint64_t product_count, property_set, property;
 SlopIfcEditBytes create_name, value_type;
 uint32_t value_wire_version, reserved_value;
 SlopIfcEditBytes value;
 SlopIfcEditOwnerHistory owner_history;
} SlopIfcPropertyEdit;
typedef struct { SlopIfcEditBytes name; uint32_t value_wire_version, reserved; SlopIfcEditBytes value; } SlopIfcSingleValue;
/* flags: EXPECTED_REVISION, RANDOM_BYTES (exactly 32 bytes), QUANTITY_SET.
   QUANTITY_SET creates IfcElementQuantity from typed length, area, volume,
   count, mass or time measures. Updates take the unwrapped numeric value. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 uint64_t expected_revision;
 const uint64_t *products;
 uint64_t product_count;
 SlopIfcEditBytes name;
 const SlopIfcSingleValue *properties;
 uint64_t property_count;
 SlopIfcEditOwnerHistory owner_history;
 SlopIfcEditBytes random_bytes;
} SlopIfcAddPropertySet;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, relationship;
 const uint64_t *add;
 uint64_t add_count;
 const uint64_t *remove;
 uint64_t remove_count;
} SlopIfcMembershipEdit;
typedef struct { uint64_t product, property_set, property; } SlopIfcEditRoute;
typedef struct { uint64_t id; uint8_t global_id[22], reserved[2]; } SlopIfcEditCreated;
/* Mutation results (kind MUTATION) add these fields. property_set_id is the
   resulting (last) set of a property helper. applied is zero for a dry run.
   Named edits report one route per selected product, in selection order;
   attribute routes have zero set and property. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, property_set_id;
 uint32_t applied, reserved_applied;
 const SlopIfcEditRoute *routes;
 uint64_t route_count;
 const uint64_t *removed_ids;
 uint64_t removed_count;
 const uint64_t *updated_ids;
 uint64_t updated_count;
 const SlopIfcEditCreated *created;
 uint64_t created_count;
} SlopIfcEditHelperView;
/* REFERRERS_BLOCKED: one entry per (live referring row, blocked target)
   pair, sorted by blocked target, then entity, so a row naming several
   targets appears in each target's group. attribute_index is UINT32_MAX when
   unknown and is the top-level slot of that target's first token. The list
   is diagnostic: if it cannot be allocated, the status stays
   REFERRERS_BLOCKED and the view reports count = 0 with the true total, so
   count < total marks an incomplete list. */
typedef struct {
 uint64_t entity, target;
 uint32_t attribute_index, reserved;
 SlopIfcEditBytes entity_type;
} SlopIfcEditReferrer;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, total, count;
 const SlopIfcEditReferrer *referrers;
} SlopIfcEditReferrerView;
SlopIfcEditStatus slopifc_native_edit_result_helper_view(const SlopIfcEditResult *, SlopIfcEditHelperView *, uint32_t capacity);
SlopIfcEditStatus slopifc_native_edit_error_referrers(const SlopIfcEditError *, SlopIfcEditReferrerView *, uint32_t capacity);

/* Property helpers (TS setPropertyValue(s), addPropertySet,
   updateRelationshipMembers, removeAddedPropertySet, generateGlobalId).
   Per-request expected revisions are checked with the call's option
   against one pre-mutation revision. An internal entropy pool of 64 bytes
   per product refills on INSUFFICIENT_ENTROPY; an explicit pool must be a
   multiple of 16 bytes and reports required_random_bytes instead. */
SlopIfcEditStatus slopifc_native_edit_set_property_value(SlopIfcEditModel *, const SlopIfcPropertyEdit *, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_set_property_values(SlopIfcEditModel *, const SlopIfcPropertyEdit *, uint64_t count, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_add_property_set(SlopIfcEditModel *, const SlopIfcAddPropertySet *, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_update_relationship_members(SlopIfcEditModel *, const SlopIfcMembershipEdit *, uint64_t count, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* Removes a set added since the saved baseline with its private single values
   and added relationships; refuses existing or shared records. */
SlopIfcEditStatus slopifc_native_edit_remove_added_property_set(SlopIfcEditModel *, uint64_t set, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* flags: RANDOM_BYTES with exactly 16 bytes, or zero for OS entropy. */
SlopIfcEditStatus slopifc_native_edit_generate_global_id(const uint8_t *random_bytes, uint64_t len, uint32_t flags, uint8_t out[22], SlopIfcEditError **);

/* Reference queries. Roles: 0 property (owning sets), 1 set (relationship
   and type-object owners), 2 type (assigned products), 3 product (property
   relationships), 4 assigned-type (type objects). ID 0 primes the index.
   Results are sorted integers. Visible users mask an inherited type value
   when the occurrence set has the same name and property name. The count is
   the single integer of its result. A nullable token is polled during lazy
   index preparation. */
/* Role 5 returns every current referrer ID once, in ascending order. */
SlopIfcEditStatus slopifc_native_edit_reference_owners(SlopIfcEditModel *, uint64_t id, uint32_t role, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_visible_property_users(SlopIfcEditModel *, uint64_t set, uint64_t property, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_visible_property_user_count(SlopIfcEditModel *, uint64_t set, uint64_t property, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
/* Zero or one integer. Entities without an OwnerHistory attribute return INVALID_ARGUMENT. */
SlopIfcEditStatus slopifc_native_edit_get_owner_history(SlopIfcEditModel *, uint64_t id, SlopIfcEditResult **, SlopIfcEditError **);
/* JSON results (u64 IDs as decimal strings): {"propertySet","property","inherited"}
   or null; the batch form is an array in input order. */
SlopIfcEditStatus slopifc_native_edit_find_property_by_name(SlopIfcEditModel *, uint64_t id, const uint8_t *set, uint64_t set_len, const uint8_t *property, uint64_t property_len, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_find_properties_by_name(SlopIfcEditModel *, const uint64_t *ids, uint64_t count, const uint8_t *set, uint64_t set_len, const uint8_t *property, uint64_t property_len, SlopIfcEditResult **, SlopIfcEditError **);
/* Reference index. Zero cap is uncapped (prepareEditReferences). The result
   bytes are this info. A cancelled build publishes nothing. Release returns
   the overlay's owned pages (a borrowed frozen-base segment stays alive until
   the base is released) and keeps helpers on exact scans until prepared again. */
typedef struct {
 uint64_t segment_bytes, delta_bytes, filter_bytes, covered_targets, edges,
          build_peak, fallback_scans, scanned_bodies, link_operations;
 uint32_t present, flags;
} SlopIfcEditReferenceIndexInfo;
SlopIfcEditStatus slopifc_native_edit_prepare_reference_index(SlopIfcEditModel *, uint64_t cap_bytes, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_get_reference_index_info(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_release_reference_index(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);

/* Named edits (TS setAttribute(s), setProperty). Attribute edits target
   scalar attributes of an IfcObjectDefinition and refuse identity and
   structural slots. id zero with PRODUCTS is the { products } target form;
   otherwise present products must start with id. */
/* flags: EXPECTED_REVISION, PRODUCTS. */
enum { SLOPIFC_EDIT_NAMED_PRODUCTS = 1u << 3 };
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 uint64_t expected_revision;
 const uint64_t *products;
 uint64_t product_count;
 SlopIfcEditCancellation *cancellation;
} SlopIfcEditNamedOptions;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 uint64_t expected_revision, express_id;
 SlopIfcEditBytes name;
 const uint64_t *products;
 uint64_t product_count;
 uint32_t value_wire_version, reserved_value;
 SlopIfcEditBytes value;
} SlopIfcNamedAttributeEdit;
/* flags: EXPECTED_REVISION, CREATE, RANDOM_BYTES, PRODUCTS, CONVERT (requires
   VALUE_TYPE), VALUE_TYPE: the shared bits above. scope: 0 only-this, 1 shared. */
enum {
 SLOPIFC_EDIT_NAMED_CREATE = 1u << 1,
 SLOPIFC_EDIT_NAMED_PROPERTY_PRODUCTS = 1u << 3,
 SLOPIFC_EDIT_NAMED_CONVERT = 1u << 4,
 SLOPIFC_EDIT_NAMED_VALUE_TYPE = 1u << 5
};
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, scope;
 uint64_t expected_revision;
 const uint64_t *products;
 uint64_t product_count;
 SlopIfcEditBytes value_type;
 SlopIfcEditOwnerHistory owner_history;
 SlopIfcEditBytes random_bytes;
 SlopIfcEditCancellation *cancellation;
} SlopIfcEditNamedPropertyOptions;
SlopIfcEditStatus slopifc_native_edit_set_attribute(SlopIfcEditModel *, uint64_t id, const uint8_t *name, uint64_t name_len, uint32_t value_wire_version, const uint8_t *value, uint64_t value_len, const SlopIfcEditNamedOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_set_attributes(SlopIfcEditModel *, const SlopIfcNamedAttributeEdit *, uint64_t count, const SlopIfcEditNamedOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_set_property(SlopIfcEditModel *, uint64_t id, const uint8_t *set, uint64_t set_len, const uint8_t *property, uint64_t property_len, uint32_t value_wire_version, const uint8_t *value, uint64_t value_len, const SlopIfcEditNamedPropertyOptions *, SlopIfcEditResult **, SlopIfcEditError **);

/* Inspection (TS inspectEdit(s), getPropertyScope) as JSON from one revision.
   The scope page holds 20 labels from offset; include_ids adds every ID. */
SlopIfcEditStatus slopifc_native_edit_inspect_edit(SlopIfcEditModel *, uint64_t id, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_inspect_edits(SlopIfcEditModel *, const uint64_t *ids, uint64_t count, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_get_property_scope(SlopIfcEditModel *, uint64_t set, uint64_t property, uint64_t offset, uint32_t include_ids, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);

/* Edit ledger (M5-2b; TS getEditLedger, getLedgerElements) as JSON from one
   revision. baseline: 0 original, 1 saved (the TS default). The ledger holds
   the diff records, the TS ledger rows and the sorted affected product IDs.
   Element pages label ids in input order with class/type groups: limit 0
   returns every match, other limits are capped at 100 (the TS default is 50),
   and the UTF-8 filter matches case-insensitively. IDs are decimal strings.
   Bits 22-23 are Grasshopper E2's (#394). */
enum { SLOPIFC_EDIT_FEATURE_EDIT_LEDGER = 1u << 24 };
SlopIfcEditStatus slopifc_native_edit_get_edit_ledger(SlopIfcEditModel *, uint32_t baseline, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_get_ledger_elements(SlopIfcEditModel *, const uint64_t *ids, uint64_t count, const uint8_t *filter, uint64_t filter_len, uint64_t offset, uint64_t limit, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);

/* Enumeration registry (M5-2c; TS ifcEnumerationValues). Needs no model.
   schema: SLOPIFC_EDIT_SCHEMA_* (map IFC2X3TC1 to IFC2X3 and IFC4ADD2 or
   IFC4ADD2TC1 to IFC4 first; other values are INVALID_VALUE). The READ
   result's bytes are UTF-8 JSON: the literals in EXPRESS declaration order,
   or null when the schema declares no enumeration of that name. The name
   matches ASCII case-insensitively. The cursor is zero. Bits 25-26 are M6
   A1b's and M7 C1a's. */
enum { SLOPIFC_EDIT_FEATURE_ENUMERATION_VALUES = 1u << 27 };
SlopIfcEditStatus slopifc_native_edit_enumeration_values(uint32_t schema, const uint8_t *type_name, uint64_t len, SlopIfcEditResult **, SlopIfcEditError **);

/* Same schema numbering and lifetime as enumeration_values. The JSON array
   contains {name,derived} in STEP order, or null for an unknown entity type. */
#define SLOPIFC_EDIT_FEATURE_TYPE_ATTRIBUTES (UINT64_C(1) << 36)
SlopIfcEditStatus slopifc_native_edit_type_attributes(uint32_t schema, const uint8_t *type_name, uint64_t len, SlopIfcEditResult **, SlopIfcEditError **);

/* Same schema numbering and lifetime as enumeration_values. An unknown entity
   returns JSON null. Otherwise {name,abstract,supertype,attributes} uses
   uppercase entity names and a null supertype for roots. STEP-ordered slots
   contain {name,optional,derived,typeName,kind,aggregates}. The declared
   typeName retains IFC aliases. kind describes the resolved element type.
   Aggregate dimensions {kind,lower,upper,unique} run outermost first, with
   null for an unbounded limit. See docs/schema-inspection.md. */
#define SLOPIFC_EDIT_FEATURE_SCHEMA_INSPECTION (UINT64_C(1) << 45)
SlopIfcEditStatus slopifc_native_edit_entity_info(uint32_t schema, const uint8_t *type_name, uint64_t len, SlopIfcEditResult **, SlopIfcEditError **);

/* Element-data resolver (M5 PR 5; TS session getElementData,
   getElementIdentity, getEditContext and clearCache). READ results (kind 7)
   hold UTF-8 JSON from one revision with IDs and revisions as decimal
   strings. For a missing entity, get_element_data and get_element_identity
   return the JSON `null`, and get_edit_context returns its object without a
   `data` member. There is no renderAnchor. Element data is cached per
   revision, as in the default TS session, until a publication or
   clear_cache; under a memory cap the cache is dropped rather than failing a
   read. Returned results stay valid. ID 0 is INVALID_ENTITY_ID. A cancelled
   token is CANCELLED and an active transaction TRANSACTION_ACTIVE, cached or
   not. Bit 26 is M7 C3's, 27 M5-2c's. */
enum { SLOPIFC_EDIT_FEATURE_ELEMENT_DATA = 1u << 28 };
enum { SLOPIFC_EDIT_ELEMENT_INCLUDE_CONTEXT = 1u, SLOPIFC_EDIT_IDENTITY_INCLUDE_DESCRIPTION = 1u };
SlopIfcEditStatus slopifc_native_edit_get_element_data(SlopIfcEditModel *, uint64_t id, uint32_t flags, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_get_element_identity(SlopIfcEditModel *, uint64_t id, uint32_t flags, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_get_edit_context(SlopIfcEditModel *, uint64_t id, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_clear_cache(SlopIfcEditModel *, SlopIfcEditError **);

/* Hybrid attach (M5 PR 5): an edit model over an open reader handle of
   this same library (SlopIfcFile, or the Python core's file handle). The edit
   store indexes the reader's exact opening bytes in place and never re-reads
   its path. The reader stays usable and keeps the opening snapshot. The caller
   keeps the reader open until `release` runs: exactly once, after the edit
   model's final release, and only when attach returned OK. Options take
   memory_cap_bytes and cancellation, as for open; the reader's bytes do not
   count against the cap. */
enum { SLOPIFC_EDIT_FEATURE_ATTACH = 1u << 29 };
typedef struct {
    uint32_t abi_version, descriptor_size;
    uint64_t reserved;
    void (*release)(void *context);
    void *context;
} SlopIfcEditAttachOptions;
SlopIfcEditStatus slopifc_native_edit_attach(const SlopIfcFile *eager, const SlopIfcEditAttachOptions *, const SlopIfcEditOptions *, SlopIfcEditModel **, SlopIfcEditError **);

/* Guarded delete in one undo step; REFERRERS_BLOCKED reports the complete
   referrer groups through error_referrers. */
SlopIfcEditStatus slopifc_native_edit_delete(SlopIfcEditModel *, const uint64_t *ids, uint64_t count, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* Delete index commands: 0 info, 1 prepare to ready (bounded steps, token
   polled between steps; a cancelled build is discarded), 2 cancel, 3 release.
   Zero budget fields are unlimited; zero rows_per_step chooses 65536. The
   result bytes are this info (phase: 0 idle .. 4 ready, 5 deferred, 6 released). */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, retained, requested_peak, committed;
 uint32_t rows_per_step, reserved_rows;
} SlopIfcEditDeleteIndexBudget;
typedef struct {
 uint32_t phase, rows_done, rows_total, automatic_due, automatic, reserved;
 uint64_t fallback_scans, retained_bytes, requested_peak_bytes, committed_bytes, delta_bytes;
} SlopIfcEditDeleteIndexInfo;
SlopIfcEditStatus slopifc_native_edit_delete_index(SlopIfcEditModel *, uint32_t command, const SlopIfcEditDeleteIndexBudget *, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
/* Safe-delete helpers (M2-C). DRY_RUN returns the same checked change set
   (applied = 0) without publishing. remove_product flags: relationships 1,
   placement 2, representation 4, property sets 8, cascade dependents 16,
   cascade fillings 32, cascade parts 64; zero selects 31. Cascade parts
   requires relationships and includes recursively owned non-spatial product
   parts via IfcRelAggregates and IfcRelNests. Test the feature bit before
   requesting it. drop scope: 0 products, 1 types,
   2 shared definition; RANDOM_BYTES supplies 16 bytes per split. */
#define SLOPIFC_EDIT_FEATURE_CASCADE_PARTS (UINT64_C(1) << 43)
#define SLOPIFC_EDIT_REMOVE_CASCADE_PARTS UINT32_C(64)
SlopIfcEditStatus slopifc_native_edit_remove_product(SlopIfcEditModel *, uint64_t id, uint32_t flags, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* Same flags as remove_product. Borrow a nonempty array of distinct product
   IDs for the call. Check the whole set together and publish one undo step
   on success, or none on refusal or DRY_RUN. */
#define SLOPIFC_EDIT_FEATURE_REMOVE_PRODUCTS (UINT64_C(1) << 40)
SlopIfcEditStatus slopifc_native_edit_remove_products(SlopIfcEditModel *, const uint64_t *ids, uint64_t count, uint32_t flags, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* For either product removal result (including DRY_RUN), borrow the sorted,
   unique IDs of surviving products that lost a direct decomposition or port
   owner. Valid until result release. Empty returns NULL and 0. Other result
   kinds and missing output arguments return INVALID_ARGUMENT. */
#define SLOPIFC_EDIT_FEATURE_SURVIVING_PART_IDS (UINT64_C(1) << 42)
SlopIfcEditStatus slopifc_native_edit_result_surviving_part_ids(const SlopIfcEditResult *, const uint64_t **ids, uint64_t *count);
SlopIfcEditStatus slopifc_native_edit_remove_relationship_member(SlopIfcEditModel *, uint64_t relationship, uint64_t member, uint32_t cascade_dependents, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_drop_property_set(SlopIfcEditModel *, uint64_t set, uint32_t scope, const uint64_t *owners, uint64_t owner_count, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* types: at most 64 entity names (subtypes included); more returns
   RESOURCE_LIMIT. Zero selects every type. */
SlopIfcEditStatus slopifc_native_edit_purge_unreferenced(SlopIfcEditModel *, const SlopIfcEditBytes *types, uint64_t type_count, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);

/* Staged commands (STAGED_COMMANDS): one transaction runs the commands in
   order over the staged view and publishes once (one revision, one undo
   entry). A later command sees the rows of earlier ones, so a set added by
   ADD_PROPERTY_SET resolves by name in a following SET_PROPERTY. Each
   command reads only its kind's fields, which take the arguments of the
   call of the same name; the rest stay zero. Revision checks, in the call
   options and in each command, compare with the revision before the
   transaction. Any failure (a command, the final checks, cancellation or
   close) aborts every staged row and publishes nothing. A staged property
   command's internal entropy pool is four times the usual size and does
   not refill: past it the transaction fails with INSUFFICIENT_ENTROPY;
   supply random_bytes instead. The result's property_set_id is the set of
   the last ADD_PROPERTY_SET command; routes concatenate the commands'
   routes. Call options take EXPECTED_REVISION and the cancellation token. */
enum { SLOPIFC_EDIT_FEATURE_STAGED_COMMANDS = 1u << 13 };
enum {
 SLOPIFC_EDIT_COMMAND_SET_PROPERTY_VALUES = 1,
 SLOPIFC_EDIT_COMMAND_ADD_PROPERTY_SET = 2,
 SLOPIFC_EDIT_COMMAND_SET_PROPERTY = 3,
 SLOPIFC_EDIT_COMMAND_SET_ATTRIBUTES = 4
};
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t kind, reserved_kind;
 /* SET_PROPERTY_VALUES: helper_options take EXPECTED_REVISION, RANDOM_BYTES. */
 const SlopIfcPropertyEdit *property_edits;
 uint64_t property_edit_count;
 const SlopIfcEditHelperOptions *helper_options;
 /* ADD_PROPERTY_SET */
 const SlopIfcAddPropertySet *add_property_set;
 /* SET_PROPERTY */
 uint64_t express_id;
 SlopIfcEditBytes set_name, property_name;
 uint32_t value_wire_version, reserved_value;
 SlopIfcEditBytes value;
 const SlopIfcEditNamedPropertyOptions *property_options;
 /* SET_ATTRIBUTES */
 const SlopIfcNamedAttributeEdit *attribute_edits;
 uint64_t attribute_edit_count;
 const SlopIfcEditNamedOptions *attribute_options;
} SlopIfcEditCommand;
SlopIfcEditStatus slopifc_native_edit_apply_commands(SlopIfcEditModel *, const SlopIfcEditCommand *commands, uint64_t count, const SlopIfcEditHelperOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* The failing command of an apply_commands error; UINT64_MAX when no single
   command failed (call validation, final checks, publication) or the error
   came from another call. */
SlopIfcEditStatus slopifc_native_edit_error_command_index(const SlopIfcEditError *, uint64_t *out);
/* M5 PR 3 creation, bootstrap, transactions and columnar builders. Each group
   has its own feature bit, 14-20 (7-13 belong to the M5 PR 2 helpers).
   Builder, bootstrap and stamp calls stage and publish exactly one
   transaction and refuse while an explicit transaction is active. Any
   refusal publishes nothing and leaves the model unchanged, except that
   reserved IDs stay burned. Input spans are borrowed for the call; created
   IDs are owned by the result. */
enum {
 SLOPIFC_EDIT_FEATURE_CREATE = 1u << 14,
 SLOPIFC_EDIT_FEATURE_BOOTSTRAP = 1u << 15,
 SLOPIFC_EDIT_FEATURE_TRANSACTIONS = 1u << 16,
 SLOPIFC_EDIT_FEATURE_TRIANGLE_MESHES = 1u << 17,
 SLOPIFC_EDIT_FEATURE_SWEPT_SOLIDS = 1u << 18,
 SLOPIFC_EDIT_FEATURE_PRODUCTS = 1u << 19,
 SLOPIFC_EDIT_FEATURE_MAPPED_ITEMS = 1u << 20
};
enum { SLOPIFC_EDIT_SCHEMA_IFC4 = 0, SLOPIFC_EDIT_SCHEMA_IFC2X3 = 1, SLOPIFC_EDIT_SCHEMA_IFC4X3_ADD2 = 2 };
/* An empty model with the given FILE_NAME time stamp (ISO 8601, required).
   Options accept memory_cap_bytes and cancellation as for open. */
SlopIfcEditStatus slopifc_native_edit_create(uint32_t schema, const uint8_t *timestamp, uint64_t len, const SlopIfcEditOptions *, SlopIfcEditModel **, SlopIfcEditError **);

/* author_count author strings. All text is UTF-8, at most 256 characters. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 SlopIfcEditBytes timestamp;
 const SlopIfcEditBytes *authors;
 uint64_t author_count;
 SlopIfcEditBytes originating_system;
} SlopIfcEditHeaderStamp;
enum {
 SLOPIFC_EDIT_BOOTSTRAP_SPATIAL = 1u << 0,
 SLOPIFC_EDIT_BOOTSTRAP_OWNER = 1u << 1,
 SLOPIFC_EDIT_BOOTSTRAP_HEADER_STAMP = 1u << 2,
 SLOPIFC_EDIT_BOOTSTRAP_LENGTH_PREFIX = 1u << 3,
 /* Optional project units. Independent of the project length prefix. */
 SLOPIFC_EDIT_BOOTSTRAP_MASS_KG = 1u << 6,
 SLOPIFC_EDIT_BOOTSTRAP_TIME_S = 1u << 7,
 SLOPIFC_EDIT_BOOTSTRAP_POWER_W = 1u << 8,
 SLOPIFC_EDIT_BOOTSTRAP_PRESSURE_KPA = 1u << 9,
 SLOPIFC_EDIT_BOOTSTRAP_TEMPERATURE_C = 1u << 10,
 SLOPIFC_EDIT_BOOTSTRAP_FORCE_KN = 1u << 11,
 SLOPIFC_EDIT_BOOTSTRAP_MASS_DENSITY_KG_M3 = 1u << 12,
 SLOPIFC_EDIT_BOOTSTRAP_SPEED_M_S = 1u << 13,
 SLOPIFC_EDIT_BOOTSTRAP_THERMAL_TRANSMITTANCE_W_M2_K = 1u << 14,
 SLOPIFC_EDIT_BOOTSTRAP_FLOW_M3_H = 1u << 15,
 /* Bootstrap and products: use the supplied GlobalId entropy, not OS entropy. */
 SLOPIFC_EDIT_CREATE_RANDOM_BYTES = 1u << 4
};
/* IFC2X3 requires OWNER. length_prefix is an IfcSIPrefix literal without
   dots, such as MILLI. random_bytes is exactly 16 bytes, or 112 with SPATIAL;
   a short span returns INSUFFICIENT_ENTROPY with required_random_bytes. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 SlopIfcEditBytes project_name, length_prefix, site, building, storey;
 SlopIfcEditBytes person, organization, application, application_identifier, application_version;
 int64_t owner_timestamp;
 SlopIfcEditHeaderStamp header_stamp;
 SlopIfcEditBytes random_bytes;
} SlopIfcEditBootstrap;
/* To edit optional header fields, pass &request.prefix with descriptor_size
   set to sizeof(request). Set the stamp's abi_version to 2 (including the
   embedded stamp in bootstrap). Set flags 1 for description, 2 for organizations,
   4 for preprocessor_version, 8 for the FILE_NAME name. Omitted fields retain
   their original values. Older descriptors ending before name remain valid
   when flag 8 is clear. */
typedef struct {
 uint64_t flags;
 const SlopIfcEditBytes *description;
 uint64_t description_count;
 const SlopIfcEditBytes *organizations;
 uint64_t organization_count;
 SlopIfcEditBytes preprocessor_version;
 SlopIfcEditBytes name;
} SlopIfcEditHeaderFields;
typedef struct { SlopIfcEditHeaderStamp prefix; SlopIfcEditHeaderFields fields; } SlopIfcEditHeaderStampExtended;
typedef struct { SlopIfcEditBootstrap prefix; SlopIfcEditHeaderFields fields; } SlopIfcEditBootstrapExtended;
/* Zero when not created. */
typedef struct {
 uint64_t project, units, model_context, body_context, axis_context,
          site, building, storey, owner_history;
} SlopIfcEditBootstrapIds;
/* Builder and bootstrap results (kind MUTATION) carry this view. first_id
   and record_count describe a builder's contiguous batch, map_id the mapped
   items' representation map. row_ids has one ID per input row. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, first_id, record_count, map_id;
 const uint64_t *row_ids;
 uint64_t row_count;
 SlopIfcEditBootstrapIds bootstrap;
 uint64_t upper_bound, body_bytes;
} SlopIfcEditCreatedView;
/* Copies min(capacity, sizeof) bytes, as error_view; capacity >= 144. */
/* Products and storeys return row_count placement IDs, borrowed until release.
   Other results return NULL. Requires SLOPIFC_EDIT_FEATURE_BUILDER_IDS. */
const uint64_t *slopifc_native_edit_result_placement_ids(const SlopIfcEditResult *);
SlopIfcEditStatus slopifc_native_edit_result_created_view(const SlopIfcEditResult *, SlopIfcEditCreatedView *, uint32_t capacity);
/* Bootstrap requires an empty model (INVALID_STATE otherwise). */
SlopIfcEditStatus slopifc_native_edit_bootstrap(SlopIfcEditModel *, const SlopIfcEditBootstrap *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* BIM v1 request and result.bytes use the edit value codec. */
/* Query returns SLOPIFC_EDIT_RESULT_BUFFER with the versioned tuple in bytes. */
SlopIfcEditStatus slopifc_native_edit_bim_query(SlopIfcEditModel *, uint32_t version, const uint8_t *request, uint64_t request_len, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_bim_command(SlopIfcEditModel *, uint32_t version, const uint8_t *request, uint64_t request_len, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* The same commands and queries as UTF-8 JSON, for hosts without the value
   codec: {"command": "create_straight_wall", "input": {...}} or
   {"query": "recognize_wall", "input": 42}. Names and input fields are the
   native snake_case ones; unknown fields are INVALID_VALUE, omitted fields take
   their defaults and an omitted random_bytes (base64) is drawn from the OS.
   result.bytes is the typed result as JSON. request_len is at most 4 MiB. */
SlopIfcEditStatus slopifc_native_edit_bim_execute(SlopIfcEditModel *, const uint8_t *request_json, uint64_t request_len, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* Updates the time stamp, author, originating system and any explicitly
   supplied optional fields. An unchanged stamp is a same-revision no-op. */
SlopIfcEditStatus slopifc_native_edit_stamp_header(SlopIfcEditModel *, const SlopIfcEditHeaderStamp *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);

/* Explicit transactions. Tokens increase per model. A wrong token returns
   INVALID_STATE and never aborts the active transaction; any other staged
   failure aborts it. Publishing checks deferred schema and references
   against the final staged state. A transaction holding only reservations
   publishes nothing and keeps the revision. */
SlopIfcEditStatus slopifc_native_edit_begin_transaction(SlopIfcEditModel *, const SlopIfcEditOptions *, uint64_t *token, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_publish_transaction(SlopIfcEditModel *, uint64_t token, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_abort_transaction(SlopIfcEditModel *, uint64_t token, SlopIfcEditError **);
/* A contiguous block above every ID in the model; first is its first ID. */
SlopIfcEditStatus slopifc_native_edit_reserve_ids(SlopIfcEditModel *, uint64_t token, uint64_t count, uint64_t *first, SlopIfcEditError **);
/* type_name is matched case-insensitively. attributes is value wire v1: a
   u32 count, then one value per attribute. id is zero for create_typed and
   a reserved ID for create_typed_at, which may fill reservations in any
   order for forward and cyclic references. create_typed writes one ID per
   row to ids on success. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, id;
 SlopIfcEditBytes type_name;
 uint32_t value_wire_version, reserved_value;
 SlopIfcEditBytes attributes;
} SlopIfcEditTypedCreate;
SlopIfcEditStatus slopifc_native_edit_create_typed(SlopIfcEditModel *, uint64_t token, const SlopIfcEditTypedCreate *, uint64_t count, uint64_t *ids, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_create_typed_at(SlopIfcEditModel *, uint64_t token, const SlopIfcEditTypedCreate *, uint64_t count, SlopIfcEditError **);
#define SLOPIFC_EDIT_FEATURE_REPLACE_BODIES (UINT64_C(1) << 48)
/* Stage one existing Body per product using triangle mesh item IDs from the
 * transaction. All columns have count rows. NULL styles or zero entries inherit
 * the first style. The result helper view reports staged removed IDs. */
SlopIfcEditStatus slopifc_native_edit_stage_replace_bodies(SlopIfcEditModel *, uint64_t token, const uint64_t *products, const uint64_t *items, const uint64_t *styles, uint64_t count, SlopIfcEditResult **, SlopIfcEditError **);
/* Indexed attribute writes inside the transaction, including rows it created. */
SlopIfcEditStatus slopifc_native_edit_stage_attributes(SlopIfcEditModel *, uint64_t token, const SlopIfcAttributeEdit *, uint64_t count, SlopIfcEditError **);

/* Columns hold count elements of the stated type, naturally aligned; a zero
   count may pass NULL. Vector columns hold 2, 3 or 4 doubles per element.
   Offset columns hold count + 1 zero-based offsets ending at the length of
   the column they slice. Byte columns hold enum values or 0/1 flags. */
typedef struct { const uint8_t *ptr; uint64_t count; } SlopIfcEditU8Span;
typedef struct { const uint64_t *ptr; uint64_t count; } SlopIfcEditU64Span;
typedef struct { const double *ptr; uint64_t count; } SlopIfcEditF64Span;
typedef struct { const double *ptr; uint64_t count; } SlopIfcEditVec2Span;
typedef struct { const double *ptr; uint64_t count; } SlopIfcEditVec3Span;
typedef struct { const double *ptr; uint64_t count; } SlopIfcEditVec4Span;
typedef struct { const uint32_t *ptr; uint64_t count; } SlopIfcEditTriangleSpan;
typedef struct { const uint32_t *ptr; uint64_t count; } SlopIfcEditU32Span;
typedef struct { const uint32_t *ptr; uint64_t count; } SlopIfcEditEdgeVertexSpan;
/* Both axis columns may be empty for the identity orientation. */
typedef struct { SlopIfcEditVec3Span positions, axes, ref_directions; } SlopIfcEditFrames;
/* IFC4 and later write one IfcTriangulatedFaceSet per mesh. IFC2X3 writes an
   IfcFacetedBrep for a closed mesh and an IfcFaceBasedSurfaceModel otherwise.
   position_width is 4 (float) or 8 (double); positions hold vertex_count XYZ
   triples. indices hold mesh-local vertex indices, three per triangle.
   vertex_offsets and triangle_offsets hold mesh count + 1 entries. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t position_width, reserved_width;
 const void *positions;
 uint64_t vertex_count;
 SlopIfcEditTriangleSpan indices;
 SlopIfcEditU64Span vertex_offsets, triangle_offsets;
 SlopIfcEditU8Span closed;
} SlopIfcEditMeshColumns;
/* profile_kinds: 0 rectangle (width, height), 1 circle (radius), 2 I-shape
   (width, depth, web, flange), 3 polyline (rings). sweep_kinds: 0 extrusion,
   1 revolution. A polyline row's first ring is its outline and later rings
   are voids; other rows take an empty ring range. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 SlopIfcEditU8Span profile_kinds;
 SlopIfcEditVec4Span profile_parameters;
 SlopIfcEditFrames placements;
 SlopIfcEditU8Span sweep_kinds;
 SlopIfcEditVec3Span directions, axis_origins;
 SlopIfcEditF64Span depths_or_angles;
 SlopIfcEditVec2Span ring_points;
 SlopIfcEditU64Span ring_offsets, profile_ring_offsets;
} SlopIfcEditSweptSolidColumns;
/* Both product descriptors support PRODUCT_SHAPES in IFC4 and IFC4X3.
   In this mode items holds one live IfcProductDefinitionShape ID per row
   (repetitions allowed). Leave item_offsets empty and omit additional shape
   representations. body_context may be zero. Placements remain per product. */
#define SLOPIFC_EDIT_PRODUCT_SHAPES (1u << 7)
/* kinds: 0 wall, 1 beam, 2 column, 3 slab, 4 proxy, 5 furniture, 6 door,
   7 window, 8 space, 9 member, 10 plate, 11 footing, 12 railing, 13 stair,
   14 stair flight, 15 covering, 16 wall standard case, 17 pipe segment,
   18 duct segment, 19 cable carrier segment, 20 cable segment, 21 element
   assembly, 22 roof, 23 ramp, 24 curtain wall, 25 building element part.
   Spaces are aggregated by their storey. Element parents aggregate parts.
   Kinds absent in the selected schema are refused. With
   CREATE_RANDOM_BYTES, supply 16 bytes per product then 16 per distinct
   (container, relationship kind) pair in first appearance order. Otherwise
   the library draws OS entropy. IFC2X3 requires owner_history. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 uint64_t body_context, owner_history;
 SlopIfcEditU8Span kinds;
 SlopIfcEditFrames placements;
 SlopIfcEditU64Span containers, items, item_offsets;
 SlopIfcEditU8Span names;
 SlopIfcEditU64Span name_offsets;
 SlopIfcEditU8Span name_present, random_bytes;
} SlopIfcEditProductColumns;
/* base.descriptor_size covers both fields. attributes is one v1 edit value
   list of rows [type name, Tag, ObjectType, PredefinedType (enum), LongName,
   OverallHeight (real64), OverallWidth (real64), additional shape representations
   (list of refs)]. Omit individual values with $. A type name overrides the
   kind. Pass kind 8 for IfcSpace and 0 for other named products. */
typedef struct {
 SlopIfcEditProductColumns base;
 SlopIfcEditU8Span attributes;
} SlopIfcEditProductColumnsV2;
typedef struct { SlopIfcEditBytes name; double elevation; } SlopIfcEditStoreyRow;
/* Elevations are building-local Z in project units. With CREATE_RANDOM_BYTES,
   supply 16 bytes per storey followed by 16 for its building's relationship.
   The mutation result's row IDs follow input order. IFC2X3 requires owner_history. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 uint64_t building, owner_history;
 const SlopIfcEditStoreyRow *rows;
 uint64_t row_count;
 SlopIfcEditBytes random_bytes;
} SlopIfcEditStoreyRequest;
/* One representation map of items, then one mapped item per transform. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved, body_context;
 SlopIfcEditU64Span items;
 SlopIfcEditFrames transforms;
 SlopIfcEditF64Span scales;
 SlopIfcEditU8Span mirrored;
} SlopIfcEditMappedItemColumns;

/* v1 analytic Breps. Offsets have one sentinel and count rows. Position rows
   are XYZ triples and edge vertex rows are start/end pairs. All indices are
   item-local. Geometry reals are in project units. See analytic-breps.md. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t table_version, encoding, flags, real_width; /* 1, 0/1/2, 0, 8 */
 SlopIfcEditU8Span item_kinds, item_encodings;
 SlopIfcEditU64Span surface_offsets, curve_offsets, vertex_offsets, edge_offsets, shell_offsets;
 SlopIfcEditU8Span surface_kinds;
 SlopIfcEditU64Span surface_real_offsets;
 SlopIfcEditF64Span surface_reals;
 SlopIfcEditU64Span surface_int_offsets;
 SlopIfcEditU32Span surface_ints;
 SlopIfcEditU8Span curve_kinds;
 SlopIfcEditU64Span curve_real_offsets;
 SlopIfcEditF64Span curve_reals;
 SlopIfcEditU64Span curve_int_offsets;
 SlopIfcEditU32Span curve_ints;
 SlopIfcEditVec3Span vertex_positions;
 SlopIfcEditEdgeVertexSpan edge_vertices;
 SlopIfcEditU32Span edge_curves;
 SlopIfcEditU8Span edge_same_sense, shell_closed;
 SlopIfcEditU64Span shell_face_offsets;
 SlopIfcEditU32Span face_surfaces;
 SlopIfcEditU8Span face_same_sense;
 SlopIfcEditU64Span face_loop_offsets;
 SlopIfcEditU8Span loop_orientations, loop_outer;
 SlopIfcEditU64Span loop_edge_offsets;
 SlopIfcEditU32Span loop_vertices, use_edges;
 SlopIfcEditU8Span use_orientations;
} SlopIfcEditBrepColumns;
enum { SLOPIFC_EDIT_FEATURE_ANALYTIC_BREPS = 1u << 30 };
SlopIfcEditStatus slopifc_native_edit_triangle_meshes(SlopIfcEditModel *, const SlopIfcEditMeshColumns *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_swept_solids(SlopIfcEditModel *, const SlopIfcEditSweptSolidColumns *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_products_v2(SlopIfcEditModel *, const SlopIfcEditProductColumnsV2 *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_products(SlopIfcEditModel *, const SlopIfcEditProductColumns *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_storeys(SlopIfcEditModel *, const SlopIfcEditStoreyRequest *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
/* Borrowed prepared asset columns in Z-up metres. Positions count scalars
   (3 per vertex), indices count part-local indices (3 per triangle), offsets
   count u32 entries in (first vertex, first triangle) pairs. Group and name
   offsets each include a sentinel. Node transforms and scales count XYZ rows.
   Material indices are -1 for unstyled leaves. Material flag 1 means BOTH.

   Mode 0 places occurrences. Its edit-value-v1 wire is a list of tuples
   [storey ref, frame, class, name, description?, objectType?, tag?, owner?,
    entropy binary, propertySets]. Each set is [name, [[name, typed value], ...]].
   Supply 32 random bytes per occurrence plus 32 per property set.
   Mode 1 replaces a body. Its wire is [product ref, local frame?, owner?].
   A frame is [position, axis?, refDirection?] in project units. All vector
   components use real64. Optional fields use omitted values.
   The mutation's row IDs contain products followed by one map ID per group
   (zero when direct). Cancellation and expected revision use edit options. */
enum {
 SLOPIFC_BYOG_FLOAT32_POSITIONS = 4,
 SLOPIFC_BYOG_PRESERVE_NON_BODY = 8,
 SLOPIFC_BYOG_ALLOW_VOIDED_PRODUCT = 16
};
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t mode, flags, products_count, maps_count;
 struct { const void *ptr; uint64_t count; } positions;
 SlopIfcEditU32Span indices, offsets;
 SlopIfcEditU8Span closed;
 struct { const int32_t *ptr; uint64_t count; } materials;
 struct { const double (*ptr)[4]; uint64_t count; } rgba;
 SlopIfcEditU8Span material_flags, names;
 SlopIfcEditU64Span name_offsets;
 SlopIfcEditU32Span parts;
 SlopIfcEditU64Span groups;
 SlopIfcEditU32Span nodes;
 SlopIfcEditVec3Span positions_xyz, axes, refs, scales;
 SlopIfcEditU8Span mirrored, wire;
} SlopIfcEditByogRequest;
SlopIfcEditStatus slopifc_native_edit_byog(SlopIfcEditModel *, const SlopIfcEditByogRequest *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_mapped_items(SlopIfcEditModel *, const SlopIfcEditMappedItemColumns *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_analytic_breps(SlopIfcEditModel *, const SlopIfcEditBrepColumns *, const SlopIfcEditOptions *, SlopIfcEditResult **, SlopIfcEditError **);


/* Pinned views (SLOPIFC_EDIT_FEATURE_PINNED_VIEWS). A view is an internal
   revision pin: it reads its exact committed revision while the model
   commits, undoes, redoes or clears history. Reads take no model lock and
   are safe from any thread while the view is held. Close revokes reads
   (CLOSED_MODEL); release always works. M7 C3 extends the selector.
   Wire layouts of requests, cursors and pages: src/slopifc/edit/read_view.zig.

   Cursor contract. A cursor is a value bound to the pin stamp (owner
   generation, revision, storage generation) and to the request's kind,
   filters and target, not to a handle:
   - continuation: any view at the same stamp (e.g. a RETAINED one) continues
     it; page_bytes, max_items, scan_budget and the incoming mode may change
     between pages, and each holder is still returned exactly once;
   - replay: reading the same cursor again returns the same items in the
     same order; page boundaries and budget stops may differ when the
     incoming route changes between the reads (index <-> scan: an AUTO page
     the index served, replayed after a commit, scans), and the
     continuation from every returned cursor stays exact;
   - another model: WRONG_OWNER;
   - another revision of the same model, another kind, filter or target, or
     a position the pinned revision cannot produce: INVALID_CURSOR;
   - a released view handle must not be used (as with every released handle);
     its cursors continue on any other view at the same stamp.
   MODE_INDEX refuses with INVALID_STATE, last error "IndexUnavailable", when
   the reference index cannot answer for the pinned stamp. Request and
   descriptors use exact sizes. COMPARE_V1 accepts both selector sizes
   below, with NAMED requiring the extended size.
   Page bytes 56-63 (the next cursor's owner identity) differ between
   sessions by design; page-byte parity across sessions excludes them. */
enum { SLOPIFC_EDIT_VIEW_CURRENT = 0, SLOPIFC_EDIT_VIEW_RETAINED = 1 };
/* LIVE_VALIDATION: the opened revision (the base as opened, before any
   commit; stamp revision 0, storage 0). No flags, stamp or view. */
enum { SLOPIFC_EDIT_VIEW_OPENED = 2 };
enum { SLOPIFC_EDIT_VIEW_SAVED = 3, SLOPIFC_EDIT_VIEW_REVISION = 4, SLOPIFC_EDIT_VIEW_NAMED = 5 };
enum { SLOPIFC_EDIT_VIEW_EXPECTED_STAMP = 1u << 0 };
enum { SLOPIFC_EDIT_VIEW_ROWS = 1, SLOPIFC_EDIT_VIEW_INCOMING = 2, SLOPIFC_EDIT_VIEW_OUTGOING = 3, SLOPIFC_EDIT_VIEW_HEADER = 4 };
enum { SLOPIFC_EDIT_VIEW_MODE_AUTO = 0, SLOPIFC_EDIT_VIEW_MODE_SCAN = 1, SLOPIFC_EDIT_VIEW_MODE_INDEX = 2 };
enum { SLOPIFC_EDIT_VIEW_INCLUDE_SUBTYPES = 1u << 0 };
enum { SLOPIFC_EDIT_VIEW_PAGE_DONE = 1u << 0, SLOPIFC_EDIT_VIEW_PAGE_BUDGET = 1u << 1, SLOPIFC_EDIT_VIEW_PAGE_INDEXED = 1u << 2 };
/* CURRENT with EXPECTED_STAMP refuses with ENDPOINT_EXPIRED unless the stamp
   is current. RETAINED reacquires `view`'s exact revision. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t kind, flags;
 uint64_t owner_generation, revision, storage_generation;
 SlopIfcEditView *view;
} SlopIfcEditViewSelector;
typedef struct { SlopIfcEditViewSelector base; SlopIfcEditBytes point; } SlopIfcEditViewSelectorV2;
typedef struct { uint64_t owner_generation, revision, storage_generation; } SlopIfcEditViewStamp;
/* UINT32_MAX type_id/attribute means any. Zero max_items/scan_budget is unbounded.
   page_bytes is 264..1048576. */
typedef struct {
 uint32_t abi_version, descriptor_size, kind, flags, page_bytes, max_items, type_id, attribute;
 uint64_t target, scan_budget;
 uint32_t mode, reserved;
} SlopIfcEditViewRequest;
/* Opaque resume state; copy the `next` cursor out of each page header. The
   library also accepts an unaligned pointer to the 128 bytes. */
typedef struct { uint64_t words[16]; } SlopIfcEditViewCursor;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t owner_generation, revision, storage_generation, live_count, slot_bound, base_rows, header_bytes;
 uint32_t utf8_bom, schema_len;
 uint8_t schema[32];
} SlopIfcEditViewInfo;
typedef struct {
 uint32_t abi_version, descriptor_size, live_snapshots, max_snapshots;
 uint64_t metadata_bytes, built, shared, refused_capacity, refused_bytes, retained_body_bytes;
} SlopIfcEditViewStats;
/* Pass &stats.base with sizeof(stats) as capacity for this extended view.
   Check the returned descriptor_size before reading the extended fields. */
typedef struct {
 SlopIfcEditViewStats base;
 uint32_t comparison_close_waiters, reserved;
} SlopIfcEditViewStatsV2;
SlopIfcEditStatus slopifc_native_edit_view_acquire(SlopIfcEditModel *, const SlopIfcEditViewSelector *, SlopIfcEditView **, SlopIfcEditError **);
/* Same-model pairs pin under one lock; a cross-model pair unwinds the first
   pin when the second is refused. */
SlopIfcEditStatus slopifc_native_edit_view_acquire_pair(SlopIfcEditModel *, const SlopIfcEditViewSelector *, SlopIfcEditModel *, const SlopIfcEditViewSelector *, SlopIfcEditView **, SlopIfcEditView **, SlopIfcEditError **);
void slopifc_native_edit_view_release(SlopIfcEditView *);
SlopIfcEditStatus slopifc_native_edit_view_info(const SlopIfcEditView *, SlopIfcEditViewInfo *, uint32_t capacity, SlopIfcEditError **);
/* One page as a VIEW_PAGE result; its bytes are owned and outlive close. A
   null cursor starts the sequence. A failed read leaves the cursor usable. */
SlopIfcEditStatus slopifc_native_edit_view_read(const SlopIfcEditView *, const SlopIfcEditViewRequest *, const SlopIfcEditViewCursor *, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_view_stats(SlopIfcEditModel *, SlopIfcEditViewStats *, uint32_t capacity, SlopIfcEditError **);

/* COMPARE_V1 extends view acquisition. SAVED and NAMED accept
   EXPECTED_STAMP. REVISION requires all three stamp fields and flags zero.
   Pass &selector.base for V2 and set descriptor_size to sizeof(selector).
   OPENED is the original alias. CURRENT stays the default. */
/* Retain the current committed revision, optionally by a unique name
   (1-128 UTF-8 bytes). An unnamed point lasts until release or clear.
   Named points survive clear. For release supply exactly one stamp or name.
   The list is owned UTF-8 JSON in a READ result. */
SlopIfcEditStatus slopifc_native_edit_point_retain(SlopIfcEditModel *, const uint8_t *name, uint64_t name_len, const SlopIfcEditOptions *, SlopIfcEditViewStamp *, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_point_release(SlopIfcEditModel *, const SlopIfcEditViewStamp *, const uint8_t *name, uint64_t name_len, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_point_list(SlopIfcEditModel *, SlopIfcEditResult **, SlopIfcEditError **);

enum { SLOPIFC_EDIT_COMPARE_SEMANTIC = 0, SLOPIFC_EDIT_COMPARE_GUID_ONLY = 1 };
enum { SLOPIFC_EDIT_COMPARE_TOLERANCE = 1u << 0, SLOPIFC_EDIT_COMPARE_FAST_PATH_OFF = 1u << 1,
       SLOPIFC_EDIT_COMPARE_HEAD = 1u << 3,
       SLOPIFC_EDIT_COMPARE_GROUP_SAME_CHANGE = 1u << 4,
       SLOPIFC_COMPARE_FLAG_GROUP_SAME_CHANGE = 1u << 4 };
enum {
 SLOPIFC_EDIT_COMPARE_ATTRIBUTES, SLOPIFC_EDIT_COMPARE_RELATIONSHIPS, SLOPIFC_EDIT_COMPARE_PROPERTIES,
 SLOPIFC_EDIT_COMPARE_REPRESENTATION, SLOPIFC_EDIT_COMPARE_PLACEMENT, SLOPIFC_EDIT_COMPARE_PROVENANCE
};
/* The first 112 bytes match the shared v1 request prefix. categories is
   a bit mask (1u << category) or UINT32_MAX for the mode default. Zero
   work, roots and scratch_limit_bytes are unbounded. Other zero limits
   select the engine defaults. A null request selects semantic defaults. */
typedef struct {
 uint32_t contract_version, descriptor_size, mode, categories, flags, reserved;
 double tolerance_metres;
 uint64_t work, tolerance_visits, tolerance_payload_bytes, roots, walk_rows, cancel_at_work, scratch_limit_bytes;
 uint32_t memo_entries, issues, depth, page_rows, preview_bytes, walk_passes;
 SlopIfcEditBytes from_name, to_name;
} SlopIfcEditCompareRequest;
/* Optional synchronous admission callback. Pass &request.base and set
   descriptor_size to sizeof(request). On admission the comparison owns both
   pins and no longer accesses the input view handles. The callback may release
   caller-owned views with the usual synchronization for other calls. It must
   return promptly. An admission callback must not close any edit model, and
   must not wait, directly or indirectly (for example by joining another thread),
   for any edit-model close. A close waiting for this comparison proceeds
   after the callback returns. Native close refuses on the callback thread. */
typedef struct {
 SlopIfcEditCompareRequest base;
 void (*admitted)(void *context);
 void *context;
} SlopIfcEditCompareRequestV2;
/* The owned kind-11 result is the job and holds pins on both endpoints.
   The token applies only to this call. Closing either owner aborts a running
   compare with CLOSED_MODEL and waits for its pins on both owners to be
   released. Compare observes close at the next checkpoint. It checks at
   record, value, row and page-entry boundaries and in bounded batches of
   simple iterations. The wait is bounded by work on the largest single
   record, aggregate, row or page entry and does not grow with model size.
   Byte loops that already poll use 64 KiB checkpoints as an implementation
   detail. Shared STEP parsing processes a token or value atomically.
   Bulk zeroing and freeing of compare-owned buffers and scanning empty
   words or slots of compare-owned bitsets and hash tables are not counted.
   Raising the depth limit raises the bound for cycle detection along the
   active record path proportionally.
   Pins are released before failed comparison teardown. A revoked report's
   owned memory is reclaimed on result release.
   Page and value calls after close also return CLOSED_MODEL.
   Summary, page and value bytes already returned are valid until result_release.
   Synchronize final release of each handle with its in-flight calls. */
SlopIfcEditStatus slopifc_native_edit_compare_views(const SlopIfcEditView *, const SlopIfcEditView *, const SlopIfcEditCompareRequest *, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
enum { SLOPIFC_EDIT_COMPARE_FAST_PATH_RAN = 1u << 0, SLOPIFC_EDIT_COMPARE_FAST_PATH_ELIGIBLE = 1u << 1 };
/* A head serves the unfiltered first page of each kind, with null total and
   next. In a head view, the entries and products counts are UINT64_MAX. */
enum { SLOPIFC_EDIT_COMPARE_COMPLETE, SLOPIFC_EDIT_COMPARE_PARTIAL, SLOPIFC_EDIT_COMPARE_SCHEMA_MISMATCH,
       SLOPIFC_EDIT_COMPARE_STATUS_HEAD };
enum {
 SLOPIFC_EDIT_COMPARE_FALLBACK_NONE, SLOPIFC_EDIT_COMPARE_FALLBACK_GLOBAL_CONTEXT,
 SLOPIFC_EDIT_COMPARE_FALLBACK_WALK_OVERFLOW, SLOPIFC_EDIT_COMPARE_FALLBACK_DEPTH_LIMIT,
 SLOPIFC_EDIT_COMPARE_FALLBACK_DISABLED, SLOPIFC_EDIT_COMPARE_FALLBACK_UNKNOWN
};
typedef struct {
 uint32_t abi_version, descriptor_size, contract_version, evidence_version;
 uint32_t status, flags, fast_path_fallback, page_rows;
 uint64_t hashed_base_rows, hashed_edited_rows, entries, products, scratch_peak_bytes, result_bytes;
 SlopIfcEditViewStamp from, to;
 SlopIfcEditBytes summary, content_summary;
} SlopIfcEditCompareView;
SlopIfcEditStatus slopifc_native_edit_result_compare_view(const SlopIfcEditResult *, SlopIfcEditCompareView *, uint32_t capacity);

enum { SLOPIFC_EDIT_COMPARE_ENTRIES = 1, SLOPIFC_EDIT_COMPARE_PRODUCTS = 2,
       SLOPIFC_EDIT_COMPARE_GROUPS = 3, SLOPIFC_COMPARE_PAGE_GROUPS = 3 };
enum { SLOPIFC_EDIT_COMPARE_FROM = 0, SLOPIFC_EDIT_COMPARE_TO = 1 };
enum {
 SLOPIFC_EDIT_COMPARE_ENTITY_SECTION, SLOPIFC_EDIT_COMPARE_RELATIONSHIP_SECTION,
 SLOPIFC_EDIT_COMPARE_PROPERTY_SECTION, SLOPIFC_EDIT_COMPARE_REPRESENTATION_SECTION,
 SLOPIFC_EDIT_COMPARE_PLACEMENT_SECTION, SLOPIFC_EDIT_COMPARE_PROVENANCE_SECTION,
 SLOPIFC_EDIT_COMPARE_UNRESOLVED_SECTION
};
enum {
 SLOPIFC_EDIT_COMPARE_ADDED, SLOPIFC_EDIT_COMPARE_REMOVED, SLOPIFC_EDIT_COMPARE_TYPE_CHANGED,
 SLOPIFC_EDIT_COMPARE_ATTRIBUTE_CHANGED, SLOPIFC_EDIT_COMPARE_IDENTITY_CHANGED,
 SLOPIFC_EDIT_COMPARE_MEMBERSHIP_CHANGED, SLOPIFC_EDIT_COMPARE_PROPERTY_CHANGED,
 SLOPIFC_EDIT_COMPARE_PROPERTY_ADDED, SLOPIFC_EDIT_COMPARE_PROPERTY_REMOVED,
 SLOPIFC_EDIT_COMPARE_SOURCE_CHANGED, SLOPIFC_EDIT_COMPARE_REPRESENTATION_CHANGED,
 SLOPIFC_EDIT_COMPARE_PLACEMENT_CHANGED, SLOPIFC_EDIT_COMPARE_HEADER_CHANGED,
 SLOPIFC_EDIT_COMPARE_OWNER_HISTORY_CHANGED, SLOPIFC_EDIT_COMPARE_DUPLICATE_GUID,
 SLOPIFC_EDIT_COMPARE_INVALID_GUID, SLOPIFC_EDIT_COMPARE_UNMATCHED_KEY,
 SLOPIFC_EDIT_COMPARE_UNIT_MISMATCH, SLOPIFC_EDIT_COMPARE_TOLERANCE_UNRESOLVED,
 SLOPIFC_EDIT_COMPARE_TOPOLOGY_UNRESOLVED, SLOPIFC_EDIT_COMPARE_CYCLE_UNRESOLVED,
 SLOPIFC_EDIT_COMPARE_AMBIGUOUS, SLOPIFC_EDIT_COMPARE_OVER_BUDGET, SLOPIFC_EDIT_COMPARE_UNSUPPORTED
};
enum {
 SLOPIFC_EDIT_COMPARE_PRODUCT_ADDED, SLOPIFC_EDIT_COMPARE_PRODUCT_REMOVED,
 SLOPIFC_EDIT_COMPARE_PRODUCT_CHANGED, SLOPIFC_EDIT_COMPARE_PRODUCT_UNRESOLVED
};
typedef struct { uint8_t bytes[64]; } SlopIfcEditCompareCursor;
/* Set unused signed filters to -1. Rows zero uses the job size (max 500).
   Null cursor starts. The last page has final=1 and an all-zero out_next.
   Pages (UTF-8 JSON) and values (verbatim STEP up to 64 KiB) are READ results. */
typedef struct {
 uint32_t version, descriptor_size, kind, rows;
 int32_t section, entry_kind;
 int64_t product;
 int32_t side, status, category;
 uint32_t reserved;
 uint64_t id;
} SlopIfcEditComparePageRequest;
SlopIfcEditStatus slopifc_native_edit_compare_page(const SlopIfcEditResult *, const SlopIfcEditComparePageRequest *, const SlopIfcEditCompareCursor *, SlopIfcEditCompareCursor *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_compare_value(const SlopIfcEditResult *, uint32_t side, uint64_t id, uint32_t attribute, uint64_t offset, uint32_t length, SlopIfcEditResult **, SlopIfcEditError **);

/* Live validation (SLOPIFC_EDIT_FEATURE_LIVE_VALIDATION). Validates a pinned
   committed revision without saving or reopening: the same ifc-instance-v1
   rules, diagnostics, work stops and verdict as validating the saved and
   reopened bytes. Results are kind VALIDATION: UTF-8 JSON in `bytes`, owned,
   outliving close; `state` carries the candidate's stamp. JSON formats:
   docs/spec-wasm-package-abi.md (report format 1 for budget version 1,
   format 2 for version 2, and the preflight result).

   Work accounting (budget_version). 1: one unit per row in the ID pass and
   one per row in the rule pass (the legacy report). 2: also one per header
   field before the ID pass, and one per value token and per rule member
   visit in the rule pass. A run stops before the next unit once the budget
   is spent. MEMORY_LIMIT bounds the run's working memory (row scratch, the
   UNIQUE index, messages while they are keyed and preflight keys) and stops
   it as run control (stop reason memory_limit_exceeded); neither stop is an
   error. Copied diagnostics are not working memory: max_diagnostics bounds
   them, so the cap never changes counts, coverage, the stop or a delta.

   Preflight compares the candidate with a baseline: the complete multiset of
   error-severity findings keyed by code, severity, entity, attribute, rule
   and message (no offsets), independent of max_diagnostics, which only caps
   copied diagnostics and preview rows. Status new_errors / no_new_errors, or
   unknown when a stop, key_limit, a candidate coverage gap the baseline lacks
   or a different schema/profile/budget version leaves it incomplete; its
   counts are then what it proves. A cancellation token already set refuses
   with CANCELLED; one set during the run stops it (stop reason cancelled).
   Close revokes in-flight runs (CLOSED_MODEL). Working memory comes from the
   C heap, not the edit budget. descriptor_size must be exactly sizeof. */
enum { SLOPIFC_EDIT_VALIDATE_WORK_BUDGET = 1u << 0, SLOPIFC_EDIT_VALIDATE_MEMORY_LIMIT = 1u << 1, SLOPIFC_EDIT_VALIDATE_EXPECTED_STAMP = 1u << 2 };
enum { SLOPIFC_EDIT_VALIDATE_PROFILE_IFC_INSTANCE_V1 = 1 };
/* key_limit 0 is the default (262144 keys per side). EXPECTED_STAMP applies
   to the current revision only (a null view or candidate). */
typedef struct {
 uint32_t abi_version, descriptor_size, profile, budget_version, flags, key_limit;
 uint64_t max_diagnostics, work_budget, memory_limit;
 uint64_t owner_generation, revision, storage_generation;
} SlopIfcEditValidateRequest;
/* A null view validates the model's current revision; a view its own
   revision (a non-null model must then be the view's). */
/* Evaluate IDS1 against the committed model. The result owns UTF-8 report bytes. */
SlopIfcEditStatus slopifc_native_ids_evaluate(SlopIfcEditModel *, const uint8_t *program, uint32_t length, uint32_t max_failures, uint64_t work_budget, uint32_t memory_limit, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_validate(SlopIfcEditModel *, const SlopIfcEditView *view, const SlopIfcEditValidateRequest *, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);
/* `{"format_version":1,"report":...,"delta":...}`. A null baseline is the
   model's opened revision; a null candidate its current one. Both views must
   belong to one model (the model, when given), or WRONG_OWNER. */
SlopIfcEditStatus slopifc_native_edit_validate_preflight(SlopIfcEditModel *, const SlopIfcEditView *baseline, const SlopIfcEditView *candidate, const SlopIfcEditValidateRequest *, SlopIfcEditCancellation *, SlopIfcEditResult **, SlopIfcEditError **);

typedef struct SlopIfcEditTransformPlan SlopIfcEditTransformPlan;
enum { SLOPIFC_EDIT_TRANSFORM_EXTRACT = 1, SLOPIFC_EDIT_TRANSFORM_STRIP = 2, SLOPIFC_EDIT_TRANSFORM_MERGE = 3 };
enum { SLOPIFC_EDIT_TRANSFORM_STRIP_GEOMETRY = 1, SLOPIFC_EDIT_TRANSFORM_STRIP_PROPERTIES = 2 };
enum { SLOPIFC_EDIT_TRANSFORM_REGENERATE_DONOR_CONFLICTS = 1, SLOPIFC_EDIT_TRANSFORM_HAS_ENTROPY = 2 };
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t operation, flags;
 const uint64_t *products;
 uint64_t product_count;
 const uint64_t *spatial_branches;
 uint64_t spatial_branch_count;
 uint8_t entropy[16];
} SlopIfcEditTransformRequest;
typedef struct {
 uint64_t owner, revision, storage;
} SlopIfcEditTransformStamp;
typedef struct {
 uint32_t abi_version, descriptor_size, incomplete, operation;
 SlopIfcEditTransformStamp input, donor;
 uint64_t emitted_bytes;
 uint8_t blake2s_256[32];
} SlopIfcEditTransformReceipt;
/* Return zero to acknowledge all bytes. Copy any bytes you need after the
   callback. The callback runs synchronously without an owner lock or borrow. */
typedef uint32_t (*SlopIfcEditTransformSink)(void *context, const uint8_t *bytes, uint64_t len);
/* A null selector means Current. Pass a distinct donor only for merge.
   A refused graph returns an owned plan with a conflict and no output.
   Release plans and use selectors matching the original endpoint modes. */
SlopIfcEditStatus slopifc_native_edit_transform_plan(SlopIfcEditModel *, const SlopIfcEditViewSelector *, SlopIfcEditModel *donor, const SlopIfcEditViewSelector *donor_selector, const SlopIfcEditTransformRequest *, SlopIfcEditCancellation *, SlopIfcEditTransformPlan **, SlopIfcEditError **);
/* An owned READ result containing JSON. Offset and limit page the mapping,
   GUID-change or expansion arrays, up to 256 entries per array. */
SlopIfcEditStatus slopifc_native_edit_transform_report(const SlopIfcEditTransformPlan *, uint32_t offset, uint32_t limit, SlopIfcEditResult **, SlopIfcEditError **);
/* Acquires both endpoints before delivery. Chunk size is 1 through 1 MiB.
   Keep the plan alive until this call returns. On failure, incomplete
   indicates that the sink may hold a prefix. */
SlopIfcEditStatus slopifc_native_edit_transform_write(const SlopIfcEditTransformPlan *, SlopIfcEditModel *, const SlopIfcEditViewSelector *, SlopIfcEditModel *donor, const SlopIfcEditViewSelector *donor_selector, SlopIfcEditCancellation *, uint32_t chunk_size, SlopIfcEditTransformSink, void *context, SlopIfcEditTransformReceipt *, uint32_t capacity, SlopIfcEditError **);
void slopifc_native_edit_transform_release(SlopIfcEditTransformPlan *);
/* Frozen bases, overlays and edit lists (Grasshopper E2, native-only;
   docs/plans/grasshopper-edit.md sections 3.3, 3.4 and 6.2).
   freeze_base freezes an unedited revision-zero model and returns another
   strong reference to it (release both). Every mutator on a frozen model,
   including mark_saved and an acknowledged path publication, returns
   FROZEN; reads and pull saves work. open_overlay opens a new model over a
   frozen base's source, record columns and shared base reference-index segment,
   with its own overlay arena, allocator and per-overlay index delta, at
   revision zero; it holds a base reference, so the base may be released first.
   Options take memory_cap_bytes and the cancellation token. */
enum { SLOPIFC_EDIT_FEATURE_OVERLAY_BASE = 1u << 22, SLOPIFC_EDIT_FEATURE_EDIT_LIST_V1 = 1u << 23 };
SlopIfcEditStatus slopifc_native_edit_freeze_base(SlopIfcEditModel *, SlopIfcEditModel **base, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_open_overlay(SlopIfcEditModel *base, const SlopIfcEditOptions *, SlopIfcEditModel **out, SlopIfcEditError **);
/* apply_edit_list applies `layers` (each one canonical-or-not edit list v1
   UTF-8 JSON document, most upstream first) to `model`, an unedited
   revision-zero model such as a fresh overlay. The layers compose
   sequentially: each is decided and lowered against the state the earlier
   layers staged, so the result equals exporting each layer's output,
   reopening it and applying the next layer with the same seed (section
   3.3). All layers stage in one transaction, which publishes once and
   freezes the model. The result (SLOPIFC_EDIT_RESULT_EDIT_LIST) has the
   state, the change summary and the edit-list view. A malformed list
   returns INVALID_ARGUMENT, with request_index naming the layer and
   product_index the entry. In fail mode (default) the first layer with a
   refused edit stops the run: nothing is published, the model stays
   unfrozen at revision 0, and EDIT_LIST_REFUSED returns the result with the
   report of the layers decided so far. SKIP_REFUSED drops each layer's
   refused edits; each layer's output equals that layer with them deleted.
   SEED supplies the 16-byte GlobalId seed (zero otherwise). */
enum { SLOPIFC_EDIT_LIST_SKIP_REFUSED = 1u << 0, SLOPIFC_EDIT_LIST_SEED = 1u << 1 };
enum {
 SLOPIFC_EDIT_LIST_APPLIED = 1, SLOPIFC_EDIT_LIST_UNCHANGED = 2, SLOPIFC_EDIT_LIST_OVERRIDDEN = 3,
 SLOPIFC_EDIT_LIST_DUPLICATE = 4, SLOPIFC_EDIT_LIST_SKIPPED = 5, SLOPIFC_EDIT_LIST_REFUSED = 6
};
enum {
 SLOPIFC_EDIT_LIST_UNRESOLVED_TARGET = 1, SLOPIFC_EDIT_LIST_AMBIGUOUS_TARGET = 2,
 SLOPIFC_EDIT_LIST_TARGET_DELETED_UPSTREAM = 3, SLOPIFC_EDIT_LIST_CONFLICT = 4,
 SLOPIFC_EDIT_LIST_NOT_EDITABLE = 5, SLOPIFC_EDIT_LIST_VALUE_KIND = 6,
 SLOPIFC_EDIT_LIST_QUANTITY_UNSUPPORTED = 7, SLOPIFC_EDIT_LIST_OWNER_HISTORY_REQUIRED = 8,
 SLOPIFC_EDIT_LIST_NOT_SUPPORTED = 9
};
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t flags, reserved_flags;
 uint8_t seed[16];
 SlopIfcEditCancellation *cancellation;
} SlopIfcEditListOptions;
/* One input edit, in layer then input order. related: the input index a
   DUPLICATE collapsed into, or the first index a CONFLICT names; else
   UINT64_MAX. overrides_upstream is always 0: layers compose sequentially.
   TARGET_DELETED_UPSTREAM and NOT_SUPPORTED are reserved and never reported
   (E9 lowers Remove Property Set and Delete Element); a delete the product
   helper refuses is NOT_EDITABLE, its report detail naming the records that
   still reference it. */
typedef struct {
 uint32_t layer, index, outcome, reason;
 uint64_t entity, related;
 uint32_t overrides_upstream, reserved;
} SlopIfcEditListOutcome;
/* Spans are owned by the result. affected_products: every product whose
   effective data changed (own records, users of a touched or split set,
   occurrences of a touched type, products under a renamed spatial element,
   the holder of a removed set, and a deleted product with what its
   containment and aggregation held), sorted. A deleted product is listed
   although the output no longer holds it. report: canonical JSON with one line per input edit. */
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t reserved;
 uint32_t emitted, reserved_emitted;
 uint64_t revision, applied, unchanged, overridden, duplicate, skipped, refused;
 const SlopIfcEditListOutcome *outcomes;
 uint64_t outcome_count;
 const uint64_t *affected_products;
 uint64_t affected_count;
 SlopIfcEditBytes report;
} SlopIfcEditListView;
SlopIfcEditStatus slopifc_native_edit_apply_edit_list(SlopIfcEditModel *, const SlopIfcEditBytes *layers, uint64_t layer_count, const SlopIfcEditListOptions *, SlopIfcEditResult **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_result_edit_list_view(const SlopIfcEditResult *, SlopIfcEditListView *out, uint32_t capacity);
/* The canonical bytes of one edit list v1 document (a read result's bytes):
   sorted keys, no insignificant whitespace, entries sorted by their bytes. */
SlopIfcEditStatus slopifc_native_edit_canonical_edit_list(const uint8_t *data, uint64_t len, SlopIfcEditResult **out, SlopIfcEditError **);
uint32_t slopifc_native_abi_version(void);
const char *slopifc_native_version(void);
const char *slopifc_native_last_error(void);
/* Opening indexes the records: it checks the exchange structure, record
   boundaries, duplicate IDs and the payload of strings and binaries. Numbers,
   enumerations and nesting are checked by the call that reads them, which then
   returns PARSE_ERROR and names the record in slopifc_native_last_error.
   slopifc_native_validate reports such a value as a parse failure. Best-effort
   geometry leaves out the products that need such a record and names it in the
   report. Strict or unreported geometry, analytic and clash calls fail with it.
   An open file may be read from many threads at once. */
uint32_t slopifc_native_open_path(const uint8_t *path, uint64_t len, SlopIfcFile **out);
uint32_t slopifc_native_open_bytes(const uint8_t *data, uint64_t len, SlopIfcFile **out);
/* Null close is a no-op. Every non-null handle must be closed exactly once. */
void slopifc_native_close(SlopIfcFile *file);
uint32_t slopifc_native_schema(SlopIfcFile *file, SlopIfcText *out);
uint32_t slopifc_native_count(SlopIfcFile *file, uint64_t *out);
/* Exact concrete-type counts from the index, in order of first use in the file.
   Names are borrowed until file close. Null output with zero capacity probes
   required count; short buffers return BUFFER_TOO_SMALL without writing. */
uint32_t slopifc_native_type_counts(SlopIfcFile *file, SlopIfcTypeCount *out, uint64_t capacity, uint64_t *required);
/* A GlobalId that cannot be read is null. On failure the output is cleared. */
uint32_t slopifc_native_entity_at(SlopIfcFile *file, uint64_t index, SlopIfcEntity *out);
uint32_t slopifc_native_entity(SlopIfcFile *file, uint64_t id, SlopIfcEntity *out);
/* The first lookup in a file builds its GlobalId map: about 0.2 s for 180 MB.
   Every other call that reads one entity or value returns at once, but the
   first read far into a long list walks all of it: about 1 ms for 1 MB. */
uint32_t slopifc_native_by_guid(SlopIfcFile *file, const uint8_t *guid, uint64_t len, uint64_t *out);
/* Without schema tables only the concrete type name matches. */
uint32_t slopifc_native_is_a(SlopIfcFile *file, uint64_t id, const uint8_t *name, uint64_t len, uint32_t *out);
uint32_t slopifc_native_attribute_name(SlopIfcFile *file, uint64_t id, uint64_t index, SlopIfcText *out);
uint32_t slopifc_native_value(SlopIfcFile *file, uint64_t id, const uint64_t *path, uint64_t len, SlopIfcValue *out);
/* Count probe: null output with zero capacity returns OK and required count.
   Short buffers return BUFFER_TOO_SMALL and do not write partial results.
   subtypes must be zero or one. One returns PARSE_ERROR with a zero count when
   the declared schema has no generated tables; exact queries still work. */
uint32_t slopifc_native_query_type(SlopIfcFile *file, const uint8_t *name, uint64_t len, uint32_t subtypes, uint64_t *out, uint64_t capacity, uint64_t *required);
uint32_t slopifc_native_metadata(SlopIfcFile *file, const uint64_t *ids, uint64_t count, SlopIfcEntity *out, uint64_t capacity);
uint32_t slopifc_native_cancellation_create(SlopIfcCancellation **out);
void slopifc_native_cancellation_request(SlopIfcCancellation *token);
void slopifc_native_cancellation_close(SlopIfcCancellation *token);
/* Logical array payload and total retained requested allocation bytes, including
   unused chunk capacity and descriptor storage. Excludes allocator overhead. */
uint32_t slopifc_native_geometry_memory(const SlopIfcGeometry *geometry, uint64_t *data_bytes, uint64_t *allocated_bytes);
/* Preflight an unplaced faceted face through the native reader's f64
 * ring acceptance and triangulation. Positions are packed f64 xyz triples
 * in model units. Ring lengths are outer first, with bound orientation applied.
 * On success, survives is one when triangulation retains every written ring
 * edge, or zero otherwise. For one ring this checks its polygon boundary
 * alone, without the multi-bound area cutoff or any f32 display checks.
 * Both preflight functions reject NaN or infinity with
 * SLOPIFC_INVALID_ARGUMENT and clear the output. */
uint32_t slopifc_native_faceted_rings_survive(const double *positions, uint64_t point_count,
    const uint32_t *ring_lengths, uint64_t ring_count, uint32_t *survives);
/* Bit 0 reports f64 ring survival for the positions supplied. With check_display
 * set to 1, bit 1 reports ring or triangle collapse after rounding those same
 * positions to f32. The function applies no origin shift. For the reader's
 * item-relative rounding check, subtract the item's mapped f64 bounds midpoint
 * on each axis whose bounds are entirely >= 1024 or entirely <= -1024 model
 * units. Use zero on the other axes. Bit 1 does not compare paired weld keys. */
uint32_t slopifc_native_check_faceted_rings(const double *positions, uint64_t point_count,
    const uint32_t *ring_lengths, uint64_t ring_count, uint32_t check_display, uint32_t *flags);
/* Opt-in partial instance validation of an open file, not a strict
   STEP syntax/conformance check. OK means a report was produced, including
   invalid/indeterminate, or a parse or bind failure with null verdict. Work budget counts
   indexed/validated records; has_work_budget=0 is unlimited, 1 enables it.
   Cancellation returns a partial report. Token must live until the call returns.
   The report owns its UTF-8 JSON independently of the file. Getter text is
   borrowed from the report. Close the report exactly once (null is a no-op). */
uint32_t slopifc_native_validate(SlopIfcFile *file, uint32_t max_diagnostics, uint64_t work_budget, uint32_t has_work_budget, SlopIfcCancellation *token, SlopIfcValidation **out);
uint32_t slopifc_native_validation_json(const SlopIfcValidation *report, SlopIfcText *out);
void slopifc_native_validation_close(SlopIfcValidation *report);
/* Opt-in map metadata; never changes render coordinates. OK means a report was
   produced: inspect each operation's status before using its matrices.
   The report owns UTF-8 JSON independently of the file; getter text is borrowed
   until close. IDs are decimal strings, matrices f64 column-major, map output is
   in the target MapUnit. See docs/georeferencing.md for unit/WCS composition. */
uint32_t slopifc_native_georeferencing(SlopIfcFile *file, SlopIfcGeoreferencing **out);
uint32_t slopifc_native_georeferencing_json(const SlopIfcGeoreferencing *report, SlopIfcText *out);
void slopifc_native_georeferencing_close(SlopIfcGeoreferencing *report);
/* Owned exact analytic geometry. IDs mandatory; kind mask: axis=1, outline=2,
   prism=4, placement=8, box=16, grid_axis=32. All=63, none=0.
   Context borrows file and does not change after creation: queries on one
   context may overlap. A nullable token is polled between products. Result
   survives file/context closure. JSON getter span is borrowed until result
   close. See docs/analytic-geometry.md. */
typedef struct SlopIfcAnalyticContext SlopIfcAnalyticContext;
typedef struct SlopIfcAnalyticResult SlopIfcAnalyticResult;
uint32_t slopifc_analytic_context_create(const SlopIfcFile *file, SlopIfcAnalyticContext **out);
void slopifc_analytic_context_close(SlopIfcAnalyticContext *context);
uint32_t slopifc_analytic_query(SlopIfcAnalyticContext *context, const uint64_t *ids, uint64_t count, uint32_t kinds, SlopIfcCancellation *token, SlopIfcAnalyticResult **out);
uint32_t slopifc_analytic_json(const SlopIfcAnalyticResult *result, const uint8_t **out, uint64_t *len);
void slopifc_analytic_result_close(SlopIfcAnalyticResult *result);

/* Opt-in shared semantic API. A context borrows its immutable file until closed;
   it does not change after creation, so queries on one context may overlap.
   Creation builds the relation index and polls a nullable token meanwhile.
   IDs are mandatory: count=0 selects none, duplicates retain first order.
   include_type is 0 or 1. Output handles are null on error. A result owns UTF-8
   JSON independently of context/file; its getter pointer lasts until result close.
   JSON IDs and integer values are decimal strings. See docs/semantic-queries.md. */
typedef struct SlopIfcSemanticContext SlopIfcSemanticContext;
typedef struct SlopIfcSemanticResult SlopIfcSemanticResult;
uint32_t slopifc_semantic_context_create(const SlopIfcFile *file, SlopIfcCancellation *token, SlopIfcSemanticContext **out);
void slopifc_semantic_context_close(SlopIfcSemanticContext *context);
uint32_t slopifc_semantic_query(SlopIfcSemanticContext *context, const uint64_t *ids, uint64_t count, uint32_t include_type, SlopIfcSemanticResult **out);
uint32_t slopifc_semantic_json(const SlopIfcSemanticResult *result, const uint8_t **out, uint64_t *len);
/* Semantic binary format 1: the JSON v1 batch's data as little-endian flat
   records with one deduplicated byte-string table. A 48-byte header (magic
   "SLSB", version 1, then u32 counts of products, assignments, project units,
   nodes, values, attributes, children, strings, string bytes and a reserved
   zero) precedes products (32 B), assignments (32 B), project units (16 B),
   nodes (32 B), values (16 B), attributes (8 B), children (8 B), u32 string
   offsets (strings + 1) and the string bytes. Indices are u32; 0xFFFFFFFF is
   absent. src/slopifc/semantic/binary.zig is the normative layout. A nullable
   token is polled between products; cancelled returns SLOPIFC_CANCELLED. Get the bytes with slopifc_semantic_binary (the
   JSON getter refuses a binary result and the reverse) and release the result
   with slopifc_semantic_result_close. */
uint32_t slopifc_semantic_query_binary(SlopIfcSemanticContext *context, const uint64_t *ids, uint64_t count, uint32_t include_type, SlopIfcCancellation *token, SlopIfcSemanticResult **out);
uint32_t slopifc_semantic_binary(const SlopIfcSemanticResult *result, const uint8_t **out, uint64_t *len);
void slopifc_semantic_result_close(SlopIfcSemanticResult *result);

/* Property and column tables: flat, fixed-size rows read in place. Rows refer to
   each other by index; 0xFFFFFFFF is an absent index. A table owns all of its
   memory and does not change with the file or model, which may close first.
   Text is a range of `text` (UTF-8, not NUL-terminated); equal text has the equal
   range, so names compare as integers. An absent name is empty. */
typedef struct SlopIfcTableText { uint32_t offset, length; } SlopIfcTableText;
typedef enum SlopIfcTableValueKind {
  SLOPIFC_TABLE_OMITTED = 0, SLOPIFC_TABLE_DERIVED = 1, SLOPIFC_TABLE_INTEGER = 2,
  SLOPIFC_TABLE_REAL = 3, SLOPIFC_TABLE_STRING = 4,
  SLOPIFC_TABLE_STRING_BYTES = 5, /* not valid UTF-8 */
  SLOPIFC_TABLE_ENUMERATION = 6, SLOPIFC_TABLE_REFERENCE = 7,
  SLOPIFC_TABLE_BINARY = 8, SLOPIFC_TABLE_LIST = 9, SLOPIFC_TABLE_TYPED = 10,
  SLOPIFC_TABLE_MISSING = 11 /* no such attribute, or its value is unreadable */
} SlopIfcTableValueKind;
/* payload: int64 or double bits, a referenced Express ID, a binary's bit length,
   or for list and typed the first item (low 32 bits) and the item count (high 32
   bits) in `values`. text: a string, an enumeration without dots or a binary's
   bytes. measure: the symbol of the type written around the value, such as
   IFCLENGTHMEASURE. Only a wrapper that does not hold exactly one plain value
   stays a typed row. */
typedef struct SlopIfcTableValue {
  uint64_t payload; SlopIfcTableText text; uint32_t measure, kind;
} SlopIfcTableValue;
typedef struct SlopIfcTableData {
  const SlopIfcTableValue *values; uint64_t value_count;
  const SlopIfcTableText *symbols; uint64_t symbol_count; /* entity types and measures */
  const uint8_t *text; uint64_t text_length;
  uint64_t skipped; /* malformed, dangling or wrongly typed items left out */
} SlopIfcTableData;

/* Assignments of a product are contiguous: the sets of its type, then its own,
   each by relationship ID and then as listed. An occurrence wins over its type:
   where sets or properties share a name, take the last one, also when it has no
   value. Only an unset attribute (kind 9) does not replace one. type_id is the type object a set is inherited from, or 0. relationship_id
   connects the product to the set or the type; it is 0 when the selected entity
   is a type object that lists the set. */
typedef struct SlopIfcTableProduct { uint64_t id; uint32_t first_assignment, assignment_count; } SlopIfcTableProduct;
typedef struct SlopIfcTableAssignment { uint64_t relationship_id, type_id; uint32_t product, set; } SlopIfcTableAssignment;
/* kind: 0 properties, 1 quantities, 2 predefined (attributes as properties).
   members[first_member..] are property indices. Each set, property and unit is
   in the table once, however many products share it. */
typedef struct SlopIfcTableSet {
  uint64_t id; SlopIfcTableText name; uint32_t type, kind, first_member, member_count;
} SlopIfcTableSet;
/* kind, with its value rows in order:
   0 single: value                     1 enumerated: values, enumeration reference
   2 list: values                      3 bounded: upper, lower, set point, description
   4 table: defining values, defined values, expression, interpolation, description
   5 reference: entity, usage name, description
   6 complex: usage name, description; has members
   7 quantity: value                   9 attribute of a predefined set: value (id 0)
   8 complex quantity: discrimination, quality, usage, description; has members
   Members nest at most 32 levels and never form a cycle. unit is the authored
   unit (a table's defining unit), or absent where the project's units apply. */
typedef struct SlopIfcTableProperty {
  uint64_t id; SlopIfcTableText name;
  uint32_t type, kind, first_value, value_count, first_member, member_count, unit, defined_unit;
} SlopIfcTableProperty;
typedef struct SlopIfcTableUnit {
  uint64_t id; SlopIfcTableText unit_type, prefix, name; uint32_t type, reserved;
} SlopIfcTableUnit;
typedef struct SlopIfcPropertyTable {
  SlopIfcTableData data;
  const SlopIfcTableProduct *products; uint64_t product_count;
  const SlopIfcTableAssignment *assignments; uint64_t assignment_count;
  const SlopIfcTableSet *sets; uint64_t set_count;
  const uint32_t *members; uint64_t member_count;
  const SlopIfcTableProperty *properties; uint64_t property_count;
  const SlopIfcTableUnit *units; uint64_t unit_count;
} SlopIfcPropertyTable;

/* A name, or a position where name_length is 0. The name "type" is the entity
   type. Entity e of column c is data.values[c * entity_count + e]. */
typedef struct SlopIfcTableColumn { const char *name; uint32_t name_length, index; } SlopIfcTableColumn;
typedef struct SlopIfcColumnTable { SlopIfcTableData data; uint64_t entity_count, column_count; } SlopIfcColumnTable;

/* all = 1 selects every IfcProduct in file order and takes no IDs. Otherwise the
   selection keeps the order and repeats of ids, which may name type objects. An
   ID the file lacks returns SLOPIFC_NOT_FOUND, a name no type in the schema has
   SLOPIFC_INVALID_ARGUMENT. Calls may overlap on one file. A nullable token is
   polled while building; a failed or cancelled call sets *out to null. Close
   accepts null. */
uint32_t slopifc_property_table_create(const SlopIfcFile *file, const uint64_t *ids, uint64_t count, uint32_t all, uint32_t include_type, SlopIfcCancellation *token, SlopIfcPropertyTable **out);
void slopifc_property_table_close(SlopIfcPropertyTable *table);
uint32_t slopifc_column_table_create(const SlopIfcFile *file, const uint64_t *ids, uint64_t count, const SlopIfcTableColumn *columns, uint64_t column_count, SlopIfcCancellation *token, SlopIfcColumnTable **out);
void slopifc_column_table_close(SlopIfcColumnTable *table);
/* The same tables of an edited model's current revision, closed the same way. */
SlopIfcEditStatus slopifc_native_edit_property_table(SlopIfcEditModel *, const uint64_t *ids, uint64_t count, uint32_t all, uint32_t include_type, SlopIfcEditCancellation *, SlopIfcPropertyTable **, SlopIfcEditError **);
SlopIfcEditStatus slopifc_native_edit_column_table(SlopIfcEditModel *, const uint64_t *ids, uint64_t count, const SlopIfcTableColumn *columns, uint64_t column_count, SlopIfcEditCancellation *, SlopIfcColumnTable **, SlopIfcEditError **);

/* BVH clash detection between the instances of one prepared geometry (the
   engine the WASM clash scene runs). Hard clashes penetrate deeper than
   hard_tolerance_m; clearance clashes are closer than clearance_m. flags: 1 hard,
   2 clearance (at least one of them), 16 fail with LIMIT_EXCEEDED when
   max_findings is reached (else the report is partial), 32 check containment.
   exclusion_flags (needs file): 1 hosted (voids, fills), 2 path-connected,
   4 same assembly, 8 connected, 16 non-physical (spaces, openings, spatial
   structure). An element never clashes with itself. set_flags bit 0 or 1 says
   set_a or set_b is given: a pair is tested when one element is in Set A and
   the other in Set B; an absent side is every element, a given empty side none.
   A null options pointer uses the defaults below. The file is optional and must
   be the one the geometry came from; it adds GlobalId, class, name and storey.
   work_budget 0 is the engine default (50,000,000 steps), memory_limit_bytes 0
   unlimited; exceeding the work budget returns LIMIT_EXCEEDED. The report owns
   its UTF-8 JSON ({"version":1,"partial","work","peak_bytes","count","findings"})
   independently of the file and geometry; coordinates are IFC metres including
   the model origin. Close it exactly once (null is a no-op). */
typedef struct SlopIfcClashReport SlopIfcClashReport;
enum { SLOPIFC_CLASH_HARD = 1u << 0, SLOPIFC_CLASH_CLEARANCE = 1u << 1, SLOPIFC_CLASH_STRICT_COMPLETE = 1u << 4, SLOPIFC_CLASH_CONTAINMENT = 1u << 5 };
enum { SLOPIFC_CLASH_SET_A = 1u << 0, SLOPIFC_CLASH_SET_B = 1u << 1 };
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint32_t flags, exclusion_flags; /* defaults 33 and 0x17 */
 double hard_tolerance_m, clearance_m; /* defaults 0.001 and 0 */
 uint64_t work_budget, memory_limit_bytes;
 uint32_t max_findings, set_flags; /* default 10000 */
 const uint64_t *set_a; uint64_t set_a_count;
 const uint64_t *set_b; uint64_t set_b_count;
} SlopIfcClashOptions;
uint32_t slopifc_native_clash_detect(SlopIfcFile *file, const SlopIfcGeometry *geometry, const SlopIfcClashOptions *options, SlopIfcCancellation *token, SlopIfcClashReport **out);
/* Source-backed selection. geometry_a is required. Null geometry_b uses
   one shared preparation; otherwise prepare each side independently from
   this same file. Both accept v1 or v2 geometry options, including per-side
   filters. Set membership is intersected with those filters. Metadata,
   exclusions and canonical finding order are the same as clash_detect.
   Source-backed checks retain double-precision instance translations.
   clash_detect uses the supplied geometry's float render matrices. Both
   use the same mesh precision and geometry preparation checks.
   Non-null outputs are cleared on entry. Provide a distinct report output
   for each requested diagnostic mode. Close all returned geometry reports
   even after errors. opening_fallbacks is optional and sums preparations.
   As for clash_detect, memory_limit_bytes covers detection, not preparation. */
uint32_t slopifc_native_clash_detect_selected(SlopIfcFile *file,
    const SlopIfcGeometryOptions *geometry_a, const SlopIfcGeometryOptions *geometry_b,
    const SlopIfcClashOptions *options, SlopIfcCancellation *token,
    SlopIfcClashReport **out, SlopIfcGeometryReport **report_a,
    SlopIfcGeometryReport **report_b, uint64_t *opening_fallbacks);
/* One preparation per reader. model_id is the zero-based input index. count
   must be positive. flags: 1 force local metres, 2 between models only.
   Reader checks (including detect_selected) allow internal rebasing
   regardless of render flags and restore world positions in findings.
   Default alignment uses compatible map operations in metres, or local
   metres if all files lack operations. Mixed/ambiguous frames fail.
   Options sets apply by EXPRESS ID to every reader. reports, if non-null,
   receives count owned handles (close each non-null entry even on error).
   Required for enabled diagnostics. Inputs remain caller-owned. */
typedef struct {
    SlopIfcFile *file;
    const SlopIfcGeometryOptions *geometry;
} SlopIfcClashReader;
uint32_t slopifc_native_clash_detect_readers(const SlopIfcClashReader *readers,
    uint32_t count, uint32_t flags, const SlopIfcClashOptions *options,
    SlopIfcCancellation *token, SlopIfcClashReport **out,
    SlopIfcGeometryReport **reports, uint64_t *opening_fallbacks);
uint32_t slopifc_native_clash_report_json(const SlopIfcClashReport *report, SlopIfcText *out);
void slopifc_native_clash_report_close(SlopIfcClashReport *report);
#ifdef __cplusplus
}
#endif
#if defined(__wasm32__)
/* A static WebAssembly build has 32-bit pointers, so these sizes do not hold. */
#elif defined(__cplusplus)
#define SLOPIFC_LAYOUT_ASSERT static_assert
#define SLOPIFC_LAYOUT_ALIGNOF alignof
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
#define SLOPIFC_LAYOUT_ASSERT _Static_assert
#define SLOPIFC_LAYOUT_ALIGNOF _Alignof
#endif
#ifdef SLOPIFC_LAYOUT_ASSERT
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcText)==32 && sizeof(SlopIfcValue)==96 && sizeof(SlopIfcEntity)==64, "native ABI sizes");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcTypeCount)==48 && offsetof(SlopIfcTypeCount, count)==16 && offsetof(SlopIfcTypeCount, type_id)==24 && offsetof(SlopIfcTypeCount, name_ptr)==32 && offsetof(SlopIfcTypeCount, name_len)==40, "SlopIfcTypeCount layout");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcText, abi_version)==0, "SlopIfcText.abi_version");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcText, descriptor_size)==4, "SlopIfcText.descriptor_size");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcText, reserved)==8, "SlopIfcText.reserved");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcText, ptr)==16, "SlopIfcText.ptr");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcText, len)==24, "SlopIfcText.len");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, abi_version)==0, "SlopIfcEntity.abi_version");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, descriptor_size)==4, "SlopIfcEntity.descriptor_size");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, reserved)==8, "SlopIfcEntity.reserved");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, id)==16, "SlopIfcEntity.id");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, type_id)==24, "SlopIfcEntity.type_id");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, attribute_count)==28, "SlopIfcEntity.attribute_count");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, type_name_ptr)==32, "SlopIfcEntity.type_name_ptr");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, type_name_len)==40, "SlopIfcEntity.type_name_len");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, guid_ptr)==48, "SlopIfcEntity.guid_ptr");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEntity, guid_len)==56, "SlopIfcEntity.guid_len");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, abi_version)==0, "SlopIfcValue.abi_version");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, descriptor_size)==4, "SlopIfcValue.descriptor_size");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, reserved)==8, "SlopIfcValue.reserved");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, kind)==16, "SlopIfcValue.kind");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, reserved_kind)==17, "SlopIfcValue.reserved_kind");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, child_count)==24, "SlopIfcValue.child_count");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, integer)==32, "SlopIfcValue.integer");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, real)==40, "SlopIfcValue.real");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, text_ptr)==48, "SlopIfcValue.text_ptr");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, text_len)==56, "SlopIfcValue.text_len");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, ref_id)==64, "SlopIfcValue.ref_id");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, binary_ptr)==72, "SlopIfcValue.binary_ptr");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, binary_len)==80, "SlopIfcValue.binary_len");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcValue, bit_length)==88, "SlopIfcValue.bit_length");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditHelperOptions)==56 && sizeof(SlopIfcEditOwnerHistory)==40 && sizeof(SlopIfcPropertyEdit)==160 && offsetof(SlopIfcPropertyEdit, owner_history)==120, "edit helper input layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcSingleValue)==40 && sizeof(SlopIfcAddPropertySet)==136 && sizeof(SlopIfcMembershipEdit)==56, "edit property request layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditRoute)==24 && sizeof(SlopIfcEditCreated)==32 && sizeof(SlopIfcEditHelperView)==96 && sizeof(SlopIfcEditReferrer)==40 && sizeof(SlopIfcEditReferrerView)==40, "edit helper result layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditBrepColumns)==544 && sizeof(SlopIfcEditErrorView)==304, "analytic Brep layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditNamedOptions)==56 && sizeof(SlopIfcNamedAttributeEdit)==96 && sizeof(SlopIfcEditNamedPropertyOptions)==128, "edit named layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditReferenceIndexInfo)==80 && sizeof(SlopIfcEditDeleteIndexBudget)==48 && sizeof(SlopIfcEditDeleteIndexInfo)==64, "edit index layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditListOptions)==48 && offsetof(SlopIfcEditListOptions, seed)==24 && offsetof(SlopIfcEditListOptions, cancellation)==40, "edit list options layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditListOutcome)==40 && sizeof(SlopIfcEditListView)==128 && offsetof(SlopIfcEditListView, report)==112, "edit list view layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditCommand)==152 && offsetof(SlopIfcEditCommand, express_id)==56 && offsetof(SlopIfcEditCommand, property_options)==120 && offsetof(SlopIfcEditCommand, attribute_options)==144, "edit staged command layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditViewRequest)==56 && sizeof(SlopIfcEditViewCursor)==128 && sizeof(SlopIfcEditViewInfo)==104 && sizeof(SlopIfcEditViewStats)==64, "pinned view layouts");
SLOPIFC_LAYOUT_ASSERT(offsetof(SlopIfcEditViewRequest, target)==32 && offsetof(SlopIfcEditViewRequest, mode)==48 && offsetof(SlopIfcEditViewInfo, schema)==72, "pinned view offsets");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditViewSelector)==48 + sizeof(void *) && offsetof(SlopIfcEditViewSelector, view)==48, "pinned view selector");
SLOPIFC_LAYOUT_ASSERT(SLOPIFC_LAYOUT_ALIGNOF(SlopIfcEditViewCursor)==8 && SLOPIFC_LAYOUT_ALIGNOF(SlopIfcEditViewRequest)==8, "pinned view alignment");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcClashOptions)==88 && offsetof(SlopIfcClashOptions, max_findings)==48 && offsetof(SlopIfcClashOptions, set_a)==56, "clash options layout");
SLOPIFC_LAYOUT_ASSERT(sizeof(SlopIfcEditValidateRequest)==72 && offsetof(SlopIfcEditValidateRequest, max_diagnostics)==24 && offsetof(SlopIfcEditValidateRequest, owner_generation)==48, "live validation request");
#undef SLOPIFC_LAYOUT_ASSERT
#undef SLOPIFC_LAYOUT_ALIGNOF
#endif
#endif
