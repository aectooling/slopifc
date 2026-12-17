using System.Diagnostics;
using System.Security.Cryptography;
using System.Runtime.InteropServices;
using Rhino.Geometry;

namespace SlopIfc.Rhino;

public enum BrepConversionMode { Meshes, BestEffortBreps }
public sealed record BrepConversionOptions
{
    public double Tolerance { get; init; } = 0.001;
    public double MetresToUnits { get; init; } = 1;
    public bool SubtractOpenings { get; init; } = true;
    public TimeSpan TotalBudget { get; init; } = TimeSpan.FromSeconds(30);
    public TimeSpan BooleanBudgetPerElement { get; init; } = TimeSpan.FromSeconds(2);
}
/// <summary>A caller-owned Brep (or null), with an aligned method and fallback reason.</summary>
public sealed record BestEffortBrepResult(Brep? Brep, string Status)
{
    public bool VerifiedWithFinerWitness { get; init; }
    public ulong RenderedRevision { get; init; }
    public bool IsStale { get; init; }
}

/// <summary>Operation-scoped source reconstruction. Use with the same model/options as the snapshot.
/// The optional read callback synchronously leases that model for initialization and each mesh.
/// Use the caller's token for this object's lifetime; callback tokens are used only within their lease.
/// Synchronous Rhino native calls are cooperative budget boundaries, not interruptible calls.</summary>
public sealed partial class BestEffortBrepConverter : IDisposable
{
    public BrepConversionProfile Profile { get; } = new();
    private readonly BrepConversionCache? cache;
    private readonly Dictionary<uint,string> witnesses = [];
    public int CacheHits { get; private set; }
    private readonly GeometrySnapshot snapshot;
    private readonly IfcGeometryRevision rendered;
    private readonly GeometryOptions? preparation;
    private readonly BrepConversionOptions options;
    private readonly CancellationToken token;
    private readonly Stopwatch watch = new();
    private readonly Action<Action<CancellationToken>> read;
    private CancellationToken sliceToken;
    private readonly IfcSourceReader reader;
    private readonly Dictionary<(ulong Item, double Scale), Brep> prototypes = [];
    private readonly Dictionary<(ulong Item, double Scale), string> prototypeFailures = [];
    private readonly Dictionary<ulong, List<IfcSourceReader.Occurrence>> occurrences = [];
    private readonly Dictionary<ulong, List<int>> instances = [];
    private readonly Dictionary<ulong, TimeSpan> booleanTime = [];
    private readonly HashSet<ulong> booleanPrototypes = [];
    private readonly Stopwatch booleanWatch = new();
    private int booleanDepth;
    private ulong booleanHost;
    private Dictionary<ulong, List<ulong>>? openings;
    private double? lengthScale;
    private Transform modelFromWorld;
    private bool disposed;

    public BestEffortBrepConverter(IIfcReader model, GeometrySnapshot snapshot, BrepConversionOptions? options = null,
        CancellationToken cancellationToken = default, BrepConversionCache? cache = null,
        Action<Action<CancellationToken>>? read = null)
    {
        ArgumentNullException.ThrowIfNull(model); ArgumentNullException.ThrowIfNull(snapshot);
        // The callback must synchronously lease this same model. Neither it nor
        // the converter may run slices concurrently. Its token is slice-scoped.
        this.read = read ?? (work => work(default));
        this.cache = cache;
        this.snapshot = snapshot;
        rendered = new(snapshot.OwnerGeneration, snapshot.RenderedRevision);
        // Selection and recentering change instance membership/translation.
        // The local witness and linear frame already identify that geometry.
        preparation = snapshot.PreparationOptions is { } prepared
            ? prepared with { ExpressIds = null, EntityTypes = null, CoordinateToOrigin = false } : null;
        this.options = options ?? new(); token = cancellationToken;
        if (!double.IsFinite(this.options.Tolerance) || this.options.Tolerance <= 0 ||
            !double.IsFinite(this.options.MetresToUnits) || this.options.MetresToUnits <= 0 ||
            this.options.TotalBudget < TimeSpan.Zero || this.options.BooleanBudgetPerElement < TimeSpan.Zero)
            throw new ArgumentOutOfRangeException(nameof(options));
        FinerWitnessPolicy = snapshot.PreparationOptions is { } p && p.SubtractOpenings == this.options.SubtractOpenings
            ? $"fine-v1:{p.Building}:{p.Analytical}:{p.Voids}" : "none";
        reader = new(model, Check, Profile); // Captures identity only; no native reads.
        WithLease(() => Initialize(model));
    }
    private bool IsStale()
    {
        if (snapshot.IsStale) return true;
        if (rendered.OwnerGeneration == 0) return false;
        try { return reader.Model.GeometryRevision != rendered; }
        catch (ObjectDisposedException) { return true; }
    }

    private BestEffortBrepResult StaleMesh() =>
        new(null, "mesh (stale source revision)") { RenderedRevision = rendered.Revision, IsStale = true };

    private void Initialize(IIfcReader model)
    {
        cache?.Bind(model);
        SnapshotDecoder.ValidateTables(snapshot);
        if (snapshot.GeometryRepresentationItemIds.Length != snapshot.GeometryVertexCounts.Length) throw new ArgumentException("Missing source item IDs.", nameof(snapshot));
        var world = RhinoGeometryConverter.FromColumnMajor(snapshot.WorldFromModel);
        if (!world.TryGetInverse(out modelFromWorld)) throw new ArgumentException("Singular world placement.", nameof(snapshot));
        for (var i = 0; i < snapshot.InstanceGeometryIndices.Length; i++)
        {
            CheckCancellation();
            if ((snapshot.InstanceFlags[i] & 8) != 0) continue;
            var entity = snapshot.InstanceEntityIndices[i];
            if (entity >= snapshot.EntityExpressIds.Length || snapshot.InstanceGeometryIndices[i] >= snapshot.GeometryRepresentationItemIds.Length)
                throw new ArgumentException("Invalid snapshot instance.", nameof(snapshot));
            var id = snapshot.EntityExpressIds[entity];
            if (!instances.TryGetValue(id, out var list)) instances.Add(id, list = []);
            list.Add(i);
        }
    }
    private void WithLease(Action work) => read(cancellation =>
    {
        sliceToken = cancellation;
        watch.Start(); // Lock acquisition and time between slices cost no budget.
        try { CheckCancellation(); work(); CheckCancellation(); }
        finally { watch.Stop(); sliceToken = default; }
    });
    private void CheckCancellation()
    {
        token.ThrowIfCancellationRequested();
        sliceToken.ThrowIfCancellationRequested();
    }
    private CancellationToken WorkToken => sliceToken.CanBeCanceled ? sliceToken : token;
    private void Check()
    {
        CheckCancellation();
        if (watch.Elapsed >= options.TotalBudget) throw IfcSourceReader.Unsupported("total time budget");
    }
    /// <summary>meshIndex follows RhinoGeometryConverter's visible per-product mesh order.
    /// The mesh remains unchanged. Cancellation throws and callers dispose unpublished results.</summary>
    private BestEffortBrepResult ConvertOne(ulong expressId, int meshIndex, Mesh mesh)
    {
        ObjectDisposedException.ThrowIf(disposed, this); ArgumentNullException.ThrowIfNull(mesh);
        BestEffortBrepResult? result = null;
        try
        {
            WithLease(() => result = IsStale() ? StaleMesh() : ConvertCore(expressId, meshIndex, mesh));
            return result!;
        }
        // Read can reject a result after the operation returns (session closure).
        catch { result?.Brep?.Dispose(); throw; }
    }
    private BestEffortBrepResult ConvertCore(ulong expressId, int meshIndex, Mesh mesh)
    {
        CheckCancellation();
        if (!instances.TryGetValue(expressId, out var visible) || meshIndex < 0 || meshIndex >= visible.Count)
            return new(null, "mesh (ambiguous source: instance missing)");
        var instanceIndex = visible[meshIndex];
        var geometry = snapshot.InstanceGeometryIndices[instanceIndex];
        BrepConversionCache.Key? key = null;
        var centre = mesh.GetBoundingBox(true).Center;
        if (cache is not null)
        {
            using var cacheTiming = Profile.Measure("cache-read");
            // Hash the local upload, before adding a selection-dependent float
            // translation. Hashing transformed/centred doubles loses low bits
            // differently after an origin change and needlessly invalidates hits.
            using var oracle = RhinoGeometryConverter.CreateMesh(SnapshotDecoder.ReadGeometry(snapshot,checked((int)geometry),WorkToken),WorkToken);
            if (!witnesses.TryGetValue(geometry,out var witness))
            {
                using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
                var vertices = oracle.Vertices.ToPoint3dArray();
                var localCentre = oracle.GetBoundingBox(true).Center;
                for (var i = 0; i < vertices.Length; i++)
                {
                    if ((i & 4095) == 0) CheckCancellation();
                    vertices[i] -= (Vector3d)localCentre;
                }
                hash.AppendData(MemoryMarshal.AsBytes(vertices.AsSpan()));
                hash.AppendData(MemoryMarshal.AsBytes(oracle.Faces.ToIntArray(false).AsSpan()));
                witnesses.Add(geometry,witness = System.Convert.ToHexString(hash.GetHashAndReset()));
            }
            RhinoGeometryConverter.TransformInstance(oracle,snapshot,instanceIndex,options.MetresToUnits,WorkToken);
            // Public callers can supply an edited mesh. Such a witness must go
            // through the full verifier; it may neither read nor poison the cache.
            if (mesh.IsValid && oracle.Vertices.ToPoint3dArray().AsSpan().SequenceEqual(mesh.Vertices.ToPoint3dArray()) &&
                oracle.Faces.ToIntArray(false).AsSpan().SequenceEqual(mesh.Faces.ToIntArray(false)))
            {
                var frame = RhinoGeometryConverter.FromColumnMajor(snapshot.InstanceMatrices.AsSpan(instanceIndex * 16, 16).ToArray().Select(v => (double)v).ToArray());
                frame.M03 = frame.M13 = frame.M23 = 0;
                key = new(expressId, snapshot.GeometryRepresentationItemIds[geometry], witness, frame,
                    options.MetresToUnits, options.Tolerance, options.SubtractOpenings, options.BooleanBudgetPerElement, FinerWitnessPolicy, rendered, preparation);
                if (cache.TryGet(key, centre, out var hit)) { CacheHits++; return hit; }
            }
        }
        var pendingCount = pending.Count;
        var result = ConvertUncached(expressId, meshIndex, mesh);
        if (pending.Count != pendingCount)
        {
            pending[^1].Key = key;
            pending[^1].Centre = centre;
            return result; // The batch owns this candidate until the retry finishes.
        }
        try
        {
            if (IsStale())
            {
                result.Brep?.Dispose();
                return StaleMesh();
            }
            if (key is not null)
            { using var timing = Profile.Measure("cache-write"); cache!.Store(key, centre, result); }
            return result;
        }
        catch { result.Brep?.Dispose(); throw; }
    }
    private BestEffortBrepResult ConvertUncached(ulong expressId, int meshIndex, Mesh mesh)
    {
        Brep? candidate = null; string reason;
        try
        {
            Check();
            if (!instances.TryGetValue(expressId, out var list) || meshIndex < 0 || meshIndex >= list.Count) throw IfcSourceReader.Unsupported("ambiguous source: instance missing");
            var instance = list[meshIndex];
            var itemId = snapshot.GeometryRepresentationItemIds[snapshot.InstanceGeometryIndices[instance]];
            var product = reader.Entity(expressId);
            booleanHost = expressId;
            var paths = Items(product).Where(o => o.Item.ExpressId == itemId).ToArray();
            if (paths.Length != 1) throw IfcSourceReader.Unsupported("ambiguous source: item occurrence count " + paths.Length);
            var scale = LengthScale;
            var outer = modelFromWorld * ToMetres(reader.Placement(reader.Ref(product, "ObjectPlacement")) * paths[0].Mapping, scale);
            var native = RhinoGeometryConverter.FromColumnMajor(snapshot.InstanceMatrices.AsSpan(instance * 16, 16).ToArray().Select(v => (double)v).ToArray());
            // If upload retained the outer transform, preserve its exact serialized frame.
            // Otherwise native vertices already contain baked terms; use the source path.
            if (SameFrame(native, outer)) outer = native;
            candidate = Prototype(paths[0].Item).DuplicateBrep();
            if (!candidate.Transform(Transform.Scale(Point3d.Origin, options.MetresToUnits) * outer)) throw IfcSourceReader.Unsupported("source instance transform failed");
            IfcSourceBreps.Outward(candidate);
            var cut = booleanPrototypes.Contains(paths[0].Item.ExpressId);
            if (options.SubtractOpenings) cut |= CutOpenings(product, ref candidate);
            Check();
            using (Profile.Measure("verification")) reason = Verify(candidate!, mesh, options.Tolerance, Profile, Check) ?? "";
            if (CanRetry(candidate!, mesh, reason, instance))
            {
                pending.Add(new(pendingIndex, expressId, itemId, candidate!, mesh, cut, reason));
                candidate = null;
                return new(null, "mesh (finer witness pending)");
            }
            if (reason.Length == 0)
            {
                var result = candidate; candidate = null;
                return new(result, cut ? "exact+booleans" : "exact");
            }
        }
        catch (NotSupportedException e) { reason = e.Message; }
        catch (ArgumentException e) { reason = "malformed source: " + e.Message; }
        catch (InvalidOperationException e) when (e is not ObjectDisposedException) { reason = "source operation failed: " + e.Message; }
        finally { candidate?.Dispose(); }
        return Fallback(mesh, reason);
    }
    private BestEffortBrepResult Fallback(Mesh mesh, string reason)
    {
        CheckCancellation();
        if (watch.Elapsed >= options.TotalBudget) return new(null, "mesh (budget)");
        PlanarBrepResult planar;
        using (Profile.Measure("planar")) planar = PlanarBrepConverter.Convert(mesh, options.Tolerance, WorkToken);
        try { CheckCancellation(); }
        catch { planar.Brep?.Dispose(); throw; }
        if (watch.Elapsed >= options.TotalBudget)
        {
            planar.Brep?.Dispose(); return new(null, "mesh (budget)");
        }
        return planar.Brep is { } brep ? new(brep, $"planar ({reason})") : new(null, $"mesh ({reason}; planar: {planar.Status})");
    }
    private double LengthScale
    {
        get
        {
            var scale = lengthScale ??= reader.LengthScale();
            if (!double.IsFinite(scale) || scale <= 0) throw IfcSourceReader.Unsupported("invalid project length unit");
            return scale;
        }
    }
    private List<IfcSourceReader.Occurrence> Items(IfcEntityRef product)
    {
        if (!occurrences.TryGetValue(product.ExpressId, out var items)) occurrences.Add(product.ExpressId, items = reader.Items(product));
        return items;
    }
    private Brep Prototype(IfcEntityRef item)
    {
        Check(); var scale = LengthScale;
        var key = (item.ExpressId, scale);
        if (prototypes.TryGetValue(key, out var cached)) return cached;
        if (prototypeFailures.TryGetValue(key, out var failure)) throw IfcSourceReader.Unsupported(failure);
        Brep source;
        var started = Stopwatch.GetTimestamp(); var reads = Profile.Milliseconds.GetValueOrDefault("source");
        try
        {
            var solids = new IfcSourceBreps(reader, options.Tolerance / (scale * options.MetresToUnits), BooleanOperation, BooleanBudget);
            source = solids.Read(item);
            if (solids.UsedBooleans) booleanPrototypes.Add(item.ExpressId);
        }
        catch (NotSupportedException e) when (!e.Message.Contains("time budget", StringComparison.Ordinal))
        { prototypeFailures[key] = e.Message; throw; }
        finally { Profile.Add("construction", Stopwatch.GetElapsedTime(started).TotalMilliseconds - (Profile.Milliseconds.GetValueOrDefault("source")-reads)); }
        try
        {
            if (!source.Transform(Transform.Scale(Point3d.Origin, scale))) throw IfcSourceReader.Unsupported("source unit conversion failed");
            Check(); prototypes.Add(key, source); return source;
        }
        catch { source.Dispose(); throw; }
    }
    private void BooleanBudget()
    {
        Check();
        if (booleanWatch.Elapsed + booleanTime.GetValueOrDefault(booleanHost) >= options.BooleanBudgetPerElement)
            throw IfcSourceReader.Unsupported("boolean failed: time budget");
    }
    private void EnterBoolean()
    {
        if (booleanDepth++ == 0) booleanWatch.Restart();
    }
    private void ExitBoolean()
    {
        if (--booleanDepth == 0)
        {
            booleanWatch.Stop();
            booleanTime[booleanHost] = booleanTime.GetValueOrDefault(booleanHost) + booleanWatch.Elapsed;
        }
    }
    private Brep BooleanOperation(Func<Brep> operation)
    {
        Brep? result = null;
        EnterBoolean();
        try
        {
            BooleanBudget();
            using (Profile.Measure("booleans")) result = operation();
            BooleanBudget(); var owned = result; result = null; return owned;
        }
        finally { result?.Dispose(); ExitBoolean(); }
    }
    private bool CutOpenings(IfcEntityRef host, ref Brep? candidate)
    {
        if (openings is null)
        {
            openings = [];
            foreach (var relation in reader.Model.QueryType("IfcRelVoidsElement", false))
            {
                Check();
                var id = reader.Required(relation, "RelatingBuildingElement").ExpressId;
                if (!openings.TryGetValue(id, out var list)) openings.Add(id, list = []);
                list.Add(reader.Required(relation, "RelatedOpeningElement").ExpressId);
            }
        }
        if (!openings.TryGetValue(host.ExpressId, out var related) || related.Count == 0) return false;
        var cutters = new List<Brep>();
        EnterBoolean();
        try
        {
            void Budget()
            {
                BooleanBudget();
            }
            Budget();
            if (related.Count > 128) throw IfcSourceReader.Unsupported("boolean failed: opening count limit");
            foreach (var id in related.Distinct())
            {
                Budget();
                var opening = reader.Entity(id);
                var items = Items(opening);
                if (items.Count == 0) throw IfcSourceReader.Unsupported("boolean failed: opening has no source items");
                var placement = reader.Placement(reader.Ref(opening, "ObjectPlacement"));
                foreach (var item in items)
                {
                    Budget();
                    var cutter = Prototype(item.Item).DuplicateBrep(); cutters.Add(cutter);
                    var frame = Transform.Scale(Point3d.Origin, options.MetresToUnits) * modelFromWorld * ToMetres(placement * item.Mapping, LengthScale);
                    if (!cutter.Transform(frame) || !cutter.IsValid || !cutter.IsSolid) throw IfcSourceReader.Unsupported("boolean failed: invalid opening solid");
                    IfcSourceBreps.Outward(cutter);
                }
            }
            Budget();
            Brep[]? difference;
            using (Profile.Measure("booleans")) difference = Brep.CreateBooleanDifference([candidate!], cutters, options.Tolerance);
            try
            {
                Budget();
                if (difference is null || difference.Length != 1 || !difference[0].IsValid || !difference[0].IsSolid)
                    throw IfcSourceReader.Unsupported("boolean failed: invalid/empty/disconnected difference");
                candidate!.Dispose(); candidate = difference[0]; difference = null;
                IfcSourceBreps.Outward(candidate); return true;
            }
            finally { if (difference is not null) foreach (var b in difference) b.Dispose(); }
        }
        catch (NotSupportedException e) when (!e.Message.StartsWith("boolean failed:", StringComparison.Ordinal))
        { throw IfcSourceReader.Unsupported("boolean failed: " + e.Message); }
        catch (ArgumentException e) { throw IfcSourceReader.Unsupported("boolean failed: " + e.Message); }
        catch (InvalidOperationException e) when (e is not ObjectDisposedException) { throw IfcSourceReader.Unsupported("boolean failed: " + e.Message); }
        finally
        {
            ExitBoolean();
            foreach (var b in cutters) b.Dispose();
        }
    }
    private static Transform ToMetres(Transform frame, double scale)
    {
        frame.M03 *= scale; frame.M13 *= scale; frame.M23 *= scale; return frame;
    }
    private static bool SameFrame(Transform a, Transform b)
    {
        for (var row = 0; row < 4; row++) for (var col = 0; col < 4; col++)
            if (Math.Abs(a[row,col]-b[row,col]) > 2e-7 * Math.Max(1, Math.Abs(b[row,col]))) return false;
        return true;
    }
    /// <summary>Mandatory necessary (not sufficient) source/native agreement test, in document units.</summary>
    internal static string? Verify(Brep candidate, Mesh mesh, double tolerance, BrepConversionProfile? profile = null, Action? check = null)
    {
        if (!candidate.IsValid || !mesh.IsValid) return "verification rejected: invalid geometry";
        var a = candidate.GetBoundingBox(true); var b = mesh.GetBoundingBox(true);
        // Default native chord sampling and float render uploads have separate errors.
        // 0.1% of diagonal bounds chord extrema; 4 float ULPs cover world-frame uploads.
        var coordinate = Math.Max(Math.Max(a.Min.MaximumCoordinate, a.Max.MaximumCoordinate), Math.Max(b.Min.MaximumCoordinate, b.Max.MaximumCoordinate));
        var bound = Math.Max(2 * tolerance, Math.Max(b.Diagonal.Length * 0.001, coordinate * 4 * 1.1920928955078125e-7));
        for (var i = 0; i < 3; i++)
            if (Math.Abs(a.Min[i]-b.Min[i]) > bound || Math.Abs(a.Max[i]-b.Max[i]) > bound) return "verification rejected: bounds";
        using var welded = mesh.DuplicateMesh();
        welded.Vertices.CombineIdentical(true, true);
        if (candidate.IsSolid != welded.IsClosed) return "verification rejected: closed state";
        if (candidate.IsSolid)
        {
            if (candidate.SolidOrientation != BrepSolidOrientation.Outward) return "verification rejected: solid orientation";
            VolumeMassProperties? native;
            using (profile?.Measure("mesh-volume")) native = VolumeMassProperties.Compute(mesh, true, false, false, false);
            using var nativeOwner = native;
            using var exact = VerifiedVolume(candidate, native, profile, out var polyhedralAccepted, check);
            if (polyhedralAccepted) return null;
            if (exact is null || native is null || !double.IsFinite(exact.Volume) || !double.IsFinite(native.Volume))
                return "verification rejected: volume";
            var delta = Math.Abs(Math.Abs(exact.Volume)-Math.Abs(native.Volume));
            if (delta > Math.Abs(exact.Volume)*0.01)
            {
                using var area = AreaMassProperties.Compute(candidate, true, false, false, false);
                if (area is null || !double.IsFinite(area.Area) || delta > tolerance * area.Area)
                    return "verification rejected: volume";
            }
        }
        if (!candidate.IsSolid)
        {
            AreaMassProperties? exact, native;
            using (profile?.Measure("brep-area")) exact = AreaMassProperties.Compute(candidate, true, false, false, false);
            using var exactOwner = exact;
            using (profile?.Measure("mesh-area")) native = AreaMassProperties.Compute(mesh, true, false, false, false);
            using var nativeOwner = native;
            if (exact is null || native is null || !double.IsFinite(exact.Area) || !double.IsFinite(native.Area) ||
                Math.Abs(exact.Area-native.Area) > Math.Max(exact.Area*0.01, tolerance * b.Diagonal.Length * 4))
                return "verification rejected: area";
        }
        return null;
    }
    private static VolumeMassProperties? VerifiedVolume(Brep candidate, VolumeMassProperties? native, BrepConversionProfile? profile, out bool polyhedralAccepted, Action? check)
    {
        polyhedralAccepted = false;
        using var timing = profile?.Measure("brep-volume");
        // Linear planar shells have an exact boundary integral; no surface
        // quadrature is necessary. Decline unless the entire numerical error
        // interval passes the former volume bound, then retain Rhino's full
        // integration (and area allowance) for every undecided candidate.
        if (native is not null && double.IsFinite(native.Volume) && double.IsFinite(native.VolumeError) &&
            PolyhedralVolume.TryCompute(candidate,out var volume,out var error,check) &&
            Math.Abs(Math.Abs(volume)-Math.Abs(native.Volume)) + error + Math.Abs(native.VolumeError) <=
                Math.Max(0,Math.Abs(volume)-error)*0.01)
        { polyhedralAccepted = true; return null; }
        return VolumeMassProperties.Compute(candidate, true, false, false, false);
    }
    public void Dispose()
    {
        if (disposed) return; disposed = true;
        foreach (var b in prototypes.Values) b.Dispose(); prototypes.Clear();
    }
}
