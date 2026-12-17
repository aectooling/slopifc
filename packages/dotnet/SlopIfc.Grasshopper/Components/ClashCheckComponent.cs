using System.Globalization;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;
using SlopIfc.Rhino;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One clash run: the report, both sides as live elements, a summary and warnings.</summary>
public sealed record ClashOutcome(IfcClashReport Report, ElementGoo?[] A, ElementGoo?[] B, string Summary, string[] Warnings);

/// <summary>Native BVH clash detection on a model's drawn geometry, in Rhino document units.</summary>
public sealed class ClashCheckComponent : AsyncComponent<ClashOutcome>
{
    /// <summary>The persisted switches, defaults as <see cref="IfcClashOptions"/>.</summary>
    private static readonly (string Key, string Label, string Tip, bool Default)[] Switches =
    [
        ("DetectHard", "Detect hard", "Report interpenetrations deeper than Tolerance.", true),
        ("CheckContainment", "Check containment", "Report an element wholly inside another as a hard clash.", true),
        ("IgnoreHosted", "Ignore hosted", "Skip openings, and doors and windows with the walls they fill.", true),
        ("IgnorePathConnected", "Ignore path connected", "Skip walls joined to each other (IfcRelConnectsPathElements).", true),
        ("IgnoreSameAssembly", "Ignore same assembly", "Skip parts of the same assembly (IfcRelAggregates).", true),
        ("IgnoreConnected", "Ignore connected", "Skip elements joined by IfcRelConnectsElements.", false),
        ("IgnoreNonPhysical", "Ignore non-physical", "Skip spaces, openings, annotations and other non-physical products.", true),
    ];
    private readonly bool[] switches = Switches.Select(s => s.Default).ToArray();

    public ClashCheckComponent() : base("IFC Clash Check", "IFC Clash",
        "Find hard and clearance clashes between a model's elements in the background, in Rhino document units. Right-click for what to detect and ignore.", GeometryGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("5b2e8f41-0c3d-4a76-b19e-7d4c6a2e0f93");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "clash", "collision", "interference", "clearance", "coordination"];

    public bool this[string key]
    {
        get => switches[Index(key)];
        set
        {
            var i = Index(key);
            SetOption(ref switches[i], value, Switches[i].Label);
        }
    }
    private static int Index(string key) => Array.FindIndex(Switches, s => s.Key == key) is var i and >= 0 ? i
        : throw new ArgumentOutOfRangeException(nameof(key), key, "Unknown clash option.");

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "A model with geometry (Open IFC in Full mode, New IFC, an authoring component or Apply Edits).", GH_ParamAccess.tree);
        p.AddParameter(new ElementParameter(), "Set A", "A", "Optional. Restricts side A. With Set B also unwired, every element is tested against every other. Connected but empty: no clashes. Elements of an upstream model (such as Create Walls' Walls) are found in Model by GlobalId.", GH_ParamAccess.tree);
        p[1].Optional = true;
        p.AddParameter(new ElementParameter(), "Set B", "B", "Optional. Restricts side B. With only Set A wired, Set A is tested against everything.", GH_ParamAccess.tree);
        p[2].Optional = true;
        p.AddNumberParameter("Tolerance", "Tolerance", "Penetration depth, in Rhino document units, below which touching elements are not a hard clash. Unwired: 1 mm.", GH_ParamAccess.tree);
        p[3].Optional = true;
        p.AddNumberParameter("Clearance", "Clearance", "In Rhino document units. Above 0, also reports separated pairs closer than this (clearance clashes).", GH_ParamAccess.tree, 0.0);
        p[4].Optional = true;
        p.AddTransformParameter("World from model", "World", "Optional. Wire Geometry's World output to place Points and Bounds over its rebased meshes. Unwired: true IFC world coordinates in document units.", GH_ParamAccess.tree);
        p[5].Optional = true;
        p.AddIntegerParameter("Max clashes", "Max", "The most clashes to report. Past it the result is partial.", GH_ParamAccess.tree, 10_000);
        p[6].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Element A", "A", "Side A of each clash.", GH_ParamAccess.list);
        p.AddParameter(new ElementParameter(), "Element B", "B", "Side B of each clash.", GH_ParamAccess.list);
        p.AddTextParameter("Kind", "Kind", "Hard or Clearance, per clash.", GH_ParamAccess.list);
        p.AddNumberParameter("Distance", "Distance", "Penetration depth (hard) or gap (clearance), in document units.", GH_ParamAccess.list);
        p.AddPointParameter("Points", "Points", "Contact point per clash, in document units (rebased by World when wired).", GH_ParamAccess.list);
        p.AddBoxParameter("Bounds", "Bounds", "The clash's bounding box, in document units (rebased by World when wired).", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Hard and clearance counts, the options used and whether the list is partial.", GH_ParamAccess.item);
    }

    private readonly record struct RequestKey(ModelSession Model, object? A, object? B, double Tolerance, double Clearance, uint Max, string Switches);

    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        var session = model.Value;
        session.RequireGeometry();
        var metres = Authoring.Metres(Authoring.DocumentUnits());
        ElementGoo[]? Set(int index)
        {
            // Unwired is everything; wired (even empty) restricts.
            if (Params.Input[index].SourceCount == 0 && Params.Input[index].VolatileDataCount == 0) return null;
            var items = Items<ElementGoo>(data, index).ToArray();
            EntityInputs.Validate(items);
            // Elements of another model (an upstream authoring step) are found in Model by GlobalId.
            if (items.Any(e => e.Value.Session != session && e.Value.GlobalId is not { Length: > 0 }))
                throw new ArgumentException($"{Params.Input[index].Name} holds elements of another model without a GlobalId, which cannot be found in Model.");
            return items;
        }
        var setA = Set(1);
        var setB = Set(2);
        var tolerance = 0.001 / metres;
        if (One<GH_Number>(data, 3, "Tolerance") is { } given) tolerance = given.Value;
        var clearance = One<GH_Number>(data, 4, "Clearance")?.Value ?? 0.0;
        if (!double.IsFinite(tolerance) || tolerance < 0) throw new ArgumentException("Tolerance must be zero or more.");
        if (!double.IsFinite(clearance) || clearance < 0) throw new ArgumentException("Clearance must be zero or more.");
        var transforms = Items<GH_Transform>(data, 5);
        if (transforms.Count > 1 || (Params.Input[5].SourceCount > 0 && transforms.Count == 0))
            throw new ArgumentException("Provide exactly one World from model transform when wired.");
        var world = transforms.FirstOrDefault()?.Value;
        var display = AnalyticGeometryConverter.DisplayTransform(1 / metres, world);
        var max = One<GH_Integer>(data, 6, "Max clashes")?.Value ?? 10_000;
        if (max < 1) throw new ArgumentException("Max clashes must be at least 1.");
        var options = new IfcClashOptions
        {
            DetectHard = switches[0], CheckContainment = switches[1], IgnoreHosted = switches[2], IgnorePathConnected = switches[3],
            IgnoreSameAssembly = switches[4], IgnoreConnected = switches[5], IgnoreNonPhysical = switches[6],
            HardClashTolerance = tolerance * metres, Clearance = clearance * metres, MaxClashes = (uint)max,
        };
        if (!options.DetectHard && options.Clearance <= 0)
            throw new ArgumentException("Nothing to detect: enable Detect hard in the menu, or set a positive Clearance.");
        var key = new RequestKey(session, setA is null ? null : EntityInputs.Key(setA), setB is null ? null : EntityInputs.Key(setB),
            options.HardClashTolerance, options.Clearance, options.MaxClashes, string.Concat(switches.Select(s => s ? '1' : '0')));
        Compute(key, (token, report) =>
        {
            var warnings = new List<string>();
            var a = setA is null ? null : Resolve(session, setA, "Set A", warnings, token);
            var b = setB is null ? null : Resolve(session, setB, "Set B", warnings, token);
            report("Detecting clashes");
            var outcome = Detect(session, a, b, options, token);
            return warnings.Count == 0 ? outcome : outcome with { Summary = outcome.Summary + "\n" + string.Join("\n", warnings), Warnings = [.. warnings] };
        }, outcome => Publish(data, outcome, display, metres));
    }

    /// <summary>A set's Express IDs in <paramref name="session"/>: its own elements directly, elements
    /// of another model by GlobalId. Those not found are left out with a warning.</summary>
    internal static ulong[] Resolve(ModelSession session, IReadOnlyList<ElementGoo> set, string name, List<string> warnings, CancellationToken token)
    {
        var own = set.Where(e => e.Value.Session == session).Select(e => e.Value.ExpressId);
        var foreign = set.Where(e => e.Value.Session != session).Select(e => e.Value.GlobalId!).Distinct(StringComparer.Ordinal).ToArray();
        if (foreign.Length == 0) return own.Distinct().ToArray();
        var found = session.ElementsByGlobalId(foreign, token);
        var missing = found.Count(e => e is null);
        if (missing > 0)
            warnings.Add($"{name}: {ModelText.Count(missing, "element")} of another model {(missing == 1 ? "is" : "are")} not in Model (by GlobalId) and {(missing == 1 ? "was" : "were")} left out.");
        return own.Concat(found.Where(e => e is not null).Select(e => e!.Value.ExpressId)).Distinct().ToArray();
    }

    internal static ClashOutcome Detect(ModelSession session, ulong[]? a, ulong[]? b, IfcClashOptions options, CancellationToken token)
    {
        // A set wired but empty restricts the pairs to nothing.
        var report = a is { Length: 0 } || b is { Length: 0 } ? new IfcClashReport([], false, 0, "{}") : session.DetectClashes(a, b, options, token);
        var sideA = session.ElementsOrNull(report.Clashes.Select(c => c.ElementA.ExpressId).ToArray(), token);
        var sideB = session.ElementsOrNull(report.Clashes.Select(c => c.ElementB.ExpressId).ToArray(), token);
        var hard = report.Clashes.Count(c => c.Kind == IfcClashKind.Hard);
        var soft = report.Clashes.Count - hard;
        string On(bool value) => value ? "on" : "off";
        var summary = $"Clashes: {report.Clashes.Count.ToString("N0", CultureInfo.InvariantCulture)} · hard {hard.ToString("N0", CultureInfo.InvariantCulture)} · clearance {soft.ToString("N0", CultureInfo.InvariantCulture)}" +
            (report.Partial ? $" (partial: stopped at Max {options.MaxClashes.ToString("N0", CultureInfo.InvariantCulture)})" : "") +
            $"\nTolerance: {(options.HardClashTolerance * 1000).ToString("0.###", CultureInfo.InvariantCulture)} mm · clearance: {(options.Clearance * 1000).ToString("0.###", CultureInfo.InvariantCulture)} mm" +
            $"\nSets: {(a is null ? "all" : a.Length.ToString("N0", CultureInfo.InvariantCulture))} × {(b is null ? "all" : b.Length.ToString("N0", CultureInfo.InvariantCulture))}" +
            $"\nHard {On(options.DetectHard)} · containment {On(options.CheckContainment)} · ignore hosted {On(options.IgnoreHosted)}, path connected {On(options.IgnorePathConnected)}, " +
            $"same assembly {On(options.IgnoreSameAssembly)}, connected {On(options.IgnoreConnected)}, non-physical {On(options.IgnoreNonPhysical)}" +
            $"\nModel: {session.DisplayName}";
        return new(report, sideA, sideB, summary, []);
    }

    private void Publish(IGH_DataAccess data, ClashOutcome outcome, Transform display, double metres)
    {
        var clashes = outcome.Report.Clashes;
        data.SetDataList(0, outcome.A.Select(e => e?.Duplicate()));
        data.SetDataList(1, outcome.B.Select(e => e?.Duplicate()));
        data.SetDataList(2, clashes.Select(c => c.Kind == IfcClashKind.Hard ? "Hard" : "Clearance"));
        data.SetDataList(3, clashes.Select(c => c.Distance / metres));
        Point3d Place(double[] p)
        {
            var point = new Point3d(p[0], p[1], p[2]);
            point.Transform(display);
            return point;
        }
        data.SetDataList(4, clashes.Select(c => Place(c.Point)));
        data.SetDataList(5, clashes.Select(c =>
        {
            var box = new Box(new BoundingBox(new Point3d(c.BoundsMin[0], c.BoundsMin[1], c.BoundsMin[2]), new Point3d(c.BoundsMax[0], c.BoundsMax[1], c.BoundsMax[2])));
            box.Transform(display);
            return box;
        }));
        data.SetData(6, outcome.Summary);
        foreach (var warning in outcome.Warnings) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, warning);
        if (outcome.Report.Partial) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, "The clash list is partial: raise Max clashes to see every clash.");
        Message = clashes.Count == 0 ? "No clashes" : ModelText.Count(clashes.Count, "clash", "clashes");
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        foreach (var s in Switches)
            Menu_AppendItem(menu, s.Label, (_, _) => this[s.Key] = !this[s.Key], true, this[s.Key]).ToolTipText = s.Tip;
    }

    public override bool Write(GH_IWriter writer)
    {
        for (var i = 0; i < Switches.Length; i++) writer.SetBoolean(Switches[i].Key, switches[i]);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        for (var i = 0; i < Switches.Length; i++)
            switches[i] = reader.ItemExists(Switches[i].Key) ? reader.GetBoolean(Switches[i].Key) : Switches[i].Default;
        return base.Read(reader);
    }
}
