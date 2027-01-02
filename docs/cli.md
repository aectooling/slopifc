# CLI (`slopifc`)

On Windows, the separate slopifc-authoring bundle also ships a
`slopifc.exe`. If both are on your PATH, run `Get-Command slopifc -All`
in PowerShell to check which one runs first. Use `.\zig-out\bin\slopifc.exe`
from this checkout to select the IFC tools explicitly.

Build the dependency-free CLI and library:

```bash
zig build
./zig-out/bin/slopifc version            # prints slopifc 0.5.0
./zig-out/bin/slopifc parse   testdata/rich.ifc
./zig-out/bin/slopifc schema-entities testdata/rich.ifc
./zig-out/bin/slopifc schema-check --profile ifc-instance-v1 testdata/rich.ifc
./zig-out/bin/slopifc schema-check --profile ifc-instance-v1 --json testdata/rich.ifc
./zig-out/bin/slopifc step-roundtrip testdata/rich.ifc
./zig-out/bin/slopifc convert testdata/rich.ifc --output rich.json
# Geometry scope (OBJ / STEP / DXF / GLB): building (default), analytical, void
./zig-out/bin/slopifc convert testdata/wall_with_opening.ifc \
    --output wall.obj --geometry-scope building
./zig-out/bin/slopifc convert testdata/wall_with_opening.ifc \
    --output openings.obj --geometry-scope void
python3 -m codegen --schema IFC4 --output src/slopifc/schema/ifc4.zig  # regen
```

`parse` checks syntax. `schema-entities` binds the exact declared schema and
checks only entity names and inheritance. `schema-check` runs the named bounded
validation profile; it prints `OK` only for a complete `valid` report. The
current generated metadata coverage is incomplete, so a file with no detected
instance error is reported as `indeterminate`, not conformant. See the
[parser contract](./parser-contract.md) for supported schemas and stable exit
statuses.

## Exit statuses

| Status | Meaning |
|---|---|
| 0 | Success |
| 1 | Invalid arguments |
| 2 | Parse failure, including duplicate record IDs (`DuplicateId`) and unresolved references (`UnknownRef`) |
| 3 | Geometry failure, including `NoGeometryToExport` when a GLB/STEP export has no geometry to write |
| 4 | I/O or operational failure, such as a missing file or allocation failure |
| 5 | Schema binding failure |
| 6 | `schema-check` found the file invalid |
| 7 | `schema-check` result is indeterminate |
| 8 | `edit`, `create`, `compare` or `session`: an operation was refused (structured error on stderr, or in the session line). `edit` and `create` install nothing; a `session` keeps outputs its earlier `save` steps installed (see `session` below) |
| 9 | The output was not installed: publication failed before replacement (`destination_exists`, `destination_changed`, `invalid_destination_path`, `destination_in_use`, ...) |

`parse` writes failures to stderr as `parse error: <Name>: <description>` and
writes nothing to stdout. It does not report a byte offset; `schema-check
--json` returns located parse diagnostics.

Geometry exports apply different success policies with and without
`--geometry-report`. Without a report, failed items or invalid geometry return
status 3 after writing the rest of the model. Explicit best effort
returns 0 for product-local exclusions, including OBJ/DXF/STEP coordinate
refusals, and records them in the report. Valid siblings are preserved;
`failure: null` means no whole-result failure, not complete product coverage.
Strict sets `failure` and rejects incomplete coverage without replacing existing
outputs. The diagnostic report is still written on refusal.

Every conversion writes to a temporary file in the destination directory and
installs it when the export is complete, so one that stops with an error leaves
an existing output as it was. It needs permission to create and rename files
there, and a target that no other program holds open. Stopping it with Ctrl+C can
leave the temporary file behind. Existing geometry and material outputs must be
writable. Other hard links keep pointing to the previous contents. An output that
is a link or device is written directly, except in strict mode, which refuses it.

With or without a report, a conversion that leaves out products prints
`convert: warning: N of M products with a body are missing from the output` to
stderr. M does not include products that openings cut away entirely.

For OBJ, the CLI moves the old MTL to a sibling named
`slopifc-<16 hex digits>.mtl.bak`, installs the new MTL and rolls it back if
replacing the OBJ fails. A crash between renames can leave the MTL missing or
out of sync with the OBJ. Check the backup for the previous material library
before retrying. Whole-result failures still return nonzero. In particular,
GLB/STEP with no geometry to write return status 3 even in best effort.
See [geometry report bindings](./geometry-report-bindings.md).

`version` accepts no arguments; `parse`, `step-roundtrip`, and
`schema-entities` accept exactly one input. Extra or unrecognized arguments
return status 1. For an input filename beginning with `-`, use `--` before the
path with these single-input commands and `schema-check`, or prefix the path
with `./` when using `convert`.

`schema-check --json` writes one JSON object to stdout for parse errors, schema
binding errors, and validation reports, with the same exit statuses as text
mode. Argument errors and operational failures such as an unreadable file or
allocation failure do not produce a report. Text output remains the default.
The JSON object has `format_version: 1`, `phase` (`parse`, `bind`, or `validate`),
`profile`, `schema_release`, `verdict`, diagnostic counts, `truncated`, and
`diagnostics`. Parse/bind failures have a null `verdict` and `schema_release`.
Diagnostics include numeric `code`, symbolic `name`, phase, severity, location,
schema/rule information, and message; unavailable fields are null. `instance_id`
is a decimal string to preserve all 64-bit IDs in JavaScript. The shared Zig
writers are `validator.writeReportJson` and `validator.writeFailureJson`.

Verified on `testdata/rich.ifc` (16-instance test building):

| Format | Size | Notes |
|---|---|---|
| JSON  | 4.3 KB | `metadata`, `groups` (project/site/building/storey/units/contexts/elements/relationships), `typeCounts`, and `entities` arguments with refs/enums/derived markers |
| OBJ   | 0.8 KB | compact export diagnostics + pure-Zig `v`/`vn`/`f` meshes for each product |
| STEP  | varies | faceted/analytic B-Rep (`FACETED_BREP` or `MANIFOLD_SOLID_BREP`), falling back to AP242 `TRIANGULATED_SURFACE_SET`; preserves IFC identity, exact-type layers, and resolved diffuse colors |
| DXF   | 1.2 KB | DXF R12 ASCII with POLYLINE polyface meshes, canonical IFC layers, material colors |

The CLI's JSON uses numeric IDs and integer values; JavaScript `JSON.parse` may
round integers outside its safe range. Zig callers that need exact integer values
can use `slopifc.serializers.json.writeWithOptions` with `.exact_integers_v2`, which writes
IDs and references as decimal strings and tags integer arguments. Complex STEP
instance bodies are not represented as argument trees in either format.

## Editing: `edit`, `create` and `session`

The editing commands drive the native edit session in-process, through the same
Zig functions that back the C ABI (the
[M5 design](plans/ifc-write-edit-m5/bindings.md#cli)).

```bash
slopifc edit input.ifc --spec edits.json --output patched.ifc
slopifc edit input.ifc --spec properties.csv --output patched.ifc
slopifc edit input.ifc --spec edits.json --in-place
slopifc create --schema IFC4 --spec author.json --output new.ifc
slopifc session input.ifc --spec history.json
```

JSON v1 specs are `{"version": 1, "operations": [...]}`. Each operation is
named by `op`, using the CLI column of the parity matrix (`set_attribute`,
`set_property`, `add_property_set`, `delete`, `remove_product`, `undo`,
`diff`, `save`, ...). It takes TS-shaped request fields, for example
`{"op":"set_attribute","target":"9","name":"Name","value":{"kind":"string","value":"Exterior"}}`.
Values use the TS `EditValue` kinds. 64-bit IDs and integers may be decimal
strings. Unknown fields are refused before the operation runs. That covers
the operation itself, its `options`, builder `columns`, and nested requests
and rows such as `request`, `edits` rows, `ownerHistory` and `spatial`, as
well as values.

`create_typed` rows, bootstrap and builder results name IDs with `"as"`.
Later operations refer to them as `"$name"`. Bootstrap aliases are
`$project`, `$bodyContext`, `$storey`, and so on. Builders
(`add_triangle_meshes`, `add_swept_solids`, `add_products`,
`add_mapped_items`, `add_analytic_breps`) take their TS columns as JSON arrays.
`add_storeys` takes a building ID and a `storeys` array of `{ "name", "elevation" }`
rows. Elevations are building-local Z offsets in project units. A row can
include `"as": "upper"` for use as `"$upper"` in later operations. Use product
kind `8` to create an `IfcSpace` aggregated under its storey. Set `LongName`
with `set_attribute`. IFC2X3 requires `ownerHistory` for both operations.

IDs and integers are strict decimals: ASCII digits only, with a leading `-`
allowed only for signed integer values. `+9`, `0_9` and padded values are
refused.

CSV v1 has the exact header
`op,expressID,attribute,pset,property,value_kind,value,value_type,scope`.
`edit` and `session` read CSV when the spec ends in `.csv` or with
`--format csv`.

- CSV supports exactly three operations: `set_attribute`, `set_property` and
  `delete`. Consecutive `delete` rows form one delete. Any other `op` is
  refused; use a JSON spec for those.
- Values are scalar `EditValue` kinds only.
- A field that doesn't belong to the row's operation is refused.
- For `set_property`, a `value_type` is an explicit wrapper conversion
  (`convert: true`).
- Quoted fields may contain commas and doubled quotes (`""`), but not line
  breaks. Rows are split on newlines before quotes are parsed, so a quoted
  field with an embedded newline is refused as malformed quoting.

`edit` and `create`:

- Consecutive property and named operations run as one staged native
  transaction. Edit ABI v1 can't stage the other operations (deletes,
  safe-delete helpers, builders, membership changes) with them, so each of
  those publishes a new revision in memory, in order. Within a batch, an
  `expectedRevision` therefore refers to the intermediate in-memory revision
  at that point, and `results` can carry several revisions.
- The output file is installed once, after every operation succeeds, so a
  refusal (status 8) installs nothing. The intermediate in-memory revisions
  are never written.
- Publication streams into a temporary beside the resolved destination and
  renames it atomically. `--no-replace` refuses an existing destination
  atomically.
- An `--output` that resolves to the input is refused unless `--in-place` is
  given. `--in-place` also requires the input to be unchanged since it was
  opened (identity and SHA-256).
- `edit` and `create` refuse to overwrite their `--spec` file.
- `--dry-run` runs every operation and prints the summary and diff counts
  without installing anything.
- A native `create` that fails, for example on an invalid `--timestamp`,
  exits 8 with the structured error on stderr.
- Known limit: the input-alias check runs before publication, as a separate
  step. If the output path is replaced by a link to the input in between, the
  check doesn't see it. The publisher's temporary-and-rename install then
  replaces that link rather than writing through it.
- The spec is read whole into memory (up to 1 GiB) rather than streamed.

`session` writes one JSON line per operation in source order:
`{"index", "op", "ok" | "error", "revision"}`. `save` writes a file and marks
the model saved. `save_buffered` can name its receipt with `"as"`. That alias
is scoped to the invocation, and `mark_saved` and `release_save` use it. `end`
closes the model.

A session is not a transaction. It is the step-by-step TS session surface,
for history, inspection and receipt workflows. For all-or-nothing output, use
`edit` or `create`.

- Each operation takes effect at its step. A `save` step publishes the model
  as it is at that point and installs its output immediately. A later failure
  doesn't undo it.
- By default the session stops at the first failure. No later operation runs,
  so no `save` after the failure installs anything. Outputs installed by
  earlier `save` steps stay installed.
- With `--keep-going`, the session records the failure and runs every later
  operation, including `save`. A later save publishes the model without the
  refused operation's changes. This mode is meant for replays and
  diagnostics.
- A malformed step (status 1, `invalid spec: operation <i>: ...`) or an
  operational error (such as status 4) stops the session, even with
  `--keep-going`. Spec errors are found when their step runs, so earlier
  steps, including saves, have already taken effect.
- The exit status is 0 only if every operation succeeded. Otherwise it is the
  status of the first failure: 8 to 11 for a refusal, 1 for a malformed step,
  or the operational status. A later spec error never replaces an earlier
  refusal's status. So a nonzero status doesn't mean nothing was installed. On failure, `session` also writes one summary line to
  stderr:
  `{"operation": <first failed index>, "error": {...}, "installed": [...]}`.
  For a malformed step the error is `{"code": "invalid_spec", "reason"}`.
  `installed` lists every `save` step that installed an output, with its
  `operation`, `resolvedPath` and `revision`. A save that ran after the first
  failure (`--keep-going`) is marked `"afterFailure": true`.

## Compare

```sh
slopifc compare before.ifc after.ifc --page products --rows 50 --all
slopifc compare source.ifc --after-spec edits.json --page entries
slopifc compare before.ifc after.ifc --value to 110 2 --offset 0 --length 4096
```

`compare` writes the Compare v1 summary as one JSON line, followed by
the requested detail or product pages. `--all` follows cursors in the
same process. `--value` writes a bounded verbatim STEP chunk to stdout.
Express IDs and revisions use decimal strings. `--content --rows 2`
writes the deterministic summary and both page sequences with endpoint
identity, execution counters and cursors omitted.

`--before-spec` and `--after-spec` apply ordinary JSON or CSV edit specs in
memory. Omit the second path with `--after-spec` to compare a model with
its own edits. If both specs use the same input path, the two edited
views share the frozen base. `--fast-path-off` forces the full Compare
path. `--mode guid_only` selects the cross-schema identity comparison.
`--request request.json` accepts `version`, `mode`, `categories`,
`geometryToleranceMetres`, `fastPathOff` and `limits` from the
[Compare contract](plans/ifc-write-edit-m7/c3-contract.md).

With `relationships` enabled, the `Material` membership compares each
product's effective assignment. A direct assignment takes precedence over
the material of its assigned type. Each affected occurrence gets one
membership entry. With `attributes` enabled, the material relationship
keeps its own detail, including edits to attached material properties.

The `attributes` category also follows declared coordinate operations from
`IfcProject.RepresentationContexts`. An edit to a map parameter or target
CRS appears on the project with the source attribute and its old and new
values. Adding or removing an operation shows the operation record. These
checks compare declarations without reprojecting local product coordinates.
The geometry tolerance applies to local geometry. Map parameters are
compared by value, so equivalent STEP real spellings are quiet.

In `session`, `retain_point` takes an optional `name` and
`expectedRevision`, and `release_point` takes a `name` or `stamp`.
`points` lists the current, original, saved and explicit points.
The `compare` operation accepts `from` and `to` selectors and an optional
`request`. Selectors are `"original"`, `"saved"`, `"current"`,
`{"name":"checkpoint"}` or `{"revision":"12","storage":"0"}`. Use
`{"at":"saved","expected":{"revision":"12","storage":"0"}}` to require an
exact stamp for an alias.
Name the result with `"as":"report"` to use `compare_page` later.
`compare_page` accepts `report`, `page`, `rows` and the v1 filters.
Use `"next":true` with the same filters to continue, or pass a copied
`cursor`. Use `"cursorFrom":"report"` to pass a named report's current
continuation, which the job still validates. The report keeps its exact
views until the session ends or either source closes.

## IFC transforms

```sh
slopifc extract input.ifc --product 726 --output selected.ifc
slopifc extract input.ifc --spatial-branch 12 --output floor.ifc
slopifc strip input.ifc --geometry --properties --output stripped.ifc
slopifc merge target.ifc donor.ifc --output federation.ifc
```

Repeat `--product` and `--spatial-branch` to select multiple IDs. `--product`
accepts `IfcProduct` IDs as well as `IfcGroup` IDs (including `IfcSystem`,
`IfcDistributionSystem`, `IfcDistributionCircuit`, `IfcBuiltSystem` and
`IfcZone`, expanding grouped members recursively).

### What `extract` preserves, trims, and omits

- **Preserved with every extract:** `IfcProject`, required spatial ancestry,
  project units, retained representation contexts, and every
  `IfcCoordinateOperation` (`IfcMapConversion`, `IfcMapConversionScaled`,
  `IfcRigidOperation`) attached to a retained context along with its
  `TargetCRS` (such as `IfcProjectedCRS`).
- **Expanded with retained products:** host openings and features
  (`IfcRelVoidsElement`, `IfcRelProjectsElement`, `IfcRelAdheresToElement`),
  openings filled by retained fills (`IfcRelFillsElement`), and ports attached
  to retained elements (`IfcRelNests` for `IfcPort`/`IfcDistributionPort` in
  IFC4/4X3 and `IfcRelConnectsPortToElement` in IFC2X3).
- **Retained and trimmed to kept members:** spatial/decomposition relations
  (`IfcRelAggregates`, `IfcRelNests`, `IfcRelContainedInSpatialStructure`),
  types (`IfcRelDefinesByType`), property sets and templates
  (`IfcRelDefinesByProperties`, `IfcRelDefinesByTemplate`), materials,
  classifications, documents, libraries, approvals, constraints
  (`IfcRelAssociates*`), and groups/systems/circuits/zones
  (`IfcRelAssignsToGroup`, `IfcRelAssignsToGroupByFactor`).
- **Retained when required endpoints are kept:** connectivity, boundary,
  referencing, and structural relationships (`IfcRelConnectsPorts`,
  `IfcRelConnectsElements`, `IfcRelConnectsPathElements`,
  `IfcRelConnectsWithRealizingElements`, `IfcRelSpaceBoundary` 1st/2nd level,
  `IfcRelServicesBuildings`, `IfcRelReferencedInSpatialStructure`,
  `IfcRelAssignsToProduct`, `IfcRelConnectsStructuralMember`,
  `IfcRelConnectsWithEccentricity`, `IfcRelConnectsStructuralActivity`,
  `IfcRelConnectsStructuralElement`, `IfcRelCoversBldgElements`,
  `IfcRelCoversSpaces`, `IfcRelFlowControlElements`, `IfcRelDefinesByObject`,
  `IfcRelPositions`, `IfcRelInterferesElements`, `IfcRelDeclares`). Member
  lists are trimmed to retained entities and excluded optional references
  (such as `IfcRelConnectsPorts.RealizingElement` or boundary
  `ParentBoundary`/`CorrespondingBoundary`) are cleared to `$` so the output
  has no dangling references.
- **Omitted and reported:** any relationship attached to a retained entity that
  is dropped — either because a required peer endpoint was excluded
  (`excluded_endpoint`) or because the relationship type is not preserved by
  `extract` (`unsupported_relationship`, such as `IfcRelAssignsToActor`,
  `IfcRelAssignsToProcess`, or `IfcRelSequence`) — is reported in the plan's
  `omissions` array and `summary.omitted_relationships` count (printed by
  `--dry-run` and exposed on the native/WASM transform plan).

For `strip`,
select either profile or both. Merge requires compatible schema, encoding,
units and coordinate contexts. It keeps the target header and project and
joins compatible shared spatial anchors. Georeferenced merges require matching
coordinate operations: the same origin, rotation, and scale, not only the same
map/CRS. Project unit lists may differ in length as long as no assigned
`UnitType` contradicts; the merged `IfcUnitAssignment` contains the union of
both files' assigned units. Explicit units and their derived or conversion
dependencies can match even when only one project assigns them, or neither
does. Merge compares their subtypes, values and bindings independently of
statement order. An explicit unit becomes a project default only if at least
one input project assigns it.
For `IfcConversionBasedUnitWithOffset`, merge compares the scale and origin
after converting to SI. For example, a conversion from kelvin with factor
1 and offset −273.15 matches Celsius. Merge leaves implicit readings unchanged.
Merge refuses with `incompatible_units` (naming the
conflicting `UnitType` in `role`) when both files assign incompatible units for
the same `UnitType`, or when one file omits a `UnitType` assigned by the other
while using a measure or quantity of that type without an explicit unit.
An `IfcTableRow` cell uses the unit of the corresponding `IfcTableColumn`.
If any table sharing that row omits the column or its unit, merge checks the
cell against project units. To regenerate colliding donor GlobalIds, supply
`--regenerate-donor-conflicts --entropy HEX` with 32 hex digits.

Merge reuses equivalent `IfcPropertyEnumeration` and `IfcApplication` records
with matching UNIQUE keys. If same-name enumerations have explicit units
whose bindings cannot be preserved, merge reports `duplicate_unique` even
when the units have the same scale.

Merge also reuses structurally equivalent records without a `GlobalId`,
including `IfcColourRgb`, `IfcSurfaceStyle` (with its shading, rendering,
lighting, refraction, and texture elements), `IfcPresentationStyleAssignment`,
and `IfcMaterial` (and composite material sets and usages) when their attached
`IfcMaterialProperties` and `IfcMaterialDefinitionRepresentation` also match.
Named styles can match whether they share identical colours, shading and
unmapped textures or use separate copies. Texture lists retain their order
and distinguish repeated references from separate images with equal values.
Layers, profiles, constituents and material lists
can likewise refer to separate copies of equivalent materials. Usages can
match through equivalent sets, including both ends of a tapered profile.
Merge preserves list order and keeps the target's existing palette and
material assemblies intact.
Where any value, colour, or attached property differs, both records stay
separate. Merge checks whether each attachment owns its descendants or
refers to a record already matched to the same target. For example, a
material property shared with a wall's property set stays attached to both.
Styles on profile curves and texture transforms, property dependencies,
texture generators and layer assignments also stay with their objects.
Merge keeps cyclic or overly deep property graphs separate. Values compare
after STEP decoding. For the same
`ApplicationIdentifier` and `Version`, merge can reuse an application even if
its English locale suffix or developer name differs. The product name must
agree after removing `(ENG)` or `(ENU)`. Differing developer names are allowed
for name-only organizations. The report names those differences.

The mapping's `metadata_fields` gives paths to differences in the retained
row and its dependencies, including numeric spellings, string encodings,
and reference sharing that changes within or across mappings or with a
retained donor row. `metadata_fields_truncated` marks incomplete traversal
or reports that reach a field limit. An incomplete walk can also flag another
mapping that shares the affected references. Retained donor rows keep their own
developer references. The report names changes in application developer
sharing and affiliations under `ApplicationDeveloper`, including
`Engages`, `Relates`, and `IsRelatedBy`. Duplicate keys within either input
and incompatible records across inputs refuse the plan.

Use `--dry-run` in place of `--output` to print the preflight as JSON. A
refused plan exits 8 and reports the conflicting IDs and role as JSON on
stderr. Conflict reports label the sides of both IDs when a holder exists.
A planning allocation failure exits 4. `ResourceLimit` exits 2. The merge policy
includes `regenerate_donor_conflicts`, and mappings for pruned donor rows
have kind `pruned` and target ID 0. Successful
delivery writes a new file atomically and prints its byte count and
BLAKE2s-256 digest. An existing destination causes exit 9.

## Repairing geometry in a separate IFC file

```sh
slopifc repair-geometry model.ifc -o repaired.ifc
slopifc convert repaired.ifc -o checked.glb --geometry-report checked.json
slopifc convert repaired.ifc -o delivery.glb
```

Use this opt-in pass when the geometry diagnostics point to an exporter
defect. Start with the original IFC. Keep it for comparison. The command
requires a new destination, writes atomically and prints the kinds of edits
it made. It refuses the input path (exit 1) and existing files (exit 9).
The report command allows best-effort geometry. The final command above
checks ordinary conversion without that option. For a stricter check use
`--geometry-mode strict`.

This pass includes the face splitting below and can change the modeled
shape. Review the affected solids, openings, and quantities before relying
on the result.

For `opening_no_intersection`, check whether the opening is separated
from its host, just touches it or sits inside an existing void. The
[opening audit](../bench/review/2027-01-01/OPENINGS.md) uses IfcOpenShell
to check the host and its openings together without editing either file.

- A warped indexed polygon can split into the same oriented triangles
  used by the exporter. They reference the existing points and repeat the
  original face colour. For a face with holes, the triangles must preserve
  each directed boundary, pair all interior edges and clear the model
  precision. Shared faces, uncertain uses and conflicting diagonals can
  prevent the whole set from being split.
- A swept-disk rail whose final segment incorrectly claims a continuous
  join to its start can be marked open. The trims must account for all
  segments. The repair leaves the points, trims and sweep unchanged and
  refuses shared segments and ambiguous near-closures.
- For a warped face with holes or a hole touching the perimeter, the
  triangulation must preserve directed boundaries, hole orientation and
  the projected area. A contact may subdivide the neighbouring face.
  A folded tip can be trimmed within a micrometre when the edge counts
  confirm the fold. An open shell can lose a fully collinear face.
- A loop can lose repeated corners or a stretch that doubles back on
  itself. A closed shell can drop a face reduced to two points when
  distinct point records coincide in the shell's collapsed faces and
  both uses of the surviving edge still pair up. In an open shell, a
  planar face that crosses itself once can split into two faces. The
  same crossing point is inserted into adjoining faces.
- For a mirror written with a negative uniform scale and three explicit
  right-handed orthonormal axes, the repair negates all three axes and
  makes the scale positive. The transform stays the same. It copies any
  direction another record uses.
- A crossed face boundary can lose a narrow reversed lobe, or a hole
  crossing the perimeter can become a notch. The area change is limited
  to 1% of the smallest changed bound and the mean width to 1 mm.
  Where the opening cuts the face into separate pieces, the repair
  keeps each piece.
- When both ends of a prism have the same figure-eight outline, the
  repair can split the prism into two parts along the crossing. Check
  that both parts belong in the model. The repair skips ambiguous
  crossings, equally sized lobes and narrow overshoots.
- An open, single-face ceiling can contain two disjoint regions written
  as one face with a hole. The repair can separate them if both loops
  face the same way and the declared net area confirms their sum. It
  keeps the indexed colour on both faces.
- If a simple extrusion profile ends with several exact copies of its
  first point, the repair closes it once using the original point ID.
  It skips shared curves and profiles used by tapered solids or lofts.
- A composite curve can have circular or elliptical radii left in feet.
  The repair requires a line as a reference and a match at every join
  after conversion. It skips a curve if another record uses one of its arcs.
- A rectangular opening and its filling, or a swept host cut by other
  sweeps, can move to an adjacent plane within the local rounding limit.
  An axis-aligned rectangular cutter that already opens through another
  side can extend to the host surface by at most 100 nm. Its far end
  stays fixed. Inspect these notches if thin covers are intentional.
- A thin triangle and its neighbour can exchange their diagonal in a
  faceted B-rep or triangulated polygonal face set. The two sides of a
  finely divided crease can extend to the same existing sample. A redundant
  indexed triangle can be removed when its tip is private and its base
  already joins two sound faces. Indexed colours, textures or shared face
  records can prevent a correction. The skipped-set count covers eligible
  triangulated sets where a thin face could not be corrected safely.
- On a surface model, two neighbouring polygons can shed matching
  collinear samples along a common edge. If the resulting strip ends in
  a tiny edge shared with a triangle, the repair can contract the edge
  to one endpoint and remove the triangle from the face set. Both vertex
  neighbourhoods must form closed fans. The edge must be at most 0.2 µm
  and at most one thirty-second of the declared precision.
- For an invalid advanced B-rep, the repair can separate merged points,
  adjust vertices and spline trims against their supporting surfaces,
  or realign lines. A rounded extrusion with a collapsed thin end can
  regain the missing face using its cap planes and cylindrical sides.
  The replacement keeps the representation item ID and its styles.
  The original shell records remain in the file. The geometry reader
  checks the candidate at default and finer sampling before it is written.
- The command also rewrites some advanced solids that slopifc can already
  read. Other readers can miss holes when an exporter splits the loops of
  a plane or cylinder across adjacent faces. The repair writes the single
  face and outer boundary identified by the strict reader. The closed shell
  stops referencing the extra faces, whose records remain in the file.
- On a bend, the command can express a trimmed circle as a bounded rational
  spline and insert knots in a transition edge without changing its path.
  A reader can generate more triangles from this representation. On joined
  faces, a cubic intersection with repeated controls can be refitted to
  both cylinders with more even spacing. This can move the trim within the
  repair limit of 1 mm. Shared records can prevent a correction, including
  when another item references a parent face. The reported advanced B-rep
  record count includes these changes.

Ordinary conversion can also choose better diagonals within one polygon
or extrusion cap while keeping its outline. A `render_sliver` diagnostic
means a thin triangle still collapsed or reversed during float32 export
or placement. Check the product IDs in the report before delivery.

A successful rewrite can still contain unsupported geometry, open shells,
or diagnostics. An input with no eligible changes is copied unchanged.
For a narrower operation that retains all point coordinates, use
`repair-faces`.

## Repairing warped faces

```sh
slopifc repair-faces model.ifc -o triangulated.ifc
slopifc convert triangulated.ifc -o checked.glb --geometry-report checked.json
```

Use this opt-in command when a fold is intentional and should be represented
by triangles. Choose a new output path. The CLI refuses the input path (exit 1)
and an existing destination (exit 9). It writes a complete file even when it
finds no eligible faces. The split count describes edits, not model validity.
Check the remaining geometry diagnostics separately.

The repair targets single-bound `IfcFace` polygons in closed shells of
`IfcFacetedBrep`. It retains original point coordinates, winding and existing
IDs. A split edits the original loop, adds new triangles with fresh IDs and
updates each participating shell. Bytes outside the edited argument lists
are copied unchanged. The procedure skips faces with holes, crossed or
touching edges, more than 512 corners, styles on the face, shared loops or
bounds, and diagonals that would duplicate an edge. A shared face is eligible
only if every reference comes from a checked shell. Polygonal face sets and
B-reps with voids are outside this command's scope.

To avoid rewriting a face based on an unrelated fine context, the threshold
is the coarsest positive precision declared in a 3D context, or `1e-5` project
units if none is available. This can leave a face that exceeds its own
context's finer precision. See [warped polygon faces](geometry-diagnostics.md#warped-polygon-faces)
for how conversion reports those cases.

## `convert` flags

`convert <in.ifc> --output <out.<ext>> [flags]` parses an IFC/STEP file and
writes it in the format implied by the `--output` extension. Flags:

| Flag | Applies to | Description |
|---|---|---|
| `--output <path>` / `-o <path>` | all | **Required.** Destination file; its extension selects the format (`.ifc`, `.json`, `.obj`, `.step`, `.stp`, `.dxf`, `.glb`). |
| `--geometry-scope <scope>` | OBJ / STEP / DXF / GLB | Choose `building` (default), `analytical` (`IfcSpace`, `IfcSpatialZone` and `IfcExternalSpatialElement`, preferring footprints), or `void` (`IfcOpeningElement` debug geometry). Comma-separated combos are allowed, e.g. `building,void`. A non-default scope is appended to the output stem (e.g. `wall.obj` + `--geometry-scope void` → `wall.void.obj`). |

## Product selection

For IFC4X2, geometry selection recognizes bridge products and bearings and
excludes type templates. GLB uses the original Express IDs and names.
This limited geometry support does not register IFC4X2 for schema validation,
typed queries or public native geometry descriptors.

Geometry exports accept `--product-ids 100,4294967396` to emit only those scoped
products. Repeated flags combine their IDs. Omit the flag for full output; an
empty value selects no products. Duplicate, missing and non-product IDs never
broaden the selection. Output follows source order. Openings, placements,
materials, units and mapped representations still resolve against the complete
file. Explicit selection disables standalone-solid fallback. OBJ/DXF can return
empty output; STEP/GLB retain their explicit no-geometry error. IFC/JSON reject
the flag because these conversions preserve the complete input records.

## Export memory and delivery

The CLI reads the complete IFC and builds indexes, even for a small selection.
IFC and JSON write records incrementally. GLB retains the prepared render data
and its JSON metadata while streaming the binary payload.

Best-effort OBJ and DXF write products in source order. On native targets
one batch can be written while the next is prepared. Each batch has up to
256 products and stops assigning new work when completed mesh arrays reach
6 MiB. Single-threaded WebAssembly prepares one batch at a time with targets
of 16 products and 2 MiB. Products already in progress can exceed these
targets. The file, indexes, mapped geometry caches, material and normal
tables, output buffers and temporary geometry are additional costs.

OBJ, DXF and STEP can share a cached mesh across placements within one
conversion. A placement that needs topology repair gets a private copy.
Each preparation worker reuses up to 1 MiB of scratch between products.
Faceted STEP reuses up to 512 KiB of scratch between solids and releases
stored face boundaries as it writes each solid. Larger inputs can require
more temporary memory while a product or solid is in progress.

Native OBJ, DXF and STEP scale geometry worker counts with selection size.
Set `SLOPIFC_OBJ_THREADS=4` in the process environment to limit each stage
to four workers, or use `1` for serial preparation and formatting.
Best-effort OBJ and DXF cap preparation at eight workers. Large exports
can use an additional formatting pool with up to six workers for OBJ
and four for polyface DXF or tessellated STEP. Oversized groups write
directly in order. The setting does not limit file parsing, total process
threads or total memory.

For staged OBJ files the CLI can write one half of its 512 KiB output
buffer while filling the other. It waits for the last write before
publishing the OBJ and MTL. Direct streams and exports with
`SLOPIFC_OBJ_THREADS=1` write synchronously.

Strict OBJ and DXF keep all selected meshes for preflight. STEP keeps them
for representation checks and possible fallback. All three formats reuse
diagnostic storage in batches. For summary counts without retained issue
records, use `--geometry-report report.json --diagnostic-capacity 0`.

Regular files, including diagnostic reports, are staged before replacement.
The report is published separately from the model. A report write failure
can therefore follow a successful model export. Best-effort output to links
or devices is direct and can contain a prefix after a write error.

## GLB export

```bash
./zig-out/bin/slopifc convert model.ifc --output model.glb
```

GLB uses the shared render preparation and writes glTF 2.0 binary data in metres,
with +Y up. A root matrix maps IFC `(x,y,z)` to glTF `(x,z,-y)` and restores the
rebased model origin. Preparation prefers rebasing and retries final placement
in model coordinates if that frame fails validation. This restores model
coordinates without applying a geographic CRS or map conversion. Large world
coordinates may still lose precision in consumers that use single-precision
transforms.

Triangulated face sets weld matching coordinates as they are read. This
avoids copying the entire point list into a second coordinate buffer.
GLB preparation keeps packed positions until shading. If the normal cache
would exceed the shading budget, the exporter recomputes face normals on
demand. As each mesh of at least 64 triangles arrives, the exporter checks
whether it can reuse an earlier upload. The positions in metres and the
ordered, local triangle indices must match exactly. Products keep their
IDs, placements, materials, and independent geometry checks. Final GLB
storage also shares identical positions, normals and local indices across
items or materials. Mesh primitives reference resolved RGBA materials,
with `BLEND` for transparency, metallic factor 0 and roughness 1.
Node `extras` include decimal-string `ifcExpressId` and
`ifcRepresentationItemId`, plus `ifcGlobalId` when available. Product names are
escaped JSON strings. No textures, UVs, properties or spatial hierarchy are
exported.

The exporter retains the existing complete render result, buffers JSON metadata,
and streams binary mesh data without another complete binary copy. It is not a
bounded geometry iterator. GLB's 32-bit chunk/file limits are checked; empty
geometry returns `NoGeometryToExport` (exit status 3). Geometry support and failure behavior match
render preparation. Counts report selected and emitted products without claiming
that unsupported Body items were complete. See the
[glTF 2.0 specification](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html).

### Lighter GLBs for viewing

```bash
slopifc convert model.ifc -o preview.glb --mesh-preview
```

Use this option for a display copy of a model with highly tessellated
furniture, fixtures or equipment. It is lossy and requires best-effort GLB
output. Omit it for measurement, clash detection or fabrication. Ordinary
conversion, the input IFC and strict preparation are unchanged.

The exporter considers each material primitive with at least 8,192 triangles.
Repeated primitives qualify at 2,048 triangles if their placements account
for at least 65,536 triangles. This includes identical uploads from separate
IFC items, even if the author did not use a representation map. The exporter
counts the placements that survive validation and simplifies each shared
range once. Independent ranges can run in parallel with up to eight workers
sharing a fixed scratch budget. The final triangle count depends on the shape.

The pass collapses short interior edges onto existing vertices. It keeps
open boundaries, material seams and the six local axis extrema. It skips
ambiguous neighbourhoods and checks winding, face angles and local area.
The maximum step is the smaller of 10 mm and 1/128 of the longest local
extent. A scaled instance can magnify the step. Each replacement triangle
must also clear the rounding error bound for every placement of the mesh.
These checks do not certify surface error or prevent every possible
intersection.

The CLI reports how many triangles were removed before packing. Changed glTF
meshes have `extras.slopifcMeshPreview` set to `true` and an
`extras.originalTriangles` count. The geometry report describes the
full geometry before simplification. If a mesh changes, the GLB also uses
16-bit indices wherever they fit. When nothing changes, the GLB is identical
to an ordinary export.

Early sharing reduces the memory needed for repeated geometry in both modes.
Preview can reduce viewer work and transfer size. On models with thousands
of copies of a single mesh, the per-mesh metadata can outweigh the savings
in file size. IFC parsing, tessellation and placement validation still run
in full. Conversion can take longer, and a source that exceeds preparation
limits can still fail.

## DXF export (R12 ASCII)

The default is an ASCII AC1009 drawing with one polyface mesh per body item.
The exporter splits large meshes at 32,000 vertices or faces to keep each
signed 16-bit index valid. Product and item IDs appear in group 999 comments.

| Option | Default | Other choices |
| --- | --- | --- |
| `--dxf-layers` | `class` groups products by canonical IFC class | `single` uses layer 0. `product` creates layers such as `P100` from Express IDs. |
| `--dxf-colors` | `item` uses item styles, then product materials, then ByLayer | `layer` omits entity overrides. `none` also skips colour lookup and uses colour 7 for layers. |
| `--dxf-geometry` | `polyface` shares vertices within each mesh | `faces` writes one `3DFACE` per triangle for readers without polyface support. The fourth corner repeats the third. |
| `--dxf-units` | `model` preserves IFC coordinate values | `m` or `mm` scales coordinates into metres or millimetres. |

R12 has no `$INSUNITS` header. Set the matching import units in the receiving
application. The explicit scaling modes reject invalid length assignments.
An absent assignment follows the engine convention of metres.

Class layers collapse subtypes by prefix, for example `IFCWALLSTANDARDCASE`
to `IFCWALL`. Unmatched types and standalone solids use `IFCPRODUCT`.
For a class colour the exporter checks up to eight selected products in
source order. Layer 0 and unresolved colours use AutoCAD colour 7. Product
mode creates a layer for each selected product, including skipped products.
It supports up to 32,765 products plus layer 0 and the fallback layer.

```bash
slopifc convert model.ifc -o model.dxf
slopifc convert model.ifc -o parts.dxf --dxf-layers product --dxf-units mm
slopifc convert model.ifc -o faces.dxf --dxf-geometry faces --dxf-layers single --dxf-colors none
```

## STEP representation

`--step-mode auto` tries faceted B-Rep first and falls back to an AP242
tessellated file when the model cannot be represented completely as B-Rep.
Choose `--step-mode brep` to fail if B-Rep cannot represent the geometry.
Use `--step-mode tessellated` to skip analytic enrichment and the B-Rep
probe when the receiving application accepts triangulated surface sets.

## STEP presentation metadata

Both the default B-Rep writer and the AP242 tessellated fallback apply the same
identity and appearance policy:

- Final geometry items are labeled as
  `IFCTYPE | Name | GlobalId | #product | item #body-item`. Empty identity
  fields are omitted, and the item suffix appears only for a product with
  multiple exportable body items. Products with neither `Name` nor `GlobalId`
  use the compact `IFCTYPE_id[_itemId]` form. Bare solids use
  `IFCEXTRUDEDAREASOLID_id`.
- `PRESENTATION_LAYER_ASSIGNMENT` groups final representation items by their
  exact IFC type. Subtypes are not collapsed to the smaller DXF layer set.
- A style directly attached to the source body item takes precedence over the
  product's associated material. Resolved colors are emitted through native
  STEP surface-style entities and deduplicated by material name and RGBA.
  Unresolved items receive no explicit style, so the importer supplies its
  default appearance.
- Material names, diffuse RGB, and alpha are display metadata only. Nonopaque
  alpha uses STEP rendering transparency (1 - alpha). Export rejects nonfinite
  alpha or alpha outside [0,1]. Textures, physical/engineering material properties, and per-element
  semantic material assignments are not emitted.
- Dynamic labels, layer names, and material names use ISO 10303-21 string
  escaping, including apostrophes, backslashes, and Unicode.

The AP242 writer attaches the same valid style metadata to
`TRIANGULATED_SURFACE_SET` items. In a compatibility check with Open Cascade
7.9.3's DRAW/STEPCAF reader, the B-Rep fixture imported as five solids and
exposed all three colors plus the `IFCWALL`/`IFCSLAB` layers. The same reader
did not turn the AP242 tessellated sets into visible shapes or expose their
colors/layers. The tessellated file retains the metadata for importers that
support it; the B-Rep path remains the preferred compatibility path when both
are available.
