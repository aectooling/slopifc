# Internals

Technical notes for contributors: known limitations, performance techniques,
and repository layout. For how to *use* slopifc, see the [README](../README.md)
and the usage docs linked from there.

## Known limitations

Things that work today, and things that don't, listed by feature area.

### Materials (color-only)

- **Color only.** Diffuse RGB + alpha are extracted via the
  `IfcRelAssociatesMaterial` → `IfcMaterial` →
  `IfcMaterialDefinitionRepresentation` → `IfcRepresentation` →
  `IfcStyledItem` → `IfcSurfaceStyle` → `IfcSurfaceStyleRendering` →
  `IfcColourRgb` walk. Density, fire rating, thermal, acoustic, and
  other physical properties are NOT extracted.
- **No textures.** `IfcImageTexture` and `IfcBlobTexture` are
  skipped. The resolver and OBJ/STEP/JSON emitters never reference
  texture bindings.
- **One representative profile material.** `IfcMaterialProfileSet` and its
  usages resolve the first usable profile material for display, rather than
  assigning separate colors to each profile in the set. If no usable material
  is found, the product can fall back to the neutral default.
- **Multi-language material names:** when a name is a
  `IfcLabel`-with-locales, only the first locale is taken.
- **Custom shader effects** (reflectivity and other rendering properties) are
  reduced to diffuse color. OBJ MTL and JSON retain alpha; STEP currently
  emits diffuse RGB and encodes nonopaque alpha as STEP rendering transparency (1 - alpha).
- **Standalone `IfcStyledItem` bindings** on representation items are resolved
  by OBJ and STEP and take precedence over product-level material color.

### Geometry export

- **`--geometry-scope`** on `convert` (OBJ / STEP / DXF): `building` (default),
  `analytical` (`IfcSpace`, `IfcSpatialZone` and `IfcExternalSpatialElement`,
  preferring FootPrint representations), `void` (`IfcOpeningElement` debug
  geometry). Comma-separated scopes are supported (`building,void`).
- **Linear placements**. IFC4.3 stations use distance along a 3D polyline
  or plan distance on an alignment. The station frame includes the gradient
  on supported alignments. Repeated placements reuse the resolved transform
  during preparation. A new preparation starts with an empty cache.
- **Horizontal sectioned solids**. `IfcSectionedSolidHorizontal` supports
  straight lines and selected composite and gradient curves. Parabolic grades
  support linear X and quadratic Y from parameter zero, with an identity
  polynomial placement and zero constant coefficients. The segment placement
  supplies the origin and must point along the forward initial tangent.
  Linear placements and
  horizontal sections support constant cant and linear cant transitions
  on a segmented reference curve over a gradient curve. A transition needs
  a clothoid with identity placement starting at parameter zero, a continuous
  join and a following station frame. The starting slope and change in mean
  lift must agree with the signed clothoid constant. All
  sections must have the same number of voids and matching corners and arcs.
  Voids continue by position, not by their order in the file; sections with
  two equally good pairings are refused, as are loops that would meet between
  two sections. `wall_check.zig` refuses twisted sections and tapers whose flat
  side triangles would run into another wall.
  Lateral and vertical offsets translate the entire profile in the local
  section frame. Offsets interpolate by station, including at intermediate
  samples and clipped ends. Straight sectioned surfaces use the same offsets.
  Explicit section axes and longitudinal offsets remain unsupported.
  Horizontal polylines and indexed line strings use mitred corners. A single
  indexed circular arc uses its arc length. Smooth non-rational
  `IfcBSplineCurveWithKnots` rails of degree 1 to 3 use 3D arc length.
  The sampler divides at knots and by chord and angle limits, integrates
  speed on each interval and inverts distance for intermediate sections.
  A vertical tangent has no horizontal lateral axis and is unsupported.
- **Swept area solids**. `IfcFixedReferenceSweptAreaSolid` and
  `IfcSurfaceCurveSweptAreaSolid` share one loft. The directrix may be a
  polyline, indexed curve, conic, B-spline, trimmed line or conic, or a
  composite or surface curve of these; a bare `IfcLine` has no ends. Profiles
  keep their holes. The section follows the tangent and turns with the fixed
  direction or with the normal of a plane, cylinder, linear extrusion or
  B-spline surface. A directrix must lie on that surface within the declared
  precision, or coordinate rounding if none is declared. The check samples
  every directrix segment and closes in on each knot line or profile joint of
  the surface that it crosses. The section also follows a roll that begins
  and ends between two of them. Polyline corners are mitred and closed
  curves have no caps. Start and end parameters may be plain numbers,
  `IfcParameterValue` or `IfcLengthMeasure`. An `IfcPolyline` of n points runs
  from 0 to n - 1, so the parameters 0 and 1 always select its first segment.
  Some writers mean the whole polyline by them. Their files hold no sign of
  that, so they too are drawn as they read. A corner that also rolls the
  section is unsupported.
  `IfcSweptDiskSolidPolygonal` follows the same path and rounds its corners
  with the fillet radius. See [swept disks](swept-disk-geometry.md).
  The derived-reference sweep accepts a planar path with its plane normal
  as reference. Horizontal sections also follow single trimmed circles or
  single-segment composites of circular arcs and straight lines.
  Sectioned spines accept connected straight pieces, including multiple
  composite segments and polylines. A single line permits intermediate
  placements. On a chain, supply one placement at each vertex in order.
  The loft joins corresponding points in the supplied section planes
  with straight edges. An edge that folds behind either plane is rejected.
  The profile axes may turn with the bend. Additional roll relative to
  parallel transport between consecutive section normals is unsupported.
  Tapered revolutions interpolate compatible profiles on the same side of
  the axis for partial turns. These use the sectioned-solid loft checks.
  Support for a surface in a solid does not imply that the same surface can
  be drawn as a standalone representation item.
- **Terrain**. `IfcTriangulatedIrregularNetwork` takes the
  `IfcTriangulatedFaceSet` path but is never a closed solid. Faces with a
  negative flag close a void or a hole and are not drawn. The flags must be
  integers, one for each face.
- **Advanced boundary representations**. Supported closed `IfcAdvancedBrep`
  shells reuse samples on shared edges, which may be lines, polylines, circles,
  ellipses or B-splines. B-splines have a degree of 1 to 15 and a bounded
  control net. Faces may be planar, cylindrical, spherical, toroidal, on a
  B-spline surface or a linear extrusion of one, or drawn from a subset of
  surfaces of revolution.
  A revolved face can use an open profile with a trimmed line, a two-point
  polyline or a trimmed circle. The optional surface placement moves both
  the profile and the axis. The mapper still accepts 3D trimmed curves from
  exporters that write the profile in space.
  `IfcAdvancedBrepWithVoids` and `IfcFacetedBrepWithVoids` include the
  inward-facing shells of the voids. Shell-based surface models accept
  polygon loops and linear edge loops. Curved edge loops in these models
  remain unsupported.
  Cylinder, sphere, torus and spline faces with any trims and holes are triangulated in their
  parameter plane and refined to the curve quality, along sides and inside
  triangles. Both are compared with the surface at and between all knot lines
  that they cross. The curves that bound a curved face must lie on it within
  the declared precision, or coordinate rounding if none is declared.
  A sphere uses the stereographic plane around a point outside the face, so
  it has neither a seam nor a pole there. Seams in its loops are dropped, and
  a face without any boundary is the whole sphere. A band around a cylinder,
  a torus or a closed spline may have two loops and no seam. It is cut between
  them, clear of its holes. A patch between two parallels of a sphere or a
  torus is a grid. A cell of it can sag along both directions, so it may leave
  the surface by up to twice the chord error.
  A trimmed face may add 65,536 interior vertices, or 49,152 for display, which
  leaves scratch space for the output mesh. The faces of an item share a budget
  of 536,870,912 work units, charged for operations such as blending control
  points. A display item that exceeds a limit starts again with four times the
  chord error and a fresh budget, at most twice. This samples all edges anew,
  so the solid stays closed, and keeps the angle limit. It reports a partial
  item with `resource_limit` and the ID of the surface or curve that exceeded
  the limit. Strict mode rejects this approximation. Boolean trees with curved
  operands also retry progressively coarser curve quality when an evaluation
  exhausts its work or memory budget, reporting the same `resource_limit`
  partial-item diagnostic. A coarsened host stays uncut and reports
  `opening_fallback/resource_limit` when openings are requested.
  An `unsupported_type` record names the surface or curve that has no reader.
  Unsupported faces prevent the entire shell from being exported.
  Exporters merge vertices that lie within their modelling tolerance, which can
  put a corner on the wrong one of two nearby cylinders. Preparation moves such
  a corner back to the point its own faces share. It also accepts curves that
  only approximate their surface, by up to 2% of a radius. A shell whose faces
  do not close it is drawn as an open surface. All of these keep an
  invalid-geometry diagnostic. A budget bounds the edge samples, surface
  evaluations and refinement of one item, and of a swept area solid. Charges to
  it also poll for cancellation, at the first one and then regularly, so that a
  cancelled preparation stops within an item. A planar shell with rounded
  line and plane definitions can retain its authored vertices if support
  distances and storage error fit the occurrence precision budget. Display
  preparation can also close a rounded wedge with a collapsed thin end when the
  cap planes and cylindrical sides determine the profile. The planar and wedge
  repairs retain an invalid-geometry diagnostic. Strict preparation rejects
  them, and opening cutters and Boolean operands do not use them.
- **IfcRelVoidsElement and booleans**. Parts inherit openings through
  `IfcRelAggregates`, including nested assemblies. Each part uses its own
  placement to cut the inherited openings. An inherited opening can miss
  a part entirely. An opening declared directly on a product may miss some of
  its Body items, and warrants a diagnostic when it misses all of them.
  Compatible full-depth openings
  are subtracted as profile holes, including when the host profile already has
  voids. All other openings of a host are cut together, as described under
  [boolean evaluation](#boolean-evaluation). Any closed solid can be a host, a
  cutter or a boolean operand, `IfcFacetedBrep` and supported
  `IfcAdvancedBrep` included. The exception is an `IfcSweptDiskSolid` host:
  its openings are not cut and are reported as `unsupported_opening`.
  An opening that cannot be cut is reported as `opening_fallback` while the
  others still apply; strict preparation rejects that result.
  In best-effort and unreported render preparation, a product whose geometry
  fails a final precision check or its own work limit is excluded; strict
  preparation rejects it.
  Composite boundaries of polygonal half-spaces accept trimmed lines and conic
  arcs. An `IfcBoxedHalfSpace` clips by its plane within the host bounds.
  A linked `IfcProjectionElement` contributes to the host's solid. Geometry
  preparation unions the host and its projections before cutting the host's
  openings. The result uses the host's identity and first body item's style.
  Every sweep reads its profile through `mapping.zig`; derived profiles
  transform the loops of their parent, and voids stay open in extrusions,
  revolutions, tapers and sectioned solids. The mapper reports a profile that
  is not an area, anywhere in a chain of derived profiles, and a boundary of a
  voided profile that does not close, whichever route draws it. The sections
  of one loft share their chord counts, so curved sections can change size.
  `profile_sections.zig` outlines I, L, T, U, C and Z sections and rounded
  rectangles. Curve quality controls the sampling of their arcs.
  `IfcMirroredProfileDef` reflects the positioned parent across the local
  y axis, including its voids.
  Symmetric and asymmetric I sections use the T-section convention for
  sloped flanges, measuring thickness a quarter-width from the edge.
  Radii that do not fit yield a sharp-cornered section with an
  `unsupported_profile` diagnostic. Trapezia, IFC2X3 A and F crane rails
  with optional head radii, circular centre-line arcs and open centre
  lines with mitred joins are supported. Composite
  extrusions accept a pair of parallel rectangles with a gap or shared
  edge. Overlapping rectangles are unsupported.
  Unsupported or invalid Boolean operations report failure rather than restoring
  an uncut operand. Best-effort diagnostics retain other supported items and
  identify incomplete products.
- **Geometry precision checks** on supported paths bound conversion of the
  interpreted f64 mesh and its stored placements to serialized f32 geometry
  against the selected IFC context precision. For OBJ, STEP and DXF, only
  non-strict exports with a resolved length unit allow for coarser local f32
  storage (see `geometry-diagnostics.md`). This does not establish exact
  STEP-decimal or analytic-surface accuracy. Positional bounds and checks for
  collapsed surfaces or solids do not establish global topology or manifoldness.
- **Faceted normals** retain the established accumulation order and `+Z`
  fallback for small finite sums. This preserves existing shading; it does not
  correct every tiny-face or cancellation error. Nonfinite sums are rejected,
  and finite sums whose squared length overflows use scaled normalization.
- **IFC-XML (`.ifcxml`)** is still skipped. The corpus has 2 such
  files; we report a clean format-gap error instead of segfaulting.
- **1 file (`invalid.ifc`)** is genuinely broken — expected failure.

## Parser architecture

There are two active storage paths. Neither is a deprecated implementation.

| Consumer | Storage | When values are decoded |
| --- | --- | --- |
| CLI and serializers | `IfcFile` | Eagerly at open; four common mesh types use typed columns. |
| C, .NET and Python | `NativeFile` over `RecordStore` | As for WASM. Geometry, clash and analytic queries share one compact `IfcFile` projection, built on first use. |
| WASM model/session | `RecordStore` (`LazyFile` alias) | Record boundaries and string/binary payloads are checked at open; attribute values are decoded on demand. Geometry preparation projects the semantic rows it needs into a temporary `IfcFile`. |

The strict parser and supported STEP profile are documented in
[parser-contract.md](parser-contract.md). Indexed opening checks exchange markers, record boundaries and encoded
payloads; it does not run the strict eager parser or schema validation profile.

### Eager storage

[`IfcFile`](../src/slopifc/parser/ifc_file.zig) owns source bytes, header,
flat entity columns, and ID/type/GUID indexes. Express IDs and references are
`u64`; file-local type IDs are `u16`. The
[`TypeInterner`](../src/slopifc/parser/type_interner.zig) preserves the first
spelling, compares names without ASCII case, scans tiny tables, and uses a
hash index after the small-table threshold.

A count pass reserves columns before the decode pass. Points, faces, outer
bounds and polyloops have transactional typed decoders; other records use the
general argument parser. Generic views of typed arguments are materialized
once and cached. Nested argument lists share scratch storage. Unescaped strings
borrow the source; escaped strings are decoded into the file's arena.

Disk reads transfer their buffer to the parser. A UTF-8 BOM produces a suffix
view while the original allocation remains available for cleanup. In-memory
`parseBytes` copies input so the caller can release its buffer independently.
Dense IDs use direct `u32` row tables; sparse IDs use hash indexes.

### Native file handles

[`NativeFile`](../src/slopifc/native_file.zig) is the handle behind the C, .NET and
Python bindings. It owns the source and its `RecordStore`, and does not change
after opening except for two parts that are built on first use: the GlobalId map
and the compact projection for geometry, clash and analytic queries. The first
caller builds each under the handle's lock and publishes it with an atomic
pointer, so later readers take no lock. A build that fails leaves nothing behind.

Text without escapes is a slice of the source. Escaped strings and binaries are
decoded once into a table under a short lock of their own, and stay valid until
the file closes. A read finds its element by walking the list from its start. When
that takes more than 256 bytes, the walk goes on to the end once and keeps the
start of about one element in every 64 bytes, for as long as the file is open. So
long lists cost the same in every order, and short ones need no memory.

Points, faces and face sets stay in the source, and their cursors report a value
that they cannot read as absent. Both the native and the WASM projection therefore
check the syntax of every record while they load and note the damaged ones. When
there are any, best effort searches the references of each product, from its
placement and its representation, and leaves the product out before its walk if
the search meets one ([`damage.zig`](../src/slopifc/parser/damage.zig)). Results are
shared between products, except for faces and loops, so shared shapes are searched
once. The base file keeps its list of damaged records, and an edited revision
checks only those again.

### Indexed storage and browser sessions

[`RecordStore`](../src/slopifc/parser/record_store.zig) retains source text,
`u32` record starts, packed `u32` or full-width `u64` Express IDs, and `u16`
type IDs. These three columns require **10 or 14 bytes per row**, plus the
sentinel offset. That is a column payload calculation, not total model memory:
source bytes, capacity, type tables, lookup indexes, scratch, render buffers
and copied snapshots are additional allocations.

[`EntityCursor`](../src/slopifc/parser/entity_cursor.zig) provides source-backed
attribute access and topology iterators. Large aggregate values use a forward
[token stream](../src/slopifc/parser/lazy_value.zig); the TypeScript
[decoder](../packages/wasm/src/core/decode-value.ts) retains a bounded fast path
for small flat aggregates. Selection indexing caches rows on demand. Semantic
relationships are indexed in the [shared Zig core](../src/slopifc/semantic/relation_index.zig).

The [session API](wasm.md) retains the worker model for lazy element queries
and caches results. A one-shot snapshot owns copies that survive model closure;
borrowed WASM table views require their prepared model to remain alive.

### Scanning

The [tokenizer](../src/slopifc/parser/step_tokenizer.zig) has checked decimal
loops and 32-byte vector identifier/digit scans in non-Debug builds. Debug uses
scalar scans. Source-level vector operations do not establish which instructions
a particular target emits; an explicit WASM SIMD experiment remains separate.

## Geometry and conversion

- [`conversion.zig`](../src/slopifc/conversion.zig) shares format dispatch and
  geometry STEP fallback between CLI and WASM. `.ifc` writes STEP exchange
  syntax; `.step`/`.stp` export geometry. The legacy serializer-name helper
  calls both “step”; use `conversion.Format` when choosing conversion behavior.
- [`geom/prepared_geometry.zig`](../src/slopifc/geom/prepared_geometry.zig)
  supplies the render builder used by native and WASM ABI adapters. Python
  defaults to copied snapshots and supports retained native numeric arrays with
  `copy=False`; .NET snapshots copy buffers. Owned geometry batches are available
  in Zig, native, Python, .NET and WASM. WASM batches copy numeric buffers into
  JavaScript-owned arrays; see [geometry batches](geometry-batches.md).
  Natively, threads tessellate short runs of products ahead of the calling
  thread, which assembles them in source order. Each product is walked once, with
  limits of its own that no other thread draws on, so timing cannot decide what
  is excluded.
- [`serializers/tess.zig`](../src/slopifc/serializers/tess.zig) shares product
  source selection, scopes, opening/Boolean policy, proofs, per-product outcomes
  and cleanup among text exporters, using the same source walker as rendering.
  Workers claim products one at a time from a shared counter (cost is skewed
  and clustered in source order); results and diagnostics commit in source
  order. Measured local-source geometry is proved against final f64 text
  coordinates, independently of GLB's model frame and f32 uploads. Incomplete
  or unprovable routes can retain main's admitted world-f32 text geometry;
  replacing that route must preserve admitted occurrences and source topology. Text zero-area triangles are reported and
  removed. Writers expand local groups one at a time, borrowing indices and
  allocating only f64 positions. STEP shares preparation across B-Rep and
  tessellated fallback. Only products capable of carrying curves receive an
  analytic metadata walk, in parallel; matching occurrence/topology/precision
  is required, and enrichment never replaces canonical meshes or outcomes.
- Mapped mesh caching still clones/transforms buffers on hits. Render output
  deduplicates shared geometry, but that does not remove the preceding clone
  work. Cache eviction and streaming need measured memory/ownership contracts.
- [`MaterialTable`](../src/slopifc/materials/material_table.zig) shares color
  deduplication across exporters. OBJ also interns exact flat normals with a
  bounded lookup cache; resetting it can emit a duplicate normal later without
  invalidating earlier face indices.
- Allocation failures propagate through geometry mapping and preparation.
  Opt-in [geometry diagnostics](geometry-diagnostics.md) report item and
  product outcomes and fallbacks, with bounded detail records. Nested losses
  are attributed to their owning leaf rather than individual faces or vertices;
  diagnostics do not prove full IFC semantic or manifold correctness.

## Boolean evaluation

`geom/poly_csg.zig` reads boolean trees and openings, and
`geom/planar_boolean.zig` evaluates them on closed polyhedra in f64:

1. A tree is walked with an explicit stack. Chains of unions and differences
   collect in one list of solids to add and one to cut, however deep they nest.
   Unbounded `IfcHalfSpaceSolid` (and enclosing `IfcBoxedHalfSpace`) cuts clip
   each additive solid directly against the plane and cap the resulting planar
   cross-section, avoiding quadratic mutual intersections between half-space
   prisms; `IfcPolygonalBoundedHalfSpace` and fallback cases evaluate as prisms
   that reach past the solid they trim.
2. All solids of an evaluation enter one planar arrangement. Vertices within
   the tolerance are welded, and faces in the same plane share that plane.
   Intersecting faces split each other until no segment crosses another.
3. The segments divide each plane into regions. Winding numbers on both sides
   of a region decide whether it bounds the result.
4. The regions that do are joined into whole faces, and each face is
   triangulated once. Triangle counts therefore follow the shape of the
   result, not the number of cuts.

Faces merge when they are closer than the declared precision. It counts for no
more than 6e-7 of the largest coordinate, and a model without one is read as
declaring 0.01 mm. Nothing else widens the tolerance but the rounding of f64, and
that only where the coordinates are large. If the segments cannot be separated
consistently, the evaluation repeats with a finer tolerance, at most six times,
and then fails. A result is published only if its faces close.

The mesh of a result is f32, which may be coarser than the precision. Where faces
came that close, the stored corners are checked like an operand. If a thin part or
a narrow gap has lost its width, the item reports `precision_loss`: strict
preparation refuses it. Best effort evaluates the stored corners once more, which
leaves out such parts and closes such gaps, but keeps everything else. It fails if
that gives no solid which can be stored.

Some operands, such as swept disks, are only known as f32. That does not widen the
tolerance. Instead a corner of theirs moves onto a face of another solid if a
point there is stored as the same f32. That follows from its own coordinates, so a
rod that starts far away still ends where it should. A point half way between two
numbers of f32 belongs to the even one. This holds to the last bit of f64, unless
one of these two operands was placed: ends that differ by less than that may have
rounded along the same axis count as equal.

Openings and booleans keep the precision obligation of faceted operands: strict
exports compare the stored vertices with the f64 result, and refuse one that the
mesh format cannot hold. That covers a faceted host whether or not an opening
cuts it, and any item of a host that a faceted opening takes something from.

Operands must be closed and enclose a volume once. A solid with gaps wider than
the tolerance, with parts that overlap each other, or with a sheet, where two
faces lie on each other and nothing is between them, is refused as
`unsupported_operand` or `unsupported_opening`. A shell whose faces point inward
is turned around and reported as `invalid_direction`, whether it is an operand, an
opening or an item of a host with openings, cut or not. A mirrored placement is
not such a shell.

An opening that removes nothing from any item of its host reports
`opening_no_intersection`. The bounds of both only decide this where they are
apart, and an overlap within the tolerance removes nothing. An opening that
crosses an extruded host along its sweep, within the declared precision, becomes
a hole of the profile. All others are evaluated as described above.

A tree may visit 65,536 nodes, and an item may use 64 MiB of scratch and 400
million steps; a host with 1,000 separate openings stays within that. When a
Boolean tree with curved operands exhausts its work or memory limit under an
explicit curve quality, it retries with progressively coarser chord error
(scaled from the curved operand triangle count, and relaxing `max_angle` only
if chord escalation stalls) and records a partial item with `resource_limit`
(rejected in strict mode). Beyond those retries or for purely faceted trees,
the item reports `depth_limit` or `resource_limit`, and an opening always the
latter. Cancelling a preparation
also ends the evaluation in progress.
[Opening performance](opening-performance.md) records timings.

## Performance evidence

The [interactive explainer](performance.html) walks through these mechanisms.
[benchmarks.md](benchmarks.md) identifies preserved measurements and reproduction
commands. The September 26 CLI reference records raw samples, executable and
fixture hashes, first-output observations and RSS. Older corpus speed ratios
and per-technique percentages describe earlier builds; they are not current
performance guarantees and cannot be added together.

Use the compiler declared in [`build.zig.zon`](../build.zig.zon), currently Zig
**0.17.1**, and a release build for current comparisons. CI reads that compiler
version from the same file. Preserved benchmarks retain their original compiler
versions; use those versions when reproducing historical measurements. Do not
erase the build cache as a routine benchmark step: record the source, actual
compiler, build command and artifact hash instead. CLI subprocess timing includes
input reads and cleanup; Python/WASM in-process probes have different boundaries.

## Looking for crashes and wrong edits

`python scripts/fuzz` runs damaged and generated files through a local build. Run it by hand
before a release, and after a change to the parser, the edit core or a binding. It is not
part of CI or the commit hook. It needs NumPy, and Node for the WebAssembly comparison.

```bash
zig build -Doptimize=fast && zig build python -Doptimize=fast
(cd packages/wasm && bun run build)              # without it, that comparison is skipped
python scripts/fuzz                              # under two minutes, four processes
python scripts/fuzz --minutes 20 --seed 7 model.ifc
```

| Check | Fails when |
| --- | --- |
| `files` | reading, validation, geometry or export crashes, takes over 30 seconds or 1.5 GB (more for large models), raises an undocumented error, or geometry depends on the number of workers |
| `edit` | undo does not restore the model, a refused edit changes it, the saved file differs from the live model, a reference has no target, or an indexed lookup disagrees with a scan of the text |
| `wasm` | Python and WebAssembly disagree on entities, products, geometry or the saved bytes after the same edits |

A failure prints a reduced file in `.build/fuzz` and the command that repeats it. A Debug
build of the Python library (`zig build python`) is slower and also reports integer overflow
and out-of-bounds reads where they happen. The generated files are small, so nothing here
tests the 4 GiB limits.

## Repository map

| Path | Responsibility |
| --- | --- |
| `src/cli/` | Commands, filesystem I/O, reporting and exit codes |
| `src/slopifc/parser/` | STEP syntax, eager/indexed storage and value decoding |
| `src/slopifc/schema/`, `codegen/` | Generated IFC metadata and EXPRESS generator |
| `src/slopifc/semantic/` | Reusable relationship index |
| `src/slopifc/geom/`, `materials/` | Geometry preparation, mapping and appearance |
| `src/slopifc/tests/` | Precision and export fixtures shared by the CLI and WASM package tests |
| `src/slopifc/serializers/` | Output writers and shared export preparation |
| `src/slopifc/{c_abi,native_abi,wasm_abi}.zig` | Binding adapters and descriptors |
| `include/`, `packages/{python,wasm,dotnet}/` | Public contracts and host wrappers |
| `examples/`, `examples/scripts/` | Demo applications and shared asset staging |
| `bench/`, `testdata/` | Measurement harnesses, summary reports and fixtures |

`zig build test` runs the core, CLI and downstream public API tests;
`zig build native-test` checks the public native ABI. Package and example checks
remain separate. Generated schemas must be changed through their generator,
then checked with `scripts/check-generated-schemas`.
