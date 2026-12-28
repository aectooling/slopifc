# Selecting product geometry and clash sides

A product can have a physical body, a clearance volume and several alternate positions. Choose a representation when preparing geometry or when checking a source model for clashes. Existing calls keep the physical Body preference, the analytical FootPrint preference and the existing fallback rules.

## Python

```python
from slopifc import GeometryOptions

# Show the spaces that cupboards and other products need.
volumes = model.prepare_geometry(GeometryOptions(representation="Clearance"))

# Check the cupboard against the rest of the model.
report = model.detect_clashes([18], representation_a="Clearance")
for hit in report:
    print(hit.a.name, hit.b.name, hit.distance * 1000, "mm")

# Check moving arms against one another.
arms = model.detect_clashes(arm_ids, arm_ids,
                            representation_a="Clearance", representation_b="Clearance")

# Draw the bars present at one stage, or just the 1:20 bodies.
stage = model.prepare_geometry(GeometryOptions(representation="Stage 14"))
detail = GeometryOptions(representation="Body", target_scale=0.05)
with model.iter_geometry(detail) as batches:
    for batch in batches:
        print(batch.entities.express_ids)

# Compare two named contexts by EXPRESS ID.
check = model.detect_clashes(context_id_a=23, context_id_b=20)
```

| GeometryOptions | Clash side A | Clash side B | Match |
| --- | --- | --- | --- |
| `representation` | `representation_a` | `representation_b` | Whole root RepresentationIdentifier, ASCII case insensitive |
| `context_id` | `context_id_a` | `context_id_b` | Positive EXPRESS ID of the direct representation context |
| `target_scale` | `target_scale_a` | `target_scale_b` | Exact positive finite TargetScale of a geometric subcontext |

All supplied fields must match the same root. A context or scale alone includes all matching roles. Include `representation="Body"` to restrict these to bodies. An identifier alone selects every matching scale. A mapped root selects the contents of its map with the root's transformation, regardless of the source representation's identifier or scale.

An absent match skips that product on that side, including under strict diagnostics. A broken selected representation follows the usual failure and diagnostic policy. Neither case falls back to another representation. Selectors apply to occurrences already represented on products. They do not create occurrences from unreferenced type maps.

Physical openings and projections apply to the default geometry and to explicit selections that contain only Body roots on a host. Explicit hosts incorporate only feature Body roots that match the same context and scale constraints. A feature with no matching Body leaves the host unchanged. A linked projection's Clearance or other separately selected roots remain available on the projection itself. A context-only selection that mixes roles on the host keeps its authored geometry without host modifications.

Each side inherits any unspecified selector fields from the common `geometry=GeometryOptions(...)`. To request the default physical policy on B, omit selectors in the common options and specify only A. An explicit Body excludes Body-FallBack. Common product filters, scope, curve quality and preparation flags still apply. Each side is intersected with its set of IDs. An omitted set includes all eligible products and an empty set includes none.

Clashes keep the same model and product identity across preparations. A product cannot clash with itself. Findings retain canonical product order and one result per unordered product pair. The `excluded_pairs` counter measures candidate pairs rejected by relationship filters after bounding-box and side checks. Distinct preparations can count both A-to-B and B-to-A candidates for the same products. Self-pairs never increment this counter. The numeric `clearance` argument still checks gaps in metres independently of the chosen representation. For edited models, detection uses one snapshot of the committed revision and leaves the dirty state intact.

`geometry_report_a` and `geometry_report_b` expose the two preparation reports when diagnostics are enabled. Equal selections share a report. The existing `geometry_report` refers to the first preparation. A strict preparation error exposes the failed side's report on the exception. `opening_fallbacks` sums the preparations. Different selections may retain two meshes and two render frames simultaneously. The clash memory limit covers ingestion and detection. Preparation has its own limits.

## Native binding contract

Use the existing 64-byte `SlopIfcGeometryOptions` v1 for default selection. For explicit requests, initialize `SlopIfcGeometryOptionsV2` in `include/slopifc_geometry.h`, set `base.abi_version=2`, set `base.descriptor_size=sizeof(SlopIfcGeometryOptionsV2)` and pass `&options.base` to the existing preparation or iterator entry point. On 64-bit targets the layout is 104 bytes. The appended fields are selector flags at offset 64, zero reserved at 68, UTF-8 pointer at 72, byte length at 80, context ID at 88 and double scale at 96. Flags 1, 2 and 4 enable identifier, context and scale respectively. Zero unused fields. Explicit identifiers must be nonempty with no NUL. The iterator copies them before returning.

`slopifc_native_clash_detect_selected` in `include/slopifc_native.h` takes one open file, geometry options A, optional geometry options B, existing clash options, cancellation token, clash report output, geometry report outputs A and B, and optional opening fallback count. Both preparations borrow the same immutable source during this call. Pass null B to reuse A. Pass a v1 B for default physical geometry opposite explicit A. Separate options preserve independent product filters and origins. If geometry coverage should match the clash sets exactly, restrict the geometry options to the IDs of each side or their union for a shared preparation.

Keep the input buffers and token alive until return. Close every non-null geometry report even on failure. The owned clash report and geometry reports can outlive the source. The existing prepared-geometry clash entry continues to check the triangles it receives. Alternative roots require a source-backed call.
