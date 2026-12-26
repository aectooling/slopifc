using System.Text.Json;

namespace SlopIfc;

/// <summary>A snapshot of an authored element. Pass <see cref="Revision"/> to the update's
/// <c>expectedRevision</c> to reject edits if the model has changed since recognition.</summary>
public abstract class IfcBimRecognition
{
    public ulong Revision { get; }
    public JsonElement Output { get; }

    internal IfcBimRecognition(IfcBimResult result) => (Revision, Output) = (result.Revision, result.Output);

    /// <summary>Read an original native field, as on <see cref="IfcEditModel.RecognizeWall"/>.</summary>
    public JsonElement GetProperty(string name) => Output.GetProperty(name);

    private protected ulong Id(string name) => GetProperty(name).GetUInt64();
    private protected double Number(string name) => GetProperty(name).GetDouble();
    private protected bool Flag(string name) => GetProperty(name).GetBoolean();
    private protected IReadOnlyList<ulong> Ids(string name) =>
        GetProperty(name).EnumerateArray().Select(item => item.GetUInt64()).ToArray();
    private protected static IfcPlanPoint Point(JsonElement p) => new(p[0].GetDouble(), p[1].GetDouble());
    private protected static IReadOnlyList<IfcPlanPoint> Ring(JsonElement ring) => ring.EnumerateArray().Select(Point).ToArray();
}

public sealed class IfcWallDetails : IfcBimRecognition
{
    internal IfcWallDetails(IfcBimResult result) : base(result) => ConnectedWallIds = Ids("connected_wall_ids");
    public ulong WallId => Id("wall_id");
    public double StartSkew => Number("start_skew");
    public double EndSkew => Number("end_skew");
    public double SafeStartX => Number("safe_start_x");
    public double SafeEndX => Number("safe_end_x");
    public uint ClipCount => GetProperty("clip_count").GetUInt32();
    public IReadOnlyList<ulong> ConnectedWallIds { get; }
}

public abstract class IfcRecognizedOpening : IfcBimRecognition
{
    internal IfcRecognizedOpening(IfcBimResult result) : base(result) { }
    public ulong OpeningId => Id("opening_id");
    public ulong WallId => Id("wall_id");
    public double OffsetAlongWall => Number("offset_along_wall");
    public double SillHeight => Number("sill_height");
    public double Width => Number("width");
    public double Height => Number("height");
    public bool SharedRepresentation => Flag("shared_representation");
    public bool SharedPlacement => Flag("shared_placement");
}

public sealed class IfcRecognizedDoor : IfcRecognizedOpening
{
    internal IfcRecognizedDoor(IfcBimResult result) : base(result) { }
    public ulong DoorId => Id("window_id"); // v1 uses the hosted-window fields for both fills.
}

public sealed class IfcRecognizedWindow : IfcRecognizedOpening
{
    internal IfcRecognizedWindow(IfcBimResult result) : base(result) { }
    public ulong WindowId => Id("window_id");
}

public sealed class IfcRecognizedSlab : IfcBimRecognition
{
    internal IfcRecognizedSlab(IfcBimResult result) : base(result)
    {
        Outline = Ring(GetProperty("outline"));
        Voids = GetProperty("voids").EnumerateArray().Select(Ring).ToArray();
    }
    public ulong SlabId => Id("slab_id");
    public ulong StoreyId => Id("storey_id");
    public double BaseZ => Number("base_z");
    public double Thickness => Number("thickness");
    public IReadOnlyList<IfcPlanPoint> Outline { get; }
    public IReadOnlyList<IReadOnlyList<IfcPlanPoint>> Voids { get; }
    public bool SharedRepresentation => Flag("shared_representation");
    public bool SharedPlacement => Flag("shared_placement");
}

public sealed class IfcRecognizedRoof : IfcBimRecognition
{
    internal IfcRecognizedRoof(IfcBimResult result) : base(result) => Outline = Ring(GetProperty("outline"));
    public ulong RoofId => Id("roof_id");
    public ulong StoreyId => Id("storey_id");
    public double EaveZ => Number("eave_z");
    public double Thickness => Number("thickness");
    public double PitchRadians => Number("pitch_radians");
    public IfcPlanPoint SlopeDirection => Point(GetProperty("slope_direction"));
    public IReadOnlyList<IfcPlanPoint> Outline { get; }
    public bool SharedRepresentation => Flag("shared_representation");
    public bool SharedPlacement => Flag("shared_placement");
}

public sealed class IfcRecognizedGableRoof : IfcBimRecognition
{
    internal IfcRecognizedGableRoof(IfcBimResult result) : base(result) => SlabIds = Ids("slab_ids");
    public ulong RoofId => Id("roof_id");
    public ulong StoreyId => Id("storey_id");
    public IfcPlanPoint RidgeStart => Point(GetProperty("ridge_start"));
    public IfcPlanPoint RidgeEnd => Point(GetProperty("ridge_end"));
    public double Span => Number("span");
    public double EaveZ => Number("eave_z");
    public double Thickness => Number("thickness");
    public double PitchRadians => Number("pitch_radians");
    public IReadOnlyList<ulong> SlabIds { get; }
    public bool SharedPlacement => Flag("shared_placement");
}

public sealed class IfcRecognizedSpace : IfcBimRecognition
{
    internal IfcRecognizedSpace(IfcBimResult result) : base(result) => Outline = Ring(GetProperty("outline"));
    public ulong SpaceId => Id("space_id");
    public ulong StoreyId => Id("storey_id");
    public string? Name => GetProperty("name").GetString();
    public string? LongName => GetProperty("long_name").GetString();
    public double BaseZ => Number("base_z");
    public double Height => Number("height");
    public IReadOnlyList<IfcPlanPoint> Outline { get; }
    public bool SharedRepresentation => Flag("shared_representation");
    public bool SharedPlacement => Flag("shared_placement");
}

public sealed class IfcRecognizedStorey : IfcBimRecognition
{
    internal IfcRecognizedStorey(IfcBimResult result) : base(result) { }
    public ulong StoreyId => Id("storey_id");
    public ulong BuildingId => Id("building_id");
    public string? Name => GetProperty("name").GetString();
    public double Elevation => Number("elevation");
    public bool SharedPlacement => Flag("shared_placement");
}

public sealed class IfcRecognizedCurtainWall : IfcBimRecognition
{
    internal IfcRecognizedCurtainWall(IfcBimResult result) : base(result)
    {
        MemberIds = Ids("member_ids");
        PlateIds = Ids("plate_ids");
    }
    public ulong CurtainWallId => Id("curtain_wall_id");
    public ulong StoreyId => Id("storey_id");
    public IfcPlanPoint StartLocal => Point(GetProperty("start_local"));
    public IfcPlanPoint EndLocal => Point(GetProperty("end_local"));
    public double BaseZ => Number("base_z");
    public double Length => Number("length");
    public double Height => Number("height");
    public uint Columns => GetProperty("columns").GetUInt32();
    public uint Rows => GetProperty("rows").GetUInt32();
    public double MullionWidth => Number("mullion_width");
    public double MullionDepth => Number("mullion_depth");
    public double TransomHeight => Number("transom_height");
    public double PanelThickness => Number("panel_thickness");
    public IReadOnlyList<ulong> MemberIds { get; }
    public IReadOnlyList<ulong> PlateIds { get; }
    public bool SharedPlacement => Flag("shared_placement");
}

public sealed record IfcRecognizedGridAxis(ulong AxisId, string? Tag, IfcPlanPoint Start, IfcPlanPoint End);

public sealed class IfcRecognizedGrid : IfcBimRecognition
{
    internal IfcRecognizedGrid(IfcBimResult result) : base(result)
    {
        UAxes = Axes("u_axes");
        VAxes = Axes("v_axes");
    }

    private IfcRecognizedGridAxis[] Axes(string name) => GetProperty(name).EnumerateArray()
        .Select(a => new IfcRecognizedGridAxis(a.GetProperty("axis_id").GetUInt64(), a.GetProperty("tag").GetString(),
            Point(a.GetProperty("start")), Point(a.GetProperty("end")))).ToArray();

    public ulong GridId => Id("grid_id");
    public ulong ContainerId => Id("container_id");
    public string? Name => GetProperty("name").GetString();
    public double Elevation => Number("elevation");
    public IReadOnlyList<IfcRecognizedGridAxis> UAxes { get; }
    public IReadOnlyList<IfcRecognizedGridAxis> VAxes { get; }
    public bool SharedPlacement => Flag("shared_placement");
}

public sealed partial class IfcEditModel
{
    /// <summary>Read wall end skews, the safe opening interval, active clips and connected walls.</summary>
    public IfcWallDetails RecognizeWallDetails(ulong wallId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_wall_details", wallId, expectedRevision, cancellationToken));

    /// <summary>Read a door's host, opening, position and dimensions.</summary>
    public IfcRecognizedDoor RecognizeHostedDoor(ulong doorId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_hosted_door", doorId, expectedRevision, cancellationToken));

    /// <summary>Read a window's host, opening, position and dimensions.</summary>
    public IfcRecognizedWindow RecognizeHostedWindow(ulong windowId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_hosted_window", windowId, expectedRevision, cancellationToken));

    /// <summary>Read the slab outline, holes, base elevation and thickness.</summary>
    public IfcRecognizedSlab RecognizeSlab(ulong slabId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_slab", slabId, expectedRevision, cancellationToken));

    /// <summary>Read a flat or mono-pitched roof's outline, slope and dimensions.</summary>
    public IfcRecognizedRoof RecognizeRoof(ulong roofId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_roof", roofId, expectedRevision, cancellationToken));

    /// <summary>Read the ridge, dimensions and slab IDs from a gable roof or either of its slabs.</summary>
    public IfcRecognizedGableRoof RecognizeGableRoof(ulong roofId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_gable_roof", roofId, expectedRevision, cancellationToken));

    /// <summary>Read the space outline, vertical extent and names.</summary>
    public IfcRecognizedSpace RecognizeSpace(ulong spaceId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_space", spaceId, expectedRevision, cancellationToken));

    /// <summary>Read a storey's building, name and elevation.</summary>
    public IfcRecognizedStorey RecognizeStorey(ulong storeyId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_storey", storeyId, expectedRevision, cancellationToken));

    /// <summary>Read the assembly layout and part IDs from a curtain wall, member or plate.</summary>
    public IfcRecognizedCurtainWall RecognizeCurtainWall(ulong curtainWallId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_curtain_wall", curtainWallId, expectedRevision, cancellationToken));

    /// <summary>Read grid axes and IDs for use in <see cref="UpdateGrid"/>.</summary>
    public IfcRecognizedGrid RecognizeGrid(ulong gridId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        new(Bim("query", "recognize_grid", gridId, expectedRevision, cancellationToken));
}
