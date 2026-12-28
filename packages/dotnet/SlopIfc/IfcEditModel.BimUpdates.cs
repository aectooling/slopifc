namespace SlopIfc;

/// <summary>A straight axis of a new grid, in grid-local project length units.</summary>
public readonly record struct IfcGridAxisInput(string Tag, IfcPlanPoint Start, IfcPlanPoint End);

/// <summary>Supply the axis ID to retain an existing axis in this direction. Omit it to create one.</summary>
public readonly record struct IfcGridAxisUpdate(string Tag, IfcPlanPoint Start, IfcPlanPoint End, ulong? AxisId = null);

public sealed partial class IfcEditModel
{
    // Preserve the original CLR signature for compiled callers and method groups.
    [System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
    public IfcBimResult UpdateWall(ulong wallId, IfcPlanPoint? start, IfcPlanPoint? end,
        double? baseZ, double? thickness, double? height, ulong? expectedRevision, CancellationToken cancellationToken) =>
        UpdateWall(wallId, start, end, baseZ, thickness, height, expectedRevision, cancellationToken, joints: null);

    /// <summary>Reshape an authored wall. Omit <paramref name="joints"/> for bounded rejoining,
    /// pass <c>keep</c> to extend or shorten joined neighbours where possible, or <c>part</c> to
    /// disconnect them. Read neighbour IDs with <see cref="IfcBimResult.Ids"/>.</summary>
    public IfcBimResult UpdateWall(ulong wallId, IfcPlanPoint? start = null, IfcPlanPoint? end = null,
        double? baseZ = null, double? thickness = null, double? height = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default, string? joints = null) =>
        Command("update_wall", new()
        {
            ["wall_id"] = wallId, ["start"] = start?.Wire(), ["end"] = end?.Wire(),
            ["base_z"] = baseZ, ["thickness"] = thickness, ["height"] = height, ["joints"] = joints,
        }, null, expectedRevision, cancellationToken);

    /// <summary>Move or resize a door and its opening. The result includes <c>door_id</c>.</summary>
    public IfcBimResult UpdateHostedDoor(ulong doorId, double? offsetAlongWall = null, double? sillHeight = null,
        double? width = null, double? height = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("update_hosted_door", new()
        {
            ["door_id"] = doorId, ["offset_along_wall"] = offsetAlongWall, ["sill_height"] = sillHeight,
            ["width"] = width, ["height"] = height,
        }, null, expectedRevision, cancellationToken);

    /// <summary>Move or resize a window and its opening. The result includes <c>window_id</c>.</summary>
    public IfcBimResult UpdateHostedWindow(ulong windowId, double? offsetAlongWall = null, double? sillHeight = null,
        double? width = null, double? height = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("update_hosted_window", new()
        {
            ["window_id"] = windowId, ["offset_along_wall"] = offsetAlongWall, ["sill_height"] = sillHeight,
            ["width"] = width, ["height"] = height,
        }, null, expectedRevision, cancellationToken);

    /// <summary>Remove the wall's connections and square off the joined ends.</summary>
    public IfcBimResult UnjoinWall(ulong wallId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Bim("command", "unjoin_wall", wallId, expectedRevision, cancellationToken);

    /// <summary>Remove roof clips from the wall.</summary>
    public IfcBimResult UnclipWall(ulong wallId, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Bim("command", "unclip_wall", wallId, expectedRevision, cancellationToken);

    /// <summary>Reshape or rename a slab. Omit <paramref name="voids"/> to keep holes, or pass an empty list to remove them.</summary>
    public IfcBimResult UpdateSlab(ulong slabId, IReadOnlyList<IfcPlanPoint>? outline = null,
        IReadOnlyList<IReadOnlyList<IfcPlanPoint>>? voids = null, double? baseZ = null, double? thickness = null,
        string? name = null, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("update_slab", new()
        {
            ["slab_id"] = slabId, ["outline"] = outline is null ? null : Ring(outline),
            ["voids"] = voids?.Select(Ring).ToArray(), ["base_z"] = baseZ, ["thickness"] = thickness, ["name"] = name,
        }, null, expectedRevision, cancellationToken);

    /// <summary>Append a hole to a slab and return the slab ID.</summary>
    public IfcBimResult AddSlabVoid(ulong slabId, IReadOnlyList<IfcPlanPoint> voidRing, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("add_slab_void", new() { ["slab_id"] = slabId, ["void_ring"] = Ring(voidRing) },
            null, expectedRevision, cancellationToken);

    /// <summary>Reshape or rename a flat or mono-pitched roof.</summary>
    public IfcBimResult UpdateRoof(ulong roofId, IReadOnlyList<IfcPlanPoint>? outline = null, double? eaveZ = null,
        double? thickness = null, double? pitchRadians = null, IfcPlanPoint? slopeDirection = null, string? name = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("update_roof", new()
        {
            ["roof_id"] = roofId, ["outline"] = outline is null ? null : Ring(outline), ["eave_z"] = eaveZ,
            ["thickness"] = thickness, ["pitch_radians"] = pitchRadians, ["slope_direction"] = slopeDirection?.Wire(),
            ["name"] = name,
        }, null, expectedRevision, cancellationToken);

    /// <summary>Reshape or rename a gable roof and its two slabs.</summary>
    public IfcBimResult UpdateGableRoof(ulong roofId, IfcPlanPoint? ridgeStart = null, IfcPlanPoint? ridgeEnd = null,
        double? span = null, double? eaveZ = null, double? thickness = null, double? pitchRadians = null,
        string? name = null, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("update_gable_roof", new()
        {
            ["roof_id"] = roofId, ["ridge_start"] = ridgeStart?.Wire(), ["ridge_end"] = ridgeEnd?.Wire(),
            ["span"] = span, ["eave_z"] = eaveZ, ["thickness"] = thickness, ["pitch_radians"] = pitchRadians, ["name"] = name,
        }, null, expectedRevision, cancellationToken);

    /// <summary>Change any of a space's outline, vertical extent or names.</summary>
    public IfcBimResult UpdateSpace(ulong spaceId, IReadOnlyList<IfcPlanPoint>? outline = null, double? baseZ = null,
        double? height = null, string? name = null, string? longName = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        Command("update_space", new()
        {
            ["space_id"] = spaceId, ["outline"] = outline is null ? null : Ring(outline), ["base_z"] = baseZ,
            ["height"] = height, ["name"] = name, ["long_name"] = longName,
        }, null, expectedRevision, cancellationToken);

    /// <summary>Move or rename a building storey.</summary>
    public IfcBimResult UpdateStorey(ulong storeyId, double? elevation = null, string? name = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("update_storey", new() { ["storey_id"] = storeyId, ["elevation"] = elevation, ["name"] = name },
            null, expectedRevision, cancellationToken);

    /// <summary>Create a curtain wall with <c>curtain_wall_id</c>, <c>member_ids</c> and <c>plate_ids</c>.</summary>
    public IfcBimResult CreateCurtainWall(ulong storeyId, IfcPlanPoint start, IfcPlanPoint end, double height,
        uint columns, uint rows, double mullionWidth, double mullionDepth, double transomHeight, double panelThickness,
        string name, double baseZ = 0, double[]? frameRgba = null, double[]? glassRgba = null, ulong? ownerHistory = null,
        byte[]? randomBytes = null, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("create_curtain_wall", new()
        {
            ["storey_id"] = storeyId, ["start"] = start.Wire(), ["end"] = end.Wire(), ["base_z"] = baseZ,
            ["height"] = height, ["columns"] = columns, ["rows"] = rows, ["mullion_width"] = mullionWidth,
            ["mullion_depth"] = mullionDepth, ["transom_height"] = transomHeight, ["panel_thickness"] = panelThickness,
            ["name"] = name, ["frame_rgba"] = Rgba(frameRgba, nameof(frameRgba)),
            ["glass_rgba"] = Rgba(glassRgba, nameof(glassRgba)), ["owner_history"] = ownerHistory,
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Change a curtain wall. Newly added members and plates use <paramref name="randomBytes"/> or OS entropy.</summary>
    public IfcBimResult UpdateCurtainWall(ulong curtainWallId, IfcPlanPoint? start = null, IfcPlanPoint? end = null,
        double? baseZ = null, double? height = null, uint? columns = null, uint? rows = null, double? mullionWidth = null,
        double? mullionDepth = null, double? transomHeight = null, double? panelThickness = null, string? name = null,
        byte[]? randomBytes = null, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("update_curtain_wall", new()
        {
            ["curtain_wall_id"] = curtainWallId, ["start"] = start?.Wire(), ["end"] = end?.Wire(), ["base_z"] = baseZ,
            ["height"] = height, ["columns"] = columns, ["rows"] = rows, ["mullion_width"] = mullionWidth,
            ["mullion_depth"] = mullionDepth, ["transom_height"] = transomHeight, ["panel_thickness"] = panelThickness,
            ["name"] = name,
        }, randomBytes, expectedRevision, cancellationToken);

    private static Dictionary<string, object?> GridAxis(string tag, IfcPlanPoint start, IfcPlanPoint end, ulong? axisId = null)
    {
        Dictionary<string, object?> axis = new() { ["tag"] = tag, ["start"] = start.Wire(), ["end"] = end.Wire() };
        if (axisId.HasValue) axis["axis_id"] = axisId;
        return axis;
    }

    /// <summary>Create a grid on a site, building or storey. Returns <c>grid_id</c>, <c>u_axis_ids</c> and <c>v_axis_ids</c>.</summary>
    public IfcBimResult CreateGrid(ulong containerId, string name, IReadOnlyList<IfcGridAxisInput> uAxes,
        IReadOnlyList<IfcGridAxisInput> vAxes, double elevation = 0, ulong? ownerHistory = null, byte[]? randomBytes = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("create_grid", new()
        {
            ["container_id"] = containerId, ["name"] = name, ["elevation"] = elevation, ["owner_history"] = ownerHistory,
            ["u_axes"] = uAxes.Select(a => GridAxis(a.Tag, a.Start, a.End)).ToArray(),
            ["v_axes"] = vAxes.Select(a => GridAxis(a.Tag, a.Start, a.End)).ToArray(),
        }, randomBytes, expectedRevision, cancellationToken);

    /// <summary>Replace only the supplied axis directions. Pass an axis ID to reuse it in the replacement list.</summary>
    public IfcBimResult UpdateGrid(ulong gridId, string? name = null, double? elevation = null,
        IReadOnlyList<IfcGridAxisUpdate>? uAxes = null, IReadOnlyList<IfcGridAxisUpdate>? vAxes = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        Command("update_grid", new()
        {
            ["grid_id"] = gridId, ["name"] = name, ["elevation"] = elevation,
            ["u_axes"] = uAxes?.Select(a => GridAxis(a.Tag, a.Start, a.End, a.AxisId)).ToArray(),
            ["v_axes"] = vAxes?.Select(a => GridAxis(a.Tag, a.Start, a.End, a.AxisId)).ToArray(),
        }, null, expectedRevision, cancellationToken);
}
