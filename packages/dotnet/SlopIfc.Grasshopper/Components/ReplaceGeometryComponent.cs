using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>New Body geometry for existing products, keeping their GlobalIds, attributes, placement,
/// containment and property sets.</summary>
public sealed class ReplaceGeometryComponent : AuthoringComponent
{
    public ReplaceGeometryComponent() : base("Replace Geometry", "IFC Replace",
        "Replace the Body geometry of existing products with Rhino Breps or meshes in the background. GlobalIds, attributes, placement, containment and property sets are kept. The result is a new model; the input never changes.", EditGroup, GH_Exposure.secondary, seeded: false) { }
    public override Guid ComponentGuid => new("e2d95b17-0f3c-4a86-b7e4-93c1a5d8f206");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "replace", "geometry", "byog", "body"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        AddModelInput(p, "Optional. The model to change. Unconnected: the Elements' model.");
        p[0].Optional = true;
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Products whose Body to replace, aligned with Geometry: one per geometry item, or one per geometry branch (its items are joined).", GH_ParamAccess.tree);
        p.AddGeometryParameter("Geometry", "Geometry", "New shapes: Breps, extrusions, surfaces, SubDs or meshes, in Rhino document units and model coordinates. Breps are meshed.", GH_ParamAccess.tree);
        p.AddColourParameter("Color", "Color", "Optional. Surface colour per element, in Elements order; the last one repeats.", GH_ParamAccess.tree);
        p[3].Optional = true;
        p.AddTransformParameter("World", "World", "Optional. Applied to Geometry as given, before units convert: wire Geometry's World from model when the shapes were drawn from meshes moved near the origin.", GH_ParamAccess.tree);
        p[4].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "A new model with the replaced bodies.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "The replaced products on the new model, in first-appearance order. Refused elements are left out; Status says why.", GH_ParamAccess.list);
        p.AddTextParameter("Status", "Status", "Per distinct input element, in first-appearance order: replaced, or refused with the reason.", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Counts by outcome.", GH_ParamAccess.item);
    }

    private readonly record struct RequestKey(ModelSession Model, string Geometry, string Elements, string Colors, string World, global::Rhino.UnitSystem Units);

    protected override void Solve(IGH_DataAccess data)
    {
        data.GetDataTree<ElementGoo>(1, out var elementTree);
        data.GetDataTree<IGH_GeometricGoo>(2, out var geometryTree);
        if (elementTree.DataCount == 0) throw new ArgumentException("Elements is empty. Connect the products whose Body to replace.");
        var flat = GeometryAlignment.Elements(elementTree, geometryTree);
        if (flat.Count == 0) throw new ArgumentException("Geometry is empty. Connect one shape per element, or one branch per element.");
        ModelSession session;
        if (data.GetDataTree<ModelGoo>(0, out var models) && models.DataCount > 0) session = Model(data, 0);
        else
        {
            var sessions = flat.Select(e => e.Value.Session).Distinct().ToArray();
            if (sessions.Length != 1) throw new ArgumentException("Elements come from more than one model. Connect Model to choose one.");
            session = sessions[0];
            if (!session.IsAlive) throw new InvalidOperationException("The Elements' model is closed.");
        }
        // Shapes per distinct element, in first-appearance order. The UI thread only reads them for their
        // fingerprints; a cache miss hands the worker private copies, which it meshes and disposes.
        var order = new List<string>();
        var shapes = new Dictionary<string, List<GeometryBase?>>(StringComparer.Ordinal);
        var guids = new string[flat.Count];
        var fingerprints = new string[flat.Count];
        var geometry = geometryTree.AllData(false).ToArray();
        for (var i = 0; i < flat.Count; i++)
        {
            var guid = guids[i] = flat[i].Value.GlobalId is { Length: 22 } g ? g : throw new ArgumentException($"{flat[i]} has no GlobalId.");
            var shape = geometry[i] is IGH_GeometricGoo goo ? GH_Convert.ToGeometryBase(goo) : null;
            fingerprints[i] = Authoring.Fingerprint(shape);
            if (!shapes.TryGetValue(guid, out var list)) { order.Add(guid); shapes[guid] = list = []; }
            list.Add(shape);
        }
        var colors = data.GetDataTree<GH_Colour>(3, out var colorTree) ? colorTree.AllData(true).OfType<GH_Colour>().Select(c => c.Value).ToArray() : [];
        var world = Transform.Identity;
        if (data.GetDataTree<GH_Transform>(4, out var worlds) && worlds.AllData(true).OfType<GH_Transform>().ToArray() is { Length: > 0 } given)
        {
            if (given.Length != 1) throw new ArgumentException("Provide one World transform.");
            world = given[0].Value;
        }
        var units = Authoring.DocumentUnits();
        // The full pairing, not only the distinct elements: [A, A, B] and [A, B, B] differ.
        var key = new RequestKey(session, string.Join("\n", fingerprints), string.Join(",", guids),
            string.Join(",", colors.Select(c => c.ToArgb())), string.Join(",", Enumerable.Range(0, 16).Select(k => world[k / 4, k % 4].ToString("R", CultureInfo.InvariantCulture))), units);
        Compute(key, () => order.Select((guid, i) => new ReplaceSlot(guid, shapes[guid].Select(s => s?.Duplicate()).ToArray(),
                colors.Length == 0 ? null : Rgba(colors[Math.Min(i, colors.Length - 1)]))).ToArray(),
            (slots, token, report) =>
            {
                try { return Replace(session, slots, units, world, token, report); }
                finally { foreach (var shape in slots.SelectMany(s => s.Shapes)) shape?.Dispose(); }
            }, outcome =>
        {
            PublishModel(data, outcome, 3);
            data.SetDataList(1, outcome.Elements.Where(e => e is not null).Select(e => e!.Duplicate()));
            data.SetDataList(2, outcome.Status);
            var refused = outcome.Status.Count(s => s.StartsWith("refused", StringComparison.Ordinal));
            if (refused > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{ModelText.Count(refused, "element")} refused. Status says why.");
            Message = $"{outcome.Status.Length - refused:N0} replaced" + (refused > 0 ? $" · {refused:N0} refused" : "");
        });
    }

    private static double[] Rgba(System.Drawing.Color color) => [color.R / 255.0, color.G / 255.0, color.B / 255.0, color.A / 255.0];

    internal static AuthoredModel Replace(ModelSession session, IReadOnlyList<ReplaceSlot> slots, global::Rhino.UnitSystem units, Transform world,
        CancellationToken token, Action<string>? report = null)
    {
        var (bytes, (status, note)) = session.Author((copy, cancellation) =>
            Authoring.ReplaceGeometry(session, copy, slots, units, world, cancellation, report), token, report);
        var replaced = status.Count(s => s.StartsWith("replaced", StringComparison.Ordinal));
        // Only the replaced products: a refused element has nothing new to show.
        var guids = slots.Select((s, i) => status[i].StartsWith("replaced", StringComparison.Ordinal) ? s.GlobalId : null).ToArray();
        var summary = $"Replaced {replaced.ToString("N0", CultureInfo.InvariantCulture)} of {ModelText.Count(slots.Count, "body", "bodies")} " +
            $"(document units {units}).\nGlobalIds, attributes, placement, containment and property sets are kept; non-Body representations are kept.";
        return Finish(bytes, session.DerivedLabel($"{replaced} replaced"), guids, status, summary, note is null ? [] : [note], null, token, report);
    }
}
