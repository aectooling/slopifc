using SlopIfc;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

// End-to-end smoke paths through the managed binding. Core behaviour is tested in Zig.
var checks = 0;
void Check(bool condition, string message) { if (!condition) throw new Exception(message); checks++; }
void Throws<T>(Action action) where T : Exception
{
    try { action(); } catch (T) { checks++; return; }
    throw new Exception($"Expected {typeof(T).Name}");
}
var path = Path.Combine(AppContext.BaseDirectory, "fixture.ifc");
if (args is ["--bench-rays"])
{
    SlopIfc.Tests.RayChecks.Benchmark(path);
    return;
}

// Managed structs must match include/slopifc_native.h on 64-bit targets.
Check(Marshal.SizeOf<NativeText>() == 32 && Marshal.SizeOf<NativeEntity>() == 64 && Marshal.SizeOf<NativeValue>() == 96 &&
    Marshal.OffsetOf<NativeValue>(nameof(NativeValue.Text)).ToInt32() == 48, "parser layouts");
Check(Marshal.SizeOf<NativeTypeCount>() == 48 && Marshal.OffsetOf<NativeTypeCount>(nameof(NativeTypeCount.Name)).ToInt32() == 32, "type count layout");
Check(Marshal.SizeOf<RenderDescriptor>() == 512 && Marshal.OffsetOf<RenderDescriptor>(nameof(RenderDescriptor.VertexChunks)).ToInt32() == 424, "geometry layout");
Check(Marshal.SizeOf<NativeGeometryOptions>() == 64 && Marshal.SizeOf<NativeBatchLimits>() == 48 && Marshal.SizeOf<NativeBatchMemory>() == 80, "batch layouts");
Check(Marshal.SizeOf<NativeCurveQuality>() == 32 && Marshal.OffsetOf<NativeCurveQuality>(nameof(NativeCurveQuality.ChordErrorMetres)).ToInt32() == 8, "quality layout");
Check(Marshal.SizeOf<EditOptions>() == 48 && Marshal.SizeOf<EditState>() == 88 && Marshal.SizeOf<EditChange>() == 48, "edit option/state layouts");
Check(Marshal.SizeOf<EditPathOutcomeView>() == 144 && Marshal.SizeOf<EditPathIdentityView>() == 120, "path layouts");
Check(Marshal.SizeOf<EditResultView>() == 232 && Marshal.OffsetOf<EditResultView>(nameof(EditResultView.Bytes)).ToInt32() == 208, "edit result layout");
Check(Marshal.SizeOf<EditReadRow>() == 56 && Marshal.SizeOf<EditCursor>() == 48 && Marshal.SizeOf<EditReadView>() == 104, "edit read layouts");
Check(Marshal.SizeOf<EditErrorView>() == 304 && Marshal.OffsetOf<EditErrorView>(nameof(EditErrorView.TableRow)).ToInt32() == 296, "edit error layout");
Check(Marshal.SizeOf<EditProductColumns>() == 216 && Marshal.SizeOf<EditProductColumnsV2>() == 232 &&
    Marshal.OffsetOf<EditProductColumnsV2>(nameof(EditProductColumnsV2.Attributes)).ToInt32() == 216, "product column layouts");
Check(Marshal.SizeOf<EditBrepColumns>() == 544 && Marshal.OffsetOf<EditBrepColumns>(nameof(EditBrepColumns.ItemKinds)).ToInt32() == 32, "Brep column layout");
Check(Marshal.SizeOf<NativeClashOptions>() == 88 && Marshal.OffsetOf<NativeClashOptions>(nameof(NativeClashOptions.MaxFindings)).ToInt32() == 48 &&
    Marshal.OffsetOf<NativeClashOptions>(nameof(NativeClashOptions.SetA)).ToInt32() == 56, "clash option layout");
Check(Marshal.SizeOf<EditByogRequest>() == 320 && Marshal.OffsetOf<EditByogRequest>(nameof(EditByogRequest.Wire)).ToInt32() == 304, "BYOG request layout");
Check(Marshal.SizeOf<EditListOptions>() == 48 && Marshal.SizeOf<EditListView>() == 128 &&
    Marshal.OffsetOf<EditListView>(nameof(EditListView.Report)).ToInt32() == 112, "edit list layouts");

SlopIfc.Tests.RepresentationChecks.Run(Check);

// A non-intersecting opening leaves the host uncut even with diagnostics disabled.
using (var uncut = IfcModel.Open(Encoding.UTF8.GetBytes(File.ReadAllText(path).Replace("1.5,0.,0.5", "10.,0.,0.5"))))
{
    using var geometry = uncut.PrepareGeometry();
    var counts = new GeometryProductCounts(1, 1, 0) { OpeningFallbacks = 1 };
    Check(geometry.Report == null && geometry.Products == counts && geometry.CopySnapshot().Products == counts,
        "opening fallbacks in prepared geometry");
    using var batches = uncut.PrepareGeometryBatches();
    Check(batches.Single().Products == counts && batches.GetProductCounts() == counts, "opening fallbacks in batches");
}

using (var model = IfcModel.Open(path))
{
    Check(model.Schema == "IFC4" && model.Count == 19, "schema and count");
    var walls = model.QueryType("IfcWall");
    Check(walls.Count == 1 && walls[0].ExpressId == 20 && walls[0].GetAttribute(2).Text == "Wall", "wall attributes");
    Check(model.ProjectMetadata([20, 50]).GetTypeName(1) == "IFCOPENINGELEMENT", "metadata projection");
    using var geometry = model.PrepareGeometry();
    using var shaded = model.PrepareGeometry(new() { SubtractOpenings = false, CreaseNormals = true });
    Check(shaded.CopySnapshot().GeometryVertexCounts.Single() == 24, "box with sharp corners");
    var snapshot = geometry.CopySnapshot();
    Check(snapshot.EntityExpressIds.SequenceEqual(new ulong[] { 20 }) && snapshot.IndexChunks.Sum(chunk => chunk.Length) > 0, "geometry");
}

// A full revolution of a 200 mm square section around an axis 5 m away.
// Four sides contribute 24 indices per chord, independent of the length unit.
{
    int? expected = null;
    foreach (var (prefix, scale) in new[] { (".MILLI.", 1000), (".CENTI.", 100), ("$", 1) })
    {
        var ring = FormattableString.Invariant($"""
            ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
            #1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
            #2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{scale * 1e-5:F9},#4,$);
            #3=IFCUNITASSIGNMENT((#5));#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,{prefix},.METRE.);
            #6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);#8=IFCDIRECTION((0.,1.,0.));
            #9=IFCCARTESIANPOINT((0.,0.));#10=IFCAXIS2PLACEMENT2D(#9,$);
            #11=IFCRECTANGLEPROFILEDEF(.AREA.,$,#10,{scale * 0.2:F1},{scale * 0.2:F1});
            #12=IFCCARTESIANPOINT(({scale * 5:F1},0.,0.));#16=IFCAXIS1PLACEMENT(#12,#8);
            #17=IFCREVOLVEDAREASOLID(#11,$,#16,6.283185307179586);#13=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#17));
            #14=IFCPRODUCTDEFINITIONSHAPE($,$,(#13));#15=IFCMEMBER('0000000000000000000002',$,'m',$,$,#7,#14,$,$);
            ENDSEC;END-ISO-10303-21;
            """);
        using var model = IfcModel.Open(Encoding.UTF8.GetBytes(ring));
        using var geometry = model.PrepareGeometry();
        int chords = geometry.CopySnapshot().IndexChunks.Sum(chunk => chunk.Length) / 24;
        expected ??= chords;
        Check(chords == expected && chords > 0 && 5.1 * (1 - Math.Cos(Math.PI / chords)) <= 0.0005,
            $"adaptive revolution sampling for {prefix}: {chords} chords");
    }
}

// Threads change neither the arrays, the batches nor the reports, and missing products are counted.
{
    var text = File.ReadAllText(path);
    var rows = new StringBuilder(text[..text.LastIndexOf("ENDSEC;", StringComparison.Ordinal)]);
    for (var i = 1; i <= 200; i++) rows.Append($"#{1000 + i}=IFCWALL('{i:D22}',$,'Copy',$,$,#5,#13,$,$);\n");
    rows.Append("#900=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));\n#901=IFCTRIANGULATEDFACESET(#900,$,.T.,((1,2,3)),$);\n" +
        "#902=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#901));\n#903=IFCPRODUCTDEFINITIONSHAPE($,$,(#902));\n" +
        "#904=IFCWALL('open',$,'Not closed',$,$,#5,#903,$,$);\nENDSEC;\nEND-ISO-10303-21;\n");
    using var model = IfcModel.Open(Encoding.UTF8.GetBytes(rows.ToString()));
    static bool Same(GeometrySnapshot a, GeometrySnapshot b) => a.Products == b.Products &&
        a.VertexChunks.Length == b.VertexChunks.Length && a.IndexChunks.Length == b.IndexChunks.Length &&
        a.VertexChunks.Zip(b.VertexChunks).All(pair => MemoryMarshal.AsBytes(pair.First.AsSpan()).SequenceEqual(MemoryMarshal.AsBytes(pair.Second.AsSpan()))) &&
        a.IndexChunks.Zip(b.IndexChunks).All(pair => pair.First.SequenceEqual(pair.Second)) &&
        a.EntityExpressIds.SequenceEqual(b.EntityExpressIds) && a.InstanceMatrices.SequenceEqual(b.InstanceMatrices) &&
        a.InstanceGeometryIndices.SequenceEqual(b.InstanceGeometryIndices) && a.InstanceEntityIndices.SequenceEqual(b.InstanceEntityIndices);
    var ids = Enumerable.Range(1001, 150).Select(id => (ulong)id).Append(904ul).ToArray();
    foreach (var options in new GeometryOptions[] { new(), new() { ExpressIds = ids }, new() { Diagnostics = GeometryDiagnosticMode.BestEffort, DiagnosticCapacity = 4 } })
    {
        var limits = new GeometryBatchOptions { TargetBytes = 16 * 1024 };
        using var serial = model.PrepareGeometry(options with { Workers = 1 });
        var expected = serial.CopySnapshot();
        var walls = options.ExpressIds is null ? 201ul : 150ul;
        Check(serial.Products == new GeometryProductCounts(walls + 1, walls, 1), $"product counts {serial.Products}");
        using var pulls = model.PrepareGeometryBatches(options with { Workers = 1 }, limits);
        var batches = pulls.ToArray();
        Check(batches.Length > 2 && pulls.GetProductCounts() == serial.Products, "batch product counts");
        foreach (var workers in new[] { 0u, 2u, 8u })
        {
            using var parallel = model.PrepareGeometry(options with { Workers = workers });
            Check(Same(parallel.CopySnapshot(), expected), $"{workers} workers change a snapshot");
            Check(parallel.Report?.Counts.GetRawText() == serial.Report?.Counts.GetRawText(), $"{workers} workers change a report");
            using var again = model.PrepareGeometryBatches(options with { Workers = workers }, limits);
            var copies = again.ToArray();
            Check(copies.Length == batches.Length && copies.Zip(batches).All(pair => Same(pair.First, pair.Second)), $"{workers} workers change batches");
        }
    }
    Throws<IfcException>(() => model.PrepareGeometry(new() { Workers = 33 }).Dispose());
    try { model.PrepareGeometry(new() { Diagnostics = GeometryDiagnosticMode.Strict }).Dispose(); throw new Exception("strict accepted a missing product"); }
    catch (IfcGeometryException error) { Check(error.NativeStatus == 9 && error.Report is not null, error.Message); }
}

// A damaged value fails its own read. Best effort draws the products that do not need it, strict and plain calls fail.
{
    var text = File.ReadAllText(path);
    var end = text.LastIndexOf("ENDSEC;", StringComparison.Ordinal);
    using var model = IfcModel.Open(Encoding.UTF8.GetBytes(text[..end] + "#900=IFCCARTESIANPOINT((nan,0.,0.));\n" +
        "#901=IFCAXIS2PLACEMENT3D(#900,$,$);\n#902=IFCLOCALPLACEMENT($,#901);\n#904=IFCWALL('damaged',$,'Placed nowhere',$,$,#902,#13,$,$);\n" + text[end..]));
    Check(model.Find(904)!.Value.GetAttribute(2).Text == "Placed nowhere", "read beside a damaged value");
    Throws<IfcException>(() => model.Find(900)!.Value.GetAttribute(0, 0));
    using (var geometry = model.PrepareGeometry(new() { Diagnostics = GeometryDiagnosticMode.BestEffort, DiagnosticCapacity = 4 }))
    {
        Check(geometry.CopySnapshot().EntityExpressIds.SequenceEqual(new ulong[] { 20 }) && geometry.Products.LeftOut == 1, "best effort beside a damaged value");
        Check(geometry.Report!.Records.Single() is { ProductId: "904", SubId: "900", Reason: "invalid_geometry" }, "the damaged record in the report");
    }
    foreach (var mode in new[] { GeometryDiagnosticMode.Strict, GeometryDiagnosticMode.Off })
        try { model.PrepareGeometry(new() { Diagnostics = mode }).Dispose(); throw new Exception($"{mode} accepted a damaged value"); }
        catch (IfcException error) { Check(error.NativeStatus == 3 && error.Message.Contains("#900: "), error.Message); }
}

// Without schema tables, subtype queries report the schema and exact types stay readable.
foreach (var schema in new[] { "IFC4X3", "IFC4X3_ADD1", "IFC4X3_RC2", "IFC4X2" })
{
    var bytes = Encoding.UTF8.GetBytes(File.ReadAllText(path).Replace("FILE_SCHEMA(('IFC4'))", $"FILE_SCHEMA(('{schema}'))"));
    using var model = IfcModel.Open(bytes);
    foreach (var action in new Action[]
    {
        () => model.QueryType("IfcProduct"),
        () => model.QueryType("IfcWall"),
        () => model.PrepareGeometry(new() { EntityTypes = ["IfcWall"] }),
    })
        try { action(); throw new Exception($"{schema} subtype query succeeded"); }
        catch (IfcException error) { Check(error.NativeStatus == 3 && error.Message.Contains($"unsupported IFC schema \"{schema}\""), error.Message); }
    var wall = model.QueryType("IfcWall", false).Single();
    Check(model.Schema == schema && wall.ExpressId == 20 && wall.GetAttribute(2).Text == "Wall", "exact type on an unsupported schema");
    Check(wall.IsA("IfcWall") && !wall.IsA("IfcProduct") && model.QueryType("IfcProduct", false).Count == 0, "exact names on an unsupported schema");
    Throws<IfcException>(() => IfcEditModel.Open(bytes).Dispose());
}

var emptyGuidBytes = Encoding.UTF8.GetBytes(File.ReadAllText(path).Replace("'GW'", "''").Replace("'GO'", "$"));
void CheckEmptyGuid(IIfcReader reader)
{
    var metadata = reader.ProjectMetadata([20, 50]);
    Check(metadata.GetGlobalId(0) == "" && metadata.GetGlobalId(1) is null, "empty and omitted metadata GlobalId");
    Check(reader.Find(20)!.Value.GlobalId == "" && reader.Find(50)!.Value.GlobalId is null, "empty and omitted entity GlobalId");
}
using (var model = IfcModel.Open(emptyGuidBytes)) CheckEmptyGuid(model);
using (var edit = IfcEditModel.Open(emptyGuidBytes)) CheckEmptyGuid(edit);

using (var live = IfcEditModel.Open(path))
{
    live.SetAttribute(20, "Name", IfcEditValue.Text("Streamed wall"));
    using var closed = new MemoryStream();
    closed.Dispose();
    Throws<IfcStreamSaveException>(() => live.WriteTo(closed, chunkSize: 17));
    Check(live.GetState().Dirty, "failed delivery leaves edits unsaved");
    using var small = new MemoryStream();
    using var pending = live.WriteTo(small, chunkSize: 17, markSaved: false);
    Check(pending.Receipt != null && live.GetState().Dirty, "deferred stream receipt");
    using var large = new MemoryStream();
    using var accepted = live.WriteToAsync(large, chunkSize: 1 << 20).GetAwaiter().GetResult();
    Check(accepted.ByteCount == pending.ByteCount && !live.GetState().Dirty &&
        small.ToArray().AsSpan().SequenceEqual(large.ToArray()), "chunk size and async delivery preserve the saved bytes");
}

var output = Path.Combine(Path.GetTempPath(), $"slopifc-smoke-{Environment.ProcessId}.ifc");
try
{
    using (var edit = IfcEditModel.Open(path))
    {
        edit.SetAttribute(20, "Name", IfcEditValue.Text("Renamed wall"));
        edit.AddPropertySet(new([20], "Smoke", [new("Status", IfcEditValue.Typed("IFCLABEL", IfcEditValue.Text("Checked")))]));
        edit.AddQuantitySet(new([20], "Qto_Smoke", [new("Area", IfcEditValue.Typed("IFCAREAMEASURE", IfcEditValue.Real(120)))]));
        Check(edit.FindPropertyByName(20, "Qto_Smoke", "Area") is { Inherited: false }, "named quantity lookup");
        edit.SetProperty(20, "Qto_Smoke", "Area", IfcEditValue.Real(125));
        Throws<IfcReferencedEntityException>(() => edit.Delete([20]));
        var saved = edit.Save(output);
        var written = File.ReadAllBytes(output);
        Check(saved.ByteCount == (ulong)written.Length && saved.Sha256.AsSpan().SequenceEqual(SHA256.HashData(written)), "a save reports what it wrote");
        Check(!edit.GetState().Dirty, "a save marks the model saved");
    }
    using var reopened = IfcModel.Open(output);
    Check(reopened.Find(20)!.Value.GetAttribute(2).Text == "Renamed wall", "saved attribute edit");
    Check(reopened.QueryType("IfcPropertySet").Any(set => set.GetAttribute(2).Text == "Smoke"), "saved property set");
    Check(reopened.QueryType("IfcQuantityArea").Any(q => q.GetAttribute("Name").Text == "Area" &&
        q.GetAttribute("AreaValue").Real == 125), "saved quantity edit");
}
finally { File.Delete(output); }

// Author and reopen an IFC4X3 space and element in the same upper storey.
using (var edit = IfcEditModel.Create(IfcEditSchema.Ifc4X3,
    new IfcBootstrapOptions("Rooms") { Spatial = new("Site", "Building", "Ground") }, out var ids))
{
    var upper = edit.AddStoreys(ids.Building, [new("Upper", 3.5)]).CreatedIds!.RowIds.Single();
    var solid = edit.AddSweptSolids(new()
    {
        ProfileKinds = [3], ProfileParameters = [0, 0, 0, 0], Placements = new([0, 0, 0]),
        SweepKinds = [0], Directions = [0, 0, 1], DepthsOrAngles = [2.8],
        RingPoints = [0, 0, 4, 0, 4, 3, 0, 3], RingOffsets = [0, 4], ProfileRingOffsets = [0, 1],
    }).CreatedIds!.RowIds.Single();
    var products = edit.AddProducts(new()
    {
        Kinds = [8, 0], Placements = new([0, 0, 0, 0, 0, 0]), Containers = [upper, upper],
        BodyContext = ids.BodyContext, Items = [solid, solid], ItemOffsets = [0, 1, 2], Names = ["Room", "Wall"],
    }).CreatedIds!.RowIds;
    edit.SetAttribute(products[0], "LongName", IfcEditValue.Text("Meeting room"));
    using var saved = edit.SaveBuffered();
    using var reopened = IfcModel.Open(saved.Bytes);
    Check(reopened.QueryType("IfcBuildingStorey").Count == 2 && reopened.Find(upper)!.Value.GetAttribute(9).Real == 3.5, "storeys");
    var space = reopened.QueryType("IfcSpace").Single();
    Check(space.ExpressId == products[0] && space.GetAttribute(2).Text == "Room" && space.GetAttribute(7).Text == "Meeting room", "space names");
    var aggregate = reopened.QueryType("IfcRelAggregates").Single(rel => rel.GetAttribute(4).ReferenceId == upper);
    Check(aggregate.GetAttribute(5).ChildCount == 1 && aggregate.GetAttribute(5, 0).ReferenceId == space.ExpressId, "space aggregation");
    var containment = reopened.QueryType("IfcRelContainedInSpatialStructure").Single();
    Check(containment.GetAttribute(5).ReferenceId == upper && containment.GetAttribute(4).ChildCount == 1 &&
        containment.GetAttribute(4, 0).ReferenceId == products[1], "wall containment");
}

// Hybrid attach (M5): a frozen base over an open eager reader's own bytes. It never reads the path
// again and outlives the reader; an applied overlay exports exactly what a path-opened base does.
var sourceBytes = File.ReadAllBytes(path);
var sourceDigest = System.Security.Cryptography.SHA256.HashData(sourceBytes);
var attachCopy = Path.Combine(Path.GetTempPath(), $"slopifc-attach-{Environment.ProcessId}.ifc");
var attachOut = Path.Combine(Path.GetTempPath(), $"slopifc-attach-out-{Environment.ProcessId}.ifc");
var rename = new IfcEditList([new IfcEdit
{
    Operation = IfcEditOperation.SetAttribute, Target = new IfcEditTarget(null, new IfcLocalTarget(sourceDigest, 20)),
    Attribute = "Name", Value = IfcEditValue.Text("Attached wall"),
}]);
try
{
    File.Copy(path, attachCopy, overwrite: true);
    IfcEditBase attached;
    using (var eager = IfcModel.Open(attachCopy))
    {
        attached = IfcEditBase.Attach(eager);
    }
    using (attached)
    {
        Check(attached.GetSourceDigest().AsSpan().SequenceEqual(sourceDigest) && attached.Schema == "IFC4", "attached base digest and schema");
        File.Delete(attachCopy); // Nothing reads the path after attach.
        using (var disposedReader = IfcModel.Open(path))
        {
            disposedReader.Dispose();
            Throws<ObjectDisposedException>(() => IfcEditBase.Attach(disposedReader));
        }
        using var pristine = attached.Apply(IfcEditList.Empty);
        using var edited = attached.Apply(rename);
        using var reference = IfcEditBase.Open(path);
        using var referenceEdited = reference.Apply(rename);
        Check(pristine.Report.Revision == 0 && pristine.Count == 19 && pristine.Find(20)!.Value.GetAttribute(2).Text == "Wall",
            "an empty Apply over an attached base reads the source");
        Check(edited.Report.Applied == 1 && edited.Find(20)!.Value.GetAttribute(2).Text == "Attached wall", "attached base applies edits after its reader is disposed");
        using (var stream = new MemoryStream())
        {
            pristine.WriteTo(stream);
            Check(stream.ToArray().AsSpan().SequenceEqual(sourceBytes), "an unedited attached base exports the source byte for byte");
        }
        using (var a = new MemoryStream())
        using (var b = new MemoryStream())
        {
            edited.WriteTo(a);
            referenceEdited.WriteTo(b);
            Check(a.ToArray().AsSpan().SequenceEqual(b.ToArray()), "attached and path-opened bases export identical edits");
        }
        var outcome = edited.Export(attachOut);
        Check(outcome.ByteCount == (ulong)new FileInfo(attachOut).Length, "attached edits export to a new path");
        using (var reopened = IfcModel.Open(attachOut))
            Check(reopened.Find(20)!.Value.GetAttribute(2).Text == "Attached wall", "exported attached edits reopen");
        using (var from = attached.View)
        using (var to = edited.View)
        using (var comparison = IfcComparison.Compare(from, to))
            Check(comparison.Status == IfcCompareStatus.Complete && comparison.FastPathRan &&
                comparison.Summary.GetProperty("endpoints").GetProperty("to").GetProperty("revision").GetString() == "1" &&
                comparison.Summary.GetProperty("endpoints").GetProperty("from").GetProperty("source_digest").GetString() == Convert.ToHexString(sourceDigest).ToLowerInvariant() &&
                comparison.Summary.GetProperty("counts").GetProperty("products").GetProperty("removed").GetInt64() == 0, "attached base compares against its edits on the same-base fast path");
        SlopIfc.Tests.CompareChecks.Run(Check);
    }
}
finally
{
    if (File.Exists(attachCopy)) File.Delete(attachCopy);
    if (File.Exists(attachOut)) File.Delete(attachOut);
}

// The property table holds exactly the semantic batch's properties, quantities and units, read by
// separate code: on the eager reader, a live edit model and an applied edited model, with and without
// type data.
long comparedProperties = 0;
void SameSemantics(IIfcReader reader, ulong[] ids, string label)
{
    ulong[] products = [.. reader.QueryType("IfcProduct").Select(entity => entity.ExpressId)];
    foreach (var includeType in new[] { true, false })
    {
        var table = reader.ReadProperties(products, includeType);
        var all = reader.ReadProperties(includeType);
        TableChecks.Same(table, all);
        comparedProperties += TableChecks.SameAsBatch(table, reader.QuerySemanticBatch(products, includeType));
    }
    Check(reader.QuerySemanticBatch(ids).ProductCount == ids.Distinct().Count(), label + ": every ID has a result");
}
ulong[] AllIds(IIfcReader reader) => [.. Enumerable.Range(0, (int)reader.Count).Select(i => reader.EntityAt((ulong)i).ExpressId), 999_999, ulong.MaxValue];
foreach (var name in new[] { "fixture.ifc", "rich.ifc", "demo.ifc", "semantic.ifc" })
{
    using var eager = IfcModel.Open(Path.Combine(AppContext.BaseDirectory, name));
    SameSemantics(eager, AllIds(eager), name);
    if (name == "fixture.ifc")
    {
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        Throws<OperationCanceledException>(() => eager.QuerySemanticBatch(AllIds(eager), true, cancelled.Token));
        Check(eager.QuerySemanticBatch([]).ProductCount == 0, "empty semantic batch");
    }
}
using (var live = IfcEditModel.Open(Path.Combine(AppContext.BaseDirectory, "demo.ifc")))
{
    live.AddPropertySet(new([20, 120], "Parity", [
        new("Real", IfcEditValue.Typed("IFCLENGTHMEASURE", IfcEditValue.Real(0.1 + 0.2))),
        new("Small", IfcEditValue.Typed("IFCREAL", IfcEditValue.Real(1.5e-7))),
        new("Large", IfcEditValue.Typed("IFCREAL", IfcEditValue.Real(1.2345678901234568e21))),
        new("Count", IfcEditValue.Typed("IFCINTEGER", IfcEditValue.Integer(long.MinValue))),
        new("Unknown", IfcEditValue.Typed("IFCLOGICAL", IfcEditValue.Logical(null))),
        new("Flag", IfcEditValue.Typed("IFCBOOLEAN", IfcEditValue.Boolean(true))),
        new("Text", IfcEditValue.Typed("IFCLABEL", IfcEditValue.Text("λ 'quoted' \\ \"x\""))),
        new("Empty", IfcEditValue.Omitted),
    ]));
    SameSemantics(live, AllIds(live), "edit model");
}
using (var editBase = IfcEditBase.Open(Path.Combine(AppContext.BaseDirectory, "demo.ifc")))
using (var applied = editBase.Apply(new IfcEditList()
    .SetProperty("1wallmissing0000000000", "Pset_WallCommon", "FireRating", IfcEditValue.Text("REI 90"))
    .SetProperty("1GW0000000000000000000", "Parity", "Depth", IfcEditValue.Typed("IFCLENGTHMEASURE", IfcEditValue.Real(2.5)))))
{
    Check(applied.Report.Applied == 2, "edited model parity edits apply");
    SameSemantics(applied, AllIds(applied), "edited model");
    using var cancelled = new CancellationTokenSource();
    cancelled.Cancel();
    Throws<OperationCanceledException>(() => applied.QuerySemanticBatch(AllIds(applied), true, cancelled.Token));
}
// Opening a file does not parse every value: a malformed one fails the read that needs it.
using (var malformed = IfcModel.Open("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCDIRECTION((0.,0x,0.));#2=IFCDIRECTION((0.,1.,0.));ENDSEC;END-ISO-10303-21;"u8.ToArray()))
{
    Check(malformed.Find(2)!.Value.GetAttribute(0, 1).Real == 1, "a malformed value does not affect other records");
    try { _ = malformed.Find(1)!.Value.GetAttribute(0, 1); Check(false, "a malformed value throws"); }
    catch (IfcException error) { Check(error.NativeStatus == 3 && error.Message.Contains("#1"), "a malformed value names its record"); }
}
// Malformed semantic binary payloads are rejected with IfcException (including cyclic references).
{
    Throws<IfcException>(() => _ = new IfcSemanticBatch([]));
    var badReserved = new byte[52];
    "SLSB"u8.CopyTo(badReserved);
    BitConverter.TryWriteBytes(badReserved.AsSpan(4, 4), 1u);
    BitConverter.TryWriteBytes(badReserved.AsSpan(44, 4), 1u);
    Throws<IfcException>(() => _ = new IfcSemanticBatch(badReserved));
    var overflowCount = new byte[52];
    "SLSB"u8.CopyTo(overflowCount);
    BitConverter.TryWriteBytes(overflowCount.AsSpan(4, 4), 1u);
    BitConverter.TryWriteBytes(overflowCount.AsSpan(8, 4), 0x8000_0000u);
    Throws<IfcException>(() => _ = new IfcSemanticBatch(overflowCount));
    // Craft a self-referential Typed value (index 0 -> first=0, count=1) and verify Count throws IfcException.
    // Layout: Header(48) + Product(32) + Assignment(32) + Node(32) + Value(16) + Attr(8) + Offsets(4) = 172.
    var cyclic = new byte[48 + 32 + 32 + 32 + 16 + 8 + 4];
    "SLSB"u8.CopyTo(cyclic);
    BitConverter.TryWriteBytes(cyclic.AsSpan(4, 4), 1u);
    BitConverter.TryWriteBytes(cyclic.AsSpan(8, 4), 1u);  // 1 product
    BitConverter.TryWriteBytes(cyclic.AsSpan(12, 4), 1u); // 1 assignment
    BitConverter.TryWriteBytes(cyclic.AsSpan(20, 4), 1u); // 1 node
    BitConverter.TryWriteBytes(cyclic.AsSpan(24, 4), 1u); // 1 value
    BitConverter.TryWriteBytes(cyclic.AsSpan(28, 4), 1u); // 1 attr
    // Product 0 at 48: assignment_first=0, assignment_count=1 (offset +20)
    BitConverter.TryWriteBytes(cyclic.AsSpan(48 + 20, 4), 1u);
    // Assignment 0 at 80: definition=0 (all zeros)
    // Node 0 at 112: attribute_first=0, attribute_count=1 (offset +16)
    BitConverter.TryWriteBytes(cyclic.AsSpan(112 + 16, 4), 1u);
    // Value 0 at 144: payload=(first=0 | count=1<<32), kind=Typed(9)
    BitConverter.TryWriteBytes(cyclic.AsSpan(144, 8), 1UL << 32);
    cyclic[144 + 12] = (byte)IfcSemanticValueKind.Typed;
    // Attr 0 at 160: name=0, value=0 (all zeros)
    var batch = new IfcSemanticBatch(cyclic);
    var v0 = batch.Product(0).Assignment(0).Definition.AttributeValue(0)!.Value;
    Throws<IfcException>(() => _ = v0.Count);
}
Check(comparedProperties > 60, $"table parity covered {comparedProperties} properties");
// The rows are read in place, so their layout is the native one.
{
    static int At<T>(string field) => (int)System.Runtime.InteropServices.Marshal.OffsetOf<T>(field);
    Check(System.Runtime.CompilerServices.Unsafe.SizeOf<IfcTableValue>() == 24 && At<IfcTableValue>("Text") == 8 && At<IfcTableValue>("Measure") == 16 && At<IfcTableValue>("Kind") == 20, "value layout");
    Check(System.Runtime.CompilerServices.Unsafe.SizeOf<IfcTableProduct>() == 16 && At<IfcTableProduct>("FirstAssignment") == 8 && At<IfcTableProduct>("AssignmentCount") == 12, "product layout");
    Check(System.Runtime.CompilerServices.Unsafe.SizeOf<IfcTableAssignment>() == 24 && At<IfcTableAssignment>("TypeId") == 8 && At<IfcTableAssignment>("Product") == 16 && At<IfcTableAssignment>("Set") == 20, "assignment layout");
    Check(System.Runtime.CompilerServices.Unsafe.SizeOf<IfcTableSet>() == 32 && At<IfcTableSet>("Name") == 8 && At<IfcTableSet>("Type") == 16 && At<IfcTableSet>("Kind") == 20 && At<IfcTableSet>("FirstMember") == 24, "set layout");
    Check(System.Runtime.CompilerServices.Unsafe.SizeOf<IfcTableProperty>() == 48 && At<IfcTableProperty>("Kind") == 20 && At<IfcTableProperty>("FirstValue") == 24 && At<IfcTableProperty>("FirstMember") == 32 && At<IfcTableProperty>("Unit") == 40 && At<IfcTableProperty>("DefinedUnit") == 44, "property layout");
    Check(System.Runtime.CompilerServices.Unsafe.SizeOf<IfcTableUnit>() == 40 && At<IfcTableUnit>("UnitType") == 8 && At<IfcTableUnit>("Prefix") == 16 && At<IfcTableUnit>("Name") == 24 && At<IfcTableUnit>("Type") == 32, "unit layout");
}
// Tables outlive the model, name their errors and equal the tables of the saved file.
{
    IfcPropertyTable table;
    IfcColumnTable cells;
    using (var eager = IfcModel.Open(Path.Combine(AppContext.BaseDirectory, "semantic.ifc")))
    {
        table = eager.ReadProperties([ulong.MaxValue]);
        cells = eager.ReadColumns([ulong.MaxValue, 20], ["type", "NominalValue", 0]);
        Throws<IfcException>(() => eager.ReadProperties([999]));
        try { eager.ReadColumns([20], ["Name", "Nmae"]); Check(false, "misspelt column"); }
        catch (IfcException error) { Check(error.Message.Contains("\"Nmae\""), "a misspelt column is named: " + error.Message); }
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        Throws<OperationCanceledException>(() => eager.ReadProperties(cancellationToken: cancelled.Token));
        Throws<OperationCanceledException>(() => eager.ReadColumns([20], ["Name"], cancelled.Token));
        Check(eager.ReadColumns([], ["Name"]).Column(0).Length == 0, "empty columns");
    }
    var name = table.FindName("Name");
    Check(name is not null && table.FindName("Nmae") is null, "names");
    var found = table.Properties.ToArray().Single(property => property.Name == name);
    var value = table.Values(found)[0];
    Check(table.GetString(value.Text) == "It's λ" && table.GetSymbol(value.Measure) == "IFCLABEL", "table text after the model closed");
    Check(table.GetString(table.Units[0].Prefix) == "MILLI" && table.Skipped == 0, "table units");
    Check(cells.GetString(cells.Column(0)[0].Text) == "IFCWALL" && cells.Column(1)[0].Kind == IfcTableValueKind.Missing &&
        cells.GetString(cells.Column(1)[1].Text) == "It's λ" && cells.GetString(cells.Column(2)[0].Text) == "wall", "columns");
    Throws<ArgumentOutOfRangeException>(() => cells.Column(3));
}
using (var live = IfcEditModel.Open(Path.Combine(AppContext.BaseDirectory, "demo.ifc")))
{
    live.AddPropertySet(new([20, 120], "Saved", [new("Real", IfcEditValue.Typed("IFCLENGTHMEASURE", IfcEditValue.Real(0.25)))]));
    using var saved = IfcModel.Open(live.SaveBuffered().Bytes);
    ulong[] ids = [.. saved.QueryType("IfcRoot").Select(entity => entity.ExpressId)];
    IfcColumn[] columns = ["type", "GlobalId", "Name", "OwnerHistory", "HasProperties"];
    var edited = live.ReadProperties();
    var reopened = saved.ReadProperties();
    TableChecks.Same(reopened, edited);
    Check(edited.FindName("Saved") is not null, "edited table has the new set");
    var editedCells = live.ReadColumns(ids, columns);
    var savedCells = saved.ReadColumns(ids, columns);
    TableChecks.SameValues(savedCells, editedCells);
    Throws<IfcEditException>(() => live.ReadProperties([999_999]));
    try { live.ReadColumns([20], ["Nmae"]); Check(false, "misspelt column in an edited model"); }
    catch (IfcEditException error) { Check(error.Message.Contains("\"Nmae\""), "a misspelt column is named: " + error.Message); }
}
// An occurrence wins over its type, property by property, also with a property that has no value.
using (var model = IfcModel.Open("""
    ISO-10303-21;
    HEADER;
    FILE_SCHEMA(('IFC4'));
    ENDSEC;
    DATA;
    #1=IFCWALL('wall',$,$,$,$,$,$,$,$);
    #2=IFCWALLTYPE('type',$,$,$,$,(#10,#13),$,$,$,.STANDARD.);
    #10=IFCPROPERTYSET('a',$,'Pset_WallCommon',$,(#20,#21,#22));
    #11=IFCPROPERTYSET('b',$,'Pset_WallCommon',$,(#23,#24));
    #12=IFCELEMENTQUANTITY('c',$,'Größe',$,$,(#25));
    #13=IFCDOORLININGPROPERTIES('d',$,'Lining',$,50.,$,$,$,$,$,$,$,$,$,$,$,$);
    #14=IFCDOORLININGPROPERTIES('e',$,'Lining',$,$,20.,$,$,$,$,$,$,$,$,$,$,$);
    #20=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('EI30'),$);
    #21=IFCPROPERTYSINGLEVALUE('IsExternal',$,IFCBOOLEAN(.T.),$);
    #22=IFCPROPERTYSINGLEVALUE('Status',$,IFCLABEL('type'),$);
    #23=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('EI90'),$);
    #24=IFCPROPERTYSINGLEVALUE('Status',$,$,$);
    #25=IFCQUANTITYLENGTH('Höhe',$,$,2.5,$);
    #30=IFCRELDEFINESBYPROPERTIES('p',$,$,$,(#1),#11);
    #31=IFCRELDEFINESBYPROPERTIES('q',$,$,$,(#1),#12);
    #32=IFCRELDEFINESBYPROPERTIES('r',$,$,$,(#1),#14);
    #33=IFCRELDEFINESBYTYPE('t',$,$,$,(#1),#2);
    ENDSEC;
    END-ISO-10303-21;
    """u8))
{
    var table = model.ReadProperties();
    IfcTableValue? Value(string set, string name) => table.Find(table.Products[0], set, name) is { } found ? table.Values(found)[0] : null;
    Check(table.GetString(Value("Pset_WallCommon", "FireRating")!.Value.Text) == "EI90", "the occurrence's value wins");
    Check(table.GetString(Value("Pset_WallCommon", "IsExternal")!.Value.Text) == "T", "the type's value is inherited");
    Check(Value("Pset_WallCommon", "Status")!.Value.Kind == IfcTableValueKind.Omitted, "a property without a value hides the type's");
    Check(Value("Größe", "Höhe")!.Value.Real == 2.5, "a quantity by a name outside ASCII");
    Check(Value("Lining", "LiningDepth")!.Value.Real == 50 && Value("Lining", "LiningThickness")!.Value.Real == 20, "attributes of predefined sets");
    Check(Value("Pset_WallCommon", "Nope") is null && Value("Nope", "FireRating") is null, "nothing to find");
}
// Tables own no native memory: a collection during or before their last use changes nothing. The
// tables are large, so that memory freed too early would be unmapped or reused.
{
    const int walls = 50_000;
    var text = new StringBuilder("ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n");
    for (var id = 1; id <= walls; id++) text.Append($"#{id}=IFCWALL('{id}',$,'Wall number {id}',$,$,$,$,$,$);\n");
    using var model = IfcModel.Open(Encoding.UTF8.GetBytes(text.Append("ENDSEC;\nEND-ISO-10303-21;\n").ToString()));
    ulong[] ids = [.. Enumerable.Range(1, walls).Select(id => (ulong)id)];
    static void Collect() { GC.Collect(); GC.WaitForPendingFinalizers(); }
    for (var round = 0; round < 3; round++)
    {
        ulong sum = 0, rows = 0;
        foreach (ref readonly var product in model.ReadProperties().Products)
        {
            if (rows++ == 10) Collect();
            sum += product.ExpressId;
        }
        Check(sum == (ulong)walls * (walls + 1) / 2, "products of a table that nothing else refers to");
        var names = model.ReadColumns(ids, ["Name"]).Column(0);
        Collect();
        Check(names[walls - 1].Text.Length == (uint)$"Wall number {walls}".Length, "cells of a table that nothing else refers to");
    }
}
// One model read by many threads, and edit models that read entities as the eager reader does.
foreach (var name in new[] { "fixture.ifc", "rich.ifc", "demo.ifc", "semantic.ifc" })
{
    var file = Path.Combine(AppContext.BaseDirectory, name);
    ReaderChecks.Overlap(file, rounds: 10);
    ReaderChecks.SameEntities(file);
    ReaderChecks.Queries(file);
    checks += 3;
}
ReaderChecks.References(Path.Combine(AppContext.BaseDirectory, "demo.ifc"));
ReaderChecks.Reports(path);
ReaderChecks.NothingWaits(path);
ReaderChecks.DisposeDuringReads(path);
ReaderChecks.DisposeDuringFirstQuery();
checks += 4;
LoaderChecks.PlugInFolder(path);
checks++;

SlopIfc.Tests.FederationChecks.Run(Check);

// Workstream 3: live geometry on created and edited models, IDS, clash detection and BIM authoring.
static long Triangles(GeometrySnapshot s, ulong id)
{
    long total = 0;
    for (var i = 0; i < s.InstanceEntityIndices.Length; i++)
        if (s.EntityExpressIds[s.InstanceEntityIndices[i]] == id) total += s.GeometryIndexCounts[s.InstanceGeometryIndices[i]] / 3;
    return total;
}
double[] tetraPositions = [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1];
uint[] tetraTriangles = [0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3];
double[] cubePositions = [0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0, 1, 1, 0, 1, 1, 1, 1, 0, 1, 1];
uint[] cubeTriangles = [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4, 3, 7, 6, 3, 6, 2, 0, 4, 7, 0, 7, 3, 1, 2, 6, 1, 6, 5];
using (var live = IfcEditModel.Create(IfcEditSchema.Ifc4,
    new IfcBootstrapOptions("Live") { Spatial = new("Site", "Building", "Ground") }, out var liveIds))
{
    var swept = live.AddSweptSolids(new()
    {
        ProfileKinds = [3], ProfileParameters = [0, 0, 0, 0], Placements = new([0, 0, 0]),
        SweepKinds = [0], Directions = [0, 0, 1], DepthsOrAngles = [1],
        RingPoints = [0, 0, 1, 0, 1, 1, 0, 1], RingOffsets = [0, 4], ProfileRingOffsets = [0, 1],
    }).CreatedIds!.RowIds.Single();
    var mesh = live.AddTriangleMeshes(tetraPositions.AsSpan(), tetraTriangles, [0UL, 4], [0UL, 4], [1]).CreatedIds!.RowIds.Single();
    // A faceted tetrahedron: four planes, six lines, outward loops.
    var brep = live.AddAnalyticBreps(new IfcAnalyticBrepColumns
    {
        ItemKinds = [0], SurfaceOffsets = [0, 4], CurveOffsets = [0, 6], VertexOffsets = [0, 4], EdgeOffsets = [0, 6], ShellOffsets = [0, 1],
        SurfaceKinds = [0, 0, 0, 0], SurfaceRealOffsets = [0, 9, 18, 27, 36],
        SurfaceReals = [0, 0, 0, 0, 0, -1, 1, 0, 0, 0, 0, 0, 0, -1, 0, 1, 0, 0, 0, 0, 0, -1, 0, 0, 0, 1, 0, 1, 0, 0, 1, 1, 1, 1, -1, 0],
        CurveKinds = [0, 0, 0, 0, 0, 0], CurveRealOffsets = [0, 6, 12, 18, 24, 30, 36],
        CurveReals = [0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, -1, 1, 0, 1, 0, 0, -1, 0, 1, 0, 1, 0, 0, -1, 1],
        VertexPositions = tetraPositions, EdgeVertices = [0, 1, 0, 2, 0, 3, 1, 2, 1, 3, 2, 3], EdgeCurves = [0, 1, 2, 3, 4, 5],
        EdgeSameSense = [1, 1, 1, 1, 1, 1], ShellClosed = [1], ShellFaceOffsets = [0, 4], FaceSurfaces = [0, 1, 2, 3],
        FaceSameSense = [1, 1, 1, 1], FaceLoopOffsets = [0, 1, 2, 3, 4], LoopOrientations = [1, 1, 1, 1], LoopOuter = [1, 1, 1, 1],
        LoopEdgeOffsets = [0, 3, 6, 9, 12], UseEdges = [1, 3, 0, 0, 4, 2, 2, 5, 1, 3, 5, 4], UseOrientations = [1, 0, 0, 1, 1, 0, 1, 0, 0, 1, 1, 0],
    }).CreatedIds!.RowIds.Single();
    var authored = live.AddProducts(new()
    {
        Kinds = [0, 0, 0], Placements = new([0, 0, 0, 3, 0, 0, 6, 0, 0]), Containers = [liveIds.Storey, liveIds.Storey, liveIds.Storey],
        BodyContext = liveIds.BodyContext, Items = [swept, mesh, brep], ItemOffsets = [0, 1, 2, 3], Names = ["Swept", "Mesh", "Brep"],
    }).CreatedIds!.RowIds;
    using (var geometry = live.PrepareGeometry())
    {
        var snapshot = geometry.CopySnapshot();
        Check(Triangles(snapshot, authored[0]) == 12 && Triangles(snapshot, authored[1]) == 4 && Triangles(snapshot, authored[2]) == 4,
            $"live projection renders swept, mesh and Brep bodies ({Triangles(snapshot, authored[0])}, {Triangles(snapshot, authored[1])}, {Triangles(snapshot, authored[2])})");
        Check(snapshot.RenderedRevision == live.GetRevision() && !snapshot.IsStale, "live geometry is stamped with the committed revision");
    }
    Check(live.QueryAnalytic([authored[0]]).ValueKind != System.Text.Json.JsonValueKind.Undefined, "live analytic query");
    var rendered = live.GeometryRevision;
    live.SetAttribute(authored[0], "Name", IfcEditValue.Text("Renamed"));
    Check(live.GeometryRevision != rendered, "the geometry revision follows commits");
    // Clash: two overlapping unit boxes and one far away.
    var boxes = live.AddProducts(new()
    {
        Kinds = [0, 0, 0], Placements = new([20, 0, 0, 20.5, 0, 0, 25, 0, 0]), Containers = [liveIds.Storey, liveIds.Storey, liveIds.Storey],
        BodyContext = liveIds.BodyContext, Items = [swept, swept, swept], ItemOffsets = [0, 1, 2, 3], Names = ["A", "B", "C"],
    }).CreatedIds!.RowIds;
    ulong a = boxes[0], b = boxes[1], c = boxes[2];
    var hard = live.DetectClashes([a, b, c]);
    var clash = hard.Clashes.SingleOrDefault();
    Check(clash is { Kind: IfcClashKind.Hard } && new[] { clash.ElementA.ExpressId, clash.ElementB.ExpressId }.Order().SequenceEqual(new[] { a, b }.Order()) &&
        Math.Abs(clash.Distance - 0.5) < 1e-3 && clash.Point[0] >= 20.5 - 1e-6 && clash.Point[0] <= 21 + 1e-6 &&
        Math.Abs(clash.BoundsMin[0] - 20.5) < 1e-3 && Math.Abs(clash.BoundsMax[0] - 21) < 1e-3 && clash.ElementA.GlobalId.Length == 22,
        $"overlapping boxes clash with coordinates: {hard.RawJson}");
    Check(live.DetectClashes([c]).Clashes.Count == 0, "a separated element has no clash");
    Check(live.DetectClashes([a], [b]).Clashes.Count == 1 && live.DetectClashes([a], [c]).Clashes.Count == 0, "set A x set B filtering");
    Check(live.DetectClashes([a, b], [b, c]).Clashes.Count == 1, "overlapping clash selections");
    Check(live.DetectClashes([a], [b], new() { Geometry = new() { ExpressIds = [a] } }).Clashes.Count == 0,
        "explicit geometry selection overrides automatic clash union");
    var near = live.DetectClashes([b], [c], new IfcClashOptions { Clearance = 4 });
    Check(near.Clashes.Count == 1 && near.Clashes[0].Kind == IfcClashKind.Clearance && Math.Abs(near.Clashes[0].Distance - 3.5) < 1e-3,
        $"clearance clash: {near.RawJson}");
    using var cancelledClash = new CancellationTokenSource();
    cancelledClash.Cancel();
    Throws<OperationCanceledException>(() => live.DetectClashes(cancellationToken: cancelledClash.Token));
    Throws<OperationCanceledException>(() => IfcClashDetector.Detect([live, live], cancellationToken: cancelledClash.Token));
    using var savedLive = live.SaveBuffered();
    using var reopenedLive = IfcModel.Open(savedLive.Bytes);
    var committed = IfcClashDetector.Detect([live, reopenedLive],
        new() { Geometry = new() { ExpressIds = [a, b] } }, betweenModelsOnly: true);
    Check(committed.Clashes.Any(hit => hit.ElementA.ExpressId == a && hit.ElementB.ExpressId == b),
        "federation reads the live model's committed geometry");
    Check(IfcClashDetector.Detect(reopenedLive, [a, b, c]).Clashes.Count == 1, "clash detection through IIfcReader");
}

// An edited model that deletes the opening renders the healed wall.
using (var editBase = IfcEditBase.Open(path))
using (var healed = editBase.Apply(new IfcEditList().DeleteElement(new IfcEditTarget(null, new IfcLocalTarget(sourceDigest, 50)))))
using (var original = IfcModel.Open(path))
{
    Check(healed.Report.GeometryChanged && healed.Find(50) is null, "deleting the opening changes geometry");
    using var before = original.PrepareGeometry();
    using var after = healed.PrepareGeometry();
    var cut = Triangles(before.CopySnapshot(), 20);
    var whole = Triangles(after.CopySnapshot(), 20);
    Check(cut > whole && whole == 12, $"the edited wall mesh heals ({cut} -> {whole} triangles)");
    Check(healed.GeometryRevision != editBase.Apply(IfcEditList.Empty).GeometryRevision, "edited geometry has its own revision");
    Check(healed.DetectClashes().Clashes.Count == 0, "edited model clash detection");
    Check(IfcClashDetector.Detect([original, healed], betweenModelsOnly: true).Clashes.Any(hit =>
        hit.ElementA.ExpressId == 20 && hit.ElementB.ExpressId == 20), "federation reads edited geometry");
}

// IDS 1.0 through the managed compiler and the native evaluator.
var idsModelPath = Path.Combine(AppContext.BaseDirectory, "ids-IFC4.ifc");
var idsXml = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "walls.ids"));
using (var idsModel = IfcEditModel.Open(idsModelPath))
{
    var passed = idsModel.EvaluateIds(idsXml);
    Check(passed.Passed && passed.Specifications.Count == 1 && passed.Specifications[0].Passed &&
        passed.Specifications[0].PassedCount == 1 && passed.Failures.Count == 0, $"IDS passes: {passed.RawJson}");
    var alternate = idsXml.Replace("IFC2X3 IFC4 IFC4X3_ADD2", "IFC2X3")
        .Replace("<xs:pattern", "<xs:pattern value=\"Door.*\"/><xs:pattern");
    Check(idsModel.EvaluateIds(alternate).Specifications.Single().Passed, "IDS version metadata and pattern alternatives");
    var integerXml = idsXml.Replace("IFCLENGTHMEASURE", "IFCINTEGER").Replace("<property ", "<property cardinality=\"prohibited\" ");
    Throws<ArgumentException>(() => IfcIdsProgram.Compile(integerXml.Replace("3.2", "42.0")));
    IfcIdsProgram.Compile(integerXml.Replace("3.2", "+42"));
    var failed = idsModel.EvaluateIds(idsXml.Replace("3.2", "3200").Replace("Concrete", "Timber"), new IfcIdsOptions { MaxFailures = 1 });
    var spec = failed.Specifications[0];
    Check(!failed.Passed && failed.TotalFailures == 2 && failed.Truncated && failed.Failures.Single().ExpressId == 1 &&
        !spec.Passed && spec.FailedCount == 1 && spec.FailedEntityIds.SequenceEqual([1UL]) && spec.FailureReasons.Count == 1,
        $"IDS failures: {failed.RawJson}");
    var limited = idsModel.EvaluateIds(IfcIdsProgram.Compile(idsXml), new IfcIdsOptions { WorkBudget = 1 });
    Check(limited.Verdict == "indeterminate" && limited.Stop == "work_budget", $"IDS work budget: {limited.RawJson}");
}
using (var idsBase = IfcEditBase.Open(idsModelPath))
using (var idsEdited = idsBase.Apply(IfcEditList.Empty))
    Check(idsBase.EvaluateIds(idsXml).Passed && idsEdited.EvaluateIds(idsXml).Passed, "IDS on a base and an edited model");

using (var bim = IfcEditModel.Create(IfcEditSchema.Ifc4,
    new IfcBootstrapOptions("BIM") { Spatial = new("Site", "Building", "Ground") }, out var ids))
{
    var wall = bim.CreateStraightWall(ids.Storey, (0, 0), (5, 0), 0.3, 4, "A").Id("wall_id");
    var door = bim.PlaceHostedDoor(wall, 1, 0.9, 2.1, "D");
    Check(door.Id("wall_id") == wall && door.Id("door_id") == door.Id("window_id") &&
        bim.Find(door.Id("door_id"))?.TypeName == "IFCDOOR", "hosted door result");
    var roof = bim.CreateGableRoof(ids.Storey, (0, 2), (5, 2), 5, 2.5, 0.2, 0.6, "R");
    Check(roof.Id("roof_id") == roof.Id("wall_id") &&
        roof.Id("slab1_id") != roof.Id("slab2_id") && bim.Find(roof.Id("slab1_id"))?.TypeName == "IFCSLAB" &&
        bim.Find(roof.Id("slab2_id"))?.TypeName == "IFCSLAB", "gable roof result");
    Check(bim.ClipWallToRoof(wall, roof.Id("roof_id")).Id() == wall, "clip wall to roof");
    var omissions = bim.Validate().GetProperty("omissions").EnumerateArray().Select(o => o.GetProperty("rule").GetString()).ToArray();
    Check(omissions.Contains("where") && !omissions.Contains("inverse"), "live validation discloses unchecked rules");
    Check(!bim.Validate(workBudget: 1).TryGetProperty("budget_version", out _), "explicit budget retains v1 accounting");
}

CheckMixedTransactions();
void CheckMixedTransactions()
{
    // Plain values, named creation and mixed transaction builders share a single revision.
    using (var live = IfcEditModel.Create(IfcEditSchema.Ifc4,
        new IfcBootstrapOptions("Mixed") { Spatial = new("Site", "Building", "Ground") }, out var seed))
    {
        var before = live.GetRevision();
        ulong direction, material, wall;
        using (var tx = live.BeginTransaction())
        {
            direction = tx.CreateTyped("IfcDirection", [new[] { 0.0, 0.0, 1.0 }]);
            material = tx.CreateTyped("IfcMaterial", ["Oak", null, null]);
            tx.CreateNamed("IfcSIUnit", new Dictionary<string, IfcEditValue?>
            {
                ["Name"] = IfcEditValue.Enumeration("METRE"),
                ["UnitType"] = IfcEditValue.Enumeration("LENGTHUNIT"),
            });
            var swept = tx.AddSweptSolids(new()
            {
                ProfileKinds = [IfcProfileKind.Rectangle], ProfileParameters = [1, 2, 0, 0],
                SweepKinds = [IfcSweepKind.Extrusion], Placements = new([0, 0, 0]),
                Directions = [0, 0, 1], DepthsOrAngles = [3],
            });
            var products = tx.AddProducts(new()
            {
                GlobalIds = ["3_JAbC0123456789abcde$"],
                Kinds = [IfcProductKind.Wall], BodyContext = seed.BodyContext, Containers = [seed.Storey],
                Placements = new([0, 0, 0]), Items = [swept.RowIds.Single()], ItemOffsets = [0, 1],
            });
            wall = products.RowIds.Single();
            tx.Publish();
            Check(live.Find(wall)!.Value.GlobalId == "3_JAbC0123456789abcde$" &&
                products.PlacementIds.Single() == live.Find(wall)!.Value.GetAttribute("ObjectPlacement").ReferenceId, "stable product IDs");
        }
        Check(live.GetRevision() == before + 1 && live.Find(material)!.Value.GetAttribute("Name").Text == "Oak" &&
              live.Find(direction)!.Value.GetAttribute("DirectionRatios").ChildCount == 3 &&
              live.Find(wall)!.Value.GetAttribute("objectplacement").ReferenceId > 0, "mixed staged builders");
        Throws<ArgumentException>(() => live.Find(wall)!.Value.GetAttribute("WrongName"));
        live.Undo();
        Check(live.Find(wall) == null && live.Find(material) == null, "mixed builder undo");
    }
}

CheckProductColumns();
void CheckProductColumns()
{
    // Extended product columns preserve IFC types, optional attributes and representation maps.
    using (var live = IfcEditModel.Create(IfcEditSchema.Ifc4,
        new IfcBootstrapOptions("Columns") { Spatial = new("Site", "Building", "Ground"),
            GlobalIds = ["0000000000000000000001", "0000000000000000000002", "0000000000000000000003", "0000000000000000000004"] }, out var seed))
    {
        Check(live.Find(seed.Project)!.Value.GlobalId == "0000000000000000000001" &&
            live.Find(seed.Storey)!.Value.GlobalId == "0000000000000000000004", "bootstrap GlobalIds");
        var solid = live.AddSweptSolids(new()
        {
            ProfileKinds = [IfcProfileKind.Rectangle], ProfileParameters = [1, 2, 0, 0],
            SweepKinds = [IfcSweepKind.Extrusion], Placements = new([0, 0, 0]),
            Directions = [0, 0, 1], DepthsOrAngles = [3],
        }).CreatedIds!.RowIds.Single();
        var map = live.AddMappedItems(new()
        {
            BodyContext = seed.BodyContext, Items = [solid], Transforms = new([0, 0, 0]),
        }).CreatedIds!;
        var instance = live.AddMappedItems(new()
        {
            BodyContext = seed.BodyContext, RepresentationMap = map.MapId, Transforms = new([0, 0, 0]),
        }).CreatedIds!;
        Check(instance.MapId == map.MapId, "reused representation map");
        var before = live.GetRevision();
        using (var tx = live.BeginTransaction())
        {
            var staged = tx.CreateTyped("IfcMaterial", ["Steel", null, null]);
            Throws<ArgumentException>(() => tx.AddProducts(new() { TypeNames = ["IfcPile"], Tags = ["A", "B"] }));
            Check(live.GetRevision() == before && live.Find(staged) == null, "invalid columns roll back staged edits");
        }
        var products = live.AddProducts(new()
        {
            TypeNames = ["IfcPile", "IfcDoor"], Tags = ["M1", "D1"], ObjectTypes = ["Bearing pile", null],
            PredefinedTypes = ["BORED", "DOOR"], OverallHeights = [null, 2.1], OverallWidths = [null, 0.9],
            BodyContext = seed.BodyContext, Containers = [seed.Storey, seed.Storey],
            Placements = new([0, 0, 0, 2, 0, 0]), Items = [map.RowIds.Single(), instance.RowIds.Single()],
            ItemOffsets = [0, 1, 2],
        }).CreatedIds!;
        var pile = live.Find(products.RowIds[0])!.Value;
        var door = live.Find(products.RowIds[1])!.Value;
        Check(pile.TypeName == "IFCPILE" && pile.GetAttribute("Tag").Text == "M1" &&
            pile.GetAttribute("ObjectType").Text == "Bearing pile" && pile.GetAttribute("PredefinedType").Text == "BORED",
            "generic product class and attributes");
        Check(door.TypeName == "IFCDOOR" && door.GetAttribute("OverallHeight").Real == 2.1 &&
            door.GetAttribute("OverallWidth").Real == 0.9, "bulk door dimensions");
    }
}

// BIM authoring: wall, hosted window and slab on a new IFC4 model, then live geometry, clash and BYOG.
using (var bim = IfcEditModel.Create(IfcEditSchema.Ifc4,
    new IfcBootstrapOptions("BIM") { Spatial = new("Site", "Building", "Ground") }, out var bimIds))
{
    var created = bim.CreateStraightWall(bimIds.Storey, (0, 0), (5, 0), 0.2, 3, "Wall", bodyRgba: [1, 0, 0, 1]);
    var wall = created.Id("wall_id");
    Check(created.Mutation!.Revision == bim.GetRevision() && created.Mutation.Change.GeometryChanged, "BIM command is one revision");
    var hosted = bim.PlaceHostedWindow(wall, 1, 0.9, 1.2, 1.2, "W1", frameRgba: [0, 0, 1, 1], glassRgba: [0.3, 0.6, 1, 0.5]);
    var window = hosted.Id("window_id");
    var slab = bim.CreateSlab(bimIds.Storey, [(0, 0), (5, 0), (5, 4), (0, 4)], 0.2, "Floor", baseZ: -0.2,
        bodyRgba: [0, 1, 0, 1], predefinedType: IfcSlabType.Landing).Id();
    Check(bim.Find(slab)!.Value.GetAttribute("PredefinedType").Text == "LANDING", "slab type");
    Throws<ArgumentException>(() => bim.CreateStraightWall(bimIds.Storey, (0, 0), (5, 0), 0.2, 3, "Bad", bodyRgba: [0, 2, 0, 1]));
    var recognized = bim.RecognizeWall(wall);
    Check(Math.Abs(recognized.GetProperty("length").GetDouble() - 5) < 1e-9 &&
        recognized.GetProperty("opening_ids").EnumerateArray().Single().GetUInt64() == hosted.Id("opening_id"), $"recognized wall: {recognized}");
    using (var geometry = bim.PrepareGeometry())
    {
        var snapshot = geometry.CopySnapshot();
        Check(Triangles(snapshot, wall) > 12 && Triangles(snapshot, window) > 0 && Triangles(snapshot, slab) == 12 &&
            snapshot.VertexChunks.All(chunk => chunk.All(float.IsFinite)) && snapshot.GeometryIndexCounts.All(n => n % 3 == 0),
            $"authored BIM renders valid meshes ({Triangles(snapshot, wall)}, {Triangles(snapshot, window)}, {Triangles(snapshot, slab)})");
    }
    var placed = bim.PlaceGeometry(new IfcGeometryAsset(tetraPositions, tetraTriangles) { Rgba = [1, 0, 0, 1] }, bimIds.Storey, "Proxy",
        new IfcPlacementFrame([8, 0, 0]));
    var proxy = placed.CreatedIds!.RowIds[0];
    // Fixed random bytes mint the same GlobalIds in two copies of one model; drawn bytes do not.
    {
        var fixedBytes = Enumerable.Range(0, 32).Select(i => (byte)(i * 7 + 3)).ToArray();
        string?[] Place(byte[]? bytes)
        {
            using var saved = bim.SaveBuffered();
            using var copy = IfcEditModel.Open(saved.Bytes);
            var ids = copy.PlaceGeometry(new IfcGeometryAsset(tetraPositions, tetraTriangles), bimIds.Storey, "Seeded", null, "IfcFurniture", bytes).CreatedIds!.RowIds;
            return [copy.Find(ids[0])?.GlobalId, copy.Find(ids[0])?.TypeName];
        }
        var first = Place(fixedBytes);
        var second = Place(fixedBytes);
        var drawn = Place(null);
        Check(first[0] is { Length: 22 } && first[0] == second[0] && drawn[0] != first[0] && string.Equals(first[1], "IfcFurniture", StringComparison.OrdinalIgnoreCase),
            $"BYOG placement with fixed random bytes mints deterministic GlobalIds ({first[0]}, {second[0]}, {drawn[0]}, {first[1]})");
    }
    using (var geometry = bim.PrepareGeometry())
        Check(Triangles(geometry.CopySnapshot(), proxy) == 4, "BYOG placement renders");
    bim.ReplaceProductGeometry(proxy, new IfcGeometryAsset(cubePositions, cubeTriangles));
    using (var geometry = bim.PrepareGeometry())
        Check(Triangles(geometry.CopySnapshot(), proxy) == 12, "BYOG replacement renders");
    try
    {
        bim.DetectClashes(options: new() { WorkBudget = 1 });
        throw new Exception("Work budget should have failed.");
    }
    catch (IfcException failure)
    {
        Check(failure.Message.Contains("WorkBudget") && failure.Message.Contains("work_budget=1"), "clash budget diagnostic");
    }
    var report = bim.DetectClashes(options: new() { Geometry = new() { Workers = 1 } });
    Check(report.Clashes.All(x => x.Kind == IfcClashKind.Hard), $"authored model clash report: {report.RawJson}");
}

// #253: product names containing apostrophes or backslashes are preserved by DetectClashes.
foreach (var specialName in new[] { "Ladder", "Ship's ladder", "'Ain Ghazal", @"A\B" })
{
    using var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
        new IfcBootstrapOptions("Names") { Spatial = new("S", "B", "G") }, out var ids, "2026-01-01T00:00:00Z");
    m.CreateStraightWall(ids.Storey, (0, 0), (4, 0), 0.2, 3, specialName);
    m.CreateStraightWall(ids.Storey, (0, 0.1), (4, 0.1), 0.2, 3, specialName);
    using var saved = m.SaveBuffered();
    using var reopened = IfcModel.Open(saved.Bytes);
    var res = IfcClashDetector.Detect(reopened);
    Check(res.Clashes.Count == 1 && res.Clashes[0].ElementA.Name == specialName && res.Clashes[0].ElementB.Name == specialName,
        $"clash preserves product name '{specialName}': got '{res.Clashes.FirstOrDefault()?.ElementA.Name}'");
}

// #118: PROVISIONFORVOID instance and type are ignored under default non-physical exclusion.
{
    const string voidIfc = """
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
        FILE_NAME('p.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('IFC4'));
        ENDSEC;
        DATA;
        #1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        #2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        #3=IFCUNITASSIGNMENT((#5));
        #4=IFCAXIS2PLACEMENT3D(#6,$,$);
        #5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        #6=IFCCARTESIANPOINT((0.,0.,0.));
        #7=IFCDIRECTION((0.,0.,1.));
        #8=IFCLOCALPLACEMENT($,#4);
        #9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
        #10=IFCEXTRUDEDAREASOLID(#9,#4,#7,1.);
        #11=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#10));
        #12=IFCPRODUCTDEFINITIONSHAPE($,$,(#11));
        #20=IFCPIPESEGMENT('0000000000000000000020',$,'Pipe',$,$,#8,#12,$,$);
        #21=IFCBUILDINGELEMENTPROXY('0000000000000000000021',$,'Void',$,$,#8,#12,$,.PROVISIONFORVOID.);
        #22=IFCBUILDINGELEMENTPROXYTYPE('0000000000000000000022',$,'VoidType',$,$,$,$,$,$,.PROVISIONFORVOID.);
        #23=IFCBUILDINGELEMENTPROXY('0000000000000000000023',$,'TypedVoid',$,$,#8,#12,$,$);
        #24=IFCRELDEFINESBYTYPE('0000000000000000000024',$,$,$,(#23),#22);
        ENDSEC;
        END-ISO-10303-21;
        """;
    using var m = IfcModel.Open(Encoding.UTF8.GetBytes(voidIfc));
    Check(IfcClashDetector.Detect(m).Clashes.Count == 0, "PROVISIONFORVOID excluded by default");
    Check(IfcClashDetector.Detect(m, options: new() { IgnoreNonPhysical = false }).Clashes.Count == 3, "PROVISIONFORVOID included when IgnoreNonPhysical=false");
}

// #254: EntityAt and Count read O(1) counters without walking live entries for HistoryBytes,
// matching GetState() before and after Save and scaling independently of entity count.
{
    var tempPath = Path.Combine(Path.GetTempPath(), $"slopifc-254-{Guid.NewGuid():N}.ifc");
    try
    {
        using var m = IfcEditModel.Create(IfcEditSchema.Ifc4, new IfcBootstrapOptions("P"), out _, "2026-01-01T00:00:00Z");
        using (var tx = m.BeginTransaction())
        {
            for (var i = 0; i < 4000; i++) tx.CreateTyped("IfcCartesianPoint", new double[] { i, 0, 0 });
            tx.Publish();
        }
        var stateBefore = m.GetState();
        Check(m.Count == stateBefore.EntityCount && m.Count > 4000, $"Count matches GetState before Save ({m.Count})");
        Check(m.EntityAt(0).ExpressId != 0 && m.EntityAt(m.Count - 1).ExpressId != 0, "EntityAt reads first and last before Save");
        m.Save(tempPath);
        var stateAfter = m.GetState();
        Check(!stateAfter.Dirty && m.Count == stateAfter.EntityCount, "Count matches GetState after Save");
        // Verify 2000 Count + EntityAt calls stay fast (would take >150ms+ if O(N) walking 4000 live/saved entries).
        _ = m.EntityAt(0);
        var sw = System.Diagnostics.Stopwatch.StartNew();
        ulong sum = 0;
        for (var i = 0; i < 2000; i++)
        {
            sum += m.Count;
            sum += m.EntityAt((ulong)(i % (int)m.Count)).ExpressId;
        }
        sw.Stop();
        Check(sum > 0 && sw.ElapsedMilliseconds < 500, $"O(1) Count/EntityAt after Save took {sw.ElapsedMilliseconds} ms");
    }
    finally
    {
        if (File.Exists(tempPath)) File.Delete(tempPath);
    }
}

// #237: ReplaceProductGeometry uses indexed holder lookup on both written (bulk) and opened models.
{
    static IfcGeometryAsset Tetra(double h) => new([0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, h], [0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3]);
    foreach (var reopenedMode in new[] { false, true })
    {
        var count = 200;
        var model = IfcEditModel.Create(IfcEditSchema.Ifc4, new IfcBootstrapOptions("P") { Spatial = new("S", "B", "G") }, out var ids);
        ulong[] things;
        using (var tx = model.BeginTransaction())
        {
            var offsets = Enumerable.Range(0, count + 1).Select(i => (ulong)i).ToArray();
            var meshes = tx.AddTriangleMeshes(
                Enumerable.Range(0, count).SelectMany(_ => Tetra(1).Positions).ToArray(),
                Enumerable.Range(0, count).SelectMany(_ => Tetra(1).Triangles).ToArray(),
                [.. offsets.Select(i => 4 * i)], [.. offsets.Select(i => 4 * i)],
                Enumerable.Repeat((byte)1, count).ToArray()).RowIds;
            things = [.. tx.AddProducts(new()
            {
                Kinds = Enumerable.Repeat((byte)IfcProductKind.Column, count).ToArray(),
                Placements = new(new double[3 * count]),
                Containers = Enumerable.Repeat(ids.Storey, count).ToArray(),
                BodyContext = ids.BodyContext,
                Items = [.. meshes],
                ItemOffsets = offsets,
            }).RowIds];
            tx.Publish();
        }
        if (reopenedMode)
        {
            using var saved = model.SaveBuffered();
            model.Dispose();
            model = IfcEditModel.Open(saved.Bytes);
        }
        try
        {
            model.ReplaceProductGeometry(things[0], Tetra(2));
            var infoBefore = model.GetReferenceIndexInfo();
            Check(infoBefore.Present, $"ReplaceProductGeometry prepares reference index (reopened={reopenedMode})");
            for (var i = 1; i <= 15; i++) model.ReplaceProductGeometry(things[i], Tetra(2 + i * 0.1));
            var infoAfter = model.GetReferenceIndexInfo();
            Check(infoAfter.FallbackScans == infoBefore.FallbackScans,
                $"ReplaceProductGeometry uses zero fallback scans (reopened={reopenedMode}, before={infoBefore.FallbackScans}, after={infoAfter.FallbackScans})");
        }
        finally
        {
            model.Dispose();
        }
    }
}

// #185: >32,767-char path returns a typed exception instead of crashing the process.
Throws<IfcEditException>(() => IfcEditModel.Open(new string('x', 56_000)).Dispose());
Throws<IfcException>(() => IfcModel.Open(new string('x', 56_000)).Dispose());

// #189 & #191: recognize_slab/_roof/_space/_wall_details return named JSON objects; unjoin/unclip accept wall_id.
using (var m = IfcEditModel.Create(IfcEditSchema.Ifc4,
    new IfcBootstrapOptions("Wave3") { Spatial = new("S", "B", "G") }, out var ids))
{
    var wallId = m.CreateStraightWall(ids.Storey, (0, 0), (5, 0), 0.25, 3, "W").Id("wall_id");
    var slabId = m.CreateSlab(ids.Storey, [(0, 0), (5, 0), (5, 4)], 0.25, "S").Id();
    var roofId = m.CreateRoof(ids.Storey, [(0, 0), (5, 0), (5, 4)], 2.5, 0.25, "R", pitchRadians: 0.3).Id();
    var spaceId = m.CreateSpace(ids.Storey, [(0, 0), (5, 0), (5, 4)], 2.5, "Room", longName: "Hall").Id();

    var recSlab = m.ExecuteBimCommand(JsonSerializer.Serialize(new { query = "recognize_slab", input = slabId })).Output;
    Check(recSlab.ValueKind == JsonValueKind.Object && recSlab.GetProperty("slab_id").GetUInt64() == slabId
        && Math.Abs(recSlab.GetProperty("thickness").GetDouble() - 0.25) < 1e-9, $"recognized slab: {recSlab}");
    var recRoof = m.ExecuteBimCommand(JsonSerializer.Serialize(new { query = "recognize_roof", input = roofId })).Output;
    Check(recRoof.ValueKind == JsonValueKind.Object && recRoof.GetProperty("roof_id").GetUInt64() == roofId
        && Math.Abs(recRoof.GetProperty("pitch_radians").GetDouble() - 0.3) < 1e-9, $"recognized roof: {recRoof}");
    var recSpace = m.ExecuteBimCommand(JsonSerializer.Serialize(new { query = "recognize_space", input = spaceId })).Output;
    Check(recSpace.ValueKind == JsonValueKind.Object && recSpace.GetProperty("space_id").GetUInt64() == spaceId
        && recSpace.GetProperty("long_name").GetString() == "Hall", $"recognized space: {recSpace}");
    var recDetails = m.ExecuteBimCommand(JsonSerializer.Serialize(new { query = "recognize_wall_details", input = wallId })).Output;
    Check(recDetails.ValueKind == JsonValueKind.Object && recDetails.GetProperty("wall_id").GetUInt64() == wallId
        && recDetails.GetProperty("clip_count").GetUInt32() == 0, $"recognized wall details: {recDetails}");

    m.ExecuteBimCommand(JsonSerializer.Serialize(new { command = "unjoin_wall", input = new { wall_id = wallId } }));
    m.ExecuteBimCommand(JsonSerializer.Serialize(new { command = "unclip_wall", input = new { wall_id = wallId } }));
}

SlopIfc.Tests.BootstrapUnitChecks.Run(Check);
SlopIfc.Tests.Wave7BindingChecks.Run(Check);
SlopIfc.Tests.GeneralEditChecks.Run(Check);
SlopIfc.Tests.Wave8AttributeChecks.Run(Check);
SlopIfc.Tests.ReplaceBodiesChecks.Run(Check);
SlopIfc.Tests.EnumeratedPropertyChecks.Run(Check);
SlopIfc.Tests.SchemaInspectionChecks.Run(Check);
SlopIfc.Tests.EditGlobalIdChecks.Run(Check);
SlopIfc.Tests.ProductShapeChecks.Run(Check);
SlopIfc.Tests.BimAuthoringChecks.Run(Check);
SlopIfc.Tests.RayChecks.Run(path, Check);

// #339: GeometryDiagnosticRecord exposes optional ChordErrorMetres with JSON round-trip and omitted-when-null behavior.
{
    var jsonOpts = new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower };
    var plain = new GeometryDiagnosticRecord("1", "2", "3", "4", "opening_fallback", "opening_no_intersection", "model", 1);
    Check(plain.ChordErrorMetres is null, "8-arg GeometryDiagnosticRecord keeps ChordErrorMetres null");
    var plainJson = JsonSerializer.Serialize(plain, jsonOpts);
    Check(!plainJson.Contains("chord_error_metres"), $"plain diagnostic record omits chord_error_metres: {plainJson}");
    var plainRoundTrip = JsonSerializer.Deserialize<GeometryDiagnosticRecord>(plainJson, jsonOpts)!;
    Check(plainRoundTrip == plain && plainRoundTrip.ChordErrorMetres is null, "plain diagnostic record round-trips");

    var coarseJson = """{"product_id":"22","item_id":"13","source_id":"13","sub_id":"13","reason":"resource_limit","detail":"resource_limit","origin":"engine","occurrences":1,"chord_error_metres":0.0125}""";
    var coarse = JsonSerializer.Deserialize<GeometryDiagnosticRecord>(coarseJson, jsonOpts)!;
    Check(coarse.ChordErrorMetres is double c && Math.Abs(c - 0.0125) < 1e-9, "coarsened record deserializes chord_error_metres");
    var reserialized = JsonSerializer.Serialize(coarse, jsonOpts);
    Check(reserialized.Contains("\"chord_error_metres\":0.0125"), $"coarsened record re-serializes chord_error_metres: {reserialized}");

    const string mixedIfc =
        "ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n" +
        "#1=IFCPROJECT('00000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" +
        "#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);\n" +
        "#8=IFCCARTESIANPOINT((4.,0.,0.));#9=IFCAXIS2PLACEMENT3D(#8,$,$);\n" +
        "#10=IFCSPHERE(#4,0.02);#11=IFCSPHERE(#9,4.);#13=IFCBOOLEANRESULT(.DIFFERENCE.,#10,#11);\n" +
        "#20=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#13));#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));#22=IFCBUILDINGELEMENTPROXY('00000000000000000002',$,'Mixed',$,$,#7,#21,$,$);\n" +
        "ENDSEC;END-ISO-10303-21;";
    using var mixedModel = IfcModel.Open(Encoding.UTF8.GetBytes(mixedIfc));
    using var mixedGeom = mixedModel.PrepareGeometry(new GeometryOptions
    {
        Diagnostics = GeometryDiagnosticMode.BestEffort,
        DiagnosticCapacity = 4,
        CurveQuality = new CurveQualityOptions { ChordErrorMetres = 0.0005, MaxAngleRadians = 0.35, MaxSegments = 64 },
    });
    Check(mixedGeom.Report is not null && mixedGeom.Report.Records.Count == 1, "coarsened native report has one record");
    var rec = mixedGeom.Report!.Records[0];
    Check(rec.Reason == "resource_limit" && rec.Detail == "resource_limit" && rec.ChordErrorMetres is > 0.0005,
        $"native coarsened record exposes ChordErrorMetres ({rec.ChordErrorMetres})");
    Check(mixedGeom.CopySnapshot().IndexChunks.Sum(chunk => chunk.Length) > 0, "mixed-size spheres produce triangles");
}

OpenDiagnosticChecks.Run(Check);
Throws<IfcException>(() => IfcModel.Open(Encoding.UTF8.GetBytes("not IFC")).Dispose());
Console.WriteLine($"SlopIfc managed smoke tests passed: {checks} checks.");
