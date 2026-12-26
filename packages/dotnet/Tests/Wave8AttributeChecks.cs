using System.Collections.Concurrent;
using System.Diagnostics;
using System.Reflection;
using System.Text;
using SlopIfc;

namespace SlopIfc.Tests;

internal static class Wave8AttributeChecks
{
    internal static void Run(Action<bool, string> check)
    {
        CheckIssue266UnitsReproAndReaders(check);
        CheckNestedListsAndEdgeCases(check);
        CheckMutationsAndDisposalLifetime(check);
        CheckConcurrentEditAtomicity(check);
        CheckConcurrentEagerDisposalInFlight(check);
        CheckLargeListLinearScaling(check);
        CheckUnknownSchemaAndExtensionTypes(check);
        CheckBinaryAndSourceOverloadCompatibility(check);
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

    // #266: exact repro from the issue across IfcModel, IfcEditModel, and IfcEditedModel.
    private static void CheckIssue266UnitsReproAndReaders(Action<bool, string> check)
    {
        byte[] savedBytes;
        ulong unitsId;
        using (var live = IfcEditModel.Create(IfcEditSchema.Ifc4))
        {
            var ids = live.Bootstrap(new("P")).CreatedIds!.Bootstrap!;
            unitsId = ids.Units;
            VerifyUnits(live, unitsId, "IfcEditModel (bootstrapped)", check);
            using var saved = live.SaveBuffered();
            savedBytes = saved.Bytes.ToArray();
        }

        using (var eager = IfcModel.Open(savedBytes))
            VerifyUnits(eager, unitsId, "IfcModel", check);
        using (var reopened = IfcEditModel.Open(savedBytes))
            VerifyUnits(reopened, unitsId, "IfcEditModel (reopened)", check);
        using (var frozen = IfcEditBase.Open(savedBytes))
        using (var edited = frozen.Apply(IfcEditList.Empty))
            VerifyUnits(edited, unitsId, "IfcEditedModel", check);
    }

    private static void VerifyUnits(IIfcReader reader, ulong unitsId, string label, Action<bool, string> check)
    {
        var units = reader.Find(unitsId)!.Value;
        var count = units.GetAttribute("Units").ChildCount;
        check(count > 0, $"#266 ({label}): Units list is non-empty ({count})");

        var byIndex = new List<string>();
        var byNamedUlong = new List<string>();
        var byNamedInt = new List<string>();
        var byCaseInsensitive = new List<string>();
        for (ulong i = 0; i < count; i++)
        {
            var u0 = reader.Find(units.GetAttribute(0, i).ReferenceId)!.Value;
            var u1 = reader.Find(units.GetAttribute("Units", i).ReferenceId)!.Value;
            var u2 = reader.Find(units.GetAttribute("Units", (int)i).ReferenceId)!.Value;
            var u3 = reader.Find(units.GetAttribute("units", i).ReferenceId)!.Value;
            byIndex.Add($"{u0.GetAttribute("UnitType").Text} {u0.GetAttribute("Name").Text}");
            byNamedUlong.Add($"{u1.GetAttribute("UnitType").Text} {u1.GetAttribute("Name").Text}");
            byNamedInt.Add($"{u2.GetAttribute("UnitType").Text} {u2.GetAttribute("Name").Text}");
            byCaseInsensitive.Add($"{u3.GetAttribute("UnitType").Text} {u3.GetAttribute("Name").Text}");
        }

        var viaGetAttributes = new List<string>();
        IReadOnlyList<IfcValue> unitValues = units.GetAttributes("Units");
        foreach (var entry in unitValues)
        {
            var u = reader.Find(entry.ReferenceId)!.Value;
            viaGetAttributes.Add($"{u.GetAttribute("UnitType").Text} {u.GetAttribute("Name").Text}");
        }

        check(byNamedUlong.SequenceEqual(byIndex) && byNamedInt.SequenceEqual(byIndex) &&
            byCaseInsensitive.SequenceEqual(byIndex) && viaGetAttributes.SequenceEqual(byIndex) &&
            unitValues.Count == (int)count && byIndex.Contains("LENGTHUNIT METRE"),
            $"#266 ({label}): named path and GetAttributes match indexed reads ({string.Join(", ", viaGetAttributes)})");

        // Second iteration and indexing on the returned IReadOnlyList<IfcValue> match.
        check(units.GetAttributes("UNITS").SequenceEqual(unitValues) &&
            unitValues[0] == units.GetAttribute("Units", 0) &&
            unitValues[(int)count - 1] == units.GetAttribute("Units", count - 1),
            $"#266 ({label}): GetAttributes returns indexable, multi-pass list");
    }

    // Nested list paths, empty lists (), omitted $, scalars, derived *, typed wrappers, binary,
    // invalid UTF-8 strings inside lists, and out-of-range indices.
    private static void CheckNestedListsAndEdgeCases(Action<bool, string> check)
    {
        const string head =
            "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" +
            "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n" +
            "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n";
        const string body =
            "#1=IFCPROJECT('0000000000000000000001',$,'Proj',$,$,$,$,$,#2);\n" +
            "#2=IFCUNITASSIGNMENT((#3));\n" +
            "#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" +
            "#4=IFCCARTESIANPOINTLIST3D(((0.,1.,2.),(3.,4.,5.),(6.,7.,8.)));\n" +
            "#5=IFCTRIANGULATEDFACESET(#4,$,.T.,((1,2,3)),$);\n" +
            "#6=IFCWALL('0000000000000000000006',$,'MainWall',$,$,#12,$,$,$);\n" +
            "#7=IFCWALLTYPE('0000000000000000000007',$,'TypeA',$,$,$,$,$,$,.STANDARD.);\n" +
            "#8=IFCPROPERTYSINGLEVALUE('Status',$,IFCLABEL('Checked'),$);\n" +
            "#9=IFCDIRECTION(());\n" +
            "#10=IFCBUILDINGSTOREY('0000000000000000000010',$,'L1',$,$,$,$,$,.ELEMENT.,3.5);\n" +
            "#11=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#13,$);\n" +
            "#12=IFCLOCALPLACEMENT($,#13);\n" +
            "#13=IFCAXIS2PLACEMENT3D(#14,$,$);\n" +
            "#14=IFCCARTESIANPOINT((10.,20.,30.));\n" +
            "#15=IFCPIXELTEXTURE(.T.,.T.,$,$,$,1,1,1,(\"0FF\"));\n" +
            "#16=IFCTELECOMADDRESS(.OFFICE.,$,$,('Südwand','Nordwand','S\\X2\\00FC\\X0\\dwand'),$,$,$,$,$);\n" +
            "#17=IFCPROPERTYLISTVALUE('Mixed',$,(IFCLABEL('a'),IFCINTEGER(42),IFCBOOLEAN(.T.)),$);\n" +
            "#18=IFCINDEXEDPOLYGONALFACE((-9223372036854775808,9223372036854775807));\n" +
            "ENDSEC;\nEND-ISO-10303-21;\n";
        var bytes = Encoding.Latin1.GetBytes(head + body);
        byte[] expectedSued = [0x53, 0xFC, 0x64, 0x77, 0x61, 0x6E, 0x64];

        void VerifyAll(IIfcReader reader, string label)
        {
            var project = reader.Find(1)!.Value;
            var unit = reader.Find(3)!.Value;
            var pointList = reader.Find(4)!.Value;
            var faceSet = reader.Find(5)!.Value;
            var wall = reader.Find(6)!.Value;
            var wallType = reader.Find(7)!.Value;
            var prop = reader.Find(8)!.Value;
            var emptyDir = reader.Find(9)!.Value;
            var storey = reader.Find(10)!.Value;
            var ctx = reader.Find(11)!.Value;
            var pt = reader.Find(14)!.Value;
            var pixelTex = reader.Find(15)!.Value;
            var telecom = reader.Find(16)!.Value;
            var listProp = reader.Find(17)!.Value;
            var polyFace = reader.Find(18)!.Value;

            // Nested list reads: IfcCartesianPointList3D.CoordList
            var coordListDesc = pointList.GetAttribute("CoordList");
            check(coordListDesc.Kind == IfcValueKind.List && coordListDesc.ChildCount == 3 &&
                pointList.GetAttribute("CoordList", []) == coordListDesc,
                $"#266 ({label}): empty path returns attribute descriptor");

            check(pointList.GetAttribute("CoordList", 0, 1).Real == 1.0 &&
                pointList.GetAttribute("CoordList", 1, 2).Real == 5.0 &&
                pointList.GetAttribute("CoordList", (ulong)2, (ulong)0).Real == 6.0 &&
                pointList.GetAttribute("CoordList", 2, 2).Real == 8.0,
                $"#266 ({label}): nested GetAttribute(\"CoordList\", row, col)");

            var rows = pointList.GetAttributes("CoordList");
            check(rows.Count == 3 && rows.All(r => r.Kind == IfcValueKind.List && r.ChildCount == 3) &&
                pointList.GetAttributes("CoordList", []).SequenceEqual(rows),
                $"#266 ({label}): GetAttributes(\"CoordList\") returns row descriptors");

            var row1 = pointList.GetAttributes("CoordList", 1);
            var row2 = pointList.GetAttributes("CoordList", (ulong)2);
            check(row1.Select(v => v.Real).SequenceEqual([3.0, 4.0, 5.0]) &&
                row2.Select(v => v.Real).SequenceEqual([6.0, 7.0, 8.0]),
                $"#266 ({label}): nested GetAttributes(\"CoordList\", row)");

            // Nested list on IfcTriangulatedFaceSet.CoordIndex
            check(faceSet.GetAttribute("CoordIndex", 0, 0).Integer == 1 &&
                faceSet.GetAttribute("CoordIndex", 0, 2).Integer == 3 &&
                faceSet.GetAttributes("CoordIndex", 0).Select(v => v.Integer).SequenceEqual([1L, 2L, 3L]),
                $"#266 ({label}): nested CoordIndex reads");

            // Simple numeric list on IfcCartesianPoint.Coordinates & 64-bit integer bounds
            check(pt.GetAttributes("Coordinates").Select(v => v.Real).SequenceEqual([10.0, 20.0, 30.0]) &&
                pt.GetAttribute("Coordinates", 1).Real == 20.0,
                $"#266 ({label}): CartesianPoint Coordinates");
            check(polyFace.GetAttributes("CoordIndex").Select(v => v.Integer).SequenceEqual([long.MinValue, long.MaxValue]),
                $"#266 ({label}): 64-bit integer bounds in GetAttributes");

            // Invalid UTF-8 & escaped UTF-8 strings inside lists preserve RawTextBytes and HasInvalidUtf8 identically
            var phones = telecom.GetAttributes("TelephoneNumbers");
            check(phones.Count == 3 &&
                phones[0].HasInvalidUtf8 && phones[0].Text == "S\uFFFDdwand" &&
                phones[0].RawTextBytes.Span.SequenceEqual(expectedSued) &&
                !phones[0].TryGetUtf8Bytes(out var raw0) && raw0.Span.SequenceEqual(expectedSued) &&
                phones[0] == telecom.GetAttribute("TelephoneNumbers", 0) &&
                !phones[1].HasInvalidUtf8 && phones[1].Text == "Nordwand" &&
                !phones[2].HasInvalidUtf8 && phones[2].Text == "Südwand",
                $"#266 ({label}): GetAttributes preserves invalid UTF-8 RawTextBytes and decoded escapes");

            // List of TypedWrappers matches GetAttribute element-by-element
            var mixed = listProp.GetAttributes("ListValues");
            check(mixed.Count == 3 &&
                mixed[0] == listProp.GetAttribute("ListValues", 0) &&
                mixed[1] == listProp.GetAttribute("ListValues", 1) &&
                mixed[2] == listProp.GetAttribute("ListValues", 2) &&
                mixed[0] is { Kind: IfcValueKind.TypedWrapper, Text: "IFCLABEL", ChildCount: 1 } &&
                listProp.GetAttribute("ListValues", 2, 0) is { Kind: IfcValueKind.Enumeration, Text: "T" },
                $"#266 ({label}): GetAttributes on TypedWrapper list matches GetAttribute");

            // Empty list ()
            check(emptyDir.GetAttribute("DirectionRatios") is { Kind: IfcValueKind.List, ChildCount: 0 } &&
                emptyDir.GetAttributes("DirectionRatios").Count == 0,
                $"#266 ({label}): empty list () yields 0 elements");
            Throws<IfcException>(() => _ = emptyDir.GetAttribute("DirectionRatios", 0), check,
                $"#266 ({label}): index 0 into empty list throws IfcException");

            // Omitted $ optional list attributes return empty list from GetAttributes, and throw on indexed descent
            check(project.GetAttribute("RepresentationContexts").Kind == IfcValueKind.Omitted &&
                project.GetAttributes("RepresentationContexts").Count == 0 &&
                wallType.GetAttribute("HasPropertySets").Kind == IfcValueKind.Omitted &&
                wallType.GetAttributes("HasPropertySets").Count == 0 &&
                faceSet.GetAttribute("Normals").Kind == IfcValueKind.Omitted &&
                faceSet.GetAttributes("Normals").Count == 0,
                $"#266 ({label}): omitted $ yields empty list in GetAttributes");
            Throws<IfcException>(() => _ = wallType.GetAttribute("HasPropertySets", 0), check,
                $"#266 ({label}): indexing into omitted $ throws IfcException");

            // TypedWrapper: GetAttribute("NominalValue", 0) unwraps; GetAttributes("NominalValue") rejects non-list
            check(prop.GetAttribute("NominalValue") is { Kind: IfcValueKind.TypedWrapper, Text: "IFCLABEL", ChildCount: 1 } &&
                prop.GetAttribute("NominalValue", 0) is { Kind: IfcValueKind.String, Text: "Checked" },
                $"#266 ({label}): GetAttribute unwraps TypedWrapper child");
            Throws<InvalidOperationException>(() => _ = prop.GetAttributes("NominalValue"), check,
                $"#266 ({label}): GetAttributes rejects TypedWrapper",
                e => e.Message.Contains("NominalValue") && e.Message.Contains("TypedWrapper"));

            // Non-list scalar kinds reject GetAttributes with clear InvalidOperationException
            Throws<InvalidOperationException>(() => _ = wall.GetAttributes("Name"), check,
                $"#266 ({label}): GetAttributes rejects String",
                e => e.Message.Contains("Name") && e.Message.Contains("String"));
            Throws<InvalidOperationException>(() => _ = unit.GetAttributes("UnitType"), check,
                $"#266 ({label}): GetAttributes rejects Enumeration",
                e => e.Message.Contains("UnitType") && e.Message.Contains("Enumeration"));
            Throws<InvalidOperationException>(() => _ = wall.GetAttributes("ObjectPlacement"), check,
                $"#266 ({label}): GetAttributes rejects Reference",
                e => e.Message.Contains("ObjectPlacement") && e.Message.Contains("Reference"));
            Throws<InvalidOperationException>(() => _ = storey.GetAttributes("Elevation"), check,
                $"#266 ({label}): GetAttributes rejects Real",
                e => e.Message.Contains("Elevation") && e.Message.Contains("Real"));
            Throws<InvalidOperationException>(() => _ = ctx.GetAttributes("CoordinateSpaceDimension"), check,
                $"#266 ({label}): GetAttributes rejects Integer",
                e => e.Message.Contains("CoordinateSpaceDimension") && e.Message.Contains("Integer"));
            Throws<InvalidOperationException>(() => _ = unit.GetAttributes("Dimensions"), check,
                $"#266 ({label}): GetAttributes rejects Derived",
                e => e.Message.Contains("Dimensions") && e.Message.Contains("Derived"));
            var pixelValues = pixelTex.GetAttributes("Pixel");
            check(pixelValues.Count == 1 && pixelValues[0].Kind == IfcValueKind.Binary &&
                pixelValues[0] == pixelTex.GetAttribute("Pixel", 0),
                $"#266 ({label}): Binary element in GetAttributes matches GetAttribute");
            Throws<InvalidOperationException>(() => _ = pixelTex.GetAttributes("Pixel", 0), check,
                $"#266 ({label}): GetAttributes rejects Binary leaf",
                e => e.Message.Contains("Pixel[0]") && e.Message.Contains("Binary"));
            Throws<InvalidOperationException>(() => _ = pointList.GetAttributes("CoordList", 0, 1), check,
                $"#266 ({label}): GetAttributes rejects nested Real leaf",
                e => e.Message.Contains("CoordList[0][1]") && e.Message.Contains("Real"));

            // Argument validation and out-of-range errors
            Throws<ArgumentException>(() => _ = wall.GetAttribute("NoSuchAttribute", 0), check,
                $"#266 ({label}): unknown attribute name in GetAttribute(name, int)");
            Throws<ArgumentException>(() => _ = wall.GetAttribute("NoSuchAttribute", 0UL), check,
                $"#266 ({label}): unknown attribute name in GetAttribute(name, params ulong[])");
            Throws<ArgumentException>(() => _ = wall.GetAttributes("NoSuchAttribute"), check,
                $"#266 ({label}): unknown attribute name in GetAttributes(name)");
            Throws<ArgumentException>(() => _ = wall.GetAttributes("NoSuchAttribute", 0), check,
                $"#266 ({label}): unknown attribute name in GetAttributes(name, int)");
            Throws<ArgumentNullException>(() => _ = wall.GetAttribute((string)null!, 0), check,
                $"#266 ({label}): null name in GetAttribute(name, int)");
            Throws<ArgumentNullException>(() => _ = wall.GetAttribute((string)null!, 0UL), check,
                $"#266 ({label}): null name in GetAttribute(name, params ulong[])");
            Throws<ArgumentException>(() => _ = wall.GetAttribute("", 0), check,
                $"#266 ({label}): empty name in GetAttribute(name, int)");
            Throws<ArgumentNullException>(() => _ = wall.GetAttributes((string)null!), check,
                $"#266 ({label}): null name in GetAttributes(name)");
            Throws<ArgumentException>(() => _ = wall.GetAttributes(""), check,
                $"#266 ({label}): empty name in GetAttributes(name)");
            Throws<ArgumentNullException>(() => _ = pt.GetAttribute("Coordinates", (ulong[])null!), check,
                $"#266 ({label}): null path in GetAttribute(name, params ulong[])");
            Throws<ArgumentNullException>(() => _ = pt.GetAttributes("Coordinates", (ulong[])null!), check,
                $"#266 ({label}): null path in GetAttributes(name, params ulong[])");
            Throws<ArgumentNullException>(() => _ = pt.GetAttribute((ulong[])null!), check,
                $"#266 ({label}): null path in GetAttribute(params ulong[])");
            Throws<ArgumentOutOfRangeException>(() => _ = pt.GetAttribute("Coordinates", -1), check,
                $"#266 ({label}): negative int index in GetAttribute");
            Throws<ArgumentOutOfRangeException>(() => _ = pointList.GetAttributes("CoordList", -1), check,
                $"#266 ({label}): negative int index in GetAttributes");
            Throws<IfcException>(() => _ = pt.GetAttribute("Coordinates", 3), check,
                $"#266 ({label}): out-of-range int index throws IfcException");
            Throws<IfcException>(() => _ = pt.GetAttribute("Coordinates", 99UL), check,
                $"#266 ({label}): out-of-range ulong index throws IfcException");
            Throws<IfcException>(() => _ = pt.GetAttribute("Coordinates", ulong.MaxValue), check,
                $"#266 ({label}): ulong.MaxValue index throws IfcException");
            Throws<IfcException>(() => _ = pointList.GetAttribute("CoordList", 0, 99), check,
                $"#266 ({label}): out-of-range nested index throws IfcException");
            Throws<IfcException>(() => _ = pointList.GetAttributes("CoordList", 99), check,
                $"#266 ({label}): out-of-range GetAttributes nested path throws IfcException");
            Throws<IfcException>(() => _ = wall.GetAttribute("Name", 0), check,
                $"#266 ({label}): indexing into scalar String throws IfcException");
        }

        using (var eager = IfcModel.Open(bytes)) VerifyAll(eager, "IfcModel");
        using (var live = IfcEditModel.Open(bytes)) VerifyAll(live, "IfcEditModel");
        using (var frozen = IfcEditBase.Open(bytes))
        using (var edited = frozen.Apply(IfcEditList.Empty)) VerifyAll(edited, "IfcEditedModel");
    }

    // Live mutations, overlay edits, uninitialized references, and post-disposal lifetime.
    private static void CheckMutationsAndDisposalLifetime(Action<bool, string> check)
    {
        const string step = """
            ISO-10303-21;
            HEADER;
            FILE_DESCRIPTION((''),'2;1');
            FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
            FILE_SCHEMA(('IFC4'));
            ENDSEC;
            DATA;
            #1=IFCCARTESIANPOINT((1.,2.,3.));
            #2=IFCWALL('0000000000000000000002',$,'Wall',$,$,$,$,$,$);
            ENDSEC;
            END-ISO-10303-21;
            """;
        var bytes = Encoding.UTF8.GetBytes(step);

        // Live edit mutation updates subsequent reads while earlier GetAttributes snapshot stays owned.
        IReadOnlyList<IfcValue> snapshotBefore;
        IfcEntityRef disposedRef;
        using (var live = IfcEditModel.Open(bytes))
        {
            var pt = live.Find(1)!.Value;
            disposedRef = pt;
            snapshotBefore = pt.GetAttributes("Coordinates");
            live.Commit([new IfcAttributeEdit(1, 0, IfcEditValue.List([10.0, 20.0]))]);
            var after = pt.GetAttributes("Coordinates");
            check(snapshotBefore.Select(v => v.Real).SequenceEqual([1.0, 2.0, 3.0]) &&
                after.Select(v => v.Real).SequenceEqual([10.0, 20.0]) &&
                pt.GetAttribute("Coordinates", 1).Real == 20.0,
                "#266: live edit reflects updated list while prior GetAttributes snapshot is owned");
            Throws<IfcException>(() => _ = pt.GetAttribute("Coordinates", 2), check,
                "#266: shrunk list rejects old index 2");
        }
        // Snapshot outlives disposal; new reads on disposed entity throw ObjectDisposedException.
        check(snapshotBefore.Select(v => v.Real).SequenceEqual([1.0, 2.0, 3.0]),
            "#266: GetAttributes snapshot outlives reader disposal");
        Throws<ObjectDisposedException>(() => _ = disposedRef.GetAttribute("Coordinates", 0), check,
            "#266: GetAttribute(name, int) throws ObjectDisposedException after disposal");
        Throws<ObjectDisposedException>(() => _ = disposedRef.GetAttributes("Coordinates"), check,
            "#266: GetAttributes(name) throws ObjectDisposedException after disposal");

        // Applied overlay edit via IfcEditBase / IfcEditedModel creates a new list attribute on a property set.
        using (var frozen = IfcEditBase.Open(bytes))
        using (var edited = frozen.Apply(new IfcEditList()
            .SetProperty("0000000000000000000002", "Pset_Wave8", "First", IfcEditValue.Text("A"))
            .SetProperty("0000000000000000000002", "Pset_Wave8", "Second", IfcEditValue.Text("B"))))
        {
            var pset = edited.QueryType("IfcPropertySet").Single(p => p.GetAttribute("Name").Text == "Pset_Wave8");
            var props = pset.GetAttributes("HasProperties");
            check(props.Count == 2 &&
                edited.Find(pset.GetAttribute("HasProperties", 0).ReferenceId)!.Value.GetAttribute("Name").Text == "First" &&
                edited.Find(pset.GetAttribute("HasProperties", 1UL).ReferenceId)!.Value.GetAttribute("Name").Text == "Second" &&
                props.Select(v => edited.Find(v.ReferenceId)!.Value.GetAttribute("Name").Text).SequenceEqual(["First", "Second"]),
                "#266: IfcEditedModel reflects overlay list attribute via named path and GetAttributes");
        }

        // Uninitialized IfcEntityRef throws InvalidOperationException.
        IfcEntityRef empty = default;
        Throws<InvalidOperationException>(() => _ = empty.GetAttribute("Coordinates", 0), check,
            "#266: default(IfcEntityRef).GetAttribute(name, int) throws InvalidOperationException");
        Throws<InvalidOperationException>(() => _ = empty.GetAttribute("Coordinates", 0UL), check,
            "#266: default(IfcEntityRef).GetAttribute(name, params ulong[]) throws InvalidOperationException");
        Throws<InvalidOperationException>(() => _ = empty.GetAttributes("Coordinates"), check,
            "#266: default(IfcEntityRef).GetAttributes(name) throws InvalidOperationException");
    }

    // Round-1 finding #1: concurrent commits on IfcEditModel must never tear GetAttributes across revisions.
    private static void CheckConcurrentEditAtomicity(Action<bool, string> check)
    {
        var bytes = Encoding.ASCII.GetBytes(
            "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n" +
            "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCCARTESIANPOINT((1.,1.,1.));\nENDSEC;\nEND-ISO-10303-21;\n");
        using var live = IfcEditModel.Open(bytes);
        var point = live.Find(1)!.Value;
        var one = new IfcAttributeEdit(1, 0, new double[] { 1, 1, 1 });
        var two = new IfcAttributeEdit(1, 0, new double[] { 2, 2, 2 });
        _ = point.GetAttributes("Coordinates");

        using var barrier = new Barrier(2);
        var writer = Task.Run(() =>
        {
            barrier.SignalAndWait();
            for (var i = 0; i < 1000; i++)
            {
                live.Commit([i % 2 == 0 ? two : one]);
                Thread.Yield();
            }
        });

        barrier.SignalAndWait();
        var mixed = 0;
        var reads = 0;
        do
        {
            var result = point.GetAttributes("Coordinates");
            reads++;
            if (result.Count != 3 || result.Any(v => v.Real != result[0].Real)) mixed++;
        } while (!writer.IsCompleted);
        writer.GetAwaiter().GetResult();
        check(mixed == 0 && reads > 0, $"#266: GetAttributes never tears across concurrent commits ({mixed} mixed of {reads} reads)");
    }

    // Round-1 finding #4: disposing an eager IfcModel while GetAttributes is running lets the in-flight read finish.
    private static void CheckConcurrentEagerDisposalInFlight(Action<bool, string> check)
    {
        const int rowCount = 300_000;
        var sb = new StringBuilder(rowCount * 11 + 256);
        sb.Append("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n");
        sb.Append("FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCCARTESIANPOINTLIST3D((");
        for (var i = 0; i < rowCount; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append("(1.,2.,3.)");
        }
        sb.Append("));\nENDSEC;\nEND-ISO-10303-21;\n");
        var bytes = Encoding.ASCII.GetBytes(sb.ToString());

        using var eager = IfcModel.Open(bytes);
        var points = eager.Find(1)!.Value;
        _ = points.GetAttribute("CoordList");
        using var starting = new ManualResetEventSlim();
        int? completedCount = null;
        Exception? readError = null;
        var read = Task.Run(() =>
        {
            starting.Set();
            try { completedCount = points.GetAttributes("CoordList").Count; }
            catch (Exception error) { readError = error; }
        });
        starting.Wait();
        Thread.Sleep(5);
        eager.Dispose();
        read.Wait();
        check(readError is null && completedCount == rowCount,
            $"#266: eager Dispose during in-flight GetAttributes lets read finish (count={completedCount}, error={readError?.GetType().Name})");
        Throws<ObjectDisposedException>(() => _ = points.GetAttributes("CoordList"), check,
            "#266: subsequent GetAttributes after Dispose throws ObjectDisposedException");

        // Round-2 P2: cold-cache disposal immediately after AttributeIndices inserts the type entry
        // must still finish cleanly because the same HandleLease spans name resolution and value/list reads.
        const BindingFlags nonPublic = BindingFlags.NonPublic | BindingFlags.Instance;
        var cacheField = typeof(IfcModel).GetFields(nonPublic).Single(f => f.FieldType.Name == "AttributeIndices");
        var byTypeField = cacheField.FieldType.GetField("byType", nonPublic)!;
        for (var round = 0; round < 10; round++)
        {
            using var coldList = IfcModel.Open(bytes);
            var entity = coldList.Find(1)!.Value;
            var typeId = entity.TypeId;
            var cache = (ConcurrentDictionary<uint, ConcurrentDictionary<string, uint>>)byTypeField.GetValue(cacheField.GetValue(coldList))!;
            var task = Task.Run(() => entity.GetAttributes("CoordList").Count);
            while (!cache.ContainsKey(typeId) && !task.IsCompleted) Thread.SpinWait(1);
            coldList.Dispose();
            var count = task.GetAwaiter().GetResult();
            check(count == rowCount, $"#266: cold-cache GetAttributes finished after Dispose (round {round}, count={count})");
        }
        for (var round = 0; round < 10; round++)
        {
            using var coldValue = IfcModel.Open(bytes);
            var entity = coldValue.Find(1)!.Value;
            var typeId = entity.TypeId;
            var cache = (ConcurrentDictionary<uint, ConcurrentDictionary<string, uint>>)byTypeField.GetValue(cacheField.GetValue(coldValue))!;
            var task = Task.Run(() => entity.GetAttribute("CoordList", 0, 1).Real);
            while (!cache.ContainsKey(typeId) && !task.IsCompleted) Thread.SpinWait(1);
            coldValue.Dispose();
            var value = task.GetAwaiter().GetResult();
            check(value == 2.0, $"#266: cold-cache GetAttribute(name, path) finished after Dispose (round {round}, value={value})");
        }
    }

    // Round-1 finding #3: O(N) list materialization across IfcModel, IfcEditModel, and IfcEditedModel.
    private static void CheckLargeListLinearScaling(Action<bool, string> check)
    {
        const int rowCount = 32_000;
        var sb = new StringBuilder(rowCount * 11 + 256);
        sb.Append("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n");
        sb.Append("FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCCARTESIANPOINTLIST3D((");
        for (var i = 0; i < rowCount; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append("(1.,2.,3.)");
        }
        sb.Append("));\nENDSEC;\nEND-ISO-10303-21;\n");
        var bytes = Encoding.ASCII.GetBytes(sb.ToString());

        using var eager = IfcModel.Open(bytes);
        using var live = IfcEditModel.Open(bytes);
        using var frozen = IfcEditBase.Open(bytes);
        using var edited = frozen.Apply(IfcEditList.Empty);
        foreach (var (label, reader) in new (string, IIfcReader)[] { ("IfcModel", eager), ("IfcEditModel", live), ("IfcEditedModel", edited) })
        {
            var points = reader.Find(1)!.Value;
            _ = points.GetAttribute("CoordList");
            var sw = Stopwatch.StartNew();
            var list = points.GetAttributes("CoordList");
            sw.Stop();
            check(list.Count == rowCount && list[0].ChildCount == 3 && list[^1].ChildCount == 3 && sw.ElapsedMilliseconds < 2000,
                $"#266 ({label}): O(N) GetAttributes on {rowCount} rows finished in {sw.ElapsedMilliseconds}ms");
        }
    }

    // Unsupported/unknown schemas and opaque extension types fail cleanly on named lookups while numeric paths work.
    private static void CheckUnknownSchemaAndExtensionTypes(Action<bool, string> check)
    {
        const string unknownSchemaStep = """
            ISO-10303-21;
            HEADER;
            FILE_DESCRIPTION((''),'2;1');
            FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
            FILE_SCHEMA(('IFC4X2'));
            ENDSEC;
            DATA;
            #1=IFCUNITASSIGNMENT((#2));
            #2=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
            ENDSEC;
            END-ISO-10303-21;
            """;
        using (var model = IfcModel.Open(Encoding.UTF8.GetBytes(unknownSchemaStep)))
        {
            var units = model.Find(1)!.Value;
            check(units.GetAttribute(0, 0).ReferenceId == 2,
                "#266 (IFC4X2): numeric path still reads list element on unknown schema");
            Throws<IfcException>(() => _ = units.GetAttribute("Units", 0), check,
                "#266 (IFC4X2): GetAttribute(name, int) throws IfcException on unknown schema");
            Throws<IfcException>(() => _ = units.GetAttribute("Units", 0UL), check,
                "#266 (IFC4X2): GetAttribute(name, params ulong[]) throws IfcException on unknown schema");
            Throws<IfcException>(() => _ = units.GetAttributes("Units"), check,
                "#266 (IFC4X2): GetAttributes(name) throws IfcException on unknown schema");
        }

        const string opaqueTypeStep = """
            ISO-10303-21;
            HEADER;
            FILE_DESCRIPTION((''),'2;1');
            FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
            FILE_SCHEMA(('IFC4'));
            ENDSEC;
            DATA;
            #1=IFCCUSTOMOPAQUETHING((1,2,3));
            ENDSEC;
            END-ISO-10303-21;
            """;
        var opaqueBytes = Encoding.UTF8.GetBytes(opaqueTypeStep);
        using (var eager = IfcModel.Open(opaqueBytes))
        {
            var ext = eager.Find(1)!.Value;
            check(ext.GetAttribute(0, 1).Integer == 2, "#266 (opaque IfcModel): numeric path works");
            Throws<IfcException>(() => _ = ext.GetAttribute("Items", 0), check,
                "#266 (opaque IfcModel): named path throws IfcException");
            Throws<IfcException>(() => _ = ext.GetAttributes("Items"), check,
                "#266 (opaque IfcModel): GetAttributes throws IfcException");
        }
        using (var live = IfcEditModel.Open(opaqueBytes))
        {
            var ext = live.Find(1)!.Value;
            check(ext.GetAttribute(0, 1).Integer == 2, "#266 (opaque IfcEditModel): numeric path works");
            Throws<ArgumentException>(() => _ = ext.GetAttribute("Items"), check,
                "#266 (opaque IfcEditModel): GetAttribute(name) throws ArgumentException");
            Throws<ArgumentException>(() => _ = ext.GetAttribute("Items", 0), check,
                "#266 (opaque IfcEditModel): named path throws ArgumentException");
            Throws<ArgumentException>(() => _ = ext.GetAttributes("Items"), check,
                "#266 (opaque IfcEditModel): GetAttributes throws ArgumentException");
        }
    }

    // Verify CLR binary compatibility for existing GetAttribute(string) / GetAttribute(ulong[]) callers
    // and full source compatibility (including Round-1 finding #2 repros) via IfcEntityRefExtensions.
    private static void CheckBinaryAndSourceOverloadCompatibility(Action<bool, string> check)
    {
        var getAttrString = typeof(IfcEntityRef).GetMethod(nameof(IfcEntityRef.GetAttribute), [typeof(string)]);
        var getAttrUlongs = typeof(IfcEntityRef).GetMethod(nameof(IfcEntityRef.GetAttribute), [typeof(ulong[])]);
        var getAttrsName = typeof(IfcEntityRef).GetMethod(nameof(IfcEntityRef.GetAttributes), [typeof(string)]);
        var extAttrNameInt = typeof(IfcEntityRefExtensions).GetMethod(nameof(IfcEntityRefExtensions.GetAttribute), [typeof(IfcEntityRef), typeof(string), typeof(int)]);
        var extAttrNameUlongs = typeof(IfcEntityRefExtensions).GetMethod(nameof(IfcEntityRefExtensions.GetAttribute), [typeof(IfcEntityRef), typeof(string), typeof(ulong[])]);
        var extAttrsNameInt = typeof(IfcEntityRefExtensions).GetMethod(nameof(IfcEntityRefExtensions.GetAttributes), [typeof(IfcEntityRef), typeof(string), typeof(int)]);
        var extAttrsNameUlongs = typeof(IfcEntityRefExtensions).GetMethod(nameof(IfcEntityRefExtensions.GetAttributes), [typeof(IfcEntityRef), typeof(string), typeof(ulong[])]);

        check(getAttrString is not null && getAttrString.ReturnType == typeof(IfcValue) &&
            getAttrUlongs is not null && getAttrUlongs.ReturnType == typeof(IfcValue) &&
            getAttrsName is not null && getAttrsName.ReturnType == typeof(IReadOnlyList<IfcValue>) &&
            extAttrNameInt is not null && extAttrNameInt.ReturnType == typeof(IfcValue) &&
            extAttrNameUlongs is not null && extAttrNameUlongs.ReturnType == typeof(IfcValue) &&
            extAttrsNameInt is not null && extAttrsNameInt.ReturnType == typeof(IReadOnlyList<IfcValue>) &&
            extAttrsNameUlongs is not null && extAttrsNameUlongs.ReturnType == typeof(IReadOnlyList<IfcValue>),
            "#266: exact CLR instance and extension signatures exist (binary compatibility preserved)");

        // Round-1 finding #2: all three pre-existing source-compat patterns compile and keep base semantics.
        using (var boot = IfcEditModel.Create(IfcEditSchema.Ifc4))
        {
            var ids = boot.Bootstrap(new("P")).CreatedIds!.Bootstrap!;
            var units = boot.Find(ids.Units)!.Value;
            var expectedSecondUnit = units.GetAttribute(0, 1).ReferenceId;
            check(units.GetAttribute(default, 1).ReferenceId == expectedSecondUnit &&
                units.GetAttribute(default, 1UL).ReferenceId == expectedSecondUnit &&
                new[] { "Units" }.Select(units.GetAttribute).Single().ChildCount > 0 &&
                new[] { "Units" }.Select(units.GetAttributes).Single().Count > 0,
                "#266: pre-existing Select(e.GetAttribute) and GetAttribute(default, 1/1UL) preserve base resolution");
        }

        const string step = """
            ISO-10303-21;
            HEADER;
            FILE_DESCRIPTION((''),'2;1');
            FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
            FILE_SCHEMA(('IFC4'));
            ENDSEC;
            DATA;
            #1=IFCCARTESIANPOINTLIST3D(((10.,20.,30.),(40.,50.,60.)));
            ENDSEC;
            END-ISO-10303-21;
            """;
        using var model = IfcModel.Open(Encoding.UTF8.GetBytes(step));
        var pts = model.Find(1)!.Value;

        // Invoke legacy GetAttribute(string) via reflection (simulating pre-existing compiled binary).
        var reflected = (IfcValue)getAttrString!.Invoke(pts, ["CoordList"])!;
        check(reflected.Kind == IfcValueKind.List && reflected.ChildCount == 2,
            "#266: legacy GetAttribute(string) works via reflection");

        // Instance method groups remain unambiguous.
        Func<string, IfcValue> fnName = pts.GetAttribute;
        Func<ulong[], IfcValue> fnPath = pts.GetAttribute;
        Func<string, IReadOnlyList<IfcValue>> fnList = pts.GetAttributes;
        check(fnName("CoordList").ChildCount == 2 &&
            fnPath([0, 1, 0]).Real == 40.0 &&
            fnList("CoordList").Count == 2,
            "#266: instance method groups resolve unambiguously");

        // Single-index integral types (byte/sbyte/short/ushort/int/uint/ulong) and ulong/literal nested paths
        // resolve unambiguously via IfcEntityRefExtensions.
        byte b = 0;
        sbyte sb = 0;
        short s = 0;
        ushort us = 0;
        int i = 1;
        uint ui = 1;
        ulong ul = 1;
        ulong[] arr = [1, 2];

        check(pts.GetAttribute("CoordList", b).ChildCount == 3 &&
            pts.GetAttribute("CoordList", sb).ChildCount == 3 &&
            pts.GetAttribute("CoordList", s).ChildCount == 3 &&
            pts.GetAttribute("CoordList", us).ChildCount == 3 &&
            pts.GetAttribute("CoordList", i).ChildCount == 3 &&
            pts.GetAttribute("CoordList", ui).ChildCount == 3 &&
            pts.GetAttribute("CoordList", ul).ChildCount == 3 &&
            pts.GetAttribute("CoordList", arr).Real == 60.0 &&
            pts.GetAttribute("CoordList", 0, 2).Real == 30.0 &&
            pts.GetAttribute("CoordList", ul, 0).Real == 40.0 &&
            pts.GetAttribute("CoordList", 0, ul).Real == 20.0 &&
            pts.GetAttributes("CoordList", b).Count == 3 &&
            pts.GetAttributes("CoordList", us).Count == 3 &&
            pts.GetAttributes("CoordList", ui).Count == 3 &&
            pts.GetAttributes("CoordList", ul).Count == 3,
            "#266: single-index integral types and ulong/literal nested paths resolve unambiguously");
    }
}
