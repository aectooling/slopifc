# Owned semantic queries (Zig core)

`slopifc.semantic.queries` returns typed property, quantity and material data in
one owned batch. This is an extraction API, not IFC validation or an effective
property-value calculation. The existing relationship index and WASM display
snapshots remain available with their existing defaults.

```zig
var context = try slopifc.semantic.queries.Context.initFile(allocator, &file);
defer context.deinit();
var batch = try context.query(allocator, &.{ 100, 4294967396 }, .{});
defer batch.deinit();
```

`Context.initRecords` reads a schema-bound `RecordStore` directly using a supplied
Express-ID lookup. It does not materialize another `IfcFile` or copy topology
records. Both constructors allocate nothing. The first nonempty query builds a
sparse relationship index; subsequent calls reuse it. The context borrows an
immutable file and lookup, which must outlive the context. Once the index exists
(`prepareIndex` builds it), queries on one context may overlap. Each returned batch owns its strings, values and nested
records and remains usable after the context and file close.

IDs are required and retain all 64 bits. Empty IDs select none without building
an index. Duplicate IDs retain their first requested position. Missing IDs and
IDs which do not identify products receive `missing` and `wrong_type` entries.
This selection limits extraction, not the whole-file relationship-index cost.
Results have no configurable memory budget; allocation failure returns
`OutOfMemory` and frees incomplete results. No index or extraction work occurs
in ordinary file opening, rendering, or geometry conversion.

## Data and provenance

Each product contains assignments with their kind, occurrence/type origin,
owner ID, relationship ID and, for inherited data, the occurrence's
`IfcRelDefinesByType` ID. Direct `HasPropertySets` on a type has no separate
relationship ID. Different relationships to the same definition remain separate
assignments. All related types are returned; multiple distinct types mark the
product `ambiguous`. `include_type = false` omits their assignments. Occurrence
and inherited definitions are never merged by name and no source is silently
preferred. Assignments follow deterministic index order, occurrence before type.

Semantic nodes contain entity identity, named authored attributes, named child
roles and an extraction status. Attribute values reuse the parser's tagged
`ArgumentValue`, preserving integers, reals, strings, enum/logical tokens,
references, typed wrappers, lists, binary bytes/bit length, `$` and `*`.
`Attribute.value == null` means that a field was missing or could not be decoded;
it is distinct from an authored `$`. No display formatting or numeric rounding
is performed. A `complete` node means the supported extraction finished; it
does not certify required scalar values, EXPRESS constraints or valid IFC.

Property sets and element quantities expand their members. Complex properties
and quantities retain nesting. Enumerated values retain their enumeration and
unit, bounded values retain each bound/set point, and tables retain separate
defining/defined values and units. Predefined property definitions retain raw
fields with `unsupported` interpretation status. Arbitrary `PropertyReference`
targets and geometric material-profile references remain typed IDs.

Material lists, layers/sets/usages, constituents/sets, profiles/sets/usages and
tapered profile endpoints expand only their known semantic roles. Fields such
as thickness, fractions, offsets and profile IDs retain their authored types.
Children retain source order and repeated references; a repeated material in
two layers is not discarded. No generic traversal of arbitrary IFC references
is performed.

## Units and incomplete data

Values remain in authored units. Explicit property, quantity, enumeration and
table units are child nodes under their original attribute names. Unit nodes
preserve SI prefixes, conversion factors, offsets, dimensional exponents,
derived-unit elements and monetary currency data. The API does not convert
values, infer a unit from an arbitrary measure wrapper, or default to metres.

Each product's `project` follows only unambiguous containment/aggregation up to
32 records. `batch.project_units` contains the reached projects' authored
`UnitsInContext` assignments once each. These are candidates for a caller's
measure-specific unit resolution, not units automatically applied to every
value. Missing, ambiguous, cyclic and overly deep project paths have explicit
statuses; the first project in the file is never substituted. Missing project
unit references mark the project malformed; malformed unit targets retain their
own node status in `project_units`.

Semantic child traversal is limited to 32 nodes per path and to 131,072 nodes and list
items per product, because sets that share members repeat them once per path. The nodes
after that have the status `depth_limit` and no attributes. Cycles, missing
targets, wrong target types, unsupported definitions and depth limits appear on
the affected nodes; parents/products are marked partial. The active path guard
allows repeated valid members. A malformed relationship or unresolved endpoint
fails index construction atomically with `MalformedToken`/`UnknownRef`; this
includes unrelated malformed relationships because the index is shared across
queries. The C, .NET and Python error names the relationship. An unsuccessful
build is not cached. There is no apparently complete empty result produced by
silently discarding those relationships.

A malformed value elsewhere does not fail the batch. The attribute is null, its
node has the status `malformed`, and the parents and the product are `partial`.

## Property and column tables

A semantic batch is a tree per product. To read the properties of a whole model,
use a property table (`semantic/property_table.zig`), which is flat: products,
assignments, sets, properties, units and values are arrays of fixed-size rows
that refer to each other by index, with one text pool. Each set, property and
unit is in the table once, however many products share it, so its size follows
the file and not the number of assignments. Equal text has an equal range in the
pool: find a name once, then compare integers. A table does not change when the
model is edited and stays valid after the model is closed. In C it owns native
memory until its close call; Python and .NET copy it and free the native table.

| Binding | Property sets | Attribute columns |
| --- | --- | --- |
| Python | `File.psets(type_or_ids=None)` | `File.table(type_or_ids, columns)` |
| .NET | `ReadProperties(...)` | `ReadColumns(ids, columns)` |
| C | `slopifc_property_table_create` | `slopifc_column_table_create` |
| C, edited model | `slopifc_native_edit_property_table` | `slopifc_native_edit_column_table` |

An occurrence wins over its type, property by property. The assignments of a
product are in that order: first the sets of its type, then its own. Each group is
ordered by relationship ID and then as the relationship or type lists the sets. So
where sets or properties share a name, the last one is the product's value. This is
the order in which IfcOpenShell's `get_psets` applies them. A property without a
value also wins over the type's value, while an unset attribute of a predefined set
does not. `psets()` in Python and `Find` in .NET apply the rule; the rows themselves
are not merged.

Values, measure types, units and provenance are those of the batch. A set inherited
from a type names the type object and the `IfcRelDefinesByType`. The tables differ
from the batch in these ways:

- The batch orders assignments by the position of the sets in the file.
- A malformed, dangling or wrongly typed item is left out and counted in
  `skipped`. It does not fail the table. Without skipped items nothing is missing.
  Python issues a warning with the count when it is not zero.
- An attribute that the record or its schema lacks is a `missing` value.
- Complex properties nest at most 32 levels. A property that contains itself or
  nests deeper is left out of the properties that hold it, and counted.
- More than 67,108,864 assignments of sets to products fail with a resource limit.
- Attributes of predefined sets, such as `IfcDoorLiningProperties`, are
  properties of kind `attribute`.
- The table has no descriptions of sets, quantities and single, enumerated and
  list properties, and no quantity formulas. An unnamed set has an empty name.
- The `Specification` of an IFC4X3 property is its `Description` value.
- An ID that the file lacks is an error, because the caller gave it.
- Materials and project units are not in the table. A material is a tree of
  layers, profiles or constituents and has no name and value. Query a batch.

A column table holds chosen attributes of chosen entities, by attribute name or
position, column by column. The name `type` gives the entity type. A name that
no type in the schema has is an error; an attribute that one entity's type lacks
is a `missing` value.

Both are built from the file in one pass, poll a cancellation token and return
no table on failure. Calls may overlap on one parsed file.

## Binding boundary

Native, Python, .NET and WASM expose the same owned bulk result, .NET as
`QuerySemanticBatch` and the others as JSON. IDs are mandatory;
an empty list selects none, duplicate IDs retain their first position, and missing
IDs produce explicit `missing` entries. `include_type`/`includeType` defaults to
true and keeps type assignments separate with their provenance. Opening a file or
preparing geometry does not construct this query context or its index. Each
binding builds the index with its first query and releases it on close.

```python
with slopifc.open("model.ifc") as model:
    batch = model.query_semantics([42, 18446744073709551615], include_type=True)
# batch is an ordinary owned dict, usable after model.close().
```

```csharp
using var model = IfcModel.Open("model.ifc");
IfcSemanticBatch batch = model.QuerySemanticBatch([42, ulong.MaxValue], includeType: true);
// The batch owns its contents independently of model.Dispose().
```

```typescript
const model = await runtime.open(bytes)
const batch = await model.querySemantics([42, 18446744073709551615n])
const prepared = await model.prepare({ render: false, metadata: {} })
// batch remains usable after preparation and model.close().
```

WASM queries must run while the model is open, before `prepare()` seals its
borrowed views. Both the public wrapper and native export reject sealed queries
before allocating; copied results remain usable afterward. The export uses the
existing copied-output callback and frees temporary input transfers on success
and failure. WASM memory statistics include storage and edges from both the
legacy snapshot index and this separate provenance index if both were requested.
The query context is small; bulk results and their JSON are caller-owned and
are not counted as retained index storage.

The additive C API is declared in [`slopifc_native.h`](../include/slopifc_native.h):
`slopifc_semantic_context_create`, `slopifc_semantic_query`,
`slopifc_semantic_json`, `slopifc_semantic_result_close`, and
`slopifc_semantic_context_close`. Creating the context builds the index; after that
it does not change, so queries on one context may overlap. A nullable token cancels
the creation with status 7. The context borrows the immutable file: close the context
before that file. A result owns its
JSON independently of both; the getter pointer is borrowed until result close.
Output handles are null on failure. Status 1 is an invalid argument, 3 a source
or schema failure, and 5 allocation failure. The Python wrapper performs context and
file cleanup under its model lock. .NET keeps one context for each model, shared by
all threads, which retains the parser SafeHandle until the last query has finished.

The version-1 JSON format contains `products` and `project_units`, following the
core structures above. IDs, reference values, binary bit lengths, and signed
integer values are decimal strings, preserving all 64 bits in every language.
Tagged values distinguish `omitted`, `derived`, `integer`, `real`, `string`,
`enumeration`, `reference`, `binary`, `list`, and `typed`. Lists and wrappers use
`values`; wrappers also carry `name`. Enumeration text preserves its STEP dots.
Binary payloads use lowercase `bytes_hex`. String values use `value` for valid
UTF-8, or `bytes_hex` for preserved undecodable source bytes, without replacement
characters or a guessed code page. Nonfinite reals use the strings `Infinity`,
`-Infinity`, and `NaN` within the `real` tag. An absent/malformed attribute is null,
distinct from an authored `omitted` value. The bindings neither apply units nor
merge assignments by name. These extraction statuses do not establish schema
validity; use the separate partial validation report when needed.

Allocation failure returns an error, never an apparently complete partial batch.
The context remains closable and an unsuccessful index build can be retried.
This API has the core traversal bounds described above; it does not introduce a
work budget, asynchronous query engine, or arbitrary graph traversal.

The core-only safety and performance audit (raw data in git history, e958067) (historical reference)
records the exact base, binary hashes and 25 alternating pairs. Default render
output and memory counters match the base, with median timings within 0.5%.
The existing semantic index remains close for direct references. A synthetic case
containing 10,000 typed wrappers takes about 0.71 ms longer (9.8%) with the new
reader and stricter token validation. Against a second baseline with only the
same scanner correctness fixes, the remaining wrapper-case cost is 0.15 ms
(2.0%). This documents the overhead; it does not establish zero overhead on every
semantic workload. The ReleaseFast WASM artifact grows by 2.02%.

The separate binding adapter audit (raw data in git history, e958067) (historical reference)
compares these adapters with the completed core. All default output hashes and
WASM memory counters matched. WASM legacy-index/render median changes stayed
within 0.75%; three real-model raw native medians stayed within 1.01%. The mapped
synthetic native case measured +2.02% (0.078 ms); same-process DLL load/address
and allocator effects limit attribution of that difference. It remains disclosed
rather than treated as proof of zero overhead. The adapter adds 3.60% to the
ReleaseFast WASM artifact (5,860,763 to 6,071,878 bytes).

The STEP parser, compact reader and semantic value reader accept empty
aggregates containing whitespace or comments. The parser regression test
also checks nested aggregates and rejects missing arguments.
