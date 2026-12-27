using System.Text;
using SlopIfc;

namespace SlopIfc.Tests;

internal static class Wave7BindingChecks
{
    internal static void Run(Action<bool, string> check)
    {
        CheckIssue169SurvivingParts(check);
        CheckIssue170RemoveProducts(check);
        CheckIssue174NullArrayConversions(check);
        CheckIssue172UnitsDefaultsAndClosedGeometry(check);
        CheckIssue121OptionalHeaderStampFields(check);
        CheckIssue126HeaderName(check);
        CheckIssue142EditValueEqualityOperators(check);
        CheckIssue176InvalidUtf8DetectionAndPreservation(check);
    }

    private static void Throws<T>(Action action, Action<bool, string> check, string message, Func<T, bool>? predicate = null)
        where T : Exception
    {
        try
        {
            action();
            check(false, $"expected {typeof(T).Name}: {message}");
        }
        catch (T error)
        {
            check(predicate is null || predicate(error), $"{message}: {error.Message}");
        }
    }

    private static void CheckIssue169SurvivingParts(Action<bool, string> check)
    {
        using var model = IfcEditModel.Open("""
            ISO-10303-21;
            HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
            #21=IFCPIPESEGMENT('0000000000000000000021',$,'Pipe',$,$,$,$,$,.RIGIDSEGMENT.);
            #22=IFCDISTRIBUTIONPORT('0000000000000000000022',$,'Inlet',$,$,$,$,.SINK.,.PIPE.,.CHEMICAL.);
            #23=IFCRELNESTS('0000000000000000000023',$,$,$,#21,(#22));
            #24=IFCSTAIR('0000000000000000000024',$,'Stair',$,$,$,$,$,$);
            #25=IFCBUILDINGSTOREY('0000000000000000000025',$,'G',$,$,$,$,$,.ELEMENT.,0.);
            #26=IFCSTAIRFLIGHT('0000000000000000000026',$,'Flight',$,$,$,$,$,$,$,$,$,$);
            #27=IFCRELAGGREGATES('0000000000000000000027',$,$,$,#24,(#26));
            #28=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000028',$,$,$,(#24),#25);
            ENDSEC;END-ISO-10303-21;
            """u8.ToArray());
        var flags = IfcRemoveProductFlags.Default | IfcRemoveProductFlags.CascadeFillings;
        var plan = model.RemoveProduct(24, flags, dryRun: true);
        check(plan.SurvivingPartIds is [26] && !plan.Applied && plan.State.UndoCount == 0 &&
            plan.RemovedIds is [24, 27, 28] && plan.UpdatedIds.Count == 0, "stair preview reports the flight");
        var applied = model.RemoveProduct(24, flags, expectedRevision: plan.Revision);
        check(applied.SurvivingPartIds is [26] && !applied.Change.TouchedIds.Contains(26UL) &&
            model.Find(26) != null && model.Find(27) == null, "flight stays without its stair link");
        check(model.Undo().SurvivingPartIds == null && model.Find(27) != null, "undo restores the link");
        Throws<IfcStaleRevisionException>(() => model.RemoveProducts([24, 21], expectedRevision: plan.Revision),
            check, "stale stair selection");
        var both = model.RemoveProducts([24, 21], dryRun: true);
        check(both.SurvivingPartIds is [22, 26], "sorted direct parts and ports");
        check(model.RemoveProducts([22, 21, 24, 26], dryRun: true).SurvivingPartIds is [],
            "explicitly removed parts yield an empty report");
        var mixed = model.RemoveProducts([24, 21, 26], dryRun: true);
        var batch = model.RemoveProducts([26, 21, 24], expectedRevision: mixed.Revision);
        check(mixed.SurvivingPartIds is [22] && batch.State.UndoCount == 1 &&
            model.Find(22) != null && model.Find(26) == null, "mixed selection leaves the port");
        model.Undo();
        var cascade = flags | IfcRemoveProductFlags.CascadeParts;
        var stair = model.RemoveProduct(24, cascade, dryRun: true);
        check(stair.RemovedIds is [24, 26, 27, 28] && stair.SurvivingPartIds is [] &&
            model.Find(26) != null, "cascade preview includes flight");
        var removed = model.RemoveProduct(24, cascade, expectedRevision: stair.Revision);
        check(removed.RemovedIds.SequenceEqual(stair.RemovedIds) && model.Find(26) == null &&
            model.Find(25) != null, "stair cascade preserves storey");
        model.Undo();
        Throws<IfcStaleRevisionException>(() => model.RemoveProducts([21, 24], cascade, expectedRevision: stair.Revision),
            check, "stale cascade after undo");
        var preview = model.RemoveProducts([24, 21, 26], cascade, dryRun: true);
        var all = model.RemoveProducts([26, 21, 24], cascade, expectedRevision: preview.Revision);
        check(preview.RemovedIds is [21, 22, 23, 24, 26, 27, 28] && all.RemovedIds.SequenceEqual(preview.RemovedIds) &&
            all.SurvivingPartIds is [] && all.State.UndoCount == 1, "overlapping selection and nested port");
        model.Undo();
        check(model.Find(22) != null && model.Find(26) != null, "one undo restores all parts");
        model.Dispose();
        check(batch.SurvivingPartIds is [22] && both.SurvivingPartIds is [22, 26], "reports survive disposal");
    }

    private static void CheckIssue170RemoveProducts(Action<bool, string> check)
    {
        var source = """
            ISO-10303-21;
            HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
            #1=IFCCARTESIANPOINT((0.,0.,0.));
            #2=IFCSHAPEREPRESENTATION($,'Body','Point',(#1));
            #3=IFCPRODUCTDEFINITIONSHAPE($,$,(#2));
            #10=IFCWALL('0000000000000000000010',$,'A',$,$,$,#3,$,$);
            #20=IFCWALL('0000000000000000000020',$,'B',$,$,$,#3,$,$);
            #30=IFCWALL('0000000000000000000030',$,'C',$,$,$,#3,$,$);
            #40=IFCGROUP('0000000000000000000040',$,'G',$,$);
            #50=IFCRELASSIGNSTOGROUP('0000000000000000000050',$,$,$,(#10,#20,#30),$,#40);
            ENDSEC;END-ISO-10303-21;
            """u8.ToArray();
        using var model = IfcEditModel.Open(source);
        ulong[] ids = [20, 10];
        Throws<IfcEditException>(() => model.RemoveProducts([]), check, "empty products",
            e => e.Code == IfcEditErrorCode.EmptyProducts);
        Throws<IfcEditException>(() => model.RemoveProducts([10, 10]), check, "duplicate product",
            e => e.Code == IfcEditErrorCode.DuplicateProduct);
        Throws<IfcEditException>(() => model.RemoveProducts([10, 1]), check, "non-product",
            e => e.Code == IfcEditErrorCode.WrongEntityType);
        Throws<IfcStaleRevisionException>(() => model.RemoveProducts(ids, expectedRevision: 1), check, "stale batch");
        Throws<OperationCanceledException>(() => model.RemoveProducts(ids, cancellationToken: new(true)), check, "cancelled batch");
        Throws<IfcReferencedEntityException>(() => model.RemoveProducts(ids, IfcRemoveProductFlags.Placement),
            check, "surviving relationship", e => e.Referrers.Select(r => (r.EntityId, r.TargetId))
                .SequenceEqual([(50UL, 10UL), (50UL, 20UL)]));
        var preview = model.RemoveProducts(ids, dryRun: true, expectedRevision: 0);
        check(!preview.Applied && preview.Revision == 0 && preview.State.UndoCount == 0 && !preview.State.Dirty,
            "refusals and preview leave history untouched");
        using (var before = model.SaveBuffered())
            check(before.Bytes.SequenceEqual(source), "preview preserves source bytes");
        var result = model.RemoveProducts([10, 20], expectedRevision: preview.Revision);
        check(result.Applied && result.State.UndoCount == 1 && result.Revision == 1 &&
            result.RemovedIds.SequenceEqual(preview.RemovedIds) && result.UpdatedIds.SequenceEqual(preview.UpdatedIds),
            "one publication agrees with preview in reverse order");
        check(model.Find(3) != null && model.Find(50)!.Value.GetAttribute(4, 0).ReferenceId == 30 &&
            model.Find(50)!.Value.GetAttribute(4).ChildCount == 1, "shared shape and remaining group member");
        model.Undo();
        using (var restored = model.SaveBuffered())
            check(restored.Bytes.SequenceEqual(source), "one undo restores all source bytes");
        model.Redo();
        check(model.Find(10) == null && model.Find(20) == null && model.Find(30) != null, "one redo removes both");
        model.Dispose();
        check(result.RemovedIds.SequenceEqual([10UL, 20UL]) && result.UpdatedIds.SequenceEqual([50UL]),
            "batch IDs survive disposal");
        Throws<ObjectDisposedException>(() => model.RemoveProducts(ids), check, "closed batch owner");
    }

    // #174: null string/double[]/int[]/string[]/IfcEditValue[] all implicitly convert to Omitted ($).
    private static void CheckIssue174NullArrayConversions(Action<bool, string> check)
    {
        string? noText = null;
        double[]? noNumbers = null;
        int[]? noInts = null;
        string[]? noTexts = null;
        IfcEditValue[]? noValues = null;

        IfcEditValue fromText = noText;
        IfcEditValue fromDoubles = noNumbers;
        IfcEditValue fromInts = noInts;
        IfcEditValue fromStrings = noTexts;
        IfcEditValue fromValues = noValues;

        check(fromText.Kind == IfcEditValueKind.Omitted && fromDoubles.Kind == IfcEditValueKind.Omitted &&
            fromInts.Kind == IfcEditValueKind.Omitted && fromStrings.Kind == IfcEditValueKind.Omitted &&
            fromValues.Kind == IfcEditValueKind.Omitted, "#174: null implicit conversions yield Omitted");

        // Non-null empty arrays still produce empty lists ().
        IfcEditValue emptyDoubles = Array.Empty<double>();
        IfcEditValue emptyInts = Array.Empty<int>();
        IfcEditValue emptyStrings = Array.Empty<string>();
        IfcEditValue emptyValues = Array.Empty<IfcEditValue>();
        check(emptyDoubles.Kind == IfcEditValueKind.List && emptyDoubles.Items.Length == 0 &&
            emptyInts.Kind == IfcEditValueKind.List && emptyInts.Items.Length == 0 &&
            emptyStrings.Kind == IfcEditValueKind.List && emptyStrings.Items.Length == 0 &&
            emptyValues.Kind == IfcEditValueKind.List && emptyValues.Items.Length == 0,
            "#174: non-null empty arrays stay empty lists");

        // Null item inside List throws ArgumentNullException up front rather than NRE on write.
        Throws<ArgumentNullException>(() => _ = IfcEditValue.List([null!]), check, "#174: List rejects null elements");
        Throws<ArgumentNullException>(() => { IfcEditValue _ = new IfcEditValue[] { null! }; }, check, "#174: IfcEditValue[] rejects null elements");

        // End-to-end STEP serialization matches the issue repro for every type.
        foreach (var (label, value) in new (string, IfcEditValue)[]
        {
            ("string", noText),
            ("double[]", noNumbers),
            ("int[]", noInts),
            ("string[]", noTexts),
            ("IfcEditValue[]", noValues),
        })
        {
            using var model = IfcEditModel.Create(IfcEditSchema.Ifc4);
            using (var tx = model.BeginTransaction())
            {
                tx.CreateNamed("IfcWallType", new Dictionary<string, IfcEditValue?>
                {
                    ["GlobalId"] = "0000000000000000000001",
                    ["HasPropertySets"] = value,
                    ["PredefinedType"] = IfcEditValue.Enumeration("SOLIDWALL"),
                });
                tx.Publish();
            }
            using var saved = model.SaveBuffered();
            var line = Encoding.ASCII.GetString(saved.Bytes).Split('\n').First(l => l.StartsWith("#1=", StringComparison.Ordinal)).TrimEnd('\r');
            check(line == "#1=IFCWALLTYPE('0000000000000000000001',$,$,$,$,$,$,$,$,.SOLIDWALL.);",
                $"#174: null {label} writes $: got {line}");
        }
    }

    // #172: project length units, unit-scaled window/door frame defaults, and Closed representation.
    private static void CheckIssue172UnitsDefaultsAndClosedGeometry(Action<bool, string> check)
    {
        double[] tetraPositions = [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1];
        uint[] tetraTriangles = [0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3];

        foreach (var (prefix, unitsPerMetre) in new (string?, double)[] { (null, 1.0), ("centi", 100.0), ("milli", 1000.0) })
        {
            using var model = IfcEditModel.Create(IfcEditSchema.Ifc4,
                new IfcBootstrapOptions("Units") { LengthPrefix = prefix, Spatial = new("S", "B", "G") }, out var ids);

            // Place a 1 m mesh 5 m east (5 * unitsPerMetre in project length units).
            var placed = model.PlaceGeometry(
                new IfcGeometryAsset(tetraPositions, tetraTriangles),
                ids.Storey, "Desk", new([5 * unitsPerMetre, 0, 0]), "IfcFurniture");
            var deskId = placed.CreatedIds!.RowIds[0];

            // Verify IFC4 Closed=true emits IfcTriangulatedFaceSet with Closed=.T. and scaled coordinates.
            var faceSets = model.QueryType("IfcTriangulatedFaceSet");
            check(faceSets.Count == 1 && faceSets[0].GetAttribute("Closed").Text == "T",
                $"#172 ({prefix ?? "metre"}): IFC4 Closed=true emits IfcTriangulatedFaceSet(Closed=.T.)");
            var coordsId = faceSets[0].GetAttribute("Coordinates").ReferenceId;
            var p1X = model.Find(coordsId)!.Value.GetAttribute(0, 1, 0).Real;
            check(Math.Abs(p1X - unitsPerMetre) < 1e-6,
                $"#172 ({prefix ?? "metre"}): 1 m mesh vertex scaled to {unitsPerMetre} project units (got {p1X})");

            // Verify rendered desk world coordinates span [5 m, 6 m] in X.
            using (var prepared = model.PrepareGeometry(new() { ExpressIds = [deskId], IncludeBounds = true, CoordinateToOrigin = false }))
            {
                var snap = prepared.CopySnapshot();
                check(snap.ModelBounds.Length == 6 && Math.Abs(snap.ModelBounds[0] - 5.0) < 1e-3 && Math.Abs(snap.ModelBounds[3] - 6.0) < 1e-3,
                    $"#172 ({prefix ?? "metre"}): desk world X bounds [5, 6] m (got [{string.Join(", ", snap.ModelBounds)}])");
            }

            // Wall, hosted window and hosted door with omitted frameWidth/frameDepth follow project length units.
            var wall = model.CreateStraightWall(ids.Storey, (0, 0), (5 * unitsPerMetre, 0),
                0.2 * unitsPerMetre, 3 * unitsPerMetre, "Wall").Id("wall_id");
            var win = model.PlaceHostedWindow(wall, 0.5 * unitsPerMetre, 0.9 * unitsPerMetre,
                1.2 * unitsPerMetre, 1.2 * unitsPerMetre, "W1").Id("window_id");
            var door = model.PlaceHostedDoor(wall, 2.5 * unitsPerMetre,
                0.9 * unitsPerMetre, 2.1 * unitsPerMetre, "D1").Id("door_id");

            var expectedFw = 0.05 * unitsPerMetre;
            var expectedFd = 0.08 * unitsPerMetre;

            static (double MinW, double MaxD) ProfileSizes(IfcEditModel m, ulong productId)
            {
                var pds = m.Find(productId)!.Value.GetAttribute("Representation").ReferenceId;
                var rep = m.Find(pds)!.Value.GetAttribute("Representations").ChildCount > 0
                    ? m.Find(pds)!.Value.GetAttribute(2, 0).ReferenceId : 0;
                var repEntity = m.Find(rep)!.Value;
                var items = repEntity.GetAttribute("Items");
                double minW = double.PositiveInfinity, maxD = 0;
                for (ulong i = 0; i < items.ChildCount; i++)
                {
                    var solidId = repEntity.GetAttribute(3, i).ReferenceId;
                    var profId = m.Find(solidId)!.Value.GetAttribute("SweptArea").ReferenceId;
                    var prof = m.Find(profId)!.Value;
                    var xDim = prof.GetAttribute("XDim").Real;
                    var yDim = prof.GetAttribute("YDim").Real;
                    if (xDim < minW) minW = xDim;
                    if (yDim > maxD) maxD = yDim;
                }
                return (minW, maxD);
            }

            var (winFw, winFd) = ProfileSizes(model, win);
            var (doorFw, doorFd) = ProfileSizes(model, door);
            check(Math.Abs(winFw - expectedFw) < 1e-6 && Math.Abs(winFd - expectedFd) < 1e-6,
                $"#172 ({prefix ?? "metre"}): window default frameWidth={expectedFw}, frameDepth={expectedFd} (got {winFw}, {winFd})");
            check(Math.Abs(doorFw - expectedFw) < 1e-6 && Math.Abs(doorFd - expectedFd) < 1e-6,
                $"#172 ({prefix ?? "metre"}): door default frameWidth={expectedFw}, frameDepth={expectedFd} (got {doorFw}, {doorFd})");

            // Partial override (only frameWidth supplied) still scales default frameDepth.
            var win2 = model.PlaceHostedWindow(wall, 3.8 * unitsPerMetre, 0.9 * unitsPerMetre,
                0.8 * unitsPerMetre, 1.0 * unitsPerMetre, "W2", frameWidth: 0.06 * unitsPerMetre).Id("window_id");
            var (win2Fw, win2Fd) = ProfileSizes(model, win2);
            check(Math.Abs(win2Fw - 0.06 * unitsPerMetre) < 1e-6 && Math.Abs(win2Fd - expectedFd) < 1e-6,
                $"#172 ({prefix ?? "metre"}): partial frame override got ({win2Fw}, {win2Fd})");

            // Stale expectedRevision still throws IfcStaleRevisionException with omitted frame defaults.
            Throws<IfcStaleRevisionException>(
                () => model.PlaceHostedWindow(wall, 0.5 * unitsPerMetre, 0.9 * unitsPerMetre, 1.0 * unitsPerMetre, 1.0 * unitsPerMetre, "Stale", expectedRevision: 0),
                check, $"#172 ({prefix ?? "metre"}): stale expectedRevision with default frame");

            // Round-1 finding #4: TransactionActive propagates instead of being swallowed and falling back to metre defaults.
            using (var tx = model.BeginTransaction())
            {
                Throws<IfcEditException>(
                    () => model.PlaceHostedWindow(wall, 0.5 * unitsPerMetre, 0.9 * unitsPerMetre, 1.0 * unitsPerMetre, 1.0 * unitsPerMetre, "InTx"),
                    check, $"#172 ({prefix ?? "metre"}): TransactionActive propagates from PlaceHostedWindow",
                    e => e.Code == IfcEditErrorCode.TransactionActive);
                Throws<IfcEditException>(
                    () => model.PlaceHostedDoor(wall, 0.5 * unitsPerMetre, 0.9 * unitsPerMetre, 2.0 * unitsPerMetre, "InTxDoor"),
                    check, $"#172 ({prefix ?? "metre"}): TransactionActive propagates from PlaceHostedDoor",
                    e => e.Code == IfcEditErrorCode.TransactionActive);
            }
        }

        // Round-1 finding #1: verify CLR binary compatibility (both 11-param and 13-param non-nullable double signatures exist)
        // and unambiguous source overload resolution across omitted, explicit, named, and full argument forms.
        {
            var win11 = typeof(IfcEditModel).GetMethod(nameof(IfcEditModel.PlaceHostedWindow),
                [typeof(ulong), typeof(double), typeof(double), typeof(double), typeof(double), typeof(string),
                 typeof(double), typeof(double), typeof(byte[]), typeof(ulong?), typeof(CancellationToken)]);
            var win13 = typeof(IfcEditModel).GetMethod(nameof(IfcEditModel.PlaceHostedWindow),
                [typeof(ulong), typeof(double), typeof(double), typeof(double), typeof(double), typeof(string),
                 typeof(double), typeof(double), typeof(byte[]), typeof(ulong?), typeof(CancellationToken), typeof(double[]), typeof(double[])]);
            var door11 = typeof(IfcEditModel).GetMethod(nameof(IfcEditModel.PlaceHostedDoor),
                [typeof(ulong), typeof(double), typeof(double), typeof(double), typeof(string), typeof(double),
                 typeof(double), typeof(double), typeof(byte[]), typeof(ulong?), typeof(CancellationToken)]);
            var door13 = typeof(IfcEditModel).GetMethod(nameof(IfcEditModel.PlaceHostedDoor),
                [typeof(ulong), typeof(double), typeof(double), typeof(double), typeof(string), typeof(double),
                 typeof(double), typeof(double), typeof(byte[]), typeof(ulong?), typeof(CancellationToken), typeof(double[]), typeof(double[])]);
            check(win11 is not null && win13 is not null && door11 is not null && door13 is not null,
                "#172: legacy non-nullable CLR signatures for PlaceHostedWindow/PlaceHostedDoor are preserved");

            using var compat = IfcEditModel.Create(IfcEditSchema.Ifc4,
                new IfcBootstrapOptions("Compat") { Spatial = new("S", "B", "G") }, out var compatIds);
            var w = compat.CreateStraightWall(compatIds.Storey, (0, 0), (10, 0), 0.2, 3, "W").Id("wall_id");
            // Invoke legacy 13-param CLR signatures directly via reflection (simulating binary caller compiled against 1949cfa).
            var rWin = (IfcBimResult)win13!.Invoke(compat, [w, 0.5, 0.9, 1.0, 1.0, "BinW", 0.05, 0.08, null, null, CancellationToken.None, null, null])!;
            var rDoor = (IfcBimResult)door13!.Invoke(compat, [w, 2.5, 0.9, 2.0, "BinD", 0.0, 0.05, 0.08, null, null, CancellationToken.None, null, null])!;
            // Exercise source calls with explicit doubles, partial named args, and all-13 positional args.
            var sWin1 = compat.PlaceHostedWindow(w, 4.0, 0.9, 1.0, 1.0, "SrcW1", 0.06, 0.10);
            var sWin2 = compat.PlaceHostedWindow(w, 5.5, 0.9, 1.0, 1.0, "SrcW2", 0.06, 0.10, null, null, default, null, null);
            var sDoor1 = compat.PlaceHostedDoor(w, 7.0, 0.9, 2.0, "SrcD1", 0, 0.06, 0.10);
            var sDoor2 = compat.PlaceHostedDoor(w, 8.5, 0.9, 2.0, "SrcD2", 0, 0.06, 0.10, null, null, default, null, null);
            check(rWin.Id("window_id") != 0 && rDoor.Id("door_id") != 0 && sWin1.Id("window_id") != 0 &&
                sWin2.Id("window_id") != 0 && sDoor1.Id("door_id") != 0 && sDoor2.Id("door_id") != 0,
                "#172: binary and source overloads for PlaceHostedWindow/PlaceHostedDoor all execute cleanly");

            // Round-1 finding #4: concurrent revision change between unit resolution and placement retries and re-resolves units.
            using var raceModel = IfcEditModel.Create(IfcEditSchema.Ifc4,
                new IfcBootstrapOptions("Race") { Spatial = new("S", "B", "G") }, out var raceIds);
            var raceWall = raceModel.CreateStraightWall(raceIds.Storey, (0, 0), (5000, 0), 200, 3000, "RaceW").Id("wall_id");
            var raceUnit = raceModel.QueryType("IfcSIUnit").Single(u => u.GetAttribute("UnitType").Text == "LENGTHUNIT").ExpressId;
            var probed = 0;
            IfcEditModel.HostedFrameResolvedProbe = () =>
            {
                if (probed++ == 0)
                    raceModel.Commit([new IfcAttributeEdit(raceUnit, 2, IfcEditValue.Enumeration("MILLI"))]);
            };
            try
            {
                var racedWin = raceModel.PlaceHostedWindow(raceWall, 1000, 900, 1200, 1200, "RacedW").Id("window_id");
                var pds = raceModel.Find(racedWin)!.Value.GetAttribute("Representation").ReferenceId;
                var rep = raceModel.Find(pds)!.Value.GetAttribute(2, 0).ReferenceId;
                var repEntity = raceModel.Find(rep)!.Value;
                var items = repEntity.GetAttribute("Items");
                double minW = double.PositiveInfinity, maxD = 0;
                for (ulong i = 0; i < items.ChildCount; i++)
                {
                    var solidId = repEntity.GetAttribute(3, i).ReferenceId;
                    var prof = raceModel.Find(raceModel.Find(solidId)!.Value.GetAttribute("SweptArea").ReferenceId)!.Value;
                    minW = Math.Min(minW, prof.GetAttribute("XDim").Real);
                    maxD = Math.Max(maxD, prof.GetAttribute("YDim").Real);
                }
                check(probed == 2 && Math.Abs(minW - 50.0) < 1e-6 && Math.Abs(maxD - 80.0) < 1e-6,
                    $"#172: concurrent unit change retried and re-resolved mm frames (probed={probed}, minW={minW}, maxD={maxD})");
            }
            finally { IfcEditModel.HostedFrameResolvedProbe = null; }
        }

        // IFC2X3 Closed=true emits IfcFacetedBrep.
        using (var legacy = IfcEditModel.Create(IfcEditSchema.Ifc2X3,
            new IfcBootstrapOptions("Legacy")
            {
                Spatial = new("S", "B", "G"),
                Owner = new("P", "O", "App", "app", "1", 0),
            }, out var ids))
        {
            legacy.PlaceGeometry(new IfcGeometryAsset(tetraPositions, tetraTriangles), ids.Storey, "Desk", null, "IfcFurniture");
            check(legacy.QueryType("IfcFacetedBrep").Count == 1, "#172: IFC2X3 Closed=true emits IfcFacetedBrep");
        }
    }

    private static void CheckIssue126HeaderName(Action<bool, string> check)
    {
        const string timestamp = "2026-01-01T00:00:00Z";
        using (var empty = IfcEditModel.Create())
        {
            using var before = empty.SaveBuffered();
            var revision = empty.GetRevision();
            foreach (var name in new[] { "x\ud800.ifc", "x\udc00.ifc" })
            {
                var invalid = new IfcHeaderStamp(timestamp, ["Anne"], "CAD") { Name = name, Description = ["Changed"] };
                Throws<IfcStaleRevisionException>(() => empty.Bootstrap(new("Station") { Header = invalid }, expectedRevision: revision + 1),
                    check, "#126 stale revision takes precedence over invalid bootstrap name");
                Throws<IfcStaleRevisionException>(() => empty.StampHeader(invalid, expectedRevision: revision + 1),
                    check, "#126 stale revision takes precedence over invalid stamp name");
                Throws<IfcEditException>(() => empty.Bootstrap(new("Station") { Header = invalid }), check,
                    "#126 invalid bootstrap name", e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("Name"));
                Throws<IfcEditException>(() => empty.StampHeader(invalid, expectedRevision: revision), check,
                    "#126 invalid stamp name", e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("Name"));
                using var after = empty.SaveBuffered();
                check(empty.GetRevision() == revision && after.Bytes.AsSpan().SequenceEqual(before.Bytes),
                    "#126 malformed names leave revision and bytes unchanged");
            }
        }
        using var model = IfcEditModel.Create(IfcEditSchema.Ifc4,
            new IfcBootstrapOptions("Station") { Header = new(timestamp) { Name = "station.ifc" } }, out _, timestamp);
        using var original = model.SaveBuffered();
        check(Encoding.UTF8.GetString(original.Bytes).Contains("FILE_NAME('station.ifc',"), "#126 bootstrap name");
        model.StampHeader(new(timestamp) { Name = "O'Brien-駅-🚉.ifc" });
        using var named = model.SaveBuffered();
        const string expected = @"FILE_NAME('O''Brien-\X2\99C5\X0\-\X4\0001F689\X0\.ifc',";
        check(Encoding.UTF8.GetString(named.Bytes).Contains(expected), "#126 escaped name");
        model.Undo();
        using var undone = model.SaveBuffered();
        check(undone.Bytes.AsSpan().SequenceEqual(original.Bytes), "#126 undo restores bootstrap name");
        model.Redo();
        model.StampHeader(new(timestamp) { Organizations = ["Office"] });
        using var saved = model.SaveBuffered();
        check(Encoding.UTF8.GetString(saved.Bytes).Contains(expected), "#126 unrelated stamp preserves name");
    }

    // #121: optional Authors and OriginatingSystem on IfcHeaderStamp preserve existing values or default safely.
    private static void CheckIssue121OptionalHeaderStampFields(Action<bool, string> check)
    {
        static string HeaderText(IfcEditModel m)
        {
            using var saved = m.SaveBuffered();
            var text = Encoding.UTF8.GetString(saved.Bytes);
            return text[..text.IndexOf("DATA;", StringComparison.Ordinal)];
        }

        // Exact repro matrix from #121 with IfcEditModel.Create + IfcBootstrapOptions.Header.
        using (var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
            new IfcBootstrapOptions("P") { Header = new("2026-01-01T00:00:00Z") }, out _, "2026-01-01T00:00:00Z"))
        {
            var hdr = HeaderText(m);
            check(hdr.Contains("'2026-01-01T00:00:00Z',(''),(''),'','SlopIfc',''"), $"#121: timestamp-only bootstrap header: {hdr}");
        }
        using (var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
            new IfcBootstrapOptions("P") { Header = new("2026-01-01T00:00:00Z", null, "Office") { Organizations = ["Office"] } },
            out _, "2026-01-01T00:00:00Z"))
        {
            var hdr = HeaderText(m);
            check(hdr.Contains("'2026-01-01T00:00:00Z',(''),('Office'),'','Office',''"), $"#121: without-authors bootstrap header: {hdr}");
        }
        using (var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
            new IfcBootstrapOptions("P") { Header = new("2026-01-01T00:00:00Z", ["Team"]) },
            out _, "2026-01-01T00:00:00Z"))
        {
            var hdr = HeaderText(m);
            check(hdr.Contains("'2026-01-01T00:00:00Z',('Team'),(''),'','SlopIfc',''"), $"#121: without-system bootstrap header: {hdr}");
        }
        using (var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
            new IfcBootstrapOptions("P") { Header = new("2026-01-01T00:00:00Z", ["Team"], "Office") },
            out _, "2026-01-01T00:00:00Z"))
        {
            var hdr = HeaderText(m);
            check(hdr.Contains("'2026-01-01T00:00:00Z',('Team'),(''),'','Office',''"), $"#121: full bootstrap header: {hdr}");
        }

        // Opening an existing file and stamping only Timestamp + Description preserves Authors, OriginatingSystem, etc.
        const string openedIfc = """
            ISO-10303-21;
            HEADER;
            FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
            /* comment with FILE_NAME('fake') */
            FILE_NAME('building.ifc','2024-01-01T00:00:00',('Alice','O''Brien','M\X2\00FC\X0\ller'),('Acme Corp'),'Pre 1.0','Revit 2024','Auth');
            FILE_SCHEMA(('IFC4'));
            ENDSEC;
            DATA;
            #1=IFCWALL('0000000000000000000001',$,'W',$,$,$,$,$,$);
            ENDSEC;
            END-ISO-10303-21;
            """;
        using (var model = IfcEditModel.Open(Encoding.UTF8.GetBytes(openedIfc)))
        {
            model.StampHeader(new("2026-05-01T12:30:00Z") { Description = ["ViewDefinition [DesignTransferView]"] });
            var hdr1 = HeaderText(model);
            check(hdr1.Contains("FILE_DESCRIPTION(('ViewDefinition [DesignTransferView]'),'2;1');"), $"#121: description updated: {hdr1}");
            check(hdr1.Contains("FILE_NAME('building.ifc','2026-05-01T12:30:00Z',('Alice','O''Brien','M\\X2\\00FC\\X0\\ller'),('Acme Corp'),'Pre 1.0','Revit 2024','Auth');"),
                $"#121: existing authors/system/orgs preserved: {hdr1}");

            // A second stamp updating only Authors preserves OriginatingSystem; a third updating only Timestamp preserves the new Authors.
            model.StampHeader(new("2026-05-02T00:00:00Z", ["Bob"]));
            var hdr2 = HeaderText(model);
            check(hdr2.Contains("'2026-05-02T00:00:00Z',('Bob'),('Acme Corp'),'Pre 1.0','Revit 2024','Auth'"),
                $"#121: second stamp updated authors and kept system: {hdr2}");

            model.StampHeader(new("2026-05-03T00:00:00Z"));
            var hdr3 = HeaderText(model);
            check(hdr3.Contains("'2026-05-03T00:00:00Z',('Bob'),('Acme Corp'),'Pre 1.0','Revit 2024','Auth'"),
                $"#121: third stamp preserved committed authors: {hdr3}");

            // Explicit empty values fail with InvalidValue naming the offending field.
            Throws<IfcEditException>(() => model.StampHeader(new("2026-05-03T00:00:00Z", [])), check,
                "#121: empty Authors names Authors", e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("Authors"));
            Throws<IfcEditException>(() => model.StampHeader(new("2026-05-03T00:00:00Z", ["Bob"], "")), check,
                "#121: empty OriginatingSystem names OriginatingSystem", e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("OriginatingSystem"));
            Throws<IfcEditException>(() => model.StampHeader(new("")), check,
                "#121: empty Timestamp names Timestamp", e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("Timestamp"));
            Throws<IfcEditException>(() => model.StampHeader(new("2026-05-03T00:00:00Z") { Description = [] }), check,
                "#121: empty Description names Description", e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("Description"));
            Throws<IfcEditException>(() => model.StampHeader(new("2026-05-03T00:00:00Z") { Organizations = [] }), check,
                "#121: empty Organizations names Organizations", e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("Organizations"));

            // Stale expectedRevision still reports StaleRevision.
            Throws<IfcStaleRevisionException>(() => model.StampHeader(new("2026-05-04T00:00:00Z"), expectedRevision: 0),
                check, "#121: stale expectedRevision on StampHeader");

            // Round-1 finding #3: custom IReadOnlyList triggering an interleaved StampHeader commit does not overwrite it.
            var sideEffectList = new SideEffectStringList(["OrgAfterInterleave"], () =>
                model.StampHeader(new("2026-06-01T00:00:00Z", ["InterleavedAuthor"], "InterleavedSystem")));
            model.StampHeader(new("2026-06-02T00:00:00Z") { Organizations = sideEffectList });
            var hdrInterleaved = HeaderText(model);
            check(sideEffectList.AccessCount == 1 &&
                hdrInterleaved.Contains("'2026-06-02T00:00:00Z',('InterleavedAuthor'),('OrgAfterInterleave'),'Pre 1.0','InterleavedSystem','Auth'"),
                $"#121: side-effecting IReadOnlyList evaluated once and preserved interleaved header: {hdrInterleaved}");

            // Round-1 finding #3: concurrent commit between reading FILE_NAME and native StampHeader retries cleanly without overwriting.
            var headerProbed = 0;
            IfcEditModel.HeaderStampResolvedProbe = () =>
            {
                if (headerProbed++ == 0)
                    model.StampHeader(new("2026-07-01T00:00:00Z", ["ConcurrentAuthor"], "ConcurrentSystem"));
            };
            try
            {
                model.StampHeader(new("2026-07-02T00:00:00Z"));
                var hdrConcurrent = HeaderText(model);
                check(headerProbed == 2 &&
                    hdrConcurrent.Contains("'2026-07-02T00:00:00Z',('ConcurrentAuthor'),('OrgAfterInterleave'),'Pre 1.0','ConcurrentSystem','Auth'"),
                    $"#121: concurrent commit during StampHeader retried and preserved newer header (probed={headerProbed}): {hdrConcurrent}");
            }
            finally { IfcEditModel.HeaderStampResolvedProbe = null; }
        }

        // Round-1 finding #2: legacy non-UTF-8 FILE_NAME text is refused rather than silently corrupted to U+FFFD.
        {
            var legacyBytes = Encoding.Latin1.GetBytes(
                "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" +
                "FILE_NAME('n','2024-01-01T00:00:00',('Müller'),('Org'),'Proc','Süd','');\n" +
                "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" +
                "#1=IFCWALL('0000000000000000000001',$,'W',$,$,$,$,$,$);\nENDSEC;\nEND-ISO-10303-21;\n");
            using var legacy = IfcEditModel.Open(legacyBytes);
            var revBefore = legacy.GetRevision();

            Throws<IfcEditException>(() => legacy.StampHeader(new("2026-05-03T00:00:00Z")), check,
                "#121/#176: omitting Latin-1 Authors refuses instead of writing FFFD",
                e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("Authors"));
            Throws<IfcEditException>(() => legacy.StampHeader(new("2026-05-03T00:00:00Z", ["Müller"])), check,
                "#121/#176: omitting Latin-1 OriginatingSystem refuses instead of writing FFFD",
                e => e.Code == IfcEditErrorCode.InvalidValue && e.Message.Contains("OriginatingSystem"));
            check(legacy.GetRevision() == revBefore, "#121/#176: refused StampHeader does not mutate model");
            using (var unchanged = legacy.SaveBuffered())
                check(unchanged.Bytes.AsSpan().SequenceEqual(legacyBytes), "#121/#176: refused StampHeader leaves bytes untouched");

            // Supplying both explicitly succeeds without U+FFFD corruption.
            legacy.StampHeader(new("2026-05-03T00:00:00Z", ["Müller"], "Süd"));
            var stampedHeader = HeaderText(legacy);
            check(stampedHeader.Contains("'M\\X2\\00FC\\X0\\ller'") && stampedHeader.Contains("'S\\X2\\00FC\\X0\\d'") &&
                !stampedHeader.Contains("FFFD"),
                $"#121/#176: explicit Authors/OriginatingSystem succeed cleanly: {stampedHeader}");
        }
    }

    private sealed class SideEffectStringList(string[] items, Action onFirstRead) : IReadOnlyList<string>
    {
        public int AccessCount { get; private set; }
        public int Count => items.Length;
        public string this[int index]
        {
            get
            {
                if (index == 0)
                {
                    AccessCount++;
                    if (AccessCount == 1) onFirstRead();
                }
                return items[index];
            }
        }
        public IEnumerator<string> GetEnumerator() { for (var i = 0; i < items.Length; i++) yield return this[i]; }
        System.Collections.IEnumerator System.Collections.IEnumerable.GetEnumerator() => GetEnumerator();
    }

    // #142 (.NET half): IfcEditValue == / != operators and Equals / GetHashCode consistency across all kinds.
    private static void CheckIssue142EditValueEqualityOperators(Action<bool, string> check)
    {
        IfcEditValue a = "PT8H", b = "PT8H", c = "PT4H";
        check(a.Equals(b) && a == b && !(a != b), "#142: equal strings compare equal with == and !=");
        check(!a.Equals(c) && !(a == c) && a != c, "#142: unequal strings compare unequal with == and !=");
        check(a == "PT8H" && a != "PT4H", "#142: implicit conversion works with == and !=");

        IfcEditValue? n1 = null, n2 = null;
        check(n1 == n2 && !(n1 != n2) && !(a == n1) && !(n1 == a) && a != n1 && n1 != a, "#142: null handling for == and !=");

        (IfcEditValue Left, IfcEditValue Right, string Name)[] equalPairs =
        [
            (IfcEditValue.Omitted, IfcEditValue.Omitted, "Omitted"),
            (IfcEditValue.Derived, IfcEditValue.Derived, "Derived"),
            (IfcEditValue.Text("alpha"), IfcEditValue.String("alpha"), "String"),
            (IfcEditValue.Integer(42), (IfcEditValue)42L, "Integer"),
            (IfcEditValue.Real(5.0), IfcEditValue.Real(5.0), "Real64"),
            (IfcEditValue.Real(0.0), IfcEditValue.Real(-0.0), "Real64 signed zero"),
            (IfcEditValue.NonFinite(double.NaN), IfcEditValue.NonFinite(double.NaN), "Real64 NaN"),
            (IfcEditValue.Real32(1.5f), IfcEditValue.Real32(1.5f), "Real32"),
            (IfcEditValue.Boolean(true), (IfcEditValue)true, "Boolean"),
            (IfcEditValue.Logical(null), IfcEditValue.Logical(null), "Logical unknown"),
            (IfcEditValue.Logical(false), IfcEditValue.Logical(false), "Logical false"),
            (IfcEditValue.Enumeration("SOLIDWALL"), IfcEditValue.Enumeration(".SOLIDWALL."), "Enumeration"),
            (IfcEditValue.Reference(99), IfcEditValue.Reference(99), "Reference"),
            (IfcEditValue.Binary([0xAB, 0x0C], 12), IfcEditValue.Binary([0xAB, 0x0C], 12), "Binary"),
            (IfcEditValue.Typed("IFCMONETARYMEASURE", 5.0), IfcEditValue.Typed("ifcmonetarymeasure", 5.0), "Typed"),
            (IfcEditValue.List(["x", 1, IfcEditValue.List([2.5, IfcEditValue.Reference(7)])]),
             IfcEditValue.List(["x", 1, IfcEditValue.List([2.5, IfcEditValue.Reference(7)])]), "Nested List"),
        ];
        foreach (var (left, right, name) in equalPairs)
        {
            check(left == right && !(left != right) && left.Equals(right) && left.Equals((object)right) &&
                left.GetHashCode() == right.GetHashCode(), $"#142: {name} equality and hash code");
        }

        (IfcEditValue Left, IfcEditValue Right, string Name)[] unequalPairs =
        [
            (IfcEditValue.Omitted, IfcEditValue.Derived, "Omitted vs Derived"),
            (IfcEditValue.Real(1.5), IfcEditValue.Real32(1.5f), "Real64 vs Real32"),
            (IfcEditValue.Boolean(true), IfcEditValue.Logical(true), "Boolean vs Logical"),
            (IfcEditValue.Integer(1), IfcEditValue.Reference(1), "Integer vs Reference"),
            (IfcEditValue.Binary([0x0F], 4), IfcEditValue.Binary([0x0F], 8), "Binary bit length"),
            (IfcEditValue.Binary([0x01], 8), IfcEditValue.Binary([0x02], 8), "Binary payload"),
            (IfcEditValue.Typed("IFCLABEL", "a"), IfcEditValue.Typed("IFCTEXT", "a"), "Typed wrapper name"),
            (IfcEditValue.Typed("IFCLABEL", "a"), IfcEditValue.Typed("IFCLABEL", "b"), "Typed inner"),
            (IfcEditValue.List([1, 2]), IfcEditValue.List([2, 1]), "List order"),
            (IfcEditValue.List([1]), IfcEditValue.List([1, 2]), "List length"),
        ];
        foreach (var (left, right, name) in unequalPairs)
        {
            check(left != right && !(left == right) && !left.Equals(right), $"#142: {name} inequality");
        }
    }

    // #176 (.NET half): expose HasInvalidUtf8 / RawTextBytes / TryGetUtf8Bytes on IfcValue and preserve untouched records.
    private static void CheckIssue176InvalidUtf8DetectionAndPreservation(Action<bool, string> check)
    {
        const string head = "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n";
        const string end = "ENDSEC;\nEND-ISO-10303-21;\n";
        var source = Encoding.Latin1.GetBytes(head +
            "#1=IFCWALL('0000000000000000000001',$,'Südwand',$,$,$,$,$,$);\n" +
            "#2=IFCWALL('0000000000000000000002',$,'Sädwand',$,$,$,$,$,$);\n" +
            "#3=IFCWALL('0000000000000000000003',$,'Nordwand',$,$,$,$,$,$);\n" +
            "#4=IFCWALL('0000000000000000000004',$,'S\\X2\\00FC\\X0\\dwand',$,$,$,$,$,$);\n" +
            "#5=IFCWALL('0000000000000000000005',$,'S\\X2\\FFFD\\X0\\dwand',$,$,$,$,$,$);\n" +
            end);
        byte[] expectedSued = [0x53, 0xFC, 0x64, 0x77, 0x61, 0x6E, 0x64];

        void VerifyReader(IIfcReader reader, string label)
        {
            var bad1 = reader.Find(1)!.Value.GetAttribute("Name");
            var bad1Again = reader.Find(1)!.Value.GetAttribute("Name");
            var bad2 = reader.Find(2)!.Value.GetAttribute("Name");
            var ascii = reader.Find(3)!.Value.GetAttribute("Name");
            var escapedUtf8 = reader.Find(4)!.Value.GetAttribute("Name");
            var literalFffd = reader.Find(5)!.Value.GetAttribute("Name");

            check(bad1.Kind == IfcValueKind.String && bad1.Text == "S\uFFFDdwand" && bad1.HasInvalidUtf8,
                $"#176 ({label}): Latin-1 byte sets HasInvalidUtf8");
            check(bad1.RawTextBytes.Span.SequenceEqual(expectedSued) &&
                !bad1.TryGetUtf8Bytes(out var raw) && raw.Span.SequenceEqual(expectedSued),
                $"#176 ({label}): RawTextBytes/TryGetUtf8Bytes expose original bytes");
            check(Encoding.Latin1.GetString(bad1.RawTextBytes.Span) == "Südwand",
                $"#176 ({label}): caller can decode Latin-1 cleanly");
            check(bad1 == bad1Again && bad1.GetHashCode() == bad1Again.GetHashCode(),
                $"#176 ({label}): two reads of same invalid bytes are equal");
            check(bad1.Text == bad2.Text && bad1 != bad2,
                $"#176 ({label}): different invalid bytes with same U+FFFD text compare unequal");

            // Round-1 polish: `with { Text = ... }` clears HasInvalidUtf8 and stale RawTextBytes; `with { }` preserves them.
            var copied = bad1 with { };
            check(copied.HasInvalidUtf8 && copied.RawTextBytes.Span.SequenceEqual(expectedSued) && copied == bad1,
                $"#176 ({label}): record copy preserves HasInvalidUtf8 and RawTextBytes");
            var fixedText = bad1 with { Text = "Südwand" };
            check(!fixedText.HasInvalidUtf8 && fixedText.Text == "Südwand" &&
                fixedText.TryGetUtf8Bytes(out var fixedBytes) &&
                Encoding.UTF8.GetString(fixedBytes.Span) == "Südwand",
                $"#176 ({label}): `with {{ Text = ... }}` clears HasInvalidUtf8 and recomputes RawTextBytes");
            var clearedFlag = bad1 with { HasInvalidUtf8 = false };
            check(!clearedFlag.HasInvalidUtf8 && clearedFlag.TryGetUtf8Bytes(out var clearedBytes) &&
                Encoding.UTF8.GetString(clearedBytes.Span) == bad1.Text,
                $"#176 ({label}): `with {{ HasInvalidUtf8 = false }}` clears stale RawTextBytes");

            check(!ascii.HasInvalidUtf8 && ascii.TryGetUtf8Bytes(out var asciiBytes) &&
                Encoding.UTF8.GetString(asciiBytes.Span) == "Nordwand",
                $"#176 ({label}): ASCII text has HasInvalidUtf8=false");
            check(!escapedUtf8.HasInvalidUtf8 && escapedUtf8.Text == "Südwand" &&
                escapedUtf8.TryGetUtf8Bytes(out var utf8Bytes) &&
                Encoding.UTF8.GetString(utf8Bytes.Span) == "Südwand",
                $"#176 ({label}): valid STEP-escaped UTF-8 has HasInvalidUtf8=false");
            check(!literalFffd.HasInvalidUtf8 && literalFffd.Text == "S\uFFFDdwand" &&
                literalFffd.TryGetUtf8Bytes(out _),
                $"#176 ({label}): literal U+FFFD encoded via \\X2\\FFFD\\X0\\ is valid UTF-8");
        }

        using (var eager = IfcModel.Open(source)) VerifyReader(eager, "IfcModel");
        using (var edit = IfcEditModel.Open(source)) VerifyReader(edit, "IfcEditModel");
        using (var frozen = IfcEditBase.Open(source))
        using (var edited = frozen.Apply(IfcEditList.Empty)) VerifyReader(edited, "IfcEditedModel");

        // Editing an unrelated record preserves #1's raw Latin-1 byte 0xFC verbatim on save.
        using (var edit = IfcEditModel.Open(source))
        {
            edit.SetAttribute(3, "Name", "Ostwand");
            using var saved = edit.SaveBuffered();
            var line1 = Encoding.Latin1.GetString(saved.Bytes).Split('\n').First(l => l.StartsWith("#1=", StringComparison.Ordinal));
            var line3 = Encoding.Latin1.GetString(saved.Bytes).Split('\n').First(l => l.StartsWith("#3=", StringComparison.Ordinal));
            check(line1.Contains("'Südwand'") && !line1.Contains("FFFD") && line3.Contains("'Ostwand'"),
                $"#176: untouched record preserves raw bytes on save: {line1}");

            // Decoding RawTextBytes with Latin-1 and writing back produces valid STEP without U+FFFD.
            var attr1 = edit.Find(1)!.Value.GetAttribute("Name");
            var decoded = attr1.HasInvalidUtf8 ? Encoding.Latin1.GetString(attr1.RawTextBytes.Span) : attr1.Text;
            edit.SetAttribute(1, "Name", decoded + ", neu");
            using var saved2 = edit.SaveBuffered();
            var rewritten = Encoding.ASCII.GetString(saved2.Bytes).Split('\n').First(l => l.StartsWith("#1=", StringComparison.Ordinal));
            check(rewritten.Contains("'S\\X2\\00FC\\X0\\dwand, neu'") && !rewritten.Contains("FFFD"),
                $"#176: re-decoded write avoids U+FFFD corruption: {rewritten}");
            using var reopened = IfcModel.Open(saved2.Bytes);
            var reopenedAttr = reopened.Find(1)!.Value.GetAttribute("Name");
            check(!reopenedAttr.HasInvalidUtf8 && reopenedAttr.Text == "Südwand, neu",
                "#176: reopened re-decoded wall has valid UTF-8");
        }
    }
}
