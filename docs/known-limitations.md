# Known limitations and follow-up work

Status reviewed on 2026-11-05, including the bounded rigid-operation subset. This is a
navigation and follow-up list, not a claim that all IFC features are supported.
The linked contracts define current behavior; dated audits and benchmarks preserve
their original evidence rather than tracking every subsequent change.

## Current limitations

- **Validation is incomplete.** The `ifc-instance-v1` profile does not evaluate
  WHERE rules and has other unchecked constraints. Aggregate UNIQUE checks do
  not support enumeration, binary, mixed SELECT or SET/BAG/ARRAY-valued element
  equality. Even otherwise clean reports
  are indeterminate, not proof of IFC conformance. Strict parsing also supports
  only a subset of Part 21. See [parser and validation contract](parser-contract.md).
- **Viewers must handle layer visibility.** Prepared geometry can use
  `IfcPresentationLayerWithStyle` colours but still includes items on off
  (`LayerOn = FALSE`) or frozen (`LayerFrozen = TRUE`) layers. Scene instances
  have no layer visibility flag. To hide these items, read the layer states and
  follow `AssignedItems` to representations or individual items, including those
  inside mapped representations. A layer can affect only part of a product.
- **Geometry and materials have bounded coverage.** Some openings and Boolean
  operations are unsupported or can produce incomplete results in best-effort
  mode. Source tolerance checks on 3D geometry use the tightest declared
  precision across 3D contexts, so a second model context can still make
  a join fail. Shell faces cut valid inner bounds with welded vertices and consistent
  bound orientation. Rejected or resource-limited hole cuts and multiple outer
  markers retain per-bound surfaces with `face_void_fallback`. Malformed loop
  data and degenerate rings report `dropped_topology`; discarded degenerate
  holes alone do not trigger a hole-cut fallback. Boolean results are closed,
  but parts of a solid can touch along an edge or at a vertex. Textures and
  separate display colors for each material profile are not supported, and
  IFC-XML is not parsed. Prepared geometry supports item-level layer styles
  and indexed colours, including opacity. Splitting one item into several
  colours requires one output triangle per source face in source order.
  A polygon that tessellates into multiple triangles or a modified face set
  can therefore fall back to a single material. See [geometry and material
  limitations](internals.md#known-limitations),
  [geometry diagnostics](geometry-diagnostics.md), and
  [swept-disk coverage](swept-disk-geometry.md). Swept disks now support open and
  closed line/circular-arc rails with mitres and hollow sections, and standalone
  3D B-spline rails with explicit knots, straight constant-grade rails and
  polynomial rails with explicit parameter bounds. Contradictory
  composite closure remains a partial-output model diagnostic. Reparameterized
  segments, other conics and nested splines remain unsupported. Malformed gaps
  and circular bends at or below the disk radius fail.
  Standalone surfaces of linear extrusion and revolution accept planar
  circular generators, including trimmed arcs and connected composite curves.
  A closed generator joins its last sample to its first. Circular generators
  for a revolution require a coplanar axis that stays clear of the curve.
  Sectioned surfaces still require a straight path and matching sampled rows.
  Native tessellation supports a subset of closed `IfcAdvancedBrep` shells.
  See [geometry export](internals.md#geometry-export) for supported faces.
  Grasshopper Brep phase B3 remains deferred.
- **Georeferencing is a subset.** CRS-to-CRS operation chains, geographic
  projection between CRSs and IFC2X3 legacy georeferencing property sets are not
  supported. Rigid operations support only Cartesian length coordinates with
  equal source and target unit scales. See
  [georeferencing](georeferencing.md).
- **Diagnostics and batching have boundaries.** Geometry diagnostics attribute
  nested losses at leaf level, not every face or vertex. Owned geometry batches
  are available in Zig, native, Python, .NET and WASM. The public synchronous
  `model.iterGeometry()` and async `session.iterGeometry()` copy batches into
  JavaScript-owned arrays; WASM reports are counters-only. Session iteration
  supports local and worker execution. See
  [internals](internals.md) and [geometry batches](geometry-batches.md).

## Follow-up items

- Local builds produce the packages. Publishing them to the registries is a
  separate step. See the [packaging walkthrough](packaging.md).
- Complete macOS Grasshopper host validation; Windows is the validated release
  host. See the [Grasshopper guide](../packages/dotnet/SlopIfc.Grasshopper/README.md).
- Consider broader validation coverage, geometry diagnostics, and representative
  corpus and fuzz testing as separate work. Historical audit suggestions are
  candidates for investigation, not a list of confirmed current defects; see
  the [2026-10-15 audit](audits/2026-10-15.md).
