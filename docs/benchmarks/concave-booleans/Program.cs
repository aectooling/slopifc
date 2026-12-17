using SlopIfc;
using System.Diagnostics;
using System.Text.Json;
using System.Security.Cryptography;
using System.Runtime.InteropServices;

var timer = Stopwatch.StartNew();
using var model = IfcModel.Open(args[0]);
double open = timer.Elapsed.TotalMilliseconds;
bool diagnosticsOff = args[1].Contains("off");
var options = new GeometryOptions
{
    Diagnostics = diagnosticsOff ? GeometryDiagnosticMode.Off : GeometryDiagnosticMode.BestEffort,
    DiagnosticCapacity = diagnosticsOff ? 0UL : 64UL,
};
if (args[1].Contains("supported"))
{
    // Exclude the three formerly unsupported slabs from both revisions.
    options = options with
    {
        ExpressIds = model.QueryType("IfcProduct").Select(entity => entity.ExpressId)
            .Where(id => id != 10894567 && id != 10895021 && id != 10895144).ToArray(),
    };
}
int iterations = int.Parse(args[2]);
for (int i = 0; i < 2; i++)
{
    using var warm = model.PrepareGeometry(options);
    _ = warm.CopySnapshot();
}
GC.Collect();
GC.WaitForPendingFinalizers();
GC.Collect();

long allocationStart = GC.GetTotalAllocatedBytes(true);
var cpuStart = Process.GetCurrentProcess().TotalProcessorTime;
var prepare = new List<double>();
var copy = new List<double>();
GeometrySnapshot? snapshot = null;
for (int i = 0; i < iterations; i++)
{
    timer.Restart();
    using var geometry = model.PrepareGeometry(options);
    prepare.Add(timer.Elapsed.TotalMilliseconds);
    timer.Restart();
    snapshot = geometry.CopySnapshot();
    copy.Add(timer.Elapsed.TotalMilliseconds);
}
long allocated = GC.GetTotalAllocatedBytes(true) - allocationStart;
double cpuMs = (Process.GetCurrentProcess().TotalProcessorTime - cpuStart).TotalMilliseconds;

using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
foreach (var chunk in snapshot!.VertexChunks)
    hash.AppendData(MemoryMarshal.AsBytes(chunk.AsSpan()));
foreach (var chunk in snapshot.IndexChunks)
    hash.AppendData(MemoryMarshal.AsBytes(chunk.AsSpan()));
Console.WriteLine(JsonSerializer.Serialize(new
{
    open_ms = open,
    prepare_ms = prepare,
    copy_ms = copy,
    cpu_ms = cpuMs,
    managed_bytes = allocated,
    peak_working_set = Process.GetCurrentProcess().PeakWorkingSet64,
    products = snapshot.EntityExpressIds.Length,
    instances = snapshot.InstanceGeometryIndices.Length,
    vertices = snapshot.GeometryVertexCounts.Sum(count => (long)count),
    triangles = snapshot.GeometryIndexCounts.Sum(count => (long)count) / 3,
    signature = Convert.ToHexString(hash.GetHashAndReset()),
}));
