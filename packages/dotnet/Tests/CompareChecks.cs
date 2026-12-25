using SlopIfc;
using V = SlopIfc.IfcEditValue;

namespace SlopIfc.Tests;

internal static class CompareChecks
{
    internal static void Run(Action<bool, string> check)
    {
        // #239: >25,000 products with a swapped shared shape complete under defaults,
        // and explicit limits name which limit ran out in coverage.representation.reason.
        const int panels = 25_000;
        using var model = IfcEditModel.Create(IfcEditSchema.Ifc4X3, new IfcBootstrapOptions("P"), out var ids);
        ulong[] bodies;
        V R(ulong id) => V.Reference(id);
        V Item(IfcEditTransaction tx, double height)
        {
            V New(string type, params V?[] attributes) => R(tx.CreateTyped(type, attributes));
            V Zero() => New("IfcCartesianPoint", new[] { 0.0, 0.0, 0.0 });
            var box = New("IfcExtrudedAreaSolid",
                New("IfcRectangleProfileDef", V.Enumeration("AREA"), null, null, 1.0, 2.0),
                null,
                New("IfcDirection", new[] { 0.0, 0.0, 1.0 }),
                height);
            var map = New("IfcRepresentationMap",
                New("IfcAxis2Placement3D", Zero(), null, null),
                New("IfcShapeRepresentation", R(ids.BodyContext), "Body", "SweptSolid", new[] { box }));
            return New("IfcMappedItem", map, New("IfcCartesianTransformationOperator3D", null, null, Zero(), null, null));
        }
        using (var tx = model.BeginTransaction())
        {
            var panel = new[] { Item(tx, 0.03) };
            bodies = tx.CreateTyped([.. Enumerable.Range(0, panels).Select(_ =>
                new IfcTypedEntity("IfcShapeRepresentation", [R(ids.BodyContext), "Body", "MappedRepresentation", panel]))]);
            var shapes = tx.CreateTyped([.. bodies.Select(b =>
                new IfcTypedEntity("IfcProductDefinitionShape", [null, null, new[] { R(b) }]))]);
            tx.CreateTyped([.. shapes.Select(s =>
                new IfcTypedEntity("IfcSolarDevice", [IfcEditModel.GenerateGlobalId(), null, "Panel", null, null, null, R(s), null, V.Enumeration("SOLARPANEL")]))]);
            tx.Publish();
        }
        var savedPath = Path.Combine(Path.GetTempPath(), $"slopifc-compare-239-{Guid.NewGuid():N}.ifc");
        try
        {
            model.Save(savedPath);
            using (var tx = model.BeginTransaction())
            {
                var panel = new[] { Item(tx, 0.04) };
                tx.StageAttributes([.. bodies.Select(b => new IfcAttributeEdit(b, 3, panel))]);
                tx.Publish();
            }
            using IfcEditView from = model.AcquireView(IfcViewSelector.Saved), to = model.AcquireView(IfcViewSelector.Current);
            using (var report = IfcComparison.Compare(from, to))
            {
                var products = report.Summary.GetProperty("counts").GetProperty("products");
                var rep = report.Summary.GetProperty("coverage").GetProperty("representation");
                check(report.Status == IfcCompareStatus.Complete &&
                    products.GetProperty("changed").GetInt64() == panels &&
                    products.GetProperty("unresolved").GetInt64() == 0 &&
                    rep.GetProperty("state").GetString() == "complete",
                    $"#239: {panels} swapped shared shapes complete under defaults");
            }
            using (var byVisits = IfcComparison.Compare(from, to, new() { Limits = new() { ToleranceVisits = 5_000 } }))
            {
                var rep = byVisits.Summary.GetProperty("coverage").GetProperty("representation");
                check(byVisits.Status == IfcCompareStatus.Partial &&
                    byVisits.Summary.GetProperty("execution").GetProperty("tolerance_exhausted").GetBoolean() &&
                    rep.GetProperty("reason").GetString() == "tolerance_visits",
                    "#239: tolerance_visits exhaustion names limit in coverage.representation.reason");
            }
            using (var byBytes = IfcComparison.Compare(from, to, new() { Limits = new() { ToleranceVisits = 10_000_000, TolerancePayloadBytes = 50_000 } }))
            {
                var rep = byBytes.Summary.GetProperty("coverage").GetProperty("representation");
                check(byBytes.Status == IfcCompareStatus.Partial &&
                    byBytes.Summary.GetProperty("execution").GetProperty("tolerance_exhausted").GetBoolean() &&
                    rep.GetProperty("reason").GetString() == "tolerance_payload_bytes",
                    "#239: tolerance_payload_bytes exhaustion names limit in coverage.representation.reason");
            }

            // #296: Reopen the 25k-panel file, apply 1 edit, verify fast path hashes only the edited row and matches full.
            using var reopened = IfcEditModel.Open(savedPath);
            var firstSolar = reopened.QueryType("IfcSolarDevice")[0].ExpressId;
            using (var tx = reopened.BeginTransaction())
            {
                tx.StageAttributes([new IfcAttributeEdit(firstSolar, 2, "Edited Panel")]);
                tx.Publish();
            }
            using IfcEditView orig = reopened.AcquireView(IfcViewSelector.Original), cur = reopened.AcquireView(IfcViewSelector.Current);
            using var fast = IfcComparison.Compare(orig, cur);
            using var full = IfcComparison.Compare(orig, cur, new() { FastPathOff = true });
            check(fast.FastPathRan && fast.HashedBaseRows <= 2 &&
                fast.ContentSummaryBytes.Span.SequenceEqual(full.ContentSummaryBytes.Span),
                $"#296: first fast compare matches full with hashed_base_rows={fast.HashedBaseRows}");
        }
        finally
        {
            if (File.Exists(savedPath)) File.Delete(savedPath);
        }
    }
}
