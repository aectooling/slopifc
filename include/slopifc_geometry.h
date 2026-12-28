/* Native geometry ABI v2, exported by the native and the Python library. 64-bit targets and, linked statically, wasm32. See docs/native-geometry.md. */
#ifndef SLOPIFC_GEOMETRY_H
#define SLOPIFC_GEOMETRY_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct SlopIfcFile SlopIfcFile;
typedef struct SlopIfcGeometry SlopIfcGeometry;
typedef struct { const void *ptr; uint64_t len; } SlopIfcSpan;
typedef struct {
    uint32_t abi_version;
    uint32_t descriptor_size;
    uint32_t feature_flags;
    uint32_t vertex_stride;
    uint32_t geometry_count;
    uint32_t instance_count;
    uint32_t batch_count;
    uint32_t material_count;
    uint32_t entity_count;
    uint32_t reserved0;
    SlopIfcSpan geometry_vertex_offsets;
    SlopIfcSpan geometry_vertex_counts;
    SlopIfcSpan geometry_index_offsets;
    SlopIfcSpan geometry_index_counts;
    SlopIfcSpan geometry_bounds;
    SlopIfcSpan geometry_representation_item_ids;
    SlopIfcSpan instance_geometry_indices;
    SlopIfcSpan instance_material_indices;
    SlopIfcSpan instance_entity_indices;
    SlopIfcSpan instance_matrices;
    SlopIfcSpan instance_flags;
    SlopIfcSpan batch_geometry_indices;
    SlopIfcSpan batch_material_indices;
    SlopIfcSpan batch_instance_offsets;
    SlopIfcSpan batch_instance_counts;
    SlopIfcSpan batch_flags;
    SlopIfcSpan material_rgba;
    SlopIfcSpan material_name_data;
    SlopIfcSpan material_name_offsets;
    SlopIfcSpan entity_express_ids;
    SlopIfcSpan entity_type_ids;
    SlopIfcSpan model_origin;
    SlopIfcSpan world_from_model;
    SlopIfcSpan model_bounds;
    SlopIfcSpan vertex_chunks;
    SlopIfcSpan index_chunks;
    SlopIfcSpan geometry_vertex_chunk_indices;
    SlopIfcSpan geometry_index_chunk_indices;
    /* Selected products with a body to build, those present in this result and
       those missing from it. Counted with diagnostics off too. Products without
       a body, or cut away entirely by openings, are not counted. */
    uint64_t products_with_body;
    uint64_t products_emitted;
    uint64_t products_left_out;
} SlopIfcRenderDescriptor;

/* Layout assertions also run in native consumer builds. */
#if defined(__wasm32__)
/* A static WebAssembly build has 32-bit pointers, so these sizes do not hold. */
#elif defined(__cplusplus)
static_assert(sizeof(void *) == 8, "geometry ABI requires a 64-bit target");
static_assert(sizeof(SlopIfcSpan) == 16, "SlopIfcSpan layout mismatch");
static_assert(sizeof(SlopIfcRenderDescriptor) == 512, "geometry descriptor layout mismatch");
static_assert(offsetof(SlopIfcRenderDescriptor, geometry_vertex_offsets) == 40, "geometry span offset mismatch");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(void *) == 8, "geometry ABI requires a 64-bit target");
_Static_assert(sizeof(SlopIfcSpan) == 16, "SlopIfcSpan layout mismatch");
_Static_assert(sizeof(SlopIfcRenderDescriptor) == 512, "geometry descriptor layout mismatch");
_Static_assert(offsetof(SlopIfcRenderDescriptor, geometry_vertex_offsets) == 40, "geometry span offset mismatch");
#endif

enum SlopIfcGeometryFlags {
    SLOPIFC_SCOPE_BUILDING = 0x08,
    SLOPIFC_SCOPE_ANALYTICAL = 0x10,
    SLOPIFC_SUBTRACT_OPENINGS = 0x20,
    SLOPIFC_COORDINATE_TO_ORIGIN = 0x40,
    SLOPIFC_INCLUDE_BOUNDS = 0x80,
    SLOPIFC_INCLUDE_NORMALS = 0x100,
    SLOPIFC_SCOPE_VOID = 0x400,
    /* With normals, split render vertices at creases over 30 degrees. */
    SLOPIFC_CREASE_NORMALS = 0x1000
};
uint32_t slopifc_geometry_abi_version(void);
typedef struct SlopIfcGeometryReport SlopIfcGeometryReport;
typedef struct SlopIfcCancellation SlopIfcCancellation;
enum SlopIfcGeometryMode { SLOPIFC_GEOMETRY_OFF=0, SLOPIFC_GEOMETRY_BEST_EFFORT=1, SLOPIFC_GEOMETRY_STRICT=2 };
/* Optional physical curve sampling; not a final-mesh Hausdorff guarantee.
   Version=1, size=32, reserved=0. Error/angle finite and positive, angle<=pi,
   max_segments>=3. No zero-as-default values. Null retains legacy sampling. */
typedef struct {
    uint32_t abi_version, descriptor_size;
    double chord_error_metres, max_angle_radians;
    uint32_t max_segments, reserved;
} SlopIfcCurveQuality;
/* Version=1, size=64, reserved=0; other fields may be zero except flags. */
typedef struct {
    uint32_t abi_version, descriptor_size;
    uint32_t flags;      /* SlopIfcGeometryFlags, at least one scope */
    uint32_t workers;    /* threads including the caller's, up to 32; 0 = automatic */
    uint32_t instancing; /* 1 shares identical meshes between representation items */
    uint32_t mode;       /* SlopIfcGeometryMode */
    uint64_t diagnostic_capacity; /* detail records; 0 = counters only */
    /* selected=0: all products, count must be zero. selected=1: only these IDs,
       within the flags' scopes; a zero count selects nothing. Order, duplicates
       and unknown IDs do not matter. Dependencies remain available. */
    uint32_t selected, reserved;
    const uint64_t *express_ids;
    uint64_t express_id_count;
    const SlopIfcCurveQuality *curve_quality; /* may be null */
} SlopIfcGeometryOptions;
/* Optional extension for prepare and iterator_create. Pass &options.base with
   base.abi_version=2 and base.descriptor_size=104. Set one or more bits in
   selector_flags, zero unused fields and reserved. All constraints apply to
   the same root. An absent match skips the product without a fallback.
   Identifier is borrowed UTF-8 without NUL, matched with ASCII case folding.
   context_id names the direct context. target_scale is a positive finite
   subcontext ratio (0.05 for 1:20). The iterator copies the identifier. */
enum SlopIfcRepresentationFlags {
    SLOPIFC_REPRESENTATION_IDENTIFIER=1,
    SLOPIFC_REPRESENTATION_CONTEXT=2,
    SLOPIFC_REPRESENTATION_SCALE=4
};
typedef struct {
    SlopIfcGeometryOptions base;
    uint32_t selector_flags, reserved;
    const uint8_t *identifier;
    uint64_t identifier_len, context_id;
    double target_scale;
} SlopIfcGeometryOptionsV2;
/* Statuses: OK0, invalid1, schema3, OOM5, cancelled7, geometry/resource8,
   strict incomplete9; slopifc_last_error has the message. The options and all
   they point at are borrowed for this call. The result does not depend on the
   number of workers. The token may be null; request is thread-safe, and the
   token must stay alive until this returns. Both outputs are cleared first.
   report may be null only with diagnostics off; a report returned on ANY status
   is owned by the caller. Handles outlive the file. */
uint32_t slopifc_native_geometry_prepare(SlopIfcFile *file, const SlopIfcGeometryOptions *options, SlopIfcCancellation *cancellation, SlopIfcGeometry **out, SlopIfcGeometryReport **report);
/* JSON is borrowed until report_close. Lazy serialization may return OOM (5)
   without destroying the report; retry is allowed. IDs are decimal strings. */
uint32_t slopifc_native_geometry_report_json(SlopIfcGeometryReport *report, const uint8_t **out, uint64_t *len);
void slopifc_native_geometry_report_close(SlopIfcGeometryReport *report);
const SlopIfcRenderDescriptor *slopifc_geometry_descriptor(const SlopIfcGeometry *geometry);
/* Measure the final triangles of a snapshot or batch in instance order.
   Borrowed descriptor. Supply three disjoint output buffers of instance_count
   entries each (may be null for zero rows). closed is 0 or 1, area is in m²,
   volume in m³ or NaN unless closed. Discard outputs on any nonzero status.
   Uses only the chunk spans, geometry ranges, instance geometry IDs and matrices. */
uint32_t slopifc_native_geometry_bodies(const SlopIfcRenderDescriptor *descriptor, uint64_t instance_count, uint8_t *closed, double *area, double *volume);
/* Products with one or more opening fallbacks, even with diagnostics off. */
uint64_t slopifc_geometry_opening_fallbacks(const SlopIfcGeometry *handle);
void slopifc_geometry_close(SlopIfcGeometry *geometry);

/* Batches use the same options and statuses. */
typedef struct SlopIfcGeometryIterator SlopIfcGeometryIterator;
typedef struct SlopIfcGeometryBatch SlopIfcGeometryBatch;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t target_bytes, output_limit_bytes, scratch_limit_bytes,
          context_limit_bytes, cache_limit_bytes;
} SlopIfcGeometryBatchLimits;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t output_peak_bytes, scratch_bytes, scratch_peak_bytes,
          context_bytes, context_peak_bytes, cache_bytes,
          consumer_pinned_bytes, consumer_pinned_peak_bytes, control_bytes;
} SlopIfcGeometryBatchMemory;
typedef struct { uint64_t with_body, emitted, left_out; } SlopIfcGeometryProducts;
/* Null limits: target8/output64/scratch96/context160/cache64 MiB. Otherwise
   version=2, size=48 and every limit explicit, not zero-as-default. The scratch
   limit is for one product: each worker may use it twice, once for the product
   and once for a mapped mesh. The memory call reports the total of all workers,
   including the mesh cache. Options: instancing must be zero, and mode off
   means best effort. Everything the options point at is copied, and stays fixed
   for the iterator's lifetime. File is BORROWED until iterator_close, including
   exhaustion. Serialize file access, next/report/memory/products/close and
   release of any batch from this iterator. With more than one worker, threads
   prepare a bounded distance ahead between calls; reading the file meanwhile
   is safe. Use workers=1 for no threads at all. */
uint32_t slopifc_native_geometry_iterator_create(SlopIfcFile *file, const SlopIfcGeometryOptions *options, const SlopIfcGeometryBatchLimits *limits, SlopIfcGeometryIterator **out);
/* OK + null means exhausted. Errors leave output null and are terminal.
   A returned batch owns its data and can outlive both iterator and file.
   Origins/indices are local to each batch. Close with batch_close ONLY. */
uint32_t slopifc_native_geometry_iterator_next(SlopIfcGeometryIterator *iterator, SlopIfcGeometryBatch **out);
/* Thread-safe while iterator stays alive. Never race cancel against close. */
void slopifc_native_geometry_iterator_cancel(SlopIfcGeometryIterator *iterator);
void slopifc_native_geometry_iterator_close(SlopIfcGeometryIterator *iterator);
uint32_t slopifc_native_geometry_iterator_memory(const SlopIfcGeometryIterator *iterator, SlopIfcGeometryBatchMemory *out);
/* Totals over the products walked so far. Each batch descriptor counts the
   products since the batch before it; only these totals include any left out
   after the last batch. */
uint32_t slopifc_native_geometry_iterator_products(const SlopIfcGeometryIterator *iterator, SlopIfcGeometryProducts *out);
/* Products with one or more opening fallbacks, even with diagnostics off. */
uint64_t slopifc_native_geometry_iterator_opening_fallbacks(const SlopIfcGeometryIterator *handle);
/* Owned report snapshot; close with geometry_report_close. Snapshot allocation
   and serialization are outside iterator memory limits. Report survives close. */
uint32_t slopifc_native_geometry_iterator_report(const SlopIfcGeometryIterator *iterator, SlopIfcGeometryReport **out);
const SlopIfcRenderDescriptor *slopifc_native_geometry_batch_descriptor(const SlopIfcGeometryBatch *batch);
/* Products with one or more opening fallbacks, even with diagnostics off. */
uint64_t slopifc_native_geometry_batch_opening_fallbacks(const SlopIfcGeometryBatch *handle);
void slopifc_native_geometry_batch_close(SlopIfcGeometryBatch *batch);
#if defined(__wasm32__)
/* A static WebAssembly build has 32-bit pointers, so these sizes do not hold. */
#elif defined(__cplusplus)
static_assert(sizeof(SlopIfcGeometryOptions)==64 && sizeof(SlopIfcGeometryBatchLimits)==48 && sizeof(SlopIfcGeometryBatchMemory)==80, "batch ABI sizes");
static_assert(sizeof(SlopIfcGeometryOptionsV2)==104 && offsetof(SlopIfcGeometryOptionsV2, identifier)==72, "geometry selector layout");
static_assert(sizeof(SlopIfcCurveQuality)==32 && offsetof(SlopIfcCurveQuality, chord_error_metres)==8, "quality ABI layout");
static_assert(offsetof(SlopIfcGeometryOptions, express_ids)==40, "geometry options offset");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(SlopIfcGeometryOptions)==64 && sizeof(SlopIfcGeometryBatchLimits)==48 && sizeof(SlopIfcGeometryBatchMemory)==80, "batch ABI sizes");
_Static_assert(sizeof(SlopIfcGeometryOptionsV2)==104 && offsetof(SlopIfcGeometryOptionsV2, identifier)==72, "geometry selector layout");
_Static_assert(sizeof(SlopIfcCurveQuality)==32 && offsetof(SlopIfcCurveQuality, chord_error_metres)==8, "quality ABI layout");
_Static_assert(offsetof(SlopIfcGeometryOptions, express_ids)==40, "geometry options offset");
#endif

#ifdef __cplusplus
}
#endif
#endif
