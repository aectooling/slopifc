using System.Drawing;
using System.Runtime.InteropServices;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using GH_IO.Serialization;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;
using System.Windows.Forms;

namespace SlopIfc.Grasshopper.Components;

public sealed record PreviewCategory(object Key, string Label);
public sealed record PreviewMetadata(BakeMetadata[] Bake, PreviewCategory?[] Categories,
    Dictionary<(ModelSession Session, ulong Id), int> Indices, ModelSession[] Sessions);

/// <summary>Owns display materials, the meshes it joins for drawing and the legend conduit, never upstream geometry.</summary>
public sealed class IfcPreviewComponent : AsyncComponent<PreviewMetadata>, IGH_BakeAwareObject
{
    private readonly record struct Item(Mesh Mesh, DisplayMaterial Material, bool Selected, BakeMetadata Metadata, PreviewSwatch Style = PreviewSwatch.Fill);
    private readonly List<Item> items = [];
    /// <summary>How an item is drawn. Items that look the same are drawn as one mesh.</summary>
    private readonly record struct Appearance(DisplayMaterial Material, bool Selected, bool Shaded, bool Transparent, bool Normals);
    private readonly List<(Appearance Look, Mesh Mesh)> drawn = [];
    // The joined meshes and what each was made of, kept while the same mesh items arrive.
    private List<(List<Mesh> Parts, Mesh Mesh)> joined = [];
    private const int JoinedVertices = 250_000;
    // Color by → Change: removed, unresolved and unpaired elements draw their feature edges only.
    private readonly List<Item> edgeItems = [];
    private readonly Dictionary<Mesh, Line[]> featureEdges = new(ReferenceEqualityComparer.Instance);
    private readonly Dictionary<Mesh, Line[]> dashedEdges = new(ReferenceEqualityComparer.Instance);
    // The edges of the highlighted elements, drawn through everything so that hidden ones are found.
    private Line[] outline = [];
    private readonly Dictionary<int, DisplayMaterial> materials = [];
    // The mesh items last found valid, in order, and their bounds.
    private (GH_Mesh Item, Mesh Mesh)[] validated = [];
    private BoundingBox validBounds = BoundingBox.Empty;
    /// <summary>How often meshes were validated (host checks read it).</summary>
    internal int Validations { get; private set; }
    /// <summary>The meshes drawn in every frame, and those among them that this component joined (host checks read them).</summary>
    internal IReadOnlyList<Mesh> DrawnMeshes => drawn.ConvertAll(part => part.Mesh);
    internal IReadOnlyList<Mesh> JoinedMeshes => joined.ConvertAll(part => part.Mesh);
    internal IReadOnlyList<Line> Outline => outline;
    /// <summary>Gets each new mesh before others are joined into it, so that a host check can make a join fail.</summary>
    internal Action<Mesh>? Joining { get; set; }
    private sealed class CategoryCount(string label, Color color)
    {
        internal readonly string Label = label;
        internal readonly Color Color = color;
        internal int Count;
    }
    private ModelSession[] sessions = [];
    private PreviewLegendEntry[] legend = [];
    private BoundingBox bounds = BoundingBox.Empty;
    private readonly LegendConduit conduit;
    private PreviewColorBy colorBy;
    private bool showLegend = true;
    public PreviewColorBy ColorBy
    {
        get => colorBy;
        set
        {
            if (!Enum.IsDefined(value)) throw new ArgumentOutOfRangeException(nameof(value));
            if (colorBy == value) return;
            RecordUndoEvent("Set IFC preview color mode"); colorBy = value; ExpireSolution(true);
        }
    }
    public bool ShowLegend
    {
        get => showLegend;
        set { if (showLegend == value) return; RecordUndoEvent("Show IFC legend"); showLegend = value; ExpireSolution(true); }
    }
    public IfcPreviewComponent() : base("IFC Preview", "IFC Preview", "Preview aligned IFC Elements and Meshes by Type, Storey, Material, Values or Change. Highlight elements, ghost others, and bake with IFC identity.", DisplayGroup) => conduit = new(this);
    public override Guid ComponentGuid => new("a976dbcb-b9c8-4bd1-b7b8-fb515624d52b");
    private bool Live
    {
        get { foreach (var session in sessions) if (!session.IsAlive) return false; return true; }
    }
    public override bool IsPreviewCapable => items.Count > 0 && Live;
    public override BoundingBox ClippingBox => Hidden || Locked || !Live ? BoundingBox.Empty : bounds;

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Elements from Geometry, aligned with Meshes. One element per branch may also be repeated over its meshes.", GH_ParamAccess.tree);
        p.AddMeshParameter("Meshes", "Meshes", "Mesh tree from Geometry; paths and item counts match Elements.", GH_ParamAccess.tree);
        p.AddGenericParameter("Values", "Values", "Color by Values: wire Value elements from the selection feeding Property Value for identity alignment, including elements without geometry. Use one property key. Without Value elements, match mesh paths or use a flat list per mesh/per distinct displayed element. Real Numbers form a gradient; Integer, Text and Boolean are categories. Null/nonfinite is Missing. Color by Change: IFC Diff's Status, with its Elements as Value elements.", GH_ParamAccess.tree);
        p.AddParameter(new ElementParameter(), "Highlight", "Highlight", "Elements to highlight by model identity. With no highlights all geometry draws normally.", GH_ParamAccess.tree);
        p.AddBooleanParameter("Ghost others", "Ghost", "With highlights, draw all other elements as transparent grey.", GH_ParamAccess.item, false);
        p.AddColourParameter("Missing color", "Missing", "QA color for null/missing values, storeys or materials.", GH_ParamAccess.item, Color.Red);
        p.AddParameter(new ElementParameter(), "Value elements", "Value elements", "Recommended for Color by Values: the same Elements feeding Property Value. Values use its input paths and aligned items, or one flat aligned list. One property key only; select a key branch first for multiple keys. Meshes are matched by model session and Express ID; conflicting duplicates warn and become Missing.", GH_ParamAccess.tree);
        p.AddTransformParameter("World from model", "World", "Original placement for ordinary Bake. Geometry also carries placement for direct connections.", GH_ParamAccess.item);
        p[7].Optional = true;
        p[2].Optional = true; p[3].Optional = true; p[6].Optional = true;
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddTextParameter("Legend labels", "Labels", "All category labels, or numeric ranges including min/max. Only the viewport legend is truncated.", GH_ParamAccess.list);
        p.AddColourParameter("Legend colors", "Colors", "Stable category colors or numeric gradient samples.", GH_ParamAccess.list);
        p.AddIntegerParameter("Legend counts", "Counts", "Mesh instances in each legend category/range.", GH_ParamAccess.list);
    }
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        var modes = Menu_AppendItem(menu, "Color by");
        foreach (var mode in Enum.GetValues<PreviewColorBy>())
            Menu_AppendItem(modes.DropDown, mode.ToString(), (_, _) => ColorBy = mode, true, ColorBy == mode);
        Menu_AppendItem(menu, "Show viewport legend", (_, _) => ShowLegend = !ShowLegend, true, ShowLegend);
    }
    public override bool Write(GH_IWriter writer)
    {
        writer.SetInt32("ColorBy", (int)colorBy); writer.SetBoolean("ShowLegend", showLegend);
        return base.Write(writer);
    }
    public override bool Read(GH_IReader reader)
    {
        var mode = 0; reader.TryGetInt32("ColorBy", ref mode);
        colorBy = Enum.IsDefined((PreviewColorBy)mode) ? (PreviewColorBy)mode : PreviewColorBy.Type;
        showLegend = true; reader.TryGetBoolean("ShowLegend", ref showLegend);
        return base.Read(reader);
    }
    protected override void BeforeSolveInstance() { ClearItems(); base.BeforeSolveInstance(); }
    protected override void Solve(IGH_DataAccess data)
    {
        if (!data.GetDataTree<ElementGoo>(0, out var elements) || !data.GetDataTree<GH_Mesh>(1, out var meshes)) return;
        var flat = GeometryAlignment.Elements(elements, meshes);
        var references = flat.Select(e => e.Value).ToArray();
        var mode = colorBy;
        // Values, highlight and mesh changes reuse the captured model metadata.
        var key = (mode, new EntityInputKey(references));
        Compute(key, token =>
        {
            var unique = references.DistinctBy(e => (e.Session, e.ExpressId)).ToArray();
            var indices = unique.Select((e, i) => (e, i)).ToDictionary(x => (x.e.Session, x.e.ExpressId), x => x.i);
            var bake = BakeAttributes.Capture(unique, token);
            var categories = new PreviewCategory?[unique.Length];
            var storeys = new ElementReference?[unique.Length];
            if (mode is PreviewColorBy.Type)
                for (var i = 0; i < unique.Length; i++) categories[i] = new(unique[i].ConcreteType, unique[i].ConcreteType);
            else if (mode is PreviewColorBy.Storey or PreviewColorBy.Material)
            {
                foreach (var group in unique.Select((e, i) => (e, i)).GroupBy(x => x.e.Session))
                {
                    var entries = group.ToArray();
                    var resolved = group.Key.ResolveKeys(entries.Select(x => x.e.ExpressId).ToArray(),
                        [mode == PreviewColorBy.Storey ? "Storey" : "Material"], token: token)[0];
                    for (var i = 0; i < entries.Length; i++)
                    {
                        var index = entries[i].i;
                        if (mode == PreviewColorBy.Storey)
                        {
                            if (resolved[i].Value is ElementGoo storey) storeys[index] = storey.Value;
                        }
                        else if (resolved[i].Value?.ToString() is { Length: > 0 } label)
                            categories[index] = new(label, label);
                    }
                }
            }
            if (mode == PreviewColorBy.Storey)
            {
                var distinct = storeys.OfType<ElementReference>().DistinctBy(e => (e.Session, e.ExpressId)).ToArray();
                string Label(ElementReference e) => string.IsNullOrWhiteSpace(e.Name) ? $"IfcBuildingStorey #{e.ExpressId}" : e.Name;
                var collisions = distinct.GroupBy(Label, StringComparer.Ordinal).Where(g => g.Count() > 1).Select(g => g.Key).ToHashSet(StringComparer.Ordinal);
                for (var i = 0; i < storeys.Length; i++)
                    if (storeys[i] is { } storey)
                    {
                        var label = Label(storey);
                        if (collisions.Contains(label)) label += $" #{storey.ExpressId}";
                        categories[i] = new((storey.Session, storey.ExpressId), label);
                    }
            }
            token.ThrowIfCancellationRequested();
            return new PreviewMetadata(bake, categories, indices, unique.Select(e => e.Session).Distinct().ToArray());
        }, metadata => Build(data, meshes, flat, metadata, mode));
    }

    private void Build(IGH_DataAccess data, GH_Structure<GH_Mesh> meshes, List<ElementGoo> flat,
        PreviewMetadata metadata, PreviewColorBy mode)
    {
        try
        {
            // Solve already validated these immutable element references this solution.
            var indices = metadata.Indices;
            data.GetDataTree<IGH_Goo>(2, out var values);
            data.GetDataTree<ElementGoo>(3, out var highlight);
            var highlights = highlight?.AllData(true).Cast<ElementGoo>().ToArray() ?? [];
            EntityInputs.Validate(highlights);
            var selected = highlights.Select(e => (e.Value.Session, e.Value.ExpressId)).ToHashSet();
            var ghost = false; data.GetData(4, ref ghost);
            var hasHighlights = selected.Any(indices.ContainsKey);
            var missing = Color.Red; data.GetData(5, ref missing);
            Color[] colors;
            PreviewSwatch[]? swatches = null;
            PreviewLegendEntry[] entries;
            if (mode == PreviewColorBy.Change)
            {
                data.GetDataTree<ElementGoo>(6, out var valueElements);
                if (Params.Input[6].SourceCount == 0 && (valueElements?.DataCount ?? 0) == 0)
                    throw new ArgumentException("Color by Change: wire IFC Diff's Elements to Value elements and its Status to Values.");
                var aligned = IdentityValues(values, valueElements, flat, indices);
                var listed = (valueElements?.AllData(true).Cast<ElementGoo>() ?? []).Select(e => (e.Value.Session, e.Value.ExpressId)).ToHashSet();
                (colors, swatches, entries) = PreviewColors.Change(
                    flat.Select((e, i) => (listed.Contains((e.Value.Session, e.Value.ExpressId)), aligned[i])).ToArray(), missing);
            }
            else if (mode == PreviewColorBy.Values)
            {
                var hasValueElements = Params.Input[6].SourceCount > 0 || Params.Input[6].VolatileData.PathCount > 0;
                data.GetDataTree<ElementGoo>(6, out var valueElements);
                var aligned = hasValueElements ? IdentityValues(values, valueElements, flat, indices) : AlignedValues(values, meshes, flat, indices);
                (colors, entries) = PreviewColors.Values(aligned, missing);
            }
            else
            {
                var counts = new Dictionary<(bool Missing, object Key), CategoryCount>();
                colors = new Color[flat.Count];
                for (var i = 0; i < flat.Count; i++)
                {
                    var reference = flat[i].Value;
                    var category = metadata.Categories[indices[(reference.Session, reference.ExpressId)]];
                    var absent = category is null;
                    var label = category?.Label ?? "Missing";
                    var key = (absent, category?.Key ?? "Missing");
                    if (!counts.TryGetValue(key, out var entry))
                    {
                        var color = absent ? missing : PreviewColors.Category(mode + ":" + (category!.Key is ValueTuple<ModelSession, ulong> identity ? identity.Item2.ToString() : category.Key.ToString()));
                        counts.Add(key, entry = new(label, color));
                    }
                    colors[i] = entry.Color;
                    entry.Count++;
                }
                entries = counts.Values.OrderBy(e => e.Label, StringComparer.Ordinal).Select(e => new PreviewLegendEntry(e.Label, e.Color, e.Count)).ToArray();
            }
            ValidateMeshes(meshes);
            bounds = validBounds;
            var parts = new List<(Appearance, Mesh)>(flat.Count);
            var highlighted = new HashSet<Mesh>(ReferenceEqualityComparer.Instance);
            var at = 0;
            foreach (var branch in meshes.Branches)
            foreach (var goo in branch)
            {
                var mesh = goo.Value;
                var element = flat[at].Value;
                var isSelected = selected.Contains((element.Session, element.ExpressId));
                // Ghost others ghosts every state, outlines included.
                var ghosted = ghost && hasHighlights && !isSelected;
                var style = ghosted ? PreviewSwatch.Ghost : swatches?[at] ?? PreviewSwatch.Fill;
                var color = ghosted ? PreviewColors.Ghost : colors[at];
                var item = new Item(mesh, Material(color), isSelected, metadata.Bake[indices[(element.Session, element.ExpressId)]], style);
                items.Add(item);
                if (style is PreviewSwatch.Outline or PreviewSwatch.Dashed or PreviewSwatch.EdgedFill && !isSelected)
                {
                    edgeItems.Add(item);
                    if (style == PreviewSwatch.Dashed && !dashedEdges.ContainsKey(mesh)) dashedEdges.Add(mesh, Dashes(Edges(mesh), mesh));
                }
                if (isSelected) highlighted.Add(mesh);
                parts.Add((new(item.Material, isSelected, Shaded: style is not (PreviewSwatch.Outline or PreviewSwatch.Dashed) || isSelected,
                    Transparent: color.A != 255 && !isSelected, Normals: mesh.Normals.Count > 0), mesh));
                at++;
            }
            JoinMeshes(parts);
            foreach (var (mesh, edges) in highlighted.Where(mesh => !featureEdges.ContainsKey(mesh)).ToArray()
                .AsParallel().Select(mesh => (mesh, FeatureEdges(mesh))).ToArray()) featureEdges.Add(mesh, edges);
            outline = highlighted.SelectMany(mesh => featureEdges[mesh]).ToArray();
            sessions = metadata.Sessions;
            if (!Live) throw new ObjectDisposedException("IFC model");
            legend = entries;
            conduit.InvalidateLayout();
            conduit.Enabled = showLegend && items.Count > 0;
            data.SetDataList(0, entries.Select(e => e.Label));
            data.SetDataList(1, entries.Select(e => e.Color));
            data.SetDataList(2, entries.Select(e => e.Count));
            Message = $"By {mode.ToString().ToLowerInvariant()} · {items.Count:N0}";
        }
        catch { ClearPreview(); throw; }
    }

    /// <summary>Checks and measures the meshes, which takes long on a whole model, unless the very items of
    /// the last solve arrive again. A component that solves gives new items, even around the same meshes.</summary>
    private void ValidateMeshes(GH_Structure<GH_Mesh> meshes)
    {
        var arrived = meshes.Branches.SelectMany(branch => branch).Select(goo => (Item: goo, Mesh: goo?.Value!)).ToArray();
        if (arrived.Length == validated.Length && arrived.Zip(validated).All(pair =>
            ReferenceEquals(pair.First.Item, pair.Second.Item) && ReferenceEquals(pair.First.Mesh, pair.Second.Mesh))) return;
        ClearMeshes();
        Validations++;
        var box = BoundingBox.Empty;
        var seen = new HashSet<Mesh>(ReferenceEqualityComparer.Instance);
        for (var i = 0; i < arrived.Length; i++)
        {
            var mesh = arrived[i].Mesh ?? throw new ArgumentException($"Null mesh at item {i}.");
            if (!seen.Add(mesh)) continue;
            if (!mesh.IsValid) throw new ArgumentException($"Invalid mesh at item {i}.");
            box.Union(mesh.GetBoundingBox(true));
        }
        (validated, validBounds) = (arrived, box);
    }

    private Line[] Edges(Mesh mesh)
    {
        if (!featureEdges.TryGetValue(mesh, out var edges)) featureEdges.Add(mesh, edges = FeatureEdges(mesh));
        return edges;
    }

    /// <summary>Joins the meshes that look the same, because Rhino needs about 12 µs to draw a mesh of any size.
    /// What is drawn before a transparent mesh shows through it and what is drawn after it does not, so the order is
    /// opaque, highlighted, transparent. Without memory for the joined meshes, every item is drawn on its own.</summary>
    private void JoinMeshes(List<(Appearance Look, Mesh Mesh)> parts)
    {
        static int Order(Appearance look) => look.Selected ? 1 : look.Transparent ? 2 : 0;
        var groups = new List<(Appearance Look, List<Mesh> Parts)>();
        var open = new Dictionary<Appearance, (List<Mesh> Parts, int Vertices)>();
        foreach (var (look, mesh) in parts)
        {
            var vertices = mesh.Vertices.Count;
            if (!open.TryGetValue(look, out var group) || group.Vertices + vertices > JoinedVertices)
            {
                group = ([], 0);
                groups.Add((look, group.Parts));
            }
            group.Parts.Add(mesh);
            open[look] = (group.Parts, group.Vertices + vertices);
        }
        var earlier = joined.ToLookup(join => join.Parts[0], ReferenceEqualityComparer.Instance);
        var unused = joined.Select(join => join.Mesh).ToHashSet<Mesh>(ReferenceEqualityComparer.Instance);
        joined = [];
        try
        {
            foreach (var (look, members) in groups.OrderBy(group => Order(group.Look)))
            {
                if (members.Count == 1) { drawn.Add((look, members[0])); continue; }
                var mesh = earlier[members[0]].FirstOrDefault(join => unused.Contains(join.Mesh) && join.Parts.SequenceEqual(members, ReferenceEqualityComparer.Instance)).Mesh;
                var isNew = mesh is null;
                mesh ??= new Mesh();
                unused.Remove(mesh);
                joined.Add((members, mesh));
                if (isNew)
                {
                    Joining?.Invoke(mesh);
                    mesh.Append(members);
                }
                if (mesh.Vertices.Count != members.Sum(member => member.Vertices.Count)) throw new OutOfMemoryException();
                drawn.Add((look, mesh));
            }
        }
        catch (Exception failure)
        {
            System.Diagnostics.Trace.TraceWarning("IFC Preview draws its meshes one by one: " + Failures.Describe(failure));
            ClearJoined();
            drawn.Clear();
            drawn.AddRange(parts.OrderBy(part => Order(part.Look)));
        }
        finally { foreach (var mesh in unused) mesh.Dispose(); }
    }

    private IGH_Goo?[] IdentityValues(GH_Structure<IGH_Goo>? values, GH_Structure<ElementGoo>? elements, List<ElementGoo> displayed,
        Dictionary<(ModelSession, ulong), int> displayedIndices)
    {
        var references = elements?.AllData(true).Cast<ElementGoo>().ToArray() ?? [];
        EntityInputs.Validate(references);
        if (values is null || values.DataCount == 0) return new IGH_Goo?[displayed.Count];
        const string shapeError = "Values must align with Value elements: use one Property Value key (input paths with aligned items), or one flat aligned list. Multiple key branches are ambiguous; select a single key branch first.";
        var aligned = new List<IGH_Goo?>();
        var matchingPaths = elements is not null && values.PathCount == elements.PathCount &&
            Enumerable.Range(0, values.PathCount).All(i => values.Paths[i].IsCoincident(elements.Paths[i]));
        if (matchingPaths)
        {
            for (var b = 0; b < elements!.PathCount; b++)
            {
                var count = elements.Branches[b].Count;
                var branch = values.Branches[b];
                if (branch.Count == 0) aligned.AddRange(new IGH_Goo?[count]);
                else if (branch.Count == count) aligned.AddRange(branch);
                else throw new ArgumentException(shapeError);
            }
        }
        else if (values.PathCount == 1 && values.DataCount == references.Length) aligned.AddRange(values.Branches[0]);
        else throw new ArgumentException(shapeError);
        var byIdentity = new Dictionary<(ModelSession, ulong), IGH_Goo?>();
        var conflicts = new HashSet<(ModelSession, ulong)>();
        for (var i = 0; i < references.Length; i++)
        {
            var element = references[i].Value;
            var key = (element.Session, element.ExpressId);
            if (!displayedIndices.ContainsKey(key)) continue;
            var value = PreviewColors.Unwrap(aligned[i]);
            if (byIdentity.TryGetValue(key, out var previous) && !SameValue(previous, value)) conflicts.Add(key);
            else byIdentity[key] = value;
        }
        if (conflicts.Count > 0)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"Value elements contains {conflicts.Count} duplicate element(s) with conflicting values. These elements use Missing; provide one value per element identity.");
        return displayed.Select(e =>
        {
            var key = (e.Value.Session, e.Value.ExpressId);
            return conflicts.Contains(key) ? null : byIdentity.GetValueOrDefault(key);
        }).ToArray();
    }
    private static bool SameValue(IGH_Goo? a, IGH_Goo? b)
    {
        if (PreviewColors.Missing(a) || PreviewColors.Missing(b)) return PreviewColors.Missing(a) && PreviewColors.Missing(b);
        return a!.GetType() == b!.GetType() && Equals(a.ScriptVariable(), b.ScriptVariable());
    }
    private static IGH_Goo?[] AlignedValues(GH_Structure<IGH_Goo>? values, GH_Structure<GH_Mesh> meshes,
        List<ElementGoo> flat, Dictionary<(ModelSession, ulong), int> indices)
    {
        if (values is null || values.DataCount == 0) return new IGH_Goo?[flat.Count];
        var samePaths = values.PathCount == meshes.PathCount && Enumerable.Range(0, values.PathCount).All(i => values.Paths[i].IsCoincident(meshes.Paths[i]));
        if (samePaths)
        {
            var result = new List<IGH_Goo?>();
            for (var b = 0; b < meshes.PathCount; b++)
            {
                var path = meshes.Paths[b];
                var count = meshes.Branches[b].Count; var branch = values.Branches[b];
                if (branch.Count == 0) { result.AddRange(new IGH_Goo?[count]); continue; }
                if (branch.Count != count && branch.Count != 1)
                    throw new ArgumentException($"Values at {path} must have one item or one per mesh.");
                for (var i = 0; i < count; i++) result.Add(branch[branch.Count == 1 ? 0 : i]);
            }
            return result.ToArray();
        }
        if (values.PathCount != 1) throw new ArgumentException("Values must match mesh paths or be one flat aligned list.");
        var list = values.Branches[0];
        if (list.Count == flat.Count) return list.Cast<IGH_Goo?>().ToArray();
        if (list.Count == indices.Count) return flat.Select(e => (IGH_Goo?)list[indices[(e.Value.Session, e.Value.ExpressId)]]).ToArray();
        throw new ArgumentException("Values list must contain one item per mesh or per distinct element.");
    }
    private DisplayMaterial Material(Color color)
    {
        if (!materials.TryGetValue(color.ToArgb(), out var material))
        {
            material = new DisplayMaterial(Color.FromArgb(255, color), 1 - color.A / 255.0);
            materials.Add(color.ToArgb(), material);
        }
        return material;
    }
    public override void DrawViewportMeshes(IGH_PreviewArgs args)
    {
        if (Hidden || Locked || !Live) return;
        DrawMeshes(args.Display, args.ShadeMaterial_Selected);
    }
    private void DrawMeshes(DisplayPipeline display, DisplayMaterial? selected)
    {
        foreach (var (look, mesh) in drawn)
            if (look.Shaded) display.DrawMeshShaded(mesh, selected is not null && (look.Selected || Attributes.Selected) ? selected : look.Material);
    }
    public override void DrawViewportWires(IGH_PreviewArgs args)
    {
        if (Hidden || Locked || !Live) return;
        DrawEdges(args.Display, Attributes.Selected ? args.WireColour_Selected : null);
        if (outline.Length == 0) return;
        args.Display.PushDepthTesting(false);
        try { args.Display.DrawLines(outline, args.WireColour_Selected, args.DefaultCurveThickness); }
        finally { args.Display.PopDepthTesting(); }
    }
    // Feature edges in two passes, a light halo under a dark core, so they read on light and dark backgrounds.
    private void DrawEdges(DisplayPipeline display, Color? selected)
    {
        foreach (var item in edgeItems)
        {
            var lines = item.Style == PreviewSwatch.Dashed ? dashedEdges[item.Mesh] : Edges(item.Mesh);
            if (selected is { } color) { display.DrawLines(lines, color, 2); continue; }
            // Removed is heavy so it reads at a whole-model zoom. Dashes are one mid-grey stroke (a halo around
            // each dash reads as a chain). An added fill takes a thin dark edge only.
            switch (item.Style)
            {
                case PreviewSwatch.Outline:
                    display.DrawLines(lines, PreviewColors.EdgeHalo, 7);
                    display.DrawLines(lines, PreviewColors.EdgeInk, 4);
                    break;
                case PreviewSwatch.Dashed:
                    display.DrawLines(lines, PreviewColors.DashInk, 3);
                    break;
                default:
                    display.DrawLines(lines, PreviewColors.EdgeInk, 2);
                    break;
            }
        }
    }

    /// <summary>Draws the meshes and edges, then the legend, into another pipeline. The test host has no
    /// Grasshopper canvas, so its screenshots draw the preview through their own conduit.</summary>
    internal void DrawCapture(DisplayPipeline display)
    {
        DrawMeshes(display, null);
        DrawEdges(display, null);
    }
    internal void DrawCaptureLegend(DisplayPipeline display, Size viewport) => conduit.Draw(display, viewport);

    public override bool IsBakeCapable => items.Count > 0 && Live;
    public override void BakeGeometry(RhinoDoc doc, List<Guid> ids)
    {
        using var attributes = new ObjectAttributes();
        BakeGeometry(doc, attributes, ids);
    }
    public override void BakeGeometry(RhinoDoc doc, ObjectAttributes attributes, List<Guid> ids)
    {
        if (!IsBakeCapable) return;
        var world = Params.Input[7].VolatileData.AllData(true).OfType<GH_Transform>().SingleOrDefault()?.Value;
        if (world is null && items.Any(item => BakeAttributes.Placement(item.Mesh) is null))
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, BakeAttributes.PlacementWarning);
        foreach (var item in items)
            BakeAttributes.Add(doc, item.Mesh, item.Metadata, attributes, ids, world ?? BakeAttributes.Placement(item.Mesh));
    }
    private void ClearPreview() { ClearItems(); ClearMeshes(); }
    private void ClearMeshes()
    {
        validated = []; validBounds = BoundingBox.Empty;
        featureEdges.Clear(); dashedEdges.Clear();
        ClearJoined();
    }
    private void ClearJoined()
    {
        foreach (var (_, mesh) in joined) mesh.Dispose();
        joined.Clear();
    }
    private void ClearItems()
    {
        conduit.Enabled = false;
        items.Clear(); drawn.Clear(); edgeItems.Clear(); outline = [];
        foreach (var material in materials.Values) material.Dispose();
        materials.Clear(); sessions = []; legend = []; conduit.InvalidateLayout(); bounds = BoundingBox.Empty;
    }
    protected override void Release(PreviewMetadata value) => ClearPreview();
    // A stale worker owns only managed metadata. It must never clear UI-owned state
    // from a newer solution (AsyncComponent discards stale results on the worker).
    protected override void Discard(PreviewMetadata value) { }
    public override void RemovedFromDocument(GH_Document document) { ClearPreview(); base.RemovedFromDocument(document); }
    public override void DocumentContextChanged(GH_Document document, GH_DocumentContext context)
    {
        if (context is GH_DocumentContext.Close or GH_DocumentContext.Unloaded) ClearPreview();
        base.DocumentContextChanged(document, context);
    }
    /// <summary>Naked edges and edges whose faces meet at more than 30°, from face corners alone: the upstream
    /// mesh is never modified (no normals are computed on it).</summary>
    internal static Line[] FeatureEdges(Mesh mesh)
    {
        // Whole arrays at once: one call into Rhino for each corner takes most of the time.
        var points = mesh.Vertices.ToPoint3dArray();
        var corners = mesh.Faces.ToIntArray(true);
        // Faces that meet at a sharp edge have corners of their own there, in the same place.
        var places = new Dictionary<(double, double, double), int>(points.Length);
        for (var i = 0; i < corners.Length; i++)
        {
            var point = points[corners[i]];
            ref var first = ref CollectionsMarshal.GetValueRefOrAddDefault(places, (point.X, point.Y, point.Z), out var known);
            corners[i] = known ? first : first = corners[i];
        }
        var edges = new Dictionary<(int, int), (Vector3d Normal, int Count, bool Crease)>(corners.Length / 2);
        var limit = Math.Cos(Math.PI / 6);
        for (var face = 0; face < corners.Length; face += 3)
        {
            var normal = Vector3d.CrossProduct(points[corners[face + 1]] - points[corners[face]], points[corners[face + 2]] - points[corners[face]]);
            var length = normal.Length;
            if (length > 0) normal /= length;
            for (var i = 0; i < 3; i++)
            {
                var (a, b) = (corners[face + i], corners[face + (i + 1) % 3]);
                ref var edge = ref CollectionsMarshal.GetValueRefOrAddDefault(edges, a < b ? (a, b) : (b, a), out var known);
                edge = known ? (edge.Normal, edge.Count + 1, edge.Crease || edge.Normal * normal < limit) : (normal, 1, false);
            }
        }
        return edges.Where(e => e.Value.Count == 1 || e.Value.Crease).Select(e => new Line(points[e.Key.Item1], points[e.Key.Item2])).ToArray();
    }

    /// <summary>The edges cut into long dashes (a tenth of the mesh's size, gaps half as long).</summary>
    internal static Line[] Dashes(Line[] edges, Mesh mesh)
    {
        var dash = Math.Max(mesh.GetBoundingBox(false).Diagonal.Length / 10, 1e-9);
        var result = new List<Line>();
        foreach (var edge in edges)
        {
            var length = edge.Length;
            if (length <= dash) { result.Add(edge); continue; }
            for (var t = 0.0; t < length; t += 1.5 * dash)
                result.Add(new Line(edge.PointAt(t / length), edge.PointAt(Math.Min(t + dash, length) / length)));
        }
        return result.ToArray();
    }

    private static string Short(string text)
    {
        text = text.Replace('\r', ' ').Replace('\n', ' ').Replace('\t', ' ');
        return text.Length <= 38 ? text : text[..37] + "…";
    }
    private sealed class LegendConduit(IfcPreviewComponent owner) : DisplayConduit
    {
        private int lastWidth = -1, lastRows = -1;
        private PreviewLegendEntry[] entries = [];
        private string[] text = [];
        private string heading = "";
        internal void InvalidateLayout() { lastWidth = lastRows = -1; entries = []; text = []; }
        private void Layout(DisplayPipeline display, int width, int availableRows)
        {
            if (lastWidth == width && lastRows == availableRows) return;
            lastWidth = width; lastRows = availableRows;
            // Reserve a remainder row whenever categories exceed the viewport budget.
            var limit = Math.Min(20, Math.Max(1, availableRows - 1));
            // Change states keep their fixed order; there are never more than seven.
            entries = owner.colorBy == PreviewColorBy.Change ? owner.legend : PreviewColors.Bounded(owner.legend, limit);
            if (availableRows == 1 && entries.Length > 1)
                entries = [new($"… {owner.legend.Length} categories", Color.Gray, owner.legend.Sum(e => e.Count))];
            int Measure(string value) => display.Measure2dText(value, Point2d.Origin, false, 0, 12, "Arial").Width;
            text = entries.Select(e =>
            {
                var count = $" ({e.Count:N0})";
                var label = Short(e.Label);
                var room = width - 52 - Measure(count);
                if (Measure(label) > room)
                {
                    var low = 0; var high = label.Length;
                    while (low < high)
                    {
                        var middle = (low + high + 1) / 2;
                        if (Measure(label[..middle] + "…") <= room) low = middle;
                        else high = middle - 1;
                    }
                    label = label[..low] + "…";
                }
                return label + count;
            }).ToArray();
            heading = "IFC · " + owner.colorBy;
        }
        private static void Box(DisplayPipeline display, Rectangle box, Color color, int width)
        {
            display.Draw2dLine(new System.Drawing.Point(box.Left, box.Top), new System.Drawing.Point(box.Right, box.Top), color, width);
            display.Draw2dLine(new System.Drawing.Point(box.Right, box.Top), new System.Drawing.Point(box.Right, box.Bottom), color, width);
            display.Draw2dLine(new System.Drawing.Point(box.Right, box.Bottom), new System.Drawing.Point(box.Left, box.Bottom), color, width);
            display.Draw2dLine(new System.Drawing.Point(box.Left, box.Bottom), new System.Drawing.Point(box.Left, box.Top), color, width);
        }

        // Change swatches draw as the states draw on a light viewport: a dark block, a light block with a dark
        // edge, a heavy outline, a mid-grey dash, a pale ghost.
        private static void DrawSwatch(DisplayPipeline display, Rectangle box, PreviewLegendEntry entry, bool change)
        {
            if (!change) { display.Draw2dRectangle(box, Color.White, 1, entry.Color); return; }
            switch (entry.Swatch)
            {
                case PreviewSwatch.Outline:
                    Box(display, box, PreviewColors.EdgeInk, 3);
                    break;
                case PreviewSwatch.Dashed:
                    foreach (var (a, b) in new[] { (0, 5), (9, 14) })
                    {
                        display.Draw2dLine(new System.Drawing.Point(box.Left + a, box.Top), new System.Drawing.Point(box.Left + b, box.Top), PreviewColors.DashInk, 2);
                        display.Draw2dLine(new System.Drawing.Point(box.Left + a, box.Bottom), new System.Drawing.Point(box.Left + b, box.Bottom), PreviewColors.DashInk, 2);
                        display.Draw2dLine(new System.Drawing.Point(box.Left, box.Top + a), new System.Drawing.Point(box.Left, box.Top + b), PreviewColors.DashInk, 2);
                        display.Draw2dLine(new System.Drawing.Point(box.Right, box.Top + a), new System.Drawing.Point(box.Right, box.Top + b), PreviewColors.DashInk, 2);
                    }
                    break;
                case PreviewSwatch.EdgedFill:
                    display.Draw2dRectangle(box, entry.Color, 1, entry.Color);
                    Box(display, box, PreviewColors.EdgeInk, 2);
                    break;
                case PreviewSwatch.Ghost:
                    display.Draw2dRectangle(box, Color.FromArgb(255, 175, 175, 175), 1, Color.FromArgb(255, 200, 200, 200));
                    break;
                default:
                    display.Draw2dRectangle(box, entry.Color, 1, entry.Color);
                    break;
            }
        }

        protected override void DrawForeground(DrawEventArgs e)
        {
            if (owner.Hidden || owner.Locked || !owner.Live || !owner.showLegend || owner.legend.Length == 0) return;
            var document = owner.OnPingDocument();
            if (document is null || !document.Enabled || document.PreviewMode == GH_PreviewMode.Disabled ||
                document.PreviewFilter == GH_PreviewFilter.Selected && !owner.Attributes.Selected ||
                global::Grasshopper.Instances.ActiveCanvas?.Document != document) return;
            Draw(e.Display, e.Viewport.Size);
        }

        internal void Draw(DisplayPipeline display, Size size)
        {
            if (owner.legend.Length == 0) return;
            var rows = Math.Max(0, (size.Height - 70) / 22);
            if (rows == 0 || size.Width < 180) return;
            var width = Math.Min(390, size.Width - 24);
            Layout(display, width, rows);
            // Cached layout: no per-item allocations in the foreground or mesh draw loops.
            // A solid panel and contrasting text remain readable in light and dark viewports. Change uses a light
            // panel, so its swatches draw as the states draw on a light viewport.
            var change = owner.colorBy == PreviewColorBy.Change;
            var (panel, ink) = change ? (Color.FromArgb(232, 232, 232), Color.FromArgb(20, 20, 20)) : (Color.FromArgb(30, 30, 34), Color.White);
            display.Draw2dRectangle(new Rectangle(12, 12, width, (change ? 40 : 30) + entries.Length * 22), ink, 1, panel);
            display.Draw2dText(heading, ink, new Point2d(22, 30), false, 13, "Arial");
            for (var i = 0; i < entries.Length; i++)
            {
                var y = 45 + i * 22;
                DrawSwatch(display, new Rectangle(22, y - 1, 14, 14), entries[i], change);
                display.Draw2dText(text[i], ink, new Point2d(44, y + 10), false, 12, "Arial");
            }
        }
    }
}
