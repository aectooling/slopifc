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
    internal string? Command { get; init; }
    internal ulong Revision { get; init; }

    /// <summary>Read a command-specific ID such as <c>door_id</c>, <c>roof_id</c> or <c>slab1_id</c>.
    /// For commands returning a single <c>id</c>, omit the argument or use the corresponding
    /// <c>storey_id</c>, <c>slab_id</c>, <c>space_id</c>, <c>roof_id</c> or <c>wall_id</c>.
    /// The original native field names also work.</summary>
    public ulong Id(string field = "id")
    {
        // v1 returns either a single id or, for several commands, the hosted-window tuple.
        var key = (Command, field) switch
        {
            ("create_storey" or "update_storey", "storey_id") => "id",
            ("create_slab" or "update_slab" or "add_slab_void", "slab_id") => "id",
            ("create_roof" or "update_roof", "roof_id") => "id",
            ("create_space" or "update_space", "space_id") => "id",
            ("unjoin_wall" or "clip_wall_to_roof" or "unclip_wall", "wall_id") => "id",
            ("place_hosted_door" or "update_hosted_door", "door_id") => "window_id",
            ("create_gable_roof" or "update_gable_roof", "roof_id") => "wall_id",
            ("create_gable_roof" or "update_gable_roof", "slab1_id") => "opening_id",
            ("create_gable_roof" or "update_gable_roof", "slab2_id") => "window_id",
            ("join_walls", "wall_a_id") => "wall_id",
            ("join_walls", "wall_b_id") => "opening_id",
            ("join_walls", "connection_id") => "window_id",
            _ => field,
        };
        return Output.GetProperty(key).GetUInt64();
    }

    /// <summary>Read an array of IDs in result order, such as <c>ids</c> from a storey move.</summary>
    public IReadOnlyList<ulong> Ids(string field = "ids") =>
        Output.GetProperty(field).EnumerateArray().Select(item => item.GetUInt64()).ToArray();

    /// <summary>Boundary joints removed by MoveElements, in relation ID order.</summary>
    public IReadOnlyList<IfcPartedJoint> Parted() =>
        Output.GetProperty("parted").EnumerateArray().Select(item => new IfcPartedJoint(
            item.GetProperty("relation_id").GetUInt64(), item.GetProperty("moved_id").GetUInt64(),
            item.GetProperty("outside_id").GetUInt64())).ToArray();
}

/// <summary>A removed path relation and its moving and stationary endpoints.</summary>
public readonly record struct IfcPartedJoint(ulong RelationId, ulong MovedId, ulong OutsideId);

/// <summary>Slab uses supported by the shared BIM builder.</summary>
public enum IfcSlabType { Floor, Roof, Landing, BaseSlab, NotDefined }

/// <summary>A plan point in project length units.</summary>
public readonly record struct IfcPlanPoint(double X, double Y)
{
    public static implicit operator IfcPlanPoint((double X, double Y) point) => new(point.X, point.Y);
    internal double[] Wire() => [X, Y];
}

/// <summary>A triangle mesh in Z-up metres for <see cref="IfcEditModel.PlaceGeometry"/> and
/// <see cref="IfcEditModel.ReplaceProductGeometry"/> (automatically scaled to the model's project length units).
/// <see cref="Positions"/> holds XYZ triples and <see cref="Triangles"/> three vertex indices per triangle.</summary>
public sealed record IfcGeometryAsset(double[] Positions, uint[] Triangles)
{
    /// <summary>Marks the mesh as a closed solid (an <c>IfcTriangulatedFaceSet</c> with <c>Closed=.T.</c>
    /// in IFC4/IFC4X3, or an <c>IfcFacetedBrep</c> in IFC2X3); otherwise an open surface.</summary>
    public bool Closed { get; init; } = true;
    /// <summary>Optional surface colour, RGBA in 0..1.</summary>
    public double[]? Rgba { get; init; }
}

/// <summary>Where <see cref="IfcEditModel.PlaceGeometry"/> puts a product: storey-local origin in project length units,
/// plus optional unit-vector Z axis and X direction.</summary>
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
[JsonSerializable(typeof(ulong[]))]
[JsonSerializable(typeof(uint))]
[JsonSerializable(typeof(double))]
[JsonSerializable(typeof(double[][][]))]
[JsonSerializable(typeof(byte[]))]
[JsonSerializable(typeof(Dictionary<string, object?>[]))]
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
        string? command;
        using (var request = JsonDocument.Parse(bytes))
            command = request.RootElement.ValueKind == JsonValueKind.Object && request.RootElement.TryGetProperty("command", out var verb)
                && verb.ValueKind == JsonValueKind.String ? verb.GetString() : null;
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
        var mutation = command is not null ? new IfcMutationResult(EditReads.CopyState(view.State), CopyChange(view.Change)) : null;
        return new(document.RootElement.Clone(), mutation) { Command = command, Revision = view.State.Revision };
    }

    private IfcBimResult Bim(string verb, string name, object input, ulong? expectedRevision, CancellationToken token) =>
        ExecuteBimCommand(JsonSerializer.Serialize(new() { [verb] = name, ["input"] = input }, BimJson.Default.DictionaryStringObject),
            expectedRevision, token);

    private IfcBimResult Command(string name, Dictionary<string, object?> input, byte[]? randomBytes, ulong? expectedRevision, CancellationToken token)
    {
        // WhenWritingNull does not filter dictionary entries. Keep explicit zeroes and empty lists.
        foreach (var (key, value) in input)
            if (value is null) input.Remove(key);
        if (randomBytes is not null) input["random_bytes"] = randomBytes;
        return Bim("command", name, input, expectedRevision, token);
    }

    private static double[]? Rgba(double[]? value, string parameter)
    {
        if (value == null) return null;
        if (value.Length != 4 || value.Any(c => !double.IsFinite(c) || c < 0 || c > 1))
            throw new ArgumentException("RGBA needs four finite components in 0..1.", parameter);
        return value;
    }

    private static double[][] Ring(IReadOnlyList<IfcPlanPoint> outline) =>
        outline.Count >= 3 ? outline.Select(p => p.Wire()).ToArray() : throw new ArgumentException("An outline needs three points.", nameof(outline));

    // Keep pre-colour CLR signatures callable by already compiled clients.
    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateStraightWall(ulong storeyId, IfcPlanPoint start, IfcPlanPoint end, double thickness, double height,
        string name, double baseZ, string justification, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken) =>
        CreateStraightWall(storeyId, start, end, thickness, height, name, baseZ, justification, randomBytes, expectedRevision, cancellationToken, bodyRgba: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult PlaceHostedWindow(ulong wallId, double offsetAlongWall, double sillHeight, double width, double height,
        string name, double frameWidth, double frameDepth, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken) =>
        PlaceHostedWindow(wallId, offsetAlongWall, sillHeight, width, height, name, (double?)frameWidth, (double?)frameDepth, randomBytes, expectedRevision, cancellationToken, frameRgba: null);

    // Keep pre-nullable-frame CLR signatures callable by already compiled clients.
    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult PlaceHostedWindow(ulong wallId, double offsetAlongWall, double sillHeight, double width, double height,
        string name, double frameWidth, double frameDepth, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken, double[]? frameRgba, double[]? glassRgba) =>
        PlaceHostedWindow(wallId, offsetAlongWall, sillHeight, width, height, name, (double?)frameWidth, (double?)frameDepth, randomBytes, expectedRevision, cancellationToken, frameRgba, glassRgba);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult PlaceHostedDoor(ulong wallId, double offsetAlongWall, double width, double height, string name,
        double sillHeight, double frameWidth, double frameDepth, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken) =>
        PlaceHostedDoor(wallId, offsetAlongWall, width, height, name, sillHeight, (double?)frameWidth, (double?)frameDepth, randomBytes, expectedRevision, cancellationToken, frameRgba: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult PlaceHostedDoor(ulong wallId, double offsetAlongWall, double width, double height, string name,
        double sillHeight, double frameWidth, double frameDepth, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken, double[]? frameRgba, double[]? panelRgba) =>
        PlaceHostedDoor(wallId, offsetAlongWall, width, height, name, sillHeight, (double?)frameWidth, (double?)frameDepth, randomBytes, expectedRevision, cancellationToken, frameRgba, panelRgba);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateSlab(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double thickness, string name,
        double baseZ, IReadOnlyList<IReadOnlyList<IfcPlanPoint>>? voids, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken) =>
        CreateSlab(storeyId, outline, thickness, name, baseZ, voids, randomBytes, expectedRevision, cancellationToken, bodyRgba: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateRoof(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double eaveZ, double thickness,
        string name, double pitchRadians, IfcPlanPoint? slopeDirection, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken) =>
        CreateRoof(storeyId, outline, eaveZ, thickness, name, pitchRadians, slopeDirection, randomBytes, expectedRevision, cancellationToken, bodyRgba: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateGableRoof(ulong storeyId, IfcPlanPoint ridgeStart, IfcPlanPoint ridgeEnd, double span,
        double eaveZ, double thickness, double pitchRadians, string name, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken) =>
        CreateGableRoof(storeyId, ridgeStart, ridgeEnd, span, eaveZ, thickness, pitchRadians, name, randomBytes, expectedRevision, cancellationToken, bodyRgba: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateSpace(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double height, string name,
        string? longName, double baseZ, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken) =>
        CreateSpace(storeyId, outline, height, name, longName, baseZ, randomBytes, expectedRevision, cancellationToken, bodyRgba: null);

    // Keep the CLR signatures from before bodyStyleName was added.
    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateStraightWall(ulong storeyId, IfcPlanPoint start, IfcPlanPoint end, double thickness, double height,
        string name, double baseZ, string justification, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken, double[]? bodyRgba) =>
        CreateStraightWall(storeyId, start, end, thickness, height, name, baseZ, justification, randomBytes, expectedRevision,
            cancellationToken, bodyRgba, bodyStyleName: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateSlab(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double thickness, string name,
        double baseZ, IReadOnlyList<IReadOnlyList<IfcPlanPoint>>? voids, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken, double[]? bodyRgba, IfcSlabType predefinedType) =>
        CreateSlab(storeyId, outline, thickness, name, baseZ, voids, randomBytes, expectedRevision, cancellationToken,
            bodyRgba, predefinedType, bodyStyleName: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateRoof(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double eaveZ, double thickness,
        string name, double pitchRadians, IfcPlanPoint? slopeDirection, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken, double[]? bodyRgba) =>
        CreateRoof(storeyId, outline, eaveZ, thickness, name, pitchRadians, slopeDirection, randomBytes, expectedRevision,
            cancellationToken, bodyRgba, bodyStyleName: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateGableRoof(ulong storeyId, IfcPlanPoint ridgeStart, IfcPlanPoint ridgeEnd, double span,
        double eaveZ, double thickness, double pitchRadians, string name, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken, double[]? bodyRgba) =>
        CreateGableRoof(storeyId, ridgeStart, ridgeEnd, span, eaveZ, thickness, pitchRadians, name, randomBytes,
            expectedRevision, cancellationToken, bodyRgba, bodyStyleName: null);

    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult CreateSpace(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double height, string name,
        string? longName, double baseZ, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken, double[]? bodyRgba) =>
        CreateSpace(storeyId, outline, height, name, longName, baseZ, randomBytes, expectedRevision, cancellationToken,
            bodyRgba, bodyStyleName: null);

    // Optional randomBytes derive reproducible GlobalIds. Omit them to draw entropy from the OS.

    /// <summary>A straight IfcWall on <paramref name="storeyId"/> from <paramref name="start"/> to <paramref name="end"/>
    /// in project length units. The result has <c>wall_id</c>. <paramref name="justification"/> is <c>center</c>, <c>left</c> or <c>right</c>.
    /// Supply <paramref name="bodyStyleName"/> with <paramref name="bodyRgba"/> to name the surface style.</summary>
    public IfcBimResult CreateStraightWall(ulong storeyId, IfcPlanPoint start, IfcPlanPoint end, double thickness, double height,
        string name, double baseZ = 0, string justification = "center", byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default, double[]? bodyRgba = null, string? bodyStyleName = null) =>
        Command("create_straight_wall", new()
        {
            ["storey_id"] = storeyId, ["start"] = start.Wire(), ["end"] = end.Wire(), ["base_z"] = baseZ,
            ["thickness"] = thickness, ["height"] = height, ["justification"] = justification, ["name"] = name,
            ["body_rgba"] = Rgba(bodyRgba, nameof(bodyRgba)), ["body_style_name"] = bodyStyleName,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>A window filling a new opening in <paramref name="wallId"/>, <paramref name="offsetAlongWall"/> project length units
    /// from the wall start. All linear dimensions use project length units; omitting <paramref name="frameWidth"/> or
    /// <paramref name="frameDepth"/> defaults to 0.05 m and 0.08 m converted to project length units.
    /// The result has <c>wall_id</c>, <c>opening_id</c> and <c>window_id</c>.</summary>
    public IfcBimResult PlaceHostedWindow(ulong wallId, double offsetAlongWall, double sillHeight, double width, double height,
        string name, double? frameWidth = null, double? frameDepth = null, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default, double[]? frameRgba = null, double[]? glassRgba = null) =>
        PlaceHostedOpening("place_hosted_window", wallId, offsetAlongWall, sillHeight, width, height, name,
            frameWidth, frameDepth, frameRgba, "glass_rgba", glassRgba, randomBytes, expectedRevision, cancellationToken);

    /// <summary>A door filling a new opening in <paramref name="wallId"/>, <paramref name="offsetAlongWall"/> project length units
    /// from the wall start. All linear dimensions use project length units; omitting <paramref name="frameWidth"/> or
    /// <paramref name="frameDepth"/> defaults to 0.05 m and 0.08 m converted to project length units.
    /// The result has <c>door_id</c>.</summary>
    public IfcBimResult PlaceHostedDoor(ulong wallId, double offsetAlongWall, double width, double height, string name,
        double sillHeight = 0, double? frameWidth = null, double? frameDepth = null, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default, double[]? frameRgba = null, double[]? panelRgba = null) =>
        PlaceHostedOpening("place_hosted_door", wallId, offsetAlongWall, sillHeight, width, height, name,
            frameWidth, frameDepth, frameRgba, "panel_rgba", panelRgba, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Test hook invoked between resolving unit-scaled frame defaults and executing the hosted opening command.</summary>
    [ThreadStatic] internal static Action? HostedFrameResolvedProbe;

    private IfcBimResult PlaceHostedOpening(string commandName, ulong wallId, double offsetAlongWall, double sillHeight,
        double width, double height, string name, double? frameWidth, double? frameDepth,
        double[]? frameRgba, string fillKey, double[]? fillRgba, byte[]? randomBytes, ulong? expectedRevision,
        CancellationToken cancellationToken)
    {
        if (frameWidth is { } explicitW && frameDepth is { } explicitD)
        {
            return Command(commandName, Hosted(wallId, offsetAlongWall, sillHeight, width, height, name,
                explicitW, explicitD, frameRgba, fillKey, fillRgba),
                randomBytes, expectedRevision, cancellationToken);
        }

        // Bind unit resolution and placement to the same revision so a concurrent unit/wall edit
        // cannot race with the defaulted frame dimensions. Retry when the caller did not pin a revision.
        var maxAttempts = expectedRevision.HasValue ? 1 : 3;
        for (var attempt = 0; attempt < maxAttempts; attempt++)
        {
            var pinRevision = expectedRevision ?? GetRevision();
            try
            {
                var storeyId = Bim("query", "recognize_wall", wallId, pinRevision, cancellationToken).Output
                    .GetProperty("storey_id").GetUInt64();
                var metresPerUnit = Bim("query", "resolve", storeyId, pinRevision, cancellationToken).Output
                    .GetProperty("metres_per_unit").GetDouble();
                if (!double.IsFinite(metresPerUnit) || metresPerUnit <= 0)
                    throw new IfcEditException(IfcEditErrorCode.InvalidUnits, "Project length unit must have a positive finite metre conversion factor.");
                var unitsPerMetre = 1.0 / metresPerUnit;
                var fw = frameWidth ?? 0.05 * unitsPerMetre;
                var fd = frameDepth ?? 0.08 * unitsPerMetre;
                HostedFrameResolvedProbe?.Invoke();
                return Command(commandName, Hosted(wallId, offsetAlongWall, sillHeight, width, height, name,
                    fw, fd, frameRgba, fillKey, fillRgba),
                    randomBytes, pinRevision, cancellationToken);
            }
            catch (IfcStaleRevisionException) when (!expectedRevision.HasValue && attempt + 1 < maxAttempts)
            {
                // Re-resolve units at the newer committed revision.
            }
        }
        throw new IfcStaleRevisionException("The edit revision changed while resolving hosted opening frame defaults.", null);
    }

    private static Dictionary<string, object?> Hosted(ulong wallId, double offset, double sill, double width, double height,
        string name, double frameWidth, double frameDepth, double[]? frameRgba, string fillKey, double[]? fillRgba) => new()
    {
        ["frame_rgba"] = Rgba(frameRgba, nameof(frameRgba)), [fillKey] = Rgba(fillRgba, fillKey),
        ["wall_id"] = wallId, ["offset_along_wall"] = offset, ["sill_height"] = sill, ["width"] = width,
        ["height"] = height, ["frame_width"] = frameWidth, ["frame_depth"] = frameDepth, ["name"] = name,
    };

    /// <summary>An IfcSlab extruded <paramref name="thickness"/> up from <paramref name="baseZ"/>. Read its ID with
    /// <c>Id()</c> or <c>Id("slab_id")</c>. A named body style requires <paramref name="bodyRgba"/>.</summary>
    public IfcBimResult CreateSlab(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double thickness, string name,
        double baseZ = 0, IReadOnlyList<IReadOnlyList<IfcPlanPoint>>? voids = null, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default, double[]? bodyRgba = null, IfcSlabType predefinedType = IfcSlabType.Floor,
        string? bodyStyleName = null) =>
        Command("create_slab", new()
        {
            ["storey_id"] = storeyId, ["outline"] = Ring(outline), ["voids"] = (voids ?? []).Select(Ring).ToArray(),
            ["base_z"] = baseZ, ["thickness"] = thickness, ["name"] = name,
            ["predefined_type"] = predefinedType.ToString().ToUpperInvariant(),
            ["body_rgba"] = Rgba(bodyRgba, nameof(bodyRgba)), ["body_style_name"] = bodyStyleName,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>A flat or mono-pitched IfcRoof. Read its ID with <c>Id()</c> or <c>Id("roof_id")</c>.
    /// A named body style requires <paramref name="bodyRgba"/>.</summary>
    public IfcBimResult CreateRoof(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double eaveZ, double thickness,
        string name, double pitchRadians = 0, IfcPlanPoint? slopeDirection = null, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default, double[]? bodyRgba = null, string? bodyStyleName = null) =>
        Command("create_roof", new()
        {
            ["storey_id"] = storeyId, ["outline"] = Ring(outline), ["eave_z"] = eaveZ, ["thickness"] = thickness,
            ["pitch_radians"] = pitchRadians, ["slope_direction"] = (slopeDirection ?? new(1, 0)).Wire(), ["name"] = name,
            ["body_rgba"] = Rgba(bodyRgba, nameof(bodyRgba)), ["body_style_name"] = bodyStyleName,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>A two-slab gable IfcRoof along a ridge. The result has <c>roof_id</c>,
    /// <c>slab1_id</c> and <c>slab2_id</c>. A named body style requires <paramref name="bodyRgba"/>.</summary>
    public IfcBimResult CreateGableRoof(ulong storeyId, IfcPlanPoint ridgeStart, IfcPlanPoint ridgeEnd, double span,
        double eaveZ, double thickness, double pitchRadians, string name, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default, double[]? bodyRgba = null, string? bodyStyleName = null) =>
        Command("create_gable_roof", new()
        {
            ["storey_id"] = storeyId, ["ridge_start"] = ridgeStart.Wire(), ["ridge_end"] = ridgeEnd.Wire(), ["span"] = span,
            ["eave_z"] = eaveZ, ["thickness"] = thickness, ["pitch_radians"] = pitchRadians, ["name"] = name,
            ["body_rgba"] = Rgba(bodyRgba, nameof(bodyRgba)), ["body_style_name"] = bodyStyleName,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Clip the top of a wall to the underside of a roof.</summary>
    public IfcBimResult ClipWallToRoof(ulong wallId, ulong roofId, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("clip_wall_to_roof", new() { ["wall_id"] = wallId, ["roof_id"] = roofId },
            null, expectedRevision, cancellationToken);

    /// <summary>An IfcSpace (room) aggregated by its storey. Read its ID with <c>Id()</c> or <c>Id("space_id")</c>.
    /// A named body style requires <paramref name="bodyRgba"/>.</summary>
    public IfcBimResult CreateSpace(ulong storeyId, IReadOnlyList<IfcPlanPoint> outline, double height, string name,
        string? longName = null, double baseZ = 0, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default, double[]? bodyRgba = null, string? bodyStyleName = null) =>
        Command("create_space", new()
        {
            ["storey_id"] = storeyId, ["outline"] = Ring(outline), ["base_z"] = baseZ, ["height"] = height,
            ["name"] = name, ["long_name"] = longName,
            ["body_rgba"] = Rgba(bodyRgba, nameof(bodyRgba)), ["body_style_name"] = bodyStyleName,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>An IfcBuildingStorey in <paramref name="buildingId"/>. Read its ID with <c>Id()</c> or <c>Id("storey_id")</c>.</summary>
    public IfcBimResult CreateStorey(ulong buildingId, string name, double elevation, byte[]? randomBytes = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("create_storey", new()
        {
            ["building_id"] = buildingId, ["name"] = name, ["elevation"] = elevation,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Reassign directly contained elements and their owned parts and openings.
    /// Keep world placement (<c>place</c>) or height above the storey (<c>height</c>).
    /// <c>Ids()</c> returns only the requested elements in input order.</summary>
    public IfcBimResult MoveToStorey(IReadOnlyList<ulong> ids, ulong storeyId, string keep = "place",
        byte[]? randomBytes = null, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("move_to_storey", new()
        {
            ["ids"] = ids.ToArray(), ["storey_id"] = storeyId, ["keep"] = keep,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Assign elements to a spatial container while preserving world placement.</summary>
    public IfcBimResult SetContainer(IReadOnlyList<ulong> ids, ulong containerId, byte[]? randomBytes = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("set_container", new()
        {
            ["ids"] = ids.ToArray(), ["container_id"] = containerId,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Assign a matching product type and refresh mapped occurrence shapes.</summary>
    public IfcBimResult SetType(IReadOnlyList<ulong> ids, ulong typeId, byte[]? randomBytes = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("set_type", new()
        {
            ["ids"] = ids.ToArray(), ["type_id"] = typeId,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Replace direct material associations of elements or element types.</summary>
    public IfcBimResult SetMaterial(IReadOnlyList<ulong> ids, ulong materialId, byte[]? randomBytes = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("set_material", new()
        {
            ["ids"] = ids.ToArray(), ["material_id"] = materialId,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Translate roots and owned dependents in world axes and project units.
    /// Internal joints and both end cuts survive. See <see cref="IfcBimResult.Parted"/> for removed joints.</summary>
    public IfcBimResult MoveElements(IReadOnlyList<ulong> ids, (double X, double Y, double Z) by,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("move_elements", new()
        {
            ["ids"] = ids.ToArray(), ["by"] = new[] { by.X, by.Y, by.Z },
        }, null, expectedRevision, cancellationToken);

    /// <summary>Joins two walls at a corner or tee. <paramref name="mode"/> is <c>auto</c>, <c>l_miter</c>,
    /// <c>l_butt</c> or <c>t_butt</c>. The result has <c>wall_a_id</c>, <c>wall_b_id</c> and <c>connection_id</c>.</summary>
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

    /// <summary>Places a triangle mesh (<paramref name="asset"/> in Z-up metres, automatically scaled to project length units)
    /// as a new product (an IfcBuildingElementProxy unless <paramref name="ifcClass"/> says otherwise) on <paramref name="storeyId"/>.
    /// <paramref name="frame"/> positions the product in storey-local project length units.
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
