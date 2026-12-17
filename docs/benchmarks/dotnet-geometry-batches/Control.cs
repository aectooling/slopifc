using SlopIfc;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text.Json;

using var model = IfcModel.Open(args[0]);
var mode = args[1];
#if BATCHES
if (mode == "inspect")
{
    ulong[] IDs(GeometrySnapshot data) => data.InstanceEntityIndices.Select(i => data.EntityExpressIds[i]).Order().ToArray();
    using var legacy = model.PrepareGeometry();
    using var reported = model.PrepareGeometry(new GeometryOptions { Diagnostics = GeometryDiagnosticMode.BestEffort, DiagnosticCapacity = 32 });
    using var stream = model.PrepareGeometryBatches(new GeometryOptions { Diagnostics = GeometryDiagnosticMode.BestEffort, DiagnosticCapacity = 32 }, new GeometryBatchOptions { TargetBytes = 1024 * 1024 });
    var batchSnapshots = stream.ToArray();
    string Key(GeometrySnapshot data, int i) => data.EntityExpressIds[data.InstanceEntityIndices[i]] + "/" + data.GeometryRepresentationItemIds[data.InstanceGeometryIndices[i]];
    var batchKeys = batchSnapshots.SelectMany(data => Enumerable.Range(0, data.InstanceGeometryIndices.Length).Select(i => Key(data, i))).ToHashSet();
    var legacySnapshot = legacy.CopySnapshot();
    var missingItems = Enumerable.Range(0, legacySnapshot.InstanceGeometryIndices.Length).Where(i => !batchKeys.Contains(Key(legacySnapshot, i))).Select(i => new { key = Key(legacySnapshot, i), vertices = legacySnapshot.GeometryVertexCounts[legacySnapshot.InstanceGeometryIndices[i]], indices = legacySnapshot.GeometryIndexCounts[legacySnapshot.InstanceGeometryIndices[i]] }).ToArray();
    var batchIds = batchSnapshots.SelectMany(IDs).Order().ToArray();
    var legacyIds = IDs(legacy.CopySnapshot());
    var reportedIds = IDs(reported.CopySnapshot());
    Console.WriteLine(JsonSerializer.Serialize(new { legacyCount = legacyIds.Length, reportedCount = reportedIds.Length, batchCount = batchIds.Length, missingItems, reportedBatchEqual = reportedIds.SequenceEqual(batchIds), reported.Report, batchReport = stream.GetReport() }));
    return;
}
#endif

RunData Run(bool hash)
{
    var allocatedBefore = GC.GetAllocatedBytesForCurrentThread();
    var clock = Stopwatch.StartNew();
    double first;
    long instances = 0;
    var count = 0;
    ulong peak;
    GeometrySnapshot? snapshot = null;
#if BATCHES
    if (mode == "batches")
    {
        using var stream = model.PrepareGeometryBatches(batches: new GeometryBatchOptions { TargetBytes = 1024 * 1024 });
        first = 0;
        while (stream.Next() is { } batch)
        {
            if (count++ == 0) first = clock.Elapsed.TotalMilliseconds;
            instances += batch.InstanceGeometryIndices.Length;
        }
        clock.Stop();
        peak = stream.GetMemoryStats().OutputPeakBytes;
    }
    else
#endif
    {
        using var geometry = model.PrepareGeometry(mode == "reported" ? new GeometryOptions { Diagnostics = GeometryDiagnosticMode.BestEffort } : null);
        snapshot = geometry.CopySnapshot();
        clock.Stop();
        first = clock.Elapsed.TotalMilliseconds;
        instances = snapshot.InstanceGeometryIndices.Length;
        count = 1;
        peak = geometry.GetMemoryStats().AllocatedBytes;
    }
    var allocated = GC.GetAllocatedBytesForCurrentThread() - allocatedBefore;
    var digest = hash && snapshot is not null ? Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(snapshot))) : null;
    return new(clock.Elapsed.TotalMilliseconds, first, allocated, count, instances, peak, digest);
}
var identity = Run(true);
for (var i = 0; i < 5; i++) Run(false);
var runs = new List<RunData>();
for (var i = 0; i < 9; i++)
{
    GC.Collect(); GC.WaitForPendingFinalizers();
    runs.Add(Run(false));
}
Console.WriteLine(JsonSerializer.Serialize(new { file = Path.GetFileName(args[0]), mode, identity, runs }));
record RunData(double TotalMs, double FirstMs, long ManagedAllocatedBytes, int Batches, long Instances, ulong NativeOutputPeakBytes, string? Hash);
