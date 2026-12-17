using Rhino.Geometry;
using System.IO.Compression;
using System.Text;

namespace SlopIfc.Rhino;

/// <summary>Bounded, session-owned LRU. Entries and returned Breps never share ownership.
/// Keys describe immutable IFC identity, the native witness and conversion options.
/// Compressed Rhino archives (without render meshes/user data) bound retained memory.
/// Breps are stored relative to the witness centre so selection-dependent origin shifts reuse them.</summary>
public sealed class BrepConversionCache(long capacityBytes = 256L * 1024 * 1024) : IDisposable
{
    // M4 exact edited geometry must scope these keys to the edited geometry revision.
    internal sealed record Key(ulong Product, ulong Item, string Witness, Transform LinearFrame,
        double Units, double Tolerance, bool Openings, TimeSpan BooleanBudget, string WitnessPolicy, IfcGeometryRevision Revision, GeometryOptions? Preparation);
    private sealed record Entry(Key Key, byte[]? Archive, string Status, bool FinerWitness, long Bytes);
    private readonly object gate = new();
    private readonly Dictionary<Key, LinkedListNode<Entry>> entries = [];
    private readonly LinkedList<Entry> lru = [];
    private bool disposed;
    private IIfcReader? owner;
    public long CapacityBytes { get; } = capacityBytes > 0 ? capacityBytes : throw new ArgumentOutOfRangeException(nameof(capacityBytes));
    public long RetainedBytes { get { lock (gate) return retainedBytes; } }
    public int Count { get { lock (gate) return entries.Count; } }
    private long retainedBytes;

    internal void Bind(IIfcReader model)
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            if (owner is not null && !ReferenceEquals(owner, model))
                throw new ArgumentException("A Brep conversion cache belongs to one model session.", nameof(model));
            owner = model;
        }
    }

    internal bool TryGet(Key key, Point3d centre, out BestEffortBrepResult result)
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            result = null!;
            if (!entries.TryGetValue(key, out var node)) return false;
            Brep? copy = null;
            if (node.Value.Archive is { } archive)
            {
                using var input = new MemoryStream(archive, false);
                using var unzip = new GZipStream(input, CompressionMode.Decompress);
                using var json = new StreamReader(unzip, Encoding.UTF8);
                var restored = global::Rhino.Runtime.CommonObject.FromJSON(json.ReadToEnd());
                if (restored is not Brep brep)
                {
                    restored?.Dispose();
                    throw new InvalidOperationException("Cached Brep archive could not be read.");
                }
                copy = brep;
            }
            try
            {
                if (copy is not null && !copy.Translate((Vector3d)centre)) return false;
                result = new(copy, node.Value.Status) { VerifiedWithFinerWitness = node.Value.FinerWitness }; copy = null;
                lru.Remove(node); lru.AddFirst(node); return true;
            }
            finally { copy?.Dispose(); }
        }
    }

    internal void Store(Key key, Point3d centre, BestEffortBrepResult result)
    {
        // These failures are retryable. A recompute must get another chance.
        if (result.Status == "mesh (budget)" || result.Status.Contains("time budget", StringComparison.Ordinal)) return;
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            if (entries.ContainsKey(key)) return;
            var copy = result.Brep?.DuplicateBrep();
            try
            {
                if (copy is not null && !copy.Translate(-(Vector3d)centre)) return;
                byte[]? archive = null;
                if (copy is not null)
                {
                    using var output = new MemoryStream();
                    using (var zip = new GZipStream(output, CompressionLevel.Fastest, true))
                    using (var json = new StreamWriter(zip, Encoding.UTF8))
                        json.Write(copy.ToJSON(new global::Rhino.FileIO.SerializationOptions { WriteUserData=false, WriteRenderMeshes=false, WriteAnalysisMeshes=false }));
                    archive = output.ToArray();
                }
                var bytes = checked((long)(archive?.Length ?? 0) + 1024 + result.Status.Length * 2);
                if (bytes > CapacityBytes) return;
                while (retainedBytes + bytes > CapacityBytes || entries.Count >= 20_000) RemoveLast();
                var node = lru.AddFirst(new Entry(key, archive, result.Status, result.VerifiedWithFinerWitness, bytes));
                entries.Add(key, node); retainedBytes += bytes;
            }
            finally { copy?.Dispose(); }
        }
    }
    private void RemoveLast()
    {
        var node = lru.Last!; lru.RemoveLast(); entries.Remove(node.Value.Key);
        retainedBytes -= node.Value.Bytes;
    }
    public void Dispose()
    {
        lock (gate)
        {
            if (disposed) return; disposed = true;
            while (lru.Count > 0) RemoveLast();
            owner = null;
        }
    }
}
