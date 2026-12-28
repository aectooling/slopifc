# Clash checks across IFC readers

Use one detection call for a set of open readers. No file merge or manual
metadata table is needed.

```csharp
using SlopIfc;

using var structure = IfcModel.Open("structure.ifc");
using var services = IfcModel.Open("services.ifc");
IIfcReader[] readers = [structure, services];
var report = IfcClashDetector.Detect(readers,
    new IfcClashOptions { HardClashTolerance = 0.001, Clearance = 0.005 },
    betweenModelsOnly: true);

foreach (var hit in report.Clashes)
{
    var a = hit.ElementA;
    var b = hit.ElementB;
    Console.WriteLine($"{a.ModelId}#{a.ExpressId} {a.Name} / {b.ModelId}#{b.ExpressId} {b.Name}");
}
```

Each element belongs to the reader at its zero-based `ModelId`. EXPRESS IDs,
GlobalIds, names, classes and storeys come from that reader. Hosted, connected
and same-assembly exclusions apply within a reader. The default checks all
pairs. `betweenModelsOnly` skips pairs in the same reader before triangle
tests, relationship counts and the findings limit. Work and findings limits
apply to the whole scene. MemoryLimitBytes covers detection, including map
metadata, and excludes preparation. All prepared meshes coexist during detection.

## Coordinates

Automatic alignment includes supported IFC2X3 `ePSet_MapConversion` reports.
It uses local engineering metres when no reader declares a
coordinate operation. Otherwise every reader must have one supported operation
on its sole 3D root, with a nonblank matching projected CRS name. Known geodetic
and vertical datums, projections and zones must agree. Comparisons ignore
surrounding ASCII whitespace and ASCII letter case. A separate 2D plan context
is allowed. The detector cannot reproject between CRSs or choose among multiple
operations. Mixed, invalid or ambiguous frames raise `IfcException`.

The detector uses [the georeferencing matrix](georeferencing.md) on engineering
metres and converts the target map unit to metres once. Origins and instance
translations stay in double precision. Contact points, witnesses and bounds are
in map metres for aligned models. Tolerances and distances are always metres.

If the models already share an engineering frame and their map declarations
should be ignored, pass `alignment: IfcClashAlignment.Local`. The single-reader
and supplied-geometry overloads keep their existing coordinates. Supplied
geometry still uses the caller's float render matrices.

Reader checks always allow internal rebasing, even with
`Geometry.CoordinateToOrigin = false`. The private render buffers are discarded
after detection. Without rebasing, float render validation can discard a valid
product before its double-precision position reaches the clash engine. The
public geometry preparation setting still controls caller-visible buffers.

Each preparation still needs one render frame. Widely separated groups can
exceed its precision. Strict mode can fail with `IncompleteGeometry` even
when each group passes separately. Best-effort mode can skip products.
Check `ReaderReports` for skipped counts and `render_precision` diagnostics.
For example, the regression scene spans 20 km with a 1.1 mm overlap at one
end. Best effort retains both groups, while strict mode needs a selection
limited to the distant pair to verify that pair in isolation.

## Preparation and native ownership

Live and edited readers use the same projection rules as single-reader checks.
Common `Geometry` filters and selectors apply independently to each reader.
The .NET federation overload has no model-qualified A/B selection sets.
For example, `Geometry.ExpressIds = [18]` selects #18 in every reader that
contains it. Side-specific representation options are rejected. `ReaderReports` holds
preparation diagnostics by reader index when enabled. `OpeningFallbacks`
sums the preparations.

In C, pass an array of `SlopIfcClashReader` entries to
`slopifc_native_clash_detect_readers`. Each entry borrows a file and a geometry
options descriptor. Flags 1 and 2 select local alignment and between-model
pairs respectively. Supply an array of one report pointer per reader when
diagnostics are enabled. Close all non-null geometry reports even on failure.
The clash report owns its JSON and can outlive the files. Release it with
`slopifc_native_clash_report_close`.
