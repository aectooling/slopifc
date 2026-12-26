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

            // #343: 25,000 swapped shared shapes collapse into 1 group of 25,000 in core memory.
            using (var groupedPanels = IfcComparison.Compare(from, to, new() { Group = IfcCompareGroupMode.SameChange }))
            {
                check(groupedPanels.Status == IfcCompareStatus.Complete &&
                    groupedPanels.Groups is not null &&
                    groupedPanels.Groups.Count == 1 &&
                    groupedPanels.Groups[0].GetProperty("count").GetInt64() == panels &&
                    groupedPanels.Groups[0].GetProperty("type").GetString() == "IFCSOLARDEVICE" &&
                    groupedPanels.Groups[0].GetProperty("kind").GetString() == "representation_changed" &&
                    groupedPanels.Groups[0].GetProperty("products").GetArrayLength() == panels,
                    $"#343: {panels} identical shape changes collapse into 1 group of {panels}");
            }
        }
        finally
        {
            if (File.Exists(savedPath)) File.Delete(savedPath);
        }

        // #343: 20-home kitchen remodel (40 entries -> 4 groups of 10, including list multiset delta).
        RunGroupingChecks(check);
    }

    private static void RunGroupingChecks(Action<bool, string> check)
    {
        using var model = IfcEditModel.Create(IfcEditSchema.Ifc4, new IfcBootstrapOptions("P"), out var ids);
        V R(ulong id) => V.Reference(id);
        V MakeShape(IfcEditTransaction tx, double high)
        {
            V New(string type, params V?[] attrs) => R(tx.CreateTyped(type, attrs));
            var solid = New("IfcExtrudedAreaSolid",
                New("IfcRectangleProfileDef", V.Enumeration("AREA"), null, null, 1.0, 0.6),
                null,
                New("IfcDirection", new[] { 0.0, 0.0, 1.0 }),
                high);
            return New("IfcProductDefinitionShape", null, null,
                new[] { New("IfcShapeRepresentation", R(ids.BodyContext), "Body", "SweptSolid", new[] { solid }) });
        }
        var counters = new List<ulong>();
        var walls = new List<ulong>();
        V lowShape, highShape;
        using (var tx = model.BeginTransaction())
        {
            lowShape = MakeShape(tx, 0.84);
            highShape = MakeShape(tx, 0.90);
            for (int n = 0; n < 20; n++)
            {
                var room = tx.CreateTyped("IfcSpace", [IfcEditModel.GenerateGlobalId(), null, "Kitchen", null, null, null, null, null, null, null, null]);
                var counter = tx.CreateTyped("IfcFurniture", [IfcEditModel.GenerateGlobalId(), null, "Counter", null, null, null, lowShape, null, null]);
                var wall = tx.CreateTyped("IfcWall", [IfcEditModel.GenerateGlobalId(), null, "Wall", null, null, null, lowShape, null, null]);
                tx.CreateTyped("IfcRelContainedInSpatialStructure", [IfcEditModel.GenerateGlobalId(), null, null, null, new[] { R(counter), R(wall) }, R(room)]);
                counters.Add(counter);
                walls.Add(wall);
            }
            tx.Publish();
        }
        var path = Path.Combine(Path.GetTempPath(), $"slopifc-compare-343-{Guid.NewGuid():N}.ifc");
        try
        {
            model.Save(path);
            using (var tx = model.BeginTransaction())
            {
                var edits = new List<IfcAttributeEdit>();
                for (int i = 0; i < counters.Count; i += 2)
                {
                    edits.Add(new IfcAttributeEdit(counters[i], 2, "Counter of oak"));
                    edits.Add(new IfcAttributeEdit(counters[i], 6, highShape));
                }
                tx.StageAttributes([.. edits]);
                tx.Publish();
            }
            for (int i = 0; i < walls.Count; i += 2) model.RemoveProduct(walls[i]);

            using IfcEditView from = model.AcquireView(IfcViewSelector.Saved), to = model.AcquireView(IfcViewSelector.Current);
            using (var ungrouped = IfcComparison.Compare(from, to))
            {
                check(ungrouped.Groups is null && !ungrouped.Summary.TryGetProperty("group", out _),
                    "#343: default ungrouped compare leaves Groups null and summary unchanged");
            }
            using (var grouped = IfcComparison.Compare(from, to, new() { Group = IfcCompareGroupMode.SameChange }))
            using (var full = IfcComparison.Compare(from, to, new() { Group = IfcCompareGroupMode.SameChange, FastPathOff = true }))
            {
                check(grouped.ContentSummaryBytes.Span.SequenceEqual(full.ContentSummaryBytes.Span),
                    "#343: grouped fast path matches full path");
                check(grouped.Groups is not null && grouped.Groups.Count == 4 &&
                    grouped.Groups.All(g => g.GetProperty("count").GetInt64() == 10 && g.GetProperty("products").GetArrayLength() == 10),
                    "#343: 20-home kitchen remodel collapses 40 entries into 4 groups of 10");
                var relGroup = grouped.Groups!.Single(g =>
                    g.GetProperty("type").GetString() == "IFCRELCONTAINEDINSPATIALSTRUCTURE" &&
                    g.TryGetProperty("attribute", out var attr) && attr.GetProperty("name").GetString() == "RelatedElements");
                check(relGroup.GetProperty("before").GetProperty("value").GetString() == "1 IFCWALL" &&
                    relGroup.GetProperty("after").ValueKind == System.Text.Json.JsonValueKind.Null &&
                    relGroup.GetProperty("delta").GetProperty("removed")[0].GetProperty("item").GetString() == "IFCWALL",
                    "#343: RelatedElements list delta collapses 10 rooms into '1 IFCWALL' removed");
                var page = grouped.GetPage(IfcComparePageKind.Groups, new() { Section = IfcCompareSection.Representation });
                check(page.Total == 1 && page.Rows.GetArrayLength() == 1,
                    "#343: GetPage(Groups) supports section filter");
            }
        }
        finally
        {
            if (File.Exists(path)) File.Delete(path);
        }

        // Regression checks for PR #356 review findings (truncation, bounded/list properties, provenance, duplicates).
        RunGroupingRegressionChecks(check);
    }

    private static void RunGroupingRegressionChecks(Action<bool, string> check)
    {
        const string head =
            "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" +
            "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n" +
            "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" +
            "#1=IFCPROJECT('0Cmp000000000000000001',$,'P',$,$,$,$,(#2),#3);\n" +
            "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n" +
            "#3=IFCUNITASSIGNMENT((#5));\n#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n" +
            "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n#6=IFCCARTESIANPOINT((0.,0.,0.));\n";
        const string tail = "ENDSEC;\nEND-ISO-10303-21;\n";

        IfcComparison Run(string a, string b, IfcCompareOptions opts)
        {
            using var ma = IfcEditModel.Open(System.Text.Encoding.UTF8.GetBytes(head + a + tail));
            using var mb = IfcEditModel.Open(System.Text.Encoding.UTF8.GetBytes(head + b + tail));
            using var va = ma.AcquireView(IfcViewSelector.Current);
            using var vb = mb.AcquireView(IfcViewSelector.Current);
            return IfcComparison.Compare(va, vb, opts);
        }

        // 1. preview_bytes=1 must not merge distinct property changes.
        string pBefore =
            "#10=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" +
            "#11=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('F30'),$);\n" +
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_WallCommon',$,(#11));\n" +
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" +
            "#20=IFCWALL('0Cmp000000000000000020',$,'W',$,$,$,$,$,$);\n" +
            "#21=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('F30'),$);\n" +
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_WallCommon',$,(#21));\n" +
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n";
        string pAfter = pBefore.Replace("11=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('F30')", "11=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('F60')")
            .Replace("21=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('F30')", "21=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('F90')");
        using (var r = Run(pBefore, pAfter, new() { Group = IfcCompareGroupMode.SameChange, Categories = IfcCompareCategories.Properties, Limits = new() { PreviewBytes = 1 } }))
        {
            check(r.Groups is not null && r.Groups.Count == 2 && r.Groups.All(g => g.GetProperty("count").GetInt64() == 1),
                "#343: preview_bytes=1 keeps distinct property changes separate");
        }

        // 2. IfcPropertyListValue multiset delta collapses [A, X]->[A] and [B, X]->[B].
        string lBefore =
            "#10=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" +
            "#11=IFCPROPERTYLISTVALUE('Data',$,(IFCLABEL('A'),IFCLABEL('X')),$);\n" +
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" +
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" +
            "#20=IFCWALL('0Cmp000000000000000020',$,'W',$,$,$,$,$,$);\n" +
            "#21=IFCPROPERTYLISTVALUE('Data',$,(IFCLABEL('B'),IFCLABEL('X')),$);\n" +
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" +
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n";
        string lAfter =
            "#10=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" +
            "#11=IFCPROPERTYLISTVALUE('Data',$,(IFCLABEL('A')),$);\n" +
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" +
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" +
            "#20=IFCWALL('0Cmp000000000000000020',$,'W',$,$,$,$,$,$);\n" +
            "#21=IFCPROPERTYLISTVALUE('Data',$,(IFCLABEL('B')),$);\n" +
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" +
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n";
        using (var r = Run(lBefore, lAfter, new() { Group = IfcCompareGroupMode.SameChange, Categories = IfcCompareCategories.Properties }))
        {
            check(r.Groups is not null && r.Groups.Count == 1 && r.Groups[0].GetProperty("count").GetInt64() == 2 &&
                r.Groups[0].GetProperty("delta").GetProperty("removed")[0].GetProperty("item").GetString() == "IFCLABEL('X')",
                "#343: IfcPropertyListValue multiset delta collapses shared removed element");
        }
    }
}
