/* Native geometry ABI v1. 64-bit targets. See docs/native-geometry.md. */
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
} SlopIfcRenderDescriptor;

/* Layout assertions also run in native consumer builds. */
#if defined(__cplusplus)
static_assert(sizeof(void *) == 8, "geometry ABI v1 requires a 64-bit target");
static_assert(sizeof(SlopIfcSpan) == 16, "SlopIfcSpan layout mismatch");
static_assert(sizeof(SlopIfcRenderDescriptor) == 488, "geometry descriptor layout mismatch");
static_assert(offsetof(SlopIfcRenderDescriptor, geometry_vertex_offsets) == 40, "geometry span offset mismatch");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(void *) == 8, "geometry ABI v1 requires a 64-bit target");
_Static_assert(sizeof(SlopIfcSpan) == 16, "SlopIfcSpan layout mismatch");
_Static_assert(sizeof(SlopIfcRenderDescriptor) == 488, "geometry descriptor layout mismatch");
_Static_assert(offsetof(SlopIfcRenderDescriptor, geometry_vertex_offsets) == 40, "geometry span offset mismatch");
#endif

enum SlopIfcGeometryFlags {
    SLOPIFC_SCOPE_BUILDING = 0x08,
    SLOPIFC_SCOPE_ANALYTICAL = 0x10,
    SLOPIFC_SUBTRACT_OPENINGS = 0x20,
    SLOPIFC_COORDINATE_TO_ORIGIN = 0x40,
    SLOPIFC_INCLUDE_BOUNDS = 0x80,
    SLOPIFC_INCLUDE_NORMALS = 0x100,
    SLOPIFC_SCOPE_VOID = 0x400
};
uint32_t slopifc_geometry_abi_version(void);
uint32_t slopifc_geometry_prepare(SlopIfcFile *file, uint32_t flags, SlopIfcGeometry **out);
/* Render only these products, intersected with flags' scopes. IDs are borrowed
   for this call; order and duplicates do not affect output. Missing IDs are
   ignored. A zero count selects nothing. Dependencies remain available. */
uint32_t slopifc_geometry_prepare_selected(SlopIfcFile *file, uint32_t flags, const uint64_t *ids, uint64_t count, SlopIfcGeometry **out);
typedef struct SlopIfcGeometryReport SlopIfcGeometryReport;
enum SlopIfcGeometryMode { SLOPIFC_GEOMETRY_OFF=0, SLOPIFC_GEOMETRY_BEST_EFFORT=1, SLOPIFC_GEOMETRY_STRICT=2 };
/* selected=0: all products, count must be zero. selected=1: provided IDs, including
   empty selection. capacity=0: counters only; mode=OFF requires capacity=0.
   Both outputs are initialized to null. A report returned on ANY status is owned
   by the caller and must be closed. Strict rejection is status 6; no geometry is
   returned. Other statuses follow geometry_prepare. Handles outlive the file. */
uint32_t slopifc_geometry_prepare_reported(SlopIfcFile *file, uint32_t flags, uint32_t mode, uint64_t capacity, uint32_t selected, const uint64_t *ids, uint64_t count, SlopIfcGeometry **out, SlopIfcGeometryReport **report);
/* Optional physical curve sampling; not a final-mesh Hausdorff guarantee.
   Version=1, size=32, reserved=0. Error/angle finite and positive, angle<=pi,
   max_segments>=3. No zero-as-default values. Null retains legacy sampling. */
typedef struct {
    uint32_t abi_version, descriptor_size;
    double chord_error_metres, max_angle_radians;
    uint32_t max_segments, reserved;
} SlopIfcCurveQuality;
/* Same selection/report ownership/statuses as prepare_reported. The aligned
   quality descriptor is borrowed only during this call. Segment cap failures
   return geometry/resource failure, including with diagnostics disabled. */
uint32_t slopifc_geometry_prepare_quality(SlopIfcFile *file, uint32_t flags, uint32_t mode, uint64_t capacity, uint32_t selected, const uint64_t *ids, uint64_t count, const SlopIfcCurveQuality *quality, SlopIfcGeometry **out, SlopIfcGeometryReport **report);
/* JSON is borrowed until report_close. Lazy serialization may return OOM (3)
   without destroying the report; retry is allowed. IDs are decimal strings. */
uint32_t slopifc_geometry_report_json(SlopIfcGeometryReport *report, const uint8_t **out, uint64_t *len);
void slopifc_geometry_report_close(SlopIfcGeometryReport *report);
const SlopIfcRenderDescriptor *slopifc_geometry_descriptor(const SlopIfcGeometry *geometry);
void slopifc_geometry_close(SlopIfcGeometry *geometry);

/* Batch entrypoints are also exported by the Python library. They use native
   statuses: OK0, invalid1, schema3, OOM5, cancelled7, geometry/resource8, strict9. */
typedef struct SlopIfcGeometryIterator SlopIfcGeometryIterator;
typedef struct SlopIfcGeometryBatch SlopIfcGeometryBatch;
typedef struct {
 uint32_t abi_version, descriptor_size, mode, reserved;
 uint64_t target_bytes, output_limit_bytes, scratch_limit_bytes,
          context_limit_bytes, cache_limit_bytes, diagnostic_capacity;
} SlopIfcGeometryBatchOptions;
typedef struct {
 uint32_t abi_version, descriptor_size;
 uint64_t output_peak_bytes, scratch_bytes, scratch_peak_bytes,
          context_bytes, context_peak_bytes, cache_bytes,
          consumer_pinned_bytes, consumer_pinned_peak_bytes, control_bytes;
} SlopIfcGeometryBatchMemory;
/* Null options: best effort, target8/output64/scratch96/context160/cache64 MiB,
   zero diagnostic detail capacity. Otherwise version=1, size=64, reserved=0,
   mode=1(best effort) or2(strict); all limits explicit, not zero-as-default.
   selected=0 means all products (count=0); selected=1 selects exactly these IDs.
   IDs are copied. File is BORROWED until iterator_close, including exhaustion.
   Each call is synchronous; serialize file access, next/report/memory/close and
   release of any batch from this iterator. No background workers or queue. */
uint32_t slopifc_native_geometry_iterator_create(SlopIfcFile *file, uint32_t flags, uint32_t selected, const uint64_t *ids, uint64_t count, const SlopIfcGeometryBatchOptions *options, SlopIfcGeometryIterator **out);
/* Quality is copied/resolved at creation and fixed for the cache lifetime.
   Cap failures during next() are terminal; iterator_report can still return
   an owned coverage snapshot. */
uint32_t slopifc_native_geometry_iterator_create_quality(SlopIfcFile *file, uint32_t flags, uint32_t selected, const uint64_t *ids, uint64_t count, const SlopIfcGeometryBatchOptions *options, const SlopIfcCurveQuality *quality, SlopIfcGeometryIterator **out);
/* OK + null means exhausted. Errors leave output null and are terminal.
   A returned batch owns its data and can outlive both iterator and file.
   Origins/indices are local to each batch. Close with batch_close ONLY. */
uint32_t slopifc_native_geometry_iterator_next(SlopIfcGeometryIterator *iterator, SlopIfcGeometryBatch **out);
/* Thread-safe while iterator stays alive. Never race cancel against close. */
void slopifc_native_geometry_iterator_cancel(SlopIfcGeometryIterator *iterator);
void slopifc_native_geometry_iterator_close(SlopIfcGeometryIterator *iterator);
uint32_t slopifc_native_geometry_iterator_memory(const SlopIfcGeometryIterator *iterator, SlopIfcGeometryBatchMemory *out);
/* Owned report snapshot; close with geometry_report_close. Snapshot allocation
   and serialization are outside iterator memory limits. Report survives close. */
uint32_t slopifc_native_geometry_iterator_report(const SlopIfcGeometryIterator *iterator, SlopIfcGeometryReport **out);
const SlopIfcRenderDescriptor *slopifc_native_geometry_batch_descriptor(const SlopIfcGeometryBatch *batch);
void slopifc_native_geometry_batch_close(SlopIfcGeometryBatch *batch);
#if defined(__cplusplus)
static_assert(sizeof(SlopIfcGeometryBatchOptions)==64 && sizeof(SlopIfcGeometryBatchMemory)==80, "batch ABI sizes");
static_assert(sizeof(SlopIfcCurveQuality)==32 && offsetof(SlopIfcCurveQuality, chord_error_metres)==8, "quality ABI layout");
static_assert(offsetof(SlopIfcGeometryBatchOptions, target_bytes)==16, "batch options offset");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(SlopIfcGeometryBatchOptions)==64 && sizeof(SlopIfcGeometryBatchMemory)==80, "batch ABI sizes");
_Static_assert(sizeof(SlopIfcCurveQuality)==32 && offsetof(SlopIfcCurveQuality, chord_error_metres)==8, "quality ABI layout");
_Static_assert(offsetof(SlopIfcGeometryBatchOptions, target_bytes)==16, "batch options offset");
#endif

#ifdef __cplusplus
}
#endif
#endif
