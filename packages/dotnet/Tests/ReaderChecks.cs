using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace SlopIfc;

/// <summary>Reads of one model from many threads, disposal while they run, and the edit models' entity
/// reads against the eager reader's.</summary>
internal static class ReaderChecks
{
    private static void Assert(bool condition, string message) { if (!condition) throw new Exception("reader: " + message); }

    // One read of every kind. Each returns text that must not depend on what else runs.
    private static readonly (string Name, Func<IfcModel, string> Read)[] Kinds =
    [
        ("type counts", model => string.Join(',', model.GetTypeCounts().Select(type => $"{type.Type} {type.Count} {type.TypeId}"))),
        ("entities", model => string.Join('\n', Ids(model).Select(id => Entity(model.Find(id)!.Value)))),
        ("types", model => string.Join(',', new[] { "IfcProduct", "IfcRoot", "IfcRelationship" }.SelectMany(type => model.QueryType(type)).Select(entity => entity.ExpressId))),
        ("metadata", model => { var ids = Ids(model); var rows = model.ProjectMetadata(ids); return string.Join(',', ids.Select((_, i) => $"{rows.TypeIds[i]} {rows.GetTypeName(i)} {rows.GetGlobalId(i)}")); }),
        ("geometry", model => { using var geometry = model.PrepareGeometry(); return Digest(geometry.CopySnapshot()); }),
        ("batches", model => { using var batches = model.PrepareGeometryBatches(null, new() { TargetBytes = 4096 }); return string.Join(',', batches.Select(Digest)); }),
        ("geometry report", model => { using var geometry = model.PrepareGeometry(BestEffort); return Text(geometry.Report!); }),
        ("validation", model => model.Validate().GetRawText()),
        ("georeferencing", model => model.GetGeoreferencing().GetRawText()),
        ("analytic", model => model.QueryAnalytic(Products(model)).GetRawText()),
        ("semantics", model => Hash((byte[])typeof(IfcSemanticBatch).GetField("data", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(model.QuerySemanticBatch(Products(model)))!)),
        ("properties", model => { var table = model.ReadProperties(); return Hash(Bytes(table.AllValues), Bytes(table.Assignments), Bytes(table.Properties)); }),
        ("columns", model => Hash(Bytes(model.ReadColumns(Ids(model), ["type", "Name", 0]).AllValues))),
        // Not the peak memory, which depends on where the allocator could grow a block.
        ("clashes", model => System.Text.RegularExpressions.Regex.Replace(model.DetectClashes().RawJson, "\"peak_bytes\":\\d+", "")),
    ];

    private static readonly GeometryOptions BestEffort = new() { Diagnostics = GeometryDiagnosticMode.BestEffort, DiagnosticCapacity = 16 };
    private static ulong[] Ids(IIfcReader model) => [.. Enumerable.Range(0, (int)model.Count).Select(i => model.EntityAt((ulong)i).ExpressId)];
    private static ulong[] Products(IIfcReader model) => [.. model.QueryType("IfcProduct").Select(entity => entity.ExpressId)];
    private static byte[] Bytes<T>(ReadOnlySpan<T> rows) where T : struct => MemoryMarshal.AsBytes(rows).ToArray();
    private static string Hash(params byte[][] parts) => Convert.ToHexString(SHA256.HashData(parts.SelectMany(part => part).ToArray()));
    private static string Digest(GeometrySnapshot s) => Hash([
        .. s.VertexChunks.Select(chunk => Bytes<float>(chunk)), .. s.IndexChunks.Select(chunk => Bytes<uint>(chunk)),
        Bytes<ulong>(s.EntityExpressIds), Bytes<float>(s.InstanceMatrices), Bytes<uint>(s.InstanceEntityIndices)]);
    private static string Text(GeometryDiagnosticReport report) => $"{report.Version} {report.Mode} {report.ObservedCount} {report.StoredCount} " +
        report.Counts.GetRawText() + string.Concat(report.Records);
    private static string Text(IfcValue value) => $"{value.Kind} {value.ChildCount} {value.Integer} {BitConverter.DoubleToInt64Bits(value.Real)} " +
        $"{value.Text} {value.ReferenceId} {Convert.ToHexString(value.Binary)} {value.BitLength}";

    /// <summary>Identity, attribute names and every value of one entity, nested ones too.</summary>
    private static string Entity(IfcEntityRef entity)
    {
        var text = new StringBuilder($"#{entity.ExpressId}={entity.TypeName} {entity.GlobalId} {entity.AttributeCount}");
        void Values(ulong[] path)
        {
            var value = entity.GetAttribute(path);
            text.Append($" [{string.Join('.', path)}] {Text(value)}");
            for (var i = 0ul; i < value.ChildCount; i++) Values([.. path, i]);
        }
        for (var i = 0u; i < entity.AttributeCount; i++) { text.Append(' ').Append(entity.GetAttributeName(i)); Values([i]); }
        return text.ToString();
    }

    // A thread for each action, unlike Parallel.Invoke, so that all of them can meet at a barrier.
    private static void Together(IEnumerable<Action> actions) =>
        Task.WaitAll([.. actions.Select(action => Task.Factory.StartNew(action, TaskCreationOptions.LongRunning))]);

    /// <summary>Overlapping first reads of a fresh model equal the reads of a model that one thread uses.</summary>
    internal static void Overlap(string path, int rounds)
    {
        using var serial = IfcModel.Open(path);
        var expected = Kinds.Select(kind => kind.Read(serial)).ToArray();
        const int threads = 8;
        for (var round = 0; round < rounds; round++)
        {
            using var model = IfcModel.Open(path);
            using var start = new Barrier(threads);
            Together(Enumerable.Range(0, threads).Select(thread => (Action)(() =>
            {
                start.SignalAndWait();
                // Half of the threads start with the same kind, so that its first use overlaps itself.
                for (var i = 0; i < Kinds.Length; i++)
                {
                    var kind = (round + i + (thread % 2 == 0 ? 0 : thread)) % Kinds.Length;
                    Assert(Kinds[kind].Read(model) == expected[kind], $"overlapping {Kinds[kind].Name} differ in {Path.GetFileName(path)}");
                }
            })));
        }
    }

    /// <summary>A read that is held open in the middle blocks neither reads, disposal nor finalizers.</summary>
    internal static void NothingWaits(string path)
    {
        static bool Ends(Action action) => Task.Factory.StartNew(action, TaskCreationOptions.LongRunning).Wait(TimeSpan.FromSeconds(30));
        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.NoInlining)]
        static void Abandon(IfcModel model) => Assert(model.PrepareGeometryBatches().Next() is not null, "a batch");

        var model = IfcModel.Open(path);
        var count = model.Count;
        using var batches = model.PrepareGeometryBatches();
        var geometry = model.PrepareGeometry();
        using var inside = new ManualResetEventSlim();
        using var release = new ManualResetEventSlim();
        IReadOnlyList<IfcTypeSummary>? held = null;
        // The progress callback runs in the middle of a native read.
        var reading = Task.Factory.StartNew(() => held = model.GetTypeCounts(progress: (done, _) => { if (done == 0) { inside.Set(); release.Wait(); } }), TaskCreationOptions.LongRunning);
        try
        {
            inside.Wait();
            Assert(Ends(() => Assert(model.Count == count && model.Validate().GetProperty("verdict").GetString() is not null, "a read during another")), "a read waits for another");
            Abandon(model);
            Assert(Ends(() => { GC.Collect(); GC.WaitForPendingFinalizers(); }), "a finalizer waits for a read");
            Assert(Ends(model.Dispose), "disposal waits for a read");
            foreach (var read in new Action[] { () => _ = model.Count, () => model.QueryAnalytic([]), () => model.QuerySemanticBatch([]), () => model.PrepareGeometry() })
                try { read(); Assert(false, "a disposed model reads"); }
                catch (ObjectDisposedException) { }
        }
        finally { release.Set(); }
        reading.Wait();
        Assert(held!.Sum(type => (long)type.Count) == (long)count, "the running read completes after disposal");
        // Batches and prepared geometry outlive the model.
        Assert(batches.Next() is not null && geometry.CopySnapshot().VertexChunks.Length > 0, "geometry after disposal");
        geometry.Dispose();
        try { geometry.CopySnapshot(); Assert(false, "disposed geometry reads"); }
        catch (ObjectDisposedException) { }
    }

    /// <summary>Disposal at any moment of any read lets it finish with the right answer or refuses it.</summary>
    internal static void DisposeDuringReads(string path)
    {
        using var serial = IfcModel.Open(path);
        for (var kind = 0; kind < Kinds.Length; kind++)
        {
            var expected = Kinds[kind].Read(serial);
            for (var round = 0; round < 12; round++)
            {
                var model = IfcModel.Open(path);
                using var start = new Barrier(3);
                void Read()
                {
                    start.SignalAndWait();
                    try { for (var i = 0; i < 50; i++) Assert(Kinds[kind].Read(model) == expected, $"{Kinds[kind].Name} during disposal"); }
                    catch (ObjectDisposedException) { }
                }
                Together([Read, Read, () =>
                {
                    start.SignalAndWait();
                    Thread.SpinWait(round * round * 400);
                    model.Dispose();
                }]);
            }
        }
    }

    /// <summary>A first query that still builds its index finishes when the model is disposed.</summary>
    internal static void DisposeDuringFirstQuery()
    {
        // Enough relationships that Dispose runs while the query builds the index over them.
        var text = new StringBuilder("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCWALL('a',$,$,$,$,$,$,$,$);" +
            "#2=IFCWALL('b',$,$,$,$,$,$,$,$);#3=IFCPROPERTYSET('c',$,'P',$,(#4));#4=IFCPROPERTYSINGLEVALUE('N',$,IFCLABEL('v'),$);");
        for (var id = 5; id < 100_000; id++) text.Append($"#{id}=IFCRELDEFINESBYPROPERTIES('r',$,$,$,(#2),#3);");
        var model = IfcModel.Open(Encoding.ASCII.GetBytes(text.Append("ENDSEC;END-ISO-10303-21;").ToString()));
        var gate = typeof(IfcModel).GetField("contextGate", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(model)!;
        var query = Task.Run(() => model.QuerySemanticBatch([1]).ProductCount);
        while (!query.IsCompleted && Monitor.TryEnter(gate)) Monitor.Exit(gate);
        model.Dispose();
        Assert(query.GetAwaiter().GetResult() == 1, "a first query does not finish when the model is disposed");
    }

    /// <summary>References are equal by reader and Express ID, and their hash codes differ.</summary>
    internal static void References(string path)
    {
        using var model = IfcModel.Open(path);
        using var other = IfcModel.Open(path);
        using var edit = IfcEditModel.Open(path);
        using var frozen = IfcEditBase.Open(path);
        using var edited = frozen.Apply(IfcEditList.Empty);
        foreach (var reader in new IIfcReader[] { model, edit, edited })
        {
            var ids = Ids(reader);
            var set = ids.Select(id => reader.Find(id)!.Value).ToHashSet();
            Assert(set.Count == ids.Length && ids.All(id => set.Contains(reader.Find(id)!.Value)), "a set of references");
            Assert(set.Select(entity => entity.GetHashCode()).Distinct().Count() > ids.Length * 9 / 10, "hash codes");
            var first = reader.EntityAt(0);
            Assert(first == reader.Find(first.ExpressId) && first != reader.EntityAt(1) && first.Equals((object)first) && !first.Equals(null), "operators");
            Assert(ReferenceEquals(reader, other) || first != other.Find(first.ExpressId)!.Value, "references of two readers");
        }
        Assert(default(IfcEntityRef) == default && default(IfcEntityRef).GetHashCode() == default(IfcEntityRef).GetHashCode() && default != model.EntityAt(0), "default references");
    }

    /// <summary>Live and applied models read identities, types and values exactly as the eager reader does.</summary>
    internal static void SameEntities(string path)
    {
        using var eager = IfcModel.Open(path);
        using var live = IfcEditModel.Open(path);
        using var frozen = IfcEditBase.Open(path);
        using var applied = frozen.Apply(IfcEditList.Empty);
        SameEntities(eager, live);
        SameEntities(eager, applied);
        // The first commit moves values from the source to the edit store.
        live.SetAttribute(live.QueryType("IfcRoot")[0].ExpressId, "Name", IfcEditValue.Text("It's λ"));
        using var saved = live.SaveBuffered();
        using var reopened = IfcModel.Open(saved.Bytes);
        SameEntities(reopened, live);
    }

    private static void SameEntities(IfcModel eager, IIfcReader edited)
    {
        string[] names = ["IfcRoot", "IFCPRODUCT", "ifcwall", "IfcPropertySet", "IfcRelationship", "IfcCartesianPoint", "NoSuchType"];
        foreach (var id in Ids(eager))
        {
            IfcEntityRef expected = eager.Find(id)!.Value, actual = edited.Find(id)!.Value;
            Assert(Entity(expected) == Entity(actual), $"{Entity(actual)}\nis not\n{Entity(expected)}");
            foreach (var name in names.Append(expected.TypeName)) Assert(expected.IsA(name) == actual.IsA(name), $"#{id} is a {name}");
        }
        foreach (var path in new ulong[][] { [99], [0, 0, 0], [ulong.MaxValue] })
            foreach (var reader in new[] { eager, edited })
                try { reader.EntityAt(0).GetAttribute(path); Assert(false, "a path that does not exist"); }
                catch (IfcException) { }
    }

    /// <summary>Analytic queries one by one equal one query for all, and tokens reach every query that takes one.</summary>
    internal static void Queries(string path)
    {
        using var model = IfcModel.Open(path);
        using var edit = IfcEditModel.Open(path);
        using var frozen = IfcEditBase.Open(path);
        using var applied = frozen.Apply(IfcEditList.Empty);
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        foreach (var reader in new IIfcReader[] { model, edit, applied })
        {
            var ids = Products(reader);
            var all = reader.QueryAnalytic(ids).GetProperty("products").EnumerateArray().Select(product => product.GetRawText());
            Assert(all.SequenceEqual(ids.Select(id => reader.QueryAnalytic([id]).GetProperty("products")[0].GetRawText())), "analytic products one by one");
            foreach (var query in new Action[]
            {
                () => reader.QueryAnalytic(ids, cancellationToken: cancelled.Token), () => reader.ProjectMetadata(ids, cancelled.Token),
                () => reader.QuerySemanticBatch(ids, cancellationToken: cancelled.Token),
            })
                try { query(); Assert(false, "a cancelled query returns"); }
                catch (OperationCanceledException error) { Assert(error.CancellationToken == cancelled.Token, "the caller's token"); }
            // A cancelled first query leaves nothing behind that fails the next one.
            Assert(reader.QuerySemanticBatch(ids).ProductCount == ids.Length, "a query after a cancelled one");
        }
    }

    /// <summary>A batch iterator reports as one preparation does.</summary>
    internal static void Reports(string path)
    {
        using var model = IfcModel.Open(path);
        using var geometry = model.PrepareGeometry(BestEffort);
        using var batches = model.PrepareGeometryBatches(BestEffort);
        Assert(batches.Sum(batch => batch.IndexChunks.Sum(chunk => chunk.Length)) == geometry.CopySnapshot().IndexChunks.Sum(chunk => chunk.Length), "batched triangles");
        Assert(Text(batches.GetReport()) == Text(geometry.Report!) && batches.GetMemoryStats().OutputPeakBytes > 0, "batch report");
        Assert(model.Validate(workBudget: 1).GetProperty("verdict").GetString() == "indeterminate", "validation work budget");
    }
}
