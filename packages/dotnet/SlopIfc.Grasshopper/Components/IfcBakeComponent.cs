using System.Drawing;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using Rhino;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed class IfcBakeComponent : AsyncComponent<BakePreparation>
{
    private readonly PropertyKeyPicker picker = new();
    private bool lastTrigger, requested, keepPrevious, writing, solvedInput;
    private BakeInputs? inputs, bakedInputs;
    private sealed record BakeInputs(GeometryBase?[] Geometry, ElementReference[] Elements, string Shape, Transform World, Color[] Colors, BakeColorSource Mode)
    {
        public bool Matches(BakeInputs other) => Geometry.SequenceEqual(other.Geometry) && Elements.SequenceEqual(other.Elements) &&
            Shape == other.Shape && World == other.World && Colors.SequenceEqual(other.Colors) && Mode == other.Mode;
    }
    private bool armAfterLow;
    private BakeColorSource colorSource;
    private readonly List<Guid> tracked = [];
    private BakePreparation? ready;
    private BakeSlot[] slots = [];
    // Each input slot's index in slots, or -1 for a slot with no geometry (a curve-less analytic record).
    private int[] slotOf = [];
    private Transform world = Transform.Identity;
    private BakeResult? lastBake;
    public IfcBakeComponent() : base("IFC Bake", "IFC Bake", "Bake aligned IFC meshes/Breps/curves with layers, names and IFC UserText. Wire a Button to Bake or use Bake now. Re-baking replaces this component's objects unless Keep previous bakes is enabled.", DisplayGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("3a1b7141-fc50-47b3-8d9c-b22298c80566");
    public bool KeepPrevious
    {
        get => keepPrevious;
        set { if (keepPrevious == value) return; RecordUndoEvent("Keep previous IFC bakes"); keepPrevious = value; }
    }
    public BakeColorSource ColorSource
    {
        get => colorSource;
        set { if (!Enum.IsDefined(value)) throw new ArgumentOutOfRangeException(nameof(value)); if (colorSource == value) return; RecordUndoEvent("IFC bake color source"); colorSource = value; ExpireSolution(true); }
    }
    public IReadOnlyList<Guid> TrackedIds => tracked.AsReadOnly();
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Geometry's Elements, with identical paths: one identity per slot or per branch.", GH_ParamAccess.tree);
        p.AddMeshParameter("Meshes", "Meshes", "Aligned meshes. With Breps connected, null Breps fall back to these meshes.", GH_ParamAccess.tree); p[1].Optional = true;
        p.AddBrepParameter("Breps", "Breps", "Optional aligned Breps. A valid Brep takes precedence over its mesh; each slot is baked once.", GH_ParamAccess.tree); p[2].Optional = true;
        p.AddTextParameter("Layer template", "Layer", "Nested layers use ::. Tokens: {Storey}, {Building}, {Type}, {TypeName}, {Material}, {Name}, {Key:Pset.Prop}. Missing = (none).", GH_ParamAccess.item, "IFC::{Storey}::{Type}");
        p.AddTextParameter("Object name", "Name", "Name template, with the same tokens as Layer.", GH_ParamAccess.item, "{Name}");
        p.AddTextParameter("Properties", "Properties", "Empty/false: identity only. */true: all properties. Otherwise keys or wildcards, e.g. Pset_WallCommon.*, Qto_*.NetVolume, FireRating. Separate with commas, semicolons or lines, or pick keys from the menu.", GH_ParamAccess.list, "");
        p[5].Optional = true;
        p.AddColourParameter("Colors", "Colors", "Optional exact slot-aligned colors for the Preview colors mode. Material mode uses IFC appearance carried by Geometry; unstamped geometry uses light grey.", GH_ParamAccess.tree); p[6].Optional = true;
        p.AddTransformParameter("World from model", "World", "Wire Geometry's World output to restore original IFC placement. Missing World warns and uses the supplied coordinates.", GH_ParamAccess.item); p[7].Optional = true;
        p.AddBooleanParameter("Bake", "Bake", "Connect a Grasshopper Button: bake once on each false to true transition. Recompute while held true never bakes twice.", GH_ParamAccess.item, false);
        // Appended after Bake so saved definitions keep every earlier input index.
        p.AddCurveParameter("Curves", "Curves", "Optional aligned curves (e.g. from IFC Analytic). Baked with full IFC layers, names and UserText. A slot bakes its Brep, else its mesh, else its curve; with Curves connected, a slot with none is skipped. World from model applies to curves too: when it is wired here, wire the same World to IFC Analytic so its curves are rebased like the meshes and not transformed twice.", GH_ParamAccess.tree); p[9].Optional = true;
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddTextParameter("Baked IDs", "IDs", "Rhino object GUIDs, aligned with geometry slots from the latest bake.", GH_ParamAccess.tree);
        p.AddTextParameter("Layers", "Layers", "Full Rhino layer paths, aligned with the latest baked IDs.", GH_ParamAccess.tree);
        p.AddTextParameter("Summary", "Summary", "Ready/baked object, group and replacement counts.", GH_ParamAccess.item);
    }
    protected override void BeforeSolveInstance() { ready = null; slots = []; slotOf = []; inputs = null; solvedInput = false; base.BeforeSolveInstance(); }
    protected override void AfterSolveInstance()
    {
        if (!solvedInput) { requested = false; picker.Clear(); }
        base.AfterSolveInstance();
    }
    protected override void Solve(IGH_DataAccess data)
    {
        solvedInput = true;
        try { SolveInputs(data); }
        catch { requested = false; lastBake = null; picker.Clear(); throw; }
    }
    private void SolveInputs(IGH_DataAccess data)
    {
        var trigger = false; data.GetData(8, ref trigger);
        if (!trigger) armAfterLow = false;
        if (trigger && !lastTrigger && !armAfterLow) requested = true;
        lastTrigger = trigger;
        if (!data.GetDataTree<ElementGoo>(0, out var elements)) return;
        data.GetDataTree<GH_Mesh>(1, out var meshes); data.GetDataTree<GH_Brep>(2, out var breps); data.GetDataTree<GH_Curve>(9, out var curves);
        var hasMeshes = Params.Input[1].SourceCount > 0 || meshes is { PathCount: > 0 };
        var hasBreps = Params.Input[2].SourceCount > 0 || breps is { PathCount: > 0 };
        var hasCurves = Params.Input[9].SourceCount > 0 || curves is { PathCount: > 0 };
        meshes ??= new GH_Structure<GH_Mesh>(); breps ??= new GH_Structure<GH_Brep>(); curves ??= new GH_Structure<GH_Curve>();
        if (!hasMeshes && !hasBreps && !hasCurves) throw new ArgumentException("Connect Meshes and/or Breps from Geometry, or Curves from IFC Analytic.");
        // The first connected input sets the slot shape; the others must match it.
        IGH_Structure shape = hasMeshes ? meshes! : hasBreps ? breps! : curves!;
        if (hasMeshes && hasBreps) GeometryAlignment.SameShape(meshes!, breps!, "Breps");
        if (hasCurves && (hasMeshes || hasBreps))
        {
            if (hasMeshes) GeometryAlignment.SameShape(meshes!, curves!, "Curves"); else GeometryAlignment.SameShape(breps!, curves!, "Curves");
        }
        var flat = hasMeshes ? GeometryAlignment.Elements(elements, meshes!) : hasBreps ? GeometryAlignment.Elements(elements, breps!) : GeometryAlignment.Elements(elements, curves!);
        var paths = shape.Paths.ToArray();
        var counts = Enumerable.Range(0, shape.PathCount).Select(b => shape.get_Branch(paths[b]).Count).ToArray();
        var meshList = hasMeshes ? meshes!.AllData(false).Cast<GH_Mesh>().ToArray() : null;
        var brepList = hasBreps ? breps!.AllData(false).Cast<GH_Brep>().ToArray() : null;
        var curveList = hasCurves ? curves!.AllData(false).Cast<GH_Curve>().ToArray() : null;
        var geometry = new GeometryBase?[flat.Count];
        for (var i = 0; i < geometry.Length; i++)
        {
            geometry[i] = (GeometryBase?)brepList?[i]?.Value ?? (GeometryBase?)meshList?[i]?.Value ?? curveList?[i]?.Value;
            // Analytic records can leave a slot without a curve (a plane or a measurement): skip it.
            if (geometry[i] is null && !hasCurves) throw new ArgumentException($"No mesh or Brep at slot {i}.");
            if (geometry[i] is { IsValid: false }) throw new ArgumentException($"Invalid geometry at slot {i}.");
        }
        if (geometry.All(g => g is null)) throw new ArgumentException("No slot has a mesh, Brep or curve to bake.");
        var mode = colorSource;
        Color[] colors;
        if (mode == BakeColorSource.PreviewColors)
        {
            if (!data.GetDataTree<GH_Colour>(6, out var inputColors)) throw new ArgumentException("Preview colors mode requires Colors.");
            // Colors align with the slot shape, whichever of Meshes, Breps or Curves set it.
            if (inputColors.PathCount != paths.Length || Enumerable.Range(0, paths.Length).Any(b =>
                !inputColors.Paths[b].IsCoincident(paths[b]) || inputColors.Branches[b].Count != counts[b]))
                throw new ArgumentException("Colors must match geometry paths and item counts.");
            colors = inputColors.AllData(false).Cast<GH_Colour>().Select((c, i) => c?.Value ?? (geometry[i] is null ? Color.LightGray : throw new ArgumentException("Null preview color."))).ToArray();
        }
        else colors = geometry.Select(g => g is null ? Color.LightGray : BakeAttributes.MaterialColor(g)).ToArray();
        var placement = Transform.Identity;
        if (!data.GetData(7, ref placement)) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, BakeAttributes.PlacementWarning);
        var layer = "IFC::{Storey}::{Type}"; var name = "{Name}"; var propertyKeys = new List<string>();
        data.GetData(3, ref layer); data.GetData(4, ref name); data.GetDataList(5, propertyKeys);
        var properties = string.Join("\n", propertyKeys);
        if (string.IsNullOrWhiteSpace(layer)) throw new ArgumentException("Provide a nonempty Layer template.");
        var references = flat.Select(e => e.Value).ToArray();
        picker.Update(elements.AllData(true).OfType<ElementGoo>().DistinctBy(e => (e.Value.Session, e.Value.ExpressId)).ToArray());
        var unique = references.DistinctBy(e => (e.Session, e.ExpressId)).ToArray();
        var indices = unique.Select((e, i) => (e, i)).ToDictionary(x => (x.e.Session, x.e.ExpressId), x => x.i);
        Compute((new EntityInputKey(unique), layer, name, properties), (token, report) =>
        {
            report($"Preparing bake attributes 0/{unique.Length}");
            var metadata = BakeAttributes.Capture(unique, token, layer, name, properties, report);
            token.ThrowIfCancellationRequested();
            return new BakePreparation(metadata, token);
        }, prepared =>
        {
            if (references.Any(e => !e.Session.IsAlive)) throw new ObjectDisposedException("IFC model");
            var issueCount = prepared.Metadata.Count(m => m.UserText.ContainsKey("IFC.BakeIssues"));
            if (issueCount > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{issueCount:N0} elements have bake issues (ambiguous relationships or conflicting values). Bake can complete; IFC.BakeIssues describes each element's candidates.");
            ready = prepared; world = placement;
            inputs = new(geometry, references, string.Join("|", paths.Select((p, i) => p + ":" + counts[i])), world, colors, mode);
            if (lastBake is not null && (bakedInputs is null || !bakedInputs.Matches(inputs))) lastBake = null;
            var baked = new List<BakeSlot>(geometry.Length);
            slotOf = new int[geometry.Length];
            for (var i = 0; i < geometry.Length; i++)
            {
                slotOf[i] = geometry[i] is null ? -1 : baked.Count;
                if (geometry[i] is { } g) baked.Add(new BakeSlot(g, indices[(references[i].Session, references[i].ExpressId)], colors[i]));
            }
            slots = baked.ToArray();
            if (requested)
            {
                requested = false;
                BakeTo(RhinoDoc.ActiveDoc ?? throw new InvalidOperationException("Open a Rhino document before baking."));
            }
            var ids = new GH_Structure<GH_String>(); var layers = new GH_Structure<GH_String>(); var at = 0;
            for (var b = 0; b < paths.Length; b++)
            {
                ids.EnsurePath(paths[b]); layers.EnsurePath(paths[b]);
                for (var i = 0; i < counts[b]; i++, at++)
                    if (lastBake is { } bake && slotOf[at] is var s && s < bake.Ids.Length)
                    {
                        // A skipped slot keeps its place with a null.
                        ids.Append(s < 0 ? null! : new GH_String(bake.Ids[s].ToString("D")), paths[b]);
                        layers.Append(s < 0 ? null! : new GH_String(bake.Layers[s]), paths[b]);
                    }
            }
            data.SetDataTree(0, ids); data.SetDataTree(1, layers);
            var summary = lastBake is null ? $"Ready: {slots.Length:N0} objects. Press Bake or use Bake now." : $"Baked {lastBake.Ids.Length:N0} objects; {lastBake.Groups:N0} element groups; replaced {lastBake.Replaced:N0}.";
            data.SetData(2, summary); Message = lastBake is null ? $"Ready · {slots.Length:N0}" : $"Baked · {lastBake.Ids.Length:N0}";
        });
        if (Message == "Cancelled" || RuntimeMessages(GH_RuntimeMessageLevel.Error).Count > 0) requested = false;
    }
    public void BakeNow() { if (writing) return; requested = true; ExpireSolution(true); }
    public BakeResult BakeTo(RhinoDoc document)
    {
        if (writing) throw new InvalidOperationException("A bake is already in progress.");
        if (ready is null) throw new InvalidOperationException("Wait for valid IFC bake inputs to finish preparing.");
        writing = true;
        try
        {
            var result = BakeDocument.Write(document, InstanceGuid, tracked, keepPrevious, ready, slots, world, colorSource, status => Message = status);
            if (!keepPrevious) tracked.Clear();
            tracked.AddRange(result.Ids); lastBake = result; bakedInputs = inputs;
            if (OnPingDocument() is { } definition) definition.IsModified = true;
            return result;
        }
        finally { writing = false; }
    }
    public int DeleteBakedObjects(RhinoDoc document)
    {
        if (writing) throw new InvalidOperationException("A bake is already in progress.");
        var count = BakeDocument.Delete(document, InstanceGuid, tracked); tracked.Clear(); lastBake = null; bakedInputs = null;
        if (OnPingDocument() is { } definition) definition.IsModified = true;
        return count;
    }
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendItem(menu, "Bake now", (_, _) => BakeNow(), !writing);
        Menu_AppendItem(menu, "Keep previous bakes", (_, _) => KeepPrevious = !KeepPrevious, true, KeepPrevious);
        Menu_AppendItem(menu, "Delete baked objects", (_, _) =>
        {
            try { if (RhinoDoc.ActiveDoc is { } doc) { var count = DeleteBakedObjects(doc); Message = $"Deleted · {count:N0}"; ExpireSolution(true); } }
            catch (Exception e) { AddRuntimeMessage(GH_RuntimeMessageLevel.Error, Failures.Describe(e)); }
        }, !writing && RhinoDoc.ActiveDoc is not null);
        picker.Append(this, menu, 5, additive: true, propertiesOnly: true);
        var colors = Menu_AppendItem(menu, "Color source");
        foreach (var mode in Enum.GetValues<BakeColorSource>())
            Menu_AppendItem(colors.DropDown, mode == BakeColorSource.PreviewColors ? "Preview colors" : mode.ToString(), (_, _) => ColorSource = mode, true, ColorSource == mode);
    }
    public override void RemovedFromDocument(GH_Document document)
    {
        picker.Clear(); base.RemovedFromDocument(document);
    }
    public override void DocumentContextChanged(GH_Document document, GH_DocumentContext context)
    {
        if (context is GH_DocumentContext.Close or GH_DocumentContext.Unloaded) picker.Clear();
        base.DocumentContextChanged(document, context);
    }
    protected override void Release(BakePreparation value) { ready = null; slots = []; slotOf = []; inputs = bakedInputs = null; value.Dispose(); lastBake = null; }
    protected override void Discard(BakePreparation value) => value.Dispose();
    public override bool Write(GH_IWriter writer)
    {
        writer.SetBoolean("KeepPrevious", keepPrevious); writer.SetInt32("ColorSource", (int)colorSource);
        writer.SetString("BakedIds", string.Join(";", tracked)); return base.Write(writer);
    }
    public override bool Read(GH_IReader reader)
    {
        reader.TryGetBoolean("KeepPrevious", ref keepPrevious); var mode = 0; reader.TryGetInt32("ColorSource", ref mode);
        colorSource = Enum.IsDefined((BakeColorSource)mode) ? (BakeColorSource)mode : BakeColorSource.Material;
        var saved = ""; reader.TryGetString("BakedIds", ref saved); tracked.Clear();
        foreach (var value in saved.Split(';')) if (Guid.TryParse(value, out var id)) tracked.Add(id);
        armAfterLow = true; requested = false; lastTrigger = false;
        return base.Read(reader);
    }
}
