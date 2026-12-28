using System.Runtime.InteropServices;
using System.Text;

namespace SlopIfc.Tests;

internal static class RepresentationChecks
{
    private static string Fixture(string name) => Path.Combine(AppContext.BaseDirectory, name);
    private static int Count(GeometryDiagnosticReport? report, string key) => report!.Counts.GetProperty(key).GetInt32();
    private static T Throws<T>(Action action) where T : Exception
    {
        try { action(); } catch (T error) { return error; }
        throw new Exception($"Expected {typeof(T).Name}");
    }

    internal static unsafe void Run(Action<bool, string> check)
    {
        check(Marshal.SizeOf<NativeGeometryOptionsV2>() == 104 &&
            Marshal.OffsetOf<NativeGeometryOptionsV2>(nameof(NativeGeometryOptionsV2.Identifier)) == 72 &&
            Marshal.OffsetOf<NativeGeometryOptionsV2>(nameof(NativeGeometryOptionsV2.TargetScale)) == 96, "geometry v2 layout");
        var strict = new GeometryOptions { Diagnostics = GeometryDiagnosticMode.Strict, Workers = 2 };
        var defaults = strict.ToNative(null, null, null, null, 0);
        check(defaults.Base is { AbiVersion: 1, DescriptorSize: 64 } && defaults.SelectorFlags == 0, "default geometry retains v1");
        using (var stages = IfcModel.Open(Fixture("representation-contexts.ifc.txt")))
        {
            using var all = stages.PrepareGeometry();
            check(all.CopySnapshot().InstanceGeometryIndices.Length == 4, "default keeps every Body scale");
            foreach (var (options, x) in new[] {
                (strict with { Representation = "Stage 14" }, 6), (strict with { ContextId = 23 }, 6),
                (strict with { Representation = "Body", TargetScale = 0.05 }, 2),
                (strict with { Representation = "Body", ContextId = 22, TargetScale = 0.01 }, 4),
                (strict with { Representation = "Closed" }, 0) })
            {
                using var geometry = stages.PrepareGeometry(options);
                using var batches = stages.PrepareGeometryBatches(options);
                foreach (var snapshot in new[] { geometry.CopySnapshot(), batches.Single() })
                    check(snapshot.EntityExpressIds is [51] && snapshot.InstanceGeometryIndices.Length == 1 &&
                        Math.Abs(snapshot.ModelBounds[0] + snapshot.ModelOrigin[0] - (x - 0.5)) < 1e-6 &&
                        snapshot.PreparationOptions == options, $"mapped root at x={x} with its selection");
                check(Count(batches.GetReport(), "attempted_products") == 1, "one matching product");
            }
            foreach (var missing in new[] { strict with { Representation = "Stage 1" },
                strict with { ContextId = 21, TargetScale = 0.01 }, strict with { Representation = "Stage 14", TargetScale = 1 } })
            {
                using var geometry = stages.PrepareGeometry(missing);
                using var batches = stages.PrepareGeometryBatches(missing);
                check(geometry.CopySnapshot().EntityExpressIds.Length == 0 && Count(geometry.Report, "attempted_products") == 0 &&
                    !batches.Any(), "absent roots skip without fallback or strict errors");
            }
            var hit = stages.DetectClashes(options: new() { RepresentationA = "Stage 14", TargetScaleB = 1 }).Clashes.Single();
            check(hit.ElementA.ExpressId == 51 && hit.ElementB.ExpressId == 55 && Math.Abs(hit.Distance - 1) < 1e-6 &&
                stages.DetectClashes(options: new() { ContextIdA = 23, ContextIdB = 20 }).Clashes.Single().Id == hit.Id,
                "stage and scale clash across render frames");
            check(stages.DetectClashes(options: new() { RepresentationA = "Stage 14", TargetScaleB = 0.05 }).Clashes.Count == 0 &&
                stages.DetectClashes(options: new() { Geometry = new() { TargetScale = 1 }, RepresentationA = "Stage 14" }).Clashes.Count == 0,
                "side selectors inherit common constraints");
        }

        using (var model = IfcModel.Open(Fixture("clash-placement.ifc.txt")))
        {
            var geometry = new GeometryOptions { Diagnostics = GeometryDiagnosticMode.BestEffort };
            var options = new IfcClashOptions { Geometry = geometry };
            foreach (var request in new[] { options, options with { RepresentationA = "Body" } })
            {
                var hit = model.DetectClashes([18], [27, 37], request).Clashes.Single();
                check(hit.ElementB.ExpressId == 37 && Math.Abs(hit.Distance - 0.0011) < 1e-7,
                    "distant bin preserves source-backed overlap");
            }
            using var prepared = model.PrepareGeometry(geometry);
            check(IfcClashDetector.Detect(prepared, model).Clashes.Count == 0,
                "caller-prepared geometry still uses its rounded matrices");
        }

        var source = File.ReadAllText(Fixture("clearance.ifc.txt"));
        var area = new IfcClashOptions { RepresentationA = "cLeArAnCe", Geometry = strict };
        IfcClashReport result;
        using (var model = IfcModel.Open(Encoding.UTF8.GetBytes(source)))
        {
            result = model.DetectClashes([18, 18], [27], area with { Geometry = strict with {
                EntityTypes = ["IfcFurniture"], ExpressIds = [18, 27], CoordinateToOrigin = false } });
            check(model.DetectClashes(options: new() { RepresentationB = "Clearance" }).Clashes.Single().Id == result.Clashes.Single().Id,
                "canonical pair across A and B");
            check(model.DetectClashes().Clashes.Count == 0 && model.DetectClashes([], null, area).Clashes.Count == 0 &&
                model.DetectClashes(null, [], area).Clashes.Count == 0 && model.DetectClashes([18], [18], area).Clashes.Count == 0 &&
                model.DetectClashes(options: area with { Geometry = new() { ExpressIds = [27] } }).Clashes.Count == 0 &&
                model.DetectClashes(options: area with { Geometry = new() { EntityTypes = ["IfcWall"] } }).Clashes.Count == 0,
                "default policy, empty sets, self exclusion and product filters");
            var shared = model.DetectClashes([18], [27], area with { RepresentationB = "CLEARANCE" });
            check(shared.Clashes.Count == 0 && ReferenceEquals(shared.GeometryReportA, shared.GeometryReportB) &&
                Count(shared.GeometryReport, "attempted_products") == 1, "ASCII-equivalent selectors share a preparation");
            using var snapshot = model.PrepareGeometry(strict);
            check(IfcClashDetector.Detect(snapshot, null).GeometryReport == snapshot.Report, "prepared diagnostics survive");
            Throws<ArgumentException>(() => IfcClashDetector.Detect(snapshot, null, options: area));
            Throws<ArgumentException>(() => IfcClashDetector.Detect(snapshot, model, options: new() { Geometry = new() { ContextId = 2 } }));
            foreach (var invalid in new GeometryOptions[] { new() { Representation = " " }, new() { Representation = "A\0B" },
                new() { ContextId = 0 }, new() { TargetScale = 0 }, new() { TargetScale = double.NaN }, new() { TargetScale = double.PositiveInfinity } })
            {
                Throws<ArgumentException>(() => model.PrepareGeometry(invalid).Dispose());
                Throws<ArgumentException>(() => model.PrepareGeometryBatches(invalid).Dispose());
                Throws<ArgumentException>(() => model.DetectClashes(options: area with { Geometry = invalid }));
            }
            Throws<ArgumentException>(() => model.DetectClashes(options: area with { TargetScaleB = -1 }));
            Throws<OperationCanceledException>(() => model.DetectClashes(options: area, cancellationToken: new(true)));
            foreach (var selection in new[] { area, area with { RepresentationB = "Clearance" }, area with { Geometry = null } })
            {
                var budget = Throws<IfcException>(() => model.DetectClashes(options: selection with { WorkBudget = 1 }));
                check(budget.GetType() == typeof(IfcException) && budget.NativeStatus == 10 &&
                    budget.Message.Contains("WorkBudget") && budget.Message.Contains("work_budget=1"),
                    "clash work limit retains native error with separate, shared or disabled diagnostics");
            }
            var memory = Throws<IfcException>(() => model.DetectClashes(options: area with { MemoryLimitBytes = 1 }));
            check(memory.GetType() == typeof(IfcException) && memory.NativeStatus == 10 &&
                memory.Message.Contains("MemoryLimit") && memory.Message.Contains("memory_limit_bytes, 1 bytes"),
                "clash memory limit retains native error");
        }
        var clash = result.Clashes.Single();
        check(clash is { Kind: IfcClashKind.Hard, ElementA: { ExpressId: 18, Name: "Cupboard" }, ElementB: { ExpressId: 27, Name: "Bin" } } &&
            Math.Abs(clash.Distance - 0.4) < 1e-6 && Math.Abs(clash.Point[0]) < 1e-6 && Math.Abs(clash.Point[1] + 1) < 1e-6 &&
            Math.Abs(clash.Point[2] - 0.45) < 1e-6, "400 mm Cupboard/Bin clash after source disposal");
        check(!ReferenceEquals(result.GeometryReportA, result.GeometryReportB) && Count(result.GeometryReportA, "exported_products") == 1 &&
            Count(result.GeometryReportB, "exported_products") == 1, "per-side coverage after source disposal");

        using (var unicode = IfcModel.Open(Encoding.UTF8.GetBytes(source.Replace("'Clearance'", "'箱Area'"))))
        using (var batches = unicode.PrepareGeometryBatches(strict with { Representation = "箱AREA" }))
            check(batches.Single().EntityExpressIds is [18] &&
                unicode.DetectClashes(options: area with { RepresentationA = "箱area" }).Clashes.Single().ElementB.ExpressId == 27,
                "identifier length counts UTF-8 bytes in batches and clashes");

        var twin = source.Replace("ENDSEC;\nEND-ISO", """
            #30=IFCFURNITURE('twin',$,'Twin',$,$,#7,#17,$,.SHELF.);
            #31=IFCRELCONNECTSELEMENTS('edge',$,$,$,$,#18,#27);
            ENDSEC;
            END-ISO
            """);
        using (var pair = IfcModel.Open(Encoding.UTF8.GetBytes(twin)))
        {
            var shared = pair.DetectClashes([18, 30], [18, 30], area with { RepresentationB = "Clearance" });
            check(shared.Clashes.Single() is { ElementA.ExpressId: 18, ElementB.ExpressId: 30 } &&
                Count(shared.GeometryReport, "attempted_products") == 2, "one unordered clearance pair");
            check(pair.DetectClashes([18], [27], area with { IgnoreConnected = true }) is { Clashes.Count: 0, ExcludedPairs: 1 },
                "two preparations share relationship exclusions");
        }
        var gap = source.Replace(".LENGTHUNIT.,$,.METRE.", ".LENGTHUNIT.,.MILLI.,.METRE.").Replace("(0.,-1.,0.)", "(0.,-1.55,0.)");
        using (var metric = IfcModel.Open(Encoding.UTF8.GetBytes(gap)))
        {
            var near = metric.DetectClashes(options: area with { DetectHard = false, Clearance = 0.0002 }).Clashes.Single();
            check(near.Kind == IfcClashKind.Clearance && Math.Abs(near.Distance - 0.0001) < 1e-9, "0.1 mm numeric gap");
        }
        using (var wall = IfcModel.Open(Encoding.UTF8.GetBytes(File.ReadAllText(Fixture("fixture.ifc")).Replace("1.5,0.,0.5", "10.,0.,0.5"))))
            check(wall.DetectClashes(options: new() { RepresentationA = "Body" }).OpeningFallbacks == 2 &&
                wall.DetectClashes(options: new() { Geometry = new() { Representation = "Body" } }).OpeningFallbacks == 1,
                "count opening fallbacks once per preparation");

        using (var live = IfcEditModel.Open(Encoding.UTF8.GetBytes(source)))
        {
            live.SetAttribute(27, "Name", IfcEditValue.Text("箱"));
            var revision = live.GetRevision();
            check(IfcClashDetector.Detect(live, options: area).Clashes.Single().ElementB.Name == "箱" &&
                live.GetState().Dirty && live.GetRevision() == revision, "committed projection retains dirty revision");
            live.Commit([new IfcAttributeEdit(16, 1, "Open")]);
            using var open = live.PrepareGeometry(strict with { Representation = "Open" });
            using var batches = live.PrepareGeometryBatches(strict with { Representation = "Open" });
            check(open.CopySnapshot().EntityExpressIds is [18] && live.DetectClashes(options: area).Clashes.Count == 0 &&
                live.DetectClashes(options: area with { RepresentationA = "Open" }).Clashes.Count == 1, "renamed root invalidates projection");
            live.Undo();
            GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true, compacting: true);
            check(batches.Single().EntityExpressIds is [18] && live.DetectClashes(options: area).Clashes.Count == 1,
                "iterator retains its committed revision through undo");
        }
        using (var frozen = IfcEditBase.Open(Encoding.UTF8.GetBytes(source)))
        using (var edited = frozen.Apply(new IfcEditList().DeleteElement(new IfcEditTarget(null, new IfcLocalTarget(frozen.GetSourceDigest(), 27)))))
        using (var selected = edited.PrepareGeometry(strict with { Representation = "Clearance" }))
        using (var batches = edited.PrepareGeometryBatches(strict with { Representation = "Clearance" }))
            check(selected.CopySnapshot().EntityExpressIds is [18] && batches.Single().EntityExpressIds is [18] &&
                edited.DetectClashes(options: area).Clashes.Count == 0, "edited selection after deleting the bin");

        using var broken = IfcModel.Open(Encoding.UTF8.GetBytes(source.Replace("#14=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.)",
            "#14=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,-1.,1.)")));
        foreach (var side in new[] { area, new IfcClashOptions { RepresentationB = "Clearance", Geometry = strict },
            area with { RepresentationB = "Clearance" } })
        {
            var error = Throws<IfcGeometryException>(() => broken.DetectClashes(options: side));
            check(error.NativeStatus == 9 && error.Message.Contains("IncompleteGeometry") &&
                error.Report is { Failure: not null, FailureProductId: "18" }, "failing side owns strict report");
        }
        check(broken.DetectClashes([27], [18], area).Clashes.Count == 0, "out-of-set invalid root skipped before diagnostics");
        var best = strict with { Diagnostics = GeometryDiagnosticMode.BestEffort, DiagnosticCapacity = 8 };
        var skipped = broken.DetectClashes(options: new() { Geometry = best, RepresentationB = "Clearance" });
        check(Count(skipped.GeometryReportA, "exported_products") == 2 && Count(skipped.GeometryReportB, "skipped_products") == 1,
            "broken selected root never borrows a body");
        using var curves = IfcModel.Open(Encoding.UTF8.GetBytes(File.ReadAllText(Fixture("curve-quality.ifc.txt")).Replace("'Body'", "'Clearance'")));
        var limited = curves.DetectClashes(options: new() { RepresentationB = "Clearance",
            Geometry = best with { CurveQuality = new() { ChordErrorMetres = 0.001, MaxSegments = 3 } } });
        check(limited.GeometryReportB!.Counts.GetProperty("reasons").GetProperty("resource_limit").GetInt32() == 1,
            "side B retains curve quality");
    }
}
