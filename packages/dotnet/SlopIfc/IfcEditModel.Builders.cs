using System.Text;

namespace SlopIfc;

/// <summary>Byte codes for IfcSweptSolidColumns.ProfileKinds.</summary>
public static class IfcProfileKind
{
    public const byte Rectangle = 0, Circle = 1, IShape = 2, Polyline = 3, CircleHollow = 4, RectangleHollow = 5;
}

/// <summary>Byte codes for IfcSweptSolidColumns.SweepKinds.</summary>
public static class IfcSweepKind
{
    public const byte Extrusion = 0, Revolution = 1;
}

/// <summary>Byte codes for IfcProductColumns.Kinds.</summary>
public static class IfcProductKind
{
    public const byte Wall = 0, Beam = 1, Column = 2, Slab = 3, BuildingElementProxy = 4,
        Furniture = 5, Door = 6, Window = 7, Space = 8,
        Member = 9, Plate = 10, Footing = 11, Railing = 12, Stair = 13, StairFlight = 14,
        Covering = 15, WallStandardCase = 16, PipeSegment = 17, DuctSegment = 18,
        CableCarrierSegment = 19, CableSegment = 20, ElementAssembly = 21, Roof = 22,
        Ramp = 23, CurtainWall = 24, BuildingElementPart = 25;
}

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
    /// <summary>Spatial containers or aggregate parents, one per row.</summary>
    public ReadOnlySpan<ulong> Containers { get; init; }
    /// <summary>Concrete IfcElement classes or IfcSpace. May replace Kinds or override individual rows.</summary>
    public IReadOnlyList<string?>? TypeNames { get; init; }
    public IReadOnlyList<string?>? Tags { get; init; }
    public IReadOnlyList<string?>? ObjectTypes { get; init; }
    public IReadOnlyList<string?>? PredefinedTypes { get; init; }
    public IReadOnlyList<string?>? LongNames { get; init; }
    public IReadOnlyList<double?>? OverallHeights { get; init; }
    public IReadOnlyList<double?>? OverallWidths { get; init; }
    /// <summary>Additional IfcShapeRepresentation IDs per row, after the generated Body.</summary>
    public IReadOnlyList<IReadOnlyList<ulong>?>? ExtraRepresentations { get; init; }
    /// <summary>One live IfcProductDefinitionShape ID per row (IFC4 and IFC4X3).
    /// IDs may repeat. Omit Items, ItemOffsets and ExtraRepresentations.</summary>
    public ReadOnlySpan<ulong> Shapes { get; init; }
    public ReadOnlySpan<ulong> Items { get; init; }
    public ReadOnlySpan<ulong> ItemOffsets { get; init; }
    public IReadOnlyList<string?>? Names { get; init; }
    public byte[]? RandomBytes { get; init; }
    /// <summary>One compressed IFC GlobalId per product. Mutually exclusive with RandomBytes.</summary>
    public IReadOnlyList<string>? GlobalIds { get; init; }
}

/// <summary>A named storey with a building-local elevation in project units.</summary>
public readonly record struct IfcStorey(string Name, double Elevation);

public readonly ref struct IfcMappedItemColumns
{
    public ulong BodyContext { get; init; }
    public ReadOnlySpan<ulong> Items { get; init; }
    /// <summary>Reuse this representation map instead of creating a new map from Items.</summary>
    public ulong? RepresentationMap { get; init; }
    public IfcEditFrames Transforms { get; init; }
    public ReadOnlySpan<double> Scales { get; init; }
    public ReadOnlySpan<byte> Mirrored { get; init; }
}

public sealed partial class IfcEditModel
{
    private struct EditBuilderOptions
    {
        public EditOptions Base;
        public ulong Token;
    }

    private static unsafe EditBuilderOptions BuilderOptions(EditCancellation cancellation, ulong? expectedRevision, ulong? transaction)
    {
        var result = new EditBuilderOptions { Base = Options(cancellation, expectedRevision) };
        if (transaction is { } token)
        {
            Require(1UL << 37);
            result.Base.DescriptorSize = (uint)sizeof(EditBuilderOptions);
            result.Base.Flags = 4;
            result.Token = token;
        }
        return result;
    }

    private static (uint Flags, byte[]? Bytes) BuilderIds(int count, byte[]? randomBytes, IReadOnlyList<string>? globalIds)
    {
        if (globalIds is null) return (randomBytes is null ? 0u : 16u, randomBytes);
        Require(1UL << 38);
        if (randomBytes is not null || globalIds.Count != count)
            throw new ArgumentException("Supply one GlobalId per row and omit RandomBytes.", nameof(globalIds));
        const string alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$";
        var bytes = new byte[checked(count * 16)];
        for (int i = 0; i < count; i++)
        {
            var id = globalIds[i];
            if (id is not { Length: 22 } || id[0] is < '0' or > '3')
                throw new ArgumentException($"Invalid compressed IFC GlobalId at row {i}.", nameof(globalIds));
            UInt128 value = 0;
            foreach (var c in id)
            {
                int digit = alphabet.IndexOf(c);
                if (digit < 0) throw new ArgumentException($"Invalid compressed IFC GlobalId at row {i}.", nameof(globalIds));
                value = value << 6 | (uint)digit;
            }
            System.Buffers.Binary.BinaryPrimitives.WriteUInt128BigEndian(bytes.AsSpan(i * 16), value);
        }
        return (32, bytes);
    }

    /// <summary>Add storeys with fixed IFC GlobalIds and deterministic relationship IDs.</summary>
    public IfcMutationResult AddStoreys(ulong building, IReadOnlyList<IfcStorey> storeys, IReadOnlyList<string> globalIds,
        ulong ownerHistory = 0, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        AddStoreysCore(building, storeys, ownerHistory, null, expectedRevision, cancellationToken, null, globalIds);

    /// <summary>Adds storeys to a building. The created row IDs follow input order.</summary>
    public IfcMutationResult AddStoreys(ulong building, IReadOnlyList<IfcStorey> storeys,
        ulong ownerHistory = 0, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        AddStoreysCore(building, storeys, ownerHistory, randomBytes, expectedRevision, cancellationToken, null);

    internal unsafe IfcMutationResult AddStoreysCore(ulong building, IReadOnlyList<IfcStorey> storeys,
        ulong ownerHistory, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken, ulong? transaction, IReadOnlyList<string>? globalIds = null)
    {
        Require(1UL << 33);
        ArgumentNullException.ThrowIfNull(storeys);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var rows = storeys.Select(row => new EditStoreyRow { Name = inputs.Text(row.Name), Elevation = row.Elevation }).ToArray();
        var ids = BuilderIds(rows.Length, randomBytes, globalIds);
        var request = new EditStoreyRequest
        {
            Header = EditHeader.For<EditStoreyRequest>(), Flags = ids.Flags,
            Building = building, OwnerHistory = ownerHistory, Rows = inputs.Pin(rows), Random = inputs.Pin(ids.Bytes),
        };
        var options = BuilderOptions(cancellation, expectedRevision, transaction);
        var status = EditNative.Storeys(handle, &request, &options.Base, out var result, out var error);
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

    internal unsafe IfcMutationResult AddTriangleMeshesCore<T>(ReadOnlySpan<T> positions, ReadOnlySpan<uint> indices,
        ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets, ReadOnlySpan<byte> closed,
        ulong? expectedRevision, CancellationToken token, ulong? transaction = null) where T : unmanaged
    {
        Require(1UL << 17);
        using var lease = Lease();
        using var cancellation = new EditCancellation(token);
        var options = BuilderOptions(cancellation, expectedRevision, transaction);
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
            var status = EditNative.TriangleMeshes(handle, &columns, &options.Base, out var result, out var error);
            return Mutation(status, result, error, token, created: true);
        }
    }

    public IfcMutationResult AddSweptSolids(IfcSweptSolidColumns columns, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        AddSweptSolidsCore(columns, expectedRevision, cancellationToken, null);

    internal unsafe IfcMutationResult AddSweptSolidsCore(IfcSweptSolidColumns columns, ulong? expectedRevision,
        CancellationToken cancellationToken, ulong? transaction)
    {
        Require(1UL << 18);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = BuilderOptions(cancellation, expectedRevision, transaction);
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
            var status = EditNative.SweptSolids(handle, &native, &options.Base, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, created: true);
        }
    }

    public IfcMutationResult AddProducts(IfcProductColumns columns, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        AddProductsCore(columns, expectedRevision, cancellationToken, null);

    internal unsafe IfcMutationResult AddProductsCore(IfcProductColumns columns, ulong? expectedRevision,
        CancellationToken cancellationToken, ulong? transaction)
    {
        Require(1UL << 19);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var options = BuilderOptions(cancellation, expectedRevision, transaction);
        var frames = columns.Placements;
        var typeNames = columns.TypeNames;
        var count = columns.Kinds.IsEmpty ? typeNames?.Count ?? 0 : columns.Kinds.Length;
        var reuseShapes = !columns.Shapes.IsEmpty;
        if (reuseShapes)
        {
            Require(1UL << 41);
            if (!columns.Items.IsEmpty || !columns.ItemOffsets.IsEmpty || columns.ExtraRepresentations is not null)
                throw new ArgumentException("Shapes cannot be combined with Items, ItemOffsets or ExtraRepresentations.");
        }
        var source = reuseShapes ? columns.Shapes : columns.Items;
        var attributes = EncodeProductAttributes(columns, count);
        var codes = columns.Kinds;
        if (typeNames is not null)
        {
            var resolved = new byte[count];
            codes.CopyTo(resolved);
            for (int row = 0; row < count; row++)
            {
                if (typeNames[row] is { } name)
                    resolved[row] = name.Equals("IfcSpace", StringComparison.OrdinalIgnoreCase) ? IfcProductKind.Space : IfcProductKind.Wall;
                else if (codes.IsEmpty)
                    throw new ArgumentException($"Missing product class at row {row}.");
            }
            codes = resolved;
        }
        var ids = BuilderIds(count, columns.RandomBytes, columns.GlobalIds);
        var (names, nameOffsets, namePresent) = EncodeNames(columns.Names);
        fixed (byte* kinds = codes)
        fixed (double* positions = frames.Positions, axes = frames.Axes, refs = frames.RefDirections)
        fixed (ulong* containers = columns.Containers, items = source, offsets = columns.ItemOffsets)
        {
            var native = new EditProductColumns
            {
                Header = EditHeader.For<EditProductColumns>(), Flags = ids.Flags | (reuseShapes ? 1u << 7 : 0),
                BodyContext = columns.BodyContext, OwnerHistory = columns.OwnerHistory, Kinds = Span(kinds, codes.Length),
                Placements = Frames(frames, positions, axes, refs), Containers = Span(containers, columns.Containers.Length),
                Items = Span(items, source.Length), ItemOffsets = Span(offsets, columns.ItemOffsets.Length),
                Names = inputs.Pin(names), NameOffsets = inputs.Pin(nameOffsets), NamePresent = inputs.Pin(namePresent),
                Random = inputs.Pin(ids.Bytes),
            };
            nint result, error;
            uint status;
            if (attributes is null)
                status = EditNative.Products(handle, &native, &options.Base, out result, out error);
            else
            {
                native.Header = EditHeader.For<EditProductColumnsV2>();
                var extended = new EditProductColumnsV2 { Base = native, Attributes = inputs.Pin(attributes) };
                status = EditNative.ProductsV2(handle, &extended, &options.Base, out result, out error);
            }
            return Mutation(status, result, error, cancellationToken, created: true);
        }
    }

    public IfcMutationResult AddMappedItems(IfcMappedItemColumns columns, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        AddMappedItemsCore(columns, expectedRevision, cancellationToken, null);

    internal unsafe IfcMutationResult AddMappedItemsCore(IfcMappedItemColumns columns, ulong? expectedRevision,
        CancellationToken cancellationToken, ulong? transaction)
    {
        Require(1UL << 20);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = BuilderOptions(cancellation, expectedRevision, transaction);
        var frames = columns.Transforms;
        var source = columns.Items;
        if (columns.RepresentationMap is { } map)
        {
            Require(1UL << 39);
            if (!source.IsEmpty) throw new ArgumentException("Supply either Items or RepresentationMap.");
            source = new ulong[] { map };
        }
        fixed (ulong* items = source)
        fixed (double* positions = frames.Positions, axes = frames.Axes, refs = frames.RefDirections, scales = columns.Scales)
        fixed (byte* mirrored = columns.Mirrored)
        {
            var native = new EditMappedColumns
            {
                Header = EditHeader.For<EditMappedColumns>(), BodyContext = columns.BodyContext, Items = Span(items, source.Length),
                Transforms = Frames(frames, positions, axes, refs), Scales = Span(scales, columns.Scales.Length),
                Mirrored = Span(mirrored, columns.Mirrored.Length),
            };
            var status = EditNative.MappedItems(handle, &native, &options.Base, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, created: true);
        }
    }

    private static byte[]? EncodeProductAttributes(IfcProductColumns columns, int count)
    {
        if (columns.TypeNames is null && columns.Tags is null && columns.ObjectTypes is null &&
            columns.PredefinedTypes is null && columns.LongNames is null && columns.OverallHeights is null &&
            columns.OverallWidths is null && columns.ExtraRepresentations is null) return null;
        Require(1UL << 39);
        void Validate(int? size, string column)
        {
            if (size.HasValue && size != count) throw new ArgumentException($"Expected {count} rows.", column);
        }
        Validate(columns.TypeNames?.Count, nameof(columns.TypeNames));
        Validate(columns.Tags?.Count, nameof(columns.Tags));
        Validate(columns.ObjectTypes?.Count, nameof(columns.ObjectTypes));
        Validate(columns.PredefinedTypes?.Count, nameof(columns.PredefinedTypes));
        Validate(columns.LongNames?.Count, nameof(columns.LongNames));
        Validate(columns.OverallHeights?.Count, nameof(columns.OverallHeights));
        Validate(columns.OverallWidths?.Count, nameof(columns.OverallWidths));
        Validate(columns.ExtraRepresentations?.Count, nameof(columns.ExtraRepresentations));
        return IfcEditValue.EncodeProducts(columns, count);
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

public sealed partial class IfcEditTransaction
{
    public IfcCreatedIds AddStoreys(ulong building, IReadOnlyList<IfcStorey> storeys,
        ulong ownerHistory = 0, byte[]? randomBytes = null, IReadOnlyList<string>? globalIds = null)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                return model.AddStoreysCore(building, storeys, ownerHistory, randomBytes, null, cancellationToken, token, globalIds).CreatedIds!;
            }
            catch { Dispose(); throw; }
        }
    }

    public IfcCreatedIds AddSweptSolids(IfcSweptSolidColumns columns)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                return model.AddSweptSolidsCore(columns, null, cancellationToken, token).CreatedIds!;
            }
            catch { Dispose(); throw; }
        }
    }

    public IfcCreatedIds AddProducts(IfcProductColumns columns)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                return model.AddProductsCore(columns, null, cancellationToken, token).CreatedIds!;
            }
            catch { Dispose(); throw; }
        }
    }

    public IfcCreatedIds AddMappedItems(IfcMappedItemColumns columns)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                return model.AddMappedItemsCore(columns, null, cancellationToken, token).CreatedIds!;
            }
            catch { Dispose(); throw; }
        }
    }

    public IfcCreatedIds AddTriangleMeshes(ReadOnlySpan<float> positions, ReadOnlySpan<uint> indices,
        ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets, ReadOnlySpan<byte> closed)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                return model.AddTriangleMeshesCore(positions, indices, vertexOffsets, triangleOffsets, closed, null, cancellationToken, token).CreatedIds!;
            }
            catch { Dispose(); throw; }
        }
    }

    public IfcCreatedIds AddTriangleMeshes(ReadOnlySpan<double> positions, ReadOnlySpan<uint> indices,
        ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets, ReadOnlySpan<byte> closed)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                return model.AddTriangleMeshesCore(positions, indices, vertexOffsets, triangleOffsets, closed, null, cancellationToken, token).CreatedIds!;
            }
            catch { Dispose(); throw; }
        }
    }

    public IfcCreatedIds AddAnalyticBreps(IfcAnalyticBrepColumns columns,
        IfcBrepEncoding encoding = IfcBrepEncoding.Auto)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                return model.AddAnalyticBrepsCore(columns, encoding, null, cancellationToken, token).CreatedIds!;
            }
            catch { Dispose(); throw; }
        }
    }
}
