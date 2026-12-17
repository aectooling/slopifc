using Rhino.Geometry;

namespace SlopIfc.Rhino;

public sealed record BrepConversionInput(ulong ExpressId, int MeshIndex, Mesh Mesh);

public sealed partial class BestEffortBrepConverter
{
    // Limits retained candidates and the products in a synchronous preparation.
    // The native segment cap rejects excessive work rather than coarsening it.
    public const int WitnessBatchSize = 128;
    private sealed class PendingWitness(int index, ulong product, ulong item, Brep candidate, Mesh mesh, bool cut, string reason)
    {
        internal readonly int Index = index;
        internal readonly ulong Product = product, Item = item;
        internal Brep? Candidate = candidate;
        internal readonly Mesh Mesh = mesh;
        internal readonly bool Cut = cut;
        internal readonly string Reason = reason;
        internal BrepConversionCache.Key? Key;
        internal Point3d Centre;
    }
    private readonly List<PendingWitness> pending = [];
    private int pendingIndex;
    private bool batchActive;
    public int FinerWitnessCount { get; private set; }
    public int FinerWitnessPreparations { get; private set; }

    // Sampling is deterministic in tolerance/metres, already present in the key.
    // Scope affects the native witness. Origin/selection changes intentionally reuse
    // the existing translation-independent cache contract.
    private readonly string FinerWitnessPolicy;
    private Dictionary<(ulong Product, ulong Item), int>? originalWitnessInstances;

    public BestEffortBrepResult Convert(ulong expressId, int meshIndex, Mesh mesh) =>
        ConvertBatch([new(expressId, meshIndex, mesh)])[0];

    /// <summary>Converts at most WitnessBatchSize meshes, leasing each mesh separately.
    /// Only failed curved candidates share one finer native preparation. Returned
    /// Breps are caller-owned; unpublished candidates are disposed on every exit.</summary>
    public BestEffortBrepResult[] ConvertBatch(IReadOnlyList<BrepConversionInput> inputs, Action? sliceCompleted = null)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        ArgumentNullException.ThrowIfNull(inputs);
        if (inputs.Count > WitnessBatchSize) throw new ArgumentOutOfRangeException(nameof(inputs));
        if (batchActive) throw new InvalidOperationException("Concurrent or reentrant Brep batch.");
        batchActive = true;
        var results = new BestEffortBrepResult[inputs.Count];
        try
        {
            for (var i = 0; i < inputs.Count; i++)
            {
                pendingIndex = i;
                var input = inputs[i];
                results[i] = ConvertOne(input.ExpressId, input.MeshIndex, input.Mesh);
                sliceCompleted?.Invoke(); // Outside the model lease, as for ordinary conversion.
            }
            if (pending.Count > 0 && !IsStale()) RetryWitnesses(results);
            var stale = IsStale();
            for (var i = 0; i < results.Length; i++)
            {
                if (stale)
                {
                    results[i].Brep?.Dispose();
                    results[i] = StaleMesh();
                }
                else
                {
                    results[i] = results[i] with { RenderedRevision = rendered.Revision };
                    if (results[i].VerifiedWithFinerWitness) FinerWitnessCount++;
                }
            }
            return results;
        }
        catch
        {
            foreach (var result in results) result?.Brep?.Dispose();
            throw;
        }
        finally
        {
            foreach (var item in pending) item.Candidate?.Dispose();
            pending.Clear(); batchActive = false;
        }
    }

    private bool CanRetry(Brep candidate, Mesh mesh, string reason, int instance)
    {
        if (reason is not ("verification rejected: bounds" or "verification rejected: volume") ||
            FinerWitnessPolicy == "none") return false;
        var curved = false;
        foreach (var face in candidate.Faces) { Check(); if (!face.IsPlanar()) { curved = true; break; } }
        if (!curved) return false;
        // An edited public oracle must never get a second, unrelated witness.
        var geometry = snapshot.InstanceGeometryIndices[instance];
        using var original = RhinoGeometryConverter.CreateMesh(SnapshotDecoder.ReadGeometry(snapshot, (int)geometry, WorkToken), WorkToken);
        RhinoGeometryConverter.TransformInstance(original, snapshot, instance, options.MetresToUnits, WorkToken);
        return mesh.IsValid && original.Vertices.ToPoint3dArray().AsSpan().SequenceEqual(mesh.Vertices.ToPoint3dArray()) &&
            original.Faces.ToIntArray(false).AsSpan().SequenceEqual(mesh.Faces.ToIntArray(false));
    }

    private void RetryWitnesses(BestEffortBrepResult[] results)
    {
        GeometrySnapshot? fine = null;
        string? unavailable = null;
        Dictionary<(ulong Product, ulong Item), int> originalMap = [], fineMap = [];
        // Preparation/copy is its own slice; lock waits are excluded and native
        // work/copy/verification consume the same monotonic operation budget.
        WithLease(() =>
        {
            try
            {
                Check();
                var provenance = snapshot.PreparationOptions!;
                // A quarter of document tolerance, with a 10 micrometre floor.
                // 4096 segments cap pathological radii/tiny tolerances; omission
                // then falls back, never weakens the unchanged verifier.
                var chord = Math.Min(Math.Max(1e-5, options.Tolerance / options.MetresToUnits * 0.25),
                    provenance.CurveQuality?.ChordErrorMetres ?? double.PositiveInfinity);
                var angle = Math.Min(0.1, provenance.CurveQuality?.MaxAngleRadians ?? 0.1);
                using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, sliceToken);
                using (Profile.Measure("finer-witness-prepare"))
                {
                    FinerWitnessPreparations++;
                    using var prepared = reader.Model.PrepareGeometry(provenance with
                    {
                        ExpressIds = pending.Select(p => p.Product).Distinct().ToArray(),
                        CurveQuality = new() { ChordErrorMetres = chord, MaxAngleRadians = angle, MaxSegments = 4096 },
                        Diagnostics = GeometryDiagnosticMode.BestEffort, DiagnosticCapacity = 0,
                    }, linked.Token);
                    fine = prepared.CopySnapshot();
                }
                originalMap = originalWitnessInstances ??= UniqueInstances(snapshot);
                fineMap = UniqueInstances(fine!);
                Check();
            }
            catch (IfcException e) { unavailable = "finer witness unavailable: " + e.Message; }
            catch (NotSupportedException e) { unavailable = e.Message; }
        });
        foreach (var item in pending)
        {
            BestEffortBrepResult? result = null;
            try
            {
                WithLease(() =>
                {
                    try
                    {
                        Check();
                        var identity = (item.Product, item.Item);
                        var reason = item.Reason;
                        if (unavailable is not null) reason += "; " + unavailable;
                        else if (fine is null || !originalMap.TryGetValue(identity, out var originalIndex) || originalIndex < 0 ||
                            !fineMap.TryGetValue(identity, out var fineIndex) || fineIndex < 0)
                            reason += "; finer witness unavailable: missing or ambiguous product/item identity";
                        else
                        {
                            using var timing = Profile.Measure("finer-witness-verification");
                            using var mesh = RhinoGeometryConverter.CreateMesh(SnapshotDecoder.ReadGeometry(fine, (int)fine.InstanceGeometryIndices[fineIndex], WorkToken), WorkToken);
                            RhinoGeometryConverter.TransformInstance(mesh, fine, fineIndex, options.MetresToUnits, WorkToken);
                            // Selected preparation may choose a different origin. Restore
                            // engineering coordinates, then enter the original model frame.
                            var scale = Transform.Scale(Point3d.Origin, options.MetresToUnits);
                            var unscale = Transform.Scale(Point3d.Origin, 1 / options.MetresToUnits);
                            var frame = scale * modelFromWorld * RhinoGeometryConverter.FromColumnMajor(fine.WorldFromModel) * unscale;
                            if (!mesh.Transform(frame)) throw IfcSourceReader.Unsupported("finer witness transform failed");
                            var rejected = Verify(item.Candidate!, mesh, options.Tolerance, Profile, Check);
                            Check();
                            if (rejected is null)
                            {
                                result = new(item.Candidate, item.Cut ? "exact+booleans" : "exact") { VerifiedWithFinerWitness = true };
                                item.Candidate = null; // Transfer ownership to the result.
                            }
                            else reason = rejected + "; finer witness also rejected";
                        }
                        result ??= Fallback(item.Mesh, reason);
                    }
                    catch (NotSupportedException e) { result = Fallback(item.Mesh, e.Message); }
                    if (item.Key is not null && !IsStale())
                    { using var timing = Profile.Measure("cache-write"); cache!.Store(item.Key, item.Centre, result!); }
                });
                results[item.Index] = result!;
            }
            catch { result?.Brep?.Dispose(); throw; }
        }
    }

    private Dictionary<(ulong Product, ulong Item), int> UniqueInstances(GeometrySnapshot source)
    {
        var map = new Dictionary<(ulong, ulong), int>();
        for (var i = 0; i < source.InstanceGeometryIndices.Length; i++)
        {
            Check();
            if ((source.InstanceFlags[i] & 8) != 0) continue;
            var key = (source.EntityExpressIds[source.InstanceEntityIndices[i]], source.GeometryRepresentationItemIds[source.InstanceGeometryIndices[i]]);
            if (!map.TryAdd(key, i)) map[key] = -1; // Never pair by mesh order or proximity.
        }
        return map;
    }
}
