# SlopIfc for .NET

`IfcModel.Validate(maxDiagnostics: 1000, workBudget: null, cancellationToken: default)`
returns an owned `JsonElement`. See [partial validation reports](../../docs/validation-api.md)
for outcomes, limits, and lifetime rules.

`SlopIfc` targets .NET 8 and calls the Zig parser and prepared geometry builder.
It has no RhinoCommon or Grasshopper dependency. Local NuGet packages include
native libraries for Windows x64, macOS arm64/x64, and glibc Linux arm64/x64.
Linux assets target glibc 2.17 or newer; the host must also meet .NET 8's OS
requirements. Alpine/musl is not a supported runtime target.

## Build and test

Install Zig 0.17.1 (the version in [`build.zig.zon`](../../build.zig.zon)), the .NET
8 SDK, and Python 3.10 or newer. Run these commands from the repository root:

```sh
python scripts/build-dotnet-package --check-consumer
dotnet run --project packages/dotnet/Tests -c Release
```

The script cross-compiles all five runtime assets, checks that the managed and
native package versions agree, and packs `out/dotnet/packages/SlopIfc.0.4.0.nupkg`.
It verifies the managed assembly and all five native assets inside the archive.
`--check-consumer` copies the consumer outside the checkout, restores only from
the local feed into a new NuGet cache, and runs it against a copied IFC fixture.
This checks parsing, attribute access, prepared geometry, and disposal without a
development-tree native library path.

For a faster host-only development build, select the matching RID:

```sh
python scripts/build-dotnet-package --rid osx-arm64 --native-only
dotnet run --project packages/dotnet/Tests -c Release
```

Use `win-x64`, `osx-x64`, `linux-x64`, or `linux-arm64` for the other hosts. `--pack-only` assembles
already staged assets and fails if any supported RID is missing.
`--consumer-only` tests an existing package. `--output PATH` selects a different
local package directory. These commands never publish a package.

See the [packaging walkthrough](../../docs/packaging.md) for local checks
and the Windows release process.

## Hosts

The library loads from `dotnet run`, a framework-dependent or self-contained application, a
single file (also with `IncludeNativeLibrariesForSelfExtract`), a trimmed or NativeAOT
application, `dotnet fsi` with `#r "nuget: SlopIfc"`, PowerShell 7 with `Add-Type` on the
assembly in the NuGet cache, and a plug-in folder such as Rhino's. It looks beside the
assembly, in `runtimes/<rid>/native` there and in the package, then in the application's
directory, and at last asks the runtime. When nothing is found, the
`DllNotFoundException` lists the platform and every path that was tried. The package is
marked trimmable and AOT compatible.

`python scripts/check-dotnet-hosts` packs the staged native library to a local feed and
loads it in each of these hosts. NativeAOT needs the C++ linker of the platform. The plug-in
folder is part of `packages/dotnet/Tests`.

## Scope

The binding remains independent of RhinoCommon and Grasshopper. The separate
[`SlopIfc.Rhino`](SlopIfc.Rhino/) adapter converts prepared meshes, and
[`SlopIfc.Grasshopper`](SlopIfc.Grasshopper/README.md) supplies the Grasshopper
beta and Yak packaging.

## Release artifacts

Run `python scripts/release build nuget` to build and verify the package in
`out/release/<version>/nuget`. Only the separate publish command needs a key.

## API and ownership

```csharp
using SlopIfc;

using var model = IfcModel.Open("building.ifc");
var walls = model.QueryType("IFCWALL", includeSubtypes: true);
var metadata = model.ProjectMetadata(walls.Select(w => w.ExpressId).ToArray());
using var prepared = model.PrepareGeometry(new GeometryOptions
{
    CoordinateToOrigin = true,
    SubtractOpenings = true,
    IncludeBounds = true,
});
var retained = prepared.GetMemoryStats();
model.Dispose(); // Prepared geometry owns its data independently.
var meshData = prepared.CopySnapshot();
```

`Open(ReadOnlySpan<byte>)` copies its input; path opening reads into native-owned
storage. Entity references contain identity only and query attributes on demand.
`GetAttribute(2)` or `GetAttribute("Name")` reads an attribute descriptor;
`GetAttribute(2, 0)` or `GetAttribute("Units", 0)` (including nested paths such
as `GetAttribute("CoordList", 0, 1)`) reads a child element.
`GetAttributes("Units")` (and `GetAttributes("CoordList", 0)`) returns the
elements of a list attribute as an owned `IReadOnlyList<IfcValue>`, returning an
empty list for `()` or omitted `$` and throwing `InvalidOperationException` for
non-list values. Lists and typed wrappers report child counts without recursively
building managed graphs. Text is UTF-8. Files from older exporters sometimes store
raw non-UTF-8 bytes (such as Latin-1 / Windows-1252) inside STEP strings; when
that happens, `IfcValue.Text` replaces invalid sequences with U+FFFD,
`IfcValue.HasInvalidUtf8` is `true`, `IfcValue.RawTextBytes` holds the decoded
STEP payload bytes (valid STEP escapes such as `\X2\...` are already UTF-8,
alongside any raw non-UTF-8 literal bytes from the file), and
`IfcValue.TryGetUtf8Bytes(out var bytes)` returns `false` while still exposing
those bytes. Re-decode non-UTF-8 bytes with the source encoding (avoid blindly
decoding the entire span as Latin-1 if the string mixes UTF-8 STEP escapes with
raw legacy bytes) before writing the text back so replacement characters are not
saved to the file; untouched records keep their original bytes verbatim on save.
Table and semantic-batch reads flag the same condition with
`IfcTableValueKind.InvalidUtf8String` (`IfcTable.GetUtf8`) and
`IfcSemanticValueKind.InvalidUtf8String` (`IfcSemanticValue.Bytes`). Express IDs
use `ulong`; type IDs are
schema-specific, with `uint.MaxValue` for unknown extension types.

Files that declare a schema release without generated tables, such as `IFC4X3`,
`IFC4X3_ADD1`, `IFC4X3_RC2` or `IFC4X2`, open for reads by Express ID, exact type
and attribute index. `QueryType(name)` includes subtypes by default and throws
`IfcException` on these files; pass `includeSubtypes: false` for an exact type.
`IsA(name)` compares only the concrete type name and `FindByGuid` returns null.
Geometry preparation and `IfcEditModel.Open` throw. The supported releases are
`IFC2X3`, `IFC2X3TC1`, `IFC4`, `IFC4ADD2`, `IFC4ADD2TC1` and `IFC4X3_ADD2`.

`GetTypeCounts()` reads exact counts from the parser's existing type index, so its
work scales with distinct concrete types. It returns owned summaries sorted by
type name, including separate unknown extension types. Optional progress reports
`(0, total)` and `(total, total)` for nonempty models; empty models report `(0, 0)`
once. Cancellation is checked before reading the index and while copying results.

Metadata projections return owned typed columns and defer UTF-8 string decoding
until `GetTypeName` or `GetGlobalId` is called. They survive model disposal.
Geometry copies include unique chunked vertices and indices, instance transforms,
materials, entity joins, bounds, and origin transforms. Coordinates are metres;
matrices are column-major. Instance and batch flags are bytes. Appearance
materials do not represent the complete semantic IFC material graph.

`GeometryOptions.ExpressIds` and `EntityTypes` select products before tessellation.
Types are unioned, then intersected with IDs and scopes; `IncludeSubtypes` defaults
to `true`. Null filters are unrestricted and empty lists select nothing. Missing
IDs/types match nothing, and repeated IDs do not duplicate output. Unselected
openings, materials and placement parents remain available as dependencies.
Bounds/rebasing describe selected geometry; final tables retain batch ordering.

For snapshots and batches, set `GeometryOptions.Representation` to a whole root
identifier such as `"Clearance"` or `"Stage 14"` (ASCII case insensitive).
`ContextId` selects a direct representation context by EXPRESS ID and
`TargetScale` selects an exact positive subcontext scale. All supplied fields
must match the same root. A missing match skips that product, even in strict
mode. For example, `new GeometryOptions { Representation = "Body", TargetScale = 0.05 }`
selects only 1:20 bodies. Omitting all three fields preserves the default policy.

Native threads tessellate products, and the result does not depend on their
number. `GeometryOptions.Workers` is 0 by default, which chooses it from the model
size and the logical CPUs, at most eight; small models use no threads. Set 1 for no
threads or up to 32. This applies to selections, reports and batches too.

`IfcPreparedGeometry.Products` and `GeometrySnapshot.Products` count the selected
products with a body to build (`WithBody`), those present in the result (`Emitted`)
and those missing from it (`LeftOut`), with `Diagnostics` off too. Request a report
to see why products were left out. Each batch counts its own products, and
`IfcGeometryBatches.GetProductCounts()` returns the total.

Geometry failures throw `IfcGeometryException`, which derives from `IfcException`.

Both `PrepareGeometry` and `PrepareGeometryBatches` default to
`CurveQualityOptions.Adaptive` (0.5 mm chord error, 0.35 radians).
To override it, set `GeometryOptions.CurveQuality = new CurveQualityOptions {
ChordErrorMetres = 0.001 }`. For custom settings, `MaxAngleRadians` defaults to 0.1
and `MaxSegments` to 4096. A cap never weakens sampling: with `Off` or
`BestEffort` the capped product is excluded (`resource_limit` in the report),
and `Strict` throws. Batch failure ownership retains its existing contract.
This controls sampling, not final-mesh distance after cleanup and float32
conversion. Null keeps legacy sampling. See the
[shared quality contract](../../docs/native-geometry.md#optional-curve-sampling-in-the-zig-core).

Model and prepared geometry owners implement `IDisposable` through `SafeHandle`.
Disposal is idempotent. Entity attribute access after model disposal and geometry
access after geometry disposal throw `ObjectDisposedException`. Owned snapshots
survive disposal. Internal handle leases protect borrowed native buffers through
the entire managed copy.

Any number of threads may use one `IfcModel` at once, and no call waits for another:
an application can read attributes while geometry is prepared or a file is validated.
The exception is the first `QuerySemanticBatch` or `QueryAnalytic`, which builds an index
that later queries share. A query that waits for this cannot be cancelled until the index is there. `Dispose` does not wait either. Running calls finish and
later ones throw. Calls on an edit model take turns.

Two `IfcEntityRef` values are equal when they come from the same reader and have the
same Express ID, so they work as keys of a dictionary or a set.

Pass a `CancellationToken` to `PrepareGeometry`, `QuerySemanticBatch`, `QueryAnalytic`,
`ProjectMetadata` or the tables. Opening an `IfcModel` cannot be cancelled.
Cancellation is cooperative between products, so one expensive product may delay it. Cancellation releases
partial native output and leaves the model usable. The synchronous call can run
on `Task.Run` when a host needs a responsive UI. No Rhino host is required.

## Edit bases, edit lists and edited models

The Grasshopper edit plan's .NET layer (E3 in
[`grasshopper-edit.md`](../../docs/plans/grasshopper-edit.md#69-e3-as-implemented))
wraps the native frozen base, overlay and edit-list calls:

```csharp
using var source = IfcEditBase.Open("building.ifc");
var list = new IfcEditList()
    .SetAttribute(storeyGuid, "Name", IfcEditValue.Text("Level 01"))
    .SetProperty(wallGuid, "Pset_WallCommon", "FireRating", IfcEditValue.Text("60min"));
using IfcEditedModel edited = source.Apply(list, new() { Seed = seed });
IfcApplyReport report = edited.Report;          // per input edit, AffectedProducts, JSON
IfcExportOutcome written = edited.Export("out.ifc");
```

- `IfcEditBase.Open(path | bytes)` opens and freezes the file at revision zero.
  `IfcEditBase.Attach(IfcModel)` freezes an open reader's own opening
  bytes instead (M5 hybrid attach): it never reads the path again, does not
  copy the source a second time, and survives disposal of the `IfcModel`,
  whose native state the base keeps until the base and every edited model
  over it are disposed.
  `Apply` opens a fresh overlay, applies every layer in one staged
  transaction and publishes once. In fail mode (the default) any refused
  edit publishes nothing and throws `IfcEditListRefusedException` with the
  full report; `SkipRefused` emits the rest. A failure or cancellation before
  publication leaves no overlay.
- `IfcEditList` is an immutable value with no handle. Builder methods return a
  new list. `ToCanonicalBytes()` is the native canonical form (the request key
  and the saved form), and `Parse` validates through the native parser. A
  parsed list keeps the document's input order, so report indices match an
  Apply of the document itself. A non-finite real64 parses and is refused
  with `ValueKind` at Apply, as in the C API.
- `IfcEditedModel` implements `IIfcReader`, like `IfcModel`, and has no mutating
  member. It adds the property helper reads (`FindPropertyByName`,
  `FindPropertiesByName`, `VisiblePropertyUsers`, `PrepareReferenceIndex`),
  `GetSourceDigest`, `GetState`, `WriteTo(Stream)` (64 KiB pull save, nothing
  acknowledged) and `Export`. Geometry, analytics and georeferencing read the
  unedited base while `Report.GeometryChanged` is clear; entity references
  reached from those reads show base values. The first base read holds a full
  copy of the source plus a second index for the life of the base core. When `Report.GeometryChanged`
  is set (a storey `Elevation` edit or a deleted opening, for example), the
  first geometry read parses the edited model's own bytes once and keeps that
  projection until the edited model is disposed.
  `Validate` refuses edited content (`UnsupportedOperation`): validate the
  exported file.
- `Export` writes a temporary beside the destination and installs it
  atomically. It leaves the saved revision and dirty flag unchanged. The
  outcome's byte count and SHA-256 come from the write; the file is not read
  again. `IfcExportOptions` take an expected destination key
  (`IfcDestinationKey.Identify`), an expected destination SHA-256 or
  `NoReplace`.
- Disposal order is free. Disposing a base with live edited models defers its
  native release until the last one is disposed. Reads may run on any thread
  and race with `Dispose`: each completes or throws `ObjectDisposedException`.

## Live editing

Open a record-backed session directly, or attach an already opened
reader with `IfcModel.BeginEditing()`. An attachment uses the reader's
opening bytes and owns a lease on them until the edit store releases them.

```csharp
using var model = IfcEditModel.Open("input.ifc");
model.SetAttribute(9, "Name", IfcEditValue.String("Exterior"),
    expectedRevision: model.GetRevision());
IfcExportOutcome saved = model.Save("reviewed.ifc");
```

See [named edits, membership moves and referrers](../../docs/general-edits.md)
for a containment move using `Referrers` and `UpdateRelationshipMembers`.

`IfcEditModel` implements `IIfcReader` and supports explicit transactions,
history, property and relationship edits, safe deletion, authoring,
live validation, and buffered, streamed and atomic path saves.
`Save` marks the model saved. After any failure the old file is in place and
the model stays unsaved. Saves, exports and `IfcDestinationKey.Identify` take
turns while they check or replace a destination, also when the paths differ. A
waiting save sees a cancellation when its turn comes.
Dispose an uncommitted transaction to abort it. `HistoryBytes` is only in
`GetState()`, not in the state of each mutation result. Buffered saves use
`MarkSaved` after delivery. Stream saves acknowledge after flushing. With `markSaved: false`, the caller
owns the returned receipt and can acknowledge after flushing the destination.
`WriteTo` and `WriteToAsync` copy one chunk at a time into a reusable pooled
buffer sized for the actual payload. Set `chunkSize` to 0 for 64 KiB or
supply up to 1 MiB. Dispose the returned `IfcStreamSave` after use. On
sink failure the model stays unsaved and the stream may contain a prefix.

`StampHeader` and `IfcBootstrapOptions.Header` keep the existing header values for
any omitted (`null`) optional field (`Authors`, `OriginatingSystem`, `Description`,
`Organizations`, `PreprocessorVersion`), defaulting to a single empty author or
`"SlopIfc"` when the model has none. `IfcEditValue` supports value equality via
`==`, `!=` and `Equals`, and implicit conversions from `null` string or array
values produce `IfcEditValue.Omitted` (`$`).

`AddQuantitySet` accepts the same request as `AddPropertySet`. Use typed
length, area, volume, count, mass or time measures to choose the quantity
class. `FindPropertyByName` and `SetProperty` also work on simple quantities.

```csharp
model.AddQuantitySet(new([wallId], "Qto_WallBaseQuantities",
    [new("NetSideArea", IfcEditValue.Typed("IFCAREAMEASURE", IfcEditValue.Real(12.5)))]));
model.SetProperty(wallId, "Qto_WallBaseQuantities", "NetSideArea", IfcEditValue.Real(13));
```

`AddStoreys(buildingId, [new("Upper", 3.5)])` returns the added storey IDs in
`CreatedIds.RowIds`. Elevations are building-local Z offsets in project units.
Use `IfcProductKind.Space` in `AddProducts` to aggregate an `IfcSpace` under its storey.
Use `AddSweptSolids` with a polyline profile for the room geometry, set `Names`
for `Name`, and set `LongNames` for `LongName`. IFC2X3 requires an existing
OwnerHistory ID for storeys and products.

Geometry, analytics and georeferencing read a projection of the committed
revision: its saved bytes opened by a reader, built on first use and
rebuilt after each commit. Edited and created content renders live; a
model from `IfcEditModel.Create` prepares the products it authors. Owned
geometry snapshots report their rendered revision and whether it was stale
when copied.
Opening or attaching through the edit store preserves extension records and
their references. Read them by type name or attribute position, and edit the
schema-defined entities in the same file. Editing an extension record returns
`EntityNotEditable`. A live extension reference can block deletion of its
target and appears in the referrer list.

`IfcEditModel.Validate()` includes the version 2 `omissions` list of unchecked
rules. Validation checks inverse relationship bounds. Supplying a `workBudget` retains
version 1 accounting and report fields for existing callers.

## Typed creation and bulk transactions

`CreateTyped` accepts plain strings, integers, doubles, booleans and arrays. A null
tuple entry omits the attribute. Use `IfcEditValue.Reference` for an Express ID
and `IfcEditValue.Enumeration` for an enumeration. `CreateNamed` resolves inherited
and derived slots against the current schema.

```csharp
using var tx = model.BeginTransaction();
var direction = tx.CreateTyped("IfcDirection", [new[] { 0.0, 0.0, 1.0 }]);
var material = tx.CreateNamed("IfcMaterial", new Dictionary<string, IfcEditValue?> { ["Name"] = "Oak" });
tx.Publish();
var name = model.Find(material)!.Value.GetAttribute("Name").Text;
```

The transaction also accepts `AddStoreys`, `AddSweptSolids`, `AddMappedItems`,
`AddTriangleMeshes`, `AddAnalyticBreps` and `AddProducts`. They return provisional
`IfcCreatedIds` directly. Use `RowIds` in the next call and publish once. Unpublished
IDs may be invalid after an abort. The bulk byte columns accept constants from
`IfcProfileKind`, `IfcSweepKind` and `IfcProductKind`. For products and storeys,
supply one compressed IFC GlobalId per row in `GlobalIds` or the storey
`globalIds` argument, omitting `RandomBytes`. `PlacementIds` follows row order.
`IfcBootstrapOptions.GlobalIds` accepts the project ID followed by the site,
building and storey IDs when `Spatial` is set. Relationship IDs are derived
from the child IDs.

For concrete IfcElement classes or IfcSpace, specify `IfcProductColumns.TypeNames`
such as `["IfcPile", "IfcDoor"]`. Optional columns `Tags`, `ObjectTypes`,
`PredefinedTypes`, `LongNames`, `OverallHeights`, `OverallWidths` and
`ExtraRepresentations` use one entry per product, with null for omitted values.
Use `IfcMappedItemColumns.RepresentationMap` to reuse an existing map in place
of `Items`. A parent element in `Containers` groups new parts into an assembly.
For openings, supply the host element in that column to create the void relationship.
Each extra representation must be an unassigned IfcShapeRepresentation ID.

### Share a shape between products

In IFC4 or IFC4X3, pass one live `IfcProductDefinitionShape` ID per row in
`Shapes`. Repeat an ID wherever products should share the entire definition.
Each product keeps its own placement, attributes and GlobalId. The definition
can come from an existing product's `Representation` or from the same transaction.
This example uses a swept solid ID in `solid` and bootstrap IDs in `seed`.

```csharp
using var tx = model.BeginTransaction();
var body = tx.CreateTyped("IfcShapeRepresentation", [
    IfcEditValue.Reference(seed.BodyContext), "Body", "SweptSolid",
    IfcEditValue.List([IfcEditValue.Reference(solid)])]);
var shape = tx.CreateTyped("IfcProductDefinitionShape", [
    null, null, IfcEditValue.List([IfcEditValue.Reference(body)])]);
var panels = tx.AddProducts(new()
{
    TypeNames = ["IfcCovering", "IfcCovering"], PredefinedTypes = ["FLOORING", "FLOORING"],
    Containers = [seed.Storey, seed.Storey], Placements = new([0, 0, 0, 1, 0, 0]),
    Shapes = [shape, shape],
});
tx.Publish();
```

Omit `Items`, `ItemOffsets` and `ExtraRepresentations` for the entire batch.
`BodyContext` is optional and checked when supplied. Use a separate batch for
products that need generated representations. IFC2X3 requires a separate
definition per product and rejects `Shapes`.

Prepared geometry, copied snapshots, batches and cumulative iterator counts expose
`Products.OpeningFallbacks` (or `GetProductCounts().OpeningFallbacks` on the
iterator). Check this count alongside `LeftOut`. A host can appear in the mesh
even when some opening cuts failed.

## BIM authoring, IDS and clash checks

### Assign containers, types and materials

Pass a list of distinct Express IDs and one destination from the same model.
Each call is one undoable revision. Containment preserves world placement.
Mapped types refresh occurrence geometry and require an existing placement.

```csharp
model.SetContainer(wallIds, upperStoreyId);
model.SetType(wallIds, wallTypeId);
model.SetMaterial(wallIds, steelId);
```

### Edit an existing element

This .NET 8 console example creates a small IFC4 model, reopens it, then
widens and moves the door and thickens its host. It needs only a reference to
`SlopIfc`. For an existing file, open it with `IfcEditModel.Open(path)` and
use the element's Express ID.

```csharp
using System;
using SlopIfc;

using var source = IfcEditModel.Create(IfcEditSchema.Ifc4,
    new IfcBootstrapOptions("House") { Spatial = new("Site", "Building", "Ground") }, out var ids);
var wall = source.CreateStraightWall(ids.Storey, (0, 0), (6, 0), 0.2, 3, "Wall",
    bodyRgba: [0.7, 0.2, 0.1, 1], bodyStyleName: "Brick").Id("wall_id");
var door = source.PlaceHostedDoor(wall, 0.5, 0.9, 2.1, "D1").Id("door_id");
using var original = source.SaveBuffered();
using var model = IfcEditModel.Open(original.Bytes);
var before = model.RecognizeHostedDoor(door);
model.UpdateHostedDoor(door, width: 1.0, offsetAlongWall: 1.2, expectedRevision: before.Revision);
model.UpdateWall(wall, thickness: 0.3);
using var edited = model.SaveBuffered();
using var reopened = IfcEditModel.Open(edited.Bytes);
var after = reopened.RecognizeHostedDoor(door);
Console.WriteLine($"Door width changed from {before.Width} to {after.Width}");
```

Each command publishes one undoable revision. Omit an update argument or pass
`null` to preserve its value. Zero is an explicit value. Recognition reads a
snapshot without making an edit. Supply its `Revision` as `expectedRevision`
to reject a stale edit with `IfcStaleRevisionException`. Pass a
`cancellationToken` to cancel a command or query.

| Element | Create or place | Edit | Inspect |
| --- | --- | --- | --- |
| Wall | `CreateStraightWall` | `UpdateWall`, `JoinWalls`, `UnjoinWall`, `ClipWallToRoof`, `UnclipWall` | `RecognizeWall`, `RecognizeWallDetails` |
| Door | `PlaceHostedDoor` | `UpdateHostedDoor` | `RecognizeHostedDoor` |
| Window | `PlaceHostedWindow` | `UpdateHostedWindow` | `RecognizeHostedWindow` |
| Slab | `CreateSlab` | `UpdateSlab`, `AddSlabVoid` | `RecognizeSlab` |
| Flat or pitched roof | `CreateRoof` | `UpdateRoof` | `RecognizeRoof` |
| Gable roof | `CreateGableRoof` | `UpdateGableRoof` | `RecognizeGableRoof` |
| Room | `CreateSpace` | `UpdateSpace` | `RecognizeSpace`, `DetectRoomBoundary` |
| Storey | `CreateStorey` | `UpdateStorey` | `RecognizeStorey` |
| Curtain wall | `CreateCurtainWall` | `UpdateCurtainWall` | `RecognizeCurtainWall` |
| Grid | `CreateGrid` | `UpdateGrid` | `RecognizeGrid` |

`RecognizeWall` and `DetectRoomBoundary` return a `JsonElement`. The other
recognition methods expose typed properties and the original JSON in `Output`.
For example, `RecognizeWallDetails(wall).ConnectedWallIds` lists joined walls.

Use `model.UpdateWall(corridor, (0, 0.525), (9, 0.525), joints: "keep")` to
extend or shorten joined partitions along their axes. Pass `joints: "part"`
to disconnect all neighbours. Omitting `joints` retains the existing rejoin
distance limit. One undo restores the whole edit.

On the result, `Ids("changed")` lists neighbours whose geometry changed and
`Ids("parted_from")` lists disconnected neighbours. With `"keep"`,
`Ids("left_behind")` identifies walls that could not follow, for example
because a door would no longer fit.

For a rigid group move, use `var moved = model.MoveElements([wallA, wallB], (1, 0, 0));`
in world axes and project length units. Owned elements follow. `moved.Ids()`
returns the selected roots in order. Internal joints and both end cuts survive.
Every nonzero move removes all boundary joints, even if the walls still touch.
`moved.Parted()` returns each deleted `RelationId` with its `MovedId` and `OutsideId`.

### Holes, axes and assemblies

Continue the console example with these edits to `model`. `AddSlabVoid`
appends one hole. `UpdateSlab` replaces the holes only when you pass `voids`.
Likewise, each supplied grid direction replaces that direction's axes. Pass
the existing `AxisId` to keep an axis when its tag or geometry changes.

```csharp
var slab = model.CreateSlab(ids.Storey, [(0, 0), (6, 0), (6, 4), (0, 4)], 0.2, "Floor").Id("slab_id");
model.AddSlabVoid(slab, [(1, 1), (1, 2), (2, 2), (2, 1)]);
model.UpdateSlab(slab, thickness: 0.25); // Keeps the hole.
model.UpdateSlab(slab, voids: []);       // Removes all holes.

var grid = model.CreateGrid(ids.Storey, "Grid",
    uAxes: [new("A", (0, 0), (0, 3))], vAxes: [new("1", (0, 0), (6, 0))]).Id("grid_id");
var axis = model.RecognizeGrid(grid).UAxes[0];
model.UpdateGrid(grid, uAxes: [new("A2", axis.Start, (0, 4), axis.AxisId)]);

var bay = model.CreateCurtainWall(ids.Storey, (0, 4), (6, 4), height: 3, columns: 2, rows: 2,
    mullionWidth: 0.06, mullionDepth: 0.1, transomHeight: 0.05, panelThickness: 0.02,
    name: "Bay").Id("curtain_wall_id");
model.UpdateCurtainWall(bay, columns: 3);
Console.WriteLine($"Panels after resizing: {model.RecognizeCurtainWall(bay).PlateIds.Count}");
```

### IDs, colours and units

`IfcBimResult.Id()` reads a plain `id`. You can also use the command's specific
key, such as `Id("roof_id")`, `Id("space_id")`, `Id("storey_id")`,
`Id("slab_id")` or `Id("wall_id")`. For a gable roof use `roof_id`, `slab1_id`
and `slab2_id`. For a hosted door use `door_id`. The original fields remain
available through `Id` and `Output`.

`ExecuteBimCommand` accepts native BIM v1 JSON such as
`{"query":"recognize_wall","input":42}`. Unknown fields are refused.
Commands that create GlobalIds use OS entropy by default. For reproducible
IDs, supply `randomBytes` (`random_bytes` in JSON). An undersized buffer
raises `IfcEditException` with `Details.RequiredRandomBytes`, including
when adding members and plates to a curtain wall.

Walls, slabs, both roof types and spaces accept `bodyRgba` at creation.
Supply a nonblank `bodyStyleName` with the colour to name the surface style.
Windows and curtain walls accept `frameRgba` and `glassRgba`. Doors accept
`frameRgba` and `panelRgba`. Each colour contains four components in 0..1,
with alpha 1 for opaque. Slabs accept `predefinedType: IfcSlabType.Landing`
and default to `IfcSlabType.Floor`.

Linear coordinates and dimensions in BIM helpers (`IfcPlanPoint`, wall/slab/roof/space
sizes, `PlaceHostedWindow`/`PlaceHostedDoor` offsets, and `IfcPlacementFrame.Position`)
use project length units. Omitting `frameWidth` or `frameDepth` on `PlaceHostedWindow`
or `PlaceHostedDoor` defaults to 0.05 m and 0.08 m scaled to the project length unit.
`PlaceGeometry` and `ReplaceProductGeometry` place or swap a single Z-up metre triangle
mesh (`IfcGeometryAsset`), scaling mesh vertices to project length units (`Closed = true`
emits an `IfcTriangulatedFaceSet` with `Closed=.T.` in IFC4/IFC4X3 or an `IfcFacetedBrep`
in IFC2X3).

### IDS and clash checks

```csharp
var wall = model.CreateStraightWall(storey, (0, 0), (5, 0), 0.2, 3, "Wall").Id("wall_id");
model.PlaceHostedWindow(wall, 1, 0.9, 1.2, 1.2, "W1");
IfcIdsReport ids = model.EvaluateIds(File.ReadAllText("rules.ids"));
IfcClashReport clashes = model.DetectClashes(setA: [wall], options: new() {
    Geometry = new() { CurveQuality = new() { ChordErrorMetres = 0.0005, MaxAngleRadians = 0.35 } }
});
```

`EvaluateIds` compiles IDS 1.0 XML in managed code (or takes a reusable
`IfcIdsProgram`) and runs it natively on `IfcEditModel`, `IfcEditBase` and
`IfcEditedModel`. Each specification lists its failed entity IDs and reasons.
`DetectClashes` (or `IfcClashDetector.Detect` for any `IIfcReader` or an
existing `IfcPreparedGeometry`) finds hard clashes and, when `Clearance` is set,
near misses. Optional sets A and B narrow the pairs. When both are supplied,
automatic geometry preparation selects their union unless you provide your own
`Geometry.ExpressIds`. With only one set, the other side includes all eligible
products. Each clash reports both
elements, its depth or gap, a contact point and its bounds in metres. Edited
and live models are checked at their committed revision.

To test a cupboard's service space against the other products' default geometry,
use `model.DetectClashes([cupboardId], options: new() { RepresentationA = "Clearance" })`.
`RepresentationA`, `ContextIdA` and `TargetScaleA` override the corresponding
`Geometry` fields independently. Use the B suffix for the other side.
Findings keep canonical product order. When diagnostics are enabled,
`GeometryReportA` and `GeometryReportB` share one report for equal selectors.
Distinct selections can retain two meshes during detection. The overload for
already prepared geometry rejects selectors.

## Compare revisions

```csharp
using var model = IfcEditModel.Open("input.ifc");
model.RetainPoint("before-review");
model.SetAttribute(9, "Name", IfcEditValue.String("Exterior"));
using var before = model.AcquireView(IfcViewSelector.Named("before-review"));
using var after = model.AcquireView(IfcViewSelector.Current);
using var comparison = IfcComparison.Compare(before, after, cancellationToken: cancellationToken);
var page = comparison.GetPage(IfcComparePageKind.Entries, new() { Rows = 50 });
```

`AcquireView` also accepts `Original`, `Saved` and `Revision(stamp)`.
`IfcEditBase.View` pins the frozen base and `IfcEditedModel.View` pins its
applied revision. Every read acquires a native snapshot pin. Each owner has
eight snapshot slots. Dispose every result, and never chain a read such as
`edited.View.Stamp`.

Named points survive `ClearHistory`. Call `ReleasePoint` with the name or
revision stamp when the point is no longer needed.

Pass `page.NextCursor` with the same kind and filter to continue. `JsonBytes`
contains the native page, and `Rows` preserves its decimal-string Express IDs.
`ReadValue` copies a verbatim STEP chunk using a side, `ulong` Express ID,
and attribute index. `FastPathOff` forces the full comparison in
`IfcCompareOptions`.

You can dispose both views after `Compare` returns. Disposing either owner
aborts active comparisons and waits until they release their pins on both
owners. An aborted comparison and subsequent page or value reads throw
`IfcCompareException` with `Code` equal to `ClosedModel`. Already returned
summaries, pages and value bytes stay readable. Caller cancellation of
`Compare` throws `IfcCompareException` with `Code` equal to `Cancelled`.
If the `Dispose` wait is interrupted, it drains the comparison leases before
rethrowing `ThreadInterruptedException`.
Calling `Dispose` synchronously from a Compare admission callback throws
`IfcCompareException` with `Code` equal to `InvalidState`. An admission callback
must not close any edit model, and must not wait, directly or indirectly (for example
by joining another thread), for any edit-model close. A close waiting for
this comparison proceeds after the callback returns.

Compare observes close at the next checkpoint. It checks at record, value,
row and page-entry boundaries and in bounded batches of simple iterations.
The wait is bounded by work on the largest single record, aggregate, row or
page entry and does not grow with model size. Byte loops that already poll use
64 KiB checkpoints as an implementation detail. Shared STEP parsing processes
a token or value atomically. Bulk zeroing and freeing of compare-owned buffers
and scanning empty words or slots of compare-owned bitsets and hash tables are
not counted. Raising the depth limit raises the bound for cycle detection
along the active record path proportionally.
Native close releases the comparison's pins before failed comparison teardown.
Managed `Dispose` also waits for its comparison leases to unwind.
Disposing a revoked comparison reclaims its owned report memory.

## Geometry batches

```csharp
using var model = IfcModel.Open("building.ifc");
using var batches = model.PrepareGeometryBatches(
    new GeometryOptions { Diagnostics = GeometryDiagnosticMode.BestEffort, DiagnosticCapacity = 32 },
    new GeometryBatchOptions { TargetBytes = 1024 * 1024 },
    cancellationToken);
foreach (var batch in batches)
    Consume(batch); // owned managed arrays; the native batch has already been released
var report = batches.GetReport();
var memory = batches.GetMemoryStats();
```

`IfcGeometryBatches` is a single-pass synchronous stream. `Next()` returns a copied
`GeometrySnapshot`, or null at exhaustion. Enumeration consumes the same stream
and does not restart it or dispose it. Use `using` or explicit `Dispose()` even
after exhaustion or an early `break`; this releases native caches and the parser
lease. Existing iterators can finish after model disposal, while new model calls
throw `ObjectDisposedException`. Arrays and report snapshots survive both owners.

Selection and geometry flags use the same `GeometryOptions` as full snapshots.
Each batch has its own origin, bounds and local indices: apply `WorldFromModel`
and remap indices when combining batches. Batch snapshots do not copy reports
automatically; `GetReport()` returns owned cumulative coverage for work attempted
so far. Batches always collect best-effort counters, including when `Diagnostics`
is `Off`. Enable `BestEffort` or `Strict` to request bounded detail records with
`DiagnosticCapacity`. Strict mode rejects incomplete output.

`GeometryBatchOptions` expresses native byte budgets. A whole product may exceed
`TargetBytes` while still fitting `OutputLimitBytes`; products are never split.
The target must be positive and no larger than the output limit. Output, scratch
and context limits must be positive; zero does not select defaults. The scratch
limit is for one product, not for all workers together.
The [shared batch contract](../../docs/geometry-batches.md)
describes packing overlap and allocation capacity accounting. Input storage,
managed arrays, report snapshots and allocator bookkeeping are outside the caps.
`GetMemoryStats()` reports native capacities, including peak consumer-pinned batch
bytes. Current consumer-pinned bytes return to zero before each successful pull
returns; retaining managed snapshots increases managed memory separately.

`Cancel()` is safe from another thread, and the optional `CancellationToken`
requests the same cooperative cancellation. Cancellation can wait for a costly
individual geometry operation. Native failures make subsequent pulls fail, while
earlier snapshots stay valid. With `Off` or `BestEffort`, failures that belong to
one product do not fail the pull: an unsupported or malformed Boolean, a cycle or
the 65,536-node Boolean limit skips only that item (the product's other items
are kept and it is reported as partial), and a failed final precision check, a
per-item work or size limit or a curve segment cap excludes the whole product.
A value that cannot be read, such as `nan`, excludes the products that
[need its record](../../docs/geometry-diagnostics.md#damaged-values); for
`PrepareGeometry` this requires `BestEffort`. `Strict` throws. `IfcGeometryException.Report` retains available
coverage; cancellation uses `OperationCanceledException` with an owned report in
`Data["GeometryReport"]`. Reports and memory remain readable after a native failure
until disposal. A failed managed copy disposes the iterator to prevent skipping a
batch on retry. Pulls and report reads of one iterator take turns. Cancellation and
disposal do not wait for a running pull, and other calls on the model do not either.

Strict render preparation can accept bounded final placement quantization above the declared precision `P` (up to the 0.1 mm positional allowance when `P` is smaller); see the [render precision contract](../../docs/geometry-diagnostics.md#render-precision-contract) for route-specific source guarantees and thin-feature/shading trade-offs.

## Measurements and limits

The clean consumer is an integration smoke check on a small fixture, not a
benchmark. Pass another IFC path to it after local package restoration to try a
specific model.

.NET interop follows Microsoft's [native loading guidance](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/native-library-loading)
and [SafeHandle guidance](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/best-practices).
The native contract and status codes are documented in [native ABI](../../docs/native-abi.md).

`IfcModel.GetGeoreferencing()` returns an owned `JsonElement` with per-operation
statuses and column-major double matrices. It does not change render coordinates.
See [georeferencing and matrix composition](../../docs/georeferencing.md).

`model.ReadProperties()` reads every property and quantity set of every product
into flat rows, exposed as spans. Strings are decoded only when asked for. `Find`
looks up one property of one product:

```csharp
var table = model.ReadProperties();
foreach (ref readonly var product in table.Products)
{
    if (table.Find(product, "Pset_WallCommon", "ThermalTransmittance") is not { } property) continue;
    var value = table.Values(property)[0];
    var text = value.Kind switch
    {
        IfcTableValueKind.Omitted => "no value",
        IfcTableValueKind.Real => value.Real.ToString(CultureInfo.InvariantCulture),
        IfcTableValueKind.Integer => value.Integer.ToString(CultureInfo.InvariantCulture),
        _ => table.GetString(value.Text),
    };
    Console.WriteLine($"#{product.ExpressId} {text}");
}
```

An occurrence wins over its type: `Find` returns the product's own property if it
has one, even without a value, and otherwise the property of its type. If you walk
the rows yourself, `AssignmentsOf` gives the sets of the type first and the
product's own sets after them, so let a later property replace an earlier one with
the same set and property name. `IfcPropertyKind` says which values each kind has,
and numbers are in the authored unit.

`model.ReadColumns(ids, ["GlobalId", "Name", "type"])` reads attributes of many
entities the same way, one span per column. Both work on edited models and return
a copy that does not change with the model.
`model.QuerySemanticBatch(ids)` returns properties, quantities, materials
and project units as records. See the
[shared semantic contract](../../docs/semantic-queries.md).
