using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using Rhino;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;
using SlopIfc.Rhino;
using System.Windows.Forms;
using Grasshopper.Kernel.Parameters;

namespace SlopIfc.Grasshopper.Components;

public sealed record ElementGeometryResult(ElementGoo Element, RhinoEntityGeometry? Geometry, BakeMetadata Metadata,
    IReadOnlyList<Brep?> Breps, IReadOnlyList<string> ConversionStatuses);
public sealed record GroupedGeometryResult(RhinoGeometryResult Geometry, IReadOnlyList<ElementGeometryResult> Elements, int FallbackCount,
    GeometryDiagnosticReport? Report = null, int FinerWitnessCount = 0, GeometryReportReference? IssueReport = null);

public sealed class GeometryComponent : AsyncComponent<GroupedGeometryResult>, IGH_BakeAwareObject
{
    private long conversionRevision;
    private int budgetRemaining;
    private ModelSession? snapshotSession;
    // Deterministic host checks can pause between leases without running Rhino in parallel.
    internal Action<int>? BrepSliceCompleted { get; set; }
    public GeometryComponent() : base("Geometry", "IFC Geometry", "Prepare IFC geometry in the background. Meshes use Rhino document units. Ordinary Bake restores true IFC world placement, including when Coordinate to origin is on.", GeometryGroup) { }
    public override Guid ComponentGuid => new("0b34f86b-4b56-4c9b-8b62-75d42710b687");
    // Published meshes may still be referenced by downstream GH objects. They
    // share Rhino's normal managed lifetime; only unexposed results are disposed.
    protected override void Discard(GroupedGeometryResult result)
    {
        foreach (var entity in result.Geometry.Entities)
            foreach (var mesh in entity.Meshes) mesh.Dispose();
        foreach (var element in result.Elements)
            foreach (var brep in element.Breps) brep?.Dispose();
    }
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "One live IFC model.", GH_ParamAccess.tree);
        p[0].Optional = true;
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Optional selection from the same model. Unconnected means all products; connected empty means none.", GH_ParamAccess.tree);
        p[1].Optional = true;
        p.AddBooleanParameter("Building", "Building", "Include physical building geometry, such as walls and slabs.", GH_ParamAccess.tree, true);
        p.AddBooleanParameter("Spaces", "Spaces", "Include IfcSpace meshes. Use IFC Analytic for exact axes, outlines and room volumes.", GH_ParamAccess.tree, false);
        p.AddBooleanParameter("Voids", "Voids", "Also display opening/void objects as separate geometry. Leave off for normal building display. Opening cuts are controlled separately by Subtract openings.", GH_ParamAccess.tree, false);
        p.AddBooleanParameter("Subtract openings", "Openings", "Cut related openings out of building products. This does not display the opening/void objects themselves.", GH_ParamAccess.tree, true);
        p.AddBooleanParameter("Coordinate to origin", "Origin", "Move geometry near the origin; use World from model to restore original placement.", GH_ParamAccess.tree, true);
        p.AddIntegerParameter("Mode", "Mode", "0: Meshes; 1: Best-effort Breps from IFC source, then planar merge, then mesh. Right-click for saved defaults.", GH_ParamAccess.tree, 0);
        p.AddNumberParameter("Brep budget", "Budget", "Total Brep conversion budget in seconds (default 30). Cooperative between native calls; an individual Rhino operation can overrun. Opening booleans have a two-second per-element budget.", GH_ParamAccess.tree, 30);
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "One branch per element, repeated for every mesh. Input paths gain an element index; Model-only branches are ordered by Express ID. With Elements wired, products without geometry retain an empty branch. Model-only emits only products with geometry.", GH_ParamAccess.tree);
        p.AddMeshParameter("Meshes", "Meshes", "Meshes aligned item-for-item with Elements, Breps and Colors.", GH_ParamAccess.tree);
        p.AddBrepParameter("Breps", "Breps", "Optional source or planar Breps aligned with meshes. Null retains the mesh position when conversion is disabled or skipped.", GH_ParamAccess.tree);
        p.AddColourParameter("Colors", "Colors", "Material diffuse colors aligned with meshes, including opacity in alpha.", GH_ParamAccess.tree);
        p.AddTransformParameter("World from model", "World", "Transform output meshes back to original placement in document units.", GH_ParamAccess.item);
        p.AddTextParameter("Summary", "Summary", "Counts, best-effort coverage and source/planar Brep conversion outcomes. Connect Report to Geometry Issues for advice.", GH_ParamAccess.item);
        p.AddTextParameter("Brep status", "Status", "Per mesh: exact, exact+booleans, planar or mesh, with fallback reasons. Aligned with Meshes/Breps, including duplicate elements and empty branches.", GH_ParamAccess.tree);
        p.AddParameter(new GeometryReportParameter(), "Report", "Report", "Per-element coverage for Geometry Issues, including products without meshes. Bound to this model session and preparation.", GH_ParamAccess.item);
    }

    public override bool AppendMenuItems(ToolStripDropDown menu)
    {
        var show = base.AppendMenuItems(menu);
        foreach (var item in menu.Items.OfType<ToolStripMenuItem>())
            if (item.Text?.Contains("Bake", StringComparison.OrdinalIgnoreCase) == true)
                item.ToolTipText = "Ordinary Bake restores true IFC world placement with World from model, including geometry displayed near the origin.";
        return show;
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        var scopes = Menu_AppendItem(menu, "Scope defaults (void objects are additional geometry)");
        var scopeEnabled = new[] { 2, 3, 4 }.Any(index => Params.Input[index].SourceCount == 0);
        Menu_AppendItem(scopes.DropDown, "Building only", (_, _) => ApplyDefaults((2, true), (3, false), (4, false)), scopeEnabled);
        Menu_AppendItem(scopes.DropDown, "All scopes (including opening/void objects)", (_, _) => ApplyDefaults((2, true), (3, true), (4, true)), scopeEnabled);
        var output = Menu_AppendItem(menu, "Output defaults");
        var outputEnabled = Params.Input[7].SourceCount == 0;
        Menu_AppendItem(output.DropDown, "Meshes", (_, _) => ApplyMode(BrepConversionMode.Meshes), outputEnabled);
        Menu_AppendItem(output.DropDown, "Best-effort Breps", (_, _) => ApplyMode(BrepConversionMode.BestEffortBreps), outputEnabled);
        Menu_AppendItem(menu, "Continue Brep conversion", (_, _) => ContinueBrepConversion(), budgetRemaining > 0);
        Menu_AppendItem(menu, "Defaults affect unwired inputs; wires take precedence", null, false);
    }

    public void ContinueBrepConversion()
    {
        conversionRevision++;
        ExpireSolution(true);
    }

    private void ApplyMode(BrepConversionMode mode)
    {
        if (Params.Input[7].SourceCount != 0) return;
        var parameter = (Param_Integer)Params.Input[7];
        RecordUndoEvent("Set IFC geometry mode");
        parameter.PersistentData.Clear();
        parameter.PersistentData.Append(new GH_Integer((int)mode));
        parameter.ExpireSolution(false);
        ExpireSolution(true);
    }

    private void ApplyDefaults(params (int Input, bool Value)[] defaults)
    {
        var changes = defaults.Where(setting => Params.Input[setting.Input].SourceCount == 0)
            .Select(setting => (Parameter: (Param_Boolean)Params.Input[setting.Input], setting.Value))
            .Where(setting => setting.Parameter.PersistentData.DataCount != 1 ||
                setting.Parameter.PersistentData.AllData(true).Cast<GH_Boolean>().Single().Value != setting.Value).ToArray();
        if (changes.Length == 0) return;
        RecordUndoEvent("Set IFC geometry defaults");
        foreach (var change in changes)
        {
            change.Parameter.PersistentData.Clear();
            change.Parameter.PersistentData.Append(new GH_Boolean(change.Value));
            change.Parameter.ExpireSolution(false);
        }
        ExpireSolution(true);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var models = Items<ModelGoo>(data, 0);
        if (models.Count > 1) throw new ArgumentException("Provide exactly one Model.");
        if (models.Count == 1 && !models[0].IsValid) throw new InvalidOperationException(models[0].IsValidWhyNot);
        var input = Params.Input[1].SourceCount > 0 || Params.Input[1].VolatileDataCount > 0 ? new ElementTree(data, 1) : null;
        var selected = input?.Elements ?? [];
        var session = models.FirstOrDefault()?.Value ?? selected.FirstOrDefault()?.Value.Session
            ?? throw new ArgumentException("Connect Model, or Elements from one live model. An empty Elements input needs Model.");
        if (selected.Any(element => element.Value.Session != session))
            throw new ArgumentException("All Elements must belong to one model, matching Model when supplied.");
        session.RequireGeometry();
        var ids = input is not null ? selected.Select(element => element.Value.ExpressId).Distinct().Order().ToArray() : null;
        var options = new GeometryOptions
        {
            ExpressIds = ids,
            Building = Single<GH_Boolean>(data, 2).Value,
            Analytical = Single<GH_Boolean>(data, 3).Value,
            Voids = Single<GH_Boolean>(data, 4).Value,
            SubtractOpenings = Single<GH_Boolean>(data, 5).Value,
            CoordinateToOrigin = Single<GH_Boolean>(data, 6).Value,
            Diagnostics = GeometryDiagnosticMode.BestEffort,
            DiagnosticCapacity = GeometryCoverage.DetailCapacity,
        };
        var geometryKey = $"{options.Building}:{options.Analytical}:{options.Voids}:{options.SubtractOpenings}:{options.CoordinateToOrigin}:{options.Diagnostics}:{options.DiagnosticCapacity}:" + (ids is null ? "all" : string.Join(",", ids));
        var units = RhinoDoc.ActiveDoc?.ModelUnitSystem ?? UnitSystem.Meters;
        if (units is UnitSystem.None or UnitSystem.CustomUnits or UnitSystem.Unset)
            throw new ArgumentException("Set the Rhino document to a supported physical unit system before preparing IFC geometry.");
        var scale = RhinoMath.UnitScale(UnitSystem.Meters, units);
        var mode = (BrepConversionMode)Single<GH_Integer>(data, 7).Value;
        if (!Enum.IsDefined(mode)) throw new ArgumentException("Mode must be 0 (Meshes) or 1 (Best-effort Breps).");
        var budgetSeconds = Single<GH_Number>(data, 8).Value;
        if (!double.IsFinite(budgetSeconds) || budgetSeconds < 0 || budgetSeconds > 600)
            throw new ArgumentException("Brep budget must be between 0 and 600 seconds.");
        var bestEffort = mode == BrepConversionMode.BestEffortBreps;
        var tolerance = RhinoDoc.ActiveDoc?.ModelAbsoluteTolerance ?? 0.001;
        if (!ReferenceEquals(snapshotSession, session)) ReleaseSnapshot();
        snapshotSession = session;
        var consumer = InstanceGuid;
        session.TrackSnapshot(consumer, geometryKey);
        Compute((session, session.GeometryRevision, geometryKey, scale, mode, tolerance, budgetSeconds, conversionRevision), (token, report) =>
        {
            report("Preparing geometry");
            GeometrySnapshot snapshot;
            try { snapshot = session.Snapshot(options, geometryKey, consumer, token); }
            catch (IfcGeometryException error) when (error.Report is { } failedReport)
            {
                // A fatal report rejects every buffer. Keep its diagnostics inspectable.
                token.ThrowIfCancellationRequested();
                return new GroupedGeometryResult(new RhinoGeometryResult([], Transform.Identity), [], 0, failedReport,
                    IssueReport: new GeometryReportReference(session, failedReport, []));
            }
            report("Converting meshes");
            var result = RhinoGeometryConverter.Convert(snapshot, scale, session.GeometryEntities(snapshot, token), token);
            var groups = new List<ElementGeometryResult>();
            var byId = result.Entities.ToDictionary(e => e.ExpressId);
            var createdBreps = new List<Brep>();
            var fallbackCount = 0;
            var finerWitnessCount = 0;
            var disabled = new BestEffortBrepResult(null, "mesh (mode)");
            try
            {
                var conversions = new Dictionary<ulong, List<BestEffortBrepResult>>();
                if (bestEffort)
                {
                    BestEffortBrepConverter? initialized = null;
                    try
                    {
                        session.ReadGeometry((model, _) => initialized = new BestEffortBrepConverter(model, snapshot, new()
                        {
                            Tolerance = tolerance, MetresToUnits = scale, SubtractOpenings = options.SubtractOpenings,
                            TotalBudget = TimeSpan.FromSeconds(budgetSeconds),
                        }, token, session.BrepCache, work => session.ReadGeometry((_, cancellation) =>
                        {
                            work(cancellation);
                            return true;
                        }, token)), token);
                    }
                    catch { initialized?.Dispose(); throw; }
                    using var converter = initialized!;
                    var completed = 0;
                    var total = result.Entities.Sum(e => e.Meshes.Count);
                    foreach (var entity in result.Entities) conversions.Add(entity.ExpressId, []);
                    foreach (var batch in result.Entities.SelectMany(e => e.Meshes.Select((mesh, j) =>
                        new BrepConversionInput(e.ExpressId, j, mesh))).Chunk(BestEffortBrepConverter.WitnessBatchSize))
                    {
                        var convertedBatch = converter.ConvertBatch(batch, () =>
                        {
                            report($"Converting Breps {++completed}/{total}");
                            BrepSliceCompleted?.Invoke(completed);
                        });
                        foreach (var (converted, j) in convertedBatch.Select((value, j) => (value, j)))
                        {
                            if (converted.Brep is { } brep) createdBreps.Add(brep);
                            else fallbackCount++;
                            conversions[batch[j].ExpressId].Add(converted);
                        }
                    }
                    finerWitnessCount = converter.FinerWitnessCount;
                }
                report("Reading elements");
                // Model-only captures only products which actually produced meshes.
                var elementIds = ids ?? result.Entities.Where(e => e.Meshes.Count > 0).Select(e => e.ExpressId).Order().ToArray();
                var (elements, metadata) = snapshot.IsStale ? session.CaptureStaleGeometry(elementIds, token) : CurrentElements();
                (ElementGoo[], BakeMetadata[]) CurrentElements()
                {
                    var current = session.Elements(elementIds, token);
                    return (current, BakeAttributes.Capture(current.Select(e => e.Value).ToArray(), token));
                }
                for (var i = 0; i < elements.Length; i++)
                {
                    token.ThrowIfCancellationRequested();
                    byId.TryGetValue(elements[i].Value.ExpressId, out var entity);
                    var breps = new List<Brep?>();
                    var statuses = new List<string>();
                    if (entity is not null)
                        for (var j = 0; j < entity.Meshes.Count; j++)
                        {
                            token.ThrowIfCancellationRequested();
                            var converted = bestEffort ? conversions[entity.ExpressId][j] : disabled;
                            var mesh = entity.Meshes[j];
                            var material = entity.Materials[j];
                            var color = System.Drawing.Color.FromArgb((int)Math.Round(material.Opacity * 255), material.DiffuseColor);
                            BakeAttributes.Stamp(mesh, result.WorldFromModel, color);
                            if (converted.Brep is not null) BakeAttributes.Stamp(converted.Brep, result.WorldFromModel, color);
                            breps.Add(converted.Brep);
                            statuses.Add(converted.Status);
                        }
                    groups.Add(new(elements[i], entity, metadata[i], breps.AsReadOnly(), statuses.AsReadOnly()));
                }
                token.ThrowIfCancellationRequested();
                if (!session.IsAlive) throw new ObjectDisposedException("IFC model");
                return new GroupedGeometryResult(result, groups.AsReadOnly(), fallbackCount, snapshot.Report, finerWitnessCount,
                    new GeometryReportReference(session, snapshot.Report, result.Entities.Where(e => e.Meshes.Count > 0).Select(e => e.ExpressId)));
            }
            catch
            {
                foreach (var brep in createdBreps) brep.Dispose();
                foreach (var entity in result.Entities)
                    foreach (var mesh in entity.Meshes) mesh.Dispose();
                throw;
            }
        }, result =>
        {
            ObjectDisposedException.ThrowIf(!session.IsAlive, session);
            if (GeometryCoverage.Message(result.Report, result.IssueReport!.MeshProductIds) is { } coverage)
                AddRuntimeMessage(coverage.Level, coverage.Text);
            budgetRemaining = result.Elements.Sum(e => e.ConversionStatuses.Count(s => s == "mesh (budget)"));
            if (budgetRemaining > 0)
                AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"Brep budget exhausted: {budgetRemaining} mesh instance(s) remain. Right-click Continue Brep conversion to resume using cached results.");
            if (result.FallbackCount > budgetRemaining)
                AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{result.FallbackCount - budgetRemaining} mesh instance(s) could not be converted to Breps. Meshes are retained; see Summary.");
            if (result.Geometry.IsStale)
                AddRuntimeMessage(GH_RuntimeMessageLevel.Remark,
                    $"Showing geometry from revision {result.Geometry.RenderedRevision}. Current revision is {result.Geometry.ContentRevision}.");
            Publish(data, result, input);
        });
    }
    private Transform bakeWorld = Transform.Identity;
    private ElementGeometryResult[]? bakeElements;
    protected override void BeforeSolveInstance() { budgetRemaining = 0; bakeElements = null; base.BeforeSolveInstance(); }
    protected override void Release(GroupedGeometryResult result) { budgetRemaining = 0; bakeElements = null; }

    private void ReleaseSnapshot()
    {
        snapshotSession?.TrackSnapshot(InstanceGuid, null);
        snapshotSession = null;
    }
    protected override void OnSolveError()
    {
        ReleaseSnapshot();
        base.OnSolveError();
    }
    public override void RemovedFromDocument(GH_Document document)
    {
        ReleaseSnapshot();
        base.RemovedFromDocument(document);
    }
    public override void DocumentContextChanged(GH_Document document, GH_DocumentContext context)
    {
        if (context is GH_DocumentContext.Close or GH_DocumentContext.Unloaded) ReleaseSnapshot();
        base.DocumentContextChanged(document, context);
    }
    public override bool IsBakeCapable => bakeElements is { } elements && elements.Any(e => e.Element.IsValid && e.Geometry?.Meshes.Count > 0);
    public override void BakeGeometry(RhinoDoc doc, List<Guid> ids)
    {
        using var attributes = new global::Rhino.DocObjects.ObjectAttributes();
        BakeGeometry(doc, attributes, ids);
    }
    public override void BakeGeometry(RhinoDoc doc, global::Rhino.DocObjects.ObjectAttributes attributes, List<Guid> ids)
    {
        if (!IsBakeCapable || bakeElements is not { } elements) return;
        foreach (var element in elements)
            if (element.Geometry is { } geometry)
                for (var i = 0; i < geometry.Meshes.Count; i++)
                    BakeAttributes.Add(doc, (GeometryBase?)element.Breps[i] ?? geometry.Meshes[i], element.Metadata, attributes, ids, bakeWorld);
    }

    private void Publish(IGH_DataAccess data, GroupedGeometryResult result, ElementTree? input)
    {
        var elements = new GH_Structure<ElementGoo>();
        var meshes = new GH_Structure<GH_Mesh>();
        var colors = new GH_Structure<GH_Colour>();
        var breps = new GH_Structure<GH_Brep>();
        var statuses = new GH_Structure<GH_String>();
        void Ensure(GH_Path path) { elements.EnsurePath(path); meshes.EnsurePath(path); colors.EnsurePath(path); breps.EnsurePath(path); statuses.EnsurePath(path); }
        var byId = result.Elements.ToDictionary(e => e.Element.Value.ExpressId);
        var paths = input?.PerElementPaths() ?? Enumerable.Range(0, result.Elements.Count).Select(i => new GH_Path(i)).ToArray();
        var ordered = input is null ? result.Elements.ToArray() : input.Elements.Where(e => byId.ContainsKey(e.Value.ExpressId)).Select(e => byId[e.Value.ExpressId]).ToArray();
        if (input is not null) foreach (var empty in input.EmptyPaths) Ensure(empty);
        for (var i = 0; i < ordered.Length; i++)
        {
            var element = ordered[i];
            var path = paths[i];
            Ensure(path);
            if (element.Geometry is not { } entity) continue;
            for (var j = 0; j < entity.Meshes.Count; j++)
            {
                var material = entity.Materials[j];
                elements.Append((ElementGoo)element.Element.Duplicate(), path);
                meshes.Append(new GH_Mesh(entity.Meshes[j]), path);
                colors.Append(new GH_Colour(System.Drawing.Color.FromArgb((int)Math.Round(material.Opacity * 255), material.DiffuseColor)), path);
                breps.Append(element.Breps[j] is { } brep ? new GH_Brep(brep) : null!, path);
                statuses.Append(new GH_String(element.ConversionStatuses[j]), path);
            }
        }
        var counts = new SortedDictionary<string, long>(StringComparer.Ordinal);
        foreach (var status in ordered.SelectMany(e => e.ConversionStatuses))
            counts[status] = counts.GetValueOrDefault(status) + 1;
        var meshCount = counts.Values.Sum();
        var entityCount = ordered.Where(e => e.Geometry?.Meshes.Count > 0).Select(e => e.Element.Value.ExpressId).Distinct().Count();
        var typeCount = ordered.Where(e => e.Geometry?.Meshes.Count > 0).Select(e => e.Element.Value.ConcreteType).Distinct().Count();
        long Method(string method) => counts.Where(p => p.Key.Split(' ')[0] == method).Sum(p => p.Value);
        var methods = $"{Method("exact")} exact; {Method("exact+booleans")} exact+booleans; {Method("planar")} planar; {Method("mesh")} mesh";
        var summary = $"Meshes: {meshCount} instances; {entityCount} IFC products; {typeCount} IFC types.\n" +
            $"Breps: {methods}.\nVerified with finer witness: {result.FinerWitnessCount} items.";
        foreach (var count in counts.Where(pair => pair.Key.Contains('(')))
            summary += $"\n{count.Key}: {count.Value}";
        summary += "\n" + GeometryCoverage.Summary(result.Report);
        data.SetDataTree(0, elements); data.SetDataTree(1, meshes);
        data.SetDataTree(2, breps); data.SetDataTree(3, colors);
        data.SetData(4, result.Geometry.WorldFromModel); data.SetData(5, summary);
        bakeWorld = result.Geometry.WorldFromModel;
        data.SetDataTree(6, statuses);
        data.SetData(7, new GeometryReportGoo(result.IssueReport!));
        Message = meshCount == 0 ? "No geometry" : $"{meshCount:N0} instances";
        bakeElements = ordered;
    }
}
