using System.Text;

namespace SlopIfc;

/// <summary>Flat XYZ position and optional orientation columns. Each axis column contains one XYZ triple per frame.</summary>
public readonly ref struct IfcEditFrames(ReadOnlySpan<double> positions, ReadOnlySpan<double> axes = default,
    ReadOnlySpan<double> refDirections = default)
{
    public ReadOnlySpan<double> Positions { get; } = positions;
    public ReadOnlySpan<double> Axes { get; } = axes;
    public ReadOnlySpan<double> RefDirections { get; } = refDirections;
}

public readonly ref struct IfcSweptSolidColumns
{
    public ReadOnlySpan<byte> ProfileKinds { get; init; }
    public ReadOnlySpan<double> ProfileParameters { get; init; }
    public IfcEditFrames Placements { get; init; }
    public ReadOnlySpan<byte> SweepKinds { get; init; }
    public ReadOnlySpan<double> Directions { get; init; }
    public ReadOnlySpan<double> AxisOrigins { get; init; }
    public ReadOnlySpan<double> DepthsOrAngles { get; init; }
    public ReadOnlySpan<double> RingPoints { get; init; }
    public ReadOnlySpan<ulong> RingOffsets { get; init; }
    public ReadOnlySpan<ulong> ProfileRingOffsets { get; init; }
}

public readonly ref struct IfcProductColumns
{
    public ulong BodyContext { get; init; }
    public ulong OwnerHistory { get; init; }
    /// <summary>Product kind codes, including 8 for IfcSpace.</summary>
    public ReadOnlySpan<byte> Kinds { get; init; }
    public IfcEditFrames Placements { get; init; }
    public ReadOnlySpan<ulong> Containers { get; init; }
    public ReadOnlySpan<ulong> Items { get; init; }
    public ReadOnlySpan<ulong> ItemOffsets { get; init; }
    public IReadOnlyList<string?>? Names { get; init; }
    public byte[]? RandomBytes { get; init; }
}

/// <summary>A named storey with a building-local elevation in project units.</summary>
public readonly record struct IfcStorey(string Name, double Elevation);

public readonly ref struct IfcMappedItemColumns
{
    public ulong BodyContext { get; init; }
    public ReadOnlySpan<ulong> Items { get; init; }
    public IfcEditFrames Transforms { get; init; }
    public ReadOnlySpan<double> Scales { get; init; }
    public ReadOnlySpan<byte> Mirrored { get; init; }
}

public sealed partial class IfcEditModel
{
    /// <summary>Adds storeys to a building. The created row IDs follow input order.</summary>
    public unsafe IfcMutationResult AddStoreys(ulong building, IReadOnlyList<IfcStorey> storeys,
        ulong ownerHistory = 0, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 33);
        ArgumentNullException.ThrowIfNull(storeys);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var rows = storeys.Select(row => new EditStoreyRow { Name = inputs.Text(row.Name), Elevation = row.Elevation }).ToArray();
        var request = new EditStoreyRequest
        {
            Header = EditHeader.For<EditStoreyRequest>(), Flags = randomBytes is null ? 0u : 16u,
            Building = building, OwnerHistory = ownerHistory, Rows = inputs.Pin(rows), Random = inputs.Pin(randomBytes),
        };
        var options = Options(cancellation, expectedRevision);
        var status = EditNative.Storeys(handle, &request, &options, out var result, out var error);
        return Mutation(status, result, error, cancellationToken, created: true);
    }

    /// <summary>Appends one item per mesh. Positions are flat XYZ triples and indices are mesh-local triangles.</summary>
    public IfcMutationResult AddTriangleMeshes(ReadOnlySpan<float> positions, ReadOnlySpan<uint> indices,
        ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets, ReadOnlySpan<byte> closed,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        AddTriangleMeshesCore(positions, indices, vertexOffsets, triangleOffsets, closed, expectedRevision, cancellationToken);

    /// <inheritdoc cref="AddTriangleMeshes(ReadOnlySpan{float},ReadOnlySpan{uint},ReadOnlySpan{ulong},ReadOnlySpan{ulong},ReadOnlySpan{byte},ulong?,CancellationToken)"/>
    public IfcMutationResult AddTriangleMeshes(ReadOnlySpan<double> positions, ReadOnlySpan<uint> indices,
        ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets, ReadOnlySpan<byte> closed,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        AddTriangleMeshesCore(positions, indices, vertexOffsets, triangleOffsets, closed, expectedRevision, cancellationToken);

    private unsafe IfcMutationResult AddTriangleMeshesCore<T>(ReadOnlySpan<T> positions, ReadOnlySpan<uint> indices,
        ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets, ReadOnlySpan<byte> closed,
        ulong? expectedRevision, CancellationToken token) where T : unmanaged
    {
        Require(1UL << 17);
        using var lease = Lease();
        using var cancellation = new EditCancellation(token);
        var options = Options(cancellation, expectedRevision);
        fixed (T* xyz = positions)
        fixed (uint* triangles = indices)
        fixed (ulong* verticesByMesh = vertexOffsets, trianglesByMesh = triangleOffsets)
        fixed (byte* closedMeshes = closed)
        {
            var columns = new EditMeshColumns
            {
                Header = EditHeader.For<EditMeshColumns>(), Positions = (nint)xyz, PositionWidth = (uint)sizeof(T),
                VertexCount = (ulong)VectorCount(positions.Length, 3, nameof(positions)),
                Indices = Span(triangles, VectorCount(indices.Length, 3, nameof(indices))),
                VertexOffsets = Span(verticesByMesh, vertexOffsets.Length), TriangleOffsets = Span(trianglesByMesh, triangleOffsets.Length),
                Closed = Span(closedMeshes, closed.Length),
            };
            var status = EditNative.TriangleMeshes(handle, &columns, &options, out var result, out var error);
            return Mutation(status, result, error, token, created: true);
        }
    }

    public unsafe IfcMutationResult AddSweptSolids(IfcSweptSolidColumns columns, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 18);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = Options(cancellation, expectedRevision);
        var frames = columns.Placements;
        fixed (byte* profiles = columns.ProfileKinds, sweeps = columns.SweepKinds)
        fixed (double* parameters = columns.ProfileParameters, positions = frames.Positions, axes = frames.Axes, refs = frames.RefDirections)
        fixed (double* directions = columns.Directions, origins = columns.AxisOrigins, depths = columns.DepthsOrAngles, rings = columns.RingPoints)
        fixed (ulong* ringOffsets = columns.RingOffsets, profileOffsets = columns.ProfileRingOffsets)
        {
            var native = new EditSweepColumns
            {
                Header = EditHeader.For<EditSweepColumns>(), ProfileKinds = Span(profiles, columns.ProfileKinds.Length),
                ProfileParameters = Span(parameters, VectorCount(columns.ProfileParameters.Length, 4, nameof(columns.ProfileParameters))),
                Placements = Frames(frames, positions, axes, refs), SweepKinds = Span(sweeps, columns.SweepKinds.Length),
                Directions = Span(directions, VectorCount(columns.Directions.Length, 3, nameof(columns.Directions))),
                AxisOrigins = Span(origins, VectorCount(columns.AxisOrigins.Length, 3, nameof(columns.AxisOrigins))),
                DepthsOrAngles = Span(depths, columns.DepthsOrAngles.Length),
                RingPoints = Span(rings, VectorCount(columns.RingPoints.Length, 2, nameof(columns.RingPoints))),
                RingOffsets = Span(ringOffsets, columns.RingOffsets.Length), ProfileRingOffsets = Span(profileOffsets, columns.ProfileRingOffsets.Length),
            };
            var status = EditNative.SweptSolids(handle, &native, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, created: true);
        }
    }

    public unsafe IfcMutationResult AddProducts(IfcProductColumns columns, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 19);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var options = Options(cancellation, expectedRevision);
        var frames = columns.Placements;
        var (names, nameOffsets, namePresent) = EncodeNames(columns.Names);
        fixed (byte* kinds = columns.Kinds)
        fixed (double* positions = frames.Positions, axes = frames.Axes, refs = frames.RefDirections)
        fixed (ulong* containers = columns.Containers, items = columns.Items, offsets = columns.ItemOffsets)
        {
            var native = new EditProductColumns
            {
                Header = EditHeader.For<EditProductColumns>(), Flags = columns.RandomBytes is null ? 0u : 16u,
                BodyContext = columns.BodyContext, OwnerHistory = columns.OwnerHistory, Kinds = Span(kinds, columns.Kinds.Length),
                Placements = Frames(frames, positions, axes, refs), Containers = Span(containers, columns.Containers.Length),
                Items = Span(items, columns.Items.Length), ItemOffsets = Span(offsets, columns.ItemOffsets.Length),
                Names = inputs.Pin(names), NameOffsets = inputs.Pin(nameOffsets), NamePresent = inputs.Pin(namePresent),
                Random = inputs.Pin(columns.RandomBytes),
            };
            var status = EditNative.Products(handle, &native, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, created: true);
        }
    }

    public unsafe IfcMutationResult AddMappedItems(IfcMappedItemColumns columns, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 20);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = Options(cancellation, expectedRevision);
        var frames = columns.Transforms;
        fixed (ulong* items = columns.Items)
        fixed (double* positions = frames.Positions, axes = frames.Axes, refs = frames.RefDirections, scales = columns.Scales)
        fixed (byte* mirrored = columns.Mirrored)
        {
            var native = new EditMappedColumns
            {
                Header = EditHeader.For<EditMappedColumns>(), BodyContext = columns.BodyContext, Items = Span(items, columns.Items.Length),
                Transforms = Frames(frames, positions, axes, refs), Scales = Span(scales, columns.Scales.Length),
                Mirrored = Span(mirrored, columns.Mirrored.Length),
            };
            var status = EditNative.MappedItems(handle, &native, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, created: true);
        }
    }

    private static (byte[] Bytes, ulong[] Offsets, byte[] Present) EncodeNames(IReadOnlyList<string?>? names)
    {
        if (names is null) return ([], [], []);
        using var bytes = new MemoryStream();
        var offsets = new ulong[names.Count + 1];
        var present = new byte[names.Count];
        for (var i = 0; i < names.Count; i++)
        {
            if (names[i] is { } name)
            {
                bytes.Write(Encoding.UTF8.GetBytes(name));
                present[i] = 1;
            }
            offsets[i + 1] = (ulong)bytes.Length;
        }
        return (bytes.ToArray(), offsets, present);
    }

    private static unsafe EditFrames Frames(IfcEditFrames frames, double* positions, double* axes, double* refs) => new()
    {
        Positions = Span(positions, VectorCount(frames.Positions.Length, 3, nameof(frames.Positions))),
        Axes = Span(axes, VectorCount(frames.Axes.Length, 3, nameof(frames.Axes))),
        RefDirections = Span(refs, VectorCount(frames.RefDirections.Length, 3, nameof(frames.RefDirections))),
    };

    private static int VectorCount(int length, int width, string column) =>
        length % width == 0 ? length / width : throw new ArgumentException($"Column length must be a multiple of {width}.", column);
}
