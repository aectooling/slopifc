using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace SlopIfc;

/// <summary>The outcome of one BIM command or query. <see cref="Output"/> is the native JSON result
/// (snake_case, as the request). <see cref="Mutation"/> is null for queries.</summary>
public sealed record IfcBimResult(JsonElement Output, IfcMutationResult? Mutation)
{
    /// <summary>An ID field of a command result, such as <c>wall_id</c>, <c>opening_id</c> or <c>id</c>.</summary>
    public ulong Id(string field = "id") => Output.GetProperty(field).GetUInt64();
}

/// <summary>A plan point in project metres.</summary>
public readonly record struct IfcPlanPoint(double X, double Y)
{
    public static implicit operator IfcPlanPoint((double X, double Y) point) => new(point.X, point.Y);
    internal double[] Wire() => [X, Y];
}

/// <summary>A triangle mesh in Z-up metres for <see cref="IfcEditModel.PlaceGeometry"/> and
/// <see cref="IfcEditModel.ReplaceProductGeometry"/>. <see cref="Positions"/> holds XYZ triples and
/// <see cref="Triangles"/> three vertex indices per triangle.</summary>
public sealed record IfcGeometryAsset(double[] Positions, uint[] Triangles)
{
    /// <summary>Marks the mesh as a closed shell (an IfcFacetedBrep body); otherwise a surface model.</summary>
    public bool Closed { get; init; } = true;
    /// <summary>Optional surface colour, RGBA in 0..1.</summary>
    public double[]? Rgba { get; init; }
}

/// <summary>Where <see cref="IfcEditModel.PlaceGeometry"/> puts a product: origin plus optional Z axis and X direction.</summary>
public sealed record IfcPlacementFrame(double[] Position, double[]? Axis = null, double[]? RefDirection = null)
{
    internal IfcEditValue Wire() => IfcEditValue.List([Vector(Position), Axis is null ? IfcEditValue.Omitted : Vector(Axis),
        RefDirection is null ? IfcEditValue.Omitted : Vector(RefDirection)]);
    private static IfcEditValue Vector(double[] v) => v.Length == 3
        ? IfcEditValue.List([IfcEditValue.Real(v[0]), IfcEditValue.Real(v[1]), IfcEditValue.Real(v[2])])
        : throw new ArgumentException("Placement vectors have three components.");
}

// Every type that a BIM request holds.
[JsonSourceGenerationOptions(DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull)]
[JsonSerializable(typeof(Dictionary<string, object?>))]
[JsonSerializable(typeof(ulong))]
[JsonSerializable(typeof(double))]
[JsonSerializable(typeof(double[][][]))]
[JsonSerializable(typeof(byte[]))]
internal sealed partial class BimJson : JsonSerializerContext;

public sealed partial class IfcEditModel
{
    /// <summary>Runs one BIM v1 authoring command or query described as JSON:
    /// <c>{"command": "create_straight_wall", "input": {...}}</c> or <c>{"query": "recognize_wall", "input": 42}</c>.
    /// Input fields are the native snake_case fields; unknown fields are refused, omitted fields take their
    /// defaults, and a missing <c>random_bytes</c> is filled from the OS. Commands are one undoable revision;
    /// <paramref name="expectedRevision"/> refuses a stale model before anything is staged.</summary>
    public unsafe IfcBimResult ExecuteBimCommand(string requestJson, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(requestJson);
        Require(1UL << 34);
        var bytes = Encoding.UTF8.GetBytes(requestJson);
        bool isCommand;
        using (var request = JsonDocument.Parse(bytes))
            isCommand = request.RootElement.ValueKind == JsonValueKind.Object && request.RootElement.TryGetProperty("command", out _);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = Options(cancellation, expectedRevision);
        nint result, error;
        uint status;
        fixed (byte* text = bytes)
            status = EditNative.BimExecute(handle, text, (ulong)bytes.Length, &options, out result, out error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error, cancellationToken);
        var view = owned.View();
        using var document = EditReads.Json(owned);
        var mutation = isCommand ? new IfcMutationResult(EditReads.CopyState(view.State), CopyChange(view.Change)) : null;
        return new(document.RootElement.Clone(), mutation);
    }

    private IfcBimResult Bim(string verb, string name, object input, ulong? expectedRevision, CancellationToken token) =>
        ExecuteBimCommand(JsonSerializer.Serialize(new() { [verb] = name, ["input"] = input }, BimJson.Default.DictionaryStringObject),
            expectedRevision, token);

    private IfcBimResult Command(string name, Dictionary<string, object?> input, byte[]? randomBytes, ulong? expectedRevision, CancellationToken token)
    {
        if (randomBytes is not null) input["random_bytes"] = randomBytes;
        return Bim("command", name, input, expectedRevision, token);
    }

    private static double[][] Ring(IReadOnlyList<IfcPlanPoint> outline) =>
        outline.Count >= 3 ? outline.Select(p => p.Wire()).ToArray() : throw new ArgumentException("An outline needs three points.", nameof(outline));

    // Every command below takes optional randomBytes: the same bytes mint the same GlobalIds; null draws them from the OS.

    /// <summary>A straight IfcWall on <paramref name="storeyId"/> from <paramref name="start"/> to <paramref name="end"/>.
    /// The result has <c>wall_id</c>. <paramref name="justification"/> is <c>center</c>, <c>left</c> or <c>right</c>.</summary>
    public IfcBimResult CreateStraightWall(ulong storeyId, IfcPlanPoint start, IfcPlanPoint end, double thickness, double height,
        string name, double baseZ = 0, string justification = "center", byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("create_straight_wall", new()
        {
            ["storey_id"] = storeyId, ["start"] = start.Wire(), ["end"] = end.Wire(), ["base_z"] = baseZ,
            ["thickness"] = thickness, ["height"] = height, ["justification"] = justification, ["name"] = name,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>A window filling a new opening in <paramref name="wallId"/>, <paramref name="offsetAlongWall"/> metres
    /// from the wall start. The result has <c>wall_id</c>, <c>opening_id</c> and <c>window_id</c>.</summary>
    public IfcBimResult PlaceHostedWindow(ulong wallId, double offsetAlongWall, double sillHeight, double width, double height,
        string name, double frameWidth = 0.05, double frameDepth = 0.08, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("place_hosted_window", Hosted(wallId, offsetAlongWall, sillHeight, width, height, name, frameWidth, frameDepth),
            randomBytes, expectedRevision, cancellationToken);

    /// <summary>A door filling a new opening in <paramref name="wallId"/>. The result's <c>window_id</c> is the door.</summary>
    public IfcBimResult PlaceHostedDoor(ulong wallId, double offsetAlongWall, double width, double height, string name,
        double sillHeight = 0, double frameWidth = 0.05, double frameDepth = 0.08, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("place_hosted_door", Hosted(wallId, offsetAlongWall, sillHeight, width, height, name, frameWidth, frameDepth),
            randomBytes, expectedRevision, cancellationToken);

    private static Dictionary<string, object?> Hosted(ulong wallId, double offset, double sill, double width, double height,
        string name, double frameWidth, double frameDepth) => new()
    {
        ["wall_id"] = wallId, ["offset_along_wall"] = offset, ["sill_height"] = sill, ["width"] = width,
        ["height"] = height, ["frame_width"] = frameWidth, ["frame_depth"] = frameDepth, ["name"] = name,
    };

    /// <summary>An IfcSlab extruded <paramref name="thickness"/> up from <paramref name="baseZ"/>. The result has <c>id</c>.</summary>
    public IfcBimResult CreateSlab(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double thickness, string name,
        double baseZ = 0, IReadOnlyList<IReadOnlyList<IfcPlanPoint>>? voids = null, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("create_slab", new()
        {
            ["storey_id"] = storeyId, ["outline"] = Ring(outline), ["voids"] = (voids ?? []).Select(Ring).ToArray(),
            ["base_z"] = baseZ, ["thickness"] = thickness, ["name"] = name,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>A flat or mono-pitched IfcRoof. The result has <c>id</c>.</summary>
    public IfcBimResult CreateRoof(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double eaveZ, double thickness,
        string name, double pitchRadians = 0, IfcPlanPoint? slopeDirection = null, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("create_roof", new()
        {
            ["storey_id"] = storeyId, ["outline"] = Ring(outline), ["eave_z"] = eaveZ, ["thickness"] = thickness,
            ["pitch_radians"] = pitchRadians, ["slope_direction"] = (slopeDirection ?? new(1, 0)).Wire(), ["name"] = name,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>A two-slab gable IfcRoof along a ridge. The result's <c>wall_id</c> is the roof and its
    /// <c>opening_id</c> and <c>window_id</c> are the two slabs.</summary>
    public IfcBimResult CreateGableRoof(ulong storeyId, IfcPlanPoint ridgeStart, IfcPlanPoint ridgeEnd, double span,
        double eaveZ, double thickness, double pitchRadians, string name, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("create_gable_roof", new()
        {
            ["storey_id"] = storeyId, ["ridge_start"] = ridgeStart.Wire(), ["ridge_end"] = ridgeEnd.Wire(), ["span"] = span,
            ["eave_z"] = eaveZ, ["thickness"] = thickness, ["pitch_radians"] = pitchRadians, ["name"] = name,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>An IfcSpace (room) aggregated by its storey. The result has <c>id</c>.</summary>
    public IfcBimResult CreateSpace(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double height, string name,
        string? longName = null, double baseZ = 0, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("create_space", new()
        {
            ["storey_id"] = storeyId, ["outline"] = Ring(outline), ["base_z"] = baseZ, ["height"] = height,
            ["name"] = name, ["long_name"] = longName,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>An IfcBuildingStorey in <paramref name="buildingId"/>. The result has <c>id</c>.</summary>
    public IfcBimResult CreateStorey(ulong buildingId, string name, double elevation, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("create_storey", new()
        {
            ["building_id"] = buildingId, ["name"] = name, ["elevation"] = elevation,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Joins two walls at a corner or tee. <paramref name="mode"/> is <c>auto</c>, <c>l_miter</c>,
    /// <c>l_butt</c> or <c>t_butt</c>.</summary>
    public IfcBimResult JoinWalls(ulong wallA, ulong wallB, string mode = "auto", byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("join_walls", new()
        {
            ["wall_a_id"] = wallA, ["wall_b_id"] = wallB, ["mode"] = mode,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Length, thickness, height, local frame and hosted opening IDs of an authored wall.</summary>
    public JsonElement RecognizeWall(ulong wallId, CancellationToken cancellationToken = default) =>
        Bim("query", "recognize_wall", wallId, null, cancellationToken).Output;

    /// <summary>The room outline enclosing <paramref name="point"/>, traced from the storey's walls
    /// (<c>outline</c>, <c>area</c>, <c>wall_ids</c>, <c>recommended_height</c>).</summary>
    public JsonElement DetectRoomBoundary(ulong storeyId, IfcPlanPoint point, CancellationToken cancellationToken = default) =>
        Bim("query", "detect_room_boundary", new Dictionary<string, object>
        {
            ["storey_id"] = storeyId, ["point"] = point.Wire(),
        }, null, cancellationToken).Output;

    /// <summary>Places a triangle mesh as a new product (an IfcBuildingElementProxy unless
    /// <paramref name="ifcClass"/> says otherwise) on <paramref name="storeyId"/>.
    /// The product ID is <c>CreatedIds.RowIds[0]</c>. <paramref name="randomBytes"/> (32 bytes) derives the
    /// product's and its containment's GlobalIds; null draws them from the OS.</summary>
    public IfcMutationResult PlaceGeometry(IfcGeometryAsset asset, ulong storeyId, string name, IfcPlacementFrame? frame = null,
        string ifcClass = "IfcBuildingElementProxy", byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        if (randomBytes is { Length: not 32 }) throw new ArgumentException("PlaceGeometry takes 32 random bytes.", nameof(randomBytes));
        var entropy = randomBytes ?? RandomNumberGenerator.GetBytes(32);
        // Mode 0 takes a list of occurrence rows; this places one.
        var row = IfcEditValue.List([
            IfcEditValue.Reference(storeyId), (frame ?? new([0, 0, 0])).Wire(), IfcEditValue.Text(ifcClass), IfcEditValue.Text(name),
            IfcEditValue.Omitted, IfcEditValue.Omitted, IfcEditValue.Omitted, IfcEditValue.Omitted,
            IfcEditValue.Binary(entropy, (ulong)entropy.Length * 8), IfcEditValue.List([]),
        ]);
        return Byog(asset, IfcEditValue.List([row]), 0, 0, expectedRevision, cancellationToken);
    }

    /// <summary>Replaces the body of one product with a triangle mesh, keeping its identity, placement
    /// and (by default) its non-body representations.</summary>
    public IfcMutationResult ReplaceProductGeometry(ulong productId, IfcGeometryAsset asset, bool preserveNonBody = true,
        bool allowVoidedProduct = false, ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        var wire = IfcEditValue.List([IfcEditValue.Reference(productId), IfcEditValue.Omitted, IfcEditValue.Omitted]);
        return Byog(asset, wire, 1, (preserveNonBody ? 8u : 0) | (allowVoidedProduct ? 16u : 0), expectedRevision, cancellationToken);
    }

    // One part, one group and one identity node: the single-mesh form of the BYOG columns.
    private unsafe IfcMutationResult Byog(IfcGeometryAsset asset, IfcEditValue meta, uint mode, uint flags,
        ulong? expectedRevision, CancellationToken token)
    {
        ArgumentNullException.ThrowIfNull(asset);
        if (asset.Positions.Length == 0 || asset.Positions.Length % 3 != 0 || asset.Triangles.Length == 0 || asset.Triangles.Length % 3 != 0)
            throw new ArgumentException("A geometry asset needs XYZ positions and whole triangles.", nameof(asset));
        if (asset.Rgba is { Length: not 4 }) throw new ArgumentException("Rgba has four components.", nameof(asset));
        Require(1UL << 35);
        var wire = meta.Encode();
        uint[] offsets = [0, 0], parts = [0], nodes = [0];
        byte[] closed = [asset.Closed ? (byte)1 : (byte)0], materialFlags = [1], mirrored = [0];
        int[] materials = [asset.Rgba is null ? -1 : 0];
        var rgba = asset.Rgba ?? [];
        ulong[] nameOffsets = asset.Rgba is null ? [0] : [0, 0], groups = [0, 1];
        double[] origin = [0, 0, 0], axis = [0, 0, 1], reference = [1, 0, 0], scale = [1, 1, 1];
        using var lease = Lease();
        using var cancellation = new EditCancellation(token);
        var options = Options(cancellation, expectedRevision);
        fixed (double* positions = asset.Positions, colours = rgba, xyz = origin, z = axis, x = reference, s = scale)
        fixed (uint* triangles = asset.Triangles, offs = offsets, prt = parts, nds = nodes)
        fixed (byte* cls = closed, mf = materialFlags, mir = mirrored, w = wire)
        fixed (int* mat = materials)
        fixed (ulong* no = nameOffsets, grp = groups)
        {
            var request = new EditByogRequest
            {
                Header = EditHeader.For<EditByogRequest>(), Mode = mode, Flags = flags, ProductsCount = 1, MapsCount = 1,
                Positions = Span(positions, asset.Positions.Length), Indices = Span(triangles, asset.Triangles.Length),
                Offsets = Span(offs, 2), Closed = Span(cls, 1), Materials = Span(mat, 1),
                Rgba = Span(colours, rgba.Length / 4), MaterialFlags = Span(mf, asset.Rgba is null ? 0 : 1),
                Names = Span(null, 0), NameOffsets = Span(no, nameOffsets.Length), Parts = Span(prt, 1),
                Groups = Span(grp, 2), Nodes = Span(nds, 1), PositionsXyz = Span(xyz, 1), Axes = Span(z, 1),
                Refs = Span(x, 1), Scales = Span(s, 1), Mirrored = Span(mir, 1), Wire = Span(w, wire.Length),
            };
            var status = EditNative.Byog(handle, &request, &options, out var result, out var error);
            return Mutation(status, result, error, token, created: true);
        }
    }
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditByogRequest
{
    public EditHeader Header;
    public uint Mode, Flags, ProductsCount, MapsCount;
    public NativeSpan Positions, Indices, Offsets, Closed, Materials, Rgba, MaterialFlags, Names, NameOffsets, Parts,
        Groups, Nodes, PositionsXyz, Axes, Refs, Scales, Mirrored, Wire;
}

internal static unsafe partial class EditNative
{
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_bim_execute")]
    internal static partial uint BimExecute(EditModelHandle model, byte* request, ulong length, EditOptions* options,
        out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_byog")]
    internal static partial uint Byog(EditModelHandle model, EditByogRequest* request, EditOptions* options,
        out nint result, out nint error);
}
