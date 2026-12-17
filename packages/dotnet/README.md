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
native package versions agree, and packs `out/dotnet/packages/SlopIfc.0.2.1.nupkg`.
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

The `.NET binding` workflow routes every PR by affected paths. Relevant PRs
build the native library and run the managed tests on Linux x64 (Pure build
runs the native ABI tests). It does not run on main pushes or on a schedule.
Full macOS/Windows/ARM runs happen on published releases and when you start
them with `gh workflow run dotnet.yml --ref <branch>` (and
`gh workflow run pure-build.yml --ref <branch>`), which you should do before
risky merges and every release. The five-host pipeline builds and
runs managed tests on each supported host, assembles one package, then installs
that package on all five hosts. A successful cross-compilation alone does not
verify native loading on the target OS.

## Scope

The binding remains independent of RhinoCommon and Grasshopper. The separate
[`SlopIfc.Rhino`](SlopIfc.Rhino/) adapter converts prepared meshes, and
[`SlopIfc.Grasshopper`](SlopIfc.Grasshopper/README.md) supplies the Grasshopper
beta and Yak packaging.

## Public releases

Publishing a stable GitHub release runs the same build, package and clean-consumer
checks on its tag, checks that the tag matches every package version, and then
pushes that exact tested `.nupkg` to nuget.org. Manual validation runs and
prereleases never publish. A failed publish job can be rerun without rebuilding
the package.

Before the first public release, the package owner must configure
[NuGet trusted publishing](https://learn.microsoft.com/en-us/nuget/nuget-org/trusted-publishing)
for repository owner `aectooling`, repository `slopifc`, workflow `dotnet.yml`,
environment `nuget`, and package `SlopIfc`. Set the `NUGET_USER` secret in that
GitHub environment to the owner's NuGet profile name. The workflow requests a
short-lived credential only after every consumer check passes. It does not
require a stored NuGet API key. Environment protection rules can control release
approval. Public publishing is unverified until this account setup and a release
run succeed.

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
`GetAttribute(2)` reads an attribute descriptor; `GetAttribute(2, 0)` reads its
first child. Lists and typed wrappers report child counts without recursively
building managed graphs. Text is UTF-8. Express IDs use `ulong`; type IDs are
schema-specific, with `uint.MaxValue` for unknown extension types.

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

Set `GeometryOptions.CurveQuality = new CurveQualityOptions {
ChordErrorMetres = 0.001 }` for optional physical curve sampling in either
`PrepareGeometry` or `PrepareGeometryBatches`. `MaxAngleRadians` defaults to 0.1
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
the entire managed copy. Calls on one model are serialized, while independent
models can operate concurrently.

Pass a `CancellationToken` to `PrepareGeometry`. Cancellation is cooperative
between products, so one expensive product may delay it. Cancellation releases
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
  `IfcEditBase.Attach(IfcModel)` freezes an open eager reader's own opening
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
  copy of the source plus a second, eager parse for the life of the base
  core: several hundred MB on a 562 MB model. When `Report.GeometryChanged`
  is set (a storey `Elevation` edit or a deleted opening, for example), the
  first geometry read parses the edited model's own bytes once and keeps that
  projection until the edited model is disposed.
  `Validate` refuses edited content (`UnsupportedOperation`): validate the
  exported file.
- `Export` uses M5's temporary, destination slot and atomic install in
  delivery-only mode. It returns no receipt and leaves the saved revision and
  dirty flag unchanged. `IfcExportOptions` take an expected destination key
  (`IfcDestinationKey.Identify`), an expected destination SHA-256 or
  `NoReplace`.
- Disposal order is free. Disposing a base with live edited models defers its
  native release until the last one is disposed. Reads may run on any thread
  and race with `Dispose`: each completes or throws `ObjectDisposedException`.

## Live editing

Open a record-backed session directly, or attach an already opened eager
reader with `IfcModel.BeginEditing()`. An attachment uses the eager reader's
opening bytes and owns a lease on them until the edit store releases them.

```csharp
using var model = IfcEditModel.Open("input.ifc");
model.SetAttribute(9, "Name", IfcEditValue.String("Exterior"),
    expectedRevision: model.GetRevision());
using var publication = model.Save("reviewed.ifc");
```

`IfcEditModel` implements `IIfcReader` and supports explicit transactions,
history, property and relationship edits, safe deletion, authoring,
live validation, and buffered, streamed and atomic path saves.
Dispose an uncommitted transaction to abort it. Buffered saves use
`MarkSaved` after delivery. Stream saves acknowledge after flushing. With `markSaved: false`, the caller
owns the returned receipt and can acknowledge after flushing the destination.

`AddStoreys(buildingId, [new("Upper", 3.5)])` returns the added storey IDs in
`CreatedIds.RowIds`. Elevations are building-local Z offsets in project units.
Use kind `8` in `AddProducts` to aggregate an `IfcSpace` under its storey.
Use `AddSweptSolids` with a polyline profile for the room geometry, set `Names`
for `Name`, and call `SetAttribute` for `LongName`. IFC2X3 requires an existing
OwnerHistory ID for storeys and products.

Geometry, analytics and georeferencing read a projection of the committed
revision: its saved bytes parsed by an eager reader, built on first use and
rebuilt after each commit. Edited and created content renders live; a
model from `IfcEditModel.Create` prepares the products it authors. Owned
geometry snapshots report their rendered revision and whether it was stale
when copied.
Opening or attaching through the edit store preserves extension records and
their references. Read them by type name or attribute position, and edit the
schema-defined entities in the same file. Editing an extension record returns
`EntityNotEditable`. A live extension reference can block deletion of its
target and appears in the referrer list.

## BIM authoring, IDS and clash checks

`ExecuteBimCommand` runs one BIM v1 command or query as JSON, e.g.
`{"command": "create_straight_wall", "input": {"storey_id": 7, "start": [0, 0], ...}}`.
Fields are the native snake_case names. Unknown fields are refused, and a
missing `random_bytes` is drawn from the OS. Typed helpers cover common steps:
`CreateStraightWall`, `PlaceHostedWindow`, `PlaceHostedDoor`, `CreateSlab`,
`CreateRoof`, `CreateGableRoof`, `CreateSpace`, `CreateStorey`, `JoinWalls`,
`RecognizeWall` and `DetectRoomBoundary`. Each command is one undoable
revision and honours `expectedRevision`. `PlaceGeometry` and
`ReplaceProductGeometry` place or swap a single Z-up metre triangle mesh.

```csharp
var wall = model.CreateStraightWall(storey, (0, 0), (5, 0), 0.2, 3, "Wall").Id("wall_id");
model.PlaceHostedWindow(wall, 1, 0.9, 1.2, 1.2, "W1");
IfcIdsReport ids = model.EvaluateIds(File.ReadAllText("rules.ids"));
IfcClashReport clashes = model.DetectClashes(setA: [wall]);
```

`EvaluateIds` compiles IDS 1.0 XML in managed code (or takes a reusable
`IfcIdsProgram`) and runs it natively on `IfcEditModel`, `IfcEditBase` and
`IfcEditedModel`. Each specification lists its failed entity IDs and reasons.
`DetectClashes` (or `IfcClashDetector.Detect` for any `IIfcReader` or an
existing `IfcPreparedGeometry`) finds hard clashes and, when `Clearance` is set,
near misses. Optional sets A and B narrow the pairs. Each clash reports both
elements, its depth or gap, a contact point and its bounds in metres. Edited
and live models are checked at their committed revision.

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
and context limits must be positive; zero does not select defaults. Cache storage
is part of the context limit. The [shared batch contract](../../docs/geometry-batches.md)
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
the 64-level Boolean nesting limit skips only that item (the product's other items
are kept and it is reported as partial), and a failed final precision check, a
per-item work or size limit or a curve segment cap excludes the whole product.
`Strict` throws. `IfcGeometryException.Report` retains available
coverage; cancellation uses `OperationCanceledException` with an owned report in
`Data["GeometryReport"]`. Reports and memory remain readable after a native failure
until disposal. A failed managed copy disposes the iterator to prevent skipping a
batch on retry. All pulls, report reads, native batch releases and disposal share
the model's lock; cancellation does not wait for that lock.

Strict render preparation can accept bounded final placement quantization above the declared precision `P` (up to the 0.1 mm positional allowance when `P` is smaller); see the [render precision contract](../../docs/geometry-diagnostics.md#render-precision-contract) for route-specific source guarantees and thin-feature/shading trade-offs.

## Measurements and limits

The clean consumer is an integration smoke check on a small fixture, not a
benchmark. Pass another IFC path to it after local package restoration to try a
specific model.

.NET interop follows Microsoft's [native loading guidance](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/native-library-loading)
and [SafeHandle guidance](https://learn.microsoft.com/en-us/dotnet/standard/native-interop/best-practices).
The native contract and status codes are documented in [native ABI v1](../../docs/native-abi.md).

`IfcModel.GetGeoreferencing()` returns an owned `JsonElement` with per-operation
statuses and column-major double matrices. It does not change render coordinates.
See [georeferencing and matrix composition](../../docs/georeferencing.md).

`model.QuerySemantics([42], includeType: true)` returns an owned `JsonElement`
containing authored properties, quantities, materials and units with provenance.
IDs and integers are decimal strings; the result survives model disposal.
See the [shared semantic contract](../../docs/semantic-queries.md).
