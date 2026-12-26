# Owned geometry reports

Native and WASM geometry preparation keep reporting off by default. Reporting off
prepares exactly like `best_effort` but returns no report: it retains successful
parts and excludes products that fail final validation or their own work limits.
Enable `best_effort` to also observe coverage, or `strict` to reject incomplete
or fallback output. See [core coverage semantics](geometry-diagnostics.md).
The detail capacity defaults to zero (summary only); a positive capacity bounds
stored records without limiting counters. Reporting adds work; it is not free.
The [default-path performance audit](benchmarks/geometry-report-bindings/README.md)
records unchanged output/memory controls and the remaining synthetic mapped
cost, including unsuccessful optimization experiments.

## Version-2 contract

CLI `--geometry-report`, C ABI `slopifc_native_geometry_report_json`, the Python
dict, .NET `GeometryDiagnosticReport` and WASM `GeometryReport` use the **same
version-2 JSON shape**. The geometry ABI and binary descriptors remain version 1.
Every entity ID is a decimal string, preserving the full unsigned 64-bit range.

```json
{
  "version": 2,
  "mode": "best_effort",
  "failure": null,
  "failure_product_id": "0",
  "failure_item_id": "0",
  "observed_count": 1,
  "stored_count": 1,
  "truncated": false,
  "counts": {
    "attempted_products": 1,
    "exported_products": 1,
    "skipped_products": 0,
    "products": {"complete": 0, "partial": 1, "empty": 0, "unsupported": 0, "failed": 0},
    "reasons": {"dropped_topology": 1},
    "origins": {"model": 1, "engine": 0, "tolerance": 0, "unknown": 0},
    "fallback_products": 0,
    "occurrences": {
      "attempted_items": 10,
      "emitted_items": 10,
      "empty_items": 0,
      "unsupported_items": 0,
      "failed_items": 0,
      "partial_items": 10,
      "fallback_events": 0,
      "detail_overflow": 0,
      "reasons": {"dropped_topology": 10}
    }
  },
  "records": [{
    "product_id": "100", "item_id": "200", "source_id": "300", "sub_id": "400",
    "reason": "dropped_topology", "detail": "missing_reference", "origin": "model",
    "occurrences": 10
  }]
}
```

The abbreviated reason maps above show only nonzero entries; actual reports
include every reason, including zeros. `mode` is `best_effort` or `strict`.
`failure` is a reason string or null. It describes a whole-result failure;
best-effort product exclusions leave it null. Strict coverage rejection is also
an operation error; its `failure` may remain null or name the terminal rejection
chosen by the adapter/path. Check the operation status as well as this field.
Failure IDs identify the active product/first representation item when known,
and remain available even with record capacity zero. Counts describe observed
work, which can be incomplete after a fatal error.

`observed_count` counts distinct `(product_id, reason, detail)` keys.
For `invalid_geometry` / `non_planar_face` the key also includes `sub_id`,
the source solid. Its optional `max_deviation_metres` number gives the
[largest face deviation](geometry-diagnostics.md#warped-polygon-faces)
on that solid. Repeated maps of one solid still share a record per product.
`counts.reasons` counts distinct affected products per reason, and `origins`
counts distinct affected products per origin. A product can belong to multiple
reasons/origins. `fallback_products` counts products using any fallback.
`counts.products` outcomes and attempted/exported/skipped product counters retain
their previous meaning. Standalone records use product ID `0` as one unknown
product bucket without adding a selected-product outcome.

Records aggregate before applying the capacity, with one record per key.
`item_id` names the first representation item reached from that product,
`source_id` names its outermost `IfcRepresentationMap` or direct leaf, and
`sub_id` names an offending nested entity. Unknown IDs are `"0"`; product-level
records have item ID `"0"`. `occurrences` counts affected item/edge occurrences
in this product, retaining the first occurrence's IDs. Details and the pure
origin mapping are documented in the complete
[reason/detail reference](geometry-diagnostics.md#reasondetail-attribution-reference).
Cache hits preserve the same details and nested IDs.

### Migration from v1

| v1 | v2 |
| --- | --- |
| `counts.reasons[r]` (item/edge events) | `counts.occurrences.reasons[r]` |
| Flat `counts.*_items` | `counts.occurrences.*_items` |
| `counts.fallback_count` | `counts.occurrences.fallback_events` |
| Number of failures inferred from records/items | Use `counts.reasons[r]` for affected elements; use outcomes for failed/partial products. |
| One record per leaf/reason | One record per product/reason/detail (also per solid for `non_planar_face`), with `occurrences` and first IDs. |
| `record.item_id` always a leaf | It can be the outer mapped item; use `source_id` for the map or direct leaf and `sub_id` for the nested defect. |

Do not sum record occurrences to reconstruct a reason's occurrence counter:
several details can affect the same leaf. Do not infer affected-product totals
from a bounded record list. Reason/outcome counters stay exact when truncated;
origin counters describe the retained sparse causes. Four sparse slots prioritize
terminal/model causes before unknown, engine and tolerance.
`counts.occurrences.detail_overflow` counts item/edge events that lost any sparse
detail; cached replay preserves this signal. `truncated` also becomes true for
this overflow, even when all public records fit. Lost reasons remain unspecified
and do not add synthetic origin counts. The observed key count excludes lost
details. Clients should tolerate this additive occurrence counter; late final
validation deduplicates using product summaries independent of record capacity.

Python exposes `GeometryReport` and record/count `TypedDict` definitions in
`slopifc.geometry`, while returning ordinary owned dictionaries. .NET keeps the
count tree in `JsonElement` and adds `SourceId`, `SubId`, `Detail`, `Origin`,
`Occurrences`, `FailureProductId` and `FailureItemId` to its owned records.
WASM exports the `GeometryReport`, `GeometryDiagnosticRecord` and `GeometryOrigin`
types. Existing iterator limits/defaults remain: the WASM synchronous geometry
iterator exposes the same v2 shape with counters only; native/Python/.NET
iterators also support bounded records.

## Native and Python

`slopifc_native_geometry_prepare` takes mode `0/1/2`, detail capacity and an
explicit selected-ID flag in `SlopIfcGeometryOptions`, and has separate
geometry/report output pointers. Selected=0 means all products; selected=1 with count=0 means none. Selection is
applied before traversal and preserves dependencies. Both outputs start null.
Strict failure returns status 9 with no geometry and an owned report. Other
failures retain the report if its initial allocation succeeded. An allocation
failure creating the report returns ordinary OOM and a null report.

The report outlives the file and geometry. Call `slopifc_native_geometry_report_json`
to obtain borrowed UTF-8 bytes and `slopifc_native_geometry_report_close` exactly
once. JSON serialization is lazy; if it fails, the report remains owned and can
be queried again. Successful report reads preserve the preparation error text.
The Python library exports the same functions with the same statuses.

```python
from slopifc.geometry import GeometryOptions, GeometryError
try:
    geometry = model.prepare_geometry(GeometryOptions(
        diagnostics="strict", diagnostic_capacity=64))
    report = geometry.report
except GeometryError as error:
    report = error.report  # owned dictionary, including after model.close()
```

Python allocation errors remain `MemoryError` and carry `report` when available.
Native report handles are released after copying, including exception paths.

## .NET and WASM

.NET uses `GeometryOptions.Diagnostics = GeometryDiagnosticMode.Strict` (or
`BestEffort`) and `DiagnosticCapacity`. `IfcPreparedGeometry.Report` and copied
snapshots retain an owned `GeometryDiagnosticReport`. `IfcGeometryException.Report`
retains failed coverage. Cancellation remains `OperationCanceledException` with
the report in `Data["GeometryReport"]` when preparation reached the native call.

WASM uses `render: { diagnostics: 'strict', diagnosticCapacity: 64 }`.
Prepared models and owned snapshots expose `report`; failed preparation attaches
it to `IfcError.report` before closing the model. Worker snapshots and errors
carry the same data. The raw ABI configures reporting while open, serializes
before sealing, and only returns prebuilt bytes from its report getter. Reading
a report cannot grow sealed memory. Report allocation or serialization failures
remain fatal, and a serialization failure can make a report unavailable.

## CLI

```sh
zigcconvert convert model.ifc --output model.glb --geometry-report report.json --geometry-mode strict --diagnostic-capacity 64
```

Default CLI geometry exports retain supported partial output and print coverage
counts on stderr when parts are partial, unsupported or use a fallback. Failed
items/products and invalid geometry, including products excluded by final
validation or a work limit, still make the default conversion exit 3; this does
not turn validation failures into successful omissions. No detail records or
report file are allocated by this summary-only default.

`--geometry-report` enables explicit best effort unless `--geometry-mode strict`
is given. Explicit best effort may retain successful siblings beside failed
items; the JSON report records the losses. Diagnostic options require a report
path and a geometry output format. Strict
coverage failure exits 3 and still writes the report. Allocation and report I/O
failure exit 4. A report-write error is printed; if geometry also failed, its
original exit status takes precedence. Report files must differ from the input, main output and OBJ
material sidecar. A failed conversion writes no output file and leaves an existing
one as it was. Only a link or device given as the output is written directly.
Input/open failures can produce an empty coverage report; their original CLI
error remains authoritative because geometry was never traversed.

## Historical v1 target-model coverage inventory

These historical v1 occurrence counts predate per-product aggregation.
The initial [SHA-pinned inventory](benchmarks/geometry-diagnostics/target-model-inventory.json)
used the new report API with capacity 20,000; neither model truncated records.
`model_5_structure.ifc` omitted 10,206 `IFCSWEPTDISKSOLID` leaves and four unsupported
booleans; 719 of 1,097 products export completely and 378 are unsupported.
`model_126.ifc` omitted 72 swept-disk leaves and reported 1,014 partial topology
leaves: 672 complete, 288 partial, 21 empty and 72 unsupported products.
This confirmed 10,278 actual omitted swept-disk occurrences, selecting swept disks
as the next geometry family to implement. The first model uses composite-curve
directrices; the second uses indexed polycurves. Radius, trimming and curve
parameter semantics need explicit handling before claiming complete coverage.
The [straight swept-disk slice](swept-disk-geometry.md) now recovers 9,986 of those
occurrences, with contradictory closure declarations explicitly counted as partial.

Reproduce counts and classify full-ID records without changing the source model:

```python
from collections import Counter
import slopifc
with slopifc.open(path) as model:
    result = model.prepare_geometry(slopifc.GeometryOptions(
        diagnostics="best_effort", diagnostic_capacity=20000,
        subtract_openings=False))
    print(result.report["counts"], result.report["truncated"])
    print(Counter(model.by_id(int(r["item_id"])).is_a()
                  for r in result.report["records"]
                  if r["reason"] == "unsupported_item"))
```

`absent_representation` records retain `origin: "unknown"` for enum compatibility,
but do not contribute to `counts.origins`: aggregate products without a direct
representation are not faults. Viewer consumers need no new `"none"` origin.
