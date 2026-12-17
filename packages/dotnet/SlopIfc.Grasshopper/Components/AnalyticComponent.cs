using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Parameters;
using Grasshopper.Kernel.Types;
using Rhino;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;
using SlopIfc.Rhino;
using System.Windows.Forms;

namespace SlopIfc.Grasshopper.Components;

public sealed record AnalyticElementResult(ElementGoo Element, BakeMetadata Metadata, IReadOnlyList<RhinoAnalyticRecord> Records, string Status);
public sealed record AnalyticResult(IReadOnlyList<AnalyticElementResult> Elements, Transform World);

public sealed class AnalyticComponent : AsyncComponent<AnalyticResult>, IGH_BakeAwareObject
{
    public AnalyticComponent() : base("IFC Analytic", "IFC Analytic", "Exact axes, outlines, prisms, placements, boxes and grid axes without meshing. Source and Status always explain the chosen candidates. Ordinary Bake restores true IFC world placement.", GeometryGroup) { }
    public override Guid ComponentGuid => new("0d870296-8036-4ca3-98d0-c3b44f710adc");
    internal Action<int>? AnalyticSliceCompleted { get; set; }
    private AnalyticElementResult[]? bakeElements;
    private Transform bakeWorld = Transform.Identity;

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Elements from one live model. Connected empty selects none; duplicates and paths survive.", GH_ParamAccess.tree); p[0].Optional = true;
        p.AddParameter(new ModelParameter(), "Model", "Model", "Optional with Elements; Model alone selects all products, including spaces and products with no record.", GH_ParamAccess.tree); p[1].Optional = true;
        p.AddTextParameter("Kind", "Kind", "Auto, Axis, Outline, Prism/Volume, Placement, Box or Grid. Right-click for a saved default.", GH_ParamAccess.tree, "Auto");
        p.AddTextParameter("Source", "Source", "Prefer authored, Authored only or Derived only. Prefer authored chooses a source with complete candidates per element/kind, keeping every candidate of that source.", GH_ParamAccess.tree, "Prefer authored");
        p.AddTransformParameter("World from model", "World", "Wire Geometry's World from model to overlay its rebased meshes. Unwired uses true IFC world coordinates. Ordinary Bake restores world placement.", GH_ParamAccess.tree); p[4].Optional = true;
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        const string alignment = "Input path plus element index, one branch per element; empty when no record. Every record has at least one slot. Outline loops occupy consecutive slots, outer then holes; measurements/Brep/Plane occupy its first slot. All outputs share slots.";
        p.AddParameter(new ElementParameter(), "Elements", "Elements", alignment, GH_ParamAccess.tree);
        p.AddCurveParameter("Curves", "Curves", "Exact curves; outline/prism loops include holes. " + alignment, GH_ParamAccess.tree);
        p.AddBrepParameter("Breps", "Breps", "Planar outlines, closed prisms, verified polyhedral rooms and boxes. Measurement-only records have null geometry.", GH_ParamAccess.tree);
        p.AddPlaneParameter("Planes", "Planes", "Placement/box frames and explicit profile planes for sloped outlines. Skew or mirrored returned bases have a null plane and explicit Status.", GH_ParamAccess.tree);
        p.AddNumberParameter("Length", "Length", "Curve length per curve slot in document units. Null where no curve exists.", GH_ParamAccess.tree);
        p.AddNumberParameter("Area", "Area", "Analytic area in document units squared, once per record. Net plan area for extrusion prisms; surface area for polyhedra, including measurement-only records with explicit Status.", GH_ParamAccess.tree);
        p.AddNumberParameter("Volume", "Volume", "Analytic volume in document units cubed, once per record. Polyhedral volume requires verified closure; a payload limit may retain measurements with explicit Status.", GH_ParamAccess.tree);
        p.AddTextParameter("Kind", "Kind", "Selected record kind.", GH_ParamAccess.tree);
        p.AddTextParameter("Source", "Source", "Authored or derived; never silently combined.", GH_ParamAccess.tree);
        p.AddTextParameter("Reference", "Reference", "Derivation reference, representation, source item ID and grid role/tag.", GH_ParamAccess.tree);
        p.AddBooleanParameter("Uncut", "Uncut", "True when openings or Boolean cuts were ignored by analytic extraction.", GH_ParamAccess.tree);
        p.AddTextParameter("Status", "Status", "Extraction/conversion status. Incomplete records retain null geometry slots. Message and warning summarize source/status counts, including elements with no record.", GH_ParamAccess.tree);
    }
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        foreach (var (index, title, values) in new[] {
            (2, "Kind default", new[] { "Auto", "Axis", "Outline", "Prism/Volume", "Placement", "Box", "Grid" }),
            (3, "Source default", new[] { "Prefer authored", "Authored only", "Derived only" }) })
        {
            var root = Menu_AppendItem(menu, title);
            var parameter = (Param_String)Params.Input[index];
            var current = parameter.PersistentData.AllData(true).OfType<GH_String>().SingleOrDefault()?.Value;
            foreach (var value in values)
                Menu_AppendItem(root.DropDown, value, (_, _) =>
                {
                    if (parameter.SourceCount > 0) return;
                    RecordUndoEvent("Set IFC analytic " + title);
                    parameter.PersistentData.Clear(); parameter.PersistentData.Append(new GH_String(value));
                    parameter.ExpireSolution(false); ExpireSolution(true);
                }, parameter.SourceCount == 0, value == current);
        }
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var models = Items<ModelGoo>(data, 1);
        data.GetDataTree<ModelGoo>(1, out var modelTree);
        var modelPath = modelTree?.Paths.FirstOrDefault(path => modelTree.get_Branch(path).Count > 0) ?? new GH_Path(0);
        if (models.Count > 1) throw new ArgumentException("Provide exactly one Model.");
        if (models.Count == 1 && !models[0].IsValid) throw new InvalidOperationException(models[0].IsValidWhyNot);
        var input = Params.Input[0].SourceCount > 0 || Params.Input[0].VolatileDataCount > 0 ? new ElementTree(data, 0) : null;
        var session = models.FirstOrDefault()?.Value ?? input?.Elements.FirstOrDefault()?.Value.Session
            ?? throw new ArgumentException("Connect Model, or Elements from one live model. An empty Elements input needs Model.");
        if (input?.Elements.Any(e => e.Value.Session != session) == true) throw new ArgumentException("Elements must belong to the supplied Model.");
        session.RequireGeometry();
        var kind = AnalyticSelection.ParseKind(Single<GH_String>(data, 2).Value);
        var source = AnalyticSelection.ParseSource(Single<GH_String>(data, 3).Value);
        var transforms = Items<GH_Transform>(data, 4);
        if (transforms.Count > 1 || (Params.Input[4].SourceCount > 0 && transforms.Count == 0))
            throw new ArgumentException("Provide exactly one World from model transform when wired.");
        var world = transforms.FirstOrDefault()?.Value ?? Transform.Identity;
        var units = RhinoDoc.ActiveDoc?.ModelUnitSystem ?? UnitSystem.Meters;
        if (units is UnitSystem.None or UnitSystem.Unset or UnitSystem.CustomUnits) throw new ArgumentException("Set the Rhino document to physical units.");
        var scale = RhinoMath.UnitScale(UnitSystem.Meters, units);
        _ = AnalyticGeometryConverter.DisplayTransform(scale, world);
        var tolerance = RhinoDoc.ActiveDoc?.ModelAbsoluteTolerance ?? 0.001;
        Compute((session, input?.Key, kind, source, world, scale, tolerance), (token, report) =>
        {
            var ids = input?.Elements.Select(e => e.Value.ExpressId).Distinct().ToArray() ?? session.AnalyticProductIds(token);
            var products = session.QueryAnalytic(ids, kind, token, n => { report($"Reading analytic {n}/{ids.Length}"); AnalyticSliceCompleted?.Invoke(n); });
            var elements = ids.Select(id => products[id].Element).ToArray();
            var metadata = elements.Chunk(128).SelectMany(batch =>
                BakeAttributes.Capture(batch.Select(e => e.Value).ToArray(), token)).ToArray();
            var groups = new List<AnalyticElementResult>(); var created = new List<RhinoAnalyticRecord>();
            try
            {
                for (var i = 0; i < ids.Length; i++)
                {
                    token.ThrowIfCancellationRequested();
                    var product = products[ids[i]]; var selected = AnalyticSelection.Select(product, kind, source);
                    var converted = new List<RhinoAnalyticRecord>();
                    foreach (var record in selected)
                    {
                        token.ThrowIfCancellationRequested();
                        var r = AnalyticGeometryConverter.Convert(record, scale, world, tolerance, token);
                        created.Add(r); converted.Add(r);
                        foreach (var geometry in r.Curves.Cast<GeometryBase>().Concat(r.Breps)) BakeAttributes.Stamp(geometry, world, System.Drawing.Color.Black);
                    }
                    groups.Add(new(elements[i], metadata[i], converted.AsReadOnly(), product.Status));
                    report($"Converting analytic {i + 1}/{ids.Length}");
                }
                token.ThrowIfCancellationRequested(); ObjectDisposedException.ThrowIf(!session.IsAlive, session);
                return new AnalyticResult(groups.AsReadOnly(), world);
            }
            catch { foreach (var r in created) r.Dispose(); throw; }
        }, result =>
        {
            ObjectDisposedException.ThrowIf(!session.IsAlive, session);
            Publish(data, result, input, modelPath);
        });
    }
    protected override void BeforeSolveInstance() { bakeElements = null; base.BeforeSolveInstance(); }
    protected override void Release(AnalyticResult result) => bakeElements = null;
    protected override void Discard(AnalyticResult result) { foreach (var e in result.Elements) foreach (var r in e.Records) r.Dispose(); }
    private void Publish(IGH_DataAccess data, AnalyticResult result, ElementTree? input, GH_Path modelPath)
    {
        var trees = Enumerable.Range(0, 12).Select(_ => new GH_Structure<IGH_Goo>()).ToArray();
        void Ensure(GH_Path path) { foreach (var tree in trees) tree.EnsurePath(path); }
        var byId = result.Elements.ToDictionary(e => e.Element.Value.ExpressId);
        var ordered = input is null ? result.Elements.ToArray() : input.Elements.Select(e => byId[e.Value.ExpressId]).ToArray();
        var paths = input?.PerElementPaths() ?? Enumerable.Range(0, ordered.Length).Select(modelPath.AppendElement).ToArray();
        if (input is not null) foreach (var path in input.EmptyPaths) Ensure(path);
        for (var i = 0; i < ordered.Length; i++)
        {
            var e = ordered[i]; var path = paths[i]; Ensure(path);
            foreach (var r in e.Records)
                for (var slot = 0; slot < Math.Max(1, Math.Max(r.Curves.Count, r.Breps.Count)); slot++)
                {
                    var c = slot < r.Curves.Count ? r.Curves[slot] : null;
                    IGH_Goo?[] values = [(ElementGoo)e.Element.Duplicate(), c is null ? null : new GH_Curve(c),
                        slot < r.Breps.Count ? new GH_Brep(r.Breps[slot]) : null,
                        slot == 0 && r.Plane is { } p ? new GH_Plane(p) : null,
                        c is null ? null : new GH_Number(c.GetLength()),
                        slot == 0 && r.Area is { } area ? new GH_Number(area) : null,
                        slot == 0 && r.Volume is { } volume ? new GH_Number(volume) : null,
                        new GH_String(r.Kind), new GH_String(r.Source), new GH_String(r.Reference), new GH_Boolean(r.Uncut), new GH_String(r.Status)];
                    for (var j = 0; j < trees.Length; j++) trees[j].Append(values[j]!, path);
                }
        }
        for (var j = 0; j < trees.Length; j++) data.SetDataTree(j, trees[j]);
        var records = ordered.SelectMany(e => e.Records).ToArray();
        var counts = records.GroupBy(r => r.Source).Select(g => $"{g.Count()} {g.Key}")
            .Concat(records.Where(r => r.Status != "complete").GroupBy(r => r.Status).Select(g => $"{g.Count()} {g.Key}"))
            .Concat(ordered.Where(e => e.Records.Count == 0).GroupBy(e => e.Status == "complete" ? "none" : e.Status).Select(g => $"{g.Count()} {g.Key}"));
        Message = string.Join(" · ", counts);
        if (Message.Length == 0) Message = "0 records";
        var attention = records.Where(r => r.Status != "complete").GroupBy(r => r.Status).Select(g => $"{g.Count()} {g.Key}").ToList();
        var none = ordered.Count(e => e.Records.Count == 0);
        if (none > 0) attention.Add($"{none} elements with no selected record");
        if (attention.Count > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, string.Join(" · ", attention));
        bakeElements = ordered; bakeWorld = result.World;
    }
    public override bool IsBakeCapable => bakeElements?.Any(e => e.Element.IsValid && e.Records.Any(r => r.Curves.Count + r.Breps.Count > 0 || r.Plane is not null)) == true;
    public override void BakeGeometry(RhinoDoc doc, List<Guid> ids)
    { using var attributes = new global::Rhino.DocObjects.ObjectAttributes(); BakeGeometry(doc, attributes, ids); }
    public override void BakeGeometry(RhinoDoc doc, global::Rhino.DocObjects.ObjectAttributes attributes, List<Guid> ids)
    {
        if (!IsBakeCapable || bakeElements is null) return;
        foreach (var element in bakeElements)
            foreach (var record in element.Records)
            {
                foreach (var geometry in record.Curves.Cast<GeometryBase>().Concat(record.Breps))
                    BakeAttributes.Add(doc, geometry, element.Metadata, attributes, ids, bakeWorld);
                if (record.Plane is { } plane && element.Element.IsValid)
                {
                    plane.Transform(bakeWorld);
                    using var a = BakeAttributes.Create(element.Metadata, attributes);
                    var id = Guid.Empty;
                    if (new GH_Plane(plane).BakeGeometry(doc, a, ref id) && id != Guid.Empty) ids.Add(id);
                }
            }
    }
}
