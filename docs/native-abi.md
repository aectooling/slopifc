# Native parser ABI v1

The opt-in owned [analytic geometry query](analytic-geometry.md) returns exact
curves, outlines, prisms, placements, boxes and grid axes without tessellation.

`zig build native -Doptimize=ReleaseFast` installs `slopifc_native` in the build
prefix. `include/slopifc_native.h` is the public contract for 64-bit Windows,
macOS, and Linux callers. `slopifc_native_abi_version()` returns 1 and the
package version is 0.2.3. A change to an existing signature, field offset, or
meaning requires an ABI version bump. Additive exports preserve the version.
Clients must check it before calling any other operation. The
`slopifc_native_edit_*` functions have a version of their own:
`slopifc_native_edit_abi_version()` returns 2. Their descriptors carry version 1.

The additive `slopifc_native_georeferencing` create/get-JSON/close functions
return an owned report with explicit per-operation statuses and matrices. They
do not change geometry. See [georeferencing](georeferencing.md) for units,
composition, lifetime, and supported operations.

The additive property and column tables (`slopifc_property_table_create`,
`slopifc_column_table_create` and their edit counterparts) return a struct of
pointers to fixed-size rows and their counts. The table owns that memory until
its close call and does not depend on the model. Its creation, unlike other
operations, may overlap with other table creations on one model. See
[property and column tables](semantic-queries.md#property-and-column-tables).

Every other top-level descriptor starts with ABI version, descriptor byte size and a
reserved zero field. Text is UTF-8 with an explicit byte count, without a NUL
terminator. Value kinds are omitted 0, derived 1, integer 2, real 3, string 4,
enumeration 5, reference 6, list 7, typed wrapper 8, and binary 9. Value paths
start with the attribute index and continue with zero-based child indexes.
Enumeration text excludes its surrounding dots. Binary lengths are bytes;
`bit_length` preserves the actual number of bits.

Open-by-path reads and adopts the source buffer. Open-by-bytes copies the input,
so callers can release it immediately. Each model is single-threaded. Separate
models can operate concurrently. The error message is thread-local and remains
valid until the next status-returning native operation on that thread. Success
clears it. Errors return explicit status codes and clear handle outputs.

Text and metadata pointers are borrowed from the model or static schema tables;
keep the model alive for all access. Do not free these pointers. Attribute names
for unknown extension entities return NOT_FOUND. Type IDs are schema entity
indexes and only have meaning together with the schema. Unknown types use
UINT32_MAX. Metadata reports a GUID only for a schema GlobalId attribute.
In both eager and edit metadata, a null GUID pointer indicates an absent
value. An authored empty string has a non-null pointer and zero length.
Selections preserve source order. Count probes require a null buffer and zero
capacity. Short buffers report the required count and write no partial results.
Metadata projection validates all requested IDs before writing any row.

Files that declare a schema release without generated tables (any `FILE_SCHEMA`
other than `IFC2X3`, `IFC2X3TC1`, `IFC4`, `IFC4ADD2`, `IFC4ADD2TC1` and
`IFC4X3_ADD2`) open for reads by Express ID, exact type and attribute index.
`slopifc_native_query_type` with `subtypes` set to one then returns
`SLOPIFC_PARSE_ERROR`, a zero count and a message naming the schema, because an
exact match would omit the subtypes. With `subtypes` set to zero it works on every
schema. `slopifc_native_is_a` matches only the concrete type name. GUID lookups
and attribute names return NOT_FOUND. Geometry preparation returns
`SLOPIFC_PARSE_ERROR` and an edit session does not open.

`slopifc_native_type_counts` returns one 48-byte `SlopIfcTypeCount` per concrete
type directly from the parser's existing index. Work and output storage scale
with distinct types, not entity count. Result order is unspecified; callers can
sort the copied names if needed. Names use the first authored spelling interned
for that type, with ASCII case-insensitive spellings merged into one count.
Unrelated extension types remain separate and use `UINT32_MAX` for the schema
type ID. Names are borrowed until the model closes and must not be freed.
A null output and zero capacity probes the required count. A short buffer
returns `SLOPIFC_BUFFER_TOO_SMALL`, reports the full count, and writes no rows.
Both reserved fields in each successful descriptor are zero.

The existing geometry ABI v1 remains unchanged, including its descriptor size
of 488 bytes and output in metres. See [native geometry](native-geometry.md).
Prepared geometry owns its arrays and survives closing its source model.
`slopifc_native_geometry_prepare` adds an optional cancellation owner. Requesting
cancellation is atomic and may run on another thread. Preparation checks the
request before setup and between products, returns CANCELLED, clears its output,
and releases partially prepared buffers. Cancellation does not invalidate the
model. Tokens are one-shot and must remain alive until preparation returns.
There are no managed callbacks during geometry preparation.

Geometry failures return `SLOPIFC_GEOMETRY_ERROR` (`8`) and preserve the specific
reason in the last-error text. With diagnostics off (the plain prepare calls) or
best effort, failures that belong to one product do not fail the call: an
unsupported or malformed Boolean, a cycle or the 65,536-node Boolean limit
skips that item, and a failed final precision check, a per-item work or size
limit, or a curve segment cap excludes that product. The call then succeeds
without it, and a best-effort report records the reason. Whole-result geometry
and size limits still return `8`. In strict mode, per-product resource limits
return `8` and incomplete coverage returns `9`. Descriptor layouts and status
values remain unchanged.

The additive reported preparation API returns `SLOPIFC_INCOMPLETE_GEOMETRY` (9)
for strict coverage rejection and retains a separately owned report on failure.
Successful report JSON reads preserve the original error text. See
[owned geometry reports](geometry-report-bindings.md) for ownership and options.

Null close is harmless. Close each non-null model, geometry, or cancellation
handle exactly once. Use a managed SafeHandle when disposal may repeat.
The Python-private parser exports remain present for compatibility; new clients
must use the public native parser exports. Geometry exports are shared.

Run `zig build native-test -Doptimize=ReleaseFast` for native tests and
`python3 scripts/check-native-abi-symbols <library>` to verify exports.

`slopifc_native_geometry_memory` reports logical array payload and the total
requested allocation bytes retained by the geometry owner. The latter includes
unused chunk capacity, arrays, chunk descriptors, and the owner itself. It
excludes allocator bookkeeping and process memory residency.
