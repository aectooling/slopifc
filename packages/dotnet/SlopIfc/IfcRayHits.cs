namespace SlopIfc;

public sealed record IfcRayOptions
{
    /// <summary>Express IDs of drawn products. Null includes all, an empty collection includes none.</summary>
    public IReadOnlyCollection<ulong>? Products { get; init; }
}

/// <summary>One result per origin, in input order. A miss has product 0, infinite distance and NaN coordinates.</summary>
public sealed class IfcRayHits
{
    internal IfcRayHits(int count)
    {
        Products = new ulong[count];
        Distances = new double[count];
        Points = new double[count * 3];
    }

    public int Count => Products.Length;
    public ulong[] Products { get; }
    /// <summary>Forward distances in metres, independent of the input direction lengths.</summary>
    public double[] Distances { get; }
    /// <summary>Flat XYZ triples in world metres.</summary>
    public double[] Points { get; }
}

public static class IfcRayQueries
{
    /// <summary>Prepare and cast once. Origins are flat world XYZ triples in metres. Supply one direction
    /// triple for all origins or one per origin. For repeated calls use IfcPreparedGeometry.FirstHits.</summary>
    public static IfcRayHits FirstHits(this IIfcReader model, ReadOnlySpan<double> origins,
        ReadOnlySpan<double> directions, IfcRayOptions? options = null)
    {
        ArgumentNullException.ThrowIfNull(model);
        IfcRayIndex.Validate(origins, directions);
        using var geometry = model.PrepareGeometry(new()
        {
            ExpressIds = options?.Products?.ToArray(), IncludeNormals = false, IncludeBounds = false,
        });
        return geometry.FirstHits(origins, directions);
    }
}

public sealed partial class IfcPreparedGeometry
{
    private readonly object rayGate = new();
    private bool disposed;
    private IfcRayIndex? rayIndex;

    /// <summary>Cast world-space XYZ triples in metres against this preparation. One direction triple
    /// broadcasts to all origins. Builds the shared index once and releases it on disposal.</summary>
    public IfcRayHits FirstHits(ReadOnlySpan<double> origins, ReadOnlySpan<double> directions,
        IfcRayOptions? options = null)
    {
        IfcRayIndex.Validate(origins, directions);
        using var lease = AcquireRayIndex(out var index);
        return index.Cast(origins, directions, options);
    }

    // Only this owner can see the native-backed index. Dispose cannot close the handle during
    // construction, and each cast holds its own lease until the last borrowed span has been read.
    private HandleLease AcquireRayIndex(out IfcRayIndex index)
    {
        lock (rayGate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            index = rayIndex ??= new(Native.ReadDescriptor<RenderDescriptor>(
                Native.GeometryDescriptor(handle), RenderDescriptor.Version));
            return new(handle);
        }
    }
}

/// <summary>A reusable index over drawn geometry. Concurrent queries are independent.</summary>
public sealed partial class IfcRayIndex
{
    /// <summary>Combine snapshots or batches from one rendered revision. The index borrows the
    /// managed vertex and index arrays. Do not modify them while using it.</summary>
    public static IfcRayIndex Create(IEnumerable<GeometrySnapshot> snapshots)
    {
        ArgumentNullException.ThrowIfNull(snapshots);
        var instances = new List<Instance>();
        IfcGeometryRevision? source = null;
        foreach (var snapshot in snapshots)
        {
            ArgumentNullException.ThrowIfNull(snapshot);
            var revision = new IfcGeometryRevision(snapshot.OwnerGeneration, snapshot.RenderedRevision);
            source ??= revision;
            if (revision != source)
                throw new ArgumentException("Snapshots must have the same owner and rendered revision.", nameof(snapshots));
            AddInstances(instances, new Source(snapshot));
        }
        return new(instances);
    }

    /// <summary>Nearest forward, two-sided triangle intersections, including distance zero.
    /// Origins are world XYZ triples in metres. Directions are one nonzero XYZ triple or one per ray.
    /// Equal distances prefer the smaller Express ID.</summary>
    public IfcRayHits FirstHits(ReadOnlySpan<double> origins, ReadOnlySpan<double> directions,
        IfcRayOptions? options = null)
    {
        Validate(origins, directions);
        return Cast(origins, directions, options);
    }

    internal static void Validate(ReadOnlySpan<double> origins, ReadOnlySpan<double> directions)
    {
        if (origins.Length % 3 != 0)
            throw new ArgumentException("Expected XYZ triples.", nameof(origins));
        if (directions.Length != 3 && directions.Length != origins.Length)
            throw new ArgumentException("Supply one direction or one per origin.", nameof(directions));
        foreach (var value in origins)
            if (!double.IsFinite(value)) throw new ArgumentException("Origins must be finite.", nameof(origins));
        for (int i = 0; i < directions.Length; i += 3)
        {
            var d = Vec.Read(directions, i);
            if (!d.Finite || d == default)
                throw new ArgumentException("Directions must be finite and nonzero.", nameof(directions));
        }
    }

    internal IfcRayHits Cast(ReadOnlySpan<double> origins, ReadOnlySpan<double> directions, IfcRayOptions? options)
    {
        var products = options?.Products?.ToHashSet();
        var hits = new IfcRayHits(origins.Length / 3);
        var parallel = directions.Length == 3 ? Vec.Read(directions, 0).Rescale() : default;
        var parallelLength = Math.Sqrt(parallel.Dot(parallel));
        for (int i = 0; i < origins.Length; i += 3)
        {
            var origin = Vec.Read(origins, i);
            var direction = directions.Length == 3 ? parallel : Vec.Read(directions, i).Rescale();
            var length = directions.Length == 3 ? parallelLength : Math.Sqrt(direction.Dot(direction));
            var t = double.PositiveInfinity;
            var product = Nearest(origin, direction, products, ref t);
            hits.Products[i / 3] = product;
            hits.Distances[i / 3] = t * length;
            hits.Points[i] = product == 0 ? double.NaN : origin.X + direction.X * t;
            hits.Points[i + 1] = product == 0 ? double.NaN : origin.Y + direction.Y * t;
            hits.Points[i + 2] = product == 0 ? double.NaN : origin.Z + direction.Z * t;
        }
        return hits;
    }
}
